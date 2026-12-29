## 2026-12-29 — RevDaemon rebrand and Boosty links (0.9.46)

Renamed the user-facing application title and window title to `RevDaemon`, updated the free-edition description, localized diagnostic label, startup/log branding, README and project documentation. Kept the on-disk `RoutePilot` folder, `RoutePilot.lua` entry filename, legacy storage key, route-file locations and log filenames unchanged so existing installations, saved routes, language/UI preferences and updater paths remain compatible. The Drift and Armageddon paid-mode cards now show a clickable `boosty.to/revdaemon` link; clicking it opens `https://boosty.to/revdaemon` in the system browser using CSP's `os.openURL()`. Source-level checks only; in-game interaction and browser launch still require Assetto Corsa/CSP verification.

## 2026-12-29 — Free edition: Race only, paid modes locked (0.9.45)

Created the free edition on branch `405`, based on `0.404`. Race Mode remains fully selectable and playable. Drift and Armageddon remain visible in the mode browser but are covered by a muted grey overlay with a native lock symbol and the label `Paid version`; clicking them only displays the paid-version notice. A dispatcher-level guard also rejects every non-Race mode in the free build, so the locked cards cannot be bypassed through normal mode selection. The underlying Race controller and Race recovery logic are unchanged. Static source verification only; in-game rendering and behavior still require Assetto Corsa/CSP testing.

## 2026-12-29 — Natural Armageddon career driver names (0.9.42)

Replaced the full AI career name pool with 100 conventional male and 100 conventional female first-name/surname combinations. Removed unusual or stylized names (including Luca Ricci and similar entries). Kept the player slot and all driver IDs/order intact, so persistent career statistics remain attached to their existing roster slots. Portrait-to-driver assignments and gender metadata are unchanged. Source-level verification only.

## 2026-12-29 — Gender-correct Armageddon names and portraits (0.9.40)

Working branch: `0.404`. Added explicit gender metadata to the 20-driver career roster and replaced four male-coded roster entries with clearly female names. The portrait loader now separates unsuffixed `portrait_N` assets (male) from `portrait_N_f` assets (female), and selects only from the speaker's matching gender pool. Male and female portrait rotation counters are independent; there is deliberately no cross-gender fallback. Renamed the female `portrait_4.jpg` asset to `portrait_4_f.jpg`. Updated the no-directory-scan fallback to the actual bundled portrait filenames. Gameplay/combat behavior is unchanged; source-level verification only.

## 2026-12-29 — Armageddon English localization audit (0.9.39)

Working branch: `0.404`, created directly from `0.402`. Audited the complete Armageddon UI, combat HUD, round results, career screen, contracts, news feed, dynamic status messages, achievements and error messages. Corrected the terminology so death is rendered as `DEATH`/`DEATHS`, kills as `KILLS`, and a kill confirmation as `KILLED!`; `ELIMINATED` is no longer used as a translation for death. Added complete phrase-level English translations for the remaining Armageddon messages and natural English wording for career/news text. The Russian UI remains available. No Armageddon gameplay logic was changed. Source-level localization audit only; in-game visual verification still requires Assetto Corsa/CSP.

## 2026-12-29 — Complete Drift-0.403 logic ported into 0.402 mode architecture (0.9.38)

The Drift controller and its route geometry are now taken from branch `Drift-0.403` in full. The controller remains isolated at `Modes/Drift/drift_controller.lua` and loads its own `Modes/Drift/route_geometry.lua`; Race continues to use its own controller and geometry through the existing `Core/ModeManager.lua` architecture. The 0.402 main dispatcher, mode switching, Race controller, and Race recovery path remain in place.

Removed the 0.402-only Drift physics worker, scoreboard/HUD hooks, and the extra 0.402 rescue-watchdog pass inside Drift. Drift's off-route recovery is now the implementation supplied by 0.403; the shared Race watchdog remains active for Race mode. No 0.402 Drift control or scoring algorithm is mixed into the 0.403 controller.

Static integration checks confirm that the 403 controller exposes every Drift API used by the 402 dispatcher, all legacy 402-only Drift API calls were removed, the Drift module path resolves through the 402 mode loader, and Race watchdog invocation remains in the Race branch. Assetto Corsa/CSP runtime testing was not available here; actual driving and recovery behavior still require an in-game test.

## 2026-12-29 — Physics-rate RWD wheelspin control (0.9.37)

The previous RWD implementation only requested throttle and reduced tyre grip. It did not issue any command that directly changes driven-wheel angular speed, so it could still produce no visible rear wheelspin when the AI/tyre model retained control of the driven axle. The bundled CSP SDK documents physics workers as running at 333 Hz for continuous physics operations. The physics-worker SDK exposes `physics.getWheelAngularSpeed()` and `physics.addWheelTorque()` (but not the app-thread `physics.setWheelAngularVelocity()` setter), and CSP's own debug app uses `addWheelTorque()` from a physics worker. Added a dedicated `DriftWheelspinWorker.lua` using the documented shared-structure pattern (`ac.connect`) and started it from Drift mode. The controller publishes a per-car target angular speed only for RWD AI cars, derived from body-forward vehicle speed, measured rear tyre radius, requested slide angle and measured wheelspin error. The worker reads each rear wheel's actual angular speed and applies a bounded corrective torque command to the rear-left and rear-right wheels at physics rate; it does not touch front wheels or non-RWD cars. The target is removed when braking, handbrake, boundary emergency, close traffic, neutral/reverse gear, or leaving Drift mode. Existing grip feedback, steering, convoy, and recovery logic remain in place.

The TC setter now checks the SDK's documented changed-item count instead of treating a successful `pcall` as proof that TC changed. Telemetry includes the requested rear-wheel angular speed so the worker command can be distinguished from measured wheelspin. Static source checks only; the app cannot be run in Assetto Corsa/CSP in this environment, so physics behavior and stability still require an in-game run.

# RevDaemon development status

## 2026-12-29 — Complete Drift state defaults for seeded cars (0.9.29)

Follow-up audit of every Drift state creation path found that spawn-seeded cars use `makeCarState()` directly, bypassing the extra defaults previously added to the first-update fallback. If CSP rejects the optional rear-grip setter, `applyCarProfile()` leaves `rearGripDecrease` unset; the later rear-spin diagnostic compares that nil value numerically and throws before control output. The shared factory now initializes rear-grip state, drivetrain grip limits, grip update timer and stable-hold timer. Both ordinary first-update cars and explicitly spawn-seeded cars therefore receive the same complete defaults, regardless of whether optional CSP physics setters succeed.

Static checks confirm both state creation paths use the shared factory, every field read by direct numeric comparisons has a numeric default or is assigned before use, and the previous 0.9.28 spawn seeding fix remains present. No Assetto Corsa/CSP runtime or Lua compiler is available here; this is source-level validation only.


## 2026-12-29 — Drift first-frame control failure and spawn route seeding (0.9.28)

The current Drift controller created its first per-car state with a separate inline table instead of the shared `makeCarState()` factory. That table omitted `drivenSpinFiltered`, which is read in an arithmetic expression later in the same update. The enclosing per-car `pcall` caught the nil-arithmetic exception, so the app stayed open but the controller exited before writing steering, throttle or brake. Replaced the duplicate partial table with the complete state factory and explicitly initialized the additional Drift-only fields.

The spawn routine also stored a Race-only `spawnHints` entry after moving a car, while Drift maintains its own private route progress and never consumed that hint. Spawn now calls `Drift.seedCarProgress()` directly when Drift mode is active, preserving the exact route segment and interpolation parameter from the spawn point. Race mode retains the existing `spawnHints` behavior.

Verified the affected code paths against the bundled CSP Lua SDK on the repository's `main` branch: `ac.overrideCarControls()` returns a nullable control structure, `steer` is normalized from -1 to 1, and `combineAxis=false` disables combination with the original pedal/handbrake values. The control writer itself remains unchanged. Static checks confirm the shared state factory initializes `drivenSpinFiltered=0.0`, the Drift spawn path seeds its private progress, and Race spawn hints remain intact. No Assetto Corsa/CSP runtime or Lua compiler is available here; in-game behavior is not claimed as validated.


Updated: 2026-11-24

## Active traffic model

This branch is based directly on `main` and replaces the previous generic/random overtake behavior with the requested minimal two-lane rule set.

- Every AI starts in the left lane, whose center is derived from the saved left/right route bounds.
- AI cars alternate by AI car index: odd indices (1, 3, 5, ...) are capped at 40 km/h; even indices (2, 4, 6, ...) use the app's existing `speedMax` and curvature/braking planner.
- Only fast-class cars overtake.
- A fast car detects a slower vehicle ahead in its current left lane, checks that the right lane exists and is clear in a longitudinal window both ahead and behind, then moves to the right lane.
- It stays in the right lane until its front has advanced by the combined vehicle lengths (approximately two car bodies) beyond the target. It then checks the left lane; if occupied, it remains right and retries on later updates. It returns left only when that lane is clear.
- Passing is disabled unless each half of the saved corridor is at least 2.7 m wide. With symmetric 7 m bounds, lane centers are +1.75 m and -1.75 m from the recorded route. On narrower single-lane corridors, all cars stay centered on the recorded route instead of being shifted into a fictitious left lane.
- The existing stuck-car rescue and `teleportHome()` mechanism from `main` were not modified.

