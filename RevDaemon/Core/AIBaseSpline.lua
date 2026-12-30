-- Assigns the user-supplied fast_lane.ai stored beside this app.
-- RevDaemon's own route geometry and mode controllers remain responsible for
-- positioning and driving traffic; this file supplies the AI spline only.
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

local function getFastLanePath()
  if type(ac) ~= "table" or type(ac.dirname) ~= "function" then
    return false, "ac.dirname() is unavailable"
  end
  local dirOK, appDir = pcall(ac.dirname)
  if not dirOK or type(appDir) ~= "string" or appDir == "" then
    return false, "application directory is unavailable"
  end

  local path = appDir .. "/fast_lane.ai"
  if type(io) ~= "table" or type(io.open) ~= "function" then
    return false, "file I/O is unavailable"
  end

  local openOK, file = pcall(io.open, path, "rb")
  if not openOK or not file then
    return false, "fast_lane.ai is missing from the RevDaemon application folder"
  end
  pcall(function() file:close() end)
  return true, path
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

    local fileOK, pathOrError = getFastLanePath()
    if not fileOK then
      fileRetryTimer = 2.0
      if log and fileErrorLogged ~= tostring(pathOrError) then
        fileErrorLogged = tostring(pathOrError)
        log("AI_FAST_LANE_FILE_ERROR reason=%s", fileErrorLogged)
      end
      return
    end

    activePath = pathOrError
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
