-- RoutePilot 1.39: Race Mode CSP force dynamics.
-- This module is intentionally used only by driver.lua (Race Mode).
-- physics.addForce is an impulse-style API: force vectors are scaled by dt.
-- CSP documents that using it invalidates the current lap.
local ForceDynamics = {}

local G = 9.80665
local MAX_NET_ACCEL = 22.0
local MAX_NET_DECEL = 24.0
local MAX_EXTERNAL_ACCEL = 32.0
local SPEED_ERROR_GAIN = 3.0
local BODY_SLIP_START = math.rad(15.0)
local BODY_SLIP_FULL = math.rad(42.0)
local REAR_SLIP_START = math.rad(20.0)
local REAR_SLIP_FULL = math.rad(45.0)
local MAX_YAW_ACCEL = 8.0
local MAX_SIDE_ACCEL = 5.0
local LOG_INTERVAL = 0.50
local PERMISSION_RECHECK = 0.75

local permissionCache = nil
local permissionTimer = 0
local permissionReason = "not_checked"

local function finite(value)
  return type(value) == "number" and value == value and
    value ~= math.huge and value ~= -math.huge
end

local function number(value, fallback)
  if finite(value) then return value end
  return fallback or 0
end

local function clamp(value, lo, hi)
  return math.max(lo, math.min(hi, value))
end

local function lerp(a, b, t)
  return a + (b - a) * t
end

local function logLine(log, format, ...)
  if type(log) == "function" then
    pcall(log, format, ...)
  end
end

local function physicsPermission(dt)
  permissionTimer = permissionTimer - math.max(0, number(dt))
  if permissionCache ~= nil and permissionTimer > 0 then
    return permissionCache, permissionReason
  end

  -- Same permission gate as Armageddon's canWritePhysicsChanges():
  -- an editable CSP physics API must exist, then consult physics.allowed().
  if type(physics) ~= "table" or
      type(physics.setCarRestrictor) ~= "function" or
      type(physics.addForce) ~= "function" then
    permissionCache = false
    permissionReason = "physics_write_api_missing"
  elseif type(physics.allowed) == "function" then
    local ok, allowed = pcall(physics.allowed)
    permissionCache = ok and allowed == true
    permissionReason = permissionCache and "allowed" or
      (ok and "track_or_session_denied" or "allowed_check_failed")
  else
    permissionCache = true
    permissionReason = "allowed_api_absent_armageddon_fallback"
  end

  permissionTimer = PERMISSION_RECHECK
  return permissionCache, permissionReason
end

-- Match Armageddon's proven physics.addForce call convention:
-- application point is local to the car, but force vector is WORLD-space.
-- Convert local longitudinal/lateral/up components through the live car basis.
local function addBodyForce(carIndex, car, position, localX, localY, localZ)
  local look, side, up = car and car.look, car and car.side, car and car.up
  if not look or not side or not up then
    return false, "car_world_axes_unavailable"
  end
  local worldForce = vec3(
    number(side.x) * localX + number(up.x) * localY + number(look.x) * localZ,
    number(side.y) * localX + number(up.y) * localY + number(look.y) * localZ,
    number(side.z) * localX + number(up.z) * localY + number(look.z) * localZ)
  local ok, err = pcall(physics.addForce,
    carIndex, position, true, worldForce, false, -1)
  if not ok then return false, tostring(err) end
  return true
end

local function resetFrameState(p)
  p.forceDynamicsActive = false
  p.forceDynamicsLongAccel = 0
  p.forceDynamicsSideAccel = 0
  p.forceDynamicsYawAccel = 0
  p.forceDynamicsYawRisk = 0
end

local function eligible(car, p, dt)
  if not car or not p or dt <= 0 or car.isActive == false then
    return false, "inactive"
  end
  if p.projectionLost then return false, "route_projection_lost" end
  if p.offTrackRecovering then return false, "offtrack_recovery" end
  if p.racingPlanBlocked then return false, "racing_plan_blocked" end
  if not p.routeLocked or not finite(p.targetSpeed) then
    return false, "no_valid_speed_plan"
  end
  if number(car.gear, 1) < 0 then return false, "reverse_gear" end
  return true
