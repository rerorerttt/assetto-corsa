-- RoutePilot/race_traffic.lua
-- One continuous-space traffic model shared by solo and multi-car driving.
-- Vehicles are dynamic obstacles in the same road-bounded trajectory planner;
-- there are no lane IDs, lane ownership, or separate passing modes.
local Traffic = {}
local function safe(v, fallback)
  if type(v) ~= "number" or v ~= v or v == math.huge or v == -math.huge then return fallback or 0 end
  return v
end
local function dotVelocity(car, x, z)
  local v = car and car.velocity
  return safe(v and v.x) * x + safe(v and v.z) * z
end
local function dimensions(car)
  local size = car and car.aabbSize
  return math.max(0.75, safe(size and size.x, 2.0) * 0.5),
    math.max(1.5, safe(size and size.z, 4.5) * 0.5)
end
local function updateDirection(p, progress, sample, car, dt, routeGap)
  local sign = p.routeTravelSign or 1
  local delta = p.routeProgress ~= nil and routeGap(p.routeProgress, progress) or nil
  local measured
  if delta and math.abs(delta) > 0.20 then
    measured = delta > 0 and 1 or -1
  else
    local along = sample and dotVelocity(car, sample.tx, sample.tz) or 0
    if math.abs(along) > math.max(2.0, safe(car.speedMs) * 0.30) then measured = along > 0 and 1 or -1 end
  end
  if measured then
    if measured == sign then
      p.routeTravelSignCandidate, p.routeTravelSignCandidateT = nil, 0
    elseif p.routeTravelSignCandidate == measured then
      p.routeTravelSignCandidateT = safe(p.routeTravelSignCandidateT) + math.max(0, safe(dt, 0.05))
      if p.routeTravelSignCandidateT >= 0.16 then
        sign = measured
        p.routeTravelSignCandidate, p.routeTravelSignCandidateT = nil, 0
      end
    else
      p.routeTravelSignCandidate = measured
      p.routeTravelSignCandidateT = math.max(0, safe(dt, 0.05))
    end
  end
  p.routeTravelSign = sign
  return sign
end

