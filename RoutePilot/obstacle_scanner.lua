-- Adaptive physical wall scanner.
-- Sparse full-area sampling uses CSP track-mesh raycasts with a physics fallback.
-- The connected drivable region is bounded by one contour refined to physical contacts.
local Scanner = {}
local okSurface, SurfaceSampler = pcall(require, "surface_sampler")
if not okSurface or type(SurfaceSampler) ~= "table" or type(SurfaceSampler.sample) ~= "function" then
  SurfaceSampler = nil
end

local STEP = 1.5
local TRACE_STEP = 0.55
local MAX_SEED_HEIGHT = 5.2
-- Two body-height bands catch low barriers and full-height wall faces.
local HEIGHTS = {0.45, 1.35}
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

-- Reuse the SceneReference raycast path from the earlier full-geometry
-- scanner. It sees track meshes that are absent from physics.raycastTrack.
local function sceneRaycast(s,origin,direction,length)
  if not s.sceneMeshes or not s.hitMeshRef or not render or
      type(render.createRay)~="function" then return nil end
  local rayOK,ray=pcall(render.createRay,origin,direction,length)
  if not rayOK or not ray then return nil end
  local ok,distance=pcall(function()
    return s.sceneMeshes:raycast(ray,s.hitMeshRef,nil,nil,nil,-1)
  end)
  if not ok or type(distance)~="number" or distance<0 or distance>length then
    return nil
  end
  return {
    x=origin.x+direction.x*distance,
    y=origin.y+direction.y*distance,
    z=origin.z+direction.z*distance,
    nx=0,ny=0,nz=0,distance=distance,source="scene"
  }
end

local function obstacleRaycast(s,origin,direction,length)
  local sceneHit=sceneRaycast(s,origin,direction,length)
  if sceneHit then
    s.sceneRayHits=s.sceneRayHits+1
    return sceneHit
  end
  local hit=raycast(origin,direction,length)
  if hit then
    s.physicsRayHits=s.physicsRayHits+1
    hit.distance=flatDistance(origin,hit)
    hit.source="physics"
    return hit
  end
  return nil
end

