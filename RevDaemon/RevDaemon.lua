-- RoutePilot.lua — v0.9.37 Physics-Rate RWD Wheelspin Control
-- THE TRACE SAID IT ALL: 184 s of session, ZERO CAR_INIT/CAR= lines — the
-- cars were never adopted (the spawn gate blocked driving forever) and drove
-- on the STOCK game AI: that is where the zigzags, burnouts, wall-hunting
-- and ignoring the player came from. Fixes:
--  * INSTANT ADOPTION: every active AI car is adopted from the very first
--    update, unconditionally. Spawn teleport runs in parallel and never
--    blocks driving. Telemetry (CAR= lines) returns to the trace.
--  * UI errors are LOGGED now (were silently swallowed) — any windowMain
--    failure lands in routepilot_trace.txt as UI_ERROR.
--  * Recording and finished-route render: the complete centerline is drawn
--    continuously, including the closing segment of a loop.
--  * Map: continuous boundary polylines share exact vertices at every node
--    and at the loop seam; every route segment is drawn without gaps.
--  * Every AI car is also drawn as a labeled dot.
--  * Bounds re-record button "Запись границ" works from anywhere (denied
--    only if the player starts outside the current bounds), smooth joints.

local okLocale, Locale = pcall(require, "Core.Locale")
if not okLocale or type(Locale) ~= "table" then Locale = {get=function() return "En" end,set=function() end,install=function() end} end
local okLogger, Logger = pcall(require, "Core.logger")
if not okLogger or type(Logger) ~= "table" then Logger = nil end
local okModeManager, ModeManager = pcall(require, "Core.ModeManager")
if not okModeManager or type(ModeManager) ~= "table" or type(ModeManager.discover) ~= "function" then
  error("RoutePilot: Core.ModeManager unavailable: "..tostring(ModeManager))
end
local okUpdater, Updater = pcall(require, "Core.Updater")
if not okUpdater or type(Updater) ~= "table" or type(Updater.start) ~= "function" then Updater=nil end
local FREE_EDITION = true -- Race only; Drift and Armageddon are paid modes.
local MODE_BANNERS = ModeManager.discover("Modes")
local paidModeAssetRoot = (ac and type(ac.dirname)=="function" and ac.dirname()) or ""
if paidModeAssetRoot=="" then
  paidModeAssetRoot="Assets/PaidModes"
else
  paidModeAssetRoot=paidModeAssetRoot.."/Assets/PaidModes"
end
local function addPaidModeBanner(id,filename)
  if ModeManager.find(MODE_BANNERS,id) then return end
  MODE_BANNERS[#MODE_BANNERS+1]={
    id=id,name=id,label=string.upper(id),folder=id,
    path=paidModeAssetRoot,banner=filename,enabled=false,
    aspect=868/375,paid=true
  }
end
addPaidModeBanner("Drift","Drift.jpg")
addPaidModeBanner("Armageddon","Armageddon.jpg")
local RaceMode = ModeManager.find(MODE_BANNERS, "Race")
local DriftMode = ModeManager.find(MODE_BANNERS, "Drift")
local ArmageddonMode = ModeManager.find(MODE_BANNERS, "Armageddon")
local okDriver, Driver = pcall(function() return RaceMode and RaceMode.controller end)
if not okDriver or type(Driver) ~= "table" or type(Driver.update) ~= "function" then Driver = nil end
local okGeometry, Geometry = pcall(require, "Core.route_geometry")
if not okGeometry or type(Geometry) ~= "table" or type(Geometry.build) ~= "function" or type(Geometry.project) ~= "function" then Geometry = nil end
local okDrift, Drift = pcall(function() return DriftMode and DriftMode.controller end)
if not okDrift or type(Drift) ~= "table" or not Drift.build or not Drift.updateAll then Drift = nil end
local okArmageddon, Armageddon = pcall(function() return ArmageddonMode and ArmageddonMode.controller end)
local armageddonLoadError = nil
if not okArmageddon then
  armageddonLoadError = tostring(Armageddon)
  Armageddon = nil
elseif type(Armageddon) ~= "table" or type(Armageddon.start) ~= "function" or type(Armageddon.update) ~= "function" then
  armageddonLoadError = (ArmageddonMode and ArmageddonMode.loadError) or "Armageddon mode controller is unavailable or invalid"
  Armageddon = nil
end

local CFG = {
  LOOKAHEAD_BASE=10.0, LOOKAHEAD_SPEED=0.55, LOOKAHEAD_MIN=10.0, LOOKAHEAD_MAX=85.0,
  CURVATURE_STEER_GAIN=4.5,
  STEER_LIMIT=1.0, STEER_RATE=4.5, STEER_FILTER=0.08,
  MAX_LATERAL_ACCEL=12.0, BRAKE_ACCEL=8.5, PLAN_HORIZON=95.0,
  CURVE_MIN=0.002, GAS_GAIN=0.45, BRAKE_GAIN=0.60, MAX_GAS=1.0, MAX_BRAKE=1.0,
  SLIP_START=0.09, SLIP_FULL=0.45, SLIP_DAMP_MIN_SPEED=8.0,
  SLIP_DAMP_MIN_ANGLE=4.0*math.pi/180,
  TC_SLIP_START=0.10, TC_SLIP_FULL=0.28, TC_MAX_CUT=0.88,
  TC_RECOVERY_RATE=1.25, TC_CORNER_CUT=0.22,
  SPAWN_GAP=25.0, SPAWN_MIN_GAP=14.0, SPAWN_STABLE_TIME=0.35, SPAWN_WAIT_TIMEOUT=8.0,
  LOG_INTERVAL=1.0, MAX_ROUTE_POINTS=50000, RECORD_DISTANCE=3.0,
  LOOP_CLOSE_RADIUS=9.0, LOOP_CLOSE_MIN_LENGTH=100.0,
  BOUNDS_MIN_PASS=3.0, SAFE_RESPAWN_CLEAR=8.0,
  MAP_TOP=205.0, MAP_PAD=6.0, MAP_MIN_OFFSET=10.0,
}
local WIDTH_PRESETS = {3, 7, 11, 15}

-- Persist user-facing interface toggles and selections between sessions.
local uiPreferenceDefaults = {
  showWorldLines=false, showBounds=true, steeringDiagnostics=false, logsEnabled=false,
  logsDefaultOffApplied=false, widthPreset=2,
  boundsColorR=1.0, boundsColorG=0.015, boundsColorB=0.015, boundsGlow=6.0,
}
local uiPreferences = uiPreferenceDefaults
if ac.storage then
  local ok,value=pcall(ac.storage,uiPreferenceDefaults,"RoutePilot.UI")
  if ok and type(value)=="table" then uiPreferences=value end
end
-- Migrate the previous arrow toggle to the new boundary-visibility setting.
if uiPreferences.showBounds==nil then
  uiPreferences.showBounds=uiPreferences.showArrows~=false
end
uiPreferences.showBounds=uiPreferences.showBounds~=false
-- One-time migration: turn the general log switch off for existing 0.411 installs.
-- After this migration, the user's own choice is preserved between launches.
if uiPreferences.logsDefaultOffApplied~=true then
  uiPreferences.logsEnabled=false
  uiPreferences.logsDefaultOffApplied=true
end
uiPreferences.logsEnabled=uiPreferences.logsEnabled==true
local function preferenceNumber(key,fallback,minimum,maximum)
  local value=tonumber(uiPreferences[key])
  if not value or value~=value then value=fallback end
  if value<minimum then value=minimum elseif value>maximum then value=maximum end
  return value
end
local initialBoundsColor=rgb(
  preferenceNumber("boundsColorR",1.0,0.0,1.0),
  preferenceNumber("boundsColorG",0.015,0.0,1.0),
  preferenceNumber("boundsColorB",0.015,0.0,1.0))
local initialBoundsGlow=preferenceNumber("boundsGlow",6.0,0.0,100.0)
local initialWidthPreset=math.floor(tonumber(uiPreferences.widthPreset) or 2)
if not WIDTH_PRESETS[initialWidthPreset] then initialWidthPreset=2 end

local state = {
  enabled=true, recLine=false, recBounds=false, loopRoute=true, driftMode=false,
  followGap=8.0, widthPreset=initialWidthPreset,
  boundsColor=initialBoundsColor, boundsGlow=initialBoundsGlow,
  surfacePointCache={},
  boundsL={}, boundsR={}, recBoundsSeg=0, boundsEdit=nil,
  recordDistance=0.0, lineWidthKeys={},
  boundarySeamOffsets={}, boundarySeamRightOffsets={}, boundarySeamPending=nil,
  loopClosureOriginalBounds=nil,
  routeSeam=nil, routeMetricSeam=nil,
  showWorldLines=uiPreferences.showWorldLines==true,
  showBounds=uiPreferences.showBounds==true,
  spawnDone=false, spawnPerformed=false, spawnWait=0, spawnStable=0, spawnLastRoster="",
  spawnHints={}, nodes={}, p={}, status="Готов", logAccum=0, loaded=false,
  playerAutopilotLast=false, steeringDiagnostics=uiPreferences.steeringDiagnostics==true,
  logsEnabled=uiPreferences.logsEnabled==true, driftPathAttempted=false,
  activeTrackTag=nil, endTeleportCooldown={}, respawnReservations={},
  arrowFocusSegment=1, previewFocusSegment=nil, arrowRouteMetrics=nil, arrowProgress=nil,
  arrowCornerGroups=nil, arrowCornerGroupsMetrics=nil,
  arrowVisibleGroupKeys={},
  armageddonMode=false, selectedMode="Race", customMode=nil, customModeId=nil,
  bannerPulseTime=0, bannerScales={}, modeBannerAssetsLoaded=false,
  updateBusy=false, updateStatus="",
  tutorialStep=1, tutorialVisible=false,
}
-- Each step is a complete task with a goal, an ordered procedure and a clear result.
local TUTORIAL_STEPS_RU = {
  {
    title="Шаг 1. Запишите маршрут",
    actions={
      "Встаньте в место, где должен начинаться маршрут.",
      "Выберите ширину трассы: «1 машина», «2 машины», «3 машины» или «4 машины».",
      "Нажмите «Запись линии» и проедьте по нужному маршруту. Если вы сделаете полный круг и вернётесь в начальную точку, маршрут автоматически замкнётся."
    }
  },
  {
    title="Шаг 2. Настройте границы и маршрут",
    actions={
      "На записанной трассе можно менять ширину границ: остановитесь в нужном месте и выберите ширину трассы — «1 машина», «2 машины», «3 машины» или «4 машины».",
      "Можно сохранить, загрузить или очистить существующий маршрут.",
      "Чтобы перезаписать участок трассы, подъедьте к нужному месту и нажмите «Запись линии».",
      "Кнопка «Скрыть линии» скрывает линию ИИ и границы. Кнопка «Большие границы» показывает широкие линии границ трассы и стрелки поворотов."
    }
  },
  {
    title="Шаг 3. Выберите режим",
    actions={
      "Выберите нужный режим в окне «Режимы». Переключать режимы можно прямо во время заезда.",
      "Для каждого режима могут потребоваться машины определённого типа. Например, для режима «Дрифт» лучше подойдут специально настроенные дрифт-машины, а для режимов «Гонки» и «Армагеддон» — машины, настроенные для этих режимов."
    }
  }
}
local TUTORIAL_STEPS_EN = {
  {
    title="Step 1. Record the route",
    actions={
      "Stop at the point where the route should start.",
      "Choose the track width: “1 car”, “2 cars”, “3 cars” or “4 cars”.",
      "Click “Record racing line” and drive the desired route. If you complete a full lap and return to the starting point, the route will close automatically."
    }
  },
  {
    title="Step 2. Adjust boundaries and edit the route",
    actions={
      "You can change the boundary width along the recorded route. Stop where you want to change it, then choose the track width: “1 car”, “2 cars”, “3 cars” or “4 cars”.",
      "You can save, load or clear the existing route using “Save”, “Load” or “Clear”.",
      "To re-record a section, drive to the required point on the route and click “Record racing line”.",
      "“Hide route lines” hides the AI racing line and boundaries. “Track boundaries” displays wider boundary lines and corner arrows."
    }
  },
  {
    title="Step 3. Choose a mode",
    actions={
      "Choose the mode you want in the “Modes” window. You can switch modes while driving.",
      "Each mode may require a particular type of car. For example, cars specifically set up for drifting are best for “Drift”, while cars configured for those modes are best for “Race” and “Armageddon”."
    }
  }
}
local function readTutorialCompleted()
  if not ac.storage then return false end
  local ok,stored=pcall(ac.storage,"RP_TUTORIAL_COMPLETED",true)
  if not ok or not stored or type(stored.get)~="function" then return false end
  local readOK,value=pcall(function() return stored:get() end)
  return readOK and (value==true or value==1 or value=="1")
end
local function writeTutorialCompleted()
  if not ac.storage then return false end
  local ok,stored=pcall(ac.storage,"RP_TUTORIAL_COMPLETED",true)
  if not ok or not stored or type(stored.set)~="function" then return false end
  return pcall(function() stored:set(true) end)
end
state.tutorialVisible=not readTutorialCompleted()

local logger=nil
local function invalidateArrowCornerCache()
  state.arrowCornerGroups=nil
  state.arrowCornerGroupsMetrics=nil
  state.arrowVisibleGroupKeys={}
end
local function createLogger()
  if not state.logsEnabled or logger or not Logger or type(Logger.new)~="function" then
    return logger~=nil
  end
  local ok, result = pcall(function()
    local l=Logger.new("routepilot_trace.txt",6000)
    l:init()
    return l
  end)
  if ok then logger=result end
  return logger~=nil
end
if state.logsEnabled then createLogger() end
local function writeLog(fmt,...)
  if not state.logsEnabled or not logger or not logger.log then return end
  pcall(logger.log, logger, fmt, ...)
end
local function flushLog()
  if not state.logsEnabled or not logger or not logger.flush then return end
  pcall(logger.flush, logger)
end

local function buildModeContext()
  return {
    getSim=function() return ac.getSim() end,
    getCar=function(index) return ac.getCar(index) end,
    getRoute=function() return state.nodes end,
    getBounds=function() return state.boundsL,state.boundsR end,
    isLoop=function() return state.loopRoute end,
    setStatus=function(message) state.status=tostring(message or "") end,
    log=writeLog,
  }
end

local function stopCustomMode(reason)
  local controller=state.customMode
  if not controller then return end
  state.customMode=nil
  state.customModeId=nil
  if type(controller.stop)=="function" then
    local ok,err=pcall(controller.stop,reason or "stopped",buildModeContext())
    if not ok then writeLog("CUSTOM_MODE_STOP_ERROR err=%s",tostring(err)) end
  end
  if state.selectedMode~="Race" then state.selectedMode="Race" end
end

local function setLogsEnabled(enabled)
  enabled=enabled==true
  if state.logsEnabled==enabled then return end
  state.logsEnabled=enabled
  uiPreferences.logsEnabled=enabled
  state.logAccum=0
  if not enabled then
    -- Drop the unflushed in-memory batch as well: turning logging off must not
    -- cause delayed disk writes if the app later flushes for another reason.
    if logger then
      logger.lines={}
      logger.dirty=false
    end
    state.playerTelemetry=nil
    for _,carState in pairs(state.p) do
      carState.dynTraceTimer=nil
      carState.steerDiagTimer=nil
      carState.steerEventCooldown=nil
    end
    return
  end
  createLogger()
  writeLog("LOGGING_ENABLED source=Dev")
  flushLog()
end
local function stopDriftMode(reason)
  if not state.driftMode then return end
  state.driftMode=false
  state.selectedMode="Race"
  if Drift and type(Drift.releaseAll)=="function" then
    local releaseOK,releaseError=pcall(Drift.releaseAll)
    if not releaseOK then writeLog("DRIFT_RELEASE_ERROR err=%s",tostring(releaseError)) end
  end
  state.p={}
  state.rescueWatch={}
  state.status=reason or "Drift Mode: остановлен"
  writeLog("DRIFT_MODE_OFF reason=%s",tostring(reason or "user"))
  flushLog()
end
local function stopArmageddonMode(reason)
  if not state.armageddonMode then return end
  state.armageddonMode=false
  if Armageddon and Armageddon.stop then pcall(Armageddon.stop) end
  local selectedModule=ModeManager.find(MODE_BANNERS,state.selectedMode)
  if state.selectedMode=="Armageddon" or (selectedModule and selectedModule.aliasOf=="Armageddon") then
    state.selectedMode="Race"
  end
  state.status=reason or "Armageddon: остановлен"
  writeLog("ARMAGEDDON_MODE_OFF reason=%s",tostring(reason or "user"))
  flushLog()
end
local function invalidateDriftPath()
  if Drift and Drift.invalidateRoute then Drift.invalidateRoute() end
  state.driftPathAttempted=false
end
local function clamp(v,lo,hi) return math.max(lo,math.min(hi,v)) end
local function lerp(a,b,t) return a+(b-a)*t end
local function flatDist(a,b)
  local dx,dz=b.x-a.x,b.z-a.z; return math.sqrt(dx*dx+dz*dz)
end
local function normalize2(x,z)
  local l=math.sqrt(x*x+z*z); if l<0.00001 then return 0,1 end
  return x/l, z/l
end
local function safeNumber(v,fb)
  if type(v)~="number" then return fb or 0 end
  if v~=v or v==math.huge or v==-math.huge then return fb or 0 end
  return v
end
local function getTrackTag()
  local tid=(ac.getTrackID and ac.getTrackID()) or "track"
  local layout=(ac.getTrackLayout and ac.getTrackLayout()) or ""
  if layout~="" then return tostring(tid).."_"..tostring(layout) end
  return tostring(tid)
end
local function loopStorageKey(tag)
  return "RP_LOOP_ROUTE_"..tostring(tag or getTrackTag())
end
local function loadLoopPreference(tag)
  if not ac.storage then state.loopRoute=true; return end
  local ok,stored=pcall(ac.storage,loopStorageKey(tag),true)
  if ok and stored and type(stored.get)=="function" then
    local readOK,value=pcall(function() return stored:get() end)
    if readOK then
      state.loopRoute=not (value==false or value=="0" or value==0)
    end
  end
end
local function saveLoopPreference()
  if ac.storage then
    local ok,stored=pcall(ac.storage,loopStorageKey(state.activeTrackTag),true)
    local saved=false
    if ok and stored and type(stored.set)=="function" then
      saved=pcall(function() stored:set(state.loopRoute) end)
    end
    if not saved then
      writeLog("LOOP_PREF_SAVE_FAILED track=%s",tostring(state.activeTrackTag))
    end
  end
  writeLog("LOOP_PREF track=%s enabled=%s",tostring(state.activeTrackTag),tostring(state.loopRoute))
end
local function getLineFilePath()
  local appDir=""
  if ac.getFolder and ac.FolderID then
    appDir=ac.getFolder(ac.FolderID.ACApps) or ""
  end
  local tag=string.gsub(getTrackTag(),"[^%w_%-]","_")
  if appDir~="" then return appDir.."/lua/RevDaemon/Tracks/line_"..tag..".txt" end
  return "Tracks/line_"..tag..".txt"
end
local function getLegacyLineFilePath()
  local appDir=""
  if ac.getFolder and ac.FolderID then appDir=ac.getFolder(ac.FolderID.ACApps) or "" end
  local tag=string.gsub(getTrackTag(),"[^%w_%-]","_")
  if appDir~="" then return appDir.."/lua/RevDaemon/line_"..tag..".txt" end
  return "line_"..tag..".txt"
end
local function getBoundsFilePath()
  return string.gsub(getLineFilePath(),"%.txt$","_bounds.txt")
end
local function getLegacyBoundsFilePath()
  return string.gsub(getLegacyLineFilePath(),"%.txt$","_bounds.txt")
