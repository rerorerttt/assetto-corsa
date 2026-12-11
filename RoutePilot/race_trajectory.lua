-- RoutePilot/race_trajectory.lua
-- Full-width, vehicle-footprint-constrained racing line and braking envelope.
-- The optimizer works in route-relative lateral coordinates and has no fixed lanes.

local Geometry = require("route_geometry")
local VehicleModel = require("race_vehicle_model")
local Planner = {}

local CANDIDATES = 13
local BODY_MARGIN = 0.42
local STATION_STEP = 6.0
local PLANNER_SAFETY = 0.90
local NUMERIC_SPEED_CEILING = 180.0

local function clamp(v, lo, hi)
  return math.max(lo, math.min(hi, v))
end

local function safe(v, fallback)
  if type(v) ~= "number" or v ~= v or
      v == math.huge or v == -math.huge then
    return fallback or 0
  end
  return v
end

local function signedAngle(ax, az, bx, bz)
  return math.atan2(ax * bz - az * bx,
    clamp(ax * bx + az * bz, -1, 1))
end

local function normalize(x, z)
  local length = math.sqrt(x * x + z * z)
  if length < 1e-8 then return 0, 1 end
  return x / length, z / length
end

local function distance(a, b)
  local dx, dz = b.x - a.x, b.z - a.z
  return math.sqrt(dx * dx + dz * dz)
end

local function boundsForSample(sample, route, boundsAt, segmentCount)
  if not sample or type(boundsAt) ~= "function" then return nil, nil end
  local count = math.max(1, segmentCount or 1)
  local segment = clamp(math.floor(safe(sample.seg, 1)), 1, count)
  local nextSegment = route.loop and
    (segment < count and segment + 1 or 1) or
    math.min(segment + 1, count + 1)
  local left0, right0 = boundsAt(segment)
  local left1, right1 = boundsAt(nextSegment)
  if type(left0) ~= "number" or type(right0) ~= "number" or
      type(left1) ~= "number" or type(right1) ~= "number" then
    return nil, nil
  end
  local t = clamp(safe(sample.t), 0, 1)
  local left = left0 + (left1 - left0) * t
  local right = right0 + (right1 - right0) * t
  if left ~= left or right ~= right or left >= right then return nil, nil end
  return left, right
end

local function footprintEnvelope(route, progress, distanceAhead, car, sample, boundsAt, segmentCount)
  local aabb = car and car.aabbSize
  local halfWidth = math.max(0.65, safe(aabb and aabb.x, 2.0) * 0.5)
  local halfLength = math.max(1.2, safe(aabb and aabb.z, 4.5) * 0.5)
  local before = Geometry.sample(route, progress + distanceAhead - halfLength)
  local after = Geometry.sample(route, progress + distanceAhead + halfLength)
  local sweep = 0
  if before and after then
    local angle = math.abs(signedAngle(before.tx, before.tz, after.tx, after.tz))
    sweep = halfLength * math.abs(math.sin(angle * 0.5))
  end
  local left, right = boundsForSample(sample, route, boundsAt, segmentCount)
  if not left or not right then return nil, nil end
  local envelope = halfWidth + BODY_MARGIN + sweep
  return left + envelope, right - envelope
end

local function candidatePoint(sample, offset)
  return {
    x = sample.x - sample.tz * offset,
    z = sample.z + sample.tx * offset,
    offset = offset
  }
end

local function localCandidateCost(station, offset, speed)
  local clearance = math.max(0, math.min(
    offset - station.safeMin, station.safeMax - offset))
  local edge = 0.025 / ((clearance + 0.30) * (clearance + 0.30))
  local anchor = 0.0007 * (offset - station.anchorOffset) *
    (offset - station.anchorOffset)
  return edge + anchor
end

