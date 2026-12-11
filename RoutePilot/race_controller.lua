-- RoutePilot/race_controller.lua
-- Owns Race Mode runtime and is the only module allowed to call the Race driver.
-- RoutePilot supplies route snapshots and infrastructure callbacks; Race keeps
-- its per-car state, route metrics and telemetry private from the other modes.

local okDriver, Driver = pcall(require, "driver")
if not okDriver or type(Driver) ~= "table" or type(Driver.update) ~= "function" then
  Driver = nil
end

local Race = {}
local function safeNumber(value, fallback)
  if type(value) ~= "number" or value ~= value or
      value == math.huge or value == -math.huge then
    return fallback or 0
  end
  return value
end

local runtime = {
  p = {},
  playerTelemetry = nil,
  spawnHints = {},
  rescueWatch = {},
  nodes = {},
  loopRoute = true,
  followGap = 8.0,
  logsEnabled = true,
  steeringDiagnostics = false,
}
local initialized = false

local function applyContext(context)
  context = context or {}
  local routeChanged = runtime.nodes ~= (context.nodes or {}) or
    runtime.loopRoute ~= (context.loopRoute == true)
  runtime.nodes = context.nodes or {}
  runtime.loopRoute = context.loopRoute == true
  runtime.followGap = context.followGap or runtime.followGap
  runtime.logsEnabled = context.logsEnabled == true
  runtime.steeringDiagnostics = context.steeringDiagnostics == true
  if routeChanged then Race.invalidateRoute() end
end

function Race.start(config, context, helpers)
  if not Driver then return false, "Race driver module unavailable" end
  if initialized then Race.stop() end
  runtime.p = {}
  runtime.playerTelemetry = nil
  runtime.spawnHints = {}
  runtime.rescueWatch = {}
  runtime.routeGeometry = nil
  runtime.routeLength = nil
  runtime.routeMetricCount = nil
  runtime.routeMetricLoop = nil
  applyContext(context)
  local ok, err = pcall(Driver.setup, config, runtime, helpers or {})
  if not ok then
    initialized = false
    return false, tostring(err)
  end
  initialized = true
  return true
end

function Race.sync(context)
  if not initialized then return false end
  applyContext(context)
  return true
end

function Race.invalidateRoute()
  runtime.trackAnalysis = nil
  runtime.routeGeometry = nil
  runtime.routeLength = nil
  runtime.routeMetricCount = nil
  runtime.routeMetricLoop = nil
  runtime.playerTelemetry = nil
  runtime.spawnHints = {}
  runtime.rescueWatch = {}
  for _, carState in pairs(runtime.p) do
    carState.routeLocked = false
    carState.routeProgress = nil
  end
end

function Race.resetCars()
  if Driver and type(Driver.releaseAll)=="function" then
    pcall(Driver.releaseAll)
  end
  runtime.p = {}
  runtime.playerTelemetry = nil
  runtime.spawnHints = {}
  runtime.rescueWatch = {}
end

function Race.onTeleport(index, segment, parameter, cooldown)
  runtime.p[index] = nil
  if type(segment) == "number" and type(parameter) == "number" then
    runtime.spawnHints[index] = {segment=segment, parameter=parameter}
  end
  if (cooldown or 0) > 0 then
    runtime.rescueWatch[index] = {cooldown=cooldown}
  else
    runtime.rescueWatch[index] = nil
  end
end

function Race.stop(releaseCar)
  if releaseCar then
    for index in pairs(runtime.p) do
      pcall(releaseCar, index)
    end
  end
  if Driver and type(Driver.releaseAll)=="function" then
    pcall(Driver.releaseAll)
  end
  runtime.p = {}
  runtime.playerTelemetry = nil
  runtime.spawnHints = {}
  runtime.rescueWatch = {}
  runtime.trackAnalysis = nil
  runtime.routeGeometry = nil
  runtime.routeLength = nil
  runtime.routeMetricCount = nil
  runtime.routeMetricLoop = nil
  initialized = false
end

function Race.releaseAll(releaseCar)
  if releaseCar then
    for index in pairs(runtime.p) do
      pcall(releaseCar, index)
    end
  end
  if Driver and type(Driver.releaseAll)=="function" then
    pcall(Driver.releaseAll)
  end
  runtime.p = {}
  runtime.playerTelemetry = nil
end

