-- RoutePilot global adaptive driving model.
-- Learns section-specific cornering limits from real vehicle dynamics and
-- promotes faster settings only after a clean, measured section-time improvement.
local Learning = {}

local MAGIC = "RP_ADAPTIVE_V3"
local MAX_RECORDS, SAMPLE_DISTANCE, SAVE_INTERVAL = 3000, 8.0, 25.0
local MIN_GRIP, MAX_GRIP = 6.0, 17.0
local records, recordOrder = {}, {}
local recordCount, recordCursor = 0, 1
local dirty, revision, savedRevision = false, 0, 0
local saveTimer, saveBusy = 0.0, false
local filePath, trackTag = nil, "track"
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
  r = { grip = clamp(seed or 12.0, MIN_GRIP, MAX_GRIP),
    samples = 0, risks = 0, attempts = 0, bestTime = 0 }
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
    out[#out + 1] = string.format("%s|%.4f|%d|%d|%d|%.4f",
      keys[i], clamp(r.grip, MIN_GRIP, MAX_GRIP),
      math.max(0, math.floor(r.samples or 0)),
      math.max(0, math.floor(r.risks or 0)),
      math.max(0, math.floor(r.attempts or 0)),
      math.max(0, r.bestTime or 0))
  end
  return table.concat(out, "\n")
end

-- V3 keys themselves contain two separators:
-- track|25m_bucket|car_id|grip|samples|risks|attempts|best_time.
-- The old loader treated only the track name as the key and consequently
-- rejected every real V3 record. Parse all eight columns explicitly.
local function parseRecord(line)
  local track, bucket, car, grip, samples, risks, attempts, bestTime =
    line:match("^([^|]+)|(%d+)|([^|]+)|([%d%.%-]+)|(%d+)|(%d+)|(%d+)|([%d%.%-]+)$")
  if not track then return nil end
  grip, samples, risks = tonumber(grip), tonumber(samples), tonumber(risks)
  attempts, bestTime = tonumber(attempts), tonumber(bestTime)
  if not finite(grip) or not samples or not risks or not attempts or
      not finite(bestTime) then return nil end
  local key = track .. "|" .. bucket .. "|" .. car
  if #key > 180 then return nil end
  return key, {
    grip = clamp(grip, MIN_GRIP, MAX_GRIP),
    samples = math.max(0, samples),
    risks = math.max(0, risks),
    attempts = math.max(0, attempts),
    bestTime = math.max(0, bestTime)
  }
end

local function load()
  if not filePath or not io or type(io.load) ~= "function" then
    log("LEARNING_STORAGE_UNAVAILABLE")
    return
  end
  local ok, raw = pcall(io.load, filePath)
  if not ok or type(raw) ~= "string" or raw == "" then
    log("LEARNING_STORE_EMPTY path=%s", tostring(filePath))
    return
  end
  local header = raw:match("^([^\r\n]+)")
  if header ~= MAGIC then
    log("LEARNING_STORE_VERSION_REJECTED header=%s", tostring(header))
    return
  end
  local loaded, rejected = 0, 0
  for line in raw:gmatch("[^\r\n]+") do
    if line ~= MAGIC then
      local key, record = parseRecord(line)
      if key and record and not records[key] and loaded < MAX_RECORDS then
        loaded = loaded + 1
        records[key] = record
        recordOrder[loaded] = key
      else
        rejected = rejected + 1
      end
    end
  end
  recordCount = loaded
  recordCursor = loaded >= MAX_RECORDS and 1 or loaded + 1
  -- A successful load is a clean baseline; do not immediately rewrite the
  -- user's existing file merely because it was read.
  dirty, revision, savedRevision = false, 0, 0
  log("LEARNING_STORE_LOADED records=%d rejected=%d", loaded, rejected)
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
  trackTag = cleanKey(track or "track")
  log = type(logger) == "function" and logger or function() end
  load()
end

local function bucketAt(progress)
  return math.floor(math.max(0, progress or 0) / 25.0)
end

function Learning.limit(track, carId, progress, fallback)
  if not finite(progress) then return clamp(fallback or 12.0, MIN_GRIP, MAX_GRIP) end
  local bucket = bucketAt(progress)
  local shared = records[makeKey(track or trackTag, bucket, "*")]
  local specific = records[makeKey(track or trackTag, bucket, carId or "unknown")]
  local selected = specific and specific.samples >= 3 and specific or shared
  if not selected then return clamp(fallback or 12.0, MIN_GRIP, MAX_GRIP) end
  return clamp(selected.grip, MIN_GRIP, MAX_GRIP)
