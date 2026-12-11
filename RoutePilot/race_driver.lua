-- RoutePilot/race_driver.lua
-- Clean-sheet Race controller. Every car keeps native AC physics, engine,
-- gearbox, tyres and collisions; only steering, throttle and brake are commanded.
-- Racing line, limits and traffic plans are rebuilt from measured car state.

local Driver = {}
local Geometry = require("route_geometry")
local Trajectory = require("race_trajectory")
local VehicleModel = require("race_vehicle_model")
local Traffic = require("race_traffic")

local CFG, state, H
local BODY_MARGIN = 0.42
local PLAN_REFRESH = 0.42
local STEER_FILTER_TAU = 0.045
local PROJECTION_REACQUIRE_TIME = 0.22
local MIN_LOOKAHEAD = 8.0
local MAX_LOOKAHEAD = 36.0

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

local function normalize(x, z)
  local length = math.sqrt(x * x + z * z)
  if length < 1e-8 then return 0, 1 end
  return x / length, z / length
end

local function signedAngle(ax, az, bx, bz)
  return math.atan2(ax * bz - az * bx,
    clamp(ax * bx + az * bz, -1, 1))
end

local function smooth01(t)
  t = clamp(t, 0, 1)
  return t * t * (3 - 2 * t)
end

local function ensureGeometry()
  if not state or state.boundsRecorded ~= true then return nil end
  local route = state.routeGeometry
  if route and route.nodeCount == #state.nodes and
      route.loop == (state.loopRoute == true) then
    return route
  end
  route = Geometry.build(state.nodes, state.loopRoute == true, 20)
  state.routeGeometry = route
  state.routeLength = route and route.total or nil
  state.routeMetricCount = #state.nodes
  state.routeMetricLoop = state.loopRoute == true
  return route
end

local function dimensions(car)
  local aabb = car and car.aabbSize
  return math.max(0.65, safe(aabb and aabb.x, 2.0) * 0.5),
    math.max(1.2, safe(aabb and aabb.z, 4.5) * 0.5)
end

local function getCarState(index)
  local p = state.p[index]
  if p then return p end
  p = {
    routeLocked = false, routeProgress = nil, projectionLostTime = 0,
    offTrackT = 0, routeLateral = 0, offsetCurrent = 0,
    steer = 0, gas = 0, brake = 0, targetSpeed = 0,
    trafficLeaderIndex = -1, passLeaderIndex = -1, overtakeSide = 0,
    trafficReason = "CLEAR", planBase = nil, shiftedPlan = nil,
    activePlan = nil, planAge = 999, planBuildSpeed = 0, retireTimer = 0,
    projectionRetryTime = 0, seedAcquireAge = 0, seededAcquisition = false,
    projectionDistance = -1, projectionHeightError = 0, projectionHeadingDot = 1,
    projectionLostReason = "NONE", controlWriteOk = false
  }
  state.p[index] = p
  return p
end

local function segmentBounds(sample)
  local segmentCount = math.max(1, H.segmentCount())
  local segment = clamp(math.floor(safe(sample and sample.seg, 1)), 1, segmentCount)
  local nextSegment = state.loopRoute and
    (segment < segmentCount and segment + 1 or 1) or
    math.min(segment + 1, segmentCount + 1)
  local left0, right0 = H.boundsAt(segment)
  local left1, right1 = H.boundsAt(nextSegment)
  local t = clamp(safe(sample and sample.t), 0, 1)
  return left0 + (left1 - left0) * t,
    right0 + (right1 - right0) * t
end

local function forwardGap(fromS, toS, route)
  local delta = toS - fromS
  if route.loop then
    if delta < 0 then delta = delta + route.total end
    if delta > route.total then delta = delta % route.total end
  end
  return delta
end

local function applySpawnHint(index, p, route)
  local hints = state and state.spawnHints
  local hint = hints and hints[index]
  if not hint then return end
  local progress = Geometry.distanceAt(route, hint.segment, hint.parameter)
  if progress == nil then
    p.spawnSeedError = "INVALID_SEGMENT_PARAMETER"
    hints[index] = nil
    return
  end
  p.routeProgress = progress
  p.routeLocked = true
  p.seededAcquisition = true
  p.seedAcquireAge = 0
  p.projectionLostTime = 0
  p.projectionRetryTime = 0
  p.spawnSeedApplied = true
  p.planBase, p.shiftedPlan, p.activePlan = nil, nil, nil
  hints[index] = nil
  if H and type(H.log) == "function" then
    pcall(H.log, "RACE_ROUTE_SEED_APPLIED id=%d route=%.2f seg=%d t=%.4f",
      index, progress, math.floor(safe(hint.segment, 0)),
      safe(hint.parameter))
  end
