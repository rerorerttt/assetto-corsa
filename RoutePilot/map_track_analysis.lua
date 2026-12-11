-- RoutePilot/map_track_analysis.lua
-- Circle-arc track segmentation. Purple is the default; cyan is a complete
-- fitted circular arc; blue is only its calculated braking approach.
local TrackAnalysis = {}

local function clamp(v, lo, hi) return math.max(lo, math.min(hi, v)) end
local function finite(v)
  return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end
local function safe(v, fallback) return finite(v) and v or (fallback or 0) end
local function indexAt(i, n, loop)
  if loop then return ((i - 1) % n) + 1 end
  return clamp(i, 1, n)
end
local function angleDelta(a, b)
  return math.atan2(a.tx * b.tz - a.tz * b.tx, a.tx * b.tx + a.tz * b.tz)
end
local function median(values)
  table.sort(values)
  local n=#values
  if n==0 then return 0 end
  if n%2==1 then return values[(n+1)*0.5] end
  return (values[n*0.5]+values[n*0.5+1])*0.5
end

local function solve3(a, b)
  for col = 1, 3 do
    local pivot = col
    for row = col + 1, 3 do
      if math.abs(a[row][col]) > math.abs(a[pivot][col]) then pivot = row end
    end
    if math.abs(a[pivot][col]) < 1e-10 then return nil end
    a[col], a[pivot] = a[pivot], a[col]
    b[col], b[pivot] = b[pivot], b[col]
    local divisor = a[col][col]
    for j = col, 3 do a[col][j] = a[col][j] / divisor end
    b[col] = b[col] / divisor
    for row = 1, 3 do
      if row ~= col then
        local factor = a[row][col]
        for j = col, 3 do a[row][j] = a[row][j] - factor * a[col][j] end
        b[row] = b[row] - factor * b[col]
      end
    end
  end
  return b
end

