-- One authoritative active-mode enum, owned by the App layer only.
local ModeRuntime = {}
local allowed = { Race = true, Drift = true, Armageddon = true }
function ModeRuntime.new(initialMode)
  local active = allowed[initialMode] and initialMode or "Race"
  local instance = {}
  function instance:isActive(mode) return active == mode end
  function instance:getActive() return active end
  function instance:setActive(mode)
    if not allowed[mode] then error("Unsupported RoutePilot mode: " .. tostring(mode)) end
    local previous = active
    active = mode
    return previous
  end
  return instance
end
return ModeRuntime
