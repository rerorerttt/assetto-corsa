-- Uses only public CSP Lua-app APIs to prepare native AI cars.
-- A bundled fast_lane.ai is optional: when present, assign it per AI car;
-- when absent or custom splines are disallowed, keep the direct route controller
-- operational and still release any native parked/no-input state.
local AIBaseSpline = {}

local activeTrackTag = nil
local bundledPath = nil
local fileRetryTimer = 0
local fileErrorReported = nil
local splineErrorReported = nil
local assigned = {}
local retryTimers = {}
local releasedCars = {}

local function reset(trackTag)
  activeTrackTag = tostring(trackTag or "track")
  bundledPath = nil
  fileRetryTimer = 0
  fileErrorReported = nil
  splineErrorReported = nil
  assigned = {}
  retryTimers = {}
  releasedCars = {}
end

local function getBundledFastLane()
  if type(ac) ~= "table" or type(ac.dirname) ~= "function" then
    return nil, "CSP application-folder API is unavailable"
  end
  if type(io) ~= "table" or type(io.open) ~= "function" then
    return nil, "CSP file access is unavailable"
  end

  local ok, appDir = pcall(ac.dirname)
  if not ok or type(appDir) ~= "string" or appDir == "" then
    return nil, "cannot resolve RevDaemon application folder"
  end

  local path = appDir .. "/fast_lane.ai"
  local openOK, file = pcall(io.open, path, "rb")
  if not openOK or not file then
    return nil, "fast_lane.ai is not present in the RevDaemon application folder"
  end
  pcall(function() file:close() end)
  return path
end

local function releaseNativeAI(carIndex, log)
  if releasedCars[carIndex] then return end
  if type(physics) ~= "table" then return end

  -- setAINoInput(true) parks an AI car. Explicitly clear that state as well
  -- as the separate stop counter and start delay before handing controls
  -- to RevDaemon's route controller.
  local function callIfAvailable(name, ...)
    local fn = physics[name]
    if type(fn) ~= "function" then return end
    local ok, result = pcall(fn, ...)
    if not ok and log then
      log("AI_RELEASE_ERROR id=%d api=%s error=%s", carIndex, name, tostring(result))
    end
  end

  callIfAvailable("setAINoInput", carIndex, false)
  callIfAvailable("setAIStopCounter", carIndex, 0)
  callIfAvailable("setGentleStop", carIndex, false)
  callIfAvailable("setAITimeToStart", carIndex, 0)
  callIfAvailable("awakeCar", carIndex)
  releasedCars[carIndex] = true
end

local function assignBundledSpline(carIndex, sim, dt, log)
  if not bundledPath then return end
  if sim.customAISplinesAllowed == false then
    local reason = "customAISplinesAllowed=false; CSP blocks physics.setAISpline() in this session"
    if log and splineErrorReported ~= reason then
      splineErrorReported = reason
      log("AI_FAST_LANE_UNAVAILABLE reason=%s", reason)
    end
    return
  end
  if type(physics) ~= "table" or type(physics.setAISpline) ~= "function" then
    local reason = "physics.setAISpline() is unavailable"
    if log and splineErrorReported ~= reason then
      splineErrorReported = reason
      log("AI_FAST_LANE_UNAVAILABLE reason=%s", reason)
    end
    return
  end
  if assigned[carIndex] then return end

  local wait = retryTimers[carIndex] or 0
  if wait > 0 then
    retryTimers[carIndex] = math.max(0, wait - dt)
    return
  end

  local callOK, result = pcall(physics.setAISpline, carIndex, bundledPath, nil)
  if callOK and result == true then
    assigned[carIndex] = true
    retryTimers[carIndex] = nil
    splineErrorReported = nil
    if log then log("AI_FAST_LANE_ASSIGNED id=%d path=%s", carIndex, bundledPath) end
  else
    retryTimers[carIndex] = 1.0
    local reason = callOK and "CSP rejected the bundled spline" or tostring(result)
    if log and splineErrorReported ~= reason then
      splineErrorReported = reason
      log("AI_FAST_LANE_ASSIGN_RETRY id=%d reason=%s", carIndex, reason)
    end
  end
end

function AIBaseSpline.update(sim, nodes, trackTag, dt, log)
  if not sim then return end

  local tag = tostring(trackTag or "track")
  if activeTrackTag ~= tag then reset(tag) end
  local frameDt = math.max(0, tonumber(dt) or 0.016)

  -- Resolve the optional app-local file, but never let a missing file or an
  -- unavailable spline API prevent AI cars from being released.
  if not bundledPath and fileRetryTimer <= 0 then
    local path, reason = getBundledFastLane()
    if path then
      bundledPath = path
      fileErrorReported = nil
      if log then log("AI_FAST_LANE_FILE_READY path=%s", path) end
    else
      fileRetryTimer = 2.0
      if log and fileErrorReported ~= reason then
        fileErrorReported = reason
        log("AI_FAST_LANE_OPTIONAL reason=%s; continuing without bundled spline", reason)
      end
    end
  else
    fileRetryTimer = math.max(0, fileRetryTimer - frameDt)
  end

  for carIndex = 0, sim.carsCount - 1 do
    local car = ac.getCar(carIndex)
    if car and car.isActive and car.isAIControlled then
      -- This runs after RevDaemon's spawn positioning in script.update().
      -- Unparking is independent of whether a fast_lane.ai file exists.
      assignBundledSpline(carIndex, sim, frameDt, log)
      releaseNativeAI(carIndex, log)
    else
      assigned[carIndex] = nil
      retryTimers[carIndex] = nil
      releasedCars[carIndex] = nil
    end
  end
end

return AIBaseSpline
