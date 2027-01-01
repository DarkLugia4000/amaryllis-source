"""Flight control, autopilot, propulsion and recovery."""

# ======================================================================
# From test_autopilot: Current-source course guidance, safety, propulsion and bundled display checks.
# ======================================================================
import json
import unittest

import project
from tests.test_builder import LuaRuntime, collected_checkout, table, python_value, native_runtime, preload_endpoint_modules

ROOT = project.ROOT
REPORT = ROOT / "output/tests/ap-course-guidance"

AP_HARNESS = r"""
NOW=10
os.clock=function() return NOW end
os.__amaryllisLog=function() end
package=package or {path=''}
function clone(value)
    if type(value)~="table" then return value end
    local result={};for k,v in pairs(value) do result[k]=clone(v) end;return result
end
local loaded={}
function require(name)
    if name=='hardware' then return {thrust={}} end
    if loaded[name] then return loaded[name] end
    if package.preload[name] then loaded[name]=package.preload[name]();return loaded[name] end
    local source=assert(SOURCES['/'..name:gsub('%.','/')..'.lua'],name)
    loaded[name]=assert(load(source,'@'..name))()
    return loaded[name]
end
AP=require('avionics.autopilot')
Thrust=require('avionics.thrust')
function sample(io,at,x,z,heading,vx,vz)
    NOW=at
    local r=math.rad(heading)
    io.vessel={valid=true,at=at,uuid='ship',position={x=x,y=160,z=z},
        linearVelocity={x=vx,y=0,z=vz},forwardDirection={x=math.sin(r),y=0,z=-math.cos(r)},
        heading=heading,forwardSpeed=vx*math.sin(r)-vz*math.cos(r),
        -- ALTITUDE / VERTICAL_SPEED: optional globals for tests that model the climb.
        altitude=ALTITUDE or 160,verticalSpeed=VERTICAL_SPEED or 0,geometryVerified=true,velocityFrameVerified=true,
        mass=200000,environment={airPressure=1,gravity={y=-9.8}}}
end
function fixture(heading,vx)
    local config=clone(CONFIG);config.thrust.enabled=true
    assert(require('avionics.navigation_settings').ensure(config))
    -- Horizontal-guidance fixtures fly at a fixed Y; tests of cruise altitude set CRUISE_ALTITUDE_ON.
    config.navigation.autopilot.cruise_altitude_enabled=CRUISE_ALTITUDE_ON and 1 or 0
    local thrust=Thrust.new(config)
    thrust.controllerReady=function() return true end
    thrust.activationReady=function() return true end
    thrust.fresh=function() return true end
    thrust.speedApplied=function() return {left=0,right=0} end
    for _,role in ipairs(thrust.UNITS) do
        thrust.units[role]={status={available=true,readings={{speedRaw=0,validity={speedRaw=true}}}}}
    end
    local io={config=config,identityReady=true,session='session',thrust=thrust,
        nowSeconds=function() return NOW end,inputs={raw={}}}
    for _,key in ipairs({'prop_forward','prop_reverse','left_press','left_lift','right_press','right_lift','ap_disconnect','altitude_up','altitude_down'}) do io.inputs.raw[key]=0 end
    sample(io,10,0,0,heading or 90,vx or 0,0)
    local controls={available=true,modes={heading='MANUAL',throttle='DIRECT',lateral='MANUAL'},
        targets={heading=72,speed=4,altitude=160},speedTargetUuid='ship',headingTargetUuid='ship',
        request=0,yaw=0,sideways=0,holds={},fresh=function() return true end}
    local ap=AP.new(config)
    ap.draft={name='Route',x=10000,z=0,altitude=180,cruiseSpeed=3}
    assert(ap:engage(io,controls,10))
    io.autopilot=ap
    return ap,io,controls,thrust
end
function step(ap,io,c,at,x,z,heading,vx,vz)
    sample(io,at,x or 0,z or 0,heading or 90,vx or 0,vz or 0)
    local proxy,why=ap:update(io,at,c);assert(proxy,why);return proxy
end
function cruising(ap,io,heading)
    ap.state='CRUISE';ap.primaryIdle=false;ap.speedTarget=3
    ap.lastAt=10;ap.course={engagedAt=ap.engagedAt,mode='TRACK',sampleAt=10,headingAt=10,heading=heading or 90,trim=0}
end
"""

CASES = {
'impact_is_an_emergency_stop': r"""
local ap,io,c=fixture();cruising(ap,io)
c.modes.throttle='SEL';c.targets.speed=4
io.motionWarnings={lastImpactEvent={seq=1,kind='POSSIBLE IMPACT',axis='MOTION',detail='DELTA V 18.00'}}
sample(io,11,3,0,90,3,0);assert(ap:update(io,11,c)==nil)
assert(not ap.active and ap.route==nil,'route cancelled')
assert(ap.reason=='EMERGENCY STOP: POSSIBLE IMPACT (MOTION)',ap.reason)
assert(c.request==0 and c.yaw==0 and c.targets.speed==0,'propulsion demand zero')
assert(c.requireNeutral and c.neutralCause=='EMERGENCY STOP','pilot takes over at neutral')
assert(c.modes.throttle=='SEL','pilot modes kept')
""",
'impact_before_engagement_does_not_stop_the_route': r"""
local _,io,c=fixture()
io.motionWarnings={lastImpactEvent={seq=3,kind='POSSIBLE IMPACT',axis='MOTION'}}
local ap=AP.new(io.config);ap.draft={name='Route',x=10000,z=0,altitude=180,cruiseSpeed=3}
assert(ap:engage(io,c,10));cruising(ap,io)
step(ap,io,c,11,3,0,90,3,0);assert(ap.active,'earlier impact ignored')
io.motionWarnings.lastImpactEvent={seq=4,kind='POSSIBLE IMPACT',axis='ROTATION'}
sample(io,12,6,0,90,3,0);assert(ap:update(io,12,c)==nil)
assert(not ap.active and ap.reason:find('ROTATION'),'a new impact stops it')
""",
'anchor_coast_hysteresis_and_return': r"""
for _,axis in ipairs({'forward','side'}) do
  for _,sign in ipairs({-1,1}) do
    local _,io,c=fixture(90,0)
    local a=require('avionics.anchor').new(io.config)
    c.targets.speed=4;c.request=sign*.75
    assert(a:engage(io,10,nil,c))
    assert(c.targets.speed==0 and c.request==0,"capture clears both drive selections")
    local at=10
    local function drive(speed,x,z)
      at=at+1
      sample(io,at,x or 0,z or 0,90,axis=='forward' and speed or 0,axis=='side' and speed or 0)
      local p=assert(a:update(io,at,c))
      return axis=='forward' and p.request or p.sideways
    end
    drive(0)
    for _,speed in ipairs({.1,1,2,2.5,3}) do
      assert(math.abs(drive(sign*speed))<1e-9,'coast before rearm')
      assert(a.state=='COASTING' or a.state=='SETTLING')
    end
    assert(drive(sign*3.1)*sign<0,'brake above rearm')
    assert(drive(sign*2.5)*sign<0,'retain brake in hysteresis band')
    assert(math.abs(drive(sign*2))<1e-9,'release at stop threshold')
    assert(math.abs(drive(-sign*2.5))<1e-9,'reversal below rearm coasts')
    -- Return from either side; approach above requested speed coasts.
    local x=axis=='forward' and -sign*4 or 0
    local z=axis=='side' and -sign*4 or 0
    assert(drive(0,x,z)*sign>0,'return toward retained point')
    assert(math.abs(drive(sign*.8,x,z))<1e-9,'approach coasts')
    assert(drive(-sign*.8,x,z)*sign>0,'slow departure returns without high-speed braking')
    drive(0);drive(0);drive(0)
    assert(a.state=='ANCHORED')
    assert(math.abs(drive(sign*.1,axis=='forward' and 1 or 0,axis=='side' and 1 or 0))<1e-9,'captured hold band')
    assert(c.modes.throttle=='DIRECT' and c.targets.speed==0,'anchor drive never becomes the pilot selection')
  end
end
""",
'arrival_hands_over_to_anchor_at_once': r"""
for _,x in ipairs({9995,10001}) do
    local ap,io,c=fixture(0)
    step(ap,io,c,11,x,0,0,0,0)
    assert(not ap.active and ap.state=='ARRIVAL','arrival disengages the autopilot in the same update')
    assert(io.positionAnchor.active and io.positionAnchor.state=='BRAKING' and io.positionAnchor.point.x==10000)
    ap:cancel(io,c,'DISENGAGED')
    assert(io.positionAnchor.active,'the anchor belongs to the pilot after the handover')
end
""",
'arrival_sets_selected_heading_to_cruise_heading': r"""
for _,mode in ipairs({'SEL','MANUAL'}) do
    local ap,io,c=fixture(0)
    c.modes=c.modes or {};c.targets=c.targets or {}
    c.modes.heading=mode;c.targets.heading=200
    step(ap,io,c,11,9995,0,0,0,0)
    assert(ap.state=='ARRIVAL')
    if mode=='SEL' then
        assert(c.targets.heading==ap.headingTarget and c.targets.heading~=200,'SEL heading must become the cruise heading')
        assert(c.headingTargetUuid==ap.uuid)
    else assert(c.targets.heading==200,'other heading modes keep their target') end
end
""",
'disengage_sets_selected_heading_to_ap_heading': r"""
for _,mode in ipairs({'SEL','MANUAL'}) do
    local ap,io,c=fixture();cruising(ap,io)
    c.modes.heading=mode;c.targets.heading=200
    assert(ap.active and ap.headingTarget~=200)
    ap:cancel(io,c,'DISENGAGED')
    if mode=='SEL' then
        assert(c.targets.heading==ap.headingTarget and c.headingTargetUuid==ap.uuid,'SEL heading becomes the AP heading')
    else assert(c.targets.heading==200,'other heading modes keep their target') end
end
-- Cancelling an autopilot that is already off leaves the selection alone.
local ap,io,c=fixture();ap:cancel(io,c,'DISENGAGED');c.modes.heading='SEL';c.targets.heading=200;ap.headingTarget=90
ap:cancel(io,c,'DISENGAGED');assert(c.targets.heading==200)
""",
'unnamed_destination_uses_its_coordinates': r"""
assert(AP.label({x=1200.4,z=-350.6})=='1200, -351')
assert(AP.label({name='Dock',x=1,z=2})=='Dock')
assert(AP.label({name='   ',x=5,z=6})=='5, 6')
assert(AP.label({})==nil)
local ap,io,c=fixture();ap:cancel(io,c,'DISENGAGED')
assert(AP.new(io.config).draft.name==nil,'no default name')
assert(ap:edit(io,c,{type='ap_edit',key='name',value='Dock'},10) and ap.draft.name=='Dock')
assert(ap:edit(io,c,{type='ap_edit',key='name',value=''},10) and ap.draft.name==nil,'a blank name removes it')
assert(ap:snapshot(io,c,10).destination.label=='10000, 0')
sample(io,11,0,0,90,0,0)
assert(ap:engage(io,c,11))
assert(ap.route.entries[1].name=='10000, 0','the route carries the coordinate name')
""",
'main_tab_position_entry_drops_a_saved_name': r"""
-- A saved destination picked earlier leaves its name on the draft (as
-- destination_select does); entering X or Z on MAIN names it by coordinates.
local ap,io,c=fixture();ap:cancel(io,c,'DISENGAGED')
local function picked() ap.draft.name='VILL PLAIN';ap.draft.x=2384;ap.draft.z=3616 end
picked()
assert(ap:edit(io,c,{type='ap_edit',key='altitude',value=200},10) and ap.draft.name=='VILL PLAIN','altitude keeps the name')
assert(ap:edit(io,c,{type='ap_edit',key='cruiseSpeed',value=20},10) and ap.draft.name=='VILL PLAIN','speed keeps the name')
assert(ap:edit(io,c,{type='ap_edit',key='x',value=0},10) and ap.draft.name==nil,'a new X drops the name')
assert(ap:snapshot(io,c,10).destination.label=='0, 3616',ap:snapshot(io,c,10).destination.label)
picked();assert(ap:edit(io,c,{type='ap_edit',key='z',value=3616},10) and ap.draft.name==nil,'re-entering Z drops it too')
picked();sample(io,11,40,-25,90,0,0)
assert(ap:edit(io,c,{type='ap_current'},11) and ap.draft.name==nil,'USE CURRENT POSITION drops it')
assert(ap:snapshot(io,c,11).destination.label=='40, -25',ap:snapshot(io,c,11).destination.label)
sample(io,12,0,0,90,0,0);assert(ap:engage(io,c,12))
assert(ap.route.entries[1].name=='40, -25','the route carries the coordinate name')
""",
'short_recovery_resumes_retained_course': r"""
local ap,io,c=fixture();cruising(ap,io)
io.identityReady=false
assert(ap:update(io,10,c)==nil and ap.state=='RETRYING (1)')
io.identityReady=true
local proxy=step(ap,io,c,11,3,0,91,3,0)
assert(ap.state=='CRUISE' and not proxy.apPrimaryIdle and ap.course.mode=='TRACK')
""",
'mode_selections_survive_input_faults_shortcut_and_rebinding': r"""
local ap,io,c=fixture()
io.autopilot=nil;io.inputs.valid=true;io.inputs.at=10;io.inventory={linkBridge='bridge'}
local Controls=require('avionics.controls');local selected=Controls.new(io.config)
selected.modes.heading='SEL';selected.modes.throttle='SEL'
selected.targets={altitude=160};selected.uuid='previous-vessel'
selected:update(io,10)
assert(selected.modes.heading=='SEL' and selected.modes.throttle=='SEL')
assert(selected.headingTargetUuid==nil and selected.speedTargetUuid==nil)
io.identityReady=false;NOW=11;io.inputs.at=11;selected:update(io,11)
assert(selected.modes.heading=='SEL' and selected.modes.throttle=='SEL')
io.identityReady=true;sample(io,12,0,0,90,0,0);io.inputs.at=12
selected.modes.throttle='MANUAL';selected.targets.heading=72;selected.requireNeutral=false
io.inputs.raw.ap_disconnect=15
selected:update(io,12)
assert(selected.modes.throttle=='MANUAL' and selected.modes.heading=='SEL')
io.inputs.raw.ap_disconnect=0;io.inputs.at=13;sample(io,13,0,0,90,0,0)
local ok,why=selected:mode(io,{axis='throttle',mode='DIRECT'},13)
assert(ok,why);assert(selected.modes.throttle=='DIRECT')
selected:clear();assert(selected.modes.heading=='SEL' and selected.modes.throttle=='DIRECT')
""",
'ap_arrival_and_cancel_preserve_every_pilot_mode_combination': r"""
for _,heading in ipairs({'MANUAL','SEL'}) do
    for _,throttle in ipairs({'MANUAL','SEL','DIRECT'}) do
        local ap,io,c=fixture()
        c.modes.heading=heading;c.modes.throttle=throttle
        step(ap,io,c,11,9995,0,90,0,0)
        assert(not ap.active and c.modes.heading==heading and c.modes.throttle==throttle)
        io.positionAnchor:cancel(c,'RELEASED')
        assert(c.modes.heading==heading and c.modes.throttle==throttle)
        ap.active=true;ap:cancel(io,c,'DISENGAGED')
        assert(c.modes.heading==heading and c.modes.throttle==throttle)
        assert(c.targets.heading==(heading=='SEL' and ap.headingTarget or 72) and c.targets.speed==0)
    end
end
""",
'checkpoint_compatibility_and_cancel': r"""
local ap,io,c=fixture()
local checkpoint=ap:checkpoint()
assert(checkpoint.route.entries[1].x==10000)
local restored=AP.new(io.config);assert(restored:restore(checkpoint))
assert(restored.state=='RECOVERING' and restored.primaryIdle and restored.course==nil)
checkpoint.headingTarget=0/0;assert(not AP.new(io.config):restore(checkpoint))
checkpoint.headingTarget=90;assert(AP.new(io.config):restore(checkpoint))
ap.remoteOwner='remote';assert(ap:checkpoint()==nil)
ap:cancel(io,c,'PILOT DISENGAGED')
assert(not ap.active and not ap.primaryIdle and ap.route==nil)
assert(not c.requireNeutral and c.targets.heading==72 and c.targets.speed==4,"AP cancel hands levers back at their position")
""",
'endpoint_keeps_zero_requests_under_normal_lease_and_ramp': r"""
local ap,io,c,thrust=fixture()
thrust.headingDriveDemand=function() return .5 end
local targets=assert(thrust:makeTargets(io,10,ap:guidanceControls(c)))
__THRUST_TEST=true
local endpoint=assert(load(SOURCES['/endpoint-thrust.lua']))()
local state=endpoint.newState({app_core_id=0,enabled=true,bindingsVerified=true,maxCommandTtlSeconds=1},'thrust-ls','boot')
assert(endpoint.processPacket(state,0,{v=1,kind='thrust_session',role='thrust-ls',nodeBoot='boot',session='s'},CONFIG.protocol,10))
local requested={}
for _,drive in ipairs(state.drives) do requested[drive]=targets[drive] end
assert(endpoint.processPacket(state,0,{v=1,kind='thrust_command',role='thrust-ls',nodeBoot='boot',session='s',
    seq=1,ttlSeconds=1,targets=requested},CONFIG.protocol,10))
assert(state.leaseUntil==11 and state.desiredTargets['primary-left']==0)
assert(math.abs(endpoint.ramp(.5,state.desiredTargets['primary-left'],.25,.1)-.475)<1e-9)
assert(endpoint.ramp(.5,state.desiredTargets['primary-left'],.25,1)==.25)
""",
'primary_idle_bypasses_speed_loops_and_keeps_yaw_priority': r"""
local ap,io,c,thrust=fixture()
thrust.headingDriveDemand=function() return .8 end
thrust.speedDriveRequest=function() error('speed loop reached during AP idle') end
thrust.manualAccelerationDriveRequest=function() error('acceleration loop reached during AP idle') end
for _,mode in ipairs({'SEL','MANUAL','DIRECT'}) do
    local proxy=ap:guidanceControls(c);proxy.modes.throttle=mode;proxy.sideways=1
    local targets,why=thrust:makeTargets(io,10,proxy)
    assert(targets,why)
    assert(targets['primary-left']==0 and targets['primary-right']==0)
    local sum=0
    for name,value in pairs(targets) do
        assert(value>=0 and value<=1)
        if name:match('^lateral') then sum=sum+value end
    end
    assert(sum>0 and thrust.request.sideDemand<1)
    assert(thrust.request.primaryIdle and thrust.speedControl.state=='IDLE')
end
""",
'heading_hold_rounding_configuration_validation': r"""
local storage=require('avionics.storage');local config=clone(CONFIG)
config.cockpit.heading_hold_rounding=nil;assert(storage.validateConfig(config))
assert(config.cockpit.heading_hold_rounding==1,'rounding defaults to on')
config.cockpit.heading_hold_rounding=0;assert(storage.validateConfig(config))
for _,value in ipairs({.5,2,-1,'on',true,0/0}) do
 config.cockpit.heading_hold_rounding=value;assert(not storage.validateConfig(config),tostring(value))
end
""",
'sel_overspeed_release_configuration_validation': r"""
local storage=require('avionics.storage');local config=clone(CONFIG)
assert(storage.validateConfig(config))
config.thrust.speed_overspeed_release_per_second=nil;assert(storage.validateConfig(config))
for _,value in ipairs({.01,.04,.1,1}) do
 config.thrust.speed_overspeed_release_per_second=value;assert(storage.validateConfig(config))
end
for _,value in ipairs({0,-.1,1.1,'fast',false,0/0}) do
 config.thrust.speed_overspeed_release_per_second=value
 local ok,why=storage.validateConfig(config)
 assert(not ok and why:find('speed_overspeed_release_per_second',1,true))
end
""",
'sel_overspeed_release_is_gentle_on_fresh_and_repeated_samples': r"""
for _,direction in ipairs({-1,1}) do
 for _,release in ipairs({.1,.04}) do
    local ap,io,c,thrust=fixture()
    local config=io.config.thrust;config.speed_overspeed_release_per_second=release
    config.speed_pid={kp=.5,ki=0,kd=0,integral_limit=1,derivative_filter_seconds=1}
    thrust.speedFeedforwardGain=function() return .025 end
    c.targets.speed=direction*5;c.modes.throttle='SEL'
    thrust.speedLoop={uuid='ship',initialized=true,integral=0,derivative=0,
        lastSampleAt=10,lastMeasurement=direction*5.5,outputAt=10,output=direction*.7}
    sample(io,10.2,0,0,90,direction*5.5,0)
    local out,why=thrust:speedDriveRequest(io,10.2,c);assert(out,why)
    assert(math.abs(out-direction*(.7-release*.2))<1e-9)
    NOW=10.3;out=assert(thrust:speedDriveRequest(io,10.3,c))
    assert(math.abs(out-direction*(.7-release*.3))<1e-9)
    config.speed_output_slew_per_second=.02
    sample(io,10.5,0,0,90,direction*5.5,0)
    local nextOut=assert(thrust:speedDriveRequest(io,10.5,c))
    assert(math.abs(nextOut-out+direction*.02*.2)<1e-9,'retain a slower configured general slew')
 end
end
""",
'sel_overspeed_release_preserves_acceleration_reversal_and_zero': r"""
for _,direction in ipairs({-1,1}) do
 local function request(target,measured,previous)
    local ap,io,c,thrust=fixture()
    local config=io.config.thrust
    config.speed_overspeed_release_per_second=nil
    config.speed_pid={kp=.5,ki=0,kd=0,integral_limit=1,derivative_filter_seconds=1}
    thrust.speedFeedforwardGain=function() return .025 end
    c.targets.speed=target;c.modes.throttle='SEL'
    thrust.speedLoop={uuid='ship',initialized=true,integral=0,derivative=0,
        lastSampleAt=10,lastMeasurement=measured,outputAt=10,output=previous}
    sample(io,10.2,0,0,90,measured,0)
    local out,why=thrust:speedDriveRequest(io,10.2,c);assert(out,why);return out
 end
 assert(math.abs(request(direction*5,direction*5.5,direction*.7)-direction*.68)<1e-9,'existing config gets gentle fallback')
 assert(math.abs(request(direction*5,direction*4,direction*.1)-direction*.15)<1e-9,'acceleration retains general slew')
 assert(math.abs(request(-direction*5,direction*5,direction*.7)-direction*.65)<1e-9,'reversal retains general slew')
 assert(math.abs(request(0,direction*5,direction*.7)-direction*.65)<1e-9,'SEL zero retains braking slew')
end
""",
'sel_zero_coast_rearm_and_explicit_setting': r"""
local ap,io,c,thrust=fixture();c.targets.speed=0;c.modes.throttle='SEL'
local function measure(at,value)
    sample(io,at,0,0,90,value,0)
    local out,why=thrust:speedDriveRequest(io,at,c);assert(out,why)
    return thrust.speedControl
end
assert(measure(10,1.9).zeroCoast)
assert(measure(11,2.5).zeroCoast)
assert(not measure(12,3.1).zeroCoast)
assert(measure(13,-.5).zeroCoast)
thrust:resetSpeedLoop();io.config.thrust.zero_brake_stop_bps=1
assert(not measure(14,1.5).zeroCoast)
thrust:resetSpeedLoop();io.config.thrust.zero_brake_stop_bps=nil
assert(measure(15,1.5).zeroCoast)
""",
'sel_zero_releases_before_residual_reverse_and_retains_latch': r"""
for _,sign in ipairs({-1,1}) do
    local ap,io,c,thrust=fixture();c.targets.speed=0;c.modes.throttle='SEL'
    local applied=-sign*.23
    thrust.speedApplied=function() return {left=applied,right=applied} end
    sample(io,10,0,0,90,sign*5.38,0)
    thrust:speedDriveRequest(io,10,c)
    assert(not thrust.speedControl.zeroCoast)
    sample(io,11,0,0,90,sign*3.94,0)
    thrust:speedDriveRequest(io,11,c)
    assert(thrust.speedControl.zeroCoast,'release before residual thrust consumes remaining speed')
    applied=0
    sample(io,12,0,0,90,sign*3.5,0)
    thrust:speedDriveRequest(io,12,c)
    assert(thrust.speedControl.zeroCoast,'decaying output must not rearm the same stop')
end
""",
'position_loss_fallback_is_preserved': r"""
local ap,io,c,thrust=fixture();cruising(ap,io)
local held=clone(c);held.targets.heading=90;held.targets.speed=3
thrust.routeHold={controls=held,at=10}
thrust.makeTargets=function(self,context,at,proxy)
    CAPTURED=proxy
    local targets={};for _,drive in ipairs(self.DRIVES) do targets[drive]=0 end;return targets
end
thrust.send=function() return true end
sample(io,11,3,0,90,3,0);io.vessel.positionUnavailable=true
assert(thrust:update(io,11,c));assert(CAPTURED.targets.speed==3)
sample(io,19,27,0,90,3,0);io.vessel.positionUnavailable=true
assert(thrust:update(io,19,c));assert(CAPTURED.targets.speed==0)
local proxy=step(ap,io,c,20,30,0,90,3,0)
assert(proxy.apPrimaryIdle and ap.state=='ALIGN')
""",
'remote_route_uses_same_acquisition_without_saving_draft': r"""
local ap,io,c=fixture();ap:cancel(io,c,'setup',false)
local original=clone(ap.draft)
local f={enabled=true,controls=c,ensureAutopilot=function() return ap end}
f.request=function(self,context,action,at) assert(action.type=='ap_engage');return ap:engage(context,c,at) end
local Ops=require('avionics.remote_ap')
io.propulsionHeartbeat=10
local ops=Ops.new(io,f,{epoch=function() return 1000 end,permission=function() return true end})
assert(ops:status('pair').access)
local result=ops:request(99,'pair',{action='ap_send',commandID='one',coreSession=io.session,
    pilotRevision=ops.pilotRevision,sentAt=1000,destination={name='ignored',x=500,z=0,altitude=180,cruiseSpeed=3}})
assert(result.status=='PENDING');ops:step(10)
assert(ap.active and ap.remoteOwner=='pair' and ap.route.entries[1].name=='Remote CMD')
assert(ap.draft.name==original.name and ap.draft.x==original.x and ap:checkpoint()==nil)
assert(step(ap,io,c,11,0,0,90,3,0).apPrimaryIdle)
local previousRevision=ops.pilotRevision
ops:pilotAction({type='cockpit_mode'})
ops:step(11)
assert(not ap.active and ops:status('pair').access)
local stale=ops:request(99,'pair',{action='ap_cancel',commandID='stale',coreSession=io.session,
    pilotRevision=previousRevision,sentAt=1000})
assert(stale.status=='REJECTED')
""",
'remote_status_shows_the_same_display_state': r"""
local ap,io,c=fixture()
local Ops=require('avionics.remote_ap')
local ops=Ops.new(io,{enabled=true,controls=c},{epoch=function() return 1000 end,permission=function() return true end})
io.autopilot=ap;ap.active=true
for _,case in ipairs({{'CRUISE',nil,'CRUISE'},{'DECEL',nil,'DECEL'},{'DECEL',true,'FINAL'},{'CRUISE',true,'CRUISE'}}) do
    ap.state=case[1];ap.course=case[2] and {final=true} or nil
    local status=ops:status('pair');local snap=ap:snapshot(io,c,10)
    assert(status.state==case[1] and status.displayState==case[3],tostring(status.displayState))
    assert(snap.state==case[1] and snap.displayState==case[3] and ap:displayState(io)==case[3])
end
""",
}


class AutopilotTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        # Shared read-only collection of the checkout (also used by RouteGuidanceTests
        # and PropulsionModelTests through this setUpClass); expand gives this class
        # its own dict, which it extends with the endpoint thrust module.
        cls.builder, cls.source, cls.packed = collected_checkout()
        cls.sources = cls.builder.bundling.expand(cls.packed['payload'], cls.source['assets']['runtime-loader.lua'])
        cls.sources['/endpoint-thrust.lua'] = cls.source['library']['/packages/thrust/ls/thrust.lua']
        cls.config = json.loads((ROOT / 'source/core/avionics/config.json').read_bytes())
        cls.captures = {}

    def runtime(self):
        lua = LuaRuntime(unpack_returned_tuples=True)
        lua.globals().SOURCES = table(lua, {p: d.decode() for p, d in self.sources.items() if p.endswith('.lua')})
        lua.globals().CONFIG = table(lua, self.config)
        preload_endpoint_modules(lua)
        lua.execute(AP_HARNESS)
        return lua

    def test_settings_validate_new_fields_and_keep_existing_values(self):
        lua = self.runtime()
        lua.execute("""
local settings=require('avionics.navigation_settings');local c=clone(CONFIG)
assert(c.navigation==nil,'config.json ships no navigation section; the code defaults are the shipped values')
-- A ship's saved navigation values are kept; missing ones get the defaults.
c.navigation={autopilot={lookahead_seconds=12,capture_settle_seconds=5,guidance_model=1,drift_heading_rate=1}}
assert(settings.ensure(c) and c.navigation.autopilot.lookahead_seconds==12)
assert(c.navigation.autopilot.align_settle_seconds==5 and c.navigation.autopilot.capture_settle_seconds==nil)
assert(c.navigation.autopilot.guidance_model==nil and c.navigation.autopilot.drift_heading_rate==nil)
assert(c.navigation.anchor.position_gain==.15)
c.navigation.autopilot.align_settle_seconds=0;assert(not settings.ensure(c))
""")

    def test_waypoint_playlist_starts_first_and_copies_active_route(self):
        self.runtime().execute("""
local ap,io,c=fixture(90,0)
ap.active=false;ap.playlist={{name='ONE',x=50,z=0,cruiseSpeed=3,altitude=170},{name='TWO',x=100,z=0,cruiseSpeed=5,altitude=180}}
assert(ap:engage(io,c,10,true));assert(ap.route.index==1 and ap.route.entries[1].name=='ONE')
assert(ap.cruiseSpeed==3 and c.targets.altitude==170)
ap.playlist[1].x=999;assert(ap.route.entries[1].x==50,'active copy is isolated')
""")

    def test_waypoint_arrival_advances_then_anchors_only_at_end(self):
        self.runtime().execute("""
local ap,io,c=fixture(90,0)
ap.active=false;ap.playlist={{name='ONE',x=20,z=0,cruiseSpeed=3,altitude=170},{name='TWO',x=100,z=0,cruiseSpeed=5,altitude=180}}
assert(ap:engage(io,c,10,true))
sample(io,11,20,0,90,0,0);ap:update(io,11,c)
assert(ap.active and ap.route.index==2 and ap.state=='ALIGN')
assert(not io.positionAnchor or not io.positionAnchor.active)
-- The pivot at ONE holds the Y she arrived with (170) until ALIGN settles.
assert(ap.cruiseSpeed==5 and c.targets.altitude==170)
sample(io,12,100,0,90,0,0);ap:update(io,12,c)
assert(not ap.active and ap.state=='ARRIVAL' and io.positionAnchor.active)
""")

    def test_waypoint_reorder_validation_and_persistence_failure(self):
        self.runtime().execute("""
local ap,io,c=fixture(90,0)
ap.active=false;ap.playlist={{name='ONE',x=20,z=0,cruiseSpeed=3,altitude=170},{name='TWO',x=100,z=0,cruiseSpeed=5,altitude=180}}
assert(ap:editPlaylist(io,c,{type='ap_route_move',index=2,direction=-1}))
assert(ap.playlist[1].name=='TWO')
ap.playlist[3]={name='THREE',x=200,z=0,cruiseSpeed=3,altitude=170,linked=true}
assert(ap:editPlaylist(io,c,{type='ap_route_move',index=3,to=1}))
assert(ap.playlist[1].name=='THREE' and ap.playlist[1].linked and ap.playlist[2].name=='TWO' and ap.playlist[3].name=='ONE')
assert(ap:editPlaylist(io,c,{type='ap_route_move',index=1,to=3}))
assert(ap.playlist[1].name=='TWO' and ap.playlist[2].name=='ONE' and ap.playlist[3].name=='THREE')
assert(not ap:editPlaylist(io,c,{type='ap_route_move',index=1,to=4}) and not ap:editPlaylist(io,c,{type='ap_route_move',index=1,to=1.5}))
ap.playlist[3]=nil
assert(not ap:editPlaylist(io,c,{type='ap_route_edit',index=1,key='x',value=0/0}))
ap.storage={writeJson=function()return false,'DISK FULL'end}
assert(not ap:editPlaylist(io,c,{type='ap_route_remove',index=1}))
assert(#ap.playlist==2 and ap.playlist[1].name=='TWO')
assert(not ap:validPlaylist({[2]=ap.playlist[1]}))
""")

    LIBRARY = r"""
local function fakeLibrary(entries)
    local lib={entries=entries or {},writable=true,available=true}
    function lib:refresh() return self.available end
    function lib:change(op,i,e)
        if not self.writable then return false,'DESTINATION DISK READ ONLY' end
        if self.fail then return false,self.fail end
        local copyEntries={};for k,v in ipairs(self.entries) do copyEntries[k]=v end
        if op=='save' then copyEntries[#copyEntries+1]=e elseif op=='edit' then copyEntries[i]=e
        elseif op=='rename' then local r={};for k,v in pairs(copyEntries[i]) do r[k]=v end;r.name=e.name;copyEntries[i]=r
        elseif op=='delete' then table.remove(copyEntries,i) end
        local names={}
        for _,x in ipairs(copyEntries) do
            if names[x.name:lower()] then return false,'DESTINATION NAME ALREADY EXISTS' end;names[x.name:lower()]=true
        end
        self.entries=copyEntries;return true
    end
    return lib
end
local ap,io,c=fixture(90,0)
ap.active=false;ap.draft.altitude=200;ap.draft.cruiseSpeed=4
"""

    def test_new_waypoint_saves_a_linked_destination_at_her_position(self):
        self.runtime().execute(self.LIBRARY + """
ap.library=fakeLibrary({{name='ONE',x=20,z=0},{name='WP 3',x=1,z=1}})
ap.playlist={{name='ONE',x=20,z=0,cruiseSpeed=3,altitude=170},{name='TWO',x=100,z=0,cruiseSpeed=5,altitude=180}}
sample(io,10,123.5,-456.25,90,0,0)
assert(ap:editPlaylist(io,c,{type='ap_route_new'},10))
local wp=ap.playlist[3]
-- WP 3 is taken in the saved destinations, so the new one is WP 4.
assert(#ap.playlist==3 and wp.name=='WP 4' and wp.linked==true and wp.x==123.5 and wp.z==-456.25 and wp.altitude==200 and wp.cruiseSpeed==4)
local saved=ap.library.entries[3]
assert(saved.name=='WP 4' and saved.x==123.5 and saved.z==-456.25 and saved.altitude==200 and saved.cruiseSpeed==4 and saved.linked==nil)
-- No fresh position: nothing is added anywhere.
assert(not ap:editPlaylist(io,c,{type='ap_route_new'},30) and #ap.playlist==3 and #ap.library.entries==3)
-- Route storage fails after the destination is saved: the destination is removed again.
ap.storage={writeJson=function() return false,'DISK FULL' end}
sample(io,40,1,2,90,0,0)
local ok,why=ap:editPlaylist(io,c,{type='ap_route_new'},40)
assert(not ok and why:find('ROUTE NOT SAVED') and #ap.playlist==3 and #ap.library.entries==3,why)
ap.storage=nil
-- A full route refuses.
local full={};for i=1,64 do full[i]={name='P'..i,x=i,z=0,cruiseSpeed=3,altitude=170} end
ap.playlist=full;sample(io,50,1,2,90,0,0)
assert(not ap:editPlaylist(io,c,{type='ap_route_new'},50) and #ap.playlist==64)
""")

    def test_new_waypoint_without_a_writable_disk_needs_route_only_confirmation(self):
        self.runtime().execute(self.LIBRARY + """
ap.library=fakeLibrary({});ap.library.writable=false;ap.library.reason='DESTINATION DISK READ ONLY'
ap.playlist={{name='ONE',x=20,z=0,cruiseSpeed=3,altitude=170}}
sample(io,10,5,6,90,0,0)
local ok,why=ap:editPlaylist(io,c,{type='ap_route_new'},10)
assert(not ok and why:find('CONFIRM TO ADD TO ROUTE ONLY') and #ap.playlist==1,why)
assert(ap:editPlaylist(io,c,{type='ap_route_new',routeOnly=true},10))
assert(#ap.playlist==2 and ap.playlist[2].name=='WP 2' and ap.playlist[2].linked==nil and #ap.library.entries==0)
""")

    def test_linked_waypoints_and_saved_destinations_edit_together(self):
        self.runtime().execute(self.LIBRARY + """
ap.library=fakeLibrary({{name='ONE',x=20,z=0,altitude=170,cruiseSpeed=3},{name='TWO',x=100,z=0}})
ap.playlist={}
assert(ap:editPlaylist(io,c,{type='ap_route_add',destinationIndex=1}))
assert(ap:editPlaylist(io,c,{type='ap_route_add',destinationIndex=2}))
assert(ap:editPlaylist(io,c,{type='ap_route_add',destinationIndex=1}))
assert(ap.playlist[1].linked and ap.playlist[2].linked and ap.playlist[3].linked,'added from saved destinations: linked')
ap.playlist[4]={name='ONE',x=9,z=9,cruiseSpeed=3,altitude=170}  -- same name, route only
assert(ap:savePlaylist(ap.playlist))
-- Waypoint edit updates its saved destination and the other waypoint linked to it.
assert(ap:editPlaylist(io,c,{type='ap_route_edit',index=1,key='x',value=25}))
assert(ap.library.entries[1].x==25 and ap.playlist[3].x==25 and ap.playlist[4].x==9)
assert(ap:editPlaylist(io,c,{type='ap_route_edit',index=3,key='name',value='HARBOUR'}))
assert(ap.library.entries[1].name=='HARBOUR' and ap.playlist[1].name=='HARBOUR' and ap.playlist[4].name=='ONE')
-- Renaming onto another saved destination's name is refused and changes nothing.
local ok,why=ap:editPlaylist(io,c,{type='ap_route_edit',index=1,key='name',value='two'})
assert(not ok and why=='DESTINATION NAME ALREADY EXISTS' and ap.playlist[1].name=='HARBOUR',why)
assert(not ap:editPlaylist(io,c,{type='ap_route_edit',index=1,key='name',value=''}),'linked waypoints keep a name')
-- Without a writable disk a linked edit is refused.
ap.library.writable=false
assert(not ap:editPlaylist(io,c,{type='ap_route_edit',index=1,key='x',value=30}) and ap.playlist[1].x==25)
ap.library.writable=true
-- Saved destination edits and renames reach the linked waypoints (as flight.lua applies them).
assert(ap:syncLinked('TWO',{name='TWO',x=150,z=5,altitude=190,cruiseSpeed=6}))
assert(ap.playlist[2].x==150 and ap.playlist[2].z==5 and ap.playlist[2].altitude==190)
assert(ap:syncLinked('TWO',{name='PIER',x=150,z=5}))
assert(ap.playlist[2].name=='PIER' and ap.playlist[2].altitude==190,'missing saved fields keep the waypoint values')
-- Deleting the saved destination keeps the waypoint in the route, unlinked.
assert(ap:syncLinked('PIER',nil))
assert(ap.playlist[2].name=='PIER' and ap.playlist[2].linked==nil)
-- A linked waypoint whose destination is gone from the disk becomes route only on its next edit.
ap.library.entries={}
assert(ap:editPlaylist(io,c,{type='ap_route_edit',index=1,key='x',value=40}))
assert(ap.playlist[1].x==40 and ap.playlist[1].linked==nil)
""")

    def test_waypoint_checkpoint_restores_current_index(self):
        self.runtime().execute("""
local ap,io,c=fixture(90,0)
ap.active=false;ap.playlist={{name='ONE',x=20,z=0,cruiseSpeed=3,altitude=170},{name='TWO',x=100,z=0,cruiseSpeed=5,altitude=180}}
assert(ap:engage(io,c,10,true));sample(io,11,20,0,90,0,0);ap:update(io,11,c)
local state=ap:checkpoint();local restored=require('avionics.autopilot').new(io.config)
assert(restored:restore(state) and restored.route.index==2 and restored.route.entries[2].name=='TWO')
state.route.index=0;assert(not restored:restore(state))
""")

    def test_bundled_navigator_pages_and_transport(self):
        from tests.test_displays import NavigatorGraphicsTests
        case=NavigatorGraphicsTests()
        case.setUpClass()
        case.test_current_and_next_waypoint_and_chevrons()

    def test_current_decorator_keeps_selectors_and_reports_effective_modes(self):
        from tests.test_state import fixture_source
        lua = self.runtime()
        lua.execute(fixture_source()+r'''
for _,h in ipairs({'MANUAL','SEL'}) do
 for _,t in ipairs({'MANUAL','SEL','DIRECT'}) do
  local io,f,p,clock=setup()
  f.controls.modes.heading=h;f.controls.modes.throttle=t
  f.systems.run={phase='READY',target=160};f.systemsSnapshot={phase='READY',active=true}
  local ap=f:ensureAutopilot(io)
  ap.active=true;ap.state='ALIGN';ap.primaryIdle=true;ap.speedTarget=0;ap.headingTarget=90
  local function snapshot()
   local s={targets={},nodes={},updatedAt=10};f:decorate(s,io,10)
   assert(s.modes.heading==h and s.modes.throttle==t)
   assert(f.controls.modes.heading==h and f.controls.modes.throttle==t)
   return s
  end
  local s=snapshot();assert(s.effectiveModes.heading=='SEL' and s.effectiveModes.throttle=='DIRECT')
  ap.state='CRUISE';ap.primaryIdle=false;ap.speedTarget=3
  s=snapshot();assert(s.effectiveModes.heading=='SEL' and s.effectiveModes.throttle=='SEL')
  ap.active=false;io.positionAnchor=require('avionics.anchor').new(io.config)
  io.positionAnchor.active=true;io.positionAnchor.point={x=0,z=0};io.positionAnchor.uuid=io.vessel.uuid
  s=snapshot();assert(s.effectiveModes.throttle=='DIRECT' and s.effectiveModes.heading==h)
  io.positionAnchor=nil;s=snapshot();assert(s.effectiveModes.heading==h and s.effectiveModes.throttle==t)
 end
end
''')

    def test_selected_strafe_ignores_settled_heading_torque_but_waits_for_turns(self):
        for bundled in (False,True):
            with self.subTest(bundled=bundled):
                lua=self.runtime()
                if bundled:
                    modules={p:d for p,d in self.sources.items() if p.startswith('/avionics/') and p.endswith('.lua')}
                    data=self.builder.bundling.pack({**modules,
                        '/avionics/main.lua':b"return require('avionics.lateral')"},
                        self.source['assets']['runtime-loader.lua'],role='lateral-test',entry='/avionics/main.lua')
                    lua.execute('fs={exists=function()return false end}')
                    lua.globals().Lateral=lua.execute(data.decode())
                else:lua.execute("Lateral=require('avionics.lateral')")
                lua.execute(r"""
local ap,io,c,t=fixture(90,0);io.autopilot=nil
c.modes.heading='SEL';c.targets.heading=90.2
local lateral=Lateral.new(io.config);c.lateral=lateral
assert(lateral:select('SEL',io,10))
lateral:input({left_lift=0,right_lift=0},10,.1)
lateral:input({left_lift=0,right_lift=15},10.1,.1)
for i=1,100 do
 local at=10+i*.1;sample(io,at,0,0,90,0,0)
 local torque=i%2==0 and .019 or .7
 t.headingDriveDemand=function()return torque end
 local targets,why=t:makeTargets(io,at,c);assert(targets,why)
 assert(lateral.state=='MOVING' and (i==1 or lateral.output>0),lateral.state)
 local side=0;for name,value in pairs(targets)do if name:find('lateral-',1,true)then side=side+value end end
 assert(i==1 or side>0)
end
sample(io,20.1,0,0,91,0,0);assert(lateral:evaluate(io,20.1,c,0)==0 and lateral.state=='TURNING')
sample(io,21.2,0,0,91,0,0);assert(lateral:evaluate(io,21.2,c,.7)>0 and lateral.state=='MOVING')
c.targets.heading=100;sample(io,21.3,0,0,91,0,0)
assert(lateral:evaluate(io,21.3,c,0)==0 and lateral.state=='TURNING')
c.targets.heading=91;c.yaw=.1;sample(io,23,0,0,91,0,0)
assert(lateral:evaluate(io,23,c,0)==0 and lateral.state=='TURNING')
""")

    def test_manual_strafe_refreshes_measurements_without_gating_pilot_output(self):
        lua=self.runtime()
        lua.execute(r"""
local Lateral=require('avionics.lateral')
local ap,io,c=fixture(90,0);io.autopilot=nil
local lateral=Lateral.new(io.config);lateral.manual=-1
sample(io,10,12,24,90,0,2)
assert(lateral:evaluate(io,10,c,0)==-1)
assert(math.abs(lateral:snapshot().sidewaysSpeed-2)<1e-9)
assert(lateral.positionTrace.x==12 and lateral.positionTrace.z==24)
sample(io,10.5,12,25,90,0,-.5)
assert(lateral:evaluate(io,10.5,c,0)==-1)
assert(math.abs(lateral.speed+.5)<1e-9 and lateral.positionTrace.z==25)
assert(lateral:evaluate(io,100,c,0)==-1)
assert(lateral.speed==nil and lateral.positionTrace==nil and lateral.reason)
""")

    def test_manual_and_selected_strafe_reserve_yaw_capacity(self):
        lua=self.runtime()
        lua.execute(r"""
local Lateral=require('avionics.lateral')
for _,mode in ipairs({'MANUAL','SEL'}) do
 for _,side in ipairs({-1,1}) do
  for _,yaw in ipairs({-.25,.25}) do
   local ap,io,c,t=fixture(90,0);io.autopilot=nil
   c.modes.heading='SEL'
   c.lateral=Lateral.new(io.config);c.lateral.mode=mode
   c.lateral.evaluate=function()return side end
   t.headingDriveDemand=function()return yaw end
   local targets,why=t:makeTargets(io,10,c);assert(targets,why)
   assert(math.abs(t.request.sideDemand)<=1-math.abs(t.request.yawDemand)+1e-9)
   assert(t.saturated==false,'yaw reservation prevents clipping')
   local feed=side<0 and .04 or 0
   assert(math.abs(t.request.yawFeedbackDemand-yaw)<1e-9)
   assert(math.abs(t.request.strafeYawFeedForward-feed)<1e-9)
   assert(math.abs(t.request.yawDemand-yaw-feed)<1e-9)
  end
 end
end
""")

    def test_manual_release_braking_hysteresis_override_and_observation_loss(self):
        lua=self.runtime()
        lua.execute(r"""
local Lateral=require('avionics.lateral')
for _,direction in ipairs({-1,1}) do
 local ap,io,c=fixture(90,0);io.autopilot=nil
 local lateral=Lateral.new(io.config);lateral.manual=direction
 sample(io,10,0,0,90,0,direction*1.4)
 assert(lateral:evaluate(io,10,c,0)==direction)
 lateral.manual=0
 assert(math.abs(lateral:evaluate(io,10,c,0)+direction*1)<1e-9)
 assert(lateral.state=='BRAKING')
 sample(io,10.5,0,0,90,0,direction*.2)
 assert(math.abs(lateral:evaluate(io,10.5,c,0)+direction*.16)<1e-9)
 lateral.manual=-direction
 assert(lateral:evaluate(io,10.5,c,0)==-direction and not lateral.releaseBraking)
 lateral.manual=0
 sample(io,11,0,0,90,0,direction*.2)
 assert(lateral:evaluate(io,11,c,0)==0,'release below start threshold coasts')
 lateral.manual=direction;lateral:evaluate(io,11,c,0);lateral.manual=0
 sample(io,11.5,0,0,90,0,direction*1)
 assert(lateral:evaluate(io,11.5,c,0)*direction<0)
 sample(io,12,0,0,90,0,direction*.09)
 assert(lateral:evaluate(io,12,c,0)==0 and not lateral.releaseBraking)
 lateral.manual=direction;lateral:evaluate(io,12,c,0);lateral.manual=0
 assert(lateral:evaluate(io,100,c,0)==0,'stale telemetry clears automatic braking')
end
""")

    def test_selected_strafe_cruise_settings_and_sustained_speed_correction(self):
        """Older configs gain motion defaults; cruise and continued drive work in both directions."""
        self.runtime().execute(r'''
local Lateral=require('avionics.lateral')
for _,direction in ipairs({-1,1}) do
 local ap,io,c=fixture(90,0);io.autopilot=nil
 io.config.cockpit.lateral_selected_speed=nil
 io.config.cockpit.lateral_deceleration=nil
 io.config.cockpit.lateral_response_seconds=nil
 local lateral=Lateral.new(io.config);c.lateral=lateral
 assert(io.config.cockpit.lateral_selected_speed==1)
 assert(lateral:select('SEL',io,10));lateral.pending=true;lateral.offset=direction*100
 lateral.integral=direction*.15;lateral.output=direction*.37
 for i=0,40 do
  sample(io,10+i*.5,0,0,90,0,direction*.350879289803)
  lateral:evaluate(io,10+i*.5,c,0)
 end
 local s=lateral:snapshot()
 assert(math.abs(s.targetSpeed-direction)<1e-9,'long-distance speed target')
 assert(s.speedIntegral*direction>.15 and math.abs(s.speedIntegral)<=.75)
 assert(s.output*direction>.6 and math.abs(s.output)<=1,'steady correction grows beyond the old plateau')
 io.config.cockpit.lateral_selected_speed=.5
 sample(io,31,0,0,90,0,0);lateral:evaluate(io,31,c,0)
 assert(math.abs(lateral.targetSpeed)==.5,'configured speed ceiling applies live')
 lateral:cancel();assert(lateral:snapshot().targetSpeed==nil)
end
''')

    def test_selected_strafe_long_trips_on_sluggish_and_breakaway_plants(self):
        """Reach both 100-block offsets with prop rundown, velocity steps and extra observation delay."""
        lua=self.runtime()
        reports=lua.execute(r'''
local Lateral=require('avionics.lateral')
local reports={}
for _,model in ipairs({'linear','breakaway'}) do
 for _,lag in ipairs({0,2}) do
  for _,direction in ipairs({-1,1}) do
   local ap,io,c=fixture(90,0);io.autopilot=nil
   local lateral=Lateral.new(io.config);c.lateral=lateral
   sample(io,10,0,0,90,0,0);assert(lateral:select('SEL',io,10))
   lateral.pending=true;lateral.offset=direction*100
   local z,v,applied,t,peak,overshoot=0,0,0,10,0,0
   local history,index={},1
   for i=1,900 do
    sample(io,t,0,z,90,0,math.floor(v/.0879+.5)*.0879)
    local request=lateral:evaluate(io,t,c,0)
    assert(request==request and math.abs(request)<=1)
    history[#history+1]={at=t,output=request}
    while history[index+1] and history[index+1].at<=t-lag do index=index+1 end
    local u=history[index].at<=t-lag and history[index].output or 0
    for _=1,20 do
     local h=.025
     if applied~=0 and (u*applied<0 or u==0) then
      applied=applied>0 and math.max(0,applied-.07*h) or math.min(0,applied+.07*h)
     elseif math.abs(u)>math.abs(applied) then
      applied=u>0 and math.min(u,applied+.1*h) or math.max(u,applied-.1*h)
     else
      applied=u>0 and math.max(u,applied-.07*h) or math.min(u,applied+.07*h)
     end
     if model=='linear' then v=v+(.234*applied-v/12)*h
     else
      local goal=1.4*math.max(0,(math.abs(applied)-.2)/.6)*(applied>0 and 1 or -1)
      v=goal+(v-goal)*math.exp(-h/.7)
     end
     z=z+v*h;peak=math.max(peak,math.abs(v))
     overshoot=math.max(overshoot,direction*z-100)
    end
    t=t+.5
    if not lateral.pending then break end
   end
   assert(not lateral.pending,'long trip settles: '..model..' lag '..lag..' Y '..z)
   assert(t-10<240,'bounded long-trip time: '..(t-10))
   assert(peak>.85 and peak<1.3,'approaches the 1 b/s trial cruise: '..peak)
   assert(math.abs(z-direction*100)<=.25,'fine endpoint: '..z)
   assert(overshoot<1,'bounded approach overshoot: '..overshoot)
   reports[#reports+1]={model=model,delay=lag,direction=direction,seconds=t-10,peak=peak,error=z-direction*100}
  end
 end
end
return reports
''')
        output=project.ROOT/'output/tests/selected-strafe-profile.json'
        output.parent.mkdir(parents=True,exist_ok=True)
        output.write_text(json.dumps(python_value(reports),indent=2)+'\n',encoding='utf-8')

    def test_selected_strafe_starting_bias_is_symmetric_and_fades_at_speed(self):
        lua=self.runtime()
        lua.execute("Lateral=require('avionics.lateral')")
        lua.execute(r"""
local function selected(direction,speed)
 local ap,io,c=fixture(90,0);io.autopilot=nil
 io.config.cockpit.lateral_selected_speed=.5
 local lateral=Lateral.new(io.config);c.lateral=lateral
 assert(lateral:select('SEL',io,10))
 lateral.pending=true;lateral.offset=direction*10
 sample(io,10,0,0,90,0,direction*speed);lateral:evaluate(io,10,c,0)
 lateral.output=direction*(speed==0 and .75 or .1)
 sample(io,10.5,0,0,90,0,direction*speed)
 return lateral:evaluate(io,10.5,c,0)
end
-- A half-second sample adds 2% integral to the 75% starting baseline.
assert(math.abs(selected(1,0)-.77)<1e-9)
assert(math.abs(selected(-1,0)+.77)<1e-9)
assert(math.abs(selected(1,.4)-.154)<1e-9,'bias fades as requested speed approaches')
assert(math.abs(selected(-1,.4)+.154)<1e-9)
assert(selected(1,.5)==0 and selected(-1,.5)==0,'starting bias disappears at requested speed')
""")

    def test_selected_strafe_starting_bias_scales_with_remaining_distance(self):
        lua=self.runtime()
        lua.execute("Lateral=require('avionics.lateral')")
        lua.execute(r"""
local function fromRest(offset,start)
 local ap,io,c=fixture(90,0);io.autopilot=nil
 io.config.cockpit.lateral_selected_speed=.5
 local lateral=Lateral.new(io.config);c.lateral=lateral
 assert(lateral:select('SEL',io,10))
 lateral.pending=true;lateral.offset=offset
 sample(io,10,0,0,90,0,0);lateral:evaluate(io,10,c,0)
 -- Start beside the expected output so the 0.25-per-sample slew does not bind.
 lateral.output=(offset>0 and 1 or -1)*start
 sample(io,10.5,0,0,90,0,0)
 return lateral:evaluate(io,10.5,c,0)
end
-- 1.5 blocks from rest: desired 0.375 b/s, proportional 0.15, integral 0.015
-- and a quarter of the 0.55*0.75 bias, 0.103125.
assert(math.abs(fromRest(1.5,.1)-.268125)<1e-9,tostring(fromRest(1.5,.1)))
assert(math.abs(fromRest(-1.5,.1)+.268125)<1e-9)
-- Six blocks and beyond keep the full bias: 0.2 + 0.02 + 0.55.
assert(math.abs(fromRest(6,.75)-.77)<1e-9 and math.abs(fromRest(40,.75)-.77)<1e-9)
""")

    def test_selected_strafe_settles_a_drift_through_the_target(self):
        lua=self.runtime()
        lua.execute("Lateral=require('avionics.lateral')")
        lua.execute(r"""
-- Plant fitted to the 2026-11-30 tuning recording: props rise 0.10 and fall
-- 0.07 of full output per second and pass through zero before reversing;
-- 0.234 b/s^2 per unit output, 12 s drag, speed read in 0.0879 b/s steps.
-- She starts on the target drifting away at 0.35 b/s, as recorded at 160 s.
local ap,io,c=fixture(90,0);io.autopilot=nil
local lateral=Lateral.new(io.config);c.lateral=lateral
sample(io,10,0,0,90,0,0);assert(lateral:select('SEL',io,10))
lateral.pending=true;lateral.offset=0
local z,v,applied,t,worst=0,.35,0,10,0
for i=1,300 do
 sample(io,t,0,z,90,0,math.floor(v/.0879+.5)*.0879)
 local u=lateral:evaluate(io,t,c,0)
 for _=1,20 do
  local step=.025
  if applied~=0 and (u*applied<0 or u==0) then
   applied=applied>0 and math.max(0,applied-.07*step) or math.min(0,applied+.07*step)
  elseif math.abs(u)>math.abs(applied) then
   applied=u>0 and math.min(u,applied+.1*step) or math.max(u,applied-.1*step)
  else
   applied=u>0 and math.max(u,applied-.07*step) or math.min(u,applied+.07*step)
  end
  v=v+(.234*applied-v/12)*step;z=z+v*step
 end
 t=t+.5;worst=math.max(worst,math.abs(z))
 if not lateral.pending and t>20 then break end
end
assert(not lateral.pending,'selected strafe settles: '..tostring(z))
assert(t<60,'settled within 50 s: '..tostring(t))
assert(worst<1.5,'drift stays bounded: '..tostring(worst))
assert(math.abs(z)<=.25,'settles on the target: '..tostring(z))
""")

    def test_strafe_noise_and_release_braking_status(self):
        lua=self.runtime()
        lua.execute(r"""
local Lateral=require('avionics.lateral')
local ap,io,c=fixture(90,0);io.autopilot=nil
local lateral=Lateral.new(io.config)
assert(lateral:select('SEL',io,10))
lateral.pending=true;lateral.offset=-10
sample(io,10.5,0,0,90,0,7.5e-8)
lateral:evaluate(io,10.5,c,0)
assert(lateral.state=='MOVING' and lateral.speed==0)
lateral:cancel();lateral.manual=-1
sample(io,11,0,0,90,0,-1.4)
lateral:evaluate(io,11,c,0)
lateral:input({left_lift=0,right_lift=0},11.1,.1)
assert(lateral:evaluate(io,11.1,c,0)==1 and lateral.state=='BRAKING')
lateral:input({left_lift=0,right_lift=0},11.2,.1)
assert(lateral.state=='BRAKING' and lateral:snapshot().active)
""")

    def test_strafe_selector_accelerates_like_altitude_and_resets(self):
        lua=self.runtime()
        lua.execute(r"""
local Lateral=require('avionics.lateral')
local ap,io,c=fixture(90,0);io.autopilot=nil
io.config.cockpit.altitude_rate_slow=1
io.config.cockpit.altitude_rate_medium=5
io.config.cockpit.altitude_rate_fast=10
io.config.cockpit.altitude_medium_after_seconds=2
io.config.cockpit.altitude_fast_after_seconds=5
local left={left_lift=15,right_lift=0}
local right={left_lift=0,right_lift=15}
local neutral={left_lift=0,right_lift=0}
for _,direction in ipairs({-1,1}) do
 local lateral=Lateral.new(io.config);assert(lateral:select('SEL',io,10))
 local raw=direction==1 and right or left
 lateral:input(raw,10,.1)
 assert(lateral.offset==direction*.5,'precise tap')
 for i=1,60 do lateral:input(raw,10+i*.1,.1) end
 assert(math.abs(lateral.offset-direction*27)<1e-8,'integrated three-stage hold')
 lateral:input(neutral,16.1,.1);local before=lateral.offset
 lateral:input(raw,16.2,.1)
 assert(math.abs(lateral.offset-before-direction*.5)<1e-8,'release resets ramp')
 before=lateral.offset
 lateral:input(direction==1 and left or right,16.3,.1)
 assert(math.abs(lateral.offset-before+direction*.5)<1e-8,'reversal resets ramp')
 lateral.offset=direction*99.9;lateral.hold={direction=direction,start=0}
 lateral:input(raw,20,.25)
 assert(lateral.offset==direction*100,'bounded target')
end
""")

    def test_strafe_braking_is_withheld_below_the_minimum_speed(self):
        lua=self.runtime()
        lua.execute("Lateral=require('avionics.lateral')")
        lua.execute(r"""
local function braker(vz,minimum)
 local ap,io,c=fixture(90,0);io.autopilot=nil
 if minimum then io.config.cockpit.lateral_brake_minimum_speed=minimum end
 local lateral=Lateral.new(io.config);c.lateral=lateral
 lateral.mode='MANUAL';lateral.braking=true;lateral.waitNeutral=false
 sample(io,10,0,0,90,0,vz);lateral:evaluate(io,10,c,0)
 sample(io,10.2,0,0,90,0,vz)
 return lateral:evaluate(io,10.2,c,0)
end
-- Below the default 2 b/s there is no active braking; at and above it there is.
assert(braker(1.5)==0,'no brake thrust below the minimum speed')
assert(braker(-1.5)==0,'no brake thrust below the minimum speed in the other direction')
assert(braker(3)<0,'brake thrust opposes positive motion above the minimum')
assert(braker(-3)>0,'brake thrust opposes negative motion above the minimum')
assert(braker(2)<0,'the minimum speed itself brakes')
-- A zero minimum restores braking at every speed; a larger one extends the coast.
assert(braker(1.5,0)<0)
assert(braker(3,4)==0)
""")

    def test_selected_strafe_brakes_inside_its_stopping_budget_and_returns_after_overshoot(self):
        lua=self.runtime()
        lua.execute("Lateral=require('avionics.lateral')")
        lua.execute(r"""
local function selected(z,vz,target)
 local ap,io,c=fixture(90,0);io.autopilot=nil
 local lateral=Lateral.new(io.config);c.lateral=lateral
 lateral.mode='SEL';lateral.pending=true;lateral.offset=target or 3;lateral.track={x=0,z=0,travelled=0};lateral.waitNeutral=false
 sample(io,10,0,z,90,0,vz);lateral:evaluate(io,10,c,0)
 sample(io,10.2,0,z,90,0,vz)
 return lateral:evaluate(io,10.2,c,0)
end
-- A close selected approach needs braking below the general 2 b/s coast threshold.
assert(selected(0,1.5)<0,'selected positioning brakes inside its stopping budget')
assert(selected(0,1.5,30)==0,'a distant target retains low-speed coasting when there is room')
-- Past the target by more than the settle tolerance: the return thrust still acts.
assert(selected(3.6,1.5)<0,'a selected strafe returns from an overshoot')
-- Fast approach still brakes.
assert(selected(0,3)<0,'approach braking works above the minimum speed')
""")

    def test_selected_strafe_ignores_forward_travel_across_a_heading_change(self):
        lua=self.runtime()
        lua.execute("Lateral=require('avionics.lateral')")
        lua.execute(r"""
local ap,io,c=fixture(0,0);io.autopilot=nil
c.modes.heading='SEL';c.targets.heading=0
local lateral=Lateral.new(io.config);c.lateral=lateral
sample(io,10,0,0,0,0,-8);assert(lateral:select('SEL',io,10))
lateral.offset=5;lateral.pending=true
-- Fly 200 blocks forward (north, -Z) at the selected heading.
for i=1,25 do sample(io,10+i,0,-8*i,0,0,-8);lateral:evaluate(io,10+i,c,0) end
assert(math.abs(lateral.track.travelled)<1e-9,'forward flight adds no sideways travel')
-- Turn to 090 and keep flying forward (east, +X).
c.targets.heading=90
for i=1,10 do sample(io,40+i,8*i,-200,90,8,0);lateral:evaluate(io,40+i,c,0) end
assert(math.abs(lateral.remaining-5)<1e-9,'the earlier forward distance stays out of the sideways error: '..tostring(lateral.remaining))
-- A sideways step on the new heading (south, +Z) is counted.
sample(io,52,80,-197,90,0,0);lateral:evaluate(io,52,c,0)
assert(math.abs(lateral.track.travelled-3)<1e-9,tostring(lateral.track.travelled))
""")

    def test_finished_selected_strafe_keeps_no_offset(self):
        lua=self.runtime()
        lua.execute("Lateral=require('avionics.lateral')")
        lua.execute(r"""
local ap,io,c=fixture(0,0);io.autopilot=nil
c.modes.heading='SEL';c.targets.heading=0
local lateral=Lateral.new(io.config);c.lateral=lateral
sample(io,10,0,0,0,0,0);assert(lateral:select('SEL',io,10))
lateral.offset=3;lateral.pending=true
-- She arrives 3 blocks to starboard (+X at heading 000) and stays there.
for i=1,4 do sample(io,10+i*.5,3,0,0,0,0);lateral:evaluate(io,10+i*.5,c,0) end
assert(not lateral.pending and lateral.state=='IDLE')
assert(lateral.offset==0 and lateral.remaining==0 and lateral.track.travelled==0,'nothing of the finished strafe is kept')
assert(lateral:snapshot().active==false)
-- Drift while idle is not carried into the next command.
sample(io,13,4,0,0,0,0);lateral:evaluate(io,13,c,0)
assert(lateral.track.travelled==0)
lateral.offset=lateral.offset+.5;lateral.pending=true
sample(io,13.2,4,0,0,0,0);lateral:evaluate(io,13.2,c,0)
assert(math.abs(lateral.remaining-.5)<1e-9,'the next press is measured from where she is: '..tostring(lateral.remaining))
""")

    def test_recording_appends_guidance_columns(self):
        lua = self.runtime()
        lua.execute("""
local ap,io,c=fixture();local Debug=require('avionics.debug_recorder')
local recorder=Debug.new({clock=function() return 123 end});recorder.enabled=true;recorder.sequence=0
local function guidance(row)
 return (row:gsub(string.rep(',[^,\\n]*',16+10+3)..'\\n$', '\\n'))
end
local function baseRow(row)
 return row:gsub(string.rep(',[^,\\n]*',47+16+10+3)..'\\n$', '\\n')
end
ap.routeHeading=90;ap.crossDemand=.125;ap.primaryIdle=true
recorder:capture({},io,10,{})
assert(#recorder.queue==1)
assert(baseRow(recorder.queue[1]):match(',90,0%.125,1'..string.rep(',',54)..'\\n$'))
local snapshot={modes={throttle='MANUAL'},effectiveModes={throttle='MANUAL'},
 inputs={valid=true,raw={prop_forward=0,prop_reverse=0}},cockpitControl={propulsionRequestPercent=0},
 thrust={request={manualDriveOutput={left=.2,right=.2}},manualAcceleration={
  targetAcceleration=0,measuredAcceleration=-.25,holdingSpeed=5,state='HOLDING',turnYawRate=.125}}}
recorder:capture(snapshot,io,10.5,{})
assert(baseRow(recorder.queue[2]):match(',MANUAL,MANUAL,0,0,0,0,%-0%.25,5,HOLDING,,,0%.125'..string.rep(',',42)..'\\n$'))
snapshot.inputs.valid=false
snapshot.effectiveModes.throttle='SEL'
snapshot.thrust.request={throttleReason='PRIMARY ENGINES IDLE'}
recorder:capture(snapshot,io,11,{})
assert(baseRow(recorder.queue[3]):match(',MANUAL,SEL,,,0'..string.rep(',',6)..'PRIMARY ENGINES IDLE'..string.rep(',',43)..'\\n$'))
snapshot.inputs={valid=true,raw={left_lift=0,right_lift=15}}
snapshot.modes.lateral='SEL'
snapshot.lateralControl={state='MOVING',offset=2,remaining=-.25,sidewaysSpeed=.125,referenceHeading=57,
 targetSpeed=.8,speedIntegral=.2,output=.6,stoppingDistance=4.2}
snapshot.thrust.request={sideDemand=-.5,yawFeedbackDemand=.06,strafeYawFeedForward=.02}
local flight={controls={lateral={positionTrace={rawX=10,rawZ=20,x=11,z=19,
 sampleAt=11,projectedAt=11.5,velocityAt=10.9,evaluatedAt=11.5,credited=-.25,travelled=2.25,turning=false}}}}
recorder:capture(snapshot,io,11.5,flight)
assert(baseRow(recorder.queue[4]):match(',SEL,MOVING,2,%-0%.25,0%.125,57,%-0%.5,0%.8,0%.2,0%.6,4%.2,0,15,0%.06,0%.02,,,,,,,,,,,,,,,,,10,20,11,19,11,11%.5,10%.9,11%.5,%-0%.25,2%.25,0\\n$'))
io.thrust.speedControl={brakeReleaseLossBps=4,coastThresholdBps=5,zeroCoast=true}
io.thrust.primaryRundown={epoch=10000,magnitude=.3,rate=.08,direction=-1}
io.thrust.controllers={['thrust-ls']={boot='boot-left',status={primaryRundownVersion=2,
 primaryRundownReason='ACTIVE',primaryRundownAt=11000,primaryRundownProfileEpoch=10000,
 primaryRundownTarget=.22,primaryRundownEnvelope=.22,readbackAgeSeconds=.1,
 primaryRundownEvaluationSeq=7,lastReceivedSeq=9}}}
recorder:capture(snapshot,io,12,flight)
assert(guidance(recorder.queue[5]):match(',4,5,1,10000,0%.3,0%.08,%-1,2,ACTIVE,11000,10000,0%.22,0%.22,0%.1,boot%-left'..string.rep(',',8)..',7,9,,'..string.rep(',',20)..'\\n$'))
io.thrust.controllers['thrust-ls'].status.primaryRundownWrite={attempts=2,completed=1,failed=1,
 result='SETTER_COMPLETED',at=12000,seq=8,level=60,profileEpoch=10000,confirmedAt=12100,confirmedLevel=60}
recorder:capture(snapshot,io,12.5,flight)
assert(guidance(recorder.queue[6]):match(',2,1,1,SETTER_COMPLETED,12000,8,60,10000,12100,60'..string.rep(',',10)..'\\n$'))
""")

    def test_anchor_clears_manual_acceleration_and_retained_speed(self):
        self.runtime().execute(r"""
local _,io,c,thrust=fixture()
io.autopilot=nil
local anchor=require('avionics.anchor').new(io.config)
io.positionAnchor=anchor
c.modes.throttle='MANUAL'
c.request=.75
thrust.accelerationLoop.zeroAccelerationSpeed=8
thrust.accelerationLoop.integral.left=.4
thrust.manualAcceleration.targetAcceleration=.12
assert(not anchor:engage(io,10,{x=1},c))
assert(c.request==.75 and thrust.accelerationLoop.zeroAccelerationSpeed==8)
assert(anchor:engage(io,10,nil,c))
assert(c.request==0 and thrust.manualAcceleration.targetAcceleration==0)
assert(thrust.accelerationLoop.integral.left==0 and not thrust.accelerationLoop.zeroAccelerationSpeed)
local saved=anchor:checkpoint()
anchor:cancel(c,'RELEASED')
assert(c.requireNeutral and c.modes.throttle=='MANUAL')
for _,at in ipairs({11,11.2,11.4}) do
    sample(io,at,0,0,90,3,0)
    thrust:manualAccelerationDriveRequest(io,at,c)
end
assert(thrust.manualAcceleration.targetAcceleration==0 and thrust.manualAcceleration.holdingSpeed==0,
       'neutral must not recapture drift velocity after anchor release')
c.request=-.6
thrust.manualAcceleration.targetAcceleration=-.1
assert(anchor:restore(saved,c,thrust))
assert(c.request==0 and thrust.manualAcceleration.targetAcceleration==0)
""")

    def test_manual_neutral_turn_pause_uses_measured_yaw(self):
        self.runtime().execute(r"""
local _,io,controls,thrust=fixture()
controls.modes.throttle='MANUAL'
controls.yaw=.085
local function tick(at,heading,speed)
 sample(io,at,0,0,heading,0,0)
 io.vessel.forwardSpeed=speed
 local drive=thrust:manualAccelerationDriveRequest(io,at,controls)
 return thrust.manualAcceleration,drive
end
tick(10,359.95,9)
local status=tick(10.5,.025,9)
assert(status.holdingSpeed==9 and math.abs(status.turnYawRate-.15)<1e-8)
local status,drive=tick(11,.4,8.5)
assert(status.state=='TURNING' and status.holdingSpeed==nil and drive.left==0)
assert(tick(11.5,.6,8).state=='TURNING','intermediate yaw keeps the pause active')
assert(tick(12,.65,7.5).state=='TURNING')
thrust:manualAccelerationDriveRequest(io,12.4,controls)
assert(thrust.manualAcceleration.state=='TURNING','duplicate heading sample cannot finish settling')
assert(tick(12.5,.85,7).state=='TURNING','intermediate yaw resets settling')
assert(tick(13,.90,6.8).state=='TURNING')
status=tick(13.5,.95,6.5)
assert(status.state~='TURNING','one second below exit threshold resumes')
assert(tick(14,1,6.4).holdingSpeed==6.5,'capture the settled speed once')
assert(tick(14.5,1.1,6.3).holdingSpeed==6.5)
""")

    def test_manual_acceleration_coasts_and_qualifies_counter_thrust(self):
        self.runtime().execute(r"""
local loop={}
local zero={left=0,right=0}
local rolling={left=.1,right=.1}
local low,high=Thrust.manualDriveBounds(loop,.1,4,.5,rolling,10)
assert(low==0 and high==0,"excess acceleration unloads the drives")
low,high=Thrust.manualDriveBounds(loop,.1,4,.5,zero,11)
assert(low==0 and high==0)
low=Thrust.manualDriveBounds(loop,.1,4,.5,zero,12.9)
assert(low==0,"qualification needs two seconds of zero readback")
low=Thrust.manualDriveBounds(loop,.1,4,.5,zero,13)
assert(low==-.15,"persistent excess permits bounded counter-thrust")
low,high=Thrust.manualDriveBounds(loop,-.1,4,0,rolling,13.1)
assert(low==-1 and high==0,"deliberate reverse has normal signed authority")
loop={zeroAccelerationSpeed=3}
low,high=Thrust.manualDriveBounds(loop,0,6,-.4,zero,20)
assert(low==0 and high==0,"drag is already closing the neutral overspeed")
low,high=Thrust.manualDriveBounds(loop,0,2,0,zero,21)
assert(low==0 and high==1,"underspeed can restore forward drive")
""")

    def test_debug_choice_is_saved_for_the_next_boot(self):
        # The recorder starts off after every core reboot; the pilot's DEBUG choice is
        # saved so main.lua resumes recording at boot.
        self.runtime().execute(r"""
local Flight=require('avionics.flight')
local io={config=clone(CONFIG)}
local flight=Flight.new(io.config)
local writes={}
flight.storage={writeJson=function(path,value) writes[#writes+1]={path=path,value=value};return true end}
local requested
io.debugRecorder={request=function(_,enabled) requested=enabled;return true,'OK' end}
assert(flight:request(io,{type='debug_mode',enabled=true},10))
assert(requested==true and writes[1].path==Flight.DEBUG_RECORDING_PATH and writes[1].value.enabled==true)
assert(flight:request(io,{type='debug_mode',enabled=false},11))
assert(writes[2].value.enabled==false)
io.debugRecorder={request=function() return false,'ALREADY ACTIVE' end}
assert(not flight:request(io,{type='debug_mode',enabled=true},12))
assert(#writes==2,'a refused request is not saved')
flight.storage={writeJson=function() error('disk gone') end}
io.debugRecorder={request=function() return true,'OK' end}
assert(flight:request(io,{type='debug_mode',enabled=true},13),'a failed save does not refuse the request')
""")
        text = (project.ROOT / "source/core/avionics/main.lua").read_text(encoding="utf-8")
        self.assertIn("pcall(Storage.readJson,Flight.DEBUG_RECORDING_PATH)", text)
        self.assertIn("saved.enabled==true", text)

    def test_selected_speed_ceiling_saves_and_clamps_pilot_target(self):
        self.runtime().execute(r"""
local Flight=require('avionics.flight')
local Presets=require('avionics.control_presets')
local io={config=clone(CONFIG)}
local flight=Flight.new(io.config)
local saved
flight.storage={
 validateConfig=require('avionics.storage').validateConfig,
 saveConfigChanges=function(_,_,changes) saved=changes[1];return true end,
}
flight.controls.targets.speed=28
assert(flight:setting(io,{key='maximum_selected_speed',value=45},10))
assert(saved.path[2]=='maximum_selected_speed' and saved.value==45)
assert(flight.controls.config.maximum_selected_speed==45 and flight.controls.targets.speed==28)
io.autopilot={active=true,cruiseSpeed=25}
assert(not flight:setting(io,{key='maximum_selected_speed',value=20},11))
assert(io.config.cockpit.maximum_selected_speed==45)
io.autopilot.active=false
assert(flight:setting(io,{key='maximum_selected_speed',value=20},12))
assert(flight.controls.targets.speed==20)
assert(not flight:setting(io,{key='maximum_selected_speed',value=101},13))
local document={schemaVersion=1,coreID=19,uuid='ship',
 modes={heading='MANUAL',throttle='SEL',lateral='SEL'},targets={speed=28}}
local stored
local presets=Presets.new(io.config,{readJson=function()return document end,
 writeJson=function(_,value) stored=value;return true end})
io.localID=19;io.identityReady=true;sample(io,14,0,0,90,10,0)
flight.controls.update=function(self)self.available=true end
presets:update(io,flight,14)
assert(flight.controls.modes.throttle=='SEL' and flight.controls.targets.speed==20)
assert(flight.controls.modes.lateral=='SEL' and stored.modes.lateral=='SEL')
flight.controls:clear()
assert(flight.controls.modes.lateral=='SEL' and flight.controls.lateral.offset==0)
document.modes.lateral=nil
presets=Presets.new(io.config,{readJson=function()return document end,writeJson=function()return true end})
presets:update(io,flight,14)
assert(flight.controls.modes.lateral=='MANUAL','older presets restore MAN strafe')
""")

    def test_manual_acceleration_closed_loop_with_drive_ramp(self):
        lua=self.runtime()
        lua.execute(r"""
_,IO,C,T=fixture()
C.modes.throttle='MANUAL'
function manualStep(at,speed,applied,input)
 C.request=input
 sample(IO,at,0,0,90,speed,0)
 T.speedApplied=function() return {left=applied,right=applied} end
 local output=T:manualAccelerationDriveRequest(IO,at,C,0)
 return output.left,T.manualAcceleration.holdingSpeed
end
""")
        plant=Plant(constant_pressure=.55)
        applied=0
        speed_at_release=None
        for tick in range(600):
            pilot=1 if tick<250 else (0 if tick<475 else -1)
            if tick==250:
                speed_at_release=plant.speed
            request,hold=lua.globals().manualStep(10+tick*.2,plant.speed,applied,pilot)
            # Model the chamber's 25% drive per second ramp.
            applied=max(applied-.05,min(applied+.05,request))
            plant.step(plant.raw_lift,applied,.2)
            if tick<475:
                self.assertGreaterEqual(request,0)
            if 300<=tick<475:
                self.assertAlmostEqual(hold,speed_at_release)
                self.assertLess(abs(plant.speed-hold),.85)
            if tick==249:
                self.assertGreater(plant.speed,3)
        self.assertLess(applied,0)

    @classmethod
    def tearDownClass(cls):
        REPORT.mkdir(parents=True, exist_ok=True)
        (REPORT / 'screens.json').write_text(json.dumps(cls.captures, indent=2)+'\n', encoding='utf-8')


