local Mathx = require("avionics.mathx")
-- Section: Sideways guidance | Selected displacement, braking and pilot handover.
-- Lateral input and guidance only. Actuator authority remains in Thrust.
local Lateral={};Lateral.__index=Lateral
local finite = Mathx.finite
local clamp = Mathx.clamp
local function delta(a,b) return (a-b+180)%360-180 end
-- Remaining sideways distance, in blocks, at which the selected-strafe starting
-- bias reaches its full 55 points. Closer targets receive a proportional share.
-- Prop spin-down holds a strong push for several seconds after release, so a
-- full bias near the target carries her through it and into a growing swing.
local STARTING_BIAS_FULL_BLOCKS=6
local CRUISE_FULL_BLOCKS=20
local SELECTED_INTEGRAL_LIMIT=.75
local APPROACH_INTEGRAL_LIMIT=.3
-- Summary: Create sideways guidance and populate missing selected-strafe tuning.
-- Speeds are blocks/s, deceleration is blocks/s^2 and response delay is seconds.
function Lateral.new(config)
 local c=config.cockpit
 if type(c)=='table' then
  if c.lateral_selected_speed==nil then c.lateral_selected_speed=1 end
  if c.lateral_deceleration==nil then c.lateral_deceleration=.08 end
  if c.lateral_response_seconds==nil then c.lateral_response_seconds=3 end
 end
 return setmetatable({config=config,mode="MANUAL",state="MANUAL",waitNeutral=false,offset=0,output=0},Lateral)
end
-- Summary: Clear lateral demand and guidance history; strafe input acts from the next sample.
function Lateral:cancel()
 self.mode="MANUAL";self.state="MANUAL";self.offset=0;self.track=nil;self.pending=false
 self.braking=false;self.output=0;self.integral=0;self.manual=0;self.hold=nil;self.waitNeutral=false
 self.settledAt=nil;self.lastAt=nil;self.turnQuietUntil=nil
 self.positionTrace=nil
 self.manualEngaged=false;self.releaseBraking=false
 self.targetSpeed=nil;self.stoppingDistance=nil
 self.lastSpeed=nil;self.speedAcceleration=0
end
-- Section: Sideways guidance | Selected displacement, braking and pilot handover.
-- Summary: Validate the vessel observations used for sideways position guidance.
function Lateral:telemetry(io,now)
 local v=io.vessel or {};local p=v.position;local vel=v.linearVelocity
 if v.valid~=true or v.geometryVerified~=true or v.velocityFrameVerified~=true or
  not finite(v.at) or now<v.at or now-v.at>((self.config.network or {}).sensor_stale_seconds or 3) or
  not finite(v.heading) or type(v.uuid)~="string" or type(p)~="table" or
  not finite(p.x) or not finite(p.z) or type(vel)~="table" or not finite(vel.x) or not finite(vel.z) then
  return nil,"FRESH LATERAL POSITION / VELOCITY REQUIRED"
 end
 return v
end
-- Summary: Start selected sideways travel at zero offset from the current position.
function Lateral:select(mode,io,now)
 if mode~="MANUAL" and mode~="SEL" then return false,"INVALID LATERAL MODE" end
 if io.autopilot and io.autopilot.active or io.positionAnchor and io.positionAnchor.active then
  return false,"AP / ANCHOR OWNS LATERAL CONTROL"
 end
 if mode=="MANUAL" then self:cancel();return true end
 local v,reason=self:telemetry(io,now);if not v then return false,reason end
 self:cancel();self.mode="SEL";self.state="IDLE";self.track={x=v.position.x,z=v.position.z,travelled=0};self.uuid=v.uuid
 return true
