local Application = {}
-- RoutePilot application composition (CSP 0.3.2-preview2).
-- THE TRACE SAID IT ALL: 184 s of session, ZERO CAR_INIT/CAR= lines — the
-- cars were never adopted (the spawn gate blocked driving forever) and drove
-- on the STOCK game AI: that is where the zigzags, burnouts, wall-hunting
-- and ignoring the player came from. Fixes:
--  * INSTANT ADOPTION: every active AI car is adopted from the very first
--    update, unconditionally. Spawn teleport runs in parallel and never
--    blocks driving. Telemetry (CAR= lines) returns to the trace.
--  * UI errors are LOGGED now (were silently swallowed) — any windowMain
--    failure lands in routepilot_trace.txt as UI_ERROR.
--  * Recording render: line/bounds shown 30 m AHEAD of the player only
--    (data still written only under the car); loop closing segment is
--    never drawn far away. Finished track ("Показать линии"): the whole
--    route renders at long distance (600 m from camera).
--  * Map: bigger scale (padding 16 -> 6), thicker lines (3 px), bounds
--    drawn with a minimum 10 px offset from the AI line so they are
--    clearly separate. Every AI car is also drawn as a labeled dot.
--  * Bounds re-record button "Запись границ" works from anywhere (denied
--    only if the player starts outside the current bounds), smooth joints.

local ModeRuntime = require("mode_runtime")
local MapViewFactory = require("map_view")
local RaceRuntime = require("race_runtime")
local okLogger, Logger = pcall(require, "logger")
if not okLogger or type(Logger) ~= "table" then Logger = nil end
local okDrift, Drift = pcall(require, "drift_controller")
if not okDrift or type(Drift) ~= "table" or not Drift.build or not Drift.updateAll then Drift = nil end
local okArmageddon, Armageddon = pcall(require, "armageddon_controller")
local armageddonLoadError = nil
if not okArmageddon then
  armageddonLoadError = tostring(Armageddon)
  Armageddon = nil
elseif type(Armageddon) ~= "table" or
    type(Armageddon.start) ~= "function" or type(Armageddon.update) ~= "function" then
  armageddonLoadError = "armageddon_controller returned an invalid module"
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
  PREVIEW_AHEAD=30.0, PREVIEW_BACK=8.0, DRAW_RANGE=600.0,
  BOUNDS_MIN_PASS=3.0, SAFE_RESPAWN_CLEAR=8.0,
  MAP_TOP=205.0, MAP_PAD=6.0, MAP_MIN_OFFSET=10.0,
}
local WIDTH_PRESETS = {3, 7, 11, 15}

-- Persist user-facing interface toggles and selections between sessions.
local uiPreferenceDefaults = {
  showWorldLines=false, showBounds=true, steeringDiagnostics=false, logsEnabled=true, widthPreset=2,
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
uiPreferences.logsEnabled=uiPreferences.logsEnabled~=false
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
  enabled=true, recLine=false, recBounds=false, loopRoute=true,
  followGap=8.0, widthPreset=initialWidthPreset,
  boundsColor=initialBoundsColor, boundsGlow=initialBoundsGlow,
  surfacePointCache={},
  boundsL={}, boundsR={}, recBoundsSeg=0, boundsEdit=nil,
  recordDistance=0.0, lineWidthKeys={},
  showWorldLines=uiPreferences.showWorldLines==true,
  showBounds=uiPreferences.showBounds~=false,
  nodes={}, status="Готов", logAccum=0, loaded=false,
  playerAutopilotLast=false, steeringDiagnostics=uiPreferences.steeringDiagnostics==true,
  logsEnabled=uiPreferences.logsEnabled==true,
  activeTrackTag=nil,
  arrowFocusSegment=1, arrowRouteMetrics=nil, arrowProgress=nil,
  arrowCornerGroups=nil, arrowCornerGroupsMetrics=nil,
  arrowVisibleGroupKeys={},
  selectedMode="Race", bannerPulseTime=0, bannerScales={}, modeBannerAssetsLoaded=false,
}

