# RoutePilot — unified trajectory traffic

CSP Lua app for Assetto Corsa. RoutePilot records the player's route and recorded road boundaries, then controls AI cars using its own route geometry and vehicle-aware speed planning. It does not depend on the track's native AI fast line.

## Install

Copy the `RoutePilot` folder into:

`assettocorsa/apps/lua/RoutePilot/`

Enable RoutePilot in Content Manager's Lua Apps list and open it in a session.

## First use

1. Drive the desired route with the player car.
2. Start route recording before driving.
3. Drive a full lap and stop recording.
4. Save the route and its recorded left/right road boundaries.
5. Add AI cars to the session and start the autopilot.

Routes are stored per track/layout and loaded when the app starts on a track with a saved route.

## One driving system for one car and for a group

The same planner handles a single AI car and any group of active AI cars. With no nearby traffic, it builds the fastest road-valid racing trajectory and speed profile. When other vehicles are present, they become moving obstacles inside that same trajectory optimization; the driver does not switch to a separate lane or overtaking controller.

The optimizer searches continuous lateral offsets inside the recorded road boundaries. It predicts each vehicle's longitudinal and lateral movement, checks the complete vehicle footprint against other cars and the road, and chooses a collision-free path that minimizes estimated travel time. Passing can happen on either side when enough space and braking/closing-speed margin exist. After passing, the optimized path naturally converges toward the fastest line again.

If no collision-free path can be found, the car keeps its road-valid racing path and limits speed using the nearest relevant obstacle, relative speed, vehicle length and estimated braking capability. It retries trajectory planning as the obstacle field changes. There are no fixed lane IDs, lane ownership, reserved passing slots, or separate PASS/RETURN states.

## Vehicle control and speed

- Route geometry is reconstructed from recorded world coordinates and cumulative route distance.
- Racing-line optimization uses the full available road width while respecting the car's oriented footprint.
- The speed planner accounts for route/path curvature, measured lateral grip, braking response and acceleration capability.
- Throttle control uses wheel-slip and lateral-load feedback; it does not rely on a fixed cruise-speed ceiling.
- RoutePilot controls steering, throttle and brake. It does not issue gear, clutch, reverse or stock AI spline commands.
- Manual player control remains untouched. When the player's car is explicitly under native Ctrl+8 AI control, it can be adopted by the same RoutePilot driver.

## Diagnostics

The trace includes route progress, path mode, target speed, throttle/brake, wheel slip, and traffic state. New traffic diagnostics include:

- `UNIFIED_TRAFFIC_NO_PATH`: no collision-free path was found within the current planning horizon; the controller falls back to safe following speed.
- `UNIFIED_TRAFFIC_PASS_PATH`: the optimizer found a path with predicted lateral clearance around a slower vehicle.
- `OBSTACLES` and `PATH_CLEAR` in the car telemetry: current obstacle count and whether a collision-constrained trajectory was accepted.

## Current implementation status

The unified planner is implemented in `driver.lua`, `race_traffic.lua`, and `racing_line.lua`. The old discrete-lane coordinator, lane reservations, lane-following states, and overtake-side map marker have been removed from this branch.

The source has been reviewed for balanced Lua control blocks and stale lane-coordinator references. No Lua compiler or Assetto Corsa/CSP runtime session was available during this implementation pass. Therefore source-level review must not be described as proof that the cars are already collision-free or that performance is validated in-game. Runtime verification is still required for passing on both sides, simultaneous group maneuvers, opposing traffic, narrow road sections, obstacle braking, and FPS with many cars.
