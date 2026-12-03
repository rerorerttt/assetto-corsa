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
  MAX_LAT_ACCEL = 13.5,
  BRAKE_ACCEL = 4.8,
  PLAN_HORIZON = 125.0,
  PLAN_STEP = 2.0,
  SPEED_RISE_RATE = 2.8,
  SPEED_FALL_RATE = 8.0,
  BETA_MIN = 0.18,
  BETA_MAX = 0.42,
  BETA_CURVE_GAIN = 4.0,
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
  state.drift.routeMapLogged = false
  return route
end
local function routeDelta(fromS, toS)
  local delta = toS - fromS
  if route and route.loop and route.total > 0 then
    if delta > route.total * 0.5 then delta = delta - route.total end
    if delta < -route.total * 0.5 then delta = delta + route.total end
  end
  return delta
end

-- Convert the recorded node-chord bounds into the spline's lateral frame.
-- This is the same geometric transform used by the normal path follower.
local function getBounds(sample)
  local count = #state.nodes
  local i = clamp(sample and sample.seg or 1, 1, math.max(1, count))
  if count < 2 then
    local left, right = H.boundsAt(i)
    return safe(left, -1.5), safe(right, 1.5)
  end
  local j = i < count and i + 1 or (route.loop and 1 or i)
  local a, b = state.nodes[i], state.nodes[j]
  local left0, right0 = H.boundsAt(i)
  local left1, right1 = H.boundsAt(j)
  if not a or not b or i == j then
    return safe(left0, -1.5), safe(right0, 1.5)
  end
  local rawTx, rawTz = normalize(b.x - a.x, b.z - a.z)
  local rawNx, rawNz = -rawTz, rawTx
  local u = clamp(safe(sample.t), 0, 1)
  local centerX = lerp(a.x, b.x, u)
  local centerZ = lerp(a.z, b.z, u)
  local left = lerp(safe(left0, -1.5), safe(left1, -1.5), u)
  local right = lerp(safe(right0, 1.5), safe(right1, 1.5), u)
  local splineNx, splineNz = -sample.tz, sample.tx
  local leftOffset = (centerX + rawNx * left - sample.x) * splineNx +
    (centerZ + rawNz * left - sample.z) * splineNz
  local rightOffset = (centerX + rawNx * right - sample.x) * splineNx +
    (centerZ + rawNz * right - sample.z) * splineNz
  return math.min(leftOffset, rightOffset), math.max(leftOffset, rightOffset)
end

local function smoothstep(value)
  local t = clamp(value, 0, 1)
  return t * t * (3 - 2 * t)
end

-- Estimate curvature from the signed change of route tangent over a
-- spatial window. This rejects point-to-point spline noise that made tiny
-- straight-line wiggles look like separate corners.
local function smoothedCurvature(progress, window)
  local half = (window or 10.0) * 0.5
  local before = Geometry.sample(route, progress - half)
  local after = Geometry.sample(route, progress + half)
  if not before or not after then return 0 end
  local angle = signedAngle(before.tx, before.tz, after.tx, after.tz)
  return angle / math.max(1.0, half * 2.0)
end

-- A corner is a sustained, same-direction change of route heading, not a
-- single curvature spike. Short weak gaps are bridged; an opposite turn
-- closes the current corner and begins a new one. The total heading change
-- and active length must both be meaningful before a maneuver is accepted.
local function findUpcomingBend(progress, speed, scanStart)
  local distance = math.max(0, safe(scanStart))
  local step = 2.0
  local window = 12.0
  local threshold = 0.0065
  local minPeak = 0.010
  local minHeading = 0.22
  local minSpan = 14.0
  local gapLimit = 8.0
  local run = nil

  local function finishRun(candidate)
    if not candidate then return nil end
    local span = candidate.lastActive - candidate.first
    if span >= minSpan and math.abs(candidate.heading) >= minHeading and
        candidate.peak >= minPeak then
      local first = math.max(0, candidate.first - window * 0.35)
      local last = candidate.lastActive + window * 0.35
      if last - first >= minSpan then
        local prepareDistance = clamp(speed * 1.35, 16.0, 30.0)
        if first <= prepareDistance + 8.0 then
          return first, last, candidate.sign, candidate.peak, prepareDistance
        end
      end
    end
    return nil
  end

  while distance <= 90.0 do
    local curvature = smoothedCurvature(progress + distance, window)
    local magnitude = math.abs(curvature)
    local sign = curvature >= 0 and 1 or -1
    if magnitude >= threshold then
      if not run then
        run = {
          first = distance, lastActive = distance,
          sign = sign, peak = magnitude, heading = curvature * step
        }
      elseif sign == run.sign then
        run.lastActive = distance
        run.peak = math.max(run.peak, magnitude)
        run.heading = run.heading + curvature * step
      else
        local a, b, c, d, e = finishRun(run)
        if a then return a, b, c, d, e end
        run = {
          first = distance, lastActive = distance,
          sign = sign, peak = magnitude, heading = curvature * step
        }
      end
    elseif run and distance - run.lastActive > gapLimit then
      local a, b, c, d, e = finishRun(run)
      if a then return a, b, c, d, e end
      run = nil
    end

    distance = distance + step
    if not route.loop and progress + distance >= route.total then break end
  end

  local a, b, c, d, e = finishRun(run)
  if a then return a, b, c, d, e end
  return nil
