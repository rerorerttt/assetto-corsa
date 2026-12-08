-- Shared best-stable performance profiles, keyed by vehicle model and route.
-- A profile is promoted only after a faster full, stable run has been completed.
local VehicleLearning = {}

local VERSION = 5
local BAND_LIMITS = {8.0,16.0,26.0,38.0,52.0}
local BAND_CENTERS = {4.0,12.0,21.0,32.0,45.0,66.0}
local ACCEL_PRIOR = {5.0,4.2,3.5,2.8,2.1,1.45}

local function finite(value)
  return type(value)=="number" and value==value and
    value~=math.huge and value~=-math.huge
end

local function number(value,fallback)
  return finite(value) and value or fallback
end

local function invokeString(car,key)
  if not car then return nil end
  local value=car[key]
  if type(value)=="function" then
    local ok,result=pcall(value,car)
    if ok and type(result)=="string" and result~="" then return result end
  elseif type(value)=="string" and value~="" then
    return value
  end
  return nil
end

local function sanitize(value)
  return string.gsub(string.lower(tostring(value or "")),"[^%w_%-]","_")
end

local function makeLayout()
  local values={
    schema=VERSION,
    best_lap_time=0,best_lap_distance=0,best_lap_pace=0,best_lap_count=0,
    brake=0,brake_n=0,
    steer=0,steer_n=0,
    steer_rate=4.5,steer_rate_n=0,
    grip=0,grip_n=0,
    wheelspin_start=0,wheelspin_n=0
  }
  for i=1,6 do
    values["accel_"..i]=0
    values["accel_n_"..i]=0
  end
  return values
end

local function read(storage,key,fallback)
  local ok,value=pcall(function() return storage[key] end)
  if not ok then return fallback end
  value=tonumber(value)
  return finite(value) and value or fallback
end

local function write(storage,key,value)
  if not storage or not finite(value) then return false end
  return pcall(function() storage[key]=value end)
end

local function modelToken(identity)
  local clean=sanitize(identity)
  if #clean<=38 then return clean end
  local hash=5381
  for i=1,#clean do
    hash=(hash*33+string.byte(clean,i))%2147483647
  end
  return string.sub(clean,1,24).."_"..tostring(math.floor(hash))
end

