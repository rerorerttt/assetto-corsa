package.path = package.path .. ";../RoutePilot/?.lua;RoutePilot/?.lua"
-- Regression test for continuous segment boundaries and persisted cache round-trips.
-- Includes the RPTA3 cache signature version, semantic planner, steering anchors, and heavy-braking overlay.
local TrackAnalysis = require("track_analysis")

local route = { total = 1200.0, loop = false }
local function sample(_, s)
  local k = 0.0
  if s >= 300.0 and s <= 420.0 then k = 0.020 end
  return {x=s, z=0, k=k}
end

local analysis = assert(TrackAnalysis.build(route, sample, 150))
assert(analysis.count == 151)
local cornerCount, brakeCount, straightCount = 0, 0, 0
local previousKind, transitions = nil, 0
for i=1,analysis.count do
  local kind=analysis.mapKind[i]
  if kind=="CORNER" then cornerCount=cornerCount+1
  elseif kind=="BRAKE" then brakeCount=brakeCount+1
  elseif kind=="STRAIGHT" then straightCount=straightCount+1
  else error("unknown map kind: "..tostring(kind)) end
  if previousKind and previousKind~=kind then transitions=transitions+1 end
  previousKind=kind
end
assert(cornerCount >= 10, "continuous corner was not detected")
assert(brakeCount >= 1, "braking approach was not detected")
assert(straightCount >= 1, "straight sections were not retained")
assert(transitions <= 3, "classification fragmented into false segments")

local signature=assert(TrackAnalysis.signature(route,sample))
local serialized=assert(TrackAnalysis.serialize(analysis,signature))
local restored=assert(TrackAnalysis.parse(serialized,signature))
assert(restored.count==analysis.count)
for i=1,analysis.count do
  assert(restored.mapKind[i]==analysis.mapKind[i], "cache mismatch at "..i)
  assert(restored.sectionId[i]==analysis.sectionId[i], "section ID mismatch at "..i)
end
assert(TrackAnalysis.parse(serialized,"wrong-signature")==nil,
  "stale track cache was accepted")
print("track_analysis_test: OK")