## Files changed

- `RoutePilot/driver.lua`: deterministic slow/fast assignment, left-lane target, right-lane pass, two-body clearance before return, and lane occupancy checks.
- `RoutePilot/README.md`: documents the behavior.

## Validation status

Static source inspection only. This branch has not been executed in Assetto Corsa/CSP. Required in-game checks:

1. Confirm all AI cars adopt the controller and initially settle into the left lane.
2. Confirm speed pattern by AI index: 1=40 km/h, 2=fast, 3=40 km/h, 4=fast.
3. Confirm fast cars pass only using the right lane and do not enter it when occupied.
4. Confirm a fast car remains right until it has cleared the target by approximately two vehicle lengths, then returns left only when clear.
5. Confirm single-lane/narrow bounds disable passing.
6. Confirm the existing stuck recovery still teleports a car after its original timeout.

Do not treat static checks as runtime validation. Preserve existing working spawn, AI adoption, steering, and rescue behavior unless a reproducible defect requires a targeted change.


## 2026-11-24 trace-driven corrections

The uploaded `routepilot_trace.txt` exposed three concrete defects in the prior build:

- `laneOccupied()` used a 2.2 m center-distance threshold. On the 7 m symmetric corridor, the player car on the recorded centerline (0 m) was therefore incorrectly treated as occupying the right lane centered at -1.75 m. This caused repeated `OVERTAKE_DENIED right_lane_occupied`. The lane-center threshold is narrowed to 1.25 m so a car between lane centers is not assigned to either lane by mistake.
- `walkLine()` returned only a future point, while `linePointAtLateral()` applied lane offset using the tangent of the segment under the car. In bends this used the wrong normal and distorted the offset path. `walkLine()` now also returns its sampled segment and interpolation parameter; lane offset is applied using the tangent at the future sample.
- Steering preview was configured as 14 m + 0.8 seconds of speed, capped at 50 m. This is excessive for the 3 m-spaced Nevada route points and makes fast cars aim across the inside of corners. Preview is reduced to 7 m + 0.10 seconds, capped at 18 m; steering response/filter are made more responsive.
- The trace also showed a once-per-second `UPDATE_ERROR`: telemetry formatted the removed `p.pace` field with `%.2f`, aborting the outer update callback. Telemetry now safely prints 0 when that legacy field is absent.

These are source-level corrections. The updated Lua has not yet been run in Assetto Corsa; verify corner tracking, right-lane entry, and the telemetry error count in a new trace before calling the behavior validated.


Additional controller refinements in the same trace-driven pass:

- Lane changes now ramp the commanded lateral offset at 1.5 m/s instead of stepping instantly from the left-lane center to the right-lane center and back.
- The fast-car curve planner's lateral-acceleration target is reduced from 9.0 to 6.0 m/s² to leave more grip margin and reduce corner overspeed. This is a conservative control target, not a claim about every car's physical grip.
- Steering preview and lane-offset geometry changes remain as described above. The slow/fast alternation, 40 km/h slow cap, two-body pass clearance, and existing teleport recovery are retained.

## 2026-11-24 latest user trace: controller and lane-change diagnosis

The latest 153-second trace on `skidpad05_skidpad` confirms that the previous steering/lane-change corrections did not solve the reported behavior. Do not treat PR #6 as validated.

Confirmed from the trace and current source:

- The route bounds loaded from disk are `[-1.5, +1.5]` m for all sampled telemetry: a 3 m corridor. `laneCenters()` deliberately returns `nil` unless both halves of the corridor are at least 2.7 m wide. Therefore `updateOvertake()` exits before it can initiate a pass. The trace contains no `OVERTAKE_BEGIN`, `OVERTAKE_END`, or `OVERTAKE_DENIED` events, and every telemetry sample has `OT_SIDE=0`. This is not a failed lane-change ramp: the two-lane state machine is never entered because the loaded route is single-lane. A real 7 m two-lane bounds profile is required; do not fabricate a 7 m corridor on a physically narrower road.
- Steering telemetry proves loss of tracking: commands repeatedly saturate at `STEER=+/-0.750` while signed lateral offset grows to 9–14 m. Some cars track the same route with sub-meter error, so the issue is not simply a globally too-small steering gain. The current controller maps target-point heading error directly to normalized steering (`angle * STEER_GAIN`) rather than calculating path curvature/vehicle steering demand. The target is sampled from a piecewise-linear polyline and lane offset uses one segment tangent, so target direction can change abruptly at vertices. The current trace does not provide enough information to claim one universal gain adjustment will fix this.
- The local nearest-segment search can fall back to a global nearest-segment scan after the car is more than 15 m from the route. On a closed or self-near route this can snap the controller to a geometrically nearby but topologically wrong branch. This must be guarded by route-progress continuity and heading agreement before a global re-acquisition is accepted.
- Overtake detection and clearance still use world-space projections onto the car's instantaneous heading (`carAheadFull()` and `passedDistance`). On bends this is not equivalent to progress along the recorded route and can misclassify front/behind or the two-body clearance. Lane occupancy should also be evaluated in route coordinates, not only by the current heading vector.

Required next implementation work:

1. Replace point-angle steering with a path-following controller that uses a smooth route tangent/curvature, signed cross-track error, heading error, and lateral-velocity damping. The controller must aim along a continuous path rather than chase each raw recorded vertex; add telemetry for heading error, target lateral offset, curvature, and steering saturation.
2. Make route-segment tracking continuity-aware. Keep route progress monotonic for normal forward motion and only re-acquire globally when both distance and heading/topology checks support it.
3. Convert front/behind, lane occupancy, and two-body pass clearance to signed route-progress distances. Preserve the fixed sequence: left lane -> right lane -> complete two-body clearance -> verify left lane clear ahead and behind -> left lane.
4. Keep the physical corridor constraint explicit. The current trace's 3 m bounds cannot support two lanes; test the passing state machine only after loading/recording the intended 7 m bounds profile.
5. Re-run static checks and update this file after each code change. No Assetto Corsa/CSP runtime test has been performed by the assistant; only a new user trace can validate actual handling.

## 2026-11-24 implementation pass: path tracking and route-space traffic

Implemented in source on this branch (not yet runtime-validated):

- Replaced the raw point-angle steering command with a smooth Catmull–Rom path sample and a Stanley-style feedback controller. Steering now combines future path tangent/heading error, signed cross-track error to the active lane center, a bounded preview correction, and reduced lateral-slip damping. The future lane offset uses the tangent of the smoothed sample, not the raw segment chord.
- Added an estimated preview-path curvature and telemetry for CROSS, HEAD, CURVE, route progress, lane target, and steering saturation. Curvature is currently diagnostic; no unverified wheelbase or steering-lock property is assumed from the CSP API.
- Added cached cumulative route distance and per-car route projection. Front/behind gaps, lane occupancy windows, and pass clearance are now calculated along the recorded route rather than by projecting world-space positions onto the car's instantaneous heading.
- The passing car remains in the right lane until route-progress clearance reaches the sum of both vehicle lengths. Returning left still requires a separate occupancy check over both ahead and behind route distances.
- Added per-car route-segment locking. A car may use global nearest-segment reacquisition when it first joins the route; after that, its projection stays within the local progress window to avoid jumping to a geometrically close branch at a crossing. Route metrics rebuild when the number of recorded nodes changes.
- Added an explicit OVERTAKE_DISABLED corridor_too_narrow log for fast cars when the loaded corridor cannot support two lanes. The 3 m profile in the supplied trace remains single-lane; the user must load/record a genuine wide-enough profile (the intended symmetric profile is 7 m).
- First route acquisition is now a one-time global search biased toward the segment direction that best matches the car's heading (absolute alignment, so reverse-facing spawn orientation is not assumed). After acquisition, each car stores its own segment and uses only the local route window. Lane-change destination reservations are visible to other AI cars immediately, before the vehicle has physically crossed into the target lane, preventing multiple fast cars from claiming the same gap in one update cycle. Clearance windows expand with vehicle speed.

Important remaining limits and validation:

- The controller is a first implementation of smooth path tracking, not a vehicle-model controller with calibrated wheelbase/steering ratio. Its normalized steering response still needs in-game calibration against the new CROSS, HEAD, CURVE, and SAT telemetry. Do not increase gains blindly.
- Route-progress traffic logic assumes vehicles follow the same recorded route direction. Opposing-direction traffic on a shared physical oval still needs a direction-aware conflict rule and must be tested explicitly; do not claim that oncoming negotiation is solved.
- Static source inspection has not established runtime correctness. No Assetto Corsa/CSP session has been run by the assistant. Check Lua load/errors, line tracking on straights and bends, first-frame route acquisition, traffic gaps, both lane transitions, and recovery before treating this build as usable.
- Spawn, AI adoption, speed alternation, and teleportHome() were retained. No merge to main was performed.

Source check after this implementation pass: the edited Lua files have balanced block keywords and delimiters, and targeted source assertions confirm that the driver uses route-space leader/pass calculations, lane reservations, smoothed path sampling, first-acquisition route locking, and the existing rescue call. This is only a structural/source check; no Lua compiler was available and no Assetto Corsa/CSP runtime test has been performed.


