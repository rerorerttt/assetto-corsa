-- Adaptive physical obstacle scanner.
-- Sparse whole-area acquisition followed by object-local physical tracing.
-- No dense terrain grid, no per-cell preview geometry and no render-mesh raycasts.
local Scanner = {}
local okSurface, SurfaceSampler = pcall(require, "surface_sampler")
if not okSurface or type(SurfaceSampler) ~= "table" or type(SurfaceSampler.sample) ~= "function" then
  SurfaceSampler = nil
end

local STEP = 2.0
local TRACE_STEP = 0.55
local MAX_SEED_HEIGHT = 5.2
local DIAG=0.7071067812
local DIRECTIONS = {
  {x=1,z=0,dx=1,dz=0,index=1},
  {x=DIAG,z=DIAG,dx=1,dz=1,index=2},
  {x=0,z=1,dx=0,dz=1,index=3},
  {x=-DIAG,z=DIAG,dx=-1,dz=1,index=4},
  {x=-1,z=0,dx=-1,dz=0,index=5},
  {x=-DIAG,z=-DIAG,dx=-1,dz=-1,index=6},
  {x=0,z=-1,dx=0,dz=-1,index=7},
  {x=DIAG,z=-DIAG,dx=1,dz=-1,index=8}
}

local function clamp(v,a,b) return math.max(a,math.min(b,v)) end
local function cellKey(ix,iz) return tostring(ix)..":"..tostring(iz) end

local function raycast(origin,direction,length)
  if not physics or not physics.raycastTrack then return nil end
  local point,normal=vec3(),vec3()
  local ok,distance=pcall(physics.raycastTrack,origin,direction,length,point,normal,false,false)
  if not ok or type(distance)~="number" or distance<0 then return nil end
  return {x=point.x,y=point.y,z=point.z,nx=normal.x,ny=normal.y,nz=normal.z}
end

local function flatDistance(a,b)
  local dx,dz=a.x-b.x,a.z-b.z
  return math.sqrt(dx*dx+dz*dz)
end

function Scanner.new()
  return {
    phase="idle",progress=0,reason=nil,bounds=nil,
    nx=0,nz=0,ix=1,iz=1,scanIndex=0,total=0,
    scanX=0,scanZ=0,scanAnimTime=0,
    ground={},cells={},walls={},poles={},previewEdges={},
    traceObjects={},traceObjectIndex=1,traceState=nil,
    groundSamples=0,groundHits=0,sweptCells=0,physicsRayHits=0,
    rayCount=0,rejectedHeight=0,sceneMeshCount=0,sceneRayHits=0
  }
end

local function worldAt(s,ix,iz)
  return s.bounds.minX+(ix-1)*STEP,s.bounds.minZ+(iz-1)*STEP
end

local function nearbyGround(s,ix,iz)
  local row=s.ground[iz]
  local y=row and row[ix-1]
  if y then return y end
  row=s.ground[iz-1]
  y=row and row[ix]
  if y then return y end
  row=s.ground[iz]
  y=row and row[ix+1]
  if y then return y end
  row=s.ground[iz+1]
  y=row and row[ix]
  return y or s.seedY
end

