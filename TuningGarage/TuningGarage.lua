-- Ezy's Car Tuner v0.9
-- In-game cosmetic + mechanical car tuning, per-car presets.
-- Author: ezy

--------------------------------------------------------------------------------
-- Part catalogue is loaded from parts.lua — see that file to add/edit types
-- and per-part overrides. The main script never needs to be touched for new
-- parts (drop a KN5 into data/ with the right prefix, done).
--------------------------------------------------------------------------------
local PARTS_CONFIG    = require("parts")
local PART_TYPES      = PARTS_CONFIG.types or {}
local PART_OVERRIDES  = PARTS_CONFIG.partOverrides or {}
local MATERIAL_DEFS   = PARTS_CONFIG.materials or {}

local online          = require("online")

-- Optional addons. Try-load each; if the addon files are missing the main
-- app runs without them. Add new addons here.
local function tryLoadAddon(path)
  local ok, mod = pcall(require, path)
  if ok and type(mod) == "table" then return mod end
  -- Surface the load error so a botched edit doesn't just silently hide the
  -- addon's tab. ac.error writes to AC's error console + custom_shaders log.
  pcall(function()
    if ac and ac.error then
      ac.error("[TuningGarage] addon load failed: " .. path .. " -> " ..
               tostring(mod))
    elseif ac and ac.log then
      ac.log("[TuningGarage] addon load failed: " .. path .. " -> " ..
             tostring(mod))
    end
  end)
  return nil
end
local garageAddon = tryLoadAddon("addons.tuning_garage.garage")

local function typeById(id)
  for _, t in ipairs(PART_TYPES) do
    if t.id == id then return t end
  end
  return nil
end

-- Resolve the effective default offset / rotation for a specific part instance.
-- Per-part override beats type default; either may be absent.
local function defaultOffsetFor(part)
  if not part then return vec3(0, 0, 0) end
  local ov = PART_OVERRIDES[part.id]
  if ov and ov.defaultOffset then
    return vec3(ov.defaultOffset.x, ov.defaultOffset.y, ov.defaultOffset.z)
  end
  local t = typeById(part.typeId)
  if t and t.defaultOffset then
    return vec3(t.defaultOffset.x, t.defaultOffset.y, t.defaultOffset.z)
  end
  return vec3(0, 0, 0)
end

local function defaultRotationFor(part)
  if not part then return nil end
  local ov = PART_OVERRIDES[part.id]
  if ov and ov.defaultRotation then return ov.defaultRotation end
  local t = typeById(part.typeId)
  if t and t.defaultRotation then return t.defaultRotation end
  return nil
end

-- Parts grouped by type id. Filled by discoverExternalParts() at init.
local partsByType = {}
for _, t in ipairs(PART_TYPES) do partsByType[t.id] = {} end

--------------------------------------------------------------------------------
-- Palette
--------------------------------------------------------------------------------
-- Palette aligned with the public website (tuning-garage.club). Hex sources:
--   #050807 bg, #00ff5c primary, #00b341 primaryDim, #00d4ff accent (cyan),
--   #ffd84d gold, #0e1612 subtle border. Surfaces sit slightly above bg
--   with the same green-tinted darkness so the panels read as one stack.
-- Black / green / orange. Green stays the brand primary (sliders, on-states,
-- title); orange is the single accent (active tab, SAVE TO CAR, framing/login).
-- Surfaces are neutral warm-dark (NOT green-tinted) so the UI doesn't read as
-- "all green" — green is reserved for actual brand moments.
local COL = {
  bg          = rgbm(0.030, 0.029, 0.026, 1.0),  -- warm near-black
  surface     = rgbm(0.090, 0.086, 0.078, 1.0),  -- neutral panel
  surfaceHi   = rgbm(0.132, 0.126, 0.114, 1.0),  -- raised panel
  primary     = rgbm(0.000, 1.000, 0.361, 1.0),  -- #00ff5c brand green
  primaryDim  = rgbm(0.000, 0.640, 0.250, 1.0),  -- dim brand green
  accent      = rgbm(1.000, 0.490, 0.110, 1.0),  -- #ff7d1c warm orange
  accentDim   = rgbm(0.540, 0.247, 0.055, 1.0),  -- muted orange
  gold        = rgbm(1.000, 0.780, 0.300, 1.0),  -- amber (sparse)
  danger      = rgbm(0.900, 0.300, 0.230, 1.0),  -- errors / RESET only
  text        = rgbm(0.915, 0.920, 0.905, 1.0),  -- near-neutral white
  textDim     = rgbm(0.490, 0.500, 0.470, 1.0),
  transparent = rgbm(0, 0, 0, 0),
}

--------------------------------------------------------------------------------
-- Defaults
--------------------------------------------------------------------------------
-- topSpeed: km/h cap that the boost-force respects (above the cap, no boost).
-- accel:    percentage multiplier on the booster — 100 = stock (no force),
--           1000 = max. Internally mapped to (accel - 100) / 9 m/s² so the
--           old 0-100 m/s² range corresponds to 100-1000% in the UI.
-- weight:   ballast in kg (negative = lighter).
-- grip:     +/- delta on tyre grip (signs flipped against setGripDecrease).
local PERF_DEFAULT = { topSpeed = 250, accel = 100, weight = 0.0, grip = 0.0 }

-- Map percentage slider → m/s² boost. Anything ≤ 100% means "no boost".
local function accelPctToMs2(pct)
  pct = pct or 100
  if pct <= 100 then return 0 end
  return (pct - 100) / 9
end
--------------------------------------------------------------------------------
-- State
--   partSlot[typeId]: id of the part attached for that type, or nil for none.
--   offset:           delta of the *viewed* part (sliders write into this).
--   The preset stores both: slots per type (which part is active) and per-part
--   offsets so each part keeps its own placement when toggled away and back.
--------------------------------------------------------------------------------
local state = {
  typeIdx      = 1,
  partSlot     = {},                      -- [typeId] = partId | nil
  typeOffsets  = {},                      -- [typeId] = vec3 (delta from type default)
  typeScales   = {},                      -- [typeId] = number  (uniform scale)
  typeLongScale = {},                     -- [typeId] = number  (scale along car length / Z)
  typeTilt     = {},                      -- [typeId] = number  (pitch degrees about car lateral / X)
  compositeTypes = {},                    -- [typeId] = true when a PC-editor composite is active (hides the single part)
  typePreset   = {},                      -- [typeId] = active PC-editor preset index (1..N), per-car
  camOverrides = {},                      -- [typeId] = { pos = {x,y,z}, look = {x,y,z} }
  perf         = { topSpeed = 250, accel = 100, weight = 0.0, grip = 0.0 },
  partPhysics  = true,                    -- whether body parts contribute weight/grip
  customColor  = {},                      -- [typeId] = { enabled = bool, color = rgb }
  lights       = {
    headlight = { enabled = false, color = { r = 1, g = 1, b = 1 }, intensity = 2.0 },
    underbody = { enabled = false, color = { r = 1, g = 0, b = 0.5 }, intensity = 3.0, range = 4.0 },
  },
  presets      = {},
  presetIdx    = 0,
  -- Additional car upload shots. Six slots; each entry is either nil
  -- (slot empty, no shot taken) or { pos = vec3, look = vec3 } in
  -- CAR-LOCAL coordinates so the same pose works regardless of where
  -- the car is in the world. Set via the SET CAR PHOTO N (F5 ORBIT)
  -- buttons in the SHARE section — dev/once-per-car-class — values
  -- get dumped to exported_state.txt for re-bake into source defaults.
  carShots     = { nil, nil, nil, nil, nil, nil },
}

local loaded      = {}     -- partId -> ac.SceneReference  (own car)
local pendingLoad = {}     -- partId -> true while async load in flight (own car)
local initialised = false

-- Remote players: KN5s we've loaded onto someone else's car and the last
-- snapshot they broadcast (so we can diff slot changes without re-loading
-- everything every tick).
local remoteLoaded = {}    -- [carIdx][partId] = ac.SceneReference
local remoteSnaps  = {}    -- [carIdx] = last applied snapshot

-- Stock spec read once from the car's data.acd at init. nil means we couldn't
-- parse it (encrypted+restricted, or an unusual mod). UI tolerates nils.
local stockSpecs = {
  mass        = nil,   -- kg
  maxHp       = nil,   -- bhp
  maxHpRpm    = nil,
  maxTorque   = nil,   -- Nm
  maxTorqueRpm = nil,
  powerCurve  = nil,   -- ac.DataLUT11 with rpm→Nm
  rpmLimit    = nil,
  topSpeed    = nil,   -- km/h, estimated from drivetrain + tyres + rpm limit
}

local cam = {
  ref      = nil,
  enabled  = true,
  share    = 0,
  position = nil,
  look     = nil,
}
local windowHeartbeat = 0

-- DEBUG: rolling camera-decision log for diagnosing the walking-mode swing.
local DBG_CAM_FILE = (ac.getFolder(ac.FolderID.ACAppsLua) or "")
  .. "\\TuningGarage\\addons\\tuning_garage\\dbg_camera.txt"
local dbgCamT = 0
local dbgCamLines = {}

local toast = { msg = "", time = 0, color = COL.text }
local function showToast(msg, color)
  toast.msg = msg
  toast.time = 2.8
  toast.color = color or COL.primary
end

--------------------------------------------------------------------------------
-- Accessors
--------------------------------------------------------------------------------
local function activeType()
  return PART_TYPES[state.typeIdx]
end

local function partsOfActiveType()
  local t = activeType(); if not t then return {} end
  return partsByType[t.id] or {}
end

-- Returns the currently *viewed* part (the one whose offset the sliders edit),
-- or nil if the active type has no part slotted.
local function viewedPart()
  local t = activeType(); if not t then return nil end
  local partId = state.partSlot[t.id]
  if not partId then return nil end
  for _, p in ipairs(partsByType[t.id] or {}) do
    if p.id == partId then return p end
  end
  return nil
end

local function findPartDef(id)
  for _, t in ipairs(PART_TYPES) do
    for _, p in ipairs(partsByType[t.id] or {}) do
      if p.id == id then return p end
    end
  end
  return nil
end

--------------------------------------------------------------------------------
-- Persistence
--------------------------------------------------------------------------------
local function storageKey(suffix)
  return "tg_" .. ac.getCarID(0) .. "_" .. suffix
end

local function savePresets()
  ac.storage[storageKey("presets")]   = JSON.stringify(state.presets)
  ac.storage[storageKey("presetIdx")] = tostring(state.presetIdx)
end

local function loadPresets()
  local raw = ac.storage[storageKey("presets")]
  if raw and raw ~= "" then
    local ok, parsed = pcall(JSON.parse, raw)
    if ok and type(parsed) == "table" then state.presets = parsed end
  end
  state.presetIdx = tonumber(ac.storage[storageKey("presetIdx")] or "0") or 0
  if state.presetIdx > #state.presets then state.presetIdx = 0 end
end

local function loadCamPref()
  local v = ac.storage["tg_camFocus"]
  if v ~= nil and v ~= "" then cam.enabled = (v == "true") end
end

local function saveCamPref()
  ac.storage["tg_camFocus"] = cam.enabled and "true" or "false"
end

local function loadPartPhysicsPref()
  local v = ac.storage["tg_partPhysics"]
  if v ~= nil and v ~= "" then state.partPhysics = (v == "true") end
end

local function savePartPhysicsPref()
  ac.storage["tg_partPhysics"] = state.partPhysics and "true" or "false"
end

-- Sum the weight / grip contributions from every part that's currently in a
-- slot. parts.lua sets these per-variant under partOverrides[<id>].physics.
local function sumPartPhysics()
  local total = { weight = 0, grip = 0 }
  if not state.partPhysics then return total end
  for typeId, partId in pairs(state.partSlot) do
    if partId then
      local ov = PART_OVERRIDES[partId]
      if ov and ov.physics then
        total.weight = total.weight + (ov.physics.weight or 0)
        total.grip   = total.grip   + (ov.physics.grip   or 0)
      end
    end
  end
  return total
end

-- Per-type user-saved camera (stored in car-local space). Survives across
-- sessions but is global (not per-car) — the offset is in body-relative
-- coordinates so it transfers reasonably between cars.
local function loadCamOverrides()
  local raw = ac.storage["tg_camOverrides"]
  if raw and raw ~= "" then
    local ok, parsed = pcall(JSON.parse, raw)
    if ok and type(parsed) == "table" then state.camOverrides = parsed end
  end
  state.camOverrides = state.camOverrides or {}
end

local function saveCamOverrides()
  ac.storage["tg_camOverrides"] = JSON.stringify(state.camOverrides or {})
end

--------------------------------------------------------------------------------
-- Helpers
--------------------------------------------------------------------------------
local function prettyName(s)
  return (s:gsub("[_%-]", " "):upper())
end

local function fileExists(path)
  local f = io.open(path, "r")
  if f then f:close(); return true end
  return false
end

-- Reads the player car's engine.ini + power.lut once and sticks the stock max
-- HP/Nm + a sampled curve into stockSpecs. Robust against weird mods — every
-- step is in pcall and the UI tolerates nils.
local function readStockSpecs()
  local car = ac.getCar(0)
  if car then stockSpecs.mass = car.mass; stockSpecs.rpmLimit = car.rpmLimiter end

  local lutName = "power.lut"
  local ok, engineIni = pcall(ac.INIConfig.carData, 0, "engine.ini")
  if ok and engineIni and engineIni.get then
    local pcall_ok, val = pcall(function() return engineIni:get("POWER", "LUT", "power.lut") end)
    if pcall_ok and type(val) == "string" and val ~= "" then lutName = val end
  end

  local lutOk, lut = pcall(ac.DataLUT11.carData, 0, lutName)
  if not (lutOk and lut) then return end
  stockSpecs.powerCurve = lut

  local bMin, bMax = lut:bounds()
  if not (bMin and bMax) then return end
  local rpmMin = math.max(0, bMin.x)
  local rpmMax = bMax.x > rpmMin and bMax.x or (stockSpecs.rpmLimit or 8000)

  local samples = 80
  local hpSamples = {}
  local maxT, maxTRpm, maxHp, maxHpRpm = 0, rpmMin, 0, rpmMin
  for i = 0, samples do
    local rpm = rpmMin + (rpmMax - rpmMin) * (i / samples)
    local nm  = lut:get(rpm) or 0
    if nm < 0 then nm = 0 end
    local hp = nm * rpm / 7124   -- standard SI→bhp conversion
    if nm > maxT  then maxT  = nm; maxTRpm  = rpm end
    if hp > maxHp then maxHp = hp; maxHpRpm = rpm end
    hpSamples[i + 1] = hp
  end
  stockSpecs.maxTorque    = maxT
  stockSpecs.maxTorqueRpm = maxTRpm
  stockSpecs.maxHp        = maxHp
  stockSpecs.maxHpRpm     = maxHpRpm

  -- Estimate stock top speed from gear ratios + tyre radius + RPM limit.
  -- v_kmh = (maxRpm / (gearRatio * finalRatio)) * 2π * radius * 60 / 1000
  local function tryEstimateTopSpeed()
    local rpmMax = stockSpecs.rpmLimit
    if not rpmMax or rpmMax < 1000 then return nil end

    local radius = 0.32
    local okT, tIni = pcall(ac.INIConfig.carData, 0, "tyres.ini")
    if okT and tIni and tIni.get then
      local r = nil
      pcall(function() r = tIni:get("FRONT", "RADIUS", nil) end)
      if type(r) ~= "number" or r < 0.1 then
        pcall(function() r = tIni:get("REAR", "RADIUS", nil) end)
      end
      if type(r) == "number" and r > 0.1 and r < 0.6 then radius = r end
    end

    local okD, dIni = pcall(ac.INIConfig.carData, 0, "drivetrain.ini")
    if not (okD and dIni and dIni.get) then return nil end
    local finalRatio = nil
    pcall(function() finalRatio = dIni:get("GEARS", "FINAL", nil) end)
    if type(finalRatio) ~= "number" or finalRatio <= 0 then return nil end

    local topGearRatio = nil
    for i = 1, 12 do
      local r = nil
      pcall(function() r = dIni:get("GEARS", "GEAR_" .. i, nil) end)
      if type(r) == "number" and r > 0 then
        if topGearRatio == nil or r < topGearRatio then topGearRatio = r end
      end
    end
    if not topGearRatio then return nil end

    local wheelRpm = rpmMax / (topGearRatio * finalRatio)
    local v_kmh    = wheelRpm * 2 * math.pi * radius * 60 / 1000
    if v_kmh > 50 and v_kmh < 600 then return v_kmh end
    return nil
  end
  stockSpecs.topSpeed = tryEstimateTopSpeed()
end

local function carRootRef()
  local r = ac.findNodes("carRoot:0")
  if r and r:size() > 0 then return r end
  return nil
end

--------------------------------------------------------------------------------
-- Catalog discovery (external KN5 parts + per-car skin folders).
--------------------------------------------------------------------------------

-- Filename patterns that are NEVER livery / wheel textures. These appear in
-- almost every AC car skin folder and are about driver/crew/plate/UI.
local SKIN_IGNORE_PATTERNS = {
  "^plate", "^ac_crew", "^preview", "^ui_", "^ui%.",
  "_crew", "_helmet", "_glove", "_suit", "_hans",
  "^driver", "^texture_", "^logo_",
}

local function isSkinUtilityFile(fname)
  local low = fname:lower()
  for _, pat in ipairs(SKIN_IGNORE_PATTERNS) do
    if low:match(pat) then return true end
  end
  return false
end

local function isWheelTexName(fname)
  local low = fname:lower()
  return low:find("rim") ~= nil or low:find("wheel") ~= nil
end

