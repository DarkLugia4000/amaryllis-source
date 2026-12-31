"""Persistent state, cockpit presets, altitude limits and settings."""

# ======================================================================
# From test_persistence: Current-source and bundled persistence transactions with filesystem fault injection.
# ======================================================================
import functools
import json
import unittest
import project
from tests.test_builder import LuaRuntime, collected_checkout, table, python_value

HARNESS = r"""
FILES={}; FAIL=nil; FAILPATH=nil; CRASH=nil; FROZEN=false; SNAPSHOT=nil
local function operation(op,path)
    if FROZEN then error('filesystem interrupted') end
    if op==FAIL and (not FAILPATH or path==FAILPATH) then
        FAIL=nil; error('injected '..op..' '..path)
    end
    if op==CRASH then
        CRASH=nil; SNAPSHOT={};for k,v in pairs(FILES) do SNAPSHOT[k]=v end
        FROZEN=true;error('simulated power loss')
    end
end
fs={}
function fs.exists(p) operation('exists',p);return FILES[p]~=nil end
function fs.makeDir(p) operation('mkdir',p) end
function fs.getDir(p) return p:match('^(.*)/') or '' end
function fs.open(p,mode)
    operation('open-'..mode,p)
    if mode=='r' then
        if not FILES[p] then return nil,'missing '..p end
        return {readAll=function() operation('read',p);return FILES[p] end,close=function() end}
    end
    FILES[p]=''
    return {write=function(s) operation('write',p);FILES[p]=s end,
        close=function() operation('close',p) end}
end
function fs.delete(p) operation('delete',p);FILES[p]=nil end
function fs.move(a,b)
    operation('move',a)
    assert(FILES[a]~=nil,'missing move source '..a)
    assert(FILES[b]==nil,'move destination exists '..b)
    FILES[b]=FILES[a];FILES[a]=nil
    operation('moved',b)
end
function fs.getSize(p) return #assert(FILES[p]) end
function fs.isReadOnly() return false end
function fs.getFreeSpace() return 10000000 end
function fs.isDir() return false end
function fs.combine(a,b) return a:gsub('/+$','')..'/'..b:gsub('^/+','') end
textutils={serializeJSON=function(v) return encode(v) end,unserializeJSON=function(s) return decode(s) end}
os.getComputerID=function() return 0 end
os.epoch=function() return 10000 end
os.queueEvent=function() end
local function clone(v)
    if type(v)~='table' then return v end
    local r={};for k,x in pairs(v) do r[k]=clone(x) end;return r
end
function valid(v) return type(v)=='table' and type(v.gain)=='number' and v.gain>=.002 and v.gain<=.08 end
P='/avionics/data/speed-feedforward-v2.json'
STATE='/avionics/data/vessel-state.json'
OLD={gain=.022,bands={['1']=.024},unit='thrust_x_pressure_per_bps'}
NEW={gain=.03,bands={['1']=.032},unit='thrust_x_pressure_per_bps'}
function reset()
 FILES={};FILES[P]=textutils.serializeJSON(OLD);FILES[P..'.bak']=textutils.serializeJSON({gain=.02})
 FAIL=nil;FAILPATH=nil;CRASH=nil;FROZEN=false
 os.__amaryllisRemoteInstallLock=nil;os.__amaryllisRemotePermissions=nil
end
function thrust()
 local t=Modules.Thrust.new({thrust={speed_feedforward_per_bps=.031}})
 t:loadSpeedFeedforward();return t
end
function assertOld()
 local stored=Modules.Storage.readValidatedJson(P,valid)
 assert(stored and stored.gain==OLD.gain,'last valid learning survives')
end
DRIVE='disk';MOUNT='/disk'
peripheral={getNames=function() return {'drive'} end,hasType=function() return true end,
 wrap=function() return {isDiskPresent=function() return true end,hasData=function() return true end,
 getDiskID=function() return nil end,getDiskLabel=function() return 'remote' end,
 getMountPath=function() return MOUNT end} end}
disk={getMountPath=function() return MOUNT end,getID=function() return 9 end}
"""

