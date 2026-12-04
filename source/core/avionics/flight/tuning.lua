-- Section: PID tuning | Bounded tests, measured results and recovery of captured targets.
local clamp=require("avionics.mathx").clamp
local Tuning={}
local QUADS={"FL","FR","BL","BR"}

-- Summary: Create the operator tuning controller with the live gains and bounded authority ports.
function Tuning.new(config,vertical,ports)
    return setmetatable({config=config,vertical=vertical,ports=ports},{__index=Tuning})
end

-- Summary: Capture tuning gains and provider ceilings for the test report.
local function clone(value)
    if type(value)~="table" then return value end
    local result={}
    for key,item in pairs(value) do result[key]=clone(item) end
    return result
end

-- Tuning is temporary authority, never permanent commissioning. Tests capture
-- actual provider ceilings, bypass approval flags only, and keep burner trim fixed.
-- Section: Bounded tests | Captured baselines, bounded demand and result persistence.
-- Summary: Check telemetry, hover stability and vent headroom for a bounded PID test.
function Tuning:tuningReady(io,now)
 if not io.config.tuning or io.config.tuning.enabled~=true then return false,"TUNING MODE DISABLED" end
 if self.ports.busy() then return false,"FINISH OTHER LIFT OPERATION FIRST" end
 local ok,reason=self.ports.check(io,now);if not ok then return false,reason end
 for _,q in ipairs(QUADS) do
  local n=io.nodes[q]
  if not self.run and (n.armed or n.operationBusy) then return false,q.." CONTROLLER STILL OPERATING" end
  if n.tuningSupported~=true then return false,q.." LOAD TUNING RECEIVER" end
  for _,p in pairs(n.providers) do if p.controlRole=="bulk" and
   (math.floor(p.targetAmount*.95)<p.minimumNonzeroTarget or math.ceil(p.targetAmount*1.05)>p.maxTarget) then
   return false,q.." HOVER BASELINE NEEDS +/-5% VENT HEADROOM"
  end end
 end
 local baseline={}
 for _,q in ipairs(QUADS) do
  baseline[q]={}
  for name,p in pairs(io.nodes[q].providers) do baseline[q][name]=p.targetAmount end
 end
 local within,capReason=self.ports.fit(io,baseline,now,io.vessel.altitude)
 if not within then return false,capReason end
 return true
end
-- Summary: Store the PID test measurements and its baseline-restoration result.
function Tuning:finishTuning(io,status)
 local t=self.run;if not t then return end
 for _,q in ipairs(QUADS) do io:cancelTuning(q,t.id) end
 local report={schema_version=1,id=t.id,mode=t.mode,direction=t.direction,status=status,
  baselineY=t.y,target=t.target,gains=clone(t.gains),baselineCeilings=clone(t.baseline),samples=t.samples,
  peakError=t.peakError or 0,rmsError=t.count>0 and math.sqrt(t.errorSquares/t.count) or 0,
  saturationSamples=t.saturationSamples,baselineRestored=t.restored==true}
 self.result={status=status,peakError=report.peakError,rmsError=report.rmsError,
  saturationSamples=report.saturationSamples,baselineRestored=report.baselineRestored,mode=t.mode}
 self.run=nil;self.hoverSince=nil
 local ok,reason=self.ports.persist(report)
 if not ok then self.result.saveError=tostring(reason) end
 self.ports.finished(status,report.baselineRestored)
end
function Tuning:abortTuning(io,reason)
 -- Faults cancel queued/future writes. No blind restoration against stale devices.
 self:finishTuning(io,"ABORTED: "..tostring(reason))
