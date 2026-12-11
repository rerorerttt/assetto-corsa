package.path = "./RoutePilot/?.lua;" .. package.path

local Geometry = require("route_geometry")
local VehicleModel = require("race_vehicle_model")
local Trajectory = require("race_trajectory")
local Traffic = require("race_traffic")

local function assertNumber(value, label)
  assert(type(value) == "number" and value == value and
    value ~= math.huge and value ~= -math.huge, label .. " is not finite")
end

local function close(a, b, epsilon)
  return math.abs(a - b) <= (epsilon or 1e-4)
end

-- A closed 240 m radius test circuit gives the optimizer a long horizon,
-- straights and continuously curving sections.
local nodes = {}
for i = 0, 71 do
  local angle = 2 * math.pi * i / 72
  local radius = 120 + 9 * math.sin(angle * 3)
  nodes[#nodes + 1] = {
    x = radius * math.sin(angle),
    y = 0,
    z = radius * math.cos(angle)
  }
end

local route = assert(Geometry.build(nodes, true, 20), "route geometry failed")
assert(route.total > 600, "test route unexpectedly short")
local start = assert(Geometry.sample(route, 0), "route sample missing")

local car = {
  aabbSize = {x = 2.0, y = 1.2, z = 4.5},
  steerLock = 450,
  mass = 800,
  position = {x = 0, y = 0, z = 0},
  look = {x = 0, y = 0, z = 1},
  side = {x = 1, y = 0, z = 0},
  up = {x = 0, y = 1, z = 0},
  localVelocity = {x = 0, y = 0, z = 40},
  localAngularVelocity = {x = 0, y = 0, z = 0},
  acceleration = {x = 0, y = 0, z = 0},
  gas = 1,
  brake = 0,
  speedMs = 40,
  wheels = {
    [0] = {position = {x = -0.8, y = 0, z = 1.4}, slipAngle = 1.5, ndSlip = 0.1, load = 3500, surfaceGrip = 1, tyreWear = 0.05},
    [1] = {position = {x =  0.8, y = 0, z = 1.4}, slipAngle = 2.0, ndSlip = 0.1, load = 3500, surfaceGrip = 1, tyreWear = 0.05},
    [2] = {position = {x = -0.8, y = 0, z = -1.4}, slipAngle = 0.5, ndSlip = 0.1, load = 3300, surfaceGrip = 1, tyreWear = 0.05},
    [3] = {position = {x =  0.8, y = 0, z = -1.4}, slipAngle = 1.0, ndSlip = 0.1, load = 3300, surfaceGrip = 1, tyreWear = 0.05}
  },
  isRacingCar = true
}

local model = VehicleModel.new(1, car)
for _ = 1, 12 do VehicleModel.update(1, car, model, 1 / 333) end
assert(close(model.wheelbase, 2.8, 0.035),
  string.format("wheelbase was not measured from wheel positions: %.6f", model.wheelbase))
assert(model.frontSlip > 1.0, "front tyre slip average was not measured")
assert(model.surfaceGrip > 0.8, "surface grip estimate is invalid")
assert(model.maxRoadAngle > 0.1, "steering lock estimate is invalid")

-- The full-width optimizer must return a continuous, boundary-safe base plan.
local function boundsAt()
  return -8.0, 8.0
end

-- Open-wheel cars must use their high-downforce envelope, while remaining
-- constrained by the model's absolute lateral-acceleration ceiling.
local openWheelCar = {}
for key, value in pairs(car) do openWheelCar[key] = value end
openWheelCar.isOpenWheeler = true
local openWheelModel = VehicleModel.new(1, openWheelCar)
assert(close(openWheelModel.baseLateral, 13.0),
  "open-wheel baseline lateral grip was not selected")
assert(close(openWheelModel.maxLateral, 52.0),
  "open-wheel absolute lateral limit was not selected")