function Scanner.new()
  return {
    phase="idle",progress=0,reason=nil,bounds=nil,
    nx=0,nz=0,ix=1,iz=1,scanIndex=0,total=0,
    scanX=0,scanZ=0,scanAnimTime=0,
    ground={},cells={},blocked={},reachable={},contacts={},walls={},poles={},previewEdges={},
    traceObjects={},traceObjectIndex=1,traceState=nil,
    groundSamples=0,groundHits=0,sweptCells=0,physicsRayHits=0,
    rayCount=0,rejectedHeight=0,sceneMeshCount=0,sceneRayHits=0,
    sceneMeshes=nil,hitMeshRef=nil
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

  -- Scene mesh lookup is optional; the physical raycast remains the fallback.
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

  s.ground={}; s.cells={}; s.blocked={}; s.reachable={}; s.contacts={}; s.walls={}; s.poles={}; s.previewEdges={}
  -- Seed the expanding free-space front from a known in-bounds point
  -- occupied by the player first. The geometric map center is only a fallback:
  -- route bounds can be strongly asymmetric and their center may be off-track.
  -- A scan without the player's world position is invalid: never start
  -- from the geometric center of route bounds.
  if not seedPosition or tonumber(seedPosition.x)==nil or tonumber(seedPosition.z)==nil then
    s.phase="error"
    s.reason="Не получена позиция машины игрока для начала сканирования"
    return false
  end
  local seedX=tonumber(seedPosition.x)
  local seedZ=tonumber(seedPosition.z)
  local function gridAt(x,z)
    return clamp(math.floor((x-bounds.minX)/STEP+1.5),1,s.nx),
      clamp(math.floor((z-bounds.minZ)/STEP+1.5),1,s.nz)
  end
  local sx,sz=gridAt(seedX,seedZ)
  s.startPosition={x=seedX,y=reference,z=seedZ}
  s.frontier={}
  s.frontierHead=1
  s.queued={}
  s.reachable={}
  s.seedFound=false
  local function enqueueSeedRing(ox,oz,radiusLimit)
    for radius=0,radiusLimit do
      for dz=-radius,radius do
        for dx=-radius,radius do
          if radius==0 or math.max(math.abs(dx),math.abs(dz))==radius then
            local ix,iz=ox+dx,oz+dz
            if ix>=1 and ix<=s.nx and iz>=1 and iz<=s.nz then
              local key=cellKey(ix,iz)
              if not s.queued[key] then
                s.queued[key]=true
                s.frontier[#s.frontier+1]={x=ix,z=iz,seed=true}
              end
            end
          end
        end
      end
    end
  end
  -- The scan must originate at the player's car. Do not seed from the
  -- geometric map center: it can be in a disconnected or irrelevant area.
  -- Nearby cells are only local fallbacks for sampling at the exact car point.
  enqueueSeedRing(sx,sz,8)
  s.traceObjects={}; s.traceObjectIndex=1; s.traceState=nil
  s.scanIndex=0; s.progress=0; s.ix=sx; s.iz=sz
  s.scanX,s.scanZ=seedX,seedZ
  s.scanAnimTime=0
  s.groundSamples=0; s.groundHits=0; s.sweptCells=0
  s.physicsRayHits=0; s.rayCount=0; s.rejectedHeight=0
  s.sceneRayHits=0
  s.phase="sweeping"; s.reason=nil
  return true
end

local function sampleObstacleCell(s,ix,iz)
  s.sweptCells=s.sweptCells+1
  local x,z=worldAt(s,ix,iz)
  local referenceY=nearbyGround(s,ix,iz)
  local groundY=SurfaceSampler.sample(x,referenceY,z)
  if not groundY then groundY=SurfaceSampler.sample(x,referenceY+8.0,z) end
  if not groundY then groundY=SurfaceSampler.sample(x,referenceY-8.0,z) end
  s.groundSamples=s.groundSamples+1
  s.ground[iz]=s.ground[iz] or {}
  s.blocked[iz]=s.blocked[iz] or {}
  s.contacts[iz]=s.contacts[iz] or {}
  if not groundY then
    -- Unknown terrain is not a wall. Leave it unclassified so the connected
    -- free-space pass fails open to the scan bounds instead of drawing a
    -- fabricated perimeter along missing ground samples.
    s.ground[iz][ix]=nil
    s.blocked[iz][ix]=nil
    return
  end
  s.groundHits=s.groundHits+1
  s.ground[iz][ix]=groundY

  -- Test the same world cell at two independent heights and in all eight
  -- directions. Prefer actual track-mesh hits; fall back to physics colliders.
  -- This avoids depending on a single 0.85 m ray passing through a wall face.
  local occupied=false
  local contacts={}
  for _,height in ipairs(HEIGHTS) do
    for _,d in ipairs(DIRECTIONS) do
      local origin=vec3(x-d.x*1.25,groundY+height,z-d.z*1.25)
      local h=obstacleRaycast(s,origin,vec3(d.x,0,d.z),2.5)
      s.rayCount=s.rayCount+1
      if h then
        local verticalFace=h.source=="scene" or math.abs(h.ny or 0)<=0.45
        if verticalFace and h.y>=groundY+0.10 and
            h.y<=groundY+MAX_SEED_HEIGHT then
          occupied=true
          -- Keep the first (lowest) valid physical contact for each side.
          if not contacts[d.index] then
            contacts[d.index]={x=h.x,y=groundY+0.15,z=h.z}
          end
        else
          s.rejectedHeight=s.rejectedHeight+1
        end
      end
    end
  end
  s.contacts[iz][ix]=contacts
  s.blocked[iz][ix]=occupied
end

local function gridVertexKey(x,z)
  return tostring(x)..":"..tostring(z)
end

local function buildInteriorContour(s)
  local reachable=s.reachable or {}
  local touchedBounds=false
  local reachableCount=0
  for iz,row in pairs(reachable) do
    for ix,isFree in pairs(row) do
      if isFree then
        reachableCount=reachableCount+1
        if ix==1 or ix==s.nx or iz==1 or iz==s.nz then touchedBounds=true end
      end
    end
  end
  if reachableCount<8 then
    s.walls={}; s.phase="error"
    s.reason=reachableCount==0
      and "Не найдена стартовая проезжаемая поверхность: проверьте высоту и физический raycast земли"
      or "Связанная проезжаемая область слишком мала для замкнутого периметра"
    return
  end
  if touchedBounds then
    s.walls={}; s.phase="error"
    s.reason="Фронт свободного пространства достиг края сканирования: периметр стен не замкнут"
    return
  end

  -- Extract the inside-facing edge of the balloon's final contact envelope.
  -- Edges are emitted only where the expanding free-space front meets a
  -- blocked or unvisited cell; disconnected exterior regions are excluded.
  local outgoing={}
  local function addEdge(x1,z1,x2,z2,y,contact)
    local e={x1=x1,z1=z1,x2=x2,z2=z2,y=y,contact=contact,used=false}
    local key=gridVertexKey(x1,z1)
    outgoing[key]=outgoing[key] or {}
    outgoing[key][#outgoing[key]+1]=e
  end
  local function free(ix,iz)
    local row=reachable[iz]
    return row and row[ix]==true
  end
  for iz,row in pairs(reachable) do
    for ix,isFree in pairs(row) do
      if isFree then
        local gx,gz=ix-1,iz-1
        local y=(s.ground[iz] and s.ground[iz][ix]) or s.seedY
        local north=s.contacts[iz-1] and s.contacts[iz-1][ix]
        local east=s.contacts[iz] and s.contacts[iz][ix+1]
        local south=s.contacts[iz+1] and s.contacts[iz+1][ix]
        local west=s.contacts[iz] and s.contacts[iz][ix-1]
        if not free(ix,iz-1) then addEdge(gx,gz,gx+1,gz,y,north and north[3]) end
        if not free(ix+1,iz) then addEdge(gx+1,gz,gx+1,gz+1,y,east and east[5]) end
        if not free(ix,iz+1) then addEdge(gx+1,gz+1,gx,gz+1,y,south and south[7]) end
        if not free(ix-1,iz) then addEdge(gx,gz+1,gx,gz,y,west and west[1]) end
      end
    end
  end

  local best,bestArea=nil,0
  for _,edges in pairs(outgoing) do
    for _,first in ipairs(edges) do
      if not first.used then
        local path={}
        local startKey=gridVertexKey(first.x1,first.z1)
        local edge=first
        local closed=false
        local guard=0
        while edge and not edge.used and guard<200000 do
          edge.used=true; guard=guard+1
          local wx=s.bounds.minX+(edge.x1-0.5)*STEP
          local wz=s.bounds.minZ+(edge.z1-0.5)*STEP
          local contact=edge.contact
          if contact then
            path[#path+1]={x=contact.x,y=contact.y,z=contact.z}
          else
            path[#path+1]={x=wx,y=edge.y,z=wz}
          end
          local endKey=gridVertexKey(edge.x2,edge.z2)
          if endKey==startKey then closed=true; break end
          local candidates=outgoing[endKey]
          local nextEdge=nil
          if candidates then
            for _,candidate in ipairs(candidates) do
              if not candidate.used then nextEdge=candidate; break end
            end
          end
          edge=nextEdge
        end
        if closed and #path>=8 then
          local area=0
          for i,p in ipairs(path) do
            local q=path[i%#path+1]
            area=area+p.x*q.z-q.x*p.z
          end
          area=math.abs(area)*0.5
          if area>bestArea then
            path[#path+1]={x=path[1].x,y=path[1].y,z=path[1].z}
            best,bestArea=path,area
          end
        end
      end
    end
  end
  if not best then
    s.walls={}; s.phase="error"
    s.reason="Не удалось замкнуть контактный контур расширяющегося фронта"
    return
  end
  s.walls={best}
  s.poles={}
  s.progress=1
  s.phase="done"
end

function Scanner.update(s,budget,frameDt)
  if s.phase~="sweeping" then return end
  local dt=tonumber(frameDt) or 0.016
  dt=math.max(0,math.min(0.1,dt))
  s.scanAnimTime=(s.scanAnimTime or 0)+dt
  local count=12
  local done=0
  while done<count and s.frontierHead<=#s.frontier do
    local p=s.frontier[s.frontierHead]
    s.frontierHead=s.frontierHead+1
    if not (s.seedFound and p.seed) then
      s.scanIndex=s.scanIndex+1
      s.ix,s.iz=p.x,p.z
      s.scanX,s.scanZ=worldAt(s,p.x,p.z)
      sampleObstacleCell(s,p.x,p.z)
      local groundRow=s.ground[p.z]
      local hasGround=groundRow and type(groundRow[p.x])=="number"
      local blockedRow=s.blocked[p.z]
      local isBlocked=blockedRow and blockedRow[p.x]==true
      if hasGround and not isBlocked then
        -- A seed-ring candidate is only for locating the first drivable
        -- cell. Discard all other candidates now and restart the queue as a
        -- real flood fill from this one cell; otherwise its neighbors may
        -- already be marked queued as seed candidates and never be visited.
        s.seedFound=true
        s.frontier={}
        s.frontierHead=1
        s.queued={[cellKey(p.x,p.z)]=true}
        s.reachable[p.z]=s.reachable[p.z] or {}
        s.reachable[p.z][p.x]=true
        -- Cardinal expansion prevents the front leaking diagonally through
        -- a wall corner between two blocked samples.
        local neighbors={{p.x+1,p.z},{p.x-1,p.z},{p.x,p.z+1},{p.x,p.z-1}}
        for _,n in ipairs(neighbors) do
          local ix,iz=n[1],n[2]
          if ix>=1 and ix<=s.nx and iz>=1 and iz<=s.nz then
            local key=cellKey(ix,iz)
            if not s.queued[key] then
              s.queued[key]=true
              s.frontier[#s.frontier+1]={x=ix,z=iz}
            end
          end
        end
      end
    end
    done=done+1
  end
  s.total=math.max(s.total or 1,s.scanIndex+(#s.frontier-s.frontierHead+1))
  s.progress=math.min(0.99,s.scanIndex/math.max(1,s.nx*s.nz))
  if s.frontierHead>#s.frontier then
    if not s.seedFound then
      s.walls={}; s.phase="error"
      s.reason="Рядом с машиной игрока не найдена доступная поверхность для начала расширения"
      return
    end
    buildInteriorContour(s)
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
