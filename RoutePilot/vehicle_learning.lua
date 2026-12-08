-- Per-vehicle performance-envelope learning for RoutePilot.
-- Learns usable longitudinal, braking, lateral and steering capabilities
-- from real control/physics samples; persists the profile through CSP Storage.
local VehicleLearning = {}

local VERSION = 2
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
  local ok,value=pcall(function() return storage[key] end)
  if not ok then return fallback end
  value=tonumber(value)
  return finite(value) and value or fallback
end

function VehicleLearning.attach(p,car)
  if type(ac)~="table" or type(ac.storage)~="function" then
    return nil,false
  end
  local identity=p.modelId or invokeString(car,"name") or "unknown_vehicle"
  local drive=math.floor(number(p.tractionType,-1))
  local mass=number(p.vehicleMass,1200)
  if mass<100 then mass=1200 end
  local massClass=math.floor(mass/250.0+0.5)
  local token=string.lower(tostring(identity).."_d"..drive.."_m"..massClass)
  token=string.gsub(token,"[^%w_%-]","_")
  token=string.sub(token,1,72)
  local layout=makeLayout()
  local ok,storage=pcall(ac.storage,layout,"RP_RACECRAFT_"..token)
  if not ok or not storage then return nil,false end

  -- Earlier experimental profiles were passive/under-trained. Do not treat
  -- their values as measured capabilities: schema 2 starts a clean profile.
  if read(storage,"schema",0)~=VERSION then
    for key,value in pairs(layout) do
      pcall(function() storage[key]=value end)
    end
  end

  p.learningStore=storage
  p.accelBands=p.accelBands or {}
  p.accelBandSamples=p.accelBandSamples or {}
  local loaded=false
  for i=1,6 do
    local samples=math.max(0,read(storage,"accel_n_"..i,0))
    local value=read(storage,"accel_"..i,0)
    if samples>0 and value>=0.25 and value<=14.0 then
      p.accelBands[i]=value
      p.accelBandSamples[i]=samples
      loaded=true
    end
  end

  local brakeSamples=math.max(0,read(storage,"brake_n",0))
  local brake=read(storage,"brake",0)
  if brakeSamples>0 and brake>=3.5 and brake<=20.0 then
    p.brakeAccelEstimate=brake
    p.brakeLearningSamples=brakeSamples
    p.brakeConfidence=math.min(1.0,brakeSamples/5.0)
    loaded=true
  end

  local steerSamples=math.max(0,read(storage,"steer_n",0))
  local steer=read(storage,"steer",0)
  if steerSamples>=3 and steer>=0.035 and steer<=0.65 then
    p.steerCurvaturePerInput=steer
    p.steerResponseSamples=steerSamples
    p.steerResponseConfidence=math.min(1.0,steerSamples/60.0)
    p.steerResponsePersisted=steer
    loaded=true
  end

  local steerRateSamples=math.max(0,read(storage,"steer_rate_n",0))
  local steerRate=read(storage,"steer_rate",4.5)
  if steerRateSamples>=3 and steerRate>=4.5 and steerRate<=12.0 then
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
  if wheelspinSamples>=3 and wheelspin>=0.15 and wheelspin<=0.55 then
    p.wheelspinSlipStart=wheelspin
    p.wheelspinSlipPersisted=wheelspin
    p.wheelspinLearningSamples=wheelspinSamples
    loaded=true
  end

  return token,loaded
end

function VehicleLearning.save(p,key,value)
  local storage=p and p.learningStore
  if not storage or type(key)~="string" or not finite(value) then return false end
  local ok=pcall(function() storage[key]=value end)
  return ok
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
  -- Use measured values only in their own speed band and neutral priors in
  -- bands that have not yet produced a valid full-throttle sample. A launch
  -- measurement must never become the high-speed acceleration limit.
  local values={}
  for i=1,6 do
    local measured=bands[i]
    values[i]=finite(measured) and measured>=0.25 and measured<=14.0
      and measured or ACCEL_PRIOR[i]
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
