-- Section: Systems presentation | Project operation state onto the navigator snapshot.
local finite=require("avionics.mathx").finite
local FlightSnapshot={}

-- Summary: Copy published state so callers can retain an earlier snapshot.
local function clone(value)
    if type(value)~="table" then return value end
    local result={}
    for key,item in pairs(value) do result[key]=clone(item) end
    return result
end

-- Summary: Add the common active-run fields to a freshly allocated snapshot.
function FlightSnapshot.activeRun(run,pending,complete,fields)
    local snapshot=fields or {}
    snapshot.active=true
    snapshot.available=false
    snapshot.phase=run.phase
    snapshot.pending=pending
    snapshot.complete=complete
    snapshot.target=run.target
    snapshot.reason=run.reason
    snapshot.warning=run.warning
    return snapshot
end

-- Summary: Publish active-run fields with guidance progress when the phase exposes it.
function FlightSnapshot.guidedRun(run,pending,complete,fields)
    local snapshot=FlightSnapshot.activeRun(run,pending,complete,fields)
    snapshot.curve=run.curve
    snapshot.demandProgress=run.demandProgress
    snapshot.capacityProgress=run.capacityProgress
    return snapshot
end

-- Summary: Publish the systems display phase, retained result and current control telemetry.
function FlightSnapshot.decorateSystems(snapshot,now,restart,run,view)
    snapshot.systemsStartup=clone(view.systemsSnapshot or {active=false,available=view.available==true,
        phase=view.available and "READY" or "IDLE",reason=view.blockedReason}
    )
    -- An accepted restart is explicit intent to run systems, including while
    -- the rebooted core is waiting to restore its checkpoint. Derive the
    -- START/STOP state from that lifecycle rather than an old idle snapshot.
    local restarting=snapshot.systemsRestart.active and not view.killLatched and not view.shuttingDown
    snapshot.systemsStartup.active=run~=nil or restarting or snapshot.systemsStartup.phase=="PAUSED"
    if snapshot.systemsStartup.active then snapshot.systemsStartup.available=false end
    if not run and restarting then
        snapshot.systemsStartup.phase="RESTARTING"
        snapshot.systemsStartup.pending=true;snapshot.systemsStartup.complete=false
        snapshot.systemsStartup.reason=restart.reason
        snapshot.systemsStartup.abortReason=nil;snapshot.systemsStartup.abortDetails=nil
    end
    if run then
        local s=run
        local displayPhase=s.phase
        if s.telemetryRecovery or snapshot.systemsStartup.phase=="SUSPENDED" then
            snapshot.systemsStartup.phase="SUSPENDED"
            displayPhase="SUSPENDED"
        elseif s.phase=="READY" then displayPhase="READY"
        elseif s.phase=="VENT_IGNITION" then displayPhase="OPENING STEAM VENTS"
        elseif s.phase=="MAIN_LIFT" then
            if s.launchLevelTarget then
                displayPhase=s.launchAirborne and "CAPTURING PITCH ZERO" or "STATIC INFLATION"
            elseif view.acquisitionEnded or s.airborneStart then displayPhase="READY"
            else displayPhase=s.launchMotionVerified and "ACQUIRING SEL ALT" or "STATIC INFLATION" end
        end
        snapshot.systemsStartup.displayPhase=displayPhase
        snapshot.systemsStartup.target=run.target
        snapshot.systemsStartup.launchTarget=s.launchLevelTarget
        snapshot.systemsStartup.pidActive=displayPhase~="SUSPENDED" and (run.phase=="MAIN_LIFT" or
            run.phase=="READY") and run.acquisitionPidActive==true
        snapshot.systemsStartup.initialGasTarget=clone(run.initialGasTarget)
        snapshot.systemsStartup.acquisitionStallRecovery=s.acquisitionStallRecovery==true
        snapshot.systemsStartup.supportCorrectionDirection=s.lastSupportCorrectionDirection
        snapshot.systemsStartup.holdFeedForwardLimited=s.holdFeedForwardLimited
        snapshot.systemsStartup.dragSupportCompensation=s.dragSupportCompensation
        snapshot.systemsStartup.appliedDragSupportCompensation=s.appliedDragSupportCompensation
        snapshot.systemsStartup.feedForwardReason=s.feedForwardReason
        snapshot.systemsStartup.speedLimiter=s.speedLimiter
        snapshot.systemsStartup.ackWaitSeconds=s.lastAckWaitSeconds
        if s.phase=="MAIN_LIFT" and s.launchLevelTarget and s.launchAirborne and displayPhase~="SUSPENDED" then
            snapshot.systemsStartup.phase="LAUNCH"
            snapshot.systemsStartup.reason="LEVELING AT LAUNCH ALTITUDE"
            if s.launchLevelSince then
                local launchNow=finite(now) and now or (finite(snapshot.updatedAt) and snapshot.updatedAt or s.launchLevelSince)
                snapshot.systemsStartup.launchRemainingSeconds=math.max(0,
                    (s.launchDurationSeconds or 0)-(launchNow-s.launchLevelSince))
            end
        end
    else
        snapshot.systemsStartup.pidActive=false
        snapshot.systemsStartup.initialGasTarget=clone(view.lastOutcome and view.lastOutcome.initialGasTarget)
    end
end

return FlightSnapshot
