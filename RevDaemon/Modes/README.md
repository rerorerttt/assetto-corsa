# Modes

RoutePilot scans every direct subfolder in `Modes` at startup. To create another copy of a built-in mode, copy its entire folder and give the copy any new folder name (for example, `Race2`, `Race3`, or `Race_Training`). Do not edit `mode.lua`, IDs, labels, or require paths: the folder name becomes the displayed title in uppercase, and the loader recognizes the copied built-in controller and routes the selection to that mode's existing runtime. The standard `Race` remains the default at startup.

Every folder can include its own `banner.jpg`; if absent, RoutePilot displays a plain title card. All discovered folders are listed in the Modes tab and can be browsed with the mouse wheel.

For a genuinely new controller (not a copy/alias of a built-in mode), `mode.lua` must return a table with a `controller` implementing `start(context, sim)`, `update(sim, dt, context)`, and `stop(reason, context)`. The context provides `getSim`, `getCar`, `getRoute`, `getBounds`, `isLoop`, `setStatus`, and `log`. Keep that new controller and its dependencies inside its own folder and use folder-specific require paths.
