-- RoutePilot/route_geometry.lua
-- Shared arc-length geometry for the recorded Catmull-Rom route.
local Geometry = {}
local function clamp(v, a, b) return math.max(a, math.min(b, v)) end
local function normalize(x, z)
  local l = math.sqrt(x*x + z*z)
  if l < 1e-8 then return 0, 1 end
  return x/l, z/l
end
local function angle(ax, az, bx, bz)
  return math.atan2(ax*bz-az*bx, ax*bx+az*bz)
end
local function wrap(s, total)
  if total <= 0 then return 0 end
  return ((s % total) + total) % total
end
local function catmull(a,b,c,d,u)
  local u2,u3=u*u,u*u*u
  return 0.5*((2*b)+(-a+c)*u+(2*a-5*b+4*c-d)*u2+(-a+3*b-3*c+d)*u3)
end
local function derivative(a,b,c,d,u)
  local u2=u*u
  return 0.5*((-a+c)+2*(2*a-5*b+4*c-d)*u+3*(-a+3*b-3*c+d)*u2)
end
function Geometry.build(nodes, loopRoute, subdivisions)
  local count=#nodes
  if count < 2 then return nil end
  -- closeLoopGap() preserves the Stable duplicate endpoint in the source
  -- arrays. Treat that final point as an alias of node 1 while constructing
  -- periodic geometry, so Catmull–Rom does not invent a zero-chord loop
  -- segment between two copies of the same location.
  if loopRoute and count>3 then
    local first,last=nodes[1],nodes[count]
    local dx,dz=first.x-last.x,first.z-last.z
    if dx*dx+dz*dz<0.0064 then count=count-1 end
  end
  local steps=math.max(8, math.floor(subdivisions or 16))
  local function nodeAt(i)
    if loopRoute then return nodes[((i-1)%count)+1] end
    return nodes[clamp(i,1,count)]
  end
  local samples={}
  local function append(x,y,z,tx,tz,seg,t)
    local prev=samples[#samples]
    if prev and (x-prev.x)^2+(z-prev.z)^2<=1e-10 then return end
    tx,tz=normalize(tx,tz)
    samples[#samples+1]={x=x,y=y,z=z,tx=tx,tz=tz,seg=seg,t=t,s=0,k=0}
  end
  -- All seams use the same single Catmull-Rom route geometry. No
  -- synthetic connector or transition curve is layered over the route.
  local segCount=loopRoute and count or count-1
  for seg=1,segCount do
    local p0,p1,p2,p3=nodeAt(seg-1),nodeAt(seg),nodeAt(seg+1),nodeAt(seg+2)
    for j=0,steps do
      if seg==1 and j==0 or j>0 then
        local u=j/steps
        local x=catmull(p0.x,p1.x,p2.x,p3.x,u)
        local z=catmull(p0.z,p1.z,p2.z,p3.z,u)
        local y=catmull(p0.y,p1.y,p2.y,p3.y,u)
        local tx=derivative(p0.x,p1.x,p2.x,p3.x,u)
        local tz=derivative(p0.z,p1.z,p2.z,p3.z,u)
        append(x,y,z,tx,tz,seg,u)
      end
    end
  end
  if #samples<2 then return nil end
  if loopRoute then
    -- Both ends of the periodic Catmull-Rom route are the same geometric
    -- point and tangent. Assign them explicitly to avoid a microscopic seam
    -- caused by floating-point evaluation of the final spline endpoint.
    local first,last=samples[1],samples[#samples]
    last.x,last.y,last.z=first.x,first.y,first.z
    last.tx,last.tz=first.tx,first.tz
  end
  local total=0
  for i=1,#samples do
    if i>1 then
      local a,b=samples[i-1],samples[i]
      total=total+math.sqrt((b.x-a.x)^2+(b.z-a.z)^2)
    end
    samples[i].s=total
  end
  if loopRoute then
    local a,b=samples[#samples],samples[1]
    local closing=math.sqrt((b.x-a.x)^2+(b.z-a.z)^2)
    if closing>1e-5 then
      total=total+closing
      samples[#samples+1]={x=b.x,y=b.y,z=b.z,tx=b.tx,tz=b.tz,seg=1,t=0,s=total,k=0}
    end
  end
  if total<1 then return nil end
  if loopRoute then
    for i=1,#samples-1 do
      local prev=i==1 and samples[#samples-1] or samples[i-1]
      local nxt=samples[i+1]
      local prevS=i==1 and (prev.s-total) or prev.s
      local ds=nxt.s-prevS
      if ds>1e-5 then
        samples[i].k=angle(prev.tx,prev.tz,nxt.tx,nxt.tz)/ds
      end
    end
    samples[#samples].k=samples[1].k
  else
    for i=1,#samples do
      local prev=samples[math.max(1,i-1)]
      local nxt=samples[math.min(#samples,i+1)]
      local ds=nxt.s-prev.s
      if ds>1e-5 then
        samples[i].k=angle(prev.tx,prev.tz,nxt.tx,nxt.tz)/ds
      end
    end
  end
  return {samples=samples,total=total,loop=loopRoute==true,nodeCount=count,
    steps=steps}
end
function Geometry.sample(route, distance)
  if not route then return nil end
  local total=route.total
  local s=route.loop and wrap(distance,total) or clamp(distance,0,total)
  local a,b=route.samples[1],route.samples[#route.samples]
  local lo,hi=1,#route.samples
  while lo<=hi do
    local mid=math.floor((lo+hi)*0.5)
    if route.samples[mid].s<=s then lo=mid+1 else hi=mid-1 end
  end
  local i=clamp(hi,1,#route.samples-1)
  a,b=route.samples[i],route.samples[i+1]
  local span=math.max(1e-8,b.s-a.s)
  local t=clamp((s-a.s)/span,0,1)
  local tx,tz=normalize(a.tx+(b.tx-a.tx)*t,a.tz+(b.tz-a.tz)*t)
  local seg,segT
  if a.seg==b.seg then
    seg,segT=a.seg,a.t+(b.t-a.t)*t
  elseif b.seg==a.seg+1 then
    -- The edge crosses a node boundary: a is the previous segment's t=1
    -- sample, while b is the next segment's first interior sample.
    seg,segT=b.seg,b.t*t
  elseif route.loop and a.seg==route.nodeCount and b.seg==1 then
    seg,segT=1,b.t*t
  else
    seg,segT=b.seg,b.t
  end
  return {
    x=a.x+(b.x-a.x)*t,y=a.y+(b.y-a.y)*t,z=a.z+(b.z-a.z)*t,
    tx=tx,tz=tz,k=a.k+(b.k-a.k)*t,
    s=s,seg=seg,t=segT
  }
end
function Geometry.distanceAt(route, segment, parameter)
  if not route or not segment then return nil end
  local samples=route.samples
  local u=clamp(parameter or 0,0,1)
  local lo,hi=1,#samples
  while lo<hi do
    local mid=math.floor((lo+hi)*0.5)
    local sample=samples[mid]
    if sample.seg<segment or (sample.seg==segment and sample.t<u) then
      lo=mid+1
    else
      hi=mid
    end
  end
  local after=samples[lo]
  if not after or after.seg~=segment then after=nil end
  local previous=samples[math.max(1,lo-1)]
  local before=previous and previous.seg==segment and previous or nil
  if after and math.abs(after.t-u)<1e-8 then before=after end
  if not before then
    if after and previous and previous.seg==segment-1 then
      local span=math.max(1e-8,after.t)
      local t=clamp(u/span,0,1)
      return previous.s+(after.s-previous.s)*t
    end
    return after and after.s or nil
  end
  if not after then return before.s end
  local span=after.t-before.t
  local t=span>1e-8 and clamp((u-before.t)/span,0,1) or 0
  return before.s+(after.s-before.s)*t
end
function Geometry.project(route, position, hintS, heading, speed, dt, locked)
  if not route then return nil end
  local samples,total=route.samples,route.total
  local best,bestScore=nil,math.huge
  local maxForward=math.max(12,(speed or 0)*(dt or 0)*4+6)
  local back=3.5
  local function scanEdge(i)
    if i<1 or i>=#samples then return end
    local a,b=samples[i],samples[i+1]
    local vx,vz=b.x-a.x,b.z-a.z
    local lenSq=vx*vx+vz*vz
    if lenSq<=1e-10 then return end
    local t=clamp(((position.x-a.x)*vx+(position.z-a.z)*vz)/lenSq,0,1)
    local px,pz=a.x+vx*t,a.z+vz*t
    local dx,dz=position.x-px,position.z-pz
    local dSq=dx*dx+dz*dz
    local s=a.s+(b.s-a.s)*t
    local delta=0
    if locked and hintS~=nil then
      delta=s-hintS
      if route.loop then
        if delta>total*0.5 then delta=delta-total end
        if delta< -total*0.5 then delta=delta+total end
      end
      if delta < -back or delta > maxForward then return end
    end
    local tx,tz=normalize(a.tx+(b.tx-a.tx)*t,a.tz+(b.tz-a.tz)*t)
    local score=dSq
    if heading then
      local hx,hz=normalize(heading.x,heading.z)
      local alignment=hx*tx+hz*tz
      score=score+2.0*(1-alignment)*(1-alignment)
    end
    if score<bestScore then
      bestScore=score
      local seg,segT
      if a.seg==b.seg then
        seg,segT=a.seg,a.t+(b.t-a.t)*t
      elseif b.seg==a.seg+1 then
        -- Keep a boundary-crossing projection on the next segment.
        seg,segT=b.seg,b.t*t
      elseif route.loop and a.seg==route.nodeCount and b.seg==1 then
        seg,segT=1,b.t*t
      else
        seg,segT=b.seg,b.t
      end
      best={s=s,distance=math.sqrt(dSq),lateral=dx*(-tz)+dz*tx,
        seg=seg,t=segT,tx=tx,tz=tz}
    end
  end
  local function lowerBound(value)
    local lo,hi=1,#samples
    while lo<hi do
      local mid=math.floor((lo+hi)*0.5)
      if samples[mid].s<value then lo=mid+1 else hi=mid end
    end
    return lo
  end
  local function scanDistanceRange(low,high)
    local first=math.max(1,lowerBound(low)-1)
    local last=math.min(#samples-1,lowerBound(high))
    for i=first,last do scanEdge(i) end
  end
  if locked and hintS~=nil then
    if route.loop then
      local center=wrap(hintS,total)
      local low,high=center-back,center+maxForward
      if high-low>=total then
        for i=1,#samples-1 do scanEdge(i) end
      elseif low<0 then
        scanDistanceRange(0,high)
        scanDistanceRange(total+low,total)
      elseif high>total then
        scanDistanceRange(low,total)
        scanDistanceRange(0,high-total)
      else
        scanDistanceRange(low,high)
      end
    else
      scanDistanceRange(math.max(0,hintS-back),math.min(total,hintS+maxForward))
    end
  else
    for i=1,#samples-1 do scanEdge(i) end
  end
  if not best then return nil end
  if route.loop and hintS~=nil and locked then
    local delta=best.s-hintS
    if delta>total*0.5 then best.delta=delta-total
    elseif delta< -total*0.5 then best.delta=delta+total
    else best.delta=delta end
  elseif hintS~=nil and locked then best.delta=best.s-hintS
  else best.delta=0 end
  return best
end


local function sampleOffsets(sample,leftBounds,rightBounds,nodeCount,loopRoute)
  local seg=clamp(math.floor(sample.seg or 1),1,loopRoute and nodeCount or math.max(1,nodeCount-1))
  local nextIndex=loopRoute and (seg%nodeCount)+1 or math.min(nodeCount,seg+1)
  local t=clamp(sample.t or 0,0,1)
  local l0=tonumber(leftBounds[seg]) or -3.5
  local l1=tonumber(leftBounds[nextIndex]) or -3.5
  local r0=tonumber(rightBounds[seg]) or 3.5
  local r1=tonumber(rightBounds[nextIndex]) or 3.5
  return l0+(l1-l0)*t,r0+(r1-r0)*t
end

local function segmentCrosses(a,b,c,d)
  local function cross(ax,az,bx,bz) return ax*bz-az*bx end
  local abx,abz=b.x-a.x,b.z-a.z
  local cdx,cdz=d.x-c.x,d.z-c.z
  local den=cross(abx,abz,cdx,cdz)
  if math.abs(den)<1e-8 then return false end
  local acx,acz=c.x-a.x,c.z-a.z
  local t=cross(acx,acz,cdx,cdz)/den
  local u=cross(acx,acz,abx,abz)/den
  return t>0.015 and t<0.985 and u>0.015 and u<0.985
end

local function validateResumeCandidate(nodes,leftBounds,rightBounds,bridgeIndex)
  local route=Geometry.build(nodes,false,8)
  if not route or #route.samples<2 then return false,"GEOMETRY_EMPTY" end
  local samples=route.samples
  local firstBridge=nil
  for i=1,#samples do
    if (samples[i].seg==bridgeIndex-1 and (samples[i].t or 0)>=0.999)
        or samples[i].seg>=bridgeIndex then
      firstBridge=i
      break
    end
  end
  if not firstBridge then return false,"BRIDGE_MISSING" end

  local previousWidth,previousCenter,previousS=nil,nil,nil
  if firstBridge>1 then
    local previous=samples[firstBridge-1]
    local left,right=sampleOffsets(previous,leftBounds,rightBounds,#nodes,false)
    previousWidth=right-left
    previousCenter=(left+right)*0.5
    previousS=previous.s
  end
  for i=firstBridge,#samples do
    local sample=samples[i]
    local left,right=sampleOffsets(sample,leftBounds,rightBounds,#nodes,false)
    local width=right-left
    local center=(left+right)*0.5
    if width<=0.5 then return false,"WIDTH_INVERTED" end
    local halfWidth=math.max(math.abs(left),math.abs(right))
    if math.abs(sample.k or 0)*halfWidth>=0.88 then
      return false,"BOUNDARY_CURVATURE"
    end
    if previousWidth~=nil then
      local ds=math.max(1e-5,sample.s-previousS)
      local widthSlope=math.abs(width-previousWidth)/ds
      local centerSlope=math.abs(center-previousCenter)/ds
      if widthSlope>0.75 or centerSlope>0.75 then
        return false,"WIDTH_JUMP"
      end
      local before=samples[i-1]
      local turn=math.abs(angle(before.tx,before.tz,sample.tx,sample.tz))
      if turn>0.30 then return false,"KINK" end
      if before.tx*sample.tx+before.tz*sample.tz<0.15 then
        return false,"DIRECTION_REVERSAL"
      end
    end
    previousWidth,previousCenter,previousS=width,center,sample.s
  end

  local edgeLeft,edgeRight={},{}
  for i=1,#samples do
    local sample=samples[i]
    local previous=samples[math.max(1,i-1)]
    local following=samples[math.min(#samples,i+1)]
    local tx,tz=sample.tx or 0.0,sample.tz or 0.0
    if tx*tx+tz*tz<1e-8 then
      tx,tz=following.x-previous.x,following.z-previous.z
    end
    tx,tz=normalize(tx,tz)
    local left,right=sampleOffsets(sample,leftBounds,rightBounds,#nodes,false)
    edgeLeft[i]={x=sample.x-tz*left,y=sample.y,z=sample.z+tx*left}
    edgeRight[i]={x=sample.x-tz*right,y=sample.y,z=sample.z+tx*right}
  end

  -- Check the entire rebuilt section for centerline and edge self-intersections.
  -- Also compare it with the local preserved approach; grade-separated crossings
  -- are ignored, but an at-grade loop in either boundary rejects the candidate.
  local prefixStart=firstBridge
  while prefixStart>1 and samples[firstBridge].s-samples[prefixStart-1].s<35.0 do
    prefixStart=prefixStart-1
  end
  local function intersectsAtGrade(a,b,c,d)
    return math.abs((a.y+b.y-c.y-d.y)*0.5)<2.5
      and segmentCrosses(a,b,c,d)
  end
  for i=firstBridge+1,#samples do
    local centerA,centerB=samples[i-1],samples[i]
    local leftA,leftB=edgeLeft[i-1],edgeLeft[i]
    local rightA,rightB=edgeRight[i-1],edgeRight[i]
    for j=firstBridge,i-2 do
      if intersectsAtGrade(centerA,centerB,samples[j],samples[j+1])
          or intersectsAtGrade(leftA,leftB,edgeLeft[j],edgeLeft[j+1])
          or intersectsAtGrade(rightA,rightB,edgeRight[j],edgeRight[j+1])
          or intersectsAtGrade(leftA,leftB,edgeRight[j],edgeRight[j+1])
          or intersectsAtGrade(rightA,rightB,edgeLeft[j],edgeLeft[j+1]) then
        return false,"SELF_INTERSECTION"
      end
    end
    for j=prefixStart,firstBridge-2 do
      if intersectsAtGrade(centerA,centerB,samples[j],samples[j+1])
          or intersectsAtGrade(leftA,leftB,edgeLeft[j],edgeLeft[j+1])
          or intersectsAtGrade(rightA,rightB,edgeRight[j],edgeRight[j+1])
          or intersectsAtGrade(leftA,leftB,edgeRight[j],edgeRight[j+1])
          or intersectsAtGrade(rightA,rightB,edgeLeft[j],edgeLeft[j+1]) then
        return false,"SELF_INTERSECTION"
      end
    end
  end
  return true,"OK"
end

-- Rebuild the complete approach turn at the resume point. The cut starts at
-- the first clean point before the current curved/defective section, not at a
-- fixed distance from the car. A new Hermite-shaped route is sampled into
-- ordinary route nodes, so AI, map and both boundaries consume one curve.
function Geometry.rebuildResume(nodes,leftBounds,rightBounds,sourceRoute,
    projectionS,heading,recordSpacing)
  if not sourceRoute or #nodes<2 then return nil,nil,nil,"SOURCE_GEOMETRY_MISSING" end
  local samples=sourceRoute.samples
  local target=Geometry.sample(sourceRoute,projectionS)
  if not target then return nil,nil,nil,"RESUME_PROJECTION_MISSING" end

  local lo,hi=1,#samples
  while lo<hi do
    local mid=math.floor((lo+hi)*0.5)
    if samples[mid].s<projectionS then lo=mid+1 else hi=mid end
  end
  local targetIndex=clamp(lo,2,#samples)
  local foundTurn=false
  local anchorSampleIndex=nil
  local accumulatedTurn=0.0
  for i=targetIndex,2,-1 do
    local current=samples[i]
    local previous=samples[i-1]
    local left,right=sampleOffsets(current,leftBounds,rightBounds,#nodes,sourceRoute.loop)
    local halfWidth=math.max(math.abs(left),math.abs(right))
    local ds=math.max(1e-5,current.s-previous.s)
    local turn=math.abs(angle(previous.tx,previous.tz,current.tx,current.tz))
    accumulatedTurn=accumulatedTurn+turn
    local width0=right-left
    local prevLeft,prevRight=sampleOffsets(previous,leftBounds,rightBounds,#nodes,sourceRoute.loop)
    local width1=prevRight-prevLeft
    local widthSlope=math.abs(width0-width1)/ds
    local curvature=math.abs(current.k or 0)
    local edgeRisk=curvature*halfWidth
    local curved=curvature>0.0025 or turn>0.025
    local defective=edgeRisk>=0.88 or turn>0.30 or widthSlope>0.75
      or previous.tx*current.tx+previous.tz*current.tz<0.15
    if accumulatedTurn>math.pi*1.75 then
      foundTurn=true
      anchorSampleIndex=nil
      accumulatedTurn=0.0
    elseif curved or defective then
      foundTurn=true
      anchorSampleIndex=nil
    elseif foundTurn then
      anchorSampleIndex=i
      break
    end
  end

  local initialAnchorS
  if anchorSampleIndex then
    initialAnchorS=samples[anchorSampleIndex].s
  elseif foundTurn then
    initialAnchorS=0.0
  else
    initialAnchorS=Geometry.distanceAt(sourceRoute,target.seg,0.0) or 0.0
  end

  local hx,hz=normalize(tonumber(heading and heading.x) or target.tx,
    tonumber(heading and heading.z) or target.tz)
  local targetLeft,targetRight=sampleOffsets(target,leftBounds,rightBounds,#nodes,sourceRoute.loop)
  local anchorS=initialAnchorS
  local lastReason="NO_VALID_REBUILD"
  for anchorAttempt=1,32 do
    local anchor=Geometry.sample(sourceRoute,anchorS)
    if not anchor then break end
    local anchorSeg=clamp(math.floor(anchor.seg or 1),1,sourceRoute.nodeCount or #nodes)
    local prefixCount=anchorSeg
    if (anchor.t or 0)<=1e-4 then prefixCount=anchorSeg-1 end
    prefixCount=clamp(prefixCount,0,sourceRoute.loop and #nodes or #nodes-1)
    local anchorLeft,anchorRight=sampleOffsets(anchor,leftBounds,rightBounds,#nodes,sourceRoute.loop)
    local dx,dz=target.x-anchor.x,target.z-anchor.z
    local chord=math.sqrt(dx*dx+dz*dz)
    if chord>0.25 then
      local steps=math.max(2,math.ceil(chord/math.max(0.75,(recordSpacing or 3.0)*0.5)))
      for _,handleScale in ipairs({0.45,0.32,0.22,0.14,0.08}) do
        local handle=math.max(0.15,chord*handleScale)
        local p0x,p0y,p0z=anchor.x,anchor.y,anchor.z
        local p1x,p1y,p1z=p0x+anchor.tx*handle,p0y,p0z+anchor.tz*handle
        local p2x,p2y,p2z=target.x-hx*handle,target.y,target.z-hz*handle
        local p3x,p3y,p3z=target.x,target.y,target.z
        local candidate,candidateL,candidateR={},{},{}
        for i=1,prefixCount do
          local p=nodes[i]
          candidate[#candidate+1]={x=p.x,y=p.y,z=p.z}
          candidateL[#candidateL+1]=tonumber(leftBounds[i]) or -3.5
          candidateR[#candidateR+1]=tonumber(rightBounds[i]) or 3.5
        end
        if #candidate==0 or math.sqrt(
            (candidate[#candidate].x-p0x)^2+
            (candidate[#candidate].z-p0z)^2)>0.05 then
          candidate[#candidate+1]={x=p0x,y=p0y,z=p0z}
          candidateL[#candidateL+1]=anchorLeft
          candidateR[#candidateR+1]=anchorRight
        else
          candidate[#candidate]={x=p0x,y=p0y,z=p0z}
          candidateL[#candidateL],candidateR[#candidateR]=anchorLeft,anchorRight
        end
        local bridgeIndex=#candidate
        for step=1,steps do
          local t=step/steps
          local u=1-t
          local h00=u*u*u
          local h10=3*u*u*t
          local h11=3*u*t*t
          local h01=t*t*t
          local x=h00*p0x+h10*p1x+h11*p2x+h01*p3x
          local y=p0y+(p3y-p0y)*(t*t*(3-2*t))
          local z=h00*p0z+h10*p1z+h11*p2z+h01*p3z
          local blend=t*t*(3-2*t)
          local l=anchorLeft+(targetLeft-anchorLeft)*blend
          local r=anchorRight+(targetRight-anchorRight)*blend
          local last=candidate[#candidate]
          if not last or math.sqrt((x-last.x)^2+(z-last.z)^2)>0.05 then
            candidate[#candidate+1]={x=x,y=y,z=z}
            candidateL[#candidateL+1]=l
            candidateR[#candidateR+1]=r
          else
            candidate[#candidate]={x=x,y=y,z=z}
            candidateL[#candidateL],candidateR[#candidateR]=l,r
          end
        end
        if #candidate>=3 then
          local valid,reason=validateResumeCandidate(candidate,candidateL,candidateR,bridgeIndex)
          if valid then
            return candidate,candidateL,candidateR,{
              anchorS=anchorS,anchorSegment=anchorSeg,anchorIndex=bridgeIndex,
              removedNodes=math.max(0,#nodes-prefixCount-1),
              bridgeNodes=#candidate-bridgeIndex,checks="PASS"
            }
          end
          lastReason=reason
        end
      end
    else
      if anchorSeg<=1 then
        local candidate,candidateL,candidateR={},{},{}
        for i=1,prefixCount do
          local p=nodes[i]
          candidate[#candidate+1]={x=p.x,y=p.y,z=p.z}
          candidateL[#candidateL+1]=tonumber(leftBounds[i]) or -3.5
          candidateR[#candidateR+1]=tonumber(rightBounds[i]) or 3.5
        end
        local last=candidate[#candidate]
        if not last or math.sqrt((last.x-target.x)^2+(last.z-target.z)^2)>0.05 then
          candidate[#candidate+1]={x=target.x,y=target.y,z=target.z}
          candidateL[#candidateL+1]=targetLeft
          candidateR[#candidateR+1]=targetRight
        else
          candidate[#candidate]={x=target.x,y=target.y,z=target.z}
          candidateL[#candidateL],candidateR[#candidateR]=targetLeft,targetRight
        end
        if #candidate>=1 then
          return candidate,candidateL,candidateR,{
            anchorS=anchorS,anchorSegment=anchorSeg,anchorIndex=#candidate,
            removedNodes=math.max(0,#nodes-prefixCount-1),
            bridgeNodes=0,checks="PASS_SHORT_SPAN"
          }
        end
      end
      lastReason="RESUME_SPAN_TOO_SHORT"
    end

    if anchorSeg<=1 then break end
    local previousAnchorS=Geometry.distanceAt(sourceRoute,anchorSeg-1,0.0)
    if not previousAnchorS or previousAnchorS>=anchorS-0.01 then break end
    anchorS=previousAnchorS
  end
  return nil,nil,nil,"REBUILD_REJECTED_"..tostring(lastReason)
end

return Geometry
