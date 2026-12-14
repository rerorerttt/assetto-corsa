-- Independent swept-line obstacle scanner.
-- The scan advances one complete X row at a time across the full map width.
-- Vertical ground samples establish a local terrain reference; horizontal
-- multi-height rays detect vertical obstacle faces relative to that reference.
local Scanner = {}
local STEP = 1.25
local HEIGHTS = {0.35, 0.9, 1.8, 3.2}
local DIRECTIONS = {
  {x=1,z=0}, {x=-1,z=0}, {x=0,z=1}, {x=0,z=-1}
}
local function clamp(v,a,b) return math.max(a,math.min(b,v)) end
local function cellKey(ix,iz) return tostring(ix)..":"..tostring(iz) end
local function vertexKey(x,z) return tostring(x)..":"..tostring(z) end
local function raycast(origin,direction,length)
  if not physics or not physics.raycastTrack then return nil end
  local point,normal=vec3(),vec3()
  local ok,distance=pcall(physics.raycastTrack,origin,direction,length,point,normal,false,false)
  if not ok or type(distance)~="number" or distance<0 then return nil end
  return {x=point.x,y=point.y,z=point.z,nx=normal.x,ny=normal.y,nz=normal.z}
end
function Scanner.new()
  return {phase="idle",progress=0,ground={},cells={},walls={},poles={},
    bounds=nil,nx=0,nz=0,ix=1,iz=1,scanIndex=0,total=0,
    scanX=0,scanZ=0,reason=nil}
end
function Scanner.start(s,bounds,minY,maxY)
  if not bounds or not bounds.minX or not bounds.minZ then
    s.phase="error"; s.reason="Нет границ области для сканирования"; return false
  end
  if not physics or not physics.raycastTrack then
    s.phase="error"; s.reason="physics.raycastTrack недоступен"; return false
  end
  s.bounds={minX=bounds.minX,maxX=bounds.maxX,minZ=bounds.minZ,maxZ=bounds.maxZ}
  s.nx=math.max(2,math.floor((bounds.maxX-bounds.minX)/STEP)+1)
  s.nz=math.max(2,math.floor((bounds.maxZ-bounds.minZ)/STEP)+1)
  if s.nx*s.nz>600000 then
    s.phase="error"; s.reason="Область слишком велика для безопасного сканирования"; return false
  end
  s.scanTop=math.max(maxY or minY or 0,minY or 0)+200
  s.ground={}; s.cells={}; s.walls={}; s.poles={}
  s.ix=1; s.iz=1; s.scanIndex=0; s.total=s.nx*s.nz
  s.scanX=s.bounds.minX; s.scanZ=s.bounds.minZ
  s.phase="sweeping"; s.progress=0; s.reason=nil
  return true
end
local function worldAt(s,ix,iz)
  return s.bounds.minX+(ix-1)*STEP,s.bounds.minZ+(iz-1)*STEP
end
local function addObstacleSample(s,ix,iz,hit,level,groundY)
  local k=cellKey(ix,iz)
  local c=s.cells[k]
  if not c then
    local x,z=worldAt(s,ix,iz)
    c={ix=ix,iz=iz,x=x,z=z,groundY=groundY,levels={},hits=0}
    s.cells[k]=c
  end
  c.hits=c.hits+1
  c.levels[level]=true
  c.groundY=math.min(c.groundY or groundY,groundY)
