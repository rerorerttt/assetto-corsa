-- Full-area swept-line obstacle scanner.
-- The entire route bounding area is sampled; no narrow route corridor is
-- allowed to discard roadside poles, walls or other track structures.
local Scanner = {}
local okSurface,SurfaceSampler=pcall(require,"surface_sampler")
if not okSurface or type(SurfaceSampler)~="table" or type(SurfaceSampler.sample)~="function" then
  SurfaceSampler=nil
end
local STEP = 1.0
-- Three useful car-height bands; the denser six-band sweep multiplied raycasts sixfold.
local HEIGHTS = {0.30, 0.90, 1.50}
local DIRECTIONS = {
  {x=1,z=0}, {x=-1,z=0}, {x=0,z=1}, {x=0,z=-1}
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

-- CSP SceneReference raycasting sees actual track meshes, including meshes
-- marked as physics-only. Unlike physics.raycastTrack(), it also identifies
-- the mesh that was hit and does not depend on the track collision surface.
-- Obstacle detection deliberately uses the physics collision ray only.
-- SceneReference raycasts hit render meshes too, including transparent glass,
-- fences and decorative geometry which are not collision boundaries.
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
    scanIndex=0,total=0,scanX=0,scanZ=0,scanCells={},reason=nil,sceneMeshes=nil,
    hitMeshRef=nil,sceneMeshCount=0,sceneRayHits=0,physicsRayHits=0,
    groundSamples=0,groundHits=0,sweptCells=0,seedY=0}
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
  -- A node reference can raycast its descendant meshes directly. This is
  -- the SDK-supported path; do not require a separate child-mesh query to
  -- succeed before allowing the physics scanner to run.
  s.sceneMeshes=nil
  s.hitMeshRef=nil
  s.sceneMeshCount=0
  if ac and type(ac.findNodes)=="function" and
      type(ac.emptySceneReference)=="function" and render and
      type(render.createRay)=="function" then
    local rootOK,trackRoot=pcall(ac.findNodes,"trackRoot:yes")
    if rootOK and trackRoot then
      local countOK,count=pcall(function() return trackRoot:size() end)
      if countOK and tonumber(count) and count>0 then
        local refOK,hitRef=pcall(ac.emptySceneReference)
        if refOK and hitRef then
          s.sceneMeshes=trackRoot
          s.hitMeshRef=hitRef
          s.sceneMeshCount=tonumber(count) or 0
        end
      end
    end
  end
  -- Scene mesh lookup is optional: physics.raycastTrack remains an active
  -- fallback, so a missing scene root cannot abort the entire scan.
  s.sceneRayHits=0
  s.physicsRayHits=0
  s.groundSamples=0
  s.groundHits=0
  s.sweptCells=0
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
  s.ix=1; s.iz=1; s.scanIndex=0; s.total=#s.scanCells
  s.scanX,s.scanZ=worldAt(s,1,1)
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
local function addObstacleSample(s,ix,iz,hit,level,groundY)
  local k=cellKey(ix,iz)
  local c=s.cells[k]
  if not c then
    local x,z=worldAt(s,ix,iz)
    c={ix=ix,iz=iz,x=x,z=z,groundY=groundY,levels={},hits=0,sceneHits=0}
    s.cells[k]=c
    updateCellPreview(s,c)
    -- If this cell closes an edge belonging to an already scanned neighbour,
    -- update that neighbour's edge too.
    for _,d in ipairs(DIRECTIONS) do
      local n=s.cells[cellKey(ix+d.x,iz+d.z)]
      if n then updateCellPreview(s,n) end
    end
  end
  c.hits=c.hits+1
  c.samples[#c.samples+1]={x=hit.x,z=hit.z}
  c.levels[level]=true
  c.groundY=math.min(c.groundY or groundY,groundY)
end
local function sampleObstacleCell(s,ix,iz)
  local x,z=worldAt(s,ix,iz)
  local baseY=localGround(s,ix,iz)
  if not baseY then return end
  -- Reject steep terrain faces, which are ground geometry rather than objects.
  if localTerrainSpread(s,ix,iz)>2.0 then return end
  for level,height in ipairs(HEIGHTS) do
    for _,dir in ipairs(DIRECTIONS) do
      local origin=vec3(x-dir.x*0.9,baseY+height,z-dir.z*0.9)
      local direction=vec3(dir.x,0,dir.z)
      local hit=obstacleRaycasts(origin,direction,1.8)
      if hit then
        s.physicsRayHits=s.physicsRayHits+1
        if math.abs(hit.ny)<=0.42 and hit.y>=baseY+0.10 and hit.y<=baseY+2.0 then
          addObstacleSample(s,ix,iz,hit,level,baseY)
        end
      end
    end
  end
end
local function componentList(s)
  local visited,components={},{}
  for k,seed in pairs(s.cells) do
    if not visited[k] then
      local queue={seed}; visited[k]=true
      local component={}; local head=1
      while head<=#queue do
        local c=queue[head]; head=head+1; component[#component+1]=c
        -- Four-connected components avoid diagonal-touching objects creating
        -- ambiguous contour junctions and self-crossing outlines.
        for _,d in ipairs(DIRECTIONS) do
          local nk=cellKey(c.ix+d.x,c.iz+d.z)
          local n=s.cells[nk]
          if n and not visited[nk] then
            visited[nk]=true; queue[#queue+1]=n
          end
        end
      end
      components[#components+1]=component
    end
  end
  return components
end
local function levelsIn(component)
  local levels={}
  for _,c in ipairs(component) do for level in pairs(c.levels) do levels[level]=true end end
  local count=0; for _ in pairs(levels) do count=count+1 end
  return count
end
local function componentBounds(component)
  local minX,maxX,minZ,maxZ,cx,cz,ground=math.huge,-math.huge,math.huge,-math.huge,0,0,0
  for _,c in ipairs(component) do
    minX=math.min(minX,c.ix); maxX=math.max(maxX,c.ix)
    minZ=math.min(minZ,c.iz); maxZ=math.max(maxZ,c.iz)
    cx=cx+c.x; cz=cz+c.z; ground=ground+(c.groundY or 0)
  end
  local n=#component
  return minX,maxX,minZ,maxZ,cx/n,cz/n,ground/n
end
local function traceComponentContour(s,component,componentSet)
  -- Build the object outline from actual collision hit positions, not from
  -- the centres/edges of the ray-launch grid cells.
  local unique,points={},{}
  for _,cell in ipairs(component) do
    for _,p in ipairs(cell.samples or {}) do
      local key=string.format("%.2f:%.2f",p.x,p.z)
      if not unique[key] then unique[key]=true; points[#points+1]={x=p.x,z=p.z} end
    end
  end
  if #points<2 then return {} end
  table.sort(points,function(a,b)
    if a.x==b.x then return a.z<b.z end
    return a.x<b.x
  end)
  local function cross(o,a,b)
    return (a.x-o.x)*(b.z-o.z)-(a.z-o.z)*(b.x-o.x)
  end
  local lower={}
  for _,p in ipairs(points) do
    while #lower>=2 and cross(lower[#lower-1],lower[#lower],p)<=0 do
      lower[#lower]=nil
    end
    lower[#lower+1]=p
  end
  local upper={}
  for i=#points,1,-1 do
    local p=points[i]
    while #upper>=2 and cross(upper[#upper-1],upper[#upper],p)<=0 do
      upper[#upper]=nil
    end
    upper[#upper+1]=p
  end
  lower[#lower]=nil; upper[#upper]=nil
  for _,p in ipairs(upper) do lower[#lower+1]=p end
  if #lower<2 then return {} end
  local ground=0
  for _,cell in ipairs(component) do ground=ground+(cell.groundY or 0) end
  ground=ground/math.max(1,#component)
  local path={}
  for _,p in ipairs(lower) do path[#path+1]={x=p.x,y=ground+0.08,z=p.z} end
  if #path>=3 then path[#path+1]={x=path[1].x,y=path[1].y,z=path[1].z} end
  return {path}
end
local function classify(s)
  s.walls={}; s.poles={}
  for _,component in ipairs(componentList(s)) do
    local minX,maxX,minZ,maxZ,cx,cz,ground=componentBounds(component)
    local width=(maxX-minX+1)*STEP
    local depth=(maxZ-minZ+1)*STEP
    local maxExtent=math.max(width,depth)
    local levelCount=levelsIn(component)
    -- Require evidence at more than one car-height band. A single isolated
    -- mesh hit is not enough to turn a roof edge or a stray triangle into a wall.
    -- Keep mesh-backed hits from a single height band as valid evidence:
    -- thin poles and narrow wall faces are often intersected at only one band.
    local hasSceneEvidence=false
    local totalHits=0
    for _,cell in ipairs(component) do
      if (cell.sceneHits or 0)>0 then hasSceneEvidence=true end
      totalHits=totalHits+(cell.hits or 0)
    end
    -- A thin post or a narrow wall can be hit at only one height band.
    -- Accept repeatable multi-direction physics evidence instead of requiring
    -- two different heights, which was dropping valid structures.
    if levelCount>=2 or totalHits>=2 then
      local set={}
      for _,cell in ipairs(component) do set[cellKey(cell.ix,cell.iz)]=true end
      local contours=traceComponentContour(s,component,set)
      local hitMinX,hitMaxX,hitMinZ,hitMaxZ=math.huge,-math.huge,math.huge,-math.huge
      for _,cell in ipairs(component) do for _,p in ipairs(cell.samples or {}) do
        hitMinX=math.min(hitMinX,p.x); hitMaxX=math.max(hitMaxX,p.x)
        hitMinZ=math.min(hitMinZ,p.z); hitMaxZ=math.max(hitMaxZ,p.z)
      end end
      local hitExtent=math.max(hitMaxX-hitMinX,hitMaxZ-hitMinZ)
      if hitExtent<=1.2 then
        for _,path in ipairs(contours) do s.poles[#s.poles+1]=path end
      else
        for _,path in ipairs(contours) do s.walls[#s.walls+1]=path end
      end
    end
  end
end
function Scanner.update(s,budget)
  if s.phase~="ground" and s.phase~="sweeping" then return end
  budget=math.max(1,math.floor(budget or 60))
  local done=0
  while done<budget and s.scanIndex<s.total do
    local cell=s.scanCells[s.scanIndex+1]
    if s.phase=="ground" then
      sampleGround(s,cell)
    else
      sampleObstacleCell(s,cell.ix,cell.iz)
      s.sweptCells=s.sweptCells+1
    end
    s.scanIndex=s.scanIndex+1
    local nextCell=s.scanCells[math.min(s.scanIndex+1,s.total)]
    if nextCell then s.scanX,s.scanZ=worldAt(s,nextCell.ix,nextCell.iz) end
    done=done+1
  end
  s.progress=math.min(1,s.scanIndex/math.max(1,s.total))
  if s.scanIndex>=s.total then
    if s.phase=="ground" then
      s.phase="sweeping"; s.scanIndex=0; s.progress=0
      s.scanX,s.scanZ=worldAt(s,1,1)
    else
      classify(s)
      s.phase="done"; s.progress=1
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
