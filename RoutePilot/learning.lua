-- RoutePilot profile learner V3.
-- Telemetry is sampled cheaply; policy changes happen only in batch rebuilds.
local Learning = {}
local MAGIC = "RP_PROFILE_LEARNING_V4"
local LEGACY_MAGIC = "RP_PROFILE_LEARNING_V3"
local global = { lateralG=1.90, lineAggression=0.55, steerScale=1.0,
  clean=0, risks=0, samples=0, passFactor=1.0, revision=0,
  window=nil, profileTimer=0 }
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
    cleanCornerLateralSum=0,lateralSum=0,slipSum=0,wheelSum=0,speedSum=0,
    straightSamples=0,steerReversals=0,steerRisks=0}
end
local function carModel(id)
  local key=tostring(id or "shared"):gsub("[^%w_%-]","_")
  local c=cars[key]
  if not c then
    c={lateralG=global.lateralG,lineAggression=global.lineAggression,steerScale=1.0,confidence=0,steerConfidence=0,clean=0,risks=0,window=freshWindow()}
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
    if clean then
      w.cleanCorners=w.cleanCorners+1
      w.cleanCornerLateralSum=w.cleanCornerLateralSum+lateral
    end
  end
  w.lateralSum=w.lateralSum+lateral
  w.slipSum=w.slipSum+slip
  w.wheelSum=w.wheelSum+wheel
  w.speedSum=w.speedSum+speed
end
local function serialize()
  local lines={MAGIC,string.format("G|%.5f|%.4f|%.4f|%d|%d|%d|%.4f|%d",
    clamp(global.lateralG,1.2,3.8),clamp(global.lineAggression,0.0,1.0),
    clamp(global.steerScale,0.65,1.10),global.clean,global.risks,
    global.revision,clamp(global.passFactor,1.0,1.75),global.samples)}
  for key,c in pairs(cars) do
    lines[#lines+1]=string.format("C|%s|%.5f|%.4f|%.4f|%d",
      key,clamp(c.lateralG,1.2,3.8),clamp(c.lineAggression,0,1),
      clamp(c.steerScale,0.65,1.10),math.floor(c.steerConfidence or 0))
  end
  return table.concat(lines,"\n")
end

local function load()
  if not filePath or not io or type(io.load)~="function" then return end
  local ok,raw=pcall(io.load,filePath)
  if not ok or type(raw)~="string" then return end
  local magic=raw:match("^([^\r\n]+)")
  if magic~=MAGIC and magic~=LEGACY_MAGIC then
    log("LEARNING_PROFILE_NEW_STORE old_data_preserved=true")
    return
  end
  local g,aggression,steer,clean,risks,revision,pass,samples=
    raw:match("G|([%d%.%-]+)|([%d%.%-]+)|([%d%.%-]+)|(%d+)|(%d+)|(%d+)|([%d%.%-]+)|(%d+)")
  if not g then
    g,aggression,clean,risks,revision,pass,samples=
      raw:match("G|([%d%.%-]+)|([%d%.%-]+)|(%d+)|(%d+)|(%d+)|([%d%.%-]+)|(%d+)")
  end
  if g then
    global.lateralG=clamp(tonumber(g) or 1.90,1.2,3.8)
    global.lineAggression=clamp(tonumber(aggression) or 0.55,0,1)
    global.steerScale=clamp(tonumber(steer) or 1.0,0.65,1.10)
    global.clean=tonumber(clean) or 0
    global.risks=tonumber(risks) or 0
    global.revision=tonumber(revision) or 0
    global.passFactor=clamp(tonumber(pass) or 1.0,1.0,1.75)
    global.samples=tonumber(samples) or 0
  end
  for key,lat,agg,scale,confidence in raw:gmatch(
      "C|([%w_%-]+)|([%d%.%-]+)|([%d%.%-]+)|([%d%.%-]+)|(%d+)") do
    local car=carModel(key)
    car.lateralG=clamp(tonumber(lat) or global.lateralG,1.2,3.8)
    car.lineAggression=clamp(tonumber(agg) or global.lineAggression,0,1)
    car.steerScale=clamp(tonumber(scale) or 1.0,0.65,1.10)
    car.steerConfidence=tonumber(confidence) or 0
  end
  log("LEARNING_PROFILE_LOADED lateral_g=%.3f steer_scale=%.3f revision=%d samples=%d",
    global.lateralG,global.steerScale,global.revision,global.samples)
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
  log("LEARNING_PROFILE_READY scope=ALL_TRACKS_SHARED_POLICY mode=AUTONOMOUS_BATCHED steering=ADAPTIVE")
