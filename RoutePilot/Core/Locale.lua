-- Runtime UI localization for RoutePilot. Russian remains available as the source language.
local Locale = {}
local storage = nil
local language = "En"

local russianTranslations = { ["Language"]="Язык" }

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
  ["Дрифт очки: ВКЛ"]="Drift scoring: ON", ["Дрифт очки: ВЫКЛ"]="Drift scoring: OFF",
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
  ["KILLS"]="ELIMINATIONS", ["АПТЕЧКИ"]="MEDKITS", ["DEATHS"]="DEATHS", ["ОЧКИ"]="POINTS",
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
  ["АПТЕЧКА"]="MEDKIT", ["DEATH"]="KILLED",
  ["ПРИНУДИТЕЛЬНАЯ ОСТАНОВКА"]="FORCED STOP",
  ["KILLED!"]="KILLED!", ["ИГРОК"]="PLAYER", ["РЕЙТИНГ"]="RATING",
  ["ЗАЕЗДЫ"]="ROUNDS", ["КОНТРАКТЫ"]="CONTRACTS", ["СЕРИЯ"]="STREAK",
  ["ЗАДАНИЕ ВЫПОЛНЕНО"]="OBJECTIVE COMPLETE", ["НАГРАДА"]="REWARD",
  ["ДРИФТ-МАНЁВР"]="DRIFT MANEUVER", ["ЭФФЕКТНЫЙ ДРИФТ"]="EPIC DRIFT",
  ["KILLEDИЕ СОПЕРНИКА"]="OPPONENT KILLED",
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
  ["ДРИФТ-МАНЁВР"]="DRIFT MANEUVER", ["ЭФФЕКТНЫЙ ДРИФТ"]="EPIC DRIFT",
  ["KILLEDИЕ СОПЕРНИКА"]="OPPONENT KILLED", ["ЖЁСТКОЕ СТОЛКНОВЕНИЕ"]="HEAVY COLLISION",
  ["Вот это угол! Пусть соперники глотают дым.\n"]="What an angle! Let the opponents eat the smoke.\n",
  ["Красиво прошёл боком. Ни метра не отдал!\n"]="Beautiful sideways run. Didn't give up an inch!\n",
  ["Держу скольжение. Теперь попробуйте меня догнать.\n"]="Holding the slide. Now try to catch me.\n",
  ["ДРИФТ-МАНЁВР: эффектное продолжительное скольжение"]="DRIFT MANEUVER: spectacular sustained slide",
  ["БОНУС ЗА БОЙ БОТОВ: %s  ×%.1f"]="BOT BATTLE BONUS: %s  ×%.1f",
  ["ДВОЙНЫЕ ОЧКИ: %s"]="DOUBLE POINTS: %s", ["DOUBLE KILL! %s"]="DOUBLE ELIMINATION! %s",
  ["TRIPLE KILL! %s"]="TRIPLE ELIMINATION! %s",
  ["НЕОСТАНОВИМЫЙ: %s"]="UNSTOPPABLE: %s",
  ["МЕСТЬ СОВЕРШЕНА: %s  +90"]="REVENGE COMPLETE: %s  +90",
  ["КОНТРАКТ ВЫПОЛНЕН: %s  +%d"]="CONTRACT COMPLETED: %s  +%d",
  ["РАЗРУШИТЕЛЬ  ×"]="DESTROYER  ×", ["TAKEDOWN"]="ELIMINATION",
  ["Три подряд! Кто-нибудь вообще собирается меня остановить?\n"]="Three in a row! Is anyone going to stop me?\n",
  ["Это уже не гонка, это зачистка трассы. Следующий!\n"]="This isn't a race anymore, it's a track sweep. Next!\n",
  ["Соперники заканчиваются быстрее, чем круги.\n"]="Opponents are running out faster than laps.\n",
  ["Минус один соперник. Не сбавляем темп.\n"]="One less opponent. Keep the pace.\n",
  ["Чистая работа. Кто следующий в списке?\n"]="Clean work. Who is next on the list?\n",
  ["Он сам выбрал не ту траекторию.\n"]="He chose the wrong line.\n",
  ["ЖЁСТКАЯ АВАРИЯ"]="HEAVY CRASH", ["БОЕВОЙ КОНТАКТ"]="COMBAT CONTACT",
  ["Вот это был удар! Кузов ещё звенит.\n"]="Now that was a hit! The bodywork is still ringing.\n",
  ["Серьёзный контакт. Но я всё ещё в строю.\n"]="Heavy contact. But I'm still in the fight.\n",
  ["Отличный таран. Только в следующий раз попробуй точнее.\n"]="Great ram. Try to be more precise next time.\n",
  ["Смотри в зеркала — я уже рядом.\n"]="Check your mirrors — I'm right behind you.\n",
  ["Не расслабляйся. Это был только первый контакт.\n"]="Don't relax. That was only the first contact.\n",
  ["Так и будем разговаривать — бамперами?\n"]="Are we going to keep talking with our bumpers?\n",
  ["ВОЗВРАЩЕНИЕ ЧЕРЕЗ %.1f СЕК."]="RESPAWN IN %.1f SEC.",
  ["РАУНД ЗАВЕРШЁН"]="ROUND FINISHED", ["ИТОГИ РАУНДА"]="ROUND RESULTS",
  ["ЛУЧШИЙ РЕЗУЛЬТАТ: %s  —  %d ОЧКОВ"]="TOP RESULT: %s  —  %d POINTS",
  ["Показаны первые %d из %d участников"]="Showing the first %d of %d drivers",
  ["Особых событий не зафиксировано"]="No notable events recorded",
  ["ПОЗИЦИЯ   #%02d / 20   РЕЙТИНГ   %d   ЗАЕЗДЫ   %d   КОНТРАКТЫ   %d   СЕРИЯ   %d"]="RANK   #%02d / 20   RATING   %d   ROUNDS   %d   CONTRACTS   %d   STREAK   %d",
  ["РЕЙТИНГ 20 СИЛЬНЕЙШИХ"]="TOP 20 RANKING", ["№ 1 — ВЕРШИНА"]="#1 — THE TOP",
  ["ВАШ АВТОМОБИЛЬ"]="YOUR CAR", ["РЕЙТИНГ %d    ПОБЕД %d"]="RATING %d    WINS %d",
  ["ПОСЛЕДНИЙ РАУНД"]="LAST ROUND", ["ЧТО ПРОИСХОДИТ В ЧЕМПИОНАТЕ"]="CHAMPIONSHIP NEWS",
  ["ЛИЧНАЯ ВРАЖДА"]="PERSONAL RIVALRY", ["ПЛАНЫ НА СЛЕДУЮЩИЙ РАУНД"]="NEXT ROUND PLANS",
  ["ТРАЕКТОРИЯ РЕЙТИНГА  /  ПОСЛЕДНИЕ 10 РАУНДОВ"]="RATING HISTORY  /  LAST 10 ROUNDS",
  ["КАРЬЕРНЫЙ КОНТРАКТ"]="CAREER CONTRACT", ["✓  ЗАДАНИЕ ВЫПОЛНЕНО"]="✓  OBJECTIVE COMPLETE",
  ["НАГРАДА  +%d РЕЙТИНГА"]="REWARD  +%d RATING", ["РАУНД ЗАВЕРШАЕТСЯ"]="ROUND ENDING",
  ["DEATH — ПРИНУДИТЕЛЬНАЯ ОСТАНОВКА"]="KILLED — FORCED STOP",
  ["DEATH — РЕСПАУН ЧЕРЕЗ %.1f"]="KILLED — RESPAWN IN %.1f",
  ["ЗАЩИТА  %.1f сек."]="PROTECTION  %.1f sec.",
  ["TOP KILLER: %s — %d фрагов"]="TOP ELIMINATOR: %s — %d eliminations",
  ["UNTOUCHABLE: %s — %.0f сек. без респауна"]="UNSTOPPABLE: %s — %.0f sec. without respawn",
  ["МАГНИТ ДЛЯ БАМПЕРОВ: %s — %d смертей"]="BUMPER MAGNET: %s — %d deaths",
  ["АПТЕЧНЫЙ РЕЙДЕР: %s — %d аптечек"]="MEDKIT RUNNER: %s — %d medkits",
  ["ОХОТНИК НА ИГРОКА: %s — %d раз"]="PLAYER HUNTER: %s — %d times",
  ["МСТИТЕЛЬ: %s — %d реванша"]="AVENGER: %s — %d revenges",
  ["КОНТРАКТНЫЙ ОХОТНИК: %s — %d контракта"]="CONTRACT HUNTER: %s — %d contracts",
  ["ОХОТА НА ЛИДЕРА: %s"]="LEADER HUNT: %s",
  ["ДВОЙНЫЕ ОЧКИ ЗА KILLS — 18 СЕКУНД!"]="DOUBLE ELIMINATION POINTS — 18 SECONDS!",
  ["АВТОРАУНД: раунд ускоренно завершён"]="FAST-FORWARD: round completed",
  ["Время раунда истекло — 3:00"]="Round timer expired — 3:00",
  ["АВТОРАУНД: случайно назначено %d-е место из %d"]="FAST-FORWARD: randomly assigned place %d of %d",
  ["CSP не предоставляет переопределение управления автомобилем"]="CSP does not provide vehicle control override",
  ["CSP не предоставляет перемещение автомобиля для респауна"]="CSP does not provide vehicle repositioning for respawn",
  ["CSP не предоставляет события столкновений"]="CSP does not provide collision events",
  ["CSP не предоставляет постоянную отрисовку HUD или проекцию UI"]="CSP does not provide persistent HUD rendering or UI projection",
  ["Не удалось включить регистрацию столкновений или постоянную отрисовку HUD"]="Could not enable collision tracking or persistent HUD rendering",
  ["В текущем раунде недостаточно участников для определения места"]="Not enough drivers in the current round to determine a placing",
  ["Не удалось сразу сформировать результаты текущего раунда"]="Could not generate the current round results",
  ["Добавьте AI-соперников для режима Armageddon"]="Add AI opponents to play Armageddon",
  ["ПОНЧИК: -350"]="DONUT: -350", ["РАЗВОРОТ: -250"]="SPIN: -250",
  ["ВЫЛЕТ: -300 + -50/с"]="OFF TRACK: -300 + -50/sec",
  ["ШТРАФ ЗА ВЫЛЕТ"]="OFF-TRACK PENALTY", ["КОНТРОЛИРУЕМЫЙ ДРИФТ"]="CONTROLLED DRIFT",
  ["ВАШ СЧЁТ"]="YOUR SCORE", ["КОМБО  x%.2f"]="COMBO  x%.2f",
  ["ЛУЧШЕЕ  x%.2f   ШТРАФЫ  %d"]="BEST  x%.2f   PENALTIES  %d",
  ["МЕСТО   ПИЛОТ                         ОЧКИ       КОМБО"]="RANK   DRIVER                         SCORE       COMBO",
  ["ЛИЧНАЯ ДУЭЛЬ"]="PERSONAL DUEL", ["КОНТРАКТ НА ЛИКВИДАЦИЮ"]="ELIMINATION CONTRACT",
  ["МЕСТО НА ПЬЕДЕСТАЛЕ"]="PODIUM FINISH", ["ТРИ ФРАГА"]="THREE ELIMINATIONS",
  ["БЕЗ ПОТЕРЬ"]="NO DEATHS", ["Займите одно из первых трёх мест в раунде"]="Finish in the top three",
  ["Финишируйте выше "]="Finish ahead of ", ["Лично уничтожьте "]="Personally eliminate ",
  ["Уничтожьте не менее трёх соперников за раунд"]="Eliminate at least three opponents in one round",
  ["Завершите раунд, не допустив ни одной смерти"]="Finish the round without dying",
  ["Открыт чемпионат: в рейтинге 20 сильнейших появился новый претендент — Player."]="The championship is open: a new contender has entered the top 20.",
  ["Лидеры уже следят за новичком. Пока он занимает последнее место."]="The leaders are watching the newcomer, who currently sits last.",
  ["Неизвестный гонщик"]="Unknown driver", ["Гонщик "]="Driver ",
  ["ПРЫЖОК ВВЕРХ  +%d ПОЗИЦИЙ"]="RANK JUMP  +%d PLACES",
  ["ПОТЕРЯ ПОЗИЦИЙ  −%d"]="RANK DROP  −%d",
  ["РЕЙТИНГ РАСТЁТ  +%d"]="RATING UP  +%d",
  ["РЕЙТИНГ СНИЗИЛСЯ  %d"]="RATING DOWN  %d",
  ["ПОЗИЦИЯ СОХРАНЕНА"]="POSITION HELD",
  ["%d-е место из %d"]="Place %d of %d", ["нет результата"]="no result",
  ["Рейтинг %d → %d (%+d)"]="Rating %d → %d (%+d)",
  ["Kills: %d"]="Eliminations: %d", ["Deaths: %d"]="Deaths: %d",
  ["%d гонщика объединились: они хотят выбить Игрока из рейтинговой гонки."]="%d drivers formed an alliance to knock the Player out of the rankings.",
  [" начал личную охоту на Игрока."]=" started a personal hunt for the Player.",
  [" не забыл прошлые столкновения и намерен свести счёты."]=" has not forgotten the previous collisions and wants revenge.",
  ["КОНТРАКТ: %s  /  НАГРАДА +%d РЕЙТИНГА"]="CONTRACT: %s  /  REWARD +%d RATING",
  ["КОАЛИЦИЯ: несколько соперников будут искать возможность атаковать Игрока."]="COALITION: several opponents will look for opportunities to attack the Player.",
  ["ЛИЧНАЯ ОХОТА: "]="PERSONAL HUNT: ", [" будет преследовать Игрока."]=" will hunt the Player.",
  ["ЛИЧНАЯ ВРАЖДА: "]="PERSONAL RIVALRY: ",
  ["ОХОТА ЗА РЕЙТИНГОМ: ближайшие конкуренты будут пытаться отобрать ваши позиции."]="RATING HUNT: nearby rivals will try to take your place.",
  ["ПОДЪЁМ: победы над гонщиками выше в таблице ускорят продвижение."]="CLIMB: beating higher-ranked drivers will speed up your progress.",
  ["ВНУТРЕННЯЯ БОРЬБА: соперники с личными конфликтами могут переключаться друг на друга."]="INTERNAL CONFLICT: rivals with personal disputes may turn on each other.",
  ["ЦЕЛЬ В РЕЙТИНГЕ: обойти %s (позиция #%d)."]="RANKING TARGET: overtake %s (rank #%d).",
  ["ЗАЩИТА ТИТУЛА: теперь каждый претендент будет пытаться свергнуть вас."]="TITLE DEFENSE: every contender will now try to dethrone you.",
  ["Игрок killed "]="The Player eliminated ", ["Их отношения резко ухудшились."]="Their relationship deteriorated sharply.",
  ["КОНТРАКТ ВЫПОЛНЕН: цель "]="CONTRACT COMPLETED: target ",
  [" killed лично Игроком."]=" was personally eliminated by the Player.",
  [" killed Игрока и теперь считается его личным врагом."]=" eliminated the Player and is now considered a personal enemy.",
  [" объявил войну "]=" declared war on ", [" после очередного столкновения."]=" after another collision.",
  ["СЕНСАЦИЯ: "]="UPSET: ", [" победил более сильного "]=" defeated the stronger ",
  [" в виртуальном поединке."]=" in a virtual duel.",
  [" снова устроили разборку. Вражда продолжается."]=" clashed again. The rivalry continues.",
  ["КОНТРАКТ ВЫПОЛНЕН  +%d РЕЙТИНГА"]="CONTRACT COMPLETED  +%d RATING",
  ["  •  БОНУС СЕРИИ +%d"]="  •  STREAK BONUS +%d",
  ["КОНТРАКТ НЕ ВЫПОЛНЕН  •  СЕРИЯ ПРЕРВАНА"]="CONTRACT FAILED  •  STREAK BROKEN",
  ["СЕРИЯ КОНТРАКТОВ: три задания подряд выполнены! Бонус серии начислен."]="CONTRACT STREAK: three consecutive objectives completed! Streak bonus awarded.",
  ["КОНТРАКТ ПРОВАЛЕН: "]="CONTRACT FAILED: ", [". Следующая цель уже подготовлена."]=". The next objective is ready.",
  ["СЕНСАЦИЯ"]="UPSET", ["ПОЛОВИНА ПОЗАДИ"]="HALFWAY THERE",
  ["Игрок поднялся с %d-го на %d-е место. Рейтинг %+d."]="Player climbed from %d to %d. Rating %+d.",
  ["Игрок опустился с %d-го на %d-е место. Рейтинг %+d."]="Player dropped from %d to %d. Rating %+d.",
  ["Игрок удержал #%d, но потерял %d рейтинга."]="Player held #%d but lost %d rating.",
  ["ПОБЕДА: Игрок выиграл раунд и получил %+d рейтинга."]="VICTORY: Player won the round and gained %+d rating.",
  ["ПОДИУМ: Игрок занял %d-е место среди %d участников."]="PODIUM: Player finished %d of %d drivers.",
  ["ТЯЖЁЛЫЙ РАУНД: игроку нужно отыгрываться в следующем заезде."]="TOUGH ROUND: the Player needs to recover in the next race.",
  ["СМЕНА ЛИДЕРА: "]="LEADER CHANGE: ", [" занял первую строчку рейтинга."]=" took the top spot in the rankings.",
  ["ЭЛИТА: Игрок ворвался в первую десятку. Теперь каждый раунд будет под пристальным вниманием."]="ELITE: Player has broken into the top ten. Every round will now be under scrutiny.",
  ["ПРОРЫВ: Игрок вошёл в первую двадцать пятёрку рейтинга."]="BREAKTHROUGH: Player has entered the top 25.",
  ["ПОЛОВИНА ПОЗАДИ: Игрок вошёл в топ-50 чемпионата."]="HALFWAY THERE: Player has entered the championship top 50.",
  ["ПАДЕНИЕ: Игрок вылетел из первой половины рейтинга. Пора отыгрываться."]="FALL: Player has dropped out of the top half. Time to fight back.",
  ["Победите более сильного соперника"]="Beat a stronger opponent",
  ["Личная дуэль"]="Personal duel", ["ЛИЧНАЯ ДУЭЛЬ"]="PERSONAL DUEL",
  ["Три минуты. Пять фрагов. Остальным выдали роль декораций."]="Three minutes. Five eliminations. Everyone else was cast as scenery.",
  ["Игрок сегодня не участвовал в заезде — он проводил зачистку."]="The Player didn't race today — they conducted a full sweep.",
  ["Похоже, у соперников закончились запасные бамперы раньше времени."]="Looks like the opponents ran out of spare bumpers ahead of schedule.",
  ["Это был не Armageddon, а персональная экскурсия по чужим респаунам."]="That wasn't Armageddon — it was a guided tour of everyone else's respawn points.",
  ["Пять уничтоженных машин — и ни одного сожаления. Красиво."]="Five cars eliminated, not a single regret. Beautiful.",
  ["Соперники собрались на гонку, но попали на техническое обслуживание."]="The opponents showed up for a race and got a maintenance appointment instead.",
  ["Кто-то явно нажал не ту кнопку: вместо гонки запустилась утилизация."]="Someone clearly pressed the wrong button: this turned into a demolition session.",
  ["На табло фраги, в боксах тишина, у механиков бессрочная смена."]="Eliminations on the board, silence in the pits, overtime for the mechanics.",
  ["Игрок доказал: лучший способ обогнать соперника — убрать его с трассы."]="The Player proved the best way to overtake an opponent is to remove them from the track.",
  ["Столько выбывших, что стартовая решётка стала заметно просторнее."]="So many cars eliminated that the starting grid has plenty of room now.",
  ["Первое место у игрока. Остальным остаётся спорить о настройках подвески."]="First place goes to the Player. Everyone else can argue about suspension settings.",
  ["Игрок забрал раунд. Кубок виртуальный, удовольствие вполне настоящее."]="The Player took the round. The trophy is virtual, the satisfaction is real.",
  ["Победа! Соперники уже ищут в настройках пункт «не трогать меня»."]="Victory! The opponents are searching the settings for a 'leave me alone' option.",
  ["Сегодня главный хищник трассы найден. И это не самый быстрый автомобиль."]="The track's top predator has been found today. And it isn't the fastest car.",
  ["Таблица всё сказала: игрок сегодня был убедительнее всех."]="The leaderboard says it all: the Player was the most convincing today.",
  ["Раунд закрыт в пользу игрока. Протесты принимаются только после респауна."]="The round goes to the Player. Protests are accepted after respawn only.",
  ["Победитель определён. У проигравших есть три минуты на оправдания."]="The winner is decided. The losers have three minutes to make excuses.",
  ["Игрок наверху таблицы. Остальные — в разделе статистики повреждений."]="The Player is at the top. Everyone else is in the damage statistics.",
  ["Ни одной смерти. Похоже, игрок приехал не воевать, а пережить всех."]="Not a single death. The Player seems to have come not to fight, but to outlast everyone.",
  ["Игрок выжил без потерь. Остальные проверяли прочность ограждений."]="The Player survived untouched. Everyone else tested the barriers.",
  ["Живучесть уровня легенды: три минуты хаоса — и всё ещё на колёсах."]="Legendary durability: three minutes of chaos and still on four wheels.",
  ["Пока остальные возрождались, игрок просто продолжал существовать."]="While everyone else respawned, the Player simply kept going.",
  ["Без единого респауна. Иногда лучшая атака — вовремя уехать."]="Not a single respawn. Sometimes the best attack is knowing when to leave.",
  ["Сегодня трасса была настроена против игрока. Или это игрок был настроен против трассы?"]="The track was against the Player today. Or was the Player against the track?",
  ["Респаун работал сверхурочно. Механики требуют отпуск."]="Respawn was working overtime. The mechanics are asking for leave.",
  ["Не лучший день для кузовного ремонта: очередь уже до горизонта."]="Not a great day for bodywork: the queue stretches to the horizon.",
  ["Игрок познакомился с асфальтом настолько близко, что они почти друзья."]="The Player got so close to the asphalt they're practically friends.",
  ["Смертей много, опыта ещё больше. Следующий раунд обязан быть личным."]="Plenty of deaths, even more experience. The next round has to be personal.",
  ["Похоже, соперники договорились. Или просто очень удачно совпали."]="Looks like the opponents made a deal. Or it was one very convenient coincidence.",
  ["Три минуты пролетели быстро. Особенно между одним респауном и следующим."]="Three minutes flew by. Especially the time between respawns.",
  ["Игрок сегодня экономил силы. Соперники почему-то не оценили деликатность."]="The Player conserved energy today. For some reason, the opponents didn't appreciate the restraint.",
  ["Фрагов немного, зато каждый контакт был наполнен смыслом."]="Not many eliminations, but every collision meant something.",
  ["Тактическая пауза длилась почти весь раунд. В следующем можно активнее."]="The tactical pause lasted almost the entire round. Be more active next time.",
  ["Игрок выбирал моменты. Иногда моменты выбирали кого-то другого."]="The Player picked their moments. Sometimes the moments picked someone else.",
  ["Не каждый раунд обязан быть бойней. Хотя соперники явно не согласны."]="Not every round has to be a demolition derby. The opponents clearly disagree.",
  ["%s забрал первое место. Искусственный интеллект сегодня без шуток."]="%s took first place. The AI was no joke today.",
  ["%s выиграл раунд и теперь требует отдельный гараж."]="%s won the round and is now demanding a private garage.",
  ["Победитель — %s. Похоже, боту выдали секретный гоночный диплом."]="Winner: %s. Looks like this bot got a secret racing diploma.",
  ["%s оказался опаснее всех. Пора проверить, кто писал ему поведение."]="%s turned out to be the most dangerous. Time to check who wrote its behavior.",
  ["Сегодня %s раздавал удары, а не советы по траектории."]="%s was handing out hits today, not racing-line advice.",
  ["%s на вершине таблицы. Его процессор явно был в ударе."]="%s is at the top of the leaderboard. Its CPU was clearly on fire.",
  ["%s победил. Остальным ботам рекомендовано обновить тактику."]="%s won. The other bots should update their tactics.",
  ["Лучший результат у %s. Человек, кажется, недооценил соперника."]="%s got the best result. The human may have underestimated the competition.",
  ["Ни одного убийства. Зато кузовные панели познакомились друг с другом."]="No eliminations. At least the body panels got to know each other.",
  ["Раунд без фрагов: редкий случай, когда все почти договорились."]="A round with no eliminations: a rare case where everyone almost agreed.",
  ["Все выжили? Нет. Просто никто не оформил результативный контакт."]="Did everyone survive? No. Nobody managed a scoring hit.",
  ["Оружия нет, но бамперы старались изо всех сил."]="No weapons, but the bumpers gave it everything.",
  ["Слишком много манёвров и слишком мало решительности. Бывает."]="Too many maneuvers and not enough commitment. It happens.",
  ["Три минуты контактов, дыма и вопросов без ответов."]="Three minutes of collisions, smoke and unanswered questions.",
  ["Три минуты хаоса закончились. Страховые компании временно недоступны."]="Three minutes of chaos are over. Insurance companies are temporarily unavailable.",
  ["Асфальт остался на месте. Автомобили — не все."]="The asphalt stayed where it was. Not all the cars did.",
  ["Механики просят больше не называть это обычной тренировкой."]="The mechanics ask that this no longer be called a routine practice session.",
  ["В этом раунде победила скорость. А иногда — случайность и плохой тормозной путь."]="Speed won this round. Sometimes luck and poor braking distance did too.",
  ["Гонка закончилась, но несколько бамперов до сих пор не нашли владельцев."]="The race is over, but several bumpers still haven't found their owners.",
  ["Кажется, трасса видела многое. Но к такому её не готовили."]="The track has seen a lot. But it wasn't prepared for this.",
  ["Три минуты пролетели. У кого-то — вместе с капотом."]="Three minutes flew by. For some, the hood went with them.",
  ["Судьи пересмотрели повторы и решили: лучше просто показать таблицу."]="The judges reviewed the replays and decided it was better to show the leaderboard.",
  ["Никаких обид. Это всего лишь игра. Бамперы, правда, могут не согласиться."]="No hard feelings. It's just a game. The bumpers may disagree.",
  ["Пилоты разошлись по гаражам. Кузовщики остались на ночную смену."]="The drivers went back to their garages. The body shop stayed for the night shift.",
  ["Неплохой раунд: немного скорости, немного дыма и много работы для эвакуатора."]="Not a bad round: some speed, some smoke and plenty of work for the tow truck.",
  ["Соперники сделали всё возможное. Некоторые — даже несколько раз."]="The opponents did their best. Some of them did it several times.",
  ["%s killed %s  +%d"]="%s eliminated %s  +%d",
  ["%s продержался 30 секунд  +%d"]="%s survived for 30 seconds  +%d",
  ["%s долго выживал — 60 секунд!  +%d"]="%s survived for a long time — 60 seconds!  +%d",
  ["%s нашёл аптечку и восстановил здоровье  +%d"]="%s found a medkit and restored health  +%d",
  ["Обновление уже выполняется"]="An update is already in progress",
  ["HTTP или JSON API CSP недоступен"]="CSP HTTP or JSON API is unavailable",
  ["Файловые функции CSP недоступны"]="CSP file functions are unavailable",
  ["Не удалось определить папку приложения"]="Could not locate the application folder",
  ["Проверка списка обновлений..."]="Checking for updates...",
  ["Не удалось получить ветку обновлений: %s"]="Could not retrieve the update branch: %s",
  ["GitHub не вернул идентификатор дерева файлов"]="GitHub did not return a file tree identifier",
  ["Не удалось получить дерево файлов: %s"]="Could not retrieve the file tree: %s",
  ["GitHub вернул некорректное или неполное дерево файлов"]="GitHub returned an invalid or incomplete file tree",
  ["В репозитории не найдено файлов приложения"]="No application files were found in the repository",
  ["Не удалось подготовить резервную копию: %s"]="Could not prepare backup: %s",
  ["Не удалось создать папку для файла: %s"]="Could not create the file directory: %s",
  ["Не удалось установить файл: %s"]="Could not install file: %s",
  ["Обновлено файлов: %d. Перезапуск приложения..."]="Updated %d files. Restarting the application...",
  ["Загрузка %d/%d: %s"]="Downloading %d/%d: %s",
  ["Ошибка загрузки %s: %s"]="Download failed for %s: %s",
  ["Не удалось сохранить временный файл: %s"]="Could not save temporary file: %s",
  ["нет ответа"]="no response",
  ["%s   •   Рейтинг %d → %d (%+d)   •   Kills: %d   •   Deaths: %d"]="%s   •   Rating %d → %d (%+d)   •   Eliminations: %d   •   Deaths: %d",
  ["%s ворвался с #%d на #%d в рейтинге."]="%s climbed from #%d to #%d in the rankings.",
  ["%s потерял позиции: #%d → #%d."]="%s lost ground: #%d → #%d.",
  ["КОНТРАКТ: %s. Награда +%d рейтинга. Серия: %d."]="CONTRACT: %s. Reward +%d rating. Streak: %d.",
  ["ПОДИУМ: Игрок занял %d-е место среди %d участников."]="PODIUM: Player finished %d of %d drivers.",
  ["Модуль не готов: "]="Module is not ready: ",
  ["Ошибка запуска "]="Could not start ",
  ["Armageddon: ошибка загрузки контроллера: "]="Armageddon: controller failed to load: ",
  ["Drift HUD error: "]="Drift HUD error: ",
  ["Drift Mode: остановлен"]="Drift Mode: stopped",
  ["Armageddon: остановлен"]="Armageddon: stopped",
  ["Armageddon остановлен: запуск Armageddon"]="Armageddon stopped: Armageddon started",
  ["Загрузка "]="Downloading ",
  ["Обновлено файлов: "]="Updated files: ",
  ["Перезапуск приложения..."]="Restarting the application...",
  ["Ошибка загрузки "]="Download failed: ",
  ["Не удалось получить ветку обновлений: "]="Could not retrieve the update branch: ",
  ["Не удалось получить дерево файлов: "]="Could not retrieve the file tree: ",
  ["Не удалось подготовить резервную копию: "]="Could not prepare backup: ",
  ["Не удалось создать папку для файла: "]="Could not create the file directory: ",
  ["Не удалось установить файл: "]="Could not install file: ",
  ["Не удалось сохранить временный файл: "]="Could not save temporary file: ",
  ["GitHub вернул некорректное или неполное дерево файлов"]="GitHub returned an invalid or incomplete file tree",
  ["В репозитории не найдено файлов приложения"]="No application files were found in the repository",
  ["Нет активной игровой сессии"]="No active game session",
  ["Автораунд доступен только в активном режиме Armageddon"]="Fast-forward is only available in an active Armageddon mode",
  ["Автораунд можно запустить только во время текущего раунда"]="Fast-forward can only be used during an active round",
  ["В текущем раунде недостаточно участников для определения места"]="Not enough drivers in the current round to determine a placing",
  ["Не удалось сразу сформировать результаты текущего раунда"]="Could not generate the current round results",
  ["АВТОРАУНД: случайно назначено %d-е место из %d"]="FAST-FORWARD: randomly assigned place %d of %d",
  ["DEATH — ПРИНУДИТЕЛЬНАЯ ОСТАНОВКА"]="KILLED — FORCED STOP",
  ["DEATH — РЕСПАУН ЧЕРЕЗ %.1f"]="KILLED — RESPAWN IN %.1f",
  ["ЗАЩИТА  %.1f сек."]="PROTECTION  %.1f sec.",
  ["АПТЕЧКА"]="MEDKIT", ["KILLED!"]="KILLED!",
  ["КАРЬЕРА"]="CAREER", ["ПРОДОЛЖИТЬ"]="CONTINUE",
  ["АРМАГЕДДОН  /  КАРЬЕРА"]="ARMAGEDDON  /  CAREER",
  ["ДОСТИЖЕНИЕ"]="ACHIEVEMENT", ["КАРЬЕРНЫЙ КОНТРАКТ  •  "]="CAREER CONTRACT  •  ",
  ["НАГРАДА  +"]="REWARD  +", [" РЕЙТИНГА"]=" RATING",
  ["ПОСЛЕДНИЙ РАУНД"]="LAST ROUND",
  ["РЕЙТИНГ %d    ПОБЕД %d"]="RATING %d    WINS %d",
  ["БОНУС ЗА БОЙ БОТОВ: "]="BOT BATTLE BONUS: ",
  ["ДВОЙНЫЕ ОЧКИ: "]="DOUBLE POINTS: ",
  ["DOUBLE KILL! "]="DOUBLE ELIMINATION! ",
  ["TRIPLE KILL! "]="TRIPLE ELIMINATION! ",
  ["RAMPAGE! FOURTH KILL IN A ROW: "]="RAMPAGE! FOURTH ELIMINATION IN A ROW: ",
  ["НЕОСТАНОВИМЫЙ: "]="UNSTOPPABLE: ",
  ["KILLS IN A ROW"]="ELIMINATIONS IN A ROW",
  ["МЕСТЬ СОВЕРШЕНА: "]="REVENGE COMPLETE: ",
  ["РАЗРУШИТЕЛЬ  ×"]="DESTROYER  ×", ["TAKEDOWN"]="ELIMINATION",
  ["%s нашёл аптечку и восстановил здоровье  +%d"]="%s found a medkit and restored health  +%d",
  ["%s продержался 30 секунд  +%d"]="%s survived for 30 seconds  +%d",
  ["%s долго выживал — 60 секунд!  +%d"]="%s survived for a long time — 60 seconds!  +%d",
  ["ОХОТА НА ЛИДЕРА: "]="LEADER HUNT: ",
  ["  •  НАГРАДА +"]="  •  REWARD +",
  ["ДВОЙНЫЕ ОЧКИ ЗА KILLS — 18 СЕКУНД!"]="DOUBLE ELIMINATION POINTS — 18 SECONDS!",
  ["АВТОРАУНД: раунд ускоренно завершён"]="FAST-FORWARD: round completed",
  ["Время раунда истекло — 3:00"]="Round timer expired — 3:00",
  ["Игрок поднялся с %d-го на %d-е место. Рейтинг %+d."]="Player climbed from %d to %d. Rating %+d.",
  ["Игрок опустился с %d-го на %d-е место. Рейтинг %+d."]="Player dropped from %d to %d. Rating %+d.",
  ["Игрок удержал #%d, но потерял %d рейтинга."]="Player held #%d but lost %d rating.",
  ["Победа!"]="Victory!",
  ["  KILLS IN A ROW"]="  ELIMINATIONS IN A ROW",
  ["    РЕЙТИНГ %d    ПОБЕД %d"]="    RATING %d    WINS %d",
  ["%+d РЕЙТИНГА"]="%+d RATING",
  ["ВЫЛЕТ: -300 + -50/с  |  ПОНЧИК: -350  |  РАЗВОРОТ: -250"]="OFF TRACK: -300 + -50/sec  |  DONUT: -350  |  SPIN: -250",
  ["%d гонщика объединились: они хотят выбить Игрока из рейтинговой гонки."]="%d drivers have formed an alliance to knock the Player out of the rankings.",
  ["ЦЕЛЬ В РЕЙТИНГЕ: обойти %s (позиция #%d)."]="RANKING TARGET: overtake %s (rank #%d).",
  ["КОНТРАКТ ВЫПОЛНЕН  +%d РЕЙТИНГА"]="CONTRACT COMPLETED  +%d RATING",
  ["  •  БОНУС СЕРИИ +%d"]="  •  STREAK BONUS +%d",
  ["КОНТРАКТ: %s. Награда +%d рейтинга. Серия: %d."]="CONTRACT: %s. Reward +%d rating. Streak: %d.",
  ["ПРЫЖОК ВВЕРХ  +%d ПОЗИЦИЙ"]="RANK UP  +%d PLACES",
  ["РЕЙТИНГ РАСТЁТ  +%d"]="RATING UP  +%d",
  ["РЕЙТИНГ СНИЗИЛСЯ  %d"]="RATING DOWN  %d",
  ["%s   •   Рейтинг %d → %d (%+d)   •   Kills: %d   •   Deaths: %d"]="%s   •   Rating %d → %d (%+d)   •   Eliminations: %d   •   Deaths: %d",
  ["%s ворвался с #%d на #%d в рейтинге."]="%s climbed from #%d to #%d in the rankings.",
  ["%s потерял позиции: #%d → #%d."]="%s dropped from #%d to #%d.",
  ["Игрок поднялся с %d-го на %d-е место. Рейтинг %+d."]="Player climbed from %d to %d. Rating %+d.",
  ["Игрок опустился с %d-го на %d-е место. Рейтинг %+d."]="Player dropped from %d to %d. Rating %+d.",
  ["Игрок удержал #%d, но потерял %d рейтинга."]="Player held #%d but lost %d rating.",
  ["ПОДИУМ: Игрок занял %d-е место среди %d участников."]="PODIUM: Player finished %d of %d drivers.",
  ["КОНТРАКТ ВЫПОЛНЕН: %s  +%d"]="CONTRACT COMPLETED: %s  +%d",
  ["%s продержался 30 секунд  +%d"]="%s survived for 30 seconds  +%d",
  ["%s долго выживал — 60 секунд!  +%d"]="%s survived for 60 seconds!  +%d",
  ["ВОЗВРАЩЕНИЕ ЧЕРЕЗ %.1f СЕК."]="RESPAWN IN %.1f SEC.",
  ["ЛУЧШИЙ РЕЗУЛЬТАТ: %s  —  %d ОЧКОВ"]="TOP RESULT: %s  —  %d POINTS",
  ["Показаны первые %d из %d участников"]="Showing the first %d of %d drivers",
  ["DEATH — РЕСПАУН ЧЕРЕЗ %.1f"]="KILLED — RESPAWN IN %.1f",
  ["%s нашёл аптечку и восстановил здоровье  +%d"]="%s found a medkit and restored health  +%d",
  ["TOP KILLER: %s — %d фрагов"]="TOP ELIMINATOR: %s — %d eliminations",
  ["UNTOUCHABLE: %s — %.0f сек. без респауна"]="UNSTOPPABLE: %s — %.0f sec. without respawning",
  ["МАГНИТ ДЛЯ БАМПЕРОВ: %s — %d смертей"]="BUMPER MAGNET: %s — %d deaths",
  ["АПТЕЧНЫЙ РЕЙДЕР: %s — %d аптечек"]="MEDKIT COLLECTOR: %s — %d medkits",
  ["ОХОТНИК НА ИГРОКА: %s — %d раз"]="PLAYER HUNTER: %s — %d times",
  ["МСТИТЕЛЬ: %s — %d реванша"]="AVENGER: %s — %d revenge wins",
  ["КОНТРАКТНЫЙ ОХОТНИК: %s — %d контракта"]="CONTRACT HUNTER: %s — %d contracts",
  ["АВТОРАУНД: случайно назначено %d-е место из %d"]="FAST-FORWARD: randomly assigned place %d of %d",
  [". Перезапуск приложения..."]=": restarting the application...",
  [". Их отношения резко ухудшились."]=". Their relationship deteriorated sharply.",
  ["Бот %02d"]="Bot %02d",
  [" KILLS IN A ROW"]=" ELIMINATIONS IN A ROW",
  [": активен"]=": active",
  ["Drift Mode остановлен: запуск Armageddon"]="Drift Mode stopped: Armageddon started",
  ["Автораунд: "]="Fast-forward: ",
  ["Игрока"]="the Player", ["Игроку"]="the Player", ["Игроком"]="by the Player",
  ["игрока"]="the player", ["игроку"]="the player", ["игроком"]="by the player",
  ["гонщика"]="driver", ["гонщиком"]="by the driver",
  ["Гонщика"]="driver", ["Гонщиком"]="by the driver",
  ["CSP не предоставляет постоянную отрисовку HUD"]="CSP does not provide persistent HUD rendering",
}

