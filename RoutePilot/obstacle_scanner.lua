-- Independent full-map obstacle scanner for RoutePilot.
-- Uses CSP physics.raycastTrack() only; it does not read or modify the AI route,
-- recorded bounds, Drift, Traffic or Armageddon state.
local Scanner = {}
local STEP = 1.25
local HEIGHTS = {0.35, 0.9, 1.8, 3.2}
local DIRECTIONS = {
  {x=1,z=0}, {x=-1,z=0}, {x=0,z=1}, {x=0,z=-1}
}
local function clamp(v,a,b) return math.max(a,math.min(b,v)) end
local function key(x,z) return tostring(x)..":"..tostring(z) end
local function raycast(origin, direction, length)
  if not physics or not physics.raycastTrack then return nil end
  local point,normal=vec3(),vec3()
  local ok,distance=pcall(physics.raycastTrack,origin,direction,length,point,normal,false,false)
  if not ok or type(distance)~="number" or distance<0 then return nil end
  return {x=point.x,y=point.y,z=point.z,nx=normal.x,ny=normal.y,nz=normal.z}
end
function Scanner.new()
  return {phase="idle",progress=0,ground={},cells={},walls={},poles={},bounds=nil,
    nx=0,nz=0,ix=1,iz=1,scanIndex=1,total=0,reason=nil}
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
  s.scanTop=math.max(maxY or minY or 0, minY or 0)+200
  s.ground={}; s.cells={}; s.walls={}; s.poles={}
  s.ix=1; s.iz=1; s.scanIndex=1; s.total=s.nx*s.nz
  s.phase="terrain"; s.progress=0; s.reason=nil
  return true
end
local function worldAt(s,ix,iz)
  return s.bounds.minX+(ix-1)*STEP,s.bounds.minZ+(iz-1)*STEP
end
local function groundAt(s,ix,iz)
  local x,z=worldAt(s,ix,iz)
  local sum,count={},0
  for dz=-1,1 do
    for dx=-1,1 do
      local row=s.ground[iz+dz]
      local v=row and row[ix+dx]
      if v then count=count+1; sum[count]=v end
    end
  end
  if count==0 then return nil end
  table.sort(sum)
  return sum[math.floor((count+1)*0.5)]
end
local function addHit(s,hit,level)
  local ix=math.floor((hit.x-s.bounds.minX)/STEP+0.5)+1
  local iz=math.floor((hit.z-s.bounds.minZ)/STEP+0.5)+1
  local k=key(ix,iz)
  local c=s.cells[k]
  if not c then c={ix=ix,iz=iz,x=hit.x,z=hit.z,minY=hit.y,maxY=hit.y,levels={},count=0}; s.cells[k]=c end
  c.count=c.count+1
  c.minY=math.min(c.minY,hit.y); c.maxY=math.max(c.maxY,hit.y)
  c.levels[level]=true
  c.x=(c.x*(c.count-1)+hit.x)/c.count
  c.z=(c.z*(c.count-1)+hit.z)/c.count