CASES = {
 'steam_seed_is_used_only_when_no_bias_has_been_learned': r"""
reset()
local storage=Modules.Storage
local steam='/avionics/data/steam-level-bias.json'
assert(storage.writeJson('/avionics/data/level-bias.json',{schemaVersion=1,roll=98,pitch=99}))
assert(storage.readJson(steam)==nil)
FILES[steam]=textutils.serializeJSON({schemaVersion=1,roll=12,pitch=-6})
assert(storage.readJson(steam).pitch==-6)
assert(storage.writeJson(steam,{schemaVersion=1,roll=0,pitch=0}))
assert(storage.readJson(steam).pitch==0)
""",
 'debug_recording_choice_is_a_vessel_state_section': r"""
reset()
local s=Modules.Storage
local debug='/avionics/data/debug-recording.json'
assert(s.writeJson(debug,{schemaVersion=1,enabled=true}))
assert(s.readJson(debug).enabled==true)
assert(textutils.unserializeJSON(FILES[STATE]).sections.debugRecording.enabled==true)
assert(not FILES[debug],'kept in vessel-state.json, not a file of its own')
assert(s.writeJson(debug,{schemaVersion=1,enabled=false}))
assert(s.readJson(debug).enabled==false)
""",
 'combined_sections_survive_migration_and_alternating_saves': r"""
reset()
local s=Modules.Storage
local hover='/avionics/data/hover-offset.json'
local nav='/avionics/data/navigation.json'
local intent='/avionics/data/systems-intent.json'
FILES[hover]=textutils.serializeJSON({schemaVersion=1,bands={['160']={offset=.01}}})
assert(s.writeJson(nav,{schemaVersion=1,destination={x=1,z=2}}))
assert(s.writeJson(intent,{schemaVersion=1,active=true}))
assert(s.writeJson(P,NEW,nil,valid))
assert(s.readJson(hover).bands['160'].offset==.01)
assert(s.readJson(nav).destination.z==2 and s.readJson(intent).active)
assert(s.readJson(P).gain==NEW.gain and textutils.unserializeJSON(FILES[P]).gain==OLD.gain)
FILES[STATE]='broken'
assert(s.readJson(nav).destination.z==2 and not s.readJson(intent).active)
assert(s.writeJson(nav,{schemaVersion=1,destination={x=3,z=4}}))
assert(s.readJson(hover).bands['160'].offset==.01 and not s.readJson(intent).active)
""",
 'split_migrates_combined_state_and_keeps_pilot_file_independent': r"""
reset()
local s=Modules.Storage
local pilot='/avionics/data/control-presets.json'
local nav='/avionics/data/navigation.json'
local old='/avionics/data/persistent-state.json'
local pilotFile='/avionics/data/pilot-presets.json'
FILES[old]=textutils.serializeJSON({schemaVersion=1,sections={
 controlPresets={targets={speed=4}}, navigation={destination={x=1,z=2}}
},previous={}})
assert(s.readJson(pilot).targets.speed==4)
assert(s.writeJson(pilot,{targets={speed=5}}))
assert(not FILES[STATE])
assert(s.writeJson(P,NEW,nil,valid))
assert(s.readJson(nav).destination.z==2)
assert(s.readJson(pilot).targets.speed==5)
assert(not textutils.unserializeJSON(FILES[STATE]).sections.controlPresets)
assert(not textutils.unserializeJSON(FILES[pilotFile]).sections.navigation)
assert(textutils.unserializeJSON(FILES[old]).sections.controlPresets.targets.speed==4)
""",
'migration_preserves_inactive_authority_with_legacy_backup_only': r"""
reset()
local s=Modules.Storage
local intent='/avionics/data/systems-intent.json'
local remotes='/avionics/data/remotes.json'
FILES[intent..'.bak']=textutils.serializeJSON({schemaVersion=1,active=true})
FILES[remotes..'.remote-bak']=textutils.serializeJSON({schemaVersion=1,coreID=0,remotes={}})
assert(s.writeJson(P,NEW,nil,valid))
assert(s.readJson(intent)==nil)
local value,_,status=s.readJson(remotes)
assert(value==nil and status=='invalid')
""",
'learning_roundtrip': r"""
reset();local t=thrust();assert(t.speedFeedforward==.022 and t.speedFeedforwardBands[1]==.024)
assert(not t.speedFeedforwardLoadReason)
t:learnSpeedFeedforward(5,.06,100)
assert(not t.speedFeedforwardSaveReason)
local restarted=thrust();assert(restarted.speedFeedforward==t.speedFeedforward)
assert(restarted.speedFeedforwardBands[1]==t.speedFeedforwardBands[1])
assert(Modules.Storage.readJson(P..'.bak').gain==OLD.gain)
assert(not FILES[P..'.tmp'])
""",
'backup_validation_and_boundaries': r"""
for _,bad in ipairs({'broken','{}','{"gain":-1}','{"gain":0.03,"bands":{"16":0.03}}',
 '{"gain":0.03,"bands":{"1":999}}','{"gain":0.03,"unit":"other"}'}) do
 reset();FILES[P]=bad;FILES[P..'.bak']=textutils.serializeJSON(OLD)
 local t=thrust();assert(t.speedFeedforward==OLD.gain and t.speedFeedforwardLoadReason:find('recovered backup',1,true))
end
reset();FILES[P]=nil;FILES[P..'.bak']=textutils.serializeJSON(OLD);assert(thrust().speedFeedforward==OLD.gain)
for _,gain in ipairs({.002,.08}) do
 reset();FILES[P]=textutils.serializeJSON({gain=gain});assert(thrust().speedFeedforward==gain)
end
reset();FILES[P]='broken';FILES[P..'.bak']='broken'
assert(math.abs(thrust().speedFeedforward-.031*.55)<1e-12)
""",
'failed_learning_save_retains_memory_and_control': r"""
reset();local t=thrust();t.output=.37;t.direction=-1
FAIL='write';FAILPATH=STATE..'.tmp';t:learnSpeedFeedforward(5,.06,100)
assert(t.speedFeedforward>OLD.gain and t.speedFeedforwardBands[1]>.024)
assert(t.speedFeedforwardSaveReason and t.output==.37 and t.direction==-1)
assertOld()
t:learnSpeedFeedforward(5,.06,131);assert(not t.speedFeedforwardSaveReason)
assert(thrust().speedFeedforward==t.speedFeedforward)
""",
'write_failure_boundaries': r"""
for _,step in ipairs({{'mkdir','/avionics/data'},{'open-w',STATE..'.tmp'},{'write',STATE..'.tmp'},
 {'close',STATE..'.tmp'},{'read',STATE..'.tmp'},{'delete',STATE..'.bak'},{'move',STATE},{'move',STATE..'.tmp'}}) do
 reset();assert(Modules.Storage.writeJson(P,OLD,nil,valid));assert(Modules.Storage.writeJson(P,OLD,nil,valid))
 FAIL=step[1];FAILPATH=step[2]
 local ok=Modules.Storage.writeJson(P,NEW,nil,valid);assert(not ok,step[1])
 assertOld()
end
""",
'invalid_primary_never_replaces_valid_backup': r"""
reset();FILES[P]='broken';FILES[P..'.bak']=textutils.serializeJSON(OLD)
FAIL='move';FAILPATH=STATE..'.tmp'
assert(not Modules.Storage.writeJson(P,NEW,nil,valid));assertOld()
assert(Modules.Storage.readJson(P..'.bak').gain==OLD.gain)
assert(Modules.Storage.writeJson(P,NEW,nil,valid))
assert(Modules.Storage.readJson(P..'.bak').gain==OLD.gain)
""",
'existing_primary_read_error_aborts_before_rotation': r"""
reset();FILES[P..'.bak']=nil
local old=FILES[P];FAIL='read';FAILPATH=P
assert(not Modules.Storage.writeJson(P,NEW,nil,valid))
assert(FILES[P]==old and not FILES[P..'.bak']);assertOld()
""",
'interrupted_transaction_restarts_from_valid_data': r"""
for _,step in ipairs({'open-w','write','close','read','delete','move','moved'}) do
 reset();assert(Modules.Storage.writeJson(P,OLD,nil,valid));assert(Modules.Storage.writeJson(P,OLD,nil,valid));CRASH=step;pcall(Modules.Storage.writeJson,P,NEW,nil,valid)
 FROZEN=false;assertOld()
end
reset();assert(Modules.Storage.writeJson(P,OLD,nil,valid));CRASH='moved';pcall(Modules.Storage.writeJson,P,NEW,nil,valid)
FROZEN=false;assert(Modules.Storage.writeJson(P,NEW,nil,valid))
assert(thrust().speedFeedforward==NEW.gain)
""",
'readback_and_schema_rejection': r"""
reset();assert(not Modules.Storage.writeJson(P,{gain=-1},nil,valid));assertOld()
local original=fs.open
fs.open=function(p,m)
 local h=original(p,m)
 if m=='r' and p==STATE..'.tmp' then h.readAll=function() return '{"gain":-1}' end end
 return h
end
assert(not Modules.Storage.writeJson(P,NEW,nil,valid));assertOld()
""",
# Exercise actual destination writes and recorder startup against separate
# mounted media in both maintained source and the packaged runtime.
'multiple_drives_keep_waypoints_and_recording_separate': r"""
reset()
local mounts={waypoints='/disk2',debug='/disk',installer='/disk3'}
local ids={waypoints=12,debug=11,installer=13}
peripheral.getNames=function() return {'installer','debug','waypoints'} end
disk.getMountPath=function(name) return mounts[name] end
disk.getID=function(name) return ids[name] end
FILES['/disk2/amaryllis-destinations.json']=textutils.serializeJSON({schemaVersion=1,
    destinations={{name='Home',x=1,z=2}}})
FILES['/disk3/setup.lua']='installer'
fs.makeDir=function(p) FILES[p]='' end
local library=Modules.Destinations.new()
assert(library:refresh() and library.media.name=='waypoints')
local recorder=Modules.Debug.new({reserveBytes=0})
recorder:start({localID=0,session='test',config={}})
assert(recorder.medium.name=='debug' and recorder.path:find('/disk/amaryllis-logs/',1,true))
assert(library:change('save',nil,{name='Port',x=3,z=4}))
assert(#textutils.unserializeJSON(FILES['/disk2/amaryllis-destinations.json']).destinations==2)
assert(not FILES['/disk/amaryllis-destinations.json'])
-- Other inserted disks cannot redirect or interrupt the pinned recording.
mounts.extra='/disk4';ids.extra=14
peripheral.getNames=function() return {'extra','waypoints','debug','installer'} end
assert(pcall(recorder.checkMedia,recorder))
ids.debug=99
local ok,why=pcall(recorder.checkMedia,recorder)
assert(not ok and tostring(why):find('REMOVED OR REPLACED',1,true))
""",
'fresh_disk_labels_disambiguate_roles_and_ambiguous_media_fail': r"""
reset()
local mounts={a='/disk',b='/disk2'}
local labels={}
peripheral.getNames=function() return {'b','a'} end
disk.getMountPath=function(n) return mounts[n] end
disk.getID=function(n) return n=='a' and 1 or 2 end
disk.getLabel=function(n) return labels[n] end
local library=Modules.Destinations.new()
assert(not library:refresh() and library.reason:find('MULTIPLE',1,true))
local recorder=Modules.Debug.new()
assert(not pcall(recorder.media,recorder))
labels.a='amaryllis-debug';labels.b='amaryllis-waypoints'
assert(library:refresh() and library.media.name=='b')
assert(recorder:media().name=='a')
-- A purpose/content conflict must never silently repurpose another subsystem's disk.
FILES['/disk/amaryllis-destinations.json']='{}'
assert(not pcall(recorder.media,recorder))
labels.a=nil;labels.b=nil
FILES['/disk/amaryllis-destinations.json']=nil
FILES['/disk/amaryllis-logs']=''
assert(library:refresh() and library.media.name=='b')
assert(recorder:media().name=='a')
FILES['/disk2/amaryllis-destinations.json.bak']=textutils.serializeJSON({schemaVersion=1,
 destinations={{name='Backup',x=3,z=4}}})
assert(library:refresh() and library.entries[1].name=='Backup')
FILES['/disk/amaryllis-destinations.json']=textutils.serializeJSON({schemaVersion=1,destinations={}})
FILES['/disk/amaryllis-logs']=nil
assert(not library:refresh() and library.reason:find('MULTIPLE DESTINATION',1,true))
-- Legacy media holding both folders remains usable when it is the only choice.
mounts.b=nil
FILES['/disk/amaryllis-logs']=''
assert(library:refresh() and library.media.name=='a')
assert(recorder:media().name=='a')
fs.isReadOnly=function() return true end
assert(library:refresh() and not library.writable)
local ok,why=pcall(recorder.media,recorder)
assert(not ok and tostring(why):find('READ ONLY',1,true))
""",
 'update_disks_are_left_to_core_updates': r"""
reset()
local mounts={a='/disk',b='/disk2'}
local labels={a='amaryllis-update'}
peripheral.getNames=function() return {'a','b'} end
disk.getMountPath=function(n) return mounts[n] end
disk.getID=function(n) return n=='a' and 1 or 2 end
disk.getLabel=function(n) return labels[n] end
-- A disk labelled amaryllis-update is skipped; the blank disk serves both writers.
local library=Modules.Destinations.new()
assert(library:refresh() and library.media.name=='b')
local recorder=Modules.Debug.new()
assert(recorder:media().name=='b')
-- An unlabelled disk holding an update transaction is skipped as well.
labels.a=nil
FILES['/disk/amaryllis-update']=''
assert(library:refresh() and library.media.name=='b')
assert(recorder:media().name=='b')
-- Update content beside waypoints is a conflict for both writers.
mounts.b=nil
FILES['/disk/amaryllis-destinations.json']=textutils.serializeJSON({schemaVersion=1,destinations={}})
assert(not library:refresh())
assert(not pcall(recorder.media,recorder))
""",
 'core_names_disks_after_successful_use_and_preserves_custom_labels': r"""
reset()
local labels={};local writes=0
local mounts={a='/disk'}
peripheral.getNames=function() return {'a','b'} end
disk.getMountPath=function(n) return mounts[n] end
disk.getID=function(n) return n=='a' and 1 or 2 end
disk.getLabel=function(n) return labels[n] end
disk.setLabel=function(n,value) labels[n]=value;writes=writes+1 end
fs.makeDir=function(p) FILES[p]='' end
local library=Modules.Destinations.new()
assert(library:refresh() and writes==0,'browsing a blank disk must not claim it')
assert(library:change('save',nil,{name='Home',x=1,z=2}))
assert(labels.a=='amaryllis-waypoints' and writes==1)
mounts.b='/disk2'
local recorder=Modules.Debug.new({reserveBytes=0})
recorder:start({localID=0,session='test',config={}})
assert(labels.b=='amaryllis-debug' and writes==2)
assert(pcall(recorder.checkMedia,recorder))
library:refresh();recorder:checkMedia()
assert(writes==2,'labels are not repeatedly rewritten')
labels.a='My ports'
assert(library:change('save',nil,{name='Port',x=3,z=4}))
assert(labels.a=='My ports' and writes==2)
labels.a=nil
assert(library:refresh() and labels.a=='amaryllis-waypoints','existing libraries are named when read')
-- A failed label write must leave the valid library usable.
labels.a=nil
disk.setLabel=function() error('label write failed') end
assert(library:change('save',nil,{name='Third',x=5,z=6}))
assert(#library.entries==3 and labels.a==nil)
-- Original single-disk mixed media retains its shared purpose.
mounts.b=nil;FILES['/disk/amaryllis-logs']=''
assert(library:refresh() and labels.a==nil)
""",
'destination_replacement_and_interrupted_rename': r"""
reset();local path='/disk/amaryllis-destinations.json'
FILES[path]=textutils.serializeJSON({schemaVersion=1,destinations={{name='Home',x=1,z=2}}})
local lib=Modules.Destinations.new();assert(lib:change('save',nil,{name='Port',x=3,z=4}))
assert(#lib.entries==2 and lib.entries[1].name=='Home')
FAIL='move';FAILPATH=path..'.tmp'
assert(not lib:change('rename',2,{name='Harbour'}))
assert(lib:refresh() and #lib.entries==2 and lib.entries[2].name=='Port')
assert(lib:change('rename',2,{name='Harbour'}))
assert(lib.entries[1].name=='Home' and lib.entries[2].name=='Harbour')
""",
}


