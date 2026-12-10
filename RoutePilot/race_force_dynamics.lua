-- RoutePilot 1.41: deterministic F1-style CSP force controller.
-- Race Mode only. No per-car learning, CarSpecs reads or CarSpecs writes.
-- All forces are world-space and resolved against the active racing-line frame.
-- physics.addForce is scaled by dt exactly as documented by the CSP SDK.
local ForceDynamics = {}

local G = 9.80665
local MAX_NET_ACCEL = 55.0
local MAX_NET_DECEL = 65.0
local MAX_EXTERNAL_LONG = 130.0
local MAX_NET_LATERAL = 55.0
local MAX_EXTERNAL_LATERAL = 130.0
local SPEED_GAIN = 6.0
local TRACK_POSITION_GAIN = 18.0
local TRACK_VELOCITY_GAIN = 12.0
local YAW_RATE_GAIN = 7.0
local HEADING_RATE_GAIN = 2.5
local MAX_YAW_ACCEL = 30.0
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

local function normalize2(x, z)
  local length = math.sqrt(x * x + z * z)
  if length < 0.00001 then return 0, 1 end
  return x / length, z / length
end

local function logLine(log, format, ...)
  if type(log) == "function" then pcall(log, format, ...) end
end

local function physicsPermission(dt)
  permissionTimer = permissionTimer - math.max(0, number(dt))
  if permissionCache ~= nil and permissionTimer > 0 then
    return permissionCache, permissionReason
  end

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

local function resetFrameState(p)
  if not p then return end
  p.forceDynamicsActive = false
  p.forceDynamicsLongAccel = 0
  p.forceDynamicsSideAccel = 0
  p.forceDynamicsYawAccel = 0
end

local function eligible(car, p, dt)
  if not car or not p or dt <= 0 or car.isActive == false then
    return false, "inactive"
  end
  if p.projectionLost and p.forcePathFallback ~= true then
    return false, "route_projection_lost"
  end
  if p.forcePathValid ~= true then return false, "no_current_path_frame" end
  if not p.routeLocked or not finite(p.targetSpeed) then
    return false, "no_valid_speed_plan"
  end
  if not finite(p.forcePathTangentX) or
      not finite(p.forcePathTangentZ) then
    return false, "path_tangent_unavailable"
  end
  if number(car.gear, 1) < 0 then return false, "reverse_gear" end
  return true
end

-- Armageddon's proven CSP convention: local body-space application point,
-- world-space force vector. The force vector is multiplied by dt.
local function addWorldForce(carIndex, localPoint, impulse)
  local ok, err = pcall(physics.addForce,
    carIndex, localPoint, true, impulse, false, -1)
  if not ok then return false, tostring(err) end
  return true
end

local function measuredAccelerationInRouteFrame(car, tangentX, tangentZ,
    normalX, normalZ)
  local acceleration = car.acceleration
  local look, side = car.look, car.side
  if not acceleration or not look or not side then return 0, 0, false end

  -- StateCar.acceleration is expressed in G in the car's local axes.
  -- Transform it into world space, then project onto the route frame.
  local ax = number(acceleration.x) * G
  local az = number(acceleration.z) * G
  local worldX = number(side.x) * ax + number(look.x) * az
  local worldZ = number(side.z) * ax + number(look.z) * az
  return worldX * tangentX + worldZ * tangentZ,
    worldX * normalX + worldZ * normalZ, true
end