end

local function finishSection(track, carId, bucket, p)
  local distance = p.learningSectionDistance or 0
  local elapsed = p.learningSectionTime or 0
  if p.learningSectionClean ~= true or p.learningSectionHadCorner ~= true or
      distance < 20.0 or elapsed < 0.35 or elapsed > 20.0 then
    return
  end
  local trackKey = cleanKey(track or trackTag)
  local shared = getRecord(makeKey(trackKey, bucket, "*"), 12.0)
  local specific = getRecord(makeKey(trackKey, bucket, carId or "unknown"), shared.grip)
  specific.attempts = specific.attempts + 1
  local improved = specific.bestTime > 0 and elapsed < specific.bestTime * 0.995
  if specific.bestTime <= 0 then
    specific.bestTime = elapsed
    log("LEARNING_BASELINE track=%s bucket=%d car=%s time=%.3f",
      trackKey, bucket, cleanKey(carId), elapsed)
  elseif improved then
    local previous = specific.bestTime
    specific.bestTime = elapsed
    specific.grip = clamp(specific.grip + 0.12, MIN_GRIP, MAX_GRIP)
    shared.grip = clamp(shared.grip + 0.025, MIN_GRIP, MAX_GRIP)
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
    p.learningSectionClean = true
    p.learningSectionHadCorner = false
  elseif bucket ~= p.learningSectionBucket then
    finishSection(track, carId, p.learningSectionBucket, p)
    p.learningSectionBucket = bucket
    p.learningSectionTime, p.learningSectionDistance = 0, 0
    p.learningSectionClean = true
    p.learningSectionHadCorner = false
  end

  local speed = math.max(0, finite(p.learningSpeed) and p.learningSpeed or 0)
  local stepTime = finite(dt) and clamp(dt, 0, 0.1) or 0
  if speed > 3.0 then
    p.learningSectionTime = (p.learningSectionTime or 0) + stepTime
    p.learningSectionDistance = (p.learningSectionDistance or 0) + delta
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
  if math.abs(curvature) > 0.0008 and speed > 8.0 then
    p.learningSectionHadCorner = true
  else
    return
  end

  local lateral = math.abs(finite(p.lateralAccel) and p.lateralAccel or 0)
  local slipAngle = math.abs(finite(p.slipAngle) and p.slipAngle or 0)
  local wheelSlip = math.max(0, finite(p.wheelSlip) and p.wheelSlip or 0)
  local yawRate = math.abs(finite(p.yawRate) and p.yawRate or 0)
  local trackKey = cleanKey(track or trackTag)
  local shared = getRecord(makeKey(trackKey, bucket, "*"), 12.0)
  local specific = getRecord(makeKey(trackKey, bucket, carId or "unknown"), shared.grip)
  local risk = slipAngle > 0.16 or wheelSlip > 0.34 or
    (yawRate > 1.8 and lateral > 5.0) or p.offTrackRecovering == true
  if risk then
    local observed = lateral > 2.0 and lateral or math.min(shared.grip, specific.grip)
    local reduced = clamp(math.min(shared.grip, specific.grip, observed * 0.92),
      MIN_GRIP, MAX_GRIP)
    shared.grip = math.min(shared.grip, reduced)
    specific.grip = math.min(specific.grip, reduced)
    shared.risks = shared.risks + 1
    specific.risks = specific.risks + 1
    p.learningSectionClean = false
    log("LEARNING_RISK track=%s bucket=%d car=%s slip=%.3f wheel=%.3f lat=%.2f grip=%.2f",
      trackKey, bucket, cleanKey(carId), slipAngle, wheelSlip, lateral, specific.grip)
  end
  shared.samples = shared.samples + 1
  specific.samples = specific.samples + 1
  markDirty()
end

function Learning.update(dt)
  saveTimer = saveTimer + math.max(0, dt or 0)
  if saveTimer >= SAVE_INTERVAL then
    saveTimer = saveTimer - SAVE_INTERVAL
    save()
  end
end
function Learning.flush()
  save()
end
return Learning
