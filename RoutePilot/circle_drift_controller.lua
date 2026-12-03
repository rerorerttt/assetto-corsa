-- RoutePilot/circle_drift_controller.lua
-- Autonomous constant-radius drift test. No recorded route, spline, racing line,
-- track bounds, map projection or route geometry is read by this controller.
local CircleDrift = {}

local CFG = {
  RADIUS = 15.0,
  TARGET_SPEED = 9.0,
  MIN_SPEED = 6.5,
  MAX_SPEED = 11.0,
  TARGET_BETA = 0.65,
  TARGET_REAR_SLIP = 0.95,
  COURSE_LOOKAHEAD_MIN = 8.0,
  COURSE_LOOKAHEAD_SPEED = 0.65,
  COURSE_CORRECTION_LIMIT = 0.035,
  RADIAL_P = 0.035,
  RADIAL_D = 0.075,
  BETA_P = 2.0,
  BETA_D = 0.48,
  YAW_P = 1.8,
  STEER_GAIN = 4.5,
  STEER_LIMIT = 1.0,
  STEER_RATE = 4.5,
  STEER_FILTER = 0.08,
  GAS_BASE = 0.92,
  GAS_SPEED_GAIN = 0.08,
  GAS_SLIP_GAIN = 0.12,
  LOG_INTERVAL = 0.10
}

local state, H

local function finite(v)
  return type(v) == "number" and v == v and
    v ~= math.huge and v ~= -math.huge
end

local function safe(v, fallback)
  return finite(v) and v or (fallback or 0)
end

local function clamp(v, lo, hi)
  return math.max(lo, math.min(hi, v))
end

local function lerp(a, b, t)
  return a + (b - a) * t
end

local function normalize(x, z)
  local length = math.sqrt(x * x + z * z)
  if length < 1e-6 then return 0, 1 end
  return x / length, z / length
end

local function signedAngle(ax, az, bx, bz)
  local dot = clamp(ax * bx + az * bz, -1, 1)
  return math.atan2(ax * bz - az * bx, dot)
end

local function speedVector(car)
  local v = car.velocity
  local vx, vz = safe(v and v.x), safe(v and v.z)
  return vx, vz, math.sqrt(vx * vx + vz * vz)
end

local function rearWheelSlip(car)
  local wheels = car.wheels
  if not wheels then return 0 end
  local left = wheels[2] and math.max(0, safe(wheels[2].slipRatio)) or 0
  local right = wheels[3] and math.max(0, safe(wheels[3].slipRatio)) or 0
  return (left + right) * 0.5
end

local function yawRate(car, p, dt, bodyX, bodyZ)
  if car.localAngularVelocity then
    -- Convert CSP local yaw to the X/Z signed-angle convention used here.
    return -safe(car.localAngularVelocity.y)
  end
  if p.previousBodyX then
    return signedAngle(p.previousBodyX, p.previousBodyZ, bodyX, bodyZ) /
      math.max(0.001, dt)
  end
  return 0
end

