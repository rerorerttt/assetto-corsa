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
local KILL_BANNER_DURATION = 2.25
local CRITICAL_HEALTH_THRESHOLD = 1.5
local CRITICAL_RESTRICTOR_INCREASE = 2.0
local CRITICAL_BOT_SPEED_RATIO = 0.97
local FIRE_HEALTH_THRESHOLD = 1.2
local MEDKIT_SPAWN_MIN = 70.0
local MEDKIT_SPAWN_MAX = 105.0
local MEDKIT_FIRST_SPAWN_MIN = 28.0
local MEDKIT_FIRST_SPAWN_MAX = 42.0
local MEDKIT_LIFETIME = 55.0
local MEDKIT_PICKUP_RADIUS = 3.4
local MEDKIT_MAX_ACTIVE = 1
local MEDKIT_HEAL_POINTS = 25
local ROUND_DURATION = 300.0
local KILL_POINTS = 100
local DOUBLE_KILL_WINDOW = 8.5
local DOUBLE_KILL_BONUS = 50
local TRIPLE_KILL_BONUS = 100
local SURVIVAL_REWARD_INTERVAL = 10.0
local SURVIVAL_REWARD_POINTS = 5
local SURVIVAL_30_BONUS = 25
local SURVIVAL_60_BONUS = 60
local ROUND_STOP_FORCE_TIME = 3.0
local WALL_ESCAPE_DURATION = 1.45
local WALL_ESCAPE_COOLDOWN = 5.0
local WALL_DETECTION_DISTANCE = 5.5

local defaults = { x = -1, y = -1 }
local hudStorage = defaults
if ac.storage then
  local ok, value = pcall(ac.storage, defaults, "RoutePilot.ArmageddonHUD")
  if ok and type(value) == "table" then hudStorage = value end
end