end

local function projectionDistanceLimit(projection)
  local left, right = segmentBounds(projection)
  local roadExtent = math.max(math.abs(safe(left)), math.abs(safe(right)))
  return clamp(roadExtent + 12.0, 18.0, 48.0)
end

local function validateProjection(p, projection)
  if not projection then return nil end
  local limit = projectionDistanceLimit(projection)
  if safe(projection.distance, math.huge) > limit then
    p.projectionRejectReason = "DISTANCE"
    p.projectionRejectedDistance = safe(projection.distance, -1)
    return nil
  end
  if math.abs(safe(projection.heightError)) > 12.0 then
    p.projectionRejectReason = "HEIGHT"
    p.projectionRejectedDistance = safe(projection.distance, -1)
    return nil
  end
  if safe(projection.headingDot, 1) < -0.20 then
    p.projectionRejectReason = "DIRECTION"
    p.projectionRejectedDistance = safe(projection.distance, -1)
    return nil
  end
  p.projectionDistanceLimit = limit
  return projection
end

local function progressDelta(fromS, toS, route)
  local delta = toS - fromS
  if route.loop then
    if delta > route.total * 0.5 then delta = delta - route.total end
    if delta < -route.total * 0.5 then delta = delta + route.total end
  end
  return delta
end

local function projectCar(index, car, p, dt, route, updateOffTrack, advanceTimers)
  if not car or not car.position or not route then return nil end
  applySpawnHint(index, p, route)
  local elapsed = math.max(0, safe(dt))
  if advanceTimers == nil then advanceTimers = updateOffTrack == true end
  if advanceTimers then
    p.projectionRetryTime = math.max(0,
      safe(p.projectionRetryTime) - elapsed)
    if p.seededAcquisition then
      p.seedAcquireAge = safe(p.seedAcquireAge) + elapsed
    end
  end

  local speed = math.abs(safe(car.speedMs))
  local hint = p.routeProgress
  local locked = p.routeLocked == true and hint ~= nil
  local projection
  if locked then
    projection = validateProjection(p, Geometry.project(route, car.position,
      hint, car.look, speed, dt, true))
    if not projection then
      if advanceTimers then
        p.projectionLostTime = safe(p.projectionLostTime) + elapsed
      end
      local seedCanReacquire = not p.seededAcquisition or
        safe(p.seedAcquireAge) >= 1.0
      if p.projectionLostTime >= PROJECTION_REACQUIRE_TIME and
          p.projectionRetryTime <= 0 and seedCanReacquire then
        p.projectionLostTime = 0
        local candidate = validateProjection(p, Geometry.project(route,
          car.position, nil, car.look, speed, dt, false))
        if candidate then
          local delta = progressDelta(hint, candidate.s, route)
          local continuityLimit = math.max(30.0, speed * elapsed * 8.0 + 12.0)
          if math.abs(delta) > continuityLimit then
            p.projectionRejectReason = "PROGRESS_JUMP"
            p.projectionRejectedDistance = safe(candidate.distance, -1)
            candidate = nil
          end
        end
        projection = candidate
        if not projection then p.projectionRetryTime = 0.25 end
      end
    end
  elseif p.projectionRetryTime <= 0 then
    projection = validateProjection(p, Geometry.project(route,
      car.position, nil, car.look, speed, dt, false))
    if not projection then p.projectionRetryTime = 0.25 end
  end

  if not projection then
    p.projectionLost = true
    p.projectionLostReason = p.projectionRejectReason or "NO_VALID_PROJECTION"
    p.projectionDistance = safe(p.projectionRejectedDistance, -1)
    if updateOffTrack == true then
      p.offTrackT = safe(p.offTrackT) + elapsed
    end
    return nil
  end

  p.projectionLost = false
  p.projectionLostReason = "NONE"
  p.projectionRejectReason = nil
  p.projectionRejectedDistance = nil
  p.projectionRetryTime = 0
  p.projectionLostTime = 0
  p.projectionDistance = safe(projection.distance, -1)
  p.projectionHeightError = safe(projection.heightError)
  p.projectionHeadingDot = safe(projection.headingDot, 1)
  p.seededAcquisition = false
  p.seedAcquireAge = 0
  p.routeLocked = true
  p.routeProgress = projection.s
  p.segIdx = projection.seg
  p.latOff = projection.lateral
  p.routeLateral = projection.lateral
  p.lastProjection = projection

  local left, right = segmentBounds(projection)
  local halfWidth, halfLength = dimensions(car)
  local hx, hz = normalize(safe(car.look and car.look.x),
    safe(car.look and car.look.z, 1))
  local headingError = signedAngle(hx, hz, projection.tx, projection.tz)
  local bodyEnvelope = halfWidth + BODY_MARGIN +
    halfLength * math.abs(math.sin(headingError))
  if updateOffTrack == true then
    if projection.lateral < left + bodyEnvelope or
        projection.lateral > right - bodyEnvelope then
      p.offTrackT = safe(p.offTrackT) + elapsed
    else
      p.offTrackT = math.max(0, safe(p.offTrackT) - elapsed * 2.0)
    end
  end
  return projection
