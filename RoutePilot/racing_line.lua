-- RoutePilot/racing_line.lua
-- Short-horizon corridor optimizer. It optimizes the actual driven path,
-- not the recorded reference spline. All candidate points are constrained
-- by the recorded physical road bounds and the vehicle footprint.
local RacingLine = {}

local function clamp(v, a, b)
  return math.max(a, math.min(b, v))
end

local function safe(v, fallback)
  if type(v) ~= "number" or v ~= v or v == math.huge or v == -math.huge then
    return fallback or 0
  end
  return v
end

local function pointAt(sample, offset)
  return {
    x = sample.x - sample.tz * offset,
    z = sample.z + sample.tx * offset,
    offset = offset,
    s = sample.s,
    sample = sample
  }
end

local function splineTangents(points, spacing, loop, tension)
  local n=#points
  local unique=loop and n-1 or n
  local tangents={}
  for i=1,unique do
    local previous=i-1
    local following=i+1
    if loop then
      if previous<1 then previous=unique end
      if following>unique then following=1 end
      tangents[i]={
        x=(points[following].x-points[previous].x)*0.5*tension,
        z=(points[following].z-points[previous].z)*0.5*tension
      }
    elseif i==1 then
      tangents[i]={x=(points[2].x-points[1].x)*tension,
        z=(points[2].z-points[1].z)*tension}
    elseif i==n then
      tangents[i]={x=(points[n].x-points[n-1].x)*tension,
        z=(points[n].z-points[n-1].z)*tension}
    else
      tangents[i]={
        x=(points[i+1].x-points[i-1].x)*0.5*tension,
        z=(points[i+1].z-points[i-1].z)*0.5*tension
      }
    end
  end
  if loop then tangents[n]=tangents[1] end
  return tangents
end

