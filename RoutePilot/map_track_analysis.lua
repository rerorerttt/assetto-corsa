-- RoutePilot/map_track_analysis.lua
-- Robust track geometry classification and reusable per-car speed primitives.
-- Purple is the default. Cyan is reserved for sustained tight corner bodies.
-- Blue is only the calculated braking approach before a cyan corner.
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

local function median(values)
  table.sort(values)
  local n = #values
  if n == 0 then return 0 end
  if n % 2 == 1 then return values[(n + 1) * 0.5] end
  return (values[n * 0.5] + values[n * 0.5 + 1]) * 0.5
end

local function collectRuns(mask, signs, count, loop)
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

local function signedHeadingChange(a, b)
  if not a or not b then return 0 end
  local cross = safe(a.tx) * safe(b.tz) - safe(a.tz) * safe(b.tx)
  local dot = safe(a.tx) * safe(b.tx) + safe(a.tz) * safe(b.tz)
  return math.atan2(cross, dot)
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

  -- Reference values are used only to explain map colours. Race control uses
  -- the individual car's measured grip and braking estimates.
  local referenceSpeed = 55.0
  local referenceGrip = 12.0
  local referenceBrake = 8.5

  -- Corner-body gate: radius <= 118 m, sustained for >= 18 m and >= 0.25 rad.
  -- This deliberately rejects ordinary sweeping bends and spline noise.
  local cornerEnterCurvature = 1.0 / 118.0
  local minCornerLength = 18.0
  local minCornerAngle = 0.25
  local headingWindow = 9.0
  local brakeSafety = 1.08

  local raw, smooth, magnitude, signs = {}, {}, {}, {}
  for i = 1, count do
    local distance = (i - 1) * spacing
    local before = sampleFn(route, distance - headingWindow)
    local after = sampleFn(route, distance + headingWindow)
    raw[i] = signedHeadingChange(before, after) / (2.0 * headingWindow)
  end

  -- Median filter suppresses isolated spline/recording kinks without smearing
  -- the beginning and end of a real turn over a long distance.
  for i = 1, count do
    local window = {}
    for delta = -2, 2 do
      window[#window + 1] = raw[indexAt(i + delta, count, loop)]
    end
    smooth[i] = median(window)
    magnitude[i] = math.abs(smooth[i])
    signs[i] = smooth[i] > 1e-5 and 1 or (smooth[i] < -1e-5 and -1 or 0)
  end

  local candidate, corner = {}, {}
  for i = 1, count do
    candidate[i] = magnitude[i] >= cornerEnterCurvature
    corner[i] = false
  end

  local turnRuns = {}
  for _, run in ipairs(collectRuns(candidate, signs, count, loop)) do
    if run.active then
      local integratedAngle, peakCurvature = 0, 0
      for _, j in ipairs(run.indices) do
        integratedAngle = integratedAngle + magnitude[j] * spacing
        peakCurvature = math.max(peakCurvature, magnitude[j])
      end
      local length = #run.indices * spacing
      if length >= minCornerLength and integratedAngle >= minCornerAngle then
        run.length = length
        run.peakCurvature = peakCurvature
        run.cornerSpeed = TrackAnalysis.cornerSpeed(
          peakCurvature, referenceGrip, 0.90)
        turnRuns[#turnRuns + 1] = run
        for _, j in ipairs(run.indices) do corner[j] = true end
      end
    end
  end

  -- Braking is a separate approach interval, never the turn body itself.
  -- For each corner, calculate the start point from the kinematic equation
  -- d=(Vref^2-Ventry^2)/(2*a), with a small map-only safety allowance.
  local brake = {}
  for i = 1, count do brake[i] = false end
  for _, run in ipairs(turnRuns) do
    local entrySpeed = run.cornerSpeed
    local required = math.max(0,
      (referenceSpeed * referenceSpeed - entrySpeed * entrySpeed) /
      (2.0 * referenceBrake)) * brakeSafety
    if loop then required = math.min(required, total * 0.45) end
    local travelled = 0
    local cursor = run.indices[1] - 1
    while travelled < required and travelled < total do
      if loop then
        cursor = indexAt(cursor, count, true)
      elseif cursor < 1 then
        break
      end
      if corner[cursor] then break end
      brake[cursor] = true
      travelled = travelled + spacing
      cursor = cursor - 1
    end
  end

  local mapKind, points = {}, {}
  local targetSpeed, brakingStartDistance = {}, {}
  for i = 1, count do
    if corner[i] then
      mapKind[i] = "CORNER"
      targetSpeed[i] = TrackAnalysis.cornerSpeed(
        magnitude[i], referenceGrip, 0.90)
    elseif brake[i] then
      mapKind[i] = "BRAKE"
      targetSpeed[i] = referenceSpeed
    else
      mapKind[i] = "STRAIGHT"
      targetSpeed[i] = referenceSpeed
    end
    local sample = sampleFn(route, (i - 1) * spacing)
    points[i] = {
      x=safe(sample and sample.x),
      z=safe(sample and sample.z),
      kind=mapKind[i],
      sectionId=0
    }
  end

  local sections, sectionId = {}, {}
  for _, run in ipairs(collectRuns(mapKind, nil, count, loop)) do
    local indices = run.indices
    local firstIndex = indices[1]
    local peak, angle = 0, 0
    for _, j in ipairs(indices) do
      peak = math.max(peak, magnitude[j])
      angle = angle + magnitude[j] * spacing
    end
    local id = #sections + 1
    sections[#sections + 1] = {
      id=id, kind=mapKind[firstIndex],
      startDistance=(firstIndex - 1) * spacing,
      endDistance=(indices[#indices] - 1) * spacing,
      length=#indices * spacing,
      peakCurvature=peak, totalAngle=angle
    }
    for _, j in ipairs(indices) do
      sectionId[j] = id
      points[j].sectionId = id
    end
  end

  local counts = {STRAIGHT=0,CORNER=0,BRAKE=0}
  for i = 1, count do counts[mapKind[i]] = counts[mapKind[i]] + 1 end

  return {
    count=count, spacing=spacing, total=total, loop=loop,
    rawCurvature=raw, curvature=smooth, magnitude=magnitude,
    corner=corner, brake=brake, kind=mapKind, mapKind=mapKind,
    points=points, sectionId=sectionId, sections=sections, counts=counts,
    targetSpeed=targetSpeed, turnRuns=turnRuns,
    referenceSpeed=referenceSpeed, referenceGrip=referenceGrip,
    referenceBrake=referenceBrake
  }
end

return TrackAnalysis