for name, source in CASES.items():
    def test(self, source=source):
        self.runtime().execute(source)
    setattr(AutopilotTests, 'test_'+name, test)


# ======================================================================
# From test_flight_model: Analytic plant checks and deterministic loops using maintained lift control.
# ======================================================================
import json
import math
import unittest
import project
from tools.flight_model import Plant,pressure
from tests import test_state as persistence
from tests.test_builder import table

import functools


def _require(condition,message):
    """Raise the unittest failure type for a check made outside a TestCase method."""
    if not condition:
        raise AssertionError(message)


# Characterization traces. Each runs its scenarios once per test process
# (functools.cache) and writes the same output/tests file as before. The test that
# owns the behaviour asserts on the returned data, and ControlStageTests compares the
# same data with tests/fixtures/control-stage-baseline.json, so no scenario is flown
# twice. Per-step checks raise AssertionError, which unittest reports as a failure of
# whichever test asked for the trace first.

@functools.cache
def longitudinal_trace():
    """Fly five selected-speed cases through the maintained speed loop.

    Reads: the shipped config.json and AP_HARNESS. Each case runs 600 steps of 0.2 s
    against Plant at constant pressure 0.55, checking that speed stays finite and the
    drive output stays within +/-1. Produces one report per case (selected speed,
    initial speed, final speed, final speed-control state) and writes them to
    output/tests/flight-model/longitudinal.json.
    """
    persistence.PersistenceTests.setUpClass()
    reports=[]
    for selected,initial in [(4,0),(4,6),(0,1.9),(0,4),(0,-4)]:
        lua=persistence.PersistenceTests().runtime(False)
        lua.globals().CONFIG=table(lua,json.loads((project.ROOT/'source/core/avionics/config.json').read_bytes()))
        lua.execute(AP_HARNESS)
        lua.execute(r"""
A,IO,C,T=fixture();C.targets.speed=4;C.modes.throttle='SEL'
function speedStep(at,value,target,p)
 C.targets.speed=target;sample(IO,at,0,0,90,value,0)
 T.airPressure=p
 local request,why=T:speedDriveRequest(IO,at,C);assert(request,why)
 return request/require("avionics.config_registry").primaryDriveLimit(IO.config.thrust),T.speedControl.state
end
""")
        p=Plant(constant_pressure=.55,speed=initial)
        for tick in range(600):
            drive,state=lua.globals().speedStep(10+tick*.2,p.speed,selected,.55)
            p.step(p.raw_lift,drive,.2)
            _require(math.isfinite(p.speed) and abs(drive)<=1,
                     'speed %r or drive %r out of range at tick %d'%(p.speed,drive,tick))
        reports.append({'selected':selected,'initial':initial,'final':p.speed,'state':state})
    out=project.ROOT/'output/tests/flight-model';out.mkdir(parents=True,exist_ok=True)
    (out/'longitudinal.json').write_text(json.dumps(reports,indent=2)+'\n')
    return reports


@functools.cache
def closed_loop_trace():
    """Fly five altitude acquisition/hold cases with source modules, then with the bundle.

    Reads: the shipped config.json and the collected sources. Each case runs 600 steps
    of 0.5 s of systemsAcquisitionControl against Plant (start, target and gas lag per
    case), switching to READY within 1 block and 0.2 b/s of the target. Checks that
    every support ratio is finite and within [0, 2] and that the final vertical speed
    is below 20 b/s. Produces ten reports (five source, then five bundled) and writes
    them to output/tests/flight-model/scenarios.json.
    """
    persistence.PersistenceTests.setUpClass()
    reports=[]
    for bundled in [False,True]:
        for start,target,lag in [(250,260,2),(280,290,2),(300,306,5),(306,300,2),(250,255,8)]:
            lua=persistence.PersistenceTests().runtime(bundled)
            lua.globals().CONFIG=table(lua,json.loads((project.ROOT/'source/core/avionics/config.json').read_bytes()))
            # Load the maintained flight module in either source or generated form.
            if bundled:
                source=project.builder_module().bundling.pack({**persistence.PersistenceTests.sources,
                    '/avionics/main.lua':b"return require('avionics.flight')"},persistence.PersistenceTests.loader,role='model',entry='/avionics/main.lua')
                lua.globals().Flight=lua.execute('return assert(load(...))()',source.decode())
            else:lua.execute("Flight=require('avionics.flight')")
            lua.execute(r"""
F=Flight.new(CONFIG)
RUN={phase='MAIN_LIFT',target=260,responseLagSeconds=2,lastAckWaitSeconds=.5,
 dynamics={sampleSeconds=.5,verticalAcceleration=0}}
IO={nodes={},nodeFresh=function() return true end,vessel={environment={gravity={y=-11}}}}
local gas,strength=next(F.config.verified_gas_lift_strengths)
assert(gas and strength>0)
function controller(y,vs,raw,applied,p,mass,at,target,lag)
 RUN.target=target;RUN.responseLagSeconds=lag
 if math.abs(target-y)<1 and math.abs(vs)<.2 then RUN.phase='READY' end
 IO.vessel.altitude=y;IO.vessel.verticalSpeed=vs;IO.vessel.mass=mass
 IO.vessel.environment.airPressure=p
 for _,q in ipairs({'FL','FR','BL','BR'}) do
  IO.nodes[q]={balloon={gasMixValid=true,gasMix={[gas]=raw/(4*strength)}},
   providers={bulk={controlRole='bulk',gasTypeValid=true,gasType=gas,gasOutputValid=true,
    gasOutput=applied/(4*strength),targetAmount=applied/(4*strength)}}}
 end
 local ratio,why=F:systemsAcquisitionControl(IO,RUN,.5,raw*p/mass,at,.5)
 assert(ratio,why);return ratio,RUN.phase,F.vertical.verticalTarget
end
""")
            p=Plant(altitude=start,gas_lag=lag)
            commands=[];heights=[];applied=p.raw_lift
            for tick in range(600):
                ratio,phase,_=lua.globals().controller(p.altitude,p.vertical_speed,p.raw_lift,applied,p.air_pressure(),p.mass,tick*.5,target,lag)
                _require(math.isfinite(ratio) and 0<=ratio<=2,
                         'support ratio %r out of [0, 2] at tick %d'%(ratio,tick))
                applied=min(p.maximum_raw_lift,ratio*p.mass/max(p.air_pressure(),1e-9))
                commands.append(applied);p.step(applied,0,.5);heights.append(p.altitude)
            reports.append({'bundled':bundled,'start':start,'target':target,'gasLag':lag,'finalAltitude':p.altitude,
                'finalError':target-p.altitude,'overshoot':max(heights)-target,'finalPhase':phase,
                'maxCommand':max(commands),'status':'synthetic aggregate control characterization'})
            _require(abs(p.vertical_speed)<20,'final vertical speed %r not below 20 b/s'%p.vertical_speed)
    out=project.ROOT/'output/tests/flight-model';out.mkdir(parents=True,exist_ok=True)
    (out/'scenarios.json').write_text(json.dumps(reports,indent=2)+'\n')
    return reports


