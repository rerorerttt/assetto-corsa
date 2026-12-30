-- Assigns a route-derived AI spline only on tracks without a native fast_lane.ai.
-- The spline is a bootstrap dependency: RevDaemon still places and drives every
-- AI car using its own recorded route and the existing mode controllers.
local AIBaseSpline = {}

local ffiOK, ffi = pcall(require, "ffi")
local activeTrackTag = nil
local activeNodes = nil
local activeSignature = nil
local activePath = nil
local activeFileReady = false
local fileRetryTimer = 0
local fileErrorLogged = nil
local assigned = {}
local retryTimers = {}

local function finite(value, fallback)
  value = tonumber(value)
  if not value or value ~= value or value == math.huge or value == -math.huge then
    return fallback or 0
  end
  return value
end

local function routeSignature(nodes, trackTag)
  local hash = 5381
  local tag = tostring(trackTag or "track")
  for i = 1, #tag do
    hash = (hash * 33 + string.byte(tag, i)) % 2147483647
  end
  for i = 1, #nodes do
    local node = nodes[i]
    local x = math.floor(finite(node.x) * 10)
    local y = math.floor(finite(node.y) * 10)
    local z = math.floor(finite(node.z) * 10)
    hash = (hash * 33 + x + y * 3 + z * 7 + i) % 2147483647
  end
  return tostring(math.floor(hash))
end

local function resetForRoute(trackTag, nodes)
  activeTrackTag = tostring(trackTag or "track")
  activeNodes = nodes
  activeSignature = routeSignature(nodes, trackTag)
  activePath = nil
  activeFileReady = false
  fileRetryTimer = 0
  fileErrorLogged = nil
  assigned = {}
  retryTimers = {}
end

local function buildFallbackFile(nodes, trackTag, signature)
  if not ffiOK then return false, "LuaJIT FFI is unavailable" end
  if type(io) ~= "table" or type(io.open) ~= "function" then
    return false, "file I/O is unavailable"
  end
  if type(ac) ~= "table" or type(ac.dirname) ~= "function" then
    return false, "ac.dirname() is unavailable"
  end

  local dirOK, appDir = pcall(ac.dirname)
  if not dirOK or type(appDir) ~= "string" or appDir == "" then
    return false, "application directory is unavailable"
  end

  local safeTag = string.gsub(tostring(trackTag or "track"), "[^%w_%-]", "_")
  safeTag = string.sub(safeTag, 1, 48)
  local path = appDir .. "/RevDaemon_Fallback_" .. safeTag .. "_" .. signature .. ".ai"

  local count = #nodes
  if count > 3 then
    local first, last = nodes[1], nodes[count]
    local dx = finite(first.x) - finite(last.x)
    local dy = finite(first.y) - finite(last.y)
    local dz = finite(first.z) - finite(last.z)
    if dx * dx + dy * dy + dz * dz < 0.01 then
      count = count - 1
    end
  end
  if count < 2 then return false, "route has fewer than two points" end

  -- AC fast_lane.ai layout: 16-byte header, then 20 bytes per ideal-line
  -- point (X, AC-Z, AC-Y, cumulative distance, index), then 72 bytes of
  -- detail data per point. The coordinate order follows the documented
  -- AC/Blender conversion used by the open-source AI-line importer/exporter.
  local byteCount = 16 + count * 92
  local buffer = ffi.new("unsigned char[?]", byteCount)
  local raw = ffi.cast("unsigned char*", buffer)
  local header = ffi.cast("int*", raw)
  header[0] = 7
  header[1] = count
  header[2] = 0
  header[3] = 0

  local totalDistance = 0
  local previousX, previousY, previousZ = nil, nil, nil
  for i = 1, count do
    local node = nodes[i]
    local x = finite(node.x)
    local y = finite(node.y)
    local z = finite(node.z)

    if previousX ~= nil then
      local dx, dy, dz = x - previousX, y - previousY, z - previousZ
      totalDistance = totalDistance + math.sqrt(dx * dx + dy * dy + dz * dz)
    end
    previousX, previousY, previousZ = x, y, z

    local recordOffset = 16 + (i - 1) * 20
    local record = ffi.cast("float*", raw + recordOffset)
    record[0] = x
    record[1] = z
    record[2] = y
    record[3] = totalDistance
    local pointIndex = ffi.cast("int*", raw + recordOffset + 16)
    pointIndex[0] = i - 1
  end

  local detailsOffset = 16 + count * 20
  for i = 0, count - 1 do
    local details = ffi.cast("float*", raw + detailsOffset + i * 72)
    if i == 0 then
      -- AC's basic AI-line format uses this subnormal value as a point-count marker.
      details[0] = 1.40129846432481e-45 * count
    end
    details[6] = 2.0
    details[7] = 2.0
  end

  local data = ffi.string(ffi.cast("const char*", raw), byteCount)
  local openOK, file = pcall(io.open, path, "wb")
  if not openOK or not file then return false, "could not create fallback spline file" end

  local writeOK, writeError = pcall(function()
    local wrote, err = file:write(data)
    if not wrote then error(err or "write failed") end
    local closed, closeError = file:close()
    if not closed then error(closeError or "close failed") end
  end)
  if not writeOK then
    pcall(function() file:close() end)
    return false, tostring(writeError)
  end

  return true, path
