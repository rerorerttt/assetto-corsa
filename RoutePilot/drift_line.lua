-- RoutePilot/drift_line.lua
-- Dedicated trajectory optimizer used only by drift_controller.lua.
-- Builds a broad outside-in-out arc through sustained corners while keeping
-- the complete vehicle footprint inside the recorded road boundaries.
local DriftLine = {}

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
function DriftLine.plan(route, sampleFn, progress, car, boundsAt, startOffset, baseOffset,
    fixedOffset, horizon, spacing, previousPlan, previousAdvance,
    fixedTransitionDistance,lateralAccelLimit)
  if not route or not progress or not boundsAt then return nil end
  local size = car and car.aabbSize
  local halfWidth = math.max(0.75, safe(size and size.x, 2.0) * 0.5)
  local halfLength = math.max(1.5, safe(size and size.z, 4.5) * 0.5)
  local margin = 0.22
  local lateralGrip=clamp(safe(lateralAccelLimit,10.0),6.0,20.0)
  local step = math.max(2.5, spacing or 7.5)
  local length = math.min(135.0, math.max(35.0, horizon or 95.0))
  local count = math.floor(length / step) + 1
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
    -- Reserve the body's lateral footprint at the maximum commanded
    -- drift attitude as well as the path's own cornering angle. The old
    -- envelope only followed the velocity-path tangent and underestimated
    -- the swept body width during a sustained sideways slide.
    local totalBodyAngle=math.min(math.pi*0.5,angle+0.68)
    local bodyEnvelope = halfWidth * math.abs(math.cos(totalBodyAngle)) +
      halfLength * math.abs(math.sin(totalBodyAngle)) + margin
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
        local headingAlignment=clamp(math.abs(hx*sample.tx+hz*sample.tz),0,1)
        local pathAngle=math.acos(headingAlignment)
        local totalBodyAngle=math.min(math.pi*0.5,pathAngle+0.68)
        local envelope=halfWidth*math.cos(totalBodyAngle)+
          halfLength*math.sin(totalBodyAngle)+margin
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

  local previousOffsets={}
  if previousPlan then
    for i=1,n do
      local previous=DriftLine.sample(previousPlan,(i-1)*step+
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
    -- Build a deliberate outside-in-out line for every sustained corner.
    -- Positive route curvature is a left turn: start on the right/outside,
    -- move to the left/inside at the apex, then unwind to the outside.
    -- The profile is geometric (route distance), not time-based.
    local cornerProfiles={}
    local i=1
    while i<=n do
      local k=safe(samples[i] and samples[i].k)
      if math.abs(k)<0.00065 then
        i=i+1
      else
        local sign=k>0 and 1 or -1
        local first,last=i,i
        local peak=math.abs(k)
        while last<n do
          local nextK=safe(samples[last+1] and samples[last+1].k)
          if nextK*sign<=0.00065 then break end
          last=last+1
          peak=math.max(peak,math.abs(nextK))
        end
        if last-first+1>=3 then
          local apex=first
          local apexCurvature=0
          for j=first,last do
            local magnitude=math.abs(safe(samples[j] and samples[j].k))
            if magnitude>apexCurvature then
              apex,apexCurvature=j,magnitude
            end
          end
          -- Set up before turn-in and unwind after the curvature run.
          cornerProfiles[#cornerProfiles+1]={
            first=math.max(2,first-2),
            apex=apex,
            last=math.min(n,last+2),
            sign=sign,
            peak=math.max(peak,apexCurvature)
          }
        end
        i=last+1
      end
    end
    local desiredOffsets={}
    local function smooth5(t)
      t=clamp(t,0,1)
      return t*t*t*(t*(t*6-15)+10)
    end
    for station=2,n do
      local lo,hi=bounds[station][1],bounds[station][2]
      -- Sweep from one full-body-safe road edge to the other. This is a
      -- distance-domain, piecewise quintic transition, not a sine weave:
      -- the car reaches the edge, holds its side, then makes one broad,
      -- continuously accelerating/decelerating cross-road transfer.
      local roadDistance=progress+(station-1)*step
      local sweepPeriod=240.0
      local sweepHalf=sweepPeriod*0.5
      local phase=roadDistance%sweepPeriod
      local sweepT
      if phase<=sweepHalf then
        sweepT=smooth5(phase/sweepHalf)
      else
        sweepT=1.0-smooth5((phase-sweepHalf)/sweepHalf)
      end
      local desired=lo+(hi-lo)*sweepT

      -- In a sustained corner, replace the straight sweep with one broad
      -- outside -> inside -> outside arc. Blend its ends over several
      -- stations so entering/exiting a corner cannot create a target jump.
      for _,corner in ipairs(cornerProfiles) do
        if station>=corner.first-3 and station<=corner.last+3 then
          local cornerStart=math.max(2,corner.first)
          local cornerEnd=math.min(n,corner.last)
          local apex=clamp(corner.apex,cornerStart,cornerEnd)
          local phaseAngle
          if station<=apex then
            phaseAngle=math.pi*(station-cornerStart)/
              math.max(1,apex-cornerStart)
          else
            phaseAngle=math.pi+math.pi*(station-apex)/
              math.max(1,cornerEnd-apex)
          end
          local profileWidth=math.min(
            bounds[cornerStart][2]-bounds[cornerStart][1],
            bounds[apex][2]-bounds[apex][1],
            bounds[cornerEnd][2]-bounds[cornerEnd][1])
          local half=math.max(0,profileWidth)*0.46
          local arcTarget=preferred-corner.sign*half*math.cos(phaseAngle)
          local enter=smooth5((station-(cornerStart-3))/3.0)
          local leave=1.0-smooth5((station-cornerEnd)/3.0)
          local blend=math.min(enter,leave)
          desired=desired+(arcTarget-desired)*blend
          break
        end
      end
      desiredOffsets[station]=clamp(desired,lo,hi)
    end

    for i=2,n do
      local lo,hi=bounds[i][1],bounds[i][2]
      local list={}
      local d=(i-1)*step
      for c=0,6 do
        local value=lo+(hi-lo)*c/6
        addCandidate(list,value,lo,hi)
      end
      addCandidate(list,preferred,lo,hi)
      addCandidate(list,desiredOffsets[i],lo,hi)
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
        local cost=(off1-off0)^2*0.02+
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
          local reference=math.abs(safe(samples[station].k))
          -- Drift path may deliberately carry more curvature than the
          -- reference spline while transitioning across the road. Keep a
          -- curvature penalty, but do not let it overpower the explicit
          -- outside-in-out target.
          local excess=math.max(0,math.abs(k)-math.max(reference*1.05,0.003))
          local second=offA-2.0*offB+offC
          local slope=offC-offB
          local clearance=math.min(offC-bounds[station+1][1],
            bounds[station+1][2]-offC)
          local segmentLength=math.sqrt(
            (pointC.x-pointB.x)^2+(pointC.z-pointB.z)^2)
          local estimatedCornerSpeed=clamp(
            math.sqrt(lateralGrip/math.max(math.abs(k),0.0008)),8.0,90.0)
          local segmentTime=segmentLength/estimatedCornerSpeed
          local extraLength=math.max(0,segmentLength-step)
          local desiredOffset=safe(desiredOffsets[station+1],preferred)
          local lineError=offC-desiredOffset
          local lineWeight=120.0
          local cost=node.cost+segmentTime*8.0+k*k*45.0+
            excess*excess*12000.0+second*second*0.18+
            slope*slope*0.075+extraLength*0.35+
            lineError*lineError*lineWeight+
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
  local curvatures = {}
  for i = 2, n - 1 do
    curvatures[i] = curvature(points[i - 1], points[i], points[i + 1])
  end
  curvatures[1] = curvatures[2] or 0
  curvatures[n] = curvatures[n - 1] or 0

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
    curvature = curvatures,
    feature = feature,
    spacing = step,
    count = n,
    horizon = (n - 1) * step,
    fixed = fixedOffset ~= nil,
    blockedDistance = blockedDistance
  }
