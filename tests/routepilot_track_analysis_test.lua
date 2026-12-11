package.path = package.path .. ";../RoutePilot/?.lua;RoutePilot/?.lua"
-- Regression test for continuous segment boundaries and persisted cache round-trips.
-- Includes the RPTA7 cache signature version, semantic planner, steering anchors, and heavy-braking overlay.
local TrackAnalysis = require("track_analysis")

local route = { total = 1200.0, loop = false }
local function sample(_, s)
  local k = 0.0
  if s >= 300.0 and s <= 420.0 then k = 0.026
  elseif s >= 650.0 and s <= 1000.0 then k = 0.004
  elseif s >= 1050.0 and s <= 1070.0 then k = 0.010 end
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
for i=1,analysis.count do
  local s=(i-1)*analysis.spacing
  if s>=1050.0 and s<=1070.0 then
    assert(analysis.mapKind[i]=="STRAIGHT",
      "a short isolated curvature spike became a false corner")
  end
end
assert(brakeCount >= 1, "braking approach was not detected")
assert(straightCount >= 1, "straight sections were not retained")
for i=1,analysis.count do
  local s=(i-1)*analysis.spacing
  if s>=700.0 and s<=950.0 then
    assert(analysis.mapKind[i]=="STRAIGHT",
      "a gentle sweep was incorrectly classified as a tight corner")
  end
end

assert(transitions <= 3, "classification fragmented into false segments")

-- A long shallow S-shaped section must stay purple: opposite bends do not
-- become a cyan corner merely because their absolute angles accumulate.
local shallowRoute = { total = 900.0, loop = false }
local function shallowSample(_, distance)
  local k = 0.0035 * math.sin(distance / 24.0)
  return {x=distance,z=0,k=k}
end
local shallowAnalysis = assert(TrackAnalysis.build(shallowRoute, shallowSample, 112))
for i=1,shallowAnalysis.count do
  assert(shallowAnalysis.mapKind[i] ~= "CORNER",
    "small alternating bends were incorrectly grouped into a steep corner")
end

-- Two genuinely steep corners separated by a long straight must remain two
-- complete cyan zones with one continuous purple gap between them.
local pairRoute = { total = 1500.0, loop = false }
local function pairSample(_, distance)
  local k = 0
  if (distance >= 250 and distance <= 350) or
      (distance >= 950 and distance <= 1050) then k = 0.024 end
  return {x=distance,z=0,k=k}
end
local pairAnalysis = assert(TrackAnalysis.build(pairRoute, pairSample, 188))
local firstCorner, secondCorner = false, false
for i=1,pairAnalysis.count do
  local distance=(i-1)*pairAnalysis.spacing
  if distance>=250 and distance<=350 and pairAnalysis.mapKind[i]=="CORNER" then firstCorner=true end
  if distance>=950 and distance<=1050 and pairAnalysis.mapKind[i]=="CORNER" then secondCorner=true end
  if distance>=500 and distance<=800 then
    assert(pairAnalysis.mapKind[i]=="STRAIGHT",
      "separate corners were incorrectly joined across a long straight")
  end
end
assert(firstCorner and secondCorner, "both steep corners must be detected")
for i=1,pairAnalysis.count do
  local distance=(i-1)*pairAnalysis.spacing
  if distance>=250 and distance<=350 or distance>=950 and distance<=1050 then
    assert(pairAnalysis.mapKind[i]=="CORNER",
      "a cyan corner core was overwritten by a blue braking segment")
  end
end


local signature=assert(TrackAnalysis.signature(route,sample))
local serialized=assert(TrackAnalysis.serialize(analysis,signature))
local restored=assert(TrackAnalysis.parse(serialized,signature))
assert(restored.count==analysis.count)
for i=1,analysis.count do
  assert(restored.mapKind[i]==analysis.mapKind[i], "cache mismatch at "..i)
  assert(restored.sectionId[i]==analysis.sectionId[i], "section ID mismatch at "..i)
  assert(restored.mapSectionId[i]==analysis.mapSectionId[i],
    "map section ID mismatch at "..i)
end
assert(TrackAnalysis.parse(serialized,"wrong-signature")==nil,
  "stale track cache was accepted")
-- The same road geometry must produce different braking approaches for
-- different per-car brake capabilities. Weak brakes begin slowing earlier.
local RacingLine=require("racing_line")
local plan={count=101,spacing=10.0,horizon=1000.0,loop=false,curvature={}}
for i=1,101 do plan.curvature[i]=0.0 end
for i=70,74 do plan.curvature[i]=0.020 end
local strongBrake=assert(RacingLine.buildSpeedProfile(plan,20.0,10.0,55.0,nil))
local weakBrake=assert(RacingLine.buildSpeedProfile(plan,20.0,5.0,55.0,nil))
local strongSpeed=assert(RacingLine.sampleSpeed(strongBrake,550.0))
local weakSpeed=assert(RacingLine.sampleSpeed(weakBrake,550.0))
assert(weakSpeed<strongSpeed,
  "weaker-braking car did not receive an earlier braking constraint")

-- The speed planner must consume the shared map: a shallow purple section
-- does not create its own corner speed cap, while cyan does.
local semanticPlan={count=41,spacing=10.0,horizon=400.0,loop=false,curvature={}}
local semanticAnalysis={count=41,spacing=10.0,total=400.0,loop=false,
  mapKind={},mapSectionId={},sectionId={}}
for i=1,41 do
  semanticPlan.curvature[i]=0.010
  semanticAnalysis.mapKind[i]=(i>=20 and i<=24) and "CORNER" or
    ((i>=15 and i<20) and "BRAKE" or "STRAIGHT")
  semanticAnalysis.mapSectionId[i]=i
  semanticAnalysis.sectionId[i]=i
end
local semanticProfile=assert(RacingLine.buildSpeedProfile(
  semanticPlan,18.0,9.0,55.0,semanticAnalysis))
assert(semanticProfile.localCurveSpeed[5]==55.0,
  "purple straight was not kept at full target speed")
assert(semanticProfile.localCurveSpeed[22]<55.0,
  "cyan corner did not create a corner speed target")
assert(semanticProfile.speed[15]<55.0,
  "blue braking approach did not inherit the corner braking envelope")

print("track_analysis_test: OK")