class FlightModelTests(unittest.TestCase):
    def test_captured_lift_split_through_simulated_climb_and_descent(self):
        """Drive the lift plant with the production share allocator and check both directions."""
        persistence.PersistenceTests.setUpClass()
        lua=persistence.PersistenceTests().runtime(False)
        lua.execute(r"""
local model=require("avionics.flight.lift_model")
local config={verified_gas_lift_strengths={steam=1}}
local initial={FL=2250,FR=2250,BL=2750,BR=2750}
local io={nodes={}}
local run={currentTargets={},coarseTrimApplied={}}
for q,lift in pairs(initial) do
    io.nodes[q]={balloon={lift=lift,liftValid=true},
        providers={steam={controlRole="bulk",gasTypeValid=true,gasType="steam"}}}
    run.currentTargets[q]={steam=lift}
    run.coarseTrimApplied[q]={steam=(lift-2500)}
end
run.liftShares=assert(model.captureShares(io))
function altitudeStep(wanted)
    local oldTotal=0
    for _,targets in pairs(run.currentTargets) do oldTotal=oldTotal+targets.steam end
    local step=math.floor(math.min(30,math.abs(wanted-oldTotal)/4)+0.5)
    local direction=wanted>=oldTotal and 1 or -1
    local maps={}
    for q,targets in pairs(run.currentTargets) do
        maps[q]={steam=targets.steam-run.coarseTrimApplied[q].steam+direction*step}
    end
    model.shareAltitudeStep(config,io,run,maps,direction)
    local fore,aft=0,0
    for q,targets in pairs(maps) do
        targets.steam=targets.steam+run.coarseTrimApplied[q].steam
        if q=="FL" or q=="FR" then fore=fore+targets.steam else aft=aft+targets.steam end
    end
    run.currentTargets=maps
    return fore,aft
end
""")
        plant=Plant(mass=10000,constant_pressure=1)
        for target in (260,240):
            crossed=False
            for _ in range(240):
                requested=plant.mass*(1+0.013*(target-plant.altitude)-0.07*plant.vertical_speed)
                fore,aft=lua.globals().altitudeStep(requested)
                self.assertAlmostEqual(aft/(fore+aft),0.55,delta=0.005)
                plant.step(fore+aft,0,.5)
                crossed=crossed or (plant.vertical_speed>0.1 if target==260 else plant.vertical_speed<-.1)
            self.assertTrue(crossed)
            self.assertAlmostEqual(plant.altitude,target,delta=0.5)

    def test_pressure_reference_points(self):
        for y,want in [(280,.41979029080811425),(300,.306447),(306,.237081),(310,.1805098250474892),(320,0)]:
            self.assertAlmostEqual(pressure(y),want,places=6)

    def test_drag_neutral_support_and_first_order_fill(self):
        p=Plant(constant_pressure=1,mass=100,raw_lift=100,speed=10)
        p.step(100,0,5.5)
        self.assertAlmostEqual(p.speed,10/math.e,places=9)
        self.assertAlmostEqual(p.altitude,250,places=9)
        p=Plant(constant_pressure=1,mass=100,raw_lift=100,gas_lag=2,gravity=0)
        p.step(200,0,2)
        self.assertAlmostEqual(p.raw_lift,200-100/math.e,places=9)

    def test_constant_imbalance_and_step_convergence(self):
        p=Plant(constant_pressure=1,mass=100,raw_lift=110,vertical_drag=0)
        p.step(110,0,2)
        self.assertAlmostEqual(p.vertical_speed,2.2,places=9)
        self.assertAlmostEqual(p.altitude,252.2,places=9)
        a=Plant();b=Plant()
        for _ in range(200):a.step(400000,0,.5)
        for _ in range(1000):b.step(400000,0,.1)
        self.assertAlmostEqual(a.altitude,b.altitude,places=6)
        self.assertAlmostEqual(a.raw_lift,b.raw_lift,places=6)

    def test_delay_capacity_and_source_provenance(self):
        p=Plant(constant_pressure=1,mass=100,raw_lift=100,gas_delay=2,maximum_raw_lift=120)
        p.step(999,0,1);self.assertEqual(p.raw_lift,100)
        p.step(999,0,20);self.assertLessEqual(p.raw_lift,120)
        profile=json.loads((project.ROOT/'tests/fixtures/plant-profile.json').read_text())
        self.assertEqual(profile['windows'][0]['pressureSource'],'SABLE AERO')
        self.assertEqual(profile['windows'][0]['air_pressure_sable']['samples'],profile['rows'])
        self.assertIn('estimated',profile['gasResponseFit']['status'])

    def test_startup_missing_bulk_data_uses_bounded_fallback(self):
        persistence.PersistenceTests.setUpClass()
        lua=persistence.PersistenceTests().runtime(False)
        lua.globals().CONFIG=table(lua,json.loads((project.ROOT/'source/core/avionics/config.json').read_bytes()))
        lua.execute(r"""
local F=require('avionics.flight').new(CONFIG)
local run={phase='MAIN_LIFT',target=260,dynamics={sampleSeconds=.5}}
local io={nodes={},vessel={altitude=250,verticalSpeed=0,environment={gravity={y=-11}}}}
local ratio=F:systemsAcquisitionControl(io,run,.5,1,10,.5)
assert(ratio>=.8 and ratio<=1.2 and run.acquisitionPidActive==false)
""")

    def test_airborne_launch_recovers_climb_into_pitch_capture_band(self):
        path = project.ROOT / "source/core/avionics/flight/vertical_control.lua"
        source = path.read_text(encoding="utf-8")
        correction = re.search(r"local function acquisitionStallCorrection\(.*?\nend\n", source, re.S).group(0)
        lua, _ = support.native_runtime()
        lua.execute(r'''
local QUADS={"FL","FR","BL","BR"}
local Vertical={LAUNCH_LEVEL_TOLERANCE_BLOCKS=1.5}
local function finite(v) return type(v)=="number" and v==v and math.abs(v)<math.huge end
local function clamp(v,lo,hi) return math.max(lo,math.min(hi,v)) end
''' + correction + r'''
local io={nodes={FL={},FR={},BL={},BR={}}}
local state={complete=true,outputsValid=true,supplyStable=true,supplyStep=false}
local run={phase="MAIN_LIFT",launchAirborne=true,launchLevelTarget=106.98}
local v={altitude=105.01,verticalSpeed=0}
local d={c={},v=v,dt=.5,gravity=10,startupDemand=true,state=state,
    minimumSupport=.9,maximumSupport=1.1,desiredRatio=1.004}
local controller={verticalTarget=.139}
local function tick(now)
    d.now=now;d.remainingTarget=run.launchLevelTarget-v.altitude
    local ratio=acquisitionStallCorrection(controller,io,run,d)
    -- Simplified plant with a 0.4% hover-support error and vertical damping.
    v.verticalSpeed=v.verticalSpeed+.5*(10*(ratio-1.004)-v.verticalSpeed)
    v.altitude=v.altitude+.5*v.verticalSpeed
end
for i=0,30 do
    tick(i*.5)
    assert((run.climbStallBoost or 0)<=.01)
    if i<8 then assert(run.climbStallBoost==0) end
end
assert(v.altitude>=105.48,"launch stall recovery must enter the capture band")
local boost=run.climbStallBoost
tick(15.5)
assert(run.climbStallBoost<=boost,"climb boost must not grow inside the band")
''')

    def test_longitudinal_loop_uses_maintained_thrust(self):
        # The trace is produced once per test process (longitudinal_trace) and also
        # compared with the golden baseline by ControlStageTests.
        for report in longitudinal_trace():
            if report['selected']==0:self.assertLess(abs(report['final']),2)

    def test_reversing_turn_does_not_wind_the_yaw_trim_against_the_turn(self):
        # Yawing left at 3 deg/s when a right turn is commanded, the rate error exceeds
        # 10 deg/s and the proportional term alone saturates the yaw output. The trim
        # that puts the output on the edge is then negative: the old back-calculation
        # pinned it at -20 against the turn. It must not oppose the rate error.
        from tools.flight_model import PlanarPlant
        persistence.PersistenceTests.setUpClass()
        lua=persistence.PersistenceTests().runtime(False)
        lua.globals().CONFIG=table(lua,json.loads((project.ROOT/'source/core/avionics/config.json').read_bytes()))
        lua.execute(AP_HARNESS)
        lua.execute(r"""
A,IO,C,T=fixture();IO.autopilot=nil;C.modes.heading='SEL';C.targets.heading=180
function headingStep(at,heading)
 sample(IO,at,0,0,heading,0,0)
 local demand=T:headingDriveDemand(IO,at,C)
 return demand,(T.headingLoop or {}).integral or 0
end
""")
        plant=PlanarPlant(heading=90);plant.yaw_rate=-3
        trims=[]
        for tick in range(40):
            demand,trim=lua.globals().headingStep(10+tick*.5,plant.heading)
            plant.step(demand,0,0,.5);trims.append(trim)
        self.assertGreaterEqual(min(trims),-0.5)
        self.assertGreater(trims[-1],0,'the trim builds in the turn direction once she is turning')

    def test_heading_saturation_requires_sustained_full_steering(self):
        persistence.PersistenceTests.setUpClass()
        lua = persistence.PersistenceTests().runtime(False)
        lua.globals().CONFIG = table(lua, json.loads((project.ROOT / "source/core/avionics/config.json").read_bytes()))
        lua.execute(AP_HARNESS)
        lua.execute("""
local _,io,c,t=fixture()
io.autopilot=nil
c.modes.heading='SEL';c.targets.heading=180
local cfg=t.config.thrust.heading_control
cfg.maximum_yaw_rate_degrees_per_second=1.4
cfg.output_slew_per_second=2
cfg.rate_pid.kp=.01;cfg.rate_pid.ki=0;cfg.rate_pid.kd=0
local function step(now,heading)
 sample(io,now,0,0,heading,0,0)
 t:headingDriveDemand(io,now,c)
 return t.headingControl
end
step(10,90)
local h=step(10.5,90)
assert(h.targetYawRate==1.4 and h.state=='TURNING' and h.yawDemand<1)
cfg.rate_pid.kp=2
for i=0,5 do
 h=step(11+i*.5,90)
 assert(h.yawDemand==1 and h.state=='TURNING')
end
assert(step(13.5,90).state=='TURNING','duplicate telemetry must not advance the dwell')
assert(step(14,90).state=='SATURATED')
assert(step(14.5,91.4).state=='TURNING','rate recovery clears saturation')
""")

    def test_sel_heading_small_and_large_turns_settle_without_recrossing(self):
        from tools.flight_model import PlanarPlant

        persistence.PersistenceTests.setUpClass()
        lua = persistence.PersistenceTests().runtime(False)
        lua.globals().CONFIG = table(lua, json.loads((project.ROOT / "source/core/avionics/config.json").read_bytes()))
        lua.execute(AP_HARNESS + """
function headingTurn(target)
    local _,io,c,t=fixture()
    io.autopilot=nil
    c.modes.heading='SEL';c.targets.heading=target
    local config=t.config.thrust
    config.heading_control.maximum_yaw_rate_degrees_per_second=1.5
    return function(at,heading,applied)
        local levels=assert(Thrust.mixLateral(0,applied,config.lateral_mixer))
        for _,quad in ipairs({'lb','rb','ls','rs'}) do
            t.controllers['thrust-'..quad]={statusAt=at,
                status={applied=levels,readbackAgeSeconds=0}}
        end
        assert(math.abs(t:appliedLateralYaw(at)-applied)<=1e-6,'applied output must round-trip through the mixer deadband')
        assert(t:appliedLateralYaw(at+3)==nil,'a stale drive must not contribute to braking lead')
        sample(io,at,0,0,heading,0,0)
        local demand=t:headingDriveDemand(io,at,c)
        return demand,t.headingControl.targetYawRate
    end
end
""")
        for delta in (5, -5, 30):
            with self.subTest(delta=delta):
                target = 90 + delta
                controller = lua.globals().headingTurn(target)
                plant = PlanarPlant(heading=90)
                side = 1 if delta > 0 else -1
                last_side = side
                crossings, overshoot, peak_request, peak_demand = 0, 0, 0, 0
                approach_start, last_outside_hold, last_outside_one = None, 0, 0
                applied = 0
                for tick in range(600):
                    demand, request = controller(10 + tick * 0.5, plant.heading, applied)
                    # Follow the lateral output slew and release before reversing the drives.
                    goal = 0 if demand * applied < 0 else demand
                    step = (0.10 if abs(goal) < abs(applied) else 0.16) * 0.5
                    applied += max(-step, min(step, goal - applied))
                    plant.step(applied, 0, 0, 0.5)
                    error = target - plant.heading
                    if approach_start is None and abs(error) <= 5:
                        approach_start = plant.time
                    if abs(error) > 1:
                        last_outside_one = plant.time
                    if abs(error) > 0.5 or abs(plant.yaw_rate) > 0.1:
                        last_outside_hold = plant.time
                    if abs(error) > 0.01:
                        current_side = 1 if error > 0 else -1
                        if current_side != last_side:
                            crossings += 1
                            last_side = current_side
                    overshoot = max(overshoot, -side * error)
                    peak_request = max(peak_request, abs(request or 0))
                    peak_demand = max(peak_demand, abs(demand))
                self.assertLess(overshoot, 1)
                self.assertLessEqual(crossings, 1)
                self.assertIsNotNone(approach_start)
                self.assertLess(last_outside_hold - approach_start, 70)
                self.assertLess(abs(target - plant.heading), 0.25)
                self.assertLess(abs(plant.yaw_rate), 0.1)
                self.assertAlmostEqual(peak_request, 1.5 if delta == 30 else 1.25)
                if delta == 30:
                    self.assertGreaterEqual(peak_demand, 0.98)
                else:
                    self.assertLessEqual(last_outside_one + 0.5, 20)

    def test_heading_state_reads_holding_on_target_with_a_trace_of_demand(self):
        # Recording 0-1796134135045: 0.002-0.06 deg off with no measurable yaw, the
        # loop kept 0.001-0.003 yaw demand and the status read TURNING throughout.
        from tools.flight_model import PlanarPlant
        persistence.PersistenceTests.setUpClass()
        lua=persistence.PersistenceTests().runtime(False)
        lua.globals().CONFIG=table(lua,json.loads((project.ROOT/'source/core/avionics/config.json').read_bytes()))
        lua.execute(AP_HARNESS)
        lua.execute(r"""
A,IO,C,T=fixture();IO.autopilot=nil;C.modes.heading='SEL';C.targets.heading=180
function headingStep(at,heading)
 sample(IO,at,0,0,heading,0,0)
 local demand=T:headingDriveDemand(IO,at,C)
 return demand,T.headingControl.state
end
""")
        plant=PlanarPlant(heading=150)
        states=[]
        for tick in range(600):
            demand,state=lua.globals().headingStep(10+tick*.5,plant.heading)
            plant.step(demand,0,0,.5);states.append((state,demand,abs(((180-plant.heading)+180)%360-180)))
        self.assertIn(states[20][0],('TURNING','SATURATED'),'30 degrees off: turning')
        self.assertEqual(states[-1][0],'HOLDING',states[-1])
        self.assertLess(states[-1][2],.5)
        # The recorded case: a trace of demand, a few hundredths off, no yaw.
        lua.execute("T.headingLoop.output=.0024;T.headingLoop.measuredYawRate=0")
        self.assertEqual(lua.eval("""(function()
 local loop=T.headingLoop;sample(IO,loop.lastSampleAt,0,0,179.94,0,0)
 T:headingDriveDemand(IO,loop.lastSampleAt,C);return T.headingControl.state end)()"""),'HOLDING')

    def test_sudden_sink_does_not_ratchet_the_hover_integral_against_the_climb(self):
        # Near the target the hold band is only about +/-0.0076 support wide (5 b/s over
        # 60 s, gravity 11). A sink faster than about 0.63 b/s makes the proportional term
        # exceed it, and the back-calculation lowered the inner integral on every clamped
        # sample; the band is centred on that integral, so it ratcheted to -80 while she
        # needed to climb, sank 33 blocks from a 2.5 b/s disturbance and took 116 s back.
        persistence.PersistenceTests.setUpClass()
        lua=persistence.PersistenceTests().runtime(False)
        lua.globals().CONFIG=table(lua,json.loads((project.ROOT/'source/core/avionics/config.json').read_bytes()))
        lua.execute("Flight=require('avionics.flight')")
        lua.execute(r"""
F=Flight.new(CONFIG)
RUN={phase='READY',target=250,responseLagSeconds=1.75,lastAckWaitSeconds=.7,dynamics={sampleSeconds=.5,verticalAcceleration=0}}
IO={nodes={},nodeFresh=function() return true end,vessel={environment={gravity={y=-11}}}}
local gas,strength=next(F.config.verified_gas_lift_strengths)
F.vertical.hoverOffsetSeeded=.006;F.vertical.inner.i=.006/F.vertical.inner.g.ki
function controller(y,vs,acc,raw,applied,p,mass,at)
 RUN.dynamics.verticalAcceleration=acc
 IO.vessel.altitude=y;IO.vessel.verticalSpeed=vs;IO.vessel.mass=mass
 IO.vessel.environment.airPressure=p
 for _,q in ipairs({'FL','FR','BL','BR'}) do
  IO.nodes[q]={balloon={gasMixValid=true,gasMix={[gas]=raw/(4*strength)}},
   providers={bulk={controlRole='bulk',gasTypeValid=true,gasType=gas,gasOutputValid=true,
    gasOutput=applied/(4*strength),targetAmount=applied/(4*strength)}}}
 end
 local ratio,why=F:systemsAcquisitionControl(IO,RUN,.5,raw*p/mass,at,.5)
 assert(ratio,why);return ratio,F.vertical.inner.i
end
""")
        plant=Plant(altitude=250,gas_lag=2.0,gas_delay=.7)
        applied=plant.raw_lift;previous=plant.vertical_speed;acceleration=0.0;seen=[];lowest=250;integrals=[]
        for tick in range(600):
            if tick==100:plant.vertical_speed-=2.5
            seen.append((plant.altitude,plant.vertical_speed))
            altitude,speed=seen[max(0,len(seen)-2)]
            acceleration+=.2*((speed-previous)/.5-acceleration);previous=speed
            ratio,integral=lua.globals().controller(altitude,speed,acceleration,plant.raw_lift,applied,plant.air_pressure(),plant.mass,tick*.5)
            applied=min(plant.maximum_raw_lift,ratio*plant.mass/max(plant.air_pressure(),1e-9))
            plant.step(applied,0,.5)
            if tick>=100:lowest=min(lowest,plant.altitude);integrals.append(integral)
        self.assertGreater(lowest,240,'sank %.1f blocks'%(250-lowest))
        self.assertGreaterEqual(min(integrals),-0.5)
        self.assertLess(abs(plant.altitude-250),.5)

    def test_large_speed_changes_reach_the_target_without_opposing_trim(self):
        # Recording 0-1795915737620 (2026-11-29): after a step to 19.47 b/s the saturated
        # output back-calculated the trim to -100, and she plateaued 3-5 b/s short for over
        # a minute; decelerations settled 1-1.5 b/s high the same way. Fly the maintained
        # speed loop through the measured propulsion chain (propulsion_model.lua): the
        # endpoints raise output at 0.25/s and release it at the chain's rate, and the
        # loop sees speed 0.5 s late, as recorded.
        persistence.PersistenceTests.setUpClass()
        results={}
        for start,selected in [(2,19.5),(10,25),(25,5),(8.7,4)]:
            lua=persistence.PersistenceTests().runtime(False)
            lua.globals().CONFIG=table(lua,json.loads((project.ROOT/'source/core/avionics/config.json').read_bytes()))
            lua.execute(AP_HARNESS)
            result=lua.execute(r"""
local start,selected=...
local A,IO,C,T=fixture();C.modes.throttle='SEL';IO.autopilot=nil
local maximum=require("avionics.config_registry").primaryDriveLimit(IO.config.thrust)
local P=require('avionics.propulsion_model');local chain=P.CHAIN
local applied;local thrust=start/(chain.accelPerThrust*chain.dragSeconds)
applied=thrust/chain.thrustPerOutput
T.speedApplied=function() return {left=applied*maximum,right=applied*maximum} end
local speed,history,reached,opposing=start,{},nil,0
for tick=0,179 do
 local at=10+tick*.5
 history[#history+1]=speed
 local seen=history[math.max(1,#history-1)]
 C.targets.speed=selected;sample(IO,at,0,0,90,seen,0)
 local request,why=T:speedDriveRequest(IO,at,C);assert(request,why)
 local output=request/maximum
 if output>applied then applied=math.min(output,applied+.25*.5) else applied=math.max(output,applied-chain.rundownPerSecond*.5) end
 for _=1,10 do
  thrust=P.thrustStep(thrust,applied,.05,chain)
  speed=speed+(chain.accelPerThrust*thrust-speed/chain.dragSeconds)*.05
 end
 local integral=T.speedLoop.integral or 0
 local error=selected-seen
 if math.abs(error)>2 and integral*error<0 then opposing=math.max(opposing,math.abs(integral)) end
 if not reached and math.abs(speed-selected)<.5 then reached=tick*.5 end
end
return reached or -1,speed,opposing
""",start,selected)
            reached,final,opposing=result
            results[(start,selected)]=(reached,final,opposing)
            self.assertGreaterEqual(reached,0,'%s -> %s never came within 0.5 b/s (%.2f after 90 s)'%(start,selected,final))
            self.assertLess(reached,40,'%s -> %s took %.1f s'%(start,selected,reached))
            self.assertLess(abs(final-selected),.3)
            # Far from the target the trim never opposes the error by more than a
            # small residue (the old back-calculation drove it to the 100 limit).
            self.assertLess(opposing,10,'%s -> %s trim opposed the error by %.0f'%(start,selected,opposing))

    def test_handover_aims_altitude_hold_at_zero_vertical_speed(self):
        # A READY hold climbing towards 275: the AP handover flag replaces the
        # altitude loop's command with zero vertical speed, keeps its integral, and
        # she levels off where she is instead of continuing to the target.
        persistence.PersistenceTests.setUpClass()
        lua=persistence.PersistenceTests().runtime(False)
        lua.globals().CONFIG=table(lua,json.loads((project.ROOT/'source/core/avionics/config.json').read_bytes()))
        lua.execute(r"""
Flight=require('avionics.flight')
F=Flight.new(CONFIG);F.controls={targets={altitude=275},altitudeHandover=false}
RUN={phase='READY',target=275,responseLagSeconds=2,lastAckWaitSeconds=.5,dynamics={sampleSeconds=.5,verticalAcceleration=0}}
IO={nodes={},nodeFresh=function() return true end,vessel={environment={gravity={y=-11}}}}
local gas,strength=next(F.config.verified_gas_lift_strengths)
function controller(y,vs,raw,applied,p,mass,at)
 IO.vessel.altitude=y;IO.vessel.verticalSpeed=vs;IO.vessel.mass=mass
 IO.vessel.environment.airPressure=p
 for _,q in ipairs({'FL','FR','BL','BR'}) do
  IO.nodes[q]={balloon={gasMixValid=true,gasMix={[gas]=raw/(4*strength)}},
   providers={bulk={controlRole='bulk',gasTypeValid=true,gasType=gas,gasOutputValid=true,
    gasOutput=applied/(4*strength),targetAmount=applied/(4*strength)}}}
 end
 local ratio,why=F:systemsAcquisitionControl(IO,RUN,.5,raw*p/mass,at,.5)
 assert(ratio,why);return ratio,F.vertical.verticalTarget,F.vertical.outer.i,RUN.speedLimiter
end
""")
        p=Plant(altitude=250,gas_lag=2);applied=p.raw_lift;g=lua.globals()

        def fly(ticks,start):
            nonlocal applied
            out=None
            for tick in range(ticks):
                out=g.controller(p.altitude,p.vertical_speed,p.raw_lift,applied,p.air_pressure(),p.mass,(start+tick)*.5)
                applied=min(p.maximum_raw_lift,out[0]*p.mass/max(p.air_pressure(),1e-9))
                p.step(applied,0,.5)
            return out
        fly(40,0)
        self.assertGreater(p.vertical_speed,0.3,'climbing towards 275 before the handover')
        flagged_at=p.altitude
        before=lua.eval('F.vertical.outer.i')
        g.F.controls.altitudeHandover=True
        ratio,vertical,integral,limiter=fly(1,40)
        self.assertEqual((vertical,limiter),(0,'HANDOVER'))
        self.assertEqual(integral,before,'the altitude integral is held')
        fly(200,41)
        self.assertLess(abs(p.vertical_speed),0.2,'level')
        self.assertLess(p.altitude,270,'stopped well short of the old target')
        self.assertLess(abs(p.altitude-flagged_at),8)

    def test_closed_loop_maintained_acquisition_and_hold(self):
        # Five acquisition/hold scenarios, each flown with the source modules and with
        # the generated bundle (closed_loop_trace); both forms must end at the same
        # altitude to nine decimal places.
        reports=closed_loop_trace()
        for i in range(5):
            self.assertAlmostEqual(reports[i]['finalAltitude'],reports[i+5]['finalAltitude'],places=9)


# ======================================================================
# From test_recordings: Recording metrics and bounded recorded-input replay through maintained lift control.
# ======================================================================
import csv
import json
import math
from pathlib import Path
import tempfile
import unittest
import project
from tools.recordings import analyze,write_report
from tests import test_state as persistence
from tests.test_builder import table

@functools.cache
def recorded_replay_trace():
    """Replay recorded inputs through systemsAcquisitionControl, from source and from the bundle.

    Reads: tests/fixtures/plant-profile.json (recording configuration and replay rows)
    and the collected sources. Each row is replayed with its own time step, which must
    be positive; every returned value must be finite, and the source and bundled traces
    must be identical. Produces the recording identity, pressure source, the source
    trace and the replay limitation, and writes them to
    output/tests/recording-replay/trace.json.
    """
    persistence.PersistenceTests.setUpClass()
    profile=json.loads((project.ROOT/'tests/fixtures/plant-profile.json').read_text())
    traces=[]
    for bundled in [False,True]:
        lua=persistence.PersistenceTests().runtime(False)
        if bundled:
            packed=project.builder_module().bundling.pack({**persistence.PersistenceTests.sources,
                '/avionics/main.lua':b"return require('avionics.flight')"},persistence.PersistenceTests.loader,role='replay',entry='/avionics/main.lua')
            lua.globals().Flight=lua.execute('return assert(load(...))()',packed.decode())
        else:lua.execute("Flight=require('avionics.flight')")
        lua.globals().CONFIG=table(lua,profile['recordingConfig'])
        lua.execute(r"""
local f=Flight.new(CONFIG);local run={phase='READY',dynamics={sampleSeconds=.5},responseLagSeconds=1}
local io={nodes={},nodeFresh=function()return true end,vessel={environment={gravity={y=-11}}}}
local gas,strength=next(f.config.verified_gas_lift_strengths)
function replay(row,dt)
 io.vessel.altitude=row.altitude;io.vessel.verticalSpeed=row.verticalSpeed;io.vessel.mass=row.mass
 io.vessel.environment.airPressure=row.pressure;run.target=row.selectedAltitude
 for _,q in ipairs({'FL','FR','BL','BR'}) do
  io.nodes[q]={balloon={gasMixValid=true,gasMix={[gas]=row.rawLift/(4*strength)}},
   providers={bulk={controlRole='bulk',gasTypeValid=true,gasType=gas,gasOutputValid=true,
    gasOutput=row.appliedRawLift/(4*strength),targetAmount=row.appliedRawLift/(4*strength)}}}
 end
 local out,why=f:systemsAcquisitionControl(io,run,dt,row.rawLift*row.pressure/row.mass,row.at,dt)
 assert(out,why);return out,f.vertical.outer.i,f.vertical.inner.i,f.vertical.verticalTarget
end
""")
        previous=None;trace=[]
        for row in profile['replayRows']:
            dt=.5 if previous is None else row['at']-previous
            _require(dt>0,'replay row at %r does not advance time'%row['at'])
            result=lua.globals().replay(table(lua,row),dt)
            _require(all(math.isfinite(x) for x in result),'non-finite replay output %r'%(result,))
            trace.append(result);previous=row['at']
        traces.append(trace)
    _require(traces[0]==traces[1],'source and bundled replay traces differ')
    report={'recording':profile['recording'],'sha256':profile['sha256'],
            'pressureSource':profile['windows'][0]['pressureSource'],'trace':traces[0],
            'limitation':'component replay; full historical controller/supervisor state is unavailable'}
    output=project.ROOT/'output/tests/recording-replay';output.mkdir(parents=True,exist_ok=True)
    (output/'trace.json').write_text(json.dumps(report,indent=2)+'\n')
    return report


class RecordingTests(unittest.TestCase):
    def test_metrics_gaps_sources_stalls_and_missing_values(self):
        with tempfile.TemporaryDirectory(dir=project.ROOT/'.cache') as temp:
            p=Path(temp)/'run.csv'
            fields=['epoch_ms','sample_dt','air_pressure_source','vertical_speed','altitude','systems_target_altitude','speed_output','core_event_lag_s']
            with p.open('w',newline='') as f:
                w=csv.DictWriter(f,fieldnames=fields);w.writeheader()
                for i in range(70):
                    row=dict(zip(fields,[i*1000+(5000 if i>=35 else 0),1,'SABLE AERO' if i<40 else 'ALTITUDE SENSOR',0,100,110,1 if i<10 else .2,'nan' if i==3 else .5]))
                    w.writerow(row)
                    if i==50:w.writerow(row)
            report=write_report(p,Path(temp)/'report')
            self.assertEqual(len(report['gaps']),1)
            self.assertEqual(report['duplicateOrReorderedSamples'],1)
            self.assertEqual(len(report['pressureWindows']),2)
            self.assertEqual(len(report['altitudeStalls']),2)
            self.assertEqual(report['speedOutputSaturation']['saturated'],10)
            self.assertEqual(report['distributions']['core_event_lag_s']['max'],.5)
            self.assertIn('command_ack_wait_s',report['missingColumns'])
            self.assertIsNone(report['distributions']['command_ack_wait_s'])
            self.assertTrue((Path(temp)/'report/report.md').exists())

    def test_historical_headers_and_added_columns(self):
        with tempfile.TemporaryDirectory(dir=project.ROOT/'.cache') as temp:
            p=Path(temp)/'old.csv';p.write_text('epoch_ms,altitude,extra\n1000,100,unused\n2000,101,unused\n')
            report=analyze(p)
            self.assertIsNone(report['recordingSchemaVersion'])
            self.assertEqual(report['rows'],2)
            self.assertIsNone(report['speedOutputSaturation']['fraction'])
            p.with_suffix('.json').write_text('{"schemaVersion":5}')
            self.assertEqual(analyze(p)['recordingSchemaVersion'],5)

    def test_recorded_input_source_bundle_trace(self):
        # The source and bundled replays must produce identical traces; the
        # comparison and the per-row finiteness checks run inside recorded_replay_trace.
        trace=recorded_replay_trace()
        self.assertTrue(trace['trace'])


# ======================================================================
# From test_control_stages: Characterization traces and offline cost measurements for staged control extraction.
# ======================================================================
import json
import math
import statistics
import time
import unittest
import project
from tests import test_state as persistence
from tests.test_builder import table, python_value


def benchmark(label, repeats=5, samples=1500):
    """Measure repeated selected-speed calculations with identical synthetic inputs."""
    AutopilotTests.setUpClass()
    timings=[];allocations=[];checksums=[]
    for _ in range(repeats):
        lua=AutopilotTests().runtime()
        lua.execute(r"""
function benchmarkSpeed(n)
 local ap,io,c,t=fixture();c.targets.speed=5;c.modes.throttle='SEL'
 collectgarbage('collect');collectgarbage('stop')
 local before=collectgarbage('count');local sum=0
 for i=1,n do
  sample(io,10+i*.1,0,0,90,4+.01*math.sin(i*.01),0)
  local out,why=t:speedDriveRequest(io,10+i*.1,c);assert(out,why);sum=sum+out
 end
 local allocated=collectgarbage('count')-before;collectgarbage('restart')
 return allocated,sum
end
""")
        start=time.perf_counter()
        allocation,checksum=lua.globals().benchmarkSpeed(samples)
        timings.append(time.perf_counter()-start);allocations.append(allocation);checksums.append(checksum)
    result={'label':label,'engine':'Lupa Lua 5.2; offline, synthetic sensor data','samplesPerRun':samples,
            'seconds':timings,'medianSeconds':statistics.median(timings),'allocatedKiB':allocations,
            'checksums':checksums,'includes':'sensor fixture tables and selected-speed control',
            'limitation':'CPU/allocation characterization excludes Minecraft/peripheral waits'}
    out=project.ROOT/'output/tests/control-stages';out.mkdir(parents=True,exist_ok=True)
    (out/(label+'.json')).write_text(json.dumps(result,indent=2)+'\n')
    return result


def hotpath_benchmark(label, baseline=False, repeats=5, samples=300):
    """Measure snapshot, compact-payload and CSV construction with fixed synthetic data."""
    persistence.PersistenceTests.setUpClass()
    timings=[];allocations=[];checksums=[]
    for _ in range(repeats):
        lua=persistence.PersistenceTests().runtime(False)
        sources=dict(persistence.PersistenceTests.sources)
        if baseline:
            for name in ('io.lua','thrust.lua','flight.lua'):
                sources['/avionics/'+name]=(project.ROOT/'.cache/maintenance-delivery-6-before/source/core/avionics'/name).read_bytes()
        lua.globals().SOURCES=table(lua,{k:v.decode() for k,v in sources.items()})
        lua.globals().CONFIG=table(lua,json.loads((project.ROOT/'source/core/avionics/config.json').read_bytes()))
        lua.execute(r"""
local loaded={};function require(name)
 if loaded[name]then return loaded[name]end
 loaded[name]=assert(load(SOURCES['/'..name:gsub('%.','/')..'.lua'],'@'..name))();return loaded[name]
end
print=function()end
local now=100
local IO=require('avionics.io');local Payload=require('avionics.display_payload');local Debug=require('avionics.debug_recorder')
local io=IO.new(CONFIG,{now=function()return now end,computerID=0,computerLabel='ama-core',session='benchmark'})
io.nodeFresh=function()return true end
for i,q in ipairs({'FL','FR','BL','BR'})do
 io.nodes[q]={id=i,lastSeen=now,ready=true,armed=true,providers={},faults={},altitude={valid=true,sensorWorldY=250},
  balloon={lift=75000,filledVolume=50000,capacity=200000},systemsStage='control',systemsProbeReady=true}
end
io.vessel={valid=true,at=now,uuid='ship',altitude=250,heading=90,verticalSpeed=.1,forwardSpeed=4,
 position={x=0,y=250,z=0},linearVelocity={x=4,y=.1,z=0},mass=150000,
 environment={airPressure=.5,airPressureSource='SABLE AERO',gravity={x=0,y=-11,z=0}}}
io.inputs={valid=true,at=now,raw={}}
local recorder=Debug.new({clock=function()return now*1000 end});recorder.enabled=true;recorder.sequence=0
function benchmarkHotpath(n)
 collectgarbage('collect');collectgarbage('stop');local before=collectgarbage('count');local sum=0
 for i=1,n do
  now=100+i;io.vessel.at=now;io.inputs.at=now
  local snapshot=io:buildSnapshot(now,'FLIGHT');local compact=Payload.heading(snapshot)
  recorder.queue={};recorder:capture(snapshot,io,now,{})
  sum=sum+#recorder.queue[1]+(compact.vessel.altitude or 0)
 end
 local allocated=collectgarbage('count')-before;collectgarbage('restart');return allocated,sum
end
""")
        start=time.perf_counter();allocation,checksum=lua.globals().benchmarkHotpath(samples)
        timings.append(time.perf_counter()-start);allocations.append(allocation);checksums.append(checksum)
    result={'label':label,'engine':'Lupa Lua 5.2; offline','samplesPerRun':samples,'seconds':timings,
        'medianSeconds':statistics.median(timings),'allocatedKiB':allocations,'checksums':checksums,
        'includes':'snapshot + heading payload + one CSV row; fresh synthetic chamber data, unconnected propulsion',
        'limitation':'excludes peripheral waits, Minecraft scheduling and recording disk writes'}
    out=project.ROOT/'output/tests/control-stages';out.mkdir(parents=True,exist_ok=True)
    (out/(label+'.json')).write_text(json.dumps(result,indent=2)+'\n');return result


def io_traces(lock=None):
    """Characterize actual vessel sampling with caches, invalid readings and grid loss.

    The characterization runs without a locked Sable bow axis unless lock names one."""
    persistence.PersistenceTests.setUpClass()
    lua=persistence.PersistenceTests().runtime(False)
    lua.execute("print=function() end")
    lua.globals().CONFIG=table(lua,json.loads((project.ROOT/'source/core/avionics/config.json').read_bytes()))
    lua.globals().LOCK_AXIS=table(lua,lock) if lock else None
    lua.execute(r"""
local IO=require('avionics.io')
local config=CONFIG;config.hardware.discover=false
config.hardware.velocity_sensors={'velocity-a','velocity-b'}
config.geometry.orientation_verified=true;config.geometry.velocity_frame_verified=true
config.geometry.velocity_unit='blocks_per_second';config.geometry.bow_forward={x=1,y=0,z=0}
config.geometry.velocity_forward={x=1,y=0,z=0}
config.geometry.sable_bow_axis=LOCK_AXIS
local now=10;local mode='valid';local calls={}
local function called(name,value) calls[#calls+1]=name;return value end
local api={isInPlotGrid=function()return called('grid',mode~='off-grid')end,
 getUniqueId=function()return called('uuid','ship')end,
 getLogicalPose=function()return called('pose',{position={x=100,y=250,z=-50},
 rotationPoint={x=1,y=0,z=0},scale={x=1,y=1,z=1},orientation={x=0,y=0,z=0,w=1}})end,
 getCenterOfMass=function()return called('com',{x=2,y=.5,z=0})end,
 getLinearVelocity=function()return called('velocity',{x=2,y=.2,z=3})end,
 getAngularVelocity=function()return called('angular',{x=0,y=.01,z=0})end,
 getMass=function()return called('mass',mode=='invalid' and 0/0 or 150000)end}
local aero={getGravity=function()return called('gravity',{x=0,y=-11,z=0})end,
 getUniversalDrag=function()return called('drag',.09)end,
 getAirPressure=function(point) assert(type(point)=='table');return called('pressure',mode=='invalid' and 0/0 or .5) end}
local io=IO.new(config,{sublevel=api,aero=aero,now=function()return now end,computerID=0,session='test',
 vector={new=function(x,y,z)return {x=x,y=y,z=z}end}})
io.independentVesselSources=false;io.sampling={vessel={}}
io.readSensor=function(self,name,method)
 calls[#calls+1]=tostring(name)..'.'..method
 local values={getOrientation={x=0,y=0,z=0,w=1},getHeading=90,getHeight=249,
 getVerticalSpeed=.2,getGravity={x=0,y=-11,z=0},getAngles={0,0},getAngularRates={x=0,y=.01,z=0},
 getAxis=name=='velocity-a' and 'x' or 'z',getVelocity=name=='velocity-a' and 2 or 3}
 if mode=='invalid' and method=='getVelocity' then return nil,'reading unavailable' end
 return values[method]
end
TRACES={}
for _,case in ipairs({{10,'valid'},{10.5,'valid'},{16,'valid'},{50,'invalid'},{51,'off-grid'}}) do
 now=case[1];mode=case[2];calls={}
 local vessel=io:sampleVessel(now)
 TRACES[#TRACES+1]={at=now,mode=mode,vessel=vessel,calls=calls,stage=io.sampling.vessel.stage}
end
""")
    return python_value(lua.globals().TRACES)


def target_traces():
    """Characterize provider allocation across correction, capacity and response conditions."""
    persistence.PersistenceTests.setUpClass()
    lua=persistence.PersistenceTests().runtime(False)
    lua.execute("print=function() end")
    lua.globals().CONFIG=table(lua,json.loads((project.ROOT/'source/core/avionics/config.json').read_bytes()))
    lua.execute(r"""
local Flight=require('avionics.flight')
TRACES={}
for _,case in ipairs({
 {phase='MAIN_LIFT',actual=.99,desired=1.02,lag=5,vs=.3},
 {phase='MAIN_LIFT',actual=.99,desired=1.02,lag=5,vs=0,liftRate=.03},
 {phase='MAIN_LIFT',actual=1.05,desired=1,lag=5,vs=1},
 {phase='MAIN_LIFT',actual=.99,desired=1.02,vs=.2},
 {phase='READY',actual=1,desired=1,lag=5,vs=0},
 {phase='READY',actual=.999,desired=1,lag=5,vs=0,ack=3},
 {phase='READY',actual=1.05,desired=1,lag=5,vs=.5},
 {phase='READY',actual=.99,desired=1.01,lag=5,vs=0,atMaximum=true},
 {phase='MAIN_LIFT',actual=.99,desired=1.02,lag=5,vs=.2,supplyStep=true},
 {phase='MAIN_LIFT',actual=.99,desired=1.02,lag=5,vs=.2,full=true}
}) do
 local f=Flight.new(CONFIG);f.leveling.trim={FL=1,FR=-1,BL=2,BR=0};f.vertical.verticalTarget=1
 local s={phase=case.phase,target=case.vs>0.4 and 251 or 280,responseLagSeconds=case.lag,lastAckWaitSeconds=case.ack or .5,
  lastTargetAppliedAt=99,currentTargets={},baseline={},coarseTrimApplied={},acquisitionMotionSamples=4,acquisitionMotionReadyAt=50,
  dynamics={sampleSeconds=.5,liftRate=case.liftRate or 0,verticalAccelerationRaw=0,verticalAcceleration=0,
   complete=true,outputsValid=true,efficienciesValid=true,fullEfficiency=true,supplyStable=true,supplyStep=case.supplyStep,
   quadrants={}}}
 local io={vessel={mass=150000,altitude=250,verticalSpeed=case.vs,environment={gravity={y=-11},airPressure=.5}},nodes={}}
 for _,q in ipairs({'FL','FR','BL','BR'}) do
  local maximum=case.atMaximum and 50000 or 100000
  io.nodes[q]={providers={bulk={controlRole='bulk',minimumNonzeroTarget=50,maxTarget=maximum},
   fine={controlRole='fine',minimumNonzeroTarget=5,maxTarget=200}},balloon={lift=75000}}
  s.currentTargets[q]={bulk=50000,fine=20};s.baseline[q]={bulk=50000,fine=20};s.coarseTrimApplied[q]={bulk=5}
  s.dynamics.quadrants[q]={fillFraction=case.full and .99 or .3,fillRate=20,capacity=200000,lift=75000}
 end
 for step=1,5 do
  local maps,direction,allAtMaximum,info=f:systemsControlTargets(io,s,.5,case.desired,case.actual,100+step*.5,.5)
  TRACES[#TRACES+1]={case=case,step=step,maps=maps,direction=direction,allAtMaximum=allAtMaximum,info=info,
   fraction=s.lastSupportCorrectionFraction,remainders=textutils.serializeJSON(s.supportCorrectionRemainders),
   motionSamples=s.acquisitionMotionSamples,motionReady=s.acquisitionMotionReadyAt}
  s.currentTargets=maps
 end
end
""")
    result=python_value(lua.globals().TRACES)
    # JSON object ordering is immaterial to per-provider remainder state.
    for row in result:row['remainders']=json.loads(row['remainders'])
    return result


