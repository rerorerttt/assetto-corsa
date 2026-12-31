-- RoutePilot/drift_controller.lua
-- Isolated drift mode. It owns controls only while enabled; the standard
-- Driver module remains unchanged and is resumed by the main dispatcher.
local Drift = {}
local Geometry = require("Modes.Drift.route_geometry")

local activeRoute = nil
local cars = {}
local heartbeatTimer = 0
local modeElapsed = 0

-- Shared Drift Mode profile. Only documented per-car CSP controls are used:
-- per-car TC is disabled while drifting and returned to the car's factory
-- setting when the car leaves the mode. AC does not expose live per-car
-- setters for engine power, drivetrain layout, total mass or yaw inertia.
local DRIFT_PROFILE = {
  tractionControl = "off",
  restoreTractionControl = "factory",
  rearSpinTarget = 0.30,
  rearGripBase = 0.32,
  rearGripMin = 0.28,
  rearGripMax = 0.48,
  slideAngleMax = 0.74,
  straightSlideAngle = 0.34,
  cornerSlideAngle = 0.70,
  lateralAccelLimit = 5.2,
  brakingDecel = 6.5,
  planningDistance = 220.0,
  transitionDuration = 1.35,
  initiateDuration = 0.72,
  counterSteerGain = 0.68,
  holdBeforeFlip = 4.5,
}

local function clamp(v, lo, hi)
  return math.max(lo, math.min(hi, v))
end

local function safe(v, fallback)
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
  heartbeatTimer = 0
  modeElapsed = 0
  return route
end

function Drift.getRoute()
  return activeRoute
end

function Drift.invalidateRoute()
  Drift.releaseAll()
  activeRoute = nil
  cars = {}
end

local function restoreCarProfile(index, p)
  if not p then return end
  -- Restore both per-car settings even if setup only partially succeeded.
  if p.rearGripApplied and physics and physics.setGripDecrease and ac and ac.Wheel then
    pcall(physics.setGripDecrease, index, ac.Wheel.Rear, 0.0)
    p.rearGripApplied = false
  end
  if p.tcApplied and physics and physics.setAssists then
    pcall(physics.setAssists, {
      tractionControl = DRIFT_PROFILE.restoreTractionControl
    }, index)
    p.tcApplied = false
  end
  p.profileApplied = false
end

local function applyCarProfile(index, p)
  if p.profileApplied then return end
  if p.profileRetryAt and modeElapsed < p.profileRetryAt then return end

  local assistsOK = false
  if physics and physics.setAssists then
    assistsOK = pcall(physics.setAssists, {
      tractionControl = DRIFT_PROFILE.tractionControl
    }, index)
  end
  if assistsOK then p.tcApplied = true end

  -- CSP 0.3.2-preview2 exposes a per-car rear-axle grip mask. This is the
  -- physical initiator: torque is applied to the driven wheels while rear
  -- tyre grip is reduced; steering then catches the resulting yaw.
  local gripOK = false
  if physics and physics.setGripDecrease and ac and ac.Wheel and ac.Wheel.Rear ~= nil then
    gripOK = pcall(physics.setGripDecrease, index, ac.Wheel.Rear,
      DRIFT_PROFILE.rearGripBase)
  end

  if gripOK then
    p.rearGripApplied = true
    p.rearGripDecrease = DRIFT_PROFILE.rearGripBase
  end
  if gripOK and assistsOK then
    p.profileApplied = true
    p.profileAppliedAt = modeElapsed
    p.profileLogPending = true
    p.tcDisabled = true
    p.tcPulsesLeft = 0
  else
    -- Never pretend a drift can be initiated unless both per-car rear grip
    -- control and TC-off succeeded. Restore partial changes before retrying.
    if p.rearGripApplied and physics and physics.setGripDecrease and ac and ac.Wheel then
      pcall(physics.setGripDecrease, index, ac.Wheel.Rear, 0.0)
      p.rearGripApplied = false
      p.rearGripDecrease = 0.0
    end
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

