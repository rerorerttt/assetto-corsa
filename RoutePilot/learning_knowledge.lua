-- RoutePilot universal driving knowledge V3: reusable action recipes + safe pace probes.
-- Event-driven policy memory. Hot-path access is numeric O(1); learning and disk I/O
-- happen only on discrete failures/successes and the low-frequency save clock.
local K={}
local MAGIC="RP_UNIVERSAL_KNOWLEDGE_V3"
local CURV_BINS=6
local SPEED_BINS=6
local GRIP_BINS=3
local BRAKE_BINS=3
local CELLS=CURV_BINS*SPEED_BINS*GRIP_BINS*BRAKE_BINS
local cells={}
local filePath,log=nil,function() end
local dirty,saveBusy,saveTimer=false,false,0
local SAVE_INTERVAL=12.0
local totalEvents,totalSuccess,totalFailure=0,0,0
local function clamp(v,a,b) return math.max(a,math.min(b,v)) end
local function num(v,d) return type(v)=="number" and v==v and v~=math.huge and v~=-math.huge and v or d end
local function fresh()
  return {speed=1.0,turn=1.0,throttle=1.0,pass=20.0,passSide=0,passSuccess=0,cleanStreak=0,success=0,failure=0,frozen=false}
end
local function index(curvature,speed,grip,brake)
  local k=math.abs(num(curvature,0))
  local v=math.max(0,num(speed,0))
  local g=clamp(num(grip,12),4,26)
  local decel=clamp(num(brake,8.5),2.5,22)
  local kb=clamp(math.floor(k/0.018)+1,1,CURV_BINS)
  local vb=clamp(math.floor(v/12)+1,1,SPEED_BINS)
  local gb=clamp(math.floor((g-4)/8)+1,1,GRIP_BINS)
  local bb=clamp(math.floor((decel-2.5)/6.5)+1,1,BRAKE_BINS)
  return (bb-1)*CURV_BINS*SPEED_BINS*GRIP_BINS+
    (gb-1)*CURV_BINS*SPEED_BINS+(vb-1)*CURV_BINS+kb
end
local function cell(i)
  local c=cells[i]
  if not c then c=fresh();cells[i]=c end
  return c
end
local function comparable(a,b)
  if not a or not b then return false end
  local stride=CURV_BINS*SPEED_BINS*GRIP_BINS
  local ka=(a-1)%CURV_BINS
  local kb=(b-1)%CURV_BINS
  local va=math.floor((a-1)/CURV_BINS)%SPEED_BINS
  local vb=math.floor((b-1)/CURV_BINS)%SPEED_BINS
  local ga=math.floor((a-1)/(CURV_BINS*SPEED_BINS))%GRIP_BINS
  local gb=math.floor((b-1)/(CURV_BINS*SPEED_BINS))%GRIP_BINS
  local ba=math.floor((a-1)/stride)
  local bb=math.floor((b-1)/stride)
  return ka==kb and ga==gb and ba==bb and math.abs(va-vb)<=1
end
local function serialize()
  local out={MAGIC,string.format("T|%d|%d|%d",totalEvents,totalSuccess,totalFailure)}
  for i,c in pairs(cells) do
    out[#out+1]=string.format("P|%d|%.4f|%.4f|%.4f|%.2f|%d|%d|%d|%d|%d|%d",
      i,clamp(c.speed,0.72,1.08),clamp(c.turn,0.72,1.18),
      clamp(c.throttle,0.65,1.0),clamp(c.pass,18,42),
      c.success or 0,c.failure or 0,c.frozen and 1 or 0,
      c.passSide or 0,c.passSuccess or 0,c.cleanStreak or 0)
  end
  return table.concat(out,"\n")
