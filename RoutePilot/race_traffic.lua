-- RoutePilot/race_traffic.lua
-- Low-cost shared traffic coordination. Every car follows the same cached
-- full-track racing line; traffic only adds a smooth, temporary lateral offset
-- and a relative-speed safety envelope. No per-frame trajectory search.
local Traffic = {}

local function safe(v, fallback)
  if type(v) ~= "number" or v ~= v or v == math.huge or v == -math.huge then
    return fallback or 0
  end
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

local function recordFor(index, car, p, managed, progress, lateral, sample, sign)
  local hw, hl = dimensions(car)
  return {
    index=index, car=car, p=p, managed=managed, progress=progress,
    lateral=safe(lateral), sample=sample, sign=sign,
    speed=math.max(0, safe(car.speedMs)),
    alongSpeed=(sample and dotVelocity(car, sample.tx, sample.tz) or 0)*sign,
    lateralSpeed=sample and dotVelocity(car,-sample.tz,sample.tx) or 0,
    halfWidth=hw, halfLength=hl
  }
end

local function findRecord(records, index)
  for i=1,#records do
    if records[i].index == index then return records[i] end
  end
end

local function gapBetween(own, other, context)
  if own.sign == other.sign and own.progress ~= nil and other.progress ~= nil then
    local gap=context.routeGap(own.progress,other.progress)
    if own.sign < 0 then gap=-gap end
    return gap,other.lateral,math.abs(other.alongSpeed)
  end
  local dx=safe(other.car.position.x)-safe(own.car.position.x)
  local dz=safe(other.car.position.z)-safe(own.car.position.z)
  local tx,tz=own.sample.tx,own.sample.tz
  local nx,nz=-tz,tx
  return dx*tx+dz*tz,
    own.lateral+dx*nx+dz*nz,
    dotVelocity(other.car,tx,tz)
end

local function sideIsFree(own, records, obstacle, targetOffset, passGap, context)
  local ownHalf=own.halfWidth
  local margin=0.65
  local obstacleProgress=own.progress+passGap*own.sign
  local baseAtObstacle=context.baseOffsetAt(
    own.index,own.car,own.p,obstacleProgress)
  local delta=targetOffset-baseAtObstacle
  local minimumRoom=math.huge
  -- Check the entire merge and passing corridor, not just the point beside
  -- the slower car. The path is sampled at four cheap route stations.
  for step=1,4 do
    local fraction=step*0.25
    local distance=passGap*fraction
    local sampleProgress=own.progress+distance*own.sign
    local bounds=context.boundsAtProgress(sampleProgress)
    if not bounds then return false,0 end
    local base=context.baseOffsetAt(own.index,own.car,own.p,sampleProgress)
    local candidate=base+delta
    local left,right=bounds[1],bounds[2]
    local room=math.min(candidate-ownHalf-margin-left,
      right-candidate-ownHalf-margin)
    if room<0 then return false,0 end
    minimumRoom=math.min(minimumRoom,room)
    for i=1,#records do
      local other=records[i]
      if other.index~=own.index and other.index~=obstacle.index then
        local gap,lateral,otherSpeed=gapBetween(own,other,context)
        local time=distance/math.max(5.0,own.speed)
        local predictedGap=gap+safe(otherSpeed)*time
        local predictedLateral=lateral+safe(other.lateralSpeed)*time
        if gap and math.abs(predictedGap-distance)<
            (own.halfLength+other.halfLength+7.0) and
            math.abs(predictedLateral-candidate)<
              (own.halfWidth+other.halfWidth+0.8) then
          return false,0
        end
        if step==1 and gap and math.abs(predictedGap-distance)<
            (own.halfLength+other.halfLength+12.0) and
            math.abs(predictedLateral-candidate)<
              (own.halfWidth+other.halfWidth+0.8) then
          return false,0
        end
      end
    end
  end
  return true,minimumRoom
end

