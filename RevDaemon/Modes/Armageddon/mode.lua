local ok,controller=pcall(require,"Modes.Armageddon.armageddon_controller")
local valid=ok and type(controller)=="table"
local loadError=not valid and (ok and "controller module must return a table" or tostring(controller)) or nil
return {id="Armageddon",name="Armageddon",label="ARMAGEDDON",banner="banner.jpg",order=30,builtin=true,
  controller=valid and controller or nil,loadError=loadError}
