-- Tuning Garage addon for Ezy's Car Tuner
--
-- Optional add-on. When present, the main app picks it up via require() and
-- adds a "GARAGE" tab. The addon spawns a static 3D garage model around the
-- player's car while the tuning window is open and swaps it for an animated
-- variant (door opening) once the player starts driving away. The main app's
-- window auto-closes once the player has driven a bit.
--
-- Files (drop into <appfolder>/addons/tuning_garage/):
--   garage.lua                       this file
--   ezy_tuning_garage.kn5            static garage (closed door)
--   ezy_tuning_garage_open.kn5       animated garage (door opens)
--   tg_tuning_garage_open.ksanim     door-opening animation
--   ext_config.ini                   emissive lamps + ceiling lights

local M = {}

local pc = require("addons.tuning_garage.pc")

local KN5_STATIC    = "addons/tuning_garage/ezy_tuning_garage.kn5"
local KN5_OPEN      = "addons/tuning_garage/ezy_tuning_garage_open.kn5"
local KSANIM_OPEN   = "addons/tuning_garage/tg_tuning_garage_open.ksanim"

local SK_ENABLED = "ezy_garage_enabled"

local DEFAULT_LIFT_Y     = 0.85  -- fixed offset so the floor sits flush with the car
local CLOSE_WINDOW_DIST  = 0.1   -- m; auto-close the tuning window past this
local SWAP_DIST          = 1.0   -- m; swap static → animated (door opens) past this
local DESPAWN_DIST       = 14.0  -- m; tear the whole garage down past this
local ANIM_DURATION      = 2.0   -- s; door-open animation length
local TUNING_HEARTBEAT   = 0.5   -- s; window-active grace period for the heartbeat

local state = {
  enabled       = true,
  variant       = nil,        -- "static" | "open" | nil
  ref           = nil,        -- currently spawned ac.SceneReference
  spawnPos      = nil,        -- vec3 world pos where the static spawned
  spawnLook     = nil,        -- vec3 horizontal forward vector at spawn time
  pendingLoad   = false,
  animProgress  = 0,
  lastTuningT   = -1e9,
  wasTuning     = false,
  gone          = false,
  windowClosed  = false,      -- did we already auto-close the window this session
  lights        = {},
}

--------------------------------------------------------------------------------
-- Storage
--------------------------------------------------------------------------------
local function loadStored()
  local e = ac.storage[SK_ENABLED]
  if e == "false" then state.enabled = false end
end

local function saveStored()
  ac.storage[SK_ENABLED] = state.enabled and "true" or "false"
end

--------------------------------------------------------------------------------
-- Despawn helpers
--------------------------------------------------------------------------------
local function disposeAttachments()
  for _, l in ipairs(state.lights) do pcall(function() l:dispose() end) end
  state.lights = {}
end

-- Tear down just the visible model + its attached colliders / lights.
-- spawnPos / spawnLook stay intact so a swap can keep using them.
local function despawnRef()
  disposeAttachments()
  pcall(function() pc.onGarageDespawn() end)
  if state.ref then
    pcall(function() state.ref:dispose() end)
    state.ref = nil
  end
  state.variant      = nil
  state.animProgress = 0
  state.pendingLoad  = false
end

-- Full despawn — also forgets the spawn position so the next tuning session
-- starts fresh wherever the player is then.
local function despawn()
  despawnRef()
  state.spawnPos  = nil
  state.spawnLook = nil
end

--------------------------------------------------------------------------------
-- Ceiling light setup (rebuilt every time a new variant loads)
--------------------------------------------------------------------------------
local function makeCeilingLight()
  local light = ac.LightSource(ac.LightType.Regular)
  light:linkTo(state.ref)
  light.direction         = vec3(0, -1, 0)
  light.color             = rgb(4.0, 3.5, 2.8)
  light.range             = 10
  light.spot              = 140
  light.spotSharpness     = 0.4
  light.fadeAt            = 7
  light.fadeSmooth        = 2.5
  light.affectsCars       = true
  light.showInReflections = true
  return light
end

