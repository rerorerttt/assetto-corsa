-- Makes sure the active track has a native fast_lane.ai before assigning it.
-- AC initializes its native AI from the active track's ai/ folder. A spline
-- stored only beside a Lua app is not a substitute for that track resource.
-- RevDaemon keeps its own route geometry/controllers and uses this native lane
-- only to bootstrap the game's AI driving system.

local AIBaseSpline = {}

local activeTrackTag = nil
local activePath = nil
local fileRetryTimer = 0
local fileErrorLogged = nil
local assigned = {}
local retryTimers = {}

local function resetForTrack(trackTag)
  activeTrackTag = tostring(trackTag or "track")
  activePath = nil
  fileRetryTimer = 0
  fileErrorLogged = nil
  assigned = {}
  retryTimers = {}
end

local function safeFolderName(value)
  if type(value) ~= "string" or value == "" then return nil end
  if value:find("..", 1, true) or not value:match("^[%w_%-%.]+$") then return nil end
  return value
end

local function fileExists(path)
  if type(io) ~= "table" then return false end
  if type(io.fileExists) == "function" then
    local ok, exists = pcall(io.fileExists, path)
    if ok then return exists == true end
  end
  if type(io.open) ~= "function" then return false end
  local ok, file = pcall(io.open, path, "rb")
  if not ok or not file then return false end
  pcall(function() file:close() end)
  return true
end

local function readBinary(path)
  local ok, file = pcall(io.open, path, "rb")
  if not ok or not file then return nil, "cannot open " .. path end
  local readOK, data = pcall(function() return file:read("*a") end)
  pcall(function() file:close() end)
  if not readOK or type(data) ~= "string" or #data < 16 then
    return nil, "source fast_lane.ai is empty or unreadable"
  end
  return data
end

local function writeBinary(path, data)
  local ok, file = pcall(io.open, path, "wb")
  if not ok or not file then return false, "cannot create " .. path end
  local writeOK, writeResult = pcall(function() return file:write(data) end)
  local closeOK = pcall(function() file:close() end)
  if not writeOK or writeResult == nil or not closeOK then
    return false, "failed writing " .. path
  end
  if not fileExists(path) then return false, "written file cannot be verified" end
  return true
end

