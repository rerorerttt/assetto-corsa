-- RoutePilot/race_controller.lua
-- Clean Race-mode lifecycle. Drift and Armageddon never call this controller.

local okDriver, Driver = pcall(require, "race_driver")
if not okDriver or type(Driver) ~= "table" or
    type(Driver.update) ~= "function" then
  Driver = nil
end

local Race = {}
local runtime = {
  p = {},
  playerTelemetry = nil,
  spawnHints = {},
  rescueWatch = {},
  nodes = {},
  boundsRecorded = false,
  loopRoute = true,
  followGap = 8.0,
  logsEnabled = true,
  steeringDiagnostics = false
}
local initialized = false

local function safe(value, fallback)
  if type(value) ~= "number" or value ~= value or
      value == math.huge or value == -math.huge then
    return fallback or 0
  end
  return value
end

local function applyContext(context)
  context = context or {}
  local nodes = context.nodes or {}
  local nextBoundsRecorded = context.boundsRecorded == true
  local changed = runtime.nodes ~= nodes or
    runtime.loopRoute ~= (context.loopRoute == true) or
    runtime.boundsRecorded ~= nextBoundsRecorded
  runtime.nodes = nodes
  runtime.loopRoute = context.loopRoute == true
  runtime.boundsRecorded = nextBoundsRecorded
  runtime.followGap = safe(context.followGap, runtime.followGap)
  runtime.logsEnabled = context.logsEnabled == true
  runtime.steeringDiagnostics = context.steeringDiagnostics == true
  if changed then Race.invalidateRoute() end
end

local function log(helpers, format, ...)
  if helpers and type(helpers.log) == "function" then
    pcall(helpers.log, format, ...)
  end
end

function Race.start(config, context, helpers)
  if not Driver then return false, "RACE_DRIVER_UNAVAILABLE" end
  if initialized then Race.stop() end
  runtime.p = {}
  runtime.playerTelemetry = nil
  runtime.spawnHints = {}
  runtime.rescueWatch = {}
  runtime.trafficObservers = {}
  runtime.trafficEntries = {}
  runtime.routeGeometry = nil
  runtime.routeLength = nil
  applyContext(context)
  if runtime.boundsRecorded ~= true then
    initialized = false
    return false, "RACE_RECORDED_BOUNDARIES_REQUIRED"
  end
  local ok, result, setupReason = pcall(Driver.setup,
    config or {}, runtime, helpers or {})
  if not ok then
    initialized = false
    return false, tostring(result)
  end
  if result == false then
    initialized = false
    return false, tostring(setupReason or "RACE_DRIVER_SETUP_REJECTED")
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
  runtime.routeGeometry = nil
  runtime.routeLength = nil
  runtime.playerTelemetry = nil
  runtime.spawnHints = {}
  runtime.rescueWatch = {}
  runtime.trafficObservers = {}
  runtime.trafficEntries = {}
  for _, p in pairs(runtime.p) do
    p.routeLocked = false
    p.routeProgress = nil
    p.lastProjection = nil
  end
end

function Race.resetCars()
  if Driver and type(Driver.releaseAll) == "function" then
    pcall(Driver.releaseAll)
  end
  runtime.p = {}
  runtime.playerTelemetry = nil
  runtime.spawnHints = {}
  runtime.rescueWatch = {}
  runtime.trafficObservers = {}
  runtime.trafficEntries = {}
end

function Race.onTeleport(index, segment, parameter, cooldown)
  runtime.p[index] = nil
  if type(segment) == "number" and type(parameter) == "number" then
    runtime.spawnHints[index] = {segment = segment, parameter = parameter}
  else
    runtime.spawnHints[index] = nil
  end
  if safe(cooldown) > 0 then
    runtime.rescueWatch[index] = {cooldown = safe(cooldown)}
  else
    runtime.rescueWatch[index] = nil
  end
end

