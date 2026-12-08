-- RoutePilot/driver.lua — v0.9.1 (CSP 0.3.2-preview2)
-- FUNDAMENTAL RETHINK:
--  * The user trace showed ZERO CAR_INIT lines: the main script never adopted
--    the cars (spawn gate blocked driving forever), so the cars drove on the
--    STOCK game AI — that is where the zigzags, burnouts, wall-hunting and
--    ignoring the player came from. The main script now adopts every AI car
--    instantly; this driver only does the driving.
--  * STEERING DEADBAND: on a straight the angle error is tiny — steering 0
--    instead of micro-correcting left/right every frame (zigzag source).
--  * DECISIVE OVERTAKES: side is picked ONCE from the free room and LOCKED
--    for the whole pass; no flapping between sides mid-manoeuvre.
--  * FULL EXIT THROTTLE: no artificial low-speed launch cap; tyre physics and TC manage traction.
--  * Route planned tens of meters ahead (lookahead 14 + 0.8*speed, max 50).

local Driver = {}
local Geometry = require("route_geometry")
local RacingLine = require("racing_line")
local okTrackAnalysis, TrackAnalysis = pcall(require, "track_analysis")
if not okTrackAnalysis or type(TrackAnalysis) ~= "table" or
    type(TrackAnalysis.build) ~= "function" then
  TrackAnalysis = nil
end
local okVehicleLearning, VehicleLearning = pcall(require, "vehicle_learning")
if not okVehicleLearning or type(VehicleLearning) ~= "table" or
    type(VehicleLearning.attach) ~= "function" then
  VehicleLearning = nil
end
local okVehicleDynamics, VehicleDynamics = pcall(require, "vehicle_dynamics")
if not okVehicleDynamics or type(VehicleDynamics) ~= "table" or
    type(VehicleDynamics.measure) ~= "function" then
  VehicleDynamics = nil
end
local CFG, state, H

local BOUND_MARGIN = 0.4
local RESCUE_SPEED = 1.5
local RESCUE_TIME  = 10.0
local OFFTRACK_TIME = 10.0
local STEER_DEAD   = 0.002  -- suppress only sub-resolution steering noise
local EMERGENCY_TARGET_MAX_SPEED = 1.5 -- m/s: emergency sidestep is only for stopped/crawling leaders

-- Race-only pace envelope; geometry and full-car boundary checks stay intact.
-- Per-car grip is learned from stable cornering and reduced faster on tyre slip.
local RACE_PACE = {
  AI_GRIP_MULTIPLIER = 1.50,
  AI_GRIP_RESET = 1.20,
  INITIAL_LATERAL_ACCEL = 13.5,
  CURVE_GRIP_UTILIZATION = 0.95,
  -- Allow up to 1.2 m/s (4.3 km/h) overspeed as coast margin.
  BRAKE_COAST_BAND = 1.20,
  PLANNER_GRIP_SCALE = 1.00,
  -- Longer preview suppresses small path-node zigzags at racing speed and
  -- naturally opens the line before a corner instead of chasing each bend.
  LOOKAHEAD_BASE = 14.0,
  LOOKAHEAD_SPEED = 0.85,
  LOOKAHEAD_MIN = 14.0,
  LOOKAHEAD_MAX = 105.0,
  STABLE_GRIP_LEARN_RATE = 0.014,
  SLIP_GRIP_DROP_PER_SECOND = 0.80,
  SLIP_GRIP_CONFIRM_TIME = 0.25,
  -- Do not choke corner exits on normal tyre slip. Cut torque only when
  -- longitudinal slip is clearly beyond the useful traction window.
  TC_SLIP_START = 0.35,
  TC_SLIP_FULL = 1.00,
  TC_MAX_CUT = 0.28,
  TC_RECOVERY_RATE = 6.00,
  TC_CORNER_CUT = 0.0,
}

local function clamp(v, lo, hi) return math.max(lo, math.min(hi, v)) end
local function lerp(a, b, t) return a + (b - a) * t end
local function normalize2(x, z)
  local l = math.sqrt(x * x + z * z)
  if l < 0.00001 then return 0, 1 end
  return x / l, z / l
end
local function signedAngle(ax, az, bx, bz)
  local dot = clamp(ax * bx + az * bz, -1, 1)
  return math.atan2(ax * bz - az * bx, dot)
end
local function safeNumber(v, fb)
  if type(v) ~= "number" then return fb or 0 end
  if v ~= v or v == math.huge or v == -math.huge then return fb or 0 end
  return v
end
local function carRand(i, s)
  local n = math.sin(i * 127.1 + s * 311.7) * 43758.5453
  return n - math.floor(n)
end

-- CSP exposes model identity through StateCar:id() and StateCar:name().
-- Treating those methods as fields produced "function: 0xff" in the trace and
-- caused the model cache to fall back to dimensions shared by unrelated cars.
local function carStringMethod(car, key)
  if not car then return nil end
  local value = car[key]
  if type(value) == "function" then
    local ok, result = pcall(value, car)
    if ok and type(result) == "string" and result ~= "" then return result end
  elseif type(value) == "string" and value ~= "" then
    return value
  end
  return nil
end

local function buildTrackAnalysis()
  state.trackAnalysis = nil
  if not TrackAnalysis or not state.routeGeometry then return nil end
  local intervals = clamp(math.floor((state.routeLength or 0) / 8.0 + 0.5), 80, 1800)
  local analysis = TrackAnalysis.build(
    state.routeGeometry, Geometry.sample, intervals)
  state.trackAnalysis = analysis
  if not analysis then return nil end

  local counts = analysis.counts or {}
  if H and H.log then
    H.log("RACE_TRACK_ANALYSIS_READY length=%.1f spacing=%.2f samples=%d sections=%d straight=%d gentle=%d sweep=%d corner=%d tight=%d linked=%d loop=%d",
      safeNumber(analysis.total),safeNumber(analysis.spacing),
      math.floor(safeNumber(analysis.count)),#analysis.sections,
      math.floor(safeNumber(counts.STRAIGHT)),
      math.floor(safeNumber(counts.GENTLE)),
      math.floor(safeNumber(counts.SWEEP)),
      math.floor(safeNumber(counts.CORNER)),
      math.floor(safeNumber(counts.TIGHT_CORNER)),
      math.floor(safeNumber(counts.LINKED)),analysis.loop and 1 or 0)
    for _, section in ipairs(analysis.sections) do
      H.log("RACE_TRACK_SECTION id=%d type=%s start=%.1f end=%.1f length=%.1f peak_k=%.5f angle=%.3f net=%.3f direction_changes=%d linked=%d",
        math.floor(safeNumber(section.id)),tostring(section.kind),
        safeNumber(section.startDistance),safeNumber(section.endDistance),
        safeNumber(section.length),safeNumber(section.peakCurvature),
        safeNumber(section.totalAngle),safeNumber(section.netAngle),
        math.floor(safeNumber(section.directionChanges)),
        section.linked and 1 or 0)
    end
  end
  return analysis
end

local function applyRaceAIGrip(carIndex, p, resetCounter)
  if carIndex < 0 or not physics or
      type(physics.setExtraAIGrip) ~= "function" then
    return false
  end
  local ok, err = pcall(physics.setExtraAIGrip, carIndex, RACE_PACE.AI_GRIP_MULTIPLIER)
  if ok then
    p.raceGripApplied = true
    p.raceGripResetCounter = safeNumber(resetCounter)
    if H and H.log then
      H.log("RACE_AI_GRIP id=%d multiplier=%.2f reset=%d",
        carIndex,RACE_PACE.AI_GRIP_MULTIPLIER,
        math.floor(safeNumber(resetCounter)))
    end
    return true
  end
  if H and H.log then
    H.log("RACE_AI_GRIP_FAILED id=%d err=%s",carIndex,tostring(err))
  end
  return false
end