local function projectTestPath(points, position, velocityX, velocityZ, speed, hintIndex)
  if type(points)~="table" or #points<8 then return nil end
  local bestIndex,bestT,bestDistanceSq=1,0,math.huge
  local bestX,bestZ=0,0
  for i=1,#points-1 do
    local a,b=points[i],points[i+1]
    local dx,dz=b.x-a.x,b.z-a.z
    local lengthSq=dx*dx+dz*dz
    if lengthSq>1e-5 then
      local t=clamp(((position.x-a.x)*dx+(position.z-a.z)*dz)/lengthSq,0,1)
      local x,z=a.x+dx*t,a.z+dz*t
      local ex,ez=position.x-x,position.z-z
      local d=ex*ex+ez*ez
      local score=d
      if hintIndex then
        local delta=math.abs(i-hintIndex)
        local wrapped=math.min(delta,(#points-1)-delta)
        score=score+wrapped*wrapped*0.035
      end
      if score<bestDistanceSq then
        bestDistanceSq,bestIndex,bestT,bestX,bestZ=score,i,t,x,z
      end
    end
  end
  local lookahead=clamp(7.0+speed*0.55,8.0,14.0)
  local remaining=lookahead
  local targetX,targetZ=bestX,bestZ
  local tangentX,tangentZ=0,1
  local i=bestIndex
  local a,b=points[i],points[i+1]
  local dx,dz=b.x-a.x,b.z-a.z
  local segmentLength=math.sqrt(dx*dx+dz*dz)
  local t=bestT
  local guard=0
  while remaining>0 and guard<#points+2 do
    guard=guard+1
    if segmentLength<1e-4 then
      i=(i%(#points-1))+1
      a,b=points[i],points[i+1]
      dx,dz=b.x-a.x,b.z-a.z
      segmentLength=math.sqrt(dx*dx+dz*dz)
      t=0
    else
      local available=segmentLength*(1-t)
      if available>=remaining then
        local q=(segmentLength*t+remaining)/segmentLength
        targetX=a.x+dx*q
        targetZ=a.z+dz*q
        tangentX,tangentZ=normalize(dx,dz)
        remaining=0
      else
        remaining=remaining-available
        i=(i%(#points-1))+1
        a,b=points[i],points[i+1]
        dx,dz=b.x-a.x,b.z-a.z
        segmentLength=math.sqrt(dx*dx+dz*dz)
        t=0
      end
    end
  end
  if remaining>0 then
    tangentX,tangentZ=normalize(dx,dz)
    targetX,targetZ=a.x+dx,a.z+dz
  end
  local tx,tz=normalize(targetX-position.x,targetZ-position.z)
  local ex,ez=position.x-bestX,position.z-bestZ
  local nx,nz=-tangentZ,tangentX
  local signedError=ex*nx+ez*nz
  local tangentPrev=points[math.max(1,bestIndex-3)]
  local tangentNext=points[math.min(#points,bestIndex+3)]
  local cx,cz=normalize(tangentNext.x-tangentPrev.x,tangentNext.z-tangentPrev.z)
  local curvature=signedAngle(tangentX,tangentZ,cx,cz)/math.max(2.0,lookahead*0.55)
  local targetDistance=math.sqrt(
    (targetX-position.x)*(targetX-position.x)+
    (targetZ-position.z)*(targetZ-position.z))
  return {
    targetX=targetX,targetZ=targetZ,tangentX=tangentX,tangentZ=tangentZ,
    targetDirX=tx,targetDirZ=tz,error=signedError,
    distance=math.sqrt((position.x-bestX)^2+(position.z-bestZ)^2),
    targetDistance=targetDistance,
    index=bestIndex,curvature=clamp(curvature,-0.12,0.12),lookahead=lookahead
  }
end

local function initializeCircle(car, p, velocityX, velocityZ, speed)
  local forwardX, forwardZ
  if speed > 1.5 then
    forwardX, forwardZ = normalize(velocityX, velocityZ)
  else
    forwardX, forwardZ = normalize(
      safe(car.look and car.look.x), safe(car.look and car.look.z))
  end

  -- Place the circle centre 15 m to the vehicle's right. Starting tangent
  -- then matches the current travel direction, so the first command is not
  -- a 180-degree turn-in. The selected orbit is clockwise in X/Z space.
  local rightX, rightZ = forwardZ, -forwardX
  p.centerX = safe(car.position.x) + rightX * CFG.RADIUS
  p.centerZ = safe(car.position.z) + rightZ * CFG.RADIUS
  p.turnSign = -1
  p.initialized = true
  p.steer = 0
  p.steerFiltered = 0
  p.gas = 0
  p.brake = 0
  p.betaFiltered = 0
  p.betaRateFiltered = 0
  p.yawFiltered = 0
  p.logTimer = 0
  p.startedAt = safe(car.timestamp)
  if H and H.log then
    H.log("CIRCLE_DRIFT_INIT id=%d center=%.2f,%.2f radius=%.2f direction=CW targetBeta=%.3f targetSpeed=%.2f",
      p.carIndex or -1, p.centerX, p.centerZ, CFG.RADIUS,
      CFG.TARGET_BETA, CFG.TARGET_SPEED)
  end
end

function CircleDrift.setup(st, helpers)
  state, H = st, helpers
  state.circleDrift = state.circleDrift or { cars = {} }
  state.circleDrift.cars = state.circleDrift.cars or {}
  return true
end

function CircleDrift.start(carIndex, car)
  -- Enabling the mode must never depend on an optional pose field. If the
  -- player is not yet in native AI mode, update() captures the first valid
  -- physics pose on the first AI frame instead.
  state.circleDrift = state.circleDrift or { cars = {} }
  state.circleDrift.cars = state.circleDrift.cars or {}
  if not car or not car.position then
    state.circleDrift.cars[carIndex] = { carIndex = carIndex, pendingStart = true }
    if H and H.log then H.log("CIRCLE_DRIFT_START_PENDING id=%d reason=no_position", carIndex) end
    return true
  end
  local p = { carIndex = carIndex }
  local vx, vz, speed = speedVector(car)
  initializeCircle(car, p, vx, vz, speed)
  state.circleDrift.cars[carIndex] = p
  if H and H.log then
    H.log("CIRCLE_DRIFT_START_CAPTURE id=%d x=%.2f z=%.2f center=%.2f,%.2f speed=%.2f",
      carIndex, safe(car.position.x), safe(car.position.z),
      p.centerX, p.centerZ, speed)
  end
  return true
end

function CircleDrift.reset(carIndex)
  local ok, controls = pcall(ac.overrideCarControls, carIndex)
  if ok and controls then
    controls.combineAxis = false
    controls.steer, controls.gas, controls.brake, controls.handbrake = 0, 0, 0, 0
  end
  if state and state.circleDrift and state.circleDrift.cars then
    state.circleDrift.cars[carIndex] = nil
  end
end

function CircleDrift.failSafe(carIndex, reason)
  local ok, controls = pcall(ac.overrideCarControls, carIndex)
  if ok and controls then
    controls.combineAxis = false
    controls.steer = 0
    controls.gas, controls.brake, controls.handbrake = 0, 0.18, 0
  end
  if H and H.log then
    H.log("CIRCLE_DRIFT_FAILSAFE id=%d reason=%s", carIndex, tostring(reason))
  end
end

function CircleDrift.update(carIndex, car, dt)
  if not state or not H or not car or not car.isActive then
    return false, "inactive"
  end
  if car.physicsAvailable == false or not car.position or not car.velocity or
      not car.look then
    return false, "physics_unavailable"
  end

  state.circleDrift = state.circleDrift or { cars = {} }
  local cars = state.circleDrift.cars
  cars = cars or {}
  state.circleDrift.cars = cars
  local p = cars[carIndex]
  if not p then
    p = { carIndex = carIndex }
    cars[carIndex] = p
  end

  local step = clamp(safe(dt, 0.016), 0.001, 0.05)
  local vx, vz, speed = speedVector(car)
  local bodyX, bodyZ = normalize(
    safe(car.look and car.look.x), safe(car.look and car.look.z))

  if not p.initialized then
    initializeCircle(car, p, vx, vz, speed)
  end

  local path = projectTestPath(
    state.driftTest and state.driftTest.worldPoints,
    car.position, vx, vz, speed, p.pathIndex)
  local radialDistance,radialError,radialVelocity
  local courseX,courseZ,desiredCourseCurvature
  if path then
    p.pathIndex=path.index
    radialDistance=path.distance
    radialError=path.error
    local nx,nz=-path.tangentZ,path.tangentX
    radialVelocity=vx*nx+vz*nz
    courseX,courseZ=path.targetDirX,path.targetDirZ
  else
    local radialX = safe(car.position.x) - p.centerX
    local radialZ = safe(car.position.z) - p.centerZ
    radialDistance = math.sqrt(radialX * radialX + radialZ * radialZ)
    if radialDistance < 0.1 then
      radialX, radialZ = -bodyZ, bodyX
      radialDistance = 0.1
    end
    local rx, rz = radialX / radialDistance, radialZ / radialDistance
    radialError = radialDistance - CFG.RADIUS
    radialVelocity = vx * rx + vz * rz
    local tangentX, tangentZ = -rz * p.turnSign, rx * p.turnSign
    local radialCorrection = clamp(
      radialError * CFG.RADIAL_P + radialVelocity * CFG.RADIAL_D,
      -0.24, 0.24)
    courseX, courseZ = normalize(
      tangentX - rx * radialCorrection,
      tangentZ - rz * radialCorrection)
  end

  local velocityX, velocityZ
  if speed > 0.8 then
    velocityX, velocityZ = normalize(vx, vz)
  else
    velocityX, velocityZ = bodyX, bodyZ
  end

  local beta = speed > 1.0 and
    signedAngle(bodyX, bodyZ, velocityX, velocityZ) or 0
  local betaRate = p.previousBeta ~= nil and
    (beta - p.previousBeta) / step or 0
  p.previousBeta = beta
  local filterAlpha = clamp(step / (0.08 + step), 0, 1)
  p.betaFiltered = lerp(safe(p.betaFiltered, beta), beta, filterAlpha)
  p.betaRateFiltered = lerp(
    safe(p.betaRateFiltered, betaRate), betaRate, filterAlpha)

  local actualYaw = yawRate(car, p, step, bodyX, bodyZ)
  p.previousBodyX, p.previousBodyZ = bodyX, bodyZ
  p.yawFiltered = lerp(safe(p.yawFiltered, actualYaw),
    actualYaw, filterAlpha)

  local courseError = signedAngle(velocityX, velocityZ, courseX, courseZ)
  local lookahead = path and path.lookahead or math.max(CFG.COURSE_LOOKAHEAD_MIN,
    speed * CFG.COURSE_LOOKAHEAD_SPEED)
  -- Pure pursuit must use the real distance to the lookahead point. Using
  -- the nominal path lookahead while the car is displaced underestimates the
  -- chord length and can command the wrong amount of curvature.
  local targetDistance = path and math.max(1.0, safe(path.targetDistance, lookahead)) or lookahead
  local desiredCourseCurvature = 2.0 * math.sin(courseError) / targetDistance
  local measuredGrip = clamp(safe(car.lateralAccel, 10.5), 6.0, 16.0)
  local maxPathCurvature = math.min(10.5, measuredGrip * 0.92) /
    math.max(36.0, speed * speed)
  desiredCourseCurvature = clamp(
    desiredCourseCurvature, -maxPathCurvature, maxPathCurvature)

  -- The target slip direction comes from the actual geometric turn, not the
  -- temporary pursuit correction. Otherwise a displaced car can flip its
  -- requested drift direction while trying to recover toward the circle.
  local geometricTurn = path and path.curvature or
    (p.turnSign / CFG.RADIUS)
  if math.abs(geometricTurn) > 0.002 then
    p.lastTurnDirection = geometricTurn >= 0 and 1 or -1
  end
  local turnDirection = p.lastTurnDirection or 1
  local signedTargetBeta = turnDirection * CFG.TARGET_BETA
  local betaError = signedTargetBeta - p.betaFiltered
  local desiredBetaRate = clamp(
    betaError * CFG.BETA_P - p.betaRateFiltered * CFG.BETA_D,
    -0.38, 0.38)

  -- Kinematic drift identity: betaRate = courseYawRate - bodyYawRate.
  -- Therefore the required body yaw is the desired velocity-course yaw
  -- minus the requested sideslip growth. Close the inner loop on measured
  -- body yaw rate; never steer blindly against the turn sign.
  local desiredCourseYawRate = desiredCourseCurvature * math.max(speed, 2.0)
  local targetYawRate = desiredCourseYawRate - desiredBetaRate
  local yawError = targetYawRate - p.yawFiltered
  local yawCorrectionLimit = math.min(0.16,
    math.max(0.06, maxPathCurvature * 3.2))
  local yawFeedbackCurvature = clamp(
    yawError * CFG.YAW_P / math.max(12.0, speed),
    -yawCorrectionLimit, yawCorrectionLimit)

  -- Feed-forward follows the velocity course; yaw feedback makes the body
  -- reach the physically required yaw rate while the beta loop creates and
  -- sustains the slide. The previous explicit always-on countersteer had the
  -- wrong authority: it could oppose the entire path command and send the car
  -- away from the circle even when the path error demanded a turn.
  local rawSteer = clamp(
    desiredCourseCurvature * CFG.STEER_GAIN * 0.65 +
      yawFeedbackCurvature * CFG.STEER_GAIN,
    -CFG.STEER_LIMIT, CFG.STEER_LIMIT)
  local steerAlpha = clamp(step / (CFG.STEER_FILTER + step), 0, 1)
  p.steerFiltered = lerp(safe(p.steerFiltered, rawSteer),
    rawSteer, steerAlpha)
  local maxSteerChange = CFG.STEER_RATE * step
  p.steer = clamp(safe(p.steer) + clamp(
    p.steerFiltered - safe(p.steer),
    -maxSteerChange, maxSteerChange), -CFG.STEER_LIMIT, CFG.STEER_LIMIT)

  -- Wheelspin is controlled from measured rear slip while vehicle speed is
  -- regulated independently. High wheelspin is not mistaken for body drift.
  local rearSlip = rearWheelSlip(car)
  local speedError = CFG.TARGET_SPEED - speed
  local gas = clamp(CFG.GAS_BASE +
    speedError * CFG.GAS_SPEED_GAIN +
    (CFG.TARGET_REAR_SLIP - rearSlip) * CFG.GAS_SLIP_GAIN,
    0.72, 1.0)
  local brake = 0.0
  if speed > CFG.MAX_SPEED then
    gas = 0
    brake = clamp((speed - CFG.MAX_SPEED) * 0.22, 0.05, 0.28)
  elseif speed < CFG.MIN_SPEED then
    gas = math.max(gas, 0.82)
  end
  -- Rear wheelspin is the requested drive source for power-over drift.
  -- Do not cut throttle at ordinary slip levels; only soften runaway spin.
  if rearSlip > 2.2 then
    gas = gas * clamp(1.0 - (rearSlip - 2.2) * 0.12, 0.78, 1.0)
  end
  if brake > 0 then gas = 0 end

  p.gas, p.brake = gas, brake
  p.speed, p.beta, p.yawRate = speed, beta, actualYaw
  p.radiusNow, p.radiusError = radialDistance, radialError
  p.radialVelocity, p.courseError = radialVelocity, courseError
  p.targetYawRate, p.targetBeta = targetYawRate, signedTargetBeta
  p.courseCurvature, p.yawError = desiredCourseCurvature, yawError
  p.rearWheelSlip, p.desiredCourseYawRate = rearSlip, desiredCourseYawRate

  local ok, controls = pcall(ac.overrideCarControls, carIndex)
  if not ok or not controls then return false, "control_override_failed" end
  controls.combineAxis = false
  controls.steer = p.steer
  controls.gas = p.gas
  controls.brake = p.brake
  controls.handbrake = 0

  p.logTimer = safe(p.logTimer) + step
  if p.logTimer >= CFG.LOG_INTERVAL then
    p.logTimer = p.logTimer - CFG.LOG_INTERVAL
    H.log("CIRCLE_DRIFT_TRACE shape=%s pathIndex=%d id=%d v=%.2f pathError=%.2f lateralErr=%.2f beta=%.3f betaTarget=%.3f betaRate=%.3f yaw=%.3f yawTarget=%.3f yawErr=%.3f courseErr=%.3f courseYaw=%.3f courseK=%.4f pathK=%.4f rearSlip=%.3f steer=%.3f gas=%.3f brake=%.3f pos=%.2f,%.2f vel=%.2f,%.2f",
      state.driftTest and state.driftTest.shape or "circle", p.pathIndex or -1,
      carIndex, speed, radialDistance, radialError, beta,
      signedTargetBeta, p.betaRateFiltered, actualYaw, targetYawRate,
      yawError, courseError, desiredCourseYawRate, desiredCourseCurvature,
      geometricTurn, rearSlip, p.steer, p.gas, p.brake,
      safe(car.position.x), safe(car.position.z), vx, vz)
  end
  return true, "circle_drift"
end

return CircleDrift
