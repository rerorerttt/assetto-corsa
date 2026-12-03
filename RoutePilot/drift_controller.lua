-- RoutePilot/drift_controller.lua
-- Closed-loop drift controller. Uses the recorded route and saved boundaries,
-- while reusing the normal Driver path follower as its steering foundation.
local DriftController = {}
local Geometry = require('route_geometry')
local VehicleDynamics = require('vehicle_dynamics')
local Driver = require('driver')

local CFG = {
  MIN_SPEED = 4.5,
  MAX_SPEED = 55.0,
  MAX_LAT_ACCEL = 7.5,
  BRAKE_ACCEL = 6.5,
  PLAN_HORIZON = 125.0,
  PLAN_STEP = 2.0,
  SPEED_RISE_RATE = 2.8,
  SPEED_FALL_RATE = 18.0,
  BETA_MIN = 0.18,
  BETA_MAX = 0.48,
  BETA_CURVE_GAIN = 5.5,
  BETA_KP = 0.82,
  BETA_KD = 0.10,
  YAW_KP = 1.6,
  STEER_GAIN = 4.5,
  STEER_RATE = 5.5,
  STEER_FILTER = 0.075,
  BOUND_MARGIN = 0.35,
  BOUND_LOOKAHEAD = 0.85,
  REAR_SLIP_TARGET = 0.16,
  LOG_INTERVAL = 0.10,
  JOIN_SPEED = 5.5,
  JOIN_DISTANCE = 1.4,
  JOIN_LATERAL = 1.1,
  JOIN_HEADING = 0.3141592653589793
}

local state, H
local route, routeCount, routeLoop, routeNodes
local function finite(v)
  return type(v) == 'number' and v == v and v ~= math.huge and v ~= -math.huge
end
local function safe(v, fallback)
  return finite(v) and v or (fallback or 0)
end
local function clamp(v, lo, hi)
  return math.max(lo, math.min(hi, v))
end
local function lerp(a, b, t)
  return a + (b - a) * t
end
local function normalize(x, z)
  local length = math.sqrt(x * x + z * z)
  if length < 1e-8 then return 0, 1 end
  return x / length, z / length
end
local function signedAngle(ax, az, bx, bz)
  local dot = clamp(ax * bx + az * bz, -1, 1)
  return math.atan2(ax * bz - az * bx, ax * bx + az * bz)
end
local function refreshRoute()
  if route and routeNodes == state.nodes and routeCount == #state.nodes and routeLoop == state.loopRoute then
    return route
  end
  route = Geometry.build(state.nodes, state.loopRoute, 12)
  routeCount, routeLoop, routeNodes = #state.nodes, state.loopRoute, state.nodes
  state.drift = state.drift or {}
  state.drift.cars = {}
  return route
end
local function getBounds(sample)
  local left, right = H.boundsAt(sample.seg or 1)
  return safe(left, -1.5), safe(right, 1.5)
end
local function wheelSlip(car)
  local wheels = car.wheels
  if not wheels then return 0 end
  local a = wheels[2] and math.max(0, safe(wheels[2].slipRatio)) or 0
  local b = wheels[3] and math.max(0, safe(wheels[3].slipRatio)) or 0
  return math.max(a, b)
end
local function physicsDt(car, p, fallback)
  local stamp = safe(car.timestamp, 0)
  local dt = fallback
  if stamp > 0 and p.timestamp and stamp > p.timestamp then
    local measured = (stamp - p.timestamp) * 0.001
    if measured >= 0.001 and measured <= 0.05 then dt = measured end
  end
  if stamp > 0 then p.timestamp = stamp end
  return clamp(safe(dt, 0.016), 0.001, 0.05)
