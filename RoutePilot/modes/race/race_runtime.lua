-- Race-only spawn and recovery lifecycle.
-- This module owns its watchdog/spawn timers and controller re-anchoring.
local RaceRuntime = {}
local RaceRuntimeState = require("race_runtime_state")
local okDriver, Driver = pcall(require, "driver")
local driverLoadError = nil
local driverSetupError = nil
if not okDriver then
  driverLoadError = tostring(Driver)
  Driver = nil
elseif type(Driver) ~= "table" or type(Driver.update) ~= "function" then
  driverLoadError = "driver module returned an invalid interface"
  Driver = nil
end

local getAppInputs, runtime, CFG
local clamp, lerp, flatDist, normalize2, safeNumber
local segmentCount, segEnd, findNearestSeg
local walkLine, lateralOf, boundsAt, getVertexCurvature, carAheadFull
local buildSpawnRouteMetrics, findRouteDistanceAtPosition, sampleSpawnRoute, spotIsClear
local writeLog, flushLog
local driverReady = false
local driverFailureLogged = false
local teleportHome

local function syncInputs()
  if not getAppInputs or not runtime then return end
  local inputs = getAppInputs()
  if type(inputs) ~= "table" then return end
  runtime.nodes = inputs.nodes or {}
  runtime.loopRoute = inputs.loopRoute ~= false
  runtime.loaded = inputs.loaded == true
  runtime.recLine = inputs.recLine == true
  runtime.enabled = inputs.enabled ~= false
  runtime.logsEnabled = inputs.logsEnabled == true
  runtime.steeringDiagnostics = inputs.steeringDiagnostics == true
  runtime.followGap = safeNumber(inputs.followGap, 8.0)
end

function RaceRuntime.setup(ctx)
  assert(type(ctx) == "table" and type(ctx.getAppInputs) == "function" and ctx.CFG,
    "RaceRuntime.setup requires getAppInputs and CFG")
  getAppInputs, runtime, CFG = ctx.getAppInputs, RaceRuntimeState.new(), ctx.CFG
  clamp, lerp, flatDist = ctx.clamp, ctx.lerp, ctx.flatDist
  normalize2, safeNumber = ctx.normalize2, ctx.safeNumber
  segmentCount, segEnd, findNearestSeg = ctx.segmentCount, ctx.segEnd, ctx.findNearestSeg
  walkLine, lateralOf, boundsAt = ctx.walkLine, ctx.lateralOf, ctx.boundsAt
  getVertexCurvature, carAheadFull = ctx.getVertexCurvature, ctx.carAheadFull
  buildSpawnRouteMetrics, findRouteDistanceAtPosition, sampleSpawnRoute, spotIsClear =
    ctx.buildSpawnRouteMetrics, ctx.findRouteDistanceAtPosition, ctx.sampleSpawnRoute, ctx.spotIsClear
  writeLog, flushLog = ctx.log, ctx.flushLog
  syncInputs()
end

local function ensureDriver()
  syncInputs()
  if driverReady then return true end
  if not Driver then
    if not driverFailureLogged and driverLoadError and writeLog then
      writeLog("RACE_DRIVER_UNAVAILABLE reason=%s", driverLoadError)
      driverFailureLogged = true
    end
    return false
  end
  if type(Driver.setup) ~= "function" then
    driverSetupError = "Driver.setup is missing"
    if writeLog then writeLog("RACE_DRIVER_SETUP_FAIL reason=%s", driverSetupError) end
    return false
  end
  local ok, err = pcall(Driver.setup, CFG, runtime, {
    segmentCount=segmentCount, segEnd=segEnd, walkLine=walkLine,
    findNearestSeg=findNearestSeg, lateralOf=lateralOf, boundsAt=boundsAt,
    getVertexCurvature=getVertexCurvature, carAheadFull=carAheadFull,
    teleportHome=teleportHome, log=writeLog,
  })
  if not ok then
    local message = tostring(err)
    if driverSetupError ~= message and writeLog then
      writeLog("RACE_DRIVER_SETUP_FAIL reason=%s", message)
    end
    driverSetupError = message
    return false
  end
  driverSetupError = nil
  driverFailureLogged = false
  driverReady = true
  if writeLog then writeLog("RACE_DRIVER_READY cars_state=private") end
  return true
end