local openWheelPlan = assert(Trajectory.build(route, 0, openWheelCar,
  openWheelModel, boundsAt, #nodes, 0, 40),
  "open-wheel high-speed trajectory failed")
local openWheelStart = assert(Trajectory.sample(openWheelPlan, 0),
  "open-wheel start sample missing")
assert(openWheelStart.speed > 40,
  "open-wheel planner imposed an unexpectedly low straight-line speed")

local plan, planError = Trajectory.build(route, 0, car, model, boundsAt,
  #nodes, 0, 40)
assert(plan, "trajectory planner failed: " .. tostring(planError))
assert(#plan.samples >= 20, "trajectory horizon is too short")
for i = 1, #plan.samples do
  local point = plan.samples[i]
  assertNumber(point.x, "trajectory x")
  assertNumber(point.z, "trajectory z")
  assertNumber(point.baseOffset, "trajectory offset")
  assert(point.baseOffset >= point.safeMin - 1e-4 and
    point.baseOffset <= point.safeMax + 1e-4, "trajectory crossed its body-safe boundary")
end

-- Rolling shift/rebuild previously depended on path coordinates that were
-- missing from the base optimizer result. Exercise that exact path.
local shifted, shiftError = Trajectory.shift(plan, 12.0)
assert(shifted, "trajectory shift failed: " .. tostring(shiftError))
local shiftedProbe = assert(Trajectory.sample(shifted, 5.0),
  "shifted plan could not interpolate its first segment")
assertNumber(shiftedProbe.tx, "shifted plan tangent X")
assertNumber(shiftedProbe.tz, "shifted plan tangent Z")
assertNumber(assert(Trajectory.baseOffsetAt(shifted, 5.0)),
  "shifted plan base offset")
local shiftedMin, shiftedMax = Trajectory.safeBoundsAt(shifted, 5.0)
assertNumber(shiftedMin, "shifted plan safe minimum")
assertNumber(shiftedMax, "shifted plan safe maximum")

local rebuilt = assert(Trajectory.rebuildPath(shifted, model, 40),
  "shifted trajectory rebuild failed")
local sample = assert(Trajectory.sample(rebuilt, 0), "rebuilt plan sample missing")
assertNumber(sample.speed, "current target speed")
assert(sample.speed > 5 and sample.speed <= 180,
  "target speed is outside planner limits")

-- A clearly faster car must select a continuous overtaking corridor, rather
-- than remain trapped behind a slower car on a fictitious fixed lane.
local ownProjection = assert(Geometry.sample(route, 0))
ownProjection.lateral = 0
local leaderProjection = assert(Geometry.sample(route, 30))
leaderProjection.lateral = 0
local ownCar = {
  position = {x = ownProjection.x, y = 0, z = ownProjection.z},
  look = {x = ownProjection.tx, y = 0, z = ownProjection.tz},
  velocity = {x = ownProjection.tx * 40, y = 0, z = ownProjection.tz * 40}
}
local leaderCar = {
  position = {x = leaderProjection.x, y = 0, z = leaderProjection.z},
  look = {x = leaderProjection.tx, y = 0, z = leaderProjection.tz},
  velocity = {x = leaderProjection.tx * 25, y = 0, z = leaderProjection.tz * 25}
}
local ownEntry = {
  index = 1, car = ownCar, projection = ownProjection, controlled = true,
  speedAlong = 40, lateralSpeed = 0, halfWidth = 1, halfLength = 2,
  model = {baseBrake = 10}
}
local leaderEntry = {
  index = 2, car = leaderCar, projection = leaderProjection, controlled = false,
  speedAlong = 25, lateralSpeed = 0, halfWidth = 1, halfLength = 2
}
local states = {
  [1] = {
    routeLateral = 0, offsetCurrent = 0, passState = "CLEAR",
    trafficLeaderIndex = -1, passLeaderIndex = -1
  }
}
local entries = {[1] = ownEntry, [2] = leaderEntry}
local callbacks = {
  baseOffset = function() return 0 end,
  safeBounds = function() return -6, 6 end
}
Traffic.prepare(route, {1}, entries, states, callbacks, 1 / 60)
assert(states[1].passState == "PASS", "safe full-width pass was not selected")
assert(math.abs(states[1].passTargetOffset) > 2.0 and
  math.abs(states[1].passTargetOffset) <= 6.0,
  "pass target is not separated from leader or exceeds the boundary")

-- A near-equal-speed leader cannot be safely cleared in the pass horizon:
-- the controller must follow/brake rather than start an impossible pass.
local slowOwn = {
  index = 3, car = ownCar, projection = ownProjection, controlled = true,
  speedAlong = 40, lateralSpeed = 0, halfWidth = 1, halfLength = 2,
  model = {baseBrake = 10}
}
local slowLeader = {
  index = 4, car = leaderCar, projection = leaderProjection, controlled = false,
  speedAlong = 39.5, lateralSpeed = 0, halfWidth = 1, halfLength = 2
}
local slowStates = {
  [3] = {routeLateral = 0, offsetCurrent = 0, passState = "CLEAR"}
}
Traffic.prepare(route, {3}, {[3] = slowOwn, [4] = slowLeader},
  slowStates, {
    baseOffset = function() return 0 end,
    safeBounds = function() return -6, 6 end
  }, 1 / 60)
assert(slowStates[3].passState ~= "PASS",
  "controller started a pass without a usable relative-speed margin")

-- On a narrow road the AI must not force a pass. It must see the
-- predicted longitudinal overlap and lower speed before the cars touch.
local blockedOwn = {
  index = 5, car = ownCar, projection = ownProjection, controlled = true,
  speedAlong = 40, lateralSpeed = 0, halfWidth = 1, halfLength = 2,
  model = {baseBrake = 10}
}
local blockedLeader = {
  index = 6, car = leaderCar, projection = leaderProjection, controlled = false,
  speedAlong = 25, lateralSpeed = 0, halfWidth = 1, halfLength = 2
}
local blockedStates = {
  [5] = {routeLateral = 0, offsetCurrent = 0, passState = "CLEAR"}
}
Traffic.prepare(route, {5}, {[5] = blockedOwn, [6] = blockedLeader},
  blockedStates, {
    baseOffset = function() return 0 end,
    safeBounds = function() return -1, 1 end
  }, 1 / 60)
assert(blockedStates[5].passState ~= "PASS",
  "controller forced an unsafe pass through a narrow corridor")
assert(blockedStates[5].safetySpeed ~= nil and
  blockedStates[5].safetySpeed < blockedOwn.speedAlong,
  "controller did not brake for a predicted vehicle overlap")


-- Runtime integration smoke tests with a strict CSP controls stub. These
-- exercise the same Driver entry points used by RaceController, not just the
-- standalone trajectory and traffic planners.
local mockCars, mockControls = {}, {}
_G.ac = {
  overrideCarControls = function(index)
    local controls = mockControls[index]
    if not controls then controls = {}; mockControls[index] = controls end
    return controls
  end,
  getCar = function(index) return mockCars[index] end
}
_G.physics = {
  preventAIFromRetiring = function() end
}
local Driver = require("race_driver")
local driverState = {
  nodes = nodes, loopRoute = true, boundsRecorded = false,
  p = {}, spawnHints = {}, trafficObservers = {}, trafficEntries = {}
}
local driverHelpers = {
  segmentCount = function() return #nodes end,
  boundsAt = function() return -8.0, 8.0 end,
  log = function() end
}
assert(Driver.setup({}, driverState, driverHelpers),
  "race driver setup failed with CSP controls API")

local function makeTestCar(distanceAlong, lateral, speed)
  local sample = assert(Geometry.sample(route, distanceAlong))
  return {
    isActive = true, isAIControlled = true, isRacingCar = true,
    aabbSize = {x = 2.0, y = 1.2, z = 4.5},
    steerLock = 450, mass = 800,
    position = {
      x = sample.x - sample.tz * (lateral or 0),
      y = sample.y,
      z = sample.z + sample.tx * (lateral or 0)
    },
    look = {x = sample.tx, y = 0, z = sample.tz},
    up = {x = 0, y = 1, z = 0},
    side = {x = sample.tz, y = 0, z = -sample.tx},
    velocity = {
      x = sample.tx * (speed or 0), y = 0, z = sample.tz * (speed or 0)
    },
    speedMs = speed or 0,
    localVelocity = {x = 0, y = 0, z = speed or 0},
    localAngularVelocity = {x = 0, y = 0, z = 0},
    acceleration = {x = 0, y = 0, z = 0},
    gas = 0, brake = 0
  }
end

local testSim = {carsCount = 2}
mockCars[1] = makeTestCar(75.0, 0.6, 8.0)
Driver.prepareTraffic(testSim, {1}, 1 / 60)
Driver.update(1, mockCars[1], 1 / 60)
local acquired = assert(driverState.p[1], "driver did not create per-car state")
assert(acquired.routeLocked and not acquired.projectionLost,
  "car on the recorded RoutePilot line was not acquired")
assert(acquired.controlWriteOk and mockControls[1].combineAxis == false,
  "CSP controls were not fully taken over")
assertNumber(mockControls[1].steer, "runtime steering command")
assertNumber(mockControls[1].gas, "runtime throttle command")
assertNumber(mockControls[1].brake, "runtime brake command")

-- A global nearest-point query must not falsely lock a car that is far away.
driverState.p = {}
driverState.trafficObservers = {}
driverState.trafficEntries = {}
mockControls[1] = {}
mockCars[1] = makeTestCar(75.0, 0, 0)
mockCars[1].position.x = mockCars[1].position.x + 1500
mockCars[1].position.z = mockCars[1].position.z + 1500
Driver.prepareTraffic(testSim, {1}, 1 / 60)
Driver.update(1, mockCars[1], 1 / 60)
local distant = assert(driverState.p[1], "distant car state missing")
assert(not distant.routeLocked and distant.projectionLost,
  "distant car was incorrectly locked to an arbitrary nearest route segment")
assert(distant.controlWriteOk and mockControls[1].gas == 0 and
  mockControls[1].brake == 1,
  "projection loss did not apply safe CSP braking")

-- A spawn segment/parameter is a deterministic seed for first acquisition.
driverState.p = {}
driverState.trafficObservers = {}
driverState.trafficEntries = {}
mockControls[1] = {}
local seedSample = assert(Geometry.sample(route, 245.0))
local seedProgress = assert(Geometry.distanceAt(route,
  seedSample.seg, seedSample.t))
driverState.spawnHints[1] = {
  segment = seedSample.seg, parameter = seedSample.t, cooldown = 0
}
mockCars[1] = {
  isActive = true, isAIControlled = true, isRacingCar = true,
  aabbSize = {x = 2.0, y = 1.2, z = 4.5}, steerLock = 450, mass = 800,
  position = {x = seedSample.x, y = seedSample.y, z = seedSample.z},
  look = {x = seedSample.tx, y = 0, z = seedSample.tz},
  up = {x = 0, y = 1, z = 0},
  velocity = {x = seedSample.tx * 8, y = 0, z = seedSample.tz * 8},
  speedMs = 8, localVelocity = {x = 0, y = 0, z = 8},
  localAngularVelocity = {x = 0, y = 0, z = 0},
  acceleration = {x = 0, y = 0, z = 0}, gas = 0, brake = 0
}
Driver.prepareTraffic(testSim, {1}, 1 / 60)
Driver.update(1, mockCars[1], 1 / 60)
local seeded = assert(driverState.p[1], "seeded car state missing")
assert(seeded.spawnSeedApplied and driverState.spawnHints[1] == nil,
  "teleport seed was not consumed by the race driver")
assert(seeded.routeLocked and math.abs(seeded.routeProgress - seedProgress) < 1.0,
  "driver did not lock to the supplied spawn segment and parameter")
assert(seeded.controlWriteOk,
  "seeded car did not receive CSP control commands")

-- The 1.38 behavior allowed a complete route to drive with generated default
-- bounds. Race 2.0 must not refuse to adopt the cars merely because the user
-- has not recorded custom boundaries on this track.
local RaceController = require("race_controller")
local rescueCalls = 0
local raceContext = {
  nodes = nodes, loopRoute = true, boundsRecorded = false,
  followGap = 8.0, logsEnabled = true, steeringDiagnostics = false
}
local raceHelpers = {
  segmentCount = function() return #nodes end,
  boundsAt = function() return -8.0, 8.0 end,
  log = function() end
}
local started, startReason = RaceController.start({}, raceContext, raceHelpers)
assert(started, "Race controller rejected fallback bounds: " .. tostring(startReason))

local raceSeed = assert(Geometry.sample(route, 245.0))
mockCars[1] = makeTestCar(245.0, 0.0, 8.0)
RaceController.onTeleport(1, raceSeed.seg, raceSeed.t, 0.0)
assert(RaceController.updateAll(testSim, 1 / 60, {
  teleportHome = function() rescueCalls = rescueCalls + 1; return true end,
  log = function() end
}), "Race controller did not dispatch the spawned car")
local seededSegment, seededLocked = RaceController.getRouteHint(1)
assert(seededLocked and seededSegment ~= nil,
  "RaceController did not pass the spawn hint through to RaceDriver")

-- A stationary AI car requesting throttle with no measurable movement must
-- reach the legacy 1.38 rescue watchdog and invoke the route teleport callback.
mockCars[1] = makeTestCar(245.0, 0.0, 0.0)
mockCars[1].gas = 1.0
for _ = 1, 150 do
  RaceController.updateAll(testSim, 0.1, {
    teleportHome = function()
      rescueCalls = rescueCalls + 1
      return true
    end,
    log = function() end
  })
  if rescueCalls > 0 then break end
end
assert(rescueCalls > 0,
  "RaceController failed to recover a stationary AI car")
RaceController.stop()

print("RoutePilot Race spawn/recovery tests: PASS")
