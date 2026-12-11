-- RoutePilot/learning.lua
-- Persistent, bounded, low-cost online learning shared by all controlled cars.
-- This module changes RoutePilot's recommendations only; it never edits car files.
local Learning = {}
Learning.__index = Learning

local VERSION = "RP_LEARNING_V1"
local MAX_RECORDS = 1200
local SAVE_INTERVAL = 12.0
local STABLE_PROMOTION_INTERVAL = 3.0

local function clamp(v, lo, hi)
  return math.max(lo, math.min(hi, v))
end

local function finite(v)
  return type(v) == "number" and v == v and
    v ~= math.huge and v ~= -math.huge
end

local function cleanKey(value)
  value = tostring(value or "unknown")
  return (value:gsub("[^%w_%-]", "_"):sub(1, 64))
end

local function split(line)
  local out = {}
  for part in (line .. "|"):gmatch("(.-)|") do
    out[#out + 1] = part
  end
  return out
end

function Learning.new(path, logger)
  local self = setmetatable({}, Learning)
  self.path = path
  self.log = logger
  self.records = {}
  self.recordCount = 0
  self.recordOrder = {}
  self.recordOrderCount = 0
  self.recordOrderPos = 1
  self.dirty = false
  self.savePending = false
  self.saveTimer = 0
  self.loaded = false
  self.totalErrors = 0
  self.totalSamples = 0
  self:load()
  return self
end

function Learning:load()
  if self.loaded then return end
  self.loaded = true
  if not self.path or not io or type(io.load) ~= "function" then return end
  local ok, raw = pcall(io.load, self.path)
  if not ok or type(raw) ~= "string" or raw == "" then return end
  local first = true
  for line in raw:gmatch("[^\r\n]+") do
    if first then
      first = false
      if line ~= VERSION then return end
    else
      local v = split(line)
      if #v >= 6 then
        local track, bin, car = v[1], tonumber(v[2]), v[3]
        local scale, samples, errors = tonumber(v[4]), tonumber(v[5]), tonumber(v[6])
        if track and bin and car and finite(scale) and finite(samples) and finite(errors) then
          local key = track .. "|" .. tostring(bin) .. "|" .. car
          self.records[key] = {
            track = track, bin = bin, car = car,
            scale = clamp(scale, 0.78, 1.025),
            samples = math.max(0, math.floor(samples)),
            errors = math.max(0, math.floor(errors)),
            stable = 0, stableTime = 0, offsetBias = clamp(tonumber(v[7]) or 0, -0.75, 0.75)
          }
          self.recordCount = self.recordCount + 1
          self.recordOrderCount = self.recordOrderCount + 1
          self.recordOrder[self.recordOrderCount] = key
        end
      end
      if self.recordCount >= MAX_RECORDS then break end
    end
  end
  if self.recordOrderCount >= MAX_RECORDS then self.recordOrderPos = 1
  else self.recordOrderPos = self.recordOrderCount + 1 end
  if self.log then
    self.log("LEARNING_LOAD records=%d", self.recordCount)
  end
end

function Learning:_record(track, bin, car)
  local key = track .. "|" .. tostring(bin) .. "|" .. car
  local r = self.records[key]
  if not r then
    if self.recordCount >= MAX_RECORDS then
      -- O(1) ring eviction: never scan the full model during a driving frame.
      local victimKey = self.recordOrder[self.recordOrderPos]
      if victimKey then self.records[victimKey] = nil end
      self.recordOrder[self.recordOrderPos] = key
      self.recordOrderPos = (self.recordOrderPos % MAX_RECORDS) + 1
    else
      self.recordCount = self.recordCount + 1
      self.recordOrderCount = self.recordOrderCount + 1
      self.recordOrder[self.recordOrderCount] = key
    end
    r = {track=track, bin=bin, car=car, scale=1.0, samples=0, errors=0, stable=0, stableTime=0, offsetBias=0}
    self.records[key] = r
  end
  return r
end

function Learning:observe(carIndex, car, p, dt, trackTag, progress, leftBound, rightBound)
  if not car or not p or not finite(progress) then return 1.0 end
  dt = clamp(finite(dt) and dt or 0, 0, 0.05)
  if dt <= 0 then return 1.0 end

  local track = cleanKey(trackTag)
  local bin = math.max(0, math.floor(progress / 35.0))
  local carID = "unknown"
  if ac and type(ac.getCarID) == "function" then
    local ok, value = pcall(ac.getCarID, carIndex)
    if ok and type(value) == "string" and value ~= "" then carID = cleanKey(value) end
  end

  local shared = self:_record(track, bin, "*")
  local specific = self:_record(track, bin, carID)
  shared.samples = shared.samples + 1
  specific.samples = specific.samples + 1
  self.totalSamples = self.totalSamples + 1

  local speed = math.abs(finite(car.speedMs) and car.speedMs or 0)
  local slip = math.abs(finite(p.slipAngle) and p.slipAngle or 0)
  local yaw = math.abs(finite(p.measuredYawRate) and p.measuredYawRate or
    (finite(p.yawRate) and p.yawRate or 0))
  local wheelSlip = math.abs(finite(p.wheelSlip) and p.wheelSlip or 0)
  local offTrack = (finite(p.offTrackT) and p.offTrackT or 0) > 0.25
  local spinRisk = speed > 12.0 and
    ((slip > 0.72 and yaw > 0.85) or
     (slip > 0.55 and wheelSlip > 0.65 and yaw > 0.65))
  local bad = offTrack or spinRisk

  if bad then
    if not p.learningErrorLatched then
      p.learningErrorLatched = true
      p.learningStableReset = 0
      shared.scale = clamp(shared.scale * 0.965, 0.82, 1.025)
      specific.scale = clamp(specific.scale * 0.94, 0.78, 1.025)
      shared.errors = shared.errors + 1
      specific.errors = specific.errors + 1
      shared.stableTime = 0
      specific.stableTime = 0
      if offTrack then
        local lateral = finite(p.latOff) and p.latOff or 0
        local correction = 0
        if finite(rightBound) and lateral > rightBound then correction = -0.08
        elseif finite(leftBound) and lateral < leftBound then correction = 0.08 end
        shared.offsetBias = clamp((shared.offsetBias or 0) + correction * 0.5, -0.75, 0.75)
        specific.offsetBias = clamp((specific.offsetBias or 0) + correction, -0.75, 0.75)
      end
      self.totalErrors = self.totalErrors + 1
      self.dirty = true
      if self.log then
        self.log("LEARNING_ERROR car=%d track=%s bin=%d kind=%s speed=%.1f slip=%.3f yaw=%.3f wheel=%.3f shared=%.3f car_scale=%.3f",
          carIndex, track, bin, offTrack and "OFFTRACK" or "SPIN_RISK",
          speed, slip, yaw, wheelSlip, shared.scale, specific.scale)
      end
    end
    p.learningStableTime = 0
  else
    local stable = speed > 8.0 and slip < 0.22 and wheelSlip < 0.30 and
      (finite(p.offTrackT) and p.offTrackT or 0) <= 0 and
      not p.projectionLost and not p.offTrackRecovering
    if stable then
      p.learningErrorClear = (p.learningErrorClear or 0) + dt
      if p.learningErrorLatched and p.learningErrorClear >= 1.5 then
        p.learningErrorLatched = false
        p.learningErrorClear = 0
      end
      shared.stableTime = (shared.stableTime or 0) + dt
      specific.stableTime = (specific.stableTime or 0) + dt
      if shared.stableTime >= STABLE_PROMOTION_INTERVAL then
        shared.stableTime = shared.stableTime - STABLE_PROMOTION_INTERVAL
        shared.scale = clamp(shared.scale + 0.0025, 0.82, 1.025)
        shared.stable = (shared.stable or 0) + 1
        self.dirty = true
      end
      if specific.stableTime >= STABLE_PROMOTION_INTERVAL then
        specific.stableTime = specific.stableTime - STABLE_PROMOTION_INTERVAL
        specific.scale = clamp(specific.scale + 0.0015, 0.78, 1.025)
        specific.stable = (specific.stable or 0) + 1
        self.dirty = true
      end
    else
      p.learningErrorClear = 0
    end
  end

  self.saveTimer = self.saveTimer + dt
  if self.dirty and self.saveTimer >= SAVE_INTERVAL then
    self:saveAsync()
  end

  -- Shared experience is the safety floor; the vehicle-specific model refines it.
  return clamp(math.min(shared.scale, specific.scale), 0.78, 1.025),
    clamp(((shared.offsetBias or 0) + (specific.offsetBias or 0)) * 0.5, -0.75, 0.75)
end

function Learning:serialize()
  local rows = {VERSION}
  for _, r in pairs(self.records) do
    rows[#rows + 1] = string.format("%s|%d|%s|%.5f|%d|%d|%.4f",
      r.track, r.bin, r.car, r.scale, r.samples, r.errors,
      clamp(r.offsetBias or 0, -0.75, 0.75))
  end
  return table.concat(rows, "\n") .. "\n"
end

function Learning:saveAsync()
  if not self.dirty or self.savePending or not self.path then return false end
  if not io or type(io.saveAsync) ~= "function" then
    if self.log then self.log("LEARNING_SAVE_UNAVAILABLE async_io=false") end
    return false
  end
  local data = self:serialize()
  self.savePending = true
  self.saveTimer = 0
  local ok = pcall(io.saveAsync, self.path, data, function(err)
    self.savePending = false
    if not err then
      self.dirty = false
      if self.log then self.log("LEARNING_SAVE records=%d", self.recordCount) end
    elseif self.log then
      self.log("LEARNING_SAVE_ERROR err=%s", tostring(err))
    end
  end, true)
  if not ok then
    self.savePending = false
    if self.log then self.log("LEARNING_SAVE_ERROR submit_failed=true") end
    return false
  end
  return true
end

function Learning:flush()
  return self:saveAsync()
end

return Learning
