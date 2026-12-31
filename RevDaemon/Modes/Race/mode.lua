local ok,controller=pcall(require,"Modes.Race.driver")
local valid=ok and type(controller)=="table"
local loadError=not valid and (ok and "controller module must return a table" or tostring(controller)) or nil
return {id="Race",name="Race",label="RACE",banner="banner.jpg",order=10,builtin=true,
  controller=valid and controller or nil,loadError=loadError}
