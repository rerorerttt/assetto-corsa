-- RoutePilot/drift_controller.lua
-- Isolated drift mode. It owns controls only while enabled; the standard
-- Driver module remains unchanged and is resumed by the main dispatcher.
local Drift = {}
local Locale = require("Core.Locale")
local Geometry = require("Modes.Drift.route_geometry")
local VehicleDynamics = require("Modes.Race.vehicle_dynamics")

local activeRoute = nil
local cars = {}
local scoreStates = {}
local heartbeatTimer = 0
local modeElapsed = 0
local clamp, safe

-- RWD wheelspin is commanded by a lightweight CSP physics worker. The app
-- thread publishes target rear-wheel angular speeds; the worker applies them
-- at physics rate instead of relying on throttle or render-rate grip changes.
local wheelspinShared = nil
local wheelspinWorkerStarted = false
local wheelspinWorkerReady = false
local wheelspinWorkerRetryAt = 0.0
local wheelspinWorkerError = nil

local function ensureWheelspinWorker()
  if wheelspinWorkerStarted or modeElapsed < wheelspinWorkerRetryAt then
    return wheelspinWorkerStarted
  end
  if not (ac and ac.connect and ac.StructItem and physics and
      physics.startPhysicsWorker) then
    wheelspinWorkerError = "physics worker API unavailable"
    wheelspinWorkerRetryAt = modeElapsed + 3.0
    return false
  end
  if not wheelspinShared then
    local ok, shared = pcall(ac.connect, {
      key = ac.StructItem.key("RoutePilot.DriftWheelspin"),
      targetAngularSpeed = ac.StructItem.array(ac.StructItem.float(), 64)
    })
    if not ok or not shared then
      wheelspinWorkerError = tostring(shared or "shared wheelspin state unavailable")
      wheelspinWorkerRetryAt = modeElapsed + 3.0
      return false
    end
    wheelspinShared = shared
  end
  wheelspinWorkerStarted = true
  local ok, err = pcall(physics.startPhysicsWorker, "DriftWheelspinWorker", nil,
    function(workerError)
      if workerError then
        wheelspinWorkerStarted = false
        wheelspinWorkerReady = false
        wheelspinWorkerError = tostring(workerError)
        wheelspinWorkerRetryAt = modeElapsed + 3.0
      else
        wheelspinWorkerReady = true
        wheelspinWorkerError = nil
      end
    end)
  if not ok then
    wheelspinWorkerStarted = false
    wheelspinWorkerReady = false
    wheelspinWorkerError = tostring(err)
    wheelspinWorkerRetryAt = modeElapsed + 3.0
  end
  return ok
end

local function clearWheelspinTarget(index)
  if wheelspinShared and index >= 0 and index < 64 then
    wheelspinShared.targetAngularSpeed[index] = 0.0
  end
end

local function setRwdWheelspinTarget(index, car, p, speed, gear, gas, brake,
    handbrake, targetSlide, actualSlip, boundaryEmergency, lead)
  p.rwdWheelspinTargetOmega = 0.0
  if not wheelspinShared or not wheelspinWorkerStarted or
      index < 0 or index >= 64 then return end
  if safe(car and car.tractionType, -1) ~= 0 or gear < 1 or
      gas < 0.62 or brake > 0.08 or handbrake > 0.08 or
      boundaryEmergency or (lead and lead.gap <= 5.0) then
    clearWheelspinTarget(index)
    p.rwdWheelspinTargetOmega = 0.0
    return
  end

  local wheels = car.wheels
  local leftRadius = wheels and wheels[2] and safe(wheels[2].tyreLoadedRadius, 0.30) or 0.30
  local rightRadius = wheels and wheels[3] and safe(wheels[3].tyreLoadedRadius, 0.30) or 0.30
  local radius = clamp((leftRadius + rightRadius) * 0.5, 0.22, 0.48)
  local slideDemand = math.max(0.0, math.abs(targetSlide) - math.abs(actualSlip))
  local spinError = safe(p.drivenSpinTarget, 0.62) - safe(p.drivenSpinFiltered)
  local spinDemand = clamp(0.42 + spinError * 0.10 + slideDemand * 0.18,
    0.30, 0.58)
  local velocity = car.velocity
  local look = car.look
  local longitudinalSpeed = math.abs(
    safe(velocity and velocity.x) * safe(look and look.x) +
    safe(velocity and velocity.z) * safe(look and look.z))
  local targetSurfaceSpeed = math.max(longitudinalSpeed * (1.0 + spinDemand),
    longitudinalSpeed < 4.5 and 5.5 or 0.0)
  targetSurfaceSpeed = math.min(targetSurfaceSpeed, 76.0)
  local targetOmega = clamp(targetSurfaceSpeed / radius, 0.0, 240.0)
  wheelspinShared.targetAngularSpeed[index] = targetOmega
  p.rwdWheelspinTargetOmega = targetOmega
end

-- Shared Drift Mode profile. Only documented per-car CSP controls are used:
-- per-car TC is disabled while drifting and returned to the car's factory
-- setting when the car leaves the mode. AC does not expose live per-car
-- setters for engine power, drivetrain layout, total mass or yaw inertia.
local DRIFT_PROFILE = {
  tractionControl = "off",
  restoreTractionControl = "factory",
  rearSpinTarget = 0.62,
  rearGripBase = 0.42,
  rearGripMin = 0.18,
  rearGripMax = 0.72,
  rearNdSlipTarget = 1.05,
  -- Hold a mild, fixed slip on straights; sustained corners request a larger angle.
  slideAngleMax = 0.50,
  straightSlideAngle = 0.12,
  cornerSlideAngle = 0.46,
  lateralAccelLimit = 10.0,
  brakingDecel = 9.0,
  planningDistance = 260.0,
  transitionDuration = 1.55,
  initiateDuration = 0.90,
  holdBeforeFlip = 4.5,
}

clamp = function(v, lo, hi)
  return math.max(lo, math.min(hi, v))
end

safe = function(v, fallback)
  if type(v) ~= "number" or v ~= v or v == math.huge or v == -math.huge then
    return fallback or 0
  end
  return v
end

local function normalize(x, z)
  local length = math.sqrt(x * x + z * z)
  if length < 1e-7 then return 0, 1 end
  return x / length, z / length
end

local function signedAngle(ax, az, bx, bz)
  return math.atan2(ax * bz - az * bx, clamp(ax * bx + az * bz, -1, 1))
end

local function rotate(x, z, angle)
  local c, s = math.cos(angle), math.sin(angle)
  return x * c - z * s, x * s + z * c
end

local function roadBounds(nodes, leftBounds, rightBounds, loopRoute, sample)
  local count = #nodes
  local i = clamp(sample.seg or 1, 1, loopRoute and count or count - 1)
  local j = i < count and i + 1 or (loopRoute and 1 or i)
  local a, b = nodes[i], nodes[j]
  local left0, right0 = safe(leftBounds[i], -1.5), safe(rightBounds[i], 1.5)
  local left1, right1 = safe(leftBounds[j], left0), safe(rightBounds[j], right0)
  if not a or not b or i == j then return left0, right0 end

  local rawTx, rawTz = normalize(b.x - a.x, b.z - a.z)
  local rawNx, rawNz = -rawTz, rawTx
  local t = clamp(safe(sample.t), 0, 1)
  local centerX = a.x + (b.x - a.x) * t
  local centerZ = a.z + (b.z - a.z) * t
  local left = left0 + (left1 - left0) * t
  local right = right0 + (right1 - right0) * t
  local nx, nz = -sample.tz, sample.tx
  local leftOffset = (centerX + rawNx * left - sample.x) * nx +
    (centerZ + rawNz * left - sample.z) * nz
  local rightOffset = (centerX + rawNx * right - sample.x) * nx +
    (centerZ + rawNz * right - sample.z) * nz
  return math.min(leftOffset, rightOffset), math.max(leftOffset, rightOffset)
end

-- Use the saved route itself: no artificial S-weave on straights.
-- The car's body angle is controlled independently from its velocity vector,
-- so drift happens in real corners rather than by following a zig-zag path.
function Drift.build(nodes, leftBounds, rightBounds, loopRoute, sim)
  if type(nodes) ~= "table" or #nodes < 3 then
    return nil, "ROUTE_TOO_SHORT"
  end
  local route = Geometry.build(nodes, loopRoute == true, 12)
  if not route then return nil, "BASE_GEOMETRY_FAILED" end

  local bodyEnvelope = 2.3
  local halfWidth = 1.0
  if sim then
    for index = 0, sim.carsCount - 1 do
      local car = ac.getCar(index)
      if car and car.isActive and car.isAIControlled and car.aabbSize then
        local carHalfWidth = math.max(0.75, safe(car.aabbSize.x, 2.0) * 0.5)
        local halfLength = math.max(1.5, safe(car.aabbSize.z, 4.5) * 0.5)
        halfWidth = math.max(halfWidth, carHalfWidth)
        bodyEnvelope = math.max(bodyEnvelope,
          carHalfWidth + halfLength * math.sin(DRIFT_PROFILE.slideAngleMax) + 0.30)
      end
    end
  end

  -- Validate the full car footprint against the recorded boundaries.
  -- The controller never widens or replaces those boundaries.
  local distance = 0
  while distance < route.total do
    local sample = Geometry.sample(route, distance)
    if not sample then return nil, "DRIFT_ROUTE_SAMPLE_FAILED" end
    local left, right = roadBounds(nodes, leftBounds or {}, rightBounds or {},
      loopRoute == true, sample)
    if left + bodyEnvelope > right - bodyEnvelope then
      return nil, string.format("ROAD_TOO_NARROW_AT_%.1f", distance)
    end
    distance = distance + 4.0
  end

  route.baseLength = route.total
  route.bodyEnvelope = bodyEnvelope
  route.halfWidth = halfWidth
  route.nodes = nodes
  route.leftBounds = leftBounds or {}
  route.rightBounds = rightBounds or {}
  route.loopRoute = loopRoute == true
  route.weaveWavelength = 0
  activeRoute = route
  cars = {}
  scoreStates = {}
  heartbeatTimer = 0
  modeElapsed = 0
  return route
end

function Drift.getRoute()
  return activeRoute
end

function Drift.invalidateRoute()
  Drift.setHUDEnabled(false)
  Drift.releaseAll()
  activeRoute = nil
  cars = {}
  scoreStates = {}
end

local function restoreCarProfile(index, p)
  if not p then return end
  clearWheelspinTarget(index)
  -- Restore both per-car settings even if setup only partially succeeded.
  if p.rearGripApplied and physics and physics.setGripDecrease and ac and ac.Wheel then
    pcall(physics.setGripDecrease, index, ac.Wheel.Rear, 0.0)
    p.rearGripApplied = false
  end
  if p.rearAIMultiplierApplied and physics and physics.setTyresAIMultiplier and
      ac and ac.Wheel then
    pcall(physics.setTyresAIMultiplier, index, ac.Wheel.Rear, 1.0)
    p.rearAIMultiplierApplied = false
  end
  if p.drivenGripFrontApplied and physics and physics.setGripDecrease and
      ac and ac.Wheel and ac.Wheel.Front ~= nil then
    pcall(physics.setGripDecrease, index, ac.Wheel.Front, 0.0)
    p.drivenGripFrontApplied = false
  end
  if p.tcApplied and physics and physics.setAssists then
    pcall(physics.setAssists, {
      tractionControl = DRIFT_PROFILE.restoreTractionControl
    }, index)
    p.tcApplied = false
  end
  p.profileApplied = false
end