CASES.update({
'remote_activation_and_pairing_preserved': r"""
reset();FILES['/avionics/remote_client.lua']='return 1'
FILES['/disk/startup.lua']='print("original")'
local result=Modules.Remote.install(Modules.Remote.inspect('drive'))
assert(FILES['/disk/remote/original-startup.lua']=='print("original")')
local active=FILES['/disk/remote/active.json'];local cfg=FILES['/disk/amaryllis-remote.json']
local record=Modules.Storage.readJson('/avionics/data/remotes.json')
record.remotes[result.pairID].flightAllowed=true
record.remotes[result.pairID].managementAllowed=true
assert(Modules.Storage.writeJson('/avionics/data/remotes.json',record))
FILES['/avionics/remote_client.lua']='return 3'
result=Modules.Remote.install(Modules.Remote.inspect('drive'))
local boot=FILES["/disk/startup.lua"]
local invoked={}
local env={fs={combine=fs.combine,exists=function(path)return path=="/startup.lua" end},
 shell={run=function(path) invoked[#invoked+1]=path end}}
for _,path in ipairs({"startup.lua","disk/startup.lua","disk2/startup.lua","disk3/startup.lua"}) do
 env.shell.getRunningProgram=function()return path end
 assert(load(boot,"startup","t",env))()
end
assert(table.concat(invoked,",")=="/remote/start.lua,/startup.lua,/startup.lua,/startup.lua")
FILES["/disk/startup.lua"]='-- AMARYLLIS REMOTE STARTUP\nshell.run("/remote/start.lua")\n'
result=Modules.Remote.install(Modules.Remote.inspect("drive"))
assert(FILES["/disk/startup.lua"]==boot)
local before=textutils.unserializeJSON(cfg)
local after=textutils.unserializeJSON(FILES['/disk/amaryllis-remote.json'])
assert(after.pairID==before.pairID and after.token==before.token and after.coreID==before.coreID)
if not BUNDLED then assert(FILES['/disk/remote/active.json']~=active) end
assert(Modules.Storage.readJson('/avionics/data/remotes.json').remotes[result.pairID].controlAllowed)
assert(os.__amaryllisRemotePermissions[result.pairID] and not os.__amaryllisRemoteInstallLock)
assert(FILES['/disk/remote/original-startup.lua']=='print("original")')
""",
'remote_failed_activation_restores_registry_and_permissions': r"""
reset();FILES['/avionics/remote_client.lua']='return 1'
FILES['/disk/startup.lua']='original()'
local registry={schemaVersion=1,coreID=0,remotes={prior={token=string.rep('a',64),controlAllowed=true}}}
local old=textutils.serializeJSON(registry);FILES['/avionics/data/remotes.json']=old
os.__amaryllisRemotePermissions={prior=true}
FAIL='write';FAILPATH='/disk/remote/active.json.remote-tmp'
local ok=pcall(Modules.Remote.install,Modules.Remote.inspect('drive'));assert(not ok)
assert(FILES['/disk/startup.lua']=='original()' and not FILES['/disk/amaryllis-remote.json'])
assert(FILES['/avionics/data/remotes.json']==old and not os.__amaryllisRemoteInstallLock)
assert(Modules.Storage.readJson('/avionics/data/remotes.json').remotes.prior.controlAllowed)
local n=0;for _ in pairs(os.__amaryllisRemotePermissions) do n=n+1 end
assert(n==1 and os.__amaryllisRemotePermissions.prior,'restore in-memory permissions with registry')
""",
'remote_grant_is_restored_on_each_core_boot': r"""
reset()
local path='/avionics/data/remotes.json'
FILES[path]=textutils.serializeJSON({schemaVersion=1,coreID=0,remotes={
    full={token=string.rep('a',64),flightAllowed=true,managementAllowed=true},
    apOnly={token=string.rep('b',64),flightAllowed=true},
    managementOnly={token=string.rep('c',64),managementAllowed=true}
}})
os.pullEventRaw=function() return coroutine.yield() end
peripheral.getNames=function() return {} end
os.getComputerLabel=function() return "core" end
local reply,previousRednet=nil,rednet
rednet={send=function(_,packet) reply=packet end}
local function boot()
    os.__amaryllisRemotePermissions=nil
    local server=coroutine.create(Modules.Remote.serve)
    assert(coroutine.resume(server,nil,function(_,pair,packet)
        return {action=packet.action,access=os.__amaryllisRemotePermissions[pair]}
    end))
    return os.__amaryllisRemotePermissions,server
end
local function request(server,action,bootID)
    reply=nil
    local packet={v=1,pairID='apOnly',token=string.rep('b',64),requestID=action,
        action=action,boot=bootID,sentAt=os.epoch('utc')}
    assert(coroutine.resume(server,'rednet_message',7,packet,Modules.Remote.protocol))
    assert(reply)
    return reply
end
local permissions,server=boot()
assert(permissions.full and not permissions.apOnly and not permissions.managementOnly)
Modules.Remote.setAccess('apOnly',true)
Modules.Remote.setAccess('full',false)
local priorBoot=request(server,'hello').boot
permissions,server=boot()
assert(not permissions.full and permissions.apOnly and not permissions.managementOnly)
assert(not request(server,'manage_start',priorBoot).ok)
local hello=request(server,'hello')
assert(hello.ok and hello.boot~=priorBoot)
for _,action in ipairs({'remote_status','ap_status','ap_send','manage_start','update_check'}) do
    local response=request(server,action,hello.boot)
    assert(response.ok and response.data.access and response.data.action==action)
end
local access=Modules.Remote.accessList()
assert(access[1].pair=='apOnly' and access[1].id==7 and access[1].allowed)
assert(access[1].token==nil)
local reviewed=access[1]
Modules.Remote.setAccess('apOnly',false)
local accepted,reason=pcall(Modules.Remote.setAccess,'apOnly',false,reviewed)
assert(not accepted and reason:find('Remote changed',1,true))
assert(not os.__amaryllisRemotePermissions.apOnly)
Modules.Remote.setAccess('apOnly',true)
local saved=Modules.Storage.readJson(path).remotes
assert(saved.apOnly.controlAllowed and not saved.full.controlAllowed)
assert(saved.apOnly.flightAllowed==nil and saved.apOnly.managementAllowed==nil)
Modules.Remote.setAccess("apOnly",{navigation=true,core=false,flight=true})
assert(os.__amaryllisRemotePermissions.apOnly=="NF")
local refreshed=Modules.Remote.accessList()
for _,entry in ipairs(refreshed) do
 if entry.pair=="apOnly" then
  assert(entry.rights=="NF")
  Modules.Remote.setAccess(entry.pair,"delete",entry)
 end
end
assert(not Modules.Storage.readJson(path).remotes.apOnly and not os.__amaryllisRemotePermissions.apOnly)
assert(not os.__amaryllisRemoteRegistry.apOnly and not pcall(Modules.Remote.setAccess,"apOnly",true))
rednet=previousRednet
""",
'remote_protected_media_identifies_mount': r"""
reset()
FILES['/disk/installer.lua']='protected'
local ok,why=pcall(Modules.Remote.inspect,'drive')
assert(not ok and why=="Protected file: /disk/installer.lua",tostring(why))
assert(FILES['/disk/installer.lua']=='protected')
""",
'remote_media_change_stops_before_activation': r"""
reset();FILES['/avionics/remote_client.lua']='return 1'
FILES['/disk/startup.lua']='original()'
local move=fs.move
fs.move=function(a,b)
 move(a,b)
 if b:find('/remote/releases/',1,true) then FILES['/disk/remote/installing.json']='different medium' end
end
assert(not pcall(Modules.Remote.install,Modules.Remote.inspect('drive')))
assert(FILES['/disk/startup.lua']=='original()' and not FILES['/disk/remote/active.json'])
assert(FILES['/disk/remote/installing.json']=='different medium' and not os.__amaryllisRemoteInstallLock)
""",
})

@functools.cache
def _persistence_fixture():
    """Collect the core avionics sources and pack the persistence-test bundle once per process.

    Reads: every avionics/*.lua file from project.source_files() and the runtime loader
    asset. Produces (sources, entry, loader, bundle): sources maps '/avionics/<name>.lua'
    to file bytes, entry is the Lua chunk that requires the modules under test, and
    bundle is the packed form of sources plus entry. The values are bytes, so callers
    cannot change them; PersistenceTests.setUpClass gives each class its own copy of
    the sources dict.
    """
    sources={('/'+k):v for k,v in project.source_files().items() if k.endswith('.lua') and k.startswith('avionics/')}
    entry=b"return {Thrust=require('avionics.thrust'),Storage=require('avionics.storage'),Destinations=require('avionics.destinations'),Debug=require('avionics.debug_recorder'),Media=require('avionics.media'),Remote=require('avionics.remote_install')}"
    loader=(project.HOME/'assets/runtime-loader.lua').read_bytes()
    bundle=project.builder_module().bundling.pack({**sources,'/avionics/main.lua':entry},loader,role='persistence-test',entry='/avionics/main.lua')
    return sources,entry,loader,bundle


class PersistenceTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        # Many test classes call this to borrow runtime(); the sources and bundle are
        # collected once per process by _persistence_fixture.
        sources,cls.entry,cls.loader,cls.bundle=_persistence_fixture()
        cls.sources=dict(sources)

    def runtime(self,bundled):
        lua=LuaRuntime(unpack_returned_tuples=True)
        from tests.test_builder import preload_endpoint_modules
        preload_endpoint_modules(lua)
        lua.globals().BUNDLED=bundled
        lua.globals().encode=lambda v:json.dumps(python_value(v),allow_nan=False,separators=(',',':'))
        def decode(s):
            try:return table(lua,json.loads(s))
            except (ValueError,TypeError):return None
        lua.globals().decode=decode
        lua.execute(HARNESS)
        if bundled:
            lua.execute('Modules=assert(load(...))()',self.bundle.decode())
        else:
            lua.globals().SOURCES=table(lua,{k:v.decode() for k,v in self.sources.items()})
            lua.execute("local loaded={};function require(n) if loaded[n] then return loaded[n] end;if package.preload[n] then loaded[n]=package.preload[n]();return loaded[n] end;loaded[n]=assert(load(assert(SOURCES['/'..n:gsub('%.','/')..'.lua'],n),'@'..n))();return loaded[n] end")
            lua.execute('Modules=assert(load(...))()',self.entry.decode())
        return lua

for name,body in CASES.items():
    def test(self,body=body):
        for bundled in (False,True):
            with self.subTest(bundled=bundled):self.runtime(bundled).execute(body)
    setattr(PersistenceTests,'test_'+name,test)


# ======================================================================
# From test_persistent_modes: Persistent pilot modes against real Flight, Controls, AP and Presets modules.
# ======================================================================
from pathlib import Path
import json,sys,unittest
ROOT=Path(__file__).resolve().parents[1];HOME=ROOT/'disk-builder'
sys.path.insert(0,str(HOME))
from tests.test_builder import LuaRuntime, table
BASE=ROOT/'source/core'
def sources():
 names=['controls.lua','autopilot.lua','anchor.lua','flight.lua','control_presets.lua','remote_ap.lua']
 return {'/avionics/'+name:(BASE/'avionics'/('navigation' if name=='autopilot.lua' else '')/name).read_bytes()for name in names}
def fixture_source():
 """Load the isolated flight/control fixture used by the persistence cases."""
 return (ROOT/'tests/fixtures/flight-control.lua').read_text(encoding='utf-8')