local function setupLights()
  if not state.ref then return end
  local all = state.ref:findMeshes("?")
  if not all then return end

  local lightsFound = 0
  for _, mesh in ipairs(all) do
    local n = mesh:name() or ""
    if n:lower():find("light", 1, true) then
      local centre = mesh:boundingSphere(1)
      if centre then
        local light = makeCeilingLight()
        light.position = vec3(centre.x, centre.y - 0.2, centre.z)
        state.lights[#state.lights + 1] = light
        lightsFound = lightsFound + 1
      end
    end
  end

  if lightsFound == 0 then
    local bbox = state.ref:getLocalAABB()
    if bbox and bbox.min and bbox.max then
      local cx   = (bbox.min.x + bbox.max.x) * 0.5
      local topY = bbox.max.y - 0.4
      local lenZ = bbox.max.z - bbox.min.z
      local zFront = bbox.min.z + lenZ * 0.3
      local zBack  = bbox.min.z + lenZ * 0.7
      for _, z in ipairs({ zFront, zBack }) do
        local light = makeCeilingLight()
        light.position = vec3(cx, topY, z)
        state.lights[#state.lights + 1] = light
      end
    end
  end
end

--------------------------------------------------------------------------------
-- Spawn / swap
--------------------------------------------------------------------------------
local function applyTransform(ref)
  if state.spawnLook then
    pcall(function()
      ref:setOrientation(vec3(-state.spawnLook.x, 0, -state.spawnLook.z),
                         vec3(0, 1, 0))
    end)
  end
  if state.spawnPos then
    pcall(function()
      ref:setPosition(vec3(
        state.spawnPos.x,
        state.spawnPos.y + DEFAULT_LIFT_Y,
        state.spawnPos.z))
    end)
  end
end

local function brightenLampMeshes(ref)
  pcall(function()
    local lights = ref:findMeshes("lights")
    if lights and lights:size() > 0 then
      lights:setMaterialProperty("ksEmissive", rgb(8, 7, 6))
    end
  end)
end

local function loadVariant(kn5Path, variantName, onLoaded)
  if state.pendingLoad then return end
  local parent = ac.findNodes("trackRoot:yes")
  if not parent or parent:size() == 0 then
    parent = ac.findNodes("staticRoot:yes")
  end
  if not parent or parent:size() == 0 then return end

  state.pendingLoad = true
  parent:loadKN5Async(kn5Path, function(err, ref)
    state.pendingLoad = false
    if err or not ref then return end
    state.ref     = ref
    state.variant = variantName
    applyTransform(ref)
    brightenLampMeshes(ref)
    pcall(setupLights)
    pcall(function() pc.onGarageSpawned(ref) end)
    if onLoaded then pcall(onLoaded) end
  end)
end

local function captureSpawnFromCar()
  local car = ac.getCar(0)
  if not car or not car.position then return false end
  state.spawnPos = vec3(car.position.x, car.position.y, car.position.z)
  state.spawnLook = nil
  if car.look then
    local fx, fz = car.look.x, car.look.z
    local len = math.sqrt(fx * fx + fz * fz)
    if len > 1e-4 then
      state.spawnLook = vec3(fx / len, 0, fz / len)
    end
  end
  return true
end

local function spawnStatic()
  if state.ref or state.pendingLoad then return end
  if not state.spawnPos then
    if not captureSpawnFromCar() then return end
  end
  loadVariant(KN5_STATIC, "static")
end

-- Load the open variant *while keeping the static visible*, then swap when
-- the load completes. Avoids the moment-of-blank that an async dispose-then-
-- load creates with a 50 MB KN5.
local function swapToOpen()
  if state.pendingLoad then return end
  local parent = ac.findNodes("trackRoot:yes")
  if not parent or parent:size() == 0 then
    parent = ac.findNodes("staticRoot:yes")
  end
  if not parent or parent:size() == 0 then return end

  state.pendingLoad = true
  parent:loadKN5Async(KN5_OPEN, function(err, openRef)
    state.pendingLoad = false
    if err or not openRef then return end

    -- Dispose old colliders / lights first; they belong to the static.
    disposeAttachments()
    pcall(function() pc.onGarageDespawn() end)
    if state.ref then pcall(function() state.ref:dispose() end) end

    state.ref          = openRef
    state.variant      = "open"
    state.animProgress = 0
    applyTransform(openRef)
    brightenLampMeshes(openRef)
    pcall(setupLights)
    pcall(function() pc.onGarageSpawned(openRef) end)
  end)
end

--------------------------------------------------------------------------------
-- Public API
--------------------------------------------------------------------------------
function M.init()
  loadStored()
  pcall(pc.init)
end

-- Hooks consumed by the main app:
--   computePcCameraTarget: route the camera while PC view is active
--   isPcActive: keep CAM toggle-state independent of the PC view
--   shouldDrawPcOverlay / renderPcOverlay: fullscreen overlay hosting the
--     PC AREA editor, preview-pane editor, and the live cam2 preview image.
function M.computePcCameraTarget() return pc.computeCameraTarget() end
function M.isPcActive()            return pc.isActive()            end
function M.isOnFoot()              return pc.isOnFoot()            end
function M.setOurCamGrab(b)        pc.setOurCamGrab(b)             end
function M.getCarPresetData()      return pc.getCarPresetData()    end
function M.setCarPresetData(c)     return pc.setCarPresetData(c)   end
function M.getGarageUploadData()   return pc.getGarageUploadData() end
function M.isGarageSpawned()       return pc.isGarageSpawned()     end
function M.applyGarageStateExport(d) return pc.applyGarageStateExport(d) end
function M.getGarageShotCamWorld() return pc.getGarageShotCamWorld() end
function M.getGarageAdditionalCams() return pc.getGarageAdditionalCams() end
function M.refreshExportedState()   return pc.refreshExportedState()   end
function M.setCarShotsForExport(d)  return pc.setCarShotsForExport(d)  end
function M.renderDebugSection()     return pc.renderDebugSection()     end
function M.acceptDownloadedGarage(d) return pc.acceptDownloadedGarage(d) end
function M.consumePendingGarageAction() return pc.consumePendingGarageAction() end
function M.shouldDrawPcOverlay()   return pc.shouldDrawOverlay()   end
function M.renderPcOverlay()       pc.renderOverlay()              end
function M.draw3D()                pc.draw3D()                     end

-- Carparts editor preset, surfaced for the main app's preset toggle.
function M.getEditorPreset()       return pc.getEditorPreset()     end
function M.maxPresets()            return pc.currentMaxPresets()   end
function M.cycleEditorPreset(dir)  pc.cycleEditorPreset(dir)       end
function M.applyPartToCar(cat, partId, preset, bx, by, bz, byaw, uScale, longS, tiltDeg)
  return pc.applyPartToCar(cat, partId, preset, bx, by, bz, byaw, uScale, longS, tiltDeg)
end
function M.repositionCarParts(cat, bx, by, bz, byaw, uScale, longS, tiltDeg)
  return pc.repositionCarParts(cat, bx, by, bz, byaw, uScale, longS, tiltDeg)
end
function M.maxPresetsForPart(cat, partId) return pc.maxPresetsForPart(cat, partId) end
function M.clearCarPartsFor(cat)   pc.clearCarPartsFor(cat)        end
function M.consumePendingCompositeSync() return pc.consumePendingCompositeSync() end
function M.getComposite(cat, partId, preset) return pc.getComposite(cat, partId, preset) end
function M.spawnRemoteComposite(carIdx, cat, pid, parts, bx, by, bz, byaw, uScale, longS, tiltDeg)
  return pc.spawnRemoteComposite(carIdx, cat, pid, parts, bx, by, bz, byaw, uScale, longS, tiltDeg)
end

function M.notifyTuning()
  state.lastTuningT = os.clock()
end

function M.update(dt)
  -- World-click → screen UV mapping. Runs every frame regardless of the
  -- garage state below; pc.handleWorldClick handles the "no garage" case
  -- internally.
  pcall(function() pc.handleWorldClick() end)

  -- Proximity trigger: enter / leave the PC view by walking up to it in
  -- TrafficTool walking mode. No-op when not on foot or no garage.
  pcall(function() pc.updateProximity(dt) end)

  -- Walking-mode camera override. Must run after updateProximity (needs the
  -- fresh state.onFoot) and is intended to land after TrafficTool's own
  -- per-frame ac.setCameraPosition — see pc.updateWalkCamera.
  pcall(function() pc.updateWalkCamera(dt) end)

  -- Hold an arrow key to leave the PC view.
  pcall(function() pc.updateExitKey(dt) end)

  if not state.enabled then
    despawn()
    state.gone = false
    -- Auto-close-on-drive-away works without the garage too. There is no
    -- garage spawnPos to measure from, so the reference is the car position
    -- captured when the tuning window (re)opened — thresholds and the
    -- velocity gate mirror the enabled path below.
    local tuningNow = (os.clock() - state.lastTuningT) < TUNING_HEARTBEAT
    if tuningNow and not state.wasTuning then
      state.windowClosed = false
      state.noGarageRefPos = nil
    end
    state.wasTuning = tuningNow
    if not tuningNow then
      state.noGarageRefPos = nil
    elseif not state.windowClosed then
      local c = ac.getCar(0)
      if c and c.position then
        if not state.noGarageRefPos then
          state.noGarageRefPos = c.position:clone()
        else
          local dx = c.position.x - state.noGarageRefPos.x
          local dy = c.position.y - state.noGarageRefPos.y
          local dz = c.position.z - state.noGarageRefPos.z
          local d2 = dx * dx + dy * dy + dz * dz
          if d2 > (CLOSE_WINDOW_DIST * CLOSE_WINDOW_DIST)
             and (c.speedKmh or 0) > 0.5 then
            pcall(function() ac.setWindowOpen("main", false) end)
            state.windowClosed = true
          end
        end
      end
    end
    return
  end

  local tuning = (os.clock() - state.lastTuningT) < TUNING_HEARTBEAT
  -- Rising edge: window reopened. Allow a fresh spawn and a new auto-close.
  if tuning and not state.wasTuning then
    state.gone = false
    state.windowClosed = false
  end
  state.wasTuning = tuning

  -- Distance-driven state transitions. Three thresholds, all measured from
  -- the position the static was first spawned at:
  --   > 0.1 m → auto-close the tuning window (you're driving)
  --   > 1 m   → swap static for the animated open-door variant
  --   > 14 m  → tear the whole garage down (and close the window for good)
  if state.spawnPos then
    local c = ac.getCar(0)
    if c and c.position then
      local dx = c.position.x - state.spawnPos.x
      local dy = c.position.y - state.spawnPos.y
      local dz = c.position.z - state.spawnPos.z
      local d2 = dx * dx + dy * dy + dz * dz

      if d2 > (DESPAWN_DIST * DESPAWN_DIST) then
        despawn()
        state.gone = true
        -- Final close: this session is over for real. The 0.1 m close above
        -- only hides the window for the active drive-away; here we make sure
        -- it stays closed once the garage itself is gone.
        pcall(function() ac.setWindowOpen("main", false) end)
        state.windowClosed = true
        return
      end

      -- Auto-close only fires when the car is actually moving. Sitting at
      -- the PC the car can drift a few centimetres over a minute from idle
      -- physics, which used to cross the 0.1 m threshold and force-close the
      -- window. Require a real velocity so a parked car never triggers it.
      local speed = (c.speedKmh or 0)
      if not state.windowClosed
         and d2 > (CLOSE_WINDOW_DIST * CLOSE_WINDOW_DIST)
         and speed > 0.5 then
        pcall(function() ac.setWindowOpen("main", false) end)
        state.windowClosed = true
      end

      if state.variant == "static" and d2 > (SWAP_DIST * SWAP_DIST) then
        swapToOpen()
      end
    end
  end

  -- First spawn for this tuning session.
  if not state.ref and not state.pendingLoad and tuning and not state.gone then
    spawnStatic()
  end

  -- Drive the door-opening animation while the animated variant is up.
  if state.variant == "open" and state.ref then
    if state.animProgress < 1 then
      state.animProgress = math.min(1, state.animProgress + dt / ANIM_DURATION)
    end
    -- Calling setAnimation every frame with the clamped value keeps the
    -- door frozen on the last frame once we've reached the end.
    pcall(function() state.ref:setAnimation(KSANIM_OPEN, state.animProgress) end)
  end
end

function M.renderTab()
  local label = state.enabled and "● GARAGE ENABLED" or "○ GARAGE DISABLED"
  if ui.button(label .. "##garageToggle", vec2(ui.availableSpaceX(), 26)) then
    state.enabled = not state.enabled
    if not state.enabled then despawn() end
    state.gone = false
    saveStored()
  end
  if ui.itemHovered() then
    ui.setTooltip("Spawns a customizable garage around the car while the tuning window is open. The garage disappears when you drive out of the gate or close the window.")
  end

  ui.dummy(vec2(0, 6))
  local statusText = "Status: idle"
  if state.variant == "static" then statusText = "Status: parked"
  elseif state.variant == "open"  then
    statusText = state.animProgress < 1
      and string.format("Status: opening door (%d%%)", math.floor(state.animProgress * 100))
      or  "Status: door open"
  elseif state.gone then statusText = "Status: dismissed (return & reopen window)"
  end
  ui.text(statusText)

  pc.renderTabSection()
end

return M
