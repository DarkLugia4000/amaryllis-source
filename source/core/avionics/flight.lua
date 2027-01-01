local Mathx = require("avionics.mathx")
local Registry = require("avionics.config_registry")
-- Section: Altitude authority | Startup, retained lift, PID demand and operator lifecycle.
-- Vessel association adoption v1
-- Navigator information startup revision v1
-- Recoverable vessel telemetry v1
-- Recoverable lift handshake v1
-- Altitude authority lives on core. CoM Y -> requested vertical speed ->
-- fractional gas-feed correction. Composition is a measured prerequisite and
-- baseline record, not an invented steam/hot-air lift coefficient. Capture a
-- quiet hover to learn current equilibrium feed, then regulate its change.
-- Bulk vents carry altitude demand; the burner carries small section trim.
local PID=require("avionics.pid")
local Controls=require("avionics.controls")
local Thrust=require("avionics.thrust")
local TelemetryRecovery=require("avionics.telemetry_recovery")
local Anchor=require("avionics.anchor")
local Autopilot=require("avionics.autopilot")
local Settings=require("avionics.flight.settings")
local Learning=require("avionics.flight.learning")
local LiftModel=require("avionics.flight.lift_model")
local Dynamics=require("avionics.flight.lift_dynamics")
local steamCount=LiftModel.steamCount
local FlightSnapshot=require("avionics.flight.snapshot")
local Leveling=require("avionics.flight.leveling")
local Maintenance=require("avionics.flight.maintenance")
local Emergency=require("avionics.flight.emergency")
local Vertical=require("avionics.flight.vertical_control")
local Systems=require("avionics.flight.systems")
local Tuning=require("avionics.flight.tuning")
local Flight={}
-- Settings groups edited from the navigator's COCKPIT INPUTS menu.
Flight.COCKPIT_INPUT_GROUPS={["SEL HEADING"]=true,["SEL THROTTLE"]=true,["INPUT ALTITUDE"]=true,["STRAFE SETTINGS"]=true}
local QUADS={"FL","FR","BL","BR"}
local EMERGENCY_LIFT_KILL_DISCOVERY_SECONDS=30
local MANUAL_TRIM_MIN=Leveling.manualMinimum
local MANUAL_TRIM_MAX=Leveling.manualMaximum
local MANUAL_TRIM_STEPS={0.1,0.5}
local finite = Mathx.finite
local clamp = Mathx.clamp
local function boundedBindingFingerprint(value)
    return type(value)=="string" and #value>0 and #value<=1024 and not value:find("[%c]")
end
local function logText(value,limit)
    return tostring(value or ""):gsub("[%c]"," "):sub(1,limit or 160)
end
-- Section: Flight lifecycle | Operator actions, runtime gates and cached presentation.
-- Summary: Write a bounded event to the core log with its operation scope.
local function emitCoreLog(message,key)
    local logger=type(os)=="table" and os.__amaryllisLog or nil
    if type(logger)=="function" then
        local ok,recorded=pcall(logger,message,key)
        if ok and recorded==true then return true end
    end
    print(message)
    return false
end
local function issueScope(component,operation)
    return component..":"..operation
end
-- Summary: Record the active issue for a flight-operation scope.
local function logOperationIssue(self,component,operation,reason,details)
    reason=logText(reason,160)
    if reason=="" then return false end
    self.coreLogIssues=self.coreLogIssues or {}
    local scope=issueScope(component,operation)
    if self.coreLogIssues[scope]==reason then return false end
    self.coreLogIssues[scope]=reason
    self.coreLogHistory=self.coreLogHistory or {}
    self.coreLogHistory[scope]=true
    local message="Core "..component.." "..operation..": "..reason
    if details then message=message.." ("..logText(details,160)..")" end
    message=logText(message,240)
    local key=logText("core."..component.."."..operation..":"..reason,240)
    return emitCoreLog(message,key)
end
-- Summary: Clear the recovered operation issue and record its recovery message.
local function clearOperationIssue(self,component,operation,message)
    local scope=issueScope(component,operation)
    local active=self.coreLogIssues and self.coreLogIssues[scope]
    local seen=self.coreLogHistory and self.coreLogHistory[scope]
    if not active and not seen then return false end
    if self.coreLogIssues then self.coreLogIssues[scope]=nil end
    if self.coreLogHistory then self.coreLogHistory[scope]=nil end
    return emitCoreLog(logText(message or ("Core "..component.." "..operation.." recovered"),240),
        "core."..component.."."..operation..":recovered")
end
-- Section: Recovery | Physical target reconciliation and retained-run resumption.
-- Summary: Record a change in the current systems telemetry-recovery state.
local function logSystemsTelemetryRecovery(self,reason,recovered)
    local scope=issueScope("flight","systems telemetry recovery")
    self.coreLogIssues=self.coreLogIssues or {}
    if recovered then
        local wasActive=self.coreLogIssues[scope]~=nil
        self.coreLogIssues[scope]=nil
        if wasActive then
            return emitCoreLog("Core flight systems telemetry recovered; existing operation resumed",
                "core.flight.systems.telemetry_recovery")
        end
        return false
    end
    reason=logText(reason or "LIFT TELEMETRY UNAVAILABLE",160)
    if reason=="" or self.coreLogIssues[scope]==reason then return false end
    self.coreLogIssues[scope]=reason
    return emitCoreLog("Core flight systems telemetry recovery: "..reason..
        "; retaining last applied outputs and retrying",
        "core.flight.systems.telemetry_recovery")
end
local function diagnosticNumber(value)
    return finite(value) and string.format("%.6g",value) or nil
