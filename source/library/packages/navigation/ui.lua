-- Section: Navigator graphics | Cached telemetry, pixel pages and operator actions.
-- The navigator owns presentation and requests. Core retains actuator authority.
local P=require('avionics.pixels')
-- UNAVAILABLE_NOTICE_SECONDS: how long an unavailable ENGAGE AP, START ROUTE or GO TO
-- button shows, in place of its label, the reason it cannot be used after a touch.
local UI={KILL_REVIEW_SECONDS=10,UNAVAILABLE_NOTICE_SECONDS=3,REJECTED_NOTICE_SECONDS=8,CREDITS_SCROLL_MAX=80}
UI.PAGES={'FLIGHT','NAV','SHIP','SETTINGS'}
local quads={'FL','FR','BL','BR'}
local roles={FL='lb',FR='rb',BL='ls',BR='rs'}
-- Summary: Validate finite telemetry or editor numbers before arithmetic.
local function finite(v) return type(v)=='number' and v==v and math.abs(v)<math.huge end
-- Summary: Copy small actions and snapshots independently of mutable editor state.
local function copy(v)
    if type(v)~='table' then return v end
    local out={};for k,x in pairs(v) do out[k]=copy(x) end
    return out
end
-- Summary: Format an available measurement, retaining unavailable fields as dashes.
local function number(v,decimals,signed)
    if not finite(v) then return '--' end
    return string.format('%'..(signed and '+' or '')..'.'..(decimals or 1)..'f',v)
end
-- Summary: Resolve receipt freshness without extending control validity.
local function live(s) return s.displayStale~=true and s.dataFresh~=false and s.stale~=true end
-- Summary: Identify explicit disassembly from the core's assembly observations.
local function disassembled(s)
    local a=s.assembly or s.assemblyStatus or {}
    return a.state=='DISASSEMBLED' or a.assembled==false or (s.vessel or {}).assembled==false
end
-- Summary: Read a current vessel field only while its cached sample is valid.
local function vessel(s,key)
    local v=s.vessel or {}
    return live(s) and v.valid~=false and (v.validFields or {})[key]~=false and v[key..'Valid']~=false and v[key] or nil
end
-- Summary: Name the startup step while systems launch, or nil once launch is complete.
-- Launch runs from systems start (PROBING, VERIFYING, OPENING STEAM VENTS, STATIC
-- INFLATION, CAPTURING PITCH ZERO, ACQUIRING SEL ALT) until core captures the
-- hover baseline and reports phase READY. Reads systemsStartup.displayPhase;
-- core also reports READY there during MAIN_LIFT after the pilot changes the
-- selected altitude, which this names ACQUIRING SEL ALT.
local function launchStep(system)
    local phase=system.phase
    if system.active~=true or (phase~='PROBING' and phase~='VERIFYING' and
        phase~='VENT_IGNITION' and phase~='MAIN_LIFT' and phase~='LAUNCH') then return nil end
    local step=system.displayPhase
    if step==nil or step=='READY' then
        step=system.phase=='MAIN_LIFT' and 'ACQUIRING SEL ALT' or system.phase or 'STARTING'
    end
    return (tostring(step):gsub('_',' '))
end
-- Summary: Select the first current issue for the common message line.
-- Reads receipt validity, assembly, emergency, fleet and fault state to choose one current status message.
-- With nothing to report it describes the systems: LAUNCH PHASE: <step> during launch,
-- SYSTEMS RESTARTING during a restart, SYSTEMS NORMAL once airborne and holding altitude
-- (phase READY), and an empty message while systems are stopped. The third result is true
-- for these system-state lines, which the ISSUES list shows only in place of an empty list.
local function issue(r,s)
    if not live(s) then return 'WAITING FOR FRESH CORE STATUS','yellow' end
    if disassembled(s) then return 'VESSEL DISASSEMBLED','red' end
    local kill=s.emergencyLift or {}
    if kill.latched then return 'KILL LIFT ARMED','red' end
    local fleet=s.fleetBoot or s.fleetStartup or {}
    if fleet.blocked or fleet.ready==false then return fleet.reason or 'FLEET NOT READY','yellow' end
    if (s.identityConflict or {}).active then return s.identityConflict.text or 'IDENTITY CONFLICT','red' end
    if #(s.faults or {})>0 then local fault=tostring(s.faults[1]);return fault,fault:find('CHECK BOILER',1,true) and 'yellow' or 'red' end
    local motion=s.motionWarnings or {}
    if motion.active then return motion.text or 'MOTION WARNING',motion.tone or 'yellow' end
    -- Core's refusal of the latest request, for REJECTED_NOTICE_SECONDS after its answer.
    local request=s.bridgeRequest or {}
    if request.status=='REJECTED' and type(request.answeredAt)=='number' and
        os.clock()-request.answeredAt<UI.REJECTED_NOTICE_SECONDS then
        return request.reason or 'REQUEST REJECTED','yellow'
    end
    local systems=s.systemsStartup or {}
    if systems.phase=='PAUSING' then return systems.reason or 'PAUSING SYSTEMS','yellow',true end
    if systems.pauseTimeout then return systems.pauseTimeout,'yellow' end
    if (s.trimControl or {}).forceLevel then return 'LEVELING IN PROGRESS','yellow',true end
    local ap=s.autopilot or {}
    -- An accepted systems run supersedes the earlier shutdown cancellation.
    -- Keep other AP failure reasons visible, including while AP is inactive.
    local oldStop=systems.active==true and ap.active~=true and
        (ap.reason=='STOP SYSTEMS' or ap.reason=='SYSTEMS STOPPED')
    -- AP retains its cancellation after disarm. The live emergency latch
    -- above owns the kill warning, just as systems and heading own pause and power.
    local oldCancellation=ap.active~=true and
        (ap.reason=='PAUSING SYSTEMS' or ap.reason=='PROPULSION DISABLED' or ap.reason=='KILL LIFT')
    if ap.reason and not oldStop and not oldCancellation then return ap.reason,'yellow' end
    if r.actionNotice or r.settingsNotice then return r.actionNotice or r.settingsNotice,'yellow' end
    if systems.phase=='ABORTED' then return systems.reason or 'SYSTEMS ABORTED','red' end
    if systems.active~=true then return '','green',true end
    if systems.phase=='SUSPENDED' then return 'LIFT TELEMETRY RECOVERY','yellow',true end
    local step=launchStep(systems)
    if step then return 'LAUNCH PHASE: '..step,'yellow',true end
    if systems.phase=='RESTARTING' then return 'SYSTEMS RESTARTING','yellow',true end
    local thrust=(s.settings or {}).thrust or {}
    if thrust.enabled==false and thrust.enableAvailable==false and thrust.enableReason and
        thrust.enableReason~='NO PROPULSION POWER' then
        return 'PROPULSION: '..thrust.enableReason,'yellow'
    end
    return 'SYSTEMS NORMAL','green',true
end
-- Summary: Gate outgoing actions against current receipt, assembly and emergency locks.
-- Stop, cancellation and the emergency kill remain available during fleet faults.
-- Returns true, or false and (for the stale-core, disassembly, fleet and kill-lift locks)
-- a short reason an unavailable engage button shows in place of its label
-- (UI:engageButton); the status message line keeps its longer wording (issue()).
-- Callers that test only the first value are unaffected.
local function allowed(s,a)
    if not live(s) then return false,'CORE STALE' end
    local stop={emergency_kill_lift=true,disarm_lift_kill=true,systems_stop=true,systems_stop_confirm=true,
        systems_stop_cancel=true,ap_disengage=true,ap_handover_skip=true,ap_altitude_abort=true,anchor_cancel=true,tuning_stop=true,tuning_cancel=true,
        maintenance_cancel=true,propulsion_disable=true}
    local kill=s.emergencyLift or {}
    if (a.type=='emergency_kill_lift' or a.type=='disarm_lift_kill') and (kill.pending or kill.disarming or kill.phase=='KILLING' or kill.phase=='RECHECKING AFTER REBOOT') then return false end
    if stop[a.type] then return true end
    if a.type=='start_systems' then
        local sys=s.systemsStartup or {}
        if kill.latched then return false,'KILL LIFT ARMED' end
        if (s.propulsionPower or {}).state=='OFF' then return false,'NO PROPULSION POWER' end
        if sys.active then return false,'SYSTEMS ALREADY ACTIVE' end
        if sys.available~=true then return false,sys.reason or 'START REQUIREMENTS NOT MET' end
    end
    if a.type=='restart_systems' and (s.systemsRestart or {}).available~=true then return false,(s.systemsRestart or {}).reason end
    if a.type=='level_reset' and (s.systemsStartup or {}).phase~='READY' then return false,'WAIT FOR SYSTEMS READY' end
    if a.type=='manual_trim_adjust' or a.type=='manual_trim_reset' then
        if (s.trimControl or {}).manualTrimAvailable~=true then return false end
    end
    if a.type=='cockpit_mode' and ((s.cockpitControl or {}).available~=true or (s.autopilot or {}).active or (s.anchorControl or {}).active) then return false end
    -- Disassembly leaves settings, debug mode and lift maintenance (probe reset,
    -- hardware recheck, lift restart review and confirmation) available: they
    -- act on the lift computers, which the core also allows while disassembled.
    local maintenance=type(a.type)=='string' and a.type:match('^maintenance_')~=nil
    if disassembled(s) and a.type~='setting_update' and a.type~='debug_mode' and not maintenance then return false,'DISASSEMBLED' end
    local fleet=s.fleetBoot or s.fleetStartup or {}
    if (fleet.blocked or fleet.ready==false) and not ({setting_update=true,debug_mode=true,maintenance_probe_cycle=true})[a.type] then return false,'FLEET NOT READY' end
    if (s.emergencyLift or {}).latched and ({start_systems=true,restart_systems=true,ap_engage=true,ap_route_engage=true,ap_continue=true,ap_direct=true})[a.type] then return false,'KILL LIFT ARMED' end
    return true
end
-- Summary: Construct the graphics renderer and its local editing state.
function UI.new(monitor,config)
    if type(monitor)~='table' or type(monitor.getSize)~='function' or
        type(monitor.drawPixels)~='function' or type(monitor.setGraphicsMode)~='function' then
        return nil,'NAVIGATOR REQUIRES CC: GRAPHICS'
    end
    config=config or {}
    if monitor.setTextScale then monitor.setTextScale(config.textScale or .5) end
    return setmetatable({monitor=monitor,config=config,page='FLIGHT',shipView='PROP',navSection='MAIN',
        navMode='single',settingsView='GENERAL',settingsOffset=0,selectedDestination=1,selectedWaypoint=1,
        listOffset=0,regions={},propellerAngles={}}, {__index=UI})