MODE_TESTS={
'persist_before_ack':r'''
local io,f,p,clock=setup()
local ok,why=f:request(io,{type="cockpit_mode",axis="heading",mode="SEL"},10)
check(ok,why)
check(store[p.path]and store[p.path].modes.heading=="SEL","heading durable before mode acknowledgement")
ok,why=f:request(io,{type="cockpit_mode",axis="throttle",mode="SEL"},10)
check(ok,why)
check(store[p.path].modes.throttle=="SEL","speed mode durable before acknowledgement")
local n=writes;p:update(io,f,10.1);check(writes==n,"unchanged state does not rewrite disk")
''',
'core_reboot':r'''
local io,f,p,clock=setup();selected(io,f,p,clock)
local disk=clone(store)
io,f,p,clock=setup(disk);f.enabled=false;f.systems.run=nil
sample(io,clock,11);p:update(io,f,11)
check(f.controls.modes.heading=="SEL"and f.controls.modes.throttle=="SEL","SEL restored after core reboot")
check(f.controls.targets.heading==120 and f.controls.targets.speed==4,"both selected targets restored")
check(f.controls.targets.altitude==160,"selected altitude retained")
check(not f.enabled and p.awaitResume and f.controls.request==0,"restore does not start ship or apply lever demand")
''',
'navigator_reboot':r'''
local io,f,p,clock=setup();selected(io,f,p,clock)
local c=f.controls
f:bridgeRequest(io,{boot="old-bridge",seq=1,action={type="cockpit_mode",axis="heading",mode="SEL"}},10)
f:bridgeRequest(io,{boot="new-bridge",seq=1,action={type="cockpit_mode",axis="heading",mode="SEL"}},10)
check(c.modes.heading=="SEL"and c.modes.throttle=="SEL","navigator reboot keeps core-owned modes")
check(c.targets.heading==120 and c.targets.speed==4,"navigator reboot keeps selected values")
''',
'faults':r'''
local io,f,p,clock=setup();selected(io,f,p,clock)
local c=f.controls
io.inputs.valid=false;sample(io,clock,11);c:update(io,11);p:update(io,f,11)
check(c.modes.heading=="SEL"and c.modes.throttle=="SEL","input loss keeps modes")
check(c.targets.heading==120 and c.targets.speed==4,"input loss keeps targets")
io.identityReady=false;sample(io,clock,12);c:update(io,12);p:update(io,f,12)
check(c.request==0 and c.yaw==0,"identity fault clears live requests")
check(c.modes.heading=="SEL"and store[p.path].modes.heading=="SEL","identity fault cannot erase selection")
io.identityReady=true;io.inputs.valid=true
sample(io,clock,13,{"prop_forward",15});c.requireNeutral=true;c:update(io,13)
check(c.request==0 and c.requireNeutral,"held input cannot bypass recovery neutral gate")
sample(io,clock,14,{"prop_forward",0});c:update(io,14)
check(c.modes.heading=="SEL"and c.modes.throttle=="SEL","fresh recovery retains modes")
''',
'ap_fault':r'''
local io,f,p,clock=setup();selected(io,f,p,clock)
local c=f.controls;local ap=f:ensureAutopilot(io)
ap.active=true;ap.state="CRUISE";c.request=1;c.yaw=.4
ap:cancel(io,c,"TELEMETRY FAILURE")
check(not ap.active and c.request==0 and c.yaw==0,"AP fault clears demands")
check(c.modes.heading=="SEL"and c.modes.throttle=="SEL","AP fault keeps pilot-selected modes")
check(c.targets.heading==120 and c.targets.speed==4,"AP fault keeps selected values")
check(not c.requireNeutral,"AP fault hands the levers over at their position")
p:update(io,f,10)
check(store[p.path].modes.heading=="SEL"and store[p.path].modes.throttle=="SEL","fault does not save MANUAL defaults")
''',
'anchor_release':r'''
local io,f,p,clock=setup();selected(io,f,p,clock)
local anchor=Anchor.new(io.config)
local c=f.controls
c.request=.75
c.holds.speed={start=9}
check(not anchor:engage(io,10,{x=0},c),"a waypoint without Z cannot engage the anchor")
check(c.targets.speed==4 and c.request==.75 and c.holds.speed~=nil,"rejected capture leaves pilot selections intact")
check(anchor:engage(io,10,nil,c),"anchor captures the pilot's position")
check(c.targets.speed==0 and c.request==0 and not c.holds.speed,"capture clears selected speed and RPM input")
check(c.targets.heading==120 and c.targets.altitude==160,"heading and altitude stay selected")
local saved=anchor:checkpoint()
anchor:cancel(f.controls,"RELEASED")
check(f.controls.modes.heading=="SEL"and f.controls.modes.throttle=="SEL","anchor release does not force DIRECT")
check(f.controls.targets.speed==0 and f.controls.targets.heading==120,"release keeps speed at zero")
c.targets.speed=6;c.request=-.5
check(anchor:restore(saved,c) and c.targets.speed==0 and c.request==0,"restoration clears legacy drive targets")
io.positionAnchor=anchor
io.vessel.forwardSpeed=3
check(c:mode(io,{axis="throttle",mode="DIRECT"},10))
check(c:mode(io,{axis="throttle",mode="SEL"},10))
check(c.targets.speed==0,"switching to SEL under anchor does not capture drift speed")
anchor:cancel(c,"RELEASED")
check(f.controls.requireNeutral,"anchor release requires neutral")
''',
'launch_disconnect':r'''
local io,f,p,clock=setup();selected(io,f,p,clock)
local run={phase="MAIN_LIFT",launchLevelTarget=160}
f.systems.run=run
sample(io,clock,11,{"ap_disconnect",15});f.controls:update(io,11)
check(not run.disconnectRequested and f.controls.targets.speed==4,"no release on the ground")
run.launchAirborne=true
sample(io,clock,11.1,{"ap_disconnect",15});f.controls:update(io,11.1)
check(not run.disconnectRequested,"held click cannot cancel at liftoff")
sample(io,clock,11.2,{"ap_disconnect",0});f.controls:update(io,11.2)
sample(io,clock,11.3,{"ap_disconnect",15});f.controls:update(io,11.3)
check(run.disconnectRequested and f.controls.targets.speed==4,"launch owns disconnect")
''',
'disconnect_sample':r'''
local io,f,p,clock=setup();selected(io,f,p,clock)
local ap=f:ensureAutopilot(io);ap.active=true;io.autopilot=ap
sample(io,clock,11,{"ap_disconnect",15});f.controls:update(io,11)
check(ap.active and ap.state=="HANDOVER" and ap.handover,"disconnect starts the settling handover")
check(f.controls.altitudeHandover==true,"the lift loop aims for zero vertical speed")
check(f.controls.targets.speed==4,"disconnect sample is not reused as zero-speed shortcut")
check(f.controls.disconnectLatch,"held disconnect click is latched")
sample(io,clock,11.2,{"ap_disconnect",0});f.controls:update(io,11.2)
sample(io,clock,11.4,{"ap_disconnect",15});f.controls:update(io,11.4)
check(not ap.active and not ap.handover,"a second click hands over at once")
check(f.controls.altitudeHandover==nil,"altitude hold returns to its target")
check(f.controls.modes.heading=="SEL"and f.controls.modes.throttle=="SEL","disconnect keeps modes")
check(f.controls.targets.speed==4,"the second click is not the zero-speed shortcut")
check(f.controls.request==0 and f.controls.disconnectLatch,"held disconnect click is latched")
''',
'explicit_change':r'''
local io,f,p,clock=setup();selected(io,f,p,clock)
local ok,why=f:request(io,{type="cockpit_mode",axis="heading",mode="MANUAL"},10)
check(ok,why);check(store[p.path].modes.heading=="MANUAL","explicit MANUAL persists immediately")
ok,why=f:request(io,{type="cockpit_mode",axis="throttle",mode="DIRECT"},10)
check(ok,why);check(store[p.path].modes.throttle=="DIRECT","explicit DIRECT persists immediately")
local disk=clone(store);io,f,p,clock=setup(disk)
sample(io,clock,11);p:update(io,f,11)
check(f.controls.modes.heading=="MANUAL"and f.controls.modes.throttle=="DIRECT","explicit choices survive reboot")
''',
'restore_and_identity':r'''
local io,f,p,clock=setup();selected(io,f,p,clock);local disk=clone(store)
io,f,p,clock=setup(clone(disk))
sample(io,clock,11,{"prop_forward",15});p:update(io,f,11)
check(not p.pending and f.controls.modes.throttle=="SEL","restore applies with the lever held")
io,f,p,clock=setup(clone(disk));io.vessel.uuid="different-vessel";io.vessel.heading=275;io.vessel.forwardSpeed=1.5;io.vessel.altitude=140
f.enabled=false;f.systems.run=nil
sample(io,clock,11);p:update(io,f,11)
check(f.controls.modes.heading=="SEL"and f.controls.modes.throttle=="SEL","a new vessel ID keeps both modes")
check(f.controls.targets.heading==275 and f.controls.targets.speed==1.5,"a new vessel ID rereads SEL targets")
check(f.controls.targets.altitude==160,"reassembly retains the preselected launch height")
sample(io,clock,12,{"altitude_up",15});f.controls:update(io,12)
check(f.controls.targets.altitude==161 and not f.enabled,"preselect while stopped")
check(p.awaitResume and f.controls.request==0,"reread SEL is still held until START SYSTEMS is READY")
io,f,p,clock=setup(clone(disk));io.localID=36
sample(io,clock,11);p:update(io,f,11)
check(f.controls.modes.heading~="SEL","another core computer cannot inherit the saved modes")
''',
'save_retry':r'''
local io,f,p,clock=setup();fail=true
local ok=f:request(io,{type="cockpit_mode",axis="heading",mode="SEL"},10)
check(ok and p.saveError,"save failure visible without discarding chosen mode")
fail=false;sample(io,clock,11);p:update(io,f,11)
check(store[p.path].modes.heading=="SEL"and not p.saveError,"save retries and clears error")
''',
'finite_json_and_backup':r'''
local io,f,p,clock=setup();selected(io,f,p,clock)
local document=clone(store[p.path]);document.targets.speed=0/0
check(not p:valid(document),"non-finite selected speed refused")
local disk={[p.path..".bak"]=clone(store[p.path])}
io,f,p,clock=setup(disk);sample(io,clock,11);p:update(io,f,11)
check(f.controls.modes.heading=="SEL","validated JSON backup can restore selection")
'''
}
def runtime():
 lua=LuaRuntime(unpack_returned_tuples=True)
 lua.globals().CONFIG=table(lua,json.loads((BASE/'avionics/config.json').read_bytes()))
 lua.globals().package.path=(BASE/'?.lua').as_posix()+';'+lua.globals().package.path
 project.register_source_module_aliases(lua, project.ROOT)
 for path,body in sources().items():
  name='avionics.'+Path(path).stem
  lua.execute('local name,source=...;package.preload[name]=function()return assert(load(source))()end',name,body.decode('utf-8'))
 return lua
class PersistentModesTests(unittest.TestCase):
 """Each TESTS case runs as its own test against the current control modules."""

 def test_remote_altitude_selects_the_cockpit_target_and_respects_authority(self):
  lua=runtime()
  lua.execute(fixture_source()+r"""
local io,f,ops,packet,execute,clock,permissions=fixture()
local limits=f.config
local selected=f.controls.targets
local function request(y)
    local nav=ops:status("one")
    return packet("manage_altitude",{previousY=nav.selectedAltitude,targetY=y,altitudeMode=nav.altitudeMode or "HOLD"})
end
local function rejected(p,fragment)
    local before=selected.altitude
    local outcome,ack=execute(p)
    local result=ack.status=="REJECTED" and ack or outcome
    assert(result.status=="REJECTED" and result.reason:find(fragment,1,true),tostring(result.reason))
    assert(selected.altitude==before)
end
f.enabled=false
local info=ops:status("one")
assert(info.altitudeMode=="PRESET" and info.minimumY==limits.minimum_world_y and info.maximumY==limits.altitude_ceiling)
local command=request(155)
local result=execute(command)
assert(result.status=="ACCEPTED",result.reason)
assert(selected.altitude==155 and not f.enabled and not f:activeSystemsRun())
assert(f:systemsTarget(io)==155)
rejected(request(limits.minimum_world_y-1),"LIMITS")
rejected(request(limits.altitude_ceiling+1),"LIMITS")
rejected(request(0/0),"INVALID ALTITUDE")
rejected(request("125"),"INVALID ALTITUDE")
local prelaunch=request(160)
f.enabled=true
local run={phase="READY",airborne=true,target=155}
f.systems.run=run
local guarded=0
function f:systemsGuard(ship,now,live)
    assert(ship==io and now==clock.now and live==run)
    guarded=guarded+1
    return true
end
rejected(prelaunch,"SELECTION CHANGED")
io.positionAnchor={active=true}
local accepted=request(185)
assert(execute(accepted).status=="ACCEPTED")
assert(guarded==1 and selected.altitude==185 and io.positionAnchor.active)
selected.altitude=190
assert(execute(accepted).status=="ACCEPTED" and selected.altitude==190 and guarded==1)
local pending=request(180)
assert(ops:request(63,"one",pending).status=="PENDING")
selected.altitude=199
ops:step(clock.now)
assert(ops:request(63,"one",{action="remote_result",commandID=pending.commandID}).status=="REJECTED")
assert(selected.altitude==199)
local pilot=request(185)
io.inputs.raw.altitude_up=15
rejected(pilot,"PILOT ALTITUDE")
io.inputs.raw.altitude_up=0
local manual=request(180)
io.autopilot={active=true}
rejected(manual,"AP CONTROLS")
io.autopilot=nil
run.phase="MAIN_LIFT"
assert(ops:status("one").altitudeMode=="LAUNCH")
assert(execute(request(180)).status=="ACCEPTED" and selected.altitude==180 and guarded==2)
run.phase="READY"
f.systemsPaused={}
assert(ops:status("one").altitudeMode=="PRESET")
assert(execute(request(175)).status=="ACCEPTED" and selected.altitude==175 and guarded==2)
f.systemsPaused=nil
io.vessel.at=-50
rejected(request(180),"FRESH ALTITUDE")
io.vessel.at=clock.now
function f:systemsGuard() return false,"LIFT GUARD FAILED" end
rejected(request(180),"LIFT GUARD FAILED")
permissions.one=false
rejected(request(180),"REMOTE ACCESS")
""")

 def test_pocket_uses_flight_checks_and_a_shared_grant(self):
  lua=runtime()
  lua.execute(fixture_source()+r"""
local io,f,p,clock=setup()
local grant=false
local ops=Ops.new(io,f,{
    epoch=function() return clock.epoch end,
    permission=function(pair) return grant and pair=="pocket" end
})
local function request(action,id)
    return ops:request(2,"pocket",{action=action,commandID=id,coreSession=io.session,
        pilotRevision=ops.pilotRevision or 0,sentAt=clock.epoch})
end
local function result(id)
    return request("remote_result",id)
end
io.vessel.position={x=704.2,z=-543.4}
io.vessel.verticalSpeed=0
assert(ops:status("pocket").x==704.2 and ops:status("pocket").z==-543.4)
os.__amaryllisRuntime={session=io.session,publishedAt=os.clock(),running=true,
    snapshot={faults={"FR: LIFT FAULT","CHECK BOILER EFFICIENCY","FR: LIFT FAULT"},
        emergencyLift={latched=true}}}
local issues=ops:status("pocket").issues
assert(#issues==3 and issues[1].tone=="red" and issues[2].text=="FR: LIFT FAULT" and issues[3].tone=="yellow")
os.__amaryllisRuntime.publishedAt=os.clock()-5
assert(ops:status("pocket").issues==nil,"stale Core reports cannot claim status clear")
io.vessel.positionUnavailable=true
assert(ops:status("pocket").x==nil and ops:status("pocket").z==nil)
assert(request("manage_start","start").status=="REJECTED")
assert(request("ap_cancel","no_ap").status=="REJECTED")
local saved=os.__amaryllisRemotePermissions
os.__amaryllisRemotePermissions={pocket="N"}
local scoped=Ops.new(io,f)
assert(scoped.permission("pocket","ap_cancel") and scoped.permission("pocket","manage_anchor"))
assert(not scoped.permission("pocket","manage_stop") and not scoped.permission("pocket","update_install"))
os.__amaryllisRemotePermissions.pocket="CF"
assert(not scoped.permission("pocket","manage_altitude") and scoped.permission("pocket","manage_pause"))
assert(scoped.permission("pocket","update_check"))
os.__amaryllisRemotePermissions.pocket=nil
assert(not scoped.permission("pocket","update_install") and not scoped.permission("pocket"))
os.__amaryllisRemotePermissions=saved
grant=true
assert(ops:status("pocket").access and ops:status("pocket").permitted and ops:status("pocket").management)
assert(request("ap_cancel","granted_ap").status=="PENDING")
ops:step(10)
assert(result("granted_ap").status=="REJECTED")
local previousSession=io.session
io.session="rebooted-core"
local rebooted=Ops.new(io,f,{
    epoch=function() return clock.epoch end,
    permission=function(pair) return grant and pair=="pocket" end
})
assert(rebooted:status("pocket").access)
local old={action="manage_stop",commandID="old",coreSession=previousSession,pilotRevision=0,sentAt=clock.epoch}
assert(rebooted:request(2,"pocket",old).status=="REJECTED")
old.coreSession=io.session
assert(rebooted:request(2,"pocket",old).status=="PENDING")
ops=rebooted
ops:step(10)
assert(request("manage_start","start").status=="PENDING")
ops:step(10)
assert(result("start").status=="REJECTED","remote start must run the flight preflight")
f.stopReview={token="onboard",expires=40}
assert(request("manage_stop","onboard").status=="PENDING")
ops:step(10)
assert(result("onboard").reason=="ONBOARD STOP REVIEW ACTIVE" and f.stopReview.token=="onboard")
f.stopReview=nil
local original=f.request
local calls={}
function f:request(ship,action,now)
    calls[#calls+1]=action.type
    if action.type=="systems_stop_confirm" then
        assert(self.stopReview and self.stopReview.token==action.token)
        return false,"STOP GATE REJECTED"
    end
    return original(self,ship,action,now)
end
assert(request("manage_stop","stop").status=="PENDING")
ops:step(10)
assert(result("stop").reason=="STOP GATE REJECTED")
assert(table.concat(calls,",")=="systems_stop,systems_stop_confirm")
assert(request("manage_stop","stop").status=="REJECTED" and #calls==2)
assert(request("manage_pause","pause").status=="PENDING")
grant=false
ops:step(10)
assert(result("pause").reason=="REMOTE ACCESS REVOKED" and #calls==2)
""")

 def test_pocket_update_work_runs_outside_flight_and_rechecks_authority(self):
  lua=runtime()
  lua.execute(fixture_source()+r"""
local io,f,p,clock=setup()
local grant=true
local wake=0
os.queueEvent=function(event) assert(event=="amaryllis_remote_update");wake=wake+1 end
local ops=Ops.new(io,f,{epoch=function() return clock.epoch end,permission=function() return grant end})
local function submit(action,id,release)
    local response=ops:request(2,"pocket",{action=action,commandID=id,coreSession=io.session,
        pilotRevision=ops.pilotRevision or 0,sentAt=clock.epoch,releaseId=release})
    assert(response.status=="PENDING")
    ops:step(10)
end
submit("update_install","early","published")
assert(wake==0 and ops.updateJob==nil)
submit("update_check","check")
assert(wake==1 and ops.updateJob and ops:status("pocket").update.phase=="CHECKING")
ops:workUpdate(function(packet, authorized)
    assert(packet.action=="update_check" and authorized())
    return {phase="AVAILABLE",releaseId="published",label="v4"}
end)
submit("update_install","wrong","other")
assert(wake==1 and ops.updateJob==nil)
submit("update_install","install","published")
assert(wake==2 and ops:status("pocket").update.phase=="PREPARING")
ops:workUpdate(function(packet, authorized)
    assert(packet.releaseId=="published" and authorized())
    grant=false
    assert(not authorized())
    return {phase="FAILED",reason="REMOTE UPDATE AUTHORITY CHANGED"}
end)
assert(not ops.updateJob and ops:status("pocket").update.phase=="FAILED")
""")

