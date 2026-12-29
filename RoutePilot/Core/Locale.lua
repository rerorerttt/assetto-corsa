-- Runtime UI localization for RoutePilot. Russian remains available as the source language.
local Locale = {}
local storage = nil
local language = "En"

local translations = {
  ["Готов"]="Ready", ["Недостаточно точек"]="Not enough route points",
  ["Сохранено: %d точек"]="Saved: %d points", ["Ошибка сохранения"]="Save failed",
  ["Armageddon остановлен: маршрут перезагружен"]="Armageddon stopped: route reloaded",
  ["Drift Mode остановлен: маршрут перезагружен"]="Drift Mode stopped: route reloaded",
  ["Загружено: %d точек"]="Loaded: %d points", ["Линия не найдена"]="Route not found",
  ["Границы записаны и сохранены"]="Track boundaries recorded and saved",
  ["Достигнут лимит точек"]="Maximum route points reached",
  ["Трасса автоматически замкнута и сохранена"]="Track loop automatically closed and saved",
  ["Armageddon остановлен: запись границ"]="Armageddon stopped: boundary recording started",
  ["Drift Mode остановлен: запись границ"]="Drift Mode stopped: boundary recording started",
  ["Сначала запишите линию ИИ"]="Record the AI racing line first",
  ["Запись границ активна — ширину можно менять на ходу"]="Boundary recording is active — width can be adjusted while driving",
  ["Armageddon остановлен: смена трассы"]="Armageddon stopped: track changed",
  ["Drift Mode остановлен: смена трассы"]="Drift Mode stopped: track changed",
  ["Режим остановлен из-за ошибки"]="Mode stopped due to an error",
  ["Race Mode: активен"]="Race Mode: active",
  ["Сначала завершите запись линии"]="Finish recording the racing line first",
  ["Armageddon: охота началась"]="Armageddon: hunt started",
  ["не удалось запустить"]="could not start",
  ["неизвестная ошибка"]="unknown error",
  ["Нет подключённых режимов. Добавьте папку в Modes."]="No modes found. Add a mode folder to Modes.",
  ["Режимы"]="Modes", ["Карта"]="Map", ["Точек: %d | %s"]="Points: %d | %s",
  ["машина"]="car", ["машины"]="cars", ["Запись линии"]="Record racing line",
  ["Запись границ"]="Record boundaries", ["Скрыть линии"]="Hide lines",
  ["Показать линии"]="Show lines", ["Большие границы"]="Track boundaries",
  ["Настройки больших границ"]="Track boundary settings", ["Цвет границ"]="Boundary color",
  ["Яркость свечения"]="Glow intensity", ["Сохранить"]="Save", ["Загрузить"]="Load",
  ["Очистить"]="Clear", ["Очищено"]="Cleared",
  ["Нет линии — нажмите «Запись линии»"]="No racing line — click “Record racing line”",
  ["Обновление..."]="Updating...", ["Обновить приложение"]="Update app",
  ["Модуль обновления недоступен"]="Updater is unavailable",
  ["Подключение к GitHub..."]="Connecting to GitHub...",
  ["Не удалось начать обновление"]="Could not start update",
  ["Диагностика контроллера RoutePilot"]="RoutePilot controller diagnostics",
  ["Отключить логи"]="Disable logging", ["Включить логи"]="Enable logging",
  ["Логирование включено. При отключении прекращаются запись, сбор снимков телеметрии и подробная диагностика."]="Logging is enabled. Disabling it stops file output, telemetry snapshots and detailed diagnostics.",
  ["Логирование отключено: запись в файл, снимки телеметрии и расчёты подробной диагностики остановлены."]="Logging is disabled: file output, telemetry snapshots and detailed diagnostics are stopped.",
  ["Подробная телеметрия рулевого управления и динамики автомобиля."]="Detailed steering and vehicle dynamics telemetry.",
  ["Логи руля"]="Steering diagnostics",
  ["Расчёты подробной диагностики приостановлены общим переключателем логов."]="Detailed diagnostics are paused by the main logging switch.",
  ["Подробные STEER_DIAG и DYN_TRACE включены для ИИ; PLAYER_DYN_TRACE — для ручного управления игроком. Обычные CAR= строки записываются отдельно."]="Detailed STEER_DIAG and DYN_TRACE are enabled for AI; PLAYER_DYN_TRACE is enabled for manual player control. Standard CAR= records are logged separately.",
  ["Подробная диагностика неактивна. Записываются только обычные CAR= строки."]="Detailed diagnostics are off. Only standard CAR= records are logged.",
  ["Ускоренное завершение текущего раунда Armageddon."]="Fast-forward the current Armageddon round.",
  ["Автораунд"]="Fast-forward round", ["Автораунд завершён: победа!"]="Round fast-forwarded: victory!",
  ["Автораунд завершён: %d-е место"]="Round fast-forwarded: place %d",
  ["Контроллер Armageddon недоступен"]="Armageddon controller is unavailable",
  ["UI error (в логе)"]="UI error (see log)",
  ["ПОНЧИК"]="DONUT", ["РАЗВОРОТ"]="SPIN", ["ВЫЛЕТ С ТРАССЫ"]="OFF TRACK",
  ["ШТРАФ ЗА ВЫЛЕТ"]="OFF-TRACK PENALTY", ["КОНТРОЛИРУЕМЫЙ ДРИФТ"]="CONTROLLED DRIFT",
  ["ВАШ СЧЁТ"]="YOUR SCORE", ["КОМБО  x%.2f"]="COMBO  x%.2f",
  ["ЛУЧШЕЕ  x%.2f   ШТРАФЫ  %d"]="BEST  x%.2f   PENALTIES  %d",
  ["МЕСТО   ПИЛОТ                         ОЧКИ       КОМБО"]="RANK   DRIVER                         SCORE       COMBO",
  ["Игрок"]="Player", ["Неизвестный гонщик"]="Unknown driver",
  ["Агрессор"]="Aggressor", ["Охотник"]="Hunter", ["Тактик"]="Tactician",
  ["Мститель"]="Avenger", ["Одиночка"]="Lone Wolf", ["Провокатор"]="Provocateur",
  ["Хищник"]="Predator", ["Таран"]="Rammer", ["Выживальщик"]="Survivor", ["Безумец"]="Maniac",
  ["Гонщик %d"]="Driver %d", ["ЛИЧНАЯ ДУЭЛЬ"]="PERSONAL DUEL",
  ["КОНТРАКТ НА ЛИКВИДАЦИЮ"]="ELIMINATION CONTRACT", ["МЕСТО НА ПЬЕДЕСТАЛЕ"]="PODIUM FINISH",
  ["ТРИ ФРАГА"]="THREE ELIMINATIONS", ["БЕЗ ПОТЕРЬ"]="NO DEATHS",
  ["Займите одно из первых трёх мест в раунде"]="Finish in the top three",
  ["Уничтожьте не менее трёх соперников за раунд"]="Eliminate at least three opponents in one round",
  ["Завершите раунд, не допустив ни одной смерти"]="Finish the round without dying",
  ["КОНТРАКТ"]="CONTRACT", ["НАГРАДА"]="REWARD", ["РЕЙТИНГА"]="RATING",
  ["КОАЛИЦИЯ"]="COALITION", ["ЛИЧНАЯ ОХОТА"]="PERSONAL HUNT",
  ["ЛИЧНАЯ ВРАЖДА"]="PERSONAL RIVALRY", ["ОХОТА ЗА РЕЙТИНГОМ"]="RATING HUNT",
  ["ПОДЪЁМ"]="CLIMB", ["ВНУТРЕННЯЯ БОРЬБА"]="INTERNAL CONFLICT",
  ["ЦЕЛЬ В РЕЙТИНГЕ"]="RANKING TARGET", ["ЗАЩИТА ТИТУЛА"]="TITLE DEFENSE",
  ["ЧЕМПИОНАТ НАЧИНАЕТСЯ"]="THE CHAMPIONSHIP BEGINS",
  ["Первый заезд определит вашу стартовую позицию"]="The opening race will determine your starting position",
  ["Открыт чемпионат: в рейтинге 20 сильнейших появился новый претендент — Player."]="The championship is open: a new contender has entered the top 20.",
  ["Лидеры уже следят за новичком. Пока он занимает последнее место."]="The leaders are watching the newcomer, who currently sits last.",
  ["Позиция сохранена"]="POSITION HELD", ["нет результата"]="no result",
  ["РАУНД ЗАВЕРШЁН"]="ROUND FINISHED", ["ИТОГИ РАУНДА"]="ROUND RESULTS",
  ["ЛУЧШИЙ РЕЗУЛЬТАТ"]="TOP RESULT", ["УЧАСТНИК"]="DRIVER",
  ["УБИЙСТВА"]="ELIMINATIONS", ["АПТЕЧКИ"]="MEDKITS", ["СМЕРТИ"]="DEATHS", ["ОЧКИ"]="POINTS",
  ["САМЫЕ ЯРКИЕ МОМЕНТЫ"]="ROUND HIGHLIGHTS", ["Особых событий не зафиксировано"]="No notable events",
  ["КАРЬЕРА"]="CAREER", ["ПРОДОЛЖИТЬ"]="CONTINUE",
  ["АРМАГЕДДОН  /  КАРЬЕРА"]="ARMAGEDDON  /  CAREER",
  ["РЕЙТИНГ 20 СИЛЬНЕЙШИХ"]="TOP 20 RANKING", ["№ 1 — ВЕРШИНА"]="#1 — THE TOP",
  ["ВАШ АВТОМОБИЛЬ"]="YOUR CAR", ["ПОСЛЕДНИЙ РАУНД"]="LAST ROUND",
  ["ЧТО ПРОИСХОДИТ В ЧЕМПИОНАТЕ"]="CHAMPIONSHIP NEWS",
  ["ПЛАНЫ НА СЛЕДУЮЩИЙ РАУНД"]="NEXT ROUND PLANS",
  ["ТРАЕКТОРИЯ РЕЙТИНГА  /  ПОСЛЕДНИЕ 10 РАУНДОВ"]="RATING HISTORY  /  LAST 10 ROUNDS",
  ["ДОСТИЖЕНИЕ"]="ACHIEVEMENT", ["КАРЬЕРНЫЙ КОНТРАКТ"]="CAREER CONTRACT",
  ["✓  ЗАДАНИЕ ВЫПОЛНЕНО"]="✓  CONTRACT COMPLETED",
  ["РАУНД ЗАВЕРШАЕТСЯ"]="ROUND ENDING",
  ["АПТЕЧКА"]="MEDKIT", ["СМЕРТЬ"]="ELIMINATED",
  ["ПРИНУДИТЕЛЬНАЯ ОСТАНОВКА"]="FORCED STOP",
  ["УБИЛ!"]="ELIMINATED!", ["ИГРОК"]="PLAYER", ["РЕЙТИНГ"]="RATING",
  ["ЗАЕЗДЫ"]="ROUNDS", ["КОНТРАКТЫ"]="CONTRACTS", ["СЕРИЯ"]="STREAK",
  ["ЗАДАНИЕ ВЫПОЛНЕНО"]="OBJECTIVE COMPLETE", ["НАГРАДА"]="REWARD",
  ["ДРИФТ-МАНЁВР"]="DRIFT MANEUVER", ["ЭФФЕКТНЫЙ ДРИФТ"]="EPIC DRIFT",
  ["УНИЧТОЖЕНИЕ СОПЕРНИКА"]="OPPONENT ELIMINATED",
  ["ЖЁСТКОЕ СТОЛКНОВЕНИЕ"]="HEAVY COLLISION", ["В БОЮ"]="IN THE FIGHT",
  ["ЖЁСТКАЯ АВАРИЯ"]="HEAVY CRASH", ["БОЕВОЙ КОНТАКТ"]="COMBAT CONTACT",
  ["Три подряд! Кто-нибудь вообще собирается меня остановить?\n"]="Three in a row! Is anyone going to stop me?\n",
  ["Чистая работа. Кто следующий в списке?\n"]="Clean work. Who is next?\n",
  ["Смотри в зеркала — я уже рядом.\n"]="Check your mirrors — I'm right behind you.\n",
  ["Так и будем разговаривать — бамперами?\n"]="Are we going to keep talking with our bumpers?\n",
  ["Автораунд доступен только в активном режиме Armageddon"]="Fast-forward is only available in an active Armageddon mode",
  ["Автораунд можно запустить только во время текущего раунда"]="Fast-forward can only be used during an active round",
  ["Игровая сессия недоступна"]="Game session is unavailable",
  ["Нет активной игровой сессии"]="No active game session",
  ["Добавьте AI-соперников для режима Armageddon"]="Add AI opponents to play Armageddon",
  ["Продолжение записи: подъедьте ближе к линии (%.1f м)"]="Recording can continue: move closer to the line (%.1f m)",
  ["Запись линии продолжается от текущего положения..."]="Racing line recording resumed from the current position...",
  ["Запись остановлена. Нажмите «Сохранить» для открытой трассы"]="Recording stopped. Click “Save” to save the open route",
  ["Недостаточно точек"]="Not enough points",
  ["Скрыть линии"]="Hide route lines", ["Показать линии"]="Show route lines",
  ["Сначала завершите запись линии"]="Finish recording the racing line first",
  ["Линия не найдена"]="Racing line not found",
  ["Armageddon остановлен: маршрут очищен"]="Armageddon stopped: route cleared",
  ["Drift Mode остановлен: маршрут очищен"]="Drift Mode stopped: route cleared",
  ["Очищено"]="Cleared",
  ["Модуль не готов: %s"]="Module is not ready: %s",
  ["Ошибка запуска %s: %s"]="Could not start %s: %s",
  ["Drift Mode: активен, точек %d"]="Drift Mode: active, %d points",
  ["Armageddon: ошибка загрузки контроллера: %s"]="Armageddon: controller failed to load: %s",
  ["Armageddon: %s"]="Armageddon: %s",
  ["Armageddon: не удалось запустить"]="Armageddon: could not start",
  ["Drift HUD error: %s"]="Drift HUD error: %s",
  ["UI error"]="UI error",
  ["Armageddon остановлен: запуск другого режима"]="Armageddon stopped: another mode started",
  ["Drift Mode остановлен: запуск другого режима"]="Drift Mode stopped: another mode started",
  ["Armageddon остановлен: запуск Drift Mode"]="Armageddon stopped: Drift Mode started",
  ["Armageddon остановлен: запуск Armageddon"]="Armageddon stopped: Armageddon started",
  ["Armageddon остановлен: запись линии"]="Armageddon stopped: racing line recording started",
  ["Drift Mode остановлен: запись линии"]="Drift Mode stopped: racing line recording started",
  ["Armageddon остановлен: смена трассы"]="Armageddon stopped: track changed",
  ["Drift Mode остановлен: смена трассы"]="Drift Mode stopped: track changed",
  ["Запись линии"]="Record racing line", ["Запись границ"]="Record boundaries",
  ["Цвет границ"]="Boundary color", ["Настройки больших границ"]="Track boundary settings",
  ["Яркость свечения"]="Glow intensity", ["Точек: %d | %s"]="Points: %d | %s",
  ["машина"]="car", ["машины"]="cars",
  ["Отключить логи"]="Disable logging", ["Включить логи"]="Enable logging",
  ["Победа!"]="Victory!", ["Автораунд:"]="Fast-forward:",
  ["Автораунд завершён:"]="Round fast-forwarded:",
  ["не удалось создать интерфейс"]="could not create the interface",
  ["не удалось запустить"]="could not start",
  ["неизвестная ошибка"]="unknown error",
  ["Границы записаны и сохранены"]="Track boundaries recorded and saved",
  ["Достигнут лимит точек"]="Maximum route points reached",
  ["Трасса автоматически замкнута и сохранена"]="Track loop automatically closed and saved",
  ["Сначала запишите линию ИИ"]="Record the AI racing line first",
  ["Запись границ активна — ширину можно менять на ходу"]="Boundary recording is active — width can be adjusted while driving",
  ["Race Mode: активен"]="Race Mode: active",
  ["Armageddon: охота началась"]="Armageddon: hunt started",
  ["Нет линии — нажмите «Запись линии»"]="No racing line — click “Record racing line”",
  ["Логи руля"]="Steering diagnostics",
  ["Автораунд"]="Fast-forward round",
  ["Контроллер Armageddon недоступен"]="Armageddon controller is unavailable",
  ["Сохранить"]="Save", ["Загрузить"]="Load", ["Очистить"]="Clear",
  ["Режимы"]="Modes", ["Карта"]="Map",
  ["РЕЖИМ"]="MODE", ["КАРТА"]="MAP",
  ["CSP не предоставляет постоянную отрисовку HUD"]="CSP does not provide persistent HUD rendering",
}
local unpackArgs = table.unpack or unpack
local function translateText(value)
  if type(value) ~= "string" or language ~= "En" then return value end
  local exact = translations[value]
  if exact then return exact end
  local result = value
  -- Translate common labels embedded in generated status and event strings.
  local replacements = {
    {"Запись линии","Racing line recording"}, {"Запись границ","Boundary recording"},
    {"остановлен","stopped"}, {"активен","active"}, {"активна","active"},
    {"точек","points"}, {"Сначала","First"}, {"не удалось","failed to"},
    {"Ошибка","Error"}, {"ошибка","error"}, {"запуск","start"},
    {"смена трассы","track change"}, {"маршрут","route"}, {"сохранён","saved"},
    {"сохранена","saved"}, {"записаны","recorded"}, {"не найдена","not found"},
    {"Контроллер","Controller"}, {"недоступен","unavailable"},
    {"место","place"}, {"победа","victory"}, {"завершён","completed"},
    {"завершена","completed"}, {"Отключить","Disable"}, {"Включить","Enable"},
    {"логирование","logging"}, {"диагностика","diagnostics"},
  }
  for i=1,#replacements do
    result = string.gsub(result, replacements[i][1], replacements[i][2])
  end
  return result
