-- RoutePilot 1.42: high-frequency Race-only path stabilizer.
-- Loaded through physics.startPhysicsWorker(); this file runs in CSP's
-- physics worker and receives the latest route target through ac.connect().
-- It deliberately does not reposition/teleport cars: it applies the same
-- CSP physics.addForce mechanism used by Armageddon, at physics update rate.

local MAX_CARS = 64
local MAX_NET_SIDE_ACCEL = 90.0
local MAX_EXTERNAL_SIDE_ACCEL = 180.0
local POSITION_GAIN = 24.0
local LATERAL_VELOCITY_GAIN = 15.0
local YAW_RATE_GAIN = 10.0
local HEADING_GAIN = 4.5
local MAX_YAW_ACCEL = 35.0
local ACCEL_FILTER_TAU = 0.018
local YAW_FILTER_TAU = 0.025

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

-- Same signed-angle convention as RoutePilot.route_geometry.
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
    ac.StructItem.key("RoutePilot.RaceRailLock.v1"),
    count = ac.StructItem.uint32(),
    workerReady = ac.StructItem.boolean(),
    heartbeat = ac.StructItem.uint32(),
    cars = ac.StructItem.array(ac.StructItem.struct({
      active = ac.StructItem.boolean(),
      anchorX = ac.StructItem.double(),
      anchorZ = ac.StructItem.double(),
      tangentX = ac.StructItem.float(),
      tangentZ = ac.StructItem.float(),
      curvature = ac.StructItem.float(),
      mass = ac.StructItem.float(),
      wheelbase = ac.StructItem.float()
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

local function applySideAndYaw(carIndex, body, velocity, target, dt, old)
  local tx, tz = normalize2(safe(target.tangentX), safe(target.tangentZ))
  local nx, nz = -tz, tx
  local lookX, lookZ = normalize2(safe(body.look and body.look.x),
    safe(body.look and body.look.z, 1.0))
  local bodyNX, bodyNZ = -lookZ, lookX

  local vx, vz = safe(velocity.x), safe(velocity.z)
  local vLong = vx * tx + vz * tz
  local vLat = vx * nx + vz * nz
  local pos = body.position
  local lateralError =
    (safe(pos.x) - safe(target.anchorX)) * nx +
    (safe(pos.z) - safe(target.anchorZ)) * nz
  local curvature = clamp(safe(target.curvature), -0.25, 0.25)

  local measuredSide = 0.0
  local yawRate = 0.0
  local alphaAccel = clamp(dt / (ACCEL_FILTER_TAU + dt), 0.0, 1.0)
  local alphaYaw = clamp(dt / (YAW_FILTER_TAU + dt), 0.0, 1.0)
  if old and old.valid and dt > 0.0001 then
    local rawAX = (vx - old.vx) / dt
    local rawAZ = (vz - old.vz) / dt
    local rawSide = rawAX * nx + rawAZ * nz
    measuredSide = old.filteredSide +
      (rawSide - old.filteredSide) * alphaAccel
    local rawYaw = signedAngle(old.lookX, old.lookZ, lookX, lookZ) / dt
    yawRate = old.filteredYaw +
      (rawYaw - old.filteredYaw) * alphaYaw
  end

  -- Curvature feed-forward supplies the centripetal acceleration. The PD
  -- terms capture lateral path error and cancel residual side velocity.
  local curvatureAccel = vLong * math.abs(vLong) * curvature
  local desiredSide = clamp(curvatureAccel -
    POSITION_GAIN * lateralError -
    LATERAL_VELOCITY_GAIN * vLat,
    -MAX_NET_SIDE_ACCEL, MAX_NET_SIDE_ACCEL)
  local externalSide = clamp(desiredSide - measuredSide,
    -MAX_EXTERNAL_SIDE_ACCEL, MAX_EXTERNAL_SIDE_ACCEL)

  -- Damped body-yaw tracking. The local front/rear force couple creates a
  -- stabilizing moment without adding a net lateral impulse of its own.
  local headingError = signedAngle(lookX, lookZ, tx, tz)
  local yawTarget = vLong * curvature +
    clamp(headingError * HEADING_GAIN, -8.0, 8.0)
  local yawAccel = clamp((yawTarget - yawRate) * YAW_RATE_GAIN,
    -MAX_YAW_ACCEL, MAX_YAW_ACCEL)

  local mass = clamp(safe(target.mass, 1300.0), 300.0, 4000.0)
  local wheelbase = clamp(safe(target.wheelbase, 2.7), 1.8, 3.8)
  local yawForce = mass * wheelbase * yawAccel / 12.0

  -- CSP force vectors are in N and must be scaled by dt. Splitting the
  -- lateral component equally between the axles keeps its resultant through
  -- the body centre; opposite yaw components add a pure stabilizing couple.
  local axleSideForce = mass * externalSide * 0.5
  local frontX = nx * axleSideForce + bodyNX * yawForce
  local frontZ = nz * axleSideForce + bodyNZ * yawForce
  local rearX = nx * axleSideForce - bodyNX * yawForce
  local rearZ = nz * axleSideForce - bodyNZ * yawForce
  local frontImpulse = vec3(frontX * dt, 0, frontZ * dt)
  local rearImpulse = vec3(rearX * dt, 0, rearZ * dt)

  local maxImpulse = math.max(math.abs(frontImpulse.x),
    math.abs(frontImpulse.z), math.abs(rearImpulse.x),
    math.abs(rearImpulse.z))
  if maxImpulse > 0.01 then
    local frontOK = pcall(physics.addForce, carIndex,
      vec3(0, 0, wheelbase * 0.5), true, frontImpulse, false, -1)
    local rearOK = pcall(physics.addForce, carIndex,
      vec3(0, 0, -wheelbase * 0.5), true, rearImpulse, false, -1)
    if not frontOK or not rearOK then return nil end
  end

  return {
    valid = true,
    vx = vx,
    vz = vz,
    lookX = lookX,
    lookZ = lookZ,
    filteredSide = measuredSide,
    filteredYaw = yawRate
  }
end

function script.update(dt)
  dt = safe(dt, 1.0 / 333.0)
  if dt <= 0.0001 then dt = 1.0 / 333.0 end
  if dt > 0.05 then
    -- A paused/stalled physics worker must not derive a huge acceleration
    -- from a stale velocity sample when it resumes.
    previous = {}
    dt = 1.0 / 333.0
  end

  if not shared then
    shared = connectShared()
    if not shared then return end
    shared.workerReady = true
  end

  if ac.memoryBarrier then pcall(ac.memoryBarrier) end
  local allowed = true
  if type(physics.allowed) == "function" then
    local ok, result = pcall(physics.allowed)
    allowed = ok and result == true
  end
  if not allowed then
    previous = {}
    return
  end

  local count = clamp(math.floor(safe(shared.count)), 0, MAX_CARS)
  if count < previousCount then
    -- A new/shorter Race session can reuse car indices; discard old velocity
    -- and yaw samples before the same index receives a new route target.
    previous = {}
  end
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
          local nextState = applySideAndYaw(carIndex, body, velocity,
            target, dt, old)
          if nextState then
            previous[carIndex] = nextState
          else
            previous[carIndex] = nil
          end
        else
          previous[carIndex] = nil
        end
      else
        previous[carIndex] = nil
      end
    else
      previous[carIndex] = nil
    end
  end
  shared.heartbeat = safe(shared.heartbeat) + 1
end
