-- RoutePilot/map_track_analysis.lua
-- Precise map-only segmentation. This module never changes AI control.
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

local function runStart(mask, signs, count, loop)
  if not loop then return 1 end
  for i = 1, count do
    local previous = indexAt(i - 1, count, true)
    if mask[i] ~= mask[previous] or
        (mask[i] and signs and signs[i] ~= signs[previous]) then
      return i
    end
  end
  return 1
end

local function collectRuns(mask, signs, count, loop)
  local runs, cursor, processed = {}, runStart(mask, signs, count, loop), 0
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

function TrackAnalysis.build(route, sampleFn, requestedIntervals)
  if not route or type(sampleFn) ~= "function" then return nil end
  local total = safe(route.total)
  if total < 35.0 then return nil end

  local loop = route.loop == true
  local intervals = clamp(math.floor(safe(requestedIntervals,
    math.floor(total / 8.0 + 0.5)) + 0.5), 80, 1800)
  local count = loop and intervals or intervals + 1
  local spacing = total / intervals
  if count < 3 or spacing <= 0 then return nil end

  -- Reference envelope is aligned with the Race controller's conservative
  -- lateral-acceleration and braking assumptions, not a curvature-only colour
  -- heuristic. Gentle curves stay purple while the car can hold full speed.
  local nominalTop = 55.0
  local lateralLimit = 12.0
  local brakeDecel = 8.5
  local cornerDemand = lateralLimit * 1.02
  local minimumCornerLength = 16.0
  local minimumCornerAngle = 0.12
  local brakeDelta = 0.75

  local raw, smooth, magnitude, signs = {}, {}, {}, {}
  for i = 1, count do
    local sample = sampleFn(route, (i - 1) * spacing)
    raw[i] = safe(sample and sample.k)
  end

  -- A short distance-based filter removes spline noise without growing a
  -- corner into its entry/exit shoulders. No gap-bridging is performed.
  for i = 1, count do
    local weighted, weightSum = 0, 0
    for delta = -2, 2 do
      local j = indexAt(i + delta, count, loop)
      local weight = 3 - math.abs(delta)
      weighted = weighted + raw[j] * weight
      weightSum = weightSum + weight
    end
    smooth[i] = weighted / math.max(1, weightSum)
    magnitude[i] = math.abs(smooth[i])
    signs[i] = smooth[i] > 0 and 1 or (smooth[i] < 0 and -1 or 0)
  end

  -- A cyan corner is only the portion of a sustained, same-direction turn
  -- whose lateral demand exceeds the full-speed limit. Opposite directions
  -- are separate turns; isolated spikes and shallow bends are rejected.
  local candidate, corner = {}, {}
  for i = 1, count do
    candidate[i] = magnitude[i] * nominalTop * nominalTop >= cornerDemand
    corner[i] = false
  end

  local candidateRuns = collectRuns(candidate, signs, count, loop)
  for _, run in ipairs(candidateRuns) do
    if run.active then
      local peakDemand, totalAngle, netAngle = 0, 0, 0
      for _, j in ipairs(run.indices) do
        local k = smooth[j]
        peakDemand = math.max(peakDemand, magnitude[j] * nominalTop * nominalTop)
        totalAngle = totalAngle + magnitude[j] * spacing
        netAngle = netAngle + k * spacing
      end
      local length = #run.indices * spacing
      if peakDemand >= cornerDemand and length >= minimumCornerLength and
          (totalAngle >= minimumCornerAngle or math.abs(netAngle) >= minimumCornerAngle) then
        for _, j in ipairs(run.indices) do corner[j] = true end
      end
    end
  end

  -- Speed envelope: corner speed limits are propagated backwards using the
  -- available braking distance. This makes blue begin exactly where braking
  -- must start to reach the next corner's safe entry speed.
  local targetSpeed, previewSpeed = {}, {}
  for i = 1, count do
    local limit = nominalTop
    if corner[i] and magnitude[i] > 1e-6 then
      limit = math.sqrt(lateralLimit / magnitude[i])
    end
    targetSpeed[i] = math.min(nominalTop, limit)
    previewSpeed[i] = targetSpeed[i]
  end

  local passes = loop and 2 or 1
  for _ = 1, passes do
    for step = 1, (loop and count or count - 1) do
      local i = loop and (count - step + 1) or (count - step)
      local j = i + 1
      if j > count then j = 1 end
      local allowed = math.sqrt(previewSpeed[j] * previewSpeed[j] +
        2.0 * brakeDecel * spacing)
      if allowed < previewSpeed[i] then previewSpeed[i] = allowed end
    end
  end

  local mapKind, points = {}, {}
  for i = 1, count do
    local sample = sampleFn(route, (i - 1) * spacing)
    if corner[i] then
      mapKind[i] = "CORNER"
    elseif previewSpeed[i] < nominalTop - brakeDelta then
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

  -- Rebuild section IDs from the final displayed classes. This keeps metadata
  -- consistent with the actual purple/blue/cyan boundaries, including loops.
  local sectionId, sections = {}, {}
  local finalRuns = collectRuns(mapKind, nil, count, loop)
  for _, run in ipairs(finalRuns) do
    local indices = run.indices
    local firstIndex, lastIndex = indices[1], indices[#indices]
    local startDistance = (firstIndex - 1) * spacing
    local endDistance = (lastIndex - 1) * spacing
    local peak, angle, netAngle = 0, 0, 0
    for _, j in ipairs(indices) do
      peak = math.max(peak, magnitude[j])
      angle = angle + magnitude[j] * spacing
      netAngle = netAngle + smooth[j] * spacing
    end
    local id = #sections + 1
    sections[#sections + 1] = {
      id=id, kind=mapKind[firstIndex],
      startDistance=startDistance, endDistance=endDistance,
      length=#indices * spacing, peakCurvature=peak,
      totalAngle=angle, netAngle=netAngle
    }
    for _, j in ipairs(indices) do
      sectionId[j] = id
      points[j].sectionId = id
    end
  end

  local mapCounts = {STRAIGHT=0,CORNER=0,BRAKE=0}
  local lastMapKind = nil
  for i = 1, count do
    if mapKind[i] ~= lastMapKind then
      mapCounts[mapKind[i]] = mapCounts[mapKind[i]] + 1
      lastMapKind = mapKind[i]
    end
  end
  if loop and count > 1 and mapKind[1] == mapKind[count] and
      mapCounts[mapKind[1]] > 1 then
    mapCounts[mapKind[1]] = mapCounts[mapKind[1]] - 1
  end

  return {
    count=count, spacing=spacing, total=total, loop=loop,
    rawCurvature=raw, curvature=smooth, magnitude=magnitude,
    kind=mapKind, mapKind=mapKind, points=points,
    sectionId=sectionId, sections=sections, counts=mapCounts,
    targetSpeed=targetSpeed, previewSpeed=previewSpeed
  }
end

return TrackAnalysis
