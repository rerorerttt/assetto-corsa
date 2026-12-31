local ok,controller=pcall(require,"Modes.Drift.drift_controller")
local valid=ok and type(controller)=="table"
local loadError=not valid and (ok and "controller module must return a table" or tostring(controller)) or nil
return {id="Drift",name="Drift",label="DRIFT",banner="banner.jpg",order=20,builtin=true,
  controller=valid and controller or nil,loadError=loadError}