## 2026-11-24 first-stage route geometry replacement

Implemented on the PR branch; not yet validated in Assetto Corsa/CSP:

- Added `RoutePilot/route_geometry.lua` as the single route-geometry source for the driver. It samples the recorded Catmull–Rom route, accumulates distance along the sampled curve (arc-length lookup table), and exposes route sampling and projection in that same coordinate frame.
- Route projection now returns signed lateral offset relative to the projected curve tangent, route progress in meters, segment metadata, and projection distance. The controller uses that projection for its cross-track error and samples its lookahead point by arc distance; it no longer mixes the raw chord-based `findNearestSeg/lateralOf/walkLine` frame with a Catmull–Rom tangent.
- Curvature is calculated from signed change in neighboring sampled tangents divided by the distance along the sampled route. The speed planner samples this curvature at fixed route-distance intervals ahead instead of using the previous vertex-angle estimate.
- Once a car acquires the route, projection is restricted to a bounded forward/backward arc-distance window around its previous progress. Closed-loop wrap is handled in signed progress space. If a locked projection cannot be found, the driver fails safe (zero throttle/full brake) rather than silently snapping to a distant branch.
- Locked projections search only the local arc-length window using binary search into the sample table; full-route scans are reserved for initial acquisition. Sampling uses 8 subdivisions per recorded segment to limit cache size.
- Loading a route invalidates the cached geometry so a route with the same point count cannot accidentally keep the old spline.

Scope deliberately not claimed as complete: this stage does not calibrate normalized steering against each car's steering ratio/wheelbase, does not add lane-boundary recovery, and does not solve direction-aware opposing traffic. Bounds are still read from the saved per-node corridor and are not expanded or fabricated.

Validation performed: source-level inspection of the changed modules and call sites. No Lua interpreter/compiler and no Assetto Corsa/CSP runtime were available, so syntax/runtime behavior and actual vehicle tracking remain unverified. The next in-game trace must confirm monotonic route progress, stable segment identity through bends and the start/finish seam, consistent signed lateral offset, and finite/non-spiking curvature before this stage is accepted.


## 2026-11-24 manual player telemetry test build

Added passive telemetry for the human-driven car (car index 0), using the same one-second log cadence and the same telemetry formatter as AI cars:

- The player is observed every app update frame to keep route projection/progress continuous; the most recent snapshot is written by the existing once-per-second logger.
- The player line is written as `CAR=0 ... MODE=PLAYER` in the existing `routepilot_trace.txt`, alongside AI rows if AI cars are present.
- Position, speed, velocity-derived slip/yaw/lateral acceleration, route segment, route progress, distance from the drawn route, signed lateral offset, heading error, sampled route curvature, and saved bounds are measured from the player car and the shared route geometry.
- `STEER` is the normalized live controller input from the documented `ac.getControllerSteerValue()`; `GAS` and `BRAKE` are the actual `ac.StateCar.gas` and `ac.StateCar.brake` values. These are observational values, not commands.
- `TARGET_SPEED=-1.00` marks “not applicable” for the manually driven car; `PACE=0`, `OT_SIDE=0`, and `LANE=0` are neutral placeholders because the player has no AI target or overtake lane. `SAT` is set only when normalized player steering input is effectively at its full limit.
- The player observer is separate from `state.p` and is never passed to `Driver.update()`. It does not call `ac.overrideCarControls()`, so it cannot steer, throttle, brake, or otherwise take control of the player's car.
- Player telemetry is emitted only when a route with at least two points exists and route recording is not actively in progress. It works whether the route was loaded from disk or has just been drawn and stopped.

Validation: verified the input/property names against the repository's bundled CSP Lua SDK (`ac.getControllerSteerValue()`, `ac.StateCar.gas`, `ac.StateCar.brake`, `ac.StateCar.position/velocity/look/speedMs`). Source-level checks confirm player observation is called per update, the row is written through the existing logger, and no player control override is made. No Assetto Corsa/CSP runtime is available here; the next in-game check must confirm one `CAR=0 MODE=PLAYER` row per second with changing inputs and route metrics while the car is driven manually.


## 2026-11-24 predictive arc steering and wheel-slip traction control

Implemented on the feature branch; pending in-game validation:

- Replaced the previous blended heading/cross-track point controller with a pure-pursuit curvature controller. The target is sampled from the Catmull–Rom route by arc distance ahead of the car; the controller calculates signed curvature from the target point in the vehicle frame. It does not steer toward the next raw recorded node or treat each node pair as the driving target.
- Increased the speed-dependent preview from 7 + 0.10 × speed (clamped to 7–18 m) to 12 + 0.35 × speed (clamped to 10–28 m). The sampled spline curvature at 55% of the preview distance is added as a 20% feed-forward term, so steering begins before the heading error becomes large. Normalized steering gain is now 4.5; steering limit and rate limit remain in place.
- Added a closed-loop traction limiter using the documented CSP ac.StateCar.wheels[0..3].slipRatio and .speedDifference values. Positive longitudinal wheel slip cuts throttle immediately; throttle is restored gradually at 1.25 scale units/second. The configured intervention starts at 0.10 slip and reaches its maximum 88% cut at 0.28 slip.
- Added a cornering grip reserve: requested throttle is reduced as measured lateral acceleration approaches the planner's configured lateral-acceleration limit. The existing low-speed launch cap remains as a secondary safeguard.
- The same wheel-slip measurement is included in passive player telemetry for comparison. AI trace rows now append WHEEL_SLIP, TC_SCALE, and STEER_CURV; player rows show measured wheel slip and a neutral traction scale because the app does not control the player.
- Verified the wheel and steering-related field names against the repository's bundled CSP Lua SDK. Static source assertions confirm the pure-pursuit arc target, curvature feed-forward, wheel-slip read, throttle cut/recovery, telemetry fields, and absence of player control override.

Limitations: this is a feedback controller, not a physical guarantee that no tyre can ever spin. Grip, tyre model, drivetrain layout, surface, and physics update timing vary by car. No Assetto Corsa/CSP runtime test or Lua compiler test has been run in this environment. The next in-game trace must be used to verify steering sign, bend entry/exit, lateral error, wheel-slip response, and whether throttle oscillates. Do not treat this implementation as validated until that test is reviewed.

- Corrected the curvature speed cap: removed the old 11 m/s minimum-apex-speed floor, which could override the calculated safe speed in tight bends. The planner now preserves the curvature-derived speed cap instead of forcing the AI to enter a bend too fast.


## 2026-11-24 BEST-KNOWN-GOOD BASELINE

The user tested this build in Assetto Corsa and explicitly confirmed it as the best-performing RevDaemon version so far: cars hold their assigned lanes accurately, faster cars change lanes and overtake cleanly. Treat this exact revision as the known-good baseline. Do not replace its lane assignment, lane-following, overtaking coordination, or steering/throttle behavior during future experiments without first creating a separate experimental branch from this baseline. Preserve this branch and compare future changes against it. User's in-game confirmation is the validation evidence for lane discipline and overtaking; it does not imply every possible car/track combination has been tested.


## 2026-11-24 experimental: spawn direction and predictive boundary guard

Created experimental branch `routepilot/predictive-boundary-guard-2026-11-24` from the user-confirmed best-known-good commit `15b65f3b9be588f210e7b4490eb8c63ba9ad8864`. The baseline branch remains untouched.

The fresh `nevadadrift` trace exposed an initial route-tracking failure: immediately after `SPAWN_FINISH`, AI rows reported 70–81 m line error and heading errors close to 180 degrees. Source inspection found that spawn passed the negated recorded-route direction to `physics.setAICarPosition()`. The experimental branch now passes the recorded forward vector. Spawn reference projection also scores candidate route segments using the player's heading, reducing wrong-branch selection at crossings, and logs the selected reference and each spawned car's position/direction.

The driver now rejects first-time route acquisition when the nearest route sample is more than 8 m away or points substantially against the car's heading. Rejected acquisition fails safe instead of commanding the AI to drive toward a distant, topologically unrelated section.

A predictive corridor guard was added to steering. It samples saved bounds across the full lookahead horizon, transforms those bounds from the raw node-chord frame into the smoothed spline's lateral frame, includes the vehicle's rotated AABB footprint (width and length) plus a safety margin, and constrains the lane target to the common safe lateral interval. It predicts lateral drift from current velocity and adds corrective steering before the projected footprint reaches a boundary. If predicted boundary error exceeds 0.45 m, the speed target is reduced. Trace rows now include `BOUNDARY`, `SAFE`, and `BODY` diagnostics.

Validation performed so far: source-level inspection and targeted static assertions only. This branch has not been run in Assetto Corsa/CSP. In-game verification is required for spawn heading, first route acquisition, corner cutting, full-body boundary clearance, and lane-change/overtake preservation. Do not merge this branch or alter the best-known-good baseline until the user tests it.


## 2026-11-24 follow-up: deterministic spawn projection and boundary footprint

The fresh trace on `routepilot/alternating-left-lane-passing-2026-11-24` records `LOAD_ROUTE points=240`, `SPAWN_FINISH moved=5 failed=0`, then the first AI samples show 70.49–81.25 m route distance errors and heading errors close to 180 degrees. The player sample at the same start has about 20 m route distance error. This confirms that the AI's first route association is not trustworthy and that steering-gain changes are not an appropriate fix. The checked-in `line_nevadadrift.txt` currently contains 230 points, not the 240 reported by the runtime trace; therefore the exact route data used in that session is not present in this branch and the geometric failure cannot be reproduced exactly from the committed route file.

