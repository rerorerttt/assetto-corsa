-- RoutePilot/race_traffic.lua
-- Predictive, full-width passing and collision separation for Race mode.
-- Lateral positions are continuous offsets inside the recorded road corridor;
-- there are no predefined lanes or ghost-collision settings.

local Geometry = require("route_geometry")
local Traffic = {}

local PASS_MARGIN = 0.85
local COLLISION_MARGIN_LONG = 1.7
local COLLISION_MARGIN_SIDE = 0.65
local CHECK_STEP = 4.0
local PASS_SCAN_STEP = 0.60
local PASS_RANGE = 125.0

local function clamp(v, lo, hi)
  return math.max(lo, math.min(hi, v))
end

local function safe(v, fallback)
  if type(v) ~= "number" or v ~= v or
      v == math.huge or v == -math.huge then
    return fallback or 0
  end
  return v
end

local function smooth01(t)
  t = clamp(t, 0, 1)
  return t * t * (3 - 2 * t)
end

local function lerp(a, b, t)
  return a + (b - a) * clamp(t, 0, 1)
end

local function forwardGap(fromS, toS, route)
  local delta = toS - fromS
  if route.loop then
    if delta < 0 then delta = delta + route.total end
    if delta > route.total then delta = delta % route.total end
  end
  return delta
end

local function signedGap(fromS, toS, route)
  local delta = toS - fromS
  if route.loop then
    if delta > route.total * 0.5 then delta = delta - route.total end
    if delta < -route.total * 0.5 then delta = delta + route.total end
  end
  return delta
end

local function pathOffset(pass, distanceAhead, baseOffset)
  if not pass or not pass.passState or pass.passState == "CLEAR" then
    return baseOffset
  end
  local currentOffset = safe(pass.routeLateral, safe(pass.offsetCurrent, baseOffset))
  local targetOffset = safe(pass.passTargetOffset, baseOffset)
  if pass.passState == "RETURN" then
    local remaining = math.max(8.0,
      safe(pass.passReturnRemaining, 20.0),
      math.max(0, safe(pass.passSpeed)) * 0.22)
    return lerp(currentOffset, baseOffset, smooth01(distanceAhead / remaining))
  end

  local remainingOut = math.max(8.0,
    safe(pass.passOutRemaining, 25.0),
    math.max(0, safe(pass.passSpeed)) * 0.28)
  local clearDistance = math.max(remainingOut,
    safe(pass.passClearDistance, remainingOut + 10.0))
  if distanceAhead < remainingOut then
    return lerp(currentOffset, targetOffset,
      smooth01(distanceAhead / remainingOut))
  end
  if distanceAhead < clearDistance then return targetOffset end
  local remainingReturn = math.max(8.0,
    safe(pass.passReturnRemaining, 20.0),
    math.max(0, safe(pass.passSpeed)) * 0.22)
  return lerp(targetOffset, baseOffset,
    smooth01((distanceAhead - clearDistance) / remainingReturn))
end

local function predictedOtherLateral(other, states, callbacks, timeAhead, distanceAhead)
  local lateral = safe(other.projection.lateral)
  local state = other.controlled and states[other.index] or nil
  if state then
    local base = callbacks.baseOffset(other.index, distanceAhead)
    if base ~= nil then
      local planned = pathOffset(state, distanceAhead, base)
      lateral = lerp(lateral, planned, smooth01(distanceAhead / 12.0))
    end
  end
  return lateral + clamp(safe(other.lateralSpeed), -3.0, 3.0) * timeAhead * 0.45
end

local function predictPosition(route, progress, lateral)
  local sample = Geometry.sample(route, progress)
  if not sample then return nil end
  return sample.x - sample.tz * lateral,
    sample.z + sample.tx * lateral, sample
end

local function maneuverOffset(fromOffset, targetOffset, outDistance,
    clearDistance, returnDistance, distanceAhead, baseOffset)
  if distanceAhead < outDistance then
    return lerp(fromOffset, targetOffset,
      smooth01(distanceAhead / math.max(1.0, outDistance)))
  end
  if distanceAhead < clearDistance then return targetOffset end
  return lerp(targetOffset, baseOffset,
    smooth01((distanceAhead - clearDistance) / math.max(1.0, returnDistance)))
