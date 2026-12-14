# Modes

Each direct subfolder is discovered automatically when RoutePilot starts. A module folder can contain `mode.lua`, an optional `banner.jpg`, scripts, assets and its own data. A missing banner produces a plain title card. A folder without a valid `mode.lua` remains visible but cannot be started.

A new gameplay module returns a table from `mode.lua` with `name`, optional `label` and `banner`, and a `controller` table implementing `start(context, sim)`, `update(sim, dt, context)` and `stop(reason, context)`. The context provides `getSim`, `getCar`, `getRoute`, `getBounds`, `isLoop`, `setStatus` and `log`. Built-in Race, Drift and Armageddon retain their existing controllers and lifecycle.