The SDK declaration for `physics.setAICarPosition(carIndex, pos, dir)` documents `dir` only as a vector and does not specify its sign convention. The experimental positive-vector change has therefore been reverted to the previously user-verified negative-vector call. No claim is made that the sign itself caused the route jump.

Spawn now retains the exact raw route segment index and interpolation parameter used to place each AI. The driver maps that pair into the Catmull–Rom geometry's arc-length coordinate with `Geometry.distanceAt()` and seeds the car's route lock before its first control update. This avoids relying on a global nearest-point search at a crossing or near-parallel section. The initial seeded projection is rejected if it is more than 8 m from the expected local spline; it fails safe instead of acquiring a distant branch. Spawn trace rows include the raw segment and interpolation parameter, and the driver logs the resulting seeded progress.

Geometry sample/projection metadata now interpolates the raw segment parameter when both spline samples belong to the same recorded segment. This is required for boundary points to be transformed from the raw chord frame into the smoothed spline frame without snapping the interpolation parameter to one of two sample endpoints.

The predictive boundary guard now calculates the vehicle footprint envelope against each future route tangent across the preview horizon, rather than holding the current heading angle constant through the whole bend. If the intersection of safe lateral intervals is infeasible, it records the corridor deficit, chooses the minimax midpoint instead of an unrelated single-sample center, and requests stronger deceleration for a substantial deficit. Lane-offset clamping no longer teleports the commanded offset instantly to the safe interval; it preserves the existing rate-limited transition while boundary steering corrects the trajectory.

Validation performed: inspected the fresh trace, confirmed the SDK declaration, checked that spawn hints are carried from placement through driver initialization, and ran source-level assertions for the new route seeding, metadata interpolation, footprint calculation, deficit telemetry, and braking path. No Lua interpreter/compiler or Assetto Corsa/CSP runtime is available here. This branch remains experimental and has not been tested in-game. The user-confirmed best-known-good branch and PR #6 were not modified.

Additional source-level check for the route-distance seed mapping: on the checked-in 230-point Nevada route, the Catmull–Rom geometry contains 1,841 samples; mapping raw segment/t values to spline arc distance differs from the corresponding raw-polyline distance by at most 1.42 m across sampled test positions. This is within the 8 m seed rejection threshold for that checked-in route. It does not validate the separate 240-point route reported by the runtime trace.


## 2026-11-24 follow-up: remove false boundary-induced stops

The user's latest in-game trace confirms that spawn route seeding now works and the predictive wall guard prevented visible track departures. It also shows repeated full braking and stationary AI cars despite route projection remaining valid and `DEFICIT=0.00`.

Trace inspection found the direct cause in the driver update: `boundaryEmergency` was set whenever the predicted lateral correction magnitude exceeded 0.45 m, even when the common safe corridor was feasible. The update loop then reduced target speed by 4 m/s (or 8 m/s for a deficit), recalculated every frame. This made a lateral steering correction behave like a persistent deceleration command; as speed fell below the decrement, target speed became zero. Example: at 13.78 s CAR 4 had `LINE_ERROR=2.05`, `BOUNDARY=1.29`, `DEFICIT=0.00`, `SPEED=2.93`, and `TARGET_SPEED=0.00`; at 14.78 s it remained stationary with valid route tracking and no boundary deficit. Similar patterns occur for other cars.

Removed the boundary-emergency speed reduction. The predictive corridor still clamps the lane target to the safe interval and adds corrective steering based on predicted lateral drift; the body-footprint guard and its deficit telemetry remain. Boundary correction is now handled by steering rather than automatically braking. This change does not remove curvature-based speed planning, leader-following safety, or the projection-loss fail-safe.

Validation: inspected 2,814 AI telemetry rows in the supplied trace; 99 contained `BRAKE=1.000`, and the representative stop sequence matched the boundary-emergency deceleration exactly. The code change was checked against the exact source block and committed on this experimental branch. No Lua compiler or Assetto Corsa/CSP runtime is available here, so the new behavior still requires an in-game test. The best-known-good baseline and PR #6 remain untouched.


## 2026-11-25 predictive close-obstacle passing and player detection

Reviewed the latest routepilot_trace.txt from the experimental branch before changing the driver:

- The trace contains 4,464 lines, 2,155 AI telemetry rows, and 431 player telemetry rows. The player stayed at the same world position throughout the capture and all 431 player rows reported LINE_ERROR=999.00; the player therefore never acquired a valid route projection in this session.
- Existing lane-change logic completed multiple passes, but it only considered a leader after route projection succeeded and waited for the normal follow trigger. Consequently, an unprojected player could not be selected as a leader or reliably block a passing lane.
- The trace contains 12 OVERTAKE_BEGIN, 10 OVERTAKE_END, and 1,823 repeated OVERTAKE_DENIED right_lane_occupied messages. The repeated denial messages were generated on successive update frames and obscured useful trace information.

Implemented on this experimental branch:

- Added a bounded local world-space fallback for car index 0 only. When the player has no valid spline projection, the AI projects the player's position onto its own current route tangent and can recognize the player as a nearby leader or as an obstruction in the destination lane. Failed projections for other AI cars remain fail-closed to avoid treating a car on another route branch as a same-lane obstacle.
- Lane occupancy now considers vehicle body widths, reserved AI lane targets, and nearby side-by-side traffic. It checks both front and rear approach windows before a lane change. The same physical player fallback is used when checking the destination lane.
- Added an urgent pass trigger for fast AI: when a slower leader is within a speed-dependent approach distance and the AI has a meaningful potential speed advantage, it may begin the pass immediately instead of waiting for the normal follow timer. It still requires the passing lane to be clear and the complete vehicle footprint to fit the safe corridor over a 40 m forward preview.
- During an urgent pass, lateral lane-offset transition and steering response are temporarily faster, while the existing steering limit, stability/traction controls, predictive corridor guard, and normal pass-clearance rules remain active. The steering is deliberately not hard-locked to full input: a permanent full-lock command would undermine control and could cause a spin or boundary departure.
- The AI continues to hold the passing lane until rear-bumper clearance is established, then checks the return lane before moving back. If the player is the pass target and has no route projection, return clearance is measured in local route-tangent space.
- Added a one-second retry cooldown and one-shot denial logging so an unavailable passing lane no longer floods the trace every physics update.

Validation performed: fetched the updated file from GitHub after each write; confirmed all expected urgent-pass/player-fallback/clearance code is present; a structural Lua block and delimiter scan reports balanced blocks and delimiters. This is not a Lua compiler test. No Assetto Corsa/CSP runtime test has been performed. The new behavior remains experimental and must be checked in-game for steering response, lane clearance, player avoidance, and return-to-lane behavior. The trace's player was stationary and outside valid route projection, so it does not itself demonstrate that an AI successfully avoided a moving player.

Latest code commit: 34a2430d11481a9c6431490778667610f7a94f0d. The urgent trigger now uses a 25–60 m speed-dependent lead window, requires at least 5 m/s potential speed advantage, and rejects passes whose estimated relative-distance-to-clear exceeds 130 m. The best-known-good baseline, PR #6, and main remain untouched.


## 2026-11-25 unified traffic and native player autopilot (experimental)

Reviewed the latest supplied `RoutePilot/routepilot_trace.txt` from the predictive-boundary branch:

- The log contains 1,460 lines and 234 player telemetry rows. All player rows are still marked `MODE=PLAYER`; the player's measured speed ranges from 0 to 34.12 m/s. Therefore this capture demonstrates that AI cars can detect and pass the player, but it does not contain a test of the player's native Ctrl+8 AI state.
- The trace still initializes cars 1, 3 and 5 as `SLOW cruise=40.0kmh` and cars 2 and 4 as `FAST cruise=170.0kmh`. Source inspection confirmed that the 40 km/h class was created in `newPersonality()` and that `p.slow` also blocked those cars from initiating overtakes.
- The same log records six overtake starts, five completions and six denials. Existing player avoidance was retained.

Implemented on the new experimental branch `routepilot/unified-traffic-player-autopilot-2026-11-25`:

- The app now checks the existing `car.isAIControlled` state for car index 0. When the native Assetto Corsa Ctrl+8 autopilot activates that state, car 0 is passed through the same `Driver.update()` controller as every other AI car. It receives the recorded route follower, speed planner, lane logic, traffic checks, steering, throttle and braking. No RevDaemon button or custom hotkey was added.
- When the player is not in native AI mode, car 0 remains passive telemetry only; RevDaemon does not override manual steering, throttle or brake. Telemetry distinguishes `MODE=PLAYER` from `MODE=AI_AUTOPILOT`, and avoids writing duplicate rows.
- Removed the alternating index-based SLOW/FAST personality. Every controlled car now uses the same configured `speedMax` ceiling (default 170 km/h) and curve/braking planner; the artificial 40 km/h limit and the fast-only overtake gate are gone. Actual acceleration and attainable speed remain dependent on each car's physics.
- Added a local passing-lane reservation: while an AI car is in an overtake, another car within `max(140 m, speed × 4.5 s)` cannot start a competing pass. This serializes overtakes in a nearby convoy while allowing separated groups to pass independently.
- During an overtake, the controller also checks the vehicle ahead in the passing lane and applies the same safe-following-speed calculation. When the car's own lane is blocked and a vehicle is also ahead in the passing lane, its target speed is limited by the safer of the two lane leaders. If the passing lane is unavailable, the car follows the leader in its own lane instead of attempting a conflicting move.
- Existing front/rear/side occupancy checks, vehicle footprint checks, safe corridor checks, rear-bumper clearance before returning, player fallback detection, projection-loss braking and traction control remain in place.

