-- App-owned map and world-line presentation.
-- This module draws UI/3D overlays only; it never mutates vehicle controls.
local function create(ctx)
  assert(type(ctx) == "table" and ctx.state and ctx.CFG,
    "MapView requires state and CFG")
  local state, CFG = ctx.state, ctx.CFG
  local isModeActive, isCarOvertaking = ctx.isModeActive, ctx.isCarOvertaking
  local getDriftRoute = ctx.getDriftRoute
  local clamp, lerp, flatDist, normalize2 = ctx.clamp, ctx.lerp, ctx.flatDist, ctx.normalize2
  local segmentCount, segEnd, findNearestSeg = ctx.segmentCount, ctx.segEnd, ctx.findNearestSeg
  local boundsAt = ctx.boundsAt
  local writeLog, flushLog = ctx.writeLog, ctx.flushLog
  local okMapTrackAnalysis, MapTrackAnalysis = pcall(require, "track_analysis")
  if not okMapTrackAnalysis or type(MapTrackAnalysis) ~= "table" or
      type(MapTrackAnalysis.build) ~= "function" then
    MapTrackAnalysis = nil
  end
  local okMapRouteGeometry, MapRouteGeometry = pcall(require, "route_geometry")
  if not okMapRouteGeometry or type(MapRouteGeometry) ~= "table" or
      type(MapRouteGeometry.build) ~= "function" or type(MapRouteGeometry.sample) ~= "function" then
    MapRouteGeometry = nil
  end

local function drawThickBoundaryLine(a,b,color,width)
  local dx,dz=b.x-a.x,b.z-a.z
  local length=math.sqrt(dx*dx+dz*dz)
  if length<0.015 then return end
  local px,pz=-dz/length*width*0.5,dx/length*width*0.5
  render.quad(
    vec3(a.x+px,a.y,a.z+pz),
    vec3(b.x+px,b.y,b.z+pz),
    vec3(b.x-px,b.y,b.z-pz),
    vec3(a.x-px,a.y,a.z-pz),
    color,nil,true)
end

local function boundaryNodeIndex(index,count)
  if state.loopRoute then return ((index-1)%count)+1 end
  return clamp(index,1,count)
end

-- Cache physical asphalt heights by route point and side. Raycasts run only
-- when a point is new or its position changes, never on every render frame.
local function trackSurfacePoint(cacheSide,index,x,referenceY,z)
  local key=cacheSide..":"..tostring(index)
  local cached=state.surfacePointCache[key]
  if cached and math.abs(cached.x-x)<0.02 and math.abs(cached.z-z)<0.02
      and math.abs(cached.referenceY-referenceY)<0.20 then
    return vec3(x,cached.y,z)
  end

  local surfaceY=referenceY+0.05
  if physics and physics.raycastTrack then
    local hitPoint=vec3()
    local ok,distance=pcall(physics.raycastTrack,
      vec3(x,referenceY+2.0,z),vec3(0,-1,0),6.0,hitPoint,false,false)
    if ok and type(distance)=="number" and distance>=0 then
      surfaceY=hitPoint.y+0.15
    end
  end
  state.surfacePointCache[key]={
    x=x,z=z,referenceY=referenceY,y=surfaceY}
  return vec3(x,surfaceY,z)
end

local function getCenterLinePoint(index)
  local node=state.nodes[index]
  return trackSurfacePoint("center",index,node.x,node.y+0.05,node.z)
end

local function getBoundaryPoint(index,side)
  local count=#state.nodes
  local i=boundaryNodeIndex(index,count)
  local previous=state.nodes[boundaryNodeIndex(i-1,count)]
  local current=state.nodes[i]
  local following=state.nodes[boundaryNodeIndex(i+1,count)]
  local tx,tz=normalize2(following.x-previous.x,following.z-previous.z)
  if flatDist(previous,following)<0.001 then
    tx,tz=normalize2(following.x-current.x,following.z-current.z)
  end
  local left,right=boundsAt(i)
  local offset=side=="left" and left or right
  local x,z=current.x-tz*offset,current.z+tx*offset
  return trackSurfacePoint(side,i,x,current.y+0.05,z)
end

local function catmullRomPoint(p0,p1,p2,p3,t)
  local t2,t3=t*t,t*t*t
  local function axis(a,b,c,d)
    return 0.5*((2*b)+(-a+c)*t+(2*a-5*b+4*c-d)*t2+(-a+3*b-3*c+d)*t3)
  end
  return vec3(
    axis(p0.x,p1.x,p2.x,p3.x),
    axis(p0.y,p1.y,p2.y,p3.y),
    axis(p0.z,p1.z,p2.z,p3.z))