function Scanner.start(s,bounds,minY,maxY,route,loopRoute,seedPosition)
  if not bounds or type(bounds.minX)~="number" or type(bounds.maxX)~="number"
      or type(bounds.minZ)~="number" or type(bounds.maxZ)~="number"
      or bounds.maxX<=bounds.minX or bounds.maxZ<=bounds.minZ then
    s.phase="error"; s.reason="Некорректные границы области сканирования"; return false
  end
  if not physics or not physics.raycastTrack or not SurfaceSampler then
    s.phase="error"; s.reason="Общий физический механизм определения поверхности недоступен"; return false
  end

  s.bounds={minX=bounds.minX,maxX=bounds.maxX,minZ=bounds.minZ,maxZ=bounds.maxZ}
  s.nx=math.max(2,math.floor((bounds.maxX-bounds.minX)/STEP)+1)
  s.nz=math.max(2,math.floor((bounds.maxZ-bounds.minZ)/STEP)+1)
  s.total=s.nx*s.nz
  if s.total<=0 or s.total>180000 then
    s.phase="error"; s.reason="Область сканирования слишком велика"; return false
  end

  local reference=tonumber(minY)
  if not reference or reference~=reference or math.abs(reference)>100000 then
    reference=seedPosition and tonumber(seedPosition.y) or 0
  end
  if seedPosition and tonumber(seedPosition.y) then reference=seedPosition.y end
  s.seedY=reference

  s.ground={}; s.cells={}; s.walls={}; s.poles={}; s.previewEdges={}
  s.traceObjects={}; s.traceObjectIndex=1; s.traceState=nil
  s.scanIndex=0; s.progress=0; s.ix=1; s.iz=1
  s.scanX,s.scanZ=worldAt(s,1,1)
  s.scanAnimTime=0
  s.groundSamples=0; s.groundHits=0; s.sweptCells=0
  s.physicsRayHits=0; s.rayCount=0; s.rejectedHeight=0
  s.sceneMeshCount=0; s.sceneRayHits=0
  s.phase="sweeping"; s.reason=nil
  return true
end

local function sampleObstacleCell(s,ix,iz)
  s.sweptCells=s.sweptCells+1
  local x,z=worldAt(s,ix,iz)
  local referenceY=nearbyGround(s,ix,iz)
  local groundY=SurfaceSampler.sample(x,referenceY,z)
  -- If this cell is on a noticeably higher/lower terrace than the previous
  -- sample, retry the same shared sampler around the local height datum.
  if not groundY then groundY=SurfaceSampler.sample(x,referenceY+8.0,z) end
  if not groundY then groundY=SurfaceSampler.sample(x,referenceY-8.0,z) end
  s.groundSamples=s.groundSamples+1
  if not groundY then
    s.ground[iz]=s.ground[iz] or {}
    s.ground[iz][ix]=nil
    return
  end
  s.groundHits=s.groundHits+1
  s.ground[iz]=s.ground[iz] or {}
  s.ground[iz][ix]=groundY

  -- One low body-height scan plane, eight directions. A seed is recorded
  -- only for a real vertical physical collider hit.
  for _,d in ipairs(DIRECTIONS) do
    local origin=vec3(x-d.x*1.2,groundY+0.85,z-d.z*1.2)
    local h=raycast(origin,vec3(d.x,0,d.z),2.4)
    s.rayCount=s.rayCount+1
    if h then
      s.physicsRayHits=s.physicsRayHits+1
      if h.y>=groundY+0.10 and h.y<=groundY+MAX_SEED_HEIGHT
          and math.abs(h.ny or 0)<=0.45 then
        local key=cellKey(ix,iz)
        local c=s.cells[key]
        if not c then
          c={ix=ix,iz=iz,x=x,z=z,groundY=groundY,samples={},hits=0}
          s.cells[key]=c
        end
        c.hits=c.hits+1
        c.samples[#c.samples+1]={
          x=h.x,y=h.y,z=h.z,nx=h.nx or 0,ny=h.ny or 0,nz=h.nz or 0,
          dirIndex=d.index,groundY=groundY
        }
      else
        s.rejectedHeight=s.rejectedHeight+1
      end
    end
  end
end