end

local function candidatePathSafe(route, own, entries, states, callbacks,
    candidate, gap, clearDistance, outDistance, returnDistance)
  local ownState = states[own.index]
  local fromOffset = safe(ownState.offsetCurrent, own.projection.lateral)
  local ownSpeed = math.max(8.0, safe(own.speedAlong))
  local endDistance = clearDistance + returnDistance
  local distanceAhead = 0.0

  while distanceAhead <= endDistance + 0.01 do
    local baseOffset = callbacks.baseOffset(own.index, distanceAhead)
    local safeMin, safeMax = callbacks.safeBounds(own.index, distanceAhead)
    if baseOffset == nil or safeMin == nil or safeMax == nil or safeMin > safeMax then
      return false
    end
    local ownOffset = maneuverOffset(fromOffset, candidate,
      outDistance, clearDistance, returnDistance, distanceAhead, baseOffset)
    if ownOffset < safeMin - 0.02 or ownOffset > safeMax + 0.02 then
      return false
    end

    local ownProgress = own.projection.s + distanceAhead
    local ownX, ownZ, ownSample = predictPosition(route, ownProgress, ownOffset)
    if not ownSample then return false end
    local timeAhead = distanceAhead / ownSpeed

    for otherIndex, other in pairs(entries) do
      if otherIndex ~= own.index and other.projection then
        local otherTimeDistance = timeAhead * safe(other.speedAlong)
        local otherProgress = other.projection.s + otherTimeDistance
        local otherDistanceAhead = math.max(0, otherTimeDistance)
        local otherLateral = predictedOtherLateral(other, states,
          callbacks, timeAhead, otherDistanceAhead)
        local otherX, otherZ = predictPosition(route, otherProgress, otherLateral)
        if otherX and otherZ then
          local dx, dz = otherX - ownX, otherZ - ownZ
          local longitudinal = dx * ownSample.tx + dz * ownSample.tz
          local lateral = dx * (-ownSample.tz) + dz * ownSample.tx
          local longClearance = own.halfLength + other.halfLength +
            COLLISION_MARGIN_LONG
          local sideClearance = own.halfWidth + other.halfWidth +
            COLLISION_MARGIN_SIDE
          if math.abs(longitudinal) < longClearance and
              math.abs(lateral) < sideClearance then
            return false
          end
        end
      end
    end
    distanceAhead = distanceAhead + CHECK_STEP
  end
  return true
end

local function requiredPassDistance(own, leader, gap)
  local speed = math.max(0, safe(own.speedAlong))
  local closingSpeed = speed - math.max(0, safe(leader.speedAlong))
  if closingSpeed < 1.5 then return nil end
  local clearance = math.max(0, gap) +
    own.halfLength + leader.halfLength + 5.5
  local timeToClear = clearance / closingSpeed
  if timeToClear > 8.0 then return nil end
  return speed * timeToClear
end