local function tryEndTeleport(sim,dt)
  if runtime.loopRoute or not runtime.loaded or #runtime.nodes<2 or
     type(physics)~="table" or type(physics.setAICarPosition)~="function" then return end
  runtime.endTeleportCooldown=runtime.endTeleportCooldown or {}
  local metrics=runtime.endRouteMetrics
  if not metrics or runtime.endRouteMetricCount~=#runtime.nodes or
     runtime.endRouteMetricLoop~=runtime.loopRoute then
    metrics=buildSpawnRouteMetrics()
    runtime.endRouteMetrics=metrics
    runtime.endRouteMetricCount=#runtime.nodes
    runtime.endRouteMetricLoop=runtime.loopRoute
  end
  if not metrics or metrics.loop or metrics.length<25 then return end
  local last=runtime.nodes[#runtime.nodes]
  local before=runtime.nodes[#runtime.nodes-1]
  local tx,tz=normalize2(last.x-before.x,last.z-before.z)
  for carIndex=0,sim.carsCount-1 do
    local car=ac.getCar(carIndex)
    if car and car.isActive and car.isAIControlled then
      local cooldown=math.max(0,(runtime.endTeleportCooldown[carIndex] or 0)-dt)
      runtime.endTeleportCooldown[carIndex]=cooldown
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
                -- Endpoint wrapping is Race-owned; seed only Race projection state.
                runtime.spawnHints=runtime.spawnHints or {}
                runtime.spawnHints[carIndex]={segment=routeSegment,parameter=routeParameter}
                runtime.p[carIndex]=nil
                runtime.endTeleportCooldown[carIndex]=3.0
                runtime.rescueWatch=runtime.rescueWatch or {}
                runtime.rescueWatch[carIndex]={cooldown=2.0}
                writeLog("END_WRAP_TELEPORT id=%d route_distance=%.1f direction=RECORDED_FORWARD pos=(%.2f,%.2f,%.2f)",
                  carIndex,routeDistance,safePos.x,safePos.y,safePos.z)
                moved=true
                break
              end
            end
          end
          if not moved then runtime.endTeleportCooldown[carIndex]=0.5 end
        end
      end
    end
  end
end
-- Spawn teleport runs when the roster is stable; it NEVER blocks driving.
local function trySpawnTeleport(sim,dt)
  if runtime.spawnDone then return end
  if not runtime.loaded or runtime.recLine or #runtime.nodes<2 then return end
  runtime.spawnWait=runtime.spawnWait+dt
  local aiCars={}
  for i=1,sim.carsCount-1 do
    local car=ac.getCar(i)
    if car and car.isActive and car.isAIControlled then aiCars[#aiCars+1]=i end
  end
  local roster=table.concat(aiCars,",")
  if #aiCars==0 then
    if runtime.spawnWait>=CFG.SPAWN_WAIT_TIMEOUT then
      runtime.spawnDone=true
    end
    return
  end
  if roster~=runtime.spawnLastRoster then
    runtime.spawnLastRoster=roster
    runtime.spawnStable=0
    return
  end
  runtime.spawnStable=runtime.spawnStable+dt
  if runtime.spawnStable<CFG.SPAWN_STABLE_TIME then return end
  -- teleport (in parallel with driving; adopted cars keep their personality)
  if type(physics)~="table" or type(physics.setAICarPosition)~="function" then
    runtime.spawnDone=true; return
  end
  local metrics=buildSpawnRouteMetrics()
  if not metrics then runtime.spawnDone=true; return end
  local count=#aiCars
  local gap=math.min(CFG.SPAWN_GAP,metrics.length/(count+1))
  if gap<CFG.SPAWN_MIN_GAP then runtime.spawnDone=true; return end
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
        runtime.p[carIndex]=nil
        runtime.spawnHints[carIndex]={segment=routeSegment,parameter=routeParameter}
        writeLog("SPAWN_CAR id=%d pos=(%.2f,%.2f,%.2f) dir=(%.3f,%.3f) route_seg=%d route_t=%.3f",
          carIndex,position.x,position.y,position.z,direction.x,direction.z,
          routeSegment,routeParameter)
      else failed=failed+1 end
    else failed=failed+1 end
  end
  runtime.spawnDone=true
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
    local a=runtime.nodes[seg]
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
        if runtime.loopRoute then seg=(seg%segs)+1
        elseif seg<segs then seg=seg+1 else return nil end
        t=0
      else
        if runtime.loopRoute then seg=((seg-2)%segs)+1
        elseif seg>1 then seg=seg-1 else return nil end
        t=1
      end
    else
      if sign>=0 then
        if runtime.loopRoute then seg=(seg%segs)+1
        elseif seg<segs then seg=seg+1 else return nil end
        t=0
      else
        if runtime.loopRoute then seg=((seg-2)%segs)+1
        elseif seg>1 then seg=seg-1 else return nil end
        t=1
      end
    end
  end
  return nil
end
teleportHome = function(carIndex,car)
  if type(physics)~="table" or type(physics.setAICarPosition)~="function" then
    writeLog("RESCUE_FAILED id=%d reason=no_teleport_api",carIndex)
    return false
  end
  if #runtime.nodes<2 or not car or not car.position then return false end

  -- Recovery direction is fixed by Race's recorded line order.
  local driverState=runtime.p and runtime.p[carIndex]
  local hintSeg=driverState and driverState.segIdx or 1
  local allowGlobal=not (driverState and driverState.routeLocked and driverState.segIdx)
  local seg,t,routeError=findNearestSeg(car.position,hintSeg,allowGlobal,nil)
  if not allowGlobal and routeError>15.0 then
    seg,t,routeError=findNearestSeg(car.position,hintSeg,true,nil)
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
            -- Preserve Race's forward route location through reacquisition.
            runtime.spawnHints=runtime.spawnHints or {}
            runtime.spawnHints[carIndex]={segment=sampleSeg,parameter=sampleT}
            runtime.p[carIndex]=nil
            runtime.rescueWatch=runtime.rescueWatch or {}
            runtime.rescueWatch[carIndex]={cooldown=3.0}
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
    if runtime.rescueWatch then runtime.rescueWatch[carIndex]=nil end
    return false
  end
  runtime.rescueWatch=runtime.rescueWatch or {}
  local w=runtime.rescueWatch[carIndex]
  if not w then
    w={rolloverT=0,gasStallT=0,lastPosition=vec3(car.position.x,car.position.y,car.position.z),progressPositionX=car.position.x,progressPositionZ=car.position.z,progressCheckT=0,cooldown=0}
    runtime.rescueWatch[carIndex]=w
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
  local p=runtime.p and runtime.p[carIndex]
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
      runtime.rescueWatch[carIndex]={cooldown=3.0}
      return true
    end
    -- Keep the fault timers, but retry the forward-point scan only every two seconds.
    w.retryT=2.0
  end
  return false
end

local function releaseCar(carIndex)
  local ok, controls = pcall(ac.overrideCarControls, carIndex)
  if ok and controls then
    controls.combineAxis = false
    controls.steer, controls.gas, controls.brake, controls.handbrake = 0, 0, 0, 0
  end
  runtime.p[carIndex] = nil
end

function RaceRuntime.releaseAllCars()
  if not runtime then return end
  local indices = {}
  for index in pairs(runtime.p) do indices[#indices + 1] = index end
  for _, index in ipairs(indices) do releaseCar(index) end
end

function RaceRuntime.resetCars()
  if not runtime then return end
  runtime.p = {}
  runtime.playerTelemetry = nil
end

function RaceRuntime.invalidateRouteMetrics()
  if not runtime then return end
  runtime.routeGeometry = nil
  runtime.routeLength = 0.0
  runtime.routeMetricCount = nil
  runtime.routeMetricLoop = nil
  runtime.endRouteMetrics = nil
  runtime.endRouteMetricCount = nil
  runtime.endRouteMetricLoop = nil
  runtime.endTeleportCooldown = {}
end

function RaceRuntime.onRouteLoaded()
  if not runtime then return end
  RaceRuntime.resetCars()
  runtime.spawnHints = {}
  RaceRuntime.invalidateRouteMetrics()
  runtime.endTeleportCooldown = {}
  runtime.rescueWatch = {}
  if not runtime.spawnPerformed then
    runtime.spawnDone = false
    runtime.spawnWait = 0
    runtime.spawnStable = 0
    runtime.spawnLastRoster = ""
  end
end

function RaceRuntime.onTrackChanged()
  if not runtime then return end
  RaceRuntime.resetCars()
  RaceRuntime.invalidateRouteMetrics()
  runtime.spawnHints = {}
  runtime.endTeleportCooldown = {}
  runtime.rescueWatch = {}
  runtime.spawnDone = false
  runtime.spawnWait = 0
  runtime.spawnStable = 0
  runtime.spawnLastRoster = ""
end

function RaceRuntime.onNewRecording()
  if not runtime then return end
  RaceRuntime.resetCars()
  RaceRuntime.invalidateRouteMetrics()
  runtime.spawnHints = {}
  runtime.spawnDone = false
  runtime.spawnWait = 0
  runtime.spawnStable = 0
  runtime.spawnLastRoster = ""
end

function RaceRuntime.clearPlayerTelemetry()
  if runtime then runtime.playerTelemetry = nil end
end

function RaceRuntime.setLoggingEnabled(enabled)
  if not runtime then return end
  runtime.logsEnabled = enabled == true
  if not runtime.logsEnabled then
    runtime.playerTelemetry = nil
    for _, carState in pairs(runtime.p) do
      carState.dynTraceTimer = nil
      carState.steerDiagTimer = nil
      carState.steerEventCooldown = nil
    end
  end
end

function RaceRuntime.isOvertaking(index)
  local p = runtime and runtime.p[index]
  return p ~= nil and p.overtakeSide ~= nil and p.overtakeSide ~= 0
end

function RaceRuntime.getStatus()
  if driverLoadError then return false, "Driver load failed: " .. driverLoadError end
  if driverSetupError then return false, "Driver setup failed: " .. driverSetupError end
  if not driverReady then return false, "Driver is initializing" end
  return true, nil
end

local function getSortData(index)
  local p = runtime and runtime.p[index]
  return safeNumber(p and p.trafficPriority), p and p.routeProgress
end

function RaceRuntime.observePlayer(player, dt, steerInput)
  if not ensureDriver() or not Driver.observePlayer then
    RaceRuntime.clearPlayerTelemetry()
    return false, "DRIVER_UNAVAILABLE"
  end
  local ok, err = pcall(Driver.observePlayer, player, dt, steerInput)
  if not ok then
    RaceRuntime.clearPlayerTelemetry()
    return false, err
  end
  return true
end

function RaceRuntime.recordTelemetry(sim, enabled, recordingLine)
  if not runtime or not enabled or not sim then return false end
  local any = false
  if Driver and Driver.telemetryLine then
    for i = 0, sim.carsCount - 1 do
      local car = ac.getCar(i)
      local p = runtime.p[i]
      if car and car.isActive and car.isAIControlled and p then
        writeLog(Driver.telemetryLine(i, car, p))
        any = true
      end
    end
    local player = ac.getCar(0)
    if not runtime.p[0] and #runtime.nodes >= 2 and not recordingLine and
        player and player.isActive and runtime.playerTelemetry then
      writeLog(Driver.telemetryLine(0, player, runtime.playerTelemetry))
      any = true
    end
  end
  return any
end

function RaceRuntime.update(sim, dt, playerAI)
  if not runtime or not sim then return false end
  syncInputs()
  -- Spawn and open-route wrapping are owned by Race and run before controls.
  if runtime.enabled and runtime.loaded and #runtime.nodes >= 2 then
    local spawnOK, spawnError = pcall(trySpawnTeleport, sim, dt)
    if not spawnOK and writeLog then
      writeLog("RACE_SPAWN_ERROR err=%s", tostring(spawnError))
    end
    local endOK, endError = pcall(tryEndTeleport, sim, dt)
    if not endOK and writeLog then
      writeLog("RACE_END_RECOVERY_ERROR err=%s", tostring(endError))
    end
  end
  if not ensureDriver() then
    RaceRuntime.releaseAllCars()
    return false
  end
  local driveOrder = {}
  for i = 0, sim.carsCount - 1 do
    local car = ac.getCar(i)
    local shouldDrive = car and car.isActive and car.isAIControlled
    if i == 0 then shouldDrive = shouldDrive and playerAI end
    if shouldDrive then
      driveOrder[#driveOrder + 1] = i
    elseif runtime.p[i] then
      releaseCar(i)
    end
  end
  if Driver.prepareTraffic then
    local okTraffic, errTraffic = pcall(Driver.prepareTraffic, sim, driveOrder, dt)
    if not okTraffic then writeLog("TRAFFIC_COORDINATOR_ERROR err=%s", tostring(errTraffic)) end
  end
  table.sort(driveOrder, function(a, b)
    local priorityA, progressA = getSortData(a)
    local priorityB, progressB = getSortData(b)
    if priorityA ~= priorityB then return priorityA > priorityB end
    if progressA ~= nil and progressB ~= nil and progressA ~= progressB then
      return progressA < progressB
    end
    if progressA ~= nil and progressB == nil then return true end
    if progressA == nil and progressB ~= nil then return false end
    return a < b
  end)
  for _, index in ipairs(driveOrder) do
    local car = ac.getCar(index)
    if car and car.isActive and car.isAIControlled then
      local rescueOK, rescued = pcall(updateRescueWatchdog, index, car, dt)
      if not rescueOK and writeLog then
        writeLog("RACE_RESCUE_WATCHDOG_ERROR id=%d err=%s", index, tostring(rescued))
        rescued = false
      end
      if not rescued then
        local ok, err = pcall(Driver.update, index, car, dt)
        if not ok then
          writeLog("DRIVER_ERROR id=%d err=%s", index, tostring(err))
          releaseCar(index)
        end
      end
    end
  end
  return true
end

return RaceRuntime
