-- RoutePilot 1.40: Race Mode CSP track-frame force dynamics.
-- All virtual acceleration is resolved against the active racing trajectory,
-- never against the car's bonnet/side axes. This module is Race-only.
-- physics.addForce follows Armageddon's proven convention: local application
-- point, world-space impulse (mass * acceleration * dt).
local ForceDynamics = {}

local MAX_NET_ACCEL = 30.0
local MAX_NET_DECEL = 38.0
local MAX_EXTERNAL_ACCEL = 46.0
local MAX_TRACK_CORRECTION_ACCEL = 28.0
local SPEED_ERROR_GAIN = 3.0
local TRACK_POSITION_GAIN = 3.2
local TRACK_VELOCITY_GAIN = 2.8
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
  if type(log) == "function" then
    pcall(log, format, ...)
  end
end

local function physicsPermission(dt)
  permissionTimer = permissionTimer - math.max(0, number(dt))
  if permissionCache ~= nil and permissionTimer > 0 then
    return permissionCache, permissionReason
  end

  -- Mirror Armageddon's physics-write permission check.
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
  p.forceDynamicsRouteSpeed = 0
  p.forceDynamicsLateralSpeed = 0
end

local function eligible(car, p, dt)
  if not car or not p or dt <= 0 or car.isActive == false then
    return false, "inactive"
  end
  if p.projectionLost then return false, "route_projection_lost" end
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

-- Armageddon uses the same flags: local application point, world-space force.
-- The input vector is an impulse, so it is already multiplied by dt.
local function addWorldImpulse(carIndex, impulse)
  local ok, err = pcall(physics.addForce,
    carIndex, vec3(0, 0, 0), true, impulse, false, -1)
  if not ok then return false, tostring(err) end
  return true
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

  local tangentX, tangentZ =
    normalize2(p.forcePathTangentX, p.forcePathTangentZ)
  -- The driver uses this same left-normal convention for pathLateralError:
  -- n = (-tangentZ, tangentX). Positive error means the car is left of path.
  local normalX, normalZ = -tangentZ, tangentX

  local velocity = car.velocity
  if not velocity then
    resetFrameState(p)
    if p.forceDynamicsSkipReason ~= "world_velocity_unavailable" then
      p.forceDynamicsSkipReason = "world_velocity_unavailable"
      logLine(log, "RACE_FORCE_WAIT id=%d reason=world_velocity_unavailable",
        carIndex)
    end
    return false
  end

  local vx, vz = number(velocity.x), number(velocity.z)
  local routeSpeed = vx * tangentX + vz * tangentZ
  local lateralSpeed = vx * normalX + vz * normalZ
  local targetSpeed = clamp(number(p.targetSpeed), 0.0, 120.0)

  -- The engine's useful acceleration is estimated from the clean per-model
  -- CarSpecs envelope. Project it into the track frame; this also cancels the
  -- outward component when the car is temporarily pointed away from the line.
  local engineAccel = clamp(number(p.accelEstimate, 4.0), 0.0, 14.0)
  local lookX, lookZ = normalize2(
    number(car.look and car.look.x), number(car.look and car.look.z))
  local engineLongAccel = engineAccel * (lookX * tangentX + lookZ * tangentZ)
  local engineSideAccel = engineAccel * (lookX * normalX + lookZ * normalZ)

  -- Speed control is measured along the route, not along the vehicle body.
  -- Positive error creates track-forward acceleration; negative error creates
  -- strong track-aligned braking while the throttle remains fully open.
  local requestedNetAccel = clamp(
    (targetSpeed - routeSpeed) * SPEED_ERROR_GAIN,
    -MAX_NET_DECEL, MAX_NET_ACCEL)
  local externalLongAccel = clamp(
    requestedNetAccel - engineLongAccel,
    -MAX_EXTERNAL_ACCEL, MAX_EXTERNAL_ACCEL)

  -- Closed-loop track keeping: pull toward the current racing-line sample and
  -- damp lateral motion. This is a route-normal force, not an arbitrary
  -- steering/yaw impulse. It also cancels the engine's lateral component.
  local lateralError = number(p.forcePathLateralError)
  local trackCorrection = -TRACK_POSITION_GAIN * lateralError -
    TRACK_VELOCITY_GAIN * lateralSpeed
  local externalSideAccel = clamp(
    trackCorrection - engineSideAccel,
    -MAX_TRACK_CORRECTION_ACCEL, MAX_TRACK_CORRECTION_ACCEL)

  local mass = clamp(number(car.mass, 1300.0), 300.0, 3500.0)
  local impulseX = mass * (tangentX * externalLongAccel +
    normalX * externalSideAccel) * dt
  local impulseZ = mass * (tangentZ * externalLongAccel +
    normalZ * externalSideAccel) * dt
  local impulse = vec3(impulseX, 0, impulseZ)

  if math.abs(impulseX) > 0.01 or math.abs(impulseZ) > 0.01 then
    local ok, err = addWorldImpulse(carIndex, impulse)
    if not ok then
      resetFrameState(p)
      if not p.forceDynamicsErrorLogged then
        p.forceDynamicsErrorLogged = true
        logLine(log, "RACE_FORCE_ERROR id=%d stage=track_frame err=%s",
          carIndex, tostring(err))
      end
      return false
    end
  end

  -- Do not add a separate yaw couple or body-side impulse here. The steering
  -- controller already tracks path heading; this force loop only controls the
  -- route-frame velocity and lateral path error.
  p.gasDemand, p.gas, p.brake = 1.0, 1.0, 0.0
  p.forceDynamicsActive = true
  p.forceDynamicsSeen = true
  p.forceDynamicsLongAccel = externalLongAccel
  p.forceDynamicsSideAccel = externalSideAccel
  p.forceDynamicsRouteSpeed = routeSpeed
  p.forceDynamicsLateralSpeed = lateralSpeed
  p.forceDynamicsTargetSpeed = targetSpeed
  p.forceDynamicsPathError = lateralError
  p.forceDynamicsRequestedAccel = requestedNetAccel

  p.forceDynamicsLogTimer = number(p.forceDynamicsLogTimer) + dt
  if p.forceDynamicsLogTimer >= LOG_INTERVAL then
    p.forceDynamicsLogTimer = p.forceDynamicsLogTimer - LOG_INTERVAL
    if p.forceDynamicsLogTimer > LOG_INTERVAL then
      p.forceDynamicsLogTimer = 0
    end
    logLine(log,
      "RACE_FORCE car=%d route_v=%.2f target=%.2f engine_a=%.2f net_a=%.2f csp_long=%.2f path_error=%.2f lateral_v=%.2f csp_side=%.2f gas=1 brake=0",
      carIndex, routeSpeed, targetSpeed, engineAccel, requestedNetAccel,
      externalLongAccel, lateralError, lateralSpeed, externalSideAccel)
  end

  return true
end

return ForceDynamics