for name,case in MODE_TESTS.items():
 def run(self,case=case):
  lua=runtime();count=lua.execute(fixture_source()+'\n'+case+'\nreturn checks');self.assertGreater(count,0)
 setattr(PersistentModesTests,'test_'+name,run)


# ======================================================================
# From test_altitude_ceiling: Altitude ceiling: the selector, restored targets and AP destinations stay at or below it.
# ======================================================================
import unittest

CEILING_TESTS = {
'integer_altitude_selection_accumulates_held_steps': r'''
local io,f,p,clock=setup()
local c=f.controls
c.targets.altitude=160.31
sample(io,clock,11,{"altitude_up",15});c:update(io,11)
check(c.targets.altitude==161,"tap clears inherited decimal")
for i=1,20 do
    sample(io,clock,11+i*.2,{"altitude_up",15});c:update(io,11+i*.2)
    check(c.targets.altitude%1==0,"held accelerated selection stays integral")
end
check(c.targets.altitude>162,"fractional sample progress earns whole steps")
sample(io,clock,16,{"altitude_up",0});c:update(io,16)
sample(io,clock,16.2,{"altitude_down",15});c:update(io,16.2)
check(c.targets.altitude%1==0,"reverse tap stays integral")
''',
'decimal_altitude_configuration_preserves_precision': r'''
local io,f,p,clock=setup()
local c=f.controls
c.config.altitude_rate_slow=.1
c.targets.altitude=160.3
sample(io,clock,11,{"altitude_up",15});c:update(io,11)
check(math.abs(c.targets.altitude-160.4)<1e-8,"fractional slow setting supplies fractional tap")
sample(io,clock,11.2,{"altitude_up",0});c:update(io,11.2)
sample(io,clock,11.4,{"altitude_down",15});c:update(io,11.4)
check(math.abs(c.targets.altitude-160.3)<1e-8,"fractional downward tap")
c.config.altitude_rate_slow=1;c.config.altitude_rate_medium=2.5
sample(io,clock,11.6,{"altitude_down",0});c:update(io,11.6)
sample(io,clock,11.8,{"altitude_up",15});c:update(io,11.8)
check(math.abs(c.targets.altitude-161.3)<1e-8,"fractional repeat configuration retains decimal target")
''',
'selector_stops_at_ceiling': r'''
local io,f,p,clock=setup()
local c=f.controls
check(io.config.altitude_control.altitude_ceiling==280,"shipped ceiling is Y 280")
c.targets.altitude=279.5
for i=1,40 do sample(io,clock,10+i*.25,{"altitude_up",15});c:update(io,10+i*.25) end
check(c.targets.altitude==280,"held ALT UP stops at the ceiling: "..tostring(c.targets.altitude))
''',
'target_above_ceiling_is_lowered': r'''
local io,f,p,clock=setup()
local c=f.controls
c.targets.altitude=300;sample(io,clock,11);c:update(io,11)
check(c.targets.altitude==280,"a target above the ceiling is lowered to it")
io.config.altitude_control.altitude_ceiling=250;sample(io,clock,12);c:update(io,12)
check(c.targets.altitude==250,"lowering the ceiling lowers the target")
io.config.altitude_control.altitude_ceiling=400;c.targets.altitude=330;sample(io,clock,13);c:update(io,13)
check(c.targets.altitude==330,"a ceiling above 314 allows higher targets")
''',
'ap_destination_capped': r'''
local io,f,p,clock=setup()
local ap=f:ensureAutopilot(io)
local ok,why=ap:edit(io,f.controls,{type="ap_edit",key="altitude",value=300},10)
check(ok,why);check(ap.draft.altitude==280,"destination altitude above the ceiling is set to it")
''',
'setting_and_validation': r'''
local Flight=require("avionics.flight")
local found
for _,field in ipairs(Flight._settingsFields) do if field.key=="altitude_ceiling" then found=field end end
check(found and found.group=="ALT PID","ceiling is edited on the ALT PID / LIMITS page")
local floor,maximum
for _,field in ipairs(Flight._settingsFields) do
  if field.key=="minimum_world_y" then floor=field end
  if field.key=="maximum_world_y" then maximum=field end
end
check(floor and floor.group=="ALT PID","Minimum target Y is on the ALT PID / LIMITS page")
check(maximum==nil,"Maximum target Y is no longer a setting")
local Storage=require("avionics.storage")
local config=clone(CONFIG);config.altitude_control.altitude_ceiling=config.altitude_control.minimum_world_y
local ok=Storage.validateConfig(config);check(not ok,"a ceiling at the minimum target Y is refused")
config.altitude_control.altitude_ceiling=280;ok=Storage.validateConfig(config);check(ok,"the shipped ceiling validates")
''',
}


class AltitudeCeilingTests(unittest.TestCase):
    """Each TESTS case runs on its own against the current control modules."""


for _name, _case in CEILING_TESTS.items():
    def _run(self, case=_case):
        count = runtime().execute(fixture_source() + '\n' + case + '\nreturn checks')
        self.assertGreater(count, 0)
    setattr(AltitudeCeilingTests, 'test_' + _name, _run)



class AltitudeTapeCeilingTests(unittest.TestCase):
    """The heading display's altitude tape leaves levels above core's ceiling blank."""

    def test_tape_blank_above_ceiling(self):
        import project
        from tests import test_builder as support
        text = (project.ROOT / "source/library/packages/common/heading-main.lua").read_text(encoding="utf-8")
        start = text.index("local function finite(value)")
        end = text.index("-- Summary: Build and flush the selected cached display view.")
        lua, _ = support.native_runtime()
        rows = lua.execute("local timeout,pollInterval=2,0.25\nlocal config={}\n" + text[start:end] + r'''
local function tape(ceiling)
 local snap={vessel={valid=true,heading=90,forwardSpeed=2,altitude=277.9,verticalSpeed=0},
  targets={heading=90,speed=3,altitude=280},modes={heading='SEL',throttle='SEL'},
  altitudeControl={enabled=true,ceiling=ceiling}}
 local s=drawCenter(snap,57,12);local out={}
 for y=1,12 do out[#out+1]=table.concat(s.rows[y].chars) end
 return table.concat(out,"\n")
end
return tape(280).."\n#\n"..tape(nil)''')
        capped, uncapped = rows.split("\n#\n")
        self.assertIn("280", capped)
        self.assertNotIn("290", capped)
        self.assertNotIn("300", capped)
        self.assertIn("300", uncapped, "without a ceiling from core the tape shows every level")


# ======================================================================
# From test_lever_handover: Cockpit levers act at their position after a handover; only the anchor release waits for neutral.
# ======================================================================
import json
import re
import unittest

import project
from tests import test_builder as support
from tests.test_builder import table


class LeverHandoverTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        PersistenceTests.setUpClass()
        cls.config = json.loads((project.ROOT / "source/core/avionics/config.json").read_bytes())

    def run_case(self, body):
        lua = PersistenceTests().runtime(False)
        lua.globals().CONFIG = table(lua, self.config)
        lua.execute(fixture_source() + "\n" + body)

    def test_mode_change_acts_at_lever_position_and_warns_briefly(self):
        self.run_case(r"""
local io,f,p,clock=setup()
local c=f.controls
sample(io,clock,10)
assert(c:mode(io,{axis="throttle",mode="DIRECT"},10))
sample(io,clock,10.2,{"prop_forward",15});c:update(io,10.2)
assert(c.request==1,"held throttle acts at once: "..tostring(c.request))
local snap={targets={}};c:decorate(snap)
assert(snap.cockpitControl.thrustNotNeutral==true,"warning shown after the handover")
assert(snap.cockpitControl.headingWaitingForNeutral==nil)
sample(io,clock,13.5,{"prop_forward",15});c:update(io,13.5)
snap={targets={}};c:decorate(snap)
assert(snap.cockpitControl.thrustNotNeutral==false,"warning clears after 3 s")
assert(c.request==1)
""")

    def test_neutral_lever_at_handover_raises_no_warning(self):
        self.run_case(r"""
local io,f,p,clock=setup()
local c=f.controls
sample(io,clock,10)
assert(c:mode(io,{axis="throttle",mode="DIRECT"},10))
sample(io,clock,10.2);c:update(io,10.2)
local snap={targets={}};c:decorate(snap)
assert(snap.cockpitControl.thrustNotNeutral==false)
sample(io,clock,10.4,{"prop_forward",15});c:update(io,10.4)
snap={targets={}};c:decorate(snap)
assert(c.request==1 and snap.cockpitControl.thrustNotNeutral==false,"a later push is ordinary input")
""")

    def test_lever_data_return_acts_without_neutral_gate(self):
        self.run_case(r"""
local io,f,p,clock=setup()
local c=f.controls
sample(io,clock,10);assert(c:mode(io,{axis="throttle",mode="DIRECT"},10));c:update(io,10)
io.inputs.valid=false;c:update(io,10.2)
assert(c.leversAvailable==false and not c.requireNeutral)
io.inputs.valid=true;sample(io,clock,10.4,{"prop_forward",15});c:update(io,10.4)
assert(c.request==1,"returning lever acts at its position")
""")

    def test_manual_anchor_handover_ends_on_a_new_thrust_input(self):
        self.run_case(r"""
local io,f,p,clock=setup()
local c=f.controls
sample(io,clock,10)
assert(c:mode(io,{axis="throttle",mode="MANUAL"},10))
local anchor=Anchor.new(io.config)
io.positionAnchor=anchor
anchor.active=true
anchor:cancel(c,"ANCHOR RELEASED")
sample(io,clock,10.2,{"prop_forward",15});c:update(io,10.2)
assert(c.request==0 and c.requireNeutral and c.anchorNeutralHold)
sample(io,clock,10.4,{"prop_forward",0});c:update(io,10.4)
assert(c.request==0 and not c.requireNeutral and c.anchorNeutralHold)
sample(io,clock,10.6,{"prop_forward",15});c:update(io,10.6)
assert(c.request==1 and not c.anchorNeutralHold)
sample(io,clock,10.8,{"prop_forward",0});c:update(io,10.8)
assert(c.request==0 and not c.anchorNeutralHold,"ordinary MAN speed capture is restored")
""")

    def test_anchor_release_still_waits_for_neutral(self):
        self.run_case(r"""
local io,f,p,clock=setup()
local c=f.controls
sample(io,clock,10);assert(c:mode(io,{axis="throttle",mode="DIRECT"},10))
local anchor=Anchor.new(io.config);anchor.active=true;anchor.state="HOLD"
anchor:cancel(c,"ANCHOR RELEASED")
sample(io,clock,10.2,{"prop_forward",15});c:update(io,10.2)
assert(c.request==0 and c.requireNeutral,"anchor release holds levers")
assert(c.reason=="ANCHOR RELEASED: SET PROP_FORWARD TO NEUTRAL",tostring(c.reason))
sample(io,clock,10.4,{"prop_forward",0});c:update(io,10.4)
assert(not c.requireNeutral and c.reason==nil)
sample(io,clock,10.6,{"prop_forward",15});c:update(io,10.6)
assert(c.request==1)
""")

    def test_disconnect_click_releases_the_anchor(self):
        self.run_case(r"""
local io,f,p,clock=setup();selected(io,f,p,clock)
local c=f.controls
local stops={}
local function none() end
io.thrust={stop=function(_,_,why) stops[#stops+1]=why end,resetSpeedLoop=none,resetHeadingLoop=none,resetManualAccelerationLoop=none}
local anchor=Anchor.new(io.config);anchor.active=true;anchor.state="HOLD";io.positionAnchor=anchor
sample(io,clock,11,{"ap_disconnect",15});c:update(io,11)
assert(not anchor.active and anchor.reason=="ANCHOR RELEASED BY AP DISCONNECT","the click releases the anchor")
assert(stops[1]=="ANCHOR RELEASED","propulsion stops as with RELEASE ANCHOR")
assert(c.requireNeutral and c.disconnectLatch,"levers wait for neutral; the click is latched")
assert(c.modes.heading=="SEL" and c.modes.throttle=="SEL" and c.targets.speed==4,"selections kept; not the zero-speed shortcut")
sample(io,clock,11.2,{"ap_disconnect",0});c:update(io,11.2)
sample(io,clock,11.4,{"ap_disconnect",15});c:update(io,11.4)
assert(#stops==1 and c.targets.speed==0,"with the anchor released, a new click is the zero-speed shortcut")
-- AP waiting on a waypoint anchor: the first click ends AP, the second releases the anchor.
anchor=Anchor.new(io.config);anchor.active=true;anchor.state="HOLD";io.positionAnchor=anchor
local ap=f:ensureAutopilot(io);ap.active=true;ap.route={kind='waypoints',index=1,waiting=true,entries={}};io.autopilot=ap
sample(io,clock,12,{"ap_disconnect",0});c:update(io,12)
sample(io,clock,12.2,{"ap_disconnect",15});c:update(io,12.2)
assert(not ap.active and ap.handover==nil and anchor.active,"first click: AP off, anchor still holding")
sample(io,clock,12.4,{"ap_disconnect",0});c:update(io,12.4)
sample(io,clock,12.6,{"ap_disconnect",15});c:update(io,12.6)
assert(not anchor.active,"second click releases the anchor")
""")

    def test_disconnect_click_that_ends_autopilot_is_latched(self):
        self.run_case(r"""
local io,f,p,clock=setup();selected(io,f,p,clock)
local c=f.controls
local ap=f:ensureAutopilot(io);ap.active=true;io.autopilot=ap
sample(io,clock,11,{"ap_disconnect",15});c:update(io,11)
assert(ap.active and ap.state=="HANDOVER" and c.disconnectLatch,"the first click starts the handover")
sample(io,clock,11.2,{"ap_disconnect",15});c:update(io,11.2)
assert(ap.active and c.targets.speed==4,"a held click neither skips the handover nor zeroes speed")
sample(io,clock,11.4,{"ap_disconnect",0});c:update(io,11.4)
assert(not c.disconnectLatch)
sample(io,clock,11.6,{"ap_disconnect",15});c:update(io,11.6)
assert(not ap.active and c.disconnectLatch and c.targets.speed==4,"a new click during the handover hands over at once")
sample(io,clock,11.8,{"ap_disconnect",0});c:update(io,11.8)
sample(io,clock,12,{"ap_disconnect",15});c:update(io,12)
assert(c.targets.speed==0,"a new click with AP off is the zero-speed shortcut")
""")


class PropulsionStartGateTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.thrust = (project.ROOT / "source/core/avionics/thrust.lua").read_text(encoding="utf-8")
        cls.flight = (project.ROOT / "source/core/avionics/flight.lua").read_text(encoding="utf-8")

    def extract(self, text, name):
        return re.search(r"function " + re.escape(name) + r"\(.*?\nend\n", text, re.S).group(0)

    def test_enable_waits_for_systems_ready(self):
        lua, _ = support.native_runtime()
        lua.execute("Thrust={}\nlocal function copy(v) if type(v)~='table' then return v end local r={} for k,x in pairs(v) do r[k]=copy(x) end return r end\n"
                    + self.extract(self.thrust, "Thrust.powerBlockReason")
                    + self.extract(self.thrust, "Thrust:setEnabled") + r"""
local t={config={thrust={enabled=false}},stopped=nil}
function t:activationReady() return true end
function t:stop(io,reason) self.stopped=reason end
function t:resetSpeedLoop() end function t:resetManualAccelerationLoop() end function t:resetHeadingLoop() end
setmetatable(t,{__index=Thrust})
local storage={validateConfig=function() return true end,saveConfigChanges=function(path,config,changes) SAVED=changes[1].value return true end}
local io={config={thrust={enabled=false}}}
local controls={holds={},noteHandover=function(self) self.noted=true end}
local ok,why=t:setEnabled(io,0,controls,true,storage,{})
assert(not ok and why=="START SYSTEMS NOT READY",tostring(why))
io.systemsReady=true
ok,why=t:setEnabled(io,0,controls,true,storage,{})
assert(ok and why=="PROPULSION ENABLED" and SAVED==true and controls.noted)
ok,why=t:setEnabled(io,0,controls,false,storage,{},"PROPULSION OFF UNTIL START SYSTEMS READY")
assert(ok and SAVED==false and t.stopped=="PROPULSION OFF UNTIL START SYSTEMS READY")
""")

    def test_stop_systems_saves_propulsion_off(self):
        lua, _ = support.native_runtime()
        lua.execute("Flight={}\nlocal function logOperationIssue() end\n"
                    + self.extract(self.flight, "Flight:disablePropulsionForStop") + r"""
local calls,cancelled={},{}
local thrust={config={thrust={enabled=true}}}
function thrust:setEnabled(io,now,controls,enabled,storage,deps,reason)
  calls[#calls+1]={enabled=enabled,reason=reason};self.config.thrust.enabled=enabled;return true
end
local self={controls={},storage={},settingsDependencies={}}
local io={thrust=thrust,autopilot={cancel=function(_,io,c,why) cancelled[#cancelled+1]=why end},
  positionAnchor={cancel=function(_,c,why) cancelled[#cancelled+1]=why end}}
Flight.disablePropulsionForStop(self,io,1)
assert(#calls==1 and calls[1].enabled==false and calls[1].reason=="PROPULSION OFF: SYSTEMS STOPPED")
assert(#cancelled==2,"AP and the anchor are cancelled")
Flight.disablePropulsionForStop(self,io,2)
assert(#calls==1,"already off: nothing saved again")
""")
        start = self.flight.index("function Flight:startSystems(")
        start_end = self.flight.index("\nfunction ", start + 10)
        self.assertNotIn("disablePropulsion", self.flight[start:start_end], "START SYSTEMS keeps the saved state")
        confirm = self.flight.index("function Flight:confirmShutdown(")
        confirm_end = self.flight.index("\nfunction ", confirm + 10)
        self.assertIn("self:disablePropulsionForStop(io,now)", self.flight[confirm:confirm_end])
        self.assertNotIn("disablePropulsion", (project.ROOT / "source/core/avionics/restart.lua").read_text(encoding="utf-8"))


# ======================================================================
# From test_config_registry: Settings registry agrees with config.json, Storage.validateConfig, the settings editor and inline fallbacks.
# ======================================================================
import copy
import json
import math
import sys
import unittest

import project

sys.path.insert(0, str(project.ROOT / "tools"))
import config_registry as registry_tool  # noqa: E402

# Shipped tables that are validated as a group rather than as individual settings.
GROUPED = ("lateral_mixer.", "verified_gas_lift_strengths.", "primary_rpm_limits.", "acceleration_drive_limits.")
# Settings whose accepted bounds depend on another setting, so the bound itself is not probed alone.
CROSS_FIELD = {"altitude_control.minimum_world_y", "altitude_control.altitude_ceiling",
               "altitude_control.startup_max_vertical_speed", "altitude_control.startup_vertical_speed_limit",
               "thrust.command_ttl_seconds"}
# Expressions replaced by Registry.number in Delivery 5, copied verbatim from the previous source.
REPLACED = {
    "altitude_control.vertical_drag_support_per_bps":
        "finite(c.vertical_drag_support_per_bps) and clamp(c.vertical_drag_support_per_bps,0,0.05) or 0.019",
    "thrust.zero_brake_stop_bps": "finite(c.zero_brake_stop_bps) and math.max(0,c.zero_brake_stop_bps) or 2",
    "thrust.zero_brake_gain": "finite(c.zero_brake_gain) and clamp(c.zero_brake_gain,0,1) or 0.06",
    "thrust.drag_time_constant_seconds":
        "finite(c.drag_time_constant_seconds) and clamp(c.drag_time_constant_seconds,1,60) or 5.5",
    "thrust.speed_lead_seconds": "finite(c.speed_lead_seconds) and math.max(0,math.min(5,c.speed_lead_seconds)) or 2",
    "thrust.speed_integrate_band_bps": "finite(c.speed_integrate_band_bps) and c.speed_integrate_band_bps or 2",
    "thrust.speed_trim_down_limit": "finite(c.speed_trim_down_limit) and clamp(c.speed_trim_down_limit,0,1) or 0.3",
    "thrust.reverse_brake_margin_bps":
        "finite(c.reverse_brake_margin_bps) and math.max(0,c.reverse_brake_margin_bps) or math.huge",
    "thrust.speed_feedforward_per_bps": "finite(c.speed_feedforward_per_bps) and c.speed_feedforward_per_bps or 0.031",
    "thrust.zero_hold_capture_speed": "finite(c.zero_hold_capture_speed) and math.max(0,c.zero_hold_capture_speed) or 0.1",
}