local function componentList(s)
  local seen,all={},{}
  for key,seed in pairs(s.cells) do
    if not seen[key] then
      local queue={seed}; seen[key]=true
      local comp={}; local head=1
      while head<=#queue do
        local c=queue[head]; head=head+1; comp[#comp+1]=c
        for dz=-1,1 do
          for dx=-1,1 do
            if dx~=0 or dz~=0 then
              local nk=cellKey(c.ix+dx,c.iz+dz)
              local n=s.cells[nk]
              if n and not seen[nk] then
                seen[nk]=true; queue[#queue+1]=n
              end
            end
          end
        end
      end
      all[#all+1]=comp
    end
  end
  return all
end

local function prepareTraceObjects(s)
  local objects={}
  for _,comp in ipairs(componentList(s)) do
    local minX,maxX,minZ,maxZ=math.huge,-math.huge,math.huge,-math.huge
    local sx,sz,sy,n,nx,nz=0,0,0,0,0,0
    local normalQuadrants,best={},nil
    for _,c in ipairs(comp) do
      for _,p in ipairs(c.samples or {}) do
        minX=math.min(minX,p.x); maxX=math.max(maxX,p.x)
        minZ=math.min(minZ,p.z); maxZ=math.max(maxZ,p.z)
        sx=sx+p.x; sz=sz+p.z; sy=sy+p.y; n=n+1
        nx=nx+p.nx; nz=nz+p.nz
        local quadrant=(p.nx>=0 and 1 or 0)+(p.nz>=0 and 2 or 0)
        normalQuadrants[quadrant]=true
        if not best or math.abs(p.nx)+math.abs(p.nz)>math.abs(best.nx)+math.abs(best.nz) then best=p end
      end
    end
    local quadrantCount=0
    for _ in pairs(normalQuadrants) do quadrantCount=quadrantCount+1 end
    if n>0 and best then
      local extent=math.max(maxX-minX,maxZ-minZ)
      local ax,az=best.nx,best.nz
      local l=math.sqrt(ax*ax+az*az)
      if l<0.15 then ax,az=nx,nz; l=math.sqrt(ax*ax+az*az) end
      if l<0.001 then ax,az=1,0 else ax,az=ax/l,az/l end
      objects[#objects+1]={
        kind=(extent<=1.65 and quadrantCount>=3) and "pole" or "wall",
        seed={x=best.x,y=best.y,z=best.z,nx=ax,ny=best.ny or 0,nz=az,groundY=best.groundY or sy/n},
        centerX=sx/n,centerZ=sz/n,centerY=sy/n,extent=extent,
        minX=minX,maxX=maxX,minZ=minZ,maxZ=maxZ
      }
    end
  end
  table.sort(objects,function(a,b)
    if a.centerZ==b.centerZ then return a.centerX<b.centerX end
    return a.centerZ<b.centerZ
  end)
  s.traceObjects=objects
  s.traceObjectIndex=1; s.traceState=nil
  s.walls={}; s.poles={}
end

local function validPhysicalHit(h,gy)
  return h and h.y>=gy+0.10 and h.y<=gy+MAX_SEED_HEIGHT
    and math.abs(h.ny or 0)<=0.45
end

local function beginTrace(o)
  if o.kind=="pole" then
    return {kind="pole",step=1,points={},centerX=o.centerX,centerZ=o.centerZ,
      scanY=o.centerY,gy=o.seed.groundY}
  end
  local p=o.seed
  return {
    kind="wall",seed=p,gy=p.groundY,scanY=p.y,
    neg={{x=p.x,y=p.y,z=p.z,nx=p.nx,nz=p.nz}},
    pos={{x=p.x,y=p.y,z=p.z,nx=p.nx,nz=p.nz}},
    side=-1,nx=p.nx,nz=p.nz,miss=0,steps=0,done=false
  }
end

-- Four physical face contacts define four corners. No synthetic cross,
-- radial 36-point polygon or decorative square around an unverified seed.
local function poleStep(s,o,st)
  local dirs={
    {x=1,z=0},{x=-1,z=0},{x=0,z=1},{x=0,z=-1}
  }
  if st.step>4 then
    if #st.points==4 then
      local minX,maxX,minZ,maxZ,y=math.huge,-math.huge,math.huge,-math.huge,0
      for _,p in ipairs(st.points) do
        minX=math.min(minX,p.x); maxX=math.max(maxX,p.x)
        minZ=math.min(minZ,p.z); maxZ=math.max(maxZ,p.z); y=y+p.y
      end
      if maxX-minX>=0.12 and maxZ-minZ>=0.12 then
        y=y/4
        s.poles[#s.poles+1]={
          {x=minX,y=y,z=minZ},{x=maxX,y=y,z=minZ},
          {x=maxX,y=y,z=maxZ},{x=minX,y=y,z=maxZ},
          {x=minX,y=y,z=minZ}
        }
      end
    end
    return true
  end
  local d=dirs[st.step]
  local origin=vec3(st.centerX+d.x*1.6,st.scanY,st.centerZ+d.z*1.6)
  local h=raycast(origin,vec3(-d.x,0,-d.z),3.2)
  s.rayCount=s.rayCount+1
  if validPhysicalHit(h,st.gy) and math.abs((h.nx or 0)*d.x+(h.nz or 0)*d.z)>=0.30 then
    st.points[#st.points+1]=h
  end
  st.step=st.step+1
  return false
end

local function wallStep(s,o,st)
  if st.done then return true end
  local path=st.side<0 and st.neg or st.pos
  local last=path[#path]
  local tx,tz=-st.nz*st.side,st.nx*st.side
  local x,z=last.x+tx*TRACE_STEP,last.z+tz*TRACE_STEP
  local h=raycast(vec3(x+st.nx*1.25,st.scanY,z+st.nz*1.25),
    vec3(-st.nx,0,-st.nz),2.5)
  s.rayCount=s.rayCount+1
  if validPhysicalHit(h,st.gy)
      and math.abs((h.nx or 0)*st.nx+(h.nz or 0)*st.nz)>=0.20 then
    local distance=flatDistance(h,last)
    if distance<=0.72 and math.abs(h.y-last.y)<=0.85 then
      path[#path+1]={x=h.x,y=h.y,z=h.z,nx=h.nx or st.nx,nz=h.nz or st.nz}
      st.miss=0
      if #path>=10 and flatDistance(h,path[1])<=0.55 then
        st.closed=true
        st.done=true
      end
      local nx,nz=h.nx or st.nx,h.nz or st.nz
      local l=math.sqrt(nx*nx+nz*nz)
      if l>0.15 then
        nx,nz=nx/l,nz/l
        if nx*st.nx+nz*st.nz<0 then nx,nz=-nx,-nz end
        st.nx,st.nz=nx,nz
      end
    else
      st.miss=st.miss+1
    end
  else
    st.miss=st.miss+1
  end

  if st.miss>=3 then
    if st.side<0 then
      st.side=1; st.miss=0; st.nx,st.nz=o.seed.nx,o.seed.nz
    else
      st.done=true
    end
  end
  st.steps=st.steps+1
  if st.steps>=700 then st.done=true end

  if st.done then
    if st.closed then
      -- A short closed trace is a compact object (typically a post/pillar),
      -- not a wall to be rendered as a circular scribble. Use its measured
      -- physical hit extents to draw a four-corner outline.
      local minX,maxX,minZ,maxZ,sumY,n=math.huge,-math.huge,math.huge,-math.huge,0,0
      for _,pathPoints in ipairs({st.neg,st.pos}) do
        for _,p in ipairs(pathPoints) do
          minX=math.min(minX,p.x); maxX=math.max(maxX,p.x)
          minZ=math.min(minZ,p.z); maxZ=math.max(maxZ,p.z)
          sumY=sumY+p.y; n=n+1
        end
      end
      local width,depth=maxX-minX,maxZ-minZ
      if n>0 and width>=0.12 and depth>=0.12 and width<=3.5 and depth<=3.5 then
        local y=sumY/n
        s.poles[#s.poles+1]={
          {x=minX,y=y,z=minZ},{x=maxX,y=y,z=minZ},
          {x=maxX,y=y,z=maxZ},{x=minX,y=y,z=maxZ},
          {x=minX,y=y,z=minZ}
        }
      end
    else
      local out={}
      for i=#st.neg,1,-1 do out[#out+1]=st.neg[i] end
      for i=2,#st.pos do out[#out+1]=st.pos[i] end
      local length=0
      for i=2,#out do length=length+flatDistance(out[i],out[i-1]) end
      if #out>=3 and length>=0.8 then s.walls[#s.walls+1]=out end
    end
    return true
  end
  return false
end

local function pointSegmentDistanceSquared(px,pz,a,b)
  local dx,dz=b.x-a.x,b.z-a.z
  local l2=dx*dx+dz*dz
  local t=l2>0.000001 and clamp(((px-a.x)*dx+(pz-a.z)*dz)/l2,0,1) or 0
  local ex,ez=px-(a.x+dx*t),pz-(a.z+dz*t)
  return ex*ex+ez*ez
end

local function seedAlreadyTraced(s,o)
  for _,path in ipairs(s.walls) do
    for i=1,#path-1 do
      local a,b=path[i],path[i+1]
      local nd=math.abs((o.seed.nx or 0)*(a.nx or 0)+(o.seed.nz or 0)*(a.nz or 0))
      if nd>=0.72 and pointSegmentDistanceSquared(o.seed.x,o.seed.z,a,b)<=0.55*0.55 then
        return true
      end
    end
  end
  return false
end

local function traceStep(s)
  local o=s.traceObjects[s.traceObjectIndex or 1]
  if not o then s.phase="done"; s.progress=1; return false end
  if not s.traceState then
    if o.kind=="wall" and seedAlreadyTraced(s,o) then
      s.traceObjectIndex=s.traceObjectIndex+1
      return true
    end
    s.traceState=beginTrace(o)
  end
  local done
  if o.kind=="pole" then done=poleStep(s,o,s.traceState)
  else done=wallStep(s,o,s.traceState) end
  if done then
    s.traceObjectIndex=s.traceObjectIndex+1
    s.traceState=nil
  end
  return true
end

function Scanner.update(s,budget,frameDt)
  if s.phase~="sweeping" and s.phase~="tracing" then return end
  local dt=tonumber(frameDt) or 0.016
  dt=math.max(0,math.min(0.1,dt))
  s.scanAnimTime=(s.scanAnimTime or 0)+dt

  if s.phase=="sweeping" then
    -- A coarse 4 m sweep avoids the old dense grid. Process a small fixed
    -- batch each frame so a full-area scan finishes promptly without a
    -- single-frame burst of physics casts.
    local count=16
    local done=0
    while done<count and s.scanIndex<s.total do
      local nextIndex=s.scanIndex+1
      local ix=((nextIndex-1)%s.nx)+1
      local iz=math.floor((nextIndex-1)/s.nx)+1
      sampleObstacleCell(s,ix,iz)
      s.scanIndex=nextIndex
      local following=math.min(s.scanIndex+1,s.total)
      local fx=((following-1)%s.nx)+1
      local fz=math.floor((following-1)/s.nx)+1
      s.scanX,s.scanZ=worldAt(s,fx,fz)
      done=done+1
    end
    s.progress=math.min(1,s.scanIndex/math.max(1,s.total))
    if s.scanIndex>=s.total then
      prepareTraceObjects(s)
      s.phase="tracing"
      s.scanIndex=0
      s.total=math.max(1,#s.traceObjects)
      s.progress=0
    end
    return
  end

  local count=math.min(16,math.max(8,math.floor(tonumber(budget) or 16)))
  local done=0
  while done<count and s.phase=="tracing" do
    if not traceStep(s) then break end
    done=done+1
  end
  if s.phase=="done" then
    s.progress=1
    return
  end
  local current=s.traceObjects[s.traceObjectIndex or 1]
  if current then s.scanX,s.scanZ=current.centerX,current.centerZ end
  s.progress=math.min(1,((s.traceObjectIndex or 1)-1)/math.max(1,#s.traceObjects))
end

function Scanner.results(s)
  return s.walls,s.poles,s.phase,s.progress,s.reason
end

function Scanner.stats(s)
  return s.sceneMeshCount or 0,s.sceneRayHits or 0,s.physicsRayHits or 0,
    s.groundSamples or 0,s.groundHits or 0,s.sweptCells or 0
end

function Scanner.previewEdges(s)
  return s.previewEdges
end

return Scanner
