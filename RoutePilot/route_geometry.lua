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
function Geometry.build(nodes, loopRoute, subdivisions, seam)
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
  -- A loop must use the same closure geometry as the stable baseline.
  -- Resume-recording seam overrides apply only to open routes.
  local activeSeam=not loopRoute and seam or nil
  local seamIndex=activeSeam and math.floor(tonumber(activeSeam.index) or 0) or 0
  local seamT=activeSeam and clamp(tonumber(activeSeam.t) or 0,0,1) or 0
  local controls=activeSeam and activeSeam.controls or nil
  local validIncoming=seamIndex>=2 and seamIndex<=count and controls
    and controls.p0 and controls.p1 and controls.p2 and controls.p3
  local transitionEnd=validIncoming and math.min(count,seamIndex+4) or 0
  local transition=nil
  if validIncoming and transitionEnd>seamIndex then
    local total=0
    local distances={[seamIndex]=0}
    for i=seamIndex+1,transitionEnd do
      local a,b=nodes[i-1],nodes[i]
      total=total+math.sqrt((b.x-a.x)^2+(b.z-a.z)^2)
      distances[i]=total
    end
    if total>1e-4 then
      local tx,tz=normalize(tonumber(seam.tx) or 0,tonumber(seam.tz) or 1)
      local before=nodes[math.max(1,transitionEnd-1)]
      local finish=nodes[transitionEnd]
      local after=loopRoute and nodes[(transitionEnd%count)+1]
        or nodes[math.min(count,transitionEnd+1)]
      local ex,ez=normalize(after.x-before.x,after.z-before.z)
      local endHorizontal=math.sqrt((after.x-before.x)^2+(after.z-before.z)^2)
      local endSlope=(after.y-before.y)/math.max(1e-5,endHorizontal)
      local startSlope=tonumber(seam.ty) or 0.0
      local handle=math.min(18.0,math.max(1.0,total*0.45))
      transition={
        start=nodes[seamIndex],finish=finish,
        m0x=tx*handle,m0y=startSlope*handle,m0z=tz*handle,
        m1x=ex*handle,m1y=endSlope*handle,m1z=ez*handle,
        total=total,distances=distances,endIndex=transitionEnd
      }
    end
  end
  local function hermite(u)
    local q=transition
    local u2,u3=u*u,u*u*u
    local h00=2*u3-3*u2+1
    local h10=u3-2*u2+u
    local h01=-2*u3+3*u2
    local h11=u3-u2
    local x=h00*q.start.x+h10*q.m0x+h01*q.finish.x+h11*q.m1x
    local z=h00*q.start.z+h10*q.m0z+h01*q.finish.z+h11*q.m1z
    local y=h00*q.start.y+h10*q.m0y+h01*q.finish.y+h11*q.m1y
    local dh00=6*u2-6*u
    local dh10=3*u2-4*u+1
    local dh01=-dh00
    local dh11=3*u2-2*u
    local dx=dh00*q.start.x+dh10*q.m0x+dh01*q.finish.x+dh11*q.m1x
    local dz=dh00*q.start.z+dh10*q.m0z+dh01*q.finish.z+dh11*q.m1z
    return x,y,z,dx,dz
  end
  local segCount=loopRoute and count or count-1
  for seg=1,segCount do
    if validIncoming and seg==seamIndex-1 then
      local p0,p1,p2,p3=controls.p0,controls.p1,controls.p2,controls.p3
      for j=0,steps do
        if seg==1 and j==0 or j>0 then
          local localT=j/steps
          local u=seamT*localT
          local x=catmull(p0.x,p1.x,p2.x,p3.x,u)
          local y=catmull(p0.y,p1.y,p2.y,p3.y,u)
          local z=catmull(p0.z,p1.z,p2.z,p3.z,u)
          local tx=derivative(p0.x,p1.x,p2.x,p3.x,u)
          local tz=derivative(p0.z,p1.z,p2.z,p3.z,u)
          append(x,y,z,tx,tz,seg,u)
        end
      end
    elseif transition and seg>=seamIndex and seg<transition.endIndex then
      local u0=transition.distances[seg]/transition.total
      local u1=transition.distances[seg+1]/transition.total
      for j=0,steps do
        if seg==1 and j==0 or j>0 then
          local localT=j/steps
          local u=u0+(u1-u0)*localT
          local x,y,z,tx,tz=hermite(u)
          append(x,y,z,tx,tz,seg,localT)
        end
      end
    else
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
    steps=steps,seamIndex=seamIndex}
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
  elseif t<0.5 then
    seg,segT=a.seg,a.t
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
      elseif t<0.5 then
        seg,segT=a.seg,a.t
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

return Geometry