local runtime = {
  active = false,
  cars = {},
  player = { hits = 0, health = MAX_HEALTH, damage = 0, phase = "active", wait = 0,
    originalRestrictor = 0, restrictorApplied = false, appliedRestrictor = nil,
    fireActive = false, fireAccum = 0 },
  killBanner = nil,
  fireEmitter = nil,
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
  hudX = nil,
  hudY = nil,
  round = {
    phase = "playing", scores = {}, medkits = {}, medkitSpawnTimer = 35,
    nextMedkitId = 1, elapsed = 0, endRequested = false, endingKiller = nil,
    endReason = nil, stopTimer = 0, frozen = {}, results = {}, highlights = {}
  }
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

local function newRoundState()
  return {
    phase = "playing", scores = {}, medkits = {}, medkitSpawnTimer = 35,
    nextMedkitId = 1, elapsed = 0, endRequested = false, endingKiller = nil,
    endReason = nil, stopTimer = 0, frozen = {}, results = {}, highlights = {}
  }
end

local function getDriverName(carIndex, car)
  if car then
    local ok, name = pcall(function() return car:driverName() end)
    if ok and type(name) == "string" and name ~= "" then return name end
  end
  return carIndex == 0 and "Игрок" or string.format("Бот %02d", carIndex)
end

local function ensureRoundParticipant(carIndex, car)
  local scores = runtime.round and runtime.round.scores
  if not scores then return nil end
  if scores[carIndex] then return scores[carIndex] end
  local entry = {
    index = carIndex, name = getDriverName(carIndex, car),
    points = 0, kills = 0, heals = 0, deaths = 0, bestSurvival = 0,
    aliveSince = runtime.time, nextSurvivalReward = SURVIVAL_REWARD_INTERVAL,
    survival30Awarded = false, survival60Awarded = false,
    killStreak = 0, lastKillAt = -1000
  }
  scores[carIndex] = entry
  return entry
end

local function addRoundHighlight(message, priority)
  local round = runtime.round
  if not round then return end
  round.highlights = round.highlights or {}
  round.highlights[#round.highlights + 1] = {
    text = tostring(message), priority = safe(priority, 1), time = runtime.time
  }
  while #round.highlights > 10 do table.remove(round.highlights, 1) end
end

local function recordParticipantDeath(carIndex)
  local entry = ensureRoundParticipant(carIndex, ac.getCar(carIndex))
  if not entry then return end
  if entry.aliveSince ~= nil then
    entry.bestSurvival = math.max(entry.bestSurvival, runtime.time - entry.aliveSince)
  end
  entry.aliveSince = nil
  entry.deaths = entry.deaths + 1
  entry.killStreak = 0
end

local function startParticipantLife(carIndex)
  local entry = ensureRoundParticipant(carIndex, ac.getCar(carIndex))
  if not entry then return end
  entry.aliveSince = runtime.time
  entry.nextSurvivalReward = SURVIVAL_REWARD_INTERVAL
  entry.survival30Awarded = false
  entry.survival60Awarded = false
  entry.killStreak = 0
  entry.lastKillAt = -1000
end

local function awardRoundKill(killerIndex, victimIndex)
  if type(killerIndex) ~= "number" or killerIndex < 0 or killerIndex == victimIndex then return end
  local entry = ensureRoundParticipant(killerIndex, ac.getCar(killerIndex))
  local victim = ensureRoundParticipant(victimIndex, ac.getCar(victimIndex))
  if not entry or not victim then return end
  entry.kills = entry.kills + 1
  entry.points = entry.points + KILL_POINTS
  if runtime.time - entry.lastKillAt <= DOUBLE_KILL_WINDOW then
    entry.killStreak = entry.killStreak + 1
  else
    entry.killStreak = 1
  end
  entry.lastKillAt = runtime.time
  addRoundHighlight(string.format("%s уничтожил %s  +%d",
    entry.name, victim.name, KILL_POINTS), 2)
  if entry.killStreak == 2 then
    entry.points = entry.points + DOUBLE_KILL_BONUS
    addRoundHighlight("ДВОЙНОЕ УБИЙСТВО! " .. entry.name, 5)
  elseif entry.killStreak == 3 then
    entry.points = entry.points + TRIPLE_KILL_BONUS
    addRoundHighlight("ТРОЙНОЕ УБИЙСТВО! " .. entry.name, 6)
  end
  logEvent("ARMAGEDDON_SCORE_KILL killer=%d victim=%d points=%d streak=%d",
    killerIndex, victimIndex, entry.points, entry.killStreak)
end

local function updateRoundSurvival()
  local scores = runtime.round and runtime.round.scores
  if not scores then return end
  for carIndex, entry in pairs(scores) do
    local alive = (carIndex == 0 and runtime.player.health > 0 and
      runtime.player.phase == "active") or (carIndex ~= 0 and isAliveBot(carIndex))
    if alive and entry.aliveSince ~= nil then
      local survived = math.max(0, runtime.time - entry.aliveSince)
      entry.bestSurvival = math.max(entry.bestSurvival, survived)
      while survived >= entry.nextSurvivalReward do
        entry.points = entry.points + SURVIVAL_REWARD_POINTS
        entry.nextSurvivalReward = entry.nextSurvivalReward + SURVIVAL_REWARD_INTERVAL
      end
      if survived >= 30 and not entry.survival30Awarded then
        entry.survival30Awarded = true
        entry.points = entry.points + SURVIVAL_30_BONUS
        addRoundHighlight(string.format("%s продержался 30 секунд  +%d",
          entry.name, SURVIVAL_30_BONUS), 3)
      end
      if survived >= 60 and not entry.survival60Awarded then
        entry.survival60Awarded = true
        entry.points = entry.points + SURVIVAL_60_BONUS
        addRoundHighlight(string.format("%s долго выживал — 60 секунд!  +%d",
          entry.name, SURVIVAL_60_BONUS), 4)
      end
    end
  end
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
    damage = 0,
    phase = "active",
    wait = 0,
    originalRestrictor = clamp(safe(car and car.restrictor, 0), 0, 20),
    restrictorApplied = false,
    appliedRestrictor = nil,
    fireActive = false,
    fireAccum = 0,
    wallEscapeTimer = 0,
    wallEscapeCooldown = 0,
    wallEscapeMode = nil,
    wallEscapeSteer = 0,
    routeChaseUntil = 0,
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
  ensureRoundParticipant(carIndex, car)
  runtime.aiOrder[#runtime.aiOrder + 1] = carIndex
  if car and type(car.aiAggression) == "number" then
    runtime.originalAggression[carIndex] = car.aiAggression
  end
  if physics and physics.setAIAggression then
    pcall(physics.setAIAggression, carIndex, 0.95)
  end
end

local function canWritePhysicsChanges()
  if type(physics) ~= "table" or type(physics.setCarRestrictor) ~= "function" then
    return false
  end
  if type(physics.allowed) == "function" then
    local ok, allowed = pcall(physics.allowed)
    return ok and allowed == true
  end
  return true
end

local function applyCriticalRestrictor(carIndex, carState)
  if not carState or carState.health > CRITICAL_HEALTH_THRESHOLD or
      carState.restrictorApplied then return end
  if not canWritePhysicsChanges() then return end

  local original = clamp(safe(carState.originalRestrictor, 0), 0, 20)
  local restricted = clamp(original + CRITICAL_RESTRICTOR_INCREASE, 0, 20)
  if restricted <= original then return end

  local ok, result = pcall(physics.setCarRestrictor, carIndex, restricted)
  if ok and result ~= false then
    carState.restrictorApplied = true
    carState.appliedRestrictor = restricted
    logEvent("ARMAGEDDON_CRITICAL_RESTRICTOR car=%d original=%.2f applied=%.2f",
      carIndex, original, restricted)
  end
end

local function restoreRestrictor(carIndex, carState)
  if not carState or not carState.restrictorApplied or
      type(physics) ~= "table" or type(physics.setCarRestrictor) ~= "function" then
    return
  end
  local original = clamp(safe(carState.originalRestrictor, 0), 0, 20)
  local ok, result = pcall(physics.setCarRestrictor, carIndex, original)
  if ok and result ~= false then
    carState.restrictorApplied = false
    carState.appliedRestrictor = nil
  end
end

local function triggerKillBanner(victimIndex)
  runtime.killBanner = { startedAt = runtime.time, victimIndex = victimIndex }
  logEvent("ARMAGEDDON_PLAYER_KILL victim=%d", victimIndex)
end

local function damageCar(carIndex, sourceIndex, amount)
  local carState = carIndex == 0 and runtime.player or runtime.cars[carIndex]
  if not carState or carState.phase ~= "active" or carState.health <= 0 then return end
  amount = clamp(safe(amount), 0, MAX_HEALTH)
  if amount < 0.06 then return end

  carState.hits = safe(carState.hits) + 1
  carState.damage = clamp(safe(carState.damage) + amount, 0, MAX_HEALTH)
  carState.health = clamp(MAX_HEALTH - carState.damage, 0, MAX_HEALTH)
  if carState.health <= FIRE_HEALTH_THRESHOLD then
    carState.fireActive = true
  end
  applyCriticalRestrictor(carIndex, carState)

  logEvent("ARMAGEDDON_HIT target=%s source=%d damage=%.2f hits=%d health=%.1f",
    carIndex == 0 and "PLAYER" or tostring(carIndex),
    sourceIndex, amount, carState.hits, carState.health)

  if carState.health <= 0 then
    carState.phase = "stopping"
    carState.wait = 0
    recordParticipantDeath(carIndex)
    awardRoundKill(sourceIndex, carIndex)
    if carIndex == 0 then
      runtime.playerProtection = 0
      logEvent("ARMAGEDDON_DEATH target=PLAYER")
    else
      carState.brakeHold = 0
      if sourceIndex == 0 then triggerKillBanner(carIndex) end
      logEvent("ARMAGEDDON_DEATH target=%d source=%d", carIndex, sourceIndex)
    end
  end
end

local function approachSpeed(car, directionX, directionZ)
  local velocity = car and car.velocity
  local vx, vz = safe(velocity and velocity.x), safe(velocity and velocity.z)
  return math.max(0, vx * directionX + vz * directionZ)
end

local function collisionCallback(carIndex)
  if not runtime.active or not runtime.round or
      runtime.round.phase ~= "playing" or runtime.round.endRequested then return end
  local hitCar = ac.getCar(carIndex)
  if not hitCar or not hitCar.isActive then return end

  local otherIndex = nil
  local collidedWith = safe(hitCar.collidedWith, -1)
  -- SDK: 0 means track, non-zero means another car's ID plus one, -1 means no collision.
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

  local av, bv = hitCar.velocity, otherCar.velocity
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

  -- Project each car's velocity onto the direction toward its opponent.
  -- A clear one-sided approach is a successful ram: only the struck car is damaged.
  local dx = otherCar.position.x - hitCar.position.x
  local dz = otherCar.position.z - hitCar.position.z
  local distance = math.sqrt(dx * dx + dz * dz)
  if distance < 0.01 then return end
  local nx, nz = dx / distance, dz / distance
  local approachA = approachSpeed(hitCar, nx, nz)
  local approachB = approachSpeed(otherCar, -nx, -nz)

  local stateA = carIndex == 0 and nil or runtime.cars[carIndex]
  local stateB = otherIndex == 0 and nil or runtime.cars[otherIndex]
  if stateA and stateA.targetIndex == otherIndex then approachA = approachA + 0.65 end
  if stateB and stateB.targetIndex == carIndex then approachB = approachB + 0.65 end

  local impactDamage = clamp((relativeImpact - MIN_IMPACT_SPEED) / 8.0, 0.12, 1.4)
  local damageA, damageB
  if approachA >= 2.4 and approachA > approachB * 1.5 then
    damageA, damageB = 0, impactDamage
  elseif approachB >= 2.4 and approachB > approachA * 1.5 then
    damageA, damageB = impactDamage, 0
  else
    local totalApproach = approachA + approachB
    if totalApproach > 0.8 then
      damageA = impactDamage * approachB / totalApproach
      damageB = impactDamage * approachA / totalApproach
    else
      damageA, damageB = impactDamage * 0.5, impactDamage * 0.5
    end
  end

  logEvent("ARMAGEDDON_IMPACT a=%d b=%d relative=%.2f approachA=%.2f approachB=%.2f damageA=%.2f damageB=%.2f depth=%.3f",
    carIndex, otherIndex, relativeImpact, approachA, approachB, damageA, damageB, depth)
  if damageA > 0.05 then damageCar(carIndex, otherIndex, damageA) end
  if damageB > 0.05 then damageCar(otherIndex, carIndex, damageB) end
end

local function validScreenPoint(point)
  if not point or type(point.x) ~= "number" or type(point.y) ~= "number" then
    return false
  end
  return point.x == point.x and point.y == point.y and
    point.x ~= math.huge and point.x ~= -math.huge and
    point.y ~= math.huge and point.y ~= -math.huge and
    math.abs(point.x) < 100000 and math.abs(point.y) < 100000
end

local function drawMedkits(screen)
  local round = runtime.round
  if not round or round.phase ~= "playing" or
      type(ui.projectPoint) ~= "function" then return end
  local cameraOK, cameraPosition = pcall(ac.getCameraPosition)
  local forwardOK, cameraForward = pcall(ac.getCameraForward)
  if not cameraOK or not cameraPosition or not forwardOK or not cameraForward then return end
  local fx, fz = normalize2(cameraForward.x, cameraForward.z)

  for i = 1, #round.medkits do
    local medkit = round.medkits[i]
    local worldPoint = vec3(medkit.x, medkit.y + 1.42, medkit.z)
    local dx = worldPoint.x - cameraPosition.x
    local dy = worldPoint.y - cameraPosition.y
    local dz = worldPoint.z - cameraPosition.z
    local distance = math.sqrt(dx * dx + dy * dy + dz * dz)
    local horizontalForward = dx * fx + dz * fz

    if distance > 0.1 and horizontalForward > -0.25 then
      local visible = true
      local raycastLength = distance - 0.45
      if raycastLength > 0.25 and type(physics) == "table" and
          type(physics.raycastTrack) == "function" then
        local direction = vec3(dx / distance, dy / distance, dz / distance)
        local rayOK, hitDistance = pcall(physics.raycastTrack,
          cameraPosition, direction, raycastLength)
        if rayOK and type(hitDistance) == "number" and
            hitDistance >= 0 and hitDistance < raycastLength - 0.12 then
          visible = false
        end
      end

      if visible then
        local ok, projected = pcall(ui.projectPoint, worldPoint, true)
        if ok and validScreenPoint(projected) and
            projected.x > -48 and projected.x < screen.x + 48 and
            projected.y > -48 and projected.y < screen.y + 48 then
          local pulse = (math.sin(runtime.time * 2.7 + medkit.pulse) + 1) * 0.5
          local radius = clamp(8.0 + 140.0 / (distance + 10.0), 8.0, 20.0)
            + pulse * 1.8
          local point = vec2(projected.x, projected.y)
          ui.drawCircleFilled(point, radius + 10,
            rgbm(0.08, 1.0, 0.24, 0.10 + pulse * 0.08), 32)
          ui.drawCircleFilled(point, radius,
            rgbm(0.006, 0.075, 0.025, 0.96), 32)
          ui.drawCircle(point, radius, rgbm(0.18, 1.0, 0.38, 0.98), 32, 3)
          ui.drawCircle(point, radius + 4 + pulse * 2,
            rgbm(0.12, 1.0, 0.28, 0.42 + pulse * 0.35), 32, 2)
          local crossHalf = radius * 0.62
          local crossWidth = math.max(2.8, radius * 0.23)
          ui.drawRectFilled(vec2(point.x - crossWidth, point.y - crossHalf),
            vec2(point.x + crossWidth, point.y + crossHalf),
            rgbm(0.42, 1.0, 0.54, 1), 1.5)
          ui.drawRectFilled(vec2(point.x - crossHalf, point.y - crossWidth),
            vec2(point.x + crossHalf, point.y + crossWidth),
            rgbm(0.42, 1.0, 0.54, 1), 1.5)
          ui.dwriteDrawTextClipped("АПТЕЧКА", clamp(radius * 0.68, 8, 11),
            vec2(point.x - 44, point.y + radius + 5),
            vec2(point.x + 44, point.y + radius + 19),
            ui.Alignment.Center, ui.Alignment.Center, false,
            rgbm(0.72, 1.0, 0.78, 0.95))
        end
      end
    end
  end
end

local function drawOpponentHealthBars(screen)
  if not ui or type(ui.projectPoint) ~= "function" then return end
  local sim = ac.getSim()
  if not sim then return end

  -- ui.projectPoint() returns IMGUI coordinates and applies uiScale itself.
  local width, panelHeight, barHeight = 112, 22, 7

  for carIndex = 1, sim.carsCount - 1 do
    local health = runtime.cars[carIndex]
    local car = health and ac.getCar(carIndex) or nil
    if health and car and car.isActive and car.position then
      local boxHeight = safe(car.aabbSize and car.aabbSize.y, 1.4)
      local boxCenterY = safe(car.aabbCenter and car.aabbCenter.y)
      -- Position is model-space origin; place marker just above the AABB roof.
      local roofHeight = boxCenterY + boxHeight * 0.5 + 0.35
      local worldPoint = vec3(
        car.position.x,
        car.position.y + roofHeight,
        car.position.z)
      local ok, projected = pcall(ui.projectPoint, worldPoint, true)
      if ok and validScreenPoint(projected) then
        local x = projected.x
        local y = projected.y
        local left = x - width * 0.5
        local top = y - panelHeight - 4
        if x >= -width and x <= screen.x + width and
            y >= -panelHeight and y <= screen.y + panelHeight then
          local healthRatio = clamp(health.health / MAX_HEALTH, 0, 1)
          local barLeft = left + 5
          local barTop = top + 13
          local barWidth = width - 10

          -- Screen-space drawing keeps each bar flat and readable, while its
          -- projected anchor follows the opponent's world position every frame.
          ui.drawRectFilled(
            vec2(left, top), vec2(left + width, top + panelHeight),
            rgbm(0.012, 0.015, 0.02, 0.88), 3)
          ui.drawRectFilled(
            vec2(barLeft, barTop),
            vec2(barLeft + barWidth, barTop + barHeight),
            rgbm(0.36, 0.37, 0.39, 1), 2)
          if healthRatio > 0 then
            ui.drawRectFilled(
              vec2(barLeft, barTop),
              vec2(barLeft + barWidth * healthRatio, barTop + barHeight),
              rgbm(0.94, 0.035, 0.025, 1), 2)
          end
          ui.dwriteDrawTextClipped(
            string.format("BOT %02d   %.1f/%d", carIndex, health.health, MAX_HEALTH),
            11, vec2(left + 4, top + 1), vec2(left + width - 4, top + 13),
            ui.Alignment.Center, ui.Alignment.Center, false,
            rgbm(1, 1, 1, 1))
        end
      end
    end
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

local function drawKillBanner(screen)
  local banner = runtime.killBanner
  if not banner then return end
  local age = runtime.time - banner.startedAt
  if age < 0 or age >= KILL_BANNER_DURATION then
    runtime.killBanner = nil
    return
  end

  -- Two gentle pulses give the confirmation a celebratory feel without pausing gameplay.
  local pulse = (math.sin(age * 6.4) + 1) * 0.5
  local scale = 0.86 + pulse * 0.16
  local fade = age > KILL_BANNER_DURATION - 0.38
    and clamp((KILL_BANNER_DURATION - age) / 0.38, 0, 1) or 1
  local width, height = 330 * scale, 94 * scale
  local left = (screen.x - width) * 0.5
  local top = screen.y * 0.19

  ui.drawRectFilled(vec2(left, top), vec2(left + width, top + height),
    rgbm(0.008, 0.035, 0.016, 0.78 * fade), 9)
  ui.drawRect(vec2(left, top), vec2(left + width, top + height),
    rgbm(0.12, 0.95, 0.28, 0.92 * fade), 9, nil, 2)
  ui.dwriteDrawTextClipped("УБИЛ!", math.floor(76 * scale),
    vec2(left + 12, top + 5), vec2(left + width - 12, top + height - 5),
    ui.Alignment.Center, ui.Alignment.Center, false,
    rgbm(0.18, 1.0, 0.34, fade))
end

local drawPlayerHUD
local restartRound

local function drawRoundResults(screen)
  local round = runtime.round
  local results = round and round.results or {}
  local scale = clamp(math.min(screen.x / 1280, screen.y / 720), 0.72, 1.0)
  local panelWidth = math.min(screen.x - 28, 960 * scale)
  local panelHeight = math.min(screen.y - 28, 700 * scale)
  local panelX = (screen.x - panelWidth) * 0.5
  local panelY = (screen.y - panelHeight) * 0.5

  ui.drawRectFilled(vec2(panelX - 6, panelY - 6),
    vec2(panelX + panelWidth + 6, panelY + panelHeight + 6),
    rgbm(0.02, 0.08, 0.04, 0.26), 12)
  ui.drawRectFilled(vec2(panelX, panelY),
    vec2(panelX + panelWidth, panelY + panelHeight),
    rgbm(0.018, 0.026, 0.03, 0.98), 10)
  ui.drawRect(vec2(panelX, panelY),
    vec2(panelX + panelWidth, panelY + panelHeight),
    rgbm(0.18, 0.95, 0.34, 0.92), 10, nil, 2)

  ui.dwriteDrawTextClipped("РАУНД ЗАВЕРШЁН", 34 * scale,
    vec2(panelX + 20, panelY + 18),
    vec2(panelX + panelWidth - 20, panelY + 62),
    ui.Alignment.Center, ui.Alignment.Center, false,
    rgbm(0.42, 1.0, 0.56, 1))
  local winner = results[1]
  local header = winner and string.format("ЛУЧШИЙ РЕЗУЛЬТАТ: %s  —  %d ОЧКОВ",
    winner.name, winner.points) or "ИТОГИ РАУНДА"
  ui.dwriteDrawTextClipped(header, 15 * scale,
    vec2(panelX + 18, panelY + 68),
    vec2(panelX + panelWidth - 18, panelY + 94),
    ui.Alignment.Center, ui.Alignment.Center, false,
    rgbm(1, 1, 1, 0.92))

  local tableTop = panelY + 112
  local rankWidth = 42 * scale
  local nameWidth = panelWidth * 0.46
  local killsWidth = 88 * scale
  local healsWidth = 88 * scale
  local deathsWidth = 88 * scale
  local pointsWidth = panelWidth - rankWidth - nameWidth -
    killsWidth - healsWidth - deathsWidth - 24 * scale
  local headers = {
    {"#", rankWidth}, {"УЧАСТНИК", nameWidth}, {"УБИЙСТВА", killsWidth},
    {"АПТЕЧКИ", healsWidth}, {"СМЕРТИ", deathsWidth}, {"ОЧКИ", pointsWidth}
  }
  local x = panelX + 12 * scale
  for i = 1, #headers do
    local label, width = headers[i][1], headers[i][2]
    ui.dwriteDrawTextClipped(label, 10.5 * scale,
      vec2(x, tableTop), vec2(x + width, tableTop + 24 * scale),
      i == 2 and ui.Alignment.Start or ui.Alignment.Center,
      ui.Alignment.Center, false, rgbm(0.55, 0.88, 0.64, 1))
    x = x + width
  end
  ui.drawLine(vec2(panelX + 12, tableTop + 26 * scale),
    vec2(panelX + panelWidth - 12, tableTop + 26 * scale),
    rgbm(0.24, 0.55, 0.34, 0.75), 1)

  local maxRows = math.min(#results, 8,
    math.max(3, math.floor((panelHeight - 390 * scale) / (31 * scale))))
  local rowHeight = 31 * scale
  for row = 1, maxRows do
    local item = results[row]
    local y = tableTop + 31 * scale + (row - 1) * rowHeight
    if row % 2 == 0 then
      ui.drawRectFilled(vec2(panelX + 10, y),
        vec2(panelX + panelWidth - 10, y + rowHeight),
        rgbm(0.10, 0.16, 0.12, 0.36), 3)
    end
    local cells = {
      tostring(row), item.name,
      tostring(item.kills), tostring(item.heals),
      tostring(item.deaths), tostring(item.points)
    }
    x = panelX + 12 * scale
    for col = 1, #headers do
      local width = headers[col][2]
      local color = row == 1 and rgbm(0.55, 1.0, 0.64, 1)
        or rgbm(0.92, 0.95, 0.93, 1)
      ui.dwriteDrawTextClipped(cells[col], 12 * scale,
        vec2(x, y), vec2(x + width, y + rowHeight),
        col == 2 and ui.Alignment.Start or ui.Alignment.Center,
        ui.Alignment.Center, false, color)
      x = x + width
    end
  end
  if #results > maxRows then
    ui.dwriteDrawTextClipped(
      string.format("Показаны первые %d из %d участников", maxRows, #results),
      10 * scale, vec2(panelX + 14, tableTop + 31 * scale + maxRows * rowHeight),
      vec2(panelX + panelWidth - 14, tableTop + 52 * scale + maxRows * rowHeight),
      ui.Alignment.End, ui.Alignment.Center, false, rgbm(0.7, 0.78, 0.72, 1))
  end

  local highlightsTop = tableTop + 48 * scale + maxRows * rowHeight
  ui.dwriteDrawTextClipped("САМЫЕ ЯРКИЕ МОМЕНТЫ", 13 * scale,
    vec2(panelX + 16, highlightsTop),
    vec2(panelX + panelWidth - 16, highlightsTop + 23 * scale),
    ui.Alignment.Start, ui.Alignment.Center, false,
    rgbm(0.43, 1.0, 0.58, 1))
  local moments = {}
  for i = 1, #(round.highlights or {}) do moments[#moments + 1] = round.highlights[i] end
  table.sort(moments, function(a, b)
    if a.priority == b.priority then return a.time > b.time end
    return a.priority > b.priority
  end)
  local shownMoments = math.min(4, #moments)
  if shownMoments == 0 then
    ui.dwriteDrawTextClipped("Особых событий не зафиксировано",
      11 * scale, vec2(panelX + 18, highlightsTop + 24 * scale),
      vec2(panelX + panelWidth - 18, highlightsTop + 48 * scale),
      ui.Alignment.Start, ui.Alignment.Center, false, rgbm(0.82, 0.86, 0.83, 1))
  else
    for i = 1, shownMoments do
      local moment = moments[i]
      ui.dwriteDrawTextClipped("• " .. moment.text, 11.5 * scale,
        vec2(panelX + 18, highlightsTop + (22 + (i - 1) * 23) * scale),
        vec2(panelX + panelWidth - 18, highlightsTop + (44 + (i - 1) * 23) * scale),
        ui.Alignment.Start, ui.Alignment.Center, false,
        moment.priority >= 5 and rgbm(0.5, 1.0, 0.58, 1)
          or rgbm(0.88, 0.93, 0.89, 1))
    end
  end

  local buttonWidth = math.min(280 * scale, panelWidth - 48)
  ui.setCursor(vec2(panelX + (panelWidth - buttonWidth) * 0.5,
    panelY + panelHeight - 62 * scale))
  if ui.button("ПРОДОЛЖИТЬ", vec2(buttonWidth, 44 * scale)) and restartRound then
    restartRound()
  end
end

local function drawArmageddonScreenOverlay()
  if not runtime.active then return end
  local uiState = ac.getUI()
  local screen = uiState and uiState.windowSize or vec2(1920, 1080)
  local summary = runtime.round and runtime.round.phase == "summary"
  local ok = pcall(function()
    ui.beginTransparentWindow("RoutePilotArmageddonScreenOverlay",
      vec2(0, 0), screen, true, summary)
    ui.bringWindowToFront()
    if summary then
      ui.drawRectFilled(vec2(0, 0), screen, rgbm(0, 0, 0, 0.76))
      drawRoundResults(screen)
    else
      if runtime.round and runtime.round.phase == "stopping" then
        ui.drawRectFilled(vec2(0, 0), screen, rgbm(0, 0, 0, 0.58))
        ui.dwriteDrawTextClipped("РАУНД ЗАВЕРШАЕТСЯ", 34,
          vec2(0, screen.y * 0.42), vec2(screen.x, screen.y * 0.50),
          ui.Alignment.Center, ui.Alignment.Center, false,
          rgbm(0.55, 1.0, 0.62, 1))
      elseif runtime.player.phase ~= "active" then
        ui.drawRectFilled(vec2(0, 0), screen, rgbm(0, 0, 0, 0.52))
      end
      if runtime.round and runtime.round.phase == "playing" then
        drawMedkits(screen)
        drawOpponentHealthBars(screen)
        drawDeathBanner(screen)
        drawKillBanner(screen)
      end
    end
    ui.endTransparentWindow()
  end)
  if not ok then pcall(ui.endTransparentWindow) end
  if not summary and drawPlayerHUD then drawPlayerHUD(screen) end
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
      string.format("HEALTH %.1f/%d  HITS %d",
        player.health, MAX_HEALTH, player.hits),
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
      ensureRoundParticipant(i, car)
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
    preferPlayer = playerAvailable and ordinal == 1
  elseif count >= 3 then
    -- Most bots pressure the player; every third bot hunts another living AI,
    -- so the pack fights itself without abandoning the player as a target.
    preferPlayer = playerAvailable and (ordinal % 3) ~= 0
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

local function randomRange(minimum, maximum)
  return minimum + math.random() * (maximum - minimum)
end

local function spawnMedkit()
  local helpers, metrics = runtime.helpers, runtime.routeMetrics
  if not metrics or not helpers or
      type(helpers.sampleSpawnRoute) ~= "function" or
      type(helpers.findRouteDistanceAtPosition) ~= "function" or
      type(helpers.boundsAt) ~= "function" then
    return false
  end

  local candidates = {}
  local player = ac.getCar(0)
  if player and player.isActive and runtime.player.phase == "active" then
    candidates[#candidates + 1] = {index = 0, car = player}
  end
  for i = 1, #runtime.aiOrder do
    local index = runtime.aiOrder[i]
    local car, state = ac.getCar(index), runtime.cars[index]
    if car and car.isActive and state and state.phase == "active" then
      candidates[#candidates + 1] = {index = index, car = car}
    end
  end
  if #candidates == 0 then return false end

  for attempt = 1, 16 do
    local anchor = candidates[math.random(1, #candidates)]
    local routeDistance, routeError =
      helpers.findRouteDistanceAtPosition(anchor.car.position, metrics, anchor.car.look)
    if routeDistance ~= nil and safe(routeError, 999) <= 20 then
      local sign = math.random() < 0.5 and -1 or 1
      local offset = randomRange(13, 28) * sign
      local itemRouteDistance = routeDistance + offset
      if metrics.loop then
        itemRouteDistance = itemRouteDistance % metrics.length
      else
        itemRouteDistance = clamp(itemRouteDistance, 0, metrics.length)
      end
      local position, direction, segmentIndex, t =
        helpers.sampleSpawnRoute(metrics, itemRouteDistance)
      if position and direction and segmentIndex and t then
        local leftA, rightA = helpers.boundsAt(segmentIndex)
        local leftB, rightB = helpers.boundsAt(segmentIndex + 1)
        leftA, rightA = safe(leftA, -1.5), safe(rightA, 1.5)
        leftB, rightB = safe(leftB, leftA), safe(rightB, rightA)
        local left = leftA + (leftB - leftA) * t
        local right = rightA + (rightB - rightA) * t
        local width = right - left
        if width >= 1.2 then
          local margin = math.min(0.65, width * 0.22)
          local lateral = randomRange(left + margin, right - margin)
          local fx, fz = normalize2(direction.x, direction.z)
          local candidate = vec3(
            position.x - fz * lateral, position.y + 0.2,
            position.z + fx * lateral)
          local clear = true
          if type(helpers.spotIsClear) == "function" then
            local ok, result = pcall(helpers.spotIsClear, candidate, -1)
            clear = ok and result == true
          end
          if clear then
            local round = runtime.round
            local medkit = {
              id = round.nextMedkitId,
              x = candidate.x, y = candidate.y, z = candidate.z,
              routeDistance = itemRouteDistance,
              createdAt = runtime.time, expiresAt = runtime.time + MEDKIT_LIFETIME,
              pulse = randomRange(0, 6.28)
            }
            round.nextMedkitId = round.nextMedkitId + 1
            round.medkits[#round.medkits + 1] = medkit
            logEvent("ARMAGEDDON_MEDKIT_SPAWN id=%d near_car=%d route=%.1f lateral=%.2f",
              medkit.id, anchor.index, routeDistance + offset, lateral)
            return true
          end
        end
      end
    end
  end
  return false
end

local function collectMedkit(carIndex, car, carState)
  if not car or not car.position or not carState or
      carState.phase ~= "active" or carState.health >= MAX_HEALTH then return false end
  for i = #runtime.round.medkits, 1, -1 do
    local medkit = runtime.round.medkits[i]
    local dx, dz = car.position.x - medkit.x, car.position.z - medkit.z
    if dx * dx + dz * dz <= MEDKIT_PICKUP_RADIUS * MEDKIT_PICKUP_RADIUS then
      local restored = MAX_HEALTH - carState.health
      carState.health = MAX_HEALTH
      carState.damage = 0
      restoreRestrictor(carIndex, carState)
      carState.fireActive = false
      carState.fireAccum = 0
      local entry = ensureRoundParticipant(carIndex, car)
      if entry then
        entry.heals = entry.heals + 1
        entry.points = entry.points + MEDKIT_HEAL_POINTS
        addRoundHighlight(string.format("%s нашёл аптечку и восстановил здоровье  +%d",
          entry.name, MEDKIT_HEAL_POINTS), 3)
      end
      logEvent("ARMAGEDDON_MEDKIT_PICKUP id=%d car=%d restored=%.1f",
        medkit.id, carIndex, restored)
      table.remove(runtime.round.medkits, i)
      return true
    end
  end
  return false
end

local function updateMedkits(sim, dt)
  local round = runtime.round
  for i = #round.medkits, 1, -1 do
    if runtime.time >= round.medkits[i].expiresAt then
      logEvent("ARMAGEDDON_MEDKIT_EXPIRED id=%d", round.medkits[i].id)
      table.remove(round.medkits, i)
    end
  end
  round.medkitSpawnTimer = math.max(0, round.medkitSpawnTimer - dt)
  if round.medkitSpawnTimer <= 0 then
    if #round.medkits < MEDKIT_MAX_ACTIVE then
      round.medkitSpawnTimer = spawnMedkit()
        and randomRange(MEDKIT_SPAWN_MIN, MEDKIT_SPAWN_MAX) or 18.0
    else
      round.medkitSpawnTimer = randomRange(MEDKIT_SPAWN_MIN, MEDKIT_SPAWN_MAX)
    end
  end
  local player = ac.getCar(0)
  if player and player.isActive then collectMedkit(0, player, runtime.player) end
  for i = 1, #runtime.aiOrder do
    local index = runtime.aiOrder[i]
    local car, state = ac.getCar(index), runtime.cars[index]
    if car and car.isActive and state then collectMedkit(index, car, state) end
  end
end

local function resetBotAfterRespawn(carIndex, carState)
  carState.hits = 0
  carState.health = MAX_HEALTH
  carState.damage = 0
  restoreRestrictor(carIndex, carState)
  carState.fireActive = false
  carState.fireAccum = 0
  carState.wallEscapeTimer = 0
  carState.wallEscapeCooldown = 0
  carState.wallEscapeMode = nil
  carState.routeChaseUntil = 0
  carState.phase = "active"
  carState.wait = 0
  carState.steer = 0
  carState.targetIndex = nil
  carState.targetRefresh = 0
  carState.brakeHold = 0
  carState.retireTimer = 0
  startParticipantLife(carIndex)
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
          carState.damage = 0
          restoreRestrictor(0, carState)
          carState.fireActive = false
          carState.fireAccum = 0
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

local function buildRoundResults()
  local results = {}
  for _, entry in pairs(runtime.round.scores) do
    local survived = entry.aliveSince ~= nil
      and math.max(0, runtime.round.elapsed - entry.aliveSince) or entry.bestSurvival
    results[#results + 1] = {
      index = entry.index, name = entry.name, points = entry.points,
      kills = entry.kills, heals = entry.heals, deaths = entry.deaths,
      bestSurvival = math.max(entry.bestSurvival, survived)
    }
  end
  table.sort(results, function(a, b)
    if a.points ~= b.points then return a.points > b.points end
    if a.kills ~= b.kills then return a.kills > b.kills end
    if a.bestSurvival ~= b.bestSurvival then return a.bestSurvival > b.bestSurvival end
    return a.index < b.index
  end)
  return results
end

local function beginRoundEnd(sim)
  local round = runtime.round
  if round.phase ~= "playing" then return end
  round.phase = "stopping"
  round.endRequested = false
  round.stopTimer = 0
  round.frozen = {}
  round.elapsed = math.min(runtime.time, ROUND_DURATION)
  round.endReason = "time"
  updateRoundSurvival()
  addRoundHighlight("Время раунда истекло — 5:00", 7)
  for index = 0, sim.carsCount - 1 do
    local car = ac.getCar(index)
    if car and car.isActive then setControls(index, 0, 0, 1, 1) end
  end
  logEvent("ARMAGEDDON_ROUND_END elapsed=%.1f reason=%s",
    round.elapsed, tostring(round.endReason))
end

local function updateRoundFreeze(sim, dt)
  local round = runtime.round
  if round.phase == "stopping" then
    round.stopTimer = round.stopTimer + dt
    local allStopped = true
    for index = 0, sim.carsCount - 1 do
      local car = ac.getCar(index)
      if car and car.isActive then
        setControls(index, 0, 0, 1, 1)
        if safe(car.speedMs) > 0.72 and round.stopTimer < ROUND_STOP_FORCE_TIME then
          allStopped = false
        else
          if physics and type(physics.setCarVelocity) == "function" then
            pcall(physics.setCarVelocity, index, vec3(0, 0, 0))
          end
          round.frozen[index] = true
        end
      end
    end
    if (allStopped and round.stopTimer >= 0.35) or round.stopTimer >= ROUND_STOP_FORCE_TIME then
      for index = 0, sim.carsCount - 1 do
        local car = ac.getCar(index)
        if car and car.isActive and physics and type(physics.setCarVelocity) == "function" then
          pcall(physics.setCarVelocity, index, vec3(0, 0, 0))
        end
      end
      round.results = buildRoundResults()
      round.phase = "summary"
      logEvent("ARMAGEDDON_ROUND_SUMMARY participants=%d elapsed=%.1f",
        #round.results, round.elapsed)
    end
    return
  end
  if round.phase == "summary" then
    for index = 0, sim.carsCount - 1 do
      local car = ac.getCar(index)
      if car and car.isActive then
        setControls(index, 0, 0, 1, 1)
        if physics and type(physics.setCarVelocity) == "function" then
          pcall(physics.setCarVelocity, index, vec3(0, 0, 0))
        end
      end
    end
  end
end

restartRound = function()
  if not runtime.active then return false end
  local sim = ac.getSim()
  if not sim then return false end
  local playerCar = ac.getCar(0)
  if playerCar and playerCar.isActive and
      (runtime.player.health <= 0 or runtime.player.phase ~= "active") then
    respawnCar(0, playerCar)
  end
  local originalPlayerRestrictor = runtime.player.originalRestrictor
  restoreRestrictor(0, runtime.player)
  runtime.player = {
    hits = 0, health = MAX_HEALTH, damage = 0, phase = "active", wait = 0,
    originalRestrictor = originalPlayerRestrictor,
    restrictorApplied = false, appliedRestrictor = nil,
    fireActive = false, fireAccum = 0
  }
  for i = 1, #runtime.aiOrder do
    local carIndex = runtime.aiOrder[i]
    local car, carState = ac.getCar(carIndex), runtime.cars[carIndex]
    if car and car.isActive and carState then
      restoreRestrictor(carIndex, carState)
      if carState.phase ~= "active" or carState.health <= 0 then respawnCar(carIndex, car) end
      carState.hits = 0
      carState.health = MAX_HEALTH
      carState.damage = 0
      carState.phase = "active"
      carState.wait = 0
      carState.fireActive = false
      carState.fireAccum = 0
      carState.wallEscapeTimer = 0
      carState.wallEscapeCooldown = 0
      carState.wallEscapeMode = nil
      carState.wallEscapeSteer = 0
      carState.routeChaseUntil = 0
      carState.steer = 0
      carState.targetIndex = nil
      carState.targetRefresh = 0
      carState.brakeHold = 0
      carState.stuckTime = 0
      carState.offRouteTime = 0
      carState.routeCheckTimer = 0.55
      carState.lastX, carState.lastZ = car.position.x, car.position.z
      if physics and type(physics.setAIAggression) == "function" then
        pcall(physics.setAIAggression, carIndex, 0.95)
      end
      if physics and type(physics.setCarAutoShifter) == "function" then
        pcall(physics.setCarAutoShifter, carIndex, true)
      end
    end
  end
  runtime.time = 0
  runtime.playerProtection = PLAYER_PROTECTION_TIME
  runtime.pairHitTimes = {}
  runtime.killBanner = nil
  runtime.round = newRoundState()
  runtime.round.medkitSpawnTimer = randomRange(
    MEDKIT_FIRST_SPAWN_MIN, MEDKIT_FIRST_SPAWN_MAX)
  ensureRoundParticipant(0, playerCar)
  for i = 1, #runtime.aiOrder do
    local index = runtime.aiOrder[i]
    local car = ac.getCar(index)
    if car and car.isActive then ensureRoundParticipant(index, car) end
  end
  releaseControls(0)
  logEvent("ARMAGEDDON_ROUND_RESTART bots=%d protection=%.1f",
    #runtime.aiOrder, PLAYER_PROTECTION_TIME)
  return true
end

local function raycastWallDistance(position, directionX, directionZ, length)
  if type(physics) ~= "table" or type(physics.raycastTrack) ~= "function" then
    return length
  end
  local origin = vec3(position.x, position.y + 0.55, position.z)
  local direction = vec3(directionX, 0, directionZ)
  local ok, distance = pcall(physics.raycastTrack, origin, direction, length)
  if not ok or type(distance) ~= "number" or distance < 0 then return length end
  return clamp(distance, 0, length)
end

local function senseNearbyWalls(car)
  local fx, fz = normalize2(car.look.x, car.look.z)
  local leftX, leftZ = normalize2(fx * math.cos(-0.62) + fz * math.sin(-0.62),
    -fx * math.sin(-0.62) + fz * math.cos(-0.62))
  local rightX, rightZ = normalize2(fx * math.cos(0.62) + fz * math.sin(0.62),
    -fx * math.sin(0.62) + fz * math.cos(0.62))
  return
    raycastWallDistance(car.position, fx, fz, WALL_DETECTION_DISTANCE),
    raycastWallDistance(car.position, leftX, leftZ, WALL_DETECTION_DISTANCE),
    raycastWallDistance(car.position, rightX, rightZ, WALL_DETECTION_DISTANCE),
    raycastWallDistance(car.position, -fx, -fz, WALL_DETECTION_DISTANCE)
end

local function beginWallEscape(carIndex, car, carState, front, left, right, rear)
  local openSide = left >= right and 1 or -1
  local speed = math.max(0, safe(car.speedMs))
  carState.wallEscapeMode = rear > 3.5 and speed < 4.5 and "reverse" or "turn"
  carState.wallEscapeSteer = carState.wallEscapeMode == "reverse"
    and -openSide * 0.48 or openSide * 0.58
  carState.wallEscapeTimer = carState.wallEscapeMode == "reverse"
    and WALL_ESCAPE_DURATION or 0.95
  carState.wallEscapeCooldown = WALL_ESCAPE_COOLDOWN
  carState.wallEscapeStartX = car.position.x
  carState.wallEscapeStartZ = car.position.z
  carState.routeChaseUntil = runtime.time + 2.4
  carState.stuckTime = 0

  -- Once a wall escape begins, abandon role-based target preference and select
  -- the nearest living opponent, regardless of which side of the route they occupy.
  local sim = ac.getSim()
  local bestTarget, bestDistance = nil, math.huge
  if sim then
    for candidateIndex = 0, sim.carsCount - 1 do
      if candidateIndex ~= carIndex and targetIsAvailable(candidateIndex) then
        local candidate = ac.getCar(candidateIndex)
        if candidate and candidate.isActive then
          local gap = distance2(car.position, candidate.position)
          if gap < bestDistance then
            bestDistance, bestTarget = gap, candidateIndex
          end
        end
      end
    end
  end
  if bestTarget ~= nil then
    carState.targetIndex = bestTarget
    carState.targetRefresh = runtime.time + 5.5
  end
  if carState.wallEscapeMode == "reverse" and
      type(physics) == "table" then
    if type(physics.setCarAutoShifter) == "function" then
      pcall(physics.setCarAutoShifter, carIndex, false)
    end
    if type(physics.engageGear) == "function" then
      local gearOK = pcall(physics.engageGear, carIndex, -1)
      if not gearOK then
        carState.wallEscapeMode = "turn"
        carState.wallEscapeSteer = openSide * 0.58
        carState.wallEscapeTimer = 0.95
        pcall(physics.setCarAutoShifter, carIndex, true)
      end
    end
  end
  logEvent("ARMAGEDDON_WALL_ESCAPE car=%d mode=%s front=%.2f left=%.2f right=%.2f rear=%.2f",
    carIndex, carState.wallEscapeMode, front, left, right, rear)
end

local function runWallEscape(carIndex, car, carState, dt)
  carState.wallEscapeTimer = math.max(0, safe(carState.wallEscapeTimer) - dt)

  if carState.wallEscapeMode == "reverse" then
    local dx = car.position.x - safe(carState.wallEscapeStartX, car.position.x)
    local dz = car.position.z - safe(carState.wallEscapeStartZ, car.position.z)
    local backedAway = math.sqrt(dx * dx + dz * dz) >= 2.8
    if backedAway then carState.wallEscapeTimer = 0 end
    if carState.wallEscapeTimer > 0 then
      setControls(carIndex, carState.wallEscapeSteer, 0.48, 0, 0)
    end
  else
    local speed = math.max(0, safe(car.speedMs))
    if speed > 5.0 then
      setControls(carIndex, carState.wallEscapeSteer, 0, 0.42, 0)
    else
      setControls(carIndex, carState.wallEscapeSteer, 0.30, 0, 0)
    end
  end

  if carState.wallEscapeTimer > 0 then return true end
  if type(physics) == "table" and type(physics.setCarAutoShifter) == "function" then
    pcall(physics.setCarAutoShifter, carIndex, true)
  end
  carState.wallEscapeMode = nil
  carState.wallEscapeSteer = 0
  carState.wallEscapeStartX = nil
  carState.wallEscapeStartZ = nil
  carState.stuckTime = 0
  carState.wallEscapeCooldown = math.max(
    safe(carState.wallEscapeCooldown), WALL_ESCAPE_COOLDOWN)
  carState.targetRefresh = 0
  logEvent("ARMAGEDDON_WALL_ESCAPE_END car=%d route_chase=%.1f",
    carIndex, math.max(0, carState.routeChaseUntil - runtime.time))
  return false
end

local function recoverBotIfNeeded(carIndex, car, carState, dt)
  carState.wallEscapeCooldown = math.max(0, safe(carState.wallEscapeCooldown) - dt)
  if safe(carState.wallEscapeTimer) > 0 then
    return runWallEscape(carIndex, car, carState, dt)
  end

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

  -- Detect the wall ahead early; side rays are used only to choose the clear
  -- escape direction, so a nearby side boundary cannot send the bot into a loop.
  if carState.wallEscapeCooldown <= 0 then
    local front, left, right, rear = senseNearbyWalls(car)
    local speed = math.max(0, safe(car.speedMs))
    local trackContact = safe(car.collidedWith, -1) == 0 and
      safe(car.collisionDepth) > 0.015
    local blockedAhead = front < WALL_DETECTION_DISTANCE * 0.72
    local wallStuck = speed < 7.0 or
      (trackContact and speed < 12.0) or carState.stuckTime > 0.35 or front < 2.8
    if ((trackContact or blockedAhead) and wallStuck) or
        carState.stuckTime > 0.35 then
      beginWallEscape(carIndex, car, carState, front, left, right, rear)
      return runWallEscape(carIndex, car, carState, dt)
    end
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
      carState.routeChaseUntil = 0
      logEvent("ARMAGEDDON_RECOVERY car=%d reason=%s health=%.1f",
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

local function routeChaseAim(car, target, carState)
  if runtime.time >= safe(carState.routeChaseUntil) then return nil, nil end
  local helpers, metrics = runtime.helpers, runtime.routeMetrics
  if not metrics or not helpers or
      type(helpers.findRouteDistanceAtPosition) ~= "function" or
      type(helpers.sampleSpawnRoute) ~= "function" then
    return nil, nil
  end

  local carDistance, carError =
    helpers.findRouteDistanceAtPosition(car.position, metrics, car.look)
  local targetDistance, targetError =
    helpers.findRouteDistanceAtPosition(target.position, metrics, target.look)
  if carDistance == nil or targetDistance == nil or
      safe(carError, 999) > 32 or safe(targetError, 999) > 32 then
    return nil, nil
  end

  local delta = targetDistance - carDistance
  if metrics.loop then
    delta = (delta + metrics.length * 0.5) % metrics.length - metrics.length * 0.5
  end
  local routeGap = math.abs(delta)
  if routeGap < 17 or distance2(car.position, target.position) < 15 then
    return nil, nil
  end

  local direction = delta >= 0 and 1 or -1
  carState.routeChaseSign = direction
  local lookAhead = clamp(routeGap * 0.28, 8, 21)
  local point = helpers.sampleSpawnRoute(metrics, carDistance + direction * lookAhead)
  if not point then return nil, nil end
  return point.x, point.z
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
  local routeAimX, routeAimZ = routeChaseAim(car, target, carState)
  if routeAimX and routeAimZ then
    aimX, aimZ = routeAimX, routeAimZ
  end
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
  -- Damaged bots keep their normal attack pace until health is critical.
  -- At critical health, reduce the requested speed slightly; do not brake hard.
  if carState.health <= CRITICAL_HEALTH_THRESHOLD then
    targetSpeed = math.min(targetSpeed, ATTACK_SPEED_MAX * CRITICAL_BOT_SPEED_RATIO)
  end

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
  if type(ui) ~= "table" or type(ui.onExclusiveHUD) ~= "function" or
      type(ui.projectPoint) ~= "function" then
    return false, "CSP не предоставляет постоянную отрисовку HUD или проекцию UI"
  end

  runtime.active = true
  runtime.cars = {}
  local playerCar = ac.getCar(0)
  local playerRestrictor = clamp(safe(playerCar and playerCar.restrictor, 0), 0, 20)
  runtime.player = {
    hits = 0, health = MAX_HEALTH, damage = 0, phase = "active", wait = 0,
    originalRestrictor = playerRestrictor, restrictorApplied = false,
    appliedRestrictor = nil, fireActive = false, fireAccum = 0
  }
  -- Clear any throttle/brake override left by the previous Armageddon controller
  -- version once, then leave the player's controls untouched during normal play.
  releaseControls(0)
  runtime.killBanner = nil
  runtime.fireEmitter = nil
  if ac.Particles and type(ac.Particles.Flame) == "function" then
    local flameOK, emitter = pcall(ac.Particles.Flame, {
      color = rgbm(1.0, 0.48, 0.08, 0.92),
      size = 0.68,
      temperatureMultiplier = 1.15,
      flameIntensity = 1.4
    })
    if flameOK then runtime.fireEmitter = emitter end
  end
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

  runtime.round = newRoundState()
  runtime.round.medkitSpawnTimer = randomRange(
    MEDKIT_FIRST_SPAWN_MIN, MEDKIT_FIRST_SPAWN_MAX)
  refreshBotRoster(sim, 0.016)
  ensureRoundParticipant(0, playerCar)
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
  -- This game-level HUD callback stays alive when the RoutePilot app window
  -- is collapsed or hidden. Returning false lets CSP continue its normal UI
  -- pass without requesting a second draw of every app window.
  local hudOK, hudHook = pcall(ui.onExclusiveHUD, function(mode)
    if mode == "game" then
      drawArmageddonScreenOverlay()
    end
    return false
  end)
  if hudOK then runtime.hudHook = hudHook end
  if not runtime.collisionHook or not runtime.hudHook then
    Armageddon.stop()
    return false, "Не удалось включить регистрацию столкновений или постоянную отрисовку HUD"
  end

  logEvent("ARMAGEDDON_MODE_ON bots=%d route=%s",
    #runtime.aiOrder, tostring(runtime.routeMetrics ~= nil))
  return true
end

local function emitFireForCar(carIndex, car, carState, dt)
  if not runtime.fireEmitter or not carState or not carState.fireActive or
      not car or not car.isActive or not car.position then return end
  carState.fireAccum = safe(carState.fireAccum) + dt
  if carState.fireAccum < 0.085 then return end
  carState.fireAccum = 0

  local fx, fz = normalize2(car.look and car.look.x or 0, car.look and car.look.z or 1)
  local position = vec3(
    car.position.x + fx * 0.62,
    car.position.y + math.max(0.55, safe(car.aabbCenter and car.aabbCenter.y) + 0.25),
    car.position.z + fz * 0.62)
  local velocity = car.velocity or vec3(0, 0, 0)
  local flameVelocity = vec3(safe(velocity.x), safe(velocity.y) + 1.25, safe(velocity.z))
  pcall(runtime.fireEmitter.emit, runtime.fireEmitter, position, flameVelocity, 4)
end

function Armageddon.update(sim, dt)
  if not runtime.active or not sim then return end
  dt = clamp(safe(dt, 0.016), 0.001, 0.05)
  runtime.time = runtime.time + dt
  runtime.playerProtection = math.max(0, runtime.playerProtection - dt)

  if runtime.round.phase == "playing" and runtime.time >= ROUND_DURATION then
    runtime.time = ROUND_DURATION
    runtime.round.endRequested = true
    runtime.round.endReason = "time"
  end
  if runtime.round.endRequested and runtime.round.phase == "playing" then
    beginRoundEnd(sim)
  end
  if runtime.round.phase == "stopping" or runtime.round.phase == "summary" then
    updateRoundFreeze(sim, dt)
    return
  end

  refreshBotRoster(sim, dt)
  clearPairCooldowns()
  updateMedkits(sim, dt)

  local playerCar = ac.getCar(0)
  if playerCar and playerCar.isActive then
    updateDeathState(0, playerCar, runtime.player, dt, true)
    emitFireForCar(0, playerCar, runtime.player, dt)
  end

  for _, carIndex in ipairs(runtime.aiOrder) do
    local car = ac.getCar(carIndex)
    local carState = runtime.cars[carIndex]
    if car and car.isActive and carState then
      local handled = updateDeathState(carIndex, car, carState, dt, false)
      emitFireForCar(carIndex, car, carState, dt)
      if not handled and carState.health > 0 then
        local recovered = recoverBotIfNeeded(carIndex, car, carState, dt)
        if not recovered then
          updateAttacker(carIndex, car, carState, sim, dt)
        end
      end
    end
  end

  updateRoundSurvival()
end

function Armageddon.stop()
  if not runtime.active then return end

  if runtime.collisionHook and runtime.collisionHook.dispose then
    pcall(runtime.collisionHook.dispose, runtime.collisionHook)
  end
  if runtime.nameTagHook and runtime.nameTagHook.dispose then
    pcall(runtime.nameTagHook.dispose, runtime.nameTagHook)
  end
  if runtime.hudHook and runtime.hudHook.dispose then
    pcall(runtime.hudHook.dispose, runtime.hudHook)
  end

  for carIndex, carState in pairs(runtime.cars) do
    releaseControls(carIndex)
    restoreRestrictor(carIndex, carState)
    if carState.wallEscapeMode and type(physics) == "table" and
        type(physics.setCarAutoShifter) == "function" then
      pcall(physics.setCarAutoShifter, carIndex, true)
    end
    local aggression = runtime.originalAggression[carIndex]
    if type(aggression) == "number" and aggression >= 0 and
        physics and physics.setAIAggression then
      pcall(physics.setAIAggression, carIndex, aggression)
    end
  end
  if runtime.player.phase ~= "active" then
    releaseControls(0)
  end
  restoreRestrictor(0, runtime.player)

  logEvent("ARMAGEDDON_MODE_OFF")
  runtime.active = false
  runtime.cars = {}
  runtime.player = { hits = 0, health = MAX_HEALTH, damage = 0, phase = "active", wait = 0,
    originalRestrictor = 0, restrictorApplied = false, appliedRestrictor = nil, fireActive = false }
  runtime.round = newRoundState()
  runtime.killBanner = nil
  runtime.fireEmitter = nil
  runtime.pairHitTimes = {}
  runtime.originalAggression = {}
  runtime.aiOrder = {}
  runtime.routeMetrics = nil
  runtime.helpers = nil
  runtime.collisionHook = nil
  runtime.nameTagHook = nil
  runtime.hudHook = nil
end

function Armageddon.isActive()
  return runtime.active
end

return Armageddon