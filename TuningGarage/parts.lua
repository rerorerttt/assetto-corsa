-- Ezy's Car Tuner — parts catalogue.
--
-- This file is *data only*. Edit it whenever you want to:
--   • add a new part type (front, side, body, ...)
--   • change the default position / rotation of a type
--   • give a single KN5 its own placement override
--
-- It is loaded once at startup by TuningGarage.lua. No need to touch the main
-- script when introducing new parts.
--
-- Conventions
-- -----------
-- types[].id           lowercase string; KN5 files with this prefix appear under
--                      this type (e.g. type "front" matches "front_a.kn5",
--                      "front_b.kn5", ...).
-- types[].name         label shown in the TYPE toggle.
-- types[].attachNode   car node the part is parented to. "BODYTR" follows the
--                      car body (squat, roll, etc.). "COCKPIT_HR" for interior.
-- types[].defaultOffset (optional) vec3, meters, relative to attachNode origin.
--                      The position sliders work as a *delta* from this — so
--                      sliders sit at 0/0/0 when the part is at its default.
-- types[].defaultRotation (optional) { axis = vec3, angle = radians }.
--                      Applied once when the part is first loaded.
--
-- partOverrides[id]    (optional) Same shape as a type, but applied to one
--                      specific KN5 (key = filename without .kn5). Use when a
--                      single part needs a different offset than the type
--                      default. Currently empty — all of our KN5s share the
--                      same pivot.

-- Body kits, bumpers, front/side splitters etc. were authored facing the
-- opposite direction from the car, so they all share a 180° yaw + a 60 cm
-- vertical lift to sit on the body. Spoiler keeps its own placement.
local YAW_180 = { axis = vec3(0, 1, 0), angle = math.rad(180) }
local YAW_M90 = { axis = vec3(0, 1, 0), angle = math.rad(-90) }
local BODYKIT_OFFSET = vec3(0.0, 0.60, 0.0)