end

local function carSpeedAlong(car, projection)
  local velocity = car and car.velocity
  if velocity then
    return safe(velocity.x) * projection.tx +
      safe(velocity.z) * projection.tz
  end
  local look = car and car.look
  local headingDot = look and
    (safe(look.x) * projection.tx + safe(look.z) * projection.tz) or 1
  return safe(car and car.speedMs) * headingDot
end

local function makeEntry(index, car, projection, controlled, p, model)
  local halfWidth, halfLength = dimensions(car)
  local velocity = car.velocity
  local lateralSpeed = velocity and
    (safe(velocity.x) * (-projection.tz) + safe(velocity.z) * projection.tx) or 0
  return {
    index = index, car = car, projection = projection,
    controlled = controlled == true, state = p, model = model,
    speedAlong = carSpeedAlong(car, projection),
    lateralSpeed = lateralSpeed,
    halfWidth = halfWidth, halfLength = halfLength
  }
end

local function buildOrShiftPlan(index, car, p, projection, speed, dt, route)
  p.planAge = safe(p.planAge, 999) + math.max(0, dt)
  local advance = p.planBase and
    forwardGap(p.planBase.startProgress, projection.s, route) or 0
  local needsBuild = not p.planBase or p.planBase.route ~= route or
    p.planAge >= PLAN_REFRESH or
    math.abs(speed - safe(p.planBuildSpeed)) > 9.0 or
    advance > math.max(0, safe(p.planBase.length) - 65.0)

  if needsBuild then
    local plan, reason = Trajectory.build(route, projection.s, car, p.model,
      H.boundsAt, H.segmentCount(), projection.lateral, speed)
    p.planAge = 0
    p.planBuildSpeed = speed
    if not plan then
      p.planBase, p.shiftedPlan, p.activePlan = nil, nil, nil
      p.planError = reason or "PLAN_BUILD_FAILED"
      return false
    end
    p.planBase = plan
    advance = 0
    p.planError = nil
  end

  local shifted, reason = Trajectory.shift(p.planBase, advance)
  if not shifted then
    p.planBase, p.shiftedPlan, p.activePlan = nil, nil, nil
    p.planError = reason or "PLAN_SHIFT_FAILED"
    return false
  end
  p.shiftedPlan = shifted
  return true
end

local function releaseControls(index)
  if not ac or type(ac.overrideCarControls) ~= "function" then return end
  local ok, controls = pcall(ac.overrideCarControls, index)
  if not ok or not controls then return end
  controls.combineAxis = true
  controls.steer = math.huge
  controls.gas = 0
  controls.brake = 0
  controls.handbrake = 0
end

local function writeBrake(index, p)
  local ok, controls = pcall(ac.overrideCarControls, index)
  if ok and controls then
    controls.combineAxis = false
    controls.steer = clamp(safe(p.steer), -1, 1)
    controls.gas = 0
    controls.brake = 1
    controls.handbrake = 0
    p.controlWriteOk = true
    p.controlError = nil
    return true
  end
  p.controlWriteOk = false
  p.controlError = ok and "CONTROL_OVERRIDE_RETURNED_NIL" or tostring(controls)
  return false
end