local function choosePass(route, own, leader, entries, states, callbacks,
    brakingLimit)
  local ownState = states[own.index]
  local gap = forwardGap(own.projection.s, leader.projection.s, route)
  local speed = math.max(0, safe(own.speedAlong))
  local clearDistance = requiredPassDistance(own, leader, gap)
  if not clearDistance or clearDistance > PASS_RANGE * 1.8 then return false end
  local outDistance = clamp(speed * 0.62, 22.0, 52.0)
  local returnDistance = clamp(speed * 0.42, 17.0, 38.0)
  local scanDistance = math.max(0, gap)
  local lo, hi = callbacks.safeBounds(own.index, scanDistance)
  if lo == nil or hi == nil or lo > hi then return nil end

  local leaderTime = clearDistance / math.max(1.0, speed)
  local leaderLateral = predictedOtherLateral(leader, states, callbacks,
    leaderTime, math.max(0, leaderTime * safe(leader.speedAlong)))
  local separation = own.halfWidth + leader.halfWidth + PASS_MARGIN
  local base = callbacks.baseOffset(own.index, gap) or own.projection.lateral
  local best, bestCost = nil, math.huge
  local candidate = lo

  while candidate <= hi + 0.001 do
    if math.abs(candidate - leaderLateral) >= separation and
        candidatePathSafe(route, own, entries, states, callbacks, candidate,
          gap, clearDistance, outDistance, returnDistance) then
      local edge = math.max(0.1, math.min(candidate - lo, hi - candidate))
      local shift = math.abs(candidate - base)
      local cost = shift + 0.22 / (edge + 0.35)
      if cost < bestCost then
        bestCost, best = cost, candidate
      end
    end
    candidate = candidate + PASS_SCAN_STEP
  end

  if best ~= nil then
    ownState.passState = "PASS"
    ownState.passLeaderIndex = leader.index
    ownState.passStartOffset = safe(ownState.offsetCurrent, own.projection.lateral)
    ownState.passTargetOffset = best
    ownState.passSpeed = speed
    ownState.passOutDistance = outDistance
    ownState.passOutRemaining = outDistance
    ownState.passReturnDistance = returnDistance
    ownState.passReturnRemaining = returnDistance
    ownState.passClearDistance = clearDistance
    ownState.trafficReason = best > leaderLateral and "PASS_LEFT" or "PASS_RIGHT"
    ownState.overtakeSide = best > leaderLateral and 1 or -1
    return true
  end
  return false
end

local function nearestBlockingCar(route, own, entries, states, callbacks)
  local best, bestGap = nil, math.huge
  local baseSpeed = math.max(0, safe(own.speedAlong))
  for index, other in pairs(entries) do
    if index ~= own.index and other.projection then
      local gap = forwardGap(own.projection.s, other.projection.s, route)
      if gap > 0.8 and gap < PASS_RANGE then
        local base = callbacks.baseOffset(own.index, gap)
        if base ~= nil then
          local futureTime = gap / math.max(8.0, baseSpeed)
          local otherLat = predictedOtherLateral(other, states, callbacks,
            futureTime, math.max(0, futureTime * safe(other.speedAlong)))
          local overlap = math.abs(otherLat - base) <
            own.halfWidth + other.halfWidth + 3.2
          local closing = baseSpeed - safe(other.speedAlong)
          if overlap and (closing > 0.45 or gap < 22.0) and gap < bestGap then
            best, bestGap = other, gap
          end
        end
      end
    end
  end
  return best, bestGap
end

local function followSpeed(own, leader, gap, brakingLimit)
  local ownSpeed = math.max(0, safe(own.speedAlong))
  local leadSpeed = math.max(0, safe(leader.speedAlong))
  local physicalGap = math.max(0, gap - own.halfLength - leader.halfLength - 2.0)
  local desiredGap = own.halfLength + leader.halfLength + 4.5 + ownSpeed * 0.58
  local closingLimit = leadSpeed + math.sqrt(
    math.max(0, 2.0 * math.max(3.0, brakingLimit) * physicalGap))
  local gapControl = leadSpeed + clamp((gap - desiredGap) * 0.52, -12.0, 2.0)
  return math.max(0, math.min(closingLimit, gapControl))
end

local function worldVelocity(entry)
  local velocity = entry.car and entry.car.velocity
  if velocity then return safe(velocity.x), safe(velocity.z) end
  return entry.projection.tx * safe(entry.speedAlong),
    entry.projection.tz * safe(entry.speedAlong)
end

local function projectedHalfExtents(entry, axisX, axisZ)
  local look = entry.car and entry.car.look
  local fx, fz = entry.projection.tx, entry.projection.tz
  if look then
    local x, z = safe(look.x), safe(look.z)
    local magnitude = math.sqrt(x * x + z * z)
    if magnitude > 0.05 then fx, fz = x / magnitude, z / magnitude end
  end
  local rx, rz = -fz, fx
  local forwardProjection = math.abs(fx * axisX + fz * axisZ)
  local sideProjection = math.abs(rx * axisX + rz * axisZ)
  return entry.halfLength * forwardProjection +
    entry.halfWidth * sideProjection
end

