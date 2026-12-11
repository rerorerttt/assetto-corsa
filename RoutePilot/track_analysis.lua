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
    core[i] = magnitude[i] >= 0.0075 or
      (magnitude[i] >= 0.0022 and angleWindow >= 0.14)
    active[i] = core[i]
    bridged[i] = false
  end

  -- Join nearby corner cores into one linked sequence when the gap is short.
  local maxGap = math.max(1, math.floor(28.0 / spacing + 0.5))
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

  -- Collapse the geometric section labels into the three driving states
  -- used by both the map and the race controller.
  local driveKind, driveTargetSpeed, driveSectionId, driveDistanceToTurn = {}, {}, {}, {}
  local sectionById = {}
  for _, section in ipairs(sections) do
    sectionById[section.id] = section
  end
  for index = 1, count do
    driveKind[index] = "ACCEL"
    driveTargetSpeed[index] = 90.0
    driveSectionId[index] = sectionId[index] or 0
    driveDistanceToTurn[index] = 0.0
  end

  for _, section in ipairs(sections) do
    -- Total angle alone can describe a long gentle arc. Only a genuinely
    -- sharp local curvature becomes a cyan turn section; light bends stay purple.
    local isTurn = safe(section.peakCurvature) >= 0.018
    if isTurn then
      local peak = math.max(0.001, safe(section.peakCurvature))
      -- Keep the nominal turn speed conservative and consistent across car
      -- models; runtime physics and the corridor planner remain safety limits.
      local cornerSpeed = clamp(math.sqrt(13.5 / peak), 19.4, 45.0)
      -- Use a conservative nominal deceleration so the visible blue zone
      -- begins before the weaker-braking cars reach their stopping point.
      -- Cover the full 90 m/s RoutePilot speed envelope (324 km/h).
      -- A short fixed cap would colour too little road blue and start
      -- braking too late for high-speed cars.
      local brakeDistance = clamp(
        (90.0 * 90.0 - cornerSpeed * cornerSpeed) / (2.0 * 6.0),
        35.0, 650.0)

      for index = 1, count do
        if sectionId[index] == section.id then
          driveKind[index] = "TURN"
          driveTargetSpeed[index] = cornerSpeed
          driveSectionId[index] = section.id
          driveDistanceToTurn[index] = 0.0
        end
      end

      -- Mark the approach to this corner as a full-braking zone. Existing
      -- corner sections always take precedence when two zones overlap.
      for index = 1, count do
        local distance = (index - 1) * spacing
        local gap = section.startDistance - distance
        if loop and gap < 0 then gap = gap + total end
        if gap >= 0 and gap <= brakeDistance and
            driveKind[index] ~= "TURN" then
          local replaceBrake = driveKind[index] ~= "BRAKE"
          if not replaceBrake then
            local oldSection = sectionById[driveSectionId[index]]
            local oldGap = math.huge
            if oldSection then
              oldGap = oldSection.startDistance - distance
              if loop and oldGap < 0 then oldGap = oldGap + total end
            end
            replaceBrake = gap < oldGap
          end
          if replaceBrake then
            driveKind[index] = "BRAKE"
            driveTargetSpeed[index] = cornerSpeed
            driveSectionId[index] = section.id
            driveDistanceToTurn[index] = gap
          end
        end
      end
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
    sectionId = sectionId,
    sections = sections,
    sectionById = sectionById,
    driveKind = driveKind,
    driveTargetSpeed = driveTargetSpeed,
    driveSectionId = driveSectionId,
    driveDistanceToTurn = driveDistanceToTurn,
    counts = counts
  }
end

function TrackAnalysis.sampleAtDistance(analysis, distance)
  if not analysis or not analysis.count or analysis.count < 1 then
    return nil
  end
  local total = math.max(0.001, safe(analysis.total))
  local spacing = math.max(0.001, safe(analysis.spacing, 1.0))
  local s = safe(distance)
  if analysis.loop then
    s = ((s % total) + total) % total
  else
    s = clamp(s, 0, total)
  end
  local index = clamp(math.floor(s / spacing) + 1, 1, analysis.count)
  local sectionId = analysis.driveSectionId and
    analysis.driveSectionId[index] or
    (analysis.sectionId and analysis.sectionId[index]) or 0
  local section = analysis.sectionById and analysis.sectionById[sectionId] or nil
  return analysis.driveKind and analysis.driveKind[index] or "ACCEL",
    sectionId,
    analysis.driveTargetSpeed and analysis.driveTargetSpeed[index] or 90.0,
    section,
    analysis.driveDistanceToTurn and analysis.driveDistanceToTurn[index] or 0.0,
    index
end

return TrackAnalysis
