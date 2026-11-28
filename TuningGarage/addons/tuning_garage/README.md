# Tuning Garage — Addon for Ezy's Car Tuner

Optional add-on for **Ezy's Car Tuner**. Adds a 3D garage that spawns around
the car while the tuning window is open, with a door-opening animation when
you start driving away.

## Behaviour

| Distance from spawn | Action |
| --- | --- |
| 0 m              | Static garage (closed door) spawns at the car position, 85 cm lifted so the floor is level. |
| 0.1 m            | Tuning window auto-closes. |
| 1 m              | Static is swapped for the animated variant; door-opening animation plays once and freezes on the last frame. |
| 14 m             | Whole garage tears down, tuning window stays closed. |

When the player reopens the tuning window from a new position, the garage
respawns there.

## Install

Drop the contents of this repo into the **Ezy's Car Tuner** app folder so
the layout looks like:

```
<Steam>/steamapps/common/assettocorsa/apps/lua/TuningGarage/
└── addons/
    └── tuning_garage/
        ├── garage.lua
        ├── ezy_tuning_garage.kn5
        ├── ezy_tuning_garage_open.kn5
        ├── tg_tuning_garage_open.ksanim
        └── ext_config.ini
```

The main app try-loads `addons.tuning_garage.garage` at startup; the GARAGE
tab in the tuning window appears automatically when the addon files are
present.

## Files

- `garage.lua` — addon module (`init`, `update`, `notifyTuning`, `renderTab`).
- `ezy_tuning_garage.kn5` — static garage geometry.
- `ezy_tuning_garage_open.kn5` — animated garage with door rig.
- `tg_tuning_garage_open.ksanim` — door-opening animation.
- `ext_config.ini` — lamp `ksEmissive` + `[LIGHT_CEILING]` declaration.

## Author

ezy