function Race.updateRescueWatchdog(index, car, dt, teleportHome, log)
  if not car or not car.isActive or not car.isAIControlled then
    runtime.rescueWatch[index] = nil
    return false
  end
  local w = runtime.rescueWatch[index]
  if not w then
    w = {
      rolloverT=0, gasStallT=0,
      lastPosition=vec3(car.position.x,car.position.y,car.position.z),
      progressPositionX=car.position.x, progressPositionZ=car.position.z,
      progressCheckT=0, cooldown=0
    }
    runtime.rescueWatch[index] = w
  end
  w.cooldown = math.max(0, safeNumber(w.cooldown))
  w.cooldown = math.max(0, w.cooldown - dt)
  if w.cooldown > 0 then
    w.lastPosition = vec3(car.position.x,car.position.y,car.position.z)
    w.gasStallT = 0
    w.rolloverT = 0
    return false
  end

  local upY = car.up and safeNumber(car.up.y,1) or 1
  if upY < 0.55 then w.rolloverT = w.rolloverT + dt else w.rolloverT = 0 end
  local gas = safeNumber(car.gas)
  local speed = math.abs(safeNumber(car.speedMs))
  local carState = runtime.p[index]
  local trafficWaiting = carState and
    (safeNumber(carState.emergencyBlockedT)>0 or carState.trafficAction=="EMERGENCY_WAIT")
  w.progressCheckT = safeNumber(w.progressCheckT) + dt
  if w.progressCheckT >= 1.0 then
    local px = car.position.x - safeNumber(w.progressPositionX,car.position.x)
    local pz = car.position.z - safeNumber(w.progressPositionZ,car.position.z)
    local progress = math.sqrt(px*px + pz*pz)
    if not trafficWaiting and gas >= 0.55 and progress < 0.5 then
      w.gasStallT = w.gasStallT + w.progressCheckT
    else
      w.gasStallT = 0
    end
    w.progressPositionX = car.position.x
    w.progressPositionZ = car.position.z
    w.progressCheckT = 0
  end
  w.lastPosition = vec3(car.position.x,car.position.y,car.position.z)

  local offTrackT = safeNumber(carState and carState.offTrackT)
  local reason = nil
  if w.rolloverT >= 10.0 then reason = "rollover_10s"
  elseif offTrackT >= 10.0 then reason = "offtrack_10s"
  elseif w.gasStallT >= 10.0 then reason = "gas_no_progress_10s" end
  w.retryT = math.max(0, safeNumber(w.retryT) - dt)
  if reason and w.retryT <= 0 then
    local rescued = teleportHome and teleportHome(index,car) or false
    if log then
      log("RESCUE_WATCHDOG id=%d reason=%s success=%s rollover=%.1f offtrack=%.1f gas_stall=%.1f speed=%.2f gas=%.2f",
        index,reason,tostring(rescued),w.rolloverT,offTrackT,w.gasStallT,speed,gas)
    end
    if rescued then
      runtime.rescueWatch[index] = {cooldown=3.0}
      return true
    end
    w.retryT = 2.0
  end
  return false
end

function Race.updateAll(sim, dt, helpers)
  if not Race.isReady() or not sim then return false end
  helpers = helpers or {}
  local driveOrder = {}
  for index = 0, sim.carsCount - 1 do
    local car = ac.getCar(index)
    local shouldDrive = car and car.isActive and car.isAIControlled
    if index == 0 then shouldDrive = shouldDrive and helpers.playerAI == true end
    if shouldDrive then
      driveOrder[#driveOrder + 1] = index
    elseif runtime.p[index] then
      if Driver and type(Driver.releaseCar)=="function" then
        pcall(Driver.releaseCar,index)
      end
      if helpers.releaseCar then helpers.releaseCar(index) end
    end
  end

  if type(Driver.prepareTraffic) == "function" then
    local ok, err = pcall(Driver.prepareTraffic, sim, driveOrder, dt)
    if not ok and helpers.log then
      helpers.log("TRAFFIC_COORDINATOR_ERROR err=%s", tostring(err))
    end
  end

  table.sort(driveOrder, function(a, b)
    local pa, pb = runtime.p[a], runtime.p[b]
    local priorityA = safeNumber(pa and pa.trafficPriority)
    local priorityB = safeNumber(pb and pb.trafficPriority)
    if priorityA ~= priorityB then return priorityA > priorityB end
    local progressA, progressB = pa and pa.routeProgress, pb and pb.routeProgress
    if progressA ~= nil and progressB ~= nil and progressA ~= progressB then
      return progressA < progressB
    end
    if progressA ~= nil and progressB == nil then return true end
    if progressA == nil and progressB ~= nil then return false end
    return a < b
  end)

  for _, index in ipairs(driveOrder) do
    local car = ac.getCar(index)
    if car and car.isActive and car.isAIControlled then
      local rescued = Race.updateRescueWatchdog(index,car,dt,
        helpers.teleportHome,helpers.log)
      if not rescued then
        local ok, err = pcall(Driver.update, index, car, dt)
        if not ok then
          if helpers.log then helpers.log("DRIVER_ERROR id=%d err=%s", index, tostring(err)) end
          if type(Driver.releaseCar)=="function" then
            pcall(Driver.releaseCar,index)
          end
          if helpers.releaseCar then helpers.releaseCar(index) end
        end
      end
    end
  end
  return true
end

function Race.getTrackAnalysis()
  return runtime.trackAnalysis
end

function Race.getRouteHint(index)
  local carState = runtime.p[index]
  if not carState then return nil, false end
  return carState.segIdx, carState.routeLocked == true
end

function Race.removeCar(index)
  if Driver and type(Driver.releaseCar)=="function" then
    pcall(Driver.releaseCar,index)
  end
  runtime.p[index] = nil
end

function Race.getCarVisualState(index)
  local carState = runtime.p[index]
  if not carState then return nil end
  return {overtakeSide = safeNumber(carState.overtakeSide)}
end

function Race.hasCarState(index)
  return runtime.p[index] ~= nil
end

function Race.clearPlayerTelemetry()
  runtime.playerTelemetry = nil
end

function Race.clearDiagnostics()
  runtime.playerTelemetry = nil
  for _, carState in pairs(runtime.p) do
    carState.dynTraceTimer = nil
    carState.steerDiagTimer = nil
    carState.steerEventCooldown = nil
  end
end

function Race.telemetryLineFor(index, car, allowPlayerTelemetry)
  if not Driver or type(Driver.telemetryLine) ~= "function" then return nil end
  local carState = runtime.p[index]
  if not carState and index == 0 and allowPlayerTelemetry == true then
    carState = runtime.playerTelemetry
  end
  if not carState then return nil end
  return Driver.telemetryLine(index, car, carState)
end

function Race.isReady()
  return initialized and Driver ~= nil
end

function Race.observePlayer(...)
  if not Race.isReady() or type(Driver.observePlayer) ~= "function" then return end
  return Driver.observePlayer(...)
end

return Race