function Traffic.prepare(sim, driveOrder, dt, context)
  if not sim or not context or not context.state or not context.state.routeGeometry then return end
  local state, route, Geometry = context.state, context.state.routeGeometry, context.Geometry
  local records, managed = {}, {}
  for _, index in ipairs(driveOrder or {}) do managed[index] = true end
  for _, index in ipairs(driveOrder or {}) do
    local car = ac.getCar(index)
    if car and car.isActive then
      local p = state.p[index]
      if not p then context.newPersonality(index, car); p = state.p[index] end
      local speed = math.max(0, safe(car.speedMs))
      local previous = p.routeProgress
      local progress, lateral, seg = context.routeProjection(
        car, p.segIdx, not p.routeLocked, p.routeProgress, speed, dt)
      if progress ~= nil then
        local sample = Geometry.sample(route, progress)
        local sign = updateDirection(p, progress, sample, car, dt, context.routeGap)
        p.routeProgress, p.routeLocked = progress, true
        p.segIdx, p.latOff = seg or p.segIdx, lateral or p.latOff
        p.projectionLost = false
        p.frameProgressDelta = previous ~= nil and context.routeGap(previous, progress) or 0
        local hw, hl = dimensions(car)
        records[#records + 1] = {
          index=index, car=car, p=p, managed=true, progress=progress,
          lateral=safe(lateral), sample=sample, sign=sign, speed=speed,
          alongSpeed=sample and dotVelocity(car, sample.tx, sample.tz) or 0,
          lateralSpeed=sample and dotVelocity(car, -sample.tz, sample.tx) or 0,
          halfWidth=hw, halfLength=hl
        }
      else
        p.projectionLost = true
        p.routeLocked = false
        p.trafficObstacles = {}
        p.trafficNearest = nil
        p.trafficPathClear = false
        p.trafficAction, p.trafficReason = "ROUTE_LOST", "route_projection_failed"
      end
    end
  end

  -- Every active car is an obstacle, including the manually driven player,
  -- cars not adopted by RoutePilot, and cars travelling in the opposite direction.
  state.raceTrafficObserver=state.raceTrafficObserver or {}
  local observerSeen={}
  for index = 0, sim.carsCount - 1 do
    if not managed[index] then
      local car = ac.getCar(index)
      if car and car.isActive then
        local observer=state.raceTrafficObserver[index] or {segIdx=1,routeLocked=false}
        local progress, lateral, seg = context.routeProjection(
          car, observer.segIdx, not observer.routeLocked, observer.progress,
          math.max(0, safe(car.speedMs)), dt)
        if progress ~= nil then
          observer.progress=progress
          observer.segIdx=seg or observer.segIdx
          observer.routeLocked=true
          state.raceTrafficObserver[index]=observer
          observerSeen[index]=true
          local sample = Geometry.sample(route, progress)
          local hw, hl = dimensions(car)
          local along = sample and dotVelocity(car, sample.tx, sample.tz) or 0
          records[#records + 1] = {
            index=index, car=car, managed=false, progress=progress,
            lateral=safe(lateral), sample=sample, sign=along < -2.0 and -1 or 1,
            speed=math.max(0, safe(car.speedMs)), alongSpeed=along,
            lateralSpeed=sample and dotVelocity(car, -sample.tz, sample.tx) or 0,
            halfWidth=hw, halfLength=hl
          }
        else
          observer.routeLocked=false
          state.raceTrafficObserver[index]=observer
          observerSeen[index]=true
        end
      end
    end
  end
  for index in pairs(state.raceTrafficObserver) do
    if not observerSeen[index] then state.raceTrafficObserver[index]=nil end
  end

  state.raceTrafficRecords = records
  local maxRange = 180.0
  for _, own in ipairs(records) do
    if own.managed and own.sample then
      local obstacles, nearest = {}, nil
      local tx, tz = own.sample.tx, own.sample.tz
      for _, other in ipairs(records) do
        if other.index ~= own.index then
          local gap, lateral, otherAlong, otherLateralSpeed
          local sameDirection = other.sample and own.sign == other.sign
          if own.sign > 0 and other.progress ~= nil then
            -- Route-progress distance remains meaningful around bends. Keep
            -- the opponent's signed velocity so head-on closing is predicted.
            gap = context.routeGap(own.progress, other.progress)
            lateral = other.lateral
            otherAlong = sameDirection and math.abs(other.alongSpeed) or
              -math.abs(other.alongSpeed)
            otherLateralSpeed = other.lateralSpeed
          elseif sameDirection and other.progress ~= nil then
            gap = context.routeGap(own.progress, other.progress)
            if own.sign < 0 then gap = -gap end
            lateral = other.lateral
            otherAlong = math.abs(other.alongSpeed)
            otherLateralSpeed = other.lateralSpeed * own.sign
          else
            local dx = safe(other.car.position.x) - safe(own.car.position.x)
            local dz = safe(other.car.position.z) - safe(own.car.position.z)
            gap = dx * tx + dz * tz
            local nx, nz = -tz, tx
            lateral = own.lateral + dx * nx + dz * nz
            otherAlong = dotVelocity(other.car, tx, tz)
            otherLateralSpeed = dotVelocity(other.car, nx, nz)
          end
          if gap and math.abs(gap) <= maxRange and math.abs(lateral or 0) <= 16.0 then
            obstacles[#obstacles + 1] = {
              index=other.index, gap=gap, lateral=safe(lateral),
              speedAlong=safe(otherAlong), lateralVelocity=safe(otherLateralSpeed),
              halfWidth=other.halfWidth, halfLength=other.halfLength,
              opposing=not sameDirection
            }
            if gap > -1.0 and
                math.abs(safe(lateral) - safe(own.p.latOff)) <
                  own.halfWidth + other.halfWidth + 6.0 and
                (not nearest or gap < nearest.gap) then
              nearest = {index=other.index, gap=math.max(0,gap), speed=safe(otherAlong),
                lateral=safe(lateral), halfWidth=other.halfWidth,
                halfLength=other.halfLength}
            end
          end
        end
      end
      table.sort(obstacles, function(a, b) return a.gap < b.gap end)
      local previousCount=safe(own.p.trafficObstacleCount,-1)
      local previousLeader=own.p.trafficPlannedLeaderIndex
      local previousGap=safe(own.p.trafficPlannedLeaderGap,math.huge)
      if previousCount~=#obstacles or
          (nearest and (previousLeader~=nearest.index or nearest.gap<previousGap-math.max(0.75,own.speed*0.025))) then
        own.p.trafficPathClear=false
        own.p.racingPlanTimer=0
      end
      own.p.trafficObstacleCount=#obstacles
      own.p.trafficAlongSpeed=own.alongSpeed
      own.p.trafficObstacles = obstacles
      own.p.trafficNearest = nearest
      own.p.trafficLeaderIndex = nearest and nearest.index or -1
      own.p.trafficGap = nearest and nearest.gap or -1
      own.p.trafficLeaderSpeed = nearest and nearest.speed or 0
      own.p.trafficSideBias = nearest and
        (own.index < nearest.index and 1 or -1) or
        (own.index % 2 == 0 and 1 or -1)
      if not nearest then
        own.p.trafficAction, own.p.trafficReason = "OPEN", "road_clear"
      elseif not own.p.trafficPathClear then
        own.p.trafficAction, own.p.trafficReason =
          "OBSTACLE_AHEAD", "continuous_trajectory_avoidance"
      end
    end
  end
end

function Traffic.speedLimit(p, speed, targetSpeed, brakeAccel, followGap)
  local nearest = p and p.trafficNearest
  if not nearest or p.trafficPathClear then return targetSpeed end
  local ownHalf = math.max(1.5, safe(p.vehicleLength, 4.5) * 0.5)
  local physicalGap = nearest.gap - ownHalf - nearest.halfLength
  local reactionDistance = math.max(2.0, speed * 0.30)
  local available = math.max(0, physicalGap - math.max(3.0, safe(followGap, 8.0)) - reactionDistance)
  local decel = math.max(2.5, math.min(18.0, safe(brakeAccel, 8.0)))
  -- Limit relative closing speed, not absolute vehicle speed. For an
  -- oncoming car nearest.speed is negative, so the safe target approaches zero
  -- early enough to account for both vehicles moving toward each other.
  local leaderSpeed = safe(nearest.speed)
  local closingAllowance = math.sqrt(math.max(0, 2.0 * decel * available))
  local limit = math.max(0, leaderSpeed + closingAllowance)
  p.trafficAction = "FOLLOW"
  p.trafficReason = "no_collision_free_trajectory"
  p.trafficSafeSpeed = limit
  return math.min(targetSpeed, limit)
end

return Traffic