local function collisionSpeedLimit(own, other, brakingAcceleration)
  local ownPosition = own.car and own.car.position
  local otherPosition = other.car and other.car.position
  if not ownPosition or not otherPosition then return nil end
  local dx = safe(otherPosition.x) - safe(ownPosition.x)
  local dz = safe(otherPosition.z) - safe(ownPosition.z)
  local distance = math.sqrt(dx * dx + dz * dz)
  if distance < 0.05 or distance > 90.0 then return nil end
  local dirX, dirZ = dx / distance, dz / distance
  local ownVX, ownVZ = worldVelocity(own)
  local otherVX, otherVZ = worldVelocity(other)
  local closing = (ownVX - otherVX) * dirX + (ownVZ - otherVZ) * dirZ

  local tx, tz = own.projection.tx, own.projection.tz
  local nx, nz = -tz, tx
  local longitudinal = dx * tx + dz * tz
  local lateral = dx * nx + dz * nz
  local radiusLong = projectedHalfExtents(own, tx, tz) +
    projectedHalfExtents(other, tx, tz) + COLLISION_MARGIN_LONG
  local radiusSide = projectedHalfExtents(own, nx, nz) +
    projectedHalfExtents(other, nx, nz) + COLLISION_MARGIN_SIDE
  local normalizedRadius = math.sqrt(
    (longitudinal / math.max(0.1, radiusLong))^2 +
    (lateral / math.max(0.1, radiusSide))^2)
  if normalizedRadius <= 1.0 then return 0 end
  if closing <= 0.25 then return nil end

  local available = distance - math.max(radiusLong, radiusSide)
  if available <= 0 then return 0 end
  local safeClosing = math.sqrt(2.0 *
    math.max(2.5, brakingAcceleration or 7.0) * available)
  if closing <= safeClosing then return nil end
  local ownSpeed = math.max(0, safe(own.speedAlong))
  return math.max(0, ownSpeed - (closing - safeClosing))
end

local function futureOBBOverlap(own, other, ownPosition, ownSample,
    otherPosition, otherSample)
  local dx = otherPosition.x - ownPosition.x
  local dz = otherPosition.z - ownPosition.z
  local axes = {
    {ownSample.tx, ownSample.tz},
    {-ownSample.tz, ownSample.tx},
    {otherSample.tx, otherSample.tz},
    {-otherSample.tz, otherSample.tx}
  }
  local ownNX, ownNZ = -ownSample.tz, ownSample.tx
  local otherNX, otherNZ = -otherSample.tz, otherSample.tx
  for i = 1, 4 do
    local ax, az = axes[i][1], axes[i][2]
    local ownRadius = own.halfLength *
      math.abs(ownSample.tx * ax + ownSample.tz * az) +
      own.halfWidth * math.abs(ownNX * ax + ownNZ * az)
    local otherRadius = other.halfLength *
      math.abs(otherSample.tx * ax + otherSample.tz * az) +
      other.halfWidth * math.abs(otherNX * ax + otherNZ * az)
    local separation = math.abs(dx * ax + dz * az)
    if separation > ownRadius + otherRadius + 0.55 then
      return false
    end
  end
  return true
end

local function plannedLateral(entry, p, callbacks, distanceAhead, timeAhead)
  local lateral = safe(entry.projection.lateral)
  if p then
    local base = callbacks.baseOffset(entry.index, distanceAhead)
    if base ~= nil then
      if p.passState == "PASS" or p.passState == "RETURN" then
        lateral = pathOffset(p, distanceAhead, base)
      else
        lateral = lerp(lateral, base, smooth01(distanceAhead / 12.0))
      end
    end
  else
    lateral = lateral +
      clamp(safe(entry.lateralSpeed), -4.0, 4.0) * timeAhead * 0.55
  end
  return lateral
end

