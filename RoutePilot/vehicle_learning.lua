-- Per-model vehicle capability profiles for RoutePilot.
-- CSP file storage: RoutePilot/CarSpecs/<model>.ini
-- Public API intentionally matches the 1.31 driver (attach/save/speedBand/accelerationFor).

local VehicleLearning = {}
local VERSION = 3
local BAND_LIMITS = {8.0, 16.0, 26.0, 38.0, 52.0}
local BAND_CENTERS = {4.0, 12.0, 21.0, 32.0, 45.0, 66.0}
local ACCEL_PRIOR = {5.0, 4.2, 3.5, 2.8, 2.1, 1.45}
local fileCache = {}
local resolvedCarSpecsDirectory

local function finite(v)
  return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

local function number(v, fallback)
  return finite(v) and v or fallback
end

local function invokeString(car, key)
  if not car then return nil end
  local value = car[key]
  if type(value) == "function" then
    local ok, result = pcall(value, car)
    if ok and type(result) == "string" and result ~= "" then return result end
  elseif type(value) == "string" and value ~= "" then
    return value
  end
  return nil
end

local function modelToken(identity)
  local clean = string.gsub(string.lower(tostring(identity or "")), "[^%w_%-]", "_")
  if clean == "" then return nil end
  if #clean <= 56 then return clean end
  local hash = 5381
  for i = 1, #clean do hash = (hash * 33 + string.byte(clean, i)) % 2147483647 end
  return string.sub(clean, 1, 38) .. "_" .. tostring(math.floor(hash))
end