end
-- Section: Systems control | Startup, measured dynamics and bounded provider demand.
-- Summary: Format the retained abort measurements and guard details for diagnostics.
local function systemsAbortText(details)
    if type(details)~="table" then return nil end
    local parts={}
    for _,field in ipairs({{"target","target Y"},{"actualWorldY","actual world Y"},
        {"verticalSpeed","vertical speed"},{"verticalSpeedLimit","vertical speed limit"},
        {"elapsedSeconds","runtime gap seconds"},
        {"sampleGapLimitSeconds","runtime gap limit seconds"},
        {"pendingAckSeconds","pending ACK wait seconds"},{"lastUpdateAt","last update"},
        {"lastControlAt","last control sample"},{"lastPidAt","last PID sample"},
        {"lastTargetCommandAt","last target command"},
        {"boilerWaitedSeconds","boiler wait seconds"}}) do
        local value=diagnosticNumber(details[field[1]])
        if value then parts[#parts+1]=field[2].."="..value end
    end
    if type(details.phase)=="string" then parts[#parts+1]="phase="..logText(details.phase,32) end
    if type(details.boiler)=="string" then parts[#parts+1]="boiler="..logText(details.boiler,64) end
    return #parts>0 and table.concat(parts,"; ") or nil
end
-- Section: Emergency lift | Latched operator shutdown and verified disarm.
-- Summary: Collect chamber verification details for an incomplete emergency shutdown.
local airPressure=LiftModel.airPressure
local configuredProviderStrength=LiftModel.providerStrength
-- Section: Flight lifecycle | Operator actions, runtime gates and cached presentation.
-- Summary: Return the live systems run for synchronous status and message routing.
function Flight:activeSystemsRun()
    return self.systems.run
end

-- Summary: Construct altitude-control state, PID loops and runtime operation records from configuration.
function Flight.new(config)
    local c=config.altitude_control
    Registry.normalizeFlightConfig(config)
    local self=setmetatable({config=c,learning=Learning.new(),leveling=Leveling.new(c),enabled=false,reason="NOT ENGAGED",lastRequestSeq=0,
        controls=config.cockpit and Controls.new(config),
        vertical=Vertical.new(c)}, {__index=Flight})
    self.systems=Systems.new({
        suspend=function(run,now,reason) TelemetryRecovery.suspend(self,run,now,reason) end,
        trimLimited=function()
            local status=self.leveling.trimStatus
            return status and status.authorityLimited
        end,
    })
    self.emergency=Emergency.new({
        publish=function(job,details)
            self.reason=job.reason
            self.systemsSnapshot=Emergency.systemsSnapshot(job)
            if job.phase=="KILL INCOMPLETE" then
                logOperationIssue(self,"flight","emergency lift kill",job.reason..(details and "; "..details or ""))
            elseif job.phase=="KILL CONFIRMED" then
                clearOperationIssue(self,"flight","emergency lift kill",
                    "Core emergency lift kill recovered: BULK OFF / PROBE ON verified")
            end
        end,
    })
    if self.controls then
        self.controls.disconnectLaunch=function()
            local run=self.systems.run
            if not run or run.phase=="READY" then return false end
            -- Consume the click even on the pad. Never queue a later airborne release.
            if run.phase=="MAIN_LIFT" and run.launchAirborne and not run.telemetryRecovery and not self.initialAcquisitionEnded then
                run.disconnectRequested=true
            end
            return true
        end
    end
    self.maintenance=Maintenance.new({
        assemblyGate=Flight.assemblyGate,
        liftOperation=function() return self.systems.run or self.tuning.run end,
        altitudeEnabled=function() return self.enabled end,
        nextReview=function()
            self.reviewSeq=(self.reviewSeq or 0)+1
            return self.reviewSeq
        end,
        stop=function(reason) self:stop(reason) end,
        logIssue=function(reason) logOperationIssue(self,"flight","maintenance",reason) end,
        clearIssue=function(message)
            if message then
                clearOperationIssue(self,"flight","maintenance",message)
            else
                self.coreLogIssues=self.coreLogIssues or {}
                self.coreLogIssues[issueScope("flight","maintenance")]=nil
            end
        end,
    })
    self.tuning=Tuning.new(c,self.vertical,{
        busy=function() return self.enabled or self.maintenance.job or self.systems.run end,
        check=function(io,now) return self:check(io,now,true) end,
        fit=function(io,maps,now,target) return self:balancedTargetsFit(io,maps,now,target) end,
        clearMaintenanceReview=function() self.maintenance.review=nil end,
        persist=function(report)
            if not self.storage then return false,"RECORD STORAGE UNAVAILABLE" end
            return self.storage.writeJson("/avionics/data/tuning-last.json",report,self.settingsDependencies)
        end,
        finished=function(status,restored)
            self.reason="ALTITUDE TUNING NOT COMMISSIONED"
            local line=logText("PID tuning: "..status.."; baseline restored="..tostring(restored),240)
            if status:sub(1,9)=="ABORTED:" then
             emitCoreLog(line,logText("core.flight.tuning:"..status,240))
             self.coreLogIssues=self.coreLogIssues or {}
             self.coreLogIssues[issueScope("flight","tuning")]=status
            elseif not clearOperationIssue(self,"flight","tuning",line) then
             emitCoreLog(line,logText("core.flight.tuning:"..status,240))
            end
        end,
        clearIssue=function()
            self.coreLogIssues=self.coreLogIssues or {}
            self.coreLogIssues[issueScope("flight","tuning")]=nil
        end,
    })
    return self
end
-- Section: Emergency lift | Latched operator shutdown and verified disarm.
-- Summary: Load the persisted Kill Lift latch and prepare its verification state.
function Flight:configureEmergencyLock(storage,dependencies,path)
    self.emergency:configureEmergencyLock(storage,dependencies,path)
end
-- Level memory: the steam differential that held the ship level last time
-- is saved and used as the starting split for the next launch, so a fixed
-- weight imbalance does not have to be rediscovered by pitching first.
-- Section: Leveling | Chamber-height feedback and retained trim allocation.
-- Summary: Load persisted leveling calibration.
function Flight:configureLevelMemory(storage,dependencies,path)
    self.learning:configureLevelMemory(storage,dependencies,path or "/avionics/data/steam-level-bias.json")
end
-- Summary: Load persisted hover calibration.
function Flight:configureHoverMemory(storage,dependencies,path)
    self.learning:configureHoverMemory(storage,dependencies,path)
end

-- Summary: Resolve the learned offset for the exact or nearest altitude band.
function Flight:learnedHoverOffset(altitude)
    return self.learning:learnedHoverOffset(altitude)
end
-- Summary: Apply the learned hover offset to the altitude-control baseline.
function Flight:seedHoverOffset(altitude)
    local offset=self:learnedHoverOffset(altitude)
    local g=self.vertical.inner and self.vertical.inner.g
    if not offset or not g or not finite(g.ki) or g.ki<=0 then return end
    local limit=finite(g.integral_limit) and g.integral_limit or 0
    self.vertical.inner.i=clamp(offset/g.ki,-limit,limit)
    self.vertical.hoverOffsetSeeded=offset
end
-- The propulsion state is saved in config.json (thrust.enabled) and survives core reboots, START
-- SYSTEMS and RESTART SYSTEMS. A confirmed STOP SYSTEMS saves it as disabled. When it is disabled,
-- READY enables it automatically after 10 s of steady altitude hold, retrying every 2 s while
-- propulsion refuses.
-- Summary: Cancel guidance and save propulsion as disabled after a systems stop or power loss.
function Flight:disablePropulsionForStop(io,now,powerReason)
    local thrust=io.thrust
    if not thrust or type(thrust.setEnabled)~="function" then return end
    if not (thrust.config and thrust.config.thrust and thrust.config.thrust.enabled==true) then return end
    local reason=powerReason or "SYSTEMS STOPPED"
    local ap,anchor=io.autopilot,io.positionAnchor
    if ap and (not powerReason or ap.active or ap.handover) then ap:cancel(io,self.controls,reason,false) end
    if anchor and (not powerReason or anchor.active) then anchor:cancel(self.controls,reason) end
    local accepted,saveReason=thrust:setEnabled(io,now,self.controls,false,self.storage,self.settingsDependencies,
        powerReason or "PROPULSION OFF: SYSTEMS STOPPED")
    if not accepted then
        logOperationIssue(self,"flight",powerReason and "propulsion power loss" or "propulsion disable at stop",saveReason)
    end
end
-- Summary: Enable propulsion once per start sequence after the altitude hold has stayed settled.
function Flight:autoEnablePropulsion(io,s,now)
    if s.propulsionAutoDone or not io.thrust or type(io.thrust.setEnabled)~="function" then return end
    local thrustConfig=io.thrust.config and io.thrust.config.thrust or {}
    if thrustConfig.enabled==true then s.propulsionAutoDone=true;return end
    local v=io.vessel or {}
    local settled=s.phase=="READY" and finite(v.altitude) and finite(v.verticalSpeed) and finite(s.target) and
        math.abs(v.verticalSpeed)<=0.1 and math.abs(s.target-v.altitude)<=1.5
    if not settled then s.propulsionSettledSince=nil;return end
    s.propulsionSettledSince=s.propulsionSettledSince or now
    if now-s.propulsionSettledSince<10 then return end
    if s.propulsionAutoTriedAt and now-s.propulsionAutoTriedAt<2 then return end
    s.propulsionAutoTriedAt=now
    io.systemsReady=true
    local accepted,reason=io.thrust:setEnabled(io,now,self.controls,true,self.storage,self.settingsDependencies)
    if accepted then
        s.propulsionAutoDone=true
        emitCoreLog("Propulsion enabled automatically after the altitude hold settled","core.flight")
    else
        s.propulsionAutoReason=reason
    end
end
-- Summary: Pass measured hover conditions and speed PID state to persistent learning.
function Flight:rememberHoverOffset(v,s,actualRatio,now)
    self.learning:rememberHoverOffset(v,s.phase,s.target,s.lastDesiredRatio,actualRatio,now,self.vertical.inner)
end

-- Summary: Seed applied leveling trim from the retained bias.
function Flight:seedLevelBias()
    local bias=self.learning.levelBiasSaved or (not self.learning.levelWriteFailed and self.learning.levelBias)
    if type(bias)~="table" then return end
    self.leveling.coarseSteamTrim={roll=bias.roll,pitch=bias.pitch}
    self.leveling.coarseSteamTrimIntegral={roll=bias.roll,pitch=bias.pitch}
    self.leveling.steamBiasApplied={roll=bias.roll,pitch=bias.pitch}
end
-- Summary: Give leveling priority over altitude tracking until chamber spread is within one block.
function Flight:resetLeveling(io,now)
    local s=self.systems.run
    if not s or s.phase~="READY" then return false,"LEVEL VESSEL NEEDS START SYSTEMS READY" end
    if s.telemetryRecovery then return false,"WAIT FOR LIFT TELEMETRY RECOVERY" end
    if not s.airborne or self.systemsPauseJob then return false,"LEVELING NEEDS AIRBORNE CONTROL" end
    if s.forceLevel then return false,"LEVELING ALREADY ACTIVE" end
    s.forceLevel=true
    s.checkBalance=true
    self.learning.hoverSettledSince=nil
    -- Let the applied bias follow the zero target at the normal slew rate.
    self.leveling.coarseSteamTrimIntegral={roll=0,pitch=0}
    self.leveling.coarseSteamTrimEngaged={roll=false,pitch=false}
    if self.leveling.rollTrim then self.leveling.rollTrim:reset() end
    if self.leveling.pitchTrim then self.leveling.pitchTrim:reset() end
    self.leveling.levelRates=nil;self.leveling.levelTiltSince=nil
    self.leveling.steamBiasDwell=nil
    self.learning.levelWindow=nil
    local reason="FORCE LEVEL ACTIVE"
    emitCoreLog(reason,"core.flight.leveling")
    return true,reason
end
-- Section: Leveling | Chamber-height feedback and retained trim allocation.
local LEVEL_LEARNING_MAX_RATE=0.1 -- Chamber-height difference blocks per second.

-- Summary: Offer a live trim sample only during a fresh, stable, level altitude hold.
function Flight:rememberLevelBias(now,run,vessel)
    local trim=self.leveling.trimStatus
    local rates=self.leveling.levelRates
    local steady=run.phase=="READY" and run.airborne and not run.telemetryRecovery and
        trim and trim.levelIndicated and not trim.authorityLimited and not trim.coarseSteamTrimReason and
        rates and rates.at==now and finite(rates.roll) and finite(rates.pitch) and
        math.abs(rates.roll)<=LEVEL_LEARNING_MAX_RATE and math.abs(rates.pitch)<=LEVEL_LEARNING_MAX_RATE and
        finite(run.target) and finite(vessel.altitude) and finite(vessel.verticalSpeed) and
        math.abs(vessel.altitude-run.target)<=1.5 and math.abs(vessel.verticalSpeed)<=0.05
    self.learning:observeLevelBias(self.leveling.steamBiasApplied,steady,now)
end
-- Section: Emergency lift | Latched operator shutdown and verified disarm.
-- Summary: Write the accepted Kill Lift latch to its persistent record.
function Flight:persistEmergencyLock(latched)
    return self.emergency:persistEmergencyLock(latched)
end

-- Summary: Reset the leveling loops while optionally retaining the applied coarse trim.
function Flight:resetTrim(preserveCoarse)
    self.leveling:resetTrim(preserveCoarse)
    self.learning.levelWindow=nil
end

-- Summary: Verify that chamber sample timestamps are suitable for trim.
function Flight:coarseTrimSamplesAligned(io,now)
    return self.leveling:coarseTrimSamplesAligned(io,now)
end

-- Summary: Advance leveling from the latest chamber heights and current run state.
function Flight:updateTrim(io,baseline,dt,slewDt,now)
    return self.leveling:updateTrim(io,baseline,dt,slewDt,now,self.systems.run)
end

-- Summary: Apply the current coarse leveling differential to the provider target map.
function Flight:applyCoarseSteamTrim(io,base,model,now)
    return self.leveling:applyCoarseSteamTrim(io,base,model,now,self.systems.run~=nil)
end

Flight.PID_LABELS=Settings.PID_LABELS
Flight._settingsFields=Settings.fields
local function clone(t)
 if type(t)~="table" then return t end
 local out={};for k,v in pairs(t) do out[k]=clone(v) end;return out
end
-- Section: Flight lifecycle | Operator actions, runtime gates and cached presentation.
-- Summary: Validate a settings edit, save its configured value and update the affected live controller.
function Flight:setting(io,action,now)
 local holding=self.systems.run and self.systems.run.phase=="READY"
 if (self.enabled and not holding) or self.tuning.run or
  (self.systems.run and not holding) or self.maintenance.job then return false,"DISENGAGE / FINISH LIFT OPERATION FIRST" end
 if holding then
  if self.systems.run.telemetryRecovery then return false,"WAIT FOR LIFT TELEMETRY RECOVERY" end
  local available,reason=self:systemsGuard(io,now,self.systems.run)
  if not available then return false,reason end
 end
 local definition=Settings.definition(action.key)
 if not definition or not finite(action.value) or action.value<definition.min or action.value>definition.max then return false,"SETTING OUT OF RANGE" end
 local speedLimitEdit=action.key=="maximum_selected_speed"
 if speedLimitEdit and io.autopilot and io.autopilot.active and finite(io.autopilot.cruiseSpeed) and
    io.autopilot.cruiseSpeed>action.value then return false,"DISENGAGE AP BEFORE LOWERING SPEED LIMIT" end
 if definition.group:match("^NAV") and ((io.autopilot and io.autopilot.active) or
    (io.positionAnchor and io.positionAnchor.active)) then return false,"DISENGAGE AP / RELEASE ANCHOR BEFORE TUNING" end
 local navOk,navReason=Settings.ensure(io.config)
 if not navOk then return false,navReason end
 local candidate=clone(io.config);local node=candidate
 for i=1,#definition.path-1 do node=node[definition.path[i]];if type(node)~="table" then return false,"SETTING UNAVAILABLE" end end
 node[definition.path[#definition.path]]=action.value
 if action.key=="cockpit_timeout" then node.maximum_input_gap_seconds=action.value end
   if action.key=="speed_target_rate" then candidate.thrust.speed_target_rate_bps2=action.value end
 if not self.storage then return false,"CONFIGURATION STORAGE UNAVAILABLE" end
 local ok,reason=self.storage.validateConfig(candidate);if not ok then return false,reason end
 local changes={{path=definition.path,value=action.value}}
 if action.key=="cockpit_timeout" then
  local p={};for i=1,#definition.path-1 do p[i]=definition.path[i] end
  p[#p+1]="maximum_input_gap_seconds";changes[#changes+1]={path=p,value=action.value}
 end
 if action.key=="speed_target_rate" then changes[#changes+1]={path={"thrust","speed_target_rate_bps2"},value=action.value} end
 local differed
 ok,reason,differed=Settings.saveConfig(self.storage,io.config,candidate,changes,self.settingsDependencies)
 if not ok then return false,"CONFIGURATION NOT SAVED: "..tostring(reason) end
 if differed then
  emitCoreLog("Setting "..tostring(action.key).." saved; config.json also holds edits not yet loaded (they apply on reboot)","core.flight.settings")
 end
 -- Keep existing PID and cockpit references, rather than replacing their tables.
 node=io.config;for i=1,#definition.path-1 do node=node[definition.path[i]] end
 node[definition.path[#definition.path]]=action.value
 if action.key=="cockpit_timeout" then node.maximum_input_gap_seconds=action.value end
   if action.key=="speed_target_rate" then io.config.thrust.speed_target_rate_bps2=action.value end
   -- A cockpit-input change restarts held-input ramps so the new rates
   -- apply from the next sample; levers keep acting at their current position.
   local inputSetting=Flight.COCKPIT_INPUT_GROUPS[definition.group]==true
   if self.controls and inputSetting then
    self.controls.holds={};self.controls.headingKind=nil
    if speedLimitEdit and finite(self.controls.targets.speed) then
     self.controls.targets.speed=math.min(self.controls.targets.speed,action.value)
    end
   end
   if io.thrust and definition.group:match("^PROP") and action.key~="speed_target_rate" then
       io.thrust:resetSpeedLoop();io.thrust:resetManualAccelerationLoop();io.thrust:resetHeadingLoop()
   end
 -- Editing a live HOLD must preserve its acquired support and PID history.
 if not holding and not inputSetting and action.key~="speed_target_rate" then
  if self.vertical.outer then self.vertical.outer:reset() end;if self.vertical.inner then self.vertical.inner:reset() end
 end
 self.maintenance.review=nil;self.tuning.review=nil
 return true,"SETTING SAVED"
end
-- Section: Leveling | Chamber-height feedback and retained trim allocation.
-- Summary: Resolve route permission or the fallback identity guard.
-- Read route authority, falling back to identity only when no route gate exists.
-- Callers choose the missing-identity reason and whether to retain its detail;
-- availability probing protects this call while explicit actions keep failures visible.
local function routeAuthority(io,fallbackReason,retainIdentityReason)
    if type(io.routeAllowed)=="function" then return io:routeAllowed() end
    if io.identityReady==false then
        return false,(retainIdentityReason and io.identityReason) or fallbackReason
    end
    return true
end

-- Summary: Check route, configuration and runtime gates for manual trim edits.
function Flight:manualTrimAvailability(io,now)
 if type(io)~="table" then return false,"CORE READER UNAVAILABLE" end
 if not finite(now) and type(io.nowSeconds)=="function" then
  local ok,current=pcall(io.nowSeconds,io);if ok and finite(current) then now=current end
 end
 local routeOk,routeAllowed,routeReason=pcall(routeAuthority,io,nil,true)
 if not routeOk or routeAllowed~=true then
  return false,(routeOk and routeReason or routeAllowed) or "CORE IDENTITY / ROUTE UNVERIFIED"
 end
 local config=io.config and io.config.altitude_control
 local bias=config and config.manual_fore_aft_trim_blocks
 if not finite(bias) or bias<MANUAL_TRIM_MIN or bias>MANUAL_TRIM_MAX then
  return false,"MANUAL TRIM CONFIGURATION INVALID"
 end
 if not self.storage or type(self.storage.validateConfig)~="function" or
  type(self.storage.writeJson)~="function" then return false,"CONFIGURATION STORAGE UNAVAILABLE" end
 local validated,valid,validationReason=pcall(self.storage.validateConfig,io.config)
 if not validated or not valid then
  return false,"CONFIGURATION INVALID: "..tostring(validated and validationReason or valid)
 end
 if self.shutdownJob or self.stopReview then return false,"STOPPING / STOP REVIEW IN PROGRESS" end
 if self.tuning.run or self.tuning.review then return false,"PID TUNING IN PROGRESS" end
 if self.maintenance.job or self.maintenance.review then return false,"LIFT MAINTENANCE IN PROGRESS" end
 if self.emergency.latched then
  local kill=self.emergency.killJob
  if not kill or kill.complete~=true then
   return false,(kill and kill.reason) or "EMERGENCY LIFT KILL IN PROGRESS"
  end
 end
 if self.systems.run then
  if self.systems.run.phase~="READY" then return false,"AVAILABLE AFTER SYSTEMS READY" end
   if self.systems.run.acquisitionPidActive~=true then
    return false,"ALTITUDE CONTROL PLANT INPUTS UNAVAILABLE"
   end
  if not finite(now) then return false,"FRESH CONTROL STATE UNAVAILABLE" end
  local ok,reason=self:systemsGuard(io,now,self.systems.run)
  if not ok then return false,reason or "SYSTEMS HOLD STATE STALE" end
  return true,"READY"
 end
 if self.enabled then
  if not finite(now) then return false,"FRESH CONTROL STATE UNAVAILABLE" end
  local ok,reason=self:check(io,now)
  if not ok then return false,reason or "ALTITUDE PID HOLD STATE STALE" end
 end
 return true,"READY"
end
-- Summary: Apply an accepted fore/aft trim adjustment and persist the selected bias.
function Flight:manualTrimRequest(io,action,now)
 local available,reason=self:manualTrimAvailability(io,now)
 if not available then return false,reason end
 local c=io.config and io.config.altitude_control
 local current=c and c.manual_fore_aft_trim_blocks
 if not finite(current) then return false,"MANUAL TRIM CONFIGURATION INVALID" end
 local value
 if action.type=="manual_trim_reset" then
  value=0
 elseif action.type=="manual_trim_adjust" then
  local delta=action.delta
  local validStep=delta==0.1 or delta== -0.1 or delta==0.5 or delta== -0.5
  if not finite(delta) or not validStep then return false,"USE A MANUAL TRIM STEP OF 0.1 OR 0.5 BLOCKS" end
  local tenths=(current+delta)*10
  value=(tenths>=0 and math.floor(tenths+0.5) or math.ceil(tenths-0.5))/10
  if value<MANUAL_TRIM_MIN or value>MANUAL_TRIM_MAX then
   return false,"MANUAL TRIM LIMIT IS 2 BLOCKS FORE / AFT"
  end
 else
  return false,"INVALID MANUAL TRIM ACTION"
 end
 local candidate=clone(io.config)
 if type(candidate)~="table" or type(candidate.altitude_control)~="table" then
  return false,"MANUAL TRIM CONFIGURATION UNAVAILABLE"
 end
 candidate.altitude_control.manual_fore_aft_trim_blocks=value
 if not self.storage or type(self.storage.validateConfig)~="function" or
  type(self.storage.writeJson)~="function" then return false,"CONFIGURATION STORAGE UNAVAILABLE" end
 local called,valid,validationReason=pcall(self.storage.validateConfig,candidate)
 if not called or not valid then
  return false,"CONFIGURATION INVALID: "..tostring(called and validationReason or valid)
 end
 local changes={{path={"altitude_control","manual_fore_aft_trim_blocks"},value=value}}
 local writeCalled,saved,saveReason=pcall(Settings.saveConfig,
  self.storage,io.config,candidate,changes,self.settingsDependencies)
 if not writeCalled then saveReason=saved;saved=false end
 if not saved then return false,"CONFIGURATION NOT SAVED: "..tostring(saveReason) end
 c.manual_fore_aft_trim_blocks=value
 if self.config and self.config~=c then self.config.manual_fore_aft_trim_blocks=value end
 emitCoreLog("Core manual fore-aft trim bias set to "..string.format("%.1f",value).." world blocks",
  "core.flight.manual-trim")
 return true,"MANUAL TRIM BIAS SAVED"
end
-- Summary: Report whether a bounded altitude tuning run currently owns lift commands.
function Flight:isTuning()
    return self.tuning.run~=nil
end

-- Summary: Report whether a chamber maintenance operation owns the lift route.
function Flight:hasMaintenance()
    return self.maintenance.job~=nil
end

-- Summary: Read the current maintenance review, job and altitude lock.
function Flight:maintenanceState(io,now)
    return self.maintenance:maintenanceState(io,now)
end

-- Summary: Route a maintenance action through the current lift-operation gates.
function Flight:maintenanceRequest(io,action,now)
    return self.maintenance:maintenanceRequest(io,action,now)
end

-- Summary: Poll the chamber maintenance operation.
function Flight:updateMaintenance(io,now)
    return self.maintenance:updateMaintenance(io,now)
end

-- Summary: Forward a chamber acknowledgement to its maintenance transaction.
function Flight:maintenanceAck(io,sender,message,now)
    return self.maintenance:maintenanceAck(io,sender,message,now)
end

-- Summary: Forward the tuningReady operation to the tuning controller.
function Flight:tuningReady(io,now)
    return self.tuning:tuningReady(io,now)
end

-- Summary: Forward the finishTuning operation to the tuning controller.
function Flight:finishTuning(io,status)
    return self.tuning:finishTuning(io,status)
end

-- Summary: Forward the abortTuning operation to the tuning controller.
function Flight:abortTuning(io,reason)
    return self.tuning:abortTuning(io,reason)
end

-- Summary: Forward the tuningRequest operation to the tuning controller.
function Flight:tuningRequest(io,action,now)
    return self.tuning:tuningRequest(io,action,now)
end

-- Summary: Forward the sendTuningTargets operation to the tuning controller.
function Flight:sendTuningTargets(io,maps,now,first)
    return self.tuning:sendTuningTargets(io,maps,now,first)
end

-- Summary: Forward the updateTuning operation to the tuning controller.
function Flight:updateTuning(io,now)
    return self.tuning:updateTuning(io,now)
end

-- Summary: Validate vessel, cockpit and chamber observations for altitude-control authority.
function Flight:check(io,now,tuning,capacitySample)
    if self.maintenance.job then return false,"LIFT MAINTENANCE IN PROGRESS" end
    local c=self.config
    if self.controls and not self.controls.available then return false,self.controls.reason or "COCKPIT INPUTS UNAVAILABLE" end
    if not c or not c.enabled or (not tuning and not c.tuning_confirmed) then return false,"ALTITUDE TUNING NOT COMMISSIONED" end
    if not tuning and (not io.config.commissioning.enabled or not io.config.commissioning.confirm_supported) then
        return false,"CORE HARDWARE NOT COMMISSIONED"
    end
    if io.sensorBindingError then return false,"CORE HARDWARE DISCOVERY: "..io.sensorBindingError end
    if self.enabled and self.hardwareFingerprint~=io.hardwareFingerprint then return false,"CORE SENSOR BINDINGS CHANGED" end
    local v=io.vessel
    if not v or not v.valid or not finite(v.at) or now<v.at or now-v.at>io.config.network.sensor_stale_seconds or
        not finite(v.altitude) or not finite(v.verticalSpeed) or not v.uuid then return false,"CoM ALTITUDE / VERTICAL SPEED UNAVAILABLE" end
    local inputs=io.inputs
    if self.controls then
        local inputFresh,inputReason=self.controls:usable(io,now)
        if not inputFresh then return false,inputReason or "COCKPIT CONTROLS UNAVAILABLE" end
    elseif not inputs or not inputs.valid or not finite(inputs.at) or now<inputs.at or
        now-inputs.at>io.config.network.sensor_stale_seconds then return false,"COCKPIT INPUTS STALE" end
    for _,q in ipairs(QUADS) do
        local n=io.nodes[q]
        if not io:nodeFresh(q,now) then return false,"WAITING FOR LIFT NODE "..q end
        if not tuning and not n.commissioned then return false,q.." LIFT NOT COMMISSIONED" end
        if not n.altitude or not n.altitude.valid then return false,q.." SECTION ALTITUDE UNAVAILABLE" end
        local b=n.balloon
        if not b or not b.hasBalloonValid or not b.hasBalloon or not b.gasMixValid or
            not b.liftValid or not finite(b.lift) or b.lift<=0 then return false,q.." ENVELOPE COMPOSITION / LIFT UNAVAILABLE" end
        local bulk,fine=0,0
        for _,p in pairs(n.providers) do
            local parkedFine=p.controlRole=="fine" and p.signalStrength==0 and
                (p.targetAmount==0 or p.targetAmount==(p.minimumNonzeroTarget or 5))
            if not p.present or not p.writable or not p.targetValid or not finite(p.targetAmount) or
                not p.signalValid or (not parkedFine and not p.gasTypeValid) or
                (not parkedFine and
                 (not p.gasOutputValid or not finite(p.gasOutput) or p.gasOutput<=0 or
                  p.signalStrength~=15 or not p.attachedValid or not p.attached or
                  not b.gasMix[p.gasType] or b.gasMix[p.gasType]<=0)) then
                return false,q.." PROVIDER TELEMETRY NOT READY"
            end
            if p.targetAmount>0 and not parkedFine and p.activeSupported and (not p.activeValid or not p.active) then return false,q.." PROVIDER INACTIVE" end
            if (p.targetAmount<(p.minimumNonzeroTarget or 1) and not (p.controlRole=="fine" and p.targetAmount==0)) or p.targetAmount>p.maxTarget then
                return false,q.." PROVIDER TARGET OUT OF BOUNDS"
            end
            if p.controlRole=="bulk" and p.gasType=="steam" then bulk=bulk+1
            elseif p.controlRole=="fine" and p.gasType=="default" then fine=fine+1
            else return false,q.." UNVERIFIED GAS / CONTROL ROLE" end
        end
        if bulk~=steamCount(n) or fine~=1 then return false,q.." EXPECTED CONFIGURED VENTS AND ONE TRIM BURNER" end
        if self.enabled and (self.boots[q]~=n.boot or self.uuid~=v.uuid) then return false,"VESSEL / LIFT BOOT CHANGED" end
    end
    local targetY=self.controls and self.controls.targets and self.controls.targets.altitude or self.target or v.altitude
    local balanced,balancedReason
    -- Reuse only the sample explicitly passed by this update, at the same
    -- selected altitude. Standalone checks always validate the live model.
    if capacitySample and capacitySample.target==targetY then
        balanced,balancedReason=capacitySample.model,capacitySample.reason
    else
        balanced,balancedReason=self:balancedLiftModel(io,targetY,now)
    end
    self.balancedLift=balanced
    if balanced.phase=="UNAVAILABLE" or balanced.phase=="INFEASIBLE" then
        return false,balancedReason or balanced.reason or "BALANCED LIFT CAPACITY UNAVAILABLE"
    end
    if not self.enabled and not self.tuning.run then
        -- Zero vertical speed alone also describes a ship sitting on terrain.
        -- Require envelope lift near vessel weight before capturing equilibrium.
        -- Aeronautics applies -gravity * totalLift * local air pressure.
        -- CoM pressure estimates envelope pressure; measured motion remains
        -- the final hover test, because balloon centres may be at different Y.
        local gravity=v.environment and v.environment.gravity
        if not finite(v.mass) or v.mass<=0 or not gravity or not finite(gravity.y) or gravity.y>=0 then
            return false,"MASS / GRAVITY REQUIRED FOR HOVER CAPTURE"
        end
        local lift=0
        for _,q in ipairs(QUADS) do lift=lift+io.nodes[q].balloon.lift end
        if not airPressure(v) then return false,"AIR PRESSURE REQUIRED FOR HOVER CAPTURE" end
        local ratio=lift*airPressure(v)/v.mass
        if math.abs(ratio-1)>c.lift_balance_tolerance_fraction then
            return false,"ENVELOPE LIFT IS NOT NEAR HOVER EQUILIBRIUM"
        end
    end
    return true
end
-- Summary: Disengage altitude feedback while retaining applied provider settings.
function Flight:stop(reason)
    local wasEnabled=self.enabled==true
    local outcome=logText(reason or "OPERATOR DISENGAGED",160)
    self.enabled=false; self.reason=reason or "OPERATOR DISENGAGED"
    self.pending=nil; self.hoverSince=nil
    -- Disengagement retains applied caps and activation.
    -- Retained systems intent governs validated resumption after reboot.
    if wasEnabled and outcome~="OPERATOR DISENGAGED" then
        logOperationIssue(self,"flight","altitude",outcome)
    end
end
-- Summary: Capture a verified hover baseline and engage the altitude PID loops.
function Flight:engage(io,now)
    if self.systems.run then return false,"START SYSTEMS SEQUENCE ACTIVE" end
    if self.tuning.run then return false,"PID TUNING IN PROGRESS" end
    if self.enabled then return false,"ALTITUDE ALREADY ENGAGED" end
    local ok,reason=self:check(io,now)
    if not ok then return false,reason end
    if not self.hoverSince or now-self.hoverSince<self.config.hover_capture_seconds then
        return false,"WAIT FOR STABLE HOVER BASELINE"
    end
    self.target=self.controls and self.controls.targets.altitude or io.vessel.altitude
    self.uuid=io.vessel.uuid; self.hardwareFingerprint=io.hardwareFingerprint
    self.baseline,self.boots,self.mixBaseline={},{},{}
    for _,q in ipairs(QUADS) do
        self.baseline[q]={}; self.boots[q]=io.nodes[q].boot
        self.mixBaseline[q]={}
        for gas,amount in pairs(io.nodes[q].balloon.gasMix) do self.mixBaseline[q][gas]=amount end
        for name,p in pairs(io.nodes[q].providers) do self.baseline[q][name]=p.targetAmount end
    end
    self.vertical.outer:reset(io.vessel.altitude); self.vertical.inner:reset(io.vessel.verticalSpeed)
    self.enabled=true; self.reason=nil; self.at=now; self.lastUpdate=now
    self.pending=nil; self:resetTrim(); self.vertical.effort=0
    clearOperationIssue(self,"flight","altitude","Core altitude control recovered: altitude hold engaged")
    return true
end
-- Summary: Clear live lateral guidance and apply the requested stop lock while retaining the pilot's mode selection.
function Flight:cancelLateral(locked)
 local controls=self.controls
 if not controls then return end
 controls.lateralStopLock=locked==true
 if controls.lateral then controls.lateral:cancel() end
end
function Flight:shutdownReview(io,now)
    self:cancelLateral(true)
    self.reviewSeq=(self.reviewSeq or 0)+1
    self.stopReview={token="stop:"..self.reviewSeq..":"..now,expires=now+30}
    return true,"WARNING: MAIN LIFT OFF; LOW PROBE REMAINS"
end
-- Summary: Send the confirmed probe-preserving shutdown and track each chamber acknowledgement.
function Flight:updateShutdown(io,now)
    local job=self.shutdownJob;if not job then return end
    local all=true;local missing={}
    for _,q in ipairs(QUADS) do
        local item=job[q]
        if not (item.seq and io:shutdownWasApplied(q,item.seq)) then
            all=false;missing[#missing+1]=q
            if not item.sentAt or now-item.sentAt>12 or (io.nodes[q] and item.boot~=io.nodes[q].boot) then
                local sent,seq=io:sendSystemsStop(q,true)
                item.sentAt=now;item.boot=io.nodes[q] and io.nodes[q].boot
                item.seq=sent and seq or nil;item.error=not sent and tostring(seq) or nil
            end
        end
    end
    self.reason=all and "SYSTEMS STOPPED / LOW PROBE ACTIVE" or "STOPPING / PROBE HANDOVER ACK: "..table.concat(missing,", ")
    self.systemsSnapshot={active=false,available=false,phase=all and "STOPPED" or "STOPPING",
        pending=not all,complete=false,reason=self.reason}
    if all then
        self.shutdownJob=nil;self.systems.lastOutcome={phase="STOPPED",reason=self.reason}
    end
end
-- Systems intent: whether the pilot wants lift control running. Only STOP
-- SYSTEMS and KILL LIFT clear it; reboots, aborts and lease expiry do not.
-- It survives reboots so control can resume on its own while airborne.
local SYSTEMS_INTENT_PATH="/avionics/data/systems-intent.json"
-- The pilot's DEBUG recording choice; saved on each DEBUG toggle, resumed at core boot.
Flight.DEBUG_RECORDING_PATH="/avionics/data/debug-recording.json"
-- Section: Systems control | Startup, measured dynamics and bounded provider demand.
-- Summary: Load and return the persisted operator intent to keep systems running.
function Flight:systemsIntent()
    if self.systemsIntentLoaded then return self.systemsIntentActive==true end
    self.systemsIntentLoaded=true;self.systemsIntentActive=false
    if self.storage and type(self.storage.readJson)=="function" then
        local ok,value=pcall(self.storage.readJson,SYSTEMS_INTENT_PATH)
        if ok and type(value)=="table" and value.schemaVersion==1 then
            self.systemsIntentActive=value.active==true
            if self.systemsIntentActive and type(value.paused)=="table" then self.systemsPaused=value.paused end
        end
    end
    return self.systemsIntentActive
end
-- Summary: Persist a change to the operator's systems-running intent.
function Flight:setSystemsIntent(active)
    active=active==true
    if not active then self.systemsPaused=nil;self.systemsPauseJob=nil end
    if self.systemsIntentLoaded and self.systemsIntentActive==active then return end
    self.systemsIntentLoaded=true;self.systemsIntentActive=active
    if self.storage and type(self.storage.writeJson)=="function" then
        pcall(self.storage.writeJson,SYSTEMS_INTENT_PATH,{schemaVersion=1,active=active})
    end
end
-- Resume lift control without pilot action after a core reboot, a lapsed
-- lease or a fault abort - but only while the pilot's intent is still
-- "running" and the ship is airborne (current lift >= 90% of weight). It
-- adopts the existing ceilings (no takeoff or build) and retries every 5 s.
-- Summary: Attempt validated recovery or airborne adoption while retained running intent is active.
function Flight:autoResumeSystems(io,now)
    if self.systems.run or self.shutdownJob or self.stopReview or self.emergency.latched or
        self.tuning.run or self.tuning.review or self.maintenance.job or
        (self.restart and (self.restart.job or self.restart.saved)) then return end
    if not self:systemsIntent() or self.systemsPaused then return end
    if self.nextAutoResumeAt and now<self.nextAutoResumeAt then return end
    self.nextAutoResumeAt=now+5
    local ok,reason
    if self.systems.lastOutcome and self.systems.lastOutcome.phase=="ABORTED" and
        type(self.systems.retainedRun)=="table" then
        ok,reason=self:recoverSystems(io,now)
    elseif self:systemsAirborneAtStart(io) then
        ok,reason=self:startSystems(io,now)
    else
        reason="NOT AIRBORNE; WAITING FOR PILOT START"
    end
    local text=(ok and "Auto-resume: " or "Auto-resume waiting: ")..tostring(reason)
    if text~=self.lastAutoResumeLog then
        self.lastAutoResumeLog=text
        emitCoreLog(text,"core.systems")
    end
end

-- Summary: Check a sample's age against the supplied freshness limit.
local function freshAt(now,at,limit)
    return finite(at) and now>=at and now-at<=limit
end

-- Summary: Verify the same chamber bindings, provider settings and activation after lease release.
function Flight:verifySystemsPause(io,now,record,after)
    if type(record.nodes)~="table" or type(record.uuid)~="string" or
        not io.vessel or io.vessel.uuid~=record.uuid then return false end
    for _,q in ipairs(QUADS) do
        local saved,n=record.nodes[q],io.nodes and io.nodes[q]
        if type(saved)~="table" or type(saved.providers)~="table" or not n or
            not next(saved.providers) or not io:nodeFresh(q,now) or n.id~=saved.id or n.boot~=saved.boot or
            n.bindingFingerprintValid~=true or n.bindingFingerprint~=saved.binding or
            n.armed~=false or n.systemsStage~=nil or n.operationBusy==true or
            (after and (not finite(n.statusSeq) or n.statusSeq<=after[q])) then return false end
        for name,value in pairs(saved.providers) do
            local p=(n.providers or {})[name]
            if type(value)~="table" or not p or p.present~=true or p.targetValid~=true or
                p.signalValid~=true or p.targetAmount~=value.target or p.signalStrength~=value.signal then return false end
        end
        for name in pairs(n.providers or {}) do if not saved.providers[name] then return false end end
    end
    return true
end

-- A steady pause accepts a wider chamber spread than the trim learning gate.
local PAUSE_MAX_LEVEL_SPREAD_BLOCKS=1

-- Summary: Settle at the current altitude before releasing the lift leases.
function Flight:requestSystemsPause(io,now)
    local s,v=self.systems.run,io.vessel
    if not self.storage or type(self.storage.writeJson)~="function" then return false,"SYSTEMS STORAGE UNAVAILABLE" end
    if self.systemsPauseJob or not s or s.forceLevel or s.phase~="READY" or not s.airborne or s.telemetryRecovery or not self.controls or
        not v or not finite(v.altitude) or not Flight.assemblyGate(io,now) then
        return false,"PAUSE NEEDS AIRBORNE SYSTEMS READY"
    end
    if io.autopilot then io.autopilot:cancel(io,self.controls,"PAUSING SYSTEMS",false) end
    if io.positionAnchor then io.positionAnchor:cancel(self.controls,"PAUSING SYSTEMS") end
    self:cancelLateral(true)
    self:disablePropulsionForStop(io,now,"PAUSING SYSTEMS")
    s.target=v.altitude
    s.propulsionAutoDone=true
    self.systemsPauseTimeout=nil
    self.systemsPauseJob={run=s,deadline=now+120,altitude=v.altitude,reason="CHECKING HOVER"}
    return true,"PAUSING SYSTEMS"
end

-- Summary: Verify and persist the retained gas handoff before publishing pause.
function Flight:updateSystemsPause(io,now)
    local job=self.systemsPauseJob
    if not job then return false end
    local s,v=self.systems.run,io.vessel
    local reason
    if s~=job.run or not Flight.assemblyGate(io,now) or
        (s and s.telemetryRecovery) then
        reason="SYSTEMS PAUSE DID NOT COMPLETE"
    elseif now>=job.deadline then
        reason="PAUSE TIMED OUT: "..job.reason
        self.systemsPauseTimeout={reason=reason,expires=now+30}
    end
    if not reason and job.record and self:verifySystemsPause(io,now,job.record,job.after) then
        local ok,saved=pcall(self.storage.writeJson,SYSTEMS_INTENT_PATH,
            {schemaVersion=1,active=true,paused=job.record})
        if self.systemsPauseJob~=job then return true end
        if ok and saved==true then
            self.systemsPaused=job.record;self.systemsPauseJob=nil
            self.systems.run=nil;self.enabled=false;self.available=false
            return true
        end
        reason="SYSTEMS PAUSE COULD NOT BE SAVED"
    end
    if not reason and not job.record then
        local trim,rates=self.leveling.trimStatus,self.leveling.levelRates
        local velocity=v and v.linearVelocity
        local horizontalStill=not velocity or (finite(velocity.x) and finite(velocity.z) and
            velocity.x^2+velocity.z^2<=0.25^2)
        local stale=io.config.network.sensor_stale_seconds
        local blocker
        if not v or v.valid~=true or not freshAt(now,v.at,stale) then blocker="VESSEL TELEMETRY STALE"
        elseif not finite(v.altitude) or math.abs(v.altitude-job.altitude)>1.5 then blocker="RETURNING TO PAUSE ALTITUDE"
        elseif not finite(v.verticalSpeed) or math.abs(v.verticalSpeed)>0.05 then blocker="WAITING FOR VERTICAL SPEED"
        elseif not horizontalStill or not finite(v.forwardSpeed) or math.abs(v.forwardSpeed)>0.25 then blocker="WAITING FOR HORIZONTAL SPEED"
        elseif (io.config.thrust or {}).enabled then blocker="WAITING FOR PROPULSION OFF"
        elseif not trim then blocker="WAITING FOR TRIM TELEMETRY"
        elseif trim.authorityLimited then blocker="TRIM AUTHORITY LIMITED"
        elseif trim.coarseSteamTrimReason then blocker=trim.coarseSteamTrimReason
        elseif not finite(trim.levelSpreadBlocks) then blocker="WAITING FOR TRIM TELEMETRY"
        elseif trim.levelSpreadBlocks>PAUSE_MAX_LEVEL_SPREAD_BLOCKS then
            blocker=string.format("LEVEL SPREAD %.3f B / MAX %.3f B",
                trim.levelSpreadBlocks,PAUSE_MAX_LEVEL_SPREAD_BLOCKS)
        elseif not rates or not freshAt(now,rates.at,stale) then blocker="TRIM RATE TELEMETRY STALE"
        elseif not finite(rates.pitch) or math.abs(rates.pitch)>LEVEL_LEARNING_MAX_RATE then blocker="WAITING FOR PITCH TO SETTLE"
        elseif not finite(rates.roll) or math.abs(rates.roll)>LEVEL_LEARNING_MAX_RATE then blocker="WAITING FOR ROLL TO SETTLE" end
        job.since=not blocker and (job.since or now) or nil
        local settled=job.since and now-job.since>=self.config.hover_capture_seconds
        job.reason=blocker or (settled and "WAITING FOR LIFT ACKNOWLEDGEMENTS" or "CONFIRMING STEADY HOVER")
        if settled and not s.pending then
            local record,after={nodes={},uuid=s.uuid},{}
            for _,q in ipairs(QUADS) do
                local n=io.nodes[q]
                if not n or not io:nodeFresh(q,now) or n.boot~=s.boots[q] or
                    not finite(n.statusSeq) or n.systemsStage~="control" or
                    not n.bindingFingerprintValid or not Flight.chamberStoredGas(n) then
                    job.reason=q.." CHAMBER READBACK UNAVAILABLE"
                    return false
                end
                local providers={}
                for name,p in pairs(n.providers) do
                    if not p.signalValid or not finite(p.signalStrength) or
                        (p.signalStrength>1 and p.targetAmount~=(s.currentTargets[q] or {})[name]) then
                        job.reason=q.." WAITING FOR PROVIDER TARGETS"
                        return false
                    end
                    providers[name]={target=p.targetAmount,signal=p.signalStrength}
                end
                record.nodes[q]={id=n.id,boot=n.boot,binding=n.bindingFingerprint,providers=providers}
                after[q]=n.statusSeq
            end
            job.record=record;job.after=after;job.deadline=now+10;job.reason="VERIFYING RETAINED LIFT"
            for _,q in ipairs(QUADS) do
                if self.systemsPauseJob~=job then return true end
                if not io:sendSystemsStop(q) then reason="SYSTEMS PAUSE HANDOFF FAILED";break end
            end
        end
    end
    if reason then
        self.systemsPauseJob=nil
        if self.systems.run==job.run and job.record then TelemetryRecovery.suspend(self,s,now,reason) end
        self.reason=reason
        return false
    end
    return job.record~=nil
end

-- Summary: Adopt the still-applied lift of a verified paused vessel.
function Flight:resumePausedSystems(io,now)
    local record=self.systemsPaused
    if not record or not Flight.assemblyGate(io,now) or not self:verifySystemsPause(io,now,record) or
        not self:systemsAirborneAtStart(io) then return false,"PAUSED LIFT READBACK UNAVAILABLE" end
    local prepared,reason=self:systemsPreflight(io,now)
    if not prepared then return false,reason end
    local ok,saved=pcall(self.storage.writeJson,SYSTEMS_INTENT_PATH,{schemaVersion=1,active=true})
    if not ok or saved~=true then return false,"SYSTEMS RESUME COULD NOT BE SAVED" end
    local started,why=self:startSystemsAirborne(io,now,prepared)
    if not started then
        pcall(self.storage.writeJson,SYSTEMS_INTENT_PATH,{schemaVersion=1,active=true,paused=record})
        return false,why
    end
    -- Adopted provider ceilings already contain the corrections in use at pause.
    -- Treat them as the new baseline and build only residual trim.
    self:resetTrim()
    self.systemsPaused=nil;self:cancelLateral(false)
    return true,"RESUMING SYSTEMS"
end
-- Section: Flight lifecycle | Operator actions, runtime gates and cached presentation.
-- Summary: Accept the matching stop confirmation and start probe-preserving main-lift shutdown.
function Flight:confirmShutdown(io,action,now)
    local review=self.stopReview
    if not review or action.token~=review.token or now>review.expires then return false,"STOP CONFIRMATION EXPIRED" end
    self.stopReview=nil
    self:cancelLateral(true)
    self:setSystemsIntent(false)
    self:disablePropulsionForStop(io,now)
    if self.systems.run then self:stopSystems(io,"CONFIRMED SYSTEMS SHUTDOWN",now) end
    self:stop("STOPPING / MAIN LIFT OFF")
    self.tuning.run=nil;self.tuning.review=nil;self.maintenance.job=nil;self.maintenance.review=nil
    self.leveling.trimStatus=nil
    self.shutdownJob={FL={},FR={},BL={},BR={}}
    self:updateShutdown(io,now)
    return true,"PROBE-PRESERVING SHUTDOWN REQUESTED"
end
-- Section: Emergency lift | Latched operator shutdown and verified disarm.
-- Summary: Latch the accepted Kill Lift action and start its dedicated shutdown sequence.
function Flight:emergencyKillLift(io,now)
    self.emergency.disarmJob=nil
    self:cancelLateral(true)
    self:setSystemsIntent(false)
    self.emergency.latched=true
    self.coreLogIssues=self.coreLogIssues or {}
    self.coreLogIssues[issueScope("flight","emergency lift kill")]=nil
    -- Persistence protects the explicit-restart interlock after a core reboot.
    -- Record a persistence error and continue dispatching emergency stop packets.
    self:persistEmergencyLock(true)
    self.stopReview=nil;self.shutdownJob=nil
    -- Retire propulsion authority too. The main runtime also suppresses its
    -- normal renewals while latched, so a held cockpit input cannot re-arm it.
    if io.thrust and type(io.thrust.stop)=="function" then
        pcall(io.thrust.stop,io.thrust,io,"EMERGENCY LIFT KILL")
    end
    self.systems.run=nil;self.systemsAvailable=false;self.systemsBlockedReason="EMERGENCY LIFT KILL LATCHED"
    self.enabled=false;self.available=false;self.pending=nil;self.hoverSince=nil
    self.maintenance.job=nil;self.maintenance.review=nil;self.tuning.run=nil;self.tuning.review=nil
    self.leveling.trimStatus=nil;self.baseline=nil;self.boots=nil;self.mixBaseline=nil
    -- Revoke the previous lift PID lease once on operator acceptance. The
    -- normal update loop skips context renewals while latched, leaving status
    -- reception, sensors and cockpit selector sampling independent of KILL.
    if type(io.sendLiftControlContext)=="function" then
        local inactive={selectedAltitude=nil,pidActive=false,inputsActive=false}
        for _,q in ipairs(QUADS) do pcall(io.sendLiftControlContext,io,q,inactive) end
    end
    self.reason="EMERGENCY LIFT KILL IN PROGRESS"
    self.emergency.killJob={requestedAt=now,deadline=now+EMERGENCY_LIFT_KILL_DISCOVERY_SECONDS,quadrants={}}
    for _,q in ipairs(QUADS) do
        self.emergency.killJob.quadrants[q]={status="WAITING_FOR_FRESH_NODE",attempts=0,
            nextAt=now,ackReason="Waiting for fresh lift-node status"}
    end
    self:updateEmergencyLiftKill(io,now)
    self.systemsSnapshot={active=false,available=false,phase="EMERGENCY KILL",pending=true,complete=false,
        reason="Emergency lift kill is being verified"}
    return true,"EMERGENCY LIFT KILL REQUESTED"
end
-- Summary: Send the active emergency-stop request to each required chamber.
function Flight:sendEmergencyLiftKill(io,q,item,now)
    return self.emergency:sendEmergencyLiftKill(io,q,item,now)
end

-- Summary: Retry or verify the chamber shutdown using the current kill state.
function Flight:updateEmergencyLiftKill(io,now)
    return self.emergency:updateEmergencyLiftKill(io,now)
end
-- Summary: Start the confirmed disarm operation against the retained emergency latch.
function Flight:disarmLiftKill(io,now)
    if not self.emergency.latched then return false,"LIFT KILL IS NOT LATCHED" end
    if self.emergency.disarmJob then return true,"DISARM KILL ALREADY IN PROGRESS" end
    if self.restart and (self.restart.job or self.restart.saved) then self.restart:cancel("RESTART CANCELLED BY DISARM KILL") end
    self:setSystemsIntent(false)
    self.emergency.disarmJob={quadrants={},reason="WAITING FOR CHAMBER DISARM ACKNOWLEDGEMENTS"}
    return true,"DISARM KILL REQUESTED; SYSTEMS REMAIN STOPPED"
end

-- Summary: Track disarm acknowledgements and clear the completed core latch.
function Flight:updateLiftDisarm(io,now)
    local job=self.emergency.disarmJob
    if not job then return end
    local complete=true
    for _,q in ipairs(QUADS) do
        local item=job.quadrants[q] or {};job.quadrants[q]=item
        local node=io.nodes and io.nodes[q]
        local fresh=node and io:nodeFresh(q,now)
        local ack=fresh and item.seq and node.boot==item.boot and
            node.emergencyDisarmAppliedSeq==item.seq and node.emergencyStopLatched==false
        item.status=ack and "DISARMED" or "WAITING"
        if not ack then
            complete=false
            if not item.sentAt or now-item.sentAt>=2 or (fresh and node.boot~=item.boot) then
                local ok,seq,boot=io:sendEmergencyLiftDisarm(q,now)
                item.sentAt=now
                if ok then item.seq=seq;item.boot=boot else item.ackReason=seq end
            end
        end
    end
    if self.emergency.disarmJob~=job or not self.emergency.latched or not complete then return end
    -- The stopped intent must survive reboot before the durable kill interlock
    -- is released. A cached setSystemsIntent(false) alone is insufficient.
    if self.storage and type(self.storage.writeJson)=="function" then
        local callOk,saved,reason=pcall(self.storage.writeJson,SYSTEMS_INTENT_PATH,{schemaVersion=1,active=false})
        if not callOk or not saved then
            job.reason="DISARM STOPPED STATE SAVE FAILED: "..tostring(callOk and reason or saved)
            return
        end
    end
    if self.emergency.disarmJob~=job or not self.emergency.latched then return end
    self.systemsIntentLoaded=true;self.systemsIntentActive=false
    local saved,reason=self:persistEmergencyLock(false)
    if self.emergency.disarmJob~=job then
        if self.emergency.latched then self:persistEmergencyLock(true) end
        return
    end
    if not saved then job.reason="DISARM SAVE FAILED: "..tostring(reason);return end
    self.emergency.latched=false;self.emergency.killJob=nil;self.emergency.disarmJob=nil
    self.systemsAvailable=false;self.systems.run=nil;self.enabled=false;self.pending=false
    self.reason="LIFT KILL DISARMED; SYSTEMS STOPPED"
    self.systemsSnapshot={active=false,available=false,phase="STOPPED",reason=self.reason}
end

-- Summary: Build the current kill, verification and disarm state for displays.
function Flight:emergencyLiftState()
    return self.emergency:emergencyLiftState()
end

-- Summary: Report whether the current emergency latch blocks normal operation.
function Flight:isLiftKillLatched()
    return self.emergency.latched
end

local ASSEMBLY_GATED={start_systems=true,restart_systems=true,recover_systems=true,altitude_engage=true,vent_startup=true,cockpit_mode=true,
    tuning_review=true,tuning_confirm=true}
-- Fake IO tables in older tests have no gate; real IO always does.
function Flight.assemblyGate(io,now)
    if type(io.assemblyGate)~="function" then return true end
    return io:assemblyGate(now)
end
function Flight:ensureAutopilot(io)
    io.autopilot=io.autopilot or Autopilot.new(io.config,self.storage,io.navigationDependencies)
    return io.autopilot
end
-- Section: Flight lifecycle | Operator actions, runtime gates and cached presentation.
-- Summary: Apply and persist a requested cockpit mode selection.
-- Apply cockpit selection and persist an accepted explicit mode before acknowledgement.
-- Reads the current presets service; returns the original controller result.
local function requestCockpitMode(self,io,action,now)
    local ok,reason=self.controls:mode(io,action,now)
    if ok and io.controlPresets then
        io.controlPresets:cancelRestore()
        io.controlPresets:update(io,self,now)
    end
    return ok,reason
end

-- Summary: Dispatch operator actions through their lifecycle and hardware guards.
function Flight:request(io,action,now)
    if type(action)~="table" or type(action.type)~="string" then return false,"INVALID ACTION" end
    if action.type=="pause_systems" or action.type=="resume_systems" then
        self:systemsIntent()
        local allowed,why=routeAuthority(io,"CORE IDENTITY UNVERIFIED",true)
        if not allowed then return false,why end
        if self.emergency.latched or self.shutdownJob or self.stopReview or
            (self.restart and (self.restart.job or self.restart.saved)) then return false,"SYSTEMS OPERATION IN PROGRESS" end
        if action.type=="pause_systems" then return self:requestSystemsPause(io,now) end
        return self:resumePausedSystems(io,now)
    end
    if (self.systemsPaused or self.systemsPauseJob) and action.type~="systems_stop" and
        action.type~="systems_stop_confirm" and action.type~="systems_stop_cancel" and
        action.type~="emergency_kill_lift" and action.type~="debug_mode" then
        return false,"RESUME OR STOP SYSTEMS FIRST"
    end
    if action.type=="debug_mode" then
        if not io.debugRecorder or io.debugRecorder.workerAvailable==false then return false,"DEBUG RECORDER UNAVAILABLE" end
        local ok,why=io.debugRecorder:request(action.enabled)
        -- Save the pilot's choice so a core reboot resumes recording (main.lua reads it
        -- at boot). The recorder starts off after every reboot; without this, reboots in
        -- flight - the events most worth recording - were never captured. A failed save
        -- does not refuse the request; recording still starts or stops this session.
        if ok and self.storage and type(self.storage.writeJson)=="function" then
            pcall(self.storage.writeJson,Flight.DEBUG_RECORDING_PATH,{schemaVersion=1,enabled=action.enabled==true})
        end
        return ok,why
    end
    if action.type=="ap_disengage" then
        if io.autopilot then io.autopilot:disengage(io,self.controls,"AP CANCELLED FROM NAVIGATOR",now) end
        return true,"AP DISENGAGED"
    end
    if action.type=="ap_altitude_abort" then
        if not io.autopilot then return false,"NO ALTITUDE CHANGE TO ABORT" end
        return io.autopilot:abortAltitudeChange(io,self.controls)
    end
    if action.type=="ap_handover_skip" then
        if not io.autopilot then return false,"NO HANDOVER IN PROGRESS" end
        return io.autopilot:skipHandover(io,self.controls)
    end
    if action.type=="ap_waypoint_stop" then
        return self:ensureAutopilot(io):setWaypointStop(action.stop,action.index)
    end
    if action.type=="ap_continue" or action.type=="ap_direct" then
        if not io.autopilot then return false,"NO WAYPOINT ROUTE ACTIVE" end
        if self.emergency.latched or self.shutdownJob or self.tuning.run or self.maintenance.job or
            (self.restart and (self.restart.job or self.restart.saved)) then return false,"SYSTEMS OPERATION IN PROGRESS" end
        if action.type=="ap_direct" then return io.autopilot:directTo(io,self.controls,now,action.index) end
        return io.autopilot:continueRoute(io,self.controls,now)
    end
    if action.type=="ap_saved_engage" then
        local ap=self:ensureAutopilot(io)
        local ok,why=ap:edit(io,self.controls,{type='destination_select',index=action.index},now)
        if not ok then return false,why end
        return self:request(io,{type='ap_engage'},now)
    end
    if action.type=="ap_engage" or action.type=="ap_edit" or action.type=="ap_current" or action.type:match("^ap_route_") or action.type:match("^destination_") then
        local ap=self:ensureAutopilot(io)
        if action.type=="ap_engage" or action.type=="ap_route_engage" then
            if self.emergency.latched or self.shutdownJob or self.tuning.run or self.maintenance.job or
                (self.restart and (self.restart.job or self.restart.saved)) then return false,"SYSTEMS OPERATION IN PROGRESS" end
            if not self.enabled or (self.systems.run and self.systems.run.phase~="READY") then return false,"ESTABLISH ALTITUDE HOLD BEFORE ENGAGING AUTOPILOT" end
            local ok,why=ap:engage(io,self.controls,now,action.type=="ap_route_engage")
            if not ok then logOperationIssue(self,"flight","autopilot engage",why) end
            return ok,why
        elseif action.type:match("^ap_route_") then
            return ap:editPlaylist(io,self.controls,action,now)
        elseif action.type=="destination_edit" then
            ap.library:refresh()
            local selected=ap.library.entries[action.index]
            if not selected then return false,'SELECT A SAVED DESTINATION' end
            local entry={}
            for key,value in pairs(selected) do entry[key]=value end
            entry.altitude=entry.altitude or ap.draft.altitude or self.controls.targets.altitude
            entry.cruiseSpeed=entry.cruiseSpeed or ap.draft.cruiseSpeed
            if not ({name=true,x=true,z=true,altitude=true,cruiseSpeed=true})[action.key] then return false,'UNKNOWN DESTINATION FIELD' end
            entry[action.key]=action.value
            if not ap:validDraft(entry) then return false,'DESTINATION VALUES INVALID' end
            local ok,why=ap.library:change('edit',action.index,entry)
            if not ok then return ok,why end
            -- Waypoints linked to this destination follow it; undo the edit if the route cannot be saved.
            local synced,reason=ap:syncLinked(selected.name,entry)
            if not synced then ap.library:change('edit',action.index,selected);return false,reason end
            return ok,why
        elseif action.type=="destination_save" or action.type=="destination_rename" or action.type=="destination_delete" then
            local entry={name=action.name or ap.label(ap.draft),x=ap.draft.x,z=ap.draft.z,altitude=ap.draft.altitude,cruiseSpeed=ap.draft.cruiseSpeed}
            local operation=action.type:sub(13)
            ap.library:refresh()
            local previous=ap.library.entries[action.index]
            local ok,why=ap.library:change(operation,action.index,entry)
            if not ok then logOperationIssue(self,"flight","destination library",why) end
            -- A rename carries linked waypoints; a delete keeps them in the route, unlinked.
            if ok and previous and (operation=="rename" or operation=="delete") then
                local renamed=nil
                if operation=="rename" then renamed={name=entry.name,x=previous.x,z=previous.z,altitude=previous.altitude,cruiseSpeed=previous.cruiseSpeed} end
                local synced,reason=ap:syncLinked(previous.name,renamed)
                if not synced then logOperationIssue(self,"flight","linked waypoints",reason) end
            end
            return ok,why
        else
            local ok,why=ap:edit(io,self.controls,action,now)
            if not ok then logOperationIssue(self,"flight","autopilot configuration",why) end
            return ok,why
        end
    end
    if action.type=="cockpit_mode" and io.autopilot and io.autopilot.active then return false,"DISENGAGE AUTOPILOT BEFORE CHANGING MODES" end
    if action.type=="anchor_cancel" then
        if io.positionAnchor then io.positionAnchor:cancel(self.controls) end
        if io.thrust then io.thrust:stop(io,"ANCHOR RELEASED") end
        return true,"ANCHOR RELEASED"
    end
    if action.type=="anchor_engage" then
        if io.autopilot and io.autopilot.active then return false,"DISENGAGE AUTOPILOT BEFORE ENGAGING ANCHOR" end
        if self.emergency.latched or self.shutdownJob or (self.restart and (self.restart.job or self.restart.saved)) then
            return false,"SYSTEMS STOP / RESTART IN PROGRESS"
        end
        if not io.thrust or (io.config.thrust or {}).enabled~=true then return false,"ENABLE PROPULSION FIRST" end
        local ready,why=io.thrust:activationReady(io,now,self.controls)
        if not ready then logOperationIssue(self,"flight","anchor engage",why);return false,why end
        io.positionAnchor=io.positionAnchor or Anchor.new(io.config)
        local ok,reason=io.positionAnchor:engage(io,now,nil,self.controls)
        if not ok then logOperationIssue(self,"flight","anchor engage",reason) end
        return ok,reason
    end
    if action.type=="propulsion_disable" then
        if io.autopilot then io.autopilot:cancel(io,self.controls,"PROPULSION DISABLED",false) end
        if io.positionAnchor then io.positionAnchor:cancel(self.controls,"PROPULSION DISABLED") end
        if not io.thrust then return false,"PROPULSION CONTROLLER UNAVAILABLE" end
        local accepted,reason=io.thrust:setEnabled(io,now,self.controls,false,self.storage,self.settingsDependencies)
        if not accepted then logOperationIssue(self,"flight","propulsion disable",reason) end
        return accepted,reason
    end
    if action.type=="emergency_kill_lift" then
        if io.autopilot then io.autopilot:cancel(io,self.controls,"KILL LIFT",false) end
        if io.positionAnchor then io.positionAnchor:cancel(self.controls,"KILL LIFT") end
        if self.restart then self.restart:cancel("RESTART CANCELLED BY KILL LIFT") end
        return self:emergencyKillLift(io,now)
    end
    if action.type=="disarm_lift_kill" then return self:disarmLiftKill(io,now) end
    if self.emergency.latched and action.type~="restart_systems" and action.type~="setting_update" and
        action.type~="manual_trim_adjust" and action.type~="manual_trim_reset" then
        return false,"EMERGENCY LIFT KILL LATCHED; DISARM KILL FIRST"
    end
    if action.type=="systems_stop" then return self:shutdownReview(io,now) end
    if action.type=="systems_stop_cancel" then
        if not self.stopReview then return false,"NO STOP REVIEW TO CANCEL" end
        self.stopReview=nil;self:cancelLateral(false);return true,"STOP CANCELLED"
    end
    if action.type=="systems_stop_confirm" then
        local accepted,reason=self:confirmShutdown(io,action,now)
        if accepted and io.autopilot then io.autopilot:cancel(io,self.controls,"STOP SYSTEMS",false) end
        if accepted and io.positionAnchor then io.positionAnchor:cancel(self.controls,"STOP SYSTEMS") end
        if accepted and self.restart then self.restart:cancel("RESTART CANCELLED BY STOP SYSTEMS") end
        return accepted,reason
    end
    local routeRequired=action.type=="recover_systems" or action.type=="start_systems" or action.type=="restart_systems" or action.type=="altitude_engage" or
        action.type=="vent_startup" or action.type=="cockpit_mode" or
        action.type=="tuning_confirm" or action.type=="tuning_start" or
        action.type=="maintenance_restart" or action.type=="maintenance_recheck" or action.type=="maintenance_probe_cycle" or
        action.type=="manual_trim_adjust" or action.type=="manual_trim_reset"
    if routeRequired then
        local allowed,why=routeAuthority(io,"CORE IDENTITY UNVERIFIED",true)
        if not allowed then return false,why end
    end
    if self.shutdownJob then return false,"SHUTDOWN IN PROGRESS" end
    -- Assembly gate: anything that could create lift, thrust or cockpit
    -- authority is refused. Stops, cancels, settings and lift-computer
    -- maintenance stay available on a disassembled vessel.
    if ASSEMBLY_GATED[action.type] and not (action.type=="restart_systems" and self.emergency.latched) then
        local assembled,why=Flight.assemblyGate(io,now)
        if not assembled then return false,why end
    end
    if action.type=="manual_trim_adjust" or action.type=="manual_trim_reset" then
        return self:manualTrimRequest(io,action,now)
    end
    if action.type=="recover_systems" then return self:recoverSystems(io,now) end
    if action.type=="level_cancel" then
        local run=self.systems.run
        if not run or not run.forceLevel then return false,"LEVELING NOT ACTIVE" end
        run.cancelLevel=true
        return true,"CANCELLING LEVELING"
    end
    if action.type=="level_reset" then return self:resetLeveling(io,now) end
    if action.type=="restart_systems" then
        if not self.restart then return false,"SYSTEMS RESTART UNAVAILABLE" end
        if self.emergency.disarmJob then return false,"DISARM KILL IN PROGRESS" end
        local accepted,reason=self.restart:request(self,io,now)
        if not accepted then logOperationIssue(self,"flight","restart",reason) end
        return accepted,reason
    end
    if action.type=="propulsion_enable" then
        if not io.thrust then return false,"PROPULSION CONTROLLER UNAVAILABLE" end
        io.systemsReady=self.systems.run~=nil and self.systems.run.phase=="READY"
        local accepted,reason=io.thrust:setEnabled(io,now,self.controls,true,self.storage,self.settingsDependencies)
        if not accepted then logOperationIssue(self,"flight","propulsion enable",reason) end
        return accepted,reason
    end
    if action.type=="maintenance_probe_cycle" then return self:maintenanceRequest(io,action,now) end
    if self.systems.run then
        if action.type=="altitude_disengage" then return self:shutdownReview(io,now) end
        if action.type=="start_systems" then return false,"START SYSTEMS ALREADY ACTIVE" end
        if action.type=="cockpit_mode" and self.controls then
        return requestCockpitMode(self,io,action,now)
    end
        if action.type=="setting_update" and self.systems.run.phase=="READY" then
            return self:setting(io,action,now)
        end
        return false,"START SYSTEMS SEQUENCE ACTIVE"
    end
    if action.type=="start_systems" then
        local callOk,started,reason=pcall(self.startSystems,self,io,now)
        if not callOk then
            reason="START SYSTEMS ERROR: "..tostring(started);started=false
            logOperationIssue(self,"flight","systems",reason)
        end
        if started then self:cancelLateral(false) end
        if not callOk then return false,reason end
        return started,reason
    end
    if type(action.type)=="string" and action.type:match("^tuning_") then return self:tuningRequest(io,action,now) end
    if self.tuning.run and action.type=="altitude_disengage" then return self:tuningRequest(io,{type="tuning_stop"},now) end
    if self.tuning.run then return false,"PID TUNING IN PROGRESS" end
    if action.type=="setting_update" then return self:setting(io,action,now) end
    if type(action.type)=="string" and action.type:match("^maintenance_") then return self:maintenanceRequest(io,action,now) end
    if self.maintenance.job and action.type~="altitude_disengage" then return false,"LIFT MAINTENANCE IN PROGRESS" end
    if action.type=="cockpit_mode" and self.controls then
        return requestCockpitMode(self,io,action,now)
    end
    if action.type=="vent_startup" then return false,"USE START SYSTEMS" end
    if action.type=="altitude_disengage" then self:stop(); return true end
    if action.type=="altitude_engage" then return self:engage(io,now) end
    return false,"FLIGHT ACTION UNAVAILABLE"
end
-- Section: Flight lifecycle | Operator actions, runtime gates and cached presentation.
-- START SYSTEMS is an explicit, session-limited route from an idle vessel to
-- an altitude hold. The controller uses measured balloon lift and vessel
-- weight; ceiling slew is only a safety limit and does not assume a gas/lift
-- conversion factor.
Flight._systemsProjectedClimbDistance=Vertical._systemsProjectedClimbDistance
Flight._systemsProjectedSupportRatio=Vertical._systemsProjectedSupportRatio
local SYSTEMS_ACK_TIMEOUT_SECONDS=Vertical.SYSTEMS_ACK_TIMEOUT_SECONDS
local SYSTEMS_MAX_SLEW_CATCHUP_SECONDS=Vertical.SYSTEMS_MAX_SLEW_CATCHUP_SECONDS
local startupLookaheadSeconds=Vertical.startupLookaheadSeconds
local systemsStartupNominalSpeed=Vertical.systemsStartupNominalSpeed
local systemsStartupSpeedLimit=Vertical.systemsStartupSpeedLimit
local systemsStartupAcceleration=Vertical.systemsStartupAcceleration
local SYSTEMS_PROBE_RENEW_SECONDS=5
local SYSTEMS_LIFT_PROGRESS_EPSILON=Dynamics.SYSTEMS_LIFT_PROGRESS_EPSILON
-- A separate lower threshold marks response onset. The larger progress epsilon
-- is for stall detection; using it to time plant lag includes the startup
-- ceiling ramp and can mistake actuator excitation time for envelope delay.
local SYSTEMS_RECOVERY_RETRY_SECONDS=1.5
local SYSTEMS_SAMPLE_GAP_SECONDS=3
local LAUNCH_LEVEL_CLEARANCE_BLOCKS=1
local SYSTEMS_ENVELOPE_TIMEOUT_SECONDS=120
local SYSTEMS_FULL_BOILER_EFFICIENCY=Dynamics.SYSTEMS_FULL_BOILER_EFFICIENCY
-- Startup boiler gate: START SYSTEMS waits this long for every bulk vent
-- boiler to reach 100%. After the wait it continues with a warning when every
-- boiler reads at least the minimum, and refuses the start when any boiler is
-- below the minimum or cannot be read.
local SYSTEMS_BOILER_WAIT_SECONDS=120
local SYSTEMS_BOILER_MINIMUM_EFFICIENCY=0.10
-- Keep the first ceiling steps small while the envelope is still near its
-- floor. Measured support and vessel response earn the faster existing rates.
-- Preserve the proven feedback slew when reducing ceilings. A faster release
-- caused repeated over-correction in the delayed-fill model and did not
-- remove lift already accumulated in the envelope.
local function systemsBulkTargetsChanged(targets,previous,nodes)
    if type(previous)~="table" then return true end
    for _,q in ipairs(QUADS) do
        for name,provider in pairs(nodes and nodes[q] and nodes[q].providers or {}) do
            if provider.controlRole=="bulk" then
                local nextValue=targets and targets[q] and targets[q][name]
                local oldValue=previous[q] and previous[q][name]
                if nextValue~=oldValue then return true end
            end
        end
    end
    return false
end
local copyMaps=LiftModel.copyMaps
-- Summary: Validate live provider capacity for the current or requested altitude.
function Flight:balancedLiftModel(io,targetY,now)
    return LiftModel.capacity(self.config,io,targetY,now)
end

-- Summary: Cap requested target maps using the verified capacity model.
function Flight:capBalancedTargets(io,maps,model)
    return LiftModel.capTargets(self.config,io,maps,model)
end

local function systemsProviderTargetTotals(io,maps)
    local totals={}
    for _,q in ipairs(QUADS) do
        local total=0
        for name,provider in pairs(io.nodes[q].providers or {}) do
            if provider.controlRole=="bulk" or provider.controlRole=="fine" then
                local amount=maps[q] and maps[q][name]
                if not finite(amount) then return nil,q.." INITIAL GAS TARGET MAP INCOMPLETE" end
                total=total+amount
            end
        end
        totals[q]=total
    end
    return totals
end

-- Summary: Allocate a chamber's initial gas request across its permitted providers.
local function distributeInitialGasTotal(entries,total)
    local result={};local minimum=0
    table.sort(entries,function(a,b) return a.name<b.name end)
    for _,entry in ipairs(entries) do result[entry.name]=entry.floor;minimum=minimum+entry.floor end
    local remaining=total-minimum
    if remaining<0 then return nil,"INITIAL GAS TARGET BELOW PROVIDER FLOORS" end
    while remaining>0 do
        local active={}
        for _,entry in ipairs(entries) do
            if result[entry.name]<entry.maximum then active[#active+1]=entry end
        end
        if #active==0 then break end
        table.sort(active,function(a,b)
            local av,bv=result[a.name],result[b.name]
            if av==bv then return a.name<b.name end
            return av<bv
        end)
        local lowest=result[active[1].name]
        local group={}
        local nextLevel=math.huge
        for _,entry in ipairs(active) do
            local amount=result[entry.name]
            if amount==lowest then
                group[#group+1]=entry
                nextLevel=math.min(nextLevel,entry.maximum)
            elseif amount>lowest then
                nextLevel=math.min(nextLevel,amount)
            end
        end
        if #group==0 or not finite(nextLevel) or nextLevel<=lowest then break end
        local share=math.floor(remaining/#group)
        if share<=0 then
            for i=1,math.min(remaining,#group) do
                result[group[i].name]=result[group[i].name]+1
            end
            remaining=0
        else
            local increment=math.min(share,nextLevel-lowest)
            if increment<=0 then break end
            for _,entry in ipairs(group) do result[entry.name]=result[entry.name]+increment end
            remaining=remaining-increment*#group
        end
    end
    return result,remaining
end

-- Summary: Calculate initial fill targets from configured gas demand and verified capacity.
function Flight:systemsStartupGasSeedTargets(io,maps,model,startupState)
    local requested=self.config.startup_gas_target_m3_per_chamber
    if not finite(requested) or requested<0 then requested=0 end
    local info={requestedM3PerChamber=requested,unit="m3/chamber",
        targetBasis="sum of provider target ceilings; not measured gas volume",
        limited=false,seeded=false,status=requested>0 and "PENDING" or "DISABLED"}
    if requested<=0 then return copyMaps(maps),info end
    if type(model)~="table" or (model.phase~="READY" and model.phase~="LIMITED") or
        not finite(model.rawPerQuadrantMaximum) then
        return nil,info,"WAITING FOR VERIFIED BALANCED CAPACITY"
    end
    local entriesByQ={};local minimumTotal=0;local maximumTotal=math.huge
    for _,q in ipairs(QUADS) do
        local node=io.nodes and io.nodes[q]
        if type(node)~="table" then return nil,info,q.." INITIAL GAS NODE UNAVAILABLE" end
        local fineProvider=nil;local fineTarget=nil;local bulkEntries={};local bulkFloor=0;local bulkMax=0
        local steamStrength=nil
        for name,provider in pairs(node.providers or {}) do
            if provider.controlRole=="fine" then
                if fineProvider then return nil,info,q.." HAS MULTIPLE FINE PROVIDERS" end
                fineProvider=provider;fineTarget=maps[q] and maps[q][name]
            elseif provider.controlRole=="bulk" then
                if provider.gasTypeValid~=true or provider.gasType~="steam" then
                    return nil,info,q.." BULK STEAM TYPE NOT VERIFIED"
                end
                local strength=self.config.verified_gas_lift_strengths and
                    self.config.verified_gas_lift_strengths[provider.gasType]
                local floor=provider.minimumNonzeroTarget or provider.minTarget
                if not finite(strength) or strength<=0 or not finite(floor) or floor<1 or
                    not finite(provider.maxTarget) or provider.maxTarget<floor then
                    return nil,info,q.." BULK PROVIDER LIMITS / STRENGTH UNAVAILABLE"
                end
                if steamStrength and math.abs(steamStrength-strength)>1e-9 then
                    return nil,info,q.." STEAM STRENGTH READBACK IS INCONSISTENT"
                end
                steamStrength=strength;bulkFloor=bulkFloor+floor;bulkMax=bulkMax+provider.maxTarget
                bulkEntries[#bulkEntries+1]={name=name,floor=floor,maximum=provider.maxTarget}
            end
        end
        if #bulkEntries~=steamCount(node) or not fineProvider or not finite(fineTarget) or fineTarget<0 or
            not finite(fineProvider.maxTarget) or fineTarget>fineProvider.maxTarget then
            return nil,info,q.." STARTUP GAS PROVIDER MAP INVALID"
        end
        local fineStrength=fineProvider.gasTypeValid and self.config.verified_gas_lift_strengths and
            self.config.verified_gas_lift_strengths[fineProvider.gasType]
        if not finite(fineStrength) or fineStrength<=0 then
            return nil,info,q.." FINE PROVIDER STRENGTH UNAVAILABLE"
        end
        local fineFloor=fineTarget>0 and (fineProvider.minimumNonzeroTarget or fineProvider.minTarget or 0) or 0
        if fineTarget<fineFloor then return nil,info,q.." FINE TARGET BELOW PROVIDER FLOOR" end
        local rawForBulk=model.rawPerQuadrantMaximum-fineTarget*fineStrength
        local capacityBulk=math.floor(math.max(0,rawForBulk)/steamStrength+1e-9)
        local allowedBulk=math.min(bulkMax,capacityBulk)
        local lowTotal=fineTarget+bulkFloor
        local highTotal=fineTarget+allowedBulk
        if highTotal<lowTotal then return nil,info,q.." BALANCED CAPACITY IS BELOW PROVIDER FLOORS" end
        minimumTotal=math.max(minimumTotal,lowTotal)
        maximumTotal=math.min(maximumTotal,highTotal)
        entriesByQ[q]={fineTarget=fineTarget,fineStrength=fineStrength,
            steamStrength=steamStrength,bulkEntries=bulkEntries}
    end
    if maximumTotal<minimumTotal then return nil,info,"NO COMMON STARTUP GAS TARGET FITS ALL QUADRANTS" end
    local effective=clamp(requested,minimumTotal,maximumTotal)
    if effective~=requested then
        info.limited=true
        if requested<minimumTotal then
            info.limitReason="PROVIDER FLOORS REQUIRE AT LEAST "..tostring(minimumTotal).." m3/chamber"
        else
            info.limitReason="WEAKEST VERIFIED PROVIDER / BALANCED CAPACITY LIMITS TARGET TO "..
                tostring(maximumTotal).." m3/chamber"
        end
    end
    if type(startupState)=="table" then
        local vessel=io.vessel or {}
        local gravity=vessel.environment and vessel.environment.gravity and math.abs(vessel.environment.gravity.y)
        local pressure=airPressure(vessel)
        if not finite(vessel.mass) or vessel.mass<=0 or not finite(gravity) or gravity<=0 or not pressure or
            not finite(vessel.altitude) or not finite(vessel.verticalSpeed) or not finite(startupState.target) then
            return nil,info,"INITIAL GAS SEED ALTITUDE DEMAND INPUTS UNAVAILABLE"
        end
        local network=io.config and io.config.network or {}
        local sampleSeconds=finite(network.sample_interval_seconds) and network.sample_interval_seconds or 0.5
        local ackWait=math.max(finite(startupState.lastAckWaitSeconds) and startupState.lastAckWaitSeconds or 0,
            finite(network.commission_ack_seconds) and network.commission_ack_seconds or 0)
        local acceleration=systemsStartupAcceleration(self.config,startupState.responseLagSeconds,
            (startupState.dynamics or {}).sampleSeconds or sampleSeconds,ackWait)
        local remaining=startupState.target-vessel.altitude
        local maxSpeed=systemsStartupNominalSpeed(self.config)
        local desiredSpeed=clamp(remaining/startupLookaheadSeconds(self.config),-maxSpeed,maxSpeed)
        if remaining>0 then
            desiredSpeed=math.min(desiredSpeed,math.sqrt(2*acceleration*remaining))
        end
        local speedHorizon=startupLookaheadSeconds(self.config)
        local requestedAcceleration=clamp((desiredSpeed-vessel.verticalSpeed)/speedHorizon,
            -acceleration,acceleration)
        local dynamics=startupState.dynamics or {}
        local drag=finite(dynamics.verticalDragEstimate) and math.max(0,dynamics.verticalDragEstimate) or 0
        local supportDemand=math.max(0,1+(drag*vessel.verticalSpeed+requestedAcceleration)/gravity)
        local demandCap=math.huge
        for _,q in ipairs(QUADS) do
            local qInfo=entriesByQ[q]
            local rawRequired=vessel.mass*supportDemand/(4*pressure)
            local bulkRequired=math.floor(math.max(0,rawRequired-qInfo.fineTarget*qInfo.fineStrength)/
                qInfo.steamStrength+1e-9)
            demandCap=math.min(demandCap,qInfo.fineTarget+bulkRequired)
        end
        info.altitudeDemandSupportRatio=supportDemand
        info.altitudeDemandMaximumM3PerChamber=demandCap
        info.altitudeDemandAccelerationLimit=acceleration
        if effective>demandCap then
            effective=math.max(minimumTotal,demandCap)
            info.limited=true;info.altitudeLimited=true
            info.limitReason="STARTUP ALTITUDE / VERTICAL-SPEED DEMAND LIMITS INITIAL TARGET TO "..
                tostring(effective).." m3/chamber"
        end
    end
    local result=copyMaps(maps)
    for _,q in ipairs(QUADS) do
        local qInfo=entriesByQ[q]
        local allocated,remaining=distributeInitialGasTotal(qInfo.bulkEntries,effective-qInfo.fineTarget)
        if not allocated or remaining~=0 then
            return nil,info,q.." COULD NOT DISTRIBUTE INITIAL GAS TARGET WITHIN PROVIDER LIMITS"
        end
        for name,value in pairs(allocated) do result[q][name]=value end
    end
    info.effectiveRequestedM3PerChamber=effective
    return result,info
end

-- Once a configured seed has handed control to the acquisition PID, keep each
-- commanded chamber map inside the support ratio the measured controller has
-- requested. The seed is only an initial ceiling; it must not be treated as a
-- minimum while delayed gas is still entering the envelope.
-- Summary: Limit startup fill targets against the measured support envelope.
local capSeededStartupSupportTargets=LiftModel.capSeededSupport
-- Summary: Check requested chamber targets against the balanced capacity model.
function Flight:balancedTargetsFit(io,maps,now,targetY)
    local model,reason=self:balancedLiftModel(io,targetY,now)
    if model.phase=="UNAVAILABLE" or model.phase=="INFEASIBLE" then
        return false,reason or model.reason or "BALANCED LIFT CAPACITY UNAVAILABLE"
    end
    local capped,capReason=self:capBalancedTargets(io,maps,model)
    if not capped then return false,capReason or "BALANCED LIFT CAPACITY LIMIT UNAVAILABLE" end
    for _,q in ipairs(QUADS) do
        for name,value in pairs(maps[q] or {}) do
            if capped[q][name]~=value then
                return false,q.." LIFT CAP LIMIT: TUNING CEILING WOULD EXCEED BALANCED MAXIMUM"
            end
        end
    end
    return true,nil,model
end

-- Section: Flight lifecycle | Operator actions, runtime gates and cached presentation.
-- Summary: Recognize target maps at the configured provider floors and fine-provider state.
function Flight:isFloorOnlyTargets(io,maps,parkFine,preserveExistingFine,allowTrimBaseline)
    if type(maps)~="table" then return false end
    for _,q in ipairs(QUADS) do
        local node=io.nodes and io.nodes[q]
        local targets=maps[q]
        if type(node)~="table" or type(targets)~="table" then return false end
        for name,provider in pairs(node.providers or {}) do
            local value=targets[name]
            if provider.controlRole=="bulk" then
                if value~=(provider.minimumNonzeroTarget or 50) then return false end
            elseif provider.controlRole=="fine" then
                local wanted=parkFine and 0 or (preserveExistingFine and provider.targetAmount or
                    (provider.minimumNonzeroTarget or 5))
                local neutralTrimBaseline
                if allowTrimBaseline then
                    local floor=math.max(5,provider.minimumNonzeroTarget or 5)
                    local authority=finite(self.config.max_trim_ceiling_change) and
                        math.max(0,self.config.max_trim_ceiling_change) or 25
                    neutralTrimBaseline=math.min(provider.maxTarget,math.ceil(floor+authority))
                end
                if value~=wanted and not (parkFine and neutralTrimBaseline and value==neutralTrimBaseline) then
                    return false
                end
            else return false end
        end
    end
    return true
end

-- Section: Systems control | Startup, measured dynamics and bounded provider demand.
-- Summary: Resolve and validate the selected startup altitude.
function Flight:systemsTarget(io)
    local c=self.config
    local minimum,maximum=c and c.minimum_world_y,c and c.altitude_ceiling
    if not finite(minimum) or not finite(maximum) or minimum>=maximum then return nil,"ALTITUDE LIMITS INVALID" end
    local selected=self.controls and self.controls.targets and self.controls.targets.altitude
    if finite(selected) and selected>=minimum and selected<=maximum then return selected,"SELECTED ALTITUDE" end
    return minimum,"MINIMUM ALTITUDE FALLBACK"
end
-- Summary: Check the configured cockpit source and its input sample deadline.
local function systemsInputsReady(controls,io,now,stale)
    if controls then return controls:usable(io,now) end
    local inputs=io.inputs
    return inputs and inputs.valid==true and freshAt(now,inputs.at,stale) and type(inputs.raw)=="table"
end

-- Summary: Validate the inputs and bindings needed to begin systems operation.
function Flight:systemsPreflight(io,now)
    local powerReason=Thrust.powerBlockReason(io,now)
    if powerReason then return nil,powerReason end
    if not self.config or not self.vertical.outer or not self.vertical.inner then return nil,"SYSTEMS FLIGHT CONTROL CONFIGURATION UNAVAILABLE" end
    local c=self.config
    if self.tuning.run or self.tuning.review then return nil,"PID TUNING IN PROGRESS" end
    if self.maintenance.job then return nil,"LIFT MAINTENANCE IN PROGRESS" end
    if self.enabled then return nil,"ALTITUDE CONTROL ALREADY ENGAGED" end
    local stale=io.config.network.sensor_stale_seconds
    local v=io.vessel
    if not v or v.valid~=true or type(v.uuid)~="string" or v.uuid=="" or
        not freshAt(now,v.at,stale) or not finite(v.altitude) or not finite(v.verticalSpeed) then
        return nil,"VESSEL ALTITUDE / VERTICAL SPEED UNAVAILABLE"
    end
    local gravity=v.environment and v.environment.gravity
    if not finite(v.mass) or v.mass<=0 or not gravity or not finite(gravity.y) or gravity.y>=0 then
        return nil,"VESSEL MASS / GRAVITY UNAVAILABLE"
    end
    if not airPressure(v) then return nil,"VESSEL AIR PRESSURE UNAVAILABLE" end
    if v.altitude+LAUNCH_LEVEL_CLEARANCE_BLOCKS>c.altitude_ceiling and not self:systemsAirborneAtStart(io) then
        return nil,"INSUFFICIENT CLEARANCE BELOW ALTITUDE CEILING"
    end
    local inputFresh,inputReason=systemsInputsReady(self.controls,io,now,stale)
    if not inputFresh then return nil,inputReason or "COCKPIT INPUTS STALE" end
    if type(io.sendSystemsCommand)~="function" or type(io.sendSystemsStop)~="function" then
        return nil,"SYSTEMS COMMAND INTERFACE UNAVAILABLE"
    end
    local target,targetReason=self:systemsTarget(io)
    if not target then return nil,targetReason end
    local maps,controlTargets,boots,roles,limits={},{},{},{},{}
    local retainedBulk={}
    local bindingFingerprints,bindingGenerations,acceptedBootGenerations,nodeIDs={},{},{},{}
    for _,q in ipairs(QUADS) do
        local n=io.nodes[q]
        if not n or not io:nodeFresh(q,now) or type(n.boot)~="string" or n.boot=="" then
            return nil,"WAITING FOR LIFT NODE "..q
        end
        if n.systemsStartReady~=true then
            return nil,q.." SYSTEMS RECEIVER UNAVAILABLE"
        end
        if n.armed==true or n.operationBusy==true then return nil,q.." LIFT CONTROLLER ALREADY OPERATING" end
        if type(n.providers)~="table" then return nil,q.." PROVIDER INTERFACES UNAVAILABLE" end
        local bulk,fine=0,0;maps[q]={};controlTargets[q]={};roles[q]={};limits[q]={};boots[q]=n.boot
        nodeIDs[q]=n.id
        if n.bindingFingerprintValid==true and boundedBindingFingerprint(n.bindingFingerprint) then
            bindingFingerprints[q]=n.bindingFingerprint
        end
        if finite(n.bindingGeneration) and n.bindingGeneration%1==0 and
            n.bindingGeneration>=0 and n.bindingGeneration<=2147483647 then
            bindingGenerations[q]=n.bindingGeneration
        end
        if finite(n.acceptedBootGeneration) and n.acceptedBootGeneration%1==0 and
            n.acceptedBootGeneration>=1 and n.acceptedBootGeneration<=2147483647 then
            acceptedBootGenerations[q]=n.acceptedBootGeneration
        end
        for name,p in pairs(n.providers) do
            if not p.present or not p.writable or p.targetValid~=true or not finite(p.targetAmount) or
                p.signalValid~=true or not finite(p.signalStrength) or not finite(p.maxTarget) then
                return nil,q.." START SYSTEMS PROVIDER INTERFACE INVALID"
            end
            if p.controlRole=="bulk" then
                bulk=bulk+1
                local floor=p.minimumNonzeroTarget or 50
                if not finite(floor) or floor<1 or p.maxTarget<floor then return nil,q.." VENT CEILING BOUNDS INVALID" end
                if p.targetAmount<0 or p.targetAmount>p.maxTarget then return nil,q.." VENT CEILING READBACK INVALID" end
                if p.signalStrength>0 and p.targetAmount<floor then
                    return nil,q.." ACTIVE VENT CEILING INVALID"
                end
                maps[q][name]=p.targetAmount
                -- Inactive vents enter the control lease at the known minimum.
                -- Seed airborne START SYSTEMS from each active vent's current ceiling.
                if p.signalStrength>0 and p.targetAmount>floor then
                    controlTargets[q][name]=p.targetAmount
                    retainedBulk[q]=retainedBulk[q] or {}
                    retainedBulk[q][name]=p.targetAmount
                else
                    controlTargets[q][name]=floor
                end
                roles[q][name]="bulk";limits[q][name]={minimum=floor,maximum=p.maxTarget}
            elseif p.controlRole=="fine" then
                fine=fine+1
                local floor=math.max(5,p.minimumNonzeroTarget or 5)
                if p.targetAmount<0 or p.targetAmount>p.maxTarget then return nil,q.." PROBE CEILING READBACK INVALID" end
                local value=p.signalStrength==0 and floor or math.max(p.targetAmount,floor)
                if p.signalStrength>0 and p.targetAmount<floor then return nil,q.." ACTIVE PROBE CEILING INVALID" end
                if p.maxTarget<floor or value>p.maxTarget then return nil,q.." PROBE CEILING BOUNDS INVALID" end
                maps[q][name]=math.ceil(value)
                -- Keep the trim burner on a low, symmetric baseline during
                -- acquisition. Starting exactly at its floor leaves no room
                -- for negative pitch/roll corrections. The existing trim cap
                -- remains the authority limit in both directions.
                local trimAuthority=finite(c.max_trim_ceiling_change) and
                    math.max(0,c.max_trim_ceiling_change) or 25
                controlTargets[q][name]=math.min(p.maxTarget,math.ceil(floor+trimAuthority))
                roles[q][name]="fine";limits[q][name]={minimum=floor,maximum=p.maxTarget}
            else return nil,q.." PROVIDER ROLE UNVERIFIED" end
        end
        if bulk~=steamCount(n) or fine~=1 then return nil,q.." EXPECTED CONFIGURED BULK VENTS AND ONE PROBE" end
    end
    return {probeTargets=maps,controlTargets=controlTargets,retainedBulk=retainedBulk,boots=boots,roles=roles,limits=limits,target=target,targetReason=targetReason,
        uuid=v.uuid,fingerprint=io.hardwareFingerprint,bindingFingerprints=bindingFingerprints,
        bindingGenerations=bindingGenerations,acceptedBootGenerations=acceptedBootGenerations,
        nodeIDs=nodeIDs,coreSession=io.session,coreID=io.localID}
end
-- Summary: Revalidate the active run's observations, identities and configured provider boundaries.
function Flight:systemsGuard(io,now,s,allowInactiveLease,skipTargetMatch)
    local stale=io.config.network.sensor_stale_seconds
    local v=io.vessel
    local vesselState,vesselReason=TelemetryRecovery.vesselState(io,s,now)
    if vesselState~="trusted" then return false,vesselReason end
    -- Elapsed acquisition time is diagnostic, not a reason to revoke airborne
    -- control. Keep the same targets, PID history and leveling authority.
    s.acquisitionOverdue=s.phase~="READY" and finite(s.startedAt) and
        finite(s.acquisitionTimeout) and now-s.startedAt>s.acquisitionTimeout or false
    -- Startup gets its own nominal command speed and hard transient limit.
    -- Ordinary hover keeps the existing flight limit. A legacy config without
    -- the startup fields retains the old max+1 guard.
    local speedLimit=(self.config.max_vertical_speed or 1)+1
    local speedFault=v.verticalSpeed>speedLimit or
        (s.phase=="READY" and v.verticalSpeed< -speedLimit)
    if s.phase=="MAIN_LIFT" then
        speedLimit=systemsStartupSpeedLimit(self.config)
        speedFault=math.abs(v.verticalSpeed)>speedLimit
    end
    if speedFault then
        return false,"VERTICAL SPEED LIMIT EXCEEDED",{
            target=s.target,actualWorldY=v.altitude,verticalSpeed=v.verticalSpeed,
            verticalSpeedLimit=speedLimit}
    end
    local gravity=v.environment and v.environment.gravity
    if not finite(v.mass) or not gravity or not finite(gravity.y) then
        return false,"VESSEL MASS / GRAVITY UNAVAILABLE"
    end
    if v.mass<=0 or gravity.y>=0 then return false,"VESSEL MASS / GRAVITY INVALID" end
    local pressure=v.environment and v.environment.airPressure
    if not finite(pressure) then return false,"VESSEL AIR PRESSURE UNAVAILABLE" end
    if pressure<=0 then return false,"VESSEL AIR PRESSURE INVALID" end
    if io.hardwareFingerprint~=s.fingerprint then return false,"CORE SENSOR BINDINGS CHANGED" end
    local good,reason=systemsInputsReady(self.controls,io,now,stale)
    if not good then return false,reason or "COCKPIT INPUTS STALE" end
    for _,q in ipairs(QUADS) do
        local n=io.nodes[q]
        if not n or not io:nodeFresh(q,now) then return false,q.." LIFT TELEMETRY STALE" end
        if s.bindingFingerprints and s.bindingFingerprints[q] then
            if n.bindingFingerprintValid~=true or not boundedBindingFingerprint(n.bindingFingerprint) then
                return false,q.." LIFT BINDING DATA UNAVAILABLE"
            end
            if n.bindingFingerprint~=s.bindingFingerprints[q] then
                return false,q.." LIFT HARDWARE BINDINGS CHANGED"
            end
        end
        if n.boot~=s.boots[q] then
            if not s.telemetryRecovery then return false,q.." LIFT BOOT CHANGED" end
            local state,bootReason=TelemetryRecovery.nodeBootState(io,s,q,now,self)
            if state=="wait" then return false,q.." "..tostring(bootReason) end
            if state~="trusted" then return false,bootReason or q.." LIFT BOOT CHANGED" end
        end
        local count=0
        for name,p in pairs(n.providers or {}) do
            count=count+1
            local expectedRole=s.providerRoles[q][name]
            local bound=s.providerLimits[q][name]
            if not expectedRole or not bound or p.controlRole~=expectedRole then
                return false,q.." PROVIDER ALLOWLIST CHANGED"
            end
            if p.presenceValid==false or (p.presenceValid==nil and p.present~=true) then
                return false,q.." PROVIDER "..name.." PRESENCE READBACK UNAVAILABLE"
            end
            if p.present~=true then return false,q.." PROVIDER "..name.." CONFIRMED MISSING OR WRONG TYPE" end
            if p.writableValid==false or (p.writableValid==nil and p.writable~=true) then
                return false,q.." PROVIDER "..name.." WRITE INTERFACE READBACK UNAVAILABLE"
            end
            if p.writable~=true then return false,q.." PROVIDER "..name.." CONFIRMED NOT WRITABLE" end
            if p.targetValid~=true or not finite(p.targetAmount) then
                return false,q.." PROVIDER "..name.." CEILING READBACK UNAVAILABLE"
            end
            if p.signalValid~=true or not finite(p.signalStrength) then
                return false,q.." PROVIDER "..name.." ACTIVATION SIGNAL READBACK UNAVAILABLE"
            end
            if not finite(p.maxTarget) or
                (p.minimumNonzeroTarget~=nil and not finite(p.minimumNonzeroTarget)) then
                return false,q.." PROVIDER "..name.." LIMIT READBACK UNAVAILABLE"
            end
            if p.maxTarget~=bound.maximum or (p.minimumNonzeroTarget or bound.minimum)~=bound.minimum then
                return false,q.." PROVIDER ALLOWLIST CHANGED"
            end
            if not skipTargetMatch and not (s.pending and s.pending[q]) then
                local expectedTargets=s.currentTargets and s.currentTargets[q] or s.probeTargets[q]
                local expected=expectedTargets and expectedTargets[name]
                local parkedFine=expected==0 and expectedRole=="fine" and p.signalStrength==0 and
                    p.targetAmount==bound.minimum
                if expected~=nil and p.targetAmount~=expected and not parkedFine then
                    return false,q.." PROVIDER CEILING CHANGED"
                end
            end
        end
        if count~=steamCount(n)+1 then return false,q.." PROVIDER ALLOWLIST CHANGED" end
    end
    if (s.phase=="MAIN_LIFT" or s.phase=="READY") then
        local live,liveReason=self:systemsEnvelopeReady(io,false,not allowInactiveLease,allowInactiveLease)
        if not live then return false,liveReason or "BALLOON / PROVIDER TELEMETRY LOST" end
    end
    return true
end
-- The trim probe burner is the decisive balloon check: when it still sees a balloon, a vent without one points at the boiler.
-- Only the trim probe burner decides whether a balloon is attached. Vent readings are unreliable, so a vent fault
-- that the probe does not confirm points at the boiler.
-- Summary: Word a balloon attachment fault from the trim probe reading, sending vent faults to the boiler check.
function Flight:ventBalloonIssue(n,q,name)
    local b=n.balloon
    local probeName=b and type(b.source)=="string" and b.source
    local probe=probeName and n.providers and n.providers[probeName]
    local probeKnown=probe and probe.controlRole=="fine" and b.hasBalloonValid==true
    if probeKnown and b.hasBalloon==false then return q.." PROBE FAIL: CHECK BALLOON INTEGRITY" end
    if probeKnown then return q.." VENT "..name.." FAIL; CHECK BOILER" end
    local vent=n.providers and n.providers[name]
    if vent and vent.gasOutputValid~=true then return q.." VENT "..name.." LIFT FAIL; CHECK BOILER" end
    return "CHAMBER "..q.." UNCONFIRMED; CHECK PROBE; CHECK BOILER"
end
-- Summary: Check chamber envelope composition and lift observations for startup.
function Flight:systemsEnvelopeReady(io,requireProbeReady,requireLiveProviders,allowInactiveLease)
    for _,q in ipairs(QUADS) do
        local n=io.nodes[q]
        if requireProbeReady~=false and n.systemsProbeReady~=true then return false,q.." PROBE NOT ACKNOWLEDGED" end
        if not n.altitude or n.altitude.valid~=true or not finite(n.altitude.sensorWorldY) then return false,q.." ALTITUDE DATA UNAVAILABLE" end
        local b=n.balloon
        local source=b and type(b.source)=="string" and b.source or "representative provider"
        if not b then return false,q.." BALLOON STATUS UNAVAILABLE" end
        if b.hasBalloonValid~=true then return false,q.." PROVIDER "..source.." BALLOON ATTACHMENT READBACK UNAVAILABLE" end
        if b.hasBalloon~=true then return false,self:ventBalloonIssue(n,q,source) end
        if b.gasMixValid~=true or type(b.gasMix)~="table" then return false,q.." PROVIDER "..source.." BALLOON GAS MIX UNAVAILABLE" end
        if b.liftValid~=true or not finite(b.lift) then return false,q.." PROVIDER "..source.." BALLOON LIFT READBACK UNAVAILABLE" end
        if b.lift<=0 then return false,q.." PROVIDER "..source.." REPORTS NO POSITIVE BALLOON LIFT" end
        local bulk,fine,mixAvailable=0,0,false
        for _,amount in pairs(b.gasMix) do if finite(amount) and amount>0 then mixAvailable=true;break end end
        if not mixAvailable then return false,q.." PROVIDER "..source.." BALLOON GAS MIX HAS NO POSITIVE AMOUNT" end
        for name,p in pairs(n.providers or {}) do
            if p.presenceValid==false or (p.presenceValid==nil and p.present~=true) then return false,q.." PROVIDER "..name.." PRESENCE READBACK UNAVAILABLE" end
            if not p.present then return false,q.." PROVIDER "..name.." CONFIRMED MISSING OR WRONG TYPE" end
            if p.writableValid==false or (p.writableValid==nil and p.writable~=true) then return false,q.." PROVIDER "..name.." WRITE INTERFACE READBACK UNAVAILABLE" end
            if not p.writable then return false,q.." PROVIDER "..name.." CONFIRMED NOT WRITABLE" end
            if p.targetValid~=true then return false,q.." PROVIDER "..name.." CEILING READBACK UNAVAILABLE" end
            if p.signalValid~=true or not finite(p.signalStrength) then return false,q.." PROVIDER "..name.." ACTIVATION SIGNAL READBACK UNAVAILABLE" end
            if p.controlRole=="bulk" then
                bulk=bulk+1
                if requireLiveProviders and p.signalStrength~=15 then return false,q.." PROVIDER "..name.." ACTIVATION SIGNAL "..tostring(p.signalStrength).." (EXPECTED 15)" end
                if (requireLiveProviders or allowInactiveLease) and p.signalStrength>1 then
                    if not p.attachedValid then return false,q.." PROVIDER "..name.." BALLOON ATTACHMENT READBACK UNAVAILABLE" end
                    if not p.attached then return false,self:ventBalloonIssue(n,q,name) end
                    if not p.gasTypeValid or type(p.gasType)~="string" then return false,q.." PROVIDER "..name.." GAS TYPE READBACK UNAVAILABLE" end
                    if p.gasType~="steam" then return false,q.." PROVIDER "..name.." GAS TYPE "..p.gasType.." (EXPECTED steam)" end
                    if requireLiveProviders then
                        if p.activeSupported and not p.activeValid then return false,q.." PROVIDER "..name.." ACTIVITY READBACK UNAVAILABLE" end
                        if p.activeSupported and not p.active then return false,q.." PROVIDER "..name.." REPORTS INACTIVE" end
                    end
                end
            elseif p.controlRole=="fine" then
                fine=fine+1
                local floor=p.minimumNonzeroTarget or 5
                local parkedFine=requireLiveProviders and p.signalStrength==0 and
                    (p.targetAmount==0 or p.targetAmount==floor)
                if p.signalStrength>1 then
                if not p.attachedValid then return false,q.." PROVIDER "..name.." BALLOON ATTACHMENT READBACK UNAVAILABLE" end
                if not p.attached then return false,q.." PROBE FAIL: CHECK BALLOON INTEGRITY" end
                if not p.gasTypeValid or type(p.gasType)~="string" then return false,q.." PROVIDER "..name.." GAS TYPE READBACK UNAVAILABLE" end
                end
                if requireLiveProviders and not parkedFine and p.signalStrength~=15 then return false,q.." PROVIDER "..name.." ACTIVATION SIGNAL "..tostring(p.signalStrength).." (EXPECTED 15)" end
                if requireLiveProviders and not parkedFine and p.activeSupported and not p.activeValid then return false,q.." PROVIDER "..name.." ACTIVITY READBACK UNAVAILABLE" end
                if requireLiveProviders and not parkedFine and p.activeSupported and not p.active then return false,q.." PROVIDER "..name.." REPORTS INACTIVE" end
            else return false,q.." PROVIDER ROLE UNVERIFIED" end
        end
        if bulk~=steamCount(n) or fine~=1 then return false,q.." EXPECTED CONFIGURED BULK VENTS AND ONE PROBE" end
    end
    return true
end
-- Summary: Estimate lift response, vertical acceleration and drag from successive vessel/chamber samples.
function Flight:observeSystemsDynamics(io,s,now)
    return Dynamics.observe(io,s,now)
end

-- START SYSTEMS uses the same equilibrium feed-forward as normal flight: raw
-- envelope lift is checked against the configured gas strengths, then local
-- pressure and vessel mass convert it to support. Gravity is included on both
-- sides because Aeronautics applies it to balloon lift as well as vessel
-- weight. Fresh bulk output and current ceilings are recorded to ground the
-- response estimate; ceiling commands still use the conservative slew below.
-- Summary: START SYSTEMS uses the same equilibrium feed-forward as normal flight: raw envelope lift is checked against the configured gas strengths, then local pressure and vessel mass convert it to support. Gravity is included on both sides because Aeronautics applies it to balloon lift as well as vessel weight. Fresh bulk output and current ceilings are recorded to ground the response estimate; ceiling commands still use the conservative slew below.
function Flight:systemsHoverFeedForward(io,s,now)
    return self.vertical:systemsHoverFeedForward(io,s,now)
end

-- Summary: Allocate provider targets from the current vertical support demand and trim.
function Flight:systemsControlTargets(io,s,dt,desiredRatio,actualRatio,now,slewDt)
    return self.vertical:systemsControlTargets(io,s,dt,desiredRatio,actualRatio,now,slewDt,self.leveling.trim)
end

local function systemsWarning(io,s)
    local lowEfficiency,capacityLimited={},{}
    for _,q in ipairs(QUADS) do
        local node=io.nodes[q]
        local lowestName,lowestEfficiency
        for name,provider in pairs(node and node.providers or {}) do
            if provider.controlRole=="bulk" and provider.signalValid==true and provider.signalStrength==15 and
                provider.boilerEfficiencyValid==true and finite(provider.boilerEfficiency) and
                (not lowestEfficiency or provider.boilerEfficiency<lowestEfficiency) then
                lowestName,lowestEfficiency=name,provider.boilerEfficiency
            end
        end
        if lowestEfficiency and lowestEfficiency<SYSTEMS_FULL_BOILER_EFFICIENCY then
            lowEfficiency[#lowEfficiency+1]=q.."/"..tostring(lowestName):sub(1,20).." "..
                string.format("%.1f%%",lowestEfficiency*100)
        end
        if s.capacityLimited and s.capacityLimited[q] then capacityLimited[#capacityLimited+1]=q end
    end
    local warnings={}
    if s.acquisitionStallRecovery then
        warnings[#warnings+1]="STATIONARY BELOW TARGET; APPLYING GENTLE LIFT CORRECTION"
    end
    if s.acquisitionOverdue then
        warnings[#warnings+1]="ACQUISITION TAKING LONGER THAN EXPECTED; CONTROL CONTINUING"
    end
    if #lowEfficiency>0 then
        warnings[#warnings+1]="LOW BOILER EFFICIENCY "..table.concat(lowEfficiency,", ").." (EXPECTED 100%)"
    end
    if #capacityLimited>0 then
        warnings[#warnings+1]="BALLOON CAPACITY NEAR FULL WITH LIFT BELOW DEMAND "..table.concat(capacityLimited,",")
    end
    return #warnings>0 and table.concat(warnings,"; ") or nil
end
-- Summary: Capture stable hover targets and transition the systems run to READY.
function Flight:captureSystemsBaseline(io,s,now)
    s.baseline=copyMaps(s.currentTargets)
    s.supportCorrectionRemainders={}
    self.baseline=copyMaps(s.baseline);self.boots=clone(s.boots)
    self.uuid=s.uuid;self.hardwareFingerprint=s.fingerprint;self.target=s.target
    self.mixBaseline={}
    for _,q in ipairs(QUADS) do self.mixBaseline[q]=clone(io.nodes[q].balloon.gasMix) end
    self.vertical.outer:reset(io.vessel.altitude);self.vertical.inner:reset(io.vessel.verticalSpeed)
    self:seedHoverOffset(io.vessel.altitude)
    self.vertical.verticalTarget=io.vessel.verticalSpeed
    self:resetTrim(true);self.vertical.effort=0;self.saturated=false
    if s.dynamics and finite(s.dynamics.actualRatio) then s.lastDesiredRatio=s.dynamics.actualRatio
    else s.lastDesiredRatio=1 end
    self.initialAcquisitionEnded=true
    s.phase="READY";s.phaseStartedAt=now;s.lastControlAt=now
    -- Startup's extra takeoff margin is not a learned hover requirement.
    -- Carrying it into READY adds lift after the braking limiter and can
    -- overpower a negative speed-loop correction through the selected height.
    s.climbStallBoost=0;s.climbStallSince=nil;s.holdDriftSince=nil
    s.reason="HOLDING SELECTED ALTITUDE"
    clearOperationIssue(self,"flight","systems","Core flight systems recovered: stable altitude hold reached")
end
-- Summary: Freeze one common chamber volume from measured inventory. Share
-- the bulk request across vents within their limits, retaining a common fine
-- setting. The usual balanced capacity guard and command batch still run.
local function balanceChambers(io,run)
    local total,fine=0,0
    local groups={}
    local probeMin,probeMax=0,math.huge
    local minimum,maximum=0,math.huge
    for _,q in ipairs(QUADS) do
        local node=io.nodes[q]
        local balloon=node.balloon or {}
        if balloon.gasMixValid~=true or not finite(balloon.gasMixAmount) then return nil end
        total=total+balloon.gasMixAmount
        local entries,low,high={},0,0
        local probe
        for name,p in pairs(node.providers) do
            if p.controlRole=="bulk" then
                local floor=p.minimumNonzeroTarget or p.minTarget or 50
                entries[#entries+1]={name=name,floor=floor,maximum=p.maxTarget}
                low=low+floor
                high=high+p.maxTarget
            elseif p.controlRole=="fine" then
                local value=run.currentTargets[q] and run.currentTargets[q][name]
                if not finite(value) or probe then return nil end
                probe=name
                fine=fine+value
                probeMin=math.max(probeMin,p.minimumNonzeroTarget or p.minTarget or 5)
                probeMax=math.min(probeMax,p.maxTarget)
            end
        end
        if not probe or #entries==0 then return nil end
        minimum=math.max(minimum,low)
        maximum=math.min(maximum,high)
        groups[q]={entries=entries,probe=probe}
    end
    if minimum>maximum then return nil end
    if probeMin>probeMax then return nil end
    local probeTarget=fine>0 and clamp(math.floor(fine/4+0.5),probeMin,probeMax) or 0
    local bulk=clamp(math.floor(total/4+0.5)-probeTarget,minimum,maximum)
    local maps={}
    for _,q in ipairs(QUADS) do
        local group=groups[q]
        local targets,left=distributeInitialGasTotal(group.entries,bulk)
        if not targets or left~=0 then return nil end
        targets[group.probe]=probeTarget
        maps[q]=targets
    end
    return {maps=maps,amount=bulk+probeTarget}
end

-- Summary: Combine trim and altitude demand into the next hold target maps.
function Flight:systemsHoldTargets(io,s,dt,actualRatio,now,slewDt)
    local cancelled=s.cancelLevel
    if cancelled then
        s.forceLevel=nil
        s.cancelLevel=nil
        s.balance=nil
        s.checkBalance=nil
        s.levelSample=nil
    end
    if s.forceLevel and s.checkBalance and s.currentTargets and self.leveling:coarseTrimSamplesAligned(io,now) then
        local axes=Leveling.measureAxes(io,self.config)
        if axes then
            local low,high=math.huge,-math.huge
            for _,height in pairs(axes.heights) do
                low=math.min(low,height)
                high=math.max(high,height)
            end
            s.checkBalance=nil
            if high-low>40 then
                s.balance=balanceChambers(io,s)
                if s.balance then
                    self.leveling:resetTrim()
                    s.supportCorrectionRemainders={}
                end
            end
        end
    end
    if s.balance then
        if not self.leveling:balanceFilled(io,s.balance,now) then
            self.vertical.verticalTarget=0
            self.vertical.effort=0
            s.speedLimiter="EQUALIZING CHAMBERS"
            return copyMaps(s.balance.maps)
        end
        -- Keep the measured rates from inflation so differential trim can
        -- oppose an ongoing swing on its first active batch.
        s.balance=nil
        self.vertical.outer:reset(io.vessel.altitude)
        self.vertical.inner:reset(io.vessel.verticalSpeed)
    end
    local trimOk,trimReason=self:updateTrim(io,s.baseline,dt,slewDt,now)
    if not trimOk then return nil,trimReason end
    if s.forceLevel then
        local status=self.leveling.trimStatus
        local spread=status and status.levelSpreadBlocks
        if not finite(spread) then return nil,"LEVEL SPREAD UNAVAILABLE" end
        status.levelToleranceBlocks=1
        status.levelIndicated=self.leveling:levelStable(io,s,now)
        local aligned=self.leveling:coarseTrimSamplesAligned(io,now)
        if spread>Leveling.FORCE_LEVEL_HANDOFF and aligned then
            -- Only the live controller gets the recovery height. Keep SEL ALT for handover.
            s.forceLevelY=math.max(self.config.minimum_world_y,math.min(200,self.config.altitude_ceiling))
            status.recoveryY=s.forceLevelY
            status.reason="FORCE LEVEL"
            local ratio,why=self:systemsAcquisitionControl(io,s,dt,actualRatio,now,slewDt)
            if not finite(ratio) then return nil,why or "LEVEL RECOVERY INPUTS UNAVAILABLE" end
            local maps=self:systemsControlTargets(io,s,dt,ratio,actualRatio,now,slewDt)
            return maps
        end
        s.forceLevelY=nil
        if not status.levelIndicated then
            -- Continue bounded support and differential trim without accumulating altitude demand.
            local support,why=self.vertical:systemsHoverFeedForward(io,s,now)
            if not support then return nil,why end
            self.vertical.verticalTarget=0;self.vertical.effort=0
            s.lastDesiredRatio=support.targetSupportRatio
            s.speedLimiter="FORCE LEVEL"
            status.reason=spread<=1 and "VERIFYING LEVEL" or "LEVELING AND BRAKING"
            local maps=self:systemsControlTargets(io,s,dt,s.lastDesiredRatio,actualRatio,now,slewDt)
            return maps
        end
    end
    if cancelled or s.forceLevel then
        s.forceLevel=nil;s.forceLevelY=nil;s.speedLimiter=nil;s.levelSample=nil
        self.vertical.outer:reset(io.vessel.altitude)
        self.vertical.inner:reset(io.vessel.verticalSpeed)
        self.vertical.verticalTarget=io.vessel.verticalSpeed
        emitCoreLog(cancelled and "LEVELING CANCELLED" or "LEVEL CAPTURED; RESUMING ALTITUDE CONTROL","core.flight.leveling")
    end
    local desiredRatio,reason=self:systemsAcquisitionControl(io,s,dt,actualRatio,now,slewDt)
    if not finite(desiredRatio) then return nil,reason or "HOLD PLANT INPUTS UNAVAILABLE" end
    local maps=self:systemsControlTargets(io,s,dt,desiredRatio,actualRatio,now,slewDt)
    return maps
end

-- Summary: Back-calculate a bounded outer integral for a constrained speed target.
-- Calculate the outer integral matching a limited vertical-speed demand.
-- Returns nil for unusable gains so each caller retains its existing fallback.
-- clearAtTarget distinguishes approach/braking from slew limiting at zero error.
-- Summary: Advance acquisition or hold control using the selected cockpit targets.
function Flight:systemsAcquisitionControl(io,s,dt,actualRatio,now,slewDt)
    return self.vertical:systemsAcquisitionControl(io,s,dt,actualRatio,now,slewDt,self.controls)
end

-- Summary: Send the next pending chamber target and record its acknowledgement deadline.
function Flight:sendSystemsNext(io,now)
    return self.systems:sendSystemsNext(io,now)
end

-- Summary: Stage chamber targets, then send through the facade's command hook.
function Flight:beginSystemsBatch(io,stage,maps,now,coarseTrimApplied)
    if not self.systems:stageBatch(io,stage,maps,now,coarseTrimApplied) then return false end
    return self:sendSystemsNext(io,now)
end
-- Never lower an active vent below the ceiling it held when START SYSTEMS
-- began (preflight records them). Floors from the takeoff seed or balance
-- caps must not take lift away from a vessel that is already flying.
-- Summary: Retain observed bulk-vent targets while constructing a probe-stage recovery map.
local function retainActiveBulk(maps,retained)
    if type(maps)~="table" or type(retained)~="table" then return maps end
    for q,entries in pairs(retained) do
        for name,amount in pairs(entries) do
            if type(maps[q])=="table" and finite(maps[q][name]) and finite(amount) and amount>maps[q][name] then
                maps[q][name]=amount
            end
        end
    end
    return maps
end
-- Current balloon lift carrying at least 90% of the weight means the ship is
-- flying (or effectively floating): there is nothing to take off or build.
-- Summary: Current balloon lift carrying at least 90% of the weight means the ship is flying (or effectively floating): there is nothing to take off or build.
function Flight:systemsAirborneAtStart(io)
    local v=io.vessel or {}
    local pressure=airPressure(v)
    if not pressure or not finite(v.mass) or v.mass<=0 then return false end
    local sum=0
    for _,q in ipairs(QUADS) do
        local balloon=io.nodes and io.nodes[q] and io.nodes[q].balloon
        if type(balloon)~="table" or balloon.liftValid~=true or not finite(balloon.lift) then return false end
        sum=sum+balloon.lift
    end
    local ratio=sum*pressure/v.mass
    return ratio>=0.9,ratio
end
-- Airborne START SYSTEMS adopts the exact ceilings the chambers hold now,
-- like a core restart restore: probe, re-arm control at those same maps,
-- then normal READY/HOLD control toward the selected altitude. No takeoff
-- seed, launch settle or lift build is run.
-- Summary: Adopt verified existing lift into an airborne altitude-control run.
function Flight:startSystemsAirborne(io,now,prepared)
    local v=io.vessel
    local maps={}
    for _,q in ipairs(QUADS) do
        maps[q]={}
        for name,provider in pairs(io.nodes[q].providers or {}) do
            local amount=provider.targetAmount
            local limit=prepared.limits[q] and prepared.limits[q][name]
            if not limit or not finite(amount) then return false,q.." EXISTING GAS TARGET UNAVAILABLE" end
            if amount<limit.minimum then
                if provider.controlRole=="fine" and provider.signalStrength==0 then amount=0
                else return false,q.." EXISTING GAS TARGET BELOW CONTROL FLOOR" end
            end
            maps[q][name]=amount
        end
    end
    local s=Systems.newRun(prepared,v.altitude,now)
    s.phase="READY"
    s.currentTargets=copyMaps(maps)
    s.baseline=copyMaps(maps)
    s.appliedMaps=copyMaps(maps)
    s.acquisitionTimeout=86400
    s.acquisitionPidActive=false
    s.airborne=true
    s.airborneStart=true
    TelemetryRecovery.suspend(self,s,now,"AIRBORNE START: ADOPTING CURRENT LIFT")
    s.telemetryRecovery.targetMaps=copyMaps(maps)
    s.telemetryRecovery.coarseTrimApplied={}
    local good,reason=self:systemsGuard(io,now,s,true,true)
    if not good and not TelemetryRecovery.isTransientGuardFault(io,s,now,reason,self) then
        return false,reason
    end
    self.systems.run=s;self.systems.lastOutcome=nil;self.systems.retainedRun=nil
    self.enabled=true;self.available=false;self.target=s.target;self.baseline=copyMaps(maps)
    if self.controls and not finite(self.controls.targets.altitude) then self.controls.targets.altitude=s.target end
    self:resetTrim();self:seedLevelBias()
    self.vertical.outer:reset(v.altitude);self.vertical.inner:reset(v.verticalSpeed)
    self:seedHoverOffset(v.altitude)
    self.vertical.verticalTarget=v.verticalSpeed;self.vertical.effort=0
    self.reason="AIRBORNE START: ADOPTING CURRENT LIFT"
    self.systemsSnapshot={active=true,available=false,phase="READY",pending=true,complete=false,
        target=s.target,reason=self.reason}
    return true,"AIRBORNE START"
end
-- Summary: Validate startup and initialize its probe, target and retained-identity state.
function Flight:startSystems(io,now,prepared)
    if self.systems.run then return false,"START SYSTEMS ALREADY ACTIVE" end
    local reason=Thrust.powerBlockReason(io,now)
    if reason then prepared=nil
    elseif not prepared then prepared,reason=self:systemsPreflight(io,now) end
    if not prepared then
        self.systemsAvailable=false;self.systemsBlockedReason=reason
        logOperationIssue(self,"flight","systems","START SYSTEMS FAILED: "..tostring(reason))
        return false,reason
    end
    self.coreLogIssues=self.coreLogIssues or {};self.coreLogIssues[issueScope("flight","systems")]=nil
    -- Already flying: skip takeoff and lift build entirely.
    local airborne=self:systemsAirborneAtStart(io)
    if airborne then return self:startSystemsAirborne(io,now,prepared) end
    local initialGasRequested=self.config.startup_gas_target_m3_per_chamber
    if not finite(initialGasRequested) or initialGasRequested<0 then initialGasRequested=0 end
    local initialGasTarget={requestedM3PerChamber=initialGasRequested,unit="m3/chamber",
        targetBasis="sum of provider target ceilings; not measured gas volume",
        limited=false,seeded=false,status=initialGasRequested>0 and "WAITING_FOR_VERIFIED_CAPACITY" or "DISABLED"}
    self.initialAcquisitionEnded=false
    local s=Systems.newRun(prepared,io.vessel.altitude,now)
    s.phase="PROBING"
    s.launchDurationSeconds=self.config.launch_settle_seconds
    s.launchLevelTarget=prepared.target
    s.probeTargets=prepared.probeTargets
    s.controlStartTargets=prepared.controlTargets
    s.retainedBulk=prepared.retainedBulk or {}
    s.airborneStart=false
    s.initialGasTarget=initialGasTarget
    s.seedBatchPendingAck=false
    s.acquisitionTimeout=math.min(86400,math.max(900,
        math.abs(prepared.target-io.vessel.altitude)/math.max(self.config.max_vertical_speed or 1,0.01)*4+300))
    self.systems.run=s
    self.systems.lastOutcome=nil;self.enabled=true;self.available=false;self.hoverSince=nil
    self.target=prepared.target
    if self.controls then self.controls.targets.altitude=prepared.target end
    self.vertical.outer:reset(io.vessel.altitude);self.vertical.inner:reset(io.vessel.verticalSpeed)
    self:resetTrim();self.vertical.effort=0;self.vertical.verticalTarget=0
    self.reason="START SYSTEMS IN PROGRESS"
    self:beginSystemsBatch(io,"probe",prepared.probeTargets,now)
    if not self.systems.run then return false,self.systemsSnapshot and self.systemsSnapshot.reason or "SYSTEMS START FAILED" end
    self.systems.run.groundAltitude=io.vessel and finite(io.vessel.altitude) and io.vessel.altitude or nil
    self.systemsSnapshot={active=true,available=false,phase="PROBING",pending=true,complete=false,
        target=prepared.target,reason="ACTIVATING PROBE BURNERS"}
    return true,"START SYSTEMS SEQUENCE STARTED"
end
-- An explicit airborne recovery reuses verified retained gas, not the takeoff
-- seed. Validation is read-only and also supplies the bridge's availability.
-- Section: Recovery | Physical target reconciliation and retained-run resumption.
-- Summary: Record a terminal recovery guard result while retaining applied lift intent.
function Flight:abortRecoveryState(io,now)
    if self.systems.run or self.shutdownJob or self.stopReview or self.emergency.latched or
        self.tuning.run or self.maintenance.job or
        (self.restart and (self.restart.job or self.restart.saved)) then
        return nil,"FINISH CURRENT SYSTEMS OPERATION FIRST"
    end
    if not self.systems.lastOutcome or self.systems.lastOutcome.phase~="ABORTED" or
        type(self.systems.retainedRun)~="table" then return nil,"NO RETAINED ABORT TO RECOVER" end
    local s=clone(self.systems.retainedRun)
    if s.phase~="READY" and s.phase~="MAIN_LIFT" then return nil,"NO RETAINED AIRBORNE CONTROL STATE" end
    local assembled,why=Flight.assemblyGate(io,now)
    if not assembled then return nil,why or "VESSEL ASSEMBLY UNAVAILABLE" end
    local routeAllowed,routeReason=routeAuthority(io,"CORE IDENTITY UNVERIFIED",false)
    if not routeAllowed then return nil,routeReason end
    -- Validate a restarted chamber using the same trusted Hello, vessel and
    -- exact provider signature checks as live telemetry recovery. Only the
    -- cloned candidate is rebound; availability checks never change authority.
    for _,q in ipairs(QUADS) do
        local node=io.nodes and io.nodes[q]
        if node and node.boot~=s.boots[q] then
            local state,bootReason=TelemetryRecovery.nodeBootState(io,s,q,now,self)
            if state~="trusted" then return nil,q.." "..tostring(bootReason or "LIFT BOOT CHANGE NOT TRUSTED") end
            s.boots[q]=node.boot
            s.bindingGenerations=s.bindingGenerations or {}
            s.bindingGenerations[q]=node.bindingGeneration
            s.acceptedBootGenerations=s.acceptedBootGenerations or {}
            s.acceptedBootGenerations[q]=node.acceptedBootGeneration
        end
    end
    -- Normal flight guards remain in force, including current speed limits.
    -- A historical abort can be cleared only after its blocking cause clears.
    s.phase="READY"
    local valid,reason=self:systemsGuard(io,now,s,true,true)
    if not valid then return nil,reason end
    -- A retained target above the ceiling (the ceiling was lowered) is lowered to it.
    if finite(s.target) and s.target>self.config.altitude_ceiling then s.target=self.config.altitude_ceiling end
    if not finite(s.target) or s.target<self.config.minimum_world_y then
        return nil,"RETAINED ALTITUDE TARGET OUT OF RANGE"
    end
    -- A command may have applied to only some providers before the
    -- abort. Recover core's retained intent, not an unexplained observed map.
    -- The guards above verify identity/bindings; this helper checks the exact
    -- provider allowlist and target bounds before recovery re-applies it.
    local maps,mapReason,coarse=TelemetryRecovery.authoritativeTargetMaps(s,io.nodes)
    if not maps then return nil,mapReason end
    s.currentTargets=copyMaps(maps);s.coarseTrimApplied=copyMaps(coarse)
    s.appliedMaps=copyMaps(maps);s.pending=nil;s.batchTargets=nil;s.batchStage=nil;s.batchCoarseTrimApplied={}
    s.telemetryRecovery=nil;s.launchLevelTarget=nil;s.airborne=true
    s.climbStallBoost=0;s.climbStallSince=nil;s.holdDriftSince=nil
    return s
end
-- Summary: Reconstruct altitude control from retained target maps and fresh provider observations.
function Flight:recoverSystems(io,now)
    local s,reason=self:abortRecoveryState(io,now)
    if not s then return false,reason end
    s.recoveredAbortReason=self.systems.lastOutcome.reason
    self.systems.run=s;self.systems.lastOutcome=nil;self.systems.retainedRun=nil
    self.enabled=true;self.available=false
    if self.controls and finite(self.controls.targets.altitude) then s.target=self:systemsTarget(io) end
    self.target=s.target
    self.vertical.outer:reset(io.vessel.altitude);self.vertical.inner:reset(io.vessel.verticalSpeed)
    self:seedHoverOffset(io.vessel.altitude)
    self.vertical.verticalTarget=io.vessel.verticalSpeed;self.vertical.effort=0
    -- The existing recovery coordinator renews activation/leases at these
    -- exact maps and waits for ACK/readback before normal PID writes resume.
    TelemetryRecovery.suspend(self,s,now,"AIRBORNE ABORT RECOVERY REQUESTED")
    return true,"RECOVERING RETAINED LIFT; NO TAKEOFF SEED"
end
-- Section: Systems control | Startup, measured dynamics and bounded provider demand.
-- Summary: Release the renewable systems lease and retain the applied provider ceilings.
function Flight:stopSystems(io,reason,now,abortDetails)
    local s=self.systems.run
    if not s then return false,"NO ACTIVE SYSTEMS SEQUENCE" end
    self.systems.retainedRun=clone(s)
    now=now or (io.nowSeconds and io:nowSeconds()) or 0
    -- Stop cancels the renewable command lease while retaining every provider
    -- ceiling already applied. Never restore output against stale hardware.
    for _,q in ipairs(QUADS) do
        local n=io.nodes and io.nodes[q]
        if n and n.boot==s.boots[q] and io.nodeFresh and io:nodeFresh(q,now) then
            pcall(io.sendSystemsStop,io,q)
        end
    end
    local outcome=reason or "STOPPED BY OPERATOR"
    local phase=outcome=="STOPPED BY OPERATOR" and "STOPPED" or "ABORTED"
    self.systems.run=nil;self.enabled=false;self.available=false;self.pending=nil;self.hoverSince=nil
    self.reason=outcome
    local savedDetails=type(abortDetails)=="table" and clone(abortDetails) or nil
    self.systems.lastOutcome={phase=phase,target=s.target,reason=outcome,abortDetails=savedDetails,
        initialGasTarget=clone(s.initialGasTarget)}
    self.systemsSnapshot={active=false,available=false,phase=phase,pending=false,complete=false,
        target=s.target,reason=outcome,warning=s.warning,curve=s.curve,
        demandProgress=s.demandProgress,capacityProgress=s.capacityProgress,
        abortReason=phase=="ABORTED" and outcome or nil,abortDetails=savedDetails,
        initialGasTarget=clone(s.initialGasTarget)}
    if phase=="ABORTED" then
        logOperationIssue(self,"flight","systems",outcome,systemsAbortText(savedDetails))
    end
    return true,outcome
end
-- Summary: Update altitude and attitude PID measurements after target acknowledgement.
function Flight:observeSystemsPidAfterAck(io,s,now)
    local elapsed=now-(s.lastPidAt or now)
    PID.observe(self.vertical.outer,io.vessel.altitude,elapsed,SYSTEMS_SAMPLE_GAP_SECONDS)
    PID.observe(self.vertical.inner,io.vessel.verticalSpeed,elapsed,SYSTEMS_SAMPLE_GAP_SECONDS)
    local axes=Leveling.measureAxes(io,self.config)
    if not axes then s.lastPidAt=now;return end
    PID.observe(self.leveling.rollTrim,axes.rollInput,elapsed,SYSTEMS_SAMPLE_GAP_SECONDS)
    PID.observe(self.leveling.pitchTrim,axes.pitchInput,elapsed,SYSTEMS_SAMPLE_GAP_SECONDS)
    s.lastPidAt=now
end
-- Section: Recovery | Physical target reconciliation and retained-run resumption.
-- Summary: Classify the chambers' current probe/control lease stages.
local function recoveryStageMode(io)
    local mode=nil
    for _,q in ipairs(QUADS) do
        local node=io.nodes and io.nodes[q]
        local current
        if node and node.systemsStage=="control" and node.systemsProbeReady==true then current="control"
        elseif node and node.systemsStage=="probe" and node.systemsProbeReady==true then current="probe"
        elseif node and node.systemsStage==nil and node.systemsProbeReady~=true then current="expired"
        else current="transition" end
        if mode==nil then mode=current elseif mode~=current then return "mixed" end
    end
    return mode or "mixed"
end
-- Summary: Construct probe recovery maps from the retained chamber targets.
local function recoveryProbeMaps(io,maps)
    local result=copyMaps(maps)
    for _,q in ipairs(QUADS) do
        for name,provider in pairs(io.nodes[q].providers or {}) do
            if provider.controlRole=="bulk" then
                -- Probe renews telemetry without changing existing steam.
                -- Core's authoritative map is restored by the control stage.
                result[q][name]=provider.targetAmount
            elseif provider.controlRole=="fine" and result[q][name]==0 then
                result[q][name]=provider.minimumNonzeroTarget or 5
            end
        end
    end
    return result
end
-- Summary: Set PID and target clocks to the beginning of the next acquisition stage.
local function resetAcquisitionClocks(s,now)
    s.acquisitionPidActive=false
    s.lastPidAt=now
    s.lastTargetCommandAt=now
    s.lastTargetAppliedAt=now
end

-- Summary: Enter main lift with the current provider map as the control baseline.
-- A newly acknowledged start begins with zero applied coarse trim. Recovery
-- carries the verified coarse trim forward with its restored provider map.
local function enterMainLift(self,io,s,now,resetCoarse)
    s.phase="MAIN_LIFT"
    s.phaseStartedAt=now
    s.baseline=copyMaps(s.currentTargets)
    self.baseline=copyMaps(s.currentTargets)
    self.vertical.outer:reset(io.vessel.altitude)
    self.vertical.inner:reset(io.vessel.verticalSpeed)
    self:resetTrim()
    self:seedLevelBias()
    self.vertical.effort=0
    self.vertical.verticalTarget=0
    if resetCoarse then
        s.coarseTrimApplied={}
        s.batchCoarseTrimApplied={}
    end
    resetAcquisitionClocks(s,now)
end

-- Summary: Enter envelope verification and set the next probe renewal deadline.
local function beginProbeVerification(s,now)
    s.phase="VERIFYING"
    s.phaseStartedAt=now
    s.reason="WAITING FOR PROBE BALLOON DATA"
    s.renewAt=now+SYSTEMS_PROBE_RENEW_SECONDS
    s.renewing=false
end

-- Summary: Build the command and readback operations used by lift recovery.
local function systemsRecoveryOperations(self,io,now,s,recovery,wait)
    -- Summary: Complete the active recovery stage using verified physical target maps.
    local function finishActive(actualMaps,actualCoarse)
        local priorPhase=recovery.resumePhase or s.phase
        TelemetryRecovery.complete(self,io,s,now,actualMaps,actualCoarse)
        logSystemsTelemetryRecovery(self,nil,true)
        if priorPhase=="VENT_IGNITION" and s.initialGasTarget and s.initialGasTarget.waitingForCapacity and
            not s.seedBatchPendingAck then
            local gasInfo=s.initialGasTarget
            gasInfo.bootstrapAppliedM3PerChamberByQuadrant=systemsProviderTargetTotals(io,s.currentTargets)
            gasInfo.controlMapPendingAck=false
            s.phase="VERIFYING";s.phaseStartedAt=now
            resetAcquisitionClocks(s,now)
        elseif priorPhase=="VENT_IGNITION" then
            local gasInfo=s.initialGasTarget
            if gasInfo then
                local actual=systemsProviderTargetTotals(io,s.currentTargets)
                if actual then gasInfo.appliedM3PerChamberByQuadrant=actual end
                local seedWasIssued=s.seedBatchPendingAck==true
                local fullyApplied=gasInfo.requestedM3PerChamber<=0 or seedWasIssued
                local planned=gasInfo.plannedM3PerChamberByQuadrant
                if planned and actual and fullyApplied then
                    fullyApplied=true
                    for _,q in ipairs(QUADS) do
                        if planned[q]~=actual[q] then fullyApplied=false;break end
                    end
                end
                gasInfo.seeded=fullyApplied and gasInfo.requestedM3PerChamber>0
                gasInfo.waitingForCapacity=false;gasInfo.controlMapPendingAck=false
                if gasInfo.requestedM3PerChamber>0 and not seedWasIssued then
                    gasInfo.status="RECOVERED_LIMITED_NO_SEED"
                elseif gasInfo.requestedM3PerChamber>0 then
                    gasInfo.status=fullyApplied and (gasInfo.limited and "RECOVERED_APPLIED_LIMITED" or "RECOVERED_APPLIED") or
                        "RECOVERED_WITH_RETAINED_MAP"
                    if not fullyApplied then gasInfo.reason="TELEMETRY RECOVERY RETAINED THE VERIFIED PARTIAL STARTUP MAP; SEED WAS NOT REAPPLIED" end
                end
            end
            s.seedBatchPendingAck=false
            enterMainLift(self,io,s,now,false)
            s.lastLiftProgressAt=now;s.lastLiftRatio=nil
        elseif priorPhase=="PROBING" then
            beginProbeVerification(s,now)
        end
        s.reason="LIFT TELEMETRY RESTORED; RESUMING "..tostring(s.phase)
        self.reason=s.reason;self.enabled=true;self.available=false
        self.systemsSnapshot=FlightSnapshot.guidedRun(s,false,s.phase=="READY")
        return true
    end
    -- Summary: Compare a chamber's physical provider readback with the retained target map.
    local function verifyMap(node,q,expected)
        local actual,reason=TelemetryRecovery.readTargetMap(node,expected,s.providerRoles[q])
        if not actual then return false,q.." "..tostring(reason) end
        if not TelemetryRecovery.mapsEqual(actual,expected) then
            return false,q.." PROVIDER CEILING CHANGED DURING TELEMETRY RECOVERY"
        end
        return true
    end
    -- Summary: Check recovery acknowledgements and readbacks for the active command stage.
    local function verifyCommand(stage)
        local all=true
        local leaseExpired=false
        for _,q in ipairs(QUADS) do
            local pending=s.pending and s.pending[q]
            local node=io.nodes[q]
            -- The local sender can reject control before assigning a pending
            -- sequence when the node's probe lease has expired. Detect that
            -- live state independently of ACKs, or retries remain stuck on
            -- control forever. Identity and hardware guards run above; the
            -- lease-expired branch reconciles retained maps before probing.
            if node.systemsStage==nil and node.systemsProbeReady~=true and
                (stage=="control" or (pending and now-pending.sentAt>=SYSTEMS_ACK_TIMEOUT_SECONDS)) then
                all=false;leaseExpired=true
            end
            if not pending then all=false
            elseif node.lastAppliedSeq==pending.seq then
                if not io:commandWasApplied(q,pending.seq,pending.targets) then
                    recovery.sendFailure=q.." RECOVERY TARGET READBACK MISMATCH"
                    return false,"retry"
                end
                local expectedStage=pending.stage or stage
                if node.systemsStage~=expectedStage or node.systemsProbeReady~=true then
                    -- A node can keep the pending sequence and exact target
                    -- readback after its renewable lease expires. That is a
                    -- lease lapse, not evidence that the accepted command was
                    -- rejected or altered; rearm the retained map below.
                    if node.systemsStage==nil and node.systemsProbeReady~=true then
                        all=false;leaseExpired=true
                    else
                        recovery.sendFailure=q.." RECOVERY STAGE READBACK MISMATCH"
                        return false,"retry"
                    end
                end
                if expectedStage=="probe" and not leaseExpired then
                    for name,provider in pairs(node.providers or {}) do
                        if provider.controlRole=="fine" and provider.signalStrength~=15 then
                            recovery.sendFailure=q.." RECOVERY PROBE ACTIVATION MISMATCH"
                            return false,"retry"
                        end
                    end
                end
            else
                all=false
                if node.lastReceivedSeq==pending.seq then
                    for _,nodeFault in ipairs(node.faults or {}) do
                        if type(nodeFault)=="string" and stage=="control" and
                            nodeFault:find("SYSTEMS_PROBE_REQUIRED",1,true) then
                            -- Renew the expired probe lease before restoring control.
                            -- Keep the applied outputs during the probe.
                            leaseExpired=true
                        elseif type(nodeFault)=="string" and nodeFault:match("^SYSTEMS") then
                            recovery.sendFailure=q.." "..nodeFault
                            return false,"retry"
                        end
                    end
                end
            end
        end
        if leaseExpired then return false,"lease-expired" end
        return all
    end
    -- Summary: Stage the next verified probe/control recovery batch.
    local function sendRecoveryBatch(stage,maps,coarse)
        s.recoveryStages=nil
        if stage=="probe" then
            maps=recoveryProbeMaps(io,maps)
            s.recoveryStages={}
            for _,q in ipairs(QUADS) do
                local node=io.nodes[q]
                -- A valid control owner cannot accept a probe. Keep its exact
                -- observed map and renew control while expired peers re-probe.
                if node.systemsStage=="control" and node.systemsProbeReady==true then
                    local actual,reason=TelemetryRecovery.readTargetMap(node,
                        recovery.targetMaps and recovery.targetMaps[q],s.providerRoles[q])
                    if not actual then return wait(q.." "..tostring(reason),false) end
                    maps[q]=actual;s.recoveryStages[q]="control"
                end
            end
            recovery.probeTargets=copyMaps(maps)
        end
        recovery.commandStage=stage
        recovery.lastRetryAt=now
        recovery.hasAttempted=true
        recovery.attemptCount=(recovery.attemptCount or 0)+1
        self:beginSystemsBatch(io,stage,maps,now,stage=="control" and coarse or nil)
        if not self.systems.run then return false end
        return wait(recovery.mismatchReason or (stage=="probe" and
            "REVALIDATING LIFT PROBE; RETAINING APPLIED OUTPUTS" or
            "REAPPLYING CORE LIFT TARGETS AND CONTROL LEASE"),true)
    end

    return finishActive,verifyMap,verifyCommand,sendRecoveryBatch
end

-- Summary: Copy verified recovery maps and reset pending-batch state.
-- Reconcile verified retained maps and discard stale batch bookkeeping.
-- Reads authoritative maps/coarse allocation, copies them into recovery and run
-- state, and optionally stages probe targets. Boot trust and retry gates stay
-- with callers because their terminal/readback-fault policies differ.
local function reconcileRecoveryMaps(s,recovery,maps,coarse,probeTargets)
    recovery.coarseTrimApplied=copyMaps(coarse or s.coarseTrimApplied or {})
    if probeTargets then
        recovery.currentMaps=copyMaps(maps)
        recovery.probeTargets=copyMaps(probeTargets)
    end
    s.currentTargets=copyMaps(maps)
    s.appliedMaps=copyMaps(maps)
    s.coarseTrimApplied=copyMaps(recovery.coarseTrimApplied)
    s.pending=nil
    s.batchTargets=nil
    s.batchStage=nil
    s.batchCoarseTrimApplied={}
end

-- Summary: Revalidate live recovery state and renew retained probe/control leases.
function Flight:updateSystemsRecovery(io,now,s)
    local recovery=s.telemetryRecovery
    local function wait(reason,pending)
        TelemetryRecovery.suspend(self,s,now,reason)
        logSystemsTelemetryRecovery(self,recovery.failed and
            ("RECOVERY FAILED AFTER 120 SECONDS: "..tostring(reason).."; CONTINUING RETRIES") or reason,false)
        self.systemsSnapshot.pending=pending==true
        return false
    end
    local assembled,assemblyReason,assembly=Flight.assemblyGate(io,now)
    if not assembled then
        if assembly and assembly.state=="DISASSEMBLED" then
            self:stopSystems(io,assemblyReason or "VESSEL DISASSEMBLED",now);return false
        end
        self.assembly=assembly
        return wait(assemblyReason or "ASSEMBLY STATE UNKNOWN",s.pending~=nil)
    end
    local mode=recoveryStageMode(io)
    local allowInactive=true -- Recovery reapplies activation as well as ceilings.
    local good,fault,abortDetails=self:systemsGuard(io,now,s,allowInactive,true)
    if not good then
        if TelemetryRecovery.isTransientGuardFault(io,s,now,fault,self) then
            return wait(fault,s.pending~=nil)
        end
        self:stopSystems(io,fault,now,abortDetails);return false
    end
    for _,q in ipairs(QUADS) do
        local node=io.nodes[q]
        if node.systemsSupported~=true then
            self:stopSystems(io,q.." SYSTEMS CAPABILITY CHANGED",now);return false
        end
        if node.systemsStartReady~=true then
            return wait(q.." WAITING FOR START SYSTEMS HARDWARE READINESS",s.pending~=nil)
        end
    end

    local finishActive,verifyMap,verifyCommand,sendRecoveryBatch=
        systemsRecoveryOperations(self,io,now,s,recovery,wait)

    -- Summary: Verify the retained target maps and apply the caller's readback retry policy.
    local function readRetainedMaps(pending,waitOnInvalid)
        local maps,reason,coarse,mismatch,mismatchReason=TelemetryRecovery.authoritativeTargetMaps(s,io.nodes)
        if maps then return maps,coarse,mismatch,mismatchReason end
        if reason and (reason:find("READBACK UNAVAILABLE",1,true) or
            (waitOnInvalid and reason:find("READBACK INVALID",1,true))) then
            wait(reason,pending)
        else
            self:stopSystems(io,reason or "RETAINED SYSTEMS MAP COULD NOT BE VERIFIED",now)
        end
    end

    -- Summary: Verify the recovered probe envelope before sending the retained control map.
    local function probeEnvelopeReady(pending)
        local ready,reason=self:systemsEnvelopeReady(io,false,false,true)
        if ready then return true end
        if TelemetryRecovery.isTransientGuardFault(io,s,now,reason,self) then
            return wait(reason,pending)
        end
        self:stopSystems(io,reason or "RECOVERY PROBE ENVELOPE INVALID",now)
        return false
    end

    -- Rebinding starts a new node command sequence, so the old boot's ACK is
    -- never used to complete a pending batch. Verify the exact live provider
    -- signature first, reconcile the physical maps, then renew a probe lease
    -- under the newly accepted boot before restoring the retained control map.
    local trustedRebinds={}
    for _,q in ipairs(QUADS) do
        if io.nodes[q].boot~=s.boots[q] then
            local state,reason=TelemetryRecovery.nodeBootState(io,s,q,now,self)
            if state=="wait" then return wait(q.." "..tostring(reason),s.pending~=nil) end
            if state~="trusted" then
                self:stopSystems(io,reason or q.." LIFT BOOT CHANGE NOT TRUSTED",now)
                return false
            end
            trustedRebinds[q]=true
        end
    end
    if next(trustedRebinds) then
        if recovery.hasAttempted and recovery.lastRetryAt and
            now-recovery.lastRetryAt<SYSTEMS_RECOVERY_RETRY_SECONDS then
            return wait("WAITING TO RECONCILE THE REBOUND LIFT NODE",s.pending~=nil)
        end
        local actualMaps,actualCoarse=readRetainedMaps(s.pending~=nil,true)
        if not actualMaps then return false end
        if not recovery.targetMaps then recovery.targetMaps=copyMaps(actualMaps) end
        reconcileRecoveryMaps(s,recovery,actualMaps,actualCoarse,recoveryProbeMaps(io,actualMaps))
        for q in pairs(trustedRebinds) do
            local node=io.nodes[q]
            s.boots[q]=node.boot
            s.bindingFingerprints[q]=node.bindingFingerprint
            s.bindingGenerations=s.bindingGenerations or {};s.bindingGenerations[q]=node.bindingGeneration
            s.acceptedBootGenerations=s.acceptedBootGenerations or {}
            s.acceptedBootGenerations[q]=node.acceptedBootGeneration
        end
        recovery.commandStage=nil
        return sendRecoveryBatch("probe",recovery.probeTargets,recovery.coarseTrimApplied)
    end

    if recovery.commandStage then
        local stage=recovery.commandStage
        local applied,terminal=verifyCommand(stage)
        if terminal=="terminal" or self.systems.run~=s then return false end
        if terminal=="lease-expired" then
            if recovery.lastRetryAt and now-recovery.lastRetryAt<SYSTEMS_RECOVERY_RETRY_SECONDS then
                return wait("LIFT CONTROL LEASE EXPIRED; REARMING RETAINED OUTPUTS",true)
            end
            local actualMaps,actualCoarse=readRetainedMaps(true,false)
            if not actualMaps then return false end
            -- Preserve the desired control map and reconcile every live
            -- quadrant, including any already-applied part of a pending
            -- batch. The probe refreshes expired leases before restoring it.
            reconcileRecoveryMaps(s,recovery,actualMaps,actualCoarse,recoveryProbeMaps(io,actualMaps))
            recovery.commandStage=nil
            return sendRecoveryBatch("probe",recovery.probeTargets,recovery.coarseTrimApplied)
        end
        if not applied then
            local timedOut=false
            for _,q in ipairs(QUADS) do
                local pending=s.pending and s.pending[q]
                if not pending or now-pending.sentAt>=SYSTEMS_ACK_TIMEOUT_SECONDS then timedOut=true end
            end
            if timedOut and (not recovery.lastRetryAt or now-recovery.lastRetryAt>=SYSTEMS_RECOVERY_RETRY_SECONDS) then
                return sendRecoveryBatch(stage,s.batchTargets,recovery.coarseTrimApplied)
            end
            return wait(recovery.sendFailure or "WAITING FOR FRESH LIFT RECOVERY ACKNOWLEDGEMENTS",true)
        end
        if stage=="probe" then
            local probeMaps=recovery.probeTargets
            for _,q in ipairs(QUADS) do
                local ok,why=verifyMap(io.nodes[q],q,probeMaps[q])
                if not ok then self:stopSystems(io,why,now);return false end
            end
            if not probeEnvelopeReady(true) then return false end
            local resumePhase=recovery.resumePhase or s.phase
            if resumePhase=="PROBING" or resumePhase=="VERIFYING" then
                local actualMaps=recovery.targetMaps or s.probeTargets
                local coarse=recovery.coarseTrimApplied or s.coarseTrimApplied or {}
                return finishActive(actualMaps,coarse)
            end
            return sendRecoveryBatch("control",recovery.targetMaps,recovery.coarseTrimApplied)
        end
        local strict,strictReason=self:systemsGuard(io,now,s,false,true)
        if not strict then
            if TelemetryRecovery.isTransientGuardFault(io,s,now,strictReason,self) then
                return wait(strictReason,true)
            end
            self:stopSystems(io,strictReason,now);return false
        end
        for _,q in ipairs(QUADS) do
            local ok,why=verifyMap(io.nodes[q],q,recovery.targetMaps[q])
            if not ok then self:stopSystems(io,why,now);return false end
        end
        return finishActive(recovery.targetMaps,recovery.coarseTrimApplied)
    end

    local actualMaps,actualCoarse,mismatch,mismatchReason=readRetainedMaps(s.pending~=nil,false)
    if not actualMaps then return false end
    recovery.targetMaps=copyMaps(actualMaps)
    recovery.mismatchReason=mismatchReason
    reconcileRecoveryMaps(s,recovery,actualMaps,actualCoarse)

    if mode=="control" then
        if mismatch then
            return sendRecoveryBatch("control",actualMaps,actualCoarse)
        end
        return finishActive(actualMaps,actualCoarse)
    elseif mode=="probe" then
        if s.phase=="PROBING" or s.phase=="VERIFYING" then
            return finishActive(actualMaps,actualCoarse)
        end
        if not probeEnvelopeReady(false) then return false end
        return sendRecoveryBatch("control",actualMaps,actualCoarse)
    elseif mode=="expired" or mode=="mixed" then
        local probeMaps=recoveryProbeMaps(io,actualMaps)
        recovery.probeTargets=copyMaps(probeMaps)
        return sendRecoveryBatch("probe",probeMaps,actualCoarse)
    end
    return wait("WAITING FOR ALL LIFT NODES TO REACH A CONSISTENT LEASE STATE",false)
end
-- Section: Systems control | Startup, measured dynamics and bounded provider demand.
-- Summary: Measure stable hover duration near the selected altitude and report capture readiness.
function Flight:systemsCaptureReady(s,v,now,supportSettled,actualRatio)
    local liftReady=supportSettled and math.abs(actualRatio-1)<=self.config.lift_balance_tolerance_fraction
    local distance=math.abs(s.target-v.altitude)
    local normal=liftReady and distance<=5 and math.abs(v.verticalSpeed)<=self.config.hover_max_vertical_speed
    local wide=liftReady and distance<=10 and v.verticalSpeed>-.5 and v.verticalSpeed<.5
    if normal then s.hoverSince=s.hoverSince or now else s.hoverSince=nil end
    if wide then s.wideHoverSince=s.wideHoverSince or now else s.wideHoverSince=nil end
    if normal or wide then s.reason="CAPTURING STABLE HOVER" end
    return (s.hoverSince~=nil and now-s.hoverSince>=self.config.hover_capture_seconds) or
        (s.wideHoverSince~=nil and now-s.wideHoverSince>10)
end
-- Summary: Verify pending command results and transfer acknowledged startup or control maps.
local function systemsAcknowledgeBatch(self,io,now,s)
    local allApplied=true
    for _,q in ipairs(QUADS) do
        local pending=s.pending[q]
        local node=io.nodes[q]
        -- A fresh response for this sequence can explicitly reject the
        -- command. Report its rejection when the received sequence matches
        -- this batch and the applied sequence still refers to an earlier command.
        if node.lastReceivedSeq==pending.seq and node.lastAppliedSeq~=pending.seq then
            for _,fault in ipairs(node.faults or {}) do
                if type(fault)=="string" and fault:match("^SYSTEMS") then
                    TelemetryRecovery.suspend(self,s,now,q.." "..fault)
                    self:updateSystemsRecovery(io,now,s);return
                end
            end
        end
        if io:commandWasApplied(q,pending.seq,pending.targets) then
            s.appliedMaps[q]=clone(pending.targets)
        else
            allApplied=false
            if now-pending.sentAt>SYSTEMS_ACK_TIMEOUT_SECONDS then
                TelemetryRecovery.suspend(self,s,now,q.." SYSTEMS COMMAND ACK TIMEOUT")
                self:updateSystemsRecovery(io,now,s);return
            end
        end
    end
    if not allApplied then
        self.systemsSnapshot=FlightSnapshot.guidedRun(s,true,false,{
            desiredLiftRatio=s.lastDesiredRatio})
        return
    end
    local stage=s.batchStage
    if stage=="control" then
        local ackWait=0
        for _,q in ipairs(QUADS) do
            local pending=s.pending[q]
            if pending and finite(pending.sentAt) then ackWait=math.max(ackWait,now-pending.sentAt) end
        end
        s.lastAckWaitSeconds=ackWait
    end
    s.pending=nil
    if stage=="control" and (s.phase=="MAIN_LIFT" or s.phase=="READY") then
        self:observeSystemsPidAfterAck(io,s,now)
    end
    if stage=="probe" then
        if s.phase=="PROBING" then
            beginProbeVerification(s,now)
        else
            s.renewing=false;s.renewAt=now+SYSTEMS_PROBE_RENEW_SECONDS
        end
        return
    end
    local controlTargetsChanged=stage=="control" and
        systemsBulkTargetsChanged(s.batchTargets,s.currentTargets,io.nodes)
    s.currentTargets=copyMaps(s.batchTargets);s.lastControlAt=now
    if stage=="control" then s.coarseTrimApplied=clone(s.batchCoarseTrimApplied or {}) end
    if controlTargetsChanged then s.lastTargetAppliedAt=now end
    if s.phase=="VENT_IGNITION" then
        local gasInfo=s.initialGasTarget
        if gasInfo and gasInfo.waitingForCapacity and not s.seedBatchPendingAck then
            gasInfo.bootstrapAppliedM3PerChamberByQuadrant=systemsProviderTargetTotals(io,s.currentTargets)
            gasInfo.status="WAITING_FOR_VERIFIED_CAPACITY"
            gasInfo.controlMapPendingAck=false
            s.phase="VERIFYING";s.phaseStartedAt=now;s.reason="WAITING FOR VERIFIED BALANCED CAPACITY FOR INITIAL GAS TARGET"
            resetAcquisitionClocks(s,now)
            self.systemsSnapshot={active=true,available=false,phase=s.phase,pending=false,complete=false,
                target=s.target,reason=s.reason,initialGasTarget=clone(gasInfo)}
            return
        end
        if gasInfo then
            local actualTotals,actualReason=systemsProviderTargetTotals(io,s.currentTargets)
            if actualTotals then gasInfo.appliedM3PerChamberByQuadrant=actualTotals end
            gasInfo.controlMapPendingAck=false;gasInfo.waitingForCapacity=false
            if gasInfo.requestedM3PerChamber>0 and s.seedBatchPendingAck then
                gasInfo.seeded=true
                gasInfo.status=gasInfo.limited and "APPLIED_LIMITED" or "APPLIED"
            elseif gasInfo.requestedM3PerChamber>0 then
                gasInfo.seeded=false;gasInfo.status="LIMITED_NOT_APPLIED"
                gasInfo.reason=gasInfo.limitReason or actualReason or "INITIAL GAS TARGET WAS NOT APPLIED"
                gasInfo.limited=true
            else
                gasInfo.seeded=false;gasInfo.status="DISABLED"
            end
            s.seedBatchPendingAck=false
        end
        s.lastLiftRatio=nil;s.lastLiftProgressAt=now;s.reason="BUILDING LIFT TO TARGET"
        enterMainLift(self,io,s,now,true)
    end
    return
end

-- Summary: Validate a boiler efficiency readback as a fraction in the range [0, 1].
local function boilerEfficiencyValid(provider)
    local efficiency=provider.boilerEfficiency
    return provider.boilerEfficiencyValid==true and finite(efficiency) and efficiency>=0 and efficiency<=1
end

-- Summary: Check every steam vent's boiler reading against full startup efficiency.
function Flight:systemsBoilersReady(io)
    for _,q in ipairs(QUADS) do
        for name,p in pairs(io.nodes[q] and io.nodes[q].providers or {}) do
            if p.controlRole=="bulk" then
                if not boilerEfficiencyValid(p) then
                    return false,q.."/"..name.." BOILER EFFICIENCY UNAVAILABLE; CHECK BOILER"
                end
                if p.boilerEfficiency<1 then
                    return false,q.."/"..name.." LOW BOILER EFFICIENCY "..
                        string.format("%.1f%%",p.boilerEfficiency*100).."; CHECK BOILER (REQUIRED 100%)"
                end
            end
        end
    end
    return true
end

-- Summary: Find the bulk vent boiler that blocks a start: unreadable first, otherwise the lowest reading below the minimum.
-- Returns nil when every bulk vent boiler reads at least SYSTEMS_BOILER_MINIMUM_EFFICIENCY.
function Flight:systemsBoilerFault(io)
    local unavailable,lowest
    for _,q in ipairs(QUADS) do
        for name,p in pairs(io.nodes[q] and io.nodes[q].providers or {}) do
            if p.controlRole=="bulk" then
                local label=q.."/"..tostring(name):sub(1,24)
                if not boilerEfficiencyValid(p) then
                    unavailable=unavailable or label
                elseif p.boilerEfficiency<SYSTEMS_BOILER_MINIMUM_EFFICIENCY and
                    (not lowest or p.boilerEfficiency<lowest.efficiency) then
                    lowest={label=label,efficiency=p.boilerEfficiency}
                end
            end
        end
    end
    if unavailable then return unavailable.." BOILER EFFICIENCY UNAVAILABLE" end
    if lowest then
        return string.format("%s BOILER %.1f%% (MINIMUM %d%%)",lowest.label,lowest.efficiency*100,
            SYSTEMS_BOILER_MINIMUM_EFFICIENCY*100)
    end
    return nil
end

-- Summary: Wait for boiler readiness, verify the startup envelope and send the initial control map.
-- Boiler gate: every bulk vent boiler must read 100%. After SYSTEMS_BOILER_WAIT_SECONDS the start
-- is refused if any boiler is below SYSTEMS_BOILER_MINIMUM_EFFICIENCY or unreadable, and otherwise
-- continues with a warning naming the boiler that is still below 100%.
local function systemsVerifyStartup(self,io,now,s,balanced,balancedReason)
    local boilersReady,boilerReason=self:systemsBoilersReady(io)
    local boilerAccepted=false
    if boilersReady then
        s.boilerWaitStartedAt=nil
    else
        s.boilerWaitStartedAt=s.boilerWaitStartedAt or now
        local waited=now-s.boilerWaitStartedAt
        if waited>=SYSTEMS_BOILER_WAIT_SECONDS then
            local fault=self:systemsBoilerFault(io)
            if fault then
                self:stopSystems(io,"START REFUSED: "..fault,now,
                    {phase=s.phase,boiler=fault,boilerWaitedSeconds=waited})
                return
            end
            boilerAccepted=true
        end
    end
    if boilerAccepted then
        s.boilerWaiting=nil;s.reason=nil
        s.warning="BOILER BELOW 100% AFTER "..SYSTEMS_BOILER_WAIT_SECONDS.." S; STARTING: "..boilerReason
    elseif not boilersReady then
        s.boilerWaiting=true;s.reason=boilerReason;s.warning=boilerReason;self.reason=boilerReason
        s.phaseStartedAt=now
        if now>=(s.renewAt or now) then
            s.renewing=true
            self:beginSystemsBatch(io,"probe",s.probeTargets,now)
        end
        self.systemsSnapshot={active=true,available=false,phase=s.phase,pending=s.pending~=nil,
            complete=false,target=s.target,reason=boilerReason,warning=boilerReason}
        return
    end
    if s.boilerWaiting then
        s.boilerWaiting=nil;s.reason=nil;s.warning=systemsWarning(io,s);s.phaseStartedAt=now
    end
    local envelopeReady,envelopeReason=self:systemsEnvelopeReady(io)
    if s.initialGasTarget and s.initialGasTarget.waitingForCapacity and
        (not envelopeReady or balanced.phase=="UNAVAILABLE" or balanced.phase=="INFEASIBLE") then
        s.reason=not envelopeReady and (envelopeReason or "WAITING FOR VERIFIED STARTUP GAS CAPACITY") or
            (balancedReason or balanced.reason or "WAITING FOR VERIFIED STARTUP GAS CAPACITY")
        self.systemsSnapshot=FlightSnapshot.guidedRun(s,false,false,{
            initialGasTarget=clone(s.initialGasTarget)})
        return
    end
    if envelopeReady then
        local maps=s.controlStartTargets
        if type(maps)~="table" then self:stopSystems(io,"VENT IGNITION TARGETS UNAVAILABLE",now);return end
        if balanced.phase=="UNAVAILABLE" or balanced.phase=="INFEASIBLE" then
            local why=balancedReason or balanced.reason or "BALANCED LIFT CAPACITY UNAVAILABLE"
            local canStartAtFloor=balanced.phase=="UNAVAILABLE" and
                (why:find("WAITING FOR BULK ENVELOPE CAPACITY",1,true) or
                 why:find("BALLOON CAPACITY UNAVAILABLE",1,true)) and
                self:isFloorOnlyTargets(io,maps,true,false,true)
            if canStartAtFloor then
                s.balancedReason=why
                if s.initialGasTarget and s.initialGasTarget.requestedM3PerChamber>0 then
                    s.initialGasTarget.waitingForCapacity=true
                    s.initialGasTarget.status="WAITING_FOR_VERIFIED_CAPACITY"
                    s.initialGasTarget.reason=why
                    s.initialGasTarget.bootstrapM3PerChamberByQuadrant=systemsProviderTargetTotals(io,maps)
                end
                s.phase="VENT_IGNITION"
                self:beginSystemsBatch(io,"control",maps,now);return
            end
            envelopeReady=false;envelopeReason=why
        else
            local capped,capReason=self:capBalancedTargets(io,maps,balanced)
            if not capped then
                envelopeReady=false;envelopeReason=capReason or "BALANCED PROVIDER FLOOR LIMIT UNAVAILABLE"
                s.balancedReason=envelopeReason
                balanced.phase="INFEASIBLE";balanced.reason=envelopeReason
            else
                maps=capped
                local seedInfo
                local seedMaps,info,seedReason=self:systemsStartupGasSeedTargets(io,maps,balanced,s)
                seedInfo=info
                local seedWillApply=seedMaps~=nil and info.requestedM3PerChamber>0
                if not seedMaps then
                    seedMaps=maps
                    seedInfo=s.initialGasTarget or info
                    seedInfo.waitingForCapacity=false
                    if seedInfo.requestedM3PerChamber>0 then
                        seedInfo.limited=true
                        seedInfo.limitReason=seedReason or "INITIAL GAS TARGET COULD NOT BE SAFELY ALLOCATED"
                    end
                end
                local seedCapped,seedCapReason,seedLimited=self:capBalancedTargets(io,seedMaps,balanced)
                if not seedCapped then
                    envelopeReady=false;envelopeReason=seedCapReason or "INITIAL GAS TARGET CAPACITY UNAVAILABLE"
                    s.balancedReason=envelopeReason
                    return
                end
                local planned,plannedReason=systemsProviderTargetTotals(io,seedCapped)
                if not planned then
                    self:stopSystems(io,plannedReason or "INITIAL GAS TARGET MAP INVALID",now);return
                end
                seedInfo.plannedM3PerChamberByQuadrant=planned
                seedInfo.waitingForCapacity=false
                seedInfo.controlMapPendingAck=true
                if seedLimited then
                    seedInfo.limited=true
                    seedInfo.limitReason=seedInfo.limitReason or seedCapReason or
                        "WEAKEST BALANCED CAPACITY REDUCED THE INITIAL GAS TARGET"
                    balanced.capApplied=true;balanced.demandLimited=true
                end
                seedInfo.status=seedInfo.requestedM3PerChamber>0 and "ACKNOWLEDGMENT_PENDING" or "DISABLED"
                s.initialGasTarget=seedInfo
                s.seedBatchPendingAck=seedWillApply
                seedCapped=retainActiveBulk(seedCapped,s.retainedBulk)
                maps=seedCapped
                s.controlStartTargets=copyMaps(seedCapped)
                s.phase="VENT_IGNITION"
                self:beginSystemsBatch(io,"control",maps,now);return
            end
        end
    end
    s.reason=envelopeReason or "WAITING FOR PROBE BALLOON DATA"
    if now-s.phaseStartedAt>SYSTEMS_ENVELOPE_TIMEOUT_SECONDS then
        self:stopSystems(io,(envelopeReason or "BALLOON DATA UNAVAILABLE").."; PROBE TIMED OUT",now);return
    end
    if now>=s.renewAt then
        s.renewing=true;s.phase="VERIFYING"
        self:beginSystemsBatch(io,"probe",s.probeTargets,now);return
    end
    self.systemsSnapshot=FlightSnapshot.guidedRun(s,false,false)
    return
end

-- Summary: Measure the coarse trim remaining after provider target clipping.
-- Measure the bulk trim actually retained after balanced-capacity clipping.
-- Reads base and capped provider maps; returns per-quadrant bulk deltas only.
-- Uses the final clipped output rather than the pre-cap allocation.
local function cappedCoarseTrim(io,base,capped)
    local applied={}
    for _,q in ipairs(QUADS) do
        applied[q]={}
        for name,provider in pairs(io.nodes[q].providers or {}) do
            if provider.controlRole=="bulk" and finite(capped[q][name]) and finite(base[q][name]) then
                applied[q][name]=capped[q][name]-base[q][name]
            end
        end
    end
    return applied
end

-- Summary: Bound lift targets and apply steam trim in the order required by the active controller.
local function finalizeLiftTargets(self,io,base,model,now)
    if self.systems.run then
        -- Cap the common demand before allocating paired changes so later
        -- per-quadrant clipping cannot turn trim into a net lift command.
        local bounded,reason,limited=self:capBalancedTargets(io,base,model)
        if not bounded then return nil,reason,limited end
        local balance=self.systems.run.balance
        if balance then
            -- A capacity clamp can make the original average unreachable.
            -- Check fill against the safe batch, retaining the frozen request.
            balance.limits=limited and systemsProviderTargetTotals(io,bounded) or nil
            return bounded,reason,limited,bounded
        end
        return self:applyCoarseSteamTrim(io,bounded,model,now),reason,limited,bounded
    end
    local trimmed=self:applyCoarseSteamTrim(io,base,model,now)
    return self:capBalancedTargets(io,trimmed,model)
end

-- Summary: Release the slow climb once airborne pitch settles, independently of distance to SEL ALT.
local function captureLaunchPitch(self,io,s,v,now)
    if not s.launchLevelTarget then return end
    local trim,rates=self.leveling.trimStatus,self.leveling.levelRates
    local stable=s.launchAirborne and v.altitude>=s.startAltitude+LAUNCH_LEVEL_CLEARANCE_BLOCKS and trim and
        finite(v.verticalSpeed) and
        not trim.grounded and finite(trim.pitchHeightError) and
        math.abs(trim.pitchHeightError)<=math.max(0.25,self.config.trim_deadband_blocks) and
        rates and rates.at==now and finite(rates.pitch) and math.abs(rates.pitch)<=LEVEL_LEARNING_MAX_RATE and
        math.abs(v.verticalSpeed)<=math.max(self.config.hover_max_vertical_speed or 0.2,(self.config.startup_max_vertical_speed or self.config.max_vertical_speed or 1)*0.05)
    if not stable or (s.launchLevelSampleAt and now-s.launchLevelSampleAt>SYSTEMS_SAMPLE_GAP_SECONDS) then
        s.launchLevelSince=nil
    end
    s.launchLevelSampleAt=stable and now or nil
    if not stable then return end
    s.launchLevelSince=s.launchLevelSince or now
    if now-s.launchLevelSince<math.max(s.launchDurationSeconds or 0,io.config.network.sample_interval_seconds) then return end
    s.launchLevelTarget=nil
    s.reason="LAUNCH LEVEL; ACQUIRING SEL ALT"
end

-- Summary: Retain the acknowledged lift split after a steady airborne hover.
local function captureLiftShares(self,io,s,v,now)
    if s.liftShares then return end
    local trim,rates=self.leveling.trimStatus,self.leveling.levelRates
    local eligible=s.phase=="READY" or (s.launchLevelTarget and s.launchAirborne)
    local stable=eligible and s.airborne and not s.pending and not s.telemetryRecovery and
        trim and not trim.grounded and not trim.authorityLimited and not trim.coarseSteamTrimReason and
        (trim.verticalDragPitchTrim or 0)==0 and
        finite(trim.pitchHeightError) and finite(trim.rollHeightError) and
        math.abs(trim.pitchHeightError)<=self.config.trim_deadband_blocks and
        math.abs(trim.rollHeightError)<=self.config.trim_deadband_blocks and
        rates and rates.at==now and finite(rates.pitch) and finite(rates.roll) and
        math.abs(rates.pitch)<=LEVEL_LEARNING_MAX_RATE and math.abs(rates.roll)<=LEVEL_LEARNING_MAX_RATE and
        finite(v.verticalSpeed) and math.abs(v.verticalSpeed)<=self.config.hover_max_vertical_speed and
        finite(v.altitude) and math.abs(v.altitude-(s.launchLevelTarget or s.target))<=1.5
    local shares=stable and LiftModel.captureShares(io)
    if not shares then s.liftShareSince=nil;s.liftShareSampleAt=nil;return end
    if not s.liftShareSampleAt or now-s.liftShareSampleAt>SYSTEMS_SAMPLE_GAP_SECONDS then
        s.liftShareSince=now
    end
    s.liftShareSampleAt=now
    if now-s.liftShareSince>=math.max(io.config.network.sample_interval_seconds,
        s.launchLevelTarget and (s.launchDurationSeconds or 0) or (self.config.hover_capture_seconds or 5)) then
        s.liftShares=shares
    end
end

-- Summary: Advance altitude guidance on fresh control intervals, cap provider targets and issue the next batch.
local function systemsActiveControl(self,io,now,s,balanced)
    local c=self.config;local v=io.vessel
    local lift=0;for _,q in ipairs(QUADS) do lift=lift+io.nodes[q].balloon.lift end
    -- The raw getter excludes both gravity and the local pressure multiplier.
    local actualRatio=lift*airPressure(v)/v.mass
    local responseSeconds=math.max(c.hover_capture_seconds or 5,1)
    local maxVs=c.max_vertical_speed or 1
    local desiredVs=self.vertical.verticalTarget or clamp((s.target-v.altitude)/responseSeconds,-maxVs,maxVs)
    local dynamics=s.dynamics or {}
    local measuredLiftRate=finite(dynamics.projectedLiftRate) and dynamics.projectedLiftRate or dynamics.liftRate
    local supportTarget=finite(s.lastDesiredRatio) and s.lastDesiredRatio or 1
    local supportTolerance=math.min(c.lift_balance_tolerance_fraction,
        math.max(0.005,(c.hover_max_vertical_speed or 0.2)/
            (math.abs(v.environment.gravity.y)*math.max(responseSeconds,1))))
    local supportSettled=math.abs(actualRatio-supportTarget)<=supportTolerance and
        not (actualRatio<supportTarget and finite(measuredLiftRate) and
            measuredLiftRate< -supportTolerance/math.max(responseSeconds,1))
    if s.phase=="MAIN_LIFT" and not s.launchLevelTarget then
        if self:systemsCaptureReady(s,v,now,supportSettled,actualRatio) then
            self:captureSystemsBaseline(io,s,now)
        end
    end
    if now-s.lastControlAt<io.config.network.sample_interval_seconds then
        self.systemsSnapshot=FlightSnapshot.guidedRun(s,false,s.phase=="READY",{
            desiredLiftRatio=s.lastDesiredRatio,
            liftRatio=actualRatio,verticalSpeedTarget=desiredVs})
        return
    end
    local dt=now-s.lastControlAt
    if dt<=0 or dt>SYSTEMS_SAMPLE_GAP_SECONDS then
        self:stopSystems(io,"SYSTEMS CONTROL SAMPLE GAP",now,{phase=s.phase,
            elapsedSeconds=dt,sampleGapLimitSeconds=SYSTEMS_SAMPLE_GAP_SECONDS,
            lastControlAt=s.lastControlAt,lastTargetCommandAt=s.lastTargetCommandAt})
        return
    end
    local pidDt=now-(s.lastPidAt or s.lastControlAt)
    if pidDt<=0 or pidDt>SYSTEMS_SAMPLE_GAP_SECONDS then
        self:stopSystems(io,"SYSTEMS PID SAMPLE GAP",now,{phase=s.phase,
            elapsedSeconds=pidDt,sampleGapLimitSeconds=SYSTEMS_SAMPLE_GAP_SECONDS,
            lastPidAt=s.lastPidAt,lastTargetCommandAt=s.lastTargetCommandAt})
        return
    end
    local actuatorElapsed=now-(s.lastTargetCommandAt or s.lastControlAt)
    local slewDt=finite(actuatorElapsed) and actuatorElapsed>0 and
        math.min(actuatorElapsed,SYSTEMS_MAX_SLEW_CATCHUP_SECONDS) or dt
    s.lastControlAt=now
    -- Calculate acquisition demand only after the previous four-quadrant
    -- batch was acknowledged. The feed-forward comes from validated mass,
    -- local pressure, gravity, gas composition and current bulk output; the
    -- existing slew/taper/balanced-cap path remains the only actuator route.
    local outerIBefore,innerIBefore=self.vertical:integrals()
    local wasLeveling=s.forceLevel
    s.lastLiftCalculationAt=now
    local desiredRatio=1
    if s.phase=="MAIN_LIFT" then
        desiredRatio=self:systemsAcquisitionControl(io,s,pidDt,actualRatio,now,slewDt)
        desiredVs=self.vertical.verticalTarget or 0
        if s.acquisitionPidActive then
            local trimOk,trimReason=self:updateTrim(io,s.baseline,pidDt,slewDt,now)
            if not trimOk then self:stopSystems(io,trimReason or "SYSTEMS TRIM DATA UNAVAILABLE",now);return end
        end
    end
    local maps,direction,allAtMaximum,curveTelemetry
    if s.phase=="READY" then
        self.target=s.target
        local mapReason
        maps,mapReason=self:systemsHoldTargets(io,s,pidDt,actualRatio,now,slewDt)
        if not maps then self:stopSystems(io,mapReason or "SYSTEMS HOLD DATA UNAVAILABLE",now);return end
        if wasLeveling and not s.forceLevel then outerIBefore,innerIBefore=0,0 end
        if not s.forceLevel then pcall(self.rememberHoverOffset,self,io.vessel,s,actualRatio,now) end
        if not s.forceLevel then pcall(self.autoEnablePropulsion,self,io,s,now) end
        desiredRatio=finite(s.lastDesiredRatio) and s.lastDesiredRatio or desiredRatio
    else
        maps,direction,allAtMaximum,curveTelemetry=self:systemsControlTargets(io,s,dt,desiredRatio,actualRatio,now,slewDt)
        s.curve=curveTelemetry.curve
        s.demandProgress=curveTelemetry.demandProgress
        s.capacityProgress=curveTelemetry.capacityProgress
        s.capacityLimited=curveTelemetry.capacityLimited
        s.fastBoost=curveTelemetry.fastBoost
        s.warning=systemsWarning(io,s)
        if direction>0 and allAtMaximum then
            self.vertical:restoreIntegrals(outerIBefore,innerIBefore)
        end
    end
    if s.phase=="MAIN_LIFT" and s.acquisitionPidActive and s.initialGasTarget and
        s.initialGasTarget.seeded==true and finite(s.initialGasTarget.requestedM3PerChamber) and
        s.initialGasTarget.requestedM3PerChamber>0 then
        local demandCapped,capReason,capInfo=capSeededStartupSupportTargets(io,maps,desiredRatio,self.config)
        if not demandCapped then self:stopSystems(io,capReason or "STARTUP SEED SUPPORT CAP FAILED",now);return end
        maps=demandCapped
        s.initialGasTarget.dynamicDemandMaximumM3PerChamber=capInfo and capInfo.maximumM3PerChamber
        s.initialGasTarget.dynamicDemandCapApplied=capInfo and capInfo.limited==true or false
        s.initialGasTarget.dynamicDemandFloorLimited=capInfo and capInfo.floorLimited==true or false
        if capInfo and capInfo.limited then
            self.vertical:restoreIntegrals(outerIBefore,innerIBefore)
        end
    end
    s.lastPidAt=now
    local baseMaps=copyMaps(maps)
    local capped,capReason,capacityLimited,trimBase=finalizeLiftTargets(self,io,baseMaps,balanced,now)
    if not capped then
        balanced.phase="INFEASIBLE";balanced.reason=capReason or "BALANCED PROVIDER FLOOR LIMIT UNAVAILABLE"
        s.balancedReason=balanced.reason;s.reason=balanced.reason
        if s.currentTargets then
            self:beginSystemsBatch(io,"control",s.currentTargets,now)
        end
        self.systemsSnapshot=FlightSnapshot.activeRun(s,s.pending~=nil,s.phase=="READY",{
            liftRatio=actualRatio,balancedLift=balanced})
        return
    end
    maps=capped
    if capacityLimited then
        self.saturated=true
        self.vertical:restoreIntegrals(outerIBefore,innerIBefore)
    end
    if balanced.targetUnreachable then s.balancedReason=balanced.reason end
    if s.phase~="READY" and direction>0 and allAtMaximum and
        not capacityLimited and not balanced.targetUnreachable then
        if not s.lastLiftRatio or actualRatio>s.lastLiftRatio+SYSTEMS_LIFT_PROGRESS_EPSILON then
            s.lastLiftProgressAt=now
        elseif now-s.lastLiftProgressAt>=math.max(60,(c.hover_capture_seconds or 5)*4) then
            self:stopSystems(io,"MAXIMUM VENT CEILINGS; LIFT NOT INCREASING",now);return
        end
    elseif s.phase~="READY" then s.lastLiftProgressAt=now end
    s.lastLiftRatio=actualRatio
    local appliedCoarse=cappedCoarseTrim(io,trimBase or baseMaps,maps)
    captureLiftShares(self,io,s,v,now)
    if self.systemsPauseJob and self:updateSystemsPause(io,now) then return end
    local sent=self:beginSystemsBatch(io,"control",maps,now,appliedCoarse)
    if s.phase=="MAIN_LIFT" and sent and self.systems.run==s and not s.telemetryRecovery then
        captureLaunchPitch(self,io,s,v,now)
    elseif s.phase=="READY" and sent and not s.forceLevel then
        self:rememberLevelBias(now,s,io.vessel)
    end
    self.systemsSnapshot=FlightSnapshot.guidedRun(s,true,s.phase=="READY",{
        liftRatio=actualRatio,desiredLiftRatio=desiredRatio,
        verticalSpeedTarget=self.vertical.verticalTarget or desiredVs,effort=self.vertical.effort,
        saturated=self.saturated==true,fastBoost=s.fastBoost,balancedLift=balanced})
end

-- Summary: Advance startup, acquisition, recovery and altitude-hold target batches.
function Flight:updateSystems(io,now)
    local s=self.systems.run
    if not s or s.phase~="READY" or s.telemetryRecovery then
        self.learning.levelWindow=nil
        if not s or not s.launchAirborne or not s.launchLevelTarget or s.telemetryRecovery then
            self.leveling.steamBiasDwell=nil
        end
    end
    if not s then
        local prepared,reason=self:systemsPreflight(io,now)
        self.systemsAvailable=prepared~=nil;self.systemsBlockedReason=reason
        local previous=self.systems.lastOutcome
        self.systemsSnapshot={active=false,available=self.systemsAvailable==true,
            phase=previous and previous.phase or (self.systemsAvailable and "READY" or "IDLE"),pending=false,
            complete=false,target=previous and previous.target or nil,
            reason=reason or (previous and previous.reason or nil),
            abortReason=previous and previous.phase=="ABORTED" and previous.reason or nil,
            abortDetails=previous and previous.abortDetails or nil}
        return
    end
    local disconnectRequested=s.disconnectRequested
    s.disconnectRequested=nil
    if s.telemetryRecovery then
        self:updateSystemsRecovery(io,now,s)
        return
    end
    local good,fault,abortDetails=self:systemsGuard(io,now,s)
    if not good then
        self.learning.levelWindow=nil
        self.leveling.steamBiasDwell=nil
        if TelemetryRecovery.isTransientGuardFault(io,s,now,fault,self) then
            TelemetryRecovery.suspend(self,s,now,fault)
            self:updateSystemsRecovery(io,now,s)
        else self:stopSystems(io,fault,now,abortDetails) end
        return
    end
    local previousUpdateAt=s.lastSystemsUpdateAt
    if finite(previousUpdateAt) and now-previousUpdateAt>SYSTEMS_SAMPLE_GAP_SECONDS then
        self.learning.levelWindow=nil
        local pending=s.pending and s.pending[QUADS[1]]
        local pendingAckSeconds=pending and finite(pending.sentAt) and now-pending.sentAt or nil
        -- Scheduling gaps suspend integration and retain lift; recovery must
        -- revalidate live identity, providers, targets and ACKs before resuming.
        TelemetryRecovery.suspend(self,s,now,"SYSTEMS RUNTIME SAMPLE GAP")
        s.telemetryRecovery.sampleGapDetails={phase=s.phase,lastUpdateAt=previousUpdateAt,
            elapsedSeconds=now-previousUpdateAt,sampleGapLimitSeconds=SYSTEMS_SAMPLE_GAP_SECONDS,
            pendingAckSeconds=pendingAckSeconds}
        return
    elseif finite(previousUpdateAt) and now<previousUpdateAt then
        self:stopSystems(io,"SYSTEMS RUNTIME CLOCK MOVED BACKWARD",now,{phase=s.phase,
            lastUpdateAt=previousUpdateAt,elapsedSeconds=now-previousUpdateAt,
            sampleGapLimitSeconds=SYSTEMS_SAMPLE_GAP_SECONDS})
        return
    end
    s.lastSystemsUpdateAt=now
    -- A fresh node may have lost its renewable lease before the command's
    -- rejection arrives. Re-probe using the retained run instead of waiting
    -- for a matching rejected sequence or letting an ACK timeout abort it.
    if s.batchStage=="control" or s.phase=="READY" or s.phase=="MAIN_LIFT" then
        for _,q in ipairs(QUADS) do
            local node=io.nodes[q]
            if node.systemsStage==nil and node.systemsProbeReady~=true then
                TelemetryRecovery.suspend(self,s,now,q.." LIFT CONTROL LEASE LOST")
                self:updateSystemsRecovery(io,now,s);return
            end
        end
    end
    if disconnectRequested then
        -- Only hand over with fresh guarded telemetry and an airborne lift lease.
        local y=io.vessel.altitude
        if s.phase=="MAIN_LIFT" and s.launchAirborne and finite(y) and
            y>=s.startAltitude+LAUNCH_LEVEL_CLEARANCE_BLOCKS and
            y>=self.config.minimum_world_y and y<=self.config.altitude_ceiling then
            self.controls.targets.altitude=y
            s.launchLevelTarget=nil
            s.launchLevelSince=nil;s.launchLevelSampleAt=nil
            self.initialAcquisitionEnded=true
            s.reason="LAUNCH CANCELLED; HOLDING CURRENT ALTITUDE"
        end
    end
    self:observeSystemsDynamics(io,s,now)
    if s.phase=="MAIN_LIFT" and s.launchLevelTarget and
        io.vessel.altitude>=s.startAltitude+LAUNCH_LEVEL_CLEARANCE_BLOCKS and
        s.dynamics and finite(s.dynamics.actualRatio) and s.dynamics.actualRatio>=0.9 then
        s.launchAirborne=true
    end
    s.warning=systemsWarning(io,s)
    self.reason=s.reason or self.reason
    -- Pause settles at its own height while the pilot can preselect the next launch.
    local selected=self.systemsPauseJob and self.systemsPauseJob.altitude or
        (self.controls and self.controls.targets and self.controls.targets.altitude)
    if finite(selected) and selected>=self.config.minimum_world_y and selected<=self.config.altitude_ceiling then
        if s.target~=selected then s.supportCorrectionRemainders={} end
        s.target=selected
        if s.launchLevelTarget then s.launchLevelTarget=selected end
    end
    local balanced,balancedReason=self:balancedLiftModel(io,s.target,now)
    self.balancedLift=balanced;s.balancedLift=balanced
    if balanced.phase=="UNAVAILABLE" or balanced.phase=="INFEASIBLE" then
        s.balancedReason=balancedReason or balanced.reason or "BALANCED LIFT CAPACITY UNAVAILABLE"
    elseif balanced.targetUnreachable then
        s.balancedReason=balanced.reason
    else
        s.balancedReason=nil
    end
    if s.pending then
        return systemsAcknowledgeBatch(self,io,now,s)
    end
    if s.phase=="PROBING" then return end
    if s.phase=="VERIFYING" then
        return systemsVerifyStartup(self,io,now,s,balanced,balancedReason)
    end
    if s.phase=="VENT_IGNITION" then return end
    if s.phase~="MAIN_LIFT" and s.phase~="READY" then
        self:stopSystems(io,"INVALID SYSTEMS PHASE",now);return
    end
    if balanced.phase=="UNAVAILABLE" or balanced.phase=="INFEASIBLE" then
        s.reason=s.balancedReason or balanced.reason or "BALANCED LIFT CAPACITY UNAVAILABLE"
        if s.currentTargets and now-s.lastControlAt>=io.config.network.sample_interval_seconds then
            s.lastControlAt=now
            self:beginSystemsBatch(io,"control",s.currentTargets,now)
        end
        self.systemsSnapshot=FlightSnapshot.activeRun(s,s.pending~=nil,s.phase=="READY",{
            liftRatio=s.dynamics and s.dynamics.actualRatio,balancedLift=balanced})
        return
    end
    return systemsActiveControl(self,io,now,s,balanced)
end
-- Section: Flight lifecycle | Operator actions, runtime gates and cached presentation.
-- Summary: Copy a permitted navigator action into a bounded core request.
local function copyBridgeAction(value,depth,budget)
    local kind=type(value)
    if kind=="number" then if not finite(value) then error("nonfinite action",0) end;return value end
    if kind=="string" then if #value>2048 then error("action string too long",0) end;return value end
    if kind=="boolean" or kind=="nil" then return value end
    if kind~="table" or depth>4 then error("invalid action nesting",0) end
    local out={}
    for key,item in pairs(value) do
        budget.n=budget.n+1
        if budget.n>128 or type(key)~="string" and type(key)~="number" or
            type(key)=="string" and #key>128 or type(key)=="number" and not finite(key) then error("action size/key limit",0) end
        out[key]=copyBridgeAction(item,depth+1,budget)
    end
    return out
end
local function sameBridgeAction(a,b)
    if type(a)~=type(b) then return false end
    if type(a)~="table" then return a==b end
    for k,v in pairs(a) do if not sameBridgeAction(v,b[k]) then return false end end
    for k in pairs(b) do if a[k]==nil then return false end end
    return true
end
-- Summary: Correlate navigator requests with the current core session and dispatch accepted actions.
function Flight:bridgeRequest(io,message,now)
    local boot,seq=message.boot,message.seq
    if type(boot)~="string" or #boot==0 or #boot>128 or not boot:match("^[%w_%.%-:]+$") or
        not finite(seq) or seq%1~=0 or seq<1 or seq>io.config.network.max_sequence then
        return false,"INVALID BRIDGE REQUEST IDENTITY"
    end
    self.retiredBridgeBoots=self.retiredBridgeBoots or {}; self.bridgeBootOrder=self.bridgeBootOrder or {}
    if self.retiredBridgeBoots[boot] then return false,"RETIRED BRIDGE BOOT" end
    if self.bridgeBoot~=boot then
        if self.bridgeBoot then
            self.retiredBridgeBoots[self.bridgeBoot]=true
            self.bridgeBootOrder[#self.bridgeBootOrder+1]=self.bridgeBoot
            if #self.bridgeBootOrder>32 then self.retiredBridgeBoots[table.remove(self.bridgeBootOrder,1)]=nil end
        end
        -- Navigator owns presentation, not altitude authority. Its reboot
        -- changes request identity without stopping the core's running hold.
        self.maintenance.review=nil;self.tuning.review=nil;self.stopReview=nil
        if self.tuning.run then self:abortTuning(io,"BRIDGE RESTARTED") end
        self.bridgeBoot=boot; self.lastRequestSeq=0
        self.bridgeRequestResults={};self.bridgeRequestOrder={}
    end
    self.bridgeRequestResults=self.bridgeRequestResults or {};self.bridgeRequestOrder=self.bridgeRequestOrder or {}
    local copied,action=pcall(copyBridgeAction,message.action,0,{n=0})
    if not copied or type(action)~="table" or type(action.type)~="string" then return false,"INVALID BRIDGE ACTION" end
    local prior=self.bridgeRequestResults[seq]
    if prior then
        if not sameBridgeAction(prior.action,action) or prior.expiresAt~=message.expiresAt then return false,"BRIDGE REQUEST ID REUSED" end
        if prior.accepted==nil then return false,"COMMAND RESULT PENDING" end
        return prior.accepted,prior.reason
    end
    if seq<=self.lastRequestSeq then return false,"BRIDGE REQUEST REPLAY" end
    self.lastRequestSeq=seq
    local record={action=copyBridgeAction(action,0,{n=0}),expiresAt=message.expiresAt}
    self.bridgeRequestResults[seq]=record;self.bridgeRequestOrder[#self.bridgeRequestOrder+1]=seq
    if #self.bridgeRequestOrder>32 then self.bridgeRequestResults[table.remove(self.bridgeRequestOrder,1)]=nil end
    -- The navigator's wall-clock deadline prevents a queued command from
    -- becoming a surprise action after a long game/event-queue stall.
    if message.expiresAt~=nil and (not finite(message.expiresAt) or message.expiresAt<=now or message.expiresAt>now+60) then
        record.accepted=false;record.reason="COMMAND EXPIRED OR DEADLINE INVALID";return false,record.reason
    end
    local called,accepted,reason=pcall(function()
        if io.remoteAP then io.remoteAP:pilotAction(action) end
        return self:request(io,action,now)
    end)
    if not called then accepted,reason=false,"COMMAND ERROR; CHECK CORE: "..tostring(accepted):sub(1,160) end
    record.accepted,record.reason=accepted==true,reason
    return record.accepted,record.reason
end
-- ===================== ASSEMBLY GATE =====================
-- A blocked assembly gate cancels active lift calculations and PID tuning.
-- Applied provider ceilings are retained while command authority is released.
-- Pending tuning reviews and vent startup state are cleared.
-- An active systems run with uncertain assembly follows telemetry recovery.
-- Confirmed disassembly enters this blocked path.
-- Propulsion is stopped separately by Thrust; its endpoints ramp to zero.
-- Retained systems intent is evaluated by autoResumeSystems on later updates.
-- Summary: Suspend assembly-gated flight operations and retain their last applied lift settings.
function Flight:assemblyBlocked(io,now,reason)
    reason=reason or "VESSEL DISASSEMBLED"
    if self.tuning.run then self:abortTuning(io,reason) end
    if self.systems.run then self:stopSystems(io,reason,now) end
    if self.enabled then self:stop(reason) end
    self.tuning.review=nil
    self.hoverSince=nil;self.tuning.hoverSince=nil
    self.available=false;self.reason=reason
    self.systemsAvailable=false;self.systemsBlockedReason=reason
    local last=self.systems.lastOutcome
    self.systemsSnapshot={active=false,available=false,phase="BLOCKED",pending=false,complete=false,
        target=last and last.target or nil,reason=reason,
        abortReason=last and last.phase=="ABORTED" and last.reason or nil,
        abortDetails=last and last.abortDetails or nil}
    self.tuning.snapshot={available=false,active=false,reason=reason,result=self.tuning.result}
    self.leveling.trimStatus=nil
end
-- Sum saved provider ceilings in m3 per chamber. A pending restart or active
-- recovery supplies its intended map. Fresh chamber readbacks supply the
-- stored hardware settings after a cold boot or operator stop.
function Flight:retainedAssemblyGas(io,now)
    local checkpoint=self.restart and self.restart.saved
    local run
    if not self.emergency.latched then
        run=checkpoint and checkpoint.run
        local retained=self.systems.retainedRun
        if not run and self.systemsIntentActive and retained and
            (retained.phase=="READY" or retained.phase=="MAIN_LIFT") then run=retained end
    end
    local totals={}
    for _,q in ipairs(QUADS) do
        local map=run and TelemetryRecovery.retainedTargetMap(run,q)
        if type(map)=="table" and next(map) then
            local total=0
            local complete=true
            for name in pairs((run.providerRoles or {})[q] or {}) do
                if map[name]==nil then complete=false;break end
            end
            for _,amount in pairs(map) do
                if not finite(amount) or amount<0 then complete=false;break end
                total=total+amount
            end
            if complete and finite(total) then totals[q]=total end
        end
        if totals[q]==nil and io and io.nodes and io.nodeFresh and io:nodeFresh(q,now) then
            totals[q]=Flight.chamberStoredGas(io.nodes[q])
        end
    end
    return next(totals) and totals or nil
end

-- Read the stored m3 ceiling of each configured steam vent and the trim
-- probe. Return a total once the complete chamber reports valid targets.
function Flight.chamberStoredGas(node)
    if not node then return nil end
    local total,bulk,fine=0,0,0
    for _,provider in pairs(node.providers or {}) do
        if provider.present~=true or provider.targetValid~=true or
            not finite(provider.targetAmount) or provider.targetAmount<0 then return nil end
        if provider.controlRole=="bulk" then bulk=bulk+1
        elseif provider.controlRole=="fine" then fine=fine+1
        else return nil end
        total=total+provider.targetAmount
    end
    local expected=node.steamCount or 8
    if expected>0 and bulk==expected and fine==1 and finite(total) then return total end
end
-- Summary: Publish the validated altitude/input authority context to chamber controllers.
function Flight:renewLiftControlContext(io,now)
    local controls=self.controls
    local assembled,_,assembly=Flight.assemblyGate(io,now)
    local assemblyUnknown=not assembled and (not assembly or assembly.state~="DISASSEMBLED")
    if self.systems.run and assemblyUnknown and not self.systems.run.telemetryRecovery then
        TelemetryRecovery.suspend(self,self.systems.run,now,"ASSEMBLY STATE UNKNOWN")
    end
    if self.systems.run and assembled and not self.systems.run.telemetryRecovery then
        local guarded,guardReason=self:systemsGuard(io,now,self.systems.run)
        if not guarded and TelemetryRecovery.isTransientGuardFault(io,self.systems.run,now,guardReason,self) then
            TelemetryRecovery.suspend(self,self.systems.run,now,guardReason)
        end
    end
    local telemetrySuspended=self.systems.run and self.systems.run.telemetryRecovery~=nil
    local assemblySuppressed=not assembled
    local selected=controls and controls.targets and controls.targets.altitude or nil
    local inputsActive=false
    if controls and type(controls.fresh)=="function" then
        local fresh=controls:fresh(io,now)
        inputsActive=fresh==true and controls.available==true
    end
    if telemetrySuspended or assemblySuppressed then inputsActive=false end
    local limits=self.config or {}
    local altitudeValid=not telemetrySuspended and not assemblySuppressed and finite(selected) and finite(limits.minimum_world_y) and
        finite(limits.altitude_ceiling) and selected>=limits.minimum_world_y and selected<=limits.altitude_ceiling
    local activeSystemsPhase=not self.systems.run or self.systems.run.phase=="READY" or
        (self.systems.run.phase=="MAIN_LIFT" and self.systems.run.acquisitionPidActive==true)
    local pidCandidate=self.enabled==true and not self.shutdownJob and not self.emergency.latched and
        not self.tuning.run and (not self.maintenance.job or self.maintenance.job.operation=="probe_cycle") and activeSystemsPhase and
        not telemetrySuspended and not assemblySuppressed
    local pidActive=false
    if pidCandidate and altitudeValid and inputsActive then
        if self.systems.run then
            local guarded=self:systemsGuard(io,now,self.systems.run)==true
            if self.systems.run.phase=="MAIN_LIFT" then
                local feedForward=self:systemsHoverFeedForward(io,self.systems.run,now)
                pidActive=guarded and feedForward~=nil
                if not pidActive then self.systems.run.acquisitionPidActive=false end
            else
                local feedForward,feedReason=self:systemsHoverFeedForward(io,self.systems.run,now)
                pidActive=guarded and feedForward~=nil
                self.systems.run.acquisitionPidActive=pidActive
                self.systems.run.feedForwardReason=feedReason
            end
        else
            pidActive=self:check(io,now)==true
        end
    end
    local context={selectedAltitude=altitudeValid and selected or nil,
        pidActive=pidActive,inputsActive=inputsActive}
    self.liftControlContext=context
    if type(io.sendLiftControlContext)=="function" then
        for _,q in ipairs(QUADS) do pcall(io.sendLiftControlContext,io,q,context) end
    end
    return context
end
-- Rebind a fresh Sable association across retained control references.
-- Summary: Adopt a fresh Sable UUID across retained control references and persistent selections.
function Flight:adoptVesselIdentity(io,now)
    local v=io.vessel or {}
    local observed=(io.primaryReadings or {}).uuid
    local stale=(io.config.network or {}).sensor_stale_seconds or 18
    if v.valid~=true or not observed or observed.value~=v.uuid or not finite(observed.at) or
        now<observed.at or now-observed.at>stale or
        (self.vesselAdoptedAt and observed.at<=self.vesselAdoptedAt) then return end
    local old=self.uuid or (self.systems.run or {}).uuid or (self.controls or {}).uuid
    if not old or old==v.uuid then return end
    local track=io.assemblyTrack
    local uncertain=not track or track.error~=nil or not finite(track.definiteAt) or
        now-track.definiteAt>stale
    if not uncertain then return end
    self.vesselAdoptedAt=observed.at
    -- Summary: Update matching retained vessel UUID references through the operation's nested records.
    local function rebind(value,depth,seen)
        if type(value)~="table" or depth>8 or seen[value] then return end
        seen[value]=true
        for key,item in pairs(value) do
            if (key=="uuid" or key=="headingTargetUuid" or key=="speedTargetUuid") and item==old then
                value[key]=v.uuid
            elseif type(item)=="table" then rebind(item,depth+1,seen) end
        end
    end
    for _,value in ipairs({self,self.controls,io.autopilot or {},io.positionAnchor or {},
        io.controlPresets or {}}) do rebind(value,0,{}) end
    if self.restart and self.restart.saved then self.restart:write(self.restart.saved) end
    if io.controlPresets then io.controlPresets:update(io,self,now) end
    emitCoreLog("Vessel association updated: "..old.." -> "..v.uuid,"core.identity")
end

-- Summary: Update cockpit state, retained intent and the current altitude-control lifecycle.
function Flight:update(io,now)
    self:adoptVesselIdentity(io,now)
    Settings.ensure(io.config)
    if self.controls then self.controls:update(io,now) end
    self.settingsEntries=Settings.entries(io.config,self.settingsEntries,self.settingsConfig)
    self.settingsConfig=io.config
    local powerReason=Thrust.powerBlockReason(io,now)
    if powerReason and (io.config.thrust or {}).enabled==true then
        -- A power trip takes precedence over this launch's automatic propulsion engagement.
        if self.systems.run then self.systems.run.propulsionAutoDone=true end
        self:disablePropulsionForStop(io,now,powerReason)
    end
    if self.systems.run then self:setSystemsIntent(true)
    elseif not self.emergency.latched then pcall(self.autoResumeSystems,self,io,now) end
    if self.emergency.latched then
        if self.emergency.disarmJob then self:updateLiftDisarm(io,now)
        else self:updateEmergencyLiftKill(io,now) end
        self.available=false;self.systemsAvailable=false
        if self.emergency.latched then
            self.reason=self.emergency.disarmJob and self.emergency.disarmJob.reason or "EMERGENCY LIFT KILL LATCHED; DISARM KILL FIRST"
            self.systemsBlockedReason=self.reason
            self.systemsSnapshot={active=false,available=false,phase="BLOCKED",pending=false,complete=false,reason=self.reason}
        end
        return
    end
    self:renewLiftControlContext(io,now)
    -- Sending four control-context messages may yield while the input worker
    -- publishes a newer completion timestamp. Evaluate subsequent gates using
    -- the shared live clock, matching the snapshot and assembly-gate behavior.
    if io and type(io.nowSeconds)=="function" then
        local ok,current=pcall(io.nowSeconds,io)
        if ok and finite(current) and (not finite(now) or current>now) then now=current end
    end
    if self.stopReview and now>self.stopReview.expires then self.stopReview=nil end
    if self.shutdownJob then self:updateShutdown(io,now);self.available=false;return end
    local handlingPause=self:updateSystemsPause(io,now)
    if self.systemsPaused then
        local verified=Flight.assemblyGate(io,now) and self:verifySystemsPause(io,now,self.systemsPaused)
        self.systemsSnapshot={active=true,available=false,phase="PAUSED",pauseVerified=verified==true,
            reason=not verified and "PAUSED LIFT READBACK UNAVAILABLE" or nil}
        self.available=false
        return
    end
    if handlingPause then
        self.systemsSnapshot={active=true,available=false,phase="PAUSING",pending=true,reason=self.systemsPauseJob.reason}
        self.available=false
        return
    end
    self.maintenanceSnapshot=self:maintenanceState(io,now)
    local assembled,assemblyReason,assembly=Flight.assemblyGate(io,now)
    self.assembly=assembly
    self:updateMaintenance(io,now)
    if not assembled then
        if self.systems.run and assembly and assembly.state~="DISASSEMBLED" then
            TelemetryRecovery.suspend(self,self.systems.run,now,assemblyReason or "ASSEMBLY STATE UNKNOWN")
            self:updateSystemsRecovery(io,now,self.systems.run)
            self.available=false
            return
        end
        self:assemblyBlocked(io,now,assemblyReason); return
    end
    local targetY=self.controls and self.controls.targets and self.controls.targets.altitude or
        (io.vessel and io.vessel.altitude)
    local capacitySample
    if not self.systems.run then
        local model,modelReason=self:balancedLiftModel(io,targetY,now)
        self.balancedLift=model
        capacitySample={target=targetY,model=model,reason=modelReason}
    end
    self:updateTuning(io,now)
    if self.tuning.run then self.available=false;return end
    if self.systems.run then
        self:updateSystems(io,now);self.available=false
        if self.systemsPauseJob and self.systemsSnapshot then
            self.systemsSnapshot.phase="PAUSING"
            self.systemsSnapshot.reason=self.systemsPauseJob.reason
        elseif self.systemsSnapshot and self.systems.run and self.systems.run.phase=="READY" and
            self.systems.run.airborne and not self.systems.run.telemetryRecovery then
            self.systemsSnapshot.pauseAvailable=true
        end
        return
    end
    self:updateSystems(io,now)
    local ok,reason=self:check(io,now,nil,capacitySample)
    if not self.enabled then
        self.reason=reason or self.reason or "NOT ENGAGED"
        if ok and math.abs(io.vessel.verticalSpeed)<=self.config.hover_max_vertical_speed then
            self.hoverSince=self.hoverSince or now
        else self.hoverSince=nil end
        self.available=ok and self.hoverSince~=nil and now-self.hoverSince>=self.config.hover_capture_seconds
        return
    end
    if not ok then self:stop(reason); return end
    if self.pending then
        local acknowledged=true
        for _,q in ipairs(QUADS) do
            if not io:commandWasApplied(q,self.pending[q].seq,self.pending[q].targets) then acknowledged=false end
        end
        if not acknowledged then
            if now-self.sentAt>io.config.network.commission_ack_seconds then self:stop("LIFT COMMAND ACK TIMEOUT") end
            return -- Do not integrate while a previous write is still pending.
        end
        self.pending=nil
    end
    local dt=now-self.lastUpdate
    if dt<io.config.network.sample_interval_seconds then return end
    if dt>3 or dt<=0 then self:stop("CONTROL SAMPLE GAP"); return end
    self.lastUpdate=now
    if self.controls then self.target=self.controls.targets.altitude end
    local oldOuterI,oldInnerI=self.vertical:integrals()
    self.vertical.verticalTarget,self.vertical.speedLimited=self.vertical.outer:step(self.target,io.vessel.altitude,dt,
        -self.config.max_vertical_speed,self.config.max_vertical_speed)
    self.vertical.effort,self.vertical.feedLimited=self.vertical.inner:step(self.vertical.verticalTarget,io.vessel.verticalSpeed,dt,
        -self.config.max_feed_fraction,self.config.max_feed_fraction)
    local trimOk,trimReason=self:updateTrim(io,self.baseline,dt,dt,now)
    if not trimOk then self:stop(trimReason);return end
    local allTargets={}; self.saturated=false; local bulkSaturated=false
    for _,q in ipairs(QUADS) do
        allTargets[q]={}
        for name,p in pairs(io.nodes[q].providers) do
            local value=self.baseline[q][name]
            if p.controlRole=="bulk" then value=value*(1+self.vertical.effort)
            else value=value+self.leveling.trim[q] end
            -- Round to integer targets. Bulk providers retain their minimum
            -- nonzero target; fine trim accepts zero or its minimum active target.
            local bounded=clamp(math.floor(value+0.5),p.controlRole=="fine" and 0 or p.minimumNonzeroTarget,p.maxTarget)
            if bounded>0 and bounded<p.minimumNonzeroTarget then bounded=p.minimumNonzeroTarget end
            if bounded~=math.floor(value+0.5) then
                self.saturated=true
                if p.controlRole=="bulk" then bulkSaturated=true end
            end
            allTargets[q][name]=bounded
        end
    end
    -- Trim may yield while persisting learned bias. Revalidate live capacity
    -- before a legacy altitude write rather than caching across that yield.
    local model,modelReason=self:balancedLiftModel(io,self.target,now)
    self.balancedLift=model
    if model.phase=="UNAVAILABLE" or model.phase=="INFEASIBLE" then
        self.vertical:restoreIntegrals(oldOuterI,oldInnerI)
        self:stop(modelReason or model.reason or "BALANCED LIFT CAPACITY UNAVAILABLE");return
    end
    local baseTargets=copyMaps(allTargets)
    local capped,capReason,capacityLimited=finalizeLiftTargets(self,io,baseTargets,model,now)
    if not capped then
        self.vertical:restoreIntegrals(oldOuterI,oldInnerI)
        self:stop(capReason or "BALANCED LIFT TARGET LIMIT UNAVAILABLE");return
    end
    allTargets=capped
    if capacityLimited then
        self.saturated=true;bulkSaturated=true
        self.vertical:restoreIntegrals(oldOuterI,oldInnerI)
    end
    if model.phase=="LIMITED" then
        self.balancedLift=model
    end
    -- Provider ceilings add another saturation boundary after the PID. Freeze
    -- both integrals there as well, so maximum vent caps cannot wind them up.
    if bulkSaturated then self.vertical:restoreIntegrals(oldOuterI,oldInnerI) end
    -- Snapshot validation above covers all four nodes before the first send.
    -- Each node still repeats identity, bounds and commissioning checks itself.
    self.pending={}; self.sentAt=now
    for _,q in ipairs(QUADS) do
        local sent,seq=io:sendAltitudeCommand(q,allTargets[q])
        if not sent then self:stop("LIFT SEND FAILED: "..tostring(seq)); return end
        self.pending[q]={seq=seq,targets=allTargets[q]}
    end
end
-- Summary: Add flight, maintenance, recovery and systems information to a cached display snapshot.
function Flight:decorate(snapshot,io,now)
    io=io or {}
    if io.config and io.thrust and self.controls then
        local ap=self:ensureAutopilot(io)
        snapshot.autopilot=ap:snapshot(io,self.controls,now or snapshot.updatedAt or 0)
        if not self.enabled or self.emergency.latched or self.shutdownJob or self.tuning.run or self.maintenance.job or
            (self.systems.run and self.systems.run.phase~="READY") or (self.restart and (self.restart.job or self.restart.saved)) then
            snapshot.autopilot.available=false;snapshot.autopilot.engageReason="ESTABLISH ALTITUDE HOLD / FINISH SYSTEMS OPERATION"
        end
        snapshot.ap=ap.active and "ACTIVE" or snapshot.autopilot.state
    end
    snapshot.anchorControl=io.positionAnchor and io.positionAnchor:snapshot() or {active=false,state="OFF"}
    if type(io.assemblyGate)=="function" then
        local _,_,assembly=io:assemblyGate(now);snapshot.assembly=assembly
        if assembly and assembly.state=="DISASSEMBLED" then
            assembly.retainedGasM3=self:retainedAssemblyGas(io,now)
        end
    end

    snapshot.anchor=snapshot.anchorControl.state
    local anchorReady,anchorReason=false,"ENABLE PROPULSION FIRST"
    if io.thrust and io.config and (io.config.thrust or {}).enabled==true and not self.emergency.latched and not self.shutdownJob then
        anchorReady,anchorReason=io.thrust:activationReady(io,now,self.controls)
        if anchorReady then
            local v,why=(io.positionAnchor or Anchor.new(io.config)):telemetry(io,now)
            anchorReady=v~=nil;anchorReason=not v and why or nil
        end
    end
    if self.restart and (self.restart.job or self.restart.saved) then anchorReady=false;anchorReason="SYSTEMS RESTART IN PROGRESS" end
    snapshot.anchorControl.available=anchorReady and not snapshot.anchorControl.active
    if io.autopilot and io.autopilot.active then snapshot.anchorControl.available=false;anchorReason="DISENGAGE AUTOPILOT FIRST" end
    snapshot.anchorControl.engageReason=anchorReason
    local restart=self.restart
    snapshot.systemsRestart={available=restart~=nil and not restart.job and not restart.saved and
        not self.emergency.disarmJob and not self.shutdownJob and not self.tuning.run and not self.maintenance.job,
        active=restart~=nil and (restart.job~=nil or restart.saved~=nil),reason=restart and restart.reason}
    snapshot.systemsStopReview=self.stopReview
    local trimPidActive=not self.systems.run or
        ((self.systems.run.phase=="READY" or self.systems.run.phase=="MAIN_LIFT") and
            self.systems.run.acquisitionPidActive==true)
    local trimControl=self.enabled and (trimPidActive or (self.systems.run and self.systems.run.forceLevel)) and
        self.leveling.trimStatus and clone(self.leveling.trimStatus) or {active=false}
    local bias=self.config and self.config.manual_fore_aft_trim_blocks
    if not finite(bias) then bias=0 end
    trimControl.manualForeAftBias=bias
    if self.systems.run then trimControl.steamTrimGasPerChamber=true end
    local savedLevelBias=self.learning.levelBiasSaved
    trimControl.savedLevelRoll=savedLevelBias and savedLevelBias.roll
    trimControl.savedLevelPitch=savedLevelBias and savedLevelBias.pitch
    trimControl.manualTargetForeAftHeightDifferenceBlocks=bias
    trimControl.manualTrimMinimum=MANUAL_TRIM_MIN
    trimControl.manualTrimMaximum=MANUAL_TRIM_MAX
    trimControl.manualTrimSteps={MANUAL_TRIM_STEPS[1],MANUAL_TRIM_STEPS[2]}
    trimControl.manualTrimAvailable,trimControl.manualTrimReason=
        self:manualTrimAvailability(io,finite(now) and now or snapshot.updatedAt)
    if not finite(trimControl.foreAftHeightDifferenceBlocks) then
        local nodes=snapshot.nodes or {};local heights={}
        for _,q in ipairs(QUADS) do
            local node=nodes[q];local altitude=node and node.altitude
            if not node or node.online~=true or not altitude or altitude.valid~=true or
                not finite(altitude.sensorWorldY) then heights=nil;break end
            heights[q]=altitude.sensorWorldY
        end
        if heights then
            trimControl.foreAftHeightDifferenceBlocks=(heights.FL+heights.FR)/2-(heights.BL+heights.BR)/2
        end
    end
    trimControl.forceLevel=self.systems.run and self.systems.run.forceLevel==true or false
    snapshot.trimControl=trimControl
    snapshot.maintenance=self.maintenanceSnapshot
    snapshot.tuning=self.tuning.snapshot
    snapshot.emergencyLift=self:emergencyLiftState()
    local balanced=self.balancedLift or {phase="UNAVAILABLE",targetSupportKnown=false,
        reason="BALANCED LIFT CAPACITY NOT SAMPLED"}
    snapshot.balancedLift={phase=balanced.phase,reason=balanced.reason,
        limitingQuadrant=balanced.limitingQuadrant,
        rawPerQuadrantMaximum=balanced.rawPerQuadrantMaximum,rawVesselMaximum=balanced.rawVesselMaximum,
        currentSupportRatio=balanced.currentSupportRatio,actualSupportRatio=balanced.actualSupportRatio,
        targetSupportRatio=balanced.targetSupportRatio,targetSupportKnown=balanced.targetSupportKnown==true,
        targetUnreachable=balanced.targetUnreachable==true,capApplied=balanced.capApplied==true,
        demandLimited=balanced.demandLimited==true}
    if self.controls then self.controls:decorate(snapshot) end
    -- Mode selectors publish pilot intent; automatic controllers publish their
    -- temporary operating modes separately for instruments and status checks.
    snapshot.effectiveModes=clone(snapshot.modes or {})
    if io.autopilot and io.autopilot.active then
        snapshot.effectiveModes.heading="SEL"
        snapshot.effectiveModes.throttle=io.autopilot.primaryIdle and "DIRECT" or "SEL"
        snapshot.targets=clone(snapshot.targets or {})
        snapshot.targets.speed=io.autopilot.speedTarget
        snapshot.targets.heading=io.autopilot.headingTarget or (io.vessel or {}).heading
    end
    if io.positionAnchor and io.positionAnchor.active then snapshot.effectiveModes.throttle="DIRECT" end
    if restart and restart.saved then
        snapshot.modes=clone(restart.saved.controls.modes)
        snapshot.effectiveModes=clone(snapshot.modes)
        snapshot.targets=clone(restart.saved.controls.targets)
    end
    snapshot.settings=snapshot.settings or {};snapshot.settings.entries=self.settingsEntries
    local recoverRun,recoverReason=self:abortRecoveryState(io,now or snapshot.updatedAt)
    snapshot.systemsRecovery={available=recoverRun~=nil,reason=recoverReason,
        target=self.systems.lastOutcome and self.systems.lastOutcome.target or nil}
    snapshot.altitudeControl={enabled=self.enabled,available=self.available==true,reason=self.reason,
        target=self.systems.run and (self.systems.run.forceLevelY or self.systems.run.target) or self.target,
        effort=self.vertical.effort,verticalSpeedTarget=self.vertical.verticalTarget,saturated=self.saturated==true,
        baselineGasMix=self.enabled and self.mixBaseline or nil,
        ceiling=Controls.altitudeCeiling(self.config)}
    local run=self.systems.run
    FlightSnapshot.decorateSystems(snapshot,now,restart,run,{
        acquisitionEnded=self.initialAcquisitionEnded,
        available=self.systemsAvailable,
        blockedReason=self.systemsBlockedReason,
        systemsSnapshot=self.systemsSnapshot,
        killLatched=self.emergency.latched,
        shuttingDown=self.shutdownJob,
        lastOutcome=self.systems.lastOutcome,
    })
    local timeout=self.systemsPauseTimeout
    if timeout and now<timeout.expires then snapshot.systemsStartup.pauseTimeout=timeout.reason end
    if self.enabled and not self.controls then snapshot.targets.altitude=self.target end
    return snapshot
end
return Flight