end
local function load()
  if not filePath or not io or type(io.load)~="function" then return end
  local ok,raw=pcall(io.load,filePath)
  if not ok or type(raw)~="string" then return end
  local fileMagic=raw:match("^([^\r\n]+)")
  if fileMagic~="RP_UNIVERSAL_KNOWLEDGE_V2" and fileMagic~=MAGIC then return end
  local a,b,c=raw:match("T|(%d+)|(%d+)|(%d+)")
  totalEvents,totalSuccess,totalFailure=tonumber(a) or 0,tonumber(b) or 0,tonumber(c) or 0
  if fileMagic==MAGIC then
    for i,s,t,h,p,sc,fc,fr,side,passCount,streak in raw:gmatch(
      "P|(%d+)|([%d%.]+)|([%d%.]+)|([%d%.]+)|([%d%.]+)|(%d+)|(%d+)|(%d+)|([%-]?%d+)|(%d+)|(%d+)") do
      i=tonumber(i)
      if i and i>=1 and i<=CELLS then
        local x=cell(i)
        x.speed=clamp(tonumber(s) or 1,0.72,1.08)
        x.turn=clamp(tonumber(t) or 1,0.72,1.18)
        x.throttle=clamp(tonumber(h) or 1,0.65,1)
        x.pass=clamp(tonumber(p) or 20,18,42)
        x.success=tonumber(sc) or 0;x.failure=tonumber(fc) or 0
        x.frozen=tonumber(fr)==1;x.passSide=clamp(tonumber(side) or 0,-1,1)
        x.passSuccess=tonumber(passCount) or 0;x.cleanStreak=tonumber(streak) or 0
      end
    end
  else
    for i,s,t,h,p,sc,fc,fr in raw:gmatch(
      "P|(%d+)|([%d%.]+)|([%d%.]+)|([%d%.]+)|([%d%.]+)|(%d+)|(%d+)|(%d+)") do
      i=tonumber(i)
      if i and i>=1 and i<=CELLS then
        local x=cell(i)
        x.speed=clamp(tonumber(s) or 1,0.72,1.08)
        x.turn=clamp(tonumber(t) or 1,0.72,1.18)
        x.throttle=clamp(tonumber(h) or 1,0.65,1)
        x.pass=clamp(tonumber(p) or 20,18,42)
        x.success=tonumber(sc) or 0;x.failure=tonumber(fc) or 0
        x.frozen=tonumber(fr)==1
      end
    end
  end
  log("KNOWLEDGE_LOADED cells=%d events=%d success=%d failure=%d",
    (function() local n=0;for _ in pairs(cells) do n=n+1 end;return n end)(),
    totalEvents,totalSuccess,totalFailure)
end
local function save()
  if not dirty or saveBusy or not filePath or not io or type(io.saveAsync)~="function" then return end
  saveBusy=true;dirty=false
  local ok,err=pcall(io.saveAsync,filePath,serialize(),function(problem)
    saveBusy=false
    if problem then dirty=true;log("KNOWLEDGE_SAVE_FAILED err=%s",tostring(problem)) end
  end,true)
  if not ok then saveBusy=false;dirty=true;log("KNOWLEDGE_SAVE_START_FAILED err=%s",tostring(err)) end
end
function K.setup(path,logger)
  filePath=path;log=logger or function() end
  load()
  log("KNOWLEDGE_READY scope=UNIVERSAL scenario_cells=%d live_policy=true",CELLS)
end
local function learnedFactor(field,curvature,speed,grip,brake)
  local v=math.max(0,num(speed,0))
  local center=clamp(math.floor(v/12)+1,1,SPEED_BINS)
  local best=1.0
  local found=false
  -- A correction must remain active when it changes the speed enough to
  -- cross a 12 m/s bin boundary on the next attempt.
  for bin=math.max(1,center-1),math.min(SPEED_BINS,center+1) do
    local probeSpeed=(bin-0.5)*12
    local c=cells[index(curvature,probeSpeed,grip,brake)]
    if c and type(c[field])=="number" then
      best=math.min(best,c[field]);found=true
    end
  end
  return found and best or 1.0
end
function K.speedFactor(curvature,speed,grip,brake)
  return learnedFactor("speed",curvature,speed,grip,brake)
