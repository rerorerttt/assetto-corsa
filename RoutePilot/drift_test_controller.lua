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
  local route=Geometry.build(geometry.nodes,geometry.loop~=false,12)
  if not route or route.total < 20 then return nil, "INVALID_TEST_ROUTE" end
  state.controllerRoute=route
  state.testBoundsL=geometry.boundsL or {}
  state.testBoundsR=geometry.boundsR or {}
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

  -- Read the actual saved corridor limits at the projected segment. Bounds
  -- are lateral offsets from the yellow centreline, not map/world coordinates.
  local boundIndex=clamp(projected.seg or 1,1,#route.samples)
  local bi=clamp(math.floor(boundIndex),1,#state.testBoundsL)
  local bj=bi%#state.testBoundsL+1
  local bt=clamp(finite(projected.t),0,1)
  local rawMin=finite(state.testBoundsL[bi],-1.5)*(1-bt)+finite(state.testBoundsL[bj],-1.5)*bt
  local rawMax=finite(state.testBoundsR[bi],1.5)*(1-bt)+finite(state.testBoundsR[bj],1.5)*bt
  if rawMin>rawMax then rawMin,rawMax=rawMax,rawMin end
  local lookAhead=clamp(3.5+speed*0.28,5.0,9.0)
  local target=Geometry.sample(route,p.progress+lookAhead)
  if not target then return false,"LOOKAHEAD_FAILED" end

  -- Correct the velocity direction toward the centreline. The correction is
  -- deliberately small and distance-based; it never creates a lateral weave.
  local tangentAngle=math.atan2(target.tx,target.tz)
  local tangentLateralVelocity=finite(car.velocity and car.velocity.x)*(-current.tz)+
    finite(car.velocity and car.velocity.z)*current.tx
  local predictedLateral=p.lateral+tangentLateralVelocity*0.85
  -- Track the centreline using the predicted position, not just the current
  -- projection. Keep a substantial reserve for the car body inside +/-3.5 m.
  -- Geometry.project reports positive lateral on the LEFT side of the
  -- centreline. headingAngle() uses atan2(x, z), where positive angles point
  -- RIGHT. Therefore a car left of the line needs a POSITIVE heading-angle
  -- correction to point its velocity back to the right, toward the line.
  local pathCorrection=clamp(math.atan(predictedLateral/math.max(5.0,lookAhead*0.70)),-0.22,0.22)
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
  local driftAngle=math.rad(55)
  -- Curvature sign follows Geometry.angle(): positive means a LEFT turn.
  -- headingAngle() has the opposite numeric orientation (positive is RIGHT),
  -- so the body must rotate by -turnSign*driftAngle from the velocity vector.
  local bodyAngle=headingAngle(look)
  local velocityAngle=headingAngle({x=vx,z=vz})
  local measuredSlip=wrapAngle(velocityAngle-bodyAngle)
  local desiredBodyAngle=wrapAngle(tangentAngle-turnSign*driftAngle)

  -- Reserve the actual rotated rectangle, not a fixed 1.85 m guess. The
  -- target body angle includes the path correction; the measured angle is
  -- included as well so a transient yaw overshoot cannot put the body outside.
  local size=car.aabbSize
  local halfWidth=math.max(0.75,finite(size and size.x,2.0)*0.5)
  local halfLength=math.max(1.5,finite(size and size.z,4.5)*0.5)
  local routeAngle=headingAngle({x=current.tx,z=current.tz})
  local actualBodyOffset=wrapAngle(bodyAngle-routeAngle)
  local targetBodyOffset=wrapAngle(desiredBodyAngle-tangentAngle)
  local function footprintEnvelope(offset)
    offset=math.min(PI*0.5,math.abs(offset))
    return halfWidth*math.abs(math.cos(offset))+
      halfLength*math.abs(math.sin(offset))+0.22
  end
  local bodyEnvelope=math.max(
    footprintEnvelope(actualBodyOffset),footprintEnvelope(targetBodyOffset))
  local safeMin=rawMin+bodyEnvelope
  local safeMax=rawMax-bodyEnvelope
  local corridorFit=safeMin<safeMax
  if not corridorFit then
    local center=(rawMin+rawMax)*0.5
    safeMin,safeMax=center,center
  end
  local localYaw=car.localAngularVelocity or car.angularVelocity
  -- CSP localAngularVelocity.y has the opposite sign to RoutePilot's
  -- X/Z route convention. Match the already-tested sign conversion in
  -- driver.lua; using the raw value makes the drift controller steer away
  -- from the circle while yaw error grows.
  local yawRate=-finite(localYaw and localYaw.y)
  local targetBodyX,targetBodyZ=math.sin(desiredBodyAngle),math.cos(desiredBodyAngle)
  local headingError=signedAngle(hx,hz,targetBodyX,targetBodyZ)
  -- Slip is velocityAngle - bodyAngle. With the body angled INSIDE the
  -- turn, a left drift has positive measured slip and a right drift negative.
  local targetSlipAngle=turnSign*driftAngle
  local slipError=wrapAngle(targetSlipAngle-measuredSlip)
  -- When the predicted centre approaches or crosses the full-body-safe
  -- interval, bias the velocity path decisively back inward while preserving
  -- the requested 39-degree body-to-velocity angle.
  local safePredicted=clamp(predictedLateral,safeMin,safeMax)
  local boundaryError=predictedLateral-safePredicted
  local boundaryCorrection=clamp(
    boundaryError*0.32+tangentLateralVelocity*0.10,-0.35,0.35)
  local clearance=math.min(predictedLateral-safeMin,safeMax-predictedLateral)
  if math.abs(boundaryError)<0.05 and clearance<0.65 then
    boundaryCorrection=clamp(tangentLateralVelocity*0.14,-0.22,0.22)
  end
  pathCorrection=clamp(pathCorrection+boundaryCorrection,-0.22,0.22)
  desiredVelocityAngle=wrapAngle(tangentAngle+pathCorrection)
  -- Body attitude remains locked to the recorded circle tangent. Lateral
  -- recovery changes steering authority, never the requested drift angle.
  desiredBodyAngle=wrapAngle(tangentAngle-turnSign*driftAngle)
  -- Re-evaluate the footprint after the boundary correction changes the
  -- desired body heading; the final safety interval must match the command.
  targetBodyOffset=wrapAngle(desiredBodyAngle-tangentAngle)
  bodyEnvelope=math.max(
    footprintEnvelope(actualBodyOffset),footprintEnvelope(targetBodyOffset))
  safeMin=rawMin+bodyEnvelope
  safeMax=rawMax-bodyEnvelope
  corridorFit=safeMin<safeMax
  if not corridorFit then
    local center=(rawMin+rawMax)*0.5
    safeMin,safeMax=center,center
  end
  headingError=signedAngle(hx,hz,math.sin(desiredBodyAngle),math.cos(desiredBodyAngle))
  -- Recompute the safety decision against the final rotated-body envelope.
  -- Crossing either recorded boundary is forbidden: the safety controller
  -- takes steering authority away from the drift-angle servo and removes gas.
  local safePredictedFinal=clamp(predictedLateral,safeMin,safeMax)
  boundaryError=predictedLateral-safePredictedFinal
  local finalClearance=math.min(
    safePredictedFinal-safeMin,safeMax-safePredictedFinal)
  local currentOutside=p.lateral<safeMin or p.lateral>safeMax
  local predictedOutside=predictedLateral<safeMin or predictedLateral>safeMax
  local boundaryHardRisk=not corridorFit or currentOutside or predictedOutside or
    finalClearance<0.90
  local boundarySteeringActive=boundaryHardRisk or finalClearance<1.50
  -- Positive route lateral means LEFT of the yellow line. Positive steering
  -- turns the velocity vector RIGHT, back toward the line: recovery must use
  -- the SAME sign as lateral error (the previous edge push used the opposite).
  local boundarySteer=clamp(
    boundaryError*0.95-tangentLateralVelocity*0.32,-1.0,1.0)
  local center=(safeMin+safeMax)*0.5
  if finalClearance<1.50 then
    local side=predictedLateral>=center and 1 or -1
    local outwardSpeed=side>0 and math.max(0,tangentLateralVelocity) or
      math.max(0,-tangentLateralVelocity)
    local edgePush=clamp((1.50-finalClearance)*0.55+outwardSpeed*0.12,0,0.85)
    boundarySteer=clamp(boundarySteer+side*edgePush,-1.0,1.0)
  end

  local targetYawRate=speed*curvature
  local yawRateError=targetYawRate-yawRate
  -- Stabilize the requested BODY ATTITUDE, not slip angle alone. The old
  -- slip-only loop saturated steering while yaw rate exceeded the circular
  -- target by almost 10x, producing a stationary donut. Heading error points
  -- toward the desired body orientation; yaw feedback damps excess rotation.
  local steer=clamp(headingError*0.68+yawRateError*0.16,-0.50,0.50)
  if boundarySteeringActive then
    -- Immediate route recovery owns steering before the body reaches the edge.
    if boundaryHardRisk then
      steer=boundarySteer
    else
      steer=clamp(steer*0.25+boundarySteer*0.75,-1.0,1.0)
    end
  end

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
  local brake=0
  if boundarySteeringActive then
    -- Cut drive torque as soon as the predicted body-safe corridor is close.
    gas=0
    if predictedOutside or currentOutside or not corridorFit then
      brake=0.35
    elseif finalClearance<0.55 then
      brake=0.22
    end
  end
  if speed>targetSpeed+2.5 then
    brake=clamp((speed-targetSpeed-2.5)*0.12,0,0.35)
    gas=math.min(gas,0.25)
  end
  -- Enforce the recorded corridor, including a footprint reserve for the
  -- car body at the requested drift angle. Predict the centre's lateral
  -- position before the next control interval; never use a map-edge radius.
  local safeLateral=clamp(predictedLateral,safeMin,safeMax)
  boundaryError=predictedLateral-safeLateral
  local movingOutward=(predictedLateral>safeMax and tangentLateralVelocity>0) or
    (predictedLateral<safeMin and tangentLateralVelocity<0)
  -- Final hard interlock: boundary protection cannot be overridden by the
  -- drift throttle floor, overspeed logic or later control smoothing.
  if boundarySteeringActive then
    gas=0
    if predictedOutside or currentOutside or not corridorFit then
      brake=math.max(brake,0.35)
    elseif finalClearance<0.55 then
      brake=math.max(brake,0.22)
    end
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
  p.safeMin=safeMin
  p.safeMax=safeMax
  p.bodyEnvelope=bodyEnvelope
  p.actualBodyOffset=actualBodyOffset
  p.targetBodyOffset=targetBodyOffset
  p.boundaryError=boundaryError
  p.boundaryHardRisk=boundaryHardRisk
  p.boundarySteeringActive=boundarySteeringActive
  p.boundaryClearance=finalClearance
  p.boundarySteer=boundarySteer
  p.targetAngle=desiredBodyAngle
  p.desiredVelocityAngle=desiredVelocityAngle
  p.pathCorrection=pathCorrection
  p.headingError=headingError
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
    "DRIFT_TEST v=%.2f lateral=%.2f pred_lat=%.2f safe=[%.2f,%.2f] body_env=%.2f boundary_risk=%s boundary_steer_active=%s clearance=%.2f boundary_steer=%.3f body_offset=%.1fdeg target_body_offset=%.1fdeg bound_err=%.2f lat_vel=%.2f slip=%.1fdeg slip_target=%.1fdeg path_corr=%.1fdeg head_err=%.1fdeg body_target=%.1fdeg yaw=%.2f yaw_target=%.2f steer=%.3f gas=%.3f brake=%.3f rear_slip=%.3f slip_valid=%s progress=%.1f stable=%.2f",
    finite(p.speed),finite(p.lateral),finite(p.predictedLateral),finite(p.safeMin),finite(p.safeMax),finite(p.bodyEnvelope),tostring(p.boundaryHardRisk),tostring(p.boundarySteeringActive),finite(p.boundaryClearance),finite(p.boundarySteer),math.deg(finite(p.actualBodyOffset)),math.deg(finite(p.targetBodyOffset)),finite(p.boundaryError),finite(p.lateralVelocity),math.deg(finite(p.slipAngle)),
    math.deg(finite(p.targetSlipAngle)),math.deg(finite(p.pathCorrection)),math.deg(finite(p.headingError)),math.deg(finite(p.targetAngle)),
    finite(p.yawRate),finite(p.targetYawRate),finite(p.steer),finite(p.gas),finite(p.brake),finite(p.rearSlip),
    tostring(p.slipValid),finite(p.progress),finite(p.stable))
end

return Controller