end
-- Summary: Review, confirm, cancel or stop a bounded PID test.
function Tuning:tuningRequest(io,action,now)
 if action.type=="tuning_cancel" then self.review=nil;return true end
 if action.type=="tuning_stop" then
  if not self.run then return false,"NO ACTIVE TUNING TEST" end
  self.run.phase="RESTORING";self.run.endReason="STOPPED";self.run.pending=nil;return true,"RESTORING CAPTURED CEILINGS"
 end
 if self.run then return false,"TUNING TEST ALREADY ACTIVE" end
 if action.type=="tuning_review" then
  if action.mode~="VS" and action.mode~="ALT" then return false,"INVALID TUNING TEST" end
  if action.direction~=1 and action.direction~=-1 then return false,"INVALID TEST DIRECTION" end
  local ok,reason=self:tuningReady(io,now);if not ok then return false,reason end
  if not self.hoverSince or now-self.hoverSince<self.config.hover_capture_seconds then return false,"WAIT FOR STABLE HOVER BASELINE" end
  self.reviewSeq=(self.reviewSeq or 0)+1
  self.review={token="tune-"..self.reviewSeq..":"..now,expires=now+30,
   mode=action.mode,direction=action.direction,uuid=io.vessel.uuid,fingerprint=io.hardwareFingerprint,boots={}}
  for _,q in ipairs(QUADS) do self.review.boots[q]=io.nodes[q].boot end
  return true,"REVIEW BOUNDED PID TEST"
 end
 local r=self.review
 if action.type~="tuning_confirm" or not r or r.token~=action.token or now>r.expires then self.review=nil;return false,"TUNING REVIEW EXPIRED" end
 local ok,reason=self:tuningReady(io,now);if not ok then return false,reason end
 if io.vessel.uuid~=r.uuid or io.hardwareFingerprint~=r.fingerprint then self.review=nil;return false,"VESSEL CHANGED; REVIEW AGAIN" end
 if not self.hoverSince or now-self.hoverSince<self.config.hover_capture_seconds
     or math.abs(io.vessel.verticalSpeed)>self.config.hover_max_vertical_speed then return false,"WAIT FOR STABLE HOVER BASELINE" end
 for _,q in ipairs(QUADS) do if io.nodes[q].boot~=r.boots[q] then self.review=nil;return false,"LIFT BOOT CHANGED" end end
 local c=io.config.tuning
 local target=r.mode=="VS" and r.direction*c.speed_step or io.vessel.altitude+r.direction*c.altitude_step
 if r.mode=="ALT" and (target<self.config.minimum_world_y or target>self.config.altitude_ceiling) then return false,"TEST TARGET OUTSIDE WORLD Y LIMITS" end
  self.ports.clearIssue()
  self.run={id=r.token,mode=r.mode,direction=r.direction,target=target,y=io.vessel.altitude,
  uuid=r.uuid,fingerprint=r.fingerprint,boots=r.boots,start=now,lastUpdate=now,phase="RUNNING",
  baseline={},samples={},count=0,errorSquares=0,peakError=0,saturationSamples=0,effort=0,
  gains={altitude=clone(self.config.altitude_pid),verticalSpeed=clone(self.config.vertical_speed_pid)}}
 for _,q in ipairs(QUADS) do
  self.run.baseline[q]={};for name,p in pairs(io.nodes[q].providers) do self.run.baseline[q][name]=p.targetAmount end
 end
 self.review=nil;self.ports.clearMaintenanceReview()
 self.vertical.outer:reset(io.vessel.altitude);self.vertical.inner:reset(io.vessel.verticalSpeed)
 -- First writes are the unchanged captured caps; nodes establish a bounded lease.
 self:sendTuningTargets(io,self.run.baseline,now,true)
 return self.run~=nil,self.run and "TUNING STARTED" or "TUNING SEND FAILED"
end
-- Summary: Send the bounded test target maps to their configured chambers.
function Tuning:sendTuningTargets(io,maps,now,first)
 local t=self.run
 if not t then return false end
 local within,reason=self.ports.fit(io,maps,now,io.vessel and io.vessel.altitude)
 if not within then self:abortTuning(io,reason or "LIFT CAPACITY CHANGED");return false end
 t.pending={};t.sentAt=now
 for _,q in ipairs(QUADS) do
  local ok,seq=io:sendTuningCommand(q,maps[q],t.id,t.baseline[q],first)
  if not ok then self:abortTuning(io,q.." SEND FAILED: "..tostring(seq));return false end
  t.pending[q]={seq=seq,targets=maps[q]}
 end
 return true