end

function DriftLine.sample(plan, distance)
  if not plan or not plan.points or plan.count < 2 then return nil end
  distance=safe(distance)
  if distance<0 or distance>plan.horizon then return nil end
  local usableDistance=plan.blockedDistance and
    math.max(0,plan.blockedDistance-10.0) or distance
  local position=clamp(usableDistance/plan.spacing,0,plan.count-1)
  local index=math.min(plan.count-1,math.floor(position)+1)
  local t=position>=plan.count-1 and 1.0 or
    clamp(position-math.floor(position),0,1)
  local p0=plan.points[math.max(1,index-1)]
  local p1=plan.points[index]
  local p2=plan.points[index+1]
  local p3=plan.points[math.min(plan.count,index+2)]

  -- Cubic Hermite interpolation keeps position and tangent continuous between
  -- planner stations. Linear interpolation turned every 7.5 m segment into
  -- a small steering corner, even when the AI spline itself was smooth.
  local function hermite(v0,v1,m0,m1,u)
    local u2,u3=u*u,u*u*u
    local value=(2*u3-3*u2+1)*v0+(u3-2*u2+u)*m0+
      (-2*u3+3*u2)*v1+(u3-u2)*m1
    local first=(6*u2-6*u)*v0+(3*u2-4*u+1)*m0+
      (-6*u2+6*u)*v1+(3*u2-2*u)*m1
    local second=(12*u-6)*v0+(6*u-4)*m0+
      (-12*u+6)*v1+(6*u-2)*m1
    return value,first,second
  end
  local function tangentBefore(field)
    if index<=1 then return p2[field]-p1[field] end
    return (p2[field]-p0[field])*0.5
  end
  local function tangentAfter(field)
    if index>=plan.count-1 then return p2[field]-p1[field] end
    return (p3[field]-p1[field])*0.5
  end
  local x,dx,ddx=hermite(p1.x,p2.x,
    tangentBefore("x"),tangentAfter("x"),t)
  local z,dz,ddz=hermite(p1.z,p2.z,
    tangentBefore("z"),tangentAfter("z"),t)
  local offset=hermite(p1.offset,p2.offset,
    tangentBefore("offset"),tangentAfter("offset"),t)
  local speedSq=dx*dx+dz*dz
  local curvature=0
  if speedSq>1e-8 then
    curvature=(dx*ddz-dz*ddx)/(speedSq*math.sqrt(speedSq))
  end
  local tangentLength=math.sqrt(math.max(1e-12,speedSq))
  return {
    x=x,z=z,offset=offset,k=curvature,
    tx=dx/tangentLength,tz=dz/tangentLength
  }
end

return DriftLine