function VehicleLearning.attach(p,car,trackKey)
  if type(ac)~="table" or type(ac.storage)~="function" then
    return nil,false,"NO_CSP_STORAGE"
  end
  local identity=p.modelId or invokeString(car,"id") or invokeString(car,"name")
  if not identity or identity=="" or identity=="unknown_vehicle" then
    return nil,false,"NO_MODEL_ID"
  end
  local drive=math.floor(number(p.tractionType,
    number(car and car.tractionType,-1)))
  local token=modelToken(identity).."_d"..drive.."_t"..sanitize(trackKey or "route")
  token=string.sub(token,1,72)
  local layout=makeLayout()
  local ok,storage=pcall(ac.storage,layout,"RP_BEST_RACECRAFT_"..token)
  if not ok or not storage then return nil,false,"STORAGE_ATTACH_FAILED" end

  -- Profiles made by earlier experimental learners are intentionally not
  -- promoted: the new schema stores only validated best stable runs.
  if read(storage,"schema",0)~=VERSION then
    for key,value in pairs(layout) do
      pcall(function() storage[key]=value end)
    end
  end

  p.learningStore=storage
  p.learningProfileKey=token
  p.learningModelKey=tostring(identity)
  p.bestStableLapTime=read(storage,"best_lap_time",0)
  p.bestStableDistance=read(storage,"best_lap_distance",0)
  p.bestStablePace=read(storage,"best_lap_pace",0)
  p.bestStableLapCount=math.max(0,read(storage,"best_lap_count",0))

  p.accelBands=p.accelBands or {}
  p.accelBandSamples=p.accelBandSamples or {}
  local loaded=false
  for i=1,6 do
    local samples=math.max(0,read(storage,"accel_n_"..i,0))
    local value=read(storage,"accel_"..i,0)
    if samples>=5 and value>=0.25 and value<=14.0 then
      p.accelBands[i]=value
      p.accelBandSamples[i]=samples
      loaded=true
    end
  end

  local brakeSamples=math.max(0,read(storage,"brake_n",0))
  local brake=read(storage,"brake",0)
  if brakeSamples>=5 and brake>=5.0 and brake<=20.0 then
    p.brakeAccelEstimate=brake
    p.brakeLearningSamples=brakeSamples
    p.brakeConfidence=math.min(1.0,brakeSamples/8.0)
    loaded=true
  end

  local steerSamples=math.max(0,read(storage,"steer_n",0))
  local steer=read(storage,"steer",0)
  if steerSamples>=30 and steer>=0.035 and steer<=0.65 then
    -- A committed profile already passed a stable best-lap gate. Apply its
    -- steering response exactly; blending with defaults makes identical cars
    -- start with different controller settings across sessions.
    p.steerCurvaturePrior=steer
    p.steerCurvaturePerInput=steer
    p.steerResponseSamples=steerSamples
    p.steerResponseConfidence=math.min(1.0,steerSamples/60.0)
    p.steerResponsePersisted=steer
    loaded=true
  end

  local steerRateSamples=math.max(0,read(storage,"steer_rate_n",0))
  local steerRate=read(storage,"steer_rate",4.5)
  if steerRateSamples>=1 and steerRate>=4.5 and steerRate<=8.5 then
    p.steerRateCapability=steerRate
    p.steerRateLearningSamples=steerRateSamples
    p.steerRatePersisted=steerRate
    loaded=true
  end

  local gripSamples=math.max(0,read(storage,"grip_n",0))
  local grip=read(storage,"grip",0)
  if gripSamples>=8 and grip>=7.5 and grip<=20.0 then
    p.lateralAccelLimit=grip
    p.lateralGripSamples=gripSamples
    p.lateralGripPersisted=grip
    loaded=true
  end

  local wheelspinSamples=math.max(0,read(storage,"wheelspin_n",0))
  local wheelspin=read(storage,"wheelspin_start",0)
  if wheelspinSamples>=1 and wheelspin>=0.15 and wheelspin<=0.55 then
    p.wheelspinSlipStart=wheelspin
    p.wheelspinSlipPersisted=wheelspin
    p.wheelspinLearningSamples=wheelspinSamples
    loaded=true
  end

  return token,loaded
end

function VehicleLearning.capture(p)
  if not p then return nil end
  local snapshot={
    accelBands={},accelBandSamples={},
    brake=number(p.brakeAccelEstimate,0),
    brake_n=math.max(0,number(p.brakeLearningSamples,0)),
    steer=number(p.steerCurvaturePerInput,0),
    steer_n=math.max(0,number(p.steerResponseSamples,0)),
    steer_rate=number(p.steerRateCapability,4.5),
    steer_rate_n=math.max(0,number(p.steerRateLearningSamples,0)),
    grip=number(p.lateralAccelLimit,0),
    grip_n=math.max(0,number(p.lateralGripSamples,0)),
    wheelspin_start=number(p.wheelspinSlipStart,0),
    wheelspin_n=math.max(0,number(p.wheelspinLearningSamples,0))
  }
  for i=1,6 do
    snapshot.accelBands[i]=number(p.accelBands and p.accelBands[i],0)
    snapshot.accelBandSamples[i]=math.max(0,
      number(p.accelBandSamples and p.accelBandSamples[i],0))
  end
  return snapshot
end

