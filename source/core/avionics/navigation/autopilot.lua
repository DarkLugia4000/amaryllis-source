local Mathx = require("avionics.mathx")
-- Section: Route guidance | Destination acquisition, cruise and arrival control.
-- Navigator information AP retry revision v1
-- Ordered route execution uses an immutable flight copy of the saved playlist.
local Anchor=require("avionics.anchor")
local Library=require("avionics.destinations")
local AP={}
local NavigationSettings=require("avionics.navigation_settings")
local Controls=require("avionics.controls")
local RouteGuidance=require("avionics.route_guidance")
local finite = Mathx.finite
local function copy(v) if type(v)~="table" then return v end;local r={};for k,x in pairs(v) do r[k]=copy(x) end;return r end
local clamp = Mathx.clamp
-- Signed smallest difference between two headings, degrees in [-180, 180).
local function wrap(angle) return (angle+180)%360-180 end
-- Pilot-cancel handover (AP:disengage): each condition must hold continuously for
-- HANDOVER_SETTLE_SECONDS. Vertical speed and forward speed in b/s, yaw rate in
-- deg/s. The Navigator shows COMPLETE for HANDOVER_COMPLETE_SECONDS afterwards.
AP.HANDOVER_VERTICAL_SPEED=.2
AP.HANDOVER_SPEED=.2
AP.HANDOVER_YAW_RATE=.3
AP.HANDOVER_SETTLE_SECONDS=2
AP.HANDOVER_COMPLETE_SECONDS=2
-- An altitude change counts as done within this many blocks of its target Y. Once
-- done it stays done: altitude hold finishes the last blocks, and the status does
-- not come back while she settles.
AP.ALTITUDE_REACHED_BLOCKS=5
-- Section: Route guidance | Destination acquisition, cruise and arrival control.
-- Summary: Calculate a normalized compass bearing from horizontal displacement.
local function bearing(x,z)
    local a
    if math.atan2 then a=math.atan2(x,-z)
    elseif -z>0 then a=math.atan(x/-z)
    elseif -z<0 then a=math.atan(x/-z)+(x>=0 and math.pi or -math.pi)
    else a=x>=0 and math.pi/2 or -math.pi/2 end
    return math.deg(a)%360
end
local function log(self,reason)
    if self.logged==reason then return end;self.logged=reason
    if os and type(os.__amaryllisLog)=="function" then os.__amaryllisLog("Core autopilot: "..reason,"core.autopilot")
    else print("Core autopilot: "..reason) end
end
-- Summary: Construct route guidance with its saved draft and destination-library access.
function AP.new(config,storage,deps)
    deps=deps or {}
    local self=setmetatable({config=config,storage=storage,deps=deps,library=Library.new(deps),
        active=false,state="OFF",draft={cruiseSpeed=3},playlist={},route=nil},{__index=AP})
    if storage then
        local ok,value,_,status=pcall(storage.readJson,"/avionics/data/navigation.json",deps)
        if ok and type(value)=="table" and value.schemaVersion==1 and self:validDraft(value.destination,false) then
            self.draft=copy(value.destination)
            if type(value.playlist)=="table" and self:validPlaylist(value.playlist) then self.playlist=copy(value.playlist) end
            -- "Destination" was the earlier default name; such drafts are unnamed and use their coordinates.
            if self.draft.name=="Destination" then self.draft.name=nil end
        elseif status~="missing" then self.reason="SAVED NAVIGATION SETTINGS INVALID";log(self,self.reason) end
    end
    return self
end
-- Summary: Validate destination text, coordinates, cruise speed and altitude bounds.
function AP:validDraft(d,complete)
    local c=self.config.cockpit or {};local alt=self.config.altitude_control or {}
    if type(d)~="table" or (d.name~=nil and (type(d.name)~="string" or #d.name<1 or #d.name>40 or
        not d.name:match("%S") or d.name:find("[%c]"))) or not finite(d.cruiseSpeed) or d.cruiseSpeed<.1 or
        d.cruiseSpeed>math.min(30,c.maximum_selected_speed or 30) then return false end
    for _,key in ipairs({"x","z"}) do
        if d[key]==nil and complete~=false then return false end
        if d[key]~=nil and (not finite(d[key]) or math.abs(d[key])>30000000) then return false end
    end
    if d.altitude==nil then return complete==false end
    return finite(d.altitude) and d.altitude>=(alt.minimum_world_y or -64) and d.altitude<=2048
end
-- Name a destination: its entered name, or "X, Z" from its whole-block coordinates when no name is entered.
function AP.label(d)
    if type(d)~="table" then return nil end
    if type(d.name)=="string" and d.name:match("%S") then return d.name end
    if finite(d.x) and finite(d.z) then
        return string.format("%d, %d",math.floor(d.x+.5),math.floor(d.z+.5))
    end
end
-- Summary: Persist a validated navigator destination draft.
function AP:saveDraft(candidate)
    if not self:validDraft(candidate,false) then return false,"DESTINATION / SPEED / ALTITUDE INVALID" end
    if self.storage then
        local ok,why=self.storage.writeJson("/avionics/data/navigation.json",{schemaVersion=1,destination=candidate,playlist=self.playlist},self.deps)
        if not ok then return false,"NAVIGATION SETTINGS NOT SAVED: "..tostring(why) end
    end
    self.draft=copy(candidate);return true,"DESTINATION UPDATED"
end
-- Summary: Validate a dense, bounded playlist before persistence or engagement.
-- Reads full destination entries; accepts an empty editable list and up to 64 legs.
function AP:validPlaylist(entries)
    if type(entries)~="table" or #entries>64 then return false end
    local count=0
    for key,entry in pairs(entries) do
        count=count+1
        if not finite(key) or key%1~=0 or key<1 or key>#entries or not self:validDraft(entry) then return false end
    end
    return count==#entries
end
-- Linked waypoints (linked=true) mirror the saved destination of the same name:
-- added with + or from saved destinations, edited together in both directions.
local function savedIndex(library,name)
    if type(name)~="string" then return nil end
    for i,entry in ipairs(library.entries or {}) do if entry.name:lower()==name:lower() then return i end end