def recovery_traces():
    """Characterize retained-map recovery with simulated guards, readbacks and transport."""
    persistence.PersistenceTests.setUpClass()
    lua=persistence.PersistenceTests().runtime(False)
    lua.execute("print=function() end")
    lua.globals().CONFIG=table(lua,json.loads((project.ROOT/'source/core/avionics/config.json').read_bytes()))
    lua.execute(r"""
local Flight=require('avionics.flight')
local function clone(v)
 if type(v)~='table' then return v end
 local copy={};for k,x in pairs(v) do copy[k]=clone(x) end;return copy
end
TRACES={};os.__amaryllisLog=function()end
for _,case in ipairs({
 {mode='control',phase='READY'}, {mode='expired',phase='READY'},
 {mode='mixed',phase='READY'}, {mode='expired',phase='PROBING'},
 {mode='control',phase='VENT_IGNITION'}, {mode='expired',phase='READY',delayed=true},
 {mode='expired',phase='READY',sendFailure=true}, {mode='control',phase='READY',changedMap=true},
 {mode='expired',phase='READY',expireControl=true}, {mode='control',phase='READY',assemblyUnknown=true}
}) do
 local sent,stopped={},{};local seq=0;local now=100;local didFail=false;local expired=false
 local f=Flight.new(CONFIG);f.leveling.trim={FL=0,FR=0,BL=0,BR=0}
 local s={phase=case.phase,target=260,startedAt=80,phaseStartedAt=85,currentTargets={},providerRoles={},boots={},
  coarseTrimApplied={},telemetryRecovery={since=90,resumePhase=case.phase}}
 f.systems.run=s;f.enabled=true
 f.systemsGuard=function()return true end
 f.systemsEnvelopeReady=function()return true end
 f.stopSystems=function(self,io,reason,at) stopped[#stopped+1]={reason=reason,at=at};self.systems.run=nil;self.reason=reason end
 local io={nodes={},vessel={altitude=250,verticalSpeed=.1},commandWasApplied=function()return true end}
 io.assemblyGate=function()if case.assemblyUnknown then return false,'ASSEMBLY STATE UNKNOWN',{state='UNKNOWN'} end;return true end
 for _,q in ipairs({'FL','FR','BL','BR'}) do
  local stage=case.mode=='control' and 'control' or (case.mode=='mixed' and q=='FL' and 'control' or nil)
  io.nodes[q]={boot='boot',systemsSupported=true,systemsStartReady=true,systemsStage=stage,systemsProbeReady=stage~=nil,
   steamCount=1,providers={bulk={present=true,writable=true,targetValid=true,targetAmount=case.changedMap and 49900 or 50000,
    controlRole='bulk',minimumNonzeroTarget=50,maxTarget=100000,signalValid=true,signalStrength=15},
    fine={present=true,writable=true,targetValid=true,targetAmount=20,controlRole='fine',minimumNonzeroTarget=5,
     maxTarget=200,signalValid=true,signalStrength=15}}}
  s.currentTargets[q]={bulk=50000,fine=20};s.providerRoles[q]={bulk='bulk',fine='fine'};s.boots[q]='boot';s.coarseTrimApplied[q]={}
 end
 io.sendSystemsCommand=function(self,q,maps,stage)
  seq=seq+1;sent[#sent+1]={q=q,targets=clone(maps),stage=stage,seq=seq,at=now}
  if case.sendFailure and q=='FR' and not didFail then didFail=true;return false,'transport unavailable' end
  if not case.delayed then
   local node=self.nodes[q];node.lastAppliedSeq=seq;node.lastReceivedSeq=seq;node.systemsStage=stage;node.systemsProbeReady=true
   for name,value in pairs(maps) do node.providers[name].targetAmount=value end
   if case.expireControl and stage=='control' and not expired then node.systemsStage=nil;node.systemsProbeReady=false;expired=true end
  end
  return true,seq
 end
 for _,at in ipairs({100,100.5,101,103,110,130}) do
  now=at
  if f.systems.run and s.telemetryRecovery then
   local result=f:updateSystemsRecovery(io,now,s)
   TRACES[#TRACES+1]=clone({case=case,at=now,result=result,phase=s.phase,enabled=f.enabled,reason=f.reason,
    currentTargets=s.currentTargets,pending=s.pending,recovery=s.telemetryRecovery,snapshot=f.systemsSnapshot,
    sent=sent,stopped=stopped,lastPidAt=s.lastPidAt,lastTargetAppliedAt=s.lastTargetAppliedAt})
  end
 end
end
""")
    return python_value(lua.globals().TRACES)


def systems_traces():
    """Characterize phase dispatch, pending ACKs, launch settling and retained commands."""
    persistence.PersistenceTests.setUpClass()
    lua=persistence.PersistenceTests().runtime(False);lua.execute('print=function()end')
    lua.globals().CONFIG=table(lua,json.loads((project.ROOT/'source/core/avionics/config.json').read_bytes()))
    lua.execute(r"""
local Flight=require('avionics.flight')
local function clone(v)if type(v)~='table' then return v end;local r={};for k,x in pairs(v)do r[k]=clone(x)end;return r end
TRACES={}
for _,case in ipairs({
 {phase='IDLE'},{phase='IDLE',available=true},{phase='PROBING'},
 {phase='VERIFYING'},{phase='VERIFYING',envelopeMissing=true},{phase='VERIFYING',envelopeMissing=true,renew=true},
 {phase='VERIFYING',capacityMissing=true,floorStart=true},{phase='VERIFYING',capFailure=true},
 {phase='VENT_IGNITION'},{phase='VENT_IGNITION',pending=true,ack=true},
 {phase='PROBING',pending=true,ack=true,pendingStage='probe'},
 {phase='READY',pending=true},{phase='READY',pending=true,timeout=true},
 {phase='READY',pending=true,rejected=true},{phase='READY',pending=true,ack=true,selection=265},
 {phase='READY',gap=true},{phase='READY',backward=true},{phase='READY',expired=true},
 {phase='READY',guardFault=true},{phase='READY',capacityMissing=true},
 {phase='READY',targetLimited=true},{phase='READY',capFailure=true},
 {phase='READY',controlGap=true},{phase='READY',pidGap=true},{phase='READY'},
 {phase='MAIN_LIFT',launch=true},{phase='MAIN_LIFT',launchDone=true},
 {phase='MAIN_LIFT'},{phase='MAIN_LIFT',capture=true},{phase='INVALID'}
}) do
 local calls,sent,stopped={},{},{};local now=100;local seq=10
 local f=Flight.new(CONFIG);f.leveling.trim={FL=0,FR=0,BL=0,BR=0};f.vertical.verticalTarget=.3
 local s={phase=case.phase,target=260,phaseStartedAt=90,startedAt=80,renewAt=case.renew and 99 or 110,
  lastSystemsUpdateAt=case.gap and 90 or (case.backward and 101 or 99.5),
  lastControlAt=case.controlGap and 90 or 99.5,lastPidAt=case.pidGap and 90 or 99.5,
  lastTargetCommandAt=99,lastTargetAppliedAt=99,currentTargets={},baseline={},probeTargets={},controlStartTargets={},
  coarseTrimApplied={},providerRoles={},boots={},appliedMaps={},dynamics={actualRatio=1,verticalAcceleration=0,
   verticalAccelerationRaw=0,sampleSeconds=.5,complete=true,outputsValid=true,efficienciesValid=true}}
 if case.launch or case.launchDone then
  s.startAltitude=case.launch and 250 or 248
  s.launchLevelTarget=s.target;s.launchDurationSeconds=5
  if case.launchDone then s.launchLevelSince=95;s.launchLevelSampleAt=99 end
 end
 f.systems.run=case.phase~='IDLE' and s or nil;f.enabled=f.systems.run~=nil
 f.controls.targets.altitude=case.selection or 260
 f.systemsPreflight=function()calls[#calls+1]='preflight';if case.available then return {} end;return nil,'configuration unavailable' end
 f.systemsGuard=function()calls[#calls+1]='guard';return not case.guardFault,'CONFIGURATION INVALID' end
 f.stopSystems=function(self,io,reason,at)stopped[#stopped+1]={reason=reason,at=at};self.systems.run=nil;self.reason=reason end
 f.updateSystemsRecovery=function()calls[#calls+1]='recovery' end
 f.observeSystemsDynamics=function()calls[#calls+1]='dynamics' end
 f.observeSystemsPidAfterAck=function()calls[#calls+1]='ack-feedback' end
 f.balancedLiftModel=function(self,io,target)
  calls[#calls+1]='balanced:'..target
  return {phase=case.capacityMissing and 'UNAVAILABLE' or (case.targetLimited and 'LIMITED' or 'READY'),
   targetUnreachable=case.targetLimited,reason=case.capacityMissing and 'WAITING FOR BULK ENVELOPE CAPACITY' or
    (case.targetLimited and 'TARGET UNREACHABLE' or nil)}
 end
 f.systemsEnvelopeReady=function()calls[#calls+1]='envelope';return not case.envelopeMissing,'BALLOON DATA PENDING' end
 f.isFloorOnlyTargets=function()return case.floorStart==true end
 f.capBalancedTargets=function(self,io,maps)calls[#calls+1]='cap';if case.capFailure then return nil,'CAPACITY PENDING' end;return maps,nil,false end
 f.systemsStartupGasSeedTargets=function(self,io,maps)calls[#calls+1]='seed';return maps,{requestedM3PerChamber=0} end
 f.systemsCaptureReady=function()return case.capture==true end
 f.captureSystemsBaseline=function(self,io,run)calls[#calls+1]='capture';run.phase='READY';run.baseline=clone(run.currentTargets) end
 f.updateTrim=function(self,io,baseline,dt,slew,at)
  calls[#calls+1]='trim'
  self.leveling.trimStatus={levelIndicated=true,pitchHeightError=0}
  self.leveling.levelRates={at=at,pitch=0}
  return true
 end
 f.applyCoarseSteamTrim=function(self,io,maps)calls[#calls+1]='coarse-trim';return maps end
 f.systemsAcquisitionControl=function(self,io,run)calls[#calls+1]='acquisition';run.acquisitionPidActive=true;self.vertical.verticalTarget=.25;run.lastDesiredRatio=1.01;return 1.01 end
 f.systemsControlTargets=function(self,io,run)
  calls[#calls+1]='allocation';local maps=clone(run.currentTargets)
  for _,q in ipairs({'FL','FR','BL','BR'})do maps[q].bulk=maps[q].bulk+1 end
  return maps,1,false,{curve='CHARACTERIZATION',demandProgress={},capacityProgress={},capacityLimited={},fastBoost={}}
 end
 f.systemsHoldTargets=function(self,io,run)calls[#calls+1]='hold';run.lastDesiredRatio=1;return clone(run.currentTargets) end
 f.rememberHoverOffset=function()end;f.rememberLevelBias=function()end
 local io={config=CONFIG,nodes={},vessel={valid=true,uuid='ship',mass=150000,altitude=250,verticalSpeed=.1,
  environment={gravity={y=-11},airPressure=.5}},commandWasApplied=function()return case.ack==true end}
 for i,q in ipairs({'FL','FR','BL','BR'}) do
  io.nodes[q]={boot='boot',systemsStage='control',systemsProbeReady=true,steamCount=1,
   lastReceivedSeq=case.rejected and i or nil,lastAppliedSeq=case.ack and i or nil,
   faults=case.rejected and {'SYSTEMS_PROBE_REQUIRED'} or {},balloon={lift=75000,fillFraction=.3},
   providers={bulk={controlRole='bulk',minimumNonzeroTarget=50,maxTarget=100000,gasOutput=50000,gasOutputValid=true,
    targetAmount=50000,targetValid=true,signalValid=true,signalStrength=15,boilerEfficiency=1,boilerEfficiencyValid=true},
    fine={controlRole='fine',minimumNonzeroTarget=5,maxTarget=200,targetAmount=20,targetValid=true,signalValid=true,signalStrength=15}}}
  s.currentTargets[q]={bulk=50000,fine=20};s.baseline[q]=clone(s.currentTargets[q]);s.probeTargets[q]=clone(s.currentTargets[q]);
  s.controlStartTargets[q]=clone(s.currentTargets[q]);s.coarseTrimApplied[q]={};s.providerRoles[q]={bulk='bulk',fine='fine'};s.boots[q]='boot'
  if case.pending then
   s.pending=s.pending or {};s.pending[q]={seq=i,targets={bulk=50001,fine=20},sentAt=case.timeout and 40 or 99.8}
   s.batchTargets=s.batchTargets or {};s.batchTargets[q]=clone(s.pending[q].targets);s.batchStage=case.pendingStage or 'control'
  end
 end
 if case.expired then io.nodes.FL.systemsStage=nil;io.nodes.FL.systemsProbeReady=false end
 io.sendSystemsCommand=function(self,q,maps,stage)
  seq=seq+1;sent[#sent+1]={q=q,targets=clone(maps),stage=stage,at=now,seq=seq};return true,seq
 end
 f:updateSystems(io,now)
 TRACES[#TRACES+1]=clone({case=case,calls=calls,sent=sent,stopped=stopped,reason=f.reason,phase=s.phase,
  target=s.target,currentTargets=s.currentTargets,pending=s.pending,recovery=s.telemetryRecovery,snapshot=f.systemsSnapshot,
  outerI=f.vertical.outer.i,innerI=f.vertical.inner.i,lastPidAt=s.lastPidAt,lastControlAt=s.lastControlAt,
  lastTargetAppliedAt=s.lastTargetAppliedAt,baseline=s.baseline,
  launchLevelTarget=s.launchLevelTarget})
 if case.launch then
  s.launchAirborne=true;s.startAltitude=245
  f.controls.targets.altitude=265
  f:updateSystems(io,now+.1)
  assert(s.launchLevelTarget==265 and s.target==265 and s.phase=="MAIN_LIFT","live retarget during pitch capture")
  assert(f.controls.disconnectLaunch() and s.disconnectRequested)
  f:updateSystems(io,now+.2)
  assert(not s.launchLevelTarget and f.controls.targets.altitude==250 and s.target==250 and
   f.enabled and f.systems.run==s and not s.liftShares,"disconnect holds measured Y without capturing an unstable split")
 end
end
""")
    return python_value(lua.globals().TRACES)


class ControlStageTests(unittest.TestCase):
    def test_confirmed_propulsion_power_loss_disables_drive_but_keeps_lift_running(self):
        persistence.PersistenceTests.setUpClass()
        lua = persistence.PersistenceTests().runtime(False)
        lua.globals().CONFIG = table(lua, json.loads((project.ROOT / "source/core/avionics/config.json").read_bytes()))
        lua.execute(r'''
local Flight=require("avionics.flight")
local Thrust=require("avionics.thrust")
local f,t=Flight.new(CONFIG),Thrust.new(CONFIG)
local run={phase="READY"}
local state,stops,writes,ticks="OFF",0,0,0
local io={config=CONFIG,thrust=t,systemsReady=true,vessel={},
 propulsionPowerStatus=function()return {state=state}end,
 assemblyGate=function()return true,nil,{state="ASSEMBLED"}end}
f.controls=nil
f.adoptVesselIdentity=function()end
f.renewLiftControlContext=function()end
f.maintenanceState=function()end
f.updateMaintenance=function()end
f.updateTuning=function()end
f.updateSystems=function()ticks=ticks+1 end
f.storage={validateConfig=function() return true end,saveConfigChanges=function(_,_,changes)
    assert(changes[1].path[2]=="enabled" and changes[1].value==false)
    writes=writes+1
    return false,"DISK FULL"
end}
t.stop=function(_,_,reason)
    assert(reason=="NO PROPULSION POWER")
    stops=stops+1
end
local ok,why=f:systemsPreflight(io,10)
assert(not ok and why=="NO PROPULSION POWER")
ok,why=f:startSystems(io,10,{})
assert(not ok and why=="NO PROPULSION POWER" and not f:activeSystemsRun())
ok,why=t:setEnabled(io,10,{},true,f.storage)
assert(not ok and why=="NO PROPULSION POWER" and writes==0)
ok,why=t:update(io,10,{})
assert(not ok and why=="NO PROPULSION POWER" and stops==1)
for _,power in ipairs({"ON","UNKNOWN"}) do
    state=power
    ok,why=t:activationReady(io,10,nil)
    assert(not ok and why=="COCKPIT CONTROLS UNAVAILABLE")
end
state="OFF"
f.systems.run=run
f.setSystemsIntent=function()end
CONFIG.thrust.enabled=true
f:update(io,11)
assert(writes==1 and stops==2 and CONFIG.thrust.enabled==false)
assert(f:activeSystemsRun()==run and run.propulsionAutoDone and ticks==1)
f:update(io,12)
state="ON";f:update(io,13)
assert(writes==1 and stops==2 and CONFIG.thrust.enabled==false and ticks==3)
''')

    def test_propulsion_power_uses_the_stressometer_and_expires_over_the_wired_link(self):
        persistence.PersistenceTests.setUpClass()
        lua = persistence.PersistenceTests().runtime(False)
        lua.globals().CONFIG = table(lua, json.loads((project.ROOT / "source/core/avionics/config.json").read_bytes()))
        lua.execute(r'''
print=function() end
local IO=require("avionics.io")
local Wire=require("avionics.state_wire")
local now,level=10,0
local io=IO.new(CONFIG,{now=function() return now end,computerID=0,computerLabel=CONFIG.label,session="core-session"})
io.computers.state={id=1,label="state"}
local reader=setmetatable({now=function() return now end,sensorBindings={velocity_sensors={}},
    hardwareFingerprint="bridge",inputs={valid=false},assemblyGate=function() end},{__index=IO})
reader.bridge={getLinkSignal=function(first,second)
    assert(first=="create:stressometer" and second=="dndecor:industrial_plating_block")
    return level
end}
local inputs=reader.inputs
reader:samplePropulsionPower()
assert(reader.inputs==inputs and reader:propulsionPowerStatus(now).state=="OFF")

local wire=Wire.newCore(io,{id=1,label="state"})
wire.side,wire.modem="left",{}
local seq=0
local function transfer()
    seq=seq+1
    local ok,why=wire:accept(io,"left",Wire.CORE_CHANNEL,{protocol=Wire.PROTOCOL,kind="state_frame",
        sender=1,target=0,session=io.session,boot="reader-boot",seq=seq,data=Wire.frame(reader)},now)
    assert(ok,why)
    return io:buildSnapshot(now).propulsionPower
end
local power=transfer()
assert(power.state=="OFF" and power.level==0 and power.lastPoweredAge==nil)
-- Activity history is keyed by peripheral and scoped to the current node boot.
local node=io.nodes.FL
node.id=9
local burner={name="burner",minTarget=0,maxTarget=500,activeSupported=true,activeValid=true,active=false}
local packet={v=1,kind="lift_status",session=io.session,id=node.id,quadrant="FL",boot="test",
    ready=false,armed=false,lastAppliedSeq=-1,statusSeq=1,providers={burner=burner}}
assert(io:validateLiftStatus(node.id,packet,now))
burner.activeValid=false;packet.statusSeq=2
assert(io:validateLiftStatus(node.id,packet,now+0.5))
local old=io:buildSnapshot(now+0.5).nodes.FL.activityHistory.burner
assert(old.active==false and old.age==0.5)
assert(not io:buildSnapshot(now+60).nodes.FL.activityHistory)
io.lastHelloAt=now+1;packet.boot="another";packet.statusSeq=1
assert(io:validateLiftStatus(node.id,packet,now+1))
assert(not io:buildSnapshot(now+1).nodes.FL.activityHistory)
now,level=11,7
reader:samplePropulsionPower()
power=transfer()
assert(power.state=="ON" and power.level==7)
now,level=12,0
reader:samplePropulsionPower()
assert(transfer().lastPoweredAge==1)
now=15.1
assert(transfer().state=="UNKNOWN","frame arrival does not renew the comparator sample")
now,level=15,16
reader:samplePropulsionPower()
assert(transfer().state=="UNKNOWN","an invalid level does not report OFF")
now,level=16,15
reader:samplePropulsionPower()
assert(transfer().state=="ON")
reader:invalidateBridge("BRIDGE DETACHED")
assert(transfer().state=="UNKNOWN","a detached bridge clears its observation")
''')

    def test_pid_observation_reanchors_after_a_gap_without_integrating(self):
        lua, _ = support.native_runtime()
        lua.globals().package.path = str(project.ROOT / "source/core/?.lua")
        project.register_source_module_aliases(lua)
        lua.execute(r'''
local PID=require("avionics.pid")
local controller=PID.new({derivative_filter_seconds=2})
controller.i=4; controller.previous=10
PID.observe(controller,13,1,3)
assert(controller.i==4 and controller.d==-1 and controller.previous==13)
PID.observe(controller,19,4,3)
assert(controller.i==4 and controller.d==0 and controller.previous==19)
''')

    def test_settings_publication_observes_runtime_edits_and_replacement(self):
        lua, _ = support.native_runtime()
        lua.globals().package.path = str(project.ROOT / "source/core/?.lua")
        project.register_source_module_aliases(lua)
        lua.execute(r'''
local Settings=require("avionics.flight.settings")
local config={cockpit={input_stale_seconds=2}}
local first=Settings.entries(config)
assert(Settings.entries(config,first,config)==first)
config.cockpit.input_stale_seconds=3
local second=Settings.entries(config,first,config)
assert(second~=first and second[1].value==3 and first[1].value==2)
local replacement={cockpit={input_stale_seconds=3}}
assert(Settings.entries(replacement,second,config)~=second)
''')

    def test_repeated_settings_publication_stays_within_navigator_budget(self):
        lua, _ = support.native_runtime()
        lua.globals().package.path = str(project.ROOT / "source/core/?.lua")
        project.register_source_module_aliases(lua)
        lua.globals().CONFIG = table(lua, json.loads((project.ROOT / "source/core/avionics/config.json").read_bytes()))
        navigator = project.ROOT / "source/library/packages/navigation/main.lua"
        receiver, _, _ = navigator.read_text(encoding="utf-8").partition("-- Restart requests are authority-bearing messages.")
        lua.globals().Receiver = lua.execute(receiver + "\nreturn Receiver")
        lua.execute(r'''
local Flight=require("avionics.flight")
local Settings=require("avionics.flight.settings")
local Thrust=require("avionics.thrust")
local flight=Flight.new(CONFIG)
local thrust=Thrust.new(CONFIG)
local receiver=Receiver.new(0,2)
flight.settingsEntries=Settings.entries(CONFIG)
local baseCount=#flight.settingsEntries
local first,last
for seq=1,1500 do
    local now=seq/2
    local snapshot=flight:decorate({updatedAt=now},nil,now)
    thrust:decorate(snapshot,now)
    if seq==1 then first=snapshot end
    last=snapshot
end
local ok,why=receiver:accept(0,{v=1,kind="display_status",session="core",seq=1500,state=last},"amaryllis.v1",750)
assert(ok,why)
assert(#flight.settingsEntries==baseCount,"cached flight entries remain unchanged")
assert(#first.settings.entries==baseCount+4 and #last.settings.entries==baseCount+4,
    "each published list contains exactly four live propulsion settings")
assert(last.settings.entries[baseCount+4].key=="propulsion_direct_rpm_max","live settings remain available")
''')

    def test_vessel_readings_and_call_order_are_preserved(self):
        expected=json.loads((project.ROOT/'tests/fixtures/control-stage-baseline.json').read_bytes())['ioCases']
        self.assertEqual(expected,io_traces())

    def test_provider_target_maps_and_remainders_are_preserved(self):
        expected=json.loads((project.ROOT/'tests/fixtures/control-stage-baseline.json').read_bytes())['targetCases']
        self.assertEqual(expected,target_traces())

    def test_recovery_commands_and_retained_maps_are_preserved(self):
        expected=json.loads((project.ROOT/'tests/fixtures/control-stage-baseline.json').read_bytes())['recoveryCases']
        self.assertEqual(expected,recovery_traces())

    def test_systems_phase_dispatch_and_commands_are_preserved(self):
        expected=json.loads((project.ROOT/'tests/fixtures/control-stage-baseline.json').read_bytes())['systemsCases']
        self.assertEqual(expected,systems_traces())

    def test_launch_pitch_must_stay_settled_through_the_entire_airborne_dwell(self):
        source = (project.ROOT / "source/core/avionics/flight.lua").read_text(encoding="utf-8")
        capture = re.search(r"local function captureLaunchPitch\(.*?\nend\n", source, re.S).group(0)
        lua, _ = support.native_runtime()
        lua.execute(r"""
local LEVEL_LEARNING_MAX_RATE,LAUNCH_LEVEL_CLEARANCE_BLOCKS,SYSTEMS_SAMPLE_GAP_SECONDS=.1,1,3
local Vertical={LAUNCH_LEVEL_TOLERANCE_BLOCKS=1.5}
local function finite(v) return type(v)=="number" and v==v and math.abs(v)<math.huge end
""" + capture + r"""
local f={config={trim_deadband_blocks=.15,hover_max_vertical_speed=.2},
 leveling={},vertical={outer={reset=function() end}}}
local io={config={network={sample_interval_seconds=.5}},vessel={altitude=106,verticalSpeed=0}}
local s={startAltitude=106,launchLevelTarget=155,launchDurationSeconds=2,target=155}
local function check(at,error,rate)
 f.leveling.trimStatus={pitchHeightError=error}
 f.leveling.levelRates={at=at,pitch=rate}
 captureLaunchPitch(f,io,s,io.vessel,at)
end
check(1,0,0);check(4,0,0)
assert(s.launchLevelSince==nil and s.launchLevelTarget==155)
s.launchAirborne=true;io.vessel.altitude=108
check(4.5,0,0)
assert(s.launchLevelSince==4.5,"pitch dwell can begin while climbing below SEL ALT")
s.launchAirborne=true;io.vessel.altitude=109;io.vessel.verticalSpeed=.15
check(5,0,0);check(6,0,.2)
assert(s.launchLevelSince==nil,"rotation resets the dwell")
check(7,0,0);check(8,1,0)
assert(s.launchLevelSince==nil,"pitch error resets the dwell")
check(9,0,0);check(13,0,0)
assert(s.launchLevelSince==13 and s.launchLevelTarget==155,"a telemetry gap restarts the dwell")
check(14,0,0);check(15,0,0)
assert(s.launchLevelTarget==nil and s.target==155)
""")

    def test_level_learning_averages_a_continuous_steady_window(self):
        lua, _ = support.native_runtime()
        lua.globals().package.path = str(project.ROOT / "source/core/?.lua")
        project.register_source_module_aliases(lua)
        lua.execute(r'''
local state=require("avionics.flight.learning").new()
local saved
state:configureLevelMemory({readJson=function() return {schemaVersion=1,roll=3,pitch=2} end,
    writeJson=function(_,value) saved=value;return true end})
local function sample(at,steady,pitch)
    state:observeLevelBias({roll=4,pitch=pitch},steady,at)
end
for at=0,18,2 do sample(at,true,-20) end
sample(19,false,-20)
for at=20,38,2 do sample(at,true,-20) end
assert(saved==nil and state.levelBiasSaved.pitch==2)
for at=42,60,2 do sample(at,true,at-52) end
assert(saved==nil)
sample(62,true,10)
assert(saved.pitch==0 and saved.roll==4 and state.levelBiasSaved.pitch==0)
''')

    def test_failed_calibration_writes_retry_at_the_existing_cadence(self):
        lua, _ = support.native_runtime()
        lua.globals().package.path = str(project.ROOT / "source/core/?.lua")
        project.register_source_module_aliases(lua)
        lua.execute(r'''
local Learning=require("avionics.flight.learning")
local state=Learning.new()
local levelWrites,hoverWrites=0,0
state:configureLevelMemory({writeJson=function()
    levelWrites=levelWrites+1
    if levelWrites==1 then return false,"disk full" end
    return true
end})
local trim={roll=5,pitch=-2}
state:rememberLevelBias(trim,10)
assert(state.levelBias.roll==5 and state.levelBiasSaved==nil)
state:rememberLevelBias(trim,11,true)
assert(levelWrites==1)
state:rememberLevelBias(trim,70)
assert(levelWrites==2 and state.levelBiasSaved.roll==5 and state.levelBiasSaved.at==70)
state:rememberLevelBias(trim,130)
assert(levelWrites==2)
state:configureHoverMemory({writeJson=function()
    hoverWrites=hoverWrites+1
    if hoverWrites==1 then error("disk unavailable") end
    return true
end})
local vessel={altitude=200,verticalSpeed=0}
local pid={g={ki=.1},i=.5}
local function sample(at) state:rememberHoverOffset(vessel,"READY",200,1,1,at,pid) end
sample(10);sample(25);sample(26)
assert(hoverWrites==1 and state.hoverSavedAt==nil)
assert(math.abs(state:learnedHoverOffset(200)-.05)<1e-10)
sample(55)
assert(hoverWrites==2 and state.hoverSavedAt==55)
''')

    def test_existing_control_and_replay_traces_are_preserved(self):
        # Compare the three characterization traces with the golden baseline. Each
        # trace function runs its scenarios once per test process and is shared with
        # the test that owns its behavioural assertions, so nothing is flown twice.
        # Values are round-tripped through JSON so they compare as the baseline stores
        # them (Lua return tuples become lists).
        produced={'flight-model/scenarios.json':closed_loop_trace(),
                  'flight-model/longitudinal.json':longitudinal_trace(),
                  'recording-replay/trace.json':recorded_replay_trace()}
        baseline=json.loads((project.ROOT/'tests/fixtures/control-stage-baseline.json').read_bytes())
        def compare(expected,actual,path):
            if isinstance(expected,dict):
                self.assertEqual(set(expected),set(actual),path)
                for key in expected:compare(expected[key],actual[key],path+'.'+key)
            elif isinstance(expected,list):
                self.assertEqual(len(expected),len(actual),path)
                for i,(a,b) in enumerate(zip(expected,actual)):compare(a,b,path+'['+str(i)+']')
            elif isinstance(expected,(int,float)) and not isinstance(expected,bool):
                self.assertTrue(math.isclose(expected,actual,rel_tol=1e-10,abs_tol=1e-8),
                                path+': '+str(expected)+' != '+str(actual))
            else:self.assertEqual(expected,actual,path)
        self.assertEqual(set(baseline['traces']),set(produced))
        for name,expected in baseline['traces'].items():
            compare(expected,json.loads(json.dumps(produced[name])),name)


# ======================================================================
# From test_leveling_boost: Large-tilt leveling boost, the tilt warning and RESET LEVELING, run against the current Flight module.
# ======================================================================
import json
import unittest

import project
from tests import test_state as persistence
from tests import test_state as modes
from tests.test_builder import table

LEVELING_HARNESS = r'''
local function nodes(heights)
 local result={}
 for _,q in ipairs({"FL","FR","BL","BR"}) do
  result[q]={lastSeen=10,altitude={sensorWorldY=heights[q]},
   providers={probe={controlRole="fine",maxTarget=1000},vent={controlRole="bulk",gasType="steam",maxTarget=2000,minimumNonzeroTarget=1}}}
 end
 return result
end
-- Roll is (FL+BL-FR-BR)/4 blocks: the left side sits `roll` blocks above the right.
function leveled(seconds,roll,boostMax,standalone)
 local io,f=setup()
 f.config.level_boost_max=boostMax
 if not standalone then f.systems.run={phase="READY",airborne=true} end
 io.nodes=nodes({FL=160+roll,BL=160+roll,FR=160-roll,BR=160-roll})
 io.nodeFresh=function() return true end
 local baseline={FL={probe=100},FR={probe=100},BL={probe=100},BR={probe=100}}
 local now=10
 for _=1,seconds do
  now=now+1
  for _,q in ipairs({"FL","FR","BL","BR"}) do io.nodes[q].lastSeen=now end
  assert(f:updateTrim(io,baseline,1,1,now))
 end
 return io,f,now
end
'''


class LevelingBoostTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        persistence.PersistenceTests.setUpClass()
        cls.config = json.loads((project.ROOT / "source/core/avionics/config.json").read_bytes())

    def run_case(self, body):
        lua = persistence.PersistenceTests().runtime(False)
        lua.globals().CONFIG = table(lua, self.config)
        lua.execute(modes.fixture_source() + "\n" + LEVELING_HARNESS + body)

    def test_systems_pause_waits_for_all_releases_and_survives_core_reload(self):
        self.run_case(r"""
local io,f=setup()
local Flight=require("avionics.flight")
Flight.assemblyGate=function() return true end
Flight.chamberStoredGas=function() return 100 end
local saved
f.storage={writeJson=function(_,value) saved=value;return true end}
local run={uuid="ship",phase="READY",airborne=true,boots={},currentTargets={}}
f.systems.run=run
f.config.hover_capture_seconds=1
io.config.thrust.enabled=false
f.controls={targets={}}
io.nodes={}
io.vessel={valid=true,uuid="ship",at=10,altitude=160,forwardSpeed=0,verticalSpeed=0}
io.nodeFresh=function() return true end
io.sendSystemsStop=function(_,q,zero)
    assert(not zero,"pause must retain main lift")
    io.nodes[q].systemsStage=nil
    io.nodes[q].armed=false
    return true
end
for id,q in ipairs({"FL","FR","BL","BR"}) do
    io.nodes[q]={id=id,boot=q,statusSeq=1,armed=true,systemsStage="control",
        bindingFingerprintValid=true,bindingFingerprint=q,providers={steam={
            present=true,targetValid=true,targetAmount=100,signalValid=true,signalStrength=15}}}
    run.boots[q]=q;run.currentTargets[q]={steam=100}
end
assert(f:requestSystemsPause(io,10))
local function step(now,spread)
    io.vessel.at=now
    f.leveling.trimStatus={levelIndicated=not spread or spread<=.5,levelSpreadBlocks=spread,levelToleranceBlocks=.5}
    f.leveling.levelRates={at=now,pitch=0,roll=0}
    return f:updateSystemsPause(io,now)
end
assert(not step(8.8) and f.systemsPauseJob.reason=="WAITING FOR TRIM TELEMETRY")
assert(not step(9,1.001) and f.systemsPauseJob.reason=="LEVEL SPREAD 1.001 B / MAX 1.000 B")
assert(not step(9.2,.675) and f.systemsPauseJob.reason=="CONFIRMING STEADY HOVER")
io.vessel.verticalSpeed=0.1
assert(not step(9.5,1) and f.systemsPauseJob.reason=="WAITING FOR VERTICAL SPEED")
io.vessel.verticalSpeed=0
assert(f.systemsPauseJob.deadline==130)
f.systemsPauseJob.deadline=10
assert(not step(10) and not f.systemsPauseJob and f.systems.run==run)
assert(f.systemsPauseTimeout.reason=="PAUSE TIMED OUT: WAITING FOR VERTICAL SPEED")
assert(f:requestSystemsPause(io,10) and not f.systemsPauseTimeout)
assert(not step(10,1) and f.systemsPauseJob.reason=="CONFIRMING STEADY HOVER")
assert(step(11,1) and not saved and f.systems.run==run)
assert(f.systemsPauseJob.reason=="VERIFYING RETAINED LIFT")
for _,q in ipairs({"FL","FR","BL"}) do io.nodes[q].statusSeq=2 end
assert(step(12) and not saved)
io.nodes.BR.statusSeq=2
assert(step(13) and saved.active and saved.paused and not f.systems.run)
local restarted=Flight.new(CONFIG)
restarted.storage={readJson=function() return saved end,
    writeJson=function(_,value) saved=value;return true end}
assert(restarted:systemsIntent() and restarted.systemsPaused)
restarted.startSystems=function() error("paused systems must not auto-resume") end
restarted:autoResumeSystems(io,14)
assert(restarted:verifySystemsPause(io,14,restarted.systemsPaused))
io.nodes.BR.providers.steam.targetAmount=99
assert(not restarted:verifySystemsPause(io,14,restarted.systemsPaused))
io.nodes.BR.providers.steam.targetAmount=100
restarted.systemsAirborneAtStart=function() return true end
restarted.systemsPreflight=function() return {} end
restarted.startSystemsAirborne=function(self,live)
    assert(live.nodes.BR.providers.steam.targetAmount==100)
    self.systems.run={phase="READY"}
    return true
end
assert(restarted:resumePausedSystems(io,14))
assert(not restarted.systemsPaused and not saved.paused and saved.active)
""")

    def test_large_pitch_error_builds_bias_early_and_pauses_when_bow_moves(self):
        self.run_case(r"""
local io,f=setup()
f.systems.run={phase="READY",airborne=true}
io.nodeFresh=function() return true end
local baseline={FL={probe=100},FR={probe=100},BL={probe=100},BR={probe=100}}
local function step(now,pitch)
    io.nodes=nodes({FL=160+pitch,FR=160+pitch,BL=160-pitch,BR=160-pitch})
    for _,q in ipairs({"FL","FR","BL","BR"}) do io.nodes[q].lastSeen=now end
    assert(f:updateTrim(io,baseline,1,1,now))
    return f.leveling.coarseSteamTrimIntegral.pitch
end
for now=11,14 do assert(step(now,10)==0) end
local bias=step(15,10)
assert(bias==-24,"large steady error should use the shorter dwell and respect the slew cap")
assert(step(16,9)==bias,"bow motion should pause bias growth")
assert(step(17,1)==bias,"keep the existing bias on approach to level")
assert(step(18,-1)==bias,"crossing level should not immediately reverse the bias")
""")

    def test_shared_steam_trim_keeps_fast_feedback_separate_from_slow_bias(self):
        self.run_case(r"""
local io,f=setup()
f.systems.run={phase="MAIN_LIFT",airborne=true}
io.nodeFresh=function() return true end
local baseline={FL={probe=100},FR={probe=100},BL={probe=100},BR={probe=100}}
local function step(now,pitch)
    io.nodes=nodes({FL=160+pitch,FR=160+pitch,BL=160-pitch,BR=160-pitch})
    for _,q in ipairs({"FL","FR","BL","BR"}) do io.nodes[q].lastSeen=now end
    assert(f:updateTrim(io,baseline,1,1,now))
    return f.leveling.coarseSteamTrim.pitch
end
assert(step(11,10)==-96)
for now=12,23 do step(now,10) end
assert(f.leveling.coarseSteamTrim.pitch==-96)
assert(f.leveling.coarseSteamTrimIntegral.pitch==0)
assert(step(24,1)>0,"pitch-rate feedback should unload the nose-down command on recovery")
f.systems.run.phase="READY"
for now=25,30 do step(now,1) end
assert(f.leveling.coarseSteamTrimIntegral.pitch==0)
for now=31,65 do step(now,1) end
local bias=f.leveling.coarseSteamTrimIntegral.pitch
assert(bias < -32,"a sustained imbalance needs more than a few cubic metres of bias")
step(66,-1)
assert(f.leveling.coarseSteamTrimIntegral.pitch==bias,"rotation must pause slow trim")
step(75,-1)
assert(f.leveling.coarseSteamTrimIntegral.pitch==bias,"a sample gap must clear the dwell")
for _,q in ipairs({"FL","FR","BL","BR"}) do assert(f.leveling.trim[q]==0) end
local path
f:configureLevelMemory({readJson=function(name) path=name;return nil end})
assert(path=="/avionics/data/steam-level-bias.json")
""")

    def test_vertical_drag_trim_redistributes_steam_without_learning_transit_pitch(self):
        self.run_case(r"""
local io,f=setup()
f.systems.run={phase="READY",airborne=true}
io.nodeFresh=function() return true end
local quads={"FL","FR","BL","BR"}
io.nodes=nodes({FL=161.15,FR=161.15,BL=158.85,BR=158.85})
local baseline={}
for i,q in ipairs(quads) do
    local providers=io.nodes[q].providers
    providers.probe={controlRole="fine",gasType="default",gasTypeValid=true}
    providers.vent=nil
    baseline[q]={probe=100}
    for j=1,i do
        local name="vent"..j
        providers[name]={controlRole="bulk",gasType="steam",gasTypeValid=true,present=true,
            writable=true,targetValid=true,signalValid=true,signalStrength=15,attachedValid=true,attached=true,
            maxTarget=2000,minimumNonzeroTarget=50}
        baseline[q][name]=1200/i
    end
end
local function step(now,speed,age,capacity)
    io.vessel.valid=true
    io.vessel.at=now-age
    io.vessel.verticalSpeed=speed
    for _,q in ipairs(quads) do io.nodes[q].lastSeen=now end
    assert(f:updateTrim(io,baseline,1,1,now))
    local maps,applied=f:applyCoarseSteamTrim(io,baseline,{rawPerQuadrantMaximum=capacity},now)
    local front,total=0,0
    for i,q in ipairs(quads) do
        assert(maps[q].probe==baseline[q].probe)
        for _,delta in pairs(applied[q]) do
            total=total+delta
            if i<=2 then front=front+delta end
        end
    end
    assert(total==0)
    return front
end
local hover=step(10,0,0)
assert(step(11,2.2,0)==hover-80)
assert(step(12,-2.2,0)==hover+80)
assert(step(13,0.2,0)==hover)
assert(step(14,3,100)==hover,"discard stale speed")
for now=15,40 do step(now,2.2,0) end
assert(f.leveling.coarseSteamTrimIntegral.pitch==0 and f.leveling.steamBiasApplied.pitch==0)
assert(step(41,0,0)==hover,"leave no drag trim in the hover output")
assert(step(42,-30,0)==hover+128,"bound the drag correction")
local capped=step(43,-30,0,2000)
assert(capped>0 and capped<hover+128 and f.leveling.trimStatus.coarseSteamTrimLimited)
""")

    def test_retired_trial_options_do_not_change_systems_trim(self):
        self.run_case(r"""
CONFIG.altitude_control.fine_steam_trim_enabled=false
CONFIG.altitude_control.fine_pitch_trim_trial=false
local _,f=leveled(20,2,10)
assert(f.leveling.trimStatus.reason=="STEAM TRIM ACTIVE")
local path
f:configureLevelMemory({readJson=function(name) path=name;return nil end})
assert(path=="/avionics/data/steam-level-bias.json")
""")

    def test_shared_steam_allocator_pairs_single_digit_requests_and_respects_headroom(self):
        self.run_case(r"""
local io,f=setup()
f.systems.run={phase="READY",airborne=true}
io.nodeFresh=function() return true end
io.nodes=nodes({FL=160,FR=160,BL=160,BR=160})
local baseline={}
for _,q in ipairs({"FL","FR","BL","BR"}) do
    local node=io.nodes[q]
    node.providers.probe.gasType="default";node.providers.probe.gasTypeValid=true
    node.providers.vent=nil
    local values={probe=100};baseline[q]=values
    for i=1,32 do
        local name="vent"..i
        values[name]=1000
        node.providers[name]={controlRole="bulk",gasType="steam",gasTypeValid=true,present=true,
            writable=true,targetValid=true,signalValid=true,signalStrength=15,attachedValid=true,attached=true,
            maxTarget=2000,minimumNonzeroTarget=50}
    end
end
f.leveling.trimStatus={}
f.leveling.coarseSteamTrim={roll=0,pitch=3}
local maps,applied=f:applyCoarseSteamTrim(io,baseline,{rawPerQuadrantMaximum=50000},10)
for _,q in ipairs({"FL","FR","BL","BR"}) do
    local count,total=0,0
    for _,step in pairs(applied[q]) do
        if step~=0 then count=count+1 end
        assert(math.abs(step)<=1)
        total=total+step
    end
    assert(count==3 and total==((q=="FL" or q=="FR") and 3 or -3))
    assert(maps[q].probe==100 and baseline[q].vent1==1000)
end
local _,bounded=f:applyCoarseSteamTrim(io,baseline,{rawPerQuadrantMaximum=48153},10)
for _,q in ipairs({"FL","FR","BL","BR"}) do
    local total=0
    for _,step in pairs(bounded[q]) do total=total+step end
    assert(total==((q=="FL" or q=="FR") and 2 or -2))
end
assert(f.leveling.trimStatus.authorityLimited)
""")

    def test_large_tilt_builds_steam_leveling_faster(self):
        self.run_case(r"""
local _,plain=leveled(60,2,1,true)
local _,boosted=leveled(60,2,10,true)
local a,b=math.abs(plain.leveling.coarseSteamTrim.roll),math.abs(boosted.leveling.coarseSteamTrim.roll)
assert(a>0 and b>3*a,"boosted "..b.." against plain "..a)
assert(boosted.leveling.trimStatus.rollBoost==4,"2 blocks over a 0.5-block start gives 4x: "..tostring(boosted.leveling.trimStatus.rollBoost))
assert(boosted.leveling.trimStatus.pitchBoost==1,"pitch stays level")
local _,small=leveled(60,0.3,10,true)
assert(small.leveling.trimStatus.rollBoost==1,"tilt inside the start keeps the base rate")
""")

    def test_tilt_warning_after_two_minutes(self):
        self.run_case(r"""
local _,f=leveled(110,2,10)
assert(f.leveling.trimStatus.levelingWarning==nil)
_,f=leveled(125,2,10)
assert(f.leveling.trimStatus.levelingWarning=="TILT UNCORRECTED 2 MIN: CHECK LOAD OR LEVEL VESSEL",tostring(f.leveling.trimStatus.levelingWarning))
""")

    def test_force_level_boosts_both_axes_and_tapers_at_capture(self):
        self.run_case(r"""
local function correction(axis,spread,force)
 local io,f,now=leveled(1,0,10)
 local run=f.systems.run
 run.forceLevel=force
 f.leveling.levelRates=nil
 for _,q in ipairs({"FL","FR","BL","BR"}) do
  local high=axis=="roll" and q:sub(2)=="L" or axis=="pitch" and q:sub(1,1)=="F"
  io.nodes[q].altitude.sensorWorldY=160+(high and spread or 0)
 end
 assert(f:updateTrim(io,{},1,1,now))
 return math.abs(f.leveling.coarseSteamTrim[axis])
end
for _,axis in ipairs({"roll","pitch"}) do
 for _,spread in ipairs({1,1.5,2,4,19,20}) do
  local regular=correction(axis,spread,false)
  local forced=correction(axis,spread,true)
  assert(math.abs(forced-math.min(96,regular*(1+0.5*math.min(1,spread-1))))<.0001)
 end
 for _,spread in ipairs({21,30,40,50,92.35}) do
  assert(correction(axis,spread,false)==96)
  assert(math.abs(correction(axis,spread,true)-96*(1+math.min(1,(spread-20)/20)))<.001)
 end
end
""")

    def test_extreme_balance(self):
        self.run_case(r"""
local io,f,now=leveled(1,0,10)
local s=f.systems.run
s.target=225
s.currentTargets={}
io.vessel={altitude=160,verticalSpeed=0}
f.systemsControlTargets=function() return {normal=true} end
f.systemsAcquisitionControl=function() return 1.02 end
local amounts={FL=1805,FR=1405,BL=905,BR=705}
local function step(t,spread)
 for q,node in pairs(io.nodes) do
  node.lastSeen=t
  node.altitude.sensorWorldY=q:sub(1,1)=="F" and 160+spread or 160
  node.balloon={gasMixValid=true,gasMixAmount=amounts[q]}
 end
 return assert(f:systemsHoldTargets(io,s,1,1,t,1))
end
for q,n in pairs(amounts) do s.currentTargets[q]={vent=n-5,probe=5} end
assert(f:resetLeveling(io,now))
local maps=step(now+1,92)
for q in pairs(amounts) do
 assert(maps[q].vent==1200 and maps[q].probe==5)
 s.currentTargets[q]=maps[q]
 amounts[q]=1205
end
assert(s.balance and not s.forceLevelY and s.target==225)
f.config.minimum_world_y=0;f.config.altitude_ceiling=280
f.vertical.systemsHoverFeedForward=function() return {targetSupportRatio=1} end
assert(step(now+2,43).normal and not s.balance and s.forceLevelY==200)
assert(f.leveling.coarseSteamTrim.pitch>0,"brake rapid nose-down motion immediately")
assert(step(now+3,12).normal and s.forceLevel and not s.forceLevelY)
assert(step(now+4,1).normal and s.forceLevel and f.leveling.trimStatus.stableSeconds==0)
assert(step(now+5,1).normal and s.forceLevel and f.leveling.trimStatus.stableSeconds==1)
assert(step(now+5,1).normal and s.forceLevel and f.leveling.trimStatus.stableSeconds==1)
assert(step(now+6,1.1).normal and s.forceLevel and f.leveling.trimStatus.stableSeconds==0)
assert(step(now+7,0.9).normal and s.forceLevel)
assert(step(now+8,0.2).normal and s.forceLevel and f.leveling.trimStatus.stableSeconds==0)
assert(step(now+9,0.2).normal and s.forceLevel)
assert(step(now+10,0.2).normal and not s.forceLevel and s.target==225)
assert(f:resetLeveling(io,now+11))
amounts.FL=1805;amounts.BR=605
assert(step(now+12,60).BL.vent==1200)
s.cancelLevel=true
assert(step(now+13,60).normal and not s.balance and not s.forceLevel)
""")

    def test_coarse_level_override_and_cancel(self):
        self.run_case(r"""
local io,f,now=leveled(1,0,10)
local s=f.systems.run
s.target=225
io.vessel={altitude=160,verticalSpeed=0}
f.config.minimum_world_y=0;f.config.altitude_ceiling=280
f.systemsAcquisitionControl=function(self,io,run) return run.forceLevelY and 1.02 or 1.04 end
f.systemsControlTargets=function(self,io,run,dt,ratio)return {ratio=ratio} end
f.vertical.systemsHoverFeedForward=function()return {targetSupportRatio=1} end
local function step(spread,t)
 for _,q in ipairs({"FL","FR","BL","BR"}) do
  io.nodes[q].altitude.sensorWorldY=q:sub(1,1)=="F" and 160+spread or 160
  io.nodes[q].lastSeen=t
 end
 return f:systemsHoldTargets(io,s,1,1,t,1).ratio
end
assert(f:resetLeveling(io,now))
assert(step(92.35,now+1)==1.02 and s.forceLevelY==200 and s.target==225)
assert(step(20,now+2)==1 and not s.forceLevelY and s.forceLevel)
assert(step(1,now+3)==1 and s.forceLevel and f.leveling.trimStatus.stableSeconds==0)
assert(step(1,now+3.5)==1 and s.forceLevel)
assert(step(1,now+4)==1 and s.forceLevel)
assert(step(1,now+5)==1.04 and not s.forceLevel and s.target==225)
assert(f:resetLeveling(io,now+6))
assert(step(40,now+7)==1.02)
assert(f:request(io,{type="level_cancel"},now+7))
assert(step(39,now+8)==1.04 and not s.forceLevel and not s.forceLevelY and s.target==225)
assert(not f:request(io,{type="level_cancel"},now+8))
""")

    def test_reset_leveling_targets_zero_even_with_saved_bias(self):
        self.run_case(r"""
local io,f,now=leveled(60,2,10)
assert(math.abs(f.leveling.coarseSteamTrimIntegral.roll)>1)
local saved={roll=5,pitch=-2}
f.learning.levelBiasSaved=saved
local applied=f.leveling.steamBiasApplied.roll
assert(applied~=0)
local ok,why=f:resetLeveling(io,now)
assert(ok and why=="FORCE LEVEL ACTIVE" and f.systems.run.forceLevel,tostring(why))
assert(f.leveling.coarseSteamTrimIntegral.roll==0 and f.leveling.coarseSteamTrimIntegral.pitch==0)
assert(f.leveling.rollTrim.i==0 and f.leveling.pitchTrim.i==0)
assert(f.leveling.steamBiasApplied.roll==applied,"the applied split moves at the slew rate")
assert(f.learning.levelBiasSaved==saved)
local s=f.systems.run
s.target=225
io.vessel={altitude=160,verticalSpeed=0}
local calls=0
f.vertical.systemsHoverFeedForward=function()return {targetSupportRatio=1} end
f.systemsAcquisitionControl=function() calls=calls+1;return 1.03 end
f.systemsControlTargets=function(self,io,run,dt,ratio)return {ratio=ratio} end
assert(f:systemsHoldTargets(io,s,1,1,now,1).ratio==1 and calls==0 and s.forceLevel)
for _,q in ipairs({"FL","FR","BL","BR"}) do
 io.nodes[q].altitude.sensorWorldY=q:sub(1,1)=="F" and 161 or 160
 io.nodes[q].lastSeen=now+1
end
assert(f:systemsHoldTargets(io,s,1,1,now+1,1).ratio==1 and s.forceLevel)
for _,node in pairs(io.nodes) do node.lastSeen=now+2 end
assert(f:systemsHoldTargets(io,s,1,1,now+2,1).ratio==1 and s.forceLevel)
for _,node in pairs(io.nodes) do node.lastSeen=now+3 end
assert(f:systemsHoldTargets(io,s,1,1,now+3,1).ratio==1.03)
assert(calls==1 and not s.forceLevel and s.target==225 and f.learning.levelBiasSaved==saved)
f.systems.run.phase="MAIN_LIFT"
ok,why=f:resetLeveling(io,now)
assert(not ok and why=="LEVEL VESSEL NEEDS START SYSTEMS READY")
""")


# ======================================================================
# From test_recovery: Current control/source selection and supervision boundaries with explicit dependencies.
# ======================================================================
import json
import unittest
import project
from tests import test_state as persistence
from tests import test_state as modes
from tests.test_builder import table

class RecoveryTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        persistence.PersistenceTests.setUpClass()
        cls.config=json.loads((project.ROOT/'source/core/avionics/config.json').read_bytes())

    def runtime(self):
        lua=persistence.PersistenceTests().runtime(False)
        lua.globals().CONFIG=table(lua,self.config)
        return lua

    def test_fill_rate_survives_missing_output_and_efficiency_telemetry(self):
        """Volume motion remains observable while supply diagnostics are unavailable."""
        self.runtime().execute(r"""
local f=require('avionics.flight').new(CONFIG)
local io={config=CONFIG,nodes={},vessel={mass=100,altitude=160,verticalSpeed=0,
 environment={airPressure=.5,gravity={y=-11}}}}
local s={phase='READY',target=160}
for _,q in ipairs({'FL','FR','BL','BR'}) do
 io.nodes[q]={steamCount=1,providers={bulk={controlRole='bulk'}},balloon={
  liftValid=true,lift=50,filledVolumeValid=true,filledVolume=100,
  capacityValid=true,capacity=1000}}
end
f:observeSystemsDynamics(io,s,10)
for _,q in ipairs({'FL','FR','BL','BR'}) do io.nodes[q].balloon.filledVolume=120 end
f:observeSystemsDynamics(io,s,12)
assert(not s.dynamics.outputsValid and not s.dynamics.efficienciesValid)
for _,q in ipairs({'FL','FR','BL','BR'}) do assert(s.dynamics.quadrants[q].fillRate==10) end
f:observeSystemsDynamics(io,s,12)
for _,q in ipairs({'FL','FR','BL','BR'}) do assert(s.dynamics.quadrants[q].fillRate==nil) end
""")

    def test_ack_and_active_trim_share_biased_pitch_and_roll_deadbands(self):
        """ACK observation and active trim feed identical measurements into their PIDs."""
        self.runtime().execute(r"""
local Flight=require('avionics.flight')
for _,bias in ipairs({-.6,0,.6}) do
 local f=Flight.new(CONFIG)
 f.config.manual_fore_aft_trim_blocks=bias;f.config.trim_deadband_blocks=.2
 local io={config=CONFIG,nodes={},nodeFresh=function()return true end,
  vessel={altitude=160,verticalSpeed=0}}
 local baseline={}
 for _,q in ipairs({'FL','FR','BL','BR'}) do
  local fore=q=='FL' or q=='FR'
  local port=q=='FL' or q=='BL'
  io.nodes[q]={lastSeen=10,altitude={sensorWorldY=160+(fore and bias/2 or -bias/2)+(port and .04 or -.04)},
   providers={probe={controlRole='fine',maxTarget=1000}}}
  baseline[q]={probe=100}
 end
 assert(f:updateTrim(io,baseline,.5,.5,10))
 local roll,pitch=f.leveling.rollTrim.previous,f.leveling.pitchTrim.previous
 assert(roll==0 and math.abs(pitch-bias/2)<1e-9)
 f:observeSystemsPidAfterAck(io,{lastPidAt=10},10.5)
 assert(f.leveling.rollTrim.previous==roll and f.leveling.pitchTrim.previous==pitch)
end
""")

    def test_config_merge_keeps_disk_edits_zero_false_and_failed_write(self):
        self.runtime().execute(r"""
local p='/avionics/config.json'
CONFIG.cockpit.manual_yaw_sensitivity_percent=77
CONFIG.thrust.direct_max_request=.25
CONFIG.cockpit.input_stale_seconds=7
CONFIG.cockpit.maximum_input_gap_seconds=9
FILES[p]=textutils.serializeJSON(CONFIG)
local memory=textutils.unserializeJSON(FILES[p]);memory.cockpit.manual_yaw_sensitivity_percent=50
local ok,why,differed=Modules.Storage.saveConfigChanges(p,memory,{
 {path={'altitude_control','level_damping_gain'},value=0},
 {path={'thrust','manual_acceleration_enabled'},value=false}})
assert(ok,why);assert(differed)
local saved=textutils.unserializeJSON(FILES[p])
assert(saved.cockpit.manual_yaw_sensitivity_percent==77 and saved.altitude_control.level_damping_gain==0)
assert(saved.thrust.manual_acceleration_enabled==false)
assert(saved.thrust.direct_max_request==nil and saved.thrust.primary_max_rpm==256)
assert(saved.cockpit.input_stale_seconds==7 and saved.cockpit.maximum_input_gap_seconds==9)
local old=FILES[p]
assert(not Modules.Storage.saveConfigChanges(p,saved,{{path={'altitude_control','max_vertical_speed'},value=99}}))
assert(FILES[p]==old)
FAIL='write';FAILPATH=p..'.tmp'
assert(not Modules.Storage.saveConfigChanges(p,saved,{{path={'altitude_control','level_damping_gain'},value=1}}))
assert(FILES[p]==old)
""")

    def test_heading_center_hold_interruption_and_duplicate_samples(self):
        lua=self.runtime()
        lua.execute(modes.fixture_source()+r"""
local io,f,p,clock=setup();selected(io,f,p,clock)
local function update(t,both)
 sample(io,clock,t);io.inputs.raw.left_press=both and 15 or 0;io.inputs.raw.right_press=both and 15 or 0
 io.vessel.heading=45;f.controls:update(io,t)
end
for tick=0,14 do update(10+tick*.1,true) end
assert(f.controls.targets.heading==120)
update(11.4,true);assert(f.controls.targets.heading==120)
update(11.5,true);assert(f.controls.targets.heading==120)
update(11.6,true);assert(f.controls.targets.heading==45 and f.controls.centreLatch)
update(11.7,false);f.controls.targets.heading=120
for tick=0,8 do update(11.8+tick*.1,true) end
update(12.7,false)
for tick=0,14 do update(12.8+tick*.1,true) end
assert(f.controls.targets.heading==120,'interrupted hold starts a new interval')
update(14.4,true);assert(f.controls.targets.heading==45)
""")

    def test_held_heading_rounds_to_whole_degrees_when_enabled(self):
        lua=self.runtime()
        lua.execute(modes.fixture_source()+r"""
local function hold(rounding)
 local io,f,p,clock=setup();selected(io,f,p,clock)
 io.config.cockpit.heading_hold_rounding=rounding
 f.controls.targets.heading=120.3
 local seen={}
 for tick=1,21 do
  sample(io,clock,10+tick*.1);io.inputs.raw.right_press=15;io.inputs.raw.left_press=0
  f.controls:update(io,10+tick*.1);seen[#seen+1]=f.controls.targets.heading
 end
 return seen
end
local function whole(v) return math.abs(v-math.floor(v+.5))<1e-9 end
local on=hold(1)
-- The tap keeps its exact step; the held advance rounds and steps through whole degrees.
assert(math.abs(on[1]-121.3)<1e-9,on[1])
assert(on[#on]>125 and whole(on[#on]),on[#on])
for i=2,#on do assert(on[i]>=on[i-1]-1e-9,'held rounding only advances') end
for i=2,#on do if math.abs(on[i]-121.3)>1e-9 then assert(whole(on[i]),on[i]) end end
local off=hold(0)
assert(math.abs(off[1]-121.3)<1e-9)
for i=1,#off do assert(math.abs((off[i]-.3)-math.floor(off[i]-.3+.5))<1e-9,off[i]) end
-- The same rate either way: rounding shows the nearest whole degree of the exact heading.
assert(math.abs(on[#on]-off[#off])<=.5,on[#on]..' '..off[#off])
""")

    def test_pressure_selection_finite_hold_and_session_preference(self):
        source=(project.ROOT/'source/core/avionics/vessel_sources.lua').read_text()
        start=source.index('    local sablePressure=')
        end=source.index('    if gravity then',start)
        lua=self.runtime()
        lua.execute("function finite(v)return type(v)=='number' and v==v and math.abs(v)<math.huge end\nfunction choose(io,environment,pressure,now,y) local v={altitude=y};"+source[start:end]+";return environment end")
        lua.execute(r"""
local io={};local env=choose(io,{airPressure=.5},.2,10,250)
assert(env.airPressure==.5 and env.airPressureSource=='SABLE AERO')
env=choose(io,{},.2,20,251);assert(env.airPressureSource=='SABLE AERO (HELD)')
env=choose(io,{},.49,21,251);assert(env.airPressureSource=='ALTITUDE SENSOR')
env=choose(io,{},.2,41,251);assert(env.airPressureSource=='ALTITUDE SENSOR')
choose(io,{airPressure=.5},.2,50,250)
env=choose(io,{},.2,51,254);assert(env.airPressureSource=='ALTITUDE SENSOR')
io.pressurePreference='ALTITUDE SENSOR'
env=choose(io,{airPressure=.5},.2,52,250);assert(env.airPressureSource=='ALTITUDE SENSOR (PREFERRED)')
io={};env=choose(io,{airPressure=0/0},nil,10,250);assert(env.airPressure==nil)
""")

    def test_physics_monitor_dwell_alternate_and_invalid_measurement(self):
        self.runtime().execute(r"""
local monitor=require('avionics.physics_monitor').new()
local io={vessel={environment={airPressure=.2,airPressureSource='SABLE AERO',airPressureSensor=1,
 airPressureSable=.2,gravity={y=-11}}}}
local run={phase='READY',dynamics={actualRatio=.2,verticalAcceleration=0}}
local f={activeSystemsRun=function() return run end}
monitor:update(io,f,10);monitor:update(io,f,14.9);assert(not io.pressurePreference)
monitor:update(io,f,15);assert(io.pressurePreference=='ALTITUDE SENSOR')
io.pressurePreference=nil;run.dynamics.actualRatio=0/0
monitor:update(io,f,16);assert(not monitor.badSince and not io.pressurePreference)
""")

    def test_state_failover_grace_backlog_and_handback(self):
        source=(project.ROOT/'source/core/avionics/main.lua').read_text()
        notes=project.builder_module().source_notes
        frame=next(f for f in notes.functions(source) if f['name']=='io.stateFailoverCheck')
        block=source[frame['start']:frame['end']]
        # The worker-start/stop dependencies are observed; scheduling logic is maintained code.
        lua=self.runtime()
        lua.execute(r"""
io={stateLink={lastFrameAt=0}};bootAt=0;BOOT_GRACE=15;FAILOVER_AFTER=5;RECOVER_AFTER=5
failover={active=false};starts=0;stops=0
function coreLog()end
function startLocal(now,age) starts=starts+1;failover.active=true end
function stopLocal(now) stops=stops+1;failover.active=false end
""")
        lua.execute('io.stateFailoverCheck='+block)
        lua.execute(r"""
io.stateFailoverCheck(14.9);assert(starts==0)
io.eventLagSeconds=3;io.stateFailoverCheck(15);assert(starts==0)
io.eventLagSeconds=0;io.stateFailoverCheck(16);assert(starts==1)
for now=17,21 do io.stateLink.lastFrameAt=now;io.stateFailoverCheck(now) end
assert(stops==0)
io.stateLink.lastFrameAt=22;io.stateFailoverCheck(22);assert(stops==1)
failover.active=true;failover.flaps=2;failover.recoveringSince=nil
for now=30,49 do io.stateLink.lastFrameAt=now;io.stateFailoverCheck(now) end
assert(stops==1)
io.stateLink.lastFrameAt=50;io.stateFailoverCheck(50);assert(stops==2)
""")

    def test_low_pressure_altitude_bands_and_warning_precedence(self):
        source=project.source_files()['packages/heading/main/main.lua'].decode()
        start=source.index('local lowPressureActive=false')
        frame=next(f for f in project.builder_module().source_notes.functions(source) if f['name']=='altitudeHoldIndicator')
        lua=self.runtime()
        lua.execute("function sensorValid(v)return type(v.altitude)=='number' end\nRAW='READY';function altitudeHoldIndicatorRaw() return RAW,'white' end\nCLOCK=0;os.clock=function() return CLOCK end\n"+source[start:frame['end']]+"\nindicator=altitudeHoldIndicator")
        lua.execute(r"""
local s={vessel={altitude=284.9}}
local label,color=indicator(s,false)
assert(label=='----' and color=='gray')
s.vessel.sourceMode='PRIMARY'
label,color=indicator(s,false)
assert(label=='SBLE' and color=='gray')
s.vessel.sourceMode='FALLBACK'
label,color=indicator(s,false)
assert(label=='PRHP' and color=='yellow')
s.vessel.altitude=285;local text,tone=indicator(s,false);assert(text=='LOW PRESS' and tone=='yellow')
s.vessel.altitude=284;assert(indicator(s,false)=='LOW PRESS')
s.vessel.altitude=283.9;assert(indicator(s,false)=='PRHP')
s.vessel.altitude=304.9;CLOCK=1;text,tone=indicator(s,false);assert(text=='LOW PRESS' and tone=='yellow')
s.vessel.altitude=305;CLOCK=0;text,tone=indicator(s,false);assert(text=='LOW PRESS' and tone=='red')
CLOCK=1;assert(indicator(s,false)=='DESCEND')
RAW='ABORTED';assert(indicator(s,false)=='ABORTED')
RAW='READY';assert(indicator(s,true)=='READY')
""")

    def test_closed_vent_still_reports_boiler_efficiency(self):
        lua=self.runtime()
        hardware=(project.ROOT/'source/library/packages/common/chamber-hardware.lua').read_bytes()
        lua.globals().Hardware=lua.execute(hardware.decode())
        lua.execute(r"""
local read=0
local api={hasType=function()return true end,getMethods=function()return {
 'getSignalStrength','getTargetAmount','setTargetAmount','getGasOutput','hasBalloon','getBoilerEfficiency'} end,
 call=function(name,method)
  if method=='getSignalStrength' then return 0 end
  if method=='getTargetAmount' then return 50 end
  if method=='getBoilerEfficiency' then read=read+1;return .8 end
  error('unexpected closed-vent call '..method)
 end}
local result=Hardware.lift.sampleConfigured({providers={{name='vent',controlRole='bulk',minTarget=0,
 minimumNonzeroTarget=50,maxTarget=100000}}},api)
assert(read==1 and result.providers.vent.boilerEfficiencyValid and result.providers.vent.boilerEfficiency==.8)
assert(result.providers.vent.signalStrength==0)
""")

    def test_start_waits_for_boilers_and_resumes_without_another_command(self):
        for bundled in (False, True):
            with self.subTest(bundled=bundled):
                lua=self.runtime()
                if bundled:
                    data=project.builder_module().bundling.pack({**persistence.PersistenceTests.sources,
                        '/avionics/main.lua':b"return require('avionics.flight')"},
                        persistence.PersistenceTests.loader,role='boiler-gate',entry='/avionics/main.lua')
                    lua.globals().Flight=lua.execute(data.decode())
                else:lua.execute("Flight=require('avionics.flight')")
                lua.execute(r"""
local f=Flight.new(CONFIG);f.controls=nil;f.systemsTarget=function()return 260 end
local writes=0
local io={config=CONFIG,vessel={valid=true,uuid='ship',at=100,altitude=250,verticalSpeed=0,
 mass=150000,environment={gravity={y=-11},airPressure=.5}},
 inputs={valid=true,at=100,raw={}},nodes={},nodeFresh=function()return true end,
 sendSystemsCommand=function()writes=writes+1 end,sendSystemsStop=function()writes=writes+1 end}
for _,q in ipairs({'FL','FR','BL','BR'})do
 io.nodes[q]={boot='boot',systemsStartReady=true,steamCount=1,providers={
 vent={controlRole='bulk',present=true,writable=true,targetValid=true,targetAmount=50000,
 signalValid=true,signalStrength=0,maxTarget=100000,minimumNonzeroTarget=50,
 boilerEfficiencyValid=true,boilerEfficiency=1},
 trim={controlRole='fine',present=true,writable=true,targetValid=true,targetAmount=5,
 signalValid=true,signalStrength=0,maxTarget=200,minimumNonzeroTarget=5}}}
end
assert(f:systemsPreflight(io,100))
for _,q in ipairs({'FL','FR','BL','BR'})do
 local vent=io.nodes[q].providers.vent
 for _,efficiency in ipairs({0,.5,.949,.95,.999,1.01})do
  vent.boilerEfficiency=efficiency
  assert(f:systemsPreflight(io,100))
  local ready,why=f:systemsBoilersReady(io)
  assert(not ready and why:find(q..'/vent',1,true) and why:find('BOILER EFFICIENCY',1,true),why)
 end
 vent.boilerEfficiency=1;vent.boilerEfficiencyValid=false
 assert(not f:systemsBoilersReady(io));vent.boilerEfficiencyValid=true
 assert(f:systemsBoilersReady(io))
 assert(vent.targetAmount==50000 and vent.signalStrength==0)
end
assert(writes==0)
local envelopes=0
f.systemsAirborneAtStart=function()return false end
f.beginSystemsBatch=function(self,io,stage,maps,at)
 assert(stage=='probe');writes=writes+1
 self.systems.run.phase='VERIFYING';self.systems.run.pending=nil;self.systems.run.renewAt=at+10
end
f.systemsGuard=function()return true end
f.observeSystemsDynamics=function()end
f.balancedLiftModel=function()return {phase='AVAILABLE'} end
f.systemsEnvelopeReady=function()envelopes=envelopes+1;return false,'ENVELOPE WAIT' end
io.nodes.FL.providers.vent.boilerEfficiency=.5
assert(f:startSystems(io,100))
local run=f.systems.run
-- The boiler wait is bounded at 120 s; stay inside that window.
for at=100,219 do
 f:updateSystems(io,at)
 assert(f.systems.run==run and run.phase=='VERIFYING' and run.boilerWaiting)
 assert(f.systemsSnapshot.warning:find('LOW BOILER EFFICIENCY',1,true))
end
assert(envelopes==0 and io.nodes.FL.providers.vent.targetAmount==50000)
io.nodes.FL.providers.vent.boilerEfficiency=1
f:updateSystems(io,220)
assert(f.systems.run==run and not run.boilerWaiting and envelopes==1)
assert(run.reason=='ENVELOPE WAIT')
""")

    def test_boiler_wait_ends_with_warning_start_or_refusal(self):
        lua=self.runtime()
        lua.execute("Flight=require('avionics.flight')")
        lua.execute(r"""
-- Build a started (VERIFYING) run whose gate sees the boiler readings set by setup(io).
local function scenario(setup)
 local f=Flight.new(CONFIG);f.controls=nil;f.systemsTarget=function()return 260 end
 local state={envelopes=0}
 local io={config=CONFIG,vessel={valid=true,uuid='ship',at=100,altitude=250,verticalSpeed=0,
  mass=150000,environment={gravity={y=-11},airPressure=.5}},
  inputs={valid=true,at=100,raw={}},nodes={},nodeFresh=function()return true end,
  sendSystemsCommand=function()end,sendSystemsStop=function()end}
 for _,q in ipairs({'FL','FR','BL','BR'})do
  io.nodes[q]={boot='boot',systemsStartReady=true,steamCount=1,providers={
   vent={controlRole='bulk',present=true,writable=true,targetValid=true,targetAmount=50000,
    signalValid=true,signalStrength=0,maxTarget=100000,minimumNonzeroTarget=50,
    boilerEfficiencyValid=true,boilerEfficiency=1},
   trim={controlRole='fine',present=true,writable=true,targetValid=true,targetAmount=5,
    signalValid=true,signalStrength=0,maxTarget=200,minimumNonzeroTarget=5}}}
 end
 f.systemsAirborneAtStart=function()return false end
 f.beginSystemsBatch=function(self,io,stage,maps,at)
  self.systems.run.phase='VERIFYING';self.systems.run.pending=nil;self.systems.run.renewAt=at+10
 end
 f.systemsGuard=function()return true end
 f.observeSystemsDynamics=function()end
 f.balancedLiftModel=function()return {phase='AVAILABLE'} end
 f.systemsEnvelopeReady=function()state.envelopes=state.envelopes+1;return false,'ENVELOPE WAIT' end
 setup(io)
 assert(f:startSystems(io,100))
 return f,io,state
end
local function vent(io,q)return io.nodes[q].providers.vent end

-- A boiler at 50% is waited on for the whole window, then the start continues with a warning.
do
 local f,io,state=scenario(function(io)vent(io,'FL').boilerEfficiency=.5 end)
 local run=f.systems.run
 for at=100,219 do
  f:updateSystems(io,at)
  assert(f.systems.run==run and run.boilerWaiting and state.envelopes==0,at)
 end
 f:updateSystems(io,220)
 assert(f.systems.run==run and not run.boilerWaiting and state.envelopes==1)
 assert(run.warning:find('BOILER BELOW 100% AFTER 120 S',1,true) and run.warning:find('FL/vent',1,true),run.warning)
 assert(run.reason=='ENVELOPE WAIT')
end

-- Exactly the 10% minimum continues; the lowest boiler below it is refused and named.
do
 local f,io,state=scenario(function(io)vent(io,'BR').boilerEfficiency=.10 end)
 for at=100,220 do f:updateSystems(io,at) end
 assert(f.systems.run and state.envelopes==1)
end
do
 local f,io,state=scenario(function(io)
  vent(io,'FL').boilerEfficiency=.05;vent(io,'FR').boilerEfficiency=.016
 end)
 for at=100,219 do
  f:updateSystems(io,at)
  assert(f.systems.run and f.systems.run.boilerWaiting,at)
 end
 f:updateSystems(io,220)
 assert(f.systems.run==nil and state.envelopes==0)
 assert(f.systemsSnapshot.phase=='ABORTED')
 assert(f.systemsSnapshot.reason=='START REFUSED: FR/vent BOILER 1.6% (MINIMUM 10%)',f.systemsSnapshot.reason)
 assert(f.systems.lastOutcome.reason==f.systemsSnapshot.reason)
 assert(f.systems.lastOutcome.abortDetails.boiler=='FR/vent BOILER 1.6% (MINIMUM 10%)')
 assert(f.systems.lastOutcome.abortDetails.boilerWaitedSeconds==120)
end

-- An unreadable boiler cannot be verified, so the start is refused after the wait.
do
 local f,io=scenario(function(io)vent(io,'BL').boilerEfficiencyValid=false end)
 for at=100,219 do f:updateSystems(io,at);assert(f.systems.run,at) end
 f:updateSystems(io,220)
 assert(f.systems.run==nil and f.systemsSnapshot.reason=='START REFUSED: BL/vent BOILER EFFICIENCY UNAVAILABLE',f.systemsSnapshot.reason)
end

-- Reaching 100% restarts the wait window for any later drop.
do
 local f,io,state=scenario(function(io)vent(io,'FL').boilerEfficiency=.02 end)
 for at=100,199 do f:updateSystems(io,at) end
 vent(io,'FL').boilerEfficiency=1
 f:updateSystems(io,200)
 assert(f.systems.run and not f.systems.run.boilerWaiting and state.envelopes==1)
 vent(io,'FL').boilerEfficiency=.02
 for at=201,319 do f:updateSystems(io,at);assert(f.systems.run,at) end
 f:updateSystems(io,321)
 assert(f.systems.run==nil and f.systemsSnapshot.phase=='ABORTED')
end
""")