end

local function buildManeuver(car, progress, speed, scanStart)
  local startDistance, finishDistance, sign, peak, prepareDistance =
    findUpcomingBend(progress, speed, scanStart)
  if not startDistance then return nil end

  local requestedBeta = clamp(CFG.BETA_MIN + peak * CFG.BETA_CURVE_GAIN,
    CFG.BETA_MIN, CFG.BETA_MAX)
  -- CSP car.aabbSize may be unavailable on some physics frames. Keep the
  -- planner deterministic with conservative road-car dimensions as fallback.
  local dimensions = car and car.aabbSize
  local halfWidth = math.max(0.75, safe(dimensions and dimensions.x, 2.0) * 0.5)
  local halfLength = math.max(1.5, safe(dimensions and dimensions.z, 4.5) * 0.5)
  local chosenBeta, commonMin, commonMax = 0, 0, 0
  local reductions = {1.0, 0.82, 0.64, 0.46, 0.28, 0.0}

  for _, factor in ipairs(reductions) do
    local candidateBeta = requestedBeta * factor
    local envelope = halfWidth * math.abs(math.cos(candidateBeta)) +
      halfLength * math.abs(math.sin(candidateBeta)) + CFG.BOUND_MARGIN
    local safeMin, safeMax = -math.huge, math.huge
    local first = math.max(0, startDistance - prepareDistance)
    local last = finishDistance + 10.0
    local d = first
    while d <= last + 0.001 do
      local sample = Geometry.sample(route, progress + d)
      if sample then
        local left, right = getBounds(sample)
        safeMin = math.max(safeMin, left + envelope)
        safeMax = math.min(safeMax, right - envelope)
      end
      d = d + 2.0
    end
    if safeMax - safeMin >= 0.65 then
      chosenBeta, commonMin, commonMax = candidateBeta, safeMin, safeMax
      break
    end
  end

  if commonMax <= commonMin then return nil end
  local width = commonMax - commonMin
  -- Use the full usable road width to shape a visible drift arc. The
  -- rotated vehicle footprint has already been removed from commonMin/Max,
  -- so these offsets move the car body, not merely its reference point,
  -- while preserving the same clearance at every sampled point of the bend.
  -- Start from the center of the usable road, not from an outside-edge
  -- staging line. Then move toward the inside half of the bend. The vehicle's
  -- velocity course can drift outward while the body counter-rotates, but the
  -- reference path itself never asks the car to scrape along a boundary.
  local corridorCenter = clamp(0.0, commonMin + 0.25, commonMax - 0.25)
  local sweep = clamp(width * 0.28, 0.55, 1.10)
  sweep = math.min(sweep, math.max(0, width * 0.5 - 0.30))
  local insideOffset = clamp(corridorCenter + sign * sweep * 0.68,
    commonMin + 0.25, commonMax - 0.25)
  local entryS = progress + startDistance
  local exitS = progress + finishDistance
  return {
    sign = sign, entryS = entryS, exitS = exitS,
    prepareDistance = prepareDistance,
    offsetStart = corridorCenter, offsetEnd = insideOffset,
    beta = chosenBeta, peakCurvature = peak,
    corridorMin = commonMin, corridorMax = commonMax,
    createdAt = progress
  }
end

-- A maneuver remains committed from its spatial preparation point until the
-- vehicle has cleared the planned exit. Short straight patches cannot cancel it.
local function logManeuverPlan(p, plan, slot)
  H.log('DRIFT_MANEUVER_PLAN id=%d slot=%s sign=%d entry=%.1f exit=%.1f prep=%.1f offset=%.2f->%.2f sweep=%.2f beta=%.3f corridor=[%.2f,%.2f] width=%.2f',
    p.carIndex or -1, slot, plan.sign, plan.entryS, plan.exitS,
    plan.prepareDistance, plan.offsetStart, plan.offsetEnd,
    math.abs(plan.offsetEnd - plan.offsetStart) * 0.5,
    plan.beta, plan.corridorMin, plan.corridorMax,
    plan.corridorMax - plan.corridorMin)
