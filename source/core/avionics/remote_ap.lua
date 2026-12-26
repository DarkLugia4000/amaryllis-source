local Mathx = require("avionics.mathx")
-- Section: Remote command service | Authenticated requests serviced by core's supervisor.
-- Core's supervisor executes queued remote requests in order.
local Ops={}
local INPUTS={"prop_forward","prop_reverse","left_press","left_lift","right_press","right_lift",
    "ap_disconnect","altitude_up","altitude_down"}
local function copy(v) if type(v)~="table" then return v end;local r={};for k,x in pairs(v) do r[k]=copy(x) end;return r end
local finite = Mathx.finite
local function id(s) return type(s)=="string" and #s>0 and #s<=100 and s:match("^[%w_%.:%-]+$") end
local MANAGEMENT={
    manage_altitude=true,
    manage_start="start_systems",manage_pause="pause_systems",manage_resume="resume_systems",
    manage_stop="systems_stop",manage_anchor="anchor_engage",manage_release="anchor_cancel",
    update_check=true,update_install=true
}
-- Exposed so remote_install.lua's wire-level gate checks the same canonical
-- action set instead of guessing it from a naming convention.
Ops.MANAGEMENT=MANAGEMENT
function Ops.new(io,flight,deps)
    deps=deps or {}
    return setmetatable({io=io,flight=flight,pilotRevision=0,queue={},results={},order={},
        epoch=deps.epoch or function() return os.epoch("utc") end,
        permission=deps.permission or function(pair,action)
            local grant=(os.__amaryllisRemotePermissions or {})[pair]
            if grant==true then return true end
            if type(grant)~="string" then return false end
            if not action then return grant~="" end
            local category=(action=="update_check" or action=="update_install") and "C" or
                (action=="manage_start" or action=="manage_pause" or action=="manage_resume" or action=="manage_stop") and "F" or "N"
            return grant:find(category,1,true)~=nil
        end},
        {__index=Ops})
end
function Ops:alive()
    local now=self.io:nowSeconds();local at=self.io.propulsionHeartbeat
    return finite(at) and now>=at and now-at<3
end
-- Summary: Invalidate reviewed commands and schedule any pocket-owned route for cancellation.
-- No-op without a reason, so an unrelated change (e.g. another pocket's
-- access grant) does not force every paired pocket to review again.
function Ops:invalidate(reason)
    if not reason then return end
    self.pilotRevision=self.pilotRevision+1
    self.cancelPending=reason
end
-- Section: Remote command service | Authenticated requests serviced by core's supervisor.
-- Summary: Identify local pilot activity that supersedes a queued remote operation.
function Ops:pilotAction(action)
    local kind=type(action)=="table" and action.type
    if kind and ({ap_engage=true,ap_saved_engage=true,ap_route_engage=true,ap_disengage=true,anchor_engage=true,anchor_cancel=true,cockpit_mode=true,
        start_systems=true,pause_systems=true,resume_systems=true,systems_stop=true,systems_stop_confirm=true,
        restart_systems=true,emergency_kill_lift=true,
        kill_lift=true,altitude_disengage=true,altitude_engage=true})[kind] then
        self:invalidate("ONBOARD PILOT OVERRIDE")
    end
end
-- Summary: Evaluate the neutral-input gate for the current remote command.
function Ops:neutral(now)
    local c=self.flight.controls
    if not c or type(c.fresh)~="function" then return false,"COCKPIT INPUT VERIFICATION UNAVAILABLE" end
    local fresh,why=c:fresh(self.io,now)
    if not fresh then return false,why or "FRESH COCKPIT INPUTS REQUIRED" end
    for _,key in ipairs(INPUTS) do if self.io.inputs.raw[key]~=0 then return false,"PILOT INPUT ACTIVE; REMOTE REQUEST REJECTED" end end
    return true