Source-level validation: the edited app and driver were fetched back from GitHub; no old SLOW/FAST/40 km/h class references remain in the driver; player index 0 is included only when the game reports it as AI-controlled; the new pass reservation and both-lane following-speed paths are present; Lua block and delimiter scans are balanced. This is not a Lua compiler test. No Assetto Corsa/CSP runtime is available here, so Ctrl+8 adoption, player line tracking, convoy serialization and braking behavior still require an in-game test. In particular, the next trace should show `PLAYER_AUTOPILOT_ADOPT`, `CAR_INIT id=0`, and `MODE=AI_AUTOPILOT` while Ctrl+8 is active.

Code commits: app `ff37a0aa3f1c8bb94666beecece632cf39868f98`; driver `8a1466cfdf15a066d8aebd1e2af6874f1fa48381`; two-lane braking follow-up `40c9e2a3345b2104ebaf9e1a7e9291bdffdd78ab`. The best-known-good baseline, PR #6, the previous predictive-boundary branch, and `main` remain untouched.


## 2026-11-25 multi-lane emergency avoidance (experimental)

Reviewed the trace supplied from `routepilot/unified-traffic-player-autopilot-2026-11-25`:

- 1,630 lines, 263 telemetry rows per car (cars 0–5), four `OVERTAKE_BEGIN`, two `OVERTAKE_END`, nine `OVERTAKE_DENIED`, and one explicit `RESCUE id=1` at 233.89 s. The five AI cars did move during the capture (maximum sampled speeds: 23.86–32.31 m/s); the trace does not show all five cars remaining stopped for the entire session. It does show only two completed passes out of four starts and repeated denials.
- The denial reasons were `passing_lane_not_safe` and `right_lane_occupied`. Source review confirmed the controller still had a hard-coded right-lane target, a 5.4 m two-lane gate, and a single passing offset. Urgent mode only increased steering response; it did not search another offset if the right-lane check failed.
- The explicit rescue at 233.89 s matches the unconditional rescue rule: any AI car below 1.5 m/s for 3.5 s was teleported, even if it was queued behind traffic.
- All 263 player rows were `MODE=PLAYER`; there were no `PLAYER_AUTOPILOT_ADOPT` or `MODE=AI_AUTOPILOT` events in this trace. This session therefore does not validate Ctrl+8 adoption. The player projection was invalid (`LINE_ERROR=999`) in 168 of 263 rows.

Implemented on `routepilot/multi-lane-emergency-evasion-2026-11-25`:

- Replaced the fixed right-lane maneuver with a dynamic search across the complete predicted safe lateral corridor. Candidate offsets are sampled every 0.35 m, can be on either side of the current lane, and must clear the target vehicle's body width plus margin.
- Every candidate is checked against physical vehicle positions, front/rear/side occupancy, other AI passing offsets, and the predicted road-boundary corridor. Failed spline projection no longer makes another car invisible to occupancy checks: a bounded local world-space projection is used for nearby cars, not just car 0.
- Removed the global 140 m passing reservation. A reservation now blocks only a nearby car trying to use substantially the same lateral passing corridor; it covers at least 80 m or 3 seconds of travel. This allows genuinely separate free corridors to be used concurrently while serializing cars attempting the same passing line.
- Overtakes can start earlier (45–105 m decision window), including urgent close-gap passes, with a lower 3 m/s estimated pace advantage threshold and a 180 m pass-distance feasibility ceiling. A car at bumper distance can still be detected: leader detection now tolerates a small negative center-to-center gap corresponding to overlapping vehicle footprints.
- Urgent steering multiplies the path-following command by 2.6, allows the full normalized `-1..+1` steering range, raises steering response to 10/s, and raises lateral target transition to 5 m/s. This gives the controller full available steering authority when the selected safe trajectory demands it; it does not hold the wheel at a blind constant lock that could drive into a wall or another car.
- If no passing offset is safe, the car computes a safe following speed from the nearest leaders across the entire available corridor, rather than considering only a fixed second lane.
- Rescue now defers while any vehicle is detected ahead in the safe corridor within 100 m. This prevents the previous 1.5 m/s-for-3.5 s rule from teleporting a car merely because it is waiting in a queue. Recovery remains available when the car is slow and no nearby traffic blocks the route.
- Pass completion uses local route-tangent position as a fallback if the target loses spline projection, and the target being overtaken is excluded from the passing-lane lead-speed limiter so it cannot make the overtaker brake behind the car it is trying to pass.

Static validation after fetching the committed files back from GitHub: Lua block-token stacks are balanced in both edited scripts; delimiters are balanced; the driver has no remaining fixed-right-lane or legacy denial paths; dynamic candidate search, both-direction pass offsets, full-range emergency steering, all-corridor braking, traffic-aware rescue deferral, and target-clearance fallback are present. No Lua/LuaJIT compiler is installed in this environment, and no Assetto Corsa/CSP runtime test was performed. This version remains experimental until tested in-game. The next trace should be checked for `OVERTAKE_BEGIN from=... to=...`, `RESCUE_DEFER`, `OVERTAKE_END`, absence of queue-triggered `RESCUE`, and whether the player is actually detected in the lane being occupied.

Code commits in this branch: dynamic passing offsets `44ac2f8e2cc40e52b279110ec4236a3a3578cd06`; pass activation and traffic-aware rescue `5cece84af7626ec6c69f3879ebfcae0be8ec96c3`; projection-loss clearance fallback and emergency steering configuration `eb7bf085f1ab784458668c9f51bd117cc9e62a58`; same-lane reservation and rescue distance adjustment `b738eb3fc1ebd02dfcda0889e816b26691b391ef`; active-pass target exclusion `7784648fa92e5f236da08597799ff0cd633ac674`; first-frame source-lane preservation `dc784c4b7281729100d7bd2e5122cf742c4ee4a0`. The known-good baseline, earlier experimental branches, PR #6 and `main` remain unchanged.


Emergency full-lock refinement: for a validated urgent pass where the leader is within 8 m center-to-center, `filterSteering()` now applies a brief 80 ms full-range (`-1` or `+1`) steering pulse in the sign of the computed safe-path steering request, then returns to the path-following controller. The pulse is not applied if the steering request is effectively zero. The normal emergency steering gain/rate and 5 m/s lateral transition remain active after the pulse. This is the explicit bumper-distance escape response requested; it still depends on `findPassingOffset()` finding a physically clear corridor first.

Latest driver commits: bumper-distance pulse `09bb989e0207fb0613353bc6d71fb43c1a5edba9`; zero-request guard `1397fbf0ccf1ecbadff4a393a41b0ce19943026a`. These final refinements also remain untested in the game.


## 2026-11-26 straight-line stability and GDD audit pass

Working branch: routepilot/straight-line-stability-audit-2026-11-26, based on routepilot/ideal-controller-foundation-2026-11-26. This is a separate branch; main and the previous working branch are untouched.

Implemented:
- Removed duplicate curvature feed-forward from pure-pursuit steering.
- Added temporal continuity cost to the racing-line optimizer and fail-closed handling when all candidate offsets are blocked.
- Removed emergency full-lock pulses and emergency steering-gain multiplication.
- Increased speed-scaled preview to 85 m and synchronized the plan's origin with actual route progress; replan interval scales with speed.
- Made plan sampling beyond the actual horizon return nil, allowing the speed planner and path follower to fall back to route geometry instead of targeting the final stale plan point.
- Replaced continuous 0.30 m passing-offset search with discrete logical lane slots.
- Made lane-transition distance speed- and lateral-acceleration-dependent; infeasible passes are rejected.
- Corrected current path-offset telemetry and activated the previously unused settled-state steering deadband.
- Removed unused stability calculation and unused racing-line helper.

Open GDD gaps are recorded in ENGINEERING_AUDIT.md: default/inferred road bounds, the not-yet-time-optimal path/speed planner, distributed traffic arbitration, immediate full braking on projection loss, and unbenchmarked multi-car performance.

Validation is static only. GitHub files were fetched back after the edits; no Lua compiler and no Assetto Corsa/CSP runtime test were available. Do not treat this branch as proven stable until the straight-line and subsequent traffic tests confirm it.


## 2026-12-05 — Drift 0.30: predictive corner entry and sustained slide

Working branch: `Drift-0.30`, created directly from `Drift-0.29` at base commit `d397fc41837fdf39302ac98d5ad2bbd33c0dbe9e`. App version is 0.9.6. The original `Drift-0.29` branch is unchanged.