end
local function savedFields(entry)
    return {name=entry.name,x=entry.x,z=entry.z,altitude=entry.altitude,cruiseSpeed=entry.cruiseSpeed}
end
-- Summary: Write a playlist to navigation storage and publish it.
function AP:savePlaylist(entries)
    if not self:validPlaylist(entries) then return false,"WAYPOINT VALUES INVALID" end
    if self.storage then
        local ok,why=self.storage.writeJson("/avionics/data/navigation.json",{schemaVersion=1,destination=self.draft,playlist=entries},self.deps)
        if not ok then return false,"ROUTE NOT SAVED: "..tostring(why) end
    end
    self.playlist=entries
    return true,"ROUTE UPDATED"
end
-- Summary: Apply a saved-destination change to the waypoints linked to it.
-- A rename carries the link; a delete (entry nil) leaves the waypoints in the
-- route, unlinked. Returns the playlist save result.
function AP:syncLinked(oldName,entry)
    local entries=copy(self.playlist);local changed=false
    for _,waypoint in ipairs(entries) do
        if waypoint.linked and type(waypoint.name)=="string" and type(oldName)=="string" and waypoint.name:lower()==oldName:lower() then
            if entry then for key,value in pairs(savedFields(entry)) do waypoint[key]=value end else waypoint.linked=nil end
            changed=true
        end
    end
    if not changed then return true end
    return self:savePlaylist(entries)