end

-- Keep the following bend queued while the current arc is being held. During
-- the current maneuver's exit, the target offset transitions toward the next
-- bend's outside setup instead of returning blindly to the route center.
local function updateManeuver(car, p, progress, speed)
  local plan = p.maneuver
  if plan then
    local toExit = routeDelta(progress, plan.exitS)
    -- Keep a queued corner after its entry point has passed. It is the
    -- next committed spatial maneuver, not a disposable preview; only discard
    -- it if its entire exit is already more than 12 m behind the car.
    local queued = p.nextManeuver
    if queued and routeDelta(progress, queued.exitS) < -12.0 then
      queued = nil
      p.nextManeuver = nil
    end
    if not queued then
      -- Curvature is evaluated over a 12 m centered window and the
      -- detected entry is expanded backward by 4.2 m. Start scanning well
      -- beyond the active exit so the next plan cannot overlap this one.
      local scanFrom = math.max(0, toExit + 18.0)
      queued = buildManeuver(car, progress, speed, scanFrom)
      if queued then
        p.nextManeuver = queued
        logManeuverPlan(p, queued, 'NEXT')
      end
    end
    if toExit < -12.0 then
      plan = queued
      p.maneuver = plan
      p.nextManeuver = nil
    end
  end

  if not plan then
    plan = p.nextManeuver or buildManeuver(car, progress, speed, 0)
    p.maneuver = plan
    p.nextManeuver = nil
    if plan then logManeuverPlan(p, plan, 'ACTIVE') end
  end

  if not plan then
    p.maneuverPhase = 'LINE_TRACK'
    p.maneuverOffset = 0
    p.maneuverTargetBeta = 0
    return { phase = 'LINE_TRACK', targetOffset = 0, targetBeta = 0 }
  end

  local toEntry = routeDelta(progress, plan.entryS)
  local toExit = routeDelta(progress, plan.exitS)
  local targetOffset, targetBeta, phase
  if toEntry > 6.0 then
    phase = 'PREPARE'
    targetOffset = plan.offsetStart
    targetBeta = 0
  elseif toExit > 10.0 then
    local blend = smoothstep((6.0 - toEntry) / 28.0)
    phase = blend < 0.995 and 'INITIATE' or 'HOLD'
    targetOffset = lerp(plan.offsetStart, plan.offsetEnd, blend)
    targetBeta = plan.sign * plan.beta * blend
  else
    phase = 'EXIT'
    local betaBlend = smoothstep(toExit / 10.0)
    targetBeta = plan.sign * plan.beta * betaBlend
    if p.nextManeuver then
      local gap = math.max(0, routeDelta(plan.exitS, p.nextManeuver.entryS))
      local transitionLength = math.max(10.0,
        gap + p.nextManeuver.prepareDistance + 10.0)
      local transition = smoothstep((10.0 - toExit) / transitionLength)
      targetOffset = lerp(plan.offsetEnd,
        p.nextManeuver.offsetStart, transition)
    else
      local offsetBlend = smoothstep((toExit + 10.0) / 14.0)
      targetOffset = plan.offsetEnd * offsetBlend
    end
  end

  p.maneuverPhase = phase
  p.maneuverOffset = targetOffset
  p.maneuverTargetBeta = targetBeta
  p.maneuverEntryDistance = toEntry
  p.maneuverExitDistance = toExit
  return {
    phase = phase, targetOffset = targetOffset, targetBeta = targetBeta,
    entryDistance = toEntry, exitDistance = toExit
  }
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
  p.betaRateFiltered = lerp(safe(p.betaRateFiltered, betaRate), betaRate, alpha)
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