local function applyCarProfile(index, p, car)
  if p.profileApplied then return end
  if p.profileRetryAt and modeElapsed < p.profileRetryAt then return end

  -- A modest layout-specific rear-axle baseline: FWD cars need more rear
  -- rotation assistance, while RWD cars already load the driven rear tyres.
  local tractionType = safe(car and car.tractionType, -1)
  -- The requested vehicle class is RWD: initiate slip at the driven rear axle.
  -- Do not rely on throttle alone; reduce rear tyre grip decisively from entry.
  local isRWD = tractionType == 0
  local gripBase = isRWD and 0.55 or
    (tractionType == 1 and 0.48 or
      ((tractionType == 2 or tractionType == 3) and 0.42 or DRIFT_PROFILE.rearGripBase))
  p.drivenSpinTarget = isRWD and 0.62 or
    (tractionType == 1 and 0.42 or
      ((tractionType == 2 or tractionType == 3) and 0.46 or DRIFT_PROFILE.rearSpinTarget))
  p.rearGripBase = gripBase
  p.rearGripMin = isRWD and 0.48 or math.max(0.24, gripBase * 0.70)
  p.rearGripMax = isRWD and 0.84 or math.min(0.88, gripBase + 0.40)
  p.drivenGripBase = tractionType == 1 and 0.48 or
    ((tractionType == 2 or tractionType == 3) and 0.42 or 0.0)
  p.drivenGripMin = 0.30
  p.drivenGripMax = 0.88
  p.drivenGripDecrease = p.drivenGripBase
  p.drivenGripFrontApplied = false

  local assistsOK = false
  if physics and physics.setAssists then
    local assistCallOK, changedItems = pcall(physics.setAssists, {
      tractionControl = DRIFT_PROFILE.tractionControl
    }, index)
    assistsOK = assistCallOK and safe(changedItems, 0) > 0
  end
  if assistsOK then p.tcApplied = true end

  -- CSP 0.3.2-preview2 exposes a per-car rear-axle grip mask. This is the
  -- physical initiator: torque is applied to the driven wheels while rear
  -- tyre grip is reduced; steering then catches the resulting yaw.
  local gripOK = false
  if physics and physics.setGripDecrease and ac and ac.Wheel and ac.Wheel.Rear ~= nil then
    gripOK = pcall(physics.setGripDecrease, index, ac.Wheel.Rear,
      p.rearGripBase)
  end

  if gripOK then
    p.rearGripApplied = true
    p.rearGripDecrease = p.rearGripBase
  end
  -- For RWD AI, add the documented tyre AI grip multiplier as a second
  -- rear-axle initiation control. This is separate from the throttle command.
  if isRWD and physics and physics.setTyresAIMultiplier and ac and ac.Wheel then
    local multiplierOK = pcall(physics.setTyresAIMultiplier,
      index, ac.Wheel.Rear, 0.88)
    if multiplierOK then p.rearAIMultiplierApplied = true end
  end
  -- Rear-only grip reduction cannot create driven-wheelspin on FWD cars.
  -- Apply a separate front-axle reduction to FWD, and both axles on AWD.
  if (tractionType == 1 or tractionType == 2 or tractionType == 3) and
      physics and physics.setGripDecrease and ac and ac.Wheel and
      ac.Wheel.Front ~= nil then
    local frontOK = pcall(physics.setGripDecrease, index, ac.Wheel.Front,
      p.drivenGripBase)
    if frontOK then
      p.drivenGripFrontApplied = true
      p.drivenGripDecrease = p.drivenGripBase
    end
  end
  if gripOK then
    -- Rear-grip control is the physical drift aid. TC-off is optional: a car
    -- that rejects per-car assist changes must still retain the successful
    -- rear-grip setup instead of silently restoring full rear traction.
    p.profileApplied = true
    p.profileAppliedAt = modeElapsed
    p.profileLogPending = true
    p.tcDisabled = assistsOK or safe(car and car.tractionControlMode, -1) == 0
    p.tcPulsesLeft = 0
  else
    p.profileRetryAt = modeElapsed + 1.0
    p.gripFailureLogged = true
  end
end

function Drift.releaseCar(index)
  local car = index == 0 and ac.getCar(0) or nil
  restoreCarProfile(index, cars[index])
  if car and car.isActive and not car.isAIControlled and car.isUserControlled then
    cars[index] = nil
    return
  end
  if ac and ac.overrideCarControls then
    local ok, controls = pcall(ac.overrideCarControls, index)
    if ok and controls then
      controls.combineAxis = false
      controls.steer = 0
      controls.gas = 0
      controls.brake = 0
      controls.handbrake = 0
    end
  end
  cars[index] = nil
end

function Drift.releaseAll()
  for index in pairs(cars) do Drift.releaseCar(index) end
end

local function readDrivenWheelspin(car)
  local wheels = car and car.wheels
  if not wheels then return 0 end
  local speed = math.max(0, safe(car.speedMs))
  local tractionType = safe(car.tractionType, -1)
  local first, last = 2, 3
  if tractionType == 1 then
    first, last = 0, 1
  elseif tractionType == 2 or tractionType == 3 then
    first, last = 0, 3
  end
  local total, count, peak = 0.0, 0, 0.0
  for i = first, last do
    local wheel = wheels[i]
    if wheel then
      local ratio
      if tractionType == 0 then
        -- RWD only: use magnitude and wheel circumferential speed so signed
        -- slip conventions cannot hide driven rear-wheel spin.
        ratio = clamp(math.abs(safe(wheel.slipRatio)), 0, 3.0)
        local speedDiff = math.abs(safe(wheel.speedDifference))
        if speed > 5.0 then
          ratio = math.max(ratio, clamp(speedDiff / speed, 0, 3.0))
          local radius = math.max(0.05, safe(wheel.tyreLoadedRadius, 0.30))
          local wheelSurfaceSpeed = math.abs(safe(wheel.angularSpeed)) * radius
          ratio = math.max(ratio,
            clamp((wheelSurfaceSpeed - speed) / speed, 0, 3.0))
        end
      else
        ratio = clamp(math.max(0, safe(wheel.slipRatio)), 0, 3.0)
        local speedDiff = math.max(0, safe(wheel.speedDifference))
        if speed > 8.0 then
          ratio = math.max(ratio, clamp(speedDiff / speed, 0, 3.0))
        end
      end
      total, count = total + ratio, count + 1
      peak = math.max(peak, ratio)
    end
  end
  local average = count > 0 and total / count or 0.0
  -- A single driven tyre can spin substantially while the other axle wheels
  -- remain planted; retain that signal instead of diluting it across the axle.
  return math.max(average, peak * 0.85)
end

local function makeCarState()
  return {
    progress = nil,
    steer = 0,
    brakeCmd = 0,
    lastTurnSign = 0,
    initiation = 0,
    slipTarget = 0,
    tcPulseTimer = 0,
    tcPulsesLeft = 32,
    retireT = 0,
    logTimer = 0,
    lostTimer = 0,
    stuckTimer = 0,
    frameProjection = nil,
    driftPhase = "APPROACH",
    driftSign = 0,
    phaseTimer = 0,
    spinupTimer = 0,
    transitionSign = 0,
    launchDelay = nil,
    launchT = 0,
    launchAssigned = false,
    rearSpinFiltered = 0,
    drivenSpinTarget = DRIFT_PROFILE.rearSpinTarget,
    gearShiftCooldown = 0.0,
    gearRequest = nil,
    gearRequestTimer = 0.0,
    rpmNorm = 0.0,
    offTrackTimer = 0.0,
    recoveryWaiting = false,
    recoveryLeadGap = math.huge,
    lastCommandGas = 0.0,
    spinGas = 0.68,
    slideGas = 1.0,
    selfSteer = 0,
    yawRateFiltered = 0,
    lateralVelocityFiltered = 0,
    pendingDriftSign = 0,
    pendingDriftTime = 0,
    targetSlideSigned = 0,
    slideFrom = 0,
    slideTo = 1,
    slideTransitionT = 1,
    slideTransitionStart = 0,
    nextStraightFlipS = nil,
    wasCornerAhead = false,
    edgeGas = 1.0,
    profileApplied = false,
    profileAppliedAt = nil,
    profileLogPending = false,
    rearGripApplied = false,
    rearGripDecrease = 0.0,
    rearGripBase = DRIFT_PROFILE.rearGripBase,
    rearGripMin = DRIFT_PROFILE.rearGripMin,
    rearGripMax = DRIFT_PROFILE.rearGripMax,
    gripUpdateTimer = 0.0,
    stableHold = 0.0,
    vehicleDynamics = VehicleDynamics.newState(),
    dynamicsValid = false,
    drivenSpinFiltered = 0.0,
    drivenGripBase = 0.0,
    drivenGripMin = 0.30,
    drivenGripMax = 0.88,
    drivenGripDecrease = 0.0,
    drivenGripFrontApplied = false,
    rearAIMultiplierApplied = false,
    rwdWheelspinTargetOmega = 0.0,
    powerOverPulseTimer = 0.0,
    powerOverCurveKey = nil
  }
end

-- Re-anchor Drift Mode after a shared open-route wrap or recovery teleport.
-- The main Driver state is separate; without this seed, Drift.updateAll()
-- keeps projecting against the car's pre-teleport progress and loses the route.
function Drift.seedCarProgress(index, segment, parameter)
  if not activeRoute then return false end
  local progress = Geometry.distanceAt(activeRoute, segment, parameter)
  if progress == nil then return false end
  local p = cars[index] or makeCarState()
  p.progress = progress
  p.progressSeg = segment
  p.progressT = clamp(parameter or 0.0, 0.0, 1.0)
  p.lostTimer = 0.0
  p.stuckTimer = 0.0
  p.offTrackTimer = 0.0
  p.recoveryWaiting = false
  p.recoveryLeadGap = math.huge
  p.offRouteLogged = false
  p.driftPhase = "APPROACH"
  p.phaseTimer = 0.0
  p.driftSign = 0
  p.transitionSign = 0
  p.lastTargetSlide = 0.0
  p.steer = 0.0
  p.yawRateFiltered = 0.0
  p.drivenSpinFiltered = 0.0
  p.rearSpinFiltered = 0.0
  p.slideEstablished = false
  p.powerOverPulseTimer = 0.0
  p.powerOverCurveKey = nil
  p.stationaryLeadIndex = nil
  p.stationaryLeadTimer = 0.0
  cars[index] = p
  return true
end

-- Shared with the Race recovery watchdog: Drift supplies its own route anchor
-- and real boundary-breach timer because Race's per-car route state is inactive.
function Drift.getRecoveryState(index)
  local p = cars[index]
  if not p then return nil end
  return {
    segment = p.progressSeg,
    parameter = p.progressT,
    offTrackTime = safe(p.offTrackTimer),
    trafficWaiting = p.recoveryWaiting == true
  }
end

local function movementDirection(car)
  local velocity = car and car.velocity
  local vx, vz = safe(velocity and velocity.x), safe(velocity and velocity.z)
  local moveX, moveZ = normalize(vx, vz)
  if safe(car and car.speedMs) < 4.0 or vx * vx + vz * vz < 1.0 then
    moveX, moveZ = normalize(safe(car and car.look and car.look.x),
      safe(car and car.look and car.look.z, 1))
  end
  return moveX, moveZ
end

-- Preview the next real corner as a continuous curvature segment.
-- Mild curvature is deliberately ignored; only a sustained, tight bend can
-- request the single handbrake initiation pulse.
local function previewDriftCorner(route, progress, currentSpeed)
  local step, horizon = 2.5, 120.0
  local threshold = 0.0015
  local runStart, runLength, peakK, peakSign = nil, 0.0, 0.0, 0
  local function finishRun()
    if runStart ~= nil and peakK >= threshold and runLength >= 10.0 then
      local targetSpeed = clamp(math.sqrt(DRIFT_PROFILE.lateralAccelLimit / peakK), 9.0, 52.0)
      return { distance = runStart, length = runLength, peakK = peakK,
        sign = peakSign, targetSpeed = targetSpeed }
    end
    return nil
  end
  local d = 0.0
  while d <= horizon do
    if not route.loop and progress + d > route.total then break end
    local sample = Geometry.sample(route, progress + d)
    if not sample then break end
    local k = safe(sample.k)
    local magnitude = math.abs(k)
    if magnitude >= threshold then
      if runStart == nil then
        runStart, runLength, peakK, peakSign = d, 0.0, magnitude, k >= 0 and 1 or -1
      else
        runLength = d - runStart
        if magnitude > peakK then peakK, peakSign = magnitude, k >= 0 and 1 or -1 end
      end
    elseif runStart ~= nil then
      local found = finishRun()
      if found then return found end
      runStart, runLength, peakK, peakSign = nil, 0.0, 0.0, 0
    end
    d = d + step
  end
  return finishRun()
