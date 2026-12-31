local Mathx = require("avionics.mathx")
local NavigationSettings = require("avionics.navigation_settings")
-- Section: Course guidance | Look-ahead steering, scheduled speed and waypoint turns.
-- Course route guidance. The autopilot
-- module keeps engagement, safety checks, suspension and checkpoints; this module
-- turns each fresh vessel sample into a heading and speed request.
--
--   ALIGN  primaries idle; turn toward the look-ahead heading until settled, then
--          redraw the leg line from the current position.
--   TRACK  steer at a point on the leg line a speed-scaled distance ahead; the
--          speed request is the lowest of cruise, the braking forecast, the next
--          waypoint's turn speed and a tracking-quality limit. Reported state is
--          ACCEL, CRUISE or DECEL from that request.
--   Final waypoint: hand over to the digital anchor, for final positioning.
--   Cruise altitude (when on): she climbs to it before leaving, holds it en route,
--          and changes to a stopping point's own Y from the start of its approach
--          glide; the anchor finishes any change left. See R.cruiseAltitude.
--   WAITING  an intermediate waypoint marked to stop (entry.stop) is flown like
--          the final one and the anchor holds her there until the pilot continues
--          the route (AP:continueRoute) or flies direct to another (AP:directTo).
--
-- Amaryllis turns at about 1 deg/s at full yaw demand (recorded fit: 2 s delay,
-- 6 s time constant, 1.05 deg/s per unit demand). Lateral drives respond after
-- several seconds and are left idle; heading carries position correction.
local finite,clamp=Mathx.finite,Mathx.clamp
local Anchor=require("avionics.anchor")
local Controls=require("avionics.controls")
local R={}
local VELOCITY_SAMPLES=5
local VELOCITY_FILTER_SECONDS=1.5
local HEADING_ERROR_FILTER_SECONDS=2
-- A fly-through turn starts this many seconds of travel (at the turn speed) before
-- its arc's tangent point. Her heading answers a new command late, so a turn
-- triggered at the tangent point spends a short arc just getting the turn started.
-- The 2026-12-01 turn-rate recording (45-50 degree turns at 2, 6.4 and 20.5 b/s)
-- shows the same response at every speed: 0.88 deg/s per unit yaw demand after a
-- 2.5 s delay and a 4 s time constant, 0.5 deg/s reached 6.5 s after full demand.
-- Swept with the planned turn rate (turn_rate_deg_s) over 10-90 degree turns at
-- 10, 20 and 28 b/s, against that response and the earlier ALIGN fit (1.05 deg/s,
-- 2 s, 6 s): 7 s with a 0.45 deg/s planned rate gives the lowest worst-case
-- offset after the turn on both, 7.7 and 8.2 blocks (5 s with 0.6 deg/s: 14.0
-- and 11.1). Longer anticipation makes large turns start early and cut inside.
local TURN_ANTICIPATION_SECONDS=7
-- Measured moving yaw response at 2, 6.4 and 20.5 b/s.
local YAW_DELAY,YAW_TAU,YAW_GAIN=2.5,4,0.88
R.TURN_ANTICIPATION_SECONDS=TURN_ANTICIPATION_SECONDS
-- Recorded manual strafe: about 1.4 b/s sideways at full lateral demand.
local LATERAL_SPEED=1.4
-- Final approach: integral of sideways speed error, demand per b/s per s. It carries the
-- lateral command through any response threshold; 0.6 overshot in simulation.
local FINAL_INTEGRAL_GAIN=.15

local function wrap(angle) return (angle+180)%360-180 end
-- Summary: Median of a short numeric list.
local function median(values)
    local sorted={};for i,v in ipairs(values) do sorted[i]=v end
    table.sort(sorted)
    local n=#sorted
    if n%2==1 then return sorted[(n+1)/2] end
    return (sorted[n/2]+sorted[n/2+1])/2
end

