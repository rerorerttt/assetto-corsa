-- Reloads RevDaemon's bundled fast_lane.ai into CSP's live global AI spline.
-- This mirrors the official CSP AI Spline Editor: saveAs() calls
-- require('shared/sim/ai').spline.loadFast(destination) immediately after save.
-- No route generation, per-car spline assignment, track-folder writes or restart.

local AIBaseSpline = {}

local activeTrackTag = nil
local bundledPath = nil
local loadFast = nil
local loadedForTrack = false
local retryTimer = 0
local lastError = nil
local releasedCars = {}

local function reset(trackTag)
  activeTrackTag = tostring(trackTag or "track")
  bundledPath = nil
  loadFast = nil
  loadedForTrack = false
  retryTimer = 0
  lastError = nil
  releasedCars = {}
end

local function report(log, message)
  if message == lastError then return end
  lastError = message
  if log then log("AI_FAST_LANE_LIVE_LOAD %s", message) end
end

local function resolveBundledSpline()
  if type(ac) ~= "table" or type(ac.dirname) ~= "function" then
    return nil, "CSP ac.dirname() is unavailable"
  end
  local ok, appDir = pcall(ac.dirname)
  if not ok or type(appDir) ~= "string" or appDir == "" then
    return nil, "cannot resolve RevDaemon application directory"
  end

  local path = appDir .. "/fast_lane.ai"
  if type(io) ~= "table" or type(io.open) ~= "function" then
    return nil, "CSP file I/O is unavailable"
  end
  local openOK, file = pcall(io.open, path, "rb")
  if not openOK or not file then
    return nil, "bundled RevDaemon/fast_lane.ai was not found"
  end
  pcall(function() file:close() end)
  return path
end

local function resolveNativeLoader()
  -- This is the same internal CSP gameplay API used by
  -- app-csp-defaults/AISplineEditor/AISplineEditor.lua.
  local ok, ai = pcall(require, "shared/sim/ai")
  if not ok or type(ai) ~= "table" or type(ai.spline) ~= "table" or
      type(ai.spline.loadFast) ~= "function" then
    return nil, "CSP shared/sim/ai.spline.loadFast() is unavailable to this app"
  end
  return ai.spline.loadFast
end

local function loadBundledSpline(log)
  if loadedForTrack then return true end

  if not bundledPath then
    local path, reason = resolveBundledSpline()
    if not path then
      report(log, "WAIT: " .. tostring(reason))
      return false
    end
    bundledPath = path
  end

  if not loadFast then
    local loader, reason = resolveNativeLoader()
    if not loader then
      report(log, "FAILED: " .. tostring(reason))
      return false
    end
    loadFast = loader
  end

  local ok, result = pcall(loadFast, bundledPath)
  if ok and result == true then
    loadedForTrack = true
    lastError = nil
    if log then
      log("AI_FAST_LANE_LIVE_LOADED path=%s; CSP global fast spline replaced in memory",
        bundledPath)
    end
    return true
  end

  local reason = ok and "CSP aiSpline.reload rejected the bundled fast_lane.ai"
    or tostring(result)
  report(log, "RETRY: " .. reason)
  return false
end

local function releaseExistingAI(sim, log)
  if type(physics) ~= "table" then return end
  for carIndex = 0, sim.carsCount - 1 do
    local car = ac.getCar(carIndex)
    if car and car.isActive and car.isAIControlled then
      if not releasedCars[carIndex] then
        local function call(name, ...)
          local fn = physics[name]
          if type(fn) ~= "function" then return end
          local ok, err = pcall(fn, ...)
          if not ok and log then
            log("AI_RELEASE_ERROR id=%d api=%s error=%s", carIndex, name, tostring(err))
          end
        end
        call("setAINoInput", carIndex, false)
        call("setAIStopCounter", carIndex, 0)
        call("setGentleStop", carIndex, false)
        call("setAITimeToStart", carIndex, 0)
        call("awakeCar", carIndex)
        releasedCars[carIndex] = true
      end
    else
      releasedCars[carIndex] = nil
    end
  end
end

function AIBaseSpline.update(sim, nodes, trackTag, dt, log)
  if not sim then return end

  local tag = tostring(trackTag or "track")
  if activeTrackTag ~= tag then reset(tag) end

  if type(nodes) ~= "table" or #nodes < 3 then return end
  if loadedForTrack then
    releaseExistingAI(sim, log)
    return
  end

  retryTimer = math.max(0, retryTimer - math.max(0, tonumber(dt) or 0.016))
  if retryTimer > 0 then return end
  retryTimer = 1.0

  if loadBundledSpline(log) then
    -- The global fast spline is now live in CSP memory. The existing native
    -- AI controller continues in this session; RevDaemon can override controls.
    releaseExistingAI(sim, log)
  end
end

return AIBaseSpline
