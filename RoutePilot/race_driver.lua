-- RoutePilot/race_driver.lua — 2.0 clean-sheet Race controller
-- Race mode rebuilt around one route-frame controller.
-- No force/position/velocity writes: AC keeps its engine, gearbox, tyres and
-- steering physics; only the SDK control override is written here.
-- Vehicle dimensions and kinematics are read from ac.StateCar.
-- Control fields are returned by ac.overrideCarControls (ac.CarControlsInput).
-- Both steering and pedal overrides follow the SDK's combineAxis contract.
-- steering physics. RoutePilot supplies only steering, throttle and brake.

local Driver = {}
local Geometry = require("route_geometry")

local CFG, state, H
local MAX_ROUTE_SPEED = 115.0
local LATERAL_ACCEL = 16.0
local BRAKE_ACCEL = 11.5
local BODY_MARGIN = 0.45
local PASS_MARGIN = 1.15
local PASS_LOOKAHEAD = 115.0
local MIN_PASS_GAP = 28.0
local STEER_RATE = 4.5
local STEER_FILTER = 0.075

local function clamp(v, lo, hi)
  return math.max(lo, math.min(hi, v))
end

local function safe(v, fallback)
  if type(v) ~= "number" or v ~= v or v == math.huge or v == -math.huge then
    return fallback or 0
  end
  return v
end

local function normalize(x, z)
  local length = math.sqrt(x * x + z * z)
  if length < 1e-8 then return 0, 1 end
  return x / length, z / length
end

local function signedAngle(ax, az, bx, bz)
  return math.atan2(ax * bz - az * bx, clamp(ax * bx + az * bz, -1, 1))
end

local function smooth01(t)
  t = clamp(t, 0, 1)
  return t * t * (3 - 2 * t)
end

local function ensureGeometry()
  if not state then return nil end
  local route = state.routeGeometry
  if route and route.nodeCount == #state.nodes and
      route.loop == (state.loopRoute == true) then
    return route
  end
  route = Geometry.build(state.nodes, state.loopRoute == true, 16)
  state.routeGeometry = route
  state.routeLength = route and route.total or nil
  state.routeMetricCount = #state.nodes
  state.routeMetricLoop = state.loopRoute == true
  return route
end

local function carDimensions(car)
  local aabb = car and car.aabbSize
  local width = math.max(1.35, safe(aabb and aabb.x, 2.0) * 0.5)
  local length = math.max(2.0, safe(aabb and aabb.z, 4.6) * 0.5)
  return width, length
end

local function getCarState(index)
  local p = state.p[index]
  if p then return p end
  p = {
    routeLocked = false,
    routeProgress = nil,
    projectionLostT = 0,
    offTrackT = 0,
    offsetCurrent = 0,
    targetOffset = 0,
    steer = 0,
    gas = 0,
    brake = 0,
    targetSpeed = 0,
    trafficLeaderIndex = -1,
    passLeaderIndex = -1,
    overtakeSide = 0,
    lastProjection = nil
  }
  state.p[index] = p
  return p
end

local function forwardGap(fromS, toS, route)
  local delta = toS - fromS
  if route.loop then
    if delta < 0 then delta = delta + route.total end
    if delta > route.total then delta = delta % route.total end
  end
  return delta
end

local function signedRouteGap(fromS, toS, route)
  local delta = toS - fromS
  if route.loop then
    if delta > route.total * 0.5 then delta = delta - route.total end
    if delta < -route.total * 0.5 then delta = delta + route.total end
  end
  return delta
end

local function boundsForSample(sample)
  local segCount = H.segmentCount()
  local seg = clamp(math.floor(safe(sample and sample.seg, 1)), 1, math.max(1, segCount))
  local nextSeg = seg < segCount and seg + 1 or (state.loopRoute and 1 or seg)
  local left0, right0 = H.boundsAt(seg)
  local left1, right1 = H.boundsAt(nextSeg)
  local t = clamp(safe(sample and sample.t), 0, 1)
  return left0 + (left1 - left0) * t, right0 + (right1 - right0) * t
end

