-- Loads RevDaemon's bundled fast_lane.ai directly into CSP's native AI system.
-- No files are copied into the active track. CSP's shared/sim/ai API replaces
-- the currently loaded fast spline from the supplied absolute path.

local AIBaseSpline = {}

local okAI, NativeAI = pcall(require, 'shared/sim/ai')
if not okAI or type(NativeAI) ~= 'table' or
    type(NativeAI.spline) ~= 'table' or
    type(NativeAI.spline.loadFast) ~= 'function' then
  NativeAI = nil
end

local activeTrackTag = nil
local activePath = nil
local retryTimer = 0
local errorReported = nil
local releasedCars = {}

local function reset(trackTag)
  activeTrackTag = tostring(trackTag or 'track')
  activePath = nil
  retryTimer = 0
  errorReported = nil
  releasedCars = {}
end

local function getBundledFastLane()
  if type(ac) ~= 'table' or type(ac.dirname) ~= 'function' then
    return nil, 'CSP application-folder API is unavailable'
  end
  if type(io) ~= 'table' or type(io.open) ~= 'function' then
    return nil, 'CSP file access is unavailable'
  end

  local ok, appDir = pcall(ac.dirname)
  if not ok or type(appDir) ~= 'string' or appDir == '' then
    return nil, 'cannot resolve RevDaemon application folder'
  end

  local path = appDir .. '/fast_lane.ai'
  local openOK, file = pcall(io.open, path, 'rb')
  if not openOK or not file then
    return nil, 'bundled fast_lane.ai is missing or unreadable'
  end
  pcall(function() file:close() end)
  return path
end

local function releaseNativeAI(sim, log)
  if type(physics) ~= 'table' then return end

  for carIndex = 0, sim.carsCount - 1 do
    local car = ac.getCar(carIndex)
    if car and car.isActive and car.isAIControlled then
      if not releasedCars[carIndex] then
        if type(physics.setAIStopCounter) == 'function' then
          pcall(physics.setAIStopCounter, carIndex, 0)
        end
        if type(physics.setGentleStop) == 'function' then
          pcall(physics.setGentleStop, carIndex, false)
        end
        if type(physics.setAITimeToStart) == 'function' then
          pcall(physics.setAITimeToStart, carIndex, 0)
        end
        if type(physics.awakeCar) == 'function' then
          pcall(physics.awakeCar, carIndex)
        end
        releasedCars[carIndex] = true
      end
    else
      releasedCars[carIndex] = nil
    end
  end
end

function AIBaseSpline.update(sim, nodes, trackTag, dt, log)
  if not sim or type(nodes) ~= 'table' or #nodes < 2 then return end

  local tag = tostring(trackTag or 'track')
  if activeTrackTag ~= tag then reset(tag) end

  local frameDt = math.max(0, tonumber(dt) or 0.016)
  if not activePath then
    retryTimer = math.max(0, retryTimer - frameDt)
    if retryTimer > 0 then return end

    if not NativeAI then
      local reason = 'CSP shared/sim/ai spline.loadFast() is unavailable'
      if log and errorReported ~= reason then
        errorReported = reason
        log('AI_FAST_LANE_LOAD_ERROR reason=%s', reason)
      end
      retryTimer = 2
      return
    end

    local path, pathError = getBundledFastLane()
    if not path then
      if log and errorReported ~= pathError then
        errorReported = pathError
        log('AI_FAST_LANE_LOAD_ERROR reason=%s', pathError)
      end
      retryTimer = 2
      return
    end

    local callOK, loaded = pcall(NativeAI.spline.loadFast, path)
    if not callOK or loaded ~= true then
      local reason = callOK and 'CSP rejected bundled fast_lane.ai' or tostring(loaded)
      if log and errorReported ~= reason then
        errorReported = reason
        log('AI_FAST_LANE_LOAD_ERROR reason=%s', reason)
      end
      retryTimer = 2
      return
    end

    activePath = path
    errorReported = nil
    if log then log('AI_FAST_LANE_LOADED_DIRECT path=%s', activePath) end
  end

  -- loadFast() replaces the native global fast spline; it is not a per-car
  -- assignment. Wake the AI cars so their normal game controller can use it.
  releaseNativeAI(sim, log)
end

return AIBaseSpline
