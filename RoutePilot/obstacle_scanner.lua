-- Two-pass full-area obstacle scanner.
-- Pass one locates object seeds across the map; pass two traces each wall or pole
-- directly against physics collision surfaces. No route corridor is required.
local Scanner = {}
local okSurface,SurfaceSampler=pcall(require,"surface_sampler")
if not okSurface or type(SurfaceSampler)~="table" or type(SurfaceSampler.sample)~="function" then
  SurfaceSampler=nil
end
local STEP = 0.5 -- Keep sub-meter seed spacing for narrow posts and wall edges.
-- Eight evenly distributed horizontal casts. dx/dz are grid-neighbour
-- offsets; x/z are normalized world-space ray directions.
local DIRECTIONS = {
  {x=1,z=0,dx=1,dz=0,index=1},
  {x=0.7071067812,z=0.7071067812,dx=1,dz=1,index=2},
  {x=0,z=1,dx=0,dz=1,index=3},
  {x=-0.7071067812,z=0.7071067812,dx=-1,dz=1,index=4},
  {x=-1,z=0,dx=-1,dz=0,index=5},
  {x=-0.7071067812,z=-0.7071067812,dx=-1,dz=-1,index=6},
  {x=0,z=-1,dx=0,dz=-1,index=7},
  {x=0.7071067812,z=-0.7071067812,dx=1,dz=-1,index=8}
}
local function clamp(v,a,b) return math.max(a,math.min(b,v)) end
local function cellKey(ix,iz) return tostring(ix)..":"..tostring(iz) end
local function vertexKey(x,z) return tostring(x)..":"..tostring(z) end
local function edgeKey(ax,az,bx,bz)
  local a,b=vertexKey(ax,az),vertexKey(bx,bz)
  if a<b then return a.."|"..b end
  return b.."|"..a
end
local function raycast(origin,direction,length)
  if not physics or not physics.raycastTrack then return nil end
  local point,normal=vec3(),vec3()
  local ok,distance=pcall(physics.raycastTrack,origin,direction,length,point,normal,false,false)
  if not ok or type(distance)~="number" or distance<0 then return nil end
  return {x=point.x,y=point.y,z=point.z,nx=normal.x,ny=normal.y,nz=normal.z}
end

-- Obstacle detection uses only physics.raycastTrack(): it returns actual
-- physics-surface hits and cannot mistake transparent render-only meshes for
-- collision boundaries.
local function obstacleRaycasts(origin,direction,length)
  local hit=raycast(origin,direction,length)
  if not hit then return nil end
  hit.distance=math.sqrt((hit.x-origin.x)^2+
    (hit.y-origin.y)^2+(hit.z-origin.z)^2)
  return hit
end
function Scanner.new()
  return {phase="idle",progress=0,ground={},cells={},walls={},poles={},
    previewEdges={},previewEdgeCount=0,bounds=nil,nx=0,nz=0,ix=1,iz=1,
    scanIndex=0,total=0,scanX=0,scanZ=0,scanLineZ=0,scanLineX=0,scanLineTargetZ=0,scanLineTargetX=0,scanLineClock=0,scanAnimTime=0,scanCells={},reason=nil,sceneMeshes=nil,
    hitMeshRef=nil,sceneMeshCount=0,sceneRayHits=0,physicsRayHits=0,
    groundSamples=0,groundHits=0,sweptCells=0,seedY=0,rayCount=0,rejectedHeight=0,traceObjects={},traceObjectIndex=1,traceState=nil}
end
local function worldAt(s,ix,iz)
  return s.bounds.minX+(ix-1)*STEP,s.bounds.minZ+(iz-1)*STEP
end