function VehicleLearning.apply(p,snapshot)
  if not p or type(snapshot)~="table" then return false end
  p.accelBands=p.accelBands or {}
  p.accelBandSamples=p.accelBandSamples or {}
  for i=1,6 do
    p.accelBands[i]=number(snapshot.accelBands and snapshot.accelBands[i],0)
    p.accelBandSamples[i]=math.max(0,
      number(snapshot.accelBandSamples and snapshot.accelBandSamples[i],0))
  end
  if snapshot.brake>=5.0 and snapshot.brake<=20.0 then
    p.brakeAccelEstimate=snapshot.brake
    p.brakeLearningSamples=snapshot.brake_n
    p.brakeConfidence=math.min(1.0,snapshot.brake_n/8.0)
  end
  if snapshot.steer>=0.035 and snapshot.steer<=0.65 then
    p.steerCurvaturePrior=snapshot.steer
    p.steerCurvaturePerInput=snapshot.steer
    p.steerResponseSamples=snapshot.steer_n
    p.steerResponseConfidence=math.min(1.0,snapshot.steer_n/60.0)
    p.steerResponsePersisted=snapshot.steer
  end
  if snapshot.steer_rate>=4.5 and snapshot.steer_rate<=8.5 then
    p.steerRateCapability=snapshot.steer_rate
    p.steerRateLearningSamples=snapshot.steer_rate_n
    p.steerRatePersisted=snapshot.steer_rate
  end
  if snapshot.grip>=7.5 and snapshot.grip<=20.0 then
    p.lateralAccelLimit=snapshot.grip
    p.lateralGripSamples=snapshot.grip_n
    p.lateralGripPersisted=snapshot.grip
  end
  if snapshot.wheelspin_start>=0.15 and snapshot.wheelspin_start<=0.55 then
    p.wheelspinSlipStart=snapshot.wheelspin_start
    p.wheelspinSlipPersisted=snapshot.wheelspin_start
    p.wheelspinLearningSamples=snapshot.wheelspin_n
  end
  p.raceSpeedProfile=nil
  p.raceSpeedProfilePlan=nil
  p.raceSpeedProfileGrip=nil
  p.raceSpeedProfileBrake=nil
  return true
end

