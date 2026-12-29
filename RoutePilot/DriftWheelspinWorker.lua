-- RoutePilot/DriftWheelspinWorker.lua
-- Runs at CSP physics rate. The app publishes target rear-wheel angular speeds;
-- this worker closes the speed error using the physics-thread wheel-torque API.
local wheelspinData = ac.connect({
  key = ac.StructItem.key("RoutePilot.DriftWheelspin"),
  targetAngularSpeed = ac.StructItem.array(ac.StructItem.float(), 64)
})

local function applyWheelTarget(carIndex, wheelIndex, target)
  local current = physics.getWheelAngularSpeed(carIndex, wheelIndex)
  local direction = current < -0.5 and -1.0 or 1.0
  local error = target * direction - current
  -- addWheelTorque is applied as a per-step torque impulse in the physics
  -- worker. Limit the impulse so wheel speed converges without a sharp jump.
  local torqueImpulse = math.max(-0.45, math.min(0.45, error * 0.018))
  if math.abs(torqueImpulse) > 0.001 then
    physics.addWheelTorque(carIndex, wheelIndex, torqueImpulse)
  end
end

function script.update(dt)
  for index = 0, 63 do
    local target = wheelspinData.targetAngularSpeed[index]
    if target > 0.1 then
      applyWheelTarget(index, ac.Wheel.RearLeft, target)
      applyWheelTarget(index, ac.Wheel.RearRight, target)
    end
  end
end
