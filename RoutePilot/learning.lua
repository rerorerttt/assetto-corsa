-- Persistent shared performance learner for RoutePilot.
-- Learns usable lateral acceleration from every car without turning a mistake
-- into a permanent speed restriction. Risk is recorded for diagnosis; only
-- repeated, clean improvements promote the shared performance envelope.
local Learning = {}
local MAGIC = "RP_AGGRESSIVE_V1"
local records, order = {}, {}
local global = { factor = 1.0, passFactor = 1.0, samples = 0, risks = 0 }
local filePath, trackTag, log = nil, "track", function() end
local dirty, saveTimer, saveBusy = false, 0, false
local MAX_RECORDS, SAVE_INTERVAL = 2500, 20.0

local function clamp(v, lo, hi) return math.max(lo, math.min(hi, v)) end
local function finite(v)
  return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end
local function keyPart(v)
  return tostring(v or "unknown"):gsub("[^%w_%-]", "_")
end
local function keyFor(track, bucket, car)
  return keyPart(track) .. "|" .. tostring(bucket) .. "|" .. keyPart(car or "*")
end
local function get(key)
  local r = records[key]
  if r then return r end
  if #order >= MAX_RECORDS then
    local old = table.remove(order, 1)
    records[old] = nil
  end
  r = { grip = 12.0, samples = 0, risks = 0, attempts = 0, bestTime = 0 }
  records[key] = r
  order[#order + 1] = key
  dirty = true
  return r
end
local function bucketAt(progress) return math.floor(math.max(0, progress) / 50.0) end

local function serialize()
  local out = { MAGIC, string.format("G|%.5f|%.5f|%d|%d",
    clamp(global.factor, 1.0, 1.55),
    clamp(global.passFactor, 1.0, 1.75), global.samples, global.risks) }
  local keys = {}
  for k in pairs(records) do keys[#keys + 1] = k end
  table.sort(keys)
  for _, k in ipairs(keys) do
    local r = records[k]
    local track, bucket, car = k:match("^([^|]+)|(%d+)|([^|]+)$")
    if track and bucket and car then
      out[#out + 1] = string.format("R|%s|%s|%s|%.4f|%d|%d|%d|%.4f",
        track, bucket, car, clamp(r.grip, 7.5, 20.0), r.samples, r.risks,
        r.attempts, math.max(0, r.bestTime or 0))
    end
  end
  return table.concat(out, "\n")
end

local function load()
  if not filePath or not io or type(io.load) ~= "function" then return end
  local ok, raw = pcall(io.load, filePath)
  if not ok or type(raw) ~= "string" or raw == "" then return end
  local header = raw:match("^([^\r\n]+)")
  if header ~= MAGIC then
    log("LEARNING_STORE_VERSION_REJECTED header=%s", tostring(header))
    return
  end
  local loaded = 0
  for line in raw:gmatch("[^\r\n]+") do
    if line:sub(1, 2) == "G|" then
      local factor, passFactor, samples, risks =
        line:match("^G|([%d%.%-]+)|([%d%.%-]+)|(%d+)|(%d+)$")
      if factor then
        global.factor, global.passFactor, global.samples, global.risks =
          clamp(tonumber(factor) or 1.0, 1.0, 1.55),
          clamp(tonumber(passFactor) or 1.0, 1.0, 1.75),
          tonumber(samples) or 0, tonumber(risks) or 0
      end
    elseif line:sub(1, 2) == "R|" then
      local track, bucket, car, grip, samples, risks, attempts, bestTime =
        line:match("^R|([^|]+)|(%d+)|([^|]+)|([%d%.%-]+)|(%d+)|(%d+)|(%d+)|([%d%.%-]+)$")
      if track and bucket and car then
        local k = keyFor(track, tonumber(bucket), car)
        records[k] = { grip = clamp(tonumber(grip) or 12.0, 7.5, 20.0),
          samples = tonumber(samples) or 0, risks = tonumber(risks) or 0,
          attempts = tonumber(attempts) or 0, bestTime = tonumber(bestTime) or 0 }
        order[#order + 1] = k
        loaded = loaded + 1
      end
    end
  end
  log("LEARNING_STORE_LOADED version=V1 records=%d global_factor=%.3f",
    loaded, global.factor)
end

local function save()
  if not dirty or saveBusy or not filePath or not io or
      type(io.saveAsync) ~= "function" then return end
  local payload = serialize()
  saveBusy = true
  local ok, err = pcall(io.saveAsync, filePath, payload, function(problem)
    saveBusy = false
    if problem then
      log("LEARNING_SAVE_FAILED err=%s", tostring(problem))
    else
      dirty = false
      log("LEARNING_SAVE bytes=%d records=%d", #payload, #order)
    end
  end, true)
  if not ok then
    saveBusy = false
    log("LEARNING_SAVE_START_FAILED err=%s", tostring(err))
  end
end

function Learning.setup(path, track, logger)
  filePath, trackTag = path, keyPart(track or "track")
  log = logger or function() end
  load()
end

function Learning.passWindow(track, carId, base)
  return math.max(0, finite(base) and base or 18.0) *
    clamp(global.passFactor, 1.0, 1.75)
end

function Learning.passResult(track, carId, success, elapsed)
  if not success then return end
  global.passFactor = clamp(global.passFactor + 0.035, 1.0, 1.75)
  global.samples = global.samples + 1
  dirty = true
  log("LEARNING_PASS_SUCCESS track=%s car=%s elapsed=%.2f anticipation=%.2f",
    keyPart(track), keyPart(carId), math.max(0, elapsed or 0),
    global.passFactor)
end

function Learning.limit(track, carId, progress, base, p)
  base = clamp(finite(base) and base or 12.0, 7.5, 20.0)
  if not finite(progress) then return base end
  local bucket = bucketAt(progress)
  local shared = records[keyFor(track or trackTag, bucket, "*")]
  local specific = records[keyFor(track or trackTag, bucket, carId or "unknown")]
  local learned = math.max(base * clamp(global.factor, 1.0, 1.55),
    shared and shared.grip or base, specific and specific.grip or base)
  if p then p.learningLateralLimit = clamp(learned, base, 20.0) end
  return clamp(learned, base, 20.0)
end

local function finishSection(track, carId, bucket, p)
  local distance = p.learningSectionDistance or 0
  local elapsed = p.learningSectionTime or 0
  if distance < 25.0 or elapsed < 0.5 or elapsed > 90.0 or
      p.learningSectionClean ~= true then return end
  local shared = get(keyFor(track, bucket, "*"))
  local specific = get(keyFor(track, bucket, carId or "unknown"))
  specific.attempts = specific.attempts + 1
  local improved = specific.bestTime <= 0 or elapsed < specific.bestTime * 0.997
  if improved then
    local previous = specific.bestTime
    specific.bestTime = elapsed
    if p.learningSectionHadCorner then
      specific.grip = clamp(specific.grip + 0.18, 7.5, 20.0)
      shared.grip = clamp(math.max(shared.grip, specific.grip), 7.5, 20.0)
      global.factor = clamp(global.factor + 0.0025, 1.0, 1.55)
    end
    log("LEARNING_PROMOTION track=%s bucket=%d car=%s time=%.3f previous=%.3f corner=%d grip=%.2f global=%.3f",
      keyPart(track), bucket, keyPart(carId), elapsed, previous,
      p.learningSectionHadCorner and 1 or 0, specific.grip, global.factor)
  end
  dirty = true
end

function Learning.observe(track, carId, progress, routeLength, curvature, p, dt)
  if not finite(progress) or not p then return end
  local previous = p.learningPreviousProgress
  local delta = previous and progress - previous or 0
  if previous and routeLength and routeLength > 0 then
    if delta < -(routeLength * 0.5) then delta = delta + routeLength end
  end
  if delta < 0 or delta > 40 then delta = 0 end
  p.learningPreviousProgress = progress
  local bucket = bucketAt(progress)
  if p.learningSectionBucket == nil then
    p.learningSectionBucket = bucket
    p.learningSectionTime, p.learningSectionDistance = 0, 0
    p.learningSectionClean, p.learningSectionHadCorner = true, false
  elseif bucket ~= p.learningSectionBucket then
    finishSection(track or trackTag, carId, p.learningSectionBucket, p)
    p.learningSectionBucket = bucket
    p.learningSectionTime, p.learningSectionDistance = 0, 0
    p.learningSectionClean, p.learningSectionHadCorner = true, false
  end

  if math.abs(finite(curvature) and curvature or 0) > 0.0008 then
    p.learningSectionHadCorner = true
  end
  local speed = math.max(0, finite(p.learningSpeed) and p.learningSpeed or 0)
  local step = clamp(finite(dt) and dt or 0, 0, 0.1)
  if speed > 8.0 then
    p.learningSectionTime = (p.learningSectionTime or 0) + step
    p.learningSectionDistance = (p.learningSectionDistance or 0) + delta
  end
  if p.offTrackRecovering or p.projectionLost or p.emergencyEscape or
      (p.trafficGap and p.trafficGap >= 0 and p.trafficGap < 35.0) then
    p.learningSectionClean = false
  end

  p.learningSampleCountdown = (p.learningSampleCountdown or 0) - delta
  if p.learningSampleCountdown > 0 then return end
  p.learningSampleCountdown = 8.0
  local lateral = math.abs(finite(p.lateralAccel) and p.lateralAccel or 0)
  local slip = math.abs(finite(p.slipAngle) and p.slipAngle or 0)
  local wheel = math.max(0, finite(p.wheelSlip) and p.wheelSlip or 0)
  local yaw = math.abs(finite(p.measuredYawRate) and p.measuredYawRate or
    (finite(p.yawRate) and p.yawRate or 0))
  local shared = get(keyFor(track or trackTag, bucket, "*"))
  local specific = get(keyFor(track or trackTag, bucket, carId or "unknown"))
  local risk = slip > 0.30 or wheel > 0.65 or yaw > 3.2 or
    p.offTrackRecovering == true
  if risk then
    shared.risks, specific.risks = shared.risks + 1, specific.risks + 1
    global.risks = global.risks + 1
    log("LEARNING_RISK track=%s bucket=%d car=%s slip=%.3f wheel=%.3f yaw=%.2f action=RECORD_ONLY",
      keyPart(track), bucket, keyPart(carId), slip, wheel, yaw)
  end
  shared.samples, specific.samples = shared.samples + 1, specific.samples + 1
  global.samples = global.samples + 1

  -- Promote measured grip when the car is actually sustaining lateral load.
  -- A spin or a single slip event never reduces the learned speed envelope.
  if speed > 12.0 and lateral > math.max(5.0, specific.grip * 0.62) and
      slip < 0.30 and wheel < 0.65 and yaw < 3.2 and
      not p.offTrackRecovering then
    local measured = clamp(lateral * 1.10, specific.grip, 20.0)
    if measured > specific.grip + 0.05 then
      specific.grip = measured
      shared.grip = clamp(math.max(shared.grip, measured), 7.5, 20.0)
      global.factor = clamp(math.max(global.factor,
        measured / math.max(7.5, p.lateralAccelLimit or 12.0)), 1.0, 1.55)
      log("LEARNING_GRIP_PROMOTED track=%s bucket=%d car=%s lateral=%.2f grip=%.2f global=%.3f",
        keyPart(track), bucket, keyPart(carId), lateral, specific.grip, global.factor)
    end
  end
  dirty = true
end

function Learning.update(dt)
  saveTimer = saveTimer + math.max(0, finite(dt) and dt or 0)
  if saveTimer >= SAVE_INTERVAL then
    saveTimer = saveTimer - SAVE_INTERVAL
    save()
  end
end
function Learning.flush() save() end
return Learning