end
-- Summary: Advance the active PID test and restore its captured provider ceilings.
function Tuning:updateTuning(io,now)
 if self.review and now>self.review.expires then self.review=nil end
 local ready,reason=self:tuningReady(io,now)
 local t=self.run
 if not t then
  if ready and math.abs(io.vessel.verticalSpeed)<=self.config.hover_max_vertical_speed then self.hoverSince=self.hoverSince or now else self.hoverSince=nil end
  local available=ready and self.hoverSince~=nil and now-self.hoverSince>=self.config.hover_capture_seconds
  self.snapshot={available=available,
   reason=not available and (reason or "WAIT FOR STABLE HOVER BASELINE") or nil,review=self.review,result=self.result,active=false}
  return
 end
 local good,fault=self.ports.check(io,now)
 if not good then self:abortTuning(io,fault)
 elseif io.vessel.uuid~=t.uuid or io.hardwareFingerprint~=t.fingerprint then self:abortTuning(io,"VESSEL / SENSOR BINDINGS CHANGED")
 elseif (((io.inputs or {}).raw or {}).ap_disconnect or 0)>0 then self:abortTuning(io,"MANUAL DISCONNECT")
 elseif math.abs(io.vessel.altitude-t.y)>3 or math.abs(io.vessel.verticalSpeed)>.5 or
  io.vessel.altitude<self.config.minimum_world_y or io.vessel.altitude>self.config.altitude_ceiling then self:abortTuning(io,"TEST MOTION LIMIT EXCEEDED")
 else
  for _,q in ipairs(QUADS) do if io.nodes[q].boot~=t.boots[q] then self:abortTuning(io,"LIFT BOOT CHANGED");break end end
 end
 if not self.run then self.snapshot={active=false,result=self.result};return end
 self.snapshot={active=true,mode=t.mode,phase=t.phase,target=t.target,elapsed=now-t.start,
  remaining=math.max(0,io.config.tuning.duration_seconds-(now-t.start)),effort=t.effort,
  sampleCount=t.count,peakError=t.peakError,rmsError=t.count>0 and math.sqrt(t.errorSquares/t.count) or 0}
 if now-t.start>=io.config.tuning.duration_seconds and t.phase=="RUNNING" then t.phase="RESTORING";t.endReason="COMPLETE" end
 if t.pending then
  local applied=true;for _,q in ipairs(QUADS) do if not io:commandWasApplied(q,t.pending[q].seq,t.pending[q].targets) then applied=false end end
  if not applied then
   t.lastUpdate=now -- Freeze integration during wired writes, rather than replaying the wait.
   if now-t.sentAt>15 then self:abortTuning(io,"COMMAND ACK TIMEOUT") end
   return
  end
  t.pending=nil
  if t.restoringSent then t.restored=true;self:finishTuning(io,t.endReason or "COMPLETE");self.snapshot={active=false,result=self.result};return end
 end
 if t.phase=="RESTORING" then t.restoringSent=true;self:sendTuningTargets(io,t.baseline,now,false);return end
 local dt=now-t.lastUpdate;if dt<io.config.network.sample_interval_seconds then return end
 if dt<=0 or dt>3 then self:abortTuning(io,"CONTROL SAMPLE GAP");return end
 t.lastUpdate=now
 local limit=math.min(.05,self.config.max_feed_fraction)
 local oldOuterI,oldInnerI=self.vertical:integrals()
 local verticalTarget=t.mode=="VS" and t.target or self.vertical.outer:step(t.target,io.vessel.altitude,dt,-.1,.1)
 local effort,saturated=self.vertical.inner:step(verticalTarget,io.vessel.verticalSpeed,dt,-limit,limit)
 local bounded=clamp(effort,t.effort-.01*dt,t.effort+.01*dt)
 if bounded~=effort then saturated=true;self.vertical:restoreIntegrals(oldOuterI,oldInnerI) end
 t.effort=bounded;local maps={}
 for _,q in ipairs(QUADS) do maps[q]={};for name,p in pairs(io.nodes[q].providers) do
  local base=t.baseline[q][name]
  maps[q][name]=p.controlRole=="bulk" and clamp(math.floor(base*(1+t.effort)+.5),math.ceil(base*.95),math.floor(base*1.05)) or base
 end end
 local error=t.target-(t.mode=="VS" and io.vessel.verticalSpeed or io.vessel.altitude)
 t.count=t.count+1;t.errorSquares=t.errorSquares+error*error;t.peakError=math.max(t.peakError,math.abs(error))
 if saturated then t.saturationSamples=t.saturationSamples+1 end
 if #t.samples<200 then
  local quadrants={}
  for _,q in ipairs(QUADS) do
   local node=io.nodes[q];local b=node.balloon
   quadrants[q]={lift=b.lift,gasAmount=b.gasMixAmount,filledVolume=b.filledVolume,gasOutput=node.totalGasOutput}
  end
  t.samples[#t.samples+1]={seconds=now-t.start,y=io.vessel.altitude,verticalSpeed=io.vessel.verticalSpeed,
   target=t.target,verticalTarget=verticalTarget,effort=t.effort,error=error,saturated=saturated,quadrants=quadrants}
 end
 self:sendTuningTargets(io,maps,now,false)
end

-- Section: Flight lifecycle | Operator actions, runtime gates and cached presentation.
return Tuning
