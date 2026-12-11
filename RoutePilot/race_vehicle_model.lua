-- RoutePilot/race_vehicle_model.lua
-- Per-car handling model measured from CSP car and wheel state.
-- It never modifies physics: the model only supplies limits to the Race planner.

local Model = {}
local G = 9.80665

local function clamp(v, lo, hi)
  return math.max(lo, math.min(hi, v))
end

local function safe(v, fallback)
  if type(v) ~= "number" or v ~= v or
      v == math.huge or v == -math.huge then
    return fallback or 0
  end
  return v
end

local function lerp(a, b, t)
  return a + (b - a) * clamp(t, 0, 1)
end

local function readSteerRatio(index)
  if not ac or not ac.INIConfig or
      type(ac.INIConfig.carData) ~= "function" then
    return 14.0
  end
  local ok, config = pcall(ac.INIConfig.carData, index, "car.ini")
  if not ok or not config or type(config.get) ~= "function" then
    return 14.0
  end
  local readOK, ratio = pcall(config.get, config, "CONTROLS", "STEER_RATIO", 14.0)
  ratio = readOK and tonumber(ratio) or 14.0
  if not ratio or ratio ~= ratio then ratio = 14.0 end
  return clamp(ratio, 5.0, 35.0)
end

local function classLimits(car)
  if car and car.isOpenWheeler then
    return {
      lateral = 13.0, lateralMax = 52.0, aero = 0.0040,
      brake = 14.0, brakeMax = 34.0, brakeAero = 0.0017,
      accel = 8.0, accelMax = 14.0, steerFallback = 0.48
    }
  end
  if car and car.isRacingCar then
    return {
      lateral = 10.5, lateralMax = 34.0, aero = 0.00155,
      brake = 10.0, brakeMax = 26.0, brakeAero = 0.00075,
      accel = 6.0, accelMax = 11.0, steerFallback = 0.45
    }
  end
  return {
    lateral = 7.5, lateralMax = 17.0, aero = 0.00024,
    brake = 6.5, brakeMax = 16.0, brakeAero = 0.00016,
    accel = 4.0, accelMax = 8.0, steerFallback = 0.42
  }
end

local function wheelAverage(wheels, first, last, field)
  if not wheels then return 0, 0 end
  local total, weight, count = 0, 0, 0
  for index = first, last do
    local wheel = wheels[index]
    local value = wheel and safe(wheel[field], nil)
    if value ~= nil then
      local load = math.max(0, safe(wheel.load, 0))
      local w = load > 100 and load or 1
      total = total + value * w
      weight = weight + w
      count = count + 1
    end
  end
  if count == 0 or weight <= 0 then return 0, 0 end
  return total / weight, count
end

local function measureAxles(car, model)
  local wheels = car and car.wheels
  local lv = car and car.localVelocity
  local av = car and car.localAngularVelocity
  if not wheels or not lv or not av then return end

  local frontX, frontY, frontZ, rearX, rearY, rearZ
  local transform = car.transform
  if transform and type(transform.inverse) == "function" then
    local ok, inverse = pcall(function() return transform:inverse() end)
    if ok and inverse and type(inverse.transformPointTo) == "function" then
      local localPoints = {}
      local pointsOK = true
      for i = 0, 3 do
        local wheel = wheels[i]
        if not wheel or not wheel.position then
          pointsOK = false
          break
        end
        local point = vec3()
        local converted = pcall(function()
          inverse:transformPointTo(point, wheel.position)
        end)
        if not converted then
          pointsOK = false
          break
        end
        localPoints[i] = point
      end
      if pointsOK then
        frontX = (localPoints[0].x + localPoints[1].x) * 0.5
        frontY = (localPoints[0].y + localPoints[1].y) * 0.5
        frontZ = (localPoints[0].z + localPoints[1].z) * 0.5
        rearX = (localPoints[2].x + localPoints[3].x) * 0.5
        rearY = (localPoints[2].y + localPoints[3].y) * 0.5
        rearZ = (localPoints[2].z + localPoints[3].z) * 0.5
      end
    end
  end

  if frontZ and rearZ then
    local wheelbase = math.abs(frontZ - rearZ)
    if wheelbase > 1.5 and wheelbase < 5.5 then
      model.wheelbase = lerp(model.wheelbase, wheelbase, 0.18)
    end
  end

  if frontX and rearX then
    local function pointVelocity(x, y, z)
      return safe(lv.x) + safe(av.y) * z - safe(av.z) * y,
        safe(lv.z) + safe(av.x) * y - safe(av.y) * x
    end
    local frontVX, frontVZ = pointVelocity(frontX, frontY, frontZ)
    local rearVX, rearVZ = pointVelocity(rearX, rearY, rearZ)
    model.frontAxleSlip = math.atan2(frontVX, math.max(0.5, math.abs(frontVZ)))
    model.rearAxleSlip = math.atan2(rearVX, math.max(0.5, math.abs(rearVZ)))
  else
    model.frontAxleSlip = math.atan2(safe(lv.x), math.max(0.5, math.abs(safe(lv.z))))
    model.rearAxleSlip = model.frontAxleSlip
  end

  -- In AC local X is lateral and positive yaw velocity points right.
  -- Route curvature uses positive values for left turns.
  model.yawRateLeft = -safe(av.y)
end

