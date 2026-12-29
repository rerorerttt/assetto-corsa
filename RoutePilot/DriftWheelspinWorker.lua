-- RoutePilot/DriftWheelspinWorker.lua
-- Runs at CSP physics rate. The app publishes one target per car; only RWD
-- cars receive a non-zero target from the Drift controller.
local wheelspinData = ac.connect({
  key = ac.StructItem.key("RoutePilot.DriftWheelspin"),
  targetAngularSpeed = ac.StructItem.array(ac.StructItem.float(), 64)
})

function script.update(dt)
  for index = 0, 63 do
    local target = wheelspinData.targetAngularSpeed[index]
    if target > 0.1 then
      physics.setWheelAngularVelocity(index, ac.Wheel.Rear, target)
    end
  end
end