-- Least-squares circle fit in a local coordinate frame. A true circular arc
-- keeps one centre/radius over the complete interval; a generic bend does not.
local function fitCircle(route, sampleFn, firstDistance, lastDistance, step)
  if lastDistance - firstDistance < 12.0 then return nil end
  local points, origin = {}, nil
  local d = firstDistance
  while d <= lastDistance + 1e-6 do
    local p = sampleFn(route, d)
    if not p then return nil end
    if not origin then origin = p end
    points[#points + 1] = {x=p.x-origin.x,z=p.z-origin.z,tx=p.tx,tz=p.tz}
    d = d + step
  end
  if #points < 5 then return nil end

  local sx2, sxz, sx, sz2, sz, n = 0,0,0,0,0,#points
  local bx, bz, br = 0,0,0
  for _, p in ipairs(points) do
    local r2 = p.x*p.x + p.z*p.z
    sx2=sx2+p.x*p.x; sxz=sxz+p.x*p.z; sx=sx+p.x
    sz2=sz2+p.z*p.z; sz=sz+p.z
    bx=bx-p.x*r2; bz=bz-p.z*r2; br=br-r2
  end
  local solution = solve3({
    {sx2,sxz,sx},{sxz,sz2,sz},{sx,sz,n}
  }, {bx,bz,br})
  if not solution then return nil end
  local cx, cz, c = -solution[1]*0.5, -solution[2]*0.5, solution[3]
  local radius2 = cx*cx + cz*cz - c
  if radius2 <= 1 then return nil end
  local radius = math.sqrt(radius2)
  local sumSq, maxError = 0, 0
  for _, p in ipairs(points) do
    local error = math.abs(math.sqrt((p.x-cx)^2+(p.z-cz)^2)-radius)
    sumSq=sumSq+error*error
    maxError=math.max(maxError,error)
  end
  local rms=math.sqrt(sumSq/n)
  local signedSweep=0
  for i=2,#points do signedSweep=signedSweep+angleDelta(points[i-1],points[i]) end
  return {
    radius=radius, rms=rms, maxError=maxError,
    centerX=origin.x+cx, centerZ=origin.z+cz,
    sweep=math.abs(signedSweep), sign=signedSweep >= 0 and 1 or -1,
    points=#points
  }
end

local function collectRuns(mask, signs, count, loop)
  local start=1
  if loop then
    for i=1,count do
      local previous=indexAt(i-1,count,true)
      if mask[i]~=mask[previous] or
          (mask[i] and signs[i]~=signs[previous]) then start=i; break end
    end
  end
  local runs,cursor,processed={},start,0
  while processed<count do
    local value=mask[cursor]
    local active,sign=value==true,signs[cursor]
    local indices={}
    while processed<count and mask[cursor]==value and
        (not active or signs[cursor]==sign) do
      indices[#indices+1]=cursor
      cursor=indexAt(cursor+1,count,loop)
      processed=processed+1
    end
    runs[#runs+1]={active=active,sign=sign,indices=indices}
  end
  return runs
end

function TrackAnalysis.cornerSpeed(curvature, lateralAccel, safety)
  local k=math.abs(safe(curvature))
  if k<1e-7 then return math.huge end
  return math.sqrt(math.max(0.1,safe(lateralAccel,10.0))*
    clamp(safe(safety,0.90),0.1,1.0)/k)
end
function TrackAnalysis.brakingSpeed(targetSpeed,distance,brakeDecel)
  return math.sqrt(math.max(0,safe(targetSpeed))^2+
    2.0*math.max(0.1,safe(brakeDecel,8.0))*math.max(0,safe(distance)))
end
function TrackAnalysis.availableBraking(brakeDecel,speed,curvature,lateralAccel)
  local decel=math.max(0.1,safe(brakeDecel,8.0))
  local grip=math.max(0.1,safe(lateralAccel,10.0))
  local demand=safe(speed)^2*math.abs(safe(curvature))
  local use=clamp(demand/grip,0,0.92)
  return decel*math.sqrt(math.max(0.15,1.0-use*use))
end

function TrackAnalysis.build(route,sampleFn,requestedIntervals)
  if not route or type(sampleFn)~="function" then return nil end
  local total=safe(route.total)
  if total<35 then return nil end
  local loop=route.loop==true
  local intervals=clamp(math.floor(safe(requestedIntervals,
    math.floor(total/5+0.5))+0.5),80,2400)
  local count=loop and intervals or intervals+1
  local spacing=total/intervals
  if count<3 or spacing<=0 then return nil end

  -- Display reference envelope only; vehicle control uses per-car estimates.
  local referenceSpeed,referenceGrip,referenceBrake=55.0,12.0,8.5
  local fitHalfWindow=12.0
  local fitStep=math.max(2.0,math.min(4.0,spacing))
  local minRadius,maxRadius=5.0,math.max(280.0,total*2.0)
  local maxRelativeRms,maxRelativePeak=0.012,0.025
  local minArcLength,minArcSweep=18.0,0.42

  local candidate,signs,localRadius={},{},{}
  for i=1,count do
    local d=(i-1)*spacing
    local fit=fitCircle(route,sampleFn,d-fitHalfWindow,d+fitHalfWindow,fitStep)
    local valid=fit and fit.radius>=minRadius and fit.radius<=maxRadius and
      fit.rms<=math.max(0.35,fit.radius*maxRelativeRms) and
      fit.maxError<=math.max(0.8,fit.radius*maxRelativePeak)
    candidate[i]=valid==true
    signs[i]=valid and fit.sign or 0
    localRadius[i]=valid and fit.radius or nil
  end

  local corner,cornerRadius,turnRuns={},{},{}
  for i=1,count do corner[i]=false end
  for _,run in ipairs(collectRuns(candidate,signs,count,loop)) do
    if run.active then
      -- Reject transition windows whose fitted radius has not stabilized yet.
      local radii={}
      for _,idx in ipairs(run.indices) do radii[#radii+1]=localRadius[idx] end
      local typicalRadius=median(radii)
      local stable={}
      for _,idx in ipairs(run.indices) do
        if math.abs(localRadius[idx]-typicalRadius)<=typicalRadius*0.18 then
          stable[#stable+1]=idx
        end
      end
      if #stable>=2 then
        local firstIndex,lastIndex=stable[1],stable[#stable]
        local first=(firstIndex-1)*spacing
        local last=(lastIndex-1)*spacing
        if loop and lastIndex<firstIndex then last=last+total end
        local whole=fitCircle(route,sampleFn,first,last,fitStep)
        local length=last-first
        if whole and length>=minArcLength and whole.sweep>=minArcSweep and
            whole.radius>=minRadius and whole.radius<=maxRadius and
            whole.rms<=math.max(0.35,whole.radius*maxRelativeRms) and
            whole.maxError<=math.max(0.8,whole.radius*maxRelativePeak) then
          -- Extend only while the route remains on this fitted circumference.
          local radialTolerance=math.max(0.20,math.min(0.35,whole.radius*0.0015))
          local refinedFirst,refinedLast=first,last
          local extension=0
          while extension<fitHalfWindow*1.5 do
            local d=refinedFirst-spacing
            if not loop and d<0 then break end
            local p=sampleFn(route,d)
            if not p then break end
            local radial=math.abs(math.sqrt(
              (p.x-whole.centerX)^2+(p.z-whole.centerZ)^2)-whole.radius)
            if radial>radialTolerance then break end
            refinedFirst=d
            extension=extension+spacing
          end
          extension=0
          while extension<fitHalfWindow*1.5 do
            local d=refinedLast+spacing
            if not loop and d>total then break end
            local p=sampleFn(route,d)
            if not p then break end
            local radial=math.abs(math.sqrt(
              (p.x-whole.centerX)^2+(p.z-whole.centerZ)^2)-whole.radius)
            if radial>radialTolerance then break end
            refinedLast=d
            extension=extension+spacing
          end
          local firstMark=math.floor(refinedFirst/spacing)+1
          local lastMark=math.ceil(refinedLast/spacing)+1
          local indices={}
          for j=firstMark,lastMark do
            local idx=indexAt(j,count,loop)
            if not corner[idx] then
              corner[idx]=true
              cornerRadius[idx]=whole.radius
              indices[#indices+1]=idx
            end
          end
          if #indices>0 then
            turnRuns[#turnRuns+1]={
              indices=indices,startDistance=refinedFirst,endDistance=refinedLast,
              length=refinedLast-refinedFirst,radius=whole.radius,
              sweep=whole.sweep,sign=whole.sign,rms=whole.rms
            }
          end
        end
      end
    end
  end

  -- A braking approach belongs to the straight immediately before the arc.
  -- Its length follows the speed drop demanded by that arc's fitted radius.
  local brake={}
  for i=1,count do brake[i]=false end
  for _,turn in ipairs(turnRuns) do
    local entrySpeed=TrackAnalysis.cornerSpeed(
      1.0/turn.radius,referenceGrip,0.90)
    local required=math.max(0,
      (referenceSpeed^2-entrySpeed^2)/(2.0*referenceBrake))
    required=required*1.08
    if loop then required=math.min(required,total*0.45) end
    local travelled=0
    local cursor=math.floor((turn.startDistance-0.001)/spacing)+1
    while travelled<required and travelled<total do
      if loop then cursor=indexAt(cursor,count,true)
      elseif cursor<1 then break end
      if corner[cursor] then break end
      brake[cursor]=true
      travelled=travelled+spacing
      cursor=cursor-1
    end
  end

  local mapKind,points,targetSpeed={}, {}, {}
  for i=1,count do
    if corner[i] then
      mapKind[i]="CORNER"
      targetSpeed[i]=TrackAnalysis.cornerSpeed(
        1.0/math.max(minRadius,safe(localRadius[i],minRadius)),
        referenceGrip,0.90)
    elseif brake[i] then
      mapKind[i]="BRAKE"
      targetSpeed[i]=referenceSpeed
    else
      mapKind[i]="STRAIGHT"
      targetSpeed[i]=referenceSpeed
    end
    local p=sampleFn(route,(i-1)*spacing)
    points[i]={x=safe(p and p.x),z=safe(p and p.z),kind=mapKind[i],sectionId=0}
  end

  local sections,sectionId={},{}
  local runs=collectRuns(mapKind,nil,count,loop)
  for _,run in ipairs(runs) do
    local indices=run.indices
    local first=indices[1]
    local id=#sections+1
    local peak=0
    for _,j in ipairs(indices) do
      peak=math.max(peak,cornerRadius[j] and 1.0/cornerRadius[j] or 0)
      sectionId[j]=id
      points[j].sectionId=id
    end
    sections[#sections+1]={
      id=id,kind=mapKind[first],startDistance=(first-1)*spacing,
      endDistance=(indices[#indices]-1)*spacing,length=#indices*spacing,
      peakCurvature=peak
    }
  end

  local counts={STRAIGHT=0,CORNER=0,BRAKE=0}
  for i=1,count do counts[mapKind[i]]=counts[mapKind[i]]+1 end
  return {
    count=count,spacing=spacing,total=total,loop=loop,
    corner=corner,brake=brake,kind=mapKind,mapKind=mapKind,
    points=points,sectionId=sectionId,sections=sections,counts=counts,
    targetSpeed=targetSpeed,turnRuns=turnRuns,
    referenceSpeed=referenceSpeed,referenceGrip=referenceGrip,
    referenceBrake=referenceBrake
  }
end

return TrackAnalysis
