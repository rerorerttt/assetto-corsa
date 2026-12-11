-- Private mutable state for the Race controller. Track arrays are App-owned inputs.
local RaceRuntimeState = {}
function RaceRuntimeState.new()
  return {
    p = {},
    routeGeometry = nil,
    routeLength = 0.0,
    routeMetricCount = nil,
    routeMetricLoop = nil,
    playerTelemetry = nil,
    nodes = {},
    loopRoute = true,
    spawnHints = {},
    logsEnabled = true,
    steeringDiagnostics = false,
    followGap = 8.0
  }
end
return RaceRuntimeState
