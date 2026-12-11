-- RoutePilot 1.43: CSP Point Tow.
-- A 333 Hz physics-thread servo pulls the real rigid body toward the active
-- RoutePilot racing-line point and its planned velocity. Steering, throttle
-- and braking are supplied separately through ac.overrideCarControls(), so
-- the original engine, gearbox, tyres and wheel dynamics remain alive.
-- No setCarPosition()/setCarVelocity() teleporting and no fake RPM/wheel spin.

local MAX_CARS = 64
local MAX_NET_LONG_ACCEL = 90.0
local MAX_NET_SIDE_ACCEL = 110.0
local MAX_EXTERNAL_LONG_ACCEL = 200.0
local MAX_EXTERNAL_SIDE_ACCEL = 240.0
local LONG_SPEED_GAIN = 8.0
local LONG_POSITION_GAIN = 5.0
local SIDE_POSITION_GAIN = 60.0
local SIDE_VELOCITY_GAIN = 28.0
local YAW_RATE_GAIN = 16.0
local HEADING_GAIN = 8.0
local MAX_YAW_ACCEL = 55.0
local ACCEL_FILTER_TAU = 0.010
local YAW_FILTER_TAU = 0.012

local shared = nil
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

local function signedAngle(ax, az, bx, bz)
  local dot = clamp(ax * bx + az * bz, -1.0, 1.0)
  return math.atan2(ax * bz - az * bx, dot)
end

local function connectShared()
  if not ac or type(ac.connect) ~= "function" or
      type(ac.StructItem) ~= "table" then
    return nil
  end
  local layout = {
    ac.StructItem.key("RoutePilot.RacePointTow.v3"),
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
      wheelbase = ac.StructItem.float(),
      resetCounter = ac.StructItem.uint32(),
      actualLongSpeed = ac.StructItem.float(),
      longitudinalError = ac.StructItem.float(),
      lateralError = ac.StructItem.float(),
      externalLongAccel = ac.StructItem.float(),
      externalSideAccel = ac.StructItem.float(),
      desiredLongAccel = ac.StructItem.float(),
      desiredSideAccel = ac.StructItem.float(),
      measuredLongAccel = ac.StructItem.float(),
      measuredSideAccel = ac.StructItem.float(),
      yawRate = ac.StructItem.float(),
      yawAccel = ac.StructItem.float(),
      workerApplied = ac.StructItem.boolean()
    }), MAX_CARS)
  }
  local ok, result
  if ac.SharedNamespace and ac.SharedNamespace.Global ~= nil then
    ok, result = pcall(ac.connect, layout, true, ac.SharedNamespace.Global)
  else
    ok, result = pcall(ac.connect, layout, true)
  end
  if ok then return result end
  return nil
end

