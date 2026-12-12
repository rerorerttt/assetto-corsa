-- RoutePilot spatial scenario memory V1.
-- Track-independent road-pattern fingerprints with per-vehicle adaptation.
-- Hot-path reads are constant-time; geometry sampling and persistence are throttled.
local M = {}
local Geometry = require("route_geometry")
local MAGIC = "RP_SPATIAL_SCENARIO_V1"
local scenarios, vehicles = {}, {}
local path, log = nil, function() end
local dirty, saveBusy, saveTimer = false, false, 0
local SAVE_INTERVAL = 12.0
local SAMPLE_INTERVAL = 0.50

local function clamp(v, lo, hi) return math.max(lo, math.min(hi, v)) end
local function finite(v)
  return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end
local function num(v, fallback) return finite(v) and v or fallback end
local function keyPart(v)
  return tostring(v or "unknown"):gsub("[^%w_%-]", "_"):sub(1, 48)
end
local function freshScenario()
  return { pace = 1.0, clean = 0, failures = 0, bestSpeed = 0 }
end
local function freshVehicle()
  return { accel = 4.0, brake = 8.5, lateral = 12.0, steer = 1.0,
    samples = 0, clean = 0, failures = 0, confidence = 0 }
end
local function scenarioFor(key)
  local s = scenarios[key]
  if not s then s = freshScenario(); scenarios[key] = s end
  return s
end
local function vehicleFor(id)
  local key = keyPart(id)
  local v = vehicles[key]
  if not v then v = freshVehicle(); vehicles[key] = v end
  return v, key
end

