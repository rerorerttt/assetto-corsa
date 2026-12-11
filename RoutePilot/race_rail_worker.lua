-- RoutePilot 1.50: smooth CSP physics rail.
-- The worker owns the residual rigid-body acceleration required to stay
-- on the selected racing line. AC engine, gearbox, tyres and steering remain
-- active; throttle/brake/steer are supplied by Driver through override controls.
-- No per-frame position/velocity writes, teleporting or rigid-body yaw impulses.

local MAX_CARS = 64
local MAX_EXTERNAL_LONG_ACCEL = 8.0
local MAX_EXTERNAL_SIDE_ACCEL = 35.0
local LONG_SPEED_GAIN = 0.75
local SIDE_POSITION_GAIN = 2.0
local SIDE_VELOCITY_GAIN = 2.4
local ACCEL_FILTER_TAU = 0.045
local LONG_JERK_LIMIT = 28.0
local SIDE_JERK_LIMIT = 90.0
local MIN_FORCE = 0.015

local shared
local previous = {}
local previousCount = 0

local function finite(value)
  return type(value) == "number" and value == value and
    value ~= math.huge and value ~= -math.huge
end

local function safe(value, fallback)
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

local function approach(current, target, amount)
  if target > current then return math.min(target, current + amount) end
  return math.max(target, current - amount)
end

local function connectShared()
  if not ac or type(ac.connect) ~= "function" or
      type(ac.StructItem) ~= "table" then
    return nil
  end
  local layout = {
    ac.StructItem.key("RoutePilot.RacePointTow.v4"),
    count = ac.StructItem.uint32(),
    workerReady = ac.StructItem.boolean(),
    workerAllowed = ac.StructItem.boolean(),
    workerErrorCode = ac.StructItem.uint32(),
    workerForceCalls = ac.StructItem.uint32(),
    workerCarsProcessed = ac.StructItem.uint32(),
    heartbeat = ac.StructItem.uint32(),
    cars = ac.StructItem.array(ac.StructItem.struct({
      active = ac.StructItem.boolean(),
      anchorX = ac.StructItem.double(),
      anchorZ = ac.StructItem.double(),
      tangentX = ac.StructItem.float(),
      tangentZ = ac.StructItem.float(),
      curvature = ac.StructItem.float(),
      targetSpeed = ac.StructItem.float(),
      mass = ac.StructItem.float(),
      resetCounter = ac.StructItem.uint32(),
      lateralError = ac.StructItem.float(),
      externalLongAccel = ac.StructItem.float(),
      externalSideAccel = ac.StructItem.float(),
      measuredLongAccel = ac.StructItem.float(),
      measuredSideAccel = ac.StructItem.float(),
      desiredLongAccel = ac.StructItem.float(),
      desiredSideAccel = ac.StructItem.float(),
      workerApplied = ac.StructItem.boolean()
    }), MAX_CARS)
  }
  local ok, result
  if ac.SharedNamespace and ac.SharedNamespace.Global ~= nil then
    ok, result = pcall(ac.connect, layout, true, ac.SharedNamespace.Global)
  else
    ok, result = pcall(ac.connect, layout, true)
  end
  if not ok then return nil end
  return result
end