function ForceDynamics.update(carIndex, car, p, dt, log)
  dt = clamp(number(dt), 0, 0.05)
  if dt <= 0 then return false end

  local allowed, permissionWhy = physicsPermission(dt)
  if not allowed then
    resetFrameState(p)
    if p and not p.forceDynamicsDisabledLogged then
      p.forceDynamicsDisabledLogged = true
      logLine(log, "RACE_FORCE_DISABLED id=%d reason=%s",
        carIndex, tostring(permissionWhy))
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
    return false
  end
  p.forceDynamicsSkipReason = nil

  if not p.forceDynamicsAwake then
    if type(physics.awakeCar) == "function" then
      pcall(physics.awakeCar, carIndex)
    end
    p.forceDynamicsAwake = true
  end

  local tangentX, tangentZ = normalize2(
    p.forcePathTangentX, p.forcePathTangentZ)
  local normalX, normalZ = -tangentZ, tangentX
  local velocity = car.velocity
  if not velocity then
    resetFrameState(p)
    return false
  end

  local vx, vz = number(velocity.x), number(velocity.z)
  local routeSpeed = vx * tangentX + vz * tangentZ
  local lateralSpeed = vx * normalX + vz * normalZ
  local targetSpeed = clamp(number(p.targetSpeed), 0.0, 100.0)
  local mass = clamp(number(car.mass, 1300.0), 300.0, 3500.0)
  local curvature = number(p.forcePathCurvature)
  local lateralError = number(p.forcePathLateralError)
  local headingError = number(p.forcePathHeadingError)

  -- If the car is displaced or sliding, reserve part of the virtual lateral
  -- force budget for recovery. The planner therefore brakes before the car
  -- runs out of authority to both corner and return to the racing line.
  local correctionDemand = clamp(
    math.abs(TRACK_POSITION_GAIN * lateralError +
      TRACK_VELOCITY_GAIN * lateralSpeed),
    0.0, MAX_NET_LATERAL * 0.75)
  local availableCurveAccel = math.max(2.0,
    MAX_NET_LATERAL - correctionDemand)
  if math.abs(curvature) > 0.0001 then
    targetSpeed = math.min(targetSpeed,
      math.sqrt(availableCurveAccel / math.abs(curvature)))
  end
  local headingScale = clamp(1.0 - math.abs(headingError) * 0.80,
    0.25, 1.0)
  targetSpeed = math.min(targetSpeed, targetSpeed * headingScale)

  -- A large line deviation, sideways velocity or heading error is itself a
  -- braking trigger, including on straights where curvature gives no warning.
  local lineErrorAbs = math.abs(lateralError)
  local lateralSpeedAbs = math.abs(lateralSpeed)
  local headingErrorAbs = math.abs(headingError)
  if lineErrorAbs > 0.8 or lateralSpeedAbs > 3.0 or headingErrorAbs > 0.35 then
    local recoverySpeed = clamp(50.0 -
      math.max(0, lineErrorAbs - 0.8) * 8.0 -
      math.max(0, lateralSpeedAbs - 3.0) * 3.0 -
      math.max(0, headingErrorAbs - 0.35) * 20.0, 12.0, 50.0)
    targetSpeed = math.min(targetSpeed, recoverySpeed)
  end
  p.targetSpeed = targetSpeed

  local measuredLong, measuredSide, hasAcceleration =
    measuredAccelerationInRouteFrame(car, tangentX, tangentZ,
      normalX, normalZ)

  -- The complete-lap speed profile has already propagated each corner's
  -- braking point upstream. This controller tracks that envelope with very
  -- high, deterministic acceleration and deceleration, independent of tyres.
  local speedError = targetSpeed - routeSpeed
  local desiredLong = clamp(speedError * SPEED_GAIN,
    -MAX_NET_DECEL, MAX_NET_ACCEL)
  local externalLong
  if hasAcceleration then
    externalLong = clamp(desiredLong - measuredLong,
      -MAX_EXTERNAL_LONG, MAX_EXTERNAL_LONG)
  else
    externalLong = clamp(desiredLong, -MAX_EXTERNAL_LONG, MAX_EXTERNAL_LONG)
  end

  -- Critical cornering feed-forward: v²·k supplies the centripetal
  -- acceleration required to follow the racing line. The PD term then
  -- removes lateral position error and lateral velocity. Without this
  -- feed-forward a force controller can push outward on every bend.
  local correctionSide = clamp(
    -TRACK_POSITION_GAIN * lateralError -
      TRACK_VELOCITY_GAIN * lateralSpeed,
    -MAX_NET_LATERAL * 0.75, MAX_NET_LATERAL * 0.75)
  local desiredSide = routeSpeed * routeSpeed * curvature + correctionSide
  desiredSide = clamp(desiredSide, -MAX_NET_LATERAL, MAX_NET_LATERAL)

  local externalSide
  if hasAcceleration then
    externalSide = clamp(desiredSide - measuredSide,
      -MAX_EXTERNAL_LATERAL, MAX_EXTERNAL_LATERAL)
  else
    externalSide = desiredSide
  end

  -- A separate, damped yaw controller prevents the body from rotating into a
  -- spin. Its force couple is symmetric around the chassis centre: front and
  -- rear forces are opposite and their net lateral impulse is zero.
  local yawActual = finite(p.yawRateFiltered) and p.yawRateFiltered or
    (p.vehicleDynamicsValid and -number(p.measuredYawRate) or number(p.yawRate))
  local yawTarget = math.max(0.0, routeSpeed) * curvature +
    clamp(headingError * HEADING_RATE_GAIN, -4.0, 4.0)
  local yawAccel = clamp((yawTarget - yawActual) * YAW_RATE_GAIN,
    -MAX_YAW_ACCEL, MAX_YAW_ACCEL)

  local longImpulse = mass * externalLong * dt
  local sideImpulse = mass * externalSide * dt
  local centreImpulse = vec3(
    tangentX * longImpulse + normalX * sideImpulse,
    0,
    tangentZ * longImpulse + normalZ * sideImpulse)

  local ok, err = addWorldForce(carIndex, vec3(0, 0, 0), centreImpulse)
  if not ok then
    resetFrameState(p)
    if not p.forceDynamicsErrorLogged then
      p.forceDynamicsErrorLogged = true
      logLine(log, "RACE_FORCE_ERROR id=%d stage=centre_force err=%s",
        carIndex, tostring(err))
    end
    return false
  end

  local wheelbase = clamp(number(p.measuredWheelbase,
    number(car.aabbSize and car.aabbSize.z, 4.5) * 0.62), 1.8, 3.5)
  local yawForce = mass * wheelbase * yawAccel / 12.0
  local yawImpulse = yawForce * dt
  if math.abs(yawImpulse) > 0.01 then
    local frontImpulse = vec3(normalX * yawImpulse, 0, normalZ * yawImpulse)
    local rearImpulse = vec3(-normalX * yawImpulse, 0, -normalZ * yawImpulse)
    local frontOK, frontErr = addWorldForce(carIndex,
      vec3(0, 0, wheelbase * 0.5), frontImpulse)
    local rearOK, rearErr = addWorldForce(carIndex,
      vec3(0, 0, -wheelbase * 0.5), rearImpulse)
    if not frontOK or not rearOK then
      if not p.forceDynamicsYawErrorLogged then
        p.forceDynamicsYawErrorLogged = true
        logLine(log, "RACE_FORCE_ERROR id=%d stage=yaw_couple err=%s",
          carIndex, tostring(frontErr or rearErr))
      end
    end
  end

  -- CSP, not the pedals, supplies the virtual F1 acceleration/braking.
  p.gasDemand, p.gas, p.brake = 1.0, 1.0, 0.0
  p.forceDynamicsActive = true
  p.forceDynamicsSeen = true
  p.forceDynamicsLongAccel = externalLong
  p.forceDynamicsSideAccel = externalSide
  p.forceDynamicsYawAccel = yawAccel
  p.forceDynamicsRouteSpeed = routeSpeed
  p.forceDynamicsLateralSpeed = lateralSpeed
  p.forceDynamicsTargetSpeed = targetSpeed
  p.forceDynamicsPathError = lateralError
  p.forceDynamicsRequestedAccel = desiredLong
  p.forceDynamicsRequestedSide = desiredSide

  p.forceDynamicsLogTimer = number(p.forceDynamicsLogTimer) + dt
  if p.forceDynamicsLogTimer >= LOG_INTERVAL then
    p.forceDynamicsLogTimer = p.forceDynamicsLogTimer - LOG_INTERVAL
    if p.forceDynamicsLogTimer > LOG_INTERVAL then
      p.forceDynamicsLogTimer = 0
    end
    logLine(log,
      "RACE_FORCE_F1 car=%d route_v=%.2f target=%.2f net_long=%.2f csp_long=%.2f curvature=%.5f lateral_v=%.2f path_error=%.2f net_side=%.2f csp_side=%.2f yaw_target=%.2f yaw_actual=%.2f yaw_accel=%.2f gas=1 brake=0",
      carIndex, routeSpeed, targetSpeed, desiredLong, externalLong,
      curvature, lateralSpeed, lateralError, desiredSide, externalSide,
      yawTarget, yawActual, yawAccel)
  end

  return true
end

return ForceDynamics