local function evaluateSpline(points, tangents, spacing, distance)
  local position=clamp(math.max(0,distance)/math.max(0.001,spacing),0,#points-1)
  local index=math.floor(position)+1
  local t=position-math.floor(position)
  if index>=#points then index=#points-1; t=1 end
  index=clamp(index,1,#points-1)
  local a,b=points[index],points[index+1]
  local ma,mb=tangents[index],tangents[index+1]
  local t2,t3=t*t,t*t*t
  local h00=2*t3-3*t2+1
  local h10=t3-2*t2+t
  local h01=-2*t3+3*t2
  local h11=t3-t2
  local x=h00*a.x+h10*ma.x+h01*b.x+h11*mb.x
  local z=h00*a.z+h10*ma.z+h01*b.z+h11*mb.z
  local dh00=6*t2-6*t
  local dh10=3*t2-4*t+1
  local dh01=-6*t2+6*t
  local dh11=3*t2-2*t
  local dx=dh00*a.x+dh10*ma.x+dh01*b.x+dh11*mb.x
  local dz=dh00*a.z+dh10*ma.z+dh01*b.z+dh11*mb.z
  local ddh00=12*t-6
  local ddh10=6*t-4
  local ddh01=-12*t+6
  local ddh11=6*t-2
  local ddx=ddh00*a.x+ddh10*ma.x+ddh01*b.x+ddh11*mb.x
  local ddz=ddh00*a.z+ddh10*ma.z+ddh01*b.z+ddh11*mb.z
  local speed2=dx*dx+dz*dz
  local k=0
  if speed2>1e-8 then
    k=(dx*ddz-dz*ddx)/math.max(1e-6,speed2*math.sqrt(speed2))
  end
  local offset=a.offset+(b.offset-a.offset)*t
  return {x=x,z=z,dx=dx,dz=dz,k=k,offset=offset}
end

local function curvature(a, b, c)
  local abx, abz = b.x - a.x, b.z - a.z
  local bcx, bcz = c.x - b.x, c.z - b.z
  local cax, caz = a.x - c.x, a.z - c.z
  local ab = math.sqrt(abx * abx + abz * abz)
  local bc = math.sqrt(bcx * bcx + bcz * bcz)
  local ca = math.sqrt(cax * cax + caz * caz)
  if ab < 0.05 or bc < 0.05 or ca < 0.05 then return 0 end
  local cross = abx * bcz - abz * bcx
  return 2 * cross / math.max(0.001, ab * bc * ca)
end

-- boundsAt(sample) returns left/right offsets in the spline's local frame.
-- fixedOffset is used while passing: it disables racing-line optimization and
-- follows the reserved passing corridor instead.
function RacingLine.plan(route, sampleFn, progress, car, boundsAt, startOffset, baseOffset,
    fixedOffset, horizon, spacing, previousPlan, previousAdvance,
    fixedTransitionDistance,lateralAccelLimit,loopPlan,candidateDivisions,
    straightAnchor,designSpeed)
  if not route or not progress or not boundsAt then return nil end
  local size = car and car.aabbSize
  local halfWidth = math.max(0.75, safe(size and size.x, 2.0) * 0.5)
  local halfLength = math.max(1.5, safe(size and size.z, 4.5) * 0.5)
  local margin = 0.22
  local lateralGrip=clamp(safe(lateralAccelLimit,10.0),6.0,20.0)
  -- The line search must value lateral-load reduction at a realistic race pace,
  -- not only at the 90 m/s safety ceiling used by the speed profile.
  local lineDesignSpeed=clamp(safe(designSpeed,50.0),25.0,75.0)
  local length = math.min(30000.0, math.max(35.0, horizon or 95.0))
  local requestedStep = math.max(6.0, spacing or 6.0)
  local divisions=clamp(math.floor(safe(candidateDivisions,6)),3,6)
  local count = math.max(3, math.floor(length / requestedStep + 0.5))
  local step = length / count
  local samples, bounds, offsets = {}, {}, {}
  local blockedDistance=nil
  local initial = safe(startOffset, safe(baseOffset, 0))
  local preferred = safe(baseOffset, initial)

  for i = 0, count do
    local d = i * step
    local sample = sampleFn and sampleFn(route, progress + d) or nil
    if not sample then break end
    local left, right = boundsAt(sample)
    left, right = safe(left, -2.0), safe(right, 2.0)
    -- Approximate the lateral projection of the complete oriented body.
    -- The heading change across half a vehicle length captures cornering
    -- sweep; the body is not reduced to its centre point or width alone.
    local before = sampleFn(route, progress + d - halfLength)
    local after = sampleFn(route, progress + d + halfLength)
    local angle = 0
    if before and after then
      local hx, hz = after.x - before.x, after.z - before.z
      local hl = math.sqrt(hx * hx + hz * hz)
      if hl > 0.05 then
        hx, hz = hx / hl, hz / hl
        angle = math.abs(math.atan2(hx * sample.tz - hz * sample.tx,
          hx * sample.tx + hz * sample.tz))
      end
    end
    local bodyEnvelope = halfWidth * math.abs(math.cos(angle)) +
      halfLength * math.abs(math.sin(angle)) + margin
    local lo, hi = left + bodyEnvelope, right - bodyEnvelope
    if lo > hi then
      -- A near-field corridor that cannot contain the car is an immediate
      -- hard stop. A distant narrowing becomes a braking constraint instead.
      if d <= 10.0 then return nil, "NO_FIT" end
      blockedDistance=blockedDistance or d
      local center=(left+right)*0.5
      lo,hi=center,center
    end
    samples[#samples + 1] = sample
    bounds[#bounds + 1] = { lo, hi }
  end

  local n = #samples
  if n < 3 then return nil end

  -- Check the full oriented rectangle at multiple points along every swept
  -- segment. The centre path alone is never accepted as proof of clearance.
  local bodySampleCache={}
  local bodyBoundsCache={}
  local function bodyFitsAt(distance,point,hx,hz)
    local headingLength=math.sqrt(hx*hx+hz*hz)
    if headingLength<0.001 then return false end
    hx,hz=hx/headingLength,hz/headingLength
    local checked=0
    -- Three longitudinal slices cover the front, centre and rear of the body
    -- of the complete rectangle while it travels between planner stations.
    for slice=-1,1 do
      local longitudinal=slice*halfLength
      local bodyDistance=distance+longitudinal
      local sample=bodySampleCache[bodyDistance]
      if sample==nil then
        sample=sampleFn(route,progress+bodyDistance) or false
        bodySampleCache[bodyDistance]=sample
      end
      if sample~=false then
        local bodyX=point.x+hx*longitudinal
        local bodyZ=point.z+hz*longitudinal
        local headingAlignment=math.abs(hx*sample.tx+hz*sample.tz)
        local envelope=halfWidth*headingAlignment+margin
        local nx,nz=-sample.tz,sample.tx
        local offset=(bodyX-sample.x)*nx+(bodyZ-sample.z)*nz
        local roadBounds=bodyBoundsCache[bodyDistance]
        if not roadBounds then
          local left,right=boundsAt(sample)
          roadBounds={safe(left,-2.0),safe(right,2.0)}
          bodyBoundsCache[bodyDistance]=roadBounds
        end
        local left,right=roadBounds[1],roadBounds[2]
        if offset<left+envelope or offset>right-envelope then return false end
        checked=checked+1
      end
    end
    return checked>0
  end

  local straightAnchorCount=0
  local previousOffsets={}
  if previousPlan then
    for i=1,n do
      local previous=RacingLine.sample(previousPlan,(i-1)*step+
        math.max(0,safe(previousAdvance,0)))
      previousOffsets[i]=previous and previous.offset or nil
    end
  end
  -- Preserve the previous path strongly on an open straight. The previous
  -- offset is also inserted into each candidate set below, so the optimizer
  -- can actually retain it instead of choosing the nearest coarse grid point.
  local straightOpen=previousPlan~=nil
  if straightOpen then
    for i=1,n do
      local sample=samples[i]
      if math.abs(safe(sample and sample.k))>=0.0012 then
        straightOpen=false
        break
      end
    end
  end
  -- A previous line is a warm start, not a straight-line leash. Keep only
  -- enough temporal weight to avoid visible lateral chatter while allowing
  -- the optimizer to cut small reference-spline kinks.
  local stabilityWeight=straightOpen and 0.08 or 0.22
  local function stabilityCost(index,value)
    local previous=previousOffsets[index]
    if previous==nil then return 0 end
    local delta=value-previous
    return delta*delta*stabilityWeight
  end

  if fixedOffset ~= nil then
    for i=1,n do
      local d=(i-1)*step
      local t=clamp(d/math.max(22.0,safe(fixedTransitionDistance,22.0)),0,1)
      t=t*t*(3.0-2.0*t)
      local desired=initial+(safe(fixedOffset,initial)-initial)*t
      offsets[i]=clamp(desired,bounds[i][1],bounds[i][2])
    end
  else
    -- Dynamic programming over pairs of lateral candidates. Each transition
    -- evaluates the curvature of the real offset path, so the search can
    -- compare outside-in-out lines globally instead of getting trapped by
    -- one-point coordinate-descent minima.
    local candidateSets={}
    candidateSets[1]={clamp(initial,bounds[1][1],bounds[1][2])}
    local function addCandidate(list,value,lo,hi)
      local v=clamp(value,lo,hi)
      for j=1,#list do
        if math.abs(list[j]-v)<0.04 then return end
      end
      list[#list+1]=v
    end
    -- The first full-lap plan has no previousPlan, so the old straightOpen
    -- safeguard never ran. Explicitly anchor its candidate path to the recorded
    -- road centre on geometrically straight sections. This prevents the global
    -- optimiser from inventing lateral S-curves that then become false braking
    -- limits in the full-lap speed profile.
    local straightAnchorAt={}
    if straightAnchor==true then
      for i=1,n do
        local d=(i-1)*step
        local maxRoadCurvature=0
        for _,delta in ipairs({-24.0,-12.0,0.0,12.0,24.0}) do
          local road=sampleFn(route,progress+d+delta)
          maxRoadCurvature=math.max(maxRoadCurvature,
            math.abs(safe(road and road.k)))
        end
        straightAnchorAt[i]=maxRoadCurvature<0.0012
        if straightAnchorAt[i] then straightAnchorCount=straightAnchorCount+1 end
      end
    end

    for i=2,n do
      local lo,hi=bounds[i][1],bounds[i][2]
      local list={}
      local d=(i-1)*step
      if loopPlan==true and i==n then
        -- A full-lap line must meet itself at the start/finish seam.
        addCandidate(list,candidateSets[1][1],lo,hi)
      elseif straightAnchorAt[i] then
        -- Keep the candidate search centred on genuine straights. The separate
        -- post-search chord pass can still shorten a shallow bend when safe.
        addCandidate(list,preferred,lo,hi)
      else
        for c=0,divisions do
          local value=lo+(hi-lo)*c/divisions
          addCandidate(list,value,lo,hi)
        end
        addCandidate(list,preferred,lo,hi)
        -- Keep the exact previous lateral position available. Without this
        -- candidate, temporal cost alone cannot prevent hopping between grid slots.
        local previousOffset=previousOffsets[i]
        if previousOffset~=nil then addCandidate(list,previousOffset,lo,hi) end
        local previous=sampleFn(route,progress+math.max(0,d-step))
        local following=sampleFn(route,progress+d+step)
        local kp=safe(previous and previous.k)
        local kc=safe(samples[i].k)
        local kn=safe(following and following.k,kc)
        local smoothCurvature=(kp+2.0*kc+kn)*0.25
        local curvatureCandidate=clamp(
          preferred+clamp(-smoothCurvature*90.0,-2.8,2.8),lo,hi)
        addCandidate(list,curvatureCandidate,lo,hi)
      end
      candidateSets[i]=list
    end

    local firstLayer={}
    for j=1,#candidateSets[2] do
      local off0=candidateSets[1][1]
      local off1=candidateSets[2][j]
      local pointA=pointAt(samples[1],off0)
      local pointB=pointAt(samples[2],off1)
      local hx,hz=pointB.x-pointA.x,pointB.z-pointA.z
      local mid={x=(pointA.x+pointB.x)*0.5,z=(pointA.z+pointB.z)*0.5}
      if bodyFitsAt(step*0.5,mid,hx,hz) and
         bodyFitsAt(step,pointB,hx,hz) then
        local clearance=math.min(off1-bounds[2][1],bounds[2][2]-off1)
        local cost=(off1-off0)^2*0.12+
          0.00008/math.max(0.12,clearance+0.12)+
          stabilityCost(2,off1)
        firstLayer[#firstLayer+1]={a=1,b=j,cost=cost,prev=nil}
      end
    end
    local layer=firstLayer
    for station=2,n-1 do
      local nextLayer={}
      local bestByPair={}
      for _,node in ipairs(layer) do
        local offA=candidateSets[station-1][node.a]
        local offB=candidateSets[station][node.b]
        local pointA=pointAt(samples[station-1],offA)
        local pointB=pointAt(samples[station],offB)
        for c=1,#candidateSets[station+1] do
          local offC=candidateSets[station+1][c]
          local pointC=pointAt(samples[station+1],offC)
          local abx,abz=pointB.x-pointA.x,pointB.z-pointA.z
          local bcx,bcz=pointC.x-pointB.x,pointC.z-pointB.z
          local midAB={x=(pointA.x+pointB.x)*0.5,z=(pointA.z+pointB.z)*0.5}
          local midBC={x=(pointB.x+pointC.x)*0.5,z=(pointB.z+pointC.z)*0.5}
          local bodyClear=bodyFitsAt((station-1.5)*step,midAB,abx,abz) and
            bodyFitsAt((station-1)*step,pointB,pointC.x-pointA.x,pointC.z-pointA.z) and
            bodyFitsAt((station-0.5)*step,midBC,bcx,bcz) and
            bodyFitsAt(station*step,pointC,bcx,bcz)
          if bodyClear then
          local k=curvature(pointA,pointB,pointC)
          local second=offA-2.0*offB+offC
          local slope=offC-offB
          local clearance=math.min(offC-bounds[station+1][1],
            bounds[station+1][2]-offC)
          local segmentLength=math.sqrt(
            (pointC.x-pointB.x)^2+(pointC.z-pointB.z)^2)
          -- Minimise estimated segment time on the actual candidate path.
          -- Do not penalise curvature merely because it exceeds the noisy
          -- reference spline: the optimized path itself is the speed authority.
          local estimatedCornerSpeed=clamp(
            math.sqrt(lateralGrip/math.max(math.abs(k),0.00045)),8.0,90.0)
          local segmentTime=segmentLength/estimatedCornerSpeed
          -- Integrate squared lateral-load utilisation at race design speed.
          -- Unlike the capped local speed estimate, this remains informative
          -- on fast, shallow bends and favours a long-radius path through
          -- linked corners. The hard swept-body/road-boundary checks remain
          -- authoritative; this term cannot make an unsafe shortcut valid.
          local lateralDemand=lineDesignSpeed*lineDesignSpeed*math.abs(k)
          local loadRatio=lateralDemand/math.max(1.0,lateralGrip)
          local lateralLoadCost=math.min(4.0,loadRatio*loadRatio)*segmentLength
          local extraLength=math.max(0,segmentLength-step)
          -- A small local bend should not be followed just because the
          -- reference spline wiggles. Make sustained radius improvement
          -- materially cheaper than tracing those tiny direction changes.
          -- Road/body clearance remains a hard constraint in bodyFitsAt().
          local cost=node.cost+segmentTime*14.0+lateralLoadCost+
            k*k*2500.0+second*second*0.65+slope*slope*0.12+
            extraLength*0.20+
            0.00008/math.max(0.12,clearance+0.12)+
            stabilityCost(station+1,offC)
          local key=node.b*100+c
          local existing=bestByPair[key]
          if not existing or cost<existing.cost then
            local nextNode={a=node.b,b=c,cost=cost,prev=node}
            bestByPair[key]=nextNode
          end
          end
        end
      end
      for _,node in pairs(bestByPair) do nextLayer[#nextLayer+1]=node end
      layer=nextLayer
      if #layer==0 then return nil, "NO_PATH",station*step end
    end

    local best=nil
    for _,node in ipairs(layer) do
      if not best or node.cost<best.cost then best=node end
    end
    if not best then return nil, "NO_PATH",length end
    local node,station=best,n
    while node and station>=2 do
      offsets[station]=candidateSets[station][node.b]
      offsets[station-1]=candidateSets[station-1][node.a]
      node=node.prev
      station=station-1
    end
    offsets[1]=candidateSets[1][1]
  end

  -- Relax the selected lateral path before deriving curvature. The
  -- optimizer's discrete candidates can otherwise leave small offset kinks
  -- that force the steering and speed planners to react to planner noise.
  -- Every relaxed pass is accepted only if the complete swept body remains
  -- inside the measured road corridor.
  local function relaxedOffsets(source)
    local result={}
    if loopPlan==true then
      local unique=n-1
      for i=1,unique do
        local previous=i==1 and unique or i-1
        local following=i==unique and 1 or i+1
        local desired=source[previous]*0.22+
          source[i]*0.56+source[following]*0.22
        result[i]=clamp(desired,bounds[i][1],bounds[i][2])
      end
      result[n]=result[1]
    else
      result[1]=source[1]
      result[n]=source[n]
      for i=2,n-1 do
        local desired=source[i-1]*0.22+
          source[i]*0.56+source[i+1]*0.22
        result[i]=clamp(desired,bounds[i][1],bounds[i][2])
      end
    end
    return result
  end
  local function relaxedPathFits(candidateOffsets)
    local candidatePoints={}
    for i=1,n do
      candidatePoints[i]=pointAt(samples[i],candidateOffsets[i])
    end
    for i=1,n-1 do
      local a,b=candidatePoints[i],candidatePoints[i+1]
      local hx,hz=b.x-a.x,b.z-a.z
      local mid={x=(a.x+b.x)*0.5,z=(a.z+b.z)*0.5}
      if not bodyFitsAt((i-0.5)*step,mid,hx,hz) or
         not bodyFitsAt(i*step,b,hx,hz) then
        return false
      end
    end
    return true
  end
  -- Repeatedly relax small lateral kinks into a longer-radius chord. Each
  -- pass is still checked against the complete swept vehicle footprint;
  -- stop immediately when another smoothing step would leave the road.
  local smoothingPasses=5
  for _=1,smoothingPasses do
    local candidate=relaxedOffsets(offsets)
    if relaxedPathFits(candidate) then
      offsets=candidate
    else
      break
    end
  end

  local chordShortcutCount=0
  local chordShortcutMaxLength=0
  if fixedOffset==nil then
    local function linePoint(index)
      return pointAt(samples[index],offsets[index])
    end
    local function directionAngle(ax,az,bx,bz)
      local al=math.sqrt(ax*ax+az*az)
      local bl=math.sqrt(bx*bx+bz*bz)
      if al<0.05 or bl<0.05 then return math.pi end
      ax,az=ax/al,az/al
      bx,bz=bx/bl,bz/bl
      return math.abs(math.atan2(ax*bz-az*bx,ax*bx+az*bz))
    end
    local function chordFits(first,last,a,b)
      local dx,dz=b.x-a.x,b.z-a.z
      local span=(last-first)*step
      local chordLength=math.sqrt(dx*dx+dz*dz)
      if chordLength<step*1.5 then return false end

      local startReference
      if first>1 then
        local previousPoint=linePoint(first-1)
        startReference={x=a.x-previousPoint.x,z=a.z-previousPoint.z}
      elseif loopPlan==true then
        local previousPoint=linePoint(n-1)
        startReference={x=a.x-previousPoint.x,z=a.z-previousPoint.z}
      else
        local nextPoint=linePoint(first+1)
        startReference={x=nextPoint.x-a.x,z=nextPoint.z-a.z}
      end
      local endReference
      if last<n then
        local nextPoint=linePoint(last+1)
        endReference={x=nextPoint.x-b.x,z=nextPoint.z-b.z}
      elseif loopPlan==true then
        local nextPoint=linePoint(n)
        endReference={x=nextPoint.x-b.x,z=nextPoint.z-b.z}
      else
        local previousPoint=linePoint(last-1)
        endReference={x=b.x-previousPoint.x,z=b.z-previousPoint.z}
      end
      if directionAngle(dx,dz,startReference.x,startReference.z)>0.22 or
         directionAngle(dx,dz,endReference.x,endReference.z)>0.22 then
        return false
      end

      local checkStep=math.min(2.0,step*0.25)
      local distance=0.0
      while distance<=span+0.001 do
        local t=clamp(distance/math.max(0.001,span),0,1)
        local point={x=a.x+dx*t,z=a.z+dz*t}
        if not bodyFitsAt((first-1)*step+distance,point,dx,dz) then
          return false
        end
        distance=distance+checkStep
      end
      return true
    end

    -- Fixed endpoints prevent a closed route from collapsing inward. The
    -- shortcut length is bounded; adjacent segments are joined only when their
    -- heading change is small and the complete swept car remains on the road.
    local last=loopPlan==true and n-1 or n
    local index=1
    while index<last-1 do
      local selected=nil
      local finish=math.min(last,index+12)
      local startPoint=linePoint(index)
      for j=finish,index+2,-1 do
        if chordFits(index,j,startPoint,linePoint(j)) then
          selected=j
          break
        end
      end
      if selected then
        local endPoint=linePoint(selected)
        local dx,dz=endPoint.x-startPoint.x,endPoint.z-startPoint.z
        local span=selected-index
        local valid=true
        local replacements={}
        for k=index+1,selected-1 do
          local t=(k-index)/span
          local x=startPoint.x+dx*t
          local z=startPoint.z+dz*t
          local sample=samples[k]
          local nx,nz=-sample.tz,sample.tx
          local value=(x-sample.x)*nx+(z-sample.z)*nz
          if value<bounds[k][1]-0.02 or value>bounds[k][2]+0.02 then
            valid=false
            break
          end
          replacements[k]=clamp(value,bounds[k][1],bounds[k][2])
        end
        if valid then
          for k,value in pairs(replacements) do offsets[k]=value end
          chordShortcutCount=chordShortcutCount+1
          chordShortcutMaxLength=math.max(chordShortcutMaxLength,span*step)
          index=selected
        else
          index=index+1
        end
      else
        index=index+1
      end
    end
  end

  local points = {}
  for i = 1, n do
    points[i] = pointAt(samples[i], offsets[i])
  end
  -- Fixed pass/yield/return corridors bypass the dynamic-programming search,
  -- but they are held to the same full-body swept-path test.
  if fixedOffset ~= nil then
    for i=1,n-1 do
      local a,b=points[i],points[i+1]
      local hx,hz=b.x-a.x,b.z-a.z
      local mid={x=(a.x+b.x)*0.5,z=(a.z+b.z)*0.5}
      if not bodyFitsAt((i-0.5)*step,mid,hx,hz) or
         not bodyFitsAt(i*step,b,hx,hz) then
        return nil,"NO_PATH",i*step
      end
    end
  end

  -- Convert the selected stations into a C1-continuous Hermite path. The
  -- steering target and the speed envelope will both read this same curve,
  -- rather than independently reacting to each straight segment's corner.
  -- Validate the complete interpolated curve against the oriented car body;
  -- reduce tangent strength if interpolation would leave the road. The
  -- already-validated piecewise-linear path remains the final safe fallback.
  local tangents=nil
  local acceptedTension=0
  for _,tension in ipairs({1.0,0.75,0.5,0.25}) do
    local candidate=splineTangents(points,step,loopPlan==true,tension)
    local fits=true
    for i=1,n-1 do
      for _,t in ipairs({0.0,0.2,0.4,0.6,0.8,1.0}) do
        local distance=((i-1)+t)*step
        local curve=evaluateSpline(points,candidate,step,distance)
        if not bodyFitsAt(distance,{x=curve.x,z=curve.z},curve.dx,curve.dz) then
          fits=false
          break
        end
      end
      if not fits then break end
    end
    if fits then
      tangents=candidate
      acceptedTension=tension
      break
    end
  end

  local curvatures = {}
  for i=1,n do
    if tangents then
      curvatures[i]=evaluateSpline(points,tangents,step,(i-1)*step).k
    elseif i>1 and i<n then
      curvatures[i]=curvature(points[i-1],points[i],points[i+1])
    end
  end
  if not tangents then
    curvatures[1]=curvatures[2] or 0
    curvatures[n]=curvatures[n-1] or 0
  elseif loopPlan==true then
    local seam=(safe(curvatures[1])+safe(curvatures[n]))*0.5
    curvatures[1],curvatures[n]=seam,seam
  end

  -- Classify connected road features over the whole lookahead window. An
  -- S-section is detected as a sign reversal, not as two unrelated corners.
  local feature={}
  for i=1,n do
    local k=safe(curvatures[i])
    local kind=math.abs(k)>=0.12 and "HAIRPIN" or
      (math.abs(k)<0.0012 and "STRAIGHT" or
      (math.abs(k)<0.025 and "FAST_BEND" or "CORNER"))
    feature[i]=kind
  end
  for i=2,n-1 do
    local a,bk=curvatures[i-1] or 0,curvatures[i+1] or 0
    if a*bk< -0.00004 and math.abs(a)>0.001 and math.abs(bk)>0.001 then
      feature[i]="S_BEND"
    end
  end

  return {
    points = points,
    tangents = tangents,
    splineTension = acceptedTension,
    curvature = curvatures,
    feature = feature,
    spacing = step,
    count = n,
    horizon = (n - 1) * step,
    fixed = fixedOffset ~= nil,
    loop = loopPlan == true,
    loopDistance = loopPlan == true and length or nil,
    blockedDistance = blockedDistance,
    straightAnchorCount = straightAnchorCount or 0,
    chordShortcutCount = chordShortcutCount or 0,
    chordShortcutMaxLength = chordShortcutMaxLength or 0,
    lineDesignSpeed = lineDesignSpeed
  }
end

-- Build a complete-lap speed envelope from the curvature of the exact
-- racing path that the steering controller follows. The backward pass carries
-- each corner's braking constraint upstream instead of reacting independently
-- to every small local bend.
function RacingLine.buildSpeedProfile(plan,lateralGrip,brakeAccel,maxSpeed)
  if not plan or not plan.curvature or not plan.count or plan.count<2 then
    return nil
  end
  local loop=plan.loop==true
  local count=loop and plan.count-1 or plan.count
  if count<2 then return nil end
  local spacing=math.max(0.1,safe(plan.spacing,6.0))
  local totalGrip=clamp(safe(lateralGrip,12.0),5.0,20.0)
  local lateralLimit=totalGrip*0.95
  local braking=clamp(safe(brakeAccel,8.5),3.5,22.0)
  local top=clamp(safe(maxSpeed,90.0),20.0,100.0)
  local profile={
    speed={},curvature={},rawCurvature={},section={},localCurveSpeed={},
    limitSourceIndex={},
    count=count,spacing=spacing,loop=loop,
    loopDistance=loop and safe(plan.loopDistance,plan.horizon) or nil,
    horizon=safe(plan.horizon),grip=totalGrip,braking=braking
  }

  -- Classify the road from a multi-sample curvature window, not from one
  -- spline sample. Isolated curvature spikes and tiny recorded-node wiggles
  -- must not turn a straight into a braking zone.
  local function sampleIndex(index)
    if loop then return ((index-1)%count)+1 end
    return clamp(index,1,count)
  end
  local smooth={}
  for i=1,count do
    local weighted,weightSum,votes=0,0,0
    for delta=-2,2 do
      local j=sampleIndex(i+delta)
      local magnitude=math.abs(safe(plan.curvature[j]))
      local weight=3-math.abs(delta)
      weighted=weighted+magnitude*weight
      weightSum=weightSum+weight
      if magnitude>=0.0022 then votes=votes+1 end
    end
    smooth[i]=weighted/math.max(1,weightSum)
    local isCorner=(votes>=2 and smooth[i]>=0.0018) or smooth[i]>=0.0045
    local k=isCorner and smooth[i] or 0
    profile.rawCurvature[i]=math.abs(safe(plan.curvature[i]))
    profile.curvature[i]=k
    profile.section[i]=isCorner and "CORNER" or "STRAIGHT"
    local curveSpeed=k>0 and math.sqrt(lateralLimit/k) or top
    profile.localCurveSpeed[i]=math.min(top,curveSpeed)
    profile.speed[i]=profile.localCurveSpeed[i]
    profile.limitSourceIndex[i]=i
  end

  -- Braking is propagated backward from the actual corner speed limit.
  -- Acceleration is not part of this speed ceiling: the throttle controller
  -- requests full power below the ceiling and the car's physics determines
  -- the actual acceleration rate.
  local function availableBrake(index)
    local speed=profile.speed[index]
    local lateralDemand=speed*speed*profile.curvature[index]
    local remaining=math.sqrt(math.max(0,
      totalGrip*totalGrip-lateralDemand*lateralDemand))
    return math.max(1.0,math.min(braking,remaining))
  end
  local function backwardPass()
    local largestChange=0
    if loop then
      for i=count,1,-1 do
        local nextIndex=i==count and 1 or i+1
        local allowed=math.sqrt(profile.speed[nextIndex]^2+
          2.0*availableBrake(i)*spacing)
        if allowed<profile.speed[i] then
          largestChange=math.max(largestChange,profile.speed[i]-allowed)
          profile.speed[i]=allowed
          profile.limitSourceIndex[i]=profile.limitSourceIndex[nextIndex] or nextIndex
        end
      end
    else
      for i=count-1,1,-1 do
        local allowed=math.sqrt(profile.speed[i+1]^2+
          2.0*availableBrake(i)*spacing)
        if allowed<profile.speed[i] then
          largestChange=math.max(largestChange,profile.speed[i]-allowed)
          profile.speed[i]=allowed
          profile.limitSourceIndex[i]=profile.limitSourceIndex[i+1] or i+1
        end
      end
    end
    return largestChange
  end
  -- Do not impose an artificial acceleration ramp on the target speed.
  -- The vehicle physics already limits how quickly full throttle can raise
  -- actual speed. This profile is a ceiling: propagate only future braking
  -- constraints upstream, then let the throttle controller accelerate freely
  -- as soon as the corner-speed limit rises on exit.
  if loop then
    for _=1,12 do
      if backwardPass()<0.02 then break end
    end
  else
    backwardPass()
  end

  local lapTime=0
  local segmentCount=loop and count or count-1
  for i=1,segmentCount do
    local nextIndex=i==count and 1 or i+1
    local averageSpeed=math.max(1.0,
      (profile.speed[i]+profile.speed[nextIndex])*0.5)
    lapTime=lapTime+spacing/averageSpeed
  end
  profile.estimatedLapTime=lapTime
  return profile
end

function RacingLine.sampleSpeed(profile,distance)
  if not profile or not profile.speed or profile.count<2 then return nil end
  distance=safe(distance)
  if profile.loop then
    local total=math.max(1e-6,safe(profile.loopDistance,profile.horizon))
    distance=((distance%total)+total)%total
  elseif distance<0 or distance>profile.horizon then
    return nil
  end
  local position=distance/profile.spacing
  local base=math.floor(position)
  local t=position-base
  local index=base+1
  local nextIndex=index+1
  if profile.loop then
    index=((index-1)%profile.count)+1
    nextIndex=(index%profile.count)+1
  else
    index=clamp(index,1,profile.count)
    nextIndex=math.min(profile.count,index+1)
  end
  local a,b=profile.speed[index],profile.speed[nextIndex]
  local ka,kb=profile.curvature[index],profile.curvature[nextIndex]
  local sourceIndex=a<=b and profile.limitSourceIndex[index] or
    profile.limitSourceIndex[nextIndex]
  sourceIndex=clamp(sourceIndex or index,1,profile.count)
  local sourcePosition=(sourceIndex-1)*profile.spacing
  local limitDistance
  if profile.loop then
    limitDistance=(sourcePosition-distance)%math.max(1e-6,
      safe(profile.loopDistance,profile.horizon))
  else
    limitDistance=math.max(0,sourcePosition-distance)
  end
  return a+(b-a)*t,ka+(kb-ka)*t,index,
    profile.section[index],profile.localCurveSpeed[index]+
      (profile.localCurveSpeed[nextIndex]-profile.localCurveSpeed[index])*t,
    limitDistance,profile.curvature[sourceIndex],
    profile.localCurveSpeed[sourceIndex],sourceIndex
end

function RacingLine.sample(plan, distance)
  if not plan or not plan.points or plan.count < 2 then return nil end
  distance=safe(distance)
  if plan.loop==true then
    local total=math.max(1e-6,safe(plan.loopDistance,plan.horizon))
    distance=((distance%total)+total)%total
  elseif distance<0 or distance>plan.horizon then
    return nil
  end
  local usableDistance=plan.blockedDistance and
    math.max(0,plan.blockedDistance-10.0) or distance
  usableDistance=clamp(usableDistance,0,plan.horizon)
  if plan.tangents then
    local curve=evaluateSpline(plan.points,plan.tangents,plan.spacing,usableDistance)
    return {x=curve.x,z=curve.z,offset=curve.offset,k=curve.k}
  end
  local position = clamp(usableDistance / plan.spacing, 0, plan.count - 1)
  local index = math.floor(position) + 1
  local nextIndex = math.min(plan.count, index + 1)
  local t = position - math.floor(position)
  local a, b = plan.points[index], plan.points[nextIndex]
  local ca = plan.curvature[index] or 0
  local cb = plan.curvature[nextIndex] or ca
  return {
    x = a.x + (b.x - a.x) * t,
    z = a.z + (b.z - a.z) * t,
    offset = a.offset + (b.offset - a.offset) * t,
    k = ca + (cb - ca) * t
  }
end

return RacingLine