end

-- Forward speed envelope: estimate the safe speed at every future curvature
-- sample, then propagate its braking-distance constraint back to the car.
local function planDriftSpeed(route, progress, bodyEnvelope)
  local step, horizon, maxSpeed = 5.0, DRIFT_PROFILE.planningDistance, 58.0
  local targetSpeed, limitingDistance, limitingCurvature = maxSpeed, horizon, 0.0
  local d = 0.0
  while d <= horizon do
    if not route.loop and progress + d > route.total then break end
    local sample = Geometry.sample(route, progress + d)
    if not sample then break end
    local magnitude = math.abs(safe(sample.k))
    if magnitude > 0.0015 then
      local curveSpeed = math.sqrt(DRIFT_PROFILE.lateralAccelLimit / magnitude)
      local left, right = roadBounds(route.nodes, route.leftBounds,
        route.rightBounds, route.loopRoute, sample)
      local usableWidth = math.max(0.0, right - left - 2.0 * bodyEnvelope)
      local widthFactor = clamp((usableWidth - 1.5) / 2.5, 0.55, 1.0)
      curveSpeed = clamp(curveSpeed * widthFactor, 8.0, maxSpeed)
      local allowedNow = math.sqrt(curveSpeed * curveSpeed +
        2.0 * DRIFT_PROFILE.brakingDecel * d)
      if allowedNow < targetSpeed then
        targetSpeed, limitingDistance, limitingCurvature =
          allowedNow, d, magnitude
      end
    end
    d = d + step
  end
  return clamp(targetSpeed, 8.0, maxSpeed), limitingDistance, limitingCurvature
end

local signedRouteGap
local scoreHUDHook = nil
local scoringEnabled = true
local scoreHUDX, scoreHUDY = nil, nil

local SCORE_CFG = {
  minSpeed = 7.5,
  minAngle = 0.26,
  maxAngle = 1.10,
  targetAngle = 0.58,
  baseRate = 150.0,
  maxMultiplier = 6.0,
  comboRampSeconds = 7.0,
  comboGrace = 0.75,
  offTrackGrace = 0.20,
  offTrackPenalty = 300,
  offTrackDrain = 50,
  donutPenalty = 350,
  donutYawThreshold = 1.00,
  donutSlipThreshold = 1.00,
  donutProgressRatio = 0.48,
  donutMinSpeed = 2.0,
  donutMaxSpeed = 12.0,
  donutCooldown = 3.0,
  spinoutPenalty = 250,
}

local function getScoreState(index, car)
  local p = scoreStates[index]
  if p then return p end
  local name = nil
  if car then
    local ok, value = pcall(function() return car:driverName() end)
    if ok and type(value) == "string" and value ~= "" then name = value end
  end
  if not name then
    name = index == 0 and "Игрок" or string.format("Бот %02d", index)
  end
  p = {
    index = index, name = name, total = 0, combo = 0, comboTime = 0,
    bestCombo = 0, driftTime = 0, penaltyPoints = 0, penalties = 0,
    donuts = 0, offTrackCount = 0, lastEvent = "",
    offTrackTimer = 0, offTrackActive = false, offTrackPenaltyTimer = 0,
    scoreLossFlash = 0, scoreFreezeTimer = 0, lastPenaltyAmount = 0,
    donutYaw = 0, donutCooldown = 0, spinoutActive = false,
    previousLookX = nil, previousLookZ = nil, previousSlip = nil,
    previousProgress = nil, invalidTimer = 0, lastSlip = 0,
  }
  scoreStates[index] = p
  return p
end

local function applyScorePenalty(p, amount, event)
  amount = math.max(0, safe(amount))
  p.total = p.total - amount
  p.penaltyPoints = p.penaltyPoints + amount
  p.penalties = p.penalties + 1
  p.combo = 0
  p.comboTime = 0
  p.invalidTimer = 0
  p.lastEvent = event
  p.scoreLossFlash = 0.85
  p.scoreFreezeTimer = 0.35
  p.lastPenaltyAmount = amount
end

local function updateScore(index, car, projection, dt)
  local p = getScoreState(index, car)
  local speed = math.max(0, safe(car.speedMs))
  p.scoreLossFlash = math.max(0, safe(p.scoreLossFlash) - dt)
  p.scoreFreezeTimer = math.max(0, safe(p.scoreFreezeTimer) - dt)
  local moveX, moveZ = movementDirection(car)
  local bodyX, bodyZ = normalize(
    safe(car.look and car.look.x), safe(car.look and car.look.z, 1))
  local slip = signedAngle(bodyX, bodyZ, moveX, moveZ)
  local absSlip = math.abs(slip)

  local yawRate = 0
  if p.previousLookX ~= nil and dt > 1e-4 then
    yawRate = signedAngle(p.previousLookX, p.previousLookZ, bodyX, bodyZ) / dt
  end
  p.previousLookX, p.previousLookZ = bodyX, bodyZ

  local offTrack = false
  local routeProgressRatio = 1.0
  if projection then
    local sample = Geometry.sample(activeRoute, projection.s) or projection
    local halfWidth = math.max(0.75, safe(car.aabbSize and car.aabbSize.x, 2.0) * 0.5)
    local halfLength = math.max(1.5, safe(car.aabbSize and car.aabbSize.z, 4.5) * 0.5)
    sample.seg, sample.t = projection.seg, projection.t
    sample.tx, sample.tz = projection.tx, projection.tz
    local left, right = roadBounds(activeRoute.nodes, activeRoute.leftBounds,
      activeRoute.rightBounds, activeRoute.loopRoute, sample)
    local bodyToRoute = signedAngle(projection.tx, projection.tz, bodyX, bodyZ)
    local bodyEnvelope = halfWidth * math.abs(math.cos(bodyToRoute)) +
      halfLength * math.abs(math.sin(bodyToRoute))
    -- Detect the car footprint crossing the recorded edge, not just its centre.
    local outerEdge = projection.lateral - bodyEnvelope < left - 0.10 or
      projection.lateral + bodyEnvelope > right + 0.10
    local detachedFromRoute = projection.distance > 4.0
    offTrack = outerEdge or detachedFromRoute

    if p.previousProgress ~= nil and dt > 1e-4 then
      local progressDelta = math.abs(signedRouteGap(p.previousProgress, projection.s))
      routeProgressRatio = progressDelta / math.max(0.1, speed * dt)
    end
    p.previousProgress = projection.s
  else
    offTrack = true
  end

  p.donutCooldown = math.max(0, p.donutCooldown - dt)
  local donutCandidate = speed >= SCORE_CFG.donutMinSpeed and
    speed <= SCORE_CFG.donutMaxSpeed and absSlip >= SCORE_CFG.donutSlipThreshold and
    math.abs(yawRate) >= SCORE_CFG.donutYawThreshold and
    routeProgressRatio <= 0.65
  if donutCandidate then
    p.donutYaw = p.donutYaw + math.abs(yawRate) * dt
  else
    p.donutYaw = math.max(0, p.donutYaw - dt * 2.0)
  end
  if p.donutYaw >= math.pi * 1.35 and p.donutCooldown <= 0 then
    applyScorePenalty(p, SCORE_CFG.donutPenalty, "ПОНЧИК")
    p.donuts = p.donuts + 1
    p.donutCooldown = SCORE_CFG.donutCooldown
    p.donutYaw = 0
  end

  local spinout = speed > 5.0 and absSlip >= 1.55 and
    (math.abs(yawRate) >= 0.75 or absSlip >= 1.90)
  if spinout and not p.spinoutActive then
    applyScorePenalty(p, SCORE_CFG.spinoutPenalty, "РАЗВОРОТ")
  end
  p.spinoutActive = spinout

  if offTrack then
    p.offTrackTimer = p.offTrackTimer + dt
    if p.offTrackTimer >= SCORE_CFG.offTrackGrace and not p.offTrackActive then
      p.offTrackActive = true
      p.offTrackPenaltyTimer = 0
      applyScorePenalty(p, SCORE_CFG.offTrackPenalty, "ВЫЛЕТ С ТРАССЫ")
      p.offTrackCount = p.offTrackCount + 1
    elseif p.offTrackActive then
      p.offTrackPenaltyTimer = p.offTrackPenaltyTimer + dt
      if p.offTrackPenaltyTimer >= 1.0 then
        local wholeSeconds = math.floor(p.offTrackPenaltyTimer)
        p.offTrackPenaltyTimer = p.offTrackPenaltyTimer - wholeSeconds
        local drain = SCORE_CFG.offTrackDrain * wholeSeconds
        p.total = p.total - drain
        p.penaltyPoints = p.penaltyPoints + drain
        p.scoreLossFlash = 0.85
        p.scoreFreezeTimer = 0.35
        p.lastPenaltyAmount = drain
        p.lastEvent = "ШТРАФ ЗА ВЫЛЕТ"
      end
    end
  else
    p.offTrackTimer = 0
    p.offTrackActive = false
    p.offTrackPenaltyTimer = 0
  end

  local validDrift = p.scoreFreezeTimer <= 0 and
    not offTrack and not donutCandidate and not spinout and
    speed >= SCORE_CFG.minSpeed and absSlip >= SCORE_CFG.minAngle and
    absSlip <= SCORE_CFG.maxAngle and math.abs(yawRate) < 2.8
  if validDrift then
    p.comboTime = p.comboTime + dt
    p.combo = math.min(SCORE_CFG.maxMultiplier,
      1.0 + p.comboTime / SCORE_CFG.comboRampSeconds)
    p.bestCombo = math.max(p.bestCombo, p.combo)
    -- Score depends on the measured body-to-velocity angle and uninterrupted
    -- time spent holding it. Wheelspin is intentionally not part of scoring.
    local angleError = math.abs(absSlip - SCORE_CFG.targetAngle)
    local angleQuality = clamp(1.0 - angleError / 0.48, 0.05, 1.0)
    local speedQuality = clamp(speed / 24.0, 0.65, 1.20)
    local stability = clamp(1.0 - math.abs(absSlip - safe(p.previousSlip, absSlip)) * 2.6,
      0.30, 1.0)
    stability = stability * clamp(1.0 - math.max(0, math.abs(yawRate) - 1.5) * 0.18,
      0.45, 1.0)
    local earned = SCORE_CFG.baseRate * angleQuality * speedQuality *
      stability * p.combo * dt
    p.total = p.total + earned
    p.driftTime = p.driftTime + dt
    p.lastEvent = "КОНТРОЛИРУЕМЫЙ ДРИФТ"
    p.invalidTimer = 0
  else
    p.invalidTimer = p.invalidTimer + dt
    if p.invalidTimer >= SCORE_CFG.comboGrace then
      p.combo = 0
      p.comboTime = 0
    end
  end
  p.previousSlip = absSlip
  p.lastSlip = absSlip
end

function Drift.getScoreboard()
  local result = {}
  for _, p in pairs(scoreStates) do
    result[#result + 1] = {
      index = p.index, name = p.name, total = math.floor(p.total + 0.5),
      combo = p.combo, bestCombo = p.bestCombo, driftTime = p.driftTime,
      penaltyPoints = math.floor(p.penaltyPoints + 0.5),
      penalties = p.penalties, donuts = p.donuts,
      offTrackCount = p.offTrackCount, lastEvent = p.lastEvent,
      scoreLossFlash = p.scoreLossFlash, lastPenaltyAmount = p.lastPenaltyAmount,
    }
  end
  table.sort(result, function(a, b)
    if a.total ~= b.total then return a.total > b.total end
    return a.index < b.index
  end)
  return result
end

