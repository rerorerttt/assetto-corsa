-- Assigns a native per-car AC AI spline built from RevDaemon's recorded route.
-- This deliberately does not depend on the track-wide fast_lane.ai and never
-- writes into the active track folder. physics.setAISpline() loads this file
-- for each existing AI car and uses it instead of the track's main API spline.

local AIBaseSpline = {}

local activeTrackTag = nil
local activeSplinePath = nil
local activeRouteSignature = nil
local assigned = {}
local retryTimers = {}
local releasedCars = {}
local nextSignatureCheck = 0
local reportedError = nil

local UINT32 = 4294967296
local TWO23 = 8388608

local function packInt32(value)
  local n = math.floor(tonumber(value) or 0) % UINT32
  return string.char(
    n % 256,
    math.floor(n / 256) % 256,
    math.floor(n / 65536) % 256,
    math.floor(n / 16777216) % 256)
end

-- LuaJIT does not provide string.pack(); encode IEEE-754 float32 explicitly.
local function packFloat32(value)
  local v = tonumber(value) or 0
  if v ~= v then v = 0 end
  if v == math.huge then v = 3.402823466e38 end
  if v == -math.huge then v = -3.402823466e38 end

  local sign = 0
  if v < 0 then sign, v = 2147483648, -v end
  local bits = sign

  if v ~= 0 then
    local mantissa, exponent = math.frexp(v)
    local encodedExponent = exponent + 126
    if encodedExponent <= 0 then
      local subnormal = math.floor(v / (2 ^ -149) + 0.5)
      bits = sign + math.min(8388607, subnormal)
    elseif encodedExponent >= 255 then
      bits = sign + 2139095039
    else
      local encodedMantissa = math.floor((mantissa * 2 - 1) * TWO23 + 0.5)
      if encodedMantissa >= TWO23 then
        encodedMantissa = 0
        encodedExponent = encodedExponent + 1
      end
      if encodedExponent >= 255 then
        bits = sign + 2139095039
      else
        bits = sign + encodedExponent * TWO23 + encodedMantissa
      end
    end
  end

  return packInt32(bits)
end

local function finite(value)
  value = tonumber(value)
  if not value or value ~= value or value == math.huge or value == -math.huge then
    return 0
  end
  return value
end

local function distance3(a, b)
  local dx, dy, dz = b.x - a.x, b.y - a.y, b.z - a.z
  return math.sqrt(dx * dx + dy * dy + dz * dz)
end

local function directionAt(nodes, index)
  local count = #nodes
  local previous = nodes[index > 1 and index - 1 or count]
  local following = nodes[index < count and index + 1 or 1]
  local dx = finite(following.x) - finite(previous.x)
  local dy = finite(following.y) - finite(previous.y)
  local dz = finite(following.z) - finite(previous.z)
  local length = math.sqrt(dx * dx + dy * dy + dz * dz)
  if length < 0.0001 then return 0, 0, 1 end
  return dx / length, dy / length, dz / length
end