function Traffic.prepare(sim, driveOrder, dt, context)
  if not sim or not context or not context.state or not context.state.routeGeometry then return end
  local state,route,Geometry=context.state,context.state.routeGeometry,context.Geometry
  local managed,records={},{}
  for _,index in ipairs(driveOrder or {}) do managed[index]=true end

  -- Managed cars already have a continuous projection from their driver tick.
  -- Reuse it instead of projecting every car a second time each rendered frame.
  for _,index in ipairs(driveOrder or {}) do
    local car=ac.getCar(index)
    local p=state.p[index]
    if car and car.isActive and p then
      local progress=p.routeProgress
      local sample=progress and Geometry.sample(route,progress)
      if sample then
        local along=dotVelocity(car,sample.tx,sample.tz)
        local sign=safe(p.routeTravelSign,1)
        if math.abs(along)>2.5 then sign=along<0 and -1 or 1 end
        p.routeTravelSign=sign
        records[#records+1]=recordFor(index,car,p,true,progress,p.latOff,sample,sign)
      end
    end
  end

  -- Observe only unmanaged cars (player and external traffic). Each is
  -- projected once; managed AI never enters this path.
  state.raceTrafficObserver=state.raceTrafficObserver or {}
  local seen={}
  for index=0,sim.carsCount-1 do
    if not managed[index] then
      local car=ac.getCar(index)
      if car and car.isActive then
        local observer=state.raceTrafficObserver[index] or {segIdx=1,routeLocked=false}
        local progress,lateral,seg=context.routeProjection(
          car,observer.segIdx,not observer.routeLocked,observer.progress,
          math.max(0,safe(car.speedMs)),dt)
        if progress~=nil then
          observer.progress,observer.segIdx,observer.routeLocked=progress,seg or observer.segIdx,true
          state.raceTrafficObserver[index]=observer
          seen[index]=true
          local sample=Geometry.sample(route,progress)
          local along=sample and dotVelocity(car,sample.tx,sample.tz) or 0
          records[#records+1]=recordFor(index,car,nil,false,progress,lateral,sample,along< -2 and -1 or 1)
        else
          observer.routeLocked=false
          state.raceTrafficObserver[index]=observer
          seen[index]=true
        end
      end
    end
  end
  for index in pairs(state.raceTrafficObserver) do
    if not seen[index] then state.raceTrafficObserver[index]=nil end
  end
  state.raceTrafficRecords=records
  local pairChecks=0

  -- Phase 1: calculate every managed car's nearest physical-path conflict
  -- before authorizing any pass. This makes group decisions independent of
  -- driveOrder iteration and prevents a follower from passing a car that is
  -- itself preparing to pass another vehicle.
  for _,own in ipairs(records) do
    if own.managed and own.sample then
      local p=own.p
      local base=context.baseOffsetAt(own.index,own.car,p,own.progress)
      local ownPathOffset=base+safe(p.trafficOffsetCurrent)
      local nearest,nearestGap,nearestLateral,nearestSpeed=nil,nil,nil,nil
      for _,other in ipairs(records) do
        if other.index~=own.index then
          pairChecks=pairChecks+1
          local gap,lateral,otherSpeed=gapBetween(own,other,context)
          -- Only a vehicle strictly ahead in this car's direction of travel is
          -- a braking obstacle. A follower must never impose a speed cap on
          -- the car it is chasing (including the near-zero bumper overlap).
          if gap and gap>0.5 and gap<=math.max(90.0,own.speed*3.0+20.0) and
              math.abs(lateral-ownPathOffset)<own.halfWidth+other.halfWidth+0.3 then
            if not nearest or gap<nearestGap then
              nearest,nearestGap,nearestLateral,nearestSpeed=other,gap,lateral,otherSpeed
            end
          end
        end
      end
      own.nearest=nearest
      own.nearestGap=nearestGap
      own.nearestLateral=nearestLateral
      own.nearestSpeed=nearestSpeed
      p.trafficNearest=nearest and {
        index=nearest.index,gap=nearestGap,speed=nearestSpeed,
        halfWidth=nearest.halfWidth,halfLength=nearest.halfLength,
        lateral=nearestLateral
      } or nil
    end
  end

  -- Phase 2: preserve active passes, then authorize at most one level of
  -- passing in a convoy. A car already following a leader that is preparing
  -- its own pass waits; it cannot launch a competing side-by-side maneuver.
  for _,own in ipairs(records) do
    if own.managed and own.sample then
      local p=own.p
      local activePass=p.trafficPassTarget and findRecord(records,p.trafficPassTarget) or nil
      if activePass then
        local passGap=gapBetween(own,activePass,context)
        if passGap < -(own.halfLength+activePass.halfLength+5.0) then
          p.trafficPassTarget=nil
          p.trafficPassDelta=0
          p.trafficPassSide=nil
          activePass=nil
        else
          p.trafficPassGap=passGap
          if passGap>0 and p.trafficPassSide then
            local required=own.halfWidth+activePass.halfWidth+0.9
            local closing=math.max(2.0,own.alongSpeed-math.abs(activePass.alongSpeed))
            local contactTime=math.min(3.0,math.max(0,passGap/closing))
            local target=activePass.lateral+
              safe(activePass.lateralSpeed)*contactTime+
              p.trafficPassSide*required
            local base=context.baseOffsetAt(own.index,own.car,p,
              own.progress+passGap*own.sign)
            if sideIsFree(own,records,activePass,target,passGap,context) then
              p.trafficPassDelta=target-base
            end
          end
        end
      else
        p.trafficPassTarget=nil
        p.trafficPassDelta=0
        p.trafficPassSide=nil
      end

      local nearest=own.nearest
      local nearestGap=own.nearestGap
      local nearestLateral=own.nearestLateral
      local nearestSpeed=own.nearestSpeed
      if not activePass and own.p.fullTrackRacingPlan and nearest and
          nearest.managed and nearest.sign==own.sign and
          nearestSpeed<own.alongSpeed-1.5 and
          nearestGap>math.max(22.0,own.speed*0.80+8.0) then
        local targetHasLeader=nearest.p.trafficNearest and
          nearest.p.trafficNearest.gap>0
        local targetAlreadyPassing=nearest.p.trafficPassTarget~=nil or
          math.abs(safe(nearest.p.trafficOffsetTarget))>0.3
        if not targetHasLeader and not targetAlreadyPassing then
          local required=own.halfWidth+nearest.halfWidth+0.9
          local base=context.baseOffsetAt(own.index,own.car,p,
            own.progress+nearestGap*own.sign)
          local closing=math.max(2.0,own.alongSpeed-nearestSpeed)
          local contactTime=math.min(3.0,math.max(0,nearestGap/closing))
          local obstacleLateral=nearestLateral+
            safe(nearest.lateralSpeed)*contactTime
          local leftTarget=obstacleLateral-required
          local rightTarget=obstacleLateral+required
          local leftOK,leftRoom=sideIsFree(own,records,nearest,leftTarget,nearestGap,context)
          local rightOK,rightRoom=sideIsFree(own,records,nearest,rightTarget,nearestGap,context)
          local target,room
          if leftOK and rightOK then
            if math.abs(leftRoom-rightRoom)<0.25 then
              if own.index%2==0 then target,room=rightTarget,rightRoom
              else target,room=leftTarget,leftRoom end
            elseif leftRoom>rightRoom then target,room=leftTarget,leftRoom
            else target,room=rightTarget,rightRoom end
          elseif leftOK then target,room=leftTarget,leftRoom
          elseif rightOK then target,room=rightTarget,rightRoom end
          if target then
            p.trafficPassTarget=nearest.index
            p.trafficPassDelta=target-base
            p.trafficPassSide=target>=obstacleLateral and 1 or -1
            p.trafficPassGap=nearestGap
            activePass=nearest
          end
        end
      end

      p.trafficLeaderIndex=nearest and nearest.index or -1
      p.trafficGap=nearest and nearestGap or -1
      p.trafficLeaderSpeed=nearest and nearestSpeed or 0
      p.trafficOffsetTarget=activePass and safe(p.trafficPassDelta) or 0
      local offsetReady=activePass and
        math.abs(safe(p.trafficOffsetCurrent)-safe(p.trafficOffsetTarget))<0.45
      p.trafficPathClear=nearest==nil
      if activePass then
        p.trafficAction=offsetReady and "PASSING" or "PASS_PREPARE"
        p.trafficReason="continuous_clearance_offset"
      elseif nearest then
        p.trafficAction="FOLLOW"
        p.trafficReason="no_safe_passing_side"
      else
        p.trafficAction="OPEN"
        p.trafficReason="road_clear"
      end
    end
  end
  return #records,pairChecks
end

function Traffic.speedLimit(p, speed, targetSpeed, brakeAccel, followGap)
  local nearest=p and p.trafficNearest
  if not nearest or p.trafficPathClear or safe(nearest.gap)<=0.5 then
    return targetSpeed
  end
  local ownHalf=math.max(1.5,safe(p.vehicleLength,4.5)*0.5)
  local physicalGap=nearest.gap-ownHalf-nearest.halfLength
  local reactionDistance=math.max(2.0,speed*0.15)
  local available=math.max(0,physicalGap-math.max(3.0,safe(followGap,8.0))-reactionDistance)
  local decel=math.max(2.5,math.min(18.0,safe(brakeAccel,8.0)))
  local closingAllowance=math.sqrt(math.max(0,2.0*decel*available))
  local limit=math.max(0,safe(nearest.speed)+closingAllowance)
  p.trafficSafeSpeed=limit
  return math.min(targetSpeed,limit)
end

return Traffic