local function buildLearningTrackKey()
  local route=state and state.routeGeometry
  local total=safeNumber(state and state.routeLength)
  if not route or total<50.0 then return "unknown" end
  local hash=5381
  local function mix(value)
    local quantized=math.floor(safeNumber(value)/5.0+0.5)
    hash=(hash*33+quantized+65536)%2147483647
  end
  mix(#(state.nodes or {}))
  mix(total)
  mix(state.loopRoute and 1 or 0)
  for _,fraction in ipairs({0.0,0.25,0.5,0.75}) do
    local sample=Geometry.sample(route,total*fraction)
    if sample then mix(sample.x);mix(sample.z) end
  end
  return tostring(math.floor(hash))
end

function Driver.setup(cfg, st, helpers)
  CFG, state, H = cfg, st, helpers
  state.racingLineTrackPlansByModel = {}
  state.vehicleLearningBestByKey = {}
  state.vehicleLearningBestProfiles = {}
  state.routeGeometry = Geometry.build(state.nodes, state.loopRoute, 8)
  state.routeLength = state.routeGeometry and state.routeGeometry.total or 0
  state.performanceTrackKey = buildLearningTrackKey()
  buildTrackAnalysis()
  if H and H.log then
    H.log("MODEL_PROFILE_TRACK_READY key=%s length=%.1f loop=%d",
      tostring(state.performanceTrackKey),safeNumber(state.routeLength),
      state.loopRoute and 1 or 0)
  end
  state.routeMetricCount = #state.nodes
  state.routeMetricLoop = state.loopRoute
  state.playerTelemetry = nil
  if H and H.log then
    H.log("RACE_PACE_PROFILE ai_grip=%.2f base_lat=%.2f curve_util=%.2f planner_grip=%.2f tc_start=%.2f tc_full=%.2f tc_cut=%.2f tc_recovery=%.2f corner_cut=%.2f",
      RACE_PACE.AI_GRIP_MULTIPLIER,
      math.max(safeNumber(CFG.MAX_LATERAL_ACCEL,12.0),RACE_PACE.INITIAL_LATERAL_ACCEL),
      RACE_PACE.CURVE_GRIP_UTILIZATION,RACE_PACE.PLANNER_GRIP_SCALE,
      RACE_PACE.TC_SLIP_START,RACE_PACE.TC_SLIP_FULL,
      RACE_PACE.TC_MAX_CUT,RACE_PACE.TC_RECOVERY_RATE,RACE_PACE.TC_CORNER_CUT)
  end
end

local function refreshRouteMetrics()
  if state.routeGeometry and state.routeMetricCount == #state.nodes and
     state.routeMetricLoop == state.loopRoute then return end
  state.routeGeometry = Geometry.build(state.nodes, state.loopRoute, 8)
  state.routeLength = state.routeGeometry and state.routeGeometry.total or 0
  local previousTrackKey=state.performanceTrackKey
  state.performanceTrackKey=buildLearningTrackKey()
  if previousTrackKey~=state.performanceTrackKey then
    if H and H.log then
      H.log("MODEL_PROFILE_TRACK_CHANGED previous=%s current=%s",
        tostring(previousTrackKey),tostring(state.performanceTrackKey))
    end
    for _,p in pairs(state.p or {}) do
      p.performanceTrialActive=false
      p.learningStore=nil
      p.learningProfileKey=nil
      p.learningTrackKey=nil
    end
  end
  buildTrackAnalysis()
  state.racingLineTrackPlansByModel = {}
  state.routeMetricCount = #state.nodes
  state.routeMetricLoop = state.loopRoute
  state.playerTelemetry = nil
  for _, p in pairs(state.p) do
    p.routeLocked = false
    p.routeProgress = nil
    p.racingPlan = nil
    p.racingPlanGlobal = false
  end
end

local INITIAL_PROJECTION_MAX = 8.0
local function initialProjectionValid(result, heading)
  if not result or safeNumber(result.distance, math.huge) > INITIAL_PROJECTION_MAX then
    return false
  end
  if heading then
    local hx,hz=normalize2(heading.x,heading.z)
    if hx*result.tx+hz*result.tz < -0.15 then return false end
  end
  return true
end

local function routeProjection(car, hintSeg, allowGlobal, hintProgress, speed, dt, recovery)
  refreshRouteMetrics()
  if not state.routeGeometry then return nil end
  local locked=allowGlobal ~= true and hintProgress ~= nil
  local projectionSpeed=speed or safeNumber(car.speedMs)
  local projectionDt=dt or 0.05
  local result = Geometry.project(state.routeGeometry, car.position,
    hintProgress, car.look, projectionSpeed, projectionDt, locked)
  if not result and locked then
    -- A temporary local-window miss must not turn into a full-brake command.
    -- Reacquire globally only when the candidate is nearby, heading-compatible
    -- and topologically close to the last known route progress.
    local candidate=Geometry.project(state.routeGeometry,car.position,nil,
      car.look,projectionSpeed,projectionDt,false)
    if candidate and candidate.distance<=12.0 then
      local hx,hz=normalize2(car.look.x,car.look.z)
      local alignment=hx*candidate.tx+hz*candidate.tz
      local delta=candidate.s-hintProgress
      if state.loopRoute then
        local total=state.routeLength or 0
        if total>0 and delta>total*0.5 then delta=delta-total end
        if total>0 and delta< -total*0.5 then delta=delta+total end
      end
      local continuityLimit=math.max(15.0,projectionSpeed*projectionDt*4.0+8.0)
      if alignment>=-0.05 and math.abs(delta)<=continuityLimit then
        result=candidate
      end
    end
  end
  if not result then return nil end
  if recovery and safeNumber(result.distance,math.huge)>100.0 then return nil end
  if not locked and not recovery and not initialProjectionValid(result,car.look) then return nil end
  return result.s, result.lateral, result.seg, result.t, result.distance,
    result.tx, result.tz
end

-- Signed distance from own progress to another car. Positive means ahead.
local function routeGap(ownProgress, otherProgress)
  local gap = otherProgress - ownProgress
  local total = state.routeLength or 0
  if state.loopRoute and total > 0 then
    if gap > total * 0.5 then gap = gap - total end
    if gap < -total * 0.5 then gap = gap + total end
  end
  return gap
end

local function nominalRaceGrip()
  return clamp(
    math.max(safeNumber(CFG and CFG.MAX_LATERAL_ACCEL,12.0),
      RACE_PACE.INITIAL_LATERAL_ACCEL)*RACE_PACE.AI_GRIP_MULTIPLIER,
    10.0,20.0)
end

local function effectiveRaceGrip(p)
  -- A few observations must not lower the speed planner's grip envelope.
  -- Require the same minimum calibration count used by the persistent profile.
  if p and safeNumber(p.lateralGripSamples)>=8 then
    return clamp(safeNumber(p.lateralAccelLimit,nominalRaceGrip()),7.5,20.0)
  end
  return nominalRaceGrip()
end

local function newPersonality(carIndex, car)
  -- No artificial cruise-speed ceiling: the route planner and vehicle physics
  -- determine speed. Curvature and measured braking capability remain limits.
  local p = {
    segIdx = 1, cruiseSpeed = math.huge,
    learningTracked = true,
    -- Begin with the configured nominal braking value, not an optimistic
    -- common 1.20x guess. The first valid brake event learns this car's limit.
    brakeAccelEstimate = clamp(safeNumber(CFG.BRAKE_ACCEL,8.5)*0.82,5.0,9.5),
    brakeConfidence = 0.0, brakeLearningSamples = 0,
    brakeLearningWindow = nil, brakeWindowLatched = false,
    accelEstimate = 4.0, accelBands = {}, accelBandSamples = {},
    accelLearningWindow = nil,
    steerCurvaturePrior = 1.0 / math.max(1.0,safeNumber(CFG.CURVATURE_STEER_GAIN,4.5)),
    steerCurvaturePerInput = 1.0 / math.max(1.0,safeNumber(CFG.CURVATURE_STEER_GAIN,4.5)),
    steerResponseSamples = 0, steerResponseConfidence = 0.0,
    steerRateCapability = safeNumber(CFG.STEER_RATE,4.5),
    steerRateLearningSamples = 0,
    oversteerRisk = 0.0, wheelspinRisk = 0.0, wheelspinState = "UNKNOWN",
    wheelspinSlipStart = RACE_PACE.TC_SLIP_START,
    wheelspinLearningSamples = 0,
    -- Start from a neutral physical prior, then learn toward the measured
    -- AI-grip-adjusted limit from clean cornering and confirmed tyre slip.
    lateralAccelLimit = nominalRaceGrip(),
    lateralGripSamples = 0,
    lateralGripPersisted = nominalRaceGrip(),
    previousSpeed = nil, playerAutopilot = carIndex == 0,
    steer = 0, steerFiltered = 0, gas = 0, brake = 0,
    vehicleDynamicsState = VehicleDynamics and VehicleDynamics.newState() or nil,
    raceGripApplied = false, raceGripResetCounter = 0,
    carIndex = carIndex,
    modelId = carStringMethod(car,"id"),
    tractionType = type(car and car.tractionType)=="number" and car.tractionType or -1,
    vehicleMass = safeNumber(car and car.mass),
    slipAngle = 0, lateralAccel = 0, lateralAccelG = 0,
    lateralAccelSource = "UNAVAILABLE", yawRate = 0,
    previousFx = nil, previousFz = nil,
    lateralVelocityFiltered = 0,
    yawRateFiltered = 0,
    raceOffsetRaw = 0, raceOffsetCurrent = 0,
    pursuitCurvature = 0, boundarySteer = 0, lookahead = 0,
    stuck = 0, blockedT = 0,
    lineDist = 0, latOff = 0, targetSpeed = 0,
    overtakeSide = 0, passTargetIndex = nil, retireT = 2.0,
    trafficPriority = 0, coordinatedLane = nil, homeLane = nil,
    coordinatorOffset = nil, coordinatorTargetLane = nil,
    coordinatorFromLane = nil, coordinatorChangeT = 0,
    yieldingFor = nil, coordinatorReturn = false,
    emergencyEscape = false, emergencyTargetOffset = nil,
    emergencyObstacleIndex = nil, emergencySteerFullLock = false,
    routeTravelSign = 1, emergencyBlockedByOncoming = false,
    headOnWaitLogged = false, headOnEvasionLogged = false,
  }
  if VehicleLearning then
    local attachOK,profileKey,loaded,attachError=pcall(
      VehicleLearning.attach,p,car,state.performanceTrackKey)
    if attachOK and type(profileKey)=="string" then
      p.learningProfileKey=profileKey
      p.learningTrackKey=state.performanceTrackKey
      p.learningModelKey=tostring(p.modelId or carStringMethod(car,"name") or "UNKNOWN")
      p.learningTracked=true
      local best=safeNumber(p.bestStablePace)
      local previousBest=safeNumber(state.vehicleLearningBestByKey[profileKey])
      if best>0 and (previousBest<=0 or best<previousBest) then
        state.vehicleLearningBestByKey[profileKey]=best
      end
      if not state.vehicleLearningBestProfiles[profileKey] then
        state.vehicleLearningBestProfiles[profileKey]=VehicleLearning.capture(p)
      end
      local accelSamples=0
      for i=1,6 do accelSamples=accelSamples+safeNumber(p.accelBandSamples[i]) end
      H.log("VEHICLE_LEARNING_PROFILE id=%d model=%s key=%s track=%s file=%s loaded=%d best_lap=%.3f best_pace=%.6f accel_samples=%d brake_samples=%d steer_samples=%d grip_samples=%d steer_rate=%.2f wheelspin_start=%.3f",
        carIndex,tostring(p.learningModelKey),profileKey,
        tostring(state.performanceTrackKey),tostring(p.learningFilePath or "NONE"),loaded and 1 or 0,
        safeNumber(p.bestStableLapTime),safeNumber(p.bestStablePace),
        math.floor(accelSamples),math.floor(safeNumber(p.brakeLearningSamples)),
        math.floor(safeNumber(p.steerResponseSamples)),
        math.floor(safeNumber(p.lateralGripSamples)),
        safeNumber(p.steerRateCapability,CFG.STEER_RATE),
        safeNumber(p.wheelspinSlipStart,RACE_PACE.TC_SLIP_START))
    else
      p.learningTracked=true
      H.log("VEHICLE_LEARNING_PROFILE_FAILED id=%d model=%s err=%s",
        carIndex,tostring(p.modelId or "UNKNOWN"),
        tostring(attachOK and attachError or profileKey))
    end
  end
  local spawnHint=state.spawnHints and state.spawnHints[carIndex]
  if spawnHint and state.routeGeometry then
    local seededProgress=Geometry.distanceAt(
      state.routeGeometry,spawnHint.segment,spawnHint.parameter)
    if seededProgress~=nil then
      p.routeProgress=seededProgress
      p.routeLocked=true
      p.spawnSeeded=true
      p.segIdx=spawnHint.segment
      H.log("ROUTE_SEED id=%d seg=%d t=%.3f progress=%.2f",
        carIndex,spawnHint.segment,spawnHint.parameter,seededProgress)
    else
      H.log("ROUTE_SEED_FAILED id=%d seg=%d t=%.3f",
        carIndex,spawnHint.segment,spawnHint.parameter)
    end
    state.spawnHints[carIndex]=nil
  end
  state.p[carIndex] = p
  if carIndex > 0 then applyRaceAIGrip(carIndex,p,0) end
  H.log("CAR_INIT id=%d model=%s drive=%d mass=%.0f lane=LEFT cruise=PHYSICS_LIMITED brake_init=%.2f",
    carIndex,tostring(p.modelId or "UNKNOWN"),math.floor(safeNumber(p.tractionType,-1)),
    safeNumber(p.vehicleMass),safeNumber(p.brakeAccelEstimate))
end

local function readVehicleDynamics(car, p, dt)
  local v = car.velocity
  local look = car.look
  local fx, fz = normalize2(look.x, look.z)
  local rx, rz = fz, -fx
  local vx, vz = safeNumber(v.x), safeNumber(v.z)
  local longVel = vx * fx + vz * fz
  local latVel = vx * rx + vz * rz
  p.slipAngle = math.atan2(latVel, math.max(0.5, longVel))
  p.yawRate = 0
  if p.previousFx and dt > 0.0001 then
    p.yawRate = signedAngle(p.previousFx, p.previousFz, fx, fz) / dt
  end
  if VehicleDynamics then
    p.vehicleDynamicsState = p.vehicleDynamicsState or VehicleDynamics.newState()
    local measured = VehicleDynamics.measure(car, p.vehicleDynamicsState)
    if measured then
      p.frontAxleSlip = measured.frontAxleAngle
      p.rearAxleSlip = measured.rearAxleAngle
      p.frontTireSlipDeg = measured.frontSlipDeg
      p.rearTireSlipDeg = measured.rearSlipDeg
      p.frontNdSlip = measured.frontNdSlip
      p.rearNdSlip = measured.rearNdSlip
      p.measuredYawRate = measured.yawRate
      p.measuredWheelbase = measured.wheelbase
      p.measuredSteerLock = measured.steerLockDeg
      p.vehicleDynamicsValid = true
    else
      p.vehicleDynamicsValid = false
      p.frontAxleSlip,p.rearAxleSlip=0,0
      p.frontTireSlipDeg,p.rearTireSlipDeg=0,0
      p.frontNdSlip,p.rearNdSlip=0,0
      p.measuredYawRate=nil
    end
  end
  local speed = math.max(0, safeNumber(car.speedMs, longVel))
  -- CSP StateCar.acceleration is expressed in G; its X component is the
  -- lateral acceleration in the car's local frame. Do not infer tyre load
  -- from yawRate*speed: while sliding, that kinematic proxy can greatly
  -- exceed the acceleration the tyres are actually producing.
  local acceleration=car.acceleration
  local lateralG=acceleration and acceleration.x
  if type(lateralG)=="number" and lateralG==lateralG and
      lateralG~=math.huge and lateralG~=-math.huge then
    p.lateralAccelG=lateralG
    p.lateralAccel=clamp(math.abs(lateralG)*9.80665,0,50.0)
    p.lateralAccelSource="CSP_ACCEL_X"
  else
    p.lateralAccelG=0
    p.lateralAccel=0
    p.lateralAccelSource="UNAVAILABLE"
  end
  -- Use measured axle tyre slip when CSP physics data is available; retain
  -- the body-velocity estimate as a fallback for cars without wheel telemetry.
  local frontSlipAngle=math.rad(safeNumber(p.frontTireSlipDeg))
  local rearSlipAngle=math.rad(safeNumber(p.rearTireSlipDeg))
  local measuredTireSlip=math.max(math.abs(frontSlipAngle),math.abs(rearSlipAngle))
  local combinedSlip=math.max(math.abs(safeNumber(p.slipAngle)),measuredTireSlip)
  if p.learningTracked then
  -- Calibrate the vehicle in clean operating windows. Each accepted sample is
  -- tied to the actual control command and measured vehicle response; a single
  -- noisy frame can never redefine a performance limit.
  local previousSpeed=p.previousSpeed
  local brakeCommand=clamp(safeNumber(p.brake),0,1)

  -- Lateral envelope: raise the estimate from stable loaded corners, lower it
  -- only after sustained tyre/body slip proves the previous limit was too high.
  local grip=clamp(safeNumber(p.lateralAccelLimit,CFG.MAX_LATERAL_ACCEL),7.5,20.0)
  local lateralSlipActive=combinedSlip>math.rad(10.0)
  -- Do not learn tyre capability from a spin, recovery, off-track event or
  -- large body rotation: those are controller/path failures, not grip tests.
  local controlledGripSlip=lateralSlipActive and speed>10.0 and
    math.abs(safeNumber(p.slipAngle))<math.rad(12.0) and
    safeNumber(p.oversteerRisk)<0.25 and
    safeNumber(p.wheelSlip)<0.45 and
    not p.offTrackRecovering and safeNumber(p.offTrackT)<=0.05
  if controlledGripSlip then
    p.lateralGripSlipTime=safeNumber(p.lateralGripSlipTime)+math.max(0,dt)
    p.lateralGripSlipPeak=math.max(
      safeNumber(p.lateralGripSlipPeak),safeNumber(p.lateralAccel))
  else
    p.lateralGripSlipTime=math.max(0,
      safeNumber(p.lateralGripSlipTime)-math.max(0,dt)*1.5)
    if p.lateralGripSlipTime<=0.02 then
      p.lateralGripSlipPeak=0
      p.lateralGripSlipLatched=false
    end
  end

  local cleanCorner=speed>10.0 and math.abs(safeNumber(p.steer))>0.06 and
    brakeCommand<0.15 and p.lateralAccel>4.0 and
    combinedSlip<math.rad(8.0) and
    math.abs(safeNumber(p.wheelSlip))<0.22 and
    safeNumber(p.oversteerRisk)<0.20
  local gripSample=false
  if lateralSlipActive then
    p.lateralGripSampleTimer=0
    -- A slide is a single event, not a stream of independent grip samples.
    -- Use the peak load at slip onset; post-breakaway lateral force is already
    -- collapsing and must never be mistaken for the tyre's maximum grip.
    if p.lateralGripSlipTime>=0.20 and not p.lateralGripSlipLatched then
      p.lateralGripSlipLatched=true
      local peak=safeNumber(p.lateralGripSlipPeak)
      if peak>=grip*0.72 then
        local observedLimit=clamp(peak/1.06,math.max(7.5,grip*0.75),grip)
        if observedLimit<grip then
          grip=lerp(grip,observedLimit,0.10)
          p.lateralGripSamples=safeNumber(p.lateralGripSamples)+1
          gripSample=true
          if H and H.log then
            H.log("RACE_GRIP_SLIP_SAMPLE id=%d model=%s peak=%.2f estimate=%.2f applied=%.2f",
              math.floor(safeNumber(p.carIndex,-1)),tostring(p.modelId or "UNKNOWN"),
              peak,observedLimit,grip)
          end
        end
      elseif H and H.log then
        H.log("RACE_GRIP_SLIP_SAMPLE_REJECTED id=%d model=%s peak=%.2f required=%.2f",
          math.floor(safeNumber(p.carIndex,-1)),tostring(p.modelId or "UNKNOWN"),
          peak,grip*0.72)
      end
    end
  elseif cleanCorner and safeNumber(p.lateralGripSlipTime)<=0.02 then
    p.lateralGripSampleTimer=safeNumber(p.lateralGripSampleTimer)+dt
    if p.lateralGripSampleTimer>=0.10 then
      p.lateralGripSampleTimer=p.lateralGripSampleTimer-0.10
      p.lateralGripSamples=safeNumber(p.lateralGripSamples)+1
      gripSample=true
      local observedLimit=clamp(p.lateralAccel/0.93,7.5,20.0)
      if observedLimit>grip then
        grip=lerp(grip,observedLimit,clamp(dt*1.0,0.01,0.05))
      end
    end
  else
    p.lateralGripSampleTimer=0
  end

  if VehicleLearning and gripSample and
      p.lateralGripSamples>=8 and
      math.abs(grip-safeNumber(p.lateralGripPersisted,grip))>=0.20 then
    p.lateralGripPersisted=grip
    if H and H.log then
      H.log("RACE_LIMIT_CANDIDATE channel=LATERAL id=%d model=%s limit=%.2f slip_deg=%.1f samples=%d persistence=BEST_STABLE_RUN_ONLY",
        math.floor(safeNumber(p.carIndex,-1)),tostring(p.modelId or "UNKNOWN"),
        grip,math.deg(combinedSlip),
        math.floor(safeNumber(p.lateralGripSamples)))
    end
  end

  if previousSpeed~=nil and dt>0.002 then
    -- Brake capability is estimated from a multi-frame pressure/deceleration
    -- window on a nearly straight section. The estimate is normalized to
    -- full pedal, then used by the complete-lap backward braking pass.
    if brakeCommand<0.08 then
      p.brakeWindowLatched=false
      p.brakeLearningWindow=nil
    elseif not p.brakeWindowLatched and
        (brakeCommand>=0.30 or p.brakeLearningWindow~=nil) then
      local window=p.brakeLearningWindow
      if not window then
        window={startSpeed=previousSpeed,elapsed=0,brakeIntegral=0,
          lateralIntegral=0,longitudinalIntegral=0,samples=0}
      end
      window.elapsed=window.elapsed+dt
      window.brakeIntegral=window.brakeIntegral+brakeCommand*dt
      window.lateralIntegral=window.lateralIntegral+
        math.abs(safeNumber(p.lateralAccel))*dt
      local longitudinalG=acceleration and acceleration.z
      if type(longitudinalG)=="number" and longitudinalG==longitudinalG and
          longitudinalG~=math.huge and longitudinalG~=-math.huge then
        window.longitudinalIntegral=window.longitudinalIntegral+
          math.max(0,-longitudinalG*9.80665)*dt
      end
      window.samples=window.samples+1

      if window.elapsed>=0.20 and window.samples>=8 then
        local averageCommand=window.brakeIntegral/window.elapsed
        local averageLateral=window.lateralIntegral/window.elapsed
        local measuredDecel=(window.startSpeed-speed)/window.elapsed
        local averageLongitudinal=window.longitudinalIntegral/window.elapsed
        if averageLateral<3.0 and averageCommand>=0.70 and
            measuredDecel>=1.00 and measuredDecel<=20.0 then
          local deceleration=measuredDecel
          if averageLongitudinal>0.3 and
              math.abs(averageLongitudinal-measuredDecel)<
                math.max(1.5,measuredDecel*0.40) then
            deceleration=(measuredDecel+averageLongitudinal)*0.5
          end
          local estimate=clamp(
            (deceleration-0.20)/math.max(0.70,averageCommand),5.0,20.0)
          local previous=clamp(
            safeNumber(p.brakeAccelEstimate,CFG.BRAKE_ACCEL),5.0,20.0)
          local firstSample=safeNumber(p.brakeLearningSamples)==0
          -- A single braking event may contain ABS, load-transfer or surface
          -- effects. Bound its influence and let repeated hard stops converge.
          local eventBound=previous*0.12
          estimate=clamp(estimate,previous-eventBound,previous+eventBound)
          local alpha=firstSample and 0.30 or
            (estimate<previous and 0.12 or 0.08)
          p.brakeAccelEstimate=lerp(previous,estimate,alpha)
          p.brakeLearningSamples=safeNumber(p.brakeLearningSamples)+1
          p.brakeConfidence=math.min(1.0,
            safeNumber(p.brakeConfidence)+(firstSample and 0.35 or 0.15))
          if H and H.log then
            H.log("RACE_LIMIT_LEARNED channel=BRAKE id=%d model=%s pedal=%.3f measured=%.2f full_pedal=%.2f confidence=%.2f samples=%d",
              math.floor(safeNumber(p.carIndex,-1)),
              tostring(p.modelId or "UNKNOWN"),averageCommand,
              measuredDecel,p.brakeAccelEstimate,p.brakeConfidence,
              math.floor(safeNumber(p.brakeLearningSamples)))
          end
        elseif H and H.log then
          local reason=averageLateral>=3.0 and "LATERAL_LOAD" or
            (averageCommand<0.70 and "BRAKE_PRESSURE_LOW" or
            (measuredDecel<1.00 and "WEAK_DECEL" or "INVALID_DECEL"))
          H.log("BRAKE_CAPABILITY_REJECTED id=%d model=%s reason=%s pedal=%.3f decel=%.2f lateral=%.2f",
            math.floor(safeNumber(p.carIndex,-1)),
            tostring(p.modelId or "UNKNOWN"),reason,averageCommand,
            measuredDecel,averageLateral)
        end
        p.brakeWindowLatched=true
        p.brakeLearningWindow=nil
      elseif window.elapsed>0.42 then
        p.brakeWindowLatched=true
        p.brakeLearningWindow=nil
      else
        p.brakeLearningWindow=window
      end
    end

    -- Measure maximum straight-line acceleration under full throttle. A
    -- window can cross a speed-band boundary; it is assigned by mean speed
    -- after measurement, so bins cannot silently reset the first test.
    local accelEligible=speed>2.0 and
      safeNumber(p.gas)>=0.94 and safeNumber(p.gasDemand)>=0.96 and
      safeNumber(p.tractionScale,1.0)>=0.96 and brakeCommand<0.06 and
      p.lateralAccel<2.8 and combinedSlip<math.rad(7.0) and
      safeNumber(p.wheelSlip)<0.18 and
      safeNumber(p.oversteerRisk)<0.16 and
      math.abs(safeNumber(p.steer))<0.14 and
      math.abs(safeNumber(p.pathCurvature))<0.0018
    if accelEligible then
      local window=p.accelLearningWindow
      if not window then
        window={startSpeed=previousSpeed,elapsed=0,
          longitudinalIntegral=0,samples=0}
      end
      window.elapsed=window.elapsed+dt
      window.samples=window.samples+1
      local longitudinalG=acceleration and acceleration.z
      if type(longitudinalG)=="number" and longitudinalG==longitudinalG and
          longitudinalG~=math.huge and longitudinalG~=-math.huge then
        window.longitudinalIntegral=window.longitudinalIntegral+
          math.max(0,longitudinalG*9.80665)*dt
      end
      if window.elapsed>=0.30 and window.samples>=7 then
        local measured=(speed-window.startSpeed)/window.elapsed
        local averageLongitudinal=window.longitudinalIntegral/window.elapsed
        if averageLongitudinal>0.25 and
            math.abs(averageLongitudinal-measured)<
              math.max(1.5,measured*0.45) then
          measured=(measured+averageLongitudinal)*0.5
        end
        if measured>=0.25 and measured<=12.0 then
          local meanSpeed=(window.startSpeed+speed)*0.5
          local band=VehicleLearning and VehicleLearning.speedBand(meanSpeed) or 1
          local old=safeNumber(p.accelBands[band])
          local samples=safeNumber(p.accelBandSamples[band])
          -- Full-throttle observations approach the measured maximum. A
          -- capability that falls is corrected faster than one that rises.
          local estimate=measured*0.98
          local alpha=old<=0 and 0.30 or
            (estimate<old and 0.10 or 0.06)
          estimate=old<=0 and estimate or lerp(old,estimate,alpha)
          p.accelBands[band]=estimate
          p.accelBandSamples[band]=samples+1
          p.accelEstimate=estimate
          if H and H.log then
            H.log("RACE_LIMIT_LEARNED channel=ACCEL id=%d model=%s band=%d mean_speed=%.1f measured=%.2f usable=%.2f samples=%d",
              math.floor(safeNumber(p.carIndex,-1)),
              tostring(p.modelId or "UNKNOWN"),band,meanSpeed,
              measured,estimate,math.floor(samples+1))
          end
        elseif H and H.log then
          H.log("ACCEL_CAPABILITY_REJECTED id=%d model=%s measured=%.2f",
            math.floor(safeNumber(p.carIndex,-1)),
            tostring(p.modelId or "UNKNOWN"),measured)
        end
        p.accelLearningWindow=nil
      elseif window.elapsed>0.65 then
        p.accelLearningWindow=nil
      else
        p.accelLearningWindow=window
      end
    else
      p.accelLearningWindow=nil
    end
  end

  if VehicleLearning then
    p.accelEstimate=VehicleLearning.accelerationFor(p,speed)
  end

  -- A compact live report makes it possible to distinguish a loaded profile
  -- from a vehicle which has not yet produced valid samples.
  p.learningStatusTimer=safeNumber(p.learningStatusTimer)+math.max(0,dt)
  if p.learningStatusTimer>=2.0 then
    p.learningStatusTimer=p.learningStatusTimer-2.0
    if H and H.log then
      H.log("VEHICLE_PERFORMANCE_ENVELOPE id=%d model=%s accel=%.2f/%.2f/%.2f/%.2f/%.2f/%.2f brake=%.2f grip=%.2f steer_gain=%.4f steer_rate=%.2f slip_limit=%.3f accel_samples=%d brake_samples=%d steer_samples=%d grip_samples=%d",
        math.floor(safeNumber(p.carIndex,-1)),tostring(p.modelId or "UNKNOWN"),
        safeNumber(p.accelBands[1]),safeNumber(p.accelBands[2]),
        safeNumber(p.accelBands[3]),safeNumber(p.accelBands[4]),
        safeNumber(p.accelBands[5]),safeNumber(p.accelBands[6]),
        safeNumber(p.brakeAccelEstimate),safeNumber(grip),
        safeNumber(p.steerCurvaturePerInput),
        safeNumber(p.steerRateCapability,CFG.STEER_RATE),
        safeNumber(p.wheelspinSlipStart),
        math.floor((safeNumber(p.accelBandSamples[1])+safeNumber(p.accelBandSamples[2])+
          safeNumber(p.accelBandSamples[3])+safeNumber(p.accelBandSamples[4])+
          safeNumber(p.accelBandSamples[5])+safeNumber(p.accelBandSamples[6]))),
        math.floor(safeNumber(p.brakeLearningSamples)),
        math.floor(safeNumber(p.steerResponseSamples)),
        math.floor(safeNumber(p.lateralGripSamples)))
    end
  end

  -- Identify each car's steering authority from clean, settled cornering.
  -- Samples containing heavy tyre slip, braking or wheelspin are discarded:
  -- those describe lost grip, not the steering system's response.
  local measuredYaw=p.vehicleDynamicsValid and
    -safeNumber(p.measuredYawRate) or safeNumber(p.yawRate)
  local frontSlipForSteer=math.abs(math.rad(safeNumber(p.frontTireSlipDeg)))
  local rearSlipForSteer=math.abs(math.rad(safeNumber(p.rearTireSlipDeg)))
  local bodySlipForSteer=math.abs(safeNumber(p.slipAngle))
  local tireSlipForSteer=math.max(frontSlipForSteer,rearSlipForSteer)
  local steerCommand=math.abs(safeNumber(p.steer))
  local steerLearningGripCeiling=math.max(14.0,
    safeNumber(p.lateralAccelLimit,14.0)*0.92)
  if speed>12.0 and steerCommand>0.07 and brakeCommand<0.15 and
      p.lateralAccel>1.0 and p.lateralAccel<steerLearningGripCeiling and
      bodySlipForSteer<0.13 and tireSlipForSteer<math.rad(12.0) and
      safeNumber(p.wheelSlip)<0.30 then
    local response=math.abs(measuredYaw)/math.max(8.0,speed)/steerCommand
    local responsePrior=clamp(safeNumber(p.steerCurvaturePrior,
      1.0/math.max(1.0,CFG.CURVATURE_STEER_GAIN)),0.035,0.65)
    response=clamp(response,responsePrior*0.65,responsePrior*1.45)
    if response>=0.035 and response<=0.65 then
      local previous=safeNumber(p.steerCurvaturePerInput,
        1.0/math.max(1.0,CFG.CURVATURE_STEER_GAIN))
      local alpha=clamp(dt*2.0,0.01,0.06)
      p.steerCurvaturePerInput=lerp(previous,response,alpha)
      p.steerResponseSamples=safeNumber(p.steerResponseSamples)+1
      p.steerResponseConfidence=math.min(1.0,
        safeNumber(p.steerResponseSamples)/60.0)
      local samples=math.floor(p.steerResponseSamples)
      if H and H.log and (samples==1 or samples%30==0) then
        H.log("RACE_LIMIT_LEARNED channel=STEER id=%d model=%s response=%.4f samples=%d confidence=%.2f body_slip_deg=%.2f speed=%.1f",
          math.floor(safeNumber(p.carIndex,-1)),
          tostring(p.modelId or "UNKNOWN"),p.steerCurvaturePerInput,
          samples,p.steerResponseConfidence,math.deg(bodySlipForSteer),speed)
      end
    end
  end

  p.lateralAccelLimit=grip
  end -- p.learningTracked

  p.previousSpeed=speed
  p.previousFx,p.previousFz=fx,fz
  return speed, fx, fz
end

local function smoothedRouteCurvature(route, progress, distance, centerSample)
  local before=Geometry.sample(route,progress+distance-5.0)
  local after=Geometry.sample(route,progress+distance+5.0)
  if before and centerSample and after then
    return (math.abs(safeNumber(before.k))+
      2.0*math.abs(safeNumber(centerSample.k))+
      math.abs(safeNumber(after.k)))*0.25
  end
  return math.abs(safeNumber(centerSample and centerSample.k))
end

local function smoothedPlanCurvature(plan, distance, centerSample)
  local before=RacingLine.sample(plan,distance-5.0)
  local after=RacingLine.sample(plan,distance+5.0)
  if before and centerSample and after then
    return (math.abs(safeNumber(before.k))+
      2.0*math.abs(safeNumber(centerSample.k))+
      math.abs(safeNumber(after.k)))*0.25
  end
  return math.abs(safeNumber(centerSample and centerSample.k))
end

local function ensureRaceSpeedProfile(p,plan)
  if not plan then return nil end
  -- The geometry is shared by cars of the same model, but grip and braking
  -- limits are not: tyres, wear, temperature, fuel and setup can differ.
  -- Keep a per-car envelope and rebuild only after a material change, not
  -- every frame while the adaptive estimates converge.
  local grip=effectiveRaceGrip(p)
  local braking=clamp(safeNumber(p.brakeAccelEstimate,CFG.BRAKE_ACCEL),3.5,22.0)
  local rebuild=p.raceSpeedProfilePlan~=plan or p.raceSpeedProfile==nil or
    math.abs(grip-safeNumber(p.raceSpeedProfileGrip,-100.0))>=0.75 or
    math.abs(braking-safeNumber(p.raceSpeedProfileBrake,-100.0))>=0.50 or
    p.raceSpeedProfileAnalysis~=state.trackAnalysis
  if rebuild then
    local profile=RacingLine.buildSpeedProfile(
      plan,grip,braking,90.0,state.trackAnalysis)
    p.raceSpeedProfile=profile
    p.raceSpeedProfilePlan=plan
    p.raceSpeedProfileGrip=grip
    p.raceSpeedProfileBrake=braking
    p.raceSpeedProfileAnalysis=state.trackAnalysis
    if profile and H and H.log then
      H.log("RACE_SPEED_PROFILE_BUILT_PER_CAR id=%d model=%s points=%d spacing=%.2f grip=%.2f brake=%.2f sections=%d lap=%.2f",
        math.floor(safeNumber(p.carIndex,-1)),
        tostring(plan.modelId or "UNKNOWN"),profile.count,profile.spacing,
        grip,braking,math.floor(safeNumber(profile.sectionCount)),
        safeNumber(profile.estimatedLapTime))
    elseif not profile and H and H.log then
      H.log("RACE_SPEED_PROFILE_BUILD_FAILED_PER_CAR id=%d model=%s",
        math.floor(safeNumber(p.carIndex,-1)),tostring(plan.modelId or "UNKNOWN"))
    end
  end
  return p.raceSpeedProfile
end

local function planTargetSpeed(p,speed)
  refreshRouteMetrics()
  local route=state.routeGeometry
  if not route or not p.routeProgress then return 11.0 end
  local target=p.cruiseSpeed
  -- Use a small reserve below the observed full-pedal limit so braking
  -- starts from the actual measured capability without planning at the cliff.
  local brakeAccel=clamp(
    safeNumber(p.brakeAccelEstimate,CFG.BRAKE_ACCEL)*0.94,3.5,22.0)
  local currentSpeed=math.max(0,safeNumber(speed))
  p.speedLimitSource="NONE"
  p.speedLimitDistance=-1
  p.speedLimitCurvature=0
  p.speedLimitCurveSpeed=-1
  p.speedLimitSection="UNKNOWN"
  p.speedLimitTargetSection="UNKNOWN"
  p.speedLimitSectionId=-1
  p.speedLimitTargetSectionId=-1
  p.profileTargetSpeed=-1

  if p.racingPlanBlockedDistance then
    local stoppingRoom=math.max(0,p.racingPlanBlockedDistance-10.0)
    local corridorSpeed=math.sqrt(2.0*brakeAccel*stoppingRoom)
    if corridorSpeed<target then
      target=corridorSpeed
      p.speedLimitSource="BLOCKED_CORRIDOR"
      p.speedLimitDistance=p.racingPlanBlockedDistance
    end
  end

  -- A full-lap line and its speed envelope are one plan. The braking pass is
  -- computed over the complete closed path, so every bend constrains the
  -- approach before the car reaches it, including bends across start/finish.
  if p.racingPlanGlobal and p.racingPlan and
     p.racingPlan.fullTrack==true then
    local profile=ensureRaceSpeedProfile(p,p.racingPlan)
    local profileSpeed,profileCurvature,index,profileSection,localCurveSpeed,
      profileLimitDistance,profileCornerCurvature,profileCornerSpeed,profileCornerIndex,
      profileTargetSection,profileSectionId,profileTargetSectionId=
      RacingLine.sampleSpeed(profile,p.routeProgress)
    if profileSpeed then
      p.speedLimitCurvature=safeNumber(profileCurvature)
      p.speedLimitCurveSpeed=safeNumber(localCurveSpeed,90.0)
      p.speedLimitSection=profileSection or "UNKNOWN"
      p.speedLimitTargetSection=profileTargetSection or "UNKNOWN"
      p.speedLimitSectionId=profileSectionId or -1
      p.speedLimitTargetSectionId=profileTargetSectionId or -1
      p.profileTargetSpeed=profileSpeed
      p.speedLimitProfileIndex=index or -1
      p.profileLimitDistance=safeNumber(profileLimitDistance,-1)
      p.profileCornerCurvature=safeNumber(profileCornerCurvature)
      p.profileCornerSpeed=safeNumber(profileCornerSpeed,90.0)
      p.profileCornerIndex=profileCornerIndex or -1
      if profileSpeed<target then
        target=profileSpeed
        p.speedLimitSource="FULL_LAP_PROFILE"
        p.speedLimitDistance=p.profileLimitDistance
      end
      return math.max(0,target)
    end
  end

  -- Passing and local corridor plans must be evaluated using the path that
  -- steering actually follows. Only when no optimized sample exists do we
  -- fall back to the recorded road spline.
  local horizon=math.max(CFG.PLAN_HORIZON,
    currentSpeed*currentSpeed/(2*brakeAccel)+currentSpeed*1.5+35.0)
  local distance=0
  while distance<=horizon do
    local planAdvance=p.racingPlanGlobal and p.routeProgress or
      (p.racingPlanStartProgress and
        routeGap(p.racingPlanStartProgress,p.routeProgress) or 0)
    local planDistance=distance+math.max(0,planAdvance)
    local planned=p.racingPlan and
      (p.racingPlanGlobal or planDistance<=p.racingPlan.horizon) and
      RacingLine.sample(p.racingPlan,planDistance) or nil
    local roadSample=Geometry.sample(route,p.routeProgress+distance)
    if not roadSample then break end

    local curvature,curvatureSource
    if planned then
      curvature=smoothedPlanCurvature(p.racingPlan,planDistance,planned)
      curvatureSource="PLANNED_LINE"
    else
      curvature=smoothedRouteCurvature(route,p.routeProgress,distance,roadSample)
      curvatureSource="ROAD_FALLBACK"
    end

    if curvature>math.max(CFG.CURVE_MIN,0.0018) then
      -- The AI receives extra physics grip. Keep speed planning above the
      -- nominal AI baseline even when a noisy slip sample temporarily lowers
      -- this car's adaptive handling estimate.
      local plannerGrip=effectiveRaceGrip(p)
      local gripUtilization=RACE_PACE.CURVE_GRIP_UTILIZATION
      if p.coordinatorFromLane~=nil or
          (safeNumber(p.coordinatorChangeT)>0.15 and
           p.coordinatorTargetLane~=nil) then
        gripUtilization=0.88
      elseif p.passTargetIndex~=nil or p.yieldingFor~=nil or
          p.coordinatorReturn then
        gripUtilization=0.91
      end
      local lateralLimit=clamp(plannerGrip,7.5,20.0)*gripUtilization
      local curveSpeed=math.sqrt(lateralLimit/curvature)
      local brakingDistanceAvailable=math.max(0,distance-currentSpeed*0.25)
      local safeSpeed=math.sqrt(curveSpeed*curveSpeed+
        2*brakeAccel*brakingDistanceAvailable)
      if safeSpeed<target then
        target=safeSpeed
        p.speedLimitSource=curvatureSource
        p.speedLimitDistance=distance
        p.speedLimitCurvature=curvature
        p.speedLimitCurveSpeed=curveSpeed
      end
    end
    distance=distance+5.0
    if not route.loop and p.routeProgress+distance>=route.total then break end
  end
  return math.max(0,target)
end
local function routeBoundsAtSample(sample)
  local count=#state.nodes
  local i=sample and sample.seg or 1
  if count<2 then return H.boundsAt(i) end
  if i<1 then i=1 elseif i>count then i=count end
  local j=i<count and i+1 or (state.loopRoute and 1 or i)
  local a,b=state.nodes[i],state.nodes[j]
  local bl0,br0=H.boundsAt(i)
  local bl1,br1=H.boundsAt(j)
  if not a or not b or i==j then return bl0,br0 end

  -- Saved bounds were measured against the raw node-to-node chord. Transform
  -- those boundary points into the smoothed spline's lateral frame before
  -- using them as a steering constraint.
  local rawTx,rawTz=normalize2(b.x-a.x,b.z-a.z)
  local rawNx,rawNz=-rawTz,rawTx
  local u=clamp(safeNumber(sample.t),0,1)
  local centerX=lerp(a.x,b.x,u)
  local centerZ=lerp(a.z,b.z,u)
  local left=lerp(bl0,bl1,u)
  local right=lerp(br0,br1,u)
  local splineNx,splineNz=-sample.tz,sample.tx
  local leftOffset=(centerX+rawNx*left-sample.x)*splineNx+
    (centerZ+rawNz*left-sample.z)*splineNz
  local rightOffset=(centerX+rawNx*right-sample.x)*splineNx+
    (centerZ+rawNz*right-sample.z)*splineNz
  return math.min(leftOffset,rightOffset),math.max(leftOffset,rightOffset)
end

local function safeCorridorForPreview(route, progress, ahead, car, fx, fz)
  local size=car and car.aabbSize
  local halfWidth=math.max(0.75,safeNumber(size and size.x,2.0)*0.5)
  local halfLength=math.max(1.5,safeNumber(size and size.z,4.5)*0.5)
  local safeMin,safeMax=-math.huge,math.huge
  local maxEnvelope=0
  local first=-halfLength
  local last=ahead+halfLength
  local distance=first
  while distance<=last+0.001 do
    local sample=Geometry.sample(route,progress+distance)
    if sample then
      local angle=signedAngle(fx,fz,sample.tx,sample.tz)
      local envelope=halfWidth*math.abs(math.cos(angle))+
        halfLength*math.abs(math.sin(angle))+BOUND_MARGIN
      local bl,br=routeBoundsAtSample(sample)
      safeMin=math.max(safeMin,bl+envelope)
      safeMax=math.min(safeMax,br-envelope)
      maxEnvelope=math.max(maxEnvelope,envelope)
    end
    distance=distance+2.5
  end
  local deficit=math.max(0,safeMin-safeMax)
  if deficit>0 then
    -- No single offset fits the complete preview corridor. The midpoint
    -- minimizes the worst-case boundary violation; speed control handles it.
    local center=(safeMin+safeMax)*0.5
    safeMin,safeMax=center,center
  end
  return safeMin,safeMax,maxEnvelope,deficit
end

local function calculateSteering(car, p, speed, fx, fz, dt)
  refreshRouteMetrics()
  local route=state.routeGeometry
  if not route then
    p.lineDist=0; p.crossTrackError=0; p.headingError=0
    p.pathCurvature=0; p.steerCurvature=0
    return 0
  end

  -- Project onto the continuous spline, then aim at a point measured by
  -- arc distance. The controller never aims at the next raw recorded node.
  local locked=p.routeLocked and p.routeProgress~=nil
  local recovery=p.offTrackRecovering==true
  local recoveryHint=p.routeProgress
  local allowGlobal=not recovery and not locked
  if recoveryHint==nil then allowGlobal=true end
  local ps,pl,pg,pt,pd,tx,tz=routeProjection(
    car,p.segIdx,allowGlobal,recoveryHint,speed,dt,recovery)
  local projection=ps and {s=ps,lateral=pl,seg=pg,t=pt,distance=pd,tx=tx,tz=tz} or nil
  if not projection or (p.spawnSeeded and projection.distance>8.0) then
    p.projectionLost=true; p.targetSpeed=0; p.gas=0; p.brake=1; p.lineDist=999
    return 0
  end
  p.projectionLost=false; p.routeLocked=true
  p.routeProgress=projection.s; p.segIdx=projection.seg
  p.lineDist=projection.distance; p.latOff=projection.lateral

  -- A fixed speed-only preview aims too far through tight linked bends:
  -- the car then sees a distant point beyond the corner and snaps its heading
  -- toward it. Start with a speed-based preview, then shorten it only when
  -- sustained curvature is actually present on the path being driven.
  local baseAhead=clamp(RACE_PACE.LOOKAHEAD_BASE+
    speed*RACE_PACE.LOOKAHEAD_SPEED,
    RACE_PACE.LOOKAHEAD_MIN,RACE_PACE.LOOKAHEAD_MAX)
  local planAdvance=p.racingPlanGlobal and projection.s or
    (p.racingPlanStartProgress and
      routeGap(p.racingPlanStartProgress,projection.s) or 0)
  local currentRace=p.racingPlan and
    (p.racingPlanGlobal or planAdvance<=p.racingPlan.horizon) and
    RacingLine.sample(p.racingPlan,math.max(0,planAdvance)) or nil
  local previewCurvature=0
  for _,fraction in ipairs({0.15,0.30,0.45,0.60,0.75}) do
    local distance=baseAhead*fraction
    local sample
    local curvature
    if p.racingPlan and
        (p.racingPlanGlobal or planAdvance+distance<=p.racingPlan.horizon) then
      sample=RacingLine.sample(p.racingPlan,planAdvance+distance)
      curvature=smoothedPlanCurvature(p.racingPlan,planAdvance+distance,sample)
    else
      sample=Geometry.sample(route,projection.s+distance)
      curvature=smoothedRouteCurvature(route,projection.s,distance,sample)
    end
    previewCurvature=math.max(previewCurvature,math.abs(safeNumber(curvature)))
  end
  local minimumAhead=math.max(12.0,speed*0.30)
  local curveAhead=previewCurvature>0.001 and
    (8.0+4.0/math.sqrt(previewCurvature)) or baseAhead
  local ahead=math.min(baseAhead,math.max(minimumAhead,curveAhead))
  local current=Geometry.sample(route,projection.s)
  local future=Geometry.sample(route,projection.s+ahead)
  if not current or not future then return 0 end

  local halfWidth=math.max(0.75,safeNumber(car.aabbSize and car.aabbSize.x,2.0)*0.5)
  local bl,br=routeBoundsAtSample(current)
  local safeMin,safeMax=bl+halfWidth+BOUND_MARGIN,br-halfWidth-BOUND_MARGIN
  local boundaryDeficit=math.max(0,safeMin-safeMax)
  if boundaryDeficit>0 then
    local center=(safeMin+safeMax)*0.5
    safeMin,safeMax=center,center
  end
  local bodyEnvelope=halfWidth+BOUND_MARGIN
  local laneLeft,laneRight=H.boundsAt(p.segIdx)
  local roadCenter=(laneLeft+laneRight)*0.5
  -- Ordinary driving and the post-pass return target the racing corridor,
  -- not the legacy left-lane slot. A discrete lane offset is active only
  -- while a pass or an explicit yield reservation is in progress.
  p.baseLaneOffset=safeNumber(p.coordinatorOffset,
    p.baseLaneOffset or roadCenter)
  p.laneOffset=p.baseLaneOffset
  local laneTarget=p.laneOffset or roadCenter
  local corridorMin,corridorMax=safeCorridorForPreview(
    route,projection.s,ahead,car,fx,fz)
  if corridorMin and corridorMax then
    laneTarget=clamp(laneTarget,corridorMin,corridorMax)
  end
  local targetPlanDistance=ahead+math.max(0,planAdvance)
  local raceTarget=p.racingPlan and
    (p.racingPlanGlobal or targetPlanDistance<=p.racingPlan.horizon) and
    RacingLine.sample(p.racingPlan,targetPlanDistance) or nil
  if raceTarget then
    p.raceOffsetRaw=raceTarget.offset
    p.raceOffsetCurrent=currentRace and currentRace.offset or raceTarget.offset
    p.laneOffsetCurrent=p.raceOffsetCurrent
  else
    local maxStep=1.8*math.max(0,dt or 0)
    local previousOffset=p.laneOffsetCurrent or laneTarget
    p.laneOffsetCurrent=previousOffset+
      clamp(laneTarget-previousOffset,-maxStep,maxStep)
  end

  local targetX=raceTarget and raceTarget.x or
    (future.x-future.tz*p.laneOffsetCurrent)
  local targetZ=raceTarget and raceTarget.z or
    (future.z+future.tx*p.laneOffsetCurrent)
  local dx,dz=targetX-car.position.x,targetZ-car.position.z
  local targetDist=math.sqrt(dx*dx+dz*dz)
  p.steeringTargetX,p.steeringTargetZ=targetX,targetZ
  p.steeringTargetDistance=targetDist
  p.steeringTargetSource=raceTarget and "RACING_PLAN" or "ROUTE_SPLINE"
  p.steeringTargetPlanDistance=targetPlanDistance
  p.steeringTargetOffset=raceTarget and raceTarget.offset or p.laneOffsetCurrent
  if targetDist<0.5 then
    p.pursuitSteer=0; p.boundaryCurvatureSteer=0; p.rawSteer=0
    p.steeringAlpha=0
    return 0
  end

  -- Pure pursuit remains a stabilizing preview term, but it is no longer
  -- the entire steering command. Track the continuous racing spline itself:
  -- local path curvature supplies the turn radius, while heading and lateral
  -- errors correct the car's pose relative to that curve. This avoids treating
  -- every sampled route station as a separate steering destination.
  local alpha=signedAngle(fx,fz,dx/targetDist,dz/targetDist)
  local pursuitCurvature=2.0*math.sin(alpha)/targetDist
  p.steeringAlpha=alpha

  local pathX,pathZ,pathTx,pathTz,pathCurvature
  if currentRace then
    pathX,pathZ=currentRace.x,currentRace.z
    local tangentSample=RacingLine.sample(p.racingPlan,
      math.max(0,planAdvance+2.0))
    if tangentSample then
      pathTx,pathTz=normalize2(tangentSample.x-currentRace.x,
        tangentSample.z-currentRace.z)
    end
    local before=RacingLine.sample(p.racingPlan,math.max(0,planAdvance-4.0))
    local after=RacingLine.sample(p.racingPlan,planAdvance+4.0)
    if before and after then
      pathCurvature=(safeNumber(before.k)+2.0*safeNumber(currentRace.k)+
        safeNumber(after.k))*0.25
    else
      pathCurvature=safeNumber(currentRace.k)
    end
  end
  if not pathTx or not pathTz or pathTx*pathTx+pathTz*pathTz<0.5 then
    pathX=current.x-current.tz*p.laneOffsetCurrent
    pathZ=current.z+current.tx*p.laneOffsetCurrent
    pathTx,pathTz=current.tx,current.tz
    pathCurvature=safeNumber(current.k)
  end
  local pathHeadingError=signedAngle(fx,fz,pathTx,pathTz)
  local pathLateralError=(car.position.x-pathX)*(-pathTz)+
    (car.position.z-pathZ)*pathTx
  local trackingDistance=math.max(12.0,ahead*0.72)
  local pathCorrection=2.0*math.sin(pathHeadingError)/trackingDistance-
    2.0*pathLateralError/(trackingDistance*trackingDistance)
  local continuousCurvature=pathCurvature+pathCorrection
  local desiredCurvature=continuousCurvature*0.65+
    pursuitCurvature*0.35
  p.pathHeadingError=pathHeadingError
  p.pathLateralError=pathLateralError
  p.pathFeedForwardCurvature=pathCurvature
  p.continuousPathCurvature=continuousCurvature

  -- Predict lateral drift over the preview time and steer back before the
  -- vehicle footprint reaches a saved boundary.
  local velocity=car.velocity
  local lateralVelocity=safeNumber(velocity.x)*(-current.tz)+
    safeNumber(velocity.z)*current.tx
  local previewTime=clamp(ahead/math.max(5.0,speed),0.35,1.25)
  local predictedLateral=projection.lateral+lateralVelocity*previewTime
  local safePredicted=clamp(predictedLateral,safeMin,safeMax)
  local boundaryError=safePredicted-predictedLateral
  local boundaryDistance=math.max(6.0,ahead*0.50)
  -- Boundary recovery is deliberately a low-authority damping term.
  -- The previous high-gain prediction feedback changed sign every time the
  -- lateral velocity crossed zero, producing full-lock left/right oscillation
  -- on straights. Main path tracking remains responsible for normal steering.
  local boundaryCurvature=clamp(1.2*boundaryError/
    (boundaryDistance*boundaryDistance),-0.06,0.06)
  desiredCurvature=desiredCurvature+boundaryCurvature
  local velocityAlpha=clamp(dt/(0.12+math.max(0,dt)),0,1)
  p.lateralVelocityFiltered=lerp(
    safeNumber(p.lateralVelocityFiltered),lateralVelocity,velocityAlpha)
  -- Lateral-velocity damping is boundary protection, not a permanent
  -- straight-line steering input. Fade it in only as the predicted vehicle
  -- footprint approaches either safe corridor edge.
  local predictedClearance=math.min(
    safePredicted-safeMin,safeMax-safePredicted)
  local boundaryRisk=clamp((1.5-predictedClearance)/1.5,0,1)
  local lateralDamping=p.lateralVelocityFiltered*0.035*boundaryRisk
  local boundarySteer=clamp(
    boundaryError*0.075-lateralDamping,-0.22,0.22)
  p.boundaryRisk=boundaryRisk
  p.boundarySteer=boundarySteer
  p.boundaryCurvature=boundaryCurvature
  p.lookahead=ahead
  p.pursuitCurvature=pursuitCurvature
  p.lateralVelocity=lateralVelocity
  p.previewTime=previewTime
  local k15=Geometry.sample(route,projection.s+15.0)
  local k30=Geometry.sample(route,projection.s+30.0)
  local k50=Geometry.sample(route,projection.s+50.0)
  p.roadCurvature0=safeNumber(current.k)
  p.roadCurvature15=safeNumber(k15 and k15.k)
  p.roadCurvature30=safeNumber(k30 and k30.k)
  p.roadCurvature50=safeNumber(k50 and k50.k)
  p.roadStraight=math.max(math.abs(p.roadCurvature0),
    math.abs(p.roadCurvature15),math.abs(p.roadCurvature30),
    math.abs(p.roadCurvature50))<0.0012

  p.headingError=signedAngle(fx,fz,future.tx,future.tz)
  p.crossTrackError=p.laneOffsetCurrent-projection.lateral
  p.pathCurvature=safeNumber(currentRace and currentRace.k or current.k)
  p.steerCurvature=desiredCurvature
  p.projectionProgressDelta=projection.delta or 0
  p.boundaryError=boundaryError
  p.boundarySafeMin=safeMin
  p.boundarySafeMax=safeMax
  p.boundaryEnvelope=bodyEnvelope
  p.boundaryDeficit=boundaryDeficit
  p.boundaryEmergency=math.abs(boundaryError)>0.45 or boundaryDeficit>0.15

  -- Body slip angle is deliberately not fed directly into steering:
  -- its sign depends on the velocity convention and can reinforce a slide.
  -- Yaw-rate feedback below uses the explicitly aligned physical yaw signal.
  -- Close the yaw-rate feedback loop around the path-following controller.
  -- route curvature and signedAngle use the X/Z convention; CSP's measured
  -- localAngularVelocity.y has the opposite sign, so convert it once here.
  -- When axle telemetry is unavailable, use the heading-derived estimate,
  -- which already uses the route convention.
  local yawActual=p.vehicleDynamicsValid and
    -safeNumber(p.measuredYawRate) or safeNumber(p.yawRate)
  local yawAlpha=clamp(dt/(0.08+math.max(0,dt)),0,1)
  p.yawRateFiltered=lerp(safeNumber(p.yawRateFiltered),yawActual,yawAlpha)
  local yawTarget=desiredCurvature*math.max(0,speed)
  local yawError=yawTarget-p.yawRateFiltered
  local frontSlipForRisk=math.abs(math.rad(safeNumber(p.frontTireSlipDeg)))
  local rearSlipForRisk=math.abs(math.rad(safeNumber(p.rearTireSlipDeg)))
  local bodySlipForRisk=math.abs(safeNumber(p.slipAngle))
  local rearDominance=clamp(
    (rearSlipForRisk-frontSlipForRisk-math.rad(3.0))/math.rad(20.0),0,1)
  local bodySlipRisk=clamp(
    (bodySlipForRisk-math.rad(10.0))/math.rad(22.0),0,1)
  local yawRisk=clamp(math.abs(yawError)/
    (0.8+math.abs(yawTarget)*0.75),0,1)
  p.oversteerRisk=clamp(
    rearDominance*0.45+bodySlipRisk*0.35+yawRisk*0.20,0,1)
  local wheelSlipNow=math.max(0,safeNumber(p.wheelSlip))
  local wheelspinStart=clamp(
    safeNumber(p.wheelspinSlipStart,RACE_PACE.TC_SLIP_START),0.15,0.55)
  local previousWheelspinStart=wheelspinStart
  -- Learn how much driven-wheel slip this particular vehicle can sustain.
  -- Clean, stable acceleration raises the tolerated window; slip combined
  -- with rear-axle/body/yaw instability lowers it before TC intervenes harder.
  if wheelSlipNow>wheelspinStart+0.10 and rearDominance<0.10 and
      bodySlipRisk<0.12 and yawRisk<0.25 then
    wheelspinStart=lerp(wheelspinStart,
      clamp(wheelSlipNow*0.92,wheelspinStart,0.55),0.006)
  elseif wheelSlipNow>wheelspinStart and
      (rearDominance>0.20 or bodySlipRisk>0.25 or yawRisk>0.35) then
    wheelspinStart=lerp(wheelspinStart,
      clamp(wheelSlipNow*0.78,0.15,wheelspinStart),0.025)
  end
  p.wheelspinSlipStart=wheelspinStart
  if math.abs(wheelspinStart-previousWheelspinStart)>=0.004 then
    p.wheelspinLearningSamples=safeNumber(p.wheelspinLearningSamples)+1
  end
  -- Wheel-slip tolerance depends on tyres, temperature and surface.
  -- Learn it during this session only; do not carry a single session's value
  -- into the next launch.
  local wheelSlipAmount=clamp(
    (wheelSlipNow-wheelspinStart)/
      math.max(0.01,RACE_PACE.TC_SLIP_FULL-wheelspinStart),0,1)
  p.wheelspinRisk=clamp(wheelSlipAmount*
    math.max(rearDominance,bodySlipRisk,yawRisk),0,1)
  local wheelspinState=wheelSlipAmount<0.05 and "NONE" or
    (p.wheelspinRisk<0.25 and "MANAGEABLE" or "UNSTABLE")
  if wheelspinState~=p.wheelspinState then
    p.wheelspinState=wheelspinState
    if H and H.log then
      H.log("VEHICLE_LIMIT_STATE id=%d model=%s drive=%d wheelspin=%s slip=%.3f front=%.3f rear=%.3f risk=%.3f oversteer=%.3f body_slip_deg=%.1f rear_slip_deg=%.1f front_slip_deg=%.1f",
        math.floor(safeNumber(p.carIndex,-1)),tostring(p.modelId or "UNKNOWN"),
        math.floor(safeNumber(p.tractionType,-1)),wheelspinState,wheelSlipNow,
        safeNumber(p.frontWheelSlipRatio),safeNumber(p.rearWheelSlipRatio),
        safeNumber(p.wheelspinRisk),safeNumber(p.oversteerRisk),
        math.deg(bodySlipForRisk),math.deg(rearSlipForRisk),
        math.deg(frontSlipForRisk))
    end
  end
  local yawSpeedFade=clamp((speed-8.0)/12.0,0,1)
  local yawFeedbackCurvature=0
  if yawSpeedFade>0 then
    yawFeedbackCurvature=clamp(
      yawError*1.6/math.max(12.0,speed)*yawSpeedFade,-0.055,0.055)
  end
  -- One steering command follows the continuous planned curvature, with
  -- pose correction and the preview term already combined in desiredCurvature.
  -- Boundary curvature is included there once; yaw feedback and the separate
  -- near-edge damping term remain additive stabilizers.
  local steerResponse=clamp(
    safeNumber(p.steerCurvaturePerInput,
      1.0/math.max(1.0,CFG.CURVATURE_STEER_GAIN)),0.04,0.70)
  p.steerResponseUsed=steerResponse
  local pathSteer=desiredCurvature/steerResponse
  local pursuitSteer=pursuitCurvature/steerResponse
  local boundaryCurvatureSteer=boundaryCurvature/steerResponse
  local yawStabilitySteer=yawFeedbackCurvature/steerResponse
  local rawSteer=pathSteer+yawStabilitySteer+boundarySteer
  local deadbandActive=false
  if math.abs(rawSteer)<STEER_DEAD and
     math.abs(p.crossTrackError or 0)<0.03 and
     math.abs(p.headingError or 0)<0.001 and
     math.abs(p.lateralVelocityFiltered or 0)<0.03 then
    rawSteer=0
    deadbandActive=true
  end
  p.pathSteer=pathSteer
  p.pursuitSteer=pursuitSteer
  p.boundaryCurvatureSteer=boundaryCurvatureSteer
  p.yawStabilitySteer=yawStabilitySteer
  p.yawRateTarget=yawTarget
  p.yawRateFeedbackError=yawError
  if p.emergencyEscape and p.emergencyTargetOffset~=nil then
    local escapeTarget=clamp(p.emergencyTargetOffset,
      corridorMin or safeMin,corridorMax or safeMax)
    p.emergencyTargetOffset=escapeTarget
    local escapeError=escapeTarget-projection.lateral
    local escapeDirection=escapeError>=0 and 1 or -1
    local towardSpeed=lateralVelocity*escapeDirection
    if math.abs(escapeError)<=0.45 then
      p.emergencyEscape=false
      p.emergencyTargetOffset=nil
      p.emergencyObstacleIndex=nil
      p.emergencySteerFullLock=false
      p.emergencyUntil=0
      p.racingPlan=nil
      p.racingPlanTimer=0
    else
      -- Continuous lateral position/velocity controller. The previous
      -- 1.0 m/s hard switch alternated between full lock and normal steering
      -- whenever lateral speed crossed the threshold, causing steering kicks.
      -- Proportional position demand plus velocity damping gives one smooth,
      -- progressively reducing steering command throughout the escape.
      local emergencySteerLimit=clamp(0.52-speed*0.0035,0.28,0.52)
      rawSteer=clamp(escapeError*0.32-lateralVelocity*0.12,
        -emergencySteerLimit,emergencySteerLimit)
      p.emergencySteerFullLock=false
    end
  else
    p.emergencySteerFullLock=false
  end
  p.rawSteer=rawSteer
  p.deadbandActive=deadbandActive
  return clamp(rawSteer,-CFG.STEER_LIMIT,CFG.STEER_LIMIT)
end

local function filterSteering(p, target, dt)
  local alpha = clamp(dt / (CFG.STEER_FILTER + dt), 0, 1)
  p.steerFiltered = lerp(p.steerFiltered, target, alpha)
  -- Emergency evasion temporarily increases steering slew rate; the normal
  -- steering target, stability limits and absolute steering limit remain active.
  local emergencyActive=safeNumber(p.emergencyUntil)>0
  if emergencyActive then
    p.emergencyUntil=math.max(0,safeNumber(p.emergencyUntil)-dt)
  end
  local requestedChange=p.steerFiltered-p.steer
  local steerRate=clamp(
    safeNumber(p.steerRateCapability,CFG.STEER_RATE),
    CFG.STEER_RATE,math.min(12.0,CFG.STEER_RATE*2.5))
  local previousSteerRate=steerRate
  local trackingDemand=math.abs(safeNumber(p.headingError))>0.025 or
    math.abs(safeNumber(p.crossTrackError))>0.35 or
    math.abs(safeNumber(p.rawSteer))>0.55
  local grip=math.max(7.5,safeNumber(p.lateralAccelLimit,CFG.MAX_LATERAL_ACCEL))
  local stableHeadroom=safeNumber(p.lateralAccel)<grip*0.88 and
    safeNumber(p.oversteerRisk)<0.12
  local rateCeiling=math.max(CFG.STEER_RATE,
    math.min(8.0,CFG.STEER_RATE*1.70))
  if math.abs(requestedChange)>steerRate*dt*1.50 and
      trackingDemand and stableHeadroom then
    -- Increase steering slew only when the car is well inside its grip
    -- envelope. This remains session-local: it measures controller demand,
    -- not a persistent mechanical property of the vehicle.
    steerRate=math.min(rateCeiling,steerRate+dt*0.8)
  elseif safeNumber(p.oversteerRisk)>0.24 or
      safeNumber(p.lateralAccel)>grip*0.96 then
    steerRate=math.max(CFG.STEER_RATE,steerRate-dt*3.0)
  end
  p.steerRateCapability=steerRate
  if math.abs(steerRate-previousSteerRate)>=0.04 then
    p.steerRateLearningSamples=safeNumber(p.steerRateLearningSamples)+1
  end
  local maxChange=steerRate*dt*
    ((p.emergencyEscape or emergencyActive) and 1.20 or 1.0)
  local appliedChange=clamp(requestedChange,-maxChange,maxChange)
  p.steerRateLimited=math.abs(requestedChange)>maxChange+1e-6
  p.steerRateLimitDemand=requestedChange
  p.steerRateLimitApplied=appliedChange
  p.steer = clamp(p.steer+appliedChange,-CFG.STEER_LIMIT,CFG.STEER_LIMIT)
  return p.steer
end

local function relativeToRoute(position, sample)
  if not position or not sample then return nil, nil end
  local dx=safeNumber(position.x)-sample.x
  local dz=safeNumber(position.z)-sample.z
  local longitudinal=dx*sample.tx+dz*sample.tz
  local lateral=dx*(-sample.tz)+dz*sample.tx
  return longitudinal,lateral
end

local function carAheadInLane(carIndex,car,laneOffset,ignoreIndex)
  local sim=ac.getSim()
  local own=state.p[carIndex]
  if not sim or not own then return nil,nil,nil,nil end
  local ownProgress=own.routeProgress
  if ownProgress==nil then
    ownProgress=routeProjection(car,own.segIdx,not own.routeLocked,
      own.routeProgress,car.speedMs,0.05)
    own.routeProgress=ownProgress
  end
  if ownProgress==nil then return nil,nil,nil,nil end
  local ownSample=Geometry.sample(state.routeGeometry,ownProgress)
  if not ownSample then return nil,nil,nil,nil end
  local bestGap,bestSpeed,bestIndex,bestLateral=nil,nil,nil,nil
  local ownSpeed=math.max(0,safeNumber(car.speedMs))
  for i=0,sim.carsCount-1 do
    if i~=carIndex and i~=ignoreIndex then
      local other=ac.getCar(i)
      if other and other.isActive then
        local otherState=state.p[i]
        local progress,lateral,otherSeg=routeProjection(other,
          otherState and otherState.segIdx or own.segIdx or 1,
          not (otherState and otherState.routeLocked),
          otherState and otherState.routeProgress,other.speedMs,0.05)
        if otherState then
          if progress~=nil then otherState.routeProgress=progress end
          otherState.routeLocked=progress~=nil
          if otherSeg then otherState.segIdx=otherSeg end
        end
        local gap,actualLateral
        local otherFx,otherFz=normalize2(other.look.x,other.look.z)
        local otherRouteSample=progress and Geometry.sample(state.routeGeometry,progress)
        local directionDot=otherRouteSample and
          (otherFx*otherRouteSample.tx+otherFz*otherRouteSample.tz) or 1.0
        if progress~=nil and directionDot>=-0.25 then
          gap=routeGap(ownProgress,progress);actualLateral=lateral
        else
          local dx=safeNumber(other.position.x)-ownSample.x
          local dz=safeNumber(other.position.z)-ownSample.z
          if dx*dx+dz*dz<=120.0*120.0 then
            gap,actualLateral=relativeToRoute(other.position,ownSample)
          end
        end
        local halfLengths=(safeNumber(car.aabbSize and car.aabbSize.z,4.5)+
          safeNumber(other.aabbSize and other.aabbSize.z,4.5))*0.5
        local lateralSeparation=(math.max(1.5,safeNumber(car.aabbSize and car.aabbSize.x,2.0))+
          math.max(1.5,safeNumber(other.aabbSize and other.aabbSize.x,2.0)))*0.5+0.4
        local otherSpeed=math.max(0,safeNumber(other.speedMs))
        local detectionHorizon=directionDot < -0.25 and
          (ownSpeed+otherSpeed)*2.0+30.0 or ownSpeed*3.0+30.0
        -- A same-direction car behind is never a FOLLOW leader. The old
        -- negative-gap allowance made a just-overtaken vehicle look like an
        -- obstacle ahead, so the passer braked to zero immediately after
        -- clearing it.
        if gap and actualLateral and gap>0.0 and
           gap<math.max(110.0,detectionHorizon) and
           math.abs(actualLateral-laneOffset)<lateralSeparation and
           (not bestGap or gap<bestGap) then
          bestGap=gap
          local measuredOtherSpeed=math.max(0,safeNumber(other.speedMs))
          bestSpeed=directionDot < -0.25 and -measuredOtherSpeed or measuredOtherSpeed
          bestIndex=i;bestLateral=actualLateral
        end
      end
    end
  end
  return bestGap,bestSpeed,bestIndex,bestLateral
end

local function hasNearbyRaceTraffic(carIndex,car,p,dt)
  -- A distant or laterally separated car does not invalidate the racing line.
  -- The traffic coordinator below has already checked route progress, physical
  -- lateral overlap, relative speed and lane availability. Stay on the
  -- full-width optimized path unless it has reserved a real manoeuvre or
  -- issued an explicit conflict hold.
  return p.passTargetIndex~=nil or p.yieldingFor~=nil or
    p.emergencyEscape or p.coordinatorReturn or
    safeNumber(p.coordinatorChangeT)>0.15 or
    p.coordinatorConflictSpeed~=nil
end

local function getFullTrackRacingLine(car,p)
  local route=state.routeGeometry
  state.racingLineTrackPlansByModel=state.racingLineTrackPlansByModel or {}

  -- StateCar.id is the CSP car-model ID (skin and driver are deliberately
  -- excluded), so identical models share one plan even across different
  -- grid slots. Dimensions are used only as a fallback if the ID is absent.
  local modelId=carStringMethod(car,"id")
  local modelName=carStringMethod(car,"name")
  local width=math.max(1.5,safeNumber(car and car.aabbSize and car.aabbSize.x,2.0))
  local length=math.max(3.0,safeNumber(car and car.aabbSize and car.aabbSize.z,4.5))
  local modelKey
  if modelId then
    modelKey="model:"..modelId
  elseif modelName then
    modelKey=string.format("name:%s:%.3f:%.3f",modelName,width,length)
  else
    modelKey=string.format("dimensions:%.3f:%.3f",width,length)
  end

  -- A model is attempted once per route. Cache failures too, otherwise a
  -- failed plan would be rebuilt every time another same-model car updates.
  local cached=state.racingLineTrackPlansByModel[modelKey]
  if cached then return cached.plan,cached.failure end
  local entry={built=true,modelId=tostring(modelId or modelName or modelKey),
    width=width,length=length}
  state.racingLineTrackPlansByModel[modelKey]=entry

  if not route or route.total<35.0 or route.total>30000.0 then
    entry.failure="TRACK_LENGTH_UNSUPPORTED"
    return nil,entry.failure
  end

  -- RacingLine.plan reads only the vehicle footprint from the car object.
  -- Use an immutable model reference instead of retaining a live car handle.
  local modelCar={aabbSize={x=width,z=length}}
  -- Freeze planner limits at this model's first build. Subsequent learning
  -- in an individual car cannot cause the shared model plan to be rebuilt.
  -- The model's plan must not inherit a temporarily depressed estimate from
  -- whichever grid slot happened to request it first. All same-model cars
  -- therefore start from the same nominal AI grip/braking envelope.
  local bestProfile=p.learningProfileKey and
    state.vehicleLearningBestProfiles[p.learningProfileKey] or nil
  local committedGrip=bestProfile and
    safeNumber(bestProfile.grip,nominalRaceGrip()) or nominalRaceGrip()
  local plannerGrip=clamp(
    committedGrip*RACE_PACE.PLANNER_GRIP_SCALE,6.0,20.0)
  local nominalBrake=clamp(safeNumber(p.brakeAccelEstimate,CFG.BRAKE_ACCEL),6.0,18.0)
  local plannerBrake=nominalBrake

  -- Eight-metre stations bound the one-time full-lap planning cost per model.
  local intervals=clamp(math.floor(route.total/8.0+0.5),80,1800)
  local spacing=route.total/intervals
  local plan,failure=RacingLine.plan(
    route,Geometry.sample,0.0,modelCar,routeBoundsAtSample,
    0.0,0.0,nil,route.total,spacing,nil,0.0,0.0,
    plannerGrip,route.loop==true,6,true,state.trackAnalysis)

  if not plan or plan.blockedDistance~=nil then
    entry.failure=failure or (plan and "TRACK_NARROWING" or "NO_PLAN")
    H.log("RACE_TRACK_LINE_BUILD_FAILED model=%s reason=%s length=%.1f",
      entry.modelId,tostring(entry.failure),route.total)
    return nil,entry.failure
  end

  plan.fullTrack=true
  plan.loop=route.loop==true
  plan.loopDistance=route.loop and route.total or nil
  plan.modelId=entry.modelId
  plan.plannerGrip=plannerGrip
  plan.plannerBrake=plannerBrake
  -- Only geometry is shared by model. A speed envelope is built lazily for
  -- each car in ensureRaceSpeedProfile(), using that car's measured limits.
  entry.plan=plan

  H.log("RACE_TRACK_LINE_BUILT_ONCE model=%s length=%.1f points=%d spacing=%.2f loop=%s width=%.2f length_car=%.2f grip=%.2f straight_locked=%d spline=%s tension=%.2f",
    entry.modelId,route.total,plan.count,plan.spacing,tostring(route.loop==true),
    width,length,plannerGrip,math.floor(safeNumber(plan.straightAnchorCount)),
    plan.tangents and "HERMITE" or "LINEAR",safeNumber(plan.splineTension))
  H.log("RACE_SPEED_PROFILE_DEFERRED model=%s scope=PER_CAR",entry.modelId)
  return plan,entry.failure
end

local function updateRacingPlan(carIndex,car,p,speed,dt)
  refreshRouteMetrics()
  if p.offTrackRecovering then
    p.racingPlan=nil
    p.racingPlanGlobal=false
    p.racingPlanBlocked=false
    p.racingPlanTrafficBlocked=false
    p.racingPlanBlockedDistance=nil
    p.racingPlanTargetOffset=nil
    return
  end
  if p.emergencyEscape then
    p.racingPlan=nil
    p.racingPlanGlobal=false
    p.racingPlanBlocked=false
    p.racingPlanTrafficBlocked=false
    p.racingPlanBlockedDistance=nil
    p.racingPlanTargetOffset=nil
    return
  end
  if not state.routeGeometry or p.routeProgress==nil then
    p.racingPlan=nil
    p.racingPlanGlobal=false
    p.racingPlanBlocked=false
    p.racingPlanTrafficBlocked=false
    p.racingPlanTrafficBlockedDistance=nil
    p.racingPlanBlockedDistance=nil
    return
  end

  -- In clear air, use a cached, full-lap optimized racing line. When any car
  -- is close, return to the coordinator's reserved lane and local traffic plan.
  local trafficNear=hasNearbyRaceTraffic(carIndex,car,p,dt)
  if not trafficNear then
    local fullTrackPlan=getFullTrackRacingLine(car,p)
    if fullTrackPlan then
      if p.racingPlan~=fullTrackPlan or not p.racingPlanGlobal then
        p.racingPlanGeneration=(p.racingPlanGeneration or 0)+1
      end
      p.racingPlan=fullTrackPlan
      p.racingPlanStartProgress=0.0
      p.racingPlanGlobal=true
      p.racingPlanMode="OPEN_FULL_TRACK"
      p.racingPlanTargetOffset=nil
      p.racingPlanTimer=0.5
      p.racingPlanBlocked=false
      p.racingPlanBlockedDistance=nil
      return
    end
  end
  p.racingPlanGlobal=false

  local bl,br=H.boundsAt(p.segIdx)
  local mid=(bl+br)*0.5
  -- The coordinator supplies a discrete lane centre for every managed car.
  -- The trajectory planner smooths the transition but does not choose lanes.
  local base=safeNumber(p.coordinatorOffset,p.baseLaneOffset or mid)
  p.baseLaneOffset=base
  p.laneOffset=base
  p.racingPlanTimer=math.max(0,safeNumber(p.racingPlanTimer)-dt)
  local mode="LANE_OPTIMIZED"
  -- Traffic reservations select a lane, not a point-by-point path. Keep the
  -- optimizer active inside that reserved lane so it can connect linked bends
  -- with a safe diagonal chord instead of tracing every spline kink.
  if p.racingPlanTimer>0 and p.racingPlanMode==mode and
      p.racingPlanTargetOffset~=nil and
      math.abs(p.racingPlanTargetOffset-base)<0.05 then
    return
  end
  local function reservedLaneBounds(sample)
    local roadLeft,roadRight=routeBoundsAtSample(sample)
    local width=math.max(0.1,roadRight-roadLeft)
    -- Match coordinatorLaneGeometry() exactly when choosing the reserved slot;
    -- its lane index is based on the recorded road bounds, not spline width.
    local rawLeft,rawRight=H.boundsAt(sample and sample.seg or p.segIdx)
    local rawWidth=math.max(0.1,rawRight-rawLeft)
    local laneCount=clamp(math.floor((rawWidth+1.0)/4.0),1,4)
    local carWidth=math.max(1.5,
      safeNumber(car.aabbSize and car.aabbSize.x,2.0))
    while laneCount>1 and rawWidth/laneCount<carWidth+0.55 do
      laneCount=laneCount-1
    end
    local lane=clamp(math.floor(safeNumber(p.coordinatedLane,1)),
      1,laneCount)
    local slotWidth=width/laneCount
    local slotLeft=roadLeft+(lane-1)*slotWidth
    local slotRight=slotLeft+slotWidth
    local fromLane=p.coordinatorFromLane
    if fromLane~=nil and fromLane~=lane and
        p.coordinatorTransitionStartProgress~=nil and
        safeNumber(p.coordinatorTransitionDistance)>1.0 then
      fromLane=clamp(math.floor(safeNumber(fromLane,lane)),1,laneCount)
      local fromLeft=roadLeft+(fromLane-1)*slotWidth
      local fromRight=fromLeft+slotWidth
      local travelled=routeGap(
        p.coordinatorTransitionStartProgress,safeNumber(sample and sample.s))
      local blend=clamp(travelled/p.coordinatorTransitionDistance,0,1)
      blend=blend*blend*(3.0-2.0*blend)
      slotLeft=lerp(fromLeft,slotLeft,blend)
      slotRight=lerp(fromRight,slotRight,blend)
    end
    return math.max(roadLeft,slotLeft),math.min(roadRight,slotRight)
  end

  local brakeAccel=clamp(safeNumber(p.brakeAccelEstimate,CFG.BRAKE_ACCEL),2.5,22.0)
  local v=math.max(0,speed)
  local horizon=clamp(math.max(CFG.PLAN_HORIZON,v*v/(2*brakeAccel)+v*1.5+35.0),CFG.PLAN_HORIZON,135.0)
  local planFailure=nil
  -- Traffic is deliberately not fed into the geometric racing-line optimizer.
  -- Following, passing and collision reservations have one owner below:
  -- updateTrafficControl(). A blocked obstacle grid must never turn a valid
  -- following situation into a planner NO_PATH hard stop.
  local previousPlan=p.racingPlanMode==mode and p.racingPlan or nil
  local previousAdvance=previousPlan and p.racingPlanStartProgress and
    math.max(0,routeGap(p.racingPlanStartProgress,p.routeProgress)) or 0
  local nextPlan
  -- The lane centre is the preferred starting point; the optimizer may use
  -- the full safe width of this reserved slot to connect linked corners.
  local preferredOffset=base
  nextPlan,planFailure=RacingLine.plan(
    state.routeGeometry,Geometry.sample,p.routeProgress,car,reservedLaneBounds,
    safeNumber(p.latOff,base),preferredOffset,nil,horizon,7.5,
    previousPlan,previousAdvance,22.0,
    effectiveRaceGrip(p)*RACE_PACE.PLANNER_GRIP_SCALE,
    false,6,false,state.trackAnalysis)

  -- A failed dynamic-programming search is not proof that the road is blocked.
  -- The controller falls back to the recorded route spline and the lane target
  -- is clamped to the full-body safe corridor in calculateSteering().
  local originalFailure=planFailure or (not nextPlan and "NO_PLAN" or nil)
  local fallbackKind=nil
  if not nextPlan then
    -- The spline follower below is the deterministic fallback. An optimiser
    -- search failure is not evidence that the road is blocked and must never
    -- command a stationary car on a verified route.
    fallbackKind="ROUTE_SPLINE"
    planFailure=planFailure or originalFailure or "NO_PLAN"
  end

  if nextPlan ~= p.racingPlan then
    p.racingPlanGeneration = (p.racingPlanGeneration or 0) + 1
  end
  p.racingPlan=nextPlan
  p.racingPlanStartProgress=p.routeProgress
  p.racingPlanGlobal=false
  -- Search failure falls back to the recorded route spline. Only NO_FIT means
  -- the vehicle physically cannot fit the immediate corridor and may stop.
  p.racingPlanBlocked=nextPlan==nil and planFailure=="NO_FIT"
  p.racingPlanFailure=p.racingPlanBlocked and
    (planFailure or originalFailure or "NO_SAFE_PATH") or nil
  p.racingPlanFallback=fallbackKind
  p.racingPlanTrafficBlocked=false
  p.racingPlanTrafficBlockedDistance=nil
  p.racingPlanBlockedDistance=p.racingPlan and
    p.racingPlan.blockedDistance or nil
  if fallbackKind and (p.racingPlanLastFallback~=fallbackKind or
      p.racingPlanLastFallbackReason~=originalFailure) then
    H.log("RACE_LINE_FALLBACK id=%d mode=%s type=%s cause=%s",
      carIndex,mode,fallbackKind,tostring(originalFailure))
  end
  p.racingPlanLastFallback=fallbackKind
  p.racingPlanLastFallbackReason=originalFailure
  if p.racingPlanBlocked then
    H.log("RACE_LINE_BLOCKED id=%d reason=HARD_STOP_NO_SAFE_PATH cause=%s",
      carIndex,tostring(p.racingPlanFailure))
  end
  if p.racingPlanMode~=mode then
    H.log("RACE_LINE id=%d mode=%s base=%.2f target=%.2f curve=%.4f horizon=%.1f",
      carIndex,mode,base,safeNumber(p.racingPlan and p.racingPlan.points[2] and
      p.racingPlan.points[2].offset,base),
      safeNumber(p.racingPlan and p.racingPlan.curvature[2]),horizon)
  end
  p.racingPlanMode=mode
  p.racingPlanTargetOffset=base
  -- Keep the plan's origin close enough to the car that the preview point
  -- remains inside the sampled horizon even at extreme speed.
  p.racingPlanTimer=math.min(0.65,20.0/math.max(30.0,speed))
  if p.racingPlan then
    p.racingPlanCurvature=safeNumber(p.racingPlan.curvature[2])
    local feature=p.racingPlan.feature and p.racingPlan.feature[2] or "UNKNOWN"
    if feature~=p.racingPlanFeature then
      p.racingPlanFeature=feature
      H.log("RACE_FEATURE id=%d type=%s curvature=%.5f horizon=%.1f",
        carIndex,tostring(feature),p.racingPlanCurvature,
        safeNumber(p.racingPlan.horizon))
    end
  end
end

local function safeFollowingSpeed(gap,leaderSpeed,brakeAccel)
  local available=math.max(0,gap-math.max(0,safeNumber(state.followGap,8)))
  local decel=clamp(safeNumber(brakeAccel,CFG.BRAKE_ACCEL),2.5,22.0)
  local reactionTerm=decel*0.45
  local leader=safeNumber(leaderSpeed)
  if leader<0 then
    -- Include reaction distance as well as braking distance for an oncoming
    -- vehicle; the result is the maximum speed that can still stop in gap.
    local opposingSpeed=-leader
    local radicand=2*decel*available+
      2*opposingSpeed*reactionTerm+reactionTerm*reactionTerm
    return math.max(0,math.sqrt(math.max(0,radicand))-
      opposingSpeed-reactionTerm)
  end
  -- Solve v*t_reaction + (v^2-v_leader^2)/(2*a) <= available.
  return math.max(0,math.sqrt(math.max(0,leader*leader+
    2*decel*available+reactionTerm*reactionTerm))-reactionTerm)
end

local function updateTrafficControl(carIndex,car,p,speed,targetSpeed,dt)
  local laneOffset=safeNumber(p.coordinatorOffset,p.baseLaneOffset or p.latOff or 0)
  -- When running freely, follow and collision checks must use the optimized
  -- path actually being driven, not the coordinator's dormant home-lane slot.
  if p.racingPlanGlobal and p.racingPlan and p.routeProgress~=nil then
    local pathNow=RacingLine.sample(p.racingPlan,p.routeProgress)
    if pathNow and type(pathNow.offset)=="number" then
      laneOffset=pathNow.offset
    end
  end
  p.trafficTargetOffset=laneOffset
  local gap,leaderSpeed,leaderIndex,leaderLateral=
    carAheadInLane(carIndex,car,laneOffset)
  -- Once a passing corridor is reserved, the vehicle being passed is no
  -- longer a FOLLOW target. Treating its body as a same-lane leader while
  -- the passer still straddles the lane markings applies braking at the
  -- exact moment it must finish moving sideways.
  if p.passTargetIndex~=nil and leaderIndex==p.passTargetIndex then
    gap=nil
    leaderSpeed=nil
    leaderIndex=nil
    leaderLateral=nil
  end
  p.trafficLeaderIndex=leaderIndex or -1
  p.trafficGap=gap or -1
  p.trafficLeaderSpeed=leaderSpeed or 0
  if p.emergencyEscape then
    p.trafficAction="EMERGENCY_ESCAPE"
    p.trafficReason="physical_lateral_clearance"
    p.trafficPriority=1100000
    -- FOLLOW braking against the obstacle being escaped would prevent any
    -- lateral movement. Keep a controlled crawl, unless another oncoming
    -- conflict has explicitly ordered this car to stop.
    local escapeSpeed=clamp(math.max(0,safeNumber(gap,8.0))*0.55,2.5,5.0)
    if p.coordinatorConflictSpeed~=nil then
      escapeSpeed=math.min(escapeSpeed,p.coordinatorConflictSpeed)
      p.trafficAction="CONFLICT_BRAKE"
      p.trafficReason="head_on_yield"
    end
    return escapeSpeed
  end
  if p.passTargetIndex~=nil then
    p.trafficAction="PASSING"
    p.trafficReason="coordinator_lane_reserved"
    p.trafficPriority=1000000
  elseif p.yieldingFor~=nil then
    p.trafficAction="YIELDING"
    p.trafficReason="proactive_lane_release"
    p.trafficPriority=900000
  else
    p.trafficAction=gap and "FOLLOW" or "OPEN"
    p.trafficReason=gap and "same_lane_vehicle" or "assigned_lane_clear"
    p.trafficPriority=0
  end
  if gap~=nil then
    local safeSpeed=safeFollowingSpeed(gap,leaderSpeed or 0,p.brakeAccelEstimate)
    targetSpeed=math.min(targetSpeed,safeSpeed)
  end
  -- Keep the coordinator's no-slot decision authoritative even if the
  -- ordinary lane-based detector misses an off-line or partially displaced car.
  if p.coordinatorConflictSpeed~=nil then
    targetSpeed=math.min(targetSpeed,p.coordinatorConflictSpeed)
    p.trafficAction="CONFLICT_BRAKE"
    p.trafficReason="no_safe_lane_reserved"
  end
  return targetSpeed
end

-- One deterministic traffic pass runs before any car receives controls.
-- Lane 1 is the rightmost slot (negative lateral offset); the highest slot
-- is the leftmost passing lane. Every slot is derived from the recorded bounds.
local function coordinatorLaneGeometry(seg,car)
  local left,right=H.boundsAt(seg)
  local width=right-left
  if width<=0.1 then return {left=(left+right)*0.5,right=(left+right)*0.5,
    count=1,centers={(left+right)*0.5}} end
  local count=clamp(math.floor((width+1.0)/4.0),1,4)
  local carWidth=math.max(1.5,safeNumber(car and car.aabbSize and car.aabbSize.x,2.0))
  while count>1 and width/count<carWidth+0.55 do count=count-1 end
  local slotWidth=width/count
  local centers={}
  for lane=1,count do centers[lane]=left+(lane-0.5)*slotWidth end
  return {left=left,right=right,count=count,slotWidth=slotWidth,centers=centers}
end

local function coordinatorTravelSign(record)
  if not record or not record.p or record.p.routeProgress==nil then return 1 end
  local sample=Geometry.sample(state.routeGeometry,record.p.routeProgress)
  if not sample then return 1 end
  -- Direction is a property of the car's orientation relative to the route,
  -- not its instantaneous velocity. In a tight bend, lateral slip can make
  -- velocity project backwards onto the local tangent even while the car is
  -- facing and driving along the route. That false sign change classifies two
  -- same-direction cars as head-on and makes the coordinator stop both.
  local look=record.car and record.car.look
  if look then
    local along=safeNumber(look.x)*sample.tx+safeNumber(look.z)*sample.tz
    if math.abs(along)>0.25 then return along>0 and 1 or -1 end
  end
  local stored=record.p.routeTravelSign
  if stored==1 or stored==-1 then return stored end
  local velocity=record.car and record.car.velocity
  if velocity then
    local along=safeNumber(velocity.x)*sample.tx+
      safeNumber(velocity.z)*sample.tz
    if math.abs(along)>1.0 then return along>0 and 1 or -1 end
  end
  return 1
end

local function coordinatorGap(a,b)
  if not a or not b or a.p.routeProgress==nil or b.p.routeProgress==nil then return nil end
  local ownSample=Geometry.sample(state.routeGeometry,a.p.routeProgress)
  if not ownSample then return nil end
  local ownSign=coordinatorTravelSign(a)
  local otherSign=coordinatorTravelSign(b)
  if ownSign==otherSign then
    return routeGap(a.p.routeProgress,b.p.routeProgress)*ownSign
  end
  local longitudinal=relativeToRoute(b.car.position,ownSample)
  return longitudinal*ownSign
end

local function coordinatorSameDirection(a,b)
  return coordinatorTravelSign(a)==coordinatorTravelSign(b)
end

-- Test the physical lateral corridor occupied by another car, including
-- its already-reserved lane transition. Lane numbers are local to a road
-- segment and are not globally meaningful around bends; never use lane-index
-- equality as proof that two vehicles occupy the same space.
local function coordinatorLateralOverlap(owner,other,targetCenter)
  local ownHalf=math.max(0.75,
    safeNumber(owner.car.aabbSize and owner.car.aabbSize.x,2.0)*0.5)
  local otherHalf=math.max(0.75,
    safeNumber(other.car.aabbSize and other.car.aabbSize.x,2.0)*0.5)
  local current=safeNumber(other.p.latOff,targetCenter)
  local target=current
  if other.managed and other.lanes then
    local targetLane=other.p.coordinatorTargetLane or other.p.coordinatedLane
    target=safeNumber(other.lanes.centers[targetLane],current)
  end
  local occupiedMin=math.min(current,target)-otherHalf
  local occupiedMax=math.max(current,target)+otherHalf
  return targetCenter+ownHalf+0.35>occupiedMin and
    targetCenter-ownHalf-0.35<occupiedMax
end

local function coordinatorLaneFree(owner,targetLane,records,window)
  local center=owner.lanes.centers[targetLane]
  if center==nil then return false end
  for _,other in ipairs(records) do
    if other.index~=owner.index and other.p.routeProgress~=nil then
      local gap=coordinatorGap(owner,other)
      if gap~=nil and coordinatorLateralOverlap(owner,other,center) then
        local otherHalf=math.max(1.5,
          safeNumber(other.car.aabbSize and other.car.aabbSize.z,4.5)*0.5)
        local ownHalf=math.max(1.5,
          safeNumber(owner.car.aabbSize and owner.car.aabbSize.z,4.5)*0.5)
        local lateralDelta=math.abs(center-
          safeNumber(owner.p.latOff,owner.p.coordinatorOffset or center))
        -- Reserve the target lane for the complete smoothstep manoeuvre.
        -- A 2.2 m/s² lateral-acceleration budget avoids snap lane changes
        -- that previously produced sudden yaw and spins in dense packs.
        local nominalTransitionTime=math.sqrt(5.8*lateralDelta/2.2)
        local transitionTime=clamp(nominalTransitionTime,2.0,3.8)
        local transitionDistance=math.max(22.0,owner.speed*transitionTime)
        transitionTime=math.max(transitionTime,
          transitionDistance/math.max(8.0,owner.speed))
        -- Only a real lateral footprint intersection can occupy this slot.
        -- Longitudinal separation and closing speed then decide whether that
        -- intersection is relevant before the lane change completes.
        local sameDirection=coordinatorSameDirection(owner,other)
        local closing
        if sameDirection then
          closing=gap>=0 and owner.speed-other.speed or other.speed-owner.speed
        else
          closing=owner.speed+other.speed
        end
        local distance=math.abs(gap)
        local physicalGap=ownHalf+otherHalf
        local reservationGap=math.max(window or 8.0,ownHalf+otherHalf+5.0)
        local conflict=distance<=physicalGap
        -- A same-direction leader ahead owns its line, but it does not
        -- reserve the entire lane indefinitely. If it is pulling away (or
        -- the follower is slower), the follower may merge behind it.
        -- Only positive closing speed can turn the longitudinal gap into
        -- a future conflict during the lane-change interval.
        if not conflict and closing>0.5 then
          conflict=distance-closing*transitionTime<=reservationGap
        end
        if conflict then return false end
      end
    end
  end
  return true
end

-- Emergency lane checks use predicted collision time, not the normal
-- reservation horizon. A distant car travelling away from the escape slot
-- must not make a physically empty adjacent lane appear occupied.
local function coordinatorEmergencyLaneFree(owner,targetLane,records)
  local center=owner.lanes.centers[targetLane]
  if center==nil then return false,"NO_LANE_GEOMETRY" end
  local ownHalf=math.max(1.5,
    safeNumber(owner.car.aabbSize and owner.car.aabbSize.z,4.5)*0.5)
  local ownLatHalf=math.max(0.75,
    safeNumber(owner.car.aabbSize and owner.car.aabbSize.x,2.0)*0.5)
  local lateralDelta=math.abs(center-safeNumber(owner.p.latOff,center))
  -- Match the 2.2 m/s² smoothstep manoeuvre used by normal traffic moves.
  local transitionTime=clamp(
    math.sqrt(5.8*math.max(0.15,lateralDelta)/2.2),2.0,3.8)
  for _,other in ipairs(records) do
    if other.index~=owner.index and other.p.routeProgress~=nil then
      local gap=coordinatorGap(owner,other)
      if gap~=nil then
        local otherHalf=math.max(1.5,
          safeNumber(other.car.aabbSize and other.car.aabbSize.z,4.5)*0.5)
        local otherLatHalf=math.max(0.75,
          safeNumber(other.car.aabbSize and other.car.aabbSize.x,2.0)*0.5)
        -- Include the other car's measured footprint and any committed
        -- lateral transition. Segment-local lane indices are deliberately
        -- ignored: a bend can change lane numbering without moving a car.
        local physicalOverlap=coordinatorLateralOverlap(owner,other,center)
        if physicalOverlap then
          local minGap=ownHalf+otherHalf+3.0
          local closing
          local sameDirection=coordinatorSameDirection(owner,other)
          if sameDirection then
            closing=gap>=0 and owner.speed-other.speed or other.speed-owner.speed
          else
            closing=owner.speed+other.speed
          end
          local distance=math.abs(gap)
          local physicalGap=ownHalf+otherHalf
          local timeToConflict=math.huge
          -- A body overlap is always a conflict. For same-direction traffic,
          -- a close leader blocks the destination even while stopped, but a
          -- close follower does not: it matters only if it is catching up.
          if distance<=physicalGap then
            timeToConflict=0
          elseif not sameDirection and distance<=minGap then
            timeToConflict=0
          elseif closing>0.5 then
            timeToConflict=math.max(0,distance-minGap)/closing
          end
          if timeToConflict<=transitionTime+0.65 then
            return false,string.format("PREDICTED_OCCUPANCY_%d",other.index),
              gap,closing,timeToConflict
          end
        end
      end
    end
  end
  return true
end

local function coordinatorEmergencyMove(record,targetLane,records,otherIndex)
  local p=record.p
  local current=p.coordinatedLane or 1
  if targetLane<1 or targetLane>record.lanes.count or targetLane==current then
    return false
  end
  local step=targetLane>current and 1 or -1
  local laneFree,rejectReason,rejectGap,rejectClosing,rejectTTC=true,nil,nil,nil,nil
  -- A multi-slot escape is allowed only when every crossed slot is clear.
  -- This prevents the controller from cutting through an occupied lane.
  local lane=current+step
  while true do
    laneFree,rejectReason,rejectGap,rejectClosing,rejectTTC=
      coordinatorEmergencyLaneFree(record,lane,records)
    if not laneFree then break end
    if lane==targetLane then break end
    lane=lane+step
  end
  if not laneFree then
    H.log("TRAFFIC_EMERGENCY_LANE_REJECT id=%d lane=%d reason=%s gap=%.2f closing=%.2f ttc=%.2f",
      record.index,targetLane,tostring(rejectReason),safeNumber(rejectGap,999),
      safeNumber(rejectClosing),safeNumber(rejectTTC,999))
    return false
  end
  local fromOffset=safeNumber(p.latOff,record.lanes.centers[current])
  local targetOffset=record.lanes.centers[targetLane]
  local lateralDelta=math.abs(targetOffset-fromOffset)
  local transitionTime=clamp(
    math.sqrt(5.8*math.max(0.15,lateralDelta)/2.2),2.0,3.8)
  p.coordinatorFromLane=current
  p.coordinatorTargetLane=targetLane
  p.coordinatorTransitionStartProgress=safeNumber(p.routeProgress)
  p.coordinatorTransitionDistance=math.max(22.0,
    record.speed*transitionTime)
  p.coordinatedLane=targetLane
  p.coordinatorOffset=targetOffset
  p.baseLaneOffset=p.coordinatorOffset
  p.laneOffset=p.coordinatorOffset
  p.coordinatorChangeT=transitionTime
  -- A separate physical escape controller owns steering until the adjacent
  -- lane is reached; ordinary racing-line smoothing must not cancel it.
  p.emergencyEscape=true
  p.emergencyTargetOffset=p.coordinatorOffset
  p.emergencyObstacleIndex=otherIndex
  p.emergencySteerFullLock=false
  p.emergencyUntil=1.25
  p.emergencyBlockedT=0
  p.emergencyRescueReady=false
  p.passTargetIndex=nil
  p.yieldingFor=nil
  p.coordinatorReturn=false
  p.overtakeSide=targetLane>current and 1 or -1
  p.racingPlanTimer=0
  p.racingPlanTargetOffset=nil
  p.racingPlan=nil
  H.log("TRAFFIC_EMERGENCY_EVASION id=%d from=%d to=%d obstacle=%d speed=%.2f",
    record.index,current,targetLane,otherIndex or -1,record.speed)
  return true
end

local function coordinatorEmergencyHold(record,obstacleIndex,dt,reason)
  if not record or not record.managed then return end
  local p=record.p
  p.coordinatorConflictSpeed=0.0
  if not p.emergencyBlockedByOncoming then
    p.emergencyBlockedT=safeNumber(p.emergencyBlockedT)+math.max(0,dt or 0)
  end
  p.emergencyBlockedByOncoming=true
  p._headOnActive=true
  p.emergencyRescueReady=p.emergencyBlockedT>=10.0
  p.trafficAction="EMERGENCY_WAIT"
  p.trafficReason=reason or "head_on_no_safe_lane"
  if not p.headOnWaitLogged then
    p.headOnWaitLogged=true
    H.log("TRAFFIC_HEADON_HOLD id=%d obstacle=%d reason=%s blocked=%.2f",
      record.index,obstacleIndex or -1,tostring(p.trafficReason),
      safeNumber(p.emergencyBlockedT))
  end
end

local function coordinatorMove(record,targetLane,records,reason,otherIndex)
  -- Emergency escape owns its lane reservation until the physical manoeuvre
  -- finishes. Ordinary PASS/YIELD/RETURN must never overwrite that decision.
  if record.p.emergencyEscape then return false end
  local current=record.p.coordinatedLane or 1
  if targetLane<1 or targetLane>record.lanes.count or targetLane==current then
    return false
  end
  local step=targetLane>current and 1 or -1
  local lane=current+step
  while true do
    if not coordinatorLaneFree(record,lane,records,8.0) then return false end
    if lane==targetLane then break end
    lane=lane+step
  end
  local fromOffset=safeNumber(record.p.latOff,record.lanes.centers[current])
  local targetOffset=record.lanes.centers[targetLane]
  local lateralDelta=math.abs(targetOffset-fromOffset)
  local transitionTime=clamp(math.sqrt(5.8*lateralDelta/2.2),2.0,3.8)
  record.p.coordinatorFromLane=current
  record.p.coordinatorTargetLane=targetLane
  record.p.coordinatorTransitionStartProgress=safeNumber(record.p.routeProgress)
  record.p.coordinatorTransitionDistance=math.max(22.0,
    record.speed*transitionTime)
  record.p.coordinatedLane=targetLane
  record.p.coordinatorOffset=targetOffset
  record.p.baseLaneOffset=record.p.coordinatorOffset
  record.p.laneOffset=record.p.coordinatorOffset
  record.p.coordinatorChangeT=transitionTime
  if reason=="PASS" then
    record.p.passTargetIndex=otherIndex
    record.p.yieldingFor=nil
    record.p.coordinatorReturn=false
    record.p.overtakeSide=targetLane>current and 1 or -1
  elseif reason=="YIELD" then
    record.p.passTargetIndex=nil
    record.p.yieldingFor=otherIndex
    record.p.coordinatorReturn=false
    record.p.overtakeSide=0
  else
    record.p.passTargetIndex=nil
    record.p.yieldingFor=nil
    record.p.overtakeSide=0
  end
  record.p.racingPlanTimer=0
  record.p.racingPlanTargetOffset=nil
  H.log("TRAFFIC_LANE_CHANGE id=%d from=%d to=%d reason=%s other=%d",
    record.index,current,targetLane,reason,otherIndex or -1)
  return true
end

function Driver.prepareTraffic(sim,driveOrder,dt)
  refreshRouteMetrics()
  if not sim or not state.routeGeometry then return end
  local records={}
  local managedSet={}
  for _,index in ipairs(driveOrder or {}) do
    managedSet[index]=true
  end
  for _,index in ipairs(driveOrder or {}) do
    local car=ac.getCar(index)
    if car and car.isActive then
      local p=state.p[index]
      if not p then newPersonality(index,car);p=state.p[index] end
      local speed=math.max(0,safeNumber(car.speedMs))
      local previousProgress=p.routeProgress
      local progress,lateral,seg=routeProjection(car,p.segIdx,
        not p.routeLocked,p.routeProgress,speed,dt)
      if progress~=nil then
        local routeSample=Geometry.sample(state.routeGeometry,progress)
        if routeSample and previousProgress~=nil then
          -- Use route-progress direction as the primary signal. Projected
          -- velocity can point backwards during a lateral slide and falsely
          -- classify a same-direction pack as head-on traffic.
          local delta=routeGap(previousProgress,progress)
          if math.abs(delta)>0.08 then
            p.routeTravelSign=delta>0 and 1 or -1
          end
        elseif routeSample and car.look then
          local along=safeNumber(car.look.x)*routeSample.tx+
            safeNumber(car.look.z)*routeSample.tz
          if math.abs(along)>0.40 then
            p.routeTravelSign=along>0 and 1 or -1
          end
        end
        p.routeTravelSign=p.routeTravelSign or 1
        p._headOnWasBlocked=p.emergencyBlockedByOncoming==true
        p._headOnActive=false
        p.emergencyBlockedByOncoming=false
        p.routeProgress=progress;p.routeLocked=true
        p.segIdx=seg or p.segIdx;p.latOff=lateral or p.latOff
        p.projectionLost=false
        if p.coordinatorFromLane and
            math.abs((lateral or p.latOff or 0)-
              safeNumber(p.coordinatorOffset,0))<0.30 then
          p.coordinatorFromLane=nil
        end
        local lanes=coordinatorLaneGeometry(p.segIdx,car)
        if p.coordinatedLane~=nil then
          p.coordinatedLane=clamp(p.coordinatedLane,1,lanes.count)
          p.homeLane=clamp(p.homeLane or p.coordinatedLane,1,lanes.count)
          p.coordinatorOffset=lanes.centers[p.coordinatedLane]
          if p.emergencyEscape then
            p.emergencyTargetOffset=p.coordinatorOffset
          end
        end
        p.coordinatorLaneCount=lanes.count
        p.coordinatorChangeT=math.max(0,safeNumber(p.coordinatorChangeT)-dt)
        records[#records+1]={index=index,car=car,p=p,lanes=lanes,
          speed=speed,accel=clamp(safeNumber(p.accelEstimate,4.0),0.5,18.0),
          managed=true}
      else
        p.projectionLost=true
        p.trafficAction="ROUTE_LOST"
        p.trafficReason="coordinator_projection_failed"
      end
    end
  end
  -- Include the manually controlled player and any non-managed active car as
  -- read-only obstacles. The coordinator may route AI around them, never move them.
  for index=0,sim.carsCount-1 do
    if not managedSet[index] then
      local car=ac.getCar(index)
      if car and car.isActive then
        local progress,lateral,seg=routeProjection(car,1,true,nil,
          math.max(0,safeNumber(car.speedMs)),dt)
        if progress~=nil then
          local lanes=coordinatorLaneGeometry(seg or 1,car)
          local lane,best=1,math.huge
          for n=1,lanes.count do
            local error=math.abs(lanes.centers[n]-(lateral or 0))
            if error<best then best=error;lane=n end
          end
          records[#records+1]={index=index,car=car,
            p={routeProgress=progress,routeLocked=true,segIdx=seg or 1,
              latOff=lateral or 0,coordinatedLane=lane,
              coordinatorTargetLane=lane},
            lanes=lanes,speed=math.max(0,safeNumber(car.speedMs)),
            accel=0,managed=false}
        end
      end
    end
  end
  if #records==0 then return end
  -- Clear the per-frame coordinator safety cap before resolving this frame.
  for _,rec in ipairs(records) do
    if rec.managed then rec.p.coordinatorConflictSpeed=nil end
  end

  -- Initialise the field by measured acceleration rank, then place nearby
  -- cars in the least-conflicted slot. This is not tied to car IDs or spawn order.
  local unassigned={}
  for _,rec in ipairs(records) do
    if rec.managed and rec.p.coordinatedLane==nil then
      unassigned[#unassigned+1]=rec
    end
  end
  table.sort(unassigned,function(a,b)
    if math.abs(a.accel-b.accel)>0.08 then return a.accel>b.accel end
    return a.p.routeProgress<b.p.routeProgress
  end)
  local assigned={}
  for _,rec in ipairs(records) do
    if not rec.managed or rec.p.coordinatedLane~=nil then
      assigned[#assigned+1]=rec
    end
  end
  for rank,rec in ipairs(unassigned) do
    local preferred=rec.lanes.count
    if #unassigned>1 then
      preferred=clamp(rec.lanes.count-
        math.floor((rank-1)*rec.lanes.count/#unassigned),1,rec.lanes.count)
    end
    local bestLane,bestCost=preferred,math.huge
    for lane=1,rec.lanes.count do
      local nearby=0
      for _,other in ipairs(assigned) do
        if other.p.coordinatedLane==lane then
          local gap=coordinatorGap(rec,other)
          if gap and math.abs(gap)<32.0 then nearby=nearby+1 end
        end
      end
      local cost=nearby*100.0+math.abs(lane-preferred)*1.5
      if lane==rec.p.coordinatedLane then cost=cost-0.5 end
      if cost<bestCost then bestCost=cost;bestLane=lane end
    end
    rec.p.coordinatedLane=bestLane
    rec.p.homeLane=bestLane
    rec.p.coordinatorOffset=rec.lanes.centers[bestLane]
    rec.p.baseLaneOffset=rec.p.coordinatorOffset
    rec.p.laneOffset=rec.p.coordinatorOffset
    rec.p.coordinatorTargetLane=bestLane
    assigned[#assigned+1]=rec
    H.log("TRAFFIC_LANE_INIT id=%d lane=%d/%d accel=%.2f",
      rec.index,bestLane,rec.lanes.count,rec.accel)
  end

  -- Existing assignments are retained unless a real predicted conflict exists.
  -- Resolve the closest/highest-closing pairs first so both cars see one decision.
  table.sort(records,function(a,b)
    if a.p.routeProgress~=b.p.routeProgress then
      return a.p.routeProgress<b.p.routeProgress
    end
    return a.index<b.index
  end)
  local handled={}
  for i=1,#records do
    local a=records[i]
    for j=i+1,#records do
      local b=records[j]
      local gap=coordinatorGap(a,b)
      if gap~=nil then
        local follower,leader,distance
        if gap>=0 then follower,leader,distance=a,b,gap
        else follower,leader,distance=b,a,-gap end
        local closing=follower.speed-leader.speed+
          math.max(0.0,follower.accel-leader.accel)*0.35
        local followerHalf=math.max(1.5,
          safeNumber(follower.car.aabbSize and follower.car.aabbSize.z,4.5)*0.5)
        local leaderHalf=math.max(1.5,
          safeNumber(leader.car.aabbSize and leader.car.aabbSize.z,4.5)*0.5)
        local slotWidth=math.max(2.8,safeNumber(follower.lanes.slotWidth,3.5))
        local function transitionTime(rec)
          local limit=clamp(
            safeNumber(rec.p.lateralAccelLimit,CFG.MAX_LATERAL_ACCEL)*0.65,4.0,12.0)
          local distance=math.max(22.0,rec.speed*math.sqrt(6.0*slotWidth/limit))
          return distance/math.max(8.0,rec.speed)
        end
        local maneuverTime=math.max(transitionTime(follower),transitionTime(leader))
        local trigger=followerHalf+leaderHalf+
          math.max(5.0,math.max(0,closing)*maneuverTime+5.0)
        local sameDirection=coordinatorSameDirection(follower,leader)
        local followerHalfWidth=math.max(0.75,
          safeNumber(follower.car.aabbSize and follower.car.aabbSize.x,2.0)*0.5)
        local leaderHalfWidth=math.max(0.75,
          safeNumber(leader.car.aabbSize and leader.car.aabbSize.x,2.0)*0.5)
        -- Two cars are in conflict only when their physical lateral footprints
        -- overlap (or this is the explicitly paired emergency manoeuvre).
        -- Matching lane IDs alone is insufficient on a curved route.
        local lateralOverlap=math.abs(
          safeNumber(follower.p.latOff)-safeNumber(leader.p.latOff))<
          followerHalfWidth+leaderHalfWidth+0.35
        local emergencyPair=
          (follower.p.emergencyEscape and follower.p.emergencyObstacleIndex==leader.index) or
          (leader.p.emergencyEscape and leader.p.emergencyObstacleIndex==follower.index)
        -- Distinct reserved lanes remain authoritative while two cars settle
        -- into their lane centres after a pass. A temporary swept-body
        -- overlap must not revoke lane ownership or stop the trailing car.
        local activeLaneReservation =
          follower.p.passTargetIndex~=nil or follower.p.yieldingFor~=nil or
          follower.p.emergencyEscape or follower.p.coordinatorReturn or
          safeNumber(follower.p.coordinatorChangeT)>0.15 or
          leader.p.passTargetIndex~=nil or leader.p.yieldingFor~=nil or
          leader.p.emergencyEscape or leader.p.coordinatorReturn or
          safeNumber(leader.p.coordinatorChangeT)>0.15
        local distinctReservedLanes=sameDirection and
          follower.managed and leader.managed and
          follower.p.coordinatedLane~=nil and leader.p.coordinatedLane~=nil and
          follower.p.coordinatedLane~=leader.p.coordinatedLane and
          activeLaneReservation
        local sameLane=emergencyPair or (lateralOverlap and not distinctReservedLanes)
        local conflictDistance=sameDirection and distance<trigger or
          (not sameDirection and math.abs(gap)<math.max(5.0,
            (follower.speed+leader.speed)*1.5+5.0))
        if sameLane and conflictDistance and
            not handled[follower.index..":"..leader.index] then
          handled[follower.index..":"..leader.index]=true
          local lane=follower.p.coordinatedLane
          local moved=false
          -- Emergency sidestep is reserved for a genuinely stopped/crawling
          -- vehicle ahead. A merely slower moving car is handled by normal
          -- pass/follow logic; relative speed alone must never trigger escape.
          local emergencyCandidate=sameDirection and
            distance>0.0 and
            distance<math.max(14.0,follower.speed*0.95+5.0) and
            leader.speed<=EMERGENCY_TARGET_MAX_SPEED
          if not sameDirection then
            -- Head-on conflict: exactly one managed car gets the escape lane.
            -- The other car is held at zero speed until lateral clearance exists.
            local evasive,blocker
            if follower.p.emergencyEscape and leader.p.emergencyEscape then
              if follower.index<leader.index then evasive,blocker=follower,leader
              else evasive,blocker=leader,follower end
            elseif follower.p.emergencyEscape then
              evasive,blocker=follower,leader
            elseif leader.p.emergencyEscape then
              evasive,blocker=leader,follower
            elseif follower.managed and leader.managed then
              if follower.index<leader.index then evasive,blocker=follower,leader
              else evasive,blocker=leader,follower end
            elseif follower.managed then
              evasive,blocker=follower,leader
            elseif leader.managed then
              evasive,blocker=leader,follower
            end
            if evasive and evasive.p.emergencyEscape then
              moved=true
            elseif evasive and evasive.managed then
              local candidates={}
              local current=evasive.p.coordinatedLane or 1
              for targetLane=1,evasive.lanes.count do
                if math.abs(targetLane-current)==1 then
                  candidates[#candidates+1]={
                    lane=targetLane,
                    cost=math.abs(evasive.lanes.centers[targetLane]-
                      safeNumber(evasive.p.latOff,evasive.lanes.centers[current]))
                  }
                end
              end
              table.sort(candidates,function(x,y) return x.cost<y.cost end)
              for _,candidate in ipairs(candidates) do
                if coordinatorEmergencyMove(evasive,candidate.lane,records,blocker and blocker.index) then
                  moved=true
                  break
                end
              end
            end
            if moved then
              if evasive and evasive.managed then
                evasive.p._headOnActive=true
                evasive.p.emergencyBlockedT=0
                evasive.p.emergencyRescueReady=false
                evasive.p.emergencyBlockedByOncoming=false
                if not evasive.p.headOnEvasionLogged then
                  evasive.p.headOnEvasionLogged=true
                  H.log("TRAFFIC_HEADON_EVASION id=%d obstacle=%d lane=%d",
                    evasive.index,blocker and blocker.index or -1,
                    safeNumber(evasive.p.coordinatedLane,-1))
                end
              end
              coordinatorEmergencyHold(blocker,evasive and evasive.index,dt,
                "head_on_evasion_wait")
            else
              coordinatorEmergencyHold(follower,leader.index,dt,"head_on_no_safe_lane")
              coordinatorEmergencyHold(leader,follower.index,dt,"head_on_no_safe_lane")
            end
          elseif emergencyCandidate then
            -- The dedicated same-direction emergency scan below owns the escape.
            moved=true
          elseif follower.managed and leader.managed then
            -- The leading car has right of way and keeps its chosen line.
            -- Only the follower searches for a passing corridor. Try every
            -- available lane, nearest first; never make the leader move aside.
            if follower.p.coordinatorChangeT<=0 then
              local candidates={}
              for targetLane=1,follower.lanes.count do
                if targetLane~=lane then
                  candidates[#candidates+1]={
                    lane=targetLane,
                    cost=math.abs(follower.lanes.centers[targetLane]-
                      safeNumber(follower.p.latOff,
                        follower.lanes.centers[lane]))
                  }
                end
              end
              table.sort(candidates,function(x,y) return x.cost<y.cost end)
              for _,candidate in ipairs(candidates) do
                if coordinatorMove(follower,candidate.lane,records,
                    "PASS",leader.index) then
                  moved=true
                  break
                end
              end
            end
          elseif follower.managed then
            -- The leading obstacle is not controlled by RoutePilot.
            if follower.p.coordinatorChangeT<=0 then
              local candidates={}
              for targetLane=1,follower.lanes.count do
                if targetLane~=lane then
                  candidates[#candidates+1]={
                    lane=targetLane,
                    cost=math.abs(follower.lanes.centers[targetLane]-
                      safeNumber(follower.p.latOff,
                        follower.lanes.centers[lane]))
                  }
                end
              end
              table.sort(candidates,function(x,y) return x.cost<y.cost end)
              for _,candidate in ipairs(candidates) do
                if coordinatorMove(follower,candidate.lane,records,
                    "PASS",leader.index) then
                  moved=true
                  break
                end
              end
            end
          elseif leader.managed then
            -- A human driver behind must not make a Race opponent surrender
            -- its racing lane. Hold the reserved line and let pace/defence
            -- decide the pass; never steer into the human's occupied space.
            leader.p.defendingFor=follower.index
            leader.p.yieldingFor=nil
            leader.p.coordinatorReturn=false
            if leader.p.lastDefendingFor~=follower.index then
              leader.p.lastDefendingFor=follower.index
              H.log("RACE_DEFEND id=%d opponent=%d lane=%d",
                leader.index,follower.index,lane)
            end
            moved=true
          end
          if not moved and sameDirection and follower.managed then
            -- A failed lane reservation is a mandatory braking decision,
            -- not permission to continue at the previous target speed.
            local safeSpeed=safeFollowingSpeed(distance,leader.speed,
              follower.p.brakeAccelEstimate)
            follower.p.coordinatorConflictSpeed=math.min(
              safeNumber(follower.p.coordinatorConflictSpeed,math.huge),
              safeSpeed)
          end
          if not moved and math.abs(gap)<5.0 then
            H.log("TRAFFIC_CONFLICT_NO_SLOT follower=%d leader=%d gap=%.2f lane=%d",
              follower.index,leader.index,math.abs(gap),lane)
          end
        end
      end
    end
  end

  -- Clear an oncoming wait timer only after that pair has actually separated.
  for _,rec in ipairs(records) do
    if rec.managed then
      local p=rec.p
      if p._headOnWasBlocked and not p._headOnActive then
        p.emergencyBlockedT=0
        p.emergencyRescueReady=false
      end
      if not p._headOnActive then
        p.headOnWaitLogged=false
        p.headOnEvasionLogged=false
      end
      p._headOnWasBlocked=nil
      p._headOnActive=nil
    end
  end

  -- Emergency escape has priority over ordinary passing/yielding. It checks
  -- every lane, not only the adjacent one, and never waits for the 3 s normal
  -- lane-change cooldown. A stopped/slow leader triggers the escape early.
  for _,rec in ipairs(records) do
    if rec.managed and not rec.p.emergencyEscape then
      local p=rec.p
      local current=p.coordinatedLane or 1
      local nearestGap,nearestIndex,nearestSpeed=nil,nil,nil
      for _,other in ipairs(records) do
        if other.index~=rec.index and
            coordinatorSameDirection(rec,other) then
          local gap=coordinatorGap(rec,other)
          local ownHalf=math.max(0.75,
            safeNumber(rec.car.aabbSize and rec.car.aabbSize.x,2.0)*0.5)
          local otherHalf=math.max(0.75,
            safeNumber(other.car.aabbSize and other.car.aabbSize.x,2.0)*0.5)
          local lateralOverlap=math.abs(
            safeNumber(other.p.latOff)-safeNumber(p.latOff))<
            ownHalf+otherHalf+0.35
          -- A transient footprint overlap during a managed pass must not
          -- revoke the distinct lane reservations of the two cars.
          local distinctReservedLanes=other.managed and
            other.p.coordinatedLane~=nil and p.coordinatedLane~=nil and
            other.p.coordinatedLane~=p.coordinatedLane
          -- Only a vehicle ahead can trigger a same-direction emergency.
          -- A car just behind/alongside must not be mistaken for an obstacle
          -- and force both vehicles into an emergency-stop deadlock.
          if lateralOverlap and not distinctReservedLanes and gap and gap>0.0 and
              (not nearestGap or gap<nearestGap) then
            nearestGap=gap
            nearestIndex=other.index
            nearestSpeed=other.speed
          end
        end
      end
      local dangerDistance=math.max(14.0,rec.speed*0.95+5.0)
      local emergencyDanger=nearestGap~=nil and
        nearestGap<dangerDistance and
        nearestSpeed<=EMERGENCY_TARGET_MAX_SPEED
      if emergencyDanger then
        local candidates={}
        for lane=1,rec.lanes.count do
          if lane~=current then
            candidates[#candidates+1]={
              lane=lane,
              cost=math.abs(rec.lanes.centers[lane]-
                safeNumber(p.latOff,rec.lanes.centers[current]))
            }
          end
        end
        table.sort(candidates,function(a,b) return a.cost<b.cost end)
        local chosen=nil
        for _,candidate in ipairs(candidates) do
          if coordinatorEmergencyMove(rec,candidate.lane,records,nearestIndex) then
            chosen=candidate.lane
            break
          end
        end
        if chosen then
          p.emergencyBlockedT=0
          p.emergencyRescueReady=false
          p.emergencyWaitLogged=false
        else
          p.emergencyBlockedT=safeNumber(p.emergencyBlockedT)+math.max(0,dt or 0)
          p.emergencyRescueReady=p.emergencyBlockedT>=10.0
          p.coordinatorConflictSpeed=0.0
          p.trafficAction="EMERGENCY_WAIT"
          p.trafficReason="all_lanes_occupied"
          if not p.emergencyWaitLogged then
            p.emergencyWaitLogged=true
            H.log("TRAFFIC_EMERGENCY_NO_LANE id=%d obstacle=%d gap=%.2f",
              rec.index,nearestIndex or -1,nearestGap)
          end
        end
      elseif not p.emergencyBlockedByOncoming then
        p.emergencyBlockedT=0
        p.emergencyRescueReady=false
        p.emergencyWaitLogged=false
      end
    end
  end

  -- Complete passes and return yielding cars only after the faster vehicle
  -- has cleared the full pair of vehicle lengths and the home slot is free.
  for _,rec in ipairs(records) do
    local p=rec.p
    if rec.managed and not p.emergencyEscape and p.passTargetIndex~=nil then
      local target
      for _,other in ipairs(records) do
        if other.index==p.passTargetIndex then target=other;break end
      end
      local gap=target and coordinatorGap(rec,target) or nil
      local clearance=math.max(8.0,
        safeNumber(rec.car.aabbSize and rec.car.aabbSize.z,4.5)*0.5+
        safeNumber(target and target.car.aabbSize and target.car.aabbSize.z,4.5)*0.5+3.0)
      if not target or (gap and gap< -clearance) then
        p.passTargetIndex=nil;p.overtakeSide=0
        p.coordinatorReturn=true
      end
    end
    if rec.managed and not p.emergencyEscape and p.yieldingFor~=nil then
      local faster
      for _,other in ipairs(records) do
        if other.index==p.yieldingFor then faster=other;break end
      end
      local gap=faster and coordinatorGap(rec,faster) or nil
      if not faster or (gap and gap>8.0) then
        p.yieldingFor=nil;p.coordinatorReturn=true
      end
    end
    if rec.managed and not p.emergencyEscape and p.coordinatorReturn and p.homeLane and
        p.coordinatedLane~=p.homeLane and p.coordinatorChangeT<=0 then
      local step=p.homeLane>p.coordinatedLane and 1 or -1
      if coordinatorLaneFree(rec,p.coordinatedLane+step,records,8.0) then
        coordinatorMove(rec,p.coordinatedLane+step,records,"RETURN",nil)
      end
      if p.coordinatedLane==p.homeLane then p.coordinatorReturn=false end
    end
    if rec.managed then
      p.coordinatorOffset=rec.lanes.centers[p.coordinatedLane] or p.coordinatorOffset
      p.baseLaneOffset=p.coordinatorOffset
      p.laneOffset=p.coordinatorOffset
    end
  end
end

local function readWheelSlip(car, p)
  -- Read the slip ratio from the driven axle, not the largest value on any
  -- wheel. A non-driven tyre's speed variation must not be mistaken for engine
  -- wheelspin; CSP tractionType is 0=RWD, 1=FWD, 2/3=AWD.
  local frontRatio,rearRatio=0,0
  local maxNormalizedDifference=0
  local hasSlipRatio=false
  local wheels=car and car.wheels
  if wheels then
    for i=0,3 do
      local wheel=wheels[i]
      if wheel then
        if type(wheel.slipRatio)=="number" then
          hasSlipRatio=true
          local ratio=math.max(0,safeNumber(wheel.slipRatio))
          if i<2 then
            frontRatio=math.max(frontRatio,ratio)
          else
            rearRatio=math.max(rearRatio,ratio)
          end
        end
        local speedDiff=safeNumber(wheel.speedDifference)
        local normalizedDiff=speedDiff/math.max(3.0,safeNumber(car.speedMs))
        maxNormalizedDifference=math.max(maxNormalizedDifference,normalizedDiff)
      end
    end
  end
  local tractionType=type(car and car.tractionType)=="number" and
    car.tractionType or safeNumber(p.tractionType,-1)
  p.tractionType=tractionType
  p.frontWheelSlipRatio=frontRatio
  p.rearWheelSlipRatio=rearRatio
  local drivenRatio
  if tractionType==0 then
    drivenRatio=rearRatio
  elseif tractionType==1 then
    drivenRatio=frontRatio
  else
    drivenRatio=math.max(frontRatio,rearRatio)
  end
  p.wheelSlipRatio=math.max(0,drivenRatio)
  p.wheelSlipSpeedDifference=math.max(0,maxNormalizedDifference)
  -- If CSP does not expose slipRatio, retain the speed-difference diagnostic
  -- but do not let it cut torque: it also changes naturally around corners.
  p.wheelSlip=hasSlipRatio and p.wheelSlipRatio or 0
  return p.wheelSlip
end

local function calculateThrottle(p, speed, targetSpeed, dt)
  local error=targetSpeed-speed
  p.throttleHeadroom=error
  -- The learned engine envelope is combined with the tyre friction circle.
  -- On straights the available longitudinal force is ample and the engine
  -- receives full throttle; near the lateral limit the pedal is proportioned
  -- so engine acceleration does not demand more grip than the tyres can give.
  local accelCapability=clamp(
    safeNumber(p.accelEstimate,4.0),0.5,14.0)
  local grip=clamp(
    safeNumber(p.lateralAccelLimit,CFG.MAX_LATERAL_ACCEL),7.5,20.0)
  local pathCurvature=math.abs(safeNumber(p.pathCurvature,
    safeNumber(p.steerCurvature)))
  local lateralDemand=speed*speed*pathCurvature
  local safeGrip=grip*0.99
  local longitudinalHeadroom=math.sqrt(math.max(0,
    safeGrip*safeGrip-math.min(safeGrip,lateralDemand)^2))
  local cornerTorqueLimit=clamp(
    longitudinalHeadroom/math.max(0.5,accelCapability),0,1.0)
  p.cornerLateralDemand=lateralDemand
  p.longitudinalGripHeadroom=longitudinalHeadroom
  p.cornerTorqueLimit=cornerTorqueLimit

  local accelResponse=clamp(accelCapability/4.0,0.85,1.35)
  local brakeResponse=clamp(
    safeNumber(p.brakeAccelEstimate,CFG.BRAKE_ACCEL)/
      math.max(1.0,CFG.BRAKE_ACCEL),0.90,1.25)
  local gas
  if error>0.20 then
    gas=CFG.MAX_GAS*cornerTorqueLimit
  else
    gas=clamp(error*CFG.GAS_GAIN*accelResponse*1.12,0,CFG.MAX_GAS)
    gas=math.min(gas,CFG.MAX_GAS*cornerTorqueLimit)
  end
  -- The full-lap profile already schedules braking before a corner.
  -- Small speed-tracking errors should be handled by coasting, not by a
  -- sharp brake pulse that throws away speed on otherwise fast sections.
  local overspeed=math.max(0,-error)
  local brakeError=math.max(0,
    overspeed-RACE_PACE.BRAKE_COAST_BAND)
  local brake=clamp(
    brakeError*CFG.BRAKE_GAIN*brakeResponse*1.05,0,CFG.MAX_BRAKE)

  -- Let the tyres use a wider traction window before intervening. The old
  -- 0.18–0.48 threshold removed up to 55% torque at ordinary corner-exit slip.
  local slip=math.max(0,safeNumber(p.wheelSlip))
  local slipStart=clamp(
    safeNumber(p.wheelspinSlipStart,RACE_PACE.TC_SLIP_START),0.15,0.55)
  local slipAmount=clamp((slip-slipStart)/
    math.max(0.01,RACE_PACE.TC_SLIP_FULL-slipStart),0,1)
  -- Wheelspin by itself is not a reason to choke acceleration. Keep torque
  -- when the car is tracking cleanly; apply the full traction cut only when
  -- wheelspin is accompanied by rear-axle slip, body slip or yaw instability.
  local instabilityAuthority=0.25+
    0.75*clamp(safeNumber(p.wheelspinRisk),0,1)
  local desiredScale=1.0-slipAmount*RACE_PACE.TC_MAX_CUT*instabilityAuthority
  p.tractionScale=p.tractionScale or 1.0
  if desiredScale<p.tractionScale then
    p.tractionScale=desiredScale
  else
    p.tractionScale=math.min(desiredScale,
      p.tractionScale+math.max(0,dt or 0)*RACE_PACE.TC_RECOVERY_RATE)
  end

  p.gasDemand=clamp(gas,0,CFG.MAX_GAS)
  gas=gas*p.tractionScale
  if error>=0 then brake=0 end
  p.gas=clamp(gas,0,CFG.MAX_GAS)
  p.brake=clamp(brake,0,CFG.MAX_BRAKE)
end

-- High-rate dynamics trace. This is observation-only: it never changes controls.
-- Stable running is sampled at 10 Hz; suspected instability is sampled at 20 Hz.
local function logRaceSpeedPlan(carIndex,car,p,speed,targetSpeed,dt)
  if not state.logsEnabled then return end
  p.speedPlanLogTimer=safeNumber(p.speedPlanLogTimer)+math.max(0,safeNumber(dt))
  if p.speedPlanLogTimer<0.50 then return end
  p.speedPlanLogTimer=0
  local targetDelta=targetSpeed-speed
  local underAcceleration=targetDelta>2.0 and safeNumber(p.gas)<0.80
  local tractionLimited=safeNumber(p.tractionScale,1.0)<0.92
  local cornerLimited=safeNumber(p.cornerTorqueLimit,1.0)<0.95
  if speed<=targetSpeed+1.0 and safeNumber(p.brake)<=0.05 and
      not underAcceleration and not tractionLimited and not cornerLimited then return end
  H.log("RACE_SPEED_PLAN id=%d model=%s speed=%.2f target=%.2f delta=%.2f gas=%.2f brake=%.2f tc=%.2f corner_torque=%.2f lateral_demand=%.2f long_headroom=%.2f source=%s section=%s target_section=%s section_id=%d target_section_id=%d profile_target=%.2f local_curve_v=%.2f limit_dist=%.1f limit_corner_k=%.5f limit_corner_v=%.2f limit_corner_i=%d curve_k=%.5f brake_acc=%.2f lateral_grip=%.2f accel_est=%.2f wheel_slip=%.2f slip_ratio=%.2f wheel_diff=%.2f road_k=%.5f plan_k=%.5f traffic=%s plan_global=%d",
    carIndex,tostring(p.racingPlan and p.racingPlan.modelId or "LOCAL"),
    safeNumber(speed),safeNumber(targetSpeed),targetDelta,safeNumber(p.gas),
    safeNumber(p.brake),safeNumber(p.tractionScale,1.0),
     safeNumber(p.cornerTorqueLimit,1.0),
     safeNumber(p.cornerLateralDemand),safeNumber(p.longitudinalGripHeadroom),
    tostring(p.speedLimitSource or "UNKNOWN"),
    tostring(p.speedLimitSection or "UNKNOWN"),
    tostring(p.speedLimitTargetSection or "UNKNOWN"),
    math.floor(safeNumber(p.speedLimitSectionId,-1)),
    math.floor(safeNumber(p.speedLimitTargetSectionId,-1)),
    safeNumber(p.profileTargetSpeed,-1),
    safeNumber(p.speedLimitCurveSpeed,-1),safeNumber(p.speedLimitDistance,-1),
    safeNumber(p.profileCornerCurvature),safeNumber(p.profileCornerSpeed,90.0),
    math.floor(safeNumber(p.profileCornerIndex,-1)),safeNumber(p.speedLimitCurvature),
    safeNumber(p.brakeAccelEstimate,CFG.BRAKE_ACCEL),
    safeNumber(p.lateralAccelLimit,CFG.MAX_LATERAL_ACCEL),
    safeNumber(p.accelEstimate,4.0),safeNumber(p.wheelSlip),
    safeNumber(p.wheelSlipRatio),safeNumber(p.wheelSlipSpeedDifference),
    safeNumber(p.roadCurvature0),safeNumber(p.pathCurvature),
    tostring(p.trafficAction or "UNKNOWN"),p.racingPlanGlobal and 1 or 0)
end

local function logDynamicsTrace(carIndex,car,p,dt,controlWriteOk)
  if not state.logsEnabled or not state.steeringDiagnostics then return end
  local speed=math.max(0,safeNumber(car.speedMs))
  if speed<15.0 then return end
  local velocity=car.velocity
  local localVelocity=car.localVelocity
  local angular=car.localAngularVelocity
  local look=car.look
  local slip=math.abs(safeNumber(p.slipAngle))
  local lateral=math.abs(safeNumber(p.lateralVelocity))
  local yaw=math.abs(safeNumber(p.measuredYawRate))
  local steering=math.abs(safeNumber(p.steerTarget))
  local unstable=slip>0.035 or lateral>0.8 or yaw>0.20 or steering>0.05
  local interval=unstable and 0.05 or 0.10
  p.dynTraceTimer=(p.dynTraceTimer or 0)+math.max(0,safeNumber(dt))
  if p.dynTraceTimer+1e-6<interval then return end
  p.dynTraceTimer=p.dynTraceTimer-interval
  if p.dynTraceTimer>interval then p.dynTraceTimer=0 end

  H.log("DYN_TRACE id=%d v=%.3f dt=%.4f pos=(%.3f,%.3f,%.3f) look=(%.5f,%.5f,%.5f) worldV=(%.4f,%.4f,%.4f) localV=(%.4f,%.4f,%.4f) omega=(%.5f,%.5f,%.5f) route=%.3f lateral=%.4f cross=%.4f head=%.5f roadK=%.6f slip=%.6f latV=%.5f yawLook=%.5f yawPhys=%.5f axleF=%.5f axleR=%.5f wheelSlip=%.5f pp=%.5f boundK=%.5f bound=%.5f raw=%.5f target=%.5f filtered=%.5f rateDemand=%.5f rateApplied=%.5f final=%.5f gas=%.4f brake=%.4f targetSpeed=%.3f offset=%.4f planOffset=%.4f planGen=%d planMode=%s controlOK=%d",
    carIndex,speed,math.max(0,safeNumber(dt)),
    safeNumber(car.position and car.position.x),safeNumber(car.position and car.position.y),
    safeNumber(car.position and car.position.z),
    safeNumber(look and look.x),safeNumber(look and look.y),safeNumber(look and look.z),
    safeNumber(velocity and velocity.x),safeNumber(velocity and velocity.y),safeNumber(velocity and velocity.z),
    safeNumber(localVelocity and localVelocity.x),safeNumber(localVelocity and localVelocity.y),
    safeNumber(localVelocity and localVelocity.z),
    safeNumber(angular and angular.x),safeNumber(angular and angular.y),safeNumber(angular and angular.z),
    safeNumber(p.routeProgress),safeNumber(p.latOff),safeNumber(p.crossTrackError),
    safeNumber(p.headingError),safeNumber(p.roadCurvature0),safeNumber(p.slipAngle),
    safeNumber(p.lateralVelocity),safeNumber(p.yawRate),safeNumber(p.measuredYawRate),
    safeNumber(p.frontAxleSlip),safeNumber(p.rearAxleSlip),safeNumber(p.wheelSlip),
    safeNumber(p.pursuitSteer),safeNumber(p.boundaryCurvatureSteer),safeNumber(p.boundarySteer),
    safeNumber(p.rawSteer),safeNumber(p.steerTarget),safeNumber(p.steerFiltered),
    safeNumber(p.steerRateLimitDemand),safeNumber(p.steerRateLimitApplied),
    safeNumber(p.steer),safeNumber(p.gas),safeNumber(p.brake),safeNumber(p.targetSpeed),
    safeNumber(p.laneOffsetCurrent),safeNumber(p.raceOffsetRaw),
    safeNumber(p.racingPlanGeneration),tostring(p.racingPlanMode or "NONE"),
    controlWriteOk and 1 or 0)
end

local function logSteeringDiagnostics(carIndex,car,p,dt,controlWriteOk)
  if not state.logsEnabled or not state.steeringDiagnostics then return end
  dt=math.max(0,safeNumber(dt))
  p.steerDiagTimer=(p.steerDiagTimer or 0)+dt
  p.steerEventCooldown=math.max(0,(p.steerEventCooldown or 0)-dt)
  local flags={}
  local function flag(name) flags[#flags+1]=name end
  local target=safeNumber(p.steerTarget)
  local final=safeNumber(p.steer)
  local previousTarget=p.diagPreviousTarget
  local previousFinal=p.diagPreviousFinal
  local targetOffset=safeNumber(p.steeringTargetOffset)
  local targetAlpha=safeNumber(p.steeringAlpha)
  local previousOffset=p.diagPreviousTargetOffset
  local previousAlpha=p.diagPreviousTargetAlpha
  local targetSource=p.steeringTargetSource or "NONE"

  if p.roadStraight and math.abs(target)>0.01 and
     not p.diagWasSteeringOnStraight then flag("STEER_ON_STRAIGHT") end
  if previousTarget and previousTarget*target<0 and
     math.abs(previousTarget)>0.02 and math.abs(target)>0.02 then flag("TARGET_SIGN_REVERSAL") end
  if previousFinal and previousFinal*final<0 and
     math.abs(previousFinal)>0.02 and math.abs(final)>0.02 then flag("FINAL_SIGN_REVERSAL") end
  if previousOffset~=nil and math.abs(targetOffset-previousOffset)>0.20 then flag("TARGET_OFFSET_JUMP") end
  if previousAlpha~=nil and math.abs(targetAlpha-previousAlpha)>0.015 then flag("TARGET_ANGLE_JUMP") end
  if p.diagPreviousTargetSource~=nil and p.diagPreviousTargetSource~=targetSource then flag("TARGET_SOURCE_CHANGED") end
  if p.diagPreviousPlanGeneration~=nil and
     p.diagPreviousPlanGeneration~=(p.racingPlanGeneration or 0) then flag("RACING_PLAN_REBUILT") end

  local expectedProgress=math.max(0,safeNumber(car.speedMs))*dt
  local progressDelta=safeNumber(p.frameProgressDelta)
  local steerProjectionDelta=safeNumber(p.projectionProgressDelta)
  if p.routeLocked and dt>0 and
     math.abs(progressDelta-expectedProgress)>math.max(1.0,expectedProgress*0.85) then flag("PROJECTION_STEP_MISMATCH") end
  if p.steerRateLimited then flag("STEER_RATE_LIMITED") end
  if p.projectionLost then flag("PROJECTION_LOST") end
  if p.overtakeSide and p.overtakeSide~=0 then flag("OVERTAKE_STEERING_CONTEXT") end
  if not controlWriteOk then flag("CONTROL_WRITE_FAILED") end
  if math.abs(safeNumber(p.pursuitSteer))>0.01 then flag("PURE_PURSUIT_ACTIVE") end
  if math.abs(safeNumber(p.boundaryCurvatureSteer))>0.01 then flag("BOUNDARY_CURVATURE_ACTIVE") end
  if math.abs(safeNumber(p.boundarySteer))>0.01 then flag("BOUNDARY_STEER_ACTIVE") end

  local yawTarget=safeNumber(p.steerCurvature)*math.max(0,safeNumber(car.speedMs))
  -- AC's localAngularVelocity.y uses the opposite sign to the X/Z
  -- signed-angle convention used by route curvature and pure pursuit.
  -- Keep the raw physics value for telemetry; align only this comparison.
  local yawActual=p.measuredYawRate~=nil and
    -safeNumber(p.measuredYawRate) or safeNumber(p.yawRate)
  p.yawRateTarget=yawTarget
  p.yawRateError=yawTarget-yawActual
  if safeNumber(car.speedMs)>15 and math.abs(p.yawRateError)>0.35 then flag("YAW_RATE_MISMATCH") end
  p.diagWasSteeringOnStraight=p.roadStraight and math.abs(target)>0.01

  if #flags>0 and p.steerEventCooldown<=0 then
    H.log("STEER_EVENT id=%d flags=%s v=%.2f target=%.4f final=%.4f raw=%.4f pp=%.4f boundK=%.4f bound=%.4f cross=%.3f head=%.4f latV=%.3f yaw=%.4f yawTarget=%.4f routeDelta=%.3f steerProjDelta=%.3f expected=%.3f targetOffset=%.3f targetAlpha=%.5f planGen=%d",
      carIndex,table.concat(flags,"+"),safeNumber(car.speedMs),target,final,
      safeNumber(p.rawSteer),safeNumber(p.pursuitSteer),safeNumber(p.boundaryCurvatureSteer),
      safeNumber(p.boundarySteer),safeNumber(p.crossTrackError),safeNumber(p.headingError),
      safeNumber(p.lateralVelocity),yawActual,yawTarget,progressDelta,steerProjectionDelta,
      expectedProgress,targetOffset,targetAlpha,safeNumber(p.racingPlanGeneration))
    p.steerEventCooldown=0.20
  end

  local interval=0.50
  if p.roadStraight and (math.abs(target)>0.004 or math.abs(final)>0.004) then interval=0.10
  elseif math.abs(target)>0.004 or math.abs(final)>0.004 then interval=0.25 end
  if p.steerDiagTimer>=interval then
    p.steerDiagTimer=p.steerDiagTimer-interval
    H.log("STEER_DIAG id=%d v=%.2f dt=%.3f straight=%d k0=%.6f k15=%.6f k30=%.6f k50=%.6f progress=%.2f projDist=%.3f routeDelta=%.3f steerProjDelta=%.3f lateral=%.3f cross=%.3f head=%.5f latV=%.3f slip=%.4f yawEst=%.4f yawPhys=%.4f yawTarget=%.4f yawErr=%.4f axleF=%.4f axleR=%.4f look=%.1f targetSrc=%s targetXY=(%.2f,%.2f) targetDist=%.2f alpha=%.5f targetOffset=%.3f planGen=%d planMode=%s ppK=%.6f ppSteer=%.5f boundErr=%.4f boundK=%.6f boundKSteer=%.5f boundSteer=%.5f yawFB=%.5f yawErr=%.4f raw=%.5f deadband=%d target=%.5f filtered=%.5f rateDemand=%.5f rateApplied=%.5f rateLimited=%d final=%.5f lane=%.3f raceOffset=%.3f pass=%d returning=%d controlOK=%d",
      carIndex,safeNumber(car.speedMs),dt,p.roadStraight and 1 or 0,
      safeNumber(p.roadCurvature0),safeNumber(p.roadCurvature15),safeNumber(p.roadCurvature30),safeNumber(p.roadCurvature50),
      safeNumber(p.routeProgress),safeNumber(p.lineDist),progressDelta,steerProjectionDelta,
      safeNumber(p.latOff),safeNumber(p.crossTrackError),safeNumber(p.headingError),
      safeNumber(p.lateralVelocity),safeNumber(p.slipAngle),safeNumber(p.yawRate),safeNumber(p.measuredYawRate),
      safeNumber(p.yawRateTarget),safeNumber(p.yawRateError),safeNumber(p.frontAxleSlip),safeNumber(p.rearAxleSlip),
      safeNumber(p.lookahead),tostring(targetSource),safeNumber(p.steeringTargetX),safeNumber(p.steeringTargetZ),
      safeNumber(p.steeringTargetDistance),targetAlpha,targetOffset,safeNumber(p.racingPlanGeneration),
      tostring(p.racingPlanMode or "NONE"),safeNumber(p.pursuitCurvature),safeNumber(p.pursuitSteer),
      safeNumber(p.boundaryError),safeNumber(p.boundaryCurvature),safeNumber(p.boundaryCurvatureSteer),
      safeNumber(p.boundarySteer),safeNumber(p.yawStabilitySteer),
       safeNumber(p.yawRateFeedbackError),safeNumber(p.rawSteer),
       p.deadbandActive and 1 or 0,target,
      safeNumber(p.steerFiltered),safeNumber(p.steerRateLimitDemand),safeNumber(p.steerRateLimitApplied),
      p.steerRateLimited and 1 or 0,final,safeNumber(p.laneOffsetCurrent),safeNumber(p.raceOffsetRaw),
      safeNumber(p.overtakeSide),0,controlWriteOk and 1 or 0)
  end
  p.diagPreviousTarget=target
  p.diagPreviousFinal=final
  p.diagPreviousTargetOffset=targetOffset
  p.diagPreviousTargetAlpha=targetAlpha
  p.diagPreviousTargetSource=targetSource
  p.diagPreviousPlanGeneration=p.racingPlanGeneration or 0
end

local function applyModelBestProfile(profileKey,snapshot,bestPace,bestTime,bestDistance,bestCount)
  if not profileKey or not snapshot then return end
  state.vehicleLearningBestProfiles[profileKey]=snapshot
  if bestPace and bestPace>0 then state.vehicleLearningBestByKey[profileKey]=bestPace end
  -- The shared model path is frozen from the champion profile, never from a
  -- temporary per-car candidate. Rebuild it after a better stable lap wins.
  state.racingLineTrackPlansByModel={}
  for _,other in pairs(state.p or {}) do
    if other.learningProfileKey==profileKey then
      VehicleLearning.apply(other,snapshot)
      other.bestStablePace=safeNumber(bestPace,other.bestStablePace)
      other.bestStableLapTime=safeNumber(bestTime,other.bestStableLapTime)
      other.bestStableDistance=safeNumber(bestDistance,other.bestStableDistance)
      other.bestStableLapCount=safeNumber(bestCount,other.bestStableLapCount)
      other.racingPlan=nil
      other.racingPlanGlobal=false
      other.racingPlanTimer=0
      other.racingPlanMode=nil
    end
  end
end

local function beginModelPerformanceTrial(carIndex,car,p,progress)
  p.performanceTrialActive=true
  p.performanceTrialTime=0
  p.performanceTrialDistance=0
  p.performanceTrialPreviousProgress=progress
  p.performanceTrialInvalid=false
  p.performanceTrialReason=nil
  p.performanceTrialSpinTime=0
  p.performanceTrialReverseTime=0
  p.performanceTrialReverseProgressTime=0
  p.performanceTrialReverseDistance=0
  p.performanceTrialRolloverTime=0
  p.performanceTrialProjectionLostTime=0
  p.performanceTrialResetCounter=safeNumber(car and car.resetCounter,-1)
  if H and H.log then
    H.log("MODEL_TRIAL_STARTED id=%d model=%s profile=%s track=%s progress=%.1f",
      carIndex,tostring(p.learningModelKey or "UNKNOWN"),
      tostring(p.learningProfileKey),tostring(p.learningTrackKey),safeNumber(progress))
  end
end

local function invalidateModelTrial(carIndex,p,reason)
  if p.performanceTrialInvalid then return end
  p.performanceTrialInvalid=true
  p.performanceTrialReason=reason
  if H and H.log then
    H.log("MODEL_TRIAL_INVALID id=%d model=%s reason=%s distance=%.1f time=%.2f",
      carIndex,tostring(p.learningModelKey or "UNKNOWN"),tostring(reason),
      safeNumber(p.performanceTrialDistance),safeNumber(p.performanceTrialTime))
  end
end

local function resetModelTrialAfterFinish(carIndex,car,p,progress)
  if state.loopRoute then
    beginModelPerformanceTrial(carIndex,car,p,progress)
  else
    p.performanceTrialActive=false
    p.performanceTrialPreviousProgress=nil
  end
end

local function updateBestStablePerformance(carIndex,car,p,dt,speed)
  if not VehicleLearning or not p.learningProfileKey or
      p.learningTrackKey~=state.performanceTrackKey then return end
  local progress=p.routeProgress
  local total=safeNumber(state.routeLength)
  if progress==nil or total<50.0 then return end

  if not p.performanceTrialActive then
    if state.loopRoute or progress<=total*0.08 then
      beginModelPerformanceTrial(carIndex,car,p,progress)
    else
      return
    end
  end

  dt=math.max(0,safeNumber(dt))
  p.performanceTrialTime=safeNumber(p.performanceTrialTime)+dt
  local previous=safeNumber(p.performanceTrialPreviousProgress,progress)
  local delta=routeGap(previous,progress)
  local maxExpected=math.max(14.0,speed*dt*5.0+10.0)
  local reverseStepLimit=math.max(1.5,speed*dt*0.45+0.25)
  if delta < -reverseStepLimit then
    p.performanceTrialReverseProgressTime=
      safeNumber(p.performanceTrialReverseProgressTime)+dt
    p.performanceTrialReverseDistance=
      safeNumber(p.performanceTrialReverseDistance)-delta
  else
    p.performanceTrialReverseProgressTime=math.max(0,
      safeNumber(p.performanceTrialReverseProgressTime)-dt*2.0)
    p.performanceTrialReverseDistance=math.max(0,
      safeNumber(p.performanceTrialReverseDistance)-dt*3.0)
  end
  if safeNumber(p.performanceTrialReverseProgressTime)>=0.22 or
      safeNumber(p.performanceTrialReverseDistance)>=5.0 then
    invalidateModelTrial(carIndex,p,"REVERSE_PROGRESS")
  elseif delta > maxExpected then
    invalidateModelTrial(carIndex,p,"PROJECTION_JUMP")
  elseif delta>0 then
    p.performanceTrialDistance=safeNumber(p.performanceTrialDistance)+delta
  elseif delta<0 then
    p.performanceTrialDistance=math.max(0,
      safeNumber(p.performanceTrialDistance)+delta)
  end
  p.performanceTrialPreviousProgress=progress

  if safeNumber(car and car.resetCounter,-1)~=
      safeNumber(p.performanceTrialResetCounter,-1) then
    invalidateModelTrial(carIndex,p,"CAR_RESET_OR_TELEPORT")
  end
  if safeNumber(p.offTrackT)>0.20 or p.offTrackRecovering then
    invalidateModelTrial(carIndex,p,"OFF_TRACK")
  end
  if p.projectionLost then
    p.performanceTrialProjectionLostTime=
      safeNumber(p.performanceTrialProjectionLostTime)+dt
  else
    p.performanceTrialProjectionLostTime=0
  end
  if p.performanceTrialProjectionLostTime>0.18 then
    invalidateModelTrial(carIndex,p,"ROUTE_PROJECTION_LOST")
  end

  local bodySlipDeg=math.deg(math.abs(safeNumber(p.slipAngle)))
  local axleSlipDeg=math.max(
    math.abs(safeNumber(p.frontTireSlipDeg)),
    math.abs(safeNumber(p.rearTireSlipDeg)))
  local yawRate=math.abs(safeNumber(p.measuredYawRate,
    safeNumber(p.yawRate)))
  local spinSignal=speed>5.0 and (
    bodySlipDeg>46.0 or
    (bodySlipDeg>32.0 and safeNumber(p.oversteerRisk)>0.80 and
      axleSlipDeg>16.0) or
    (safeNumber(p.oversteerRisk)>0.94 and yawRate>1.40 and
      bodySlipDeg>24.0))
  if spinSignal then
    p.performanceTrialSpinTime=safeNumber(p.performanceTrialSpinTime)+dt
  else
    p.performanceTrialSpinTime=math.max(0,
      safeNumber(p.performanceTrialSpinTime)-dt*2.0)
  end
  if p.performanceTrialSpinTime>=0.18 then
    invalidateModelTrial(carIndex,p,"SPIN_OR_BREAKAWAY")
  end

  local sample=Geometry.sample(state.routeGeometry,progress)
  if sample and car and car.look then
    local hx,hz=normalize2(car.look.x,car.look.z)
    local headingDot=hx*sample.tx+hz*sample.tz
    if speed>5.0 and headingDot< -0.15 then
      p.performanceTrialReverseTime=
        safeNumber(p.performanceTrialReverseTime)+dt
    else
      p.performanceTrialReverseTime=math.max(0,
        safeNumber(p.performanceTrialReverseTime)-dt*2.0)
    end
    if p.performanceTrialReverseTime>=0.16 then
      invalidateModelTrial(carIndex,p,"HEADING_REVERSED")
    end
  end

  local upY=car and car.up and safeNumber(car.up.y,1.0) or 1.0
  if upY<0.55 and speed>4.0 then
    p.performanceTrialRolloverTime=
      safeNumber(p.performanceTrialRolloverTime)+dt
  else
    p.performanceTrialRolloverTime=math.max(0,
      safeNumber(p.performanceTrialRolloverTime)-dt*2.0)
  end
  if p.performanceTrialRolloverTime>=0.18 then
    invalidateModelTrial(carIndex,p,"ROLLOVER")
  end

  local distance=safeNumber(p.performanceTrialDistance)
  local completed=state.loopRoute and distance>=total*0.97 or
    (not state.loopRoute and progress>=total*0.97 and distance>=total*0.80)
  if not completed then return end

  local lapTime=safeNumber(p.performanceTrialTime)
  local profileKey=p.learningProfileKey
  if not p.performanceTrialInvalid then
    local snapshot=VehicleLearning.capture(p)
    local bestPace=math.max(
      safeNumber(state.vehicleLearningBestByKey[profileKey]),
      safeNumber(p.bestStablePace))
    local committed,oldPace,newPace,countOrReason=
      VehicleLearning.commitBest(p,snapshot,lapTime,distance,bestPace)
    if committed then
      H.log("MODEL_PROFILE_BEST_UPDATED id=%d model=%s profile=%s time=%.3f distance=%.1f pace=%.6f previous_pace=%.6f count=%d accel=%s brake=%.2f grip=%.2f steer=%.4f steer_rate=%.2f",
        carIndex,tostring(p.learningModelKey),profileKey,lapTime,distance,
        safeNumber(newPace),safeNumber(oldPace),math.floor(safeNumber(countOrReason)),
        table.concat({
          string.format("%.2f",snapshot.accelBands[1]),
          string.format("%.2f",snapshot.accelBands[2]),
          string.format("%.2f",snapshot.accelBands[3]),
          string.format("%.2f",snapshot.accelBands[4]),
          string.format("%.2f",snapshot.accelBands[5]),
          string.format("%.2f",snapshot.accelBands[6])
        }, "/"),snapshot.brake,snapshot.grip,snapshot.steer,snapshot.steer_rate)
      applyModelBestProfile(profileKey,snapshot,newPace,lapTime,distance,countOrReason)
    else
      local reason=tostring(oldPace)
      local stillLearning=reason=="BRAKE_NOT_LEARNED" or
        reason=="STEER_NOT_LEARNED" or reason=="GRIP_NOT_LEARNED" or
        reason=="ACCEL_NOT_LEARNED" or reason=="STORAGE_WRITE_FAILED" or
        reason=="CARSPECS_WRITE_FAILED"
      if stillLearning then
        H.log("MODEL_PROFILE_CANDIDATE_CONTINUE id=%d model=%s profile=%s reason=%s time=%.3f distance=%.1f pace=%.6f best_pace=%.6f",
          carIndex,tostring(p.learningModelKey),profileKey,reason,lapTime,
          distance,lapTime/math.max(1.0,distance),bestPace)
        -- Keep uncommitted observations in memory so multiple clean laps can
        -- complete the profile. They still cannot reach storage until a faster
        -- stable lap passes the full validation gate.
      else
        H.log("MODEL_PROFILE_NOT_UPDATED id=%d model=%s profile=%s reason=%s time=%.3f distance=%.1f pace=%.6f best_pace=%.6f",
          carIndex,tostring(p.learningModelKey),profileKey,reason,lapTime,
          distance,lapTime/math.max(1.0,distance),bestPace)
        local champion=state.vehicleLearningBestProfiles[profileKey]
        if champion then applyModelBestProfile(profileKey,champion,bestPace,
          p.bestStableLapTime,p.bestStableDistance,p.bestStableLapCount) end
      end
    end
  else
    H.log("MODEL_PROFILE_REJECTED id=%d model=%s profile=%s reason=%s time=%.3f distance=%.1f",
      carIndex,tostring(p.learningModelKey),profileKey,
      tostring(p.performanceTrialReason),lapTime,distance)
    local champion=state.vehicleLearningBestProfiles[profileKey]
    if champion then applyModelBestProfile(profileKey,champion,
      state.vehicleLearningBestByKey[profileKey],
      p.bestStableLapTime,p.bestStableDistance,p.bestStableLapCount) end
  end
  resetModelTrialAfterFinish(carIndex,car,p,progress)
end

function Driver.update(carIndex, car, dt)
  local p = state.p[carIndex]
  if not p then
    newPersonality(carIndex,car)
    p = state.p[carIndex]
  end

  p.retireT = p.retireT + dt
  if p.retireT >= 2.0 then
    p.retireT = 0
    if physics and physics.preventAIFromRetiring then
      pcall(physics.preventAIFromRetiring, carIndex)
    end
  end

  if (carIndex>0 or p.playerAutopilot) and
      (not p.raceGripApplied or
       p.raceGripResetCounter~=safeNumber(car.resetCounter)) then
    applyRaceAIGrip(carIndex,p,car.resetCounter)
  end

  local speed, fx, fz = readVehicleDynamics(car, p, dt)
  local previousRouteProgress=p.routeProgress
  local recovering=p.offTrackRecovering==true or safeNumber(p.offTrackT)>0
  local projectionHint=p.routeProgress
  local allowGlobal=not recovering and not p.routeLocked
  if projectionHint==nil then allowGlobal=true end
  local progress, projectedLateral, projectedSeg, _, projectionDistance =
    routeProjection(car,p.segIdx,allowGlobal,projectionHint,speed,dt,recovering)
  if progress==nil and not p.spawnSeeded and previousRouteProgress~=nil then
    -- Off-track recovery may use a nearby global projection, but only when
    -- heading and route-progress continuity agree. This avoids jumping to a
    -- different branch at a crossing while still allowing a car to rejoin.
    local candidate=Geometry.project(state.routeGeometry,car.position,nil,
      car.look,speed,dt,false)
    if candidate and candidate.distance<=30.0 then
      local hx,hz=normalize2(car.look.x,car.look.z)
      local alignment=hx*candidate.tx+hz*candidate.tz
      local delta=candidate.s-previousRouteProgress
      if state.loopRoute then
        local total=state.routeLength or 0
        if total>0 and delta>total*0.5 then delta=delta-total end
        if total>0 and delta< -total*0.5 then delta=delta+total end
      end
      local continuityLimit=math.max(25.0,speed*dt*6.0+12.0)
      if alignment>=0.0 and math.abs(delta)<=continuityLimit then
        progress=candidate.s
        projectedLateral=candidate.lateral
        projectedSeg=candidate.seg
        projectionDistance=candidate.distance
        p.routeReacquired=true
      end
    end
  end
  if p.spawnSeeded and not recovering and
     (projectionDistance==nil or projectionDistance>8.0) then
    progress=nil
  end
  if progress ~= nil then
    p.frameProgressDelta=previousRouteProgress~=nil and routeGap(previousRouteProgress,progress) or 0
    p.routeLocked = true
    p.routeProgress = progress
    p.latOff = projectedLateral or p.latOff
    p.projectionLost = false
    if projectedSeg then p.segIdx = projectedSeg end
  else
    p.frameProgressDelta=0
    p.projectionLost = true
  end
  readWheelSlip(car,p)

  local outsideBounds=false
  if progress~=nil and projectedLateral~=nil then
    local left,right=H.boundsAt(p.segIdx)
    outsideBounds=projectedLateral<left or projectedLateral>right
  end
  if outsideBounds or p.projectionLost then
    p.offTrackT=safeNumber(p.offTrackT)+dt
    p.offTrackRecovering=true
    if not p.offTrackRecoveryLogged then
      p.offTrackRecoveryLogged=true
      H.log("OFFTRACK_RECOVERY_BEGIN id=%d distance=%.2f lateral=%.2f",
        carIndex,safeNumber(projectionDistance,999),safeNumber(projectedLateral,999))
    end
  else
    if p.offTrackRecovering then
      H.log("OFFTRACK_RECOVERY_COMPLETE id=%d time=%.2f lateral=%.2f",
        carIndex,safeNumber(p.offTrackT),safeNumber(projectedLateral))
    end
    p.offTrackT=0
    p.offTrackRecovering=false
    p.offTrackRecoveryLogged=false
  end

  p.rescueRetryT=math.max(0,safeNumber(p.rescueRetryT)-dt)
  -- An emergency lane reservation being unavailable is not a recovery
  -- failure. Teleporting here hid the traffic-planning problem and made an
  -- identical obstacle scenario appear random. Keep the car on the road and
  -- let prepareTraffic retry the adjacent-lane reservation every frame.
  if p.emergencyRescueReady then
    p.emergencyRescueReady=false
    if not p.emergencyWaitLongLogged then
      p.emergencyWaitLongLogged=true
      H.log("TRAFFIC_EMERGENCY_WAIT_CONTINUE id=%d blocked=%.2f",
        carIndex,safeNumber(p.emergencyBlockedT))
    end
  elseif safeNumber(p.emergencyBlockedT)<=0 then
    p.emergencyWaitLongLogged=false
  end
  local blockingGap=nil
  if not p.projectionLost then
    blockingGap=select(1,carAheadInLane(carIndex,car,
      safeNumber(p.coordinatorOffset,p.latOff or 0)))
  end
  local trafficBlocked=blockingGap~=nil and blockingGap<18.0
  if speed<RESCUE_SPEED and safeNumber(car.gas)>=0.55 and
      not trafficBlocked and not p.projectionLost and
      not p.offTrackRecovering and safeNumber(p.emergencyBlockedT)<=0 then
    p.stuck=p.stuck+dt
  else
    p.stuck=0
  end
  local rescueReason=nil
  if safeNumber(p.emergencyBlockedT)>=10.0 then rescueReason="traffic_blocked_10s"
  elseif p.offTrackT>=OFFTRACK_TIME then rescueReason="offtrack_recovery_failed_10s"
  elseif p.stuck>=RESCUE_TIME and safeNumber(car.gas)>=0.55 and
      not p.offTrackRecovering and safeNumber(p.emergencyBlockedT)<=0 then
    rescueReason="stuck_gas_10s" end
  if rescueReason and p.rescueRetryT<=0 then
    p.stuck=0
    p.rescueRetryT=5.0
    local rescued=H.teleportHome and H.teleportHome(carIndex,car) or false
    H.log("RESCUE_ATTEMPT id=%d reason=%s success=%s elapsed=%.2f",
      carIndex,rescueReason,tostring(rescued),
      rescueReason=="traffic_blocked_10s" and safeNumber(p.emergencyBlockedT) or safeNumber(p.offTrackT))
    if rescued then return end
  end

  if not p.projectionLost then updateRacingPlan(carIndex,car,p,speed,dt) end
  local targetSpeed = (p.projectionLost or p.racingPlanBlocked) and 0 or planTargetSpeed(p,speed)
  if p.offTrackRecovering and not p.projectionLost then
    targetSpeed=math.min(targetSpeed,8.0)
  end
  targetSpeed = updateTrafficControl(carIndex, car, p, speed, targetSpeed, dt)
  -- Ordinary optimiser failures use the route-spline fallback; only NO_FIT stops.
  -- The traffic coordinator reserves lanes before this update. The path was
  -- already rebuilt above; traffic control changes only the speed target, so
  -- a second full plan update in the same frame is redundant.
  p.targetSpeed = targetSpeed

  p.boundaryEmergency=false
  local steerTarget = calculateSteering(car, p, speed, fx, fz, dt)
  p.steerTarget = steerTarget
  if p.projectionLost then targetSpeed=0 end
  -- Boundary correction is a steering task, not a reason to stop.
  -- The predictive footprint guard already bends the target path back into
  -- the corridor. Do not convert lateral correction magnitude into a speed
  -- cap: that caused repeated full stops even with zero corridor deficit.
  p.targetSpeed=targetSpeed
  local steer = filterSteering(p, steerTarget, dt)

  calculateThrottle(p, speed, targetSpeed, dt)
  if p.projectionLost then p.gas=0; p.brake=1 end
  updateBestStablePerformance(carIndex,car,p,dt,speed)
  logRaceSpeedPlan(carIndex,car,p,speed,targetSpeed,dt)

  local ok, controls = pcall(ac.overrideCarControls, carIndex)
  if ok and controls then
    controls.combineAxis = false
    controls.steer = steer
    controls.gas = p.gas
    controls.brake = p.brake
    controls.handbrake = 0
  end
  p.controlWriteOk=ok and controls~=nil
  logSteeringDiagnostics(carIndex,car,p,dt,p.controlWriteOk)
  logDynamicsTrace(carIndex,car,p,dt,p.controlWriteOk)

  -- 10 Hz diagnostic snapshot after the existing controller has written its
  -- controls. This callback is telemetry-only and cannot alter those controls.
  if H and H.racePerfLog then
    p.racePerfTimer=safeNumber(p.racePerfTimer)+math.max(0,safeNumber(dt))
    if p.racePerfTimer>=0.10 then
      p.racePerfTimer=p.racePerfTimer-0.10
      if p.racePerfTimer>0.10 then p.racePerfTimer=0 end
      local pos=car.position
      local lv=car.localVelocity
      local acc=car.acceleration
      H.racePerfLog(
        "SAMPLE id=%d dt=%.4f pos=(%.2f,%.2f,%.2f) v=%.3f accel=(%.3f,%.3f,%.3f) localV=(%.3f,%.3f,%.3f) route=%.2f seg=%d projLost=%d projDist=%.2f lateral=%.3f cross=%.3f heading=%.4f roadK=%.6f planK=%.6f look=%.2f targetXY=(%.2f,%.2f) targetDist=%.2f steerTarget=%.5f steerOut=%.5f gas=%.4f gasDemand=%.4f tc=%.3f headroom=%.3f brake=%.4f targetSpeed=%.3f speedLimit=%s limitDist=%.2f limitK=%.6f limitCornerDist=%.2f limitCornerK=%.6f limitCornerV=%.2f limitCornerI=%d slip=%.5f yaw=%.5f yawPhys=%.5f latAccel=%.3f grip=%.3f frontAxle=%.5f rearAxle=%.5f frontTire=%.3f rearTire=%.3f wheelSlip=%.4f brakeEst=%.3f accelEst=%.3f controlOK=%d traffic=%s trafficReason=%s planMode=%s pathSteer=%.5f desiredK=%.6f latG=%.4f latSource=%s",
        carIndex,safeNumber(dt),
        safeNumber(pos and pos.x),safeNumber(pos and pos.y),safeNumber(pos and pos.z),
        speed,safeNumber(acc and acc.x),safeNumber(acc and acc.y),safeNumber(acc and acc.z),
        safeNumber(lv and lv.x),safeNumber(lv and lv.y),safeNumber(lv and lv.z),
        safeNumber(p.routeProgress),math.floor(safeNumber(p.segIdx)),
        p.projectionLost and 1 or 0,safeNumber(p.lineDist),
        safeNumber(p.latOff),safeNumber(p.crossTrackError),safeNumber(p.headingError),
        safeNumber(p.pathCurvature),safeNumber(p.pursuitCurvature),safeNumber(p.lookahead),
        safeNumber(p.steeringTargetX),safeNumber(p.steeringTargetZ),
        safeNumber(p.steeringTargetDistance),safeNumber(p.steerTarget),safeNumber(steer),
        safeNumber(p.gas),safeNumber(p.gasDemand,p.gas),
        safeNumber(p.tractionScale,1.0),safeNumber(p.throttleHeadroom),
        safeNumber(p.brake),safeNumber(targetSpeed),
        tostring(p.speedLimitSource or "NONE"),safeNumber(p.speedLimitDistance),
        safeNumber(p.speedLimitCurvature),safeNumber(p.profileLimitDistance,-1),
        safeNumber(p.profileCornerCurvature),safeNumber(p.profileCornerSpeed,90.0),
        math.floor(safeNumber(p.profileCornerIndex,-1)),safeNumber(p.slipAngle),safeNumber(p.yawRate),
        safeNumber(p.measuredYawRate),safeNumber(p.lateralAccel),
        safeNumber(p.lateralAccelLimit),safeNumber(p.frontAxleSlip),
        safeNumber(p.rearAxleSlip),safeNumber(p.frontTireSlipDeg),
        safeNumber(p.rearTireSlipDeg),safeNumber(p.wheelSlip),
        safeNumber(p.brakeAccelEstimate),safeNumber(p.accelEstimate),
        p.controlWriteOk and 1 or 0,tostring(p.trafficAction or "NONE"),
        tostring(p.trafficReason or "NONE"),tostring(p.racingPlanMode or "NONE"),
        safeNumber(p.pathSteer),safeNumber(p.steerCurvature),
        safeNumber(p.lateralAccelG),tostring(p.lateralAccelSource or "UNKNOWN"))
    end
  end
end

-- Observe the human-driven car without touching its controls.
-- Called every update frame so route progress remains continuous; the shared
-- one-second logger writes the latest snapshot using the AI telemetry schema.
function Driver.observePlayer(car, dt, steerInput)
  if not car or not car.isActive then return nil end
  refreshRouteMetrics()
  if not state.routeGeometry then return nil end
  local p=state.playerTelemetry
  if not p then
    p={
      segIdx=1, routeLocked=false, routeProgress=nil,
      previousFx=nil, previousFz=nil,
      steer=0, gas=0, brake=0, targetSpeed=-1,
      lineDist=0, latOff=0, crossTrackError=0,
      headingError=0, pathCurvature=0,
      overtakeSide=0, laneOffsetCurrent=0, pace=0,
      slipAngle=0, lateralAccel=0, yawRate=0,
      slipSeverity=0, stability=1, wheelSlip=0, tractionScale=1,
      steerCurvature=0
    }
    state.playerTelemetry=p
  end

  local speed,fx,fz=readVehicleDynamics(car,p,dt or 0.016)
  readWheelSlip(car,p)
  local progress,lateral,seg,_,distance=routeProjection(
    car,p.segIdx,not p.routeLocked,p.routeProgress,speed,dt or 0.016)
  if progress~=nil then
    p.routeLocked=true
    p.routeProgress=progress
    p.segIdx=seg or p.segIdx
    p.lineDist=distance or 0
    p.latOff=lateral or 0
    p.crossTrackError=-(lateral or 0)
    local sample=Geometry.sample(state.routeGeometry,progress)
    if sample then
      p.headingError=signedAngle(fx,fz,sample.tx,sample.tz)
      p.pathCurvature=safeNumber(sample.k)
    end
  else
    p.routeLocked=false
    p.lineDist=999
    p.crossTrackError=0
    p.headingError=0
    p.pathCurvature=0
  end

  p.steer=safeNumber(steerInput)
  p.gas=clamp(safeNumber(car.gas),0,1)
  p.brake=clamp(safeNumber(car.brake),0,1)
  p.targetSpeed=-1 -- not applicable to a manually driven car
  p.overtakeSide=0
  p.laneOffsetCurrent=0
  p.trafficPriority=0
  p.trafficAction="PLAYER"
  p.trafficReason="manual_control"
  p.trafficLeaderIndex=-1
  p.trafficGap=-1
  p.trafficLeaderSpeed=0
  p.trafficTargetOffset=safeNumber(p.latOff)
  p.pace=0
  p.player=true

  -- Manual player driving does not pass through Driver.update(), so the
  -- AI-only steering diagnostics above would otherwise never run for CAR=0.
  -- Keep the ordinary one-second CAR= snapshot unchanged and emit a separate,
  -- higher-rate observation record when the Dev switch is enabled.
  if state.logsEnabled and state.steeringDiagnostics then
    local diagDt=math.max(0,safeNumber(dt,0.016))
    p.playerDiagTimer=(p.playerDiagTimer or 0)+diagDt
    local localVelocity=car.localVelocity
    local angular=car.localAngularVelocity
    local velocity=car.velocity
    local speedAbs=math.abs(safeNumber(car.speedMs))
    local slip=math.abs(safeNumber(p.slipAngle))
    local lateral=math.abs(safeNumber(p.lateralVelocity))
    local yaw=math.abs(safeNumber(p.measuredYawRate))
    local unstable=slip>0.035 or lateral>0.8 or yaw>0.20 or
      math.abs(safeNumber(steerInput))>0.05
    local interval=unstable and 0.05 or 0.10
    if p.playerDiagTimer+1e-6>=interval then
      p.playerDiagTimer=p.playerDiagTimer-interval
      if p.playerDiagTimer>interval then p.playerDiagTimer=0 end
      H.log("PLAYER_DYN_TRACE id=0 v=%.3f dt=%.4f pos=(%.3f,%.3f,%.3f) look=(%.5f,%.5f,%.5f) worldV=(%.4f,%.4f,%.4f) localV=(%.4f,%.4f,%.4f) omega=(%.5f,%.5f,%.5f) route=%.3f lateral=%.4f cross=%.4f head=%.5f roadK=%.6f slip=%.6f latV=%.5f yawLook=%.5f yawPhys=%.5f wheelSlip=%.5f steerInput=%.5f gas=%.4f brake=%.4f projection=%d",
        speedAbs,diagDt,
        safeNumber(car.position and car.position.x),safeNumber(car.position and car.position.y),
        safeNumber(car.position and car.position.z),
        safeNumber(car.look and car.look.x),safeNumber(car.look and car.look.y),
        safeNumber(car.look and car.look.z),
        safeNumber(velocity and velocity.x),safeNumber(velocity and velocity.y),
        safeNumber(velocity and velocity.z),
        safeNumber(localVelocity and localVelocity.x),safeNumber(localVelocity and localVelocity.y),
        safeNumber(localVelocity and localVelocity.z),
        safeNumber(angular and angular.x),safeNumber(angular and angular.y),
        safeNumber(angular and angular.z),
        safeNumber(p.routeProgress),safeNumber(p.latOff),safeNumber(p.crossTrackError),
        safeNumber(p.headingError),safeNumber(p.pathCurvature),safeNumber(p.slipAngle),
        safeNumber(p.lateralVelocity),safeNumber(p.yawRate),safeNumber(p.measuredYawRate),
        safeNumber(p.wheelSlip),safeNumber(steerInput),safeNumber(car.gas),safeNumber(car.brake),
        p.routeLocked and 1 or 0)
    end
  end
  return p
end

function Driver.releaseCar(index)
  if index<0 then return end
  local p=state and state.p and state.p[index]
  if not p or not p.raceGripApplied then return end
  if physics and type(physics.setExtraAIGrip)=="function" then
    -- Restore normal user-car grip when the player slot leaves AI autopilot;
    -- NPC opponents retain CSP's default 120% AI grip after release.
    local resetValue=index==0 and 1.0 or RACE_PACE.AI_GRIP_RESET
    local ok,err=pcall(physics.setExtraAIGrip,index,resetValue)
    if not ok and H and H.log then
      H.log("RACE_AI_GRIP_RESET_FAILED id=%d err=%s",index,tostring(err))
    end
  end
  p.raceGripApplied=false
end

function Driver.releaseAll()
  if not state or not state.p then return end
  for index in pairs(state.p) do Driver.releaseCar(index) end
end

function Driver.telemetryLine(i, car, p)
  local bl, br = H.boundsAt(p.segIdx)
  local steerLimit=p.player and 0.99 or (CFG.STEER_LIMIT-0.01)
  local mode=p.player and " MODE=PLAYER" or
    (p.playerAutopilot and " MODE=AI_AUTOPILOT" or "")
  return string.format(
    "CAR=%d POS=(%.2f,%.2f,%.2f) SPEED=%.2f STEER=%.3f GAS=%.3f BRAKE=%.3f TARGET_SPEED=%.2f LINE_ERROR=%.2f SEGMENT=%d PACE=%.2f BOUNDS=[%.1f,%.1f] OFF=%.1f OT_SIDE=%d CROSS=%.2f HEAD=%.3f CURVE=%.4f ROUTE=%.1f LANE=%.2f SAT=%d WHEEL_SLIP=%.3f TC_SCALE=%.2f STEER_CURV=%.4f BOUNDARY=%.2f SAFE=[%.2f,%.2f] BODY=%.2f DEFICIT=%.2f BRAKE_ACC=%.2f DRIVE_ACC=%.2f GRIP=%.2f STUCK=%.1f AXLE_VALID=%d FRONT_AXLE_RAD=%.3f REAR_AXLE_RAD=%.3f FRONT_TIRE_DEG=%.2f REAR_TIRE_DEG=%.2f FRONT_NDSLIP=%.3f REAR_NDSLIP=%.3f YAW_RATE_RAD=%.3f WHEELBASE_M=%.2f STEER_LOCK_DEG=%.1f STEER_TARGET=%.3f SLIP_ANGLE_DEG=%.2f YAW_EST_RAD=%.3f PASS_BLOCKED=%.1f PASS_TIME=%.1f LOOKAHEAD=%.1f PP_CURV=%.5f BOUND_STEER=%.4f LAT_VEL=%.3f PREVIEW_OFFSET=%.2f PLAN_BLOCKED=%d PLAN_BLOCK_DIST=%.1f TRAFFIC_STATE=%s TRAFFIC_TARGET=%d TRAFFIC_GAP=%.1f TRAFFIC_LEADER_SPEED=%.1f TRAFFIC_PRIORITY=%.0f TRAFFIC_OFFSET=%.2f TRAFFIC_REASON=%s%s LANE_SLOT=%d/%d OFFTRACK_T=%.1f",
    i, car.position.x, car.position.y, car.position.z,
    safeNumber(car.speedMs), p.steer, p.gas, p.brake, p.targetSpeed,
    p.lineDist, p.segIdx, (p.pace or 0), bl, br, p.latOff, p.overtakeSide,
    p.crossTrackError or 0, p.headingError or 0, p.pathCurvature or 0,
    p.routeProgress or 0, p.laneOffsetCurrent or 0,
    math.abs(p.steer or 0) >= steerLimit and 1 or 0,
    safeNumber(p.wheelSlip), safeNumber(p.tractionScale,1),
    safeNumber(p.steerCurvature), safeNumber(p.boundaryError),
    safeNumber(p.boundarySafeMin), safeNumber(p.boundarySafeMax),
    safeNumber(p.boundaryEnvelope),safeNumber(p.boundaryDeficit),
    safeNumber(p.brakeAccelEstimate,CFG.BRAKE_ACCEL),
    safeNumber(p.accelEstimate,0),safeNumber(p.lateralAccelLimit,CFG.MAX_LATERAL_ACCEL),
    safeNumber(p.stuck),
    p.vehicleDynamicsValid and 1 or 0,
    safeNumber(p.frontAxleSlip), safeNumber(p.rearAxleSlip),
    safeNumber(p.frontTireSlipDeg), safeNumber(p.rearTireSlipDeg),
    safeNumber(p.frontNdSlip), safeNumber(p.rearNdSlip),
    safeNumber(p.measuredYawRate), safeNumber(p.measuredWheelbase),
    safeNumber(p.measuredSteerLock),
    safeNumber(p.steerTarget), math.deg(safeNumber(p.slipAngle)),
    safeNumber(p.yawRate), safeNumber(p.passBlockedT), safeNumber(p.passT),
    safeNumber(p.lookahead),safeNumber(p.pursuitCurvature),
    safeNumber(p.boundarySteer),safeNumber(p.lateralVelocityFiltered),
    safeNumber(p.raceOffsetRaw),
    p.racingPlanBlocked and 1 or 0,
    safeNumber(p.racingPlanBlockedDistance),
    tostring(p.trafficAction or "UNKNOWN"),
    safeNumber(p.trafficLeaderIndex,-1),safeNumber(p.trafficGap,-1),
    safeNumber(p.trafficLeaderSpeed),safeNumber(p.trafficPriority),
    safeNumber(p.trafficTargetOffset),tostring(p.trafficReason or "unknown"),mode,
    safeNumber(p.coordinatedLane,-1),safeNumber(p.coordinatorLaneCount,1),
    safeNumber(p.offTrackT))
end

return Driver