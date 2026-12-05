-- RoutePilot/drift_controller.lua
-- Isolated drift mode. It owns controls only while enabled; the standard
-- Driver module remains unchanged and is resumed by the main dispatcher.
local Drift = {}
local Geometry = require("route_geometry")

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
  rearSpinTarget = 0.22,
  rearGripBase = 0.16,
  rearGripMin = 0.06,
  rearGripMax = 0.30,
  slideAngleMax = 0.58,
  straightSlideAngle = 0.34,
  cornerSlideAngle = 0.52,
  lateralAccelLimit = 7.5,
  brakingDecel = 4.0,
  planningDistance = 120.0,
  transitionDuration = 1.35,
  initiateDuration = 1.25,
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

-- Curvature speed planner. The route is sampled densely enough to catch
-- short hairpins, and the braking envelope starts well before the bend.
-- Straight-line speed is deliberately not capped at 70 m/s (252 km/h).
local function planDriftSpeed(route, progress, currentSpeed, bodyEnvelope)
  local maxSpeed = 95.0
  local target = maxSpeed
  local decel = DRIFT_PROFILE.brakingDecel
  local horizon = clamp(currentSpeed * currentSpeed /
    (2.0 * decel) + 180.0, 180.0, 1800.0)
  local step = clamp(currentSpeed * 0.045, 2.0, 4.0)
  local distance = step
  while distance <= horizon do
    if not route.loop and progress + distance > route.total then break end
    local sample = Geometry.sample(route, progress + distance)
    if not sample then break end
    local curvature = math.abs(safe(sample.k))
    if curvature > 0.0020 then
      local left, right = roadBounds(route.nodes, route.leftBounds,
        route.rightBounds, route.loopRoute, sample)
      local usableWidth = math.max(0.0, right - left -
        2.0 * math.max(0.5, safe(bodyEnvelope, route.bodyEnvelope or 2.3)))
      local widthFactor = clamp((usableWidth - 0.20) / 2.20, 0.35, 1.0)
      local curveSpeed = math.sqrt(
        DRIFT_PROFILE.lateralAccelLimit * widthFactor / curvature)
      curveSpeed = clamp(curveSpeed, 9.0, maxSpeed)
      -- Include reaction time and an additional distance reserve so the
      -- target speed is reached before turn-in, not at the apex.
      local brakingRoom = math.max(0.0,
        distance - currentSpeed * 0.25 - clamp(currentSpeed * 0.20, 12.0, 30.0))
      local reachableSpeed = math.sqrt(curveSpeed * curveSpeed +
        2.0 * decel * brakingRoom)
      target = math.min(target, reachableSpeed)
    end
    distance = distance + step
  end
  return clamp(target, 9.0, maxSpeed)
end