Implemented in `drift_controller.lua` only; the normal Driver controller, route recording/loading, saved boundaries, AI adoption/spawn, UI, and recovery entry point were not rewritten:
- Added a forward curvature speed planner with a speed-squared braking horizon (120–1,100 m), sampling distance scaled to speed, and a backward braking-distance envelope. This specifically removes the old drift-mode behaviour that held full throttle and zero brake regardless of an upcoming corner.
- The planner uses recorded corridor width and the current full-body envelope at future route samples. Narrower corridors lower the permitted speed; a nonzero 8 m/s rolling floor avoids commanding a stationary stop. Brake is progressive and capped at 0.78; throttle remains available with a 0.28 floor during planned deceleration. Handbrake remains unused.
- Drift angle is now selected from signed route curvature in bends (0.52 rad target) and held at 0.34 rad on straights. Direction changes are rate-limited through the existing slide-rate/yaw controller; the automatic side-to-side transition is restricted to straight sections rather than fighting the direction of a corner.
- Reduced baseline rear grip decrease from 0.30 to 0.16. During RECOVER, rear grip decrease is restored to 0.0; normal mode release also restores it. Failure of optional grip/assist setup no longer applies 0.25 brake and returns before steering/throttle control, so a missing optional setter cannot immobilise the car.
- Added target speed and brake to the existing per-car drift telemetry.

SDK verification against `main/lua-sdk/ac_apps/README.md` and `main/lua-sdk/ac_apps/lib.lua`: `ac.overrideCarControls(carIndex)`, `physics.setAssists(assists, targetCarIndex)`, `physics.setGripDecrease(carIndex, wheels, decrease)`, `car.localAngularVelocity`, and wheel `slipRatio`/`speedDifference` are documented. No new game API or invented function was introduced.

Validation status: source fetched back from GitHub after each code write; modified paths and required API names were checked against the SDK; no Lua/LuaJIT compiler or Assetto Corsa runtime is available in this environment. Therefore syntax/runtime behaviour and the no-wall/no-off-track requirement are NOT claimed as game-tested. In-game verification is still required on a long high-speed straight into a hairpin, a long-radius bend, an S-section, and a narrow corridor. Check `DRIFT_CAR targetSpeed=... brake=...`, speed reduction before the bend, nonzero rear wheelspin, signed slip target, and `edge`/bounds values. Do not treat static checks as proof of perfect drift.


## 2026-12-05 — Drift 0.31: centreline, steering authority and predictive braking

Working branch: `Drift-0.31`, reset directly to the exact `Drift-0.30` source commit before implementation. App version: `0.9.14`.

Source audit of Drift 0.30 found three direct causes behind the reported behaviour:

- The lateral target was the midpoint of the saved road corridor plus an inside bias, not the recorded AI line. This allowed the car to settle beside the yellow line even while it remained inside the road bounds.
- Steering was capped at `±0.82`, the requested steering slew was capped at `3.2/s`, and the path-heading correction itself was capped at `±0.62`. That combination could leave the car making only a small steering correction when the line required a stronger turn.
- The corner preview calculated a target speed, but the control path initialized `brake = 0` and never converted overspeed into a brake command. The displayed target speed therefore did not make the car slow down before a bend.

Implemented in Drift 0.31:

- The path target is now exactly lateral offset `0.0` from the saved AI line. Recorded boundaries remain hard footprint limits; they no longer become an alternate target lane or an inside-line bias.
- Path correction uses predicted lateral displacement and lateral velocity. Steering can use the full normalized `-1..+1` range, with a faster response and stronger yaw feedback, while retaining the countersteer term required to sustain rear-axle slip.
- Replaced the severe-hairpin-only speed estimate with a forward 220 m curvature/corridor speed envelope. Each future sample contributes a speed limit and a braking-distance constraint, so the car starts slowing before the corner. The planner uses a 5.2 m/s² lateral-acceleration target and 6.5 m/s² planning deceleration; the control command now actually applies progressive service braking when above the envelope.
- Throttle remains powered during approach braking with a 0.72 minimum command; the single handbrake pulse is restricted to sustained severe hairpins and no longer cuts the throttle command. Rear-grip feedback remains active and is not reset to suppress wheelspin during ordinary path correction.
- Added the limiting curvature and distance to the existing `DRIFT_CAR` telemetry, so the next trace can show which future bend is constraining speed.

SDK check: `ac.overrideCarControls()` and its normalized `steer=-1..1`, `gas`, `brake`, and `handbrake` fields are documented in `main/lua-sdk/ac_apps/lib.lua`; the existing CSP `physics.setGripDecrease()` call is also documented. No new runtime API was introduced.

Validation: changes were fetched back from GitHub and checked for expected source blocks and balanced Lua block/delimiter structure. No Lua/LuaJIT compiler or Assetto Corsa runtime is available in this environment. This is source-level validation only; wall clearance, exact corner-entry speed, full-lock steering response, and sustained wheelspin still require the next in-game trace.


## 2026-12-05 — Drift 0.31 centreline and delayed off-route recovery correction

Follow-up source audit found that the previous centreline change was not sufficient: the lateral correction used a 12–34 m lookahead and a low-gain heading correction, allowing the car to hold a parallel path beside the recorded yellow AI line. The target was also clamped to the footprint-safe corridor, which could itself move the target away from the line.

Corrected on Drift-0.31:
- The lateral target is now exactly 0.0 m from the recorded AI line, without corridor-midpoint substitution or target clamping.
- Cross-track correction now uses a shorter 8–18 m lookahead, explicit lateral-velocity damping, stronger proportional correction and increased path-steering authority. Drift angle and rear-wheelspin controls remain active.
- Removed the immediate off-route control cut and 0.20 s recovery/teleport path. The car keeps receiving steering and throttle commands while outside the route corridor, continues targeting the recorded line, and only requests forward recovery after 10 continuous seconds off-route. If recovery cannot be completed, driving continues and the attempt is retried after one second.

Validation is source-level only. Confirmed the old immediate-recovery branch is absent, exact zero lateral target and 10 s timeout are present, app/manifest versions match at 0.9.15, and the edited Lua structure is balanced. No Assetto Corsa runtime test was possible; actual centreline convergence and recovery behaviour still require an in-game trace.


## 2026-12-05 — Screenshot-confirmed AI-line tracking correction

The supplied overhead screenshot shows the car displaced to the left of the yellow AI route line in a bend. Source inspection confirms the yellow line is rendered from state.nodes and the same state.nodes are passed to Drift.build; this is not a separate drift route. The previous cross-track controller declared a path lookahead but did not use it in the correction equation, and path correction was simply added to yaw/countersteer terms that could cancel it.

Updated Drift-0.31:
- Replaced the weak speed-normalized cross-track angle with a pure-pursuit-style correction whose geometry explicitly uses pathLookAhead and predicted lateral displacement.
- Added pathAuthority from lateral error. As the car moves away from the AI line, countersteer and yaw stabilization are progressively deprioritized and the line-return command becomes dominant. Near the line, normal drift stabilization retains authority.
- Added pathAuth to DRIFT_CAR telemetry to show when line recovery is taking control.
- No separate path, lane offset, or corridor-centre target was introduced; the target remains the exact saved yellow line.

Static source checks only; in-game confirmation is still required. Test logs should show lateral converging toward 0 and pathAuth rising when the car departs from the line.

## 2026-12-29 — RevDaemon 0.402: conservative Drift safety controller

Working branch: `0.402`, created from `0.401`. App/manifest version: `0.9.22`.

Implemented in `Modes/Drift/drift_controller.lua`:
- Reduced the commanded drift angle, rear-grip reduction and lateral-acceleration target to lower the chance of a slide exceeding the recorded corridor.
- Added a longer predicted lateral-motion horizon and an additional vehicle-footprint reserve against the saved left/right boundaries.
- When the predicted path approaches a boundary, the controller exits the show-drift target, suppresses handbrake initiation, applies stronger inward path correction and progressively removes throttle/applies service braking.
- A confirmed footprint breach or large route departure requests the existing forward-clear respawn immediately, instead of continuing to drive outside the corridor for ten seconds. If no clear recovery point is available, the controller brakes rather than accelerating blindly.
- Cars remain in a no-pass queue while the leader is moving. A stationary obstacle can only be passed after a wait, with larger body-clearance margins and an occupancy check that also considers nearby cars whose route projection is unreliable. Following distance and closing-speed response were increased.
- No undocumented API was introduced. The implementation uses the app SDK’s documented `ac.overrideCarControls()`, normalized steering input, `physics.setAICarPosition()`, `physics.setGripDecrease()`, and `physics.preventAIFromRetiring()`.

SDK notes: `lua-sdk/readme.txt` identifies this as the CSP LuaJIT SDK and warns that FFI/API calls can terminate a script if called in the wrong context. `lua-sdk/ac_apps/lib.lua` documents the control override semantics, AI repositioning and collision-related APIs. Drift updates remain inside the app's existing `script.update(dt)` path; no UI API was added to the physics loop.

Validation status: source fetched back from GitHub after edits; required API names and signatures checked against the app-specific SDK; source guards and version consistency checked. No Assetto Corsa/CSP runtime or physics session is available here, so this is not honestly certifiable as game-stable or as a mathematical guarantee of zero excursions/collisions. In-game telemetry and repeated testing remain necessary, especially because vehicle grip, tyres, suspension, road surface, collisions and available recovery space vary by car and track.