end
function K.turnInFactor(curvature,speed,grip,brake)
  return learnedFactor("turn",curvature,speed,grip,brake)
end
function K.throttleFactor(curvature,speed,grip,brake)
  return learnedFactor("throttle",curvature,speed,grip,brake)
end
function K.passAnticipation(curvature,speed,grip,brake)
  return cell(index(curvature,speed,grip,brake)).pass
end
function K.passStarted(p)
  if not p then return end
  local curvature=math.abs(num(p.pathCurvature,num(p.roadCurvature0,0)))
  p.learningPassKnowledgeCell=index(curvature,p.learningSpeed,
    p.lateralAccelLimit,p.brakeAccelEstimate)
end
function K.preferredPassSide(curvature,speed,grip,brake)
  local c=cells[index(curvature,speed,grip,brake)]
  if not c or (c.passSuccess or 0)<2 then return 0 end
  return c.passSide or 0
end
local function classify(p,requested)
  if requested=="PASS" then return "PASS" end
  if requested=="PASS_NO_SLOT" then return "PASS_NO_SLOT" end
  if requested=="PROJECTION" or p.projectionLost then return "PROJECTION" end
  local speed=math.max(0,num(p.learningSpeed,0))
  local target=num(p.targetSpeed,speed)
  local k=math.abs(num(p.pathCurvature,num(p.roadCurvature0,0)))
  local grip=clamp(num(p.lateralAccelLimit,12),4,26)
  local slip=math.abs(num(p.slipAngle,0))
  local wheel=math.max(0,num(p.wheelSlip,0))
  local yaw=math.abs(num(p.measuredYawRate,0))
  if wheel>0.72 or (slip>0.38 and yaw>1.8) then return "TRACTION" end
  local lateralDemand=speed*speed*k
  -- When the car is already outside the recorded road, use a lower
  -- overload threshold: waiting for 112% of the estimated grip repeats exits.
  local overload=p.learningOutsideBounds and 0.90 or 1.12
  if k>0.0015 and (speed>target+2.5 or lateralDemand>grip*overload) then
    return "SPEED"
  end
  if math.abs(num(p.rawSteer,0))>0.72 or math.abs(num(p.headingError,0))>0.22 or
     math.abs(num(p.crossTrackError,0))>0.85 then return "TURN_IN" end
  if k>0.0015 then return "SPEED" end
  return "LINE"
end
function K.failure(p,requested)
  if not p then return end
  local speed=math.max(0,num(p.learningSpeed,0))
  local curvature=math.abs(num(p.pathCurvature,num(p.roadCurvature0,0)))
  local grip=num(p.lateralAccelLimit,12)
  local currentIndex=index(curvature,speed,grip,p.brakeAccelEstimate)
  local reason=classify(p,requested)
  local i=(reason=="PASS" and p.learningPassKnowledgeCell) or currentIndex
  local c=cell(i)
  if reason=="PROJECTION" then
    log("KNOWLEDGE_EVENT type=PROJECTION action=NO_POLICY_CHANGE confidence=GEOMETRY")
    return
  elseif reason=="PASS_NO_SLOT" then
    log("KNOWLEDGE_EVENT type=PASS action=NO_POLICY_CHANGE confidence=NO_FREE_LANE")
    return
  end
  c.frozen=false
  c.cleanStreak=0
  if reason=="SPEED" then
    c.speed=math.max(0.72,c.speed*0.94)
  elseif reason=="TURN_IN" or reason=="LINE" then
    c.turn=math.max(0.72,c.turn*0.94)
  elseif reason=="TRACTION" then
    c.throttle=math.max(0.65,c.throttle*0.90)
  elseif reason=="PASS" then
    c.pass=math.min(42,c.pass+3.0)
  end
  c.failure=(c.failure or 0)+1
  totalEvents=totalEvents+1;totalFailure=totalFailure+1
  dirty=true
  if reason=="PASS" then
    p.learningKnowledgeCell=nil;p.learningKnowledgeReason=nil
  else
    p.learningKnowledgeCell=i;p.learningKnowledgeReason=reason
  end
  log("KNOWLEDGE_CORRECTION reason=%s cell=%d speed=%.3f turn=%.3f throttle=%.3f pass=%.1f failures=%d",
    reason,i,c.speed,c.turn,c.throttle,c.pass,c.failure)
