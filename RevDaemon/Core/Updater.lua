local Updater = {}

-- Protected builds must never replace their modules with public plaintext files.
function Updater.start(onProgress, onComplete)
  local message = "Обновление отключено в защищённой версии приложения"
  if onComplete then pcall(onComplete, false, message) end
  return false, message
end

return Updater