local function tripleCost(a, b, c, stationA, stationB, stationC, model, speed)
  local abx, abz = b.x - a.x, b.z - a.z
  local bcx, bcz = c.x - b.x, c.z - b.z
  local ds1 = math.sqrt(abx * abx + abz * abz)
  local ds2 = math.sqrt(bcx * bcx + bcz * bcz)
  if ds1 < 0.1 or ds2 < 0.1 then return 1e6 end
  local curvature = signedAngle(abx, abz, bcx, bcz) /
    math.max(0.1, (ds1 + ds2) * 0.5)
  local lateralLimit = math.max(5.0, VehicleModel.lateralAccel(model, speed))
  local timeCost = ((ds1 + ds2) * 0.5) *
    math.sqrt(math.abs(curvature) / lateralLimit) * 25.0
  local slope1 = (stationB.offsets[1] or 0)
  local slope2 = (stationC.offsets[1] or 0)
  local slopeChange = ((stationC.offsets[2] or 0) - (stationB.offsets[2] or 0))
  -- Offset second difference is calculated from the selected state pair below.
  return timeCost, slope1, slope2, slopeChange
end

local function buildCandidateLattice(route, progress, car, boundsAt, segmentCount, speed, initialOffset)
  local horizon = clamp(225.0 + speed * 1.55, 250.0, 360.0)
  if not route.loop then horizon = math.min(horizon, math.max(0, route.total - progress)) end
  if route.loop then horizon = math.min(horizon, route.total * 0.85) end
  local count = math.max(3, math.floor(horizon / STATION_STEP) + 1)
  local halfWidth = math.max(0.65, safe(car and car.aabbSize and car.aabbSize.x, 2.0) * 0.5)
  local halfLength = math.max(1.2, safe(car and car.aabbSize and car.aabbSize.z, 4.5) * 0.5)
  local stations = {}

  for i = 1, count do
    local d = math.min(horizon, (i - 1) * STATION_STEP)
    local sample = Geometry.sample(route, progress + d)
    if not sample then break end
    local lo, hi = footprintEnvelope(route, progress, d, car, sample,
      boundsAt, segmentCount)
    if not lo or not hi then return nil, "BOUNDARY_DATA_INVALID" end
    local center = (lo + hi) * 0.5
    local fits = lo <= hi
    if not fits then lo, hi = center, center end
    local anchor = i == 1 and
      clamp(safe(initialOffset, center), lo, hi) or center
    local station = {
      d = d, s = sample.s, sample = sample,
      safeMin = lo, safeMax = hi, fits = fits,
      anchorOffset = anchor, offsets = {}, points = {}
    }
    for j = 1, CANDIDATES do
      local t = (j - 1) / (CANDIDATES - 1)
      local offset = lo + (hi - lo) * t
      station.offsets[j] = offset
      station.points[j] = candidatePoint(sample, offset)
    end
    stations[#stations + 1] = station
  end
  if #stations < 3 then return nil, "RACE_HORIZON_TOO_SHORT" end
  return stations
end

local function optimizeLateralPath(stations, model, speed)
  local count = #stations
  local previous = {}
  for a = 1, CANDIDATES do
    previous[a] = {}
    for b = 1, CANDIDATES do
      local sa, sb = stations[1], stations[2]
      local ds = math.max(0.1, sb.d - sa.d)
      local slope = (sb.offsets[b] - sa.offsets[a]) / ds
      previous[a][b] = localCandidateCost(sa, sa.offsets[a], speed) +
        localCandidateCost(sb, sb.offsets[b], speed) + 0.10 * slope * slope
    end
  end

  local backtrack = {}
  for i = 3, count do
    local current = {}
    local backLayer = {}
    for b = 1, CANDIDATES do
      current[b] = {}
      backLayer[b] = {}
    end
    local stationA, stationB, stationC =
      stations[i - 2], stations[i - 1], stations[i]
    for a = 1, CANDIDATES do
      for b = 1, CANDIDATES do
        local baseCost = previous[a][b]
        if baseCost and baseCost < 1e20 then
          local pa = stationA.points[a]
          local pb = stationB.points[b]
          local ds1 = math.max(0.1, stationB.d - stationA.d)
          local abx, abz = pb.x - pa.x, pb.z - pa.z
          local abLength = math.sqrt(abx * abx + abz * abz)
          for c = 1, CANDIDATES do
            local pc = stationC.points[c]
            local bcx, bcz = pc.x - pb.x, pc.z - pb.z
            local bcLength = math.sqrt(bcx * bcx + bcz * bcz)
            local cost
            if abLength < 0.1 or bcLength < 0.1 then
              cost = baseCost + 1e5
            else
              local curvature = signedAngle(abx, abz, bcx, bcz) /
                math.max(0.1, (abLength + bcLength) * 0.5)
              local lateralLimit = math.max(5.0,
                VehicleModel.lateralAccel(model, speed))
              local timeCost = ((abLength + bcLength) * 0.5) *
                math.sqrt(math.abs(curvature) / lateralLimit) * 25.0
              local slope1 = (stationB.offsets[b] - stationA.offsets[a]) / ds1
              local ds2 = math.max(0.1, stationC.d - stationB.d)
              local slope2 = (stationC.offsets[c] - stationB.offsets[b]) / ds2
              local slopeChange = slope2 - slope1
              local smoothCost = 300.0 * ((ds1 + ds2) * 0.5) *
                slopeChange * slopeChange
              local movementCost = 0.10 * slope2 * slope2
              cost = baseCost + timeCost + smoothCost + movementCost +
                localCandidateCost(stationC, stationC.offsets[c], speed)
            end
            local old = current[b][c]
            if old == nil or cost < old then
              current[b][c] = cost
              backLayer[b][c] = a
            end
          end
        end
      end
    end
    previous = current
    backtrack[i] = backLayer
  end

  local bestA, bestB, bestCost = 1, 1, math.huge
  for a = 1, CANDIDATES do
    for b = 1, CANDIDATES do
      local cost = previous[a][b]
      if cost and cost < bestCost then
        bestCost, bestA, bestB = cost, a, b
      end
    end
  end
  local selected = {}
  selected[count - 1], selected[count] = bestA, bestB
  for i = count, 3, -1 do
    local a = backtrack[i][selected[i - 1]] and
      backtrack[i][selected[i - 1]][selected[i]]
    if not a then return nil end
    selected[i - 2] = a
  end

  local result = {}
  for i = 1, count do
    local station = stations[i]
    local index = selected[i] or math.floor((CANDIDATES + 1) * 0.5)
    local point = station.points[index]
    result[i] = {
      d = station.d, s = station.s, sample = station.sample,
      x = point.x, z = point.z,
      tx = station.sample.tx, tz = station.sample.tz,
      curvature = safe(station.sample.k),
      offset = station.offsets[index],
      baseOffset = station.offsets[index],
      safeMin = station.safeMin, safeMax = station.safeMax,
      fits = station.fits
    }
  end
  return result
end

local function interpolatePlan(samples, distanceAhead)
  if not samples or #samples == 0 then return nil end
  local d = clamp(safe(distanceAhead), 0, samples[#samples].d)
  local lo, hi = 1, #samples
  while lo <= hi do
    local mid = math.floor((lo + hi) * 0.5)
    if samples[mid].d <= d then lo = mid + 1 else hi = mid - 1 end
  end
  local i = clamp(hi, 1, #samples - 1)
  local a, b = samples[i], samples[i + 1]
  local span = math.max(1e-6, b.d - a.d)
  local t = clamp((d - a.d) / span, 0, 1)
  local aTx = safe(a.tx, safe(a.sample and a.sample.tx))
  local aTz = safe(a.tz, safe(a.sample and a.sample.tz, 1))
  local bTx = safe(b.tx, safe(b.sample and b.sample.tx, aTx))
  local bTz = safe(b.tz, safe(b.sample and b.sample.tz, aTz))
  local tx, tz = normalize(
    aTx + (bTx - aTx) * t,
    aTz + (bTz - aTz) * t)
  local result = {}
  for _, key in ipairs({"x", "z", "offset", "curvature", "speed",
      "safeMin", "safeMax", "baseOffset"}) do
    result[key] = safe(a[key]) + (safe(b[key]) - safe(a[key])) * t
  end
  result.tx, result.tz = tx, tz
  result.d = d
  result.s = a.s + (b.s - a.s) * t
  return result
end

local function rebuildPath(basePlan, model, currentSpeed, offsetFunction)
  if not basePlan or not basePlan.samples or #basePlan.samples < 3 then return nil end
  local base = basePlan.samples
  local samples = {}
  for i = 1, #base do
    local source = base[i]
    local requested = offsetFunction and
      offsetFunction(source.d, source.baseOffset) or source.baseOffset
    local offset = clamp(safe(requested, source.baseOffset),
      source.safeMin, source.safeMax)
    local point = candidatePoint(source.sample, offset)
    samples[i] = {
      d = source.d, s = source.s, sample = source.sample,
      x = point.x, z = point.z, offset = offset,
      baseOffset = source.baseOffset,
      safeMin = source.safeMin, safeMax = source.safeMax,
      fits = source.fits,
      offsetClamped = math.abs(offset - safe(requested, offset)) > 0.30
    }
  end

  for i = 1, #samples do
    local before = samples[math.max(1, i - 1)]
    local after = samples[math.min(#samples, i + 1)]
    local tx, tz = normalize(after.x - before.x, after.z - before.z)
    samples[i].tx, samples[i].tz = tx, tz
    if i > 1 and i < #samples then
      local a, b, c = samples[i - 1], samples[i], samples[i + 1]
      local abx, abz = b.x - a.x, b.z - a.z
      local bcx, bcz = c.x - b.x, c.z - b.z
      local ab = math.sqrt(abx * abx + abz * abz)
      local bc = math.sqrt(bcx * bcx + bcz * bcz)
      samples[i].curvature = ab > 0.1 and bc > 0.1 and
        signedAngle(abx, abz, bcx, bcz) / math.max(0.1, (ab + bc) * 0.5) or 0
    else
      samples[i].curvature = 0
    end
  end

  local caps = {}
  for i = 1, #samples do
    local sample = samples[i]
    local curvature = math.abs(safe(sample.curvature))
    local baseLat = safe(model and model.baseLateral, 7.0) *
      safe(model and model.surfaceGrip, 1.0)
    local aero = safe(model and model.aeroLateral, 0.0002)
    local denominator = curvature - PLANNER_SAFETY * aero
    local aeroCap = NUMERIC_SPEED_CEILING
    if denominator > 0.000015 then
      aeroCap = math.sqrt(math.max(0.1,
        PLANNER_SAFETY * baseLat / denominator))
    end
    -- The aero equation alone can exceed the car's absolute lateral limit.
    -- Apply both constraints: speed-dependent downforce and the measured/class
    -- maximum lateral acceleration. This keeps F1 cars fast without inventing
    -- grip beyond the vehicle model.
    local maxLat = math.max(4.5,
      safe(model and model.maxLateral, baseLat))
    local absoluteCap = curvature > 0.000001 and
      math.sqrt(PLANNER_SAFETY * maxLat / curvature) or
      NUMERIC_SPEED_CEILING
    local cap = clamp(math.min(aeroCap, absoluteCap),
      0, NUMERIC_SPEED_CEILING)
    if not sample.fits then cap = 0 end
    caps[i] = cap
  end

  local speeds = {}
  for i = 1, #samples do speeds[i] = caps[i] end

  -- Braking envelope: a car must already be slow enough before reaching a turn.
  for i = #samples - 1, 1, -1 do
    local ds = math.max(0.1, samples[i + 1].d - samples[i].d)
    local decel = VehicleModel.brakeAccel(model, speeds[i + 1])
    local reachable = math.sqrt(math.max(0,
      speeds[i + 1] * speeds[i + 1] + 2.0 * decel * ds))
    speeds[i] = math.min(speeds[i], reachable)
  end

  -- Acceleration envelope: a weak car is not asked to reach an impossible
  -- speed in the first few metres after a tight corner.
  local previousSpeed = math.max(0, safe(currentSpeed))
  for i = 2, #samples do
    local ds = math.max(0.1, samples[i].d - samples[i - 1].d)
    local accel = VehicleModel.forwardAccel(model, previousSpeed)
    local reachable = math.sqrt(math.max(0,
      previousSpeed * previousSpeed + 2.0 * accel * ds))
    speeds[i] = math.min(speeds[i], reachable)
    previousSpeed = speeds[i]
  end

  for i = 1, #samples do samples[i].speed = speeds[i] end
  return {
    samples = samples,
    total = samples[#samples].d,
    startProgress = basePlan.startProgress,
    route = basePlan.route,
    model = model
  }
end

function Planner.build(route, progress, car, model, boundsAt, segmentCount,
    currentOffset, currentSpeed)
  if not route or type(boundsAt) ~= "function" then
    return nil, "RACE_ROUTE_OR_BOUNDARIES_UNAVAILABLE"
  end
  local stations, reason = buildCandidateLattice(route, progress, car,
    boundsAt, segmentCount, currentSpeed, currentOffset)
  if not stations then return nil, reason end
  local optimized = optimizeLateralPath(stations, model, currentSpeed)
  if not optimized then return nil, "RACING_LINE_OPTIMIZATION_FAILED" end
  return {
    samples = optimized,
    startProgress = progress,
    route = route,
    builtSpeed = currentSpeed,
    length = optimized[#optimized].d
  }
end


function Planner.shift(plan, distanceAdvanced)
  if not plan or not plan.samples or #plan.samples < 3 then
    return nil, "BASE_PLAN_UNAVAILABLE"
  end
  local advance = clamp(safe(distanceAdvanced), 0, plan.length or plan.samples[#plan.samples].d)
  local first = interpolatePlan(plan.samples, advance)
  local routeSample = Geometry.sample(plan.route, plan.startProgress + advance)
  if not first or not routeSample then return nil, "PLAN_REBASE_FAILED" end

  local samples = {{
    d = 0, s = routeSample.s, sample = routeSample,
    x = first.x, z = first.z, tx = first.tx, tz = first.tz,
    offset = first.baseOffset, curvature = first.curvature,
    speed = first.speed, baseOffset = first.baseOffset,
    safeMin = first.safeMin, safeMax = first.safeMax, fits = true
  }}
  for i = 1, #plan.samples do
    local source = plan.samples[i]
    if source.d > advance + 0.05 then
      samples[#samples + 1] = {
        d = source.d - advance, s = source.s, sample = source.sample,
        x = source.x, z = source.z, tx = source.tx, tz = source.tz,
        offset = source.baseOffset, curvature = source.curvature,
        speed = source.speed, baseOffset = source.baseOffset,
        safeMin = source.safeMin, safeMax = source.safeMax,
        fits = source.fits
      }
    end
  end
  if #samples < 3 then return nil, "PLAN_REBASE_HORIZON_TOO_SHORT" end
  return {
    samples = samples,
    total = samples[#samples].d,
    startProgress = routeSample.s,
    route = plan.route,
    length = samples[#samples].d,
    builtSpeed = plan.builtSpeed
  }
end

function Planner.rebuildPath(basePlan, model, currentSpeed, offsetFunction)
  return rebuildPath(basePlan, model, currentSpeed, offsetFunction)
end

function Planner.sample(plan, distanceAhead)
  if not plan then return nil end
  return interpolatePlan(plan.samples, distanceAhead)
end

function Planner.baseOffsetAt(plan, distanceAhead)
  local sample = interpolatePlan(plan and plan.samples, distanceAhead)
  return sample and sample.baseOffset or nil
end

function Planner.safeBoundsAt(plan, distanceAhead)
  local sample = interpolatePlan(plan and plan.samples, distanceAhead)
  if not sample then return nil, nil end
  return sample.safeMin, sample.safeMax
end

return Planner