end
local function classify(s)
  local visited={}
  for k,seed in pairs(s.cells) do
    if not visited[k] then
      local queue={seed}; visited[k]=true
      local component={}
      local head=1
      while head<=#queue do
        local c=queue[head]; head=head+1; component[#component+1]=c
        for dz=-1,1 do for dx=-1,1 do
          if dx~=0 or dz~=0 then
            local nk=key(c.ix+dx,c.iz+dz)
            local n=s.cells[nk]
            if n and not visited[nk] then visited[nk]=true; queue[#queue+1]=n end
          end
        end end
      end
      if #component>=2 then
        local minX,maxX,minZ,maxZ=math.huge,-math.huge,math.huge,-math.huge
        local cx,cz=0,0
        local levelCount=0
        for _,p in ipairs(component) do
          minX=math.min(minX,p.x); maxX=math.max(maxX,p.x)
          minZ=math.min(minZ,p.z); maxZ=math.max(maxZ,p.z)
          cx=cx+p.x; cz=cz+p.z
          for _ in pairs(p.levels) do levelCount=levelCount+1 end
        end
        cx=cx/#component; cz=cz/#component
        local w,h=maxX-minX,maxZ-minZ
        if math.max(w,h)<=2.5 and levelCount>=2 then
          local side=math.max(0.8,math.max(w,h)+0.5)
          local half=side*0.5
          s.poles[#s.poles+1]={x=cx,z=cz,half=half}
        elseif math.max(w,h)>2.0 then
          local xx,zz=0,0
          for _,p in ipairs(component) do
            local dx,dz=p.x-cx,p.z-cz
            xx=xx+dx*dx; zz=zz+dz*dz
          end
          local angle=0.5*math.atan2(0,1)
          local cov=0
          for _,p in ipairs(component) do cov=cov+(p.x-cx)*(p.z-cz) end
          angle=0.5*math.atan2(2*cov,xx-zz)
          local ax,az=math.cos(angle),math.sin(angle)
          local lo,hi=math.huge,-math.huge
          for _,p in ipairs(component) do
            local t=(p.x-cx)*ax+(p.z-cz)*az
            lo=math.min(lo,t); hi=math.max(hi,t)
          end
          if hi-lo>2.0 then
            local pad=0.15
            s.walls[#s.walls+1]={
              ax=cx+ax*(lo-pad),az=cz+az*(lo-pad),
              bx=cx+ax*(hi+pad),bz=cz+az*(hi+pad)
            }
          end
        end
      end
    end
  end
end
function Scanner.update(s,budget)
  if s.phase~="terrain" and s.phase~="obstacles" then return end
  budget=math.max(1,math.floor(budget or 300))
  local done=0
  while done<budget and s.phase=="terrain" do
    local ix,iz=s.ix,s.iz
    local x,z=worldAt(s,ix,iz)
    local hit=raycast(vec3(x,s.scanTop,z),vec3(0,-1,0),1000)
    s.ground[iz]=s.ground[iz] or {}
    s.ground[iz][ix]=hit and hit.y or nil
    done=done+1; s.scanIndex=s.scanIndex+1
    s.ix=s.ix+1
    if s.ix>s.nx then s.ix=1; s.iz=s.iz+1 end
    if s.iz>s.nz then
      s.phase="obstacles"; s.ix=1; s.iz=1; s.scanIndex=1
      s.total=s.nx*s.nz*#HEIGHTS*#DIRECTIONS
    end
  end
  while done<budget and s.phase=="obstacles" do
    local ix,iz=s.ix,s.iz
    local x,z=worldAt(s,ix,iz)
    local base=groundAt(s,ix,iz)
    if base then
      for hi,height in ipairs(HEIGHTS) do
        for _,dir in ipairs(DIRECTIONS) do
          local origin=vec3(x-dir.x*STEP*0.35,base+height,z-dir.z*STEP*0.35)
          local hit=raycast(origin,vec3(dir.x,0,dir.z),STEP*1.7)
          if hit and math.abs(hit.ny)<0.32 then addHit(s,hit,hi) end
        end
      end
    end
    done=done+#HEIGHTS*#DIRECTIONS
    s.scanIndex=s.scanIndex+1
    s.ix=s.ix+1
    if s.ix>s.nx then s.ix=1; s.iz=s.iz+1 end
    if s.iz>s.nz then
      classify(s); s.phase="done"; s.progress=1
      break
    end
  end
  if s.phase=="terrain" then s.progress=0.5*(s.scanIndex/math.max(1,s.nx*s.nz))
  elseif s.phase=="obstacles" then s.progress=0.5+0.5*(s.scanIndex/math.max(1,s.nx*s.nz)) end
end
function Scanner.results(s)
  return s.walls,s.poles,s.phase,s.progress,s.reason
end
return Scanner
