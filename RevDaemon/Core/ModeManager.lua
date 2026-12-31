local ModeManager = {}
local function appRoot()
  if not ac or not ac.getFolder or not ac.FolderID then return nil end
  if ac.FolderID.ScriptOrigin then
    local ok,path=pcall(ac.getFolder,ac.FolderID.ScriptOrigin)
    if ok and type(path)=="string" and path~="" then return path end
  end
  if ac.FolderID.ACApps then
    local ok,path=pcall(ac.getFolder,ac.FolderID.ACApps)
    if ok and type(path)=="string" and path~="" then return path.."/lua/RevDaemon" end
  end
  return nil
end
local function listFolders(path)
  if not io or type(io.scanDir)~="function" then return nil,"io.scanDir is unavailable" end
  if not ac or not ac.getFolder or not ac.FolderID or not ac.FolderID.Root then
    return nil,"AC root folder is unavailable"
  end
  local root=ac.getFolder(ac.FolderID.Root)
  if type(root)~="string" or root=="" then return nil,"AC root folder is unavailable" end
  root=root:gsub("[/\\]+$","")
  local prefix=root.."/"
  if path:sub(1,#prefix):lower()~=prefix:lower() then
    prefix=root.."\\"
    if path:sub(1,#prefix):lower()~=prefix:lower() then return nil,"mode folder is outside AC root" end
  end
  local relative=path:sub(#prefix+1)
  local folders={}
  local ok,scanError=pcall(function()
    io.scanDir(relative,"*",function(name,attributes)
      if type(name)=="string" and attributes and attributes.isDirectory and
          name~="" and name~="." and name~=".." and
          not name:find("/",1,true) and not name:find("\\",1,true) and
          not name:find("[%c]") then folders[#folders+1]=name end
    end)
  end)
  if not ok then return nil,tostring(scanError) end
  table.sort(folders,function(a,b) return a:lower()<b:lower() end)
  return folders
end
local function fallbackFolders(category)
  if category=="Modes" then return {"Race","Drift","Armageddon"} end
  return {}
end
function ModeManager.discover(category)
  category="Modes"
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
    -- A copied built-in mode folder is a zero-edit alias of the original
    -- controller. Compare controller identity, not the folder or descriptor ID:
    -- users can copy Race to Race2/Race3/... without editing mode.lua.
    if type(descriptor.controller)=="table" then
      local sources={
        {id="Race",module="Modes.Race.driver"},
        {id="Drift",module="Modes.Drift.drift_controller"},
        {id="Armageddon",module="Modes.Armageddon.armageddon_controller"},
      }
      for sourceIndex=1,#sources do
        local source=sources[sourceIndex]
        local sourceOK,sourceController=pcall(require,source.module)
        if sourceOK and sourceController==descriptor.controller then
          if folder~=source.id then descriptor.aliasOf=source.id end
          break
        end
      end

      -- Also recognize a built-in controller copied with its require paths
      -- redirected into the new folder (which creates a different Lua table).
      if not descriptor.aliasOf and descriptor.builtin==true and
          folder~="Race" and folder~="Drift" and folder~="Armageddon" then
        local controller=descriptor.controller
        if type(controller.setup)=="function" and type(controller.prepareTraffic)=="function" then
          descriptor.aliasOf="Race"
        elseif type(controller.build)=="function" and type(controller.updateAll)=="function" then
          descriptor.aliasOf="Drift"
        elseif type(controller.start)=="function" and type(controller.update)=="function" then
          descriptor.aliasOf="Armageddon"
        end
      end
    end
    descriptor.id=folder
    descriptor.name=folder
    descriptor.label=string.upper(folder)
    descriptor.folder=folder
    descriptor.path=path
    descriptor.bannerPath=descriptor.banner and (category.."/"..folder.."/"..tostring(descriptor.banner)) or nil
    descriptor.loadError=descriptor.loadError or loadError
    local lifecycle=type(descriptor.controller)=="table" and
      type(descriptor.controller.start)=="function" and
      type(descriptor.controller.update)=="function" and
      type(descriptor.controller.stop)=="function"
    local supported=descriptor.builtin==true or lifecycle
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