function Model.new(index, car)
  local limits = classLimits(car)
  local aabb = car and car.aabbSize
  local wheelbase = clamp(safe(aabb and aabb.z, 4.6) * 0.58, 2.0, 4.2)
  local ratio = readSteerRatio(index)
  local lock = safe(car and car.steerLock, 0)
  local roadAngle = lock > 30 and math.rad(lock / ratio) or limits.steerFallback
  return {
    wheelbase = wheelbase,
    steerRatio = ratio,
    maxRoadAngle = clamp(roadAngle, 0.20, 0.72),
    baseLateral = limits.lateral,
    maxLateral = limits.lateralMax,
    aeroLateral = limits.aero,
    baseBrake = limits.brake,
    maxBrake = limits.brakeMax,
    aeroBrake = limits.brakeAero,
    baseAccel = limits.accel,
    maxAccel = limits.accelMax,
    surfaceGrip = 1.0,
    frontSlip = 0,
    rearSlip = 0,
    maxNdSlip = 0,
    frontAxleSlip = 0,
    rearAxleSlip = 0,
    yawRateLeft = 0,
    measuredLateral = 0,
    measuredBrake = 0,
    measuredAccel = 0,
    initialized = true
  }
end

function Model.update(index, car, model, dt)
  if not model or not car then return nil end
  dt = clamp(safe(dt, 0.016), 0.001, 0.10)
  local wheels = car.wheels

  local frontSlip = wheelAverage(wheels, 0, 1, "slipAngle")
  local rearSlip = wheelAverage(wheels, 2, 3, "slipAngle")
  local frontND = wheelAverage(wheels, 0, 1, "ndSlip")
  local rearND = wheelAverage(wheels, 2, 3, "ndSlip")
  model.frontSlip = math.abs(frontSlip)
  model.rearSlip = math.abs(rearSlip)
  model.maxNdSlip = math.max(math.abs(frontND), math.abs(rearND))

  local gripSum, gripCount, wearSum, wearCount = 0, 0, 0, 0
  if wheels then
    for i = 0, 3 do
      local wheel = wheels[i]
      if wheel then
        local grip = safe(wheel.surfaceGrip, nil)
        if grip and grip > 0.05 then
          gripSum = gripSum + clamp(grip, 0.35, 1.6)
          gripCount = gripCount + 1
        end
        local wear = safe(wheel.tyreWear, nil)
        if wear then
          wearSum = wearSum + clamp(wear, 0, 1)
          wearCount = wearCount + 1
        end
      end
    end
  end
  local grip = gripCount > 0 and gripSum / gripCount or 1.0
  local wear = wearCount > 0 and wearSum / wearCount or 0
  model.surfaceGrip = clamp(grip * (1.0 - wear * 0.16), 0.45, 1.35)

  measureAxles(car, model)
  local speed = math.abs(safe(car.speedMs))
  local acceleration = car.acceleration
  local lateralG = math.abs(safe(acceleration and acceleration.x)) * G
  if lateralG > 0.5 and lateralG < 45 then
    model.measuredLateral = lerp(model.measuredLateral, lateralG, clamp(dt * 1.4, 0, 0.08))
  end

  local slipAlert = model.frontSlip > 10.0 or model.rearSlip > 12.0 or
    model.maxNdSlip > 1.35
  if slipAlert and lateralG > 2.0 then
    model.baseLateral = math.max(5.5,
      model.baseLateral - dt * clamp((lateralG - model.baseLateral * 0.55) * 0.18, 0.15, 2.0))
  elseif not slipAlert and lateralG > model.baseLateral * 0.72 then
    model.baseLateral = math.min(model.maxLateral,
      model.baseLateral + dt * clamp((lateralG - model.baseLateral * 0.65) * 0.06, 0.08, 0.8))
  end

  local brake = safe(car.brake)
  local longitudinalG = safe(acceleration and acceleration.z)
  local observedBrake = -longitudinalG * G
  if brake > 0.22 and speed > 12 and observedBrake > 2.0 and observedBrake < 28 then
    model.measuredBrake = lerp(model.measuredBrake, observedBrake, clamp(dt * 0.8, 0, 0.05))
    model.baseBrake = clamp(lerp(model.baseBrake, model.measuredBrake, dt * 0.045),
      4.0, model.maxBrake)
  end

  if safe(car.gas) > 0.72 and brake < 0.08 and longitudinalG > 0.15 then
    local observedAccel = longitudinalG * G
    if observedAccel < 18 then
      model.measuredAccel = lerp(model.measuredAccel, observedAccel, clamp(dt * 0.5, 0, 0.035))
      model.baseAccel = clamp(lerp(model.baseAccel, model.measuredAccel, dt * 0.025),
        2.5, model.maxAccel)
    end
  end

  local lock = safe(car.steerLock, 0)
  if lock > 30 then
    model.maxRoadAngle = clamp(math.rad(lock / model.steerRatio), 0.20, 0.72)
  end
  return model
end

function Model.lateralAccel(model, speed)
  if not model then return 7.0 end
  speed = math.max(0, safe(speed))
  local value = safe(model.baseLateral, 7.0) *
    safe(model.surfaceGrip, 1.0) +
    safe(model.aeroLateral, 0.0002) * speed * speed
  return clamp(value, 4.5, safe(model.maxLateral, 12.0))
end

function Model.brakeAccel(model, speed)
  if not model then return 6.0 end
  speed = math.max(0, safe(speed))
  local value = safe(model.baseBrake, 6.0) +
    safe(model.aeroBrake, 0.0001) * speed * speed
  return clamp(value, 3.5, safe(model.maxBrake, 12.0))
end

function Model.forwardAccel(model, speed)
  if not model then return 3.5 end
  speed = math.max(0, safe(speed))
  -- A modest speed fade keeps the acceleration envelope realistic at high speed.
  local fade = 1.0 / (1.0 + speed * 0.006)
  return clamp(safe(model.baseAccel, 3.5) * fade, 1.2, safe(model.maxAccel, 8.0))
end

return Model