local function updateCar(index, car, dt, log, recover)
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
  local projection = Geometry.project(activeRoute, car.position, p.progress,
    {x=moveX, z=moveZ}, speed, dt, p.progress ~= nil)
  if not projection and p.progress ~= nil then
    projection = Geometry.project(activeRoute, car.position, nil,
      {x=moveX, z=moveZ}, speed, dt, false)
  end

  -- A car starting several metres away from the recorded line must not
  -- spend seconds trying to drift back from outside the usable corridor.
  -- Recover promptly once projection is clearly off-route; small projection
  -- noise remains handled by the normal steering controller.
  if not projection or projection.distance > 4.0 then
    p.lostTimer = p.lostTimer + dt
    local ok, controls = pcall(ac.overrideCarControls, index)
    if ok and controls then
      controls.combineAxis = false
      controls.steer = 0
      controls.gas = 0
      controls.brake = 0.35
      controls.handbrake = 0
    end
    if p.lostTimer >= 0.20 then
      if log then
        log("DRIFT_PROJECTION_LOST id=%d distance=%.2f lateral=%.2f recovery=attempt",
          index, projection and projection.distance or 999.0,
          projection and projection.lateral or 999.0)
      end
      if recover then
        local restoredOK, restored = pcall(recover, index, car,
          p.progressSeg, p.progressT)
        if restoredOK and restored then
          p.progress = nil
          p.lostTimer = 0
          p.stuckTimer = 0
          if log then log("DRIFT_RECOVERY id=%d success=true", index) end
          return
        end
      end
      p.lostTimer = 0
    end
    return
  end

  p.lostTimer = 0
  p.progress = projection.s
  p.progressSeg = projection.seg
  p.progressT = projection.t

  -- The route controls the velocity vector. The body is deliberately aimed
  -- away from that vector by the requested slip angle. Steering tracks this
  -- body-heading target and damps yaw; it is not used as a path-following
  -- command that tries to point the nose down the route.
  local lookAhead = clamp(7.0 + speed * 0.30, 7.0, 22.0)
  local routeAhead = Geometry.sample(activeRoute, projection.s + lookAhead) or projection
  local routeTx, routeTz = normalize(routeAhead.tx, routeAhead.tz)
  local routeCurvature = safe(routeAhead.k)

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
      if math.abs(routeCurvature) > 0.003 then
        p.driftSign = routeCurvature >= 0.0 and 1 or -1
      elseif p.driftSign == 0 then
        p.driftSign = 1
      end
    end
  elseif p.driftPhase == "INITIATE" then
    local t = clamp(p.phaseTimer / DRIFT_PROFILE.initiateDuration, 0.0, 1.0)
    local eased = t * t * (3.0 - 2.0 * t)
    local cornerSign = math.abs(routeCurvature) > 0.003 and
      (routeCurvature >= 0.0 and 1 or -1) or p.driftSign
    local slideAngle = math.abs(routeCurvature) > 0.003 and
      DRIFT_PROFILE.cornerSlideAngle or DRIFT_PROFILE.straightSlideAngle
    targetSlide = cornerSign * slideAngle * eased
    if t >= 1.0 then
      p.driftPhase = "HOLD"
      p.phaseTimer = 0.0
      p.stableHold = 0.0
    end
  elseif p.driftPhase == "HOLD" then
    local inCorner = math.abs(routeCurvature) > 0.003
    local cornerSign = routeCurvature >= 0.0 and 1 or -1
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
    local routeStraightEnough = math.abs(routeCurvature) < 0.025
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
    if math.abs(routeCurvature) > 0.003 then
      targetSlide = (routeCurvature >= 0.0 and 1 or -1) * 0.30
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
    slideRate = clamp((targetSlide - p.lastTargetSlide) / dt, -0.55, 0.55)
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

  local predictedLateral = projection.lateral + lateralVelocity * 0.65
  local targetLateral = clamp(0.0, safeMin + 0.15, safeMax - 0.15)
  if safeMin + 0.15 > safeMax - 0.15 then
    targetLateral = (safeMin + safeMax) * 0.5
  end
  local lateralError = predictedLateral - targetLateral

  -- A small desired velocity-heading correction brings the velocity vector
  -- back toward the corridor centre. The correction grows before the car
  -- reaches a boundary, and is clamped so it cannot create a snap turn.
  local velocityHeadingCorrection = clamp(
    -math.atan(0.24 * lateralError + 0.14 * lateralVelocity),
    -0.62, 0.62)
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
  local gas = clamp(0.88 +
    (DRIFT_PROFILE.rearSpinTarget - p.rearSpinFiltered) * 0.48, 0.58, 1.0)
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
  if edgeRoom < 1.20 or math.abs(actualSlip) > 0.82 or
      (speed > 6.0 and math.abs(p.yawRateFiltered or 0.0) > 2.20) then
    if p.driftPhase ~= "RECOVER" then
      p.driftPhase = "RECOVER"
      p.phaseTimer = 0.0
      if math.abs(routeCurvature) > 0.003 then
        targetSlide = (routeCurvature >= 0.0 and 1 or -1) * 0.30
      else
        targetSlide = (p.driftSign or 0) * DRIFT_PROFILE.straightSlideAngle * 0.35
      end
    end
  end
  slideRate = dt > 1e-4 and
    clamp((targetSlide - (p.lastTargetSlide or 0.0)) / dt, -0.55, 0.55) or 0.0
  p.lastTargetSlide = targetSlide

  if edgeRoom < 0.65 then
    gas = math.min(gas, clamp(0.58 + edgeRoom * 0.20, 0.42, 0.58))
  end
  if p.driftPhase == "RECOVER" then
    -- Preserve enough rear-wheel torque to hold the slide while steering
    -- corrects the line. Only a critically small edge margin may cut it.
    if edgeRoom > 0.65 then gas = math.max(gas, 0.72)
    elseif edgeRoom > 0.15 then gas = math.min(gas, 0.58)
    else gas = math.min(gas, 0.50) end
  end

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
  -- Read curvature at the car, not only at the distant steering preview.
  -- Main braking is scheduled on the approach. Only severe overspeed or
  -- imminent corridor loss may request limited emergency braking in a bend.
  local currentCurve = Geometry.sample(activeRoute, projection.s + 1.5) or projection
  local localCurvature = math.abs(safe(currentCurve.k))
  local inCorner = localCurvature >= 0.0035
  local targetSpeed = planDriftSpeed(activeRoute, projection.s, speed, bodyEnvelope)
  if edgeRoom < 1.25 then
    local edgeScale = clamp((edgeRoom + 0.35) / 1.60, 0.45, 1.0)
    targetSpeed = math.max(9.0, targetSpeed * edgeScale)
  end
  local overspeed = speed - targetSpeed
  local brake = 0.0
  -- Do not brake the car out of its drift initiation. First establish a real
  -- velocity/body slip angle and rear-wheelspin; then decelerate with
  -- left-foot braking while retaining engine torque at the driven axle.
  local slideEstablished = p.slideEstablished == true
  if overspeed > 0.4 then
    if not slideEstablished then
      -- Initiation has priority: keep the rear tyres driven until the car
      -- has actually rotated into a controllable slide.
      gas = math.max(gas, edgeRoom > 0.65 and 0.82 or 0.62)
      brake = 0.0
    elseif not inCorner then
      -- Once the slide is established, shed speed on the approach without
      -- cancelling rear-wheel torque. This is deliberate left-foot braking.
      brake = clamp((overspeed - 0.4) * 0.42, 0.0, 0.88)
      gas = math.max(gas, edgeRoom > 0.65 and 0.72 or 0.58)
    elseif overspeed > 2.5 or edgeRoom < 0.35 then
      -- Brake the already-sliding car, but keep the driven wheels spinning.
      brake = clamp((overspeed - 1.0) * 0.20, 0.0, 0.80)
      if edgeRoom < 0.35 then brake = math.max(brake, 0.30) end
      gas = math.max(gas, edgeRoom > 0.65 and 0.68 or 0.55)
    else
      -- Maintain power-over while using throttle modulation for small
      -- speed errors; do not use the brake for routine drift control.
      gas = math.max(gas, clamp(0.84 - overspeed * 0.012, 0.68, 0.84))
    end
  end
  local handbrake = 0.0
  local ok, controls = pcall(ac.overrideCarControls, index)
  if ok and controls then
    controls.combineAxis = false
    controls.tractionControlDown = false
    controls.steer = p.steer
    controls.gas = gas
    controls.brake = brake
    controls.handbrake = handbrake
  end

  p.logTimer = p.logTimer + dt
  if log and p.logTimer >= 1.0 then
    p.logTimer = p.logTimer - 1.0
    log("DRIFT_CAR id=%d speed=%.2f targetSpeed=%.2f brake=%.2f corner=%s localK=%.5f progress=%.1f projectionDistance=%.2f lateral=%.2f predicted=%.2f bounds=[%.2f,%.2f] slip=%.3f target=%.3f yaw=%.3f yawTarget=%.3f steer=%.3f gas=%.2f rearSpin=%.3f rearGrip=%.2f k=%.5f phase=%s stable=%.2f edge=%.2f",
      index, speed, targetSpeed, brake, tostring(inCorner), localCurvature,
      projection.s, projection.distance, projection.lateral, predictedLateral, safeMin, safeMax,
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

  local selectedIndex, selectedCar = nil, nil
  for index = 0, sim.carsCount - 1 do
    local car = ac.getCar(index)
    if car and car.isActive and car.isAIControlled then
      selectedIndex, selectedCar = index, car
      break
    end
  end

  -- This first controller pass deliberately isolates one AI car. Other AI
  -- cars are not enrolled into the drift controller until single-car physics
  -- is stable and verified.
  for index in pairs(cars) do
    if index ~= selectedIndex then Drift.releaseCar(index) end
  end

  if selectedIndex ~= nil then
    local ok, err = pcall(updateCar, selectedIndex, selectedCar,
      frameDt, log, recover)
    if not ok then
      if log then log("DRIFT_DRIVER_ERROR id=%d err=%s",
        selectedIndex, tostring(err)) end
      Drift.releaseCar(selectedIndex)
    end
  end

  if heartbeatTimer >= 1.0 then
    heartbeatTimer = heartbeatTimer - 1.0
    if log then
      log("DRIFT_MODE_HEARTBEAT ai=%d selected=%s route=%.1f mode=state_driven_rear_spin",
        selectedIndex and 1 or 0, tostring(selectedIndex), activeRoute.total)
    end
  end
end

return Drift