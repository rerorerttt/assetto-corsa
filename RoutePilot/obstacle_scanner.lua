-- Two-pass full-area obstacle scanner.
-- Pass one locates object seeds across the map; pass two traces each wall or pole
-- directly against physics collision surfaces. No route corridor is required.
local Scanner = {}
local okSurface,SurfaceSampler=pcall(require,"surface_sampler")
if not okSurface or type(SurfaceSampler)~="table" or type(SurfaceSampler.sample)~="function" then
  SurfaceSampler=nil
end
local STEP = 0.5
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
  s.scanCells={}
  for iz=1,s.nz do
    for ix=1,s.nx do
      s.scanCells[#s.scanCells+1]={ix=ix,iz=iz}
    end
  end
  -- Start at the player's known ground elevation and expand outward in
  -- distance order, so each new sample can inherit nearby measured terrain.
  local seedX=(seedPosition and seedPosition.x) or (bounds.minX+bounds.maxX)*0.5
  local seedZ=(seedPosition and seedPosition.z) or (bounds.minZ+bounds.maxZ)*0.5
  table.sort(s.scanCells,function(a,b)
    local ax,az=worldAt(s,a.ix,a.iz)
    local bx,bz=worldAt(s,b.ix,b.iz)
    local da=(ax-seedX)^2+(az-seedZ)^2
    local db=(bx-seedX)^2+(bz-seedZ)^2
    return da<db
  end)
  if #s.scanCells==0 or #s.scanCells>600000 then
    s.phase="error"; s.reason="Область слишком велика для безопасного полного сканирования"; return false
  end
  s.seedY=(seedPosition and seedPosition.y) or minY or 0
  local mapDX,mapDZ=bounds.maxX-bounds.minX,bounds.maxZ-bounds.minZ
  s.maxWallSteps=math.ceil(math.sqrt(mapDX*mapDX+mapDZ*mapDZ)/0.35)+8
  s.ix=1; s.iz=1; s.scanIndex=0; s.total=#s.scanCells
  s.scanX,s.scanZ=worldAt(s,s.scanCells[1].ix,s.scanCells[1].iz)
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
  local values={}
  for radius=1,6 do
    for dz=-radius,radius do
      for dx=-radius,radius do
        if math.max(math.abs(dx),math.abs(dz))==radius then
          local row=s.ground[iz+dz]
          local y=row and row[ix+dx]
          if y then values[#values+1]=y end
        end
      end
    end
    if #values>=5 then break end
  end
  if #values==0 then return s.seedY end
  table.sort(values)
  return values[math.floor((#values+1)*0.5)]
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
  -- A wall or pole can occlude the vertical ground ray directly beneath it.
  -- Use the surrounding ring and its median instead of treating an obstacle
  -- top as the terrain height for the horizontal scan.
  local values={}
  for radius=1,4 do
    for dz=-radius,radius do
      for dx=-radius,radius do
        if math.max(math.abs(dx),math.abs(dz))==radius then
          local row=s.ground[iz+dz]
          local y=row and row[ix+dx]
          if y then values[#values+1]=y end
        end
      end
    end
    if #values>=8 then break end
  end
  if #values==0 then
    local row=s.ground[iz]
    return row and row[ix] or nil
  end
  table.sort(values)
  return values[math.floor((#values+1)*0.5)]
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
  -- Two low horizontal scan planes catch both ground-level barriers and
  -- ordinary walls without sampling roofs or elevated render geometry.
  local scanHeights={0.25,0.85}
  for _,height in ipairs(scanHeights) do
    for _,d in ipairs(DIRECTIONS) do
      local h=obstacleRaycasts(vec3(x-d.x*0.9,gy+height,z-d.z*0.9),vec3(d.x,0,d.z),1.8)
      s.rayCount=(s.rayCount or 0)+1
      if h then
        s.physicsRayHits=s.physicsRayHits+1
        if h.y>=gy+0.05 and h.y<=gy+5.2 then addObstacleSample(s,ix,iz,h,gy,d)
        else s.rejectedHeight=(s.rejectedHeight or 0)+1 end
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
  -- Do not collapse an entire connected wall network into one object/seed.
  -- Build compact local neighborhoods for posts, and independent wall seeds
  -- along the whole scanned area. Every wall seed is later walked in both
  -- directions; duplicate seeds on an already represented wall are suppressed.
  local cells={}
  for _,cell in pairs(s.cells) do cells[#cells+1]=cell end
  table.sort(cells,function(a,b)
    if a.iz==b.iz then return a.ix<b.ix end
    return a.iz<b.iz
  end)

  local poleCandidates={}
  local poleBuckets={}
  for _,cell in ipairs(cells) do
    local samples={}
    local minX,maxX,minZ,maxZ=math.huge,-math.huge,math.huge,-math.huge
    local normalBins={}
    for dz=-2,2 do
      for dx=-2,2 do
        local neighbor=s.cells[cellKey(cell.ix+dx,cell.iz+dz)]
        if neighbor then
          for _,p in ipairs(neighbor.samples or {}) do
            local ddx,ddz=p.x-cell.x,p.z-cell.z
            if ddx*ddx+ddz*ddz<=1.05*1.05 then
              samples[#samples+1]=p
              minX=math.min(minX,p.x); maxX=math.max(maxX,p.x)
              minZ=math.min(minZ,p.z); maxZ=math.max(maxZ,p.z)
              local a=math.atan2(p.nz or 0,p.nx or 0)
              local bin=math.floor((a+math.pi)*4/math.pi)%8
              normalBins[bin]=true
            end
          end
        end
      end
    end
    local binCount=0; for _ in pairs(normalBins) do binCount=binCount+1 end
    local sx,sz,n=0,0,0
    for _,p in ipairs(samples) do sx=sx+p.x; sz=sz+p.z; n=n+1 end
    local width,height=maxX-minX,maxZ-minZ
    -- A post must have contacts on several differently-facing sides and a
    -- compact footprint. A straight wall face cannot satisfy this test.
    if n>=5 and width>=0.18 and height>=0.18
        and math.max(width,height)<=1.45 and binCount>=2 then
      local cx,cz=sx/n,sz/n
      local bx,bz=math.floor(cx/0.5),math.floor(cz/0.5)
      local duplicate=false
      for dz=-1,1 do for dx=-1,1 do
        local bucket=poleBuckets[cellKey(bx+dx,bz+dz)]
        if bucket then
          for _,prior in ipairs(bucket) do
            local ddx,ddz=cx-prior.cx,cz-prior.cz
            if ddx*ddx+ddz*ddz<0.35*0.35 then duplicate=true; break end
          end
        end
        if duplicate then break end
      end if duplicate then break end end
      if not duplicate then
        local half=math.max(width,height)*0.5
        local pole={cx=cx,cz=cz,half=half,gy=cell.groundY or s.seedY}
        poleCandidates[#poleCandidates+1]=pole
        local key=cellKey(bx,bz)
        poleBuckets[key]=poleBuckets[key] or {}
        poleBuckets[key][#poleBuckets[key]+1]=pole
      end
    end
  end

  s.poles={}
  for _,o in ipairs(poleCandidates) do
    local h=o.half
    local y=o.gy+0.08
    s.poles[#s.poles+1]={
      {x=o.cx-h,y=y,z=o.cz-h},{x=o.cx+h,y=y,z=o.cz-h},
      {x=o.cx+h,y=y,z=o.cz+h},{x=o.cx-h,y=y,z=o.cz+h},
      {x=o.cx-h,y=y,z=o.cz-h}
    }
  end

  -- One wall seed per roughly 1.5 m of detected physical boundary. Unlike
  local wallSeeds={}
  -- connected-component classification, this cannot let one nearby post or
  -- junction consume an entire wall and leave its other stretches unvisited.
  local wallSeedBuckets={}
  for _,cell in ipairs(cells) do
    local best=nil
    for _,p in ipairs(cell.samples or {}) do
      if not best or math.abs(p.nx)+math.abs(p.nz)>
          math.abs(best.nx)+math.abs(best.nz) then best=p end
    end
    if best then
      local bx,bz=math.floor(best.x/1.5),math.floor(best.z/1.5)
      local keep=true
      for dz=-1,1 do for dx=-1,1 do
        local bucket=wallSeedBuckets[cellKey(bx+dx,bz+dz)]
        if bucket then
          for _,seed in ipairs(bucket) do
            local ddx,ddz=best.x-seed.x,best.z-seed.z
            local dot=math.abs((best.nx or 0)*(seed.nx or 0)+(best.nz or 0)*(seed.nz or 0))
            local normalGap=math.abs(ddx*(seed.nx or 0)+ddz*(seed.nz or 0))
            local tangentGap=math.abs(-ddx*(seed.nz or 0)+ddz*(seed.nx or 0))
            if dot>=0.80 and normalGap<0.25 and tangentGap<1.5 then
              keep=false; break
            end
          end
        end
        if not keep then break end
      end if not keep then break end end
      -- Keep seeds beside posts too: a wall may meet a post, and its short
      -- remaining stretch must still receive its own physical walk.
      if keep then
        wallSeeds[#wallSeeds+1]=best
        local key=cellKey(bx,bz)
        wallSeedBuckets[key]=wallSeedBuckets[key] or {}
        wallSeedBuckets[key][#wallSeedBuckets[key]+1]=best
      end
    end
  end

  s.traceObjects={}
  for _,p in ipairs(wallSeeds) do
    local ax,az=p.nx or 0,p.nz or 0
    local l=math.sqrt(ax*ax+az*az)
    if l<0.15 then ax,az=1,0 else ax,az=ax/l,az/l end
    s.traceObjects[#s.traceObjects+1]={
      kind="wall",
      seed={x=p.x,y=p.y,z=p.z,nx=ax,ny=p.ny or 0,nz=az,
        groundY=p.groundY or s.seedY},
      centerX=p.x,centerZ=p.z,extent=0
    }
  end
  s.traceObjectIndex=1; s.traceState=nil; s.walls={}
end
local function validTraceHit(h,gy,nx,nz)
  return h and h.y>=gy+0.10 and h.y<=gy+5.2 and math.abs((h.nx or 0)*nx+(h.nz or 0)*nz)>=0.30
end
local function beginTrace(o)
  local p=o.seed
  if o.kind=="pole" then return {kind="pole",angle=0,points={},cx=o.centerX,cz=o.centerZ,gy=p.groundY,scanY=p.y} end
  return {kind="wall",seed=p,gy=p.groundY,
    neg={{x=p.x,y=p.groundY+0.08,z=p.z,nx=p.nx,nz=p.nz}},
    pos={{x=p.x,y=p.groundY+0.08,z=p.z,nx=p.nx,nz=p.nz}},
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
        for _,p in ipairs(st.points) do path[#path+1]={x=p.x,y=st.gy+0.08,z=p.z} end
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
  if validTraceHit(h,st.gy,dx,dz) then st.points[#st.points+1]={x=h.x,z=h.z,angle=st.angle} end
  st.angle=st.angle+10
  return false
end
-- Follow each wall face in both tangent directions; re-acquire after corners.
local function wallStep(s,o,st)
  if st.done then return true end
  local path=st.side<0 and st.neg or st.pos; local last=path[#path]
  local tx,tz=-st.nz*st.side,st.nx*st.side
  local x,z=last.x+tx*0.35,last.z+tz*0.35
  -- Re-sample terrain as the walk advances so sloped walls are followed at
  -- a constant height above local ground rather than at the seed's elevation.
  local gy=SurfaceSampler.sample(x,st.gy,z) or st.gy
  local scanOffset=math.max(0.20,st.seed.y-(st.seed.groundY or st.gy))
  local scanY=gy+scanOffset
  local h=obstacleRaycasts(vec3(x+st.nx*1.25,scanY,z+st.nz*1.25),vec3(-st.nx,0,-st.nz),2.5)
  s.rayCount=(s.rayCount or 0)+1
  -- At a sharp corner the old face normal no longer intersects the wall.
  -- Re-acquire the nearest physical face around the next path point instead
  -- of declaring the wall finished at the first change of direction.
  if not validTraceHit(h,gy,st.nx,st.nz) then
    local nearest,nearestDistance,nearestDirection=nil,math.huge,nil
    for _,d in ipairs(DIRECTIONS) do
      local candidate=obstacleRaycasts(
        vec3(x-d.x*0.9,scanY,z-d.z*0.9),vec3(d.x,0,d.z),1.8)
      s.rayCount=(s.rayCount or 0)+1
      if candidate and candidate.y>=gy+0.05 and candidate.y<=gy+5.2 then
        local nl=math.sqrt((candidate.nx or 0)^2+(candidate.nz or 0)^2)
        local ddx,ddz=candidate.x-x,candidate.z-z
        local distance=math.sqrt(ddx*ddx+ddz*ddz)
        if nl>=0.35 and distance<=0.85 and distance<nearestDistance then
          nearest,nearestDistance,nearestDirection=candidate,distance,d
        end
      end
    end
    if nearest then
      h=nearest
      local nx,nz=h.nx or -nearestDirection.x,h.nz or -nearestDirection.z
      local nl=math.sqrt(nx*nx+nz*nz)
      if nl>0.15 then
        nx,nz=nx/nl,nz/nl
        if nx*nearestDirection.x+nz*nearestDirection.z>0 then nx,nz=-nx,-nz end
        st.nx,st.nz=nx,nz
      end
    end
  end
  if validTraceHit(h,gy,st.nx,st.nz) then
    st.miss=0
    st.gy=gy
    if math.sqrt((h.x-last.x)^2+(h.z-last.z)^2)>0.08 then path[#path+1]={x=h.x,y=gy+0.08,z=h.z,nx=st.nx,nz=st.nz} end
    local nx,nz=h.nx or st.nx,h.nz or st.nz; local l=math.sqrt(nx*nx+nz*nz)
    if l>0.15 then nx,nz=nx/l,nz/l; if nx*st.nx+nz*st.nz<0 then nx,nz=-nx,-nz end; st.nx,st.nz=nx,nz end
  else
    st.miss=st.miss+1
    if st.miss>=5 then if st.side<0 then st.side=1; st.miss=0; st.nx,st.nz=o.seed.nx,o.seed.nz else st.done=true end end
  end
  st.step=st.step+1; if st.step>=(s.maxWallSteps or 10000) then st.done=true end
  if st.done then
    local out={}; for i=#st.neg,1,-1 do out[#out+1]=st.neg[i] end
    for i=2,#st.pos do out[#out+1]=st.pos[i] end
    if #out>=2 then s.walls[#s.walls+1]=out end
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
    -- Skip only seeds lying on an already traced physical line. A nearby
    -- parallel wall remains independent and cannot be swallowed by proximity.
    local covered=false
    for _,path in ipairs(s.walls or {}) do
      for i=1,#path-1 do
        local a,b=path[i],path[i+1]
        local normalDot=math.abs((o.seed.nx or 0)*(a.nx or 0)+(o.seed.nz or 0)*(a.nz or 0))
        if normalDot>=0.80 and pointSegmentDistanceSquared(o.seed.x,o.seed.z,a,b)<=0.12*0.12 then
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
  budget=math.max(1,math.floor(budget or 60))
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
    local cell=s.scanCells[s.scanIndex+1]
    if s.phase=="ground" then sampleGround(s,cell)
    else sampleObstacleCell(s,cell.ix,cell.iz); s.sweptCells=s.sweptCells+1 end
    s.scanIndex=s.scanIndex+1
    local nextCell=s.scanCells[math.min(s.scanIndex+1,s.total)]
    if nextCell then s.scanX,s.scanZ=worldAt(s,nextCell.ix,nextCell.iz) end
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
      s.scanX,s.scanZ=worldAt(s,s.scanCells[1].ix,s.scanCells[1].iz)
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