-- Curvature is quantized by magnitude and direction, not world coordinates.
-- The resulting signature survives changes of track location and scale.
function M.describe(route, progress)
  if not route or not finite(progress) then return nil end
  local tokens, magnitudes, maxK, maxIndex, sumK, signChanges, active = {}, {}, 0, 1, 0, 0, 0
  local previousSign = 0
  for i = 0, 9 do
    local sample = Geometry.sample(route, progress + i * 10.0)
    if not sample then return nil end
    local k = num(sample.k, 0)
    local magnitude = math.abs(k)
    magnitudes[#magnitudes + 1] = magnitude
    if magnitude > maxK then maxK, maxIndex = magnitude, i + 1 end
    sumK = sumK + magnitude
    local sign = magnitude < 0.00045 and 0 or (k < 0 and -1 or 1)
    if sign ~= 0 then
      active = active + 1
      if previousSign ~= 0 and sign ~= previousSign then signChanges = signChanges + 1 end
      previousSign = sign
    end
    local bin = clamp(math.floor(magnitude * 1000.0 + 0.5), 0, 9)
    tokens[#tokens + 1] = (sign < 0 and "L" or (sign > 0 and "R" or "S")) .. tostring(bin)
  end
  local meanK = sumK / 10.0
  local kind
  if maxK < 0.0018 and meanK < 0.0009 then kind = "STRAIGHT"
  elseif signChanges >= 2 then kind = "CHICANE"
  elseif maxK >= 0.010 then kind = "HAIRPIN"
  elseif maxK >= 0.0045 then kind = "CORNER"
  elseif meanK >= 0.0018 then kind = "SWEEPER"
  else kind = "FAST_BEND" end
  local phase
  if kind == "STRAIGHT" then phase = "ACCEL"
  elseif maxIndex >= 4 and magnitudes[1] < maxK * 0.65 then phase = "APPROACH"
  elseif maxIndex <= 2 then phase = "ENTRY"
  elseif maxIndex >= 8 and magnitudes[10] < magnitudes[8] then phase = "EXIT"
  else phase = "APEX" end
  return table.concat(tokens, ""), kind, maxK, meanK, phase
end

-- A mild, sustained bend is not automatically a corner-speed command.
-- The normal curvature/braking planner remains the authority for safe speed.
function M.isAccelerationZone(route, progress)
  if not route or not finite(progress) then return false, math.huge, math.huge end
  local maxK, sumK = 0, 0
  for i = 0, 5 do
    local sample = Geometry.sample(route, progress + i * 10.0)
    if not sample then return false, math.huge, math.huge end
    local k = math.abs(num(sample.k, 0))
    maxK = math.max(maxK, k)
    sumK = sumK + k
  end
  local meanK = sumK / 6.0
  return maxK < 0.0038 and meanK < 0.0024, maxK, meanK
end

local function serialize()
  local out = { MAGIC }
  for k, s in pairs(scenarios) do
    out[#out + 1] = string.format("S|%s|%.4f|%d|%d|%.2f",
      k, clamp(s.pace, 0.78, 1.06), s.clean or 0, s.failures or 0,
      clamp(s.bestSpeed or 0, 0, 150))
  end
  for k, v in pairs(vehicles) do
    out[#out + 1] = string.format("V|%s|%.3f|%.3f|%.3f|%.3f|%d|%d|%d|%d",
      k, clamp(v.accel, 0.5, 18), clamp(v.brake, 2.5, 22),
      clamp(v.lateral, 7.5, 26), clamp(v.steer, 0.65, 1.10),
      v.samples or 0, v.clean or 0, v.failures or 0, v.confidence or 0)
    for signature, factor in pairs(v.scenarios or {}) do
      out[#out + 1] = string.format("C|%s|%s|%.4f", k, signature, clamp(factor, 0.78, 1.06))
    end
  end
  return table.concat(out, "\n")
end

local function load()
  if not path or not io or type(io.load) ~= "function" then return end
  local ok, raw = pcall(io.load, path)
  if not ok or type(raw) ~= "string" or raw:match("^([^\r\n]+)") ~= MAGIC then return end
  for k, pace, clean, failures, best in raw:gmatch(
      "S|([%w_%-]+)|([%d%.%-]+)|(%d+)|(%d+)|([%d%.%-]+)") do
    local s = scenarioFor(k)
    s.pace = clamp(tonumber(pace) or 1, 0.78, 1.06)
    s.clean, s.failures = tonumber(clean) or 0, tonumber(failures) or 0
    s.bestSpeed = tonumber(best) or 0
  end
  for carKey, signature, factor in raw:gmatch("C|([%w_%-]+)|([%w_%-]+)|([%d%.%-]+)") do
    local v = vehicleFor(carKey)
    v.scenarios = v.scenarios or {}
    v.scenarios[signature] = clamp(tonumber(factor) or 1, 0.78, 1.06)
  end
  for k, accel, brake, lateral, steer, samples, clean, failures, confidence in raw:gmatch(
      "V|([%w_%-]+)|([%d%.%-]+)|([%d%.%-]+)|([%d%.%-]+)|([%d%.%-]+)|(%d+)|(%d+)|(%d+)|(%d+)") do
    local v = vehicleFor(k)
    v.accel = clamp(tonumber(accel) or 4, 0.5, 18)
    v.brake = clamp(tonumber(brake) or 8.5, 2.5, 22)
    v.lateral = clamp(tonumber(lateral) or 12, 7.5, 26)
    v.steer = clamp(tonumber(steer) or 1, 0.65, 1.10)
    v.samples, v.clean = tonumber(samples) or 0, tonumber(clean) or 0
    v.failures, v.confidence = tonumber(failures) or 0, tonumber(confidence) or 0
  end
  log("SCENARIO_MEMORY_LOADED patterns=%d vehicle_profiles=%d",
    (function() local n=0; for _ in pairs(scenarios) do n=n+1 end; return n end)(),
    (function() local n=0; for _ in pairs(vehicles) do n=n+1 end; return n end)())
end

local function save()
  if not dirty or saveBusy or not path or not io or type(io.saveAsync) ~= "function" then return end
  saveBusy, dirty = true, false
  local ok, err = pcall(io.saveAsync, path, serialize(), function(problem)
    saveBusy = false
    if problem then dirty = true; log("SCENARIO_MEMORY_SAVE_FAILED err=%s", tostring(problem)) end
  end, true)
  if not ok then saveBusy = false; dirty = true; log("SCENARIO_MEMORY_SAVE_START_FAILED err=%s", tostring(err)) end
end

function M.setup(filePath, logger)
  path, log = filePath, logger or function() end
  load()
  log("SCENARIO_MEMORY_READY scope=TRACK_INDEPENDENT vehicle_profiles=PER_MODEL")
end

function M.applyVehicleProfile(p, carId)
  if not p then return end
  local v, id = vehicleFor(carId)
  p.scenarioVehicleId = id
  if v.confidence >= 8 then
    p.accelEstimate = clamp(v.accel, 0.5, 18)
    p.brakeAccelEstimate = clamp(v.brake, 2.5, 22)
    p.lateralAccelLimit = clamp(v.lateral, 7.5, 26)
    p.scenarioSteerScale = clamp(v.steer, 0.65, 1.10)
  end
end

function M.update(route, progress, p, carId, dt)
  if not p or not route or not finite(progress) then return end
  p.scenarioSampleTimer = num(p.scenarioSampleTimer, 0) + math.max(0, num(dt, 0))
  if p.scenarioSampleTimer < SAMPLE_INTERVAL then return end
  p.scenarioSampleTimer = p.scenarioSampleTimer - SAMPLE_INTERVAL
  local model, modelKey = vehicleFor(carId)
  local anchor = p.scenarioAnchorProgress
  local moved = anchor == nil or math.abs(progress - anchor) >= 18.0
  if moved then
    local signature, kind, maxK, meanK, phase = M.describe(route, progress)
    if signature then
      local previous = p.scenarioKey
      if previous and previous ~= signature and not p.offTrackRecovering and
          not p.projectionLost and num(p.learningSpeed, 0) > 8.0 and
          math.abs(num(p.slipAngle, 0)) < 0.24 and num(p.wheelSlip, 0) < 0.55 then
        p.scenarioOutcomeKey = previous
        M.success(p, p.learningSpeed)
        p.scenarioOutcomeKey = nil
      end
      if signature ~= previous then
        log("SCENARIO_PATTERN id=%s kind=%s phase=%s key=%s max_k=%.5f mean_k=%.5f",
          tostring(modelKey), tostring(kind), tostring(phase), signature, maxK, meanK)
      end
      p.scenarioKey, p.scenarioKind, p.scenarioPhase = signature, kind, phase
      p.scenarioAnchorProgress = progress
      p.scenarioMaxCurvature, p.scenarioMeanCurvature = maxK, meanK
    end
  end
  if not p.scenarioKey then return end
  local accel = clamp(num(p.accelEstimate, model.accel), 0.5, 18)
  local brake = clamp(num(p.brakeAccelEstimate, model.brake), 2.5, 22)
  local lateral = clamp(num(p.lateralAccelLimit, model.lateral), 7.5, 26)
  local alpha = model.confidence < 8 and 0.12 or 0.035
  model.accel = model.accel + (accel - model.accel) * alpha
  model.brake = model.brake + (brake - model.brake) * alpha
  model.lateral = model.lateral + (lateral - model.lateral) * alpha
  model.samples = (model.samples or 0) + 1
  model.confidence = math.min(10000, (model.confidence or 0) + 1)
  if p.offTrackRecovering or p.projectionLost then
    model.failures = (model.failures or 0) + 1
  elseif math.abs(num(p.slipAngle, 0)) < 0.24 and num(p.wheelSlip, 0) < 0.55 then
    model.clean = (model.clean or 0) + 1
  end
  p.scenarioModelKey = modelKey
  dirty = true
end

function M.speedFactor(signature, carId)
  if not signature then return 1.0 end
  local s = scenarios[signature]
  local base = s and s.pace or 1.0
  local v = vehicles[keyPart(carId)]
  local learned = 1.0
  -- A car-specific scenario factor is deliberately kept separate from the
  -- shared pattern. Different models never inherit another model's trim.
  if v and v.scenarios and v.scenarios[signature] then
    learned = v.scenarios[signature]
  end
  return clamp(base * learned, 0.72, 1.06)
end

function M.failure(p, reason)
  if not p or not p.scenarioKey then return end
  local s = scenarioFor(p.scenarioKey)
  s.failures = (s.failures or 0) + 1
  s.pace = math.max(0.90, s.pace * 0.985)
  local v = vehicleFor(p.scenarioVehicleId)
  v.scenarios = v.scenarios or {}
  local old = v.scenarios[p.scenarioKey] or 1.0
  v.scenarios[p.scenarioKey] = math.max(0.78, old * 0.94)
  v.failures = (v.failures or 0) + 1
  dirty = true
  log("SCENARIO_FAILURE type=%s kind=%s key=%s shared_pace=%.3f car_pace=%.3f",
    tostring(reason), tostring(p.scenarioKind), p.scenarioKey, s.pace,
    v.scenarios[p.scenarioKey])
end

function M.success(p, speed)
  local signature = p and (p.scenarioOutcomeKey or p.scenarioKey)
  if not signature then return end
  local s = scenarioFor(signature)
  s.clean = (s.clean or 0) + 1
  s.bestSpeed = math.max(s.bestSpeed or 0, num(speed, 0))
  -- Promote only after repeated clean samples; one lucky pass cannot overwrite
  -- a safer profile or a previously established best.
  if s.clean >= 3 and s.failures <= math.max(1, s.clean * 0.10) then
    s.pace = math.min(1.06, s.pace + 0.002)
    local v = vehicleFor(p.scenarioVehicleId)
    v.scenarios = v.scenarios or {}
    local old = v.scenarios[signature] or 1.0
    v.scenarios[signature] = math.min(1.06, old + 0.003)
    dirty = true
    log("SCENARIO_RECIPE_VALIDATED kind=%s key=%s clean=%d failures=%d pace=%.3f car_pace=%.3f",
      tostring(p.scenarioKind), signature, s.clean, s.failures, s.pace,
      v.scenarios[signature])
  else
    dirty = true
  end
end

function M.updateClock(dt)
  saveTimer = saveTimer + math.max(0, num(dt, 0))
  if saveTimer >= SAVE_INTERVAL then saveTimer = saveTimer - SAVE_INTERVAL; save() end
end
function M.flush() save() end
return M
