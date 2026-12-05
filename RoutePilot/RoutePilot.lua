-- RoutePilot.lua — v0.9.6 (CSP 0.3.2-preview2)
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

local okLogger, Logger = pcall(require, "logger")
if not okLogger or type(Logger) ~= "table" then Logger = nil end
local okDriver, Driver = pcall(require, "driver")
if not okDriver or type(Driver) ~= "table" or not Driver.update then Driver = nil end
local okDrift, Drift = pcall(require, "drift_controller")
if not okDrift or type(Drift) ~= "table" or not Drift.build or not Drift.updateAll then Drift = nil end
local okDriftTest, DriftTest = pcall(require, "drift_test")
if not okDriftTest or type(DriftTest) ~= "table" or not DriftTest.build then DriftTest = nil end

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

local state = {
  enabled=true, recLine=false, recBounds=false, loopRoute=true, driftMode=false,
  followGap=8.0, widthPreset=1,
  boundsL={}, boundsR={}, recBoundsSeg=0, showWorldLines=false,
  spawnDone=false, spawnPerformed=false, spawnWait=0, spawnStable=0, spawnLastRoster="",
  spawnHints={}, nodes={}, p={}, status="Готов", logAccum=0, loaded=false,
  playerAutopilotLast=false, steeringDiagnostics=false, driftPathAttempted=false,
  testDrift={shape="circle",active=false,status="Готов к тесту",geometry=nil},
}
local testDriftState={
  enabled=true, followGap=8.0, nodes={}, boundsL={}, boundsR={}, loopRoute=true,
  p={}, spawnHints={}, steeringDiagnostics=false, testMode=true,
}
local aiDriftState={
  enabled=true, followGap=8.0, nodes={}, boundsL={}, boundsR={}, loopRoute=true,
  p={}, spawnHints={}, steeringDiagnostics=false, testMode=false,
  followReferenceCenterline=true,
}
local restoreDriftBinding=nil
local logger=nil
if Logger and type(Logger.new)=="function" then
  local ok, result = pcall(function()
    local l=Logger.new("routepilot_trace.txt",6000); l:init(); return l
  end)
  if ok then logger=result end
end
local function writeLog(fmt,...)
  if not logger or not logger.log then return end
  pcall(logger.log, logger, fmt, ...)
end
local function flushLog()
  if logger and logger.flush then pcall(logger.flush, logger) end
end
local function stopDriftMode(reason)
  if not state.driftMode then return end
  state.driftMode=false
  state.driftUsingAISpline=false
  if Drift then Drift.releaseAll() end
  state.p={}
  aiDriftState.p={}
  if restoreDriftBinding then pcall(restoreDriftBinding) end
  state.status=reason or "Drift Mode: выключен"
  writeLog("DRIFT_MODE_OFF reason=%s",tostring(reason or "user"))
  flushLog()