class ConfigRegistryTests(unittest.TestCase):
    def test_selected_strafe_motion_settings_are_optional_and_bounded(self):
        """Load older cockpit configs and reject unsafe new motion-tuning values."""
        bounds={"lateral_selected_speed":(.1,2),"lateral_deceleration":(.01,1),
                "lateral_response_seconds":(0,10)}
        earlier=copy.deepcopy(self.config)
        for key in bounds:
            earlier["cockpit"].pop(key,None)
        self.assertTrue(self.valid(earlier))
        for key,(low,high) in bounds.items():
            for value,valid in ((low,True),(high,True),(low-.01,False),(high+.01,False)):
                with self.subTest(key=key,value=value):
                    config=copy.deepcopy(self.config);config["cockpit"][key]=value
                    self.assertEqual(self.valid(config),valid)

    def test_retired_noop_fields_are_optional_and_old_configs_still_load(self):
        """Accept older stored extra fields while new defaults omit retired settings."""
        self.assertNotIn("commission_wait_seconds", self.config["network"])
        self.assertNotIn("vent_startup_ack_seconds", self.config)
        self.assertNotIn("role_labels", self.config)
        self.assertTrue(self.valid(self.config))
        previous = copy.deepcopy(self.config)
        previous["network"]["commission_wait_seconds"] = 5
        previous["vent_startup_ack_seconds"] = 18
        previous["role_labels"] = {"core": "ama-core"}
        self.assertTrue(self.valid(previous))

    @classmethod
    def setUpClass(cls):
        cls.entries = registry_tool.registry()
        cls.by_id = {e["section"] + "." + e["path"]: e for e in cls.entries}
        cls.config = json.loads((project.ROOT / "source/core/avionics/config.json").read_bytes())
        cls.lua = registry_tool.runtime()
        cls.storage = cls.lua.eval('require("avionics.storage")')
        cls.registry = cls.lua.eval('require("avionics.config_registry")')

    def valid(self, config):
        result = self.storage.validateConfig(registry_tool.lua_value(self.lua, config))
        return (result[0] if isinstance(result, tuple) else result) is True

    def edited(self, entry, value, remove=False):
        config = copy.deepcopy(self.config)
        node = config[entry["section"]]
        parts = entry["path"].split(".")
        for key in parts[:-1]:
            node = node[key]
        if remove:
            del node[parts[-1]]
        else:
            node[parts[-1]] = value
        return config

    def test_ids_are_unique_and_cover_shipped_settings(self):
        self.assertEqual(len(self.by_id), len(self.entries))
        for (section, path), value in registry_tool.shipped().items():
            if path.startswith(GROUPED):
                continue
            with self.subTest(setting=section + "." + path):
                self.assertIn(section + "." + path, self.by_id)
        code_read = registry_tool.fallbacks()
        for identifier, entry in self.by_id.items():
            shipped = (entry["section"], entry["path"]) in registry_tool.shipped()
            with self.subTest(setting=identifier):
                self.assertTrue(shipped or (entry["section"], entry["path"]) in code_read,
                                "registered setting is neither shipped nor read by the control code")

    def test_shipped_values_satisfy_registry(self):
        for (section, path), value in registry_tool.shipped().items():
            entry = self.by_id.get(section + "." + path)
            if entry is None:
                continue
            with self.subTest(setting=section + "." + path):
                accepted = self.registry.check(registry_tool.lua_value(self.lua, entry), value)
                self.assertIs(accepted[0] if isinstance(accepted, tuple) else accepted, True)

    def test_schema_bounds_match_config_validation(self):
        self.assertTrue(self.valid(self.config))
        for identifier, entry in self.by_id.items():
            if entry["bound"] != "schema" or entry["kind"] == "boolean":
                continue
            with self.subTest(setting=identifier):
                step = 1 if entry["kind"] == "integer" else 1e-6
                if "min" in entry:
                    self.assertFalse(self.valid(self.edited(entry, entry["min"] - step)), "below minimum accepted")
                    if identifier not in CROSS_FIELD:
                        self.assertEqual(self.valid(self.edited(entry, entry["min"])), not entry.get("minExclusive"))
                if "max" in entry and identifier not in CROSS_FIELD:
                    self.assertFalse(self.valid(self.edited(entry, entry["max"] + step)), "above maximum accepted")
                    if identifier not in CROSS_FIELD:
                        self.assertEqual(self.valid(self.edited(entry, entry["max"])), not entry.get("maxExclusive"))
                if entry["kind"] == "integer" and "min" in entry and entry.get("max", math.inf) > entry["min"]:
                    self.assertFalse(self.valid(self.edited(entry, entry["min"] + 0.5)), "fraction accepted")

    def test_required_flags_match_config_validation(self):
        for identifier, entry in self.by_id.items():
            if (entry["section"], entry["path"]) not in registry_tool.shipped():
                self.assertFalse(entry.get("required", False), identifier)
                continue
            with self.subTest(setting=identifier):
                self.assertEqual(not self.valid(self.edited(entry, None, remove=True)), entry.get("required", False))

    def test_fallbacks_match_the_control_code(self):
        found = registry_tool.fallbacks()
        for (section, path), values in found.items():
            entry = self.by_id.get(section + "." + path)
            if entry is None:
                continue
            with self.subTest(setting=section + "." + path):
                inline = {v for v in values if v is not None}
                if None in values:
                    self.assertNotEqual(entry["bound"], "schema")
                    self.assertEqual(len(entry["fallbacks"]), 1)
                    self.assertEqual(inline, set(), "setting read both inline and through the registry")
                else:
                    self.assertEqual(inline, set(entry.get("fallbacks", [])))
        for identifier, entry in self.by_id.items():
            if entry.get("fallbacks"):
                with self.subTest(setting=identifier):
                    self.assertIn((entry["section"], entry["path"]), found, "registered fallback no longer used")

    def test_registry_number_reproduces_replaced_expressions(self):
        lua = registry_tool.runtime()
        lua.execute("Mathx=require('avionics.mathx');finite=Mathx.finite;clamp=Mathx.clamp;"
                    "Registry=require('avionics.config_registry')")
        samples = ["nil", "0/0", "math.huge", "-math.huge", "'3'", "-100", "-1", "0", "0.004", "0.019", "0.5",
                   "1", "2.5", "5", "7", "60", "100", "1e9"]
        for identifier, expression in REPLACED.items():
            key = identifier.split(".", 1)[1]
            for sample in samples:
                with self.subTest(setting=identifier, value=sample):
                    old, new = lua.execute(
                        f"local c={{{key}={sample}}};return ({expression}),Registry.number(c,'{identifier}')")
                    self.assertEqual(old, new)

    def test_settings_editor_ranges_fit_registry_bounds(self):
        lua = registry_tool.runtime()
        fields = lua.execute("""
            local Flight=require('avionics.flight')
            local out={}
            for _,f in ipairs(Flight._settingsFields or {}) do
                out[#out+1]={path=table.concat(f.path,'.'),min=f.min,max=f.max}
            end
            return out""")
        fields = [dict(f.items()) for f in fields.values()]
        self.assertTrue(fields, "settings editor fields are not exposed for checking")
        checked = 0
        for field in fields:
            entry = self.by_id.get(field["path"])
            if entry is None or entry["kind"] == "boolean":
                continue
            checked += 1
            with self.subTest(setting=field["path"]):
                for value in (field["min"], field["max"]):
                    accepted = self.registry.check(registry_tool.lua_value(self.lua, entry), value)
                    self.assertIs(accepted[0] if isinstance(accepted, tuple) else accepted, True,
                                  f"editor allows {value}, registry rejects it")
        self.assertGreater(checked, 30)

    def test_merge_save_rejects_out_of_bound_registered_edits(self):
        lua = registry_tool.runtime()
        identity = lua.execute((project.ROOT / "source/library/packages/common/app-identity.lua").read_text(encoding="utf-8"))
        lua.globals().package.loaded["avionics.app_identity"] = identity
        lua.globals().CONFIG = registry_tool.lua_value(lua, self.config)
        lua.execute(r"""
            FILES={}
            local function encode(v) return textutils_encode(v) end
            fs={exists=function(p) return FILES[p]~=nil end,makeDir=function() end,getDir=function(p) return p:match('^(.*)/') or '' end,
                open=function(p,m)
                    if m=='r' then if not FILES[p] then return nil end
                        return {readAll=function() return FILES[p] end,close=function() end} end
                    FILES[p]='';return {write=function(s) FILES[p]=s end,close=function() end} end,
                delete=function(p) FILES[p]=nil end,move=function(a,b) FILES[b]=FILES[a];FILES[a]=nil end,
                getSize=function(p) return #FILES[p] end,isReadOnly=function() return false end,
                getFreeSpace=function() return 1e7 end,isDir=function() return false end}
        """)
        lua.globals().py_encode = lambda v: json.dumps(_python(v))
        lua.globals().py_decode = lambda s: registry_tool.lua_value(lua, json.loads(s))
        lua.execute("textutils={serializeJSON=function(v) return py_encode(v) end,"
                    "unserializeJSON=function(s) return py_decode(s) end}")
        lua.globals().FILES["/avionics/config.json"] = json.dumps(self.config)
        save = lua.eval("function(changes) local S=require('avionics.storage');"
                        "return S.saveConfigChanges('/avionics/config.json',CONFIG,changes) end")

        def run(path, value):
            changes = lua.table_from([lua.table_from({"path": lua.table_from(path.split(".")), "value": value})])
            result = save(changes)
            return result if isinstance(result, tuple) else (result,)

        before = lua.globals().FILES["/avionics/config.json"]
        ok, reason = run("thrust.zero_brake_gain", 2)[:2]
        self.assertFalse(ok)
        self.assertIn("THRUST.ZERO_BRAKE_GAIN", reason)
        self.assertEqual(lua.globals().FILES["/avionics/config.json"], before)
        ok, reason = run("altitude_control.launch_settle_seconds", 2.5)[:2]
        self.assertFalse(ok)
        self.assertIn("WHOLE NUMBER", reason)
        self.assertTrue(run("altitude_control.level_damping_gain", 0)[0])
        self.assertTrue(run("thrust.manual_acceleration_enabled", False)[0])
        saved = json.loads(lua.globals().FILES["/avionics/config.json"])
        self.assertEqual(saved["altitude_control"]["level_damping_gain"], 0)
        self.assertIs(saved["thrust"]["manual_acceleration_enabled"], False)
        self.assertTrue(run("thrust.zero_brake_gain", 0.08)[0])
        self.assertEqual(json.loads(lua.globals().FILES["/avionics/config.json"])["thrust"]["zero_brake_gain"], 0.08)

    def test_tuning_reference_tables_are_generated_from_registry(self):
        text = registry_tool.REFERENCE.read_text(encoding="utf-8")
        start = text.index(registry_tool.BEGIN)
        end = text.index(registry_tool.END) + len(registry_tool.END)
        self.assertEqual(text[start:end], registry_tool.render(),
                         "run: python tools/config_registry.py --write")


def _python(value):
    """Convert a Lua table to JSON-compatible Python values, treating 1..n keys as arrays."""
    if hasattr(value, "items"):
        items = dict(value.items())
        if items and all(isinstance(k, int) for k in items) and sorted(items) == list(range(1, len(items) + 1)):
            return [_python(items[i]) for i in range(1, len(items) + 1)]
        return {k: _python(v) for k, v in items.items()}
    return value


# ======================================================================
# From test_settings_navigation: Every navigator settings page reaches GENERAL through BACK, whatever its group is named.
# ======================================================================
import re
import unittest

import project
from tests import test_builder as support


class SettingsNavigationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        from tests.test_displays import NavigatorGraphicsTests
        cls.case=NavigatorGraphicsTests()
        cls.case.setUpClass()

    def runtime(self):
        """Traverse actual graphics menu regions to collect reachable settings views."""
        lua=self.case.runtime()
        lua.execute("""
u,s=navFixture(342,216,'SETTINGS')
VIEWS={GENERAL=true};QUEUE={'GENERAL'}
local cursor=1
while cursor<=#QUEUE do
 local view=QUEUE[cursor];cursor=cursor+1
 u.settingsView=view;u.settingsOffset=0
 while true do
  assert(u:draw(s))
  local nextPage
  for _,r in ipairs(u.regions) do
   if r.action.localAction=='settings' and not VIEWS[r.action.view] then
    VIEWS[r.action.view]=true;QUEUE[#QUEUE+1]=r.action.view
   elseif r.enabled and r.action.localAction=='settings_page' and r.action.delta==1 then
    nextPage=r.action
   end
  end
  if not nextPage then break end
  u:activate(nextPage,s)
 end
end
function goBack(view)
 u.settingsView=view;assert(u:draw(s))
 for _,r in ipairs(u.regions) do
  if r.x==5 and r.y==24 and r.action.localAction=='settings' then
   u:activate(r.action,s);return u.settingsView
  end
 end
 error('missing Back control: '..view)
end
""")
        return lua

    def test_every_page_returns_to_general_without_loops(self):
        self.runtime().execute("""
for view in pairs(VIEWS) do
 local seen={};local depth=0
 while view~='GENERAL' do
  assert(not seen[view],'Back loop: '..view);seen[view]=true
  view=goBack(view);depth=depth+1;assert(depth<=4)
 end
end
""")

    def test_parents_are_real_pages(self):
        self.runtime().execute("""
for view in pairs(VIEWS) do
 if view~='GENERAL' then assert(VIEWS[goBack(view)],'unknown parent for '..view) end
end
""")

    def test_cockpit_input_pages_return_to_cockpit_inputs(self):
        self.runtime().execute("""
for _,view in ipairs({'SEL HEADING','SEL THROTTLE','INPUT ALTITUDE','STRAFE SETTINGS','GENERAL LIMITS'}) do
 assert(VIEWS[view],view..' unreachable');assert(goBack(view)=='TARGET')
end
""")

    def test_all_core_setting_groups_are_reachable(self):
        lua=self.runtime()
        core=''.join((project.ROOT/'source/core/avionics'/name).read_text(encoding='utf-8')
                     for name in ('flight/settings.lua','input_tuning.lua'))
        groups=set(re.findall(r'field\("([A-Z ]+)"',core)) | {'VS PID','PROP SPEED PID','PROP ACCEL PID','PROP YAW PID'}
        for group in groups:
            view='GENERAL LIMITS' if group=='GENERAL' else group
            self.assertTrue(lua.globals().VIEWS[view],f'{group} has no settings menu path')




class ApplicationIdentityTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.module=(project.ROOT/'source/library/packages/common/app-identity.lua').read_text(encoding='utf-8')
        project.builder_module()
        import app_identity
        cls.python=app_identity

    def runtime(self):
        lua,_=support.native_runtime()
        lua.globals().Identity=lua.execute(self.module)
        return lua

    def test_legacy_names_migrate_receipt_ids_and_keep_hardware(self):
        self.runtime().execute("""
local receipt={coreID=0,computerID=3,serverID=0,role='heading-right'}
local hardware={monitor='right'}
local config={coreID=0,coreId=0,core_id=0,computerID=3,computerId=3,computer_id=3,
 label='ama-heading-right',computerLabel='ama-heading-right',computer_label='ama-heading-right',
 role='heading-right',fleet_role='heading-right',install=receipt,hardware=hardware,textScale=.5}
assert(Identity.normalize(config)==config)
assert(config.app_core_id==0 and config.computerId==3 and config.label=='ama-heading-right' and config.role=='heading-right')
for _,key in ipairs({'coreId','coreID','core_id','computerID','computer_id','computerLabel','computer_label','fleet_role'}) do assert(config[key]==nil,key)end
-- The receipt's IDs take their installer_ names; its other fields are unchanged.
assert(config.install==receipt and receipt.installer_core_id==0 and receipt.installer_computer_id==3)
assert(receipt.coreID==nil and receipt.computerID==nil and receipt.serverID==0 and receipt.role=='heading-right')
assert(config.hardware==hardware)
assert(Identity.normalize(config)==config,'canonical migration is idempotent')
-- A receipt whose two names disagree is rejected before anything changes.
local bad={app_core_id=0,install={installer_core_id=0,coreID=5}}
local result,reason=Identity.normalize(bad)
assert(result==nil and reason:find('CONFLICTING RECEIPT IDENTITY',1,true) and bad.install.coreID==5)
""")

    def test_conflicts_are_rejected_before_mutating_input(self):
        self.runtime().execute("""
for _,field in ipairs({'app_core_id','computerId','label','role'}) do
 for _,alias in ipairs(Identity.fields[field]) do
  local original=(field=='label' or field=='role') and 'one' or 1
  local different=(field=='label' or field=='role') and 'two' or 2
  local config={[field]=original,[alias]=different,hardware={keep=true}}
  local result,reason=Identity.normalize(config)
  assert(result==nil and reason:find('CONFLICTING APPLICATION IDENTITY',1,true))
  assert(config[field]==original and config[alias]==different and config.hardware.keep)
 end
end
assert(Identity.normalize(false)==nil)
""")

    def test_python_updater_and_lua_alias_contract_match(self):
        lua=self.runtime()
        actual={key:tuple(value.values()) for key,value in lua.globals().Identity.fields.items()}
        self.assertEqual(actual,self.python.FIELDS)
        receipts={key:tuple(value.values()) for key,value in lua.globals().Identity.receiptFields.items()}
        self.assertEqual(receipts,self.python.RECEIPT_FIELDS)
        cfg={'computerID':3,'core_id':0,'computer_label':'ama-heading-right','fleet_role':'heading-right',
             'install':{'computerID':3,'coreID':0,'role':'heading-right'},'textScale':.5}
        migrated=self.python.normalize(cfg)
        self.assertEqual({key:migrated[key] for key in actual},
                         {'computerId':3,'app_core_id':0,'label':'ama-heading-right','role':'heading-right'})
        self.assertEqual(migrated['install'],{'installer_computer_id':3,'installer_core_id':0,'role':'heading-right'})
        self.assertEqual(cfg['install'],{'computerID':3,'coreID':0,'role':'heading-right'},'the source receipt is untouched')
        self.assertEqual(cfg['computerID'],3,'update planning leaves its source object untouched')
        for canonical,aliases in actual.items():
            for alias in aliases:
                with self.assertRaisesRegex(ValueError,'CONFLICTING APPLICATION IDENTITY'):
                    self.python.normalize({canonical:1,alias:2})

    def test_invalid_scalar_identity_is_rejected_in_both_languages(self):
        lua=self.runtime()
        for field,values in {'app_core_id':[-1,1.5,True,'0',65536], 'computerId':[-1,False],
                             'label':['',True,'bad\nlabel'], 'role':['',1]}.items():
            for value in values:
                with self.subTest(field=field,value=value):
                    with self.assertRaisesRegex(ValueError,'INVALID APPLICATION IDENTITY'):
                        self.python.normalize({field:value})
                    obj=lua.table_from({field:value})
                    result=lua.globals().Identity.normalize(obj)
                    self.assertIsNone(result[0])

    def test_bootstrap_core_alias_conflict_is_rejected(self):
        lua,files=support.native_runtime()
        installer=lua.execute((project.HOME/'assets/installer.lua').read_text(encoding='utf-8'))
        for names in (('core_id','server_id'),('boot_core_id','core_id'),('boot_core_id','server_id')):
            with self.subTest(names=names):
                config=lua.table_from({'protocol':'amaryllis.install.v1',names[0]:90,names[1]:91})
                accepted,reason=installer.run(config,lua.table())
                self.assertFalse(accepted)
                self.assertIn('conflicting bootstrap core IDs',reason)

    def test_bootstrap_migration_is_generated_from_the_same_module(self):
        text=(project.ROOT/'disk-builder/assets/setup.lua').read_text(encoding='utf-8')
        self.assertIn(self.python.lua_bootstrap(self.module),text)

    def test_every_role_bundle_contains_the_identity_migrator(self):
        builder,source,packed=collected_checkout()
        loader=source['assets']['runtime-loader.lua']
        for role,key in [('core','payload'),('state','state')]:
            files=builder.bundling.expand(packed[key],loader)
            self.assertIn('/avionics/app_identity.lua',files,role)
        lua,_=support.native_runtime()
        for role,folder in builder.FOLDERS.items():
            bundle=packed['library']['/packages/'+folder+'/main.lua'].decode()
            module=lua.execute(bundle,builder.bundling.MAGIC,'/avionics/app_identity.lua')
            self.assertIsNotNone(module.normalize,role)


class PrimaryDriveLimitTests(unittest.TestCase):
    """Preserve commissioned caps across runtime, web and offline-update migrations."""
    @classmethod
    def setUpClass(cls):
        cls.lua = registry_tool.runtime()
        cls.registry = cls.lua.eval('require("avionics.config_registry")')
        cls.lua.globals().encode = lambda value: json.dumps(python_value(value))
        cls.lua.globals().decode = lambda value: registry_tool.lua_value(cls.lua, json.loads(value))
        cls.lua.execute("textutils={serializeJSON=function(v)return encode(v)end,unserializeJSON=function(v)return decode(v)end}")
        cls.setup = cls.lua.execute((project.HOME / "assets/setup.lua").read_text(encoding="utf-8"))
        import updater
        cls.updater = updater

    def test_legacy_caps_match_runtime_web_and_offline_migrations(self):
        for source, expected in (({"direct_max_request": .25}, 64),
                                 ({"direct_max_request": .333}, 85),
                                 ({"direct_max_request": .0001}, 1),
                                 ({"direct_max_request": 1}, 256),
                                 ({"primary_max_rpm": 96, "direct_max_request": .25}, 96)):
            with self.subTest(source=source):
                runtime = registry_tool.lua_value(self.lua, dict(source))
                self.registry.normalizePrimaryLimit(runtime)
                web = registry_tool.lua_value(self.lua, {"thrust": dict(source)})
                self.setup.migratePrimaryLimit(web)
                offline = self.updater.canonical_config({"thrust": dict(source)})
                for migrated in (dict(runtime.items()), dict(web.thrust.items()), offline["thrust"]):
                    self.assertEqual(migrated["primary_max_rpm"], expected)
                    self.assertNotIn("direct_max_request", migrated)
                self.assertEqual(self.registry.primaryDriveLimit(runtime), expected / 256)
                self.registry.normalizePrimaryLimit(runtime)
                self.assertEqual(runtime.primary_max_rpm, expected)

    def test_live_rpm_edit_changes_computed_cap_and_retains_other_settings(self):
        config = registry_tool.lua_value(self.lua, {"primary_max_rpm": 256,
                                                   "input_stale_seconds": 7,
                                                   "maximum_input_gap_seconds": 9})
        self.assertEqual(self.registry.primaryDriveLimit(config), 1)
        config.primary_max_rpm = 128
        self.assertEqual(self.registry.primaryDriveLimit(config), .5)
        self.assertIsNone(config.direct_max_request)
        self.assertEqual(config.input_stale_seconds, 7)
        self.assertEqual(config.maximum_input_gap_seconds, 9)

    def test_legacy_limit_migrates_before_new_release_defaults_merge(self):
        defaults = {"role": "core", "thrust": {"primary_max_rpm": 256, "enabled": False}}
        stored = {"role": "core", "thrust": {"direct_max_request": .25, "enabled": True}}
        python = self.updater.merged(defaults, self.updater.canonical_config(stored))
        web = self.setup.mergeSettings(registry_tool.lua_value(self.lua, defaults),
                                      self.setup.migratePrimaryLimit(registry_tool.lua_value(self.lua, stored)))
        self.assertEqual(python["thrust"]["primary_max_rpm"], 64)
        self.assertEqual(web.thrust.primary_max_rpm, 64)
        self.assertTrue(python["thrust"]["enabled"])
        self.assertTrue(web.thrust.enabled)
        self.assertNotIn("direct_max_request", python["thrust"])
        self.assertIsNone(web.thrust.direct_max_request)

    def test_invalid_legacy_caps_are_rejected_by_both_update_paths(self):
        for value in (0, -1, 1.01, "1", False):
            with self.subTest(value=value):
                config = {"thrust": {"direct_max_request": value}}
                with self.assertRaises(self.updater.UpdateError):
                    self.updater.canonical_config(config)
                with self.assertRaises(Exception):
                    self.setup.migratePrimaryLimit(registry_tool.lua_value(self.lua, config))


if __name__ == "__main__":
    import unittest
    unittest.main()
