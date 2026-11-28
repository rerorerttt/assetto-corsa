-- online.lua — Multiplayer sync over AC chat.
--
-- We piggy-back on the regular chat: messages prefixed with a magic token are
-- swallowed (return true from onChatMessage hides them from the chat UI) and
-- decoded into snapshots that are applied to the sender's car. Everything is
-- broadcast — there is no point-to-point. To avoid flooding the chat we only
-- send when something actually changes, plus one REQ on join so we discover
-- what other players already have configured.

local M = {}

local PREFIX  = "_TG1"      -- message identifier — anything starting with this is ours
local CMD_STATE = "S"       -- a snapshot
local CMD_REQ   = "R"       -- "everybody send me your snapshot"

-- Tuning knobs --------------------------------------------------------------
local CHANGE_DEBOUNCE = 2.0   -- seconds — coalesce rapid slider drags
local JOIN_DELAY      = 5.0   -- seconds after init before we send our REQ
local REPLY_JITTER    = 3.0   -- max random delay when answering someone's REQ
local SEND_COOLDOWN   = 1.0   -- min seconds between any two outgoing sends
local MAX_MSG_LEN     = 240   -- conservative upper bound on a chat line

local cfg            -- { getSnapshot = fn, applyRemoteSnapshot = fn, log = fn? }
local enabled        = false
local online         = false  -- are we connected to a multiplayer server?

local lastSent       = -10
local pendingSend    = nil    -- timestamp when we want to send (debounced)
local pendingReplyAt = nil    -- timestamp when we want to answer someone's REQ
local joinSentAt     = nil    -- timestamp we sent the join REQ (nil = not yet)
local initElapsed    = 0      -- seconds since init (to schedule the join REQ)

-- Receiving ----------------------------------------------------------------
local listenerDisposable = nil

--------------------------------------------------------------------------------
-- Compact encoding. Keys are kept short (1-2 chars) to fit inside the chat
-- line limit. Floats are quantised to ints where it doesn't matter visually.
--------------------------------------------------------------------------------
local function safeNum(n) return tonumber(n) or 0 end

local function encodeSnapshot(snap)
  local data = { s = snap.partSlot or {}, o = {}, sc = {}, ls = {}, tl = {}, cc = {}, cp = {} }
  for k, v in pairs(snap.typeOffsets or {}) do
    data.o[k] = {
      math.floor(safeNum(v.x) * 100 + 0.5),
      math.floor(safeNum(v.y) * 100 + 0.5),
      math.floor(safeNum(v.z) * 100 + 0.5),
    }
  end
  for k, v in pairs(snap.typeScales or {}) do
    data.sc[k] = math.floor(safeNum(v) * 1000 + 0.5)  -- per-mille
  end
  for k, v in pairs(snap.typeLongScale or {}) do
    data.ls[k] = math.floor(safeNum(v) * 1000 + 0.5)  -- per-mille
  end
  for k, v in pairs(snap.typeTilt or {}) do
    data.tl[k] = math.floor(safeNum(v) * 10 + 0.5)    -- deci-degree
  end
  for k, v in pairs(snap.customColor or {}) do
    if type(v) == "table" and v.color then
      data.cc[k] = {
        v.enabled and 1 or 0,
        math.floor(safeNum(v.color.r) * 255 + 0.5),
        math.floor(safeNum(v.color.g) * 255 + 0.5),
        math.floor(safeNum(v.color.b) * 255 + 0.5),
      }
    end
  end
  -- Carparts composites per category: the primary part id + each stacked
  -- part's arrangement. The receiver rebuilds the body mount from its own
  -- parts.lua, so only the relative arrangement travels.
  for cat, comp in pairs(snap.composites or {}) do
    local parts = {}
    for _, p in ipairs(comp.parts or {}) do
      local pos = p.pos or {}
      parts[#parts + 1] = {
        p.partId or "",
        math.floor(safeNum(pos.x) * 100 + 0.5),
        math.floor(safeNum(pos.y) * 100 + 0.5),
        math.floor(safeNum(pos.z) * 100 + 0.5),
        math.floor(safeNum(p.yaw) * 10 + 0.5),
        math.floor((tonumber(p.scale)    or 1) * 1000 + 0.5),
        math.floor((tonumber(p.scaleLen) or 1) * 1000 + 0.5),
        math.floor((tonumber(p.scaleUp)  or 1) * 1000 + 0.5),
        math.floor(safeNum(p.pitch) * 10 + 0.5),
      }
    end
    data.cp[cat] = { pid = comp.primaryPartId, p = parts }
  end
  return JSON.stringify(data)