end
local function key(sender,pair,command) return tostring(sender)..":"..pair..":"..command end
-- Summary: Publish a bounded issue list from the current Core snapshot, with faults before warnings.
-- Core has no access to the Navigator's UI module, so this is a separate,
-- pocket-sized pass over the same snapshot fields as Navigator's
-- UI:currentIssues/issue() (source/library/packages/navigation/ui.lua).
-- Keep the two in sync when a fault, warning or tone rule changes.
local function pocketIssues(session)
    local runtime=os.__amaryllisRuntime
    if not runtime or runtime.session~=session or runtime.running==false then return nil end
    local now=os.clock()
    if not finite(runtime.publishedAt) or now<runtime.publishedAt or now-runtime.publishedAt>3 or
        type(runtime.snapshot)~="table" then return nil end
    local snapshot=runtime.snapshot
    local entries,warnings,seen={},{},{}
    local function add(text,tone)
        if type(text)~="string" or text=="" then return end
        text=text:gsub("[%c]"," "):sub(1,180)
        local existing=seen[text]
        if existing then
            if tone=="red" then existing.tone=tone end
            return
        end
        local entry={text=text,tone=tone}
        seen[text]=entry
        entries[#entries+1]=entry
    end
    local systems=snapshot.systemsStartup or {}
    local identity=snapshot.identityConflict or {}
    if (snapshot.emergencyLift or {}).latched then add("KILL LIFT ARMED","red") end
    if identity.active then add(identity.text or "IDENTITY CONFLICT","red") end
    if (snapshot.assembly or {}).state=="DISASSEMBLED" then
        add("VESSEL DISASSEMBLED","yellow")
    else
        if systems.phase=="ABORTED" or systems.phase=="SUSPENDED" then
            add(systems.reason or "LIFT CONTROL "..systems.phase,"red")
        end
        if systems.active and (snapshot.propulsionPower or {}).state=="OFF" then
            add("DRIVETRAIN FAIL: PROPULSION POWER LINK OFF","red")
        elseif systems.phase=="READY" and ((snapshot.settings or {}).thrust or {}).enabled~=false then
            local heading=(snapshot.thrust or {}).headingControl or {}
            if heading.state=="UNAVAILABLE" then add(heading.reason or "HEADING CONTROL UNAVAILABLE","red")
            elseif heading.state=="SATURATED" then add(heading.reason or "HEADING CONTROL SATURATED","yellow") end
        end
        for _,fault in ipairs(snapshot.faults or {}) do
            if type(fault)=="string" then add(fault,fault:find("CHECK BOILER",1,true) and "yellow" or "red") end
        end
        local lift=snapshot.balancedLift or {}
        if systems.active and (lift.phase=="INFEASIBLE" or (systems.phase=="READY" and lift.phase=="UNAVAILABLE")) then
            add(lift.reason or "LIFT CAPACITY UNAVAILABLE","red")
        elseif lift.targetUnreachable then add(lift.reason or "TARGET ALTITUDE UNREACHABLE","yellow") end
        if systems.active and systems.phase~="PAUSED" then
            local trim=snapshot.trimControl or {}
            add(trim.coarseSteamTrimReason,"yellow")
            if trim.authorityLimited then add("TRIM AUTHORITY LIMITED","yellow") end
            if (snapshot.altitudeControl or {}).saturated then add("ALTITUDE CONTROL SATURATED","yellow") end
        end
    end
    local motion=snapshot.motionWarnings or {}
    if motion.active then add(motion.text or "MOTION WARNING",motion.tone=="red" and "red" or "yellow") end
    local fleet=snapshot.fleetBoot or snapshot.fleetStartup or {}
    if fleet.blocked or fleet.ready==false then add(fleet.reason or "FLEET NOT READY","yellow") end
    add(systems.warning,"yellow")
    add(systems.pauseTimeout,"yellow")
    add((snapshot.emergencyLift or {}).persistenceWarning,"yellow")
    local issues={}
    for _,entry in ipairs(entries) do
        if entry.tone=="red" then issues[#issues+1]=entry else warnings[#warnings+1]=entry end
        if #issues==16 then return issues end
    end
    for i=1,math.min(16-#issues,#warnings) do issues[#issues+1]=warnings[i] end
    return issues
end
-- Summary: Identify who owns the selected Y using cached flight state and vessel age.
-- Distinguish a stored preset, an editable launch target and a live hold at confirmation.
local function altitudeMode(f,io,now)
    local ap=io.autopilot
    if not f.controls or not f.config or not f.activeSystemsRun then return nil,"ALTITUDE CONTROL UNAVAILABLE" end
    if ap and (ap.active or (ap.state=="ARRIVAL" and ap:reportedState(io)=="ARRIVAL")) then
        return nil,"AP CONTROLS ALTITUDE"
    end
    if f.emergency.latched or f.shutdownJob or f.stopReview or f:isTuning() or f:hasMaintenance() or
        (f.restart and (f.restart.job or f.restart.saved)) then
        return nil,"SYSTEMS OPERATION ACTIVE"
    end
    local run=f:activeSystemsRun()
    local preset=f.systemsPaused or f.systemsPauseJob or not run
    local v=io.vessel
    if not v or not v.valid or not finite(v.altitude) or not finite(v.at) or
        now<v.at or now-v.at>(io.config.network.sensor_stale_seconds or 3) then
        return nil,"FRESH ALTITUDE REQUIRED"
    end
    if not f.controls or not finite(f.controls.targets.altitude) then return nil,"NO SELECTED ALTITUDE" end
    if preset then return "PRESET" end
    return run.phase=="READY" and "HOLD" or "LAUNCH"
end

-- Summary: Recheck the reviewed selector and apply the requested world Y through cockpit targets.
-- The flight loop consumes this selection on its next control tick or systems start.
-- Preserve the anchor, AP draft, controller history and current lift allocation.
function Ops:setAltitude(packet,now)
    local f,io=self.flight,self.io
    local mode,why=altitudeMode(f,io,now)
    if not mode then return false,why end
    if mode~=packet.altitudeMode or math.abs(f.controls.targets.altitude-packet.previousY)>0.000001 then
        return false,"ALTITUDE SELECTION CHANGED; REVIEW AGAIN"
    end
    local limits=f.config
    if not finite(limits.minimum_world_y) or not finite(limits.altitude_ceiling) or
        limits.minimum_world_y>=limits.altitude_ceiling or packet.targetY<limits.minimum_world_y or
        packet.targetY>limits.altitude_ceiling then return false,"ALTITUDE OUTSIDE CORE LIMITS" end
    local allowed,reason=io:routeAllowed()
    if not allowed then return false,reason end
    allowed,reason=f.assemblyGate(io,now)
    if not allowed then return false,reason end
    local fresh,issue,_,sample=f.controls:fresh(io,now)
    if not fresh then return false,issue end
    if sample.raw.altitude_up~=0 or sample.raw.altitude_down~=0 then return false,"PILOT ALTITUDE INPUT ACTIVE" end
    if mode~="PRESET" then
        local ready,guardReason=f:systemsGuard(io,now,f:activeSystemsRun())
        if not ready then return false,guardReason end
    end
    f.controls.targets.altitude=packet.targetY
    return true,(mode~="PRESET" and "ALTITUDE SET Y " or "ALTITUDE PRESET Y ")..tostring(packet.targetY)
end

-- Summary: Build bounded remote command and route progress from cached core state.
function Ops:status(pair)
    local ap=self.io.autopilot;local v=self.io.vessel or {}
    local entry=ap and ap.route and ap.route.entries and ap.route.entries[ap.route.index or 1]
    local now=self.io:nowSeconds()
    local stale=(self.io.config.network or {}).sensor_stale_seconds or 3
    local fresh=v.valid==true and finite(v.at) and now>=v.at and now-v.at<=stale
    local position=fresh and not v.positionUnavailable and v.position
    local systems=self.flight.systemsSnapshot or {}
    local run=self.flight.activeSystemsRun and self.flight:activeSystemsRun()
    local access=self.permission(pair)
    local mode,blocked=altitudeMode(self.flight,self.io,now)
    -- Older docked clients read the aliases until their next provisioning.
    return {access=access,enabled=access,permitted=access,management=access,
        coreAlive=self:alive(),session=self.io.session,pilotRevision=self.pilotRevision,
        x=position and finite(position.x) and position.x or nil,
        z=position and finite(position.z) and position.z or nil,
        systems=self.flight.systemsPauseJob and "PAUSING" or systems.phase or (run and run.phase) or "STOPPED",
        systemsActive=run~=nil or self.flight.shutdownJob~=nil,
        systemsReason=self.flight.systemsPauseJob and self.flight.systemsPauseJob.reason or systems.reason,
        airborne=run and run.airborne==true,update=copy(self.updateStatus),
        issues=pocketIssues(self.io.session),
        generation=self.pilotRevision,reason=not access and "REMOTE ACCESS REQUIRED ON CORE" or nil,
        active=ap and ap.active==true or false,
        owned=ap and ap.active and ap.remoteOwner==pair or false,
        state=ap and (type(ap.reportedState)=="function" and ap:reportedState(self.io) or ap.state) or "OFF",
        displayState=ap and type(ap.displayState)=="function" and ap:displayState(self.io) or nil,
        apReason=ap and ap.reason,destination=entry and copy(entry) or nil,
        distance=ap and ap.distance,altitude=fresh and v.altitude or nil,speed=fresh and v.forwardSpeed or nil,
        navAllowed=self.permission(pair,"manage_altitude"),flightAllowed=self.permission(pair,"manage_start"),
        coreAllowed=self.permission(pair,"update_check"),
        selectedAltitude=self.flight.controls and self.flight.controls.targets.altitude,
        altitudeMode=mode,altitudeBlock=blocked,
        minimumY=self.flight.config and self.flight.config.minimum_world_y,
        maximumY=self.flight.config and self.flight.config.altitude_ceiling,
        verticalSpeed=fresh and finite(v.verticalSpeed) and v.verticalSpeed or nil,
        digitalAnchor=self.io.positionAnchor and self.io.positionAnchor.active==true or false,
        queued=#self.queue}
end
-- Summary: Validate, correlate and queue an authenticated remote operation.
function Ops:request(sender,pair,p)
    if p.action=="remote_status" or p.action=="ap_status" then return self:status(pair) end
    if not id(p.commandID) then return {status="REJECTED",reason="INVALID COMMAND ID"} end
    local k=key(sender,pair,p.commandID)
    if p.action=="remote_result" or p.action=="ap_result" then
        return copy(self.results[k] or {status="UNKNOWN",reason="COMMAND NOT KNOWN IN THIS CORE SESSION"})
    end
    local management=MANAGEMENT[p.action]
    if not management and p.action~="ap_send" and p.action~="ap_cancel" then
        return {status="REJECTED",reason="UNSUPPORTED REMOTE ACTION"}
    end
    -- Repeats return the original result, including a pending command, without another execution.
    if self.results[k] then return copy(self.results[k]) end
    local revision=p.pilotRevision
    if revision==nil and not management then revision=p.generation end
    local why
    if p.coreSession~=self.io.session then why="CORE SESSION CHANGED; REVIEW REQUEST AGAIN"
    elseif not self:alive() then why="CORE SUPERVISOR UNAVAILABLE"
    elseif not self.permission(pair,p.action) then why="REMOTE ACCESS REQUIRED ON CORE"
    elseif revision~=self.pilotRevision then why="ONBOARD AUTHORITY CHANGED; REVIEW REQUEST AGAIN"
    elseif not finite(p.sentAt) or p.sentAt>self.epoch()+1000 or self.epoch()-p.sentAt>6000 then why="REMOTE COMMAND EXPIRED"
    elseif #self.queue>=8 then why="REMOTE REQUEST QUEUE FULL" end
    if why then return {status="REJECTED",reason=why} end
    if p.action=="manage_altitude" then
        if not finite(p.targetY) or not finite(p.previousY) or
            (p.altitudeMode~="PRESET" and p.altitudeMode~="HOLD" and p.altitudeMode~="LAUNCH") then
            return {status="REJECTED",reason="INVALID ALTITUDE REQUEST"}
        end
        p={action=p.action,commandID=p.commandID,sentAt=p.sentAt,
            targetY=p.targetY,previousY=p.previousY,altitudeMode=p.altitudeMode}
    elseif p.action=="ap_send" then
        local d=p.destination
        if type(d)~="table" then return {status="REJECTED",reason="DESTINATION MISSING"} end
        -- Build a destination record from the request coordinates, altitude and cruise speed.
        d={name="Remote CMD",x=d.x,z=d.z,altitude=d.altitude,cruiseSpeed=d.cruiseSpeed}
        local ap=self.flight:ensureAutopilot(self.io)
        if not ap:validDraft(d,true) then return {status="REJECTED",reason="DESTINATION / SPEED / ALTITUDE INVALID"} end
        p={action=p.action,destination=d,commandID=p.commandID,sentAt=p.sentAt,
            releaseAnchor=p.releaseAnchor==true}
    else
        p={action=p.action,commandID=p.commandID,sentAt=p.sentAt,
            releaseId=type(p.releaseId)=="string" and #p.releaseId<=100 and p.releaseId or nil}
    end
    while #self.order>=64 do
        local oldest=self.order[1]
        if self.results[oldest] and (self.results[oldest].status=="PENDING" or
            self.epoch()-self.results[oldest].createdAt<15000) then return {status="REJECTED",reason="REMOTE RESULT BUFFER BUSY"} end
        table.remove(self.order,1);self.results[oldest]=nil
    end
    self.results[k]={status="PENDING",commandID=p.commandID,createdAt=self.epoch(),reason="WAITING FOR CORE VALIDATION"}
    self.order[#self.order+1]=k
    self.queue[#self.queue+1]={sender=sender,pair=pair,key=k,packet=p,pilotRevision=revision}
    return copy(self.results[k])
end
-- Summary: Apply an authorized management command through Flight or hand update work to the console.
function Ops:manage(item,now)
    local p,f,io=item.packet,self.flight,self.io
    if p.action=="update_check" or p.action=="update_install" then
        if self.updateJob then return false,"CORE UPDATE BUSY" end
        local offer=self.updateStatus
        if p.action=="update_install" and not (offer and offer.phase=="AVAILABLE" and
            type(p.releaseId)=="string" and p.releaseId==offer.releaseId) then
            return false,"CHECK FOR UPDATES FIRST"
        end
        self.updateJob=item
        self.updateStatus={phase=p.action=="update_check" and "CHECKING" or "PREPARING",
            label=offer and offer.label,releaseId=p.releaseId}
        os.queueEvent("amaryllis_remote_update")
        return true,self.updateStatus.phase
    end
    if p.action=="manage_altitude" then return self:setAltitude(p,now) end
    if p.action=="manage_stop" then
        if f.stopReview then return false,"ONBOARD STOP REVIEW ACTIVE" end
        local accepted,reason=f:request(io,{type="systems_stop"},now)
        if not accepted then return false,reason end
        return f:request(io,{type="systems_stop_confirm",token=f.stopReview.token},io:nowSeconds())
    end
    return f:request(io,{type=MANAGEMENT[p.action]},now)
end

-- Summary: Execute one update on the console worker, keeping downloads off the flight supervisor.
function Ops:workUpdate(worker)
    local item=self.updateJob
    if not item or item.running then return end
    item.running=true
    local function authorized()
        return self:alive() and self.permission(item.pair,item.packet.action) and item.pilotRevision==self.pilotRevision
    end
    local function report(phase)
        self.updateStatus.phase=phase
    end
    local ok,result
    if authorized() then ok,result=pcall(worker,item.packet,authorized,report) end
    self.updateStatus=ok and result or {phase="FAILED",reason=tostring(result or "REMOTE UPDATE AUTHORITY CHANGED")}
    self.updateJob=nil
end

-- Summary: Apply the queued remote action through core's flight request interface.
function Ops:execute(item,now)
    local io,f,p=self.io,self.flight,item.packet
    if not self:alive() then return false,"CORE SUPERVISOR UNAVAILABLE" end
    if self.epoch()-p.sentAt>6000 then return false,"REMOTE COMMAND EXPIRED BEFORE EXECUTION" end
    if item.pilotRevision~=self.pilotRevision then return false,"ONBOARD COMMAND TAKES PRIORITY" end
    if not self.permission(item.pair,item.packet.action) then return false,"REMOTE ACCESS REVOKED" end
    if MANAGEMENT[p.action] then return self:manage(item,now) end
    local ap=f:ensureAutopilot(io)
    if p.action=="ap_cancel" then
        if not ap.active or ap.remoteOwner~=item.pair then return false,"THIS REMOTE DOES NOT OWN THE ACTIVE ROUTE" end
        ap:disengage(io,f.controls,"AP CANCELLED FROM REMOTE",now)
        return true,"AP DISENGAGED"
    end
    if ap.active then return false,"AUTOPILOT ALREADY ACTIVE; ROUTE REPLACEMENT REFUSED" end
    if (f.isLiftKillLatched and f:isLiftKillLatched()) or f.shutdownJob or f.stopReview or (f.isTuning and f:isTuning()) or (f.hasMaintenance and f:hasMaintenance()) or
        (f.restart and (f.restart.job or f.restart.saved)) then return false,"SYSTEMS STOP / KILL / OPERATION IN PROGRESS" end
    local run=f.activeSystemsRun and f:activeSystemsRun()
    if not f.enabled or (run and run.phase~="READY") then return false,"ESTABLISH ALTITUDE HOLD ONBOARD FIRST" end
    local neutral,why=self:neutral(now);if not neutral then return false,why end
    if io.identityReady~=true then return false,"CORE IDENTITY UNVERIFIED" end
    if type(io.assemblyGate)=="function" then local ok,reason=io:assemblyGate(now);if not ok then return false,reason end end
    if type(io.routeAllowed)=="function" then local ok,reason=io:routeAllowed();if not ok then return false,reason end end
    local anchor=io.positionAnchor
    if anchor and anchor.active and not p.releaseAnchor then return false,"CONFIRM DIGITAL ANCHOR RELEASE" end
    local ready,reason=ap:ready(io,f.controls,now,p.destination,p.releaseAnchor)
    if not ready then return false,reason end
    -- All preflight checks use cached data. No provider calls or saves occur in this transaction.
    local previous=ap.draft;local previousRoute=ap.route;local previousAltitude=f.controls.targets.altitude
    ap.draft=copy(p.destination)
    if anchor and anchor.active then io.positionAnchor=nil end
    local ok,accepted,issue=pcall(f.request,f,io,{type="ap_engage"},now)
    io.positionAnchor=anchor
    if not ok or not accepted then
        if ap.active then pcall(ap.cancel,ap,io,f.controls,"REMOTE ENGAGE FAILED; SELECTED MODES RETAINED") end
        ap.route=previousRoute;ap.draft=previous;f.controls.targets.altitude=previousAltitude
        return false,ok and issue or tostring(accepted)
    end
    -- Remote CMD is transient; retain navigator's destination editor.
    ap.draft=previous
    if anchor and anchor.active then anchor:cancel(nil,"REMOTE ROUTE ACCEPTED; DIGITAL ANCHOR RELEASED") end
    ap.remoteOwner=item.pair
    return true,"AUTOPILOT ENGAGED; ARRIVAL WILL ANCHOR AT DESTINATION"
end
-- Summary: Service the next remote operation after higher-priority ship work.
function Ops:step(now)
    local ap=self.io.autopilot
    if ap and ap.active and ap.remoteOwner and not self.cancelPending then
        local fresh=self.flight.controls and self.flight.controls:fresh(self.io,now)
        local moving=false
        if fresh then for _,name in ipairs(INPUTS) do if self.io.inputs.raw[name]~=0 then moving=true;break end end end
        if moving then
            self:invalidate("PILOT INPUT OVERRIDE")
        elseif not self.permission(ap.remoteOwner,"manage_altitude") then
            self:invalidate("REMOTE ACCESS REVOKED")
        end
    end
    if self.cancelPending then
        if ap and ap.active and ap.remoteOwner then ap:cancel(self.io,self.flight.controls,self.cancelPending) end
        self.cancelPending=nil
    end
    local item=table.remove(self.queue,1)
    if item then
        local ok,accepted,reason=pcall(self.execute,self,item,now)
        self.results[item.key]={status=ok and accepted and "ACCEPTED" or "REJECTED",
            commandID=item.packet.commandID,createdAt=self.epoch(),reason=ok and reason or ("REMOTE REQUEST ERROR: "..tostring(accepted))}
        if type(os.__amaryllisLog)=="function" then
            pcall(os.__amaryllisLog,"Remote "..item.packet.action.." #"..item.sender..": "..
                self.results[item.key].status.." / "..tostring(self.results[item.key].reason),"core.remote-ap")
        end
    end
end
return Ops
