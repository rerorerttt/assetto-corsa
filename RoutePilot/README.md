# RoutePilot — low-cost unified traffic control

CSP Lua app for Assetto Corsa. RoutePilot records the player's route and physical road boundaries, then controls AI cars using its own route geometry and vehicle-aware speed planning. It does not depend on the track's native AI fast line.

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

## One driving system for solo and group traffic

Every controlled car follows the same cached, full-track racing line and its own vehicle-aware speed profile. The geometry is built once and shared across car models. Traffic does not trigger a new racing-line optimization.

A single shared traffic snapshot reuses each managed car's existing route projection, projects only unmanaged active cars, and checks relative positions and speeds. A faster car may pass a slower managed car by smoothly shifting its existing path to a side that has sufficient recorded road width and a clear merge/pass corridor. The side is selected from actual free space, not from fixed lane IDs or reservations. The offset is held until the target's rear is cleared, then fades back to the shared racing line.

When neither side is safe, the same controller limits speed using physical vehicle gaps, relative closing speed, reaction distance and estimated braking capability. Oncoming traffic is treated as a closing hazard, not as a same-direction leader.

## Performance design

- No per-frame dynamic-programming trajectory search.
- No per-car obstacle grid, candidate trajectory matrix, or repeated path rebuild.
- One conservative full-track geometry plan is shared by all car models on the route.
- Managed cars reuse the route projection already calculated by their driver update.
- Traffic work is a bounded snapshot plus pairwise checks; expensive geometry is sampled only when evaluating a possible pass.
- Per-car speed profiles, grip estimates, braking estimates and wheel-slip control remain independent.

## Diagnostics

The existing race trace records route progress, target speed, throttle/brake, wheel slip, path mode and traffic state. Traffic actions include `OPEN`, `FOLLOW`, `PASS_PREPARE`, and `PASSING`. A car that cannot safely pass must show a following-speed limit rather than silently steering into an occupied corridor.

## Verification status

This branch removes the per-frame obstacle trajectory optimizer that caused the previous experimental build to consume excessive frame time. Source inspection confirms that the only remaining `RacingLine.plan()` call is the one-time shared road-line build; traffic preparation itself does not call it. Lua block/delimiter checks pass. No Lua compiler or Assetto Corsa/CSP runtime session is available here, so actual FPS, collision avoidance, and passing behavior are not claimed as game-tested.
