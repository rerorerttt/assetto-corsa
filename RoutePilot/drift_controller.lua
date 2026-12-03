-- RoutePilot/drift_controller.lua
-- Independent closed-loop drift controller. Uses only the recorded route and
-- saved boundaries; it never reads AC fastline or reuses ordinary Driver logic.
local DriftController = {}
local Geometry = require('route_geometry')
local VehicleDynamics = require('vehicle_dynamics')

local CFG = {
  MIN_SPEED = 8.0,
  MAX_SPEED = 55.0,
  MAX_LAT_ACCEL = 11.8,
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
  LOG_INTERVAL = 0.10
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
  if not result then return nil end
  if result.distance > (locked and 12.0 or 8.0) then return nil end
  local hx, hz = normalize(car.look.x, car.look.z)
  if hx * result.tx + hz * result.tz < -0.15 then return nil end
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

function DriftController.update(carIndex, car, dt)
  if not state or not H or not car or not car.isActive then return false, 'inactive' end
  if car.physicsAvailable == false or not car.localVelocity or
      not car.localAngularVelocity or not car.wheels then
    return false, 'physics_unavailable'
  end
  if safe(car.tractionType, -1) ~= 0 then return false, 'not_rwd' end
  if #state.nodes < 3 then return false, 'route_missing' end
  if not refreshRoute() then return false, 'route_invalid' end

  state.drift = state.drift or { cars = {} }
  state.drift.cars = state.drift.cars or {}
  local p = state.drift.cars[carIndex]
  if not p then
    p = { routeLocked = false, steer = 0, gas = 0, brake = 0,
      betaFiltered = 0, yawFiltered = 0, logTimer = 0 }
    state.drift.cars[carIndex] = p
  end

  local speed = math.max(0, safe(car.speedMs))
  local step = physicsDt(car, p, dt)
  local projection = project(car, p, speed, step)
  if not projection then
    p.routeLocked = false
    p.lostTime = safe(p.lostTime) + step
    if p.lostTime > 0.35 then return false, 'route_projection_lost' end
    -- Brief projection gaps retain the last stable command without a full stop.
    local controls = ac.overrideCarControls(carIndex)
    if controls then
      controls.combineAxis = false
      controls.steer, controls.gas, controls.brake, controls.handbrake =
        safe(p.steer), safe(p.gas, 0.35), 0, 0
    end
    return true, 'projection_hold'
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
  local k0, k1, k2 = safe(current.k), safe(preview.k), safe(far.k)
  local maxCurve = math.max(math.abs(k0), math.abs(k1), math.abs(k2))
  local curveSign = math.abs(k0) > 0.0007 and (k0 > 0 and 1 or -1) or
    (math.abs(k1) > 0.0007 and (k1 > 0 and 1 or -1) or 0)
  local targetBeta = 0
  if curveSign ~= 0 then
    targetBeta = curveSign * clamp(CFG.BETA_MIN +
      math.sqrt(maxCurve) * CFG.BETA_CURVE_GAIN, CFG.BETA_MIN, CFG.BETA_MAX)
  end

  local left, right = getBounds(current)
  local previewLeft, previewRight = getBounds(preview)
  local farLeft, farRight = getBounds(far)
  local halfWidth = math.max(0.75, safe(car.aabbSize and car.aabbSize.x, 2.0) * 0.5)
  local safeMin = math.max(left, previewLeft, farLeft) + halfWidth + CFG.BOUND_MARGIN
  local safeMax = math.min(right, previewRight, farRight) - halfWidth - CFG.BOUND_MARGIN
  if safeMin > safeMax then return false, 'corridor_too_narrow' end

  local previewTime = clamp(CFG.BOUND_LOOKAHEAD, 0.35, 1.15)
  local predictedLateral = projection.lateral + lateralVelocity * previewTime
  local safePredicted = clamp(predictedLateral, safeMin, safeMax)
  local boundaryError = safePredicted - predictedLateral
  local clearance = math.min(safePredicted - safeMin, safeMax - safePredicted)
  local boundaryRisk = clamp((0.55 - clearance) / 0.55, 0, 1)
  local boundarySteer = clamp(boundaryError * 0.12 -
    lateralVelocity * 0.045 * boundaryRisk, -0.38, 0.38)

  local targetSpeed = CFG.MAX_SPEED
  for _, sample in ipairs({ current, preview, far }) do
    local curvature = math.abs(safe(sample.k))
    if curvature > 0.0005 then
      targetSpeed = math.min(targetSpeed,
        math.sqrt(CFG.MAX_LAT_ACCEL / curvature))
    end
  end
  targetSpeed = clamp(targetSpeed, CFG.MIN_SPEED, CFG.MAX_SPEED)
  if projection.distance > 3.0 then
    targetSpeed = math.min(targetSpeed, math.max(CFG.MIN_SPEED, v - 1.5))
  end

  local targetYawRate = v * k0
  local yawError = targetYawRate - p.yawFiltered
  local betaError = p.betaFiltered - targetBeta
  local yawFeedback = clamp(yawError * CFG.YAW_KP /
    math.max(12.0, v) * CFG.STEER_GAIN, -0.32, 0.32)
  -- A positive beta error means the body is over-rotated relative to the path:
  -- steer back toward the velocity vector instead of adding more yaw.
  local betaFeedback = clamp(betaError * CFG.BETA_KP +
    clamp(safe(p.betaRate), -3.0, 3.0) * CFG.BETA_KD, -0.42, 0.42)
  local steerTarget = clamp(k0 * CFG.STEER_GAIN +
    betaFeedback + yawFeedback + boundarySteer, -1.0, 1.0)
  local filter = clamp(step / (CFG.STEER_FILTER + step), 0, 1)
  p.steerFiltered = lerp(safe(p.steerFiltered, steerTarget), steerTarget, filter)
  local maxStep = CFG.STEER_RATE * step
  p.steer = clamp(safe(p.steer) +
    clamp(p.steerFiltered - safe(p.steer), -maxStep, maxStep), -1, 1)

  local speedError = targetSpeed - v
  local gas = clamp(0.32 + speedError * 0.070, 0, 1.0)
  local brake = 0
  if v <= targetSpeed + 1.0 then
    local rearSlipError = CFG.REAR_SLIP_TARGET - p.rearWheelSlip
    gas = clamp(gas + clamp(rearSlipError * 0.65, -0.24, 0.18), 0.08, 1.0)
    if math.abs(targetBeta) > 0.12 and math.abs(beta) < 0.08 then
      gas = math.min(1.0, gas + 0.08)
    end
    if p.rearWheelSlip > 0.42 then
      gas = math.max(0.12, gas - clamp((p.rearWheelSlip - 0.42) * 0.9, 0, 0.38))
    end
  else
    gas = 0
  end
  if v > targetSpeed + 4.0 then
    brake = clamp((v - targetSpeed - 4.0) * 0.055, 0, 0.28)
  end

  if boundaryRisk > 0.82 then
    gas = math.min(gas, 0.30)
    brake = math.max(brake, 0.04)
  end
  if math.abs(boundaryError) > 1.0 then
    gas = math.min(gas, 0.18)
    brake = math.max(brake, 0.10)
  end

  p.gas, p.brake = gas, brake
  p.targetBeta, p.targetSpeed = targetBeta, targetSpeed
  p.targetYawRate, p.yawError = targetYawRate, yawError
  p.boundaryRisk, p.boundaryError = boundaryRisk, boundaryError
  p.curvature = k0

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
    H.log('DRIFT_TRACE id=%d v=%.2f targetV=%.2f route=%.2f seg=%d lateral=%.2f bounds=[%.2f,%.2f] beta=%.3f betaTarget=%.3f yaw=%.3f yawTarget=%.3f yawErr=%.3f k=%.5f steer=%.3f gas=%.3f brake=%.3f rearSlip=%.3f rearTyre=%.2f boundaryRisk=%.2f boundaryErr=%.2f projection=%.2f axleValid=%d',
      carIndex, v, targetSpeed, safe(p.routeProgress), safe(p.segment),
      safe(p.lateral), safe(left), safe(right), beta, targetBeta,
      yawRate, targetYawRate, yawError, k0, p.steer, p.gas, p.brake,
      p.rearWheelSlip, p.rearTyreSlip, boundaryRisk, boundaryError,
      projection.distance, p.axleValid and 1 or 0)
  end
  return true
end

return DriftController
