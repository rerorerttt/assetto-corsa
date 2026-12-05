-- RoutePilot/boundary_geometry.lua
-- Extract the visible perimeter of the UNION of consecutive road-corridor quads.
-- This clips internal boundary pieces at crossings instead of merely hiding a
-- whole segment whose midpoint happens to be covered.
local Boundary = {}
local EPS = 1e-5
local CELL = 12.0

local function key(x, z)
  return math.floor(x / CELL) .. ":" .. math.floor(z / CELL)
end
local function cellRange(box)
  return math.floor(box.minX / CELL), math.floor(box.maxX / CELL),
         math.floor(box.minZ / CELL), math.floor(box.maxZ / CELL)
end
local function addCells(index, box, id)
  local x0,x1,z0,z1=cellRange(box)
  for x=x0,x1 do for z=z0,z1 do
    local k=x..":"..z
    local list=index[k]
    if not list then list={}; index[k]=list end
    list[#list+1]=id
  end end
end
local function boxOf(points)
  local b={minX=math.huge,maxX=-math.huge,minZ=math.huge,maxZ=-math.huge}
  for i=1,#points do
    local p=points[i]
    b.minX=math.min(b.minX,p.x); b.maxX=math.max(b.maxX,p.x)
    b.minZ=math.min(b.minZ,p.z); b.maxZ=math.max(b.maxZ,p.z)
  end
  return b
end
local function overlap(a,b)
  return a.minX<=b.maxX+EPS and a.maxX>=b.minX-EPS and
         a.minZ<=b.maxZ+EPS and a.maxZ>=b.minZ-EPS
end
local function cross(ax,az,bx,bz) return ax*bz-az*bx end
local function intersections(a,b,c,d)
  local rx,rz=b.x-a.x,b.z-a.z
  local sx,sz=d.x-c.x,d.z-c.z
  local den=cross(rx,rz,sx,sz)
  if math.abs(den)<1e-9 then return nil end
  local qx,qz=c.x-a.x,c.z-a.z
  local t=cross(qx,qz,sx,sz)/den
  local u=cross(qx,qz,rx,rz)/den
  if t>EPS and t<1-EPS and u>=-EPS and u<=1+EPS then return t end
  return nil
end
local function strictlyInside(p, poly)
  local inside=false
  for i=1,4 do
    local a,b=poly[i],poly[i%4+1]
    local dx,dz=b.x-a.x,b.z-a.z
    local t=math.max(0,math.min(1,((p.x-a.x)*dx+(p.z-a.z)*dz)/
      math.max(1e-12,dx*dx+dz*dz)))
    local ex,ez=p.x-(a.x+dx*t),p.z-(a.z+dz*t)
    if ex*ex+ez*ez<1e-8 then return false end
    if ((a.z>p.z)~=(b.z>p.z)) and
       p.x<(b.x-a.x)*(p.z-a.z)/(b.z-a.z)+a.x then inside=not inside end
  end
  return inside
end
local function addUnique(list,v)
  for i=1,#list do if math.abs(list[i]-v)<1e-6 then return end end
  list[#list+1]=v
end
local function pointKey(p)
  return string.format("%.4f,%.4f",p.x,p.z)
end

function Boundary.build(left,right,loop)
  local n=math.min(#left,#right)
  if n<3 then return {} end
  local quads,boxes,index={}, {}, {}
  local segCount=loop and n or n-1
  for i=1,segCount do
    local j=i%n+1
    local q={left[i],left[j],right[j],right[i]}
    quads[i]=q
    boxes[i]=boxOf(q)
    addCells(index,boxes[i],i)
  end
  local output,seen={},{}
  local function processEdge(a,b,owner)
    local dx,dz=b.x-a.x,b.z-a.z
    local edgeBox={minX=math.min(a.x,b.x),maxX=math.max(a.x,b.x),
      minZ=math.min(a.z,b.z),maxZ=math.max(a.z,b.z)}
    local x0,x1,z0,z1=cellRange(edgeBox)
    local candidates={}
    for x=x0,x1 do for z=z0,z1 do
      local ids=index[x..":"..z]
      if ids then for k=1,#ids do candidates[ids[k]]=true end end
    end end
    local cuts={0,1}
    for id in pairs(candidates) do
      if id~=owner and overlap(edgeBox,boxes[id]) then
        local q=quads[id]
        for k=1,4 do
          local t=intersections(a,b,q[k],q[k%4+1])
          if t then addUnique(cuts,t) end
        end
      end
    end
    table.sort(cuts)
    for k=1,#cuts-1 do
      local t0,t1=cuts[k],cuts[k+1]
      if t1-t0>1e-6 then
        local mid=(t0+t1)*0.5
        local p={x=a.x+dx*mid,z=a.z+dz*mid}
        local covered=false
        for id in pairs(candidates) do
          if id~=owner and overlap(edgeBox,boxes[id]) and strictlyInside(p,quads[id]) then
            covered=true; break
          end
        end
        if not covered then
          local p0={x=a.x+dx*t0,z=a.z+dz*t0}
          local p1={x=a.x+dx*t1,z=a.z+dz*t1}
          local k0,k1=pointKey(p0),pointKey(p1)
          local undirected=k0<k1 and (k0.."|"..k1) or (k1.."|"..k0)
          if not seen[undirected] then
            seen[undirected]=true
            output[#output+1]={a=p0,b=p1}
          end
        end
      end
    end
  end
  for i=1,segCount do
    local j=i%n+1
    processEdge(left[i],left[j],i)
    processEdge(right[i],right[j],i)
  end
  return output
end

return Boundary