end

local function estimateEngineAcceleration(car, p, dt)
  local fallback = clamp(number(p.accelEstimate, 4.0), 0.5, 18.0)
  local measured = car.acceleration and car.acceleration.z
  if not p.forceDynamicsActive or not finite(measured) then
    p.forceDynamicsEngineAccel = p.forceDynamicsEngineAccel or fallback
    return clamp(number(p.forceDynamicsEngineAccel, fallback), 0.0, 18.0)
  end

  -- CSP reports acceleration in G. Subtract the previous frame's applied
  -- longitudinal force so this estimate tracks engine output, not our own
  -- virtual brake/accelerator.
  local rawEngine = measured * G - number(p.forceDynamicsLongAccel)
  if not finite(rawEngine) or rawEngine < -3.0 or rawEngine > 20.0 then
    return clamp(number(p.forceDynamicsEngineAccel, fallback), 0.0, 18.0)
  end

  local previous = number(p.forceDynamicsEngineAccel, fallback)
  local alpha = clamp(dt / (0.35 + dt), 0.02, 0.14)
  p.forceDynamicsEngineAccel = lerp(previous, clamp(rawEngine, 0.0, 18.0), alpha)
  return p.forceDynamicsEngineAccel
end

local function calculateYawCorrection(car, p, mass, dt)
  local speed = math.max(0, number(car.speedMs))
  if speed < 3.0 then return 0, 0, 0 end

  -- Race driver's yaw signal uses the route convention. CSP localAngularVelocity.y
  -- has the opposite sign; driver.lua already converts it into yawRateFiltered.
  local curvature = number(p.steerCurvature, number(p.pathCurvature))
  local yawTarget = curvature * speed
  local yawActual = number(p.yawRateFiltered, number(p.yawRate))
  local yawError = yawTarget - yawActual

  local bodySlip = math.abs(number(p.slipAngle))
  local rearSlip = math.rad(math.abs(number(p.rearTireSlipDeg)))
  local bodyRisk = clamp(
    (bodySlip - BODY_SLIP_START) /
      math.max(0.01, BODY_SLIP_FULL - BODY_SLIP_START), 0, 1)
  local rearRisk = clamp(
    (rearSlip - REAR_SLIP_START) /
      math.max(0.01, REAR_SLIP_FULL - REAR_SLIP_START), 0, 1) * 0.75
  local yawThreshold = 1.15 + math.abs(yawTarget) * 0.70
  local yawRisk = clamp((math.abs(yawError) - yawThreshold) / 2.4, 0, 1)
  local risk = math.max(bodyRisk, rearRisk, yawRisk,
    clamp(number(p.oversteerRisk) * 0.70, 0, 1))

  if risk < 0.08 then return yawError, risk, 0 end

  local yawAccelRoute = clamp(yawError * 3.4, -MAX_YAW_ACCEL, MAX_YAW_ACCEL) * risk
  local aabb = car.aabbSize
  local width = clamp(math.abs(number(aabb and aabb.x, 1.9)), 1.2, 2.8)
  local length = clamp(math.abs(number(aabb and aabb.z, 4.5)), 3.0, 6.0)
  local inertia = mass * clamp((length * length + width * width) / 12.0 * 0.75,
    0.8, 3.2)
  local wheelbase = number(p.measuredWheelbase)
  if wheelbase < 1.8 or wheelbase > 3.8 then
    wheelbase = clamp(length * 0.62, 2.0, 3.4)
  end

  -- Convert route-positive angular acceleration into a force couple.
  -- With CSP's local axes, front Fx < 0 and rear Fx > 0 create route-positive
  -- yaw correction because CSP localAngularVelocity.y has the opposite sign.
  local yawImpulse = inertia * yawAccelRoute * dt / wheelbase
  local yawImpulseLimit = mass * 4.5 * dt
  yawImpulse = clamp(yawImpulse, -yawImpulseLimit, yawImpulseLimit)
  if math.abs(yawImpulse) < 0.01 then yawImpulse = 0 end
  p.forceDynamicsYawAccel = yawAccelRoute
  p.forceDynamicsYawRisk = risk
  return yawError, risk, yawImpulse, wheelbase