local function safeBoundsAt(route, distance, car, headingError)
  local sample = Geometry.sample(route, distance)
  if not sample then return nil, nil, nil end
  local left, right = boundsForSample(sample)
  local halfWidth, halfLength = carDimensions(car)
  local envelope = halfWidth + BODY_MARGIN +
    halfLength * math.abs(math.sin(safe(headingError)))
  return left + envelope, right - envelope, sample
end

local function projectCar(index, car, dt)
  local route = ensureGeometry()
  if not route or not car or not car.position then return nil end
  local p = getCarState(index)
  local speed = math.abs(safe(car.speedMs))
  local hint = p.routeProgress
  local projection = Geometry.project(route, car.position, hint, car.look,
    speed, dt, p.routeLocked and hint ~= nil)
  if not projection and p.routeLocked then
    p.projectionLostT = safe(p.projectionLostT) + math.max(0, dt)
    if p.projectionLostT >= 0.20 then
      projection = Geometry.project(route, car.position, nil, car.look,
        speed, dt, false)
    end
  end
  if not projection then
    p.projectionLost = true
    p.offTrackT = safe(p.offTrackT) + math.max(0, dt)
    return nil
  end
  p.projectionLostT = 0
  p.projectionLost = false
  p.routeLocked = true
  p.routeProgress = projection.s
  p.segIdx = projection.seg
  p.latOff = projection.lateral
  p.lastProjection = projection
  local left, right = boundsForSample(projection)
  local halfWidth, halfLength = carDimensions(car)
  local hx, hz = normalize(safe(car.look and car.look.x),
    safe(car.look and car.look.z, 1))
  local headingError = signedAngle(hx, hz, projection.tx, projection.tz)
  local margin = halfWidth + BODY_MARGIN +
    halfLength * math.abs(math.sin(headingError))
  if projection.lateral < left + margin or projection.lateral > right - margin then
    p.offTrackT = safe(p.offTrackT) + math.max(0, dt)
  else
    p.offTrackT = 0
  end
  return p, projection
end

local function pathOffsetAt(p, distance, speed)
  local transition = math.max(35.0, speed * 1.05)
  local t = smooth01(distance / transition)
  return p.offsetCurrent + (p.targetOffset - p.offsetCurrent) * t
end

local function pathPoint(route, p, distance, speed)
  local sample = Geometry.sample(route, p.routeProgress + distance)
  if not sample then return nil end
  local offset = pathOffsetAt(p, distance, speed)
  return {
    x = sample.x - sample.tz * offset,
    z = sample.z + sample.tx * offset,
    tx = sample.tx,
    tz = sample.tz,
    k = sample.k,
    offset = offset,
    s = sample.s,
    seg = sample.seg,
    t = sample.t
  }
end

local function pathFrame(route, p, distance, speed)
  local before = pathPoint(route, p, distance - 2.5, speed)
  local center = pathPoint(route, p, distance, speed)
  local after = pathPoint(route, p, distance + 2.5, speed)
  if not before or not center or not after then return nil end
  local tx, tz = normalize(after.x - before.x, after.z - before.z)
  local k = signedAngle(
    center.x - before.x, center.z - before.z,
    after.x - center.x, after.z - center.z) / 5.0
  return center, tx, tz, k
end

local function pathSpeed(route, p, speed)
  local best = MAX_ROUTE_SPEED
  local horizon = clamp(90.0 + speed * 1.8, 150.0, 260.0)
  local distance = 0
  while distance <= horizon do
    local sample = Geometry.sample(route, p.routeProgress + distance)
    if not sample then break end
    local curvature = math.abs(safe(sample.k))
    local _, _, _, offsetCurvature = pathFrame(route, p, distance, speed)
    curvature = math.max(curvature, math.abs(safe(offsetCurvature)))
    local cap = curvature > 0.00035 and
      math.sqrt(LATERAL_ACCEL / math.max(curvature, 0.00035)) or MAX_ROUTE_SPEED
    cap = math.min(MAX_ROUTE_SPEED, cap)
    local reachable = math.sqrt(cap * cap + 2.0 * BRAKE_ACCEL * distance)
    if reachable < best then best = reachable end
    distance = distance + 4.0
  end
  return clamp(best, 0, MAX_ROUTE_SPEED)