end

local function boundaryTurnAngle(a,b,c)
  local ax,az=normalize2(b.x-a.x,b.z-a.z)
  local bx,bz=normalize2(c.x-b.x,c.z-b.z)
  return math.acos(clamp(ax*bx+az*bz,-1.0,1.0))
end

local function drawSmoothBoundarySegment(index,nextIndex,side,color,width)
  local p0=getBoundaryPoint(index-1,side)
  local p1=getBoundaryPoint(index,side)
  local p2=getBoundaryPoint(nextIndex,side)
  local p3=getBoundaryPoint(nextIndex+1,side)
  local angle=math.max(boundaryTurnAngle(p0,p1,p2),
    boundaryTurnAngle(p1,p2,p3))
  -- A straight section needs only one quad; subdivisions increase only where
  -- the local heading changes, keeping tight corners smoothly rounded.
  local steps=clamp(math.ceil(angle/(5.0*math.pi/180)),1,6)
  local previous=p1
  for step=1,steps do
    local t=step/steps
    local point=catmullRomPoint(p0,p1,p2,p3,t)
    -- Cubic Y can overshoot on crests and dips; keep height linear and
    -- raycast intermediate curve samples onto the actual road surface.
    point.y=lerp(p1.y,p2.y,t)
    if step<steps then
      point=trackSurfacePoint(side..":curve:"..steps..":"..step,
        index,point.x,point.y,point.z)
    else
      point=p2
    end
    drawThickBoundaryLine(previous,point,color,width)
    previous=point
  end
end

-- Turn groups retain the original RoutePilot corner classifier and marker geometry.
-- Progress metadata below is used only to select which groups are allowed to render.
local OUTER_ARROW_SPACING=1.85
local OUTER_ARROW_HALF_LENGTH=0.80
local OUTER_ARROW_HALF_HEIGHT=1.10
local OUTER_ARROW_GROUND_LIFT=1.60
local OUTER_ARROW_GROUP_GAP=15.0

-- Hide only a farther group whose arrows physically overlap a nearer group
-- while pointing in the opposite direction. Nearby route groups are never
-- discarded by a count or distance quota.
-- Reject route sections whose forward arrow direction is opposite to the
-- direction of the route segment currently acquired under the car.
local OUTER_ARROW_REVERSE_DIRECTION_DOT=-0.5
local OUTER_ARROW_PASSED_TAIL=45.0

local function getArrowRouteMetrics()
  local count=#state.nodes
  local middle=math.max(1,math.floor(count*0.5))
  local first=count>0 and state.nodes[1] or nil
  local mid=count>0 and state.nodes[middle] or nil
  local last=count>0 and state.nodes[count] or nil
  local cached=state.arrowRouteMetrics
  if cached and cached.count==count and cached.loop==state.loopRoute
      and first and mid and last
      and cached.firstX==first.x and cached.firstZ==first.z
      and cached.middleX==mid.x and cached.middleZ==mid.z
      and cached.lastX==last.x and cached.lastZ==last.z then
    return cached
  end

  local segmentTotal=state.loopRoute and count or math.max(0,count-1)
  local cumulative,lengths={},{}
  local total=0.0
  for index=1,segmentTotal do
    cumulative[index]=total
    local nextIndex=index<count and index+1 or 1
    local length=flatDist(state.nodes[index],state.nodes[nextIndex])
    lengths[index]=length
    total=total+length
  end
  -- In a loop, cumulative[count] is the start of the final segment and was
  -- already written inside the loop. Only open routes need the terminal value.
  if not state.loopRoute then cumulative[count]=total end

  cached={
    count=count,segmentTotal=segmentTotal,loop=state.loopRoute,
    cumulative=cumulative,lengths=lengths,total=total,
    firstX=first and first.x or 0,firstZ=first and first.z or 0,
    middleX=mid and mid.x or 0,middleZ=mid and mid.z or 0,
    lastX=last and last.x or 0,lastZ=last and last.z or 0,
  }
  state.arrowRouteMetrics=cached
  return cached
end