function Scanner.start(s,bounds,minY,maxY,route,loopRoute,seedPosition)
  if not bounds or type(bounds.minX)~="number" or type(bounds.maxX)~="number"
      or type(bounds.minZ)~="number" or type(bounds.maxZ)~="number"
      or bounds.maxX<=bounds.minX or bounds.maxZ<=bounds.minZ then
    s.phase="error"; s.reason="Некорректные границы области сканирования"; return false
  end
  if not physics or not physics.raycastTrack or not SurfaceSampler then
    s.phase="error"; s.reason="Общий механизм съёма поверхности недоступен"; return false
  end
  -- The scanner uses physical track collision raycasts only; render meshes
  -- are intentionally excluded so transparent/decorative objects cannot pass.
  s.sceneMeshes=nil
  s.hitMeshRef=nil
  s.sceneMeshCount=0
  s.sceneRayHits=0
  s.physicsRayHits=0
  s.groundSamples=0
  s.groundHits=0
  s.sweptCells=0
  s.rayCount=0; s.rejectedHeight=0; s.traceObjects={}; s.traceObjectIndex=1; s.traceState=nil
  s.bounds={minX=bounds.minX,maxX=bounds.maxX,minZ=bounds.minZ,maxZ=bounds.maxZ}
  s.nx=math.max(2,math.floor((bounds.maxX-bounds.minX)/STEP)+1)
  s.nz=math.max(2,math.floor((bounds.maxZ-bounds.minZ)/STEP)+1)
  s.ground={}; s.cells={}; s.walls={}; s.poles={}
  s.previewEdges={}; s.previewEdgeCount=0
  -- Do not allocate and sort hundreds of thousands of per-cell tables at
  -- scan start. Grid coordinates are derived from scanIndex on demand.
  s.scanCells=nil
  s.total=s.nx*s.nz
  if s.total==0 or s.total>600000 then
    s.phase="error"; s.reason="Область слишком велика для безопасного полного сканирования"; return false
  end
  s.seedY=(seedPosition and seedPosition.y) or minY or 0
  s.ix=1; s.iz=1; s.scanIndex=0
  s.scanX,s.scanZ=worldAt(s,1,1)
  s.scanLineZ=bounds.minZ
  s.scanLineX=bounds.minX
  s.scanLineTargetZ=bounds.minZ
  s.scanLineTargetX=bounds.minX
  s.scanLineClock=0
  s.scanAnimTime=0
  s.phase="ground"; s.progress=0; s.reason=nil
  return true
end
local function groundReference(s,ix,iz)
  -- A single already measured neighbor is enough to track gradual terrain
  -- changes without sorting rings of samples for every grid cell.
  local row=s.ground[iz]
  local y=row and row[ix-1]
  if y then return y end
  row=s.ground[iz-1]
  y=row and row[ix]
  if y then return y end
  y=row and row[ix-1]
  return y or s.seedY
end
local function sampleGround(s,cell)
  local x,z=worldAt(s,cell.ix,cell.iz)
  -- Ground height propagates from the player's actual local terrain height.
  -- No AI centerline or saved side boundaries are required.
  local referenceY=groundReference(s,cell.ix,cell.iz)
  local groundY=SurfaceSampler.sample(x,referenceY,z)
  s.groundSamples=s.groundSamples+1
  s.ground[cell.iz]=s.ground[cell.iz] or {}
  if groundY then
    s.groundHits=s.groundHits+1
    s.ground[cell.iz][cell.ix]=groundY
  else
    s.ground[cell.iz][cell.ix]=nil
  end
end
local function localGround(s,ix,iz)
  local row=s.ground[iz]
  return row and row[ix] or nil
end
-- Per-cell preview edges produced thousands of tiny square segments and
-- forced the transparent render callback to redraw them every frame.
-- Final geometry is rendered once as merged object contours after scanning.
local function updateCellPreview(s,c)
  return