end

function AIBaseSpline.update(sim, nodes, trackTag, dt, log)
  if not sim or type(nodes) ~= "table" or #nodes < 2 then return end
  if type(ac) ~= "table" or type(ac.hasTrackSpline) ~= "function" then return end

  local checkOK, hasTrackSpline = pcall(ac.hasTrackSpline)
  if not checkOK then return end

  local frameDt = math.max(0, finite(dt, 0.016))
  local normalizedTrackTag = tostring(trackTag or "track")
  if activeTrackTag ~= normalizedTrackTag or activeNodes ~= nodes then
    resetForRoute(normalizedTrackTag, nodes)
  end

  -- Preserve the track's original spline whenever it exists.
  if hasTrackSpline then
    assigned = {}
    retryTimers = {}
    return
  end

  if not activeFileReady then
    if fileRetryTimer > 0 then
      fileRetryTimer = math.max(0, fileRetryTimer - frameDt)
      return
    end
    local fileOK, pathOrError = buildFallbackFile(nodes, normalizedTrackTag, signature)
    if not fileOK then
      fileRetryTimer = 2.0
      if log and fileErrorLogged ~= tostring(pathOrError) then
        fileErrorLogged = tostring(pathOrError)
        log("AI_FALLBACK_FILE_ERROR reason=%s", fileErrorLogged)
      end
      return
    end
    activePath = pathOrError
    activeFileReady = true
    fileErrorLogged = nil
    if log then log("AI_FALLBACK_FILE_READY points=%d", #nodes) end
  end

  if type(physics) ~= "table" or type(physics.setAISpline) ~= "function" then return end

  for carIndex = 0, sim.carsCount - 1 do
    local car = ac.getCar(carIndex)
    if car and car.isActive and car.isAIControlled then
      if not assigned[carIndex] then
        local wait = retryTimers[carIndex] or 0
        if wait <= 0 then
          local callOK, result = pcall(physics.setAISpline, carIndex, activePath, nil)
          if callOK and result ~= false then
            assigned[carIndex] = true
            retryTimers[carIndex] = nil
            if log then log("AI_FALLBACK_SPLINE_ASSIGNED id=%d", carIndex) end
          else
            retryTimers[carIndex] = 1.0
            if log then
              log("AI_FALLBACK_SPLINE_RETRY id=%d result=%s",
                carIndex, tostring(result))
            end
          end
        else
          retryTimers[carIndex] = math.max(0, wait - frameDt)
        end
      end
    else
      assigned[carIndex] = nil
      retryTimers[carIndex] = nil
    end
  end
end

return AIBaseSpline
