-- RoutePilot/armageddon_career.lua
-- Persistent, track-independent 100-driver championship and relationship simulation.

local Career = {}
local DRIVER_COUNT = 100
local PLAYER_ID = 1
local STORAGE_PREFIX = "RoutePilot.ArmageddonCareer."

local DRIVER_NAMES = {
  "Игрок",
  "Алекс «Вулкан» Морозов", "Джейк «Кувалда» Миллер", "Лука «Призрак» Риччи",
  "Марк «Палач» Волков", "Диего «Бешеный» Крус", "Ник «Шторм» Картер",
  "Итан «Хищник» Брукс", "Роман «Таран» Белов", "Акира «Самурай» Сато",
  "Виктор «Чёрный лёд» Орлов", "Макс «Без тормозов» Келлер", "Томас «Ярость» Рид",
  "Энцо «Кобра» Ферретти", "Оскар «Молот» Линд", "Матео «Дьявол» Варгас",
  "Кайл «Пуля» Хант", "Артём «Ворон» Громов", "Леон «Тень» Фишер",
  "Серхио «Резак» Наварро", "Бруно «Бульдог» Коста", "Дэн «Псих» Уокер",
  "Кенджи «Катана» Морита", "Михаэль «Гром» Шнайдер", "Пабло «Торнадо» Рохас",
  "Андрей «Мясник» Ковалёв", "Тайлер «Фантом» Грей", "Рик «Дробовик» Стоун",
  "Феликс «Лис» Брандт", "Нико «Акула» Петров", "Жюль «Пожар» Моро",
  "Сэм «Разряд» Блейк", "Дмитрий «Клык» Серов", "Рауль «Ураган» Мендес",
  "Эрик «Стальной» Норд", "Мигель «Пепел» Сильва", "Адам «Вихрь» Коул",
  "Габриэль «Каратель» Лопес", "Ян «Лом» Краузе", "Рэй «Ночной» Кинг",
  "Франко «Гризли» Беллини", "Скотт «Рикошет» Прайс", "Илья «Шакал» Миронов",
  "Луис «Мародёр» Торрес", "Хиро «Дракон» Накамура", "Бен «Крушитель» Фостер",
  "Давид «Скорпион» Попов", "Патрик «Громила» О’Нил", "Саша «Немой» Лебедев",
  "Карл «Ледоруб» Вебер", "Эстебан «Взрыв» Диас", "Джек «Ржавый» Морган",
  "Фабио «Раптор» Галли", "Марк «Пес» Хадсон", "Алексей «Шрам» Зотов",
  "Тони «Кровавый» Росс", "Свен «Викинг» Берг", "Марио «Смерч» Конти",
  "Крис «Палач» Бёрнс", "Роберт «Кувалда» Кинг", "Юта «Они» Кобаяси",
  "Джордж «Каскадёр» Блэк", "Сальваторе «Мафиози» Греко", "Мэтт «Гвоздь» Харпер",
  "Вадим «Седой» Корнеев", "Энрике «Рубака» Моралес", "Тревор «Крюк» Дэвис",
  "Коул «Медведь» Уилсон", "Натан «Пепельный» Фокс", "Стефан «Бритва» Мюллер",
  "Рико «Бандит» Сантос", "Джош «Камикадзе» Рид", "Генри «Сабля» Уорд",
  "Олег «Титан» Мельников", "Фернандо «Кайман» Руис", "Ли «Тайфун» Вэй",
  "Джеймс «Слепой» Паркер", "Кирилл «Мороз» Антонов", "Антонио «Кровопускатель» Рива",
  "Эдди «Дизель» Браун", "Масато «Волк» Ито", "Нильс «Камень» Хансен",
  "Рубен «Пантера» Кастро", "Зак «Саботаж» Миллс", "Пётр «Громовержец» Яшин",
  "Джонни «Костолом» Флинт", "Милан «Палач» Йованович", "Кевин «Шершень» Ли",
  "Альваро «Бешеный бык» Санчес", "Борис «Кувалда» Драгунов", "Майк «Патрон» Ривз",
  "Такеши «Ками» Ямамото", "Густав «Валькирия» Эк", "Фил «Стервятник» Доусон",
  "Лоренцо «Саботёр» Романо", "Расти «Гремлин» Коул", "Мартин «Терминатор» Шульц",
  "Джереми «Хаос» Нокс", "Эмиль «Палач» Дюпон", "Родриго «Кровь» Фернандес",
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
  activeContract = nil, lastContractReport = nil,
  contractStreak = 0, contractWins = 0, lastContractType = ""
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
    return a < b
  end)
  for rank = 1, #order do state.drivers[order[rank]].rank = rank end
  return order
