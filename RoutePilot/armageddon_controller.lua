-- RoutePilot/armageddon_controller.lua
-- Fully isolated Armageddon mode: pursuit attacks, collision health, death and respawn.
-- CSP APIs used here are defined in the repository's bundled Lua SDK.

local Armageddon = {}

local MAX_HEALTH = 5
local HIT_COOLDOWN = 0.78
local MIN_IMPACT_SPEED = 1.35
local MIN_COLLISION_DEPTH = 0.007
local PLAYER_STOP_WAIT = 4.0
local BOT_STOP_WAIT = 1.35
local PLAYER_PROTECTION_TIME = 5.5
local TARGET_REFRESH_TIME = 3.2
local ATTACK_SPEED_MIN = 30.0
local ATTACK_SPEED_MAX = 56.0

local defaults = { x = -1, y = -1 }
local hudStorage = defaults
if ac.storage then
  local ok, value = pcall(ac.storage, defaults, "RoutePilot.ArmageddonHUD")
  if ok and type(value) == "table" then hudStorage = value end
end

local runtime = {
  active = false,
  cars = {},
  player = { hits = 0, health = MAX_HEALTH, phase = "active", wait = 0 },
  time = 0,
  playerProtection = 0,
  pairHitTimes = {},
  originalAggression = {},
  aiOrder = {},
  routeMetrics = nil,
  helpers = nil,
  collisionHook = nil,
  nameTagHook = nil,
  hudHook = nil,
  hudFinaleHook = nil,
  renderHook = nil,
  hudX = nil,
  hudY = nil
}

local function clamp(v, lo, hi)
  return math.max(lo, math.min(hi, v))
end

local function safe(v, fallback)
  if type(v) ~= "number" or v ~= v or v == math.huge or v == -math.huge then
    return fallback or 0
  end
  return v
end

local function normalize2(x, z)
  local length = math.sqrt(x * x + z * z)
  if length < 0.00001 then return 0, 1 end
  return x / length, z / length
end

local function signedAngle(ax, az, bx, bz)
  local dot = clamp(ax * bx + az * bz, -1, 1)
  return math.atan2(ax * bz - az * bx, dot)
end

local function distance2(a, b)
  local dx = a.x - b.x
  local dz = a.z - b.z
  return math.sqrt(dx * dx + dz * dz)
end

local function logEvent(format, ...)
  local h = runtime.helpers
  if h and type(h.log) == "function" then
    pcall(h.log, format, ...)
  end
end

local function setControls(carIndex, steer, gas, brake, handbrake)
  if type(ac.overrideCarControls) ~= "function" then return false end
  local ok, controls = pcall(ac.overrideCarControls, carIndex)
  if not ok or not controls then return false end
  controls.combineAxis = false
  controls.steer = clamp(safe(steer), -1, 1)
  controls.gas = clamp(safe(gas), 0, 1)
  controls.brake = clamp(safe(brake), 0, 1)
  controls.handbrake = clamp(safe(handbrake), 0, 1)
  return true
end

local function releaseControls(carIndex)
  if type(ac.overrideCarControls) ~= "function" then return end
  local ok, controls = pcall(ac.overrideCarControls, carIndex)
  if not ok or not controls then return end
  -- math.huge is the SDK-documented way to preserve the original steering input.
  controls.combineAxis = true
  controls.steer = math.huge
  controls.gas = 0
  controls.brake = 0
  controls.handbrake = 0
end

local function isAliveBot(carIndex)
  local carState = runtime.cars[carIndex]
  return carState ~= nil and carState.health > 0 and carState.phase == "active"
end

local function targetIsAvailable(index)
  if index == 0 then
    return runtime.player.health > 0 and runtime.player.phase == "active"
      and runtime.playerProtection <= 0
  end
  return isAliveBot(index)
end

