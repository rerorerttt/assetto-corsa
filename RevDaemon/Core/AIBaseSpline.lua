-- Prepares the native AC AI spline without copying the bundled file.
-- If the active layout has no fast_lane.ai, create an NTFS hard link to the
-- app-local file. AC sees its expected track path while both paths reference
-- the same file data. Existing track splines are never replaced.
local AIBaseSpline = {}

local activeTrackTag = nil
local bundledPath = nil
local fileRetryTimer = 0
local fileErrorReported = nil
local splineErrorReported = nil
local linkAttempted = false
local linkCreatedThisSession = false
local trackSplinePath = nil
local assigned = {}
local retryTimers = {}
local releasedCars = {}

local function reset(trackTag)
  activeTrackTag = tostring(trackTag or "track")
  bundledPath = nil
  fileRetryTimer = 0
  fileErrorReported = nil
  splineErrorReported = nil
  linkAttempted = false
  linkCreatedThisSession = false
  trackSplinePath = nil
  assigned = {}
  retryTimers = {}
  releasedCars = {}
end

local function fileExists(path)
  if type(io) ~= "table" or type(io.open) ~= "function" then return false end
  local ok, file = pcall(io.open, path, "rb")
  if not ok or not file then return false end
  pcall(function() file:close() end)
  return true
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
  if not fileExists(path) then
    return nil, "fast_lane.ai is not present in the RevDaemon application folder"
  end
  return path
end

local function ensureTrackFastLane(log)
  if linkAttempted then return trackSplinePath ~= nil end
  linkAttempted = true

  if not bundledPath then
    if log then log("AI_TRACK_FAST_LANE_UNAVAILABLE reason=bundled file is missing") end
    return false
  end
  if type(io) ~= "table" or type(io.available) ~= "function" or not io.available() then
    if log then log("AI_TRACK_FAST_LANE_LINK_FAILED reason=Lua app has no full I/O access") end
    return false
  end
  if type(os) ~= "table" or type(os.execute) ~= "function" then
    if log then log("AI_TRACK_FAST_LANE_LINK_FAILED reason=os.execute is unavailable") end
    return false
  end
  if type(ac) ~= "table" or type(ac.getFolder) ~= "function" or
      type(ac.FolderID) ~= "table" or ac.FolderID.CurrentTrackLayout == nil then
    if log then log("AI_TRACK_FAST_LANE_LINK_FAILED reason=current track layout path is unavailable") end
    return false
  end

  local folderOK, layoutDir = pcall(ac.getFolder, ac.FolderID.CurrentTrackLayout)
  if not folderOK or type(layoutDir) ~= "string" or layoutDir == "" then
    if log then log("AI_TRACK_FAST_LANE_LINK_FAILED reason=cannot resolve current track layout") end
    return false
  end

  local separator = string.find(layoutDir, "\\", 1, true) and "\\" or "/"
  local aiDir = layoutDir .. separator .. "ai"
  local linkPath = aiDir .. separator .. "fast_lane.ai"
  trackSplinePath = linkPath

  -- A track-provided spline (including a link created in an earlier session)
  -- must remain untouched. AC has already loaded it during track initialization.
  if fileExists(linkPath) then
    if log then log("AI_TRACK_FAST_LANE_PRESENT path=%s; existing file preserved", linkPath) end
    return true
  end

  -- The app and active track are both inside the Assetto Corsa root folder,
  -- therefore an NTFS hard link is on the same volume and needs no elevation.
  -- No fallback copy is performed.
  local mkdirCommand = 'cmd.exe /d /c if not exist "' .. aiDir .. '" mkdir "' .. aiDir .. '"'
  local mkdirOK, mkdirResult = pcall(os.execute, mkdirCommand, 5000, true)
  if not mkdirOK or (mkdirResult ~= 0 and not fileExists(aiDir .. separator .. ".")) then
    -- Directory creation is verified below by attempting the hard-link command;
    -- cmd.exe can return a non-zero status when a folder already exists.
  end

  local linkCommand = 'cmd.exe /d /c mklink /H "' .. linkPath .. '" "' .. bundledPath .. '"'
  local linkOK, linkResult = pcall(os.execute, linkCommand, 10000, true)
  if linkOK and linkResult == 0 and fileExists(linkPath) then
    linkCreatedThisSession = true
    if log then
      log("AI_TRACK_FAST_LANE_HARDLINK_CREATED path=%s source=%s; no file copy performed",
        linkPath, bundledPath)
    end
    return true
  end

  trackSplinePath = nil
  local reason = linkOK and ("mklink exit code " .. tostring(linkResult)) or tostring(linkResult)
  if log then
    log("AI_TRACK_FAST_LANE_LINK_FAILED reason=%s; bundled file remains in RevDaemon and track files were not overwritten",
      reason)
  end
  return false
end

local function releaseNativeAI(carIndex, log)
  if releasedCars[carIndex] then return end
  if type(physics) ~= "table" then return end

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

local function assignTrackSpline(carIndex, sim, dt, log)
  -- Only a link created after this session began needs a per-car reload.
  -- A pre-existing track spline was already loaded by AC at track startup.
  if not linkCreatedThisSession or not trackSplinePath then return end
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

  local callOK, result = pcall(physics.setAISpline, carIndex, trackSplinePath, nil)
  if callOK and result == true then
    assigned[carIndex] = true
    retryTimers[carIndex] = nil
    splineErrorReported = nil
    if log then log("AI_FAST_LANE_ASSIGNED id=%d path=%s", carIndex, trackSplinePath) end
  else
    retryTimers[carIndex] = 1.0
    local reason = callOK and "CSP rejected the linked track spline" or tostring(result)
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
        log("AI_FAST_LANE_OPTIONAL reason=%s", reason)
      end
    end
  else
    fileRetryTimer = math.max(0, fileRetryTimer - frameDt)
  end

  if bundledPath then ensureTrackFastLane(log) end

  for carIndex = 0, sim.carsCount - 1 do
    local car = ac.getCar(carIndex)
    if car and car.isActive and car.isAIControlled then
      assignTrackSpline(carIndex, sim, frameDt, log)
      releaseNativeAI(carIndex, log)
    else
      assigned[carIndex] = nil
      retryTimers[carIndex] = nil
      releasedCars[carIndex] = nil
    end
  end
end

return AIBaseSpline