end

-- Hot-path lookup reads the last committed profile; it never learns or allocates.
function Learning.limit(track,carId,progress,base,p)
  base=clamp(number(base,18.0),7.5,26.0)
  local key
  if p and p.learningKey then key=p.learningKey
  else
    key=tostring(carId or "shared"):gsub("[^%w_%-]","_")
    if p then p.learningKey=key end
  end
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
  local straight=p.roadStraight==true
  local steer=number(p.rawSteer,0)
  local c=carModel(carId)
  local reversal=false
  if straight and p.learningPreviousSteer~=nil and
     steer*p.learningPreviousSteer<0 and
     math.abs(steer)>0.035 and math.abs(p.learningPreviousSteer)>0.035 then
    reversal=true
    p.learningSteerReversalCount=(p.learningSteerReversalCount or 0)+1
  end
  p.learningPreviousSteer=straight and steer or nil

  local corner=roadK>0.00035 and speed*speed*roadK>0.8
  local recovering=p.offTrackRecovering==true or p.projectionLost==true
  local risk=slip>0.42 or wheel>0.90 or yaw>4.5 or recovering
  local clean=speed>12 and slip<0.24 and wheel<0.55 and yaw<3.2 and not recovering
  addSample(c.window,clean,risk,corner,lateral,slip,wheel,speed)
  if straight then c.window.straightSamples=c.window.straightSamples+1 end
  if reversal then c.window.steerReversals=c.window.steerReversals+1 end
  local steeringRisk=slip>0.42 or
    (speed>15 and math.abs(number(p.yawRateFeedbackError,0))>0.60)
  if steeringRisk then c.window.steerRisks=c.window.steerRisks+1 end
  if not global.window then global.window=freshWindow() end
  addSample(global.window,clean,risk,corner,lateral,slip,wheel,speed)
  if straight then global.window.straightSamples=global.window.straightSamples+1 end
  if reversal then global.window.steerReversals=global.window.steerReversals+1 end
  if steeringRisk then global.window.steerRisks=global.window.steerRisks+1 end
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
  local meanLateral=w.cleanCornerLateralSum/math.max(1,w.cleanCorners)
  local old=scope=="GLOBAL" and global.lateralG or cars[carKey].lateralG
  local nextValue=old
  local oldAggression=scope=="GLOBAL" and global.lineAggression or cars[carKey].lineAggression
  local nextAggression=oldAggression
  if w.corners>=12 and cornerRatio>=0.88 and cleanRatio>=0.82 and
      riskRatio<=0.08 and meanLateral>old*9.81*0.62 then
    local observedG=meanLateral/9.81
    local target=clamp(observedG*1.10,old,3.2)
    nextValue=math.min(target,old+0.025)
  end
  local oldSteer=scope=="GLOBAL" and global.steerScale or cars[carKey].steerScale
  local nextSteer=oldSteer
  local straightCount=w.straightSamples or 0
  local reversalRate=(w.steerReversals or 0)/math.max(1,straightCount)
  local steeringRiskRate=(w.steerRisks or 0)/math.max(1,w.samples)
  if steeringRiskRate>0.12 then
    nextSteer=math.max(0.65,oldSteer-0.025)
  elseif straightCount>=20 and reversalRate>0.16 then
    nextSteer=math.max(0.65,oldSteer-0.035)
  elseif straightCount>=40 and reversalRate<0.035 and cleanRatio>=0.88 and riskRatio<=0.04 then
    nextSteer=math.min(1.10,oldSteer+0.008)
  end
  local steerChanged=math.abs(nextSteer-oldSteer)>0.0005
  local promoted=nextValue>old+0.0005
  if w.corners>=12 and cornerRatio>=0.88 and cleanRatio>=0.84 and riskRatio<=0.08 then
    nextAggression=math.min(0.90,oldAggression+0.015)
  elseif riskRatio>=0.12 then
    nextAggression=math.max(0.20,oldAggression-0.020)
  end
  local aggressionChanged=math.abs(nextAggression-oldAggression)>0.0005
  if scope=="GLOBAL" then
    global.clean=global.clean+w.clean
    global.risks=global.risks+w.risks
    global.samples=global.samples+w.samples
    dirty=true
    if promoted then global.lateralG=nextValue end
    if aggressionChanged then global.lineAggression=nextAggression end
    if steerChanged then global.steerScale=nextSteer end
    if promoted or aggressionChanged or steerChanged then global.revision=global.revision+1; dirty=true end
    log("LEARNING_PROFILE_REBUILD scope=GLOBAL samples=%d clean=%.3f risk=%.3f corners=%d corner_clean=%.3f mean_lat=%.2f mean_slip=%.3f mean_wheel=%.3f mean_speed=%.2f lateral_g=%.3f line_aggression=%.3f steer_scale=%.3f reversals=%d straight=%d steer_risk=%.3f promoted=%s revision=%d",
      w.samples,cleanRatio,riskRatio,w.corners,cornerRatio,meanLateral,
      w.slipSum/math.max(1,w.samples),w.wheelSum/math.max(1,w.samples),
      w.speedSum/math.max(1,w.samples),global.lateralG,global.lineAggression,
      global.steerScale,w.steerReversals or 0,straightCount,steeringRiskRate,
      tostring(promoted),global.revision)
  else
    local c=cars[carKey]
    c.clean=c.clean+w.clean
    c.risks=c.risks+w.risks
    if cleanRatio>=0.82 and riskRatio<=0.08 then
      c.confidence=c.confidence+w.cleanCorners
    end
    if promoted then c.lateralG=nextValue end
    if aggressionChanged then c.lineAggression=nextAggression end
    if steerChanged then c.steerScale=nextSteer end
    c.steerConfidence=(c.steerConfidence or 0)+straightCount
    if promoted or aggressionChanged or steerChanged then global.revision=global.revision+1; dirty=true end
    log("LEARNING_PROFILE_REBUILD scope=CAR car=%s samples=%d clean=%.3f risk=%.3f corners=%d lateral_g=%.3f line_aggression=%.3f promoted=%s",
      carKey,w.samples,cleanRatio,riskRatio,w.corners,c.lateralG,c.lineAggression,tostring(promoted))
    log("LEARNING_STEER_ADAPT scope=CAR car=%s straight=%d reversals=%d rate=%.3f risk=%.3f scale=%.3f changed=%s",carKey,straightCount,w.steerReversals or 0,reversalRate,steeringRiskRate,c.steerScale,tostring(steerChanged))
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

function Learning.steeringScale(carId)
  local key=tostring(carId or "shared"):gsub("[^%w_%-]","_")
  local c=cars[key]
  if c and (c.steerConfidence or 0)>=20 then
    return clamp(global.steerScale*0.35+c.steerScale*0.65,0.65,1.10)
  end
  return clamp(global.steerScale,0.65,1.10)
end

function Learning.lineAggression(carId)
  local key=tostring(carId or "shared"):gsub("[^%w_%-]","_")
  local c=cars[key]
  if c and c.confidence>=12 then
    return clamp(global.lineAggression*0.65+c.lineAggression*0.35,0.0,1.0)
  end
  return clamp(global.lineAggression,0.0,1.0)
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
