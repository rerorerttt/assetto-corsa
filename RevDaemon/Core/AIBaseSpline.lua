-- Assigns RevDaemon's bundled fast_lane.ai to Assetto Corsa's native AI cars.
-- CSP loads the spline per car in the background and uses it instead of the
-- track's default spline. Native AI remains responsible for all driving.

local AIBaseSpline = {}

local activeTrackTag = nil
local bundledPath = nil
local assignedCars = {}
local releasedCars = {}
local retryTimer = 0

local function reset(trackTag)
  activeTrackTag = tostring(trackTag or "track")
  bundledPath = nil
  assignedCars = {}
  releasedCars = {}
  retryTimer = 0
end

local function resolveBundledSpline()
  if not bundledPath then
    bundledPath = ac.dirname() .. "/fast_lane.ai"
  end
  return bundledPath
end

local function releaseStoppedState(carIndex, log)
  if type(physics) ~= "table" then return end
  local calls = {
    {"setAINoInput", false},
    {"setAIStopCounter", 0},
    {"setGentleStop", false},
    {"setAITimeToStart", 0},
    {"awakeCar"}
  }
  for _, item in ipairs(calls) do
    local fn = physics[item[1]]
    if type(fn) == "function" then
      local ok, err
      if item[2] == nil then
        ok, err = pcall(fn, carIndex)
      else
        ok, err = pcall(fn, carIndex, item[2])
      end
      if not ok and log then
        log("AI_NATIVE_RELEASE_ERROR id=%d api=%s error=%s",
          carIndex, item[1], tostring(err))
      end
    end
  end
end

function AIBaseSpline.update(sim, trackTag, dt, log)
  if not sim or type(physics) ~= "table" or
      type(physics.setAISpline) ~= "function" then return end

  local tag = tostring(trackTag or "track")
  if activeTrackTag ~= tag then reset(tag) end

  retryTimer = math.max(0, retryTimer - math.max(0, tonumber(dt) or 0.016))
  local canAssign = retryTimer <= 0
  if canAssign then retryTimer = 1.0 end

  local path = resolveBundledSpline()
  for carIndex = 0, sim.carsCount - 1 do
    local car = ac.getCar(carIndex)
    if car and car.isActive and car.isAIControlled then
      if not assignedCars[carIndex] and canAssign then
        local ok, accepted = pcall(physics.setAISpline, carIndex, path, nil)
        if ok and accepted == true then
          assignedCars[carIndex] = true
          releaseStoppedState(carIndex, log)
          releasedCars[carIndex] = true
          if log then
            log("AI_NATIVE_FAST_LANE_ASSIGNED id=%d path=%s", carIndex, path)
          end
        elseif not ok and log then
          log("AI_NATIVE_FAST_LANE_ERROR id=%d error=%s", carIndex, tostring(accepted))
        end
      end
    else
      assignedCars[carIndex] = nil
      releasedCars[carIndex] = nil
    end
  end
end

function AIBaseSpline.release(sim)
  if not sim or type(physics) ~= "table" or
      type(physics.setAISpline) ~= "function" then return end
  for carIndex = 0, sim.carsCount - 1 do
    if assignedCars[carIndex] then
      pcall(physics.setAISpline, carIndex, nil, nil)
    end
  end
  assignedCars = {}
  releasedCars = {}
  activeTrackTag = nil
  bundledPath = nil
  retryTimer = 0
end

return AIBaseSpline
