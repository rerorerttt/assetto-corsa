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
  runtime.spawnHints[index] = {
    segment = segment,
    parameter = parameter,
    cooldown = safe(cooldown)
  }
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
    runtime.rescueWatch = runtime.rescueWatch or {}
    runtime.rescueWatch[index] = nil
    return false
  end
  runtime.rescueWatch = runtime.rescueWatch or {}
  local watch = runtime.rescueWatch[index]
  if not watch then
    watch = {
      x = safe(car.position and car.position.x),
      z = safe(car.position and car.position.z),
      sampleTime = 0,
      stuckTime = 0,
      rolloverTime = 0,
      retry = 0
    }
    runtime.rescueWatch[index] = watch
  end
  watch.retry = math.max(0, safe(watch.retry) - dt)
  local speed = math.abs(safe(car.speedMs))
  if car.up and safe(car.up.y, 1) < 0.45 then
    watch.rolloverTime = watch.rolloverTime + dt
  else
    watch.rolloverTime = 0
  end
  watch.sampleTime = watch.sampleTime + dt
  if watch.sampleTime >= 1.0 then
    local dx = safe(car.position and car.position.x) - watch.x
    local dz = safe(car.position and car.position.z) - watch.z
    local moved = math.sqrt(dx * dx + dz * dz)
    local p = runtime.p[index]
    if speed < 1.5 and safe(car.gas) > 0.55 and moved < 0.6 and
        not (p and p.trafficReason == "FOLLOW" and safe(p.trafficGap) < 12) then
      watch.stuckTime = watch.stuckTime + watch.sampleTime
    else
      watch.stuckTime = 0
    end
    watch.x = safe(car.position and car.position.x)
    watch.z = safe(car.position and car.position.z)
    watch.sampleTime = 0
  end
  local offTrack = safe(runtime.p[index] and runtime.p[index].offTrackT)
  local reason = watch.rolloverTime >= 8 and "ROLLOVER" or
    (offTrack >= 10 and "OFFTRACK" or
    (watch.stuckTime >= 10 and "STUCK" or nil))
  if reason and watch.retry <= 0 and teleportHome then
    local ok, moved = pcall(teleportHome, index, car)
    if ok and moved then
      runtime.p[index] = nil
      runtime.rescueWatch[index] = {
        x = safe(car.position and car.position.x),
        z = safe(car.position and car.position.z),
        sampleTime = 0, stuckTime = 0, rolloverTime = 0, retry = 4
      }
      log(helpers, "RACE_RECOVERY id=%d reason=%s", index, reason)
      return true
    end
    watch.retry = 2.0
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
