-- RoutePilot CSP entrypoint.
-- package.add() registers subdirectories relative to this unchanged app folder.
local moduleDirectories = {
  "app", "core", "modes/race", "modes/drift", "modes/armageddon"
}
for i = 1, #moduleDirectories do
  local ok, err = pcall(package.add, moduleDirectories[i])
  if not ok then
    error("RoutePilot: failed to register module directory '" ..
      moduleDirectories[i] .. "': " .. tostring(err))
  end
end
local ok, Application = pcall(require, "application")
if not ok then error("RoutePilot: failed to load app/application.lua: " .. tostring(Application)) end
if type(Application) ~= "table" or type(Application.update) ~= "function" or
    type(Application.windowMain) ~= "function" or type(Application.shutdown) ~= "function" then
  error("RoutePilot: application module returned an invalid interface")
end
-- CSP binds script.update on first invocation; keep this host callback stable.
script.update = function(dt) Application.update(dt) end
windowMain = function(dt) Application.windowMain(dt) end
if ac.onRelease then ac.onRelease(function() Application.shutdown() end) end