function Driver.setup(config, sharedState, helpers)
  CFG, state, H = config or {}, sharedState, helpers or {}
  if type(ac) ~= "table" or type(ac.overrideCarControls) ~= "function" then
    return false, "CSP_CONTROL_API_UNAVAILABLE"
  end
  if type(H.segmentCount) ~= "function" or type(H.boundsAt) ~= "function" then
    return false, "RACE_ROUTE_HELPERS_UNAVAILABLE"
  end
  if state.boundsRecorded ~= true then
    return false, "RACE_RECORDED_BOUNDARIES_REQUIRED"
  end
  state.p = state.p or {}
  state.trafficObservers = state.trafficObservers or {}
  state.trafficEntries = {}
  state.routeGeometry = nil
  state.routeLength = nil
  if not ensureGeometry() then return false, "ROUTE_GEOMETRY_BUILD_FAILED" end
  return true
end

function Driver.prepareTraffic(sim, driveOrder, dt)
  local route = ensureGeometry()
  if not route or not sim then return end

  local controlled = {}
  for _, index in ipairs(driveOrder or {}) do controlled[index] = true end
  local entries = {}

  -- Include every active car, including a manually driven player car.
  for index = 0, sim.carsCount - 1 do
    local car = ac.getCar(index)
    if car and car.isActive then
      local isControlled = controlled[index] == true
      local p
      if isControlled then
        p = getCarState(index)
        p.model = p.model or VehicleModel.new(index, car)
        VehicleModel.update(index, car, p.model, dt)
      else
        p = state.trafficObservers[index]
        if not p then
          p = {routeLocked = false, routeProgress = nil, projectionLostTime = 0}
          state.trafficObservers[index] = p
        end
      end

      local projection = projectCar(index, car, p, dt, route, false,
        not isControlled)
      if projection then
        local model = isControlled and p.model or nil
        local entry = makeEntry(index, car, projection, isControlled, p, model)
        entries[index] = entry
        if isControlled then
          p.speedAlong = entry.speedAlong
          p.routeLateral = projection.lateral
          p.offsetCurrent = projection.lateral
          buildOrShiftPlan(index, car, p, projection,
            math.max(0, entry.speedAlong), dt, route)
        end
      elseif isControlled then
        p.planBase, p.shiftedPlan, p.activePlan = nil, nil, nil
      end
    end
  end

  state.trafficEntries = entries
  local callbacks = {
    baseOffset = function(index, distanceAhead)
      local p = state.p[index]
      if p and p.shiftedPlan then
        return Trajectory.baseOffsetAt(p.shiftedPlan, distanceAhead)
      end
      local entry = entries[index]
      return entry and entry.projection and entry.projection.lateral or nil
    end,
    safeBounds = function(index, distanceAhead)
      local p = state.p[index]
      if not p or not p.shiftedPlan then return nil, nil end
      return Trajectory.safeBoundsAt(p.shiftedPlan, distanceAhead)
    end
  }

  Traffic.prepare(route, driveOrder, entries, state.p, callbacks, dt)

  for _, index in ipairs(driveOrder or {}) do
    local entry = entries[index]
    local p = state.p[index]
    if entry and p and p.shiftedPlan then
      local function plannedOffset(distanceAhead, baseOffset)
        if p.passState == "PASS" or p.passState == "RETURN" then
          return Traffic.offsetAt(p, distanceAhead, baseOffset)
        end
        return p.routeLateral + (baseOffset - p.routeLateral) *
          smooth01(distanceAhead / 18.0)
      end
      p.activePlan = Trajectory.rebuildPath(p.shiftedPlan, p.model,
        math.max(0, entry.speedAlong), plannedOffset)
      if p.activePlan and p.activePlan.samples[1] then
        p.targetOffset = p.activePlan.samples[1].offset
        p.offsetCurrent = p.targetOffset
      end
    end
  end
end

