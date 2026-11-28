# Ezy's Car Tuner

Author: Ezy (all rights reserved)

CSP Lua app for **Assetto Corsa** made by Ezy. Tune the car you're currently driving without leaving the session:

- **Body parts** — spoiler, bumper, side, front, body kit; each with multiple variants. Position and uniform scale are slider-controlled per type.
- **Live skin swap** — wheels and livery textures cycled from the car's own skin folder, no game restart.
- **Custom colour** — tint wheels and livery to any colour via a colour picker.
- **Lights** — headlight tint + underbody glow with colour + intensity controls.
- **Performance booster** — set a top-speed cap, dial in an acceleration boost (percentage), adjust weight ballast and grip. Boost works via direct force at the body so tyres don't spin out.
- **Car part physics** — toggle whether attached parts add their own weight & grip contribution.
- **Per-car presets** with rename + auto-save.
- **Showroom camera** auto-focuses on the active part type with a smooth swoop.
- **Save to car** — exports an `ext_config.ini` so the parts stay attached when the app is closed.
- **Multiplayer sync** — broadcasts your setup over chat (hidden from chat UI) so other players running the app see your tuning.


## Install

1. Copy the folder into:
   ```
   <Steam>/steamapps/common/assettocorsa/apps/lua/
   ```
2. Start AC, enable the app from the sidebar.

Requires Custom Shaders Patch.


## Adding Custom parts

Drop a `.kn5` into `data/`. The filename prefix decides the category:

| File | Category |
|---|---|
| `spoiler_*.kn5` | Spoiler |
| `bumper_*.kn5`  | Bumper |
| `side_*.kn5`    | Side |
| `front_*.kn5`   | Front |
| `body_*.kn5`    | Body |

For per-variant defaults (offset, rotation, scale, physics) edit `parts.lua`.

Have Fun!
