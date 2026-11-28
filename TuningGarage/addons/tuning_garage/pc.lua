-- PC interaction for the Tuning Garage addon.
--
-- Click regions are defined in UV space on the Screen material. Clicking
-- anywhere on the actual screen mesh in the 3D world — from any camera
-- angle, in any mode — does a raycast, reads the UV at the hit point, and
-- triggers the matching menu transition. Resolution-independent and
-- camera-independent.
--
-- The Tuning tab hosts a small WYSIWYG UV editor: the screen's PNG is
-- rendered as an image and the click regions can be dragged and resized
-- on top of it.

local M = {}

local TEX_DIR = "addons/tuning_garage/screens"
local SFX_DIR = "addons/tuning_garage/sfx"
local SKIN_DIR = "addons/tuning_garage/skins"
local SCREEN_MATERIAL = "Screen"

-- Garage "Design" skins. Index 1 = Skin A = the garage's default look (no
-- texture swap); 2..10 = Skin B..J, swapping the lights.001 material texture.
local SKINS = {
  nil,
  SKIN_DIR .. "/skin_b.png", SKIN_DIR .. "/skin_c.png",
  SKIN_DIR .. "/skin_d.png", SKIN_DIR .. "/skin_e.png",
  SKIN_DIR .. "/skin_f.png", SKIN_DIR .. "/skin_g.png",
  SKIN_DIR .. "/skin_h.png", SKIN_DIR .. "/skin_i.png",
  SKIN_DIR .. "/skin_j.png",
}
local DESIGN_MATERIAL = "lights.001"  -- garage material the skin swaps

-- Interior objects (garage decoration). Each category has 1+ KN5 variants in
-- data/interior/ named <type>_a.kn5, _b.kn5, ... — the editor cycles them
-- with the arrow keys. "posters" has no KN5: texture-swap built in Phase 3,
-- listed here as a category placeholder so the slot shows up.
local INTERIOR_TYPES  = { "couch", "plant", "fridge", "light",
                          "posters", "pet", "extra" }
local INTERIOR_LABELS = { "COUCHES", "PLANTS", "FRIDGE", "LIGHTS",
                          "POSTERS", "PETS", "EXTRA" }
