-- RoutePilot shared adaptive driving policy.
-- V4 keeps V3 section memory, adds shared throttle-slip and yaw-response
-- parameters, and imports the previous V3 file without overwriting it.
local Learning = {}

local MAGIC, LEGACY_MAGIC = "RP_ADAPTIVE_V4", "RP_ADAPTIVE_V3"
local MAX_RECORDS, SAMPLE_DISTANCE, SAVE_INTERVAL = 3000, 8.0, 25.0
local MIN_GRIP, MAX_GRIP = 6.0, 17.0
local records, recordOrder = {}, {}
local recordCount, recordCursor = 0, 1
local dirty, revision, savedRevision = false, 0, 0
local saveTimer, saveBusy = 0.0, false
local filePath, legacyPath, trackTag = nil, nil, "track"
local log = function() end

local function clamp(v, lo, hi) return math.max(lo, math.min(hi, v)) end
local function finite(v)
  return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end
local function cleanKey(value)
  return tostring(value or "unknown"):gsub("[^%w_%-]", "_")
end
local function makeKey(track, bucket, car)
  return cleanKey(track) .. "|" .. tostring(bucket) .. "|" .. cleanKey(car or "*")
end
local function markDirty()
  revision = revision + 1
  dirty = true
end
local function newRecord(seed)
  return {
    grip = clamp(seed or 12.0, MIN_GRIP, MAX_GRIP),
    samples = 0, risks = 0, attempts = 0, bestTime = 0,
    throttleSensitivity = 1.0, yawGain = 1.0,
    bestOffset = 0.0, offsetSamples = 0
  }
end
local function getRecord(key, seed)
  local r = records[key]
  if r then return r end
  if recordCount >= MAX_RECORDS then
    local oldKey = recordOrder[recordCursor]
    if oldKey then records[oldKey] = nil end
    recordOrder[recordCursor] = key
    recordCursor = recordCursor % MAX_RECORDS + 1
  else
    recordCount = recordCount + 1
    recordOrder[recordCount] = key
    if recordCount == MAX_RECORDS then recordCursor = 1 end
  end
  r = newRecord(seed)
  records[key] = r
  markDirty()
  return r
