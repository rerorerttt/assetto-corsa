-- RoutePilot/armageddon_controller.lua
-- Fully isolated Armageddon mode: pursuit attacks, collision health, death and respawn.
-- CSP APIs used here are defined in the repository's bundled Lua SDK.

local Armageddon = {}
local Locale = require("Core.Locale")
local Career = require("Modes.Armageddon.armageddon_career")

local MAX_HEALTH = 5
local HIT_COOLDOWN = 0.78
local MIN_IMPACT_SPEED = 1.35
local MIN_COLLISION_DEPTH = 0.007
local PLAYER_STOP_WAIT = 4.0
local BOT_STOP_WAIT = 1.35
local PLAYER_PROTECTION_TIME = 5.5
local TARGET_REFRESH_TIME = 3.2
local ATTACK_SPEED_MIN = 38.0
local ATTACK_SPEED_MAX = 64.0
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
local ROUND_DURATION = 180.0
local KILL_POINTS = 130
local DEATH_SCORE_PENALTY = 80
local DOUBLE_KILL_WINDOW = 8.5
local DOUBLE_KILL_BONUS = 50
local TRIPLE_KILL_BONUS = 100
local SURVIVAL_REWARD_INTERVAL = 10.0
local SURVIVAL_REWARD_POINTS = 8
local SURVIVAL_30_BONUS = 35
local SURVIVAL_60_BONUS = 70
local ROUND_STOP_FORCE_TIME = 3.0
local WALL_ESCAPE_DURATION = 1.55
local WALL_ESCAPE_COOLDOWN = 1.25
local WALL_DETECTION_DISTANCE = 6.5
local WALL_AVOIDANCE_LOOKAHEAD = 16.0
local STUCK_TELEPORT_TIME = 10.0
local OFF_ROUTE_TELEPORT_TIME = 10.0
local FLIP_RECOVERY_TIME = 10.0
local FORCED_PLAYER_PRIORITY_DISTANCE = 32.0
local BOT_ATTACK_DAMAGE_MULTIPLIER = 1.35
local BOT_VS_BOT_DAMAGE_MULTIPLIER = 1.85
local BOT_VS_BOT_SCORE_MULTIPLIER = 1.0
local EXPLOSION_KICK_DURATION = 0.30
local EXPLOSION_LAUNCH_SPEED = 5.0
local EXPLOSION_TORQUE_PER_MASS = 18.0
local COMBAT_DIALOGUE_DURATION = 6.4
local COMBAT_DIALOGUE_COOLDOWN = 2.8
local DRIFT_AWARD_SPEED = 12.5
local DRIFT_AWARD_ANGLE = math.rad(18.0)
local DRIFT_AWARD_HOLD = 1.7
local DRIFT_AWARD_COOLDOWN = 22.0
local GIF_ASSET_FOLDER = "Modes/Armageddon/Assets/Gifs"
local SUPPORTED_GIF_ASSET_EXTENSIONS = {
  gif = 1, png = 2, jpg = 3, jpeg = 4
}
local ACHIEVEMENT_ASSET_NAMES = {
  crash = true, drift = true, killer = true
}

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
    fireActive = false, fireAccum = 0, flipTimer = 0, stuckTime = 0,
    lastX = nil, lastZ = nil },
  killBanner = nil,
  fireEmitter = nil,
  playerFireEmitter = nil,
  explosionKicks = {},
  gifPlayers = {},
  gifAssetPaths = {},
  portraitAssetKeys = {},
  portraitAssetKeysByGender = { male = {}, female = {} },
  portraitNextIndexByGender = { male = 0, female = 0 },
  dialogue = nil,
  achievementBanner = nil,
  careerOpen = false,
  careerFocusRank = nil,
  careerDriverByCarIndex = {},
  dialogueCooldownUntil = 0,
  driftTime = 0,
  driftCooldownUntil = 0,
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
    endReason = nil, stopTimer = 0, frozen = {}, results = {}, highlights = {},
    commentary = nil, eventType = nil, eventText = nil, eventUntil = 0,
    eventTargetIndex = nil, eventReward = 150, nextEventAt = 26,
    eventsStarted = 0, doublePointsUntil = 0, difficultyPressure = 1.0,
    difficultyTimer = 1.0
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
    endReason = nil, stopTimer = 0, frozen = {}, results = {}, highlights = {},
    commentary = nil, eventType = nil, eventText = nil, eventUntil = 0,
    eventTargetIndex = nil, eventReward = 150, nextEventAt = 26,
    eventsStarted = 0, doublePointsUntil = 0, difficultyPressure = 1.0,
    difficultyTimer = 1.0
  }
end

local function getDriverName(carIndex, car)
  if carIndex == 0 then
    if car then
      local ok, name = pcall(function() return car:driverName() end)
      if ok and type(name) == "string" and name ~= "" then
        return Career.setPlayerName(name)
      end
    end
    return Career.getDriverName(Career.PLAYER_ID)
  end
  local careerId = runtime.careerDriverByCarIndex and runtime.careerDriverByCarIndex[carIndex]
  if careerId then return Career.getDriverName(careerId) end
  if car then
    local ok, name = pcall(function() return car:driverName() end)
    if ok and type(name) == "string" and name ~= "" then return name end
  end
  return string.format("Бот %02d", carIndex)
end

local function getDriverGender(carIndex)
  if carIndex == 0 then return Career.getDriverGender(Career.PLAYER_ID) end
  local careerId = runtime.careerDriverByCarIndex and runtime.careerDriverByCarIndex[carIndex]
  if careerId then return Career.getDriverGender(careerId) end
  return "male"
end

