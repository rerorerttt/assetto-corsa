local startKey = worker.input
local workerData = ac.connect({
  key = ac.StructItem.key('CspDebug.CarDebugWorker'),
  instanceKey = ac.StructItem.int32(),
  downforce = ac.StructItem.float(),
  activeDragLines = ac.StructItem.int32(),
  dragLines = ac.StructItem.array(ac.StructItem.struct({
    posL = ac.StructItem.vec3(),
    targetW = ac.StructItem.vec3(),
    targetKey = ac.StructItem.int32(),
    force = ac.StructItem.float()
  }), 64),
  pushTargetKey = ac.StructItem.int32(),
  pushForce = ac.StructItem.float(),
  pushPosition = ac.StructItem.vec3(),
})

local vecZero = vec3()
local vecDownforce = vec3()
local posW = vec3()
local deltaW = vec3()
local finalForceL = vec3()
local wheelCross0 = vec3()
local wheelCross1 = vec3()
local sim = ac.getSim()
local pObjectCache = {}

local function getPObj(key)
  local r = pObjectCache[key]
  if r == nil then
    local n = ac.load('.CspDebug.PObjName.%d' % -key)
    if not n or n == '' then
      r = false
    else
      r = 'AC_POBJECT_%s' % n
    end
  end
  return r
end

function script.update(dt)
  if startKey ~= workerData.instanceKey then
    worker.terminate()
  else
    if workerData.downforce ~= 0 then
      vecDownforce.y = workerData.downforce
      physics.addForce(sim.focusedCar, vecZero, true, vecDownforce, false)
    end

    if workerData.pushForce ~= 0 then
      local force = (workerData.pushPosition - sim.cameraPosition):normalize():scale(workerData.pushForce)
      if workerData.pushTargetKey >= 0 then 
        local targetCar, targetWheel = math.floor(workerData.pushTargetKey / 5), workerData.pushTargetKey % 5 - 1
        physics.addForce(targetCar, workerData.pushPosition, false, force, false, targetWheel)
      else
        local targetPObj = getPObj(workerData.pushTargetKey)
        physics.addTrackObjectForce(targetPObj, workerData.pushPosition, false, force, false)
      end
    end

    for i = 0, workerData.activeDragLines - 1 do
      local link = workerData.dragLines[i]

      local targetPObj, targetCar, targetWheel, targetTransform, targetMass = nil, nil, -1, nil, nil
      if link.targetKey >= 0 then
        targetCar, targetWheel = math.floor(link.targetKey / 5), link.targetKey % 5 - 1
        targetTransform = physics.getBodyTransform(targetCar, targetWheel)
        targetMass = ac.getCar(targetCar).mass
        physics.awakeCar(targetCar)
      else
        targetPObj = getPObj(link.targetKey)
        if targetPObj then
          targetTransform, targetMass = physics.getTrackObjectStatus(targetPObj)
        end
      end

      if targetTransform then
        targetTransform:transformPointTo(posW, link.posL)
        deltaW:set(link.targetW):sub(posW)
        local velocity = targetCar and physics.getPointVelocity(targetCar, posW, false) 
          or targetPObj and physics.getTrackObjectPointVelocity(targetPObj, posW, false)
          or vecZero
        if math.abs(velocity.x) > 100 then velocity.x = 100 * math.sign(velocity.x) end
        if math.abs(velocity.y) > 100 then velocity.y = 100 * math.sign(velocity.y) end
        if math.abs(velocity.z) > 100 then velocity.z = 100 * math.sign(velocity.z) end
        local distance = deltaW:length()
        if distance > 10 then
          -- An upper bound to stop things from being too explody
          deltaW:scale(10 / distance)
        end
        deltaW:scale(link.force):addScaled(velocity, -2 * math.sqrt(targetMass * link.force))
        if targetCar then
          physics.addForce(targetCar, posW, false, deltaW, false, targetWheel)
          if targetWheel ~= -1 then
            physics.getBodyTransform(targetCar, targetWheel, true):transformVectorTo(finalForceL, deltaW)
            wheelCross0.y, wheelCross0.z = link.posL.y, link.posL.z
            local dir = wheelCross0:cross(finalForceL, wheelCross1).x
            physics.addWheelTorque(targetCar, targetWheel, 0.1 * dir)
          end
        elseif targetPObj then
          physics.addTrackObjectForce(targetPObj, posW, false, deltaW, false)
        end
      end
    end
  end
end