function Driver.update(index, car, dt)
  if not car or not car.isActive then return end
  local route = ensureGeometry()
  local p = getCarState(index)
  if not route or state.boundsRecorded ~= true then
    p.steer, p.gas, p.brake, p.targetSpeed = 0, 0, 1, 0
    writeBrake(index, p)
    return
  end

  local projection = projectCar(index, car, p, dt, route, true)
  if not projection then
    p.steer, p.gas, p.brake, p.targetSpeed = 0, 0, 1, 0
    writeBrake(index, p)
    return
  end

  local speed = math.max(0, safe(car.speedMs))
  if not p.model then p.model = VehicleModel.new(index, car) end
  VehicleModel.update(index, car, p.model, dt)

  if not p.activePlan or not p.activePlan.samples or #p.activePlan.samples < 3 then
    if not buildOrShiftPlan(index, car, p, projection, speed, dt, route) then
      p.steer, p.gas, p.brake, p.targetSpeed = 0, 0, 1, 0
      writeBrake(index, p)
      return
    end
    p.activePlan = Trajectory.rebuildPath(p.shiftedPlan, p.model, speed,
      function(distanceAhead, baseOffset)
        return p.routeLateral + (baseOffset - p.routeLateral) *
          smooth01(distanceAhead / 18.0)
      end)
  end

  local current = Trajectory.sample(p.activePlan, 0)
  if not current then
    p.steer, p.gas, p.brake, p.targetSpeed = 0, 0, 1, 0
    writeBrake(index, p)
    return
  end

  local lookahead = clamp(7.5 + speed * 0.27, MIN_LOOKAHEAD, MAX_LOOKAHEAD)
  local target = Trajectory.sample(p.activePlan, lookahead) or current
  local headingX, headingZ = normalize(
    safe(car.look and car.look.x), safe(car.look and car.look.z, 1))
  local headingDot = headingX * projection.tx + headingZ * projection.tz
  p.headingDot = headingDot

  local headingError = signedAngle(headingX, headingZ, current.tx, current.tz)
  local lateralError =
    (car.position.x - current.x) * (-current.tz) +
    (car.position.z - current.z) * current.tx
  local betaLeft = -safe(p.model.rearAxleSlip)
  local controlHeadingError = headingError - betaLeft * 0.34
  local curvature = safe(current.curvature)

  local correction = 2.0 * math.sin(controlHeadingError) / lookahead -
    2.0 * lateralError / (lookahead * lookahead)
  local targetDX,targetDZ=target.x-car.position.x,target.z-car.position.z
  local targetDistance=math.max(1.0,math.sqrt(targetDX*targetDX+targetDZ*targetDZ))
  local targetHeadingError=signedAngle(headingX,headingZ,
    targetDX/targetDistance,targetDZ/targetDistance)
  local purePursuitCurvature=2.0*math.sin(targetHeadingError)/targetDistance
  local desiredCurvature=(curvature+correction)*0.78+
    purePursuitCurvature*0.22
  local targetYawRate = speed * desiredCurvature
  local yawError = targetYawRate - safe(p.model.yawRateLeft)
  desiredCurvature = desiredCurvature +
    clamp(yawError * 0.30 / (speed + 4.0), -0.035, 0.035)

  local safeMin, safeMax = current.safeMin, current.safeMax
  local corridorError = 0
  if safeMin and safeMax then
    local clampedLateral = clamp(projection.lateral, safeMin, safeMax)
    corridorError = projection.lateral - clampedLateral
    if math.abs(corridorError) > 0.02 then
      desiredCurvature = desiredCurvature -
        clamp(corridorError * 0.055, -0.15, 0.15)
    end
  end
  desiredCurvature = clamp(desiredCurvature, -0.28, 0.28)

  local roadWheelAngle = math.atan(p.model.wheelbase * desiredCurvature)
  local desiredSteer = clamp(roadWheelAngle /
    math.max(0.12, p.model.maxRoadAngle), -1, 1)
  local steerRate = clamp(5.0 - speed * 0.018, 2.8, 5.0)
  local limitedSteer = safe(p.steer) +
    clamp(desiredSteer - safe(p.steer),
      -steerRate * math.max(0, dt), steerRate * math.max(0, dt))
  local filter = 1.0 - math.exp(-math.max(0, dt) / STEER_FILTER_TAU)
  p.steer = clamp(safe(p.steer) +
    (limitedSteer - safe(p.steer)) * filter, -1, 1)

  local targetSpeed = math.max(0, safe(current.speed))
  if p.followSpeed ~= nil then targetSpeed = math.min(targetSpeed, p.followSpeed) end
  if p.safetySpeed ~= nil then targetSpeed = math.min(targetSpeed, p.safetySpeed) end
  if headingDot < -0.25 and speed > 3.0 then targetSpeed = 0 end
  if car.up and safe(car.up.y, 1) < 0.65 then targetSpeed = 0 end
  if math.abs(corridorError) > 0.4 then targetSpeed = math.min(targetSpeed, 13.0) end
  if safe(p.offTrackT) > 0.15 then targetSpeed = math.min(targetSpeed, 12.0) end
  if safeMax and safeMin and safeMax - safeMin < 0.12 then targetSpeed = 0 end

  local speedError = targetSpeed - speed
  local gas, brake
  if speedError > 0.7 then
    gas = speedError > 2.7 and 1.0 or
      clamp(0.20 + speedError * 0.32, 0.20, 1.0)
    brake = 0
  elseif speedError < -0.45 then
    gas = 0
    local decel = VehicleModel.brakeAccel(p.model, speed)
    brake = clamp((-speedError - 0.25) / math.max(3.0, decel), 0, 1)
  else
    gas = 0.20
    brake = 0
  end
  if targetSpeed <= 0.2 then gas, brake = 0, 1 end
  if headingDot < -0.25 and speed > 3.0 then gas, brake = 0, 1 end
  if car.up and safe(car.up.y, 1) < 0.65 then gas, brake = 0, 1 end

  p.gas, p.brake, p.targetSpeed = gas, brake, targetSpeed
  p.speed = speed
  p.routeProgress = projection.s
  p.latOff = projection.lateral
  p.pathCurvature = curvature
  p.crossTrackError = lateralError
  p.controlWriteOk = false

  local ok, controls = pcall(ac.overrideCarControls, index)
  if ok and controls then
    controls.combineAxis = false
    controls.steer = clamp(p.steer, -1, 1)
    controls.gas = clamp(gas, 0, 1)
    controls.brake = clamp(brake, 0, 1)
    controls.handbrake = 0
    p.controlWriteOk = true
    p.controlError = nil
  else
    p.controlWriteOk = false
    p.controlError = ok and "CONTROL_OVERRIDE_RETURNED_NIL" or tostring(controls)
  end

  p.retireTimer = safe(p.retireTimer) + math.max(0, dt)
  if p.retireTimer >= 1.5 then
    p.retireTimer = 0
    if physics and type(physics.preventAIFromRetiring) == "function" then
      pcall(physics.preventAIFromRetiring, index)
    end
  end