-- Commit is the only persistent write path. The caller must first qualify a
-- completed run as stable; this function then enforces a strict improvement.
function VehicleLearning.commitBest(p,snapshot,lapTime,distance,previousBestPace)
  local storage=p and p.learningStore
  if not storage or type(snapshot)~="table" then return false,"NO_PROFILE" end
  lapTime=number(lapTime,0)
  distance=number(distance,0)
  if lapTime<5.0 or distance<50.0 then return false,"INVALID_RUN" end
  local pace=lapTime/distance
  if not finite(pace) or pace<=0 then return false,"INVALID_PACE" end
  local storedBest=read(storage,"best_lap_pace",0)
  local best=math.max(storedBest,number(previousBestPace,0))
  if best>0 and pace>=best*0.9985 then return false,"NOT_BETTER" end

  -- A clean lap is not enough by itself: the important physical channels
  -- must contain repeated valid measurements rather than just starting priors.
  local accelBandsLearned=0
  for i=1,6 do
    local value=number(snapshot.accelBands and snapshot.accelBands[i],0)
    local samples=number(snapshot.accelBandSamples and snapshot.accelBandSamples[i],0)
    if samples>=5 and value>=0.25 and value<=14.0 then
      accelBandsLearned=accelBandsLearned+1
    end
  end
  if number(snapshot.brake_n,0)<2 then return false,"BRAKE_NOT_LEARNED" end
  if number(snapshot.steer_n,0)<30 then return false,"STEER_NOT_LEARNED" end
  if number(snapshot.grip_n,0)<8 then return false,"GRIP_NOT_LEARNED" end
  if accelBandsLearned<2 then return false,"ACCEL_NOT_LEARNED" end
  if not (snapshot.brake>=5.0 and snapshot.brake<=20.0) then
    return false,"INVALID_BRAKE"
  end
  if not (snapshot.steer>=0.035 and snapshot.steer<=0.65) then
    return false,"INVALID_STEER"
  end
  if not (snapshot.grip>=7.5 and snapshot.grip<=20.0) then
    return false,"INVALID_GRIP"
  end
  if not (snapshot.steer_rate>=4.5 and snapshot.steer_rate<=8.5) then
    return false,"INVALID_STEER_RATE"
  end
  if not (snapshot.wheelspin_start>=0.15 and snapshot.wheelspin_start<=0.55) then
    return false,"INVALID_WHEELSPIN_LIMIT"
  end

  local writes={
    brake=snapshot.brake,brake_n=snapshot.brake_n,
    steer=snapshot.steer,steer_n=snapshot.steer_n,
    steer_rate=snapshot.steer_rate,steer_rate_n=snapshot.steer_rate_n,
    grip=snapshot.grip,grip_n=snapshot.grip_n,
    wheelspin_start=snapshot.wheelspin_start,
    wheelspin_n=snapshot.wheelspin_n
  }
  for i=1,6 do
    writes["accel_"..i]=number(snapshot.accelBands[i],0)
    writes["accel_n_"..i]=number(snapshot.accelBandSamples[i],0)
  end

  -- Stage the capability fields first; keep old values so a failed setter
  -- cannot leave a mixed profile paired with the previous best lap time.
  local backup={}
  for key in pairs(writes) do backup[key]=read(storage,key,0) end
  local written={}
  for key,value in pairs(writes) do
    if not write(storage,key,value) then
      for rollbackKey in pairs(written) do write(storage,rollbackKey,backup[rollbackKey]) end
      return false,"STORAGE_WRITE_FAILED"
    end
    written[key]=true
  end

  local count=math.max(0,read(storage,"best_lap_count",0))+1
  local metadata={
    best_lap_time=lapTime,
    best_lap_distance=distance,
    best_lap_count=count
  }
  local metadataBackup={}
  for key in pairs(metadata) do metadataBackup[key]=read(storage,key,0) end
  for key,value in pairs(metadata) do
    if not write(storage,key,value) then
      for rollbackKey in pairs(written) do write(storage,rollbackKey,backup[rollbackKey]) end
      for rollbackKey,oldValue in pairs(metadataBackup) do write(storage,rollbackKey,oldValue) end
      return false,"STORAGE_WRITE_FAILED"
    end
  end

  -- The pace is the commit marker and is written last. A profile is never
  -- advertised as the new best until all its data have been staged.
  if not write(storage,"best_lap_pace",pace) then
    for rollbackKey in pairs(written) do write(storage,rollbackKey,backup[rollbackKey]) end
    for rollbackKey,oldValue in pairs(metadataBackup) do write(storage,rollbackKey,oldValue) end
    return false,"STORAGE_WRITE_FAILED"
  end

  p.bestStableLapTime=lapTime
  p.bestStableDistance=distance
  p.bestStablePace=pace
  p.bestStableLapCount=count
  return true,best,pace,count
end

function VehicleLearning.speedBand(speed)
  speed=math.max(0,number(speed,0))
  for i,limit in ipairs(BAND_LIMITS) do
    if speed<limit then return i end
  end
  return 6
end

function VehicleLearning.accelerationFor(p,speed)
  local bands=p and p.accelBands or nil
  if not bands then
    return speed>52.0 and 1.45 or (speed>38.0 and 2.1 or
      (speed>26.0 and 2.8 or (speed>16.0 and 3.5 or
      (speed>8.0 and 4.2 or 5.0))))
  end

  local target=math.max(0,number(speed,0))
  local samplesByBand=p and p.accelBandSamples or {}
  local values={}
  for i=1,6 do
    local measured=bands[i]
    local samples=math.max(0,number(samplesByBand[i],0))
    values[i]=samples>=5 and finite(measured) and
      measured>=0.25 and measured<=14.0 and measured or ACCEL_PRIOR[i]
  end
  if target<=BAND_CENTERS[1] then return values[1] end
  if target>=BAND_CENTERS[6] then return values[6] end
  for i=1,5 do
    if target>=BAND_CENTERS[i] and target<=BAND_CENTERS[i+1] then
      local t=(target-BAND_CENTERS[i])/
        (BAND_CENTERS[i+1]-BAND_CENTERS[i])
      return values[i]+(values[i+1]-values[i])*t
    end
  end
  return values[6]
end

return VehicleLearning