-- Camera offsets are in car-local space, scaled by the part's bounding-box
-- size (so the framing stays sensible whether you're looking at a tiny lip
-- or a full body kit). Use cameraDistance > 1 to push the camera further
-- away than the auto-fit default.
return {
-- Cameras come in two flavours:
--   • `cameraOffset`  — a direction ratio in car-local space; the app scales
--                       it by the part's bounding box and aims at the part.
--   • `camera`        — explicit `position` + `look` vectors in car-local
--                       space, used as-is. Overrides cameraOffset. These were
--                       captured in-game via the SAVE CAM button and pasted
--                       here so a fresh install gets the same framing.
  types = {
    -- Display order chosen by the user. Adjust freely.
    { id = "spoiler", name = "SPOILER", attachNode = "BODYTR",
      defaultOffset   = vec3(-0.019, 0.97, -1.70),
      defaultRotation = YAW_M90,
      defaultScale    = 0.9,
      cameraOffset    = vec3( 0.7, 0.50, -0.7) },

    { id = "bumper",  name = "BUMPER",  attachNode = "BODYTR",
      defaultOffset   = BODYKIT_OFFSET,
      defaultRotation = YAW_180,
      defaultScale    = 0.855,
      camera = {
        position = vec3( 2.5466,  0.9297, -4.4197),
        look     = vec3(-0.6816, -0.1449,  0.7172),
      },
    },

    { id = "side",    name = "SIDE",    attachNode = "BODYTR",
      defaultOffset   = BODYKIT_OFFSET,
      defaultRotation = YAW_180,
      defaultScale    = 0.855,
      camera = {
        position = vec3( 3.0617,  1.0307, -2.0422),
        look     = vec3(-0.7932, -0.2538,  0.5536),
      },
    },

    -- Skin-driven type. `skinTextureMode = "wheels"` auto-detects rim/wheel
    -- texture filenames per car. `tintMaterials` is a fallback list — the
    -- custom-colour path also auto-detects materials by texture reference.
    -- `dedupSkins = true` collapses byte-identical wheel skins into one
    -- entry while keeping at least one available for tinting.
    { id = "wheels",  name = "WHEELS", kind = "skin",
      skinTextureMode = "wheels",
      tintMaterials   = { "RT_rim", "Rim", "rim", "EXT_rim", "Wheel", "wheel" },
      dedupSkins      = true,
      camera = {
        position = vec3( 2.3222,  0.3525,  1.2797),
        look     = vec3(-0.9999, -0.0152,  0.0017),
      },
    },

    { id = "front",   name = "FRONT",   attachNode = "BODYTR",
      defaultOffset   = vec3(0.0, 0.50, -0.10),  -- 5 cm up, 10 cm back from previous
      defaultRotation = YAW_180,
      defaultScale    = 0.9,
      camera = {
        position = vec3( 1.8888,  1.0090,  4.2139),
        look     = vec3(-0.5454, -0.1422, -0.8260),
      },
    },

    { id = "body",    name = "BODY",    attachNode = "BODYTR",
      defaultOffset   = vec3(0.0, 0.60, -0.05),  -- 5 cm forward from previous
      defaultRotation = YAW_180,
      defaultScale    = 0.855,
      camera = {
        position = vec3(-3.4111,  1.5587,  3.5946),
        look     = vec3( 0.6413, -0.2215, -0.7346),
      },
    },

    -- Skin-driven type. `skinTextureMode = "livery"` auto-detects which
    -- .dds files vary between skin folders (the actual livery textures —
    -- "Skinbase.dds", "metal_detail.dds", "body.dds", "Skin.dds", etc.
    -- depending on the car). `tintMaterials` is a fallback list.
    { id = "livery",  name = "LIVERY", kind = "skin",
      skinTextureMode = "livery",
      tintMaterials   = {
        "EXT_Body", "EXT_body", "ext_body", "EXT_BODY",
        "Body", "BODY", "body",
        "Carrozzeria", "carrozzeria",
        "Paint", "paint",
        "LIVREA", "Livrea", "livrea",
        "SKIN", "Skin", "skin",
      },
      camera = {
        position = vec3(-3.6534,  5.5374,  2.9894),
        look     = vec3( 0.4715, -0.7448, -0.4722),
      },
    },
  },

  -- Per-part overrides. The `physics` table makes a part contribute to the
  -- effective weight / grip while it's attached (only when the "Car part
  -- physics" toggle is on). Weight is kg (positive = adds mass), grip is the
  -- same scale the slider uses (positive = more grip).
  partOverrides = {
    spoiler_a = { physics = { weight = 35, grip = 0.08 } },
    spoiler_b = { physics = { weight = 20, grip = 0.06 } },
    spoiler_c = { physics = { weight = 15, grip = 0.04 } },

    bumper_a  = { physics = { weight = 35, grip = 0.030 } },
    bumper_b  = { physics = { weight = 32, grip = 0.025 } },
    bumper_c  = { physics = { weight = 38, grip = 0.035 } },

    side_a    = { physics = { weight = 10, grip = 0.010 } },
    side_b    = { physics = { weight =  8, grip = 0.008 } },
    side_c    = { physics = { weight = 12, grip = 0.012 } },

    front_a   = { physics = { weight = 30, grip = 0.030 } },
    front_b   = { physics = { weight = 27, grip = 0.025 } },
    front_c   = { physics = { weight = 32, grip = 0.035 } },

    body_a    = { physics = { weight = 55, grip = 0.040 } },
    body_b    = { physics = { weight = 50, grip = 0.035 } },
    body_c    = { physics = { weight = 60, grip = 0.045 } },
  },

  -- Material adjustments applied to every loaded part and written into the
  -- ext_config on Save to Car. The key is the material name as defined inside
  -- the KN5; the value is a flat table of CSP material properties.
  -- See ferrari_599xxevo.ini in CSP for the property reference.
  materials = {
    carbon = {
      diffuseMult = 10,
      normalMult  = 10,
    },
  },

}