local function applyTow(carIndex, body, velocity, target, dt, old)
  local tx, tz = normalize2(safe(target.tangentX), safe(target.tangentZ))
  local nx, nz = -tz, tx
  local lookX, lookZ = normalize2(safe(body.look and body.look.x),
    safe(body.look and body.look.z, 1.0))
  local bodyNX, bodyNZ = -lookZ, lookX

  local vx, vz = safe(velocity.x), safe(velocity.z)
  local px, pz = safe(body.position.x), safe(body.position.z)
  local vLong = vx * tx + vz * tz
  local vLat = vx * nx + vz * nz
  local longError = (safe(target.anchorX) - px) * tx +
    (safe(target.anchorZ) - pz) * tz
  local lateralError = (px - safe(target.anchorX)) * nx +
    (pz - safe(target.anchorZ)) * nz
  local targetSpeed = clamp(safe(target.targetSpeed), 0.0, 100.0)
  local curvature = clamp(safe(target.curvature), -0.25, 0.25)

  local measuredLong, measuredSide, yawRate = 0.0, 0.0, 0.0
  local alphaAccel = clamp(dt / (ACCEL_FILTER_TAU + dt), 0.0, 1.0)
  local alphaYaw = clamp(dt / (YAW_FILTER_TAU + dt), 0.0, 1.0)
  if old and old.valid and dt > 0.0001 then
    local rawAX = (vx - old.vx) / dt
    local rawAZ = (vz - old.vz) / dt
    local rawLong = rawAX * tx + rawAZ * tz
    local rawSide = rawAX * nx + rawAZ * nz
    measuredLong = old.filteredLong +
      (rawLong - old.filteredLong) * alphaAccel
    measuredSide = old.filteredSide +
      (rawSide - old.filteredSide) * alphaAccel
    local rawYaw = signedAngle(old.lookX, old.lookZ, lookX, lookZ) / dt
    yawRate = old.filteredYaw +
      (rawYaw - old.filteredYaw) * alphaYaw
  end

  -- Full 2-axis velocity servo: the longitudinal component tows the car up
  -- to the speed planner's target; the lateral component holds the exact
  -- selected racing-line point while compensating curvature and side slip.
  local desiredLong = clamp(
    LONG_SPEED_GAIN * (targetSpeed - vLong) +
    LONG_POSITION_GAIN * longError,
    -MAX_NET_LONG_ACCEL, MAX_NET_LONG_ACCEL)
  local desiredSide = clamp(
    vLong * math.abs(vLong) * curvature -
    SIDE_POSITION_GAIN * lateralError -
    SIDE_VELOCITY_GAIN * vLat,
    -MAX_NET_SIDE_ACCEL, MAX_NET_SIDE_ACCEL)

  -- Subtract acceleration already produced by the engine, brakes, tyres and
  -- drag. CSP supplies only the missing force; the drivetrain remains live.
  local externalLong = clamp(desiredLong - measuredLong,
    -MAX_EXTERNAL_LONG_ACCEL, MAX_EXTERNAL_LONG_ACCEL)
  local externalSide = clamp(desiredSide - measuredSide,
    -MAX_EXTERNAL_SIDE_ACCEL, MAX_EXTERNAL_SIDE_ACCEL)

  -- Damped yaw-rate tracking. A front/rear force couple creates a pure
  -- stabilizing moment; it does not add another net lateral translation.
  local headingError = signedAngle(lookX, lookZ, tx, tz)
  local yawTarget = vLong * curvature +
    clamp(headingError * HEADING_GAIN, -8.0, 8.0)
  local yawAccel = clamp((yawTarget - yawRate) * YAW_RATE_GAIN,
    -MAX_YAW_ACCEL, MAX_YAW_ACCEL)

  local mass = clamp(safe(target.mass, 1300.0), 300.0, 4000.0)
  local wheelbase = clamp(safe(target.wheelbase, 2.7), 1.8, 3.8)
  local forceX = mass * (tx * externalLong + nx * externalSide)
  local forceZ = mass * (tz * externalLong + nz * externalSide)
  local centreImpulse = vec3(forceX * dt, 0, forceZ * dt)
  local yawForce = mass * wheelbase * yawAccel / 12.0
  local yawImpulseX = bodyNX * yawForce * dt
  local yawImpulseZ = bodyNZ * yawForce * dt

  -- CSP addForce() accepts force in newtons but applies a per-step impulse;
  -- the SDK explicitly requires scaling by dt. Translation is applied at the
  -- rigid-body origin; a separate front/rear couple controls heading.
  local ok = true
  local forceCalls = 0
  if math.max(math.abs(centreImpulse.x), math.abs(centreImpulse.z)) > 0.0001 then
    forceCalls = forceCalls + 1
    local callOK, callResult = pcall(physics.addForce, carIndex,
      vec3(0, 0, 0), true, centreImpulse, false, -1)
    ok = callOK and callResult ~= false
  end
  if ok and math.max(math.abs(yawImpulseX), math.abs(yawImpulseZ)) > 0.0001 then
    local frontCallOK, frontResult = pcall(physics.addForce, carIndex,
      vec3(0, 0, wheelbase * 0.5), true,
      vec3(yawImpulseX, 0, yawImpulseZ), false, -1)
    local rearCallOK, rearResult = pcall(physics.addForce, carIndex,
      vec3(0, 0, -wheelbase * 0.5), true,
      vec3(-yawImpulseX, 0, -yawImpulseZ), false, -1)
    local frontOK = frontCallOK and frontResult ~= false
    local rearOK = rearCallOK and rearResult ~= false
    forceCalls = forceCalls + 2
    ok = frontOK and rearOK
  end
  if not ok then
    target.workerApplied = false
    return nil, forceCalls, 4
  end

  target.actualLongSpeed = vLong
  target.longitudinalError = longError
  target.lateralError = lateralError
  target.externalLongAccel = externalLong
  target.externalSideAccel = externalSide
  target.desiredLongAccel = desiredLong
  target.desiredSideAccel = desiredSide
  target.measuredLongAccel = measuredLong
  target.measuredSideAccel = measuredSide
  target.yawRate = yawRate
  target.yawAccel = yawAccel
  target.workerApplied = forceCalls > 0

  return {
    valid = true,
    vx = vx,
    vz = vz,
    lookX = lookX,
    lookZ = lookZ,
    filteredLong = measuredLong,
    filteredSide = measuredSide,
    filteredYaw = yawRate,
    resetCounter = safe(target.resetCounter)
  }, forceCalls, 0
end

function script.update(dt)
  dt = safe(dt, 1.0 / 333.0)
  if dt <= 0.0001 then dt = 1.0 / 333.0 end
  if dt > 0.05 then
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
          if not old and type(physics.awakeCar) == "function" then
            pcall(physics.awakeCar, carIndex)
          end
          local nextState, calls, applyError = applyTow(carIndex, body, velocity,
            target, dt, old)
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