# ======================================================================
# From test_bow_axis_lock: geometry.sable_bow_axis sets the Sable pose-frame bow; bow-axis learning is removed.
# ======================================================================
import json
import re
import unittest

import project


class BowAxisLockTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        root = project.ROOT / "source/core/avionics"
        cls.config = json.loads((root / "config.json").read_bytes())
        cls.io = (root / "io.lua").read_text(encoding="utf-8")
        cls.sources = (root / "vessel_sources.lua").read_text(encoding="utf-8")
        cls.storage = (root / "storage.lua").read_text(encoding="utf-8")

    def test_amaryllis_bow_is_plus_x(self):
        self.assertEqual(self.config["geometry"]["sable_bow_axis"], {"x": 1, "y": 0, "z": 0})

    def test_core_attitude_uses_the_configured_axis_only(self):
        body = re.search(r"local function resolveVesselAttitude\(.*?\nend\n", self.io, re.S).group(0)
        self.assertIn('local attitudeAxisSource="CONFIGURED"', body)
        self.assertIn('"Sable pose / configured bow"', body)
        for removed in ("chamberAttitudeAxis", "attitudeAxisLatch", "HEADING MATCH", "CHAMBER HEIGHTS"):
            self.assertNotIn(removed, self.io)
        self.assertNotIn("attitude-axis.json", self.io)

    def test_vessel_sources_prefer_the_configured_axis(self):
        self.assertIn('p.attitudeAxisSource="CONFIGURED"', self.sources)
        self.assertNotIn("attitudeAxisLearned", self.sources)
        self.assertIn("local bow=lockedBow and {x=lockedBow.x,y=0,z=lockedBow.z} or (c and c.bow) or vec(p.attitudeBow)", self.sources)

    def test_config_validation_accepts_only_horizontal_unit_axes(self):
        self.assertIn('geometry.sable_bow_axis must be +X, -X, +Z or -Z in the Sable pose frame', self.storage)


class BowAxisLockSamplingTests(unittest.TestCase):
    def test_configured_axis_drives_heading_and_forward_speed_in_real_sampling(self):
        traces = io_traces({"x": 1, "y": 0, "z": 0})
        valid = [t["vessel"] for t in traces if t.get("vessel", {}).get("valid")]
        self.assertTrue(valid)
        for vessel in valid:
            self.assertEqual(vessel["attitudeAxisSource"], "CONFIGURED")
            self.assertEqual(vessel["attitudeBow"], {"x": 1, "y": 0, "z": 0})
            if "sableVelocity" in vessel and str(vessel.get("forwardSpeedSource", "")).startswith("Sable"):
                self.assertEqual(vessel["forwardSpeed"], vessel["sableVelocity"]["x"])


# ======================================================================
# From test_speed_source: Forward speed source and the selected-speed stall fix.
# ======================================================================
import json
import re
import unittest

import project
from tests import test_builder as support
from tests.test_builder import table

AVIONICS = project.ROOT / "source/core/avionics"


class ForwardSpeedSourceTests(unittest.TestCase):
    def compose(self, sensor_speed, sable=3.87, reader=None):
        lua, _ = support.native_runtime()
        sources = {"/avionics/" + p.name: p.read_text(encoding="utf-8") for p in AVIONICS.glob("*.lua")}
        lua.globals().SOURCES = table(lua, sources)
        lua.globals().CONFIG = table(lua, json.loads((AVIONICS / "config.json").read_bytes()))
        lua.globals().SENSOR = sensor_speed
        lua.globals().SABLE = sable
        lua.globals().READER = reader
        return lua.execute(r'''
local loaded={}
function require(n) if loaded[n] then return loaded[n] end;loaded[n]=assert(load(SOURCES["/"..n:gsub("%.","/")..".lua"],n))();return loaded[n] end
local S=require("avionics.vessel_sources")
local io={config=CONFIG,sensorBindings={velocity_sensors={"vx"}},hardwareFingerprint="f"}
local now=100
S.acceptPrimary(io,"uuid","ship",now)
S.acceptPrimary(io,"pose",{orientation={x=0,y=0,z=0,w=1},position={x=0,y=160,z=0},rotationPoint={x=0,y=0,z=0},scale={x=1,y=1,z=1}},now)
S.acceptPrimary(io,"com",{x=0,y=0,z=0},now)
if SABLE then S.acceptPrimary(io,"velocity",{x=SABLE,y=0,z=0},now,"core") end
if READER then S.acceptPrimary(io,"velocity",{x=READER,y=0,z=0},now+0.5,"reader") end
S.acceptPrimary(io,"mass",140000,now)
if SENSOR then io.fallbackReadings={["velocity:vx"]={value={axis="x",speed=SENSOR,name="vx"},at=now}} end
local v=S.compose(io,now+0.5)
return v.forwardSpeed,v.forwardSpeedSource,(v.sources or {}).mode,v.forwardSpeedSableCore,v.forwardSpeedSableReader,v.forwardSpeedSensor
''')

    def test_sable_velocity_sets_forward_speed(self):
        speed, source, mode, *_ = self.compose(6.26, sable=6.26)
        self.assertAlmostEqual(speed, 6.26)
        self.assertEqual(source, "SABLE")
        self.assertEqual(mode, "PRIMARY")

    def test_velocity_sensor_is_the_fallback(self):
        speed, source, *_ = self.compose(6.26, sable=None)
        self.assertAlmostEqual(speed, 6.26)
        self.assertEqual(source, "VELOCITY SENSOR")

    def test_core_reading_wins_over_a_newer_reader_reading(self):
        speed, source, _, core, reader, sensor = self.compose(6.0, sable=6.26, reader=3.87)
        self.assertAlmostEqual(speed, 6.26)
        self.assertAlmostEqual(core, 6.26)
        self.assertAlmostEqual(reader, 3.87)
        self.assertAlmostEqual(sensor, 6.0)

    def test_reader_fills_in_without_core_reading(self):
        speed, *_ = self.compose(None, sable=None, reader=3.87)
        self.assertAlmostEqual(speed, 3.87)


class SpeedStallTests(unittest.TestCase):
    def test_steady_speed_outside_the_band_still_integrates(self):
        text = (AVIONICS / "thrust.lua").read_text(encoding="utf-8")
        self.assertIn("loop.steadySpeedSeconds>=3", text)
        self.assertIn("math.abs(error)<=integrateBand or loop.steadySpeedSeconds>=3", text)


# ======================================================================
# From test_gas_mix_fix: Fix gas mix lag: core restarts each chamber's trim probe link (off, then back to its level).
# ======================================================================
import unittest

import project
from tests import test_builder as support
from tests.test_state import runtime, fixture_source

HARDWARE = (project.ROOT / "source/library/packages/common/chamber-hardware.lua").read_text(encoding="utf-8")
LINK = r'''
local Hardware=assert(load(SOURCE))().lift
LEVEL=...;WRITES={};WAITS={};READ_FAILS=0
local api={hasType=function() return true end,
    getMethods=function() return {"getLinkSignal","sendLinkSignal"} end,
    call=function(name,method,first,second,level)
        if method=="getLinkSignal" then
            if READ_FAILS>0 then return nil end
            return LEVEL
        end
        if method=="sendLinkSignal" then WRITES[#WRITES+1]=level;LEVEL=level;return true end
    end}
CONFIG={activationBridge="redstone_link_bridge_0",trimActivationFrequency={first="minecraft:blaze_rod",second="minecraft:coal"}}
function cycle() return Hardware.cycleProbeLink(CONFIG,api,1,function(s) WAITS[#WAITS+1]=s end) end
'''


class ProbeLinkCycleTests(unittest.TestCase):
    def lua(self, level):
        lua, _ = support.native_runtime()
        lua.globals().SOURCE = HARDWARE
        lua.execute(LINK, level)
        return lua

    def test_install_zero_disables_both_links_and_checks_every_provider(self):
        lua = self.lua(15)
        lua.execute(r"""
        local Hardware=assert(load(SOURCE))().lift
        CONFIG.activationFrequency={first="a",second="b"}
        CONFIG.providers={{name="steam1",controlRole="bulk"},{name="steam2",controlRole="bulk"},
            {name="probe",controlRole="fine"}}
        local values={steam1=44444,steam2=22222,probe=80}
        local links={a=15,["minecraft:blaze_rod"]=15}
        local api={hasType=function()return true end,getMethods=function()return {"getLinkSignal","sendLinkSignal"} end,
         call=function(name,method,key,other,level)
          if method=="sendLinkSignal" then links[key]=level;return true end
          if method=="getLinkSignal" then return links[key] end
          if method=="setTargetAmount" then values[name]=math.max(name=="probe" and 5 or 50,key);return true end
          if method=="getTargetAmount" then return values[name] end
          if method=="getSignalStrength" then return links[name=="probe" and "minecraft:blaze_rod" or "a"] end
         end}
        local function current() return true end
        assert(Hardware.zeroInstallation(CONFIG,api,current))
        assert(values.steam1==50 and values.steam2==50 and values.probe==5)
        assert(Hardware.zeroInstallation(CONFIG,api,current))
        assert(links.a==0 and links["minecraft:blaze_rod"]==0)
        local call=api.call
        api.call=function(name,method,...)
            if name=="steam2" and method=="getSignalStrength" then return 15 end
            return call(name,method,...)
        end
        assert(not Hardware.zeroInstallation(CONFIG,api,current))
        api.call=function(name,method,...)
            if name=="probe" and method=="getTargetAmount" then return 6 end
            return call(name,method,...)
        end
        assert(not Hardware.zeroInstallation(CONFIG,api,current))
        api.call=function(name,method,...)
            if name=="steam2" and method=="getTargetAmount" then return 42 end
            return call(name,method,...)
        end
        assert(not Hardware.zeroInstallation(CONFIG,api,current))
        """)

    def test_link_goes_off_then_back_to_its_level(self):
        lua = self.lua(15)
        ok, detail = lua.execute("return cycle()")
        self.assertTrue(ok, detail)
        self.assertEqual(detail, "PROBE RESTARTED")
        self.assertEqual(list(lua.globals().WRITES.values()), [0, 15])
        self.assertEqual(lua.globals().WAITS[1], 1)

    def test_link_that_was_off_stays_off(self):
        lua = self.lua(0)
        ok, detail = lua.execute("return cycle()")
        self.assertTrue(ok)
        self.assertIn("LEFT OFF", detail)
        self.assertEqual(len(lua.globals().WRITES), 0)

    def test_unreadable_link_is_refused_without_writing(self):
        lua = self.lua(15)
        ok, detail = lua.execute("READ_FAILS=1;return cycle()")
        self.assertFalse(ok)
        self.assertEqual(len(lua.globals().WRITES), 0)


CORE = r'''
local io,f,p,clock=setup()
local sent={}
io.nodes={};for _,q in ipairs({"FL","FR","BL","BR"}) do io.nodes[q]={boot="boot-"..q,id=({FL=14,FR=9,BL=13,BR=10})[q]} end
io.config.node_ids={FL=14,FR=9,BL=13,BR=10}
io.session="core-session"
function io:nodeFresh() return true end
function io:sendLiftMaintenance(q,operation) sent[#sent+1]=q..":"..operation;return true,#sent end
f.enabled=true;f.startupPending=nil;f.systems.run={phase="READY"};f.tuning.run=nil;f.maintenance.job=nil
local ok,why=f:maintenanceRequest(io,{type="maintenance_probe_cycle",scope="ALL"},10)
check(ok,why);check(sent[1]=="FL:probe_cycle","first chamber asked to restart its probe")
check(f.maintenance.status=="FL RESTARTING PROBE",f.maintenance.status)
for i,q in ipairs({"FL","FR","BL","BR"}) do
    local job=f.maintenance.job
    check(f:maintenanceAck(io,io.config.node_ids[q],{v=1,kind="lift_maintenance_ack",session="core-session",seq=job.seq,
        operation="probe_cycle",quadrant=q,nodeBoot="boot-"..q,ok=true,detail="PROBE RESTARTED"},10+i),"ack "..q)
    f:updateMaintenance(io,10+i)
end
check(#sent==4 and sent[4]=="BR:probe_cycle","all four chambers in order")
check(f.maintenance.status=="GAS MIX FIX COMPLETE",tostring(f.maintenance.status))
check(f.maintenance.job==nil,"job finished")
return checks
'''


DISASSEMBLED_RESTART = r"""
local io,f,p,clock=setup()
local sent={}
io.nodes={};for _,q in ipairs({"FL","FR","BL","BR"}) do io.nodes[q]={boot="boot-"..q,id=({FL=14,FR=9,BL=13,BR=10})[q]} end
io.config.node_ids={FL=14,FR=9,BL=13,BR=10}
io.session="core-session"
function io:nodeFresh() return true end
function io:sendLiftMaintenance(q,operation) sent[#sent+1]=q..":"..operation;return true,#sent end
f.enabled=false;f.startupPending=nil;f.systems.run=nil;f.tuning.run=nil;f.maintenance.job=nil
-- Confirmed disassembly: the core holds the vessel reading invalid.
local gate={false,"VESSEL DISASSEMBLED: PHYSICS ASSEMBLER REPORTS DISASSEMBLED",{state="DISASSEMBLED",assembled=false}}
function io:assemblyGate() return gate[1],gate[2],gate[3] end
io.vessel={valid=false,at=10,reason="VESSEL DISASSEMBLED"}
local state=f:maintenanceState(io,10)
check(state.disassembled==true and state.locked==false,"disassembly lifts the restart altitude lock")
check(f:maintenanceRequest(io,{type="maintenance_review",scope="FL"},10),"review")
local ok,why=f:maintenanceRequest(io,{type="maintenance_confirm",token=f.maintenance.review.token},10)
check(ok and why=="RESTART QUEUED",tostring(why))
check(sent[1]=="FL:restart","FL asked to restart")
-- The node comes back with a new boot and no balloon reading.
io.nodes.FL.boot="boot-FL-2"
f:updateMaintenance(io,12)
check(f.maintenance.status=="FL RECONNECTED",tostring(f.maintenance.status))
f:updateMaintenance(io,13)
check(f.maintenance.status=="RESTART COMPLETE" and f.maintenance.job==nil,tostring(f.maintenance.status))
-- Uncertain assembly keeps the lock.
gate={false,"ASSEMBLY STATE UNKNOWN",{state="ASSEMBLED",assembled=true,verified=false}}
state=f:maintenanceState(io,20)
check(state.disassembled==false and state.locked==true,"uncertain assembly stays locked")
check(f:maintenanceRequest(io,{type="maintenance_review",scope="FR"},20),"review while uncertain")
ok,why=f:maintenanceRequest(io,{type="maintenance_confirm",token=f.maintenance.review.token},20)
check(not ok and why=="FRESH CoM ALTITUDE REQUIRED",tostring(why))
-- Reassembly part-way through an ALL restart, above the 165 limit, stops the rest.
gate={false,"VESSEL DISASSEMBLED",{state="DISASSEMBLED",assembled=false}}
sent={}
for _,q in ipairs({"FL","FR","BL","BR"}) do io.nodes[q].boot="boot-"..q end
check(f:maintenanceRequest(io,{type="maintenance_review",scope="ALL"},30),"review all")
ok,why=f:maintenanceRequest(io,{type="maintenance_confirm",token=f.maintenance.review.token},30)
check(ok and sent[1]=="FL:restart",tostring(why))
io.nodes.FL.boot="boot-FL-3"
gate={true,nil,{state="ASSEMBLED",assembled=true,verified=true}}
io.vessel={valid=true,at=31,altitude=200}
f:updateMaintenance(io,31)
check(f.maintenance.status=="FL WAITING FOR RECONNECT","reassembled FL needs a full reconnect: "..tostring(f.maintenance.status))
io.nodes.FL.startReady=true;io.nodes.FL.altitude={valid=true};io.nodes.FL.balloon={hasBalloonValid=true,hasBalloon=true}
f:updateMaintenance(io,32);f:updateMaintenance(io,33)
check(f.maintenance.status=="ALTITUDE LOCK CHANGED; REMAINING RESTARTS STOPPED",tostring(f.maintenance.status))
check(#sent==1,"FR, BL and BR stay running")
return checks
"""


class CoreDisassembledRestartTests(unittest.TestCase):
    def test_disassembly_lifts_the_restart_altitude_lock(self):
        lua = runtime()
        self.assertGreater(lua.execute(fixture_source() + "\n" + DISASSEMBLED_RESTART), 0)


class CoreGasMixFixTests(unittest.TestCase):
    def test_core_restarts_every_chamber_probe_in_turn(self):
        lua = runtime()
        self.assertGreater(lua.execute(fixture_source() + "\n" + CORE), 0)


PANEL = r'''
local Panel=assert(load(SOURCE))()
keys=keys or {up=200,down=208,pageUp=201,pageDown=209,backspace=14,escape=1}
QUEUED={}
os.queueEvent=function(name,value) QUEUED[#QUEUED+1]={name,value} end
CONTEXT={id=3,now=0,runtime={snapshot={altitudeControl={enabled=false},maintenance={}}}}
panel=Panel.new({pageRows=function() return {} end},{})
function screen() local f=panel:frame(CONTEXT,51,19);panel.links=f.links;return table.concat(f.text,"\n") end
function press(label)
    local f=panel:frame(CONTEXT,51,19)
    for _,link in ipairs(f.links) do
        local text=f.text[link.y]:sub(link.x,link.x+link.w-1)
        if text:find(label,1,true) then panel:action(link.action);return true end
    end
    error("no button "..label)
end
'''


class PanelGasMixTests(unittest.TestCase):
    def panel(self):
        lua, _ = support.native_runtime()
        lua.globals().SOURCE = (project.ROOT / "disk-builder/assets/panel-console.lua").read_text(encoding="utf-8")
        lua.execute(PANEL)
        return lua

    def test_tools_page_opens_the_fix_with_confirmation(self):
        lua = self.panel()
        lua.execute('panel:choose("tools")')
        self.assertIn("Fix gas mix lag >", lua.execute("return screen()"))
        lua.execute('press("Fix gas mix lag >")')
        text = lua.execute("return screen()")
        self.assertIn("FIX GAS MIX LAG", text)
        self.assertIn("Mixing Hot Air and Steam in balloons", text)
        self.assertIn("READY", text)
        lua.execute('press("Fix gas mix lag")')
        self.assertIn("Confirm", lua.execute("return screen()"))
        self.assertEqual(lua.execute("return #QUEUED"), 0, "nothing runs before confirmation")
        lua.execute('press("Confirm")')
        self.assertEqual(lua.execute("return QUEUED[1][1]"), "amaryllis_core_action")
        self.assertEqual(lua.execute("return QUEUED[1][2].type"), "maintenance_probe_cycle")

    def test_tools_page_offers_update_core_below_the_gas_mix_fix(self):
        lua = self.panel()
        lua.execute('panel:choose("tools")')
        lua.execute('panel.offsets.tools=2')
        rows = lua.execute("return screen()").split("\n")
        gas = next(i for i, r in enumerate(rows) if "Fix gas mix lag >" in r)
        self.assertIn("Update core >", rows[gas + 2])
        lua.execute('TOOLS={};panel.deps.tool=function(mode) TOOLS[#TOOLS+1]=mode end')
        lua.execute('panel.deps.updateState=function() return {installed="v4.0.0 (main 1a2b3c4)",'
                    'releaseId="amaryllis-0123456789ab",disk="#5 BLANK",systems="STOPPED",imported=true} end')
        lua.execute('press("Update core >")')
        text = lua.execute("return screen()")
        for expected in ("UPDATE CORE", "v4.0.0 (main 1a2b3c4)", "amaryllis-0123456789ab", "#5 BLANK", "STOPPED", "IMPORTED"):
            self.assertIn(expected, text)
        lua.execute('press("Check for update and install >")')
        self.assertEqual(lua.execute("return TOOLS[1]"), "update")
        lua.execute('panel:back()')
        self.assertEqual(lua.execute("return panel.page"), "tools")

    def test_update_state_reads_core_s_release_and_systems(self):
        lua = self.panel()
        release = '{"version":"4.0.0","releaseId":"amaryllis-0123456789ab","source":{"commit":"1a2b3c4d5e6f","dirty":false}}'
        lua.globals().RELEASE = release
        lua.globals().textutils = lua.table_from({"unserializeJSON": lambda raw: support.table(lua, json.loads(raw))})
        state = lua.execute(r"""
local h=fs.open("/installer/web/release.json","w");h.write(RELEASE);h.close()
h=fs.open("/avionics/data/vessel-state.json","w");h.write('{"sections":{"systemsIntent":{"active":true}}}');h.close()
local s=panel:updateState()
return s.installed.."|"..s.releaseId.."|"..s.disk.."|"..s.systems.."|"..tostring(s.imported)""")
        self.assertEqual(state, "v4.0.0 (main 1a2b3c4)|amaryllis-0123456789ab|NONE INSERTED|RUNNING|false")
        # A fresh DISASSEMBLED reading from core's flight software lifts the systems lock;
        # the panel says so beside RUNNING. A stale snapshot does not.
        lua.execute("CLOCK=100;os.clock=function() return CLOCK end;"
                    "os.__amaryllisRuntime={running=true,publishedAt=99,snapshot={assembly={state='DISASSEMBLED'}}}")
        self.assertEqual(lua.execute("return panel:updateState().systems"), "RUNNING, DISASSEMBLED")
        lua.execute("CLOCK=105")
        self.assertEqual(lua.execute("return panel:updateState().systems"), "RUNNING")
        lua.execute("os.__amaryllisRuntime=nil")
        # After a local update the installation record names another release: the panel shows its commit.
        state = lua.execute(r"""
local h=fs.open("/amaryllis-install.json","w")
h.write('{"role":"core","id":0,"pending":false,"releaseId":"amaryllis-0651f4271271","source":{"commit":"02aa07897f07","dirty":false}}')
h.close()
local s=panel:updateState()
return s.installed.."|"..s.releaseId""")
        self.assertEqual(state, "main 02aa078|amaryllis-0651f4271271")

    def test_update_disk_follows_the_update_s_selection_rules(self):
        lua = self.panel()
        lua.execute(r"""
DRIVES={}
peripheral={getNames=function() local n={} for k in pairs(DRIVES) do n[#n+1]=k end table.sort(n) return n end}
disk={getMountPath=function(n) return DRIVES[n] and DRIVES[n].mount end,getID=function(n) return DRIVES[n] and DRIVES[n].id end,
    getLabel=function(n) return DRIVES[n] and DRIVES[n].label end}
function put(path,text) local h=fs.open(path,"w");h.write(text or "");h.close() end
""")
        cases = [
            ("", "NONE INSERTED"),
            ('DRIVES.a={mount="/disk",id=5}', "#5 BLANK"),
            ('DRIVES.b={mount="/disk2",id=6}', "SEVERAL DISKS"),
            ('DRIVES.b.label="amaryllis-update"', "#6 amaryllis-update"),
            ('put("/disk2/amaryllis-logs/run.csv","t")', "#5 BLANK"),
            ('DRIVES.a=nil', "DEBUG OR WAYPOINT DISK"),
        ]
        for code, expected in cases:
            lua.execute(code)
            self.assertEqual(lua.execute("return panel.updateDisk()"), expected, code)


    def test_status_shows_refusal_and_progress(self):
        lua = self.panel()
        lua.execute('panel:choose("gasMix")')
        lua.execute('CONTEXT.runtime.snapshot.altitudeControl.enabled=true')
        self.assertIn("READY", lua.execute("return screen()"))
        lua.execute('os.__amaryllisCoreAction={type="maintenance_probe_cycle",accepted=true};CONTEXT.runtime.snapshot.maintenance.status="BL RESTARTING PROBE"')
        self.assertIn("BL RESTARTING PROBE", lua.execute("return screen()"))
        lua.execute('os.__amaryllisCoreAction=nil')

    def test_core_runtime_runs_console_actions(self):
        text = (project.ROOT / "source/core/avionics/main.lua").read_text(encoding="utf-8")
        self.assertIn('event=="amaryllis_core_action"', text)
        self.assertIn("pcall(flight.request,flight,io,sender,now)", text)
        self.assertIn("os.__amaryllisCoreAction=", text)

    def test_tools_page_scrolls_when_buttons_do_not_fit(self):
        lua = self.panel()
        lua.execute('panel:choose("tools")')
        text = lua.execute("return screen()")
        self.assertIn("Shell >", text)
        self.assertIn("1-7 / 9", text)
        self.assertNotIn("Background services >", text)
        lua.execute('panel:input("key",keys.down)')
        text = lua.execute("return screen()")
        self.assertNotIn("Shell >", text)
        self.assertIn("Update core >", text)
        self.assertIn("2-8 / 9", text)
        lua.execute('panel:input("key",keys.down)')
        text = lua.execute("return screen()")
        self.assertIn("Repair fleet >", text)
        self.assertIn("3-9 / 9", text)
        lua.execute('TOOLS={};panel.deps.tool=function(mode) TOOLS[#TOOLS+1]=mode end')
        lua.execute('press("Repair fleet >")')
        self.assertEqual(lua.execute("return TOOLS[1]"), "fleet-repair")
        lua.execute('panel:input("key",keys.down)')
        text = lua.execute("return screen()")
        self.assertIn("Background services >", text)
        self.assertIn("3-9 / 9", text)
        lua.execute('panel:input("mouse_scroll",-3)')
        self.assertIn("Shell >", lua.execute("return screen()"))
        lua.execute('press("Fix gas mix lag >")')
        self.assertIn("FIX GAS MIX LAG", lua.execute("return screen()"))
        tall = lua.execute('panel:choose("tools");local f=panel:frame(CONTEXT,51,26);return table.concat(f.text,"\\n")')
        self.assertIn("Background services >", tall)
        self.assertNotIn("/ 9", tall)