end
function K.success(p,requested)
  if not p then return end
  local speed=math.max(0,num(p.learningSpeed,0))
  local curvature=math.abs(num(p.pathCurvature,num(p.roadCurvature0,0)))
  local currentIndex=index(curvature,speed,num(p.lateralAccelLimit,12),p.brakeAccelEstimate)
  local reason=requested or p.learningKnowledgeReason
  local i=currentIndex
  local validatedPrior=false
  if reason=="PASS" then
    i=p.learningPassKnowledgeCell or currentIndex
  elseif reason and p.learningKnowledgeCell then
    if comparable(currentIndex,p.learningKnowledgeCell) then
      i=p.learningKnowledgeCell;validatedPrior=true
    else reason=nil end
  end
  local c=cell(i)
  if reason=="PASS" then
    local side=clamp(num(p.overtakeSide,0),-1,1)
    if side~=0 then
      c.passSide=side;c.passSuccess=(c.passSuccess or 0)+1
      c.pass=math.max(18,c.pass-0.5)
      log("KNOWLEDGE_REUSE_RECIPE type=PASS cell=%d side=%d validated=%d anticipation=%.1f",
        i,side,c.passSuccess,c.pass)
    end
  elseif not c.frozen and reason=="SPEED" then c.speed=math.min(1.08,c.speed+0.004)
  elseif not c.frozen and (reason=="TURN_IN" or reason=="LINE") then c.turn=math.min(1.18,c.turn+0.003)
  elseif not c.frozen and reason=="TRACTION" then c.throttle=math.min(1.0,c.throttle+0.003)
  end
  c.success=(c.success or 0)+1
  if reason~="PASS" then
    c.cleanStreak=(c.cleanStreak or 0)+1
    if c.cleanStreak>=3 then
      local oldSpeed=c.speed
      c.speed=math.min(1.08,c.speed+0.0025)
      c.throttle=math.min(1.0,c.throttle+0.0015)
      c.cleanStreak=0
      if c.speed>oldSpeed then
        log("KNOWLEDGE_PACE_PROBE cell=%d speed_factor=%.4f throttle_factor=%.4f",i,c.speed,c.throttle)
      end
    end
  end
  if not c.frozen and c.success>=12 and c.failure<=math.max(1,c.success*0.10) then
    c.frozen=true
    log("KNOWLEDGE_CELL_FROZEN cell=%d successes=%d failures=%d",i,c.success,c.failure or 0)
  end
  totalEvents=totalEvents+1;totalSuccess=totalSuccess+1
  if reason=="PASS" then
    p.learningPassKnowledgeCell=nil;p.learningKnowledgeCell=nil;p.learningKnowledgeReason=nil
  elseif validatedPrior then
    p.learningKnowledgeCell=nil;p.learningKnowledgeReason=nil
  end
  dirty=true
  log("KNOWLEDGE_RECIPE_VALIDATED type=%s cell=%d pass_side=%d speed=%.4f turn=%.4f throttle=%.4f pass=%.1f successes=%d",
    tostring(reason or "CLEAN_DRIVING"),i,c.passSide or 0,c.speed,c.turn,c.throttle,c.pass,c.success)
  log("KNOWLEDGE_VALIDATION result=CLEAN cell=%d reason=%s speed=%.3f turn=%.3f throttle=%.3f pass=%.1f successes=%d",
    i,tostring(reason),c.speed,c.turn,c.throttle,c.pass,c.success)
end
function K.update(dt)
  saveTimer=saveTimer+math.max(0,num(dt,0))
  if saveTimer>=SAVE_INTERVAL then saveTimer=saveTimer-SAVE_INTERVAL;save() end
end
function K.flush() save() end
return K
