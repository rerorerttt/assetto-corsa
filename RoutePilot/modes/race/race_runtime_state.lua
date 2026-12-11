-- Private mutable state for the Race controller. Track arrays are App-owned inputs.
local RaceRuntimeState = {}
function RaceRuntimeState.new()
  return {
    p = {},
    spawnDone = false,
    spawnPerformed = false,
    spawnWait = 0.0,
    spawnStable = 0.0,
    spawnLastRoster = "",
    spawnHints = {},
    endTeleportCooldown = {},
    endRouteMetrics = nil,
    endRouteMetricCount = nil,
    endRouteMetricLoop = nil,
    rescueWatch = {},
    routeGeometry = nil,
    routeLength = 0.0,
    routeMetricCount = nil,
    routeMetricLoop = nil,
    playerTelemetry = nil,
    nodes = {},
    loopRoute = true,
    loaded = false,
    recLine = false,
    enabled = true,
    logsEnabled = true,
    steeringDiagnostics = false,
    followGap = 8.0
  }
end
return RaceRuntimeState