local function applyRailAssist(carIndex, body, velocity, target, dt, old)
  local tx, tz = normalize2(safe(target.tangentX), safe(target.tangentZ))
  local lookX, lookZ = normalize2(
    safe(body.look and body.look.x), safe(body.look and body.look.z, 1.0))
  local headingDot = lookX * tx + lookZ * tz
  local curvature = safe(target.curvature)

  -- The recorded racing-line tangent can be reversed relative to the actual
  -- chassis heading. Resolve it from the live body transform, never by
  -- overwriting the car's orientation or world velocity.
  if headingDot < 0 then
    tx, tz = -tx, -tz
    curvature = -curvature
  end

  local nx, nz = -tz, tx
  local vx, vz = safe(velocity.x), safe(velocity.z)
  local px, pz = safe(body.position.x), safe(body.position.z)
  local vLong = vx * tx + vz * tz
  local vLat = vx * nx + vz * nz
  local lateralError =
    (px - safe(target.anchorX)) * nx +
    (pz - safe(target.anchorZ)) * nz
  local targetSpeed = clamp(safe(target.targetSpeed), 0.0, 100.0)
  local mass = clamp(safe(target.mass, 1300.0), 300.0, 4000.0)

  local measuredLong, measuredSide = 0.0, 0.0
  local externalLong, externalSide = 0.0, 0.0
  local nextState
  if old and old.valid and dt > 0.0001 then
    local rawAX = (vx - old.vx) / dt
    local rawAZ = (vz - old.vz) / dt
    local rawLong = rawAX * tx + rawAZ * tz
    local rawSide = rawAX * nx + rawAZ * nz
    local alpha = clamp(dt / (ACCEL_FILTER_TAU + dt), 0.0, 1.0)
    measuredLong = old.filteredLong +
      (rawLong - old.filteredLong) * alpha
    measuredSide = old.filteredSide +
      (rawSide - old.filteredSide) * alpha

    -- Engine and brakes own longitudinal motion; CSP adds only the remaining
    -- acceleration needed to meet the same speed target.
    local desiredLong = clamp(
      (targetSpeed - vLong) * LONG_SPEED_GAIN, -8.0, 8.0)

    -- Steering tyres produce the cornering acceleration. CSP computes the
    -- difference between that real acceleration and the path requirement,
    -- then supplies only the small missing part plus damped line-error repair.
    local desiredSide = clamp(
      vLong * math.abs(vLong) * curvature -
      SIDE_POSITION_GAIN * lateralError -
      SIDE_VELOCITY_GAIN * vLat,
      -70.0, 70.0)

    local rawExternalLong = clamp(
      desiredLong - measuredLong,
      -MAX_EXTERNAL_LONG_ACCEL, MAX_EXTERNAL_LONG_ACCEL)
    local rawExternalSide = clamp(
      desiredSide - measuredSide,
      -MAX_EXTERNAL_SIDE_ACCEL, MAX_EXTERNAL_SIDE_ACCEL)

    externalLong = approach(old.externalLong, rawExternalLong,
      LONG_JERK_LIMIT * dt)
    externalSide = approach(old.externalSide, rawExternalSide,
      SIDE_JERK_LIMIT * dt)

    nextState = {
      valid = true,
      vx = vx, vz = vz,
      filteredLong = measuredLong,
      filteredSide = measuredSide,
      externalLong = externalLong,
      externalSide = externalSide,
      resetCounter = safe(target.resetCounter)
    }
  else
    -- Do not apply a startup impulse before a valid physics-rate acceleration
    -- sample exists.
    nextState = {
      valid = true,
      vx = vx, vz = vz,
      filteredLong = 0.0,
      filteredSide = 0.0,
      externalLong = 0.0,
      externalSide = 0.0,
      resetCounter = safe(target.resetCounter)
    }
  end

  target.lateralError = lateralError
  target.externalLongAccel = externalLong
  target.externalSideAccel = externalSide
  target.measuredLongAccel = measuredLong
  target.measuredSideAccel = measuredSide
  target.desiredLongAccel = (targetSpeed - vLong) * LONG_SPEED_GAIN
  target.desiredSideAccel = vLong * math.abs(vLong) * curvature -
    SIDE_POSITION_GAIN * lateralError - SIDE_VELOCITY_GAIN * vLat

  local ax = tx * externalLong + nx * externalSide
  local az = tz * externalLong + nz * externalSide
  -- physics.addForce expects force in newtons; CSP integrates it over its own physics dt.
  -- Multiplying by dt here would attenuate a 333 Hz worker force by roughly 333x.
  local force = vec3(ax * mass, 0, az * mass)
  local forceActive =
    math.abs(externalLong) >= MIN_FORCE or
    math.abs(externalSide) >= MIN_FORCE

  if forceActive then
    local callOK, callResult = pcall(physics.addForce, carIndex,
      vec3(0, 0, 0), true, force, false, -1)
    if not callOK or callResult == false then
      target.workerApplied = false
      return nil, 1, 4
    end
  end

  target.workerApplied = forceActive
  return nextState, forceActive and 1 or 0, 0
end

function script.update(dt)
  dt = safe(dt, 1.0 / 333.0)
  if dt <= 0.0001 or dt > 0.05 then
    previous = {}
    dt = 1.0 / 333.0
  end

  if not shared then
    shared = connectShared()
    if not shared then return end
    shared.workerReady = true
  end

  if ac.memoryBarrier then pcall(ac.memoryBarrier) end
  local apiAvailable = type(physics) == "table" and
      type(physics.addForce) == "function" and
      type(physics.getBodyTransform) == "function" and
      type(physics.getPointVelocity) == "function" and
      type(physics.allowed) == "function"
  local allowed = false
  if apiAvailable then
    local allowedOK, allowedResult = pcall(physics.allowed)
    allowed = allowedOK and allowedResult == true
  end

  shared.workerAllowed = allowed
  shared.workerErrorCode = not apiAvailable and 5 or (allowed and 0 or 1)
  shared.workerForceCalls = 0
  shared.workerCarsProcessed = 0

  if not allowed then
    previous = {}
    local deniedCount = clamp(math.floor(safe(shared.count)), 0, MAX_CARS)
    for carIndex = 0, deniedCount - 1 do
      local target = shared.cars[carIndex]
      if target then target.workerApplied = false end
    end
    shared.heartbeat = safe(shared.heartbeat) + 1
    if ac.memoryBarrier then pcall(ac.memoryBarrier) end
    return
  end

  local forceCallsTotal = 0
  local carsProcessed = 0
  local workerErrorCode = 0
  local count = clamp(math.floor(safe(shared.count)), 0, MAX_CARS)
  if count < previousCount then previous = {} end
  previousCount = count

  for carIndex = 0, count - 1 do
    local target = shared.cars[carIndex]
    if target and target.active then
      local bodyOK, body = pcall(physics.getBodyTransform, carIndex, -1, false)
      if bodyOK and body and body.position and body.look then
        local velocityOK, velocity = pcall(physics.getPointVelocity,
          carIndex, vec3(0, 0, 0), true)
        if velocityOK and velocity then
          local old = previous[carIndex]
          if old and old.resetCounter ~= safe(target.resetCounter) then
            old = nil
          end
          local nextState, calls, applyError =
            applyRailAssist(carIndex, body, velocity, target, dt, old)
          forceCallsTotal = forceCallsTotal + safe(calls)
          if nextState then
            previous[carIndex] = nextState
            carsProcessed = carsProcessed + 1
          else
            previous[carIndex] = nil
            workerErrorCode = applyError or 4
          end
        else
          target.workerApplied = false
          previous[carIndex] = nil
          workerErrorCode = 3
        end
      else
        target.workerApplied = false
        previous[carIndex] = nil
        workerErrorCode = 2
      end
    else
      if target then target.workerApplied = false end
      previous[carIndex] = nil
    end
  end

  shared.workerErrorCode = workerErrorCode
  shared.workerForceCalls = forceCallsTotal
  shared.workerCarsProcessed = carsProcessed
  shared.heartbeat = safe(shared.heartbeat) + 1
  if ac.memoryBarrier then pcall(ac.memoryBarrier) end
end
