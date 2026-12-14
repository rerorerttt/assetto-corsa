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
  local function append(x,y,z,tx,tz,ty,seg,t)
    local prev=samples[#samples]
    if prev and (x-prev.x)^2+(z-prev.z)^2<=1e-10 then return end
    tx,tz=normalize(tx,tz)
    samples[#samples+1]={x=x,y=y,z=z,tx=tx,tz=tz,ty=ty or 0,seg=seg,t=t,s=0,k=0}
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
        local ty=derivative(p0.y,p1.y,p2.y,p3.y,u)
        local horizontal=math.sqrt(tx*tx+tz*tz)
        ty=horizontal>1e-8 and ty/horizontal or 0.0
        append(x,y,z,tx,tz,ty,seg,u)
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
    last.tx,last.tz,last.ty=first.tx,first.tz,first.ty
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
      samples[#samples+1]={x=b.x,y=b.y,z=b.z,tx=b.tx,tz=b.tz,ty=b.ty,seg=1,t=0,s=total,k=0}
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
    tx=tx,tz=tz,ty=(a.ty or 0)+((b.ty or 0)-(a.ty or 0))*t,k=a.k+(b.k-a.k)*t,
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

local function pointSegmentDistance(p,a,b)
  local dx,dz=b.x-a.x,b.z-a.z
  local length=dx*dx+dz*dz
  local t=length>1e-10 and clamp(((p.x-a.x)*dx+(p.z-a.z)*dz)/length,0,1) or 0
  local x,z=a.x+dx*t,a.z+dz*t
  local y=a.y+(b.y-a.y)*t
  local ex,ez=p.x-x,p.z-z
  return ex*ex+ez*ez,math.abs(p.y-y)
end

local function segmentDistance(a,b,c,d)
  local rx,rz=b.x-a.x,b.z-a.z
  local sx,sz=d.x-c.x,d.z-c.z
  local den=rx*sz-rz*sx
  if math.abs(den)>1e-10 then
    local qx,qz=c.x-a.x,c.z-a.z
    local t=(qx*sz-qz*sx)/den
    local u=(qx*rz-qz*rx)/den
    if t>=0 and t<=1 and u>=0 and u<=1 then
      return 0,math.abs((a.y+(b.y-a.y)*t)-(c.y+(d.y-c.y)*u))
    end
  end
  local best,bestY=math.huge,math.huge
  local function take(distanceSq,height)
    if distanceSq<best then best,bestY=distanceSq,height end
  end
  local distanceSq,height=pointSegmentDistance(a,c,d); take(distanceSq,height)
  distanceSq,height=pointSegmentDistance(b,c,d); take(distanceSq,height)
  distanceSq,height=pointSegmentDistance(c,a,b); take(distanceSq,height)
  distanceSq,height=pointSegmentDistance(d,a,b); take(distanceSq,height)
  return best,bestY
end

local function routeSamplePoint(route,sample,leftBounds,rightBounds,side)
  local left,right=sampleOffsets(sample,leftBounds,rightBounds,route.nodeCount or #leftBounds,route.loop)
  local x,y,z=sample.x,sample.y,sample.z
  if side~="center" then
    local tx,tz=normalize(sample.tx or 0.0,sample.tz or 0.0)
    local offset=side=="left" and left or right
    x,z=x-tz*offset,z+tx*offset
  end
  return {x=x,y=y,z=z,s=sample.s,seg=sample.seg,width=math.max(0.5,right-left)}
end

local function routeSampleLimit(route,maxS)
  local samples=route.samples
  local lastIndex=1
  for i=2,#samples do
    if samples[i-1].s<=maxS+1e-5 then lastIndex=i else break end
  end
  return clamp(lastIndex,2,#samples)
end

local function segmentAlignment(a,b,c,d)
  local ax,az=normalize(b.x-a.x,b.z-a.z)
  local bx,bz=normalize(d.x-c.x,d.z-c.z)
  return math.abs(ax*bx+az*bz)
end

local function firstPolylineConflict(route,leftBounds,rightBounds,maxS,
    averageSpacing,sideA,sideB)
  local samples=route.samples
  local lastIndex=routeSampleLimit(route,maxS)
  if lastIndex<4 then return nil end

  local maxWidth=0.5
  for i=2,lastIndex do
    local a=routeSamplePoint(route,samples[i-1],leftBounds,rightBounds,sideA)
    local b=routeSamplePoint(route,samples[i],leftBounds,rightBounds,sideA)
    maxWidth=math.max(maxWidth,a.width,b.width)
    if sideB and sideB~=sideA then
      local c=routeSamplePoint(route,samples[i-1],leftBounds,rightBounds,sideB)
      local d=routeSamplePoint(route,samples[i],leftBounds,rightBounds,sideB)
      maxWidth=math.max(maxWidth,c.width,d.width)
    end
  end

  local maxTolerance=math.max(0.15,maxWidth*0.12)
  local cellSize=math.max(1.0,maxTolerance*2.0)
  local buckets,earliest={},nil
  local closedRoute=route.loop==true
  local function key(x,z) return tostring(x)..":"..tostring(z) end
  local function cellRange(a,b,margin)
    return math.floor((math.min(a.x,b.x)-margin)/cellSize),
      math.floor((math.max(a.x,b.x)+margin)/cellSize),
      math.floor((math.min(a.z,b.z)-margin)/cellSize),
      math.floor((math.max(a.z,b.z)+margin)/cellSize)
  end
  local function arcSeparation(a,b,c,d)
    local gap=math.abs((a.s+b.s-c.s-d.s)*0.5)
    if closedRoute then gap=math.min(gap,math.max(0.0,route.total-gap)) end
    return gap
  end
  local function testPair(i,j,a,b,c,d,samePolyline)
    if samePolyline and i-j<=2 then return end
    local gap=arcSeparation(a,b,c,d)
    local width=math.max(0.5,(a.width+b.width+c.width+d.width)*0.25)
    -- Nearby spline samples naturally approach one another on every bend.
    -- Ignore only this local neighborhood; its size follows the actual road
    -- width and sample spacing rather than a fixed trim distance.
    if gap<=math.max((averageSpacing or 1.0)*4.0,width*0.5) then return end
    local tolerance=math.max(0.15,width*0.12)
    local distanceSq,height=segmentDistance(a,b,c,d)
    if distanceSq>tolerance*tolerance or height>math.max(1.5,width*0.20) then return end
    local alignment=segmentAlignment(a,b,c,d)
    -- A short at-grade self-crossing is a local loop defect. A distant
    -- perpendicular crossing can be a legitimate track crossover; preserve
    -- its recorded branch order as required by the route topology.
    local nearPerpendicularContact=distanceSq<=0.0225 and gap<=width*8.0
    if not nearPerpendicularContact and alignment<0.65 then return end
    local segment=math.min(math.floor(a.seg or i-1),math.floor(c.seg or j-1))
    earliest=not earliest and segment or math.min(earliest,segment)
  end

  for i=2,lastIndex do
    local a=routeSamplePoint(route,samples[i-1],leftBounds,rightBounds,sideA)
    local b=routeSamplePoint(route,samples[i],leftBounds,rightBounds,sideA)
    local x0,x1,z0,z1=cellRange(a,b,maxTolerance)
    local seen={}
    for cx=x0,x1 do for cz=z0,z1 do
      local bucket=buckets[key(cx,cz)]
      if bucket then
        for _,j in ipairs(bucket) do
          if not seen[j] then
            seen[j]=true
            local c=routeSamplePoint(route,samples[j-1],leftBounds,rightBounds,sideA)
            local d=routeSamplePoint(route,samples[j],leftBounds,rightBounds,sideA)
            testPair(i,j,a,b,c,d,true)
          end
        end
      end
    end end
    for cx=x0,x1 do for cz=z0,z1 do
      local k=key(cx,cz)
      if not buckets[k] then buckets[k]={} end
      buckets[k][#buckets[k]+1]=i
    end end
  end

  if sideB and sideB~=sideA then
    for i=2,lastIndex do
      local a=routeSamplePoint(route,samples[i-1],leftBounds,rightBounds,sideB)
      local b=routeSamplePoint(route,samples[i],leftBounds,rightBounds,sideB)
      local x0,x1,z0,z1=cellRange(a,b,maxTolerance)
      local seen={}
      for cx=x0,x1 do for cz=z0,z1 do
        local bucket=buckets[key(cx,cz)]
        if bucket then
          for _,j in ipairs(bucket) do
            if not seen[j] then
              seen[j]=true
              local c=routeSamplePoint(route,samples[j-1],leftBounds,rightBounds,sideA)
              local d=routeSamplePoint(route,samples[j],leftBounds,rightBounds,sideA)
              testPair(i,j,a,b,c,d,false)
            end
          end
        end
      end end
    end
  end
  return earliest
end

local function smoothStep(t) return t*t*(3.0-2.0*t) end

function Geometry.findRouteDefect(nodes,leftBounds,rightBounds,route,maxS)
  if not route or not route.samples or #route.samples<2 then return 1,"GEOMETRY_EMPTY" end
  local samples=route.samples
  local lastIndex=routeSampleLimit(route,maxS)
  local earliest,reason=nil,nil
  local maxSegment=route.loop and math.min(#nodes,route.nodeCount or #nodes)
    or math.max(1,#nodes-1)
  local function mark(segment,why)
    segment=clamp(math.floor(segment or 1),1,maxSegment)
    if not earliest or segment<earliest then earliest,reason=segment,why end
  end
  local spacingTotal,spacingCount=0,0
  for i=2,lastIndex do
    local ds=samples[i].s-samples[i-1].s
    if ds>1e-5 then spacingTotal=spacingTotal+ds; spacingCount=spacingCount+1 end
  end
  local averageSpacing=spacingCount>0 and spacingTotal/spacingCount or 1.0

  for i=1,lastIndex do
    local sample=samples[i]
    local left,right=sampleOffsets(sample,leftBounds,rightBounds,route.nodeCount or #nodes,route.loop)
    local width=right-left
    local segment=math.floor(sample.seg or 1)
    if width<=0.5 then mark(segment,"WIDTH_INVERTED") end
    if math.abs(sample.k or 0)*math.max(math.abs(left),math.abs(right))>=0.95 then
      mark(segment,"BOUNDARY_CURVATURE")
    end
    if i>1 then
      local previous=samples[i-1]
      if math.abs(angle(previous.tx,previous.tz,sample.tx,sample.tz))>0.30 then
        mark(math.min(math.floor(previous.seg or segment),segment),"KINK")
      end
    end
  end

  local hit=firstPolylineConflict(route,leftBounds,rightBounds,maxS,averageSpacing,"center")
  if hit then mark(hit,"CENTERLINE_LOOP") end
  hit=firstPolylineConflict(route,leftBounds,rightBounds,maxS,averageSpacing,"left")
  if hit then mark(hit,"LEFT_BOUNDARY_LOOP") end
  hit=firstPolylineConflict(route,leftBounds,rightBounds,maxS,averageSpacing,"right")
  if hit then mark(hit,"RIGHT_BOUNDARY_LOOP") end
  hit=firstPolylineConflict(route,leftBounds,rightBounds,maxS,averageSpacing,"left","right")
  if hit then mark(hit,"BOUNDARY_CROSSING") end
  hit=firstPolylineConflict(route,leftBounds,rightBounds,maxS,averageSpacing,"center","left")
  if hit then mark(hit,"CENTER_LEFT_CROSSING") end
  hit=firstPolylineConflict(route,leftBounds,rightBounds,maxS,averageSpacing,"center","right")
  if hit then mark(hit,"CENTER_RIGHT_CROSSING") end

  local target=Geometry.sample(route,maxS)
  local nodeLimit=clamp(target and math.floor(target.seg or 1) or maxSegment,1,maxSegment)
  local lastWidthSegment=nodeLimit
  if target and (target.t or 0)<=1e-4 then lastWidthSegment=lastWidthSegment-1 end
  for segment=1,math.max(0,lastWidthSegment) do
    local nextIndex=segment<maxSegment and segment+1 or (route.loop and 1 or #nodes)
    local w0=(tonumber(rightBounds[segment]) or 3.5)-(tonumber(leftBounds[segment]) or -3.5)
    local w1=(tonumber(rightBounds[nextIndex]) or 3.5)-(tonumber(leftBounds[nextIndex]) or -3.5)
    local scale=math.max(0.5,math.max(math.abs(w0),math.abs(w1)))
    if w0<=0.5 or w1<=0.5 or math.abs(w1-w0)>scale*0.25 then mark(segment,"WIDTH_JUMP") end
    local c0=((tonumber(rightBounds[segment]) or 3.5)+(tonumber(leftBounds[segment]) or -3.5))*0.5
    local c1=((tonumber(rightBounds[nextIndex]) or 3.5)+(tonumber(leftBounds[nextIndex]) or -3.5))*0.5
    if math.abs(c1-c0)>scale*0.20 then mark(segment,"BOUNDARY_CENTER_JUMP") end
  end
  local nodeTurns={}
  for i=2,nodeLimit do
    local nextIndex=route.loop and (i%maxSegment)+1 or math.min(#nodes,i+1)
    local a,b,c=nodes[i-1],nodes[i],nodes[nextIndex]
    if c then
      local ax,az=normalize(b.x-a.x,b.z-a.z)
      local bx,bz=normalize(c.x-b.x,c.z-b.z)
      nodeTurns[i]=math.abs(angle(ax,az,bx,bz))
    end
  end
  for i=2,nodeLimit do
    local turn=nodeTurns[i] or 0.0
    local neighbor=math.max(nodeTurns[i-1] or 0.0,nodeTurns[i+1] or 0.0)
    if turn>0.75 or (turn>0.45 and turn>math.max(0.12,neighbor*2.5)) then
      mark(i-1,"NODE_KINK")
    end
  end
  return earliest,reason
end

local function hermitePoint(p0,p1,p2,p3,t)
  local u=1.0-t
  return {
    x=u*u*u*p0.x+3.0*u*u*t*p1.x+3.0*u*t*t*p2.x+t*t*t*p3.x,
    y=u*u*u*p0.y+3.0*u*u*t*p1.y+3.0*u*t*t*p2.y+t*t*t*p3.y,
    z=u*u*u*p0.z+3.0*u*u*t*p1.z+3.0*u*t*t*p2.z+t*t*t*p3.z
  }
end

local function medianSpacing(nodes,index,recordSpacing)
  local values={}
  for i=math.max(2,index-3),index do
    local a,b=nodes[i-1],nodes[i]
    local dx,dz=b.x-a.x,b.z-a.z
    local distance=math.sqrt(dx*dx+dz*dz)
    if distance>0.05 then values[#values+1]=distance end
  end
  table.sort(values)
  local spacing=#values>0 and values[math.ceil(#values*0.5)] or (tonumber(recordSpacing) or 3.0)
  if tonumber(recordSpacing) and recordSpacing>0 then spacing=math.min(spacing,recordSpacing) end
  return math.max(0.25,spacing)
end

local function appendBridge(candidate,candidateL,candidateR,anchor,target,
    anchorLeft,anchorRight,targetLeft,targetRight,anchorTangent,heading,spacing,scale)
  local dx,dz=target.x-anchor.x,target.z-anchor.z
  local chord=math.sqrt(dx*dx+dz*dz)
  local handle=chord*scale
  local p0={x=anchor.x,y=anchor.y,z=anchor.z}
  local p1={x=anchor.x+anchorTangent.x*handle,
    y=anchor.y+(anchorTangent.y or 0.0)*handle,z=anchor.z+anchorTangent.z*handle}
  local p2={x=target.x-heading.x*handle,
    y=target.y-(heading.y or 0.0)*handle,z=target.z-heading.z*handle}
  local p3={x=target.x,y=target.y,z=target.z}
  local arcTable={{t=0.0,p=p0,s=0.0}}
  local total,previous=0.0,p0
  for i=1,96 do
    local t=i/96
    local point=hermitePoint(p0,p1,p2,p3,t)
    local dx0,dz0=point.x-previous.x,point.z-previous.z
    total=total+math.sqrt(dx0*dx0+dz0*dz0)
    arcTable[#arcTable+1]={t=t,p=point,s=total}
    previous=point
  end
  if total<0.05 then return false end
  local steps=math.min(4096,math.max(2,math.ceil(total/math.max(0.25,spacing))))
  local cursor=2
  for step=1,steps do
    local wanted=total*step/steps
    while cursor<#arcTable and arcTable[cursor].s<wanted do cursor=cursor+1 end
    local before,after=arcTable[cursor-1],arcTable[cursor]
    local blend=clamp((wanted-before.s)/math.max(1e-8,after.s-before.s),0,1)
    local t=before.t+(after.t-before.t)*blend
    local point=step==steps and p3 or hermitePoint(p0,p1,p2,p3,t)
    local amount=smoothStep(step/steps)
    local left=anchorLeft+(targetLeft-anchorLeft)*amount
    local right=anchorRight+(targetRight-anchorRight)*amount
    local last=candidate[#candidate]
    local dx0,dz0=point.x-last.x,point.z-last.z
    if dx0*dx0+dz0*dz0>0.0025 then
      candidate[#candidate+1]=point
      candidateL[#candidateL+1]=left
      candidateR[#candidateR+1]=right
    else
      candidate[#candidate]={x=point.x,y=point.y,z=point.z}
      candidateL[#candidateL],candidateR[#candidateR]=left,right
    end
  end
  return true
end

function Geometry.rebuildResume(nodes,leftBounds,rightBounds,sourceRoute,
    projectionS,heading,recordSpacing,resumePosition)
  if not sourceRoute or #nodes<2 then return nil,nil,nil,"SOURCE_GEOMETRY_MISSING" end
  local projectedTarget=Geometry.sample(sourceRoute,projectionS)
  if not projectedTarget then return nil,nil,nil,"RESUME_PROJECTION_MISSING" end
  local target=projectedTarget
  local hasResumePosition=false
  if resumePosition and type(resumePosition.x)=="number"
      and type(resumePosition.y)=="number" and type(resumePosition.z)=="number" then
    target={x=resumePosition.x,y=resumePosition.y,z=resumePosition.z,
      tx=projectedTarget.tx,tz=projectedTarget.tz,k=projectedTarget.k,
      s=projectedTarget.s,seg=projectedTarget.seg,t=projectedTarget.t}
    hasResumePosition=true
  end
  local maxSegment=sourceRoute.loop and math.min(#nodes,sourceRoute.nodeCount or #nodes) or #nodes-1
  local targetSegment=clamp(math.floor(target.seg or 1),1,math.max(1,maxSegment))
  local sourceDefect,sourceReason=Geometry.findRouteDefect(
    nodes,leftBounds,rightBounds,sourceRoute,projectionS)
  local anchorSegment=sourceDefect and math.min(sourceDefect,targetSegment) or targetSegment
  local hx,hz=normalize(tonumber(heading and heading.x) or target.tx,
    tonumber(heading and heading.z) or target.tz)
  local headingHorizontal=math.sqrt(hx*hx+hz*hz)
  local headingVector={x=hx,y=(tonumber(heading and heading.y) or 0.0)/
    math.max(1e-8,headingHorizontal),z=hz}
  local targetLeft,targetRight=sampleOffsets(projectedTarget,leftBounds,rightBounds,sourceRoute.nodeCount or #nodes,sourceRoute.loop)
  if hasResumePosition then
    -- Keep the old world-space road edges fixed while the centerline endpoint
    -- moves from its spline projection to the car's actual recording position.
    local dx,dz=target.x-projectedTarget.x,target.z-projectedTarget.z
    local lateral=dx*(-projectedTarget.tz)+dz*projectedTarget.tx
    targetLeft,targetRight=targetLeft-lateral,targetRight-lateral
  end
  local attempts,lastReason=0,sourceReason or "NO_SOURCE_DEFECT"
  local maxAttempts=math.min(#nodes,256)

  while anchorSegment>=1 and attempts<maxAttempts do
    attempts=attempts+1
    local anchor=nodes[anchorSegment]
    local anchorDistance=Geometry.distanceAt(sourceRoute,anchorSegment,0.0)
    local anchorSample=anchorDistance and Geometry.sample(sourceRoute,anchorDistance) or nil
    if not anchorSample then
      anchorSegment=anchorSegment-1
    else
      local tx,tz=normalize(anchorSample.tx,anchorSample.tz)
      if sourceRoute.loop and anchorSegment==1 and #nodes>1 then
        tx,tz=normalize(nodes[2].x-nodes[1].x,nodes[2].z-nodes[1].z)
      end
      local anchorSlope=anchorSample.ty or 0.0
      if sourceRoute.loop and anchorSegment==1 and #nodes>1 then
        local dx0,dz0=nodes[2].x-nodes[1].x,nodes[2].z-nodes[1].z
        local horizontal=math.sqrt(dx0*dx0+dz0*dz0)
        anchorSlope=horizontal>1e-8 and (nodes[2].y-nodes[1].y)/horizontal or 0.0
      end
      local anchorTangent={x=tx,y=anchorSlope,z=tz}
      local anchorLeft=tonumber(leftBounds[anchorSegment]) or -3.5
      local anchorRight=tonumber(rightBounds[anchorSegment]) or 3.5
      local candidate,candidateL,candidateR={},{},{}
      for i=1,anchorSegment do
        local p=nodes[i]
        candidate[#candidate+1]={x=p.x,y=p.y,z=p.z}
        candidateL[#candidateL+1]=tonumber(leftBounds[i]) or -3.5
        candidateR[#candidateR+1]=tonumber(rightBounds[i]) or 3.5
      end
      local dx,dz=target.x-anchor.x,target.z-anchor.z
      local chord=math.sqrt(dx*dx+dz*dz)
      local spacing=medianSpacing(nodes,anchorSegment,recordSpacing)
      local valid,moveAnchorTo=false,nil

      local function validateCandidate(points,lefts,rights)
        local route=Geometry.build(points,false,8)
        local defect,why=Geometry.findRouteDefect(points,lefts,rights,route,route and route.total or 0)
        if defect then return false,defect,why end
        local startS=Geometry.distanceAt(route,anchorSegment,0.0)
        local rebuiltStart=startS and Geometry.sample(route,startS) or nil
        if rebuiltStart and
            rebuiltStart.tx*anchorTangent.x+rebuiltStart.tz*anchorTangent.z<0.995 then
          return false,math.max(1,anchorSegment-1),"START_TANGENT_DISCONTINUITY"
        end
        if rebuiltStart and anchorSegment>1 then
          local curvatureDelta=math.abs((rebuiltStart.k or 0)-(anchorSample.k or 0))
          local curvatureScale=math.max(math.abs(rebuiltStart.k or 0),
            math.abs(anchorSample.k or 0))
          if curvatureDelta>math.max(0.015,curvatureScale*0.50) then
            return false,math.max(1,anchorSegment-1),"START_CURVATURE_DISCONTINUITY"
          end
        end
        local rebuiltEnd=Geometry.sample(route,route.total)
        if rebuiltEnd and
            rebuiltEnd.tx*headingVector.x+rebuiltEnd.tz*headingVector.z<0.995 then
          return false,anchorSegment,"END_TANGENT_DISCONTINUITY"
        end
        return true,nil,"FULL_ROUTE_PASS"
      end

      if chord<=0.05 then
        candidate[#candidate]={x=target.x,y=target.y,z=target.z}
        candidateL[#candidateL],candidateR[#candidateR]=targetLeft,targetRight
        if #candidate==1 then
          valid=true
          lastReason="START_POINT_ONLY"
        else
          local validNow,defect,why=validateCandidate(candidate,candidateL,candidateR)
          if validNow then valid=true; lastReason="FULL_ROUTE_PASS"
          else
          lastReason=why or "REBUILT_ROUTE_DEFECT"
          sourceReason=sourceReason or why
            if defect and defect<anchorSegment then moveAnchorTo=defect end
          end
        end
      else
        for _,scale in ipairs({0.42,0.32,0.24,0.17,0.11,0.07}) do
          local trial,trialL,trialR={},{},{}
          for i=1,#candidate do
            local p=candidate[i]
            trial[i]={x=p.x,y=p.y,z=p.z}
            trialL[i],trialR[i]=candidateL[i],candidateR[i]
          end
          if appendBridge(trial,trialL,trialR,anchor,target,anchorLeft,anchorRight,
              targetLeft,targetRight,anchorTangent,headingVector,spacing,scale) and #trial>=2 then
            local validNow,defect,why=validateCandidate(trial,trialL,trialR)
            if validNow then
              candidate,candidateL,candidateR=trial,trialL,trialR
              valid=true
              lastReason="FULL_ROUTE_PASS"
              break
            end
            lastReason=why or "REBUILT_ROUTE_DEFECT"
            sourceReason=sourceReason or why
            if defect and defect<anchorSegment then moveAnchorTo=defect; break end
          end
        end
      end

      if valid then
        return candidate,candidateL,candidateR,{
          anchorS=anchorDistance,anchorSegment=anchorSegment,anchorIndex=anchorSegment,
          removedNodes=math.max(0,#nodes-anchorSegment),
          bridgeNodes=math.max(0,#candidate-anchorSegment),
          reason=sourceReason or "TAIL_TRIM",checks="FULL_ROUTE_PASS"
        }
      end
      if moveAnchorTo then anchorSegment=math.min(anchorSegment-1,moveAnchorTo)
      else anchorSegment=anchorSegment-1 end
    end
  end
  return nil,nil,nil,"REBUILD_REJECTED_"..tostring(lastReason)
end

return Geometry