local function drawScoreHUD()
  if not scoreHUDHook or not activeRoute then return end
  local uiState = ac.getUI()
  local screen = uiState and uiState.windowSize or vec2(1920, 1080)
  local width, height = 340, 286
  if scoreHUDX == nil then scoreHUDX = math.max(8, screen.x - width - 24) end
  if scoreHUDY == nil then scoreHUDY = math.max(8, screen.y * 0.24) end
  scoreHUDX = clamp(scoreHUDX, 0, math.max(0, screen.x - width))
  scoreHUDY = clamp(scoreHUDY, 0, math.max(0, screen.y - height))

  local ok = pcall(function()
    ui.beginTransparentWindow("RoutePilotDriftScoreHUD",
      vec2(scoreHUDX, scoreHUDY), vec2(width, height), true, true)
    ui.drawRectFilled(vec2(0, 0), vec2(width, height),
      rgbm(0.012, 0.018, 0.026, 0.91), 7)
    ui.drawRect(vec2(0, 0), vec2(width, height),
      rgbm(0.82, 0.48, 0.16, 0.96), 7, nil, 2)
    ui.setCursor(vec2(10, 5))
    ui.invisibleButton("##drift_score_drag", vec2(width - 20, 22))
    if ui.itemActive() then
      local delta = ui.mouseDelta()
      scoreHUDX = clamp(scoreHUDX + safe(delta.x), 0, math.max(0, screen.x - width))
      scoreHUDY = clamp(scoreHUDY + safe(delta.y), 0, math.max(0, screen.y - height))
    end
    ui.dwriteDrawTextClipped("DRIFT  /  SCOREBOARD", 16,
      vec2(12, 5), vec2(width - 12, 27),
      ui.Alignment.Start, ui.Alignment.Center, false, rgbm(1.0, 0.78, 0.48, 1))

    local player = scoreStates[0]
    ui.drawRectFilled(vec2(10, 34), vec2(width - 10, 83),
      rgbm(0.12, 0.085, 0.045, 0.72), 5)
    ui.dwriteDrawTextClipped("ВАШ СЧЁТ", 11,
      vec2(18, 38), vec2(130, 55),
      ui.Alignment.Start, ui.Alignment.Center, false, rgbm(0.9, 0.86, 0.78, 1))
    local playerFlash = player and safe(player.scoreLossFlash) > 0
    ui.dwriteDrawTextClipped(string.format("%d", player and math.floor(player.total + 0.5) or 0),
      24, vec2(18, 53), vec2(180, 80),
      ui.Alignment.Start, ui.Alignment.Center, false,
      playerFlash and rgbm(1.0, 0.12, 0.10, 1) or rgbm(1, 1, 1, 1))
    if playerFlash then
      ui.dwriteDrawTextClipped(string.format("-%d", player.lastPenaltyAmount or 0), 13,
        vec2(178, 54), vec2(260, 79), ui.Alignment.End, ui.Alignment.Center,
        false, rgbm(1.0, 0.12, 0.10, 1))
    end
    ui.dwriteDrawTextClipped(string.format("КОМБО  x%.2f", player and player.combo or 0),
      13, vec2(185, 42), vec2(width - 18, 60),
      ui.Alignment.End, ui.Alignment.Center, false, rgbm(1.0, 0.78, 0.48, 1))
    ui.dwriteDrawTextClipped(string.format("ЛУЧШЕЕ  x%.2f   ШТРАФЫ  %d",
      player and player.bestCombo or 0, player and player.penaltyPoints or 0),
      10, vec2(150, 61), vec2(width - 18, 78),
      ui.Alignment.End, ui.Alignment.Center, false, rgbm(0.82, 0.84, 0.87, 1))

    ui.dwriteDrawTextClipped("МЕСТО   ПИЛОТ                         ОЧКИ       КОМБО",
      10, vec2(14, 91), vec2(width - 14, 109),
      ui.Alignment.Start, ui.Alignment.Center, false, rgbm(0.65, 0.70, 0.76, 1))
    ui.drawLine(vec2(12, 111), vec2(width - 12, 111),
      rgbm(0.62, 0.40, 0.18, 0.75), 1)
    local board = Drift.getScoreboard()
    local rows = math.min(7, #board)
    for row = 1, rows do
      local item = board[row]
      local y = 114 + (row - 1) * 22
      if item.index == 0 then
        ui.drawRectFilled(vec2(10, y), vec2(width - 10, y + 20),
          rgbm(0.22, 0.14, 0.055, 0.66), 3)
      elseif row % 2 == 0 then
        ui.drawRectFilled(vec2(10, y), vec2(width - 10, y + 20),
          rgbm(0.08, 0.10, 0.13, 0.48), 3)
      end
      local name = string.sub(item.name or "AI", 1, 22)
      ui.dwriteDrawTextClipped(string.format("%d", row), 11,
        vec2(16, y + 1), vec2(40, y + 19),
        ui.Alignment.Start, ui.Alignment.Center, false, rgbm(0.78, 0.80, 0.84, 1))
      ui.dwriteDrawTextClipped(name, 11,
        vec2(42, y + 1), vec2(202, y + 19),
        ui.Alignment.Start, ui.Alignment.Center, false,
        item.index == 0 and rgbm(1.0, 0.82, 0.52, 1) or rgbm(0.92, 0.94, 0.97, 1))
      local rowFlash = safe(item.scoreLossFlash) > 0
      ui.dwriteDrawTextClipped(string.format("%d", item.total), 11,
        vec2(204, y + 1), vec2(274, y + 19),
        ui.Alignment.End, ui.Alignment.Center, false,
        rowFlash and rgbm(1.0, 0.12, 0.10, 1) or rgbm(1, 1, 1, 1))
      ui.dwriteDrawTextClipped(string.format("x%.1f", item.combo), 11,
        vec2(278, y + 1), vec2(width - 15, y + 19),
        ui.Alignment.End, ui.Alignment.Center, false, rgbm(1.0, 0.78, 0.48, 1))
    end
    ui.dwriteDrawTextClipped(
      "ВЫЛЕТ: -300 + -50/с  |  ПОНЧИК: -350  |  РАЗВОРОТ: -250",
      9, vec2(12, height - 19), vec2(width - 12, height - 4),
      ui.Alignment.Center, ui.Alignment.Center, false, rgbm(0.82, 0.75, 0.66, 1))
    ui.endTransparentWindow()
  end)
  if not ok then pcall(ui.endTransparentWindow) end
end

function Drift.setScoringEnabled(enabled)
  scoringEnabled = enabled == true
  scoreStates = {}
  if not scoringEnabled then Drift.setHUDEnabled(false) end
  return true
end

function Drift.setHUDEnabled(enabled)
  enabled = enabled == true
  if not scoringEnabled then enabled = false end
  if not enabled then
    if scoreHUDHook and scoreHUDHook.dispose then
      pcall(scoreHUDHook.dispose, scoreHUDHook)
    end
    scoreHUDHook = nil
    return true
  end
  if scoreHUDHook then return true end
  scoreStates = {}
  if type(ui) ~= "table" or type(ui.onExclusiveHUD) ~= "function" then
    return false, "CSP не предоставляет постоянную отрисовку HUD"
  end
  local ok, hook = pcall(ui.onExclusiveHUD, function(mode)
    if mode == "game" then drawScoreHUD() end
    return false
  end)
  if not ok or not hook then return false, tostring(hook or "HUD hook unavailable") end
  scoreHUDHook = hook
  return true
end

signedRouteGap = function(fromS, toS)
  local gap = toS - fromS
  if activeRoute and activeRoute.loop and activeRoute.total > 0 then
    if gap > activeRoute.total * 0.5 then gap = gap - activeRoute.total end
    if gap < -activeRoute.total * 0.5 then gap = gap + activeRoute.total end
  end
  return gap
end

local function updateCar(index, car, sim, frameProjections, dt, log, recover, paceLeaderIndex)
  local p = cars[index]
  if not p then
    -- Use the same complete state factory as route seeding. The old inline
    -- table omitted drivenSpinFiltered, causing a nil-arithmetic exception
    -- on the first controller update before any controls were written.
    p = makeCarState()
    p.lastTargetSlide = 0.0
    p.rearGripApplied = false
    p.rearGripDecrease = 0.0
    p.gripUpdateTimer = 0.0
    p.stableHold = 0.0
    cars[index] = p
  end

  applyCarProfile(index, p, car)
  if not p.vehicleDynamics then p.vehicleDynamics = VehicleDynamics.newState() end
  local dynamicsOK, dynamicsSample = pcall(VehicleDynamics.measure, car, p.vehicleDynamics)
  p.dynamicsValid = dynamicsOK and dynamicsSample ~= nil and p.vehicleDynamics.valid == true
  -- A failed optional physics setter must never immobilise the car. The
  -- drift controller remains live using steering, throttle and yaw feedback;
  -- CSP grip/TC adjustments are enhancements, not a movement permission gate.
  if not p.profileApplied and p.gripFailureLogged and
      not p.profileFailureLogged and log then
    log("DRIFT_PHYSICS_PARTIAL id=%d rear_grip_applied=%s tc_applied=%s fallback=active",
      index, tostring(p.rearGripApplied == true), tostring(p.tcApplied == true))
    p.profileFailureLogged = true
  end
  if p.profileLogPending and log then
    log("DRIFT_PROFILE_APPLIED id=%d tc_off=%s rear_grip=%.2f control=rear_spin_yaw_path",
      index, tostring(p.tcDisabled == true), safe(p.rearGripDecrease))
    p.profileLogPending = false
  end

  p.edgeRecoveryCooldown = math.max(0.0, safe(p.edgeRecoveryCooldown) - dt)
  p.retireT = p.retireT + dt
  if p.retireT >= 2.0 then
    p.retireT = 0
    if physics and physics.preventAIFromRetiring then
      pcall(physics.preventAIFromRetiring, index)
    end
  end

  local speed = math.max(0.0, safe(car.speedMs))
  local moveX, moveZ = movementDirection(car)
  local projection = frameProjections and frameProjections[index] or nil
  if not projection then
    projection = Geometry.project(activeRoute, car.position, p.progress,
      {x=moveX, z=moveZ}, speed, dt, p.progress ~= nil)
  end
  if not projection and p.progress ~= nil then
    projection = Geometry.project(activeRoute, car.position, nil,
      {x=moveX, z=moveZ}, speed, dt, false)
  end

  -- Keep the route reference through ordinary projection loss. If no safe
  -- projection can be recovered, brake and request a clear forward recovery
  -- point instead of accelerating without a trustworthy path.
  if not projection then
    local advance = p.progress and math.max(0.0, speed * dt) or 0.0
    local fallbackS = (p.progress or 0.0) + advance
    local fallback = Geometry.sample(activeRoute, fallbackS)
    if fallback then
      local dx, dz = car.position.x - fallback.x, car.position.z - fallback.z
      projection = {
        s = fallback.s, seg = fallback.seg, t = fallback.t,
        tx = fallback.tx, tz = fallback.tz,
        lateral = dx * (-fallback.tz) + dz * fallback.tx,
        distance = math.sqrt(dx * dx + dz * dz)
      }
    end
  end

  if not projection then
    p.lostTimer = p.lostTimer + dt
    -- A temporary projection failure is not proof that the car left the track.
    -- Never teleport from this branch: preserve the car's world position and
    -- let the route tracker reacquire on subsequent frames.
    local ok, controls = pcall(ac.overrideCarControls, index)
    if ok and controls then
      controls.combineAxis = false
      controls.steer = 0.0
      -- Projection loss is a temporary navigation fault, not a reason to
      -- latch the car at full brake. Keep a low-speed crawl so the next frame
      -- can reacquire the saved route; recovery is still attempted above.
      controls.gas = speed < 2.0 and 0.16 or 0.0
      controls.brake = speed > 3.0 and 0.10 or 0.0
      controls.handbrake = 0.0
    end
    return
  end

  if projection.distance > 4.0 then
    p.lostTimer = p.lostTimer + dt
    -- Distance from the centreline alone is not an off-track test: a wide
    -- drift angle can exceed it while the complete car footprint is in bounds.
    -- Do not teleport here; boundary control below steers the car back.
    if log and not p.offRouteLogged then
      log("DRIFT_OFF_ROUTE id=%d distance=%.2f lateral=%.2f action=continue_driving",
        index, projection.distance, projection.lateral)
      p.offRouteLogged = true
    end
  else
    p.lostTimer = 0.0
    p.offRouteLogged = false
  end

  p.progress = projection.s
  p.progressSeg = projection.seg
  p.progressT = projection.t

  -- Tandem traffic: every AI car follows the next car on the recorded route.
  -- Moving cars are never passed. A stopped car can only be bypassed laterally
  -- after a sustained stop and only when the full vehicle envelope fits.
  local lead = nil
  local leadGap = math.huge
  if sim then
    for otherIndex = 0, sim.carsCount - 1 do
      if otherIndex ~= index then
        local other = ac.getCar(otherIndex)
        if other and other.isActive and not (activeRoute.loop and index == paceLeaderIndex and other.isAIControlled) then
          local otherProjection = frameProjections and frameProjections[otherIndex] or nil
          if not otherProjection then
            local otherState = cars[otherIndex]
            local otherMoveX, otherMoveZ = movementDirection(other)
            otherProjection = Geometry.project(activeRoute, other.position,
              otherState and otherState.progress or nil,
              {x=otherMoveX, z=otherMoveZ},
              math.max(0.0, safe(other.speedMs)), dt,
              otherState ~= nil and otherState.progress ~= nil)
          end
          local gap, otherLateral, otherProgress = nil, nil, nil
          if otherProjection and otherProjection.distance <= 14.0 and
              math.abs(otherProjection.lateral) <= 8.0 then
            gap = signedRouteGap(projection.s, otherProjection.s)
            otherLateral = otherProjection.lateral
            otherProgress = otherProjection.s
          else
            -- Do not ignore a spun or displaced car just because its route
            -- projection is far away: inspect its physical position ahead.
            local dx = safe(other.position and other.position.x) -
              safe(car.position and car.position.x)
            local dz = safe(other.position and other.position.z) -
              safe(car.position and car.position.z)
            local forward = dx * projection.tx + dz * projection.tz
            local lateral = projection.lateral + dx * (-projection.tz) +
              dz * projection.tx
            local otherHalfWidth = math.max(0.75,
              safe(other.aabbSize and other.aabbSize.x, 2.0) * 0.5)
            local ownHalfWidth = math.max(0.75,
              safe(car.aabbSize and car.aabbSize.x, 2.0) * 0.5)
            if forward > 0.5 and forward < 90.0 and
                math.abs(lateral) <= ownHalfWidth + otherHalfWidth + 3.0 then
              gap = forward
              otherLateral = lateral
              otherProgress = projection.s + forward
            end
          end
          if gap and gap > 0.5 and gap < 100.0 and gap < leadGap then
            leadGap = gap
            lead = {
              index = otherIndex,
              gap = gap,
              speed = math.max(0.0, safe(other.speedMs)),
              lateral = otherLateral,
              progress = otherProgress,
              halfWidth = math.max(0.75,
                safe(other.aabbSize and other.aabbSize.x, 2.0) * 0.5),
            }
          end
        end
      end
    end
  end

  p.recoveryLeadGap = lead and lead.gap or math.huge
  p.recoveryWaiting = lead ~= nil and lead.gap < 20.0

  -- A recovery teleport is allowed only after a physical standstill is
  -- confirmed over time. Route projection errors, drift angle and boundary
  -- warnings are deliberately not sufficient. A nearby car means convoy
  -- queueing, so the follower must wait rather than respawn.
  p.stuckRetryTimer = math.max(0.0, safe(p.stuckRetryTimer) - dt)
  local clearOfConvoyQueue = not lead or lead.gap > 20.0
  local possiblePhysicalStall = projection ~= nil and speed < 0.50 and
    clearOfConvoyQueue
  if possiblePhysicalStall then
    if p.stuckSampleX == nil or p.stuckSampleZ == nil then
      p.stuckSampleX = safe(car.position and car.position.x)
      p.stuckSampleZ = safe(car.position and car.position.z)
      p.stuckSampleTimer = 0.0
    else
      p.stuckSampleTimer = safe(p.stuckSampleTimer) + dt
      if p.stuckSampleTimer >= 2.0 then
        local dx = safe(car.position and car.position.x) - p.stuckSampleX
        local dz = safe(car.position and car.position.z) - p.stuckSampleZ
        local moved = math.sqrt(dx * dx + dz * dz)
        if moved <= 0.35 then
          p.stuckTimer = safe(p.stuckTimer) + p.stuckSampleTimer
        else
          p.stuckTimer = 0.0
        end
        p.stuckSampleX = safe(car.position and car.position.x)
        p.stuckSampleZ = safe(car.position and car.position.z)
        p.stuckSampleTimer = 0.0
      end
    end
  else
    p.stuckTimer = 0.0
    p.stuckSampleTimer = 0.0
    p.stuckSampleX = safe(car.position and car.position.x)
    p.stuckSampleZ = safe(car.position and car.position.z)
  end

  -- Require ten seconds of repeated near-zero movement (about twelve seconds
  -- wall time including the first sample). Retry only if the forward recovery
  -- callback cannot find a safe point. Successful recovery re-anchors progress.
  if p.stuckTimer >= 10.0 and p.stuckRetryTimer <= 0.0 and
      type(recover) == "function" then
    local ok, rescued = pcall(recover, index, car, projection.seg, projection.t)
    if ok and rescued then
      if log then
        log("DRIFT_STUCK_RECOVERY id=%d still=%.1f lead_gap=%.1f",
          index, p.stuckTimer, lead and lead.gap or -1.0)
      end
      p.stuckTimer = 0.0
      p.stuckRetryTimer = 5.0
      return
    end
    p.stuckRetryTimer = 3.0
    if log then
      log("DRIFT_STUCK_RECOVERY_FAILED id=%d still=%.1f callback_ok=%s",
        index, p.stuckTimer, tostring(ok))
    end
  end

  if lead and lead.speed < 0.75 then
    if p.stationaryLeadIndex == lead.index then
      p.stationaryLeadTimer = (p.stationaryLeadTimer or 0.0) + dt
    else
      p.stationaryLeadIndex = lead.index
      p.stationaryLeadTimer = 0.0
    end
  else
    p.stationaryLeadIndex = nil
    p.stationaryLeadTimer = 0.0
  end

  -- The route controls the velocity vector. The body is deliberately aimed
  -- away from that vector by the requested slip angle. Steering tracks this
  -- body-heading target and damps yaw; it is not used as a path-following
  -- command that tries to point the nose down the route.
  local lookAhead = clamp(7.0 + speed * 0.30, 7.0, 22.0)
  local routeAhead = Geometry.sample(activeRoute, projection.s + lookAhead) or projection
  local routeTx, routeTz = normalize(routeAhead.tx, routeAhead.tz)
  local routeCurvature = safe(routeAhead.k)

  local cornerPreview = previewDriftCorner(activeRoute, projection.s, speed)
  local previewIsNear = cornerPreview ~= nil and
    cornerPreview.distance <= clamp(speed * 1.10, 18.0, 40.0)
  local driftTurnActive = previewIsNear or math.abs(routeCurvature) >= 0.0015
  local driftTurnSign = previewIsNear and cornerPreview.sign or
    (math.abs(routeCurvature) >= 0.0015 and (routeCurvature > 0 and 1 or -1) or p.driftSign)

  local bodyX = safe(car.look and car.look.x)
  local bodyZ = safe(car.look and car.look.z, 1.0)
  bodyX, bodyZ = normalize(bodyX, bodyZ)

  local velocity = car.velocity
  local velocityX = safe(velocity and velocity.x)
  local velocityZ = safe(velocity and velocity.z)
  local lateralVelocity = velocityX * (-projection.tz) +
    velocityZ * projection.tx
  -- Drift angle is the angle between the car body and its actual centre-of-mass
  -- velocity. Rear-axle velocity includes the yaw contribution at the axle and
  -- is not interchangeable with body-to-velocity sideslip.
  local actualSlip = signedAngle(bodyX, bodyZ, moveX, moveZ)
  local rearTyreSlip = p.dynamicsValid and
    safe(p.vehicleDynamics.rearNdSlip) or 0.0
  if math.abs(actualSlip) >= 0.16 and
      (p.rearSpinFiltered >= 0.12 or rearTyreSlip >= 0.70) then
    p.slideEstablished = true
  end

  -- Drift initiation and transitions are state-driven, not timer-only.
  -- A flip is permitted only after a stable hold, with speed and road room;
  -- loss of control sends the car into a recovery phase instead of a donut.
  p.phaseTimer = p.phaseTimer + dt
  local targetSlide = 0.0
  if p.driftPhase == "APPROACH" then
    targetSlide = 0.0
    if speed >= 6.0 then
      p.driftPhase = "INITIATE"
      p.phaseTimer = 0.0
      if driftTurnActive then
        p.driftSign = driftTurnSign
      elseif p.driftSign == 0 then
        p.driftSign = 1
      end
    end
  elseif p.driftPhase == "INITIATE" then
    local t = clamp(p.phaseTimer / DRIFT_PROFILE.initiateDuration, 0.0, 1.0)
    local eased = t * t * (3.0 - 2.0 * t)
    local cornerSign = driftTurnActive and driftTurnSign or p.driftSign
    local slideAngle = driftTurnActive and
      DRIFT_PROFILE.cornerSlideAngle or DRIFT_PROFILE.straightSlideAngle
    targetSlide = cornerSign * slideAngle * eased
    if t >= 1.0 then
      p.driftPhase = "HOLD"
      p.phaseTimer = 0.0
      p.stableHold = 0.0
    end
  elseif p.driftPhase == "HOLD" then
    local inCorner = driftTurnActive
    local cornerSign = driftTurnSign
    if inCorner then p.driftSign = cornerSign end
    targetSlide = (inCorner and cornerSign or p.driftSign) *
      (inCorner and DRIFT_PROFILE.cornerSlideAngle or DRIFT_PROFILE.straightSlideAngle)
    local yawMagnitude = math.abs(p.yawRateFiltered or 0.0)
    if speed > 8.0 and math.abs(actualSlip - targetSlide) < 0.13 and
        yawMagnitude < 1.15 then
      p.stableHold = p.stableHold + dt
    else
      p.stableHold = 0.0
    end
    -- Do not alternate drift direction on straights. The old timer-driven
    -- left/right transition created visible steering twitches without a corner.
  elseif p.driftPhase == "TRANSITION" then
    local t = clamp(p.phaseTimer / DRIFT_PROFILE.transitionDuration, 0.0, 1.0)
    local eased = t * t * (3.0 - 2.0 * t)
    targetSlide = p.driftSign * DRIFT_PROFILE.straightSlideAngle * (1.0 - 2.0 * eased)
    if t >= 1.0 then
      p.driftSign = -p.driftSign
      p.driftPhase = "HOLD"
      p.phaseTimer = 0.0
      p.stableHold = 0.0
      targetSlide = p.driftSign * DRIFT_PROFILE.straightSlideAngle
    end
  else -- RECOVER
    -- Keep a small, curvature-aligned drift target while recovering in a bend.
    -- Snapping targetSlide to zero created a large slideRate impulse that
    -- fought the countersteer precisely when the car was near the boundary.
    if driftTurnActive then
      targetSlide = driftTurnSign * 0.30
    else
      targetSlide = (p.driftSign or 0) * DRIFT_PROFILE.straightSlideAngle * 0.35
    end
    if math.abs(actualSlip) < 0.12 and
        math.abs(p.yawRateFiltered or 0.0) < 0.40 and speed > 5.0 then
      p.driftPhase = "INITIATE"
      p.phaseTimer = 0.0
      p.driftSign = actualSlip >= 0 and 1 or -1
    end
  end

  local slideRate = 0.0
  if dt > 1e-4 then
    slideRate = clamp((targetSlide - p.lastTargetSlide) / dt, -1.20, 1.20)
  end
  -- The final slide-rate is committed after the boundary safety checks.

  -- Recompute the real vehicle footprint at its current slip angle. The
  -- saved left/right boundaries are the hard corridor; they are never widened.
  local halfWidth = math.max(0.75, safe(car.aabbSize and car.aabbSize.x, 2.0) * 0.5)
  local halfLength = math.max(1.5, safe(car.aabbSize and car.aabbSize.z, 4.5) * 0.5)
  local bodyToRoute = signedAngle(projection.tx, projection.tz, bodyX, bodyZ)
  local actualBodyEnvelope = halfWidth * math.abs(math.cos(bodyToRoute)) +
    halfLength * math.abs(math.sin(bodyToRoute)) + 0.30
  local commandedBodyEnvelope = halfWidth * math.abs(math.cos(targetSlide)) +
    halfLength * math.abs(math.sin(targetSlide)) + 0.35
  local bodyEnvelope = math.max(actualBodyEnvelope, commandedBodyEnvelope)
  local boundsSample = Geometry.sample(activeRoute, projection.s) or projection
  boundsSample.seg, boundsSample.t = projection.seg, projection.t
  boundsSample.tx, boundsSample.tz = projection.tx, projection.tz
  local boundLeft, boundRight = roadBounds(activeRoute.nodes,
    activeRoute.leftBounds, activeRoute.rightBounds, activeRoute.loopRoute, boundsSample)
  local safeMin = boundLeft + bodyEnvelope
  local safeMax = boundRight - bodyEnvelope
  if safeMin > safeMax then
    local center = (safeMin + safeMax) * 0.5
    safeMin, safeMax = center, center
  end

  -- Predict the swept path farther ahead than one physics frame. Keep an
  -- additional reserve for steering delay, body rotation and tyre response.
  local predictedLateral = projection.lateral + lateralVelocity * 0.75
  local targetLateral = clamp(0.0, safeMin + 0.35, safeMax - 0.35)
  if safeMin + 0.35 > safeMax - 0.35 then
    targetLateral = (safeMin + safeMax) * 0.5
  end
  local edgeRoomLeft = predictedLateral - safeMin
  local edgeRoomRight = safeMax - predictedLateral
  local edgeRoom = math.min(edgeRoomLeft, edgeRoomRight)
  local outwardLateralSpeed = edgeRoomLeft <= edgeRoomRight and
    math.max(0.0, -lateralVelocity) or math.max(0.0, lateralVelocity)
  local timeToEdge = outwardLateralSpeed > 0.25 and
    edgeRoom / outwardLateralSpeed or math.huge
  local hardBoundaryBreach = projection.lateral < safeMin - 0.25 or
    projection.lateral > safeMax + 0.25
  -- edgeRoom is measured AFTER subtracting the complete car footprint.
  -- A narrow but valid road must reduce speed, not trigger a permanent stop.
  local boundaryEmergency = hardBoundaryBreach or edgeRoom < 0.20 or
    timeToEdge < 0.35
  p.offTrackTimer = hardBoundaryBreach and
    (safe(p.offTrackTimer) + dt) or 0.0
  -- Centreline distance and ordinary drift angle are not boundary failures.
  -- Teleporting is not a valid correction for a transient projection/edge error.

  if boundaryEmergency then
    -- Fade the requested angle as clearance shrinks; only a real footprint
    -- breach cancels it completely. Avoid snapping every car out of a drift.
    if hardBoundaryBreach then
      targetSlide = 0.0
    else
      targetSlide = targetSlide * clamp(edgeRoom / 0.75, 0.20, 1.0)
    end
    p.driftPhase = "RECOVER"
    p.phaseTimer = 0.0
    p.stableHold = 0.0
  end

  -- Activate a pass only for a car that has remained virtually motionless.
  -- The chosen offset is a real lateral position inside the recorded bounds;
  -- no synthetic road width or lane outside the corridor is ever created.
  if p.bypassObstacleIndex ~= nil then
    local obstacle = ac.getCar(p.bypassObstacleIndex)
    local obstacleStillStopped = obstacle and obstacle.isActive and
      math.max(0.0, safe(obstacle.speedMs)) < 0.75
    local bypassGap = signedRouteGap(projection.s, p.bypassObstacleProgress or projection.s)
    if not obstacleStillStopped then
      if log then
        log("DRIFT_STATIC_BYPASS_CANCEL id=%d obstacle=%d reason=obstacle_moving_or_gone",
          index, p.bypassObstacleIndex)
      end
      p.bypassObstacleIndex = nil
      p.bypassObstacleProgress = nil
      p.bypassOffset = nil
      p.bypassReleaseLogged = false
    elseif bypassGap < -12.0 then
      if log then log("DRIFT_STATIC_BYPASS_CLEAR id=%d obstacle=%d",
        index, p.bypassObstacleIndex) end
      p.bypassObstacleIndex = nil
      p.bypassObstacleProgress = nil
      p.bypassOffset = nil
      p.bypassReleaseLogged = false
    end
  end

  if not p.bypassObstacleIndex and lead and lead.speed < 0.75 and
      (p.stationaryLeadTimer or 0.0) >= 1.0 then
    local clearance = halfWidth + lead.halfWidth + 0.90
    local leftCandidate = lead.lateral + clearance
    local rightCandidate = lead.lateral - clearance
    local leftFits = leftCandidate >= safeMin + 0.55 and
      leftCandidate <= safeMax - 0.55
    local rightFits = rightCandidate >= safeMin + 0.55 and
      rightCandidate <= safeMax - 0.55

    local function sideIsFree(candidate, obstacleIndex)
      if not candidate then return false end
      for otherIndex = 0, sim.carsCount - 1 do
        if otherIndex ~= index and otherIndex ~= obstacleIndex then
          local other = ac.getCar(otherIndex)
          if other and other.isActive then
            local otherProjection = frameProjections and frameProjections[otherIndex] or nil
            if not otherProjection then
              local otherState = cars[otherIndex]
              local otherMoveX, otherMoveZ = movementDirection(other)
              otherProjection = Geometry.project(activeRoute, other.position,
                otherState and otherState.progress or nil,
                {x=otherMoveX, z=otherMoveZ},
                math.max(0.0, safe(other.speedMs)), dt,
                otherState ~= nil and otherState.progress ~= nil)
            end
            local longitudinal, otherLateral = nil, nil
            if otherProjection and otherProjection.distance <= 14.0 then
              longitudinal = signedRouteGap(lead.progress, otherProjection.s)
              otherLateral = otherProjection.lateral
            else
              local passSample = Geometry.sample(activeRoute, lead.progress)
              if passSample and other.position then
                local dx = safe(other.position.x) - passSample.x
                local dz = safe(other.position.z) - passSample.z
                longitudinal = dx * passSample.tx + dz * passSample.tz
                otherLateral = dx * (-passSample.tz) + dz * passSample.tx
              end
            end
            if longitudinal and otherLateral and
                math.abs(longitudinal) <= 45.0 and
                math.abs(otherLateral - candidate) <
                  halfWidth + math.max(0.75,
                    safe(other.aabbSize and other.aabbSize.x, 2.0) * 0.5) + 1.0 then
              return false
            end
          end
        end
      end
      return true
    end

    local leftFree = leftFits and sideIsFree(leftCandidate, lead.index)
    local rightFree = rightFits and sideIsFree(rightCandidate, lead.index)
    local chosen = nil
    if leftFree and rightFree then
      chosen = (safeMax - leftCandidate) >= (rightCandidate - safeMin) and
        leftCandidate or rightCandidate
    elseif leftFree then
      chosen = leftCandidate
    elseif rightFree then
      chosen = rightCandidate
    end
    if chosen then
      p.bypassObstacleIndex = lead.index
      p.bypassObstacleProgress = lead.progress
      p.bypassOffset = chosen
      p.bypassReleaseLogged = false
      if log then
        log("DRIFT_STATIC_BYPASS_START id=%d obstacle=%d side=%s offset=%.2f gap=%.1f bounds=[%.2f,%.2f]",
          index, lead.index, chosen > lead.lateral and "LEFT" or "RIGHT",
          chosen, lead.gap, safeMin, safeMax)
      end
    elseif log and not p.staticBypassBlockedLogged then
      log("DRIFT_STATIC_BYPASS_BLOCKED id=%d obstacle=%d gap=%.1f bounds=[%.2f,%.2f] action=queue",
        index, lead.index, lead.gap, safeMin, safeMax)
      p.staticBypassBlockedLogged = true
    end
  end

  if p.bypassObstacleIndex ~= nil then
    local bypassGap = signedRouteGap(projection.s, p.bypassObstacleProgress or projection.s)
    local blend
    if bypassGap >= 0.0 then
      local t = clamp((18.0 - bypassGap) / 12.0, 0.0, 1.0)
      blend = t * t * (3.0 - 2.0 * t)
    else
      local t = clamp(1.0 - (-bypassGap / 12.0), 0.0, 1.0)
      blend = t * t * (3.0 - 2.0 * t)
    end
    targetLateral = clamp((p.bypassOffset or 0.0) * blend,
      safeMin + 0.15, safeMax - 0.15)
    p.bypassReleaseLogged = true
  end

  local lateralError = predictedLateral - targetLateral

  -- A small desired velocity-heading correction brings the velocity vector
  -- back toward the corridor centre. The correction grows before the car
  -- reaches a boundary, and is clamped so it cannot create a snap turn.
  local velocityHeadingCorrection
  if boundaryEmergency then
    velocityHeadingCorrection = clamp(
      -math.atan(0.34 * lateralError + 0.22 * lateralVelocity),
      -0.72, 0.72)
  else
    velocityHeadingCorrection = clamp(
      -math.atan(0.18 * lateralError + 0.10 * lateralVelocity),
      -0.48, 0.48)
  end
  local desiredVelocityX, desiredVelocityZ =
    rotate(routeTx, routeTz, velocityHeadingCorrection)
  local desiredBodyX, desiredBodyZ =
    rotate(desiredVelocityX, desiredVelocityZ, -targetSlide)
  local bodyHeadingError = signedAngle(
    bodyX, bodyZ, desiredBodyX, desiredBodyZ)

  -- The yaw-rate feed-forward follows route curvature and the scheduled
  -- change of drift angle. Heading feedback only stabilizes the body around
  -- that target; it does not replace the velocity-path objective above.
  -- Close the loop on measured body-to-velocity slip, not only the
  -- scheduled angle. If the rear stops sliding, request more yaw; if the
  -- measured slip exceeds target, catch it with the opposite yaw command.
  local slipError = targetSlide - actualSlip
  local yawRateTarget = routeCurvature * speed - slideRate +
    bodyHeadingError * 2.2 - slipError * 2.0
  local yawRate = -safe(car.localAngularVelocity and
    car.localAngularVelocity.y)
  local yawAlpha = clamp(dt / (0.10 + math.max(0.0, dt)), 0.0, 1.0)
  p.yawRateFiltered = p.yawRateFiltered +
    (yawRate - p.yawRateFiltered) * yawAlpha
  local yawRateError = yawRateTarget - p.yawRateFiltered

  -- Countersteer is essential even when yaw rate is already near zero:
  -- the front wheels must point back toward the velocity vector to catch the
  -- sliding rear axle. The yaw-rate term damps rotation; it is not the whole
  -- steering command.
  -- Follow the desired body heading with the same pure-pursuit geometry
  -- used by the proven Race controller. The target already includes route
  -- curvature, lateral recovery and the requested drift angle. Using rear
  -- axle slip as a second independent steering command can oppose the path
  -- objective and leave the car circling or driving away from the route.
  local pursuitCurvature = 2.0 * math.sin(bodyHeadingError) /
    math.max(6.0, lookAhead)
  local pathSteer = pursuitCurvature * 4.5
  local yawCorrection = yawRateError * 4.5 / math.max(10.0, speed)
  local steeringScale = 1.0
  if p.dynamicsValid then
    local steerLock = safe(p.vehicleDynamics.steerLockDeg)
    local wheelbase = safe(p.vehicleDynamics.wheelbase)
    if steerLock > 1.0 then steeringScale = clamp(450.0 / steerLock, 0.65, 1.40) end
    if wheelbase > 0.5 then
      steeringScale = steeringScale * clamp(wheelbase / 2.5, 0.80, 1.20)
    end
  end
  local frontSlipLoad = p.dynamicsValid and safe(p.vehicleDynamics.frontNdSlip) or 0.0
  local frontSaturation = frontSlipLoad > 1.05 and
    clamp(1.0 - (frontSlipLoad - 1.05) * 0.22, 0.62, 1.0) or 1.0
  local requestedSteer = clamp(
    (pathSteer + yawCorrection) * steeringScale * frontSaturation,
    -0.82, 0.82)
  local steerAlpha = clamp(dt / (0.09 + math.max(0.0, dt)), 0.0, 1.0)
  local steerStep = clamp(
    (requestedSteer - p.steer) * steerAlpha, -3.2 * dt, 3.2 * dt)
  p.steer = clamp(p.steer + steerStep, -0.82, 0.82)

  -- Keep drive torque available to create/maintain rear slip. Once rear
  -- wheelspin is excessive, unload torque smoothly instead of braking.
  local drivenSpin = readDrivenWheelspin(car)
  local spinAlpha = clamp(dt / (0.16 + math.max(0.0, dt)), 0.0, 1.0)
  p.drivenSpinFiltered = p.drivenSpinFiltered +
    (drivenSpin - p.drivenSpinFiltered) * spinAlpha
  p.rearSpinFiltered = p.drivenSpinFiltered
  local rpmLimiter = safe(car.rpmLimiter)
  local rpm = safe(car.rpm)
  local rpmNorm = rpmLimiter > 1000.0 and rpm / rpmLimiter or 0.0
  p.rpmNorm = rpmNorm
  p.gearShiftCooldown = math.max(0.0, safe(p.gearShiftCooldown) - dt)
  p.gearRequestTimer = math.max(0.0, safe(p.gearRequestTimer) - dt)
  local currentGear = math.floor(safe(car.gear))
  local gearCount = math.floor(safe(car.gearCount))
  if p.gearRequest and currentGear == p.gearRequest then
    p.gearRequest = nil
    p.gearRequestTimer = 0.0
  elseif p.gearRequestTimer <= 0.0 then
    p.gearRequest = nil
  end
  if rpmLimiter > 1000.0 and gearCount >= 2 and currentGear >= 1 and
      speed > 6.0 and p.gearShiftCooldown <= 0.0 and not p.gearRequest then
    local requestedGear = currentGear
    if rpmNorm < 0.42 and currentGear > 1 then
      requestedGear = currentGear - 1
    elseif rpmNorm > 0.97 and currentGear < gearCount then
      requestedGear = currentGear + 1
    end
    if requestedGear ~= currentGear then
      p.gearRequest = requestedGear
      p.gearRequestTimer = 0.20
      p.gearShiftCooldown = 1.65
    end
  end
  local spinTarget = safe(p.drivenSpinTarget, DRIFT_PROFILE.rearSpinTarget)
  local rpmCorrection = rpmLimiter > 1000.0 and
    clamp((0.82 - rpmNorm) * 0.65, -0.20, 0.18) or 0.0
  local spinError = spinTarget - p.drivenSpinFiltered
  -- Torque is a feedback output: restore it when measured driven-wheelspin
  -- falls below target and unload it progressively when wheelspin is excessive.
  local spinCorrection = clamp(spinError * 0.90, -0.32, 0.34)
  local slideDeficit = math.max(0.0,
    math.abs(targetSlide) - math.abs(actualSlip))
  local slideTorque = clamp(slideDeficit * 0.36, 0.0, 0.16)
  local gas = clamp(0.82 + rpmCorrection + spinCorrection + slideTorque, 0.58, 1.0)
  if p.dynamicsValid then
    local rearNdSlip = clamp(safe(p.vehicleDynamics.rearNdSlip), 0.0, 2.0)
    if rearNdSlip > 1.30 then
      gas = math.min(gas, clamp(1.0 - (rearNdSlip - 1.30) * 0.24, 0.62, 1.0))
    end
  end
  if speed < 5.0 then gas = 1.0 end
  if rpmNorm > 0.985 then gas = math.min(gas, 0.78) end
  if speed > 6.0 and gas > 0.85 and
      p.rearGripDecrease >= safe(p.rearGripBase, DRIFT_PROFILE.rearGripBase) +
        safe(p.drivenSpinTarget, DRIFT_PROFILE.rearSpinTarget) * 0.42 - 0.03 and
      p.rearSpinFiltered < 0.08 then
    p.rearSpinMissingTimer = (p.rearSpinMissingTimer or 0.0) + dt
    if p.rearSpinMissingTimer >= 2.0 and not p.rearSpinMissingLogged then
      if log then
        log("DRIFT_REAR_SPIN_LOW id=%d speed=%.2f gas=%.2f rear_spin=%.3f rear_grip=%.2f",
          index, speed, gas, p.rearSpinFiltered, p.rearGripDecrease)
      end
      p.rearSpinMissingLogged = true
    end
  else
    p.rearSpinMissingTimer = 0.0
    p.rearSpinMissingLogged = false
  end
  -- Cancel a requested flip if the footprint has insufficient room. Recover
  -- immediately from excessive sideslip/yaw or an approaching road edge.
  if p.driftPhase == "TRANSITION" and edgeRoom < 1.10 then
    p.driftPhase = "HOLD"
    p.phaseTimer = 0.0
    targetSlide = p.driftSign * DRIFT_PROFILE.straightSlideAngle
  end
  if boundaryEmergency or edgeRoom < 0.35 or math.abs(actualSlip) > 0.82 or
      (speed > 6.0 and math.abs(p.yawRateFiltered or 0.0) > 2.20) then
    if p.driftPhase ~= "RECOVER" then
      p.driftPhase = "RECOVER"
      p.phaseTimer = 0.0
      if driftTurnActive then
        targetSlide = driftTurnSign * 0.30
      else
        targetSlide = (p.driftSign or 0) * DRIFT_PROFILE.straightSlideAngle * 0.35
      end
    end
  end
  slideRate = dt > 1e-4 and
    clamp((targetSlide - (p.lastTargetSlide or 0.0)) / dt, -1.20, 1.20) or 0.0
  p.lastTargetSlide = targetSlide

  -- Do not cut drive torque during a drift correction. Steering and the
  -- inside-line target recover the corridor; rear wheelspin remains active.

  -- Close the loop on actual rear-tyre spin. Grip is adjusted slowly and
  -- only when needed; no per-frame physics setter spam.
  p.gripUpdateTimer = (p.gripUpdateTimer or 0.0) + dt
  if p.gripUpdateTimer >= 0.25 and p.rearGripApplied and
      physics and physics.setGripDecrease and ac and ac.Wheel then
    p.gripUpdateTimer = p.gripUpdateTimer - 0.25
    local gripTarget
    local tractionType = safe(car.tractionType, -1)
    if tractionType == 1 then
      -- FWD wheelspin is measured at the front axle; rear tyre saturation
      -- remains the feedback signal for the passive rear rotation axle.
      local rearNdSlip = clamp(safe(p.vehicleDynamics and
        p.vehicleDynamics.rearNdSlip), 0.0, 2.0)
      gripTarget = p.rearGripBase +
        (DRIFT_PROFILE.rearNdSlipTarget - rearNdSlip) * 0.24
    else
      -- For RWD/AWD, use BOTH measured driven-wheelspin and rear tyre load
      -- slip. A valid dynamics sample must not mask a missing wheelspin signal.
      local spinGrip = (safe(p.drivenSpinTarget, DRIFT_PROFILE.rearSpinTarget) -
        p.drivenSpinFiltered) * 0.48
      local tyreGrip = 0.0
      if p.dynamicsValid then
        local rearNdSlip = clamp(safe(p.vehicleDynamics.rearNdSlip), 0.0, 2.0)
        tyreGrip = (DRIFT_PROFILE.rearNdSlipTarget - rearNdSlip) * 0.16
      end
      gripTarget = p.rearGripBase + spinGrip + tyreGrip
    end
    gripTarget = clamp(gripTarget, p.rearGripMin or DRIFT_PROFILE.rearGripMin,
      p.rearGripMax or DRIFT_PROFILE.rearGripMax)
    -- Adapt in both directions: add rear grip when measured slip is excessive,
    -- and reduce it when the driven axle cannot sustain the requested slide.
    if math.abs(gripTarget - (p.rearGripDecrease or 0.0)) >= 0.025 then
      local gripOK = pcall(physics.setGripDecrease, index, ac.Wheel.Rear, gripTarget)
      if gripOK then p.rearGripDecrease = gripTarget end
    end
    -- Close the same wheelspin loop on the driven front axle for FWD/AWD.
    if p.drivenGripFrontApplied and ac.Wheel.Front ~= nil then
      local frontTarget = clamp(
        safe(p.drivenGripBase, 0.42) +
          (safe(p.drivenSpinTarget, DRIFT_PROFILE.rearSpinTarget) -
            p.drivenSpinFiltered) * 0.72,
        safe(p.drivenGripMin, 0.30), safe(p.drivenGripMax, 0.88))
      if math.abs(frontTarget - safe(p.drivenGripDecrease)) >= 0.025 then
        local frontOK = pcall(physics.setGripDecrease, index,
          ac.Wheel.Front, frontTarget)
        if frontOK then p.drivenGripDecrease = frontTarget end
      end
    end
  end
  -- A single short handbrake pulse is scheduled before a sustained hairpin.
  -- It is never repeated while entering or travelling through that same bend.
  p.handbrakePulseTimer = math.max(0.0, (p.handbrakePulseTimer or 0.0) - dt)
  local targetSpeed, speedLimitDistance, speedLimitCurvature =
    planDriftSpeed(activeRoute, projection.s, bodyEnvelope)

  -- Follow at a speed-dependent gap. The follower may close a large gap
  -- smoothly, but cannot draw alongside or pass a moving leader.
  if lead and lead.gap > 0.5 then
    if p.bypassObstacleIndex == lead.index then
      -- Keep the approach slow until the car has physically reached the
      -- selected free line; do not accelerate alongside the obstacle early.
      local bypassReady = math.abs(projection.lateral -
        safe(p.bypassOffset, 0.0)) <= 0.80
      if not bypassReady then
        local queueSpeed = clamp((lead.gap - 3.0) * 0.70, 0.0, 12.0)
        targetSpeed = math.min(targetSpeed, queueSpeed)
      end
    else
      local desiredGap = 9.0 + speed * 0.55
      -- Match a moving leader proportionally; do not impose an arbitrary
      -- 65% speed cap that brakes every follower even at a safe distance.
      local followSpeed = lead.gap < 4.0 and 0.0 or
        lead.speed + (lead.gap - desiredGap) * 0.35
      targetSpeed = math.min(targetSpeed, clamp(followSpeed, 0.0, 58.0))
      if lead.speed < 0.75 then
        -- A stopped obstacle is approached at crawl speed, then held only
        -- inside the short collision buffer while a safe bypass is evaluated.
        local queueSpeed = clamp((lead.gap - 3.0) * 0.70, 0.0, 12.0)
        targetSpeed = math.min(targetSpeed, queueSpeed)
      end
    end
  end
  local boundaryBrake = 0.0
  if boundaryEmergency then
    -- Brake only for a genuinely imminent outward crossing or a hard breach
    -- while still moving toward the edge. A small clearance reserve alone
    -- must not keep the whole convoy on the service brake.
    if timeToEdge < 0.35 then
      boundaryBrake = clamp((0.35 - timeToEdge) / 0.35, 0.0, 0.55)
    elseif hardBoundaryBreach and outwardLateralSpeed > 0.50 then
      boundaryBrake = 0.25
    end
  end
  local speedExcess = speed - targetSpeed
  local brake = math.max(boundaryBrake, speedExcess > 3.5 and
    clamp((speedExcess - 3.5) / 8.0, 0.0, 0.35) or 0.0)
  if lead and lead.gap < 4.0 then brake = 1.0 end
  -- In an edge emergency, remove drive torque and brake hard; otherwise retain
  -- enough torque for a controlled drift without sacrificing the boundary guard.
  if brake > 0.0 then
    -- Apply one consistent pedal rule in every state, including boundary recovery.
    gas = gas * (1.0 - brake)
  elseif boundaryEmergency then
    gas = gas * clamp(edgeRoom / 0.75, 0.45, 1.0)
  end
  local handbrake = 0.0
  local handbrakePulse = false
  local curveStartS = cornerPreview and
    ((projection.s + cornerPreview.distance) % activeRoute.total) or nil
  local curveKey = curveStartS and math.floor((curveStartS + 2.5) / 5.0) or nil
  p.powerOverPulseTimer = math.max(0.0,
    safe(p.powerOverPulseTimer) - dt)
  local powerOverNeedsRotation = safe(car.tractionType, -1) ~= 1 and
    cornerPreview ~= nil and cornerPreview.peakK >= 0.0080 and
    cornerPreview.length >= 10.0 and cornerPreview.distance > 1.0 and
    cornerPreview.distance <= clamp(speed * 1.15, 14.0, 48.0) and
    speed >= 8.0 and speed <= 48.0 and edgeRoom > 1.50 and
    brake < 0.10 and (not lead or lead.gap > 12.0) and
    speed <= targetSpeed + 3.0 and
    math.abs(actualSlip) < math.max(0.14, math.abs(targetSlide) * 0.70)
  if not boundaryEmergency and powerOverNeedsRotation and
      p.powerOverCurveKey ~= curveKey and p.powerOverPulseTimer <= 0.0 then
    p.powerOverCurveKey = curveKey
    p.powerOverPulseTimer = 0.55
    if log then
      log("DRIFT_POWER_OVER_PREP id=%d entry=%.1f curve=%.1f peakK=%.5f speed=%.1f slip=%.3f",
        index, cornerPreview.distance, cornerPreview.length,
        cornerPreview.peakK, speed, actualSlip)
    end
  end
  if p.powerOverPulseTimer > 0.0 and brake < 0.10 and
      not boundaryEmergency and (not lead or lead.gap > 8.0) then
    gas = 1.0
  end
  local fwdNeedsRotation = safe(car.tractionType, -1) == 1 and
    cornerPreview ~= nil and cornerPreview.peakK >= 0.0080 and
    cornerPreview.distance > 1.0 and
    cornerPreview.distance <= clamp(speed * 1.10, 12.0, 45.0) and
    speed >= 8.0 and speed <= 32.0 and edgeRoom > 1.50 and
    brake < 0.10 and (not lead or lead.gap > 12.0) and
    speed <= targetSpeed + 1.5 and
    math.abs(actualSlip) < math.max(0.10, math.abs(targetSlide) * 0.45)
  if not boundaryEmergency and fwdNeedsRotation and
      p.handbrakeLastCurveKey ~= curveKey and p.handbrakePulseTimer <= 0.0 then
    if fwdNeedsRotation then
      -- FWD cars cannot initiate power-over at the rear axle. Use one short,
      -- low-speed rear-brake rotation pulse only when the corridor has room.
      p.handbrakePulseTimer = clamp(0.12 + (speed - 8.0) * 0.002, 0.12, 0.16)
    else
      p.handbrakePulseTimer = clamp(
        (speed - cornerPreview.targetSpeed) / 55.0, 0.14, 0.30)
    end
    p.handbrakeLastCurveKey = curveKey
    handbrakePulse = true
    if log then
      log("DRIFT_HANDBRAKE_PREP id=%d entry=%.1f curve=%.1f peakK=%.5f speed=%.1f target=%.1f pulse=%.2f",
        index, cornerPreview.distance, cornerPreview.length, cornerPreview.peakK,
        speed, cornerPreview.targetSpeed, p.handbrakePulseTimer)
    end
  end
  if boundaryEmergency then p.handbrakePulseTimer = 0.0 end
  if p.handbrakePulseTimer > 0.0 and not boundaryEmergency then
    handbrake = 1.0
    handbrakePulse = true
    brake = 0.0
    gas = math.max(gas, 0.82)
  end
  p.lastCommandGas = gas
  setRwdWheelspinTarget(index, car, p, speed, currentGear, gas, brake,
    handbrake, targetSlide, actualSlip, boundaryEmergency, lead)
  local localSample = Geometry.sample(activeRoute, projection.s + 1.5) or projection
  local localCurvature = math.abs(safe(localSample.k))
  local inCorner = localCurvature >= 0.0015
  local ok, controls = pcall(ac.overrideCarControls, index)
  if ok and controls then
    controls.combineAxis = false
    controls.tractionControlDown = false
    controls.steer = p.steer
    controls.gas = gas
    controls.brake = brake
    controls.handbrake = handbrake
    controls.requestedGearIndex = p.gearRequestTimer > 0.0 and
      (p.gearRequest or 0) or 0
  end

  -- Drift never auto-teleports a car for a speed/no-progress timeout.
  -- A slow car can be waiting in a convoy, recovering grip, or negotiating a bend.

  if log then
    p.logTimer = p.logTimer + dt
  end
  if log and p.logTimer >= 1.0 then
    p.logTimer = p.logTimer - 1.0
    log("DRIFT_CAR id=%d speed=%.2f targetSpeed=%.2f rpm=%.2f gear=%d speedLimitD=%.1f speedLimitK=%.5f brake=%.2f handbrake=%.2f pulse=%s corner=%s localK=%.5f previewD=%.1f previewL=%.1f previewK=%.5f progress=%.1f projectionDistance=%.2f lateral=%.2f predicted=%.2f targetLat=%.2f bounds=[%.2f,%.2f] slip=%.3f target=%.3f yaw=%.3f yawTarget=%.3f pathErr=%.3f pathSteer=%.3f steer=%.3f gas=%.2f driveSpin=%.3f rearGrip=%.2f rwdWheelOmega=%.1f frontNd=%.3f rearNd=%.3f frontTire=%.2f rearTire=%.2f wheelbase=%.2f steerLock=%.1f traction=%d dynamics=%s k=%.5f phase=%s stable=%.2f edge=%.2f",
      index, speed, targetSpeed, rpmNorm, currentGear, speedLimitDistance, speedLimitCurvature,
      brake, handbrake, tostring(handbrakePulse),
      tostring(inCorner), localCurvature,
      cornerPreview and cornerPreview.distance or -1.0,
      cornerPreview and cornerPreview.length or 0.0,
      cornerPreview and cornerPreview.peakK or 0.0,
      projection.s, projection.distance, projection.lateral, predictedLateral, targetLateral, safeMin, safeMax,
      actualSlip, targetSlide, p.yawRateFiltered, yawRateTarget,
      bodyHeadingError, pathSteer, p.steer, gas, p.drivenSpinFiltered, safe(p.rearGripDecrease),
      safe(p.rwdWheelspinTargetOmega),
      p.dynamicsValid and safe(p.vehicleDynamics.frontNdSlip) or 0.0,
      p.dynamicsValid and safe(p.vehicleDynamics.rearNdSlip) or 0.0,
      p.dynamicsValid and safe(p.vehicleDynamics.frontSlipDeg) or 0.0,
      p.dynamicsValid and safe(p.vehicleDynamics.rearSlipDeg) or 0.0,
      p.dynamicsValid and safe(p.vehicleDynamics.wheelbase) or 0.0,
      p.dynamicsValid and safe(p.vehicleDynamics.steerLockDeg) or 0.0,
      math.floor(safe(car.tractionType, -1)), tostring(p.dynamicsValid),
      routeCurvature, p.driftPhase, safe(p.stableHold), edgeRoom)
  end
end

function Drift.updateAll(sim, dt, log, recover)
  if not activeRoute or not sim then return end
  local frameDt = math.max(0.0, safe(dt))
  modeElapsed = modeElapsed + frameDt
  heartbeatTimer = heartbeatTimer + frameDt
  ensureWheelspinWorker()
  if wheelspinShared then
    for index = 0, 63 do wheelspinShared.targetAngularSpeed[index] = 0.0 end
  end

  local aiCars = {}
  local frameProjections = {}
  for index = 0, sim.carsCount - 1 do
    local car = ac.getCar(index)
    if car and car.isActive then
      local p = cars[index]
      local speed = math.max(0.0, safe(car.speedMs))
      local moveX, moveZ = movementDirection(car)
      local projection = Geometry.project(activeRoute, car.position,
        p and p.progress or nil, {x=moveX, z=moveZ}, speed, frameDt,
        p ~= nil and p.progress ~= nil)
      if not projection and p and p.progress ~= nil then
        projection = Geometry.project(activeRoute, car.position, nil,
          {x=moveX, z=moveZ}, speed, frameDt, false)
      end
      frameProjections[index] = projection
    end
    if car and car.isActive and car.isAIControlled then
      aiCars[#aiCars + 1] = { index = index, car = car }
    elseif cars[index] then
      Drift.releaseCar(index)
    end
  end

  -- On a closed route every car otherwise sees another car ahead after wrap,
  -- creating a circular yield deadlock. Elect the car immediately before the
  -- largest convoy gap as the pace setter; it follows the route and all other
  -- cars follow it in route order. The player remains a physical obstacle.
  local paceLeaderIndex = nil
  if activeRoute.loop and #aiCars > 0 then
    local ordered = {}
    for _, entry in ipairs(aiCars) do
      local projection = frameProjections[entry.index]
      local progress = projection and projection.s or
        (cars[entry.index] and cars[entry.index].progress)
      if progress ~= nil then
        ordered[#ordered + 1] = {index = entry.index, progress = progress}
      end
    end
    table.sort(ordered, function(a, b) return a.progress < b.progress end)
    local largestGap = -1.0
    for i = 1, #ordered do
      local nextIndex = i < #ordered and i + 1 or 1
      local gap = ordered[nextIndex].progress - ordered[i].progress
      if nextIndex == 1 then gap = gap + activeRoute.total end
      if gap > largestGap then
        largestGap = gap
        paceLeaderIndex = ordered[i].index
      end
    end
  end

  -- Update the lead cars first whenever route progress is already known.
  -- Each follower then sees the latest leader position from this frame.
  table.sort(aiCars, function(a, b)
    local pa = frameProjections[a.index] and frameProjections[a.index].s or
      (cars[a.index] and cars[a.index].progress)
    local pb = frameProjections[b.index] and frameProjections[b.index].s or
      (cars[b.index] and cars[b.index].progress)
    if pa ~= nil and pb ~= nil and pa ~= pb then return pa < pb end
    if pa ~= nil and pb == nil then return true end
    if pa == nil and pb ~= nil then return false end
    return a.index < b.index
  end)

  for _, entry in ipairs(aiCars) do
    local ok, err = pcall(updateCar, entry.index, entry.car, sim,
      frameProjections, frameDt, log, recover, paceLeaderIndex)
    if not ok then
      if log then log("DRIFT_DRIVER_ERROR id=%d err=%s",
        entry.index, tostring(err)) end
      Drift.releaseCar(entry.index)
    end
  end

  -- Scoring is fully bypassed when disabled; no per-car score telemetry is sampled.
  if scoringEnabled then
  for index = 0, sim.carsCount - 1 do
    local car = ac.getCar(index)
    if car and car.isActive then
      local projection = frameProjections[index]
      if not projection then
        local speed = math.max(0, safe(car.speedMs))
        local moveX, moveZ = movementDirection(car)
        projection = Geometry.project(activeRoute, car.position,
          scoreStates[index] and scoreStates[index].previousProgress or nil,
          {x=moveX, z=moveZ}, speed, frameDt, false)
      end
      local scoreOK, scoreError = pcall(updateScore, index, car, projection, frameDt)
      if not scoreOK and log then
        log("DRIFT_SCORE_ERROR id=%d err=%s", index, tostring(scoreError))
      end
    elseif scoreStates[index] then
      scoreStates[index] = nil
    end
  end
  else
    scoreStates = {}
  end

  if heartbeatTimer >= 1.0 then
    heartbeatTimer = heartbeatTimer - 1.0
    if log then
      log("DRIFT_MODE_HEARTBEAT ai=%d route=%.1f mode=tandem_no_overtake",
        #aiCars, activeRoute.total)
    end
  end
end

return Drift