local function buildOuterCornerArrowGroups(metrics)
  local groups={}
  local active=nil
  local previousNext=nil

  local function finishGroup()
    if active and #active.markers>0 then groups[#groups+1]=active end
    active=nil
  end

  -- Build world-space arrow geometry from the complete route exactly once
  -- per route revision. Sampling a moving visibility window made arrows slide.
  for index=1,metrics.segmentTotal do
    local nextIndex=index<metrics.count and index+1
      or (metrics.loop and 1 or nil)
    local previousIndex=index>1 and index-1
      or (metrics.loop and metrics.count or nil)
    local segmentStartDistance=metrics.cumulative[index] or 0.0

    if previousNext and index~=previousNext then
      finishGroup()
    end

    if previousIndex and nextIndex then
      local previous=state.nodes[previousIndex]
      local current=state.nodes[index]
      local following=state.nodes[nextIndex]
      local ax,az=normalize2(current.x-previous.x,current.z-previous.z)
      local bx,bz=normalize2(following.x-current.x,following.z-current.z)
      local cross=ax*bz-az*bx
      local dot=clamp(ax*bx+az*bz,-1.0,1.0)
      local turn=math.acos(dot)
      local segmentLength=metrics.lengths[index] or 0.0
      local averageLength=math.max(0.1,
        (flatDist(previous,current)+segmentLength)*0.5)
      local curvature=turn/averageLength
      local sign=cross>=0 and 1 or -1
      local isCorner=turn>=0.0025 and curvature>=0.0008
        and segmentLength>0.05

      if isCorner then
        if active and (active.sign~=sign
            or active.gapDistance>OUTER_ARROW_GROUP_GAP) then
          finishGroup()
        end
        if not active then
          active={
            sign=sign,
            markers={},
            distanceUntilMarker=OUTER_ARROW_SPACING,
            gapDistance=0.0,
            firstIndex=index,
            lastIndex=nextIndex,
            startDistance=segmentStartDistance,
            endDistance=segmentStartDistance,
            peakCurvature=curvature,
            peakIndex=index,
            key=string.format("%d:%d",index,sign),
          }
        end
        active.lastIndex=nextIndex
        active.gapDistance=0.0
        active.endDistance=segmentStartDistance+segmentLength
        if curvature>active.peakCurvature then
          active.peakCurvature=curvature
          active.peakIndex=index
          active.key=string.format("%d:%d",index,active.sign)
        end

        local side=sign>0 and "left" or "right"
        local edgeA=getBoundaryPoint(index,side)
        local edgeB=getBoundaryPoint(nextIndex,side)
        local edgeTX,edgeTZ=normalize2(edgeB.x-edgeA.x,edgeB.z-edgeA.z)
        if edgeTX*bx+edgeTZ*bz<0 then
          edgeTX,edgeTZ=-edgeTX,-edgeTZ
        end

        local edgeLength=flatDist(edgeA,edgeB)
        if edgeLength>0.05 then
          while active.distanceUntilMarker<edgeLength do
            local markerDistance=math.max(0.0,active.distanceUntilMarker)
            local t=clamp(markerDistance/edgeLength,0.0,0.999)
            local x=lerp(edgeA.x,edgeB.x,t)
            local z=lerp(edgeA.z,edgeB.z,t)
            local y=lerp(edgeA.y,edgeB.y,t)
            active.markers[#active.markers+1]={
              point=vec3(x,y,z),tx=edgeTX,tz=edgeTZ}
            active.distanceUntilMarker=
              active.distanceUntilMarker+OUTER_ARROW_SPACING
          end
          active.distanceUntilMarker=
            active.distanceUntilMarker-edgeLength
        end
      elseif active then
        local nextGapDistance=active.gapDistance+segmentLength
        if nextGapDistance>OUTER_ARROW_GROUP_GAP then
          finishGroup()
        else
          -- A small straight section belongs to the same corner group.
          -- Extend its end distance as well, so the arrows are not released
          -- while the car is still completing that connected turn.
          active.lastIndex=nextIndex
          active.gapDistance=nextGapDistance
          active.endDistance=segmentStartDistance+segmentLength
        end
      end
    else
      finishGroup()
    end

    -- Keep loop seam groups separate so their route-distance intervals
    -- remain monotonic and can be placed in the correct lap by the selector.
    if metrics.loop and index==metrics.count then
      finishGroup()
      previousNext=nil
    else
      previousNext=nextIndex
    end
  end

  finishGroup()
  return groups
end

