-- RoutePilot/armageddon_career.lua
-- Persistent championship with 20 AI opponents and a 40-name portrait reserve.

local Career = {}
local DRIVER_COUNT = 21 -- Player + 20 AI opponents
local PLAYER_ID = 21
local STORAGE_PREFIX = "RoutePilot.ArmageddonCareer."

-- Forty unique identities kept as a reserve for portrait assignment.
-- The active championship uses only the first twenty AI identities.
local PORTRAIT_NAME_POOL = {
  "Adrian Keller",
  "Valentina Rossi",
  "Viktor Sokolov",
  "Freya Bergström",
  "Dante Moretti",
  "Emilia Falk",
  "Leon Hartmann",
  "Nadia Orlova",
  "Rafael Costa",
  "Sofia Bellini",
  "Nikolai Volkov",
  "Lara Voss",
  "Axel Lindström",
  "Isabella Conti",
  "Mateo Alvarez",
  "Yuna Mori",
  "Elias Novak",
  "Mila Dragunova",
  "Damian Cross",
  "Amara Diallo",
  "Roman Petrov",
  "Elena Markovic",
  "Enzo Ricci",
  "Clara Beaumont",
  "Kai Nakamura",
  "Bianca Romano",
  "Stefan Weiss",
  "Anya Lebedeva",
  "Marcus Sterling",
  "Victoria Sinclair",
  "Theo Laurent",
  "Noemi Fischer",
  "Milan Kovac",
  "Aurora De Luca",
  "Gabriel Moreau",
  "Camille Laurent",
  "Dorian Blackwood",
  "Selene Varga",
  "Felix Wagner",
  "Maya Whitmore"
}
local DRIVER_NAMES = {
  "Adrian Keller", "Valentina Rossi", "Viktor Sokolov", "Freya Bergström",
  "Dante Moretti", "Emilia Falk", "Leon Hartmann", "Nadia Orlova",
  "Rafael Costa", "Sofia Bellini", "Nikolai Volkov", "Lara Voss",
  "Axel Lindström", "Isabella Conti", "Mateo Alvarez", "Yuna Mori",
  "Elias Novak", "Mila Dragunova", "Damian Cross", "Amara Diallo", "Игрок"
}
local DRIVER_GENDERS = {
  "male", "female", "male", "female", "male", "female", "male",
  "female", "male", "female", "male", "female", "male", "female",
  "male", "female", "male", "female", "male", "female", "male"
}

local styles = {
  "Агрессор", "Охотник", "Тактик", "Мститель", "Одиночка",
  "Провокатор", "Хищник", "Таран", "Выживальщик", "Безумец"
}

local storageCache = {}
local state = {
  initialized = false, rounds = 0,
  drivers = {}, relations = {}, news = {}, plans = {},
  gridIds = {}, huntPlayer = {}, lastReport = nil, rankHistory = {},
  lastAnnouncedRival = 0,
  portraitDriverIds = {},
  portraitKeyByDriverId = {},
  activeContract = nil, lastContractReport = nil,
  contractStreak = 0, contractWins = 0, contractPoints = 0, lastContractType = ""
}

local function clamp(v, lo, hi)
  return math.max(lo, math.min(hi, v))
end

local function storageValue(key, default)
  if storageCache[key] ~= nil then return storageCache[key].value end
  local value = default
  if type(ac) == "table" and type(ac.storage) == "function" then
    local ok, stored = pcall(ac.storage, STORAGE_PREFIX .. key, default)
    if ok and stored and type(stored.get) == "function" then
      local readOK, readValue = pcall(stored.get, stored)
      if readOK and readValue ~= nil then value = readValue end
      storageCache[key] = { wrapper = stored, value = value }
      return value
    end
  end
  storageCache[key] = { value = value }
  return value
end

local function setStorage(key, value)
  local cached = storageCache[key]
  if not cached then
    storageValue(key, value)
    cached = storageCache[key]
  end
  if cached then
    cached.value = value
    if cached.wrapper and type(cached.wrapper.set) == "function" then
      pcall(cached.wrapper.set, cached.wrapper, value)
    end
  end
end

local function driverKey(id, field)
  return "driver_" .. tostring(id) .. "_" .. field
end

-- A close starting field makes the first strong rounds rewarding. AI ratings
-- rise in small tiers, so each new group becomes progressively harder to pass.
local function initialCareerRating(id)
  if id == PLAYER_ID then return 1000 end
  return 1015 + (DRIVER_COUNT - 1 - id) * 14
end

local function addNews(message)
  table.insert(state.news, 1, tostring(message))
  while #state.news > 14 do table.remove(state.news) end
  for i = 1, 8 do setStorage("news_" .. i, state.news[i] or "") end
end

local function getRelationKey(a, b)
  if a > b then a, b = b, a end
  return tostring(a) .. "_" .. tostring(b)
end

local function relation(a, b)
  if not a or not b or a == b then return 0 end
  local key = getRelationKey(a, b)
  local value = state.relations[key]
  if value == nil then
    value = storageValue("relation_" .. key, 0)
    state.relations[key] = value
  end
  return value
end

local function setRelation(a, b, value)
  if not a or not b or a == b then return end
  local key = getRelationKey(a, b)
  value = math.floor(clamp(value, -100, 100))
  state.relations[key] = value
  setStorage("relation_" .. key, value)
end

local function getDriver(id)
  return state.drivers[id]
end

