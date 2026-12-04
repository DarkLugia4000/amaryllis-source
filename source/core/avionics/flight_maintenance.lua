-- Section: Chamber maintenance | Review startup, recheck and restart transactions.
local finite=require("avionics.mathx").finite
local QUADS={"FL","FR","BL","BR"}
local Maintenance={}

-- Summary: Create the chamber maintenance controller with explicit Flight gate and logging callbacks.
function Maintenance.new(ports)
    return setmetatable({ports=ports},{__index=Maintenance})
end

-- Summary: Report CoM altitude, the lift-restart altitude lock and the pending
-- maintenance review, job and status for the navigator. The lock holds above
-- restart_altitude_limit (default 165) or while the CoM altitude is stale;
-- confirmed disassembly lifts it.
function Maintenance:maintenanceState(io,now)
 local v=io.vessel or {};local c=io.config.maintenance or {}
 local valid=v.valid==true and finite(v.altitude) and finite(v.at) and now>=v.at and now-v.at<=io.config.network.sensor_stale_seconds
 -- The restart altitude lock keeps lift computers running while she can
 -- fall. A definite DISASSEMBLED reading means her blocks stand in the world
 -- as a static structure, and the core holds the vessel reading invalid then,
 -- so the lock lifts and restarts proceed without a CoM altitude. Uncertain
 -- assembly keeps the lock.
 local assembled,_,assembly=self.ports.assemblyGate(io,now)
 local disassembled=not assembled and type(assembly)=="table" and assembly.state=="DISASSEMBLED"
 return {threshold=c.restart_altitude_limit or 165,altitude=valid and v.altitude or nil,altitudeValid=valid,
  disassembled=disassembled,
  locked=not disassembled and (not valid or v.altitude>(c.restart_altitude_limit or 165)),review=self.review,
  job=self.job,status=self.status}
end
local function failMaintenance(self,job,status)
 self.status=status
 self.job=nil
 self.ports.logIssue(job.operation..": "..status)