local function newBotState(carIndex, car)
  local ordinal = #runtime.aiOrder + 1
  local roleIndex = (ordinal - 1) % 4
  local role = "ram"
  if roleIndex == 1 then role = "flank_left"
  elseif roleIndex == 2 then role = "flank_right"
  elseif roleIndex == 3 then role = "brake_check" end

  runtime.cars[carIndex] = {
    hits = 0,
    health = MAX_HEALTH,
    phase = "active",
    wait = 0,
    steer = 0,
    targetIndex = nil,
    targetRefresh = 0,
    role = role,
    brakeHold = 0,
    retireTimer = 0,
    stuckTime = 0,
    offRouteTime = 0,
    routeCheckTimer = 0,
    lastX = car and car.position and car.position.x or nil,
    lastZ = car and car.position and car.position.z or nil,
    ordinal = ordinal
  }
  runtime.aiOrder[#runtime.aiOrder + 1] = carIndex
  if car and type(car.aiAggression) == "number" then
    runtime.originalAggression[carIndex] = car.aiAggression
  end
  if physics and physics.setAIAggression then
    pcall(physics.setAIAggression, carIndex, 0.95)
  end
end

local function damageCar(carIndex, sourceIndex)
  if carIndex == 0 then
    local player = runtime.player
    if player.phase ~= "active" or player.health <= 0 then return end
    player.hits = math.min(MAX_HEALTH, player.hits + 1)
    player.health = math.max(0, MAX_HEALTH - player.hits)
    logEvent("ARMAGEDDON_HIT target=PLAYER source=%d hits=%d health=%d",
      sourceIndex, player.hits, player.health)
    if player.health <= 0 then
      player.phase = "stopping"
      player.wait = 0
      runtime.playerProtection = 0
      logEvent("ARMAGEDDON_DEATH target=PLAYER")
    end
    return
  end

  local carState = runtime.cars[carIndex]
  if not carState or carState.phase ~= "active" or carState.health <= 0 then return end
  carState.hits = math.min(MAX_HEALTH, carState.hits + 1)
  carState.health = math.max(0, MAX_HEALTH - carState.hits)
  logEvent("ARMAGEDDON_HIT target=%d source=%d hits=%d health=%d",
    carIndex, sourceIndex, carState.hits, carState.health)
  if carState.health <= 0 then
    carState.phase = "stopping"
    carState.wait = 0
    carState.brakeHold = 0
    logEvent("ARMAGEDDON_DEATH target=%d", carIndex)
  end
end

local function collisionCallback(carIndex)
  if not runtime.active then return end
  local hitCar = ac.getCar(carIndex)
  if not hitCar or not hitCar.isActive then return end

  local otherIndex = nil
  local collidedWith = safe(hitCar.collidedWith, -1)
  if collidedWith >= 1 then otherIndex = math.floor(collidedWith - 1) end

  local sim = ac.getSim()
  if otherIndex == nil and sim then
    for i = 0, sim.carsCount - 1 do
      if i ~= carIndex then
        local candidate = ac.getCar(i)
        if candidate and safe(candidate.collidedWith, -1) == carIndex + 1 then
          otherIndex = i
          break
        end
      end
    end
  end

  if otherIndex == nil or otherIndex == carIndex then return end
  if carIndex ~= 0 and not runtime.cars[carIndex] then return end
  if otherIndex ~= 0 and not runtime.cars[otherIndex] then return end

  local otherCar = ac.getCar(otherIndex)
  if not otherCar or not otherCar.isActive then return end

  local av = hitCar.velocity
  local bv = otherCar.velocity
  local dvx = safe(av and av.x) - safe(bv and bv.x)
  local dvz = safe(av and av.z) - safe(bv and bv.z)
  local relativeImpact = math.sqrt(dvx * dvx + dvz * dvz)
  local depth = math.max(safe(hitCar.collisionDepth), safe(otherCar.collisionDepth))
  if relativeImpact < MIN_IMPACT_SPEED and depth < MIN_COLLISION_DEPTH then return end

  local low = math.min(carIndex, otherIndex)
  local high = math.max(carIndex, otherIndex)
  local key = tostring(low) .. ":" .. tostring(high)
  local lastHit = runtime.pairHitTimes[key]
  if lastHit and runtime.time - lastHit < HIT_COOLDOWN then return end
  runtime.pairHitTimes[key] = runtime.time

  -- A car-to-car impact damages both participants; track/wall impacts are ignored.
  damageCar(carIndex, otherIndex)
  damageCar(otherIndex, carIndex)
end

local function normalize3(x, y, z)
  local length = math.sqrt(x * x + y * y + z * z)
  if length < 0.00001 then return vec3(0, 0, 1) end
  return vec3(x / length, y / length, z / length)
end

local function drawWorldHealthBar(car, health, carIndex, sim, isPlayer)
  if not car or not car.isActive or not car.position or not health then return end
  if type(render.rectangle) ~= "function" then return end

  local boxHeight = safe(car.aabbSize and car.aabbSize.y, 1.4)
  local boxCenterY = safe(car.aabbCenter and car.aabbCenter.y)
  local roofHeight = boxCenterY + boxHeight * 0.5 + (isPlayer and 0.72 or 0.48)
  local anchor = vec3(
    car.position.x,
    car.position.y + roofHeight,
    car.position.z)

  local camera = sim.cameraPosition
  if not camera then return end
  local facing = normalize3(
    camera.x - anchor.x,
    camera.y - anchor.y,
    camera.z - anchor.z)

  local cameraSide = sim.cameraSide or vec3(1, 0, 0)
  local side = normalize3(cameraSide.x, 0, cameraSide.z)
  local width = isPlayer and 1.85 or 1.6
  local height = isPlayer and 0.17 or 0.145
  local ratio = clamp(safe(health.health) / MAX_HEALTH, 0, 1)

  -- World-space billboards are drawn from the render callback, not an app window.
  -- They remain visible when the RoutePilot window is collapsed or hidden.
  render.rectangle(anchor, facing, width, height,
    rgbm(0.012, 0.015, 0.02, 0.88), true)

  if ratio > 0 then
    local fillWidth = width * ratio
    local fillCenter = anchor
      + side * (-(width - fillWidth) * 0.5)
      + facing * 0.012
    render.rectangle(fillCenter, facing, fillWidth, height * 0.62,
      isPlayer and rgbm(1, 0.045, 0.025, 1) or rgbm(0.94, 0.035, 0.025, 1), true)
  end

  -- Small in-world counter keeps a zero-health opponent distinguishable.
  if type(render.debugText) == "function" then
    local labelPosition = anchor + sim.cameraUp * (height * 1.35) + facing * 0.018
    local label = isPlayer
      and string.format("PLAYER  %d/%d", health.health, MAX_HEALTH)
      or string.format("BOT %02d  %d/%d", carIndex, health.health, MAX_HEALTH)
    pcall(render.debugText, labelPosition, label, rgbm(1, 1, 1, 1), 0.42,
      render.FontAlign and render.FontAlign.Center or nil)
  end
end

local function drawWorldHealthBars()
  if not runtime.active or not render then return end
  local sim = ac.getSim()
  if not sim then return end

  local ok = pcall(function()
    local playerCar = ac.getCar(0)
    if playerCar and runtime.player then
      drawWorldHealthBar(playerCar, runtime.player, 0, sim, true)
    end

    for carIndex, health in pairs(runtime.cars) do
      local car = ac.getCar(carIndex)
      if health and car and car.isAIControlled then
        drawWorldHealthBar(car, health, carIndex, sim, false)
      end
    end
  end)

  if not ok then
    -- Rendering errors must not interrupt combat or vehicle control.
    return
  end
end

local function drawDeathBanner(screen)
  if runtime.player.phase == "active" then return end

  local centerY = screen.y * 0.43
  local bannerWidth = math.min(screen.x - 24, 620)
  local left = (screen.x - bannerWidth) * 0.5
  local top = centerY - 67

  ui.drawRectFilled(
    vec2(left, top), vec2(left + bannerWidth, top + 134),
    rgbm(0.015, 0.008, 0.012, 0.86), 8)
  ui.drawRect(
    vec2(left, top), vec2(left + bannerWidth, top + 134),
    rgbm(0.92, 0.035, 0.025, 0.98), 8, nil, 2)
  ui.dwriteDrawTextClipped(
    "СМЕРТЬ", 82,
    vec2(left + 12, top + 8), vec2(left + bannerWidth - 12, top + 99),
    ui.Alignment.Center, ui.Alignment.Center, false,
    rgbm(1, 0.035, 0.025, 1))

  local subtitle = runtime.player.phase == "stopping"
    and "ПРИНУДИТЕЛЬНАЯ ОСТАНОВКА"
    or string.format("ВОЗВРАЩЕНИЕ ЧЕРЕЗ %.1f СЕК.", safe(runtime.player.wait))
  ui.dwriteDrawTextClipped(
    subtitle, 15,
    vec2(left + 12, top + 99), vec2(left + bannerWidth - 12, top + 128),
    ui.Alignment.Center, ui.Alignment.Center, false,
    rgbm(1, 0.88, 0.88, 1))
end

local drawPlayerHUD

local function drawArmageddonScreenOverlay()
  if not runtime.active then return end
  local uiState = ac.getUI()
  local screen = uiState and uiState.windowSize or vec2(1920, 1080)
  local ok = pcall(function()
    ui.beginTransparentWindow("RoutePilotArmageddonScreenOverlay",
      vec2(0, 0), screen, true, false)
    ui.bringWindowToFront()

    -- Darken the entire game view while the player is in the death sequence.
    if runtime.player.phase ~= "active" then
      ui.drawRectFilled(vec2(0, 0), screen, rgbm(0, 0, 0, 0.52))
    end

    drawDeathBanner(screen)
    ui.endTransparentWindow()
  end)
  if not ok then
    -- Overlay failures must never interrupt the combat/control update.
    pcall(ui.endTransparentWindow)
  end

  -- Draw our compact health widget only after AC and app UI has finished.
  if drawPlayerHUD then drawPlayerHUD(screen) end
end

drawPlayerHUD = function(screen)
  if not runtime.active then return end

  local width, height = 226, 76
  if runtime.hudX == nil then
    runtime.hudX = safe(hudStorage.x, -1)
    if runtime.hudX < 0 then runtime.hudX = math.max(8, screen.x - width - 26) end
  end
  if runtime.hudY == nil then
    runtime.hudY = safe(hudStorage.y, -1)
    if runtime.hudY < 0 then runtime.hudY = math.max(8, screen.y * 0.43) end
  end

  runtime.hudX = clamp(runtime.hudX, 0, math.max(0, screen.x - width))
  runtime.hudY = clamp(runtime.hudY, 0, math.max(0, screen.y - height))

  local ok = pcall(function()
    ui.beginTransparentWindow("RoutePilotArmageddonHUD",
      vec2(runtime.hudX, runtime.hudY), vec2(width, height), true, true)

    ui.drawRectFilled(vec2(0, 0), vec2(width, height),
      rgbm(0.025, 0.03, 0.04, 0.82), 4)

    ui.setCursor(vec2(8, 3))
    ui.invisibleButton("##armageddon_hud_drag", vec2(width - 16, 18))
    if ui.itemActive() then
      local delta = ui.mouseDelta()
      runtime.hudX = clamp(runtime.hudX + safe(delta.x), 0, math.max(0, screen.x - width))
      runtime.hudY = clamp(runtime.hudY + safe(delta.y), 0, math.max(0, screen.y - height))
      hudStorage.x = runtime.hudX
      hudStorage.y = runtime.hudY
    end
    ui.dwriteDrawTextClipped("ARMAGEDDON  •  MOVE", 13,
      vec2(8, 3), vec2(width - 8, 20),
      ui.Alignment.Start, ui.Alignment.Center, false,
      rgbm(0.96, 0.96, 0.98, 1))

    local player = runtime.player
    local fillWidth = (width - 16) * clamp(player.health / MAX_HEALTH, 0, 1)
    ui.drawRectFilled(vec2(8, 27), vec2(width - 8, 43),
      rgbm(0.31, 0.32, 0.34, 0.98), 2)
    if fillWidth > 0 then
      ui.drawRectFilled(vec2(8, 27), vec2(8 + fillWidth, 43),
        rgbm(0.91, 0.045, 0.035, 1), 2)
    end
    ui.dwriteDrawTextClipped(
      string.format("HEALTH  %d/%d    HITS  %d/%d",
        player.health, MAX_HEALTH, player.hits, MAX_HEALTH),
      12, vec2(8, 46), vec2(width - 8, 62),
      ui.Alignment.Start, ui.Alignment.Center, false,
      rgbm(1, 1, 1, 1))

    local stateText = ""
    if player.phase == "stopping" then
      stateText = "СМЕРТЬ — ПРИНУДИТЕЛЬНАЯ ОСТАНОВКА"
    elseif player.phase == "waiting" then
      stateText = string.format("СМЕРТЬ — РЕСПАУН ЧЕРЕЗ %.1f", player.wait)
    elseif runtime.playerProtection > 0 then
      stateText = string.format("ЗАЩИТА  %.1f сек.", runtime.playerProtection)
    end
    if stateText ~= "" then
      ui.dwriteDrawTextClipped(stateText, 10,
        vec2(8, 62), vec2(width - 8, 75),
        ui.Alignment.Start, ui.Alignment.Center, false,
        rgbm(1, 0.34, 0.22, 1))
    end

    ui.endTransparentWindow()
  end)

  if not ok then
    -- Do not let a transient HUD drawing error interrupt vehicle control.
    pcall(ui.endTransparentWindow)
  end
end

local function clearPairCooldowns()
  for key, last in pairs(runtime.pairHitTimes) do
    if runtime.time - last > 12 then runtime.pairHitTimes[key] = nil end
  end
end

local function refreshBotRoster(sim, dt)
  local seen = {}
  local order = {}
  for i = 1, sim.carsCount - 1 do
    local car = ac.getCar(i)
    if car and car.isActive and car.isAIControlled then
      seen[i] = true
      if not runtime.cars[i] then newBotState(i, car) end
      order[#order + 1] = i
      if physics and physics.preventAIFromRetiring then
        local carState = runtime.cars[i]
        carState.retireTimer = safe(carState.retireTimer) + safe(dt, 0.016)
        if carState.retireTimer >= 1.5 then
          carState.retireTimer = 0
          pcall(physics.preventAIFromRetiring, i)
        end
      end
    end
  end

  for index, carState in pairs(runtime.cars) do
    if not seen[index] then
      releaseControls(index)
      runtime.cars[index] = nil
      runtime.originalAggression[index] = nil
    end
  end
  table.sort(order)
  runtime.aiOrder = order
end

local function chooseTarget(carIndex, carState, car, sim)
  local playerAvailable = targetIsAvailable(0)
  local count = #runtime.aiOrder
  local ordinal = 1
  for i = 1, count do
    if runtime.aiOrder[i] == carIndex then ordinal = i; break end
  end

  local preferPlayer = playerAvailable
  if count == 2 then
    preferPlayer = ordinal == 1
  elseif count >= 3 then
    -- Four attackers get distinct tactics against the player; every fifth bot
    -- is assigned to attack another AI so the pack also fights itself.
    preferPlayer = ((ordinal - 1) % 5) ~= 4
  end

  if preferPlayer then
    carState.targetIndex = 0
    local roleIndex = (ordinal - 1) % 4
    if roleIndex == 0 then carState.role = "ram"
    elseif roleIndex == 1 then carState.role = "flank_left"
    elseif roleIndex == 2 then carState.role = "flank_right"
    else carState.role = "brake_check" end
    carState.targetRefresh = runtime.time + TARGET_REFRESH_TIME
    return 0
  end

  local bestIndex, bestDistance = nil, math.huge
  for i = 1, count do
    local candidateIndex = runtime.aiOrder[i]
    if candidateIndex ~= carIndex and targetIsAvailable(candidateIndex) then
      local candidate = ac.getCar(candidateIndex)
      if candidate then
        local gap = distance2(car.position, candidate.position)
        if gap < bestDistance then
          bestDistance = gap
          bestIndex = candidateIndex
        end
      end
    end
  end

  if bestIndex then
    carState.targetIndex = bestIndex
    carState.role = "ram"
  elseif playerAvailable then
    carState.targetIndex = 0
    carState.role = "ram"
  else
    carState.targetIndex = nil
    carState.role = "roam"
  end
  carState.targetRefresh = runtime.time + TARGET_REFRESH_TIME
  return carState.targetIndex
end

local function respawnCandidateIsSafe(pos, carIndex, minPlayerGap)
  local helpers = runtime.helpers
  if helpers and type(helpers.spotIsClear) == "function" then
    if not helpers.spotIsClear(pos, carIndex) then return false end
  end
  if minPlayerGap and minPlayerGap > 0 then
    local player = ac.getCar(0)
    if player and player.isActive and distance2(pos, player.position) < minPlayerGap then
      return false
    end
  end
  return true
end

local function teleportToPosition(carIndex, position, direction)
  if not position or not direction then return false end
  local setter = nil
  if carIndex == 0 then
    setter = physics and physics.setCarPosition
  else
    setter = physics and physics.setAICarPosition
    if type(setter) ~= "function" then setter = physics and physics.setCarPosition end
  end
  if type(setter) ~= "function" then return false end

  local safePosition = vec3(position.x, position.y + 0.18, position.z)
  local facing = vec3(-direction.x, 0, -direction.z)
  local ok = pcall(setter, carIndex, safePosition, facing)
  if not ok then return false end
  if physics and physics.setCarVelocity then
    pcall(physics.setCarVelocity, carIndex, vec3(0, 0, 0))
  end
  return true
end

local function tryRespawnOnRoute(carIndex, car)
  local metrics = runtime.routeMetrics
  local helpers = runtime.helpers
  if not metrics or not helpers or type(helpers.sampleSpawnRoute) ~= "function" or
      type(helpers.findRouteDistanceAtPosition) ~= "function" then
    return false
  end

  local baseCar = carIndex == 0 and car or car
  local baseDistance, routeError =
    helpers.findRouteDistanceAtPosition(baseCar.position, metrics, baseCar.look)
  if baseDistance == nil or safe(routeError, 999) > 60 then
    local player = ac.getCar(0)
    if not player then return false end
    baseDistance, routeError =
      helpers.findRouteDistanceAtPosition(player.position, metrics, player.look)
  end
  if baseDistance == nil then return false end

  local gaps = { 55, 75, 95, 120, 150, 185, 225, 270 }
  local directions = { 1, -1 }
  for _, sign in ipairs(directions) do
    for _, gap in ipairs(gaps) do
      local position, direction = helpers.sampleSpawnRoute(metrics, baseDistance + sign * gap)
      if position and direction and respawnCandidateIsSafe(position, carIndex,
          carIndex == 0 and 0 or 26) then
        if teleportToPosition(carIndex, position, direction) then return true end
      end
    end
  end
  return false
end

local function tryRespawnFallback(carIndex, car)
  local anchor = carIndex == 0 and car or ac.getCar(0)
  if not anchor or not anchor.position or not anchor.look then return false end

  local fx, fz = normalize2(anchor.look.x, anchor.look.z)
  local rx, rz = fz, -fx
  local baseDistance = 60 + (carIndex % 5) * 9
  for attempt = 0, 14 do
    local distance = baseDistance + attempt * 9
    local side = ((attempt % 3) - 1) * 5.0
    local pos = vec3(
      anchor.position.x + fx * distance + rx * side,
      anchor.position.y + 0.18,
      anchor.position.z + fz * distance + rz * side)
    if respawnCandidateIsSafe(pos, carIndex, carIndex == 0 and 0 or 26) then
      if teleportToPosition(carIndex, pos, vec3(fx, 0, fz)) then return true end
    end
  end
  return false
end

local function respawnCar(carIndex, car)
  if tryRespawnOnRoute(carIndex, car) or tryRespawnFallback(carIndex, car) then
    return true
  end
  return false
end

local function resetBotAfterRespawn(carIndex, carState)
  carState.hits = 0
  carState.health = MAX_HEALTH
  carState.phase = "active"
  carState.wait = 0
  carState.steer = 0
  carState.targetIndex = nil
  carState.targetRefresh = 0
  carState.brakeHold = 0
  carState.retireTimer = 0
  if physics and physics.setAIAggression then
    pcall(physics.setAIAggression, carIndex, 0.95)
  end
  logEvent("ARMAGEDDON_RESPAWN car=%d health=%d", carIndex, MAX_HEALTH)
end

local function updateDeathState(carIndex, car, carState, dt, isPlayer)
  if carState.phase == "active" then return false end

  if carState.phase == "stopping" then
    setControls(carIndex, 0, 0, 1, 1)
    if safe(car.speedMs) <= 0.65 then
      carState.phase = "waiting"
      carState.wait = isPlayer and PLAYER_STOP_WAIT or BOT_STOP_WAIT
      logEvent("ARMAGEDDON_STOPPED car=%d wait=%.1f", carIndex, carState.wait)
    end
    return true
  end

  if carState.phase == "waiting" then
    setControls(carIndex, 0, 0, 1, 1)
    carState.wait = math.max(0, safe(carState.wait) - dt)
    if carState.wait <= 0 then
      if respawnCar(carIndex, car) then
        if isPlayer then
          carState.hits = 0
          carState.health = MAX_HEALTH
          carState.phase = "active"
          carState.wait = 0
          runtime.playerProtection = PLAYER_PROTECTION_TIME
          releaseControls(0)
          logEvent("ARMAGEDDON_RESPAWN car=PLAYER protection=%.1f", PLAYER_PROTECTION_TIME)
        else
          resetBotAfterRespawn(carIndex, carState)
        end
      else
        carState.wait = 0.5
      end
    end
    return true
  end

  return true
end

local function recoverBotIfNeeded(carIndex, car, carState, dt)
  local position = car.position
  if not position then return false end

  local previousX, previousZ = carState.lastX, carState.lastZ
  local moved = math.huge
  if previousX ~= nil and previousZ ~= nil then
    local dx, dz = position.x - previousX, position.z - previousZ
    moved = math.sqrt(dx * dx + dz * dz)
  end
  carState.lastX, carState.lastZ = position.x, position.z

  local intentionallyBraking = carState.role == "brake_check" and
    safe(carState.brakeHold) > 0
  if not intentionallyBraking and safe(car.speedMs) < 2.0 and
      safe(car.gas) > 0.35 and moved < 0.18 then
    carState.stuckTime = safe(carState.stuckTime) + dt
  else
    carState.stuckTime = 0
  end

  local helpers = runtime.helpers
  local metrics = runtime.routeMetrics
  carState.routeCheckTimer = safe(carState.routeCheckTimer) - dt
  if metrics and helpers and type(helpers.findRouteDistanceAtPosition) == "function" and
      carState.routeCheckTimer <= 0 then
    carState.routeCheckTimer = 0.55
    local _, routeError = helpers.findRouteDistanceAtPosition(position, metrics, car.look)
    if safe(routeError, 999) > 36 then
      carState.offRouteTime = safe(carState.offRouteTime) + 0.55
    else
      carState.offRouteTime = 0
    end
  end

  if carState.stuckTime >= 4.5 or carState.offRouteTime >= 7.0 then
    local recoveryReason = carState.stuckTime >= 4.5 and "STUCK" or "OFF_ROUTE"
    if respawnCar(carIndex, car) then
      carState.stuckTime = 0
      carState.offRouteTime = 0
      carState.routeCheckTimer = 0.55
      carState.lastX = nil
      carState.lastZ = nil
      carState.targetIndex = nil
      carState.targetRefresh = 0
      carState.steer = 0
      logEvent("ARMAGEDDON_RECOVERY car=%d reason=%s health=%d",
        carIndex, recoveryReason, carState.health)
      return true
    end
    carState.stuckTime = math.min(carState.stuckTime, 3.0)
    carState.offRouteTime = math.min(carState.offRouteTime, 5.0)
  end
  return false
end

local function calculateAttackAim(car, target, carState)
  local speed = math.max(0, safe(car.speedMs))
  local separation = distance2(car.position, target.position)
  local predictionTime = clamp(separation / math.max(17, speed), 0.25, 1.15)
  local velocity = target.velocity
  local px = target.position.x + safe(velocity and velocity.x) * predictionTime
  local pz = target.position.z + safe(velocity and velocity.z) * predictionTime

  local targetFx, targetFz = normalize2(target.look.x, target.look.z)
  local targetRx, targetRz = targetFz, -targetFx

  if carState.role == "flank_left" then
    px = px - targetRx * 2.6 + targetFx * 1.4
    pz = pz - targetRz * 2.6 + targetFz * 1.4
  elseif carState.role == "flank_right" then
    px = px + targetRx * 2.6 + targetFx * 1.4
    pz = pz + targetRz * 2.6 + targetFz * 1.4
  elseif carState.role == "brake_check" then
    px = px + targetFx * 11.5
    pz = pz + targetFz * 11.5
  end

  return px, pz, separation
end

local function updateAttacker(carIndex, car, carState, sim, dt)
  if carState.targetIndex == nil or runtime.time >= safe(carState.targetRefresh) or
      not targetIsAvailable(carState.targetIndex) then
    chooseTarget(carIndex, carState, car, sim)
  end

  local targetIndex = carState.targetIndex
  local target = targetIndex ~= nil and ac.getCar(targetIndex) or nil
  if not target or not target.isActive then
    targetIndex = chooseTarget(carIndex, carState, car, sim)
    target = targetIndex ~= nil and ac.getCar(targetIndex) or nil
  end

  if not target then
    -- Keep moving through the session instead of parking while the player is protected.
    local fx, fz = normalize2(car.look.x, car.look.z)
    setControls(carIndex, 0, 0.72, 0, 0)
    carState.steer = 0
    return
  end

  local aimX, aimZ, targetSeparation = calculateAttackAim(car, target, carState)
  local dx = aimX - car.position.x
  local dz = aimZ - car.position.z
  local targetDistance = math.sqrt(dx * dx + dz * dz)
  if targetDistance < 0.5 then targetDistance = 0.5 end

  local fx, fz = normalize2(car.look.x, car.look.z)
  local alpha = signedAngle(fx, fz, dx / targetDistance, dz / targetDistance)
  local curvature = 2 * math.sin(alpha) / math.max(4.5, targetDistance)
  local steerTarget = clamp(curvature * 4.8 + alpha * 0.055, -1, 1)
  local steerMix = clamp(dt * 5.5, 0, 1)
  carState.steer = safe(carState.steer) + (steerTarget - safe(carState.steer)) * steerMix

  if carState.role == "brake_check" and targetIndex == 0 then
    if targetDistance < 7.0 and carState.brakeHold <= 0 then
      carState.brakeHold = 1.45
    end
    if carState.brakeHold > 0 then
      carState.brakeHold = math.max(0, carState.brakeHold - dt)
      setControls(carIndex, carState.steer, 0, 1, 0.28)
      return
    end
  end

  local targetSpeed = clamp(safe(target.speedMs) + 15.0, ATTACK_SPEED_MIN, ATTACK_SPEED_MAX)
  if targetDistance > 38 then targetSpeed = math.min(ATTACK_SPEED_MAX, targetSpeed + 4) end
  if math.abs(alpha) > 1.65 then targetSpeed = math.min(targetSpeed, 23.0) end
  if math.abs(alpha) > 2.25 then targetSpeed = math.min(targetSpeed, 15.0) end

  local speed = math.max(0, safe(car.speedMs))
  local error = targetSpeed - speed
  local gas, brake
  if error >= 0 then
    gas = clamp(0.48 + error * 0.045, 0, 1)
    brake = 0
  else
    gas = 0
    brake = clamp(-error * 0.085, 0, 1)
  end
  if targetDistance < 4.5 and carState.role ~= "brake_check" then
    gas = math.max(gas, 0.72)
    brake = 0
  end

  setControls(carIndex, carState.steer, gas, brake, 0)
end

function Armageddon.start(sim, helpers)
  if runtime.active then return true end
  if not sim then return false, "Нет активной игровой сессии" end
  if type(ac.overrideCarControls) ~= "function" then
    return false, "CSP не предоставляет переопределение управления автомобилем"
  end
  if type(physics) ~= "table" or type(physics.setCarPosition) ~= "function" then
    return false, "CSP не предоставляет перемещение автомобиля для респауна"
  end
  if type(ac.onCarCollision) ~= "function" then
    return false, "CSP не предоставляет события столкновений"
  end
  if type(ui) ~= "table" or type(ui.onUIFinale) ~= "function" then
    return false, "CSP не предоставляет финальную отрисовку HUD"
  end
  if type(render) ~= "table" or type(render.on) ~= "function" or
      type(render.rectangle) ~= "function" then
    return false, "CSP не предоставляет независимую от окна отрисовку 3D HUD"
  end

  runtime.active = true
  runtime.cars = {}
  runtime.player = { hits = 0, health = MAX_HEALTH, phase = "active", wait = 0 }
  runtime.time = 0
  runtime.playerProtection = 0
  runtime.pairHitTimes = {}
  runtime.originalAggression = {}
  runtime.aiOrder = {}
  runtime.helpers = helpers or {}
  runtime.routeMetrics = nil
  runtime.hudX = nil
  runtime.hudY = nil

  if runtime.helpers and type(runtime.helpers.buildSpawnRouteMetrics) == "function" then
    local ok, metrics = pcall(runtime.helpers.buildSpawnRouteMetrics)
    if ok then runtime.routeMetrics = metrics end
  end

  refreshBotRoster(sim, 0.016)
  if #runtime.aiOrder == 0 then
    runtime.active = false
    runtime.cars = {}
    runtime.originalAggression = {}
    runtime.aiOrder = {}
    runtime.routeMetrics = nil
    runtime.helpers = nil
    return false, "Добавьте AI-соперников для режима Armageddon"
  end

  local collisionOK, collisionHook = pcall(ac.onCarCollision, -1, collisionCallback)
  if collisionOK then runtime.collisionHook = collisionHook end
  -- The render callback is independent of the app window visibility.
  local renderOK, renderHook = pcall(render.on, "main.root.transparent", drawWorldHealthBars)
  if renderOK then runtime.renderHook = renderHook end
  -- Keep death effects and the movable player panel in the final UI stage.
  local finaleOK, finaleHook = pcall(ui.onUIFinale, drawArmageddonScreenOverlay)
  if finaleOK then runtime.hudFinaleHook = finaleHook end
  if not runtime.collisionHook or not runtime.hudFinaleHook or not runtime.renderHook then
    Armageddon.stop()
    return false, "Не удалось включить столкновения, render HUD или финальную отрисовку"
  end

  logEvent("ARMAGEDDON_MODE_ON bots=%d route=%s",
    #runtime.aiOrder, tostring(runtime.routeMetrics ~= nil))
  return true
end

function Armageddon.update(sim, dt)
  if not runtime.active or not sim then return end
  dt = clamp(safe(dt, 0.016), 0.001, 0.05)
  runtime.time = runtime.time + dt
  runtime.playerProtection = math.max(0, runtime.playerProtection - dt)

  refreshBotRoster(sim, dt)
  clearPairCooldowns()

  local playerCar = ac.getCar(0)
  if playerCar and playerCar.isActive then
    updateDeathState(0, playerCar, runtime.player, dt, true)
  end

  for _, carIndex in ipairs(runtime.aiOrder) do
    local car = ac.getCar(carIndex)
    local carState = runtime.cars[carIndex]
    if car and car.isActive and carState then
      local handled = updateDeathState(carIndex, car, carState, dt, false)
      if not handled and carState.health > 0 then
        local recovered = recoverBotIfNeeded(carIndex, car, carState, dt)
        if not recovered then
          updateAttacker(carIndex, car, carState, sim, dt)
        end
      end
    end
  end
end

function Armageddon.stop()
  if not runtime.active then return end

  if runtime.collisionHook and runtime.collisionHook.dispose then
    pcall(runtime.collisionHook.dispose, runtime.collisionHook)
  end
  if runtime.nameTagHook and runtime.nameTagHook.dispose then
    pcall(runtime.nameTagHook.dispose, runtime.nameTagHook)
  end
  if runtime.hudFinaleHook and runtime.hudFinaleHook.dispose then
    pcall(runtime.hudFinaleHook.dispose, runtime.hudFinaleHook)
  end
  if runtime.renderHook and runtime.renderHook.dispose then
    pcall(runtime.renderHook.dispose, runtime.renderHook)
  end

  for carIndex, _ in pairs(runtime.cars) do
    releaseControls(carIndex)
    local aggression = runtime.originalAggression[carIndex]
    if type(aggression) == "number" and aggression >= 0 and
        physics and physics.setAIAggression then
      pcall(physics.setAIAggression, carIndex, aggression)
    end
  end
  if runtime.player.phase ~= "active" then releaseControls(0) end

  logEvent("ARMAGEDDON_MODE_OFF")
  runtime.active = false
  runtime.cars = {}
  runtime.player = { hits = 0, health = MAX_HEALTH, phase = "active", wait = 0 }
  runtime.pairHitTimes = {}
  runtime.originalAggression = {}
  runtime.aiOrder = {}
  runtime.routeMetrics = nil
  runtime.helpers = nil
  runtime.collisionHook = nil
  runtime.nameTagHook = nil
  runtime.hudHook = nil
  runtime.hudFinaleHook = nil
  runtime.renderHook = nil
end

function Armageddon.isActive()
  return runtime.active
end

return Armageddon
