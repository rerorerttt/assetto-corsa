-- RoutePilot/mode_manager.lua
-- Dependency-free mode registry and exclusive lifecycle dispatcher.
-- Each mode provides start/update/stop; only the selected adapter is updated.
local ModeManager = {}
local adapters = {}
local activeMode = nil

function ModeManager.register(modeID, adapter)
  if type(modeID) ~= "string" or modeID == "" then
    return false, "MODE_ID_INVALID"
  end
  if type(adapter) ~= "table" or type(adapter.update) ~= "function" then
    return false, "MODE_ADAPTER_INVALID"
  end
  -- CSP can reload the main app while keeping required Lua modules cached.
  -- Release the old active adapter before replacing its callbacks.
  if activeMode == modeID then
    local previous = adapters[modeID]
    if previous and type(previous.stop) == "function" then
      pcall(previous.stop, {}, "adapter_reloaded")
    end
    activeMode = nil
  end
  adapters[modeID] = adapter
  return true
end

function ModeManager.isRegistered(modeID)
  return adapters[modeID] ~= nil
end

function ModeManager.hasAction(modeID, actionID)
  local adapter = adapters[modeID]
  return adapter ~= nil and type(adapter.actions) == "table" and
    type(adapter.actions[actionID]) == "function"
end

function ModeManager.invoke(modeID, actionID, ...)
  local adapter = adapters[modeID]
  local action = adapter and adapter.actions and adapter.actions[actionID]
  if type(action) ~= "function" then
    return false, "MODE_ACTION_UNAVAILABLE:" .. tostring(modeID) .. ":" .. tostring(actionID)
  end
  local ok, a, b, c, d, e = pcall(action, ...)
  if not ok then return false, tostring(a) end
  return true, a, b, c, d, e
end

function ModeManager.getActive()
  return activeMode
end

function ModeManager.stop(modeID, context, reason)
  local adapter = adapters[modeID]
  if not adapter then return false, "MODE_NOT_REGISTERED:" .. tostring(modeID) end
  if type(adapter.stop) == "function" then
    local ok, err = pcall(adapter.stop, context or {}, reason)
    if not ok then return false, tostring(err) end
  end
  if activeMode == modeID then activeMode = nil end
  return true
end

function ModeManager.activate(modeID, context)
  local adapter = adapters[modeID]
  if not adapter then return false, "MODE_NOT_REGISTERED:" .. tostring(modeID) end
  if activeMode == modeID then return true end
  if activeMode then
    local stopped, stopError = ModeManager.stop(activeMode, context, "mode_switch")
    if not stopped then return false, "PREVIOUS_MODE_STOP_FAILED:" .. tostring(stopError) end
  end
  if type(adapter.start) == "function" then
    local ok, accepted, reason = pcall(adapter.start, context or {})
    if not ok then return false, tostring(accepted) end
    if accepted == false then return false, tostring(reason or "MODE_START_REJECTED") end
  end
  activeMode = modeID
  return true
end

function ModeManager.allows(capability)
  local adapter = activeMode and adapters[activeMode]
  if not adapter then return false end
  return adapter[capability] == true
end

function ModeManager.prepare(modeID, context)
  local adapter = adapters[modeID]
  if not adapter then return false, "MODE_NOT_REGISTERED:" .. tostring(modeID) end
  if type(adapter.prepare) ~= "function" then return true end
  local ok, err = pcall(adapter.prepare, context or {})
  if not ok then return false, tostring(err) end
  return true
end

function ModeManager.notify(eventName, ...)
  local adapter = activeMode and adapters[activeMode]
  local callback = adapter and adapter[eventName]
  if type(callback) ~= "function" then return true end
  local ok, err = pcall(callback, ...)
  if not ok then return false, tostring(err) end
  return true
end

function ModeManager.shutdown(context, reason)
  local ok = true
  local errors = {}
  for modeID, adapter in pairs(adapters) do
    if type(adapter.stop) == "function" then
      local stopped, err = pcall(adapter.stop, context or {}, reason or "app_shutdown")
      if not stopped then
        ok = false
        errors[#errors + 1] = tostring(modeID) .. ":" .. tostring(err)
      end
    end
  end
  activeMode = nil
  return ok, table.concat(errors, ";")
end

function ModeManager.update(modeID, context)
  local activated, activationError = ModeManager.activate(modeID, context)
  if not activated then return false, activationError end
  local adapter = adapters[modeID]
  local ok, err = pcall(adapter.update, context or {})
  if not ok then return false, tostring(err) end
  return true
end

return ModeManager
