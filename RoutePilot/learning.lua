-- Universal online driving learner.
-- No track IDs, fixed distance buckets or section boundaries: the policy is
-- updated continuously from normalized vehicle response on every road.
local Learning = {}
local MAGIC = "RP_UNIVERSAL_ONLINE_V2"
local global = {
  lateralG = 1.90, -- initial exploration target, m/s^2 normalized by vehicle mass
  confidence = 0, clean = 0, risks = 0,
  passFactor = 1.0, revision = 0
}
local cars = {}
local filePath, log = nil, function() end
local dirty, saveTimer, saveBusy = false, 0, false
local SAVE_INTERVAL = 2.0

local function clamp(v, lo, hi) return math.max(lo, math.min(hi, v)) end
local function finite(v)
  return type(v)=="number" and v==v and v~=math.huge and v~=-math.huge
end
local function number(v, fallback)
  return finite(v) and v or fallback
end
local function carModel(id)
  local key=tostring(id or "shared"):gsub("[^%w_%-]","_")
  if not cars[key] then
    cars[key]={ lateralG=global.lateralG, clean=0, risks=0, confidence=0,
      throttleTrim=1.0, attempts=0 }
  end
  return cars[key]
end

local function serialize()
  local out={MAGIC,string.format("G|%.5f|%d|%d|%d|%.4f",
    clamp(global.lateralG,1.2,3.8),global.clean,global.risks,
    global.revision,clamp(global.passFactor,1.0,1.75))}
  local keys={}
  for k in pairs(cars) do keys[#keys+1]=k end
  table.sort(keys)
  for _,k in ipairs(keys) do
    local c=cars[k]
    out[#out+1]=string.format("C|%s|%.5f|%d|%d|%.4f|%d",
      k,clamp(c.lateralG,1.2,3.8),c.clean,c.risks,
      clamp(c.throttleTrim,0.65,1.0),c.confidence)
  end
  return table.concat(out,"\n")
end

local function load()
  if not filePath or not io or type(io.load)~="function" then return end
  local ok,raw=pcall(io.load,filePath)
  if not ok or type(raw)~="string" then return end
  if raw:match("^([^\r\n]+)")~=MAGIC then
    log("LEARNING_STORE_NEW_POLICY old_data_preserved=true")
    return
  end
  local count=0
  for line in raw:gmatch("[^\r\n]+") do
    local g,clean,risks,revision,pass=line:match(
      "^G|([%d%.%-]+)|(%d+)|(%d+)|(%d+)|([%d%.%-]+)$")
    if g then
      global.lateralG=clamp(tonumber(g) or 1.90,1.2,3.8)
      global.clean,global.risks=tonumber(clean) or 0,tonumber(risks) or 0
      global.revision=tonumber(revision) or 0
      global.passFactor=clamp(tonumber(pass) or 1.0,1.0,1.75)
    else
      local key,grip,good,bad,trim,confidence=line:match(
        "^C|([^|]+)|([%d%.%-]+)|(%d+)|(%d+)|([%d%.%-]+)|(%d+)$")
      if key then
        cars[key]={lateralG=clamp(tonumber(grip) or global.lateralG,1.2,3.8),
          clean=tonumber(good) or 0,risks=tonumber(bad) or 0,
          throttleTrim=clamp(tonumber(trim) or 1.0,0.65,1.0),
          confidence=tonumber(confidence) or 0}
        count=count+1
      end
    end
  end
  log("LEARNING_UNIVERSAL_LOADED cars=%d lateral_g=%.3f revision=%d",
    count,global.lateralG,global.revision)
end

local function save()
  if not dirty or saveBusy or not filePath or not io or
      type(io.saveAsync)~="function" then return end
  local payload=serialize()
  dirty=false
  saveBusy=true
  local ok,err=pcall(io.saveAsync,filePath,payload,function(problem)
    saveBusy=false
    if problem then
      dirty=true
      log("LEARNING_SAVE_FAILED err=%s",tostring(problem))
    end
  end,true)
  if not ok then
    saveBusy=false
    dirty=true
    log("LEARNING_SAVE_START_FAILED err=%s",tostring(err))
  end
end

function Learning.setup(path, track, logger)
  filePath=path
  log=logger or function() end
  load()
  log("LEARNING_POLICY_READY scope=ALL_TRACKS_ALL_CARS mode=ONLINE")
end

function Learning.limit(track, carId, progress, base, p)
  base=clamp(number(base,18.0),7.5,26.0)
  local c=carModel(carId)
  -- Transfer only normalized lateral capability. Each car adapts around the
  -- shared prior; no donor car's raw grip or engine data is copied.
  local learnedG=global.lateralG
  if c.confidence>=20 then
    learnedG=learnedG*0.55+c.lateralG*0.45
  end
  -- A car-specific correction may trim the local cornering envelope by at
  -- most 12%; the shared model remains untouched for other vehicles.
  local limit=clamp(learnedG*9.81,base*0.88,26.0)
  if p then
    p.learningLateralLimit=limit
    p.learningRevision=global.revision
  end
  return limit
end

function Learning.observe(track, carId, progress, routeLength, curvature, p, dt)
  if not p then return end
  local speed=math.max(0,number(p.learningSpeed,0))
  local step=clamp(number(dt,0.016),0,0.05)
  local lateral=math.abs(number(p.lateralAccel,0))
  local slip=math.abs(number(p.slipAngle,0))
  local wheel=math.max(0,number(p.wheelSlip,0))
  local yaw=math.abs(number(p.measuredYawRate,number(p.yawRate,0)))
  local roadK=math.abs(number(curvature,0))
  local c=carModel(carId)

  -- Continuous state classification is geometry-based, not distance-based.
  local cornerLoad=speed*speed*roadK
  local isCorner=roadK>0.00035 and cornerLoad>0.8
  local stable=speed>12 and slip<0.24 and wheel<0.55 and yaw<3.2 and
    not p.offTrackRecovering and not p.projectionLost
  local severe=slip>0.42 or wheel>0.9 or yaw>4.5 or
    p.offTrackRecovering==true or p.projectionLost==true

  p.learningRisk=severe
  p.learningIsCorner=isCorner
  p.learningTargetG=global.lateralG

  -- A clean, loaded corner is evidence that the car can carry more speed.
  -- Small per-observation steps make the response visible within the same lap.
  if isCorner and stable and lateral>2.0 then
    c.promotionTimer=(c.promotionTimer or 0)+step
    if c.promotionTimer>=0.25 then
      c.promotionTimer=c.promotionTimer-0.25
      local measuredG=lateral/9.81
      local target=clamp(measuredG*1.08,1.2,3.8)
      if target>global.lateralG then
        local delta=math.min(0.003,(target-global.lateralG)*0.025)
        global.lateralG=clamp(global.lateralG+delta,1.2,3.8)
        c.lateralG=clamp(c.lateralG+delta*0.8,1.2,3.8)
        c.clean=c.clean+1
        global.clean=global.clean+1
        c.confidence=c.confidence+1
        global.revision=global.revision+1
        dirty=true
        p.learningEvent="PROMOTE"
        if global.revision%20==1 then
          log("LEARNING_LIVE_PROMOTION car=%s lateral_g=%.3f measured_g=%.3f revision=%d",
            tostring(carId),global.lateralG,measuredG,global.revision)
        end
      end
    end
  elseif severe then
    c.riskTimer=(c.riskTimer or 0)+step
    if c.riskTimer>=0.25 then
      c.riskTimer=c.riskTimer-0.25
      c.risks=c.risks+1
      global.risks=global.risks+1
      -- Failure changes only this car's local corner/traction response.
      if isCorner then
        c.lateralG=clamp(c.lateralG-0.008,1.2,3.8)
        c.confidence=c.confidence+1
      end
      if wheel>0.9 and slip>0.30 then
        c.throttleTrim=math.max(0.78,c.throttleTrim-0.01)
        p.learningEvent="TRACTION_CORRECTION"
      else
        p.learningEvent=isCorner and "LOCAL_CORNER_CORRECTION" or "RISK_RECORDED"
      end
      dirty=true
    end
  elseif stable then
    -- Recover local torque allowance after a stable interval; full throttle
    -- remains available on straights and when the wheels are hooked up.
    c.throttleTrim=math.min(1.0,c.throttleTrim+step*0.12)
  end

  local policyG=global.lateralG
  if c.confidence>=20 then policyG=policyG*0.55+c.lateralG*0.45 end
  p.learningLateralLimit=clamp(policyG*9.81,
    number(p.lateralAccelLimit,18.0)*0.88,26.0)
  p.learningThrottleTrim=c.throttleTrim
  p.learningRevision=global.revision
  p.learningProfileConfidence=c.confidence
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
function Learning.update(dt)
  saveTimer=saveTimer+math.max(0,number(dt,0))
  if saveTimer>=SAVE_INTERVAL then
    saveTimer=saveTimer-SAVE_INTERVAL
    save()
  end
end
function Learning.flush() save() end
return Learning