function Race.stop(releaseCar)
  if releaseCar then
    for index in pairs(runtime.p) do pcall(releaseCar, index) end
  end
  if Driver and type(Driver.releaseAll) == "function" then
    pcall(Driver.releaseAll)
  end
  runtime.p = {}
  runtime.playerTelemetry = nil
  runtime.spawnHints = {}
  runtime.rescueWatch = {}
  runtime.trafficObservers = {}
  runtime.trafficEntries = {}
  runtime.routeGeometry = nil
  runtime.routeLength = nil
  initialized = false
end

function Race.releaseAll(releaseCar)
  if releaseCar then
    for index in pairs(runtime.p) do pcall(releaseCar, index) end
  end
  if Driver and type(Driver.releaseAll) == "function" then
    pcall(Driver.releaseAll)
  end
  runtime.p = {}
  runtime.playerTelemetry = nil
  runtime.rescueWatch = {}
  runtime.trafficObservers = {}
  runtime.trafficEntries = {}
end

local function updateRescue(index, car, dt, teleportHome, helpers)
  if not car or not car.isActive or not car.isAIControlled then
    runtime.rescueWatch[index] = nil
    return false
  end

  local watch = runtime.rescueWatch[index]
  if not watch then
    watch = {
      rolloverTime = 0,
      gasStallTime = 0,
      progressX = safe(car.position and car.position.x),
      progressZ = safe(car.position and car.position.z),
      progressCheckTime = 0,
      cooldown = 0,
      retryTime = 0
    }
    runtime.rescueWatch[index] = watch
  end

  watch.cooldown = math.max(0, safe(watch.cooldown) - math.max(0, safe(dt)))
  if watch.cooldown > 0 then
    watch.progressX = safe(car.position and car.position.x)
    watch.progressZ = safe(car.position and car.position.z)
    watch.gasStallTime = 0
    watch.rolloverTime = 0
    watch.progressCheckTime = 0
    return false
  end

  local upY = car.up and safe(car.up.y, 1) or 1
  if upY < 0.55 then
    watch.rolloverTime = safe(watch.rolloverTime) + dt
  else
    watch.rolloverTime = 0
  end

  local gas = safe(car.gas)
  local speed = math.abs(safe(car.speedMs))
  watch.progressCheckTime = safe(watch.progressCheckTime) + dt
  if watch.progressCheckTime >= 1.0 then
    local x = safe(car.position and car.position.x)
    local z = safe(car.position and car.position.z)
    local dx = x - safe(watch.progressX, x)
    local dz = z - safe(watch.progressZ, z)
    local progress = math.sqrt(dx * dx + dz * dz)
    local p = runtime.p[index]
    local trafficWaiting = p and (
      safe(p.emergencyBlockedT) > 0 or
      p.trafficAction == "EMERGENCY_WAIT" or
      (p.trafficReason == "FOLLOW" and safe(p.trafficGap, math.huge) < 12.0)
    )
    if not trafficWaiting and gas >= 0.55 and progress < 0.5 then
      watch.gasStallTime = safe(watch.gasStallTime) + watch.progressCheckTime
    else
      watch.gasStallTime = 0
    end
    watch.progressX = x
    watch.progressZ = z
    watch.progressCheckTime = 0
  end

  local p = runtime.p[index]
  local offTrackTime = safe(p and p.offTrackT)
  local reason = nil
  if watch.rolloverTime >= 10.0 then
    reason = "rollover_10s"
  elseif offTrackTime >= 10.0 then
    reason = "offtrack_10s"
  elseif watch.gasStallTime >= 10.0 then
    reason = "gas_no_progress_10s"
  end

  watch.retryTime = math.max(0, safe(watch.retryTime) - math.max(0, safe(dt)))
  if reason and watch.retryTime <= 0 and teleportHome then
    local ok, rescued = pcall(teleportHome, index, car)
    log(helpers,
      "RESCUE_WATCHDOG id=%d reason=%s success=%s rollover=%.1f offtrack=%.1f gas_stall=%.1f speed=%.2f gas=%.2f",
      index, reason, tostring(ok and rescued == true),
      safe(watch.rolloverTime), offTrackTime, safe(watch.gasStallTime),
      speed, gas)
    if ok and rescued then
      runtime.p[index] = nil
      runtime.rescueWatch[index] = {cooldown = 3.0}
      return true
    end
    watch.retryTime = 2.0
  end
  return false