## 2026-12-29 — Drift convoy movement correction (0.9.23)

Working branch: `0.402`. Corrected the 0.9.22 safety controller after source review showed two ways it could immobilise a convoy:

- The boundary guard treated low static clearance after subtracting the full vehicle footprint as an emergency requiring continuous service braking. On a narrow but still valid recorded road, that could hold every car at a crawl or stop. Static clearance now suppresses the show-drift angle and limits drive torque, while service braking is reserved for an actual footprint breach or a predicted outward crossing.
- On closed routes, every car could identify another car as a forward leader after route wrap. With short gaps, the convoy could enter a circular yield deadlock. The car immediately before the largest gap is now elected as the pace setter; it does not yield to other AI cars, while it still treats the player as a physical obstacle.
- Following-speed control now matches a moving leader with a damped gap correction instead of commanding zero speed whenever spacing is temporarily below the preferred gap. A genuinely stopped obstacle is approached slowly and held only inside a short collision buffer.
- Loss of route projection no longer latches 100% brake indefinitely. The controller still attempts the existing forward-clear recovery, then uses a very low-speed reacquisition crawl if no projection is available.

The full-body boundary model, no-moving-overtake rule and static-obstacle clearance checks remain in place. SDK API usage is unchanged and remains limited to documented calls. Static source checks are not a substitute for in-game physics tests; convoy spacing, braking and recovery still require a real Assetto Corsa/CSP session.


Follow-up correction after reviewing the boundary fallback path: a failed forward-clear teleport must not leave an already displaced car under a permanent full-brake command. The controller still requests recovery immediately on a confirmed footprint breach or large route departure, but if recovery is unavailable it now keeps the drift angle neutral, limits drive torque and steers toward the recorded line. Service braking is applied only when the predicted lateral motion is about to cross the boundary. This preserves a controlled rejoin attempt instead of freezing the AI outside the route.

The Drift no-progress watchdog now also recognises a genuine stall while boundary protection has reduced throttle below the normal driving threshold. It still defers recovery when another vehicle is close enough to represent a deliberate traffic queue, so this does not teleport cars out of a valid follow line.


## 2026-12-29 — Drift false-teleport removal (0.9.24)

Working branch: `0.402`. Removed every automatic call from the Drift controller to the app's forward-respawn callback. The previous triggers were not proof of a car leaving the track: a missing route projection for 0.35 s, centreline distance above 4 m for 10 s, a predicted/current boundary condition, or low speed with throttle for 10 s. A wide drift, temporary projection ambiguity, collision, or a valid convoy queue could satisfy these conditions and cause an unexpected teleport.

Drift now keeps the vehicle at its physical world position and handles boundary departure through its existing steering, drift-angle cancellation and speed control. Projection-loss and no-progress states no longer respawn cars. The app-level rescue watchdog remains available to the normal Race/Driver mode; it is not called while Drift owns the controls. Initial AI spawn positioning is unchanged.

Static source validation: no call to `recover(...)` remains in `drift_controller.lua`; the remaining recovery callback parameter is retained for call compatibility but unused. This change intentionally prioritizes eliminating unexplained mid-session teleports. It does not claim that a car can never leave the track; actual boundary recovery must be verified in Assetto Corsa/CSP.


## 2026-12-29 — Drift confirmed-stall recovery (0.9.25)

Working branch: `0.402`. Restored the existing forward-only recovery callback in Drift Mode, but restricted it to a confirmed physical standstill. A car must have a valid route projection, remain below 0.50 m/s, move no more than 0.35 m across repeated two-second samples, and satisfy that condition for at least ten accumulated seconds. A vehicle within 20 m ahead suppresses the timer so convoy followers wait instead of teleporting. Projection loss, centreline distance, boundary warnings, ordinary drifting, and temporary low speed do not trigger recovery. Successful recovery uses the existing safe-forward-point scan and re-anchors Drift progress; failed scans are retried after a short cooldown. Initial spawn placement and normal Race recovery are unchanged.

Static source checks are required; actual recovery timing and convoy behavior still require in-game Assetto Corsa/CSP testing.


## 2026-12-29 — Adaptive vehicle-dynamics Drift controller (0.9.26)

- Drift now consumes the existing CSP/AGA-style per-car axle-velocity and tyre-state measurements from `Modes.Race.vehicle_dynamics`: front/rear axle velocity direction, load-weighted front/rear tyre slip and normalized slip, wheelbase, and steering-lock metadata.
- Steering now has an explicit per-car drift-demand term, rear-axle countersteer feedback, yaw-rate correction, steering-lock/wheelbase normalization, and front-tyre saturation limiting. The measured rear-axle velocity replaces CG-only slip as the primary countersteer reference when physics data is available.
- Driven-wheelspin feedback now follows drivetrain layout (FWD, RWD, AWD), rather than always reading the rear wheels.
- FWD corner initiation has a separate short rear-handbrake pulse, limited to 8–32 m/s, a clear vehicle-footprint corridor, and an unestablished target slip angle; RWD/AWD retain power-over initiation. Rear grip reduction starts from a drivetrain-specific baseline and adapts to measured rear-tyre normalized slip when available; the wheelspin-based fallback remains for cars without valid physics measurements.
- Existing route footprint/boundary protection, speed planning, convoy following, no-moving-car-overtake rule, and confirmed-stall recovery are retained.
- Validation is source-level only. SDK fields and API contracts were checked against `lua-sdk/ac_apps/lib.lua`; no Assetto Corsa/CSP runtime is available here, so no in-game stability or all-car compatibility is claimed until tested with several drivetrain layouts and tyre types.


## 2026-12-29 — Drift route-steering correction (0.9.27)

Working branch: `0.402`. Corrected the steering command after reviewing the complete Drift path-following calculation against the Race controller. Drift already calculated a desired body heading from the recorded route, lateral recovery and target slide angle, but the final steering command ignored that heading error and instead combined independent rear-axle countersteer and drift-demand terms. Those terms could cancel the route objective, allowing cars to turn or slide without tracking the recorded line.

The final steering command now uses pure-pursuit curvature from the desired body-heading error, with the existing yaw-rate feedback, per-car steering-lock/wheelbase normalization and front-tyre saturation protection. Rear-axle measurements remain available for slip-state feedback; they no longer override the route-following steering objective. Speed planning, footprint limits, convoy handling, drivetrain-aware wheelspin and confirmed-stall recovery are unchanged.

SDK/API review: steering continues to use the documented `ac.overrideCarControls()` normalized steering/gas/brake interface. The pure-pursuit calculation follows the same geometry used by the app's Race controller. No new SDK calls or physics-loop/UI interactions were introduced.

Validation is source-level only. The updated file was fetched back from GitHub and checked for balanced Lua blocks, delimiters, and the expected steering path. No Assetto Corsa/CSP runtime is available in this environment, so actual movement along the recorded line and stability still require an in-game run; this version is not represented as game-tested.


## 2026-12-29 — Drift powertrain, calm corner control and shared Race recovery (0.9.30)

Working branch: `0.402`. Reworked the Drift controller after auditing the full route, tyre, control and recovery paths against the Race driver and the current CSP SDK.

- Removed timer-driven left/right drift transitions on straights. Drift angle is now requested for a detected sustained corner, begins closer to corner entry, and fades with available footprint clearance instead of being cancelled by a broad centreline-distance threshold.
- Corrected the service-brake policy: the former low lateral-acceleration limit and 0.8 m/s speed threshold could keep cars braking through ordinary corners; throttle was also deliberately held above 0.72 while service braking. The planner now uses a more appropriate drift lateral-acceleration envelope, requires a meaningful overspeed before braking, caps ordinary planner braking, and never deliberately holds throttle against the service brake. Emergency close-gap braking remains authoritative.
- Smoothed convoy following with a speed-dependent physical gap and proportional speed matching. Moving cars are still never passed; a stopped obstacle can only be bypassed when the existing full-body clearance test finds a free corridor.
- Added per-car RPM feedback using documented `ac.StateCar.rpm` and `rpmLimiter` values, plus hysteretic requested-gear changes through documented `ac.CarControlsInput.requestedGearIndex`. Driven-wheelspin targets vary by FWD/RWD/AWD layout; rear-axle grip feedback remains per-car.
- Restored the Race-mode recovery watchdog for Drift. Drift now supplies its own route segment/parameter, actual recorded-boundary breach timer and convoy-wait state; Race's forward-only safe-point teleport is reused for confirmed rollover, sustained boundary departure or sustained throttle-without-progress. Successful rescue re-seeds Drift progress on the destination segment.
- Existing no-moving-overtake behavior, physical traffic checks, full vehicle-footprint boundaries, forward-only recovery scan and per-car controller isolation are retained.

SDK verification: checked `ac.StateCar` RPM/gear/physics fields, `ac.CarControlsInput` pedal and requested-gear semantics, `physics.setGripDecrease`, `physics.setAssists`, `physics.setAICarPosition`, and `physics.preventAIFromRetiring` against `lua-sdk/ac_apps/lib.lua` on `main`. Source validation still cannot replace an Assetto Corsa/CSP run; no in-game stability or multi-car compatibility is claimed until tested with FWD, RWD and AWD vehicles.


## 2026-12-29 — Drift brake arbitration and two-way tyre feedback (0.9.31)