local function readRearWheelspin(car)
  local wheels = car and car.wheels
  if not wheels then return 0 end
  local maximum = 0
  local speed = math.max(0, safe(car.speedMs))
  for i = 2, 3 do
    local wheel = wheels[i]
    if wheel then
      local ratio = clamp(math.max(0, safe(wheel.slipRatio)), 0, 3.0)
      local speedDiff = math.max(0, safe(wheel.speedDifference))
      -- speedDifference is noisy close to standstill; only use it once the
      -- car is moving fast enough for a meaningful normalized value.
      if speed > 8.0 then
        ratio = math.max(ratio, clamp(speedDiff / speed, 0, 3.0))
      end
      maximum = math.max(maximum, ratio)
    end
  end
  return maximum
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
    profileLogPending = false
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
  p.offRouteLogged = false
  p.driftPhase = "APPROACH"
  p.phaseTimer = 0.0
  p.driftSign = 0
  p.transitionSign = 0
  p.lastTargetSlide = 0.0
  p.steer = 0.0
  p.yawRateFiltered = 0.0
  p.stationaryLeadIndex = nil
  p.stationaryLeadTimer = 0.0
  cars[index] = p
  return true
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
  local threshold = 0.0025
  local runStart, runLength, peakK, peakSign = nil, 0.0, 0.0, 0
  local function finishRun()
    if runStart ~= nil and peakK >= threshold and runLength >= 8.0 then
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
    if magnitude > 0.0012 then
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

local function signedRouteGap(fromS, toS)
  local gap = toS - fromS
  if activeRoute and activeRoute.loop and activeRoute.total > 0 then
    if gap > activeRoute.total * 0.5 then gap = gap - activeRoute.total end
    if gap < -activeRoute.total * 0.5 then gap = gap + activeRoute.total end
  end
  return gap
end