end
-- Summary: Interpret lateral pilot input into bounded displacement and braking intent.
function Lateral:input(raw,at,dt)
 local left,right=raw.left_lift>0,raw.right_lift>0
 if not left and not right then self.waitNeutral=false end
 if self.mode=="SEL" and left and right and not self.waitNeutral then
  self.mode="MANUAL";self.offset=0;self.track=nil;self.pending=false;self.braking=true
  self.state="BRAKING";self.output=0;self.integral=0;self.manual=0;self.waitNeutral=true;self.hold=nil;self.settledAt=nil
  return
 end
 if self.waitNeutral or self.braking then self.manual=0;self.hold=nil;return end
 local direction=left==right and 0 or (right and 1 or -1)
 local c=self.config.cockpit or {}
 if self.mode=="MANUAL" then
  self.manual=direction==0 and 0 or (raw.right_lift-raw.left_lift)/15*(c.lateral_strength_percent or 50)/100
  self.state=self.releaseBraking and self.manual==0 and "BRAKING" or "MANUAL";return
 end
 if direction==0 then self.hold=nil;return end
 local change=0
 if not self.hold or self.hold.direction~=direction then
  self.hold={direction=direction,start=at};change=direction*(c.lateral_offset_step_blocks or .5)
 else
  local delay=c.lateral_hold_delay_seconds or .5
  -- Share altitude's slow/medium/fast hold rates and thresholds. Integrate
  -- each rate interval across at most 0.25 s of fresh input, including a
  -- threshold crossed within that sample. Tap size remains strafe-specific.
  local held=math.max(0,at-self.hold.start)
  local previous=math.max(delay,held-clamp(dt,0,.25))
  local medium=c.altitude_medium_after_seconds or 2
  local fast=c.altitude_fast_after_seconds or 5
  local slowRate=c.altitude_rate_slow or 1
  local mediumRate=c.altitude_rate_medium or 5
  local fastRate=c.altitude_rate_fast or 10
  local slowSeconds=math.max(0,math.min(held,medium)-previous)
  local mediumSeconds=math.max(0,math.min(held,fast)-math.max(previous,medium))
  local fastSeconds=math.max(0,held-math.max(previous,fast))
  change=direction*(slowSeconds*slowRate+mediumSeconds*mediumRate+fastSeconds*fastRate)
 end
 if change~=0 then self.offset=clamp(self.offset+change,-100,100);self.pending=true;self.settledAt=nil end