end
local function project(car, p, speed, dt)
  local locked = p.routeLocked and p.routeProgress ~= nil
  local result = Geometry.project(route, car.position, p.routeProgress,
    car.look, speed, dt, locked)

  -- If the local progress window no longer contains the car, reacquire globally
  -- but only accept a candidate that is spatially close and continuous with
  -- the previous route progress. This avoids both false route loss and jumps
  -- to a nearby, unrelated branch.
  if not result and locked then
    local candidate = Geometry.project(route, car.position, nil,
      car.look, speed, dt, false)
    if candidate then
      local delta = candidate.s - p.routeProgress
      if route.loop then
        if delta > route.total * 0.5 then delta = delta - route.total end
        if delta < -route.total * 0.5 then delta = delta + route.total end
      end
      local continuity = math.max(20.0, (speed or 0) * (dt or 0.05) * 4.0 + 12.0)
      local proximity = math.max(18.0, (speed or 0) * 0.35 + 10.0)
      if candidate.distance <= proximity and math.abs(delta) <= continuity then
        result = candidate
      end
    end
  end
  if not result then return nil end

  -- A newly adopted Ctrl+8 car may be outside the recorded corridor. Allow a
  -- bounded route join instead of rejecting it at 8 m and handing it to AC AI.
  local maxDistance = locked and 18.0 or 35.0
  if result.distance > maxDistance then return nil end
  local hx, hz = normalize(car.look.x, car.look.z)
  if hx * result.tx + hz * result.tz < -0.65 then return nil end
  return result
end
local function estimate(car, p, dt, sample)
  local velocity = car.velocity
  local vx, vz = safe(velocity and velocity.x), safe(velocity and velocity.z)
  local speed = math.max(0, safe(car.speedMs))
  local bodyX, bodyZ = normalize(safe(car.look and car.look.x), safe(car.look and car.look.z))
  local velocityX, velocityZ = normalize(vx, vz)
  local beta = 0
  if speed > 2.0 then beta = signedAngle(bodyX, bodyZ, velocityX, velocityZ) end

  local localVelocity = car.localVelocity
  local lateralVelocity = vx * -sample.tz + vz * sample.tx
  local yawRate
  if car.localAngularVelocity then
    -- CSP localAngularVelocity.y is opposite to RoutePilot's X/Z signed-angle convention.
    yawRate = -safe(car.localAngularVelocity.y)
  elseif p.previousBodyX then
    yawRate = signedAngle(p.previousBodyX, p.previousBodyZ, bodyX, bodyZ) / dt
  else
    yawRate = 0
  end
  p.previousBodyX, p.previousBodyZ = bodyX, bodyZ

  local betaRate = p.previousBeta ~= nil and (beta - p.previousBeta) / dt or 0
  p.previousBeta = beta
  local alpha = clamp(dt / (0.08 + dt), 0, 1)
  p.betaFiltered = lerp(safe(p.betaFiltered, beta), beta, alpha)
  p.yawFiltered = lerp(safe(p.yawFiltered, yawRate), yawRate, alpha)
  p.lateralVelocity = lateralVelocity
  p.beta = beta
  p.betaRate = betaRate
  p.yawRate = yawRate
  p.speed = speed

  p.vehicleDynamicsState = p.vehicleDynamicsState or VehicleDynamics.newState()
  local measured = VehicleDynamics.measure(car, p.vehicleDynamicsState)
  p.axleValid = measured ~= nil
  p.wheelbase = measured and safe(measured.wheelbase) or
    math.max(2.0, safe(car.aabbSize and car.aabbSize.z, 4.5) * 0.58)
  p.frontAxleSlip = measured and safe(measured.frontAxleAngle) or 0
  p.rearAxleSlip = measured and safe(measured.rearAxleAngle) or 0
  p.frontTyreSlip = measured and safe(measured.frontSlipDeg) or 0
  p.rearTyreSlip = measured and safe(measured.rearSlipDeg) or 0
  p.rearWheelSlip = wheelSlip(car)
  p.yawRate = yawRate
  return speed, beta, yawRate, lateralVelocity
end