end
local function sampleCell(s,ix,iz)
  local x,z=worldAt(s,ix,iz)
  local groundHit=raycast(vec3(x,s.scanTop,z),vec3(0,-1,0),1000)
  s.ground[iz]=s.ground[iz] or {}
  s.ground[iz][ix]=groundHit and groundHit.y or nil
  if not groundHit then return end
  local baseY=groundHit.y
  for level,height in ipairs(HEIGHTS) do
    for _,dir in ipairs(DIRECTIONS) do
      local origin=vec3(x-dir.x*0.58,baseY+height,z-dir.z*0.58)
      local hit=raycast(origin,vec3(dir.x,0,dir.z),1.16)
      if hit and math.abs(hit.ny)<=0.34 and
          hit.y>=baseY+0.12 and hit.y<=baseY+4.6 then
        addObstacleSample(s,ix,iz,hit,level,baseY)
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
        for dz=-1,1 do for dx=-1,1 do
          if dx~=0 or dz~=0 then
            local nk=cellKey(c.ix+dx,c.iz+dz)
            local n=s.cells[nk]
            if n and not visited[nk] then
              visited[nk]=true; queue[#queue+1]=n
            end
          end
        end end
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
local function localTerrainRelief(s,c)
  local minY,maxY=math.huge,-math.huge
  local count=0
  for dz=-2,2 do
    local row=s.ground[c.iz+dz]
    if row then
      for dx=-2,2 do
        local y=row[c.ix+dx]
        if y then
          minY=math.min(minY,y); maxY=math.max(maxY,y); count=count+1
        end
      end
    end
  end
  if count<3 then return 0 end
  return maxY-minY
end
local function componentBounds(component)
  local minX,maxX,minZ,maxZ=math.huge,-math.huge,math.huge,-math.huge
  local cx,cz,ground=0,0,0
  for _,c in ipairs(component) do
    minX=math.min(minX,c.ix); maxX=math.max(maxX,c.ix)
    minZ=math.min(minZ,c.iz); maxZ=math.max(maxZ,c.iz)
    cx=cx+c.x; cz=cz+c.z; ground=ground+(c.groundY or 0)
  end
  local n=#component
  return minX,maxX,minZ,maxZ,cx/n,cz/n,ground/n
end
local function traceComponentContour(s,component,componentSet)
  local edges,adjacency={},{}
  local function addEdge(ax,az,bx,bz)
    local edge={a={x=ax,z=az},b={x=bx,z=bz},used=false}
    edges[#edges+1]=edge
    local ka,kb=vertexKey(ax,az),vertexKey(bx,bz)
    adjacency[ka]=adjacency[ka] or {}; adjacency[kb]=adjacency[kb] or {}
    adjacency[ka][#adjacency[ka]+1]=edge
    adjacency[kb][#adjacency[kb]+1]=edge
  end
  for _,c in ipairs(component) do
    local ix,iz=c.ix,c.iz
    if not componentSet[cellKey(ix-1,iz)] then addEdge(2*ix-3,2*iz-3,2*ix-3,2*iz-1) end
    if not componentSet[cellKey(ix+1,iz)] then addEdge(2*ix-1,2*iz-3,2*ix-1,2*iz-1) end
    if not componentSet[cellKey(ix,iz-1)] then addEdge(2*ix-3,2*iz-3,2*ix-1,2*iz-3) end
    if not componentSet[cellKey(ix,iz+1)] then addEdge(2*ix-3,2*iz-1,2*ix-1,2*iz-1) end
  end
  local paths={}
  local function worldPoint(gx,gz)
    local x=s.bounds.minX+(gx-1)*STEP*0.5
    local z=s.bounds.minZ+(gz-1)*STEP*0.5
    local ix=clamp(math.floor((x-s.bounds.minX)/STEP+1.5),1,s.nx)
    local iz=clamp(math.floor((z-s.bounds.minZ)/STEP+1.5),1,s.nz)
    local row=s.ground[iz]
    local y=row and row[ix] or nil
    if not y then y=component[1].groundY end
    return {x=x,y=(y or 0)+0.15,z=z}
  end
  for _,first in ipairs(edges) do
    if not first.used then
      local path={}
      local edge=first
      local start=first.a
      local current=start
      local guard=0
      path[#path+1]=worldPoint(current.x,current.z)
      while edge and not edge.used and guard<=#edges+1 do
        guard=guard+1; edge.used=true
        local nextPoint=(edge.a.x==current.x and edge.a.z==current.z) and edge.b or edge.a
        current=nextPoint
        path[#path+1]=worldPoint(current.x,current.z)
        local list=adjacency[vertexKey(current.x,current.z)]
        local nextEdge=nil
        if list then
          for _,candidate in ipairs(list) do
            if not candidate.used then nextEdge=candidate; break end
          end
        end
        edge=nextEdge
        if current.x==start.x and current.z==start.z then break end
      end
      if #path>=3 then paths[#paths+1]=path end
    end
  end
  return paths
end
local function classify(s)
  local components=componentList(s)
  for _,component in ipairs(components) do
    -- Reject hits embedded in a sharply changing local ground profile: these
    -- are commonly steep terrain faces, not freestanding wall geometry.
    local clean={}
    for _,c in ipairs(component) do
      if localTerrainRelief(s,c)<=1.8 then clean[#clean+1]=c end
    end
    if #clean>0 then
      local minX,maxX,minZ,maxZ,cx,cz,ground=componentBounds(clean)
      local width=(maxX-minX+1)*STEP
      local depth=(maxZ-minZ+1)*STEP
      local maxExtent=math.max(width,depth)
      local levelCount=levelsIn(clean)
      if levelCount>=2 then
        if maxExtent<=2.5 then
          local side=math.max(0.9,maxExtent)
          local half=side*0.5
          s.poles[#s.poles+1]={
            {x=cx-half,y=ground+0.15,z=cz-half},
            {x=cx+half,y=ground+0.15,z=cz-half},
            {x=cx+half,y=ground+0.15,z=cz+half},
            {x=cx-half,y=ground+0.15,z=cz+half},
            {x=cx-half,y=ground+0.15,z=cz-half}
          }
        elseif maxExtent>2.5 then
          local set={}
          for _,c in ipairs(clean) do set[cellKey(c.ix,c.iz)]=true end
          local contours=traceComponentContour(s,clean,set)
          for _,path in ipairs(contours) do
            if #path>=3 then s.walls[#s.walls+1]=path end
          end
        end
      end
    end
  end
end
function Scanner.update(s,budget)
  if s.phase~="sweeping" then return end
  budget=math.max(1,math.floor(budget or 60))
  local done=0
  while done<budget and s.iz<=s.nz do
    sampleCell(s,s.ix,s.iz)
    s.scanIndex=s.scanIndex+1
    s.ix=s.ix+1
    if s.ix>s.nx then s.ix=1; s.iz=s.iz+1 end
    if s.iz<=s.nz then
      s.scanX=worldAt(s,s.ix,s.iz)
      s.scanZ=select(2,worldAt(s,1,s.iz))
    end
    done=done+1
  end
  s.progress=math.min(1,s.scanIndex/math.max(1,s.total))
  if s.iz>s.nz then
    classify(s)
    s.phase="done"; s.progress=1
  end
end
function Scanner.results(s)
  return s.walls,s.poles,s.phase,s.progress,s.reason
end
return Scanner