end
local function serialize()
  local keys = {}
  for key in pairs(records) do keys[#keys + 1] = key end
  table.sort(keys)
  local out = { MAGIC }
  for i = 1, #keys do
    local r = records[keys[i]]
    out[#out + 1] = string.format("%s|%.4f|%d|%d|%d|%.4f|%.4f|%.4f|%.4f|%d",
      keys[i], clamp(r.grip, MIN_GRIP, MAX_GRIP),
      math.max(0, math.floor(r.samples or 0)),
      math.max(0, math.floor(r.risks or 0)),
      math.max(0, math.floor(r.attempts or 0)),
      math.max(0, r.bestTime or 0),
      clamp(r.throttleSensitivity or 1.0, 0.80, 1.50),
      clamp(r.yawGain or 1.0, 0.75, 1.30),
      finite(r.bestOffset) and r.bestOffset or 0.0,
      math.max(0, math.floor(r.offsetSamples or 0)))
  end
  return table.concat(out, "\n")
end

local function parseRecord(line, isLegacy)
  local track, bucket, car, grip, samples, risks, attempts, bestTime,
    throttleSensitivity, yawGain, bestOffset, offsetSamples
  if isLegacy then
    track, bucket, car, grip, samples, risks, attempts, bestTime =
      line:match("^([^|]+)|(%d+)|([^|]+)|([%d%.%-]+)|(%d+)|(%d+)|(%d+)|([%d%.%-]+)$")
  else
    track, bucket, car, grip, samples, risks, attempts, bestTime,
      throttleSensitivity, yawGain, bestOffset, offsetSamples =
      line:match("^([^|]+)|(%d+)|([^|]+)|([%d%.%-]+)|(%d+)|(%d+)|(%d+)|([%d%.%-]+)|([%d%.%-]+)|([%d%.%-]+)|([%d%.%-]+)|(%d+)$")
  end
  if not track then return nil end
  grip, samples, risks = tonumber(grip), tonumber(samples), tonumber(risks)
  attempts, bestTime = tonumber(attempts), tonumber(bestTime)
  throttleSensitivity, yawGain = tonumber(throttleSensitivity) or 1.0,
    tonumber(yawGain) or 1.0
  bestOffset, offsetSamples = tonumber(bestOffset) or 0.0, tonumber(offsetSamples) or 0
  if not finite(grip) or not samples or not risks or not attempts or
      not finite(bestTime) or not finite(throttleSensitivity) or not finite(yawGain) or
      not finite(bestOffset) then
    return nil
  end
  local key = track .. "|" .. bucket .. "|" .. car
  if #key > 180 then return nil end
  return key, {
    grip = clamp(grip, MIN_GRIP, MAX_GRIP),
    samples = math.max(0, samples), risks = math.max(0, risks),
    attempts = math.max(0, attempts), bestTime = math.max(0, bestTime),
    throttleSensitivity = clamp(throttleSensitivity, 0.80, 1.50),
    yawGain = clamp(yawGain, 0.75, 1.30),
    bestOffset = clamp(bestOffset, -12.0, 12.0),
    offsetSamples = math.max(0, offsetSamples)
  }
end

local function loadFrom(path, expectedMagic, isLegacy)
  if not path or not io or type(io.load) ~= "function" then return 0, 0 end
  local ok, raw = pcall(io.load, path)
  if not ok or type(raw) ~= "string" or raw == "" then return 0, 0 end
  local header = raw:match("^([^\r\n]+)")
  if header ~= expectedMagic then
    log("LEARNING_STORE_VERSION_REJECTED path=%s header=%s",
      tostring(path), tostring(header))
    return 0, 0
  end
  local loaded, rejected = 0, 0
  for line in raw:gmatch("[^\r\n]+") do
    if line ~= expectedMagic then
      local key, record = parseRecord(line, isLegacy)
      if key and record and not records[key] and recordCount < MAX_RECORDS then
        recordCount = recordCount + 1
        recordOrder[recordCount] = key
        records[key] = record
        loaded = loaded + 1
      else
        rejected = rejected + 1
      end
    end
  end
  return loaded, rejected
end

local function load()
  if not filePath or not io or type(io.load) ~= "function" then
    log("LEARNING_STORAGE_UNAVAILABLE")
    return
  end
  local loaded, rejected = loadFrom(filePath, MAGIC, false)
  local migrated = 0
  if loaded == 0 and legacyPath then
    migrated = select(1, loadFrom(legacyPath, LEGACY_MAGIC, true))
    if migrated > 0 then
      markDirty()
      log("LEARNING_V3_MIGRATED records=%d", migrated)
    end
  end
  recordCursor = recordCount >= MAX_RECORDS and 1 or recordCount + 1
  dirty = migrated > 0
  revision, savedRevision = dirty and 1 or 0, 0
  log("LEARNING_STORE_LOADED records=%d migrated=%d rejected=%d",
    loaded, migrated, rejected)
end

local function save()
  if not dirty or saveBusy or not filePath or not io or
      type(io.saveAsync) ~= "function" then return end
  local payload, snapshotRevision = serialize(), revision
  saveBusy = true
  local ok, err = pcall(io.saveAsync, filePath, payload, function(problem)
    saveBusy = false
    if problem then
      log("LEARNING_SAVE_FAILED err=%s", tostring(problem))
    else
      savedRevision = snapshotRevision
      dirty = revision > savedRevision
      log("LEARNING_SAVE bytes=%d records=%d revision=%d",
        #payload, recordCount, savedRevision)
    end
  end, true)
  if not ok then
    saveBusy = false
    log("LEARNING_SAVE_START_FAILED err=%s", tostring(err))
  end
end

function Learning.setup(path, track, logger)
  filePath = path
  legacyPath = path and path:gsub("learning_global_v4%.dat$", "learning_global_v3.dat") or nil
  trackTag = cleanKey(track or "track")
  log = type(logger) == "function" and logger or function() end
  load()
end

local function bucketAt(progress)
  return math.floor(math.max(0, progress or 0) / 25.0)
end

local function selectRecord(track, carId, bucket)
  local shared = records[makeKey(track, bucket, "*")]
  local specific = records[makeKey(track, bucket, carId or "unknown")]
  return shared, specific, specific and specific.samples >= 3 and specific or shared
end

function Learning.limit(track, carId, progress, fallback)
  if not finite(progress) then return clamp(fallback or 12.0, MIN_GRIP, MAX_GRIP) end
  local _, _, selected = selectRecord(cleanKey(track or trackTag), carId, bucketAt(progress))
  return selected and clamp(selected.grip, MIN_GRIP, MAX_GRIP) or
    clamp(fallback or 12.0, MIN_GRIP, MAX_GRIP)
end

-- Returns bounded, normalized policy multipliers. Shared records are the
-- cross-car prior; a car-specific policy is trusted only after 3 corner samples.
function Learning.offset(track, carId, progress, fallback)
  if not finite(progress) then return fallback or 0.0 end
  local shared, specific = selectRecord(cleanKey(track or trackTag), carId, bucketAt(progress))
  local selected = specific and specific.attempts >= 1 and specific.offsetSamples > 0 and
    specific or shared
  if not selected or (selected.offsetSamples or 0) <= 0 then return fallback or 0.0 end
  return clamp(selected.bestOffset or fallback or 0.0, -12.0, 12.0)
end

function Learning.policy(track, carId, progress)
  if not finite(progress) then
    return { throttleSensitivity = 1.0, yawGain = 1.0 }
  end
  local trackKey = cleanKey(track or trackTag)
  local _, _, selected = selectRecord(trackKey, carId, bucketAt(progress))
  local global = records[makeKey("GLOBAL", 0, "*")]
  -- Global response knowledge transfers across tracks; local knowledge can
  -- only make the intervention more conservative until clean time gains
  -- demonstrate that the local car/track combination can safely relax it.
  local throttle = selected and selected.throttleSensitivity or 1.0
  local yaw = selected and selected.yawGain or 1.0
  if global then
    throttle = math.max(throttle, global.throttleSensitivity or 1.0)
    yaw = math.max(yaw, global.yawGain or 1.0)
  end
  return {
    throttleSensitivity = clamp(throttle, 0.80, 1.50),
    yawGain = clamp(yaw, 0.75, 1.30)
  }
end

local function finishSection(track, carId, bucket, p)
  local distance, elapsed = p.learningSectionDistance or 0, p.learningSectionTime or 0
  local offsetCount = p.learningSectionOffsetCount or 0
  local averageOffset = offsetCount > 0 and
    (p.learningSectionOffsetSum or 0) / offsetCount or nil
  if p.learningSectionClean ~= true or p.learningSectionHadCorner ~= true or
      distance < 20.0 or elapsed < 0.35 or elapsed > 20.0 then return end
  local trackKey = cleanKey(track or trackTag)
  local shared = getRecord(makeKey(trackKey, bucket, "*"), 12.0)
  local specific = getRecord(makeKey(trackKey, bucket, carId or "unknown"), shared.grip)
  specific.attempts = specific.attempts + 1
  local improved = specific.bestTime > 0 and elapsed < specific.bestTime * 0.995
  if specific.bestTime <= 0 then
    specific.bestTime = elapsed
    if averageOffset then
      specific.bestOffset, specific.offsetSamples = averageOffset, 1
      shared.bestOffset = shared.offsetSamples > 0 and
        (shared.bestOffset * 0.9 + averageOffset * 0.1) or averageOffset
      shared.offsetSamples = shared.offsetSamples + 1
    end
    log("LEARNING_BASELINE track=%s bucket=%d car=%s time=%.3f",
      trackKey, bucket, cleanKey(carId), elapsed)
  elseif improved then
    local previous = specific.bestTime
    specific.bestTime = elapsed
    if averageOffset then
      specific.bestOffset = averageOffset
      specific.offsetSamples = specific.offsetSamples + 1
      shared.bestOffset = shared.offsetSamples > 0 and
        (shared.bestOffset * 0.9 + averageOffset * 0.1) or averageOffset
      shared.offsetSamples = shared.offsetSamples + 1
    end
    specific.grip = clamp(specific.grip + 0.12, MIN_GRIP, MAX_GRIP)
    shared.grip = clamp(shared.grip + 0.025, MIN_GRIP, MAX_GRIP)
    -- Only a verified faster clean run relaxes the extra intervention. The
    -- update is deliberately small and bounded to avoid oscillating policies.
    specific.throttleSensitivity = clamp(specific.throttleSensitivity - 0.01, 0.80, 1.50)
    shared.throttleSensitivity = clamp(shared.throttleSensitivity - 0.002, 0.80, 1.50)
    specific.yawGain = clamp(specific.yawGain - 0.005, 0.75, 1.30)
    shared.yawGain = clamp(shared.yawGain - 0.001, 0.75, 1.30)
    local global = records[makeKey("GLOBAL", 0, "*")]
    if global then
      global.throttleSensitivity = clamp(global.throttleSensitivity - 0.001, 0.80, 1.50)
      global.yawGain = clamp(global.yawGain - 0.0005, 0.75, 1.30)
    end
    log("LEARNING_PROMOTION track=%s bucket=%d car=%s time=%.3f previous=%.3f grip=%.2f",
      trackKey, bucket, cleanKey(carId), elapsed, previous, specific.grip)
  end
  markDirty()
end

function Learning.observe(track, carId, progress, routeLength, curvature, p, dt)
  if not finite(progress) or not finite(curvature) or not p then return end
  local previous = p.learningPreviousProgress
  local delta = previous and (progress - previous) or 0
  if previous and delta < -((routeLength or 0) * 0.5) and (routeLength or 0) > 0 then
    delta = delta + routeLength
  end
  if delta < 0 or delta > 40 then delta = 0 end
  p.learningPreviousProgress = progress

  local bucket = bucketAt(progress)
  if p.learningSectionBucket == nil then
    p.learningSectionBucket = bucket
    p.learningSectionTime, p.learningSectionDistance = 0, 0
    p.learningSectionClean, p.learningSectionHadCorner = true, false
    p.learningSectionOffsetSum, p.learningSectionOffsetCount = 0.0, 0
  elseif bucket ~= p.learningSectionBucket then
    finishSection(track, carId, p.learningSectionBucket, p)
    p.learningSectionBucket = bucket
    p.learningSectionTime, p.learningSectionDistance = 0, 0
    p.learningSectionClean, p.learningSectionHadCorner = true, false
    p.learningSectionOffsetSum, p.learningSectionOffsetCount = 0.0, 0
  end

  local speed = math.max(0, finite(p.learningSpeed) and p.learningSpeed or 0)
  local stepTime = finite(dt) and clamp(dt, 0, 0.1) or 0
  if speed > 3.0 then
    p.learningSectionTime = (p.learningSectionTime or 0) + stepTime
    p.learningSectionDistance = (p.learningSectionDistance or 0) + delta
    if finite(p.laneOffsetCurrent) then
      p.learningSectionOffsetSum = (p.learningSectionOffsetSum or 0) + p.laneOffsetCurrent
      p.learningSectionOffsetCount = (p.learningSectionOffsetCount or 0) + 1
    end
  else
    p.learningSectionClean = false
  end
  if p.offTrackRecovering or p.projectionLost or p.emergencyEscape or
      (p.overtakeSide and p.overtakeSide ~= 0) or p.racingPlanBlocked or
      (finite(p.trafficGap) and p.trafficGap >= 0 and p.trafficGap < 50.0) then
    p.learningSectionClean = false
  end

  p.learningSampleCountdown = (p.learningSampleCountdown or 0) - delta
  if p.learningSampleCountdown > 0 then return end
  p.learningSampleCountdown = SAMPLE_DISTANCE
  if speed <= 8.0 then return end
  local inCorner = math.abs(curvature) > 0.0008
  if inCorner then p.learningSectionHadCorner = true end

  local lateral = math.abs(finite(p.lateralAccel) and p.lateralAccel or 0)
  local slipAngle = math.abs(finite(p.slipAngle) and p.slipAngle or 0)
  local wheelSlip = math.max(0, finite(p.wheelSlip) and p.wheelSlip or 0)
  local yawRate = math.abs(finite(p.measuredYawRate) and p.measuredYawRate or
    (finite(p.yawRate) and p.yawRate or 0))
  local trackKey = cleanKey(track or trackTag)
  local shared = getRecord(makeKey(trackKey, bucket, "*"), 12.0)
  local specific = getRecord(makeKey(trackKey, bucket, carId or "unknown"), shared.grip)
  local risk = slipAngle > 0.16 or wheelSlip > 0.34 or
    (yawRate > 1.8 and lateral > 5.0) or p.offTrackRecovering == true
  if risk then
    if inCorner and (slipAngle > 0.16 or
        (yawRate > 1.8 and lateral > 5.0)) then
      local observed = lateral > 2.0 and lateral or math.min(shared.grip, specific.grip)
      local reduced = clamp(math.min(shared.grip, specific.grip, observed * 0.92),
        MIN_GRIP, MAX_GRIP)
      shared.grip = math.min(shared.grip, reduced)
      specific.grip = math.min(specific.grip, reduced)
    end
    -- Wheelspin can occur on corner exit or a straight, so throttle learning
    -- is deliberately independent of the corner-grip learner.
    if wheelSlip > 0.34 then
      specific.throttleSensitivity = clamp(specific.throttleSensitivity + 0.025, 0.80, 1.50)
      shared.throttleSensitivity = clamp(math.max(shared.throttleSensitivity,
        specific.throttleSensitivity), 0.80, 1.50)
    end
    if inCorner and yawRate > 1.8 and lateral > 5.0 then
      specific.yawGain = clamp(specific.yawGain + 0.015, 0.75, 1.30)
      shared.yawGain = clamp(math.max(shared.yawGain, specific.yawGain), 0.75, 1.30)
    end
    -- Cross-track global prior: only normalized tyre-slip/yaw response is
    -- shared here. Track-specific grip and section times remain separate.
    local global = getRecord(makeKey("GLOBAL", 0, "*"), 12.0)
    global.throttleSensitivity = math.max(global.throttleSensitivity,
      shared.throttleSensitivity, specific.throttleSensitivity)
    global.yawGain = math.max(global.yawGain, shared.yawGain, specific.yawGain)
    shared.risks, specific.risks = shared.risks + 1, specific.risks + 1
    p.learningSectionClean = false
    log("LEARNING_RISK track=%s bucket=%d car=%s slip=%.3f wheel=%.3f lat=%.2f throttle=%.2f yawGain=%.2f",
      trackKey, bucket, cleanKey(carId), slipAngle, wheelSlip, lateral,
      specific.throttleSensitivity, specific.yawGain)
  end
  shared.samples, specific.samples = shared.samples + 1, specific.samples + 1
  markDirty()
end

function Learning.update(dt)
  saveTimer = saveTimer + math.max(0, dt or 0)
  if saveTimer >= SAVE_INTERVAL then
    saveTimer = saveTimer - SAVE_INTERVAL
    save()
  end
end
function Learning.flush() save() end
return Learning