end

local function decodeSnapshot(json)
  local ok, data = pcall(JSON.parse, json)
  if not ok or type(data) ~= "table" then return nil end
  local snap = {
    partSlot      = {},
    typeOffsets   = {},
    typeScales    = {},
    typeLongScale = {},
    typeTilt      = {},
    customColor   = {},
    composites    = {},
  }
  for k, v in pairs(data.s or {}) do
    if type(v) == "string" then snap.partSlot[k] = v end
  end
  for k, v in pairs(data.o or {}) do
    if type(v) == "table" then
      snap.typeOffsets[k] = vec3(safeNum(v[1]) / 100,
                                  safeNum(v[2]) / 100,
                                  safeNum(v[3]) / 100)
    end
  end
  for k, v in pairs(data.sc or {}) do
    snap.typeScales[k] = safeNum(v) / 1000
  end
  for k, v in pairs(data.ls or {}) do
    snap.typeLongScale[k] = safeNum(v) / 1000
  end
  for k, v in pairs(data.tl or {}) do
    snap.typeTilt[k] = safeNum(v) / 10
  end
  for k, v in pairs(data.cc or {}) do
    if type(v) == "table" then
      snap.customColor[k] = {
        enabled = (safeNum(v[1]) ~= 0),
        color   = {
          r = safeNum(v[2]) / 255,
          g = safeNum(v[3]) / 255,
          b = safeNum(v[4]) / 255,
        },
      }
    end
  end
  for cat, comp in pairs(data.cp or {}) do
    if type(comp) == "table" then
      local parts = {}
      for _, a in ipairs(comp.p or {}) do
        parts[#parts + 1] = {
          partId   = a[1],
          pos      = { x = safeNum(a[2]) / 100, y = safeNum(a[3]) / 100, z = safeNum(a[4]) / 100 },
          yaw      = safeNum(a[5]) / 10,
          scale    = (a[6] and safeNum(a[6]) / 1000) or 1,
          scaleLen = (a[7] and safeNum(a[7]) / 1000) or 1,
          scaleUp  = (a[8] and safeNum(a[8]) / 1000) or 1,
          pitch    = safeNum(a[9]) / 10,
        }
      end
      snap.composites[cat] = { primaryPartId = comp.pid, parts = parts }
    end
  end
  return snap
end

--------------------------------------------------------------------------------
-- Send helpers
--------------------------------------------------------------------------------
-- Chat lines are length-capped (MAX_MSG_LEN) and rate-limited, so a snapshot
-- (which can carry several carparts composites) is split into chunks that
-- drain through an outbox, one per SEND_COOLDOWN. Each chunk carries a message
-- id + index/total so the receiver reassembles them; a newer snapshot drops
-- any still-queued chunks of the previous one.
local CMD_CHUNK = "C"
local CHUNK_MAX = 200
local outbox    = {}
local sendMsgId = 0
local inbox     = {}    -- [senderCarIdx] = { id, n, got, parts = {} }

local function pumpOutbox(now)
  if not enabled or not online or #outbox == 0 then return end
  if (now - lastSent) < SEND_COOLDOWN then return end
  local line = table.remove(outbox, 1)
  if ac.sendChatMessage(line) ~= false then lastSent = now end
end

