-- Neutral low-level AI placement. Route choice and recovery policy stay in each mode.
local Recovery = {}
local function finite(v)
  return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end
function Recovery.teleportAI(carIndex, sample, nextSample, clearanceRadius, sim)
  if type(physics) ~= "table" or type(physics.setAICarPosition) ~= "function" then
    return false, "NO_TELEPORT_API"
  end
  if not sample or not nextSample or not finite(sample.x) or not finite(sample.y) or
      not finite(sample.z) or not finite(nextSample.x) or not finite(nextSample.z) then
    return false, "INVALID_ROUTE_SAMPLE"
  end
  local dx, dz = nextSample.x - sample.x, nextSample.z - sample.z
  local length = math.sqrt(dx * dx + dz * dz)
  if length < 0.05 then return false, "INVALID_ROUTE_DIRECTION" end
  dx, dz = dx / length, dz / length
  sim = sim or (ac.getSim and ac.getSim())
  if not sim then return false, "NO_SIM" end
  local radius = math.max(1.0, tonumber(clearanceRadius) or 8.0)
  local radiusSq = radius * radius
  for otherIndex = 0, sim.carsCount - 1 do
    if otherIndex ~= carIndex then
      local other = ac.getCar(otherIndex)
      if other and other.isActive and other.position then
        local ox, oz = other.position.x - sample.x, other.position.z - sample.z
        if ox * ox + oz * oz < radiusSq then return false, "SPOT_OCCUPIED" end
      end
    end
  end
  local target = vec3(sample.x, sample.y + 0.15, sample.z)
  local facing = vec3(-dx, 0, -dz)
  local ok, result = pcall(physics.setAICarPosition, carIndex, target, facing)
  if not ok then return false, tostring(result) end
  if result == false then return false, "TELEPORT_REJECTED" end
  return true
end
return Recovery