end

local function laneCandidateSafe(route, ownIndex, ownCar, ownProjection,
    ownOffset, candidate, passGap, projections, cars)
  local ownWidth, ownLength = carDimensions(ownCar)
  local checks = {}
  for distance = 0, 60, 4 do checks[#checks + 1] = distance end
  if passGap and passGap > 0 then
    checks[#checks + 1] = math.max(0, passGap - 6)
    checks[#checks + 1] = passGap
    checks[#checks + 1] = passGap + 6
  end
  for _, distance in ipairs(checks) do
    local lo, hi = safeBoundsAt(route, ownProjection.s + distance,
      ownCar, 0)
    if not lo or not hi or lo > hi or candidate < lo or candidate > hi then
      return false
    end
    local candidateAtDistance = pathOffsetAt({
      offsetCurrent = safe(ownOffset, ownProjection.lateral),
      targetOffset = candidate
    }, distance, math.abs(safe(ownCar.speedMs)))
    for otherIndex, otherProjection in pairs(projections) do
      if otherIndex ~= ownIndex then
        local otherCar = cars[otherIndex]
        if otherCar then
          local delta = forwardGap(ownProjection.s, otherProjection.s, route)
          local otherWidth, otherLength = carDimensions(otherCar)
          local longitudinalClearance = (ownLength + otherLength) + 5.0
          if math.abs(delta - distance) < longitudinalClearance and
              math.abs(otherProjection.lateral - candidateAtDistance) <
                ownWidth + otherWidth + PASS_MARGIN then
            return false
          end
        end
      end
    end
  end
  return true
end

local function choosePassOffset(route, ownIndex, ownCar, ownProjection,
    leaderIndex, leaderCar, leaderProjection, projections, cars)
  local ownWidth = carDimensions(ownCar)
  local leaderWidth = carDimensions(leaderCar)
  local separation = ownWidth + leaderWidth + PASS_MARGIN
  local ownOffset = safe(state.p[ownIndex].offsetCurrent, ownProjection.lateral)
  local passGap = forwardGap(ownProjection.s, leaderProjection.s, route)
  local lo, hi = safeBoundsAt(route, ownProjection.s, ownCar, 0)
  if not lo or not hi or lo > hi then return nil end

  local bestCandidate, bestSide, bestScore = nil, 0, -math.huge
  for _, side in ipairs({-1, 1}) do
    local base = leaderProjection.lateral + side * separation
    local extraRoom = side > 0 and (hi - base) or (base - lo)
    if extraRoom >= 0 then
      local steps = math.floor(extraRoom / 0.75)
      for step = 0, steps do
        local candidate = base + side * step * 0.75
        if laneCandidateSafe(route, ownIndex, ownCar, ownProjection,
            ownOffset, candidate, passGap, projections, cars) then
          local edgeClearance = math.min(candidate - lo, hi - candidate)
          local score = edgeClearance + step * 0.75 * 0.12 -
            math.abs(candidate - ownOffset) * 0.03
          local preferredSide = ownIndex % 2 == 0 and -1 or 1
          if side == preferredSide then score = score + 0.08 end
          if score > bestScore then
            bestCandidate, bestSide, bestScore = candidate, side, score
          end
        end
      end
    end
  end
  if bestCandidate then return bestCandidate, bestSide end
  return nil
end

local function proximitySpeedLimit(ownIndex, ownCar, projections, cars)
  local ownWidth, ownLength = carDimensions(ownCar)
  local ownLookX, ownLookZ = normalize(
    safe(ownCar.look and ownCar.look.x),
    safe(ownCar.look and ownCar.look.z, 1))
  local ownVelocity = ownCar.velocity
  local ownVx = safe(ownVelocity and ownVelocity.x, ownLookX * math.abs(safe(ownCar.speedMs)))
  local ownVz = safe(ownVelocity and ownVelocity.z, ownLookZ * safe(ownCar.speedMs))
  local ownSpeed = math.abs(safe(ownCar.speedMs))
  local limit = nil

  for otherIndex, otherCar in pairs(cars) do
    if otherIndex ~= ownIndex and otherCar and otherCar.position then
      local dx = safe(otherCar.position.x) - safe(ownCar.position.x)
      local dz = safe(otherCar.position.z) - safe(ownCar.position.z)
      local distance = math.sqrt(dx * dx + dz * dz)
      if distance > 0.1 and distance < 110 then
        local forward = dx * ownLookX + dz * ownLookZ
        local lateral = math.abs(dx * (-ownLookZ) + dz * ownLookX)
        local otherWidth, otherLength = carDimensions(otherCar)
        local safeDistance = ownLength + otherLength + 3.5
        if forward > -safeDistance and forward < 105 and
            lateral < ownWidth + otherWidth + 2.0 then
          if distance < safeDistance and
              lateral < ownWidth + otherWidth + 0.25 then
            limit = 0
          end
          local otherVelocity = otherCar.velocity
          local otherSpeed = math.abs(safe(otherCar.speedMs))
          local otherLookX, otherLookZ = normalize(
            safe(otherCar.look and otherCar.look.x),
            safe(otherCar.look and otherCar.look.z, 1))
          local otherVx = safe(otherVelocity and otherVelocity.x,
            otherLookX * otherSpeed)
          local otherVz = safe(otherVelocity and otherVelocity.z,
            otherLookZ * otherSpeed)
          local invDistance = 1 / distance
          local dirX, dirZ = dx * invDistance, dz * invDistance
          local closing = (ownVx - otherVx) * dirX +
            (ownVz - otherVz) * dirZ
          if closing > 0 then
            local available = math.max(0, distance - safeDistance)
            local safeClosing = math.sqrt(2 * BRAKE_ACCEL * available)
            local headingDot = ownLookX * otherLookX + ownLookZ * otherLookZ
            local candidate
            if headingDot < -0.25 then
              candidate = math.max(0, safeClosing - otherSpeed)
            elseif headingDot > 0.65 then
              candidate = otherSpeed + safeClosing
            else
              candidate = math.max(0, ownSpeed - math.max(0, closing - safeClosing))
            end
            if candidate < ownSpeed then
              limit = limit and math.min(limit, candidate) or candidate
            end
          end
        end
      end
    end
  end
  return limit
end

function Driver.setup(config, sharedState, helpers)
  CFG, state, H = config or {}, sharedState, helpers or {}
  if type(ac) ~= "table" or type(ac.overrideCarControls) ~= "function" then
    return false, "CSP_CONTROL_API_UNAVAILABLE"
  end
  if type(H.segmentCount) ~= "function" or type(H.boundsAt) ~= "function" then
    return false, "RACE_ROUTE_HELPERS_UNAVAILABLE"
  end
  state.p = state.p or {}
  state.routeGeometry = nil
  state.routeLength = nil
  if not ensureGeometry() then return false, "ROUTE_GEOMETRY_BUILD_FAILED" end
  return true
end

function Driver.prepareTraffic(sim, driveOrder, dt)
  local route = ensureGeometry()
  if not route or not sim then return end
  local projections, cars = {}, {}
  for _, index in ipairs(driveOrder or {}) do
    local car = ac.getCar(index)
    if car and car.isActive then
      cars[index] = car
      local p, projection = projectCar(index, car, dt)
      if p and projection then projections[index] = projection end
    end
  end
  state.trafficProjections = projections
  local ordered = {}
  for _, index in ipairs(driveOrder or {}) do
    if projections[index] then ordered[#ordered + 1] = index end
  end
  table.sort(ordered, function(a, b)
    return projections[a].s < projections[b].s
  end)

  for _, index in ipairs(ordered) do
    local car, own = cars[index], projections[index]
    local p = getCarState(index)
    local ownWidth, ownLength = carDimensions(car)
    local speed = math.abs(safe(car.speedMs))
    local bestGap, bestIndex = math.huge, nil
    local bestProjection, bestCar = nil, nil
    local activePass = p.passLeaderIndex and projections[p.passLeaderIndex] or nil
    if activePass then
      local otherLength = select(2, carDimensions(cars[p.passLeaderIndex]))
      local signedDelta = signedRouteGap(own.s, activePass.s, route)
      if signedDelta < -(ownLength + otherLength + 5.0) or signedDelta > PASS_LOOKAHEAD then
        p.passLeaderIndex = -1
        p.overtakeSide = 0
        activePass = nil
      end
    else
      p.passLeaderIndex = -1
      p.overtakeSide = 0
    end

    for otherIndex, other in pairs(projections) do
      if otherIndex ~= index then
        local gap = forwardGap(own.s, other.s, route)
        if gap > 0.5 and gap < PASS_LOOKAHEAD then
          local otherCar = cars[otherIndex]
          local otherWidth, otherLength = carDimensions(otherCar)
          local lateralOverlap = math.abs(other.lateral - own.lateral) <
            ownWidth + otherWidth + 2.0
          if lateralOverlap and gap < bestGap then
            bestGap, bestIndex = gap, otherIndex
            bestProjection, bestCar = other, otherCar
          end
        end
      end
    end

    if activePass then
      bestIndex = p.passLeaderIndex
      bestProjection = projections[bestIndex]
      bestCar = cars[bestIndex]
      bestGap = math.max(0, signedRouteGap(own.s, bestProjection.s, route))
    end

    p.trafficLeaderIndex = bestIndex or -1
    p.trafficGap = bestIndex and bestGap or -1
    p.trafficLeaderSpeed = bestCar and math.max(0, safe(bestCar.speedMs)) or 0
    p.targetOffset = 0
    p.trafficReason = "CLEAR"
    p.followSpeed = nil
    p.safetySpeed = proximitySpeedLimit(index, car, projections, cars)

    if bestIndex and bestProjection and bestCar then
      local desiredStartGap = math.max(MIN_PASS_GAP, speed * 0.95)
      local candidate, side
      if p.passLeaderIndex == bestIndex and p.overtakeSide ~= 0 then
        local leaderWidth = carDimensions(bestCar)
        local separation = ownWidth + leaderWidth + PASS_MARGIN
        candidate = bestProjection.lateral + separation * p.overtakeSide
        side = p.overtakeSide
        if not laneCandidateSafe(route, index, car, own,
            safe(p.offsetCurrent, own.lateral), candidate, bestGap,
            projections, cars) then
          candidate, side = choosePassOffset(route, index, car, own,
            bestIndex, bestCar, bestProjection, projections, cars)
        end
      elseif bestGap >= desiredStartGap then
        candidate, side = choosePassOffset(route, index, car, own,
          bestIndex, bestCar, bestProjection, projections, cars)
      end

      if candidate then
        p.targetOffset = candidate
        p.passLeaderIndex = bestIndex
        p.overtakeSide = side
        p.trafficReason = side > 0 and "PASS_LEFT" or "PASS_RIGHT"
      else
        p.passLeaderIndex = -1
        p.overtakeSide = 0
        p.trafficReason = "FOLLOW"
        local leaderSpeed = math.max(0, safe(bestCar.speedMs))
        local desiredGap = 7.0 + speed * 0.42
        p.followSpeed = math.max(0,
          leaderSpeed + clamp((bestGap - desiredGap) * 0.38, -18.0, 5.0))
      end
    elseif p.passLeaderIndex ~= -1 then
      p.passLeaderIndex = -1
      p.overtakeSide = 0
    end
  end
end

function Driver.update(index, car, dt)
  if not car or not car.isActive then return end
  local route = ensureGeometry()
  if not route then
    local ok, controls = pcall(ac.overrideCarControls, index)
    if ok and controls then
      controls.combineAxis = false
      controls.steer = 0
      controls.gas = 0
      controls.brake = 1
      controls.handbrake = 0
    end
    return
  end
  local p, projection = projectCar(index, car, dt)
  if not p or not projection then
    p = getCarState(index)
    p.gas, p.brake, p.targetSpeed = 0, 1, 0
    local ok, controls = pcall(ac.overrideCarControls, index)
    if ok and controls then
      controls.combineAxis = false
      controls.steer = 0
      controls.gas = 0
      controls.brake = 1
      controls.handbrake = 0
    end
    return
  end

  local speed = math.abs(safe(car.speedMs))
  local left, right = boundsForSample(projection)
  local halfWidth, halfLength = carDimensions(car)
  local headingX, headingZ = normalize(safe(car.look and car.look.x),
    safe(car.look and car.look.z, 1))
  local directionDot = headingX * projection.tx + headingZ * projection.tz
  p.headingDot = directionDot

  -- A persistent offset state makes lane changes continuous and prevents
  -- a one-frame side switch from cutting across another vehicle.
  local offsetRate = 3.2
  p.offsetCurrent = safe(p.offsetCurrent) +
    clamp(safe(p.targetOffset) - safe(p.offsetCurrent),
      -offsetRate * math.max(0, dt), offsetRate * math.max(0, dt))
  local bodyEnvelope = halfWidth + BODY_MARGIN +
    halfLength * math.abs(math.sin(signedAngle(
      headingX, headingZ, projection.tx, projection.tz)))
  local safeMin, safeMax = left + bodyEnvelope,
    right - bodyEnvelope
  if safeMin > safeMax then
    p.targetSpeed = 0
    p.steer, p.gas, p.brake = 0, 0, 1
  else
    p.offsetCurrent = clamp(p.offsetCurrent, safeMin, safeMax)
    p.targetOffset = clamp(safe(p.targetOffset), safeMin, safeMax)

    local currentPath = pathPoint(route, p, 0, speed)
    local frame, pathTx, pathTz, pathCurvature = pathFrame(route, p, 0, speed)
    local preview = clamp(13.0 + speed * 0.52, 16.0, 72.0)
    local targetPoint = pathPoint(route, p, preview, speed)
    if not currentPath or not frame or not targetPoint then
      p.targetSpeed = 0
      p.steer, p.gas, p.brake = 0, 0, 1
    else
      local dx, dz = targetPoint.x - car.position.x,
        targetPoint.z - car.position.z
      local targetDistance = math.max(4.0, math.sqrt(dx * dx + dz * dz))
      local targetX, targetZ = normalize(dx, dz)
      local alpha = signedAngle(headingX, headingZ, targetX, targetZ)
      local pursuitCurvature = 2.0 * math.sin(alpha) / targetDistance
      local headingError = signedAngle(headingX, headingZ, pathTx, pathTz)
      local lateralError =
        (car.position.x - currentPath.x) * (-pathTz) +
        (car.position.z - currentPath.z) * pathTx
      local correction = 2.0 * math.sin(headingError) / preview -
        2.0 * lateralError / (preview * preview)
      local desiredCurvature = pathCurvature + correction
      desiredCurvature = desiredCurvature * 0.68 + pursuitCurvature * 0.32

      -- The footprint is kept inside the saved corridor. If the car is
      -- already outside it, prioritize returning to the nearest safe offset.
      local safePathMin, safePathMax = safeMin, safeMax
      if p.latOff < safePathMin or p.latOff > safePathMax then
        local recoveryOffset = clamp(p.latOff, safePathMin, safePathMax)
        local recoveryError = recoveryOffset - p.latOff
        desiredCurvature = desiredCurvature +
          clamp(recoveryError * 0.035, -0.16, 0.16)
        p.targetOffset = recoveryOffset
      end
      if directionDot < -0.25 and speed > 8.0 then
        p.targetSpeed = 0
      else
        p.targetSpeed = pathSpeed(route, p, speed)
      end
      if p.followSpeed then
        p.targetSpeed = math.min(p.targetSpeed, p.followSpeed)
      end
      if p.safetySpeed then
        p.targetSpeed = math.min(p.targetSpeed, p.safetySpeed)
      end
      if safeMax - safeMin < 0.35 then p.targetSpeed = math.min(p.targetSpeed, 5.0) end
      if p.offTrackT > 0.15 then p.targetSpeed = math.min(p.targetSpeed, 24.0) end

      local wheelbase = clamp(safe(car.aabbSize and car.aabbSize.z, 4.5) * 0.62,
        2.2, 3.8)
      local steerLock = 0.56
      local desiredSteer = math.atan(wheelbase * desiredCurvature) / steerLock
      desiredSteer = clamp(desiredSteer, -1, 1)
      local rate = STEER_RATE * math.max(0, dt)
      local limited = safe(p.steer) +
        clamp(desiredSteer - safe(p.steer), -rate, rate)
      local blend = 1.0 - math.exp(-math.max(0, dt) / STEER_FILTER)
      p.steer = clamp(safe(p.steer) + (limited - safe(p.steer)) * blend, -1, 1)

      local speedError = p.targetSpeed - speed
      if speedError >= -0.8 then
        p.gas = speedError > 1.0 and 1.0 or clamp(0.35 + speedError * 0.30, 0, 1)
        p.brake = 0
      else
        p.gas = 0
        p.brake = clamp((-speedError - 0.8) * 0.14, 0, 1)
      end
      if p.targetSpeed <= 0.1 then p.gas, p.brake = 0, 1 end
    end
  end

  local ok, controls = pcall(ac.overrideCarControls, index)
  if ok and controls then
    controls.combineAxis = false
    controls.steer = clamp(safe(p.steer), -1, 1)
    controls.gas = clamp(safe(p.gas), 0, 1)
    controls.brake = clamp(safe(p.brake), 0, 1)
    controls.handbrake = 0
    p.controlWriteOk = true
  else
    p.controlWriteOk = false
  end
  p.speed = speed
  p.routeProgress = projection.s
  p.latOff = projection.lateral
  p.pathCurvature = safe(p.continuousCurvature, safe(projection.k))
end

function Driver.observePlayer(car, dt, steerInput)
  if not car or not car.isActive then state.playerTelemetry = nil; return end
  local route = ensureGeometry()
  if not route then return end
  local p = state.playerTelemetry or {routeLocked = false}
  local projection = Geometry.project(route, car.position, p.routeProgress,
    car.look, math.abs(safe(car.speedMs)), dt, p.routeLocked == true)
  if projection then
    p.routeLocked = true
    p.routeProgress = projection.s
    p.segIdx = projection.seg
    p.latOff = projection.lateral
    p.speed = safe(car.speedMs)
    p.steer = safe(steerInput)
    p.targetSpeed = p.speed
    p.gas = safe(car.gas)
    p.brake = safe(car.brake)
    state.playerTelemetry = p
  end
end

function Driver.telemetryLine(index, car, p)
  if not p then return nil end
  return string.format(
    "CAR=%d SPEED=%.2f TARGET=%.2f ROUTE=%.2f LAT=%.2f STEER=%.3f GAS=%.2f BRAKE=%.2f LEADER=%d GAP=%.1f PASS=%s OFFSET=%.2f OFFTRACK=%.2f",
    index, safe(car and car.speedMs), safe(p.targetSpeed),
    safe(p.routeProgress), safe(p.latOff), safe(p.steer),
    safe(p.gas), safe(p.brake), math.floor(safe(p.trafficLeaderIndex, -1)),
    safe(p.trafficGap, -1), tostring(p.trafficReason or "CLEAR"),
    safe(p.targetOffset), safe(p.offTrackT))
end

local function releaseControls(index)
  if type(ac.overrideCarControls) ~= "function" then return end
  local ok, controls = pcall(ac.overrideCarControls, index)
  if not ok or not controls then return end
  controls.combineAxis = true
  controls.steer = math.huge
  controls.gas = 0
  controls.brake = 0
  controls.handbrake = 0
end

function Driver.releaseCar(index)
  if state and state.p then
    local p = state.p[index]
    if p then
      p.targetOffset = 0
      p.offsetCurrent = 0
      p.passLeaderIndex = -1
      p.overtakeSide = 0
    end
  end
  releaseControls(index)
end

function Driver.releaseAll()
  if not state or not state.p then return end
  for index in pairs(state.p) do
    releaseControls(index)
  end
end

return Driver
