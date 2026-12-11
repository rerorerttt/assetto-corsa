# RoutePilot 2.0 — modular mode architecture

## Scope

The app shell owns only shared infrastructure: route recording and persistence, route/boundary geometry, common map and rendering, settings, logging, UI selection, and the CSP entry points. It does not own any mode's per-car control state.

The three built-in modes are independent controllers:

- **Race** — `race_controller.lua` owns lifecycle and per-car state. `race_driver.lua` tracks cars against a continuously optimized trajectory; `race_trajectory.lua` searches the entire recorded corridor and calculates the braking/acceleration envelope; `race_vehicle_model.lua` estimates steering, grip, aero and braking capability per car; `race_traffic.lua` predicts relative motion and plans full-width passes. Race requires a complete, verified boundary recording.
- **Drift** — `drift_controller.lua` owns its route cache, per-car drift state, tyre-profile lifecycle, telemetry and control loop. It does not read or write Race runtime state.
- **Armageddon** — `armageddon_controller.lua` owns its combat runtime, bot state, health, events, rounds, UI state and career integration through `armageddon_career.lua`.

`mode_manager.lua` is the only mode lifecycle dispatcher. It registers adapters, activates exactly one adapter at a time, stops the previous adapter before switching, forwards mode-scoped events, offers named actions for UI commands, and shuts all adapters down on app release. Capabilities (such as route spawn teleport or end-of-route wrap) are declared by each adapter rather than inferred from mode-specific booleans.

## Extension contract

A future mode is a separate Lua module with its own private runtime. Register an adapter with:

```lua
ModeManager.register("NewMode", {
  spawnTeleport = false,
  endTeleport = false,
  start = function(context) return true end,
  update = function(context) end,
  stop = function(context, reason) end,
  onTeleport = function(carIndex, segment, parameter, cooldown) end,
  actions = {
    -- Named UI/API operations exposed to the app shell:
    -- startGame = function(...) return ... end
  }
})
```

The manager guarantees that only the active adapter receives `update`. Undeclared capabilities are denied by default. Mode-to-mode communication is not supported; shared services are passed by the shell as narrow callbacks or read-only route inputs by contract. A mode must not import another mode's controller or access another mode's runtime.

## Shared service boundary

Shared route nodes and saved boundaries are source data, not controller state. Controllers may build private derived geometry from them, but must treat the source route as read-only and must not mutate it. Successful common teleports are reported to the active controller through `ModeManager.notify("onTeleport", ...)`; the selected mode re-anchors only its own progress.

The main app uses narrow Race methods for map visuals, diagnostics, route hints and telemetry. The Race runtime table is not exposed to the app shell. Drift and Armageddon UI commands are exposed through adapter action IDs, not by reading controller internals.

## File ownership

- Shared shell: `RoutePilot.lua`
- Lifecycle, capabilities and adapter actions: `mode_manager.lua`
- Race mode: `race_controller.lua`, `race_driver.lua`, `race_trajectory.lua`, `race_vehicle_model.lua`, `race_traffic.lua`
- Drift mode: `drift_controller.lua`
- Armageddon mode: `armageddon_controller.lua`, `armageddon_career.lua`
- Shared pure geometry: `route_geometry.lua`
- The former Race-only implementations `driver.lua`, `racing_line.lua` and `vehicle_dynamics.lua` are removed. `route_geometry.lua` remains shared and read-only.
- Cross-cutting logging: `logger.lua`

Route samples, boundary records, GIFs, banners, documentation and trace files are retained. They contain user data, shipped assets, diagnostics or project constraints and are not safe to delete as cleanup.

## Verification status

This branch preserves the isolated Drift and Armageddon controllers from `Aarmageddon-0.75-Armageddon-Startup-Guard`. Race uses the documented CSP car state and `ac.overrideCarControls`; it does not write car position or velocity and does not disable physical collisions. The race controller will not start until a full boundary file is present. Static source and LuaJIT checks are not substitutes for in-game validation of handling, braking distances, overtaking, traffic density, controller hand-offs, Drift and Armageddon.