local function routeGapToCornerGroup(group,progressDistance,metrics)
  local startDistance=group.startDistance or
    (metrics.cumulative[group.firstIndex] or 0.0)
  local endDistance=group.endDistance or
    (metrics.cumulative[group.lastIndex] or startDistance)
  local endGap=endDistance-progressDistance
  local isCurrent=progressDistance>=startDistance
    and progressDistance<=endDistance

  if isCurrent then return 0.0,true,endGap end

  local gap=startDistance-progressDistance
  if gap<0.0 then
    if metrics.loop and metrics.total>0.001 then
      -- The group is behind on this lap; its next occurrence is one lap ahead.
      gap=gap+metrics.total
    else
      return math.huge,false,endGap
    end
  end
  return gap,false,endGap
end

local function buildArrowGroupDirections(groups)
  -- A group can contain many markers along a curved section. Its mean tangent
  -- describes the direction in which that complete section is travelled.
  -- This is cached with the static arrow geometry, not recalculated per frame.
  for _,group in ipairs(groups) do
    local directionX,directionZ=0.0,0.0
    for _,marker in ipairs(group.markers or {}) do
      directionX=directionX+marker.tx
      directionZ=directionZ+marker.tz
    end
    local magnitude=math.sqrt(directionX*directionX+directionZ*directionZ)
    if magnitude<0.001 then
      local index=group.peakIndex or group.firstIndex
      local a=index and state.nodes[index] or nil
      local b=index and segEnd(index) or nil
      if a and b then
        directionX,directionZ=normalize2(b.x-a.x,b.z-a.z)
      else
        directionX,directionZ=0.0,0.0
      end
    else
      directionX=directionX/magnitude
      directionZ=directionZ/magnitude
    end
    group.routeDirectionX=directionX
    group.routeDirectionZ=directionZ
  end
end

