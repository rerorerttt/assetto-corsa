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
  local active, core, bridged = {}, {}, {}
  for i = 1, count do
    local sample = sampleFn(route, (i - 1) * spacing)
    raw[i] = safe(sample and sample.k)
  end

  -- A 7-station weighted window suppresses recorded-node noise while keeping
  -- the sign of a real S-bend. The separate absolute-angle window prevents
  -- opposing bends from cancelling into a false straight.
  for i = 1, count do
    local weighted, weightSum = 0, 0
    for delta = -3, 3 do
      local j = indexAt(i + delta, count, loop)
      local weight = 4 - math.abs(delta)
      weighted = weighted + raw[j] * weight
      weightSum = weightSum + weight
    end
    local k = weighted / math.max(1, weightSum)
    smooth[i] = k
    magnitude[i] = math.abs(k)
  end

  for i = 1, count do
    local angleWindow = 0
    for delta = -3, 3 do
      local j = indexAt(i + delta, count, loop)
      -- Integrate the smoothed magnitude, not raw node noise. Opposite sides
      -- of a real S-bend still add, but alternating spline jitter disappears.
      angleWindow = angleWindow + magnitude[j] * spacing
    end
    -- A peak catches a compact hairpin; accumulated angle catches a long,
    -- gentle sweep that would be missed by a point curvature threshold.
    -- Only sustained, genuinely tight curvature seeds a corner section.
    -- The former low-curvature/angle alternative merged long gentle sweeps
    -- into one giant corner whenever a single hairpin appeared nearby.
    -- Hysteresis seed: isolated moderate curvature does not create a corner.
    -- The lower threshold is used only after a stronger sustained seed has
    -- established a continuous turn section.
    core[i] = magnitude[i] >= 0.0140
    active[i] = core[i]
    bridged[i] = false
  end

  -- Retain a moderate-curvature run only when its integrated turn is
  -- meaningful. This rejects short spline jitter and shallow map wiggles.
  local scan = 1
  while scan <= count do
    if active[scan] then
      local first = scan
      local peak, angle = 0, 0
      while scan <= count and active[scan] do
        peak = math.max(peak, magnitude[scan])
        angle = angle + magnitude[scan] * spacing
        scan = scan + 1
      end
      if peak < 0.020 and angle < 0.30 then
        for j = first, scan - 1 do active[j] = false end
      end
    else
      scan = scan + 1
    end
  end

  -- Join only very short gaps between corner cores. A wider gap belongs
  -- to the purple acceleration zone and must not be swallowed by a nearby turn.
  local maxGap = math.max(1, math.floor(12.0 / spacing + 0.5))
  local i = 1
  while i <= count do
    if active[i] then
      i = i + 1
    else
      local first = i
      while i <= count and not active[i] do i = i + 1 end
      local last = i - 1
      local gapCount = last - first + 1
      if first > 1 and i <= count and gapCount <= maxGap then
        for j = first, last do
          active[j] = true
          bridged[j] = true
        end
      end
    end
  end

  -- Apply the same short-gap merge across the start/finish seam of a loop.
  if loop and count > 2 and not active[1] and not active[count] then
    local leading, trailing = 0, 0
    while leading < count and not active[leading + 1] do
      leading = leading + 1
    end
    while trailing < count and not active[count - trailing] do
      trailing = trailing + 1
    end
    if leading + trailing > 0 and leading + trailing <= maxGap then
      for j = 1, leading do active[j] = true bridged[j] = true end
      for j = count - trailing + 1, count do
        active[j] = true
        bridged[j] = true
      end
    end
  end

  -- Start a loop traversal at a real state transition so the first and last
  -- portions of a corner crossing the line are represented as one section.
  local startIndex = 1
  if loop then
    local found = false
    for j = 1, count do
      local previous = indexAt(j - 1, count, true)
      if active[j] ~= active[previous] then
        startIndex = j
        found = true
        break
      end
    end
    if not found then startIndex = 1 end
  end

  local kind, sectionId = {}, {}
  local sections, counts = {}, {
    STRAIGHT = 0, GENTLE = 0, SWEEP = 0, CORNER = 0,
    TIGHT_CORNER = 0, LINKED = 0
  }
  local cursor, processed = startIndex, 0
  while processed < count do
    local sectionActive = active[cursor]
    local indices = {}
    while processed < count and active[cursor] == sectionActive do
      indices[#indices + 1] = cursor
      cursor = indexAt(cursor + 1, count, loop)
      processed = processed + 1
    end

    local peak, totalAngle, netAngle = 0, 0, 0
    local positive, negative, hasBridge = false, false, false
    local previousSign, directionChanges = 0, 0
    for _, index in ipairs(indices) do
      local k = smooth[index]
      local ak = math.abs(k)
      peak = math.max(peak, ak)
      totalAngle = totalAngle + ak * spacing
      netAngle = netAngle + k * spacing
      if k > 0.002 then positive = true
      elseif k < -0.002 then negative = true end
      local sign = ak >= 0.002 and (k > 0 and 1 or -1) or 0
      if sign ~= 0 then
        if previousSign ~= 0 and sign ~= previousSign then
          directionChanges = directionChanges + 1
        end
        previousSign = sign
      end
      if bridged[index] then hasBridge = true end
    end
    if positive and negative and directionChanges == 0 then
      directionChanges = 1
    end

    local length = #indices * spacing
    local sectionKind = classifySection(peak, totalAngle, length,
      sectionActive, directionChanges, hasBridge)
    local id = #sections + 1
    local firstIndex, lastIndex = indices[1], indices[#indices]
    local startDistance = (firstIndex - 1) * spacing
    local endDistance = (lastIndex - 1) * spacing
    local record = {
      id = id,
      kind = sectionKind,
      startDistance = startDistance,
      endDistance = endDistance,
      length = length,
      peakCurvature = peak,
      totalAngle = totalAngle,
      netAngle = netAngle,
      directionChanges = directionChanges,
      linked = string.sub(sectionKind, 1, 7) == "LINKED_"
    }
    sections[#sections + 1] = record

    local baseKind = sectionKind
    if string.sub(baseKind, 1, 7) == "LINKED_" then
      baseKind = string.sub(baseKind, 8)
      counts.LINKED = counts.LINKED + 1
    end
    if counts[baseKind] ~= nil then
      counts[baseKind] = counts[baseKind] + 1
    end
    for _, index in ipairs(indices) do
      kind[index] = sectionKind
      sectionId[index] = id
    end
  end

  -- Collapse the detailed legacy labels into the three stable map/driving classes.
  -- A whole connected section receives one class, so a noisy sample cannot split it.
  local sectionMapKind = {}
  for _, section in ipairs(sections) do
    local steep = section.peakCurvature >= 0.0200 or
      (section.peakCurvature >= 0.0140 and section.totalAngle >= 0.30)
    sectionMapKind[section.id] = steep and "CORNER" or "STRAIGHT"
  end
  local mapKind, points = {}, {}
  for i = 1, count do
    local sample = sampleFn(route, (i - 1) * spacing)
    local sid = sectionId[i]
    mapKind[i] = sectionMapKind[sid] or "STRAIGHT"
    points[i] = { x = safe(sample and sample.x), z = safe(sample and sample.z),
      kind = mapKind[i], sectionId = sid or 0 }
  end

  -- Compute a conservative, track-only braking preview. The blue segment is
  -- the approach on which a nominal car must shed speed before a steep corner;
  -- the corner itself remains cyan. Runtime speed still uses each car's own
  -- measured grip/brake envelope and its full-lap backward pass.
  -- The shared map uses one transparent reference envelope only to show
  -- where a representative fast car would begin braking. It never commands
  -- a vehicle: every car builds its own speed envelope from its own grip and
  -- measured brake capability in driver.lua.
  local nominalTop, nominalGrip, nominalBrake = 55.0, 15.0, 12.0
  local localLimit, previewSpeed = {}, {}
  for i = 1, count do
    local k = magnitude[i]
    localLimit[i] = mapKind[i] == "CORNER" and
      math.sqrt(nominalGrip / math.max(0.0001, k)) or nominalTop
    previewSpeed[i] = math.min(nominalTop, localLimit[i])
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
  -- Blue starts at the first point where the reference speed envelope must
  -- fall below its maximum. The reference is for visualization only; live
  -- braking onset is recalculated independently for every car.
  local fullBrakeThreshold = nominalTop - 0.5
  for i = 1, count do
    if mapKind[i] == "STRAIGHT" and
        previewSpeed[i] < fullBrakeThreshold then
      mapKind[i] = "BRAKE"
      points[i].kind = "BRAKE"
    else
      points[i].kind = mapKind[i]
    end
  end

  local mapCounts = {STRAIGHT=0,CORNER=0,BRAKE=0}
  local countedSections = {}
  for i = 1, count do
    local sid = sectionId[i]
    if not countedSections[sid] then
      countedSections[sid] = true
      local firstKind = mapKind[i]
      mapCounts[firstKind] = (mapCounts[firstKind] or 0) + 1
    end
  end
  -- A braking overlay can split the visual part of a straight into two pieces.
  -- Count its visible contiguous runs as separate map sections.
  mapCounts = {STRAIGHT=0,CORNER=0,BRAKE=0}
  local lastMapKind = nil
  for i=1,count do
    if mapKind[i] ~= lastMapKind then
      mapCounts[mapKind[i]] = mapCounts[mapKind[i]] + 1
      lastMapKind = mapKind[i]
    end
  end

  return {
    count = count,
    spacing = spacing,
    total = total,
    loop = loop,
    rawCurvature = raw,
    curvature = smooth,
    magnitude = magnitude,
    kind = kind,
    mapKind = mapKind,
    points = points,
    sectionId = sectionId,
    sections = sections,
    counts = mapCounts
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
  return string.format("RPTA5_%d_%d_%d", math.floor(safe(route.total) * 10),
    route.loop and 1 or 0, hash)
end

function TrackAnalysis.serialize(analysis, signature)
  if not analysis or not analysis.points or not signature then return nil end
  local out = {string.format("RPTA5 %s %d %.5f %.3f %d",
    signature, analysis.count, analysis.spacing, analysis.total,
    analysis.loop and 1 or 0)}
  for i = 1, analysis.count do
    local p = analysis.points[i]
    out[#out + 1] = string.format("%s %s %d %.7f %.3f %.3f",
      analysis.kind[i] or "STRAIGHT", analysis.mapKind[i] or "STRAIGHT",
      math.floor(safe(analysis.sectionId[i])), safe(analysis.curvature[i]),
      safe(p and p.x), safe(p and p.z))
  end
  return table.concat(out, "\n") .. "\n"
end

function TrackAnalysis.parse(raw, expectedSignature)
  if type(raw) ~= "string" or raw == "" then return nil end
  local header = string.match(raw, "^([^\r\n]+)")
  local version, signature, count, spacing, total, loop =
    string.match(header or "", "^(%S+)%s+(%S+)%s+(%d+)%s+([%d%.%-]+)%s+([%d%.%-]+)%s+(%d+)$")
  count, spacing, total = tonumber(count), tonumber(spacing), tonumber(total)
  if version ~= "RPTA5" or signature ~= expectedSignature or
      not count or count < 3 or count > 1801 or
      not spacing or spacing <= 0 or not total then return nil end
  local result = {count=count, spacing=spacing, total=total,
    loop=loop=="1", kind={}, mapKind={}, sectionId={}, curvature={},
    points={}, sections={}, counts={}}
  local lineIndex = 0
  for line in string.gmatch(raw, "[^\r\n]+") do
    if lineIndex > 0 then
      local kind, mapKind, sid, k, x, z =
        string.match(line, "^(%S+)%s+(%S+)%s+(%d+)%s+([%d%.eE%+%-]+)%s+([%d%.eE%+%-]+)%s+([%d%.eE%+%-]+)$")
      sid, k, x, z = tonumber(sid), tonumber(k), tonumber(x), tonumber(z)
      if not kind or not mapKind or not sid or not finite(k) or
          not finite(x) or not finite(z) then return nil end
      local i = lineIndex
      result.kind[i], result.mapKind[i] = kind, mapKind
      result.sectionId[i], result.curvature[i] = sid, k
      result.points[i] = {x=x,z=z,kind=mapKind,sectionId=sid}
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