end

local function initialize()
  if state.initialized then return end
  state.initialized = true
  state.rounds = storageValue("rounds", 0)
  state.lastAnnouncedRival = storageValue("last_announced_rival", 0)
  state.contractStreak = math.max(0, tonumber(storageValue("contract_streak", 0)) or 0)
  state.contractWins = math.max(0, tonumber(storageValue("contract_wins", 0)) or 0)
  state.lastContractType = tostring(storageValue("last_contract_type", "") or "")
  state.lastContractReport = {
    title = storageValue("contract_report_title", ""),
    success = storageValue("contract_report_success", false) == true,
    bonus = tonumber(storageValue("contract_report_bonus", 0)) or 0,
    streak = tonumber(storageValue("contract_report_streak", 0)) or 0,
    message = storageValue("contract_report_message", ""),
    commentary = storageValue("contract_report_commentary", ""),
    description = storageValue("contract_report_description", ""),
    targetName = storageValue("contract_report_target", "")
  }
  state.rankHistory = {}
  for i = 1, 10 do
    local rank = storageValue("rank_history_" .. i, 0)
    if type(rank) == "number" and rank >= 1 and rank <= DRIVER_COUNT then
      state.rankHistory[#state.rankHistory + 1] = rank
    end
  end
  state.lastReport = {
    rankBefore = storageValue("report_rank_before", 100),
    rankAfter = storageValue("report_rank_after", 100),
    ratingBefore = storageValue("report_rating_before", 650),
    ratingAfter = storageValue("report_rating_after", 650),
    ratingDelta = storageValue("report_rating_delta", 0),
    place = storageValue("report_place", 0),
    fieldSize = storageValue("report_field_size", 0),
    kills = storageValue("report_kills", 0),
    headline = storageValue("report_headline", "ЧЕМПИОНАТ НАЧИНАЕТСЯ"),
    detail = storageValue("report_detail", "Первый заезд определит вашу стартовую позицию")
  }
  for id = 1, DRIVER_COUNT do
    local initialRating = id == PLAYER_ID and 650 or (1540 - id * 8 + ((id * 37) % 17) * 2)
    local name = DRIVER_NAMES[id] or ("Гонщик " .. tostring(id))
    state.drivers[id] = {
      id = id, name = id == PLAYER_ID and storageValue("player_name", name) or name,
      style = id == PLAYER_ID and "Игрок" or styles[((id * 7) % #styles) + 1],
      rating = storageValue(driverKey(id, "rating"), initialRating),
      wins = storageValue(driverKey(id, "wins"), 0),
      losses = storageValue(driverKey(id, "losses"), 0),
      kills = storageValue(driverKey(id, "kills"), 0),
      deaths = storageValue(driverKey(id, "deaths"), 0),
      streak = storageValue(driverKey(id, "streak"), 0),
      rank = id
    }
  end
  for i = 1, 8 do
    local item = storageValue("news_" .. i, "")
    if item ~= "" then state.news[#state.news + 1] = item end
  end
  sortDrivers()
  if #state.rankHistory == 0 then
    state.rankHistory[1] = state.drivers[PLAYER_ID].rank
    setStorage("rank_history_1", state.rankHistory[1])
  end
  if #state.news == 0 then
    addNews("Открыт чемпионат: в рейтинге 100 сильнейших появился новый претендент — Игрок.")
    addNews("Лидеры уже следят за новичком. Пока он занимает последнее место.")
  end
end

local function persistDriver(driver)
  setStorage(driverKey(driver.id, "name"), driver.name)
  setStorage(driverKey(driver.id, "rating"), driver.rating)
  setStorage(driverKey(driver.id, "wins"), driver.wins)
  setStorage(driverKey(driver.id, "losses"), driver.losses)
  setStorage(driverKey(driver.id, "kills"), driver.kills)
  setStorage(driverKey(driver.id, "deaths"), driver.deaths)
  setStorage(driverKey(driver.id, "streak"), driver.streak)
end

function Career.getDriverName(id)
  initialize()
  local d = getDriver(id)
  return d and d.name or "Неизвестный гонщик"
end

function Career.setPlayerName(name)
  initialize()
  name = tostring(name or ""):gsub("^%s+", ""):gsub("%s+$", "")
  if name == "" or name == "Игрок" then return false end
  local player = getDriver(PLAYER_ID)
  if not player or player.name == name then return false end
  player.name = name
  persistDriver(player)
  setStorage("player_name", name)
  return true
end

function Career.driverForSlot(slot)
  initialize()
  local order = sortDrivers()
  local count = 0
  for i = 1, #order do
    local id = order[i]
    if id ~= PLAYER_ID then
      count = count + 1
      if count == slot then return id end
    end
  end
  return ((slot - 1) % (DRIVER_COUNT - 1)) + 2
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
    { id = "duel", title = "ЛИЧНАЯ ДУЭЛЬ", reward = 180 },
    { id = "bounty", title = "КОНТРАКТ НА ЛИКВИДАЦИЮ", reward = 220 },
    { id = "podium", title = "МЕСТО НА ПЬЕДЕСТАЛЕ", reward = 160 },
    { id = "predator", title = "ТРИ ФРАГА", reward = 170 },
    { id = "survivor", title = "БЕЗ ПОТЕРЬ", reward = 190 }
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
    targetName = contract.targetName
  }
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
  local selected = {}
  for i = 1, math.min(gridCount, #candidates) do
    selected[#selected + 1] = candidates[i].id
  end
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
  for id = 2, DRIVER_COUNT do
    if relation(PLAYER_ID, id) >= 35 then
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
    plans[#plans + 1] = string.format("КОНТРАКТ: %s  /  НАГРАДА +%d РЕЙТИНГА",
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

local function virtualDuel(aId, bId)
  local a, b = getDriver(aId), getDriver(bId)
  if not a or not b then return end
  local ratingA, ratingB = a.rating, b.rating
  local expectedA = 1 / (1 + 10 ^ ((ratingB - ratingA) / 400))
  local scoreA = math.random() < expectedA and 1 or 0
  local winner, loser = scoreA == 1 and a or b, scoreA == 1 and b or a
  local winnerRating, loserRating = scoreA == 1 and ratingA or ratingB,
    scoreA == 1 and ratingB or ratingA
  local delta = math.floor(7 + math.abs(ratingA - ratingB) * 0.006)
  a.rating = math.max(300, a.rating + (scoreA == 1 and delta or -delta))
  b.rating = math.max(300, b.rating + (scoreA == 0 and delta or -delta))
  if scoreA == 1 then
    a.wins = a.wins + 1; b.losses = b.losses + 1
  else
    b.wins = b.wins + 1; a.losses = a.losses + 1
  end
  if winnerRating < loserRating then
    addNews("СЕНСАЦИЯ: " .. winner.name .. " победил более сильного " ..
      loser.name .. " в виртуальном поединке.")
  end
  if math.random() < 0.12 then
    local victim, aggressor = scoreA == 1 and b or a, scoreA == 1 and a or b
    setRelation(victim.id, aggressor.id, relation(victim.id, aggressor.id) + math.random(3, 9))
    if relation(victim.id, aggressor.id) >= 40 then
      addNews(victim.name .. " и " .. aggressor.name .. " снова устроили разборку. Вражда продолжается.")
    end
  end
  persistDriver(a); persistDriver(b)
end

function Career.completeRound(results, carToDriver)
  initialize()
  if type(results) ~= "table" then return end
  state.rounds = state.rounds + 1
  setStorage("rounds", state.rounds)

  local previousRanks = {}
  for id = 1, DRIVER_COUNT do previousRanks[id] = state.drivers[id].rank end
  local previousOrder = sortDrivers()
  local previousLeaderId = previousOrder[1]

  -- Rate this field relative to the strength of the drivers actually present.
  local fieldRating, fieldCount = 0, 0
  local playerResult, playerPlace, targetPlace = nil, nil, nil
  local contract = state.activeContract
  for place = 1, #results do
    local result = results[place]
    local id = result.index == 0 and PLAYER_ID or (carToDriver and carToDriver[result.index])
    local driver = id and getDriver(id)
    if driver then
      fieldRating = fieldRating + driver.rating
      fieldCount = fieldCount + 1
      if id == PLAYER_ID then
        playerResult = result
        playerPlace = place
      elseif contract and id == contract.targetDriverId then
        targetPlace = place
      end
    end
  end
  local averageFieldRating = fieldCount > 0 and fieldRating / fieldCount or
    state.drivers[PLAYER_ID].rating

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
        streakBonus = 100
        contractBonus = contractBonus + streakBonus
      end
    else
      state.contractStreak = 0
    end

    local message
    if completed then
      message = string.format("КОНТРАКТ ВЫПОЛНЕН  +%d РЕЙТИНГА",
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
      targetName = contract.targetName or "",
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
    setStorage("contract_report_description", contractReport.description)
    setStorage("contract_report_target", contractReport.targetName)
    if completed then
      addNews(string.format("КОНТРАКТ: %s. Награда +%d рейтинга. Серия: %d.",
        contract.title, contractBonus, state.contractStreak))
      if state.contractStreak % 3 == 0 then
        addNews("СЕРИЯ КОНТРАКТОВ: три задания подряд выполнены! Бонус серии начислен.")
      end
    else
      addNews("КОНТРАКТ ПРОВАЛЕН: " .. contract.title .. ". Следующая цель уже подготовлена.")
    end
  end

  local active = {}
  local playerDelta = 0
  local total = #results
  for place = 1, total do
    local result = results[place]
    local id = result.index == 0 and PLAYER_ID or (carToDriver and carToDriver[result.index])
    local driver = id and getDriver(id)
    if driver then
      active[id] = true
      local performance = total > 1 and ((total - place) / (total - 1)) or 0.5
      local placementDelta = (performance - 0.5) * 150
      local strengthDelta = clamp((averageFieldRating - driver.rating) * 0.045, -32, 32)
      local killBonus = clamp((result.kills or 0) * 3.0, 0, 30)
      local survivalBonus = clamp((result.bestSurvival or 0) / 180 * 12, 0, 12)
      local delta = math.floor(placementDelta + strengthDelta + killBonus + survivalBonus + 0.5)

      -- A win against a field of established drivers must visibly move a newcomer
      -- through the standings, rather than awarding a token number of rating points.
      if id == PLAYER_ID and place == 1 then
        local playerRankAtStart = previousRanks[PLAYER_ID]
        local winFloor = playerRankAtStart >= 90 and 125 or
          (playerRankAtStart >= 75 and 110 or
          (playerRankAtStart >= 50 and 95 or
          (playerRankAtStart >= 25 and 80 or 65)))
        delta = math.max(delta, winFloor)
      end
      local maximumDelta = 150
      if id == PLAYER_ID then
        delta = delta + contractBonus
        maximumDelta = maximumDelta + contractBonus
      end
      delta = math.floor(clamp(delta, -110, maximumDelta))

      if id == PLAYER_ID then
        playerPlace, playerDelta = place, delta
        if place == 1 then driver.wins = driver.wins + 1 else driver.losses = driver.losses + 1 end
      else
        if place == 1 then driver.wins = driver.wins + 1 else driver.losses = driver.losses + 1 end
      end
      driver.rating = math.max(300, driver.rating + delta)
      if delta > 0 then driver.streak = driver.streak + 1 else driver.streak = 0 end
      persistDriver(driver)
    end
  end

  local pool = {}
  for id = 2, DRIVER_COUNT do
    if not active[id] then pool[#pool + 1] = id end
  end
  for i = #pool, 2, -1 do
    local j = math.random(i)
    pool[i], pool[j] = pool[j], pool[i]
  end
  local virtualMatches = math.floor(#pool / 2)
  for i = 1, virtualMatches do virtualDuel(pool[i * 2 - 1], pool[i * 2]) end

  local before = previousRanks[PLAYER_ID]
  local order = sortDrivers()
  local after = state.drivers[PLAYER_ID].rank
  local movement = before - after
  local player = state.drivers[PLAYER_ID]
  local ratingBefore = player.rating - playerDelta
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
  local personalCommentary
  if playerPlace == 1 then
    personalCommentary = "Вот это заявка! Сегодня весь состав смотрел тебе в задний бампер. Не расслабляйся — теперь за тобой охотятся."
  elseif playerPlace and playerPlace <= 3 then
    personalCommentary = "Хорошая работа. Ты доказал, что можешь бороться за верхушку. Ещё один такой раунд — и первое место будет твоим."
  elseif playerPlace and playerPlace <= math.ceil(total * 0.5) and playerKills >= 2 then
    personalCommentary = "Неплохо: ты хотя бы заставил соперников нервничать. Но до настоящего доминирования ещё есть куда расти."
  elseif playerPlace and playerPlace >= math.ceil(total * 0.75) then
    personalCommentary = playerDeaths >= 3
      and "Тебя сегодня разобрали на запчасти. Соперники уже празднуют, а ты пока ищешь, где оставил бампер. В следующем раунде придётся отвечать."
      or "Сегодня ты был слишком удобной мишенью. Хватит кататься статистом — покажи, что тебя рано списали."
  elseif playerDeaths >= 3 then
    personalCommentary = "Слишком много ошибок и подаренных жизней. Соберись: чемпионат не будет ждать, пока ты проснёшься."
  else
    personalCommentary = "Не лучший день, но это ещё не конец. Разбери ошибки и вернись злее."
  end
  if state.lastContractReport then
    state.lastContractReport.commentary = personalCommentary
    setStorage("contract_report_commentary", personalCommentary)
  end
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
    contractMessage = contractReport and contractReport.message or "",
    contractDescription = contractReport and contractReport.description or "",
    contractTarget = contractReport and contractReport.targetName or "",
    commentary = personalCommentary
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
  setStorage("report_commentary", personalCommentary)
  setStorage("report_contract_title", state.lastReport.contractTitle)
  setStorage("report_contract_success", state.lastReport.contractSuccess)
  setStorage("report_contract_bonus", state.lastReport.contractBonus)
  setStorage("report_contract_message", state.lastReport.contractMessage)

  local movers = {}
  for id = 2, DRIVER_COUNT do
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

  addNews("ОЦЕНКА РАУНДА: " .. personalCommentary)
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
  for id = 2, DRIVER_COUNT do
    local value = relation(PLAYER_ID, id)
    if value >= 15 then
      rivalries[#rivalries + 1] = { name = state.drivers[id].name, value = value }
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
    lastContractReport = state.lastContractReport,
    playerName = state.drivers[PLAYER_ID].name,
    coalitionCount = (function() local n=0; for _ in pairs(state.huntPlayer) do n=n+1 end; return n end)()
  }
end

return Career