end

function Race.updateAll(sim, dt, helpers)
  if not Race.isReady() or not sim then return false end
  helpers = helpers or {}
  local order = {}
  for index = 0, sim.carsCount - 1 do
    local car = ac.getCar(index)
    local active = car and car.isActive and car.isAIControlled
    if index == 0 then active = active and helpers.playerAI == true end
    if active then
      order[#order + 1] = index
    elseif runtime.p[index] then
      if Driver.releaseCar then pcall(Driver.releaseCar, index) end
      if helpers.releaseCar then pcall(helpers.releaseCar, index) end
      runtime.p[index] = nil
    end
  end

  local prepared, prepareError = pcall(Driver.prepareTraffic, sim, order, dt)
  if not prepared then
    log(helpers, "RACE_TRAFFIC_PLAN_ERROR err=%s", tostring(prepareError))
    for _, index in ipairs(order) do
      local p = runtime.p[index]
      if p then p.safetySpeed = 0 end
    end
  end

  table.sort(order, function(a, b)
    local pa, pb = runtime.p[a], runtime.p[b]
    local sa, sb = pa and pa.routeProgress, pb and pb.routeProgress
    if sa ~= nil and sb ~= nil and sa ~= sb then return sa < sb end
    if sa ~= nil and sb == nil then return true end
    if sa == nil and sb ~= nil then return false end
    return a < b
  end)

  for _, index in ipairs(order) do
    local car = ac.getCar(index)
    if car and car.isActive and car.isAIControlled then
      local rescued = updateRescue(index, car, dt,
        helpers.teleportHome, helpers)
      if not rescued then
        local ok, err = pcall(Driver.update, index, car, dt)
        if not ok then
          log(helpers, "RACE_CONTROL_ERROR id=%d err=%s", index, tostring(err))
          local controlOK, controls = pcall(ac.overrideCarControls, index)
          if controlOK and controls then
            controls.combineAxis = false
            controls.steer = 0
            controls.gas = 0
            controls.brake = 1
            controls.handbrake = 0
          end
        end
      end
    end
  end
  return true
end

function Race.getRouteHint(index)
  local p = runtime.p[index]
  if not p then return nil, false end
  return p.segIdx, p.routeLocked == true
end

function Race.removeCar(index)
  if Driver and Driver.releaseCar then pcall(Driver.releaseCar, index) end
  runtime.p[index] = nil
  runtime.spawnHints[index] = nil
  if runtime.rescueWatch then runtime.rescueWatch[index] = nil end
  if runtime.trafficObservers then runtime.trafficObservers[index] = nil end
  if runtime.trafficEntries then runtime.trafficEntries[index] = nil end
end

function Race.getCarVisualState(index)
  local p = runtime.p[index]
  if not p then return nil end
  return {overtakeSide = safe(p.overtakeSide)}
end

function Race.hasCarState(index)
  return runtime.p[index] ~= nil
end

function Race.clearPlayerTelemetry()
  runtime.playerTelemetry = nil
end

function Race.clearDiagnostics()
  runtime.playerTelemetry = nil
end

function Race.telemetryLineFor(index, car, allowPlayerTelemetry)
  if not Driver or type(Driver.telemetryLine) ~= "function" then return nil end
  local p = runtime.p[index]
  if not p and index == 0 and allowPlayerTelemetry == true then
    p = runtime.playerTelemetry
  end
  if not p then return nil end
  return Driver.telemetryLine(index, car, p)
end

function Race.isReady()
  return initialized and Driver ~= nil
end

function Race.observePlayer(...)
  if Race.isReady() and type(Driver.observePlayer) == "function" then
    return Driver.observePlayer(...)
  end
end

return Race