-- Emit a compact world-space survey of the road around the car. Each
-- station contains center, left edge, right edge and curvature in world X/Z.
-- This makes the saved corridor and the car's actual path reconstructable
-- from the trace without relying on screenshots or guessing from lateral error.
-- Log the complete recorded route once per track activation, in bounded
-- chunks so long circuits never create oversized trace lines.
local function logFullRouteMap(carIndex)
  if state.drift.routeMapLogged then return end
  local stations = {}
  local distance = 0.0
  while distance <= route.total + 0.001 do
    local sample = Geometry.sample(route, distance)
    if sample then
      local left, right = getBounds(sample)
      local lx, lz = sample.x - sample.tz * left,
        sample.z + sample.tx * left
      local rx, rz = sample.x - sample.tz * right,
        sample.z + sample.tx * right
      stations[#stations + 1] = string.format(
        '%.1f,%.2f,%.2f,%.2f,%.2f,%.2f,%.2f,%.4f',
        distance, sample.x, sample.z, lx, lz, rx, rz, safe(sample.k))
    end
    distance = distance + 5.0
  end
  local chunkSize = 16
  local chunkCount = math.ceil(#stations / chunkSize)
  H.log('DRIFT_ROUTE_MAP_BEGIN id=%d length=%.2f loop=%d nodes=%d stations=%d chunks=%d',
    carIndex, route.total, route.loop and 1 or 0, #state.nodes,
    #stations, chunkCount)
  for chunk = 1, chunkCount do
    local first = (chunk - 1) * chunkSize + 1
    local last = math.min(#stations, first + chunkSize - 1)
    local part = {}
    for i = first, last do part[#part + 1] = stations[i] end
    H.log('DRIFT_ROUTE_MAP id=%d chunk=%d/%d stations=%s',
      carIndex, chunk, chunkCount, table.concat(part, ';'))
  end
  state.drift.routeMapLogged = true
end

local function logSpatial(carIndex, car, p, projection, maneuver, beta, yawRate)
  local pos = car.position
  local current = Geometry.sample(route, projection.s)
  local previewDistance = math.max(8.0, safe(car.speedMs) * 0.45 + 7.0)
  local targetSample = Geometry.sample(route, projection.s + previewDistance)
  if not current or not targetSample then return end
  local targetOffset = safe(maneuver and maneuver.targetOffset)
  local targetX = safe(p.steeringTargetX,
    targetSample.x - targetSample.tz * targetOffset)
  local targetZ = safe(p.steeringTargetZ,
    targetSample.z + targetSample.tx * targetOffset)
  local velocity = car.velocity
  local vx, vz = safe(velocity and velocity.x), safe(velocity and velocity.z)
  local courseError = signedAngle(vx, vz,
    targetX - safe(pos and pos.x), targetZ - safe(pos and pos.z))
  local stations = {}
  local distance = -10.0
  while distance <= 100.001 do
    local sample = Geometry.sample(route, projection.s + distance)
    if sample then
      local left, right = getBounds(sample)
      local lx, lz = sample.x - sample.tz * left,
        sample.z + sample.tx * left
      local rx, rz = sample.x - sample.tz * right,
        sample.z + sample.tx * right
      stations[#stations + 1] = string.format(
        '%.0f:%.1f,%.1f,%.1f,%.1f,%.1f,%.1f,%.4f',
        distance, sample.x, sample.z, lx, lz, rx, rz, safe(sample.k))
    end
    distance = distance + 5.0
  end
  H.log('DRIFT_SPATIAL id=%d phase=%s s=%.2f seg=%d car=%.2f,%.2f center=%.2f,%.2f target=%.2f,%.2f targetOff=%.2f lateral=%.2f v=%.2f beta=%.3f betaT=%.3f yaw=%.3f courseErr=%.3f courseYaw=%.3f/%.3f courseYawErr=%.3f vel=%.2f,%.2f safe=[%.2f,%.2f] predLat=%.2f risk=%.2f steer=%.3f gas=%.2f brake=%.2f stations=%s',
    carIndex, maneuver and maneuver.phase or 'NONE',
    projection.s, projection.seg, safe(pos and pos.x), safe(pos and pos.z),
    current.x, current.z, targetX, targetZ, targetOffset,
    projection.lateral, safe(car.speedMs), beta, safe(p.targetBeta),
    yawRate, courseError, safe(p.courseYawActual), safe(p.courseYawDesired),
    safe(p.courseYawError), vx, vz, safe(p.safeMin), safe(p.safeMax),
    safe(p.predictedLateral), safe(p.boundaryRisk),
    safe(p.steer), safe(p.gas), safe(p.brake),
    table.concat(stations, ';'))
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
  logFullRouteMap(carIndex)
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

  -- Do not commit a corner maneuver until the Ctrl+8 connector has actually
  -- joined the recorded route. The join controller owns that initial motion.
  p.carIndex = carIndex
  local slipAlpha = clamp(step / (0.12 + step), 0, 1)
  p.rearWheelSlipFiltered = lerp(
    safe(p.rearWheelSlipFiltered, p.rearWheelSlip),
    p.rearWheelSlip, slipAlpha)
  local measuredRearSlip = safe(p.rearWheelSlipFiltered, p.rearWheelSlip)

  local maneuver = updateManeuver(car, p, projection.s, v)
  local maneuverKey = p.maneuver and p.maneuver.entryS or nil
  if maneuverKey ~= p.driftIgnitionEntryS then
    p.driftIgnitionEntryS = maneuverKey
    p.driftIgnited = false
  end
  if maneuver.phase == 'PREPARE' or maneuver.phase == 'LINE_TRACK' then
    p.driftIgnited = false
    p.driftIgnitionLostTimer = 0
  elseif maneuver.phase == 'INITIATE' or maneuver.phase == 'HOLD' then
    local signedBeta = beta * safe(p.maneuver and p.maneuver.sign, 1)
    if not p.driftIgnited then
      if measuredRearSlip >= 0.18 and signedBeta >= 0.08 then
        p.driftIgnited = true
        p.driftIgnitionLostTimer = 0
        H.log('DRIFT_IGNITION id=%d entry=%.1f rearSlip=%.3f beta=%.3f signedBeta=%.3f',
          carIndex, safe(maneuver.entryDistance), measuredRearSlip, beta, signedBeta)
      end
    else
      if measuredRearSlip < 0.12 or signedBeta < 0.05 then
        p.driftIgnitionLostTimer = safe(p.driftIgnitionLostTimer) + step
        if p.driftIgnitionLostTimer >= 0.25 then
          p.driftIgnited = false
          p.driftIgnitionLostTimer = 0
          H.log('DRIFT_REIGNITE id=%d entry=%.1f rearSlip=%.3f beta=%.3f signedBeta=%.3f',
            carIndex, safe(maneuver.entryDistance), measuredRearSlip, beta, signedBeta)
        end
      else
        p.driftIgnitionLostTimer = 0
      end
    end
  elseif maneuver.phase == 'EXIT' then
    p.driftIgnited = false
    p.driftIgnitionLostTimer = 0
  end
  local ignitionActive = (maneuver.phase == 'INITIATE' or
    maneuver.phase == 'HOLD') and not p.driftIgnited
  local targetBeta = maneuver.targetBeta

  -- A single path/yaw controller owns the steering command. It tracks the
  -- recorded route with the velocity vector, while body yaw is scheduled to
  -- create the requested sideslip. No separately filtered steering overlay.
  local lookahead = math.max(8.0, v * 0.45 + 7.0)
  local left, right = getBounds(current)

  -- The maneuver planner owns the committed turn phase and lateral path.
  -- The recorded curvature remains the source of the target yaw/slip schedule;
  -- no frame-local curvature fluctuation may cancel an active maneuver.
  local k5 = Geometry.sample(route, projection.s + 5.0)
  local k12 = Geometry.sample(route, projection.s + 12.0)
  local k22 = Geometry.sample(route, projection.s + 22.0)
  local driftCurvature = safe(current.k) * 0.20 +
    safe(k5 and k5.k) * 0.25 +
    safe(k12 and k12.k) * 0.35 +
    safe(k22 and k22.k) * 0.20

  local driftControl = {
    targetBeta = targetBeta,
    targetOffset = maneuver.targetOffset,
    beta = beta,
    betaRate = p.betaRateFiltered,
    initiation = ignitionActive,
    courseX = nil,
    courseZ = nil
  }
  local steerTarget, pathState, rawSteer =
    Driver.calculatePathSteering(carIndex, car, step, driftControl)
  if steerTarget == nil or not pathState then
    return false, 'unified_driver_unavailable'
  end
  p.steer = steerTarget
  p.baseSteer = safe(pathState.rawSteer, rawSteer)
  p.steeringTargetX = safe(pathState.steeringTargetX)
  p.steeringTargetZ = safe(pathState.steeringTargetZ)
  p.courseYawActual = safe(pathState.driftCourseYawRate)
  p.courseYawDesired = safe(pathState.driftDesiredCourseYawRate)
  p.courseYawError = safe(pathState.driftCourseYawError)
  p.safeMin = safe(pathState.boundarySafeMin)
  p.safeMax = safe(pathState.boundarySafeMax)
  p.predictedLateral = projection.lateral +
    lateralVelocity * clamp(safe(pathState.lookahead, lookahead) /
      math.max(5.0, v), 0.35, 1.25)
  p.driftCorrection = 0
  p.driftAuthority = safe(pathState.driftAuthority)
  p.targetBeta = targetBeta
  local lookaheadUsed = safe(pathState.lookahead, lookahead)
  local pursuitCurvature = safe(pathState.pursuitCurvature)
  local safeMin = safe(pathState.boundarySafeMin, -1.5)
  local safeMax = safe(pathState.boundarySafeMax, 1.5)
  local previewTime = clamp(lookaheadUsed / math.max(5.0, v), 0.35, 1.25)
  local predictedLateral = projection.lateral + lateralVelocity * previewTime
  local safePredicted = clamp(predictedLateral, safeMin, safeMax)
  local boundaryError = safePredicted - predictedLateral
  local clearance = math.min(safePredicted - safeMin, safeMax - safePredicted)
  local boundaryRisk = clamp((1.5 - clearance) / 1.5, 0, 1)
  local outsideSafe = predictedLateral < safeMin or predictedLateral > safeMax
  local movingOutward = boundaryError * lateralVelocity < -0.05
  local targetYawRate = safe(pathState.driftTargetYawRate, pursuitCurvature * v)
  local yawError = safe(pathState.yawRateFeedbackError)
  local courseYawRate = safe(pathState.driftCourseYawRate)

  -- Build a stable backward speed envelope on a fixed arc-length grid.
  -- Curvature is averaged over a short spatial window to suppress spline
  -- sampling spikes, while the 2 m grid prevents the old 5 m phase jumps.
  -- Use the grip estimate measured by the shared vehicle-dynamics reader.
  -- The former fixed 13.5 m/s^2 planner limit exceeded the car's observed
  -- ~9.5 m/s^2 envelope and repeatedly sent it into corners too fast.
  -- The old planner used almost the full measured lateral-grip estimate.
  -- On this car that consistently overestimated sustainable corner speed.
  -- Use a conservative drift envelope; steering retains its separate grip limit.
  local planningLatAccel = clamp(
    safe(pathState.lateralAccelLimit, CFG.MAX_LAT_ACCEL) * 0.58,
    4.8, 7.0)
  p.planningLatAccel = planningLatAccel
  local plannedLimit = CFG.MAX_SPEED
  local distance = 0.0
  while distance <= CFG.PLAN_HORIZON do
    local center = Geometry.sample(route, projection.s + distance)
    local before = Geometry.sample(route, projection.s + math.max(0, distance - 2.0))
    local after = Geometry.sample(route, projection.s + distance + 2.0)
    if not center or not before or not after then break end

    -- Use the same spatially filtered curvature as the maneuver
    -- detector, so isolated spline spikes cannot trigger sudden braking.
    local curvature = math.abs(smoothedCurvature(
      projection.s + distance, 10.0))

    if curvature > 0.0015 then
      local curveSpeed = math.sqrt(planningLatAccel / curvature)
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
  local committedDrift = maneuver.phase == 'INITIATE' or
    maneuver.phase == 'HOLD'
  local gas = clamp(0.30 + speedError * 0.085, 0.0, 1.0)
  local brake = 0.0
  local overspeed = v - targetSpeed
  -- During INITIATE/HOLD, speed is primarily controlled with rear-wheel
  -- torque. Service brake is reserved for a substantial sustained overspeed;
  -- small speed errors must not extinguish the drift.
  if committedDrift then
    -- Initiation is not permission to ignore the speed planner. The previous
    -- ignition gate forced 100% throttle whenever beta had not reached its
    -- requested sign; on the skidpad this accelerated from 9 to 19.5 m/s
    -- against a 14 m/s target, then hit the boundary brake. Use speed error
    -- as the primary torque envelope in every drift phase.
    gas = clamp(0.72 + speedError * 0.12, 0.08, 1.0)
    if overspeed > 1.0 then
      gas = math.min(gas,
        clamp(0.52 - (overspeed - 1.0) * 0.10, 0.12, 0.52))
    end
  elseif overspeed > 0.35 then
    brake = clamp((overspeed - 0.35) * 0.34, 0.10, 0.85)
    gas = 0.0
  end

  local actualOutsideSafe = projection.lateral < safeMin or
    projection.lateral > safeMax
  -- In a committed drift, predicted boundary risk modulates engine torque;
  -- it does not apply the service brake. Braking while still inside the
  -- recorded corridor was repeatedly killing rear slip and collapsing beta.
  local boundaryPreBrake = false
  if committedDrift then
    if actualOutsideSafe and movingOutward then
      local overshoot = math.max(safeMin - projection.lateral,
        projection.lateral - safeMax, 0)
      local outwardSpeed = math.max(0, math.abs(lateralVelocity) - 0.35)
      local recoveryBrake = clamp(0.18 + overshoot * 0.10 +
        outwardSpeed * 0.08, 0.18, 0.48)
      gas = 0.0
      brake = math.max(brake, recoveryBrake)
      boundaryPreBrake = true
    elseif outsideSafe or boundaryRisk > 0.88 then
      gas = math.min(gas, 0.32)
    elseif boundaryRisk > 0.70 then
      gas = math.min(gas, 0.62)
    end
  else
    if outsideSafe and movingOutward then
      local predictedOvershoot = math.max(safeMin - predictedLateral,
        predictedLateral - safeMax, 0)
      local outwardSpeed = math.max(0, math.abs(lateralVelocity) - 0.35)
      local recoveryBrake = clamp(0.18 + predictedOvershoot * 0.12 +
        outwardSpeed * 0.09, 0.18, 0.68)
      gas = 0.0
      brake = math.max(brake, recoveryBrake)
      boundaryPreBrake = true
    elseif actualOutsideSafe and movingOutward then
      local overshoot = math.max(safeMin - projection.lateral,
        projection.lateral - safeMax, 0)
      local outwardSpeed = math.max(0, math.abs(lateralVelocity) - 0.35)
      local recoveryBrake = clamp(0.22 + overshoot * 0.12 +
        outwardSpeed * 0.09, 0.22, 0.72)
      gas = 0.0
      brake = math.max(brake, recoveryBrake)
      boundaryPreBrake = true
    elseif boundaryRisk > 0.82 and movingOutward then
      gas = 0.0
      brake = math.max(brake, 0.14 + (boundaryRisk - 0.82) * 0.55)
      boundaryPreBrake = true
    elseif outsideSafe then
      local inwardRecovery = boundaryError * lateralVelocity > 0.05
      gas = math.min(gas, inwardRecovery and 0.58 or 0.35)
    elseif boundaryRisk > 0.82 then
      gas = math.min(gas, movingOutward and 0.35 or 0.58)
    elseif boundaryRisk > 0.65 then
      gas = math.min(gas, 0.65)
    end
  end

  -- Filter wheel-slip feedback to reject one-frame tyre noise. In committed
  -- drift, deliberately demand sustained rear wheelspin: under target, open
  -- throttle toward 100%; above target, progressively close it to zero.
  local driftDemand = clamp(math.abs(targetBeta) /
    math.max(0.12, CFG.BETA_MAX), 0, 1)
  local targetRearSlip = committedDrift and
    (0.32 + driftDemand * 0.08) or (0.025 + driftDemand * 0.12)
  local rearSlipError = targetRearSlip - measuredRearSlip
  p.rearSlipIntegral = clamp(safe(p.rearSlipIntegral) +
    rearSlipError * step * (committedDrift and 0.55 or 0.22),
    committedDrift and -0.30 or -0.12,
    committedDrift and 0.30 or 0.18)
  local tractionCorrection
  local gasBeforeTraction = gas
  if ignitionActive then
    -- Create wheelspin only while the car still has speed headroom and the
    -- predicted footprint is comfortably inside the corridor. Once the rear
    -- tyres are already spinning hard, more throttle cannot substitute for
    -- the missing body sideslip; steering must create the correct vector.
    if measuredRearSlip < 0.18 and speedError > -0.5 and boundaryRisk < 0.55 then
      gas = math.max(gas, 0.88)
    elseif measuredRearSlip > 0.75 then
      gas = gas * clamp(1.0 - (measuredRearSlip - 0.75) / 0.85, 0.18, 1.0)
    end
    local betaExcess = math.abs(beta) - math.abs(targetBeta) - 0.08
    if betaExcess > 0 then
      gas = gas * clamp(1.0 - betaExcess * 0.9, 0.45, 1.0)
    end
    -- Safety always wins over initiation torque.
    if outsideSafe or boundaryRisk > 0.88 then
      gas = math.min(gas, 0.32)
    elseif boundaryRisk > 0.70 then
      gas = math.min(gas, 0.62)
    end
    tractionCorrection = gas - gasBeforeTraction
  elseif committedDrift then
    local excess = measuredRearSlip - targetRearSlip
    if excess > 0 then
      -- Reduce torque in proportion to actual rear-wheelspin; do not retain
      -- the old 55% floor when the tyres are spinning far beyond target.
      gas = gas * clamp(1.0 - excess / 0.75, 0.18, 1.0)
    elseif speedError > -0.5 then
      gas = clamp(gas + math.min(0.18, (-excess) * 0.65), 0.0, 1.0)
    end
    -- Body sideslip is the vehicle-slide signal; wheel slip alone only says
    -- the driven tyres are spinning. Back off further if the body angle itself
    -- has exceeded the planned drift angle, regardless of its sign.
    local betaExcess = math.abs(beta) - math.abs(targetBeta) - 0.08
    if betaExcess > 0 then
      gas = gas * clamp(1.0 - betaExcess * 0.9, 0.45, 1.0)
    elseif math.abs(beta) < math.abs(targetBeta) * 0.55 and
        measuredRearSlip < targetRearSlip * 0.90 and speedError > -0.5 then
      gas = math.min(1.0, gas + 0.12)
    end
    tractionCorrection = gas - gasBeforeTraction
  else
    tractionCorrection = clamp(
      rearSlipError * 0.95 + p.rearSlipIntegral * 0.18, -0.38, 0.22)
    local rearTyreExcess = clamp(
      (math.abs(safe(p.rearTyreSlip)) - 18.0) / 18.0, 0, 1)
    tractionCorrection = tractionCorrection - rearTyreExcess * 0.10
    gas = clamp(gas + tractionCorrection, 0, 0.82)
  end
  if committedDrift then
    -- Reapply corridor torque ceilings after slip feedback; traction control
    -- must never undo a safety reduction near the saved track boundaries.
    if outsideSafe or boundaryRisk > 0.88 then
      gas = math.min(gas, 0.32)
    elseif boundaryRisk > 0.70 then
      gas = math.min(gas, 0.62)
    end
  end
  if brake > 0.02 then
    gas = 0
    p.rearSlipIntegral = math.min(0, p.rearSlipIntegral)
  end
  p.targetRearSlip = targetRearSlip
  p.tractionCorrection = tractionCorrection
  p.gas, p.brake = gas, brake
  p.targetBeta, p.targetSpeed = targetBeta, targetSpeed
  p.targetYawRate, p.yawError = targetYawRate, yawError
  p.boundaryRisk, p.boundaryError = boundaryRisk, boundaryError
  p.boundaryPreBrake = boundaryPreBrake
  p.curvature = driftCurvature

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

  p.spatialLogTimer = safe(p.spatialLogTimer) + step
  if p.spatialLogTimer >= 0.75 then
    p.spatialLogTimer = p.spatialLogTimer - 0.75
    logSpatial(carIndex, car, p, projection, maneuver, beta, yawRate)
  end

  p.logTimer = safe(p.logTimer) + step
  if p.logTimer >= CFG.LOG_INTERVAL then
    p.logTimer = p.logTimer - CFG.LOG_INTERVAL
    H.log('DRIFT_TRACE phase=%s id=%d v=%.2f targetV=%.2f route=%.2f seg=%d lateral=%.2f bounds=[%.2f,%.2f] beta=%.3f betaTarget=%.3f yaw=%.3f yawTarget=%.3f yawErr=%.3f courseRate=%.3f betaRateFilt=%.3f betaErr=%.3f yawFB=%.4f yawFBMax=%.4f k=%.5f kPlan=%.5f ppRaw=%.5f ppLimit=%.5f planLat=%.2f preBrake=%d steer=%.3f rawSteer=%.3f driftAuth=%.2f ignition=%d ignited=%d betaRate=%.3f betaRateTarget=%.3f gas=%.3f brake=%.3f rearSlip=%.3f rearSlipFiltered=%.3f rearTyre=%.2f targetRearSlip=%.3f tractionCorr=%.3f boundaryRisk=%.2f boundaryErr=%.2f outsideNow=%d committed=%d projection=%.2f maneuverOffset=%.2f entry=%.1f exit=%.1f axleValid=%d courseYaw=%.3f/%.3f courseYawErr=%.3f target=%.2f,%.2f vel=%.2f,%.2f',
      maneuver.phase, carIndex, v, targetSpeed, safe(p.routeProgress), safe(p.segment),
      safe(p.lateral), safe(left), safe(right), beta, targetBeta,
      yawRate, targetYawRate, yawError, courseYawRate,
      safe(p.betaRateFiltered), safe(pathState.driftBetaError),
      safe(pathState.driftYawFeedbackCurvature),
      safe(pathState.driftYawCorrectionLimit), k0, driftCurvature,
      safe(pathState.rawPursuitCurvature), safe(pathState.driftMaxPathCurvature),
      planningLatAccel, boundaryPreBrake and 1 or 0,
      p.steer, safe(pathState.rawSteer),
      p.driftAuthority, ignitionActive and 1 or 0,
      p.driftIgnited and 1 or 0, p.betaRate,
      safe(pathState.driftDesiredBetaRate), p.gas, p.brake,
      p.rearWheelSlip, safe(p.rearWheelSlipFiltered), p.rearTyreSlip, p.targetRearSlip,
      p.tractionCorrection, boundaryRisk, boundaryError,
      actualOutsideSafe and 1 or 0, committedDrift and 1 or 0,
      projection.distance, maneuver.targetOffset,
      safe(maneuver.entryDistance), safe(maneuver.exitDistance),
      p.axleValid and 1 or 0,
      safe(p.courseYawActual), safe(p.courseYawDesired),
      safe(p.courseYawError), safe(p.steeringTargetX),
      safe(p.steeringTargetZ),
      safe(car.velocity and car.velocity.x),
      safe(car.velocity and car.velocity.z))
  end
  return true
end

return DriftController
