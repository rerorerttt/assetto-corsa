local Updater = {}
local UPDATE_REPOSITORY = "rerorerttt/assetto-corsa"
local UPDATE_BRANCH = "Modes_Modular_0.01"
local UPDATE_BRANCH_URL = "https://api.github.com/repos/"..UPDATE_REPOSITORY.."/branches/"..UPDATE_BRANCH
local UPDATE_TREE_ROOT = "https://api.github.com/repos/"..UPDATE_REPOSITORY.."/git/trees/"
local UPDATE_RAW_ROOT = "https://raw.githubusercontent.com/"..UPDATE_REPOSITORY.."/"..UPDATE_BRANCH.."/"
local busy = false

local function appRoot()
  if not ac or not ac.getFolder or not ac.FolderID or not ac.FolderID.ScriptOrigin then return nil end
  local ok,path=pcall(ac.getFolder,ac.FolderID.ScriptOrigin)
  if ok and type(path)=="string" and path~="" then return path end
  return nil
end

local function validRelativePath(path)
  return type(path)=="string" and path~="" and path:sub(1,1)~="/" and
    not path:find("\\",1,true) and not path:find("..",1,true) and not path:find("[%c]")
end

local function isManagedFile(path)
  if type(path)~="string" or not path:match("^RevDaemon/") then return false end
  if path:match("^RevDaemon/Tracks/") or path:match("^RevDaemon/Tests/") then return false end
  if path:match("^RevDaemon/routepilot_trace") or path:match("%.bak$") then return false end
  return true
end

local function ensureFileDirectory(filename)
  if not io or type(io.getParentPath)~="function" or type(io.dirExists)~="function" then return false end
  local parent=io.getParentPath(filename)
  if type(parent)~="string" or parent=="" then return false end
  if io.dirExists(parent) then return true end
  if io.createDir then pcall(io.createDir,parent) end
  return io.dirExists(parent)
end

local function notify(callback,...)
  if callback then pcall(callback,...) end
end

function Updater.start(onProgress,onComplete)
  if busy then return false,"Обновление уже выполняется" end
  if not web or type(web.get)~="function" or not JSON or type(JSON.parse)~="function" then
    return false,"HTTP или JSON API CSP недоступен"
  end
  if not io or type(io.save)~="function" or type(io.createFileDir)~="function" or
      type(io.copyFile)~="function" or type(io.replaceFile)~="function" or
      type(io.move)~="function" or type(io.fileExists)~="function" then
    return false,"Файловые функции CSP недоступны"
  end
  local root=appRoot()
  if not root then return false,"Не удалось определить папку приложения" end
  busy=true
  local stageRoot=root.."/.routepilot_update"
  local stagePath=stageRoot.."/stage"
  local backupPath=stageRoot.."/backup"
  local function finish(success,message)
    busy=false
    notify(onComplete,success,message)
  end
  notify(onProgress,"Проверка списка обновлений...")
  local function fetchTree(done)
    web.get(UPDATE_BRANCH_URL,function(branchError,branchResponse)
      if branchError or not branchResponse or branchResponse.status~=200 then
        done("Не удалось получить ветку обновлений: "..tostring(branchError or (branchResponse and branchResponse.status) or "нет ответа"))
        return
      end
      local branchOK,branchData=pcall(JSON.parse,branchResponse.body)
      local treeSHA=branchOK and branchData and branchData.commit and
        branchData.commit.commit and branchData.commit.commit.tree and branchData.commit.commit.tree.sha
      if type(treeSHA)~="string" or treeSHA=="" then
        done("GitHub не вернул идентификатор дерева файлов")
        return
      end
      web.get(UPDATE_TREE_ROOT..treeSHA.."?recursive=1",function(treeError,treeResponse)
        if treeError or not treeResponse or treeResponse.status~=200 then
          done("Не удалось получить дерево файлов: "..tostring(treeError or (treeResponse and treeResponse.status) or "нет ответа"))
          return
        end
        local treeOK,treeData=pcall(JSON.parse,treeResponse.body)
        if not treeOK or type(treeData)~="table" or type(treeData.tree)~="table" or treeData.truncated==true then
          done("GitHub вернул некорректное или неполное дерево файлов")
          return
        end
        done(nil,treeData)
      end)
    end)
  end
  fetchTree(function(treeError,treeData)
    if treeError then finish(false,treeError) return end
    local files={}
    for i=1,#treeData.tree do
      local item=treeData.tree[i]
      if item and item.type=="blob" and isManagedFile(item.path) then
        local relative=item.path:sub(12)
        if validRelativePath(relative) then files[#files+1]={path=relative,url=UPDATE_RAW_ROOT..item.path} end
      end
    end
    table.sort(files,function(a,b) return a.path<b.path end)
    if #files==0 then finish(false,"В репозитории не найдено файлов приложения") return end
    pcall(io.createDir,stagePath)
    pcall(io.createDir,backupPath)
    local index=1
    local function downloadNext()
      if index>#files then
        local backups={}
        for i=1,#files do
          local file=files[i]
          local destination=root.."/"..file.path
          local backup=backupPath.."/"..file.path
          if io.fileExists(destination) then
            if not ensureFileDirectory(backup) or not io.copyFile(destination,backup,false) then
              finish(false,"Не удалось подготовить резервную копию: "..file.path)
              return
            end
            backups[file.path]=true
          end
        end
        local applied={}
        for i=1,#files do
          local file=files[i]
          local destination=root.."/"..file.path
          local staged=stagePath.."/"..file.path
          if not ensureFileDirectory(destination) then
            for j=#applied,1,-1 do
              local previous=applied[j]
              local target=root.."/"..previous
              if backups[previous] then pcall(io.replaceFile,target,backupPath.."/"..previous)
              else pcall(io.deleteFile,target) end
            end
            finish(false,"Не удалось создать папку для файла: "..file.path)
            return
          end
          local installed
          if backups[file.path] then installed=io.replaceFile(destination,staged)
          else installed=io.move(staged,destination,false) end
          if not installed then
            for j=#applied,1,-1 do
              local previous=applied[j]
              local target=root.."/"..previous
              if backups[previous] then pcall(io.replaceFile,target,backupPath.."/"..previous)
              else pcall(io.deleteFile,target) end
            end
            finish(false,"Не удалось установить файл: "..file.path)
            return
          end
          applied[#applied+1]=file.path
        end
        finish(true,"Обновлено файлов: "..tostring(#files)..". Перезапуск приложения...")
        return
      end
      local file=files[index]
      notify(onProgress,"Загрузка "..tostring(index).."/"..tostring(#files)..": "..file.path)
      web.get(file.url,function(downloadError,downloadResponse)
        if downloadError or not downloadResponse or downloadResponse.status~=200 then
          finish(false,"Ошибка загрузки "..file.path..": "..tostring(downloadError or (downloadResponse and downloadResponse.status) or "нет ответа"))
          return
        end
        local staged=stagePath.."/"..file.path
        if not ensureFileDirectory(staged) or not io.save(staged,downloadResponse.body,true) then
          finish(false,"Не удалось сохранить временный файл: "..file.path)
          return
        end
        index=index+1
        downloadNext()
      end)
    end
    downloadNext()
  end)
  return true
end

return Updater