local function addCandidate(dirs, dir)
  if type(dir) == "string" and #dir > 0 then
    dirs[#dirs + 1] = dir
  end
end

-- Deliberately mirrors logger.lua: use exactly the same ordered folder
-- candidates instead of relying on ScriptOrigin, which can resolve
-- differently for a required module than for the main app script.
local function appDirectoryCandidates()
  local dirs = {}
  local okDn, dn = pcall(function() return __dirname end)
  if okDn then addCandidate(dirs, dn) end

  if type(ac) == "table" and type(ac.dirname) == "function" then
    local okAd, ad = pcall(ac.dirname)
    if okAd then addCandidate(dirs, ad) end
  end

  if type(ac) == "table" and type(ac.getFolder) == "function" and
      type(ac.FolderID) == "table" and ac.FolderID.Root ~= nil then
    local okRt, rt = pcall(ac.getFolder, ac.FolderID.Root)
    if okRt and type(rt) == "string" and #rt > 0 then
      addCandidate(dirs, rt .. "/apps/lua/RoutePilot")
    end
  end

  addCandidate(dirs, ".")
  return dirs
end

local function carSpecsDirectory()
  if resolvedCarSpecsDirectory then
    local ok, exists = pcall(io.dirExists, resolvedCarSpecsDirectory)
    if ok and exists == true then return resolvedCarSpecsDirectory end
    resolvedCarSpecsDirectory = nil
  end

  if type(io) ~= "table" then
    return nil, "CSP_FILE_API_UNAVAILABLE namespace=io"
  end
  for _, name in ipairs({"createDir", "dirExists", "load", "save", "fileExists", "deleteFile"}) do
    if type(io[name]) ~= "function" then
      return nil, "CSP_FILE_API_UNAVAILABLE api=io." .. name
    end
  end
  if type(ac) ~= "table" then
    return nil, "CSP_APP_PATH_API_UNAVAILABLE"
  end

  local firstError
  local candidates = appDirectoryCandidates()
  for i = 1, #candidates do
    local root = string.gsub(candidates[i], "\\", "/")
    if root:sub(-1) == "/" then root = root:sub(1, -2) end
    local directory = root .. "/CarSpecs"

    local checkOK, exists = pcall(io.dirExists, directory)
    if checkOK and exists ~= true then
      pcall(io.createDir, directory)
      checkOK, exists = pcall(io.dirExists, directory)
    end

    if checkOK and exists == true then
      -- Probe the actual target folder, using the same io.save call as
      -- Logger:init(). This catches cases where the app log path exists
      -- but the nested CarSpecs folder was resolved somewhere else.
      local probePath = directory .. "/.routepilot_write_probe.tmp"
      local probeData = "RoutePilot CarSpecs write test"
      local saveOK, saveResult = pcall(io.save, probePath, probeData, true)
      if saveOK then
        local readOK, readBack = pcall(io.load, probePath, nil)
        if readOK and readBack == probeData then
          pcall(io.deleteFile, probePath)
          resolvedCarSpecsDirectory = directory
          return directory
        end
        if not firstError then
          firstError = "PROBE_READBACK_FAILED path=" .. probePath ..
            " read_ok=" .. tostring(readOK) ..
            " result=" .. tostring(readBack) ..
            " save_result=" .. tostring(saveResult)
        end
      elseif not firstError then
        firstError = "PROBE_WRITE_EXCEPTION path=" .. probePath ..
          " error=" .. tostring(saveResult)
      end
      pcall(io.deleteFile, probePath)
    elseif not firstError then
      firstError = "DIRECTORY_UNAVAILABLE path=" .. directory ..
        " check_ok=" .. tostring(checkOK) ..
        " exists=" .. tostring(exists)
    end
  end

  return nil, "CARSPECS_NO_LOGGER_COMPATIBLE_PATH " .. tostring(firstError or "no candidates")
end

local function makeLayout()
  local values = {
    schema = VERSION,
    brake = 0, brake_n = 0,
    steer = 0, steer_n = 0,
    steer_rate = 4.5, steer_rate_n = 0,
    grip = 0, grip_n = 0,
    wheelspin_start = 0, wheelspin_n = 0
  }
  for i = 1, 6 do
    values["accel_" .. i] = 0
    values["accel_n_" .. i] = 0
  end
  return values
end

local function parseFile(data)
  local result = { sections = {} }
  local section
  for line in string.gmatch((data or "") .. "\n", "([^\r\n]*)\n") do
    local name = string.match(line, "^%s*%[([^%]]+)%]%s*$")
    if name then
      section = name
      result.sections[section] = result.sections[section] or {}
    elseif section then
      local key, raw = string.match(line, "^%s*([%w_]+)%s*=%s*([^;]+)")
      local value = key and tonumber(string.match(raw, "^%s*([%+%-%.%deE]+)"))
      if key and finite(value) then result.sections[section][key] = value end
    end
  end
  return result
end

local function serializeFile(data)
  local names = {}
  for name in pairs(data.sections) do names[#names + 1] = name end
  table.sort(names)
  local out = {"[CAR_SPECS]", "format=" .. VERSION}
  for _, name in ipairs(names) do
    out[#out + 1] = ""
    out[#out + 1] = "[" .. name .. "]"
    local values, keys = data.sections[name], {}
    for key in pairs(values) do keys[#keys + 1] = key end
    table.sort(keys)
    for _, key in ipairs(keys) do
      if finite(values[key]) then
        out[#out + 1] = key .. "=" .. string.format("%.9g", values[key])
      end
    end
  end
  return table.concat(out, "\n") .. "\n"
end

local function loadProfile(identity)
  local directory, err = carSpecsDirectory()
  if not directory then return nil, nil, nil, err end
  local token = modelToken(identity)
  if not token then return nil, nil, nil, "INVALID_MODEL_ID" end
  local filename = directory .. "/" .. token .. ".ini"
  local data = fileCache[filename]
  if not data then
    local ok, raw = pcall(io.load, filename, "")
    if not ok or type(raw) ~= "string" then return nil, nil, nil, "CARSPECS_READ_FAILED" end
    data = parseFile(raw)
    fileCache[filename] = data
  end
  data.sections.VEHICLE = data.sections.VEHICLE or makeLayout()
  local values = data.sections.VEHICLE
  local defaults = makeLayout()
  for key, value in pairs(defaults) do
    if not finite(tonumber(values[key])) then values[key] = value end
  end
  values.schema = VERSION
  return data, filename, token
end

local function persist(data, filename)
  if not data or not filename then return false, "NO_FILE_TARGET" end
  local serialized = serializeFile(data)
  -- Same write call and durability flag as logger.lua: io.save(path, data, true).
  -- Verify the result by reading the bytes back rather than depending only
  -- on the function return value.
  local ok, result = pcall(io.save, filename, serialized, true)
  if not ok then
    return false, "CARSPECS_WRITE_EXCEPTION path=" .. filename ..
      " error=" .. tostring(result)
  end
  local existsOK, exists = pcall(io.fileExists, filename)
  if not existsOK or exists ~= true then
    return false, "CARSPECS_VERIFY_MISSING path=" .. filename ..
      " exists_ok=" .. tostring(existsOK) .. " exists=" .. tostring(exists)
  end
  local readOK, written = pcall(io.load, filename, nil)
  if not readOK or type(written) ~= "string" then
    return false, "CARSPECS_VERIFY_READ_FAILED path=" .. filename ..
      " read_ok=" .. tostring(readOK) .. " result=" .. tostring(written)
  end
  if written ~= serialized then
    return false, "CARSPECS_VERIFY_MISMATCH path=" .. filename ..
      " expected_bytes=" .. tostring(#serialized) ..
      " actual_bytes=" .. tostring(#written)
  end
  return true
end

function VehicleLearning.attach(p, car)
  local identity = (p and p.modelId) or invokeString(car, "id") or invokeString(car, "name")
  if not identity or identity == "" or identity == "unknown_vehicle" then
    return nil, false, "NO_MODEL_ID"
  end
  local data, filename, token, err = loadProfile(identity)
  if not data then return nil, false, err end
  local values = data.sections.VEHICLE
  p.accelBands = p.accelBands or {}
  p.accelBandSamples = p.accelBandSamples or {}
  local loaded = false

  for i = 1, 6 do
    local samples = math.max(0, number(tonumber(values["accel_n_" .. i]), 0))
    local value = number(tonumber(values["accel_" .. i]), 0)
    if samples > 0 and value >= 0.25 and value <= 14.0 then
      p.accelBands[i], p.accelBandSamples[i], loaded = value, samples, true
    end
  end

  local n, v = number(tonumber(values.brake_n), 0), number(tonumber(values.brake), 0)
  if n >= 2 and v >= 3.5 and v <= 20.0 then
    p.brakeAccelEstimate, p.brakeLearningSamples = v, n
    p.brakeConfidence, loaded = math.min(1.0, n / 5.0), true
  end

  n, v = number(tonumber(values.steer_n), 0), number(tonumber(values.steer), 0)
  if n >= 3 and v >= 0.035 and v <= 0.65 then
    p.steerCurvaturePrior, p.steerCurvaturePerInput = v, v
    p.steerResponseSamples, p.steerResponseConfidence = n, math.min(1.0, n / 60.0)
    p.steerResponsePersisted, loaded = v, true
  end

  n, v = number(tonumber(values.steer_rate_n), 0), number(tonumber(values.steer_rate), 4.5)
  if n >= 1 and v >= 4.5 and v <= 12.0 then
    p.steerRateCapability, p.steerRateLearningSamples, p.steerRatePersisted = v, n, v
    loaded = true
  end

  n, v = number(tonumber(values.grip_n), 0), number(tonumber(values.grip), 0)
  if n >= 8 and v >= 7.5 and v <= 20.0 then
    p.lateralAccelLimit, p.lateralGripSamples, p.lateralGripPersisted = v, n, v
    loaded = true
  end

  n, v = number(tonumber(values.wheelspin_n), 0), number(tonumber(values.wheelspin_start), 0)
  if n >= 1 and v >= 0.15 and v <= 0.55 then
    p.wheelspinSlipStart, p.wheelspinLearningSamples, p.wheelspinSlipPersisted = v, n, v
    loaded = true
  end

  local saved, saveErr = persist(data, filename)
  if not saved then return nil, false, saveErr end
  p.learningStore = values
  p.learningFileData = data
  p.learningFilePath = filename
  p.learningModelKey = tostring(identity)
  p.learningFileToken = token
  p.learningDirty = false
  return token, loaded
end

-- Keep file I/O out of every individual measurement callback. The driver
-- batches all channel updates in memory and flushes once per second.
local function counterForMetric(key)
  if key == "brake" then return "brake_n" end
  if key == "grip" then return "grip_n" end
  if key == "steer" then return "steer_n" end
  if key == "steer_rate" then return "steer_rate_n" end
  if key == "wheelspin_start" then return "wheelspin_n" end
  local band = string.match(key, "^accel_(%d+)$")
  if band then return "accel_n_" .. band end
  return nil
end

local function metricForCounter(key)
  if key == "brake_n" then return "brake" end
  if key == "grip_n" then return "grip" end
  if key == "steer_n" then return "steer" end
  if key == "steer_rate_n" then return "steer_rate" end
  if key == "wheelspin_n" then return "wheelspin_start" end
  local band = string.match(key, "^accel_n_(%d+)$")
  if band then return "accel_" .. band end
  return nil
end

local function isCapabilityMetric(key)
  return key == "brake" or key == "grip" or key == "steer" or
    key == "steer_rate" or key == "wheelspin_start" or
    string.match(key, "^accel_%d+$") ~= nil
end

local function minimumSamples(metric)
  if metric == "brake" then return 2 end
  if metric == "grip" then return 8 end
  if metric == "steer" then return 3 end
  if string.match(metric, "^accel_%d+$") then return 3 end
  return 1
end

-- CarSpecs stores the best stable capability observed for a model, not the
-- latest session's temporary degradation. Group traffic, collisions, tyre
-- damage and an unstable run can lower live estimates; those values must not
-- replace a stronger profile already earned by clean driving.
function VehicleLearning.saveMany(p, updates)
  if not p or type(p.learningStore) ~= "table" or
      type(p.learningFileData) ~= "table" or not p.learningFilePath or
      type(updates) ~= "table" then
    return false, "NO_PROFILE"
  end
  for key, value in pairs(updates) do
    if type(key) ~= "string" or not finite(value) then
      return false, "INVALID_PROFILE_VALUE"
    end
  end

  local storage = p.learningStore
  p.learningCounterGate = p.learningCounterGate or {}
  p.learningPendingMetrics = p.learningPendingMetrics or {}
  local changed = false

  -- Process capability values first so a metric and its sample counter can
  -- safely arrive together in any table iteration order.
  for key, value in pairs(updates) do
    if isCapabilityMetric(key) then
      local previous = number(tonumber(storage[key]), 0)
      local accepted = previous <= 0 or value >= previous - 0.001
      if key == "steer" and previous > 0 then
        -- Steering response is a calibration, not a monotonic performance
        -- limit. Once established, retain it rather than drifting with noise.
        accepted = math.abs(value - previous) <= math.max(0.003, previous * 0.05)
        value = previous
      elseif accepted then
        value = math.max(previous, value)
      end

      local counter = counterForMetric(key)
      if not accepted then
        if counter then
          p.learningCounterGate[counter] = "reject"
          p.learningPendingMetrics[counter] = nil
        end
      else
        if counter then
          local pending = p.learningPendingMetrics[counter]
          if pending ~= nil then
            -- Before the minimum sample count is reached, retain the strongest
            -- clean capability candidate instead of letting the next weaker
            -- observation replace it.
            if key == "steer" then value = pending
            else value = math.max(pending, value) end
          end
          p.learningCounterGate[counter] = "accept"
          p.learningPendingMetrics[counter] = value
        end
      end
    end
  end

  for key, value in pairs(updates) do
    local metric = metricForCounter(key)
    if metric then
      local gate = p.learningCounterGate[key]
      p.learningCounterGate[key] = nil
      if gate == "reject" then
        return false, "PROFILE_SAMPLE_REJECTED:" .. key
      elseif gate == "accept" then
        local previous = math.max(0, number(tonumber(storage[key]), 0))
        local nextValue = value <= previous and previous + 1 or value
        if nextValue ~= previous then
          storage[key] = nextValue
          changed = true
        end

        local pending = p.learningPendingMetrics[key]
        if pending ~= nil and nextValue >= minimumSamples(metric) then
          local oldMetric = number(tonumber(storage[metric]), 0)
          if pending > oldMetric then
            storage[metric] = pending
            changed = true
          elseif oldMetric <= 0 then
            storage[metric] = pending
            changed = true
          end
          p.learningPendingMetrics[key] = nil
        end
      end
    elseif not isCapabilityMetric(key) then
      return false, "UNSUPPORTED_PROFILE_CHANNEL:" .. key
    end
  end

  if changed then p.learningDirty = true end
  return true
end

function VehicleLearning.flush(p)
  if not p or type(p.learningFileData) ~= "table" or not p.learningFilePath then
    return false, "NO_PROFILE"
  end
  if not p.learningDirty then return true end
  local saved, err = persist(p.learningFileData, p.learningFilePath)
  if saved then p.learningDirty = false end
  return saved, err
end

function VehicleLearning.speedBand(speed)
  speed = math.max(0, number(speed, 0))
  for i, limit in ipairs(BAND_LIMITS) do
    if speed < limit then return i end
  end
  return 6
end

function VehicleLearning.accelerationFor(p, speed)
  local target = math.max(0, number(speed, 0))
  local bands = p and p.accelBands or {}
  local samples = p and p.accelBandSamples or {}
  local values = {}
  for i = 1, 6 do
    local measured, count = bands[i], number(samples[i], 0)
    values[i] = count > 0 and finite(measured) and measured >= 0.25 and
      measured <= 14.0 and measured or ACCEL_PRIOR[i]
  end
  if target <= BAND_CENTERS[1] then return values[1] end
  if target >= BAND_CENTERS[6] then return values[6] end
  for i = 1, 5 do
    if target >= BAND_CENTERS[i] and target <= BAND_CENTERS[i + 1] then
      local t = (target - BAND_CENTERS[i]) / (BAND_CENTERS[i + 1] - BAND_CENTERS[i])
      return values[i] + (values[i + 1] - values[i]) * t
    end
  end
  return values[6]
end

return VehicleLearning