local INTERIOR_VARIANTS = {
  couch   = { "addons/tuning_garage/data/interior/couch_a.kn5",  "addons/tuning_garage/data/interior/couch_b.kn5",
              "addons/tuning_garage/data/interior/couch_c.kn5",  "addons/tuning_garage/data/interior/couch_d.kn5",
              "addons/tuning_garage/data/interior/couch_e.kn5"  },
  plant   = { "addons/tuning_garage/data/interior/plant_a.kn5",  "addons/tuning_garage/data/interior/plant_b.kn5",
              "addons/tuning_garage/data/interior/plant_c.kn5"  },
  fridge  = { "addons/tuning_garage/data/interior/fridge_a.kn5", "addons/tuning_garage/data/interior/fridge_b.kn5",
              "addons/tuning_garage/data/interior/fridge_c.kn5" },
  light   = { "addons/tuning_garage/data/interior/light_a.kn5",  "addons/tuning_garage/data/interior/light_b.kn5"  },
  posters = {},  -- texture swap, no KN5
  pet     = { "addons/tuning_garage/data/interior/pet_a.kn5",    "addons/tuning_garage/data/interior/pet_b.kn5",
              "addons/tuning_garage/data/interior/pet_c.kn5",    "addons/tuning_garage/data/interior/pet_d.kn5",
              "addons/tuning_garage/data/interior/pet_e.kn5",    "addons/tuning_garage/data/interior/pet_f.kn5",
              "addons/tuning_garage/data/interior/pet_g.kn5",    "addons/tuning_garage/data/interior/pet_h.kn5",
              "addons/tuning_garage/data/interior/pet_i.kn5"    },
  extra   = { "addons/tuning_garage/data/interior/extra_a.kn5",  "addons/tuning_garage/data/interior/extra_b.kn5",
              "addons/tuning_garage/data/interior/extra_c.kn5",  "addons/tuning_garage/data/interior/extra_d.kn5",
              "addons/tuning_garage/data/interior/extra_e.kn5",  "addons/tuning_garage/data/interior/extra_f.kn5",
              "addons/tuning_garage/data/interior/extra_g.kn5"  },
}
-- Per-slot click guard: truthy = clickable. Posters has no KN5 → false → its
-- slot shows the label but the click is gated until the texture-swap.
local INTERIOR_OBJECTS = {}
for _, t in ipairs(INTERIOR_TYPES) do
  local v = INTERIOR_VARIANTS[t]
  INTERIOR_OBJECTS[#INTERIOR_OBJECTS + 1] = (v and #v > 0) and v[1] or false
end

-- All interior browse/edit functions live as fields of this table. Doing this
-- collapses ~19 module-level locals into one — the Lua VM caps a chunk at
-- 200 locals and we were running over after the Phase 2 build.
local Interior = {}

-- The design/interior editors need the Interior Pack assets, which ship
-- separately. Probes for the relevant pack file on disk so the garage menu
-- can route to the store page instead of an empty selection list.
Interior.packInstalled = function(which)
  local base = (ac.getFolder(ac.FolderID.ACAppsLua) or "")
               .. "/TuningGarage/addons/tuning_garage/"
  local probe = (which == "design") and "skins/Baners_b.png"
                or "data/interior/couch_a.kn5"
  local f = io.open(base .. probe, "rb")
  if f then f:close(); return true end
  return false
end

-- Sound files (loaded lazily on first play).
local SFX_TOGGLE       = SFX_DIR .. "/pc_menu_toggle.wav"        -- hover into a box
local SFX_SELECT       = SFX_DIR .. "/pc_menu_select.wav"        -- click a box on any non-list screen
local SFX_SELECT_PARTS = SFX_DIR .. "/pc_menu_select_parts.wav"  -- click a slot on carparts_list

-- Default PC camera pose (garage-local). Captured in-game via SAVE PC CAM
-- and baked here so a fresh install starts with the right view.
local DEFAULT_CAM_POS  = vec3( 4.5328, 0.4537, -2.1243)
local DEFAULT_CAM_LOOK = vec3( 0.9981,-0.0603,  0.0134)

-- Where on the AC viewport the in-game PC screen actually sits when viewed
-- from the PC camera. Stored as normalised x/y/w over windowSize; height is
-- always derived at render time from (texture aspect × viewport correction)
-- so the rectangle stays pixel-locked to the texture's real proportions
-- regardless of monitor resolution. `aspect` records the window aspect the
-- x/w values were calibrated at (these defaults: 2560×1440): AC keeps the
-- vertical FOV fixed, so on a wider window the 3D screen keeps its
-- height-relative size but shrinks relative to the width — renderOverlay
-- rebases x/w around the centre whenever the current aspect differs. On a
-- window matching the calibration aspect this is exactly a no-op.
local DEFAULT_PC_AREA = { x = 0.2023, y = 0.1139, w = 0.6527, aspect = 16 / 9 }

-- Second camera (parts preview) default — same pose used as initial value
-- for every category until the user overrides.
local DEFAULT_CAM2_POS  = vec3(-2.7630, 0.8648, -6.4597)
local DEFAULT_CAM2_LOOK = vec3(-0.5212,-0.2305, -0.8217)

-- Design-menu preview camera (garage-local). Set in-game via SAVE DESIGN CAM.
local DEFAULT_DESIGNCAM_POS  = vec3(-2.7630, 0.8648, -6.4597)
local DEFAULT_DESIGNCAM_LOOK = vec3(-0.5212,-0.2305, -0.8217)

-- Interior editor: 4 preview cameras (one per 90° step — rotating an object
-- cycles through them so the room turns with it) + the shared spawn position
-- new interior objects appear at. All garage-local, set in-game via the
-- SAVE INTERIOR CAM 1..4 / SAVE INTERIOR SPAWN debug buttons.
local DEFAULT_INTERIORCAM_POS  = vec3(-2.7630, 0.8648, -6.4597)
local DEFAULT_INTERIORCAM_LOOK = vec3(-0.5212,-0.2305, -0.8217)
local DEFAULT_INTERIOR_SPAWN   = vec3( 0.0,    0.5,    0.0)
-- Browse camera — used when cycling through variants of a category BEFORE
-- the user presses EDIT. Single shared pose, garage-local. The four
-- INTERIORCAM cams above are only used in edit mode.
local DEFAULT_INTERIORPREV_POS  = vec3(-2.7630, 0.8648, -6.4597)
local DEFAULT_INTERIORPREV_LOOK = vec3(-0.5212,-0.2305, -0.8217)

-- Posters: simple texture-swap category. Material "Baners" on the garage's
-- poster mesh gets its txDiffuse swapped between user-provided PNGs in
-- Skins/. Index 1 (Baners A) is nil → restore the captured original (= the
-- default skin's Baners_albedo.png). 2..5 swap to explicit files.
local DEFAULT_POSTERCAM_POS  = vec3(-2.7630, 0.8648, -6.4597)
local DEFAULT_POSTERCAM_LOOK = vec3(-0.5212,-0.2305, -0.8217)
-- GARAGE SHOT CAM defaults are inlined directly into state.garageShotCam
-- below — no module-level local constants (we're at the LuaJIT 200-locals
-- ceiling). To re-bake, see exported_state.txt after CAPTURE SHOT CAM,
-- then paste the new vec3 values into the state init block. The exporter
-- writes DEFAULT_GARAGE_SHOTCAM_POS / _LOOK style lines as a reminder
-- of where they go.
local POSTER_MATERIAL = "Baners"
local POSTER_TEXTURES = {
  nil,
  SKIN_DIR .. "/Baners_b.png",
  SKIN_DIR .. "/Baners_c.png",
  SKIN_DIR .. "/Baners_d.png",
  SKIN_DIR .. "/Baners_e.png",
}
local POSTER_COUNT = 5  -- #POSTER_TEXTURES would stop at the first nil

-- Editor categories — these match the carparts tile labels. Each one carries
-- its own cam2 pose + part placement so spoiler / rim / body etc. can all be
-- aimed at differently.
local CATEGORIES = { "spoiler", "rear", "side", "rim", "front", "body" }

-- Parts NEXT / BACK cycles through, grouped by category. Wildcard-scanned at
-- module load — drop a new <prefix>_<x>.kn5 into data/ and it appears in the
-- list, no code edit required. Category-to-prefix maps the editor's category
-- name to the on-disk file prefix (rear uses "bumper_" historically; rim has
-- no files yet and falls back to spoiler_a as a placeholder).
local PARTS_BY_CATEGORY = {}
for _, pair in ipairs({
  { "spoiler", "spoiler" }, { "rear",    "bumper" },
  { "side",    "side"    }, { "rim",     "rim"    },
  { "front",   "front"   }, { "body",    "body"   },
}) do
  local out = {}
  pcall(function()
    if not (io and io.scanDir) then return end
    local files = io.scanDir("apps/lua/TuningGarage/data", pair[2] .. "_*.kn5")
    if not files then return end
    table.sort(files)
    for _, name in ipairs(files) do out[#out + 1] = "data/" .. name end
  end)
  if #out == 0 then out = { "data/spoiler_a.kn5" } end  -- sanity floor
  PARTS_BY_CATEGORY[pair[1]] = out
end
-- Per-category fine-tune offset on top of (cam2 pos + cam2 look × 1.5 m).
local DEFAULT_PREVIEW_OFFSET = vec3(-0.7661, -0.2998, -0.8464)
local DEFAULT_PREVIEW_YAW    = 270

-- Preview pane (where the cam2 image is drawn on screen), normalised over
-- windowSize. 4:3 default; user can resize. Lives in screen-space for now;
-- a later pass will pin it inside PC_AREA.
local DEFAULT_PREVIEW_PANE = { x = 0.4508, y = 0.2396, w = 0.2660, h = 0.3389 }

local PREVIEW_SHOT_RES = 768  -- texture resolution for the cam2 render
-- Brightness knob for the preview pane. The shot uses the Main lit shaders,
-- so setAmbientColor on the GeometryShot is the *real* brightness lever
-- (SampleColor would ignore it; the ui.drawImage rgbm tint is clamped at 1).
-- Crank PREVIEW_AMBIENT up for brighter, down for dimmer.
local PREVIEW_AMBIENT    = rgbm(3, 3, 3, 1)
local PREVIEW_BRIGHTNESS = 1.0  -- draw-time tint, ineffective above 1

-- Menu navigation tree.
--   texture : PNG that goes on the Screen material when this screen is active
--   boxes   : click regions in UV space (u, v are top-left, w/h are widths
--             in UV space — all in 0..1 over the texture). Defaults can be
--             overridden in the in-app UV editor; live values persist per
--             (screen, index) in ac.storage.
local SCREENS = {
  main = {
    texture = TEX_DIR .. "/screen_main_menu.png",
    boxes = {
      { target = "carparts", u = 0.1446, v = 0.3347, w = 0.1742, h = 0.2970, label = "CARPARTS" },
      { target = "garage",   u = 0.3610, v = 0.3380, w = 0.1675, h = 0.3009, label = "GARAGE"   },
      { target = "store",    u = 0.5772, v = 0.3372, w = 0.1675, h = 0.3009, label = "STORE"    },
    },
  },
  carparts = {
    texture = TEX_DIR .. "/scree_car_parts_menu.png",
    boxes = {
      { target = "carparts_list", category = "spoiler", u = 0.0787, v = 0.3527, w = 0.1020, h = 0.2392, label = "SPOILER" },
      { target = "carparts_list", category = "rear",    u = 0.2078, v = 0.3527, w = 0.0998, h = 0.2392, label = "REAR"    },
      { target = "carparts_list", category = "side",    u = 0.3348, v = 0.3529, w = 0.0998, h = 0.2392, label = "SIDE"    },
      { target = "carparts_list", category = "rim",     u = 0.4617, v = 0.3529, w = 0.0998, h = 0.2432, label = "RIM"     },
      { target = "carparts_list", category = "front",   u = 0.5886, v = 0.3531, w = 0.0976, h = 0.2432, label = "FRONT"   },
      { target = "carparts_list", category = "body",    u = 0.7156, v = 0.3571, w = 0.0954, h = 0.2392, label = "BODY"    },
    },
  },
  carparts_list = {
    -- All 10 slot boxes share width/height (locked to slot A); only Y is
    -- per-slot. Plus three action boxes: prev / next switch the editor
    -- preset, ok opens the save page (acts as EDIT here).
    texture = TEX_DIR .. "/screen_car_parts_list.png",
    boxes = {
      { target = "main", slot = "A", u = 0.0845, v = 0.1562, w = 0.2349, h = 0.0486 },
      { target = "main", slot = "B", u = 0.0845, v = 0.2300, w = 0.2349, h = 0.0486 },
      { target = "main", slot = "C", u = 0.0845, v = 0.3001, w = 0.2349, h = 0.0486 },
      { target = "main", slot = "D", u = 0.0845, v = 0.3747, w = 0.2349, h = 0.0486 },
      { target = "main", slot = "E", u = 0.0845, v = 0.4450, w = 0.2349, h = 0.0486 },
      { target = "main", slot = "F", u = 0.0845, v = 0.5151, w = 0.2349, h = 0.0486 },
      { target = "main", slot = "G", u = 0.0845, v = 0.5855, w = 0.2349, h = 0.0486 },
      { target = "main", slot = "H", u = 0.0845, v = 0.6601, w = 0.2349, h = 0.0486 },
      { target = "main", slot = "I", u = 0.0845, v = 0.7305, w = 0.2349, h = 0.0486 },
      { target = "main", slot = "J", u = 0.0845, v = 0.7969, w = 0.2349, h = 0.0486 },
      { action = "prev", u = 0.4674, v = 0.7315, w = 0.0596, h = 0.0748 },
      { action = "ok",   u = 0.5496, v = 0.7315, w = 0.0661, h = 0.0796 },
      { action = "next", u = 0.6411, v = 0.7315, w = 0.0569, h = 0.0748 },
    },
  },
  carparts_list_save = {
    -- Mirror of carparts_list. Reached by pressing OK (= EDIT) on the list;
    -- here the OK box acts as SAVE.
    texture = TEX_DIR .. "/screen_car_parts_list_save.png",
    boxes = {
      { target = "main", slot = "A", u = 0.0845, v = 0.1562, w = 0.2349, h = 0.0486 },
      { target = "main", slot = "B", u = 0.0845, v = 0.2300, w = 0.2349, h = 0.0486 },
      { target = "main", slot = "C", u = 0.0845, v = 0.3001, w = 0.2349, h = 0.0486 },
      { target = "main", slot = "D", u = 0.0845, v = 0.3747, w = 0.2349, h = 0.0486 },
      { target = "main", slot = "E", u = 0.0845, v = 0.4450, w = 0.2349, h = 0.0486 },
      { target = "main", slot = "F", u = 0.0845, v = 0.5151, w = 0.2349, h = 0.0486 },
      { target = "main", slot = "G", u = 0.0845, v = 0.5855, w = 0.2349, h = 0.0486 },
      { target = "main", slot = "H", u = 0.0845, v = 0.6601, w = 0.2349, h = 0.0486 },
      { target = "main", slot = "I", u = 0.0845, v = 0.7305, w = 0.2349, h = 0.0486 },
      { target = "main", slot = "J", u = 0.0845, v = 0.7969, w = 0.2349, h = 0.0486 },
      { action = "prev", u = 0.4674, v = 0.7315, w = 0.0596, h = 0.0748 },
      { action = "ok",   u = 0.5496, v = 0.7315, w = 0.0661, h = 0.0796 },
      { action = "next", u = 0.6411, v = 0.7315, w = 0.0569, h = 0.0748 },
    },
  },
  garage = {
    texture = TEX_DIR .. "/scree_garage_menu.png",
    boxes = {
      { target = "design",   u = 0.1949, v = 0.2608, w = 0.2327, h = 0.4669, label = "DESIGN"   },
      { target = "interior", u = 0.4642, v = 0.2596, w = 0.2327, h = 0.4669, label = "INTERIOR" },
    },
  },
  -- Garage skin picker. Same layout as carparts_list_save: prev/next toggle
  -- through the skins, OK applies + exits. No preset window.
  design = {
    texture = TEX_DIR .. "/screen_car_parts_list_save.png",
    boxes = {
      { target = "main", slot = "A", u = 0.0845, v = 0.1562, w = 0.2349, h = 0.0486 },
      { target = "main", slot = "B", u = 0.0845, v = 0.2300, w = 0.2349, h = 0.0486 },
      { target = "main", slot = "C", u = 0.0845, v = 0.3001, w = 0.2349, h = 0.0486 },
      { target = "main", slot = "D", u = 0.0845, v = 0.3747, w = 0.2349, h = 0.0486 },
      { target = "main", slot = "E", u = 0.0845, v = 0.4450, w = 0.2349, h = 0.0486 },
      { target = "main", slot = "F", u = 0.0845, v = 0.5151, w = 0.2349, h = 0.0486 },
      { target = "main", slot = "G", u = 0.0845, v = 0.5855, w = 0.2349, h = 0.0486 },
      { target = "main", slot = "H", u = 0.0845, v = 0.6601, w = 0.2349, h = 0.0486 },
      { target = "main", slot = "I", u = 0.0845, v = 0.7305, w = 0.2349, h = 0.0486 },
      { target = "main", slot = "J", u = 0.0845, v = 0.7969, w = 0.2349, h = 0.0486 },
      { action = "prev", u = 0.4674, v = 0.7315, w = 0.0596, h = 0.0748 },
      { action = "ok",   u = 0.5496, v = 0.7315, w = 0.0661, h = 0.0796 },
      { action = "next", u = 0.6411, v = 0.7315, w = 0.0569, h = 0.0748 },
    },
  },
  -- Interior editor (browse mode). OK = EDIT enters edit mode (which uses
  -- the same layout but the carparts_list_save texture to show the SAVE
  -- label — the +/- buttons render conditionally on state.interiorEditMode).
  interior = {
    texture = TEX_DIR .. "/screen_car_parts_list.png",
    boxes = {
      { target = "main", slot = "A", u = 0.0845, v = 0.1562, w = 0.2349, h = 0.0486 },
      { target = "main", slot = "B", u = 0.0845, v = 0.2300, w = 0.2349, h = 0.0486 },
      { target = "main", slot = "C", u = 0.0845, v = 0.3001, w = 0.2349, h = 0.0486 },
      { target = "main", slot = "D", u = 0.0845, v = 0.3747, w = 0.2349, h = 0.0486 },
      { target = "main", slot = "E", u = 0.0845, v = 0.4450, w = 0.2349, h = 0.0486 },
      { target = "main", slot = "F", u = 0.0845, v = 0.5151, w = 0.2349, h = 0.0486 },
      { target = "main", slot = "G", u = 0.0845, v = 0.5855, w = 0.2349, h = 0.0486 },
      { target = "main", slot = "H", u = 0.0845, v = 0.6601, w = 0.2349, h = 0.0486 },
      { target = "main", slot = "I", u = 0.0845, v = 0.7305, w = 0.2349, h = 0.0486 },
      { target = "main", slot = "J", u = 0.0845, v = 0.7969, w = 0.2349, h = 0.0486 },
      { action = "prev", u = 0.4674, v = 0.7315, w = 0.0596, h = 0.0748 },
      { action = "ok",   u = 0.5496, v = 0.7315, w = 0.0661, h = 0.0796 },
      { action = "next", u = 0.6411, v = 0.7315, w = 0.0569, h = 0.0748 },
    },
  },
  -- Shop pages. Five boxes shared across all four store screens via the
  -- siblingScreens mirror: BACK + two small "view" + two larger "pack"
  -- buttons. Drag/resize on any one of the four — the layout is mirrored
  -- to the other three by box index. Defaults are rough — user will place.
  store = {
    texture = TEX_DIR .. "/screen_store.png",
    boxes = {
      { target = "main",  u = 0.0400, v = 0.0400, w = 0.2038, h = 0.0800, label = "BACK"   },
      { slot   = "view_a", u = 0.1500, v = 0.7000, w = 0.1200, h = 0.0700, label = "VIEW A" },
      { slot   = "view_b", u = 0.7300, v = 0.7000, w = 0.1200, h = 0.0700, label = "VIEW B" },
      { slot   = "pack_a", u = 0.1500, v = 0.3000, w = 0.2600, h = 0.2800, label = "PACK A" },
      { slot   = "pack_b", u = 0.5900, v = 0.3000, w = 0.2600, h = 0.2800, label = "PACK B" },
    },
  },
  store_info_both = {
    texture = TEX_DIR .. "/screen_store_info_both.png",
    boxes = {
      { target = "store", u = 0.0400, v = 0.0400, w = 0.2038, h = 0.0800, label = "BACK"   },
      { slot   = "view_a", u = 0.1500, v = 0.7000, w = 0.1200, h = 0.0700, label = "VIEW A" },
      { slot   = "view_b", u = 0.7300, v = 0.7000, w = 0.1200, h = 0.0700, label = "VIEW B" },
      { slot   = "pack_a", u = 0.1500, v = 0.3000, w = 0.2600, h = 0.2800, label = "PACK A" },
      { slot   = "pack_b", u = 0.5900, v = 0.3000, w = 0.2600, h = 0.2800, label = "PACK B" },
    },
  },
  store_info_interior = {
    texture = TEX_DIR .. "/screen_store_info_interior.png",
    boxes = {
      { target = "store", u = 0.0400, v = 0.0400, w = 0.2038, h = 0.0800, label = "BACK"   },
      { slot   = "view_a", u = 0.1500, v = 0.7000, w = 0.1200, h = 0.0700, label = "VIEW A" },
      { slot   = "view_b", u = 0.7300, v = 0.7000, w = 0.1200, h = 0.0700, label = "VIEW B" },
      { slot   = "pack_a", u = 0.1500, v = 0.3000, w = 0.2600, h = 0.2800, label = "PACK A" },
      { slot   = "pack_b", u = 0.5900, v = 0.3000, w = 0.2600, h = 0.2800, label = "PACK B" },
    },
  },
  store_info_carparts = {
    texture = TEX_DIR .. "/screen_store_info_carpack.png",
    boxes = {
      { target = "store", u = 0.0400, v = 0.0400, w = 0.2038, h = 0.0800, label = "BACK"   },
      { slot   = "view_a", u = 0.1500, v = 0.7000, w = 0.1200, h = 0.0700, label = "VIEW A" },
      { slot   = "view_b", u = 0.7300, v = 0.7000, w = 0.1200, h = 0.0700, label = "VIEW B" },
      { slot   = "pack_a", u = 0.1500, v = 0.3000, w = 0.2600, h = 0.2800, label = "PACK A" },
      { slot   = "pack_b", u = 0.5900, v = 0.3000, w = 0.2600, h = 0.2800, label = "PACK B" },
    },
  },
}

local SCREEN_ORDER = { "main", "carparts", "carparts_list",
                       "carparts_list_save", "garage", "design", "interior",
                       "store", "store_info_both", "store_info_interior",
                       "store_info_carparts" }

-- Screens that show the parts list (slots + preview pane + preset window).
local function isPartsListScreen(s)
  return s == "carparts_list" or s == "carparts_list_save"
end

-- Screens that show the slot list + a preview pane (carparts pages, design,
-- interior).
local function isListLayoutScreen(s)
  return isPartsListScreen(s) or s == "design" or s == "interior"
end

local MAX_PRESETS = 3

-- Edit mode: how many copies of one part, and total parts, may be placed.
local MAX_PARTS_PER_SLOT = 10
local MAX_PARTS_TOTAL    = 20

local SK_CAM_POS_X   = "ezy_pc_cam_pos_x"
local SK_CAM_POS_Y   = "ezy_pc_cam_pos_y"
local SK_CAM_POS_Z   = "ezy_pc_cam_pos_z"
local SK_CAM_LOOK_X  = "ezy_pc_cam_look_x"
local SK_CAM_LOOK_Y  = "ezy_pc_cam_look_y"
local SK_CAM_LOOK_Z  = "ezy_pc_cam_look_z"
local SK_CAM_SAVED   = "ezy_pc_cam_saved"
local SK_BOX_PREFIX  = "ezy_pc_box_"
local SK_AREA_X      = "ezy_pc_area_x"
local SK_AREA_Y      = "ezy_pc_area_y"
local SK_AREA_W      = "ezy_pc_area_w"
local SK_CAM2_POS_X  = "ezy_pc_cam2_pos_x"
local SK_CAM2_POS_Y  = "ezy_pc_cam2_pos_y"
local SK_CAM2_POS_Z  = "ezy_pc_cam2_pos_z"
local SK_CAM2_LOOK_X = "ezy_pc_cam2_look_x"
local SK_CAM2_LOOK_Y = "ezy_pc_cam2_look_y"
local SK_CAM2_LOOK_Z = "ezy_pc_cam2_look_z"
local SK_CAM2_SAVED  = "ezy_pc_cam2_saved"
local SK_PREV_OFF_X  = "ezy_pc_prev_off_x"
local SK_PREV_OFF_Y  = "ezy_pc_prev_off_y"
local SK_PREV_OFF_Z  = "ezy_pc_prev_off_z"
local SK_PREV_YAW    = "ezy_pc_prev_yaw"
local SK_PANE_X      = "ezy_pc_pane_x"
local SK_PANE_Y      = "ezy_pc_pane_y"
local SK_PANE_W      = "ezy_pc_pane_w"
local SK_PANE_H      = "ezy_pc_pane_h"
local SK_PRESETPANE_X = "ezy_pc_presetpane_x"
local SK_PRESETPANE_Y = "ezy_pc_presetpane_y"
local SK_PRESETPANE_W = "ezy_pc_presetpane_w"
local SK_PRESETPANE_H = "ezy_pc_presetpane_h"
local SK_EDITOR_PRESET = "ezy_pc_editor_preset"
local SK_CAR_CAT       = "ezy_pc_car_cat"   -- category of the preset shown on the car
local SK_CAR_SLOT      = "ezy_pc_car_slot"  -- primary part slot of that preset
local SK_DESIGN_SKIN   = "ezy_pc_design_skin"
local SK_DCAM_POS_X    = "ezy_pc_dcam_pos_x"
local SK_DCAM_POS_Y    = "ezy_pc_dcam_pos_y"
local SK_DCAM_POS_Z    = "ezy_pc_dcam_pos_z"
local SK_DCAM_LOOK_X   = "ezy_pc_dcam_look_x"
local SK_DCAM_LOOK_Y   = "ezy_pc_dcam_look_y"
local SK_DCAM_LOOK_Z   = "ezy_pc_dcam_look_z"

-- Proximity trigger (TrafficTool walking mode): the PC view auto-activates
-- when the on-foot player walks close to the PC, and drops when they leave.
local PROX_TRIGGER_DIST = 1.5   -- m; walk within this → enter PC view
local PROX_REARM_DIST   = 2.5   -- m; must get this far away to leave / re-arm
local PROX_FAR_GRACE    = 0.4   -- s; sustained "far" before the PC view drops
local PROX_LOST_GRACE   = 0.6   -- s; sustained "no ped" before treating as left

local state = {
  active          = false,                  -- in PC view (camera target)
  proxArmed       = true,                   -- proximity trigger allowed to fire
  proxTriggered   = false,                  -- current PC view came from proximity
  hasCam          = true,
  camLocalPos     = DEFAULT_CAM_POS:clone(),
  camLocalLook    = DEFAULT_CAM_LOOK:clone(),
  screen          = "main",
  lastCategory    = "spoiler",              -- which tile was clicked on carparts
  garageRef       = nil,
  screenMeshes    = nil,                    -- cached findMeshes("material:Screen")
  boxes           = {},                     -- [screenKey] = list of {u,v,w,h,target,label,...}
  debug           = false,
  debugEditScreen = "main",
  uvDrag          = nil,                    -- in-tab UV-editor drag state

  -- Phase 4 additions:
  pcArea          = { x = DEFAULT_PC_AREA.x, y = DEFAULT_PC_AREA.y,
                      w = DEFAULT_PC_AREA.w, h = 0.3,    -- h is derived at render
                      aspect = DEFAULT_PC_AREA.aspect },
  editingPcArea   = false,                  -- show fullscreen overlay to drag/resize
  pcAreaDrag      = nil,
  cam2Pos         = DEFAULT_CAM2_POS:clone(),
  cam2Look        = DEFAULT_CAM2_LOOK:clone(),
  previewPartRef  = nil,                    -- spawned KN5 SceneReference
  previewPartIdx  = 1,                      -- index into PARTS_BY_CATEGORY[lastCategory]
  categoryConfig  = {},                     -- [cat] = {cam2Pos, cam2Look, previewOffset, previewYawDeg, partIdx}
  previewOffset   = DEFAULT_PREVIEW_OFFSET:clone(),
  previewYawDeg   = 0,                      -- rotation around Y, 90° steps
  previewShot     = nil,                    -- ac.GeometryShot rendering cam2
  partGimbal      = nil,                    -- render.PositioningHelper for part
  lastHoverKey    = nil,                    -- "<screen>:<idx>" of previous frame's hovered box
  screenHistory   = {},                     -- stack for click-outside back navigation
  lockedSlot      = nil,                    -- list slot the user clicked (nil = hover-browse mode)
  activeSince     = 0,                      -- timestamp PC view was entered, for the show-delay
  editorPreset    = 1,                      -- active carparts preset (1..3)
  editMode        = false,                  -- carparts_list_save edit mode
  editParts       = {},                     -- array of { slot, path, pos, yaw, scale, ref }
  editSelected    = nil,                    -- the entry the gimbal targets
  editPrimarySlot = nil,                    -- the slot picked before EDIT — owns the presets
  carParts        = {},                     -- preset parts attached to the car body
  designCamPos    = DEFAULT_DESIGNCAM_POS:clone(),
  designCamLook   = DEFAULT_DESIGNCAM_LOOK:clone(),
  designSkin      = 1,                       -- selected garage skin (1 = Skin A)
  designOrigTex   = nil,                     -- captured original lights.001 texture
  posterOrigTex   = nil,                     -- captured original Baners texture (= Baners A)
  cm6Frames       = 0,                       -- debounce counter for sim.cameraMode==6
  garageActivePreset    = 1,                 -- 1..N current garage preset slot
  -- Hardcoded default — every fresh install starts with this pose. The
  -- CAPTURE SHOT CAM button is DEV-only: it overwrites this in memory
  -- and dumps the new value to exported_state.txt so it can be pasted
  -- back HERE (inline into the state init below). Regular users never
  -- need to touch the button. Inlined instead of pulled from a module-
  -- level constant because pc.lua sits at the 200-locals ceiling.
  garageShotCam         = { pos  = vec3(-10.0458, 4.1163,  4.2804),
                            look = vec3(  0.8685,-0.3419, -0.3588) },
  -- Alternative garage shot cam — extra angle uploaded alongside the
  -- main + interior preview cams. Same dev workflow as garageShotCam:
  -- inline default, capture via SET ALT GARAGE PHOTO CAM button,
  -- export → re-bake. nil means "not set, skip this shot".
  altGarageShotCam      = nil,
  pendingGarageAction   = nil,               -- "upload" | "download" | nil — consumed by TG.lua
  -- Walking-trigger gate: toggled by the P key (= same key TrafficTool
  -- uses to enter/leave walking). Trigger only fires when armed. Edge
  -- case "user gets back in car without P" leaves it armed — acceptable;
  -- next P press re-disarms cleanly.
  walkingTriggerArmed   = false,
  pKeyWasDown           = false,
  interiorCams    = {},                      -- 4 × { pos, look } garage-local (edit mode)
  interiorSpawn   = DEFAULT_INTERIOR_SPAWN:clone(),  -- object spawn position
  interiorPreviewCam = {                     -- browse-mode camera, garage-local
    pos  = DEFAULT_INTERIORPREV_POS:clone(),
    look = DEFAULT_INTERIORPREV_LOOK:clone(),
  },
  interiorTestRef      = nil,                -- spawned test object (positioning)
  interiorTestLocalPos = nil,                -- gimbal-dragged garage-local pos
  -- Posters: simple texture-swap category. posterIdx persists; cam is set
  -- via the SAVE POSTER PREVIEW CAM tab button.
  posterIdx            = 1,
  posterPreviewCam     = {
    pos  = DEFAULT_POSTERCAM_POS:clone(),
    look = DEFAULT_POSTERCAM_LOOK:clone(),
  },
  -- Interior browse/edit (Phase 2). Mirrors the carparts editor pattern but
  -- without presets — interiorObjects is one flat list saved per garage.
  interiorVariantIdx   = {},                 -- per-category last-browsed variant (1-based)
  interiorBrowseCat    = nil,                -- "couch"/"plant"/... while previewing a category
  interiorBrowseRef    = nil,                -- spawned preview KN5 (single, replaced on cycle)
  interiorEditMode     = false,              -- false = browse, true = place/rotate/multi
  interiorEditCamIdx   = 1,                  -- 1..4, cycled by 90° rotations
  interiorObjects      = {},                 -- placed instances {cat,variantIdx,pos,yawDeg,ref}
  interiorSelected     = nil,                -- gimbal target in edit mode
  gimbalDrag      = nil,                    -- active 2D-gimbal drag descriptor
  debugAllSlots   = false,                  -- show all 10 list slots for testing
  presetPane         = { x = 0.5282, y = 0.1604, w = 0.1155, h = 0.0500 },

  -- Preview pane (where cam2 image is drawn on screen)
  previewPane         = { x = DEFAULT_PREVIEW_PANE.x, y = DEFAULT_PREVIEW_PANE.y,
                          w = DEFAULT_PREVIEW_PANE.w, h = DEFAULT_PREVIEW_PANE.h },
  editingPreviewPane  = false,
  previewPaneDrag     = nil,
}

-- Restore the user's captured garage shot cams from ac.storage (overrides
-- the hardcoded defaults baked into the state init above). Done inline
-- right after the table literal so it runs once at module load, before
-- any upload code reads state.garageShotCam / altGarageShotCam. No new
-- module-level locals — pc.lua is at the LuaJIT 200-locals ceiling.
pcall(function()
  local raw = ac.storage["tg_garage_shotcam_user"]
  if raw and raw ~= "" then
    local ok, d = pcall(JSON.parse, raw)
    if ok and type(d) == "table" and d.pos and d.look then
      state.garageShotCam = {
        pos  = vec3(d.pos.x  or 0, d.pos.y  or 0, d.pos.z  or 0),
        look = vec3(d.look.x or 0, d.look.y or 0, d.look.z or 0),
      }
    end
  end
end)
pcall(function()
  local raw = ac.storage["tg_garage_altshotcam_user"]
  if raw and raw ~= "" then
    local ok, d = pcall(JSON.parse, raw)
    if ok and type(d) == "table" and d.pos and d.look then
      state.altGarageShotCam = {
        pos  = vec3(d.pos.x  or 0, d.pos.y  or 0, d.pos.z  or 0),
        look = vec3(d.look.x or 0, d.look.y or 0, d.look.z or 0),
      }
    end
  end
end)

--------------------------------------------------------------------------------
-- Storage helpers
--------------------------------------------------------------------------------
local function storageGetNum(key, default)
  local v = tonumber(ac.storage[key])
  if v then return v end
  return default
end

-- Forward declaration: all the save* functions below call into exportState,
-- which is defined further down. Declaring it here makes Lua capture it as
-- an upvalue so the live function lookup resolves at runtime.
local exportState

-- Forward declarations for the part-spawn functions. gotoScreen and
-- setEditorPreset (defined above their bodies) reference them, so they must
-- be upvalues, not globals.
local spawnPreviewPart, despawnPreviewPart
local spawnEditPart, despawnEditPart, despawnAllEditParts, positionEditPart
local savePresetFromEdit, loadPresetIntoEdit, applyCarPreset
-- Used by maxPresetIndex (above setEditorPreset) which is itself called
-- every frame from the tuner's PRESET label; the body is defined further
-- down at the carparts-editor section.
local presetKey
-- Forward declared: gotoScreen and exitPc (defined above the editor-snapshot
-- block) roll back uncommitted edits via _editor.restore(), so it must be
-- an upvalue there, not a global. Populated at the editor-snapshot section.
local _editor

local function loadCam()
  if ac.storage[SK_CAM_SAVED] == "true" then
    state.camLocalPos = vec3(
      storageGetNum(SK_CAM_POS_X, DEFAULT_CAM_POS.x),
      storageGetNum(SK_CAM_POS_Y, DEFAULT_CAM_POS.y),
      storageGetNum(SK_CAM_POS_Z, DEFAULT_CAM_POS.z))
    state.camLocalLook = vec3(
      storageGetNum(SK_CAM_LOOK_X, DEFAULT_CAM_LOOK.x),
      storageGetNum(SK_CAM_LOOK_Y, DEFAULT_CAM_LOOK.y),
      storageGetNum(SK_CAM_LOOK_Z, DEFAULT_CAM_LOOK.z))
  end
end

local function saveCam()
  ac.storage[SK_CAM_POS_X]  = tostring(state.camLocalPos.x)
  ac.storage[SK_CAM_POS_Y]  = tostring(state.camLocalPos.y)
  ac.storage[SK_CAM_POS_Z]  = tostring(state.camLocalPos.z)
  ac.storage[SK_CAM_LOOK_X] = tostring(state.camLocalLook.x)
  ac.storage[SK_CAM_LOOK_Y] = tostring(state.camLocalLook.y)
  ac.storage[SK_CAM_LOOK_Z] = tostring(state.camLocalLook.z)
  ac.storage[SK_CAM_SAVED]  = "true"
  exportState()
end

local function loadDesignCam()
  state.designCamPos = vec3(
    storageGetNum(SK_DCAM_POS_X, DEFAULT_DESIGNCAM_POS.x),
    storageGetNum(SK_DCAM_POS_Y, DEFAULT_DESIGNCAM_POS.y),
    storageGetNum(SK_DCAM_POS_Z, DEFAULT_DESIGNCAM_POS.z))
  state.designCamLook = vec3(
    storageGetNum(SK_DCAM_LOOK_X, DEFAULT_DESIGNCAM_LOOK.x),
    storageGetNum(SK_DCAM_LOOK_Y, DEFAULT_DESIGNCAM_LOOK.y),
    storageGetNum(SK_DCAM_LOOK_Z, DEFAULT_DESIGNCAM_LOOK.z))
  state.designSkin = storageGetNum(SK_DESIGN_SKIN, 1)
end

local function saveDesignCam()
  ac.storage[SK_DCAM_POS_X]  = tostring(state.designCamPos.x)
  ac.storage[SK_DCAM_POS_Y]  = tostring(state.designCamPos.y)
  ac.storage[SK_DCAM_POS_Z]  = tostring(state.designCamPos.z)
  ac.storage[SK_DCAM_LOOK_X] = tostring(state.designCamLook.x)
  ac.storage[SK_DCAM_LOOK_Y] = tostring(state.designCamLook.y)
  ac.storage[SK_DCAM_LOOK_Z] = tostring(state.designCamLook.z)
  exportState()
end

-- Visually swaps the garage lights material to skin `idx` (live preview, not
-- persisted). Index 1 (Skin A) restores the captured original texture.
local function applyDesignSkin(idx)
  if not state.garageRef then return end
  pcall(function()
    local meshes = state.garageRef:findMeshes("material:" .. DESIGN_MATERIAL)
    if not meshes or meshes:size() == 0 then return end
    local tex = SKINS[idx] or state.designOrigTex
    if tex then meshes:setMaterialTexture("txDiffuse", tex) end
  end)
end

-- Selects skin `idx` for live preview — toggling through the design list.
-- Does not persist; that happens on OK (commitDesignSkin).
local function setDesignSkin(idx)
  idx = math.max(1, math.min(#SKINS, math.floor(idx or 1)))
  state.designSkin = idx
  applyDesignSkin(idx)
end

-- Persists the current skin selection (called by the design OK / SAVE box).
local function commitDesignSkin()
  ac.storage[SK_DESIGN_SKIN] = tostring(state.designSkin)
end

-- Interior editor: 4 preview cameras + shared object spawn position. Keys
-- are built inline (ezy_pc_icam<N>_*, ezy_pc_ispawn_*).
local function loadInteriorCams()
  state.interiorCams = {}
  for n = 1, 4 do
    local k = "ezy_pc_icam" .. n .. "_"
    state.interiorCams[n] = {
      pos = vec3(
        storageGetNum(k .. "px", DEFAULT_INTERIORCAM_POS.x),
        storageGetNum(k .. "py", DEFAULT_INTERIORCAM_POS.y),
        storageGetNum(k .. "pz", DEFAULT_INTERIORCAM_POS.z)),
      look = vec3(
        storageGetNum(k .. "lx", DEFAULT_INTERIORCAM_LOOK.x),
        storageGetNum(k .. "ly", DEFAULT_INTERIORCAM_LOOK.y),
        storageGetNum(k .. "lz", DEFAULT_INTERIORCAM_LOOK.z)),
    }
  end
  state.interiorSpawn = vec3(
    storageGetNum("ezy_pc_ispawn_x", DEFAULT_INTERIOR_SPAWN.x),
    storageGetNum("ezy_pc_ispawn_y", DEFAULT_INTERIOR_SPAWN.y),
    storageGetNum("ezy_pc_ispawn_z", DEFAULT_INTERIOR_SPAWN.z))
  state.interiorPreviewCam = {
    pos = vec3(
      storageGetNum("ezy_pc_iprev_px", DEFAULT_INTERIORPREV_POS.x),
      storageGetNum("ezy_pc_iprev_py", DEFAULT_INTERIORPREV_POS.y),
      storageGetNum("ezy_pc_iprev_pz", DEFAULT_INTERIORPREV_POS.z)),
    look = vec3(
      storageGetNum("ezy_pc_iprev_lx", DEFAULT_INTERIORPREV_LOOK.x),
      storageGetNum("ezy_pc_iprev_ly", DEFAULT_INTERIORPREV_LOOK.y),
      storageGetNum("ezy_pc_iprev_lz", DEFAULT_INTERIORPREV_LOOK.z)),
  }
end

local function saveInteriorCam(n)
  local c = state.interiorCams[n]
  if not c then return end
  local k = "ezy_pc_icam" .. n .. "_"
  ac.storage[k .. "px"] = tostring(c.pos.x)
  ac.storage[k .. "py"] = tostring(c.pos.y)
  ac.storage[k .. "pz"] = tostring(c.pos.z)
  ac.storage[k .. "lx"] = tostring(c.look.x)
  ac.storage[k .. "ly"] = tostring(c.look.y)
  ac.storage[k .. "lz"] = tostring(c.look.z)
  exportState()
end

local function saveInteriorSpawn()
  ac.storage["ezy_pc_ispawn_x"] = tostring(state.interiorSpawn.x)
  ac.storage["ezy_pc_ispawn_y"] = tostring(state.interiorSpawn.y)
  ac.storage["ezy_pc_ispawn_z"] = tostring(state.interiorSpawn.z)
  exportState()
end

local function saveInteriorPreviewCam()
  local c = state.interiorPreviewCam
  ac.storage["ezy_pc_iprev_px"] = tostring(c.pos.x)
  ac.storage["ezy_pc_iprev_py"] = tostring(c.pos.y)
  ac.storage["ezy_pc_iprev_pz"] = tostring(c.pos.z)
  ac.storage["ezy_pc_iprev_lx"] = tostring(c.look.x)
  ac.storage["ezy_pc_iprev_ly"] = tostring(c.look.y)
  ac.storage["ezy_pc_iprev_lz"] = tostring(c.look.z)
  exportState()
end

-- Poster persistence (idx + dedicated browse camera). Cam saved through the
-- SAVE POSTER PREVIEW CAM tab button; idx saved when the user hits OK in
-- poster browse mode.
local function loadPoster()
  state.posterIdx = math.floor(storageGetNum("ezy_pc_poster_idx", 1))
  state.posterPreviewCam = {
    pos = vec3(
      storageGetNum("ezy_pc_pcam_px", DEFAULT_POSTERCAM_POS.x),
      storageGetNum("ezy_pc_pcam_py", DEFAULT_POSTERCAM_POS.y),
      storageGetNum("ezy_pc_pcam_pz", DEFAULT_POSTERCAM_POS.z)),
    look = vec3(
      storageGetNum("ezy_pc_pcam_lx", DEFAULT_POSTERCAM_LOOK.x),
      storageGetNum("ezy_pc_pcam_ly", DEFAULT_POSTERCAM_LOOK.y),
      storageGetNum("ezy_pc_pcam_lz", DEFAULT_POSTERCAM_LOOK.z)),
  }
end

local function loadPcArea()
  state.pcArea.x = storageGetNum(SK_AREA_X, DEFAULT_PC_AREA.x)
  state.pcArea.y = storageGetNum(SK_AREA_Y, DEFAULT_PC_AREA.y)
  state.pcArea.w = storageGetNum(SK_AREA_W, DEFAULT_PC_AREA.w)
  -- h is derived at render time from texture aspect + viewport.
  if tonumber(ac.storage["ezy_pc_area_ar"]) then
    state.pcArea.aspect = storageGetNum("ezy_pc_area_ar", DEFAULT_PC_AREA.aspect)
  elseif tonumber(ac.storage[SK_AREA_X]) then
    -- Stored x/y/w from before aspect tracking existed: they were dragged
    -- on THIS machine, so they're already correct for this window. Adopt
    -- the current aspect at first render instead of rebasing.
    state.pcArea.aspect = nil
  else
    state.pcArea.aspect = DEFAULT_PC_AREA.aspect
  end
end

local function savePcArea()
  ac.storage[SK_AREA_X] = tostring(state.pcArea.x)
  ac.storage[SK_AREA_Y] = tostring(state.pcArea.y)
  ac.storage[SK_AREA_W] = tostring(state.pcArea.w)
  ac.storage["ezy_pc_area_ar"] = tostring(state.pcArea.aspect or DEFAULT_PC_AREA.aspect)
  exportState()
end

-- Texture aspect (width / height) of the main_menu PNG. Used to lock the
-- PC AREA rectangle to the texture's actual proportions so UV-space click
-- regions map perfectly to on-screen positions.
local function textureAspect()
  local s = SCREENS.main
  if not s then return 1 end
  local sz
  pcall(function() sz = ui.imageSize(s.texture) end)
  if not sz or sz.x <= 0 or sz.y <= 0 then return 1 end
  return sz.x / sz.y
end

-- The "effective normalized aspect" used by the drag-rect code: when h is
-- computed as w / this value, the rectangle's PIXEL aspect on screen matches
-- the texture exactly, regardless of monitor resolution.
local function effectivePcAreaAspect(viewportSize)
  if not viewportSize or viewportSize.x <= 0 or viewportSize.y <= 0 then return 1 end
  local tA = textureAspect()
  return tA * (viewportSize.y / viewportSize.x)
end

local function loadCam2()
  if ac.storage[SK_CAM2_SAVED] == "true" then
    state.cam2Pos = vec3(
      storageGetNum(SK_CAM2_POS_X, DEFAULT_CAM2_POS.x),
      storageGetNum(SK_CAM2_POS_Y, DEFAULT_CAM2_POS.y),
      storageGetNum(SK_CAM2_POS_Z, DEFAULT_CAM2_POS.z))
    state.cam2Look = vec3(
      storageGetNum(SK_CAM2_LOOK_X, DEFAULT_CAM2_LOOK.x),
      storageGetNum(SK_CAM2_LOOK_Y, DEFAULT_CAM2_LOOK.y),
      storageGetNum(SK_CAM2_LOOK_Z, DEFAULT_CAM2_LOOK.z))
  end
  state.previewOffset = vec3(
    storageGetNum(SK_PREV_OFF_X, DEFAULT_PREVIEW_OFFSET.x),
    storageGetNum(SK_PREV_OFF_Y, DEFAULT_PREVIEW_OFFSET.y),
    storageGetNum(SK_PREV_OFF_Z, DEFAULT_PREVIEW_OFFSET.z))
  state.previewYawDeg = storageGetNum(SK_PREV_YAW, 0)
end

--------------------------------------------------------------------------------
-- Per-category editor config (cam2 + part placement + part index)
--------------------------------------------------------------------------------
local function currentPartsList()
  return PARTS_BY_CATEGORY[state.lastCategory] or PARTS_BY_CATEGORY.spoiler
end

local function catKey(cat, field)
  return "ezy_pc_cat_" .. cat .. "_" .. field
end

-- Load one category's config (cam2 + offset + yaw + part index). Falls back
-- to the baked DEFAULT_* values when no per-category entry exists yet.
local function loadCategoryConfig(cat)
  local cfg = {
    cam2Pos = vec3(
      storageGetNum(catKey(cat, "cam2_pos_x"), DEFAULT_CAM2_POS.x),
      storageGetNum(catKey(cat, "cam2_pos_y"), DEFAULT_CAM2_POS.y),
      storageGetNum(catKey(cat, "cam2_pos_z"), DEFAULT_CAM2_POS.z)),
    cam2Look = vec3(
      storageGetNum(catKey(cat, "cam2_look_x"), DEFAULT_CAM2_LOOK.x),
      storageGetNum(catKey(cat, "cam2_look_y"), DEFAULT_CAM2_LOOK.y),
      storageGetNum(catKey(cat, "cam2_look_z"), DEFAULT_CAM2_LOOK.z)),
    previewOffset = vec3(
      storageGetNum(catKey(cat, "prev_off_x"), DEFAULT_PREVIEW_OFFSET.x),
      storageGetNum(catKey(cat, "prev_off_y"), DEFAULT_PREVIEW_OFFSET.y),
      storageGetNum(catKey(cat, "prev_off_z"), DEFAULT_PREVIEW_OFFSET.z)),
    previewYawDeg = storageGetNum(catKey(cat, "prev_yaw"), DEFAULT_PREVIEW_YAW),
    partIdx       = storageGetNum(catKey(cat, "part_idx"), 1),
  }
  state.categoryConfig[cat] = cfg
end

local function loadAllCategoryConfigs()
  for _, cat in ipairs(CATEGORIES) do loadCategoryConfig(cat) end
end

-- Push the active values (cam2 / offset / yaw / partIdx) into the bucket of
-- the currently selected category and persist them.
local function syncCategoryFromActive()
  local cat = state.lastCategory
  if not cat then return end
  local cfg = state.categoryConfig[cat]
  if not cfg then return end
  cfg.cam2Pos       = state.cam2Pos:clone()
  cfg.cam2Look      = state.cam2Look:clone()
  cfg.previewOffset = state.previewOffset:clone()
  cfg.previewYawDeg = state.previewYawDeg
  cfg.partIdx       = state.previewPartIdx

  ac.storage[catKey(cat, "cam2_pos_x")]  = tostring(cfg.cam2Pos.x)
  ac.storage[catKey(cat, "cam2_pos_y")]  = tostring(cfg.cam2Pos.y)
  ac.storage[catKey(cat, "cam2_pos_z")]  = tostring(cfg.cam2Pos.z)
  ac.storage[catKey(cat, "cam2_look_x")] = tostring(cfg.cam2Look.x)
  ac.storage[catKey(cat, "cam2_look_y")] = tostring(cfg.cam2Look.y)
  ac.storage[catKey(cat, "cam2_look_z")] = tostring(cfg.cam2Look.z)
  ac.storage[catKey(cat, "prev_off_x")]  = tostring(cfg.previewOffset.x)
  ac.storage[catKey(cat, "prev_off_y")]  = tostring(cfg.previewOffset.y)
  ac.storage[catKey(cat, "prev_off_z")]  = tostring(cfg.previewOffset.z)
  ac.storage[catKey(cat, "prev_yaw")]    = tostring(cfg.previewYawDeg)
  ac.storage[catKey(cat, "part_idx")]    = tostring(cfg.partIdx)
  exportState()
end

-- These three keep the legacy save call sites readable; the authoritative
-- source is the per-category bucket. Defined after syncCategoryFromActive
-- so it binds as an upvalue, not a nil global.
local function saveCam2()          syncCategoryFromActive() end
local function savePreviewOffset() syncCategoryFromActive() end
local function savePreviewYaw()    syncCategoryFromActive() end

-- Pull a category's bucket into the active state. Used when the user
-- switches the active category — the rest of the addon then operates on
-- the active values without knowing about the per-category split.
local function activateCategory(cat)
  if not state.categoryConfig[cat] then loadCategoryConfig(cat) end
  local cfg = state.categoryConfig[cat]
  state.lastCategory   = cat
  state.cam2Pos        = cfg.cam2Pos:clone()
  state.cam2Look       = cfg.cam2Look:clone()
  state.previewOffset  = cfg.previewOffset:clone()
  state.previewYawDeg  = cfg.previewYawDeg
  state.previewPartIdx = cfg.partIdx
end

local function loadPreviewPane()
  state.previewPane.x = storageGetNum(SK_PANE_X, DEFAULT_PREVIEW_PANE.x)
  state.previewPane.y = storageGetNum(SK_PANE_Y, DEFAULT_PREVIEW_PANE.y)
  state.previewPane.w = storageGetNum(SK_PANE_W, DEFAULT_PREVIEW_PANE.w)
  state.previewPane.h = storageGetNum(SK_PANE_H, DEFAULT_PREVIEW_PANE.h)
end

local function savePreviewPane()
  ac.storage[SK_PANE_X] = tostring(state.previewPane.x)
  ac.storage[SK_PANE_Y] = tostring(state.previewPane.y)
  ac.storage[SK_PANE_W] = tostring(state.previewPane.w)
  ac.storage[SK_PANE_H] = tostring(state.previewPane.h)
  exportState()
end

local function loadPresetPane()
  state.presetPane.x = storageGetNum(SK_PRESETPANE_X, state.presetPane.x)
  state.presetPane.y = storageGetNum(SK_PRESETPANE_Y, state.presetPane.y)
  state.presetPane.w = storageGetNum(SK_PRESETPANE_W, state.presetPane.w)
  state.presetPane.h = storageGetNum(SK_PRESETPANE_H, state.presetPane.h)
  state.editorPreset = storageGetNum(SK_EDITOR_PRESET, 1)
end

local function saveEditorPreset()
  ac.storage[SK_EDITOR_PRESET] = tostring(state.editorPreset)
end

-- Highest preset index with non-empty data for (cat, slot). Floor of
-- MAX_PRESETS so the 3 user-editable defaults are always navigable even
-- when empty. Upper safety cap 99 — way more than anyone will ever fill.
local function maxPresetIndex(cat, slot)
  if not cat or not slot then return MAX_PRESETS end
  local maxN = MAX_PRESETS
  for n = MAX_PRESETS + 1, 99 do
    local v = M.pstoreGet(presetKey(cat, slot, n))
    if v and v ~= "" then maxN = n end
  end
  return maxN
end

-- Switch the carparts editor preset. Exposed so the main Tuner app's
-- preset toggle and the in-PC prev/next boxes share one path. While
-- editing (carparts_list_save) a switch commits the current preset and
-- loads the target one, so no placement work is ever lost.
-- Upper bound is dynamic: MAX_PRESETS for the user's own slots plus any
-- downloaded community presets (saved at indices ≥ MAX_PRESETS+1 by
-- M.setCarPresetData).
local function setEditorPreset(n)
  local upper = maxPresetIndex(state.lastCategory,
                               state.editPrimarySlot or state.previewPartIdx)
  n = math.max(1, math.min(upper, math.floor(n)))
  if n == state.editorPreset then return end
  if state.screen == "carparts_list_save" then
    savePresetFromEdit(state.editorPreset)
    state.editorPreset = n
    saveEditorPreset()
    loadPresetIntoEdit(n)
  else
    state.editorPreset = n
    saveEditorPreset()
    -- On the list page, refresh the saved-design preview for the new preset.
    if state.screen == "carparts_list" and state.editPrimarySlot
       and state.garageRef then
      loadPresetIntoEdit(n)
    end
  end
  -- Note: NO applyCarPreset here. The PC editor is a workshop — the desk
  -- preview shows the part, but the car only changes when the user applies
  -- via the tuning app.
end

local function boxKey(screen, idx, field)
  return SK_BOX_PREFIX .. screen .. "_" .. idx .. "_" .. field
end

-- Auto-export the current cam + per-screen box positions to a plain-text
-- file. Triggered on every storage save so the file is always up to date
-- and the dev can paste the values straight into the SCREENS / DEFAULT_CAM
-- defaults at the top of this module.
local EXPORT_FILE = (ac.getFolder(ac.FolderID.ACAppsLua) or "")
                    .. "\\TuningGarage\\addons\\tuning_garage\\exported_state.txt"

exportState = function()
  pcall(function()
    local lines = {
      "-- Auto-exported by pc.lua. Paste these into the SCREENS / DEFAULT_CAM_*",
      "-- block at the top of pc.lua to bake the current in-game positions",
      "-- as defaults.",
      "",
      "-- PC view camera (garage-local)",
      string.format("DEFAULT_CAM_POS  = vec3(%.4f, %.4f, %.4f)",
                    state.camLocalPos.x, state.camLocalPos.y, state.camLocalPos.z),
      string.format("DEFAULT_CAM_LOOK = vec3(%.4f, %.4f, %.4f)",
                    state.camLocalLook.x, state.camLocalLook.y, state.camLocalLook.z),
      "",
      "-- PC screen area (normalised over windowSize; h is derived at render",
      "-- time from texture aspect; aspect = window aspect at calibration).",
      string.format("DEFAULT_PC_AREA = { x = %.4f, y = %.4f, w = %.4f, aspect = %.4f }",
                    state.pcArea.x, state.pcArea.y, state.pcArea.w,
                    state.pcArea.aspect or DEFAULT_PC_AREA.aspect),
      "",
      "-- Parts preview camera (garage-local)",
      string.format("DEFAULT_CAM2_POS  = vec3(%.4f, %.4f, %.4f)",
                    state.cam2Pos.x, state.cam2Pos.y, state.cam2Pos.z),
      string.format("DEFAULT_CAM2_LOOK = vec3(%.4f, %.4f, %.4f)",
                    state.cam2Look.x, state.cam2Look.y, state.cam2Look.z),
      "",
      "-- Preview part offset (fine-tune on top of cam2.pos + cam2.look * 1.5)",
      string.format("DEFAULT_PREVIEW_OFFSET = vec3(%.4f, %.4f, %.4f)",
                    state.previewOffset.x, state.previewOffset.y, state.previewOffset.z),
      "",
      "-- Preview part yaw (degrees, around Y axis)",
      string.format("DEFAULT_PREVIEW_YAW_DEG = %d", state.previewYawDeg),
      "",
      "-- Preview pane (normalised over windowSize)",
      string.format("DEFAULT_PREVIEW_PANE = { x = %.4f, y = %.4f, w = %.4f, h = %.4f }",
                    state.previewPane.x, state.previewPane.y,
                    state.previewPane.w, state.previewPane.h),
      "",
      "-- Preset window (normalised over windowSize)",
      string.format("DEFAULT_PRESET_PANE = { x = %.4f, y = %.4f, w = %.4f, h = %.4f }",
                    state.presetPane.x, state.presetPane.y,
                    state.presetPane.w, state.presetPane.h),
      "",
      "-- Design (garage skin preview) camera (garage-local)",
      string.format("DEFAULT_DESIGNCAM_POS  = vec3(%.4f, %.4f, %.4f)",
                    state.designCamPos.x, state.designCamPos.y, state.designCamPos.z),
      string.format("DEFAULT_DESIGNCAM_LOOK = vec3(%.4f, %.4f, %.4f)",
                    state.designCamLook.x, state.designCamLook.y, state.designCamLook.z),
      "",
      "-- Interior editor: spawn point + browse-mode cam + 4 edit cams",
      string.format("DEFAULT_INTERIOR_SPAWN     = vec3(%.4f, %.4f, %.4f)",
                    state.interiorSpawn.x, state.interiorSpawn.y, state.interiorSpawn.z),
      string.format("DEFAULT_INTERIORPREV_POS   = vec3(%.4f, %.4f, %.4f)",
                    state.interiorPreviewCam.pos.x, state.interiorPreviewCam.pos.y,
                    state.interiorPreviewCam.pos.z),
      string.format("DEFAULT_INTERIORPREV_LOOK  = vec3(%.4f, %.4f, %.4f)",
                    state.interiorPreviewCam.look.x, state.interiorPreviewCam.look.y,
                    state.interiorPreviewCam.look.z),
    }
    for n = 1, 4 do
      local c = state.interiorCams[n]
      if c then
        table.insert(lines, string.format(
          "DEFAULT_INTERIORCAM_%d_POS  = vec3(%.4f, %.4f, %.4f)",
          n, c.pos.x, c.pos.y, c.pos.z))
        table.insert(lines, string.format(
          "DEFAULT_INTERIORCAM_%d_LOOK = vec3(%.4f, %.4f, %.4f)",
          n, c.look.x, c.look.y, c.look.z))
      end
    end
    if state.posterPreviewCam then
      table.insert(lines, "")
      table.insert(lines, "-- Poster browse camera (garage-local)")
      table.insert(lines, string.format(
        "DEFAULT_POSTERCAM_POS  = vec3(%.4f, %.4f, %.4f)",
        state.posterPreviewCam.pos.x, state.posterPreviewCam.pos.y,
        state.posterPreviewCam.pos.z))
      table.insert(lines, string.format(
        "DEFAULT_POSTERCAM_LOOK = vec3(%.4f, %.4f, %.4f)",
        state.posterPreviewCam.look.x, state.posterPreviewCam.look.y,
        state.posterPreviewCam.look.z))
    end
    if state.garageShotCam and state.garageShotCam.pos and state.garageShotCam.look then
      table.insert(lines, "")
      table.insert(lines, "-- Garage screenshot cam (garage-local) — used for every garage upload.")
      table.insert(lines, "-- Captured via CAPTURE SHOT CAM (dev-only); paste into pc.lua.")
      table.insert(lines, string.format(
        "DEFAULT_GARAGE_SHOTCAM_POS  = vec3(%.4f, %.4f, %.4f)",
        state.garageShotCam.pos.x, state.garageShotCam.pos.y,
        state.garageShotCam.pos.z))
      table.insert(lines, string.format(
        "DEFAULT_GARAGE_SHOTCAM_LOOK = vec3(%.4f, %.4f, %.4f)",
        state.garageShotCam.look.x, state.garageShotCam.look.y,
        state.garageShotCam.look.z))
    end
    if state.altGarageShotCam and state.altGarageShotCam.pos
       and state.altGarageShotCam.look then
      table.insert(lines, "")
      table.insert(lines, "-- Alternative garage cam (garage-local) — second auto-shot per upload.")
      table.insert(lines, string.format(
        "ALT_GARAGE_SHOTCAM_POS  = vec3(%.4f, %.4f, %.4f)",
        state.altGarageShotCam.pos.x, state.altGarageShotCam.pos.y,
        state.altGarageShotCam.pos.z))
      table.insert(lines, string.format(
        "ALT_GARAGE_SHOTCAM_LOOK = vec3(%.4f, %.4f, %.4f)",
        state.altGarageShotCam.look.x, state.altGarageShotCam.look.y,
        state.altGarageShotCam.look.z))
    end
    -- Car-local F5 orbit shot poses (state.carShotsForExport pushed in
    -- from TG.lua via M.setCarShotsForExport; we don't read TG.lua state
    -- directly because pc.lua is a separate module).
    if state.carShotsForExport then
      table.insert(lines, "")
      table.insert(lines, "-- Car photo positions (car-local F5 orbit poses).")
      table.insert(lines, "-- Paste into TuningGarage.lua state.carShots = { ... }.")
      for i = 1, 6 do
        local s = state.carShotsForExport[i]
        if s and s.pos and s.look then
          table.insert(lines, string.format(
            "  [%d] = { pos = vec3(%.4f, %.4f, %.4f), look = vec3(%.4f, %.4f, %.4f) },",
            i, s.pos.x, s.pos.y, s.pos.z, s.look.x, s.look.y, s.look.z))
        else
          table.insert(lines, string.format("  [%d] = nil,", i))
        end
      end
    end
    for _, screen in ipairs({ "main", "carparts", "carparts_list",
                              "carparts_list_save", "garage", "design",
                              "interior", "store", "store_info_both",
                              "store_info_interior", "store_info_carparts" }) do
      table.insert(lines, "")
      table.insert(lines, "-- " .. screen)
      local boxes = state.boxes[screen] or {}
      for _, b in ipairs(boxes) do
        local extra = ""
        if b.target   then extra = extra .. string.format("target = %q, ",   b.target)   end
        if b.action   then extra = extra .. string.format("action = %q, ",   b.action)   end
        if b.category then extra = extra .. string.format("category = %q, ", b.category) end
        if b.slot     then extra = extra .. string.format("slot = %q, ",     b.slot)     end
        table.insert(lines, string.format(
          "{ %su = %.4f, v = %.4f, w = %.4f, h = %.4f%s },",
          extra, b.u, b.v, b.w, b.h,
          b.label and (string.format(", label = %q", b.label)) or ""))
      end
    end
    io.save(EXPORT_FILE, table.concat(lines, "\n"))
  end)
end

local function loadBoxes()
  state.boxes = {}
  for screen, def in pairs(SCREENS) do
    state.boxes[screen] = {}
    for i, b in ipairs(def.boxes) do
      state.boxes[screen][i] = {
        target   = b.target,
        label    = b.label,
        category = b.category,
        slot     = b.slot,
        action   = b.action,
        u = storageGetNum(boxKey(screen, i, "u"), b.u),
        v = storageGetNum(boxKey(screen, i, "v"), b.v),
        w = storageGetNum(boxKey(screen, i, "w"), b.w),
        h = storageGetNum(boxKey(screen, i, "h"), b.h),
      }
    end
  end
  -- Uniform-size screens: clamp every box's w/h to the first box's values
  -- so any leftover per-slot sizes from earlier versions get normalised.
end

-- Box layouts that share positions across multiple screens. Boxes line up
-- 1:1 by index (the SCREENS defs for siblings must be identical in count
-- and order). Returns an array of sibling screen names (excluding `screen`
-- itself); empty for screens that have no siblings.
local function siblingScreens(screen)
  if screen == "carparts_list"      then return { "carparts_list_save" } end
  if screen == "carparts_list_save" then return { "carparts_list"      } end
  local store = { "store", "store_info_both",
                  "store_info_interior", "store_info_carparts" }
  for _, s in ipairs(store) do
    if s == screen then
      local out = {}
      for _, t in ipairs(store) do
        if t ~= screen then out[#out + 1] = t end
      end
      return out
    end
  end
  return {}
end

-- Copy box `idx`'s rect onto every sibling screen and persist it there.
-- Writes storage directly (no saveBox call) to avoid mutual recursion.
local function mirrorBoxToSiblings(screen, idx)
  local sibs = siblingScreens(screen)
  local src = state.boxes[screen] and state.boxes[screen][idx]
  if not src or #sibs == 0 then return end
  for _, sib in ipairs(sibs) do
    local dst = state.boxes[sib] and state.boxes[sib][idx]
    if dst then
      dst.u, dst.v, dst.w, dst.h = src.u, src.v, src.w, src.h
      ac.storage[boxKey(sib, idx, "u")] = tostring(dst.u)
      ac.storage[boxKey(sib, idx, "v")] = tostring(dst.v)
      ac.storage[boxKey(sib, idx, "w")] = tostring(dst.w)
      ac.storage[boxKey(sib, idx, "h")] = tostring(dst.h)
    end
  end
end

local function saveBox(screen, i)
  local b = state.boxes[screen] and state.boxes[screen][i]
  if not b then return end
  ac.storage[boxKey(screen, i, "u")] = tostring(b.u)
  ac.storage[boxKey(screen, i, "v")] = tostring(b.v)
  ac.storage[boxKey(screen, i, "w")] = tostring(b.w)
  ac.storage[boxKey(screen, i, "h")] = tostring(b.h)
  mirrorBoxToSiblings(screen, i)  -- keep paired screens in lockstep
  exportState()
end

-- Screens where the list slots share one width/height. Only the slot boxes
-- (those carrying a `slot` field) are synced — action boxes keep their own
-- size.
local function isUniformSizeScreen(screen)
  return screen == "carparts_list" or screen == "carparts_list_save"
      or screen == "design" or screen == "interior"
end

-- Push the W/H of the source slot box to all sibling SLOT boxes, without
-- writing to storage. Used for the live resize preview.
local function liveSyncUniformSize(screen, sourceIdx)
  if not isUniformSizeScreen(screen) then return end
  local boxes = state.boxes[screen]
  local src = boxes and boxes[sourceIdx]
  if not src or not src.slot then return end  -- only slot boxes drive the sync
  for i, b in ipairs(boxes) do
    if i ~= sourceIdx and b.slot then
      b.w = src.w
      b.h = src.h
    end
  end
end

-- Persist the synced slot sizes — call after the resize drag is released.
local function persistUniformSize(screen)
  if not isUniformSizeScreen(screen) then return end
  for i, b in ipairs(state.boxes[screen] or {}) do
    if b.slot then saveBox(screen, i) end
  end
end

--------------------------------------------------------------------------------
-- Screen texture + mesh cache
--------------------------------------------------------------------------------
local function applyScreen()
  if not state.screenMeshes or state.screenMeshes:size() == 0 then return end
  local s = SCREENS[state.screen] or SCREENS.main
  local tex = s.texture
  -- Interior edit OR poster browse swaps in the SAVE texture (action box
  -- becomes SAVE) without needing a separate screen entry. Posters have no
  -- edit step — direct save from the browse view.
  if state.screen == "interior"
     and (state.interiorEditMode
          or state.interiorBrowseCat == "posters") then
    tex = TEX_DIR .. "/screen_car_parts_list_save.png"
  end
  pcall(function()
    state.screenMeshes:setMaterialTexture("txDiffuse", tex)
  end)
end

-- One-shot SFX. Each call spawns a single-use audio event; with loop=false
-- the engine invalidates it after playback finishes and the GC reclaims it.
local function playSfx(file)
  pcall(function()
    local evt = ac.AudioEvent.fromFile({
      filename = file,
      use3D    = false,
      loop     = false,
    }, false)
    if evt then evt:start() end
  end)
end

local function gotoScreen(key, pushHistory)
  if not SCREENS[key] then return end
  local previous = state.screen
  if pushHistory ~= false and previous and previous ~= key then
    state.screenHistory[#state.screenHistory + 1] = previous
    if #state.screenHistory > 32 then
      table.remove(state.screenHistory, 1)
    end
  end
  state.screen       = key
  state.lastHoverKey = nil  -- reset so the first hover on the new screen plays
  applyScreen()

  -- Leaving the design page without pressing OK → drop the un-committed
  -- skin preview and revert the garage to the saved skin.
  if previous == "design" and key ~= "design" then
    setDesignSkin(storageGetNum(SK_DESIGN_SKIN, 1))
  end

  -- Leaving the interior page = cancel any in-progress edit (no save —
  -- only the OK box saves). Interior.loadInteriorObjects inside Interior.cancelInteriorEdit
  -- restores the last saved state.
  if previous == "interior" and key ~= "interior" then
    if state.interiorEditMode then Interior.cancelInteriorEdit() end
    Interior.despawnInteriorBrowse()
    state.interiorBrowseCat = nil
    state.lockedSlot        = nil
  end

  -- carparts_list  : single hover-preview part.
  -- carparts_list_save : edit mode — multiple parts placed via +/- buttons.
  -- Leaving the list family tears everything down.
  local leavingList = isPartsListScreen(previous) and not isPartsListScreen(key)
  -- Leaving the edit page without an explicit save = discard. The OK button
  -- on carparts_list_save calls commitEditorSnapshot before navigating, so
  -- if we still have a live snapshot here it means the user backed out via
  -- B / walk-away / category switch — roll the storage back.
  if previous == "carparts_list_save" and key ~= "carparts_list_save" then
    _editor.restore()
  end
  if key == "carparts_list" then
    -- The list page shows the saved design (the active preset) of the
    -- selected part — same edit parts as the editor, just non-editable.
    state.lockedSlot = nil
    state.editMode   = false
    despawnPreviewPart()
    if state.garageRef then
      state.previewPartIdx  = state.previewPartIdx or 1
      state.editPrimarySlot = state.previewPartIdx
      loadPresetIntoEdit(state.editorPreset)
    else
      despawnAllEditParts()
    end
  elseif key == "carparts_list_save" then
    state.lockedSlot   = nil
    state.editMode     = true
    state.editSelected = nil
    despawnPreviewPart()  -- single preview off; edit parts take over
    loadPresetIntoEdit(state.editorPreset)
  elseif leavingList then
    despawnPreviewPart()
    despawnAllEditParts()
    state.lockedSlot      = nil
    state.editMode        = false
    state.editPrimarySlot = nil
  end
end

local function goBack()
  local prev = table.remove(state.screenHistory)
  if prev and SCREENS[prev] then
    -- Route through gotoScreen (without re-pushing history) so the part
    -- spawn/despawn + preset-commit logic runs on back-navigation too.
    gotoScreen(prev, false)
  end
end

-- Leave the PC view. Shared by the EXIT PC button, the main-page
-- click-to-leave, and the walk-away proximity exit. Walking away from
-- the carparts editor without hitting OK on the save screen = discard,
-- matching the interior editor's behaviour.
local function exitPc()
  if state.screen == "carparts_list_save" then
    _editor.restore()
  end
  -- Interior edits are explicit-save-only — leaving the PC = discard.
  if state.interiorEditMode and Interior.cancelInteriorEdit then
    Interior.cancelInteriorEdit()
  end
  state.active        = false
  state.activeSince   = 0
  state.proxTriggered = false
  state.proxWasClose  = false
end

--------------------------------------------------------------------------------
-- Preview part + cam2 GeometryShot
--------------------------------------------------------------------------------
despawnPreviewPart = function()
  -- Bump the generation so any in-flight loadKN5Async whose callback
  -- hasn't fired yet sees myGen ~= state.previewLoadGen and disposes
  -- its ref instead of attaching it. Otherwise rapid spoiler/front
  -- cycling left orphaned KN5s permanently glued inside the garage —
  -- visible as a phantom spoiler_a (or whichever was first loaded)
  -- in the preview pane regardless of the current selection.
  state.previewLoadGen = (state.previewLoadGen or 0) + 1
  if state.previewPartRef then
    pcall(function() state.previewPartRef:dispose() end)
    state.previewPartRef = nil
  end
  -- previewShot is owned by the garage; do not dispose it here.
end

-- Computes the part's garage-local position. The previewOffset is added on
-- top of (cam2 pos + cam2 look × 1.5 m), so the default spawn always lands
-- in front of the second camera regardless of where it's aimed.
local function previewPartLocalPos()
  local lookN = state.cam2Look:clone():normalize()
  return vec3(
    state.cam2Pos.x + lookN.x * 1.5 + state.previewOffset.x,
    state.cam2Pos.y + lookN.y * 1.5 + state.previewOffset.y,
    state.cam2Pos.z + lookN.z * 1.5 + state.previewOffset.z)
end

local function positionPreviewPart()
  if not state.previewPartRef then return end
  pcall(function()
    state.previewPartRef:setPosition(previewPartLocalPos())
    state.previewPartRef:setRotation(vec3(0, 1, 0),
                                     math.rad(state.previewYawDeg))
  end)
end

spawnPreviewPart = function()
  if state.previewPartRef or not state.garageRef then return end
  local list = currentPartsList()
  local path = list[state.previewPartIdx] or list[1]
  if not path then return end
  state.previewLoadGen = (state.previewLoadGen or 0) + 1
  local myGen = state.previewLoadGen
  pcall(function()
    state.garageRef:loadKN5Async(path, function(err, ref)
      if err or not ref then return end
      -- Stale load (another spawn/despawn happened while we were
      -- async-loading): the ref is already attached to garageRef by
      -- loadKN5Async — dispose it explicitly so it doesn't linger as
      -- a phantom child in the preview shot.
      if myGen ~= state.previewLoadGen or state.previewPartRef then
        pcall(function() ref:dispose() end)
        return
      end
      state.previewPartRef = ref
      -- Paid parts (non _a/_b/_c) have an over-fine UV — fix per-load.
      do
        local pid = (path or ""):match("([^/\\]+)%.[kK][nN]5$")
        local letter = pid and pid:match("_([a-z])[%w_]*$")
        if letter and letter ~= "a" and letter ~= "b" and letter ~= "c" then
          pcall(function() ref:ensureUniqueMaterials() end)
          pcall(function() ref:setMaterialProperty("uvMultiplier",       0.233) end)
          pcall(function() ref:setMaterialProperty("normalUVMultiplier", 0.233) end)
        end
      end
      positionPreviewPart()
      -- previewShot is owned by the garage (created in onGarageSpawned) and
      -- already includes every child of garageRef, so the new part shows up
      -- automatically without recreating the shot.
    end)
  end)
end

--------------------------------------------------------------------------------
-- Interior spawn-position test object. Mirrors the SPAWN PREVIEW PART pattern
-- but for the shared interior spawn position: spawn a recognisable KN5 at
-- the current interiorSpawn, drag it with the gimbal, click SAVE INTERIOR
-- SPAWN POS to store its position as the new spawn.
--------------------------------------------------------------------------------
local spawnInteriorTest, despawnInteriorTest

despawnInteriorTest = function()
  if state.interiorTestRef then
    pcall(function() state.interiorTestRef:dispose() end)
    state.interiorTestRef = nil
  end
  state.interiorTestLocalPos = nil
  state.interiorTestCenter   = nil
end

spawnInteriorTest = function()
  if state.interiorTestRef or not state.garageRef then return end
  -- Couch_a is a clearly-shaped object that reads well at any angle, good
  -- as a visual marker for "where do interior objects spawn?".
  local path = (INTERIOR_VARIANTS.couch and INTERIOR_VARIANTS.couch[1])
            or (INTERIOR_VARIANTS.extra and INTERIOR_VARIANTS.extra[1])
  if not path then return end
  state.interiorTestLocalPos = state.interiorSpawn:clone()
  pcall(function()
    state.garageRef:loadKN5Async(path, function(err, ref)
      if err or not ref then return end
      state.interiorTestRef = ref
      state.interiorTestCenter = Interior.aabbCenter(ref)
      local p = state.interiorTestLocalPos
      local c = state.interiorTestCenter
      pcall(function()
        ref:setPosition(vec3(p.x - c.x, p.y - c.y, p.z - c.z))
      end)
    end)
  end)
end

--------------------------------------------------------------------------------
-- Interior browse + edit (Phase 2). Mirrors the carparts editor pattern but
-- without presets — a single per-garage list of placed instances.
--------------------------------------------------------------------------------
local SK_INTERIOR_OBJS = "ezy_pc_interior_objects"
-- Minimum distance (m) a placed object must be moved from its spawn point
-- before SAVE will keep it. Stops accidental "enter edit, do nothing, click
-- ok" instances from polluting the saved scene.
local INTERIOR_MOVE_MIN    = 0.5
local INTERIOR_MOVE_MIN_SQ = INTERIOR_MOVE_MIN * INTERIOR_MOVE_MIN

-- Horizontal pivot offset from the mesh AABB. Used so an object whose
-- vertices were exported at arbitrary Blender world coords still spawns
-- with its horizontal centre at the requested point.
-- Y is intentionally returned as 0 — per the user's Blender setup all
-- interior objects share the same baked floor level, so Y must not be
-- compensated (doing so would sink/lift them off the floor).
-- Posters: simple texture-swap category. Swap the txDiffuse of the garage
-- material POSTER_MATERIAL between user-provided PNGs.
Interior.applyPoster = function(idx)
  if not state.garageRef then return end
  if idx < 1 then idx = 1 end
  if idx > POSTER_COUNT then idx = POSTER_COUNT end
  -- Index 1 (Baners A) = restore captured original. 2..N = explicit PNG.
  local path = POSTER_TEXTURES[idx] or state.posterOrigTex
  if not path then return end
  pcall(function()
    local meshes = state.garageRef:findMeshes("material:" .. POSTER_MATERIAL)
    if meshes and meshes:size() > 0 then
      meshes:setMaterialTexture("txDiffuse", path)
    end
  end)
end

Interior.cyclePoster = function(dir)
  local n = POSTER_COUNT
  local i = (state.posterIdx or 1) + (dir or 1)
  if i < 1 then i = n end
  if i > n then i = 1 end
  state.posterIdx = i
  Interior.applyPoster(i)
end

Interior.savePosterIdx = function()
  ac.storage["ezy_pc_poster_idx"] = tostring(state.posterIdx or 1)
  exportState()
end

Interior.savePosterPreviewCam = function()
  local c = state.posterPreviewCam
  ac.storage["ezy_pc_pcam_px"] = tostring(c.pos.x)
  ac.storage["ezy_pc_pcam_py"] = tostring(c.pos.y)
  ac.storage["ezy_pc_pcam_pz"] = tostring(c.pos.z)
  ac.storage["ezy_pc_pcam_lx"] = tostring(c.look.x)
  ac.storage["ezy_pc_pcam_ly"] = tostring(c.look.y)
  ac.storage["ezy_pc_pcam_lz"] = tostring(c.look.z)
  exportState()
end

-- Per-(category, variantIdx) emissive multiplier on top of the default
-- (8,7,6) lamp glow. Only list entries that should differ from 1.0.
Interior.emissiveMul = {
  light = { [1] = 0.2 },  -- light_a — softer than the default lamp.
}

-- Make any "lights" material on a spawned interior object emissive so it
-- glows like the garage's ceiling lamps. The base value matches the garage
-- lamps (ksEmissive 8,7,6); scaled per-variant via emissiveMul above.
Interior.applyEmissive = function(ref, cat, variantIdx)
  if not ref then return end
  local mul = 1
  local byCat = Interior.emissiveMul[cat]
  if byCat and byCat[variantIdx] then mul = byCat[variantIdx] end
  pcall(function()
    for _, mat in ipairs({ "lights.001", "lights" }) do
      local meshes = ref:findMeshes("material:" .. mat)
      if meshes and meshes:size() > 0 then
        meshes:setMaterialProperty("ksEmissive",
          rgb(8 * mul, 7 * mul, 6 * mul))
        return
      end
    end
  end)
end

Interior.aabbCenter = function(ref)
  if not ref then return vec3(0, 0, 0) end
  local ok, minV, maxV = pcall(function() return ref:getLocalAABB() end)
  if not ok or not minV or not maxV then return vec3(0, 0, 0) end
  return vec3((minV.x + maxV.x) * 0.5,
              0,
              (minV.z + maxV.z) * 0.5)
end

Interior.getVariantIdx = function(cat)
  local v = INTERIOR_VARIANTS[cat]
  if not v or #v == 0 then return 1 end
  local i = state.interiorVariantIdx[cat] or 1
  if i < 1 then i = 1 end
  if i > #v then i = #v end
  return i
end

Interior.setVariantIdx = function(cat, idx)
  local v = INTERIOR_VARIANTS[cat]
  if not v or #v == 0 then return end
  if idx < 1 then idx = #v end
  if idx > #v then idx = 1 end
  state.interiorVariantIdx[cat] = idx
end

-- How many instances of slot i's category are currently placed.
Interior.countInteriorOfSlot = function(i)
  local cat = INTERIOR_TYPES[i]
  if not cat then return 0 end
  local c = 0
  for _, e in ipairs(state.interiorObjects) do
    if e.cat == cat then c = c + 1 end
  end
  return c
end

Interior.variantPath = function(cat, idx)
  local v = INTERIOR_VARIANTS[cat]
  return v and v[idx] or nil
end

Interior.despawnInteriorBrowse = function()
  -- Bumping the generation invalidates any KN5 load still in flight for the
  -- previous browse object — its callback disposes the ref instead of
  -- planting an untracked ghost in the scene.
  state.interiorBrowseGen = (state.interiorBrowseGen or 0) + 1
  if state.interiorBrowseRef then
    pcall(function() state.interiorBrowseRef:dispose() end)
    state.interiorBrowseRef = nil
  end
end

Interior.spawnInteriorBrowse = function()
  Interior.despawnInteriorBrowse()
  if not state.garageRef or not state.interiorBrowseCat then return end
  local idx = Interior.getVariantIdx(state.interiorBrowseCat)
  local path = Interior.variantPath(state.interiorBrowseCat, idx)
  if not path then return end
  local pos = state.interiorSpawn:clone()
  local myGen = state.interiorBrowseGen
  pcall(function()
    state.garageRef:loadKN5Async(path, function(err, ref)
      if err or not ref then return end
      -- Stale load: the user cycled on / left browse while this KN5 was
      -- still loading (big files like extra_c take a while). We own the
      -- ref — dispose it NOW; an untracked created object stays visible
      -- forever and its orphaned registry entry crashes the next session.
      if myGen ~= state.interiorBrowseGen then
        pcall(function() ref:dispose() end)
        return
      end
      state.interiorBrowseRef = ref
      -- AABB-centre offset: see Interior.positionInteriorObject for the why.
      local c = Interior.aabbCenter(ref)
      pcall(function()
        ref:setPosition(vec3(pos.x - c.x, pos.y - c.y, pos.z - c.z))
      end)
      Interior.applyEmissive(ref, state.interiorBrowseCat, idx)
    end)
  end)
end

Interior.cycleInteriorBrowse = function(dir)
  if not state.interiorBrowseCat then return end
  local idx = Interior.getVariantIdx(state.interiorBrowseCat) + (dir or 1)
  Interior.setVariantIdx(state.interiorBrowseCat, idx)
  Interior.spawnInteriorBrowse()
end

Interior.positionInteriorObject = function(e)
  if not e or not e.ref then return end
  pcall(function()
    local t = e.ref:getTransformationRaw()
    if not t then return end
    local yaw = math.rad(e.yawDeg or 0)
    local cy, sy = math.cos(yaw), math.sin(yaw)
    t.side:set(cy, 0, -sy)
    t.up:set(0, 1, 0)
    t.look:set(sy, 0, cy)
    -- Rotate the mesh AABB centre by the same yaw and subtract: the object
    -- centre lands exactly at e.pos regardless of where the KN5 vertices
    -- were authored.
    local c = e.centerLocal
    if c then
      local rcx =  c.x * cy + c.z * sy
      local rcz = -c.x * sy + c.z * cy
      t.position:set(e.pos.x - rcx, e.pos.y - c.y, e.pos.z - rcz)
    else
      t.position:set(e.pos.x, e.pos.y, e.pos.z)
    end
  end)
end

Interior.spawnInteriorObject = function(cat, variantIdx, pos, yawDeg, committed)
  if not state.garageRef then return nil end
  local path = Interior.variantPath(cat, variantIdx)
  if not path then return nil end
  local startPos = pos or state.interiorSpawn:clone()
  local entry = {
    cat        = cat,
    variantIdx = variantIdx,
    pos        = startPos,
    -- Snapshot of the spawn position — used by Interior.exitInteriorEdit to drop
    -- entries that were never actually moved by INTERIOR_MOVE_MIN.
    initialPos = vec3(startPos.x, startPos.y, startPos.z),
    yawDeg     = yawDeg or 0,
    -- true = loaded from storage (always kept on save). false = added this
    -- session (only kept if moved >= INTERIOR_MOVE_MIN from spawn).
    committed  = committed == true,
    ref        = nil,
  }
  state.interiorObjects[#state.interiorObjects + 1] = entry
  pcall(function()
    state.garageRef:loadKN5Async(path, function(err, ref)
      if err or not ref then
        for i, x in ipairs(state.interiorObjects) do
          if x == entry then table.remove(state.interiorObjects, i) break end
        end
        if state.interiorSelected == entry then state.interiorSelected = nil end
        return
      end
      -- Stale load: the entry was removed (preset switch / reset / undo)
      -- while the KN5 was still loading. Dispose immediately — otherwise
      -- the ref stays in the scene untracked and its orphaned registry
      -- entry crashes the next session start.
      local alive = false
      for _, x in ipairs(state.interiorObjects) do
        if x == entry then alive = true break end
      end
      if not alive then
        pcall(function() ref:dispose() end)
        return
      end
      entry.ref = ref
      entry.centerLocal = Interior.aabbCenter(ref)
      Interior.positionInteriorObject(entry)
      Interior.applyEmissive(ref, cat, variantIdx)
      -- One-shot debug: on the first interior spawn per session, dump the
      -- loaded KN5's structure so we can tell where the real pivot lives
      -- (root vs child transforms vs baked vertices) and pick the right
      -- compensation strategy.
      if not state.interiorSpawnDebugged then
        state.interiorSpawnDebugged = true
        pcall(function()
          local lines = { "cat=" .. tostring(cat) .. " variantIdx="
                          .. tostring(variantIdx), "path=" .. tostring(path) }
          local rt = ref:getTransformationRaw()
          if rt then
            lines[#lines+1] = string.format(
              "root.local.pos=(%.3f,%.3f,%.3f)",
              rt.position.x, rt.position.y, rt.position.z)
          end
          local rw = ref:getWorldTransformationRaw()
          if rw then
            lines[#lines+1] = string.format(
              "root.world.pos=(%.3f,%.3f,%.3f)",
              rw.position.x, rw.position.y, rw.position.z)
          end
          local n = ref:getChildrenCount() or 0
          lines[#lines+1] = "childrenCount=" .. tostring(n)
          for i = 1, math.min(n, 5) do
            local child = ref:getChild(i)
            if child then
              local ct = child:getTransformationRaw()
              local cw = child:getWorldTransformationRaw()
              local cp = ct and ct.position
              local cpw = cw and cw.position
              lines[#lines+1] = string.format(
                "child[%d] local.pos=(%s) world.pos=(%s)",
                i,
                cp and string.format("%.3f,%.3f,%.3f", cp.x, cp.y, cp.z) or "?",
                cpw and string.format("%.3f,%.3f,%.3f", cpw.x, cpw.y, cpw.z) or "?")
            end
          end
          local minV, maxV, num = ref:getLocalAABB()
          if minV and maxV then
            lines[#lines+1] = string.format(
              "aabb min=(%.3f,%.3f,%.3f) max=(%.3f,%.3f,%.3f) meshes=%s",
              minV.x, minV.y, minV.z, maxV.x, maxV.y, maxV.z, tostring(num))
          end
          local dbgPath = (ac.getFolder(ac.FolderID.ACAppsLua) or "")
            .. "\\TuningGarage\\addons\\tuning_garage\\dbg_interior_spawn.txt"
          io.save(dbgPath, table.concat(lines, "\n"))
        end)
      end
    end)
  end)
  return entry
end

Interior.despawnLastInteriorObject = function(cat)
  for i = #state.interiorObjects, 1, -1 do
    local e = state.interiorObjects[i]
    if e.cat == cat then
      if e.ref then pcall(function() e.ref:dispose() end) end
      if state.interiorSelected == e then state.interiorSelected = nil end
      table.remove(state.interiorObjects, i)
      return
    end
  end
end

Interior.despawnAllInteriorObjects = function()
  for _, e in ipairs(state.interiorObjects) do
    if e.ref then pcall(function() e.ref:dispose() end) end
  end
  state.interiorObjects = {}
  state.interiorSelected = nil
end

Interior.serializeInteriorObjects = function()
  local recs = {}
  for _, e in ipairs(state.interiorObjects) do
    recs[#recs + 1] = string.format("%s,%d,%.4f,%.4f,%.4f,%.1f",
      e.cat, e.variantIdx or 1, e.pos.x, e.pos.y, e.pos.z, e.yawDeg or 0)
  end
  return table.concat(recs, ";")
end

Interior.deserializeInteriorObjects = function(str)
  local out = {}
  if type(str) ~= "string" or str == "" then return out end
  for chunk in str:gmatch("[^;]+") do
    local cat, vi, x, y, z, yaw = chunk:match(
      "([%w_]+),(%d+),(%-?[%d.]+),(%-?[%d.]+),(%-?[%d.]+),(%-?[%d.]+)")
    if cat and INTERIOR_VARIANTS[cat] then
      out[#out + 1] = {
        cat        = cat,
        variantIdx = tonumber(vi),
        pos        = vec3(tonumber(x), tonumber(y), tonumber(z)),
        yawDeg     = tonumber(yaw),
      }
    end
  end
  return out
end

Interior.saveInteriorObjects = function()
  ac.storage[SK_INTERIOR_OBJS] = Interior.serializeInteriorObjects()
  exportState()
end

Interior.loadInteriorObjects = function()
  Interior.despawnAllInteriorObjects()
  local data = Interior.deserializeInteriorObjects(ac.storage[SK_INTERIOR_OBJS])
  for _, rec in ipairs(data) do
    Interior.spawnInteriorObject(rec.cat, rec.variantIdx, rec.pos, rec.yawDeg, true)
  end
end

-- Enter edit mode: hide browse preview, spawn the currently-browsed variant
-- as the first new instance (so the user has something to drag right away),
-- and start the camera at cam 1.
Interior.enterInteriorEdit = function()
  if state.interiorEditMode then return end
  state.interiorEditMode   = true
  state.interiorEditCamIdx = 1
  applyScreen()  -- swap to the SAVE texture
  Interior.despawnInteriorBrowse()
  if state.interiorBrowseCat then
    local idx = Interior.getVariantIdx(state.interiorBrowseCat)
    local e = Interior.spawnInteriorObject(state.interiorBrowseCat, idx)
    if e then state.interiorSelected = e end
  end
end

-- Drop in-session entries that were never actually moved from their spawn
-- point. Committed (loaded-from-storage) entries are always kept.
Interior.pruneUnmovedInteriorEntries = function()
  local keep = {}
  for _, e in ipairs(state.interiorObjects) do
    local moved = true
    if not e.committed and e.initialPos then
      local dx = e.pos.x - e.initialPos.x
      local dy = e.pos.y - e.initialPos.y
      local dz = e.pos.z - e.initialPos.z
      moved = (dx*dx + dy*dy + dz*dz) >= INTERIOR_MOVE_MIN_SQ
    end
    if e.committed or moved then
      e.committed = true   -- now saved → loaded-state for next session
      keep[#keep + 1] = e
    else
      if e.ref then pcall(function() e.ref:dispose() end) end
      if state.interiorSelected == e then state.interiorSelected = nil end
    end
  end
  state.interiorObjects = keep
end

-- OK in edit: persist the session. Uncommitted entries that didn't move at
-- least INTERIOR_MOVE_MIN are dropped (so accidental edit→ok cycles don't
-- pollute the saved scene). Then re-spawn the browse preview.
Interior.exitInteriorEdit = function()
  if not state.interiorEditMode then return end
  Interior.pruneUnmovedInteriorEntries()
  Interior.saveInteriorObjects()
  state.interiorEditMode = false
  state.interiorSelected = nil
  applyScreen()  -- swap back to the EDIT texture
  if state.interiorBrowseCat then Interior.spawnInteriorBrowse() end
end

-- Any non-OK exit from edit mode = throw away in-session changes. Reloading
-- from storage restores the last saved state cleanly.
Interior.cancelInteriorEdit = function()
  if not state.interiorEditMode then return end
  state.interiorEditMode = false
  state.interiorSelected = nil
  applyScreen()  -- swap back to the EDIT texture
  pcall(function() Interior.loadInteriorObjects() end)
end

--------------------------------------------------------------------------------
-- Edit-mode multi-part placement (carparts_list_save). Several parts can be
-- spawned at once, each tracked by its list-slot index. positions live in
-- garage-local space so they ride along if the garage moves.
--------------------------------------------------------------------------------

-- state.editParts is a flat array of entries; the same slot may appear
-- several times (multiple instances of one part).

-- How many instances of `slot` are currently placed.
local function countOfSlot(slot)
  local c = 0
  for _, e in ipairs(state.editParts) do
    if e.slot == slot then c = c + 1 end
  end
  return c
end

-- Default garage-local spawn position. The first part spawns at the base
-- position; every further part spawns a flat 5 cm above it — same horizontal
-- position, no stacking.
local function editPartDefaultPos(n)
  local base = previewPartLocalPos()
  local up   = ((n or 0) > 0) and 0.05 or 0
  return base + vec3(0, up, 0)
end

-- Writes a part entry's full transform (position + Y rotation + uniform
-- scale) into its matrix. No SceneReference:setScale exists, so scale is
-- baked into the basis vectors.
positionEditPart = function(e)
  if not e or not e.ref then return end
  pcall(function()
    local t = e.ref:getTransformationRaw()
    if not t then return end
    local s = e.scale or 1
    local m = mat4x4.scaling(vec3(s, s * (e.scaleUp or 1), s * (e.scaleLen or 1)))
    m = m:mul(mat4x4.rotation(math.rad(e.yaw or 0), vec3(0, 1, 0)))
    if (e.pitch or 0) ~= 0 then
      m = m:mul(mat4x4.rotation(math.rad(e.pitch), vec3(1, 0, 0)))
    end
    t:set(m:mul(mat4x4.translation(vec3(e.pos.x, e.pos.y, e.pos.z))))
  end)
end

-- Spawns a new instance of `slot`. pos/yaw/scale are optional (restore
-- path). Capped at MAX_PER_PART per slot and MAX_TOTAL overall. Returns the
-- entry (or nil if blocked).
spawnEditPart = function(slot, pos, yaw, scale, scaleLen, scaleUp, pitch)
  if not state.garageRef then return nil end
  local path = currentPartsList()[slot]
  if not path then return nil end
  if #state.editParts >= MAX_PARTS_TOTAL then return nil end
  if countOfSlot(slot) >= MAX_PARTS_PER_SLOT then return nil end
  local entry = {
    slot     = slot,
    path     = path,
    pos      = pos or editPartDefaultPos(#state.editParts),
    yaw      = yaw or state.previewYawDeg,
    scale    = scale or 1,
    scaleLen = scaleLen or 1,
    scaleUp  = scaleUp or 1,
    pitch    = pitch or 0,
    ref      = nil,
  }
  state.editParts[#state.editParts + 1] = entry
  pcall(function()
    state.garageRef:loadKN5Async(path, function(err, ref)
      if err or not ref then
        for i, x in ipairs(state.editParts) do
          if x == entry then table.remove(state.editParts, i) break end
        end
        if state.editSelected == entry then state.editSelected = nil end
        return
      end
      -- Stale load: entry was removed (despawnAllEditParts / despawnEditPart /
      -- category or preset switch) while the KN5 was still loading. The ref is
      -- already attached to garageRef, so dispose it explicitly — otherwise it
      -- orphans as a phantom part glued to the garage that never gets cleaned
      -- up, stacking with every browse/switch.
      local live = false
      for _, x in ipairs(state.editParts) do
        if x == entry then live = true break end
      end
      if not live then
        pcall(function() ref:dispose() end)
        return
      end
      entry.ref = ref
      -- Paid parts (non _a/_b/_c) UV fix — see TG.lua loadPart.
      do
        local pid = (path or ""):match("([^/\\]+)%.[kK][nN]5$")
        local lt  = pid and pid:match("_([a-z])[%w_]*$")
        if lt and lt ~= "a" and lt ~= "b" and lt ~= "c" then
          pcall(function() ref:ensureUniqueMaterials() end)
          pcall(function() ref:setMaterialProperty("uvMultiplier",       0.233) end)
          pcall(function() ref:setMaterialProperty("normalUVMultiplier", 0.233) end)
        end
      end
      positionEditPart(entry)
    end)
  end)
  return entry
end

-- Removes the last-placed instance of `slot`.
despawnEditPart = function(slot)
  for i = #state.editParts, 1, -1 do
    local e = state.editParts[i]
    if e.slot == slot then
      if e.ref then pcall(function() e.ref:dispose() end) end
      if state.editSelected == e then state.editSelected = nil end
      table.remove(state.editParts, i)
      return
    end
  end
end

despawnAllEditParts = function()
  for _, e in ipairs(state.editParts) do
    if e.ref then pcall(function() e.ref:dispose() end) end
  end
  state.editParts    = {}
  state.editSelected = nil
  state.gimbalDrag   = nil
end

--------------------------------------------------------------------------------
-- Preset persistence. Presets are per part: the part the user picked in the
-- list before pressing EDIT (editPrimarySlot) owns 3 presets. Each preset is
-- the list of placed parts as "slot,x,y,z,yaw,scale" records joined by ";",
-- stored under ezy_pc_preset_<category>_<primarySlot>_<n>.
--------------------------------------------------------------------------------
-- Assigns to the forward-declared local up top — both maxPresetIndex and
-- setEditorPreset reference it before this point in the file.
presetKey = function(cat, slot, n)
  return "ezy_pc_preset_" .. (cat or "spoiler")
         .. "_" .. tostring(slot or 0) .. "_" .. tostring(n)
end

-- Part-preset persistence. Composites are GLOBAL (no carID) so a reshaped part
-- applies to every car. ac.storage stays the live store, but a JSON file in the
-- mod's data folder is the durable source of truth: it survives ac.storage
-- cache-clears and travels with the mod. Rewritten on every save; at startup it
-- repopulates keys missing from ac.storage and, on first run, migrates the
-- existing ac.storage presets in. Hung on M, not a module-scope local, to
-- respect the LuaJIT 200-locals ceiling.
M._pstore = nil
M.pstorePath = function()
  return (ac.getFolder(ac.FolderID.ACAppsLua) or "")
         .. "\\TuningGarage\\data\\part_presets.json"
end
M.pstoreSave = function()
  pcall(function() io.save(M.pstorePath(), JSON.stringify(M._pstore or {})) end)
end
M.pstoreGet = function(key)
  if M._pstore and M._pstore[key] ~= nil then return M._pstore[key] end
  return ac.storage[key]
end
M.pstoreSet = function(key, value)
  M._pstore = M._pstore or {}
  M._pstore[key] = value
  ac.storage[key] = value
  M.pstoreSave()
end
M.pstoreLoad = function()
  M._pstore = {}
  local raw
  pcall(function() raw = io.load(M.pstorePath()) end)
  if raw and raw ~= "" then
    local ok, data = pcall(JSON.parse, raw)
    if ok and type(data) == "table" then M._pstore = data end
    for k, v in pairs(M._pstore) do
      if ac.storage[k] == nil or ac.storage[k] == "" then ac.storage[k] = v end
    end
  else
    for _, cat in ipairs(CATEGORIES) do
      local list = PARTS_BY_CATEGORY[cat] or {}
      for slot = 1, #list do
        for n = 1, 99 do
          local k = presetKey(cat, slot, n)
          local v = ac.storage[k]
          if v and v ~= "" then M._pstore[k] = v end
        end
      end
    end
    M.pstoreSave()
  end
end

-- Editor-session snapshot — gives the carparts editor proper "cancel"
-- semantics (mirrors Interior editor's explicit-save-only model).
--
-- Folded into ONE module-scope local because pc.lua is at LuaJIT's
-- 200-locals chunk ceiling — any new module-scope `local` risks killing
-- the chunk load and silently dropping the GARAGE tab. Fields on
-- _editor are free. (Declared as a forward local near the other forward
-- decls so gotoScreen/exitPc bind it as an upvalue.)
_editor = { snap = nil }
_editor.take = function()
  _editor.snap = {
    cat  = ac.storage[SK_CAR_CAT],
    slot = ac.storage[SK_CAR_SLOT],
  }
  if state.lastCategory and state.editPrimarySlot and state.editorPreset then
    _editor.snap.key  = presetKey(state.lastCategory,
                                   state.editPrimarySlot,
                                   state.editorPreset)
    _editor.snap.data = M.pstoreGet(_editor.snap.key)
  end
end
_editor.restore = function()
  local s = _editor.snap
  if not s then return end
  if s.cat  ~= nil then ac.storage[SK_CAR_CAT]  = s.cat  end
  if s.slot ~= nil then ac.storage[SK_CAR_SLOT] = s.slot end
  if s.key then M.pstoreSet(s.key, s.data ~= nil and s.data or "") end
  _editor.snap = nil
end
_editor.commit = function() _editor.snap = nil end

local function serializeEditParts()
  local recs = {}
  for _, e in ipairs(state.editParts) do
    recs[#recs + 1] = string.format("%d,%.4f,%.4f,%.4f,%.2f,%.4f,%.4f,%.4f,%.2f",
      e.slot, e.pos.x, e.pos.y, e.pos.z, e.yaw or 0, e.scale or 1,
      e.scaleLen or 1, e.scaleUp or 1, e.pitch or 0)
  end
  return table.concat(recs, ";")
end

-- Old 6-field records (slot,x,y,z,yaw,scale) stay readable: the trailing
-- scaleLen/scaleUp/pitch default to 1/1/0 when absent.
local function deserializeEditParts(str)
  local out = {}
  if type(str) ~= "string" or str == "" then return out end
  for chunk in str:gmatch("[^;]+") do
    local f = {}
    for v in chunk:gmatch("[^,]+") do f[#f + 1] = tonumber(v) end
    if f[1] then
      out[#out + 1] = {
        slot     = f[1],
        pos      = vec3(f[2] or 0, f[3] or 0, f[4] or 0),
        yaw      = f[5] or 0,
        scale    = f[6] or 1,
        scaleLen = f[7] or 1,
        scaleUp  = f[8] or 1,
        pitch    = f[9] or 0,
      }
    end
  end
  return out
end

-- Write the current edit parts into preset n of the primary part, then
-- refresh the car so the saved arrangement shows there too.
savePresetFromEdit = function(n)
  if not state.editPrimarySlot then return end
  M.pstoreSet(presetKey(state.lastCategory, state.editPrimarySlot, n),
    serializeEditParts())
  -- Live update ONLY if the part+preset just saved is exactly what the tuner
  -- app has equipped (tracked in state.attached, which the PC editor never
  -- touches). Otherwise the edit stays on the desk until the user selects that
  -- part+preset in the tuner app.
  local att = state.attached and state.attached[state.lastCategory]
  if att and att.slot == state.editPrimarySlot and att.preset == n and applyCarPreset then
    ac.storage[SK_CAR_CAT]  = state.lastCategory
    ac.storage[SK_CAR_SLOT] = tostring(state.editPrimarySlot)
    state.editorPreset      = n
    pcall(applyCarPreset)
    -- The composite is now on the car, but the tuner app's System A still shows
    -- its single stand-in part. Signal it to mark the type as composite-active
    -- and hide the single part (otherwise both show until a preset cycle). A set
    -- so several categories edited in one PC session all get reconciled.
    state.pendingCompositeSync = state.pendingCompositeSync or {}
    state.pendingCompositeSync[state.lastCategory] = true
  end
end

-- One-shot set { [category]=true } of carparts categories whose composite was
-- just applied to the car via an editor save, so the tuner app can hide their
-- single parts. Cleared on read.
function M.consumePendingCompositeSync()
  local c = state.pendingCompositeSync
  state.pendingCompositeSync = nil
  return c
end

-- Replace the edit parts with preset n of the primary part. An unsaved
-- (empty) preset falls back to the primary part at its default placement,
-- so every preset is "just the part" until the user saves something else.
loadPresetIntoEdit = function(n)
  despawnAllEditParts()
  local primary = state.editPrimarySlot
  if not primary then return end
  local data = deserializeEditParts(
    M.pstoreGet(presetKey(state.lastCategory, primary, n)))
  if #data == 0 then
    spawnEditPart(primary)                      -- empty preset → default part
  else
    for _, rec in ipairs(data) do
      spawnEditPart(rec.slot, rec.pos, rec.yaw, rec.scale,
                    rec.scaleLen, rec.scaleUp, rec.pitch)
    end
  end
  -- Gimbal targets the first instance of the primary part.
  for _, e in ipairs(state.editParts) do
    if e.slot == primary then state.editSelected = e break end
  end
  if not state.editSelected then
    state.editSelected = state.editParts[1]
  end
end

--------------------------------------------------------------------------------
-- Apply a preset onto the actual car. The preset's parts attach to the car
-- body (BODYTR): the primary part at its default mount (body origin), the
-- extras at the relative arrangement built in the editor. The garage is
-- spawned rotated 180° from the car, so garage-local X/Z offsets get flipped;
-- the relative yaw carries over unchanged.
--------------------------------------------------------------------------------
local function bodyNodeRef()
  local root = ac.findNodes("carRoot:0")
  if not root or root:size() == 0 then return nil end
  local body = root:findNodes("BODYTR")
  if not body or body:size() == 0 then return nil end
  return body
end

-- Car parts are tracked per category so multiple edited parts (a spoiler
-- composite AND a bumper composite, ...) coexist on the car. Each category has
-- its own generation counter so an in-flight async load is only invalidated by
-- a newer apply of the SAME category.
local function despawnCatParts(cat)
  state.carPartsByCat = state.carPartsByCat or {}
  local entries = state.carPartsByCat[cat]
  if entries then
    for _, e in ipairs(entries) do
      if e.ref then pcall(function() e.ref:dispose() end) end
    end
  end
  state.carPartsByCat[cat] = {}
  state.carCatGen = state.carCatGen or {}
  state.carCatGen[cat] = (state.carCatGen[cat] or 0) + 1
end

local function despawnCarParts()
  state.carPartsByCat = state.carPartsByCat or {}
  for cat in pairs(state.carPartsByCat) do despawnCatParts(cat) end
end

-- Writes a car part's transform (BODYTR-local): per-axis scale (uniform ×
-- height × length) → pitch → yaw → position. Mirrors positionEditPart so the
-- car matches the desk preview.
local function placeCarPart(ref, x, y, z, yawDeg, scale, scaleLen, scaleUp, pitchDeg, carLong)
  pcall(function()
    local t = ref:getTransformationRaw()
    if not t then return end
    local s = scale or 1
    -- Local frame: uniform scale + the part's own (PC-editor) length/height,
    -- matching the desk preview.
    local m = mat4x4.scaling(vec3(s, s * (scaleUp or 1), s * (scaleLen or 1)))
    m = m:mul(mat4x4.rotation(math.rad(yawDeg or 0), vec3(0, 1, 0)))
    -- Type-level SCALE LENGTH stretches the CAR's longitudinal axis (after the
    -- yaw), so a custom part's length slider behaves like a normal part's.
    if (carLong or 1) ~= 1 then
      m = m:mul(mat4x4.scaling(vec3(1, 1, carLong)))
    end
    if (pitchDeg or 0) ~= 0 then
      m = m:mul(mat4x4.rotation(math.rad(pitchDeg), vec3(1, 0, 0)))
    end
    t:set(m:mul(mat4x4.translation(vec3(x, y, z))))
  end)
end

-- Places one stored composite entry. Its relative-to-primary offset is scaled
-- (uniform + longitudinal) and tilted by the type-level group transform held on
-- `base` (= the tuner sliders), then mounted at base. Lets the tuner sliders
-- move/scale/tilt the whole composite without reloading any KN5.
-- base = { x, y, z, yaw, uScale, longS, tilt }.
local function applyEntryPlacement(e, base)
  if not (e and e.ref and base) then return end
  local uS = base.uScale or 1
  local lS = base.longS or 1
  local tD = base.tilt or 0
  local rx = e.rel.x * uS
  local ry = e.rel.y * uS
  local rz = e.rel.z * uS
  -- Tilt the arrangement about the lateral axis...
  if tD ~= 0 then
    local tr = math.rad(tD)
    local c, s = math.cos(tr), math.sin(tr)
    ry, rz = ry * c - rz * s, ry * s + rz * c
  end
  -- ...then orient it by the mount yaw, so extra parts sit relative to the
  -- yawed primary (e.g. a spoiler at -90°), not the unrotated body axes.
  if (base.yaw or 0) ~= 0 then
    local yr = math.rad(base.yaw)
    local c, s = math.cos(yr), math.sin(yr)
    rx, rz = rx * c + rz * s, -rx * s + rz * c
  end
  rz = rz * lS   -- stretch extra spacing along the CAR length (post-yaw)
  -- Per-part length (lenBase) stays local; the type SCALE LENGTH (lS) is the
  -- car-axis carLong arg so it matches a normal part.
  placeCarPart(e.ref, base.x + rx, base.y + ry, base.z + rz,
               base.yaw + (e.relYaw or 0),
               (e.sBase or 1) * uS, (e.lenBase or 1),
               (e.upBase or 1), (e.pitchBase or 0) + tD, lS)
end

applyCarPreset = function()
  local cat  = ac.storage[SK_CAR_CAT]
  local slot = tonumber(ac.storage[SK_CAR_SLOT] or "")
  if not cat or not slot then return end
  despawnCatParts(cat)
  local myGen = state.carCatGen[cat]
  local list = PARTS_BY_CATEGORY[cat]
  if not list then return end
  local body = bodyNodeRef()
  if not body then return end

  local raw = M.pstoreGet(presetKey(cat, slot, state.editorPreset))
  local data = deserializeEditParts(raw)
  if #data == 0 then
    -- No saved composite for this (cat, slot, preset). Don't fall back
    -- to spawning the primary at default — the main tuner already shows
    -- the primary via state.partSlot, doubling it up here was leaving a
    -- phantom spoiler_a (or whatever the last-touched slot was) glued
    -- to the car forever, even after switching to a different category.
    return
  end

  -- Primary record = first one whose slot matches the editor's primary.
  local primary = data[1]
  for _, rec in ipairs(data) do
    if rec.slot == slot then primary = rec break end
  end

  -- Mount the primary at the part type's body mount (passed from the tuning
  -- app via applyPartToCar) so a spoiler composite sits up/back like the
  -- spoiler instead of at the body origin. Extras sit relative to the primary.
  local base = (state.carBaseByCat and state.carBaseByCat[cat])
               or { x = 0, y = 0, z = 0, yaw = 0 }

  for _, rec in ipairs(data) do
    local path = list[rec.slot]
    if path then
      -- Desk offset expressed in the PRIMARY's local frame: rotate the
      -- desk delta by -primaryYaw (same axis convention as the mount-yaw
      -- rotation in applyEntryPlacement). That way the arrangement rides
      -- the primary rigidly no matter how the primary was oriented on the
      -- desk — a fixed 180° flip is only correct when it sat at yaw 180.
      -- The type-level group transform on `base` is applied in
      -- applyEntryPlacement, so the tuner sliders still move/scale/tilt
      -- the whole composite.
      local rel, relYaw
      if rec == primary then
        rel = vec3(0, 0, 0); relYaw = 0
      else
        local dx = rec.pos.x - primary.pos.x
        local dy = rec.pos.y - primary.pos.y
        local dz = rec.pos.z - primary.pos.z
        local pr = math.rad(primary.yaw or 0)
        local c, s = math.cos(pr), math.sin(pr)
        rel = vec3(dx * c - dz * s, dy, dx * s + dz * c)
        relYaw = (rec.yaw or 0) - (primary.yaw or 0)
      end
      local entry = {
        rel = rel, relYaw = relYaw,
        sBase = rec.scale or 1, lenBase = rec.scaleLen or 1,
        upBase = rec.scaleUp or 1, pitchBase = rec.pitch or 0,
      }
      state.carPartsByCat[cat] = state.carPartsByCat[cat] or {}
      state.carPartsByCat[cat][#state.carPartsByCat[cat] + 1] = entry
      pcall(function()
        body:loadKN5Async(path, function(err, ref)
          if err or not ref then return end
          if myGen ~= (state.carCatGen and state.carCatGen[cat]) then
            pcall(function() ref:dispose() end)  -- superseded — drop it
            return
          end
          entry.ref = ref
          applyEntryPlacement(entry, (state.carBaseByCat and state.carBaseByCat[cat]) or base)
          -- Paid parts (non _a/_b/_c) UV fix — see TG.lua loadPart.
          do
            local pid = (path or ""):match("([^/\\]+)%.[kK][nN]5$")
            local lt  = pid and pid:match("_([a-z])[%w_]*$")
            if lt and lt ~= "a" and lt ~= "b" and lt ~= "c" then
              pcall(function() ref:ensureUniqueMaterials() end)
              pcall(function() ref:setMaterialProperty("uvMultiplier",       0.233) end)
              pcall(function() ref:setMaterialProperty("normalUVMultiplier", 0.233) end)
            end
          end
        end)
      end)
    end
  end
end

local function cyclePreviewPart(dir)
  if not state.garageRef then return end
  local list = currentPartsList()
  local n = #list
  if n == 0 then return end
  state.previewPartIdx = ((state.previewPartIdx - 1 + dir) % n) + 1
  despawnPreviewPart()
  spawnPreviewPart()
  syncCategoryFromActive()  -- remember part idx per category
end

local function currentPreviewPartName()
  local list = currentPartsList()
  local path = list[state.previewPartIdx]
  if not path then return "" end
  return path:match("([^/\\]+)%.[kK][nN]5$") or path
end

--------------------------------------------------------------------------------
-- Hooks called by garage.lua
--------------------------------------------------------------------------------
function M.init()
  M.pstoreLoad()
  loadCam()
  loadDesignCam()
  loadInteriorCams()
  loadPoster()
  loadPcArea()
  loadPreviewPane()
  loadPresetPane()
  loadBoxes()
  -- Reconcile the two list pages into one shared layout: slot boxes follow
  -- carparts_list, action boxes (prev/ok/next) follow carparts_list_save.
  -- Self-healing — runs every init, mirroring keeps them synced afterwards.
  do
    local L = state.boxes.carparts_list
    local S = state.boxes.carparts_list_save
    if L and S then
      for i = 1, math.min(#L, #S) do
        if L[i].slot then
          mirrorBoxToSiblings("carparts_list", i)       -- slots: list → save
        elseif L[i].action then
          mirrorBoxToSiblings("carparts_list_save", i)  -- actions: save → list
        end
      end
    end
  end
  -- Same for the 4 store screens (store + the 3 info pages): `store` is
  -- canonical — push every box rect from store onto its siblings so the
  -- info pages inherit the user's layout without per-screen editing.
  do
    local S = state.boxes.store
    if S then
      for i = 1, #S do mirrorBoxToSiblings("store", i) end
    end
  end
  -- Migrate uniform-size screens: any leftover per-slot w/h from earlier
  -- versions gets clamped to the first slot's so the list reads uniform.
  for screen, _ in pairs(SCREENS) do
    if isUniformSizeScreen(screen) then
      liveSyncUniformSize(screen, 1)
      persistUniformSize(screen)
    end
  end
  loadAllCategoryConfigs()
  activateCategory(state.lastCategory or "spoiler")
  exportState()
  -- NO startup applyCarPreset: the PC editor doesn't auto-apply to the
  -- car. Only the tuning app applies.
  --
  -- One-shot cleanup for users who already accumulated stale car-mirror
  -- state under the OLD auto-apply behaviour. Wipes the live target so
  -- nothing tries to re-spawn it; the underlying composite preset payload
  -- under presetKey(...) stays intact so saved edits aren't lost.
  if ac.storage["ezy_pc_carmirror_cleanup_v1"] ~= "done" then
    ac.storage[SK_CAR_CAT]  = ""
    ac.storage[SK_CAR_SLOT] = ""
    ac.storage["ezy_pc_carmirror_cleanup_v1"] = "done"
  end
end

function M.onGarageSpawned(ref)
  state.garageRef = ref
  state.screen = "main"
  -- Fresh garage — drop any stale walking-mode glue state.
  state.garageGlued = false
  state.garageHome  = nil
  -- NO automatic applyCarPreset here either — see M.init.
  pcall(function()
    state.screenMeshes = ref:findMeshes("material:" .. SCREEN_MATERIAL)
    -- Make the PC screen glow like a monitor — emissive, at half the
    -- brightness of the ceiling lamps (those use ksEmissive 8,7,6).
    if state.screenMeshes and state.screenMeshes:size() > 0 then
      state.screenMeshes:setMaterialProperty("ksEmissive", rgb(4, 3.5, 3))
    end
  end)
  -- GeometryShot of the whole garage (and anything parented under it,
  -- including spawned preview parts). Main = full PBR shader pipeline (the
  -- one the game itself uses), so setAmbientColor is the real brightness
  -- lever. Neutral lighting (default) keeps scene lights off, so the bright
  -- ceiling lamps can't blow up the shot — only PREVIEW_AMBIENT controls it.
  pcall(function()
    state.previewShot = ac.GeometryShot(
      ref, vec2(PREVIEW_SHOT_RES, PREVIEW_SHOT_RES), 1, true,
      render.AntialiasingMode.None)
    state.previewShot:setShadersType(render.ShadersType.Main)
    state.previewShot:setAmbientColor(PREVIEW_AMBIENT)
  end)
  -- Capture the original lights material texture (Skin A) so it can be
  -- restored, then apply the saved garage skin.
  pcall(function()
    local meshes = ref:findMeshes("material:" .. DESIGN_MATERIAL)
    if meshes and meshes:size() > 0 then
      state.designOrigTex = meshes:getTextureSlotFilename(1, "txDiffuse")
    end
  end)
  -- Same for the posters material so Baners A can restore the default.
  pcall(function()
    local meshes = ref:findMeshes("material:" .. POSTER_MATERIAL)
    if meshes and meshes:size() > 0 then
      state.posterOrigTex = meshes:getTextureSlotFilename(1, "txDiffuse")
    end
  end)
  setDesignSkin(state.designSkin)
  applyScreen()
  -- Restore placed interior objects (saved per garage in ac.storage).
  pcall(function() Interior.loadInteriorObjects() end)
  -- Re-apply the user's saved poster texture.
  pcall(function() Interior.applyPoster(state.posterIdx or 1) end)
  -- Restore the active garage preset index (cycle UI uses it).
  pcall(function()
    state.garageActivePreset = math.max(1,
      math.floor(tonumber(ac.storage["tg_garage_active_preset"] or "1") or 1))
  end)
  -- Garage shot cam is now a hardcoded default (DEFAULT_GARAGE_SHOTCAM_*
  -- at the top of the file) — no per-user storage to restore.
  -- Refresh the exported defaults dump so the user can bake current values.
  pcall(exportState)
end

function M.onGarageDespawn()
  -- Commit any in-progress edit before the garage (and its parts) vanish.
  if state.screen == "carparts_list_save" then
    savePresetFromEdit(state.editorPreset)
  end
  despawnPreviewPart()
  despawnAllEditParts()
  despawnInteriorTest()
  Interior.despawnInteriorBrowse()
  Interior.despawnAllInteriorObjects()
  state.interiorEditMode = false
  state.interiorBrowseCat = nil
  if state.previewShot then
    pcall(function() state.previewShot:dispose() end)
    state.previewShot = nil
  end
  state.garageRef    = nil
  state.screenMeshes = nil
  state.active       = false
end

--------------------------------------------------------------------------------
-- Camera target (consumed by main app's computeFocusTarget)
--------------------------------------------------------------------------------
function M.computeCameraTarget()
  if not state.active or not state.hasCam or not state.garageRef then
    return nil
  end
  local worldM = state.garageRef:getWorldTransformationRaw()
  if not worldM then return nil end
  local pos  = worldM:transformPoint(state.camLocalPos)
  local look = worldM:transformVector(state.camLocalLook):clone():normalize()
  return pos, look
end

function M.isActive() return state.active end

-- Carparts editor preset (1..3), shared with the main Tuner app's toggle.
function M.getEditorPreset() return state.editorPreset end
function M.maxPresets()      return MAX_PRESETS end

-- Returns the multi-instance preset currently applied to the car, or nil if
-- none is set. Used by the website upload encoder so a saved "Spoiler A"
-- preset that's actually Spoiler A + B + C combined gets uploaded with all
-- parts + per-part offsets/yaw/scale. The reverse (applying a composite
-- snapshot) writes the same shape back via M.setCarPresetData below.
function M.getCarPresetData()
  local cat  = ac.storage[SK_CAR_CAT]
  local slot = tonumber(ac.storage[SK_CAR_SLOT] or "")
  local presetIdx = state.editorPreset or 1
  if not cat or not slot then return nil end
  local raw = M.pstoreGet(presetKey(cat, slot, presetIdx))
  if not raw or raw == "" then return nil end
  local data = deserializeEditParts(raw)
  if #data == 0 then return nil end
  local list = PARTS_BY_CATEGORY[cat] or {}
  local out = { category = cat, primarySlot = slot,
                presetIdx = presetIdx, parts = {} }
  for _, rec in ipairs(data) do
    local partFile = list[rec.slot]
    local partId   = partFile and partFile:match("([^/]+)%.kn5$") or nil
    out.parts[#out.parts + 1] = {
      slot     = rec.slot,
      partId   = partId,                      -- e.g. "spoiler_c"
      pos      = { x = rec.pos.x, y = rec.pos.y, z = rec.pos.z },
      yaw      = rec.yaw   or 0,
      scale    = rec.scale or 1,
      scaleLen = rec.scaleLen or 1,
      scaleUp  = rec.scaleUp or 1,
      pitch    = rec.pitch or 0,
    }
  end
  -- "Custom" = the user combined two or more parts into one piece. A single
  -- part stays non-custom even if repositioned/scaled (that's just placing the
  -- stock part) — so removing the extras again clears the CUSTOM badge.
  out.custom = #out.parts >= 2
  return out
end

-- Apply a composite preset onto the car (download path). Writes the
-- serialized form into ac.storage under the matching preset key, then
-- triggers applyCarPreset so the parts re-spawn.
function M.setCarPresetData(comp)
  if type(comp) ~= "table" or not comp.category or not comp.primarySlot then
    return false
  end
  local list = PARTS_BY_CATEGORY[comp.category]
  if not list then return false end
  local recs = {}
  for _, p in ipairs(comp.parts or {}) do
    -- Prefer slot if present; fall back to partId→slot lookup. This makes
    -- the format robust against parts-pack mismatches (unknown partId →
    -- fall back to the primarySlot so the user still sees something).
    local slot = tonumber(p.slot)
    if not slot and p.partId then
      for i, f in ipairs(list) do
        if f:find(p.partId, 1, true) then slot = i break end
      end
    end
    if not slot or not list[slot] then slot = comp.primarySlot end
    local pos = p.pos or { x = 0, y = 0, z = 0 }
    recs[#recs + 1] = string.format("%d,%.4f,%.4f,%.4f,%.2f,%.4f,%.4f,%.4f,%.2f",
      slot, tonumber(pos.x) or 0, tonumber(pos.y) or 0,
      tonumber(pos.z) or 0, tonumber(p.yaw) or 0,
      tonumber(p.scale) or 1, tonumber(p.scaleLen) or 1,
      tonumber(p.scaleUp) or 1, tonumber(p.pitch) or 0)
  end
  -- Downloads NEVER overwrite the user's own 3 default presets. Always
  -- pick the lowest free index >= MAX_PRESETS+1 (= 4) for this
  -- (category, primarySlot). If 4..99 are all full (extremely unlikely),
  -- wrap and overwrite slot 4 as a fallback ringbuffer.
  -- comp.presetIdx from the sender is intentionally ignored — it's the
  -- SENDER's slot index, irrelevant to the receiver's slot layout.
  local writeIdx
  for n = MAX_PRESETS + 1, 99 do
    local v = M.pstoreGet(presetKey(comp.category, comp.primarySlot, n))
    if not v or v == "" then writeIdx = n; break end
  end
  if not writeIdx then writeIdx = MAX_PRESETS + 1 end
  M.pstoreSet(presetKey(comp.category, comp.primarySlot, writeIdx),
    table.concat(recs, ";"))
  ac.storage[SK_CAR_CAT]  = comp.category
  ac.storage[SK_CAR_SLOT] = tostring(comp.primarySlot)
  state.editorPreset = writeIdx
  -- No applyCarPreset here: the download caller sets the matching System A
  -- part slot + preset and re-applies through the tuner so the composite lands
  -- at its proper body mount instead of the body origin.
  local pid = comp.primaryPartId
  if not pid then
    local pf = list[comp.primarySlot]
    pid = pf and pf:match("([^/]+)%.[kK][nN]5$") or nil
  end
  return { category = comp.category, primaryPartId = pid, presetIdx = writeIdx }
end
function M.cycleEditorPreset(dir)
  local upper = maxPresetIndex(state.lastCategory,
                               state.editPrimarySlot or state.previewPartIdx)
  local n = state.editorPreset + (dir or 1)
  if n > upper then n = 1
  elseif n < 1 then n = upper end
  setEditorPreset(n)
end

-- Tuning-app entry point: make (category, partId, presetN) the active car part.
-- Resolves the slot from partId, points the editor + storage target at it, then
-- either spawns the saved composite onto the car (returns true → the caller
-- hides its single-part stand-in) or, when that preset has no saved composite,
-- clears any composite so the plain single part shows (returns false).
function M.applyPartToCar(category, partId, presetN, bx, by, bz, byaw, uScale, longS, tiltDeg)
  local list = PARTS_BY_CATEGORY[category]
  if not list then return false end
  local slot
  if partId then
    for i, f in ipairs(list) do
      if f:find(partId, 1, true) then slot = i break end
    end
  end
  if not slot then return false end
  state.lastCategory    = category
  state.previewPartIdx  = slot
  state.editPrimarySlot = slot
  state.editorPreset    = presetN or state.editorPreset or 1
  state.carBaseByCat = state.carBaseByCat or {}
  state.carBaseByCat[category] = { x = bx or 0, y = by or 0, z = bz or 0, yaw = byaw or 0,
                                   uScale = uScale or 1, longS = longS or 1, tilt = tiltDeg or 0 }
  -- Record what the TUNER APP actually attached for this category. Distinct
  -- from SK_CAR_CAT/SLOT (which entering the PC editor also overwrites), so the
  -- live-update-on-save check only fires for the genuinely-equipped part.
  state.attached = state.attached or {}
  state.attached[category] = { slot = slot, preset = state.editorPreset }
  ac.storage[SK_CAR_CAT]  = category
  ac.storage[SK_CAR_SLOT] = tostring(slot)
  local raw = M.pstoreGet(presetKey(category, slot, state.editorPreset))
  if raw and raw ~= "" then
    if applyCarPreset then pcall(applyCarPreset) end
    return true
  end
  despawnCatParts(category)
  return false
end

function M.clearCarPartsFor(cat)
  despawnCatParts(cat)
  if state.attached then state.attached[cat] = nil end
end
function M.clearCarParts() despawnCarParts() end

-- Lightweight re-place of an already-spawned composite (no KN5 reload) — used
-- on every tuner-slider change so positioning/scaling/tilting a custom part is
-- as smooth as a normal part.
function M.repositionCarParts(cat, bx, by, bz, byaw, uScale, longS, tiltDeg)
  state.carBaseByCat = state.carBaseByCat or {}
  state.carBaseByCat[cat] = { x = bx or 0, y = by or 0, z = bz or 0, yaw = byaw or 0,
                              uScale = uScale or 1, longS = longS or 1, tilt = tiltDeg or 0 }
  local entries = state.carPartsByCat and state.carPartsByCat[cat]
  if not entries then return end
  for _, e in ipairs(entries) do
    if e.ref then applyEntryPlacement(e, state.carBaseByCat[cat]) end
  end
end

-- Returns a composite (for broadcasting): { primaryPartId, parts = {records} }
-- for (category, partId, preset), or nil if none saved.
function M.getComposite(category, partId, preset)
  local list = PARTS_BY_CATEGORY[category]
  if not list then return nil end
  local slot
  if partId then
    for i, f in ipairs(list) do
      if f:find(partId, 1, true) then slot = i break end
    end
  end
  if not slot then return nil end
  local raw = M.pstoreGet(presetKey(category, slot, preset or 1))
  if not raw or raw == "" then return nil end
  local data = deserializeEditParts(raw)
  if #data == 0 then return nil end
  local out = { category = category, primarySlot = slot,
                primaryPartId = partId, parts = {} }
  for _, rec in ipairs(data) do
    local pf  = list[rec.slot]
    local pid = pf and pf:match("([^/]+)%.[kK][nN]5$") or nil
    out.parts[#out.parts + 1] = {
      slot = rec.slot, partId = pid,
      pos = { x = rec.pos.x, y = rec.pos.y, z = rec.pos.z },
      yaw = rec.yaw or 0, scale = rec.scale or 1,
      scaleLen = rec.scaleLen or 1, scaleUp = rec.scaleUp or 1, pitch = rec.pitch or 0,
    }
  end
  out.custom = #out.parts >= 2
  return out
end

-- Spawn a broadcast composite onto a REMOTE car's body. Mirrors applyCarPreset
-- but targets carRoot:<carIdx> and tracks refs per (carIdx, category) with a
-- generation guard so a newer snapshot can't leave orphans. Base mount is
-- computed by the caller from its own parts.lua (cross-client consistent).
function M.spawnRemoteComposite(carIdx, cat, primaryPartId, parts, bx, by, bz, byaw,
                                uScale, longS, tiltDeg)
  local root = ac.findNodes("carRoot:" .. tostring(carIdx))
  if not root or root:size() == 0 then return end
  local body = root:findNodes("BODYTR")
  if not body or body:size() == 0 then return end
  local list = PARTS_BY_CATEGORY[cat]
  if not list or type(parts) ~= "table" then return end

  state.remoteParts = state.remoteParts or {}
  state.remoteParts[carIdx] = state.remoteParts[carIdx] or {}
  local prev = state.remoteParts[carIdx][cat]
  if prev then
    for _, e in ipairs(prev) do if e.ref then pcall(function() e.ref:dispose() end) end end
  end
  state.remoteParts[carIdx][cat] = {}
  state.remoteGen = state.remoteGen or {}
  local gkey = tostring(carIdx) .. ":" .. cat
  state.remoteGen[gkey] = (state.remoteGen[gkey] or 0) + 1
  local myGen = state.remoteGen[gkey]

  -- Identical group transform to the local car, from the sender's slider
  -- values — keeps a remote car visually identical to what its owner sees.
  local base = { x = bx or 0, y = by or 0, z = bz or 0, yaw = byaw or 0,
                 uScale = uScale or 1, longS = longS or 1, tilt = tiltDeg or 0 }
  local primary = parts[1]
  for _, rec in ipairs(parts) do
    if rec.partId == primaryPartId then primary = rec break end
  end
  if not primary then return end

  for _, rec in ipairs(parts) do
    local path
    if rec.partId then
      for _, f in ipairs(list) do
        if f:find(rec.partId, 1, true) then path = f break end
      end
    end
    path = path or list[1]
    local rel, relYaw
    if rec == primary then
      rel = vec3(0, 0, 0); relYaw = 0
    else
      -- Same primary-local-frame math as applyCarPreset so remote cars
      -- reproduce the sender's arrangement exactly.
      local pp = primary.pos or { x = 0, y = 0, z = 0 }
      local rp = rec.pos or { x = 0, y = 0, z = 0 }
      local dx = (rp.x or 0) - (pp.x or 0)
      local dy = (rp.y or 0) - (pp.y or 0)
      local dz = (rp.z or 0) - (pp.z or 0)
      local pr = math.rad(primary.yaw or 0)
      local c, s = math.cos(pr), math.sin(pr)
      rel = vec3(dx * c - dz * s, dy, dx * s + dz * c)
      relYaw = (rec.yaw or 0) - (primary.yaw or 0)
    end
    local entry = {
      rel = rel, relYaw = relYaw,
      sBase = rec.scale or 1, lenBase = rec.scaleLen or 1,
      upBase = rec.scaleUp or 1, pitchBase = rec.pitch or 0,
    }
    state.remoteParts[carIdx][cat][#state.remoteParts[carIdx][cat] + 1] = entry
    pcall(function()
      body:loadKN5Async(path, function(err, ref)
        if err or not ref then return end
        if myGen ~= (state.remoteGen and state.remoteGen[gkey]) then
          pcall(function() ref:dispose() end)
          return
        end
        entry.ref = ref
        applyEntryPlacement(entry, base)
      end)
    end)
  end
end

--------------------------------------------------------------------------------
-- GARAGE PRESET system. Same shape as the carparts editor presets:
--   * 3 user-editable defaults at slots 1..3 — never overwritten by
--     community downloads.
--   * Downloads land at the lowest free slot >= 4.
-- Each preset is one JSON blob in ac.storage with the entire garage state:
--   { skin, posterIdx, interior = [...], shotCam = {pos,look} }
-- shotCam is captured from sim.cameraPosition/Look (typically F7 free cam)
-- and stored in GARAGE-LOCAL coords so it survives garage respawns. When
-- the website upload pipeline asks for the screenshot camera, we project
-- shotCam back through the current garage transform.
--------------------------------------------------------------------------------
-- Storage keys inlined as literals at usage sites instead of being held
-- as module-level local constants — pc.lua sits right at the LuaJIT
-- 200-locals-per-chunk ceiling, so every constant counts.

-- Build a Lua table representing the live garage state. The screenshot
-- camera is intentionally NOT included — it's a global mod-side setting
-- used to take every garage upload's preview from the same angle, NOT
-- per-preset data the website cares about.
function M.getGarageUploadData()
  local data = {
    skin      = state.designSkin or 1,
    posterIdx = state.posterIdx or 1,
    interior  = {},
  }
  for _, e in ipairs(state.interiorObjects or {}) do
    if e.committed and e.cat and e.variantIdx then
      data.interior[#data.interior + 1] = {
        cat        = e.cat,
        variantIdx = e.variantIdx,
        pos        = { x = e.pos.x, y = e.pos.y, z = e.pos.z },
        yawDeg     = e.yawDeg or 0,
      }
    end
  end
  return data
end

-- Apply a garage-state table onto the live garage. Used both by preset
-- LOAD (in-mod) and by the website DOWNLOAD path.
function M.applyGarageStateExport(data)
  if type(data) ~= "table" then return end
  if data.skin then
    local s = math.max(1, math.floor(tonumber(data.skin) or 1))
    state.designSkin = s
    pcall(function() setDesignSkin(s); commitDesignSkin() end)
  end
  if data.posterIdx then
    local p = math.max(1, math.floor(tonumber(data.posterIdx) or 1))
    state.posterIdx = p
    pcall(function() Interior.applyPoster(p); Interior.savePosterIdx() end)
  end
  if data.interior then
    pcall(function() Interior.despawnAllInteriorObjects() end)
    state.interiorObjects = {}
    for _, rec in ipairs(data.interior) do
      if rec.cat and rec.variantIdx and rec.pos then
        local entry
        pcall(function()
          entry = Interior.spawnInteriorObject(
            rec.cat, rec.variantIdx,
            vec3(tonumber(rec.pos.x) or 0,
                 tonumber(rec.pos.y) or 0,
                 tonumber(rec.pos.z) or 0),
            tonumber(rec.yawDeg) or 0,
            true)  -- committed
        end)
      end
    end
    pcall(function() Interior.saveInteriorObjects() end)
  end
  if data.shotCam and data.shotCam.pos and data.shotCam.look then
    state.garageShotCam = {
      pos  = vec3(tonumber(data.shotCam.pos.x)  or 0,
                  tonumber(data.shotCam.pos.y)  or 0,
                  tonumber(data.shotCam.pos.z)  or 0),
      look = vec3(tonumber(data.shotCam.look.x) or 0,
                  tonumber(data.shotCam.look.y) or 0,
                  tonumber(data.shotCam.look.z) or 1),
    }
  else
    state.garageShotCam = nil
  end
end

-- Highest existing garage preset slot. Floor of 3 (user defaults always
-- navigable even when empty).
function M.maxGaragePresets()
  local maxN = 3
  for n = 4, 99 do
    local v = ac.storage["tg_garage_preset_" .. n]
    if v and v ~= "" then maxN = n end
  end
  return maxN
end

function M.activeGaragePreset() return state.garageActivePreset or 1 end

-- True when the garage 3D model is currently spawned in the world. Used by
-- the SHARE tab to disable garage uploads cleanly when there's no scene to
-- screenshot.
function M.isGarageSpawned() return state.garageRef ~= nil end

-- SAVE current live garage state into the active preset slot.
function M.saveGaragePreset()
  local n = state.garageActivePreset or 1
  local data = M.getGarageUploadData()
  pcall(function()
    ac.storage["tg_garage_preset_" .. n] = JSON.stringify(data)
  end)
end

-- LOAD a preset by index into the live garage state. The live layout is
-- auto-saved into the slot being left first, so switching presets never
-- discards work — the only way to drop a layout is RESET GARAGE LAYOUT.
function M.loadGaragePreset(n)
  n = tonumber(n) or 1
  if state.garageRef then pcall(M.saveGaragePreset) end
  local raw = ac.storage["tg_garage_preset_" .. n]
  if not raw or raw == "" then
    -- Empty slot: start it CLEAN with the stock layout instead of carrying
    -- the previous preset's live state over (that state was auto-saved into
    -- its own slot above, so nothing is lost). The slot fills on the next
    -- switch-away via the same auto-save.
    state.garageActivePreset = n
    ac.storage["tg_garage_active_preset"] = tostring(n)
    M.applyGarageStateExport({ skin = 1, posterIdx = 1, interior = {} })
    return
  end
  local ok, data = pcall(JSON.parse, raw)
  if not ok or type(data) ~= "table" then return end
  state.garageActivePreset = n
  ac.storage["tg_garage_active_preset"] = tostring(n)
  M.applyGarageStateExport(data)
end

function M.cycleGaragePreset(dir)
  local upper = M.maxGaragePresets()
  local n = (state.garageActivePreset or 1) + (dir or 1)
  if n > upper then n = 1
  elseif n < 1 then n = upper end
  M.loadGaragePreset(n)
end

-- Reset the live garage layout to stock: no placed interior objects,
-- default skin and posters. With presets auto-saving on every switch,
-- the reset also overwrites the ACTIVE slot — it is the one deliberate
-- "discard this layout" action.
function M.resetGarageLayout()
  M.applyGarageStateExport({ skin = 1, posterIdx = 1, interior = {} })
  pcall(M.saveGaragePreset)
end

-- DEV-only button. Captures the current sim camera (typically F7
-- free cam) as garage-local pos+look, overwrites the in-memory
-- DEFAULT_GARAGE_SHOTCAM, and triggers an exportState dump so the new
-- values can be copied out of exported_state.txt and pasted back into
-- DEFAULT_GARAGE_SHOTCAM_POS / LOOK at the top of pc.lua.
-- Does NOT persist to ac.storage — re-baking is the workflow, not
-- per-user persistence.
function M.captureGarageShotCam()
  if not state.garageRef then return false end
  local sim = ac.getSim()
  if not sim or not sim.cameraPosition or not sim.cameraLook then return false end
  local worldM = state.garageRef:getWorldTransformationRaw()
  if not worldM then return false end
  local inv = worldM:inverse()
  local p = inv:transformPoint(vec3(sim.cameraPosition.x, sim.cameraPosition.y, sim.cameraPosition.z))
  local l = inv:transformVector(vec3(sim.cameraLook.x, sim.cameraLook.y, sim.cameraLook.z))
  state.garageShotCam = { pos = p, look = l }
  -- Persist so the override survives AC reloads.
  pcall(function()
    ac.storage["tg_garage_shotcam_user"] = JSON.stringify({
      pos  = { x = p.x, y = p.y, z = p.z },
      look = { x = l.x, y = l.y, z = l.z },
    })
  end)
  pcall(function() if exportState then exportState() end end)
  return true
end

-- Returns world pos/look for the active preset's screenshot cam, or nil
-- if none is set. The TG.lua garage-upload pipeline calls this; nil
-- means "fall back to the F5 orbit shot".
function M.getGarageShotCamWorld()
  if not state.garageShotCam or not state.garageRef then return nil end
  local worldM = state.garageRef:getWorldTransformationRaw()
  if not worldM then return nil end
  local pos  = worldM:transformPoint(state.garageShotCam.pos)
  local look = worldM:transformVector(state.garageShotCam.look)
  return pos, look
end

-- Captures the live cam pose as state.altGarageShotCam (garage-local),
-- dev workflow same as captureGarageShotCam — values land in
-- exported_state.txt for re-bake into the state init.
function M.captureAltGarageShotCam()
  if not state.garageRef then return false end
  local sim = ac.getSim()
  if not sim or not sim.cameraPosition or not sim.cameraLook then return false end
  local worldM = state.garageRef:getWorldTransformationRaw()
  if not worldM then return false end
  local inv = worldM:inverse()
  local p = inv:transformPoint(vec3(sim.cameraPosition.x, sim.cameraPosition.y, sim.cameraPosition.z))
  local l = inv:transformVector(vec3(sim.cameraLook.x, sim.cameraLook.y, sim.cameraLook.z))
  state.altGarageShotCam = { pos = p, look = l }
  pcall(function()
    ac.storage["tg_garage_altshotcam_user"] = JSON.stringify({
      pos  = { x = p.x, y = p.y, z = p.z },
      look = { x = l.x, y = l.y, z = l.z },
    })
  end)
  pcall(function() if exportState then exportState() end end)
  return true
end

-- Returns an array of world-coord poses for additional garage cams,
-- shot alongside the main garage upload. Current policy:
-- ONLY the first interior preview cam. Alt cam + interior cams 2..4
-- skipped — alt is currently captured at the same pose as the main
-- garage cam (redundant) and cams 2..4 weren't wanted in the bundle.
-- Easy to extend later by adding entries; iteration is generic.
function M.getGarageAdditionalCams()
  if not state.garageRef then return {} end
  local worldM = state.garageRef:getWorldTransformationRaw()
  if not worldM then return {} end
  local out = {}
  local c = state.interiorCams and state.interiorCams[1]
  if c and c.pos and c.look then
    out[#out + 1] = {
      pos  = worldM:transformPoint(c.pos),
      look = worldM:transformVector(c.look),
    }
  end
  return out
end

-- Save a downloaded garage payload into the lowest free slot >= 4 and
-- load it (user defaults at 1..3 are never overwritten — same rule as
-- the carparts editor).
function M.acceptDownloadedGarage(data)
  if type(data) ~= "table" then return false end
  local writeIdx
  for n = 4, 99 do
    local v = ac.storage["tg_garage_preset_" .. n]
    if not v or v == "" then writeIdx = n; break end
  end
  if not writeIdx then writeIdx = 4 end
  pcall(function()
    ac.storage["tg_garage_preset_" .. writeIdx] = JSON.stringify(data)
  end)
  state.garageActivePreset = writeIdx
  ac.storage["tg_garage_active_preset"] = tostring(writeIdx)
  M.applyGarageStateExport(data)
  return true
end

-- One-shot action queue from the GARAGE tab buttons to the main Tuner
-- app, which owns the web.post / API-key state. The button writes a
-- string into state.pendingGarageAction; TG.lua's script.update calls
-- M.consumePendingGarageAction() once per frame, runs the matching
-- upload/download flow, and clears it.
function M.consumePendingGarageAction()
  local a = state.pendingGarageAction
  state.pendingGarageAction = nil
  return a
end

-- TG.lua pushes its state.carShots into ours (state.carShotsForExport)
-- before triggering refreshExportedState — pc.lua can't see TG.lua's
-- module state directly, so the bridge is data-in / dump-out.
function M.setCarShotsForExport(carShots)
  state.carShotsForExport = carShots
end
function M.refreshExportedState()
  pcall(function() if exportState then exportState() end end)
end

-- DEV-only dump: writes every sim + car(0) field that plausibly differs
-- between TrafficTool walking and AC F7 free cam. Appends one snapshot
-- per click into dbg_camstate.txt with a header line. The goal is to
-- find a single boolean / integer field that's TRUE in walking and
-- FALSE in F7 (or vice versa) so we can gate the proximity trigger on
-- it instead of just sim.cameraMode==6 (which is the same in both).
function M.dumpCamState()
  pcall(function()
    local path = (ac.getFolder(ac.FolderID.ACAppsLua) or "")
      .. "\\TuningGarage\\addons\\tuning_garage\\dbg_camstate.txt"
    local prev = io.load(path) or ""
    if #prev > 16000 then prev = prev:sub(-8000) end
    local out = { prev, string.format(
      "\n========== DUMP %s (game t=%.1f) ==========",
      os.date("%H:%M:%S"), os.clock()) }
    local function L(s) out[#out + 1] = s end
    local function fmtVec(v)
      if not v then return "nil" end
      local ok, x = pcall(function() return v.x end)
      if not ok or not x then return tostring(v) end
      return string.format("(%.2f, %.2f, %.2f)", v.x, v.y or 0, v.z or 0)
    end
    local sim = ac.getSim()
    L("--- SIM ---")
    if sim then
      for _, k in ipairs({
        "cameraMode", "driveableCameraMode", "carCameraIndex",
        "trackCamerasSet", "focusedCar", "closelyFocusedCar",
        "isFreeCameraOutside", "isFocusedOnInterior",
        "isInteriorView", "isCameraOnBoard", "isShowroomMode",
        "isReplayActive", "isPaused", "isLive",
        "orbitOnboardCamera", "cameraJumped",
      }) do
        pcall(function() L("  " .. k .. " = " .. tostring(sim[k])) end)
      end
      pcall(function() L("  cameraPosition = " .. fmtVec(sim.cameraPosition)) end)
      pcall(function() L("  cameraLook     = " .. fmtVec(sim.cameraLook)) end)
    else
      L("  (sim = nil)")
    end
    L("--- CAR(0) ---")
    local c = ac.getCar(0)
    if c then
      for _, k in ipairs({
        "isAIControlled", "isActiveDriver", "isInPit",
        "isInPitLane", "speedKmh", "gear",
        "extendedPhysics", "extraA", "extraB",
      }) do
        pcall(function() L("  " .. k .. " = " .. tostring(c[k])) end)
      end
      pcall(function() L("  position = " .. fmtVec(c.position)) end)
      pcall(function() L("  driverEyesPosition = " .. fmtVec(c.driverEyesPosition)) end)
    else
      L("  (car(0) = nil)")
    end
    L("--- pedPlayer subtree ---")
    pcall(function()
      local ped = ac.findNodes("pedPlayer")
      if not ped then L("  pedPlayer = NIL") return end
      L(string.format("  pedPlayer:size()=%d", ped:size()))
      for i = 1, math.min(ped:size(), 3) do
        pcall(function()
          local ch = ped:getChild(i)
          if ch then
            local p
            pcall(function() p = ch:getWorldTransformationRaw().position end)
            L(string.format("  child(%d) worldPos=%s", i, fmtVec(p)))
          end
        end)
      end
    end)
    io.save(path, table.concat(out, "\n"))
  end)
end

-- Surface the dynamic upper bound to the main Tuner app so the "PRESET
-- N / M" label shows the real count instead of the static MAX_PRESETS=3.
function M.currentMaxPresets()
  return maxPresetIndex(state.lastCategory,
                        state.editPrimarySlot or state.previewPartIdx)
end

function M.maxPresetsForPart(cat, partId)
  local list = PARTS_BY_CATEGORY[cat]
  if not list then return MAX_PRESETS end
  local slot
  if partId then
    for i, f in ipairs(list) do
      if f:find(partId, 1, true) then slot = i break end
    end
  end
  return maxPresetIndex(cat, slot)
end

--------------------------------------------------------------------------------
-- Proximity trigger for TrafficTool walking mode.
--   TrafficTool spawns the on-foot player as a model under a node named
--   'pedPlayer' (carsRoot > pedPlayer > model). Reading that node's child
--   world transform gives the walking player's position even while our PC
--   camera is grabbed, so we can both enter and leave the PC view by
--   distance. Returns nil when not in walking mode (no such node).
--------------------------------------------------------------------------------
-- Debug: written to dbg_proximity.txt so the proximity path can be diagnosed
-- without the game in front of us. walkDbg records why getWalkPlayerPos
-- failed (if it did).
local walkDbg = "?"
local dbgProxT = 0
local dbgProxLines = {}
local function writeProxDebug(line)
  if os.clock() - dbgProxT < 0.3 then return end
  dbgProxT = os.clock()
  dbgProxLines[#dbgProxLines + 1] = string.format("[t=%.1f] %s", os.clock(), line)
  while #dbgProxLines > 40 do table.remove(dbgProxLines, 1) end
  pcall(function() io.save((ac.getFolder(ac.FolderID.ACAppsLua) or "")
    .. "\\TuningGarage\\addons\\tuning_garage\\dbg_proximity.txt",
    table.concat(dbgProxLines, "\n")) end)
end

-- Returns the on-foot player's world position, or nil. TrafficTool parks the
-- ped model at y = -1000 while it's hidden/inactive — that reading is not a
-- real position, so it counts as nil.
-- DIAG: one-shot dump of everything we can find about pedPlayer + alternative
-- on-foot indicators. Overwrites itself every call so the file always reflects
-- the latest scan. Remove once map-robust detection is in.
local dbgPedScanT = 0
local function dumpPedScan()
  if os.clock() - dbgPedScanT < 0.5 then return end
  dbgPedScanT = os.clock()
  local out = {}
  local function L(s) out[#out + 1] = s end
  local function fmtPos(p)
    return p and string.format("(%.2f,%.2f,%.2f)", p.x, p.y, p.z) or "?"
  end
  local function nodeName(n)
    local nm
    pcall(function() nm = n:name() end)
    return nm or "?"
  end
  local function nodePos(n)
    local p
    pcall(function() p = n:getWorldTransformationRaw().position end)
    return p
  end

  L(string.format("[t=%.1f] ped-scan", os.clock()))

  -- pedPlayer itself
  pcall(function()
    local ped = ac.findNodes("pedPlayer")
    if not ped then L("pedPlayer = NIL") return end
    L(string.format("pedPlayer:size()=%d worldPos=%s name=%s",
      ped:size(), fmtPos(nodePos(ped)), nodeName(ped)))
    for i = 1, math.min(ped:size(), 8) do
      pcall(function()
        local c = ped:getChild(i)
        if not c then L(string.format("  child(%d) = NIL", i)) return end
        L(string.format("  child(%d) name=%s size=%d worldPos=%s",
          i, nodeName(c), c:size(), fmtPos(nodePos(c))))
        for j = 1, math.min(c:size(), 4) do
          pcall(function()
            local g = c:getChild(j)
            if g then
              L(string.format("    grand(%d.%d) name=%s size=%d worldPos=%s",
                i, j, nodeName(g), g:size(), fmtPos(nodePos(g))))
            end
          end)
        end
      end)
    end
  end)

  -- Alternative node names to try
  local alts = { "AC_PED", "AC_PED_PLAYER", "pedPlayer:yes", "ped_player",
                 "playerPed", "pedestrianPlayer" }
  for _, nm in ipairs(alts) do
    pcall(function()
      local n = ac.findNodes(nm)
      if n and n:size() > 0 then
        L(string.format("ALT %s: size=%d worldPos=%s",
          nm, n:size(), fmtPos(nodePos(n))))
      end
    end)
  end

  -- carsRoot children with 'ped' in name
  pcall(function()
    local cr = ac.findNodes("carsRoot:yes")
    if cr then
      L(string.format("carsRoot:yes size=%d", cr:size()))
      for i = 1, math.min(cr:size(), 30) do
        pcall(function()
          local c = cr:getChild(i)
          if c then
            local nm = nodeName(c)
            if nm and (nm:lower():find("ped") or nm:lower():find("player")
                       or nm:lower():find("walk")) then
              L(string.format("  carsRoot.child(%d) name=%s size=%d pos=%s",
                i, nm, c:size(), fmtPos(nodePos(c))))
            end
          end
        end)
      end
    end
  end)

  -- CSP indicators — each in its OWN pcall so a single missing field
  -- doesn't kill the whole block.
  local sim
  pcall(function() sim = ac.getSim() end)
  local function simField(name)
    pcall(function() L("sim." .. name .. "=" .. tostring(sim and sim[name])) end)
  end
  simField("cameraMode")
  simField("isInteriorView")
  simField("isCameraOnBoard")
  simField("isShowroomMode")
  simField("isReplayActive")
  simField("focusedCar")
  simField("cameraIndex")
  pcall(function() L("sim.cameraPosition=" .. fmtPos(sim and sim.cameraPosition)) end)
  pcall(function() L("sim.cameraLook=" .. fmtPos(sim and sim.cameraLook)) end)
  pcall(function() L("ac.getCameraMode()=" .. tostring(ac.getCameraMode())) end)
  pcall(function() L("ac.currentCameraMode()=" .. tostring(ac.currentCameraMode())) end)
  pcall(function()
    local c = ac.getCar(0)
    L("car(0).isActiveDriver=" .. tostring(c and c.isActiveDriver))
  end)
  pcall(function()
    local c = ac.getCar(0)
    L("car(0).position=" .. fmtPos(c and c.position))
  end)
  pcall(function()
    local c = ac.getCar(0)
    L("car(0).speedKmh=" .. tostring(c and c.speedKmh))
  end)

  -- Try a wider set of node patterns
  local moreAlts = { "pedPlayer:0", "FBX: cory.fbx", "Armature",
                     "trafficToolPlayer", "ttPlayer", "AC_PLAYER_WALK",
                     "playerWalk", "walkPlayer", "freeCam" }
  for _, nm in ipairs(moreAlts) do
    pcall(function()
      local n = ac.findNodes(nm)
      if n and n:size() > 0 then
        L(string.format("ALT2 %s: size=%d worldPos=%s",
          nm, n:size(), fmtPos(nodePos(n))))
      end
    end)
  end

  pcall(function() io.save((ac.getFolder(ac.FolderID.ACAppsLua) or "")
    .. "\\TuningGarage\\addons\\tuning_garage\\dbg_ped_scan.txt",
    table.concat(out, "\n")) end)
end

-- Map-robust walking-mode detection. The `pedPlayer` scene node is unreliable
-- across tracks: on some maps TrafficTool moves child(1) to the live player
-- position, on others it leaves it parked at y=-1000 forever. The map-
-- independent signal is sim.cameraMode == 6 (AC's Free camera mode, which
-- TrafficTool's walking mode uses) combined with !isReplayActive (replays
-- also use Free cam). sim.cameraPosition is then the player at eye level —
-- good enough for proximity (the trigger uses horizontal distance only).
-- Falls back to the legacy pedPlayer probe so maps where it DOES work keep
-- working unchanged.
-- ac.grabCamera causes sim.cameraMode to flip to 6 (Free) for a single
-- frame during the grab transition. Without debouncing we'd false-positive
-- "walking" on that 1-frame flip, triggering exitPc via the stale-button-
-- view killer (line ~2297) and creating a swing→reset→swing flicker. Real
-- TrafficTool walking holds cameraMode=6 indefinitely, so requiring N
-- consecutive frames cleanly separates the two.
local CM6_SETTLE_FRAMES = 3
local function getWalkPlayerPos()
  local pos
  pcall(function()
    local sim = ac.getSim()
    if not sim then walkDbg = "no sim" return end
    if sim.isReplayActive then walkDbg = "replay active" return end
    -- If we ourselves are holding a grabbed camera, sim.cameraMode is
    -- forced to 6 (Free) for the entire grab — that's OUR doing, not
    -- TrafficTool walking. Skip the cameraMode signal in that case.
    if sim.cameraMode == 6 and sim.cameraPosition
       and not state.ourCamGrab then
      state.cm6Frames = (state.cm6Frames or 0) + 1
      if state.cm6Frames >= CM6_SETTLE_FRAMES then
        pos = sim.cameraPosition
        walkDbg = "ok (cameraMode=6 settled)"
        return
      end
      walkDbg = "cm=6 settling " .. tostring(state.cm6Frames)
      return
    end
    state.cm6Frames = 0
    if sim.cameraMode == 6 and state.ourCamGrab then
      walkDbg = "cm=6 (our grab — ignored)"
      return
    end
    -- Fallback: legacy pedPlayer probe (worked on some tracks).
    local ped = ac.findNodes("pedPlayer")
    if not ped or ped:size() == 0 then
      walkDbg = "cameraMode=" .. tostring(sim.cameraMode) .. " no pedPlayer"
      return
    end
    local model = ped:getChild(1)
    if not model or model:size() == 0 then
      walkDbg = "pedPlayer has no child"
      return
    end
    local m = model:getWorldTransformationRaw()
    if not m then walkDbg = "child has no world transform" return end
    local p = m.position
    if p.y < -100 then
      walkDbg = "cameraMode=" .. tostring(sim.cameraMode) .. " ped y=-1000"
      return
    end
    pos = p
    walkDbg = "ok (pedPlayer)"
  end)
  return pos
end

-- World position the player must reach to trigger the PC: the PC-view camera
-- spot (garage-local), shifted 1.5m AWAY from the PC (negative cam-look) so
-- the trigger zone sits in the room interior, not pressed against the wall
-- behind the PC. camLocalPos itself stays the PC viewer's exact position.
local PROX_ANCHOR_BACK = 2.5  -- m; shift along -camLocalLook
local function getPcAnchorWorld()
  if not state.garageRef then return nil end
  local m
  if state.garageGlued and state.garageHome then
    -- Garage is glued to the camera; its real "stand here" anchor is its
    -- home transform (home is local — convert to world via the parent).
    m = state.garageHome
    local parent = state.garageRef:getParent()
    if parent then
      local pw = parent:getWorldTransformationRaw()
      if pw then m = state.garageHome:mul(pw) end
    end
  else
    m = state.garageRef:getWorldTransformationRaw()
  end
  if not m then return nil end
  local lookLen = math.sqrt(
    state.camLocalLook.x * state.camLocalLook.x +
    state.camLocalLook.y * state.camLocalLook.y +
    state.camLocalLook.z * state.camLocalLook.z)
  if lookLen < 1e-6 then lookLen = 1 end
  local backLocal = vec3(
    state.camLocalPos.x - state.camLocalLook.x / lookLen * PROX_ANCHOR_BACK,
    state.camLocalPos.y,
    state.camLocalPos.z - state.camLocalLook.z / lookLen * PROX_ANCHOR_BACK)
  return m:transformPoint(backLocal)
end

-- Called every frame from garage.lua's update. dt drives the debounce that
-- keeps a single bad ped reading from flickering the PC view on/off.
function M.updateProximity(dt)
  dt = dt or 0.016
  -- P-key toggle for the walking trigger. Edge-detect down→up so each
  -- press flips the flag exactly once. Same key TrafficTool uses for
  -- enter/leave walking, so the two stay in sync as long as the user
  -- doesn't enter/exit walking by other means (= the accepted edge case).
  do
    local pDown = false
    pcall(function() pDown = ac.isKeyDown(ac.KeyIndex.P) end)
    if pDown and not state.pKeyWasDown then
      state.walkingTriggerArmed = not state.walkingTriggerArmed
      -- If a PC view is currently open when P fires, drop it so TrafficTool
      -- can claim/release the camera cleanly. Closes the cockpit-GO TO PC-then-P
      -- cam-fight crash.
      if state.active then exitPc() end
    end
    state.pKeyWasDown = pDown
  end
  local pedPos    = getWalkPlayerPos()
  local nowOnFoot = pedPos ~= nil
  local wasOnFoot = state.onFoot == true
  state.onFoot = nowOnFoot

  -- DIAG: capture every onFoot transition (unthrottled append) so brief
  -- flips between throttled writeProxDebug frames are visible.
  if wasOnFoot ~= nowOnFoot then
    local cm
    pcall(function() cm = ac.getSim().cameraMode end)
    local line = string.format(
      "[t=%.2f] onFoot %s→%s walkDbg=%s cm=%s active=%s proxTrig=%s",
      os.clock(),
      tostring(wasOnFoot), tostring(nowOnFoot),
      tostring(walkDbg), tostring(cm),
      tostring(state.active), tostring(state.proxTriggered))
    pcall(function()
      local path = (ac.getFolder(ac.FolderID.ACAppsLua) or "")
        .. "\\TuningGarage\\addons\\tuning_garage\\dbg_onfoot_flips.txt"
      local prev = io.load(path) or ""
      if #prev > 8000 then prev = prev:sub(-4000) end
      io.save(path, prev .. line .. "\n")
    end)
  end

  if not nowOnFoot then
    -- Clean walking→driving transition (e.g. P hotkey back into the car):
    -- exit the PC view immediately instead of waiting out PROX_LOST_GRACE.
    if wasOnFoot and state.proxTriggered then
      exitPc()
      state.proxLost = 0
      writeProxDebug("walk=N (" .. walkDbg ..
                     ") transition→exit active=" .. tostring(state.active))
      return
    end
    -- No usable on-foot position — could be a transient hide frame, so
    -- debounce before treating it as "left walking mode".
    state.proxLost = (state.proxLost or 0) + dt
    if state.proxLost > PROX_LOST_GRACE and state.proxTriggered then
      exitPc()
    end
    local cm
    pcall(function() cm = ac.getSim().cameraMode end)
    writeProxDebug(string.format("walk=N (%s) lost=%.2f active=%s cm=%s",
      walkDbg, state.proxLost, tostring(state.active), tostring(cm)))
    return
  end
  state.proxLost = 0

  -- (Removed an old "drop stale button-opened PC view on walking" branch —
  -- it killed the walking re-arm and blocked proximity triggers in the
  -- common click-GO-TO-PC-then-walk flow. Button views just persist now;
  -- exit by walking away, pressing EXIT PC, or P-hotkey.)

  local anchor = getPcAnchorWorld()
  if not anchor then
    writeProxDebug("walk=Y anchor=NIL garage=" ..
                   tostring(state.garageRef ~= nil))
    return
  end
  local dx, dz = pedPos.x - anchor.x, pedPos.z - anchor.z
  local d = math.sqrt(dx * dx + dz * dz)

  if state.active then
    -- Leave by walking away — debounced. Gated on proxWasClose: the user
    -- must have been physically close at some point during this session
    -- before walk-away can exit. Without this, clicking GO TO PC from far
    -- (e.g. from the tuner window across the garage) would walk-away-exit
    -- 0.4s after activation, before the view has a chance to stick.
    if state.proxTriggered then
      if d < PROX_TRIGGER_DIST then state.proxWasClose = true end
      if state.proxWasClose and d > PROX_REARM_DIST then
        state.proxFar = (state.proxFar or 0) + dt
        if state.proxFar > PROX_FAR_GRACE then exitPc() end
      else
        state.proxFar = 0
      end
    end
  else
    state.proxFar = 0
    if not state.proxArmed and d > PROX_REARM_DIST then
      state.proxArmed = true
    end
    if state.proxArmed and d < PROX_TRIGGER_DIST
       and state.walkingTriggerArmed then
      -- Direction filter (F): only trigger when the PC is in front of
      -- the camera (horizontal cone, dot > 0.5 ≈ within 60°). User
      -- physically rotating away or flying past doesn't trip it. Same
      -- value of sim.cameraMode == 6 covers both TrafficTool walking
      -- and AC F7 free cam, so without this we'd false-trigger every
      -- time the user happens to glide past the PC in F7.
      local sim   = ac.getSim()
      local cam   = sim and sim.cameraPosition
      local look  = sim and sim.cameraLook
      local pass  = false
      if cam and look then
        local dxA, dzA = anchor.x - cam.x, anchor.z - cam.z
        local dlen     = math.sqrt(dxA * dxA + dzA * dzA)
        local lx, lz   = look.x, look.z
        local llen     = math.sqrt(lx * lx + lz * lz)
        if dlen > 1e-4 and llen > 1e-4 then
          local dotFwd = (dxA / dlen) * (lx / llen)
                       + (dzA / dlen) * (lz / llen)
          pass = dotFwd > 0.5
        end
      end
      if pass then
        state.active        = true
        state.activeSince   = os.clock()
        state.proxTriggered = true
        state.proxArmed     = false
      end
    end
  end

  local cm
  pcall(function() cm = ac.getSim().cameraMode end)
  writeProxDebug(string.format(
    "walk=Y d=%.2f armed=%s trig=%s ACTIVE=%s far=%.2f cm=%s\n" ..
    "  ped=(%.1f,%.1f,%.1f) anchor=(%.1f,%.1f,%.1f)",
    d, tostring(state.proxArmed), tostring(state.proxTriggered),
    tostring(state.active), state.proxFar or 0, tostring(cm),
    pedPos.x, pedPos.y, pedPos.z, anchor.x, anchor.y, anchor.z))
end

--------------------------------------------------------------------------------
-- Walking-mode PC view: glue the garage to the camera.
--   The AC camera cannot be moved in TrafficTool walking mode — TrafficTool
--   owns it and no script camera API overrides it (proven over many
--   attempts). So instead of moving the camera to the garage, we move the
--   GARAGE to the camera: every frame the garage SceneReference (which we
--   own outright — TrafficTool never touches it) is placed so that, from the
--   live walking camera, it sits exactly where it would relative to the
--   saved PC camera. Visually identical to switching to the PC view.
--     G_world = G_pc * inverse(K_pc) * K_world
--   G_pc    = the garage's home world transform (keeps its scale).
--   K_pc    = the PC camera's world placement (from the saved garage-local
--             camera projected through G_pc).
--   K_world = the live walking camera's world placement.
--   Driving mode is untouched: the main app's camera grab works there.
--------------------------------------------------------------------------------
-- FOV for the PC view on foot — matches the main app's SHOWROOM_FOV so the
-- glued view looks identical to the in-car PC view. Restored on exit.
local WALK_CAM_FOV = 35
local dbgWalkT = 0
local dbgWalkLines = {}
local function writeWalkDebug(line)
  if os.clock() - dbgWalkT < 0.3 then return end
  dbgWalkT = os.clock()
  dbgWalkLines[#dbgWalkLines + 1] = string.format("[t=%.1f] %s", os.clock(), line)
  while #dbgWalkLines > 40 do table.remove(dbgWalkLines, 1) end
  pcall(function() io.save((ac.getFolder(ac.FolderID.ACAppsLua) or "")
    .. "\\TuningGarage\\addons\\tuning_garage\\dbg_walkcam.txt",
    table.concat(dbgWalkLines, "\n")) end)
end

-- Build an orthonormal placement matrix (local -> parent) from a position
-- and a facing. Pure arithmetic: only READS .x/.y/.z of the inputs and
-- never calls a method on them — sim-state vectors are const, and CSP's
-- vec3:cross / :normalize write in place, which crashes on a const vector.
-- Rows side/up/look follow AC's identity convention (side = up x forward).
local function placementMatrix(pos, look, up)
  local fl = math.sqrt(look.x * look.x + look.y * look.y + look.z * look.z)
  if fl < 1e-9 then fl = 1 end
  local fx, fy, fz = look.x / fl, look.y / fl, look.z / fl
  -- side = up x forward
  local sx = up.y * fz - up.z * fy
  local sy = up.z * fx - up.x * fz
  local sz = up.x * fy - up.y * fx
  local sl = math.sqrt(sx * sx + sy * sy + sz * sz)
  if sl < 1e-9 then sl = 1 end
  sx, sy, sz = sx / sl, sy / sl, sz / sl
  -- up = forward x side  (re-orthogonalized)
  local ux = fy * sz - fz * sy
  local uy = fz * sx - fx * sz
  local uz = fx * sy - fy * sx
  return mat4x4(
    vec4(sx, sy, sz, 0),
    vec4(ux, uy, uz, 0),
    vec4(fx, fy, fz, 0),
    vec4(pos.x, pos.y, pos.z, 1))
end

-- Restore the garage to its home transform + the camera FOV, and unhide the
-- player character. Safe to call when the garage is already gone.
local function unglueGarage()
  if not state.garageGlued then return end
  if state.garageRef and state.garageHome then
    pcall(function()
      state.garageRef:getTransformationRaw():set(state.garageHome)
    end)
  end
  if state.savedFov then
    pcall(function() ac.setCameraFOV(state.savedFov) end)
  end
  pcall(function()
    local ped = ac.findNodes("pedPlayer")
    if ped and ped:size() > 0 then ped:setVisible(true) end
  end)
  state.garageGlued = false
end

function M.updateWalkCamera(dt)
  local glue = state.active and state.onFoot
               and state.garageRef ~= nil and state.hasCam
  if not glue then
    unglueGarage()
    return
  end

  -- Rising edge: remember the garage's home transform + current FOV so both
  -- can be put back when the PC view ends.
  if not state.garageGlued then
    pcall(function()
      state.garageHome = state.garageRef:getTransformationRaw():clone()
    end)
    pcall(function() state.savedFov = ac.getCameraFOV() end)
    state.lastCamLook = nil  -- fresh extrapolation history per session
    state.garageGlued = true
  end

  if not state.garageHome then return end

  local sim = ac.getSim()
  if not sim or not sim.cameraPosition then return end

  local dbgHome, dbgComputed, dbgNow
  local ok, err = pcall(function()
    -- Garage parent transform (handles a non-identity parent node).
    local parentW
    local parent = state.garageRef:getParent()
    if parent then parentW = parent:getWorldTransformationRaw() end

    -- G_pc: the garage's HOME world transform (keeps its scale + rotation).
    local gPc = parentW and state.garageHome:mul(parentW) or state.garageHome
    dbgHome = gPc.position:clone()

    -- K_pc: the PC camera's world placement — the saved garage-local camera
    -- projected through the home transform.
    local kPc = placementMatrix(
      gPc:transformPoint(state.camLocalPos),
      gPc:transformVector(state.camLocalLook),
      vec3(0, 1, 0))
    -- K_world: the walking camera, extrapolated one render step forward to
    -- cancel the 1-frame lag (our update runs before TrafficTool moves the
    -- camera). Position uses sim.cameraPositionDelta; the look direction has
    -- no delta field, so we keep last frame's value and extrapolate it the
    -- same way. Implausibly large jumps (teleport / mode switch) skip the
    -- extrapolation so it can't overshoot.
    local cp, cl = sim.cameraPosition, sim.cameraLook

    local px, py, pz = cp.x, cp.y, cp.z
    local d = sim.cameraPositionDelta
    if d and d.x * d.x + d.y * d.y + d.z * d.z <= 1.0 then
      px, py, pz = px + d.x, py + d.y, pz + d.z
    end

    local lx, ly, lz = cl.x, cl.y, cl.z
    local pl = state.lastCamLook
    if pl then
      local ex, ey, ez = cl.x - pl.x, cl.y - pl.y, cl.z - pl.z
      if ex * ex + ey * ey + ez * ez <= 0.1 then
        lx, ly, lz = cl.x + ex, cl.y + ey, cl.z + ez
      end
    end
    state.lastCamLook = vec3(cl.x, cl.y, cl.z)

    local kWorld = placementMatrix(
      vec3(px, py, pz), vec3(lx, ly, lz), sim.cameraUp)

    -- Garage-KN5 -> camera-space must match the PC view:
    --   G_world = G_pc * inverse(K_pc) * K_world
    local garageWorld = gPc:mul(kPc:inverse()):mul(kWorld)
    dbgComputed = garageWorld.position:clone()

    local gLocal = garageWorld
    if parentW then gLocal = garageWorld:mul(parentW:inverse()) end
    state.garageRef:getTransformationRaw():set(gLocal)
  end)

  pcall(function()
    dbgNow = state.garageRef:getWorldTransformationRaw().position:clone()
  end)

  -- FOV match + hide the player character (it would float in the room).
  pcall(function() ac.setCameraFOV(WALK_CAM_FOV) end)
  pcall(function()
    local ped = ac.findNodes("pedPlayer")
    if ped and ped:size() > 0 then ped:setVisible(false) end
  end)

  local function fmt(v)
    return v and string.format("(%.0f,%.0f,%.0f)", v.x, v.y, v.z) or "?"
  end
  writeWalkDebug(string.format(
    "ok=%s err=%s home=%s computed=%s now=%s cam=%s",
    tostring(ok), tostring(err),
    fmt(dbgHome), fmt(dbgComputed), fmt(dbgNow), fmt(sim.cameraPosition)))
end

function M.isOnFoot() return state.onFoot == true end

-- Set by TuningGarage.lua every frame: true while it holds a grabbed camera
-- (cam.ref ~= nil). When true, sim.cameraMode==6 is FROM us, not from
-- TrafficTool walking — getWalkPlayerPos must ignore the cameraMode signal
-- in that case to avoid false-positive "on foot" detection during driving-
-- mode GO TO PC swings (which would otherwise trip the line-2297 stale-
-- button-view killer and create a swing→reset flicker).
function M.setOurCamGrab(b) state.ourCamGrab = (b == true) end

-- Hold any arrow key for this long (seconds) to leave the PC view.
local EXIT_KEY_HOLD = 0.5

-- Tap action on the interior screen: cycles a variant in browse mode,
-- rotates the selected instance + steps the room camera in edit mode, or
-- swaps the poster texture in posters browse.
local function onInteriorArrow(dir)
  if state.interiorEditMode then
    if state.interiorSelected then
      state.interiorSelected.yawDeg =
        ((state.interiorSelected.yawDeg or 0) + 90 * dir) % 360
      Interior.positionInteriorObject(state.interiorSelected)
      if dir > 0 then
        state.interiorEditCamIdx = (state.interiorEditCamIdx % 4) + 1
      else
        state.interiorEditCamIdx = ((state.interiorEditCamIdx - 2) % 4) + 1
      end
    end
  elseif state.interiorBrowseCat == "posters" then
    Interior.cyclePoster(dir)
  else
    Interior.cycleInteriorBrowse(dir)
  end
end

function M.updateExitKey(dt)
  -- Arrow-key exit is on-foot-only: while driving the player holds arrows
  -- (or WASD mapped to them) continuously for accelerate/steer, which used
  -- to mis-fire exitPc 0.5s after pressing GO TO PC.
  if not state.active or not state.onFoot then
    state.exitKeyHold  = 0
    state.arrowLast    = nil
    return
  end
  local now = {
    right = ac.isKeyDown(ac.KeyIndex.Right),
    left  = ac.isKeyDown(ac.KeyIndex.Left),
    up    = ac.isKeyDown(ac.KeyIndex.Up),
    down  = ac.isKeyDown(ac.KeyIndex.Down),
  }
  local last = state.arrowLast or {}
  local any  = now.right or now.left or now.up or now.down

  if any then
    state.exitKeyHold = (state.exitKeyHold or 0) + (dt or 0.016)
  end
  local exitDue = (state.exitKeyHold or 0) >= EXIT_KEY_HOLD

  -- Release-edge tap: fire only if we never crossed the hold threshold, so
  -- a long hold exits cleanly without also rotating/cycling.
  if state.screen == "interior" and not exitDue then
    if last.right and not now.right then onInteriorArrow(1)  end
    if last.left  and not now.left  then onInteriorArrow(-1) end
  end

  if any and exitDue then
    state.exitKeyHold = 0
    state.arrowLast   = {}
    exitPc()
    return
  end
  if not any then state.exitKeyHold = 0 end
  state.arrowLast = now
end

--------------------------------------------------------------------------------
-- Per-frame world-click handling. Called from garage.lua's update.
--   - Raycast from mouse against the cached Screen meshes
--   - If hit, look up the UV at the hit point
--   - Trigger the matching click region for the current screen
-- Only fires on the first frame of a left click, and never when ImGui has
-- the mouse captured (e.g. while interacting with the tuning window).
--------------------------------------------------------------------------------
function M.handleWorldClick()
  -- Interaction is PC-view only — the 2D overlay path handles all clicks
  -- when active, this raycast path stays idle so it can't accidentally
  -- trigger menu changes from across the garage.
  if not state.active then return end
  local uiState = ac.getUI()
  if not uiState then return end
  if not uiState.isMouseLeftKeyClicked then return end
  if uiState.wantCaptureMouse then return end
  if not state.garageRef then return end

  -- Refresh the cached screen meshes if stale (e.g. after a swap).
  local meshes = state.screenMeshes
  if not meshes or meshes:size() == 0 then
    pcall(function()
      meshes = state.garageRef:findMeshes("material:" .. SCREEN_MATERIAL)
      state.screenMeshes = meshes
    end)
    if not meshes or meshes:size() == 0 then return end
  end

  local ok, ray = pcall(render.createMouseRay)
  if not ok or not ray then return end

  local outUV = vec2()
  local hitDist = -1
  -- culling = -1 → accept backface hits too, in case the screen mesh's
  -- winding faces away from the camera at the click angle.
  pcall(function()
    hitDist = meshes:raycast(ray, false, nil, nil, outUV, -1) or -1
  end)
  if hitDist < 0 then return end

  local boxes = state.boxes[state.screen]
  if not boxes then return end
  for _, b in ipairs(boxes) do
    if outUV.x >= b.u and outUV.x <= b.u + b.w
       and outUV.y >= b.v and outUV.y <= b.v + b.h then
      -- Shop pack toggles: two-bit state (pack_a, pack_b) → 4 screens.
      -- Clicking pack_a flips bit A, pack_b flips bit B; current screen
      -- defines the starting state. Like opening/closing menu cards.
      if b.slot == "pack_a" or b.slot == "pack_b" then
        local a = (state.screen == "store_info_carparts"
                   or state.screen == "store_info_both")
        local bb = (state.screen == "store_info_interior"
                    or state.screen == "store_info_both")
        if b.slot == "pack_a" then a = not a else bb = not bb end
        local target = "store"
        if a and bb       then target = "store_info_both"
        elseif a          then target = "store_info_carparts"
        elseif bb         then target = "store_info_interior" end
        gotoScreen(target)
        return
      end
      -- Shop external-link buttons. URLs are placeholders for now; real
      -- ones get pasted in when the storefront is ready.
      if b.slot == "view_a" then
        pcall(function() os.openURL("https://tuning-garage.club/shop", false) end)
        return
      end
      if b.slot == "view_b" then
        pcall(function() os.openURL("https://tuning-garage.club/shop", false) end)
        return
      end
      -- Without the Interior Pack the design/interior pages would list
      -- objects that aren't actually installable — route to the pack's
      -- store page instead. Once the pack files are present this is
      -- a no-op and both pages open normally.
      if (b.target == "design" or b.target == "interior")
         and not Interior.packInstalled(b.target) then
        gotoScreen("store_info_interior")
        return
      end
      if b.category then activateCategory(b.category) end
      gotoScreen(b.target)
      return
    end
  end
end

--------------------------------------------------------------------------------
-- Tab UI — the UV editor lives here. Image of the active edit-screen's
-- texture rendered inside the tab, with the click regions overlaid as
-- draggable / resizable rectangles. Coordinates are in UV space (0..1).
--------------------------------------------------------------------------------
local function clamp(v, lo, hi) return math.max(lo, math.min(hi, v)) end

local function renderUvEditor(screenKey)
  local s = SCREENS[screenKey]; if not s then return end
  local boxes = state.boxes[screenKey] or {}

  local imgW = ui.availableSpaceX()
  local imgH = imgW * (9 / 16)  -- approx aspect; texture itself isn't read
  local imgSize = vec2(imgW, imgH)

  -- Stack: image (visual) + invisible button on top (absorbs clicks so the
  -- imgui window doesn't interpret drags as window moves). We then read the
  -- button's rect for hit-testing and overlay drawing.
  local before = ui.cursorScreenPos()
  pcall(function() ui.image(s.texture, imgSize) end)
  ui.setCursorScreenPos(before)
  ui.invisibleButton("##ezyUvHit_" .. screenKey, imgSize)
  ui.setCursorScreenPos(vec2(before.x, before.y + imgSize.y))

  local imgMin = ui.itemRectMin()
  local imgMax = ui.itemRectMax()
  if not imgMin or not imgMax then return end
  local imgRect = vec2(imgMax.x - imgMin.x, imgMax.y - imgMin.y)

  local mouse = ui.mouseLocalPos()
  local inImage = mouse.x >= imgMin.x and mouse.x <= imgMax.x
              and mouse.y >= imgMin.y and mouse.y <= imgMax.y
  local mouseDown = ui.mouseDown(ui.MouseButton.Left)
  local mouseClicked = ui.mouseClicked(ui.MouseButton.Left)
  local RESIZE_HANDLE = 12

  -- Finish a drag on release. Move is per-box (free positioning); resize
  -- propagates the new size to every sibling slot (uniform size).
  if state.uvDrag and not mouseDown then
    saveBox(state.uvDrag.screen, state.uvDrag.idx)
    if state.uvDrag.mode == "resize" then
      persistUniformSize(state.uvDrag.screen)
    end
    state.uvDrag = nil
  end

  -- Continue a drag.
  if state.uvDrag and mouseDown then
    local d = state.uvDrag
    local b = state.boxes[d.screen] and state.boxes[d.screen][d.idx]
    if b then
      local dx = (mouse.x - d.grabX) / imgRect.x
      local dy = (mouse.y - d.grabY) / imgRect.y
      if d.mode == "move" then
        b.u = clamp(d.origU + dx, 0, 1 - b.w)
        b.v = clamp(d.origV + dy, 0, 1 - b.h)
      else
        b.w = clamp(d.origW + dx, 0.02, 1 - b.u)
        b.h = clamp(d.origH + dy, 0.02, 1 - b.v)
        -- Uniform-size screens: keep every sibling at the same w/h while
        -- the user drags the resize handle.
        liveSyncUniformSize(d.screen, d.idx)
      end
    end
  end

  -- Draw each box + hit-test for drag start.
  for i, b in ipairs(boxes) do
    local p1 = vec2(imgMin.x + b.u * imgRect.x, imgMin.y + b.v * imgRect.y)
    local p2 = vec2(p1.x + b.w * imgRect.x, p1.y + b.h * imgRect.y)

    local hovered = inImage
                and mouse.x >= p1.x and mouse.x <= p2.x
                and mouse.y >= p1.y and mouse.y <= p2.y
    local onHandle = hovered
                 and mouse.x >= p2.x - RESIZE_HANDLE
                 and mouse.y >= p2.y - RESIZE_HANDLE

    local fill = hovered and rgbm(0.2, 0.7, 1, 0.55) or rgbm(0.2, 0.7, 1, 0.30)
    ui.drawRectFilled(p1, p2, fill)
    ui.drawRect(p1, p2, rgbm(1, 0.3, 0, 1), 0, nil, 3)
    -- Resize handle (bottom-right)
    ui.drawRectFilled(vec2(p2.x - RESIZE_HANDLE, p2.y - RESIZE_HANDLE), p2,
                      rgbm(1, 1, 1, 0.75))
    -- Label: explicit one (e.g. tiles) > category+slot (carparts_list) >
    -- action name (prev/next/ok) > raw target.
    local labelText = b.label
    if not labelText and b.slot then
      labelText = state.lastCategory:upper() .. " " .. b.slot
    end
    if not labelText and b.action then
      labelText = b.action:upper()
    end
    if not labelText then labelText = "→ " .. tostring(b.target) end
    ui.drawText(labelText, vec2(p1.x + 4, p1.y + 2), rgbm(1, 1, 1, 1))

    if mouseClicked and hovered and not state.uvDrag then
      state.uvDrag = {
        screen = screenKey,
        idx    = i,
        mode   = onHandle and "resize" or "move",
        grabX  = mouse.x,
        grabY  = mouse.y,
        origU  = b.u,
        origV  = b.v,
        origW  = b.w,
        origH  = b.h,
      }
    end
  end
end

function M.renderTabSection()
  local hasGarage = state.garageRef ~= nil
  local btnW = ui.availableSpaceX()

  --------------------------------------------------------------------
  -- PC section — moved ABOVE garage presets so it's the primary action
  -- when the user lands on the GARAGE tab.
  --------------------------------------------------------------------
  ui.dummy(vec2(0, 8))
  ui.dwriteText("PC", 11, rgbm(1.0, 0.49, 0.11, 1))

  if state.active then
    if ui.button("EXIT PC##pcExit", vec2(btnW, 26)) then
      exitPc()
    end
  else
    if ui.button("GO TO PC##pcGo", vec2(btnW, 26)) and hasGarage then
      state.active = true
      state.activeSince = os.clock()  -- delay overlay until cam-swoop settles
      if state.onFoot then state.proxTriggered = true end
    end
  end
  if ui.itemHovered() then
    ui.setTooltip("Change Camera to PC View (Garage needs to be visible)")
  end

  --------------------------------------------------------------------
  -- GARAGE PRESET section: cycle + save.
  --------------------------------------------------------------------
  ui.dummy(vec2(0, 12))
  ui.dwriteText("GARAGE PRESET", 11, rgbm(1.0, 0.49, 0.11, 1))

  do
    local arrowW = 36
    local midW   = btnW - arrowW * 2 - 12
    if ui.button("<##gpPrev", vec2(arrowW, 26)) then
      M.cycleGaragePreset(-1)
    end
    ui.sameLine(0, 6)
    ui.button(string.format("PRESET %d / %d##gpMid",
                            M.activeGaragePreset(),
                            M.maxGaragePresets()),
              vec2(midW, 26))
    ui.sameLine(0, 6)
    if ui.button(">##gpNext", vec2(arrowW, 26)) then
      M.cycleGaragePreset(1)
    end
  end
  if ui.itemHovered() then
    ui.setTooltip("Switch between saved garage layouts. Slots 1-3 are your own; downloads land at 4+ and never overwrite them.")
  end

  ui.dummy(vec2(0, 4))
  if ui.button("SAVE GARAGE PRESET##gpSave", vec2(btnW, 22)) and hasGarage then
    M.saveGaragePreset()
  end
  if ui.itemHovered() then
    ui.setTooltip("Snapshot the current skin + posters + interior objects + screenshot cam into the active preset slot.")
  end

  ui.dummy(vec2(0, 4))
  if ui.button("RESET GARAGE LAYOUT##gpReset", vec2(btnW, 22)) and hasGarage then
    M.resetGarageLayout()
  end
  if ui.itemHovered() then
    ui.setTooltip("Remove every placed interior object and restore the default skin + posters. This overwrites the ACTIVE preset slot with the stock layout.")
  end

  -- SAVE POSTER PREVIEW CAM / UV EDITOR / capture cams / dumps / jump
  -- buttons live on the DEBUG tab (see M.renderDebugSection).
  -- UPLOAD / DOWNLOAD GARAGE live on the SHARE tab.
end

-- Consolidated DEBUG tab content rendered from TG.lua's DEBUG tab.
-- All DEV-only / diagnostic / capture buttons live here so the GARAGE
-- and PC sections of the GARAGE tab stay clean.
function M.renderDebugSection()
  local hasGarage = state.garageRef ~= nil
  local btnW = ui.availableSpaceX()

  ui.dummy(vec2(0, 6))
  ui.dwriteText("GARAGE PHOTO POSITIONS", 11, rgbm(1.0, 0.49, 0.11, 1))

  if ui.button("CAPTURE SHOT CAM (DEV)##gpCam", vec2(btnW, 22))
     and hasGarage then
    M.captureGarageShotCam()
  end
  if ui.itemHovered() then
    ui.setTooltip("Captures the live cam pose as the main garage screenshot angle. Persisted in ac.storage AND dumped to exported_state.txt.")
  end

  ui.dummy(vec2(0, 4))
  do
    local mark = state.altGarageShotCam and "●" or "○"
    if ui.button(mark .. " SET ALT GARAGE PHOTO CAM##gpAltCam",
                 vec2(btnW, 22)) and hasGarage then
      M.captureAltGarageShotCam()
    end
    if ui.itemHovered() then
      ui.setTooltip("Optional second garage-shot pose. Persisted in ac.storage AND dumped to exported_state.txt.")
    end
  end

  ui.dummy(vec2(0, 4))
  if ui.button("SAVE POSTER PREVIEW CAM##pcSavePosterCam", vec2(btnW, 22))
     and hasGarage then
    local sim = ac.getSim()
    if sim and sim.cameraPosition and sim.cameraLook then
      local worldM = state.garageRef:getWorldTransformationRaw()
      if worldM then
        local inv = worldM:inverse()
        state.posterPreviewCam.pos = inv:transformPoint(vec3(
          sim.cameraPosition.x, sim.cameraPosition.y, sim.cameraPosition.z))
        state.posterPreviewCam.look = inv:transformVector(vec3(
          sim.cameraLook.x, sim.cameraLook.y, sim.cameraLook.z))
        Interior.savePosterPreviewCam()
      end
    end
  end
  if ui.itemHovered() then
    ui.setTooltip("Fly the AC free-cam to the angle that should show posters while browsing them, then click to store.")
  end

  ui.dummy(vec2(0, 4))
  if ui.button("DUMP CAM STATE + POSITIONS##gpDbg", vec2(btnW, 22)) then
    M.dumpCamState()
    M.refreshExportedState()
  end
  if ui.itemHovered() then
    ui.setTooltip("Two-in-one:\n• Appends F7/walking-mode diagnostic to dbg_camstate.txt\n• Refreshes exported_state.txt with every captured camera position (PC, garage, alt-garage, posters, interior cams).")
  end

  ui.dummy(vec2(0, 10))
  ui.dwriteText("PC SCREEN UV EDITOR", 11, rgbm(1.0, 0.49, 0.11, 1))

  local dbgLabel = state.debug and "● UV EDITOR ON" or "○ UV EDITOR OFF"
  if ui.button(dbgLabel .. "##pcBoxDebug", vec2(btnW, 22)) then
    state.debug = not state.debug
  end
  if ui.itemHovered() then
    ui.setTooltip("Show an image of the active screen with its click regions overlaid. Drag a box to move it, drag the bottom-right corner to resize. Coordinates are stored in UV space, so clicks work from any camera angle.")
  end

  ui.dummy(vec2(0, 4))
  ui.text("Live PC screen: " .. state.screen)
  ui.text("Edit screen: " .. state.debugEditScreen)

  ui.dummy(vec2(0, 4))
  local n = #SCREEN_ORDER
  local jw = (btnW - 6 * (n - 1)) / n
  for i, key in ipairs(SCREEN_ORDER) do
    if i > 1 then ui.sameLine(0, 6) end
    if ui.button(key:upper() .. "##pcS_" .. key, vec2(jw, 22)) then
      gotoScreen(key)
      state.debugEditScreen = key
    end
  end

  if state.debug then
    ui.dummy(vec2(0, 8))
    renderUvEditor(state.debugEditScreen)
  end
end

--------------------------------------------------------------------------------
-- Fullscreen overlay: PC AREA editor + preview pane editor + live cam2 image.
-- Drawn over the AC viewport via ui.transparentWindow in the main app.
--------------------------------------------------------------------------------
-- Overlay is only meaningful while the player is actually at the PC.
-- Hide instantly on exit; on entry wait for the cam swoop to settle so the
-- UI doesn't pop in mid-swing.
local OVERLAY_SHOW_DELAY = 1.5  -- seconds for the cam to reach PC view
function M.shouldDrawOverlay()
  if not state.active then return false end
  return (os.clock() - state.activeSince) >= OVERLAY_SHOW_DELAY
end

-- Generic drag-rect helper: takes a rect ref, a drag-state field name on
-- state, an aspect-locked flag, and a colour for the outline. Returns
-- nothing — mutates the rect through state.
local function dragRect(rect, dragKey, lockedAspect, color, label, RESIZE,
                       mouse, mouseDown, mouseClicked, size, saveFn)
  local px = rect.x * size.x
  local py = rect.y * size.y
  local pw = rect.w * size.x
  local ph = rect.h * size.y

  local d = state[dragKey]
  if d and not mouseDown then
    if saveFn then saveFn() end
    state[dragKey] = nil
    d = nil
  end

  if d and mouseDown then
    if d.mode == "move" then
      rect.x = math.max(0, math.min(1 - rect.w,
        d.origX + (mouse.x - d.grabX) / size.x))
      rect.y = math.max(0, math.min(1 - rect.h,
        d.origY + (mouse.y - d.grabY) / size.y))
    else
      local newW = math.max(0.05, math.min(1 - rect.x,
        d.origW + (mouse.x - d.grabX) / size.x))
      rect.w = newW
      if lockedAspect then
        rect.h = newW * (1 / lockedAspect)
      else
        rect.h = math.max(0.05, math.min(1 - rect.y,
          d.origH + (mouse.y - d.grabY) / size.y))
      end
    end
    px = rect.x * size.x; py = rect.y * size.y
    pw = rect.w * size.x; ph = rect.h * size.y
  end

  local p1 = vec2(px, py)
  local p2 = vec2(px + pw, py + ph)
  local hovered = mouse.x >= px and mouse.x <= px + pw
              and mouse.y >= py and mouse.y <= py + ph
  local onHandle = hovered
               and mouse.x >= px + pw - RESIZE
               and mouse.y >= py + ph - RESIZE

  ui.drawRect(p1, p2, color, 0, nil, 3)
  ui.drawRectFilled(p1, p2, rgbm(color.r, color.g, color.b,
                                 hovered and 0.10 or 0.04))
  ui.drawRectFilled(vec2(p2.x - RESIZE, p2.y - RESIZE), p2,
                    rgbm(1, 1, 1, 0.6))
  ui.drawText(string.format("%s  %.0f x %.0f", label, pw, ph),
              vec2(px + 6, py + 6), rgbm(1, 1, 1, 1))

  if mouseClicked and hovered and not d then
    state[dragKey] = {
      mode  = onHandle and "resize" or "move",
      grabX = mouse.x,
      grabY = mouse.y,
      origX = rect.x,
      origY = rect.y,
      origW = rect.w,
      origH = rect.h,
    }
  end
end

--------------------------------------------------------------------------------
-- 2D edit gimbal. The selected edit part is manipulated directly inside the
-- preview pane: cam2's view is reconstructed in garage-local space and the
-- part position is projected to pane pixels. No dependency on the player
-- camera, so the gimbal always reads cleanly on the PC screen.
--------------------------------------------------------------------------------

-- Project a garage-local point through cam2's view (fov 50, square shot)
-- into preview-pane pixel coords. Returns nil if the point is behind cam2.
local function projectCam2(localPt, pane)
  local f = state.cam2Look:clone():normalize()
  local r = f:clone():cross(vec3(0, 1, 0)):normalize()
  local u = r:clone():cross(f):normalize()
  local rx = localPt.x - state.cam2Pos.x
  local ry = localPt.y - state.cam2Pos.y
  local rz = localPt.z - state.cam2Pos.z
  local vx = rx * r.x + ry * r.y + rz * r.z
  local vy = rx * u.x + ry * u.y + rz * u.z
  local vz = rx * f.x + ry * f.y + rz * f.z
  if vz <= 0.05 then return nil end
  local tanHalf = math.tan(math.rad(50) * 0.5)
  return {
    x = pane.x + ((vx / (vz * tanHalf)) * 0.5 + 0.5) * pane.w,
    y = pane.y + (1 - ((vy / (vz * tanHalf)) * 0.5 + 0.5)) * pane.h,
    vz = vz, r = r, u = u, f = f, tanHalf = tanHalf,
  }
end

local function distToSegment(px, py, ax, ay, bx, by)
  local dx, dy = bx - ax, by - ay
  local len2 = dx * dx + dy * dy
  if len2 < 1e-6 then
    return math.sqrt((px - ax) ^ 2 + (py - ay) ^ 2)
  end
  local t = ((px - ax) * dx + (py - ay) * dy) / len2
  t = math.max(0, math.min(1, t))
  local cx, cy = ax + dx * t, ay + dy * t
  return math.sqrt((px - cx) ^ 2 + (py - cy) ^ 2)
end

-- Draws the gimbal for the selected edit part and processes dragging.
--   - Axis arrows follow the PART's own local axes (rotated by its yaw)
--   - Centre handle (yellow) scales the part
--   - Right-click inside the pane recenters the part (pos / yaw / scale)
-- Returns true if it consumed the mouse click this frame.
local function renderEditGimbal(pane, mouse, mouseDown, mouseClicked)
  -- Fall back to the first placed part if the selection is empty, so the
  -- gimbal is always visible whenever at least one part exists.
  local e = state.editSelected
  if not e then
    e = state.editParts[1]
    state.editSelected = e
  end
  if not e or not e.ref then return false end

  local pr = projectCam2(e.pos, pane)
  if not pr then return false end

  local overPane = mouse.x >= pane.x and mouse.x <= pane.x + pane.w
               and mouse.y >= pane.y and mouse.y <= pane.y + pane.h

  -- Right-click recenters the selected part.
  local rClick = false
  pcall(function() rClick = ui.mouseClicked(ui.MouseButton.Right) end)
  if rClick and overPane then
    e.pos            = editPartDefaultPos(0)
    e.yaw            = state.previewYawDeg
    e.scale          = 1
    e.scaleLen       = 1
    e.scaleUp        = 1
    e.pitch          = 0
    state.gimbalDrag = nil
    positionEditPart(e)
    return true
  end

  -- Axis arrows along the part's own basis: Y-rotation by e.yaw gives
  -- right = (cos,0,-sin), up = (0,1,0), forward = (sin,0,cos) — identical to
  -- the basis written in positionEditPart, so they track the real part.
  local yaw = math.rad(e.yaw or 0)
  local cyw, syw = math.cos(yaw), math.sin(yaw)
  local AXES = {
    { v = vec3(cyw, 0, -syw), col = rgbm(1.0, 0.35, 0.35, 1) },  -- right
    { v = vec3(0,   1,  0),   col = rgbm(0.40, 1.0, 0.45, 1) },  -- up
    { v = vec3(syw, 0,  cyw), col = rgbm(0.45, 0.6, 1.0, 1) },   -- forward
  }
  local ARROW = 60
  local probe = 0.10
  local handles = {}
  for _, ax in ipairs(AXES) do
    local a = ax.v
    local pp = projectCam2(vec3(e.pos.x + a.x * probe,
                                e.pos.y + a.y * probe,
                                e.pos.z + a.z * probe), pane)
    if pp then
      local dx, dy = pp.x - pr.x, pp.y - pr.y
      local len = math.sqrt(dx * dx + dy * dy)
      if len > 0.75 then
        handles[#handles + 1] = {
          col = ax.col,
          ux = dx / len, uy = dy / len,
          ex = pr.x + (dx / len) * ARROW,
          ey = pr.y + (dy / len) * ARROW,
          pxPerUnit = len / probe,
          ax = a.x, ay = a.y, az = a.z,
        }
      end
    end
  end

  -- Continue an active drag.
  if state.gimbalDrag and mouseDown then
    local d = state.gimbalDrag
    if d.mode == "axis" then
      local along = (mouse.x - d.grabX) * d.ux + (mouse.y - d.grabY) * d.uy
      local t = along / d.pxPerUnit
      e.pos = vec3(d.origX + d.ax * t, d.origY + d.ay * t, d.origZ + d.az * t)
    elseif d.ctrl then
      -- Free forward/back tilt, no angle limit. Vertical drag rotates.
      e.pitch = d.origPitch + (d.grabY - mouse.y) * 0.5
    elseif d.shift then
      -- Single-axis scale; the dominant mouse direction decides which and
      -- switches live: horizontal = length, vertical = height.
      local dx, dy = mouse.x - d.grabX, mouse.y - d.grabY
      if math.abs(dx) >= math.abs(dy) then
        e.scaleLen = math.max(0.1, math.min(6, d.origLen * (1 + dx * 0.006)))
      else
        e.scaleUp = math.max(0.1, math.min(6, d.origUp * (1 + (d.grabY - mouse.y) * 0.006)))
      end
    else  -- uniform scale: drag up grows, down shrinks
      local f = 1 + (d.grabY - mouse.y) * 0.006
      e.scale = math.max(0.1, math.min(6, d.origScale * f))
    end
    positionEditPart(e)
  elseif state.gimbalDrag then
    state.gimbalDrag = nil
  end

  -- Draw arrows + centre scale handle.
  for _, h in ipairs(handles) do
    ui.drawLine(vec2(pr.x, pr.y), vec2(h.ex, h.ey), h.col, 3)
    ui.drawRectFilled(vec2(h.ex - 5, h.ey - 5), vec2(h.ex + 5, h.ey + 5), h.col)
  end
  ui.drawRectFilled(vec2(pr.x - 8, pr.y - 8), vec2(pr.x + 8, pr.y + 8),
                    rgbm(1, 0.85, 0.2, 0.95))   -- yellow = scale handle
  ui.drawRect(vec2(pr.x - 8, pr.y - 8), vec2(pr.x + 8, pr.y + 8),
              rgbm(0, 0, 0, 1), 0, nil, 1)

  -- Start a drag.
  if mouseClicked and not state.gimbalDrag then
    if math.abs(mouse.x - pr.x) <= 10 and math.abs(mouse.y - pr.y) <= 10 then
      local uist = ac.getUI()
      state.gimbalDrag = { mode = "scale", grabX = mouse.x, grabY = mouse.y,
                           origScale = e.scale or 1,
                           origLen = e.scaleLen or 1, origUp = e.scaleUp or 1,
                           origPitch = e.pitch or 0,
                           shift = uist and uist.shiftDown or false,
                           ctrl  = uist and uist.ctrlDown or false }
      return true
    end
    for _, h in ipairs(handles) do
      if distToSegment(mouse.x, mouse.y, pr.x, pr.y, h.ex, h.ey) <= 8 then
        state.gimbalDrag = { mode = "axis", grabX = mouse.x, grabY = mouse.y,
                             ux = h.ux, uy = h.uy, pxPerUnit = h.pxPerUnit,
                             ax = h.ax, ay = h.ay, az = h.az,
                             origX = e.pos.x, origY = e.pos.y, origZ = e.pos.z }
        return true
      end
    end
  end
  return state.gimbalDrag ~= nil
end

--------------------------------------------------------------------------------
-- 2D edit gimbal for the interior editor. Mirrors renderEditGimbal but
-- projects through the active interior cam and uses garage-local X/Y/Z
-- axes (no object-yaw rotation) — per the user's spec, drag is locked to
-- the garage's own axes, not the rotated object basis.
--------------------------------------------------------------------------------
Interior.projectCam = function(localPt, pane)
  local cam = state.interiorEditMode
              and state.interiorCams[state.interiorEditCamIdx or 1]
              or state.interiorPreviewCam
  if not cam then return nil end
  local f = cam.look:clone():normalize()
  local r = f:clone():cross(vec3(0, 1, 0)):normalize()
  local u = r:clone():cross(f):normalize()
  local rx = localPt.x - cam.pos.x
  local ry = localPt.y - cam.pos.y
  local rz = localPt.z - cam.pos.z
  local vx = rx * r.x + ry * r.y + rz * r.z
  local vy = rx * u.x + ry * u.y + rz * u.z
  local vz = rx * f.x + ry * f.y + rz * f.z
  if vz <= 0.05 then return nil end
  local tanHalf = math.tan(math.rad(50) * 0.5)
  return {
    x = pane.x + ((vx / (vz * tanHalf)) * 0.5 + 0.5) * pane.w,
    y = pane.y + (1 - ((vy / (vz * tanHalf)) * 0.5 + 0.5)) * pane.h,
  }
end

Interior.renderEditGimbal = function(pane, mouse, mouseDown, mouseClicked)
  local e = state.interiorSelected
  if not e then
    e = state.interiorObjects[1]
    state.interiorSelected = e
  end
  if not e or not e.ref then return false end

  local pr = Interior.projectCam(e.pos, pane)
  if not pr then return false end

  local AXES = {
    { v = vec3(1, 0, 0), col = rgbm(1.0, 0.35, 0.35, 1) },  -- X right
    { v = vec3(0, 1, 0), col = rgbm(0.40, 1.0, 0.45, 1) },  -- Y up
    { v = vec3(0, 0, 1), col = rgbm(0.45, 0.6, 1.0, 1) },   -- Z fwd
  }
  local ARROW = 60
  local probe = 0.10
  local handles = {}
  for _, ax in ipairs(AXES) do
    local a = ax.v
    local pp = Interior.projectCam(vec3(e.pos.x + a.x * probe,
                                        e.pos.y + a.y * probe,
                                        e.pos.z + a.z * probe), pane)
    if pp then
      local dx, dy = pp.x - pr.x, pp.y - pr.y
      local len = math.sqrt(dx * dx + dy * dy)
      if len > 0.75 then
        handles[#handles + 1] = {
          col = ax.col,
          ux = dx / len, uy = dy / len,
          ex = pr.x + (dx / len) * ARROW,
          ey = pr.y + (dy / len) * ARROW,
          pxPerUnit = len / probe,
          ax = a.x, ay = a.y, az = a.z,
        }
      end
    end
  end

  -- Continue an active drag (mode "iaxis" — separate from carparts so the
  -- two gimbals never interleave even though they share state.gimbalDrag).
  if state.gimbalDrag and state.gimbalDrag.mode == "iaxis" and mouseDown then
    local d = state.gimbalDrag
    local along = (mouse.x - d.grabX) * d.ux + (mouse.y - d.grabY) * d.uy
    local t = along / d.pxPerUnit
    e.pos = vec3(d.origX + d.ax * t,
                 d.origY + d.ay * t,
                 d.origZ + d.az * t)
    Interior.positionInteriorObject(e)
  elseif state.gimbalDrag and state.gimbalDrag.mode == "iaxis" then
    state.gimbalDrag = nil
  end

  -- Draw arrows + a small centre dot.
  for _, h in ipairs(handles) do
    ui.drawLine(vec2(pr.x, pr.y), vec2(h.ex, h.ey), h.col, 3)
    ui.drawRectFilled(vec2(h.ex - 5, h.ey - 5), vec2(h.ex + 5, h.ey + 5), h.col)
  end
  ui.drawRectFilled(vec2(pr.x - 5, pr.y - 5), vec2(pr.x + 5, pr.y + 5),
                    rgbm(1, 0.85, 0.2, 0.9))
  ui.drawRect(vec2(pr.x - 5, pr.y - 5), vec2(pr.x + 5, pr.y + 5),
              rgbm(0, 0, 0, 1), 0, nil, 1)

  if mouseClicked and not state.gimbalDrag then
    for _, h in ipairs(handles) do
      if distToSegment(mouse.x, mouse.y, pr.x, pr.y, h.ex, h.ey) <= 8 then
        state.gimbalDrag = {
          mode = "iaxis", grabX = mouse.x, grabY = mouse.y,
          ux = h.ux, uy = h.uy, pxPerUnit = h.pxPerUnit,
          ax = h.ax, ay = h.ay, az = h.az,
          origX = e.pos.x, origY = e.pos.y, origZ = e.pos.z,
        }
        return true
      end
    end
  end
  return state.gimbalDrag ~= nil and state.gimbalDrag.mode == "iaxis"
end

function M.renderOverlay()
  local uiState = ac.getUI()
  if not uiState then return end
  local size = uiState.windowSize
  if not size then return end

  local mouse = ui.mousePos()
  local mouseDown = ui.mouseDown(ui.MouseButton.Left)
  local mouseClicked = ui.mouseClicked(ui.MouseButton.Left)

  -- Rebase x/w when the window aspect differs from the aspect they were
  -- calibrated at. The vertical FOV is fixed, so the 3D screen keeps its
  -- height-relative size and position; the width-normalised x/w must be
  -- rescaled around the window centre to stay glued to it (ultrawide etc.).
  local curAspect = size.x / size.y
  if not state.pcArea.aspect then state.pcArea.aspect = curAspect end
  local refAspect = state.pcArea.aspect
  if math.abs(curAspect - refAspect) > 0.001 then
    local k  = refAspect / curAspect
    local cx = (state.pcArea.x + state.pcArea.w * 0.5 - 0.5) * k
    state.pcArea.w = state.pcArea.w * k
    state.pcArea.x = 0.5 + cx - state.pcArea.w * 0.5
    state.pcArea.aspect = curAspect
  end

  -- Keep the PC AREA's pixel aspect locked to the texture between renders.
  local effAspect = effectivePcAreaAspect(size)
  state.pcArea.h = state.pcArea.w / effAspect

  -- Live preview-camera view inside the pane — carparts pages use cam2,
  -- the design page uses its own designCam.
  if isListLayoutScreen(state.screen)
     and state.previewShot and state.garageRef then
    local worldM = state.garageRef:getWorldTransformationRaw()
    if worldM then
      local cp, cl = state.cam2Pos, state.cam2Look
      if state.screen == "design" then
        cp, cl = state.designCamPos, state.designCamLook
      elseif state.screen == "interior" then
        if state.interiorEditMode then
          -- Edit mode cycles through 4 cams (one per 90° object rotation).
          local c = state.interiorCams[state.interiorEditCamIdx or 1]
          if c then cp, cl = c.pos, c.look end
        elseif state.interiorBrowseCat == "posters" then
          -- Posters have their own dedicated browse camera.
          local c = state.posterPreviewCam
          if c then cp, cl = c.pos, c.look end
        else
          -- Other interior categories use the shared interior preview cam.
          local c = state.interiorPreviewCam
          if c then cp, cl = c.pos, c.look end
        end
      end
      local wpos  = worldM:transformPoint(cp)
      local wlook = worldM:transformVector(cl):clone():normalize()
      pcall(function()
        state.previewShot:update(wpos, wlook, vec3(0, 1, 0), 50)
      end)

      local pxx = state.previewPane.x * size.x
      local pxy = state.previewPane.y * size.y
      local pxw = state.previewPane.w * size.x
      local pxh = state.previewPane.h * size.y
      pcall(function()
        ui.drawImage(state.previewShot,
                     vec2(pxx, pxy), vec2(pxx + pxw, pxy + pxh),
                     rgbm(1, 1, 1, PREVIEW_BRIGHTNESS))
      end)
    end
  end

  -- 2D click + text rendering for the current screen's boxes. Each box's
  -- UV-space rect is mapped through pcArea into screen-space pixels.
  --
  -- Special handling on carparts_list:
  --   - Only as many slots as the active category actually has parts for
  --     get rendered/interactive — empty slots stay invisible.
  --   - Labels (e.g. "SPOILER A") only show on the list page; other screens
  --     keep the textured PNG art clean.
  local s = SCREENS[state.screen]
  local hoveredIdx  = nil
  local hoveredBox  = nil
  local inPcArea    = false
  local isListPage  = isListLayoutScreen(state.screen)
  local editPage    = (state.screen == "carparts_list_save")
  local designPage  = (state.screen == "design")
  local interiorPage     = (state.screen == "interior")
  local interiorEditPage = interiorPage and state.interiorEditMode
  -- Any list page that wants per-slot +/- (multi-instance placement).
  local plusMinusPage    = editPage or interiorEditPage
  -- carparts pages have a real part list (slots can be empty); the design
  -- page always shows all 10 skin slots.
  local listParts   = isPartsListScreen(state.screen)
                      and currentPartsList() or nil
  local pmButtons   = {}  -- collected +/- buttons (edit page only)

  if s and state.boxes[state.screen] then
    local pax = state.pcArea.x * size.x
    local pay = state.pcArea.y * size.y
    local paw = state.pcArea.w * size.x
    local pah = state.pcArea.h * size.y

    inPcArea = mouse.x >= pax and mouse.x <= pax + paw
           and mouse.y >= pay and mouse.y <= pay + pah

    for i, b in ipairs(state.boxes[state.screen]) do
      -- Skip SLOT boxes that have no part for the active category — unless
      -- the debug "show all slots" flag is on (fills the list for testing).
      -- The design page (listParts == nil) always shows all 10 slots.
      local skip = isListPage and b.slot and not state.debugAllSlots
                   and listParts and (not listParts[i])
      if not skip then
        local bx = pax + b.u * paw
        local by = pay + b.v * pah
        local bw = b.w * paw
        local bh = b.h * pah

        local hovered = mouse.x >= bx and mouse.x <= bx + bw
                    and mouse.y >= by and mouse.y <= by + bh

        if hovered then
          hoveredIdx = i
          hoveredBox = b
          local pulse = 0.5 + 0.5 * math.sin(os.clock() * 4)
          ui.drawRect(vec2(bx, by), vec2(bx + bw, by + bh),
                      rgbm(1, 1, 1, 0.30 + 0.50 * pulse), 0, nil, 2)
        end

        -- Edit page: mark slots that have instances placed (with a count)
        -- and outline the slot whose part the gimbal is editing.
        if plusMinusPage and b.slot then
          local cnt = editPage and countOfSlot(i) or Interior.countInteriorOfSlot(i)
          if cnt > 0 then
            ui.drawRectFilled(vec2(bx, by), vec2(bx + bw * 0.04, by + bh),
                              rgbm(0.4, 1, 0.45, 1))
            if cnt > 1 then
              ui.dwriteDrawText("x" .. cnt, bh * 0.5,
                vec2(bx + bw * 0.55, by + bh * 0.22), rgbm(0.55, 1, 0.6, 1))
            end
          end
          local selSlot
          if editPage and state.editSelected then
            selSlot = state.editSelected.slot
          elseif interiorEditPage and state.interiorSelected then
            for k, t in ipairs(INTERIOR_TYPES) do
              if t == state.interiorSelected.cat then selSlot = k break end
            end
          end
          if selSlot == i then
            ui.drawRect(vec2(bx, by), vec2(bx + bw, by + bh),
                        rgbm(0.45, 0.6, 1, 1), 0, nil, 3)
          end
        end

        -- carparts_list: highlight the slot the user has selected for EDIT.
        if state.screen == "carparts_list" and b.slot
           and b.slot == state.lockedSlot then
          ui.drawRect(vec2(bx, by), vec2(bx + bw, by + bh),
                      rgbm(0.45, 0.6, 1, 1), 0, nil, 3)
        end

        -- design: highlight the currently applied skin.
        if designPage and b.slot and i == state.designSkin then
          ui.drawRect(vec2(bx, by), vec2(bx + bw, by + bh),
                      rgbm(0.45, 0.6, 1, 1), 0, nil, 3)
        end

        -- Labels only on the list pages. Other screens stay clean — the
        -- texture PNG already carries the visible labels.
        if isListPage and b.slot then
          local lbl
          if designPage then
            lbl = "SKIN " .. b.slot
          elseif interiorPage then
            -- Interior slots show the category label. Unused trailing slots
            -- (H..J — we have 7 categories, the layout has 10) stay blank.
            lbl = INTERIOR_LABELS[i] or ""
          else
            lbl = state.lastCategory:upper() .. " " .. b.slot
          end
          ui.dwriteDrawText(lbl, 20,
            vec2(bx + bw * 0.05, by + bh * 0.20),
            rgbm(1, 1, 1, 1))
        end

        -- Edit page: a minus + plus button inside each slot box, pinned to
        -- the right edge (plus outermost).
        if plusMinusPage and b.slot then
          local bsz    = bh * 0.74
          local gap    = bsz * 0.18
          local margin = bh * 0.13
          local cy     = by + (bh - bsz) * 0.5
          local pX     = bx + bw - margin - bsz
          local mX     = pX - gap - bsz
          for _, def in ipairs({ { k = "-", x = mX }, { k = "+", x = pX } }) do
            local on = mouse.x >= def.x and mouse.x <= def.x + bsz
                   and mouse.y >= cy   and mouse.y <= cy + bsz
            local bg = on and rgbm(1, 1, 1, 0.35) or rgbm(0, 0, 0, 0.55)
            ui.drawRectFilled(vec2(def.x, cy), vec2(def.x + bsz, cy + bsz), bg)
            ui.drawRect(vec2(def.x, cy), vec2(def.x + bsz, cy + bsz),
                        rgbm(1, 1, 1, 0.85), 0, nil, 1)
            ui.dwriteDrawText(def.k, bsz * 0.7,
              vec2(def.x + bsz * 0.30, cy + bsz * 0.06), rgbm(1, 1, 1, 1))
            pmButtons[#pmButtons + 1] =
              { slot = i, kind = def.k, x = def.x, y = cy, s = bsz }
          end
        end
      end
    end
  end

  -- Hover SFX on rising edge (entering a new box).
  local hoverKey = hoveredIdx
                 and (state.screen .. ":" .. hoveredIdx) or nil
  if hoverKey and hoverKey ~= state.lastHoverKey then
    playSfx(SFX_TOGGLE)

    -- carparts_list only: hovering a slot previews that part's saved
    -- design (unless a slot is locked). The save page places via +/-.
    if state.screen == "carparts_list" and hoveredBox and hoveredBox.slot
       and state.lockedSlot == nil then
      local list = currentPartsList()
      if hoveredIdx ~= state.editPrimarySlot and list[hoveredIdx] then
        state.previewPartIdx  = hoveredIdx
        state.editPrimarySlot = hoveredIdx
        loadPresetIntoEdit(state.editorPreset)
      end
    end
  end
  state.lastHoverKey = hoverKey

  -- Preview pane rect in pixels — shared by the gimbal and preset window.
  local panePx = {
    x = state.previewPane.x * size.x,
    y = state.previewPane.y * size.y,
    w = state.previewPane.w * size.x,
    h = state.previewPane.h * size.y,
  }

  -- Edit-mode gimbal first, so dragging a handle never leaks to the boxes.
  local consumed = false
  if editPage then
    consumed = renderEditGimbal(panePx, mouse, mouseDown, mouseClicked)
  elseif interiorEditPage then
    consumed = Interior.renderEditGimbal(panePx, mouse, mouseDown, mouseClicked)
  end

  -- Edit-mode +/- buttons: spawn / despawn a part (carparts) or an interior
  -- instance of that slot's category.
  if not consumed and mouseClicked and plusMinusPage then
    for _, btn in ipairs(pmButtons) do
      if mouse.x >= btn.x and mouse.x <= btn.x + btn.s
         and mouse.y >= btn.y and mouse.y <= btn.y + btn.s then
        if editPage then
          if btn.kind == "+" then
            local e = spawnEditPart(btn.slot)
            if e then state.editSelected = e end
            playSfx(SFX_SELECT_PARTS)
          else
            despawnEditPart(btn.slot)
            playSfx(SFX_SELECT)
          end
        elseif interiorEditPage then
          local cat = INTERIOR_TYPES[btn.slot]
          if cat and INTERIOR_VARIANTS[cat] and #INTERIOR_VARIANTS[cat] > 0 then
            if btn.kind == "+" then
              local e = Interior.spawnInteriorObject(cat, Interior.getVariantIdx(cat))
              if e then state.interiorSelected = e end
              playSfx(SFX_SELECT_PARTS)
            else
              Interior.despawnLastInteriorObject(cat)
              playSfx(SFX_SELECT)
            end
          end
        end
        consumed = true
        break
      end
    end
  end

  -- Preset window — framed, with clickable ◀ / ▶ halves. Drawn before the
  -- box-click block so its clicks are consumed and don't trigger back-nav.
  -- Carparts pages cycle the carparts editor preset; the interior browse
  -- page cycles the GARAGE preset so layouts can be created and switched
  -- without leaving the editor.
  local garagePresetPane = interiorPage and not state.interiorEditMode
  if isPartsListScreen(state.screen) or garagePresetPane then
    local q = { x = state.presetPane.x * size.x, y = state.presetPane.y * size.y,
                w = state.presetPane.w * size.x, h = state.presetPane.h * size.y }
    local inQ = mouse.x >= q.x and mouse.x <= q.x + q.w
            and mouse.y >= q.y and mouse.y <= q.y + q.h
    local hL = inQ and mouse.x <  q.x + q.w * 0.30
    local hR = inQ and mouse.x >= q.x + q.w * 0.70
    ui.drawRectFilled(vec2(q.x, q.y), vec2(q.x + q.w, q.y + q.h),
                      rgbm(0.05, 0.07, 0.10, 0.85))
    ui.drawRect(vec2(q.x, q.y), vec2(q.x + q.w, q.y + q.h),
                rgbm(0.55, 0.70, 1, 1), 0, nil, 2)
    ui.dwriteDrawText("<", q.h * 0.46, vec2(q.x + q.w * 0.07, q.y + q.h * 0.22),
                      hL and rgbm(1,1,1,1) or rgbm(0.65,0.72,0.85,1))
    ui.dwriteDrawText(">", q.h * 0.46, vec2(q.x + q.w * 0.86, q.y + q.h * 0.22),
                      hR and rgbm(1,1,1,1) or rgbm(0.65,0.72,0.85,1))
    local paneLabel = garagePresetPane
      and ("PRESET %d/%d"):format(M.activeGaragePreset(), M.maxGaragePresets())
      or  ("PRESET %d"):format(state.editorPreset)
    ui.dwriteDrawText(paneLabel, q.h * 0.40,
                      vec2(q.x + q.w * 0.30, q.y + q.h * 0.28), rgbm(1,1,1,1))
    if mouseClicked and not consumed and inQ then
      if garagePresetPane then
        if hL then M.cycleGaragePreset(-1); playSfx(SFX_SELECT) end
        if hR then M.cycleGaragePreset(1);  playSfx(SFX_SELECT) end
      else
        if hL then setEditorPreset(state.editorPreset - 1); playSfx(SFX_SELECT) end
        if hR then setEditorPreset(state.editorPreset + 1); playSfx(SFX_SELECT) end
      end
      consumed = true
    end
  end

  -- Click handling (skipped when the gimbal / +/- / preset window consumed it):
  --   - Action box (prev/next/ok) → preset switch or edit/save
  --   - Save-page slot → select that part for the gimbal
  --   - List slot → lock the preview to that slot
  --   - Other box → navigate as usual
  --   - PC area but no box → back-nav
  if mouseClicked and not consumed then
    if hoveredBox then
      if hoveredBox.action then
        if hoveredBox.action == "prev" then
          if designPage then setDesignSkin(state.designSkin - 1)
          elseif interiorPage then
            if state.interiorEditMode and state.interiorSelected then
              -- Edit: rotate selected -90° and step the room camera back.
              state.interiorSelected.yawDeg =
                ((state.interiorSelected.yawDeg or 0) - 90) % 360
              Interior.positionInteriorObject(state.interiorSelected)
              state.interiorEditCamIdx =
                ((state.interiorEditCamIdx - 2) % 4) + 1
            elseif state.interiorBrowseCat == "posters" then
              Interior.cyclePoster(-1)
            else
              Interior.cycleInteriorBrowse(-1)
            end
          else setEditorPreset(state.editorPreset - 1) end
          playSfx(SFX_SELECT)
        elseif hoveredBox.action == "next" then
          if designPage then setDesignSkin(state.designSkin + 1)
          elseif interiorPage then
            if state.interiorEditMode and state.interiorSelected then
              state.interiorSelected.yawDeg =
                ((state.interiorSelected.yawDeg or 0) + 90) % 360
              Interior.positionInteriorObject(state.interiorSelected)
              state.interiorEditCamIdx = (state.interiorEditCamIdx % 4) + 1
            elseif state.interiorBrowseCat == "posters" then
              Interior.cyclePoster(1)
            else
              Interior.cycleInteriorBrowse(1)
            end
          else setEditorPreset(state.editorPreset + 1) end
          playSfx(SFX_SELECT)
        elseif hoveredBox.action == "ok" then
          if designPage then
            -- OK on the design page = apply (persist) the skin + leave.
            commitDesignSkin()
            playSfx(SFX_SELECT)
            exitPc()
          elseif interiorPage then
            -- OK toggles edit mode: browse → edit (spawn first instance),
            -- edit → save + back to browse. Posters category is a direct-save
            -- flow (no edit step) — OK persists the chosen idx and returns
            -- to the category list.
            if state.interiorBrowseCat == "posters"
               and not state.interiorEditMode then
              Interior.savePosterIdx()
              state.interiorBrowseCat = nil
              state.lockedSlot        = nil
              applyScreen()  -- back to default EDIT texture
            elseif state.interiorEditMode then
              Interior.exitInteriorEdit()
            elseif state.interiorBrowseCat then
              Interior.enterInteriorEdit()
            end
            playSfx(SFX_SELECT)
          elseif state.screen == "carparts_list" then
            -- OK = EDIT — only works once a real part is selected in the
            -- list; that part becomes the one the presets belong to.
            if state.lockedSlot
               and currentPartsList()[state.previewPartIdx] then
              state.editPrimarySlot = state.previewPartIdx
              -- Snapshot whatever was there before the edit, then write the
              -- live mirror target. If the user bails out without saving,
              -- _editor.restore puts storage back to exactly this state.
              _editor.take()
              ac.storage[SK_CAR_CAT]  = state.lastCategory
              ac.storage[SK_CAR_SLOT] = tostring(state.previewPartIdx)
              playSfx(SFX_SELECT)
              gotoScreen("carparts_list_save")
            end
          elseif state.screen == "carparts_list_save" then
            -- OK = SAVE — persist, drop the snapshot so the changes stick,
            -- then leave the editor.
            savePresetFromEdit(state.editorPreset)
            _editor.commit()
            playSfx(SFX_SELECT)
            table.remove(state.screenHistory)
            gotoScreen("carparts_list", false)
          end
        end
      elseif editPage and hoveredBox.slot then
        -- Save page: select an instance of this slot for the gimbal. If
        -- several exist, cycle through them; if none, spawn the first.
        playSfx(SFX_SELECT_PARTS)
        local instances = {}
        for _, e in ipairs(state.editParts) do
          if e.slot == hoveredIdx then instances[#instances + 1] = e end
        end
        if #instances == 0 then
          local e = spawnEditPart(hoveredIdx)
          if e then state.editSelected = e end
        else
          local cur = 0
          for k, e in ipairs(instances) do
            if e == state.editSelected then cur = k break end
          end
          state.editSelected = instances[(cur % #instances) + 1]
        end
      elseif designPage and hoveredBox.slot then
        -- design: clicking a skin selects it for live preview (no save /
        -- no exit — that only happens on the OK box).
        playSfx(SFX_SELECT_PARTS)
        setDesignSkin(hoveredIdx)
      elseif interiorPage and hoveredBox.slot then
        local cat  = INTERIOR_TYPES[hoveredIdx]
        local path = INTERIOR_OBJECTS[hoveredIdx]
        if state.interiorEditMode and cat and cat ~= "posters" then
          -- Edit mode: cycle through existing instances of this category for
          -- the gimbal target; spawn the first if none exist yet.
          local instances = {}
          for _, e in ipairs(state.interiorObjects) do
            if e.cat == cat then instances[#instances + 1] = e end
          end
          playSfx(SFX_SELECT_PARTS)
          if #instances == 0 and path then
            local e = Interior.spawnInteriorObject(cat, Interior.getVariantIdx(cat))
            if e then state.interiorSelected = e end
          elseif #instances > 0 then
            local cur = 0
            for k, e in ipairs(instances) do
              if e == state.interiorSelected then cur = k break end
            end
            state.interiorSelected = instances[(cur % #instances) + 1]
          end
        elseif cat == "posters" then
          -- Posters: direct-save category. Enter browse, swap to SAVE
          -- texture, show current poster. Arrows cycle, OK persists.
          playSfx(SFX_SELECT_PARTS)
          Interior.despawnInteriorBrowse()
          state.lockedSlot        = hoveredBox.slot
          state.interiorBrowseCat = "posters"
          Interior.applyPoster(state.posterIdx)
          applyScreen()  -- SAVE texture
        elseif path and cat then
          -- Browse mode: switch the previewed category and spawn its variant.
          playSfx(SFX_SELECT_PARTS)
          state.lockedSlot        = hoveredBox.slot
          state.interiorBrowseCat = cat
          Interior.spawnInteriorBrowse()
        end
      elseif state.screen == "carparts_list" and hoveredBox.slot then
        -- carparts_list: select (lock) a real part for editing. Empty slots
        -- can't be selected — there's nothing to assign a preset to.
        if listParts and listParts[hoveredIdx] then
          playSfx(SFX_SELECT_PARTS)
          if hoveredIdx ~= state.editPrimarySlot then
            state.previewPartIdx  = hoveredIdx
            state.editPrimarySlot = hoveredIdx
            loadPresetIntoEdit(state.editorPreset)
          end
          state.lockedSlot = hoveredBox.slot
        end
      elseif hoveredBox.slot == "pack_a" or hoveredBox.slot == "pack_b" then
        -- Shop pack toggles: two-bit (pack_a, pack_b) → 4 store screens.
        -- Clicking flips the bit; current screen defines starting state.
        local hasA = (state.screen == "store_info_carparts"
                      or state.screen == "store_info_both")
        local hasB = (state.screen == "store_info_interior"
                      or state.screen == "store_info_both")
        if hoveredBox.slot == "pack_a" then hasA = not hasA
        else                                hasB = not hasB end
        local target = "store"
        if hasA and hasB then target = "store_info_both"
        elseif hasA      then target = "store_info_carparts"
        elseif hasB      then target = "store_info_interior" end
        playSfx(SFX_SELECT)
        gotoScreen(target)
      elseif hoveredBox.slot == "view_a" then
        playSfx(SFX_SELECT)
        pcall(function() os.openURL("https://tuning-garage.club/shop", false) end)
      elseif hoveredBox.slot == "view_b" then
        playSfx(SFX_SELECT)
        pcall(function() os.openURL("https://tuning-garage.club/shop", false) end)
      elseif (hoveredBox.target == "design" or hoveredBox.target == "interior")
             and not Interior.packInstalled(hoveredBox.target) then
        -- Without the Interior Pack these pages would list objects that
        -- can't be applied — route to the pack's store page instead.
        playSfx(SFX_SELECT)
        gotoScreen("store_info_interior")
      elseif hoveredBox.target then
        playSfx(SFX_SELECT)
        if hoveredBox.category then activateCategory(hoveredBox.category) end
        gotoScreen(hoveredBox.target)
      end
    elseif inPcArea then
      -- Click inside the preview pane never back-navigates — that area is
      -- where the editor gimbal lives, and stray clicks on its axes must
      -- not cancel the session. Everywhere else in the PC area back-navs
      -- as usual, even during an interior edit.
      local inPane = panePx
                 and mouse.x >= panePx.x and mouse.x <= panePx.x + panePx.w
                 and mouse.y >= panePx.y and mouse.y <= panePx.y + panePx.h
      if not inPane then
        if state.screen == "main" then
          exitPc()
        else
          goBack()
        end
        playSfx(SFX_SELECT)
      end
    end
  end

  if state.editingPcArea then
    dragRect(state.pcArea, "pcAreaDrag", effAspect,
             rgbm(1, 0.6, 0.2, 1), "PC AREA", 18,
             mouse, mouseDown, mouseClicked, size, savePcArea)
  end

  if state.editingPreviewPane then
    dragRect(state.previewPane, "previewPaneDrag", nil,
             rgbm(0.3, 1, 0.5, 1), "PREVIEW PANE", 14,
             mouse, mouseDown, mouseClicked, size, savePreviewPane)
  end
end

--------------------------------------------------------------------------------
-- 3D draw callback. The main app routes script.draw3D_Transparent through
-- here so the addon can render world-space gizmos for the preview part and
-- the second camera. Both are positioned in garage-local space; the gizmo
-- runs in world space, so we transform back and forth on each drag.
--------------------------------------------------------------------------------
function M.draw3D()
  -- Note: not gated on state.active. The 3D gizmos live in the world, so the
  -- user often needs free-cam to actually reach them when positioning cam2.
  if not state.garageRef then return end
  local worldM = state.garageRef:getWorldTransformationRaw()
  if not worldM then return end
  local invM = worldM:inverse()

  -- Part gimbal: present whenever a preview part is spawned. Dragging the
  -- arrows updates previewOffset (garage-local) so the part stays inside the
  -- garage even if the garage itself moves later.
  if state.previewPartRef then
    local local0 = previewPartLocalPos()
    local world0 = worldM:transformPoint(local0)
    local pos = vec3(world0.x, world0.y, world0.z)
    local moved
    pcall(function()
      if not state.partGimbal then state.partGimbal = render.PositioningHelper() end
      moved = state.partGimbal:render(pos)
    end)
    if moved then
      local newLocal = invM:transformPoint(pos)
      local lookN = state.cam2Look:clone():normalize()
      state.previewOffset = vec3(
        newLocal.x - state.cam2Pos.x - lookN.x * 1.5,
        newLocal.y - state.cam2Pos.y - lookN.y * 1.5,
        newLocal.z - state.cam2Pos.z - lookN.z * 1.5)
      positionPreviewPart()
      savePreviewOffset()
    end
  end

  -- Interior gimbal: edit-mode selected instance takes priority over the
  -- spawn-position test object. Drag with the 3D arrows; the position is
  -- stored garage-local on the entry (or interiorTestLocalPos).
  if state.interiorSelected and state.interiorSelected.ref then
    local e = state.interiorSelected
    local world0 = worldM:transformPoint(e.pos)
    local pos = vec3(world0.x, world0.y, world0.z)
    local moved
    pcall(function()
      if not state.interiorGimbal then state.interiorGimbal = render.PositioningHelper() end
      moved = state.interiorGimbal:render(pos)
    end)
    if moved then
      e.pos = invM:transformPoint(pos)
      Interior.positionInteriorObject(e)
    end
  elseif state.interiorTestRef and state.interiorTestLocalPos then
    local world0 = worldM:transformPoint(state.interiorTestLocalPos)
    local pos = vec3(world0.x, world0.y, world0.z)
    local moved
    pcall(function()
      if not state.interiorGimbal then state.interiorGimbal = render.PositioningHelper() end
      moved = state.interiorGimbal:render(pos)
    end)
    if moved then
      state.interiorTestLocalPos = invM:transformPoint(pos)
      local p = state.interiorTestLocalPos
      local c = state.interiorTestCenter or vec3(0, 0, 0)
      pcall(function()
        state.interiorTestRef:setPosition(vec3(p.x - c.x, p.y - c.y, p.z - c.z))
      end)
    end
  end

end

return M