Follow-up source audit of 0.9.30 found two remaining inconsistencies: boundary recovery had its own throttle branch that could leave throttle active while the speed planner requested service braking, and rear-grip feedback was prevented from restoring grip above the per-car baseline when measured tyre slip became excessive. Both are corrected. Brake/throttle arbitration now uses one rule in every state; rear-grip feedback can move in both directions around the drivetrain-specific baseline, and the fallback wheelspin target uses the actual FWD/RWD/AWD profile rather than a single global value.


## 2026-12-29 — Isolate recovery timers on mode changes (0.9.32)

Clear the shared Race/Drift rescue-watchdog timers when Drift starts or stops. This prevents a partial rollover, off-track or no-progress timer accumulated in the previous mode from carrying across the mode switch and causing an immediate false recovery in the new mode.


## 2026-12-29 — Sustained drivetrain-aware Drift control (0.9.33)

Working branch: `0.402`. Corrected the Drift control path after the reported absence of sustained wheelspin and repeated service-brake behaviour.

- Increased the per-drivetrain rear-grip reduction baseline and the adaptive range so the rear axle can actually reach the tyre-slip region needed to initiate and sustain a slide. A failed optional TC-assist setter no longer rolls back a successful rear-grip setup.
- Raised and differentiated driven-wheelspin targets for FWD, RWD and AWD. The wheelspin estimator now preserves a strong signal from one spinning driven tyre instead of averaging it away across all driven wheels.
- Restored a short, controlled power-over torque pulse for RWD/AWD corner initiation; FWD retains its separate limited handbrake rotation pulse.
- The controller now measures drift angle from the car-body direction against the actual centre-of-mass velocity. Rear-axle velocity remains a separate physical measurement and is not substituted for vehicle sideslip.
- Added a direct throttle response to missing drift angle, stronger wheelspin feedback, wider RPM hysteresis and slower gear changes to avoid unnecessary shift hunting.
- Reduced ordinary planner braking and raised the lateral-acceleration speed envelope; collision-gap and imminent-boundary braking remain authoritative. Mild sustained slip is retained on straights without timer-driven left/right direction changes.
- Preserved the shared Race recovery watchdog, forward-only safe-point scan, Drift route re-seeding, mode-switch timer reset, convoy waiting and full-footprint boundary protection. Race controller files and Race-mode control path were not changed.

SDK review: verified the CSP definitions for `ac.StateCar` RPM/gear/traction type, `ac.StateWheel` slip ratio and speed difference, `ac.CarControlsInput`, `physics.setGripDecrease` (0 = normal grip, 1 = no grip), `physics.setAssists`, and `physics.setAICarPosition` in `lua-sdk/ac_apps/lib.lua`.

Validation is source-level only. The modified files were fetched back from GitHub and checked for expected control paths and structural consistency. This environment has no Assetto Corsa/CSP physics session, so actual sustained wheelspin, RPM stability, collision avoidance and recovery must still be confirmed in-game; this version is not represented as game-tested.


## 2026-12-29 — Closed-loop slip and wheelspin control (0.9.34)

Working branch: `0.402`. Corrected the previous 0.9.33 limitation: the controller had requested a drift angle and adjusted throttle, but did not feed measured sideslip directly into yaw control, and valid vehicle-dynamics data could bypass the driven-wheelspin signal in the RWD/AWD rear-grip loop.

- Added signed slip-angle error feedback to the yaw-rate target. The controller now requests yaw when actual body-to-velocity slip is below the target and counter-yaw when measured slip exceeds it; route curvature and scheduled transition rate remain feed-forward terms.
- Replaced the weak throttle offset with a stronger proportional driven-wheelspin controller. Torque is restored when measured driven-wheelspin falls below the per-drivetrain target and progressively unloaded when wheelspin exceeds it.
- RWD/AWD rear-grip adaptation now combines actual driven-wheelspin error with load-weighted rear tyre normalized slip, rather than ignoring wheelspin whenever dynamics measurements are available. FWD continues to use rear tyre saturation for its passive rotation axle while measuring drive slip at the front wheels.
- The previous speed, boundary, traffic and Race recovery safeguards remain in place.

SDK basis: `ac.StateWheel.slipRatio`, `speedDifference`, `ndSlip`, wheel indices and traction type were checked in `lua-sdk/ac_apps/lib.lua`. These values are now used as feedback signals rather than treating throttle position as proof of wheelspin.

Validation is source-level only. No Assetto Corsa/CSP runtime is available here, so the control-loop sign, achievable wheelspin range, RPM stability and multi-car behaviour still require in-game telemetry before this can be called stable.


## 2026-12-29 — Driven-axle wheelspin initiation (0.9.35)

Working branch: `0.402`. Corrected a drivetrain-specific omission in 0.9.34: the physical grip reduction was applied only to the rear axle, so FWD drive wheels retained full grip and AWD front drive wheels were not actively included in wheelspin initiation.

- FWD: apply and regulate grip reduction on the front driven axle, while retaining separate rear-axle rotation assistance.
- AWD: apply and regulate grip reduction on both front and rear axles.
- RWD: retain rear driven-axle reduction and feedback.
- Driven-axle grip reduction now has a stronger adaptive range (up to 0.88) and responds directly to measured driven-wheelspin deficit. Rear drift grip remains separately adapted.
- On mode exit, the added front-axle override is restored to normal grip.

This is a physical wheel-grip intervention, not just a throttle increase. SDK wheel masks and `physics.setGripDecrease` semantics were checked: 0 is normal grip, 1 removes all tyre grip. Source-level checks only; in-game wheelspin and vehicle stability still require runtime telemetry.


## 2026-12-29 — RWD rear-wheelspin initiation (0.9.36)

Working branch: `0.402`. Scope is specifically RWD drift cars; no FWD/AWD behaviour is changed by the RWD initiation controls.

- RWD cars now start with a stronger rear-axle grip reduction and an additional AI tyre-grip multiplier on the rear wheels. The multiplier is restored to 1.0 when Drift mode releases the car.
- Rear-wheelspin measurement now also checks absolute tyre slip, contact-patch speed difference and wheel circumferential speed (`angularSpeed × tyreLoadedRadius`) against vehicle speed. This avoids missing wheelspin when the SDK slip signal has the opposite sign or the ratio signal is weak.
- The rear-grip feedback target for RWD is raised only as far as the defined cap when wheelspin is absent; measured excessive wheelspin feeds grip back in. The throttle is no longer treated as evidence that wheelspin exists.
- FWD/AWD front-axle additions from 0.9.35 remain isolated to those drivetrain types; this change does not add front-axle intervention to RWD.

SDK checked: `physics.setGripDecrease`, `physics.setTyresAIMultiplier`, `ac.Wheel.Rear`, and wheel `angularSpeed`, `tyreLoadedRadius`, `slipRatio`, `speedDifference` fields.

Source-level validation only; actual RWD wheelspin, angle control and stability still require an in-game run.


## 2026-12-29 — Persistent Armageddon portrait identities (0.9.41)

Working branch: `0.404`. Armageddon career now has a prepared reserve of 100 male and 100 female names. The original first 20 career IDs and their saved statistics remain in place. Each discovered portrait filename receives a gender-matched career identity once; its driver ID is stored through CSP storage under a filename-derived key and reused on later launches. Newly discovered portrait files are assigned unused names without changing existing portrait/name assignments. The active AI grid uses the portrait-backed identities first; if more AI cars are present than portraits, the remaining cars receive randomly selected unused names from the reserve. Each portrait-backed driver now resolves to that exact portrait in dialogue rather than cycling through unrelated portraits of the same gender. Drivers without a portrait show their name in the dialogue portrait area. Portrait scanning and roster configuration run before career grid assignment, both on initial start and round restart.

Validation: source-level checks only. The name pools contain exactly 100 male and 100 female names, and the original 20 career IDs are retained to preserve their stored statistics. No Assetto Corsa/CSP runtime test has been performed; persistence behaviour and live grid/dialogue presentation still require an in-game check.

## 2026-12-29 — Compact Armageddon career roster (0.9.43)

Working branch: `0.404`. Replaced the oversized 200-driver AI reserve with exactly 40 named AI identities: 20 male and 20 female. The names are interleaved in the roster so the initial rating ladder is not divided by gender. The player remains a separate 41st career entry. Portrait-to-driver allocation continues to use the explicit gender table and persistent filename-to-driver mapping. Existing career data for IDs above 41 is no longer part of the active championship.

Validation: source-level checks confirm 20 male names, 20 female names, 41 total entries including Player, and no duplicate full names. No Assetto Corsa/CSP runtime test has been performed.

## 2026-12-29 — 20-opponent Armageddon roster (0.9.44)

Working branch: `0.404`. The active Armageddon championship now contains exactly 20 AI opponents plus the player (21 career entries total), not 40 AI opponents. The 40 unique names (20 male and 20 female) are retained as a reserve pool; the first 20 identities populate the active roster, and portrait assignment remains filename-based, persistent, and gender-matched. Career standings, ranking, and round selection now operate on the 20-opponent championship limit.

Validation: source-level checks confirm 20 active AI identities, 40 unique reserved names (20 male and 20 female), and 21 active career entries including the player. No Assetto Corsa/CSP runtime test has been performed.