end
-- Section: Maintenance | Reviewed chamber rechecks and restarts.
-- Status names for each chamber maintenance operation.
local MAINTENANCE_NAMES={restart="RESTART",recheck="RECHECK",probe_cycle="GAS MIX FIX"}
-- Summary: Validate and stage chamber restart, hardware-recheck or probe-restart maintenance.
function Maintenance:maintenanceRequest(io,action,now)
 local kind=action.type
 if kind=="maintenance_cancel" then self.review=nil;return true end
 if self.job or ((self.ports.liftOperation()) and kind~="maintenance_probe_cycle") then return false,"LIFT OPERATION ALREADY PENDING" end
 if kind=="maintenance_review" or kind=="maintenance_recheck" or kind=="maintenance_probe_cycle" then
  local scope=action.scope or "ALL";local list={}
  if scope=="ALL" then for _,q in ipairs(QUADS) do list[#list+1]=q end
  else for _,q in ipairs(QUADS) do if q==scope then list[1]=q end end end
  if #list==0 then return false,"INVALID MAINTENANCE SCOPE" end
  local boots={};for _,q in ipairs(list) do
   if not io:nodeFresh(q,now) or not io.nodes[q].boot then return false,"WAITING FOR LIFT NODE "..q end
   boots[q]=io.nodes[q].boot
  end
  if kind=="maintenance_recheck" or kind=="maintenance_probe_cycle" then
   if self.ports.altitudeEnabled() and kind=="maintenance_recheck" then return false,"DISENGAGE ALTITUDE CONTROL FIRST" end
   self.ports.clearIssue()
   self.job={operation=kind=="maintenance_recheck" and "recheck" or "probe_cycle",list=list,index=1,boots=boots}
   self:updateMaintenance(io,now);return true
  end
  if self.ports.altitudeEnabled() then return false,"DISENGAGE ALTITUDE CONTROL FIRST" end
  local reviewSeq=self.ports.nextReview()
  self.review={token=tostring(reviewSeq)..":"..tostring(now),scope=scope,list=list,boots=boots,
   expires=now+(io.config.maintenance and io.config.maintenance.confirmation_seconds or 30),override=false}
  return true,"REVIEW RESTART"
 end
 local r=self.review
 if not r or action.token~=r.token or now>r.expires then self.review=nil;return false,"RESTART REVIEW EXPIRED" end
 local state=self:maintenanceState(io,now)
 if not state.altitudeValid and not state.disassembled then return false,"FRESH CoM ALTITUDE REQUIRED" end
 if kind=="maintenance_override" then r.override=true;return true,"ONE RESTART OVERRIDE READY; CONFIRM SEPARATELY" end
 if kind~="maintenance_confirm" then return false,"INVALID MAINTENANCE ACTION" end
 if state.locked and not r.override then return false,"ALTITUDE LOCK: OVERRIDE REQUIRED" end
 for _,q in ipairs(r.list) do
  if not io:nodeFresh(q,now) or io.nodes[q].boot~=r.boots[q] then self.review=nil;return false,q.." NODE CHANGED; REVIEW AGAIN" end
 end
 self.ports.clearIssue()
 self.review=nil;self.ports.stop("LIFT RESTART REQUESTED")
 self.job={operation="restart",list=r.list,index=1,boots=r.boots,override=r.override}
 self:updateMaintenance(io,now);return true,"RESTART QUEUED"
end
-- Summary: Advance the current chamber maintenance operation through acknowledgement and reconnect.
function Maintenance:updateMaintenance(io,now)
 if self.review and now>self.review.expires then self.review=nil end
 local job=self.job;if not job then return end
 local q=job.list[job.index]
 if not q then
  self.status=(MAINTENANCE_NAMES[job.operation] or string.upper(job.operation)).." COMPLETE";self.job=nil
  self.ports.clearIssue("Core flight maintenance recovered: "..job.operation.." complete")
  return
 end
 if job.seq then
  -- A restarted node counts once it reports a new boot and can resume lift.
  -- While disassembled there is no lift to resume, so the new boot suffices.
  local node=io.nodes[q]
  if job.operation=="restart" and io:nodeFresh(q,now) and node.boot~=job.boots[q] and
   (self:maintenanceState(io,now).disassembled or
    (node.startReady and node.altitude and node.altitude.valid and
     node.balloon and node.balloon.hasBalloonValid and node.balloon.hasBalloon)) then
   job.index=job.index+1;job.seq=nil;self.status=q.." RECONNECTED";return
  end
  if now-job.sentAt>(io.config.maintenance and io.config.maintenance.reconnect_timeout_seconds or 20) then
   failMaintenance(self,job,q.." "..string.upper(job.operation).." TIMED OUT; CHECK CONSOLE")
  end
  return
 end
 if job.operation=="restart" then
  local state=self:maintenanceState(io,now)
  -- Reassembly mid-sequence restores the altitude lock for the remaining nodes.
  if (not state.altitudeValid and not state.disassembled) or (state.locked and not job.override) then
   failMaintenance(self,job,"ALTITUDE LOCK CHANGED; REMAINING RESTARTS STOPPED");return
  end
 end
 -- Each ALL restart is sent only after the previous node has reconnected.
 if not io:nodeFresh(q,now) or io.nodes[q].boot~=job.boots[q] then
  failMaintenance(self,job,q.." NODE CHANGED; OPERATION STOPPED");return
 end
 local ok,seq=io:sendLiftMaintenance(q,job.operation)
 if not ok then failMaintenance(self,job,q.." SEND FAILED: "..tostring(seq));return end
 job.seq=seq;job.sentAt=now;job.quadrant=q
 self.status=q..(job.operation=="restart" and " WAITING FOR RECONNECT" or
  (job.operation=="probe_cycle" and " RESTARTING PROBE" or " RECHECKING HARDWARE"))
end
-- Summary: Correlate a chamber maintenance reply with the active operation.
function Maintenance:maintenanceAck(io,sender,message,now)
 local job=self.job
 if not job or type(message)~="table" or message.v~=1 or message.kind~="lift_maintenance_ack" or
  message.session~=io.session or message.seq~=job.seq or message.operation~=job.operation or
  message.quadrant~=job.quadrant or message.nodeBoot~=job.boots[job.quadrant] or
  sender~=io.config.node_ids[job.quadrant] then return false end
 if message.ok~=true then failMaintenance(self,job,job.quadrant.." FAILED: "..tostring(message.detail or "REMOTE OPERATION FAILED"):sub(1,160))
 elseif job.operation=="recheck" or job.operation=="probe_cycle" then
  self.status=job.quadrant.." "..tostring(message.detail or "DONE"):sub(1,160)
  job.index=job.index+1;job.seq=nil
 end
 return true
end


return Maintenance
