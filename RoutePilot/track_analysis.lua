-- RoutePilot/track_analysis.lua
-- One-time semantic classification of the complete recorded route.
-- Sections are derived from distance-smoothed signed curvature and accumulated
-- turning angle, not from individual route nodes.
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

local function classifySection(peak, totalAngle, length, active,
    directionChanges, bridged)
  if not active then
    if peak >= 0.0015 and (totalAngle >= 0.10 or length >= 100.0) then
      return "GENTLE"
    end
    return "STRAIGHT"
  end

  local kind
  if peak >= 0.055 or (peak >= 0.032 and totalAngle >= 0.80) then
    kind = "TIGHT_CORNER"
  elseif peak >= 0.018 or totalAngle >= 0.42 then
    kind = "CORNER"
  else
    kind = "SWEEP"
  end

  if directionChanges > 0 and totalAngle >= 0.24 then
    return "LINKED_S"
  end
  if bridged then
    return "LINKED_" .. kind
  end
  return kind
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

  local raw, smooth, magnitude = {}, {}, {}
  local seed, corner = {}, {}
  for i = 1, count do
    local sample = sampleFn(route, (i - 1) * spacing)
    raw[i] = safe(sample and sample.k)
  end

  -- Smooth over distance, not recorded-node count. A broad weighted window
  -- suppresses spline noise while retaining the shape of a real corner.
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
  end

  -- A corner must have both meaningful curvature and meaningful accumulated
  -- heading change over a physical distance. A single sharp sample or a
  -- sequence of shallow bends can never seed a corner on its own.
  local localTurn, turnSign = {}, {}
  for i = 1, count do
    local signedAngle = 0
    for delta = -5, 5 do
      signedAngle = signedAngle +
        smooth[indexAt(i + delta, count, loop)] * spacing
    end
    localTurn[i] = math.abs(signedAngle)
    turnSign[i] = signedAngle >= 0 and 1 or -1
    seed[i] = (magnitude[i] >= 0.018 and localTurn[i] >= 0.34) or
      (magnitude[i] >= 0.030 and localTurn[i] >= 0.24)
    corner[i] = seed[i] == true
  end

  -- Grow each seed into the shoulders of the same turn. The lower threshold
  -- is deliberately unavailable as a seed: it only joins a corner already
  -- proven by sustained curvature and accumulated turn.
  for i = 1, count do
    if seed[i] then
      for delta = -3, 3 do
        local j = indexAt(i + delta, count, loop)
        if smooth[j] * turnSign[i] >= 0.0055 then
          corner[j] = true
          turnSign[j] = turnSign[i]
        end
      end
    end
  end

  -- Bridge only tiny gaps inside an already established corner. This joins
  -- noisy spline samples without joining two distinct bends across a straight.
  local maxGap = math.max(1, math.floor(20.0 / spacing + 0.5))
  local scan = 1
  while scan <= count do
    if corner[scan] then
      scan = scan + 1
    else
      local first = scan
      while scan <= count and not corner[scan] do scan = scan + 1 end
      local gap = scan - first
      if first > 1 and scan <= count and gap <= maxGap then
        local leftSign = turnSign[first - 1]
        local rightSign = turnSign[scan]
        if leftSign ~= 0 and leftSign == rightSign then
          for j = first, scan - 1 do
            corner[j] = true
            turnSign[j] = leftSign
          end
        end
      end
    end
  end
  if loop and not corner[1] and not corner[count] then
    local leading, trailing = 0, 0
    while leading < count and not corner[leading + 1] do leading = leading + 1 end
    while trailing < count and not corner[count - trailing] do trailing = trailing + 1 end
    if leading + trailing > 0 and leading + trailing <= maxGap then
      for j = 1, leading do corner[j] = true end
      for j = count - trailing + 1, count do corner[j] = true end
    end
  end

  -- Reject short/noisy components after joining. A retained corner must be a
  -- continuous physical zone with a real turn angle, not scattered coloured
  -- samples. Loop routes are traversed from a state transition for seam safety.
  local startIndex = 1
  if loop then
    for j = 1, count do
      local previous = indexAt(j - 1, count, true)
      if corner[j] ~= corner[previous] then startIndex = j break end
    end
  end
  local componentStart, processed, cursor = {}, 0, startIndex
  while processed < count do
    local isCorner = corner[cursor]
    local indices = {}
    while processed < count and corner[cursor] == isCorner do
      indices[#indices + 1] = cursor
      cursor = indexAt(cursor + 1, count, loop)
      processed = processed + 1
    end
    if isCorner then
      local peak, angle, signedAngle = 0, 0, 0
      for _, j in ipairs(indices) do
        peak = math.max(peak, magnitude[j])
        angle = angle + magnitude[j] * spacing
        signedAngle = signedAngle + smooth[j] * spacing
      end
      local length = #indices * spacing
      -- A cyan zone is one sustained turn in one direction. Opposite bends
      -- are separate turns; short wiggles cannot survive this component test.
      if peak < 0.018 or math.abs(signedAngle) < 0.38 or
          length < 24.0 or math.abs(signedAngle) < angle * 0.58 then
        for _, j in ipairs(indices) do corner[j] = false end
      end
    end
  end

  -- Recompute the final continuous section sequence after filtering.
  startIndex = 1
  if loop then
    for j = 1, count do
      local previous = indexAt(j - 1, count, true)
      if corner[j] ~= corner[previous] then startIndex = j break end
    end
  end

  local kind, sectionId, sections = {}, {}, {}
  local cursor2, done = startIndex, 0
  while done < count do
    local isCorner = corner[cursor2]
    local indices = {}
    while done < count and corner[cursor2] == isCorner do
      indices[#indices + 1] = cursor2
      cursor2 = indexAt(cursor2 + 1, count, loop)
      done = done + 1
    end
    local peak, angle, netAngle = 0, 0, 0
    local positive, negative, previousSign, directionChanges = false, false, 0, 0
    for _, j in ipairs(indices) do
      local k = smooth[j]
      peak = math.max(peak, math.abs(k))
      angle = angle + math.abs(k) * spacing
      netAngle = netAngle + k * spacing
      if k > 0.002 then positive = true elseif k < -0.002 then negative = true end
      local sign = math.abs(k) >= 0.002 and (k > 0 and 1 or -1) or 0
      if sign ~= 0 then
        if previousSign ~= 0 and sign ~= previousSign then directionChanges = directionChanges + 1 end
        previousSign = sign
      end
    end
    if positive and negative and directionChanges == 0 then directionChanges = 1 end
    local firstIndex, lastIndex = indices[1], indices[#indices]
    local startDistance = (firstIndex - 1) * spacing
    local endDistance = (lastIndex - 1) * spacing
    local id = #sections + 1
    local sectionKind = isCorner and "TIGHT_CORNER" or "STRAIGHT"
    sections[#sections + 1] = {
      id=id, kind=sectionKind, startDistance=startDistance,
      endDistance=endDistance, length=#indices * spacing,
      peakCurvature=peak, totalAngle=angle, netAngle=netAngle,
      directionChanges=directionChanges,
      linked=directionChanges > 0
    }
    for _, j in ipairs(indices) do
      kind[j] = sectionKind
      sectionId[j] = id
    end
  end

  -- The map and the race planner share these exact section labels. Purple is
  -- every non-corner zone (including gentle curves); cyan is the complete
  -- connected steep corner. Blue is only the straight approach whose reference
  -- speed envelope must already be below the heavy-braking threshold.
  local mapKind, points = {}, {}
  local nominalTop, nominalGrip, nominalBrake = 55.0, 15.0, 12.0
  local previewSpeed = {}
  for i = 1, count do
    local sample = sampleFn(route, (i - 1) * spacing)
    mapKind[i] = corner[i] and "CORNER" or "STRAIGHT"
    local k = corner[i] and magnitude[i] or 0
    local limit = k > 0 and math.sqrt(nominalGrip / math.max(0.0001, k)) or nominalTop
    previewSpeed[i] = math.min(nominalTop, limit)
    points[i] = {x=safe(sample and sample.x), z=safe(sample and sample.z),
      kind=mapKind[i], sectionId=sectionId[i] or 0}
  end

  local passes = loop and count or count - 1
  for _ = 1, (loop and 2 or 1) do
    for step = 1, passes do
      local i = loop and (count - step + 1) or (count - step)
      local j = i + 1
      if j > count then j = 1 end
      local allowed = math.sqrt(previewSpeed[j] * previewSpeed[j] +
        2.0 * nominalBrake * spacing)
      if allowed < previewSpeed[i] then previewSpeed[i] = allowed end
    end
  end

  local brakeThreshold = nominalTop * 0.72
  for i = 1, count do
    if mapKind[i] == "STRAIGHT" and previewSpeed[i] < brakeThreshold then
      mapKind[i] = "BRAKE"
      points[i].kind = "BRAKE"
    end
  end

  -- Merge tiny gaps in a braking approach, then reject short isolated blue
  -- fragments. Blue is a single continuous approach to a detected cyan turn.
  local brakeMask = {}
  for i = 1, count do brakeMask[i] = mapKind[i] == "BRAKE" end
  local maxBrakeGap = math.max(1, math.floor(16.0 / spacing + 0.5))
  local scanBrake = 1
  while scanBrake <= count do
    if brakeMask[scanBrake] then
      scanBrake = scanBrake + 1
    else
      local first = scanBrake
      while scanBrake <= count and not brakeMask[scanBrake] do
        scanBrake = scanBrake + 1
      end
      local gap = scanBrake - first
      if first > 1 and scanBrake <= count and gap <= maxBrakeGap then
        local containsCorner = false
        for j = first, scanBrake - 1 do
          if corner[j] then containsCorner = true break end
        end
        if not containsCorner then
          for j = first, scanBrake - 1 do brakeMask[j] = true end
        end
      end
    end
  end
  local i = 1
  while i <= count do
    if not brakeMask[i] then
      i = i + 1
    else
      local first = i
      while i <= count and brakeMask[i] do i = i + 1 end
      if (i - first) * spacing < 24.0 then
        for j = first, i - 1 do brakeMask[j] = false end
      end
    end
  end
  local mapSectionId, mapSectionCount = {}, 0
  local previousMapKind = nil
  for i = 1, count do
    if brakeMask[i] then
      mapKind[i] = "BRAKE"
    elseif corner[i] then
      mapKind[i] = "CORNER"
    else
      mapKind[i] = "STRAIGHT"
    end
    points[i].kind = mapKind[i]
    if mapKind[i] ~= previousMapKind then
      mapSectionCount = mapSectionCount + 1
      previousMapKind = mapKind[i]
    end
    mapSectionId[i] = mapSectionCount
    points[i].mapSectionId = mapSectionCount
  end

  local mapCounts = {STRAIGHT=0,CORNER=0,BRAKE=0}
  local lastMapKind = nil
  for i = 1, count do
    if mapKind[i] ~= lastMapKind then
      mapCounts[mapKind[i]] = mapCounts[mapKind[i]] + 1
      lastMapKind = mapKind[i]
    end
  end
  if loop and count > 1 and mapKind[1] == mapKind[count] and mapCounts[mapKind[1]] > 1 then
    mapCounts[mapKind[1]] = mapCounts[mapKind[1]] - 1
  end

  return {
    count=count, spacing=spacing, total=total, loop=loop,
    rawCurvature=raw, curvature=smooth, magnitude=magnitude,
    kind=kind, mapKind=mapKind, mapSectionId=mapSectionId, points=points,
    sectionId=sectionId, sections=sections, counts=mapCounts
  }
end

-- Stable route signature: invalidate the cached map only when route geometry,
-- length, loop state or recorded centreline changes.
function TrackAnalysis.signature(route, sampleFn)
  if not route or type(sampleFn) ~= "function" then return nil end
  local hash = 5381
  local function mix(value)
    local n = math.floor(safe(value) * 10.0 + 0.5)
    hash = (hash * 33 + n) % 2147483647
  end
  mix(route.total)
  mix(route.loop and 1 or 0)
  local stride = math.max(12.0, safe(route.total) / 96.0)
  local distance = 0
  while distance < route.total do
    local p = sampleFn(route, distance)
    if p then mix(p.x) mix(p.z) end
    distance = distance + stride
  end
  return string.format("RPTA7_%d_%d_%d", math.floor(safe(route.total) * 10),
    route.loop and 1 or 0, hash)
end

function TrackAnalysis.serialize(analysis, signature)
  if not analysis or not analysis.points or not signature then return nil end
  local out = {string.format("RPTA6 %s %d %.5f %.3f %d",
    signature, analysis.count, analysis.spacing, analysis.total,
    analysis.loop and 1 or 0)}
  for i = 1, analysis.count do
    local p = analysis.points[i]
    out[#out + 1] = string.format("%s %s %d %d %.7f %.3f %.3f",
      analysis.kind[i] or "STRAIGHT", analysis.mapKind[i] or "STRAIGHT",
      math.floor(safe(analysis.sectionId[i])),
      math.floor(safe(analysis.mapSectionId and analysis.mapSectionId[i])),
      safe(analysis.curvature[i]), safe(p and p.x), safe(p and p.z))
  end
  return table.concat(out, "\n") .. "\n"
end

function TrackAnalysis.parse(raw, expectedSignature)
  if type(raw) ~= "string" or raw == "" then return nil end
  local header = string.match(raw, "^([^\r\n]+)")
  local version, signature, count, spacing, total, loop =
    string.match(header or "", "^(%S+)%s+(%S+)%s+(%d+)%s+([%d%.%-]+)%s+([%d%.%-]+)%s+(%d+)$")
  count, spacing, total = tonumber(count), tonumber(spacing), tonumber(total)
  if version ~= "RPTA6" or signature ~= expectedSignature or
      not count or count < 3 or count > 1801 or
      not spacing or spacing <= 0 or not total then return nil end
  local result = {count=count, spacing=spacing, total=total,
    loop=loop=="1", kind={}, mapKind={}, sectionId={}, curvature={},
    mapSectionId={}, points={}, sections={}, counts={}}
  local lineIndex = 0
  for line in string.gmatch(raw, "[^\r\n]+") do
    if lineIndex > 0 then
      local kind, mapKind, sid, mapSid, k, x, z =
        string.match(line, "^(%S+)%s+(%S+)%s+(%d+)%s+(%d+)%s+([%d%.eE%+%-]+)%s+([%d%.eE%+%-]+)%s+([%d%.eE%+%-]+)$")
      sid, mapSid, k, x, z = tonumber(sid), tonumber(mapSid),
        tonumber(k), tonumber(x), tonumber(z)
      if not kind or not mapKind or not sid or not mapSid or not finite(k) or
          not finite(x) or not finite(z) then return nil end
      local i = lineIndex
      result.kind[i], result.mapKind[i] = kind, mapKind
      result.sectionId[i], result.mapSectionId[i] = sid, mapSid
      result.curvature[i] = k
      result.points[i] = {x=x,z=z,kind=mapKind,
        sectionId=sid,mapSectionId=mapSid}
    end
    lineIndex = lineIndex + 1
  end
  if lineIndex - 1 ~= count then return nil end
  for i = 1, count do
    local p = result.points[i]
    local last = result.sections[#result.sections]
    if not last or last.id ~= p.sectionId then
      last = {id=p.sectionId,kind=result.kind[i],mapKind=p.kind,
        startDistance=(i-1)*spacing,endDistance=(i-1)*spacing,length=spacing,
        peakCurvature=0,totalAngle=0,netAngle=0,directionChanges=0}
      result.sections[#result.sections+1] = last
    else
      last.endDistance=(i-1)*spacing
      last.length=last.length+spacing
    end
    local curvature=result.curvature[i]
    last.peakCurvature=math.max(last.peakCurvature,math.abs(curvature))
    last.totalAngle=last.totalAngle+math.abs(curvature)*spacing
    last.netAngle=last.netAngle+curvature*spacing
  end
  result.counts.STRAIGHT, result.counts.CORNER, result.counts.BRAKE = 0,0,0
  local lastMapKind=nil
  for i=1,count do
    local k=result.mapKind[i]
    if k~=lastMapKind then
      result.counts[k]=(result.counts[k] or 0)+1
      lastMapKind=k
    end
  end
  return result
end


return TrackAnalysis
