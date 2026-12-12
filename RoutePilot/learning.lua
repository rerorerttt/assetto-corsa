-- RoutePilot profile learner V3.
-- Telemetry is sampled cheaply; policy changes happen only in batch rebuilds.
local Learning = {}
local MAGIC = "RP_PROFILE_LEARNING_V3"
local global = { lateralG=1.90, clean=0, risks=0, samples=0,
  passFactor=1.0, revision=0, window=nil, profileTimer=0 }
local cars = {}
local filePath, log = nil, function() end
local dirty, saveTimer, saveBusy = false, 0, false
local SAVE_INTERVAL, SAMPLE_INTERVAL, PROFILE_INTERVAL = 15.0, 0.20, 15.0
local MIN_BATCH_SAMPLES = 40

local function clamp(v,lo,hi) return math.max(lo,math.min(hi,v)) end
local function finite(v)
  return type(v)=="number" and v==v and v~=math.huge and v~=-math.huge
end
local function number(v,fb) return finite(v) and v or fb end
local function freshWindow()
  return {samples=0,clean=0,risks=0,corners=0,cleanCorners=0,
    lateralSum=0,slipSum=0,wheelSum=0,speedSum=0}
end
local function carModel(id)
  local key=tostring(id or "shared"):gsub("[^%w_%-]","_")
  local c=cars[key]
  if not c then
    c={lateralG=global.lateralG,confidence=0,clean=0,risks=0,window=freshWindow()}
    cars[key]=c
  end
  return c,key
end
local function addSample(w,clean,risk,corner,lateral,slip,wheel,speed)
  w.samples=w.samples+1
  if clean then w.clean=w.clean+1 end
  if risk then w.risks=w.risks+1 end
  if corner then
    w.corners=w.corners+1
    if clean then w.cleanCorners=w.cleanCorners+1 end
  end
  w.lateralSum=w.lateralSum+lateral
  w.slipSum=w.slipSum+slip
  w.wheelSum=w.wheelSum+wheel
  w.speedSum=w.speedSum+speed
end
local function serialize()
  return table.concat({MAGIC,string.format("G|%.5f|%d|%d|%d|%.4f|%d",
    clamp(global.lateralG,1.2,3.8),global.clean,global.risks,
    global.revision,clamp(global.passFactor,1.0,1.75),global.samples)},"\n")
end
local function load()
  if not filePath or not io or type(io.load)~="function" then return end
  local ok,raw=pcall(io.load,filePath)
  if not ok or type(raw)~="string" then return end
  if raw:match("^([^\r\n]+)")~=MAGIC then
    log("LEARNING_PROFILE_NEW_STORE old_data_preserved=true")
    return
  end
  local g,clean,risks,revision,pass,samples=raw:match(
    "G|([%d%.%-]+)|(%d+)|(%d+)|(%d+)|([%d%.%-]+)|(%d+)")
  if g then
    global.lateralG=clamp(tonumber(g) or 1.90,1.2,3.8)
    global.clean=tonumber(clean) or 0
    global.risks=tonumber(risks) or 0
    global.revision=tonumber(revision) or 0
    global.passFactor=clamp(tonumber(pass) or 1.0,1.0,1.75)
    global.samples=tonumber(samples) or 0
  end
  log("LEARNING_PROFILE_LOADED lateral_g=%.3f revision=%d samples=%d",
    global.lateralG,global.revision,global.samples)
end
local function save()
  if not dirty or saveBusy or not filePath or not io or
      type(io.saveAsync)~="function" then return end
  local payload=serialize()
  dirty=false
  saveBusy=true
  local ok,err=pcall(io.saveAsync,filePath,payload,function(problem)
    saveBusy=false
    if problem then dirty=true; log("LEARNING_SAVE_FAILED err=%s",tostring(problem)) end
  end,true)
  if not ok then
    saveBusy=false; dirty=true
    log("LEARNING_SAVE_START_FAILED err=%s",tostring(err))
  end
end

function Learning.setup(path,track,logger)
  filePath=path
  log=logger or function() end
  load()
  log("LEARNING_PROFILE_READY scope=ALL_TRACKS_SHARED_POLICY mode=BATCHED")
end

-- Hot-path lookup reads the last committed profile; it never learns or allocates.
function Learning.limit(track,carId,progress,base,p)
  base=clamp(number(base,18.0),7.5,26.0)
  local key=tostring(carId or "shared"):gsub("[^%w_%-]","_")
  local c=cars[key]
  local learnedG=global.lateralG
  if c and c.confidence>=12 then learnedG=learnedG*0.65+c.lateralG*0.35 end
  local limit=clamp(learnedG*9.81,base*0.88,26.0)
  if p then
    p.learningLateralLimit=limit
    p.learningRevision=global.revision
    p.learningThrottleTrim=1.0
  end
  return limit
end