-- Armageddon English terminology and complete phrase translations.
translations["Игрок"] = "Player"
translations["Бот %02d"] = "Bot %02d"
translations["Гонщик "] = "Driver "
translations["Неизвестный гонщик"] = "Unknown driver"
translations["В БОЮ"] = "IN COMBAT"
translations["ЭФФЕКТНЫЙ ДРИФТ"] = "IMPRESSIVE DRIFT"
translations["ЖЁСТКОЕ СТОЛКНОВЕНИЕ"] = "HEAVY COLLISION"
translations["ДРИФТ-МАНЁВР"] = "DRIFT MANEUVER"
translations["ДРИФТ-МАНЁВР: эффектное продолжительное скольжение"] = "DRIFT MANEUVER: impressive sustained slide"
translations["Вот это угол! Пусть соперники глотают дым.\n"] = "What an angle! Let the others eat dust.\n"
translations["Красиво прошёл боком. Ни метра не отдал!\n"] = "Beautifully held that slide. Not giving up an inch!\n"
translations["Держу скольжение. Теперь попробуйте меня догнать.\n"] = "Keeping it sideways. Now try to catch me.\n"
translations["%s уничтожил %s  +%d"] = "%s killed %s  +%d"
translations["БОНУС ЗА БОЙ БОТОВ: %s  ×%.1f"] = "BOT-ON-BOT BONUS: %s  ×%.1f"
translations["ДВОЙНЫЕ ОЧКИ: %s"] = "DOUBLE POINTS: %s"
translations["ДВОЙНОЕ УБИЙСТВО! %s"] = "DOUBLE KILL! %s"
translations["ТРОЙНОЕ УБИЙСТВО! %s"] = "TRIPLE KILL! %s"
translations["RAMPAGE! ЧЕТВЁРТОЕ УБИЙСТВО ПОДРЯД: %s"] = "RAMPAGE! FOURTH KILL IN A ROW: %s"
translations["НЕОСТАНОВИМЫЙ: %s — %s УБИЙСТВ ПОДРЯД"] = "UNSTOPPABLE: %s — %s KILLS IN A ROW"
translations["МЕСТЬ СОВЕРШЕНА: %s  +90"] = "REVENGE: %s  +90"
translations["КОНТРАКТ ВЫПОЛНЕН: %s  +%d"] = "CONTRACT COMPLETED: %s  +%d"
translations["РАЗРУШИТЕЛЬ  ×"] = "WRECKING CREW  ×"
translations["ЛИКВИДАЦИЯ"] = "TAKEDOWN"
translations["Три подряд! Кто-нибудь вообще собирается меня остановить?\n"] = "Three in a row! Is anyone going to stop me?\n"
translations["Это уже не гонка, это зачистка трассы. Следующий!\n"] = "This is no longer a race; it's a clean sweep. Who's next?\n"
translations["Соперники заканчиваются быстрее, чем круги.\n"] = "I'm running out of opponents faster than laps.\n"
translations["Минус один соперник. Не сбавляем темп.\n"] = "One less opponent. Keep the pressure on.\n"
translations["Чистая работа. Кто следующий в списке?\n"] = "Clean work. Who's next on the list?\n"
translations["Он сам выбрал не ту траекторию.\n"] = "They picked the wrong line.\n"
translations["ЖЁСТКАЯ АВАРИЯ"] = "MAJOR CRASH"
translations["БОЕВОЙ КОНТАКТ"] = "COMBAT CONTACT"
translations["Вот это был удар! Кузов ещё звенит.\n"] = "Now that was a hit! The bodywork is still ringing.\n"
translations["Серьёзный контакт. Но я всё ещё в строю.\n"] = "That was a heavy hit, but I'm still in the fight.\n"
translations["Отличный таран. Только в следующий раз попробуй точнее.\n"] = "Nice ram. Try to make it count next time.\n"
translations["Смотри в зеркала — я уже рядом.\n"] = "Check your mirrors — I'm right behind you.\n"
translations["Не расслабляйся. Это был только первый контакт.\n"] = "Don't get comfortable. That was only the first hit.\n"
translations["Так и будем разговаривать — бамперами?\n"] = "Is this how we're going to communicate — bumper to bumper?\n"
translations["АПТЕЧКА"] = "MEDKIT"
translations["РАУНД ЗАВЕРШЁН"] = "ROUND FINISHED"
translations["ЛУЧШИЙ РЕЗУЛЬТАТ: %s  —  %d ОЧКОВ"] = "TOP RESULT: %s  —  %d POINTS"
translations["ИТОГИ РАУНДА"] = "ROUND RESULTS"
translations["УЧАСТНИК"] = "DRIVER"
translations["УБИЙСТВА"] = "KILLS"
translations["СМЕРТИ"] = "DEATHS"
translations["Показаны первые %d из %d участников"] = "Showing the first %d of %d drivers"
translations["САМЫЕ ЯРКИЕ МОМЕНТЫ"] = "ROUND HIGHLIGHTS"
translations["Особых событий не зафиксировано"] = "No notable events"
translations["КАРЬЕРА"] = "CAREER"
translations["ПРОДОЛЖИТЬ"] = "CONTINUE"
translations["АРМАГЕДДОН  /  КАРЬЕРА"] = "ARMAGEDDON  /  CAREER"
translations["ПОЗИЦИЯ   #%02d / 20   РЕЙТИНГ   %d   ЗАЕЗДЫ   %d   КОНТРАКТЫ   %d   СЕРИЯ   %d"] = "RANK   #%02d / 20   RATING   %d   ROUNDS   %d   CONTRACTS   %d   STREAK   %d"
translations["РЕЙТИНГ 20 СИЛЬНЕЙШИХ"] = "TOP 20 RANKING"
translations["№ 1 — ВЕРШИНА"] = "#1 — THE TOP"
translations["ВАШ АВТОМОБИЛЬ"] = "YOUR CAR"
translations["РЕЙТИНГ %d    ПОБЕД %d"] = "RATING %d    WINS %d"
translations["ПОСЛЕДНИЙ РАУНД"] = "LAST ROUND"
translations["ЧЕМПИОНАТ НАЧИНАЕТСЯ"] = "CHAMPIONSHIP BEGINS"
translations["Первый заезд определит вашу стартовую позицию"] = "Your opening round will determine your starting rank"
translations["ЧТО ПРОИСХОДИТ В ЧЕМПИОНАТЕ"] = "CHAMPIONSHIP NEWS"
translations["ЛИЧНАЯ ВРАЖДА"] = "PERSONAL RIVALRY"
translations["ПЛАНЫ НА СЛЕДУЮЩИЙ РАУНД"] = "NEXT ROUND PLANS"
translations["ТРАЕКТОРИЯ РЕЙТИНГА  /  ПОСЛЕДНИЕ 10 РАУНДОВ"] = "RATING HISTORY  /  LAST 10 ROUNDS"
translations["ДОСТИЖЕНИЕ"] = "ACHIEVEMENT"
translations["КАРЬЕРНЫЙ КОНТРАКТ  •  "] = "CAREER CONTRACT  •  "
translations["✓  ЗАДАНИЕ ВЫПОЛНЕНО"] = "✓  OBJECTIVE COMPLETE"
translations["НАГРАДА  +"] = "REWARD  +"
translations[" РЕЙТИНГА"] = " RATING"
translations["СМЕРТЬ — ПРИНУДИТЕЛЬНАЯ ОСТАНОВКА"] = "DEATH — FORCED STOP"
translations["СМЕРТЬ — РЕСПАУН ЧЕРЕЗ %.1f"] = "DEATH — RESPAWN IN %.1f"
translations["ЗАЩИТА  %.1f сек."] = "PROTECTION  %.1f sec."
translations["КОНТРАКТ НА ЛИКВИДАЦИЮ"] = "TAKEDOWN CONTRACT"
translations["ЛИЧНАЯ ДУЭЛЬ"] = "PERSONAL DUEL"
translations["МЕСТО НА ПЬЕДЕСТАЛЕ"] = "PODIUM FINISH"
translations["ТРИ ФРАГА"] = "THREE KILLS"
translations["БЕЗ ПОТЕРЬ"] = "NO DEATHS"
translations["Займите одно из первых трёх мест в раунде"] = "Finish in the top three this round"
translations["Финишируйте выше "] = "Finish ahead of "
translations["Лично уничтожьте "] = "Personally take out "
translations["Уничтожьте не менее трёх соперников за раунд"] = "Score at least three kills in a round"
translations["Завершите раунд, не допустив ни одной смерти"] = "Finish the round without dying"
translations["Открыт чемпионат: в рейтинге 20 сильнейших появился новый претендент — Player."] = "The championship is underway: a new challenger, Player, has entered the Top 20."
translations["Лидеры уже следят за новичком. Пока он занимает последнее место."] = "The leaders are already watching the newcomer. For now, Player sits at the bottom of the standings."
translations["%d гонщика объединились: они хотят выбить Игрока из рейтинговой гонки."] = "%d drivers have formed an alliance to knock Player out of the championship standings."
translations["КОАЛИЦИЯ: несколько соперников будут искать возможность атаковать Игрока."] = "ALLIANCE: several rivals will be looking for opportunities to attack Player."
translations["ЛИЧНАЯ ОХОТА: "] = "PERSONAL HUNT: "
translations[" будет преследовать Игрока."] = " will hunt Player."
translations["ОХОТА ЗА РЕЙТИНГОМ: ближайшие конкуренты будут пытаться отобрать ваши позиции."] = "RANKING BATTLE: your closest rivals will try to take your place."
translations["ПОДЪЁМ: победы над гонщиками выше в таблице ускорят продвижение."] = "CLIMB: beating higher-ranked drivers will speed up your rise."
translations["ВНУТРЕННЯЯ БОРЬБА: соперники с личными конфликтами могут переключаться друг на друга."] = "RIVAL FEUDS: drivers with personal grudges may turn on one another."
translations["ЗАЩИТА ТИТУЛА: теперь каждый претендент будет пытаться свергнуть вас."] = "TITLE DEFENSE: every contender will now be trying to dethrone you."
translations["Игрок уничтожил "] = "Player took out "
translations["Их отношения резко ухудшились."] = "Their relationship quickly turned hostile."
translations["КОНТРАКТ ВЫПОЛНЕН: цель "] = "CONTRACT COMPLETE: target "
translations[" уничтожена лично Игроком."] = " was taken out by Player."
translations[" уничтожил Игрока и теперь считается его личным врагом."] = " took out Player and is now considered a personal enemy."
translations[" объявил войну "] = " declared war on "
translations[" после очередного столкновения."] = " after another collision."
translations["СЕНСАЦИЯ: "] = "UPSET: "
translations[" победил более сильного "] = " defeated the higher-ranked driver "
translations[" в виртуальном поединке."] = " in a head-to-head showdown."
translations["КОНТРАКТ ВЫПОЛНЕН  +%d РЕЙТИНГА"] = "CONTRACT COMPLETED  +%d RATING"
translations["КОНТРАКТ НЕ ВЫПОЛНЕН  •  СЕРИЯ ПРЕРВАНА"] = "CONTRACT FAILED  •  STREAK BROKEN"
translations["СЕРИЯ КОНТРАКТОВ: три задания подряд выполнены! Бонус серии начислен."] = "CONTRACT STREAK: three objectives completed in a row! Streak bonus awarded."
translations["КОНТРАКТ ПРОВАЛЕН: "] = "CONTRACT FAILED: "
translations[". Следующая цель уже подготовлена."] = ". Your next objective is ready."
translations["нет результата"] = "No result"
translations["Уничтожено: %d"] = "Kills: %d"
translations["Выбытий: %d"] = "Deaths: %d"
translations["ПОБЕДА: Игрок выиграл раунд и получил %+d рейтинга."] = "VICTORY: Player won the round and earned %+d rating."
translations["ПОДИУМ: Игрок занял %d-е место среди %d участников."] = "PODIUM: Player finished %dth out of %d drivers."
translations["ТЯЖЁЛЫЙ РАУНД: игроку нужно отыгрываться в следующем заезде."] = "TOUGH ROUND: Player will need to bounce back next round."
translations["СМЕНА ЛИДЕРА: "] = "CHANGE AT THE TOP: "
translations[" занял первую строчку рейтинга."] = " has taken the top spot in the standings."
translations["ЭЛИТА: Игрок ворвался в первую десятку. Теперь каждый раунд будет под пристальным вниманием."] = "ELITE: Player has broken into the Top 10. Every round will now be under scrutiny."
translations["ПРОРЫВ: Игрок вошёл в первую двадцать пятёрку рейтинга."] = "BREAKTHROUGH: Player has entered the Top 25."
translations["ПОЛОВИНА ПОЗАДИ: Игрок вошёл в топ-50 чемпионата."] = "HALFWAY THERE: Player has made the championship Top 50."
translations["ПАДЕНИЕ: Игрок вылетел из первой половины рейтинга. Пора отыгрываться."] = "SLIP DOWN THE STANDINGS: Player has fallen out of the top half. Time to fight back."
translations["Автораунд доступен только в активном режиме Armageddon"] = "Fast-forward is available only while Armageddon is active"
translations["Автораунд можно запустить только во время текущего раунда"] = "Fast-forward can only be used during an active round"
translations["Игровая сессия недоступна"] = "The game session is unavailable"
translations["В текущем раунде недостаточно участников для определения места"] = "There are not enough drivers in this round to determine a finishing position"
translations["Не удалось сразу сформировать результаты текущего раунда"] = "Could not generate the current round results immediately"
translations["Автораунд: случайно назначено %d-е место из %d"] = "FAST-FORWARD: randomly assigned %dth place out of %d"
translations["Нет активной игровой сессии"] = "No active game session"
translations["CSP не предоставляет переопределение управления автомобилем"] = "CSP does not expose the car control override"
translations["CSP не предоставляет перемещение автомобиля для респауна"] = "CSP does not expose car repositioning for respawns"
translations["CSP не предоставляет события столкновений"] = "CSP does not expose collision events"
translations["CSP не предоставляет постоянную отрисовку HUD или проекцию UI"] = "CSP does not provide persistent HUD rendering or UI projection"
translations["Добавьте AI-соперников для режима Armageddon"] = "Add AI opponents to play Armageddon"
translations["Не удалось включить регистрацию столкновений или постоянную отрисовку HUD"] = "Could not enable collision tracking or persistent HUD rendering"
translations["КОНТРАКТ: %s  /  НАГРАДА +%d РЕЙТИНГА"] = "CONTRACT: %s  /  REWARD +%d RATING"
translations["ЦЕЛЬ В РЕЙТИНГЕ: обойти %s (позиция #%d)."] = "RANKING TARGET: overtake %s (rank #%d)."
translations["ПОТЕРЯ ПОЗИЦИЙ  −%d"] = "RANK DROP  −%d"
translations["РЕЙТИНГ РАСТЁТ  +%d"] = "RATING UP  +%d"
translations["РЕЙТИНГ СНИЗИЛСЯ  %d"] = "RATING DOWN  %d"
translations["ПОЗИЦИЯ СОХРАНЕНА"] = "RANK HELD"
translations["%s ворвался с #%d на #%d в рейтинге."] = "%s climbed from #%d to #%d in the standings."
translations["%s потерял позиции: #%d → #%d."] = "%s dropped from #%d to #%d in the standings."
translations["Игрок поднялся с %d-го на %d-е место. Рейтинг %+d."] = "Player climbed from %dth to %dth. Rating %+d."
translations["Игрок опустился с %d-го на %d-е место. Рейтинг %+d."] = "Player dropped from %dth to %dth. Rating %+d."
translations["Игрок удержал #%d, но потерял %d рейтинга."] = "Player held on to #%d but lost %d rating."
translations["РАУНД ЗАВЕРШАЕТСЯ"] = "ROUND ENDING"
translations["ПРИНУДИТЕЛЬНАЯ ОСТАНОВКА"] = "FORCED STOP"
translations["УБИЛ!"] = "KILLED!"
translations["РАЗРУШИТЕЛЬ"] = "WRECKING CREW"
translations["ОХОТНИК"] = "HUNTER"
translations["АГРЕССОР"] = "AGGRESSOR"
translations["ТАКТИК"] = "TACTICIAN"
translations["МСТИТЕЛЬ"] = "AVENGER"
translations["ОДИНОЧКА"] = "LONE WOLF"
translations["ПРОВОКАТОР"] = "INSTIGATOR"
translations["ХИЩНИК"] = "PREDATOR"
translations["ТАРАН"] = "RAMMER"
translations["ВЫЖИВАЛЬЩИК"] = "SURVIVOR"
translations["БЕЗУМЕЦ"] = "WILDCARD"
translations["ЖИТЕЛЬ"] = "REGULAR"