end
function Locale.get() return language end
function Locale.set(value)
  language = value == "Ru" and "Ru" or "En"
  if storage and type(storage.set) == "function" then pcall(function() storage:set(language) end) end
end
function Locale.translate(value) return translateText(value) end
function Locale.install()
  if type(ui) ~= "table" or ui.__routePilotLocalized then return end
  ui.__routePilotLocalized = true
  local names = {"text","button","tabItem","header","dwriteDrawTextClipped","tooltip","textWrapped","smallText","colorPicker","slider","checkbox","combo","select","inputText","inputFloat","inputInt","radioButton","setTooltip","textColored","treeNode"}
  for i=1,#names do
    local name = names[i]
    local original = ui[name]
    if type(original) == "function" then
      ui[name] = function(...)
        local args = {...}
        for j=1,#args do if type(args[j]) == "string" then args[j] = translateText(args[j]) end end
        return original(unpackArgs(args))
      end
    end
  end
end
if ac and ac.storage then
  local ok, value = pcall(ac.storage, "RoutePilot.Language", true)
  if ok and value and type(value.get) == "function" then
    storage = value
    local readOK, saved = pcall(function() return storage:get() end)
    if readOK and (saved == "En" or saved == "Ru") then language = saved end
  end
end
-- New installations default to English; an existing saved choice is preserved.
if language ~= "Ru" then language = "En" end
Locale.install()
return Locale
