-- RoutePilot/drift_test_controller.lua
-- Independent physics-feedback controller for the geometric drift test.
-- It does not import or call drift_controller.lua / driver.lua.
local Controller = {}
local Geometry = require("route_geometry")

local PI = math.pi
local TAU = 2 * PI
local function clamp(v, lo, hi) return math.max(lo, math.min(hi, v)) end
local function finite(v, fallback)
  if type(v) ~= "number" or v ~= v or v == math.huge or v == -math.huge then
    return fallback or 0
  end
  return v
end
local function normalize(x, z)
  local l = math.sqrt(x*x + z*z)
  if l < 1e-6 then return 0, 1 end
  return x/l, z/l
end
local function wrapAngle(a)
  while a > PI do a = a - TAU end
  while a < -PI do a = a + TAU end
  return a
end
local function headingAngle(v)
  return math.atan2(finite(v.x), finite(v.z))
end
local function signedAngle(ax, az, bx, bz)
  return math.atan2(ax*bz - az*bx, ax*bx + az*bz)
end
local function speedOf(car)
  if car.velocity then
    local x,z=finite(car.velocity.x),finite(car.velocity.z)
    return math.sqrt(x*x+z*z)
  end
  return math.abs(finite(car.speedMs))
end
local function wheelSlip(car)
  local wheels=car.wheels
  if not wheels then return nil end
  local a,b=wheels[2],wheels[3]
  if not a or not b then return nil end
  -- ndSlip is the normalized tyre slip used by the rest of RoutePilot.
  -- slipRatio is a different raw quantity and can reach double digits.
  if type(a.ndSlip)~="number" or type(b.ndSlip)~="number" then return nil end
  local sa=finite(a.ndSlip)
  local sb=finite(b.ndSlip)
  return (math.abs(sa)+math.abs(sb))*0.5
end
local function release(carIndex)
  if not ac or not ac.overrideCarControls then return end
  local ok,c=pcall(ac.overrideCarControls,carIndex or 0)
  if ok and c then
    c.combineAxis=false
    c.steer=0
    c.gas=0
    c.brake=0
    c.handbrake=0
  end
end

function Controller.build(geometry, state)
  if not geometry or not geometry.nodes or #geometry.nodes < 32 then
    return nil, "INVALID_TEST_GEOMETRY"
  end
  local route=Geometry.build(geometry.nodes,true,12)
  if not route or route.total < 20 then return nil, "INVALID_TEST_ROUTE" end
  state.controllerRoute=route
  state.p={}
  state.testMode=true
  return route
end

local function newState()
  return {
    progress=nil, lateral=0, speed=0, yawRate=0,
    bodyAngle=0, velocityAngle=0, slipAngle=0, targetSlipAngle=0, lateralVelocity=0, predictedLateral=0,
    targetAngle=0, targetYawRate=0, steer=0, gas=0, brake=0,
    rearSlip=0, slipValid=false, stable=0, lost=0,
    lastHeading=nil, lastYawRate=0, samples=0
  }
end