-- Summary: Filter horizontal velocity: median of recent distinct samples, then exponential smoothing.
-- A median over five samples removes one- and two-sample spikes such as the
-- -1.5 b/s readings recorded at rest; smoothing (1.5 s) removes quantization steps.
function R.filterVelocity(s,v)
    local lv=v.linearVelocity
    if not (lv and finite(lv.x) and finite(lv.z) and finite(v.at)) then return s.vx,s.vz end
    local list=s.velocitySamples or {};s.velocitySamples=list
    local last=list[#list]
    if last and v.at==last.at then return s.vx,s.vz end
    if last and (v.at<last.at or v.at-last.at>3) then
        -- A new sample timeline must not retain a future-dated velocity filter.
        for i=#list,1,-1 do list[i]=nil end
        s.vx=nil;s.vz=nil;s.velocityAt=nil
    end
    list[#list+1]={at=v.at,x=lv.x,z=lv.z}
    while #list>VELOCITY_SAMPLES do table.remove(list,1) end
    local xs,zs={},{}
    for i,sample in ipairs(list) do xs[i]=sample.x;zs[i]=sample.z end
    local mx,mz=median(xs),median(zs)
    if not finite(s.vx) or not s.velocityAt then s.vx,s.vz=mx,mz
    else
        local a=1-math.exp(-clamp(v.at-s.velocityAt,0,3)/VELOCITY_FILTER_SECONDS)
        s.vx=s.vx+a*(mx-s.vx);s.vz=s.vz+a*(mz-s.vz)
    end
    s.velocityAt=v.at
    return s.vx,s.vz
end

-- Summary: Leg geometry from the leg start to the current entry.
-- Returns unit direction, length, remaining along-track distance, travelled
-- along-track distance and signed cross-track offset (positive to the right).
local function leg(start,entry,p)
    local tx,tz=entry.x-start.x,entry.z-start.z
    local length=math.sqrt(tx*tx+tz*tz)
    if length>.01 then tx=tx/length;tz=tz/length
    else
        tx,tz=entry.x-p.x,entry.z-p.z
        local d=math.sqrt(tx*tx+tz*tz)
        if d>.01 then tx=tx/d;tz=tz/d else tx=1;tz=0 end
        length=0
    end
    local nx,nz=-tz,tx
    local travelled=(p.x-start.x)*tx+(p.z-start.z)*tz
    return {tx=tx,tz=tz,nx=nx,nz=nz,length=length,travelled=travelled,
        along=(entry.x-p.x)*tx+(entry.z-p.z)*tz,cross=(p.x-start.x)*nx+(p.z-start.z)*nz}
end

-- Summary: Look-ahead steering heading for the current leg, bounded around the leg bearing.
-- The aim point lies on the leg line max(min, seconds * speed) blocks ahead of
-- the vessel's projection, capped at the maximum, and never beyond the leg end.
function R.pursuit(bearing,start,entry,p,speed,tuning)
    local g=leg(start,entry,p)
    local lookahead=clamp(tuning.lookahead_seconds*math.max(0,speed),tuning.lookahead_min_blocks,tuning.lookahead_max_blocks)
    -- Aim at the waypoint once it is within the look-ahead, but never closer than the
    -- minimum look-ahead to the steering position: near the end, aiming at a point a few
    -- blocks away turns small offsets into full intercept angles. The aim then follows
    -- the leg line past the waypoint; arrival is still decided by distance.
    local s=g.along<=lookahead and math.max(g.length,g.travelled+tuning.lookahead_min_blocks) or g.travelled+lookahead
    local qx,qz=start.x+g.tx*s,start.z+g.tz*s
    local legBearing=bearing(g.tx,g.tz)
    local dx,dz=qx-p.x,qz-p.z
    local aim=(dx*dx+dz*dz)>1e-6 and bearing(dx,dz) or legBearing
    local deviation=clamp(wrap(aim-legBearing),-tuning.intercept_limit_deg,tuning.intercept_limit_deg)
    return (legBearing+deviation)%360,lookahead,g,legBearing
end

-- Summary: Plan the turn at an intermediate waypoint: fly through at a limited speed or stop and pivot.
-- Turn radius is speed / turn rate; the turn starts radius * tan(angle / 2) before
-- the waypoint. The lead may use at most half of either leg, which lowers the turn
-- speed on short legs. Turns above the pivot angle stop and pivot (reason ANGLE),
-- as do turns whose fitted speed falls below fly_through_min_speed (b/s; the
-- selected speed when that is lower, and never below crawl speed; reason ARC).
-- A fly-through is accepted at any arc speed from that minimum up. Coincident waypoints
-- pivot (reason SHORT). The plan carries the shorter leg (legLength, blocks) and
-- the shorter leg a fly-through at the minimum speed needs (neededLength).
function R.turnPlan(start,entry,nextEntry,cruise,tuning)
    local ax,az=entry.x-start.x,entry.z-start.z
    local bx,bz=nextEntry.x-entry.x,nextEntry.z-entry.z
    local la,lb=math.sqrt(ax*ax+az*az),math.sqrt(bx*bx+bz*bz)
    if la<.01 or lb<.01 then return {angle=0,pivot=true,speed=0,maximumLead=0,reason="SHORT"} end
    local cosine=clamp((ax*bx+az*bz)/(la*lb),-1,1)
    local angle=math.deg(math.acos(cosine))
    local rate=math.rad(tuning.turn_rate_deg_s)
    local maximumLead=.5*math.min(la,lb)
    local selected=math.min(cruise,nextEntry.cruiseSpeed or cruise)
    local speed=selected
    local half=math.tan(math.rad(angle)/2)
    if half>1e-6 then speed=math.min(speed,rate*maximumLead/half) end
    -- The lowest fly-through speed: fly_through_min_speed, or the selected speed when
    -- she is to fly slower than that anyway, never below crawl speed.
    local minimum=math.max(tuning.crawl_speed,math.min(tuning.fly_through_min_speed or 0,selected))
    local reason=angle>tuning.pivot_angle_deg and "ANGLE" or speed<minimum and "ARC" or nil
    local pivot=reason~=nil
    return {angle=angle,pivot=pivot,speed=pivot and 0 or speed,maximumLead=maximumLead,half=half,rate=rate,
        sign=(ax*bz-az*bx)>=0 and 1 or -1,reason=reason,minimumSpeed=minimum,legLength=math.min(la,lb),
        neededLength=half>1e-6 and 2*minimum/rate*half or 0}
end
-- Summary: Name why a planned turn stops and pivots, in display words; nil for a fly-through.
-- ANGLE gives the turn and the pivot angle in degrees; ARC the shorter leg a
-- fly-through at the minimum speed needs and the shorter leg the route has, in
-- blocks; SHORT coincident waypoints.
function R.turnReason(plan,tuning)
    if not plan or not plan.pivot then return nil end
    if plan.reason=="ANGLE" then
        return string.format("TURN %d DEG, PIVOT ABOVE %d",math.floor(plan.angle+.5),math.floor(tuning.pivot_angle_deg+.5))
    elseif plan.reason=="ARC" then
        return string.format("ARC NEEDS %d BLOCKS, LEG %d",math.ceil(plan.neededLength),math.floor(plan.legLength))
    end
    return "WAYPOINTS TOO CLOSE"
end
-- Summary: Plan the turn at one upcoming waypoint of the active route, as guidance will fly it.
-- The current waypoint's leg starts at ap.start at ap.cruiseSpeed; a later one's
-- at the waypoint before it at that waypoint's cruise speed. Returns the plan and
-- its pivot reason (nil for a fly-through), or nil for the last waypoint, one
-- already passed or a route that is missing.
function R.turnCheck(ap,index,tuning)
    local route=ap.route;local entries=route and route.entries
    if not entries or not route.index or index<route.index or not entries[index] or not entries[index+1] then return nil end
    local current=index==route.index
    local start=current and ap.start or entries[index-1]
    if type(start)~="table" or not finite(start.x) or not finite(start.z) then return nil end
    local cruise=current and ap.cruiseSpeed or entries[index].cruiseSpeed
    if not finite(cruise) then return nil end
    local plan=R.turnPlan(start,entries[index],entries[index+1],cruise,tuning)
    return plan,R.turnReason(plan,tuning)
end
-- Summary: Distance before the waypoint at which a fly-through turn begins for the given speed.
function R.turnLead(plan,speed)
    if plan.pivot or plan.half<=1e-6 then return 0 end
    return math.min(plan.maximumLead,math.max(0,speed)/plan.rate*plan.half)
end

-- Summary: Highest speed from which the glide reaches the exit speed within the given distance.
-- Solves v = sqrt(exit^2 + 2a(d - v*t)) for v, where a is glide_deceleration and t the
-- response allowance (glide_response_seconds of travel before the deceleration takes hold).
function R.glideLimit(distance,exitSpeed,tuning)
    local a,t=tuning.glide_deceleration,tuning.glide_response_seconds
    local reach=math.max(0,distance)
    local value=-a*t+math.sqrt((a*t)^2+exitSpeed*exitSpeed+2*a*reach)
    return math.max(0,value)
end
-- Summary: Distance the glide needs from a speed down to the exit speed, including the response allowance.
function R.glideDistance(speed,exitSpeed,tuning)
    local v=math.max(0,speed)
    if v<=exitSpeed then return 0 end
    return (v*v-exitSpeed*exitSpeed)/(2*tuning.glide_deceleration)+v*tuning.glide_response_seconds
end

-- Summary: Build the turn arc tangent to both legs at a fly-through waypoint.
-- Radius is turn speed / turn rate; the arc starts the turn lead before the
-- waypoint on the old leg and ends the same distance after it on the new leg.
function R.turnArc(start,entry,nextEntry,plan)
    local ux,uz=entry.x-start.x,entry.z-start.z;local lu=math.sqrt(ux*ux+uz*uz)
    local wx,wz=nextEntry.x-entry.x,nextEntry.z-entry.z;local lw=math.sqrt(wx*wx+wz*wz)
    if lu<.01 or lw<.01 or plan.half<=1e-6 then return nil end
    ux,uz,wx,wz=ux/lu,uz/lu,wx/lw,wz/lw
    local lead=R.turnLead(plan,plan.speed)
    local radius=lead/plan.half
    local t1x,t1z=entry.x-ux*lead,entry.z-uz*lead
    local cx,cz=t1x-uz*radius*plan.sign,t1z+ux*radius*plan.sign
    return {cx=cx,cz=cz,radius=radius,sign=plan.sign,angle=math.rad(plan.angle),
        r0x=t1x-cx,r0z=t1z-cz,t2x=entry.x+wx*lead,t2z=entry.z+wz*lead,wx=wx,wz=wz,ux=ux,uz=uz}
end
-- Summary: Point on the arc at swept angle theta (radians, in the turn direction).
local function arcPoint(arc,theta)
    local a=arc.sign*theta;local c,s=math.cos(a),math.sin(a)
    return arc.cx+arc.r0x*c-arc.r0z*s,arc.cz+arc.r0x*s+arc.r0z*c
end
-- Summary: Look-ahead steering along the turn arc and on into the next leg.
-- Returns the aim heading and the swept angle of the vessel's projection on the arc.
function R.arcPursuit(bearing,arc,p,lookahead,tuning)
    local px,pz=p.x-arc.cx,p.z-arc.cz
    local theta=math.atan2 and math.atan2(arc.r0x*pz-arc.r0z*px,arc.r0x*px+arc.r0z*pz) or math.atan(arc.r0x*pz-arc.r0z*px,arc.r0x*px+arc.r0z*pz)
    theta=math.max(0,theta*arc.sign)
    local aim=theta+lookahead/arc.radius
    local qx,qz
    if aim<=arc.angle then qx,qz=arcPoint(arc,aim)
    else
        local beyond=(aim-arc.angle)*arc.radius
        qx,qz=arc.t2x+arc.wx*beyond,arc.t2z+arc.wz*beyond
    end
    local tx,tz=math.cos(arc.sign*math.min(theta,arc.angle)),math.sin(arc.sign*math.min(theta,arc.angle))
    local dirx,dirz=arc.ux*tx-arc.uz*tz,arc.ux*tz+arc.uz*tx
    local tangent=bearing(dirx,dirz)
    local dx,dz=qx-p.x,qz-p.z
    local heading=(dx*dx+dz*dz)>1e-6 and bearing(dx,dz) or tangent
    local deviation=clamp(wrap(heading-tangent),-tuning.intercept_limit_deg,tuning.intercept_limit_deg)
    return (tangent+deviation)%360,theta
end

-- Summary: Start ALIGN with the primaries idle; the leg line is redrawn when it settles.
function R.startAlign(ap,s,now)
    s.mode="ALIGN";s.alignSince=nil;s.alignLooseSince=nil;s.alignStartedAt=now;s.trim=0;s.turnUntil=nil;s.arc=nil;s.final=nil;s.finalIntegral=nil
    -- Each departure (engage, after a pivot, CONTINUE, DIRECT TO, realign) re-checks the cruise climb.
    s.climbGateOpen=nil;s.rejoin=nil;s.rejoinLimited=nil;s.settledAt=nil
    ap.state="ALIGN";ap.primaryIdle=true;ap.speedTarget=0;ap.sideways=0;ap.crossDemand=0
    ap.acqSince=now;ap.acqDetail=nil
end

-- Summary: Fresh per-route state for the course model.
local function fresh(ap,now)
    local s={engagedAt=ap.engagedAt}
    ap.course=s;R.startAlign(ap,s,now)
    return s
end

-- Summary: The cruise altitude Y for this ship, or nil when cruise altitude is off.
-- Reads navigation.autopilot cruise_altitude_enabled (on at 0.5 or above) and
-- cruise_altitude, clamped to altitude_control.altitude_ceiling and minimum_world_y.
function R.cruiseAltitude(config,tuning)
    if (tuning.cruise_altitude_enabled or 0)<.5 or not finite(tuning.cruise_altitude) then return nil end
    local c=config.altitude_control or {}
    local y=tuning.cruise_altitude
    if finite(c.altitude_ceiling) then y=math.min(y,c.altitude_ceiling) end
    if finite(c.minimum_world_y) then y=math.max(y,c.minimum_world_y) end
    return y
end
-- Summary: A route entry's own altitude, limited to the altitude ceiling; nil when it has none.
function R.entryAltitude(ap,entry)
    if not finite(entry.altitude) then return nil end
    local ceiling=Controls.altitudeCeiling(ap.config.altitude_control)
    return math.min(entry.altitude,ceiling or entry.altitude)
end
-- Summary: Hold at an intermediate waypoint on the anchor until the pilot continues the route.
-- Reads route.waiting (set on arrival at a waypoint marked to stop), the anchor
-- and the vessel sample. Sends no route demand: it returns the pilot's controls,
-- which the anchor (run after route guidance in Thrust:update) replaces with its
-- position hold. Engages the anchor on the waypoint when this wait has not yet seen
-- it active (arrival, or after a reboot or a suspension), and keeps her present
-- heading as the held SEL heading, as at final arrival. An anchor seen active during
-- this wait and now off was released by the pilot: the route ends (AP:cancel), the
-- anchor stays off and the levers take over. Reports state WAITING, zero requested
-- speed and the distance to the waypoint. Returns controls, or nil and a suspension
-- reason when the anchor cannot engage.
function R.wait(ap,io,now,controls,v,entry,AP)
    local s=ap.course
    local anchor=io.positionAnchor
    if anchor and anchor.active then
        s.waitAnchored=true
    elseif s.waitAnchored then
        ap:cancel(io,controls,"ANCHOR RELEASED WHILE WAITING AT "..tostring(entry.name))
        return controls
    else
        io.positionAnchor=anchor or Anchor.new(ap.config)
        local ok,issue=io.positionAnchor:engage(io,now,entry,controls)
        if not ok then return ap:suspend(now,issue) end
        s.waitAnchored=true
        ap.headingTarget=v.heading
        ap:handHeadingToPilot(io,controls)
    end
    ap.state="WAITING";ap.primaryIdle=false;ap.speedTarget=0;ap.sideways=0;ap.crossDemand=0
    ap.distance=math.sqrt((entry.x-v.position.x)^2+(entry.z-v.position.z)^2)
    -- She waits at the waypoint's Y (or the height an abort held her at); the
    -- anchor holds her position while the lift finishes the change.
    local route=ap.route
    local hold=route.altitudeHold and route.altitudeHold.index==route.index and route.altitudeHold.y or nil
    local aborted=route.altitudeAbort==route.index
    local cruiseY=aborted and R.cruiseAltitude(ap.config,NavigationSettings.values(ap.config,"autopilot"))
    local target=hold or cruiseY or R.entryAltitude(ap,entry)
    if finite(target) then controls.targets.altitude=target end
    ap.altitudeStatus=nil
    -- Within ALTITUDE_REACHED_BLOCKS the change is done for this wait and its
    -- status does not return while altitude hold settles her (s.waitReachedIndex).
    if finite(target) and finite(v.altitude) and math.abs(v.altitude-target)<=AP.ALTITUDE_REACHED_BLOCKS then
        s.waitReachedIndex=route.index
    end
    if not hold and not cruiseY and finite(target) and finite(v.altitude) and math.abs(v.altitude-target)>AP.ALTITUDE_REACHED_BLOCKS and
        s.waitReachedIndex~=route.index then
        ap.altitudeStatus={phase="ANCHORED",target=target,direction=v.altitude>target and "DESCENT" or "CLIMB",abortable=true}
    end
    return controls
end

-- Summary: Advance course guidance from a validated, fresh-enough vessel sample.
-- Arguments: autopilot, io, clock, live controls, telemetry sample, autopilot settings, AP module.
-- Returns guidance controls (the autopilot's proxy) or nil and a suspension reason.
function R.update(ap,io,now,controls,v,tuning,AP)
    local s=ap.course
    local recovering=ap.since~=nil or ap.state=="RECOVERING"
    if not s or s.engagedAt~=ap.engagedAt then
        s=fresh(ap,now)
    elseif recovering then
        -- A short suspension keeps tracking; the speed request restarts from measured speed.
        -- A wait at a waypoint stays a wait; R.wait re-engages the anchor if needed.
        local waiting=ap.route and ap.route.waiting==true
        local short=ap.since and now-ap.since<=tuning.resume_seconds and s.mode=="TRACK"
        AP.log(ap,waiting and "TELEMETRY RECOVERED; WAITING AT WAYPOINT" or
            short and "TELEMETRY RECOVERED; TRACKING RESUMED" or "TELEMETRY RECOVERED; REALIGNING RETAINED ROUTE")
        if waiting then
        elseif short then ap.speedTarget=math.min(ap.speedTarget or 0,math.max(0,v.forwardSpeed or 0))
        else R.startAlign(ap,s,now) end
        io.thrust:resetSpeedLoop()
    end
    if ap.state=="RECOVERING" then R.startAlign(ap,s,now) end
    ap.since=nil;ap.reason=nil;ap.recoveryAttempts=0

    local route=ap.route
    local entry=route.entries[route.index]
    local p=v.position
    local vx,vz=R.filterVelocity(s,v)
    vx,vz=vx or v.linearVelocity.x,vz or v.linearVelocity.z

    -- Fresh-sample bookkeeping shared by ALIGN settling and the speed ramp.
    local previousAt=s.guidanceAt
    local newSample=previousAt==nil or v.at>previousAt
    local gap=previousAt~=nil and (v.at<previousAt or v.at-previousAt>3)
    local dt=newSample and previousAt and not gap and v.at-previousAt or 0
    if newSample or gap then s.guidanceAt=v.at end
    if gap then
        s.turnAt=nil;s.turnHeading=nil
        s.alignSince=nil;s.alignLooseSince=nil;s.headingErrorFiltered=nil
    end
    local headingAt=((((v.sources or {}).fields or {}).heading or {}).at) or v.at
    local newHeading=s.turnAt==nil or headingAt>s.turnAt
    if newHeading then
        local elapsed=s.turnAt and headingAt-s.turnAt
        local rate=elapsed and elapsed>0 and elapsed<=3 and wrap(v.heading-s.turnHeading)/elapsed or nil
        s.yawRate=rate and math.abs(rate) or nil
        s.signedYaw=rate and clamp(rate,-1.5,1.5) or 0
        s.turnAt=headingAt;s.turnHeading=v.heading
    end

    if route.waiting then return R.wait(ap,io,now,controls,v,entry,AP) end

    -- Waypoint transitions and arrival.
    local g=leg(ap.start,entry,p)
    local closing=vx*g.tx+vz*g.tz
    local nextEntry=route.entries[route.index+1]
    local plan=nextEntry and R.turnPlan(ap.start,entry,nextEntry,ap.cruiseSpeed,tuning)
    local speedNow=math.max(0,v.forwardSpeed or 0)
    -- Stop and wait: with entry.stop the plan becomes a pivot (glide to a
    -- stop on this waypoint, then wait there) while the glide still has room to stop
    -- within the arrival radius. The decision is kept for this waypoint (s.stopIndex),
    -- so the shrinking room on the way in does not undo it. Chosen too late, she flies
    -- through this waypoint and stops at the next. Turning the choice off clears it.
    if not entry.stop then s.stopIndex=nil end
    if plan and entry.stop then
        -- Room: the glide from her present speed down to final approach speed fits in
        -- the distance left before the arrival radius (zero at or below that speed).
        local room=R.glideDistance(speedNow,tuning.final_approach_speed,tuning)<=math.max(0,g.along-tuning.arrival_radius)
        if s.stopIndex==route.index or room or s.mode~="TRACK" then
            s.stopIndex=route.index;plan.pivot=true;plan.speed=0
        elseif s.lateIndex~=route.index then
            s.lateIndex=route.index
            -- A turn that pivots anyway still stops here; she turns and continues on her own.
            AP.log(ap,"STOP AT "..tostring(entry.name).." CHOSEN TOO LATE TO STOP; "..(plan.pivot and "PIVOTING" or "FLYING THROUGH"))
        end
    end
    s.turnPlan=plan
    -- A turn its arc cannot fly fast enough (or too sharp) stops and pivots; the
    -- log says so once per waypoint, with the reason the ROUTE page shows.
    if plan and plan.reason and not entry.stop and s.pivotIndex~=route.index then
        s.pivotIndex=route.index
        AP.log(ap,"STOP AND PIVOT AT "..tostring(entry.name)..": "..R.turnReason(plan,tuning))
    end

    -- Altitude. Cruise altitude off: the current entry's Y, as before. On: cruise
    -- altitude, except on the approach to a stopping point (the destination, or a
    -- waypoint stopping here), where the entry's Y applies from the moment the
    -- approach glide begins (latched per index in s.approachIndex) unless the
    -- pilot aborted that change (route.altitudeAbort), which keeps cruise through
    -- the anchored stop. Leaving (after ALIGN, CONTINUE or DIRECT TO) waits at speed 0
    -- (s.climbGate) until she is within cruise_depart_margin below cruise.
    local cruiseY=R.cruiseAltitude(ap.config,tuning)
    local entryY=R.entryAltitude(ap,entry)
    local stopping=not nextEntry or s.stopIndex==route.index
    if not stopping then s.approachIndex=nil
    elseif cruiseY and s.approachIndex~=route.index and
        g.along-tuning.arrival_radius<=R.glideDistance(math.max(speedNow,ap.speedTarget or 0),tuning.final_approach_speed,tuning) then
        s.approachIndex=route.index
        AP.log(ap,string.format("APPROACH %s: ALTITUDE TO Y %.1f",tostring(entry.name),entryY or 0))
    end
    local aborted=route.altitudeAbort==route.index
    local altitudeTarget=entryY
    if cruiseY and not (s.approachIndex==route.index and not aborted) then altitudeTarget=cruiseY end
    -- Stop and pivot: she holds the Y she flew in at (s.pivotHold, taken as she
    -- reached the waypoint) until the pivot's ALIGN settles; the next leg's altitude
    -- applies once she sets off along it.
    if s.pivotHold and (s.pivotHold.index~=route.index or s.mode~="ALIGN") then s.pivotHold=nil end
    if s.pivotHold then altitudeTarget=s.pivotHold.y end
    if finite(altitudeTarget) then controls.targets.altitude=altitudeTarget end
    if not s.climbGateOpen and (not cruiseY or altitudeTarget~=cruiseY or
        (finite(v.altitude) and v.altitude>=cruiseY-tuning.cruise_depart_margin)) then s.climbGateOpen=true end
    s.climbGate=not s.climbGateOpen
    ap.altitudeStatus=nil
    if s.climbGate then
        ap.altitudeStatus={phase="CLIMB_TO_CRUISE",target=cruiseY,direction="CLIMB",abortable=false}
    elseif cruiseY and s.approachIndex==route.index then
        if aborted then
            ap.altitudeStatus={phase="ABORTED",target=cruiseY,direction=(entryY or cruiseY)<cruiseY and "DESCENT" or "CLIMB",abortable=false}
        elseif finite(entryY) and finite(v.altitude) then
            -- Done within the margin; the status does not return for this approach.
            if math.abs(v.altitude-entryY)<=AP.ALTITUDE_REACHED_BLOCKS then s.approachReachedIndex=route.index end
            if math.abs(v.altitude-entryY)>AP.ALTITUDE_REACHED_BLOCKS and s.approachReachedIndex~=route.index then
                ap.altitudeStatus={phase="APPROACH",target=entryY,direction=v.altitude>entryY and "DESCENT" or "CLIMB",abortable=true}
            end
        end
    end
    local lead=plan and R.turnLead(plan,math.max(speedNow,plan.speed)) or 0
    s.turnLead=lead
    local distance=math.sqrt((entry.x-p.x)^2+(entry.z-p.z)^2)
    ap.distance=distance
    -- The planned along-track station starts the turn; waiting for a narrow
    -- inbound corridor would start the arc late. A wider bounded entry region
    -- admits normal residual offset. Larger offsets join the outbound leg under
    -- normal tracking-speed limits instead of attempting the missed nominal arc.
    local arcEntry=math.max(3*tuning.arrival_radius,tuning.quality_offset_limit_blocks)
    -- The anticipation distance uses her closing speed, but no more than the turn
    -- speed, so a vessel still braking toward a slow turn does not start it early by
    -- the extra speed it is about to shed.
    local anticipation=math.min(math.max(0,closing),plan and plan.speed or 0)*TURN_ANTICIPATION_SECONDS
    if plan and not plan.pivot and s.mode=="TRACK" and
        (g.along-anticipation<=math.max(lead,tuning.arrival_radius) or g.along<=0) then
        -- Fly through: the next leg runs from this waypoint; tracking continues.
        local arc=math.abs(g.cross)<=arcEntry and R.turnArc(ap.start,entry,nextEntry,plan) or nil
        route.index=route.index+1
        ap.start={x=entry.x,z=entry.z};ap.cruiseSpeed=nextEntry.cruiseSpeed
        -- She is now deliberately off the new leg's line, flying the turn arc. Tracking
        -- quality does not limit speed until the arc is flown (angle / turn rate, plus a margin).
        -- Steering follows the turn arc until the vessel has swept it.
        s.turnUntil=arc and now+plan.angle/tuning.turn_rate_deg_s+30 or nil
        s.arc=arc
        -- The arc's radius is sized for the planned turn speed; the speed limit holds
        -- it there while the arc is flown. Without this the new leg's cruise limit
        -- took over at the waypoint switch and she accelerated on the arc: on a
        -- 600-block leg an arc built for 5.4 b/s was flown at 18 b/s and she swung
        -- 124 blocks wide.
        s.arcSpeed=arc and plan.speed or nil
        local action=arc and ("TURNING "..string.format("%.0f",plan.angle).." DEG FOR ") or "JOINING OUTBOUND LEG TO "
        AP.log(ap,"WAYPOINT "..tostring(entry.name).."; "..action..tostring(nextEntry.name))
        return R.update(ap,io,now,controls,v,tuning,AP)
    end
    -- The anchor has no distance cap. Once the final destination plane is
    -- passed, let it brake and translate to the destination without a turn-back.
    -- Intermediate stop/pivot waypoints retain their proximity requirement.
    -- The glide ends at final approach speed on the radius, so no closing-speed widening is needed.
    local finalPassed=not nextEntry and g.along<=0 and g.length>0
    if finalPassed or distance<=tuning.arrival_radius then
        if nextEntry and s.stopIndex==route.index then
            -- Stop and wait: hold here on the anchor until the pilot continues.
            route.waiting=true;s.waitAnchored=nil
            AP.log(ap,"WAYPOINT "..tostring(entry.name).."; WAITING FOR CONTINUE")
            io.thrust:resetSpeedLoop();io.thrust:resetHeadingLoop()
            return R.wait(ap,io,now,controls,v,entry,AP)
        end
        if nextEntry then
            -- Sharp turn: stop at the waypoint, pivot, then fly the next leg. The pivot
            -- keeps the altitude target she arrived with (see s.pivotHold above).
            local heldY=controls.targets and controls.targets.altitude
            route.index=route.index+1
            s.pivotHold=finite(heldY) and {index=route.index,y=heldY} or nil
            ap.cruiseSpeed=nextEntry.cruiseSpeed
            ap.start={x=p.x,z=p.z}
            AP.log(ap,"WAYPOINT "..tostring(entry.name).."; ALIGNING FOR "..tostring(nextEntry.name))
            R.startAlign(ap,s,now)
            io.thrust:resetSpeedLoop();io.thrust:resetHeadingLoop()
            return R.update(ap,io,now,controls,v,tuning,AP)
        end
        io.positionAnchor=io.positionAnchor or Anchor.new(ap.config)
        if not io.positionAnchor.active then
            local ok,issue=io.positionAnchor:engage(io,now,entry,controls)
            if not ok then return ap:suspend(now,issue) end
        end
        -- Use the same cruise target through arrival when the approach was aborted.
        local arrivalY=aborted and cruiseY or entryY
        if finite(arrivalY) then controls.targets.altitude=arrivalY end
        ap.arrivalAltitude=arrivalY;ap.arrivalHeld=nil;ap.arrivalDone=nil;ap.altitudeStatus=nil
        ap.active=false;ap.state="ARRIVAL";ap.reason=nil;ap.primaryIdle=false
        -- Preserve present attitude for the anchor's translation. The old aim
        -- heading may point back at the route after an overshoot.
        ap.headingTarget=v.heading
        AP.log(ap,"ANCHOR APPROACH: "..tostring(entry.name).."; ANCHOR ENGAGED AT DESTINATION")
        ap:handHeadingToPilot(io,controls)
        return controls
    end

    -- Steering.
    -- Look-ahead follows the planned (cruise) speed, so a speed reduction does not tighten steering.
    local planned=math.max(speedNow,ap.cruiseSpeed or 0)
    -- Steer from the position predicted predict_seconds ahead along current velocity:
    -- her heading responds about 8 s late, and steering from where she is now under-damps.
    local ahead={x=p.x+vx*tuning.predict_seconds,z=p.z+vz*tuning.predict_seconds}
    local heading,lookahead,_,legBearing=R.pursuit(AP.bearing,ap.start,entry,ahead,planned,tuning)
    -- Final approach: gliding to a stop at the destination (or a pivot waypoint) and
    -- slower than final_hold_speed. Heading holds the leg direction and the lateral
    -- drives close the offset; at these speeds heading moves her sideways too slowly.
    local stopsHere=not plan or plan.pivot
    -- Switching from STOP AND WAIT back to FLY THROUGH during the final approach
    -- returns her to normal steering for the fly-through turn.
    if s.final and not stopsHere then s.final=nil;s.finalIntegral=nil end
    if s.mode=="TRACK" and stopsHere and not s.final and speedNow<tuning.final_hold_speed and
        g.along<=R.glideDistance(tuning.final_hold_speed,tuning.final_approach_speed,tuning)+tuning.arrival_radius then
        s.final=true
        AP.log(ap,"FINAL APPROACH: HEADING HELD, LATERAL CORRECTION")
    end
    if s.final then heading=legBearing end
    if s.arc and s.mode=="TRACK" then
        local arcHeading,theta=R.arcPursuit(AP.bearing,s.arc,ahead,lookahead,tuning)
        if theta<s.arc.angle then heading=arcHeading else s.arc=nil end
    end
    ap.crossTrack=g.cross;ap.crossSpeed=vx*g.nx+vz*g.nz
    -- Rejoin a straight leg without carrying the intercept through its centreline.
    -- Keep planned turns, pivot holds and final approach on their own guidance.
    if s.mode~="TRACK" or s.final or s.arc or s.pivotHold or (s.turnUntil and now<s.turnUntil) then
        s.rejoin=nil;s.settledAt=nil
    elseif math.abs(g.cross)>5 or math.abs(ap.crossSpeed)>=0.2 then
        s.rejoin=true;s.settledAt=nil
    elseif s.rejoin and newSample then
        s.settledAt=gap and now or s.settledAt or now
        if now-s.settledAt>=3 then s.rejoin=nil;s.settledAt=nil end
    end
    if s.rejoin and not gap then
        local rate=s.signedYaw or 0
        local drive=io.thrust and io.thrust.appliedLateralYaw and io.thrust:appliedLateralYaw(now)
        local pending=finite(drive) and clamp(drive,-1,1)*YAW_GAIN or rate
        -- Integrate the delayed yaw response, then allow for the remaining turn to parallel.
        local angle=clamp(wrap(v.heading-legBearing),-40,40)
        local coast=rate*YAW_TAU+pending*YAW_DELAY
        local turn=clamp((angle+coast)/YAW_GAIN,-30,30)
        local cross=clamp(ap.crossSpeed,-speedNow-LATERAL_SPEED,speedNow+LATERAL_SPEED)
        local extra=math.max(0,YAW_DELAY+YAW_TAU+0.5*math.abs(turn)-tuning.predict_seconds)
        local drift=cross*extra+math.rad(coast)*speedNow*0.5*(YAW_DELAY+YAW_TAU)
        local carry=clamp((math.abs(cross)-LATERAL_SPEED)/LATERAL_SPEED,0,1)*5
        local projected=g.cross+cross*(tuning.predict_seconds+carry)+drift
        local correction=math.deg(math.atan(projected/math.max(1,lookahead)))
        heading=(legBearing-clamp(correction,-tuning.intercept_limit_deg,tuning.intercept_limit_deg))%360
    end
    ap.routeHeading=legBearing;ap.headingTarget=heading
    -- Lateral trim: a slow integral against steady sideways drift. Recorded flights
    -- show none, so it normally stays near zero; heading carries position correction.
    -- Sideways speed below 0.05 b/s is ignored, so velocity noise does not wind it up.
    -- The offset term (one sixtieth per second) removes the offset a heading crab leaves.
    -- Trim pauses while a planned arc is flown, and through the timer's settling margin
    -- after it only while she stays inside the tracking-quality limits. Resuming the
    -- integral the moment the arc ends winds it up on the transient sideways motion of
    -- settling out of the turn (about three times the post-turn offset in simulation);
    -- a gross deviation beyond the limits resumes it at once.
    local settling=s.turnUntil and now<s.turnUntil and (s.arc or
        (math.abs(g.cross)<=tuning.quality_offset_limit_blocks and (s.headingErrorFiltered or 0)<=tuning.quality_heading_limit_deg))
    if s.mode=="TRACK" and dt>0 and not s.final and not settling then
        local drift=math.abs(ap.crossSpeed)>.05 and ap.crossSpeed or 0
        s.trim=clamp((s.trim or 0)-tuning.lateral_trim_gain*(drift+g.cross/60)*dt,-1,1)
    end
    ap.crossDemand=s.trim or 0
    if s.final then
        -- Lateral drives move her at about LATERAL_SPEED b/s per unit demand after a
        -- 5-12 s delay, so the offset closes slowly: a sideways speed of offset /
        -- final_lateral_seconds, at most final_lateral_speed, ignoring the last 0.3 blocks.
        -- Core gives yaw first claim on the lateral drives; the held heading keeps yaw
        -- demand small, which leaves them free for translation.
        local offset=math.abs(g.cross)>.3 and g.cross or 0
        local wanted=-clamp(offset/tuning.final_lateral_seconds,-tuning.final_lateral_speed,tuning.final_lateral_speed)
        if dt>0 then s.finalIntegral=clamp((s.finalIntegral or 0)+FINAL_INTEGRAL_GAIN*(wanted-ap.crossSpeed)*clamp(dt,0,3),-.8,.8) end
        ap.crossDemand=clamp((s.trim or 0)+(s.finalIntegral or 0)+wanted/LATERAL_SPEED,-1,1)
    end
    local fd=v.forwardDirection or {};local flen=math.sqrt((fd.x or 0)^2+(fd.z or 0)^2)
    ap.sideways=flen>1e-6 and ap.crossDemand*(g.nx*(-fd.z)+g.nz*fd.x)/flen or 0
    s.lookahead=lookahead;s.closing=closing
    local headingError=wrap(heading-v.heading)
    if newHeading or not finite(s.headingErrorFiltered) then
        local a=finite(s.headingErrorFiltered) and 1-math.exp(-clamp(dt,0,3)/HEADING_ERROR_FILTER_SECONDS) or 1
        s.headingErrorFiltered=(s.headingErrorFiltered or 0)+a*(math.abs(headingError)-(s.headingErrorFiltered or 0))
    end

    if s.mode=="TRACK" and math.abs(headingError)>tuning.realign_heading_deg and speedNow<2 then
        AP.log(ap,"HEADING "..string.format("%.0f",headingError).." DEG OFF THE ROUTE; REALIGNING")
        R.startAlign(ap,s,now)
    end

    if s.mode=="ALIGN" then
        ap.primaryIdle=true;ap.speedTarget=0
        local yaw=s.yawRate
        if newSample and newHeading then
            if finite(yaw) and math.abs(headingError)<=tuning.align_tolerance_deg and yaw<=.6 then
                s.alignSince=s.alignSince or headingAt
            else s.alignSince=nil end
            if finite(yaw) and math.abs(headingError)<=2*tuning.align_tolerance_deg and yaw<=1 then
                s.alignLooseSince=s.alignLooseSince or headingAt
            else s.alignLooseSince=nil end
        end
        local settled=(s.alignSince and headingAt-s.alignSince>=tuning.align_settle_seconds) or
            (s.alignLooseSince and headingAt-s.alignLooseSince>=10)
        if not settled then
            ap.acqDetail=string.format("ALIGNING: %.1f DEG OFF, YAW %s DEG/S",headingError,
                finite(yaw) and string.format("%.2f",yaw) or "--")
            return ap:guidanceControls(controls)
        end
        -- Aligned: the leg line starts here, so drift during the slow turn is not an offset.
        ap.start={x=p.x,z=p.z}
        s.mode="TRACK";ap.state="ACCEL";ap.acqSince=nil;ap.acqDetail=nil
        s.headingErrorFiltered=math.abs(headingError);ap.lastAt=v.at
        io.thrust:resetSpeedLoop()
        heading,lookahead,g,legBearing=R.pursuit(AP.bearing,ap.start,entry,p,planned,tuning)
        ap.routeHeading=legBearing;ap.headingTarget=heading;ap.crossTrack=g.cross
        return ap:guidanceControls(controls)
    end

    -- Speed schedule: the lowest of cruise, braking forecast, turn speed and tracking quality.
    local cruise=ap.cruiseSpeed
    local limit,source=cruise,"CRUISE"
    local sampleAge=math.max(0,now-v.at)
    -- Glide: a fixed deceleration down to the final approach speed at the arrival
    -- radius, or to the turn speed where a fly-through turn begins.
    local gate,exitSpeed,gateSource
    if not plan or plan.pivot then
        gate,exitSpeed,gateSource=g.along-tuning.arrival_radius,math.min(cruise,tuning.final_approach_speed),"ARRIVAL"
    else
        -- The turn now starts TURN_ANTICIPATION_SECONDS of travel at the turn speed
        -- before the arc, so the glide aims there.
        gate,exitSpeed,gateSource=g.along-R.turnLead(plan,plan.speed)-plan.speed*TURN_ANTICIPATION_SECONDS,plan.speed,"TURN"
    end
    ap.approachLimit=math.min(cruise,R.glideLimit(gate-math.max(0,closing)*clamp(sampleAge,0,3),exitSpeed,tuning))
    -- The glide's response allowance commands below its exit speed over the last
    -- exitSpeed * glide_response_seconds blocks. That lead is what brings her actual
    -- speed down to a lower turn speed on time, but once she is already at the turn
    -- speed it only slowed her: every full-speed turn was entered about 3 b/s below
    -- the selected speed (72-89% of it). Within 0.5 b/s of the turn speed the turn
    -- glide does not command below it.
    if gateSource=="TURN" and speedNow<=exitSpeed+.5 then
        ap.approachLimit=math.max(ap.approachLimit,math.min(cruise,exitSpeed))
    end
    ap.stoppingDistance=R.glideDistance(speedNow,exitSpeed,tuning)
    if ap.approachLimit<limit then limit,source=ap.approachLimit,gateSource end
    -- Hold the planned turn speed while the arc is flown (see s.arcSpeed).
    if s.arc and s.arcSpeed and s.arcSpeed<limit then limit,source=s.arcSpeed,"TURN" end
    -- Departure climb: no forward speed until within the margin of cruise altitude.
    if s.climbGate then limit,source=0,"CLIMB" end
    local function quality(value,good,bad) return 1-clamp((value-good)/math.max(1e-6,bad-good),0,1) end
    local q=math.min(quality(s.headingErrorFiltered or 0,tuning.quality_heading_deg,tuning.quality_heading_limit_deg),
        quality(math.abs(g.cross),tuning.quality_offset_blocks,tuning.quality_offset_limit_blocks))
    local crawl=math.min(cruise,tuning.crawl_speed)
    -- The turn exemption applies only while a planned arc is active (the timer caps it).
    -- Once the arc is swept, or on an outbound rejoin with no arc, tracking quality
    -- limits speed normally, however much time the timer has left.
    if s.arc and s.turnUntil and now<s.turnUntil then q=1 end
    local qualityLimit=crawl+(cruise-crawl)*q
    if qualityLimit<limit then limit,source=qualityLimit,"TRACKING" end
    -- Hold a tracking reduction while crossing quickly. On a slow parallel
    -- approach keep enough acceleration to avoid trapping her at crawl speed.
    if not s.rejoin then s.rejoinLimited=nil
    elseif source=="TRACKING" then s.rejoinLimited=true
    elseif s.rejoinLimited and source=="CRUISE" and (ap.speedTarget or 0)>=crawl and ap.speedTarget<limit then
        local increase=math.abs(ap.crossSpeed)<0.2 and tuning.speed_ramp*dt*0.25 or 0
        limit=math.min(limit,ap.speedTarget+increase)
        if limit<cruise then source="TRACKING" end
    end
    s.speedLimit=limit;s.speedLimitSource=source;s.quality=q

    local previous=ap.speedTarget or 0
    local rampDt=newSample and ap.lastAt and not gap and clamp(v.at-ap.lastAt,0,3) or 0
    if limit<previous then ap.speedTarget=limit
    else
        ap.speedTarget=math.min(limit,math.max(previous,math.min(previous+tuning.speed_ramp*rampDt,speedNow+tuning.speed_lead)))
    end
    if newSample then ap.lastAt=v.at end
    ap.primaryIdle=ap.primaryIdle==true and ap.speedTarget==0
    if ap.speedTarget<previous-1e-6 or ((source=="ARRIVAL" or source=="TURN") and limit<cruise-.01 and ap.speedTarget>=limit-.05) then
        ap.state="DECEL"
    elseif ap.speedTarget<cruise-.01 then ap.state="ACCEL"
    else ap.state="CRUISE" end
    return ap:guidanceControls(controls)
end

-- Summary: Diagnostic view of course guidance for snapshots and recordings.
function R.snapshot(ap)
    local s=ap.course
    if not s then return nil end
    local plan=s.turnPlan
    return {mode=s.final and "FINAL" or s.mode,lookahead=s.lookahead,speedLimit=s.speedLimit,speedLimitSource=s.speedLimitSource,
        quality=s.quality,headingErrorFiltered=s.headingErrorFiltered,velocityX=s.vx,velocityZ=s.vz,
        turnAngle=plan and plan.angle or nil,turnSpeed=plan and plan.speed or nil,turnPivot=plan and plan.pivot or nil,
        turnLead=s.turnLead,lateralTrim=s.trim}
end

return R
