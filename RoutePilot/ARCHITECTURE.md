# RoutePilot architecture

## Runtime structure

- `RoutePilot.lua` is the stable CSP entrypoint. It registers module directories and forwards host callbacks.
- `app/application.lua` is the composition root. It owns application lifecycle, the App-level track model, recording/editing and mode dispatch.
- `app/map_view.lua` owns map, boundary, arrow and world-line rendering. It receives named read-only callbacks for mode state, overtake status and Drift preview; it does not import mode controllers.
- `core/` contains mode-neutral infrastructure: route geometry, logging and low-level AI placement.
- `modes/race/` owns Race driving, racing-line planning, vehicle-dynamics measurements, map-section analysis and private Race state.
- `modes/drift/` owns Drift route/control/progress and recovery policy.
- `modes/armageddon/` owns combat, round and career state.

## Dependency and ownership rules

1. A mode may import `core/` and modules from its own mode directory. It must not import another mode.
2. App alone selects the active mode. Exactly one controller is dispatched to write car controls in a frame. `map_view.lua` is presentation-only. RaceRuntime creates and owns its private runtime state and Driver instance, including spawn, recovery, telemetry and AI update sequencing.
3. Controllers do not receive a write-through proxy to App state. Race creates and owns its private runtime table inside `race_runtime.lua`; App passes only a snapshot of named route/config inputs and narrow track-service callbacks. App never shares its state table with Race or reads/mutates per-car Race state directly.
4. App may pass explicit service callbacks at controller setup, but modes do not invoke another mode's controller API.
5. Race spawn and recovery helpers are invoked only from the Race dispatch path. Drift has its own forward recovery policy and calls only the neutral `core/vehicle_recovery.lua` placement primitive; it cannot call Race spawn/recovery. Armageddon retains its own recovery state machines.
6. Track data remains in `Tracks/`; images and GIFs remain in `Images/` relative to the unchanged app directory.
7. CSP module search paths are registered by the entrypoint through `package.add(dir)`, as documented in the bundled Lua SDK.

## Development ownership

- Race control/update/spawn/recovery/telemetry: `modes/race/race_runtime.lua` and `modes/race/driver.lua`.
- Race trajectory optimization: `modes/race/racing_line.lua`.
- Drift control/recovery: `modes/drift/drift_controller.lua`.
- Armageddon combat/rounds: `modes/armageddon/armageddon_controller.lua`.
- Armageddon career: `modes/armageddon/armageddon_career.lua`.
- Shared route sampling: `core/route_geometry.lua`.
- Generic AI placement: `core/vehicle_recovery.lua`.

App owns the interface, recorded route, route recording/editing and user preferences. `map_view.lua` owns presentation. The controllers own their mutable runtime and algorithms; cross-cutting infrastructure belongs in `core/` only when genuinely mode-neutral.