end
local function serializeNodes(nodes, limit)
  local out={}
  for i=1,math.min(#nodes,limit or #nodes) do
    local n=nodes[i]
    out[#out+1]=string.format("%.4f %.4f %.4f",n.x,n.y,n.z)
  end
  return table.concat(out,"\n")
end
local function parseNodes(raw)
  if type(raw)~="string" or raw=="" then return nil end
  local loaded={}
  for line in string.gmatch(raw,"[^\r\n]+") do
    local xs,ys,zs=string.match(line,"^%s*([%-0-9%.]+)%s+([%-0-9%.]+)%s+([%-0-9%.]+)%s*$")
    local x,y,z=tonumber(xs),tonumber(ys),tonumber(zs)
    if x and y and z and x==x and y==y and z==z then
      loaded[#loaded+1]=vec3(x,y,z)
    end
    if #loaded>=CFG.MAX_ROUTE_POINTS then break end
  end
  if #loaded>=2 then return loaded end
  return nil
end
local function saveBounds()
  local n=math.min(#state.nodes,state.loopClosureOriginalCount or #state.nodes)
  if n<2 then return end
  local parts={}
  for i=1,n do
    parts[#parts+1]=string.format("%.2f %.2f",
      safeNumber(state.boundsL[i],-1.5),safeNumber(state.boundsR[i],1.5))
  end
  -- Sparse edge corrections are stored alongside the existing width rows.
  -- Numeric-only legacy bounds files remain fully compatible.
  local function appendSeamRows(tag,offsets)
    for index,offset in pairs(offsets or {}) do
      if type(index)=="number" and index>=1 and index<=n and type(offset)=="table" then
        local x,z=tonumber(offset.x),tonumber(offset.z)
        if x and z then
          parts[#parts+1]=string.format("@%s %d %.5f %.5f",tag,index,x,z)
        end
      end
    end
  end
  appendSeamRows("L",state.boundarySeamOffsets)
  appendSeamRows("R",state.boundarySeamRightOffsets)
  local seam=state.routeSeam
  if seam and seam.index and seam.controls then
    local c=seam.controls
    local p0,p1,p2,p3=c.p0,c.p1,c.p2,c.p3
    if p0 and p1 and p2 and p3 then
      parts[#parts+1]=string.format(
        "@S %d %.7f %.5f %.5f %.5f %.5f %.5f %.5f %.5f %.5f %.5f %.5f %.5f %.5f %.5f %.5f %.5f",
        seam.index,seam.t or 0,
        p0.x,p0.y,p0.z,p1.x,p1.y,p1.z,p2.x,p2.y,p2.z,p3.x,p3.y,p3.z,
        seam.tx or 0,seam.tz or 1,seam.ty or 0)
    end
  end
  if io and io.open then
    local ok,f=pcall(io.open,getBoundsFilePath(),"w")
    if ok and f then
      pcall(function() f:write(table.concat(parts,"\n")) f:close() end)
      writeLog("SAVE_BOUNDS points=%d",n)
    end
  end
end
local function loadBounds()
  local n=#state.nodes
  if n<2 then return false end
  if io and io.open then
    local ok,f=pcall(io.open,getBoundsFilePath(),"r")
    if not ok or not f then ok,f=pcall(io.open,getLegacyBoundsFilePath(),"r") end
    if ok and f then
      local success,raw=pcall(function()
        local c=f:read("*all"); f:close(); return c
      end)
      if success and type(raw)=="string" and raw~="" then
        local L,R,seamL,seamR={},{},{},{}
        local routeSeam=nil
        for line in string.gmatch(raw,"[^\r\n]+") do
          local fields={}
          for token in string.gmatch(line,"%S+") do fields[#fields+1]=token end
          if fields[1]=="@S" and (#fields==17 or #fields>=18) then
            local v={}
            local valid=true
            for i=2,#fields do
              local value=tonumber(fields[i])
              if not value or value~=value or value==math.huge or value==-math.huge then
                valid=false
              end
              v[#v+1]=value
            end
            if valid and (#v==16 or #v==17) then
              routeSeam={
                index=v[1],t=v[2],
                controls={
                  p0={x=v[3],y=v[4],z=v[5]},
                  p1={x=v[6],y=v[7],z=v[8]},
                  p2={x=v[9],y=v[10],z=v[11]},
                  p3={x=v[12],y=v[13],z=v[14]},
                },
                tx=v[15],tz=v[16],ty=v[17] or 0
              }
            end
          else
            local side,index,x,z=string.match(line,"^%s*@([LR])%s+(%d+)%s+([%-0-9%.]+)%s+([%-0-9%.]+)%s*$")
            if side then
              local target=side=="L" and seamL or seamR
              target[tonumber(index)]={x=tonumber(x) or 0.0,z=tonumber(z) or 0.0}
            else
              local ls,rs=string.match(line,"^%s*([%-0-9%.]+)%s+([%-0-9%.]+)%s*$")
              if ls and rs then
                L[#L+1]=tonumber(ls) or -1.5
                R[#R+1]=tonumber(rs) or 1.5
              end
            end
          end
        end
        if #L==n then
          state.boundsL,state.boundsR=L,R
          state.routeSeam=routeSeam and routeSeam.index>=2 and
            routeSeam.index<=n and routeSeam or nil
          state.routeGeometry=nil
          state.routeMetricCount=nil
          state.routeMetricSeam=state.routeSeam
          state.boundarySeamOffsets,state.boundarySeamRightOffsets=seamL,seamR
          invalidateArrowCornerCache()
          writeLog("BOUNDS_LOADED points=%d",n)
          return true
        end
      end
    end
  end
  state.boundsL,state.boundsR={},{}
  state.routeSeam=nil
  state.routeGeometry=nil
  state.routeMetricCount=nil
  state.routeMetricSeam=nil
  state.boundarySeamOffsets,state.boundarySeamRightOffsets={},{}
  invalidateArrowCornerCache()
  local half=WIDTH_PRESETS[state.widthPreset]/2
  for i=1,n do state.boundsL[i]=-half state.boundsR[i]=half end
  writeLog("BOUNDS_DEFAULT points=%d",n)
  return false
end
-- Shared forward-facing closure connector: every mode, map and renderer use these nodes.
-- Loop closure is part of the same periodic route spline. No synthetic
-- connector or boundary correction is added at the seam.
local function closeLoopGap()
  if not state.loopRoute or #state.nodes<3 or state.loopClosureOriginalCount then return false end
  local nodes=state.nodes
  local count=#nodes
  local first,last=nodes[1],nodes[count]
  local prev,nextNode=nodes[count-1],nodes[2]
  local dx,dz=first.x-last.x,first.z-last.z
  local gap=math.sqrt(dx*dx+dz*dz)
  state.loopClosureOriginalCount=count
  if gap<0.08 then
    nodes[count]=vec3(first.x,first.y,first.z)
    state.routeGeometry=nil
    state.routeMetricCount=nil
  state.routeMetricSeam=nil
    state.endRouteMetrics=nil
    state.arrowRouteMetrics=nil; state.arrowProgress=nil
    return true
  end
  local cx,cz=dx/gap,dz/gap
  local function direction(ax,az)
    local length=math.sqrt(ax*ax+az*az)
    if length<1e-5 then return cx,cz end
    ax,az=ax/length,az/length
    if ax*cx+az*cz<0.15 then return cx,cz end
    local bx,bz=ax*0.72+cx*0.28,az*0.72+cz*0.28
    local bl=math.sqrt(bx*bx+bz*bz)
    if bl<1e-5 then return cx,cz end
    return bx/bl,bz/bl
  end
  local tx0,tz0=direction(last.x-prev.x,last.z-prev.z)
  local tx1,tz1=direction(nextNode.x-first.x,nextNode.z-first.z)
  local handle=math.min(18.0,math.max(1.0,gap*0.45))
  local m0x,m0z=tx0*handle,tz0*handle
  local m1x,m1z=tx1*handle,tz1*handle
  local steps=math.min(128,math.max(2,math.ceil(gap/1.75)))
  local left0,right0=safeNumber(state.boundsL[count],-3.5),safeNumber(state.boundsR[count],3.5)
  local left1,right1=safeNumber(state.boundsL[1],-3.5),safeNumber(state.boundsR[1],3.5)
  for step=1,steps-1 do
    local t=step/steps
    local t2,t3=t*t,t*t*t
    local h00=2*t3-3*t2+1
    local h10=t3-2*t2+t
    local h01=-2*t3+3*t2
    local h11=t3-t2
    local x=h00*last.x+h10*m0x+h01*first.x+h11*m1x
    local z=h00*last.z+h10*m0z+h01*first.z+h11*m1z
    local y=last.y+(first.y-last.y)*t
    if flatDist(nodes[#nodes],{x=x,z=z})>0.08 then
      nodes[#nodes+1]=vec3(x,y,z)
      state.boundsL[#nodes]=lerp(left0,left1,t)
      state.boundsR[#nodes]=lerp(right0,right1,t)
    end
  end
  writeLog("LOOP_CONNECTOR_BUILT source_points=%d added=%d gap=%.2f steps=%d",
    count,#nodes-count,gap,steps)
  state.routeGeometry=nil
  state.routeMetricCount=nil
  state.routeMetricSeam=nil
  state.endRouteMetrics=nil
  state.arrowRouteMetrics=nil; state.arrowProgress=nil
  state.driftPathAttempted=false
  return true
end
local function restoreLoopSource()
  local originalCount=state.loopClosureOriginalCount
  if not originalCount then return false end
  for i=#state.nodes,originalCount+1,-1 do
    state.nodes[i]=nil
    state.boundsL[i]=nil
    state.boundsR[i]=nil
  end
  state.loopClosureOriginalCount=nil
  state.routeGeometry=nil
  state.routeMetricCount=nil
  state.routeMetricSeam=nil
  state.endRouteMetrics=nil
  state.arrowRouteMetrics=nil; state.arrowProgress=nil
  state.driftPathAttempted=false
  return true
end
local finishBoundsRecording
local function saveLine()
  if state.recBounds then finishBoundsRecording() end
  if #state.nodes<2 then state.status="Недостаточно точек" return end
  if state.recLine then
    state.recLine=false
    state.loopRoute=false
    state.loopClosureOriginalCount=nil
    state.loaded=#state.nodes>=3
    saveLoopPreference()
  end
  if state.loopRoute then closeLoopGap() else restoreLoopSource() end
  local data=serializeNodes(state.nodes,state.loopClosureOriginalCount)
  local wroteFile=false
  if io and io.open then
    local ok,f=pcall(io.open,getLineFilePath(),"w")
    if ok and f then wroteFile=pcall(function() f:write(data) f:close() end) end
  end
  if ac.storage then pcall(ac.storage,"RP_LINE_DATA_"..getTrackTag(),data) end
  saveBounds()
  if wroteFile then
    state.status=string.format("Сохранено: %d точек",#state.nodes)
    writeLog("SAVE_ROUTE points=%d",#state.nodes)
  else
    state.status="Ошибка сохранения"
  end

  -- A completed/updated route is immediately active. Re-arm the one-time
  -- lineup pass so AI cars are placed on this route without pressing Load.
  state.loaded=#state.nodes>=2
  if state.loaded then
    state.spawnDone=false
    state.spawnPerformed=false
    state.spawnWait=0
    state.spawnStable=0
    state.spawnLastRoster=""
    state.spawnHints={}
    state.p={}
    writeLog("ROUTE_ACTIVATED points=%d source=save",#state.nodes)
  end
  flushLog()
end
local function loadLine()
  stopCustomMode("route reloaded")
  if state.recBounds then finishBoundsRecording() end
  stopArmageddonMode("Armageddon остановлен: маршрут перезагружен")
  stopDriftMode("Drift Mode остановлен: маршрут перезагружен")
  invalidateDriftPath()
  local loaded=nil
  if io and io.open then
    local ok,f=pcall(io.open,getLineFilePath(),"r")
    if not ok or not f then ok,f=pcall(io.open,getLegacyLineFilePath(),"r") end
    if ok and f then
      local success,raw=pcall(function()
        local c=f:read("*all"); f:close(); return c
      end)
      if success then loaded=parseNodes(raw) end
    end
  end
  if not loaded and ac.storage then
    local ok,raw=pcall(ac.storage,"RP_LINE_DATA_"..getTrackTag())
    if ok and raw then loaded=parseNodes(raw) end
  end
  if loaded then
    state.nodes=loaded; state.surfacePointCache={}; state.boundarySeamPending=nil; state.loopClosureOriginalBounds=nil; state.routeSeam=nil; state.routeMetricSeam=nil; state.loopClosureOriginalCount=nil; state.p={}; state.spawnHints={}; state.routeGeometry=nil; state.routeMetricCount=nil; state.loaded=true; state.arrowFocusSegment=1; state.previewFocusSegment=nil; state.arrowRouteMetrics=nil; state.arrowProgress=nil
    state.endRouteMetrics=nil; state.endRouteMetricCount=nil; state.endTeleportCooldown={}
    if not state.spawnPerformed then
      state.spawnDone=false; state.spawnWait=0; state.spawnStable=0; state.spawnLastRoster=""
    end
    state.status=string.format("Загружено: %d точек",#loaded)
    writeLog("LOAD_ROUTE points=%d track=%s",#loaded,getTrackTag())
    loadBounds()
    closeLoopGap()
    flushLog()
    return true
  end
  state.status="Линия не найдена"; state.loaded=false
  return false
end
local function segmentCount()
  if state.loopRoute then return #state.nodes end
  return math.max(0,#state.nodes-1)
end
local function segEnd(index)
  local count=#state.nodes
  if state.loopRoute then return state.nodes[(index%count)+1] end
  return state.nodes[index+1]
end
local function walkLine(startSeg,startT,distance)
  local segs=segmentCount()
  if segs<1 then return nil end
  local seg=startSeg; local t=startT; local remaining=distance
  for _=1,segs+2 do
    local a=state.nodes[seg]; local b=segEnd(seg)
    local length=flatDist(a,b)
    if length>=0.0001 then
      local room=length*(1-t)
      if room>=remaining then
        local nt=(length*t+remaining)/length
        return vec3(lerp(a.x,b.x,nt),lerp(a.y,b.y,nt),lerp(a.z,b.z,nt)),seg,nt
      end
      remaining=remaining-room; t=0
    end
    if state.loopRoute then seg=(seg%segs)+1
    elseif seg<segs then seg=seg+1
    else return nil end
  end
  return nil
end
local function getVertexCurvature(index)
  local nodes=state.nodes; local count=#nodes
  if count<5 then return 0 end
  local W=4
  local i0,i1,i2=index-W,index,index+W
  if state.loopRoute then
    i0=((i0-1)%count)+1; i1=((i1-1)%count)+1; i2=((i2-1)%count)+1
  else
    if i0<1 or i2>count then return 0 end
  end
  local a,b,c=nodes[i0],nodes[i1],nodes[i2]
  local v1x,v1z=b.x-a.x,b.z-a.z
  local v2x,v2z=c.x-b.x,c.z-b.z
  local l1=math.sqrt(v1x*v1x+v1z*v1z)
  local l2=math.sqrt(v2x*v2x+v2z*v2z)
  if l1<0.5 or l2<0.5 then return 0 end
  local dot=clamp((v1x*v2x+v1z*v2z)/(l1*l2),-1,1)
  local angle=math.acos(dot)
  if angle<0.02 then return 0 end
  return angle/math.max(0.1,(l1+l2)*0.5)
end
local function findNearestSeg(pos,hintSeg,allowGlobal,heading,directionAware,searchBack,searchAhead)
  local nodes=state.nodes; local segs=segmentCount()
  if segs<1 then return 1,0,0 end
  local px,pz=pos.x,pos.z
  local base=clamp(hintSeg or 1,1,segs)
  local bestSeg,bestT=base,0
  local bestDist,bestScore=math.huge,math.huge
  local hx,hz=nil,nil
  if heading and type(heading.x)=="number" and type(heading.z)=="number" then
    hx,hz=normalize2(heading.x,heading.z)
  end
  local function check(index)
    local a=nodes[index]; local b=segEnd(index)
    local vx,vz=b.x-a.x,b.z-a.z
    local lenSq=vx*vx+vz*vz
    if lenSq<0.00001 then return end
    local t=clamp(((px-a.x)*vx+(pz-a.z)*vz)/lenSq,0,1)
    local cx,cz=a.x+vx*t,a.z+vz*t
    local dx,dz=px-cx,pz-cz
    local dSq=dx*dx+dz*dz
    local score=dSq
    if hx then
      local tx,tz=normalize2(vx,vz)
      local alignment=hx*tx+hz*tz
      if directionAware then alignment=math.max(0.0,alignment)
      else alignment=math.abs(alignment) end
      score=score+12*(1-alignment)
    end
    if score<bestScore then
      bestScore=score; bestDist=dSq; bestSeg=index; bestT=t
    end
  end
  local defaultBack=directionAware and 12 or 5
  local defaultAhead=directionAware and 48
    or math.max(20,math.floor(segs*0.25))
  local back=math.min(math.max(0,math.floor(searchBack or defaultBack)),segs-1)
  local ahead=math.min(math.max(0,math.floor(searchAhead or defaultAhead)),segs-1)
  for offset=-back,ahead do
    local idx
    if state.loopRoute then
      idx=((base-1+offset)%segs)+1
    else
      idx=base+offset
      if idx>=1 and idx<=segs then check(idx) end
      idx=nil
    end
    if idx then check(idx) end
  end
  -- A new car gets one global acquisition, biased toward the segment whose
  -- direction best matches its current heading. Locked cars never jump to a
  -- distant, topologically unrelated branch.
  if allowGlobal == true or (allowGlobal ~= false and bestDist>15*15) then
    for i=1,segs do check(i) end
  end
  return bestSeg,bestT,math.sqrt(bestDist)
end
local function findResumeSegment(pos,hintSeg,heading)
  local segs=segmentCount()
  if segs<1 then return 1,0,0 end
  local hx,hz=nil,nil
  if heading and type(heading.x)=="number" and type(heading.z)=="number" then
    hx,hz=normalize2(heading.x,heading.z)
  end
  local base=clamp(hintSeg or 1,1,segs)
  local bestSeg,bestT=base,0.0
  local bestDistance,bestScore=math.huge,math.huge
  local function check(index)
    local a=state.nodes[index]
    local b=segEnd(index)
    if not a or not b then return end
    local vx,vz=b.x-a.x,b.z-a.z
    local lenSq=vx*vx+vz*vz
    if lenSq<0.00001 then return end
    local t=clamp(((pos.x-a.x)*vx+(pos.z-a.z)*vz)/lenSq,0.0,1.0)
    local dx=pos.x-(a.x+vx*t)
    local dz=pos.z-(a.z+vz*t)
    local distanceSq=dx*dx+dz*dz
    local alignment=1.0
    if hx then
      local tx,tz=normalize2(vx,vz)
      alignment=math.max(0.0,hx*tx+hz*tz)
    end
    local indexDelta=math.abs(index-base)
    if state.loopRoute then indexDelta=math.min(indexDelta,segs-indexDelta) end
    -- At crossings and parallel sections, prefer the branch matching the
    -- car's forward direction; use the last acquired segment only as a tie-break.
    local score=distanceSq+64.0*(1.0-alignment)*(1.0-alignment)
      +math.min(indexDelta,100)*0.015
    if score<bestScore then
      bestScore=score
      bestDistance=math.sqrt(distanceSq)
      bestSeg=index
      bestT=t
    end
  end
  for index=1,segs do check(index) end
  return bestSeg,bestT,bestDistance
end
local function lateralOf(pos,seg)
  local a=state.nodes[seg]; local b=segEnd(seg)
  local lx,lz=normalize2(b.x-a.x,b.z-a.z)
  return (pos.x-a.x)*-lz+(pos.z-a.z)*lx
end
local function boundsAt(index)
  local n=#state.nodes
  if n<1 then return -1.5,1.5 end
  local i=index
  if state.loopRoute then i=((i-1)%n)+1
  elseif i<1 or i>n then i=clamp(i,1,n) end
  return safeNumber(state.boundsL[i],-1.5),safeNumber(state.boundsR[i],1.5)
end
local trackSurfacePoint
local function getRouteGeometry()
  if not Geometry or #state.nodes<2 then return nil end
  if state.routeGeometry and state.routeMetricCount==#state.nodes and
      state.routeMetricLoop==state.loopRoute and
      state.routeMetricSeam==state.routeSeam then
    return state.routeGeometry
  end
  state.routeGeometry=Geometry.build(state.nodes,state.loopRoute,8,state.routeSeam)
  state.routeLength=state.routeGeometry and state.routeGeometry.total or 0
  state.routeMetricCount=#state.nodes
  state.routeMetricLoop=state.loopRoute
  state.routeMetricSeam=state.routeSeam
  return state.routeGeometry
end
local function routeSampleIndices(route,maxSegments)
  local samples=route and route.samples
  if not samples or #samples<2 then return {} end
  local selected={}
  local stride=math.max(1,math.ceil((#samples-1)/math.max(1,maxSegments or 4000)))
  for i=1,#samples,stride do selected[i]=true end
  selected[#samples]=true
  local function includeSegment(segment)
    local lo,hi=1,#samples+1
    while lo<hi do
      local mid=math.floor((lo+hi)*0.5)
      if mid<=#samples and samples[mid].seg<segment then lo=mid+1
      else hi=mid end
    end
    local index=lo
    while index<=#samples and samples[index].seg==segment do
      selected[index]=true
      index=index+1
    end
  end
  local count=route.nodeCount or #state.nodes
  local seamIndex=route.seamIndex or 0
  if seamIndex>=2 then
    for segment=math.max(1,seamIndex-1),math.min(count,seamIndex+4) do
      includeSegment(segment)
    end
  end
  if state.loopRoute then
    for segment=1,math.min(4,count) do includeSegment(segment) end
    for segment=math.max(1,count-4),count do includeSegment(segment) end
  end
  local indices={}
  for index in pairs(selected) do indices[#indices+1]=index end
  table.sort(indices)
  return indices
end
local function carAheadFull(carIndex,car,lateralWidth)
  local fx,fz=normalize2(car.look.x,car.look.z)
  local sim=ac.getSim()
  if not sim then return nil,nil,nil end
  local bestGap,bestSpeed,bestIndex=nil,nil,nil
  for i=0,sim.carsCount-1 do
    if i~=carIndex then
      local other=ac.getCar(i)
      if other and other.isActive then
        local dx=other.position.x-car.position.x
        local dz=other.position.z-car.position.z
        local forward=dx*fx+dz*fz
        if forward>0 and forward<90 then
          local lateral=math.abs(dx*fz-dz*fx)
          if lateral<=(lateralWidth or 5.0) then
            if not bestGap or forward<bestGap then
              bestGap=forward
              bestSpeed=math.max(0,safeNumber(other.speedMs))
              bestIndex=i
            end
          end
        end
      end
    end
  end
  return bestGap,bestSpeed,bestIndex
end
local function recordSecondTelemetry(sim)
  if not state.logsEnabled then return end
  local any=false
  for i=0,sim.carsCount-1 do
    local car=ac.getCar(i)
    local p=state.p[i]
    if car and car.isActive and car.isAIControlled and p then
      if Driver and Driver.telemetryLine then writeLog(Driver.telemetryLine(i,car,p)) end
      any=true
    end
  end

  local player=ac.getCar(0)
  local playerTelemetry=state.playerTelemetry
  if not state.p[0] and #state.nodes>=2 and not state.recLine and
     player and player.isActive and playerTelemetry and Driver and Driver.telemetryLine then
    writeLog(Driver.telemetryLine(0,player,playerTelemetry))
    any=true
  end

  if not any and logger and logger.heartbeat then
    pcall(logger.heartbeat,logger,"nodes="..tostring(#state.nodes).." ai=0 player=0")
  end
  flushLog()
end
local function buildSpawnRouteMetrics()
  local count=#state.nodes
  if count<2 then return nil end
  local segs=segmentCount()
  local segments={}
  local totalLength=0
  for i=1,segs do
    local a=state.nodes[i]; local b=segEnd(i)
    local length=flatDist(a,b)
    if length>0.05 then
      segments[#segments+1]={a=a,b=b,start=totalLength,length=length,index=i}
      totalLength=totalLength+length
    end
  end
  if #segments<2 or totalLength<CFG.SPAWN_MIN_GAP*2 then return nil end
  return {segments=segments,length=totalLength,loop=state.loopRoute}
end
local function findRouteDistanceAtPosition(position,metrics,heading)
  local bestScore,bestDistSq,bestRoute=math.huge,math.huge,0
  local hx,hz=nil,nil
  if heading then hx,hz=normalize2(heading.x,heading.z) end
  for i=1,#metrics.segments do
    local seg=metrics.segments[i]
    local a,b=seg.a,seg.b
    local vx,vz=b.x-a.x,b.z-a.z
    local lenSq=vx*vx+vz*vz
    if lenSq>0.0001 then
      local t=clamp(((position.x-a.x)*vx+(position.z-a.z)*vz)/lenSq,0,1)
      local px,pz=a.x+vx*t,a.z+vz*t
      local dx,dz=position.x-px,position.z-pz
      local dSq=dx*dx+dz*dz
      local score=dSq
      if hx then
        local inv=1/math.sqrt(lenSq)
        local alignment=hx*vx*inv+hz*vz*inv
        score=score+100*(1-alignment)*(1-alignment)
      end
      if score<bestScore then
        bestScore=score; bestDistSq=dSq; bestRoute=seg.start+seg.length*t
      end
    end
  end
  return bestRoute,math.sqrt(bestDistSq)
end
local function sampleSpawnRoute(metrics,distance)
  if metrics.loop then distance=distance%metrics.length
  else distance=clamp(distance,0,metrics.length) end
  for i=1,#metrics.segments do
    local seg=metrics.segments[i]
    if distance<=seg.start+seg.length or i==#metrics.segments then
      local t=clamp((distance-seg.start)/seg.length,0,1)
      local a,b=seg.a,seg.b
      local position=vec3(lerp(a.x,b.x,t),lerp(a.y,b.y,t),lerp(a.z,b.z,t))
      local direction=vec3(b.x-a.x,b.y-a.y,b.z-a.z)
      if direction:length()<0.0001 then return nil,nil end
      direction:normalize()
      return position,direction,seg.index,t
    end
  end
  return nil,nil,nil,nil
end
local function vehicleHalfLength(car)
  return math.max(1.5,safeNumber(car and car.aabbSize and car.aabbSize.z,4.5)*0.5)
end
local function updateRespawnReservations(dt)
  local reservations=state.respawnReservations
  if type(reservations)~="table" then
    state.respawnReservations={}
    return
  end
  for index,reservation in pairs(reservations) do
    reservation.remaining=math.max(0,safeNumber(reservation.remaining)-dt)
    if reservation.remaining<=0 then reservations[index]=nil end
  end
end
local function reserveRespawnSpot(carIndex,car,pos)
  state.respawnReservations=state.respawnReservations or {}
  state.respawnReservations[carIndex]={
    x=pos.x,z=pos.z,halfLength=vehicleHalfLength(car),remaining=2.0
  }
end
local function spotIsClear(pos, exceptIndex)
  local target=ac.getCar(exceptIndex)
  local targetHalf=vehicleHalfLength(target)
  local sim=ac.getSim()
  if sim then
    for i=0,sim.carsCount-1 do
      if i~=exceptIndex then
        local other=ac.getCar(i)
        if other and other.isActive and other.position then
          local dx=other.position.x-pos.x
          local dz=other.position.z-pos.z
          local clearance=math.max(CFG.SAFE_RESPAWN_CLEAR,
            targetHalf+vehicleHalfLength(other)+2.0)
          if dx*dx+dz*dz < clearance*clearance then return false end
        end
      end
    end
  end
  -- Hold a short reservation after the physics call, until the updated car
  -- position is visible to the next rescue request.
  for index,reservation in pairs(state.respawnReservations or {}) do
    if index~=exceptIndex and safeNumber(reservation.remaining)>0 then
      local dx=reservation.x-pos.x
      local dz=reservation.z-pos.z
      local clearance=math.max(CFG.SAFE_RESPAWN_CLEAR,
        targetHalf+safeNumber(reservation.halfLength,2.25)+2.0)
      if dx*dx+dz*dz < clearance*clearance then return false end
    end
  end
  return true
end
-- On an open route, reaching the final segment wraps the AI to a clear
-- point near the beginning, preserving the recorded forward direction.
-- This is shared by normal driving and Drift Mode.
local function tryEndTeleport(sim,dt)
  if state.armageddonMode or state.loopRoute or not state.loaded or #state.nodes<2 or
     type(physics)~="table" or type(physics.setAICarPosition)~="function" then return end
  state.endTeleportCooldown=state.endTeleportCooldown or {}
  local metrics=state.endRouteMetrics
  if not metrics or state.endRouteMetricCount~=#state.nodes or
     state.endRouteMetricLoop~=state.loopRoute then
    metrics=buildSpawnRouteMetrics()
    state.endRouteMetrics=metrics
    state.endRouteMetricCount=#state.nodes
    state.endRouteMetricLoop=state.loopRoute
  end
  if not metrics or metrics.loop or metrics.length<25 then return end
  local last=state.nodes[#state.nodes]
  local before=state.nodes[#state.nodes-1]
  local tx,tz=normalize2(last.x-before.x,last.z-before.z)
  for carIndex=0,sim.carsCount-1 do
    local car=ac.getCar(carIndex)
    if car and car.isActive and car.isAIControlled then
      local cooldown=math.max(0,(state.endTeleportCooldown[carIndex] or 0)-dt)
      state.endTeleportCooldown[carIndex]=cooldown
      if cooldown<=0 then
        local vx,vz=last.x-before.x,last.z-before.z
        local lenSq=vx*vx+vz*vz
        local t=0
        if lenSq>0.0001 then
          t=clamp(((car.position.x-before.x)*vx+(car.position.z-before.z)*vz)/lenSq,0,1)
        end
        local px,pz=before.x+vx*t,before.z+vz*t
        local dx,dz=car.position.x-px,car.position.z-pz
        local endDistance=math.sqrt(dx*dx+dz*dz)
        local hx,hz=normalize2(car.look.x,car.look.z)
        local heading=hx*tx+hz*tz
        if t>=0.88 and endDistance<=8.0 and heading>=0.15 then
          local moved=false
          for routeDistance=12,96,6 do
            local position,direction,routeSegment,routeParameter=sampleSpawnRoute(metrics,routeDistance)
            if position and direction and routeSegment and routeParameter and
                spotIsClear(position,carIndex) then
              local safePos=vec3(position.x,position.y+0.15,position.z)
              local ok,result=pcall(physics.setAICarPosition,carIndex,safePos,
                vec3(-direction.x,0,-direction.z))
              if ok and result~=false then
                -- Seed the next controller update at the exact destination.
                -- Clearing only Driver state is insufficient in Drift Mode,
                -- which keeps an independent private progress reference.
                if state.driftMode and Drift and Drift.seedCarProgress then
                  Drift.seedCarProgress(carIndex,routeSegment,routeParameter)
                else
                  state.spawnHints=state.spawnHints or {}
                  state.spawnHints[carIndex]={segment=routeSegment,parameter=routeParameter}
                end
                state.p[carIndex]=nil
                state.endTeleportCooldown[carIndex]=3.0
                state.rescueWatch=state.rescueWatch or {}
                state.rescueWatch[carIndex]={cooldown=2.0}
                writeLog("END_WRAP_TELEPORT id=%d route_distance=%.1f direction=RECORDED_FORWARD pos=(%.2f,%.2f,%.2f)",
                  carIndex,routeDistance,safePos.x,safePos.y,safePos.z)
                moved=true
                break
              end
            end
          end
          if not moved then state.endTeleportCooldown[carIndex]=0.5 end
        end
      end
    end
  end
end
-- Spawn teleport runs when the roster is stable; it NEVER blocks driving.
local function trySpawnTeleport(sim,dt)
  if state.spawnDone then return end
  if not state.loaded or state.recLine or #state.nodes<2 then return end
  state.spawnWait=state.spawnWait+dt
  local aiCars={}
  for i=1,sim.carsCount-1 do
    local car=ac.getCar(i)
    if car and car.isActive and car.isAIControlled then aiCars[#aiCars+1]=i end
  end
  local roster=table.concat(aiCars,",")
  if #aiCars==0 then
    -- AI may be added after the route has been recorded. Keep waiting instead
    -- of permanently completing the lineup before any cars are available.
    state.spawnStable=0
    state.spawnLastRoster=""
    return
  end
  if roster~=state.spawnLastRoster then
    state.spawnLastRoster=roster
    state.spawnStable=0
    return
  end
  state.spawnStable=state.spawnStable+dt
  if state.spawnStable<CFG.SPAWN_STABLE_TIME then return end
  -- teleport (in parallel with driving; adopted cars keep their personality)
  if type(physics)~="table" or type(physics.setAICarPosition)~="function" then
    state.spawnDone=true; return
  end
  local metrics=buildSpawnRouteMetrics()
  if not metrics then state.spawnDone=true; return end
  local count=#aiCars
  local gap=math.min(CFG.SPAWN_GAP,metrics.length/(count+1))
  if gap<CFG.SPAWN_MIN_GAP then state.spawnDone=true; return end
  local startDistance=0
  if metrics.loop then
    local player=ac.getCar(0)
    if player then
      local routeDistance,routeError=findRouteDistanceAtPosition(
        player.position,metrics,player.look)
      startDistance=routeDistance+gap
      writeLog("SPAWN_REFERENCE route=%.1f error=%.2f heading=(%.3f,%.3f)",
        routeDistance,routeError,player.look.x,player.look.z)
    else startDistance=gap end
  end
  local moved,failed=0,0
  for order=1,count do
    local carIndex=aiCars[order]
    local position,direction,routeSegment,routeParameter=
      sampleSpawnRoute(metrics,startDistance+(order-1)*gap)
    if position and direction then
      -- Keep the previously user-verified orientation. The SDK documents
      -- an explicit direction vector but does not define its sign convention.
      local ok,result=pcall(physics.setAICarPosition,carIndex,
        position,vec3(-direction.x,-direction.y,-direction.z))
      if ok and result~=false then
        moved=moved+1
        state.p[carIndex]=nil
        if state.driftMode and Drift and Drift.seedCarProgress then
          -- Drift owns a separate route-progress state; seed it at the exact
          -- spawn segment instead of leaving the Race-only spawn hint unused.
          Drift.seedCarProgress(carIndex,routeSegment,routeParameter)
        else
          state.spawnHints[carIndex]={segment=routeSegment,parameter=routeParameter}
        end
        writeLog("SPAWN_CAR id=%d pos=(%.2f,%.2f,%.2f) dir=(%.3f,%.3f) route_seg=%d route_t=%.3f",
          carIndex,position.x,position.y,position.z,direction.x,direction.z,
          routeSegment,routeParameter)
      else failed=failed+1 end
    else failed=failed+1 end
  end
  state.spawnDone=true
  writeLog("SPAWN_FINISH moved=%d failed=%d gap=%.2f",moved,failed,gap)
  flushLog()
end
local function walkLineSigned(startSeg,startT,distance,sign)
  local segs=segmentCount()
  if segs<1 then return nil end
  local seg=startSeg
  local t=startT
  local remaining=distance
  for _=1,segs+2 do
    local a=state.nodes[seg]
    local b=segEnd(seg)
    local length=flatDist(a,b)
    if length>=0.0001 then
      local room=sign>=0 and length*(1-t) or length*t
      if room>=remaining then
        local nt=(length*t+sign*remaining)/length
        return vec3(lerp(a.x,b.x,nt),lerp(a.y,b.y,nt),lerp(a.z,b.z,nt)),seg,nt
      end
      remaining=remaining-room
      if sign>=0 then
        if state.loopRoute then seg=(seg%segs)+1
        elseif seg<segs then seg=seg+1 else return nil end
        t=0
      else
        if state.loopRoute then seg=((seg-2)%segs)+1
        elseif seg>1 then seg=seg-1 else return nil end
        t=1
      end
    else
      if sign>=0 then
        if state.loopRoute then seg=(seg%segs)+1
        elseif seg<segs then seg=seg+1 else return nil end
        t=0
      else
        if state.loopRoute then seg=((seg-2)%segs)+1
        elseif seg>1 then seg=seg-1 else return nil end
        t=1
      end
    end
  end
  return nil
end
local function teleportHome(carIndex,car,driftSeg,driftT)
  if type(physics)~="table" or type(physics.setAICarPosition)~="function" then
    writeLog("RESCUE_FAILED id=%d reason=no_teleport_api",carIndex)
    return false
  end
  if #state.nodes<2 or not car or not car.position then return false end

  -- Recovery direction is fixed by the recorded line order, never by
  -- the vehicle's current heading or velocity after a spin/collision.
  -- Reuse the car's last route segment to disambiguate nearby track branches.
  local seg,t,routeError
  if driftSeg and driftT and driftSeg>=1 and driftSeg<=#state.nodes then
    -- Drift controller owns its own progress state; use its last valid
    -- recorded-route segment instead of the normal Driver state (which is
    -- intentionally empty while Drift Mode is active).
    seg,t,routeError=driftSeg,clamp(driftT,0,1),0
  else
    local driverState=state.p and state.p[carIndex]
    local hintSeg=driverState and driverState.segIdx or 1
    local allowGlobal=not (driverState and driverState.routeLocked and driverState.segIdx)
    seg,t,routeError=findNearestSeg(car.position,hintSeg,allowGlobal,nil)
    if not allowGlobal and routeError>15.0 then
      seg,t,routeError=findNearestSeg(car.position,hintSeg,true,nil)
    end
  end
  local sign=1
  if routeError>250 then
    writeLog("RESCUE_FAILED id=%d reason=route_too_far error=%.1f",carIndex,routeError)
    return false
  end

  -- Never search backward along the recorded line. Candidate points are
  -- sampled strictly in increasing route-node order, beyond the obstruction.
  for distance=20,320,10 do
    local pos,sampleSeg,sampleT=walkLineSigned(seg,t,distance,sign)
    if pos then
      local nextPos=walkLineSigned(sampleSeg,sampleT,3.0,sign)
      if nextPos then
        local dx,dz=normalize2(nextPos.x-pos.x,nextPos.z-pos.z)
        local safePos=vec3(pos.x,pos.y+0.15,pos.z)
        if spotIsClear(safePos,carIndex) then
          local ok,result=pcall(physics.setAICarPosition,carIndex,
            safePos,vec3(-dx,0,-dz))
          if ok and result~=false then
            -- Preserve the exact forward route location through reacquisition.
            reserveRespawnSpot(carIndex,car,safePos)
            if state.driftMode and Drift and Drift.seedCarProgress then
              Drift.seedCarProgress(carIndex,sampleSeg,sampleT)
            else
              state.spawnHints=state.spawnHints or {}
              state.spawnHints[carIndex]={segment=sampleSeg,parameter=sampleT}
            end
            state.p[carIndex]=nil
            state.rescueWatch=state.rescueWatch or {}
            state.rescueWatch[carIndex]={cooldown=3.0}
            writeLog("RESCUE_FORWARD id=%d distance=%.1f route_error=%.1f direction=RECORDED_LINE_FORWARD sign=%d pos=(%.2f,%.2f,%.2f)",
              carIndex,distance,routeError,sign,safePos.x,safePos.y,safePos.z)
            flushLog()
            return true
          end
          writeLog("RESCUE_FORWARD_FAILED id=%d distance=%.1f error=%s",
            carIndex,distance,tostring(result))
        end
      end
    end
  end
  writeLog("RESCUE_FAILED id=%d reason=no_clear_forward_point route_error=%.1f",
    carIndex,routeError)
  flushLog()
  return false
end

local function updateRescueWatchdog(carIndex,car,dt,driftRecovery)
  if not car or not car.isActive or not car.isAIControlled then
    if state.rescueWatch then state.rescueWatch[carIndex]=nil end
    return false
  end
  state.rescueWatch=state.rescueWatch or {}
  local w=state.rescueWatch[carIndex]
  if not w then
    w={rolloverT=0,gasStallT=0,lastPosition=vec3(car.position.x,car.position.y,car.position.z),progressPositionX=car.position.x,progressPositionZ=car.position.z,progressCheckT=0,cooldown=0}
    state.rescueWatch[carIndex]=w
  end
  w.cooldown=math.max(0,(w.cooldown or 0)-dt)
  if w.cooldown>0 then
    w.lastPosition=vec3(car.position.x,car.position.y,car.position.z)
    w.gasStallT=0
    w.rolloverT=0
    return false
  end

  local upY=car.up and safeNumber(car.up.y,1) or 1
  if upY<0.55 then w.rolloverT=w.rolloverT+dt else w.rolloverT=0 end

  local speed=math.abs(safeNumber(car.speedMs))
  local p=state.p and state.p[carIndex]
  w.progressCheckT=safeNumber(w.progressCheckT)+dt
  if w.progressCheckT>=1.0 then
    local px=car.position.x-safeNumber(w.progressPositionX,car.position.x)
    local pz=car.position.z-safeNumber(w.progressPositionZ,car.position.z)
    local progress=math.sqrt(px*px+pz*pz)
    -- Any sustained stationary state is treated as a blockage, including
    -- a car pinned against traffic or an obstacle. Keep the existing timeout.
    if speed<1.5 and progress<0.5 then
      w.gasStallT=w.gasStallT+w.progressCheckT
    else
      w.gasStallT=0
    end
    w.progressPositionX=car.position.x
    w.progressPositionZ=car.position.z
    w.progressCheckT=0
  end
  w.lastPosition=vec3(car.position.x,car.position.y,car.position.z)

  local offTrackT=math.max(safeNumber(p and p.offTrackT),
    safeNumber(driftRecovery and driftRecovery.offTrackTime))
  local reason=nil
  if w.rolloverT>=10.0 then reason="rollover_10s"
  elseif offTrackT>=10.0 then reason="offtrack_10s"
  elseif w.gasStallT>=10.0 then reason="gas_no_progress_10s" end
  w.retryT=math.max(0,safeNumber(w.retryT)-dt)
  if reason and w.retryT<=0 then
    local rescued=teleportHome(carIndex,car,
      driftRecovery and driftRecovery.segment,
      driftRecovery and driftRecovery.parameter)
    writeLog("RESCUE_WATCHDOG id=%d reason=%s success=%s rollover=%.1f offtrack=%.1f gas_stall=%.1f speed=%.2f gas=%.2f",
      carIndex,reason,tostring(rescued),w.rolloverT,offTrackT,w.gasStallT,speed,gas)
    if rescued then
      state.rescueWatch[carIndex]={cooldown=3.0}
      return true
    end
    -- Keep the fault timers, but retry the forward-point scan only every two seconds.
    w.retryT=2.0
  end
  return false
end
local WIDTH_BLEND_DISTANCE = 4.0
local function buildBoundsMetrics()
  local n=#state.nodes
  local cumulative={}
  local total=0.0
  for i=1,n do
    cumulative[i]=total
    local nextIndex=i<n and i+1 or (state.loopRoute and 1 or nil)
    if nextIndex then total=total+flatDist(state.nodes[i],state.nodes[nextIndex]) end
  end
  return {cumulative=cumulative,total=total,count=n,loop=state.loopRoute}
end
local function routeDistanceAt(seg,t,metrics)
  if not metrics or metrics.count<2 then return 0.0 end
  seg=clamp(seg,1,metrics.loop and metrics.count or metrics.count-1)
  return (metrics.cumulative[seg] or 0.0)+flatDist(state.nodes[seg],segEnd(seg))*clamp(t or 0.0,0.0,1.0)
end
local function smoothWidthBlend(value,center,radius)
  radius=math.max(0.25,radius or WIDTH_BLEND_DISTANCE)
  local t=clamp((value-(center-radius))/(radius*2.0),0.0,1.0)
  return t*t*(3.0-2.0*t)
end
local function widthFromKeys(distance,keys)
  if not keys or #keys==0 then return WIDTH_PRESETS[state.widthPreset] end
  local width=keys[1].width
  local previous=keys[1]
  for i=2,#keys do
    local key=keys[i]
    local radius=math.min(WIDTH_BLEND_DISTANCE,
      math.max(0.5,(key.s-previous.s)*0.45))
    width=lerp(width,key.width,smoothWidthBlend(distance,key.s,radius))
    previous=key
  end
  return width
end
local function applyRecordedLineWidths()
  local distance=0.0
  local firstEditable=clamp(state.recordingStartNode or 1,1,math.max(1,#state.nodes))
  local lateralBias=safeNumber(state.resumeBoundaryBias,0.0)
  for i=1,#state.nodes do
    if i>1 then distance=distance+flatDist(state.nodes[i-1],state.nodes[i]) end
    if i>=firstEditable then
      local width=widthFromKeys(distance,state.lineWidthKeys)
      state.boundsL[i],state.boundsR[i]=lateralBias-width*0.5,lateralBias+width*0.5
    end
  end
  invalidateArrowCornerCache()
end
local function editNodeDistance(edit,index)
  local distance=edit.metrics.cumulative[index] or 0.0
  if edit.metrics.loop then
    local total=edit.metrics.total
    while distance-edit.startS>total*0.5 do distance=distance-total end
    while distance-edit.startS< -total*0.5 do distance=distance+total end
  end
  return distance
end
local function applyBoundsEditNode(edit,index,finalize)
  local baseL,baseR=edit.baseL[index] or -3.5,edit.baseR[index] or 3.5
  local distance=editNodeDistance(edit,index)
  local first=edit.keys[1]
  local radius=edit.blendDistance or WIDTH_BLEND_DISTANCE
  local initialBlend=smoothWidthBlend(distance,edit.startS,radius)
  local left=lerp(baseL,-first.width*0.5,initialBlend)
  local right=lerp(baseR,first.width*0.5,initialBlend)
  local previousKey=first
  for keyIndex=2,#edit.keys do
    local key=edit.keys[keyIndex]
    local keyRadius=math.min(radius,math.max(0.5,(key.s-previousKey.s)*0.45))
    local t=smoothWidthBlend(distance,key.s,keyRadius)
    left=lerp(left,-key.width*0.5,t)
    right=lerp(right,key.width*0.5,t)
    previousKey=key
  end
  if finalize then
    local endBlend=smoothWidthBlend(distance,edit.endS,radius)
    left=lerp(left,baseL,endBlend)
    right=lerp(right,baseR,endBlend)
  end
  state.boundsL[index],state.boundsR[index]=left,right
  invalidateArrowCornerCache()
end
local function applyBoundsEditRange(edit,seg,finalize)
  local n=#state.nodes
  if n==0 then return end
  if finalize then
    for i=1,n do applyBoundsEditNode(edit,i,true) end
    return
  end
  for offset=-5,5 do
    local index=seg+offset
    if edit.metrics.loop then index=((index-1)%n)+1 end
    if index>=1 and index<=n then applyBoundsEditNode(edit,index,false) end
  end
end
local function addWidthKey(keys,distance,width)
  local last=keys[#keys]
  if last and math.abs(last.s-distance)<2.0 then last.s,last.width=distance,width
  elseif not last or math.abs(last.width-width)>0.01 then keys[#keys+1]={s=distance,width=width} end
end
finishBoundsRecording = function()
  local edit=state.boundsEdit
  if not edit then state.recBounds=false; return end
  edit.endS=math.max(edit.startS,edit.currentS)
  edit.blendDistance=math.min(WIDTH_BLEND_DISTANCE,
    math.max(0.5,(edit.endS-edit.startS)*0.25))
  applyBoundsEditRange(edit,1,true)
  state.recBounds=false
  state.boundsEdit=nil
  state.recBoundsSeg=0
  invalidateDriftPath()
  saveBounds()
  state.status="Границы записаны и сохранены"
  writeLog("BOUNDS_REC_STOP start=%.1f end=%.1f keys=%d auto_saved=true",edit.startS,edit.endS,#edit.keys)
  flushLog()
end

local function addPoint(pos)
  if #state.nodes>=CFG.MAX_ROUTE_POINTS then state.recLine=false; state.status="Достигнут лимит точек"; return end
  local distance=0.0
  if #state.nodes>0 then
    distance=flatDist(state.nodes[#state.nodes],pos)
    local first=state.nodes[1]
    local gap=flatDist(first,pos)
    if #state.nodes>=math.floor(CFG.LOOP_CLOSE_MIN_LENGTH/CFG.RECORD_DISTANCE)
        and state.recordDistance>=CFG.LOOP_CLOSE_MIN_LENGTH
        and gap<=CFG.LOOP_CLOSE_RADIUS then
      if distance>=0.25 then
        state.nodes[#state.nodes+1]=vec3(pos.x,pos.y+0.1,pos.z)
        local width=widthFromKeys(state.recordDistance+distance,state.lineWidthKeys)
        local bias=safeNumber(state.resumeBoundaryBias,0.0)
        state.boundsL[#state.nodes],state.boundsR[#state.nodes]=bias-width*0.5,bias+width*0.5
      end
      state.loopRoute=true
      state.recLine=false
      closeLoopGap()
      state.loaded=#state.nodes>=3
      saveLoopPreference()
      saveLine()
      state.status="Трасса автоматически замкнута и сохранена"
      return
    end
    if distance<CFG.RECORD_DISTANCE then return end
    state.recordDistance=state.recordDistance+distance
  end
  state.nodes[#state.nodes+1]=vec3(pos.x,pos.y+0.1,pos.z)
  state.routeGeometry=nil
  state.routeMetricCount=nil
  state.routeMetricSeam=state.routeSeam
  state.arrowRouteMetrics=nil; state.arrowProgress=nil
  local width=widthFromKeys(state.recordDistance,state.lineWidthKeys)
  local bias=safeNumber(state.resumeBoundaryBias,0.0)
  state.boundsL[#state.nodes],state.boundsR[#state.nodes]=bias-width*0.5,bias+width*0.5
end
local function startBoundsRecording(player)
  stopArmageddonMode("Armageddon остановлен: запись границ")
  stopDriftMode("Drift Mode остановлен: запись границ")
  invalidateDriftPath()
  if #state.nodes<2 then state.status="Сначала запишите линию ИИ"; return end
  local seg,t=findNearestSeg(player.position,1,true,player.look)
  local metrics=buildBoundsMetrics()
  local startS=routeDistanceAt(seg,t,metrics)
  local baseL,baseR={},{}
  for i=1,#state.nodes do
    baseL[i]=safeNumber(state.boundsL[i],-3.5)
    baseR[i]=safeNumber(state.boundsR[i],3.5)
  end
  local edit={metrics=metrics,startS=startS,currentS=startS,lastRawS=startS,lastSeg=seg,
    blendDistance=0.5,baseL=baseL,baseR=baseR,
    keys={{s=startS,width=WIDTH_PRESETS[state.widthPreset]}}}
  state.boundsEdit=edit
  state.recBounds=true; state.recBoundsSeg=seg
  applyBoundsEditRange(edit,seg,false)
  state.status="Запись границ активна — ширину можно менять на ходу"
  writeLog("BOUNDS_REC_START seg=%d s=%.1f width=%d",seg,startS,WIDTH_PRESETS[state.widthPreset])
  flushLog()
end
local function updateBoundsRecording(player)
  local edit=state.boundsEdit
  if not edit then return end
  local seg,t=findNearestSeg(player.position,edit.lastSeg or state.recBoundsSeg,false,player.look)
  local rawS=routeDistanceAt(seg,t,edit.metrics)
  local delta=rawS-edit.lastRawS
  if edit.metrics.loop then
    if delta< -edit.metrics.total*0.5 then delta=delta+edit.metrics.total
    elseif delta>edit.metrics.total*0.5 then delta=delta-edit.metrics.total end
  end
  if delta>=0.0 then edit.currentS=edit.currentS+delta end
  edit.blendDistance=math.min(WIDTH_BLEND_DISTANCE,
    math.max(0.5,(edit.currentS-edit.startS)*0.25))
  edit.lastRawS=rawS; edit.lastSeg=seg; edit.endS=edit.currentS
  state.recBoundsSeg=seg
  applyBoundsEditRange(edit,seg,false)
end
local function applyWidthPreset(preset)
  if not WIDTH_PRESETS[preset] then return end
  local oldPreset=state.widthPreset
  state.widthPreset=preset
  uiPreferences.widthPreset=preset
  local width=WIDTH_PRESETS[preset]
  if state.recLine then
    if #state.nodes==0 then state.lineWidthKeys={{s=0.0,width=width}}
    else addWidthKey(state.lineWidthKeys,state.recordDistance,width); applyRecordedLineWidths() end
    writeLog("WIDTH_PRESET_RECORD_LINE preset=%d width=%dm s=%.1f",preset,width,state.recordDistance)
  elseif state.recBounds and state.boundsEdit then
    local edit=state.boundsEdit
    addWidthKey(edit.keys,edit.currentS,width)
    applyBoundsEditRange(edit,edit.lastSeg or state.recBoundsSeg,false)
    writeLog("WIDTH_PRESET_RECORD_BOUNDS preset=%d width=%dm s=%.1f",preset,width,edit.currentS)
  else
    writeLog("WIDTH_PRESET_SELECTED preset=%d width=%dm previous=%d",preset,width,oldPreset)
  end
end
local function releaseCar(carIndex)
  local ok,controls=pcall(ac.overrideCarControls,carIndex)
  if ok and controls then
    controls.combineAxis=false
    controls.steer=0; controls.gas=0; controls.brake=0; controls.handbrake=0
  end
  state.p[carIndex]=nil
end
local driverReady=false
local function ensureDriver()
  if driverReady or not Driver then return Driver~=nil end
  if type(Driver.setup)~="function" then return false end
  Driver.setup(CFG,state,{
    segmentCount=segmentCount, segEnd=segEnd, walkLine=walkLine,
    findNearestSeg=findNearestSeg, lateralOf=lateralOf, boundsAt=boundsAt,
    getVertexCurvature=getVertexCurvature, carAheadFull=carAheadFull,
    teleportHome=teleportHome, log=writeLog,
  })
  driverReady=true
  return true
end
function script.update(dt)
  if not dt or dt<=0 then return end
  dt=math.min(dt,0.05)
  local ok,err=pcall(function()
    local sim=ac.getSim()
    if not sim then return end
    updateRespawnReservations(dt)
    local player=ac.getCar(0)
    local currentTrackTag=getTrackTag()
    if state.activeTrackTag~=currentTrackTag then
      if state.recBounds then finishBoundsRecording() end
      stopCustomMode("track changed")
      stopArmageddonMode("Armageddon остановлен: смена трассы")
      stopDriftMode("Drift Mode остановлен: смена трассы")
      invalidateDriftPath()
      state.activeTrackTag=currentTrackTag
      loadLoopPreference(currentTrackTag)
      state.p={}; state.routeGeometry=nil; state.routeMetricCount=nil; state.routeMetricSeam=nil
      state.endRouteMetrics=nil; state.endRouteMetricCount=nil
      state.loaded=false
      loadLine()
      writeLog("TRACK_CHANGED tag=%s loop=%s",currentTrackTag,tostring(state.loopRoute))
    end
    if state.recLine and player then addPoint(player.position) end
    if state.recBounds and player then updateBoundsRecording(player) end
    if state.enabled and state.loaded and #state.nodes>=2 and not state.armageddonMode and not state.customMode then
      trySpawnTeleport(sim,dt)
    end
    -- Open routes are intentionally open: reaching their endpoint must not
    -- silently teleport AI back to the start. Only an explicitly closed route loops.
    -- Precompute the dedicated drift path once after the track route and
    -- saved boundaries are available. It is ready before the user presses
    -- the Drift Mode button; it is never rebuilt in the control hot loop.
    if Drift and not state.armageddonMode and not state.customMode and #state.nodes>=2 and
        not state.recLine and not state.recBounds and not state.driftPathAttempted then
      local routeCallOK,existingRoute=pcall(Drift.getRoute)
      if not routeCallOK or not existingRoute then
        state.driftPathAttempted=true
        local buildOK,route,reason=pcall(Drift.build,state.nodes,state.boundsL,
          state.boundsR,state.loopRoute,sim)
        if buildOK and route then
          state.driftPathError=nil
          writeLog("DRIFT_PATH_READY points=%d length=%.1f wavelength=%.1f body_envelope=%.2f",
            #(route.samples or {}),safeNumber(route.total),safeNumber(route.weaveWavelength),
            safeNumber(route.bodyEnvelope))
        else
          state.driftPathError=buildOK and reason or route
          writeLog("DRIFT_PATH_BUILD_FAIL reason=%s",tostring(state.driftPathError))
        end
        flushLog()
      end
    end
    -- Ctrl+8 switches the player car into Assetto Corsa's native AI state.
    -- RoutePilot adopts car 0 only in that state and runs the same route,
    -- lane, traffic and control loop as every other AI car. Manual driving
    -- remains passive and is never overridden.
    local playerAI = player and player.isActive and player.isAIControlled
    if playerAI then
      state.playerTelemetry=nil
    elseif state.logsEnabled and #state.nodes>=2 and not state.recLine and
        not state.driftMode and not state.armageddonMode and not state.customMode and Driver and ensureDriver() then
      if player and player.isActive and Driver.observePlayer then
        local steerInput=0
        if ac.getControllerSteerValue then
          local okSteer,value=pcall(ac.getControllerSteerValue)
          if okSteer then steerInput=value end
        end
        local okObserve,observeError=pcall(Driver.observePlayer,player,dt,steerInput)
        if not okObserve then
          state.playerTelemetry=nil
          writeLog("PLAYER_TELEMETRY_ERROR err=%s",tostring(observeError))
        end
      end
    elseif state.recLine or not state.logsEnabled then
      state.playerTelemetry=nil
    end

    local playerRoutePilotActive = state.enabled and #state.nodes>=2 and
      not state.driftMode and not state.armageddonMode and not state.customMode and Driver and playerAI or false
    if playerRoutePilotActive and not state.playerAutopilotLast then
      writeLog("PLAYER_AUTOPILOT_ADOPT source=AC_NATIVE_CTRL8")
    elseif not playerRoutePilotActive and state.playerAutopilotLast then
      writeLog("PLAYER_AUTOPILOT_RELEASE")
    end
    state.playerAutopilotLast = playerRoutePilotActive == true

    -- Drive every active car which Assetto Corsa currently marks as AI,
    -- including car 0 only while the native Ctrl+8 autopilot is active.
    if state.customMode then
      local controller=state.customMode
      if type(controller.update)=="function" then
        local modeOK,modeError=pcall(controller.update,sim,dt,buildModeContext())
        if not modeOK then
          writeLog("CUSTOM_MODE_UPDATE_ERROR id=%s err=%s",tostring(state.customModeId),tostring(modeError))
          stopCustomMode("update error")
          state.status="Режим остановлен из-за ошибки"
        end
      end
    elseif state.armageddonMode and Armageddon then
      -- Armageddon owns its own AI and player-death control channels.
      -- Race and Drift controllers are not called while this mode is active.
      Armageddon.update(sim,dt)
    elseif state.enabled and #state.nodes>=2 then
      if state.driftMode and Drift then
        -- Drift remains the sole writer of steering, throttle and brake.
        local driftOK,driftError=pcall(Drift.updateAll,sim,dt,
          state.logsEnabled and writeLog or nil,teleportHome)
        if not driftOK then
          writeLog("DRIFT_UPDATE_ERROR err=%s",tostring(driftError))
          stopDriftMode("Drift Mode: ошибка обновления")
          state.status="Drift Mode: ошибка обновления: "..tostring(driftError)
          flushLog()
        end
      elseif Driver and ensureDriver() then
        local driveOrder={}
        for i=0,sim.carsCount-1 do
          local car=ac.getCar(i)
          local shouldDrive=car and car.isActive and car.isAIControlled
          if i==0 then shouldDrive=shouldDrive and playerAI end
          if shouldDrive then
            driveOrder[#driveOrder+1]=i
          elseif state.p[i] then
            releaseCar(i)
          end
        end
        -- Resolve every car's lane and near-future traffic conflicts as one batch.
        -- The coordinator runs before controls are written, so requests cannot
        -- race against per-car update order.
        if Driver.prepareTraffic then
          local okTraffic,errTraffic=pcall(Driver.prepareTraffic,sim,driveOrder,dt)
          if not okTraffic then writeLog("TRAFFIC_COORDINATOR_ERROR err=%s",tostring(errTraffic)) end
        end
        -- The coordinator has already resolved all lane decisions. Update cars
        -- in deterministic route order; no per-car yield queue or pass handshake.
        table.sort(driveOrder,function(a,b)
          local pa,pb=state.p[a],state.p[b]
          local priorityA=safeNumber(pa and pa.trafficPriority)
          local priorityB=safeNumber(pb and pb.trafficPriority)
          if priorityA~=priorityB then return priorityA>priorityB end
          local progressA=pa and pa.routeProgress
          local progressB=pb and pb.routeProgress
          if progressA~=nil and progressB~=nil and progressA~=progressB then
            return progressA<progressB
          end
          if progressA~=nil and progressB==nil then return true end
          if progressA==nil and progressB~=nil then return false end
          return a<b
        end)
        for _,i in ipairs(driveOrder) do
          local car=ac.getCar(i)
          if car and car.isActive and car.isAIControlled then
            local rescued=updateRescueWatchdog(i,car,dt)
            if not rescued then
              local okc,erc=pcall(Driver.update,i,car,dt)
              if not okc then
                writeLog("DRIVER_ERROR id=%d err=%s",i,tostring(erc))
                releaseCar(i)
              end
            end
          end
        end
      else
        for idx in pairs(state.p) do releaseCar(idx) end
      end
    else
      for idx in pairs(state.p) do releaseCar(idx) end
      if Drift then Drift.releaseAll() end
    end
    if state.logsEnabled then
      state.logAccum=state.logAccum+dt
      if state.logAccum>=CFG.LOG_INTERVAL then
        state.logAccum=state.logAccum-CFG.LOG_INTERVAL
        recordSecondTelemetry(sim)
      end
    else
      state.logAccum=0
    end
  end)
  if not ok then
    if state.logsEnabled and logger then writeLog("UPDATE_ERROR err=%s",tostring(err)); flushLog() end
  end
end

-- Draw one solid boundary stroke. The boundary center points are Catmull-Rom
-- interpolated so corners are rounded without changing the recorded route data.
-- Draw one solid quad. Blend modes are selected once for each complete
-- boundary pass, not once per quad (important on tracks with many nodes).
local function drawThickBoundaryLine(a,b,color,width)
  local dx,dz=b.x-a.x,b.z-a.z
  local length=math.sqrt(dx*dx+dz*dz)
  if length<0.015 then return end
  local px,pz=-dz/length*width*0.5,dx/length*width*0.5
  render.quad(
    vec3(a.x+px,a.y,a.z+pz),
    vec3(b.x+px,b.y,b.z+pz),
    vec3(b.x-px,b.y,b.z-pz),
    vec3(a.x-px,a.y,a.z-pz),
    color,nil,true)
end

local function boundaryNodeIndex(index,count)
  if state.loopRoute then return ((index-1)%count)+1 end
  return clamp(index,1,count)
end

-- Cache physical asphalt heights by route point and side. Raycasts run only
-- when a point is new or its position changes, never on every render frame.
trackSurfacePoint=function(cacheSide,index,x,referenceY,z)
  local key=cacheSide..":"..tostring(index)
  local cached=state.surfacePointCache[key]
  if cached and math.abs(cached.x-x)<0.02 and math.abs(cached.z-z)<0.02
      and math.abs(cached.referenceY-referenceY)<0.20 then
    return vec3(x,cached.y,z)
  end

  local surfaceY=referenceY+0.05
  if physics and physics.raycastTrack then
    local hitPoint=vec3()
    -- First use a short ray (cheap and avoids accidentally snapping to an
    -- upper road deck). If the recorded Y is far from the terrain, retry with
    -- a broad vertical search so hills, banks and deep dips do not vanish.
    local ok,distance=pcall(physics.raycastTrack,
      vec3(x,referenceY+2.0,z),vec3(0,-1,0),6.0,hitPoint,false,false)
    if not ok or type(distance)~="number" or distance<0 then
      ok,distance=pcall(physics.raycastTrack,
        vec3(x,referenceY+100.0,z),vec3(0,-1,0),500.0,hitPoint,false,false)
    end
    if ok and type(distance)=="number" and distance>=0 then
      surfaceY=hitPoint.y+0.15
    end
  end
  state.surfacePointCache[key]={
    x=x,z=z,referenceY=referenceY,y=surfaceY}
  return vec3(x,surfaceY,z)
end

local function getCenterLinePoint(index)
  local node=state.nodes[index]
  return trackSurfacePoint("center",index,node.x,node.y+0.05,node.z)
end

local function getBoundaryPoint(index,side)
  local count=#state.nodes
  local i=boundaryNodeIndex(index,count)
  local previous=state.nodes[boundaryNodeIndex(i-1,count)]
  local current=state.nodes[i]
  local following=state.nodes[boundaryNodeIndex(i+1,count)]
  local tx,tz=normalize2(following.x-previous.x,following.z-previous.z)
  if flatDist(previous,following)<0.001 then
    tx,tz=normalize2(following.x-current.x,following.z-current.z)
  end
  local left,right=boundsAt(i)
  local offset=side=="left" and left or right
  local x,z=current.x-tz*offset,current.z+tx*offset
  return trackSurfacePoint(side,i,x,current.y+0.05,z)
end



local function catmullRomPoint(p0,p1,p2,p3,t)
  local t2,t3=t*t,t*t*t
  local function axis(a,b,c,d)
    return 0.5*((2*b)+(-a+c)*t+(2*a-5*b+4*c-d)*t2+(-a+3*b-3*c+d)*t3)
  end
  return vec3(
    axis(p0.x,p1.x,p2.x,p3.x),
    axis(p0.y,p1.y,p2.y,p3.y),
    axis(p0.z,p1.z,p2.z,p3.z))
end

local function boundaryTurnAngle(a,b,c)
  local ax,az=normalize2(b.x-a.x,b.z-a.z)
  local bx,bz=normalize2(c.x-b.x,c.z-b.z)
  return math.acos(clamp(ax*bx+az*bz,-1.0,1.0))
end

local function drawSmoothBoundarySegment(index,nextIndex,side,color,width,cameraDistance)
  local p0=getBoundaryPoint(index-1,side)
  local p1=getBoundaryPoint(index,side)
  local p2=getBoundaryPoint(nextIndex,side)
  local p3=getBoundaryPoint(nextIndex+1,side)
  local angle=math.max(boundaryTurnAngle(p0,p1,p2),
    boundaryTurnAngle(p1,p2,p3))
  -- A straight section needs only one quad; subdivisions increase only where
  -- the local heading changes, keeping tight corners smoothly rounded.
  local steps=1
  if cameraDistance<100.0 then
    steps=clamp(math.ceil(angle/(8.0*math.pi/180)),1,4)
  end
  local previous=p1
  for step=1,steps do
    local t=step/steps
    local point=catmullRomPoint(p0,p1,p2,p3,t)
    -- Endpoint heights already come from the cached terrain projection.
    -- Interpolate between them instead of raycasting every curve subdivision.
    point.y=lerp(p1.y,p2.y,t)
    if step==steps then point=p2 end
    drawThickBoundaryLine(previous,point,color,width)
    previous=point
  end
end


local function routeBoundarySamples(route,indices,projectSurface)
  local samples=route and route.samples
  local count=route and route.nodeCount or #state.nodes
  if not samples or count<2 then return {} end

  -- Boundary positions and directions come from the exact AI spline samples.
  -- Closed routes do not inherit resume-seam corrections: those corrections
  -- belong to an open recording transition, not to the loop closure.
  local result={}
  local segments=state.loopRoute and count or count-1
  for _,sampleIndex in ipairs(indices) do
    local sample=samples[sampleIndex]
    local seg=clamp(math.floor(sample.seg or 1),1,segments)
    local nextIndex=seg<count and seg+1 or (state.loopRoute and 1 or count)
    local t=clamp(sample.t or 0,0,1)
    local left0,right0=boundsAt(seg)
    local left1,right1=boundsAt(nextIndex)
    local leftOffset=lerp(left0,left1,t)
    local rightOffset=lerp(right0,right1,t)

    -- Derive the edge normal from neighboring positions on the sampled
    -- centerline. The analytic derivative can collapse at a seam and its
    -- fallback direction is unrelated to the local path.
    local previousSampleIndex=sampleIndex-1
    local nextSampleIndex=sampleIndex+1
    if state.loopRoute then
      if previousSampleIndex<1 then previousSampleIndex=#samples-1 end
      if nextSampleIndex>#samples then nextSampleIndex=2 end
    else
      previousSampleIndex=clamp(previousSampleIndex,1,#samples)
      nextSampleIndex=clamp(nextSampleIndex,1,#samples)
    end
    local beforeSample=samples[previousSampleIndex]
    local afterSample=samples[nextSampleIndex]
    local tangentX=afterSample.x-beforeSample.x
    local tangentZ=afterSample.z-beforeSample.z
    if tangentX*tangentX+tangentZ*tangentZ<1e-8 then
      local incomingX,incomingZ=sample.x-beforeSample.x,sample.z-beforeSample.z
      local outgoingX,outgoingZ=afterSample.x-sample.x,afterSample.z-sample.z
      if incomingX*incomingX+incomingZ*incomingZ
          >=outgoingX*outgoingX+outgoingZ*outgoingZ then
        tangentX,tangentZ=incomingX,incomingZ
      else
        tangentX,tangentZ=outgoingX,outgoingZ
      end
    end
    if tangentX*tangentX+tangentZ*tangentZ<1e-8 then
      local nodeA=state.nodes[seg]
      local nodeB=state.nodes[nextIndex]
      tangentX,tangentZ=nodeB.x-nodeA.x,nodeB.z-nodeA.z
    end
    if tangentX*tangentX+tangentZ*tangentZ<1e-8 then
      tangentX,tangentZ=sample.tx or 0,sample.tz or 1
    end
    local tx,tz=normalize2(tangentX,tangentZ)
    local leftX=sample.x-tz*leftOffset
    local leftZ=sample.z+tx*leftOffset
    local rightX=sample.x-tz*rightOffset
    local rightZ=sample.z+tx*rightOffset

    local edgeY=sample.y+0.05
    if projectSurface then
      -- Reuse the exact centerline surface projection and cache entry; do not
      -- raycast each edge independently or add extra render-time workload.
      edgeY=trackSurfacePoint(
        "center",sampleIndex,sample.x,sample.y+0.05,sample.z).y
    end
    result[sampleIndex]={
      left=vec3(leftX,edgeY,leftZ),
      right=vec3(rightX,edgeY,rightZ)
    }
  end
  return result
end



-- Turn groups retain the original RoutePilot corner classifier and marker geometry.
-- Progress metadata below is used only to select which groups are allowed to render.
local OUTER_ARROW_SPACING=1.85
local OUTER_ARROW_HALF_LENGTH=0.80
local OUTER_ARROW_HALF_HEIGHT=1.10
local OUTER_ARROW_GROUND_LIFT=1.60
local OUTER_ARROW_GROUP_GAP=15.0
local OUTER_ARROW_RENDER_RANGE=220.0
-- Camera-local visibility radius for boundary geometry (metres).

-- Hide only a farther group whose arrows physically overlap a nearer group
-- while pointing in the opposite direction. Nearby route groups are never
-- discarded by a count or distance quota.
-- Reject route sections whose forward arrow direction is opposite to the
-- direction of the route segment currently acquired under the car.
local OUTER_ARROW_REVERSE_DIRECTION_DOT=-0.5
-- A visible group is released immediately after its complete turn has been passed.

local function getArrowRouteMetrics()
  local count=#state.nodes
  local middle=math.max(1,math.floor(count*0.5))
  local first=count>0 and state.nodes[1] or nil
  local mid=count>0 and state.nodes[middle] or nil
  local last=count>0 and state.nodes[count] or nil
  local cached=state.arrowRouteMetrics
  if cached and cached.count==count and cached.loop==state.loopRoute
      and first and mid and last
      and cached.firstX==first.x and cached.firstZ==first.z
      and cached.middleX==mid.x and cached.middleZ==mid.z
      and cached.lastX==last.x and cached.lastZ==last.z then
    return cached
  end

  local segmentTotal=state.loopRoute and count or math.max(0,count-1)
  local cumulative,lengths={},{}
  local total=0.0
  for index=1,segmentTotal do
    cumulative[index]=total
    local nextIndex=index<count and index+1 or 1
    local length=flatDist(state.nodes[index],state.nodes[nextIndex])
    lengths[index]=length
    total=total+length
  end
  -- In a loop, cumulative[count] is the start of the final segment and was
  -- already written inside the loop. Only open routes need the terminal value.
  if not state.loopRoute then cumulative[count]=total end

  cached={
    count=count,segmentTotal=segmentTotal,loop=state.loopRoute,
    cumulative=cumulative,lengths=lengths,total=total,
    firstX=first and first.x or 0,firstZ=first and first.z or 0,
    middleX=mid and mid.x or 0,middleZ=mid and mid.z or 0,
    lastX=last and last.x or 0,lastZ=last and last.z or 0,
  }
  state.arrowRouteMetrics=cached
  return cached
end

local function buildOuterCornerArrowGroups(metrics)
  local groups={}
  local active=nil
  local previousNext=nil

  local MIN_ARROW_COUNT=10
  local MAX_ARROW_COUNT=30
  local MIN_CORNER_ANGLE=24.0*math.pi/180.0
  local MIN_CORNER_CURVATURE=0.0040
  local MIN_CORNER_LENGTH=MIN_ARROW_COUNT*OUTER_ARROW_SPACING+0.05

  local function routeIndex(index)
    if metrics.loop then
      return ((index-1)%metrics.count)+1
    end
    return clamp(index,1,metrics.count)
  end

  -- A five-node chord suppresses point-to-point recording noise while
  -- retaining the actual direction changes of a sustained corner.
  local function smoothTangentAt(index)
    local before=state.nodes[routeIndex(index-2)]
    local after=state.nodes[routeIndex(index+2)]
    return normalize2(after.x-before.x,after.z-before.z)
  end

  local function finishGroup()
    if active then
      local averageCurvature=active.curveLength>0.001
        and active.totalTurn/active.curveLength or 0.0
      local qualified=active.totalTurn>=MIN_CORNER_ANGLE
        and active.curveLength>=MIN_CORNER_LENGTH
        and averageCurvature>=MIN_CORNER_CURVATURE
        and #active.markers>=MIN_ARROW_COUNT
      if qualified then
        -- Keep the first markers from the detected turn entrance.
        -- Centering this cap on peak curvature discarded the entrance and
        -- left arrows clustered around the middle or exit of long corners.
        if #active.markers>MAX_ARROW_COUNT then
          local compact={}
          for markerIndex=1,MAX_ARROW_COUNT do
            compact[#compact+1]=active.markers[markerIndex]
          end
          active.markers=compact
        end
        groups[#groups+1]=active
      end
    end
    active=nil
  end

  -- Build fixed world-space markers once per route revision. A group is
  -- admitted only after the complete connected section proves to be a
  -- sustained, sufficiently tight corner with room for at least 10 arrows.
  for index=1,metrics.segmentTotal do
    local nextIndex=index<metrics.count and index+1
      or (metrics.loop and 1 or nil)
    local segmentStartDistance=metrics.cumulative[index] or 0.0

    if previousNext and index~=previousNext then
      finishGroup()
    end

    if nextIndex then
      local current=state.nodes[index]
      local following=state.nodes[nextIndex]
      local bx,bz=normalize2(following.x-current.x,following.z-current.z)
      local tangentAX,tangentAZ=smoothTangentAt(index)
      local tangentBX,tangentBZ=smoothTangentAt(nextIndex)
      local cross=tangentAX*tangentBZ-tangentAZ*tangentBX
      local dot=clamp(tangentAX*tangentBX+tangentAZ*tangentBZ,-1.0,1.0)
      local signedTurn=math.acos(dot)
      if cross<0 then signedTurn=-signedTurn end

      local segmentLength=metrics.lengths[index] or 0.0
      local turnMagnitude=math.abs(signedTurn)
      local curvature=turnMagnitude/math.max(0.1,segmentLength)
      local sign=signedTurn>=0 and 1 or -1
      local isCorner=turnMagnitude>=0.003
        and curvature>=MIN_CORNER_CURVATURE
        and segmentLength>0.05

      -- Once a qualifying corner has started, keep following its same-sign
      -- arc through gentler segments. This prevents a single physical turn
      -- from being split merely because local curvature briefly falls below
      -- the admission threshold. A meaningful opposite turn closes it.
      if active and turnMagnitude>=0.001 and active.sign~=sign then
        finishGroup()
      end
      local continuesCorner=active and active.sign==sign
        and turnMagnitude>=0.001 and segmentLength>0.05

      if isCorner or continuesCorner then
        if not active then
          active={
            sign=sign,
            markers={},
            distanceUntilMarker=0.0,
            gapDistance=0.0,
            firstIndex=index,
            lastIndex=nextIndex,
            startDistance=segmentStartDistance,
            endDistance=segmentStartDistance,
            totalTurn=0.0,
            curveLength=0.0,
            peakCurvature=curvature,
            peakIndex=index,
            peakDistance=segmentStartDistance+segmentLength*0.5,
            key=string.format("%d:%d",index,sign),
          }
        end

        active.lastIndex=nextIndex
        active.gapDistance=0.0
        active.endDistance=segmentStartDistance+segmentLength
        -- Qualification metrics remain based on the original corner
        -- threshold. Gentle continuation segments extend the same group and
        -- receive markers, but do not weaken its minimum-angle/curvature test.
        if isCorner then
          active.totalTurn=active.totalTurn+turnMagnitude
          active.curveLength=active.curveLength+segmentLength
          if curvature>active.peakCurvature then
            active.peakCurvature=curvature
            active.peakIndex=index
            active.peakDistance=segmentStartDistance+segmentLength*0.5
          end
        end

        -- Choose the boundary by its geometric side, not by the stored
        -- left/right label: positive/negative width offsets can be inverted.
        local leftA=getBoundaryPoint(index,"left")
        local leftSide=bx*(leftA.z-current.z)-bz*(leftA.x-current.x)
        -- boundsL is stored as a negative offset and boundsR as positive.
        -- For a signed turn, the outside edge is opposite the turn's inner side.
        local side=sign*leftSide<0 and "left" or "right"
        local edgeA=getBoundaryPoint(index,side)
        local edgeB=getBoundaryPoint(nextIndex,side)
        local edgeTX,edgeTZ=normalize2(edgeB.x-edgeA.x,edgeB.z-edgeA.z)
        if edgeTX*bx+edgeTZ*bz<0 then
          edgeTX,edgeTZ=-edgeTX,-edgeTZ
        end

        local edgeLength=flatDist(edgeA,edgeB)
        if edgeLength>0.05 then
          while active.distanceUntilMarker<edgeLength do
            local markerDistance=math.max(0.0,active.distanceUntilMarker)
            local t=clamp(markerDistance/edgeLength,0.0,0.999)
            local x=lerp(edgeA.x,edgeB.x,t)
            local z=lerp(edgeA.z,edgeB.z,t)
            local y=lerp(edgeA.y,edgeB.y,t)
            active.markers[#active.markers+1]={
              point=vec3(x,y,z),tx=edgeTX,tz=edgeTZ,turnSign=sign,
              routeDistance=segmentStartDistance+t*segmentLength,
              centerPoint=vec3(lerp(current.x,following.x,t),
                lerp(current.y,following.y,t),
                lerp(current.z,following.z,t)),
              routeTX=bx,routeTZ=bz}
            active.distanceUntilMarker=
              active.distanceUntilMarker+OUTER_ARROW_SPACING
          end
          active.distanceUntilMarker=
            active.distanceUntilMarker-edgeLength
        end
      elseif active then
        local nextGapDistance=active.gapDistance+segmentLength
        if nextGapDistance>OUTER_ARROW_GROUP_GAP then
          finishGroup()
        else
          active.lastIndex=nextIndex
          active.gapDistance=nextGapDistance
          active.endDistance=segmentStartDistance+segmentLength
        end
      end
    else
      finishGroup()
    end

    if metrics.loop and index==metrics.count then
      finishGroup()
      previousNext=nil
    else
      previousNext=nextIndex
    end
  end

  finishGroup()
  return groups
end

local function routeGapToCornerGroup(group,progressDistance,metrics)
  local startDistance=group.startDistance or
    (metrics.cumulative[group.firstIndex] or 0.0)
  local endDistance=group.endDistance or
    (metrics.cumulative[group.lastIndex] or startDistance)
  local endGap=endDistance-progressDistance
  local isCurrent=progressDistance>=startDistance
    and progressDistance<=endDistance

  if isCurrent then return 0.0,true,endGap end

  local gap=startDistance-progressDistance
  if gap<0.0 then
    if metrics.loop and metrics.total>0.001 then
      -- The group is behind on this lap; its next occurrence is one lap ahead.
      gap=gap+metrics.total
    else
      return math.huge,false,endGap
    end
  end
  return gap,false,endGap
end

local function buildArrowGroupDirections(groups)
  -- A group can contain many markers along a curved section. Its mean tangent
  -- describes the direction in which that complete section is travelled.
  -- This is cached with the static arrow geometry, not recalculated per frame.
  for _,group in ipairs(groups) do
    local directionX,directionZ=0.0,0.0
    for _,marker in ipairs(group.markers or {}) do
      directionX=directionX+marker.tx
      directionZ=directionZ+marker.tz
    end
    local magnitude=math.sqrt(directionX*directionX+directionZ*directionZ)
    if magnitude<0.001 then
      local index=group.peakIndex or group.firstIndex
      local a=index and state.nodes[index] or nil
      local b=index and segEnd(index) or nil
      if a and b then
        directionX,directionZ=normalize2(b.x-a.x,b.z-a.z)
      else
        directionX,directionZ=0.0,0.0
      end
    else
      directionX=directionX/magnitude
      directionZ=directionZ/magnitude
    end
    group.routeDirectionX=directionX
    group.routeDirectionZ=directionZ
  end
end

local function selectPathCornerGroups(groups,focusSegment,focusT,metrics)
  local candidates={}
  local previous=state.arrowVisibleGroupKeys or {}
  local nextVisible={}
  local focusStart=state.nodes[focusSegment]
  local focusEnd=segEnd(focusSegment)
  local focusTX,focusTZ=normalize2(
    focusEnd.x-focusStart.x,focusEnd.z-focusStart.z)
  local segmentLength=metrics.lengths[focusSegment]
    or flatDist(focusStart,focusEnd)
  local progressDistance=(metrics.cumulative[focusSegment] or 0.0)
    +segmentLength*clamp(focusT or 0.0,0.0,1.0)

  for _,group in ipairs(groups) do
    local gap,isCurrent,endGap=routeGapToCornerGroup(
      group,progressDistance,metrics)
    local wasVisible=previous[group.key]==true
    local directionDot=(group.routeDirectionX or focusTX)*focusTX
      +(group.routeDirectionZ or focusTZ)*focusTZ
    local isOppositeDirection=
      directionDot<=OUTER_ARROW_REVERSE_DIRECTION_DOT

    -- The current/previously entered section is never dropped before its end.
    -- New sections are admitted only when they travel in the same general
    -- direction as the currently acquired route segment.
    if wasVisible and endGap>=0.0 then
      candidates[#candidates+1]={
        group=group,gap=isCurrent and 0.0 or math.max(0.0,gap),
        locked=true,
      }
    elseif isCurrent then
      candidates[#candidates+1]={
        group=group,gap=0.0,locked=true,
      }
    elseif not isOppositeDirection and gap<math.huge then
      candidates[#candidates+1]={
        group=group,gap=gap,locked=false,
      }
    end
  end

  table.sort(candidates,function(a,b)
    return a.gap<b.gap
  end)

  -- No proximity or overlap test: the only rejected groups are those
  -- facing against the currently travelled route direction.
  local selected={}
  for _,candidate in ipairs(candidates) do
    selected[#selected+1]=candidate.group
    nextVisible[candidate.group.key]=true
  end

  state.arrowVisibleGroupKeys=nextVisible
  return selected
end

local function makeChevronQuads(marker,width)
  local tx,tz=marker.tx,marker.tz
  local ground=marker.point
  local centerY=ground.y+OUTER_ARROW_GROUND_LIFT

  local function segmentNormal(a,b)
    local ds=b.s-a.s
    local dy=b.y-a.y
    local length=math.sqrt(ds*ds+dy*dy)
    return -dy/length,ds/length
  end
  local a={s=-OUTER_ARROW_HALF_LENGTH,y=OUTER_ARROW_HALF_HEIGHT}
  local b={s= OUTER_ARROW_HALF_LENGTH,y=0}
  local c={s=-OUTER_ARROW_HALF_LENGTH,y=-OUTER_ARROW_HALF_HEIGHT}
  local n1s,n1y=segmentNormal(a,b)
  local n2s,n2y=segmentNormal(b,c)
  local miterS,miterY=n1s+n2s,n1y+n2y
  local miterDot=miterS*n1s+miterY*n1y
  if math.abs(miterDot)<0.001 then return nil end
  local miterScale=(width*0.5)/miterDot
  local os,oy=miterS*miterScale,miterY*miterScale

  local function worldPoint(s,y,offsetSign)
    return vec3(
      ground.x+tx*(s+os*offsetSign),
      centerY+y+oy*offsetSign,
      ground.z+tz*(s+os*offsetSign))
  end
  local function makeQuad(aS,aY,bS,bY)
    return {
      worldPoint(aS,aY,1),
      worldPoint(bS,bY,1),
      worldPoint(bS,bY,-1),
      worldPoint(aS,aY,-1),
    }
  end

  return {
    makeQuad(a.s,a.y,b.s,b.y),
    makeQuad(b.s,b.y,c.s,c.y),
  }
end

local function drawVerticalChevron(marker,color,cameraPosition)
  local quads=marker.quads
  local inside=marker.centerPoint
  if not quads or not inside or not cameraPosition then return end

  -- The SDK exposes no per-quad culling argument for render.quad().
  -- Select only the face visible from the road interior without changing
  -- global render state or affecting boundary geometry.
  for quadIndex=1,2 do
    local q=quads[quadIndex]
    local p1,p2,p3,p4=q[1],q[2],q[3],q[4]
    local ax,ay,az=p2.x-p1.x,p2.y-p1.y,p2.z-p1.z
    local bx,by,bz=p3.x-p1.x,p3.y-p1.y,p3.z-p1.z
    local nx,ny,nz=ay*bz-az*by,az*bx-ax*bz,ax*by-ay*bx
    local cx=(p1.x+p2.x+p3.x+p4.x)*0.25
    local cy=(p1.y+p2.y+p3.y+p4.y)*0.25
    local cz=(p1.z+p2.z+p3.z+p4.z)*0.25
    local insideSide=nx*(inside.x-cx)+ny*(inside.y-cy)+nz*(inside.z-cz)
    local cameraSide=nx*(cameraPosition.x-cx)+ny*(cameraPosition.y-cy)
      +nz*(cameraPosition.z-cz)
    if insideSide*cameraSide>0.0 then
      -- Keep the face winding pointed toward the road interior as well.
      if insideSide>0.0 then
        render.quad(p1,p2,p3,p4,color,nil,true)
      else
        render.quad(p1,p4,p3,p2,color,nil,true)
      end
    end
  end
end

-- 3D WORLD LINES.
-- The complete centerline is rendered as one continuous route in both
-- recording and finished states; camera-local culling applies only to
-- expensive boundary geometry and arrow groups.
render.on('main.track.transparent', function()
  local n=#state.nodes
  if n<2 then return end
  local isRec=state.recLine or state.recBounds
  if not (state.showWorldLines or state.showBounds or isRec) then return end
  local ok=pcall(function()
    local player=ac.getCar(0)
    if not player then return end
    -- Match v0.38 world-line depth and visibility behavior.
    render.setDepthMode(render.DepthMode.ReadOnlyLessEqual)
    local YELLOW=rgbm(1.0,0.85,0.0,1)
    local RED=rgbm(0.6,0.05,0.05,1)
    -- Always traverse the complete route. Recording changes the route data,
    -- not the continuity or extent of the rendered line.
    local count=0
    local maxSteps=segmentCount()
    local visibleBoundaryIndices=state.showBounds and {} or nil
    local cameraPosition=ac.getCameraPosition and ac.getCameraPosition() or player.position
    -- With only Большие границы enabled, collect a short route window around
    -- the camera instead of scanning and measuring every point of the track.
    local seg=1
    if visibleBoundaryIndices and not isRec then
      seg=select(1,findNearestSeg(player.position,1))
      local seen={}
      local function addBoundaryIndex(index)
        if index and index>=1 and index<=n and not seen[index] then
          seen[index]=true
          visibleBoundaryIndices[#visibleBoundaryIndices+1]=index
        end
      end
      local forward=seg
      local forwardDistance=0.0
      local visited=0
      while forwardDistance<OUTER_ARROW_RENDER_RANGE and visited<maxSteps do
        local nextIndex=forward<n and forward+1 or (state.loopRoute and 1 or nil)
        if not nextIndex then break end
        addBoundaryIndex(forward)
        forwardDistance=forwardDistance+flatDist(state.nodes[forward],state.nodes[nextIndex])
        forward=nextIndex
        visited=visited+1
      end
      local backward=seg>1 and seg-1 or (state.loopRoute and n or nil)
      local backwardDistance=0.0
      visited=0
      while backward and backwardDistance<OUTER_ARROW_RENDER_RANGE and visited<maxSteps do
        local nextIndex=backward<n and backward+1 or (state.loopRoute and 1 or nil)
        if not nextIndex then break end
        addBoundaryIndex(backward)
        backwardDistance=backwardDistance+flatDist(state.nodes[backward],state.nodes[nextIndex])
        backward=backward>1 and backward-1 or (state.loopRoute and n or nil)
        visited=visited+1
      end
    end
    local i2=1
    while (isRec or state.showWorldLines) and count<maxSteps do
      local nextIndex=i2<n and i2+1 or (state.loopRoute and 1 or nil)
      if not nextIndex then break end
      count=count+1
      local node=state.nodes[i2]
      local boundaryVisible=false
      if (visibleBoundaryIndices and isRec)
          or (not state.showBounds and (isRec or state.showWorldLines)) then
        boundaryVisible=flatDist(cameraPosition,node)<OUTER_ARROW_RENDER_RANGE
      end
      if visibleBoundaryIndices and isRec and boundaryVisible then
        visibleBoundaryIndices[#visibleBoundaryIndices+1]=i2
      end
      if isRec or state.showWorldLines then
        render.debugLine(getCenterLinePoint(i2),getCenterLinePoint(nextIndex),YELLOW)
      end
      if not state.showBounds and (isRec or state.showWorldLines) and boundaryVisible then
        local leftA=getBoundaryPoint(i2,"left")
        local leftB=getBoundaryPoint(nextIndex,"left")
        local rightA=getBoundaryPoint(i2,"right")
        local rightB=getBoundaryPoint(nextIndex,"right")
        render.debugLine(leftA,leftB,RED)
        render.debugLine(rightA,rightB,RED)
      end
      i2=nextIndex
    end
    -- The forward preview is visible only while the line recorder is active.
    -- It does not depend on the static line or large-boundary visibility toggles.
    if state.recLine then
      local previewHint=state.previewFocusSegment or 1
      local previewSegment,previewT
      if state.previewFocusSegment then
        previewSegment,previewT=findNearestSeg(
          player.position,previewHint,false,player.look,true,48,96)
      else
        previewSegment,previewT=findNearestSeg(
          player.position,previewHint,true,player.look,true)
      end
      state.previewFocusSegment=previewSegment
      local previewNext=previewSegment<n and previewSegment+1
        or (state.loopRoute and 1 or n)
      local previewLeft0,previewRight0=boundsAt(previewSegment)
      local previewLeft1,previewRight1=boundsAt(previewNext)
      local previewLeft=lerp(previewLeft0,previewLeft1,previewT or 0)
      local previewRight=lerp(previewRight0,previewRight1,previewT or 0)
      local bodyX,bodyZ=normalize2(player.look.x,player.look.z)
      local function previewPoint(offset,distance)
        local x=player.position.x-bodyZ*offset+bodyX*distance
        local z=player.position.z+bodyX*offset+bodyZ*distance
        local y=player.position.y+0.15
        if physics and physics.raycastTrack then
          local hitPoint=vec3()
          local okRay,rayDistance=pcall(physics.raycastTrack,
            vec3(x,player.position.y+3.0,z),vec3(0,-1,0),12.0,
            hitPoint,nil,false,false)
          if okRay and type(rayDistance)=="number" and rayDistance>=0 then
            y=hitPoint.y+0.15
          end
        end
        return vec3(x,y,z)
      end
      render.debugLine(previewPoint(previewLeft,1.5),
        previewPoint(previewLeft,20.0),RED)
      render.debugLine(previewPoint(previewRight,1.5),
        previewPoint(previewRight,20.0),RED)
    end
    if state.showBounds then
      local arrowHeading=player.look
      local velocity=player.velocity
      if velocity and velocity.x*velocity.x+velocity.z*velocity.z>16.0 then
        arrowHeading=velocity
      end
      -- Use the same nearest-segment acquisition as the working 0.46 renderer.
      -- Arrow progress must not leap dozens of route nodes forward at a
      -- crossing: that made the next compact cluster enter view too late.
      -- Keep the arrow-only search local while leaving all other callers'
      -- established nearest-segment search windows unchanged.
      local arrowFocusSegment,arrowFocusT=findNearestSeg(
        player.position,state.arrowFocusSegment or 1,nil,arrowHeading,true)
      state.arrowFocusSegment=arrowFocusSegment

      local arrowMetrics=getArrowRouteMetrics()
      local outerCornerGroups={}
      if arrowMetrics.segmentTotal>0 then
        -- Static markers are built once and reused; only the nearest route
        -- segment and the small distance queue are evaluated each frame.
        if state.arrowCornerGroupsMetrics~=arrowMetrics then
          local allGroups=buildOuterCornerArrowGroups(arrowMetrics)
          buildArrowGroupDirections(allGroups)
          for _,group in ipairs(allGroups) do
            for _,marker in ipairs(group.markers) do
              marker.quads=makeChevronQuads(marker,0.36)
            end
          end
          state.arrowCornerGroups=allGroups
          state.arrowCornerGroupsMetrics=arrowMetrics
        end
        outerCornerGroups=selectPathCornerGroups(
          state.arrowCornerGroups or {},arrowFocusSegment,arrowFocusT,
          arrowMetrics)
      end
      local function drawBoundaryPass(color)
        for visibleIndex=1,#visibleBoundaryIndices do
          local boundaryIndex=visibleBoundaryIndices[visibleIndex]
          local boundaryNext=boundaryIndex<n and boundaryIndex+1
            or (state.loopRoute and 1 or nil)
          if boundaryNext then
            local boundaryNode=state.nodes[boundaryIndex]
            local cameraDistance=flatDist(cameraPosition,boundaryNode)
            drawSmoothBoundarySegment(boundaryIndex,boundaryNext,"left",color,0.36,cameraDistance)
            drawSmoothBoundarySegment(boundaryIndex,boundaryNext,"right",color,0.36,cameraDistance)
          end
        end
        -- The arrows are built on the outer edge and remain visible as a
        -- complete group; camera position must not hide them mid-corner.
        for groupIndex=1,#outerCornerGroups do
          local group=outerCornerGroups[groupIndex]
          for arrowIndex=1,#group.markers do
            drawVerticalChevron(group.markers[arrowIndex],color,cameraPosition)
          end
        end
      end

      -- One geometry pass only: drawing every boundary and arrow twice
      -- (opaque + additive) doubled the expensive per-frame render workload.
      local effectiveGlow=clamp(state.boundsGlow,0.0,100.0)*0.01
      render.setBlendMode(render.BlendMode.BlendAdd)
      drawBoundaryPass(rgbm(state.boundsColor.r,state.boundsColor.g,
        state.boundsColor.b,math.max(0.18,effectiveGlow)))
      render.setBlendMode(render.BlendMode.AlphaBlend)
    end
    render.setDepthMode(render.DepthMode.Normal)
  end)
  if not ok then
    render.setBlendMode(render.BlendMode.AlphaBlend)
    render.setDepthMode(render.DepthMode.Normal)
    writeLog("DRAW3D_ERROR"); flushLog()
  end
end)

local function computeMapBounds(route,indices,boundarySamples)
  local minX,maxX,minZ,maxZ=math.huge,-math.huge,math.huge,-math.huge
  local samples=route and route.samples
  if not samples then return nil end
  local function include(x,z)
    if x<minX then minX=x end
    if x>maxX then maxX=x end
    if z<minZ then minZ=z end
    if z>maxZ then maxZ=z end
  end
  for _,index in ipairs(indices) do
    local sample=samples[index]
    local edges=boundarySamples and boundarySamples[index]
    include(sample.x,sample.z)
    if edges then
      include(edges.left.x,edges.left.z)
      include(edges.right.x,edges.right.z)
    end
  end
  if minX==math.huge then return nil end
  return {minX=minX,maxX=maxX,minZ=minZ,maxZ=maxZ}
end
local function drawMapInRect(q0,q1)
  local route=getRouteGeometry()
  local samples=route and route.samples
  if not samples or #samples<2 then return end
  local indices=routeSampleIndices(route,4000)
  local boundarySamples=routeBoundarySamples(route,indices)
  local b=computeMapBounds(route,indices,boundarySamples)
  if not b then return end
  ui.drawRectFilled(q0,q1,rgbm(0.08,0.08,0.10,1),4)
  ui.drawRect(q0,q1,rgbm(0.3,0.3,0.35,1),4)
  local spanX=math.max(1,b.maxX-b.minX)+CFG.MAP_PAD*2
  local spanZ=math.max(1,b.maxZ-b.minZ)+CFG.MAP_PAD*2
  local scale=math.min((q1.x-q0.x)/spanX,(q1.y-q0.y)/spanZ)
  local cx=(b.minX+b.maxX)*0.5
  local cz=(b.minZ+b.maxZ)*0.5
  local mx=(q0.x+q1.x)*0.5
  local my=(q0.y+q1.y)*0.5
  local function segVisible(x1,y1,x2,y2)
    return not (x1<q0.x and x2<q0.x) and not (x1>q1.x and x2>q1.x)
      and not (y1<q0.y and y2<q0.y) and not (y1>q1.y and y2>q1.y)
  end
  -- Draw both edges between the exact same AI spline samples as yellow.
  for sampleIndex=1,#indices-1 do
    local a=boundarySamples[indices[sampleIndex]]
    local b=boundarySamples[indices[sampleIndex+1]]
    if a and b then
      local leftA=vec2(mx+(a.left.x-cx)*scale,my+(a.left.z-cz)*scale)
      local leftB=vec2(mx+(b.left.x-cx)*scale,my+(b.left.z-cz)*scale)
      local rightA=vec2(mx+(a.right.x-cx)*scale,my+(a.right.z-cz)*scale)
      local rightB=vec2(mx+(b.right.x-cx)*scale,my+(b.right.z-cz)*scale)
      if segVisible(leftA.x,leftA.y,leftB.x,leftB.y) then
        ui.drawLine(leftA,leftB,rgbm(0.55,0.05,0.05,1),3)
      end
      if segVisible(rightA.x,rightA.y,rightB.x,rightB.y) then
        ui.drawLine(rightA,rightB,rgbm(0.55,0.05,0.05,1),3)
      end
    end
  end
  -- The yellow AI line uses the exact sampled spline that Driver.project() follows.
  do
    local previous=nil
    for _,sampleIndex in ipairs(indices) do
      local sample=samples[sampleIndex]
      local point=vec2(mx+(sample.x-cx)*scale,my+(sample.z-cz)*scale)
      if previous and segVisible(previous.x,previous.y,point.x,point.y) then
        ui.drawLine(previous,point,rgbm(1.0,0.85,0.0,0.95),3)
      end
      previous=point
    end
  end
  -- Drift path preview: decimated for a bounded UI cost, never drawn in
  -- the per-frame 3D render callback.
  if state.driftMode and Drift then
    local driftRoute=Drift.getRoute()
    local points=driftRoute and driftRoute.generatedPoints
    if points and #points>=2 then
      local stride=math.max(1,math.ceil(#points/600))
      local prev=nil
      for i=1,#points do
        if i==1 or i%stride==0 or i==#points then
          local p=points[i]
          local sx=mx+(p.x-cx)*scale
          local sy=my+(p.z-cz)*scale
          if prev and segVisible(prev.x,prev.y,sx,sy) then
            ui.drawLine(prev,vec2(sx,sy),rgbm(0.0,0.85,1.0,0.95),2)
          end
          prev=vec2(sx,sy)
        end
      end
      local last=points[#points]
      local first=points[1]
      local lx=mx+(last.x-cx)*scale
      local ly=my+(last.z-cz)*scale
      local fx=mx+(first.x-cx)*scale
      local fy=my+(first.z-cz)*scale
      if state.loopRoute and segVisible(lx,ly,fx,fy) then
        ui.drawLine(vec2(lx,ly),vec2(fx,fy),rgbm(0.0,0.85,1.0,0.95),2)
      end
    end
  end
  -- cars: player = cyan, AI = white/green when overtaking
  local sim=ac.getSim()
  if sim then
    for i=0,sim.carsCount-1 do
      local car=ac.getCar(i)
      if car and car.isActive then
        local s=vec2(mx+(car.position.x-cx)*scale,my+(car.position.z-cz)*scale)
        if s.x>q0.x and s.x<q1.x and s.y>q0.y and s.y<q1.y then
          if i==0 then
            ui.drawCircleFilled(s,5,rgbm(0.0,0.8,1.0,1.0),12)
          else
            local p=state.p[i]
            if p and p.overtakeSide~=0 then
              ui.drawCircleFilled(s,4,rgbm(0.2,1.0,0.4,1.0),10)
            else
              ui.drawCircleFilled(s,4,rgbm(1,1,1,0.95),10)
            end
          end
        end
      end
    end
  end
end
local function stateButton(label,size,active)
  if active then
    ui.pushStyleColor(ui.StyleColor.Button,rgbm(0.62,0.045,0.045,1.0))
    ui.pushStyleColor(ui.StyleColor.ButtonHovered,rgbm(0.82,0.075,0.075,1.0))
    ui.pushStyleColor(ui.StyleColor.ButtonActive,rgbm(0.42,0.025,0.025,1.0))
  end
  local clicked=ui.button(label,size)
  if active then ui.popStyleColor(3) end
  return clicked
end

local MODE_BANNER_ASPECT_FALLBACK = 868/375

local function resolveDriftController()
  local function valid(controller)
    return type(controller)=="table" and
      type(controller.getRoute)=="function" and
      type(controller.build)=="function" and
      type(controller.updateAll)=="function" and
      type(controller.releaseAll)=="function"
  end
  if valid(Drift) then
    if DriftMode then
      DriftMode.controller=Drift
      DriftMode.loadError=nil
      DriftMode.enabled=true
    end
    return true
  end

  local moduleName="Modes.Drift.drift_controller"
  local ok,controller=pcall(require,moduleName)
  if not ok or not valid(controller) then
    if package and package.loaded then package.loaded[moduleName]=nil end
    ok,controller=pcall(require,moduleName)
  end
  if ok and valid(controller) then
    Drift=controller
    if DriftMode then
      DriftMode.controller=controller
      DriftMode.loadError=nil
      DriftMode.enabled=true
    end
    for i=1,#MODE_BANNERS do
      if MODE_BANNERS[i].id=="Drift" then
        MODE_BANNERS[i].controller=controller
        MODE_BANNERS[i].loadError=nil
        MODE_BANNERS[i].enabled=true
        break
      end
    end
    return true
  end

  local reason=ok and "controller API is incomplete" or tostring(controller)
  if DriftMode then
    DriftMode.loadError=reason
    DriftMode.enabled=false
  end
  for i=1,#MODE_BANNERS do
    if MODE_BANNERS[i].id=="Drift" then
      MODE_BANNERS[i].loadError=reason
      MODE_BANNERS[i].enabled=false
      break
    end
  end
  state.status="Drift: ошибка загрузки контроллера: "..reason
  writeLog("DRIFT_CONTROLLER_LOAD_FAIL reason=%s",reason)
  flushLog()
  return false
end

local function selectMode(modeID)
  if FREE_EDITION and modeID~="Race" then
    state.status="Paid version"
    writeLog("PAID_MODE_BLOCKED mode=%s",tostring(modeID))
    return false
  end

  if modeID=="Race" then
    stopCustomMode("switch to Race")
    stopArmageddonMode("Race Mode: активен")
    stopDriftMode("Race Mode: активен")
    state.selectedMode="Race"
    state.status="Race Mode: активен"
    writeLog("MODE_SELECTED mode=Race")
    flushLog()
    return true
  end

  -- A copied built-in folder (Race2, Drift2, Armageddon2, etc.) reuses
  -- the original built-in runtime. The folder itself remains a separate UI item.
  local aliasModule=ModeManager.find(MODE_BANNERS,modeID)
  if aliasModule and aliasModule.aliasOf then
    local started=selectMode(aliasModule.aliasOf)
    if started then
      state.selectedMode=modeID
      state.status=tostring(aliasModule.name)..": активен"
      writeLog("MODE_ALIAS_SELECTED id=%s source=%s",tostring(modeID),tostring(aliasModule.aliasOf))
    end
    return started
  end

  if modeID=="Armageddon" then
    stopCustomMode("switch to Armageddon")
    if state.armageddonMode then
      state.selectedMode="Armageddon"
      return true
    end
    if state.recLine then
      state.status="Сначала завершите запись линии"
      return false
    end
    if state.recBounds then finishBoundsRecording() end
    stopDriftMode("Drift Mode остановлен: запуск Armageddon")
    for idx in pairs(state.p) do releaseCar(idx) end
    state.p={}
    if not Armageddon then
      local loadReason = armageddonLoadError or "unknown module load failure"
      state.status="Armageddon: ошибка загрузки контроллера: "..loadReason
      writeLog("ARMAGEDDON_ENABLE_FAIL reason=MODULE_UNAVAILABLE detail=%s",loadReason)
      flushLog()
      return false
    end
    local startCallOK,started,reason=pcall(Armageddon.start,ac.getSim(),{
      buildSpawnRouteMetrics=buildSpawnRouteMetrics,
      sampleSpawnRoute=sampleSpawnRoute,
      findRouteDistanceAtPosition=findRouteDistanceAtPosition,
      spotIsClear=spotIsClear,
      boundsAt=boundsAt,
      log=writeLog,
    })
    if not startCallOK then
      reason=started
      started=false
      if Armageddon.stop then pcall(Armageddon.stop) end
      writeLog("ARMAGEDDON_ENABLE_EXCEPTION error=%s",tostring(reason))
    end
    if started then
      state.driftMode=false
      state.armageddonMode=true
      state.selectedMode="Armageddon"
      state.status="Armageddon: охота началась"
      writeLog("ARMAGEDDON_MODE_ON")
      flushLog()
      return true
    end
    state.status="Armageddon: "..tostring(reason or "не удалось запустить")
    writeLog("ARMAGEDDON_ENABLE_FAIL reason=%s",tostring(reason))
    flushLog()
    return false
  end

  if modeID=="Drift" then
    if state.recLine then
      state.status="Сначала завершите запись линии"
      return false
    end
    if state.recBounds then finishBoundsRecording() end
    if not resolveDriftController() then return false end

    local routeCallOK,route=pcall(Drift.getRoute)
    local reason=nil
    if not routeCallOK then
      reason=tostring(route)
      route=nil
    end
    if type(route)~="table" or type(route.samples)~="table" or #route.samples<2 then
      local buildOK,built,buildReason=pcall(Drift.build,
        state.nodes,state.boundsL,state.boundsR,state.loopRoute,ac.getSim())
      if buildOK then
        route=built
        reason=buildReason
      else
        route=nil
        reason=tostring(built)
      end
      state.driftPathAttempted=true
    end

    if type(route)~="table" or type(route.samples)~="table" or #route.samples<2 then
      reason=reason or state.driftPathError or "INVALID_DRIFT_ROUTE"
      state.status="Drift path error: "..tostring(reason)
      writeLog("DRIFT_BUILD_FAIL reason=%s",tostring(reason))
      flushLog()
      return false
    end

    -- Do not stop the currently active mode until the Drift route has
    -- successfully initialized. Commit the new mode only after startup succeeds.
    stopCustomMode("switch to Drift")
    stopArmageddonMode("Armageddon остановлен: запуск Drift Mode")
    for idx in pairs(state.p) do releaseCar(idx) end
    state.p={}
    state.rescueWatch={}
    state.driftMode=true
    state.selectedMode="Drift"
    state.status=string.format("Drift Mode: активен, точек %d",#route.samples)
    state.driftPathError=nil
    writeLog("DRIFT_MODE_ON points=%d length=%.1f wavelength=%.1f body_envelope=%.2f",
      #route.samples,safeNumber(route.total),safeNumber(route.weaveWavelength),
      safeNumber(route.bodyEnvelope))
    flushLog()
    return true
  end

  local module=ModeManager.find(MODE_BANNERS,modeID)
  local controller=module and module.controller
  if not module or not module.enabled or type(controller)~="table" or
      type(controller.start)~="function" or type(controller.update)~="function" or type(controller.stop)~="function" then
    state.status="Модуль не готов: "..tostring(module and module.name or modeID)
    return false
  end
  if state.customModeId==modeID and state.customMode then return true end
  if state.recLine then state.status="Сначала завершите запись линии"; return false end
  if state.recBounds then finishBoundsRecording() end
  stopArmageddonMode("Armageddon остановлен: запуск другого режима")
  stopDriftMode("Drift Mode остановлен: запуск другого режима")
  stopCustomMode("switch to another mode")
  for idx in pairs(state.p) do releaseCar(idx) end
  state.p={}
  local modeContext=buildModeContext()
  local callOK,started,reason=pcall(controller.start,modeContext,ac.getSim())
  if not callOK then reason=started; started=false end
  if not started then
    if type(controller.stop)=="function" then pcall(controller.stop,"start failed",modeContext) end
    state.status="Ошибка запуска "..tostring(module.name)..": "..tostring(reason or "неизвестная ошибка")
    writeLog("CUSTOM_MODE_START_FAIL id=%s reason=%s",tostring(modeID),tostring(reason))
    return false
  end
  state.customMode=controller
  state.customModeId=modeID
  state.selectedMode=modeID
  state.status=tostring(module.name)..": активен"
  writeLog("CUSTOM_MODE_ON id=%s",tostring(modeID))
  return true
end
local modeBannerAssetCache={}
local function ensureModuleBannerAssets()
  -- Process each descriptor independently: newly discovered mode folders
  -- must not be blocked by a one-time global "all assets loaded" flag.
  for i=1,#MODE_BANNERS do
    local banner=MODE_BANNERS[i]
    if not banner.assetsLoaded then
      -- Use the exact folder path discovered by ModeManager. Rebuilding it
      -- from the display/category name can break filesystem access for
      -- non-ASCII folder names on some Windows/CSP path configurations.
      local bannerFilePath=(type(banner.path)=="string" and banner.path~="")
        and (banner.path.."/"..tostring(banner.banner or "banner.jpg")) or nil
      local cacheEntry=nil
      -- CSP's io.load() uses its native path handling. Standard Lua io.open()
      -- can fail on UTF-8 folder names on Windows even when scanDir/loadfile
      -- have already discovered and loaded the mode successfully.
      if bannerFilePath and io and type(io.load)=="function" then
        local readOK,bytes=pcall(io.load,bannerFilePath)
        if readOK and type(bytes)=="string" and #bytes>0 then
          cacheEntry=modeBannerAssetCache[bytes]
          if not cacheEntry then
            local imageSource=nil
            if ui.decodeImage then
              local decodedOK,decoded=pcall(ui.decodeImage,bytes)
              if decodedOK and decoded then imageSource=decoded end
            end
            local image=imageSource
            local size=vec2(0,0)
            if image and ui.imageSize then
              local sizeOK,value=pcall(ui.imageSize,image)
              if sizeOK and value then size=value end
            end
            if (not size.x or size.x<=1 or not size.y or size.y<=1) and image and ui.isImageReady then
              pcall(ui.isImageReady,image)
              if ui.imageSize then
                local sizeOK,value=pcall(ui.imageSize,image)
                if sizeOK and value then size=value end
              end
            end
            local aspect=(size.x and size.x>1 and size.y and size.y>1)
              and (size.x/size.y) or MODE_BANNER_ASPECT_FALLBACK
            cacheEntry={image=image,aspect=aspect,decoded=imageSource~=nil}
            -- Exact file bytes are the cache key, so only truly identical
            -- banners share one decoded image resource.
            modeBannerAssetCache[bytes]=cacheEntry
          end
        end
      end

      if cacheEntry then
        banner.image=cacheEntry.image or bannerFilePath
        banner.aspect=cacheEntry.aspect
        banner.decoded=cacheEntry.decoded
      else
        banner.image=nil
        banner.aspect=MODE_BANNER_ASPECT_FALLBACK
      end
      banner.assetsLoaded=true
    end
  end
  state.modeBannerAssetsLoaded=true
end

local function drawModuleBannerList(modules, section)
  if #modules==0 then
    ui.text("Нет подключённых режимов. Добавьте папку в Modes.")
    return
  end
  ensureModuleBannerAssets()
  local start=ui.getCursor()
  local availableX=math.max(1,ui.availableSpaceX())
  local sidePadding=12
  local verticalPadding=8
  local gap=7

  -- Keep cards at a readable width; the child window provides vertical
  -- scrolling instead of shrinking every card to fit hundreds of modes.
  local widthLimit=math.max(1,availableX-sidePadding*2)
  local cardWidth=widthLimit
  local left=start.x+(availableX-cardWidth)*0.5
  local slotTop=start.y+verticalPadding
  local mouse=ui.mouseLocalPos()
  local hoveredIndex=nil
  local slotHeights={}
  local slotTops={}
  local totalSlotsHeight=0

  for i=1,#modules do
    local banner=modules[i]
    local slotHeight=cardWidth/math.max(0.1,banner.aspect or MODE_BANNER_ASPECT_FALLBACK)
    slotHeights[i]=slotHeight
    slotTops[i]=slotTop
    if mouse.x>=left and mouse.x<=left+cardWidth and
        mouse.y>=slotTop and mouse.y<=slotTop+slotHeight then
      hoveredIndex=i
    end
    totalSlotsHeight=totalSlotsHeight+slotHeight
    slotTop=slotTop+slotHeight+gap
  end

  local frameDt=clamp(safeNumber(ui.deltaTime(),0.016),0,0.05)
  if hoveredIndex then
    state.bannerPulseTime=state.bannerPulseTime+frameDt
  else
    state.bannerPulseTime=math.max(0,state.bannerPulseTime-frameDt*2.5)
  end
  local pulse=(math.sin(state.bannerPulseTime*5.2)+1)*0.5
  local smooth=1-math.exp(-frameDt*12)
  local maximumScale=1.08

  for i=1,#modules do
    local banner=modules[i]
    local isPaid=FREE_EDITION and banner.id~="Race"
    local selected=section=="Modes" and state.selectedMode==banner.id
    local targetScale
    if hoveredIndex then
      targetScale=(hoveredIndex==i) and (1.052+0.028*pulse) or 0.945
    else
      targetScale=selected and 1.035 or 0.955
    end
    local scaleKey=section..":"..banner.id
    local current=state.bannerScales[scaleKey]
    if not current then current=targetScale end
    local scale=current+(targetScale-current)*smooth
    state.bannerScales[scaleKey]=scale

    local drawWidth=cardWidth*scale/maximumScale
    local drawHeight=drawWidth/math.max(0.1,banner.aspect or MODE_BANNER_ASPECT_FALLBACK)
    local slotHeight=slotHeights[i]
    local x=left+(cardWidth-drawWidth)*0.5
    local y=slotTops[i]+(slotHeight-drawHeight)*0.5

    ui.setCursor(vec2(left,slotTops[i]))
    local clicked=ui.invisibleButton("##module_banner_"..section.."_"..banner.id,vec2(cardWidth,slotHeight))
    local hovered=ui.itemHovered()
    local p1=vec2(x,y)
    local p2=vec2(x+drawWidth,y+drawHeight)

    local brightness
    if not banner.enabled then
      brightness=(hoveredIndex==i) and 0.58 or 0.48
    elseif hoveredIndex then
      brightness=(hoveredIndex==i) and 1.0 or 0.72
    else
      brightness=selected and 1.0 or 0.76
    end

    ui.drawRectFilled(p1,p2,rgbm(0.025,0.03,0.04,1.0))
    if banner.image then ui.drawImage(banner.image,p1,p2,rgbm(brightness,brightness,brightness,1.0),nil,nil,ui.ImageFit.Fit) end

    if isPaid then
      ui.drawRectFilled(p1,p2,rgbm(0.12,0.14,0.17,0.42))
      local cx=(p1.x+p2.x)*0.5
      local h=drawHeight
      local lockW=math.max(24,math.min(34,h*0.25))
      local shackleR=lockW*0.31
      local bodyTop=p1.y+h*0.16
      local bodyBottom=p1.y+h*0.35
      local shackleCenter=vec2(cx,bodyTop+shackleR*0.72)
      local lockColor=rgbm(0.93,0.95,0.97,1.0)
      local holeColor=rgbm(0.24,0.27,0.30,1.0)
      ui.drawCircle(shackleCenter,shackleR,lockColor,24,math.max(2.5,h*0.022))
      ui.drawRectFilled(vec2(cx-shackleR-2,bodyTop),
        vec2(cx+shackleR+2,bodyTop+shackleR+3),rgbm(0.12,0.14,0.17,0.42))
      ui.drawRectFilled(vec2(cx-lockW*0.5,bodyTop),
        vec2(cx+lockW*0.5,bodyBottom),lockColor,math.max(2,h*0.025))
      ui.drawCircleFilled(vec2(cx,bodyTop+h*0.075),math.max(2,h*0.025),holeColor,16)
      ui.drawRectFilled(vec2(cx-h*0.012,bodyTop+h*0.075),
        vec2(cx+h*0.012,bodyTop+h*0.135),holeColor)
      local paidMin=vec2(p1.x+8,p1.y+h*0.36)
      local paidMax=vec2(p2.x-8,p1.y+h*0.46)
      local paidSize=math.max(8,math.min(16,h*0.11))
      if ui.dwriteDrawTextClipped then
        ui.dwriteDrawTextClipped("Paid version",paidSize,paidMin,paidMax,
          ui.Alignment.Center,ui.Alignment.Center,false,rgbm(0.96,0.97,0.98,1.0))
      else
        ui.drawTextClipped("Paid version",paidMin,paidMax,rgbm(0.96,0.97,0.98,1.0),vec2(0.5,0.5))
      end
      local linkMin=vec2(p1.x+8,p1.y+h*0.47)
      local linkMax=vec2(p2.x-8,p1.y+h*0.57)
      local linkSize=math.max(7,math.min(13,h*0.095))
      local linkColor=rgbm(0.35,0.72,1.0,1.0)
      if ui.dwriteDrawTextClipped then
        ui.dwriteDrawTextClipped("boosty.to/revdaemon",linkSize,linkMin,linkMax,
          ui.Alignment.Center,ui.Alignment.Center,false,linkColor)
      else
        ui.drawTextClipped("boosty.to/revdaemon",linkMin,linkMax,linkColor,vec2(0.5,0.5))
      end
    end

    if isPaid then
      local frameAlpha=(hoveredIndex==i) and 1.0 or 0.92
      ui.drawRect(p1,p2,rgbm(0.0,0.58,1.0,frameAlpha),
        (hoveredIndex==i) and 6 or 5,ui.CornerFlags.All,2.0)
    elseif selected then
      ui.drawRect(p1,p2,rgbm(1,1,1,1),2,ui.CornerFlags.All,2.0)
    elseif hovered then
      ui.drawRect(p1,p2,rgbm(0.88,0.92,1,0.72),2,ui.CornerFlags.All,1.0)
    end

    local titleMin=vec2(p1.x+16,p1.y+drawHeight*0.58)
    local titleMax=vec2(p2.x-16,p2.y-5)
    local titleSize=math.max(18,math.min(30,drawHeight*0.24))
    if ui.dwriteDrawTextClipped then
      ui.dwriteDrawTextClipped((banner.label or banner.name),titleSize,titleMin,titleMax,
        ui.Alignment.Start,ui.Alignment.Center,false,rgbm(1,1,1,1))
    else
      ui.drawTextClipped((banner.label or banner.name),titleMin,titleMax,rgbm(1,1,1,1),vec2(0,0.5))
    end

    if clicked then
      if isPaid then
        if os and type(os.openURL)=="function" then
          local openOK,openErr=pcall(os.openURL,"https://boosty.to/revdaemon")
          if not openOK then state.status="Не удалось открыть Boosty: "..tostring(openErr) end
        else
          state.status="https://boosty.to/revdaemon"
        end
      elseif banner.enabled then
        selectMode(banner.id)
      else
        state.status="Модуль не готов: "..tostring(banner.name)
      end
    end

    ui.setCursor(vec2(start.x,slotTops[i]+slotHeight+gap))
  end

  local contentBottom=start.y+verticalPadding+totalSlotsHeight+
    gap*(#modules-1)+verticalPadding
  ui.setCursor(vec2(start.x,contentBottom))
end

local function drawModuleBanners(modules, section)
  -- Use the main app window scrollbar; a nested child window created a second bar.
  drawModuleBannerList(modules,section)
end

local function drawModeBanners() drawModuleBanners(MODE_BANNERS,"Modes") end

function windowTutorial(dt)
  ui.drawRectFilled(vec2(0,0),ui.windowSize(),rgbm(0.32,0.32,0.32,1),0)
  local english=Locale.get()=="En"
  local steps=english and TUTORIAL_STEPS_EN or TUTORIAL_STEPS_RU
  local step=steps[state.tutorialStep] or steps[1]
  if ui.button(english and "Close" or "Закрыть",vec2(84,24)) then
    state.tutorialVisible=false
    return
  end
  if english then
    ui.header("REVDAEMON GUIDE")
  else
    ui.header("РУКОВОДСТВО REVDAEMON")
  end
  ui.text(string.format(english and "Step %d of %d" or "Шаг %d из %d",state.tutorialStep,#steps))
  ui.separator()
  -- Fixed content height keeps the navigation controls anchored at the bottom.
  local contentHeight=math.max(160,ui.availableSpaceY()-48)
  ui.childWindow("##tutorial_step_content",vec2(0,contentHeight),true,ui.WindowFlags.None,function()
    ui.header(step.title)
    local actions=step.actions
    for _,action in ipairs(actions) do
      ui.textWrapped(action)
    end
  end)
  ui.separator()
  local footerWidth=ui.availableSpaceX()
  local buttonWidth=120
  if ui.button(english and "Back" or "Назад",vec2(buttonWidth,30)) then
    state.tutorialStep=math.max(1,state.tutorialStep-1)
  end
  ui.sameLine(math.max(buttonWidth+8,footerWidth-buttonWidth),0)
  if state.tutorialStep<#steps then
    if ui.button(english and "Next" or "Далее",vec2(buttonWidth,30)) then
      state.tutorialStep=math.min(#steps,state.tutorialStep+1)
    end
  else
    if ui.button(english and "Finish" or "Завершить",vec2(buttonWidth,30)) then
      writeTutorialCompleted()
      state.tutorialVisible=false
    end
  end
end


function windowMain(dt)
  local okDraw,errDraw=pcall(function()
    if state.tutorialVisible then
      windowTutorial(dt)
    else
    ui.tabBar("RoutePilotTabs", ui.TabBarFlags.NoTooltip, function()
      ui.tabItem("Режимы", function()
        drawModeBanners()
      end)
      ui.tabItem("Карта", function()
        local tutorialButtonColor=rgbm(0.24,0.24,0.24,1)
        ui.pushStyleColor(ui.StyleColor.Button,tutorialButtonColor)
        ui.pushStyleColor(ui.StyleColor.ButtonHovered,tutorialButtonColor)
        ui.pushStyleColor(ui.StyleColor.ButtonActive,tutorialButtonColor)
        local tutorialClicked=ui.button(Locale.get()=="Ru" and "Обучение" or "Tutorial",vec2(104,26))
        ui.popStyleColor(3)
        if tutorialClicked then
          state.tutorialStep=1
          state.tutorialVisible=true
        end
        ui.text(string.format("Точек: %d | %s",#state.nodes,state.status))

        -- Road-width presets are always the first control row.
        local presetGap=4
        local presetWidth=math.max(1,(ui.availableSpaceX()-presetGap*3)/4)
        for idx=1,4 do
          if idx>1 then ui.sameLine(0,presetGap) end
          local label=string.format("%d %s",idx,idx==1 and "машина" or "машины")
          if stateButton(label,vec2(presetWidth,26),state.widthPreset==idx) then
            applyWidthPreset(idx)
          end
        end

        local pairGap=4
        -- Recording controls; route closure is automatic on return to start.
        local recordWidth=math.max(1,(ui.availableSpaceX()-pairGap)*0.5)
        if stateButton("Запись линии",vec2(recordWidth,26),state.recLine) then
          if not state.recLine then
            stopCustomMode("route recording")
            stopArmageddonMode("Armageddon остановлен: запись линии")
            stopDriftMode("Drift Mode остановлен: запись линии")
            invalidateDriftPath()
          end
          state.recLine=not state.recLine
          if state.recLine then
            if state.recBounds then finishBoundsRecording() end
            local recordingCar=ac.getCar(0)
            local oldCount=#state.nodes
            if oldCount>=2 and recordingCar then
              -- Resume from the nearest saved segment. Keep the route prefix up
              -- to the player and discard everything ahead of that point.
              restoreLoopSource()
              -- First identify the correct route branch from the source nodes,
              -- then refine the resume point against the exact spline used by AI,
              -- map and boundary rendering.
              local hintSeg,hintT=findResumeSegment(
                recordingCar.position,state.arrowFocusSegment or 1,recordingCar.look)
              local source=state.nodes
              local sourceL,sourceR=state.boundsL,state.boundsR
              local sourceGeometry=getRouteGeometry()
              local hintS=sourceGeometry and
                Geometry.distanceAt(sourceGeometry,hintSeg,hintT) or nil
              local projection=hintS and Geometry.project(
                sourceGeometry,recordingCar.position,hintS,
                recordingCar.look,0,0,true) or nil
              local seamSample=projection and
                Geometry.sample(sourceGeometry,projection.s) or nil
              local seg=seamSample and seamSample.seg or nil
              local t=seamSample and seamSample.t or nil
              local resumeDistance=projection and projection.distance or math.huge
              if not seamSample or not seg or not t or resumeDistance>2.5 then
                state.recLine=false
                state.status=string.format(
                  "Продолжение записи: подъедьте ближе к линии (%.1f м)",resumeDistance)
                writeLog("RESUME_SPLINE_REJECT raw_hint=%s spline_distance=%.3f",
                  tostring(hintS),resumeDistance)
                return
              end
              local geometryCount=sourceGeometry.nodeCount or #source
              local nextIndex=seg<geometryCount and seg+1 or
                (state.loopRoute and 1 or math.min(seg+1,#source))
              local projected=vec3(seamSample.x,seamSample.y,seamSample.z)
              local projectedL=lerp(safeNumber(sourceL[seg],-3.5),
                safeNumber(sourceL[nextIndex],-3.5),t)
              local projectedR=lerp(safeNumber(sourceR[seg],3.5),
                safeNumber(sourceR[nextIndex],3.5),t)
              local trimmed,trimmedL,trimmedR={},{},{}
              -- Rebuild a short approach to the splice from the exact old
              -- spline. Keeping the original sparse nodes right up to the
              -- cut makes the new Catmull-Rom spline overshoot when the new
              -- recording leaves in a different direction, creating loops
              -- and crossed "ghost" segments on the map.
              local blendLength=math.min(10.0,math.max(6.0,projection.s or 0))
              local blendStartS=math.max(0.0,(projection.s or 0)-blendLength)
              local blendStart=Geometry.sample(sourceGeometry,blendStartS)
              local firstBlendSeg=blendStart and blendStart.seg or 1
              for i=1,math.max(0,firstBlendSeg-1) do
                trimmed[#trimmed+1]=source[i]
                trimmedL[#trimmedL+1]=safeNumber(sourceL[i],-3.5)
                trimmedR[#trimmedR+1]=safeNumber(sourceR[i],3.5)
              end
              local blendSteps=math.max(2,math.ceil((projection.s-blendStartS)/2.0))
              local minSeamSpacing=math.max(0.75,CFG.RECORD_DISTANCE*0.5)
              local function appendBlendSample(sample)
                if not sample then return end
                local sampleSeg=clamp(sample.seg or 1,1,geometryCount)
                local sampleNext=sampleSeg<geometryCount and sampleSeg+1 or
                  (sourceGeometry.loop and 1 or math.min(sampleSeg+1,#source))
                local left=lerp(safeNumber(sourceL[sampleSeg],-3.5),
                  safeNumber(sourceL[sampleNext],-3.5),sample.t or 0)
                local right=lerp(safeNumber(sourceR[sampleSeg],3.5),
                  safeNumber(sourceR[sampleNext],3.5),sample.t or 0)
                local point=vec3(sample.x,sample.y,sample.z)
                local previous=trimmed[#trimmed]
                if not previous or flatDist(previous,point)>minSeamSpacing then
                  trimmed[#trimmed+1]=point
                  trimmedL[#trimmedL+1]=left
                  trimmedR[#trimmedR+1]=right
                else
                  trimmed[#trimmed]=point
                  trimmedL[#trimmedL]=left
                  trimmedR[#trimmedR]=right
                end
              end
              for step=0,blendSteps do
                local distance=blendStartS+(projection.s-blendStartS)*step/blendSteps
                appendBlendSample(step==blendSteps and seamSample or
                  Geometry.sample(sourceGeometry,distance))
              end
              -- The last rebuilt point is the exact splice point. It becomes
              -- the shared endpoint of the old approach and the new recording.
              if #trimmed==0 then
                trimmed[1]=projected
                trimmedL[1]=projectedL
                trimmedR[1]=projectedR
              else
                trimmed[#trimmed]=projected
                trimmedL[#trimmedL]=projectedL
                trimmedR[#trimmedR]=projectedR
              end
              writeLog("RESUME_SPLINE_PROJECT seg=%d t=%.5f distance=%.3f raw_hint=%s spacing_min=%.2f",
                seg,t,resumeDistance,tostring(hintS),minSeamSpacing)
              state.nodes,state.boundsL,state.boundsR=trimmed,trimmedL,trimmedR
              state.routeSeam=nil
              state.boundarySeamOffsets={}; state.boundarySeamRightOffsets={}; state.boundarySeamPending=nil
              state.recordDistance=0.0
              for i=2,#trimmed do
                state.recordDistance=state.recordDistance+
                  flatDist(trimmed[i-1],trimmed[i])
              end
              -- Continue from the exact route projection, not from an extra
              -- off-centre car-position node. Preserve both edge offsets at
              -- the seam and use their actual width as the first recording key.
              state.recordingStartNode=#trimmed
              state.resumeBoundaryBias=(projectedL+projectedR)*0.5
              state.loaded=false
            else
              state.nodes={}; state.boundsL={}; state.boundsR={}
              state.loopClosureOriginalBounds=nil
              state.previewFocusSegment=nil
              state.routeSeam=nil
              state.boundarySeamOffsets={}; state.boundarySeamRightOffsets={}; state.boundarySeamPending=nil
              state.recordDistance=0.0
              if recordingCar then addPoint(recordingCar.position) end
            end
            state.surfacePointCache={}; state.loopClosureOriginalCount=nil; state.p={}; state.arrowFocusSegment=1
            state.playerTelemetry=nil; state.routeGeometry=nil
            state.routeMetricCount=nil; state.routeMetricSeam=state.routeSeam
            state.endRouteMetrics=nil; state.endRouteMetricCount=nil
            state.arrowRouteMetrics=nil; state.arrowProgress=nil
            state.loaded=false; state.recBounds=false; state.boundsEdit=nil
            state.loopRoute=false
            saveLoopPreference()
            if oldCount>=2 and recordingCar then
              local seamIndex=state.recordingStartNode or #state.nodes
              local seamWidth=math.max(0.5,
                safeNumber(state.boundsR[seamIndex],3.5)-
                safeNumber(state.boundsL[seamIndex],-3.5))
              state.lineWidthKeys={{s=state.recordDistance,width=seamWidth}}
            else
              state.recordingStartNode=1
              state.resumeBoundaryBias=0.0
              state.lineWidthKeys={{s=state.recordDistance,width=WIDTH_PRESETS[state.widthPreset]}}
            end
            state.status="Запись линии продолжается от текущего положения..."
          else
            -- Finalize and activate an open route immediately. Saving and
            -- AI lineup are part of stopping the recorder, not a separate
            -- Load-button operation.
            invalidateDriftPath()
            if #state.nodes>=2 then
              saveLine()
              state.loaded=true
              state.status=string.format("Маршрут готов: %d точек, ИИ размещается на трассе",#state.nodes)
              writeLog("ROUTE_RECORDING_FINISHED points=%d auto_saved=true",#state.nodes)
              flushLog()
            else
              state.loaded=false
              state.status="Недостаточно точек для маршрута"
            end
          end
        end
        ui.sameLine(0,pairGap)
        if stateButton("Запись границ",vec2(recordWidth,26),state.recBounds) then
          if state.recBounds then
            finishBoundsRecording()
          else
            local player=ac.getCar(0)
            if player then
              state.recLine=false
              startBoundsRecording(player)
            end
          end
        end

        -- Visual overlays; both visibility and boundary appearance survive restarts.
        local visualGap=4
        local settingsButtonWidth=26
        local visualWidth=math.max(1,
          (ui.availableSpaceX()-visualGap*2-settingsButtonWidth)*0.5)
        if stateButton(state.showWorldLines and "Скрыть линии" or "Показать линии",
            vec2(visualWidth,24),state.showWorldLines) then
          state.showWorldLines=not state.showWorldLines
          uiPreferences.showWorldLines=state.showWorldLines
          writeLog("WORLD_LINES %s",state.showWorldLines and "ON" or "OFF")
        end
        ui.sameLine(0,visualGap)
        if stateButton("Большие границы",vec2(visualWidth,24),state.showBounds) then
          state.showBounds=not state.showBounds
          uiPreferences.showBounds=state.showBounds
          writeLog("WORLD_BOUNDARIES %s",state.showBounds and "ON" or "OFF")
          flushLog()
        end
        ui.sameLine(0,visualGap)
        if ui.iconButton(ui.Icons.Settings,vec2(settingsButtonWidth,24)) then
          ui.openPopup("RoutePilotBoundsSettings")
        end
        if ui.beginPopup("RoutePilotBoundsSettings",ui.WindowFlags.AlwaysAutoResize) then
          ui.header("Настройки больших границ")
          if ui.colorPicker("Цвет границ",state.boundsColor,
              ui.ColorPickerFlags.PickerHueWheel) then
            uiPreferences.boundsColorR=state.boundsColor.r
            uiPreferences.boundsColorG=state.boundsColor.g
            uiPreferences.boundsColorB=state.boundsColor.b
          end
          local glow,glowChanged=ui.slider(
            "Яркость свечения",state.boundsGlow,0.0,100.0,"%.1f")
          if glowChanged then
            state.boundsGlow=clamp(glow,0.0,100.0)
            uiPreferences.boundsGlow=state.boundsGlow
          end
          ui.endPopup()
        end

        local actionGap=4
        local actionWidth=math.max(1,(ui.availableSpaceX()-actionGap*2)/3)
        if ui.button("Сохранить",vec2(actionWidth,24)) then saveLine() end
        ui.sameLine(0,actionGap)
        if ui.button("Загрузить",vec2(actionWidth,24)) then loadLine() end
        ui.sameLine(0,actionGap)
        if ui.button("Очистить",vec2(actionWidth,24)) then
          stopCustomMode("route cleared")
          stopArmageddonMode("Armageddon остановлен: маршрут очищен")
          if state.driftMode and Drift then Drift.releaseAll() end
          state.driftMode=false
          state.selectedMode="Race"
          invalidateDriftPath()
          state.nodes={}; state.surfacePointCache={}; state.p={}; state.boundsL={}; state.boundsR={}; state.boundarySeamOffsets={}; state.boundarySeamRightOffsets={}; state.loopClosureOriginalBounds=nil; state.boundarySeamPending=nil; state.routeSeam=nil; state.routeGeometry=nil; state.routeMetricCount=nil; state.routeMetricSeam=nil; state.previewFocusSegment=nil; state.arrowRouteMetrics=nil; state.arrowProgress=nil
          state.boundsEdit=nil; state.lineWidthKeys={}; state.recordDistance=0.0
          state.status="Очищено"; state.loaded=false
        end

        ui.separator()
        ui.dummy(vec2(1,6))
        local ws=ui.windowSize()
        -- Keep the original map top/scale when controls fit. If UI scaling or
        -- a smaller window pushes the controls lower, move the map with them.
        local mapTop=math.max(CFG.MAP_TOP,ui.getCursorY())
        if #state.nodes>=2 then
          if ws.y>mapTop+1 then
            if ui.pushClipRect and ui.popClipRect then
              ui.pushClipRect(vec2(0,mapTop),ws)
            end
            drawMapInRect(vec2(0,mapTop),vec2(ws.x,ws.y))
            if ui.pushClipRect and ui.popClipRect then
              ui.popClipRect()
            end
            ui.dummy(vec2(1,math.max(1,ws.y-mapTop)))
          else
            ui.dummy(vec2(1,math.max(1,mapTop-ws.y+80)))
          end
        else
          ui.text("Нет линии — нажмите «Запись линии»")
        end
      end)
      ui.tabItem("Dev", function()
        local updateLabel=state.updateBusy and "Обновление..." or "Обновить приложение"
        if stateButton(updateLabel,vec2(ui.availableSpaceX(),34),state.updateBusy) and not state.updateBusy then
          if not Updater then
            state.updateStatus="Модуль обновления недоступен"
          else
            state.updateBusy=true
            state.updateStatus="Подключение к GitHub..."
            local started,reason=Updater.start(
              function(message) state.updateStatus=tostring(message or "") end,
              function(success,message)
                state.updateBusy=false
                state.updateStatus=tostring(message or "")
                if success then ac.restartApp() end
              end)
            if not started then
              state.updateBusy=false
              state.updateStatus=tostring(reason or "Не удалось начать обновление")
            end
          end
        end
        if state.updateStatus~="" then ui.text(state.updateStatus) end
        ui.separator()
        ui.text("Language")
        local currentLanguage=Locale.get()
        if ui.button("En",vec2(54,24)) and currentLanguage~="En" then Locale.set("En") end
        if ui.sameLine then ui.sameLine() end
        if ui.button("Ru",vec2(54,24)) and currentLanguage~="Ru" then Locale.set("Ru") end
        ui.separator()
        ui.text("Диагностика контроллера RoutePilot")
        local logButtonLabel=state.logsEnabled and "Отключить логи" or "Включить логи"
        if stateButton(logButtonLabel,vec2(ui.availableSpaceX(),28),
            not state.logsEnabled) then
          setLogsEnabled(not state.logsEnabled)
        end
        ui.text(state.logsEnabled and
          "Логирование включено. При отключении прекращаются запись, сбор снимков телеметрии и подробная диагностика." or
          "Логирование отключено: запись в файл, снимки телеметрии и расчёты подробной диагностики остановлены.")
        ui.separator()
        ui.text("Подробная телеметрия рулевого управления и динамики автомобиля.")
        if stateButton("Логи руля",vec2(ui.availableSpaceX(),28),state.steeringDiagnostics) then
          state.steeringDiagnostics=not state.steeringDiagnostics
          uiPreferences.steeringDiagnostics=state.steeringDiagnostics
          writeLog("STEERING_DIAGNOSTICS %s",state.steeringDiagnostics and "ON" or "OFF")
          flushLog()
        end
        ui.text(not state.logsEnabled and
          "Расчёты подробной диагностики приостановлены общим переключателем логов." or
          (state.steeringDiagnostics and
          "Подробные STEER_DIAG и DYN_TRACE включены для ИИ; PLAYER_DYN_TRACE — для ручного управления игроком. Обычные CAR= строки записываются отдельно." or
          "Подробная диагностика неактивна. Записываются только обычные CAR= строки."))

        ui.separator()
        ui.text("Ускоренное завершение текущего раунда Armageddon.")
        if stateButton("Автораунд",vec2(ui.availableSpaceX(),34),false) then
          if Armageddon and type(Armageddon.autoRound)=="function" then
            local callOK,finished,place=pcall(Armageddon.autoRound)
            if callOK and finished then
              state.autoRoundStatus=place==1 and
                "Автораунд завершён: победа!" or
                string.format("Автораунд завершён: %d-е место",place)
            else
              state.autoRoundStatus="Автораунд: "..tostring(callOK and place or finished)
            end
          else
            state.autoRoundStatus="Контроллер Armageddon недоступен"
          end
        end
        if state.autoRoundStatus then ui.text(state.autoRoundStatus) end
        ui.separator()
        ui.text("Сбросить весь прогресс карьеры Armageddon и начать с последнего места.")
        if stateButton("Сброс карьеры",vec2(ui.availableSpaceX(),34),false) then
          if state.armageddonMode then
            stopArmageddonMode("Карьера сброшена")
          end
          if Armageddon and type(Armageddon.resetCareer)=="function" then
            local resetOK,resetResult=pcall(Armageddon.resetCareer)
            state.careerResetStatus=resetOK and resetResult and
              "Карьера сброшена. Стартовая позиция: 21-е место." or
              ("Ошибка сброса карьеры: "..tostring(resetResult))
          else
            state.careerResetStatus="Контроллер Armageddon недоступен"
          end
        end
        if state.careerResetStatus then ui.text(state.careerResetStatus) end
      end)
    end)
    end
  end)
  if not okDraw then
    if state.logsEnabled and logger then
      writeLog("UI_ERROR err=%s",tostring(errDraw))
      flushLog()
      pcall(ui.text,"UI error (в логе)")
    else
      pcall(ui.text,"UI error")
    end
  end
end
if ac.onRelease then
  ac.onRelease(function()
    stopCustomMode("application released")
    if Armageddon then pcall(Armageddon.stop) end
    if Drift then
        Drift.releaseAll()
    end
    for idx in pairs(state.p) do releaseCar(idx) end
    if ui.unloadImage then
      for i=1,#MODE_BANNERS do
        local banner=MODE_BANNERS[i]
        if banner.decoded and banner.image then pcall(ui.unloadImage,banner.image) end
      end
    end
    if state.logsEnabled and logger and logger.shutdown then
      pcall(logger.shutdown,logger,"RoutePilot released")
    end
  end)
end
local function installTrackFastLane()
  if not io or type(io.available)~="function" or not io.available() then
    state.status="Для установки fast_lane.ai требуется полный доступ CSP к файлам"
    return
  end

  local tracksRoot=ac.getFolder and ac.FolderID and ac.getFolder(ac.FolderID.ContentTracks) or ""
  local trackID=ac.getTrackID and ac.getTrackID() or ""
  if tracksRoot=="" or trackID=="" then
    state.status="Не удалось определить папку текущей трассы"
    return
  end

  -- Prefer CSP's full track ID with "/" as a separator: it includes the
  -- selected layout folder, for example rt_lime_rock_park/no_chicane.
  local trackDirs={}
  local function addTrackDir(value)
    if type(value)=="string" and value~="" then
      value=value:gsub("\\","/")
      local candidate=tracksRoot.."/"..value
      for i=1,#trackDirs do
        if io.arePathsEqual and io.arePathsEqual(trackDirs[i],candidate) then return end
        if trackDirs[i]==candidate then return end
      end
      trackDirs[#trackDirs+1]=candidate
    end
  end

  if type(ac.getTrackFullID)=="function" then
    local ok,fullTrackID=pcall(ac.getTrackFullID,"/")
    if ok then addTrackDir(fullTrackID) end
  end

  local layout=ac.getTrackLayout and ac.getTrackLayout() or ""
  if layout~="" then addTrackDir(trackID.."/"..layout) end
  addTrackDir(trackID)

  local trackDir=nil
  for i=1,#trackDirs do
    if io.dirExists(trackDirs[i]) then
      trackDir=trackDirs[i]
      break
    end
  end
  if not trackDir then
    state.status="Не найдена папка трассы или её выбранного layout"
    return
  end

  local aiDir=trackDir.."/ai"
  local targetPath=aiDir.."/fast_lane.ai"
  local sourcePath=ac.dirname().."/fast_lane.ai"
  if not io.fileExists(sourcePath) then
    state.status="В папке RevDaemon не найден fast_lane.ai"
    return
  end

  -- Read and validate the bundled file before considering an existing target.
  -- A short/partial fast_lane.ai must never be treated as an installed copy.
  local data=io.load(sourcePath)
  if type(data)~="string" or #data<10000 then
    state.status="Исходный fast_lane.ai повреждён или неполный"
    return
  end

  local targetData=nil
  if io.fileExists(targetPath) then
    targetData=io.load(targetPath)
    if type(targetData)~="string" then
      state.status="Не удалось прочитать существующий fast_lane.ai: "..targetPath
      return
    end

    -- Keep any existing racing line that is at least 100 KB.
    -- Only replace a short/incomplete file; the bundled full line is installed
    -- when the target is missing or smaller than the 100 KB threshold.
    if #targetData>=100*1024 then
      return
    end

    -- Preserve the existing short file before replacing it.
    local backupPath=targetPath..".bak"
    local backupSaved=io.save(backupPath,targetData,true)
    if not backupSaved then
      state.status="Не удалось сохранить резервную копию fast_lane.ai: "..backupPath
      return
    end
    local backupData=io.load(backupPath)
    if type(backupData)~="string" or backupData~=targetData then
      state.status="Проверка резервной копии fast_lane.ai не пройдена: "..backupPath
      return
    end
  end

  if not io.dirExists(aiDir) then
    local created=io.createDir(aiDir)
    if not created and not io.dirExists(aiDir) then
      state.status="Не удалось создать папку ai в папке трассы"
      return
    end
  end

  -- Replace an existing incomplete or different file, then verify the bytes
  -- actually written. Restart only after a complete, verified installation.
  local saved=io.save(targetPath,data,true)
  if not saved then
    state.status="Не удалось записать fast_lane.ai в "..targetPath
    return
  end
  local verified=io.load(targetPath)
  if type(verified)~="string" or #verified~=#data or verified~=data then
    state.status="Проверка fast_lane.ai после записи не пройдена: "..targetPath
    return
  end

  state.status="fast_lane.ai установлен ("..tostring(#verified).." байт). Перезапуск Assetto Corsa..."
  ac.restartAssettoCorsa()
end

state.activeTrackTag=getTrackTag()
loadLoopPreference(state.activeTrackTag)
loadLine()
local installOK,installError=pcall(installTrackFastLane)
if not installOK then state.status="Ошибка установки fast_lane.ai: "..tostring(installError) end
writeLog("ROUTEPILOT 0.9.20 UNIVERSAL_LOOP INITIALIZED track=%s points=%d loop=%s",getTrackTag(),#state.nodes,tostring(state.loopRoute))
flushLog()