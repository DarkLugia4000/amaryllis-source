-- Section: Emergency lift | Latch persistence and bounded chamber shutdown verification.
local finite=require("avionics.mathx").finite
local QUADS={"FL","FR","BL","BR"}
local Emergency={}

-- Summary: Create the kill latch and chamber job owner with its publication callback.
function Emergency.new(ports)
    return setmetatable({ports=ports},{__index=Emergency})
end

-- Summary: Convert the current kill job into the shared systems status.
function Emergency.systemsSnapshot(job)
    return {active=false,available=false,phase=job.phase,pending=job.pending,
        complete=job.complete,reason=job.reason}
end

-- Summary: Copy disarm status fields for publication.
local function clone(value)
    if type(value)~="table" then return value end
    local result={}
    for key,item in pairs(value) do result[key]=clone(item) end
    return result
end

local function shortText(value,limit)
    return tostring(value or ""):gsub("[%c]"," "):sub(1,limit or 160)
end
local EMERGENCY_LIFT_KILL_RETRY_SECONDS=1.5
local EMERGENCY_LIFT_KILL_ATTEMPTS=4
local function emergencyKillFailureDetails(job)
    local parts={}
    for _,q in ipairs(QUADS) do
        local item=job.quadrants[q]
        if item and item.status=="FAILED" then
            parts[#parts+1]=q..": "..shortText(item.ackReason or "KILL NOT VERIFIED",72)
        end
    end
    return #parts>0 and table.concat(parts,"; ") or nil
end

function Emergency:configureEmergencyLock(storage,dependencies,path)
    self.storage=storage
    self.dependencies=dependencies or {}
    self.path=path or "/avionics/data/emergency-lift-lock.json"
    local fsApi=self.dependencies.fs or fs
    if type(fsApi)~="table" or type(fsApi.exists)~="function" or
        type(storage)~="table" or type(storage.readJson)~="function" then
        self.latched=true
        self.persistenceWarning="EMERGENCY LOCK FILE STATUS UNAVAILABLE; START SYSTEMS REQUIRED"
    else
        local ok,exists=pcall(fsApi.exists,self.path)
        if not ok then
            self.latched=true
            self.persistenceWarning="EMERGENCY LOCK FILE CHECK FAILED: "..tostring(exists)
        elseif exists then
            local readOk,state,reason=pcall(storage.readJson,self.path,self.dependencies)
            if readOk and type(state)=="table" and state.schemaVersion==1 and type(state.latched)=="boolean" then
                self.latched=state.latched
            else
                self.latched=true
                self.persistenceWarning="EMERGENCY LOCK FILE INVALID; FAILING CLOSED: "..tostring(readOk and reason or state)
            end
        else
            self.latched=false
        end
    end
    if self.latched then
        self.killJob={recovering=true,complete=false,pending=true,phase="RECHECKING AFTER REBOOT",
            reason="Rechecking fresh chamber status; no automatic actuator command was sent",quadrants={}}
        for _,q in ipairs(QUADS) do
            self.killJob.quadrants[q]={status="WAITING_FOR_FRESH_NODE",attempts=0,
                ackReason="Waiting for fresh BULK OFF / PROBE ON readback; press KILL LIFT to reassert if needed"}
        end
    end
end

function Emergency:persistEmergencyLock(latched)
    if not self.storage then return true end
    local write=self.storage.writeJson
    if type(write)~="function" then
        self.persistenceWarning="EMERGENCY LOCK STORAGE UNAVAILABLE"
        return false,self.persistenceWarning
    end
    local callOk,ok,reason=pcall(write,self.path,{schemaVersion=1,latched=latched==true},
        self.dependencies)
    if not callOk or not ok then
        if not callOk then reason=ok end
        self.persistenceWarning="EMERGENCY LOCK PERSISTENCE FAILED: "..tostring(reason)
        return false,self.persistenceWarning
    end
    self.persistenceWarning=nil
    return true
end


function Emergency:sendEmergencyLiftKill(io,q,item,now)
    local node=io.nodes and io.nodes[q]
    if type(io.nodeFresh)~="function" or not io:nodeFresh(q,now) or not node or type(node.boot)~="string" then
        item.status="WAITING_FOR_FRESH_NODE";item.ackReason="Waiting for fresh lift-node status"
        return false
    end
    if type(io.sendEmergencyLiftStop)~="function" then
        item.status="FAILED";item.ackReason="Emergency lift-stop interface unavailable"
        return false
    end
    local ok,seq,boot=io:sendEmergencyLiftStop(q,now)
    item.attempts=item.attempts+1
    item.sentAt=now;item.nextAt=now+EMERGENCY_LIFT_KILL_RETRY_SECONDS
    if ok and finite(seq) and boot==node.boot then
        item.seq=seq;item.boot=boot;item.status="PENDING_ACK"
        item.ackReason="Waiting for eight bulk-off links and the fine probe floor to read back"
        return true
    end
    item.status=item.attempts>=EMERGENCY_LIFT_KILL_ATTEMPTS and "FAILED" or "PENDING_ACK"
    item.seq=nil;item.boot=node.boot
    item.ackReason=tostring(seq or "Emergency lift-stop send failed")
    return false
end
-- Summary: Retry emergency shutdown and verify each chamber's stop readback.
function Emergency:updateEmergencyLiftKill(io,now)
    local job=self.killJob
    if not job or self.latched~=true then return end
    if job.recovering then
        local confirmed,pending=0,0
        local missing={}
        for _,q in ipairs(QUADS) do
            local item=job.quadrants[q]
            local node=io.nodes and io.nodes[q]
            local fresh=type(io.nodeFresh)=="function" and io:nodeFresh(q,now)
            if fresh and node and type(io.emergencyLiftStopStateVerified)=="function" then
                local verified,why=io:emergencyLiftStopStateVerified(q,node.boot,now)
                if verified then
                    item.status="CONFIRMED";item.boot=node.boot;item.seq=node.emergencyStopAppliedSeq
                    item.ackReason="Fresh readbacks confirm BULK OFF / PROBE ON after reboot"
                else
                    item.status="FAILED";item.boot=node.boot
                    item.ackReason="Fresh status cannot verify BULK OFF / PROBE ON: "..tostring(why)
                end
            elseif fresh then
                item.status="FAILED";item.ackReason="Endpoint lacks emergency latch readback; press KILL LIFT to reassert"
            else
                item.status="WAITING_FOR_FRESH_NODE";item.ackReason="Waiting for fresh endpoint state after reboot"
            end
            if item.status=="CONFIRMED" then confirmed=confirmed+1
            elseif item.status=="WAITING_FOR_FRESH_NODE" then pending=pending+1;missing[#missing+1]=q
            else missing[#missing+1]=q end
        end
        job.complete=confirmed==#QUADS
        job.pending=pending>0
        job.phase=job.complete and "KILL CONFIRMED" or (pending>0 and "RECHECKING AFTER REBOOT" or "KILL INCOMPLETE")
        job.reason=job.complete and "ALL FOUR CHAMBERS REPORTED BULK OFF / PROBE ON AFTER REBOOT" or
            ("RECHECK / REASSERT REQUIRED: "..table.concat(missing,", ").." ("..confirmed.."/4 confirmed)")
        self.ports.publish(job,job.phase=="KILL INCOMPLETE" and emergencyKillFailureDetails(job) or nil)
        return
    end
    for _,q in ipairs(QUADS) do
        local item=job.quadrants[q]
        local node=io.nodes and io.nodes[q]
        local fresh=type(io.nodeFresh)=="function" and io:nodeFresh(q,now)
        if item.status=="CONFIRMED" then
            if not fresh or not node or node.boot~=item.boot then
                item.status="WAITING_FOR_FRESH_NODE";item.attempts=0;item.seq=nil;item.boot=nil
                item.nextAt=now;item.ackReason="Node boot changed or became stale after BULK OFF / PROBE ON was confirmed"
            else
                local stillOff,why=false,"Emergency stop readback unavailable"
                if item.seq and type(io.emergencyLiftStopWasApplied)=="function" then
                    stillOff,why=io:emergencyLiftStopWasApplied(q,item.seq,item.boot,now)
                end
                if not stillOff then
                    if item.attempts>=EMERGENCY_LIFT_KILL_ATTEMPTS then
                        item.status="FAILED";item.ackReason="BULK OFF / PROBE ON no longer verified after bounded retries: "..tostring(why)
                    else
                        item.status="PENDING_ACK";item.nextAt=now
                        item.ackReason="BULK OFF / PROBE ON changed; reasserting KILL: "..tostring(why)
                    end
                end
            end
        end
        if item.status=="PENDING_ACK" then
            local applied,why=false,"Emergency stop acknowledgement unavailable"
            if item.seq and type(io.emergencyLiftStopWasApplied)=="function" then
                applied,why=io:emergencyLiftStopWasApplied(q,item.seq,item.boot,now)
            end
            if applied then
                item.status="CONFIRMED";item.ackReason="Eight bulk links off; fine probe verified at target 5 / signal 15"
            else
                item.ackReason=tostring(why or "Waiting for emergency stop acknowledgement")
                if now>=(item.nextAt or now) then
                    if item.attempts>=EMERGENCY_LIFT_KILL_ATTEMPTS then
                        item.status="FAILED";item.ackReason="No verified BULK OFF / PROBE ON acknowledgement after bounded retries: "..item.ackReason
                    else self:sendEmergencyLiftKill(io,q,item,now) end
                end
            end
        elseif item.status=="WAITING_FOR_FRESH_NODE" and now>=(item.nextAt or now) then
            if fresh then
                self:sendEmergencyLiftKill(io,q,item,now)
            elseif now>=job.deadline then
                item.status="FAILED";item.ackReason="No fresh node status before bounded discovery timeout"
            else
                item.ackReason="Waiting for fresh lift-node status"
            end
        end
    end
    local confirmed,pending=0,0
    local missing={}
    for _,q in ipairs(QUADS) do
        local item=job.quadrants[q]
        if item.status=="CONFIRMED" then confirmed=confirmed+1
        elseif item.status=="WAITING_FOR_FRESH_NODE" or item.status=="PENDING_ACK" then
            pending=pending+1;missing[#missing+1]=q
        else missing[#missing+1]=q end
    end
    job.complete=confirmed==#QUADS
    job.pending=pending>0
    job.phase=job.complete and "KILL CONFIRMED" or (pending>0 and "KILLING" or "KILL INCOMPLETE")
    job.reason=job.complete and "ALL FOUR CHAMBERS CONFIRMED BULK OFF / PROBE ON" or
        ("WAITING FOR / FAILED: "..table.concat(missing,", ").." ("..confirmed.."/4 confirmed)")
    self.ports.publish(job,job.phase=="KILL INCOMPLETE" and emergencyKillFailureDetails(job) or nil)
end

function Emergency:emergencyLiftState()
    local disarm=self.disarmJob
    if disarm then return {latched=true,disarming=true,pending=true,phase="DISARMING",
        reason=disarm.reason,quadrants=clone(disarm.quadrants),persistenceWarning=self.persistenceWarning} end
    local job=self.killJob
    if not job then return {latched=self.latched==true,active=false,complete=false,pending=false,
        phase=self.latched and "KILL REQUIRED" or "IDLE",reason=self.latched and
        "DISARM KILL BEFORE START SYSTEMS" or nil,
        mode=self.latched and "BULK_OFF_PROBE_ON" or nil,
        persistenceWarning=self.persistenceWarning,quadrants={}} end
    local quadrants={}
    for _,q in ipairs(QUADS) do
        local item=job.quadrants[q] or {}
        quadrants[q]={status=item.status,ackReason=item.ackReason,attempts=item.attempts or 0,
            boot=item.boot,seq=item.seq}
    end
    return {latched=self.latched==true,active=self.latched==true and job.complete~=true,
        complete=job.complete==true,pending=job.pending==true,phase=job.phase or "KILLING",
        reason=job.reason,mode=self.latched and "BULK_OFF_PROBE_ON" or nil,
        persistenceWarning=self.persistenceWarning,quadrants=quadrants}
end

return Emergency
