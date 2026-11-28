-- TuningGarage: Font registry + DWrite string builder.
-- Direct port of the CrazyKart Fonts module — same TTF parsing logic that
-- AC's ui.pushDWriteFont expects ("FamilyName:./path/to/font.ttf"). Lets
-- the app load custom Google-Fonts-style TTFs (Anton / Rajdhani /
-- JetBrains Mono per the tuning-garage.club brand) from assets/font/.
--
-- IF the requested TTF is missing or unparseable, Fonts.push() returns
-- false and the caller proceeds with the default ImGui font — never
-- crashes, never blocks the UI. That's the same fallback CrazyKart uses.

local Fonts = {}

local FONT_DIR = './assets/font/'

local _familyCache = {}   -- filename → family name
local _strCache    = {}   -- filename → full dwrite string

-- Read a TTF/OTF and extract the human-readable family name from its
-- `name` table. AC's ui.pushDWriteFont needs the family name verbatim
-- (just the filename is NOT enough — it silently no-ops).
local function _parseFamily(filePath)
  local data
  pcall(function()
    if io and io.load then
      local ok2, d = pcall(io.load, filePath)
      if ok2 and d then data = d; return end
    end
    local f = io.open(filePath, 'rb')
    if f then data = f:read('*a'); f:close() end
  end)
  if not data or #data < 46 then return nil end

  local function u16(p) return data:byte(p) * 256 + data:byte(p + 1) end
  local function u32(p) return data:byte(p) * 16777216 + data:byte(p + 1) * 65536 + data:byte(p + 2) * 256 + data:byte(p + 3) end

  local numTables = u16(5)
  local nameOff
  for i = 0, numTables - 1 do
    local s = 13 + i * 16
    if s + 15 > #data then break end
    if data:sub(s, s + 3) == 'name' then
      nameOff = u32(s + 8) + 1
      break
    end
  end
  if not nameOff or nameOff + 5 > #data then return nil end

  local count   = u16(nameOff + 2)
  local strBase = nameOff + u16(nameOff + 4)
  local macName, winName
  for i = 0, count - 1 do
    local r = nameOff + 6 + i * 12
    if r + 11 > #data then break end
    local pid, nid = u16(r), u16(r + 6)
    if nid == 1 then
      local len, off = u16(r + 8), u16(r + 10)
      if pid == 1 and not macName and len > 0 and strBase + off + len - 1 <= #data then
        macName = data:sub(strBase + off, strBase + off + len - 1)
      elseif pid == 3 and not winName and len > 1 and strBase + off + len - 1 <= #data then
        local chars = {}
        for j = 0, len - 2, 2 do
          local hi = data:byte(strBase + off + j)
          local lo = data:byte(strBase + off + j + 1)
          if hi == 0 and lo > 0 then
            chars[#chars + 1] = string.char(lo)
          elseif hi > 0 or lo > 0 then
            local c = hi * 256 + lo
            if c < 0x80 then
              chars[#chars + 1] = string.char(c)
            elseif c < 0x800 then
              chars[#chars + 1] = string.char(0xC0 + math.floor(c / 64), 0x80 + c % 64)
            else
              chars[#chars + 1] = string.char(0xE0 + math.floor(c / 4096), 0x80 + math.floor(c / 64) % 64, 0x80 + c % 64)
            end
          end
        end
        if #chars > 0 then winName = table.concat(chars) end
      end
    end
  end
  return winName or macName
end

function Fonts.getFamily(filename)
  if not filename or filename == '' then return nil end
  local cached = _familyCache[filename]
  if cached ~= nil then return cached end
  local fam = _parseFamily(FONT_DIR .. filename)
  if not fam or fam == '' then
    fam = filename:match('(.+)%.[^.]+$') or filename
  end
  _familyCache[filename] = fam
  return fam
end

function Fonts.getDwriteStr(filename)
  if not filename or filename == '' then return nil end
  local cached = _strCache[filename]
  if cached then return cached end
  local fam = Fonts.getFamily(filename)
  if not fam then return nil end
  local s = fam .. ':' .. FONT_DIR .. filename
  _strCache[filename] = s
  return s
end

function Fonts.push(filename)
  if not ui or not ui.pushDWriteFont then return false end
  local s = Fonts.getDwriteStr(filename)
  if not s then return false end
  pcall(ui.pushDWriteFont, s)
  return true
end

function Fonts.pop()
  if ui and ui.popDWriteFont then pcall(ui.popDWriteFont) end
end

-- Convenience: run `fn` inside push/pop. Restores even on error.
function Fonts.with(filename, fn)
  local pushed = Fonts.push(filename)
  local ok, err = pcall(fn)
  if pushed then Fonts.pop() end
  if not ok then error(err) end
end

return Fonts
</content>