end
-- Summary: Paint a bounded action using both local availability and core safety gates.
function UI:button(f,x,y,w,h,label,action,s,enabled,selected,danger)
    local permitted,reason=allowed(s,action)
    local active=enabled~=false and (action.localAction or permitted)
    f:button(x,y,w,h,label,action,active,selected,danger)
    if not active and not action.localAction then f.regions[#f.regions].reason=reason end
end
-- Summary: Paint a labelled checkbox row (Pixel checkbox), enabled when core allows its action.
-- Every on/off setting uses this: the label on the left, the box at the row's right
-- edge with an X while checked, and one touch area over the row.
function UI:checkbox(f,x,y,w,label,checked,action,s,enabled)
    local permitted,reason=allowed(s,action)
    local active=enabled~=false and (action.localAction or permitted)
    f:checkbox(x,y,w,label,checked,action,active)
    if not active and not action.localAction then f.regions[#f.regions].reason=reason end
end
-- Summary: Build a local navigation action that never leaves the renderer.
local function localAction(kind,fields)
    local a=fields or {};a.localAction=kind
    return a
end
-- Summary: Classify live controller faults for both status and issue views.
local function controllerIssues(s)
    local result={}
    if not live(s) or disassembled(s) then return result end
    local function add(axis,tone,detail)
        result[#result+1]={axis=axis,tone=tone,detail=tostring(detail)}
    end
    local sys=s.systemsStartup or {}
    local hc=(s.thrust or {}).headingControl or {}
    local trim=s.trimControl or {}
    local lift=s.balancedLift or {}
    local alt=s.altitudeControl or {}
    local thrust=(s.settings or {}).thrust or {}
    local poweredOff=(s.propulsionPower or {}).state=='OFF'
    if sys.active and poweredOff then
        add('HDG','red','DRIVETRAIN FAIL: PROPULSION POWER LINK OFF')
    elseif sys.phase=='READY' and thrust.enabled~=false then
        if hc.state=='UNAVAILABLE' then add('HDG','red',hc.reason or 'HEADING CONTROL UNAVAILABLE')
        elseif hc.state=='SATURATED' then
            add('HDG','yellow',hc.reason or ('HEADING CONTROL '..(hc.state or 'SATURATED')))
        end
    end
    if sys.phase=='ABORTED' or sys.phase=='SUSPENDED' then
        add('ALT','red',sys.reason or ('LIFT CONTROL '..sys.phase))
    elseif sys.active and sys.phase~='PAUSED' then
        if lift.phase=='INFEASIBLE' or (lift.phase=='UNAVAILABLE' and sys.phase=='READY') then
            add('ALT','red',lift.reason or 'LIFT CAPACITY UNAVAILABLE')
        end
        for _,id in ipairs({'FL','FR','BL','BR'}) do
            local node=(s.nodes or {})[id] or {}
            local status=node.status or node
            local liftFailed=(status.liftControlState or node.liftControlState)=='FAULT'
            local detail=false
            for _,fault in ipairs(node.faults or {}) do
                local message=tostring(fault)
                local upper=message:upper()
                if liftFailed or upper:find('GAS',1,true) or upper:find('BOILER',1,true) then
                    add('ALT',liftFailed and 'red' or 'yellow',id..': '..message)
                    detail=true
                end
            end
            if liftFailed and not detail then add('ALT','red',id..': LIFT FAULT') end
        end
        if trim.coarseSteamTrimReason then add('ALT','yellow',trim.coarseSteamTrimReason) end
        if trim.authorityLimited then add('ALT','yellow','TRIM AUTHORITY LIMITED') end
        if lift.targetUnreachable then add('ALT','yellow',lift.reason or 'TARGET ALTITUDE UNREACHABLE') end
        if alt.saturated then add('ALT','yellow','ALTITUDE CONTROL SATURATED') end
    end
    return result
end

-- Summary: Paint the same vessel, page and status positions on every screen.
-- Reads the active page and systems snapshot, paints shared positions and records the dropdown hit area.
function UI:header(f,s)
    f:rect(5,4,3,3,'purple');f:rect(2,7,3,3,'purple');f:rect(8,7,3,3,'purple');f:rect(5,10,3,3,'purple');f:pixel(6,8,'yellow')
    f:text(17,6,'A.E.V. AMARYLLIS','white')
    -- Page name centred on the bar; the status keeps the space to its right.
    local title=self.page=='NAV' and 'NAVIGATION' or tostring(self.page)
    local titleWidth=math.min(#title*6-1,96);local titleX=math.floor((342-titleWidth)/2)
    f:text(titleX,6,title,'cyan',1,titleWidth+1)
    local statusWidth=329-(titleX+titleWidth+6)
    local ap=s.autopilot or {};local system=s.systemsStartup or {};local status,tone
    if not live(s) then status='CORE STALE';tone='yellow'
    elseif disassembled(s) then status='DISASSEMBLED';tone='purple'
    elseif ap.active then status='AP - '..tostring(ap.displayState or ap.state or 'ALIGN');tone='purple'
    elseif (s.emergencyLift or {}).latched then status='KILL ARMED';tone='red'
    elseif system.phase=='PAUSED' then status='SYSTEMS PAUSED';tone='yellow'
    elseif system.phase=='PAUSING' then status='PAUSING SYSTEMS';tone='yellow'
    elseif system.active and system.phase=='READY' then status='SYSTEMS ONLINE';tone='green'
    elseif system.active and system.phase=='SUSPENDED' then status='LIFT RECOVERY';tone='yellow'
    elseif launchStep(system) then status='SYS LAUNCHING';tone='yellow'
    elseif system.active then status='SYS '..tostring(system.displayPhase or system.phase or 'STARTING');tone='yellow'
    else status='SYSTEMS OFF';tone='gray' end
    f:text(329-math.min(#status*6-1,statusWidth),6,status,tone,1,statusWidth)
    f:line(333,8,336,11,'gray');f:line(336,11,339,8,'gray');f:line(3,19,338,19)
    f.regions[#f.regions+1]={x=197,y=0,w=145,h=19,action=localAction('systems'),enabled=true}
end
-- Summary: Paint persistent main navigation and retain clickable page regions.
-- Reads page, assembly and Credits state to paint enabled tabs and the applicable divider.
function UI:footer(f,s)
    -- Credits leaves the closing quote clear of the navigation divider.
    if self.page~='SETTINGS' or self.settingsView~='CREDITS' then
        f:line(3,195,338,195)
    end
    for i,page in ipairs(UI.PAGES) do
        f:button(3+(i-1)*85,200,81,15,page=='NAV' and 'NAVIGATION' or page,
            localAction('page',{page=page}),not (page=='NAV' and disassembled(s)),self.page==page)
    end
end
-- Summary: Place current errors or the empty-state status on the shared bottom line.
function UI:status(f,s)
    local text,tone,state=issue(self,s)
    if self.page=='FLIGHT' and not (s.emergencyLift or {}).latched then
        local chosen
        for _,entry in ipairs(controllerIssues(s)) do
            if not chosen or (chosen.tone~='red' and entry.tone=='red') then chosen=entry end
        end
        if not chosen and text=='LEVELING IN PROGRESS' then
            f.regions[#f.regions+1]={x=3,y=179,w=335,h=16,
                action=localAction('level_details'),enabled=true}
        elseif not chosen and self.launchWatch and self.launchWatch.stalled and live(s) and
            text=='LAUNCH PHASE: '..self.launchWatch.step then
            text='LAUNCH STALLED: CHECK'
            tone='yellow'
            f.regions[#f.regions+1]={x=3,y=179,w=335,h=16,
                action=localAction('stall_details'),enabled=true}
        elseif chosen or (not state and text~='') then
            if chosen then
                tone=chosen.tone
                text=chosen.axis..(tone=='red' and ' FAIL: CHECK CTL' or ' WARNING: CHECK CTL')
            end
            f.regions[#f.regions+1]={x=3,y=179,w=335,h=16,
                action=localAction('flight_issues',{open=true}),enabled=true}
        end
    end
    -- Present machine-code separators as word spacing while preserving the original fault in telemetry.
    text=tostring(text):gsub('_',' '):gsub(':([^%s])',': %1')
    f:line(3,178,338,178);f:text(5,184,text,tone,1,330)
end
-- Summary: Read one current chamber control state from its reported state field.
local function chamberControl(status,node,key,current)
    local value=status[key] or node[key]
    if current and ({RDY=true,CMD=true,FAULT=true,INFL=true,DEFL=true})[value] then return value end
    return 'FAULT'
end
-- Summary: Colour chamber readiness and commanded activity consistently.
local function chamberTone(state)
    return state=='FAULT' and 'red' or state=='RDY' and 'green' or state=='OFFLINE' and 'gray' or 'yellow'
end

-- Summary: Display the comparator's power indication using only fresh core status.
local function propulsionPower(s)
    local power = s.propulsionPower
    if live(s) and power then
        if power.state == "ON" then return "PROP POWER ON", "green" end
        if power.state == "OFF" then return "PROP POWER OFF", "gray" end
    end
    return "PROP POWER --", "yellow"
end
-- Summary: Resolve a chamber's validated gas total, target and measured lift.
-- Sums provider targets; reads representative balloon inventory in m3 and lift, plus link and control states.
local function chamber(s,id)
    local node=(s.nodes or {})[id] or {};local status=node.status or node
    local balloon=status.balloon or node.balloon or {};local target=0
    local validTarget,count=true,0
    for _,p in pairs(status.providers or node.providers or {}) do
        count=count+1
        if p.targetValid==true and finite(p.targetAmount) then target=target+p.targetAmount else validTarget=false end
    end
    local current=live(s) and node.online==true
    -- Balloon inventory is a single representative reading, independent of provider flow in m3/tick.
    local gasAmount=current and balloon.hasBalloonValid==true and balloon.hasBalloon==true and
        balloon.gasMixValid==true and finite(balloon.gasMixAmount) and balloon.gasMixAmount>=0 and balloon.gasMixAmount or nil
    -- Local chamber readiness alone does not prove that core accepted the
    -- relayed controller status. Both links must agree before showing RDY.
    local role='thrust-'..roles[id]
    local controller=((s.thrust or {}).roles or {})[role] or {}
    local thrustState=chamberControl(status,node,'thrustControlState',current)
    if controller.available~=true or controller.thrustControlState=='FAULT' then thrustState='FAULT'
    elseif controller.thrustControlState=='CMD' and thrustState=='RDY' then thrustState='CMD' end
    return {online=current,gasAmount=gasAmount,target=current and validTarget and count>0 and target or nil,
        lift=current and balloon.liftValid==true and balloon.lift or nil,
        thrustState=thrustState,
        liftState=chamberControl(status,node,'liftControlState',current)}
end
-- Summary: Read retained chamber ceilings during disassembly without claiming live lift.
-- Core supplies saved gas totals; fresh provider readbacks supply the target. Missing values stay unavailable.
local function savedChamber(s,id)
    local c=chamber(s,id)
    local assembly=s.assembly or s.assemblyStatus or {}
    local saved=(assembly.retainedGasM3 or {})[id]
    c.gasAmount=live(s) and finite(saved) and saved>=0 and saved or nil
    c.target=c.target or c.gasAmount
    c.lift=nil
    return c
end
-- Summary: Track the best observed launch measurements on Navigator's clock.
-- Each phase gets 15 seconds to advance. Only cumulative improvement beyond
-- sensor noise renews the timer. Stale data and completed launches clear it.
function UI:trackLaunch(s,now)
    local sys=s.systemsStartup or {}
    local step=live(s) and launchStep(sys)
    if not step then
        self.launchWatch=nil
        if self.reviewKind=='stall' then self.reviewKind=nil end
        return
    end
    local altitude=vessel(s,'altitude')
    local target=sys.launchTarget or (s.altitudeControl or {}).target or (s.targets or {}).altitude
    local watch=self.launchWatch
    if not watch or watch.step~=step or watch.phase~=sys.phase or watch.target~=target or now<watch.at then
        watch={step=step,phase=sys.phase,target=target,at=now,best={}}
        self.launchWatch=watch
    end
    -- Track independent minima so rocking back and forth cannot buy more time.
    local function progress(key,error,threshold)
        if not finite(error) then return end
        if not watch.best[key] or error<=watch.best[key]-threshold then
            watch.best[key]=error
            watch.at=now
        end
    end
    local gas,online,readings=0,0,0
    for _,id in ipairs(quads) do
        local c=chamber(s,id)
        if c.online then online=online+1 end
        if finite(c.gasAmount) then
            gas=gas+c.gasAmount
            readings=readings+1
        end
    end
    watch.online=online
    watch.gas=readings==4 and gas or nil
    progress('offline',4-online,1)
    if sys.phase=='MAIN_LIFT' or sys.phase=='LAUNCH' then
        if finite(altitude) and finite(target) then
            progress('distance',math.abs(target-altitude),0.1)
        end
        if step=='CAPTURING PITCH ZERO' then
            local pitch=(s.trimControl or {}).pitchHeightError
            if finite(pitch) then progress('pitch',math.abs(pitch),0.05) end
            progress('remaining',sys.launchRemainingSeconds,0.1)
        elseif step=='STATIC INFLATION' and watch.gas then
            progress('inflation',-gas,10)
        end
    elseif sys.phase=='VENT_IGNITION' and watch.gas then
        progress('inflation',-gas,10)
    end
    watch.seconds=math.floor(now-watch.at)
    watch.stalled=watch.seconds>=15
    if not watch.stalled and self.reviewKind=='stall' then self.reviewKind=nil end
end
-- Summary: Read a fresh signed main-shaft RPM from a validated endpoint sample.
-- Reads endpoint freshness and per-field validity before returning the signed speedRaw observation.
local function rpm(s,side)
    local endpoint=((s.thrust or {}).units or {})['primary-'..side] or {}
    if not live(s) or endpoint.online~=true or endpoint.statusFresh~=true then return nil end
    local readings=endpoint.readings or endpoint
    if (endpoint.validity or readings.validity or {}).speedRaw==true and finite(readings.speedRaw) then return readings.speedRaw end
    for _,sample in ipairs(readings) do
        if (sample.validity or {}).speedRaw==true and finite(sample.speedRaw) then return sample.speedRaw end
    end
end
-- Summary: Distinguish missing engine endpoints from temporary telemetry loss.
-- Reads discovery and fresh sensor inventory; a lost core or stale sample stays yellow rather than declaring hardware missing.
function UI:engineTone(s,side)
    if not live(s) then return 'yellow','WAITING' end
    local endpoint=((s.thrust or {}).units or {})['primary-'..side]
    if not endpoint or endpoint.discovered==false then return 'red','MISSING' end
    if endpoint.online~=true or endpoint.statusFresh~=true then return 'yellow','WAITING' end
    if endpoint.available==false and #(endpoint.readings or {})==0 then return 'red','MISSING' end
    if not finite(rpm(s,side)) then return 'yellow','WAITING' end
    return 'white','READY'
end
-- Summary: Animate a four-blade propeller from RPM and elapsed receipt time.
-- Unavailable RPM freezes the angle in the supplied health colour; the capped visual rate preserves legibility.
function UI:propeller(f,cx,cy,side,value,now,size,tone)
    tone=tone or (finite(value) and 'white' or 'yellow')
    local a=self.propellerAngles[side] or 0
    if finite(value) then
        local dt=math.min(.5,math.max(0,now-(self.propellerAt or now)))
        a=a+(value<0 and -1 or 1)*math.min(math.abs(value)/60,.8)*2*math.pi*dt
        self.propellerAngles[side]=a
    end
    for i=0,3 do
        local angle=a+i*math.pi/2
        f:line(cx+math.cos(angle)*3,cy+math.sin(angle)*3,cx+math.cos(angle)*size,cy+math.sin(angle)*size,tone)
    end
    f:rect(cx-1,cy-1,3,3,tone)
end
-- Summary: Paint mode selectors and gate them while AP or anchor owns control.
-- Reads retained pilot modes and ownership locks and creates the heading, throttle and strafe touch regions.
function UI:modes(f,s)
    local modes=s.modes or {};local unlocked=not (s.autopilot or {}).active and not (s.anchorControl or {}).active and
        (s.cockpitControl or {}).available==true and not (s.lateralControl or {}).locked
    for _,row in ipairs({{axis='heading',y=23,x=5,label='HDG',values={'MANUAL','SEL'},labels={'MANUAL','SEL HDG'}},
        {axis='lateral',y=23,x=172,label='STRAFE',values={'MANUAL','SEL'},labels={'MANUAL','SEL STRAFE'}},
        {axis='throttle',y=37,x=5,label='THR',values={'MANUAL','SEL','DIRECT'},labels={'MAN THR','SEL SPD','DIR RPM'}}}) do
        f:text(row.x,row.y+2,row.label,'cyan')
        local start=row.x+(row.axis=='lateral' and 42 or 24)
        local width=row.axis=='lateral' and 48 or (row.axis=='heading' and 68 or 96)
        for i,mode in ipairs(row.values) do
            local buttonWidth=row.axis=='lateral' and i==2 and 68 or width
            self:button(f,start+(i-1)*(width+3),row.y,buttonWidth,11,row.labels[i],{type='cockpit_mode',axis=row.axis,mode=mode},s,unlocked,modes[row.axis]==mode)
        end
    end
end
-- Summary: Filter fresh speed samples into the local speed trend indication.
-- Reads absolute speed and sample time, resets after stale data and applies the configured smoothing and deadband.
function UI:speedTrend(s)
    local speed=vessel(s,'forwardSpeed')
    local at=(s.vessel or {}).at or s.updatedAt
    if not finite(speed) or not finite(at) then
        self.speedSample=nil;self.speedSlope=nil;return '--','gray'
    end
    local prior=self.speedSample
    if prior and at==prior.at then
        -- Repainting one receipt retains its trend until another observation arrives.
    elseif prior and at>prior.at and at-prior.at<=10 then
        local slope=(math.abs(speed)-prior.speed)/(at-prior.at)
        local alpha=math.max(.05,math.min(1,self.config.trendFilterAlpha or .3))
        self.speedSlope=finite(self.speedSlope) and self.speedSlope*(1-alpha)+slope*alpha or slope
    else self.speedSlope=nil end
    self.speedSample={at=at,speed=math.abs(speed)}
    local threshold=self.config.trendDeadband or .025
    if not finite(self.speedSlope) then return '--','gray' end
    if self.speedSlope>threshold then return 'UP','green' end
    if self.speedSlope< -threshold then return 'DOWN','yellow' end
    return 'STEADY','gray'
end
-- Summary: Render the Flight overview with engine, attitude and envelope telemetry.
-- Reads measured speed, engine output, attitude and chamber fields into the approved overview.
function UI:flight(f,s,now)
    self:modes(f,s)
    f:line(3,52,338,52);f:text(5,59,'SPEED','cyan')
    f:text(5,71,number(vessel(s,'forwardSpeed'),1,true),'white',2,108)
    local trend,tone=self:speedTrend(s)
    f:text(5,91,'B/S','gray');f:text(35,91,trend,tone);f:text(108,59,'MAIN ENGINES','cyan')
    local thrust=s.thrust or {};local requested=thrust.requested or {}
    local powerOff=live(s) and s.propulsionPower and s.propulsionPower.state=='OFF'
    for i,side in ipairs({'left','right'}) do
        local x=108+(i-1)*40
        local tone=self:engineTone(s,side)
        if powerOff and tone=='white' then tone='gray' end
        self:propeller(f,x+10,78,side,rpm(s,side),now,8,tone)
        if not powerOff then
            f:text(x,92,(i==1 and 'L ' or 'R ')..number(live(s) and requested['primary-'..side] and requested['primary-'..side]*100,0),tone,1,45)
        end
    end
    f:line(3,105,178,105)
    local sys=s.systemsStartup or {}
    local hc=thrust.headingControl or {}
    local alt=s.altitudeControl or {}
    local launch=launchStep(sys)
    local altitudePage=self.flightController=='ALT' or (not self.flightController and launch)
    f:text(5,113,altitudePage and 'ALTITUDE CONTROL' or 'HEADING CONTROL','cyan')
    local switch=localAction('flight_controller',{view=altitudePage and 'HDG' or 'ALT'})
    f:button(147,109,14,13,'<',switch,true)
    f:button(163,109,14,13,'>',switch,true)
    if altitudePage then
        local requestedVs=alt.verticalSpeedTarget
        local status=launch or (sys.phase=='PAUSED' and 'PAUSED') or
            (sys.phase=='SUSPENDED' and 'RECOVERY') or (sys.phase=='PAUSING' and 'PAUSING') or
            (sys.phase=='ABORTED' and 'ABORTED') or (sys.phase~='READY' and 'OFF') or
            (finite(requestedVs) and math.abs(requestedVs)>=0.01 and
                (requestedVs>0 and 'ASCENDING' or 'DESCENDING')) or 'HOLDING'
        f:text(5,127,live(s) and status or 'UNAVAILABLE','white',1,174)
        f:text(5,146,'ALT '..number(vessel(s,'altitude'),1),'white',1,95)
        local selected=(s.targets or {}).altitude
        f:text(101,146,'TGT '..number(live(s) and (sys.launchTarget or alt.target or selected),1),'yellow',1,77)
        f:text(5,159,'V/S '..number(vessel(s,'verticalSpeed'),2,true),'white',1,95)
        f:text(101,159,'REQ '..number(live(s) and requestedVs,2,true),'yellow',1,77)
        if live(s) and selected and selected~=(sys.launchTarget or alt.target) then
            f:text(5,169,'SEL '..number(selected,1),'yellow',1,95)
        end
    else
        local disabled=(s.settings or {}).thrust and s.settings.thrust.enabled==false
        local status=powerOff and 'DRIVETRAIN FAIL' or launch and 'IDLE; LAUNCH' or
            disabled and 'PROP DISABLED IN SETTINGS' or hc.state or hc.reason or '--'
        f:text(5,127,live(s) and status or 'UNAVAILABLE','white',1,174)
        f:text(5,146,'HDG '..number(vessel(s,'heading'),1),'white',1,95)
        f:text(101,146,'TGT '..number((s.targets or {}).heading,1),'yellow',1,77)
        f:text(5,159,'TURN '..number(live(s) and hc.measuredYawRate,2,true),'white',1,95)
        f:text(101,159,'REQ '..number(live(s) and not (powerOff or launch or disabled) and hc.targetYawRate,2,true),'yellow',1,77)
    end
    f:center(184,59,74,'PITCH '..number(vessel(s,'pitch'),1,true),'white')
    f:center(262,59,74,'ROLL '..number(vessel(s,'roll'),1,true),'white')
    for i,ids in ipairs({{'FL','BL'},{'FR','BR'}}) do
        local x=184+(i-1)*78
        f:envelope(x,76,74,100)
        for j,id in ipairs(ids) do
            local c=chamber(s,id);local y=j==1 and 82 or 132
            f:text(x+7,y,id,'cyan');f:text(x+25,y,c.online and 'ONLINE' or 'OFFLINE',c.online and 'green' or 'red',1,43)
            f:text(x+7,y+8,'THR '..c.thrustState,chamberTone(c.thrustState),1,59)
            f:text(x+7,y+16,'LIFT '..c.liftState,chamberTone(c.liftState),1,63)
            f:text(x+7,y+24,'TGT '..number(c.target,0),'yellow',1,59)
            f:text(x+7,y+32,'GAS '..number(c.gasAmount,0),'white',1,63)
        end
    end
    self:status(f,s)
end
-- Summary: Paint Ship subtabs and the detailed lift, propulsion or trim view.
-- Reads the selected Ship subtab and paints its detailed telemetry, trim actions and status line.
function UI:ship(f,s,now)
    local probing=disassembled(s)
    if probing then self.shipView='LIFT' end
    for i,name in ipairs({'LIFT','PROP','TRIM'}) do
        if not probing or name=='LIFT' then
            f:button(probing and 137 or 61+(i-1)*76,24,68,15,name,localAction('ship',{view=name}),true,self.shipView==name)
        end
    end
    f:line(3,44,338,44)
    if self.shipView=='LIFT' then
        f:center(0,50,342,'LIFT CHAMBERS','cyan');f:text(18,50,'BOW','gray')
        f:line(12,53,4,53);f:line(4,53,8,49);f:line(4,53,8,57)
        -- With the bow pointing left, starboard is above port on the vessel plan.
        local rows={
            {side='STARBOARD',chambers={'FR','BR'}},
            {side='PORT',chambers={'FL','BL'}},
        }
        for i,row in ipairs(rows) do
            local top=i==1 and 65 or 121
            local y=top+10
            f:text(14,top,row.side,'cyan')
            f:oval(5,y,331,41,true)
            for j,id in ipairs(row.chambers) do
                local x=j==1 and 37 or 187;local c=probing and savedChamber(s,id) or chamber(s,id)
                f:text(x+30,y+7,id,'cyan');f:text(x+54,y+7,probing and 'PROBE' or c.online and 'ONLINE' or 'OFFLINE',probing and 'purple' or c.online and 'green' or 'red',1,65)
                f:text(x-5,y+16,'GAS '..number(c.gasAmount,0),'white',1,59)
                f:text(x+55,y+16,'TGT '..number(c.target,0),'yellow',1,76)
                f:text(x+30,y+27,probing and 'SAVED GAS M3' or 'LIFT '..number(c.lift,0),probing and 'gray' or 'white',1,95)
            end
        end
    elseif self.shipView=='TRIM' then
        local t=s.trimControl or {};local available=t.manualTrimAvailable==true
        f:text(5,50,'FORE/AFT TRIM','cyan');f:text(244,50,t.active and 'AUTO TRIM ACTIVE' or 'TRIM IDLE',t.active and 'green' or 'gray',1,94)
        f:text(5,65,'MANUAL BIAS '..number(t.manualForeAftBias,1,true)..' B','yellow')
        f:text(5,79,'TARGET BOW-STERN '..number(t.manualTargetForeAftHeightDifferenceBlocks,2,true)..' B','white',1,210)
        f:text(5,91,'ACTUAL BOW-STERN '..number(t.foreAftHeightDifferenceBlocks or t.foreAftHeightDifference,2,true)..' B','white',1,210)
        f:text(218,70,'PITCH '..number(vessel(s,'pitch'),1,true));f:text(218,83,'ROLL '..number(vessel(s,'roll'),1,true))
        f:line(3,104,338,104)
        for i,delta in ipairs({-.1,.1,-.5,.5}) do
            local x=i%2==1 and 5 or 178;local y=i<=2 and 110 or 131
            local candidate=(t.manualForeAftBias or 0)+delta
            self:button(f,x,y,157,15,(delta<0 and 'STERN UP ' or 'BOW UP ')..number(delta,1,true),{type='manual_trim_adjust',delta=delta},s,
                available and candidate>=(t.manualTrimMinimum or -2) and candidate<=(t.manualTrimMaximum or 2))
        end
        f:text(5,151,(t.steamTrimGasPerChamber and 'TRIM M3/CH   ROLL ' or 'COARSE TRIM  ROLL ')..number(t.coarseSteamTrimRoll,2,true),'white')
        f:text(184,151,'PITCH '..number(t.coarseSteamTrimPitch,2,true),'white')
        f:text(5,163,(t.steamTrimGasPerChamber and 'SAVED M3/CH  ROLL ' or 'SAVED BIAS   ROLL ')..number(t.savedLevelRoll,2,true),'gray')
        f:text(184,163,'PITCH '..number(t.savedLevelPitch,2,true),'gray')
        self:button(f,5,175,159,15,'RESET BIAS TO ZERO',{type='manual_trim_reset'},s,available)
        if t.forceLevel then
            self:button(f,178,175,157,15,'VIEW LEVELING',localAction('level_details'),s,true)
        else
            self:button(f,178,175,157,15,'LEVEL VESSEL',localAction('level_review'),s,true)
        end
        return
    else
        local t=s.thrust or {};local requested=t.requested or {}
        f:text(5,50,'MAIN ENGINES','cyan')
        local powerText,powerTone=propulsionPower(s)
        f:text(178,50,powerText,powerTone)
        for i,side in ipairs({'left','right'}) do
            local x=i==1 and 5 or 178;local value=rpm(s,side)
            local tone,state=self:engineTone(s,side)
            f:text(x,63,i==1 and 'PORT' or 'STARBOARD',tone=='white' and 'cyan' or tone);self:propeller(f,x+12,85,side,value,now,12,tone)
            f:text(x+32,76,'REQ '..number(live(s) and requested['primary-'..side] and requested['primary-'..side]*100,0)..'%','yellow')
            f:text(x+32,88,'RPM '..number(value,1,true),tone)
            f:text(x+32,100,state,state=='READY' and 'green' or tone,1,132)
        end
        f:line(3,113,338,113);f:text(5,119,'LATERAL DRIVES','cyan');f:text(269,119,'REQ/APPLIED','gray')
        for i,id in ipairs(quads) do
            local x=i%2==1 and 5 or 178;local y=i<=2 and 132 or 154
            local quad=roles[id];local node=(t.roles or {})['thrust-'..quad] or {}
            local current=live(s) and node.online==true and node.statusFresh==true
            f:text(x,y,id,'cyan');f:text(x+24,y,current and (node.thrustControlState or 'WAIT') or 'OFFLINE',current and 'green' or 'gray')
            local line=''
            for _,side in ipairs({'p','s'}) do
                local drive='lateral-'..quad..'-'..side;local req=(node.requested or {})[drive]
                local readback=(node.readbacks or {})[drive] or {}
                local applied=current and node.readbackFresh and readback.valid and readback.shiftLevel or nil
                line=line..string.upper(side)..' '..number(current and finite(req) and req*100,0)..'/'..number(finite(applied) and applied/256*100,0)..'%'..' '
            end
            f:text(x,y+10,line,'white',1,159)
        end
    end
    self:status(f,s)
end
-- Summary: Open an editor bound to a specific draft, saved entry or playlist item.
function UI:openEditor(key,label,value,action)
    self.editor={key=key,label=label,buffer=tostring(value or ''),action=copy(action)}
    self.actionNotice=nil
end
-- Summary: Paint a click-to-edit field using its current value and commit action.
function UI:field(f,x,y,w,label,value,key,action,s)
    f:text(x,y,label,'cyan');f:button(x,y+11,w,22,'',localAction('edit',{key=key,label=label,value=value,commit=action}),live(s))
    f:text(x+6,y+18,number(value,1),'yellow',1,w-12)
end
-- Summary: Paint yellow status text from x 202, y, in lines of up to 22 characters broken at spaces.
-- Returns the y below the last line.
local function wrapStatus(f,text,y)
    local remaining=tostring(text)
    while remaining~='' do
        local line=remaining
        if #remaining>22 then
            local cut=remaining:sub(1,23):match('^.*()%s') or 23
            line=remaining:sub(1,cut-1);remaining=remaining:sub(cut):gsub('^%s+','')
        else remaining='' end
        f:text(202,y,line,'yellow',1,134);y=y+11
    end
    return y
end
-- Summary: The AP page's cruise altitude status line for core's altitudeChange.
-- CLIMB_TO_CRUISE: climbing before leaving; APPROACH / ANCHORED: changing to a
-- stopping point's Y. ABORTED keeps cruise through the anchored stop.
local function altitudeMessage(change)
    local y=number(change.target,1)
    if change.phase=='CLIMB_TO_CRUISE' then return 'CLIMBING TO CRUISE Y '..y end
    if change.phase=='ABORTED' then return (change.direction=='CLIMB' and 'CLIMB' or 'DESCENT')..' ABORTED: CRUISE Y '..y end
    return (change.direction=='CLIMB' and 'CLIMBING' or 'DESCENDING')..' TO Y '..y
end
-- Summary: Format a remaining time in seconds as M:SS, or HhMM from 100 minutes.
local function remainingTime(seconds)
    if not finite(seconds) or seconds<0 then return '--' end
    local minutes=math.floor(seconds/60)
    if minutes<100 then return string.format('%d:%02d',minutes,math.floor(seconds%60)) end
    return string.format('%dH%02d',math.floor(minutes/60),minutes%60)
end
-- Summary: Show dedicated AP progress in place of Navigation setup while active.
-- Reads active route progress, paints phase chevrons and current and next destination data with cancellation,
-- and the flight data row as two pages (apDataPage 1: distance, ETA and X, Z position; 2: speed, heading, altitude).
function UI:autopilot(f,s)
    local ap=s.autopilot or {};local route=ap.route or {};local entries=route.entries or {};local index=route.index or 1
    local current=entries[index] or ap.destination or {};local nextEntry=entries[index+1]
    local waypoints=route.kind=='waypoints' or #entries>1
    if self.apView=='ROUTE' and route.kind=='waypoints' then self:routeView(f,s);return end
    f:phases(ap.state,ap.displayState=='FINAL')
    if waypoints then
        -- WAYPOINT n/m opens the ROUTE page (UI:routeView); the > marks it as a link.
        local label='WAYPOINT '..index..'/'..#entries
        local width=#label*6-1
        f:text(5,49,label,'cyan')
        f:line(width+10,49,width+13,52,'gray');f:line(width+13,52,width+10,55,'gray')
        f.regions[#f.regions+1]={x=2,y=46,w=width+17,h=13,action=localAction('ap_view',{view='ROUTE'}),enabled=true}
    else f:text(5,49,'DESTINATION','cyan') end
    local change=type(ap.altitudeChange)=='table' and ap.altitudeChange or nil
    f:text(5,62,current.name or current.label or '--','white',2,(ap.reason or change) and 188 or 330)
    f:text(5,84,'X '..number(current.x,1)..' Z '..number(current.z,1),'purple',1,188)
    if ap.reason then
        -- Wrap controller detail into the free destination-side panel, leaving the next-waypoint row clear.
        local remaining=tostring(ap.reason):gsub('_',' ')
        local title,heading,yaw=remaining:match('^(ALIGNING): (.-), YAW (.+)$')
        local acquisition=heading and {title,heading,'YAW '..yaw}
        for row=1,3 do
            local line=acquisition and acquisition[row] or remaining
            if not acquisition and #remaining>22 and row<3 then
                local cut=remaining:sub(1,23):match('^.*()%s') or 22
                line=remaining:sub(1,cut-1);remaining=remaining:sub(cut):gsub('^%s+','')
            else remaining='' end
            f:text(202,62+(row-1)*11,line,'yellow',1,134)
            if not acquisition and remaining=='' then break end
        end
    elseif change then
        -- Cruise altitude status, with ABORT while a descent or climb can be stopped.
        local y=wrapStatus(f,altitudeMessage(change),62)
        if change.abortable then
            self:button(f,202,y+1,134,17,change.direction=='CLIMB' and 'ABORT CLIMB' or 'ABORT DESCENT',
                {type='ap_altitude_abort'},s,true,false,true)
        end
    end
    if waypoints and nextEntry then f:text(5,98,'NEXT '..tostring(nextEntry.name or '--')..' X '..number(nextEntry.x,0)..' Z '..number(nextEntry.z,0),'white',1,330) end
    f:line(3,111,338,111)
    -- Flight data in two pages, turned by < and > at the right of the label row:
    -- page 1 distance with the ETA to the current destination under it (distance over
    -- its cruise speed, as on the ROUTE page), and the ship's X, Z position (under it
    -- in purple: the destination's X, Z),
    -- page 2 speed, heading and altitude with core's targets.
    local page=self.apDataPage==2 and 2 or 1
    local v=s.vessel or {}
    local here=live(s) and v.valid~=false and not v.positionUnavailable and type(v.position)=='table' and v.position or {}
    local function point(x,z) return number(x,1)..', '..number(z,1) end
    -- A target line only where core reports one, as before the pages.
    local function target(v) return v~=nil and number(v,1) or nil end
    local eta=finite(ap.distance) and ap.distance/math.max(.1,current.cruiseSpeed or ap.cruiseSpeed or 1) or nil
    local columns=page==1 and {{'DIST B',number(ap.distance,1),remainingTime(eta),'ETA '},{'POSITION X, Z',point(here.x,here.z),point(current.x,current.z),''}}
        or {{'SPD B/S',number(vessel(s,'forwardSpeed'),1),target(ap.requestedSpeed)},
            {'HDG DEG',number(vessel(s,'heading'),1),target(ap.requestedHeading)},
            {'ALT Y',number(vessel(s,'altitude'),1),target((s.targets or {}).altitude)}}
    for i,data in ipairs(columns) do
        -- Position spans the second and third columns; the label row ends at the arrows.
        local x=({5,115,225})[i];local width=(page==1 and i==2 or i==3) and 338-x or 104
        f:text(x,119,data[1],'cyan',1,math.min(width,297-x));f:text(x,133,data[2],'white',1,width)
        if data[3] then f:text(x,147,(data[4] or 'TARGET ')..data[3],data[5] or 'purple',1,width) end
    end
    f:button(302,116,16,15,'<',localAction('ap_data_page',{page=1}),page==2)
    f:button(322,116,16,15,'>',localAction('ap_data_page',{page=2}),page==1)
    f:line(3,160,338,160)
    self:routeProgress(f,ap,entries,index,current)
    if ap.active then self:button(f,227,171,108,15,'CANCEL AP',{type='ap_disengage'},s) end
end
-- Summary: Paint the AP page's route progress line: a purple chevron moving along a track towards the destination circle.
-- Remaining route distance is core's distance to the current destination plus the waypoint legs after it. The route's
-- full length is the largest remaining distance seen for this route since AP engaged (at least the sum of its legs),
-- so progress counts from where AP started. Intermediate waypoints are ticks, purple once passed; the final
-- destination is the circle at the right end.
function UI:routeProgress(f,ap,entries,index,current)
    local count=#entries
    local after={}
    after[count>0 and count or 1]=0
    for i=count-1,1,-1 do
        local a,b=entries[i],entries[i+1]
        local leg=(finite(a.x) and finite(a.z) and finite(b.x) and finite(b.z)) and math.sqrt((b.x-a.x)^2+(b.z-a.z)^2) or 0
        after[i]=after[i+1]+leg
    end
    local last=entries[count] or current
    local key=count..':'..tostring(current.x)..','..tostring(current.z)..':'..tostring(last.x)..','..tostring(last.z)
    if count>0 then key=count..':'..tostring(entries[1].x)..','..tostring(entries[1].z)..':'..tostring(last.x)..','..tostring(last.z) end
    local remaining=finite(ap.distance) and ap.distance+(after[index] or 0) or nil
    local memory=self.apProgress
    if not memory or memory.key~=key then memory={key=key,total=0};self.apProgress=memory end
    if remaining then memory.total=math.max(memory.total,remaining,after[1] or 0) end
    local total=memory.total
    local progress=remaining and total>0 and math.max(0,math.min(1,1-remaining/total)) or nil
    -- Centred in the section between the dividers at y 160 and 195 (track at y 178): the white
    -- percentage at x 5, then one scale from the route's start at x 34 to the centre of the filled
    -- destination circle at x 202. Waypoints sit on it at their share of the route's length, and the
    -- slim purple chevron's tip marks the current progress on the same scale.
    f:text(5,175,progress and string.format('%d%%',math.floor(progress*100+.5)) or '--','white',1,28)
    local left,finish,y=34,202,178
    local function at(share) return math.floor(left+share*(finish-left)+.5) end
    local tip=progress and at(progress)
    f:line(left,y,finish,y,'gray')
    if tip then f:line(left,y,tip-1,y,'purple') end
    -- Waypoints: filled 5x5 circles, purple once passed.
    for i=1,count-1 do
        if total>0 then
            local x=at(math.max(0,1-after[i]/total))
            for row,half in ipairs({1,2,2,2,1}) do f:line(x-half,y-3+row,x+half,y-3+row,i<index and 'purple' or 'white') end
        end
    end
    if tip and progress<1 then
        -- The chevron gives way to the purple destination circle on arrival.
        -- Each arm is two one-pixel lines side by side, so the shallow 2:1 slope draws without gaps.
        for k=0,1 do f:line(tip-8-k,y-4,tip-k,y,'purple');f:line(tip-k,y,tip-8-k,y+4,'purple') end
    end
    -- Destination: a filled 9x9 circle centred on the end of the scale; purple on arrival.
    local dot=progress and progress>=1 and 'purple' or 'white'
    for row,half in ipairs({2,3,4,4,4,4,4,3,2}) do f:line(finish-half,y-5+row,finish+half,y-5+row,dot) end
end
-- Summary: Paint a waypoint's stop mark in one 5x7 character cell at x, y.
-- Reads stop: true paints pause (two bars 2 pixels wide, 1 apart) for stop and
-- wait; otherwise play (a triangle 4 pixels wide pointing right) for fly through.
-- Marks: 'stop' (pause: two 2x7 bars 1 pixel apart; stop and wait), 'pivot' (a 1x7
-- bar, a gap, then a 3-column triangle pointing right; stop, turn and continue on
-- its own) and anything else play (4-column triangle pointing right; fly through).
local function stopMark(f,x,y,mark,color)
    if mark=='stop' then
        f:rect(x,y,2,7,color);f:rect(x+3,y,2,7,color)
    elseif mark=='pivot' then
        f:rect(x,y,1,7,color)
        for k=0,2 do f:line(x+2+k,y+1+k,x+2+k,y+5-k,color) end
    else
        for k=0,3 do f:line(x+k,y+k,x+k,y+6-k,color) end
    end
end
-- Summary: Paint the en-route ROUTE page opened from WAYPOINT n/m on the AP page.
-- Reads the active route (entries, index, waiting, each entry's stop) and core's
-- distance to the current waypoint. Five rows per screen, scrolled by the arrows
-- (self.routeOffset): passed waypoints gray, the current one purple with >, the
-- rest white. DIST B adds leg lengths to core's distance; TIME divides each leg by
-- its waypoint's cruise speed and leaves out waits and turns. AT WP is a button per
-- upcoming waypoint before the last showing its choice (stopMark): pause on a white
-- fill for stop and wait, play in a gray outline for fly through; touching it sends
-- the other choice (ap_waypoint_stop with index). A waypoint core marks forcedStop
-- (its turn stops and pivots: too sharp, or its arc too long for the legs) toggles
-- between pivot (bar and triangle in a gray outline: stop, turn, continue on its
-- own) and stop and wait (pause on a white fill); touching it also shows core's
-- forcedReason in yellow in place of the page title for UNAVAILABLE_NOTICE_SECONDS.
-- A waypoint core marks choiceLocked (final approach to it, unless the
-- final_choice_override setting is on) keeps its mark on a disabled button and
-- names lockReason the same way when touched. The current waypoint reads
-- WAIT while she waits, the last END. Touching a row selects it
-- (self.routeSelected) for DIRECT TO (ap_direct) and DETAILS (UI:waypointDetails;
-- the current waypoint when none is selected). CONTINUE (ap_continue) is enabled
-- while she waits. BACK returns to the AP page.
function UI:routeView(f,s)
    local ap=s.autopilot or {};local route=ap.route or {};local entries=route.entries or {}
    local index=route.index or 1;local count=#entries
    -- < BACK in the same place and style as the Settings sub-pages.
    f:button(5,24,58,15,'< BACK',localAction('ap_view',{}),true)
    local notice=self.unavailableNotice
    local noticeRoute=notice and type(notice.label)=='string' and notice.label:sub(1,6)=='ROUTE:'
    if noticeRoute and os.clock()-notice.at<UI.UNAVAILABLE_NOTICE_SECONDS then
        f:text(72,28,notice.text,'yellow',1,264)
    else
        if noticeRoute then self.unavailableNotice=nil end
        f:text(72,28,'ROUTE  WAYPOINT '..index..'/'..count,'cyan',1,260)
    end
    f:line(3,42,338,42)
    -- Remaining distance and time to each waypoint from here, along the route.
    local distance,time={},{}
    local here=finite(ap.distance) and ap.distance or nil
    distance[index]=here
    time[index]=here and here/math.max(.1,(entries[index] or {}).cruiseSpeed or ap.cruiseSpeed or 1)
    for i=index+1,count do
        local a,b=entries[i-1],entries[i]
        local leg=math.sqrt((b.x-a.x)^2+(b.z-a.z)^2)
        distance[i]=distance[i-1] and distance[i-1]+leg
        time[i]=time[i-1] and time[i-1]+leg/math.max(.1,b.cruiseSpeed or 1)
    end
    local scrolls=count>5;local toggleW=scrolls and 52 or 78
    self.routeOffset=math.max(0,math.min(self.routeOffset or math.max(0,index-2),math.max(0,count-5)))
    local selected=self.routeSelected
    if selected and not entries[selected] then selected=nil;self.routeSelected=nil end
    f:text(26,47,'WAYPOINT','cyan');f:text(150,47,'DIST B','cyan')
    f:text(204,47,'TIME','cyan');f:text(258,47,'AT WP','cyan')
    for row=1,5 do
        local i=self.routeOffset+row;local e=entries[i];local y=58+(row-1)*21
        if e then
            local passed=i<index;local current=i==index
            local tone=passed and 'gray' or current and 'purple' or 'white'
            f:button(5,y,248,19,'',localAction('route_select',{index=i}),true,false)
            if i==selected then f:rect(5,y,248,19,'cyan',true) end
            f:text(9,y+6,(current and '>' or '')..i,tone,1,16)
            f:text(26,y+6,tostring(e.name or '--'),tone,1,120)
            f:text(150,y+6,passed and '--' or number(distance[i],0),tone,1,50)
            local waiting=current and route.waiting
            f:text(204,y+6,passed and '--' or waiting and 'WAIT' or remainingTime(time[i]),tone,1,50)
            if i==count then f:center(258,y+6,toggleW,'END','gray')
            elseif waiting then f:center(258,y+6,toggleW,'WAIT','purple')
            elseif not passed then
                -- Guidance stops at a forced waypoint whatever is chosen: the choice is between
                -- turning and continuing on its own (pivot) and waiting for CONTINUE (stop).
                local forced=e.forcedStop==true
                local stop=e.stop==true
                local locked=e.choiceLocked==true
                local action={type='ap_waypoint_stop',index=i,stop=not stop}
                self:button(f,258,y,toggleW,19,'',action,s,not locked,stop)
                if locked then
                    -- Final approach: the choice stays as it is; touching it says why.
                    f.regions[#f.regions].unavailable={label='ROUTE:'..i,text=tostring(e.lockReason or 'FINAL APPROACH')}
                elseif forced then
                    -- Touching it also says why she stops here, in place of the page title.
                    f.regions[#f.regions].notice={label='ROUTE:'..i,text=tostring(e.name or i)..' STOPS: '..tostring(e.forcedReason or 'TURN')}
                end
                -- The mark takes the colour a text label would: gray when filled or unavailable.
                local active=not locked and allowed(s,action) and true or false
                stopMark(f,258+math.floor((toggleW-5)/2),y+6,stop and 'stop' or forced and 'pivot' or 'play',(stop or not active) and 'gray' or 'white')
            end
        end
    end
    if scrolls then
        for k,delta in ipairs({-1,1}) do
            local y=58+(k-1)*62;local enabled=delta<0 and self.routeOffset>0 or delta>0 and self.routeOffset<count-5
            f:button(314,y,22,41,'',localAction('route_scroll',{delta=delta}),enabled)
            local tone=enabled and 'white' or 'gray';local cy=y+20
            f:line(320,delta<0 and cy+3 or cy-2,325,delta<0 and cy-2 or cy+3,tone)
            f:line(325,delta<0 and cy-2 or cy+3,330,delta<0 and cy+3 or cy-2,tone)
        end
    end
    f:line(3,166,338,166)
    local direct=selected and selected~=index
    self:button(f,5,172,104,18,direct and 'DIRECT TO '..selected or 'DIRECT TO',{type='ap_direct',index=selected},s,direct and true or false)
    self:button(f,113,172,104,18,'CONTINUE',{type='ap_continue'},s,route.waiting==true and entries[index+1]~=nil)
    f:button(221,172,115,18,'DETAILS',localAction('route_details',{index=selected or index}),entries[selected or index]~=nil)
end
-- Summary: Paint one handover condition mark in a 7x7 cell: green check when met, yellow ring while settling.
local function handoverMark(f,x,y,done)
    if done then
        f:line(x,y+3,x+2,y+5,'green');f:line(x+2,y+5,x+6,y+1,'green')
        f:line(x,y+4,x+2,y+6,'green');f:line(x+2,y+6,x+6,y+2,'green')
    else
        f:rect(x+1,y,5,1,'yellow');f:rect(x+1,y+6,5,1,'yellow')
        f:rect(x,y+1,1,5,'yellow');f:rect(x+6,y+1,1,5,'yellow');f:rect(x+3,y+3,1,1,'yellow')
    end
end
-- Summary: Paint the AP handover strip over the bottom of any page.
-- Reads core's autopilot handover (AP:handoverSnapshot): each condition's done
-- flag, live value and locked value, and complete. Paints a purple-outlined strip
-- (x 3-338, y 146-195) with AP HANDOVER and SETTLING or COMPLETE, an X in a box
-- that is always available (ap_handover_skip: hand over at once, or close a
-- completed strip), and three chips: ALT (VS, then the locked Y), SPEED (b/s)
-- and HEADING (yaw deg/s, then the locked SEL heading), yellow while settling and
-- green when met. Touches on the page under the strip are removed.
function UI:handoverStrip(f,s)
    local h=(s.autopilot or {}).handover
    if type(h)~='table' then return end
    local top,bottom=146,196
    local kept={}
    for _,r in ipairs(f.regions) do
        if r.y+r.h<=top or r.y>=bottom then kept[#kept+1]=r end
    end
    f.regions=kept
    f:rect(3,top,336,50,'black');f:rect(3,top,336,50,'purple',true)
    f:text(10,153,'AP HANDOVER','purple')
    f:text(84,153,h.complete and 'COMPLETE' or 'SETTLING',h.complete and 'green' or 'gray',1,170)
    -- X in a box: two-pixel strokes inside a 16x16 outline.
    f:rect(318,149,16,16,'gray',true)
    for d=0,1 do
        f:line(322+d,153,329+d,160,'white');f:line(329+d,153,322+d,160,'white')
    end
    f.regions[#f.regions+1]={x=318,y=149,w=16,h=16,action={type='ap_handover_skip'},enabled=allowed(s,{type='ap_handover_skip'}) and true or false}
    local alt,speed,heading=h.altitude or {},h.speed or {},h.heading or {}
    local chips={
        {'ALT',alt.done,alt.done and 'Y '..number(alt.locked,1) or 'VS '..number(alt.value,2,true)},
        {'SPEED',speed.done,number(speed.value,1)..' B/S'},
        {'HEADING',heading.done,heading.done and 'SEL '..number(heading.locked,1) or 'YAW '..number(heading.value,1)},
    }
    for i,chip in ipairs(chips) do
        local x=8+(i-1)*111;local tone=chip[2] and 'green' or 'yellow'
        f:rect(x,170,107,22,tone,true)
        handoverMark(f,x+5,174,chip[2])
        f:text(x+16,174,chip[1],'white',1,88);f:text(x+16,183,chip[3],tone,1,88)
    end
end
-- Summary: Paint the DETAILS box over the ROUTE page for one waypoint.
-- Reads the active route's entry at self.routeDetails: name, X and Z, the altitude
-- it selects and its cruise speed (the selected speed on its leg). Read-only.
-- Captures every hit region like the systems menu: CLOSE or a touch outside closes
-- it, and it closes itself when the ROUTE page or the waypoint is gone.
function UI:waypointDetails(f,s)
    local ap=s.autopilot or {};local route=ap.route or {}
    local entry=(route.entries or {})[self.routeDetails]
    if not ap.active or route.kind~='waypoints' or self.apView~='ROUTE' or not entry then self.routeDetails=nil;return end
    f.regions={};f:rect(40,50,262,122,'black');f:rect(40,50,262,122,'gray',true)
    f:text(48,56,'WAYPOINT '..self.routeDetails..'/'..#route.entries,'cyan')
    f:text(48,68,tostring(entry.name or '--'),'white',2,246)
    local rows={{'X',entry.x},{'Z',entry.z},{'ALTITUDE Y',entry.altitude},{'SPEED B/S',entry.cruiseSpeed}}
    for i,row in ipairs(rows) do
        local y=92+(i-1)*13
        f:text(48,y,row[1],'cyan');f:text(150,y,number(row[2],1),'white',1,140)
    end
    f:button(194,150,100,16,'CLOSE',localAction('route_details',{}),true)
end
-- Summary: Paint the digital anchor's position hold with its engage and release control.
-- The navigation page's ANCHOR tab, beside MAIN and ADVANCED.
function UI:anchorView(f,s)
    local anchor=s.anchorControl or {};local point=anchor.point or {}
    -- Current position comes from the vessel snapshot, which core sends only while it is fresh.
    local v=s.vessel or {}
    local here=live(s) and v.valid~=false and not v.positionUnavailable and type(v.position)=='table' and v.position or {}
    local distance=anchor.distance
    if not finite(distance) and finite(point.x) and finite(point.z) and finite(here.x) and finite(here.z) then
        distance=math.sqrt((here.x-point.x)^2+(here.z-point.z)^2)
    end
    f:center(5,50,330,anchor.active and 'POSITION HOLD ACTIVE' or 'POSITION HOLD OFF',anchor.active and 'purple' or 'gray')
    f:text(5,67,'ANCHOR POINT','cyan');f:text(178,67,'CURRENT POSITION','cyan')
    f:text(5,79,'X '..number(point.x,1)..' Z '..number(point.z,1),'white',1,157)
    f:text(178,79,'X '..number(here.x,1)..' Z '..number(here.z,1),'white',1,157)
    f:text(5,99,'DISTANCE B','cyan');f:text(178,99,'SPEED B/S','cyan')
    f:text(5,111,number(distance,1),'white',1,157);f:text(178,111,number(anchor.horizontalSpeed,1),'white',1,157)
    self:button(f,5,137,330,24,anchor.active and 'RELEASE ANCHOR' or 'ENGAGE ANCHOR',
        {type=anchor.active and 'anchor_cancel' or 'anchor_engage'},s,anchor.active or anchor.available)
end
-- Button-sized forms of the core's autopilot engage refusals (AP:ready, Flight:decorate,
-- Anchor:telemetry, Thrust:activationReady), matched in order on a plain substring.
-- An unmatched reason is shown as sent, cut to the button's 54 characters.
local SHORT_ENGAGE_REASONS={
    {'RELEASE ANCHOR','RELEASE ANCHOR'},
    {'SET DESTINATION','SET DESTINATION'},
    {'ENABLE PROPULSION','ENABLE PROPULSION'},
    {'ESTABLISH ALTITUDE HOLD','SYSTEMS NOT READY'},
    {'SPEED AND HEADING CONTROL','ENABLE SPD/HDG CONTROL'},
    {'HEADING / SIGNED SPEED','NO HEADING/SPEED'},
    {'TELEMETRY STALE','TELEMETRY STALE'},
    {'MEASUREMENT STALE','POSITION STALE'},
    {'POSITION','NO POSITION'},
    {'VELOCITY','NO VELOCITY'},
    {'ORIENTATION','NO ORIENTATION'},
    {'BOW NEAR VERTICAL','NO ORIENTATION'},
    {'IDENTITY','SHIP ID UNVERIFIED'},
    {'COCKPIT','COCKPIT UNAVAILABLE'},
    {'thrust-','PROPULSION NOT READY'},
    {'primary-','PROPULSION NOT READY'},
    {'PROPULSION','PROPULSION NOT READY'},
}
-- Summary: Shorten a core engage refusal to a button-sized label.
local function shortReason(text)
    if type(text)~='string' or text=='' then return 'UNAVAILABLE' end
    for _,rule in ipairs(SHORT_ENGAGE_REASONS) do
        if text:find(rule[1],1,true) then return rule[2] end
    end
    return text:sub(1,54)
end
-- Summary: Draw a full-width engage button (ENGAGE AP, START ROUTE, GO TO), naming why it is unavailable when touched.
-- Arguments: frame, top y, label, the engage action, snapshot, whether the page has
-- something to engage (ready) and the reason when it has not (blocked: no waypoints, no
-- saved destinations, a MOVE preview open). Reasons, first that applies:
--   core locks from allowed() (CORE STALE, FLEET NOT READY, KILL LIFT ARMED), since
--   nothing on the page helps while they hold;
--   the page reason;
--   the anchor holding position (RELEASE ANCHOR): core refuses every engage then;
--   the core's own engage refusal (autopilot.engageReason, shortened). It is judged
--   on the single-destination draft, so its draft-only reason (SET DESTINATION) does
--   not apply to START ROUTE or GO TO.
-- An unavailable button keeps a hit region carrying its reason; UI:touch records a touch
-- on it, and for UNAVAILABLE_NOTICE_SECONDS afterwards the button shows the reason in
-- yellow in place of its label. The notice clears early once the button becomes
-- available, and on leaving the page.
function UI:engageButton(f,y,label,action,s,ready,blocked)
    local permitted,locked=allowed(s,action)
    local ap=s.autopilot or {}
    local apReason
    if (s.anchorControl or {}).active then apReason='RELEASE ANCHOR'
    elseif ap.available==false then
        local why=ap.engageReason
        local draftOnly=type(why)=='string' and action.type~='ap_engage' and why:find('SET DESTINATION',1,true)
        if not draftOnly then apReason=shortReason(why) end
    end
    local enabled=ready and permitted and apReason==nil and true or false
    local reason=(not permitted and locked) or (not ready and blocked) or apReason or 'UNAVAILABLE'
    local notice=self.unavailableNotice
    local showing=notice and notice.label==label and not enabled and os.clock()-notice.at<UI.UNAVAILABLE_NOTICE_SECONDS
    if notice and notice.label==label and not showing then self.unavailableNotice=nil end
    f:button(5,y,330,15,showing and '' or label,action,enabled)
    if showing then f:center(5,y+4,330,notice.text:sub(1,54),'yellow') end
    if not enabled then f.regions[#f.regions].unavailable={label=label,text=reason} end
end
-- Summary: Render destination setup and the independent saved/ordered lists.
-- Reads draft, library and playlist data into independent local lists and binds validated editing actions.
function UI:navigation(f,s)
    local ap=s.autopilot or {}
    if not ap.active then self.apView=nil;self.apDataPage=nil;self.apProgress=nil end
    -- After final arrival the AP page stays while the anchor holds her and the
    -- altitude change finishes, so ABORT stays at hand; it returns once she is there.
    if ap.active or type(ap.altitudeChange)=='table' then self:autopilot(f,s);return end
    local draft=ap.destination or {};local section=self.navSection or 'MAIN';local advanced=section=='ADVANCED'
    for i,name in ipairs({'MAIN','ADVANCED','ANCHOR'}) do
        f:button(64+(i-1)*74,24,66,15,name,localAction('nav_section',{view=name}),true,section==name)
    end
    f:line(3,44,338,44)
    if section=='ANCHOR' then self:anchorView(f,s);return end
    if not advanced then
        f:text(5,50,'DESTINATION','cyan')
        for _,d in ipairs({{5,65,'X','x'},{184,65,'Z','z'},{5,110,'ALTITUDE','altitude'},{184,110,'SPEED B/S','cruiseSpeed'}}) do
            self:field(f,d[1],d[2],150,d[3],draft[d[4]],d[4],{type='ap_edit',key=d[4]},s)
        end
        self:button(f,5,155,166,15,'USE CURRENT POSITION',{type='ap_current'},s)
        f:button(179,155,156,15,'SAVED DESTINATIONS',localAction('nav_section',{view='ADVANCED'}),true)
        self:engageButton(f,177,'ENGAGE AP',{type='ap_engage'},s,true)
        return
    end
    local route=self.navMode=='route';local picking=self.addFromSaved==true
    f:button(35,49,132,15,'SINGLE DESTINATION',localAction('nav_mode',{mode='single'}),true,not route)
    f:button(175,49,132,15,'WAYPOINT ROUTE',localAction('nav_mode',{mode='route'}),true,route)
    local entries=(route and not picking) and ap.playlist or (ap.library or {}).entries or {}
    entries=entries or {}
    local selected=(route and not picking) and self.selectedWaypoint or self.selectedDestination
    -- MOVE previews a waypoint's new position locally until CONFIRM; a route that
    -- changes underneath (count or the moving waypoint) ends the preview.
    -- nil outside the route list (not false), so `moving~=nil` below means a preview is open.
    local moving=(route and not picking and self.moving) or nil
    if moving and (#entries~=moving.count or (entries[moving.from] or {}).name~=moving.name) then self.moving=nil;moving=nil end
    if moving then
        local shown={};for i,item in ipairs(entries) do shown[i]=item end
        table.insert(shown,moving.to,table.remove(shown,moving.from))
        entries=shown;selected=moving.to
        local offset=self.listOffset or 0
        if moving.to<=offset then self.listOffset=moving.to-1 elseif moving.to>offset+3 then self.listOffset=moving.to-3 end
    end
    -- The route list ends in a + slot that appends a waypoint at her position.
    local adding=route and not picking and not moving
    local slots=#entries+(adding and 1 or 0)
    local pending=adding and self.newWaypoint
    if pending and #entries>=pending.index then
        selected=pending.index;self.newWaypoint=nil
        self.listOffset=math.max(0,slots-3)
    elseif pending and os.clock()-pending.at>10 then self.newWaypoint=nil end
    selected=math.max(1,math.min(selected or 1,#entries));local entry=entries[selected]
    -- A MOVE preview keeps the saved selection, so CANCEL returns to it.
    if not moving then
        if route and not picking then self.selectedWaypoint=selected else self.selectedDestination=selected end
    end
    self.listOffset=math.max(0,math.min(self.listOffset or 0,math.max(0,slots-3)))
    f:text(5,71,picking and 'ADD FROM SAVED' or route and 'WAYPOINT ROUTE' or 'SAVED DESTINATIONS','cyan')
    f:line(158,86,158,155)
    -- Three rows; a longer list, or MOVE, narrows them for up/down arrows beside it.
    -- The arrows scroll one row, or while moving shift the yellow waypoint.
    local scrolls=slots>3 or moving~=nil;local rowW=scrolls and 124 or 145
    for i=1,3 do
        local index=(self.listOffset or 0)+i;local item=entries[index];local rowY=88+(i-1)*22
        if item then
            local label=((route and not picking) and index..' ' or '')..(item.name or '--')
            f:button(5,rowY,rowW,19,label,not moving and localAction('highlight',{index=index,route=route and not picking}) or nil,true,false)
            if moving and index==selected then
                f:rect(5,rowY,rowW,19,'yellow',true);f:center(5,rowY+6,rowW,label,'yellow')
            elseif index==selected then f:rect(5,rowY,rowW,19,'cyan',true) end
        elseif adding and index==#entries+1 then
            -- Saved as a linked destination; without a writable destination disk the
            -- pilot confirms adding it to the route only.
            local plusAction=(ap.library or {}).writable and {type='ap_route_new'} or localAction('waypoint_review')
            self:button(f,5,rowY,rowW,19,'+',plusAction,s,#entries<64)
        end
    end
    if scrolls then
        local offset=self.listOffset or 0
        for i,delta in ipairs({-1,1}) do
            local y=88+(i-1)*33;local enabled,action
            if moving then enabled=entries[moving.to+delta]~=nil;action=localAction('move_step',{delta=delta})
            else enabled=delta<0 and offset>0 or delta>0 and offset<slots-3;action=localAction('list_page',{delta=delta,count=slots}) end
            f:button(133,y,20,30,'',action,enabled)
            local tone=enabled and 'white' or 'gray';local cy=y+15
            f:line(138,delta<0 and cy+3 or cy-2,143,delta<0 and cy-2 or cy+3,tone)
            f:line(143,delta<0 and cy-2 or cy+3,148,delta<0 and cy+3 or cy-2,tone)
        end
    end
    if entry then
        f:text(168,88,'SELECTED '..(route and not picking and 'WAYPOINT' or 'DESTINATION'),'cyan',1,168)
        local commitType=route and not picking and 'ap_route_edit' or 'destination_edit'
        f:button(168,99,168,13,'',localAction('edit',{key='name',label='NAME',value=entry.name,commit={type=commitType,index=selected,key='name'}}),live(s) and not picking and not moving)
        f:text(172,102,entry.name or '--','yellow',1,160)
        for i,key in ipairs({'x','z','altitude','cruiseSpeed'}) do
            local val=entry[key] or draft[key];local y=113+(i-1)*11
            f:text(168,y,({x='X',z='Z',altitude='ALT',cruiseSpeed='SPEED'})[key],'cyan')
            f:button(216,y-2,119,11,'',localAction('edit',{key=key,label=key,value=val,commit={type=commitType,index=selected,key=key}}),live(s) and not picking and not moving)
            f:text(222,y,number(val,1),'yellow',1,110)
        end
    end
    if picking then
        f:button(5,175,159,15,'CANCEL',localAction('end_pick'),true)
        self:button(f,178,175,157,15,'ADD WAYPOINT',{type='ap_route_add',destinationIndex=selected},s,entry~=nil)
    elseif moving then
        -- CONFIRM sends the previewed position as one move; CANCEL restores the order.
        if moving.to~=moving.from then self:button(f,5,162,138,15,'CONFIRM',{type='ap_route_move',index=moving.from,to=moving.to},s,true)
        else f:button(5,162,138,15,'CONFIRM',localAction('move_end'),true) end
        f:button(150,162,52,15,'EDIT',nil,false)
        f:button(209,162,66,15,'REMOVE',nil,false)
        f:button(282,162,53,15,'CANCEL',localAction('move_end'),true)
        self:engageButton(f,179,'START ROUTE',localAction('unavailable'),s,false,'FINISH MOVE')
    elseif route then
        f:button(5,162,138,15,'ADD FROM SAVED',localAction('pick'),true)
        f:button(150,162,52,15,'EDIT',localAction('edit_selected',{route=true}),entry~=nil)
        self:button(f,209,162,66,15,'REMOVE',{type='ap_route_remove',index=selected},s,entry~=nil)
        f:button(282,162,53,15,'MOVE',localAction('move_start'),entry~=nil and #entries>1)
        self:engageButton(f,179,'START ROUTE',{type='ap_route_engage'},s,#entries>0,'NO WAYPOINTS')
    else
        self:button(f,5,162,104,15,'ADD',{type='destination_save'},s,(ap.library or {}).writable and draft.x~=nil and draft.z~=nil)
        f:button(116,162,104,15,'EDIT',localAction('edit_selected'),entry~=nil)
        self:button(f,227,162,108,15,'REMOVE',{type='destination_delete',index=selected},s,entry~=nil and (ap.library or {}).writable)
        self:engageButton(f,179,'GO TO',{type='ap_saved_engage',index=selected},s,entry~=nil,'NO DESTINATIONS')
    end
end

-- Section: Settings | Existing configuration groups, numeric edits and diagnostics.
local settingsGroups={
    GENERAL={{'COCKPIT INPUTS','TARGET'},{'PID / LIMITS','PID'},{'NAV / ANCHOR','NAV'},
        {'DISPLAY','DISPLAY'},{'PROPULSION','PROPULSION'},{'LIFT MAINTENANCE','MAINTENANCE'},
        {'CURRENT ISSUES','ISSUES'},{'DEBUG','DEBUG'},{'CREDITS','CREDITS'}},
    TARGET={{'SEL HEADING','SEL HEADING'},{'SEL THROTTLE','SEL THROTTLE'},
        {'ALTITUDE SELECTOR','INPUT ALTITUDE'},{'STRAFE SETTINGS','STRAFE SETTINGS'},{'GENERAL LIMITS','GENERAL LIMITS'}},
    PID={{'ALTITUDE PID / LIMITS','ALT PID'},{'VERTICAL SPEED PID','VS PID'},
        {'ACTUATOR / HOVER / TRIM','LIMITS'},{'STARTUP SHAPING','STARTUP'},{'TRIM PID','TRIM PID'},{'BOUNDED TESTS','TUNING'}},
    NAV={{'ANCHOR SETTINGS','NAV ANCHOR'},{'AUTOPILOT SETTINGS','NAV AUTOPILOT'}},
    ['NAV AUTOPILOT ADVANCED']={{'ALIGNMENT','ALIGNMENT'},{'STEERING','STEERING'},{'TURNS','TURNS'},
        {'SPEED / TRACKING','SPEED / TRACKING'},{'APPROACH / ARRIVAL','APPROACH / ARRIVAL'},{'RECOVERY / DRIFT','RECOVERY / DRIFT'}},
    ['PROP PID']={{'SPEED PID','PROP SPEED PID'},{'ACCELERATION PID','PROP ACCEL PID'},{'HEADING PID','PROP YAW PID'}},
}
local settingParents={TARGET='GENERAL',PID='GENERAL',NAV='GENERAL',DISPLAY='GENERAL',PROPULSION='GENERAL',MAINTENANCE='GENERAL',
    ISSUES='GENERAL',DEBUG='GENERAL',CREDITS='GENERAL',['PROP PID']='PROPULSION',['PROP LIMITS']='PROPULSION',
    ['GENERAL LIMITS']='TARGET',['TRIM PID']='PID',['SEL HEADING']='TARGET',['SEL THROTTLE']='TARGET',['INPUT ALTITUDE']='TARGET',['STRAFE SETTINGS']='TARGET',
    ['ALT PID']='PID',['VS PID']='PID',LIMITS='PID',STARTUP='PID',TUNING='PID',['NAV ANCHOR']='NAV',['NAV AUTOPILOT']='NAV',
    ['PROP SPEED PID']='PROP PID',['PROP ACCEL PID']='PROP PID',['PROP YAW PID']='PROP PID',
    ['NAV AUTOPILOT ADVANCED']='NAV AUTOPILOT',ALIGNMENT='NAV AUTOPILOT ADVANCED',STEERING='NAV AUTOPILOT ADVANCED',
    TURNS='NAV AUTOPILOT ADVANCED',['SPEED / TRACKING']='NAV AUTOPILOT ADVANCED',
    ['APPROACH / ARRIVAL']='NAV AUTOPILOT ADVANCED',['RECOVERY / DRIFT']='NAV AUTOPILOT ADVANCED'}
-- Advanced autopilot groups: each view lists these navigation.autopilot settings, in order.
-- Cruise altitude, its Y and cruise acceleration are on the NAV AUTOPILOT page itself.
local autopilotSettingGroups={
    ALIGNMENT={'align_settle_seconds','align_tolerance_deg','realign_heading_deg','cruise_depart_margin'},
    STEERING={'lookahead_seconds','lookahead_min_blocks','lookahead_max_blocks','intercept_limit_deg','predict_seconds'},
    TURNS={'turn_rate_deg_s','pivot_angle_deg','fly_through_min_speed','final_choice_override'},
    ['SPEED / TRACKING']={'speed_lead','crawl_speed','quality_heading_deg','quality_heading_limit_deg',
        'quality_offset_blocks','quality_offset_limit_blocks'},
    ['APPROACH / ARRIVAL']={'arrival_radius','glide_deceleration','final_approach_speed','glide_response_seconds',
        'final_hold_speed','final_lateral_seconds','final_lateral_speed'},
    ['RECOVERY / DRIFT']={'resume_seconds','lateral_trim_gain'},
}
-- Summary: Paint one setting row: -, the label and value (opens the editor), +.
-- A toggle entry (e.toggle, value 1 on / 0 off) paints its label with a checkbox at
-- the row's right edge, marked with an X while on; the label and the box form one
-- touch area that flips the setting.
local function settingRow(self,f,s,y,e,label)
    if not e then return end
    local valid=finite(e.value)
    local kind=e.localSetting and 'display_setting' or 'setting_update'
    if e.toggle then
        local on=valid and e.value>=.5
        self:checkbox(f,5,y,331,label or e.label or e.key,on,{type=kind,key=e.key,value=on and 0 or 1},s,valid)
        return
    end
    self:button(f,5,y,24,15,'-',{type=kind,key=e.key,value=valid and math.max(e.min,e.value-e.step)},s,valid)
    f:button(35,y,270,15,label or ((e.label or e.key)..' '..number(e.value,3)),localAction('setting_edit',{entry=e}),live(s) and valid)
    self:button(f,312,y,24,15,'+',{type=kind,key=e.key,value=valid and math.min(e.max,e.value+e.step)},s,valid)
end
-- Summary: Paint the general NAV AUTOPILOT settings page.
-- Reads the nav_autopilot_ entries from core's settings: a Cruise altitude
-- checkbox (cruise_altitude_enabled 1 / 0; a tap sends the other value), its Y,
-- cruise acceleration (speed_ramp), then ADVANCED ROUTE SETTINGS for the grouped rest.
function UI:autopilotSettings(f,s)
    local byKey={}
    for _,e in ipairs((s.settings or {}).entries or {}) do byKey[e.key]=e end
    local switch=byKey.nav_autopilot_cruise_altitude_enabled
    local valid=switch~=nil and finite(switch.value)
    local on=valid and switch.value>=.5
    self:checkbox(f,5,52,331,'Cruise altitude',on,
        {type='setting_update',key='nav_autopilot_cruise_altitude_enabled',value=on and 0 or 1},s,valid)
    local y=byKey.nav_autopilot_cruise_altitude
    settingRow(self,f,s,72,y,y and 'CRUISE Y '..number(y.value,1))
    settingRow(self,f,s,91,byKey.nav_autopilot_speed_ramp)
    f:line(3,114,338,114)
    f:button(5,121,330,20,'ADVANCED ROUTE SETTINGS',localAction('settings',{view='NAV AUTOPILOT ADVANCED'}),true)
end
-- Summary: Paint the approved builder plate and owner credits with core's reported build identity.
-- Reads coreVersion, coreBuild and local scroll position. Clips content between the fixed
-- page header and main navigation; Back and endpoint-gated scroll controls stay visible.
function UI:credits(f,s)
    local offset=math.max(0,math.min(UI.CREDITS_SCROLL_MAX,self.creditsOffset or 0))
    self.creditsOffset=offset
    f:button(5,24,58,15,'< BACK',localAction('settings',{view='GENERAL'}),true)
    f:button(302,24,16,15,'^',localAction('credits_scroll',{delta=-16}),offset>0)
    f:button(322,24,16,15,'v',localAction('credits_scroll',{delta=16}),offset<UI.CREDITS_SCROLL_MAX)
    local content=P.new()
    content:builderMark(13-offset)
    content:flower(147,88-offset)
    content:center(0,149-offset,342,'A.E.V. AMARYLLIS','purple',2)
    content:center(0,174-offset,342,'PRINCIPAL DESIGN & CONSTRUCTION','purple')
    content:center(0,185-offset,342,'DarkLugia4000','white')
    local version=type(s.coreVersion)=='string' and s.coreVersion or '--'
    local build=type(s.coreBuild)=='string' and s.coreBuild or '--'
    content:center(0,206-offset,342,'AMARYLLIS CORE SYS v'..version..' | BUILD '..build,'purple')
    content:center(0,217-offset,342,'DarkLugia4000','white')
    content:center(0,234-offset,342,'FLIGHT TESTING AND TUNING','purple')
    content:center(0,245-offset,342,'DarkLugia4000','white')
    content:center(0,267-offset,342,'Crashed endearingly, many, many times.','gray')
    for y=44,193 do
        f.rows[y+1]=content.rows[y+1]
    end
end
-- Summary: Move the local Credits viewport within its content bounds.
-- Reads a pixel delta; changes only the renderer's scroll position while Credits is visible.
function UI:scrollCredits(delta)
    if self.page~='SETTINGS' or self.settingsView~='CREDITS' or not finite(delta) then return end
    self.creditsOffset=math.max(0,math.min(UI.CREDITS_SCROLL_MAX,(self.creditsOffset or 0)+delta))
end
-- Summary: Clamp a Settings list to valid pages and paint previous/next controls.
-- Reads item count and page size; updates local offset and disables arrows at the endpoints.
function UI:settingsPager(f,count,size,y)
    y=y or 175
    self.settingsPageSize=size
    local last=math.max(0,math.ceil(count/size)-1)*size
    self.settingsOffset=math.max(0,math.min(last,self.settingsOffset or 0))
    local offset=self.settingsOffset
    f:button(5,y,24,15,'<',localAction('settings_page',{count=count,delta=-1}),offset>0)
    f:button(312,y,24,15,'>',localAction('settings_page',{count=count,delta=1}),offset<last)
    f:center(35,y+4,270,tostring(math.floor(offset/size)+1)..' / '..tostring(math.max(1,math.ceil(count/size))),'gray')
    return offset
end
-- Summary: Format elapsed times reported in Core seconds, preserving missing observations.
local function ageText(age)
    if not finite(age) or age<0 then return 'NO RECORD' end
    if age<60 then return number(age,1)..' S AGO' end
    return math.floor(age/60)..' MIN '..math.floor(age%60)..' S AGO'
end

-- Summary: Read a specific chamber refusal and select a check from verified provider fields.
local function chamberIssue(s,id,name,raw)
    local node=s.nodes[id]
    local provider=((node.status or node).providers or {})[name] or {}
    local last=(node.activityHistory or {})[name]
    local item={id=id,node=node.id,raw=raw,lastLabel='LAST VALID ACTIVITY',
        last='NO RECORD',reading='ACTIVITY UNVERIFIED',
        check='OPEN LIFT ON '..id..' AND CHECK WHETHER THE PROVIDER REPORTS ON OR OFF.'}
    if last and type(last.active)=='boolean' and finite(last.age) and last.age>=0 then
        item.last=(last.active and 'ON  ' or 'OFF  ')..ageText(last.age)
    end
    if node.online~=true then
        item.reading='NO FRESH CHAMBER STATUS'
        item.check='CHECK CHAMBER POWER AND THE WIRED MODEM.'
        return item
    end
    local signal=provider.signalValid and provider.signalStrength
    local target=provider.targetValid and provider.targetAmount
    local minimum=provider.minimumNonzeroTarget
    item.reading='LINK '..number(signal,0)..'/15   TARGET '..number(target,0)..'   MIN '..number(minimum,0)
    if provider.presenceValid and not provider.present then
        item.check='CHECK THE PROVIDER NAME AND WIRED MODEM ON '..id..'.'
    elseif provider.activeValid and type(provider.active)=='boolean' then
        item.reading='ACTIVITY NOW '..(provider.active and 'ON' or 'OFF')..'   LINK '..number(signal,0)..'/15'
        item.lastLabel='CURRENT STATUS AGE'
        item.last=ageText(node.statusAgeSeconds)
        item.check='CORE NOW HAS AN ACTIVITY READING. CHECK THE LATEST LIFT REPORT FOR THE FAILED STEP.'
    elseif not finite(signal) then
        item.check='SIGNAL UNVERIFIED. CHECK THE LINK READING ON THE CHAMBER LIFT PAGE.'
    elseif provider.controlRole=='fine' and signal==0 then
        if finite(target) and finite(minimum) and target==minimum then
            item.check='TARGET IS AT MINIMUM. OPEN LIFT ON '..id..' AND CHECK IF THE BURNER REPORTS ON OR OFF.'
        elseif finite(target) and finite(minimum) and target>minimum then
            item.check='TARGET EXCEEDS MINIMUM. COMPARE THE REQUESTED TARGET AND THE BURNER READBACK.'
        else
            item.check='CHECK THE BURNER TARGET AND ITS MINIMUM ON '..id..' BEFORE ADJUSTING THE LINK.'
        end
    elseif provider.controlRole=='bulk' and signal==0 then
        item.check='CHECK THE VENT LINK AND RECEIVER ON '..id..'. VERIFY THE EXPECTED SIGNAL FOR THIS PHASE.'
    elseif signal>0 then
        item.check='SIGNAL PRESENT. CHECK THE ACTIVITY READBACK ON '..id..' BEFORE CHANGING THE LINK.'
    end
    return item
end

-- Summary: Compare only fresh, valid drive readbacks to their actual requests during heading saturation.
local function steeringCheck(s,item)
    local thrust=s.thrust or {}
    local h=thrust.headingControl or {}
    item.summary='HEADING CONTROL HAS REACHED ITS LIMIT.'
    item.reading='TURN '..number(h.measuredYawRate,2,true)..'   REQ '..number(h.targetYawRate,2,true)..' DEG/S'
    item.check='OPEN SHIP > PROP. COMPARE REQUESTED AND APPLIED OUTPUT ON THE LATERAL DRIVES.'
    local verified,total=0,0
    local maxGap,worstShortfall=0,0
    for _,q in ipairs(quads) do
        local role='thrust-'..roles[q]
        local node=(thrust.roles or {})[role] or {}
        for _,side in ipairs({'p','s'}) do
            local drive='lateral-'..roles[q]..'-'..side
            local req=(node.requested or {})[drive]
            local response=(node.readbacks or {})[drive] or {}
            if node.online and node.statusFresh and node.readbackFresh and response.valid and
                finite(req) and finite(response.shiftLevel) then
                verified=verified+1
                local gap=req-response.shiftLevel/256
                if math.abs(req)>=0.995 then total=total+1 end
                if gap>worstShortfall and gap>=0.02 then
                    worstShortfall=gap
                    item.id=role
                    item.node=node.nodeId
                    item.summary=q..' '..(side=='p' and 'PORT' or 'STARBOARD')..'   REQ '..number(req*100,0)..'%  APPLIED '..number(response.shiftLevel/256*100,0)..'%'
                    item.check='OPEN SHIP > PROP. CHECK IF THIS DRIVE KEEPS FALLING SHORT AS THE TURN CONTINUES.'
                end
                maxGap=math.max(maxGap,math.abs(gap))
            end
        end
    end
    if maxGap<0.02 and verified==8 and total>0 then
        item.summary='ALL 8 DRIVES WITHIN 2 PCT OF REQUESTED OUTPUT.'
        item.check='OUTPUT IS AT THE LIMIT. WATCH TURN RATE AS THE HEADING ERROR CLOSES.'
    end
end

-- Summary: Build one live index for both pages. Keep raw text and identity separate from display labels.
local function issueIndex(ui,s)
    local rows,byKey,seen={},{},{}
    local function add(key,title,tone,member)
        local row=byKey[key]
        -- A second failed peripheral on one computer needs its own report.
        -- Never replace a different provider's raw error in the same slot.
        if row and row.byId[member.id] and row.byId[member.id].raw~=member.raw then
            key=key..':'..member.raw
            row=byKey[key]
        end
        if not row then
            row={key=key,title=title,tone=tone,members={},byId={}}
            byKey[key]=row
            rows[#rows+1]=row
        end
        if tone=='red' then row.tone=tone end
        member.identity=member.axis or (member.id..':'..tostring(member.node)..':'..(member.provider or ''))
        if not row.byId[member.id] then
            row.members[#row.members+1]=member
            row.byId[member.id]=member
        end
    end
    local function collect(value,tone,axis)
        if not value or value=='' then return end
        local raw=tostring(value)
        if seen[raw] then return end
        seen[raw]=true
        local q,msg=raw:match('^([FB][LR]):%s*(.+)$')
        -- Core also emits lift refusals without the quadrant colon.
        local boiler,name=raw:match('^([FB][LR])/(.-) LOW BOILER EFFICIENCY ')
        if not boiler then boiler,name=raw:match('^([FB][LR])/(.-) BOILER EFFICIENCY UNAVAILABLE') end
        if boiler then
            local chamber=(s.nodes or {})[boiler] or {}
            local p=((chamber.status or chamber).providers or {})[name] or {}
            local verified=chamber.online and p.boilerEfficiencyValid and finite(p.boilerEfficiency)
            local efficiency=verified and p.boilerEfficiency or nil
            local item={id=boiler,node=chamber.id,provider=name,raw=raw,
                reading='BOILER EFFICIENCY  '..number(efficiency and efficiency*100,1)..'%   REQ 100%',
                check='CHECK THE VENT CONNECTION AND BOILER READING ON '..boiler..'.'}
            if verified and efficiency<1 then
                item.check='CHECK WATER AND HEAT AT THE BOILER FOR '..boiler..'. VERIFY THAT EFFICIENCY REACHES 100%.'
            elseif verified then
                item.check='EFFICIENCY NOW MEETS THE REQUIREMENT. CHECK THE CURRENT LIFT REPORT ON '..boiler..'.'
            end
            add(verified and 'boiler:low' or 'boiler:unknown',verified and 'BOILER EFFICIENCY CHECK' or
                'BOILER READING UNVERIFIED',tone,item)
            return
        end
        local silent=raw:match('^CHAMBER ([FB][LR]) SILENT ')
        if silent and (s.nodes or {})[silent] and s.nodes[silent].online==false then
            local node=s.nodes[silent]
            add('silent','CHAMBER STATUS MISSING','red',{id=silent,node=node.id,raw=raw,
                reading='NO FRESH STATUS',lastLabel='LAST ACCEPTED STATUS',last=ageText(node.statusAgeSeconds),
                check='CHECK COMPUTER POWER AND THE WIRED MODEM. LOOK FOR A FRESH STATUS ON LIFT.'})
            return
        end
        if not q then
            q,msg=raw:match('^CHAMBER ([FB][LR]) (UNCONFIRMED; CHECK PROBE; CHECK BOILER)$')
        end
        local node=q and (s.nodes or {})[q]
        if node then
            local code,name=msg:match('^([A-Z_]+):(.+)$')
            if code=='PROVIDER_ACTIVITY_UNKNOWN' or code=='PROVIDER_ACTIVITY_UNKNOWN_BEFORE_APPLY' then
                local p=((node.status or node).providers or {})[name] or {}
                local member=chamberIssue(s,q,name,raw)
                member.provider=name
                member.summary='CORE CANNOT VERIFY PROVIDER ACTIVITY.'
                add(code..':'..(p.controlRole or name),'LIFT ACTIVITY UNKNOWN',tone,member)
                return
            end
        end
        local item={id=q or axis or 'CORE',node=node and node.id,raw=raw}
        if item.id=='CORE' then item.node=(s.coreIdentity or {}).id end
        local title=msg or raw
        local key=q and 'chamber:'..msg or 'fault:'..raw
        if raw=='DRIVETRAIN FAIL: PROPULSION POWER LINK OFF' and (s.propulsionPower or {}).state=='OFF' then
            local power=s.propulsionPower
            title='PROPULSION POWER OFF'
            item.summary='CORE READS NO SIGNAL ON THE PROPULSION LINK.'
            item.id='CORE'
            item.reading='POWER LINK  '..number(power.level,0)..' / 15'
            item.lastLabel='LAST POSITIVE SIGNAL'
            item.last=ageText(power.lastPoweredAge)
            if power.level==0 then
                item.check='CHECK THE STRESSOMETER SHAFT. IF TURNING, CHECK THE COMPARATOR AND REDSTONE LINK.'
            end
        elseif raw=='HEADING CONTROL SATURATED' then
            item.axis='HDG'
            steeringCheck(s,item)
        elseif raw=='TRIM AUTHORITY LIMITED' then
            item.reading='CHAMBER SPREAD '..number((s.trimControl or {}).levelSpreadBlocks,1)..' B'
            item.check='OPEN SHIP > TRIM. CHECK CHAMBER HEIGHTS AND LOAD DISTRIBUTION.'
        elseif msg=='UNCONFIRMED; CHECK PROBE; CHECK BOILER' then
            title='CHAMBER LIFT UNVERIFIED'
            item.check='CHECK THE BALLOON PROBE FIRST. VERIFY BOILER EFFICIENCY ON SHIP > LIFT.'
        elseif q then
            item.reading=node and node.online and 'CHAMBER ONLINE' or 'CHECK CHAMBER STATUS'
            item.check='OPEN LIFT ON '..q..' AND COMPARE THE REPORTED FAULT WITH THE PROVIDER READINGS.'
            if node and node.online and node.ready then
                item.lastLabel='CURRENT STATUS AGE'
                item.last=ageText(node.statusAgeSeconds)
            end
        elseif raw:find('CHECK BOILER',1,true) then
            item.check='CHECK BOILER EFFICIENCY ON SHIP > LIFT.'
        end
        add(key,title,tone,item)
    end
    local current,tone,systemState=issue(ui,s)
    if not live(s) then return {{title=current,tone=tone}},{} end
    for _,entry in ipairs(controllerIssues(s)) do collect(entry.detail,entry.tone,entry.axis) end
    if not systemState then collect(current,tone) end
    for _,fault in ipairs(s.faults or {}) do collect(fault,'yellow') end
    for _,id in ipairs(quads) do
        local node=(s.nodes or {})[id]
        if node and node.online==true and not disassembled(s) then
            for _,fault in ipairs(node.faults or {}) do collect(id..': '..tostring(fault),'yellow') end
        end
    end
    -- Core clears the live rejection on the next accepted status. Historical
    -- lastRejected counters alone cannot prove the controller is still failing.
    local thrust=not disassembled(s) and s.thrust or {}
    for _,endpoints in ipairs({thrust.roles or {},thrust.units or {}}) do
        local names={}
        for name,endpoint in pairs(endpoints) do
            if (endpoint.statusRejection and not endpoint.statusFresh) or
                (endpoint.statusFresh and endpoint.primaryRundownWriteIssue) then names[#names+1]=name end
        end
        table.sort(names)
        for _,name in ipairs(names) do
            local endpoint=endpoints[name]
            local reject=endpoint.statusRejection
            if endpoint.statusFresh then
                add('trace:'..name,'RUNDOWN TRACE INVALID','yellow',{id=name,node=endpoint.nodeId,
                    raw=endpoint.primaryRundownWriteIssue,summary='CORE ACCEPTED STATUS BUT REJECTED THE TRACE.',
                    reading='DRIVE READBACK  '..(endpoint.readbackFresh and 'FRESH' or 'UNVERIFIED'),
                    lastLabel='LAST ACCEPTED STATUS',last=ageText(endpoint.statusAgeSeconds),
                    check='OPEN DETAILS AND CHECK THE DRIVE TRACE. COMPARE CORE AND DRIVE BUILDS.'})
            elseif reject.sender==endpoint.nodeId and finite(reject.sender) and finite(reject.age) and reject.age>=0 then
                local trace=reject.reason=='INVALID RUNDOWN WRITE TRACE'
                local check='OPEN DETAILS FOR THE REFUSAL. CHECK THE STATUS PAGE ON '..name..'.'
                if trace then
                    check='COMPARE CORE AND DRIVE BUILDS. CHECK THE RUNDOWN TRACE ON THE DRIVE COMPUTER.'
                elseif reject.reason=='STALE CORE SESSION' or reject.reason=='ENDPOINT BOOT DOES NOT MATCH ITS HELLO' then
                    check='CHECK THE HELLO AND SESSION ON '..name..'. WATCH FOR A NEW ACCEPTED STATUS.'
                elseif reject.reason=='OLD SEQUENCE' then
                    check='COMPARE THE STATUS SEQUENCE ON '..name..' WITH CORE. CHECK FOR REPEATED PACKETS.'
                end
                add('reject:'..name,'STATUS REJECTED','red',{id=name,node=reject.sender,raw=reject.reason,
                    summary='CORE RECEIVES PACKETS BUT REJECTS STATUS.',
                    reading='LAST REJECTED STATUS  '..ageText(reject.age),
                    lastLabel='LAST ACCEPTED STATUS',last=ageText(endpoint.statusAgeSeconds),
                    check=check})
            end
        end
    end
    if #rows==0 then rows[1]={title=systemState and current~='' and current or 'STATUS CLEAR',tone=tone} end
    return rows,byKey
end

-- Summary: Wrap the original fault into pixel-sized rows, retaining provider separators for debugging.
local function diagnosticLines(item)
    local lines={}
    local function append(text)
        local value=tostring(text):gsub('%c',' ')
        for i=1,#value,53 do lines[#lines+1]=value:sub(i,i+52) end
    end
    append('RAW ERROR')
    append(item.raw)
    if item.node then append('COMPUTER #'..item.node..'  '..item.id) end
    if item.lastLabel then append(item.lastLabel..'  '..item.last) end
    if item.reading then append(item.reading) end
    return lines
end

-- Summary: Paint the current evidence and a bounded two-line next check, with raw diagnostics one tap away.
function UI:issueDetail(f,row,member)
    local id=member.id..(member.node and ' #'..member.node or '')
    f:text(8,51,id,'cyan',1,131)
    f:text(334-math.min(#row.title,31)*6,51,row.title,row.tone,1,186)
    if self.issueRaw then
        local lines=diagnosticLines(member)
        local page=math.min(self.issueRaw,math.ceil(#lines/6))
        for i=1,6 do
            local line=lines[(page-1)*6+i]
            if line then f:text(8,66+(i-1)*12,line,line=='RAW ERROR' and 'cyan' or 'white',1,326) end
        end
        f:button(6,142,155,17,'< SUMMARY',localAction('issue_raw',{index=false}),true)
        if #lines>6 then
            f:button(176,142,160,17,'MORE '..page..' / '..math.ceil(#lines/6),localAction('issue_raw',
                {index=page%math.ceil(#lines/6)+1}),true)
        end
        return
    end
    f:text(8,66,member.provider or member.summary or member.raw,'white',1,326)
    f:text(8,80,member.reading or 'SEE DETAILS FOR THE ORIGINAL REPORT','white',1,326)
    if member.lastLabel then
        f:text(8,93,member.lastLabel,'white')
        f:text(334-#member.last*6,93,member.last,'yellow')
    end
    f:line(6,105,335,105,'gray')
    f:text(8,112,member.check and 'NEXT CHECK' or 'DIAGNOSTICS','cyan')
    local hint=member.check or 'OPEN DETAILS FOR THE EXACT MESSAGE FROM CORE.'
    if #hint>53 then
        local first=hint:sub(1,54):match('^(.*) ') or hint:sub(1,53)
        f:text(8,124,first,'white')
        f:text(8,135,hint:sub(#first+1):gsub('^ ',''),'white',1,326)
    else f:text(8,124,hint,'white',1,326) end
    f:button(6,146,160,16,self.issueMember and '< CHAMBERS' or '< ISSUES',localAction('issue_up'),true)
    f:button(176,146,160,16,'DETAILS',localAction('issue_raw',{index=1}),true)
end

-- Summary: Resolve selection by live fault identity on both pages. Discard readings when a fault disappears.
function UI:currentIssues(f,s,onFlight)
    local rows,index=issueIndex(self,s)
    if self.issueKey then
        local row=index[self.issueKey]
        local member=row and row.byId[self.issueMember or row.members[1].id]
        if not member or (self.issueIdentity and self.issueIdentity~=member.identity) then
            f:center(5,83,332,live(s) and 'ISSUE NO LONGER LISTED' or 'WAITING FOR FRESH CORE STATUS','yellow')
            f:button(86,131,170,18,'< ISSUES',localAction('issue_list'),true)
        elseif self.issueMember or #row.members==1 then
            self.issueIdentity=member.identity
            self:issueDetail(f,row,member)
        else
            f:text(8,51,row.title,row.tone,1,240)
            f:text(268,51,#row.members..' CHAMBERS','cyan')
            local activity=member.provider~=nil and not row.key:match('^boiler:')
            local missing=row.key=='silent'
            f:text(8,69,activity and 'ACTIVITY CHECK FAILED ON MULTIPLE CHAMBERS.' or
                missing and 'CORE LACKS FRESH CHAMBER REPORTS.' or 'THE SAME FAULT APPEARS ON MULTIPLE CHAMBERS.','white')
            f:text(8,88,'CHECK FIRST','cyan')
            f:text(8,101,missing and 'CHECK THE SHARED WIRED MODEM AND CABLE.' or
                activity and 'COMPARE EACH LINK AND TARGET ON THE LIFT PAGE.' or 'COMPARE THE CHAMBER REPORTS BELOW.','white')
            f:text(8,114,'SELECT A CHAMBER FOR LIVE READINGS AND DETAILS.','white')
            for i,item in ipairs(row.members) do
                f:button(6+(i-1)*84,137,78,21,item.id..(item.node and ' #'..item.node or '')..' >',
                    localAction('issue_member',{id=item.id,identity=item.identity}),true)
            end
        end
        return
    end
    local offset=self:settingsPager(f,#rows,3,onFlight and 162 or 175)
    for i=1,3 do
        local row=rows[offset+i]
        if row then
            local y=47+(i-1)*38
            local members=row.members
            if members then
                local first=members[1]
                local source=#members>1 and #members..' CHAMBERS' or first.id..(first.node and ' #'..first.node or '')
                f:rect(6,y,330,34,'gray',true)
                f:rect(7,y+1,3,32,row.tone)
                f:text(16,y+7,row.title,row.tone,1,296)
                local sub=first.reading or first.provider or 'VIEW REPORT'
                if #members>1 then
                    local ids={}
                    for _,m in ipairs(members) do ids[#ids+1]=m.id end
                    sub=table.concat(ids,' ')
                end
                f:text(16,y+20,sub,'white',1,292-#source*6)
                f:text(311-#source*6,y+20,source,'white')
                f:text(323,y+13,'>','cyan')
                f.regions[#f.regions+1]={x=6,y=y,w=330,h=34,action=localAction('issue_open',{key=row.key}),enabled=true}
            else f:text(6,y+6,row.title,row.tone,1,330) end
        end
    end
end
-- Summary: Render grouped Settings, paged values or owner credits with local navigation.
-- Reads the selected section and core entries, paints its bounded controls and records local page actions.
function UI:settings(f,s)
    local sub=self.settingsView or 'GENERAL';local title=sub=='GENERAL' and 'SETTINGS' or sub
    if sub=='SYSTEMS' then sub='GENERAL';self.settingsView=sub;title='SETTINGS' end
    if sub~='GENERAL' then f:center(0,29,342,title,'cyan') end
    if sub=='CREDITS' then self:credits(f,s);return end
    if sub~='GENERAL' then f:line(3,42,338,42) end
    if sub~='GENERAL' then
        local back=sub=='ISSUES' and self.issueKey and localAction('issue_up') or
            localAction('settings',{view=settingParents[sub] or 'GENERAL'})
        f:button(5,24,58,15,'< BACK',back,true)
    end
    local groups=settingsGroups[sub]
    if sub=='NAV AUTOPILOT' then self:autopilotSettings(f,s)
    elseif groups then
        local offset=self:settingsPager(f,#groups,8,sub=='GENERAL' and 153 or 175)
        for i=1,8 do
            local entry=groups[offset+i]
            if entry then
                local x=i%2==1 and 5 or 178
                local y=(sub=='GENERAL' and 28 or 50)+math.floor((i-1)/2)*29
                f:button(x,y,157,23,entry[1],localAction('settings',{view=entry[2]}),true)
            end
        end
    elseif sub=='ISSUES' then
        self:currentIssues(f,s,false)
    elseif sub=='DEBUG' then
        local d=s.debugMode or {}
        self:button(f,5,55,330,22,d.enabled and 'STOP DEBUG RECORDING' or 'START DEBUG RECORDING',{type='debug_mode',enabled=not d.enabled},s,not d.pending)
        f:text(5,92,'RUN '..tostring(d.runID or '--'),'white',1,330)
        f:text(5,108,'BYTES '..number(d.bytes,0)..' DROPPED '..number(d.dropped,0),'white',1,330)
        if d.reason then f:text(5,128,d.reason,'yellow',1,330) end
    elseif sub=='MAINTENANCE' then
        local m=s.maintenance or {}
        f:text(5,50,'COM Y '..number(m.altitude,1)..' '..(m.locked and 'LOCKED' or ''),'yellow')
        self:button(f,5,67,159,19,'PROBE RESET',{type='maintenance_probe_cycle',scope='ALL'},s)
        self:button(f,178,67,157,19,'HARDWARE RECHECK',{type='maintenance_recheck',scope='ALL'},s,not m.job)
        for i,scope in ipairs({'ALL','FL','FR','BL','BR'}) do
            self:button(f,5+(i-1)*67,100,63,20,scope,{type='maintenance_review',scope=scope},s,not m.job)
        end
        f:text(5,90,'RESTART LIFT COMPUTERS','cyan')
        f:text(5,139,m.status or 'SYSTEMS NORMAL',m.status and 'yellow' or 'green',1,330)
    elseif sub=='TUNING' then
        local t=s.tuning or {}
        if t.active then
            f:text(5,55,'TEST '..tostring(t.mode)..' '..tostring(t.phase),'yellow')
            f:text(5,80,'TARGET '..number(t.target,2)..' REMAINING '..number(t.remaining,1))
            f:text(5,102,'PEAK '..number(t.peakError,3)..' RMS '..number(t.rmsError,3))
            self:button(f,5,130,330,22,'STOP TEST',{type='tuning_stop'},s)
        else
            for i,d in ipairs({{'V/S +0.1','VS',1},{'V/S -0.1','VS',-1},{'ALTITUDE +1','ALT',1},{'ALTITUDE -1','ALT',-1}}) do
                self:button(f,i%2==1 and 5 or 178,i<=2 and 55 or 90,157,24,d[1],{type='tuning_review',mode=d[2],direction=d[3]},s,t.available)
            end
            if t.reason then f:text(5,132,t.reason,'yellow',1,330) end
            f:text(5,149,(t.result or {}).status or '--','white',1,330)
        end
    else
        local entries={}
        local keys=autopilotSettingGroups[sub]
        if keys then
            local byKey={}
            for _,entry in ipairs((s.settings or {}).entries or {}) do byKey[entry.key]=entry end
            for _,key in ipairs(keys) do entries[#entries+1]=byKey['nav_autopilot_'..key] end
        else
            for _,entry in ipairs((s.settings or {}).entries or {}) do if entry.group==(sub=='GENERAL LIMITS' and 'GENERAL' or sub) then entries[#entries+1]=entry end end
        end
        if sub=='DISPLAY' then
            local prefs=s.displaySettings or {}
            entries={{key='speed_trend_filter_alpha',label='Speed trend filter',value=prefs.speed_trend_filter_alpha or .3,min=.05,max=1,step=.05,localSetting=true},
                {key='speed_trend_deadband',label='Speed trend deadband',value=prefs.speed_trend_deadband or .025,min=0,max=1,step=.005,localSetting=true}}
        end
        if sub=='PROPULSION' then
            local t=(s.settings or {}).thrust or {}
            local powerOff=live(s) and (s.propulsionPower or {}).state=='OFF'
            if powerOff then
                f:rect(5,48,330,17,'red',true)
                f:center(5,53,330,'NO PROPULSION POWER','red')
            else
                self:button(f,5,48,330,17,t.enabled and 'DISABLE PROPULSION' or 'ENABLE PROPULSION',{type=t.enabled and 'propulsion_disable' or 'propulsion_enable'},s,t.enabled or t.enableAvailable)
            end
            f:button(5,69,159,17,'PID GAINS',localAction('settings',{view='PROP PID'}),true)
            f:button(178,69,157,17,'LIMITS',localAction('settings',{view='PROP LIMITS'}),true)
            if not powerOff and not t.enabled and not t.enableAvailable then
                f:text(5,158,'PROPULSION: '..tostring(t.enableReason or 'UNAVAILABLE'),'yellow',1,330)
            end
        end
        local top=sub=='PROPULSION' and 93 or 51
        local offset=self:settingsPager(f,#entries,math.min(6,math.floor((168-top)/19)))
        for i=1,self.settingsPageSize do
            settingRow(self,f,s,top+(i-1)*19,entries[offset+i])
        end
    end
    -- Keep eleven blank pixels between the paging controls and the status text,
    -- plus a clear gap above the persistent main navigation divider.
    if sub=='GENERAL' then local message,tone=issue(self,s);f:text(5,179,message,tone,1,330) end
end
-- Summary: Paint a single editor with a numeric or QWERTY key layout.
-- Reads editor type and buffer, paints numeric or letter keys and binds local Save and Cancel actions.
function UI:keyboard(f,s)
    local e=self.editor
    f:center(0,28,342,'EDIT '..e.label,'cyan')
    f:rect(5,44,332,25,'gray',true);f:text(14,53,e.buffer,'yellow',1,310)
    local name=e.key=='name'
    if name then
        for row,characters in ipairs({'1234567890','QWERTYUIOP','ASDFGHJKL','ZXCVBNM'}) do
            local left=row==3 and 22 or 6
            for i=1,#characters do
                local key=characters:sub(i,i)
                f:button(left+(i-1)*33,74+(row-1)*20,29,17,key,localAction('key',{key=key}),true)
            end
        end
        f:button(249,134,84,17,'DEL',localAction('key',{key='DEL'}),true)
        f:button(5,153,200,15,'SPACE',localAction('key',{key='SPACE'}),true)
        f:button(213,153,122,15,'CLEAR',localAction('key',{key='CLEAR'}),true)
    else
        for row,keys in ipairs({{'7','8','9','-'},{'4','5','6','.'},{'1','2','3','DEL'},{'0','CLEAR'}}) do
            for col,key in ipairs(keys) do f:button(5+(col-1)*85,79+(row-1)*23,76,19,key,localAction('key',{key=key}),true) end
        end
    end
    if self.actionNotice then f:text(5,169,self.actionNotice,'yellow',1,330) end
    f:button(5,176,159,15,'CANCEL',localAction('key',{key='CANCEL'}),true)
    f:button(178,176,157,15,'SAVE',localAction('key',{key='SAVE'}),live(s),true)
end
-- Summary: Resolve Systems menu availability from the fresh core snapshot.
-- Reads current systems and kill state to return the four dropdown actions with availability.
function UI:systemItems(s)
    local sys=s.systemsStartup or {};local restart=s.systemsRestart or {};local kill=s.emergencyLift or {}
    local powerOff=live(s) and (s.propulsionPower or {}).state=='OFF'
    local first={label='START SYSTEMS',action=localAction('preflight'),
        enabled=sys.available==true and not sys.active and not kill.latched and not powerOff}
    if sys.phase=='PAUSED' then
        first={label='RESUME SYSTEMS',action={type='resume_systems'},
            enabled=sys.pauseVerified==true and not kill.latched}
    elseif sys.phase=='PAUSING' then
        first={label='PAUSING SYSTEMS',action={type='pause_systems'},enabled=false}
    elseif sys.phase=='READY' and sys.pauseAvailable==true then
        first={label='PAUSE SYSTEMS',action={type='pause_systems'},enabled=not kill.latched}
    end
    return {first,
        {label='STOP SYSTEMS',action={type='systems_stop'},enabled=sys.active or sys.phase=='ABORTED' or (s.altitudeControl or {}).enabled},
        {label='RESTART SYSTEMS',action={type='restart_systems'},enabled=restart.available==true and not kill.latched},
        {label=kill.latched and 'DISARM KILL' or 'KILL LIFT',action=kill.latched and {type='disarm_lift_kill'} or localAction('kill_review'),
            enabled=not kill.pending and not kill.disarming and kill.phase~='KILLING' and kill.phase~='RECHECKING AFTER REBOOT',danger=not kill.latched}}
end
-- Summary: Overlay the centered Systems dropdown without passing touches beneath it.
function UI:menu(f,s)
    f.regions={};f:rect(180,22,160,95,'black');f:rect(180,22,160,95,'gray',true)
    for i,item in ipairs(self:systemItems(s)) do
        self:button(f,186,27+(i-1)*22,148,18,item.label,item.action,s,item.enabled,false,item.danger)
    end
end
-- Summary: Render the live leveling phase, measured gas and core's stability dwell.
-- Hide closes only this overlay. Cancel sends a gated request to the active run.
function UI:levelProgress(f,s)
    local t=s.trimControl or {}
    local phase,detail='READING CHAMBERS','WAITING FOR LIFT DATA'
    if not live(s) then
        phase='CORE STALE'
        detail='WAITING FOR FRESH TELEMETRY'
    elseif t.balanceTarget then
        phase='EQUALIZING CHAMBERS'
        detail='AVG TARGET  '..number(t.balanceTarget,0)..' M3 PER CHAMBER'
    elseif finite(t.levelSpreadBlocks) then
        if t.levelSpreadBlocks<=1 then
            phase='VERIFYING STABILITY'
            detail='STEADY  '..number(math.floor((t.stableSeconds or 0)*10)/10,1)..' / 2.0 S'
        else
            phase=t.levelBraking and 'BRAKING TILT' or 'ACTIVELY LEVELING'
            detail=t.recoveryY and 'RECOVERING TO Y '..number(t.recoveryY,1) or
                'ALTITUDE PID PAUSED   GOAL <= 1.0 B'
        end
    end
    f:text(14,57,'LEVELING VESSEL','cyan')
    local attitude='PITCH '..number(vessel(s,'pitch'),1,true)..'  ROLL '..number(vessel(s,'roll'),1,true)
    f:text(327-#attitude*6,57,attitude,'white')
    f:line(13,69,328,69,'gray')
    f:center(5,77,332,phase,'white')
    f:center(5,91,332,detail,'cyan')
    for i,q in ipairs(quads) do
        local x=14+(i-1)*80
        f:center(x,106,74,q..' GAS','gray')
        f:center(x,118,74,number(chamber(s,q).gasAmount,0),'white')
    end
    f:line(13,130,328,130,'gray')
    f:center(5,137,332,'CHAMBER SPREAD '..number(live(s) and t.levelSpreadBlocks,1)..' B','white')
    f:center(5,151,332,'PROPULSION PAUSED DURING PROCEDURE','yellow')
    self:button(f,15,167,147,18,'HIDE',localAction('close_review'),s,true)
    self:button(f,178,167,149,18,'CANCEL',{type='level_cancel'},s,t.forceLevel==true)
end

-- Summary: Overlay explicit confirmations and preserve token-bearing core reviews.
-- Reads local and token-bearing reviews, captures every hit region and paints the matching confirmation.
function UI:review(f,s,now)
    local review=self.reviewKind;local stop=s.systemsStopReview;local maintenance=(s.maintenance or {}).review;local tuning=(s.tuning or {}).review
    if stop or maintenance or tuning then
        self.reviewKind=nil
        review=nil
    end
    if self.killReview and now-self.killReview>UI.KILL_REVIEW_SECONDS then self.killReview=nil end
    if review=='preflight' and (s.systemsStartup or {}).active then
        self.reviewKind=nil
        review=nil
    end
    local leveling=(s.trimControl or {}).forceLevel
    if live(s) and not leveling and review=='level_progress' then
        self.reviewKind=nil
        review=nil
    elseif leveling and (review=='level' or (self.awaitLevel and now-self.awaitLevel<10 and not review)) then
        self.reviewKind='level_progress'
        review=self.reviewKind
        self.awaitLevel=nil
    end
    if not self.killReview and not review and not stop and not maintenance and not tuning then return false end
    f.regions={};f:rect(5,48,332,148,'black');f:rect(5,48,332,148,'gray',true)
    if review=='level_progress' and not self.killReview then
        self:levelProgress(f,s)
        return true
    end
    local title,lines,confirm,cancel,danger
    if review=='stall' and self.launchWatch and not self.killReview and not stop and not maintenance and not tuning then
        local watch=self.launchWatch
        local sys=s.systemsStartup or {}
        local pitch=(s.trimControl or {}).pitchHeightError
        f:center(5,58,332,'LAUNCH STALLED  '..watch.seconds..' S','yellow')
        f:center(5,75,332,watch.step,'white')
        f:center(5,91,332,'ALT '..number(vessel(s,'altitude'),1)..' / '..number(watch.target,1)..' B','white')
        f:center(5,106,332,'V/S '..number(vessel(s,'verticalSpeed'),2,true)..' B/S    PITCH ERROR '..number(pitch,2,true)..' B','white')
        f:center(5,121,332,'CHAMBERS '..watch.online..'/4 ONLINE    GAS '..number(watch.gas,0),'white')
        local hint=sys.reason or 'CHECK LIFT AND HULL CLEARANCE'
        local altitude=vessel(s,'altitude')
        if watch.online<4 then
            hint='CHECK OFFLINE LIFT CHAMBERS'
        elseif finite(altitude) and finite(watch.target) and altitude<watch.target-1 then
            hint='BELOW TARGET: CHECK HULL CLEARANCE'
        elseif finite(pitch) and math.abs(pitch)>1 then
            hint='CHECK FORE/AFT TRIM AND CLEARANCE'
        end
        f:center(5,139,332,tostring(hint):gsub('_',' '):sub(1,54),'yellow')
        self:button(f,96,163,150,18,'BACK',localAction('close_review'),s,true)
        return true
    end
    if review=='preflight' and not self.killReview and not stop and not maintenance and not tuning then
        local current=vessel(s,'altitude')
        local selected=(s.targets or {}).altitude
        local climb=finite(current) and finite(selected) and selected-current or nil
        local count=0
        for _,id in ipairs(quads) do
            if chamber(s,id).online then count=count+1 end
        end
        local power=live(s) and (s.propulsionPower or {}).state
        title='PRELAUNCH VERIFICATION'
        lines={
            {'CURRENT ALTITUDE      '..number(current,1)..' B','white'},
            {'SELECTED ALTITUDE     '..number(selected,1)..' B','yellow'},
            {'PLANNED CLIMB         '..number(climb,1,true)..' B','white'},
            {'PROPULSION POWER      '..(power=='ON' and 'READY' or power or '--'),power=='ON' and 'green' or 'yellow'},
            {'LIFT CHAMBERS         '..count..'/4 ONLINE',count==4 and 'green' or 'yellow'}
        }
        confirm={type='start_systems'}
        cancel=localAction('close_review')
    elseif self.killReview then
        title='CONFIRM EMERGENCY LIFT KILL';danger=true
        lines={{'All bulk steam vents switch OFF.','white'},{'Trim probes stay on; balloon data stays live.','white'},
            {'Main buoyancy is removed: the vessel will descend.','yellow'},{'Locks Systems until disarmed.','yellow'},
            {'Closes in '..math.max(0,math.ceil(UI.KILL_REVIEW_SECONDS-(now-self.killReview)))..'s without action.','gray'}}
        confirm={type='emergency_kill_lift'};cancel=localAction('close_review')
    elseif stop then
        title='WARNING: STOP SYSTEMS';danger=true
        lines={{'This action will stop all lift calculations.','white'},{'Steam vents will be reset, Amaryllis will descend.','yellow'}}
        confirm={type='systems_stop_confirm',token=stop.token};cancel={type='systems_stop_cancel',token=stop.token}
    elseif maintenance then
        title='CONFIRM LIFT RESTART';lines={{'SCOPE '..tostring(maintenance.scope),'white'}}
        confirm={type=(s.maintenance or {}).locked and not maintenance.override and 'maintenance_override' or 'maintenance_confirm',token=maintenance.token}
        cancel={type='maintenance_cancel',token=maintenance.token}
    elseif tuning then
        title='CONFIRM BOUNDED PID TEST';lines={{'MODE '..tostring(tuning.mode),'white'},{'DIRECTION '..tostring(tuning.direction),'white'}}
        confirm={type='tuning_confirm',token=tuning.token};cancel={type='tuning_cancel'}
    elseif review=='waypoint' then
        title='WAYPOINT NOT SAVED AS DESTINATION'
        lines={{tostring(((s.autopilot or {}).library or {}).reason or 'DESTINATION DISK UNAVAILABLE'),'yellow'},
            {'The new waypoint is added to this route only.','white'},
            {'It will not appear in saved destinations.','white'}}
        confirm={type='ap_route_new',routeOnly=true};cancel=localAction('close_review')
    else
        title='LEVEL VESSEL'
        lines={{'Propulsion pauses until done or cancelled.','yellow'},
            {'Above 40 blocks, equalize gas once.','white'},
            {'Level and brake. Above 20 blocks, seek Y 200.','white'},
            {'Stay stable within 1 block for 2 seconds.','white'},
            {'Selected propulsion commands will resume.','yellow'}}
        confirm={type='level_reset'};cancel=localAction('close_review')
    end
    f:center(5,58,332,title,danger and 'red' or 'cyan')
    for i,line in ipairs(lines) do f:center(8,78+(i-1)*15,326,line[1],line[2]) end
    self:button(f,15,163,147,18,'CANCEL',cancel,s,true)
    self:button(f,178,163,149,18,self.killReview and 'KILL LIFT' or confirm.type=='start_systems' and 'START' or 'CONFIRM',confirm,s,true,false,danger)
    return true
end
-- Summary: Compose one graphics frame and send changed pixels to the monitor.
-- Every draw replaces hit regions. Unsupported graphics produces a concise error.
function UI:draw(snapshot)
    local s=type(snapshot)=='table' and snapshot or {};self.page=s.page or self.page
    if not ({FLIGHT=true,NAV=true,SHIP=true,SETTINGS=true})[self.page] then self.page='FLIGHT' end
    if disassembled(s) then
        if self.page=='NAV' then self.page='FLIGHT' end
        -- Navigation editors (destination and waypoint names and drafts) close
        -- with the locked NAV page. Settings editors stay open: their saves
        -- (setting_update, display_setting) remain available while disassembled.
        local editing=self.editor and (self.editor.action or {}).type
        if editing~='setting_update' and editing~='display_setting' then self.editor=nil end
    end
    local now=os.clock()
    self:trackLaunch(s,now)
    local f=P.new();self:header(f,s)
    if self.page=='NAV' and (s.autopilot or {}).active then self.editor=nil end
    if self.editor then self:keyboard(f,s)
    elseif disassembled(s) and self.page=='FLIGHT' then
        f:builderMark()
        f:flower(147,76)
        f:center(5,143,332,'VESSEL DISASSEMBLED','white')
        f:center(5,164,332,'A.E.V. AMARYLLIS','purple',2)
    elseif self.page=='FLIGHT' and self.flightIssues then
        f:center(0,29,342,'CURRENT ISSUES','cyan')
        f:button(5,24,58,15,'< BACK',self.issueKey and localAction('issue_up') or localAction('flight_issues',{open=false}),true)
        f:line(3,42,338,42)
        self:currentIssues(f,s,true)
        self:status(f,s)
    elseif self.page=='FLIGHT' then self:flight(f,s,now)
    elseif self.page=='NAV' then self:navigation(f,s)
    elseif self.page=='SHIP' then self:ship(f,s,now)
    else self:settings(f,s) end
    self:footer(f,s)
    if self.systemsMenu then self:menu(f,s)
    elseif self.routeDetails and self.page=='NAV' then self:waypointDetails(f,s) end
    self:handoverStrip(f,s)
    self:review(f,s,now)
    -- Keep the global header and page tabs visible. A settings shortcut owns
    -- its hit area only while displayed, including over an open systems menu.
    if self.blockedHint and now-self.blockedHint.at<UI.UNAVAILABLE_NOTICE_SECONDS then
        f:rect(3,45,336,18,'black')
        local view=self.blockedHint.view
        local width=view and 242 or 336
        f:text(6,50,tostring(self.blockedHint.text):gsub('_',' '),'yellow',1,width-4)
        if view then
            f:button(247,46,90,16,view..' >',localAction('hint_link',{view=view}),true)
        end
    else
        self.blockedHint=nil
    end
    self.propellerAt=now
    local ok,result,why=pcall(f.flush,f,self)
    if not ok then self.previous=nil;return false,'GRAPHICS ERROR: '..tostring(result) end
    return result,why
end
-- Summary: Apply a local key and return only a validated editor commit action.
function UI:editorKey(key)
    local e=self.editor;if not e then return nil end
    if key=='CANCEL' then self.editor=nil;return nil end
    if key=='CLEAR' then e.buffer=''
    elseif key=='DEL' then e.buffer=e.buffer:sub(1,-2)
    elseif key=='SAVE' then
        local value=e.key=='name' and e.buffer or tonumber(e.buffer)
        if e.key~='name' and not finite(value) then self.actionNotice='ENTER A VALID NUMBER';return nil end
        if e.entry and (value<e.entry.min or value>e.entry.max) then self.actionNotice='VALUE OUT OF RANGE';return nil end
        if e.key=='name' and (#value>40 or value:find('[%c]')) then self.actionNotice='INVALID NAME';return nil end
        local action=copy(e.action);action.value=value;self.editor=nil;self.actionNotice=nil
        return action
    elseif e.key=='name' then
        if key=='SPACE' then key=' ' end
        if #key==1 and not key:find('[%c]') and #e.buffer<40 then e.buffer=e.buffer..key end
    elseif #e.buffer<20 and key:match('^[0-9%.%-]$') then e.buffer=e.buffer..key end
    return nil
end
-- Summary: Resolve a local touch selection or a fresh, still-permitted core action.
-- Reads a touch action and current core snapshot, updates local navigation or returns a gated request.
function UI:activate(a,s)
    local kind=a.localAction
    if kind=='page' then
        if a.page=='NAV' and disassembled(s) then return nil end
        -- Leaving a page drops its open edit and any waypoint MOVE preview.
        self.editor=nil;self.systemsMenu=nil;self.reviewKind=nil;self.killReview=nil;self.actionNotice=nil;self.moving=nil
        self.unavailableNotice=nil;self.routeDetails=nil;self.flightIssues=nil;self.issueKey=nil
        return {type='page',page=a.page}
    elseif kind=='flight_controller' then self.flightController=a.view
    elseif kind=='flight_issues' then
        self.flightIssues=a.open
        self.settingsOffset=0
        self.issueKey=nil
    elseif kind=='issue_open' then
        self.issueKey=a.key
        self.issueIdentity=nil
        self.issueMember=nil
        self.issueRaw=nil
    elseif kind=='issue_member' then
        self.issueMember=a.id
        self.issueIdentity=a.identity
        self.issueRaw=nil
    elseif kind=='issue_raw' then self.issueRaw=a.index
    elseif kind=='issue_up' then
        self.issueIdentity=nil
        if self.issueMember then self.issueMember=nil else self.issueKey=nil end
        self.issueRaw=nil
    elseif kind=='issue_list' then self.issueKey=nil
    elseif kind=='systems' then self.systemsMenu=not self.systemsMenu
    elseif kind=='ap_view' then
        -- Opening the ROUTE page starts with no selection, scrolled to the current waypoint.
        self.apView=a.view;self.routeSelected=nil;self.routeOffset=nil;self.routeDetails=nil
    elseif kind=='ap_data_page' then self.apDataPage=a.page
    elseif kind=='route_select' then self.routeSelected=a.index
    elseif kind=='route_details' then self.routeDetails=a.index
    elseif kind=='route_scroll' then self.routeOffset=(self.routeOffset or 0)+a.delta
    elseif kind=='ship' then
        if not disassembled(s) or a.view=='LIFT' then self.shipView=a.view end
    elseif kind=='nav_section' then self.navSection=a.view;self.listOffset=0;self.moving=nil
    elseif kind=='nav_mode' then self.navMode=a.mode;self.listOffset=0;self.addFromSaved=nil;self.moving=nil
    elseif kind=='move_start' then
        local playlist=(s.autopilot or {}).playlist or {};local index=self.selectedWaypoint
        if playlist[index] and #playlist>1 then self.moving={from=index,to=index,count=#playlist,name=playlist[index].name} end
    elseif kind=='move_step' then
        local m=self.moving
        if m then m.to=math.max(1,math.min(m.count,m.to+a.delta)) end
    elseif kind=='move_end' then self.moving=nil
    elseif kind=='settings' then self.issueKey=nil;self.settingsView=a.view;self.settingsOffset=0;self.creditsOffset=0
    elseif kind=='credits_scroll' then self:scrollCredits(a.delta)
    elseif kind=='settings_page' then
        local size=self.settingsPageSize or 6
        local last=math.max(0,math.ceil(a.count/size)-1)*size
        self.settingsOffset=math.max(0,math.min(last,(self.settingsOffset or 0)+(a.delta or 1)*size))
    elseif kind=='highlight' then if a.route then self.selectedWaypoint=a.index else self.selectedDestination=a.index end
    elseif kind=='list_page' then self.listOffset=math.max(0,math.min(math.max(0,(a.count or 64)-3),(self.listOffset or 0)+a.delta))
    elseif kind=='pick' then self.addFromSaved=true;self.listOffset=0
    elseif kind=='end_pick' then self.addFromSaved=nil;self.listOffset=0
    elseif kind=='edit' then self:openEditor(a.key,a.label,a.value,a.commit)
    elseif kind=='edit_selected' then
        local ap=s.autopilot or {};local entry=(a.route and ap.playlist or (ap.library or {}).entries or {})[a.route and self.selectedWaypoint or self.selectedDestination]
        if entry then self:openEditor('name','NAME',entry.name,{type=a.route and 'ap_route_edit' or 'destination_edit',index=a.route and self.selectedWaypoint or self.selectedDestination,key='name'}) end
    elseif kind=='setting_edit' then
        self:openEditor(a.entry.key,a.entry.label,a.entry.value,{type=a.entry.localSetting and 'display_setting' or 'setting_update',key=a.entry.key})
        self.editor.entry=copy(a.entry)
    elseif kind=='key' then return self:editorKey(a.key)
    elseif kind=='kill_review' then if allowed(s,{type='emergency_kill_lift'}) then self.killReview=os.clock();self.systemsMenu=nil end
    elseif kind=='hint_link' then
        self:activate(localAction('settings',{view=a.view}),s)
        return self:activate(localAction('page',{page='SETTINGS'}),s)
    elseif kind=='stall_details' then
        if self.launchWatch and self.launchWatch.stalled then self.reviewKind='stall' end
    elseif kind=='preflight' then
        self.systemsMenu=nil
        if allowed(s,{type='start_systems'}) then self.reviewKind='preflight' end
    elseif kind=='level_details' then
        if (s.trimControl or {}).forceLevel then self.reviewKind='level_progress' end
    elseif kind=='level_review' then self.reviewKind='level';self.systemsMenu=nil
    elseif kind=='waypoint_review' then if allowed(s,{type='ap_route_new'}) then self.reviewKind='waypoint';self.systemsMenu=nil end
    elseif kind=='close_review' then self.reviewKind=nil;self.killReview=nil
    elseif not kind then
        if not allowed(s,a) then self.actionNotice='ACTION UNAVAILABLE';return nil end
        self.systemsMenu=nil;self.killReview=nil;self.reviewKind=nil
        if a.type=='level_reset' then self.awaitLevel=os.clock() end
        if a.type=='ap_route_add' then self.addFromSaved=nil;self.listOffset=0 end
        -- Select the new waypoint once the core's updated route arrives.
        if a.type=='ap_route_new' then self.newWaypoint={index=#((s.autopilot or {}).playlist or {})+1,at=os.clock()} end
        if a.type=='ap_route_move' then self.selectedWaypoint=a.to or a.index+a.direction;self.moving=nil end
        self.actionNotice=nil
        return copy(a)
    end
end
-- Summary: Explain a disabled hit without submitting its action. Prefer a
-- specific core refusal over a local mode, selection or pagination constraint.
local function disabledReason(r,s)
    local a=r.action or {}
    local key=a.localAction or a.type or ''
    local sys=s.systemsStartup or {}
    local ap=s.autopilot or {}
    if key=='preflight' then
        local _,why=allowed(s,{type='start_systems'})
        return why or 'START REQUIREMENTS CHANGED'
    end
    if r.reason then return r.reason end
    if not live(s) then return 'CORE STALE' end
    if key:find('maintenance_',1,true) then return 'MAINTENANCE ALREADY IN PROGRESS' end
    if key:find('trim_',1,true) then return (s.trimControl or {}).manualTrimReason or 'TRIM LOCKED OR AT LIMIT' end
    if key:find('destination_',1,true) and not (ap.library or {}).writable then
        return (ap.library or {}).reason or 'DESTINATION DISK NOT WRITABLE'
    end
    if key=='cockpit_mode' then
        if ap.active then return 'DISENGAGE AP FIRST' end
        if (s.anchorControl or {}).active then return 'RELEASE ANCHOR FIRST' end
        return (s.cockpitControl or {}).reason or 'COCKPIT CONTROL LOCKED'
    end
    local reasons={
        systems_stop='SYSTEMS ALREADY STOPPED',
        restart_systems=(s.systemsRestart or {}).reason or 'RESTART UNAVAILABLE',
        resume_systems=sys.reason or 'WAITING FOR PAUSE VERIFICATION',
        pause_systems=sys.reason or 'PAUSE ALREADY IN PROGRESS',
        propulsion_enable=(s.thrust or {}).enableReason or 'PROPULSION NOT READY',
        anchor_engage=(s.anchorControl or {}).reason or 'ANCHOR NOT READY',
        tuning_review=(s.tuning or {}).reason or 'TUNING LOCKED',
        debug_mode='WAITING FOR RECORDER',
        credits_scroll='END OF CREDITS',
        ap_continue='NO WAITING LEG WITH A NEXT WAYPOINT',
        ap_direct='SELECT AN ELIGIBLE WAYPOINT',
        move_start='MOVE REQUIRES TWO WAYPOINTS',
        edit='FINISH WAYPOINT SELECTION OR MOVE FIRST',
        setting_edit='SETTING VALUE UNAVAILABLE',
        setting_update='SETTING VALUE UNAVAILABLE',
        kill_review='LIFT KILL ALREADY IN PROGRESS',
        disarm_lift_kill='WAIT FOR LIFT KILL VERIFICATION',
        level_reset='WAIT FOR SYSTEMS READY',
        page='VESSEL DISASSEMBLED'
    }
    if reasons[key] then return reasons[key] end
    if a.delta or key=='ap_data_page' then return 'END OF LIST' end
    if key:find('ap_',1,true) or key:find('destination_',1,true) or key:find('edit_selected',1,true) then
        return 'SELECT A DESTINATION OR WAYPOINT FIRST'
    end
    return 'CONTROL LOCKED IN CURRENT MODE'
end
-- Summary: Map zero-based CC Graphics touches through the current drawing geometry.
-- Reject touches after resize until a fresh frame has supplied matching hit regions.
function UI:touch(x,y,s)
    if not finite(x) or not finite(y) or not self.geometry then return nil end
    if self.killReview and os.clock()-self.killReview>UI.KILL_REVIEW_SECONDS then self.killReview=nil;self.regions={};return nil end
    local w,h=self.monitor.getSize(1);local g=self.geometry
    if w~=g.w or h~=g.h then self.regions={};return nil end
    local px,py=(x-g.x)/g.scale,(y-g.y)/g.scale
    for i=#self.regions,1,-1 do
        local r=self.regions[i]
        if px>=r.x and px<r.x+r.w and py>=r.y and py<r.y+r.h then
            if not r.enabled then
                if not r.unavailable then
                    local why=disabledReason(r,s or {})
                    local view
                    if why=='NO PROPULSION POWER' or (r.action or {}).type=='propulsion_enable' then
                        view='PROPULSION'
                    elseif why=='FLEET NOT READY' or why=='DISASSEMBLED' then
                        view='ISSUES'
                    end
                    self.blockedHint={text=why,at=os.clock(),view=view}
                end
                -- ENGAGE AP / START ROUTE / GO TO show their reason on the button (UI:engageButton);
                -- a forced-stop AT WP shows it in place of the ROUTE page title (UI:routeView).
                if r.unavailable then self.unavailableNotice={label=r.unavailable.label,text=r.unavailable.text,at=os.clock()} end
                return nil
            end
            self.blockedHint=nil
            -- A region's notice (a forced-stop AT WP's reason) shows as the touch is taken.
            if r.notice then self.unavailableNotice={label=r.notice.label,text=r.notice.text,at=os.clock()} end
            local action=self:activate(r.action,s or {})
            if action and not action.localAction and action.type~='page' and action.type~='display_setting' and not allowed(s or {},action) then return nil end
            return action
        end
    end
    if self.systemsMenu then self.systemsMenu=nil end
    if self.routeDetails then self.routeDetails=nil end
    return nil
end
-- Summary: Route physical keyboard input to the same editor and modal state.
function UI:input(event,value)
    if event=='key' and keys and value==keys.escape then
        self.editor=nil;self.systemsMenu=nil;self.reviewKind=nil;self.killReview=nil;self.routeDetails=nil;return nil
    end
    if self.systemsMenu or self.routeDetails or self.killReview or self.reviewKind then return nil end
    if not self.editor then return nil end
    if event=='char' then return self:editorKey(value) end
    if event=='key' and keys then
        if value==keys.backspace then return self:editorKey('DEL') end
        if value==keys.enter or value==keys.numPadEnter then return self:editorKey('SAVE') end
    end
end
-- Summary: Restore the monitor to text mode on service termination or rebind.
function UI:close()
    if self.monitor.setGraphicsMode then pcall(self.monitor.setGraphicsMode,0) end
    self.previous=nil;self.regions={};self.graphicsActive=false
end
UI.Pixel=P
return UI