end
local function localTerrainSpread(s,ix,iz)
  local values={}
  for dz=-2,2 do
    for dx=-2,2 do
      if math.max(math.abs(dx),math.abs(dz))>=1 then
        local row=s.ground[iz+dz]
        local y=row and row[ix+dx]
        if y then values[#values+1]=y end
      end
    end
  end
  if #values<6 then return 0 end
  table.sort(values)
  local low=values[math.max(1,math.floor(#values*0.20))]
  local high=values[math.min(#values,math.ceil(#values*0.80))]
  return high-low
end

local function addObstacleSample(s,ix,iz,hit,gy,d)
  local k=cellKey(ix,iz); local c=s.cells[k]
  if not c then local x,z=worldAt(s,ix,iz); c={ix=ix,iz=iz,x=x,z=z,groundY=gy,samples={},hits=0}; s.cells[k]=c end
  c.hits=c.hits+1
  c.samples[#c.samples+1]={x=hit.x,y=hit.y,z=hit.z,nx=hit.nx or 0,ny=hit.ny or 0,nz=hit.nz or 0,dirIndex=d.index,groundY=gy}
end
-- Pass one: one low scan plane across the complete map, producing object seeds.
local function sampleObstacleCell(s,ix,iz)
  local x,z=worldAt(s,ix,iz); local gy=localGround(s,ix,iz); if not gy then return end
  for _,d in ipairs(DIRECTIONS) do
    local h=obstacleRaycasts(vec3(x-d.x*0.9,gy+0.85,z-d.z*0.9),vec3(d.x,0,d.z),1.8)
    s.rayCount=(s.rayCount or 0)+1
    if h then
      s.physicsRayHits=s.physicsRayHits+1
      if h.y>=gy+0.10 and h.y<=gy+5.2 and math.abs(h.ny or 0)<=0.45 then
        addObstacleSample(s,ix,iz,h,gy,d)
      else
        s.rejectedHeight=(s.rejectedHeight or 0)+1
      end
    end
  end
end
local function componentList(s)
  local seen,all={},{}
  for k,seed in pairs(s.cells) do if not seen[k] then
    local q={seed}; seen[k]=true; local comp={}; local head=1
    while head<=#q do
      local c=q[head]; head=head+1; comp[#comp+1]=c
      for _,d in ipairs(DIRECTIONS) do local nk=cellKey(c.ix+d.dx,c.iz+d.dz); local n=s.cells[nk]
        if n and not seen[nk] then seen[nk]=true; q[#q+1]=n end
      end
    end
    all[#all+1]=comp
  end end
  return all
end
local function prepareTraceObjects(s)
  s.traceObjects={}
  for _,comp in ipairs(componentList(s)) do
    local minX,maxX,minZ,maxZ=math.huge,-math.huge,math.huge,-math.huge
    local sx,sz,sy,nx,nz,n=0,0,0,0,0,0; local dirs,best={},nil
    for _,c in ipairs(comp) do for _,p in ipairs(c.samples or {}) do
      minX=math.min(minX,p.x); maxX=math.max(maxX,p.x); minZ=math.min(minZ,p.z); maxZ=math.max(maxZ,p.z)
      sx=sx+p.x; sz=sz+p.z; sy=sy+(p.groundY or c.groundY or 0); nx=nx+p.nx; nz=nz+p.nz; n=n+1
      -- Classify posts by actual collider-normal directions, not by the
      -- directions of the probe rays. A short straight wall remains a wall.
      local normalQuadrant=(p.nx>=0 and 1 or 0)+(p.nz>=0 and 2 or 0)
      dirs[normalQuadrant]=true
      if not best or math.abs(p.nx)+math.abs(p.nz)>math.abs(best.nx)+math.abs(best.nz) then best=p end
    end end
    local dc=0; for _ in pairs(dirs) do dc=dc+1 end
    if n>0 and best then
      local ex=math.max(maxX-minX,maxZ-minZ); local ax,az=best.nx,best.nz; local l=math.sqrt(ax*ax+az*az)
      if l<0.15 then ax,az=nx,nz; l=math.sqrt(ax*ax+az*az) end
      if l<0.001 then ax,az=1,0 else ax,az=ax/l,az/l end
      s.traceObjects[#s.traceObjects+1]={kind=(ex<=1.0 and dc>=3) and "pole" or "wall",
        seed={x=best.x,y=best.y,z=best.z,nx=ax,ny=best.ny or 0,nz=az,groundY=best.groundY or sy/n},
        centerX=sx/n,centerZ=sz/n,extent=ex}
    end
  end
  s.traceObjectIndex=1; s.traceState=nil; s.walls={}; s.poles={}
end
local function validTraceHit(h,gy,nx,nz)
  return h and h.y>=gy+0.10 and h.y<=gy+5.2
    and math.abs(h.ny or 0)<=0.45
    and math.abs((h.nx or 0)*nx+(h.nz or 0)*nz)>=0.30
end
local function beginTrace(o)
  local p=o.seed
  if o.kind=="pole" then return {kind="pole",angle=0,points={},cx=o.centerX,cz=o.centerZ,gy=p.groundY,scanY=p.y} end
  return {kind="wall",seed=p,gy=p.groundY,
    neg={{x=p.x,y=p.y,z=p.z,nx=p.nx,nz=p.nz}},
    pos={{x=p.x,y=p.y,z=p.z,nx=p.nx,nz=p.nz}},
    side=-1,miss=0,step=0,nx=p.nx,nz=p.nz,scanY=p.y,done=false}
end
-- Radial probes acquire every side of a post from actual collider contacts.
local function poleStep(s,o,st)
  if st.angle>=360 then
    table.sort(st.points,function(a,b) return a.angle<b.angle end)
    if #st.points>=24 then
      table.sort(st.points,function(a,b) return a.angle<b.angle end)
      local maxGap=0
      for i=1,#st.points do
        local nextAngle=st.points[i+1] and st.points[i+1].angle or (st.points[1].angle+360)
        maxGap=math.max(maxGap,nextAngle-st.points[i].angle)
      end
      if maxGap<=30 then
        local path={}
        for _,p in ipairs(st.points) do path[#path+1]={x=p.x,y=p.y,z=p.z} end
        local p=path[1]; path[#path+1]={x=p.x,y=p.y,z=p.z}
        s.poles[#s.poles+1]=path
      end
    end
    return true
  end
  local a=math.rad(st.angle); local dx,dz=math.cos(a),math.sin(a)
  local r=math.max(1.0,math.min(2.0,o.extent+0.9))
  local h=obstacleRaycasts(vec3(st.cx+dx*r,st.scanY,st.cz+dz*r),vec3(-dx,0,-dz),r*2)
  s.rayCount=(s.rayCount or 0)+1
  if validTraceHit(h,st.gy,dx,dz) then
    st.points[#st.points+1]={x=h.x,y=h.y,z=h.z,angle=st.angle}
  end
  st.angle=st.angle+10
  return false
end
-- Follow each wall face in both tangent directions; re-acquire after corners.
local function wallStep(s,o,st)
  if st.done then return true end
  local path=st.side<0 and st.neg or st.pos; local last=path[#path]
  local tx,tz=-st.nz*st.side,st.nx*st.side
  local x,z=last.x+tx*0.35,last.z+tz*0.35
  local h=obstacleRaycasts(vec3(x+st.nx*1.25,st.scanY,z+st.nz*1.25),vec3(-st.nx,0,-st.nz),2.5)
  s.rayCount=(s.rayCount or 0)+1
  if validTraceHit(h,st.gy,st.nx,st.nz) then
    st.miss=0
    local segmentLength=math.sqrt((h.x-last.x)^2+(h.z-last.z)^2)
    local faceDot=math.abs((h.nx or st.nx)*st.nx+(h.nz or st.nz)*st.nz)
    -- Only connect adjacent contacts on the same physical face. Large gaps
    -- are left empty rather than bridged by a line floating through space.
    if segmentLength>0.08 and segmentLength<=0.48 and faceDot>=0.65 then
      path[#path+1]={x=h.x,y=h.y,z=h.z,nx=h.nx or st.nx,nz=h.nz or st.nz}
    else
      -- A discontinuity or face switch is not bridged. End this direction
      -- instead of repeatedly probing from the old point or drawing in air.
      if st.side<0 then
        st.side=1; st.miss=0; st.nx,st.nz=o.seed.nx,o.seed.nz
      else
        st.done=true
      end
    end
    local nx,nz=h.nx or st.nx,h.nz or st.nz; local l=math.sqrt(nx*nx+nz*nz)
    if l>0.15 then nx,nz=nx/l,nz/l; if nx*st.nx+nz*st.nz<0 then nx,nz=-nx,-nz end; st.nx,st.nz=nx,nz end
  else
    st.miss=st.miss+1
    if st.miss>=3 then if st.side<0 then st.side=1; st.miss=0; st.nx,st.nz=o.seed.nx,o.seed.nz else st.done=true end end
  end
  st.step=st.step+1; if st.step>=900 then st.done=true end
  if st.done then
    local out={}; for i=#st.neg,1,-1 do out[#out+1]=st.neg[i] end
    for i=2,#st.pos do out[#out+1]=st.pos[i] end
    local length=0
    for i=2,#out do
      length=length+math.sqrt((out[i].x-out[i-1].x)^2+(out[i].z-out[i-1].z)^2)
    end
    if #out>=2 and length>=0.25 then s.walls[#s.walls+1]=out end
    return true
  end
  return false
end
local function pointSegmentDistanceSquared(px,pz,a,b)
  local dx,dz=b.x-a.x,b.z-a.z
  local length2=dx*dx+dz*dz
  local t=length2>0.000001 and clamp(((px-a.x)*dx+(pz-a.z)*dz)/length2,0,1) or 0
  local qx,qz=a.x+dx*t,a.z+dz*t
  local ex,ez=px-qx,pz-qz
  return ex*ex+ez*ez
end
local function traceStep(s)
  local o=s.traceObjects[s.traceObjectIndex or 1]
  if not o then s.phase="done"; s.progress=1; return false end
  if not s.traceState then
    -- Neighboring seed cells on the same physical face are one wall, not
    -- separate tiny box-like outlines. Skip only near-identical face points.
    local covered=false
    for _,path in ipairs(s.walls or {}) do
      for i=1,#path-1 do
        local a,b=path[i],path[i+1]
        local nd=math.abs((o.seed.nx or 0)*(a.nx or 0)+(o.seed.nz or 0)*(a.nz or 0))
        if nd>=0.85 and pointSegmentDistanceSquared(o.seed.x,o.seed.z,a,b)<=0.16*0.16 then
          covered=true; break
        end
      end
      if covered then break end
    end
    if covered then s.traceObjectIndex=s.traceObjectIndex+1; return true end
    s.traceState=beginTrace(o)
  end
  local done
  if o.kind=="pole" then done=poleStep(s,o,s.traceState) else done=wallStep(s,o,s.traceState) end
  if done then s.traceObjectIndex=s.traceObjectIndex+1; s.traceState=nil end
  return true
end
function Scanner.update(s,budget,frameDt)
  if s.phase~="ground" and s.phase~="sweeping" and s.phase~="tracing" then return end
  -- Hard cap physical work per frame. The old 48-cell batch could issue
  -- hundreds of physics raycasts in one frame and freeze the simulation.
  budget=math.min(1,math.max(1,math.floor(budget or 1)))
  local dt=tonumber(frameDt) or 0.016; dt=math.max(0,math.min(0.1,dt))
  s.scanAnimTime=(s.scanAnimTime or 0)+dt
  if s.phase=="tracing" then
    local n=0
    while n<budget and s.phase=="tracing" do if not traceStep(s) then break end; n=n+1 end
    local current=s.traceObjects and s.traceObjects[s.traceObjectIndex or 1]
    if current then s.scanLineTargetX=current.centerX; s.scanLineTargetZ=current.centerZ end
    local blend=1-math.exp(-dt*0.55)
    s.scanLineX=s.scanLineX+(s.scanLineTargetX-s.scanLineX)*blend
    s.scanLineZ=s.scanLineZ+(s.scanLineTargetZ-s.scanLineZ)*blend
    s.scanIndex=math.max(0,(s.traceObjectIndex or 1)-1)
    s.progress=math.min(1,s.scanIndex/math.max(1,#(s.traceObjects or {})))
    return
  end
  local done=0
  while done<budget and s.scanIndex<s.total do
    local nextIndex=s.scanIndex+1
    local ix=((nextIndex-1)%s.nx)+1
    local iz=math.floor((nextIndex-1)/s.nx)+1
    if s.phase=="ground" then sampleGround(s,{ix=ix,iz=iz})
    else sampleObstacleCell(s,ix,iz); s.sweptCells=s.sweptCells+1 end
    s.scanIndex=s.scanIndex+1
    local nextIndex=math.min(s.scanIndex+1,s.total)
    local nextIX=((nextIndex-1)%s.nx)+1
    local nextIZ=math.floor((nextIndex-1)/s.nx)+1
    s.scanX,s.scanZ=worldAt(s,nextIX,nextIZ)
    done=done+1
  end
  s.progress=math.min(1,s.scanIndex/math.max(1,s.total))
  s.scanLineTargetX=s.scanX or s.bounds.minX; s.scanLineTargetZ=s.scanZ or s.bounds.minZ
  local blend=1-math.exp(-dt*0.55)
  s.scanLineX=s.scanLineX+(s.scanLineTargetX-s.scanLineX)*blend
  s.scanLineZ=s.scanLineZ+(s.scanLineTargetZ-s.scanLineZ)*blend
  if s.scanIndex>=s.total then
    if s.phase=="ground" then
      s.phase="sweeping"; s.scanIndex=0; s.progress=0
      s.scanX,s.scanZ=worldAt(s,1,1)
      s.scanLineZ=s.bounds.minZ; s.scanLineX=s.bounds.minX
      s.scanLineTargetZ=s.bounds.minZ; s.scanLineTargetX=s.bounds.minX; s.scanLineClock=0
    else
      prepareTraceObjects(s)
      s.phase="tracing"; s.scanIndex=0; s.total=math.max(1,#s.traceObjects); s.progress=0
    end
  end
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