function DriftController.setup(st, helpers)
  state, H = st, helpers
  state.drift = state.drift or { cars = {} }
  state.drift.cars = state.drift.cars or {}
  route, routeCount, routeLoop, routeNodes = nil, nil, nil, nil
  return true
end

function DriftController.reset(carIndex)
  local ok, controls = pcall(ac.overrideCarControls, carIndex)
  if ok and controls then
    controls.combineAxis = false
    controls.steer, controls.gas, controls.brake, controls.handbrake = 0, 0, 0, 0
  end
  if state and state.drift and state.drift.cars then
    state.drift.cars[carIndex] = nil
  end
end

function DriftController.failSafe(carIndex, reason)
  local p = state and state.drift and state.drift.cars and state.drift.cars[carIndex]
  local ok, controls = pcall(ac.overrideCarControls, carIndex)
  if ok and controls then
    controls.combineAxis = false
    controls.steer = clamp(safe(p and p.steer), -0.35, 0.35)
    controls.gas, controls.brake, controls.handbrake = 0, 0.25, 0
  end
  if H and H.log then
    H.log('DRIFT_FAILSAFE id=%d reason=%s', carIndex, tostring(reason))
  end
end

function DriftController.update(carIndex, car, dt)
  if not state or not H or not car or not car.isActive then return false, 'inactive' end
  if car.physicsAvailable == false or not car.velocity or not car.look then
    return false, 'physics_unavailable'
  end
  if #state.nodes < 3 then return false, 'route_missing' end
  if not refreshRoute() then return false, 'route_invalid' end

  state.drift = state.drift or { cars = {} }
  state.drift.cars = state.drift.cars or {}
  local p = state.drift.cars[carIndex]
  if not p then
    p = { routeLocked = false, joining = true, steer = 0, gas = 0, brake = 0,
      betaFiltered = 0, yawFiltered = 0, logTimer = 0 }
    state.drift.cars[carIndex] = p
  end

  local speed = math.max(0, safe(car.speedMs))
  local step = physicsDt(car, p, dt)
  local projection = project(car, p, speed, step)
  if not projection then
    p.lostTime = safe(p.lostTime) + step
    -- Stay in exclusive RoutePilot control while reacquiring the recorded line.
    -- A brief projection miss must never switch this car to the unrelated
    -- ordinary Driver or silently back to stock AC route following.
    local controls = ac.overrideCarControls(carIndex)
    if controls then
      controls.combineAxis = false
      controls.steer = safe(p.steer)
      controls.gas = 0
      controls.brake = p.lostTime < 0.5 and 0.12 or 0.28
      controls.handbrake = 0
    end
    return true, 'projection_reacquire'
  end
  p.lostTime = 0
  p.routeLocked = true
  p.routeProgress, p.segment = projection.s, projection.seg
  p.lateral = projection.lateral

  local current = Geometry.sample(route, projection.s)
  local preview = Geometry.sample(route, projection.s + math.max(8.0, speed * 0.55))
  local far = Geometry.sample(route, projection.s + math.max(18.0, speed * 0.95))
  if not current or not preview or not far then return false, 'route_sample_missing' end

  local v, beta, yawRate, lateralVelocity = estimate(car, p, step, current)
  local k0 = safe(current.k)
  local targetBeta = 0.0

  -- Ctrl+8 leaves the player's car at the player's actual position. It must
  -- first join the recorded route; treating the nearest projection as if the
  -- car were already on the route makes the normal preview controller cut
  -- diagonally across the track at an unsafe speed.
  if p.joining then
    local hx, hz = normalize(car.look.x, car.look.z)
    local alignment = clamp(hx * projection.tx + hz * projection.tz, -1, 1)
    local headingError = math.abs(signedAngle(hx, hz, projection.tx, projection.tz))
    if projection.distance <= CFG.JOIN_DISTANCE and
        math.abs(projection.lateral) <= CFG.JOIN_LATERAL and
        headingError <= CFG.JOIN_HEADING then
      p.joining = false
      p.joinedAt = projection.s
      -- Carry the low join speed into LINE_TRACK; do not jump to the
      -- cruise target on the exact frame the connector finishes.
      p.plannedSpeed = CFG.JOIN_SPEED
      p.steerFiltered = p.steer
      H.log('ROUTE_JOIN_COMPLETE id=%d distance=%.2f lateral=%.2f heading=%.3f',
        carIndex, projection.distance, projection.lateral, headingError)
    else
      -- Aim at a short point ahead of the nearest route projection. The
      -- preview grows with the distance to the line, but remains short enough
      -- to make the connector converge instead of driving parallel to it.
      local joinLookahead = clamp(4.0 + projection.distance * 0.35 +
        v * 0.20, 5.0, 10.0)
      local joinTarget = Geometry.sample(route, projection.s + joinLookahead)
      if not joinTarget then return false, 'join_target_missing' end
      local dx, dz = joinTarget.x - car.position.x, joinTarget.z - car.position.z
      local targetDistance = math.max(0.5, math.sqrt(dx * dx + dz * dz))
      local alpha = signedAngle(hx, hz, dx / targetDistance, dz / targetDistance)
      local joinCurvature = 2.0 * math.sin(alpha) / targetDistance
      local steerTarget = clamp(joinCurvature * CFG.STEER_GAIN, -0.72, 0.72)
      local filter = clamp(step / (CFG.STEER_FILTER + step), 0, 1)
      p.steerFiltered = lerp(safe(p.steerFiltered, steerTarget), steerTarget, filter)
      local maxStep = CFG.STEER_RATE * step
      p.steer = clamp(safe(p.steer) +
        clamp(p.steerFiltered - safe(p.steer), -maxStep, maxStep), -0.72, 0.72)

      local targetSpeed = CFG.JOIN_SPEED
      local speedError = targetSpeed - v
      local gas = clamp(0.28 + speedError * 0.12, 0.0, 0.42)
      local brake = v > targetSpeed + 0.45 and
        clamp((v - targetSpeed - 0.45) * 0.35, 0.0, 1.0) or 0.0
      if brake > 0 then gas = 0 end
      p.gas, p.brake = gas, brake
      local ok, controls = pcall(ac.overrideCarControls, carIndex)
      if not ok or not controls then return false, 'join_control_override_failed' end
      controls.combineAxis = false
      controls.steer, controls.gas, controls.brake, controls.handbrake =
        p.steer, p.gas, p.brake, 0

      p.logTimer = safe(p.logTimer) + step
      if p.logTimer >= CFG.LOG_INTERVAL then
        p.logTimer = p.logTimer - CFG.LOG_INTERVAL
        H.log('DRIFT_TRACE phase=ROUTE_JOIN id=%d v=%.2f targetV=%.2f route=%.2f seg=%d lateral=%.2f distance=%.2f heading=%.3f align=%.3f lookahead=%.2f steer=%.3f gas=%.3f brake=%.3f',
          carIndex, v, targetSpeed, safe(p.routeProgress), safe(p.segment),
          safe(projection.lateral), safe(projection.distance), headingError,
          alignment, joinLookahead, p.steer, p.gas, p.brake)
      end
      return true, 'route_join'
    end
  end

  -- Stage 1 is deliberately a conventional path follower, not a drift model.
  -- Pure-pursuit aims at a point on the recorded spline; this is the missing
  -- primary steering term that the old beta/yaw-only controller did not have.
  -- The normal RoutePilot Driver owns path tracking. Drift mode consumes its
  -- steering result and adds only a bounded sideslip correction below.
  local baseSteer, pathState = Driver.calculatePathSteering(carIndex, car, step)
  if baseSteer == nil or not pathState then return false, 'classic_driver_unavailable' end
  local lookahead = safe(pathState.lookahead, math.max(8.0, v * 0.45 + 7.0))
  local pursuitCurvature = safe(pathState.pursuitCurvature)
  local left, right = getBounds(current)
  local halfWidth = math.max(0.75, safe(car.aabbSize and car.aabbSize.x, 2.0) * 0.5)
  -- The classic Driver has already transformed the saved boundaries into the
  -- spline frame and accounted for the complete vehicle footprint. Reuse its
  -- corridor instead of applying raw segment bounds in a different frame.
  local safeMin = finite(pathState.boundarySafeMin) and
    pathState.boundarySafeMin or (left + halfWidth + CFG.BOUND_MARGIN)
  local safeMax = finite(pathState.boundarySafeMax) and
    pathState.boundarySafeMax or (right - halfWidth - CFG.BOUND_MARGIN)
  if safeMin > safeMax then
    local center = (safeMin + safeMax) * 0.5
    safeMin, safeMax = center, center
  end
  local previewTime = clamp(lookahead / math.max(5.0, v), 0.35, 1.25)
  local predictedLateral = projection.lateral + lateralVelocity * previewTime
  local safePredicted = clamp(predictedLateral, safeMin, safeMax)
  local boundaryError = safePredicted - predictedLateral
  local clearance = math.min(safePredicted - safeMin, safeMax - safePredicted)
  local boundaryRisk = clamp((1.5 - clearance) / 1.5, 0, 1)
  local outsideSafe = predictedLateral < safeMin or predictedLateral > safeMax
  local movingOutward = boundaryError * lateralVelocity < -0.05
  -- The classic Driver already closes the path/yaw loop and applies its own
  -- boundary steering. Keep its steering untouched as the base command.
  local desiredCurvature = pursuitCurvature

  -- Signed beta is the angle from the vehicle's forward axis to its velocity.
  -- On a positive-curvature (left) bend, positive beta means the nose points
  -- to the right of the velocity vector. To build that slip, steering must
  -- initially move right (negative in the RoutePilot steering convention).
  -- The previous negative feedback sign did exactly the opposite and erased
  -- the requested drift angle.
  -- Keep bend direction stable through noisy near-zero curvature samples.
  -- A reversal is accepted only after the opposite bend is spatially real and
  -- persists briefly; straight sections fade the requested slip back to zero.
  local bendCandidate = math.abs(k0) >= 0.006 and (k0 >= 0 and 1 or -1) or 0
  if p.curvatureSign == nil then p.curvatureSign = bendCandidate end
  if bendCandidate ~= 0 and bendCandidate ~= p.curvatureSign then
    if p.pendingCurvatureSign ~= bendCandidate then
      p.pendingCurvatureSign = bendCandidate
      p.pendingCurvatureTime = 0
    else
      p.pendingCurvatureTime = safe(p.pendingCurvatureTime) + step
      if p.pendingCurvatureTime >= 0.24 then
        p.curvatureSign = bendCandidate
        p.pendingCurvatureSign = nil
        p.pendingCurvatureTime = 0
      end
    end
  else
    p.pendingCurvatureSign = nil
    p.pendingCurvatureTime = 0
  end
  local bendBlend = clamp((math.abs(k0) - 0.002) / 0.010, 0, 1)
  -- The saved route and boundary controller have absolute priority over
  -- building slip. When the predicted body footprint approaches an edge,
  -- fade the drift request out and stop countersteer from cancelling the
  -- path follower's recovery command. This is especially important in bends:
  -- the old full-authority yaw loop countersteered while the car was already
  -- running wide, turning a recoverable line error into a boundary impact.
  local driftAuthority = clamp((0.68 - boundaryRisk) / 0.43, 0, 1)
  if outsideSafe and movingOutward then driftAuthority = 0 end
  local betaMagnitude = clamp(CFG.BETA_MIN + math.abs(k0) *
    CFG.BETA_CURVE_GAIN, CFG.BETA_MIN, CFG.BETA_MAX) * bendBlend
  local targetBetaForCurve = (p.curvatureSign or 0) *
    betaMagnitude * driftAuthority
  local betaAlpha = clamp(step / (0.18 + step), 0, 1)
  p.targetBetaFiltered = lerp(safe(p.targetBetaFiltered), targetBetaForCurve, betaAlpha)
  targetBeta = p.targetBetaFiltered
  -- Closed-loop yaw-rate control is an overlay on the classic path follower,
  -- never a replacement for it. Its authority is removed near a boundary so
  -- it cannot countersteer against the inward path correction.
  local desiredBetaRate = clamp(
    (targetBeta - beta) * 1.8 - p.betaRate * 0.25, -0.90, 0.90)
  local targetYawRate = pursuitCurvature * v - desiredBetaRate
  local yawError = targetYawRate - p.yawFiltered
  local yawCorrection = clamp(
    yawError * 1.6 / math.max(12.0, v) * 4.5, -0.24, 0.24) *
    driftAuthority
  local correctionAlpha = clamp(step / (CFG.STEER_FILTER + step), 0, 1)
  p.driftCorrectionFiltered = lerp(
    safe(p.driftCorrectionFiltered), yawCorrection, correctionAlpha)
  local correctionStep = CFG.STEER_RATE * step * 0.65
  p.driftCorrection = safe(p.driftCorrection) + clamp(
    p.driftCorrectionFiltered - safe(p.driftCorrection),
    -correctionStep, correctionStep)
  p.steer = clamp(baseSteer + p.driftCorrection, -0.95, 0.95)
  p.driftAuthority = driftAuthority
  p.baseSteer = baseSteer
  p.targetBeta = targetBeta

  -- Build a stable backward speed envelope on a fixed arc-length grid.
  -- Curvature is averaged over a short spatial window to suppress spline
  -- sampling spikes, while the 2 m grid prevents the old 5 m phase jumps.
  local plannedLimit = CFG.MAX_SPEED
  local distance = 0.0
  while distance <= CFG.PLAN_HORIZON do
    local center = Geometry.sample(route, projection.s + distance)
    local before = Geometry.sample(route, projection.s + math.max(0, distance - 2.0))
    local after = Geometry.sample(route, projection.s + distance + 2.0)
    if not center or not before or not after then break end

    local curvature = (
      math.abs(safe(before.k)) +
      2.0 * math.abs(safe(center.k)) +
      math.abs(safe(after.k))
    ) * 0.25

    if curvature > 0.0015 then
      local curveSpeed = math.sqrt(CFG.MAX_LAT_ACCEL / curvature)
      local approachSpeed = math.sqrt(
        curveSpeed * curveSpeed + 2.0 * CFG.BRAKE_ACCEL * distance)
      plannedLimit = math.min(plannedLimit, approachSpeed)
    end

    distance = distance + CFG.PLAN_STEP
    if not route.loop and projection.s + distance >= route.total then break end
  end

  plannedLimit = clamp(plannedLimit, CFG.MIN_SPEED, CFG.MAX_SPEED)
  -- A distant Ctrl+8 adoption must remain slow until the car is actually
  -- inside the saved corridor.
  if projection.distance > 8.0 then
    plannedLimit = math.min(plannedLimit, 7.0)
  elseif projection.distance > 4.0 then
    plannedLimit = math.min(plannedLimit, 10.0)
  end

  -- Asymmetric slew limiting: slow down decisively for a corner, but do not
  -- let a one-frame curvature fluctuation immediately command full throttle.
  local previousLimit = safe(p.plannedSpeed, plannedLimit)
  local maxRise = CFG.SPEED_RISE_RATE * step
  local maxFall = CFG.SPEED_FALL_RATE * step
  local targetSpeed = previousLimit + clamp(
    plannedLimit - previousLimit, -maxFall, maxRise)
  targetSpeed = clamp(targetSpeed, CFG.MIN_SPEED, CFG.MAX_SPEED)
  p.plannedSpeed = targetSpeed

  local speedError = targetSpeed - v
  local gas = clamp(0.30 + speedError * 0.085, 0.0, 1.0)
  local brake = 0.0
  if v > targetSpeed + 0.45 then
    brake = clamp((v - targetSpeed - 0.45) * 0.28, 0.0, 1.0)
    gas = 0.0
  end

  -- Boundary risk alone must never hold the car stopped. Brake only while
  -- the predicted footprint is outside the safe corridor AND lateral motion
  -- is still carrying the car farther outward. If it is moving inward (or is
  -- nearly stationary), let the classic path/boundary steering recover it.
  if outsideSafe and movingOutward then
    local overshoot = math.max(safeMin - predictedLateral,
      predictedLateral - safeMax, 0)
    local outwardSpeed = math.max(0, math.abs(lateralVelocity) - 0.5)
    -- Keep only enough braking to arrest outward motion; the steering
    -- recovery now has priority and must not be buried under prolonged braking.
    local recoveryBrake = clamp(0.10 + overshoot * 0.08 +
      outwardSpeed * 0.05, 0.10, 0.28)
    gas = 0.0
    brake = math.max(brake, recoveryBrake)
  elseif outsideSafe then
    -- Once lateral motion is inward, restore drive progressively instead of
    -- trapping the car at a permanent 0.35 throttle ceiling outside the line.
    local inwardRecovery = boundaryError * lateralVelocity > 0.05
    gas = math.min(gas, inwardRecovery and 0.75 or 0.45)
    brake = 0.0
  elseif boundaryRisk > 0.82 then
    -- Risk is predictive, not proof of an imminent departure. Limit power only
    -- while lateral velocity is actually carrying the footprint outward.
    if movingOutward then
      gas = math.min(gas, 0.20)
      brake = math.max(brake, 0.12)
    else
      gas = math.min(gas, 0.75)
    end
  elseif boundaryRisk > 0.65 then
    gas = math.min(gas, 0.80)
  end
  p.gas, p.brake = gas, brake
  p.targetBeta, p.targetSpeed = targetBeta, targetSpeed
  p.targetYawRate, p.yawError = targetYawRate, yawError
  p.boundaryRisk, p.boundaryError = boundaryRisk, boundaryError
  p.curvature = desiredCurvature

  local ok, controls = pcall(ac.overrideCarControls, carIndex)
  if ok and controls then
    controls.combineAxis = false
    controls.steer = p.steer
    controls.gas = p.gas
    controls.brake = p.brake
    controls.handbrake = 0
  else
    return false, 'control_override_failed'
  end

  p.logTimer = safe(p.logTimer) + step
  if p.logTimer >= CFG.LOG_INTERVAL then
    p.logTimer = p.logTimer - CFG.LOG_INTERVAL
    H.log('DRIFT_TRACE phase=LINE_TRACK id=%d v=%.2f targetV=%.2f route=%.2f seg=%d lateral=%.2f bounds=[%.2f,%.2f] beta=%.3f betaTarget=%.3f yaw=%.3f yawTarget=%.3f yawErr=%.3f k=%.5f steer=%.3f baseSteer=%.3f driftCorr=%.3f driftAuth=%.2f gas=%.3f brake=%.3f rearSlip=%.3f rearTyre=%.2f boundaryRisk=%.2f boundaryErr=%.2f projection=%.2f axleValid=%d',
      carIndex, v, targetSpeed, safe(p.routeProgress), safe(p.segment),
      safe(p.lateral), safe(left), safe(right), beta, targetBeta,
      yawRate, targetYawRate, yawError, k0, p.steer, baseSteer,
      p.driftCorrection, driftAuthority, p.gas, p.brake,
      p.rearWheelSlip, p.rearTyreSlip, boundaryRisk, boundaryError,
      projection.distance, p.axleValid and 1 or 0)
  end
  return true
end

return DriftController
