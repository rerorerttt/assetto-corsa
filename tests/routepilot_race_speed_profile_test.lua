package.path = "./RoutePilot/?.lua;" .. package.path
local RacingLine = require("racing_line")

local function makePlan(count, spacing, curvature)
  local values = {}
  for i = 1, count do values[i] = curvature end
  return {
    count = count,
    spacing = spacing,
    horizon = (count - 1) * spacing,
    curvature = values,
    loop = false
  }
end

local straight = RacingLine.buildSpeedProfile(makePlan(21, 5, 0.0001), 16, 8.5, 150)
assert(straight and straight.speed[1] >= 149.9,
  "straight speed envelope must not inherit the old 90 m/s ceiling")

local shallow = RacingLine.buildSpeedProfile(makePlan(21, 5, 0.001), 16, 8.5, 150)
assert(shallow and shallow.speed[1] < 150 and shallow.speed[1] > 100,
  "shallow curvature must be included in the high-speed envelope")

local tight = RacingLine.buildSpeedProfile(makePlan(21, 5, 0.02), 16, 8.5, 150)
assert(tight and tight.speed[1] < 40 and tight.speed[1] > 10,
  "tight-corner speed must be constrained by lateral grip")

local cspGrip = RacingLine.buildSpeedProfile(makePlan(21, 5, 0.02), 20, 8.5, 150)
assert(cspGrip and cspGrip.speed[1] > tight.speed[1],
  "accepted CSP AI grip must be reflected in the per-car speed envelope")

local mixed = makePlan(41, 5, 0.0001)
mixed.curvature[35] = 0.02
local braking = RacingLine.buildSpeedProfile(mixed, 16, 8.5, 150)
assert(braking and braking.speed[1] < 150,
  "future corner must propagate a braking constraint upstream")
assert(braking.speed[35] < braking.speed[1],
  "speed must be lower at the corner than on the approach")

local sampled = RacingLine.sampleSpeed(shallow, 25)
assert(type(sampled) == "number" and sampled > 0,
  "speed profile must remain sampleable")

print("Race speed-profile tests passed")