end
-- Summary: Compute sideways demand and braking from the current offset and velocity.
function Lateral:evaluate(io,now,controls,yaw)
 self.targetSpeed=nil;self.stoppingDistance=nil
 if controls.lateralStopLock or controls.available~=true or io.autopilot and io.autopilot.active or io.positionAnchor and io.positionAnchor.active then
  self:cancel();return 0
 end
 if self.mode=="MANUAL" and not self.braking then
  -- Observe manual travel along the vessel's sideways axis. Observation loss
  -- clears recorded measurements while pilot thrust remains available.
  local observed,reason=self:telemetry(io,now)
  self.speed=nil;self.referenceHeading=nil;self.remaining=nil;self.positionTrace=nil
  self.reason=reason
  if observed then
   local angle=math.rad(observed.heading)
   self.speed=observed.linearVelocity.x*math.cos(angle)+observed.linearVelocity.z*math.sin(angle)
   self.referenceHeading=observed.heading
   local observation=observed.positionObservation or {}
   local raw=observation.raw or observed.position
   self.positionTrace={rawX=raw.x,rawZ=raw.z,x=observed.position.x,z=observed.position.z,
    sampleAt=observation.at,projectedAt=observation.projectedAt,
    velocityAt=observation.projectionVelocityAt,evaluatedAt=now}
  end
  self.output=self.manual or 0
  if self.output~=0 then
   -- Pilot input takes ownership immediately, including reversal during braking.
   self.manualEngaged=true
   self.releaseBraking=false
   self.state="MANUAL"
  else
   -- Arm release braking only after pilot translation. Fresh observations
   -- start braking above 0.3 b/s and finish below 0.1 b/s to avoid chatter.
   if self.manualEngaged then
    self.releaseBraking=observed~=nil and math.abs(self.speed)>.3
    self.manualEngaged=false
   end
   if not observed or math.abs(self.speed or 0)<=.1 then self.releaseBraking=false end
   if self.releaseBraking then
    self.output=clamp(-.8*self.speed,-1,1)
    self.state="BRAKING"
   else
    self.state="MANUAL"
   end
  end
  return self.output
 end
 local v,reason=self:telemetry(io,now)
 if not v or self.uuid and v.uuid~=self.uuid then
  self:cancel();self.state="UNAVAILABLE";self.reason=reason or "VESSEL IDENTITY CHANGED";return 0
 end
 self.reason=nil
 local heading=controls.modes.heading=="SEL" and controls.targets.heading or v.heading
 if not finite(heading) then self:cancel();return 0 end
 local angle=math.rad(heading);local nx,nz=math.cos(angle),math.sin(angle)
 local speed=v.linearVelocity.x*nx+v.linearVelocity.z*nz
 -- Treat sub-centimetre-per-second readings as settled sensor noise.
 if math.abs(speed)<.01 then speed=0 end
 local dt=self.lastAt and v.at-self.lastAt or 0
 local rate=self.lastHeading and dt>0 and math.abs(delta(v.heading,self.lastHeading))/dt or 0
 if dt>0 or not self.lastAt then self.lastAt=v.at;self.lastHeading=v.heading end
 dt=clamp(dt,0,.5)
 -- Heading-hold torque can persist at a settled heading. Pause translation
 -- for pilot turn input, measured rotation or a heading still being acquired.
 local turning=self.mode=="SEL" and (math.abs(controls.yaw or 0)>.02 or rate>.5 or math.abs(delta(heading,v.heading))>3)
 -- Sideways travel is summed one sample at a time along the current reference
 -- axis, so forward flight adds nothing and the offset stays relative to her
 -- present track after a heading change. Movement during a turn is skipped.
 local track=self.track
 self.positionTrace=nil
 if track then
  local credited=0
  if not turning then
   credited=(v.position.x-track.x)*nx+(v.position.z-track.z)*nz
   track.travelled=track.travelled+credited
  end
  local observation=v.positionObservation or {}
  local raw=observation.raw or v.position
  self.positionTrace={rawX=raw.x,rawZ=raw.z,x=v.position.x,z=v.position.z,
   sampleAt=observation.at,projectedAt=observation.projectedAt,velocityAt=observation.projectionVelocityAt,
   evaluatedAt=now,credited=credited,travelled=track.travelled,turning=turning}
  track.x,track.z=v.position.x,v.position.z
 end
 local error=track and self.offset-track.travelled or 0
 self.remaining=error;self.speed=speed;self.referenceHeading=heading
 if self.mode=="SEL" then
  if turning then self.turnQuietUntil=now+1 end
  if self.turnQuietUntil and now<self.turnQuietUntil then
   self.lastSpeed=nil;self.speedAcceleration=0
   self.output=0;self.integral=0;self.settledAt=nil;self.state="TURNING";return 0
  end
  if not self.pending then
   -- Idle keeps no target: a new press measures from her position at that moment.
   self.offset=0;self.remaining=0;if track then track.travelled=0 end
   self.output=0;self.integral=0;self.state="IDLE";return 0
  end
 end
 local settled=math.abs(speed)<=.05 and (self.braking or math.abs(error)<=.2)
 if settled then self.settledAt=self.settledAt or now else self.settledAt=nil end
 if self.settledAt and now-self.settledAt>=1 then
  self.output=0;self.integral=0;self.pending=false
  -- A finished strafe keeps nothing: the next press starts a new offset from where she is now.
  if not self.braking then
   self.offset=0;self.remaining=0
   if track then self.track={x=v.position.x,z=v.position.z,travelled=0} end
  end
  if self.braking then self.braking=false;self.waitNeutral=true;self.state="MANUAL"
  else self.state="IDLE" end
  return 0
 end
 local c=self.config.cockpit or {}
 local cruise=finite(c.lateral_selected_speed) and clamp(c.lateral_selected_speed,.1,2) or 1
 local deceleration=finite(c.lateral_deceleration) and clamp(c.lateral_deceleration,.01,1) or .08
 local response=finite(c.lateral_response_seconds) and clamp(c.lateral_response_seconds,0,10) or 3
 local distance=math.abs(error)
 -- Blend the old 0.5 b/s approach into cruise from 6 to 20 blocks remaining.
 -- The stopping-speed solution reserves response*v + v^2/(2*a) blocks. Keep
 -- the existing slow approach below 0.5 b/s; position feedback handles its lead.
 local approach=math.min(.5,cruise)
 local blend=clamp((distance-STARTING_BIAS_FULL_BLOCKS)/(CRUISE_FULL_BLOCKS-STARTING_BIAS_FULL_BLOCKS),0,1)
 local speedLimit=approach+(cruise-approach)*blend
 local stoppingSpeed=deceleration*(math.sqrt(response*response+2*math.max(0,distance-.2)/deceleration)-response)
 speedLimit=math.min(speedLimit,math.max(approach,stoppingSpeed))
 local desired=self.braking and 0 or clamp((error-speed*response)*.25,-speedLimit,speedLimit)
 self.targetSpeed=desired
 self.stoppingDistance=math.abs(speed)*response+speed*speed/(2*deceleration)
 -- Lead cruise-speed feedback through the response delay. Smooth the
 -- quantized derivative over one second and fade prediction out with cruise
 -- so the existing slow final positioning keeps its measured-speed feedback.
 if dt>0 and finite(self.lastSpeed) then
  local acceleration=clamp((speed-self.lastSpeed)/dt,-1,1)
  local alpha=dt/(1+dt)
  self.speedAcceleration=(self.speedAcceleration or 0)+alpha*(acceleration-(self.speedAcceleration or 0))
 end
 self.lastSpeed=speed
 local lead=self.mode=='SEL' and not self.braking and blend or 0
 local projectedSpeed=speed+(self.speedAcceleration or 0)*response*lead
 local velocityError=desired-speed
 local feedbackError=desired-projectedSpeed
 local integralLimit=APPROACH_INTEGRAL_LIMIT+(SELECTED_INTEGRAL_LIMIT-APPROACH_INTEGRAL_LIMIT)*blend
 local integral=clamp(self.integral or 0,-integralLimit,integralLimit)
 -- Accumulate only during a selected approach. Shed drive bias as soon as
 -- motion requires braking; keep stopping and handover free of stored thrust.
 if settled or self.braking or speed*velocityError<0 or integral*velocityError<0 then integral=0 end
 local previousIntegral=integral
 -- Sustained motion needs enough learned drive to overcome drag. The previous
 -- 15-point limit stranded the recorded 0.5 b/s request at 0.351 b/s. Retain
 -- up to 75 points in cruise, tapering to 30 near the target; clear it on
 -- braking/reversal and freeze accumulation at saturation.
 if not self.braking and not settled then
  integral=clamp(integral+.08*velocityError*dt,-integralLimit,integralLimit)
 end
 -- Add up to 55 percentage points while selected travel accelerates toward
 -- its target. At rest with a 0.5 b/s request and 6 or more blocks to go this
 -- lifts the proportional baseline from 20% to 75%, before integral correction
 -- and output slew. Fade with velocity error, reaching zero at requested speed.
 -- Scale by remaining distance over STARTING_BIAS_FULL_BLOCKS: the return from
 -- a 1.5-block overshoot receives a quarter of the bias. Braking, settling and
 -- turn pauses retain their existing output behavior.
 local startingBias=0
 if self.mode=="SEL" and not self.braking and not settled and desired*velocityError>0 then
  startingBias=.55*clamp(math.abs(velocityError)/.5,0,1)*clamp(math.abs(error)/STARTING_BIAS_FULL_BLOCKS,0,1)
   *(velocityError>0 and 1 or -1)
 end
 local rawWanted=.4*feedbackError+integral+startingBias
 if (rawWanted>1 and velocityError>0) or (rawWanted< -1 and velocityError<0) then
  integral=previousIntegral
  rawWanted=.4*feedbackError+integral+startingBias
 end
 self.integral=integral
 -- Stop feeding the residual correction as soon as the quiet band is reached;
 -- otherwise delayed drive can repeatedly break the one-second settle check.
 local wanted=settled and 0 or clamp(rawWanted,-1,1)
 -- Active braking is thrust against the current motion. Drag stops the vessel quickly
 -- below the configured speed, so that thrust is withheld and the drives stay idle.
 -- A selected approach that has passed its target by more than the settle tolerance
 -- still returns, because that thrust corrects position and does not brake.
 local brakeMinimum=(self.config.cockpit or {}).lateral_brake_minimum_speed
 if not finite(brakeMinimum) then brakeMinimum=2 end
 local passedTarget=not self.braking and error*speed<0 and math.abs(error)>.2
 -- Selected positioning must brake before its response/coast budget reaches
 -- the target, even below the general 2 b/s coast threshold. Keep the 0.05 b/s
 -- quiet band and the existing explicit/manual stop behavior.
 local selectedBrake=self.mode=='SEL' and not self.braking and math.abs(speed)>.05 and
  (error*speed>0 or distance<=.2) and distance<=self.stoppingDistance+.2
 if wanted*speed<0 and math.abs(speed)<brakeMinimum and not passedTarget and not selectedBrake then wanted=0 end
 self.output=clamp(wanted,(self.output or 0)-.5*dt,(self.output or 0)+.5*dt)
 self.state=self.braking and "BRAKING" or (speed*(desired-speed)<0 and "BRAKING" or "MOVING")
 -- Guidance normal follows current/selected heading; actuators follow the bow.
 return self.output*math.cos(math.rad(delta(heading,v.heading)))
end
function Lateral:snapshot()
 return {mode=self.mode,state=self.state,offset=self.offset,remaining=self.remaining,
  sidewaysSpeed=self.speed,referenceHeading=self.referenceHeading,active=self.pending or self.braking or self.releaseBraking or false,
  waitingForNeutral=self.waitNeutral,reason=self.reason,targetSpeed=self.targetSpeed,
  speedIntegral=self.integral,output=self.output,stoppingDistance=self.stoppingDistance}
end
return Lateral