-- Dedicated mutable Race runtime. No proxy or write-through into App state.
local modeRuntime = ModeRuntime.new("Race")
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
local function setLogsEnabled(enabled)
  enabled=enabled==true
  if state.logsEnabled==enabled then return end
  state.logsEnabled=enabled
  RaceRuntime.setLoggingEnabled(enabled)
  uiPreferences.logsEnabled=enabled
  state.logAccum=0
  if not enabled then
    -- Drop the unflushed in-memory batch as well: turning logging off must not
    -- cause delayed disk writes if the app later flushes for another reason.
    if logger then
      logger.lines={}
      logger.dirty=false
    end
    return
  end
  createLogger()
  writeLog("LOGGING_ENABLED source=Dev")
  flushLog()
end
local function stopDriftMode(reason)
  if not modeRuntime:isActive("Drift") then return end
  modeRuntime:setActive("Race")
  state.selectedMode="Race"
  if Drift then Drift.releaseAll() end
  RaceRuntime.resetCars()
  state.status=reason or "Drift Mode: остановлен"
  writeLog("DRIFT_MODE_OFF reason=%s",tostring(reason or "user"))
  flushLog()
end
local function stopArmageddonMode(reason)
  if not modeRuntime:isActive("Armageddon") then return end
  modeRuntime:setActive("Race")
  if Armageddon and Armageddon.stop then pcall(Armageddon.stop) end
  if state.selectedMode=="Armageddon" then state.selectedMode="Race" end
  state.status=reason or "Armageddon: остановлен"
  writeLog("ARMAGEDDON_MODE_OFF reason=%s",tostring(reason or "user"))
  flushLog()
end
local function invalidateDriftPath()
  if Drift and Drift.invalidateRoute then Drift.invalidateRoute() end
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
  if appDir~="" then
    local tracksDir=appDir.."/lua/RoutePilot/Tracks"
    if io and io.createDir then pcall(io.createDir,tracksDir) end
    return tracksDir.."/line_"..tag..".txt"
  end
  return "Tracks/line_"..tag..".txt"