-- O(1) telemetry accumulator, sampled at 5 Hz per car. No policy mutation here.
function Learning.observe(track,carId,progress,routeLength,curvature,p,dt)
  if not p then return end
  local step=clamp(number(dt,0.016),0,0.10)
  p.learningSampleTimer=(p.learningSampleTimer or 0)+step
  if p.learningSampleTimer<SAMPLE_INTERVAL then return end
  p.learningSampleTimer=p.learningSampleTimer-SAMPLE_INTERVAL
  if p.learningSampleTimer>SAMPLE_INTERVAL then p.learningSampleTimer=0 end

  local speed=math.max(0,number(p.learningSpeed,0))
  local lateral=math.abs(number(p.lateralAccel,0))
  local slip=math.abs(number(p.slipAngle,0))
  local wheel=math.max(0,number(p.wheelSlip,0))
  local yaw=math.abs(number(p.measuredYawRate,number(p.yawRate,0)))
  local roadK=math.abs(number(curvature,0))
  local corner=roadK>0.00035 and speed*speed*roadK>0.8
  local recovering=p.offTrackRecovering==true or p.projectionLost==true
  local risk=slip>0.42 or wheel>0.90 or yaw>4.5 or recovering
  local clean=speed>12 and slip<0.24 and wheel<0.55 and yaw<3.2 and not recovering
  local c=carModel(carId)
  addSample(c.window,clean,risk,corner,lateral,slip,wheel,speed)
  if not global.window then global.window=freshWindow() end
  addSample(global.window,clean,risk,corner,lateral,slip,wheel,speed)
  p.learningRisk=risk
  p.learningIsCorner=corner
  p.learningLateralLimit=clamp(global.lateralG*9.81,7.5,26.0)
  p.learningThrottleTrim=1.0
  p.learningRevision=global.revision
end

local function rebuildWindow(w,scope,carKey)
  if w.samples<MIN_BATCH_SAMPLES then return false end
  local cleanRatio=w.clean/math.max(1,w.samples)
  local riskRatio=w.risks/math.max(1,w.samples)
  local cornerRatio=w.cleanCorners/math.max(1,w.corners)
  local meanLateral=w.lateralSum/math.max(1,w.samples)
  local old=scope=="GLOBAL" and global.lateralG or cars[carKey].lateralG
  local nextValue=old
  if w.corners>=12 and cornerRatio>=0.88 and cleanRatio>=0.82 and
      riskRatio<=0.08 and meanLateral>old*9.81*0.62 then
    local observedG=meanLateral/9.81
    local target=clamp(observedG*1.10,old,3.2)
    nextValue=math.min(target,old+0.025)
  end
  local promoted=nextValue>old+0.0005
  if scope=="GLOBAL" then
    global.clean=global.clean+w.clean
    global.risks=global.risks+w.risks
    global.samples=global.samples+w.samples
    if promoted then global.lateralG=nextValue; global.revision=global.revision+1; dirty=true end
    log("LEARNING_PROFILE_REBUILD scope=GLOBAL samples=%d clean=%.3f risk=%.3f corners=%d corner_clean=%.3f mean_lat=%.2f lateral_g=%.3f promoted=%s revision=%d",
      w.samples,cleanRatio,riskRatio,w.corners,cornerRatio,meanLateral,
      global.lateralG,tostring(promoted),global.revision)
  else
    local c=cars[carKey]
    c.clean=c.clean+w.clean
    c.risks=c.risks+w.risks
    c.confidence=c.confidence+w.cleanCorners
    if promoted then
      c.lateralG=nextValue
      global.revision=global.revision+1
      dirty=true
    end
    log("LEARNING_PROFILE_REBUILD scope=CAR car=%s samples=%d clean=%.3f risk=%.3f corners=%d lateral_g=%.3f promoted=%s",
      carKey,w.samples,cleanRatio,riskRatio,w.corners,c.lateralG,tostring(promoted))
  end
  return true
end

function Learning.update(dt)
  local step=math.max(0,number(dt,0))
  saveTimer=saveTimer+step
  global.profileTimer=global.profileTimer+step
  if global.profileTimer>=PROFILE_INTERVAL then
    global.profileTimer=global.profileTimer-PROFILE_INTERVAL
    if global.window and rebuildWindow(global.window,"GLOBAL") then
      global.window=freshWindow()
    end
    for key,c in pairs(cars) do
      if rebuildWindow(c.window,"CAR",key) then c.window=freshWindow() end
    end
  end
  if saveTimer>=SAVE_INTERVAL then
    saveTimer=saveTimer-SAVE_INTERVAL
    save()
  end
end

function Learning.passWindow(track,carId,base)
  return math.max(0,number(base,18.0))*clamp(global.passFactor,1.0,1.75)
end
function Learning.passResult(track,carId,success,elapsed)
  if success then
    global.passFactor=clamp(global.passFactor+0.035,1.0,1.75)
    global.revision=global.revision+1
    dirty=true
    log("LEARNING_PASS_SUCCESS car=%s anticipation=%.2f revision=%d",
      tostring(carId),global.passFactor,global.revision)
  end
end
function Learning.flush() save() end
return Learning
