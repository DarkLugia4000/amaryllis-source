-- Section: Systems lifecycle | Current run and coordinated chamber batches.
local LiftModel=require("avionics.flight.lift_model")
local finite=require("avionics.mathx").finite
local copyMaps=LiftModel.copyMaps
local QUADS={"FL","FR","BL","BR"}
local Systems={}

-- Summary: Create the lifecycle owner for active, retained and completed runs.
function Systems.new(ports)
    return setmetatable({ports=ports},{__index=Systems})
end

-- Summary: Copy mutable data before staging command or response records.
local function clone(value)
    if type(value)~="table" then return value end
    local result={}
    for key,item in pairs(value) do result[key]=clone(item) end
    return result
end

-- Summary: Initialize shared systems-run identity, command clocks and trim maps at admission.
function Systems.newRun(prepared,altitude,now)
    return {
        providerRoles=prepared.roles,
        providerLimits=prepared.limits,
        boots=prepared.boots,
        bindingFingerprints=prepared.bindingFingerprints,
        bindingGenerations=prepared.bindingGenerations,
        acceptedBootGenerations=prepared.acceptedBootGenerations,
        nodeIDs=prepared.nodeIDs,
        coreID=prepared.coreID,
        coreSession=prepared.coreSession,
        uuid=prepared.uuid,
        fingerprint=prepared.fingerprint,
        target=prepared.target,
        targetReason=prepared.targetReason,
        index=1,
        startAltitude=altitude,
        startedAt=now,
        phaseStartedAt=now,
        lastSystemsUpdateAt=now,
        lastControlAt=now,
        lastPidAt=now,
        lastTargetCommandAt=now,
        lastTargetAppliedAt=now,
        lastLiftProgressAt=now,
        lastAckWaitSeconds=0,
        coarseTrimApplied={},
        batchCoarseTrimApplied={},
    }
end

local function systemsBulkCeilingSum(maps,nodes)
    local total=0
    for _,q in ipairs(QUADS) do
        for name,value in pairs(maps and maps[q] or {}) do
            local provider=nodes and nodes[q] and nodes[q].providers and nodes[q].providers[name]
            if provider and provider.controlRole=="bulk" and finite(value) then total=total+value end
        end
    end
    return total
end
-- Summary: Compare the requested bulk-vent target maps with the applied maps.

-- Summary: Send a staged batch in quadrant order and record the pending acknowledgements.
function Systems:sendSystemsNext(io,now)
    local s=self.run;if not s then return false end
    if s.batchStage=="control" then s.lastTargetCommandAt=now end
    s.pending={}
    for _,q in ipairs(QUADS) do
        local targets=s.batchTargets[q]
        local commandStage=s.telemetryRecovery and s.recoveryStages and s.recoveryStages[q] or s.batchStage
        local ok,seq=io:sendSystemsCommand(q,targets,commandStage)
        if not ok then
            if s.telemetryRecovery then
                s.telemetryRecovery.sendFailure=q.." SYSTEMS SEND FAILED: "..tostring(seq)
                s.telemetryRecovery.lastRetryAt=now
                s.telemetryRecovery.hasAttempted=true
                s.telemetryRecovery.retryCount=(s.telemetryRecovery.retryCount or 0)+1
                s.pending[q]=nil
                return false
            end
            self.ports.suspend(s,now,q.." SYSTEMS SEND FAILED: "..tostring(seq))
            return false
        end
        s.pending[q]={q=q,seq=seq,targets=targets,stage=commandStage,sentAt=now,boot=s.boots[q]}
    end
    if s.telemetryRecovery then
        s.telemetryRecovery.lastRetryAt=now
        s.telemetryRecovery.hasAttempted=true
        s.telemetryRecovery.retryCount=(s.telemetryRecovery.retryCount or 0)+1
        s.telemetryRecovery.sendFailure=nil
    end
    if s.balancedReason then
        s.reason=s.balancedReason
    elseif s.batchStage=="probe" then
        s.reason=s.phase=="VERIFYING" and "KEEPING PROBE BURNERS ACTIVE" or "ACTIVATING PROBE BURNERS"
    elseif s.phase=="VENT_IGNITION" then s.reason="ACTIVATING BULK VENTS"
    elseif s.phase=="READY" then s.reason=self.ports.trimLimited() and
        "HOLDING ALTITUDE / TRIM AUTHORITY EXHAUSTED" or "HOLDING SELECTED ALTITUDE"
    else s.reason="BUILDING LIFT TO TARGET" end
    return true
end
-- Summary: Stage a complete chamber target batch with its command stage and trim allocation.
function Systems:stageBatch(io,stage,maps,now,coarseTrimApplied)
    local s=self.run;if not s then return false end
    if not s.telemetryRecovery and stage=="control" and s.phase=="MAIN_LIFT" and not s.responseProbe and not s.responseLagSeconds and
        systemsBulkCeilingSum(maps,io.nodes)>systemsBulkCeilingSum(s.currentTargets,io.nodes) then
        local dynamics=s.dynamics or {}
        s.responseProbe={excitation=true,at=now,actualRatio=dynamics.actualRatio or 0,
            quadrants=clone(dynamics.quadrants or {})}
    end
    s.batchStage=stage;s.batchTargets=copyMaps(maps);s.appliedMaps={}
    if stage=="control" then
        s.batchCoarseTrimApplied=clone(coarseTrimApplied~=nil and coarseTrimApplied or s.coarseTrimApplied or {})
    else s.batchCoarseTrimApplied=nil end
    return true
end

return Systems
