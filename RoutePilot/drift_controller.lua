-- RoutePilot/drift_controller.lua
-- Drift controller v2: lane-to-lane drift on straights, one stable arc in corners.
-- Uses only saved route/boundaries and documented CSP per-car controls/physics APIs.
local Drift = {}
local Geometry = require("route_geometry")

local activeRoute = nil
local cars = {}
local modeElapsed = 0
local heartbeatTimer = 0

local CFG = {
  tc = "off",
  restoreTC = "factory",
  rearGripStart = 0.12,
  rearGripMin = 0.06,
  rearGripMax = 0.20,
  rearSpinTarget = 1.80,
  straightSlip = math.rad(29),
  cornerSlip = math.rad(25),
  maxSlip = math.rad(38),
  minSlip = math.rad(12),
  waveLength = 96.0,
  waveAmplitudeFactor = 0.88,
  cornerBlendDistance = 24.0,
  cornerEnterAngle = math.rad(5),
  cornerExitAngle = math.rad(2.5),
  cornerCurvatureEnter = 0.0025,
  cornerCurvatureExit = 0.0014,
  cornerLookDistance = 26.0,
  pathLookDistance = 18.0,
  projectionLimit = 14.0,
  edgePredictionTime = 0.85,
  edgeMargin = 0.22,
  steerGain = 0.54,
  yawGain = 2.0,
  yawResponse = 1.45,
  steerRate = 1.65,
  steerFilterTime = 0.22,
  maxActualSlip = math.rad(36),
  spinProtectSlip = math.rad(32),
  targetSpeedStraight = 46.0,
  targetSpeedCorner = 24.0,
  maxGas = 1.0,
  logInterval = 0.75,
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
  if length < 1e-8 then return 0, 1 end
  return x / length, z / length
end

local function signedAngle(ax, az, bx, bz)
  return math.atan2(ax * bz - az * bx, clamp(ax * bx + az * bz, -1, 1))
end

local function rotate(x, z, angle)
  local c, s = math.cos(angle), math.sin(angle)
  return x * c - z * s, x * s + z * c
end

local function smooth01(t)
  t = clamp(t, 0, 1)
  return t * t * (3 - 2 * t)
end

local function roadBounds(nodes, leftBounds, rightBounds, loopRoute, sample)
  local count = #nodes
  local i = clamp(sample.seg or 1, 1, loopRoute and count or count - 1)
  local j = i < count and i + 1 or (loopRoute and 1 or i)
  local a, b = nodes[i], nodes[j]
  local left0 = safe(leftBounds[i], -1.5)
  local right0 = safe(rightBounds[i], 1.5)
  local left1 = safe(leftBounds[j], left0)
  local right1 = safe(rightBounds[j], right0)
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

local function footprint(halfWidth, halfLength, angle)
  return halfWidth * math.abs(math.cos(angle)) +
    halfLength * math.abs(math.sin(angle)) + CFG.edgeMargin
end

local function maximumFeasibleSlip(width, halfWidth, halfLength)
  local lo, hi = 0, CFG.maxSlip
  if footprint(halfWidth, halfLength, hi) * 2 <= width then return hi end
  if footprint(halfWidth, halfLength, lo) * 2 > width then return nil end
  for _ = 1, 28 do
    local mid = (lo + hi) * 0.5
    if footprint(halfWidth, halfLength, mid) * 2 <= width then
      lo = mid
    else
      hi = mid
    end
  end
  return lo
end

local function getCarDimensions(sim)
  local halfWidth, halfLength = 1.0, 2.25
  if sim then
    for index = 0, sim.carsCount - 1 do
      local car = ac.getCar(index)
      if car and car.isActive and car.isAIControlled and car.aabbSize then
        halfWidth = math.max(0.75, safe(car.aabbSize.x, 2.0) * 0.5)
        halfLength = math.max(1.5, safe(car.aabbSize.z, 4.5) * 0.5)
        break
      end
    end
  end
  return halfWidth, halfLength
end

function Drift.build(nodes, leftBounds, rightBounds, loopRoute, sim)
  if type(nodes) ~= "table" or #nodes < 3 then
    return nil, "ROUTE_TOO_SHORT"
  end
  local route = Geometry.build(nodes, loopRoute == true, 16)
  if not route then return nil, "BASE_GEOMETRY_FAILED" end

  local halfWidth, halfLength = getCarDimensions(sim)
  local distance = 0
  while distance < route.total do
    local sample = Geometry.sample(route, distance)
    if not sample then return nil, "DRIFT_ROUTE_SAMPLE_FAILED" end
    local left, right = roadBounds(nodes, leftBounds or {}, rightBounds or {},
      loopRoute == true, sample)
    local feasible = maximumFeasibleSlip(right - left, halfWidth, halfLength)
    if not feasible or feasible < CFG.minSlip then
      return nil, string.format("ROAD_TOO_NARROW_FOR_DRIFT_AT_%.1f", distance)
    end
    distance = distance + 2.0
  end

  route.nodes = nodes
  route.leftBounds = leftBounds or {}
  route.rightBounds = rightBounds or {}
  route.loopRoute = loopRoute == true
  route.halfWidth = halfWidth
  route.halfLength = halfLength
  route.maxSlip = CFG.maxSlip
  route.bodyEnvelope = footprint(halfWidth, halfLength,
    math.min(CFG.straightSlip, route.maxSlip))
  route.weaveWavelength = 0
  activeRoute = route
  cars = {}
  modeElapsed = 0
  heartbeatTimer = 0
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
  if p.rearGripApplied and physics and physics.setGripDecrease and ac and ac.Wheel then
    pcall(physics.setGripDecrease, index, ac.Wheel.Rear, 0.0)
    p.rearGripApplied = false
  end
  if p.tcApplied and physics and physics.setAssists then
    pcall(physics.setAssists, {tractionControl = CFG.restoreTC}, index)
    p.tcApplied = false
  end
  p.profileApplied = false
end

local function applyCarProfile(index, p)
  if p.profileApplied then return true end
  if p.profileRetryAt and modeElapsed < p.profileRetryAt then return false end

  local assistsOK = false
  if physics and physics.setAssists then
    local ok, result = pcall(physics.setAssists, {tractionControl = CFG.tc}, index)
    assistsOK = ok and result ~= false
  end
  if assistsOK then p.tcApplied = true end

  local gripOK = false
  if physics and physics.setGripDecrease and ac and ac.Wheel and ac.Wheel.Rear ~= nil then
    local ok = pcall(physics.setGripDecrease, index, ac.Wheel.Rear, CFG.rearGripStart)
    gripOK = ok
  end
  if gripOK then
    p.rearGripApplied = true
    p.rearGrip = CFG.rearGripStart
  end

  if assistsOK and gripOK then
    p.profileApplied = true
    p.profileLogPending = true
    return true
  end

  if p.rearGripApplied then
    pcall(physics.setGripDecrease, index, ac.Wheel.Rear, 0.0)
    p.rearGripApplied = false
    p.rearGrip = 0
  end
  if p.tcApplied then
    pcall(physics.setAssists, {tractionControl = CFG.restoreTC}, index)
    p.tcApplied = false
  end
  p.profileRetryAt = modeElapsed + 1.0
  p.profileFailure = true
  return false
end

function Drift.releaseCar(index)
  local p = cars[index]
  local car = ac and ac.getCar and ac.getCar(index) or nil
  restoreCarProfile(index, p)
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
  local pending = {}
  for index in pairs(cars) do pending[#pending + 1] = index end
  for i = 1, #pending do Drift.releaseCar(pending[i]) end
end

local function newCarState()
  return {
    progress = nil,
    steer = 0,
    yawRate = 0,
    rearSpin = 0,
    rearGrip = 0,
    profileApplied = false,
    profileRetryAt = nil,
    logTimer = 0,
    lostTimer = 0,
    retireTimer = 0,
    cornerMode = false,
    cornerSign = 0,
    wavePhase = 0,
    cornerOffset = nil,
    yawRateRaw = 0,
    yawAccel = 0,
    waveBlendFrom = nil,
    waveBlendStartS = nil,
    lastPathHeading = 0,
    targetSlip = 0,
    lastTargetSlip = 0,
    phase = "START",
    profileLogPending = false,
    lastBodyX = nil,
    lastBodyZ = nil,
    spinGuard = false,
    spinRecoverTimer = 0,
    spinGuardLogTimer = 0,
  }
end

local function movementDirection(car)
  local velocity = car and car.velocity
  local vx, vz = safe(velocity and velocity.x), safe(velocity and velocity.z)
  if vx * vx + vz * vz < 1.0 or safe(car and car.speedMs) < 3.0 then
    return normalize(safe(car and car.look and car.look.x),
      safe(car and car.look and car.look.z, 1))
  end
  return normalize(vx, vz)
end

local function readRearWheelspin(car, speed)
  local wheels = car and car.wheels
  if not wheels then return 0 end
  local maximum = 0
  for i = 2, 3 do
    local wheel = wheels[i]
    if wheel then
      local ratio = clamp(math.max(0, safe(wheel.slipRatio)), 0, 3.0)
      local difference = math.abs(safe(wheel.speedDifference))
      if speed > 5.0 then
        ratio = math.max(ratio, clamp(difference / speed, 0, 3.0))
      end
      maximum = math.max(maximum, ratio)
    end
  end
  return maximum
end

local function curvatureAhead(route, s)
  local a = Geometry.sample(route, s + 3.0)
  local b = Geometry.sample(route, s + CFG.cornerLookDistance)
  if not a or not b then return 0, 0 end
  local turn = signedAngle(a.tx, a.tz, b.tx, b.tz)
  local k = safe(Geometry.sample(route, s + CFG.cornerLookDistance * 0.55).k)
  return turn, k
end


local function updateCar(index, car, dt, log, recover)
  local p = cars[index]
  if not p then
    p = newCarState()
    cars[index] = p
  end

  if not applyCarProfile(index, p) then
    -- Let the original AI keep its throttle while the drift profile retries.
    if p.profileFailure and not p.profileFailureLogged and log then
      log("DRIFT_PROFILE_FAIL id=%d setAssists=%s setGripDecrease=%s",
        index, tostring(physics and physics.setAssists ~= nil),
        tostring(physics and physics.setGripDecrease ~= nil))
      p.profileFailureLogged = true
    end
    return
  end

  if p.profileLogPending and log then
    log("DRIFT_PROFILE_APPLIED id=%d tc=off rear_grip=%.2f", index, p.rearGrip)
    p.profileLogPending = false
  end

  p.retireTimer = p.retireTimer + dt
  if p.retireTimer >= 2.0 then
    p.retireTimer = p.retireTimer - 2.0
    if physics and physics.preventAIFromRetiring then
      pcall(physics.preventAIFromRetiring, index)
    end
  end

  local speed = math.max(0, safe(car.speedMs))
  local moveX, moveZ = movementDirection(car)
  local projection = Geometry.project(activeRoute, car.position, p.progress,
    {x = moveX, z = moveZ}, speed, dt, p.progress ~= nil)
  if not projection and p.progress ~= nil then
    projection = Geometry.project(activeRoute, car.position, nil,
      {x = moveX, z = moveZ}, speed, dt, false)
  end

  if not projection or projection.distance > CFG.projectionLimit then
    p.lostTimer = p.lostTimer + dt
    -- Do not use a braking fallback as a speed limiter when projection is lost.
    if p.lostTimer >= 0.6 then
      if log then log("DRIFT_PROJECTION_LOST id=%d distance=%.2f", index,
        projection and projection.distance or 999) end
      if recover then
        local restoredOK, restored = pcall(recover, index, car,
          p.progressSeg, p.progressT)
        if restoredOK and restored then
          p.progress = nil
          p.lostTimer = 0
          return
        end
      end
      p.lostTimer = 0
    end
    return
  end

  p.lostTimer = 0
  if p.progress == nil then
    p.travelS = projection.s
  else
    -- Unwrap projected distance so the wave remains continuous across a loop seam.
    local advance = projection.s - p.progress
    if activeRoute.loopRoute and advance < -activeRoute.total * 0.5 then
      advance = advance + activeRoute.total
    elseif activeRoute.loopRoute and advance > activeRoute.total * 0.5 then
      advance = advance - activeRoute.total
    end
    p.travelS = (p.travelS or p.progress) + advance
  end
  p.progress = projection.s
  p.progressSeg = projection.seg
  p.progressT = projection.t

  local boundsSample = Geometry.sample(activeRoute, projection.s) or projection
  boundsSample.seg, boundsSample.t = projection.seg, projection.t
  boundsSample.tx, boundsSample.tz = projection.tx, projection.tz
  local boundLeft, boundRight = roadBounds(activeRoute.nodes,
    activeRoute.leftBounds, activeRoute.rightBounds, activeRoute.loopRoute, boundsSample)

  local bodyX, bodyZ = normalize(safe(car.look and car.look.x),
    safe(car.look and car.look.z, 1))
  local velocity = car.velocity
  local velocityX, velocityZ = safe(velocity and velocity.x), safe(velocity and velocity.z)
  local lateralVelocity = velocityX * (-projection.tz) + velocityZ * projection.tx
  local actualSlip = signedAngle(bodyX, bodyZ, moveX, moveZ)
  local predictedLateral = projection.lateral + lateralVelocity * CFG.edgePredictionTime

  local turnAngle, routeCurvature = curvatureAhead(activeRoute, projection.s)
  local cornerNow = math.abs(turnAngle) >= CFG.cornerEnterAngle or
    math.abs(routeCurvature) >= CFG.cornerCurvatureEnter
  local cornerExit = math.abs(turnAngle) <= CFG.cornerExitAngle and
    math.abs(routeCurvature) <= CFG.cornerCurvatureExit
  local cornerDirection = math.abs(turnAngle) > 0.01 and turnAngle or routeCurvature
  if not p.cornerMode and cornerNow then
    p.cornerMode = true
    p.cornerSign = cornerDirection >= 0 and 1 or -1
    p.waveBlendFrom, p.waveBlendStartS, p.cornerOffset = nil, nil, nil
    p.phase = "CORNER_ENTRY"
  elseif p.cornerMode then
    if not cornerExit then
      if math.abs(cornerDirection) > 0.01 then
        p.cornerSign = cornerDirection >= 0 and 1 or -1
      end
    else
      p.cornerMode = false
      p.waveBlendFrom = p.cornerOffset or projection.lateral
      p.waveBlendStartS = p.travelS
      p.cornerOffset = nil
      p.phase = "STRAIGHT_WAVE"
    end
  end

  local baseSlip = p.cornerMode and CFG.cornerSlip or CFG.straightSlip
  local localMaxSlip = maximumFeasibleSlip(boundRight - boundLeft,
    activeRoute.halfWidth, activeRoute.halfLength) or CFG.minSlip
  local targetSlipMagnitude = math.min(baseSlip, activeRoute.maxSlip, localMaxSlip)
  local bodyToRoute = signedAngle(projection.tx, projection.tz, bodyX, bodyZ)
  local currentEnvelope = footprint(activeRoute.halfWidth, activeRoute.halfLength,
    clamp(math.abs(bodyToRoute), 0, math.rad(85)))
  local targetEnvelope = footprint(activeRoute.halfWidth, activeRoute.halfLength,
    targetSlipMagnitude)
  local envelope = math.max(currentEnvelope, targetEnvelope)
  local safeMin = boundLeft + envelope + 0.12
  local safeMax = boundRight - envelope - 0.12
  if safeMin > safeMax then
    local feasible = maximumFeasibleSlip(boundRight - boundLeft - 0.24,
      activeRoute.halfWidth, activeRoute.halfLength)
    targetSlipMagnitude = math.min(targetSlipMagnitude, feasible or CFG.minSlip)
    envelope = footprint(activeRoute.halfWidth, activeRoute.halfLength,
      targetSlipMagnitude)
    safeMin = boundLeft + envelope
    safeMax = boundRight - envelope
  end

  -- Oscillate across the usable road width, not around an assumed zero offset.
  -- This also works when saved left/right bounds are asymmetric.
  local waveCenter = (safeMin + safeMax) * 0.5
  local usableHalfWidth = math.max(0, (safeMax - safeMin) * 0.5)
  local waveAmplitude = usableHalfWidth * CFG.waveAmplitudeFactor
  local wavePhase = (p.travelS / CFG.waveLength) * (2 * math.pi) + p.wavePhase
  local waveOffset = waveCenter + waveAmplitude * math.sin(wavePhase)
  local waveSlope = waveAmplitude * (2 * math.pi / CFG.waveLength) *
    math.cos(wavePhase)

  local pathOffset, offsetSlope
  if p.cornerMode then
    if p.cornerOffset == nil then
      p.cornerOffset = clamp(waveCenter - p.cornerSign * waveAmplitude * 0.42,
        safeMin, safeMax)
      p.phase = "CORNER_ARC"
    end
    pathOffset = clamp(p.cornerOffset, safeMin, safeMax)
    offsetSlope = 0
  elseif p.waveBlendFrom ~= nil then
    local blendT = clamp((p.travelS - p.waveBlendStartS) /
      CFG.cornerBlendDistance, 0, 1)
    local blend = smooth01(blendT)
    pathOffset = p.waveBlendFrom + (waveOffset - p.waveBlendFrom) * blend
    local blendRate = (6 * blendT * (1 - blendT)) /
      math.max(1, CFG.cornerBlendDistance)
    offsetSlope = waveSlope * blend +
      (waveOffset - p.waveBlendFrom) * blendRate
    if blendT >= 1 then
      p.waveBlendFrom, p.waveBlendStartS = nil, nil
    end
    p.phase = "STRAIGHT_WAVE"
  else
    pathOffset, offsetSlope = waveOffset, waveSlope
    p.phase = "STRAIGHT_WAVE"
  end
  pathOffset = clamp(pathOffset, safeMin, safeMax)

  local routeAhead = Geometry.sample(activeRoute,
    projection.s + CFG.pathLookDistance) or projection
  local routeTx, routeTz = normalize(routeAhead.tx, routeAhead.tz)
  local pathCorrection = clamp(math.atan2((pathOffset - predictedLateral) * 2.2,
    CFG.pathLookDistance), -0.38, 0.38)
  local pathHeading = math.atan(offsetSlope) + pathCorrection
  local desiredVelocityX, desiredVelocityZ = rotate(routeTx, routeTz, pathHeading)

  local edgeRoomLeft = predictedLateral - safeMin
  local edgeRoomRight = safeMax - predictedLateral
  local edgeRoom = math.min(edgeRoomLeft, edgeRoomRight)
  local safetyTarget = clamp(predictedLateral, safeMin + 0.18, safeMax - 0.18)
  if safeMin + 0.18 > safeMax - 0.18 then
    safetyTarget = (safeMin + safeMax) * 0.5
  end
  local safetyHeading = clamp(math.atan2((safetyTarget - predictedLateral) * 7.0,
    math.max(6.0, speed)), -0.58, 0.58)
  if edgeRoom < 1.0 then
    local weight = clamp((1.0 - edgeRoom) / 0.85, 0, 1)
    desiredVelocityX, desiredVelocityZ =
      rotate(desiredVelocityX, desiredVelocityZ, safetyHeading * weight)
  end

  local desiredSlip
  if p.cornerMode then
    desiredSlip = p.cornerSign * targetSlipMagnitude
  else
    -- Slip peaks while crossing the AI line and unwinds before the lateral reversal.
    local waveAuthority = clamp(waveAmplitude / 0.45, 0, 1)
    desiredSlip = targetSlipMagnitude * waveAuthority * math.cos(wavePhase)
  end
  if edgeRoom < 0.75 then
    desiredSlip = desiredSlip * clamp(edgeRoom / 0.75, 0.25, 1.0)
  end
  local previousSlip = p.targetSlip
  local slipStep = clamp(desiredSlip - previousSlip,
    -math.rad(75) * dt, math.rad(75) * dt)
  local targetSlip = previousSlip + slipStep
  -- Never command an angle that is already beyond the recoverable drift window.
  if math.abs(actualSlip) > CFG.maxActualSlip then
    targetSlip = clamp(targetSlip, -math.rad(22), math.rad(22))
  end
  local slipRate = dt > 1e-4 and (targetSlip - p.lastTargetSlip) / dt or 0
  p.lastTargetSlip = targetSlip
  p.targetSlip = targetSlip

  local desiredBodyX, desiredBodyZ =
    rotate(desiredVelocityX, desiredVelocityZ, -targetSlip)
  local bodyHeadingError = signedAngle(bodyX, bodyZ, desiredBodyX, desiredBodyZ)

  local yawRateRaw = 0
  if p.lastBodyX ~= nil and dt > 1e-4 then
    yawRateRaw = signedAngle(p.lastBodyX, p.lastBodyZ, bodyX, bodyZ) / dt
  end
  p.lastBodyX, p.lastBodyZ = bodyX, bodyZ
  local yawAlpha = clamp(dt / (0.08 + math.max(0, dt)), 0, 1)
  local rawYawAccel = dt > 1e-4 and (yawRateRaw - p.yawRateRaw) / dt or 0
  p.yawRateRaw = yawRateRaw
  p.yawAccel = p.yawAccel + (rawYawAccel - p.yawAccel) *
    clamp(dt / (0.16 + math.max(0, dt)), 0, 1)
  p.yawRate = p.yawRate + (yawRateRaw - p.yawRate) * yawAlpha
  local yawRate = p.yawRate
  local pathHeadingRate = dt > 1e-4 and
    clamp((pathHeading - p.lastPathHeading) / dt, -1.2, 1.2) or 0
  p.lastPathHeading = pathHeading
  -- A spin is a separate recovery state, not another drift target. It restores
  -- rear grip and points the front axle back toward the actual velocity vector.
  local slipAbs = math.abs(actualSlip)
  local yawAbs = math.abs(yawRate)
  local spinTrigger = slipAbs >= math.rad(36) or
    (yawAbs >= 1.9 and slipAbs >= math.rad(27)) or
    (math.abs(p.yawAccel) >= 8.0 and slipAbs >= math.rad(30)) or
    yawAbs >= 2.4

  if p.spinGuard then
    if slipAbs < math.rad(16) and yawAbs < 0.45 then
      p.spinRecoverTimer = p.spinRecoverTimer + dt
    else
      p.spinRecoverTimer = 0
    end
    if p.spinRecoverTimer >= 0.65 then
      p.spinGuard = false
      p.spinRecoverTimer = 0
      p.targetSlip, p.lastTargetSlip = 0, 0
      p.phase = "SPIN_RECOVERED"
      if log then log("DRIFT_SPIN_GUARD_EXIT id=%d slip=%.1f yaw=%.2f speed=%.1f",
        index, math.deg(actualSlip), yawRate, speed) end
    end
  elseif spinTrigger then
    p.spinGuard = true
    p.spinRecoverTimer = 0
    p.targetSlip, p.lastTargetSlip = 0, 0
    p.phase = "SPIN_GUARD"
    if log then log("DRIFT_SPIN_GUARD_ENTER id=%d slip=%.1f yaw=%.2f speed=%.1f",
      index, math.deg(actualSlip), yawRate, speed) end
  end

  if p.spinGuard then
    local recoverySteer = clamp(actualSlip * 0.95 - yawRate * 0.18, -0.55, 0.55)
    local recoveryAlpha = clamp(dt / (0.18 + math.max(0, dt)), 0, 1)
    local recoveryTarget = p.steer + (recoverySteer - p.steer) * recoveryAlpha
    p.steer = p.steer + clamp(recoveryTarget - p.steer, -2.4 * dt, 2.4 * dt)
    p.rearGrip = 0
    if physics and physics.setGripDecrease and ac and ac.Wheel then
      pcall(physics.setGripDecrease, index, ac.Wheel.Rear, 0.0)
    end
    local guardOK, guardControls = pcall(ac.overrideCarControls, index)
    if guardOK and guardControls then
      guardControls.combineAxis = false
      guardControls.tractionControlDown = false
      guardControls.steer = p.steer
      guardControls.gas = 0
      guardControls.brake = 0
      guardControls.handbrake = 0
    end
    p.spinGuardLogTimer = p.spinGuardLogTimer + dt
    if log and p.spinGuardLogTimer >= 0.35 then
      p.spinGuardLogTimer = 0
      log("DRIFT_SPIN_GUARD id=%d speed=%.1f slip=%.1f yaw=%.2f steer=%.2f grip=0.00 recover=%.2f",
        index, speed * 3.6, math.deg(actualSlip), yawRate, p.steer, p.spinRecoverTimer)
    end
    return
  end

  local targetYawRate = routeCurvature * speed + pathHeadingRate - slipRate +
    bodyHeadingError * CFG.yawResponse
  local yawError = targetYawRate - p.yawRate

  -- Spin protection: progressively damp measured yaw before the car rotates away.
  local spinExcess = math.max(0, math.abs(actualSlip) - CFG.spinProtectSlip)
  local predictedYawRate = p.yawRate + p.yawAccel * 0.22
  local spinRisk = clamp(spinExcess / math.rad(16), 0, 1)
  local yawDamping = predictedYawRate * (0.28 + spinRisk * 0.95)
  local requestedSteer = clamp(
    actualSlip * CFG.steerGain +
    bodyHeadingError * 0.34 +
    yawError * CFG.yawGain / math.max(12, speed) -
    yawDamping,
    -0.78, 0.78)
  -- Low-pass steering plus a strict angular-rate limit prevents snap countersteer.
  local steerAlpha = clamp(dt / (CFG.steerFilterTime + math.max(0, dt)), 0, 1)
  local filteredSteer = p.steer + (requestedSteer - p.steer) * steerAlpha
  local steerDelta = clamp(filteredSteer - p.steer,
    -CFG.steerRate * dt, CFG.steerRate * dt)
  p.steer = clamp(p.steer + steerDelta, -0.96, 0.96)

  local rearSpin = readRearWheelspin(car, speed)
  local spinAlpha = clamp(dt / (0.14 + math.max(0, dt)), 0, 1)
  p.rearSpin = p.rearSpin + (rearSpin - p.rearSpin) * spinAlpha
  local gripTarget = CFG.rearGripStart +
    (CFG.rearSpinTarget - p.rearSpin) * 0.08
  gripTarget = clamp(gripTarget, CFG.rearGripMin, CFG.rearGripMax)
  if edgeRoom < 0.45 then
    gripTarget = math.max(CFG.rearGripMin, gripTarget - 0.10)
  end
  if math.abs(gripTarget - p.rearGrip) >= 0.025 then
    local gripOK = pcall(physics.setGripDecrease, index, ac.Wheel.Rear, gripTarget)
    if gripOK then p.rearGrip = gripTarget end
  end

  -- Keep the engine pulling toward a curvature-derived fast target. Rear wheelspin
  -- is allowed for drift; only extreme spin is trimmed, while actual rotation is
  -- handled by the dedicated spin-guard state above.
  local speedCurvature = math.max(math.abs(routeCurvature),
    math.abs(turnAngle) / math.max(1.0, CFG.cornerLookDistance))
  local targetSpeed = clamp(math.sqrt(18.0 / math.max(0.001, speedCurvature)),
    CFG.targetSpeedCorner, CFG.targetSpeedStraight)
  local speedError = targetSpeed - speed
  local gas = clamp(0.86 + speedError * 0.060, 0.40, CFG.maxGas)
  local wheelspinCut = clamp((p.rearSpin - 1.90) / 1.80, 0, 0.30)
  local rotationCut = clamp((math.abs(actualSlip) - CFG.spinProtectSlip) /
    math.rad(12), 0, 0.45)
  gas = gas * (1 - math.max(wheelspinCut, rotationCut))
  if math.abs(actualSlip) > CFG.maxActualSlip + math.rad(5) then
    gas = math.min(gas, 0.08)
  end
  local brake = 0
  if edgeRoom < 0.10 and speed > targetSpeed then
    brake = 0.12
    gas = 0
  end

  local ok, controls = pcall(ac.overrideCarControls, index)
  if ok and controls then
    controls.combineAxis = false
    controls.tractionControlDown = false
    controls.steer = p.steer
    controls.gas = gas
    controls.brake = brake
    controls.handbrake = 0
  end

  p.logTimer = p.logTimer + dt
  if log and p.logTimer >= CFG.logInterval then
    p.logTimer = p.logTimer - CFG.logInterval
    log("DRIFT_V3 id=%d speed=%.1fkmh speedMs=%.2f s=%.1f lat=%.2f pred=%.2f safe=[%.2f,%.2f] wave=%.2f amp=%.2f edgeRoom=%.2f corner=%s slip=%.1f/%.1f yaw=%.2f yawT=%.2f steer=%.2f gas=%.2f brake=%.2f spin=%.2f grip=%.2f speedTarget=%.1f phase=%s",
      index, safe(car.speedKmh, speed * 3.6), speed, projection.s,
      projection.lateral, predictedLateral, safeMin, safeMax, pathOffset,
      waveAmplitude, edgeRoom, tostring(p.cornerMode), math.deg(actualSlip),
      math.deg(targetSlip), p.yawRate, targetYawRate, p.steer, gas, brake,
      p.rearSpin, p.rearGrip, targetSpeed, p.phase)
  end
end

function Drift.updateAll(sim, dt, log, recover)
  if not activeRoute or not sim then return end
  local frameDt = clamp(safe(dt), 0, 0.1)
  modeElapsed = modeElapsed + frameDt
  heartbeatTimer = heartbeatTimer + frameDt

  local selectedIndex, selectedCar = nil, nil
  for index = 0, sim.carsCount - 1 do
    local car = ac.getCar(index)
    if car and car.isActive and car.isAIControlled then
      selectedIndex, selectedCar = index, car
      break
    end
  end

  local stale = {}
  for index in pairs(cars) do
    if index ~= selectedIndex then stale[#stale + 1] = index end
  end
  for i = 1, #stale do Drift.releaseCar(stale[i]) end

  if selectedIndex ~= nil then
    local ok, err = pcall(updateCar, selectedIndex, selectedCar,
      frameDt, log, recover)
    if not ok then
      if log then log("DRIFT_V3_ERROR id=%d err=%s", selectedIndex, tostring(err)) end
      Drift.releaseCar(selectedIndex)
    end
  end

  if heartbeatTimer >= 1.0 then
    heartbeatTimer = heartbeatTimer - 1.0
    if log then
      log("DRIFT_V3_HEARTBEAT ai=%d selected=%s route=%.1f",
        selectedIndex and 1 or 0, tostring(selectedIndex), activeRoute.total)
    end
  end
end

return Drift