# ======================================================================
# From test_strafe_balance: Front and back strafe balance: mixer scaling, registry clamp and shipped setting.
# ======================================================================
import json
import sys
import unittest

import project

sys.path.insert(0, str(project.ROOT / "tools"))
import config_registry as registry_tool  # noqa: E402

# Shared Lua prelude: a verified mixer with every group at full sideways gain,
# matching the copy that route and anchor authority build before balancing.
PRELUDE = r"""
local Thrust=require('avionics.thrust')
local Registry=require('avionics.config_registry')
local function mixer()
    local out={}
    for _,quad in ipairs({'lb','rb','ls','rs'}) do
        out[quad]={side_gain=1,side_sign=-1,yaw_gain=1,yaw_sign=(quad=='lb' or quad=='rb') and 1 or -1}
    end
    return out
end
local function near(a,b) return math.abs(a-b)<1e-9 end
"""


class StrafeBalanceTests(unittest.TestCase):
    def test_primary_brake_release_forecast_matches_recorded_rundown(self):
        self.run_lua(r"""
            for _,sign in ipairs({-1,1}) do
                local loss=Thrust.primaryBrakeReleaseLoss(-sign*.23,-sign*.23,sign)
                assert(near(loss,5.145))
                -- Model replay: triangular actuator release consumes 2.645
                -- b/s, leaving the pass-two 2.5 b/s residual allowance.
                local speed=loss
                local output=.23
                while output>0 do
                    local dt=math.min(.01,output/.08)
                    local nextOutput=math.max(0,output-.08*dt)
                    speed=speed-8*(output+nextOutput)/2*dt
                    output=nextOutput
                end
                assert(near(speed,2.5))
            end
            assert(Thrust.primaryBrakeReleaseLoss(nil,0,1)==nil)
            assert(Thrust.primaryBrakeReleaseLoss(.5,.5,1)==0)
            assert(Thrust.primaryBrakeReleaseLoss(0,0,1)==0)
            -- Independent second recording: at 6.258 b/s the applied
            -- reverse magnitudes were .3164 on both sides. The new forecast
            -- exceeds this speed by over 1 b/s, increasing release margin.
            local forecast=Thrust.primaryBrakeReleaseLoss(-.31640625,-.31640625,1)
            assert(forecast>6.2581043+1)
        """)

    def test_primary_turn_assistance_requires_large_selected_heading_error(self):
        self.run_lua(r"""
            for _,error in ipairs({-.9,.9,-2,0,2}) do
                local left,right,reduction=Thrust.assistPrimaryTurn(.57,.57,1,error)
                assert(near(left,.57) and near(right,.57) and reduction==0)
            end
            for _,yaw in ipairs({-1,1}) do
                for _,drive in ipairs({-.57,.57}) do
                    local left,right,reduction=Thrust.assistPrimaryTurn(drive,drive,yaw,11*yaw,30)
                    assert(near(reduction,.025))
                    assert((left-right)*yaw>0)
                    local _,_,full=Thrust.assistPrimaryTurn(drive,drive,yaw,20*yaw)
                    assert(near(full,.05))
                end
            end
        """)

    def test_primary_turn_dead_zone_shrinks_with_absolute_speed(self):
        self.run_lua(r"""
            for _,case in ipairs({{0,10},{15,10},{22.5,6},{30,2},{45,2},{-22.5,6},{-30,2}}) do
                local speed,threshold=case[1],case[2]
                for _,sign in ipairs({-1,1}) do
                    local left,right,reduction=Thrust.assistPrimaryTurn(.57,.57,sign,threshold*sign,speed)
                    assert(reduction==0 and near(left,right))
                    local _,_,half=Thrust.assistPrimaryTurn(.57,.57,sign,(threshold+20)/2*sign,speed)
                    assert(near(half,.025))
                    local _,_,full=Thrust.assistPrimaryTurn(.57,.57,sign,20*sign,speed)
                    assert(near(full,.05))
                end
            end
            local _,_,missing=Thrust.assistPrimaryTurn(.57,.57,1,10)
            assert(missing==0)
        """)

    def test_primary_turn_assistance_matches_forward_and_reverse_yaw(self):
        self.run_lua(r"""
            for _,yaw in ipairs({-1,1}) do
                for _,drive in ipairs({-.57,.57}) do
                    local left,right,reduction=Thrust.assistPrimaryTurn(drive,drive,yaw)
                    assert(near(reduction,.05))
                    assert((left-right)*yaw>0, 'Primary differential must assist requested yaw')
                    assert(near(math.max(math.abs(left),math.abs(right)),.57))
                    assert(near(math.min(math.abs(left),math.abs(right)),.57*.95))
                end
            end
            for _,yaw in ipairs({-.75,0,.75}) do
                local left,right,reduction=Thrust.assistPrimaryTurn(.57,.57,yaw)
                assert(near(left,.57) and near(right,.57) and reduction==0)
            end
            local left,right=Thrust.assistPrimaryTurn(0,0,1)
            assert(left==0 and right==0)
        """)

    def run_lua(self, body):
        lua = registry_tool.runtime()
        lua.execute(PRELUDE + body)

    def test_hundred_percent_leaves_all_groups_equal(self):
        self.run_lua(r"""
            local balanced=Thrust.balanceStrafe(mixer(),100)
            for _,quad in ipairs({'lb','rb','ls','rs'}) do assert(near(balanced[quad].side_gain,1),quad) end
        """)

    def test_below_hundred_reduces_only_the_front_pair(self):
        self.run_lua(r"""
            local balanced=Thrust.balanceStrafe(mixer(),60)
            for _,quad in ipairs({'lb','rb'}) do assert(near(balanced[quad].side_gain,0.6),quad) end
            for _,quad in ipairs({'ls','rs'}) do assert(near(balanced[quad].side_gain,1),quad) end
        """)

    def test_above_hundred_reduces_the_back_pair_and_stays_within_range(self):
        self.run_lua(r"""
            local balanced=Thrust.balanceStrafe(mixer(),150)
            for _,quad in ipairs({'lb','rb'}) do assert(near(balanced[quad].side_gain,1),quad) end
            for _,quad in ipairs({'ls','rs'}) do
                assert(near(balanced[quad].side_gain,1/1.5),quad)
                assert(balanced[quad].side_gain<=1)
            end
        """)

    def test_balance_leaves_yaw_gains_and_the_source_mixer_unchanged(self):
        self.run_lua(r"""
            local source=mixer()
            local balanced=Thrust.balanceStrafe(source,60)
            for _,quad in ipairs({'lb','rb','ls','rs'}) do
                assert(balanced[quad].yaw_gain==1 and balanced[quad].yaw_sign==source[quad].yaw_sign)
                assert(source[quad].side_gain==1,'configured mixer must not be modified')
            end
        """)

    def test_balanced_mixer_scales_front_strafe_output(self):
        self.run_lua(r"""
            local equal=Thrust.mixLateral(1,0,Thrust.balanceStrafe(mixer(),100))
            local reduced=Thrust.mixLateral(1,0,Thrust.balanceStrafe(mixer(),60))
            assert(near(equal['lateral-lb-p'],1) and near(equal['lateral-rb-p'],1))
            assert(near(reduced['lateral-lb-p'],0.6) and near(reduced['lateral-rb-p'],0.6))
            for _,drive in ipairs({'lateral-ls-p','lateral-rs-p'}) do
                assert(near(reduced[drive],1),drive)
            end
        """)

    def test_left_turn_runs_the_front_left_starboard_thruster(self):
        self.run_lua(r"""
            local out=Thrust.mixLateral(0,-1,mixer())
            assert(near(out['lateral-lb-s'],1) and out['lateral-lb-p']==0)
            assert(near(out['lateral-rs-p'],1) and out['lateral-rs-s']==0)
            local right=Thrust.mixLateral(0,1,mixer())
            assert(near(right['lateral-lb-p'],1) and right['lateral-lb-s']==0)
        """)

    def test_packages_wire_port_thrusters_right_and_starboard_thrusters_left(self):
        packages = ROOT / "source/library/packages"
        for folder in ("thrust/lb", "thrust/rb", "thrust/ls", "thrust/rs",
                       "chamber/fl", "chamber/fr", "chamber/bl", "chamber/br"):
            config = json.loads((packages / folder / "config.json").read_text(encoding="utf-8"))
            lateral = {name: binding for name, binding in config["bindings"].items() if name.startswith("lateral-")}
            self.assertEqual(len(lateral), 2, folder)
            for name, binding in lateral.items():
                self.assertEqual(binding["networkSide"], "right" if name.endswith("-p") else "left", folder + " " + name)
                self.assertIn(name + "=@" + binding["networkSide"], config["bindingFingerprint"], folder)

    def test_invalid_input_returns_the_mixer_unchanged(self):
        self.run_lua(r"""
            local source=mixer()
            assert(Thrust.balanceStrafe(source,0)==source)
            assert(Thrust.balanceStrafe(source,0/0)==source)
            assert(Thrust.balanceStrafe(nil,100)==nil)
        """)

    def test_registry_supplies_fallback_and_clamps(self):
        self.run_lua(r"""
            local id='thrust.front_back_strafe_percent'
            assert(Registry.number({},id)==100)
            assert(Registry.number({front_back_strafe_percent=80},id)==80)
            assert(Registry.number({front_back_strafe_percent=500},id)==150)
            assert(Registry.number({front_back_strafe_percent=1},id)==50)
        """)

    def test_shipped_value_is_equal_balance(self):
        config = json.loads((project.ROOT / "source/core/avionics/config.json").read_bytes())
        self.assertEqual(config["thrust"]["front_back_strafe_percent"], 100)
        self.assertNotIn("front_left_strafe_percent", config["thrust"])


    def test_strafe_settings_live_under_cockpit_inputs(self):
        """Cockpit strafe inputs and motion tuning share one settings group."""
        import re
        source = (project.ROOT / "source/core/avionics/flight/settings.lua").read_text(encoding="utf-8")
        self.assertEqual(len(re.findall(r'field\("STRAFE SETTINGS"', source)), 7)
        self.assertNotIn('field("LATERAL"', source)
        ui = (project.ROOT / "source/library/packages/navigation/ui.lua").read_text(encoding="utf-8")
        self.assertNotIn('entry.group=="LATERAL"', ui)


# ======================================================================
# From test_thrust_readback: Thrust endpoint readback age while commands arrive during a controller pass.
# ======================================================================
import unittest

from lupa.lua52 import LuaRuntime
import project

COMMON = project.ROOT / "source/library/packages/common"
CASE = r'''
local source,role=...
__THRUST_TEST=true
local calls=0
package.preload["hardware"]=function() return {thrust={
    readShift=function(binding,allowed)
        calls=calls+1
        if calls==1 then STATE.writerToken=STATE.writerToken+1 end -- a command arrives mid-pass
        if allowed and not allowed() then return nil,"aborted" end
        return 0,nil,"incremental"
    end,
    writeShift=function() return true end, writeSafeZero=function() return true end,
}} end
package.loaded["hardware"]=nil
local Thrust=assert(load(source))()
local drives={}
for _,d in ipairs(Thrust.ROLE_DRIVES[role]) do drives[d]={maxLevel=256,rampPerSecond=.25} end
STATE=Thrust.newState({drives=drives,readbackStaleSeconds=1},role,"boot")
local bindings={};for d in pairs(drives) do bindings[d]={object={}} end
Thrust.controllerTick(STATE,STATE.config,bindings,os.clock(),.1)
local _,fresh=Thrust.readbackSnapshot(STATE,os.clock(),1)
return STATE.readbackSampleAt~=nil,fresh,calls
'''


class ReadbackDuringCommandTests(unittest.TestCase):
    def test_actual_controllers_pass_their_proxy_to_shared_restart_helpers(self):
        for name in ("chamber-thrust.lua", "thrust-controller.lua"):
            with self.subTest(controller=name):
                lua, _ = native_runtime()
                lua.globals().SOURCE = (COMMON / name).read_text(encoding="utf-8")
                lua.execute("""
rednet={send=function()error('restart reply bypassed child transport')end}
package.preload.hardware=function()return {thrust={}}end
local Support=require('thrust_support')
local replies=0
local proxy={send=function(id,packet)
    assert(id==0 and packet.kind=='system_restart_ack');replies=replies+1;return true
end}
local env=setmetatable({__THRUST_TEST=true,rednet=proxy},{__index=_G})
local controller=assert(load(SOURCE,'@controller','t',env))()
local state={coreId=0,session='core',nodeBoot='boot',pendingSystemRestartAck={
    sender=0,session='core',currentNodeBoot='boot',requestId='request'}}
assert(controller.processSystemRestart(state,{},10))
assert(replies==1 and state.pendingSystemRestartAck==nil)
""")

    def test_shared_helpers_use_the_calling_chamber_transport_and_clock(self):
        lua, _ = native_runtime()
        lua.execute("""
rednet={send=function()error('shared helper bypassed chamber proxy')end,
        broadcast=function()error('shared helper bypassed chamber proxy')end}
local Support=require('thrust_support')
local sent,broadcasts={},{}
local controller={PROTOCOL='amaryllis.v1',ROLE_DRIVES={},SENSORS={}}
local proxy={send=function(id,packet,protocol)sent[#sent+1]={id,packet,protocol};return true end,
             broadcast=function(packet,protocol)broadcasts[#broadcasts+1]={packet,protocol};return true end}
local clock={epoch=function()return 12345 end,clock=function()return 12.345 end}
local helper=Support.new(controller,{}, {rednet=proxy,os=clock})
assert(helper.sendBroadcast({kind='thrust_hello'}))
assert(helper.sendDirect(0,{kind='thrust_status'}))
assert(#broadcasts==1 and #sent==1 and sent[1][1]==0)
assert(broadcasts[1][2]=='amaryllis.v1' and sent[1][3]=='amaryllis.v1')
assert(helper.bootToken():match('^12345%-'))
""")

    def test_thrust_entry_retains_the_chamber_link_corner_sensor_worker(self):
        """Run the actual child worker with the extracted read-only hardware contract."""
        for present in (True, False):
            with self.subTest(sensor_present=present):
                lua, _ = native_runtime()
                lua.globals().SENSOR_PRESENT = present
                lua.globals().HARDWARE_SOURCE = (COMMON / "thrust-hardware.lua").read_text(encoding="utf-8")
                lua.globals().LINK_SOURCE = (COMMON / "chamber_link.lua").read_text(encoding="utf-8")
                lua.execute("""
local sent = {}
local modem = {
    getNamesRemote=function() return SENSOR_PRESENT and {'corner'} or {} end,
    hasTypeRemote=function(name,kind) return name=='corner' and kind=='altitude_sensor' end,
    getMethodsRemote=function() return {'getHeight'} end,
    callRemote=function(name,method)
        assert(name=='corner' and method=='getHeight', 'corner service attempted a setter')
        return 251
    end,
}
peripheral={wrap=function(side) assert(side=='back');return modem end}
package.loaded.endpoint_hardware=nil
local hardware=assert(load(HARDWARE_SOURCE))()
package.loaded.hardware=hardware
local Link=assert(load(LINK_SOURCE))()
Link.peer=function() return 2 end
Link.waitCorner=function() return false end
os.clock=function()return 10 end
os.epoch=function()return 10000 end
os.startTimer=function()return 1 end
os.cancelTimer=function()end
rednet={send=function(id,packet) assert(id==2);sent[#sent+1]=packet;return true end}
parallel={waitForAny=function(read)read()end,
          waitForAll=function(controller,sensors)controller();sensors()end}
loadfile=function(path,mode,env)
    assert(path=='/avionics/thrust.lua')
    return function()env.rednet.broadcast({kind='thrust_hello',nodeBoot='boot'},Link.protocol)end
end
Link.child({role='thrust-lb',app_core_id=0,coordinatorRole='chamber_fl'},_ENV)
assert(#sent==2 and sent[2].packet.kind=='corner_altitude')
local observation=sent[2].packet.altitude
assert(observation.valid==SENSOR_PRESENT)
if SENSOR_PRESENT then
    assert(observation.sensorWorldY==251 and observation.lowestPointWorldY==247)
else
    assert(observation.reason=='ALTITUDE_SENSOR_MISSING')
end
""")

    def test_shared_hardware_instances_keep_independent_peripheral_bindings(self):
        lua, _ = native_runtime()
        preload_endpoint_modules(lua)
        lua.execute("""
local Endpoint = require('endpoint_hardware')
local first, second = Endpoint.newThrust(), Endpoint.newThrust()
local calls = {0, 0}
local function api(index)
    return {getNames=function() calls[index]=calls[index]+1;return {} end,
            wrap=function() return {} end}
end
first.setPeripheralApi(api(1));second.setPeripheralApi(api(2))
assert(first.discover());assert(second.discover());assert(first.discover())
assert(calls[1]==2 and calls[2]==1)
""")

    def check(self, name, role):
        lua = LuaRuntime(unpack_returned_tuples=True)
        preload_endpoint_modules(lua)
        sampled, fresh, calls = lua.execute(CASE, (COMMON / name).read_text(encoding="utf-8"), role)
        self.assertTrue(sampled, "a command arriving mid-pass must not discard the completed readback")
        self.assertTrue(fresh)
        self.assertGreaterEqual(calls, 2, "every drive is read")

    def test_chamber_thrust_side_controller(self):
        self.check("chamber-thrust.lua", "thrust-ls")

    def test_front_thrust_controller(self):
        self.check("thrust-controller.lua", "thrust-lb")


# ======================================================================
# From test_propulsion_rejections: The core records why it refused a propulsion hello or status instead of dropping it silently.
# ======================================================================
import json
import sys
import unittest

import project

sys.path.insert(0, str(project.ROOT / "tools"))
import config_registry as registry_tool  # noqa: E402


class PropulsionRejectionTests(unittest.TestCase):
    def setUp(self):
        self.lua = registry_tool.runtime()
        self.lua.globals().CONFIG = registry_tool.lua_value(
            self.lua, json.loads((project.ROOT / "source/core/avionics/config.json").read_bytes()))
        self.lua.execute(r"""
            Thrust = require("avionics.thrust")
            LOG = {}
            io = {session = "core-session", rednet = {send = function() return true end},
                  nowSeconds = function() return 10 end,
                  logState = function(self, key, issue) LOG[#LOG + 1] = {key = key, issue = issue} end}
            t = Thrust.new(CONFIG)
            t:setRegistry({["primary-left"] = 16, ["primary-right"] = 17}, io)
            hello = function(sender, role) return t:processMessage(io, sender,
                {v = 1, kind = "thrust_hello", role = role, endpointKind = "sensor", nodeBoot = "boot-1"},
                CONFIG.protocol, 10) end
        """)

    def test_hello_from_wrong_sender_is_recorded_and_logged(self):
        accepted, reason = self.lua.eval('hello(99, "primary-left")')
        self.assertFalse(accepted)
        self.assertEqual(reason, "SENDER #99 IS NOT FLEET ID #16")
        snapshot = self.lua.eval('t:unitSnapshot("primary-left", 10)')
        self.assertFalse(snapshot.discovered)
        self.assertIn("SENDER #99 IS NOT FLEET ID #16", snapshot.lastRejected.reason)
        self.assertEqual(snapshot.lastRejected.kind, "hello")
        log = self.lua.globals().LOG
        self.assertIn("SENDER #99", log[1].issue)

    def test_accepted_hello_clears_the_logged_refusal(self):
        self.lua.eval('hello(99, "primary-left")')
        self.assertTrue(self.lua.eval('hello(16, "primary-left")'))
        self.assertTrue(self.lua.eval('t:unitSnapshot("primary-left", 10)').discovered)
        log = self.lua.globals().LOG
        self.assertIsNone(log[len(log)].issue, "refusal not cleared after acceptance")

    def test_status_with_stale_session_is_recorded(self):
        self.assertTrue(self.lua.eval('hello(17, "primary-right")'))
        self.lua.execute(r"""
            t:processMessage(io, 17, {v = 1, kind = "thrust_status", session = "old-session", role = "primary-right",
                endpointKind = "sensor", nodeBoot = "boot-1", seq = 1, available = true, readings = {}, faults = {}},
                CONFIG.protocol, 10)
        """)
        snapshot = self.lua.eval('t:unitSnapshot("primary-right", 10)')
        self.assertEqual(snapshot.lastRejected.reason, "STALE CORE SESSION")
        self.assertEqual(snapshot.lastRejected.kind, "status")

    def test_retained_rundown_trace_does_not_block_status_after_core_restart(self):
        """Use a real endpoint packet with braking history retained by older builds."""
        self.lua.globals().ENDPOINT_SOURCE = (COMMON / "thrust-controller.lua").read_text(encoding="utf-8")
        preload_endpoint_modules(self.lua)
        self.lua.execute(r"""
package.preload.hardware=function() return {thrust={expectedShift=function(value,minimum,maximum)
 return math.floor(minimum+value*(maximum-minimum)+0.5)
end}} end
local env=setmetatable({__THRUST_TEST=true},{__index=_G})
local Endpoint=assert(load(ENDPOINT_SOURCE,'@controller','t',env))()
local config={app_core_id=0,readbackStaleSeconds=1,drives={}}
for _,drive in ipairs(Endpoint.ROLE_DRIVES['thrust-ls']) do config.drives[drive]={maxLevel=256} end
local state=Endpoint.newState(config,'thrust-ls','drive-boot')
state.coreId=0;state.session='old-core';state.lastSessionAt=9
local retained={attempts=4,completed=4,failed=0,result='APPLIED',seq=800,level=0,at=9000}
state.primaryRundownWrite=retained
assert(Endpoint.processPacket(state,0,{v=1,kind='thrust_session',role=state.role,
 nodeBoot=state.nodeBoot,session=io.session},CONFIG.protocol,10))
assert(state.primaryRundownWrite==nil,'new session clears old command write history')
state.ready=true;state.enabled=true;state.configValid=true;state.bindingReady=true;state.writerEnabled=true
state.direction=1;state.directionVerified=true;state.directionPhase='READY';state.directionSignal=0
local raw={};for _,drive in ipairs(state.drives) do raw[drive]={level=0,mode='incremental'} end
Endpoint.updateReadbacks(state,raw,10)
state.readbackSampleAt=10
t:setRegistry({['thrust-ls']=10},io)
assert(t:acceptHello(io,10,{v=1,kind='thrust_hello',role=state.role,endpointKind='controller',
 nodeBoot=state.nodeBoot,drives=state.drives},10))
-- Old installed endpoints still send the previous session's trace after a core-only update.
local packet=Endpoint.statusPacket(state,10);packet.primaryRundownWrite=retained
local accepted,reason=t:acceptStatus(io,10,packet,10)
assert(accepted,reason)
assert(t:controllerReady('thrust-ls',10),'validated zero readbacks remain usable')
assert(t.controllers['thrust-ls'].status.primaryRundownWrite==nil,'old trace is not current telemetry')
assert(t.controllers['thrust-ls'].status.primaryRundownWriteIssue)
packet.seq=packet.seq+1;packet.primaryRundownWrite={result='INCOMPLETE'}
assert(t:acceptStatus(io,10,packet,10),'malformed optional trace cannot suppress hardware status')
assert(t.controllers['thrust-ls'].status.primaryRundownWrite==nil)
packet.seq=packet.seq+1;packet.primaryRundownWrite={attempts=1,completed=1,failed=0,
 result='APPLIED',seq=-1,level=0}
assert(t:acceptStatus(io,10,packet,10))
assert(t.controllers['thrust-ls'].status.primaryRundownWrite.result=='APPLIED')
assert(t.controllers['thrust-ls'].status.primaryRundownWriteIssue==nil)
-- The command acknowledgement remains strict despite optional trace isolation.
packet.seq=packet.seq+1;packet.ackSeq=800
assert(not t:acceptStatus(io,10,packet,10),'future acknowledgement is still refused')
-- Ignore retained errors while the accepted packet is fresh. Once stale,
-- attribute only recent refusals from the installed controller.
assert(not t:snapshot(10).roles['thrust-ls'].statusRejection)
io.nowSeconds=function()return 30 end
assert(not t:acceptStatus(io,11,packet,30))
assert(not t:snapshot(30).roles['thrust-ls'].statusRejection)
assert(not t:acceptStatus(io,10,packet,30))
local out=t:snapshot(30).roles['thrust-ls']
assert(out.statusRejection.sender==10 and out.statusRejection.age==0 and out.statusAgeSeconds==20)
packet.ackSeq=nil
assert(t:acceptStatus(io,10,packet,30))
assert(not t:snapshot(30).roles['thrust-ls'].statusRejection)
""")


# ======================================================================
# From test_auto_propulsion: START SYSTEMS enables propulsion by itself once the altitude hold has stayed settled.
# ======================================================================
import re
import unittest

import project
from tests import test_builder as support


class AutoPropulsionTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        text = (project.ROOT / "source/core/avionics/flight.lua").read_text(encoding="utf-8")
        cls.function = re.search(r"function Flight:autoEnablePropulsion\(.*?\nend\n", text, re.S).group(0)
        cls.logger = re.search(r"local function emitCoreLog\(.*?\nend\n", text, re.S).group(0)
        cls.call = "pcall(self.autoEnablePropulsion,self,io,s,now)"
        cls.source = text

    def lua(self):
        lua, _ = support.native_runtime()
        lua.execute('''
Flight={}
local function finite(v) return type(v)=="number" and v==v and v~=math.huge and v~=-math.huge end
LOGS={};os.__amaryllisLog=function(m) LOGS[#LOGS+1]=m end
''' + self.logger + self.function + '''
function make(enabled,accept)
  local io={vessel={altitude=160,verticalSpeed=0.02},config={thrust={enabled=enabled}},calls=0}
  io.thrust={config={thrust={enabled=enabled}}}
  function io.thrust:setEnabled(io2,now,controls,on)
    io.calls=io.calls+1
    if accept then self.config.thrust.enabled=on end
    return accept, accept and "PROPULSION ENABLED" or "RELEASE THROTTLE AND STEERING INPUTS"
  end
  local self={controls={},storage={},settingsDependencies={}}
  local s={phase="READY",target=160}
  return io,self,s
end
function tick(io,self,s,now) Flight.autoEnablePropulsion(self,io,s,now) end
''')
        return lua

    def test_enables_once_after_ten_settled_seconds(self):
        lua = self.lua()
        lua.execute('''
local io,self,s=make(false,true)
for t=0,9.5,0.5 do tick(io,self,s,t) end
assert(io.calls==0,"too early")
tick(io,self,s,10);assert(io.calls==1 and s.propulsionAutoDone,"should enable at 10 s")
for t=10.5,30,0.5 do tick(io,self,s,t) end
assert(io.calls==1,"must enable only once per run")
assert(#LOGS==1)
''')

    def test_unsettled_altitude_restarts_the_timer(self):
        lua = self.lua()
        lua.execute('''
local io,self,s=make(false,true)
for t=0,8 do tick(io,self,s,t) end
io.vessel.verticalSpeed=0.5;tick(io,self,s,9)
io.vessel.verticalSpeed=0.0
for t=10,19.5,0.5 do tick(io,self,s,t) end
assert(io.calls==0,"timer must restart after a disturbance")
tick(io,self,s,20);assert(io.calls==1)
''')

    def test_far_from_target_or_not_ready_never_enables(self):
        lua = self.lua()
        lua.execute('''
local io,self,s=make(false,true);io.vessel.altitude=157
for t=0,30 do tick(io,self,s,t) end
assert(io.calls==0)
local io2,self2,s2=make(false,true);s2.phase="MAIN_LIFT"
for t=0,30 do tick(io2,self2,s2,t) end
assert(io2.calls==0)
''')

    def test_already_enabled_propulsion_is_left_alone(self):
        lua = self.lua()
        lua.execute('''
local io,self,s=make(true,true)
for t=0,30 do tick(io,self,s,t) end
assert(io.calls==0 and s.propulsionAutoDone)
''')

    def test_rejected_attempts_retry_every_two_seconds_until_accepted(self):
        lua = self.lua()
        lua.execute('''
local io,self,s=make(false,false)
for t=0,10 do tick(io,self,s,t) end
assert(io.calls==1 and not s.propulsionAutoDone and s.propulsionAutoReason)
for t=10.5,15,0.5 do tick(io,self,s,t) end
assert(io.calls==3,"retries every 2 s, got "..io.calls)
''')

    def test_hook_runs_in_the_hold_phase_after_hover_learning(self):
        self.assertIn(self.call, self.source)
        hold = self.source.index("pcall(self.rememberHoverOffset,self,io.vessel,s,actualRatio,now)")
        self.assertLess(hold, self.source.index(self.call))


if __name__ == "__main__":
    import unittest
    unittest.main()