local function futureCollisionSpeedLimit(route, own, other, states,
    callbacks, brakingAcceleration)
  local ownSpeed = math.max(0, safe(own.speedAlong))
  if ownSpeed < 1.0 then return nil end
  local otherSpeed = safe(other.speedAlong)
  local ownState = states[own.index]
  local otherState = other.controlled and states[other.index] or nil
  local times = {0.25, 0.45, 0.70, 1.0, 1.4, 1.9}
  for i = 1, #times do
    local t = times[i]
    local ownDistance = ownSpeed * t
    local otherDistance = otherSpeed * t
    local ownProgress = own.projection.s + ownDistance
    local otherProgress = other.projection.s + otherDistance
    local ownOffset = plannedLateral(own, ownState, callbacks, ownDistance, t)
    local otherOffset = plannedLateral(other, otherState, callbacks,
      math.abs(otherDistance), t)
    local ownX, ownZ, ownSample =
      predictPosition(route, ownProgress, ownOffset)
    local otherX, otherZ, otherSample =
      predictPosition(route, otherProgress, otherOffset)
    if ownX and otherX and futureOBBOverlap(own, other,
        {x = ownX, z = ownZ}, ownSample,
        {x = otherX, z = otherZ}, otherSample) then
      local reactionTime = 0.18
      local decel = math.max(3.0, safe(brakingAcceleration, 7.0))
      local availableBrakingDistance = ownSpeed *
        math.max(0, t - reactionTime) - own.halfLength - 2.5
      if availableBrakingDistance <= 0 then return 0 end
      local safeSpeed = math.sqrt(2.0 * decel * availableBrakingDistance)
      return clamp(safeSpeed, 0, ownSpeed)
    end
  end
  return nil
end

function Traffic.offsetAt(state, distanceAhead, baseOffset)
  return pathOffset(state, distanceAhead, baseOffset)
end

