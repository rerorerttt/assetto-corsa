-- RoutePilot/vehicle_learning.lua
-- Persistent best-stable vehicle profiles: one CarSpecs INI per model,
-- with an independent best profile section for each route.
local VehicleLearning = {}

local VERSION = 6
local BAND_LIMITS = {8.0,16.0,26.0,38.0,52.0}
local BAND_CENTERS = {4.0,12.0,21.0,32.0,45.0,66.0}
local ACCEL_PRIOR = {5.0,4.2,3.5,2.8,2.1,1.45}
local fileCache = {}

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
local function modelToken(identity)
  local clean=sanitize(identity)
  if #clean<=48 then return clean end
  local hash=5381
  for i=1,#clean do hash=(hash*33+string.byte(clean,i))%2147483647 end
  return string.sub(clean,1,32).."_"..tostring(math.floor(hash))
end

local function makeLayout()
  local values={
    schema=VERSION,
    best_lap_time=0,best_lap_distance=0,best_lap_pace=0,best_lap_count=0,
    brake=0,brake_n=0,steer=0,steer_n=0,
    steer_rate=4.5,steer_rate_n=0,grip=0,grip_n=0,
    wheelspin_start=0,wheelspin_n=0
  }
  for i=1,6 do
    values["accel_"..i]=0
    values["accel_n_"..i]=0
  end
  return values
end
local function read(storage,key,fallback)
  local value=storage and tonumber(storage[key]) or nil
  return finite(value) and value or fallback
end
local function write(storage,key,value)
  if type(storage)~="table" or not finite(value) then return false end
  storage[key]=value
  return true
end

local function parseModelFile(data)
  local result={sections={}}
  local current=nil
  for line in string.gmatch((data or "").."\n","([^\r\n]*)\n") do
    local section=string.match(line,"^%s*%[([^%]]+)%]%s*$")
    if section then
      current=section
      result.sections[current]=result.sections[current] or {}
    elseif current then
      local key,value=string.match(line,"^%s*([%w_]+)%s*=%s*([^;]+)")
      if key then
        local parsed=tonumber(string.match(value,"^%s*([%+%-%.%deE]+)"))
        if finite(parsed) then result.sections[current][key]=parsed end
      end
    end
  end
  return result
end

