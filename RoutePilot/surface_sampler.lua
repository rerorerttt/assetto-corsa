-- Shared physical-ground sampler used by boundary rendering/recording and the obstacle scanner.
-- Uses the same short downward track ray as the original trackSurfacePoint().
local SurfaceSampler = {}
local function cast(x, referenceY, z, offsetX, offsetZ, broad)
  if not physics or not physics.raycastTrack then return nil end
  local point=vec3()
  local originY=referenceY+(broad and 100.0 or 2.0)
  local length=broad and 500.0 or 6.0
  -- Signature: pos, dir, length, point, normal, includeNoise, backfaceCulling.
  -- Pass nil for the optional normal; false is not a valid normal vector.
  local ok,distance=pcall(physics.raycastTrack,
    vec3(x+offsetX,originY,z+offsetZ),vec3(0,-1,0),length,point,nil,false,false)
  if not ok or type(distance)~="number" or distance<0 then return nil end
  return point.y
end
function SurfaceSampler.sample(x,referenceY,z)
  referenceY=tonumber(referenceY) or 0
  local y=cast(x,referenceY,z,0,0,false)
  -- A roof/deck above the expected ground is not terrain. Probe just around
  -- the point with the same short ray to reach the exposed ground beside it.
  if y and (y>referenceY+0.55 or y<referenceY-5.0) then y=nil end
  if not y then
    local offsets={{0.35,0},{-0.35,0},{0,0.35},{0,-0.35},
      {0.7,0},{-0.7,0},{0,0.7},{0,-0.7}}
    local candidates={}
    for _,o in ipairs(offsets) do
      local q=cast(x,referenceY,z,o[1],o[2],false)
      if q and q<=referenceY+0.55 and q>=referenceY-5.0 then
        candidates[#candidates+1]=q
      end
    end
    if #candidates>0 then
      table.sort(candidates)
      y=candidates[math.floor((#candidates+1)*0.5)]
    end
  end
  -- Keep the exact existing fallback strategy for steep dips or when the
  -- short ray misses entirely, but still reject hits above the local datum.
  if not y then
    local q=cast(x,referenceY,z,0,0,true)
    if q and q<=referenceY+0.55 and q>=referenceY-20.0 then y=q end
  end
  return y
end
return SurfaceSampler