end

local function calculateSideCorrection(car, p, mass, dt, risk)
  if risk <= 0.12 then return 0, 0 end
  local velocity = car.localVelocity
  if not velocity then return 0, 0 end

  local longitudinal = number(velocity.z)
  if longitudinal < 3.0 then return 0, 0 end
  local lateral = number(velocity.x)
  local slip = math.atan(lateral / math.max(0.5, longitudinal))
  if math.abs(slip) < math.rad(25.0) then return 0, 0 end

  -- Keep a controlled residual slip angle; remove only the excess sideways
  -- velocity once the body has entered a genuine high-angle instability.
  local targetSlip = clamp(slip, -math.rad(14.0), math.rad(14.0))
  local targetLateral = math.tan(targetSlip) * longitudinal
  local sideAccel = clamp((targetLateral - lateral) * 0.38,
    -MAX_SIDE_ACCEL, MAX_SIDE_ACCEL) * risk
  return sideAccel, mass * sideAccel * dt
end

function ForceDynamics.update(carIndex, car, p, dt, log)
  dt = clamp(number(dt), 0, 0.05)
  if dt <= 0 then return false end

  local allowed, reason = physicsPermission(dt)
  if not allowed then
    resetFrameState(p)
    if p and not p.forceDynamicsDisabledLogged then
      p.forceDynamicsDisabledLogged = true
      logLine(log, "RACE_FORCE_DISABLED id=%d reason=%s",
        carIndex, tostring(reason))
    end
    return false
  end

  local isEligible, skipReason = eligible(car, p, dt)
  if not isEligible then
    resetFrameState(p)
    if p and p.forceDynamicsSkipReason ~= skipReason then
      p.forceDynamicsSkipReason = skipReason
      logLine(log, "RACE_FORCE_WAIT id=%d reason=%s",
        carIndex, tostring(skipReason))
    end
    if p then p.forceDynamicsWasActive = false end
    return false
  end
  p.forceDynamicsSkipReason = nil

  p.forceDynamicsYawAccel = 0
  p.forceDynamicsYawRisk = 0
  p.forceDynamicsSideAccel = 0

  if not p.forceDynamicsAwake then
    if type(physics.awakeCar) == "function" then
      pcall(physics.awakeCar, carIndex)
    end
    p.forceDynamicsAwake = true
  end

  local mass = clamp(number(car.mass, 1300.0), 300.0, 3500.0)
  local speed = math.max(0, number(car.speedMs))
  local targetSpeed = clamp(number(p.targetSpeed), 0.0, 120.0)
  local engineAccel = estimateEngineAcceleration(car, p, dt)
  local localVelocity = car.localVelocity
  local signedLongitudinalSpeed = localVelocity and
    number(localVelocity.z, speed) or speed

  -- If the car is pointed more than 90° away from its route, its local
  -- forward axis faces against the route. Keep the force controller active
  -- through a spin and request speed along the route, not along the bonnet.
  -- Hysteresis prevents direction flapping while the car is crossing 90°.
  local directionSign = number(p.forceDynamicsDirectionSign, 1)
  local headingError = math.abs(number(p.headingError))
  if headingError > math.rad(105.0) then
    directionSign = -1
  elseif headingError < math.rad(75.0) then
    directionSign = 1
  end
  p.forceDynamicsDirectionSign = directionSign
  local signedTargetSpeed = targetSpeed * directionSign

  -- The planner remains the speed envelope. RoutePilot keeps full throttle;
  -- CSP supplies the missing positive or negative acceleration to track it.
  local requestedNetAccel = clamp(
    (signedTargetSpeed - signedLongitudinalSpeed) * SPEED_ERROR_GAIN,
    -MAX_NET_DECEL, MAX_NET_ACCEL)
  local externalLongAccel = clamp(
    requestedNetAccel - engineAccel,
    -MAX_EXTERNAL_ACCEL, MAX_EXTERNAL_ACCEL)
  local longImpulse = mass * externalLongAccel * dt
  local impulseLimit = mass * MAX_EXTERNAL_ACCEL * dt
  longImpulse = clamp(longImpulse, -impulseLimit, impulseLimit)

  local yawError, yawRisk, yawImpulse, wheelbase =
    calculateYawCorrection(car, p, mass, dt)
  local sideAccel, sideImpulse =
    calculateSideCorrection(car, p, mass, dt, yawRisk)

  local ok, err = addBodyForce(carIndex, car, vec3(0, 0, 0),
    0, 0, longImpulse)
  if not ok then
    resetFrameState(p)
    p.forceDynamicsWasActive = false
    if not p.forceDynamicsErrorLogged then
      p.forceDynamicsErrorLogged = true
      logLine(log, "RACE_FORCE_ERROR id=%d stage=longitudinal err=%s",
        carIndex, tostring(err))
    end
    return false
  end

  if math.abs(sideImpulse) > 0.01 then
    ok, err = addBodyForce(carIndex, car, vec3(0, 0, 0),
      sideImpulse, 0, 0)
    if not ok then
      p.forceDynamicsLongAccel = externalLongAccel
      p.forceDynamicsActive = true
      p.forceDynamicsWasActive = true
      p.gasDemand, p.gas, p.brake = 1.0, 1.0, 0.0
      logLine(log, "RACE_FORCE_PARTIAL id=%d stage=lateral err=%s",
        carIndex, tostring(err))
      return true
    end
  end

  if math.abs(yawImpulse) > 0.01 and wheelbase then
    ok, err = addBodyForce(carIndex, car,
      vec3(0, 0, wheelbase * 0.5), -yawImpulse, 0, 0)
    if ok then
      local rearOK, rearError = addBodyForce(carIndex, car,
        vec3(0, 0, -wheelbase * 0.5), yawImpulse, 0, 0)
      if not rearOK then
        -- Best-effort cancellation if only the front half of the yaw couple
        -- was accepted by CSP; do not leave a one-sided steering impulse.
        addBodyForce(carIndex, car, vec3(0, 0, wheelbase * 0.5),
          yawImpulse, 0, 0)
      end
      ok, err = rearOK, rearError
    end
    if not ok then
      p.forceDynamicsLongAccel = externalLongAccel
      p.forceDynamicsActive = true
      p.forceDynamicsWasActive = true
      p.gasDemand, p.gas, p.brake = 1.0, 1.0, 0.0
      logLine(log, "RACE_FORCE_PARTIAL id=%d stage=yaw err=%s",
        carIndex, tostring(err))
      return true
    end
  end

  p.gasDemand = 1.0
  p.gas = 1.0
  p.brake = 0.0
  p.forceDynamicsActive = true
  p.forceDynamicsWasActive = true
  p.forceDynamicsLongAccel = externalLongAccel
  p.forceDynamicsSideAccel = sideAccel
  p.forceDynamicsYawError = yawError
  p.forceDynamicsRequestedAccel = requestedNetAccel
  p.forceDynamicsEngineAccel = engineAccel
  p.forceDynamicsTargetSpeed = targetSpeed

  p.forceDynamicsLogTimer = number(p.forceDynamicsLogTimer) + dt
  if p.forceDynamicsLogTimer >= LOG_INTERVAL then
    p.forceDynamicsLogTimer = p.forceDynamicsLogTimer - LOG_INTERVAL
    if p.forceDynamicsLogTimer > LOG_INTERVAL then
      p.forceDynamicsLogTimer = 0
    end
    logLine(log,
      "RACE_FORCE car=%d speed=%.2f target=%.2f engine_a=%.2f net_a=%.2f csp_a=%.2f gas=1 brake=0 slip=%.1f yaw_err=%.2f yaw_risk=%.2f yaw_a=%.2f side_a=%.2f",
      carIndex, speed, targetSpeed, engineAccel, requestedNetAccel,
      externalLongAccel, math.deg(math.abs(number(p.slipAngle))),
      yawError, yawRisk, number(p.forceDynamicsYawAccel), sideAccel)
  end

  return true
end

return ForceDynamics
