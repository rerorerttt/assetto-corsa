local ModeManager = {}
local function appRoot()
  if not ac or not ac.getFolder or not ac.FolderID then return nil end
  if ac.FolderID.ScriptOrigin then
    local ok,path=pcall(ac.getFolder,ac.FolderID.ScriptOrigin)
    if ok and type(path)=="string" and path~="" then return path end
  end
  if ac.FolderID.ACApps then
    local ok,path=pcall(ac.getFolder,ac.FolderID.ACApps)
    if ok and type(path)=="string" and path~="" then return path.."/lua/RoutePilot" end
  end
  return nil
end
local function listFolders(path)
  if not io or type(io.popen)~="function" then return nil,"io.popen is unavailable" end
  local windowsPath=tostring(path):gsub("/","\\")
  if windowsPath:sub(-1)=="\\" then windowsPath=windowsPath:sub(1,-2) end
  local command='for /d %D in ("'..windowsPath..'\\*") do @echo %~nxD'
  local ok,pipe=pcall(io.popen,command,"r")
  if not ok or not pipe then return nil,tostring(pipe or "directory scan failed") end
  local folders={}
  local readOK,readError=pcall(function()
    for name in pipe:lines() do
      local lowered=type(name)=="string" and name:lower() or ""
      if type(name)=="string" and name~="" and name~="." and name~=".." and
          lowered~="file not found" and lowered~="файл не найден" and
          not name:find("/",1,true) and not name:find("\\",1,true) and not name:find("[%c]") then folders[#folders+1]=name end
    end
  end)
  pcall(function() pipe:close() end)
  if not readOK then return nil,tostring(readError) end
  table.sort(folders,function(a,b) return a:lower()<b:lower() end)
  return folders
end
local function fallbackFolders(category)
  if category=="Modes" then return {"Race","Drift","Armageddon"} end
  return {}
end
function ModeManager.discover(category)
  category=category=="Tests" and "Tests" or "Modes"
  local root=appRoot()
  if not root then return {},"ScriptOrigin path is unavailable" end
  local categoryPath=root.."/"..category
  local folders,scanError=listFolders(categoryPath)
  if not folders then folders=fallbackFolders(category) end
  local modules={}
  for i=1,#folders do
    local folder=folders[i]
    local path=categoryPath.."/"..folder
    local descriptor,loadError=nil,nil
    local chunk,chunkError=loadfile(path.."/mode.lua")
    if chunk then
      local ok,value=pcall(chunk)
      if ok and type(value)=="table" then descriptor=value
      else loadError=ok and "mode.lua must return a table" or tostring(value) end
    else loadError=tostring(chunkError or "mode.lua is missing") end
    descriptor=descriptor or {}
    if not descriptor.banner and io and io.open then
      local okBanner,bannerFile=pcall(io.open,path.."/banner.jpg","rb")
      if okBanner and bannerFile then
        descriptor.banner="banner.jpg"
        pcall(function() bannerFile:close() end)
      end
    end
    descriptor.id=folder
    descriptor.name=tostring(descriptor.name or folder)
    descriptor.label=tostring(descriptor.label or string.upper(descriptor.name))
    descriptor.folder=folder
    descriptor.path=path
    descriptor.bannerPath=descriptor.banner and (category.."/"..folder.."/"..tostring(descriptor.banner)) or nil
    descriptor.loadError=descriptor.loadError or loadError
    local lifecycle=type(descriptor.controller)=="table" and
      type(descriptor.controller.start)=="function" and
      type(descriptor.controller.update)=="function" and
      type(descriptor.controller.stop)=="function"
    local supported=category=="Tests" and type(descriptor.run)=="function" or
      category=="Modes" and (descriptor.builtin==true or lifecycle)
    descriptor.enabled=descriptor.enabled~=false and supported
    if descriptor.loadError then descriptor.enabled=false end
    descriptor.aspect=tonumber(descriptor.aspect) or (868/375)
    modules[#modules+1]=descriptor
  end
  table.sort(modules,function(a,b)
    local ao,bo=tonumber(a.order) or 1000,tonumber(b.order) or 1000
    if ao~=bo then return ao<bo end
    return a.name:lower()<b.name:lower()
  end)
  return modules,scanError
end
function ModeManager.find(modules,id)
  for i=1,#(modules or {}) do if modules[i].id==id then return modules[i] end end
  return nil
end
return ModeManager