local function getTrackAIPath(log)
  if type(ac) ~= "table" or type(ac.getFolder) ~= "function"
      or type(ac.getTrackID) ~= "function" then
    return nil, "CSP track-folder API is unavailable"
  end
  if type(io) ~= "table" or type(io.open) ~= "function" then
    return nil, "file I/O is unavailable"
  end

  local folderOK, tracksRoot = pcall(ac.getFolder, ac.FolderID.ContentTracks)
  local trackOK, trackID = pcall(ac.getTrackID)
  if not folderOK or type(tracksRoot) ~= "string" or tracksRoot == ""
      or not trackOK then
    return nil, "cannot resolve active track folder"
  end

  trackID = safeFolderName(trackID)
  if not trackID then return nil, "active track ID is invalid" end

  local trackRoot = tracksRoot .. "/" .. trackID
  local layoutID = nil
  if type(ac.getTrackLayout) == "function" then
    local layoutOK, value = pcall(ac.getTrackLayout)
    if layoutOK then layoutID = safeFolderName(value) end
  end

  local targetDir
  if layoutID then
    local layoutAI = trackRoot .. "/" .. layoutID .. "/ai"
    local layoutFile = layoutAI .. "/fast_lane.ai"
    if fileExists(layoutFile) then return layoutFile end

    -- Keep using a shared track AI lane when this layout has no dedicated one.
    local sharedFile = trackRoot .. "/ai/fast_lane.ai"
    if fileExists(sharedFile) then return sharedFile end
    targetDir = layoutAI
  else
    local sharedFile = trackRoot .. "/ai/fast_lane.ai"
    if fileExists(sharedFile) then return sharedFile end
    targetDir = trackRoot .. "/ai"
  end

  local appDir
  if type(ac.dirname) == "function" then
    local dirOK, value = pcall(ac.dirname)
    if dirOK and type(value) == "string" and value ~= "" then appDir = value end
  end
  if not appDir then return nil, "cannot resolve RevDaemon application folder" end

  local sourcePath = appDir .. "/fast_lane.ai"
  local data, readError = readBinary(sourcePath)
  if not data then return nil, readError end

  if type(io.createDir) ~= "function" then
    return nil, "CSP io.createDir() is unavailable"
  end
  local dirOK, dirError = pcall(io.createDir, targetDir)
  if not dirOK then return nil, "cannot create track ai folder: " .. tostring(dirError) end

  local targetPath = targetDir .. "/fast_lane.ai"
  -- Do not overwrite a track author's existing AI line.
  if not fileExists(targetPath) then
    local writeOK, writeError = writeBinary(targetPath, data)
    if not writeOK then return nil, writeError end
    if log then
      log("AI_FAST_LANE_INSTALLED source=%s target=%s bytes=%d",
        sourcePath, targetPath, #data)
    end
  end

  return targetPath
end

function AIBaseSpline.update(sim, nodes, trackTag, dt, log)
  if not sim or type(nodes) ~= "table" or #nodes < 2 then return end

  local normalizedTrackTag = tostring(trackTag or "track")
  if activeTrackTag ~= normalizedTrackTag then
    resetForTrack(normalizedTrackTag)
  end

  local frameDt = math.max(0, tonumber(dt) or 0.016)
  if not activePath then
    if fileRetryTimer > 0 then
      fileRetryTimer = math.max(0, fileRetryTimer - frameDt)
      return
    end

    local path, pathError = getTrackAIPath(log)
    if not path then
      fileRetryTimer = 2.0
      if log and fileErrorLogged ~= tostring(pathError) then
        fileErrorLogged = tostring(pathError)
        log("AI_FAST_LANE_FILE_ERROR reason=%s", fileErrorLogged)
      end
      return
    end

    activePath = path
    fileErrorLogged = nil
    if log then log("AI_FAST_LANE_FILE_READY path=%s", activePath) end
  end

  if type(physics) ~= "table" or type(physics.setAISpline) ~= "function" then
    if log and fileErrorLogged ~= "physics.setAISpline() is unavailable" then
      fileErrorLogged = "physics.setAISpline() is unavailable"
      log("AI_FAST_LANE_ASSIGN_ERROR reason=%s", fileErrorLogged)
    end
    return
  end

  for carIndex = 0, sim.carsCount - 1 do
    local car = ac.getCar(carIndex)
    if car and car.isActive and car.isAIControlled then
      if not assigned[carIndex] then
        local wait = retryTimers[carIndex] or 0
        if wait <= 0 then
          local callOK, result = pcall(physics.setAISpline, carIndex, activePath, nil)
          if callOK and result ~= false then
            assigned[carIndex] = true
            retryTimers[carIndex] = nil

            -- Re-arm the native AI after assigning its track-local spline.
            if type(physics.setAITimeToStart) == "function" then
              local startOK, startError = pcall(physics.setAITimeToStart, carIndex, 0)
              if not startOK and log then
                log("AI_START_RELEASE_ERROR id=%d error=%s", carIndex, tostring(startError))
              end
            end
            if type(physics.awakeCar) == "function" then
              local awakeOK, awakeError = pcall(physics.awakeCar, carIndex)
              if not awakeOK and log then
                log("AI_WAKE_ERROR id=%d error=%s", carIndex, tostring(awakeError))
              end
            end

            if log then
              log("AI_FAST_LANE_ASSIGNED id=%d result=%s", carIndex, tostring(result))
            end
          else
            retryTimers[carIndex] = 1.0
            if log then
              log("AI_FAST_LANE_ASSIGN_RETRY id=%d error=%s",
                carIndex, tostring(result))
            end
          end
        else
          retryTimers[carIndex] = math.max(0, wait - frameDt)
        end
      end
    else
      assigned[carIndex] = nil
      retryTimers[carIndex] = nil
    end
  end
end

return AIBaseSpline