local function broadcastSnapshot()
  if not cfg or not cfg.getSnapshot then return end
  local snap = cfg.getSnapshot()
  if not snap then return end
  local json = encodeSnapshot(snap)
  for i = #outbox, 1, -1 do
    if outbox[i]:find("|" .. CMD_CHUNK .. "|", 1, true) then table.remove(outbox, i) end
  end
  sendMsgId = (sendMsgId % 9999) + 1
  local total = math.max(1, math.ceil(#json / CHUNK_MAX))
  for i = 1, total do
    outbox[#outbox + 1] = string.format("%s|%s|%d|%d|%d|%s",
      PREFIX, CMD_CHUNK, sendMsgId, i, total, json:sub((i - 1) * CHUNK_MAX + 1, i * CHUNK_MAX))
  end
end

local function broadcastRequest()
  outbox[#outbox + 1] = PREFIX .. "|" .. CMD_REQ
end

--------------------------------------------------------------------------------
-- Receiving
--------------------------------------------------------------------------------
local function handleChunk(senderCarIdx, id, idx, total, data)
  local buf = inbox[senderCarIdx]
  if not buf or buf.id ~= id then
    buf = { id = id, n = total, got = 0, parts = {} }
    inbox[senderCarIdx] = buf
  end
  if not buf.parts[idx] then
    buf.parts[idx] = data
    buf.got = buf.got + 1
  end
  if buf.got >= buf.n then
    local json = table.concat(buf.parts, "", 1, buf.n)
    inbox[senderCarIdx] = nil
    local snap = decodeSnapshot(json)
    if snap and cfg and cfg.applyRemoteSnapshot then
      cfg.applyRemoteSnapshot(senderCarIdx, snap)
    end
  end
end

local function handleMessage(msg, senderCarIdx)
  if type(msg) ~= "string" then return false end
  if msg:sub(1, #PREFIX) ~= PREFIX then return false end

  -- ours — never show it in the chat UI
  local _, _, cmd, rest = msg:find("^[^|]+|([^|]+)|?(.*)$")
  if not cmd then return true end

  if cmd == CMD_CHUNK then
    if senderCarIdx and senderCarIdx > 0 then
      local id, idx, total, data = rest:match("^(%d+)|(%d+)|(%d+)|(.*)$")
      if id then
        handleChunk(senderCarIdx, tonumber(id), tonumber(idx), tonumber(total), data or "")
      end
    end
  elseif cmd == CMD_STATE then
    if senderCarIdx and senderCarIdx > 0 then
      local snap = decodeSnapshot(rest or "")
      if snap and cfg and cfg.applyRemoteSnapshot then
        cfg.applyRemoteSnapshot(senderCarIdx, snap)
      end
    end
  elseif cmd == CMD_REQ then
    if senderCarIdx and senderCarIdx ~= 0 then
      -- jittered reply so a roomful of clients doesn't all answer in the same frame
      local now = ac.getSim() and ac.getSim().gameTime or 0
      pendingReplyAt = now + math.random() * REPLY_JITTER
    end
  end
  return true  -- consume so chat UI never shows it
end

--------------------------------------------------------------------------------
-- Public API
--------------------------------------------------------------------------------
function M.init(opts)
  cfg = opts or {}
  if listenerDisposable == nil and ac.onChatMessage then
    listenerDisposable = ac.onChatMessage(function(msg, sender, _)
      return handleMessage(msg, sender)
    end)
  end
end

function M.setEnabled(v)
  enabled = v and true or false
  if not enabled then
    pendingSend = nil
    pendingReplyAt = nil
  end
end

function M.isEnabled() return enabled end

-- Call when own state changes (debounced send).
function M.notifyChange()
  if not enabled then return end
  local now = ac.getSim() and ac.getSim().gameTime or 0
  pendingSend = now + CHANGE_DEBOUNCE
end

-- Manual sync — broadcast our state immediately and ask others to broadcast.
function M.manualSync()
  if not enabled or not online then return end
  broadcastSnapshot()
  broadcastRequest()
end

function M.update(dt)
  -- Detect online state from the sim.
  local sim = ac.getSim()
  online = sim and sim.isOnlineRace == true
  if not enabled or not online then
    initElapsed = 0
    joinSentAt  = nil
    return
  end

  initElapsed = initElapsed + (dt or 0)
  local now = sim.gameTime or 0

  -- One-shot REQ on join.
  if not joinSentAt and initElapsed >= JOIN_DELAY then
    broadcastRequest()
    joinSentAt = now
  end

  -- Reply to an inbound REQ when its jitter window elapses.
  if pendingReplyAt and now >= pendingReplyAt then
    pendingReplyAt = nil
    broadcastSnapshot()
  end

  -- Debounced own-change broadcast.
  if pendingSend and now >= pendingSend then
    pendingSend = nil
    broadcastSnapshot()
  end

  -- Drain queued chunks at the rate limit.
  pumpOutbox(now)
end

function M.status()
  return {
    enabled = enabled,
    online  = online,
    queued  = pendingSend ~= nil or pendingReplyAt ~= nil,
  }
end

return M
