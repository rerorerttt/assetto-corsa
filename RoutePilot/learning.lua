-- RoutePilot global adaptive driving model.
-- Learns a track-section lateral-acceleration envelope from distance-spaced
-- cornering observations and feeds it into the actual speed planner.
local Learning = {}

local MAGIC = "RP_ADAPTIVE_V2"
local MAX_RECORDS = 3000
local SAMPLE_DISTANCE = 8.0
local SAVE_INTERVAL = 25.0
local MIN_GRIP, MAX_GRIP = 6.0, 17.0
local records, recordOrder = {}, {}
local recordCount, recordCursor = 0, 1
local dirty, revision, savedRevision = false, 0, 0
local saveTimer, saveBusy = 0.0, false
local filePath, trackTag = nil, "track"
local log = function() end

local function clamp(v, lo, hi)
  return math.max(lo, math.min(hi, v))
end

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
  r = { grip = clamp(seed or 12.0, MIN_GRIP, MAX_GRIP), samples = 0, risks = 0 }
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
    out[#out + 1] = string.format("%s|%.4f|%d|%d",
      keys[i], clamp(r.grip, MIN_GRIP, MAX_GRIP),
      math.max(0, math.floor(r.samples or 0)),
      math.max(0, math.floor(r.risks or 0)))
  end
  return table.concat(out, "\n")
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
  local loaded = 0
  for line in raw:gmatch("[^\r\n]+") do
    local key, grip, samples, risks = line:match("^([^|]+)|([%d%.%-]+)|(%d+)|(%d+)$")
    grip, samples, risks = tonumber(grip), tonumber(samples), tonumber(risks)
    if key and finite(grip) and samples and risks and #key <= 180 then
      if not records[key] and loaded < MAX_RECORDS then
        loaded = loaded + 1
        records[key] = { grip = clamp(grip, MIN_GRIP, MAX_GRIP),
          samples = samples, risks = risks }
        recordOrder[loaded] = key
      end
    end
  end
  recordCount = loaded
  recordCursor = loaded >= MAX_RECORDS and 1 or loaded + 1
  log("LEARNING_STORE_LOADED records=%d", loaded)
end

local function save()
  if not dirty or saveBusy or not filePath or not io or
      type(io.saveAsync) ~= "function" then return end
  local payload = serialize()
  local snapshotRevision = revision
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

function Learning.observe(track, carId, progress, routeLength, curvature, p)
  if not finite(progress) or not finite(curvature) or not p then return end
  local previous = p.learningPreviousProgress
  local delta = previous and (progress - previous) or 0
  if previous and delta < -((routeLength or 0) * 0.5) and (routeLength or 0) > 0 then
    delta = delta + routeLength
  end
  if delta < 0 or delta > 40 then delta = 0 end
  p.learningPreviousProgress = progress
  p.learningSampleCountdown = (p.learningSampleCountdown or 0) - delta
  if p.learningSampleCountdown > 0 then return end
  p.learningSampleCountdown = SAMPLE_DISTANCE

  local speed = math.max(0, finite(p.learningSpeed) and p.learningSpeed or 0)
  local lateral = math.abs(finite(p.lateralAccel) and p.lateralAccel or 0)
  local slipAngle = math.abs(finite(p.slipAngle) and p.slipAngle or 0)
  local wheelSlip = math.max(0, finite(p.wheelSlip) and p.wheelSlip or 0)
  local yawRate = math.abs(finite(p.yawRate) and p.yawRate or 0)
  if math.abs(curvature) <= 0.0008 or speed <= 8.0 then return end

  local bucket = bucketAt(progress)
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
    log("LEARNING_RISK track=%s bucket=%d car=%s slip=%.3f wheel=%.3f lat=%.2f grip=%.2f",
      trackKey, bucket, cleanKey(carId), slipAngle, wheelSlip, lateral, specific.grip)
  else
    -- Raise the usable cornering envelope only when the car actually sustains
    -- lateral load in this section without excessive slip or wheelspin.
    if lateral > shared.grip * 0.58 then
      local gain = clamp((lateral - shared.grip * 0.58) * 0.006, 0.001, 0.05)
      shared.grip = clamp(shared.grip + gain, MIN_GRIP, MAX_GRIP)
      specific.grip = clamp(specific.grip + gain * 0.75, MIN_GRIP, MAX_GRIP)
    end
  end
  shared.samples = shared.samples + 1
  specific.samples = specific.samples + 1
  markDirty()
  if specific.samples % 10 == 0 then
    log("LEARNING_SECTION track=%s bucket=%d car=%s grip=%.2f risks=%d samples=%d",
      trackKey, bucket, cleanKey(carId), specific.grip,
      specific.risks, specific.samples)
  end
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