-- Provide the reverse lookup as well, so English-only error/status literals remain localized in Ru.
for source, target in pairs(translations) do
  if russianTranslations[target] == nil then russianTranslations[target] = source end
end
russianTranslations["Language"] = "Язык"
russianTranslations["UI error"] = "Ошибка интерфейса"
russianTranslations["UI error (see log)"] = "Ошибка интерфейса (подробности в логе)"
russianTranslations["Race Mode: active"] = "Режим Race: активен"
russianTranslations["Drift Mode: active"] = "Режим Drift: активен"
russianTranslations["Drift HUD error: "] = "Ошибка HUD Drift: "
russianTranslations["Armageddon: hunt started"] = "Armageddon: охота началась"
russianTranslations["Fast-forward round"] = "Автораунд"
local unpackArgs = table.unpack or unpack
local translationParts = {}
for source, target in pairs(translations) do
  if not string.find(source, "%", 1, true) and #source >= 2 then
    translationParts[#translationParts+1] = {source, target}
  end
end
table.sort(translationParts, function(a, b) return #a[1] > #b[1] end)

local translateText
local function translateTextUncached(value)
  if type(value) ~= "string" then return value end
  if language == "Ru" then return russianTranslations[value] or value end
  local exact = translations[value]
  if exact then return exact end
  -- Translate already-formatted status strings (for example, point counts and positions).
  for source, target in pairs(translations) do
    if string.find(source, "%", 1, true) then
      local pattern = "^"
      local captureTypes = {}
      local i = 1
      while i <= #source do
        local ch = string.sub(source, i, i)
        if ch == "%" and i < #source then
          local j = i + 1
          while j <= #source and not string.find("diufFeEgGxXocs", string.sub(source, j, j), 1, true) do j = j + 1 end
          local spec = j <= #source and string.sub(source, j, j) or ""
          if spec == "d" or spec == "i" or spec == "u" then pattern = pattern .. "([%-+]?%d+)"; captureTypes[#captureTypes+1] = "number"
          elseif spec == "f" or spec == "e" or spec == "E" or spec == "g" or spec == "G" then pattern = pattern .. "([%-+]?[%d%.]+)"; captureTypes[#captureTypes+1] = "number"
          elseif spec == "s" then pattern = pattern .. "(.+)"; captureTypes[#captureTypes+1] = "string"
          else pattern = pattern .. ".-" end
          i = j + 1
        else
          if string.find("^$()%.[]*+-?", ch, 1, true) then pattern = pattern .. "%" end
          pattern = pattern .. ch
          i = i + 1
        end
      end
      local captures = {string.match(value, pattern .. "$")}
      if #captures > 0 then
        for captureIndex=1,#captures do
          if captureTypes[captureIndex] == "number" then
            captures[captureIndex] = tonumber(captures[captureIndex]) or 0
          elseif captureTypes[captureIndex] == "string" then
            captures[captureIndex] = translateText(captures[captureIndex])
          end
        end
        local ok, formatted = pcall(string.format, target, unpackArgs(captures))
        if ok then return formatted end
      end
    end
  end
  local result = value
  -- Translate complete dictionary phrases even when the game composes them into longer HUD labels.
  for i=1,#translationParts do
    local source, target = translationParts[i][1], translationParts[i][2]
    local pattern = string.gsub(source, "([%(%)%.%%%+%-%*%?%[%]%^%$])", "%%%1")
    result = string.gsub(result, pattern, target)
  end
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
  replacements[#replacements+1]={"Модуль не готов: ","Module is not ready: "}
  replacements[#replacements+1]={"Ошибка запуска ","Could not start "}
  replacements[#replacements+1]={"Armageddon: ошибка загрузки контроллера: ","Armageddon: controller failed to load: "}
  replacements[#replacements+1]={"Drift HUD error: ","Drift HUD error: "}
  replacements[#replacements+1]={"не удалось создать интерфейс","could not create the interface"}
  replacements[#replacements+1]={"Автораунд завершён: ","Round fast-forwarded: "}
  replacements[#replacements+1]={"Автораунд: ","Fast-forward: "}
  replacements[#replacements+1]={"Обновлено файлов: ","Updated files: "}
  replacements[#replacements+1]={"Перезапуск приложения...","Restarting the application..."}
  replacements[#replacements+1]={"Загрузка ","Downloading "}
  replacements[#replacements+1]={"Ошибка загрузки ","Download failed: "}
  replacements[#replacements+1]={"Не удалось получить ветку обновлений: ","Could not retrieve update branch: "}
  replacements[#replacements+1]={"Не удалось получить дерево файлов: ","Could not retrieve file tree: "}
  replacements[#replacements+1]={"Не удалось подготовить резервную копию: ","Could not prepare backup: "}
  replacements[#replacements+1]={"Не удалось создать папку для файла: ","Could not create file directory: "}
  replacements[#replacements+1]={"Не удалось установить файл: ","Could not install file: "}
  replacements[#replacements+1]={"Не удалось сохранить временный файл: ","Could not save temporary file: "}
  replacements[#replacements+1]={"начал личную охоту на Игрока","started a personal hunt for the Player"}
  replacements[#replacements+1]={"не забыл прошлые столкновения и намерен свести счёты","has not forgotten the previous collisions and wants revenge"}
  replacements[#replacements+1]={"объявил войну","declared war on"}
  replacements[#replacements+1]={"после очередного столкновения","after another collision"}
  replacements[#replacements+1]={"снова устроили разборку. Вражда продолжается.","clashed again. The rivalry continues."}
  replacements[#replacements+1]={"занял первую строчку рейтинга","took the top spot in the rankings"}
  replacements[#replacements+1]={"вылетел из первой половины рейтинга. Пора отыгрываться.","dropped out of the top half. Time to fight back."}
  replacements[#replacements+1]={"первую десятку","top ten"}
  replacements[#replacements+1]={"первую двадцать пятёрку рейтинга","top 25"}
  replacements[#replacements+1]={"в топ-50 чемпионата","into the championship top 50"}
  replacements[#replacements+1]={"в рейтинговой гонки","in the ranking race"}
  replacements[#replacements+1]={"атаковать Игрока","attack the Player"}
  replacements[#replacements+1]={"будут преследовать Игрока","will hunt the Player"}
  replacements[#replacements+1]={"отобрать ваши позиции","take your place"}
  replacements[#replacements+1]={"победы над гонщиками выше в таблице ускорят продвижение","beating higher-ranked drivers will speed up your progress"}
  replacements[#replacements+1]={"с личными конфликтами могут переключаться друг на друга","with personal disputes may turn on each other"}
  replacements[#replacements+1]={"теперь каждый претендент будет пытаться свергнуть вас","every contender will now try to dethrone you"}
  replacements[#replacements+1]={"отношения резко ухудшились","their relationship deteriorated sharply"}
  replacements[#replacements+1]={"killed лично Игроком","was personally eliminated by the Player"}
  replacements[#replacements+1]={"считается его личным врагом","is now considered a personal enemy"}
  replacements[#replacements+1]={"победил более сильного","defeated the stronger"}
  replacements[#replacements+1]={"в виртуальном поединке","in a virtual duel"}
  replacements[#replacements+1]={"три задания подряд выполнены! Бонус серии начислен.","three consecutive objectives completed! Streak bonus awarded."}
  replacements[#replacements+1]={"Следующая цель уже подготовлена.","The next objective is ready."}
  replacements[#replacements+1]={"выиграл раунд и получил","won the round and gained"}
  replacements[#replacements+1]={"занял","finished"}
  replacements[#replacements+1]={"среди участников","among drivers"}
  replacements[#replacements+1]={"нужно отыгрываться в следующем заезде","needs to recover in the next race"}
  replacements[#replacements+1]={"всё ещё на колёсах","still on four wheels"}
  replacements[#replacements+1]={"без потерь","untouched"}
  replacements[#replacements+1]={"вовремя уехать","knowing when to leave"}
  replacements[#replacements+1]={"не участвовал в заезде","didn't race"}
  replacements[#replacements+1]={"проводил зачистку","conducted a full sweep"}
  replacements[#replacements+1]={"остальным остаётся спорить о настройках подвески","everyone else can argue about suspension settings"}
  replacements[#replacements+1]={"виртуальный","virtual"}
  replacements[#replacements+1]={"Бот","Bot"}
  replacements[#replacements+1]={"машина","car"}
  replacements[#replacements+1]={"машины","cars"}
  replacements[#replacements+1]={"RAMPAGE! FOURTH KILL IN A ROW: ","RAMPAGE! FOURTH ELIMINATION IN A ROW: "}
  replacements[#replacements+1]={"ОХОТА НА ЛИДЕРА: ","LEADER HUNT: "}
  replacements[#replacements+1]={"ДВОЙНЫЕ ОЧКИ ЗА KILLS — 18 СЕКУНД!","DOUBLE ELIMINATION POINTS — 18 SECONDS!"}
  replacements[#replacements+1]={"АВТОРАУНД: раунд ускоренно завершён","FAST-FORWARD: round completed"}
  replacements[#replacements+1]={"Время раунда истекло — 3:00","Round timer expired — 3:00"}
  replacements[#replacements+1]={"KILLS IN A ROW","ELIMINATIONS IN A ROW"}
  replacements[#replacements+1]={" и "," and "}
  replacements[#replacements+1]={"Kills","Eliminations"}
  replacements[#replacements+1]={"Deaths","Deaths"}
  replacements[#replacements+1]={" из "," of "}
  replacements[#replacements+1]={"ПОБЕД","WINS"}
  replacements[#replacements+1]={"РЕЙТИНГ DOWN","RATING DOWN"}
  replacements[#replacements+1]={"ПРЫЖОК ВВЕРХ","RANK UP"}
  replacements[#replacements+1]={"ПОТЕРЯ ПОЗИЦИЙ","RANK DROP"}
  replacements[#replacements+1]={"РЕЙТИНГ РАСТЁТ","RATING UP"}
  replacements[#replacements+1]={"РЕЙТИНГ СНИЗИЛСЯ","RATING DOWN"}
  replacements[#replacements+1]={"ПОЗИЦИЯ СОХРАНЕНА","POSITION HELD"}
  replacements[#replacements+1]={"ПОЗИЦИЯ","POSITION"}
  replacements[#replacements+1]={"ЧЕМПИОНАТ НАЧИНАЕТСЯ","CHAMPIONSHIP BEGINS"}
  replacements[#replacements+1]={"ПЕРВЫЙ ЗАЕЗД","OPENING RACE"}
  replacements[#replacements+1]={"ПЛАНЫ НА СЛЕДУЮЩИЙ РАУНД","NEXT ROUND PLANS"}
  replacements[#replacements+1]={"ЧТО ПРОИСХОДИТ В ЧЕМПИОНАТЕ","CHAMPIONSHIP NEWS"}
  replacements[#replacements+1]={"ПОСЛЕДНИЙ РАУНД","LAST ROUND"}
  replacements[#replacements+1]={"РЕЙТИНГ 20 СИЛЬНЕЙШИХ","TOP 20 RANKING"}
  replacements[#replacements+1]={"ВАШ АВТОМОБИЛЬ","YOUR CAR"}
  replacements[#replacements+1]={"ВЫЖИВАЛЬЩИК","SURVIVOR"}
  replacements[#replacements+1]={"АГРЕССОР","AGGRESSOR"}
  replacements[#replacements+1]={"ОХОТНИК","HUNTER"}
  replacements[#replacements+1]={"ТАКТИК","TACTICIAN"}
  replacements[#replacements+1]={"МСТИТЕЛЬ","AVENGER"}
  replacements[#replacements+1]={"ОДИНОЧКА","LONE WOLF"}
  replacements[#replacements+1]={"ПРОВОКАТОР","PROVOCATEUR"}
  replacements[#replacements+1]={"ХИЩНИК","PREDATOR"}
  replacements[#replacements+1]={"ТАРАН","RAMMER"}
  replacements[#replacements+1]={"БЕЗУМЕЦ","MANIAC"}
  replacements[#replacements+1]={"ЖИТЕЛЬ","RESIDENT"}
  replacements[#replacements+1]={"СЕРИЯ ПРЕРВАНА","STREAK BROKEN"}
  replacements[#replacements+1]={"КОНТРАКТ НЕ ВЫПОЛНЕН","CONTRACT FAILED"}
  replacements[#replacements+1]={"КОНТРАКТ ВЫПОЛНЕН","CONTRACT COMPLETED"}
  replacements[#replacements+1]={"КОНТРАКТ выполнен","CONTRACT COMPLETED"}
  replacements[#replacements+1]={"Контракт выполнен","Contract completed"}
  replacements[#replacements+1]={"контракт выполнен","contract completed"}
  replacements[#replacements+1]={"Contract выполнен","Contract completed"}
  replacements[#replacements+1]={"Contract Выполнен","Contract completed"}
  replacements[#replacements+1]={"НАГРАДА","REWARD"}
  replacements[#replacements+1]={"СЕКУНД","SECONDS"}
  replacements[#replacements+1]={"KILLS","ELIMINATIONS"}
  replacements[#replacements+1]={"KILLS","KILLED"}
  replacements[#replacements+1]={"ВЫБЫТИЙ","ELIMINATIONS"}
  replacements[#replacements+1]={"АПТЕЧКА","MEDKIT"}
  replacements[#replacements+1]={"КОНТРАКТЫ","CONTRACTS"}
  replacements[#replacements+1]={"ЗАДАНИЕ ВЫПОЛНЕНО","OBJECTIVE COMPLETE"}
  replacements[#replacements+1]={"ЛУЧШИЙ РЕЗУЛЬТАТ","TOP RESULT"}
  replacements[#replacements+1]={"РАУНД ЗАВЕРШАЕТСЯ","ROUND ENDING"}
  replacements[#replacements+1]={"DEATH","KILLED"}
  replacements[#replacements+1]={"РАЗРУШИТЕЛЬ","DESTROYER"}
  replacements[#replacements+1]={"ДВОЙНЫЕ ОЧКИ","DOUBLE POINTS"}
  replacements[#replacements+1]={"TRIPLE KILL","TRIPLE ELIMINATION"}
  replacements[#replacements+1]={"DOUBLE KILL","DOUBLE ELIMINATION"}
  replacements[#replacements+1]={"НЕОСТАНОВИМЫЙ","UNSTOPPABLE"}
  replacements[#replacements+1]={"МЕСТЬ СОВЕРШЕНА","REVENGE COMPLETE"}
  replacements[#replacements+1]={"TOP KILLER","TOP ELIMINATOR"}
  replacements[#replacements+1]={"UNTOUCHABLE","UNSTOPPABLE"}
  replacements[#replacements+1]={"МАГНИТ ДЛЯ БАМПЕРОВ","BUMPER MAGNET"}
  replacements[#replacements+1]={"АПТЕЧНЫЙ РЕЙДЕР","MEDKIT COLLECTOR"}
  replacements[#replacements+1]={"МСТИТЕЛЬ","AVENGER"}
  replacements[#replacements+1]={"ПОЛОВИНА ПОЗАДИ","HALFWAY THERE"}
  replacements[#replacements+1]={"СЕНСАЦИЯ","UPSET"}
  replacements[#replacements+1]={"СМЕНА ЛИДЕРА","LEAD CHANGE"}
  replacements[#replacements+1]={"ЭЛИТА","ELITE"}
  replacements[#replacements+1]={"ПРОРЫВ","BREAKTHROUGH"}
  replacements[#replacements+1]={"ПАДЕНИЕ","RANK DROP"}
  replacements[#replacements+1]={"ТЯЖЁЛЫЙ РАУНД","TOUGH ROUND"}
  replacements[#replacements+1]={"Аркадный ИИ","Arcade AI"}
  replacements[#replacements+1]={"КАРЬЕРНЫЙ КОНТРАКТ","CAREER CONTRACT"}
  replacements[#replacements+1]={"КОНТРАКТ НЕ ВЫПОЛНЕН","CONTRACT FAILED"}
  replacements[#replacements+1]={"СЕРИЯ ПРЕРВАНА","STREAK BROKEN"}
  replacements[#replacements+1]={"ДРИФТ-МАНЁВР","DRIFT MANEUVER"}
  replacements[#replacements+1]={"TAKEDOWN","ELIMINATION"}
  replacements[#replacements+1]={"НАГРАДА","REWARD"}
  replacements[#replacements+1]={"РЕЙТИНГА","RATING"}
  replacements[#replacements+1]={"РЕЙТИНГ","RATING"}
  replacements[#replacements+1]={"ПОДИУМ","PODIUM"}
  replacements[#replacements+1]={"КОНТРАКТ","CONTRACT"}
  replacements[#replacements+1]={"ОХОТНИК НА ИГРОКА","PLAYER HUNTER"}
  replacements[#replacements+1]={"КОНТРАКТНЫЙ ОХОТНИК","CONTRACT HUNTER"}
  replacements[#replacements+1]={"ОХОТА НА ЛИДЕРА","LEADER HUNT"}
  replacements[#replacements+1]={"KILLED","KILLED"}
  replacements[#replacements+1]={"УБИЙСТВ","ELIMINATIONS"}
  replacements[#replacements+1]={"DEATHS","DEATHS"}
  replacements[#replacements+1]={"АПТЕЧКИ","MEDKITS"}
  replacements[#replacements+1]={"ОЧКИ","POINTS"}
  replacements[#replacements+1]={"УЧАСТНИК","DRIVER"}
  replacements[#replacements+1]={"ИТОГИ РАУНДА","ROUND RESULTS"}
  replacements[#replacements+1]={"САМЫЕ ЯРКИЕ МОМЕНТЫ","ROUND HIGHLIGHTS"}
  replacements[#replacements+1]={"Особых событий не зафиксировано","No notable events"}
  replacements[#replacements+1]={"РАУНД ЗАВЕРШЁН","ROUND FINISHED"}
  replacements[#replacements+1]={"АРМАГЕДДОН","ARMAGEDDON"}
  replacements[#replacements+1]={"ВАШ СЧЁТ","YOUR SCORE"}
  replacements[#replacements+1]={"МЕСТО","PLACE"}
  replacements[#replacements+1]={"ПИЛОТ","DRIVER"}
  replacements[#replacements+1]={"ШТРАФЫ","PENALTIES"}
  replacements[#replacements+1]={"ЗАЕЗДЫ","ROUNDS"}
  replacements[#replacements+1]={"КОНТРАКТЫ","CONTRACTS"}
  replacements[#replacements+1]={"СЕРИЯ","STREAK"}
  replacements[#replacements+1]={"ПЕРЕЗАПУСК","RESTART"}
  replacements[#replacements+1]={"ПОБЕДА","VICTORY"}
  replacements[#replacements+1]={"ПОБЕДИЛ","WON"}
  replacements[#replacements+1]={"ВЫИГРАЛ","WON"}
  replacements[#replacements+1]={"ПОЗИЦИЯ","POSITION"}
  replacements[#replacements+1]={"ПОЗИЦИИ","POSITIONS"}
  replacements[#replacements+1]={"ЛИЧНАЯ ВРАЖДА","PERSONAL RIVALRY"}
  replacements[#replacements+1]={"ТРИ ФРАГА","THREE ELIMINATIONS"}
  replacements[#replacements+1]={"БЕЗ ПОТЕРЬ","NO DEATHS"}
  replacements[#replacements+1]={"ПРИНУДИТЕЛЬНАЯ ОСТАНОВКА","FORCED STOP"}
  replacements[#replacements+1]={"KILLED!","KILLED!"}
  replacements[#replacements+1]={"ЗАЩИТА","PROTECTION"}
  replacements[#replacements+1]={"СЕК.","SEC."}
  replacements[#replacements+1]={"сек.","sec."}
  replacements[#replacements+1]={"%d-е место из %d","Place %d of %d"}
  replacements[#replacements+1]={"%d-го на %d-е место","from %d to %d"}
  replacements[#replacements+1]={"• НАГРАДА","• REWARD"}
  replacements[#replacements+1]={"Игроком","by the Player"}
  replacements[#replacements+1]={"Игроку","the Player"}
  replacements[#replacements+1]={"Игрока","the Player"}
  replacements[#replacements+1]={"игроком","by the player"}
  replacements[#replacements+1]={"игроку","the player"}
  replacements[#replacements+1]={"игрока","the player"}
  replacements[#replacements+1]={"Боту","the bot"}
  replacements[#replacements+1]={"боту","the bot"}
  replacements[#replacements+1]={"гонщика","driver"}
  replacements[#replacements+1]={"соперника","opponent"}
  replacements[#replacements+1]={"соперники","opponents"}
  replacements[#replacements+1]={"Игрок","Player"}
  replacements[#replacements+1]={"гонщика","driver"}
  replacements[#replacements+1]={"соперника","opponent"}
  replacements[#replacements+1]={"соперники","opponents"}
  replacements[#replacements+1]={"рейтинга","rating"}
  replacements[#replacements+1]={"Рейтинг","Rating"}
  replacements[#replacements+1]={"раунда","round"}
  replacements[#replacements+1]={"раунд","round"}
  replacements[#replacements+1]={"место","place"}
  replacements[#replacements+1]={"побед","wins"}
  replacements[#replacements+1]={"killed","eliminated"}
  replacements[#replacements+1]={"killed","eliminated"}
  replacements[#replacements+1]={"личную охоту","personal hunt"}
  replacements[#replacements+1]={"личная охота","personal hunt"}
  replacements[#replacements+1]={"последнее место","last place"}
  replacements[#replacements+1]={"позицию","position"}
  replacements[#replacements+1]={"позиции","positions"}
  replacements[#replacements+1]={"позиция","position"}
  replacements[#replacements+1]={"включено","enabled"}
  replacements[#replacements+1]={"отключено","disabled"}
  replacements[#replacements+1]={"запись","recording"}
  replacements[#replacements+1]={"трассы","track"}
  replacements[#replacements+1]={"трасса","track"}
  replacements[#replacements+1]={"линии","line"}
  replacements[#replacements+1]={"линия","line"}
  replacements[#replacements+1]={"победил","defeated"}
  replacements[#replacements+1]={"выиграл","won"}
  replacements[#replacements+1]={"вошёл","entered"}
  replacements[#replacements+1]={"занял","took"}
  replacements[#replacements+1]={"получил","earned"}
  replacements[#replacements+1]={"смерти","deaths"}
  replacements[#replacements+1]={"участников","drivers"}
  replacements[#replacements+1]={"секунд","seconds"}
  replacements[#replacements+1]={"сек.","sec."}
  -- Resolve longer Russian phrases and inflected forms before shorter fragments.
  replacements[#replacements+1]={"КОНТРАКТНЫЙ ОХОТНИК","CONTRACT HUNTER"}
  replacements[#replacements+1]={"КОНТРАКТ ВЫПОЛНЕН","CONTRACT COMPLETED"}
  replacements[#replacements+1]={"контракта","contracts"}
  replacements[#replacements+1]={"контрактов","contracts"}
  replacements[#replacements+1]={"контрактный","contract"}
  replacements[#replacements+1]={"КОНТРАКТНЫЙ","CONTRACT"}
  table.sort(replacements, function(a, b) return #a[1] > #b[1] end)
  for i=1,#replacements do
    local pattern = string.gsub(replacements[i][1], "([%(%)%.%%%+%-%*%?%[%]%^%$])", "%%%1")
    result = string.gsub(result, pattern, replacements[i][2])
  end
  result = string.gsub(result, "(%d+)%-е place of (%d+)", "Place %1 of %2")
  return result
end
-- Cache rendered UI strings: HUD draw callbacks run every frame, so translations
-- must not rebuild and execute the full replacement dictionary on every call.
local translationCache = {}
local translationCacheCount = 0
translateText = function(value)
  if type(value) ~= "string" then return value end
  -- English-only labels and numeric HUD values never need dictionary processing.
  if not string.find(value, "[\208\209]") then return value end
  local key = language .. "\0" .. value
  local cached = translationCache[key]
  if cached ~= nil then return cached end
  local result = translateTextUncached(value)
  if translationCacheCount >= 2048 then
    translationCache = {}
    translationCacheCount = 0
  end
  translationCache[key] = result
  translationCacheCount = translationCacheCount + 1
  return result
end
function Locale.get() return language end
function Locale.set(value)
  language = value == "Ru" and "Ru" or "En"
  if storage and type(storage.set) == "function" then pcall(function() storage:set(language) end) end
end
function Locale.translate(value) return translateText(value) end
local installedUIs = setmetatable({}, {__mode = "k"})
function Locale.installUI(targetUI)
  if type(targetUI) ~= "table" or installedUIs[targetUI] then return end
  local names = {"text","button","tabItem","header","dwriteDrawTextClipped","tooltip","textWrapped","smallText","colorPicker","slider","checkbox","combo","select","inputText","inputFloat","inputInt","radioButton","setTooltip","textColored","treeNode","drawTextClipped","iconButton","childWindow","beginPopup"}
  for i=1,#names do
    local name = names[i]
    local original = targetUI[name]
    if type(original) == "function" then
      targetUI[name] = function(...)
        local args = {...}
        for j=1,#args do
          if type(args[j]) == "string" then args[j] = translateText(args[j]) end
        end
        return original(unpackArgs(args))
      end
    end
  end
  installedUIs[targetUI] = true
end
function Locale.install()
  if type(ui) == "table" then Locale.installUI(ui) end
end
if ac and ac.storage then
  local ok, value = pcall(ac.storage, "RoutePilot.Language", true)
  if ok and value and type(value.get) == "function" then
    storage = value
    local readOK, saved = pcall(function() return storage:get() end)
    if readOK and (saved == "En" or saved == "Ru") then
      language = saved
    elseif readOK then
      pcall(function() storage:set("En") end)
    end
  end
end
-- New installations default to English; an existing saved choice is preserved.
if language ~= "Ru" then language = "En" end
Locale.install()
return Locale
