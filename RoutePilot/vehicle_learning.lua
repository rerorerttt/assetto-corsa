-- RoutePilot/vehicle_learning.lua
-- Per-model persistent vehicle capability profiles in RoutePilot/CarSpecs.
-- Measurements are committed as soon as the existing stable-sample filters
-- accept them; no full-lap or lap-time improvement gate is required.
local VehicleLearning = {}

local VERSION = 3
local BAND_LIMITS = {8.0,16.0,26.0,38.0,52.0}
local BAND_CENTERS = {4.0,12.0,21.0,32.0,45.0,66.0}
local ACCEL_PRIOR = {5.0,4.2,3.5,2.8,2.1,1.45}
local fileCache = {}
local fileState = {}
local nextFlushAt = 0.0
local SAVE_INTERVAL = 0.75

local function clockNow()
  if type(os)=="table" and type(os.clock)=="function" then
    local ok,value=pcall(os.clock)
    if ok and finite(value) then return value end
  end
  return nil
end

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
  if clean=="" then return nil end
  if #clean<=56 then return clean end
  local hash=5381
  for i=1,#clean do hash=(hash*33+string.byte(clean,i))%2147483647 end
  return string.sub(clean,1,38).."_"..tostring(math.floor(hash))
end

local function makeLayout()
  local values={
    schema=VERSION,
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
  local value=storage and tonumber(storage[key]) or nil
  return finite(value) and value or fallback
end

local function appCarSpecsDirectory()
  if type(io)~="table" or type(io.available)~="function" or
      not io.available() then
    return nil,"IO_ACCESS_REQUIRED"
  end
  if type(io.createDir)~="function" or type(io.dirExists)~="function" or
      type(io.load)~="function" or type(io.save)~="function" then
    return nil,"CSP_FILE_API_UNAVAILABLE"
  end

  local appDirectory=nil
  if type(ac)=="table" and type(ac.getFolder)=="function" and
      type(ac.FolderID)=="table" and ac.FolderID.ScriptOrigin~=nil then
    local ok,path=pcall(ac.getFolder,ac.FolderID.ScriptOrigin)
    if ok and type(path)=="string" and path~="" then appDirectory=path end
  end
  if not appDirectory and type(ac)=="table" and
      type(ac.findFile)=="function" and type(io.getParentPath)=="function" then
    local ok,manifest=pcall(ac.findFile,"manifest.ini")
    if ok and type(manifest)=="string" and manifest~="" and
        manifest~="manifest.ini" then
      local parentOK,parent=pcall(io.getParentPath,manifest)
      if parentOK and type(parent)=="string" and parent~="" then
        appDirectory=parent
      end
    end
  end
  if not appDirectory then return nil,"APP_DIRECTORY_NOT_FOUND" end

  local directory=appDirectory.."/CarSpecs"
  local createdOK,created=pcall(io.createDir,directory)
  local existsOK,exists=pcall(io.dirExists,directory)
  if not (createdOK and created==true) and not (existsOK and exists==true) then
    return nil,"CARSPECS_DIRECTORY_CREATE_FAILED"
  end
  return directory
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

local function loadModelFile(identity)
  local directory,err=appCarSpecsDirectory()
  if not directory then return nil,nil,nil,err end
  local token=modelToken(identity)
  if not token then return nil,nil,nil,"INVALID_MODEL_ID" end
  local filename=directory.."/"..token..".ini"
  local cached=fileCache[filename]
  if not cached then
    local ok,data=pcall(io.load,filename,"")
    if not ok or type(data)~="string" then
      return nil,nil,nil,"CARSPECS_READ_FAILED"
    end
    cached=parseModelFile(data)
    fileCache[filename]=cached
  end
  if not fileState[filename] then
    fileState[filename]={data=cached,lastSaved=0.0,dirty=false}
  end
  return cached,filename,token
end

local function persistModelFile(fileData,filename)
  if not fileData or not filename then return false,"NO_FILE_TARGET" end
  local ok,result=pcall(io.save,filename,serializeModelFile(fileData),true)
  if not ok then return false,"CARSPECS_WRITE_EXCEPTION" end
  if result~=true then return false,"CARSPECS_WRITE_FAILED" end
  local state=fileState[filename] or {}
  state.data=fileData
  state.lastSaved=clockNow() or 0.0
  state.dirty=false
  fileState[filename]=state
  return true
end

function VehicleLearning.attach(p,car)
  local identity=p and p.modelId or invokeString(car,"id") or
    invokeString(car,"name")
  if not identity or identity=="" or identity=="unknown_vehicle" then
    return nil,false,"NO_MODEL_ID"
  end
  local fileData,filename,token,err=loadModelFile(identity)
  if not fileData then return nil,false,err end

  local storage=fileData.sections.VEHICLE
  if type(storage)~="table" or read(storage,"schema",0)~=VERSION then
    storage=makeLayout()
    fileData.sections.VEHICLE=storage
  else
    local defaults=makeLayout()
    for key,value in pairs(defaults) do
      if not finite(tonumber(storage[key])) then storage[key]=value end
    end
  end

  p.learningStore=storage
  p.learningFileData=fileData
  p.learningFilePath=filename
  p.learningModelKey=tostring(identity)
  p.learningFileToken=token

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
  if brakeSamples>=2 and brake>=3.5 and brake<=20.0 then
    p.brakeAccelEstimate=brake
    p.brakeLearningSamples=brakeSamples
    p.brakeConfidence=math.min(1.0,brakeSamples/5.0)
    loaded=true
  end

  local steerSamples=math.max(0,read(storage,"steer_n",0))
  local steer=read(storage,"steer",0)
  if steerSamples>=3 and steer>=0.035 and steer<=0.65 then
    p.steerCurvaturePrior=steer
    p.steerCurvaturePerInput=steer
    p.steerResponseSamples=steerSamples
    p.steerResponseConfidence=math.min(1.0,steerSamples/60.0)
    p.steerResponsePersisted=steer
    loaded=true
  end

  local steerRateSamples=math.max(0,read(storage,"steer_rate_n",0))
  local steerRate=read(storage,"steer_rate",4.5)
  if steerRateSamples>=1 and steerRate>=4.5 and steerRate<=12.0 then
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

  local created,createError=persistModelFile(fileData,filename)
  if not created then return nil,false,createError end
  return token,loaded
end

function VehicleLearning.saveMany(p,values)
  local storage=p and p.learningStore
  if type(storage)~="table" or type(values)~="table" or
      type(p.learningFileData)~="table" or not p.learningFilePath then
    return false,"NO_PROFILE"
  end
  local backup={}
  local changed=false
  for key,value in pairs(values) do
    if type(key)~="string" or not finite(value) then
      return false,"INVALID_PROFILE_VALUE"
    end
    backup[key]=storage[key]
    local isSampleCount=string.match(key,"_n$")~=nil or
      string.match(key,"^accel_n_%d+$")~=nil
    if isSampleCount then
      local stored=math.max(0,read(storage,key,0))
      if value<=stored then value=stored+1 end
      values[key]=value
    end
    if not finite(storage[key]) or math.abs(storage[key]-value)>=0.000001 then
      storage[key]=value
      changed=true
    end
  end
  if not changed then return true end
  local filename=p.learningFilePath
  local state=fileState[filename] or {
    data=p.learningFileData,lastSaved=0.0,dirty=false
  }
  state.data=p.learningFileData
  state.dirty=true
  fileState[filename]=state
  local now=clockNow()
  if not now or now-state.lastSaved>=SAVE_INTERVAL then
    local saved,err=persistModelFile(p.learningFileData,filename)
    if not saved then
      for key,value in pairs(backup) do storage[key]=value end
      state.dirty=false
      return false,err
    end
  end
  return true
end

function VehicleLearning.flushPending()
  local now=clockNow()
  if not now or now<nextFlushAt then return 0 end
  nextFlushAt=now+0.10
  local failures=0
  for filename,state in pairs(fileState) do
    if state.dirty and now-state.lastSaved>=SAVE_INTERVAL then
      local saved=persistModelFile(state.data,filename)
      if not saved then failures=failures+1 end
    end
  end
  return failures
end

function VehicleLearning.save(p,key,value)
  return VehicleLearning.saveMany(p,{[key]=value})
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
    values[i]=samples>=5 and finite(measured) and measured>=0.25 and
      measured<=14.0 and measured or ACCEL_PRIOR[i]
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
