-- RoutePilot 1.52: CSP spring-damper tow rail.
-- The physical controller is a direct adaptation of CSP's CspDebug mouse-drag
-- implementation: a body-local attachment point is transformed to world space,
-- point velocity is sampled there, and a critically damped spring force is
-- applied at that same world point. The target moves along RoutePilot's racing
-- line at the planned speed. No position or velocity is overwritten.
--
-- AC engine, gearbox, tyres and steering stay active. The spring only supplies
-- physical force; steering still determines vehicle yaw and wheel angle.

local MAX_CARS = 64
local SPRING_STIFFNESS = 20000.0
local MAX_LONG_ACCEL = 18.0
local MAX_SIDE_ACCEL = 32.0
local MAX_LINK_DISTANCE = 10.0
local MIN_FORCE = 1.0

local startKey = worker.input
local localOrigin = vec3(0, 0, 0)
local posW = vec3()
local deltaW = vec3()
local forceW = vec3()

local connectOK, shared = pcall(ac.connect, {
  key = ac.StructItem.key('RoutePilot.RacePointTow.v5'),
  instanceKey = ac.StructItem.int32(),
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
    desiredLongAccel = ac.StructItem.float(),
    desiredSideAccel = ac.StructItem.float(),
    forceMagnitude = ac.StructItem.float(),
    workerApplied = ac.StructItem.boolean()
  }), MAX_CARS)
})

if not connectOK then shared = nil end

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

local function applyDragRail(carIndex, target)
  -- CspDebug uses this exact matrix -> world point -> point velocity ->
  -- addForce-at-world-point sequence. getBodyTransform returns mat4x4, not
  -- a table with position/look members.
  local bodyOK, body = pcall(physics.getBodyTransform, carIndex, -1, false)
  if not bodyOK or not body then
    target.workerApplied = false
    return false, 2
  end

  local pointOK = pcall(function()
    body:transformPointTo(posW, localOrigin)
  end)
  if not pointOK then
    target.workerApplied = false
    return false, 2
  end

  local velocityOK, velocity = pcall(
    physics.getPointVelocity, carIndex, posW, false)
  if not velocityOK or not velocity then
    target.workerApplied = false
    return false, 3
  end

  local tx, tz = normalize2(safe(target.tangentX), safe(target.tangentZ))
  local nx, nz = -tz, tx
  local vx, vz = safe(velocity.x), safe(velocity.z)
  local targetSpeed = clamp(safe(target.targetSpeed), 0.0, 100.0)
  local mass = clamp(safe(target.mass, 1300.0), 300.0, 4000.0)

  -- The line anchor is the current projection of the car onto the racing line,
  -- not the steering preview point tens of metres ahead.
  deltaW.x = safe(target.anchorX) - safe(posW.x)
  deltaW.y = 0.0
  deltaW.z = safe(target.anchorZ) - safe(posW.z)

  local distance = math.sqrt(deltaW.x * deltaW.x + deltaW.z * deltaW.z)
  if distance > MAX_LINK_DISTANCE then
    local scale = MAX_LINK_DISTANCE / distance
    deltaW.x = deltaW.x * scale
    deltaW.z = deltaW.z * scale
  end

  local vLong = vx * tx + vz * tz
  local vSide = vx * nx + vz * nz
  local errorLong = deltaW.x * tx + deltaW.z * tz
  local errorSide = deltaW.x * nx + deltaW.z * nz

  -- Critical damping: F = k * positionError + 2 * sqrt(m*k) * velocityError.
  -- Unlike CspDebug's stationary mouse target, the route target has a desired
  -- velocity, so the damping term is relative to targetSpeed along the line.
  local damping = 2.0 * math.sqrt(mass * SPRING_STIFFNESS)
  local forceLong = errorLong * SPRING_STIFFNESS +
    (targetSpeed - vLong) * damping
  local forceSide = errorSide * SPRING_STIFFNESS -
    vSide * damping

  -- Keep the physical rail authoritative but bounded. The engine and tyres
  -- still generate their own forces; this controller cannot inject vertical
  -- force or rotate the car by applying force away from its centre of mass.
  forceLong = clamp(forceLong, -mass * MAX_LONG_ACCEL, mass * MAX_LONG_ACCEL)
  forceSide = clamp(forceSide, -mass * MAX_SIDE_ACCEL, mass * MAX_SIDE_ACCEL)

  forceW.x = tx * forceLong + nx * forceSide
  forceW.y = 0.0
  forceW.z = tz * forceLong + nz * forceSide

  target.lateralError = -errorSide
  target.externalLongAccel = forceLong / mass
  target.externalSideAccel = forceSide / mass
  target.desiredLongAccel = targetSpeed - vLong
  target.desiredSideAccel = -vSide
  target.forceMagnitude = math.sqrt(
    forceW.x * forceW.x + forceW.z * forceW.z)

  if target.forceMagnitude < MIN_FORCE then
    target.workerApplied = false
    return true, 0
  end

  if physics.awakeCar then
    pcall(physics.awakeCar, carIndex)
  end

  -- Exact CSP CspDebug calling convention: world position, world-space force,
  -- body index -1. No dt multiplier and no position/velocity mutation.
  local forceOK, forceResult = pcall(physics.addForce,
    carIndex, posW, false, forceW, false, -1)
  if not forceOK or forceResult == false then
    target.workerApplied = false
    return false, 4
  end

  target.workerApplied = true
  return true, 1
end

function script.update(dt)
  if not shared or safe(shared.instanceKey) ~= safe(startKey, -1) then
    return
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

  shared.workerReady = true
  shared.workerAllowed = allowed
  shared.workerErrorCode = not apiAvailable and 5 or (allowed and 0 or 1)
  shared.workerForceCalls = 0
  shared.workerCarsProcessed = 0

  if allowed then
    local count = clamp(math.floor(safe(shared.count)), 0, MAX_CARS)
    local calls, processed, workerError = 0, 0, 0

    for carIndex = 0, count - 1 do
      local target = shared.cars[carIndex]
      if target and target.active then
        local ok, result = applyDragRail(carIndex, target)
        if ok then
          processed = processed + 1
          calls = calls + safe(result)
        else
          workerError = result or 2
        end
      elseif target then
        target.workerApplied = false
        target.forceMagnitude = 0
      end
    end

    shared.workerForceCalls = calls
    shared.workerCarsProcessed = processed
    if workerError ~= 0 then shared.workerErrorCode = workerError end
  else
    local count = clamp(math.floor(safe(shared.count)), 0, MAX_CARS)
    for carIndex = 0, count - 1 do
      local target = shared.cars[carIndex]
      if target then target.workerApplied = false end
    end
  end

  shared.heartbeat = safe(shared.heartbeat) + 1
  if ac.memoryBarrier then pcall(ac.memoryBarrier) end
end