end
local function getLegacyLineFilePath()
  local appDir=""
  if ac.getFolder and ac.FolderID then
    appDir=ac.getFolder(ac.FolderID.ACApps) or ""
  end
  local tag=string.gsub(getTrackTag(),"[^%w_%-]","_")
  if appDir~="" then return appDir.."/lua/RoutePilot/line_"..tag..".txt" end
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
    local function readBoundsFile(path)
      local ok,f=pcall(io.open,path,"r")
      if not ok or not f then return nil end
      local success,raw=pcall(function()
        local c=f:read("*all"); f:close(); return c
      end)
      if not success or type(raw)~="string" or raw=="" then return nil end
      local L,R={},{}
      for line in string.gmatch(raw,"[^\r\n]+") do
        local ls,rs=string.match(line,"^%s*([%-0-9%.]+)%s+([%-0-9%.]+)%s*$")
        L[#L+1]=tonumber(ls) or -1.5
        R[#R+1]=tonumber(rs) or 1.5
      end
      if #L==n then return L,R end
      return nil
    end
    local L,R=readBoundsFile(getBoundsFilePath())
    if not L then
      local legacyPath=getLegacyBoundsFilePath()
      if legacyPath~=getBoundsFilePath() then L,R=readBoundsFile(legacyPath) end
    end
    if L and R then
      state.boundsL,state.boundsR=L,R
      invalidateArrowCornerCache()
      writeLog("BOUNDS_LOADED points=%d",n)
      return true
    end
  end
  state.boundsL,state.boundsR={},{}
  invalidateArrowCornerCache()
  local half=WIDTH_PRESETS[state.widthPreset]/2
  for i=1,n do state.boundsL[i]=-half state.boundsR[i]=half end
  writeLog("BOUNDS_DEFAULT points=%d",n)
  return false
end
-- Shared forward-facing closure connector: every mode, map and renderer use these nodes.
local function closeLoopGap()
  if not state.loopRoute or #state.nodes<3 or state.loopClosureOriginalCount then return false end
  local nodes=state.nodes
  local count=#nodes
  local first,last=nodes[1],nodes[count]
  local prev,nextNode=nodes[count-1],nodes[2]
  local dx,dz=first.x-last.x,first.z-last.z
  local gap=math.sqrt(dx*dx+dz*dz)
  state.loopClosureOriginalCount=count
  if gap<=2.0 then return false end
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
  RaceRuntime.invalidateRouteMetrics()
  state.arrowRouteMetrics=nil; state.arrowProgress=nil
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
  RaceRuntime.invalidateRouteMetrics()
  state.arrowRouteMetrics=nil; state.arrowProgress=nil
  return true
end
local finishBoundsRecording
local function saveLine()
  if state.recBounds then finishBoundsRecording() end
  if #state.nodes<2 then state.status="Недостаточно точек" return end
  closeLoopGap()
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
    flushLog()
  else state.status="Ошибка сохранения" end
end
local function loadLine()
  if state.recBounds then finishBoundsRecording() end
  stopArmageddonMode("Armageddon остановлен: маршрут перезагружен")
  stopDriftMode("Drift Mode остановлен: маршрут перезагружен")
  invalidateDriftPath()
  -- Never carry the previous track's route into a failed/missing load.
  state.nodes={}
  state.boundsL={}
  state.boundsR={}
  state.surfacePointCache={}
  state.loopClosureOriginalCount=nil
  state.loaded=false
  RaceRuntime.onTrackChanged()
  local loaded=nil
  if io and io.open then
    local ok,f=pcall(io.open,getLineFilePath(),"r")
    if ok and f then
      local success,raw=pcall(function()
        local c=f:read("*all"); f:close(); return c
      end)
      if success then loaded=parseNodes(raw) end
    end
  end
  -- Backward-compatible migration: read old root-level route files once;
  -- the next save writes them to Tracks/ without discarding the old source.
  if not loaded and io and io.open then
    local legacyPath=getLegacyLineFilePath()
    if legacyPath~=getLineFilePath() then
      local ok,f=pcall(io.open,legacyPath,"r")
      if ok and f then
        local success,raw=pcall(function()
          local c=f:read("*all"); f:close(); return c
        end)
        if success then loaded=parseNodes(raw) end
      end
    end
  end
  if not loaded and ac.storage then
    local ok,raw=pcall(ac.storage,"RP_LINE_DATA_"..getTrackTag())
    if ok and raw then loaded=parseNodes(raw) end
  end
  if loaded then
    state.nodes=loaded; state.surfacePointCache={}; state.loopClosureOriginalCount=nil
    state.loaded=true; state.arrowFocusSegment=1; state.arrowRouteMetrics=nil; state.arrowProgress=nil
    RaceRuntime.onRouteLoaded()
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
local function findNearestSeg(pos,hintSeg,allowGlobal,heading,directionAware)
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
  local back=directionAware and math.min(12,segs-1) or math.min(5,segs-1)
  local ahead=directionAware and math.min(48,segs-1)
    or math.min(segs-1,math.max(20,math.floor(segs*0.25)))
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
  local any=RaceRuntime.recordTelemetry(sim,state.logsEnabled,state.recLine)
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
local function spotIsClear(pos, exceptIndex)
  local sim=ac.getSim()
  if not sim then return true end
  for i=0,sim.carsCount-1 do
    if i~=exceptIndex then
      local other=ac.getCar(i)
      if other and other.isActive then
        local dx=other.position.x-pos.x
        local dz=other.position.z-pos.z
        if dx*dx+dz*dz < CFG.SAFE_RESPAWN_CLEAR*CFG.SAFE_RESPAWN_CLEAR then
          return false
        end
      end
    end
  end
  return true
end
-- On an open route, reaching the final segment wraps the AI to a clear
-- point near the beginning, preserving the recorded forward direction.
-- This is shared by normal driving and Drift Mode.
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
  for i=1,#state.nodes do
    if i>1 then distance=distance+flatDist(state.nodes[i-1],state.nodes[i]) end
    local width=widthFromKeys(distance,state.lineWidthKeys)
    state.boundsL[i],state.boundsR[i]=-width*0.5,width*0.5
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
    if distance<CFG.RECORD_DISTANCE then return end
    state.recordDistance=state.recordDistance+distance
  end
  state.nodes[#state.nodes+1]=vec3(pos.x,pos.y+0.1,pos.z)
  state.arrowRouteMetrics=nil; state.arrowProgress=nil
  local width=widthFromKeys(state.recordDistance,state.lineWidthKeys)
  state.boundsL[#state.nodes],state.boundsR[#state.nodes]=-width*0.5,width*0.5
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
RaceRuntime.setup({
  getAppInputs=function()
    return {
      nodes=state.nodes,
      loopRoute=state.loopRoute,
      loaded=state.loaded,
      recLine=state.recLine,
      enabled=state.enabled,
      logsEnabled=state.logsEnabled,
      steeringDiagnostics=state.steeringDiagnostics,
      followGap=state.followGap,
    }
  end,
  CFG=CFG,
  clamp=clamp, lerp=lerp, flatDist=flatDist, normalize2=normalize2,
  safeNumber=safeNumber, segmentCount=segmentCount, segEnd=segEnd,
  findNearestSeg=findNearestSeg, walkLine=walkLine, lateralOf=lateralOf,
  boundsAt=boundsAt, getVertexCurvature=getVertexCurvature, carAheadFull=carAheadFull,
  buildSpawnRouteMetrics=buildSpawnRouteMetrics,
  findRouteDistanceAtPosition=findRouteDistanceAtPosition,
  sampleSpawnRoute=sampleSpawnRoute, spotIsClear=spotIsClear,
  log=writeLog, flushLog=flushLog,
})
local mapView = MapViewFactory({
  state=state, CFG=CFG,
  isModeActive=function(mode) return modeRuntime:isActive(mode) end,
  isCarOvertaking=RaceRuntime.isOvertaking,
  getDriftRoute=function() return Drift and Drift.getRoute() end,
  clamp=clamp, lerp=lerp, flatDist=flatDist, normalize2=normalize2,
  segmentCount=segmentCount, segEnd=segEnd, findNearestSeg=findNearestSeg,
  boundsAt=boundsAt, writeLog=writeLog, flushLog=flushLog,
})
function Application.update(dt)
  if not dt or dt<=0 then return end
  dt=math.min(dt,0.05)
  local ok,err=pcall(function()
    local sim=ac.getSim()
    if not sim then return end
    local player=ac.getCar(0)
    local currentTrackTag=getTrackTag()
    if state.activeTrackTag~=currentTrackTag then
      if state.recBounds then finishBoundsRecording() end
      stopArmageddonMode("Armageddon остановлен: смена трассы")
      stopDriftMode("Drift Mode остановлен: смена трассы")
      invalidateDriftPath()
      state.activeTrackTag=currentTrackTag
      loadLoopPreference(currentTrackTag)
      RaceRuntime.onTrackChanged()
      state.loaded=false
      loadLine()
      loadBounds()
      writeLog("TRACK_CHANGED tag=%s loop=%s",currentTrackTag,tostring(state.loopRoute))
    end
    if state.recLine and player then addPoint(player.position) end
    if state.recBounds and player then updateBoundsRecording(player) end
    -- Ctrl+8 switches the player car into Assetto Corsa's native AI state.
    -- RoutePilot adopts car 0 only in that state and runs the same route,
    -- lane, traffic and control loop as every other AI car. Manual driving
    -- remains passive and is never overridden.
    local playerAI = player and player.isActive and player.isAIControlled
    if playerAI then
      RaceRuntime.clearPlayerTelemetry()
    elseif state.logsEnabled and #state.nodes>=2 and not state.recLine and
        modeRuntime:isActive("Race") then
      if player and player.isActive then
        local steerInput=0
        if ac.getControllerSteerValue then
          local okSteer,value=pcall(ac.getControllerSteerValue)
          if okSteer then steerInput=value end
        end
        local observed,observeError=RaceRuntime.observePlayer(player,dt,steerInput)
        if not observed then
          RaceRuntime.clearPlayerTelemetry()
          writeLog("PLAYER_TELEMETRY_ERROR err=%s",tostring(observeError))
        end
      end
    elseif not modeRuntime:isActive("Race") or state.recLine or not state.logsEnabled then
      RaceRuntime.clearPlayerTelemetry()
    end

    local playerRoutePilotActive = state.enabled and #state.nodes>=2 and
      modeRuntime:isActive("Race") and playerAI or false
    if playerRoutePilotActive and not state.playerAutopilotLast then
      writeLog("PLAYER_AUTOPILOT_ADOPT source=AC_NATIVE_CTRL8")
    elseif not playerRoutePilotActive and state.playerAutopilotLast then
      writeLog("PLAYER_AUTOPILOT_RELEASE")
    end
    state.playerAutopilotLast = playerRoutePilotActive == true

    -- Exactly one mode may own AI controls in each frame.
    if modeRuntime:isActive("Armageddon") then
      RaceRuntime.releaseAllCars()
      if Armageddon then Armageddon.update(sim,dt) end
    elseif modeRuntime:isActive("Drift") and state.enabled and #state.nodes>=2 then
      RaceRuntime.releaseAllCars()
      if Drift then
        Drift.updateAll(sim,dt,state.logsEnabled and writeLog or nil)
      else
        RaceRuntime.releaseAllCars()
      end
    elseif modeRuntime:isActive("Drift") then
      RaceRuntime.releaseAllCars()
      if Drift then Drift.releaseAll() end
    elseif modeRuntime:isActive("Race") and state.enabled and #state.nodes>=2 then
      local raceOK=RaceRuntime.update(sim,dt,playerAI)
      if not raceOK then
        local driverReady,driverError=RaceRuntime.getStatus()
        if not driverReady and driverError then
          state.status="Race: "..driverError
        end
      end
    else
      RaceRuntime.releaseAllCars()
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

local MODE_BANNERS = {
  {id="Race", label="RACE", file="Race.jpg", enabled=true},
  {id="Drift", label="DRIFT", file="Drift.jpg", enabled=true},
  {id="Armageddon", label="ARMAGEDDON", file="Armageddon.jpg", enabled=true},
}
local MODE_BANNER_ASPECT_FALLBACK = 868/375

local function selectMode(modeID)
  if modeID=="Race" then
    stopArmageddonMode("Race Mode: активен")
    stopDriftMode("Race Mode: активен")
    modeRuntime:setActive("Race")
    state.selectedMode="Race"
    state.status="Race Mode: активен"
    writeLog("MODE_SELECTED mode=Race")
    flushLog()
    return true
  end

  if modeID=="Armageddon" then
    if modeRuntime:isActive("Armageddon") then
      state.selectedMode="Armageddon"
      return true
    end
    if state.recLine then
      state.status="Сначала завершите запись линии"
      return false
    end
    if state.recBounds then finishBoundsRecording() end
    stopDriftMode("Drift Mode остановлен: запуск Armageddon")
    modeRuntime:setActive("Race")
    RaceRuntime.releaseAllCars()
    RaceRuntime.resetCars()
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
      modeRuntime:setActive("Race")
      modeRuntime:setActive("Armageddon")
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

  if modeID~="Drift" then return false end
  stopArmageddonMode("Armageddon остановлен: запуск Drift Mode")
  modeRuntime:setActive("Race")
  if modeRuntime:isActive("Drift") then
    state.selectedMode="Drift"
    return true
  end
  if not Drift then
    state.status="Drift module unavailable"
    writeLog("DRIFT_ENABLE_FAIL reason=MODULE_UNAVAILABLE")
    flushLog()
    return false
  end
  if state.recLine then
    state.status="Сначала завершите запись линии"
    return false
  end
  if state.recBounds then finishBoundsRecording() end

  local route=Drift.getRoute()
  local reason=nil
  if not route then
    local buildOK, builtRoute, buildReason=pcall(Drift.build,
      state.nodes,state.boundsL,state.boundsR,state.loopRoute,ac.getSim())
    if buildOK then
      route,reason=builtRoute,buildReason
    else
      reason=builtRoute
      writeLog("DRIFT_BUILD_EXCEPTION err=%s",tostring(reason))
    end
  end
  if route then
    RaceRuntime.releaseAllCars()
    RaceRuntime.resetCars()
    modeRuntime:setActive("Drift")
    state.selectedMode="Drift"
    state.status=string.format("Drift Mode: активен, точек %d",#route.samples)
    writeLog("DRIFT_MODE_ON points=%d length=%.1f wavelength=%.1f body_envelope=%.2f",
      #route.samples,route.total,safeNumber(route.weaveWavelength),
      safeNumber(route.bodyEnvelope))
    flushLog()
    return true
  end

  state.status="Drift path error: "..tostring(reason)
  writeLog("DRIFT_BUILD_FAIL reason=%s",tostring(reason))
  flushLog()
  return false
end
local function ensureModeBannerAssets()
  if state.modeBannerAssetsLoaded then return end
  local appRoot=""
  if ac.getFolder and ac.FolderID and ac.FolderID.ScriptOrigin then
    local ok,folder=pcall(ac.getFolder,ac.FolderID.ScriptOrigin)
    if ok and type(folder)=="string" then appRoot=folder end
  end

  for i=1,#MODE_BANNERS do
    local banner=MODE_BANNERS[i]
    local relativePath="Images/"..banner.file
    local imageSource=nil
    if appRoot~="" and io and io.open and ui.decodeImage then
      local opened,file=pcall(io.open,appRoot.."/"..relativePath,"rb")
      if opened and file then
        local readOK,bytes=pcall(function()
          local data=file:read("*all")
          file:close()
          return data
        end)
        if readOK and type(bytes)=="string" and #bytes>0 then
          local decodedOK,decoded=pcall(ui.decodeImage,bytes)
          if decodedOK and decoded then
            imageSource=decoded
            banner.decoded=true
          end
        elseif file then
          pcall(function() file:close() end)
        end
      end
    end

    banner.image=imageSource or relativePath
    local size=vec2(0,0)
    if ui.imageSize then
      local sizeOK,value=pcall(ui.imageSize,banner.image)
      if sizeOK and value then size=value end
    end
    if (not size.x or size.x<=1 or not size.y or size.y<=1) and ui.isImageReady then
      pcall(ui.isImageReady,banner.image)
      if ui.imageSize then
        local sizeOK,value=pcall(ui.imageSize,banner.image)
        if sizeOK and value then size=value end
      end
    end
    if size.x and size.x>1 and size.y and size.y>1 then
      banner.aspect=size.x/size.y
    else
      banner.aspect=MODE_BANNER_ASPECT_FALLBACK
    end
  end
  state.modeBannerAssetsLoaded=true
end

local function drawModeBanners()
  ensureModeBannerAssets()

  local start=ui.getCursor()
  local availableX=math.max(1,ui.availableSpaceX())
  local availableY=math.max(1,ui.availableSpaceY())
  local sidePadding=12
  local verticalPadding=8
  local gap=7
  local inverseAspectSum=0
  for i=1,#MODE_BANNERS do
    inverseAspectSum=inverseAspectSum+1/math.max(0.1,MODE_BANNERS[i].aspect or MODE_BANNER_ASPECT_FALLBACK)
  end

  -- Every slot is reserved for the largest possible animated banner.
  -- This keeps edge margins and inter-banner gaps stable during scaling.
  local widthLimit=math.max(1,availableX-sidePadding*2)
  local heightLimit=(availableY-verticalPadding*2-gap*(#MODE_BANNERS-1))/math.max(0.1,inverseAspectSum)
  local cardWidth=math.min(widthLimit,math.max(1,heightLimit))
  if heightLimit<100 then cardWidth=widthLimit end
  local left=start.x+(availableX-cardWidth)*0.5
  local slotTop=start.y+verticalPadding
  local mouse=ui.mouseLocalPos()
  local hoveredIndex=nil
  local slotHeights={}
  local slotTops={}
  local totalSlotsHeight=0

  for i=1,#MODE_BANNERS do
    local banner=MODE_BANNERS[i]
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

  for i=1,#MODE_BANNERS do
    local banner=MODE_BANNERS[i]
    local selected=state.selectedMode==banner.id
    local targetScale
    if hoveredIndex then
      targetScale=(hoveredIndex==i) and (1.052+0.028*pulse) or 0.945
    else
      targetScale=selected and 1.035 or 0.955
    end
    local current=state.bannerScales[banner.id]
    if not current then current=targetScale end
    local scale=current+(targetScale-current)*smooth
    state.bannerScales[banner.id]=scale

    local drawWidth=cardWidth*scale/maximumScale
    local drawHeight=drawWidth/math.max(0.1,banner.aspect or MODE_BANNER_ASPECT_FALLBACK)
    local slotHeight=slotHeights[i]
    local x=left+(cardWidth-drawWidth)*0.5
    local y=slotTops[i]+(slotHeight-drawHeight)*0.5

    ui.setCursor(vec2(left,slotTops[i]))
    local clicked=ui.invisibleButton("##mode_banner_"..banner.id,vec2(cardWidth,slotHeight))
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
    ui.drawImage(banner.image,p1,p2,rgbm(brightness,brightness,brightness,1.0),
      nil,nil,ui.ImageFit.Fit)

    if selected then
      ui.drawRect(p1,p2,rgbm(1,1,1,1),2,ui.CornerFlags.All,2.0)
    elseif hovered then
      ui.drawRect(p1,p2,rgbm(0.88,0.92,1,0.72),2,ui.CornerFlags.All,1.0)
    end

    local titleMin=vec2(p1.x+16,p1.y+drawHeight*0.58)
    local titleMax=vec2(p2.x-16,p2.y-5)
    local titleSize=math.max(18,math.min(30,drawHeight*0.24))
    if ui.dwriteDrawTextClipped then
      ui.dwriteDrawTextClipped(banner.label,titleSize,titleMin,titleMax,
        ui.Alignment.Start,ui.Alignment.Center,false,rgbm(1,1,1,1))
      if not banner.enabled then
        ui.dwriteDrawTextClipped("COMING SOON",14,
          vec2(p1.x+drawWidth*0.52,p1.y+8),vec2(p2.x-16,p1.y+34),
          ui.Alignment.End,ui.Alignment.Center,false,rgbm(1,1,1,0.9))
      end
    else
      ui.drawTextClipped(banner.label,titleMin,titleMax,rgbm(1,1,1,1),vec2(0,0.5))
      if not banner.enabled then
        ui.drawTextClipped("COMING SOON",vec2(p1.x+drawWidth*0.52,p1.y+8),
          vec2(p2.x-16,p1.y+34),rgbm(1,1,1,0.9),vec2(1,0.5))
      end
    end

    if clicked then
      if banner.enabled then
        selectMode(banner.id)
      else
        state.status="Armageddon пока недоступен"
      end
    end

    ui.setCursor(vec2(start.x,slotTops[i]+slotHeight+gap))
  end

  local contentBottom=start.y+verticalPadding+totalSlotsHeight+
    gap*(#MODE_BANNERS-1)+verticalPadding
  ui.setCursor(vec2(start.x,contentBottom))
end

function Application.windowMain(dt)
  local okDraw,errDraw=pcall(function()
    ui.tabBar("RoutePilotTabs", function()
      ui.tabItem("Режимы", function()
        drawModeBanners()
      end)
      ui.tabItem("Карта", function()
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

        -- Route controls. Mode selection now lives in the first tab.
        local pairGap=4
        if stateButton("Закольцовка",vec2(ui.availableSpaceX(),26),state.loopRoute) then
          if state.recBounds then finishBoundsRecording() end
          stopArmageddonMode("Armageddon остановлен: изменена замкнутость маршрута")
          stopDriftMode("Drift Mode остановлен: изменена замкнутость маршрута")
          invalidateDriftPath()
          if state.loopRoute then
            restoreLoopSource()
            state.loopRoute=false
          else
            state.loopRoute=true
            closeLoopGap()
          end
          RaceRuntime.resetCars(); RaceRuntime.invalidateRouteMetrics()
          state.arrowRouteMetrics=nil; state.arrowProgress=nil
          RaceRuntime.invalidateRouteMetrics()
          
          saveLoopPreference()
        end

        -- Recording controls.
        local recordWidth=math.max(1,(ui.availableSpaceX()-pairGap)*0.5)
        if stateButton("Запись линии",vec2(recordWidth,26),state.recLine) then
          if not state.recLine then
            stopArmageddonMode("Armageddon остановлен: запись линии")
            stopDriftMode("Drift Mode остановлен: запись линии")
            invalidateDriftPath()
          end
          state.recLine=not state.recLine
          if state.recLine then
            if state.recBounds then finishBoundsRecording() end
            state.nodes={}; state.surfacePointCache={}; state.loopClosureOriginalCount=nil
            RaceRuntime.onNewRecording(); state.arrowFocusSegment=1
            state.boundsL={}; state.boundsR={}
            state.loaded=false; state.recBounds=false; state.boundsEdit=nil
            state.recordDistance=0.0
            state.lineWidthKeys={{s=0.0,width=WIDTH_PRESETS[state.widthPreset]}}
            state.status="Запись линии и границ..."
          else
            closeLoopGap()
            state.loaded=#state.nodes>=3
            state.status="Записано точек: "..#state.nodes
            invalidateDriftPath()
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
          stopArmageddonMode("Armageddon остановлен: маршрут очищен")
          if modeRuntime:isActive("Drift") and Drift then Drift.releaseAll() end
          modeRuntime:setActive("Race")
          state.selectedMode="Race"
          invalidateDriftPath()
          state.nodes={}; state.surfacePointCache={}; RaceRuntime.onNewRecording()
          state.boundsL={}; state.boundsR={}; state.arrowRouteMetrics=nil; state.arrowProgress=nil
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
            mapView.drawMapInRect(vec2(0,mapTop),vec2(ws.x,ws.y))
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
      end)
    end)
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
function Application.shutdown()
    if Armageddon then pcall(Armageddon.stop) end
    if Drift then Drift.releaseAll() end
    RaceRuntime.releaseAllCars()
    if ui.unloadImage then
      for i=1,#MODE_BANNERS do
        local banner=MODE_BANNERS[i]
        if banner.decoded and banner.image then pcall(ui.unloadImage,banner.image) end
      end
    end
    if state.logsEnabled and logger and logger.shutdown then
      pcall(logger.shutdown,logger,"RoutePilot released")
    end
end
state.activeTrackTag=getTrackTag()
loadLoopPreference(state.activeTrackTag)
loadLine()
loadBounds()
writeLog("ROUTEPILOT 0.9.22 ARCHITECTURE_REBUILD INITIALIZED track=%s points=%d loop=%s",getTrackTag(),#state.nodes,tostring(state.loopRoute))
flushLog()
return Application