end
-- Summary: Edit the saved playlist without changing an active route copy.
-- New appends a waypoint at the vessel's validated position, saved as a linked
-- destination (routeOnly, after the navigator's confirmation, skips the save).
-- Add copies a saved destination, linked. Move shifts one waypoint to a new position. Edit
-- validates a complete destination and updates a linked one's saved entry; the
-- library is written first and restored if the playlist save fails.
function AP:editPlaylist(io,controls,action,now)
    local entries=copy(self.playlist)
    local index=action.index
    if action.type=="ap_route_new" then
        if #entries>=64 then return false,"ROUTE FULL" end
        local sample,why=Anchor.new(self.config):telemetry(io,now)
        if not sample then return false,why end
        local entry={x=sample.position.x,z=sample.position.z,
            altitude=self.draft.altitude or controls.targets.altitude,cruiseSpeed=self.draft.cruiseSpeed}
        if action.routeOnly==true then
            entry.name="WP "..(#entries+1)
        else
            self.library:refresh()
            if not self.library.writable then return false,(self.library.reason or "DESTINATION DISK UNAVAILABLE")..": CONFIRM TO ADD TO ROUTE ONLY" end
            local n=#entries+1
            while savedIndex(self.library,"WP "..n) do n=n+1 end
            entry.name="WP "..n
            if not self:validDraft(entry) then return false,"WAYPOINT VALUES INVALID" end
            local saved,reason=self.library:change("save",nil,savedFields(entry))
            if not saved then return false,reason end
            entry.linked=true
        end
        entries[#entries+1]=entry
        local ok,why=self:savePlaylist(entries)
        if not ok and entry.linked then
            local i=savedIndex(self.library,entry.name);if i then self.library:change("delete",i) end
        end
        return ok,ok and (entry.linked and "WAYPOINT ADDED AND SAVED" or "WAYPOINT ADDED (ROUTE ONLY)") or why
    elseif action.type=="ap_route_add" then
        self.library:refresh()
        local saved=self.library.entries[action.destinationIndex]
        if not saved or #entries>=64 then return false,"SELECT A SAVED DESTINATION / ROUTE FULL" end
        local entry=copy(saved)
        entry.cruiseSpeed=entry.cruiseSpeed or self.draft.cruiseSpeed
        entry.altitude=entry.altitude or self.draft.altitude or controls.targets.altitude
        entry.linked=true
        entries[#entries+1]=entry
    else
        if not finite(index) or index%1~=0 or not entries[index] then return false,"SELECT A WAYPOINT" end
        if action.type=="ap_route_remove" then table.remove(entries,index)
        elseif action.type=="ap_route_move" then
            -- to: the waypoint's new position (the navigator's MOVE); direction: one step.
            local target=action.to
            if target==nil then
                if action.direction~=-1 and action.direction~=1 then return false,"INVALID WAYPOINT MOVE" end
                target=index+action.direction
            end
            if not finite(target) or target%1~=0 or not entries[target] then return false,"WAYPOINT ORDER LIMIT" end
            table.insert(entries,target,table.remove(entries,index))
        elseif action.type=="ap_route_edit" then
            if not ({name=true,x=true,z=true,altitude=true,cruiseSpeed=true})[action.key] then return false,"UNKNOWN WAYPOINT FIELD" end
            local oldName=entries[index].name
            entries[index][action.key]=action.value
            if action.key=="name" and action.value=="" then entries[index].name=nil end
            if entries[index].linked then
                self.library:refresh()
                if not self.library.writable then return false,"SAVED DESTINATION NOT UPDATED: "..tostring(self.library.reason or "DESTINATION DISK UNAVAILABLE") end
                local i=savedIndex(self.library,oldName)
                if not i then entries[index].linked=nil  -- its saved destination is gone: route-only from now on
                else
                    if entries[index].name==nil then return false,"A LINKED WAYPOINT NEEDS A NAME" end
                    if not self:validPlaylist(entries) then return false,"WAYPOINT VALUES INVALID" end
                    local previous=copy(self.library.entries[i])
                    local saved,reason=self.library:change("edit",i,savedFields(entries[index]))
                    if not saved then return false,reason end
                    -- Other waypoints linked to the same destination follow it.
                    for j,waypoint in ipairs(entries) do
                        if j~=index and waypoint.linked and type(waypoint.name)=="string" and waypoint.name:lower()==oldName:lower() then
                            for key,value in pairs(savedFields(entries[index])) do waypoint[key]=value end
                        end
                    end
                    local ok,why=self:savePlaylist(entries)
                    if not ok then
                        local j=savedIndex(self.library,entries[index].name);if j then self.library:change("edit",j,previous) end
                    end
                    return ok,ok and "WAYPOINT AND SAVED DESTINATION UPDATED" or why
                end
            end
        else return false,"UNKNOWN WAYPOINT ACTION" end
    end
    return self:savePlaylist(entries)
end
-- Summary: Apply a permitted destination edit or saved-destination selection.
function AP:edit(io,controls,action,now)
    if self.active then return false,"DISENGAGE AUTOPILOT BEFORE EDITING DESTINATION" end
    local candidate=copy(self.draft)
    candidate.altitude=candidate.altitude or controls.targets.altitude
    local v=io.vessel or {};local p=v.position or {}
    if candidate.x==nil then candidate.x=p.x end;if candidate.z==nil then candidate.z=p.z end
    if action.type=="ap_current" then
        local sample,why=Anchor.new(self.config):telemetry(io,now)
        if not sample then return false,why end
        candidate.x=sample.position.x;candidate.z=sample.position.z
        -- A position entered on the MAIN tab is named by its coordinates
        -- (AP.label); a saved destination's name stays with its own location.
        candidate.name=nil
    elseif action.type=="ap_edit" then
        if action.key~="x" and action.key~="z" and action.key~="name" and action.key~="cruiseSpeed" and action.key~="altitude" then return false,"UNKNOWN DESTINATION FIELD" end
        candidate[action.key]=action.value
        -- Entering X or Z, even the same value, names the draft by its
        -- coordinates: a name picked from the saved destinations stays with
        -- that destination's position. Altitude and speed keep the name.
        if action.key=="x" or action.key=="z" then candidate.name=nil end
        -- A blank name removes it; the destination is then named by its coordinates.
        if action.key=="name" and (type(action.value)~="string" or not action.value:match("%S")) then candidate.name=nil end
    elseif action.type=="destination_select" then
        self.library:refresh();local selected=self.library.entries[action.index]
        if not selected then return false,self.library.reason or "SELECT A SAVED DESTINATION" end
        candidate.name=selected.name;candidate.x=selected.x;candidate.z=selected.z
        if finite(selected.altitude) then candidate.altitude=selected.altitude end
        if finite(selected.cruiseSpeed) then candidate.cruiseSpeed=selected.cruiseSpeed end
    else return false,"UNKNOWN NAVIGATION ACTION" end
    -- A destination altitude above the altitude ceiling is set to the ceiling.
    local ceiling=Controls.altitudeCeiling(self.config.altitude_control)
    if finite(candidate.altitude) and finite(ceiling) and candidate.altitude>ceiling then candidate.altitude=ceiling end
    return self:saveDraft(candidate)
end
-- Summary: Check destination, vessel and propulsion readiness for route engagement.
function AP:ready(io,controls,now,destination,allowAnchorRelease)
    if not self:validDraft(destination or self.draft) then return false,"SET DESTINATION X/Z, CRUISE SPEED AND ALTITUDE" end
    if io.positionAnchor and io.positionAnchor.active and not allowAnchorRelease then return false,"RELEASE ANCHOR BEFORE ENGAGING AUTOPILOT" end
    if not io.thrust or (self.config.thrust or {}).enabled~=true then return false,"ENABLE PROPULSION FIRST" end
    local ready,why=io.thrust:activationReady(io,now,controls);if not ready then return false,why end
    local v,reason=Anchor.new(self.config):telemetry(io,now);if not v then return false,reason end
    local c=self.config.thrust
    if not (c.speed_control_enabled or c.speed_control_verified) or not (c.heading_control_enabled or c.heading_control_verified) then return false,"ENABLE SPEED AND HEADING CONTROL" end
    if not finite(v.heading) or not finite(v.forwardSpeed) then return false,"HEADING / SIGNED SPEED UNAVAILABLE" end
    return true
end
-- Summary: Capture route-start observations and initialize heading/speed acquisition.
function AP:engage(io,controls,now,usePlaylist)
    if self.active then return false,"AUTOPILOT ALREADY ACTIVE" end
    if usePlaylist and (not self:validPlaylist(self.playlist) or #self.playlist==0) then return false,"ADD A WAYPOINT FIRST" end
    local destination=usePlaylist and self.playlist[1] or self.draft
    local ready,why=self:ready(io,controls,now,destination);if not ready then return false,why end
    if io.positionAnchor and io.positionAnchor.active then return false,"RELEASE ANCHOR BEFORE ENGAGING AUTOPILOT" end
    local entries=usePlaylist and copy(self.playlist) or {copy(destination)}
    for _,entry in ipairs(entries) do entry.name=AP.label(entry);entry.arrival="anchor" end
    self.route={entries=entries,index=1,kind=usePlaylist and "waypoints" or "single"}
    self.remoteOwner=nil
    self.cruiseSpeed=destination.cruiseSpeed;self.uuid=io.vessel.uuid
    self.start={x=io.vessel.position.x,z=io.vessel.position.z};self.active=true;self.state="ALIGN"
    self.engagedAt=now;self.updatedAt=nil
    -- Impacts measured before engagement do not stop this route.
    self.impactSeqAtEngage=AP.impactSeq(io)
    do
        local tx,tz=destination.x-self.start.x,destination.z-self.start.z
        self.distance=math.sqrt(tx*tx+tz*tz);self.crossTrack=0
        self.headingTarget=self.distance>.01 and bearing(tx,tz) or io.vessel.heading
    end
    self.reason=nil;self.since=nil;self.recoveryAttempts=0;self.nextRecoveryAttemptAt=nil
    self.routeHeading=self.headingTarget
    self:resetGuidance("ALIGN")
    -- Climb (or descend) to cruise altitude first when it is on; otherwise fly at the
    -- first entry's Y, as before. Route guidance keeps the target from here.
    local cruiseY=RouteGuidance.cruiseAltitude(self.config,NavigationSettings.values(self.config,"autopilot"))
    controls.targets.altitude=cruiseY or RouteGuidance.entryAltitude(self,entries[1])
    self.arrivalAltitude=nil;self.arrivalHeld=nil;self.arrivalDone=nil;self.altitudeStatus=nil
    io.thrust:resetSpeedLoop();io.thrust:resetHeadingLoop()
    log(self,"ENGAGED: "..AP.label(destination));return true,"AUTOPILOT ENGAGED"
end
-- Summary: Whether a waypoint's AT WP choice is locked by the final approach to it.
-- True with a reason while she is in final approach (course guidance's final mode,
-- shown as AP - FINAL) to that waypoint, the current one, unless the navigation
-- setting final_choice_override is on.
function AP:waypointChoiceLocked(index)
    local route=self.route
    if not self.active or not route or index~=route.index or not (self.course and self.course.final) then return false end
    if (NavigationSettings.values(self.config,"autopilot").final_choice_override or 0)>=.5 then return false end
    return true,"FINAL APPROACH TO "..tostring(route.entries[index].name)
end
-- Summary: Choose fly-through (or the pivot) or stop-and-wait for one upcoming waypoint of the active route.
-- Reads stop (boolean) and a route index: the current or a later waypoint before
-- the last (the last always ends on the anchor). Sets that waypoint's entry.stop;
-- waypoints start without one (fly through, or stop and pivot where the turn
-- plan pivots). Route guidance reads the current
-- entry's stop each update; the checkpoint keeps the flags. Returns true and a
-- message, or false and why it was refused.
function AP:setWaypointStop(stop,index)
    if type(stop)~="boolean" then return false,"INVALID WAYPOINT CHOICE" end
    local route=self.active and self.route or nil
    if not route or route.kind~="waypoints" then return false,"NO WAYPOINT ROUTE ACTIVE" end
    if not finite(index) or index%1~=0 or index<route.index or index>=#route.entries then
        return false,"CHOOSE AN UPCOMING WAYPOINT BEFORE THE LAST"
    end
    local locked,why=self:waypointChoiceLocked(index)
    if locked then return false,why end
    -- At a turn guidance will stop and pivot at (too sharp, or its arc too long for
    -- the legs at the minimum fly-through speed), false chooses the pivot: she stops,
    -- turns and continues on her own; true waits there for CONTINUE.
    local pivots=false
    if not stop then
        local plan=RouteGuidance.turnCheck(self,index,NavigationSettings.values(self.config,"autopilot"))
        pivots=plan~=nil and plan.pivot==true
    end
    route.entries[index].stop=stop
    local message=(stop and "STOP AND WAIT" or pivots and "STOP AND PIVOT" or "FLY THROUGH").." AT "..tostring(route.entries[index].name)
    log(self,message)
    return true,message
end
-- Summary: Fly straight to another waypoint of the active route, from her present position.
-- Reads the active waypoint route and a route index other than the current one
-- (earlier or later). Releases the anchor of a waypoint wait without latching the
-- levers, clears the wait, makes that waypoint current, starts its leg at her
-- position at its cruise speed and restarts course alignment, as after a long
-- telemetry outage. Waypoints skipped keep their entries. Returns true and a
-- message, or false and why it was refused.
function AP:directTo(io,controls,now,index)
    local route=self.route
    if not self.active or not route or route.kind~="waypoints" then return false,"NO WAYPOINT ROUTE ACTIVE" end
    if not finite(index) or index%1~=0 or not route.entries[index] then return false,"CHOOSE A WAYPOINT" end
    if index==route.index then return false,"ALREADY THE CURRENT WAYPOINT" end
    local p=io.vessel and io.vessel.position
    if type(p)~="table" or not finite(p.x) or not finite(p.z) then return false,"POSITION UNAVAILABLE" end
    if route.waiting and io.positionAnchor and io.positionAnchor.active then io.positionAnchor:cancel(nil,"ROUTE DIRECT TO") end
    local entry=route.entries[index]
    route.waiting=nil;route.index=index
    self.cruiseSpeed=entry.cruiseSpeed;self.start={x=p.x,z=p.z}
    if self.course then
        RouteGuidance.startAlign(self,self.course,now)
        -- Stop decisions are kept per route index; a new current waypoint decides afresh.
        self.course.stopIndex=nil;self.course.lateIndex=nil
    else self:resetGuidance("ALIGN") end
    if io.thrust then io.thrust:resetSpeedLoop();io.thrust:resetHeadingLoop() end
    log(self,"DIRECT TO "..tostring(entry.name))
    return true,"DIRECT TO "..tostring(entry.name)
end
-- Summary: Leave a waypoint wait: release the anchor and align for the next leg.
-- Reads the active route, which must be waiting at an intermediate waypoint, and the
-- vessel position. Advances route.index, clears route.waiting, starts the next leg
-- at her present position at its cruise speed, releases the anchor without latching
-- the levers (route guidance takes over at once) and restarts course alignment.
-- Returns true and a message, or false and why the route cannot continue.
function AP:continueRoute(io,controls,now)
    local route=self.route
    if not self.active or not route or route.waiting~=true then return false,"NOT WAITING AT A WAYPOINT" end
    local nextEntry=route.entries[route.index+1]
    if not nextEntry then return false,"NO NEXT WAYPOINT" end
    local p=io.vessel and io.vessel.position
    if type(p)~="table" or not finite(p.x) or not finite(p.z) then return false,"POSITION UNAVAILABLE" end
    if io.positionAnchor and io.positionAnchor.active then io.positionAnchor:cancel(nil,"ROUTE CONTINUING") end
    route.waiting=nil;route.index=route.index+1
    self.cruiseSpeed=nextEntry.cruiseSpeed;self.start={x=p.x,z=p.z}
    if self.course then RouteGuidance.startAlign(self,self.course,now) else self:resetGuidance("ALIGN") end
    if io.thrust then io.thrust:resetSpeedLoop();io.thrust:resetHeadingLoop() end
    log(self,"CONTINUING TO "..tostring(nextEntry.name))
    return true,"CONTINUING TO "..tostring(nextEntry.name)
end
-- Summary: Set a SEL heading target to the autopilot's heading, so she keeps that heading after the handover.
function AP:handHeadingToPilot(io,controls)
    if not (controls and controls.modes and controls.modes.heading=="SEL" and finite(self.headingTarget)) then return end
    controls.targets.heading=self.headingTarget;controls.headingTargetUuid=self.uuid
    if io.thrust and type(io.thrust.resetHeadingLoop)=="function" then io.thrust:resetHeadingLoop() end
end
-- Summary: End route guidance and hand live demands back to the pilot's levers at their current position.
function AP:cancel(io,controls,reason,brake)
    -- Any cancel ends a handover in progress and returns altitude hold to its target.
    self.handover=nil;self.altitudeStatus=nil
    if controls then controls.altitudeHandover=nil end
    -- End a one-off remote command without retaining its destination.
    if self.remoteOwner then self.route=nil end
    self.remoteOwner=nil
    local active=self.active;self.active=false;self.state="OFF";self.since=nil;self.reason=reason
    self.course=nil
    self.primaryIdle=false
    if controls and brake~=false then
        -- Keep the pilot's selections; only live authority is handed back.
        -- Levers act at their current position from the next sample.
        controls.request=0;controls.yaw=0;controls.holds={}
        if type(controls.noteHandover)=="function" then controls:noteHandover() end
        if controls.lateral then controls.lateral:cancel() end
        controls.modes.lateral="MANUAL"
        if active then self:handHeadingToPilot(io,controls) end
        if io.thrust then
            io.thrust:resetSpeedLoop();io.thrust:resetHeadingLoop()
            io.thrust:resetManualAccelerationLoop()
        end
    end
    if active then log(self,reason or "AP DISENGAGED") end
end
-- Summary: Pilot cancel: start the settling handover, or end one in progress at once.
-- Reads the active autopilot, the pilot controls and the clock. Starts a handover
-- (state HANDOVER, self.handover) in which AP:handoverStep settles altitude, speed
-- and rotation before the pilot takes over; sets controls.altitudeHandover so the
-- lift loop aims for zero vertical speed. A second cancel during the handover, a
-- cancel while waiting on a waypoint anchor (already stopped and held), or one
-- without controls or a clock hands over at once (AP:cancel). Returns true and a
-- message, or false when the autopilot is not active.
function AP:disengage(io,controls,reason,now)
    if not self.active then return false,"AUTOPILOT NOT ACTIVE" end
    local waiting=self.route and self.route.waiting==true
    if self.handover or waiting or not controls or not finite(now) then
        self:cancel(io,controls,reason);return true,reason or "AP DISENGAGED"
    end
    self.handover={reason=reason,startedAt=now,altitude={},speed={},heading={}}
    self.altitudeStatus=nil
    self.state="HANDOVER";self.course=nil;self.since=nil;self.reason=nil
    self.primaryIdle=false;self.speedTarget=0;self.sideways=0;self.crossDemand=0
    controls.altitudeHandover=true
    log(self,"HANDOVER STARTED: "..tostring(reason or "AP DISENGAGED"))
    return true,"HANDOVER STARTED"
end
-- Summary: Advance the handover one sample: settle each condition, then hand over.
-- Reads the vessel sample v (vertical speed, forward speed, heading at v.at).
-- ALTITUDE: the lift loop aims for zero vertical speed; held below
-- HANDOVER_VERTICAL_SPEED, the altitude target becomes her altitude (within the
-- ceiling) and normal altitude hold resumes. SPEED: SEL speed 0 until forward speed
-- is held below HANDOVER_SPEED. HEADING: the heading target follows her heading,
-- which commands the turn to stop; yaw rate (heading change between samples) held
-- below HANDOVER_YAW_RATE locks that heading. Each condition, once met, stays met.
-- When all are met: heading mode SEL on the locked heading, a SEL speed target of 0,
-- AP:cancel, and the handover kept as complete for the Navigator. Returns the
-- route-style controls to fly, or the pilot's controls after the handover.
function AP:handoverStep(io,now,controls,v)
    local h=self.handover
    local function settled(stage,value,limit)
        if stage.done then return false end
        if finite(value) and math.abs(value)<limit then
            stage.since=stage.since or now
            if now-stage.since>=AP.HANDOVER_SETTLE_SECONDS then stage.done=true;return true end
        else stage.since=nil end
        return false
    end
    h.altitude.value=v.verticalSpeed
    if settled(h.altitude,v.verticalSpeed,AP.HANDOVER_VERTICAL_SPEED) then
        local ceiling=Controls.altitudeCeiling(self.config.altitude_control)
        h.altitude.locked=ceiling and math.min(v.altitude,ceiling) or v.altitude
        controls.targets.altitude=h.altitude.locked;controls.altitudeHandover=nil
        log(self,string.format("HANDOVER: ALTITUDE LOCKED Y %.1f",h.altitude.locked))
    end
    h.speed.value=v.forwardSpeed
    settled(h.speed,v.forwardSpeed,AP.HANDOVER_SPEED)
    -- Yaw rate from the heading change between distinct samples, at most 3 s apart.
    if finite(v.at) and v.at~=h.headingAt then
        if finite(h.headingAt) and v.at>h.headingAt and v.at-h.headingAt<=3 then
            h.heading.value=wrap(v.heading-h.previousHeading)/(v.at-h.headingAt)
        end
        h.previousHeading=v.heading;h.headingAt=v.at
    end
    if settled(h.heading,h.heading.value,AP.HANDOVER_YAW_RATE) then
        h.heading.locked=v.heading%360
        log(self,string.format("HANDOVER: HEADING LOCKED %.1f",h.heading.locked))
    end
    self.headingTarget=h.heading.done and h.heading.locked or v.heading%360
    self.speedTarget=0;self.primaryIdle=false;self.sideways=0;self.crossDemand=0
    self.state="HANDOVER";self.distance=nil
    if h.altitude.done and h.speed.done and h.heading.done then
        controls.modes.heading="SEL"
        if controls.modes.throttle=="SEL" then controls.targets.speed=0 end
        self:cancel(io,controls,"AP HANDED OVER; PILOT IN CONTROL")
        h.complete=true;h.completedAt=now;self.handover=h
        return controls
    end
    return self:guidanceControls(controls)
end
-- Summary: X on the handover strip: hand over at once, or close a completed handover.
-- A handover in progress ends with AP:cancel (pilot levers at their position, pilot
-- selections kept, altitude hold back on its target). A completed one is cleared
-- so the Navigator closes the strip. Returns true and a message, or false when
-- there is no handover.
function AP:skipHandover(io,controls)
    local h=self.handover
    if not h then return false,"NO HANDOVER IN PROGRESS" end
    if h.complete then self.handover=nil;return true,"HANDOVER CLOSED" end
    self:cancel(io,controls,"HANDOVER SKIPPED; PILOT IN CONTROL")
    return true,"PILOT IN CONTROL"
end
-- Summary: Handover progress for the Navigator, cleared HANDOVER_COMPLETE_SECONDS after completion.
function AP:handoverSnapshot(now)
    local h=self.handover
    if not h then return nil end
    if h.complete and finite(now) and now-h.completedAt>AP.HANDOVER_COMPLETE_SECONDS then self.handover=nil;return nil end
    local function stage(x) return {done=x.done==true,value=x.value,locked=x.locked} end
    return {reason=h.reason,complete=h.complete==true,altitude=stage(h.altitude),speed=stage(h.speed),heading=stage(h.heading)}
end
-- Summary: Sequence number of the latest POSSIBLE IMPACT from the motion monitor, 0 when none.
function AP.impactSeq(io)
    local event=io and io.motionWarnings and io.motionWarnings.lastImpactEvent
    return event and finite(event.seq) and event.seq or 0
end
-- Emergency stop after a measured sudden change in speed or rotation (collision or
-- similar): the route is cancelled, propulsion demand drops to zero (a SEL speed
-- target becomes 0) and the pilot takes over once every lever reads neutral.
-- Summary: End the route after a POSSIBLE IMPACT and hand a stopped ship to the pilot.
function AP:emergencyStop(io,controls,event)
    local reason="EMERGENCY STOP: POSSIBLE IMPACT ("..tostring(event.axis or "MOTION")..")"
    self:cancel(io,controls,reason)
    self.route=nil
    if controls then
        if controls.modes and controls.modes.throttle=="SEL" and controls.targets then controls.targets.speed=0 end
        controls.requireNeutral=true;controls.neutralCause="EMERGENCY STOP"
    end
    log(self,"ROUTE CANCELLED; "..tostring(event.detail or ""))
end
-- Summary: Retain the route and schedule the next counted recovery attempt.
function AP:suspend(now,reason)
    self.since=self.since or now;self.lastAt=nil;self.crossDemand=0;self.reason=reason
    self.primaryIdle=false
    self.recoveryAttempts=(self.recoveryAttempts or 0)+1
    self.nextRecoveryAttemptAt=now+2
    self.state="RETRYING ("..self.recoveryAttempts..")"
    log(self,self.state..": "..reason)
    return nil,reason
end
-- Section: Course startup | Idle propulsion until course guidance establishes alignment.
-- Summary: Reset transient propulsion demands and begin a fresh course alignment.
-- Retains the route and destination; clears course state, speed ramp timing and alignment diagnostics.
function AP:resetGuidance(state)
    self.state=state or "ALIGN"
    self.primaryIdle=true
    self.speedTarget=0
    self.crossDemand=0
    self.sideways=0
    self.lastAt=nil
    self.course=nil
    self.acqSince=nil
    self.acqDetail=nil
end
-- Summary: Copy pilot selections into the current route's transient propulsion demands.
function AP:guidanceControls(controls)
    local proxy={}
    for key,value in pairs(controls) do proxy[key]=value end
    proxy.modes=copy(controls.modes)
    proxy.targets=copy(controls.targets)
    proxy.modes.heading="SEL"
    proxy.modes.throttle=self.primaryIdle and "DIRECT" or "SEL"
    proxy.targets.heading=self.headingTarget
    proxy.targets.speed=self.speedTarget
    proxy.holdPropulsion=false
    proxy.speedTargetUuid=self.uuid
    proxy.headingTargetUuid=self.uuid
    proxy.request=0
    proxy.yaw=0
    proxy.sideways=clamp(self.sideways or 0,-1,1)
    proxy.routeLateralAuthority=true
    proxy.routeSpeedAuthority=true
    proxy.apPrimaryIdle=self.primaryIdle==true
    return proxy
end
-- Summary: Advance route heading, speed and arrival guidance from fresh vessel observations.
function AP:update(io,now,controls)
    if not self.active then return controls end
    local impact=io.motionWarnings and io.motionWarnings.lastImpactEvent
    if impact and AP.impactSeq(io)>(self.impactSeqAtEngage or 0) then
        self:emergencyStop(io,controls,impact)
        return nil,self.reason
    end
    if self.since and self.nextRecoveryAttemptAt and now<self.nextRecoveryAttemptAt and self.recoveryObservedAt==(io.vessel or {}).at then return nil,self.reason end
    self.recoveryObservedAt=(io.vessel or {}).at
    self.updatedAt=now
    -- During a handover a missing input hands over at once instead of retrying:
    -- the pilot asked for control.
    local function unavailable(why)
        if not self.handover then return self:suspend(now,why) end
        self:cancel(io,controls,"HANDOVER ENDED EARLY: "..tostring(why))
        return controls
    end
    if (self.config.thrust or {}).enabled~=true then self:cancel(io,controls,"PROPULSION DISABLED",false);return nil,self.reason end
    if io.identityReady~=true then return unavailable("CORE IDENTITY UNVERIFIED") end
    if type(io.routeAllowed)=="function" then local ok,why=io:routeAllowed();if not ok then return unavailable(why) end end
    if type(io.assemblyGate)=="function" then
        local assembled,why,detail=io:assemblyGate(now)
        if not assembled then
            if detail and detail.state=="DISASSEMBLED" then
                self:cancel(io,controls,"VESSEL DISASSEMBLED; RE-ENGAGEMENT REQUIRED",false)
                return nil,self.reason
            end
            return unavailable(why)
        end
    end
    local currentID=(io.vessel or {}).uuid
    if currentID and self.uuid and currentID~=self.uuid then self:cancel(io,controls,"VESSEL IDENTITY CHANGED",false);return nil,self.reason end
    local v,reason=Anchor.new(self.config):telemetry(io,now);if not v then return unavailable(reason) end
    if v.uuid~=self.uuid then self:cancel(io,controls,"VESSEL IDENTITY CHANGED",false);return nil,self.reason end
    if not controls or controls.available~=true then return unavailable("COCKPIT INPUTS UNAVAILABLE") end
    for _,role in ipairs(io.thrust.CONTROLLERS) do local ok,issue=io.thrust:controllerReady(role,now);if not ok then return unavailable(role..": "..tostring(issue)) end end
    for _,role in ipairs(io.thrust.UNITS) do
        local node=io.thrust.units[role]
        if not io.thrust:fresh(node,now) or not node.status or node.status.available~=true or #node.status.readings==0 then
            return unavailable(role..": SHAFT SPEED TELEMETRY UNAVAILABLE")
        end
        for _,reading in ipairs(node.status.readings) do
            if not reading.validity or reading.validity.speedRaw~=true or not finite(reading.speedRaw) then
                return unavailable(role..": SHAFT SPEED TELEMETRY INVALID")
            end
        end
    end
    if self.handover then return self:handoverStep(io,now,controls,v) end
    local tuning=NavigationSettings.values(self.config,"autopilot")
    return RouteGuidance.update(self,io,now,controls,v,tuning,AP)
end
function AP:checkpoint()
    -- Remote CMD has no persistent route checkpoint. Nor does a handover: the
    -- pilot cancelled, so a reboot must not resume the route.
    if not self.active or self.remoteOwner or self.handover then return nil end
    return {route=copy(self.route),cruiseSpeed=self.cruiseSpeed,uuid=self.uuid,start=copy(self.start),
        headingTarget=self.headingTarget,remoteOwner=self.remoteOwner}
end
-- Summary: Validate and restore the retained route into its recovery phase.
function AP:restore(state)
    local entry=type(state)=="table" and type(state.route)=="table" and type(state.route.entries)=="table" and state.route.entries[1]
    if not Library.validEntry(entry) or not finite(state.route.index) or state.route.index%1~=0 or
        not state.route.entries[state.route.index] or entry.arrival~="anchor" or
        not finite(state.cruiseSpeed) or state.cruiseSpeed<.1 or
        state.cruiseSpeed>math.min(30,(self.config.cockpit or {}).maximum_selected_speed or 30) or
        type(state.uuid)~="string" or state.uuid=="" or type(state.start)~="table" or
        not finite(state.start.x) or not finite(state.start.z) or math.abs(state.start.x)>30000000 or math.abs(state.start.z)>30000000 or
        #state.route.entries>64 or (state.headingTarget~=nil and not finite(state.headingTarget)) then return false end
    local kind=state.route.kind
    if kind~=nil and kind~="single" and kind~="waypoints" then return false end
    if kind~="waypoints" and (#state.route.entries~=1 or state.route.index~=1) then return false end
    -- An altitude abort names a route index; a held height names an index and a Y.
    local abort,hold=state.route.altitudeAbort,state.route.altitudeHold
    if abort~=nil and (not finite(abort) or abort%1~=0 or not state.route.entries[abort]) then return false end
    if hold~=nil and (type(hold)~="table" or not finite(hold.index) or hold.index%1~=0 or
        not state.route.entries[hold.index] or not finite(hold.y)) then return false end
    -- Each waypoint's stop choice is a boolean; a wait needs a next waypoint to continue to.
    for _,e in ipairs(state.route.entries) do
        if e.stop~=nil and type(e.stop)~="boolean" then return false end
    end
    if state.route.waiting~=nil and (state.route.waiting~=true or kind~="waypoints" or
        not state.route.entries[state.route.index+1]) then return false end
    if kind=="waypoints" then
        if not self:validPlaylist(state.route.entries) then return false end
    end
    self.route=copy(state.route);self.cruiseSpeed=state.cruiseSpeed;self.uuid=state.uuid;self.start=copy(state.start)
    self.headingTarget=state.headingTarget
    self.remoteOwner=type(state.remoteOwner)=="string" and #state.remoteOwner<=80 and state.remoteOwner or nil
    self.active=true
    self:resetGuidance("RECOVERING")
    return true
end
-- Summary: Whether the run to the final destination is complete; once true it stays true.
-- Reads the destination anchor's state and her Y (io.vessel.altitude, blocks).
-- Complete once the anchor has settled over the destination X and Z and her Y is
-- within ALTITUDE_REACHED_BLOCKS of the arrival Y (or either is unknown). Then the
-- run is done: the anchor and altitude hold carry on, and ARRIVED stays reported
-- while she settles (self.arrivalDone, cleared on engage and at each new
-- arrival). Logs ARRIVED once.
local function arrivalComplete(self,io,anchor,entry)
    if self.arrivalDone then return true end
    if anchor.state~="ANCHORED" then return false end
    local y=io.vessel and io.vessel.altitude
    if finite(self.arrivalAltitude) and finite(y) and math.abs(y-self.arrivalAltitude)>AP.ALTITUDE_REACHED_BLOCKS then return false end
    self.arrivalDone=true
    log(self,"ARRIVED: "..tostring(entry.name).."; RUN COMPLETE")
    return true
end
-- Summary: Report anchor-owned final approach separately from settled arrival.
-- Reads the anchor's live state and destination point. Course guidance releases
-- authority at ARRIVAL; report ARRIVED once the run is complete (arrivalComplete:
-- anchor settled, Y within the margin), and keep reporting it after. Releasing or
-- moving the anchor ends the report.
function AP:reportedState(io)
    if self.state~="ARRIVAL" then return self.state end
    local anchor=io and io.positionAnchor
    local entry=self.route and self.route.entries and self.route.entries[self.route.index or 1]
    local point=anchor and anchor.point
    if not anchor or not anchor.active or not entry or not point or
        point.x~=entry.x or point.z~=entry.z then return "OFF" end
    return arrivalComplete(self,io,anchor,entry) and "ARRIVED" or "ARRIVAL"
end
-- Summary: The altitude change the Navigator shows, with whether ABORT is offered.
-- While the autopilot flies, route guidance's latest status (CLIMB_TO_CRUISE,
-- APPROACH, ABORTED, ANCHORED while waiting). After final arrival, ANCHORED while
-- the anchor holds her at the destination and her Y is more than
-- ALTITUDE_REACHED_BLOCKS from the arrival Y (abortable unless already held), until
-- the run is complete (arrivalComplete); after that, nil.
-- Returns {phase,target,direction,abortable} or nil.
function AP:altitudeSnapshot(io)
    if self.active then return self.handover==nil and copy(self.altitudeStatus) or nil end
    local anchor=io and io.positionAnchor
    local entry=self.route and self.route.entries and self.route.entries[self.route.index or 1]
    local y=io and io.vessel and io.vessel.altitude
    if self.state~="ARRIVAL" or not finite(self.arrivalAltitude) or not finite(y) or
        not anchor or not anchor.active or not anchor.point or not entry or
        anchor.point.x~=entry.x or anchor.point.z~=entry.z or
        arrivalComplete(self,io,anchor,entry) or
        math.abs(y-self.arrivalAltitude)<=AP.ALTITUDE_REACHED_BLOCKS then return nil end
    return {phase="ANCHORED",target=self.arrivalAltitude,direction=y>self.arrivalAltitude and "DESCENT" or "CLIMB",
        abortable=self.arrivalHeld~=true}
end
-- Summary: ABORT DESCENT / ABORT CLIMB: return to cruise on an approach, or hold her height when anchored.
-- On an approach (phase APPROACH) the route keeps cruise altitude for this waypoint
-- (route.altitudeAbort) and holds cruise through the anchored stop.
-- Anchored (waiting, or after final arrival) the altitude target becomes
-- her present Y (route.altitudeHold, or the arrival Y). Returns true and a
-- message, or false when no abortable change is in progress.
function AP:abortAltitudeChange(io,controls)
    local status=self:altitudeSnapshot(io)
    if not status or status.abortable~=true then return false,"NO ALTITUDE CHANGE TO ABORT" end
    local word=status.direction=="CLIMB" and "CLIMB" or "DESCENT"
    if status.phase=="APPROACH" then
        local cruiseY=RouteGuidance.cruiseAltitude(self.config,NavigationSettings.values(self.config,"autopilot"))
        self.route.altitudeAbort=self.route.index;self.altitudeStatus=nil
        if controls and cruiseY then controls.targets.altitude=cruiseY end
        log(self,string.format("%s ABORTED; HOLDING CRUISE Y %.1f",word,cruiseY or 0))
        return true,word.." ABORTED"
    end
    local y=io.vessel.altitude
    if controls then controls.targets.altitude=y end
    if self.active then self.route.altitudeHold={index=self.route.index,y=y};self.altitudeStatus=nil
    else self.arrivalAltitude=y;self.arrivalHeld=true end
    log(self,string.format("%s HELD AT Y %.1f",word,y))
    return true,word.." HELD"
end
-- Every AP status display (navigator, heading displays, remote AP) shows this, so
-- they always agree: FINAL replaces DECEL during course guidance's final approach.
function AP:displayState(io)
    local state=self:reportedState(io)
    if state=="DECEL" and self.active==true and self.course and self.course.final==true then return "FINAL" end
    if (state=="ACCEL" or state=="DECEL" or state=="CRUISE") and self.active and self.course and
        not self.course.final and self.course.speedLimitSource=="TRACKING" then return "REJOIN" end
    return state
end
-- Summary: Build current route progress, destination and engagement availability.
function AP:snapshot(io,controls,now)
    local ready,why=self:ready(io,controls,now)
    local reason=self.reason
    if self.active and finite(now) then
        -- Route guidance runs in the propulsion worker. If it has not run
        -- recently, say so instead of showing a silent, blank ALIGN.
        local last=self.updatedAt or self.engagedAt
        if finite(last) and now-last>3 then
            reason="AUTOPILOT NOT UPDATING: "..tostring(io.propulsionWorkerError or "PROPULSION WORKER STALLED")
        elseif not reason and (self.state=="ALIGN") and finite(self.acqSince) and now-self.acqSince>20 then
            local heading=io.thrust and io.thrust.headingControl
            if heading and heading.available~=true and heading.reason then
                reason="HEADING CONTROL: "..tostring(heading.reason)
            else reason=self.acqDetail end
        end
        local entry=self.route and self.route.entries and self.route.entries[self.route.index or 1]
        local p=io.vessel and io.vessel.position
        if entry and type(p)=="table" and finite(p.x) and finite(p.z) and not finite(self.distance) then
            local dx,dz=entry.x-p.x,entry.z-p.z
            self.distance=math.sqrt(dx*dx+dz*dz)
            if not finite(self.headingTarget) and self.distance>.01 then self.headingTarget=bearing(dx,dz) end
        end
    end
    local draft=copy(self.draft);draft.altitude=draft.altitude or controls.targets.altitude
    draft.label=AP.label(draft)
    -- Upcoming waypoints guidance will stop and pivot at carry forcedStop and the
    -- reason, so the ROUTE page holds their AT WP choice on stop and says why.
    local route=copy(self.route)
    if self.active and type(route)=="table" and route.kind=="waypoints" and type(route.entries)=="table" then
        local tuning=NavigationSettings.values(self.config,"autopilot")
        for i=route.index or 1,#route.entries-1 do
            local plan,turnWhy=RouteGuidance.turnCheck(self,i,tuning)
            if plan and plan.pivot then route.entries[i].forcedStop=true;route.entries[i].forcedReason=turnWhy end
            -- The final approach locks the current waypoint's choice (AP:waypointChoiceLocked).
            local locked,lockWhy=self:waypointChoiceLocked(i)
            if locked then route.entries[i].choiceLocked=true;route.entries[i].lockReason=lockWhy end
        end
    end
    return {active=self.active,state=self:reportedState(io),displayState=self:displayState(io),reason=reason,available=ready and not self.active,
        engageReason=why,destination=draft,playlist=copy(self.playlist),route=route,distance=self.distance,
        cruiseSpeed=self.cruiseSpeed,requestedSpeed=self.speedTarget,requestedHeading=self.headingTarget,
        crossTrack=self.crossTrack,crossSpeed=self.crossSpeed,sidewaysDemand=self.sideways,
        routeHeading=self.routeHeading,primaryIdle=self.primaryIdle==true,
        guidance=RouteGuidance.snapshot(self),approachSpeedLimit=self.approachLimit,stoppingDistance=self.stoppingDistance,
        handover=self:handoverSnapshot(now),altitudeChange=self:altitudeSnapshot(io),
        library=self.library:snapshot(now)}
end
AP.bearing=bearing
AP.log=log
return AP
