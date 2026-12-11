-- RoutePilot/map_track_analysis.lua
-- Shared race-performance model: geometry segmentation for the map and
-- vehicle-specific speed/braking primitives for the Race driver.
-- This module does not own spawn, recovery, route projection or controls.
local TrackAnalysis = {}

local function clamp(v, lo, hi)
  return math.max(lo, math.min(hi, v))
end

local function finite(v)
  return type(v) == "number" and v == v and
    v ~= math.huge and v ~= -math.huge
end

local function safe(v, fallback)
  return finite(v) and v or (fallback or 0)
end

local function indexAt(index, count, loop)
  if loop then return ((index - 1) % count) + 1 end
  return clamp(index, 1, count)
end

local function collectRuns(mask, signs, count, loop)
  -- Callers may omit direction signs (for categorical map sections).
  -- Normalize the optional argument before any indexed access.
  if type(signs) ~= "table" then signs = nil end
  local start = 1
  if loop then
    for i = 1, count do
      local previous = indexAt(i - 1, count, true)
      if mask[i] ~= mask[previous] or
          (mask[i] and signs and signs[i] ~= signs[previous]) then
        start = i
        break
      end
    end
  end
  local runs, cursor, processed = {}, start, 0
  while processed < count do
    local value = mask[cursor]
    local active, sign = value == true, signs and signs[cursor] or 0
    local indices = {}
    while processed < count and mask[cursor] == value and
        (not active or not signs or signs[cursor] == sign) do
      indices[#indices + 1] = cursor
      cursor = indexAt(cursor + 1, count, loop)
      processed = processed + 1
    end
    runs[#runs + 1] = {active=active, sign=sign, indices=indices}
  end
  return runs
end

-- Reusable per-car performance primitives. All values use SI units.
function TrackAnalysis.cornerSpeed(curvature, lateralAccel, safety)
  local k = math.abs(safe(curvature))
  if k < 1e-7 then return math.huge end
  local grip = math.max(0.1, safe(lateralAccel, 10.0))
  return math.sqrt(grip * clamp(safe(safety, 0.90), 0.1, 1.0) / k)
end

function TrackAnalysis.brakingSpeed(targetSpeed, distance, brakeDecel)
  local target = math.max(0, safe(targetSpeed))
  local room = math.max(0, safe(distance))
  local decel = math.max(0.1, safe(brakeDecel, 8.0))
  return math.sqrt(target * target + 2.0 * decel * room)
end

-- Reserve longitudinal grip when the car is already cornering. This is a
-- friction-circle approximation; it prevents the planner from assuming the
-- full measured straight-line brake deceleration while heavily loaded laterally.
function TrackAnalysis.availableBraking(brakeDecel, speed, curvature, lateralAccel)
  local decel = math.max(0.1, safe(brakeDecel, 8.0))
  local grip = math.max(0.1, safe(lateralAccel, 10.0))
  local lateralDemand = safe(speed) * safe(speed) * math.abs(safe(curvature))
  local use = clamp(lateralDemand / grip, 0, 0.92)
  return decel * math.sqrt(math.max(0.15, 1.0 - use * use))
end

function TrackAnalysis.build(route, sampleFn, requestedIntervals)
  if not route or type(sampleFn) ~= "function" then return nil end
  local total = safe(route.total)
  if total < 35.0 then return nil end

  local loop = route.loop == true
  local intervals = clamp(math.floor(safe(requestedIntervals,
    math.floor(total / 5.0 + 0.5)) + 0.5), 80, 2400)
  local count = loop and intervals or intervals + 1
  local spacing = total / intervals
  if count < 3 or spacing <= 0 then return nil end

  -- Map colours use a fixed, documented reference envelope only for display.
  -- The Race driver does NOT use these constants: it supplies each car's
  -- measured grip and braking capability to the functions above.
  local referenceSpeed = 55.0
  local referenceGrip = 12.0
  local referenceBrake = 8.5
  local cornerDemand = referenceGrip * 1.02
  local minCornerLength = 16.0
  local minCornerAngle = 0.22
  local brakeDelta = 0.75

  local raw, smooth, magnitude, signs = {}, {}, {}, {}
  for i = 1, count do
    local sample = sampleFn(route, (i - 1) * spacing)
    raw[i] = safe(sample and sample.k)
  end

  -- Distance-based smoothing removes Catmull-Rom sampling noise. The window
  -- scales with route sample spacing and never merges opposite turn directions.
  for i = 1, count do
    local weighted, weightSum = 0, 0
    for delta = -3, 3 do
      local j = indexAt(i + delta, count, loop)
      local weight = 4 - math.abs(delta)
      weighted = weighted + raw[j] * weight
      weightSum = weightSum + weight
    end
    smooth[i] = weighted / math.max(1, weightSum)
    magnitude[i] = math.abs(smooth[i])
    signs[i] = smooth[i] > 1e-5 and 1 or (smooth[i] < -1e-5 and -1 or 0)
  end

  -- A real corner must be a sustained, same-direction bend with enough
  -- integrated heading change AND enough lateral demand at the reference
  -- speed. Tiny spline kinks and shallow steering corrections remain purple.
  local candidate, corner = {}, {}
  for i = 1, count do
    candidate[i] = magnitude[i] * referenceSpeed * referenceSpeed >= cornerDemand
    corner[i] = false
  end

  for _, run in ipairs(collectRuns(candidate, signs, count, loop)) do
    if run.active then
      local totalAngle, peakDemand = 0, 0
      for _, j in ipairs(run.indices) do
        totalAngle = totalAngle + magnitude[j] * spacing
        peakDemand = math.max(peakDemand,
          magnitude[j] * referenceSpeed * referenceSpeed)
      end
      local length = #run.indices * spacing
      if length >= minCornerLength and totalAngle >= minCornerAngle and
          peakDemand >= cornerDemand then
        for _, j in ipairs(run.indices) do corner[j] = true end
      end
    end
  end

  -- Only corner bodies create speed targets. The backward pass identifies
  -- the approach where braking is required; the corner itself stays cyan.
  local targetSpeed, previewSpeed = {}, {}
  for i = 1, count do
    local limit = referenceSpeed
    if corner[i] and magnitude[i] > 1e-7 then
      limit = TrackAnalysis.cornerSpeed(magnitude[i], referenceGrip, 0.90)
    end
    targetSpeed[i] = math.min(referenceSpeed, limit)
    previewSpeed[i] = targetSpeed[i]
  end

  local passes = loop and 3 or 1
  for _ = 1, passes do
    for step = 1, (loop and count or count - 1) do
      local i = loop and (count - step + 1) or (count - step)
      local j = i + 1
      if j > count then j = 1 end
      local allowed = TrackAnalysis.brakingSpeed(
        previewSpeed[j], spacing, referenceBrake)
      if allowed < previewSpeed[i] then previewSpeed[i] = allowed end
    end
  end

  local mapKind, points = {}, {}
  for i = 1, count do
    local sample = sampleFn(route, (i - 1) * spacing)
    if corner[i] then
      mapKind[i] = "CORNER"
    elseif previewSpeed[i] < referenceSpeed - brakeDelta then
      mapKind[i] = "BRAKE"
    else
      mapKind[i] = "STRAIGHT"
    end
    points[i] = {
      x=safe(sample and sample.x),
      z=safe(sample and sample.z),
      kind=mapKind[i],
      sectionId=0
    }
  end

  local sectionId, sections = {}, {}
  local finalRuns = collectRuns(mapKind, nil, count, loop)
  for _, run in ipairs(finalRuns) do
    local indices = run.indices
    local firstIndex = indices[1]
    local peak, angle, netAngle = 0, 0, 0
    for _, j in ipairs(indices) do
      peak = math.max(peak, magnitude[j])
      angle = angle + magnitude[j] * spacing
      netAngle = netAngle + smooth[j] * spacing
    end
    local id = #sections + 1
    sections[#sections + 1] = {
      id=id, kind=mapKind[firstIndex],
      startDistance=(firstIndex - 1) * spacing,
      endDistance=(indices[#indices] - 1) * spacing,
      length=#indices * spacing, peakCurvature=peak,
      totalAngle=angle, netAngle=netAngle
    }
    for _, j in ipairs(indices) do
      sectionId[j] = id
      points[j].sectionId = id
    end
  end

  local mapCounts = {STRAIGHT=0,CORNER=0,BRAKE=0}
  local previousKind = nil
  for i = 1, count do
    if mapKind[i] ~= previousKind then
      mapCounts[mapKind[i]] = mapCounts[mapKind[i]] + 1
      previousKind = mapKind[i]
    end
  end
  if loop and count > 1 and mapKind[1] == mapKind[count] and
      mapCounts[mapKind[1]] > 1 then
    mapCounts[mapKind[1]] = mapCounts[mapKind[1]] - 1
  end

  return {
    count=count, spacing=spacing, total=total, loop=loop,
    rawCurvature=raw, curvature=smooth, magnitude=magnitude,
    corner=corner, kind=mapKind, mapKind=mapKind, points=points,
    sectionId=sectionId, sections=sections, counts=mapCounts,
    targetSpeed=targetSpeed, previewSpeed=previewSpeed,
    referenceSpeed=referenceSpeed, referenceGrip=referenceGrip,
    referenceBrake=referenceBrake
  }
end

return TrackAnalysis