local function serializeModelFile(fileData)
  local sectionNames={}
  for name in pairs(fileData.sections) do sectionNames[#sectionNames+1]=name end
  table.sort(sectionNames)
  local out={"[CAR_SPECS]","format="..VERSION}
  for _,name in ipairs(sectionNames) do
    out[#out+1]=""
    out[#out+1]="["..name.."]"
    local values=fileData.sections[name]
    local keys={}
    for key in pairs(values) do keys[#keys+1]=key end
    table.sort(keys)
    for _,key in ipairs(keys) do
      local value=values[key]
      if finite(value) then
        out[#out+1]=key.."="..string.format("%.9g",value)
      end
    end
  end
  return table.concat(out,"\n").."\n"
end

local function appCarSpecsDirectory()
  if type(io)~="table" or type(io.available)~="function" or
      not io.available() then
    return nil,"IO_ACCESS_REQUIRED"
  end
  if type(ac)~="table" or type(ac.findFile)~="function" or
      type(io.getParentPath)~="function" or type(io.createDir)~="function" or
      type(io.load)~="function" or type(io.save)~="function" then
    return nil,"CSP_FILE_API_UNAVAILABLE"
  end
  local manifest=ac.findFile("manifest.ini")
  if type(manifest)~="string" or manifest=="" or manifest=="manifest.ini" then
    return nil,"APP_MANIFEST_PATH_NOT_FOUND"
  end
  local appDirectory=io.getParentPath(manifest)
  if type(appDirectory)~="string" or appDirectory=="" then
    return nil,"APP_DIRECTORY_NOT_FOUND"
  end
  local directory=appDirectory.."/CarSpecs"
  if not io.createDir(directory) and
      (type(io.dirExists)~="function" or not io.dirExists(directory)) then
    return nil,"CARSPECS_DIRECTORY_CREATE_FAILED"
  end
  return directory
end

local function loadModelFile(identity)
  local directory,err=appCarSpecsDirectory()
  if not directory then return nil,nil,err end
  local filename=directory.."/"..modelToken(identity)..".ini"
  local cached=fileCache[filename]
  if not cached then
    local ok,data=pcall(io.load,filename,"")
    if not ok or type(data)~="string" then return nil,nil,"CARSPECS_READ_FAILED" end
    cached=parseModelFile(data)
    fileCache[filename]=cached
  end
  return cached,filename
end

local function persistModelFile(fileData,filename)
  if not fileData or not filename then return false end
  local ok,result=pcall(io.save,filename,serializeModelFile(fileData),true)
  return ok and result==true
end

function VehicleLearning.attach(p,car,trackKey)
  local identity=p.modelId or invokeString(car,"id") or invokeString(car,"name")
  if not identity or identity=="" or identity=="unknown_vehicle" then
    return nil,false,"NO_MODEL_ID"
  end
  local fileData,filename,err=loadModelFile(identity)
  if not fileData then return nil,false,err end

  local trackToken=sanitize(trackKey or "route")
  local sectionName="TRACK_"..trackToken
  local storage=fileData.sections[sectionName]
  if type(storage)~="table" or read(storage,"schema",0)~=VERSION then
    storage=makeLayout()
    fileData.sections[sectionName]=storage
  else
    local defaults=makeLayout()
    for key,value in pairs(defaults) do
      if not finite(tonumber(storage[key])) then storage[key]=value end
    end
  end

  local token=modelToken(identity).."_t"..trackToken
  p.learningStore=storage
  p.learningFileData=fileData
  p.learningFilePath=filename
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
      p.accelBands[i]=value;p.accelBandSamples[i]=samples;loaded=true
    end
  end
  local brakeSamples=math.max(0,read(storage,"brake_n",0))
  local brake=read(storage,"brake",0)
  if brakeSamples>=5 and brake>=5.0 and brake<=20.0 then
    p.brakeAccelEstimate=brake;p.brakeLearningSamples=brakeSamples
    p.brakeConfidence=math.min(1.0,brakeSamples/8.0);loaded=true
  end
  local steerSamples=math.max(0,read(storage,"steer_n",0))
  local steer=read(storage,"steer",0)
  if steerSamples>=30 and steer>=0.035 and steer<=0.65 then
    p.steerCurvaturePrior=steer;p.steerCurvaturePerInput=steer
    p.steerResponseSamples=steerSamples
    p.steerResponseConfidence=math.min(1.0,steerSamples/60.0)
    p.steerResponsePersisted=steer;loaded=true
  end
  local steerRateSamples=math.max(0,read(storage,"steer_rate_n",0))
  local steerRate=read(storage,"steer_rate",4.5)
  if steerRateSamples>=1 and steerRate>=4.5 and steerRate<=8.5 then
    p.steerRateCapability=steerRate;p.steerRateLearningSamples=steerRateSamples
    p.steerRatePersisted=steerRate;loaded=true
  end
  local gripSamples=math.max(0,read(storage,"grip_n",0))
  local grip=read(storage,"grip",0)
  if gripSamples>=8 and grip>=7.5 and grip<=20.0 then
    p.lateralAccelLimit=grip;p.lateralGripSamples=gripSamples
    p.lateralGripPersisted=grip;loaded=true
  end
  local wheelspinSamples=math.max(0,read(storage,"wheelspin_n",0))
  local wheelspin=read(storage,"wheelspin_start",0)
  if wheelspinSamples>=1 and wheelspin>=0.15 and wheelspin<=0.55 then
    p.wheelspinSlipStart=wheelspin;p.wheelspinSlipPersisted=wheelspin
    p.wheelspinLearningSamples=wheelspinSamples;loaded=true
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
    snapshot.accelBandSamples[i]=math.max(0,number(p.accelBandSamples and p.accelBandSamples[i],0))
  end
  return snapshot
end

function VehicleLearning.apply(p,snapshot)
  if not p or type(snapshot)~="table" then return false end
  p.accelBands=p.accelBands or {};p.accelBandSamples=p.accelBandSamples or {}
  for i=1,6 do
    p.accelBands[i]=number(snapshot.accelBands and snapshot.accelBands[i],0)
    p.accelBandSamples[i]=math.max(0,number(snapshot.accelBandSamples and snapshot.accelBandSamples[i],0))
  end
  if snapshot.brake>=5.0 and snapshot.brake<=20.0 then
    p.brakeAccelEstimate=snapshot.brake;p.brakeLearningSamples=snapshot.brake_n
    p.brakeConfidence=math.min(1.0,snapshot.brake_n/8.0)
  end
  if snapshot.steer>=0.035 and snapshot.steer<=0.65 then
    p.steerCurvaturePrior=snapshot.steer;p.steerCurvaturePerInput=snapshot.steer
    p.steerResponseSamples=snapshot.steer_n
    p.steerResponseConfidence=math.min(1.0,snapshot.steer_n/60.0)
    p.steerResponsePersisted=snapshot.steer
  end
  if snapshot.steer_rate>=4.5 and snapshot.steer_rate<=8.5 then
    p.steerRateCapability=snapshot.steer_rate;p.steerRateLearningSamples=snapshot.steer_rate_n
    p.steerRatePersisted=snapshot.steer_rate
  end
  if snapshot.grip>=7.5 and snapshot.grip<=20.0 then
    p.lateralAccelLimit=snapshot.grip;p.lateralGripSamples=snapshot.grip_n
    p.lateralGripPersisted=snapshot.grip
  end
  if snapshot.wheelspin_start>=0.15 and snapshot.wheelspin_start<=0.55 then
    p.wheelspinSlipStart=snapshot.wheelspin_start;p.wheelspinSlipPersisted=snapshot.wheelspin_start
    p.wheelspinLearningSamples=snapshot.wheelspin_n
  end
  p.raceSpeedProfile=nil;p.raceSpeedProfilePlan=nil
  p.raceSpeedProfileGrip=nil;p.raceSpeedProfileBrake=nil
  return true
end

function VehicleLearning.commitBest(p,snapshot,lapTime,distance,previousBestPace)
  local storage=p and p.learningStore
  if type(storage)~="table" or type(p.learningFileData)~="table" or
      not p.learningFilePath or type(snapshot)~="table" then
    return false,"NO_PROFILE"
  end
  lapTime=number(lapTime,0);distance=number(distance,0)
  if lapTime<5.0 or distance<50.0 then return false,"INVALID_RUN" end
  local pace=lapTime/distance
  if not finite(pace) or pace<=0 then return false,"INVALID_PACE" end
  local storedBest=read(storage,"best_lap_pace",0)
  local best=math.max(storedBest,number(previousBestPace,0))
  if best>0 and pace>=best*0.9985 then return false,"NOT_BETTER" end

  local accelBandsLearned=0
  for i=1,6 do
    local value=number(snapshot.accelBands and snapshot.accelBands[i],0)
    local samples=number(snapshot.accelBandSamples and snapshot.accelBandSamples[i],0)
    if samples>=5 and value>=0.25 and value<=14.0 then accelBandsLearned=accelBandsLearned+1 end
  end
  if number(snapshot.brake_n,0)<2 then return false,"BRAKE_NOT_LEARNED" end
  if number(snapshot.steer_n,0)<30 then return false,"STEER_NOT_LEARNED" end
  if number(snapshot.grip_n,0)<8 then return false,"GRIP_NOT_LEARNED" end
  if accelBandsLearned<2 then return false,"ACCEL_NOT_LEARNED" end
  if not (snapshot.brake>=5.0 and snapshot.brake<=20.0) then return false,"INVALID_BRAKE" end
  if not (snapshot.steer>=0.035 and snapshot.steer<=0.65) then return false,"INVALID_STEER" end
  if not (snapshot.grip>=7.5 and snapshot.grip<=20.0) then return false,"INVALID_GRIP" end
  if not (snapshot.steer_rate>=4.5 and snapshot.steer_rate<=8.5) then return false,"INVALID_STEER_RATE" end
  if not (snapshot.wheelspin_start>=0.15 and snapshot.wheelspin_start<=0.55) then return false,"INVALID_WHEELSPIN_LIMIT" end

  local writes={
    brake=snapshot.brake,brake_n=snapshot.brake_n,
    steer=snapshot.steer,steer_n=snapshot.steer_n,
    steer_rate=snapshot.steer_rate,steer_rate_n=snapshot.steer_rate_n,
    grip=snapshot.grip,grip_n=snapshot.grip_n,
    wheelspin_start=snapshot.wheelspin_start,wheelspin_n=snapshot.wheelspin_n
  }
  for i=1,6 do
    writes["accel_"..i]=number(snapshot.accelBands[i],0)
    writes["accel_n_"..i]=number(snapshot.accelBandSamples[i],0)
  end
  local backup={}
  for key in pairs(writes) do backup[key]=read(storage,key,0) end
  local metadata={
    schema=VERSION,best_lap_time=lapTime,best_lap_distance=distance,
    best_lap_count=math.max(0,read(storage,"best_lap_count",0))+1
  }
  local metadataBackup={}
  for key in pairs(metadata) do metadataBackup[key]=read(storage,key,0) end
  for key,value in pairs(writes) do write(storage,key,value) end
  for key,value in pairs(metadata) do write(storage,key,value) end
  write(storage,"best_lap_pace",pace)

  if not persistModelFile(p.learningFileData,p.learningFilePath) then
    for key,value in pairs(backup) do storage[key]=value end
    for key,value in pairs(metadataBackup) do storage[key]=value end
    storage.best_lap_pace=best
    return false,"CARSPECS_WRITE_FAILED"
  end

  p.bestStableLapTime=lapTime;p.bestStableDistance=distance
  p.bestStablePace=pace;p.bestStableLapCount=metadata.best_lap_count
  return true,best,pace,metadata.best_lap_count
end

function VehicleLearning.speedBand(speed)
  speed=math.max(0,number(speed,0))
  for i,limit in ipairs(BAND_LIMITS) do if speed<limit then return i end end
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
    values[i]=samples>=5 and finite(measured) and measured>=0.25 and measured<=14.0 and measured or ACCEL_PRIOR[i]
  end
  if target<=BAND_CENTERS[1] then return values[1] end
  if target>=BAND_CENTERS[6] then return values[6] end
  for i=1,5 do
    if target>=BAND_CENTERS[i] and target<=BAND_CENTERS[i+1] then
      local t=(target-BAND_CENTERS[i])/(BAND_CENTERS[i+1]-BAND_CENTERS[i])
      return values[i]+(values[i+1]-values[i])*t
    end
  end
  return values[6]
end

return VehicleLearning