end

function Driver.observePlayer(car, dt, steerInput)
  if not car or not car.isActive then state.playerTelemetry = nil; return end
  local route = ensureGeometry()
  if not route then state.playerTelemetry = nil; return end
  local p = state.playerTelemetry or {
    routeLocked = false, routeProgress = nil, projectionLostTime = 0
  }
  local projection = projectCar(0, car, p, dt or 0.016, route, false, true)
  if projection then
    p.speed = safe(car.speedMs)
    p.steer = safe(steerInput)
    p.targetSpeed = p.speed
    p.gas = safe(car.gas)
    p.brake = safe(car.brake)
    state.playerTelemetry = p
  end
end

function Driver.telemetryLine(index, car, p)
  if not p then return nil end
  return string.format(
    "CAR=%d SPEED=%.2f TARGET=%.2f ROUTE=%.2f LAT=%.2f PROJ_DIST=%.2f PROJ_H=%.2f PROJ_DIR=%.2f LOCK=%d LOST=%d REASON=%s STEER=%.3f GAS=%.2f BRAKE=%.2f CONTROL_OK=%d CONTROL_ERR=%s PLAN_ERR=%s LEADER=%d GAP=%.1f PASS=%s OFFSET=%.2f OFFTRACK=%.2f",
    index, safe(car and car.speedMs), safe(p.targetSpeed),
    safe(p.routeProgress), safe(p.latOff), safe(p.projectionDistance, -1),
    safe(p.projectionHeightError), safe(p.projectionHeadingDot, 1),
    p.routeLocked and 1 or 0, p.projectionLost and 1 or 0,
    tostring(p.projectionLostReason or "NONE"), safe(p.steer),
    safe(p.gas), safe(p.brake), p.controlWriteOk and 1 or 0,
    tostring(p.controlError or "NONE"), tostring(p.planError or "NONE"),
    math.floor(safe(p.trafficLeaderIndex, -1)),
    safe(p.trafficGap, -1), tostring(p.trafficReason or "CLEAR"),
    safe(p.targetOffset), safe(p.offTrackT))
end

function Driver.releaseCar(index)
  if state and state.p then
    local p = state.p[index]
    if p then
      p.planBase, p.shiftedPlan, p.activePlan = nil, nil, nil
      p.passState = "CLEAR"
      p.passLeaderIndex = -1
      p.overtakeSide = 0
      state.p[index] = nil
    end
  end
  releaseControls(index)
end

function Driver.releaseAll()
  if not state or not state.p then return end
  for index in pairs(state.p) do releaseControls(index) end
  state.p = {}
  state.trafficEntries = {}
  state.trafficObservers = {}
end

return Driver