local function updateCar(index, car, sim, frameProjections, dt, log, recover)
  local p = cars[index]
  if not p then
    p = {
      progress = nil,
      lastTargetSlide = 0.0,
      steer = 0.0,
      yawRateFiltered = 0.0,
      rearSpinFiltered = 0.0,
      retireT = 0.0,
      lostTimer = 0.0,
      stuckTimer = 0.0,
      logTimer = 0.0,
      profileApplied = false,
      profileRetryAt = nil,
      profileLogPending = false,
      rearGripApplied = false,
      rearGripDecrease = 0.0,
      gripUpdateTimer = 0.0,
      driftPhase = "APPROACH",
      driftSign = 1,
      phaseTimer = 0.0,
      stableHold = 0.0
    }
    cars[index] = p
  end

  applyCarProfile(index, p)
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

  -- Never drop the controls or teleport as soon as the car leaves the
  -- recorded corridor. Keep advancing the route reference and actively steer
  -- back to the exact recorded AI line; recovery is a last resort after 10 s.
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
    local ok, controls = pcall(ac.overrideCarControls, index)
    if ok and controls then
      controls.combineAxis = false
      controls.steer = p.steer or 0.0
      controls.gas = 0.65
      controls.brake = 0.0
      controls.handbrake = 0.0
    end
    if p.lostTimer >= 10.0 and recover then
      if log then log("DRIFT_OFF_ROUTE_TIMEOUT id=%d seconds=%.1f recovery=attempt", index, p.lostTimer) end
      local restoredOK, restored = pcall(recover, index, car, p.progressSeg, p.progressT)
      if restoredOK and restored then
        p.progress = nil
        p.lostTimer = 0.0
        p.stuckTimer = 0.0
        if log then log("DRIFT_RECOVERY id=%d success=true", index) end
        return
      end
      p.lostTimer = 9.0
    end
    return
  end

  if projection.distance > 4.0 then
    p.lostTimer = p.lostTimer + dt
    if p.lostTimer >= 10.0 and recover then
      if log then
        log("DRIFT_OFF_ROUTE_TIMEOUT id=%d seconds=%.1f distance=%.2f lateral=%.2f recovery=attempt",
          index, p.lostTimer, projection.distance, projection.lateral)
      end
      local restoredOK, restored = pcall(recover, index, car,
        p.progressSeg, p.progressT)
      if restoredOK and restored then
        p.progress = nil
        p.lostTimer = 0.0
        p.stuckTimer = 0.0
        if log then log("DRIFT_RECOVERY id=%d success=true", index) end
        return
      end
      p.lostTimer = 9.0
    end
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
          if otherProjection and otherProjection.distance <= 14.0 and
              math.abs(otherProjection.lateral) <= 8.0 then
            local gap = signedRouteGap(projection.s, otherProjection.s)
            if gap > 0.5 and gap < 100.0 and gap < leadGap then
              leadGap = gap
              lead = {
                index = otherIndex,
                gap = gap,
                speed = math.max(0.0, safe(other.speedMs)),
                lateral = otherProjection.lateral,
                progress = otherProjection.s,
                halfWidth = math.max(0.75,
                  safe(other.aabbSize and other.aabbSize.x, 2.0) * 0.5),
              }
            end
          end
        end
      end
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
  local previewIsNear = cornerPreview ~= nil and cornerPreview.distance <= 65.0
  local driftTurnActive = previewIsNear or math.abs(routeCurvature) >= 0.0080
  local driftTurnSign = previewIsNear and cornerPreview.sign or
    (math.abs(routeCurvature) >= 0.0080 and (routeCurvature > 0 and 1 or -1) or p.driftSign)

  local bodyX = safe(car.look and car.look.x)
  local bodyZ = safe(car.look and car.look.z, 1.0)
  bodyX, bodyZ = normalize(bodyX, bodyZ)

  local velocity = car.velocity
  local velocityX = safe(velocity and velocity.x)
  local velocityZ = safe(velocity and velocity.z)
  local lateralVelocity = velocityX * (-projection.tz) +
    velocityZ * projection.tx
  local actualSlip = signedAngle(bodyX, bodyZ, moveX, moveZ)
  if math.abs(actualSlip) >= 0.16 and p.rearSpinFiltered >= 0.08 then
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
    local routeStraightEnough = math.abs(routeCurvature) < 0.0080
    if not inCorner and p.phaseTimer >= DRIFT_PROFILE.holdBeforeFlip and
        p.stableHold >= 0.70 and routeStraightEnough and
        math.abs(projection.lateral) < 0.90 and speed > 8.0 then
      p.driftPhase = "TRANSITION"
      p.phaseTimer = 0.0
      p.stableHold = 0.0
    end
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
  local bodyEnvelope = halfWidth * math.abs(math.cos(bodyToRoute)) +
    halfLength * math.abs(math.sin(bodyToRoute)) + 0.25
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

  local predictedLateral = projection.lateral + lateralVelocity * 0.45
  local targetLateral = clamp(0.0, safeMin + 0.15, safeMax - 0.15)
  if safeMin + 0.15 > safeMax - 0.15 then
    targetLateral = (safeMin + safeMax) * 0.5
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
    local clearance = halfWidth + lead.halfWidth + 0.35
    local leftCandidate = lead.lateral + clearance
    local rightCandidate = lead.lateral - clearance
    local leftFits = leftCandidate >= safeMin + 0.20 and
      leftCandidate <= safeMax - 0.20
    local rightFits = rightCandidate >= safeMin + 0.20 and
      rightCandidate <= safeMax - 0.20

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
            if otherProjection and otherProjection.distance <= 12.0 then
              local longitudinal = signedRouteGap(lead.progress, otherProjection.s)
              if math.abs(longitudinal) <= 12.0 and
                  math.abs(otherProjection.lateral - candidate) <
                    halfWidth + math.max(0.75,
                      safe(other.aabbSize and other.aabbSize.x, 2.0) * 0.5) + 0.45 then
                return false
              end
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
  local velocityHeadingCorrection = clamp(
    -math.atan(0.18 * lateralError + 0.10 * lateralVelocity),
    -0.48, 0.48)
  local desiredVelocityX, desiredVelocityZ =
    rotate(routeTx, routeTz, velocityHeadingCorrection)
  local desiredBodyX, desiredBodyZ =
    rotate(desiredVelocityX, desiredVelocityZ, -targetSlide)
  local bodyHeadingError = signedAngle(
    bodyX, bodyZ, desiredBodyX, desiredBodyZ)

  -- The yaw-rate feed-forward follows route curvature and the scheduled
  -- change of drift angle. Heading feedback only stabilizes the body around
  -- that target; it does not replace the velocity-path objective above.
  local yawRateTarget = routeCurvature * speed - slideRate +
    bodyHeadingError * 2.2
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
  local counterSteer = actualSlip * DRIFT_PROFILE.counterSteerGain
  local yawCorrection = yawRateError * 4.5 / math.max(10.0, speed)
  local requestedSteer = clamp(
    counterSteer + yawCorrection, -0.82, 0.82)
  local steerAlpha = clamp(dt / (0.09 + math.max(0.0, dt)), 0.0, 1.0)
  local steerStep = clamp(
    (requestedSteer - p.steer) * steerAlpha, -3.2 * dt, 3.2 * dt)
  p.steer = clamp(p.steer + steerStep, -0.82, 0.82)

  -- Keep drive torque available to create/maintain rear slip. Once rear
  -- wheelspin is excessive, unload torque smoothly instead of braking.
  local rearSpin = readRearWheelspin(car)
  local spinAlpha = clamp(dt / (0.16 + math.max(0.0, dt)), 0.0, 1.0)
  p.rearSpinFiltered = p.rearSpinFiltered +
    (rearSpin - p.rearSpinFiltered) * spinAlpha
  local gas = clamp(1.0 +
    (DRIFT_PROFILE.rearSpinTarget - p.rearSpinFiltered) * 0.35, 0.72, 1.0)
  if speed < 5.0 then gas = 1.0 end
  if speed > 6.0 and gas > 0.85 and
      p.rearGripDecrease >= DRIFT_PROFILE.rearGripBase +
        DRIFT_PROFILE.rearSpinTarget * 0.42 - 0.03 and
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
  local edgeRoom = math.min(
    predictedLateral - safeMin, safeMax - predictedLateral)

  -- Cancel a requested flip if the footprint has insufficient room. Recover
  -- immediately from excessive sideslip/yaw or an approaching road edge.
  if p.driftPhase == "TRANSITION" and edgeRoom < 1.10 then
    p.driftPhase = "HOLD"
    p.phaseTimer = 0.0
    targetSlide = p.driftSign * DRIFT_PROFILE.straightSlideAngle
  end
  if edgeRoom < 0.35 or math.abs(actualSlip) > 0.82 or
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
    local gripTarget = DRIFT_PROFILE.rearGripBase +
      (DRIFT_PROFILE.rearSpinTarget - p.rearSpinFiltered) * 0.42
    gripTarget = clamp(gripTarget, DRIFT_PROFILE.rearGripMin, DRIFT_PROFILE.rearGripMax)
    -- Keep the rear axle in a controlled power-over state even during
    -- boundary correction. Restoring full grip here kills wheelspin and
    -- collapses the drift just when the car needs drive torque to rotate.
    gripTarget = math.max(DRIFT_PROFILE.rearGripBase, gripTarget)
    if math.abs(gripTarget - (p.rearGripDecrease or 0.0)) >= 0.025 then
      local gripOK = pcall(physics.setGripDecrease, index, ac.Wheel.Rear, gripTarget)
      if gripOK then p.rearGripDecrease = gripTarget end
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
      local desiredGap = 8.0 + speed * 0.58
      local followSpeed = lead.speed + (lead.gap - desiredGap) * 0.72
      targetSpeed = math.min(targetSpeed, clamp(followSpeed, 0.0, 58.0))
      if lead.speed < 0.75 then
        -- Until a legal static-obstacle bypass is established, queue behind it.
        local queueSpeed = clamp((lead.gap - 7.0) * 0.85, 0.0, 18.0)
        targetSpeed = math.min(targetSpeed, queueSpeed)
      end
    end
  end
  local speedExcess = speed - targetSpeed
  local brake = speedExcess > 0.8 and
    clamp(speedExcess / 8.0, 0.0, 0.88) or 0.0
  -- Service braking is confined to corner approach; retain drive torque so
  -- the rear axle stays powered and the slide does not collapse.
  if brake > 0.0 then gas = math.max(0.72, gas * (1.0 - brake * 0.45)) end
  local handbrake = 0.0
  local handbrakePulse = false
  local curveStartS = cornerPreview and
    ((projection.s + cornerPreview.distance) % activeRoute.total) or nil
  local curveKey = curveStartS and math.floor((curveStartS + 2.5) / 5.0) or nil
  if cornerPreview and cornerPreview.peakK >= 0.0200 and
      cornerPreview.length >= 10.0 and cornerPreview.distance > 1.0 and
      cornerPreview.distance <= clamp(speed * 1.25, 20.0, 65.0) and
      speed > cornerPreview.targetSpeed + 2.0 and
      p.handbrakeLastCurveKey ~= curveKey and p.handbrakePulseTimer <= 0.0 then
    p.handbrakePulseTimer = clamp(
      (speed - cornerPreview.targetSpeed) / 55.0, 0.14, 0.30)
    p.handbrakeLastCurveKey = curveKey
    handbrakePulse = true
    if log then
      log("DRIFT_HANDBRAKE_PREP id=%d entry=%.1f curve=%.1f peakK=%.5f speed=%.1f target=%.1f pulse=%.2f",
        index, cornerPreview.distance, cornerPreview.length, cornerPreview.peakK,
        speed, cornerPreview.targetSpeed, p.handbrakePulseTimer)
    end
  end
  if p.handbrakePulseTimer > 0.0 then
    handbrake = 1.0
    handbrakePulse = true
    gas = math.max(gas, 0.82)
  end
  local localSample = Geometry.sample(activeRoute, projection.s + 1.5) or projection
  local localCurvature = math.abs(safe(localSample.k))
  local inCorner = localCurvature >= 0.0025
  local ok, controls = pcall(ac.overrideCarControls, index)
  if ok and controls then
    controls.combineAxis = false
    controls.tractionControlDown = false
    controls.steer = p.steer
    controls.gas = gas
    controls.brake = brake
    controls.handbrake = handbrake
  end

  -- Drift mode has its own controller and therefore does not pass through
  -- Driver.update()'s stuck watchdog. Detect a genuine no-progress stall here,
  -- but never rescue a car that is deliberately queuing behind traffic.
  if speed < 1.5 and gas >= 0.65 and not (lead and lead.gap < 18.0) then
    p.stuckTimer = (p.stuckTimer or 0.0) + dt
  else
    p.stuckTimer = 0.0
  end
  if p.stuckTimer >= 10.0 and recover then
    if log then
      log("DRIFT_STUCK_TIMEOUT id=%d seconds=%.1f speed=%.2f gas=%.2f recovery=attempt",
        index, p.stuckTimer, speed, gas)
    end
    local restoredOK, restored = pcall(recover, index, car,
      p.progressSeg, p.progressT)
    if restoredOK and restored then
      p.progress = nil
      p.lostTimer = 0.0
      p.stuckTimer = 0.0
      if log then log("DRIFT_STUCK_RECOVERY id=%d success=true", index) end
      return
    end
    p.stuckTimer = 8.0
  end

  if log then
    p.logTimer = p.logTimer + dt
  end
  if log and p.logTimer >= 1.0 then
    p.logTimer = p.logTimer - 1.0
    log("DRIFT_CAR id=%d speed=%.2f targetSpeed=%.2f speedLimitD=%.1f speedLimitK=%.5f brake=%.2f handbrake=%.2f pulse=%s corner=%s localK=%.5f previewD=%.1f previewL=%.1f previewK=%.5f progress=%.1f projectionDistance=%.2f lateral=%.2f predicted=%.2f targetLat=%.2f bounds=[%.2f,%.2f] slip=%.3f target=%.3f yaw=%.3f yawTarget=%.3f steer=%.3f gas=%.2f rearSpin=%.3f rearGrip=%.2f k=%.5f phase=%s stable=%.2f edge=%.2f",
      index, speed, targetSpeed, speedLimitDistance, speedLimitCurvature,
      brake, handbrake, tostring(handbrakePulse),
      tostring(inCorner), localCurvature,
      cornerPreview and cornerPreview.distance or -1.0,
      cornerPreview and cornerPreview.length or 0.0,
      cornerPreview and cornerPreview.peakK or 0.0,
      projection.s, projection.distance, projection.lateral, predictedLateral, targetLateral, safeMin, safeMax,
      actualSlip, targetSlide, p.yawRateFiltered, yawRateTarget, p.steer,
      gas, p.rearSpinFiltered, safe(p.rearGripDecrease), routeCurvature,
      p.driftPhase, safe(p.stableHold), edgeRoom)
  end
end

function Drift.updateAll(sim, dt, log, recover)
  if not activeRoute or not sim then return end
  local frameDt = math.max(0.0, safe(dt))
  modeElapsed = modeElapsed + frameDt
  heartbeatTimer = heartbeatTimer + frameDt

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
      frameProjections, frameDt, log, recover)
    if not ok then
      if log then log("DRIFT_DRIVER_ERROR id=%d err=%s",
        entry.index, tostring(err)) end
      Drift.releaseCar(entry.index)
    end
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