-- Scan every skin folder under skinsRoot, collect each .dds filename's
-- file-size across skins, and return two lists:
--   liveryFiles : files whose size varies between skins and that aren't
--                 wheel/utility files (these are the actual paint textures)
--   wheelFiles  : files whose name contains "rim" or "wheel" (varying or
--                 not — we still want to expose the slot for tinting)
-- Caches the result per carID so we don't re-scan on every catalog rebuild.
local discoverCache = {}
local function discoverSkinTextureSets(skinsRoot, carID, entries)
  if discoverCache[carID] then return discoverCache[carID] end

  local fileMap = {}  -- [lowercase_filename] = { canon, sizes = { sk1=sz, sk2=sz, ... } }
  for _, skin in ipairs(entries) do
    local dir = skinsRoot .. "/" .. skin
    if io.dirExists(dir) then
      local files = io.scanDir(dir, "*.dds") or {}
      local moreFiles = io.scanDir(dir, "*.DDS") or {}
      for _, fname in ipairs(moreFiles) do files[#files + 1] = fname end
      for _, fname in ipairs(files) do
        if not isSkinUtilityFile(fname) then
          local key = fname:lower()
          if not fileMap[key] then fileMap[key] = { canon = fname, sizes = {} } end
          fileMap[key].sizes[skin] = io.fileSize(dir .. "/" .. fname) or 0
        end
      end
    end
  end

  local liveryFiles, wheelFiles = {}, {}
  for _, data in pairs(fileMap) do
    local first, varies, count = nil, false, 0
    for _, sz in pairs(data.sizes) do
      count = count + 1
      if first == nil then first = sz
      elseif sz ~= first then varies = true end
    end
    if isWheelTexName(data.canon) then
      -- Always expose wheel slots so Custom Color works even when all rim
      -- textures are byte-identical.
      if count > 0 then wheelFiles[#wheelFiles + 1] = data.canon end
    elseif varies then
      liveryFiles[#liveryFiles + 1] = data.canon
    end
  end

  table.sort(liveryFiles)
  table.sort(wheelFiles)
  local result = { livery = liveryFiles, wheels = wheelFiles }
  discoverCache[carID] = result
  return result
end

local function discoverParts()
  for _, t in ipairs(PART_TYPES) do
    for i = #partsByType[t.id], 1, -1 do partsByType[t.id][i] = nil end
  end

  -- External KN5 parts: scan data/, filename prefix maps to type id.
  local dataDir = ac.getFolder(ac.FolderID.Root) .. "/apps/lua/TuningGarage/data"
  if io.dirExists and io.dirExists(dataDir) then
    local files = io.scanDir(dataDir, "*.kn5") or {}
    table.sort(files)
    for _, fname in ipairs(files) do
      local id = fname:gsub("%.[kK][nN]5$", "")
      local prefix = id:match("^([^_]+)") or id
      local t = typeById(prefix:lower())
      if t and t.kind ~= "skin" then
        table.insert(partsByType[t.id], {
          id         = id,
          name       = prettyName(id),
          kind       = "external",
          typeId     = t.id,
          file       = "data/" .. fname,
          attachNode = t.attachNode,
        })
      end
    end
  end

  -- Skin-driven parts: scan the car's skins/ folder. Texture filenames are
  -- discovered automatically per car — see discoverSkinTextureSets — so this
  -- works for any AC car regardless of naming convention (Skinbase.dds,
  -- metal_detail.dds, body.dds, …). For types with `dedupSkins` (wheels),
  -- byte-identical skins collapse into a single entry (one always kept).
  local carID = ac.getCarID(0)
  if carID and carID ~= "" then
    local skinsRoot = ac.getFolder(ac.FolderID.ContentCars) .. "/" .. carID .. "/skins"
    if io.dirExists and io.dirExists(skinsRoot) then
      local entries = io.scanDir(skinsRoot, "*") or {}
      table.sort(entries)

      local texSets = discoverSkinTextureSets(skinsRoot, carID, entries)

      for _, t in ipairs(PART_TYPES) do
        if t.kind == "skin" then
          local effectiveTextures
          if t.skinTextureMode == "livery" then
            effectiveTextures = texSets.livery
          elseif t.skinTextureMode == "wheels" then
            effectiveTextures = texSets.wheels
          else
            effectiveTextures = t.textures or {}
          end

          if #effectiveTextures > 0 then
            local candidates = {}
            for _, name in ipairs(entries) do
              local skinDir = skinsRoot .. "/" .. name
              if io.dirExists(skinDir) then
                local sig = {}
                local hasOne = false
                for _, texName in ipairs(effectiveTextures) do
                  local p = skinDir .. "/" .. texName
                  if fileExists(p) then
                    hasOne = true
                    sig[#sig + 1] = texName .. ":" .. tostring(io.fileSize(p) or -1)
                  else
                    sig[#sig + 1] = texName .. ":missing"
                  end
                end
                if hasOne then
                  candidates[#candidates + 1] = {
                    name = name, dir = skinDir, sig = table.concat(sig, "|"),
                  }
                end
              end
            end

            local toAdd
            if t.dedupSkins then
              local seen, reps = {}, {}
              for _, c in ipairs(candidates) do
                if not seen[c.sig] then
                  seen[c.sig] = true
                  reps[#reps + 1] = c
                end
              end
              toAdd = reps
            else
              toAdd = candidates
            end

            for _, c in ipairs(toAdd) do
              table.insert(partsByType[t.id], {
                id         = t.id .. "_" .. c.name,
                name       = prettyName(c.name),
                kind       = "skin",
                typeId     = t.id,
                skinFolder = c.dir,
                textures   = effectiveTextures,
              })
            end
          end
        end
      end
    end
  end
end

local function rebuildCatalog()
  discoverParts()
  if state.typeIdx < 1 or state.typeIdx > #PART_TYPES then state.typeIdx = 1 end
end

--------------------------------------------------------------------------------
-- Visibility & positioning
--   refreshTypeVisibility(typeId): for all loaded parts of this type, show the
--     one in the slot (if any), hide the rest.
--   hideAllLoaded(): used by RESET to detach everything visually.
--------------------------------------------------------------------------------
local function refreshTypeVisibility(typeId)
  local activeId  = state.partSlot[typeId]
  local composite = state.compositeTypes and state.compositeTypes[typeId]
  for partId, ref in pairs(loaded) do
    local p = findPartDef(partId)
    if p and p.typeId == typeId then
      pcall(function() ref:setVisible(not composite and partId == activeId) end)
    end
  end
end

local function refreshAllVisibility()
  for _, t in ipairs(PART_TYPES) do refreshTypeVisibility(t.id) end
end

-- Tuner-app part type id → PC-editor carparts category. Only KN5-part types
-- map; skin types (wheels/livery) have no stackable composite.
local TYPE_TO_CAT = {
  spoiler = "spoiler", bumper = "rear", side = "side",
  front   = "front",   body   = "body",
}
-- Reverse of TYPE_TO_CAT (PC-editor category → tuner-app type id), for mapping
-- a downloaded composite's category back onto the System A part state.
local CAT_TO_TYPE = {
  spoiler = "spoiler", rear = "bumper", side = "side",
  front   = "front",   body = "body",
}

-- Push the active part+preset of `typeId` to the car as a PC-editor composite.
-- If a saved composite exists for it, the addon spawns it on the car and we
-- hide the single-part stand-in (composite IS the part). If not, the plain
-- single part shows. Cross-car: composites are global, keyed by category/slot.
-- Full car-mount transform for a type's active part: body mount + POSITION
-- slider delta, the type's default yaw, plus the tuner-slider group transform
-- (uniform scale, longitudinal scale, forward/back tilt). Read straight from
-- state so it works this early in the file. Used for both the composite spawn
-- and the lightweight slider reposition, so a custom part's sliders behave
-- exactly like a normal part's.
local function computeCarBase(typeId)
  local partId = state.partSlot[typeId]
  local part   = partId and findPartDef(partId)
  local base   = part and defaultOffsetFor(part) or vec3(0, 0, 0)
  local d      = state.typeOffsets[typeId]
  local bx = base.x + (d and d.x or 0)
  local by = base.y + (d and d.y or 0)
  local bz = base.z + (d and d.z or 0)
  local rot, yawDeg = part and defaultRotationFor(part), 0
  if rot and rot.angle and rot.axis and rot.axis.y and rot.axis.y ~= 0 then
    yawDeg = math.deg(rot.angle) * (rot.axis.y > 0 and 1 or -1)
  end
  local t      = typeById(typeId)
  local uScale = ((t and t.defaultScale) or 1.0) * (state.typeScales[typeId] or 1.0)
  local longS  = state.typeLongScale[typeId] or 1.0
  local tilt   = state.typeTilt[typeId] or 0.0
  return bx, by, bz, yawDeg, uScale, longS, tilt
end

local function syncCarPartComposite(typeId)
  local cat = TYPE_TO_CAT[typeId]
  if not (cat and garageAddon and garageAddon.applyPartToCar) then return end
  local active = false
  if state.partSlot[typeId] then
    local preset = state.typePreset[typeId] or 1
    local bx, by, bz, yawDeg, uS, lS, tD = computeCarBase(typeId)
    active = garageAddon.applyPartToCar(cat, state.partSlot[typeId], preset,
               bx, by, bz, yawDeg, uS, lS, tD) and true or false
  elseif garageAddon.clearCarPartsFor then
    garageAddon.clearCarPartsFor(cat)
  end
  state.compositeTypes[typeId] = active or nil
  refreshTypeVisibility(typeId)
end

-- Re-apply every type's composite — used on preset load / car init / download
-- so attached edited parts show without the user having to re-pick them.
local function applyAllComposites()
  for _, t in ipairs(PART_TYPES) do
    if TYPE_TO_CAT[t.id] then syncCarPartComposite(t.id) end
  end
end

local function hideAllLoaded()
  for _, ref in pairs(loaded) do
    pcall(function() ref:setVisible(false) end)
  end
end

-- All offsets and scales are stored per type — every variant in a category
-- shares the same placement, so cycling SPOILER A/B/C keeps the same position.
local function offsetForType(typeId)
  local o = state.typeOffsets[typeId]
  if o then return o end
  local fresh = vec3(0, 0, 0)
  state.typeOffsets[typeId] = fresh
  return fresh
end

local function scaleForType(typeId)
  return state.typeScales[typeId] or 1.0
end

local function longScaleForType(typeId)
  return state.typeLongScale[typeId] or 1.0
end

local function tiltForType(typeId)
  return state.typeTilt[typeId] or 0.0
end

-- Effective scale for a part = type.defaultScale × user-slider delta. The
-- slider is the multiplier (1.0 = identity), the type default does the heavy
-- lifting (e.g. body kit at 0.855 because the source KN5s are oversized).
local function effectiveScaleFor(part)
  local t = typeById(part and part.typeId)
  local base = (t and t.defaultScale) or 1.0
  local mult = scaleForType(part.typeId)
  return base * mult
end

-- Row-vector composition (left factor applied first): uniform scale → part
-- yaw → longitudinal scale (car Z) → pitch tilt (car X) → translation. The
-- longitudinal scale and tilt sit AFTER the part yaw, so they act in car
-- space — "length" and "tilt" stay aligned with the car no matter how the
-- part's own KN5 is oriented. At longScale=1 / tilt=0 this is identical to a
-- plain rotation+uniform-scale+position.
local function buildPartLocalMatrix(part, delta, uniScale, longScale, tiltRad)
  local m = mat4x4.scaling(vec3(uniScale, uniScale, uniScale))
  local rot = defaultRotationFor(part)
  if rot and rot.axis and rot.angle then
    m = m:mul(mat4x4.rotation(rot.angle, rot.axis))
  end
  if longScale and longScale ~= 1.0 then
    m = m:mul(mat4x4.scaling(vec3(1, 1, longScale)))
  end
  if tiltRad and tiltRad ~= 0 then
    m = m:mul(mat4x4.rotation(tiltRad, vec3(1, 0, 0)))
  end
  return m:mul(mat4x4.translation(defaultOffsetFor(part) + delta))
end

local function applyTransformToPart(part)
  if not part or part.kind == "skin" then return end
  local ref = loaded[part.id]; if not ref then return end
  local m = buildPartLocalMatrix(part, offsetForType(part.typeId),
    effectiveScaleFor(part), longScaleForType(part.typeId),
    math.rad(tiltForType(part.typeId)))
  pcall(function()
    local t = ref:getTransformationRaw()
    if t then t:set(m) end
  end)
end

-- Push the material adjustments from parts.lua onto every material defined
-- there that exists on this scene reference.
local function applyMaterialsToPart(part)
  local ref = loaded[part.id]; if not ref then return end
  for matName, props in pairs(MATERIAL_DEFS) do
    local meshes = ref:findMeshes('material:' .. matName)
    if meshes and meshes:size() > 0 then
      for key, value in pairs(props) do
        pcall(function() meshes:setMaterialProperty(key, value) end)
      end
    end
  end
end

-- Forward declared; defined just before the UI section.
local applyLights
-- Forward declared so partCamFor (in the share/upload block, ~1000 lines
-- before the actual definition) can call into the part-cam focus logic.
local computeFocusTarget
-- Moved up from its original spot near script.update so perfDiffForUpload
-- can read it as an upvalue. Assigned every frame in script.update; reset
-- here to a zero-bonus table so an upload before the first physics frame
-- still produces a sane weightTotal.
local lastPartPhysics = { weight = 0, grip = 0 }
-- Declared up here so the perf tab UI and the share/upload block (both
-- defined well before the physics / camera sections) read these locals as
-- upvalues instead of nil globals.
local lastBoostForce = 0    -- N, last force passed to addForce (for UI readout)
local lastBoostDir   = nil  -- vec3, last forward direction used (for UI readout)
local appliedPerf    = { weight = nil, grip = nil, aero = nil }
local SHOWROOM_FOV   = 35   -- shared by part-shot grabs and camera auto-focus
-- Forward declared so downloadPreset / applySnapshotToSelf (in the share/upload
-- block) can call them ~700-1700 lines before the actual definitions near the
-- preset UI. Without this, applySnapshotToSelf's autoSave() call resolved to a
-- nil global and threw (swallowed by the download pcall) → downloaded presets
-- were never cached, so they emptied on the next preset switch.
local addPreset
local autoSave

-- Custom-colour state accessor. Color stored as {r,g,b} so it round-trips
-- through JSON (rgb userdata does not).
local function customColorFor(typeId)
  local cc = state.customColor[typeId]
  if not cc then
    cc = { enabled = false, color = { r = 1.0, g = 1.0, b = 1.0 } }
    state.customColor[typeId] = cc
  end
  return cc
end

-- Register a texture override for both extension cases (.DDS / .dds) — KN5
-- material references and on-disk filenames don't always agree on case.
local function addSkinOverride(map, texName, fullPath)
  map[texName] = fullPath
  local nameOnly, ext = texName:match("^(.-)%.([^.]+)$")
  if nameOnly and ext then
    map[nameOnly .. "." .. ext:lower()] = fullPath
    map[nameOnly .. "." .. ext:upper()] = fullPath
  end
end

-- Common AC car body / wheel shaders. Used as broad findMeshes queries when
-- we need to enumerate paint-bearing meshes without knowing material names.
local BODY_SHADER_QUERIES = {
  "shader:ksPerPixel",
  "shader:ksPerPixelMultiMap",
  "shader:ksPerPixelMultiMap_AT",
  "shader:ksPerPixelMultiMap_NMDetail",
  "shader:ksPerPixelMultiLayer",
  "shader:ksPerPixelReflection",
  "shader:ksPerPixelNM",
  "shader:ksPerPixelAT",
  "shader:ksPerPixelAT_NS",
  "shader:ksMultilayer",
  "shader:nePerPixelMultiMap",
  "shader:smCarPaint",
}

-- Scan every car-body-shader mesh, find ones whose txDiffuse basename
-- matches one of the type's skin texture filenames, and return the unique
-- material names of those meshes.
local function autoDetectTintMaterials(carRoot, t)
  local wanted = {}
  for _, texName in ipairs(t.textures or {}) do
    wanted[texName:lower()] = true
  end
  local seen, found = {}, {}
  for _, q in ipairs(BODY_SHADER_QUERIES) do
    pcall(function()
      local meshes = carRoot:findMeshes(q)
      local sz = (meshes and meshes:size()) or 0
      for i = 1, sz do
        local fn = meshes:getTextureSlotFilename(i, "txDiffuse") or ""
        local afterColons = fn:match("::(.+)$")
        local afterSlash  = fn:match("([^/\\]+)$") or fn
        local base = (afterColons or afterSlash):lower()
        if wanted[base] then
          local m = meshes:materialName(i)
          if m and not seen[m] then
            seen[m] = true
            found[#found + 1] = m
          end
        end
      end
    end)
  end
  return found
end

-- Resolve which KN5 materials to tint for a skin-driven type. Tries each
-- name from `tintMaterials` against the scene; falls back to scanning
-- car-body shaders for matching textures when no explicit name hits.
local resolvedMatCache = {}
local function resolveTintMaterials(carRoot, t)
  local carID  = ac.getCarID(0) or ""
  local cacheK = carID .. ":" .. t.id
  if resolvedMatCache[cacheK] then return resolvedMatCache[cacheK] end

  local found = {}
  for _, name in ipairs(t.tintMaterials or {}) do
    pcall(function()
      local meshes = carRoot:findMeshes("material:" .. name)
      if meshes and meshes:size() > 0 then found[#found + 1] = name end
    end)
  end
  if #found == 0 then
    found = autoDetectTintMaterials(carRoot, t)
  end
  resolvedMatCache[cacheK] = found
  return found
end

-- Push every active skin slot through applySkin, then apply the custom
-- colour tint (or restore the skin texture if tinting was disabled).
-- setMaterialTexture(rgbm) bypasses the skin pipeline, so we have to
-- explicitly restore the skin file path on disable — resetSkin doesn't
-- undo rgbm bindings.
local function rebuildAllSkinOverrides()
  local carRoot = ac.findNodes("carRoot:0")
  if not carRoot or carRoot:size() == 0 then return end
  pcall(function() carRoot:resetSkin() end)

  local overrides = {}
  for _, t in ipairs(PART_TYPES) do
    if t.kind == "skin" then
      local partId = state.partSlot[t.id]
      if partId then
        for _, p in ipairs(partsByType[t.id] or {}) do
          if p.id == partId and p.skinFolder and p.textures then
            for _, texName in ipairs(p.textures) do
              local fullPath = p.skinFolder .. "/" .. texName
              if fileExists(fullPath) then
                addSkinOverride(overrides, texName, fullPath)
              end
            end
            break
          end
        end
      end
    end
  end
  if next(overrides) then
    pcall(function() carRoot:applySkin(overrides) end)
  end

  for _, t in ipairs(PART_TYPES) do
    if t.kind == "skin" then
      local cc = state.customColor and state.customColor[t.id]
      local partId = state.partSlot[t.id]
      local restorePath
      if partId then
        for _, p in ipairs(partsByType[t.id] or {}) do
          if p.id == partId and p.skinFolder and p.textures then
            for _, texName in ipairs(p.textures) do
              local full = p.skinFolder .. "/" .. texName
              if fileExists(full) then restorePath = full; break end
            end
            break
          end
        end
      end

      local mats = resolveTintMaterials(carRoot, t)
      if cc and cc.enabled and cc.color then
        local rgbmCol = rgbm(cc.color.r, cc.color.g, cc.color.b, 1)
        for _, matName in ipairs(mats) do
          local meshes = carRoot:findMeshes("material:" .. matName)
          if meshes and meshes:size() > 0 then
            pcall(function() meshes:setMaterialTexture("txDiffuse", rgbmCol) end)
          end
        end
      elseif restorePath then
        for _, matName in ipairs(mats) do
          local meshes = carRoot:findMeshes("material:" .. matName)
          if meshes and meshes:size() > 0 then
            pcall(function() meshes:setMaterialTexture("txDiffuse", restorePath) end)
          end
        end
      end
    end
  end
end

-- Paid parts (non-_a/_b/_c suffix) were authored with a finer UV layout
-- by mistake — their textures read way too small / fine on the car. Fix
-- per-part-instance with a UV + normal-UV multiplier. ensureUniqueMaterials
-- first so the override is scoped to THIS load and doesn't bleed into
-- the free A/B/C parts that share the same material file.
local function applyPaidPartTextureFix(ref, partId)
  if type(partId) ~= "string" then return end
  local letter = partId:match("_([a-z])[%w_]*$")
  if not letter or letter == "a" or letter == "b" or letter == "c" then return end
  pcall(function() ref:ensureUniqueMaterials() end)
  pcall(function() ref:setMaterialProperty("uvMultiplier",       0.233) end)
  pcall(function() ref:setMaterialProperty("normalUVMultiplier", 0.233) end)
end

local function loadPart(part, onLoaded)
  if not part then return end
  -- Skin parts don't have a KN5 — they're handled by rebuildAllSkinOverrides.
  if part.kind == "skin" then
    if onLoaded then onLoaded() end
    return
  end
  if loaded[part.id] then
    if onLoaded then onLoaded() end
    return
  end
  if pendingLoad[part.id] then return end

  local root = carRootRef(); if not root then return end
  local body = root:findNodes(part.attachNode or "BODYTR")
  if not body or body:size() == 0 then
    ac.warn("TuningGarage: attach node not found: " .. tostring(part.attachNode))
    return
  end

  pendingLoad[part.id] = true
  body:loadKN5Async(part.file, function(err, sceneRef)
    pendingLoad[part.id] = nil
    if err or not sceneRef then
      ac.warn("TuningGarage: load failed: " .. tostring(part.file) .. " — " .. tostring(err))
      return
    end
    loaded[part.id] = sceneRef
    applyTransformToPart(part)        -- rotation + scale + position
    applyMaterialsToPart(part)        -- carbon look etc.
    applyPaidPartTextureFix(sceneRef, part.id)
    refreshTypeVisibility(part.typeId)
    if onLoaded then onLoaded() end
  end)
end

local function loadAllSlotted()
  for typeId, partId in pairs(state.partSlot) do
    if partId then
      local p = findPartDef(partId)
      if p then loadPart(p) end
    end
  end
end

--------------------------------------------------------------------------------
-- Multiplayer: capture our own state, and apply someone else's onto their car.
--   makeSnapshot()         → table the online module serialises
--   applyRemoteSnapshot()  → load/move/skin parts on carIdx >= 1
-- The remote pipeline is intentionally parallel to the own-car one (different
-- carRoot, separate ref caches) instead of refactoring the whole file.
--------------------------------------------------------------------------------
local function makeSnapshot()
  -- Gather active carparts composites (per category) so other players see the
  -- edited/combined parts, not just the single stock part.
  local composites = {}
  if garageAddon and garageAddon.getComposite then
    for typeId, on in pairs(state.compositeTypes) do
      local cat = TYPE_TO_CAT[typeId]
      local partId = state.partSlot[typeId]
      if on and cat and partId then
        local comp = garageAddon.getComposite(cat, partId, state.typePreset[typeId] or 1)
        if comp then composites[cat] = comp end
      end
    end
  end
  return {
    partSlot      = state.partSlot,
    typeOffsets   = state.typeOffsets,
    typeScales    = state.typeScales,
    typeLongScale = state.typeLongScale,
    typeTilt      = state.typeTilt,
    customColor   = state.customColor,
    composites    = composites,
  }
end

--------------------------------------------------------------------------------
-- Website integration (tuning-garage.club).
--   * Upload: POST snapshot + api_key → opens returned URL in browser.
--   * Download: GET /api/build/<id> → applies snapshot to own car.
--------------------------------------------------------------------------------
local TG_API_BASE   = "https://tuning-garage.club"
local SK_TG_API_KEY = "tg_api_key"
-- Single-click upload flow with auto-screenshot:
--   "idle"        → default. Button: "UPLOAD PRESET". Click triggers the
--                   full sequence in one go.
--   "framing"     → camera just switched to F5 orbit, waiting for the view
--                   to settle so the screenshot doesn't catch the transition
--                   frame. Button: "FRAMING SHOT…". Tiny window (~0.6s).
--   "shooting"    → ac.makeScreenshot in flight. Button: "SHOOTING…".
--   "uploading"   → POSTing snapshot + image. Button: "UPLOADING…".
-- After the sequence completes (success or fail) → back to "idle".
local share = {
  downloadBusy = false,
  apiKey       = ac.storage[SK_TG_API_KEY] or "",
  state        = "idle",
  shotPath     = nil,                   -- absolute path of the auto-shot
  shotDelay    = 0,                     -- settle countdown after cam switch
  prevCam      = nil,                   -- camera mode to restore after shot
  suppressCam  = false,                 -- read by the camera handler to
                                        -- halt our cam.ref grab while the
                                        -- auto-shot is in flight (so F5
                                        -- orbit doesn't fight tuner cam).
  postCallback = nil,                   -- which POST helper to call after
                                        -- all shots are taken — set per
                                        -- upload kind (postUploadWithImage
                                        -- for preset/custom_part, post-
                                        -- GarageUpload for garage).
}
local SHOT_SETTLE_SECONDS = 0.6         -- F5-orbit settle window before F8
local SCREENSHOT_DIR = ac.getFolder(ac.FolderID.Screenshots) or ""

-- carShots are folded into the addon's exportState (single source of dev
-- re-bake text — exported_state.txt). The TG.lua side doesn't own a
-- parallel dump file; capture triggers the addon's exportState via the
-- garageAddon bridge so the values appear alongside every other camera
-- in the standard re-bake workflow.
local function dumpCarShots()
  if not garageAddon then return end
  -- Push our state.carShots to the addon so its exportState can include
  -- them in exported_state.txt. Single source of dev re-bake text.
  if garageAddon.setCarShotsForExport then
    pcall(function() garageAddon.setCarShotsForExport(state.carShots) end)
  end
  if garageAddon.refreshExportedState then
    pcall(garageAddon.refreshExportedState)
  end
end

-- Persist state.carShots[] to ac.storage as a single JSON blob so the
-- poses survive AC reloads. Cheaper than per-slot keys; the blob is
-- small (max 6 × {pos,look} = ~250 chars).
local function saveCarShotsToStorage()
  pcall(function()
    local arr = {}
    for i = 1, 6 do
      local s = state.carShots[i]
      if s and s.pos and s.look then
        arr[i] = {
          pos  = { x = s.pos.x,  y = s.pos.y,  z = s.pos.z  },
          look = { x = s.look.x, y = s.look.y, z = s.look.z },
        }
      else
        arr[i] = false  -- explicit "empty slot" (Lua arrays can't store nil)
      end
    end
    ac.storage["tg_carshots"] = JSON.stringify(arr)
  end)
end

-- Restore state.carShots from ac.storage on module load. Falls back to the
-- inline defaults in the state init when storage is empty / malformed.
local function loadCarShotsFromStorage()
  pcall(function()
    local raw = ac.storage["tg_carshots"]
    if not raw or raw == "" then return end
    local ok, arr = pcall(JSON.parse, raw)
    if not ok or type(arr) ~= "table" then return end
    for i = 1, 6 do
      local s = arr[i]
      if type(s) == "table" and s.pos and s.look then
        state.carShots[i] = {
          pos  = vec3(s.pos.x or 0,  s.pos.y or 0,  s.pos.z or 0),
          look = vec3(s.look.x or 0, s.look.y or 0, s.look.z or 0),
        }
      end
    end
  end)
end
-- Eager load — runs once at module load, before the first upload.
loadCarShotsFromStorage()

-- Capture current sim camera as car-local pose into state.carShots[slot].
-- Returns true on success. Used by the SET CAR PHOTO N buttons.
local function captureCarShot(slot)
  if type(slot) ~= "number" or slot < 1 or slot > 6 then return false end
  local sim = ac.getSim()
  local car = ac.getCar(0)
  if not sim or not sim.cameraPosition or not sim.cameraLook then return false end
  if not car or not car.bodyTransform then return false end
  local invBody = car.bodyTransform:inverse()
  state.carShots[slot] = {
    pos  = invBody:transformPoint(vec3(sim.cameraPosition.x,
                                       sim.cameraPosition.y,
                                       sim.cameraPosition.z)),
    look = invBody:transformVector(vec3(sim.cameraLook.x,
                                        sim.cameraLook.y,
                                        sim.cameraLook.z)),
  }
  dumpCarShots()              -- dev convenience: dump TXT for re-bake
  saveCarShotsToStorage()     -- USER persistence: survives reload
  return true
end

-- Returns the world pose of state.carShots[slot] given the current car
-- body transform, or nil if the slot is empty / no car.
local function carShotWorld(slot)
  local s = state.carShots[slot]
  if not s then return nil end
  local car = ac.getCar(0)
  if not car or not car.bodyTransform then return nil end
  local pos  = car.bodyTransform:transformPoint(s.pos)
  local look = car.bodyTransform:transformVector(s.look)
  return pos, look
end

-- Returns the perf table to upload — ONLY fields the user changed from the
-- module-level PERF_DEFAULT. Returns nil if nothing was changed (so the
-- snapshot omits the "perf" section entirely → "stock perf" on website).
local function perfDiffForUpload()
  local out, any = {}, false
  if state.perf.accel and state.perf.accel ~= PERF_DEFAULT.accel then
    out.accel = state.perf.accel; any = true
  end
  if state.perf.weight and state.perf.weight ~= PERF_DEFAULT.weight then
    out.weight = state.perf.weight; any = true
  end
  if state.perf.grip and state.perf.grip ~= PERF_DEFAULT.grip then
    out.grip = state.perf.grip; any = true
  end
  -- topSpeed has a per-car floor (= estimated stock); the slider gets
  -- clamped to it on load. Treat "at floor" as untuned. Include only if
  -- the user pushed it above the floor.
  local tsFloor = stockSpecs.topSpeed
                  and math.ceil(stockSpecs.topSpeed / 10) * 10 or PERF_DEFAULT.topSpeed
  if state.perf.topSpeed and state.perf.topSpeed > tsFloor + 0.5 then
    out.topSpeed = state.perf.topSpeed; any = true
  end
  -- weightTotal = absolute kg the car runs at (stock mass + parts mass
  -- contribution + slider delta). Per-website request (handover §C-2):
  -- always included alongside the slider delta so the build page can
  -- show the real running weight instead of just the Δ. Including
  -- weightTotal also forces the perf section to be present — the
  -- website's "stock perf" badge logic checks the absence of the
  -- TUNED fields (accel / weight / grip / topSpeed), not the section
  -- itself.
  local stockMass    = tonumber(stockSpecs.mass) or 0
  local partWeight   = (lastPartPhysics and lastPartPhysics.weight) or 0
  local sliderWeight = state.perf.weight or 0
  if stockMass > 0 then
    out.weightTotal = math.floor(stockMass + partWeight + sliderWeight + 0.5)
    any = true
  end
  return any and out or nil
end

-- True only when a type's active part is a genuine custom composite — the PC
-- editor combined TWO OR MORE parts into one piece. A single part (even moved
-- or scaled) is not custom, so removing the extras again drops the type back to
-- a normal part and it no longer uploads as custom_part.
-- state.compositeTypes is broader (true for any addon-spawned arrangement,
-- including a 1-part one) because it also drives single-part suppression — so
-- the upload classification must ask the composite itself, not that flag.
local function isCustomComposite(typeId)
  if not (state.compositeTypes[typeId] and garageAddon and garageAddon.getComposite) then
    return false
  end
  local cat = TYPE_TO_CAT[typeId]
  if not cat then return false end
  local ok, comp = pcall(garageAddon.getComposite, cat,
                         state.partSlot[typeId], state.typePreset[typeId] or 1)
  return (ok and comp and comp.custom == true) or false
end

-- Compose the upload payload. With soloType set, the payload is restricted to
-- that one custom part (kind=custom_part) for per-part uploads; otherwise it's
-- the full car build.
local function buildUploadPayload(soloType)
  local snap = makeSnapshot()
  local payload = {
    version   = 1,
    carID     = ac.getCarID(0) or "",
    createdAt = math.floor((ac.getSim() and ac.getSim().gameTime or 0) + 0)
                + os.time(),                       -- rough timestamp
    parts     = {},
    offsets   = {},
    scales    = {},
    longScale = {},
    tilt      = {},
    customColor = {},
  }
  for typeId, partId in pairs(snap.partSlot or {}) do
    if type(partId) == "string" then payload.parts[typeId] = partId end
  end
  -- vec3 in CSP/LuaJIT is FFI `cdata`, not `table`/`userdata` — drop the
  -- type filter and just try reading .x/.y/.z. Without this, all offsets
  -- were silently filtered out and never made it into the upload (visible
  -- on the website as "scales applied, positions all zero" on download).
  for typeId, v in pairs(snap.typeOffsets or {}) do
    if v ~= nil then
      local x = tonumber(v.x) or 0
      local y = tonumber(v.y) or 0
      local z = tonumber(v.z) or 0
      if x ~= 0 or y ~= 0 or z ~= 0 then
        payload.offsets[typeId] = { x = x, y = y, z = z }
      end
    end
  end
  for typeId, s in pairs(snap.typeScales or {}) do
    if type(s) == "number" and s ~= 1.0 then payload.scales[typeId] = s end
  end
  for typeId, s in pairs(snap.typeLongScale or {}) do
    if type(s) == "number" and s ~= 1.0 then payload.longScale[typeId] = s end
  end
  for typeId, a in pairs(snap.typeTilt or {}) do
    if type(a) == "number" and a ~= 0 then payload.tilt[typeId] = a end
  end
  for typeId, cc in pairs(snap.customColor or {}) do
    if type(cc) == "table" and cc.enabled and cc.color then
      payload.customColor[typeId] = {
        enabled = true,
        color   = { r = cc.color.r or 0, g = cc.color.g or 0, b = cc.color.b or 0 },
      }
    end
  end
  local perf = perfDiffForUpload()
  if perf then payload.perf = perf end
  -- Composite preset (multi-instance) from the PC carparts editor: when the
  -- user has saved a "Spoiler A" preset that actually contains spoiler_a +
  -- extras (b, c, d) with per-part offsets/yaw/scale, attach the full list
  -- here. The "primary slot" stays as the user's chosen anchor (so the
  -- website displays it as "Spoiler A") but the parts array carries every
  -- combined piece. nil when the user hasn't built a composite preset.
  if garageAddon and garageAddon.getCarPresetData then
    local ok, comp = pcall(garageAddon.getCarPresetData)
    if ok and comp then payload.composite = comp end
  end
  -- ALL attached custom composites (per category) so a build with several
  -- custom parts round-trips fully. `composite` (singular) stays for the solo
  -- custom-part upload + backward compat.
  payload.composites = snap.composites or {}
  -- Upload kind. "custom_part" = exactly ONE attached part and it's a custom
  -- (PC-edited) composite. Skins, colours and perf are car-wide and do NOT
  -- count as parts for this decision — only real KN5 parts do. Everything else
  -- uploads as a full "preset" build (F5 orbit main + per-custom secondaries).
  local nonSkinParts, customParts = 0, 0
  for _, t in ipairs(PART_TYPES) do
    if t.kind ~= "skin" and state.partSlot[t.id] then
      nonSkinParts = nonSkinParts + 1
      if isCustomComposite(t.id) then customParts = customParts + 1 end
    end
  end
  local isCustomPartOnly = (nonSkinParts == 1 and customParts == 1
                            and payload.composite and payload.composite.custom == true)
  payload.kind = isCustomPartOnly and "custom_part" or "preset"
  if soloType then
    local function only(tbl)
      local r = {}
      if tbl and tbl[soloType] ~= nil then r[soloType] = tbl[soloType] end
      return r
    end
    payload.parts     = only(payload.parts)
    payload.offsets   = only(payload.offsets)
    payload.scales    = only(payload.scales)
    payload.longScale = only(payload.longScale)
    payload.tilt      = only(payload.tilt)
    payload.customColor = {}
    payload.perf      = nil
    local cat = TYPE_TO_CAT[soloType]
    if cat and garageAddon and garageAddon.getComposite then
      payload.composite = garageAddon.getComposite(cat, state.partSlot[soloType],
                                                    state.typePreset[soloType] or 1)
    end
    payload.composites = (cat and payload.composite) and { [cat] = payload.composite } or {}
    payload.kind = "custom_part"
  end
  return payload
end

-- Forward declarations so the auto-shot helpers can reach the POST helper
-- declared further down. They're set later in the same chunk.
local postUploadWithImage, nextPartShot, startNextUploadJob

-- Generic delay+callback driver. Set share.shotDelay + share.afterDelay;
-- pollAutoShot ticks the delay and calls the callback when it hits zero.
-- Lets the multi-shot pipeline (main → part_1 → part_2 → upload) be a
-- chain of small functions instead of one giant state-machine switch.
local function pollAutoShot(dt)
  if not share.afterDelay then return end
  share.shotDelay = (share.shotDelay or 0) - (dt or 0.016)
  if share.shotDelay > 0 then return end
  share.shotDelay = 0
  local cb = share.afterDelay
  share.afterDelay = nil
  cb()
end

-- Compute the part-view camera (world pos+look) for an arbitrary type
-- by temporarily swapping state.typeIdx + masking the addon's PC-view
-- getter so computeFocusTarget falls through to the normal part-cam
-- path. Returns nil, nil if the type can't yield a camera (no car etc.).
local function partCamFor(typeId)
  local prevIdx = state.typeIdx
  for i, t in ipairs(PART_TYPES) do
    if t.id == typeId then state.typeIdx = i; break end
  end
  local savedPcGetter
  if garageAddon and garageAddon.computePcCameraTarget then
    savedPcGetter = garageAddon.computePcCameraTarget
    garageAddon.computePcCameraTarget = nil
  end
  local p, l
  pcall(function() p, l = computeFocusTarget() end)
  if savedPcGetter and garageAddon then
    garageAddon.computePcCameraTarget = savedPcGetter
  end
  state.typeIdx = prevIdx
  return p, l
end

-- Take the main F5-orbit screenshot. Called once at the start of the
-- upload flow; on completion, queues per-custom-part shots and either
-- proceeds to upload or fires the part shots.
local function shootMain()
  share.state = "shooting"
  local target = SCREENSHOT_DIR .. "\\tg_" .. tostring(os.time()) .. ".jpg"
  pcall(function()
    ac.makeScreenshot(target, ac.ScreenshotFormat.JPG, function(err)
      if err and err ~= "" then
        showToast("Screenshot failed: " .. tostring(err), COL.danger)
        -- Restore cam state before bailing
        if share.prevCam then
          pcall(function() ac.setCurrentCamera(share.prevCam) end)
          share.prevCam = nil
        end
        share.suppressCam = false
        share.state       = "idle"
        return
      end
      share.shotPath = target
      -- Build the snapshot NOW so we know which categories are custom
      -- (= need their own part shot). Cached on share for the POST step.
      share.snapshotPayload = buildUploadPayload()
      share.partQueue = {}
      share.partShots = {}
      -- Queue entries are typed objects so the same loop handles part-
      -- view shots (custom composites) and the dev-configured extra car
      -- shots from state.carShots[1..6]. The `key` field becomes the
      -- ?part= query value when posting the image.
      local comp = share.snapshotPayload.composite
      if comp and comp.custom == true and comp.category then
        share.partQueue[#share.partQueue + 1] =
          { kind = "part", key = comp.category, cat = comp.category }
      end
      -- Carshot queueing intentionally OFF. To re-enable:
      -- for i = 1, 6 do
      --   if state.carShots[i] and i ~= share.skipMainCarShot then
      --     share.partQueue[#share.partQueue + 1] =
      --       { kind = "carshot", key = "carshot_" .. i, slot = i }
      --   end
      -- end
      if #share.partQueue == 0 then
        -- Nothing custom — dispose any active grab, restore cam, head to POST.
        if share.shotGrab then
          pcall(function() share.shotGrab:dispose() end); share.shotGrab = nil
        end
        if share.prevCam then
          pcall(function() ac.setCurrentCamera(share.prevCam) end)
          share.prevCam = nil
        end
        share.suppressCam = false
        local cb = share.postCallback or postUploadWithImage
        if cb then cb() end
      else
        nextPartShot()
      end
    end)
  end)
end

-- Take ONE part shot for the head of share.partQueue. Recurses (via the
-- screenshot callback) until the queue is empty, then proceeds to the
-- upload step. Each shot grabs the camera directly at the part-view
-- pose, settles for SHOT_SETTLE_SECONDS*0.7, and disposes after the
-- shot lands so the next part can re-grab cleanly.
nextPartShot = function()
  if #share.partQueue == 0 then
    -- All part shots done — restore cam and dispatch to the POST helper
    -- registered by the upload kicker (preset/custom_part → image POST,
    -- garage → garage POST).
    if share.shotGrab then
      pcall(function() share.shotGrab:dispose() end); share.shotGrab = nil
    end
    if share.prevCam then
      pcall(function() ac.setCurrentCamera(share.prevCam) end)
      share.prevCam = nil
    end
    share.suppressCam = false
    local cb = share.postCallback or postUploadWithImage
    if cb then cb() end
    return
  end
  local entry = table.remove(share.partQueue, 1)
  local p, l
  if entry.kind == "part" then
    p, l = partCamFor(entry.cat)
  elseif entry.kind == "carshot" then
    p, l = carShotWorld(entry.slot)
  elseif entry.kind == "garageshot" then
    -- Pose precomputed in world coords at queue-build time (garage-local
    -- → world via the live garage transform).
    p, l = entry.pos, entry.look
  end
  if not p or not l then
    -- Couldn't resolve a pose (no car body, etc.) — skip silently.
    nextPartShot()
    return
  end
  -- Use share.shotGrab (the dedicated upload grab, invisible to the
  -- TG.lua cam handler) — same pattern as the garage shot fix; using
  -- cam.ref here gets fade-disposed by the handler before the screenshot
  -- lands.
  if share.shotGrab then
    pcall(function() share.shotGrab:dispose() end); share.shotGrab = nil
  end
  pcall(function()
    share.shotGrab = ac.grabCamera("TG_PartShot_" .. entry.key)
    if share.shotGrab then
      share.shotGrab.transform.position = p
      share.shotGrab.transform.look     = l:clone():normalize()
      share.shotGrab.transform.up       = vec3(0, 1, 0)
      share.shotGrab.fov                = SHOWROOM_FOV
      share.shotGrab.ownShare           = 1
    end
  end)
  share.state            = "framing"
  share.shotPendingCat   = entry.key
  share.shotDelay        = SHOT_SETTLE_SECONDS * 0.7
  share.afterDelay       = function()
    share.state = "shooting"
    local target = SCREENSHOT_DIR .. "\\tg_" .. tostring(os.time())
                   .. "_" .. entry.key .. ".jpg"
    pcall(function()
      ac.makeScreenshot(target, ac.ScreenshotFormat.JPG, function(err)
        if share.shotGrab then
          pcall(function() share.shotGrab:dispose() end); share.shotGrab = nil
        end
        if err and err ~= "" then
          showToast(entry.key .. " shot failed", COL.danger)
        else
          share.partShots[entry.key] = target
        end
        share.shotPendingCat = nil
        nextPartShot()
      end)
    end)
  end
end

-- Helper: derive MIME type for an image file path.
local function imageMimeFor(path)
  local ext = (path or ""):lower():match("%.(%w+)$") or "jpg"
  if ext == "png" then return "image/png" end
  if ext == "bmp" then return "image/bmp" end
  return "image/jpeg"
end

-- POST the snapshot then main image then each part image (one per
-- composite-custom category). Called once all screenshots are taken.
-- Sets state="uploading" for the duration; resets to "idle" on
-- completion (success or fail).
postUploadWithImage = function()
  share.state = "uploading"
  local payload = share.snapshotPayload or buildUploadPayload()
  local body    = JSON.stringify(payload)
  local url = TG_API_BASE .. "/api/upload?api_key=" .. share.apiKey
  -- Custom-part uploads use the single part-view shot AS the main preview
  -- (no F5 orbit was taken — see uploadPreset). Skip ?part secondaries in
  -- that case; the build itself IS the custom part.
  local mainShot, partShots
  if payload.kind == "custom_part" then
    local _, only = next(share.partShots or {})
    mainShot  = only
    partShots = {}
  else
    mainShot  = share.shotPath
    partShots = share.partShots or {}
  end
  local function reset()
    share.state           = "idle"
    share.shotPath        = nil
    share.partShots       = {}
    share.partQueue       = {}
    share.snapshotPayload = nil
  end
  pcall(function()
    web.post(url, { ["Content-Type"] = "application/json" }, body,
      function(err, resp)
        if err and err ~= "" then
          showToast("Upload failed: " .. tostring(err), COL.danger); reset(); return
        end
        local ok, data = pcall(JSON.parse, resp and resp.body or "")
        if not ok or type(data) ~= "table" then
          showToast("Upload: invalid response", COL.danger); reset(); return
        end
        if data.error then
          showToast("Upload: " .. tostring(data.message or data.error), COL.danger); reset(); return
        end
        local openUrl    = data.edit_url or data.url
        local mainImgUrl = data.image_upload_url
        local buildId    = data.id
        -- Build the part-image list (taken from share.partShots — captured
        -- pre-POST so it survives the reset() below).
        local partList = {}
        for cat, path in pairs(partShots) do
          partList[#partList + 1] = { cat = cat, path = path }
        end
        local idx = 0
        local function postNextPart()
          idx = idx + 1
          if idx > #partList then return end
          local item = partList[idx]
          local partUrl = TG_API_BASE .. "/api/build/" .. tostring(buildId)
                          .. "/image?api_key=" .. share.apiKey
                          .. "&part=" .. item.cat
          pcall(function()
            web.post(partUrl, { ["Content-Type"] = imageMimeFor(item.path) },
              { filename = item.path }, function(err3, _)
                if err3 and err3 ~= "" then
                  showToast("Part image " .. item.cat .. " failed", COL.danger)
                end
                postNextPart()  -- continues in the background
              end)
          end)
        end
        -- Open the browser as soon as the main image lands (don't keep
        -- the user waiting on the part-image chain
        -- before they can interact with the website). The part POSTs
        -- continue silently after openURL — toast errors but no longer
        -- gate the URL on them.
        local function openAndBackground()
          reset()
          if openUrl then
            showToast("Uploaded — opening preview", COL.primary)
            pcall(function() os.openURL(openUrl, false) end)
          else
            showToast("Uploaded (no URL returned)", COL.primary)
          end
          postNextPart()
          -- Chain to the next queued upload (multi custom-part → per-part
          -- uploads + a final build). No-op when the queue is empty.
          if startNextUploadJob then startNextUploadJob() end
        end
        if mainShot and mainImgUrl then
          pcall(function()
            web.post(mainImgUrl, { ["Content-Type"] = imageMimeFor(mainShot) },
              { filename = mainShot }, function(err2, _)
                if err2 and err2 ~= "" then
                  showToast("Main image upload failed: " .. tostring(err2), COL.danger)
                end
                openAndBackground()
              end)
          end)
        else
          openAndBackground()
        end
      end)
  end)
end

-- Kick off the single-click upload flow. Two modes depending on the
-- payload kind:
--   "preset"      → save cam, force-release any tuner grab, switch to F5
--                   orbit, settle, take main shot, then per-custom-part
--                   shots, then upload.
--   "custom_part" → skip F5 entirely (the part-view shot IS the preview
--                   image). Suppress + release the tuner grab, hand
--                   straight off to nextPartShot which positions the
--                   part cam, settles, and shoots. share.shotPath stays
--                   nil; the captured part shot is used as the main
--                   image in postUploadWithImage.
-- Runs ONE upload cycle for the head of share.uploadJobs. job.solo = a custom
-- part type id (custom_part upload) or nil (full build). Chains to the next job
-- after the POST completes (postUploadWithImage). A single-job list behaves
-- exactly like the old one-shot upload.
startNextUploadJob = function()
  if not share.uploadJobs or #share.uploadJobs == 0 then return end
  local job = table.remove(share.uploadJobs, 1)
  share.postCallback    = postUploadWithImage
  share.snapshotPayload = buildUploadPayload(job.solo)
  share.partShots       = {}
  share.shotPath        = nil
  share.prevCam     = ac.getSim() and ac.getSim().cameraMode or nil
  share.suppressCam = true
  if cam.ref then
    pcall(function() cam.ref:dispose() end)
    cam.ref      = nil
    cam.share    = 0
    cam.position = nil
    cam.look     = nil
  end
  if share.snapshotPayload.kind == "custom_part" then
    -- Single-part flow: queue the one composite category and go.
    local comp = share.snapshotPayload.composite
    local cat  = comp and comp.category
    share.partQueue = cat and { { kind = "part", key = cat, cat = cat } } or {}
    share.state     = "framing"
    nextPartShot()
  else
    -- Preset flow: standard F5 orbit as the main shot.
    -- NOTE: state.carShots[1..6] capture/persist still works (buttons +
    -- ac.storage), but the multi-cam upload pipeline is DISABLED.
    -- To re-enable later: pick the first
    -- non-nil state.carShots slot, grab cam at carShotWorld(slot),
    -- skip setCurrentCamera, and set share.skipMainCarShot so shootMain
    -- adds the remaining slots to the queue. See git history for the
    -- full pattern.
    pcall(function() ac.setCurrentCamera(ac.CameraMode.OnBoardFree) end)
    share.state           = "framing"
    share.shotDelay       = SHOT_SETTLE_SECONDS
    share.afterDelay      = shootMain
    share.skipMainCarShot = nil
  end
end

-- Kick off the upload(s). Multiple attached custom parts → one custom_part
-- upload per part PLUS a full build; exactly one custom part alone → just that
-- part; no custom parts → a full build. Jobs run sequentially, each opening its
-- own browser tab as it finishes.
local function uploadPreset()
  if share.state ~= "idle" then return end
  if share.apiKey == "" then
    showToast("Paste your API key in SHARE first", COL.danger)
    return
  end
  local customTypes, others = {}, 0
  for _, t in ipairs(PART_TYPES) do
    if t.kind ~= "skin" and state.partSlot[t.id] then
      if isCustomComposite(t.id) then customTypes[#customTypes + 1] = t.id
      else others = others + 1 end
    end
  end
  -- One custom_part upload per attached custom part. A full build upload is
  -- added ONLY when there are normal (non-custom) parts too — or when nothing
  -- custom is attached at all. Pure custom-part sets do NOT get an extra build.
  local jobs = {}
  for _, ty in ipairs(customTypes) do jobs[#jobs + 1] = { solo = ty } end
  if others > 0 or #jobs == 0 then
    jobs[#jobs + 1] = { solo = nil }
  end
  share.uploadJobs = jobs
  startNextUploadJob()
end

-- Applies a downloaded snapshot to the LOCAL player car (carIdx 0).
-- Mirrors applyRemoteSnapshot but writes into our own state + uses the
-- normal cyclePartSlot-style load path so the visual reflects it.
local function applySnapshotToSelf(snap)
  if not snap then return end
  -- Replace state tables wholesale so removed entries vanish too.
  state.partSlot    = {}
  state.typeOffsets = {}
  state.typeScales  = {}
  state.typeLongScale = {}
  state.typeTilt    = {}
  state.typePreset  = {}
  state.customColor = {}
  for k, v in pairs(snap.parts or snap.partSlot or {}) do
    if typeById(k) then state.partSlot[k] = v end
  end
  for k, v in pairs(snap.offsets or snap.typeOffsets or {}) do
    if type(v) == "table" then
      state.typeOffsets[k] = vec3(tonumber(v.x) or 0,
                                   tonumber(v.y) or 0,
                                   tonumber(v.z) or 0)
    end
  end
  for k, v in pairs(snap.scales or snap.typeScales or {}) do
    if type(v) == "number" then state.typeScales[k] = v end
  end
  for k, v in pairs(snap.longScale or snap.typeLongScale or {}) do
    if type(v) == "number" then state.typeLongScale[k] = v end
  end
  for k, v in pairs(snap.tilt or snap.typeTilt or {}) do
    if type(v) == "number" then state.typeTilt[k] = v end
  end
  for k, v in pairs(snap.customColor or {}) do
    if type(v) == "table" then state.customColor[k] = v end
  end
  if snap.perf then
    state.perf.topSpeed = snap.perf.topSpeed or state.perf.topSpeed
    state.perf.accel    = snap.perf.accel    or PERF_DEFAULT.accel
    state.perf.weight   = snap.perf.weight   or PERF_DEFAULT.weight
    state.perf.grip     = snap.perf.grip     or PERF_DEFAULT.grip
  end
  -- Composite multi-instance preset: hand it back to the addon, which
  -- writes it into ac.storage under the preset key and re-spawns the
  -- combined parts on the car.
  -- Composites: prefer the plural map (a build can carry several custom parts);
  -- fall back to the legacy single `composite`. Each is stored and wired into
  -- the System A part state (slot + per-type preset) so applyAllComposites
  -- below spawns it at its proper body mount + tuner transform, not the origin.
  if garageAddon and garageAddon.setCarPresetData then
    local compList = {}
    if type(snap.composites) == "table" and next(snap.composites) then
      for _, c in pairs(snap.composites) do compList[#compList + 1] = c end
    elseif snap.composite then
      compList[1] = snap.composite
    end
    for _, comp in ipairs(compList) do
      local ok, res = pcall(garageAddon.setCarPresetData, comp)
      if ok and type(res) == "table" and res.category then
        local typeId = CAT_TO_TYPE[res.category]
        if typeId then
          if res.primaryPartId then state.partSlot[typeId] = res.primaryPartId end
          state.typePreset[typeId] = res.presetIdx or 1
        end
      end
    end
  end
  -- A downloaded build is authoritative: any part it provides WITHOUT a
  -- composite must stay the plain single part, NOT inherit the user's locally
  -- saved composite at the same type. Mark those stock (preset 0 = no
  -- composite) so applyAllComposites doesn't pull a local composite in.
  for typeId in pairs(state.partSlot) do
    if state.typePreset[typeId] == nil then state.typePreset[typeId] = 0 end
  end
  -- Trigger part reload + skin rebuild on own car.
  for _, t in ipairs(PART_TYPES) do
    if t.kind == "skin" then
      -- skin rebuild handles both wheels and livery in one pass
    else
      local desired = state.partSlot[t.id]
      if desired then
        for _, p in ipairs(partsByType[t.id] or {}) do
          if p.id == desired then
            loadPart(p, function()
              applyTransformToPart(p)
              refreshTypeVisibility(t.id)
            end)
            break
          end
        end
      end
      refreshTypeVisibility(t.id)
    end
  end
  pcall(rebuildAllSkinOverrides)
  -- Cache the downloaded state into the preset FIRST — persistence must never
  -- depend on the visual composite spawn succeeding. (Previously applyAllComposites
  -- ran before autoSave un-guarded; if it threw, the preset was saved empty and
  -- the build vanished on a preset switch.)
  autoSave()
  pcall(applyAllComposites)   -- spawn any downloaded composite at its proper mount
end

-- Strip the website's ":v" suffix used to flag visual-only downloads
-- (handover §C-1). Returns (id, visualOnly:boolean). The website
-- copies "<id>:v" to clipboard when the user ticks the "Apply visual
-- tuning only" checkbox on the build page; the mod then fetches with
-- ?visual=1 so the server strips the perf section before returning.
-- For garage downloads the suffix is silently stripped (garage payloads
-- have no perf — ?visual=1 is a server-side no-op there).
local function parseDownloadId(raw)
  if raw:sub(-2) == ":v" then return raw:sub(1, -3), true end
  return raw, false
end

--------------------------------------------------------------------------------
-- GARAGE upload/download. Separate from the carparts preset pipeline:
--   * Payload is the garage's full state (skin + posters + interior
--     objects + optional shotCam), with kind="garage".
--   * Screenshot source: addon's getGarageShotCamWorld() if the user
--     captured one via the GARAGE tab's CAPTURE SHOT CAM button (=
--     F7 free-cam pose), otherwise fall back to F5 orbit like the
--     carparts flow.
--   * No per-part secondaries — the garage IS the build.
--------------------------------------------------------------------------------
local function postGarageUpload()
  share.state = "uploading"
  if not (garageAddon and garageAddon.getGarageUploadData) then
    showToast("Garage addon not loaded", COL.danger)
    share.state = "idle"
    return
  end
  local data = garageAddon.getGarageUploadData() or {}
  local payload = {
    version   = 1,
    carID     = ac.getCarID(0) or "",
    createdAt = os.time(),
    kind      = "garage",
    garage    = data,
  }
  local body    = JSON.stringify(payload)
  local url     = TG_API_BASE .. "/api/upload?api_key=" .. share.apiKey
  local mainShot = share.shotPath
  local function reset()
    share.state    = "idle"
    share.shotPath = nil
  end
  pcall(function()
    web.post(url, { ["Content-Type"] = "application/json" }, body,
      function(err, resp)
        if err and err ~= "" then
          showToast("Garage upload failed: " .. tostring(err), COL.danger); reset(); return
        end
        local ok, data2 = pcall(JSON.parse, resp and resp.body or "")
        if not ok or type(data2) ~= "table" then
          showToast("Garage upload: invalid response", COL.danger); reset(); return
        end
        if data2.error then
          showToast("Garage upload: " .. tostring(data2.message or data2.error), COL.danger); reset(); return
        end
        local openUrl    = data2.edit_url or data2.url
        local mainImgUrl = data2.image_upload_url
        local buildId    = data2.id
        local partList   = {}
        for key, path in pairs(share.partShots or {}) do
          partList[#partList + 1] = { key = key, path = path }
        end
        local idx = 0
        local function postNextPart()
          idx = idx + 1
          if idx > #partList then return end
          local item = partList[idx]
          local partUrl = TG_API_BASE .. "/api/build/" .. tostring(buildId)
                          .. "/image?api_key=" .. share.apiKey
                          .. "&part=" .. item.key
          pcall(function()
            web.post(partUrl, { ["Content-Type"] = imageMimeFor(item.path) },
              { filename = item.path }, function(err3, _)
                if err3 and err3 ~= "" then
                  showToast("Part image " .. item.key .. " failed", COL.danger)
                end
                postNextPart()  -- continues in the background
              end)
          end)
        end
        -- openURL right after the main image lands — same pattern as
        -- postUploadWithImage. The remaining part POSTs continue silently
        -- so the user isn't kept waiting on them before they can use the
        -- website.
        local function openAndBackground()
          reset()
          if openUrl then
            showToast("Garage uploaded — opening preview", COL.primary)
            pcall(function() os.openURL(openUrl, false) end)
          else
            showToast("Garage uploaded (no URL returned)", COL.primary)
          end
          postNextPart()
        end
        if mainShot and mainImgUrl then
          pcall(function()
            web.post(mainImgUrl, { ["Content-Type"] = imageMimeFor(mainShot) },
              { filename = mainShot }, function(err2, _)
                if err2 and err2 ~= "" then
                  showToast("Garage image upload failed: " .. tostring(err2), COL.danger)
                end
                openAndBackground()
              end)
          end)
        else
          openAndBackground()
        end
      end)
  end)
end

-- Take the garage screenshot (captured shotCam if set, else F5 orbit)
-- then call postGarageUpload. Mirrors uploadPreset's framing/shooting
-- phases but skips per-part shots.
local function shootGarageThenUpload()
  share.state = "shooting"
  local target = SCREENSHOT_DIR .. "\\tg_garage_" .. tostring(os.time()) .. ".jpg"
  pcall(function()
    ac.makeScreenshot(target, ac.ScreenshotFormat.JPG, function(err)
      -- Dispose the dedicated garage-shot grab so the next phase (if
      -- any additional garage cams are queued) gets a clean re-grab.
      if share.shotGrab then
        pcall(function() share.shotGrab:dispose() end)
        share.shotGrab = nil
      end
      if cam.ref then
        pcall(function() cam.ref:dispose() end); cam.ref = nil
      end
      if err and err ~= "" then
        if share.prevCam ~= nil then
          pcall(function() ac.setCurrentCamera(share.prevCam) end)
          share.prevCam = nil
        end
        share.suppressCam = false
        showToast("Garage screenshot failed: " .. tostring(err), COL.danger)
        share.state = "idle"
        return
      end
      share.shotPath = target
      share.partShots = {}
      share.partQueue = {}
      -- Additional garage-cam queueing intentionally OFF. To re-enable:
      -- call getGarageAdditionalCams() and
      -- push entries as { kind="garageshot", key="garageshot_N",
      -- pos=worldPos, look=worldLook } into share.partQueue.
      if #share.partQueue == 0 then
        -- No additional shots — restore cam and head to POST.
        if share.prevCam ~= nil then
          pcall(function() ac.setCurrentCamera(share.prevCam) end)
          share.prevCam = nil
        end
        share.suppressCam = false
        postGarageUpload()
      else
        -- nextPartShot will dispatch each garageshot entry then call
        -- share.postCallback (= postGarageUpload, set by uploadGaragePreset).
        nextPartShot()
      end
    end)
  end)
end

local function uploadGaragePreset()
  if share.state ~= "idle" then return end
  if share.apiKey == "" then
    showToast("Paste your API key in SHARE first", COL.danger)
    return
  end
  share.postCallback = postGarageUpload
  share.prevCam      = ac.getSim() and ac.getSim().cameraMode or nil
  share.suppressCam  = true
  if cam.ref then
    pcall(function() cam.ref:dispose() end)
    cam.ref      = nil
    cam.share    = 0
    cam.position = nil
    cam.look     = nil
  end
  -- Prefer the user-captured F7 pose if available, otherwise F5 orbit.
  local shotPos, shotLook
  if garageAddon and garageAddon.getGarageShotCamWorld then
    shotPos, shotLook = garageAddon.getGarageShotCamWorld()
  end
  if shotPos and shotLook then
    -- Custom pose: grab the cam under a SEPARATE handle (share.shotGrab,
    -- NOT cam.ref) so the TG.lua cam handler in draw3D_Transparent
    -- doesn't lerp our ownShare down to 0 and dispose us mid-screenshot.
    -- That was the bug — the captured pose held for ~1 frame, then the
    -- handler treated our grab as "fading out" because wantActive=false
    -- (suppressCam), and the shot landed on whatever cam took over after
    -- our grab vanished. The shotGrab variable is invisible to the
    -- handler; we dispose it manually in shootGarageThenUpload's
    -- callback.
    pcall(function()
      share.shotGrab = ac.grabCamera("TG_GarageShot")
      if share.shotGrab then
        share.shotGrab.transform.position = shotPos
        share.shotGrab.transform.look     = shotLook:clone():normalize()
        share.shotGrab.transform.up       = vec3(0, 1, 0)
        share.shotGrab.fov                = SHOWROOM_FOV
        share.shotGrab.ownShare           = 1
      end
    end)
  else
    -- Fallback: standard F5 orbit, same as carparts preset main shot.
    pcall(function() ac.setCurrentCamera(ac.CameraMode.OnBoardFree) end)
  end
  share.state      = "framing"
  share.shotDelay  = SHOT_SETTLE_SECONDS
  share.afterDelay = shootGarageThenUpload
end

local function downloadGaragePreset(idOrCode)
  if share.downloadBusy then return end
  local raw = (idOrCode or ""):match("^%s*(.-)%s*$")
  if raw == "" then return end
  if raw:sub(1, 1) == "{" then
    local ok, data = pcall(JSON.parse, raw)
    if not ok or type(data) ~= "table" then
      showToast("Not valid garage JSON", COL.danger); return
    end
    local g = data.garage or (data.snapshot and data.snapshot.garage) or data
    if garageAddon and garageAddon.acceptDownloadedGarage then
      garageAddon.acceptDownloadedGarage(g)
      showToast("Garage preset applied", COL.primary)
    end
    return
  end
  share.downloadBusy = true
  local id, visualOnly = parseDownloadId(raw)
  showToast("Fetching garage " .. id .. "…", COL.primary)
  local url = TG_API_BASE .. "/api/build/" .. id
  if visualOnly then url = url .. "?visual=1" end
  pcall(function()
    web.get(url, nil, function(err, resp)
      share.downloadBusy = false
      if err and err ~= "" then
        showToast("Fetch failed: " .. tostring(err), COL.danger); return
      end
      if resp and resp.status == 402 then
        showToast("Premium build — opening shop", COL.danger)
        pcall(function() os.openURL("https://tuning-garage.club/shop", false) end)
        return
      end
      local ok, data = pcall(JSON.parse, resp and resp.body or "")
      if not ok or type(data) ~= "table" then
        showToast("Invalid server response", COL.danger); return
      end
      if data.error then
        showToast("Download: " .. tostring(data.message or data.error), COL.danger); return
      end
      local snap = data.snapshot
      if not snap or not snap.garage then
        showToast("Build has no garage payload", COL.danger); return
      end
      if garageAddon and garageAddon.acceptDownloadedGarage then
        garageAddon.acceptDownloadedGarage(snap.garage)
        showToast("Garage build " .. id .. " applied", COL.primary)
      end
    end)
  end)
end

local function downloadPreset(idOrCode)
  if share.downloadBusy then return end
  local raw = (idOrCode or ""):match("^%s*(.-)%s*$")
  if raw == "" then return end
  -- Pasted full snapshot JSON?
  if raw:sub(1, 1) == "{" then
    local ok, data = pcall(JSON.parse, raw)
    if not ok or type(data) ~= "table" then
      showToast("Not valid snapshot JSON", COL.danger)
      return
    end
    local snap = data.snapshot or data
    if snap.carID and snap.carID ~= "" and snap.carID ~= ac.getCarID(0) then
      showToast("Build is for " .. snap.carID .. " — applying anyway", COL.danger)
    end
    addPreset()
    if state.presets[state.presetIdx] then
      state.presets[state.presetIdx].name = "Downloaded (pasted)"
    end
    applySnapshotToSelf(snap)
    showToast("Snapshot applied", COL.primary)
    return
  end
  -- Treat as build id — fetch from API. Honour the ":v" suffix by
  -- asking the server to drop the perf section before returning.
  share.downloadBusy = true
  local id, visualOnly = parseDownloadId(raw)
  showToast("Fetching build " .. id ..
            (visualOnly and " (visual only)" or "") .. "…", COL.primary)
  local url = TG_API_BASE .. "/api/build/" .. id
  if visualOnly then url = url .. "?visual=1" end
  pcall(function()
    web.get(url, nil, function(err, resp)
      share.downloadBusy = false
      if err and err ~= "" then
        showToast("Fetch failed: " .. tostring(err), COL.danger)
        return
      end
      -- R13: 402 premium_required → toast + open shop page in browser.
      -- The body may or may not be JSON; status code is the truth.
      if resp and resp.status == 402 then
        showToast("Premium build — opening shop", COL.danger)
        pcall(function() os.openURL("https://tuning-garage.club/shop", false) end)
        return
      end
      local respBody = resp and resp.body or ""
      local ok, data = pcall(JSON.parse, respBody)
      if not ok or type(data) ~= "table" then
        showToast("Invalid server response", COL.danger)
        return
      end
      if data.error then
        -- R14: prefer the human-readable `message` field, fall back to
        -- the machine code if the server didn't populate it.
        showToast("Download: " .. tostring(data.message or data.error), COL.danger)
        return
      end
      local snap = data.snapshot
      if not snap then
        showToast("No snapshot in response", COL.danger)
        return
      end
      if snap.carID and snap.carID ~= "" and snap.carID ~= ac.getCarID(0) then
        showToast("Build is for " .. snap.carID .. " — applying anyway", COL.danger)
      end
      -- Create a fresh preset slot for the download so the user's own
      -- presets (current selection at presetIdx) stay intact. The
      -- snapshot's state then flows into the new slot via autoSave.
      addPreset()
      if state.presets[state.presetIdx] then
        state.presets[state.presetIdx].name = "Downloaded " .. id
      end
      applySnapshotToSelf(snap)
      showToast("Build " .. id ..
                (visualOnly and " (visual only) applied" or " applied"),
                COL.primary)
    end)
  end)
end

local function saveApiKey()
  ac.storage[SK_TG_API_KEY] = share.apiKey or ""
end

local function applyRemotePartTransform(ref, part, snap)
  local t     = typeById(part.typeId)
  local base  = (t and t.defaultScale) or 1.0
  local mult  = (snap.typeScales    and snap.typeScales[part.typeId])    or 1.0
  local delta = (snap.typeOffsets   and snap.typeOffsets[part.typeId])   or vec3(0, 0, 0)
  local longS = (snap.typeLongScale and snap.typeLongScale[part.typeId]) or 1.0
  local tiltD = (snap.typeTilt      and snap.typeTilt[part.typeId])      or 0.0
  local m = buildPartLocalMatrix(part, delta, base * mult, longS, math.rad(tiltD))
  pcall(function()
    local t = ref:getTransformationRaw()
    if t then t:set(m) end
  end)
end

local function applyRemoteMaterials(ref)
  for matName, props in pairs(MATERIAL_DEFS) do
    local meshes = ref:findMeshes('material:' .. matName)
    if meshes and meshes:size() > 0 then
      for k, v in pairs(props) do
        pcall(function() meshes:setMaterialProperty(k, v) end)
      end
    end
  end
end

local function applyRemoteSnapshot(carIdx, snap)
  if not (carIdx and carIdx > 0 and snap) then return end
  remoteSnaps[carIdx] = snap

  local root = ac.findNodes("carRoot:" .. carIdx)
  if not root or root:size() == 0 then return end
  remoteLoaded[carIdx] = remoteLoaded[carIdx] or {}
  local cache = remoteLoaded[carIdx]

  -- External-part types: load the desired KN5, hide the rest in that category.
  -- DLC compatibility: if the remote sent a part id we don't have locally
  -- (they own a parts pack we don't), fall back to the alphabetically first
  -- local entry (e.g. "spoiler_a") so the remote car shows Default instead
  -- of nothing. Same applies in reverse: a remote who only has the base
  -- parts and sends "spoiler_a" works for everyone.
  -- Carparts composites by type for this snapshot — the composite replaces the
  -- single stock part for those types, exactly like locally.
  local compByType = {}
  for _, t in ipairs(PART_TYPES) do
    local cat = TYPE_TO_CAT[t.id]
    if cat and snap.composites and snap.composites[cat] then
      compByType[t.id] = snap.composites[cat]
    end
  end

  for _, t in ipairs(PART_TYPES) do
    if t.kind ~= "skin" then
      local desired = (not compByType[t.id]) and snap.partSlot and snap.partSlot[t.id] or nil
      local list    = partsByType[t.id] or {}
      if desired then
        local have = false
        for _, p in ipairs(list) do
          if p.id == desired then have = true; break end
        end
        if not have then
          desired = list[1] and list[1].id or nil  -- Default fallback
        end
      end
      for _, p in ipairs(list) do
        if p.id == desired then
          local existing = cache[p.id]
          if existing then
            pcall(function() existing:setVisible(true) end)
            applyRemotePartTransform(existing, p, snap)
          else
            local body = root:findNodes(p.attachNode or "BODYTR")
            if body and body:size() > 0 then
              body:loadKN5Async(p.file, function(err, sceneRef)
                if err or not sceneRef then return end
                cache[p.id] = sceneRef
                applyRemotePartTransform(sceneRef, p, snap)
                applyRemoteMaterials(sceneRef)
                applyPaidPartTextureFix(sceneRef, p.id)
              end)
            end
          end
        else
          if cache[p.id] then
            pcall(function() cache[p.id]:setVisible(false) end)
          end
        end
      end
    end
  end

  -- Spawn carparts composites on the remote body (the base mount comes from
  -- THIS client's parts.lua, so only the relative arrangement was sent).
  if snap.composites and garageAddon and garageAddon.spawnRemoteComposite then
    for _, t in ipairs(PART_TYPES) do
      local comp = compByType[t.id]
      if comp then
        local primaryPart
        for _, p in ipairs(partsByType[t.id] or {}) do
          if p.id == comp.primaryPartId then primaryPart = p break end
        end
        primaryPart = primaryPart or (partsByType[t.id] or {})[1]
        if primaryPart then
          -- Full mount = body offset + the SENDER's POSITION slider delta, plus
          -- their group transform (uniform/longitudinal scale, tilt) — so a
          -- remote custom part looks identical to what its owner sees.
          local mount  = defaultOffsetFor(primaryPart)
          local d      = snap.typeOffsets and snap.typeOffsets[t.id]
          local bx     = mount.x + (d and d.x or 0)
          local by     = mount.y + (d and d.y or 0)
          local bz     = mount.z + (d and d.z or 0)
          local rot    = defaultRotationFor(primaryPart)
          local yawDeg = 0
          if rot and rot.angle and rot.axis and rot.axis.y and rot.axis.y ~= 0 then
            yawDeg = math.deg(rot.angle) * (rot.axis.y > 0 and 1 or -1)
          end
          local uS = ((t.defaultScale) or 1.0)
                     * ((snap.typeScales and snap.typeScales[t.id]) or 1.0)
          local lS = (snap.typeLongScale and snap.typeLongScale[t.id]) or 1.0
          local tD = (snap.typeTilt and snap.typeTilt[t.id]) or 0.0
          pcall(function()
            garageAddon.spawnRemoteComposite(carIdx, TYPE_TO_CAT[t.id],
              comp.primaryPartId, comp.parts, bx, by, bz, yawDeg, uS, lS, tD)
          end)
        end
      end
    end
  end

  -- Skin-driven types: single applySkin pass on the car root, same path as
  -- rebuildAllSkinOverrides above.
  pcall(function() root:resetSkin() end)
  local overrides = {}
  for _, t in ipairs(PART_TYPES) do
    if t.kind == "skin" then
      local pid = snap.partSlot and snap.partSlot[t.id] or nil
      if pid then
        for _, p in ipairs(partsByType[t.id] or {}) do
          if p.id == pid and p.skinFolder and p.textures then
            for _, texName in ipairs(p.textures) do
              local fullPath = p.skinFolder .. "/" .. texName
              if fileExists(fullPath) then
                addSkinOverride(overrides, texName, fullPath)
              end
            end
            break
          end
        end
      end
    end
  end
  if next(overrides) then
    pcall(function() root:applySkin(overrides) end)
  end

  -- Custom-colour tint for the remote car's skin types. Same mechanism as
  -- rebuildAllSkinOverrides: setMaterialTexture with rgbm when enabled,
  -- restore the skin file path when disabled (resetSkin doesn't undo rgbm
  -- bindings).
  for _, t in ipairs(PART_TYPES) do
    if t.kind == "skin" then
      local cc = snap.customColor and snap.customColor[t.id]
      local pid = snap.partSlot and snap.partSlot[t.id] or nil
      local restorePath
      if pid then
        for _, p in ipairs(partsByType[t.id] or {}) do
          if p.id == pid and p.skinFolder and p.textures then
            for _, texName in ipairs(p.textures) do
              local full = p.skinFolder .. "/" .. texName
              if fileExists(full) then restorePath = full; break end
            end
            break
          end
        end
      end

      local mats = resolveTintMaterials(root, t)
      if cc and cc.enabled and cc.color then
        local rgbmCol = rgbm(cc.color.r or 1, cc.color.g or 1, cc.color.b or 1, 1)
        for _, matName in ipairs(mats) do
          local meshes = root:findMeshes("material:" .. matName)
          if meshes and meshes:size() > 0 then
            pcall(function() meshes:setMaterialTexture("txDiffuse", rgbmCol) end)
          end
        end
      elseif restorePath then
        for _, matName in ipairs(mats) do
          local meshes = root:findMeshes("material:" .. matName)
          if meshes and meshes:size() > 0 then
            pcall(function() meshes:setMaterialTexture("txDiffuse", restorePath) end)
          end
        end
      end
    end
  end
end

--------------------------------------------------------------------------------
-- Preset operations
--------------------------------------------------------------------------------
local function applyPresetToState()
  local p = state.presets[state.presetIdx]

  -- Slots
  state.partSlot = {}
  if p and p.slots then
    for k, v in pairs(p.slots) do
      if typeById(k) then state.partSlot[k] = v end
    end
  end

  -- Per-type offsets & scales
  state.typeOffsets = {}
  state.typeScales  = {}
  state.typeLongScale = {}
  state.typeTilt    = {}
  state.typePreset  = {}
  if p and p.typePreset then
    for k, v in pairs(p.typePreset) do
      if typeById(k) then state.typePreset[k] = v end
    end
  end
  if p and p.typeOffsets then
    for k, v in pairs(p.typeOffsets) do
      if typeById(k) then
        state.typeOffsets[k] = vec3(v.x or 0, v.y or 0, v.z or 0)
      end
    end
  end
  if p and p.typeScales then
    for k, v in pairs(p.typeScales) do
      if typeById(k) then state.typeScales[k] = v end
    end
  end
  if p and p.typeLongScale then
    for k, v in pairs(p.typeLongScale) do
      if typeById(k) then state.typeLongScale[k] = v end
    end
  end
  if p and p.typeTilt then
    for k, v in pairs(p.typeTilt) do
      if typeById(k) then state.typeTilt[k] = v end
    end
  end

  -- Performance
  if p and p.perf then
    state.perf.topSpeed = p.perf.topSpeed or PERF_DEFAULT.topSpeed
    state.perf.accel    = p.perf.accel    or PERF_DEFAULT.accel
    state.perf.weight   = p.perf.weight   or PERF_DEFAULT.weight
    state.perf.grip     = p.perf.grip     or PERF_DEFAULT.grip
  else
    state.perf.topSpeed = PERF_DEFAULT.topSpeed
    state.perf.accel    = PERF_DEFAULT.accel
    state.perf.weight   = PERF_DEFAULT.weight
    state.perf.grip     = PERF_DEFAULT.grip
  end

  -- Custom colour per skin type
  state.customColor = {}
  if p and p.customColor then
    for k, v in pairs(p.customColor) do
      if typeById(k) and type(v) == "table" then
        state.customColor[k] = {
          enabled = v.enabled and true or false,
          color   = {
            r = (v.color and v.color.r) or 1,
            g = (v.color and v.color.g) or 1,
            b = (v.color and v.color.b) or 1,
          },
        }
      end
    end
  end

  -- Lights (headlight tint + underbody glow)
  if p and p.lights then
    if p.lights.headlight then
      state.lights.headlight.enabled = p.lights.headlight.enabled and true or false
      if p.lights.headlight.color then
        state.lights.headlight.color.r = p.lights.headlight.color.r or 1
        state.lights.headlight.color.g = p.lights.headlight.color.g or 1
        state.lights.headlight.color.b = p.lights.headlight.color.b or 1
      end
      state.lights.headlight.intensity = p.lights.headlight.intensity or 2.0
    end
    if p.lights.underbody then
      state.lights.underbody.enabled = p.lights.underbody.enabled and true or false
      if p.lights.underbody.color then
        state.lights.underbody.color.r = p.lights.underbody.color.r or 1
        state.lights.underbody.color.g = p.lights.underbody.color.g or 0
        state.lights.underbody.color.b = p.lights.underbody.color.b or 0.5
      end
      state.lights.underbody.intensity = p.lights.underbody.intensity or 3.0
      state.lights.underbody.range     = p.lights.underbody.range     or 4.0
    end
  else
    state.lights.headlight.enabled = false
    state.lights.underbody.enabled = false
  end
  applyLights()

  -- Load any KN5s the preset references, push transforms, update visibility.
  loadAllSlotted()
  for _, t in ipairs(PART_TYPES) do
    for _, prt in ipairs(partsByType[t.id] or {}) do
      if loaded[prt.id] then applyTransformToPart(prt) end
    end
  end
  refreshAllVisibility()
  rebuildAllSkinOverrides()
  pcall(applyAllComposites)
end

local function cacheToPreset()
  if state.presetIdx == 0 then return end
  local p = state.presets[state.presetIdx]
  if not p then return end

  -- Snapshot slot selections
  p.slots = {}
  for k, v in pairs(state.partSlot) do p.slots[k] = v end

  -- Snapshot per-type offsets + scales
  p.typeOffsets = {}
  for k, v in pairs(state.typeOffsets) do
    p.typeOffsets[k] = { x = v.x, y = v.y, z = v.z }
  end
  p.typeScales = {}
  for k, v in pairs(state.typeScales) do p.typeScales[k] = v end
  p.typeLongScale = {}
  for k, v in pairs(state.typeLongScale) do p.typeLongScale[k] = v end
  p.typeTilt = {}
  for k, v in pairs(state.typeTilt) do p.typeTilt[k] = v end
  p.typePreset = {}
  for k, v in pairs(state.typePreset) do p.typePreset[k] = v end
  p.parts = nil

  p.perf = {
    topSpeed = state.perf.topSpeed,
    accel    = state.perf.accel,
    weight   = state.perf.weight,
    grip     = state.perf.grip,
  }

  p.customColor = {}
  for k, v in pairs(state.customColor or {}) do
    p.customColor[k] = {
      enabled = v.enabled and true or false,
      color   = { r = v.color.r, g = v.color.g, b = v.color.b },
    }
  end

  p.lights = {
    headlight = {
      enabled   = state.lights.headlight.enabled and true or false,
      color     = {
        r = state.lights.headlight.color.r,
        g = state.lights.headlight.color.g,
        b = state.lights.headlight.color.b,
      },
      intensity = state.lights.headlight.intensity,
    },
    underbody = {
      enabled   = state.lights.underbody.enabled and true or false,
      color     = {
        r = state.lights.underbody.color.r,
        g = state.lights.underbody.color.g,
        b = state.lights.underbody.color.b,
      },
      intensity = state.lights.underbody.intensity,
      range     = state.lights.underbody.range,
    },
  }
end

-- Assigns to the forward-declared local up top so downloadPreset can call it.
addPreset = function()
  table.insert(state.presets, {
    name  = string.format("Preset %d", #state.presets + 1),
    slots = {},
    parts = {},
  })
  state.presetIdx = #state.presets
  cacheToPreset(); savePresets()
end

-- Save after every change so nothing is lost when the user closes the
-- window or quits the session. If no preset is active yet we create one
-- ("Preset N") on the fly — the user can rename it later.
autoSave = function()
  online.notifyChange()  -- debounced multiplayer broadcast
  if state.presetIdx == 0 then
    addPreset()  -- also writes to storage via cacheToPreset/savePresets
    return
  end
  cacheToPreset(); savePresets()
end

local function deletePreset(idx)
  table.remove(state.presets, idx)
  if state.presetIdx == idx then
    state.presetIdx = 0
    applyPresetToState()
  elseif state.presetIdx > idx then
    state.presetIdx = state.presetIdx - 1
  end
  savePresets()
end

--------------------------------------------------------------------------------
-- Part toggling
--------------------------------------------------------------------------------
-- Cycle through 0..n for the given type, where 0 == "no part attached".
-- direction: -1 (prev) or +1 (next).
local function cyclePartSlot(typeId, direction)
  local list = partsByType[typeId] or {}
  local n = #list
  if n == 0 then return end

  -- Index 0 represents NONE; 1..n are the parts. We cycle through n+1 cells.
  local current = state.partSlot[typeId]
  local idx = 0
  if current then
    for i, p in ipairs(list) do
      if p.id == current then idx = i; break end
    end
  end

  -- Wrap explicitly with while-loops so cycling works regardless of how the
  -- Lua build handles `%` with negative operands.
  local size = n + 1
  idx = idx + direction
  while idx >= size do idx = idx - size end
  while idx < 0     do idx = idx + size end

  -- Lua trap: `(idx == 0) and nil or list[idx].id` evaluates to list[0].id
  -- when idx is 0 (because `nil` is falsy, so `or` falls through to the third
  -- operand). list[0] is nil → silent crash that left the UI stuck on the
  -- last part. Use an explicit branch instead.
  if idx == 0 then
    state.partSlot[typeId] = nil
  else
    state.partSlot[typeId] = list[idx].id
  end

  local t = typeById(typeId)
  if t and t.kind == "skin" then
    rebuildAllSkinOverrides()
  else
    -- Load the newly-selected part if needed. Offsets stay on the type, so the
    -- slider values don't change when switching between A/B/C within a category.
    local newPart = viewedPart()
    if newPart then
      loadPart(newPart, function()
        applyTransformToPart(newPart)
        refreshTypeVisibility(typeId)
      end)
    end
    refreshTypeVisibility(typeId)
    syncCarPartComposite(typeId)
  end
end

--------------------------------------------------------------------------------
-- ext_config export
--------------------------------------------------------------------------------
local function exportToCar()
  local carID = ac.getCarID(0)
  if not carID or carID == "" then return false, "no car loaded" end
  local extDir = ac.getFolder(ac.FolderID.ContentCars) .. "/" .. carID .. "/extension"
  if io.createDir then pcall(io.createDir, extDir) end
  local path = extDir .. "/TuningGarage.ini"

  local blocks = {}

  -- Walk slots in a stable order (defined by PART_TYPES sequence).
  for _, t in ipairs(PART_TYPES) do
    local partId = state.partSlot[t.id]
    if state.presetIdx > 0 then
      local p = state.presets[state.presetIdx]
      if p and p.slots and p.slots[t.id] then partId = p.slots[t.id] end
    end
    if partId then
      local def = findPartDef(partId)
      if def then
        local delta = offsetForType(t.id)
        local base = defaultOffsetFor(def)
        local effX, effY, effZ = base.x + delta.x, base.y + delta.y, base.z + delta.z

        -- Yaw alone maps straight to CSP's heading (proven). A forward/back
        -- tilt is folded in by combining yaw+tilt and reading back a
        -- heading-pitch-roll triple; that path plus the non-uniform length
        -- scale below assume CSP's HPR/scale-frame convention and want an
        -- in-game preview-vs-reload check.
        local rot   = defaultRotationFor(def)
        local Ryaw  = (rot and rot.axis and rot.angle)
                      and mat4x4.rotation(rot.angle, rot.axis) or mat4x4.identity()
        local tilt  = tiltForType(t.id)
        local rotLine
        if tilt == 0 then
          local degY = 0
          if rot and rot.angle and rot.axis and rot.axis.y and rot.axis.y ~= 0 then
            degY = math.deg(rot.angle) * (rot.axis.y > 0 and 1 or -1)
          end
          rotLine = string.format("ROTATION = %.2f, 0, 0", degY)
        else
          local h, p, r = Ryaw:mul(mat4x4.rotation(math.rad(tilt), vec3(1, 0, 0))):getEuler()
          rotLine = string.format("ROTATION = %.4f, %.4f, %.4f",
                                  math.deg(h), math.deg(p), math.deg(r))
        end

        local mult  = scaleForType(t.id)
        local sc    = ((t and t.defaultScale) or 1.0) * mult
        local longS = longScaleForType(t.id)
        local sx, sy, sz = sc, sc, sc
        if longS ~= 1 then
          local zc = Ryaw:inverse():transformVector(vec3(0, 0, 1))
          local ax, ay, az = math.abs(zc.x), math.abs(zc.y), math.abs(zc.z)
          if ax >= ay and ax >= az then sx = sx * longS
          elseif ay >= az then sy = sy * longS
          else sz = sz * longS end
        end

        local block = table.concat({
          "[MODEL_REPLACEMENT_...]",
          "ACTIVE = 1",
          "FILE = car.kn5",
          "INSERT = ../../../../apps/lua/TuningGarage/" .. def.file,
          "INSERT_IN = " .. (def.attachNode or "BODYTR"),
          string.format("OFFSET = %.4f, %.4f, %.4f", effX, effY, effZ),
          rotLine,
          string.format("SCALE = %.4f, %.4f, %.4f", sx, sy, sz),
        }, "\n")
        table.insert(blocks, block)
      end
    end
  end

  if #blocks == 0 then return false, "nothing to save" end

  -- Material adjustments — emit one section per material in parts.lua.
  for matName, props in pairs(MATERIAL_DEFS) do
    local lines = {
      "[MATERIAL_ADJUSTMENT_...]",
      "ACTIVE = 1",
      "MATERIALS = " .. matName,
    }
    local i = 0
    for key, value in pairs(props) do
      table.insert(lines, "KEY_"   .. i .. " = " .. key)
      table.insert(lines, "VALUE_" .. i .. " = " .. tostring(value))
      i = i + 1
    end
    table.insert(blocks, table.concat(lines, "\n"))
  end

  local content = table.concat({
    "; === EZY CAR TUNER EXPORT ===",
    "; Generated by Ezy's Car Tuner. Do not edit by hand.",
    "",
    table.concat(blocks, "\n\n"),
    "",
    "; === END EZY CAR TUNER ===",
    "",
  }, "\n")

  local ok, err = pcall(io.save, path, content)
  return ok, err
end

--------------------------------------------------------------------------------
-- UI helpers
--------------------------------------------------------------------------------
local function pushBtnCol(c, hov, act)
  ui.pushStyleColor(ui.StyleColor.Button,        c)
  ui.pushStyleColor(ui.StyleColor.ButtonHovered, hov or c)
  ui.pushStyleColor(ui.StyleColor.ButtonActive,  act or hov or c)
end
local function popBtnCol() ui.popStyleColor(3) end

local function tunedButton(label, size, base, hov)
  pushBtnCol(base, hov)
  local r = ui.button(label, size)
  popBtnCol()
  return r
end

-- Brand fonts — see assets/font/README.txt for the TTFs the brand
-- match needs (Anton / Rajdhani / JetBrains Mono). Fonts.push() returns
-- false when the TTF is missing or unparseable, so every call here is
-- safe to make even before the assets are placed; the UI just falls
-- back to the default ImGui font in that case.
local Fonts
pcall(function() Fonts = require('src.fonts') end)
local function _withFont(filename, fn)
  local pushed = Fonts and Fonts.push(filename)
  fn()
  if pushed then Fonts.pop() end
end

local function sectionLabel(s)
  ui.dummy(vec2(0, 4))
  _withFont('Anton-Regular.ttf', function()
    ui.dwriteText(s, 12, COL.primary)
  end)
end

--------------------------------------------------------------------------------
-- Lights — headlight emissive tint + underbody point light
--------------------------------------------------------------------------------
local underbodyLight = nil  -- ac.LightSource handle, created on enable

-- Try several common AC material-name patterns for headlight glass. First
-- query that yields meshes wins.
local HEADLIGHT_QUERIES = {
  "{ material:?headlight* }",
  "{ material:?Headlight* }",
  "{ material:?HEADLIGHT* }",
  "{ material:?head_light* }",
  "{ material:?LIGHT_HEAD* }",
}

local function applyHeadlightTint()
  local carRoot = ac.findNodes("carRoot:0")
  if not carRoot or carRoot:size() == 0 then return end
  local hl = state.lights.headlight
  local r, g, b, mul = 1, 1, 1, 0
  if hl.enabled then
    r, g, b = hl.color.r, hl.color.g, hl.color.b
    mul = hl.intensity or 1
  end
  for _, q in ipairs(HEADLIGHT_QUERIES) do
    local meshes = carRoot:findMeshes(q)
    if meshes and meshes:size() > 0 then
      pcall(function()
        meshes:setMaterialProperty("ksEmissive", rgb(r * mul, g * mul, b * mul))
      end)
    end
  end
end

local function applyUnderbodyLight()
  local ub = state.lights.underbody
  if ub.enabled then
    if not underbodyLight then
      pcall(function()
        underbodyLight = ac.LightSource(ac.LightType.Regular)
      end)
      if not underbodyLight then return end
      local carRoot = ac.findNodes("carRoot:0")
      if carRoot and carRoot:size() > 0 then
        pcall(function() underbodyLight:linkTo(carRoot) end)
      end
    end
    pcall(function()
      underbodyLight.position    = vec3(0, -0.15, 0)
      underbodyLight.direction   = vec3(0, -1, 0)
      underbodyLight.color       = rgb(
        (ub.color.r or 1) * (ub.intensity or 1),
        (ub.color.g or 1) * (ub.intensity or 1),
        (ub.color.b or 1) * (ub.intensity or 1))
      underbodyLight.range       = ub.range or 4.0
      underbodyLight.spot        = 0
      underbodyLight.affectsCars = true
      underbodyLight.fadeAt      = (ub.range or 4.0) * 0.8
      underbodyLight.fadeSmooth  = (ub.range or 4.0) * 0.4
    end)
  elseif underbodyLight then
    pcall(function() underbodyLight:dispose() end)
    underbodyLight = nil
  end
end

applyLights = function()
  pcall(applyHeadlightTint)
  pcall(applyUnderbodyLight)
end

--------------------------------------------------------------------------------
-- LIGHTS tab UI
--------------------------------------------------------------------------------
local function renderLightsTab(dt)
  -- HEADLIGHTS
  sectionLabel("HEADLIGHTS")
  local hl = state.lights.headlight
  local hlLabel = hl.enabled and "● HEADLIGHT TINT ON" or "○ HEADLIGHT TINT OFF"
  local hlBase  = hl.enabled and COL.primaryDim or COL.surfaceHi
  if tunedButton(hlLabel .. "##hlToggle",
                 vec2(ui.availableSpaceX(), 22), hlBase, COL.primary) then
    hl.enabled = not hl.enabled
    applyLights()
    autoSave()
  end
  if ui.itemHovered() then
    ui.setTooltip("Tints the headlight glass (emissive). Only changes how the lamps glow — the actual beam colour comes from CSP's headlight settings.")
  end
  if hl.enabled then
    ui.dummy(vec2(0, 4))
    local current = rgb(hl.color.r, hl.color.g, hl.color.b)
    if ui.colorPicker("##hlPicker", current, ui.ColorPickerFlags.NoAlpha) then
      hl.color.r, hl.color.g, hl.color.b = current.r, current.g, current.b
      applyLights()
      autoSave()
    end
    ui.setNextItemWidth(-1)
    local newI, ch = ui.slider("##hlIntensity", hl.intensity or 1, 0.1, 10,
                               "INTENSITY: %.1fx")
    if ch then hl.intensity = newI; applyLights(); autoSave() end
    if ui.itemHovered() and ui.mouseClicked(ui.MouseButton.Right) then
      hl.intensity = 2.0; applyLights(); autoSave()
    end
  end

  -- UNDERBODY GLOW
  ui.dummy(vec2(0, 8))
  sectionLabel("UNDERBODY GLOW")
  local ub = state.lights.underbody
  local ubLabel = ub.enabled and "● UNDERBODY ON" or "○ UNDERBODY OFF"
  local ubBase  = ub.enabled and COL.primaryDim or COL.surfaceHi
  if tunedButton(ubLabel .. "##ubToggle",
                 vec2(ui.availableSpaceX(), 22), ubBase, COL.primary) then
    ub.enabled = not ub.enabled
    applyLights()
    autoSave()
  end
  if ui.itemHovered() then
    ui.setTooltip("Adds a point light under the car that follows it. Requires ExtraFX for the volumetric look on wet surfaces.")
  end
  if ub.enabled then
    ui.dummy(vec2(0, 4))
    local current = rgb(ub.color.r, ub.color.g, ub.color.b)
    if ui.colorPicker("##ubPicker", current, ui.ColorPickerFlags.NoAlpha) then
      ub.color.r, ub.color.g, ub.color.b = current.r, current.g, current.b
      applyLights()
      autoSave()
    end
    ui.setNextItemWidth(-1)
    local newI, ch = ui.slider("##ubIntensity", ub.intensity or 3, 0.5, 10,
                               "INTENSITY: %.1fx")
    if ch then ub.intensity = newI; applyLights(); autoSave() end
    if ui.itemHovered() and ui.mouseClicked(ui.MouseButton.Right) then
      ub.intensity = 3.0; applyLights(); autoSave()
    end
    ui.setNextItemWidth(-1)
    local newR, chR = ui.slider("##ubRange", ub.range or 4, 1, 12,
                                "RANGE: %.1f m")
    if chR then ub.range = newR; applyLights(); autoSave() end
    if ui.itemHovered() and ui.mouseClicked(ui.MouseButton.Right) then
      ub.range = 4.0; applyLights(); autoSave()
    end
  end
end

--------------------------------------------------------------------------------
-- Initialisation. Runs from whichever of script.update / windowMain fires
-- first, so the saved preset auto-attaches on session start even if the user
-- never opens the tuning window.
--------------------------------------------------------------------------------
local function ensureInit()
  if initialised then return end
  if not (ac.getCarID(0) and ac.getCarID(0) ~= "") then return end
  rebuildCatalog()
  readStockSpecs()
  loadPresets()
  loadCamPref()
  loadCamOverrides()
  loadPartPhysicsPref()
  if physics and physics.allowed and physics.allowed() then
    pcall(function() physics.setAirDensityMultiplier(0, 1.0) end)
  end
  online.init({
    getSnapshot         = makeSnapshot,
    applyRemoteSnapshot = applyRemoteSnapshot,
  })
  local v = ac.storage["tg_onlineEnabled"]
  online.setEnabled(v ~= "false")  -- default ON
  if state.presetIdx > 0 then applyPresetToState() end
  if garageAddon and garageAddon.init then garageAddon.init() end
  initialised = true
end

--------------------------------------------------------------------------------
-- Window callback
--------------------------------------------------------------------------------
function windowMain(dt)
  ensureInit()
  if not initialised then return end

  windowHeartbeat = 0.2

  -- After a PC-editor save live-applied a composite to the equipped part, mark
  -- that type composite-active and hide its single stand-in part (the editor
  -- can't reach System A's state). Without this the old single part lingers
  -- alongside the composite until a preset cycle.
  if garageAddon and garageAddon.consumePendingCompositeSync then
    local cats = garageAddon.consumePendingCompositeSync()
    if type(cats) == "table" then
      for cat in pairs(cats) do
        local typeId = CAT_TO_TYPE[cat]
        if typeId then
          state.compositeTypes[typeId] = true
          refreshTypeVisibility(typeId)
        end
      end
    end
  end

  -- Use AC's standard app-window background (the slightly-translucent grey
  -- every other CSP app uses) — passing nil resets the chrome to default.
  -- Child windows inherit it (transparent); popups/modals keep a readable
  -- translucent dark so text stays legible.
  pcall(ac.setWindowBackground, 'main', nil, false)
  ui.pushStyleColor(ui.StyleColor.ChildBg,          COL.transparent)
  ui.pushStyleColor(ui.StyleColor.PopupBg,          rgbm(0.10, 0.10, 0.11, 0.95))
  -- Lifted from 0.22 → 0.34 so the slider track and other grey accents
  -- read clearly against the near-black backdrop. Hovered / Active stay
  -- a few shades brighter for feedback.
  ui.pushStyleColor(ui.StyleColor.FrameBg,          rgbm(0.340, 0.360, 0.345, 1.0))
  ui.pushStyleColor(ui.StyleColor.FrameBgHovered,   rgbm(0.400, 0.420, 0.405, 1.0))
  ui.pushStyleColor(ui.StyleColor.FrameBgActive,    rgbm(0.420, 0.440, 0.425, 1.0))
  ui.pushStyleColor(ui.StyleColor.SliderGrab,       COL.primaryDim)  -- idle: dim brand green
  ui.pushStyleColor(ui.StyleColor.SliderGrabActive, COL.primary)     -- drag: bright brand green
  ui.pushStyleColor(ui.StyleColor.Text,             COL.text)
  ui.pushStyleColor(ui.StyleColor.Header,           COL.surfaceHi)
  ui.pushStyleColor(ui.StyleColor.HeaderHovered,    COL.primaryDim)
  ui.pushStyleColor(ui.StyleColor.HeaderActive,     COL.primaryDim)
  -- Tabs: kill AC's default red-active. Inactive = dark panel, active = the
  -- orange accent so the selected tab reads warm against the green content.
  ui.pushStyleColor(ui.StyleColor.Tab,                COL.surface)
  ui.pushStyleColor(ui.StyleColor.TabHovered,         COL.surfaceHi)
  ui.pushStyleColor(ui.StyleColor.TabActive,          COL.accentDim)
  ui.pushStyleColor(ui.StyleColor.TabUnfocused,       COL.surface)
  ui.pushStyleColor(ui.StyleColor.TabUnfocusedActive, COL.accentDim)

  -- Header
  ui.offsetCursorY(8); ui.offsetCursorX(14)
  ui.dwriteText("EZY'S CAR TUNER", 20, COL.primary)
  ui.sameLine(0, 8)
  ui.offsetCursorY(6)
  ui.dwriteText("v0.9", 11, COL.textDim)
  ui.sameLine(ui.windowWidth() - 14 - 64)
  ui.offsetCursorY(-4)
  do
    local label = cam.enabled and "● CAM" or "○ CAM"
    local base  = cam.enabled and COL.primaryDim or COL.surfaceHi
    local hov   = cam.enabled and COL.primary    or COL.surfaceHi
    if tunedButton(label .. "##camToggle", vec2(64, 20), base, hov) then
      cam.enabled = not cam.enabled
      saveCamPref()
    end
    if ui.itemHovered() then
      ui.setTooltip(cam.enabled
        and "Camera auto-focus is ON. Click to turn off."
        or  "Camera auto-focus is OFF. Click to turn on.")
    end
  end
  ui.dummy(vec2(0, 2))
  ui.offsetCursorX(14)
  ui.pushStyleColor(ui.StyleColor.Separator, COL.primaryDim)
  ui.separator()
  ui.popStyleColor()

  -- Body
  ui.offsetCursorX(14)
  ui.beginGroup(ui.windowWidth() - 28)

  -- PRESET row — used to live at the body root above the tabBar. Moved
  -- into STYLE + PERFORMANCE only (the only tabs where presets apply);
  -- GARAGE / SHARE / DEBUG don't show it.
  local function renderPresetRow()
    sectionLabel("PRESET")
    local hasActive   = state.presetIdx > 0 and state.presets[state.presetIdx] ~= nil
    local renaming    = state.renamingPreset and hasActive
    local renameW     = 64
    local newW        = 60
    local primaryW    = ui.availableSpaceX() - renameW - newW - 12

    if renaming then
      local active = state.presets[state.presetIdx]
      ui.setNextItemWidth(primaryW)
      local newName, changed = ui.inputText("##presetRenameInline", active.name or "Preset")
      if changed and type(newName) == "string" then
        active.name = newName
        savePresets()
      end
    else
      local previewName = hasActive and state.presets[state.presetIdx].name or "— none —"
      ui.setNextItemWidth(primaryW)
      ui.combo("##preset", previewName, function()
        if ui.selectable("— none —", state.presetIdx == 0) then
          state.presetIdx = 0
          applyPresetToState()
          savePresets()
        end
        for i = 1, #state.presets do
          local p = state.presets[i]
          if ui.selectable(p.name .. "##psel" .. i, state.presetIdx == i) then
            state.presetIdx = i
            applyPresetToState()
            savePresets()
          end
          ui.sameLine(ui.availableSpaceX() - 18)
          pushBtnCol(COL.transparent, COL.danger, COL.danger)
          ui.pushStyleColor(ui.StyleColor.Text, COL.danger)
          if ui.button("x##pdel" .. i, vec2(18, 18)) then
            deletePreset(i)
          end
          ui.popStyleColor()
          popBtnCol()
        end
      end)
    end

    ui.sameLine(0, 6)
    local renameLabel = renaming and "DONE" or "RENAME"
    local renameBase  = renaming and COL.accentDim   or COL.surfaceHi
    local renameHov   = renaming and COL.accent      or COL.primaryDim
    if tunedButton(renameLabel .. "##presetRename", vec2(renameW, 22),
                   renameBase, renameHov) then
      if hasActive then
        state.renamingPreset = not state.renamingPreset
      end
    end
    if ui.itemHovered() then
      ui.setTooltip(renaming and "Save the new name and switch back to the picker."
                              or "Edit the active preset's name. Click again to confirm.")
    end

    ui.sameLine(0, 6)
    if tunedButton("+ NEW", vec2(newW, 22), COL.primaryDim, COL.primary) then
      addPreset()
      state.renamingPreset = false
      showToast("Created '" .. state.presets[state.presetIdx].name .. "'", COL.primary)
    end
  end

  -- Shared block rendered at the bottom of both STYLE and PERFORMANCE tabs:
  -- two buttons (Upload, Download) for the upcoming tuning-garage.club
  -- website integration. Click handlers are stubs for now — wired in a
  -- follow-up once the API contract on the website backend is live.
  -- Helper: paragraph in the dim text colour, used for explanatory copy
  -- between section headers. Wraps to the available width.
  local function dimWrap(text)
    ui.pushStyleColor(ui.StyleColor.Text, COL.textDim)
    ui.textWrapped(text)
    ui.popStyleColor()
  end

  -- Flipped to true by STYLE / PERFORMANCE only — those are the only tabs
  -- where the bottom action row (QUICK SAVE / SAVE TO CAR / ONLINE / RESET)
  -- makes sense. GARAGE / SHARE / DEBUG render their own controls and leave
  -- this false so the row stays hidden.
  local showActionBar = false

  -- Small footer block on STYLE / PERFORMANCE / GARAGE pointing users at
  -- the SHARE tab. Dim grey so it doesn't compete with the section content.
  local function renderShareFooterHint()
    ui.dummy(vec2(0, 14))
    ui.pushStyleColor(ui.StyleColor.Separator, COL.surfaceHi)
    ui.separator()
    ui.popStyleColor()
    ui.dummy(vec2(0, 4))
    ui.pushStyleColor(ui.StyleColor.Text, COL.textDim)
    ui.textWrapped("Tip: head to the SHARE tab to upload your build or "
                .. "browse community creations.")
    ui.popStyleColor()
  end

  -- Renders the brand logo centred at the top of the SHARE tab.
  -- Aspect-fit into a max 260×90 box so it scales sensibly regardless of
  -- the actual PNG dimensions. Robust against ui.imageSize returning nil
  -- on the first frames before the texture is cached.
  local function drawShareLogo(fullW)
    local LOGO = './logo.png'
    local maxW, maxH = math.min(fullW, 260), 90
    local w, h = maxW * 0.7, maxH * 0.7
    pcall(function()
      local nat = ui.imageSize(LOGO)
      if nat and nat.x and nat.y and nat.x > 0 and nat.y > 0 then
        local s = math.min(maxW / nat.x, maxH / nat.y)
        w, h = nat.x * s, nat.y * s
      end
    end)
    ui.offsetCursorX(math.max(0, (fullW - w) / 2))
    pcall(function() ui.image(LOGO, vec2(w, h)) end)
  end

  local function renderShareTab()
    -- (showActionBar stays false on SHARE — handled by the opt-in pattern)
    ui.dummy(vec2(0, 10))
    local fullW = ui.availableSpaceX()

    -- ── Logo + centred two-line intro (line 2 is a clickable link)
    drawShareLogo(fullW)
    ui.dummy(vec2(0, 8))
    ui.pushStyleColor(ui.StyleColor.Text, COL.textDim)
    ui.textAligned("Share and download custom tuning builds at",
                   vec2(0.5, 0.5), vec2(fullW, 0))
    ui.popStyleColor()
    do
      -- Center the link manually using measureText so it sits exactly
      -- under the first line and lights up on click.
      local link = "tuning-garage.club"
      local sz = ui.measureText(link)
      local linkW = (sz and sz.x) or 120
      ui.offsetCursorX(math.max(0, (fullW - linkW) / 2))
      ui.pushStyleColor(ui.StyleColor.Text, COL.primary)
      ui.text(link)
      ui.popStyleColor()
      if ui.itemHyperlink(COL.primary) then
        pcall(function() os.openURL("https://tuning-garage.club/", false) end)
      end
    end

    -- ── CAR BUILDS
    ui.dummy(vec2(0, 14))
    sectionLabel("CAR BUILDS")
    dimWrap("Upload your current active preset. Downloads will always be "
          .. "saved as new presets.")
    ui.dummy(vec2(0, 6))

    -- Not logged in (no API key) → every upload/download button just opens the
    -- website's upload/login page instead of running its normal action.
    local loggedIn = (share.apiKey or "") ~= ""
    local function openUploadSite()
      pcall(function() os.openURL("https://tuning-garage.club/upload", false) end)
    end

    -- Upload state machine: idle → framing → shooting → uploading → idle.
    local upLabel, upBg, upHi
    if share.state == "idle" then
      upLabel = "UPLOAD CAR BUILD##shareUp"; upBg = COL.primaryDim; upHi = COL.primary
    elseif share.state == "framing" then
      upLabel = "FRAMING SHOT…##shareUp";    upBg = COL.accentDim;  upHi = COL.accent
    elseif share.state == "shooting" then
      upLabel = "SHOOTING…##shareUp";        upBg = COL.accentDim;  upHi = COL.accent
    else  -- "uploading"
      upLabel = "UPLOADING…##shareUp";       upBg = COL.surfaceHi;  upHi = COL.surfaceHi
    end
    if tunedButton(upLabel, vec2(fullW, 28), upBg, upHi)
       and share.state == "idle" then
      if loggedIn then uploadPreset() else openUploadSite() end
    end
    ui.dummy(vec2(0, 4))
    if tunedButton("DOWNLOAD CAR BUILD##shareDown",
                   vec2(fullW, 28), COL.surfaceHi, COL.primary) then
      if not loggedIn then
        openUploadSite()
      else
        ui.modalPrompt(
          "Download car build",
          "Paste a build ID (e.g. abc123) or a snapshot JSON.",
          "",
          function(value)
            if not value or value == "" then return end
            downloadPreset(value)
          end,
          true)
      end
    end

    -- ── GARAGE LAYOUTS
    ui.dummy(vec2(0, 14))
    sectionLabel("GARAGE LAYOUTS")
    dimWrap("Upload your current garage customizations. Downloads will not "
          .. "override your current preset and will be saved in a new preset "
          .. "slot.")
    ui.dummy(vec2(0, 6))
    local garageSpawned = garageAddon and garageAddon.isGarageSpawned
                           and garageAddon.isGarageSpawned()
    if not garageSpawned then ui.pushDisabled() end
    if tunedButton("UPLOAD GARAGE LAYOUT##shareGarageUp",
                   vec2(fullW, 28), COL.primaryDim, COL.primary)
       and garageSpawned then
      if loggedIn then uploadGaragePreset() else openUploadSite() end
    end
    if not garageSpawned then ui.popDisabled() end
    if ui.itemHovered() and not garageSpawned then
      ui.setTooltip("Spawn the garage first (GARAGE tab → spawn) so there's a scene to screenshot.")
    end
    ui.dummy(vec2(0, 4))
    if tunedButton("DOWNLOAD GARAGE LAYOUT##shareGarageDown",
                   vec2(fullW, 28), COL.surfaceHi, COL.primary) then
      if not loggedIn then
        openUploadSite()
      else
        ui.modalPrompt(
          "Download garage layout",
          "Paste a garage build ID (e.g. abc123) or a garage JSON.",
          "",
          function(value)
            if not value or value == "" then return end
            downloadGaragePreset(value)
          end,
          true)
      end
    end

    -- ── API KEY (settings-style, moved to bottom)
    ui.dummy(vec2(0, 14))
    sectionLabel("API KEY")
    ui.setNextItemWidth(fullW)
    local typed, changed = ui.inputText("##tgApiKey",
                                        share.apiKey or "",
                                        ui.InputTextFlags.Password)
    if changed then
      share.apiKey = typed
      saveApiKey()
    end

    -- "No key yet?" prefix + small LOGIN / LOGGED IN button beside it.
    -- LOGGED IN renders green once a key is set; both open the dashboard.
    ui.dummy(vec2(0, 4))
    local hasKey = (share.apiKey or "") ~= ""
    local loginLabel, loginBg, loginHi
    if hasKey then
      loginLabel = "LOGGED IN##shareLogin"; loginBg = COL.primaryDim; loginHi = COL.primary
    else
      loginLabel = "LOGIN##shareLogin";     loginBg = COL.accentDim;  loginHi = COL.accent
    end
    local btnW = 90
    ui.text("No key yet?")
    ui.sameLine(0, 8)
    -- Push the button to the right edge by consuming the remaining space
    -- minus the button width. availableSpaceX after sameLine is the room
    -- left on the current row.
    local remaining = ui.availableSpaceX()
    if remaining > btnW then
      ui.offsetCursorX(remaining - btnW)
    end
    if tunedButton(loginLabel, vec2(btnW, 22), loginBg, loginHi) then
      pcall(function() os.openURL("https://tuning-garage.club/upload", false) end)
    end
    ui.dummy(vec2(0, 4))
    dimWrap("Login on tuning-garage.club and copy your key from the dashboard "
          .. "into the field above.")
  end

  -- DEV tab content: all developer / debug buttons consolidated here so
  -- the main STYLE / PERFORMANCE / GARAGE tabs stay clean for users.
  local function renderDebugTab()
    ui.dummy(vec2(0, 6))
    local fullW = ui.availableSpaceX()

    sectionLabel("CAR PHOTO POSITIONS (DEV)")
    do
      local cellW = (fullW - 6) / 2
      for i = 1, 6 do
        local mark = state.carShots[i] and "●" or "○"
        local lbl  = string.format("%s SET CAR PHOTO %d##cs%d", mark, i, i)
        if (i % 2) == 0 then ui.sameLine(0, 6) end
        if tunedButton(lbl, vec2(cellW, 22), COL.surfaceHi, COL.primary) then
          captureCarShot(i)
        end
        if ui.itemHovered() then
          ui.setTooltip("DEV-only. Sets slot " .. i .. " of the additional F5-orbit car-shot poses (car-local). Pose persisted to ac.storage AND dumped to exported_state.txt for re-bake.")
        end
      end
    end

    -- Garage-side debug buttons (capture cams, dumps, UV editor, etc.)
    -- live in the addon; surface them here via the bridge.
    if garageAddon and garageAddon.renderDebugSection then
      pcall(function() garageAddon.renderDebugSection() end)
    end
  end

  ui.tabBar("ezyTabs", function()
  ui.tabItem("STYLE", function()
  showActionBar = true
  renderPresetRow()
  ui.dummy(vec2(0, 8))
  -- ── TYPE toggle (◀ SPOILER ▶)
  sectionLabel("TYPE")
  do
    local rowW = ui.availableSpaceX()
    local arrowW = 36
    local midW = rowW - arrowW * 2 - 12
    local nT = #PART_TYPES

    if tunedButton("<##type", vec2(arrowW, 28), COL.surfaceHi, COL.primaryDim) then
      if nT > 0 then state.typeIdx = ((state.typeIdx - 2) % nT) + 1 end
    end
    ui.sameLine(0, 6)
    pushBtnCol(COL.surface, COL.surface, COL.surface)
    local typeLabel = activeType() and activeType().name or "—"
    ui.button(typeLabel .. "##typeMid", vec2(midW, 28))
    popBtnCol()
    ui.sameLine(0, 6)
    if tunedButton(">##type", vec2(arrowW, 28), COL.surfaceHi, COL.primaryDim) then
      if nT > 0 then state.typeIdx = (state.typeIdx % nT) + 1 end
    end
  end

  -- ── PART toggle within active type — cycles 0..n (0 = NONE)
  sectionLabel("PART")
  do
    local rowW = ui.availableSpaceX()
    local arrowW = 36
    local midW = rowW - arrowW * 2 - 12
    local t = activeType()
    local list = partsOfActiveType()
    local n = #list

    if tunedButton("<##part", vec2(arrowW, 28), COL.surfaceHi, COL.primaryDim) then
      if t then
        cyclePartSlot(t.id, -1)
        autoSave()
      end
    end
    ui.sameLine(0, 6)
    pushBtnCol(COL.surface, COL.surface, COL.surface)
    local viewed = viewedPart()
    local label
    if viewed then
      label = viewed.name
    elseif n == 0 then
      label = (t and t.kind == "skin")
              and "— no skin variations —"
              or  "— no parts in data/ —"
    else
      label = "— NONE —"
    end
    ui.button(label .. "##partMid", vec2(midW, 28))
    popBtnCol()
    ui.sameLine(0, 6)
    if tunedButton(">##part", vec2(arrowW, 28), COL.surfaceHi, COL.primaryDim) then
      if t then
        cyclePartSlot(t.id, 1)
        autoSave()
      end
    end
  end

  -- ── PRESET toggle — per-type carparts preset (1..N), shown for KN5-part
  -- types with a part selected. Picks which saved PC-editor composite of that
  -- part attaches to the car. Lives per type so each part keeps its own preset.
  do
    local at     = activeType()
    local cat    = at and TYPE_TO_CAT[at.id]
    local partId = at and state.partSlot[at.id]
    if garageAddon and garageAddon.applyPartToCar and cat and partId then
      sectionLabel("PART PRESET")
      -- 0 = STOCK (plain single part, no composite); 1..N = saved composites.
      local cur  = state.typePreset[at.id] or 1
      local maxN = (garageAddon.maxPresetsForPart
                    and garageAddon.maxPresetsForPart(cat, partId)) or 1
      if cur > maxN then cur = maxN elseif cur < 0 then cur = 0 end
      local rowW = ui.availableSpaceX()
      local arrowW = 36
      local midW = rowW - arrowW * 2 - 12
      local function setPreset(n)
        if n > maxN then n = 0 elseif n < 0 then n = maxN end
        state.typePreset[at.id] = n
        syncCarPartComposite(at.id)
        autoSave()
      end
      if tunedButton("<##preset", vec2(arrowW, 28), COL.surfaceHi, COL.primaryDim) then
        setPreset(cur - 1)
      end
      ui.sameLine(0, 6)
      pushBtnCol(COL.surface, COL.surface, COL.surface)
      local plabel = (cur <= 0) and "STOCK PART##presetMid"
                     or string.format("PART PRESET %d / %d##presetMid", cur, maxN)
      ui.button(plabel, vec2(midW, 28))
      popBtnCol()
      ui.sameLine(0, 6)
      if tunedButton(">##preset", vec2(arrowW, 28), COL.surfaceHi, COL.primaryDim) then
        setPreset(cur + 1)
      end
    end
  end

  -- ── POSITION sliders (per-type delta, shared by every variant in the category).
  -- Skin-driven types (WHEELS, LIVERY) get a Custom Color UI instead — the
  -- position sliders make no sense for texture-only swaps.
  do
    local t = activeType()
    local isSkin = t and t.kind == "skin"
    if isSkin and t.tintMaterials then
      sectionLabel("CUSTOM COLOR")
      local cc = customColorFor(t.id)
      local label = cc.enabled and "● CUSTOM COLOR ON" or "○ CUSTOM COLOR OFF"
      local base  = cc.enabled and COL.primaryDim or COL.surfaceHi
      if tunedButton(label .. "##ccToggle_" .. t.id,
                     vec2(ui.availableSpaceX(), 22), base, COL.primary) then
        cc.enabled = not cc.enabled
        rebuildAllSkinOverrides()
        autoSave()
      end
      if ui.itemHovered() then
        ui.setTooltip("Tints the texture with the chosen colour. Original details (highlights, normals) stay visible.")
      end
      if cc.enabled then
        ui.dummy(vec2(0, 4))
        local current = rgb(cc.color.r, cc.color.g, cc.color.b)
        local changed = ui.colorPicker("##ccPicker_" .. t.id, current,
                                       ui.ColorPickerFlags.NoAlpha)
        if changed then
          cc.color.r, cc.color.g, cc.color.b = current.r, current.g, current.b
          rebuildAllSkinOverrides()
          autoSave()
        end
      end
    end
    if not isSkin then
      sectionLabel("POSITION")
      local typeId = t and t.id or nil
      local applyToAllInType = function()
        if not typeId then return end
        for _, prt in ipairs(partsByType[typeId] or {}) do
          if loaded[prt.id] then applyTransformToPart(prt) end
        end
        -- Custom (composite) part active for this type: the single part is
        -- hidden, so the sliders must move/scale/tilt the composite instead.
        -- Lightweight reposition (no KN5 reload) keeps slider drags smooth.
        if state.compositeTypes[typeId] and garageAddon
           and garageAddon.repositionCarParts then
          local bx, by, bz, yawDeg, uS, lS, tD = computeCarBase(typeId)
          garageAddon.repositionCarParts(TYPE_TO_CAT[typeId],
            bx, by, bz, yawDeg, uS, lS, tD)
        end
      end

      local function cmSlider(label, axis)
        if not typeId then return end
        ui.setNextItemWidth(-1)
        local off = offsetForType(typeId)
        local cm  = off[axis] * 100
        local new, changed = ui.slider("##" .. axis, cm, -100, 100,
                                        label .. ": %+.1f cm")
        if changed then
          off[axis] = new / 100
          applyToAllInType()
          autoSave()
        end
        if ui.itemHovered() and ui.mouseClicked(ui.MouseButton.Right) then
          off[axis] = 0
          applyToAllInType()
          autoSave()
        end
      end
      cmSlider("X  LEFT/RIGHT", "x")
      cmSlider("Y  DOWN/UP",    "y")
      cmSlider("Z  BACK/FRONT", "z")

      if typeId then
        ui.setNextItemWidth(-1)
        local cur = scaleForType(typeId)
        local newScale, changed = ui.slider("##scale", cur, 0.75, 1.25,
                                             "SCALE: %.3fx")
        if changed then
          state.typeScales[typeId] = newScale
          applyToAllInType()
          autoSave()
        end
        if ui.itemHovered() and ui.mouseClicked(ui.MouseButton.Right) then
          state.typeScales[typeId] = 1.0
          applyToAllInType()
          autoSave()
        end

        ui.setNextItemWidth(-1)
        local curLen = longScaleForType(typeId)
        local newLen, changedLen = ui.slider("##longscale", curLen, 0.5, 2.0,
                                              "SCALE LENGTH: %.3fx")
        if changedLen then
          state.typeLongScale[typeId] = newLen
          applyToAllInType()
          autoSave()
        end
        if ui.itemHovered() and ui.mouseClicked(ui.MouseButton.Right) then
          state.typeLongScale[typeId] = 1.0
          applyToAllInType()
          autoSave()
        end

        ui.setNextItemWidth(-1)
        local curTilt = tiltForType(typeId)
        local newTilt, changedTilt = ui.slider("##tilt", curTilt, -25, 25,
                                                "TILT FWD/BACK: %+.1f°")
        if changedTilt then
          state.typeTilt[typeId] = newTilt
          applyToAllInType()
          autoSave()
        end
        if ui.itemHovered() and ui.mouseClicked(ui.MouseButton.Right) then
          state.typeTilt[typeId] = 0.0
          applyToAllInType()
          autoSave()
        end
      end
    end

    local viewed = viewedPart()
    if not viewed and not isSkin then
      ui.pushStyleColor(ui.StyleColor.Text, COL.textDim)
      ui.textWrapped("Pick a part above — sliders move whichever part is selected.")
      ui.popStyleColor()
    end
  end
  renderShareFooterHint()
  end)  -- STYLE tab

  ui.tabItem("PERFORMANCE", function()
  showActionBar = true
  renderPresetRow()
  ui.dummy(vec2(0, 8))
  -- ── PERFORMANCE
  sectionLabel("PERFORMANCE")
  do
    local function perfSlider(label, field, lo, hi, fmt, default, intMode)
      ui.setNextItemWidth(-1)
      local current = state.perf[field]
      if type(current) ~= "number" then current = default end
      local new, changed = ui.slider("##perf_" .. field, current, lo, hi,
                                     label .. ": " .. fmt,
                                     intMode and true or nil)
      if changed and type(new) == "number" then
        if intMode then new = math.floor(new + 0.5) end
        state.perf[field] = new
        autoSave()
      end
      if ui.itemHovered() and ui.mouseClicked(ui.MouseButton.Right) then
        state.perf[field] = default
        autoSave()
      end
    end
    -- TOP SPEED can't go below the car's natural top speed — otherwise we'd
    -- silently cap a fast car. Floor at the estimated stock value, rounded up
    -- to the next 10 km/h. Default also starts at that floor so the slider
    -- doesn't introduce a cap unless the user drags it higher.
    local tsFloor = stockSpecs.topSpeed and math.ceil(stockSpecs.topSpeed / 10) * 10 or 100
    if (state.perf.topSpeed or 0) < tsFloor then state.perf.topSpeed = tsFloor end
    perfSlider("TOP SPEED", "topSpeed", tsFloor, 1000, "%.0f km/h", tsFloor, true)
    perfSlider("ACCEL",     "accel",    100, 1000, "%.0f%%",    PERF_DEFAULT.accel,    true)
    perfSlider("WEIGHT",    "weight", -500,  500,  "%+d kg",    PERF_DEFAULT.weight,   true)
    perfSlider("GRIP",      "grip",   -0.5,  0.5,  "%+.2f",     PERF_DEFAULT.grip,     false)

    -- Car-part physics toggle — attached parts add weight + grip when on.
    ui.dummy(vec2(0, 2))
    local label = state.partPhysics and "● CAR PART PHYSICS ON" or "○ CAR PART PHYSICS OFF"
    local base  = state.partPhysics and COL.primaryDim or COL.surfaceHi
    if tunedButton(label .. "##partPhysicsToggle",
                   vec2(ui.availableSpaceX(), 22), base, COL.primary) then
      state.partPhysics = not state.partPhysics
      savePartPhysicsPref()
      appliedPerf.weight = nil   -- force re-apply on the next update
      appliedPerf.grip   = nil
    end
    if ui.itemHovered() then
      ui.setTooltip("Attached body parts contribute extra weight and grip to the car when this is on. Each part's contribution is set in parts.lua.")
    end
  end

  -- ── PERFORMANCE INFO (stock specs + projected values + live readout)
  sectionLabel("PERFORMANCE INFO")
  do
    ui.pushStyleColor(ui.StyleColor.Text, COL.textDim)
    local car = ac.getCar(0)

    if stockSpecs.maxHp then
      ui.text(string.format("Stock: %.0f hp @ %.0f rpm | %.0f Nm @ %.0f rpm",
                            stockSpecs.maxHp, stockSpecs.maxHpRpm,
                            stockSpecs.maxTorque, stockSpecs.maxTorqueRpm))
    else
      ui.text("Stock: power curve not readable for this car.")
    end

    local stockMass    = stockSpecs.mass or (car and car.mass) or 0
    local partsContrib = sumPartPhysics()
    local effMass      = stockMass + (state.perf.weight or 0) + partsContrib.weight
    if partsContrib.weight ~= 0 then
      ui.text(string.format("Mass: %.0f kg (stock %.0f, ballast %+.0f, parts %+.0f)",
                            effMass, stockMass, state.perf.weight or 0, partsContrib.weight))
    else
      ui.text(string.format("Mass: %.0f kg (stock %.0f, ballast %+.0f)",
                            effMass, stockMass, state.perf.weight or 0))
    end

    local effGrip = (state.perf.grip or 0) + partsContrib.grip
    if partsContrib.grip ~= 0 then
      ui.text(string.format("Grip: %+.3f (slider %+.2f, parts %+.3f)",
                            effGrip, state.perf.grip or 0, partsContrib.grip))
    end

    ui.text(string.format("Top-speed cap: %.0f km/h", state.perf.topSpeed or 0))
    local boostMs2 = accelPctToMs2(state.perf.accel)
    if boostMs2 > 0 then
      local capMs = (state.perf.topSpeed or 0) / 3.6
      local t     = capMs / boostMs2
      ui.text(string.format("0 → cap: %.1f s (ACCEL %.0f%% ≈ %.1f m/s²)",
                            t, state.perf.accel or 100, boostMs2))
    else
      ui.text("0 → cap: boost off (ACCEL at 100%)")
    end

    -- Live state — proves the boost is firing
    if car then
      local speed = car.speedKmh or 0
      local gas   = car.gas or 0
      local boosting = boostMs2 > 0 and gas > 0 and (car.gear or 0) > 0
                       and speed < (state.perf.topSpeed or 0)
      ui.text(string.format("Live: %.0f km/h | gas %.0f%% | boost %s",
                            speed, gas * 100, boosting and "ON" or "off"))
      if boosting then
        ui.text(string.format("       F = %.0f N (%.1f kN)",
                              lastBoostForce, lastBoostForce / 1000))
        if lastBoostDir then
          ui.text(string.format("       dir = (%.2f, %.2f, %.2f)",
                                lastBoostDir.x or 0,
                                lastBoostDir.y or 0,
                                lastBoostDir.z or 0))
        end
      end
    end
    ui.popStyleColor()
  end
  renderShareFooterHint()
  end)  -- PERFORMANCE tab

  if garageAddon then
    ui.tabItem("GARAGE", function()
      garageAddon.renderTab()
      renderShareFooterHint()
    end)
  end
  ui.tabItem("SHARE", function() renderShareTab() end)
  -- DEBUG tab hidden from users. Code kept intact — flip `false` to `true`
  -- to bring the tab back for development.
  if garageAddon and false then
    ui.tabItem("DEBUG",  function() renderDebugTab() end)
  end
  end)  -- tabBar

  if garageAddon and garageAddon.notifyTuning then garageAddon.notifyTuning() end

  -- The car-action row + ONLINE block render only when an opt-in tab has
  -- set showActionBar — currently STYLE and PERFORMANCE.
  if showActionBar then
  -- ── Action buttons
  ui.dummy(vec2(0, 8))
  do
    local btnW = (ui.availableSpaceX() - 8) * 0.5
    if tunedButton("QUICK SAVE", vec2(btnW, 32), COL.primaryDim, COL.primary) then
      if state.presetIdx == 0 then
        addPreset()
        showToast("Created '" .. state.presets[state.presetIdx].name .. "' & saved",
                  COL.primary)
      else
        cacheToPreset(); savePresets()
        showToast("Saved to preset", COL.primary)
      end
    end
    if ui.itemHovered() then
      ui.setTooltip("Save only for now. Will be overwritten on closing the session unless saved to car.")
    end

    ui.sameLine(0, 8)
    if tunedButton("SAVE TO CAR", vec2(btnW, 32), COL.accentDim, COL.accent) then
      local ok, err = exportToCar()
      if ok then showToast("Saved to car ext_config", COL.accent)
      else showToast("Save failed: " .. tostring(err), COL.danger) end
    end
    if ui.itemHovered() then
      ui.setTooltip("Save changes to car (ext_config.ini). Persists across game restarts.")
    end
  end

  -- ── ONLINE multiplayer sync (only visible during an online race; sync is
  --    pointless in singleplayer and pollutes the layout for no reason).
  if online.status().online then
  ui.dummy(vec2(0, 4))
  sectionLabel("ONLINE")
  do
    local stat = online.status()
    local toggleW = math.floor(ui.availableSpaceX() * 0.45)
    local syncW   = ui.availableSpaceX() - toggleW - 6

    local label = stat.enabled and "● ONLINE ON" or "○ ONLINE OFF"
    local base  = stat.enabled and COL.primaryDim or COL.surfaceHi
    if tunedButton(label .. "##onlineToggle", vec2(toggleW, 22), base, COL.primary) then
      online.setEnabled(not stat.enabled)
      ac.storage["tg_onlineEnabled"] = stat.enabled and "false" or "true"
      showToast(stat.enabled and "Online sync paused" or "Online sync enabled",
                stat.enabled and COL.textDim or COL.primary)
    end
    if ui.itemHovered() then
      ui.setTooltip("Broadcast your tuning over chat (hidden from chat UI), and load other players' setups onto their cars.")
    end

    ui.sameLine(0, 6)
    local syncEnabled = stat.enabled and stat.online
    pushBtnCol(syncEnabled and COL.accentDim or COL.surfaceHi,
               syncEnabled and COL.accent    or COL.surfaceHi)
    if ui.button("SYNC NOW##onlineSync", vec2(syncW, 22)) and syncEnabled then
      online.manualSync()
      showToast("Asked everyone for their setup", COL.accent)
    end
    popBtnCol()
    if ui.itemHovered() then
      if not stat.online then
        ui.setTooltip("Only works in online races.")
      else
        ui.setTooltip("Broadcast our setup and request everyone else's.")
      end
    end

    -- One-line status
    local msg
    if not stat.enabled then msg = "Sync paused"
    elseif stat.queued then msg = "Queued broadcast…"
    else msg = "Sync live" end
    ui.pushStyleColor(ui.StyleColor.Text, COL.textDim)
    ui.text(msg)
    ui.popStyleColor()
  end
  end  -- if online.status().online

  ui.dummy(vec2(0, 6))
  if tunedButton("RESET", vec2(-1, 26), COL.surfaceHi, COL.danger) then
    -- Detach every slot, hide every loaded part, zero out tuning.
    state.partSlot = {}
    state.typeOffsets = {}
    state.typeScales  = {}
    state.typeLongScale = {}
    state.typeTilt    = {}
    state.typePreset  = {}
    state.compositeTypes = {}
    state.customColor = {}
    pcall(applyAllComposites)  -- despawn any composites now that slots are empty
    rebuildAllSkinOverrides()  -- detach any active skin overrides
    state.perf.topSpeed = PERF_DEFAULT.topSpeed
    state.perf.accel    = PERF_DEFAULT.accel
    state.perf.weight   = PERF_DEFAULT.weight
    state.perf.grip     = PERF_DEFAULT.grip
    state.lights.headlight.enabled = false
    state.lights.underbody.enabled = false
    applyLights()
    hideAllLoaded()
    autoSave()
    showToast("Reset — all parts detached", COL.textDim)
  end
  if ui.itemHovered() then
    ui.setTooltip("Detach every part and clear performance.")
  end
  end  -- if showActionBar

  -- Toast
  if toast.time > 0 then
    toast.time = toast.time - dt
    ui.dummy(vec2(0, 4))
    ui.pushStyleColor(ui.StyleColor.Text, toast.color)
    ui.textWrapped(toast.msg)
    ui.popStyleColor()
  end

  ui.endGroup()
  ui.popStyleColor(16)

  -- Make sure anything in a slot is loaded (handles preset apply after init).
  if initialised then loadAllSlotted() end

  -- Fullscreen overlay used by the PC editor: PC-AREA box, preview-pane
  -- box, and the live cam2 image of the part being edited.
  if garageAddon and garageAddon.shouldDrawPcOverlay
     and garageAddon.shouldDrawPcOverlay() then
    local uiState = ac.getUI()
    local size = uiState and uiState.windowSize
    if size then
      ui.transparentWindow("ezyGaragePcOverlay",
        vec2(0, 0), size, true, true, function()
          garageAddon.renderPcOverlay()
        end)
    end
  end
end

--------------------------------------------------------------------------------
-- Live physics override (Performance Tuning)
--------------------------------------------------------------------------------
-- (lastPartPhysics, lastBoostForce/-Dir, appliedPerf and SHOWROOM_FOV are
-- declared near the applyLights forward decl so earlier code sees them as
-- upvalues.)

function script.update(dt)
  ensureInit()
  if not initialised then return end

  online.update(dt)
  pollAutoShot(dt)
  -- GARAGE tab buttons queue actions on the addon side; consume + dispatch.
  if garageAddon and garageAddon.consumePendingGarageAction then
    local act = garageAddon.consumePendingGarageAction()
    if act == "upload" then
      uploadGaragePreset()
    elseif act == "download" then
      ui.modalPrompt(
        "Download garage preset",
        "Paste a garage build ID (e.g. abc123) or a garage JSON.",
        "",
        function(value)
          if not value or value == "" then return end
          downloadGaragePreset(value)
        end,
        true)
    end
  end
  if garageAddon and garageAddon.update then garageAddon.update(dt) end

  if not (physics and physics.allowed and physics.allowed()) then return end
  local car = ac.getCar(0); if not car then return end

  local p = state.perf
  local partsBonus = sumPartPhysics()
  lastPartPhysics = partsBonus
  local effWeight  = (p.weight or 0) + partsBonus.weight
  local effGrip    = (p.grip   or 0) + partsBonus.grip

  if appliedPerf.weight ~= effWeight then
    physics.setCarBallast(0, effWeight)
    appliedPerf.weight = effWeight
  end

  if appliedPerf.grip ~= effGrip then
    physics.setGripDecrease(0, ac.Wheel.All, -effGrip)
    appliedPerf.grip = effGrip
  end

  -- Boost force: push the car forward at the player's chosen m/s² until it
  -- hits the top-speed cap. The force is applied at the body's centre of mass
  -- so it bypasses tyre grip — wheels can't spin out a force that doesn't go
  -- through them. Throttle scales the magnitude so the pedal still matters.
  lastBoostForce = 0
  -- Only boost when actually trying to drive forward: gear > 0. Neutral (0)
  -- and reverse (-1) should not get pushed forward by the booster.
  local boostMs2 = accelPctToMs2(p.accel)
  if boostMs2 > 0 and car.gas and car.gas > 0
     and (car.gear or 0) > 0 then
    local speedKmh = car.speedKmh or 0
    if speedKmh < (p.topSpeed or 0) then
      local mass    = (car.mass or 1200) + (p.weight or 0)
      local fwd     = car.look
      if fwd then
        -- Empirically the addForce arg is treated as a per-frame impulse-like
        -- value; not multiplying by dt gives an obvious effect.
        local force_N = mass * boostMs2 * car.gas
        local pos     = car.position or vec3(0, 0, 0)
        pcall(function()
          physics.addForce(0, pos, false, fwd * force_N, false, -1)
        end)
        lastBoostForce = force_N
        lastBoostDir   = fwd
      end
    end
  end
end

--------------------------------------------------------------------------------
-- Camera auto-focus
--------------------------------------------------------------------------------
local SHOWROOM_OFFSET_RATIO = vec3(0.7, 0.5, -0.7)  -- fallback if a type omits it
local LERP_RATE             = 0.92                  -- a touch slower → smoother swoop

local function cameraOffsetForType(t)
  if t and t.cameraOffset then return t.cameraOffset end
  return SHOWROOM_OFFSET_RATIO
end

computeFocusTarget = function()  -- assigns to the forward-declared local up top
  -- PC view from the garage addon takes precedence — it overrides whichever
  -- tuning view would otherwise be active.
  if garageAddon and garageAddon.computePcCameraTarget then
    local p, l = garageAddon.computePcCameraTarget()
    if p and l then return p, l end
  end

  local t = activeType()
  if not t then return nil end

  local car = ac.getCar(0)
  if not car or not car.bodyTransform then return nil end

  -- Precedence: user runtime override (SAVE CAM) > parts.lua camera
  -- (explicit pos+look) > parts.lua cameraOffset (ratio, auto-fit to AABB).
  local explicit = nil
  local userOv = state.camOverrides and state.camOverrides[t.id]
  if userOv and userOv.pos and userOv.look then
    explicit = userOv
  elseif t.camera and t.camera.position and t.camera.look then
    explicit = { pos = t.camera.position, look = t.camera.look }
  end
  if explicit then
    local p = explicit.pos
    local l = explicit.look
    local posLocal  = vec3(p.x or 0, p.y or 0, p.z or 0)
    local lookLocal = vec3(l.x or 0, l.y or 0, l.z or 1)
    local camPos  = car.bodyTransform:transformPoint(posLocal)
    local lookDir = car.bodyTransform:transformVector(lookLocal):clone():normalize()
    return camPos, lookDir
  end

  local ratio = cameraOffsetForType(t)

  -- Look at the viewed part if loaded; otherwise frame the type's default
  -- offset (so cycling TYPE swings the camera even if the slot is NONE).
  local part = viewedPart()
  local ref = part and loaded[part.id] or nil

  local centerWorld, distance

  if ref then
    local worldT = ref:getWorldTransformationRaw()
    if worldT then
      local aabbMin, aabbMax, count = ref:getLocalAABB()
      if count and count > 0 and aabbMin and aabbMax then
        local centerLocal = (aabbMin + aabbMax) * 0.5
        local size  = aabbMax - aabbMin
        local maxDim = math.max(size.x, math.max(size.y, size.z))
        distance = math.max(1.4, maxDim * 2.4)
        centerWorld = worldT:transformPoint(centerLocal)
      end
    end
  end

  if not centerWorld then
    -- No loaded part: aim at where the type expects its parts to live.
    local typeOff = (t and t.defaultOffset) or vec3(0, 0, 0)
    centerWorld = car.bodyTransform:transformPoint(typeOff)
    distance = 2.5
  end

  local offsetWorld = car.bodyTransform:transformVector(ratio * distance)
  local camPos  = centerWorld + offsetWorld
  local lookDir = (centerWorld - camPos):normalize()
  return camPos, lookDir
end

function script.draw3D_Transparent()
  -- Garage addon's 3D world-space gizmos run FIRST and unconditionally —
  -- otherwise the early-return below skips them whenever the tuning camera
  -- isn't active, which would hide the part / cam2 handles exactly when
  -- the user needs them to position things in free-cam.
  if garageAddon and garageAddon.draw3D then
    pcall(function() garageAddon.draw3D() end)
  end

  local dt = ac.getDeltaT()
  windowHeartbeat = math.max(0, windowHeartbeat - dt)
  local windowAlive = windowHeartbeat > 0
  -- PC mode overrides the CAM toggle: even if the user has CAM turned off,
  -- entering PC view should still drive the camera. It also drives the
  -- camera without windowAlive — in TrafficTool walking mode the tuning
  -- window stops rendering, but the PC view (proximity) must still swing.
  local pcActive = garageAddon and garageAddon.isPcActive
                   and garageAddon.isPcActive()
  -- On foot (TrafficTool walking mode) the camera is driven directly by
  -- pc.updateWalkCamera via ac.setCameraPosition. Grabbing the camera here
  -- would stack a grabbed camera on top of TrafficTool's free camera and
  -- the two don't compose — so skip the grab entirely while on foot.
  local onFoot = garageAddon and garageAddon.isOnFoot
                 and garageAddon.isOnFoot()
  local wantActive  = ((cam.enabled and windowAlive) or pcActive)
                      and initialised and not onFoot
                      and not share.suppressCam   -- auto-shot temporarily
                                                   -- releases our grab so F5
                                                   -- orbit shows the car

  -- DEBUG: log the camera-decision inputs every 0.3 s (rolling) so the
  -- walking-mode swing can be diagnosed from the log file.
  dbgCamT = dbgCamT + dt
  if dbgCamT >= 0.3 then
    dbgCamT = 0
    local tp = computeFocusTarget()
    dbgCamLines[#dbgCamLines + 1] = string.format(
      "[t=%.1f] pcActive=%s wantActive=%s camRef=%s target=%s share=%.3f "
      .. "winAlive=%s init=%s",
      os.clock(), tostring(pcActive), tostring(wantActive),
      tostring(cam.ref ~= nil), tostring(tp ~= nil), cam.share or -1,
      tostring(windowAlive), tostring(initialised))
    while #dbgCamLines > 40 do table.remove(dbgCamLines, 1) end
    pcall(function() io.save(DBG_CAM_FILE, table.concat(dbgCamLines, "\n")) end)
  end

  if not wantActive and not cam.ref then return end

  if wantActive and not cam.ref then
    cam.ref = ac.grabCamera("TuningGarage")
    if not cam.ref then return end
    cam.share        = 0
    cam.ref.ownShare = 0
    cam.position     = nil
    cam.look         = nil
  end
  if not cam.ref then return end

  if wantActive then
    local targetPos, targetLook = computeFocusTarget()
    if targetPos and targetLook then
      if cam.position == nil then
        cam.position = targetPos:clone()
        cam.look     = targetLook:clone()
      else
        cam.position = math.applyLag(cam.position, targetPos,  LERP_RATE, dt)
        cam.look     = math.applyLag(cam.look,     targetLook, LERP_RATE, dt)
      end
      cam.ref.transform.position = cam.position
      cam.ref.transform.look     = cam.look:clone():normalize()
      cam.ref.transform.up       = vec3(0, 1, 0)
      cam.ref.fov                = SHOWROOM_FOV
    end
  end

  cam.share = math.applyLag(cam.share, wantActive and 1 or 0, LERP_RATE, dt)
  cam.ref.ownShare = cam.share

  -- Release the grab once it has faded out — or immediately on foot, so the
  -- addon's own walking-mode grab can take the camera without a conflict.
  if (not wantActive and cam.share < 0.005) or onFoot then
    cam.ref:dispose()
    cam.ref      = nil
    cam.position = nil
    cam.look     = nil
  end

  -- Tell the garage addon whether we currently hold a grabbed camera. While
  -- we do, sim.cameraMode reports 6 (Free), and the addon's walking-mode
  -- detection MUST treat that as "our grab", not "TrafficTool walking" —
  -- otherwise GO TO PC swings get killed mid-animation by the on-foot
  -- proximity logic.
  if garageAddon and garageAddon.setOurCamGrab then
    pcall(function() garageAddon.setOurCamGrab(cam.ref ~= nil) end)
  end
end