local function selectPathCornerGroups(groups,focusSegment,focusT,metrics)
  local candidates={}
  local previous=state.arrowVisibleGroupKeys or {}
  local nextVisible={}
  local focusStart=state.nodes[focusSegment]
  local focusEnd=segEnd(focusSegment)
  local focusTX,focusTZ=normalize2(
    focusEnd.x-focusStart.x,focusEnd.z-focusStart.z)
  local segmentLength=metrics.lengths[focusSegment]
    or flatDist(focusStart,focusEnd)
  local progressDistance=(metrics.cumulative[focusSegment] or 0.0)
    +segmentLength*clamp(focusT or 0.0,0.0,1.0)

  for _,group in ipairs(groups) do
    local gap,isCurrent,endGap=routeGapToCornerGroup(
      group,progressDistance,metrics)
    local wasVisible=previous[group.key]==true
    local directionDot=(group.routeDirectionX or focusTX)*focusTX
      +(group.routeDirectionZ or focusTZ)*focusTZ
    local isOppositeDirection=
      directionDot<=OUTER_ARROW_REVERSE_DIRECTION_DOT

    -- The current/previously entered section is never dropped before its end.
    -- New sections are admitted only when they travel in the same general
    -- direction as the currently acquired route segment.
    if wasVisible and endGap>=-OUTER_ARROW_PASSED_TAIL then
      candidates[#candidates+1]={
        group=group,gap=isCurrent and 0.0 or math.max(0.0,gap),
        locked=true,
      }
    elseif isCurrent then
      candidates[#candidates+1]={
        group=group,gap=0.0,locked=true,
      }
    elseif not isOppositeDirection and gap<math.huge then
      candidates[#candidates+1]={
        group=group,gap=gap,locked=false,
      }
    end
  end

  table.sort(candidates,function(a,b)
    return a.gap<b.gap
  end)

  -- No proximity or overlap test: the only rejected groups are those
  -- facing against the currently travelled route direction.
  local selected={}
  for _,candidate in ipairs(candidates) do
    selected[#selected+1]=candidate.group
    nextVisible[candidate.group.key]=true
  end

  state.arrowVisibleGroupKeys=nextVisible
  return selected
end

local function makeChevronQuads(marker,width)
  local tx,tz=marker.tx,marker.tz
  local ground=marker.point
  local centerY=ground.y+OUTER_ARROW_GROUND_LIFT

  local function segmentNormal(a,b)
    local ds=b.s-a.s
    local dy=b.y-a.y
    local length=math.sqrt(ds*ds+dy*dy)
    return -dy/length,ds/length
  end
  local a={s=-OUTER_ARROW_HALF_LENGTH,y=OUTER_ARROW_HALF_HEIGHT}
  local b={s= OUTER_ARROW_HALF_LENGTH,y=0}
  local c={s=-OUTER_ARROW_HALF_LENGTH,y=-OUTER_ARROW_HALF_HEIGHT}
  local n1s,n1y=segmentNormal(a,b)
  local n2s,n2y=segmentNormal(b,c)
  local miterS,miterY=n1s+n2s,n1y+n2y
  local miterDot=miterS*n1s+miterY*n1y
  if math.abs(miterDot)<0.001 then return nil end
  local miterScale=(width*0.5)/miterDot
  local os,oy=miterS*miterScale,miterY*miterScale

  local function worldPoint(s,y,offsetSign)
    return vec3(
      ground.x+tx*(s+os*offsetSign),
      centerY+y+oy*offsetSign,
      ground.z+tz*(s+os*offsetSign))
  end
  local function makeQuad(aS,aY,bS,bY)
    return {
      worldPoint(aS,aY,1),
      worldPoint(bS,bY,1),
      worldPoint(bS,bY,-1),
      worldPoint(aS,aY,-1),
    }
  end

  return {
    makeQuad(a.s,a.y,b.s,b.y),
    makeQuad(b.s,b.y,c.s,c.y),
  }
end

local function drawVerticalChevron(marker,color)
  local quads=marker.quads
  if not quads then return end
  render.quad(quads[1][1],quads[1][2],quads[1][3],quads[1][4],
    color,nil,true)
  render.quad(quads[2][1],quads[2][2],quads[2][3],quads[2][4],
    color,nil,true)
end

-- 3D WORLD LINES.
-- Recording: only existing nodes within 8 m back .. 30 m ahead of the player
-- (data is written only under the car; the loop segment is never shown far).
-- Finished track ("Показать линии"): the whole route at long distance.
render.on('main.track.transparent', function()
  local n=#state.nodes
  if n<2 then return end
  local isRec=state.recLine or state.recBounds
  if not (state.showWorldLines or state.showBounds or isRec) then return end
  local ok=pcall(function()
    local player=ac.getCar(0)
    if not player then return end
    -- Match v0.38 world-line depth and visibility behavior.
    render.setDepthMode(render.DepthMode.ReadOnlyLessEqual)
    local YELLOW=rgbm(1.0,0.85,0.0,1)
    local RED=rgbm(0.6,0.05,0.05,1)
    local seg=select(1,findNearestSeg(player.position,1))
    local fromI,toI=1,n
    if isRec then
      fromI=seg; toI=seg
      local dist=0
      local i=seg
      while dist<CFG.PREVIEW_AHEAD do
        local nextIndex=i<n and i+1 or (state.loopRoute and 1 or nil)
        if not nextIndex then break end
        dist=dist+flatDist(state.nodes[i],state.nodes[nextIndex])
        i=nextIndex; toI=i
        if i==seg then break end
      end
      local j=seg
      local back=0
      while back<CFG.PREVIEW_BACK do
        local prev=j>1 and j-1 or (state.loopRoute and n or nil)
        if not prev then break end
        back=back+flatDist(state.nodes[prev],state.nodes[j])
        j=prev; fromI=prev
      end
    end
    local count=0
    local maxSteps=segmentCount()
    local visibleBoundaryIndices=state.showBounds and {} or nil
    local i2=fromI
    while count<maxSteps do
      local nextIndex=i2<n and i2+1 or (state.loopRoute and 1 or nil)
      if not nextIndex then break end
      count=count+1
      local node=state.nodes[i2]
      local nx=state.nodes[nextIndex]
      local segmentVisible=isRec or flatDist(player.position,node)<CFG.DRAW_RANGE
      if segmentVisible then
        if visibleBoundaryIndices then
          visibleBoundaryIndices[#visibleBoundaryIndices+1]=i2
        end
        if isRec or state.showWorldLines then
          render.debugLine(getCenterLinePoint(i2),getCenterLinePoint(nextIndex),YELLOW)
        end
        if not state.showBounds and (isRec or state.showWorldLines) then
          local leftA=getBoundaryPoint(i2,"left")
          local leftB=getBoundaryPoint(nextIndex,"left")
          local rightA=getBoundaryPoint(i2,"right")
          local rightB=getBoundaryPoint(nextIndex,"right")
          render.debugLine(leftA,leftB,RED)
          render.debugLine(rightA,rightB,RED)
        end
      end
      if i2==toI then break end
      i2=nextIndex
    end
    if state.showBounds then
      local arrowHeading=player.look
      local velocity=player.velocity
      if velocity and velocity.x*velocity.x+velocity.z*velocity.z>16.0 then
        arrowHeading=velocity
      end
      -- Use the same nearest-segment acquisition as the working 0.46 renderer.
      local arrowFocusSegment,arrowFocusT=findNearestSeg(
        player.position,state.arrowFocusSegment or 1,nil,arrowHeading,true)
      state.arrowFocusSegment=arrowFocusSegment

      local arrowMetrics=getArrowRouteMetrics()
      local outerCornerGroups={}
      if arrowMetrics.segmentTotal>0 then
        -- Static markers are built once and reused; only the nearest route
        -- segment and the small distance queue are evaluated each frame.
        if state.arrowCornerGroupsMetrics~=arrowMetrics then
          local allGroups=buildOuterCornerArrowGroups(arrowMetrics)
          buildArrowGroupDirections(allGroups)
          for _,group in ipairs(allGroups) do
            for _,marker in ipairs(group.markers) do
              marker.quads=makeChevronQuads(marker,0.36)
            end
          end
          state.arrowCornerGroups=allGroups
          state.arrowCornerGroupsMetrics=arrowMetrics
        end
        outerCornerGroups=selectPathCornerGroups(
          state.arrowCornerGroups or {},arrowFocusSegment,arrowFocusT,
          arrowMetrics)
      end
      local function drawBoundaryPass(color)
        for visibleIndex=1,#visibleBoundaryIndices do
          local boundaryIndex=visibleBoundaryIndices[visibleIndex]
          local boundaryNext=boundaryIndex<n and boundaryIndex+1
            or (state.loopRoute and 1 or nil)
          if boundaryNext then
            drawSmoothBoundarySegment(boundaryIndex,boundaryNext,"left",color,0.36)
            drawSmoothBoundarySegment(boundaryIndex,boundaryNext,"right",color,0.36)
          end
        end
        for groupIndex=1,#outerCornerGroups do
          local group=outerCornerGroups[groupIndex]
          for arrowIndex=1,#group.markers do
            drawVerticalChevron(group.markers[arrowIndex],color)
          end
        end
      end

      -- Keep the boundary visibly lit, while using a restrained HDR multiplier.
      -- In rgbm, the fourth component is brightness (not only alpha); feeding
      -- the old 0..100 slider value directly into BlendAdd caused extreme glare.
      render.setBlendMode(render.BlendMode.OpaqueForced)
      drawBoundaryPass(rgbm(state.boundsColor.r*0.18,
        state.boundsColor.g*0.18,state.boundsColor.b*0.18,1.0))
      local effectiveGlow=clamp(state.boundsGlow,0.0,100.0)*0.01
      if effectiveGlow>0 then
        render.setBlendMode(render.BlendMode.BlendAdd)
        drawBoundaryPass(rgbm(state.boundsColor.r,state.boundsColor.g,
          state.boundsColor.b,effectiveGlow))
      end
      render.setBlendMode(render.BlendMode.AlphaBlend)
    end
    render.setDepthMode(render.DepthMode.Normal)
  end)
  if not ok then
    render.setBlendMode(render.BlendMode.AlphaBlend)
    render.setDepthMode(render.DepthMode.Normal)
    writeLog("DRAW3D_ERROR"); flushLog()
  end
end)

-- MAP: window-local coords (comfy_map pattern). Bigger scale, thick lines,
-- bounds with a minimum offset so they never merge with the AI line.
local mapSectionCache = {nodes=nil,count=-1,loopRoute=nil,analysis=nil}
local function getMapTrackAnalysis()
  if not MapTrackAnalysis or not MapRouteGeometry or state.recLine or #state.nodes<3 then
    return nil
  end
  local count=#state.nodes
  if mapSectionCache.nodes~=state.nodes or mapSectionCache.count~=count or
      mapSectionCache.loopRoute~=state.loopRoute then
    local geometry=MapRouteGeometry.build(state.nodes,state.loopRoute,8)
    local analysis=nil
    if geometry then
      local intervals=clamp(math.floor((geometry.total or 0)/8.0+0.5),80,1800)
      analysis=MapTrackAnalysis.build(geometry,MapRouteGeometry.sample,intervals)
    end
    mapSectionCache={nodes=state.nodes,count=count,loopRoute=state.loopRoute,analysis=analysis}
  end
  return mapSectionCache.analysis
end

local function computeMapBounds()
  local minX,maxX,minZ,maxZ=math.huge,-math.huge,math.huge,-math.huge
  for i=1,#state.nodes do
    local nd=state.nodes[i]
    local l,r=boundsAt(i)
    local b=segEnd(i)
    if not b then
      local prev=state.nodes[i-1]
      b={x=nd.x+(nd.x-prev.x),z=nd.z+(nd.z-prev.z)}
    end
    local lx,lz=normalize2(b.x-nd.x,b.z-nd.z)
    local pts={
      {x=nd.x-lz*l,z=nd.z+lx*l},
      {x=nd.x-lz*r,z=nd.z+lx*r},
    }
    for _,q in ipairs(pts) do
      if q.x<minX then minX=q.x end
      if q.x>maxX then maxX=q.x end
      if q.z<minZ then minZ=q.z end
      if q.z>maxZ then maxZ=q.z end
    end
  end
  if minX==math.huge then return nil end
  return {minX=minX,maxX=maxX,minZ=minZ,maxZ=maxZ}
end
local function drawMapInRect(q0,q1)
  local b=computeMapBounds()
  if not b then return end
  ui.drawRectFilled(q0,q1,rgbm(0.08,0.08,0.10,1),4)
  ui.drawRect(q0,q1,rgbm(0.3,0.3,0.35,1),4)
  local spanX=math.max(1,b.maxX-b.minX)+CFG.MAP_PAD*2
  local spanZ=math.max(1,b.maxZ-b.minZ)+CFG.MAP_PAD*2
  local scale=math.min((q1.x-q0.x)/spanX,(q1.y-q0.y)/spanZ)
  local cx=(b.minX+b.maxX)*0.5
  local cz=(b.minZ+b.maxZ)*0.5
  local mx=(q0.x+q1.x)*0.5
  local my=(q0.y+q1.y)*0.5
  local function segVisible(x1,y1,x2,y2)
    return not (x1<q0.x and x2<q0.x) and not (x1>q1.x and x2>q1.x)
      and not (y1<q0.y and y2<q0.y) and not (y1>q1.y and y2>q1.y)
  end
  local n=#state.nodes
  local minOff=CFG.MAP_MIN_OFFSET
  -- Keep the original v0.38 map boundaries visible regardless of the
  -- 3D "Большие границы" toggle.
  for pass=1,2 do
    local prev
    for i=1,n do
      local node=state.nodes[i]
      local nxt=segEnd(i)
      if not nxt then
        local prevNode=state.nodes[i-1]
        nxt={x=node.x+(node.x-prevNode.x),z=node.z+(node.z-prevNode.z)}
      end
      local lx,lz=normalize2(nxt.x-node.x,nxt.z-node.z)
      local l,r=boundsAt(i)
      local off=(pass==1) and l or r
      if math.abs(off)*scale<minOff then
        off=(off>=0 and 1 or -1)*(minOff/math.max(scale,0.0001))
      end
      local px,pz=node.x-lz*off,node.z+lx*off
      local sx=mx+(px-cx)*scale
      local sy=my+(pz-cz)*scale
      if prev and segVisible(prev.x,prev.y,sx,sy) then
        ui.drawLine(prev,vec2(sx,sy),rgbm(0.55,0.05,0.05,1),3)
      end
      prev=vec2(sx,sy)
    end
    if state.loopRoute and n>=3 then
      local node=state.nodes[n]
      local nxt=state.nodes[1]
      local lx,lz=normalize2(nxt.x-node.x,nxt.z-node.z)
      local l,r=boundsAt(n)
      local off=(pass==1) and l or r
      if math.abs(off)*scale<minOff then
        off=(off>=0 and 1 or -1)*(minOff/math.max(scale,0.0001))
      end
      local first=state.nodes[1]
      local firstL,firstR=boundsAt(1)
      local endOff=(pass==1) and firstL or firstR
      if math.abs(endOff)*scale<minOff then
        endOff=(endOff>=0 and 1 or -1)*(minOff/math.max(scale,0.0001))
      end
      local px=mx+(node.x-lz*off-cx)*scale
      local py=my+(node.z+lx*off-cz)*scale
      local ex=mx+(nxt.x-lz*endOff-cx)*scale
      local ey=my+(nxt.z+lx*endOff-cz)*scale
      if segVisible(px,py,ex,ey) then
        ui.drawLine(vec2(px,py),vec2(ex,ey),rgbm(0.55,0.05,0.05,1),3)
      end
    end
  end
  -- AI line: yellow, thick
  do
    local prev=vec2(mx+(state.nodes[1].x-cx)*scale,my+(state.nodes[1].z-cz)*scale)
    for i=2,n do
      local sx=mx+(state.nodes[i].x-cx)*scale
      local sy=my+(state.nodes[i].z-cz)*scale
      if segVisible(prev.x,prev.y,sx,sy) then
        ui.drawLine(prev,vec2(sx,sy),rgbm(1.0,0.85,0.0,0.95),3)
      end
      prev=vec2(sx,sy)
    end
    if state.loopRoute then
      local first=vec2(mx+(state.nodes[1].x-cx)*scale,my+(state.nodes[1].z-cz)*scale)
      if segVisible(prev.x,prev.y,first.x,first.y) then
        ui.drawLine(prev,first,rgbm(1.0,0.85,0.0,0.95),3)
      end
    end
  end
  -- Colored map-only section overlay from the 2.4 classifier.
  if state.selectedMode=="Race" and not isModeActive("Drift") and not isModeActive("Armageddon") then
    local analysis=getMapTrackAnalysis()
    local points=analysis and analysis.points
    if points and #points>=2 then
      local colors={
        STRAIGHT=rgbm(0.66,0.22,0.95,1.0),
        CORNER=rgbm(0.0,0.82,1.0,1.0),
        BRAKE=rgbm(0.10,0.28,1.0,1.0)
      }
      local previous=nil
      for i=1,#points do
        local point=points[i]
        local current=vec2(mx+(point.x-cx)*scale,my+(point.z-cz)*scale)
        if previous and segVisible(previous.pos.x,previous.pos.y,current.x,current.y) then
          ui.drawLine(previous.pos,current,colors[previous.kind] or colors.STRAIGHT,5)
        end
        previous={pos=current,kind=point.kind}
      end
      if analysis.loop and previous then
        local firstPoint=points[1]
        local first=vec2(mx+(firstPoint.x-cx)*scale,my+(firstPoint.z-cz)*scale)
        if segVisible(previous.pos.x,previous.pos.y,first.x,first.y) then
          ui.drawLine(previous.pos,first,colors[previous.kind] or colors.STRAIGHT,5)
        end
      end
    end
  end
  -- Drift path preview: decimated for a bounded UI cost, never drawn in
  -- the per-frame 3D render callback.
  if isModeActive("Drift") then
    local driftRoute=getDriftRoute and getDriftRoute()
    local points=driftRoute and driftRoute.generatedPoints
    if points and #points>=2 then
      local stride=math.max(1,math.ceil(#points/600))
      local prev=nil
      for i=1,#points do
        if i==1 or i%stride==0 or i==#points then
          local p=points[i]
          local sx=mx+(p.x-cx)*scale
          local sy=my+(p.z-cz)*scale
          if prev and segVisible(prev.x,prev.y,sx,sy) then
            ui.drawLine(prev,vec2(sx,sy),rgbm(0.0,0.85,1.0,0.95),2)
          end
          prev=vec2(sx,sy)
        end
      end
      local last=points[#points]
      local first=points[1]
      local lx=mx+(last.x-cx)*scale
      local ly=my+(last.z-cz)*scale
      local fx=mx+(first.x-cx)*scale
      local fy=my+(first.z-cz)*scale
      if state.loopRoute and segVisible(lx,ly,fx,fy) then
        ui.drawLine(vec2(lx,ly),vec2(fx,fy),rgbm(0.0,0.85,1.0,0.95),2)
      end
    end
  end
  -- cars: player = cyan, AI = white/green when overtaking
  local sim=ac.getSim()
  if sim then
    for i=0,sim.carsCount-1 do
      local car=ac.getCar(i)
      if car and car.isActive then
        local s=vec2(mx+(car.position.x-cx)*scale,my+(car.position.z-cz)*scale)
        if s.x>q0.x and s.x<q1.x and s.y>q0.y and s.y<q1.y then
          if i==0 then
            ui.drawCircleFilled(s,5,rgbm(0.0,0.8,1.0,1.0),12)
          else
            local isOvertaking=isCarOvertaking(i)
            if isOvertaking then
              ui.drawCircleFilled(s,4,rgbm(0.2,1.0,0.4,1.0),10)
            else
              ui.drawCircleFilled(s,4,rgbm(1,1,1,0.95),10)
            end
          end
        end
      end
    end
  end
end

  return { drawMapInRect = drawMapInRect }
end

return create