function Traffic.prepare(route, driveOrder, entries, states, callbacks, dt)
  if not route or not entries or not states or not callbacks then return end
  local order = {}
  for _, index in ipairs(driveOrder or {}) do
    if entries[index] and entries[index].projection then
      order[#order + 1] = index
    end
  end
  table.sort(order, function(a, b)
    local sa = entries[a].projection.s
    local sb = entries[b].projection.s
    if sa ~= sb then return sa < sb end
    return a < b
  end)

  for _, index in ipairs(order) do
    local own = entries[index]
    local p = states[index]
    local travelDistance = math.max(0, safe(own.speedAlong)) * math.max(0, safe(dt))
    if p.passState == "PASS" then
      p.passOutRemaining = math.max(0, safe(p.passOutRemaining) - travelDistance)
    elseif p.passState == "RETURN" then
      p.passReturnRemaining = math.max(0, safe(p.passReturnRemaining) - travelDistance)
    end
    p.routeLateral = own.projection.lateral
    p.passSpeed = math.max(0, safe(own.speedAlong))
    local gap = -1
    local leader = nil
    local existingLeader = entries[p.passLeaderIndex]
    local signedLeaderGap = existingLeader and
      signedGap(own.projection.s, existingLeader.projection.s, route) or nil

    if p.passState == "PASS" then
      if not existingLeader or signedLeaderGap <=
          -(own.halfLength + existingLeader.halfLength + 5.0) then
        p.passState = "RETURN"
        p.passReturnRemaining = math.max(8.0, safe(p.passReturnDistance, 20.0))
        p.passLeaderIndex = -1
        p.passClearDistance = 0
        p.trafficReason = "PASS_RETURN"
      else
        leader = existingLeader
        gap = forwardGap(own.projection.s, leader.projection.s, route)
      end
    end

    if not leader then
      leader, gap = nearestBlockingCar(route, own, entries, states, callbacks)
    end

    p.trafficLeaderIndex = leader and leader.index or -1
    p.trafficGap = leader and gap or -1
    p.trafficLeaderSpeed = leader and safe(leader.speedAlong) or 0
    p.followSpeed = nil
    p.safetySpeed = nil
    p.collisionThreat = false
    local ownSpeed = math.max(0, safe(own.speedAlong))
    for otherIndex, other in pairs(entries) do
      if otherIndex ~= index and other.projection then
        local braking = own.model and own.model.baseBrake or 7.0
        local limit = collisionSpeedLimit(own, other, braking)
        local futureLimit = futureCollisionSpeedLimit(route, own, other,
          states, callbacks, braking)
        if futureLimit ~= nil then
          limit = limit and math.min(limit, futureLimit) or futureLimit
        end
        if limit ~= nil and limit < ownSpeed then
          p.safetySpeed = p.safetySpeed and
            math.min(p.safetySpeed, limit) or limit
          p.collisionThreat = true
        end
      end
    end
    if p.passState ~= "PASS" and p.passState ~= "RETURN" then
      p.passState = "CLEAR"
      p.passLeaderIndex = -1
      p.overtakeSide = 0
      p.trafficReason = "CLEAR"
    end

    if leader then
      local ownSpeed = math.max(0, safe(own.speedAlong))
      local leaderSpeed = math.max(0, safe(leader.speedAlong))
      local needsPass = gap < math.max(42.0, ownSpeed * 0.92) and
        (ownSpeed > leaderSpeed + 0.45 or gap < 18.0)
      local passSafe = false

      if p.passState == "PASS" and p.passLeaderIndex == leader.index then
        local currentCandidate = safe(p.passTargetOffset, own.projection.lateral)
        local clearDistance = requiredPassDistance(own, leader, gap)
        passSafe = clearDistance ~= nil and
          candidatePathSafe(route, own, entries, states, callbacks,
            currentCandidate, gap, clearDistance,
            safe(p.passOutRemaining, 25), safe(p.passReturnRemaining, 20))
        if passSafe then p.passClearDistance = clearDistance end
      end

      if needsPass and not passSafe and p.passState ~= "RETURN" then
        p.passState = "CLEAR"
        p.passLeaderIndex = -1
        passSafe = choosePass(route, own, leader, entries, states,
          callbacks, own.model and own.model.baseBrake or 7.0) == true
      end

      if p.passState == "PASS" and not passSafe then
        p.followSpeed = followSpeed(own, leader, gap,
          own.model and own.model.baseBrake or 7.0)
        p.trafficReason = "PASS_BLOCKED_BRAKE"
      end

      if not passSafe and p.passState ~= "PASS" and p.passState ~= "RETURN" then
        p.followSpeed = followSpeed(own, leader, gap,
          own.model and own.model.baseBrake or 7.0)
        p.trafficReason = p.passState == "PASS" and
          "PASS_BLOCKED_BRAKE" or "FOLLOW"
      end
    elseif p.passState == "PASS" then
      p.passState = "RETURN"
      p.passReturnRemaining = math.max(8.0, safe(p.passReturnDistance, 20.0))
      p.passLeaderIndex = -1
      p.trafficReason = "PASS_RETURN"
    end

    if p.passState == "RETURN" then
      local base = callbacks.baseOffset(index, 0) or own.projection.lateral
      if math.abs(safe(own.projection.lateral, base) - base) < 0.22 then
        p.passState = "CLEAR"
        p.passLeaderIndex = -1
        p.passTargetOffset = base
        p.overtakeSide = 0
        p.trafficReason = "CLEAR"
      end
    end

    -- Independent safety envelope for a car appearing directly on the
    -- currently planned trajectory (including manually controlled cars).
    local baseNow = callbacks.baseOffset(index, 0) or own.projection.lateral
    local ownSpeed = math.max(0, safe(own.speedAlong))
    for otherIndex, other in pairs(entries) do
      if otherIndex ~= index and other.projection then
        local otherGap = forwardGap(own.projection.s, other.projection.s, route)
        if otherGap > 0.5 and otherGap < 85 then
          local otherLat = other.projection.lateral
          local laneOverlap = math.abs(otherLat - baseNow) <
            own.halfWidth + other.halfWidth + 2.4
          if laneOverlap then
            local physicalGap = math.max(0,
              otherGap - own.halfLength - other.halfLength - 2.0)
            local safeClosing = math.sqrt(math.max(0,
              2.0 * math.max(3.0, own.model and own.model.baseBrake or 7.0) *
              physicalGap))
            local limit = math.max(0, safe(other.speedAlong) + safeClosing)
            if limit < ownSpeed then
              p.safetySpeed = p.safetySpeed and
                math.min(p.safetySpeed, limit) or limit
            end
          end
        end
      end
    end
  end
end

return Traffic