local function routeSignature(nodes)
  local hash = 2166136261
  local function add(value)
    local n = math.floor(finite(value) * 100 + 0.5) % UINT32
    hash = (hash * 16777619 + n) % UINT32
  end
  add(#nodes)
  for i = 1, #nodes do
    local p = nodes[i]
    add(p.x); add(p.y); add(p.z)
  end
  return string.format("%08x", hash)
end

local function writeRouteSpline(nodes, signature, log)
  if #nodes < 3 then return nil, "at least three route points are required" end
  if type(io) ~= "table" or type(io.open) ~= "function" then
    return nil, "CSP file I/O is unavailable"
  end
  if type(ac) ~= "table" or type(ac.dirname) ~= "function" then
    return nil, "cannot resolve RevDaemon application folder"
  end

  local okDir, appDir = pcall(ac.dirname)
  if not okDir or type(appDir) ~= "string" or appDir == "" then
    return nil, "cannot resolve RevDaemon application folder"
  end

  local path = appDir .. "/runtime_fast_lane_" .. signature .. ".ai"
  local points = {}
  local extras = {}
  local cumulative = 0
  local count = #nodes

  -- V7 fast_lane.ai: 16-byte header, 20 bytes per ideal point,
  -- extra-count, then 72 bytes of detail data per point.
  points[#points + 1] = packInt32(7)
  points[#points + 1] = packInt32(count)
  points[#points + 1] = packInt32(0)       -- lap time: app controls the speed
  points[#points + 1] = packInt32(count)   -- sample count

  for i = 1, count do
    local p = nodes[i]
    local x, y, z = finite(p.x), finite(p.y), finite(p.z)
    if i > 1 then cumulative = cumulative + distance3(nodes[i - 1], p) end
    points[#points + 1] = packFloat32(x)
    points[#points + 1] = packFloat32(y)
    points[#points + 1] = packFloat32(z)
    points[#points + 1] = packFloat32(cumulative)
    points[#points + 1] = packInt32(i - 1)

    local fx, fy, fz = directionAt(nodes, i)
    extras[#extras + 1] = packFloat32(300.0) -- speed hint, km/h
    extras[#extras + 1] = packFloat32(1.0)   -- gas hint
    extras[#extras + 1] = packFloat32(0.0)   -- brake hint
    extras[#extras + 1] = packFloat32(0.0)   -- obsolete lateral G
    extras[#extras + 1] = packFloat32(8.0)   -- radius
    extras[#extras + 1] = packFloat32(8.0)   -- left side
    extras[#extras + 1] = packFloat32(8.0)   -- right side
    extras[#extras + 1] = packFloat32(0.0)   -- camber
    extras[#extras + 1] = packFloat32(1.0)   -- direction
    extras[#extras + 1] = packFloat32(0.0)   -- normal X
    extras[#extras + 1] = packFloat32(1.0)   -- normal Y
    extras[#extras + 1] = packFloat32(0.0)   -- normal Z
    extras[#extras + 1] = packFloat32(cumulative)
    extras[#extras + 1] = packFloat32(fx)
    extras[#extras + 1] = packFloat32(fy)
    extras[#extras + 1] = packFloat32(fz)
    extras[#extras + 1] = packFloat32(0.0)   -- tag
    extras[#extras + 1] = packFloat32(0.0)   -- grade
  end

  points[#points + 1] = packInt32(count)
  for i = 1, #extras do points[#points + 1] = extras[i] end

  local openOK, file = pcall(io.open, path, "wb")
  if not openOK or not file then return nil, "cannot create runtime AI spline file" end
  local writeOK, writeError = pcall(function()
    file:write(table.concat(points))
    file:close()
  end)
  if not writeOK then
    pcall(function() file:close() end)
    return nil, tostring(writeError)
  end

  if log then
    log("AI_ROUTE_SPLINE_WRITTEN points=%d bytes=%d path=%s",
      count, 16 + count * 20 + 4 + count * 72, path)
  end
  return path
end

local function reset(trackTag)
  activeTrackTag = tostring(trackTag or "track")
  activeSplinePath = nil
  activeRouteSignature = nil
  assigned = {}
  retryTimers = {}
  releasedCars = {}
  nextSignatureCheck = 0
  reportedError = nil
end

local function releaseNativeAI(carIndex, log)
  if releasedCars[carIndex] then return end
  if type(physics) ~= "table" then return end

  local function callIfAvailable(name, ...)
    local fn = physics[name]
    if type(fn) ~= "function" then return end
    local ok, result = pcall(fn, ...)
    if not ok and log then
      log("AI_RELEASE_ERROR id=%d api=%s error=%s", carIndex, name, tostring(result))
    end
  end

  callIfAvailable("setAINoInput", carIndex, false)
  callIfAvailable("setAIStopCounter", carIndex, 0)
  callIfAvailable("setGentleStop", carIndex, false)
  callIfAvailable("setAITimeToStart", carIndex, 0)
  callIfAvailable("awakeCar", carIndex)
  releasedCars[carIndex] = true
end

local function assignRouteSpline(carIndex, sim, dt, log)
  if not activeSplinePath then return end
  if sim.customAISplinesAllowed == false then
    local reason = "customAISplinesAllowed=false; CSP does not allow per-car AI splines in this session"
    if log and reportedError ~= reason then
      reportedError = reason
      log("AI_ROUTE_SPLINE_UNAVAILABLE reason=%s", reason)
    end
    return
  end
  if type(physics) ~= "table" or type(physics.setAISpline) ~= "function" then
    local reason = "physics.setAISpline() is unavailable"
    if log and reportedError ~= reason then
      reportedError = reason
      log("AI_ROUTE_SPLINE_UNAVAILABLE reason=%s", reason)
    end
    return
  end
  if assigned[carIndex] then return end

  local wait = retryTimers[carIndex] or 0
  if wait > 0 then
    retryTimers[carIndex] = math.max(0, wait - dt)
    return
  end

  local callOK, result = pcall(physics.setAISpline, carIndex, activeSplinePath, nil)
  if callOK and result == true then
    assigned[carIndex] = true
    retryTimers[carIndex] = nil
    reportedError = nil
    if log then
      log("AI_ROUTE_SPLINE_ASSIGNED id=%d path=%s", carIndex, activeSplinePath)
    end
  else
    retryTimers[carIndex] = 1.0
    local reason = callOK and "CSP rejected the generated per-car spline" or tostring(result)
    if log and reportedError ~= reason then
      reportedError = reason
      log("AI_ROUTE_SPLINE_ASSIGN_RETRY id=%d reason=%s", carIndex, reason)
    end
  end
end

function AIBaseSpline.update(sim, nodes, trackTag, dt, log)
  if not sim then return end
  local tag = tostring(trackTag or "track")
  if activeTrackTag ~= tag then reset(tag) end

  local frameDt = math.max(0, tonumber(dt) or 0.016)
  nextSignatureCheck = nextSignatureCheck - frameDt
  if nextSignatureCheck <= 0 then
    nextSignatureCheck = 1.5
    if type(nodes) == "table" and #nodes >= 3 then
      local signature = routeSignature(nodes)
      if signature ~= activeRouteSignature then
        local path, reason = writeRouteSpline(nodes, signature, log)
        if path then
          activeSplinePath = path
          activeRouteSignature = signature
          assigned = {}
          retryTimers = {}
          reportedError = nil
          if log then
            log("AI_ROUTE_SPLINE_READY signature=%s; independent of track fast_lane.ai",
              signature)
          end
        elseif log and reportedError ~= reason then
          reportedError = reason
          log("AI_ROUTE_SPLINE_BUILD_FAILED reason=%s", tostring(reason))
        end
      end
    end
  end

  for carIndex = 0, sim.carsCount - 1 do
    local car = ac.getCar(carIndex)
    if car and car.isActive and car.isAIControlled then
      assignRouteSpline(carIndex, sim, frameDt, log)
      releaseNativeAI(carIndex, log)
    else
      assigned[carIndex] = nil
      retryTimers[carIndex] = nil
      releasedCars[carIndex] = nil
    end
  end
end

return AIBaseSpline