local function ensureRoundParticipant(carIndex, car)
  local scores = runtime.round and runtime.round.scores
  if not scores then return nil end
  if scores[carIndex] then
    if carIndex == 0 then scores[carIndex].name = getDriverName(0, car) end
    return scores[carIndex]
  end
  local entry = {
    index = carIndex, name = getDriverName(carIndex, car),
    points = 0, kills = 0, heals = 0, deaths = 0, bestSurvival = 0,
    playerKills = 0, revengeKills = 0, bountyKills = 0,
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

local function getCombatAssetFolderPath()
  local base = type(ac.dirname) == "function" and ac.dirname() or ""
  if type(base) == "string" and base ~= "" then
    return base:gsub("[\\/]+$", "") .. "/" .. GIF_ASSET_FOLDER
  end
  return GIF_ASSET_FOLDER
end

local function getCombatGifPlayer(key)
  runtime.gifPlayers = runtime.gifPlayers or {}
  local cached = runtime.gifPlayers[key]
  if cached then return cached end
  local asset = runtime.gifAssetPaths and runtime.gifAssetPaths[key]
  if not asset then return nil end

  if not asset.isGif then
    runtime.gifPlayers[key] = asset.path
    return asset.path
  end
  if type(ui) ~= "table" or type(ui.GIFPlayer) ~= "function" then return nil end

  local ok, created = pcall(ui.GIFPlayer, asset.path, true)
  if not ok or not created then
    logEvent("ARMAGEDDON_GIF_LOAD_FAILED key=%s path=%s", key, asset.path)
    return nil
  end
  created.keepRunning = false
  if type(created.pause) == "function" then
    pcall(created.pause, created)
  end
  runtime.gifPlayers[key] = created
  logEvent("ARMAGEDDON_GIF_READY key=%s path=%s", key, asset.path)
  return created
end

local function loadCombatGifPlayers()
  runtime.gifPlayers = {}
  runtime.gifAssetPaths = {}
  runtime.portraitAssetKeys = {}
  runtime.portraitAssetKeysByGender = { male = {}, female = {} }
  runtime.portraitNextIndexByGender = { male = 0, female = 0 }

  local folder = getCombatAssetFolderPath()
  local files = {}
  if type(io) == "table" and type(io.scanDir) == "function" then
    local ok, scanned = pcall(io.scanDir, folder, "*")
    if ok and type(scanned) == "table" then files = scanned end
  end

  local selected = {}
  for _, fileName in ipairs(files) do
    if type(fileName) == "string" then
      local stem, extension = fileName:match("^(.*)%.([^%.]+)$")
      extension = extension and extension:lower() or nil
      local priority = extension and SUPPORTED_GIF_ASSET_EXTENSIONS[extension] or nil
      if stem and priority then
        local lowerStem = stem:lower()
        local portraitNumber, femaleSuffix = lowerStem:match("^portrait_(%d+)(_f)$")
        if not portraitNumber then
          portraitNumber = lowerStem:match("^portrait_(%d+)$")
          femaleSuffix = ""
        end
        portraitNumber = tonumber(portraitNumber)
        local key = portraitNumber and ("portrait_" .. tostring(portraitNumber) .. (femaleSuffix or ""))
          or (ACHIEVEMENT_ASSET_NAMES[lowerStem] and lowerStem or nil)
        if key then
          local current = selected[key]
          if not current or priority < current.priority or
              (priority == current.priority and fileName < current.fileName) then
            selected[key] = {
              fileName = fileName,
              path = folder:gsub("[\\/]+$", "") .. "/" .. fileName,
              extension = extension,
              priority = priority
            }
          end
        end
      end
    end
  end

  -- Fall back to the original bundled GIF names if directory scanning is unavailable.
  if next(selected) == nil then
    local fallbackNames = {
      "portrait_1.jpeg", "portrait_2.jpg", "portrait_3.jpg", "portrait_4_f.jpg",
      "Crash.gif", "Drift.gif", "Killer.gif"
    }
    for _, fileName in ipairs(fallbackNames) do
      local stem, extension = fileName:match("^(.*)%.([^%.]+)$")
      local lowerStem = stem:lower()
      local portraitNumber, femaleSuffix = lowerStem:match("^portrait_(%d+)(_f)$")
      if not portraitNumber then
        portraitNumber = lowerStem:match("^portrait_(%d+)$")
        femaleSuffix = ""
      end
      portraitNumber = tonumber(portraitNumber)
      local key = portraitNumber and ("portrait_" .. tostring(portraitNumber) .. (femaleSuffix or ""))
        or (ACHIEVEMENT_ASSET_NAMES[lowerStem] and lowerStem or nil)
      if key then
        selected[key] = {
          fileName = fileName,
          path = GIF_ASSET_FOLDER .. "/" .. fileName,
          extension = extension:lower(),
          priority = SUPPORTED_GIF_ASSET_EXTENSIONS.gif
        }
      end
    end
  end

  local portraitNumbers = { male = {}, female = {} }
  for key, asset in pairs(selected) do
    asset.isGif = asset.extension == "gif"
    runtime.gifAssetPaths[key] = asset
    local number, femaleSuffix = key:match("^portrait_(%d+)(_f)$")
    if not number then
      number = key:match("^portrait_(%d+)$")
      femaleSuffix = ""
    end
    number = tonumber(number)
    if number then
      local gender = femaleSuffix == "_f" and "female" or "male"
      portraitNumbers[gender][#portraitNumbers[gender] + 1] = { number = number, key = key }
    end
  end
  for _, gender in ipairs({ "male", "female" }) do
    table.sort(portraitNumbers[gender], function(a, b) return a.number < b.number end)
    for _, portrait in ipairs(portraitNumbers[gender]) do
      runtime.portraitAssetKeys[#runtime.portraitAssetKeys + 1] = portrait.key
      runtime.portraitAssetKeysByGender[gender][#runtime.portraitAssetKeysByGender[gender] + 1] = portrait.key
      getCombatGifPlayer(portrait.key)
    end
  end

  local achievementCount = 0
  for key in pairs(ACHIEVEMENT_ASSET_NAMES) do
    if runtime.gifAssetPaths[key] then achievementCount = achievementCount + 1 end
  end
  logEvent("ARMAGEDDON_ASSETS_READY portraits=%d achievements=%d folder=%s",
    #runtime.portraitAssetKeys, achievementCount, folder)
end

local function getPortraitAssetKey(gender, careerId)
  if careerId and type(Career.getDriverPortraitKey) == "function" then
    local assignedKey = Career.getDriverPortraitKey(careerId)
    if assignedKey and runtime.gifAssetPaths[assignedKey] then return assignedKey end
    -- A career portrait is optional. Fall back to the available portrait pool
    -- instead of suppressing combat messages for an unassigned driver.
  end
  gender = gender == "female" and "female" or "male"
  local keys = runtime.portraitAssetKeysByGender and runtime.portraitAssetKeysByGender[gender] or {}
  -- Never substitute a male portrait for a female speaker or vice versa.
  if #keys == 0 then return nil end

  runtime.portraitNextIndexByGender = runtime.portraitNextIndexByGender or { male = 0, female = 0 }
  runtime.portraitNextIndexByGender[gender] = safe(runtime.portraitNextIndexByGender[gender], 0) + 1
  if runtime.portraitNextIndexByGender[gender] > #keys then
    runtime.portraitNextIndexByGender[gender] = 1
  end
  return keys[runtime.portraitNextIndexByGender[gender]]
end

local function startGifPlayer(key)
  local player = getCombatGifPlayer(key)
  if not player or type(player) == "string" then return end
  if type(player.rewind) == "function" then
    pcall(player.rewind, player)
  end
  if type(player.resume) == "function" then
    pcall(player.resume, player)
  end
end

local function chooseDialogue(lines)
  if type(lines) ~= "table" or #lines == 0 then return "" end
  return lines[math.random(1, #lines)]
end

local function showCombatDialogue(speakerIndex, title, message, achievementKey, priority, duration)
  if not runtime.active or not runtime.round or runtime.round.phase ~= "playing" then return false end

  -- The player never appears as a portrait or speaks through the AI dialogue panel.
  -- Player-only achievements use the dedicated banner, without exposing the player's name.
  if speakerIndex == 0 then
    if not achievementKey then return false end
    local captions = {
      drift = "ЭФФЕКТНЫЙ ДРИФТ",
      killer = tostring(title or "УНИЧТОЖЕНИЕ СОПЕРНИКА"),
      crash = "ЖЁСТКОЕ СТОЛКНОВЕНИЕ"
    }
    runtime.achievementBanner = {
      ownerIndex = 0,
      key = achievementKey,
      caption = captions[achievementKey] or tostring(title or "ДОСТИЖЕНИЕ"),
      startedAt = runtime.time,
      duration = 4.8
    }
    runtime.dialogue = nil
    runtime.dialogueCooldownUntil = runtime.time + 1.25
    startGifPlayer(achievementKey)
    logEvent("ARMAGEDDON_PLAYER_ACHIEVEMENT type=%s caption=%s",
      tostring(achievementKey), tostring(captions[achievementKey]))
    return true
  end

  local speakerCareerId = runtime.careerDriverByCarIndex and
    runtime.careerDriverByCarIndex[speakerIndex]
  -- A player career record must never be rendered as an AI portrait/name.
  if speakerCareerId == Career.PLAYER_ID then return false end

  priority = safe(priority, 1)
  local current = runtime.dialogue
  if current and runtime.time < current.startedAt + current.duration and priority < current.priority then
    return false
  end
  if runtime.time < safe(runtime.dialogueCooldownUntil) and priority < 5 then return false end

  local speakerCar = ac.getCar(speakerIndex)
  local speakerName = getDriverName(speakerIndex, speakerCar)
  -- Defensive identity check: even if a car-to-career mapping is missing,
  -- the human driver's real name must never leak into an AI portrait dialogue.
  if speakerName == Career.getDriverName(Career.PLAYER_ID) then return false end
  local portraitKey = getPortraitAssetKey(getDriverGender(speakerIndex), speakerCareerId)
  if not portraitKey or not runtime.gifAssetPaths or not runtime.gifAssetPaths[portraitKey] then
    return false
  end
  runtime.dialogue = {
    speakerIndex = speakerIndex,
    speakerName = speakerName,
    title = tostring(title or "В БОЮ"),
    message = tostring(message or ""),
    portraitKey = portraitKey,
    achievementKey = nil,
    startedAt = runtime.time,
    duration = clamp(safe(duration, COMBAT_DIALOGUE_DURATION), 3.0, 10.0),
    priority = priority
  }
  runtime.dialogueCooldownUntil = runtime.time + (priority >= 5 and 1.25 or COMBAT_DIALOGUE_COOLDOWN)
  startGifPlayer(portraitKey)
  logEvent("ARMAGEDDON_DIALOGUE speaker=%d title=%s achievement=none",
    speakerIndex, tostring(title))
  return true
end

local function updateDriftAchievement(car, dt)
  if not car or not car.isActive or runtime.player.phase ~= "active" then
    runtime.driftTime = math.max(0, safe(runtime.driftTime) - dt * 2.0)
    return
  end
  local velocity = car.velocity
  local speed = math.sqrt(safe(velocity and velocity.x) ^ 2 + safe(velocity and velocity.z) ^ 2)
  local drifting = false
  if speed >= DRIFT_AWARD_SPEED and car.look and safe(car.wheelsOutside) <= 2 then
    local fx, fz = normalize2(car.look.x, car.look.z)
    local vx, vz = normalize2(safe(velocity and velocity.x), safe(velocity and velocity.z))
    local slipAngle = math.abs(signedAngle(fx, fz, vx, vz))
    drifting = slipAngle >= DRIFT_AWARD_ANGLE and slipAngle <= math.rad(115.0)
  end
  if drifting then
    runtime.driftTime = safe(runtime.driftTime) + dt
  else
    runtime.driftTime = math.max(0, safe(runtime.driftTime) - dt * 2.0)
  end
  if runtime.driftTime >= DRIFT_AWARD_HOLD and runtime.time >= safe(runtime.driftCooldownUntil) then
    runtime.driftTime = 0
    runtime.driftCooldownUntil = runtime.time + DRIFT_AWARD_COOLDOWN
    showCombatDialogue(0, "ДРИФТ-МАНЁВР",
      chooseDialogue({
        "Вот это угол! Пусть соперники глотают дым.\n",
        "Красиво прошёл боком. Ни метра не отдал!\n",
        "Держу скольжение. Теперь попробуйте меня догнать.\n"
      }), "drift", 5, 6.8)
    addRoundHighlight("ДРИФТ-МАНЁВР: эффектное продолжительное скольжение", 5)
    logEvent("ARMAGEDDON_ACHIEVEMENT type=DRIFT speed=%.1f", speed)
  end
end

local function awardRoundKill(killerIndex, victimIndex)
  if type(killerIndex) ~= "number" or killerIndex < 0 or killerIndex == victimIndex then return end
  local entry = ensureRoundParticipant(killerIndex, ac.getCar(killerIndex))
  local victim = ensureRoundParticipant(victimIndex, ac.getCar(victimIndex))
  if not entry or not victim then return end

  entry.kills = entry.kills + 1
  if victimIndex == 0 then entry.playerKills = safe(entry.playerKills) + 1 end
  local killerCareerId = killerIndex == 0 and Career.PLAYER_ID or runtime.careerDriverByCarIndex[killerIndex]
  local victimCareerId = victimIndex == 0 and Career.PLAYER_ID or runtime.careerDriverByCarIndex[victimIndex]
  if killerCareerId and victimCareerId then
    pcall(Career.recordElimination, killerCareerId, victimCareerId)
  end

  local round = runtime.round
  if killerIndex == 0 and round.careerContract and
      round.careerContract.id == "bounty" and
      round.careerContract.targetDriverId == victimCareerId then
    round.careerContract.completed = true
  end
  local aiVsAiKill = killerIndex > 0 and victimIndex > 0
  local duelMultiplier = aiVsAiKill and BOT_VS_BOT_SCORE_MULTIPLIER or 1.0
  local eventMultiplier = round.doublePointsUntil > runtime.time and 2 or 1
  local award = math.floor(KILL_POINTS * eventMultiplier * duelMultiplier + 0.5)
  entry.points = entry.points + award

  if runtime.time - entry.lastKillAt <= DOUBLE_KILL_WINDOW then
    entry.killStreak = entry.killStreak + 1
  else
    entry.killStreak = 1
  end
  entry.lastKillAt = runtime.time

  addRoundHighlight(string.format("%s уничтожил %s  +%d",
    entry.name, victim.name, award), 2)
  if aiVsAiKill then
    addRoundHighlight(string.format("БОНУС ЗА БОЙ БОТОВ: %s  ×%.1f",
      entry.name, duelMultiplier), 3)
  end
  if eventMultiplier > 1 then
    addRoundHighlight("ДВОЙНЫЕ ОЧКИ: " .. entry.name, 5)
  end

  -- Bot-on-bot eliminations remain meaningful but cannot snowball through streak bonuses.
  local streakScale = 1.0
  if entry.killStreak == 2 then
    local bonus = math.floor(DOUBLE_KILL_BONUS * streakScale + 0.5)
    entry.points = entry.points + bonus
    addRoundHighlight("ДВОЙНОЕ УБИЙСТВО! " .. entry.name, 5)
  elseif entry.killStreak == 3 then
    local bonus = math.floor(TRIPLE_KILL_BONUS * streakScale + 0.5)
    entry.points = entry.points + bonus
    addRoundHighlight("ТРОЙНОЕ УБИЙСТВО! " .. entry.name, 6)
  elseif entry.killStreak == 4 then
    local bonus = math.floor(150 * streakScale + 0.5)
    entry.points = entry.points + bonus
    addRoundHighlight("RAMPAGE! ЧЕТВЁРТОЕ УБИЙСТВО ПОДРЯД: " .. entry.name, 7)
  elseif entry.killStreak >= 5 then
    local bonus = math.floor(200 * streakScale + 0.5)
    entry.points = entry.points + bonus
    addRoundHighlight("НЕОСТАНОВИМЫЙ: " .. entry.name ..
      " — " .. tostring(entry.killStreak) .. " УБИЙСТВ ПОДРЯД", 7)
  end

  local killerState = killerIndex > 0 and runtime.cars[killerIndex] or nil
  if killerState and killerState.revengeTargetIndex == victimIndex and
      runtime.time <= safe(killerState.revengeUntil) then
    entry.revengeKills = safe(entry.revengeKills) + 1
    entry.points = entry.points + 90
    addRoundHighlight("МЕСТЬ СОВЕРШЕНА: " .. entry.name .. "  +90", 6)
    killerState.revengeTargetIndex = nil
    killerState.revengeUntil = 0
  end

  if round.eventType == "bounty" and
      round.eventTargetIndex == victimIndex and runtime.time <= safe(round.eventUntil) then
    local bonus = safe(round.eventReward, 150)
    entry.bountyKills = safe(entry.bountyKills) + 1
    entry.points = entry.points + bonus
    addRoundHighlight(string.format("КОНТРАКТ ВЫПОЛНЕН: %s  +%d", entry.name, bonus), 7)
    round.eventType = nil
    round.eventTargetIndex = nil
    round.eventText = nil
    round.eventUntil = runtime.time
  end

  local destroyer = entry.killStreak >= 3
  local playerAchievementTitle = entry.killStreak >= 5 and
    ("НЕОСТАНОВИМЫЙ  ×" .. tostring(entry.killStreak)) or
    entry.killStreak == 4 and "ЧЕТВЁРТОЕ УБИЙСТВО ПОДРЯД" or
    entry.killStreak == 3 and "ТРОЙНОЕ УБИЙСТВО" or
    entry.killStreak == 2 and "ДВОЙНОЕ УБИЙСТВО" or
    "УНИЧТОЖЕНИЕ СОПЕРНИКА"
  local dialogueTitle = killerIndex == 0 and playerAchievementTitle or
    (destroyer and ("РАЗРУШИТЕЛЬ  ×" .. tostring(entry.killStreak)) or "ЛИКВИДАЦИЯ")
  showCombatDialogue(killerIndex, dialogueTitle,
    chooseDialogue(destroyer and {
      "Три подряд! Кто-нибудь вообще собирается меня остановить?\n",
      "Это уже не гонка, это зачистка трассы. Следующий!\n",
      "Соперники заканчиваются быстрее, чем круги.\n"
    } or {
      "Минус один соперник. Не сбавляем темп.\n",
      "Чистая работа. Кто следующий в списке?\n",
      "Он сам выбрал не ту траекторию.\n"
    }), killerIndex == 0 and "killer" or nil, destroyer and 7 or 6, 6.8)

  logEvent("ARMAGEDDON_SCORE_KILL killer=%d victim=%d ai_vs_ai=%s duel_multiplier=%.2f points=%d streak=%d",
    killerIndex, victimIndex, tostring(aiVsAiKill), duelMultiplier,
    entry.points, entry.killStreak)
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
      local isBot = carIndex > 0
      local intervalAward = SURVIVAL_REWARD_POINTS
      while survived >= entry.nextSurvivalReward do
        entry.points = entry.points + intervalAward
        entry.nextSurvivalReward = entry.nextSurvivalReward + SURVIVAL_REWARD_INTERVAL
      end
      if survived >= 30 and not entry.survival30Awarded then
        entry.survival30Awarded = true
        local award = SURVIVAL_30_BONUS
        entry.points = entry.points + award
        addRoundHighlight(string.format("%s продержался 30 секунд  +%d",
          entry.name, award), 3)
      end
      if survived >= 60 and not entry.survival60Awarded then
        entry.survival60Awarded = true
        local award = SURVIVAL_60_BONUS
        entry.points = entry.points + award
        addRoundHighlight(string.format("%s долго выживал — 60 секунд!  +%d",
          entry.name, award), 4)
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

local BOT_TACTICAL_ROLES = {
  "ram", "flank_left", "flank_right", "intercept", "rear_hunter"
}

local function newBotState(carIndex, car)
  local ordinal = #runtime.aiOrder + 1
  local role = BOT_TACTICAL_ROLES[((ordinal - 1) % #BOT_TACTICAL_ROLES) + 1]

  runtime.cars[carIndex] = {
    hits = 0, health = MAX_HEALTH, damage = 0, phase = "active", wait = 0,
    originalRestrictor = clamp(safe(car and car.restrictor, 0), 0, 20),
    restrictorApplied = false, appliedRestrictor = nil,
    fireActive = false, fireAccum = 0,
    wallEscapeTimer = 0, wallEscapeCooldown = 0, wallEscapeMode = nil,
    wallEscapeSteer = 0, wallEscapeSide = 0, wallEscapeFailures = 0,
    wallEscapeStartX = nil, wallEscapeStartZ = nil,
    wallAvoidanceTimer = 0, wallAvoidanceSide = 0, flipTimer = 0,
    routeChaseUntil = 0, steer = 0, targetIndex = nil, targetRefresh = 0,
    role = role, baseRole = role, attackPlannedRole = nil,
    brakeHold = 0, retireTimer = 0,
    stuckTime = 0, offRouteTime = 0, routeCheckTimer = 0,
    lastX = car and car.position and car.position.x or nil,
    lastZ = car and car.position and car.position.z or nil,
    ordinal = ordinal, attackTargetIndex = nil,
    attackBestDistance = math.huge, attackNoProgressTimer = 0,
    attackReplans = 0, revengeTargetIndex = nil, revengeUntil = 0,
    lastCombatAt = runtime.time, outOfCombatReplanAt = runtime.time + 18.0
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

local function emitExplosionForCar(carIndex, car)
  if not car or not car.isActive or not car.position then return end

  local centerY = math.max(0.55, safe(car.aabbCenter and car.aabbCenter.y) + 0.42)
  local position = vec3(car.position.x, car.position.y + centerY, car.position.z)
  local velocity = car.velocity or vec3(0, 0, 0)
  local burstVelocity = vec3(
    safe(velocity.x) * 0.18,
    math.max(2.6, safe(velocity.y) + 2.6),
    safe(velocity.z) * 0.18)

  if runtime.explosionFlameEmitter and
      type(runtime.explosionFlameEmitter.emit) == "function" then
    pcall(runtime.explosionFlameEmitter.emit,
      runtime.explosionFlameEmitter, position, burstVelocity, 14)
  end
  if runtime.explosionSparksEmitter and
      type(runtime.explosionSparksEmitter.emit) == "function" then
    pcall(runtime.explosionSparksEmitter.emit,
      runtime.explosionSparksEmitter, position, burstVelocity, 30)
  end
  if runtime.explosionSmokeEmitter and
      type(runtime.explosionSmokeEmitter.emit) == "function" then
    pcall(runtime.explosionSmokeEmitter.emit,
      runtime.explosionSmokeEmitter, position, burstVelocity, 12)
  end

  local kickStarted = false
  if canWritePhysicsChanges() and
      type(physics.setCarVelocity) == "function" then
    local launchVelocity = vec3(
      safe(velocity.x),
      clamp(safe(velocity.y) + EXPLOSION_LAUNCH_SPEED, EXPLOSION_LAUNCH_SPEED, 8.0),
      safe(velocity.z))
    local launchOK = pcall(physics.setCarVelocity, carIndex, launchVelocity)
    if launchOK and type(physics.addForce) == "function" then
      if type(physics.awakeCar) == "function" then
        pcall(physics.awakeCar, carIndex)
      end
      runtime.explosionKicks[carIndex] = {
        remaining = EXPLOSION_KICK_DURATION,
        mass = clamp(safe(car.mass, 1200), 450, 3500),
        side = carIndex % 2 == 0 and 1 or -1
      }
      kickStarted = true
    end
  end

  logEvent("ARMAGEDDON_EXPLOSION car=%d particles=%s physical_kick=%s",
    carIndex, tostring(runtime.explosionFlameEmitter ~= nil or
      runtime.explosionSparksEmitter ~= nil or runtime.explosionSmokeEmitter ~= nil),
    tostring(kickStarted))
end

local function updateExplosionKick(carIndex, car, dt)
  local kick = runtime.explosionKicks[carIndex]
  if not kick then return end
  if not car or not car.isActive or type(physics) ~= "table" or
      type(physics.addForce) ~= "function" then
    runtime.explosionKicks[carIndex] = nil
    return
  end

  local kickDt = math.min(dt, safe(kick.remaining))
  if kickDt <= 0 then
    runtime.explosionKicks[carIndex] = nil
    return
  end
  local impulse = kick.mass * EXPLOSION_TORQUE_PER_MASS * kickDt
  local side = kick.side
  local rearPoint = vec3(side * 0.34, 0, -1.12)
  local frontPoint = vec3(-side * 0.34, 0, 1.12)
  local upwardForce = vec3(0, impulse, 0)
  local downwardForce = vec3(0, -impulse, 0)

  -- Equal and opposite vertical forces create a short pitching/rolling couple
  -- without adding another large vertical impulse to the launch velocity.
  pcall(physics.addForce, carIndex, rearPoint, true, upwardForce, false, -1)
  pcall(physics.addForce, carIndex, frontPoint, true, downwardForce, false, -1)

  kick.remaining = math.max(0, safe(kick.remaining) - kickDt)
  if kick.remaining <= 0 then
    runtime.explosionKicks[carIndex] = nil
  end
end

local function damageCar(carIndex, sourceIndex, amount)
  local carState = carIndex == 0 and runtime.player or runtime.cars[carIndex]
  if not carState or carState.phase ~= "active" or carState.health <= 0 then return end
  amount = clamp(safe(amount), 0, MAX_HEALTH)
  if amount < 0.06 then return end

  carState.hits = safe(carState.hits) + 1
  if carIndex > 0 then carState.lastCombatAt = runtime.time end
  if sourceIndex > 0 and runtime.cars[sourceIndex] then
    runtime.cars[sourceIndex].lastCombatAt = runtime.time
  end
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
    if carIndex > 0 and type(sourceIndex) == "number" and sourceIndex >= 0 and
        sourceIndex ~= carIndex then
      carState.revengeTargetIndex = sourceIndex
      carState.revengeUntil = runtime.time + 32.0
    end
    emitExplosionForCar(carIndex, ac.getCar(carIndex))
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
  if runtime.cars[carIndex] then
    runtime.cars[carIndex].lastCombatAt = runtime.time
  end
  if runtime.cars[otherIndex] then
    runtime.cars[otherIndex].lastCombatAt = runtime.time
  end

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

  local impactDamage = clamp((relativeImpact - MIN_IMPACT_SPEED) / 7.0, 0.16, 1.65)
  local aiVsAiCollision = carIndex > 0 and otherIndex > 0
  local duelDamageMultiplier = aiVsAiCollision
    and BOT_VS_BOT_DAMAGE_MULTIPLIER or 1.0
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
  if damageA > 0.05 then
    local pressure = safe(runtime.round and runtime.round.difficultyPressure, 1.0)
    local sourceMultiplier = otherIndex > 0
      and BOT_ATTACK_DAMAGE_MULTIPLIER * pressure or 1.0
    damageCar(carIndex, otherIndex,
      damageA * sourceMultiplier * duelDamageMultiplier)
  end
  if damageB > 0.05 then
    local pressure = safe(runtime.round and runtime.round.difficultyPressure, 1.0)
    local sourceMultiplier = carIndex > 0
      and BOT_ATTACK_DAMAGE_MULTIPLIER * pressure or 1.0
    damageCar(otherIndex, carIndex,
      damageB * sourceMultiplier * duelDamageMultiplier)
  end
  if relativeImpact >= 13.5 then
    local speakerIndex = approachA >= approachB and carIndex or otherIndex
    showCombatDialogue(speakerIndex,
      relativeImpact >= 20.0 and "ЖЁСТКАЯ АВАРИЯ" or "БОЕВОЙ КОНТАКТ",
      chooseDialogue(relativeImpact >= 20.0 and {
        "Вот это был удар! Кузов ещё звенит.\n",
        "Серьёзный контакт. Но я всё ещё в строю.\n",
        "Отличный таран. Только в следующий раз попробуй точнее.\n"
      } or {
        "Смотри в зеркала — я уже рядом.\n",
        "Не расслабляйся. Это был только первый контакт.\n",
        "Так и будем разговаривать — бамперами?\n"
      }), relativeImpact >= 20.0 and "crash" or nil, 3, 5.8)
  end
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
  -- Fixed screen-space dimensions: projected world position is only an anchor;
  -- camera distance never participates in marker width, height or font size.
  local width, panelHeight, barHeight = 112, 22, 7
  local labelFontSize = 11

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
            labelFontSize, vec2(left + 4, top + 1), vec2(left + width - 4, top + 13),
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
  local isRussian = Locale.get() == "Ru"
  -- Keep the original 76 px lettering in both languages; widen the English
  -- banner to fit the complete word instead of shrinking its font.
  local width, height = (isRussian and 330 or 520) * scale, 94 * scale
  local left = (screen.x - width) * 0.5
  local top = screen.y * 0.19

  ui.drawRectFilled(vec2(left, top), vec2(left + width, top + height),
    rgbm(0.008, 0.035, 0.016, 0.78 * fade), 9)
  ui.drawRect(vec2(left, top), vec2(left + width, top + height),
    rgbm(0.12, 0.95, 0.28, 0.92 * fade), 9, nil, 2)
  local killLabel = isRussian and "УБИЛ!" or "KILLED!"
  local killFontSize = math.floor(76 * scale)
  ui.dwriteDrawTextClipped(killLabel, killFontSize,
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

  local commentary = round and round.commentary or ""
  if commentary ~= "" then
    ui.dwriteDrawTextClipped(commentary, 12 * scale,
      vec2(panelX + 18, panelY + 94),
      vec2(panelX + panelWidth - 18, panelY + 120),
      ui.Alignment.Center, ui.Alignment.Center, false,
      rgbm(1.0, 0.78, 0.36, 1))
  end
  local tableTop = panelY + 126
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

  local maxRows = math.min(8,
    math.max(3, math.floor((panelHeight - 390 * scale) / (31 * scale))))
  local visibleResults = {}
  local playerResultIndex = nil
  for i = 1, #results do
    if results[i].index == 0 then playerResultIndex = i; break end
  end
  local visibleCount = math.min(#results, maxRows)
  if playerResultIndex and playerResultIndex > visibleCount then
    for i = 1, math.max(0, visibleCount - 1) do
      visibleResults[#visibleResults + 1] = { result = results[i], place = i }
    end
    visibleResults[#visibleResults + 1] = {
      result = results[playerResultIndex], place = playerResultIndex
    }
  else
    for i = 1, visibleCount do
      visibleResults[#visibleResults + 1] = { result = results[i], place = i }
    end
  end
  maxRows = #visibleResults
  local rowHeight = 31 * scale
  for row = 1, maxRows do
    local item = visibleResults[row].result
    local y = tableTop + 31 * scale + (row - 1) * rowHeight
    if row % 2 == 0 then
      ui.drawRectFilled(vec2(panelX + 10, y),
        vec2(panelX + panelWidth - 10, y + rowHeight),
        rgbm(0.10, 0.16, 0.12, 0.36), 3)
    end
    local cells = {
      tostring(visibleResults[row].place), item.name,
      tostring(item.kills), tostring(item.heals),
      tostring(item.deaths), tostring(item.points)
    }
    x = panelX + 12 * scale
    for col = 1, #headers do
      local width = headers[col][2]
      local color = item.index == 0 and rgbm(0.35, 0.85, 1.0, 1)
        or (visibleResults[row].place == 1 and rgbm(0.55, 1.0, 0.64, 1)
        or rgbm(0.92, 0.95, 0.93, 1))
      ui.dwriteDrawTextClipped(cells[col], 12 * scale,
        vec2(x, y), vec2(x + width, y + rowHeight),
        col == 2 and ui.Alignment.Start or ui.Alignment.Center,
        ui.Alignment.Center, false, color)
      x = x + width
    end
  end
  if #results > maxRows then
    ui.dwriteDrawTextClipped(
      string.format("Показаны %d участников из %d; результат игрока включён", maxRows, #results),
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

  local pulse = 0.5 + 0.5 * math.sin(runtime.time * 4.0)
  local buttonScale = 0.92 + pulse * 0.16
  local careerWidth = math.min(420 * scale * buttonScale, panelWidth - 64 * scale)
  local careerHeight = 62 * scale * buttonScale
  local careerX = panelX + (panelWidth - careerWidth) * 0.5
  local careerY = panelY + panelHeight - 142 * scale
  local glow = (7 + pulse * 10) * scale

  ui.drawRectFilled(
    vec2(careerX - glow, careerY - glow * 0.65),
    vec2(careerX + careerWidth + glow, careerY + careerHeight + glow * 0.65),
    rgbm(0.08, 0.85, 0.22, 0.10 + pulse * 0.20), 14 * scale)
  ui.drawRect(
    vec2(careerX - glow * 0.35, careerY - glow * 0.25),
    vec2(careerX + careerWidth + glow * 0.35, careerY + careerHeight + glow * 0.25),
    rgbm(0.30, 1.0, 0.46, 0.30 + pulse * 0.42), 12 * scale, nil, 2 * scale)

  ui.setCursor(vec2(careerX, careerY))
  ui.pushStyleColor(ui.StyleColor.Button,
    rgbm(0.055, 0.34 + pulse * 0.16, 0.12, 0.99))
  ui.pushStyleColor(ui.StyleColor.ButtonHovered,
    rgbm(0.08, 0.60 + pulse * 0.16, 0.20, 1.0))
  ui.pushStyleColor(ui.StyleColor.ButtonActive,
    rgbm(0.035, 0.25, 0.09, 1.0))
  local careerClicked = ui.button("КАРЬЕРА", vec2(careerWidth, careerHeight))
  ui.popStyleColor(3)
  if careerClicked then
    runtime.careerOpen = true
    runtime.careerFocusRank = Career.getView().playerRank
  end

  local continueWidth = math.min(250 * scale, panelWidth - 64 * scale)
  local continueHeight = 38 * scale
  local continueX = panelX + (panelWidth - continueWidth) * 0.5
  local continueY = panelY + panelHeight - 48 * scale
  ui.drawRectFilled(
    vec2(continueX - 3 * scale, continueY + 2 * scale),
    vec2(continueX + continueWidth + 3 * scale, continueY + continueHeight + 4 * scale),
    rgbm(0, 0, 0, 0.72), 8 * scale)
  ui.drawRectFilled(
    vec2(continueX, continueY),
    vec2(continueX + continueWidth, continueY + continueHeight),
    rgbm(0.12, 0.18, 0.13, 0.98), 7 * scale)
  ui.drawRect(
    vec2(continueX, continueY),
    vec2(continueX + continueWidth, continueY + continueHeight),
    rgbm(0.72, 0.56, 0.27, 0.95), 7 * scale, nil, 1.5 * scale)
  ui.setCursor(vec2(continueX, continueY))
  ui.pushStyleColor(ui.StyleColor.Button, rgbm(0.12, 0.18, 0.13, 0.98))
  ui.pushStyleColor(ui.StyleColor.ButtonHovered, rgbm(0.22, 0.32, 0.21, 1.0))
  ui.pushStyleColor(ui.StyleColor.ButtonActive, rgbm(0.07, 0.12, 0.08, 1.0))
  local continueClicked = ui.button("ПРОДОЛЖИТЬ", vec2(continueWidth, continueHeight))
  ui.popStyleColor(3)
  if continueClicked and restartRound then restartRound() end
end

local function drawCareerScreen(screen)
  local view = Career.getView()
  local scale = clamp(math.min(screen.x / 1600, screen.y / 1000), 0.70, 1.0)
  local panelWidth = math.min(screen.x - 24, 1530 * scale)
  local panelHeight = math.min(screen.y - 24, 930 * scale)
  local panelX = (screen.x - panelWidth) * 0.5
  local panelY = (screen.y - panelHeight) * 0.5
  local leftX = panelX + 22 * scale
  local leftWidth = panelWidth * 0.535
  local rightX = leftX + leftWidth + 26 * scale
  local rightWidth = panelX + panelWidth - 22 * scale - rightX

  ui.drawRectFilled(vec2(0, 0), screen, rgbm(0, 0, 0, 0.86))
  ui.drawRectFilled(vec2(panelX - 7 * scale, panelY - 7 * scale),
    vec2(panelX + panelWidth + 7 * scale, panelY + panelHeight + 7 * scale),
    rgbm(0.02, 0.10, 0.05, 0.42), 16)
  ui.drawRectFilled(vec2(panelX, panelY),
    vec2(panelX + panelWidth, panelY + panelHeight),
    rgbm(0.012, 0.019, 0.025, 0.995), 12)
  ui.drawRect(vec2(panelX, panelY),
    vec2(panelX + panelWidth, panelY + panelHeight),
    rgbm(0.18, 0.95, 0.34, 0.96), 12, nil, 2)

  local glow = 0.5 + 0.5 * math.sin(runtime.time * 2.8)
  ui.drawRectFilled(vec2(panelX + 1, panelY + 1),
    vec2(panelX + panelWidth - 1, panelY + 7 * scale),
    rgbm(0.18, 0.95, 0.34, 0.28 + glow * 0.30), 3)
  ui.dwriteDrawTextClipped("АРМАГЕДДОН  /  КАРЬЕРА", 27 * scale,
    vec2(panelX + 24 * scale, panelY + 15 * scale),
    vec2(panelX + panelWidth - 24 * scale, panelY + 52 * scale),
    ui.Alignment.Center, ui.Alignment.Center, false, rgbm(0.55, 1.0, 0.65, 1))
  ui.dwriteDrawTextClipped(
    string.format("ПОЗИЦИЯ   #%02d / 21   РЕЙТИНГ   %d   ЗАЕЗДЫ   %d   КОНТРАКТЫ   %d   СЕРИЯ   %d",
      view.playerRank, view.playerRating, view.rounds,
      view.contractWins or 0, view.contractStreak or 0), 13.5 * scale,
    vec2(panelX + 24 * scale, panelY + 55 * scale),
    vec2(panelX + panelWidth - 24 * scale, panelY + 84 * scale),
    ui.Alignment.Center, ui.Alignment.Center, false, rgbm(1.0, 0.83, 0.48, 1))

  local sectionY = panelY + 104 * scale
  ui.dwriteDrawTextClipped("РЕЙТИНГ 21 УЧАСТНИКА", 16 * scale,
    vec2(leftX, sectionY), vec2(leftX + leftWidth - 34 * scale, sectionY + 28 * scale),
    ui.Alignment.Start, ui.Alignment.Center, false, rgbm(0.64, 1.0, 0.70, 1))
  ui.dwriteDrawTextClipped("№ 1 — ВЕРШИНА", 10.5 * scale,
    vec2(leftX + leftWidth - 190 * scale, sectionY + 2 * scale),
    vec2(leftX + leftWidth - 30 * scale, sectionY + 25 * scale),
    ui.Alignment.End, ui.Alignment.Center, false, rgbm(0.65, 0.74, 0.69, 1))

  local listTop = sectionY + 34 * scale
  local listBottom = panelY + panelHeight - 66 * scale
  local listHeight = math.max(80 * scale, listBottom - listTop)
  local rowHeight = 76 * scale
  local visibleRows = math.max(2, math.min(21, math.floor(listHeight / rowHeight)))
  local scrollRows = visibleRows
  local maxFirst = math.max(1, 21 - scrollRows + 1)
  local focusRank = clamp(math.floor(safe(runtime.careerFocusRank, view.playerRank) + 0.5), 1, 21)

  -- The thumb represents an absolute championship position: #1 at the top, #21 at the bottom.
  local trackX = leftX + leftWidth - 25 * scale
  local trackWidth = 19 * scale
  ui.drawRectFilled(vec2(trackX + 5 * scale, listTop),
    vec2(trackX + 14 * scale, listTop + listHeight), rgbm(0.13, 0.18, 0.17, 0.96), 5)
  ui.setCursor(vec2(trackX, listTop))
  ui.invisibleButton("##career_vertical_rank_scroll", vec2(trackWidth, listHeight))
  local trackMin = ui.itemRectMin()
  local trackMax = ui.itemRectMax()
  local trackHovered = ui.itemHovered()
  local trackActive = ui.itemActive()
  local mouse = ui.mouseLocalPos()
  if trackActive then
    local thumbHeight = math.max(48 * scale, listHeight * 0.105)
    local travel = math.max(1, listHeight - thumbHeight)
    local fraction = clamp((mouse.y - trackMin.y - thumbHeight * 0.5) / travel, 0, 1)
    focusRank = math.floor(1 + fraction * 20 + 0.5)
  end
  local mouseInList = mouse.x >= leftX and mouse.x <= trackX and
    mouse.y >= listTop and mouse.y <= listTop + listHeight
  if trackHovered or mouseInList then
    local wheel = ui.mouseWheel()
    if wheel ~= 0 then focusRank = clamp(focusRank - math.floor(wheel * 4 + 0.5), 1, 21) end
  end
  runtime.careerFocusRank = focusRank

  local firstRank = clamp(focusRank - math.floor((scrollRows - 1) * 0.5), 1, maxFirst)
  local visibleRanks = {}
  -- The player occupies the real championship position in the same continuous
  -- scroll as every opponent. Highlighting is purely visual; no pinned row.
  for rank = firstRank, math.min(21, firstRank + scrollRows - 1) do
    visibleRanks[#visibleRanks + 1] = rank
  end
  local thumbHeight = math.max(48 * scale, listHeight * 0.105)
  local thumbTravel = math.max(1, listHeight - thumbHeight)
  local thumbTop = listTop + ((focusRank - 1) / 20) * thumbTravel
  ui.drawRectFilled(vec2(trackX + 1 * scale, thumbTop),
    vec2(trackX + trackWidth - 1 * scale, thumbTop + thumbHeight),
    rgbm(0.18, 0.95, 0.38, 0.98), 6)
  ui.drawRect(vec2(trackX + 1 * scale, thumbTop),
    vec2(trackX + trackWidth - 1 * scale, thumbTop + thumbHeight),
    rgbm(0.72, 1.0, 0.78, 1), 6, nil, 1)
  ui.dwriteDrawTextClipped("1", 10 * scale,
    vec2(trackX - 2 * scale, listTop - 18 * scale),
    vec2(trackX + trackWidth + 2 * scale, listTop - 2 * scale),
    ui.Alignment.Center, ui.Alignment.Center, false, rgbm(0.65, 1.0, 0.7, 1))
  ui.dwriteDrawTextClipped("21", 10 * scale,
    vec2(trackX - 8 * scale, listTop + listHeight + 2 * scale),
    vec2(trackX + trackWidth + 8 * scale, listTop + listHeight + 18 * scale),
    ui.Alignment.Center, ui.Alignment.Center, false, rgbm(0.65, 1.0, 0.7, 1))

  local rowsRight = trackX - 12 * scale
  for rowIndex = 1, #visibleRanks do
    local rank = visibleRanks[rowIndex]
    local item = view.ranking[rank]
    if item then
      local y = listTop + (rowIndex - 1) * rowHeight
      local rowMin = vec2(leftX, y)
      local rowMax = vec2(rowsRight, y + rowHeight - 5 * scale)
      local isPlayer = item.player
      local movement = isPlayer and (view.lastReport and
        (view.lastReport.rankBefore - view.lastReport.rankAfter) or 0) or 0
      if isPlayer then
        local pulse = 0.5 + 0.5 * math.sin(runtime.time * 5.0)
        ui.drawRectFilled(rowMin, rowMax, rgbm(0.10, 0.22, 0.14, 0.96), 7)
        ui.drawRect(rowMin, rowMax, rgbm(0.22, 1.0, 0.42, 0.65 + pulse * 0.32), 7, nil, 2)
      elseif rank <= 10 then
        ui.drawRectFilled(rowMin, rowMax, rgbm(0.12, 0.10, 0.055, 0.70), 7)
      elseif rank % 2 == 0 then
        ui.drawRectFilled(rowMin, rowMax, rgbm(0.055, 0.075, 0.085, 0.80), 7)
      end

      local portraitSize = 62 * scale
      local portraitMin = vec2(leftX + 8 * scale, y + 5 * scale)
      local portraitMax = vec2(portraitMin.x + portraitSize, portraitMin.y + portraitSize)
      ui.drawRectFilled(portraitMin, portraitMax, rgbm(0.001, 0.002, 0.003, 1), 4)
      ui.drawRect(portraitMin, portraitMax,
        isPlayer and rgbm(0.35, 1.0, 0.48, 1) or
          (rank <= 10 and rgbm(0.83, 0.64, 0.25, 0.9) or rgbm(0.27, 0.34, 0.32, 1)),
        4, nil, isPlayer and 2 or 1)
      ui.dwriteDrawTextClipped(string.format("#%02d", rank), 17 * scale,
        vec2(leftX + 78 * scale, y + 7 * scale),
        vec2(leftX + 130 * scale, y + 36 * scale),
        ui.Alignment.Start, ui.Alignment.Center, false,
        isPlayer and rgbm(0.55, 1.0, 0.64, 1) or rgbm(0.72, 0.79, 0.74, 1))
      local nameColor = isPlayer and rgbm(0.72, 1.0, 0.76, 1) or
        (rank <= 10 and rgbm(1.0, 0.86, 0.55, 1) or rgbm(0.95, 0.97, 0.95, 1))
      ui.dwriteDrawTextClipped(item.name, 16 * scale,
        vec2(leftX + 133 * scale, y + 5 * scale),
        vec2(rowsRight - 10 * scale, y + 35 * scale),
        ui.Alignment.Start, ui.Alignment.Center, false, nameColor)
      local meta = isPlayer and "ВАШ АВТОМОБИЛЬ" or item.style
      meta = meta .. string.format("    РЕЙТИНГ %d    ПОБЕД %d",
        item.rating, item.wins)
      ui.dwriteDrawTextClipped(meta, 11 * scale,
        vec2(leftX + 133 * scale, y + 37 * scale),
        vec2(rowsRight - 10 * scale, y + 63 * scale),
        ui.Alignment.Start, ui.Alignment.Center, false,
        isPlayer and rgbm(0.42, 0.94, 0.56, 1) or rgbm(0.64, 0.72, 0.68, 1))
      if isPlayer and movement ~= 0 then
        local changeText = movement > 0 and ("▲ +" .. tostring(movement)) or
          ("▼ " .. tostring(movement))
        ui.dwriteDrawTextClipped(changeText, 12 * scale,
          vec2(rowsRight - 105 * scale, y + 7 * scale),
          vec2(rowsRight - 12 * scale, y + 34 * scale),
          ui.Alignment.End, ui.Alignment.Center, false,
          movement > 0 and rgbm(0.30, 1.0, 0.44, 1) or rgbm(1.0, 0.38, 0.30, 1))
      end
    end
  end

  -- A large animated race report makes career progression the focal point.
  local report = view.lastReport or {}
  local reportTop = sectionY
  local reportHeight = 164 * scale
  local reportMin = vec2(rightX, reportTop)
  local reportMax = vec2(rightX + rightWidth, reportTop + reportHeight)
  local reportPulse = 0.5 + 0.5 * math.sin(runtime.time * 4.1)
  local rankChange = safe(report.rankBefore, view.playerRank) - safe(report.rankAfter, view.playerRank)
  local reportColor = rankChange > 0 and rgbm(0.12, 0.45, 0.20, 0.95) or
    (rankChange < 0 and rgbm(0.48, 0.12, 0.09, 0.95) or rgbm(0.12, 0.18, 0.23, 0.95))
  ui.drawRectFilled(reportMin, reportMax, reportColor, 10)
  ui.drawRect(reportMin, reportMax,
    rankChange > 0 and rgbm(0.33, 1.0, 0.50, 0.58 + reportPulse * 0.35) or
      (rankChange < 0 and rgbm(1.0, 0.42, 0.30, 0.75) or rgbm(0.47, 0.68, 0.80, 0.8)),
    10, nil, 2)
  ui.dwriteDrawTextClipped("ПОСЛЕДНИЙ РАУНД", 12 * scale,
    vec2(rightX + 14 * scale, reportTop + 9 * scale),
    vec2(rightX + rightWidth - 14 * scale, reportTop + 31 * scale),
    ui.Alignment.Start, ui.Alignment.Center, false, rgbm(1.0, 0.85, 0.54, 1))
  ui.dwriteDrawTextClipped(tostring(report.headline or "ЧЕМПИОНАТ НАЧИНАЕТСЯ"),
    22 * scale, vec2(rightX + 14 * scale, reportTop + 36 * scale),
    vec2(rightX + rightWidth - 14 * scale, reportTop + 79 * scale),
    ui.Alignment.Start, ui.Alignment.Center, false,
    rankChange > 0 and rgbm(0.62, 1.0, 0.68, 1) or
      (rankChange < 0 and rgbm(1.0, 0.64, 0.55, 1) or rgbm(1.0, 1.0, 1.0, 1)))
  ui.dwriteDrawTextClipped(
    string.format("#%d   →   #%d", safe(report.rankBefore, view.playerRank),
      safe(report.rankAfter, view.playerRank)), 27 * scale,
    vec2(rightX + 14 * scale, reportTop + 80 * scale),
    vec2(rightX + rightWidth * 0.53, reportTop + 122 * scale),
    ui.Alignment.Start, ui.Alignment.Center, false, rgbm(1.0, 1.0, 1.0, 1))
  ui.dwriteDrawTextClipped(
    string.format("%+d РЕЙТИНГА", safe(report.ratingDelta)), 17 * scale,
    vec2(rightX + rightWidth * 0.53, reportTop + 83 * scale),
    vec2(rightX + rightWidth - 14 * scale, reportTop + 116 * scale),
    ui.Alignment.End, ui.Alignment.Center, false,
    safe(report.ratingDelta) >= 0 and rgbm(0.60, 1.0, 0.66, 1) or rgbm(1.0, 0.50, 0.40, 1))
  ui.dwriteDrawTextClipped(tostring(report.detail or ""), 11 * scale,
    vec2(rightX + 14 * scale, reportTop + 126 * scale),
    vec2(rightX + rightWidth - 14 * scale, reportTop + reportHeight - 8 * scale),
    ui.Alignment.Start, ui.Alignment.Center, false, rgbm(0.91, 0.95, 0.92, 1))

  local newsTop = reportTop + reportHeight + 15 * scale
  ui.dwriteDrawTextClipped("ЧТО ПРОИСХОДИТ В ЧЕМПИОНАТЕ", 15 * scale,
    vec2(rightX, newsTop), vec2(rightX + rightWidth, newsTop + 25 * scale),
    ui.Alignment.Start, ui.Alignment.Center, false, rgbm(0.62, 1.0, 0.69, 1))
  local newsY = newsTop + 29 * scale
  local newsCount = math.min(4, #view.news)
  for i = 1, newsCount do
    local y = newsY + (i - 1) * 43 * scale
    local item = view.news[i]
    ui.drawRectFilled(vec2(rightX, y),
      vec2(rightX + rightWidth, y + 38 * scale),
      i == 1 and rgbm(0.10, 0.17, 0.12, 0.90) or rgbm(0.055, 0.075, 0.085, 0.88), 5)
    ui.drawRectFilled(vec2(rightX + 1 * scale, y + 5 * scale),
      vec2(rightX + 4 * scale, y + 33 * scale),
      i == 1 and rgbm(0.28, 1.0, 0.44, 0.95) or rgbm(0.72, 0.52, 0.24, 0.9), 2)
    ui.dwriteDrawTextClipped(item, 12.5 * scale,
      vec2(rightX + 12 * scale, y + 2 * scale),
      vec2(rightX + rightWidth - 10 * scale, y + 36 * scale),
      ui.Alignment.Start, ui.Alignment.Center, false, rgbm(0.94, 0.96, 0.94, 1))
  end

  local bottomTop = newsY + newsCount * 43 * scale + 9 * scale
  local rivalryTitle = #view.rivalries > 0 and "ЛИЧНАЯ ВРАЖДА" or "ПЛАНЫ НА СЛЕДУЮЩИЙ РАУНД"
  ui.dwriteDrawTextClipped(rivalryTitle, 14 * scale,
    vec2(rightX, bottomTop), vec2(rightX + rightWidth, bottomTop + 23 * scale),
    ui.Alignment.Start, ui.Alignment.Center, false, rgbm(1.0, 0.66, 0.48, 1))
  if #view.rivalries > 0 then
    local rivalText = ""
    for i = 1, math.min(2, #view.rivalries) do
      local rival = view.rivalries[i]
      rivalText = rivalText .. (i > 1 and "   •   " or "") ..
        rival.name .. "  /  " .. tostring(rival.value)
    end
    ui.dwriteDrawTextClipped(rivalText, 11.5 * scale,
      vec2(rightX, bottomTop + 24 * scale),
      vec2(rightX + rightWidth, bottomTop + 49 * scale),
      ui.Alignment.Start, ui.Alignment.Center, false, rgbm(0.96, 0.78, 0.68, 1))
  end
  local plansTop = bottomTop + (#view.rivalries > 0 and 54 or 25) * scale
  if #view.rivalries > 0 then
    ui.dwriteDrawTextClipped("ПЛАНЫ НА СЛЕДУЮЩИЙ РАУНД", 13 * scale,
      vec2(rightX, plansTop), vec2(rightX + rightWidth, plansTop + 22 * scale),
      ui.Alignment.Start, ui.Alignment.Center, false, rgbm(1.0, 0.84, 0.54, 1))
    plansTop = plansTop + 22 * scale
  end
  for i = 1, math.min(3, #view.plans) do
    ui.dwriteDrawTextClipped("› " .. view.plans[i], 11 * scale,
      vec2(rightX + 2 * scale, plansTop + (i - 1) * 27 * scale),
      vec2(rightX + rightWidth - 2 * scale, plansTop + (i * 27 - 2) * scale),
      ui.Alignment.Start, ui.Alignment.Center, false, rgbm(0.88, 0.92, 0.89, 1))
  end

  local chartTop = panelY + panelHeight - 168 * scale
  local chartHeight = 92 * scale
  ui.drawRectFilled(vec2(rightX, chartTop),
    vec2(rightX + rightWidth, chartTop + chartHeight),
    rgbm(0.045, 0.065, 0.075, 0.92), 7)
  ui.drawRect(vec2(rightX, chartTop),
    vec2(rightX + rightWidth, chartTop + chartHeight),
    rgbm(0.24, 0.52, 0.39, 0.72), 7, nil, 1)
  ui.dwriteDrawTextClipped("ТРАЕКТОРИЯ РЕЙТИНГА  /  ПОСЛЕДНИЕ 10 РАУНДОВ",
    10.5 * scale, vec2(rightX + 10 * scale, chartTop + 4 * scale),
    vec2(rightX + rightWidth - 10 * scale, chartTop + 23 * scale),
    ui.Alignment.Start, ui.Alignment.Center, false, rgbm(0.68, 0.86, 0.75, 1))
  local history = view.rankHistory or {}
  local chartLeft = rightX + 14 * scale
  local chartRight = rightX + rightWidth - 14 * scale
  local chartLineTop = chartTop + 27 * scale
  local chartLineBottom = chartTop + chartHeight - 8 * scale
  ui.drawLine(vec2(chartLeft, chartLineTop),
    vec2(chartRight, chartLineTop), rgbm(0.24, 0.34, 0.31, 0.48), 1)
  ui.drawLine(vec2(chartLeft, chartLineBottom),
    vec2(chartRight, chartLineBottom), rgbm(0.24, 0.34, 0.31, 0.48), 1)
  local previousPoint = nil
  local historyCount = #history
  for i = historyCount, 1, -1 do
    local plottedIndex = historyCount - i
    local fraction = historyCount > 1 and plottedIndex / (historyCount - 1) or 1
    local x = chartLeft + fraction * (chartRight - chartLeft)
    local normalizedRank = (clamp(history[i], 1, 21) - 1) / 20
    local y = chartLineTop + normalizedRank * (chartLineBottom - chartLineTop)
    local point = vec2(x, y)
    if previousPoint then
      ui.drawLine(previousPoint, point, rgbm(0.24, 1.0, 0.48, 0.95), 2.5 * scale)
    end
    local pointSize = i == 1 and (4 + reportPulse * 2) * scale or 2.5 * scale
    ui.drawRectFilled(vec2(x - pointSize, y - pointSize),
      vec2(x + pointSize, y + pointSize),
      i == 1 and rgbm(0.74, 1.0, 0.72, 1) or rgbm(0.30, 0.86, 0.48, 0.92), 3)
    previousPoint = point
  end
  ui.dwriteDrawTextClipped("1", 9 * scale,
    vec2(rightX + rightWidth - 28 * scale, chartLineTop - 8 * scale),
    vec2(rightX + rightWidth - 8 * scale, chartLineTop + 5 * scale),
    ui.Alignment.End, ui.Alignment.Center, false, rgbm(0.72, 0.86, 0.76, 0.8))
  ui.dwriteDrawTextClipped("21", 9 * scale,
    vec2(rightX + rightWidth - 34 * scale, chartLineBottom - 5 * scale),
    vec2(rightX + rightWidth - 8 * scale, chartLineBottom + 8 * scale),
    ui.Alignment.End, ui.Alignment.Center, false, rgbm(0.72, 0.86, 0.76, 0.8))

  local buttonWidth = math.min(340 * scale, rightWidth)
  ui.setCursor(vec2(rightX + (rightWidth - buttonWidth) * 0.5,
    panelY + panelHeight - 54 * scale))
  if ui.button("ПРОДОЛЖИТЬ", vec2(buttonWidth, 42 * scale)) and restartRound then
    restartRound()
  end
end

local function drawSquareGif(player, topLeft, bottomRight, alpha)
  if not player then return false end

  local imageSource = player
  local width, height = 0, 0
  if type(player) == "string" then
    local sizeOK, size = pcall(ui.imageSize, player)
    if sizeOK and size then width, height = safe(size.x), safe(size.y) end
  else
    if type(player.ready) ~= "function" then return false end
    local readyOK, ready = pcall(player.ready, player)
    if not readyOK or not ready then return false end
    if type(player.resolution) == "function" then
      local resolutionOK, resolution = pcall(player.resolution, player)
      if resolutionOK and resolution then
        width, height = safe(resolution.x), safe(resolution.y)
      end
    end
  end

  local uv1, uv2 = vec2(0, 0), vec2(1, 1)
  if width > 0 and height > 0 then
    if width > height then
      local crop = (width - height) / (2 * width)
      uv1, uv2 = vec2(crop, 0), vec2(1 - crop, 1)
    elseif height > width then
      local crop = (height - width) / (2 * height)
      uv1, uv2 = vec2(0, crop), vec2(1, 1 - crop)
    end
  end

  local drawOK = pcall(ui.drawImage, imageSource, topLeft, bottomRight,
    rgbm(1, 1, 1, clamp(safe(alpha, 1), 0, 1)),
    uv1, uv2, ui.ImageFit.Stretch)
  return drawOK
end

local function drawCombatDialogue(screen)
  local dialogue = runtime.dialogue
  if not dialogue then return end

  local age = runtime.time - dialogue.startedAt
  if age < 0 or age >= dialogue.duration then
    runtime.dialogue = nil
    return
  end

  local fadeIn = clamp(age / 0.22, 0, 1)
  local fadeOut = age > dialogue.duration - 0.55
    and clamp((dialogue.duration - age) / 0.55, 0, 1) or 1
  local alpha = math.min(fadeIn, fadeOut)
  local scale = clamp(math.min(screen.x / 1600, screen.y / 900), 0.72, 1.0)
  local top = math.min(screen.y - 124 * scale,
    math.max(24 * scale, screen.y * 0.82))
  local portraitSize = 148 * scale
  local gap = 13 * scale
  local panelWidth = math.min(650 * scale,
    math.max(250 * scale, screen.x - portraitSize - gap - 48 * scale))
  local groupWidth = portraitSize + gap + panelWidth
  local left = math.max(12 * scale, (screen.x - groupWidth) * 0.5)
  local panelLeft = left + portraitSize + gap
  local panelHeight = portraitSize

  local portraitMin = vec2(left, top)
  local portraitMax = vec2(left + portraitSize, top + portraitSize)
  local portrait = dialogue.portraitKey and getCombatGifPlayer(dialogue.portraitKey) or nil
  -- Draw nothing unless the actual portrait is ready and successfully rendered.
  -- The message panel must never appear by itself or as a black placeholder.
  if not drawSquareGif(portrait, portraitMin, portraitMax, alpha) then return end
  ui.drawRect(portraitMin, portraitMax,
    rgbm(0.62, 0.37, 0.10, 0.98 * alpha), 8, nil, 2)

  local panelMin = vec2(panelLeft, top)
  local panelMax = vec2(panelLeft + panelWidth, top + panelHeight)
  ui.drawRectFilled(vec2(panelLeft - 4 * scale, top + 4 * scale),
    vec2(panelLeft + panelWidth + 4 * scale, top + panelHeight + 4 * scale),
    rgbm(0, 0, 0, 0.65 * alpha), 9)
  ui.drawRectFilled(panelMin, panelMax,
    rgbm(0.018, 0.024, 0.03, 0.94 * alpha), 8)
  ui.drawRect(panelMin, panelMax,
    rgbm(0, 0, 0, 0.98 * alpha), 8, nil, 3)
  ui.drawRect(vec2(panelLeft + 2 * scale, top + 2 * scale),
    vec2(panelLeft + panelWidth - 2 * scale, top + panelHeight - 2 * scale),
    rgbm(0.58, 0.34, 0.08, 0.96 * alpha), 7, nil, 1)

  local textRight = panelLeft + panelWidth - 14 * scale
  ui.dwriteDrawTextClipped(
    dialogue.title .. (Locale.get() == "En" and "  " or "  •  ") .. dialogue.speakerName,
    16 * scale, vec2(panelLeft + 16 * scale, top + 10 * scale),
    vec2(textRight, top + 39 * scale),
    ui.Alignment.Start, ui.Alignment.Center, false,
    rgbm(1.0, 0.82, 0.48, alpha))
  ui.dwriteDrawTextClipped(
    dialogue.message, 18 * scale,
    vec2(panelLeft + 16 * scale, top + 43 * scale),
    vec2(textRight, top + panelHeight - 10 * scale),
    ui.Alignment.Start, ui.Alignment.Center, false,
    rgbm(0.97, 0.98, 0.98, alpha))
end

local function drawAchievementBanner(screen)
  local banner = runtime.achievementBanner
  if not banner then return end
  -- Achievement artwork is reserved exclusively for the human player.
  if banner.ownerIndex ~= 0 then
    runtime.achievementBanner = nil
    return
  end
  local age = runtime.time - banner.startedAt
  if age < 0 or age >= banner.duration then
    runtime.achievementBanner = nil
    return
  end

  local fadeIn = clamp(age / 0.18, 0, 1)
  local fadeOut = age > banner.duration - 0.45
    and clamp((banner.duration - age) / 0.45, 0, 1) or 1
  local alpha = math.min(fadeIn, fadeOut)
  local scale = clamp(math.min(screen.x / 1600, screen.y / 900), 0.72, 1.0)
  local imageSize = 104 * scale
  local panelWidth = 390 * scale
  local panelHeight = 116 * scale
  local totalWidth = imageSize + panelWidth + 12 * scale
  local left = (screen.x - totalWidth) * 0.5
  local top = math.max(16 * scale, screen.y * 0.022)
  local imageMin = vec2(left, top)
  local imageMax = vec2(left + imageSize, top + imageSize)
  ui.drawRectFilled(imageMin, imageMax, rgbm(0.006, 0.008, 0.012, 0.94 * alpha), 7)
  drawSquareGif(runtime.gifPlayers[banner.key], imageMin, imageMax, alpha)
  ui.drawRect(imageMin, imageMax, rgbm(0.62, 0.37, 0.10, 0.98 * alpha), 7, nil, 2)

  local panelMin = vec2(left + imageSize + 12 * scale, top)
  local panelMax = vec2(panelMin.x + panelWidth, top + panelHeight)
  ui.drawRectFilled(panelMin, panelMax, rgbm(0.018, 0.024, 0.03, 0.94 * alpha), 8)
  ui.drawRect(panelMin, panelMax, rgbm(0.58, 0.34, 0.08, 0.96 * alpha), 8, nil, 2)
  ui.dwriteDrawTextClipped("ДОСТИЖЕНИЕ", 13 * scale,
    vec2(panelMin.x + 12 * scale, panelMin.y + 13 * scale),
    vec2(panelMax.x - 12 * scale, panelMin.y + 39 * scale),
    ui.Alignment.Center, ui.Alignment.Center, false,
    rgbm(1.0, 0.82, 0.48, alpha))
  ui.dwriteDrawTextClipped(banner.caption, 19 * scale,
    vec2(panelMin.x + 12 * scale, panelMin.y + 43 * scale),
    vec2(panelMax.x - 12 * scale, panelMax.y - 12 * scale),
    ui.Alignment.Center, ui.Alignment.Center, false,
    rgbm(0.97, 0.98, 0.98, alpha))
end

local function drawCareerContract(screen)
  local round = runtime.round
  local contract = round and round.careerContract
  if not contract or not contract.description then return end

  if contract.id == "predator" then
    local playerScore = round.scores and round.scores[0]
    contract.completed = playerScore ~= nil and safe(playerScore.kills) >= 3
  end
  local completed = contract.completed == true
  local scale = clamp(math.min(screen.x / 1600, screen.y / 900), 0.72, 1.0)
  local width = math.min(430 * scale, screen.x - 32 * scale)
  local height = 96 * scale
  local left = 16 * scale
  local top = screen.y * 0.225
  local min = vec2(left, top)
  local max = vec2(left + width, top + height)
  local pulse = 0.5 + 0.5 * math.sin(runtime.time * 2.8)

  ui.drawRectFilled(vec2(left - 3 * scale, top + 4 * scale),
    vec2(left + width + 3 * scale, top + height + 5 * scale),
    rgbm(0, 0, 0, 0.58), 8)
  ui.drawRectFilled(min, max, rgbm(0.018, 0.032, 0.038, 0.94), 7)
  ui.drawRect(min, max,
    completed and rgbm(0.34, 1.0, 0.48, 0.98) or
      rgbm(0.22, 0.88, 0.40, 0.62 + pulse * 0.26), 7, nil, completed and 2.5 * scale or 1.5 * scale)
  ui.drawRectFilled(vec2(left + 1 * scale, top + 5 * scale),
    vec2(left + 4 * scale, top + height - 5 * scale),
    completed and rgbm(0.62, 1.0, 0.18, 1) or rgbm(0.24, 1.0, 0.43, 0.95), 2)
  ui.dwriteDrawTextClipped("КАРЬЕРНЫЙ КОНТРАКТ  •  " .. tostring(contract.title),
    12.5 * scale,
    vec2(left + 13 * scale, top + 7 * scale),
    vec2(left + width - 12 * scale, top + 27 * scale),
    ui.Alignment.Start, ui.Alignment.Center, false,
    rgbm(0.56, 1.0, 0.66, 1))
  ui.dwriteDrawTextClipped(tostring(contract.description),
    14 * scale,
    vec2(left + 13 * scale, top + 29 * scale),
    vec2(left + width - 12 * scale, top + 54 * scale),
    ui.Alignment.Start, ui.Alignment.Center, false,
    rgbm(0.98, 0.99, 0.98, 1))
  if completed then
    ui.dwriteDrawTextClipped("✓  ЗАДАНИЕ ВЫПОЛНЕНО",
      15 * scale,
      vec2(left + 13 * scale, top + 57 * scale),
      vec2(left + width - 12 * scale, top + height - 6 * scale),
      ui.Alignment.End, ui.Alignment.Center, false,
      rgbm(0.62, 1.0, 0.40, 1))
  else
    ui.dwriteDrawTextClipped("НАГРАДА  +" .. tostring(contract.reward or 0) .. " ОЧКОВ КОНТРАКТА",
      11.5 * scale,
      vec2(left + 13 * scale, top + 57 * scale),
      vec2(left + width - 12 * scale, top + height - 6 * scale),
      ui.Alignment.End, ui.Alignment.Center, false,
      rgbm(1.0, 0.82, 0.43, 1))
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
      if runtime.careerOpen then
        drawCareerScreen(screen)
      else
        ui.drawRectFilled(vec2(0, 0), screen, rgbm(0, 0, 0, 0.76))
        drawRoundResults(screen)
      end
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
        drawCareerContract(screen)
        if runtime.round.eventText and runtime.time < safe(runtime.round.eventUntil) then
          local eventWidth = math.min(screen.x - 48, 1120)
          local eventHeight = 58
          local eventLeft = (screen.x - eventWidth) * 0.5
          local eventTop = math.max(24, screen.y * 0.145)
          local eventMin = vec2(eventLeft, eventTop)
          local eventMax = vec2(eventLeft + eventWidth, eventTop + eventHeight)
          ui.drawRectFilled(
            vec2(eventLeft - 3, eventTop + 3),
            vec2(eventLeft + eventWidth + 3, eventTop + eventHeight + 4),
            rgbm(0, 0, 0, 0.72), 9)
          ui.drawRectFilled(eventMin, eventMax, rgbm(0.018, 0.024, 0.03, 0.93), 8)
          ui.drawRect(eventMin, eventMax, rgbm(0.0, 0.0, 0.0, 1.0), 8, nil, 3)
          ui.drawRect(
            vec2(eventLeft + 2, eventTop + 2),
            vec2(eventLeft + eventWidth - 2, eventTop + eventHeight - 2),
            rgbm(0.58, 0.34, 0.08, 0.95), 7, nil, 1)
          local textMin = vec2(eventLeft + 14, eventTop + 8)
          local textMax = vec2(eventLeft + eventWidth - 14, eventTop + eventHeight - 8)
          ui.dwriteDrawTextClipped(runtime.round.eventText, 18,
            vec2(textMin.x - 2, textMin.y), vec2(textMax.x - 2, textMax.y),
            ui.Alignment.Center, ui.Alignment.Center, false, rgbm(0, 0, 0, 1))
          ui.dwriteDrawTextClipped(runtime.round.eventText, 18,
            vec2(textMin.x + 2, textMin.y), vec2(textMax.x + 2, textMax.y),
            ui.Alignment.Center, ui.Alignment.Center, false, rgbm(0, 0, 0, 1))
          ui.dwriteDrawTextClipped(runtime.round.eventText, 18,
            vec2(textMin.x, textMin.y - 2), vec2(textMax.x, textMax.y - 2),
            ui.Alignment.Center, ui.Alignment.Center, false, rgbm(0, 0, 0, 1))
          ui.dwriteDrawTextClipped(runtime.round.eventText, 18,
            vec2(textMin.x, textMin.y + 2), vec2(textMax.x, textMax.y + 2),
            ui.Alignment.Center, ui.Alignment.Center, false, rgbm(0, 0, 0, 1))
          ui.dwriteDrawTextClipped(runtime.round.eventText, 18,
            textMin, textMax, ui.Alignment.Center, ui.Alignment.Center, false,
            rgbm(1.0, 0.82, 0.48, 1))
        end
        drawAchievementBanner(screen)
        drawMedkits(screen)
        drawOpponentHealthBars(screen)
        drawDeathBanner(screen)
        drawKillBanner(screen)
        drawCombatDialogue(screen)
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

local function countAssignedAttackers(targetIndex, excludeCarIndex)
  local count = 0
  for index, state in pairs(runtime.cars) do
    if index ~= excludeCarIndex and state.phase == "active" and
        state.targetIndex == targetIndex then
      count = count + 1
    end
  end
  return count
end

local function chooseCareerRivalTarget(carIndex, carState, car)
  if not carState.careerId then return nil end
  if targetIsAvailable(0) and Career.shouldHuntPlayer(carState.careerId) then return nil end
  local bestIndex, bestCost = nil, math.huge
  for i = 1, #runtime.aiOrder do
    local candidateIndex = runtime.aiOrder[i]
    if candidateIndex ~= carIndex and targetIsAvailable(candidateIndex) then
      local candidateId = runtime.careerDriverByCarIndex[candidateIndex]
      local bias = Career.targetBias(carState.careerId, candidateId)
      if bias >= 18 then
        local candidate = ac.getCar(candidateIndex)
        if candidate and candidate.isActive then
          local gap = distance2(car.position, candidate.position)
          if gap <= 90 then
            local cost = gap - bias
            if cost < bestCost then
              bestCost = cost
              bestIndex = candidateIndex
            end
          end
        end
      end
    end
  end
  return bestIndex
end

local function chooseTarget(carIndex, carState, car, sim)
  local playerAvailable = targetIsAvailable(0)
  local grudgeTarget = chooseCareerRivalTarget(carIndex, carState, car)
  if grudgeTarget ~= nil then
    carState.targetIndex = grudgeTarget
    carState.role = "ram"
    carState.targetRefresh = runtime.time + 0.9
    return grudgeTarget
  end
  local player = playerAvailable and ac.getCar(0) or nil
  if player and player.isActive and
      distance2(car.position, player.position) <= FORCED_PLAYER_PRIORITY_DISTANCE then
    carState.targetIndex = 0
    carState.role = carState.attackPlannedRole or carState.baseRole or "ram"
    carState.targetRefresh = runtime.time + 0.65
    return 0
  end

  if playerAvailable and Career.shouldHuntPlayer(carState.careerId) then
    carState.targetIndex = 0
    carState.role = carState.attackPlannedRole or carState.baseRole or "ram"
    carState.targetRefresh = runtime.time + 0.65
    return 0
  end

  local round = runtime.round
  if round.eventType == "bounty" and round.eventTargetIndex ~= carIndex and
      targetIsAvailable(round.eventTargetIndex) then
    carState.targetIndex = round.eventTargetIndex
    carState.role = carState.attackPlannedRole or carState.baseRole or "ram"
    carState.targetRefresh = runtime.time + 1.1
    return carState.targetIndex
  end

  local revengeIndex = carState.revengeTargetIndex
  if revengeIndex ~= nil and runtime.time <= safe(carState.revengeUntil) and
      targetIsAvailable(revengeIndex) then
    carState.targetIndex = revengeIndex
    carState.role = "ram"
    carState.targetRefresh = runtime.time + 1.0
    return revengeIndex
  elseif revengeIndex ~= nil and runtime.time > safe(carState.revengeUntil) then
    carState.revengeTargetIndex = nil
    carState.revengeUntil = 0
  end

  local count = #runtime.aiOrder
  local ordinal = safe(carState.ordinal, 1)
  local coalitionHunt = playerAvailable and Career.shouldHuntPlayer(carState.careerId)
  local preferPlayer = playerAvailable
  if count == 2 then
    preferPlayer = (playerAvailable and ordinal == 1) or coalitionHunt
  elseif count >= 3 then
    preferPlayer = playerAvailable and ((ordinal % 3) ~= 0 or coalitionHunt)
  end

  if preferPlayer then
    carState.targetIndex = 0
    carState.role = carState.attackPlannedRole or carState.baseRole or "ram"
    carState.targetRefresh = runtime.time + TARGET_REFRESH_TIME
    return 0
  end

  local bestIndex, bestCost = nil, math.huge
  for i = 1, count do
    local candidateIndex = runtime.aiOrder[i]
    if candidateIndex ~= carIndex and targetIsAvailable(candidateIndex) then
      local candidate = ac.getCar(candidateIndex)
      if candidate and candidate.isActive then
        local gap = distance2(car.position, candidate.position)
        local assigned = countAssignedAttackers(candidateIndex, carIndex)
        local targetCareerId = candidateIndex == 0 and Career.PLAYER_ID or runtime.careerDriverByCarIndex[candidateIndex]
        local relationBias = Career.targetBias(carState.careerId, targetCareerId)
        local cost = gap + assigned * 22.0 - relationBias
        if cost < bestCost then
          bestCost = cost
          bestIndex = candidateIndex
        end
      end
    end
  end

  if bestIndex then
    carState.targetIndex = bestIndex
    carState.role = carState.attackPlannedRole or carState.baseRole or "ram"
  elseif playerAvailable then
    carState.targetIndex = 0
    carState.role = carState.attackPlannedRole or carState.baseRole or "ram"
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

local function resetRecoveryState(carState)
  if not carState then return end
  carState.wallEscapeTimer = 0
  carState.wallEscapeCooldown = WALL_ESCAPE_COOLDOWN
  carState.wallEscapeMode = nil
  carState.wallEscapeSteer = 0
  carState.wallEscapeSide = 0
  carState.wallEscapeFailures = 0
  carState.wallEscapeStartX = nil
  carState.wallEscapeStartZ = nil
  carState.wallAvoidanceTimer = 0
  carState.wallAvoidanceSide = 0
  carState.flipTimer = 0
  carState.stuckTime = 0
  carState.offRouteTime = 0
  carState.routeCheckTimer = 0.55
  carState.lastX = nil
  carState.lastZ = nil
  carState.targetIndex = nil
  carState.targetRefresh = 0
  carState.steer = 0
  carState.brakeHold = 0
  carState.routeChaseUntil = runtime.time + 1.8
end

local function teleportForRecovery(carIndex, car, carState, reason)
  if not respawnCar(carIndex, car) then return false end
  if carIndex ~= 0 and carState.wallEscapeMode == "reverse" and
      type(physics) == "table" and type(physics.setCarAutoShifter) == "function" then
    pcall(physics.setCarAutoShifter, carIndex, true)
  end
  resetRecoveryState(carState)
  if carIndex == 0 then
    runtime.playerProtection = math.max(runtime.playerProtection, 2.0)
  end
  logEvent("ARMAGEDDON_RECOVERY_TELEPORT car=%s reason=%s health=%.1f",
    carIndex == 0 and "PLAYER" or tostring(carIndex),
    tostring(reason), safe(carState.health))
  return true
end

local function recoverPlayerIfNeeded(car, dt)
  local state = runtime.player
  if not car or not car.position or state.phase ~= "active" then return false end

  local speed = math.max(0, safe(car.speedMs))
  local upY = safe(car.up and car.up.y, 1)
  if upY < -0.12 or (upY < 0.28 and speed < 1.8) then
    state.flipTimer = safe(state.flipTimer) + dt
  else
    state.flipTimer = 0
  end

  local moved = math.huge
  if state.lastX ~= nil and state.lastZ ~= nil then
    local dx, dz = car.position.x - state.lastX, car.position.z - state.lastZ
    moved = math.sqrt(dx * dx + dz * dz)
  end
  state.lastX, state.lastZ = car.position.x, car.position.z
  if speed < 0.9 and safe(car.gas) > 0.55 and moved < 0.12 then
    state.stuckTime = safe(state.stuckTime) + dt
  else
    state.stuckTime = 0
  end

  if state.flipTimer >= FLIP_RECOVERY_TIME then
    return teleportForRecovery(0, car, state, "PLAYER_ROLLOVER")
  end
  if state.stuckTime >= STUCK_TELEPORT_TIME then
    return teleportForRecovery(0, car, state, "PLAYER_STUCK")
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
        local healAward = carIndex == 0 and MEDKIT_HEAL_POINTS
          or math.floor(MEDKIT_HEAL_POINTS * 0.40 + 0.5)
        entry.points = entry.points + healAward
        addRoundHighlight(string.format("%s нашёл аптечку и восстановил здоровье  +%d",
          entry.name, healAward), 3)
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
  carState.wallEscapeSide = 0
  carState.wallEscapeFailures = 0
  carState.wallAvoidanceTimer = 0
  carState.wallAvoidanceSide = 0
  carState.flipTimer = 0
  carState.routeChaseUntil = 0
  carState.phase = "active"
  carState.wait = 0
  carState.steer = 0
  carState.targetIndex = nil
  carState.targetRefresh = 0
  carState.role = carState.baseRole or "ram"
  carState.attackPlannedRole = nil
  carState.attackTargetIndex = nil
  carState.attackBestDistance = math.huge
  carState.attackNoProgressTimer = 0
  carState.attackReplans = 0
  carState.outOfCombatReplanAt = runtime.time + 18.0
  carState.lastCombatAt = runtime.time
  carState.brakeHold = 0
  carState.retireTimer = 0
  carState.lastX = nil
  carState.lastZ = nil
  startParticipantLife(carIndex)
  if physics and physics.setAIAggression then
    pcall(physics.setAIAggression, carIndex, 0.95)
  end
  logEvent("ARMAGEDDON_RESPAWN car=%d health=%d", carIndex, MAX_HEALTH)
end

local function updateDeathState(carIndex, car, carState, dt, isPlayer)
  if carState.phase == "active" then return false end

  if carState.phase == "stopping" then
    local kick = runtime.explosionKicks[carIndex]
    if kick and kick.remaining > 0 then
      setControls(carIndex, 0, 0, 0, 0)
    else
      setControls(carIndex, 0, 0, 1, 1)
    end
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
          carState.flipTimer = 0
          carState.stuckTime = 0
          carState.lastX = nil
          carState.lastZ = nil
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
  -- Car index 0 is the human player; always materialize this participant
  -- before collecting results so every round list contains the player.
  ensureRoundParticipant(0, ac.getCar(0))
  local results = {}
  for _, entry in pairs(runtime.round.scores) do
    local survived = entry.aliveSince ~= nil
      and math.max(0, runtime.round.elapsed - entry.aliveSince) or entry.bestSurvival
    results[#results + 1] = {
      index = entry.index, name = entry.name,
      points = entry.points - entry.deaths * DEATH_SCORE_PENALTY,
      kills = entry.kills, heals = entry.heals, deaths = entry.deaths,
      playerKills = safe(entry.playerKills), revengeKills = safe(entry.revengeKills),
      bountyKills = safe(entry.bountyKills),
      bestSurvival = math.max(entry.bestSurvival, survived)
    }
  end
  table.sort(results, function(a, b)
    if a.points ~= b.points then return a.points > b.points end
    if a.deaths ~= b.deaths then return a.deaths < b.deaths end
    if a.kills ~= b.kills then return a.kills > b.kills end
    if a.bestSurvival ~= b.bestSurvival then return a.bestSurvival > b.bestSurvival end
    return a.index < b.index
  end)

  -- AutoRound changes only the player's final placing. All participant
  -- records and their real round statistics remain untouched.
  local forcedPlayerRank = runtime.round and runtime.round.autoPlayerRank
  if forcedPlayerRank then
    local playerPosition
    for i = 1, #results do
      if results[i].index == 0 then
        playerPosition = i
        break
      end
    end
    if playerPosition then
      local playerResult = table.remove(results, playerPosition)
      local targetPosition = clamp(math.floor(forcedPlayerRank + 0.5), 1, #results + 1)
      table.insert(results, targetPosition, playerResult)
    end
  end
  return results
end

local ROUND_BANTER = {
  player_dominant = {
    "Три минуты. Пять фрагов. Остальным выдали роль декораций.",
    "Игрок сегодня не участвовал в заезде — он проводил зачистку.",
    "Похоже, у соперников закончились запасные бамперы раньше времени.",
    "Это был не Armageddon, а персональная экскурсия по чужим респаунам.",
    "Пять уничтоженных машин — и ни одного сожаления. Красиво.",
    "Соперники собрались на гонку, но попали на техническое обслуживание.",
    "Кто-то явно нажал не ту кнопку: вместо гонки запустилась утилизация.",
    "На табло фраги, в боксах тишина, у механиков бессрочная смена.",
    "Игрок доказал: лучший способ обогнать соперника — убрать его с трассы.",
    "Столько выбывших, что стартовая решётка стала заметно просторнее."
  },
  player_wins = {
    "Первое место у игрока. Остальным остаётся спорить о настройках подвески.",
    "Игрок забрал раунд. Кубок виртуальный, удовольствие вполне настоящее.",
    "Победа! Соперники уже ищут в настройках пункт «не трогать меня».",
    "Сегодня главный хищник трассы найден. И это не самый быстрый автомобиль.",
    "Таблица всё сказала: игрок сегодня был убедительнее всех.",
    "Раунд закрыт в пользу игрока. Протесты принимаются только после респауна.",
    "Победитель определён. У проигравших есть три минуты на оправдания.",
    "Игрок наверху таблицы. Остальные — в разделе статистики повреждений."
  },
  player_survivor = {
    "Ни одной смерти. Похоже, игрок приехал не воевать, а пережить всех.",
    "Игрок выжил без потерь. Остальные проверяли прочность ограждений.",
    "Живучесть уровня легенды: три минуты хаоса — и всё ещё на колёсах.",
    "Пока остальные возрождались, игрок просто продолжал существовать.",
    "Без единого респауна. Иногда лучшая атака — вовремя уехать."
  },
  player_unlucky = {
    "Сегодня трасса была настроена против игрока. Или это игрок был настроен против трассы?",
    "Респаун работал сверхурочно. Механики требуют отпуск.",
    "Не лучший день для кузовного ремонта: очередь уже до горизонта.",
    "Игрок познакомился с асфальтом настолько близко, что они почти друзья.",
    "Смертей много, опыта ещё больше. Следующий раунд обязан быть личным.",
    "Похоже, соперники договорились. Или просто очень удачно совпали.",
    "Три минуты пролетели быстро. Особенно между одним респауном и следующим."
  },
  player_low_kills = {
    "Игрок сегодня экономил силы. Соперники почему-то не оценили деликатность.",
    "Фрагов немного, зато каждый контакт был наполнен смыслом.",
    "Тактическая пауза длилась почти весь раунд. В следующем можно активнее.",
    "Игрок выбирал моменты. Иногда моменты выбирали кого-то другого.",
    "Не каждый раунд обязан быть бойней. Хотя соперники явно не согласны."
  },
  bot_winner = {
    "%s забрал первое место. Искусственный интеллект сегодня без шуток.",
    "%s выиграл раунд и теперь требует отдельный гараж.",
    "Победитель — %s. Похоже, боту выдали секретный гоночный диплом.",
    "%s оказался опаснее всех. Пора проверить, кто писал ему поведение.",
    "Сегодня %s раздавал удары, а не советы по траектории.",
    "%s на вершине таблицы. Его процессор явно был в ударе.",
    "%s победил. Остальным ботам рекомендовано обновить тактику.",
    "Лучший результат у %s. Человек, кажется, недооценил соперника."
  },
  no_kills = {
    "Ни одного убийства. Зато кузовные панели познакомились друг с другом.",
    "Раунд без фрагов: редкий случай, когда все почти договорились.",
    "Все выжили? Нет. Просто никто не оформил результативный контакт.",
    "Оружия нет, но бамперы старались изо всех сил.",
    "Слишком много манёвров и слишком мало решительности. Бывает.",
    "Три минуты контактов, дыма и вопросов без ответов."
  },
  general = {
    "Три минуты хаоса закончились. Страховые компании временно недоступны.",
    "Асфальт остался на месте. Автомобили — не все.",
    "Механики просят больше не называть это обычной тренировкой.",
    "В этом раунде победила скорость. А иногда — случайность и плохой тормозной путь.",
    "Гонка закончилась, но несколько бамперов до сих пор не нашли владельцев.",
    "Кажется, трасса видела многое. Но к такому её не готовили.",
    "Три минуты пролетели. У кого-то — вместе с капотом.",
    "Судьи пересмотрели повторы и решили: лучше просто показать таблицу.",
    "Никаких обид. Это всего лишь игра. Бамперы, правда, могут не согласиться.",
    "Пилоты разошлись по гаражам. Кузовщики остались на ночную смену.",
    "Неплохой раунд: немного скорости, немного дыма и много работы для эвакуатора.",
    "Соперники сделали всё возможное. Некоторые — даже несколько раз."
  }
}

local function chooseRoundBanter(results)
  local player, playerRank = nil, nil
  for i = 1, #results do
    if results[i].index == 0 then player, playerRank = results[i], i; break end
  end
  local function pick(key)
    local pool = ROUND_BANTER[key] or ROUND_BANTER.general
    return pool[math.random(1, #pool)]
  end
  if not player then return pick("general") end
  if player.kills >= 4 then return pick("player_dominant") end
  if player.deaths == 0 and player.bestSurvival >= 100 then return pick("player_survivor") end
  if playerRank == 1 then return pick("player_wins") end
  if player.deaths >= 3 and player.kills <= 1 then return pick("player_unlucky") end
  if player.kills <= 1 and player.deaths <= 1 and
      (results[1] and results[1].kills or 0) == 0 then return pick("no_kills") end
  if results[1] and results[1].index ~= 0 then
    return string.format(pick("bot_winner"), results[1].name)
  end
  if player.kills <= 1 then return pick("player_low_kills") end
  return pick("general")
end

local function addRoundAwards(results)
  local mostKills, longestSurvivor, mostDeaths, mostHeals = nil, nil, nil, nil
  local mostPlayerKills, mostRevengeKills, mostBountyKills = nil, nil, nil
  for i = 1, #results do
    local item = results[i]
    if not mostKills or item.kills > mostKills.kills then mostKills = item end
    if not longestSurvivor or item.bestSurvival > longestSurvivor.bestSurvival then
      longestSurvivor = item
    end
    if not mostDeaths or item.deaths > mostDeaths.deaths then mostDeaths = item end
    if not mostHeals or item.heals > mostHeals.heals then mostHeals = item end
    if not mostPlayerKills or item.playerKills > mostPlayerKills.playerKills then mostPlayerKills = item end
    if not mostRevengeKills or item.revengeKills > mostRevengeKills.revengeKills then
      mostRevengeKills = item
    end
    if not mostBountyKills or item.bountyKills > mostBountyKills.bountyKills then
      mostBountyKills = item
    end
  end
  if mostKills and mostKills.kills > 0 then
    addRoundHighlight(string.format("ГЛАВНЫЙ УНИЧТОЖИТЕЛЬ: %s — %d фрагов",
      mostKills.name, mostKills.kills), 5)
  end
  if longestSurvivor and longestSurvivor.bestSurvival >= 45 then
    addRoundHighlight(string.format("НЕУБИВАЕМЫЙ: %s — %.0f сек. без респауна",
      longestSurvivor.name, longestSurvivor.bestSurvival), 4)
  end
  if mostDeaths and mostDeaths.deaths >= 3 then
    addRoundHighlight(string.format("МАГНИТ ДЛЯ БАМПЕРОВ: %s — %d смертей",
      mostDeaths.name, mostDeaths.deaths), 3)
  end
  if mostHeals and mostHeals.heals > 0 then
    addRoundHighlight(string.format("АПТЕЧНЫЙ РЕЙДЕР: %s — %d аптечек",
      mostHeals.name, mostHeals.heals), 3)
  end
  if mostPlayerKills and mostPlayerKills.playerKills > 0 then
    addRoundHighlight(string.format("ОХОТНИК НА ИГРОКА: %s — %d раз",
      mostPlayerKills.name, mostPlayerKills.playerKills), 6)
  end
  if mostRevengeKills and mostRevengeKills.revengeKills > 0 then
    addRoundHighlight(string.format("МСТИТЕЛЬ: %s — %d реванша",
      mostRevengeKills.name, mostRevengeKills.revengeKills), 5)
  end
  if mostBountyKills and mostBountyKills.bountyKills > 0 then
    addRoundHighlight(string.format("КОНТРАКТНЫЙ ОХОТНИК: %s — %d контракта",
      mostBountyKills.name, mostBountyKills.bountyKills), 6)
  end
end

local function selectRoundLeader(sim)
  local bestIndex, bestScore = nil, -math.huge
  for index, entry in pairs(runtime.round.scores or {}) do
    if targetIsAvailable(index) then
      local car = ac.getCar(index)
      if car and car.isActive then
        local score = safe(entry.points) + safe(entry.kills) * 18
        if score > bestScore then
          bestScore, bestIndex = score, index
        end
      end
    end
  end
  return bestIndex
end

local function updateRoundEvents(sim)
  local round = runtime.round
  if round.eventType ~= nil and runtime.time >= safe(round.eventUntil) then
    round.eventType = nil
    round.eventTargetIndex = nil
    round.eventText = nil
  end

  if runtime.time < safe(round.nextEventAt) or
      runtime.time >= ROUND_DURATION - 18 then return end

  round.eventsStarted = safe(round.eventsStarted) + 1
  round.nextEventAt = runtime.time + 46
  if round.eventsStarted % 2 == 1 then
    local targetIndex = selectRoundLeader(sim)
    if targetIndex ~= nil then
      local target = ac.getCar(targetIndex)
      local name = getDriverName(targetIndex, target)
      round.eventType = "bounty"
      round.eventTargetIndex = targetIndex
      round.eventReward = round.eventsStarted >= 3 and 200 or 150
      round.eventUntil = runtime.time + 26
      round.eventText = "ОХОТА НА ЛИДЕРА: " .. name ..
        "  •  НАГРАДА +" .. tostring(round.eventReward)
      addRoundHighlight(round.eventText, 6)
      logEvent("ARMAGEDDON_EVENT type=BOUNTY target=%d reward=%d",
        targetIndex, round.eventReward)
    end
  else
    round.eventType = "double"
    round.eventTargetIndex = nil
    round.doublePointsUntil = runtime.time + 18.0
    round.eventUntil = round.doublePointsUntil
    round.eventText = "ДВОЙНЫЕ ОЧКИ ЗА УБИЙСТВА — 18 СЕКУНД!"
    addRoundHighlight(round.eventText, 6)
    logEvent("ARMAGEDDON_EVENT type=DOUBLE_POINTS duration=18")
  end
end

local function updateAdaptiveDifficulty(dt)
  local round = runtime.round
  round.difficultyTimer = safe(round.difficultyTimer) - dt
  if round.difficultyTimer > 0 then return end
  round.difficultyTimer = 1.5

  local player = round.scores and round.scores[0]
  local targetPressure = 1.0
  if player then
    local advantage = safe(player.kills) - safe(player.deaths)
    if player.kills >= 3 and advantage >= 2 then
      targetPressure = 1.16 + clamp((advantage - 2) * 0.015, 0, 0.06)
    elseif player.deaths >= 3 and advantage <= -2 then
      targetPressure = 0.96
    elseif advantage >= 2 then
      targetPressure = 1.08
    end
  end

  local current = safe(round.difficultyPressure, 1.0)
  round.difficultyPressure = clamp(current +
    (targetPressure - current) * 0.32, 0.94, 1.22)
end

local function beginRoundEnd(sim)
  local round = runtime.round
  if round.phase ~= "playing" then return end
  round.phase = "stopping"
  round.endRequested = false
  round.stopTimer = 0
  round.frozen = {}
  round.elapsed = math.min(runtime.time, ROUND_DURATION)
  round.endReason = round.endReason or "time"
  updateRoundSurvival()
  if round.endReason == "auto_rank" then
    addRoundHighlight("АВТОРАУНД: раунд ускоренно завершён", 7)
  else
    addRoundHighlight("Время раунда истекло — 3:00", 7)
  end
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
      round.commentary = chooseRoundBanter(round.results)
      addRoundAwards(round.results)
      if not round.careerApplied then
        local careerOK, careerReport = pcall(
          Career.completeRound, round.results, runtime.careerDriverByCarIndex)
        round.careerApplied = true
        if not careerOK then
          logEvent("ARMAGEDDON_CAREER_UPDATE_FAILED error=%s", tostring(careerReport))
        elseif type(careerReport) == "table" and careerReport.message then
          addRoundHighlight(careerReport.message, 8)
        end
      end
      runtime.careerOpen = false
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

-- Dev shortcut for the live Armageddon round. It keeps the current grid and
-- all actual score/stat entries, assigns only a random final player position,
-- then runs the same end-of-round, career and results path as a normal round.
function Armageddon.autoRound()
  if not runtime.active then
    return false, "Автораунд доступен только в активном режиме Armageddon"
  end
  local round = runtime.round
  if not round or round.phase ~= "playing" then
    return false, "Автораунд можно запустить только во время текущего раунда"
  end
  local sim = ac.getSim()
  if not sim then
    return false, "Игровая сессия недоступна"
  end

  local results = buildRoundResults()
  local participantCount = #results
  local hasPlayer = false
  for i = 1, participantCount do
    if results[i].index == 0 then
      hasPlayer = true
      break
    end
  end
  if not hasPlayer or participantCount < 2 then
    return false, "В текущем раунде недостаточно участников для определения места"
  end

  local playerRank = math.random(1, participantCount)
  round.autoPlayerRank = playerRank
  round.endReason = "auto_rank"
  round.endRequested = true

  beginRoundEnd(sim)
  -- Use the regular freeze/finalization path, but skip its normal waiting time.
  updateRoundFreeze(sim, ROUND_STOP_FORCE_TIME)
  if round.phase ~= "summary" then
    return false, "Не удалось сразу сформировать результаты текущего раунда"
  end

  addRoundHighlight(string.format(
    "АВТОРАУНД: случайно назначено %d-е место из %d",
    playerRank, participantCount), 8)
  logEvent("ARMAGEDDON_AUTO_ROUND place=%d participants=%d elapsed=%.1f",
    playerRank, participantCount, round.elapsed)
  return true, playerRank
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
    fireActive = false, fireAccum = 0,
    flipTimer = 0, stuckTime = 0, lastX = nil, lastZ = nil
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
      carState.wallEscapeSide = 0
      carState.wallEscapeFailures = 0
      carState.wallAvoidanceTimer = 0
      carState.wallAvoidanceSide = 0
      carState.flipTimer = 0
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
  runtime.careerOpen = false
  runtime.pairHitTimes = {}
  runtime.killBanner = nil
  runtime.round = newRoundState()
  runtime.achievementBanner = nil
  runtime.dialogue = nil
  runtime.round.medkitSpawnTimer = randomRange(
    MEDKIT_FIRST_SPAWN_MIN, MEDKIT_FIRST_SPAWN_MAX)
  ensureRoundParticipant(0, playerCar)
  for i = 1, #runtime.aiOrder do
    local index = runtime.aiOrder[i]
    local car = ac.getCar(index)
    if car and car.isActive then ensureRoundParticipant(index, car) end
  end
  runtime.careerDriverByCarIndex = {}
  loadCombatGifPlayers()
  Career.configurePortraitRoster(runtime.portraitAssetKeys, #runtime.aiOrder)
  local careerGrid = Career.beginRound(#runtime.aiOrder)
  for i = 1, #runtime.aiOrder do
    local carIndex = runtime.aiOrder[i]
    local driverId = careerGrid[i] or Career.driverForSlot(i)
    runtime.careerDriverByCarIndex[carIndex] = driverId
    local carState = runtime.cars[carIndex]
    if carState then carState.careerId = driverId end
    local score = runtime.round.scores[carIndex]
    if score then score.name = Career.getDriverName(driverId) end
  end
  runtime.round.scores[0].name = Career.getDriverName(Career.PLAYER_ID)
  runtime.round.careerContract = Career.getActiveContract()
  local currentCareerView = Career.getView()
  runtime.careerNewsSnapshot = {}
  for i = 1, #(currentCareerView.news or {}) do
    runtime.careerNewsSnapshot[i] = currentCareerView.news[i]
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

local function senseNearbyWalls(car, rayLength)
  rayLength = rayLength or WALL_DETECTION_DISTANCE
  local fx, fz = normalize2(car.look.x, car.look.z)
  local leftX, leftZ = normalize2(fx * math.cos(-0.62) + fz * math.sin(-0.62),
    -fx * math.sin(-0.62) + fz * math.cos(-0.62))
  local rightX, rightZ = normalize2(fx * math.cos(0.62) + fz * math.sin(0.62),
    -fx * math.sin(0.62) + fz * math.cos(0.62))
  return
    raycastWallDistance(car.position, fx, fz, rayLength),
    raycastWallDistance(car.position, leftX, leftZ, rayLength),
    raycastWallDistance(car.position, rightX, rightZ, rayLength),
    raycastWallDistance(car.position, -fx, -fz, rayLength)
end

local function beginWallEscape(carIndex, car, carState, front, left, right, rear)
  local side
  if math.abs(left - right) < 0.65 then
    side = ((carIndex + safe(carState.wallEscapeFailures)) % 2 == 0) and 1 or -1
  else
    side = left > right and 1 or -1
  end

  local speed = math.max(0, safe(car.speedMs))
  carState.wallEscapeFailures = safe(carState.wallEscapeFailures) + 1
  carState.wallEscapeSide = side
  carState.wallEscapeMode = rear > 3.2 and speed < 6.0 and "reverse" or "detour"
  carState.wallEscapeSteer = side
  carState.wallEscapeTimer = carState.wallEscapeMode == "reverse"
    and WALL_ESCAPE_DURATION or WALL_ESCAPE_DURATION + 0.45
  carState.wallEscapeCooldown = 0
  carState.wallEscapeStartX = car.position.x
  carState.wallEscapeStartZ = car.position.z
  carState.routeChaseUntil = runtime.time + 2.4
  carState.stuckTime = 0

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
    carState.targetRefresh = runtime.time + 2.0
  else
    carState.targetIndex = nil
    carState.targetRefresh = 0
  end

  if carState.wallEscapeMode == "reverse" then
    local reverseReady = type(physics) == "table" and
      type(physics.setCarAutoShifter) == "function" and
      type(physics.engageGear) == "function"
    if reverseReady then
      local autoOK = pcall(physics.setCarAutoShifter, carIndex, false)
      local gearOK = pcall(physics.engageGear, carIndex, -1)
      if not autoOK or not gearOK then
        carState.wallEscapeMode = "detour"
        carState.wallEscapeTimer = WALL_ESCAPE_DURATION + 0.45
        pcall(physics.setCarAutoShifter, carIndex, true)
      end
    else
      carState.wallEscapeMode = "detour"
      carState.wallEscapeTimer = WALL_ESCAPE_DURATION + 0.45
    end
  end

  logEvent("ARMAGEDDON_WALL_ESCAPE car=%d mode=%s side=%d attempt=%d front=%.2f left=%.2f right=%.2f rear=%.2f",
    carIndex, carState.wallEscapeMode, side, carState.wallEscapeFailures,
    front, left, right, rear)
end

local function runWallEscape(carIndex, car, carState, dt)
  if carState.wallEscapeMode == "reverse" then
    carState.wallEscapeTimer = math.max(0, safe(carState.wallEscapeTimer) - dt)
    local backedAway = distance2(car.position, {
      x = safe(carState.wallEscapeStartX, car.position.x),
      z = safe(carState.wallEscapeStartZ, car.position.z)
    }) >= 2.0
    if carState.wallEscapeTimer > 0 and not backedAway then
      setControls(carIndex, -safe(carState.wallEscapeSide, 1) * 0.62, 0.58, 0, 0)
      return true
    end

    if type(physics) == "table" and type(physics.setCarAutoShifter) == "function" then
      pcall(physics.setCarAutoShifter, carIndex, true)
    end
    carState.wallEscapeMode = "detour"
    carState.wallEscapeTimer = WALL_ESCAPE_DURATION + 0.55
    carState.wallEscapeStartX = car.position.x
    carState.wallEscapeStartZ = car.position.z
  end

  if carState.wallEscapeMode == "detour" then
    carState.wallEscapeTimer = math.max(0, safe(carState.wallEscapeTimer) - dt)
    local front, left, right = senseNearbyWalls(car, 9.0)
    local side = safe(carState.wallEscapeSide, 1)
    local chosenClearance = side > 0 and left or right
    local alternateClearance = side > 0 and right or left
    if chosenClearance < 2.5 and alternateClearance > chosenClearance + 0.7 then
      side = -side
      carState.wallEscapeSide = side
    end

    local speed = math.max(0, safe(car.speedMs))
    local steer = clamp(side * 0.92, -1, 1)
    local gas = speed < 5.5 and 0.66 or 0.40
    local brake = speed > 13 and front < 2.1 and 0.18 or 0
    setControls(carIndex, steer, gas, brake, 0)

    if carState.wallEscapeTimer > 0 then return true end

    local progress = distance2(car.position, {
      x = safe(carState.wallEscapeStartX, car.position.x),
      z = safe(carState.wallEscapeStartZ, car.position.z)
    })
    local escaped = progress >= 1.8 or (front > 5.0 and progress >= 1.0)
    if escaped then
      carState.wallEscapeFailures = 0
      carState.wallEscapeCooldown = WALL_ESCAPE_COOLDOWN
      carState.wallEscapeMode = nil
      carState.wallEscapeSteer = 0
      carState.wallEscapeStartX = nil
      carState.wallEscapeStartZ = nil
      carState.stuckTime = 0
      carState.lastX, carState.lastZ = car.position.x, car.position.z
      carState.targetRefresh = 0
      carState.routeChaseUntil = runtime.time + 2.0
      logEvent("ARMAGEDDON_WALL_ESCAPE_END car=%d result=DETOURED progress=%.2f",
        carIndex, progress)
      return false
    end

    logEvent("ARMAGEDDON_WALL_ESCAPE_END car=%d result=BLOCKED progress=%.2f attempts=%d",
      carIndex, progress, safe(carState.wallEscapeFailures))
    if safe(carState.wallEscapeFailures) >= 2 then
      if teleportForRecovery(carIndex, car, carState, "WALL_ESCAPE_FAILED") then
        return true
      end
      carState.wallEscapeFailures = 1
    end

    if type(physics) == "table" and type(physics.setCarAutoShifter) == "function" then
      pcall(physics.setCarAutoShifter, carIndex, true)
    end
    carState.wallEscapeMode = nil
    carState.wallEscapeSteer = 0
    carState.wallEscapeTimer = 0
    carState.wallEscapeStartX = nil
    carState.wallEscapeStartZ = nil
    carState.wallEscapeCooldown = 0.8
    carState.stuckTime = 0
    carState.lastX, carState.lastZ = car.position.x, car.position.z
    return false
  end
  return false
end

local function recoverBotIfNeeded(carIndex, car, carState, dt)
  local speed = math.max(0, safe(car.speedMs))
  local upY = safe(car.up and car.up.y, 1)
  if upY < -0.12 or (upY < 0.28 and speed < 1.8) then
    carState.flipTimer = safe(carState.flipTimer) + dt
  else
    carState.flipTimer = 0
  end
  if carState.flipTimer >= FLIP_RECOVERY_TIME then
    if teleportForRecovery(carIndex, car, carState, "BOT_ROLLOVER") then return true end
    carState.flipTimer = FLIP_RECOVERY_TIME - 1.0
  end

  carState.wallEscapeCooldown = math.max(0, safe(carState.wallEscapeCooldown) - dt)
  if safe(carState.wallEscapeTimer) > 0 or carState.wallEscapeMode ~= nil then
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

  if speed < 2.0 and safe(car.gas) > 0.35 and moved < 0.18 then
    carState.stuckTime = safe(carState.stuckTime) + dt
  else
    carState.stuckTime = 0
  end

  if carState.wallEscapeCooldown <= 0 then
    local front, left, right, rear = senseNearbyWalls(car)
    local trackContact = safe(car.collidedWith, -1) == 0 and
      safe(car.collisionDepth) > 0.015
    local blockedAhead = front < WALL_DETECTION_DISTANCE * 0.78
    local wallStuck = speed < 8.5 or
      (trackContact and speed < 13.0) or carState.stuckTime > 0.35 or front < 3.0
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

  if carState.stuckTime >= STUCK_TELEPORT_TIME or
      carState.offRouteTime >= OFF_ROUTE_TELEPORT_TIME then
    local recoveryReason = carState.stuckTime >= STUCK_TELEPORT_TIME
      and "STUCK_10_SECONDS" or "OFF_ROUTE_10_SECONDS"
    if teleportForRecovery(carIndex, car, carState, recoveryReason) then
      return true
    end
    carState.stuckTime = math.min(carState.stuckTime, STUCK_TELEPORT_TIME - 1.0)
    carState.offRouteTime = math.min(carState.offRouteTime, OFF_ROUTE_TELEPORT_TIME - 1.0)
  end
  return false
end

local function calculateAttackAim(car, target, carState)
  local speed = math.max(0, safe(car.speedMs))
  local separation = distance2(car.position, target.position)
  local predictionTime = clamp(separation / math.max(20, speed + 10), 0.22, 1.05)
  local velocity = target.velocity
  local px = target.position.x + safe(velocity and velocity.x) * predictionTime
  local pz = target.position.z + safe(velocity and velocity.z) * predictionTime

  local targetFx, targetFz = normalize2(target.look.x, target.look.z)
  local targetRx, targetRz = targetFz, -targetFx
  local targetSpeed = math.max(0, safe(target.speedMs))

  if separation > 9.0 then
    if carState.role == "flank_left" then
      px = px - targetRx * 3.8 - targetFx * 1.2
      pz = pz - targetRz * 3.8 - targetFz * 1.2
    elseif carState.role == "flank_right" then
      px = px + targetRx * 3.8 - targetFx * 1.2
      pz = pz + targetRz * 3.8 - targetFz * 1.2
    elseif carState.role == "intercept" then
      local lead = clamp(targetSpeed * 0.48, 4.0, 10.0)
      px = px + targetFx * lead
      pz = pz + targetFz * lead
    elseif carState.role == "rear_hunter" then
      px = px - targetFx * 4.5
      pz = pz - targetFz * 4.5
    end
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

local function applyWallAvoidanceAim(car, carState, aimX, aimZ, dt)
  carState.wallAvoidanceTimer = math.max(0, safe(carState.wallAvoidanceTimer) - dt)
  local front, left, right = senseNearbyWalls(car, WALL_AVOIDANCE_LOOKAHEAD)

  if front < WALL_AVOIDANCE_LOOKAHEAD * 0.82 then
    local side
    if math.abs(left - right) < 0.7 then
      side = (safe(carState.ordinal, 1) % 2 == 0) and 1 or -1
    else
      side = left > right and 1 or -1
    end
    carState.wallAvoidanceSide = side
    carState.wallAvoidanceTimer = 0.95
  end
  if carState.wallAvoidanceTimer <= 0 then return aimX, aimZ end

  local side = safe(carState.wallAvoidanceSide, 1)
  local chosenClearance = side > 0 and left or right
  local alternateClearance = side > 0 and right or left
  if chosenClearance < 3.0 and alternateClearance > chosenClearance + 0.8 then
    side = -side
    carState.wallAvoidanceSide = side
  end

  local fx, fz = normalize2(car.look.x, car.look.z)
  local leftX, leftZ = -fz, fx
  local forwardDistance = clamp(front * 0.52, 2.8, 7.5)
  local lateralDistance = clamp((WALL_AVOIDANCE_LOOKAHEAD - front) * 0.48, 3.0, 6.0)
  return car.position.x + fx * forwardDistance + leftX * side * lateralDistance,
    car.position.z + fz * forwardDistance + leftZ * side * lateralDistance
end

local function updateAttacker(carIndex, car, carState, sim, dt)
  local player = ac.getCar(0)
  local playerClose = targetIsAvailable(0) and player and player.isActive and
    distance2(car.position, player.position) <= FORCED_PLAYER_PRIORITY_DISTANCE
  local grudgeTarget = chooseCareerRivalTarget(carIndex, carState, car)

  if grudgeTarget ~= nil then
    carState.targetIndex = grudgeTarget
    carState.role = "ram"
    carState.targetRefresh = runtime.time + 0.9
  elseif playerClose then
    carState.targetIndex = 0
    carState.role = carState.attackPlannedRole or carState.baseRole or "ram"
    carState.targetRefresh = runtime.time + 0.65
  elseif targetIsAvailable(0) and Career.shouldHuntPlayer(carState.careerId) then
    carState.targetIndex = 0
    carState.role = carState.attackPlannedRole or carState.baseRole or "ram"
    carState.targetRefresh = runtime.time + 0.65
  elseif runtime.round.eventType == "bounty" and
      runtime.round.eventTargetIndex ~= carIndex and
      targetIsAvailable(runtime.round.eventTargetIndex) then
    carState.targetIndex = runtime.round.eventTargetIndex
    carState.role = carState.attackPlannedRole or carState.baseRole or "ram"
    carState.targetRefresh = runtime.time + 1.0
  elseif carState.revengeTargetIndex ~= nil and
      runtime.time <= safe(carState.revengeUntil) and
      targetIsAvailable(carState.revengeTargetIndex) then
    carState.targetIndex = carState.revengeTargetIndex
    carState.role = "ram"
    carState.targetRefresh = runtime.time + 1.0
  elseif carState.targetIndex == nil or runtime.time >= safe(carState.targetRefresh) or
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
    setControls(carIndex, 0, 0.78, 0, 0)
    carState.steer = 0
    return
  end

  local separation = distance2(car.position, target.position)
  if carState.attackTargetIndex ~= targetIndex then
    carState.attackTargetIndex = targetIndex
    carState.attackBestDistance = separation
    carState.attackNoProgressTimer = 0
  elseif separation < safe(carState.attackBestDistance, math.huge) - 0.9 then
    carState.attackBestDistance = separation
    carState.attackNoProgressTimer = 0
  else
    carState.attackNoProgressTimer = safe(carState.attackNoProgressTimer) + dt
  end

  if carState.attackNoProgressTimer >= 3.8 then
    carState.attackReplans = safe(carState.attackReplans) + 1
    local roleIndex = ((safe(carState.ordinal, 1) + carState.attackReplans - 1) %
      #BOT_TACTICAL_ROLES) + 1
    local nextRole = BOT_TACTICAL_ROLES[roleIndex]
    carState.attackPlannedRole = nextRole
    carState.role = nextRole
    carState.attackBestDistance = separation
    carState.attackNoProgressTimer = 0
    carState.targetRefresh = runtime.time + 0.8
    if carState.attackReplans % 2 == 0 then
      carState.targetIndex = nil
      carState.attackTargetIndex = nil
    end
    logEvent("ARMAGEDDON_ATTACK_REPLAN car=%d target=%d role=%s cycle=%d",
      carIndex, targetIndex, carState.role, carState.attackReplans)
  end

  local aimX, aimZ = calculateAttackAim(car, target, carState)
  local routeAimX, routeAimZ = routeChaseAim(car, target, carState)
  if routeAimX and routeAimZ and separation > 18 then
    aimX, aimZ = routeAimX, routeAimZ
  end
  aimX, aimZ = applyWallAvoidanceAim(car, carState, aimX, aimZ, dt)

  local dx = aimX - car.position.x
  local dz = aimZ - car.position.z
  local targetDistance = math.sqrt(dx * dx + dz * dz)
  if targetDistance < 0.5 then targetDistance = 0.5 end

  local fx, fz = normalize2(car.look.x, car.look.z)
  local alpha = signedAngle(fx, fz, dx / targetDistance, dz / targetDistance)
  local curvature = 2 * math.sin(alpha) / math.max(4.0, targetDistance)
  local pressure = clamp(safe(runtime.round.difficultyPressure, 1.0), 0.94, 1.22)
  local steerTarget = clamp(curvature * 5.8 * pressure + alpha * 0.09, -1, 1)
  local steerMix = clamp(dt * (8.5 + pressure * 1.8), 0, 1)
  carState.steer = safe(carState.steer) +
    (steerTarget - safe(carState.steer)) * steerMix

  local targetSpeed = clamp((safe(target.speedMs) + 18.0) * pressure,
    ATTACK_SPEED_MIN * pressure, ATTACK_SPEED_MAX * pressure)
  if targetDistance > 38 then
    targetSpeed = math.min(ATTACK_SPEED_MAX * pressure, targetSpeed + 5)
  end
  if math.abs(alpha) > 1.65 then targetSpeed = math.min(targetSpeed, 29.0 * pressure) end
  if math.abs(alpha) > 2.25 then targetSpeed = math.min(targetSpeed, 21.0 * pressure) end
  if carState.health <= CRITICAL_HEALTH_THRESHOLD then
    targetSpeed = math.min(targetSpeed,
      ATTACK_SPEED_MAX * CRITICAL_BOT_SPEED_RATIO * pressure)
  end

  local speed = math.max(0, safe(car.speedMs))
  local error = targetSpeed - speed
  local gas, brake
  if error >= 0 then
    gas = clamp(0.66 + error * 0.05, 0.35, 1)
    brake = 0
  else
    gas = 0
    brake = clamp(-error * 0.07, 0, 0.82)
  end
  if separation < 7.0 then
    gas = math.max(gas, 0.80)
    brake = 0
  end

  carState.lastCombatAt = safe(carState.lastCombatAt, runtime.time)
  if runtime.time - carState.lastCombatAt > 18 and
      runtime.time >= safe(carState.outOfCombatReplanAt) then
    carState.attackNoProgressTimer = math.max(
      safe(carState.attackNoProgressTimer), 2.4)
    carState.targetRefresh = runtime.time
    carState.outOfCombatReplanAt = runtime.time + 6.0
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
    appliedRestrictor = nil, fireActive = false, fireAccum = 0,
    flipTimer = 0, stuckTime = 0, lastX = nil, lastZ = nil
  }
  -- Clear any throttle/brake override left by the previous Armageddon controller
  -- version once, then leave the player's controls untouched during normal play.
  releaseControls(0)
  runtime.killBanner = nil
  runtime.fireEmitter = nil
  runtime.playerFireEmitter = nil
  runtime.explosionFlameEmitter = nil
  runtime.explosionSparksEmitter = nil
  runtime.explosionSmokeEmitter = nil
  runtime.explosionKicks = {}
  runtime.dialogue = nil
  runtime.achievementBanner = nil
  runtime.careerOpen = false
  runtime.careerFocusRank = nil
  runtime.careerDriverByCarIndex = {}
  runtime.dialogueCooldownUntil = 0
  runtime.driftTime = 0
  runtime.driftCooldownUntil = 0
  if ac.Particles and type(ac.Particles.Flame) == "function" then
    local flameOK, emitter = pcall(ac.Particles.Flame, {
      color = rgbm(1.0, 0.48, 0.08, 0.92),
      size = 2.35,
      temperatureMultiplier = 1.22,
      flameIntensity = 2.15
    })
    if flameOK then runtime.fireEmitter = emitter end

    -- The player's flame starts at the front edge of the bonnet.
    -- A broader particle with reduced intensity keeps it short and wide.
    local playerFlameOK, playerEmitter = pcall(ac.Particles.Flame, {
      color = rgbm(1.0, 0.42, 0.08, 0.90),
      size = 3.8,
      temperatureMultiplier = 0.98,
      flameIntensity = 0.72
    })
    if playerFlameOK then
      -- Detach the emitter from car-space orientation/velocity. Its position is
      -- supplied in world coordinates below, so the plume must remain world-up.
      playerEmitter.carIndex = -1
      runtime.playerFireEmitter = playerEmitter
    end

    local burstFlameOK, burstFlame = pcall(ac.Particles.Flame, {
      color = rgbm(1.0, 0.62, 0.16, 1.0),
      size = 3.5,
      temperatureMultiplier = 1.3,
      flameIntensity = 2.65
    })
    if burstFlameOK then runtime.explosionFlameEmitter = burstFlame end
  end
  if ac.Particles and type(ac.Particles.Sparks) == "function" then
    local sparksOK, sparks = pcall(ac.Particles.Sparks, {
      color = rgbm(1.0, 0.62, 0.18, 1.0),
      life = 1.7,
      size = 0.52,
      directionSpread = 1.35,
      positionSpread = 0.5
    })
    if sparksOK then runtime.explosionSparksEmitter = sparks end
  end
  if ac.Particles and type(ac.Particles.Smoke) == "function" then
    local smokeOK, smoke = pcall(ac.Particles.Smoke, {
      color = rgbm(0.10, 0.085, 0.065, 0.88),
      colorConsistency = 0.8,
      thickness = 0.95,
      life = 2.1,
      size = 1.35,
      spreadK = 1.4,
      growK = 1.8,
      targetYVelocity = 0.65
    })
    if smokeOK then runtime.explosionSmokeEmitter = smoke end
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
  loadCombatGifPlayers()
  Career.configurePortraitRoster(runtime.portraitAssetKeys, #runtime.aiOrder)
  ensureRoundParticipant(0, playerCar)
  runtime.careerDriverByCarIndex = {}
  local careerGrid = Career.beginRound(#runtime.aiOrder)
  for i = 1, #runtime.aiOrder do
    local carIndex = runtime.aiOrder[i]
    local driverId = careerGrid[i] or Career.driverForSlot(i)
    runtime.careerDriverByCarIndex[carIndex] = driverId
    local carState = runtime.cars[carIndex]
    if carState then carState.careerId = driverId end
    local score = runtime.round.scores[carIndex]
    if score then score.name = Career.getDriverName(driverId) end
  end
  runtime.round.scores[0].name = Career.getDriverName(Career.PLAYER_ID)
  if #runtime.aiOrder == 0 then
    runtime.active = false
    runtime.cars = {}
    runtime.originalAggression = {}
    runtime.aiOrder = {}
    runtime.routeMetrics = nil
    runtime.helpers = nil
    return false, "Добавьте AI-соперников для режима Armageddon"
  end

  runtime.round.careerContract = Career.getActiveContract()
  local initialCareerView = Career.getView()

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
  local emitter = carIndex == 0 and runtime.playerFireEmitter or runtime.fireEmitter
  if not emitter or not carState or not carState.fireActive or
      not car or not car.isActive or not car.position then return end
  carState.fireAccum = safe(carState.fireAccum) + dt
  local emissionInterval = carIndex == 0 and 0.12 or 0.085
  if carState.fireAccum < emissionInterval then return end
  carState.fireAccum = 0

  local fx, fz = normalize2(car.look and car.look.x or 0, car.look and car.look.z or 1)
  local position
  local flameVelocity
  local particleCount
  if carIndex == 0 then
    -- Car look points forward: move the emitter from the vehicle centre to
    -- the bonnet, while keeping it just above the front bodywork.
    local hoodForward = 1.05
    local hoodHeight = math.max(0.35, safe(car.aabbCenter and car.aabbCenter.y) + 0.08)
    position = vec3(
      car.position.x + fx * hoodForward,
      car.position.y + hoodHeight,
      car.position.z + fz * hoodForward)
    -- Emit in world-up direction: vehicle speed and direction do not tilt the flame.
    flameVelocity = vec3(0, 0.85, 0)
    particleCount = 11
  else
    local rearOffset = 0.62
    position = vec3(
      car.position.x - fx * rearOffset,
      car.position.y + math.max(0.55, safe(car.aabbCenter and car.aabbCenter.y) + 0.18),
      car.position.z - fz * rearOffset)
    local velocity = car.velocity or vec3(0, 0, 0)
    flameVelocity = vec3(-safe(velocity.x), safe(velocity.y) + 1.25, -safe(velocity.z))
    particleCount = 4
  end
  pcall(emitter.emit, emitter, position, flameVelocity, particleCount)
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
  updateRoundEvents(sim)
  updateAdaptiveDifficulty(dt)

  local playerCar = ac.getCar(0)
  if playerCar and playerCar.isActive then
    if runtime.player.phase == "active" then updateDriftAchievement(playerCar, dt) end
    updateExplosionKick(0, playerCar, dt)
    local playerHandled = updateDeathState(0, playerCar, runtime.player, dt, true)
    emitFireForCar(0, playerCar, runtime.player, dt)
    if not playerHandled and runtime.player.phase == "active" then
      recoverPlayerIfNeeded(playerCar, dt)
    end
  end

  for _, carIndex in ipairs(runtime.aiOrder) do
    local car = ac.getCar(carIndex)
    local carState = runtime.cars[carIndex]
    if car and car.isActive and carState then
      updateExplosionKick(carIndex, car, dt)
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
    originalRestrictor = 0, restrictorApplied = false, appliedRestrictor = nil,
    fireActive = false, fireAccum = 0, flipTimer = 0, stuckTime = 0,
    lastX = nil, lastZ = nil }
  runtime.round = newRoundState()
  runtime.killBanner = nil
  runtime.fireEmitter = nil
  runtime.playerFireEmitter = nil
  runtime.explosionFlameEmitter = nil
  runtime.explosionSparksEmitter = nil
  runtime.explosionSmokeEmitter = nil
  runtime.explosionKicks = {}
  for _, player in pairs(runtime.gifPlayers or {}) do
    if player and type(player.pause) == "function" then
      pcall(player.pause, player)
    end
  end
  runtime.gifPlayers = {}
  runtime.dialogue = nil
  runtime.achievementBanner = nil
  runtime.careerOpen = false
  runtime.careerDriverByCarIndex = {}
  runtime.dialogueCooldownUntil = 0
  runtime.driftTime = 0
  runtime.driftCooldownUntil = 0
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

function Armageddon.resetCareer()
  if runtime.active then Armageddon.stop() end
  Career.reset()
  return true
end

return Armageddon