function Controller.update(carIndex, car, dt, state)
  carIndex=carIndex or 0
  if not car or not car.isActive or not car.position then return false,"CAR_UNAVAILABLE" end
  local route=state and state.controllerRoute
  if not route then return false,"ROUTE_NOT_BUILT" end
  dt=clamp(finite(dt,0.016),0.004,0.05)

  local p=state.p[carIndex]
  if not p then p=newState(); state.p[carIndex]=p end

  local speed=speedOf(car)
  local look=car.look or {x=0,z=1}
  local velocity=car.velocity or look
  local vx,vz=normalize(finite(velocity.x),finite(velocity.z))
  local hx,hz=normalize(finite(look.x),finite(look.z))
  local projectionHeading=speed>2.0 and {x=vx,z=vz} or {x=hx,z=hz}
  local projected=Geometry.project(route,car.position,p.progress,projectionHeading,speed,dt,p.progress~=nil,true)
  if not projected then
    p.lost=p.lost+dt
    local ok,c=pcall(ac.overrideCarControls,carIndex)
    if ok and c then
      c.combineAxis=false; c.steer=0; c.gas=0; c.brake=0.35; c.handbrake=0
    end
    return false,"ROUTE_PROJECTION_LOST"
  end
  p.lost=0
  p.progress=projected.s
  p.lateral=projected.lateral
  local current=Geometry.sample(route,p.progress)
  if not current then return false,"ROUTE_SAMPLE_FAILED" end

  local lookAhead=clamp(3.5+speed*0.28,5.0,9.0)
  local target=Geometry.sample(route,p.progress+lookAhead)
  if not target then return false,"LOOKAHEAD_FAILED" end

  -- Correct the velocity direction toward the centreline. The correction is
  -- deliberately small and distance-based; it never creates a lateral weave.
  local tangentAngle=math.atan2(target.tx,target.tz)
  local tangentLateralVelocity=finite(car.velocity and car.velocity.x)*(-current.tz)+
    finite(car.velocity and car.velocity.z)*current.tx
  local predictedLateral=p.lateral+tangentLateralVelocity*0.55
  -- Track the centreline using the predicted position, not just the current
  -- projection. Keep a substantial reserve for the car body inside +/-3.5 m.
  local pathCorrection=clamp(math.atan(predictedLateral/math.max(2.5,lookAhead*0.65)),-0.48,0.48)
  local desiredVelocityAngle=wrapAngle(tangentAngle+pathCorrection)
  local curvature=finite(current.k)
  local turnSign=p.turnSign or 1
  if math.abs(curvature)>0.0015 then
    turnSign=curvature>0 and 1 or -1
  else
    -- Keep the established drift side on straights; at a transition, look
    -- ahead for the next real bend instead of choosing a random sign.
    for d=5.0,25.0,5.0 do
      local upcoming=Geometry.sample(route,p.progress+d)
      if upcoming and math.abs(finite(upcoming.k))>0.003 then
        turnSign=upcoming.k>0 and 1 or -1
        break
      end
    end
  end
  p.turnSign=turnSign
  local driftAngle=math.rad(32)
  local desiredBodyAngle=wrapAngle(desiredVelocityAngle+turnSign*driftAngle)

  local bodyAngle=headingAngle(look)
  local velocityAngle=headingAngle({x=vx,z=vz})
  local measuredSlip=wrapAngle(velocityAngle-bodyAngle)
  local localYaw=car.localAngularVelocity or car.angularVelocity
  -- CSP localAngularVelocity.y has the opposite sign to RoutePilot's
  -- X/Z route convention. Match the already-tested sign conversion in
  -- driver.lua; using the raw value makes the drift controller steer away
  -- from the circle while yaw error grows.
  local yawRate=-finite(localYaw and localYaw.y)
  local targetBodyX,targetBodyZ=math.sin(desiredBodyAngle),math.cos(desiredBodyAngle)
  local headingError=signedAngle(hx,hz,targetBodyX,targetBodyZ)
  local targetSlipAngle=-turnSign*driftAngle
  local slipError=wrapAngle(targetSlipAngle-measuredSlip)
  local targetYawRate=speed*curvature
  local yawRateError=targetYawRate-yawRate
  -- The primary attitude loop must create and hold the requested body/velocity
  -- angle. Yaw-rate feedback is only a smaller stabilizing term; it must not
  -- cancel the drift-angle demand and turn the manoeuvre into grip driving.
  local steer=clamp(slipError*0.88+yawRateError*0.07,-0.58,0.58)

  local rearSlip=wheelSlip(car)
  local targetSpeed=math.sqrt(9.0/math.max(0.025,math.abs(curvature)))
  targetSpeed=clamp(targetSpeed,8.0,19.0)
  local speedError=targetSpeed-speed
  local gas
  if rearSlip~=nil then
    -- Maintain enough rear-wheel torque to sustain lateral oversteer. The
    -- normalized rear tyre slip is a limiter, not the drift-angle objective.
    gas=clamp(0.62+(0.72-rearSlip)*0.10+clamp(speedError*0.025,-0.10,0.10),0.42,0.78)
  else
    gas=clamp(0.62+speedError*0.025,0.42,0.76)
  end
  if speed<2.0 then gas=math.min(gas,0.42) end
  local brake=0
  if speed>targetSpeed+2.5 then
    brake=clamp((speed-targetSpeed-2.5)*0.12,0,0.35)
    gas=math.min(gas,0.25)
  end
  -- Hard inner safety envelope: the visible course edges are +/-3.5 m, but
  -- the vehicle centre is kept within +/-2.45 m to leave room for the body.
  -- Predict lateral travel before applying power; cut torque and brake if the
  -- car is heading toward the edge. This is deliberately fail-safe.
  local boundaryRisk=math.abs(predictedLateral)
  local movingOutward=p.lateral*tangentLateralVelocity>0
  if boundaryRisk>2.25 and movingOutward then
    gas=math.min(gas,0.18)
    brake=math.max(brake,clamp((boundaryRisk-2.10)*0.75,0.18,0.85))
  end
  if math.abs(p.lateral)>2.65 then
    gas=0
    brake=math.max(brake,0.85)
  end
  if math.abs(p.lateral)>3.05 then
    gas=0
    brake=1.0
  end

  local ok,controls=pcall(ac.overrideCarControls,carIndex)
  if not ok or not controls then return false,"CONTROL_OVERRIDE_UNAVAILABLE" end
  controls.combineAxis=false
  controls.steer=steer
  controls.gas=gas
  controls.brake=brake
  controls.handbrake=0

  p.speed=speed
  p.yawRate=yawRate
  p.bodyAngle=bodyAngle
  p.velocityAngle=velocityAngle
  p.slipAngle=measuredSlip
  p.targetSlipAngle=targetSlipAngle
  p.lateralVelocity=tangentLateralVelocity
  p.predictedLateral=predictedLateral
  p.targetAngle=desiredBodyAngle
  p.targetYawRate=targetYawRate
  p.steer=steer
  p.gas=gas
  p.brake=brake
  p.rearSlip=rearSlip or 0
  p.slipValid=rearSlip~=nil
  p.samples=p.samples+1
  p.stable=math.abs(p.lateral)<2.2 and math.abs(headingError)<0.45 and p.stable+dt or 0
  return true,"DRIFTING"
end

function Controller.release(carIndex, state)
  release(carIndex or 0)
  if state and state.p then state.p[carIndex or 0]=nil end
end

function Controller.telemetryLine(carIndex, car, p)
  if not p then return string.format("DRIFT_TEST car=%d state=NO_STATE",carIndex or 0) end
  return string.format(
    "DRIFT_TEST car=%d v=%.2f lateral=%.2f pred_lat=%.2f lat_vel=%.2f slip=%.1fdeg slip_target=%.1fdeg target=%.1fdeg yaw=%.2f yaw_target=%.2f steer=%.3f gas=%.3f brake=%.3f rear_slip=%.3f slip_valid=%s progress=%.1f stable=%.2f",
    carIndex or 0,finite(p.speed),finite(p.lateral),finite(p.predictedLateral),finite(p.lateralVelocity),math.deg(finite(p.slipAngle)),
    math.deg(finite(p.targetSlipAngle)),math.deg(finite(p.targetAngle)),finite(p.yawRate),finite(p.targetYawRate),
    finite(p.steer),finite(p.gas),finite(p.brake),finite(p.rearSlip),
    tostring(p.slipValid),finite(p.progress),finite(p.stable))
end

return Controller