local function sortDrivers()
  local order = {}
  for id = 1, DRIVER_COUNT do order[#order + 1] = id end
  table.sort(order, function(a, b)
    local da, db = state.drivers[a], state.drivers[b]
    if da.rating ~= db.rating then return da.rating > db.rating end
    if da.deaths ~= db.deaths then return da.deaths < db.deaths end
    local rateA = da.deaths / math.max(1, da.wins + da.losses)
    local rateB = db.deaths / math.max(1, db.wins + db.losses)
    if rateA ~= rateB then return rateA < rateB end
    if da.wins ~= db.wins then return da.wins > db.wins end
    if da.streak ~= db.streak then return da.streak > db.streak end
    if da.losses ~= db.losses then return da.losses < db.losses end
    if da.kills ~= db.kills then return da.kills > db.kills end
    return a < b
  end)
  for rank = 1, #order do state.drivers[order[rank]].rank = rank end
  return order
end

local function migrateRoster()
  if tonumber(storageValue("roster_schema", 0)) >= 1 then return end
  -- Keep the existing career data while moving Player from slot 1 to slot 21.
  local fields = { "rating", "wins", "losses", "kills", "deaths", "streak" }
  local oldDrivers, oldRelations, oldOwners = {}, {}, {}
  for id = 1, DRIVER_COUNT do
    oldDrivers[id] = {}
    local defaults = { rating = id == 1 and 650 or
      (1540 - id * 8 + ((id * 37) % 17) * 2) }
    for _, field in ipairs(fields) do
      oldDrivers[id][field] = storageValue(driverKey(id, field), defaults[field] or 0)
    end
  end
  local function mapId(id) return id == 1 and PLAYER_ID or id - 1 end
  for a = 1, DRIVER_COUNT do
    for b = a + 1, DRIVER_COUNT do
      oldRelations[#oldRelations + 1] = {
        a = mapId(a), b = mapId(b),
        value = storageValue("relation_" .. a .. "_" .. b, 0)
      }
    end
  end
  for id = 2, DRIVER_COUNT do oldOwners[id - 1] = storageValue("portrait_owner_" .. id, "") end
  for oldId = 1, DRIVER_COUNT do
    local newId = mapId(oldId)
    for _, field in ipairs(fields) do setStorage(driverKey(newId, field), oldDrivers[oldId][field]) end
  end
  for _, item in ipairs(oldRelations) do
    local a, b = item.a, item.b
    if a > b then a, b = b, a end
    setStorage("relation_" .. a .. "_" .. b, item.value)
  end
  for id = 1, DRIVER_COUNT - 1 do setStorage("portrait_owner_" .. id, oldOwners[id] or "") end
  setStorage("portrait_owner_" .. DRIVER_COUNT, "")
  local rival = math.floor(tonumber(storageValue("last_announced_rival", 0)) or 0)
  if rival >= 1 and rival <= DRIVER_COUNT then setStorage("last_announced_rival", mapId(rival)) end
  setStorage("roster_schema", 1)
end

local function initialize()
  if state.initialized then return end
  migrateRoster()
  state.initialized = true
  state.rounds = storageValue("rounds", 0)
  state.lastAnnouncedRival = storageValue("last_announced_rival", 0)
  state.contractStreak = math.max(0, tonumber(storageValue("contract_streak", 0)) or 0)
  state.contractWins = math.max(0, tonumber(storageValue("contract_wins", 0)) or 0)
  state.contractPoints = math.max(0, tonumber(storageValue("contract_points", 0)) or 0)
  state.lastContractType = tostring(storageValue("last_contract_type", "") or "")
  state.lastContractReport = {
    title = storageValue("contract_report_title", ""),
    success = storageValue("contract_report_success", false) == true,
    bonus = tonumber(storageValue("contract_report_bonus", 0)) or 0,
    streak = tonumber(storageValue("contract_report_streak", 0)) or 0,
    message = storageValue("contract_report_message", "")
  }
  state.rankHistory = {}
  for i = 1, 10 do
    local rank = storageValue("rank_history_" .. i, 0)
    if type(rank) == "number" and rank >= 1 and rank <= DRIVER_COUNT then
      state.rankHistory[#state.rankHistory + 1] = rank
    end
  end
  state.lastReport = {
    rankBefore = clamp(tonumber(storageValue("report_rank_before", DRIVER_COUNT)) or DRIVER_COUNT, 1, DRIVER_COUNT),
    rankAfter = clamp(tonumber(storageValue("report_rank_after", DRIVER_COUNT)) or DRIVER_COUNT, 1, DRIVER_COUNT),
    ratingBefore = storageValue("report_rating_before", 1485),
    ratingAfter = storageValue("report_rating_after", 1485),
    ratingDelta = storageValue("report_rating_delta", 0),
    place = storageValue("report_place", 0),
    fieldSize = storageValue("report_field_size", 0),
    kills = storageValue("report_kills", 0),
    headline = storageValue("report_headline", "ЧЕМПИОНАТ НАЧИНАЕТСЯ"),
    detail = storageValue("report_detail", "Первый заезд определит вашу стартовую позицию")
  }
  for id = 1, DRIVER_COUNT do
    local initialRating = initialCareerRating(id)
    local name = DRIVER_NAMES[id] or ("Гонщик " .. tostring(id))
    state.drivers[id] = {
      id = id, name = name, gender = DRIVER_GENDERS[id] or "male", style = id == PLAYER_ID and "Игрок" or styles[((id * 7) % #styles) + 1],
      rating = storageValue(driverKey(id, "rating"), initialRating),
      wins = storageValue(driverKey(id, "wins"), 0),
      losses = storageValue(driverKey(id, "losses"), 0),
      kills = storageValue(driverKey(id, "kills"), 0),
      deaths = storageValue(driverKey(id, "deaths"), 0),
      streak = storageValue(driverKey(id, "streak"), 0),
      rank = id
    }
  end
  -- Legacy Elo rebase is symmetric: no player-only floor, boost or death deduction.
  if tonumber(storageValue("rating_model_schema", 0)) < 1 then
    local ratings = {}
    for id = 1, DRIVER_COUNT do ratings[#ratings + 1] = state.drivers[id].rating end
    table.sort(ratings)
    local median = ratings[math.floor((#ratings + 1) / 2)]
    for id = 1, DRIVER_COUNT do
      local driver = state.drivers[id]
      driver.rating = math.floor(clamp(
        1400 + (driver.rating - median) * 0.55,
        1000, 1800) + 0.5)
      setStorage(driverKey(id, "rating"), driver.rating)
    end
    setStorage("rating_model_schema", 1)
  end

  -- Recalibrate every participant with the same transform. This also removes
  -- rating inflation from the former player-only contract reward.
  if tonumber(storageValue("rating_balance_schema", 0)) < 2 then
    local ratings = {}
    for id = 1, DRIVER_COUNT do ratings[#ratings + 1] = state.drivers[id].rating end
    table.sort(ratings)
    local median = ratings[math.floor((#ratings + 1) / 2)]
    for id = 1, DRIVER_COUNT do
      local driver = state.drivers[id]
      driver.rating = math.floor(clamp(
        1400 + (driver.rating - median) * 0.40,
        1200, 1600) + 0.5)
      setStorage(driverKey(id, "rating"), driver.rating)
    end
    setStorage("rating_balance_schema", 2)
  end

  -- Old saves could retain the legacy player rating floor (650), leaving the
  -- player permanently far below AI even after excellent rounds. Reset the
  -- rating baseline for the entire field equally; keep all career statistics.
  if tonumber(storageValue("rating_balance_schema", 0)) < 3 then
    for id = 1, DRIVER_COUNT do
      state.drivers[id].rating = 1400
      setStorage(driverKey(id, "rating"), 1400)
    end
    setStorage("rating_balance_schema", 3)
  end

  -- Start the revised career once from a clean, consistent championship state.
  -- AI ratings form ascending tiers; the player begins below the weakest rival.
  if tonumber(storageValue("career_progression_schema", 0)) < 2 then
    for id = 1, DRIVER_COUNT do
      local driver = state.drivers[id]
      driver.rating = initialCareerRating(id)
      driver.wins, driver.losses = 0, 0
      driver.kills, driver.deaths, driver.streak = 0, 0, 0
      setStorage(driverKey(id, "rating"), driver.rating)
      setStorage(driverKey(id, "wins"), 0)
      setStorage(driverKey(id, "losses"), 0)
      setStorage(driverKey(id, "kills"), 0)
      setStorage(driverKey(id, "deaths"), 0)
      setStorage(driverKey(id, "streak"), 0)
    end
    for a = 1, DRIVER_COUNT do
      for b = a + 1, DRIVER_COUNT do
        setStorage("relation_" .. a .. "_" .. b, 0)
      end
    end
    state.relations = {}
    state.rounds = 0
    state.lastAnnouncedRival = 0
    state.rankHistory = {}
    state.news = {}
    state.contractStreak, state.contractWins, state.contractPoints = 0, 0, 0
    state.lastContractType = ""
    state.activeContract, state.lastContractReport = nil, nil
    state.lastReport = {
      rankBefore = DRIVER_COUNT, rankAfter = DRIVER_COUNT,
      ratingBefore = initialCareerRating(PLAYER_ID),
      ratingAfter = initialCareerRating(PLAYER_ID), ratingDelta = 0,
      place = 0, fieldSize = 0, kills = 0,
      headline = "ЧЕМПИОНАТ НАЧИНАЕТСЯ",
      detail = "Первый заезд определит вашу стартовую позицию"
    }
    setStorage("rounds", 0)
    setStorage("last_announced_rival", 0)
    setStorage("contract_streak", 0)
    setStorage("contract_wins", 0)
    setStorage("contract_points", 0)
    setStorage("last_contract_type", "")
    setStorage("contract_report_title", "")
    setStorage("contract_report_success", false)
    setStorage("contract_report_bonus", 0)
    setStorage("contract_report_streak", 0)
    setStorage("contract_report_message", "")
    for i = 1, 10 do setStorage("rank_history_" .. i, 0) end
    for i = 1, 8 do setStorage("news_" .. i, "") end
    setStorage("report_rank_before", DRIVER_COUNT)
    setStorage("report_rank_after", DRIVER_COUNT)
    setStorage("report_rating_before", initialCareerRating(PLAYER_ID))
    setStorage("report_rating_after", initialCareerRating(PLAYER_ID))
    setStorage("report_rating_delta", 0)
    setStorage("report_place", 0)
    setStorage("report_field_size", 0)
    setStorage("report_kills", 0)
    setStorage("report_headline", state.lastReport.headline)
    setStorage("report_detail", state.lastReport.detail)
    setStorage("rank_report_schema", 1)
    setStorage("career_progression_schema", 2)
  end

  for i = 1, 8 do
    local item = storageValue("news_" .. i, "")
    if item ~= "" then state.news[#state.news + 1] = item end
  end
  sortDrivers()
  -- Previous releases stored rank reports using inconsistent snapshots and a
  -- different rating model. Do not display that stale direction/color as if it
  -- described the recalibrated standings.
  if tonumber(storageValue("rank_report_schema", 0)) < 1 then
    local currentRank = state.drivers[PLAYER_ID].rank
    local currentRating = state.drivers[PLAYER_ID].rating
    state.lastReport.rankBefore = currentRank
    state.lastReport.rankAfter = currentRank
    state.lastReport.ratingBefore = currentRating
    state.lastReport.ratingAfter = currentRating
    state.lastReport.ratingDelta = 0
    state.lastReport.headline = "РЕЙТИНГ ПЕРЕСЧИТАН"
    state.lastReport.detail = "Таблица пересчитана по результатам заездов и числу выбытий."
    setStorage("report_rank_before", currentRank)
    setStorage("report_rank_after", currentRank)
    setStorage("report_rating_before", currentRating)
    setStorage("report_rating_after", currentRating)
    setStorage("report_rating_delta", 0)
    setStorage("report_headline", state.lastReport.headline)
    setStorage("report_detail", state.lastReport.detail)
    setStorage("rank_report_schema", 1)
  end
  if #state.rankHistory == 0 then
    state.rankHistory[1] = state.drivers[PLAYER_ID].rank
    setStorage("rank_history_1", state.rankHistory[1])
  end
  if #state.news == 0 then
    addNews("Открыт чемпионат: в рейтинге появился новый претендент.")
    addNews("Лидеры уже следят за новичком. Пока он занимает последнее место.")
  end
end

local function persistDriver(driver)
  setStorage(driverKey(driver.id, "rating"), driver.rating)
  setStorage(driverKey(driver.id, "wins"), driver.wins)
  setStorage(driverKey(driver.id, "losses"), driver.losses)
  setStorage(driverKey(driver.id, "kills"), driver.kills)
  setStorage(driverKey(driver.id, "deaths"), driver.deaths)
  setStorage(driverKey(driver.id, "streak"), driver.streak)
end

function Career.setPlayerName(name)
  initialize()
  name = tostring(name or ""):gsub("^%s+", ""):gsub("%s+$", "")
  if name ~= "" then
    state.drivers[PLAYER_ID].name = name
  end
  return state.drivers[PLAYER_ID].name
end

function Career.getDriverName(id)
  initialize()
  local d = getDriver(id)
  return d and d.name or "Неизвестный гонщик"
end

function Career.getDriverGender(id)
  initialize()
  local d = getDriver(id)
  return d and d.gender or "male"
end

function Career.getDriverPortraitKey(id)
  initialize()
  return state.portraitKeyByDriverId[tonumber(id)]
end

function Career.driverForSlot(slot)
  initialize()
  if type(slot) ~= "number" or slot < 1 or slot > DRIVER_COUNT - 1 then
    return nil
  end
  local order = sortDrivers()
  local count = 0
  for i = 1, #order do
    local id = order[i]
    if id ~= PLAYER_ID then
      count = count + 1
      if count == slot then return id end
    end
  end
  return nil
end

local function chooseContractTarget(preferHostile)
  local candidates = {}
  local hostile = {}
  local playerRank = state.drivers[PLAYER_ID].rank
  for i = 1, #state.gridIds do
    local id = state.gridIds[i]
    local driver = getDriver(id)
    if driver then
      local item = {
        id = id,
        distance = math.abs(driver.rank - playerRank),
        hostility = relation(PLAYER_ID, id),
        rank = driver.rank
      }
      candidates[#candidates + 1] = item
      if item.hostility >= 18 then hostile[#hostile + 1] = item end
    end
  end

  if preferHostile and #hostile > 0 then
    table.sort(hostile, function(a, b)
      if a.hostility ~= b.hostility then return a.hostility > b.hostility end
      return a.distance < b.distance
    end)
    local count = math.min(3, #hostile)
    return hostile[math.random(count)].id
  end

  table.sort(candidates, function(a, b)
    if a.distance ~= b.distance then return a.distance < b.distance end
    if a.hostility ~= b.hostility then return a.hostility > b.hostility end
    return a.rank < b.rank
  end)
  if #candidates == 0 then return nil end
  return candidates[math.random(math.min(4, #candidates))].id
end

local function createCareerContract()
  local choices = {
    { id = "duel", title = "ЛИЧНАЯ ДУЭЛЬ", reward = 35 },
    { id = "bounty", title = "КОНТРАКТ НА ЛИКВИДАЦИЮ", reward = 42 },
    { id = "podium", title = "МЕСТО НА ПЬЕДЕСТАЛЕ", reward = 32 },
    { id = "predator", title = "ТРИ ФРАГА", reward = 30 },
    { id = "survivor", title = "БЕЗ ПОТЕРЬ", reward = 34 }
  }
  local available = {}
  for i = 1, #choices do
    if choices[i].id ~= state.lastContractType then
      available[#available + 1] = choices[i]
    end
  end
  if #available == 0 then available = choices end
  local selected = available[math.random(#available)]
  local contract = {
    id = selected.id,
    title = selected.title,
    reward = selected.reward
  }

  if selected.id == "duel" or selected.id == "bounty" then
    local targetId = chooseContractTarget(selected.id == "bounty")
    local target = targetId and getDriver(targetId) or nil
    if not target then
      contract.id = "podium"
      contract.title = "МЕСТО НА ПЬЕДЕСТАЛЕ"
      contract.description = "Займите одно из первых трёх мест в раунде"
      contract.reward = 32
    else
      contract.targetDriverId = targetId
      contract.targetName = target.name
      if selected.id == "duel" then
        contract.description = "Финишируйте выше " .. target.name
      else
        contract.description = "Лично уничтожьте " .. target.name
      end
    end
  elseif selected.id == "podium" then
    contract.description = "Займите одно из первых трёх мест в раунде"
  elseif selected.id == "predator" then
    contract.description = "Уничтожьте не менее трёх соперников за раунд"
  elseif selected.id == "survivor" then
    contract.description = "Завершите раунд, не допустив ни одной смерти"
  end
  state.activeContract = contract
  return contract
end

function Career.getActiveContract()
  initialize()
  local contract = state.activeContract
  if not contract then return nil end
  return {
    id = contract.id,
    title = contract.title,
    description = contract.description,
    reward = contract.reward,
    targetDriverId = contract.targetDriverId,
    targetName = contract.targetName,
    completed = contract.targetEliminated == true
  }
end

function Career.configurePortraitRoster(keys, gridCount)
  initialize()
  state.portraitDriverIds = {}
  state.portraitKeyByDriverId = {}
  state.prepared = false
  local used, reserved = { [PLAYER_ID] = true }, { [PLAYER_ID] = true }
  for id = 1, DRIVER_COUNT do
    if id ~= PLAYER_ID then
      local owner = tostring(storageValue("portrait_owner_" .. id, "") or "")
      if owner ~= "" then reserved[id] = true end
    end
  end
  keys = type(keys) == "table" and keys or {}
  local function allocate(gender, key)
    for id = 1, DRIVER_COUNT do
      if id ~= PLAYER_ID and not reserved[id] and not used[id] and DRIVER_GENDERS[id] == gender then
        used[id], reserved[id] = true, true
        setStorage("portrait_owner_" .. id, key)
        return id
      end
    end
  end
  for i = 1, #keys do
    local key = tostring(keys[i])
    local gender = key:match("_f$") and "female" or "male"
    local safeKey = key:gsub("[^%w_%-]", "_")
    local storageKey = "portrait_driver_" .. safeKey
    local id = math.floor(tonumber(storageValue(storageKey, 0)) or 0)
    local owner = id >= 1 and id <= DRIVER_COUNT and id ~= PLAYER_ID and
      tostring(storageValue("portrait_owner_" .. id, "") or "") or ""
    if id < 1 or id > DRIVER_COUNT or id == PLAYER_ID or DRIVER_GENDERS[id] ~= gender or
        used[id] or (owner ~= "" and owner ~= key) then
      id = allocate(gender, key)
      if id then setStorage(storageKey, id) end
    else
      used[id], reserved[id] = true, true
      setStorage("portrait_owner_" .. id, key)
    end
    if id then
      state.portraitDriverIds[#state.portraitDriverIds + 1] = id
      state.portraitKeyByDriverId[id] = key
    end
  end
  state.reservedPortraitIds = reserved
  return state.portraitDriverIds
end

function Career.beginRound(gridCount)
  initialize()
  gridCount = math.max(0, gridCount or 0)
  if state.prepared and state.preparedCount == gridCount then
    state.prepared = false
    return state.gridIds
  end
  state.gridIds = {}
  state.huntPlayer = {}
  local playerRank = state.drivers[PLAYER_ID].rank
  local candidates = {}
  local ranking = sortDrivers()
  for i = 1, #ranking do
    local id = ranking[i]
    if id ~= PLAYER_ID then
      local driver = getDriver(id)
      candidates[#candidates + 1] = {
        id = id, distance = math.abs(driver.rank - playerRank), rank = driver.rank
      }
    end
  end
  table.sort(candidates, function(a, b)
    if a.distance ~= b.distance then return a.distance < b.distance end
    return a.rank < b.rank
  end)
  local selected, selectedSet = {}, {}
  for i = 1, math.min(gridCount, #(state.portraitDriverIds or {})) do
    local id = state.portraitDriverIds[i]
    if id and not selectedSet[id] then selected[#selected + 1] = id; selectedSet[id] = true end
  end
  local reserve = {}
  for id = 1, DRIVER_COUNT do
    if id ~= PLAYER_ID and not selectedSet[id] and not (state.reservedPortraitIds and state.reservedPortraitIds[id]) then
      reserve[#reserve + 1] = id
    end
  end
  for i = #reserve, 2, -1 do local j = math.random(i); reserve[i], reserve[j] = reserve[j], reserve[i] end
  local ri = 1
  while #selected < gridCount and ri <= #reserve do selected[#selected + 1] = reserve[ri]; ri = ri + 1 end
  table.sort(selected, function(a, b)
    return state.drivers[a].rank < state.drivers[b].rank
  end)
  for slot = 1, #selected do state.gridIds[slot] = selected[slot] end

  createCareerContract()

  local eligible = {}
  for slot = 1, #state.gridIds do
    local id = state.gridIds[slot]
    local d = getDriver(id)
    if d and d.style ~= "Одиночка" and (relation(id, PLAYER_ID) < -20 or
        (playerRank <= 45 and d.rank <= math.min(35, playerRank + 12))) then
      eligible[#eligible + 1] = id
    end
  end

  local shouldHunt = playerRank <= 65 and math.random() < (0.18 + (65 - playerRank) * 0.009)
  if shouldHunt and #eligible == 0 then
    for slot = 1, #state.gridIds do
      local id = state.gridIds[slot]
      local d = getDriver(id)
      if d and d.rank <= 35 and d.style ~= "Одиночка" then eligible[#eligible + 1] = id end
    end
  end
  if shouldHunt and #eligible >= 2 then
    local count = math.min(#eligible, math.random(2, 3))
    for i = #eligible, 2, -1 do
      local j = math.random(i)
      eligible[i], eligible[j] = eligible[j], eligible[i]
    end
    for i = 1, count do state.huntPlayer[eligible[i]] = true end
    addNews(string.format("%d гонщика объединились: они хотят выбить Игрока из рейтинговой гонки.", count))
  elseif shouldHunt and #eligible == 1 then
    state.huntPlayer[eligible[1]] = true
    addNews(getDriver(eligible[1]).name .. " начал личную охоту на Игрока.")
  end

  local top = state.drivers[PLAYER_ID].rank
  local rival = nil
  for id = 1, DRIVER_COUNT do
    if id ~= PLAYER_ID and relation(PLAYER_ID, id) >= 35 then
      rival = getDriver(id)
      break
    end
  end
  if rival and rival.id ~= state.lastAnnouncedRival then
    addNews(rival.name .. " не забыл прошлые столкновения и намерен свести счёты.")
    state.lastAnnouncedRival = rival.id
    setStorage("last_announced_rival", rival.id)
  elseif not rival and state.lastAnnouncedRival ~= 0 then
    state.lastAnnouncedRival = 0
    setStorage("last_announced_rival", 0)
  end

  local plans = {}
  if state.activeContract then
    plans[#plans + 1] = string.format("КОНТРАКТ: %s  /  НАГРАДА +%d ОЧКОВ КОНТРАКТА",
      state.activeContract.description, state.activeContract.reward)
  end
  local hunterCount, loneHunter = 0, nil
  for id in pairs(state.huntPlayer) do
    hunterCount = hunterCount + 1
    loneHunter = id
  end
  if hunterCount >= 2 then
    plans[#plans + 1] = "КОАЛИЦИЯ: несколько соперников будут искать возможность атаковать Игрока."
  elseif hunterCount == 1 then
    plans[#plans + 1] = "ЛИЧНАЯ ОХОТА: " .. getDriver(loneHunter).name .. " будет преследовать Игрока."
  end
  if rival and not state.huntPlayer[rival.id] then
    plans[#plans + 1] = "ЛИЧНАЯ ВРАЖДА: " .. rival.name .. " будет преследовать Игрока."
  end
  if top <= 20 then
    plans[#plans + 1] = "ОХОТА ЗА РЕЙТИНГОМ: ближайшие конкуренты будут пытаться отобрать ваши позиции."
  else
    plans[#plans + 1] = "ПОДЪЁМ: победы над гонщиками выше в таблице ускорят продвижение."
  end
  plans[#plans + 1] = "ВНУТРЕННЯЯ БОРЬБА: соперники с личными конфликтами могут переключаться друг на друга."
  local ranking = sortDrivers()
  local playerPosition = state.drivers[PLAYER_ID].rank
  if playerPosition > 1 then
    local nextTarget = state.drivers[ranking[playerPosition - 1]]
    plans[#plans + 1] = string.format("ЦЕЛЬ В РЕЙТИНГЕ: обойти %s (позиция #%d).",
      nextTarget.name, nextTarget.rank)
  else
    plans[#plans + 1] = "ЗАЩИТА ТИТУЛА: теперь каждый претендент будет пытаться свергнуть вас."
  end
  state.plans = plans
  state.lastGridCount = gridCount
  state.preparedCount = gridCount
  state.prepared = true
  return state.gridIds
end

function Career.shouldHuntPlayer(driverId)
  initialize()
  return state.huntPlayer[driverId] == true or
    (driverId ~= nil and relation(driverId, PLAYER_ID) >= 35)
end

function Career.targetBias(attackerId, targetId)
  initialize()
  if not attackerId or not targetId then return 0 end
  local attacker, target = getDriver(attackerId), getDriver(targetId)
  local hostility = relation(attackerId, targetId)
  local bias = hostility * 0.55
  if attacker then
    if attacker.style == "Мститель" then
      bias = bias + hostility * 0.30
    elseif attacker.style == "Охотник" and target and target.rank < attacker.rank then
      bias = bias + 12
    elseif attacker.style == "Агрессор" and target and target.rank < attacker.rank then
      bias = bias + 14
    elseif attacker.style == "Таран" and target and target.kills > attacker.kills then
      bias = bias + 10
    elseif attacker.style == "Хищник" and target and target.rank > attacker.rank then
      bias = bias + 10
    elseif attacker.style == "Провокатор" and hostility > 0 then
      bias = bias + 12
    elseif attacker.style == "Безумец" then
      bias = bias + ((attackerId * 17 + targetId * 13) % 9) - 4
    elseif attacker.style == "Выживальщик" and target and target.rating > attacker.rating then
      bias = bias - 12
    end
  end
  if targetId == PLAYER_ID and state.huntPlayer[attackerId] then bias = bias + 95 end
  if state.huntPlayer[targetId] and targetId ~= PLAYER_ID then bias = bias - 10 end
  return clamp(bias, -65, 110)
end

function Career.recordElimination(killerId, victimId)
  initialize()
  if not killerId or not victimId or killerId == victimId then return end
  local killer, victim = getDriver(killerId), getDriver(victimId)
  if not killer or not victim then return end
  killer.kills = killer.kills + 1
  victim.deaths = victim.deaths + 1
  local old = relation(victimId, killerId)
  local new = math.min(100, old + (victimId == PLAYER_ID and 18 or 11))
  setRelation(victimId, killerId, new)
  if killerId == PLAYER_ID then
    addNews("Игрок уничтожил " .. victim.name .. ". Их отношения резко ухудшились.")
    if state.activeContract and state.activeContract.id == "bounty" and
        state.activeContract.targetDriverId == victimId then
      state.activeContract.targetEliminated = true
      addNews("КОНТРАКТ ВЫПОЛНЕН: цель " .. victim.name .. " уничтожена лично Игроком.")
    end
  elseif victimId == PLAYER_ID then
    addNews(killer.name .. " уничтожил Игрока и теперь считается его личным врагом.")
  elseif new >= 45 and old < 45 then
    addNews(victim.name .. " объявил войну " .. killer.name .. " после очередного столкновения.")
  end
  persistDriver(killer)
  persistDriver(victim)
end

function Career.completeRound(results, carToDriver)
  initialize()
  if type(results) ~= "table" then return end
  -- The player is a permanent championship participant, even if a caller
  -- accidentally omitted car index 0 from the round result array.
  local hasPlayerResult = false
  for i = 1, #results do
    if results[i] and results[i].index == 0 then
      hasPlayerResult = true
      break
    end
  end
  if not hasPlayerResult then
    table.insert(results, {
      index = 0, name = state.drivers[PLAYER_ID].name,
      points = 0, kills = 0, heals = 0, deaths = 0,
      playerKills = 0, revengeKills = 0, bountyKills = 0,
      bestSurvival = 0
    })
  end
  state.rounds = state.rounds + 1
  setStorage("rounds", state.rounds)

  -- Sort first, then snapshot. The old order captured cached rank fields before
  -- sorting, which could invert the displayed movement after rating changes.
  local previousOrder = sortDrivers()
  local previousRanks = {}
  for id = 1, DRIVER_COUNT do previousRanks[id] = state.drivers[id].rank end
  local previousLeaderId = previousOrder[1]

  -- Build one immutable snapshot of the actual field. Every rating change is
  -- calculated from these pre-round ratings, never from partially updated data.
  local roundEntries, entryById = {}, {}
  local playerResult, playerPlace, targetPlace = nil, nil, nil
  local contract = state.activeContract
  for place = 1, #results do
    local result = results[place]
    local id = result.index == 0 and PLAYER_ID or (carToDriver and carToDriver[result.index])
    local driver = id and getDriver(id)
    if driver and not entryById[id] then
      local entry = {
        id = id, driver = driver, result = result, place = place,
        oldRating = driver.rating
      }
      roundEntries[#roundEntries + 1] = entry
      entryById[id] = entry
      if id == PLAYER_ID then
        playerResult = result
        playerPlace = place
      elseif contract and id == contract.targetDriverId then
        targetPlace = place
      end
    end
  end

  local contractBonus = 0
  local contractReport = nil
  if contract and playerResult and playerPlace then
    local completed = false
    if contract.id == "duel" then
      completed = targetPlace ~= nil and playerPlace < targetPlace
    elseif contract.id == "bounty" then
      completed = contract.targetEliminated == true
    elseif contract.id == "podium" then
      completed = playerPlace <= math.min(3, #results)
    elseif contract.id == "predator" then
      completed = (tonumber(playerResult.kills) or 0) >= 3
    elseif contract.id == "survivor" then
      completed = (tonumber(playerResult.deaths) or 0) == 0
    end

    local streakBonus = 0
    if completed then
      state.contractStreak = state.contractStreak + 1
      state.contractWins = state.contractWins + 1
      contractBonus = contract.reward
      if state.contractStreak % 3 == 0 then
        streakBonus = 20
        contractBonus = contractBonus + streakBonus
      end
      state.contractPoints = state.contractPoints + contractBonus
      setStorage("contract_points", state.contractPoints)
    else
      state.contractStreak = 0
    end

    local message
    if completed then
      message = string.format("КОНТРАКТ ВЫПОЛНЕН  +%d ОЧКОВ КОНТРАКТА",
        contractBonus)
      if streakBonus > 0 then
        message = message .. string.format("  •  БОНУС СЕРИИ +%d", streakBonus)
      end
    else
      message = "КОНТРАКТ НЕ ВЫПОЛНЕН  •  СЕРИЯ ПРЕРВАНА"
    end
    contractReport = {
      title = contract.title,
      description = contract.description,
      success = completed,
      bonus = contractBonus,
      streak = state.contractStreak,
      message = message
    }
    state.lastContractReport = contractReport
    state.lastContractType = contract.id
    setStorage("contract_streak", state.contractStreak)
    setStorage("contract_wins", state.contractWins)
    setStorage("last_contract_type", state.lastContractType)
    setStorage("contract_report_title", contractReport.title)
    setStorage("contract_report_success", contractReport.success)
    setStorage("contract_report_bonus", contractReport.bonus)
    setStorage("contract_report_streak", contractReport.streak)
    setStorage("contract_report_message", contractReport.message)
    if completed then
      addNews(string.format("КОНТРАКТ: %s. Награда +%d очков контракта. Серия: %d.",
        contract.title, contractBonus, state.contractStreak))
      if state.contractStreak % 3 == 0 then
        addNews("СЕРИЯ КОНТРАКТОВ: три задания подряд выполнены! Бонус серии начислен.")
      end
    else
      addNews("КОНТРАКТ ПРОВАЛЕН: " .. contract.title .. ". Следующая цель уже подготовлена.")
    end
  end

  -- Multi-competitor Elo: compare every participant against the same real field.
  -- Round score already includes kills, survival and deaths, so rating uses
  -- placement only. Contract points are tracked separately and never inflate Elo.
  local playerDelta = 0
  local ratingChanges, roundedTotal = {}, 0
  -- Fast early movement gives a new driver a way out of the last place.
  -- As the player approaches the top, the same performance earns less rating,
  -- making every further promotion harder without preventing demotion.
  local playerRankBefore = previousRanks[PLAYER_ID]
  local RATING_K = math.floor(24 + ((playerRankBefore - 1) / (DRIVER_COUNT - 1)) * 40 + 0.5)
  for i = 1, #roundEntries do
    local ownEntry = roundEntries[i]
    local expectedScore, actualScore, opponents = 0, 0, 0
    for j = 1, #roundEntries do
      local opponent = roundEntries[j]
      if opponent.id ~= ownEntry.id then
        opponents = opponents + 1
        expectedScore = expectedScore + 1 /
          (1 + 10 ^ ((opponent.oldRating - ownEntry.oldRating) / 400))
        if ownEntry.place < opponent.place then
          actualScore = actualScore + 1
        elseif ownEntry.place == opponent.place then
          actualScore = actualScore + 0.5
        end
      end
    end
    if opponents > 0 then
      expectedScore = expectedScore / opponents
      actualScore = actualScore / opponents
    else
      expectedScore, actualScore = 0.5, 0.5
    end
    local rawDelta = (actualScore - expectedScore) * RATING_K
    local roundedDelta = math.floor(rawDelta + 0.5)
    ratingChanges[#ratingChanges + 1] = {
      entry = ownEntry, delta = roundedDelta, roundingError = rawDelta - roundedDelta
    }
    roundedTotal = roundedTotal + roundedDelta
  end

  -- Integer rounding must not create or destroy rating points. Distribute the
  -- small rounding remainder by largest fractional remainder, symmetrically.
  if roundedTotal ~= 0 then
    table.sort(ratingChanges, function(a, b)
      if a.roundingError ~= b.roundingError then
        if roundedTotal > 0 then return a.roundingError < b.roundingError end
        return a.roundingError > b.roundingError
      end
      return a.entry.id < b.entry.id
    end)
    local correction = roundedTotal > 0 and -1 or 1
    for i = 1, math.abs(roundedTotal) do
      local item = ratingChanges[((i - 1) % #ratingChanges) + 1]
      item.delta = item.delta + correction
    end
  end

  for i = 1, #ratingChanges do
    local item = ratingChanges[i]
    local entry, driver = item.entry, item.entry.driver
    local place, delta = entry.place, item.delta
    driver.wins = driver.wins + (place == 1 and 1 or 0)
    driver.losses = driver.losses + (place == 1 and 0 or 1)
    driver.rating = entry.oldRating + delta
    if delta > 0 then driver.streak = driver.streak + 1 else driver.streak = 0 end
    if entry.id == PLAYER_ID then playerDelta = delta end
    persistDriver(driver)
  end

  local before = previousRanks[PLAYER_ID]
  local player = state.drivers[PLAYER_ID]
  -- Keep the championship volatile but readable: a driver can move at most
  -- one place per round in either direction. All ratings are first calculated
  -- from the real round; only an excessive player jump is clipped at the
  -- adjacent standings boundary. AI standings and AI-vs-AI movement stay free.
  local provisionalOrder = sortDrivers()
  local provisionalRank = state.drivers[PLAYER_ID].rank
  if provisionalRank < before - 1 or provisionalRank > before + 1 then
    local opponents = {}
    for i = 1, #provisionalOrder do
      if provisionalOrder[i] ~= PLAYER_ID then
        opponents[#opponents + 1] = provisionalOrder[i]
      end
    end
    if provisionalRank < before - 1 then
      local boundary = opponents[before - 2]
      if boundary then
        state.drivers[PLAYER_ID].rating = boundary.rating + 0.001
        persistDriver(state.drivers[PLAYER_ID])
      end
    elseif provisionalRank > before + 1 then
      local boundary = opponents[before]
      if boundary then
        state.drivers[PLAYER_ID].rating = boundary.rating - 0.001
        persistDriver(state.drivers[PLAYER_ID])
      end
    end
  end
  local order = sortDrivers()
  local after = state.drivers[PLAYER_ID].rank
  local playerEntry = entryById[PLAYER_ID]
  local ratingBefore = playerEntry and playerEntry.oldRating or player.rating
  playerDelta = player.rating - ratingBefore
  local movement = before - after
  local playerKills = playerResult and (playerResult.kills or 0) or 0
  local playerDeaths = playerResult and (playerResult.deaths or 0) or 0
  local headline
  if movement > 0 then
    headline = string.format("ПРЫЖОК ВВЕРХ  +%d ПОЗИЦИЙ", movement)
  elseif movement < 0 then
    headline = string.format("ПОТЕРЯ ПОЗИЦИЙ  −%d", -movement)
  elseif playerDelta > 0 then
    headline = string.format("РЕЙТИНГ РАСТЁТ  +%d", playerDelta)
  elseif playerDelta < 0 then
    headline = string.format("РЕЙТИНГ СНИЗИЛСЯ  %d", playerDelta)
  else
    headline = "ПОЗИЦИЯ СОХРАНЕНА"
  end
  local placeText = playerPlace and string.format("%d-е место из %d", playerPlace, total)
    or "нет результата"
  local detail = string.format("%s   •   Рейтинг %d → %d (%+d)   •   Уничтожено: %d   •   Выбытий: %d",
    placeText, ratingBefore, player.rating, playerDelta, playerKills, playerDeaths)
  if contractReport then detail = detail .. "   •   " .. contractReport.message end
  table.insert(state.rankHistory, 1, after)
  while #state.rankHistory > 10 do table.remove(state.rankHistory) end
  for i = 1, 10 do
    setStorage("rank_history_" .. i, state.rankHistory[i] or 0)
  end
  state.lastReport = {
    rankBefore = before, rankAfter = after,
    ratingBefore = ratingBefore, ratingAfter = player.rating,
    ratingDelta = playerDelta, place = playerPlace or 0,
    fieldSize = total, kills = playerKills, deaths = playerDeaths,
    headline = headline, detail = detail,
    contractTitle = contractReport and contractReport.title or "",
    contractSuccess = contractReport and contractReport.success or false,
    contractBonus = contractReport and contractReport.bonus or 0,
    contractMessage = contractReport and contractReport.message or ""
  }
  setStorage("report_rank_before", before)
  setStorage("report_rank_after", after)
  setStorage("report_rating_before", ratingBefore)
  setStorage("report_rating_after", player.rating)
  setStorage("report_rating_delta", playerDelta)
  setStorage("report_place", playerPlace or 0)
  setStorage("report_field_size", total)
  setStorage("report_kills", playerKills)
  setStorage("report_headline", headline)
  setStorage("report_detail", detail)
  setStorage("report_contract_title", state.lastReport.contractTitle)
  setStorage("report_contract_success", state.lastReport.contractSuccess)
  setStorage("report_contract_bonus", state.lastReport.contractBonus)
  setStorage("report_contract_message", state.lastReport.contractMessage)

  local movers = {}
  for id = 1, DRIVER_COUNT do
    local oldRank = previousRanks[id]
    local newRank = state.drivers[id].rank
    local change = oldRank - newRank
    if math.abs(change) >= 4 then
      movers[#movers + 1] = {
        name = state.drivers[id].name, oldRank = oldRank,
        newRank = newRank, movement = change
      }
    end
  end
  table.sort(movers, function(a, b)
    return math.abs(a.movement) > math.abs(b.movement)
  end)
  for i = 1, math.min(3, #movers) do
    local mover = movers[i]
    if mover.movement > 0 then
      addNews(string.format("%s ворвался с #%d на #%d в рейтинге.",
        mover.name, mover.oldRank, mover.newRank))
    else
      addNews(string.format("%s потерял позиции: #%d → #%d.",
        mover.name, mover.oldRank, mover.newRank))
    end
  end

  if movement > 0 then
    addNews(string.format("Игрок поднялся с %d-го на %d-е место. Рейтинг %+d.",
      before, after, playerDelta))
  elseif movement < 0 then
    addNews(string.format("Игрок опустился с %d-го на %d-е место. Рейтинг %+d.",
      before, after, playerDelta))
  elseif playerDelta < 0 then
    addNews(string.format("Игрок удержал #%d, но потерял %d рейтинга.",
      after, -playerDelta))
  end
  if playerPlace == 1 then
    addNews(string.format("ПОБЕДА: Игрок выиграл раунд и получил %+d рейтинга.", playerDelta))
  elseif playerPlace and playerPlace <= 3 then
    addNews(string.format("ПОДИУМ: Игрок занял %d-е место среди %d участников.", playerPlace, total))
  elseif playerPlace and playerPlace >= math.ceil(total * 0.75) then
    addNews("ТЯЖЁЛЫЙ РАУНД: игроку нужно отыгрываться в следующем заезде.")
  end

  local leader = state.drivers[order[1]]
  if leader and leader.id ~= previousLeaderId then
    addNews("СМЕНА ЛИДЕРА: " .. leader.name .. " занял первую строчку рейтинга.")
  end
  if after <= 10 and before > 10 then
    addNews("ЭЛИТА: Игрок ворвался в первую десятку. Теперь каждый раунд будет под пристальным вниманием.")
  elseif after <= 25 and before > 25 then
    addNews("ПРОРЫВ: Игрок вошёл в первую двадцать пятёрку рейтинга.")
  elseif after <= 50 and before > 50 then
    addNews("ПОЛОВИНА ПОЗАДИ: Игрок вошёл в топ-50 чемпионата.")
  elseif after > 75 and before <= 75 then
    addNews("ПАДЕНИЕ: Игрок вылетел из первой половины рейтинга. Пора отыгрываться.")
  end

  -- A living rivalry can cool down, but a serious grudge never disappears after one event.
  for key, value in pairs(state.relations) do
    if value > 0 and math.random() < 0.06 then
      setRelation(tonumber(key:match("^(%d+)_")),
        tonumber(key:match("_(%d+)$")), value - 1)
    end
  end
  sortDrivers()
  state.prepared = false
  Career.beginRound(state.lastGridCount or #state.gridIds)
  return state.lastContractReport
end

function Career.getView()
  initialize()
  local order = sortDrivers()
  local ranking = {}
  for rank = 1, #order do
    local d = state.drivers[order[rank]]
    ranking[#ranking + 1] = {
      id = d.id, rank = rank, name = d.name, style = d.style,
      rating = d.rating, wins = d.wins, losses = d.losses,
      kills = d.kills, deaths = d.deaths,
      player = d.id == PLAYER_ID
    }
  end

  local rivalries = {}
  for id = 1, DRIVER_COUNT do
    if id ~= PLAYER_ID then
    local value = relation(PLAYER_ID, id)
    if value >= 15 then
      rivalries[#rivalries + 1] = { name = state.drivers[id].name, value = value }
    end
    end
  end
  table.sort(rivalries, function(a, b) return a.value > b.value end)
  while #rivalries > 5 do table.remove(rivalries) end

  return {
    rounds = state.rounds, playerRank = state.drivers[PLAYER_ID].rank,
    playerRating = state.drivers[PLAYER_ID].rating, ranking = ranking,
    news = state.news, plans = state.plans, rivalries = rivalries,
    lastReport = state.lastReport, rankHistory = state.rankHistory,
    activeContract = Career.getActiveContract(),
    contractStreak = state.contractStreak,
    contractWins = state.contractWins,
    contractPoints = state.contractPoints,
    lastContractReport = state.lastContractReport,
    coalitionCount = (function() local n=0; for _ in pairs(state.huntPlayer) do n=n+1 end; return n end)()
  }
end

function Career.reset()
  initialize()
  for id = 1, DRIVER_COUNT do
    local rating = initialCareerRating(id)
    setStorage(driverKey(id, "rating"), rating)
    setStorage(driverKey(id, "wins"), 0)
    setStorage(driverKey(id, "losses"), 0)
    setStorage(driverKey(id, "kills"), 0)
    setStorage(driverKey(id, "deaths"), 0)
    setStorage(driverKey(id, "streak"), 0)
  end
  for a = 1, DRIVER_COUNT do
    for b = a + 1, DRIVER_COUNT do
      setStorage("relation_" .. a .. "_" .. b, 0)
    end
  end
  setStorage("rounds", 0)
  setStorage("last_announced_rival", 0)
  setStorage("contract_streak", 0)
  setStorage("contract_wins", 0)
  setStorage("contract_points", 0)
  setStorage("last_contract_type", "")
  setStorage("contract_report_title", "")
  setStorage("contract_report_success", false)
  setStorage("contract_report_bonus", 0)
  setStorage("contract_report_streak", 0)
  setStorage("contract_report_message", "")
  for i = 1, 10 do setStorage("rank_history_" .. i, 0) end
  for i = 1, 8 do setStorage("news_" .. i, "") end
  setStorage("report_rank_before", DRIVER_COUNT)
  setStorage("report_rank_after", DRIVER_COUNT)
  setStorage("report_rating_before", initialCareerRating(PLAYER_ID))
  setStorage("report_rating_after", initialCareerRating(PLAYER_ID))
  setStorage("report_rating_delta", 0)
  setStorage("report_place", 0)
  setStorage("report_field_size", 0)
  setStorage("report_kills", 0)
  setStorage("report_headline", "ЧЕМПИОНАТ НАЧИНАЕТСЯ")
  setStorage("report_detail", "Первый заезд определит вашу стартовую позицию")
  setStorage("rank_report_schema", 1)
  setStorage("career_progression_schema", 2)

  state = {
    initialized = false, rounds = 0,
    drivers = {}, relations = {}, news = {}, plans = {},
    gridIds = {}, huntPlayer = {}, lastReport = nil, rankHistory = {},
    lastAnnouncedRival = 0,
    portraitDriverIds = {}, portraitKeyByDriverId = {},
    activeContract = nil, lastContractReport = nil,
    contractStreak = 0, contractWins = 0, contractPoints = 0,
    lastContractType = ""
  }
  initialize()
  return Career.getView()
end

Career.PLAYER_ID = PLAYER_ID

return Career