end
local function invalidateDriftPath()
  -- The shared Drift module is temporarily bound to the isolated test state.
  -- Main-route edits must not invalidate that independent test controller.
  if state.testDrift and state.testDrift.active then
    state.driftPathAttempted=false
    return
  end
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
local function getLineFilePath()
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
local function serializeNodes(nodes)
  local out={}
  for i=1,#nodes do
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
  local n=#state.nodes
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
    local ok,f=pcall(io.open,getBoundsFilePath(),"r")
    if ok and f then
      local success,raw=pcall(function()
        local c=f:read("*all"); f:close(); return c
      end)
      if success and type(raw)=="string" and raw~="" then
        local L,R={},{}
        for line in string.gmatch(raw,"[^\r\n]+") do
          local ls,rs=string.match(line,"^%s*([%-0-9%.]+)%s+([%-0-9%.]+)%s*$")
          L[#L+1]=tonumber(ls) or -1.5
          R[#R+1]=tonumber(rs) or 1.5
        end
        if #L==n then
          state.boundsL,state.boundsR=L,R
          writeLog("BOUNDS_LOADED points=%d",n)
          return true
        end
      end
    end
  end
  state.boundsL,state.boundsR={},{}
  local half=WIDTH_PRESETS[state.widthPreset]/2
  for i=1,n do state.boundsL[i]=-half state.boundsR[i]=half end
  writeLog("BOUNDS_DEFAULT points=%d",n)
  return false
end
local function saveLine()
  if #state.nodes<2 then state.status="Недостаточно точек" return end
  local data=serializeNodes(state.nodes)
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
  stopDriftMode("Drift Mode выключен: маршрут перезагружен")
  invalidateDriftPath()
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
  if not loaded and ac.storage then
    local ok,raw=pcall(ac.storage,"RP_LINE_DATA_"..getTrackTag())
    if ok and raw then loaded=parseNodes(raw) end
  end
  if loaded then
    state.nodes=loaded; state.p={}; state.spawnHints={}; state.routeGeometry=nil; state.loaded=true
    if not state.spawnPerformed then
      state.spawnDone=false; state.spawnWait=0; state.spawnStable=0; state.spawnLastRoster=""
    end
    state.status=string.format("Загружено: %d точек",#loaded)
    writeLog("LOAD_ROUTE points=%d track=%s",#loaded,getTrackTag())
    loadBounds(); flushLog()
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
local function findNearestSeg(pos,hintSeg,allowGlobal,heading)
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
      local alignment=math.abs(hx*tx+hz*tz)
      score=score+12*(1-alignment)
    end
    if score<bestScore then
      bestScore=score; bestDist=dSq; bestSeg=index; bestT=t
    end
  end
  local back=math.min(5,segs-1)
  local ahead=math.min(segs-1,math.max(20,math.floor(segs*0.25)))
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
  local any=false
  local testActive=state.testDrift and state.testDrift.active
  if testActive then
    -- The test controller owns its own state table; read telemetry from that
    -- table and use the exact same one-second CAR snapshot format as Drift Mode.
    local car=ac.getCar(0)
    local p=testDriftState.p[0]
    if car and car.isActive and p and Drift and Drift.telemetryLine then
      writeLog("%s TEST_MODE=DRIFT_TEST TEST_SHAPE=%s",
        Drift.telemetryLine(0,car,p),tostring(state.testDrift.shape))
      any=true
    end
  else
    for i=0,sim.carsCount-1 do
      local car=ac.getCar(i)
      local p=(state.driftUsingAISpline and aiDriftState.p[i]) or state.p[i]
      if car and car.isActive and car.isAIControlled and p then
        if state.driftMode and Drift and Drift.telemetryLine then
          writeLog(Drift.telemetryLine(i,car,p))
        elseif Driver and Driver.telemetryLine then
          writeLog(Driver.telemetryLine(i,car,p))
        end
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
  end

  if not any and logger and logger.heartbeat then
    if testActive then
      pcall(logger.heartbeat,logger,"DRIFT_TEST shape="..tostring(state.testDrift.shape)..
        " waiting_for_ctrl8="..tostring(not (ac.getCar(0) and ac.getCar(0).isAIControlled)))
    else
      pcall(logger.heartbeat,logger,"nodes="..tostring(#state.nodes).." ai=0 player=0")
    end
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
    if state.spawnWait>=CFG.SPAWN_WAIT_TIMEOUT then
      state.spawnDone=true
    end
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
        state.spawnHints[carIndex]={segment=routeSegment,parameter=routeParameter}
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

local function updateRescueWatchdog(carIndex,car,dt)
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

  local gas=safeNumber(car.gas)
  local speed=math.abs(safeNumber(car.speedMs))
  local p=state.p and state.p[carIndex]
  local trafficWaiting=p and
    (safeNumber(p.emergencyBlockedT)>0 or p.trafficAction=="EMERGENCY_WAIT")
  w.progressCheckT=safeNumber(w.progressCheckT)+dt
  if w.progressCheckT>=1.0 then
    local px=car.position.x-safeNumber(w.progressPositionX,car.position.x)
    local pz=car.position.z-safeNumber(w.progressPositionZ,car.position.z)
    local progress=math.sqrt(px*px+pz*pz)
    if not trafficWaiting and gas>=0.55 and progress<0.5 then
      w.gasStallT=w.gasStallT+w.progressCheckT
    else
      w.gasStallT=0
    end
    w.progressPositionX=car.position.x
    w.progressPositionZ=car.position.z
    w.progressCheckT=0
  end
  w.lastPosition=vec3(car.position.x,car.position.y,car.position.z)

  local offTrackT=safeNumber(p and p.offTrackT)
  local reason=nil
  if w.rolloverT>=10.0 then reason="rollover_10s"
  elseif offTrackT>=10.0 then reason="offtrack_10s"
  elseif w.gasStallT>=10.0 then reason="gas_no_progress_10s" end
  w.retryT=math.max(0,safeNumber(w.retryT)-dt)
  if reason and w.retryT<=0 then
    local rescued=teleportHome(carIndex,car)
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
local function addPoint(pos)
  if #state.nodes>=CFG.MAX_ROUTE_POINTS then
    state.recLine=false; state.status="Достигнут лимит точек"; return
  end
  if #state.nodes==0 or flatDist(state.nodes[#state.nodes],pos)>=CFG.RECORD_DISTANCE then
    state.nodes[#state.nodes+1]=vec3(pos.x,pos.y+0.1,pos.z)
    local half=WIDTH_PRESETS[state.widthPreset]/2
    state.boundsL[#state.nodes]=-half
    state.boundsR[#state.nodes]=half
  end
end
local function startBoundsRecording(player)
  stopDriftMode("Drift Mode выключен: запись границ")
  invalidateDriftPath()
  if #state.nodes<2 then
    state.status="Сначала запишите линию ИИ"; return
  end
  local seg=select(1,findNearestSeg(player.position,1))
  local off=lateralOf(player.position,seg)
  local l,r=boundsAt(seg)
  if off<l or off>r then
    state.status="Машина вне границ — встаньте внутри границ трассы"
    writeLog("BOUNDS_REC_DENIED seg=%d off=%.1f bounds=[%.1f,%.1f]",seg,off,l,r)
    flushLog(); return
  end
  state.recBounds=true; state.recBoundsSeg=seg
  state.status="Запись границ... ведите машину вдоль участка"
  writeLog("BOUNDS_REC_START seg=%d off=%.1f",seg,off)
  flushLog()
end
local function updateBoundsRecording(player)
  local n=#state.nodes
  local seg=select(1,findNearestSeg(player.position,state.recBoundsSeg or 1))
  local off=lateralOf(player.position,seg)
  local l,r=boundsAt(seg)
  local newL,newR=l,r
  if off>=0 then
    newR=math.max(off+0.5,1.5)
    newL=math.min(l,newR-CFG.BOUNDS_MIN_PASS)
    if newL>-1.5 then newL=-1.5 end
  else
    newL=math.min(off-0.5,-1.5)
    newR=math.max(r,newL+CFG.BOUNDS_MIN_PASS)
    if newR<1.5 then newR=1.5 end
  end
  local idx=seg
  if state.loopRoute then idx=((seg-1)%n)+1 end
  if idx>=1 and idx<=n then
    state.boundsL[idx]=newL; state.boundsR[idx]=newR
  end
  if state.recBoundsSeg and seg~=state.recBoundsSeg then
    state.boundsL[state.recBoundsSeg]=newL
    state.boundsR[state.recBoundsSeg]=newR
    state.recBoundsSeg=seg
  end
end
local function applyWidthPreset(preset)
  stopDriftMode("Drift Mode выключен: изменены границы")
  invalidateDriftPath()
  state.widthPreset=preset
  local n=#state.nodes
  if n<2 then return end
  local half=WIDTH_PRESETS[preset]/2
  for i=1,n do
    state.boundsL[i]=-half
    state.boundsR[i]=half
  end
  writeLog("WIDTH_PRESET preset=%d width=%dm",preset,WIDTH_PRESETS[preset])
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
local function driverHelpers()
  return {
    segmentCount=segmentCount, segEnd=segEnd, walkLine=walkLine,
    findNearestSeg=findNearestSeg, lateralOf=lateralOf, boundsAt=boundsAt,
    getVertexCurvature=getVertexCurvature, carAheadFull=carAheadFull,
    teleportHome=teleportHome, log=writeLog,
  }
end
local function ensureDriver()
  if driverReady or not Driver then return Driver~=nil end
  if type(Driver.setup)~="function" then return false end
  Driver.setup(CFG,state,driverHelpers())
  driverReady=true
  return true
end
local driftReady=false
local function ensureDrift()
  if driftReady or not Drift then return Drift~=nil end
  if type(Drift.setup)~="function" then return false end
  Drift.setup(CFG,state,driverHelpers())
  driftReady=true
  return true
end

local function buildAISplineRoute(sim)
  if type(ac.hasTrackSpline)~="function" then return nil,nil,nil,"AI_SPLINE_API_MISSING" end
  local okSpline,hasSpline=pcall(ac.hasTrackSpline)
  if not okSpline or not hasSpline then return nil,nil,nil,"TRACK_HAS_NO_AI_SPLINE" end
  sim=sim or ac.getSim()
  local trackLength=safeNumber(sim and sim.trackLengthM,0)
  if trackLength<100 then return nil,nil,nil,"INVALID_AI_SPLINE_LENGTH" end
  if type(ac.trackProgressToWorldCoordinate)~="function" or
     type(ac.getTrackAISplineSides)~="function" or
     type(ac.worldCoordinateToTrackProgress)~="function" or
     type(ac.worldCoordinateToTrack)~="function" then
    return nil,nil,nil,"AI_SPLINE_GEOMETRY_API_MISSING"
  end
  local count=clamp(math.ceil(trackLength/5.0),128,4000)
  local nodes,sideWidths={},{ }
  for i=0,count-1 do
    local progress=i/count
    local okPos,pos=pcall(ac.trackProgressToWorldCoordinate,progress)
    local okSides,sides=pcall(ac.getTrackAISplineSides,progress)
    if not okPos or not pos or not okSides or not sides then
      return nil,nil,nil,string.format("AI_SPLINE_SAMPLE_FAILED_%d",i)
    end
    local left=math.abs(safeNumber(sides.x,0))
    local right=math.abs(safeNumber(sides.y,0))
    if left<1.0 or right<1.0 then
      return nil,nil,nil,string.format("AI_SPLINE_BOUNDS_INVALID_%d",i)
    end
    nodes[#nodes+1]=vec3(pos.x,pos.y,pos.z)
    sideWidths[#sideWidths+1]={left=left,right=right}
  end
  if #nodes<128 then return nil,nil,nil,"AI_SPLINE_TOO_SHORT" end

  -- Geometry.project and DriftLine use the local normal (-tangent.z,
  -- tangent.x). Its sign depends on the actual AI spline direction. Calibrate
  -- that sign against the SDK's documented track-coordinate X axis instead
  -- of assuming that positive local offset always means the right edge.
  local first,last=nodes[1],nodes[#nodes]
  local tangentX,tangentZ=normalize2(nodes[2].x-last.x,nodes[2].z-last.z)
  local normalX,normalZ=-tangentZ,tangentX
  local probe=vec3(first.x+normalX*0.5,first.y,first.z+normalZ*0.5)
  local okCenter,centerTrack=pcall(ac.worldCoordinateToTrack,first)
  local okProbe,probeTrack=pcall(ac.worldCoordinateToTrack,probe)
  if not okCenter or not centerTrack or not okProbe or not probeTrack or
      type(centerTrack.x)~="number" or type(probeTrack.x)~="number" or
      math.abs(probeTrack.x-centerTrack.x)<1e-6 then
    return nil,nil,nil,"AI_SPLINE_LATERAL_AXIS_CALIBRATION_FAILED"
  end
  local positiveOffsetIsRight=probeTrack.x>centerTrack.x
  local leftBounds,rightBounds={},{}
  for i=1,count do
    local sides=sideWidths[i]
    if positiveOffsetIsRight then
      leftBounds[i]=-sides.left
      rightBounds[i]=sides.right
    else
      leftBounds[i]=-sides.right
      rightBounds[i]=sides.left
    end
  end
  writeLog("DRIFT_AI_SPLINE_AXIS points=%d positive_offset_right=%d left0=%.2f right0=%.2f track_x=%.4f probe_x=%.4f",
    count,positiveOffsetIsRight and 1 or 0,
    leftBounds[1],rightBounds[1],centerTrack.x,probeTrack.x)
  return nodes,leftBounds,rightBounds,nil
end

local function aiDriftBoundsAt(index)
  local n=#aiDriftState.nodes
  if n<1 then return -1.5,1.5 end
  local i=((index-1)%n)+1
  return aiDriftState.boundsL[i] or -1.5,
    aiDriftState.boundsR[i] or 1.5
end

local function teleportAISplineHome(carIndex,car)
  if type(physics)~="table" or type(physics.setAICarPosition)~="function" or
     type(ac.worldCoordinateToTrackProgress)~="function" or
     type(ac.trackProgressToWorldCoordinate)~="function" then return false end
  if not car or not car.position then return false end
  local okProgress,progress=pcall(ac.worldCoordinateToTrackProgress,car.position)
  if not okProgress or type(progress)~="number" or progress<0 then return false end
  local sim=ac.getSim()
  local length=safeNumber(sim and sim.trackLengthM,0)
  if length<100 then return false end
  for distance=20,240,10 do
    local p0=(progress+distance/length)%1
    local p1=(progress+(distance+4)/length)%1
    local ok0,pos=pcall(ac.trackProgressToWorldCoordinate,p0)
    local ok1,nextPos=pcall(ac.trackProgressToWorldCoordinate,p1)
    if ok0 and pos and ok1 and nextPos then
      local safePos=vec3(pos.x,pos.y+0.15,pos.z)
      if spotIsClear(safePos,carIndex) then
        -- A nil direction asks CSP to align the car with the active AI spline.
        local okSet,result=pcall(physics.setAICarPosition,carIndex,safePos,nil)
        if okSet and result~=false then
          aiDriftState.p[carIndex]=nil
          writeLog("DRIFT_AI_SPLINE_RESCUE id=%d distance=%.1f progress=%.6f",
            carIndex,distance,p0)
          return true
        end
      end
    end
  end
  return false
end

local function aiDriftHelpers()
  return {boundsAt=aiDriftBoundsAt,log=writeLog,teleportHome=teleportAISplineHome}
end

restoreDriftBinding=function()
  if not Drift or not driftReady then return end
  Drift.setup(CFG,state,driverHelpers())
end

local function startDriftMode()
  if not Drift or not ensureDrift() then
    state.status="Drift module unavailable"
    return false
  end
  -- Hand over every active AI car from the normal route controller before
  -- the drift controller becomes the sole writer of its control channels.
  for idx in pairs(state.p) do releaseCar(idx) end
  state.p={}
  local sim=ac.getSim()
  local nodes,leftBounds,rightBounds,aiReason=buildAISplineRoute(sim)
  local source="AI_SPLINE"
  if nodes then
    aiDriftState.nodes=nodes
    aiDriftState.boundsL=leftBounds
    aiDriftState.boundsR=rightBounds
    aiDriftState.loopRoute=true
    aiDriftState.p={}
    aiDriftState.spawnHints={}
    aiDriftState.testMode=false
    Drift.setup(CFG,aiDriftState,aiDriftHelpers())
    local route,reason=Drift.build(nodes,leftBounds,rightBounds,true,sim)
    if not route then
      writeLog("DRIFT_AI_SPLINE_BUILD_FAIL reason=%s",tostring(reason))
      Drift.setup(CFG,state,driverHelpers())
      nodes=nil
      aiReason=reason or "AI_SPLINE_BUILD_FAILED"
    end
  end
  if not nodes then
    source="SAVED_ROUTE_FALLBACK"
    Drift.setup(CFG,state,driverHelpers())
    if #state.nodes<3 then
      state.status="Нет AI fast_lane и сохранённого маршрута"
      writeLog("DRIFT_ENABLE_FAIL ai_reason=%s reason=NO_FALLBACK_ROUTE",
        tostring(aiReason))
      return false
    end
    local route,reason=Drift.build(state.nodes,state.boundsL,state.boundsR,
      state.loopRoute,sim)
    if not route then
      state.status="Drift path error: "..tostring(reason)
      writeLog("DRIFT_BUILD_FAIL source=%s reason=%s",source,tostring(reason))
      return false
    end
    state.p={}
  end
  if nodes then
    state.p={}
  end
  state.driftUsingAISpline=nodes~=nil
  state.driftMode=true
  state.status=source=="AI_SPLINE" and "Дрифт: AI fast_lane" or
    "Дрифт: сохранённая линия (AI fast_lane недоступна)"
  writeLog("DRIFT_MODE_ON source=%s points=%d length=%.1f planner=SMOOTH_CURVATURE",
    source,nodes and #nodes or #state.nodes,
    safeNumber(Drift.getRoute() and Drift.getRoute().total))
  flushLog()
  return true
end

local function testBoundsAt(index)
  local n=#testDriftState.nodes
  if n<1 then return -3.5,3.5 end
  local i=((index-1)%n)+1
  return testDriftState.boundsL[i] or -3.5,
    testDriftState.boundsR[i] or 3.5
end

local function testDriftHelpers()
  return {
    boundsAt=testBoundsAt,
    log=writeLog,
    teleportHome=function() return false end,
  }
end

local function restoreMainDriftController()
  if not Drift or not driftReady then return end
  Drift.setup(CFG,state,driverHelpers())
  if #state.nodes>=3 then
    local route,reason=Drift.build(state.nodes,state.boundsL,state.boundsR,
      state.loopRoute,ac.getSim())
    if not route then
      state.driftPathError=reason
      writeLog("DRIFT_RESTORE_BUILD_FAIL reason=%s",tostring(reason))
    end
  end
end

local function startTestDrift()
  local test=state.testDrift
  if test.active then return true end
  if not Drift or not DriftTest then
    test.status="Модуль тестового дрифта недоступен"
    return false
  end
  if state.driftMode then
    test.status="Сначала выключите основной Drift Mode"
    return false
  end
  if state.recLine or state.recBounds then
    test.status="Остановите запись маршрута или границ"
    return false
  end
  local car=ac.getCar(0)
  if not car or not car.isActive or not car.position then
    test.status="Машина игрока недоступна"
    return false
  end
  local direction=car.look
  if car.velocity then
    local vx,vz=safeNumber(car.velocity.x),safeNumber(car.velocity.z)
    if math.sqrt(vx*vx+vz*vz)>1.5 then direction=car.velocity end
  end
  local geometry,reason=DriftTest.build(test.shape,car.position,direction,3.5)
  if not geometry then
    test.status="Ошибка геометрии: "..tostring(reason)
    return false
  end

  -- drift_test.lua constructs both lanes and their local boundaries.
  -- Follow the centre of its inner lane, toward the course centre.
  local laneNodes=geometry.laneNodes
  local laneOffset=geometry.laneOffset

  -- This is a separate controller state. The saved route, saved boundaries,
  -- traffic state and normal Drift Mode state remain untouched.
  testDriftState.nodes=laneNodes
  -- Bounds are local to the selected lane centre: one 3.5 m lane,
  -- with the yellow divider on one side and the road edge on the other.
  testDriftState.boundsL=geometry.laneBoundsL
  testDriftState.boundsR=geometry.laneBoundsR
  testDriftState.loopRoute=true
  testDriftState.p={}
  testDriftState.spawnHints={}
  testDriftState.testMode=true

  if not ensureDrift() then
    test.status="Drift Controller недоступен"
    return false
  end
  Drift.setup(CFG,testDriftState,testDriftHelpers())
  local route,buildReason=Drift.build(testDriftState.nodes,
    testDriftState.boundsL,testDriftState.boundsR,true,ac.getSim())
  if not route then
    restoreMainDriftController()
    test.status="Не удалось построить фигуру: "..tostring(buildReason)
    writeLog("DRIFT_TEST_BUILD_FAIL shape=%s reason=%s",
      tostring(test.shape),tostring(buildReason))
    return false
  end

  if state.p[0] then releaseCar(0) end
  test.geometry=geometry
  test.active=true
  test.status=car.isAIControlled and "Дрифт-тест активен" or
    "Включите Ctrl+8 для управления машиной"
  writeLog("DRIFT_TEST_ON shape=%s points=%d length=%.1f road_width=%.1f lanes=2 lane_width=3.5 selected=INNER lane_offset=%.2f controller=DRIFT",
    tostring(test.shape),#geometry.nodes,route.total,geometry.width,laneOffset)
  flushLog()
  return true
end

local function stopTestDrift(reason)
  local test=state.testDrift
  if not test.active then return end
  if Drift then pcall(Drift.releaseCar,0) end
  testDriftState.p={}
  test.active=false
  test.geometry=nil
  test.status=reason or "Тест дрифта остановлен"
  restoreMainDriftController()
  writeLog("DRIFT_TEST_OFF reason=%s",tostring(reason or "user"))
  flushLog()
end

local function updateTestDrift(player,dt)
  local test=state.testDrift
  if not test.active then return end
  if not player or not player.isActive then
    test.status="Ожидание машины игрока"
    return
  end
  if not player.isAIControlled then
    if testDriftState.p[0] and Drift then pcall(Drift.releaseCar,0) end
    test.status="Тест готов — включите Ctrl+8"
    return
  end
  local ok,result,reason=pcall(Drift.update,0,player,dt)
  if not ok then
    test.status="Ошибка контроллера: "..tostring(result)
    writeLog("DRIFT_TEST_UPDATE_ERROR err=%s",tostring(result))
    if Drift.failSafe then pcall(Drift.failSafe,0,result) end
  elseif result==false then
    test.status="Контроллер: "..tostring(reason or "ожидание")
    if Drift.failSafe then pcall(Drift.failSafe,0,reason) end
  else
    test.status="Дрифт-тест активен | "..tostring(test.shape)
  end
end

function script.update(dt)
  if not dt or dt<=0 then return end
  dt=math.min(dt,0.05)
  local ok,err=pcall(function()
    local sim=ac.getSim()
    if not sim then return end
    local player=ac.getCar(0)
    if state.testDrift.active then updateTestDrift(player,dt) end
    if state.recLine and player then addPoint(player.position) end
    if state.recBounds and player then updateBoundsRecording(player) end
    if state.enabled and state.loaded and #state.nodes>=2 then
      trySpawnTeleport(sim,dt)
    end
    -- Initialize the cloned rally-drift driver once the saved route and
    -- boundaries are available. Its racing-line geometry is shared with
    -- the standard driver; no separate weave path is generated.
    if Drift and not state.testDrift.active and #state.nodes>=3 and
        not state.recLine and not state.recBounds and
        not state.driftPathAttempted and ensureDrift() and not Drift.getRoute() then
      state.driftPathAttempted=true
      local route,reason=Drift.build(state.nodes,state.boundsL,state.boundsR,
        state.loopRoute,sim)
      if route then
        writeLog("DRIFT_DRIVER_READY points=%d length=%.1f model=RALLY_DRIVER",
          #route.samples,route.total)
      else
        state.driftPathError=reason
        writeLog("DRIFT_PATH_BUILD_FAIL reason=%s",tostring(reason))
      end
      flushLog()
    end
    -- Ctrl+8 switches the player car into Assetto Corsa's native AI state.
    -- RoutePilot adopts car 0 only in that state and runs the same route,
    -- lane, traffic and control loop as every other AI car. Manual driving
    -- remains passive and is never overridden.
    local playerAI = player and player.isActive and player.isAIControlled
    if playerAI then
      state.playerTelemetry=nil
    elseif #state.nodes>=2 and not state.recLine and not state.driftMode and Driver and ensureDriver() then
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
    elseif state.recLine then
      state.playerTelemetry=nil
    end

    local playerRoutePilotActive = state.enabled and #state.nodes>=2 and
      not state.driftMode and not state.testDrift.active and Driver and playerAI or false
    if playerRoutePilotActive and not state.playerAutopilotLast then
      writeLog("PLAYER_AUTOPILOT_ADOPT source=AC_NATIVE_CTRL8")
    elseif not playerRoutePilotActive and state.playerAutopilotLast then
      writeLog("PLAYER_AUTOPILOT_RELEASE")
    end
    state.playerAutopilotLast = playerRoutePilotActive == true

    -- Drive every active car which Assetto Corsa currently marks as AI,
    -- including car 0 only while the native Ctrl+8 autopilot is active.
    if state.enabled and (state.driftMode or #state.nodes>=2) then
      if state.driftMode and Drift and not state.testDrift.active then
        -- Drift owns every AI control channel while active; no second writer.
        local driftControlStatus=Drift.updateAll(sim,dt,writeLog,teleportHome)
        if driftControlStatus then state.status=driftControlStatus end
      elseif Driver and ensureDriver() then
        local driveOrder={}
        for i=0,sim.carsCount-1 do
          local car=ac.getCar(i)
          local shouldDrive=car and car.isActive and car.isAIControlled
          if i==0 then
            shouldDrive=shouldDrive and playerAI and not state.testDrift.active
          end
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
    state.logAccum=state.logAccum+dt
    if state.logAccum>=CFG.LOG_INTERVAL then
      state.logAccum=state.logAccum-CFG.LOG_INTERVAL
      recordSecondTelemetry(sim)
    end
  end)
  if not ok then
    if logger then writeLog("UPDATE_ERROR err=%s",tostring(err)); flushLog() end
  end
end

-- 3D WORLD LINES.
-- Recording: only existing nodes within 8 m back .. 30 m ahead of the player
-- (data is written only under the car; the loop segment is never shown far).
-- Finished track ("Показать линии"): the whole route at long distance.
render.on('main.track.transparent', function()
  local test=state.testDrift
  if test and test.active and test.geometry then
    pcall(function()
      render.setDepthMode(render.DepthMode.Off)
      local g=test.geometry
      local yellow=rgbm(1.0,0.82,0.05,1)
      local red=rgbm(0.85,0.12,0.12,1)
      local green=rgbm(0.15,1.0,0.35,1)
      for i=1,#g.nodes do
        local j=i%#g.nodes+1
        render.debugLine(g.nodes[i],g.nodes[j],yellow)
        if g.leftVisible[i] then render.debugLine(g.left[i],g.left[j],red) end
        if g.rightVisible[i] then render.debugLine(g.right[i],g.right[j],red) end
        if g.laneNodes then render.debugLine(g.laneNodes[i],g.laneNodes[j],green) end
      end
    end)
  end
  local n=#state.nodes
  if n<2 then return end
  local isRec=state.recLine or state.recBounds
  if not (state.showWorldLines or isRec) then return end
  local ok=pcall(function()
    local player=ac.getCar(0)
    if not player then return end
    render.setDepthMode(render.DepthMode.Off)
    local YELLOW=rgbm(1.0,0.85,0.0,1)
    local RED=rgbm(0.6,0.05,0.05,1)
    local seg=select(1,findNearestSeg(player.position,1))
    local fromI,toI=1,n
    if isRec then
      -- forward window up to PREVIEW_AHEAD meters
      fromI=seg; toI=seg
      local dist=0
      local i=seg
      while dist<CFG.PREVIEW_AHEAD do
        local a=state.nodes[i]
        local b=state.nodes[(i%n)+1]
        dist=dist+flatDist(a,b)
        i=(i%n)+1
        toI=i
        if i==seg then break end
      end
      -- backward window up to PREVIEW_BACK meters
      local j=seg
      local back=0
      while back<CFG.PREVIEW_BACK do
        local prev=(j-2)%n+1
        back=back+flatDist(state.nodes[prev],state.nodes[j])
        j=prev
        fromI=prev
      end
    end
    -- draw all segments in [fromI..toI] (loop-aware); finished track: all
    local count=0
    local maxSteps=n
    local i2=fromI
    while count<=maxSteps do
      count=count+1
      local node=state.nodes[i2]
      local nx=state.nodes[(i2%n)+1]
      local lx,lz=normalize2(nx.x-node.x,nx.z-node.z)
      local al,ar=boundsAt(i2)
      -- distance cull only for the finished track (long range view)
      if isRec or flatDist(player.position,node)<CFG.DRAW_RANGE then
        render.debugLine(vec3(node.x,node.y+0.05,node.z),vec3(nx.x,nx.y+0.05,nx.z),YELLOW)
        render.debugLine(vec3(node.x-lz*al,node.y+0.05,node.z+lx*al),
          vec3(nx.x-lz*al,nx.y+0.05,nx.z+lx*al),RED)
        render.debugLine(vec3(node.x-lz*ar,node.y+0.05,node.z+lx*ar),
          vec3(nx.x-lz*ar,nx.y+0.05,nx.z+lx*ar),RED)
      end
      if i2==toI then break end
      i2=(i2%n)+1
    end
  end)
  if not ok then
    writeLog("DRAW3D_ERROR"); flushLog()
  end
end)

-- MAP: window-local coords (comfy_map pattern). Bigger scale, thick lines,
-- bounds with a minimum offset so they never merge with the AI line.
local function computeMapBounds()
  local minX,maxX,minZ,maxZ=math.huge,-math.huge,math.huge,-math.huge
  for i=1,#state.nodes do
    local nd=state.nodes[i]
    local l,r=boundsAt(i)
    local b=segEnd(i)
    local lx,lz=normalize2(b.x-nd.x,b.z-nd.z)
    local pts={
      {x=nd.x-lz*l,z=nd.z+lx*l},
      {x=nd.x-lz*r,z=nd.z+lx*r},
    }
    for _,q in ipairs(pts) do
      if q.x<minX then minX=q.x end
      if q.x>maxX then maxX=q.x end
      if q.z<minZ then minZ=q.z end
      if q.z>maxZ then maxZ=q.z end
    end
  end
  if minX==math.huge then return nil end
  return {minX=minX,maxX=maxX,minZ=minZ,maxZ=maxZ}
end
local function drawMapInRect(q0,q1)
  local b=computeMapBounds()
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
  local n=#state.nodes
  local minOff=CFG.MAP_MIN_OFFSET
  -- bounds: dark red, thick, min offset from the line
  for pass=1,2 do
    local prev
    for i=1,n do
      local node=state.nodes[i]
      local nxt=state.nodes[(i%n)+1]
      local lx,lz=normalize2(nxt.x-node.x,nxt.z-node.z)
      local l,r=boundsAt(i)
      local off=(pass==1) and l or r
      if math.abs(off)*scale<minOff then
        off=(off>=0 and 1 or -1)*(minOff/math.max(scale,0.0001))
      end
      local px,pz=node.x-lz*off,node.z+lx*off
      local sx=mx+(px-cx)*scale
      local sy=my+(pz-cz)*scale
      if prev and segVisible(prev.x,prev.y,sx,sy) then
        ui.drawLine(prev,vec2(sx,sy),rgbm(0.55,0.05,0.05,1),3)
      end
      prev=vec2(sx,sy)
    end
  end
  -- Drift mode never recolors or classifies the saved route.
  local prev = vec2(mx + (state.nodes[1].x - cx) * scale,
    my + (state.nodes[1].z - cz) * scale)
  for i = 2, n do
    local sx = mx + (state.nodes[i].x - cx) * scale
    local sy = my + (state.nodes[i].z - cz) * scale
    if segVisible(prev.x, prev.y, sx, sy) then
      ui.drawLine(prev, vec2(sx, sy), rgbm(1.0, 0.85, 0.0, 0.95), 3)
    end
    prev = vec2(sx, sy)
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
function windowMain(dt)
  local okDraw,errDraw=pcall(function()
    ui.tabBar("RoutePilotTabs", function()
      ui.tabItem("Маршрут", function()
        ui.text(string.format("Точек: %d | %s",#state.nodes,state.status))
        for idx=1,4 do
          local label=string.format("%d %s",idx,idx==1 and "машина" or "машины")
          if idx>1 then ui.sameLine(0,4) end
          if ui.button(label,vec2(92,22)) then
            if state.testDrift.active then
              state.status="Остановите тест перед изменением основных границ"
            else
              applyWidthPreset(idx)
            end
          end
        end
        ui.sameLine(0,4)
        if ui.button(state.driftMode and "Дрифт: ВКЛ" or "Дрифт: ВЫКЛ",vec2(118,22)) then
          writeLog("DRIFT_BUTTON_CLICK current=%s",tostring(state.driftMode))
          flushLog()
          if state.testDrift.active then
            state.status="Сначала остановите тест дрифта"
          elseif not state.driftMode then
            startDriftMode()
          else
            stopDriftMode("Drift Mode: выключен")
          end
        end
        if ui.button(state.recLine and "СТОП запись линии" or "Запись линии",vec2(-0.5,24)) then
          if state.testDrift.active then
            state.status="Остановите тест перед записью основного маршрута"
          else
            if not state.recLine then
              stopDriftMode("Drift Mode выключен: запись линии")
              invalidateDriftPath()
            end
            state.recLine=not state.recLine
            if state.recLine then
              state.nodes={}; state.p={}; state.playerTelemetry=nil; state.routeGeometry=nil; state.boundsL={}; state.boundsR={}
              state.loaded=false; state.recBounds=false
              state.status="Запись линии и границ..."
            else
              state.status="Записано точек: "..#state.nodes
            end
          end
        end
        ui.sameLine(0,4)
        if ui.button(state.recBounds and "СТОП запись границ" or "Запись границ",vec2(-0.5,24)) then
          if state.testDrift.active then
            state.status="Остановите тест перед записью основных границ"
          elseif state.recBounds then
            state.recBounds=false; state.status="Границы записаны"
          else
            local player=ac.getCar(0)
            if player then
              state.recLine=false
              startBoundsRecording(player)
            end
          end
        end
        if ui.button(state.showWorldLines and "Скрыть линии на трассе" or "Показать линии",vec2(-0.5,22)) then
          state.showWorldLines=not state.showWorldLines
          writeLog("WORLD_LINES %s",state.showWorldLines and "ON" or "OFF")
        end
        ui.sameLine(0,4)
        if ui.button(state.loopRoute and "Круг: ВКЛ" or "Круг: ВЫКЛ",vec2(-0.5,22)) then
          if state.testDrift.active then
            state.status="Остановите тест перед изменением основного маршрута"
          else
            stopDriftMode("Drift Mode выключен: изменена замкнутость маршрута")
            invalidateDriftPath()
            state.loopRoute=not state.loopRoute
            state.p={}
          end
        end
        if ui.button("Сохранить",vec2(-0.25,22)) then saveLine() end
        ui.sameLine(0,4)
        if ui.button("Загрузить",vec2(-0.25,22)) then
          if state.testDrift.active then
            state.status="Остановите тест перед загрузкой основного маршрута"
          else
            loadLine()
          end
        end
        ui.sameLine(0,4)
        if ui.button("Очистить",vec2(-0.25,22)) then
          if state.testDrift.active then
            state.status="Остановите тест перед очисткой основного маршрута"
          else
            if state.driftMode and Drift then Drift.releaseAll() end
            state.driftMode=false
            invalidateDriftPath()
            state.nodes={}; state.p={}; state.boundsL={}; state.boundsR={}
            state.status="Очищено"; state.loaded=false
          end
        end
    ui.separator()
    if #state.nodes>=2 then
      local ws=ui.windowSize()
      if ws.y>CFG.MAP_TOP+60 then
        if ui.pushClipRect and ui.popClipRect then
          ui.pushClipRect(vec2(0,0),ws)
        end
        drawMapInRect(vec2(0,CFG.MAP_TOP),vec2(ws.x,ws.y))
        if ui.pushClipRect and ui.popClipRect then
          ui.popClipRect()
        end
      end
    else
      ui.text("Нет линии — нажмите «Запись линии»")
    end
      end)
      ui.tabItem("Дрифт тест", function()
        windowTestDrift(dt)
      end)
      ui.tabItem("Dev", function()
        ui.text("Диагностика контроллера RoutePilot")
        ui.text("Подробная телеметрия рулевого управления и динамики автомобиля.")
        if ui.button(state.steeringDiagnostics and "ЛогиРуля: ВКЛ" or "ЛогиРуля: ВЫКЛ",vec2(-0.5,28)) then
          state.steeringDiagnostics=not state.steeringDiagnostics
          testDriftState.steeringDiagnostics=state.steeringDiagnostics
          aiDriftState.steeringDiagnostics=state.steeringDiagnostics
          writeLog("STEERING_DIAGNOSTICS %s",state.steeringDiagnostics and "ON" or "OFF")
          flushLog()
        end
        ui.text(state.steeringDiagnostics and
          "Подробные STEER_DIAG и DYN_TRACE включены для ИИ; PLAYER_DYN_TRACE — для ручного управления игроком. Обычные CAR= строки остаются отдельным базовым логом." or
          "Подробная диагностика выключена. Для ИИ и игрока продолжается запись обычных CAR= логов.")
      end)
    end)
  end)
  if not okDraw then
    if logger then
      writeLog("UI_ERROR err=%s",tostring(errDraw))
      flushLog()
      pcall(ui.text,"UI error (в логе)")
    else
      pcall(ui.text,"UI error")
    end
  end
end
local function drawDriftTestMap(q0,q1)
  local test=state.testDrift
  if not test.geometry then
    local preview=DriftTest and DriftTest.build(test.shape,nil,nil,3.5) or nil
    test.geometry=preview
  end
  local g=test.geometry
  if not g or #g.nodes<2 then
    ui.text("Геометрия тестовой фигуры недоступна")
    return
  end
  local minX,maxX,minZ,maxZ=math.huge,-math.huge,math.huge,-math.huge
  for i=1,#g.nodes do
    local p=g.nodes[i]
    minX=math.min(minX,p.x); maxX=math.max(maxX,p.x)
    minZ=math.min(minZ,p.z); maxZ=math.max(maxZ,p.z)
  end
  local pad=5
  local scale=math.min(
    (q1.x-q0.x)/(math.max(1,maxX-minX)+pad*2),
    (q1.y-q0.y)/(math.max(1,maxZ-minZ)+pad*2))
  local cx=(minX+maxX)*0.5
  local cz=(minZ+maxZ)*0.5
  local mx=(q0.x+q1.x)*0.5
  local my=(q0.y+q1.y)*0.5
  local function screen(p)
    return vec2(mx+(p.x-cx)*scale,my+(p.z-cz)*scale)
  end
  ui.drawRectFilled(q0,q1,rgbm(0.055,0.06,0.075,1),5)
  ui.drawRect(q0,q1,rgbm(0.28,0.30,0.34,1),5)
  for i=1,#g.nodes do
    local j=i%#g.nodes+1
    if g.leftVisible[i] then
      ui.drawLine(screen(g.left[i]),screen(g.left[j]),rgbm(0.85,0.12,0.12,1),2)
    end
    if g.rightVisible[i] then
      ui.drawLine(screen(g.right[i]),screen(g.right[j]),rgbm(0.85,0.12,0.12,1),2)
    end
    ui.drawLine(screen(g.nodes[i]),screen(g.nodes[j]),rgbm(1,0.82,0.05,1),3)
    if g.laneNodes then
      ui.drawLine(screen(g.laneNodes[i]),screen(g.laneNodes[j]),rgbm(0.15,1.0,0.35,1),2)
    end
  end
  if test.active then
    local car=ac.getCar(0)
    if car and car.position then
      ui.drawCircleFilled(screen(car.position),5,rgbm(0,0.85,1,1),12)
    end
  else
    ui.drawCircleFilled(screen(g.nodes[1]),5,rgbm(0,0.85,1,1),12)
  end
end

function windowTestDrift(dt)
  local ok,err=pcall(function()
    local test=state.testDrift
    ui.text("Автономный тест дрифта по геометрическим фигурам")
    local shapes={{"circle","Круг"},{"eight","Восьмёрка"},{"oval","Овал"}}
    for i,s in ipairs(shapes) do
      if i>1 then ui.sameLine(0,5) end
      if ui.button((test.shape==s[1] and "● " or "")..s[2],vec2(105,27)) and not test.active then
        test.shape=s[1]
        test.geometry=nil
        test.status="Выбрана фигура: "..s[2]
        writeLog("DRIFT_TEST_SHAPE shape=%s",s[1])
      end
    end
    if ui.button(test.active and "Остановить тест" or "Включить дрифт",vec2(-0.5,30)) then
      if test.active then stopTestDrift("Тест дрифта остановлен")
      else startTestDrift() end
    end
    ui.text("Состояние: "..tostring(test.status))
    ui.text("Две полосы по 3,5 м | общая ширина 7 м")
    ui.text("Жёлтая — разделитель полос; красные — края дороги; зелёная — центр внутренней полосы (к центру круга).")
    ui.text(test.active and "Управление: Ctrl+8 (штатный AI Assetto Corsa)" or
      "Выберите фигуру и включите тест отдельно от основного Drift Mode.")
    local ws=ui.windowSize()
    local top=154
    if ws and ws.y>top+80 then
      drawDriftTestMap(vec2(0,top),vec2(ws.x,ws.y))
    end
  end)
  if not ok then
    writeLog("DRIFT_TEST_WINDOW_ERROR err=%s",tostring(err))
    pcall(ui.text,"Ошибка окна теста дрифта — см. routepilot_trace.txt")
  end
end

if ac.onRelease then
  ac.onRelease(function()
    if state.testDrift and state.testDrift.active then stopTestDrift("Приложение выгружается") end
    if Drift then Drift.releaseAll() end
    for idx in pairs(state.p) do releaseCar(idx) end
    if logger and logger.shutdown then
      pcall(logger.shutdown,logger,"RoutePilot released")
    end
  end)
end
loadLine()
loadBounds()
writeLog("ROUTEPILOT 0.9.6 INITIALIZED track=%s points=%d",getTrackTag(),#state.nodes)
flushLog()