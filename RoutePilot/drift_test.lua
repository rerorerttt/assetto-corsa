-- RoutePilot/drift_test.lua
-- Independent geometry for the dedicated drift-shape test window.
-- Circle controller path is the right-lane centre; eight controller path is yellow centreline. Both use the same fixed 7 m road corridor.
local DriftTest = {}

local function normalize(x, z)
  local length = math.sqrt(x * x + z * z)
  if length < 1e-6 then return 1, 0 end
  return x / length, z / length
end

local function distancePointSegment(px, pz, ax, az, bx, bz)
  local dx, dz = bx - ax, bz - az
  local lengthSq = dx * dx + dz * dz
  if lengthSq < 1e-8 then
    local ex, ez = px - ax, pz - az
    return math.sqrt(ex * ex + ez * ez)
  end
  local t = math.max(0, math.min(1,
    ((px - ax) * dx + (pz - az) * dz) / lengthSq))
  local ex, ez = px - (ax + dx * t), pz - (az + dz * t)
  return math.sqrt(ex * ex + ez * ez)
end

local function makeRaw(shape)
  local raw = {}
  if shape == "circle" then
    local count, radius = 240, 15.0
    for i = 0, count - 1 do
      local a = 2 * math.pi * i / count
      raw[#raw + 1] = { x = radius * math.sin(a), z = radius * (1 - math.cos(a)) }
    end
  elseif shape == "eight" then
    local count = 320
    local rotation = -math.atan2(20.0, 18.0)
    local cr, sr = math.cos(rotation), math.sin(rotation)
    for i = 0, count - 1 do
      local a = 2 * math.pi * i / count
      local x, z = 18.0 * math.sin(a), 10.0 * math.sin(2 * a)
      raw[#raw + 1] = { x = x * cr - z * sr, z = x * sr + z * cr }
    end
  else
    local function add(x, z) raw[#raw + 1] = { x = x, z = z } end
    for i = 0, 40 do add(-5 + i * 0.25, -10) end
    for i = 1, 80 do
      local a = -math.pi / 2 + math.pi * i / 80
      add(5 + 10 * math.cos(a), 10 * math.sin(a))
    end
    for i = 1, 40 do add(5 - i * 0.25, 10) end
    for i = 1, 80 do
      local a = math.pi / 2 + math.pi * i / 80
      add(-5 + 10 * math.cos(a), 10 * math.sin(a))
    end
    local ox, oz = raw[1].x, raw[1].z
    for i = 1, #raw do
      raw[i].x, raw[i].z = raw[i].x - ox, raw[i].z - oz
    end
    if #raw > 2 then raw[#raw] = nil end
  end
  return raw
end

local function corridorEdgeVisibility(nodes, left, right, halfWidth)
  local count = #nodes
  local leftVisible, rightVisible = {}, {}
  local exclusion = halfWidth + 0.12
  for i = 1, count do
    local j = i % count + 1
    local function covered(edge)
      local mx = (edge[i].x + edge[j].x) * 0.5
      local mz = (edge[i].z + edge[j].z) * 0.5
      for k = 1, count do
        local kn = k % count + 1
        local delta = math.abs(k - i)
        delta = math.min(delta, count - delta)
        -- Ignore the local neighbourhood of this same course branch. Only
        -- another, non-local branch can cover this boundary (figure-eight
        -- crossing); otherwise adjacent segments would erase every edge.
        if delta > 5 then
          local d = distancePointSegment(mx, mz,
            nodes[k].x, nodes[k].z, nodes[kn].x, nodes[kn].z)
          if d < exclusion then return true end
        end
      end
      return false
    end
    leftVisible[i] = not covered(left)
    rightVisible[i] = not covered(right)
  end
  return leftVisible, rightVisible
end

function DriftTest.build(shape, origin, forward, halfWidth, driverLanes)
  if shape ~= "circle" and shape ~= "eight" and shape ~= "oval" then
    return nil, "UNKNOWN_SHAPE"
  end
  halfWidth = math.max(0.5, tonumber(halfWidth) or 3.5)
  local raw = makeRaw(shape)
  if #raw < 32 then return nil, "TOO_FEW_POINTS" end

  local fx, fz = normalize(
    forward and forward.x or 1,
    forward and forward.z or 0)
  local rx, rz = -fz, fx
  local ox = origin and origin.x or 0
  local oy = origin and origin.y or 0
  local oz = origin and origin.z or 0
  local nodes, left, right, boundsL, boundsR = {}, {}, {}, {}, {}

  for i = 1, #raw do
    local x = ox + raw[i].x * fx + raw[i].z * rx
    local z = oz + raw[i].x * fz + raw[i].z * rz
    nodes[i] = vec3(x, oy + 0.12, z)
    boundsL[i], boundsR[i] = -halfWidth, halfWidth
  end

  for i = 1, #nodes do
    local prev = nodes[(i - 2) % #nodes + 1]
    local nextNode = nodes[i % #nodes + 1]
    local tx, tz = normalize(nextNode.x - prev.x, nextNode.z - prev.z)
    local nx, nz = -tz, tx
    left[i] = vec3(nodes[i].x + nx * halfWidth, nodes[i].y, nodes[i].z + nz * halfWidth)
    right[i] = vec3(nodes[i].x - nx * halfWidth, nodes[i].y, nodes[i].z - nz * halfWidth)
  end

  local leftVisible, rightVisible =
    corridorEdgeVisibility(nodes, left, right, halfWidth)

  -- Reuse the production Driver's lane geometry. Lane 1 is the rightmost
  -- slot: its centre is negative in the route's signed lateral frame.
  -- The circle follows that slot centre; the eight follows nodes unchanged.
  local laneNodes, laneBoundsL, laneBoundsR = {}, {}, {}
  local rightLaneCenter=driverLanes and driverLanes.centers and
    driverLanes.centers[1] or 0
  local rightLaneOuter=driverLanes and driverLanes.left or -halfWidth
  local roadLeft=driverLanes and driverLanes.left or -halfWidth
  local roadRight=driverLanes and driverLanes.right or halfWidth
  local laneOffset=-rightLaneCenter
  for i = 1, #nodes do
    local prev = nodes[(i - 2) % #nodes + 1]
    local nextNode = nodes[i % #nodes + 1]
    local tx, tz = normalize(nextNode.x - prev.x, nextNode.z - prev.z)
    local rightX, rightZ = tz, -tx
    laneNodes[i] = vec3(
      nodes[i].x + rightX * laneOffset,
      nodes[i].y,
      nodes[i].z + rightZ * laneOffset)
    -- Bounds are the exact right-lane slot from Driver, translated into
    -- the shifted path's lateral frame (outer edge .. yellow divider).
    -- Keep the complete two-lane road available to the production
    -- coordinator; the route itself starts at the right-lane centre.
    laneBoundsL[i] = roadLeft-rightLaneCenter
    laneBoundsR[i] = roadRight-rightLaneCenter
  end

  return {
    shape = shape,
    nodes = nodes,
    laneNodes = laneNodes,
    laneBoundsL = laneBoundsL,
    laneBoundsR = laneBoundsR,
    laneOffset = laneOffset,
    laneName = "RIGHT",
    laneIndex = 1,
    laneCount = driverLanes and driverLanes.count or 1,
    laneWidth = driverLanes and driverLanes.slotWidth or halfWidth*2,
    left = left,
    right = right,
    boundsL = boundsL,
    boundsR = boundsR,
    leftVisible = leftVisible,
    rightVisible = rightVisible,
    width = halfWidth * 2,
    loop = true
  }
end

return DriftTest
