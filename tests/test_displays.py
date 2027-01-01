"""Bridge, heading-display and core-console presentation."""

# ======================================================================
# From test_bridge_presentation: Implementation 1: production bundled UI input, modal and wording checks.
# ======================================================================
import json
from pathlib import Path
import unittest

from tests import test_builder as support

ROOT = Path(__file__).resolve().parents[1]
REPORT = ROOT / 'output/tests/bridge-presentation'





# ======================================================================
# From test_presentation: Core console generation from the package console: Panel Home entry and remote fleet status.
# ======================================================================
import unittest
import project


class Rejected(Exception):
    """Raised by the test require hook for unsupported source shapes."""


def require(condition, message):
    """Mirror the builder's require contract with a test-local exception."""
    if not condition:
        raise Rejected(message)


class PresentationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.presentation = project.builder_module().presentation
        cls.files = {"/" + k: v for k, v in project.source_files().items()}
        assets = project.HOME / "assets"
        cls.panel = (assets / "panel-console.lua").read_bytes()
        cls.remote = (assets / "remote-panel.lua").read_bytes()

    def payload(self, console=None):
        """Return a core payload whose console starts from the package console, as in collection."""
        payload = dict(self.files)
        payload["/avionics/common/console.lua"] = console or payload["/packages/common/console.lua"]
        payload["/avionics/remote_client.lua"] = self.remote
        return payload

    def transform(self, payload):
        """Apply the core console generators in builder order."""
        builder = project.builder_module()
        builder.information.strip_notes(payload)
        self.presentation.apply_console(payload, self.panel, require)
        self.presentation.apply_remote(payload, self.remote, require, builder.information.strip_notes)
        console = "/avionics/common/console.lua"
        annotated = {console: payload[console]}
        builder.source_notes.annotate(annotated)
        payload[console] = annotated[console]
        return payload

    def test_package_console_transforms_to_maintained_core_console(self):
        result = self.transform(self.payload())
        self.assertEqual(result["/avionics/common/console.lua"], self.files["/avionics/common/console.lua"])

    def test_unsupported_console_shape_rejected(self):
        console = self.files["/packages/common/console.lua"].replace(b"    local mode = arguments[1]\n", b"    local mode = nil\n")
        with self.assertRaisesRegex(Rejected, "Panel Home"):
            self.presentation.apply_console(self.payload(console), self.panel, require)

    def test_package_console_keeps_intended_differences(self):
        package = self.files["/packages/common/console.lua"]
        core = self.files["/avionics/common/console.lua"]
        self.assertNotIn(b'require("avionics.panel_console")', package)
        self.assertEqual(core.count(b'require("avionics.panel_console")'), 2)

    def test_core_host_boots_panel_directly_and_keeps_tabs_inside(self):
        panel = self.files["/avionics/panel_console.lua"].decode()
        self.assertIn('launchProcess(true,{shell=panelShell,multishell=multishell},"/startup.lua","panel")', panel)
        self.assertIn('return multishell.launch({shell=shell,multishell=multishell},"/rom/programs/shell.lua",program,...)', panel)
        self.assertNotIn('"/rom/programs/shell.lua", "/startup.lua", "panel"', panel)

    def test_unsupported_remote_callback_rejected(self):
        console = self.files["/packages/common/console.lua"].replace(b"        return {lines=result}\n", b"        return result\n")
        with self.assertRaisesRegex(Rejected, "remote status callback"):
            self.transform(self.payload(console))

    def test_core_remote_access_clicks_review_cancel_and_apply_the_displayed_grant(self):
        lua = support.LuaRuntime(unpack_returned_tuples=True)
        lua.execute(r"""
local Panel=assert(load(...))()
local entries={}
for i=1,10 do
    entries[i]={pair="pocket-"..i,id=i,label="Pocket "..i,allowed=(i==1)}
end
local writes,tools={},{}
local remote={
    accessList=function() return entries end,
    setAccess=function(pair,allow,review)
        assert(pair==review.pair)
        writes[#writes+1]={pair=pair,allow=allow,review=review}
        if pair=="pocket-2" then error("Remote changed. Open its access review again.") end
        for _,entry in ipairs(entries) do
            if entry.pair==pair then entry.allowed=allow end
        end
    end
}
local app=Panel.new({}, {remote=remote,tool=function(mode) tools[#tools+1]=mode end})
local context={id=0,now=0}
local function frame()
    return app:frame(context,51,19)
end
local function click(label)
    local f=frame()
    for _,link in ipairs(f.links) do
        if f.text[link.y]:sub(link.x,link.x+link.w-1):find(label,1,true) then
            return app:input("mouse_click",1,link.x,link.y)
        end
    end
    error("No linked label: "..label)
end
local function shown(text)
    return table.concat(frame().text,"\\n"):find(text,1,true)
end
app:choose("tools")
local toolsFrame=frame()
for _=0,app.maxScroll do
    for _,link in ipairs(toolsFrame.links) do assert(link.action~="tool:remote-install") end
    app:input("mouse_scroll",1)
    toolsFrame=frame()
end
assert(click("Remote access") and shown("REMOTE ACCESS"))
assert(click("Install / pair new") and tools[1]=="remote-install")
app:input("amaryllis_tool_return")
assert(app.page=="remoteAccess")
assert(shown("ALLOWED") and shown("DENIED"))
assert(click("Next >") and shown("Pocket 10"))
assert(click("< Prev") and shown("Pocket 1"))
assert(click("Pocket 1") and shown("Revoke access") and #writes==0)
assert(click("Rename docked") and shown("Dock this pocket"))
app:input("paste","Bridge")
assert(shown("Bridge_") and #writes==0)
assert(click("Cancel") and click("Pocket 1"))
assert(click("Cancel") and shown("REMOTE ACCESS") and #writes==0)
assert(click("Pocket 1") and click("Revoke access") and #writes==1)
assert(shown("REMOTE ACCESS") and not entries[1].allowed and writes[1].pair=="pocket-1")
assert(click("Pocket 1") and click("Allow access") and entries[1].allowed)
assert(click("Pocket 2") and click("Allow access") and not entries[2].allowed)
assert(shown("Access change failed") and shown("Remote changed."))
entries={}
assert(shown("No paired pockets."))
assert(click("Install / pair new") and #tools==2 and tools[2]=="remote-install")
assert(click("< Back") and shown("TOOLS"))
""", self.panel.decode())

    def test_pocket_graphics_routes_zero_based_clicks_to_the_same_controls(self):
        from tests.test_builder import LuaRuntime
        lua = LuaRuntime(unpack_returned_tuples=True)
        client = self.presentation.pocket_client(self.remote, self.files["/packages/navigation/pixels.lua"])
        lua.execute(r"""
local App=assert(load(...))("__amaryllis_remote_test")
local graphics,rows,changes=0,{},0
term={
    getSize=function(mode) if mode==1 then return 156,180 end;return 26,20 end,
    setGraphicsMode=function(mode) graphics=mode end,
    drawPixels=function(x,y,data)
        if type(data)=="table" then
            assert(x==0 and y>=0 and y<180 and #data[1]==156)
            rows[y]=data[1];changes=changes+1
        end
    end
}
local app=App.new({schemaVersion=1,coreID=0,token="token",pairID="pair",protocol="amaryllis.remote.v1"})
app.poll=function() end
app.online=true;app.boot="boot";app.navAt=os.clock()
app.nav={coreAlive=true,access=true,systems="READY",systemsActive=true,airborne=true,
    altitude=213.7,speed=0,x=704.2,z=-543.4,session="core",pilotRevision=5,issues={}}
app:draw()
assert(graphics==1 and rows[179] and changes==180)
assert(rows[13]:byte(144)==5 and rows[10]:byte(140)==15,"healthy link shows a green circle")
assert(rows[134]:byte(7)==7 and rows[135]:byte(8)==15,"neutral action uses a grey outline")
for _,bounds in ipairs({{6,42},{54,30},{90,24},{120,30}}) do
    local x,width=table.unpack(bounds)
    local top,bottom=164,177
    local edge=rows[top]:byte(x+1)
    local fill=rows[top+1]:byte(x+2)
    assert(edge==(x==6 and 0 or 7) and rows[bottom]:byte(x+1)==edge)
    assert(fill==(x==6 and 0 or 15),"only the active tab is filled")
    local left,right=width,-1
    local first,last=bottom,top
    for y=top+1,bottom-1 do
        for dx=1,width-2 do
            if rows[y]:byte(x+dx+1)~=fill then
                left,right=math.min(left,dx),math.max(right,dx)
                first,last=math.min(first,y),math.max(last,y)
            end
        end
    end
    assert(left<=right and math.abs(left-(width-1-right))<=1,"centered footer label")
    assert(first-top>=3 and bottom-last>=3,"vertical footer padding")
end
app:draw()
assert(changes==180,"an identical frame should not redraw")
app.nav.issues={{text="CHECK BOILER EFFICIENCY",tone="yellow"}}
app:draw()
assert(rows[13]:byte(144)==4,"warning turns the circle yellow")
app:input("mouse_click",1,143,13)
assert(app.page=="issues" and app:currentIssues()[1].text=="CHECK BOILER EFFICIENCY")
app.nav.issues[2]={text="FR: LIFT FAULT",tone="red"}
for i=3,10 do app.nav.issues[i]={text="ADDITIONAL ISSUE "..i,tone="yellow"} end
app:draw()
assert(rows[13]:byte(144)==14,"a fault takes priority")
app:input("mouse_click",1,132,118)
app:draw()
assert(app.offsets.issues==8,"issue list can be paged")
app:input("mouse_click",1,143,13)
assert(app.page=="home")
app.online=false;app.linkFailed=true;app:draw()
assert(rows[13]:byte(144)==14 and app:currentIssues()[1].text=="CORE LINK LOST")
app.online=true;app.linkFailed=nil;app.nav.issues={};app:draw()
app:input("mouse_click",1,60,163)
assert(app.page=="home","the gap above the footer stays inactive")
app:input("mouse_click",1,60,165)
assert(app.page=="systems")
app:draw()
app:input("mouse_click",1,50,118)
assert(app.page=="review" and app.review.action=="manage_stop")
local sent
app.send=function(_,action,fields) sent={action,fields};return true end
os.getComputerID=function() return 7 end
os.epoch=function() return 100000 end
app:draw()
assert(rows[125]:byte(7)==8 and rows[126]:byte(8)==15,"focused neutral action uses a lighter outline")
app.nav.pilotRevision=6
app:input("mouse_click",1,50,110)
assert(not sent and app.page=="review")
app.nav.pilotRevision=5
app:draw()
app:input("mouse_click",1,50,110)
assert(sent[1]=="manage_stop" and sent[2].pilotRevision==5 and sent[2].coreSession=="core")
app.command=nil
app.nav.selectedAltitude=210
app.nav.minimumY=-64
app.nav.maximumY=280
app.nav.altitudeMode="HOLD"
app.nav.verticalSpeed=.4
local function tap(action)
    app:draw()
    for _,link in ipairs(app.links) do
        if link.action==action then
            app:input("mouse_click",1,(link.x-1)*6+2,link.pixelTop+3)
            return
        end
    end
    error("Missing control: "..action)
end
tap("go:altitude")
assert(app.page=="altitude" and app.form.selectedY==210)
tap("step:10")
tap("step:-1")
assert(app.form.selectedY==219 and app.form.altitude==nil)
tap("edit:selectedY")
keys={enter=28,escape=1,backspace=14}
app:input("paste","235.5")
app:input("key",keys.enter)
assert(app.form.selectedY==235.5)
tap("manage_altitude")
assert(app.review.fields.previousY==210 and app.review.fields.targetY==235.5 and sent[1]=="manage_stop")
tap("back")
assert(app.page=="altitude" and app.form.selectedY==235.5)
tap("manage_altitude")
tap("confirm")
assert(sent[1]=="manage_altitude" and sent[2].previousY==210 and sent[2].targetY==235.5)
assert(sent[2].altitudeMode=="HOLD" and sent[2].destination==nil and app.page=="systems")
app.command=nil
app.page="nav"
app.nav.active=true
app.nav.owned=true
app:startReview(true)
assert(app.page=="review" and app.review.action=="ap_cancel")
app:confirm()
assert(sent[1]=="ap_cancel" and sent[2].pilotRevision==5 and sent[2].coreSession=="core")
app.command=nil
app:startReview(true)
assert(app.review and app.boot=="boot")
os.cancelTimer=function() end
local function receive(action,boot,ok,data)
    app.pending={id="read",action=action,at=os.clock()}
    app:event("rednet_message",0,{v=1,coreID=0,requestID="read",boot=boot,ok=ok,data=data},
        "amaryllis.remote.v1")
end
receive("remote_status","new-boot",false)
assert(not app.online and app.boot==nil and not app.review)
receive("hello","new-boot",true)
receive("remote_status","new-boot",true,{
    session="new-core",pilotRevision=0,access=true,coreAlive=true,
    systems="STOPPED",systemsActive=false
})
assert(app.online and app.boot=="new-boot" and app:freshStatus() and app.nav.access)
app.page="systems"
app:openReview("manage_start")
app:confirm()
assert(sent[1]=="manage_start" and sent[2].pilotRevision==0 and sent[2].coreSession=="new-core")
""", client.decode())


# ======================================================================
# From test_information: Navigator information and assembly/identity regression scenarios.
# ======================================================================
from pathlib import Path
import json,sys,unittest
ROOT=Path(__file__).resolve().parents[1];HOME=ROOT/'disk-builder'
sys.path.insert(0,str(HOME))
import builder
from tests.test_builder import LuaRuntime, collected_checkout, table
from tests.test_state import fixture_source

def collected():
    """Return the checkout's collected sources, shared with other suites (collected_checkout)."""
    return collected_checkout()[1]

def runtime():
    source=collected()
    lua=LuaRuntime(unpack_returned_tuples=True)
    lua.globals().SOURCES=table(lua,{p:d.decode('utf-8')for p,d in source['payload'].items()if p.endswith('.lua')})
    lua.globals().CONFIG=table(lua,json.loads((ROOT/'source/core/avionics/config.json').read_bytes()))
    lua.execute('''
NOW=1;os.clock=function()return NOW end;os.__amaryllisLog=function()end
local loaded={}
function require(name)
 if loaded[name]~=nil then return loaded[name]end
 local path="/"..name:gsub("%.","/")..".lua"
 local source=assert(SOURCES[path],"missing "..path)
 local value=assert(load(source,"@"..path))()
 loaded[name]=value==nil and true or value;return loaded[name]
end
function check(value,label)assert(value,label)end
function clone(t)if type(t)~="table"then return t end;local r={};for k,v in pairs(t)do r[k]=clone(v)end;return r end
''')
    return lua

class InformationTests(unittest.TestCase):
    def test_assembly_sequence_timeout_and_retention(self):
        lua=runtime()
        lua.execute('''
local IO=require("avionics.io");local clock=10
local r=setmetatable({config={network={sensor_stale_seconds=3}},localID=1,
 nowSeconds=function()return clock end,primaryReadings={},assemblyTrack={error="unreadable"}},{__index=IO})
local ok,_,a=r:assemblyGate(clock);check(ok and not a.verified and not a.warning,"unknown stays open")
clock=309;ok,_,a=r:assemblyGate(clock);check(ok and not a.warning,"before five minutes")
clock=310;ok,_,a=r:assemblyGate(clock);check(ok and a.warning and a.unverifiedSeconds==300,"five-minute warning")
clock=600;ok,_,a=r:assemblyGate(clock);check(ok and a.warning,"continued uncertainty stays open")
r.primaryReadings.uuid={value="ship",at=clock}
ok,_,a=r:assemblyGate(clock);check(ok and a.verified and not a.warning,"fresh Sable clears warning")
r.assemblyTrack={definite=false,definiteAt=clock}
ok,_,a=r:assemblyGate(clock);check(ok and a.verified,"fresh Sable wins first check")
r.primaryReadings={};ok,_,a=r:assemblyGate(clock);check(not ok and a.state=="DISASSEMBLED","explicit false locks")
clock=604;ok,_,a=r:assemblyGate(clock);check(ok and a.state~="DISASSEMBLED","stale false is uncertain")
r.assemblyTrack={definite=true,definiteAt=clock}
ok,_,a=r:assemblyGate(clock);check(ok and a.verified,"assembler true verifies fallback")
''')

    def test_configured_modded_frequencies(self):
        lua=runtime()
        lua.execute('''
local Storage=require("avionics.storage");local c=clone(CONFIG)
c.input_frequencies.left_press={"example:some/item","other:frequency"}
local ok,why=Storage.validateConfig(c);check(ok,why)
for _,value in ipairs({"missingcolon",":empty","empty:","a:b:c"})do
 c.input_frequencies.left_press={value,"other:item"}
 check(not Storage.validateConfig(c),"invalid shape "..value)
end
c.input_frequencies.left_press=clone(c.input_frequencies.left_lift)
check(not Storage.validateConfig(c),"duplicate pair")
''')

    def test_uuid_adoption_preserves_intent_and_control_values(self):
        lua=runtime()
        lua.execute(fixture_source()+'''
local io,f,p,clock=setup()
f.uuid="vessel";f.controls.uuid="vessel";f.controls.targets={heading=123,speed=4,altitude=170}
f.controls.modes={heading="SEL",throttle="SEL"}
f.systems.run={uuid="vessel",phase="READY",target=170,currentTargets={FL={vent=123}}}
f.systems.retainedRun=clone(f.systems.run)
io.autopilot={uuid="vessel",active=true};io.positionAnchor={uuid="vessel",active=false}
io.vessel.uuid="new-vessel";io.vessel.valid=true;io.vessel.at=10
io.primaryReadings={uuid={value="new-vessel",at=10}}
io.assemblyTrack={error="unreadable"}
f:adoptVesselIdentity(io,10)
check(f.uuid=="new-vessel" and f.systems.run.uuid=="new-vessel","run adoption")
check(f.controls.uuid=="new-vessel" and io.autopilot.uuid=="new-vessel","dependent association")
check(f.controls.modes.heading=="SEL" and f.controls.targets.altitude==170,"pilot selections retained")
check(f.systems.run.currentTargets.FL.vent==123 and io.autopilot.active,"retained operation")
io.primaryReadings.uuid={value="old-packet",at=1};io.vessel.uuid="old-packet"
f:adoptVesselIdentity(io,10);check(f.uuid=="new-vessel","stale identity rejected")
''')

    def test_retry_state_keeps_retrying_and_counts_cycles(self):
        lua=runtime()
        lua.execute('''
local AP=require("avionics.autopilot");local Anchor=require("avionics.anchor")
for _,class in ipairs({AP,Anchor})do
 local obj=setmetatable({active=true,config={thrust={enabled=true}},since=nil},{__index=class})
 local io={identityReady=false,vessel={at=1}}
 obj:update(io,1,{});check(obj.state=="RETRYING (1)","first attempt")
 obj:update(io,1.1,{});check(obj.state=="RETRYING (1)","same observations deferred")
 obj:update(io,3,{});check(obj.state=="RETRYING (2)","second scheduled attempt")
 obj:update(io,400,{});check(obj.state=="RETRYING (3)","no elapsed failure verdict")
end
local Recovery=require("avionics.telemetry_recovery");local f={};local s={phase="READY",target=170}
Recovery.suspend(f,s,1,"missing");s.telemetryRecovery.attemptCount=7
Recovery.suspend(f,s,400,"missing")
check(f.systemsSnapshot.recovery.state=="RETRYING (7)" and not s.telemetryRecovery.failed,"lift count continues")
''')


    def test_initial_acquisition_lifecycle_uses_actual_decorator(self):
        lua=runtime()
        lua.execute(fixture_source()+'''
local io,f,p,clock=setup()
f.systems.run={phase="VENT_IGNITION",target=160,currentTargets={}}
f.systemsSnapshot={phase="VENT_IGNITION",active=true}
f.initialAcquisitionTarget=160;f.controls.targets.altitude=160
local function phase()
 local s={targets={},nodes={},updatedAt=10};f:decorate(s,io,10);return s.systemsStartup.displayPhase
end
check(phase()=="OPENING STEAM VENTS","opening label")
f.systems.run.phase="MAIN_LIFT";check(phase()=="STATIC INFLATION","initial fill")
f.systems.run.launchLevelTarget=152;f.systems.run.launchDurationSeconds=10
f.systems.run.launchMotionVerified=true
check(phase()=="STATIC INFLATION","minor movement on the pad does not count as liftoff")
f.systems.run.launchAirborne=true
check(phase()=="CAPTURING PITCH ZERO","leveling starts only after confirmed liftoff")
f.controls.targets.altitude=180
check(phase()=="CAPTURING PITCH ZERO","a selector edit cannot bypass launch leveling")
f.controls.targets.altitude=160
f.initialAcquisitionEnded=false
f.systems.run.launchLevelTarget=nil;check(phase()=="ACQUIRING SEL ALT","initial ascent")
f.controls.targets.altitude=180;check(phase()=="ACQUIRING SEL ALT","editing altitude retains launch guidance")
f.controls.targets.altitude=160;check(phase()=="ACQUIRING SEL ALT","returning target retains guidance")
f.initialAcquisitionEnded=false;f.systems.run.airborneStart=true
check(phase()=="READY","airborne adoption")
f.initialAcquisitionEnded=true;f.systems.run.phase="READY"
require("avionics.telemetry_recovery").suspend(f,f.systems.run,10,"STATUS STALE")
check(phase()=="SUSPENDED" and f.systems.run.phase=="READY","recovery keeps the internal READY run")
f.systems.run.telemetryRecovery=nil;f.systemsSnapshot={active=true,phase="PROBING"}
f.systems.run.phase="PROBING";check(phase()=="PROBING","verification keeps its own phase")
''')

    def test_source_ordering_and_assembler_freshness(self):
        lua=runtime()
        lua.execute('''
local S=require("avionics.vessel_sources")
local io={config={network={sensor_stale_seconds=3}},hardwareFingerprint="x",
 primaryReadings={},fallbackReadings={}}
S.acceptPrimary(io,"uuid","new",10)
S.acceptPrimary(io,"uuid","old",9);check(io.primaryReadings.uuid.value=="new","older UUID rejected")
S.acceptPrimary(io,"uuid","same-time-change",10);check(io.primaryReadings.uuid.value=="new","equal-time change rejected")
io.assemblyTrack={definite=false,definiteAt=10}
local v=S.compose(io,10);check(v.uuid=="new" and v.reason~="VESSEL DISASSEMBLED","Sable precedes false")
io.primaryReadings={};io.assemblyTrack={definite=false,definiteAt=1}
v=S.compose(io,10);check(v.uuid=="new" and v.reason~="VESSEL DISASSEMBLED","stale false retains identity")
io.assemblyTrack={definite=false,definiteAt=10}
v=S.compose(io,10);check(v.reason=="VESSEL DISASSEMBLED","fresh explicit false")
''')

    def test_heading_transport_and_documentation_equivalence(self):
        lua=runtime()
        lua.execute('''
local P=require("avionics.display_payload")
local value=P.heading({systemsStartup={phase="MAIN_LIFT",displayPhase="READY"}})
check(value.systemsStartup.displayPhase=="READY","heading receives display phase")
''')
        source=collected()
        for side in ("left","right","main"):
            text=source["library"]["/packages/heading/"+side+"/main.lua"].decode()
            self.assertIn('labels[systems.displayPhase]',text)
            self.assertNotIn('"HOLD OFF"',text)
        for mapping in (source["payload"],source["library"]):
            stripped=dict(mapping)
            builder.information.strip_notes(stripped)
            for path,data in mapping.items():
                if path.endswith(".lua"):
                    self.assertEqual([x[0] for x in builder.source_notes.tokens(data.decode())],
                                     [x[0] for x in builder.source_notes.tokens(stripped[path].decode())],path)
        self.assertTrue(source["sourceDocumentation"])
        self.assertTrue(all(x["summarized"]==x["majorFunctions"] for x in source["sourceDocumentation"]))




# ======================================================================
# From test_heading_glyphs: Heading display text: single-cell delta and degree glyphs, and the ANCHORED bottom-left label.
# ======================================================================
import re
import unittest

import project
from tests import test_builder as support

PATH = "source/library/packages/common/heading-main.lua"


class HeadingGlyphTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.text = (project.ROOT / PATH).read_text(encoding="utf-8")

    def section(self):
        start = self.text.index("local GLYPH = {")
        end = self.text.index("\nend\n", self.text.index("function GLYPH.width")) + 5
        put_start = self.text.index("local function put(")
        put_end = self.text.index("\n-- Summary: Wrap message words", put_start)
        return self.text[start:end] + self.text[put_start:put_end] + "\n"

    def run_lua(self, body):
        lua, _ = support.native_runtime()
        lua.execute("local function color(name) return name end\n" + self.section() + body)

    def test_glyphs_are_single_cells_and_other_text_is_replaced(self):
        self.run_lua(r'''
local readout="HDG "..GLYPH.DELTA.." ".."+12.5"..GLYPH.DEGREE
assert(GLYPH.width(readout)==12,GLYPH.width(readout))
local cells=GLYPH.cells(readout)
assert(cells[5]=="\206\148" and cells[12]=="\194\176")
assert(safeText("A\226\134\146B\7")=="A?B?","other characters each become one ?: "..safeText("A\226\134\146B\7"))
local surface={width=13,height=1,rows={{chars={},fg={},bg={}}}}
for x=1,13 do surface.rows[1].chars[x]=" " end
put(surface,13-GLYPH.width(readout)+1,1,readout,"white")
assert(table.concat(surface.rows[1].chars)==" "..readout,"right-aligned by cells")
''')

    def test_heading_readout_and_plain_row_fallback(self):
        self.assertIn('"HDG "..GLYPH.DELTA.." "..shown(shortestDelta(current,target),1,true)..GLYPH.DEGREE', self.text)
        self.assertNotIn('"RATE "', self.text, "the manual-heading yaw-rate readout is removed")
        self.assertIn("put(surface,width-GLYPH.width(readout)+1,2,readout", self.text)
        self.assertNotIn('"ERROR "', self.text)
        self.assertIn('type(displayObject.monitor.blit) == "function" and #text == surface.width', self.text)


class HeadingGraphicsTests(unittest.TestCase):
    """Exercise pixel writes and recovery against the production heading renderer."""

    def setUp(self):
        text = (project.ROOT / PATH).read_text(encoding="utf-8")
        start = text.index("local function finite(value)")
        end = text.index("local function say(message)")
        self.lua, _ = support.native_runtime()
        self.lua.execute("local timeout,pollInterval=2,0.25\nlocal config={}\n" +
                         text[start:end] + r'''
CFG=config
DRAW=drawToMonitor
LEAVE=leaveGraphics
PIXEL=Pixel
WRITES={}; MODES={}; BLITS=0; FROZEN=false; PIXEL_WIDTH=342; FAIL=false
MONITOR={
 getSize=function(mode) if mode then return PIXEL_WIDTH,90 end return 57,10 end,
 setGraphicsMode=function(mode) MODES[#MODES+1]=mode end,
 setFrozen=function(value) FROZEN=value end,
 drawPixels=function(x,y,rows)
  assert(x==0 and y>=0 and y+#rows<=90,'pixel bounds')
  for _,row in ipairs(rows)do
   assert(#row==PIXEL_WIDTH,'pixel row width')
   for i=1,#row do assert(row:byte(i)<=15,'mode 1 byte index') end
  end
  if FAIL then error('simulated peripheral failure') end
  WRITES[#WRITES+1]={x=x,y=y,rows=rows}
 end,
 setCursorPos=function()end,
 setBackgroundColor=function()end,
 clear=function()end,
 blit=function(text,fg,bg) assert(#text==#fg and #fg==#bg);BLITS=BLITS+1 end,
 write=function()BLITS=BLITS+1 end,
}
DISPLAY={monitor=MONITOR,display='center'}
SNAP={vessel={valid=true,heading=90,forwardSpeed=2,altitude=160,verticalSpeed=0},
 targets={heading=90,speed=3,altitude=160},modes={heading='SEL',throttle='SEL'},anchor='OFF'}
''')

    def test_batch_cache_resize_and_stale_frame(self):
        self.lua.execute('''
DRAW(DISPLAY,SNAP)
assert(#WRITES==1 and #WRITES[1].rows==90 and MODES[1]==1)
assert(not FROZEN and BLITS==0)
DRAW(DISPLAY,SNAP);assert(#WRITES==1 and #MODES==1,'unchanged frame sends no pixels')
PIXEL_WIDTH=348;DRAW(DISPLAY,SNAP)
assert(#WRITES==2 and #WRITES[2].rows==90,'resize repaints')
SNAP.displayStale=true;DRAW(DISPLAY,SNAP)
assert(#WRITES>2,'stale warning changes pixels')
assert(not FROZEN)
''')

    def test_graphics_failure_restores_text_and_stops_retrying(self):
        self.lua.execute('''
FAIL=true;DRAW(DISPLAY,SNAP)
assert(DISPLAY.graphicsFailed and MODES[#MODES]==0 and not FROZEN)
assert(BLITS>0 and DISPLAY.pixelRows==nil,'text frame replaces failed graphics')
local modes=#MODES;FAIL=false;DRAW(DISPLAY,SNAP)
assert(#MODES==modes and #WRITES==0,'failed backend waits for reattachment')
''')

    def test_missing_mod_and_explicit_text_use_existing_renderer(self):
        self.lua.execute('''
CFG.graphicsMode='text';DRAW(DISPLAY,SNAP)
assert(#MODES==0 and BLITS>0)
CFG.graphicsMode=nil;MONITOR.setGraphicsMode=nil;DISPLAY.previous=nil
DRAW(DISPLAY,SNAP);assert(#WRITES==0)
''')

    def test_exit_restores_text_and_clears_cached_frame(self):
        self.lua.execute('''
DRAW(DISPLAY,SNAP);assert(LEAVE(DISPLAY))
assert(MODES[#MODES]==0 and DISPLAY.pixelRows==nil and DISPLAY.previous==nil)
''')

    def test_native_tapes_keep_markers_and_handle_wrap_and_offscale_altitude(self):
        self.lua.execute('''
for _,glyph in pairs(PIXEL.font)do assert(#glyph==35,'five by seven font geometry')end
for _,pair in ipairs({'0O','1I','5S','8B'})do
 assert(PIXEL.font[pair:sub(1,1)]~=PIXEL.font[pair:sub(2,2)],'distinct instrument glyphs')
end
SNAP.targets.heading=0.1;SNAP.vessel.heading=359.9
SNAP.targets.altitude=290;SNAP.vessel.altitude=160
local image=assert(PIXEL.frame(SNAP,'center',57,10,342,90))
local rows=PIXEL.seal(image)
assert(#rows==90 and #rows[1]==342)
local gold,white=0,0
for _,row in ipairs(rows)do for x=1,#row do
 local byte=row:byte(x);if byte==4 then gold=gold+1 elseif byte==0 then white=white+1 end
end end
assert(gold>0 and white>0,'measured and target markers are both drawn')
SNAP.displayStale=true
assert(PIXEL.frame(SNAP,'center',57,10,342,90)==nil,'stale data uses existing warning renderer')
SNAP.displayStale=false;SNAP.fleetBoot={ready=false,phase='DISCOVERING'};SNAP.assembly={state='ASSEMBLED'}
assert(PIXEL.frame(SNAP,'center',57,10,342,90)==nil,'startup gates remain authoritative')
''')

    def test_curved_tape_cardinals_wrap_and_keep_numeric_readouts(self):
        self.lua.execute('''
local original=PIXEL.text
local labels={}
local tape={}
PIXEL.text=function(image,x,y,value,...)
 labels[value]=true
 if x<200 and y>35 and y<60 then tape[value]=true end
 return original(image,x,y,value,...)
end
for _,case in ipairs({{0,'N','000'},{90,'E','090'},{180,'S','180'},{270,'W','270'},
 {359.9,'N','000'},{359.99,'N','000','000.0'},{0.1,'N','000'}})do
 labels={};tape={};SNAP.vessel.heading=case[1];SNAP.targets.heading=case[1]
 assert(PIXEL.frame(SNAP,'center',57,10,342,90))
 assert(tape[case[2]] and not tape[case[3]],'cardinal replaces degree label')
 assert(labels[case[4] or string.format('%05.1f',case[1])],'precise heading remains numeric')
 assert(not labels['360.0'],'rounded heading wraps to zero')
end
labels={};SNAP.vessel.heading=30
PIXEL.frame(SNAP,'center',57,10,342,90)
assert(labels['030'],'intermediate bearings remain numeric')
PIXEL.text=original
''')

    def test_flower_only_appears_for_fresh_disassembled_snapshot(self):
        self.lua.execute('''
SNAP.assembly={state='DISASSEMBLED'}
local image=assert(PIXEL.frame(SNAP,'center',57,10,342,90))
local purple=0
for _,row in ipairs(PIXEL.seal(image))do for x=1,#row do
 if row:byte(x)==10 then purple=purple+1 end
end end
assert(purple>100,'flower has visible purple petals')
SNAP.displayStale=true
assert(PIXEL.frame(SNAP,'center',57,10,342,90)==nil,'stale assembly cannot show fresh disassembled screen')
SNAP.displayStale=false;SNAP.assembly.state='UNKNOWN'
assert(PIXEL.frame(SNAP,'center',57,10,342,90)==nil,'unknown assembly retains its own warning')
''')

    def test_altitude_values_stay_above_and_below_tape(self):
        self.lua.execute('''
local original=PIXEL.text
local calls={}
PIXEL.text=function(image,x,y,value,index,scale,align,available)
 calls[#calls+1]={x=x,y=y,value=value,index=index,scale=scale,align=align}
 return original(image,x,y,value,index,scale,align,available)
end
SNAP.vessel.altitude=250.4
local lastY
for _,target in ipairs({270.4,250.4,230.4})do
 calls={};SNAP.targets.altitude=target
 assert(PIXEL.frame(SNAP,'center',57,10,342,90))
 local selected,current
 for _,call in ipairs(calls)do
  if call.value==string.format('%.1f',target)and call.index==4 then selected=call end
  if call.value=='250.4'and call.index==0 then current=call end
 end
 assert(selected and current,'both altitude values present')
 assert(not lastY or selected.y==lastY,'target readout stays below tape')
 assert(current.y<27 and selected.y>64,'current above tape and target below tape')
 assert(current.align=='center'and selected.align=='center'and current.x==selected.x,
  'altitude readouts share the section centre')
 lastY=selected.y
end
PIXEL.text=original
''')

    def test_native_heading_title_matches_selected_manual_and_ap_modes(self):
        self.lua.execute('''
local original=PIXEL.text
local title
PIXEL.text=function(image,x,y,value,index,scale,align,available)
 if x==100 and y==2 then assert(align=='center');title=value end
 return original(image,x,y,value,index,scale,align,available)
end
for mode,expected in pairs({SEL='SEL HDG',MANUAL=''})do
 SNAP.modes.heading=mode;SNAP.autopilot=nil;title=nil
 assert(PIXEL.frame(SNAP,'center',57,10,342,90))
 assert((title or '')==expected,'heading mode label')
end
SNAP.autopilot={active=true,state='DECEL',requestedHeading=90}
assert(PIXEL.frame(SNAP,'center',57,10,342,90))
assert(title=='AP - DECEL','AP state label')
PIXEL.text=original
''')

    def test_mode_boxes_are_white_and_altitude_status_is_plain_text(self):
        self.lua.execute('''
local original=PIXEL.text
local labels={}
PIXEL.text=function(image,x,y,value,index,scale,align,available)
 if y==2 then labels[value]=index end
 return original(image,x,y,value,index,scale,align,available)
end
SNAP.systemsStartup={active=true,phase='READY'}
SNAP.vessel.sourceMode='PRIMARY'
local rows=PIXEL.seal(assert(PIXEL.frame(SNAP,'center',57,10,342,90)))
assert(labels['SEL SPD']==15 and labels['SEL HDG']==15,'mode labels have black lettering')
assert(labels['SBLE']==7 and not labels['READY'],'Sable uses gray')
SNAP.vessel.sourceMode='FALLBACK';labels={}
PIXEL.frame(SNAP,'center',57,10,342,90)
assert(labels['PRHP']==4 and not labels['SBLE'],'peripheral fallback uses yellow')
assert(rows[1]:byte(35)==0 and rows[1]:byte(170)==0,'mode boxes are white')
for x=276,342 do assert(rows[1]:byte(x)==15,'status has no filled box') end
SNAP.systemsStartup={phase='ABORTED'};labels={}
PIXEL.frame(SNAP,'center',57,10,342,90)
assert(labels['ABORTED']==14,'error status remains red text')
SNAP.systemsStartup={phase='STOPPED'};labels={}
local offline=PIXEL.seal(PIXEL.frame(SNAP,'center',57,10,342,90))
assert(labels['OFFLINE']==7 and labels['ALT OFFLINE']==nil,'offline label is shortened')
for x=276,342 do assert(offline[1]:byte(x)==15,'offline remains unboxed') end
SNAP.vessel.altitude=306;os.clock=function()return 1 end;labels={}
local descend=PIXEL.seal(PIXEL.frame(SNAP,'center',57,10,342,90))
assert(labels['DESCEND']==15,'descend has black lettering')
assert(descend[1]:byte(300)==14,'descend has a red box')
os.clock=function()return 0 end;labels={}
local pressure=PIXEL.seal(PIXEL.frame(SNAP,'center',57,10,342,90))
assert(labels['LOW PRESS']==14,'alternating low pressure remains red text')
for x=276,342 do assert(pressure[1]:byte(x)==15,'low pressure remains unboxed') end
PIXEL.text=original
''')

    def test_speedometer_retains_signed_and_above_scale_readouts(self):
        self.lua.execute('''
local original=PIXEL.text
local values={}
PIXEL.text=function(image,x,y,value,index,scale,align,available)
 values[value]=true
 return original(image,x,y,value,index,scale,align,available)
end
for _,speed in ipairs({0,28.5,-12.3,45.6})do
 local image=PIXEL.new(80,90);values={}
 PIXEL.speedometer(image,0,80,90,1,speed,29)
 assert(values[string.format('%.1f',speed)],'measured speed stays signed and unclamped')
 assert(values['b/s'],'speed unit visible')
end
values={};PIXEL.speedometer(PIXEL.new(80,90),0,80,90,1,nil,nil)
assert(values['--'],'invalid speed has no invented measurement')
PIXEL.text=original
''')

    def test_throttle_selector_uses_mode_specific_request_and_continuous_dividers(self):
        self.lua.execute('''
local original=PIXEL.text
local labels={}
PIXEL.text=function(image,x,y,value,index,scale,align,available)
 labels[value]=index
 return original(image,x,y,value,index,scale,align,available)
end
for _,case in ipairs({{'MANUAL','MAN THR','+0.12','b/s2'},
 {'SEL','SEL SPD','3.0','b/s'},{'DIRECT','DIR RPM','128','RPM'}})do
 labels={};SNAP.propulsion={mode=case[1],manualAcceleration=.12,directRpm=128}
 SNAP.modes.throttle=case[1]
 local image=assert(PIXEL.frame(SNAP,'center',57,10,342,90))
 assert(labels[case[2]] and labels[case[3]]==4 and labels[case[4]],'mode and selector units')
 for value in pairs(labels)do assert(not value:find('REQ ',1,true),'old request indicator removed')end
 local rows=PIXEL.seal(image)
 assert(rows[12]==string.rep(string.char(7),342),'upper divider continuous')
 assert(rows[80]:sub(1,69)==string.rep(string.char(7),69),'speed footer divider retained')
 assert(rows[80]:sub(71,274)==string.rep(string.char(15),204),'heading footer divider removed')
 assert(rows[80]:sub(275)==string.rep(string.char(7),68),'altitude footer divider retained')
 for y=12,80 do
  for _,x in ipairs({70,275}) do assert(rows[y]:byte(x)==7,'internal dividers join horizontal rules') end
 end
 for y=13,79 do assert(rows[y]:byte(1)==15 and rows[y]:byte(342)==15,'outer edges remain open') end
end
PIXEL.text=original
''')

    def test_heading_transport_carries_requests_and_requires_verified_rpm(self):
        payload = (project.ROOT / 'source/core/avionics/display_payload.lua').read_text(encoding='utf-8')
        self.lua.globals().PAYLOAD = self.lua.execute(payload)
        self.lua.execute('''
local state={thrust={mode='DIRECT',request={manualAcceleration=.12,directRpm=128}},
 settings={thrust={directRpmVerified=false}}}
local packet=PAYLOAD.heading(state)
assert(packet.propulsion.mode=='DIRECT'and packet.propulsion.manualAcceleration==.12)
assert(packet.propulsion.directRpm==nil,'unverified rpm is withheld')
state.settings.thrust.directRpmVerified=true
assert(PAYLOAD.heading(state).propulsion.directRpm==128)
state.anchorControl={active=true,state='BRAKING'}
assert(PAYLOAD.heading(state).propulsion.directRpm==0 and state.thrust.request.directRpm==128)
state.thrust.mode="MANUAL"
assert(PAYLOAD.heading(state).propulsion.manualAcceleration==0 and state.thrust.request.manualAcceleration==.12)
state.anchorControl.active=false
assert(PAYLOAD.heading(state).propulsion.manualAcceleration==.12)
assert(PAYLOAD.heading(state).propulsion.directRpm==128)
''')

    def test_ap_owns_header_and_colours_only_command_readouts_purple(self):
        self.lua.execute('''
local original=PIXEL.text
local labels={}
PIXEL.text=function(image,x,y,value,index,scale,align,available)
 labels[value]=index
 return original(image,x,y,value,index,scale,align,available)
end
SNAP.autopilot={active=true,state='CRUISE',requestedHeading=100,requestedSpeed=25,distance=3900,crossTrack=0}
SNAP.targets.altitude=215;SNAP.propulsion={mode='SEL'}
local rows=PIXEL.seal(assert(PIXEL.frame(SNAP,'center',57,10,342,90)))
local purple=0
for y=1,11 do for x=1,342 do
 local byte=rows[y]:byte(x)
 assert(byte==15 or byte==10,'header contains AP purple only')
 if byte==10 then purple=purple+1 end
end end
assert(purple>0 and labels['AP - CRUISE']==15,'purple box has black text')
assert(labels['100.0']==10 and labels['215.0']==10 and labels['25.0']==10,'AP targets purple')
assert(labels['160.0']==0,'measured altitude stays white')
SNAP.autopilot.active=false
labels={};PIXEL.frame(SNAP,'center',57,10,342,90)
assert(labels['AP - CRUISE']==nil and labels['215.0']==4,'pilot appearance restored')
PIXEL.text=original
''')

    def test_selected_strafe_scale_tracks_remaining_distance_and_ap_priority(self):
        self.lua.execute('''
local original=PIXEL.deviation
local called,value,colour,label
PIXEL.deviation=function(image,left,right,middle,height,small,remaining,index,detail)
 called=true;value=remaining;colour=index;label=detail
 return original(image,left,right,middle,height,small,remaining,index,detail)
end
SNAP.lateralControl={mode='SEL',active=true,state='MOVING'}
for _,remaining in ipairs({-25,-6.5,0,6.5,25})do
 SNAP.lateralControl.remaining=remaining;called=false
 assert(PIXEL.frame(SNAP,'center',57,10,342,90))
 assert(called and value==remaining and colour==4,'selected strafe distance and yellow marker')
 if remaining<0 then assert(label:find(' L ',1,true))end
 if remaining>0 then assert(label:find(' R ',1,true))end
end
SNAP.lateralControl.active=false;called=false
PIXEL.frame(SNAP,'center',57,10,342,90);assert(not called,'inactive strafe hides scale')
SNAP.lateralControl.active=true
SNAP.autopilot={active=true,state='CRUISE',crossTrack=-1.8,requestedHeading=90,requestedSpeed=20,distance=300}
PIXEL.frame(SNAP,'center',57,10,342,90)
assert(value==-1.8 and colour==0 and label:find('DEV ',1,true),'AP owns shared scale')
PIXEL.deviation=original
''')

    def test_vertical_motion_lines_curve_and_scroll_with_vertical_speed(self):
        self.lua.execute('''
local clock=0;local realClock=os.clock;os.clock=function() return clock end
-- Draw one frame of the column (x 10-40, tape rows 5-35, pointer row 20)
-- after advancing the clock, and list each gray line's row, width and centre.
local function lines(vs,step,small)
 clock=clock+(step or 0)
 local image=PIXEL.new(80,80)
 PIXEL.verticalMotion(image,10,40,5,35,20,small or 1,vs)
 local found={}
 for y=1,80 do
  local first,last
  for x=1,80 do if image.rows[y][x]==string.char(7) then first=first or x;last=x end end
  if first then found[#found+1]={y=y-1,width=last-first+1,centre=(first+last)/2} end
 end
 return found
end
local function rows(found) local out={} for i,l in ipairs(found)do out[i]=l.y end return table.concat(out,',') end
local function widthAt(found,y) for _,l in ipairs(found)do if l.y==y then return l.width end end end
assert(#lines(nil,0)==0,'empty without a vertical speed')
-- Lines every 5 rows inside the tape span, sharing one centre.
local level=lines(0,0)
assert(#level>=6,'lines fill the tape span')
for i,l in ipairs(level)do
 assert(l.y>=5 and l.y<=35,'inside the tape rows')
 assert(l.centre==level[1].centre,'one centre for every width')
 if i>1 then assert(l.y-level[i-1].y==5,'5 pixels apart') end
end
local still=rows(level)
assert(rows(lines(0,10))==still,'level flight stands still')
assert(rows(lines(.04,10))==still,'below 0.05 b/s stands still')
assert(rows(lines(-.04,10))==still,'below 0.05 b/s descending stands still')
-- 1 b/s scrolls 12/sqrt(5) = 5.37 px/s: 0.75 s climbing moves the lines
-- 4 rows down (one row up, modulo the 5-pixel spacing); the same descent
-- brings them back.
local climbed=lines(1,.75)
assert(climbed[1].y==level[1].y-1 or climbed[1].y==level[1].y+4,'climb moves the lines down: '..rows(climbed))
assert(rows(lines(-1,.75))==still,'descent moves them back up')
-- Widths: 14 level with the pointer (row 20), 8 on the end rows.
local probe;local guard=0
repeat probe=lines(.3,.25);guard=guard+1 until widthAt(probe,20) or guard>200
assert(widthAt(probe,20)==14,'14 pixels level with the pointer')
guard=0;repeat probe=lines(.3,.25);guard=guard+1 until widthAt(probe,5) or guard>200
assert(widthAt(probe,5)==8,'8 pixels on the top row')
for _,l in ipairs(probe)do assert(l.width>=8 and l.width<=14 and l.width%2==0,'even widths 8-14') end
-- 50 b/s scrolls at the 5 b/s rate (12 px/s); a 30 s pause advances 1 s.
local start=lines(0,0)[1].y
local fast=lines(50,1)[1].y
local capped=lines(0,0);local pause=lines(-5,0);pause=lines(-5,30)[1].y
assert((fast-start)%5==12%5,'5 b/s cap: '..start..' to '..fast)
assert((pause-fast)%5==(-12)%5,'a long pause advances 1 s: '..fast..' to '..pause)
-- Integer scale 2 doubles widths and spacing.
local big=lines(0,0,2)
for i,l in ipairs(big)do if i>1 then assert(l.y-big[i-1].y==10,'10 pixels apart at scale 2') end end
local wide=0;for _,l in ipairs(big)do wide=math.max(wide,l.width)end
assert(wide>=24 and wide<=28,'scale 2 lines reach 28 pixels: '..wide)
os.clock=realClock
''')

    def test_vertical_motion_column_sits_beside_the_altitude_tape(self):
        self.lua.execute('''
local original=PIXEL.verticalMotion
local args
PIXEL.verticalMotion=function(image,left,right,top,bottom,middle,small,vs)
 args={left=left,right=right,top=top,bottom=bottom,middle=middle,small=small,vs=vs}
 return original(image,left,right,top,bottom,middle,small,vs)
end
SNAP.vessel.verticalSpeed=1.5
assert(PIXEL.frame(SNAP,'center',57,10,342,90))
-- 342 px: altitude axis at 226, current-altitude pointer to 232, the
-- altitude section's right margin at 268.
assert(args.left==240 and args.right==266,'column right of the pointer: '..args.left..'-'..args.right)
assert(args.top==30 and args.bottom==64 and args.middle==47,'tape rows')
assert(args.vs==1.5 and args.small==1)
-- The centre monitor shows its error screen without vertical speed; a side
-- heading monitor keeps its tapes and passes nil, leaving the column empty.
SNAP.vessel.verticalSpeedValid=false
assert(PIXEL.frame(SNAP,'left',57,10,342,90));assert(args.vs==nil,'invalid reading passes nil')
SNAP.vessel.verticalSpeedValid=nil;SNAP.vessel.altitude=nil
assert(PIXEL.frame(SNAP,'left',57,10,342,90));assert(args.vs==nil,'missing altitude passes nil')
SNAP.vessel.altitude=160;SNAP.vessel.verticalSpeed=0
PIXEL.verticalMotion=original
''')

    def test_native_layout_bounds_for_all_modes_and_monitor_sizes(self):
        self.lua.execute('''
for _,size in ipairs({{240,80},{342,90},{480,144},{684,180},{960,300}})do
 for _,heading in ipairs({0,0.1,180,359.9})do
  SNAP.vessel.heading=heading;SNAP.targets.heading=(heading+170)%360
  for _,mode in ipairs({'MANUAL','SEL','AP','RECOVERING'})do
   SNAP.modes.heading=mode
   SNAP.autopilot=(mode=='AP' or mode=='RECOVERING')and
    {active=true,state=mode=='AP'and'CRUISE'or'RECOVERING',requestedHeading=50,
     requestedSpeed=20,distance=3900,crossTrack=-11.8}or nil
   local image=assert(PIXEL.frame(SNAP,'center',57,10,size[1],size[2]))
   local rows=PIXEL.seal(image)
   assert(#rows==size[2])
   for _,row in ipairs(rows)do assert(#row==size[1])end
  end
 end
end
''')


class HeadingAnchorLabelTests(unittest.TestCase):
    def test_anchor_owns_the_bottom_left_until_released(self):
        text = (project.ROOT / PATH).read_text(encoding="utf-8")
        start = text.index("local function finite(value)")
        end = text.index("-- Summary: Build and flush the selected cached display view.")
        lua, _ = support.native_runtime()
        lua.execute("local timeout,pollInterval=2,0.25\nlocal config={}\n" + text[start:end] + r'''
local function bottom(anchor,ap)
 local snap={vessel={valid=true,heading=90,forwardSpeed=2,altitude=160,verticalSpeed=0},
  targets={heading=90,speed=3,altitude=160},modes={heading='SEL',throttle='SEL'},anchor=anchor,autopilot=ap}
 local s=drawHorizontalHeading(snap,57,10)
 return table.concat(s.rows[10].chars,"",1,20),s.rows[10].fg[1]
end
local label,tone=bottom('ANCHORED')
assert(label:match("^ANCHORED ") and tone==color("yellow"),label)
label,tone=bottom('BRAKING',{active=true,state='CRUISE',cruiseSpeed=3,distance=40,crossTrack=0})
assert(label:match("^ANCHORED ") and tone==color("yellow"),"supersedes REQ and DIST: "..label)
label=bottom('OFF');assert(label:match("^REQ 3.0 b/s"),label)
label=bottom('OFF',{active=true,state='ALIGN',cruiseSpeed=25,requestedSpeed=0})
assert(label:match("^REQ 0.0 b/s"),label)
label=bottom('OFF',{active=true,state='ACCEL',cruiseSpeed=25,requestedSpeed=4.5})
assert(label:match("^REQ 4.5 b/s"),label)
local retry=drawHorizontalHeading({
 vessel={valid=true,heading=90,forwardSpeed=2,altitude=160,verticalSpeed=0},
 autopilot={active=true,state='RETRYING (2)',requestedHeading=90,crossTrack=4,distance=50},
},57,10)
assert(retry.rows[1].fg[1]==color("yellow"),"AP retry uses the recovery color")
assert(table.concat(retry.rows[8].chars):find("WAITING FOR TELEMETRY",1,true))
''')


class APStatusAgreementTests(unittest.TestCase):
    """Every AP status display shows the same state, including FINAL on final approach."""
    # (core state, core displayState, shown); displayState None is an older core.
    CASES = (('CRUISE', 'CRUISE', 'CRUISE'), ('DECEL', 'DECEL', 'DECEL'), ('DECEL', 'FINAL', 'FINAL'),
             ('ARRIVAL', 'ARRIVAL', 'ARRIVAL'), ('DECEL', None, 'DECEL'))

    def cases(self):
        return "CASES={" + ",".join("{state=%r,displayState=%s,shown=%r}" % (a, 'nil' if b is None else repr(b), c)
                                    for a, b, c in self.CASES) + "}\n"

    def test_heading_payload_carries_display_state(self):
        lua = runtime()
        lua.execute(self.cases() + '''
local P=require("avionics.display_payload")
for _,c in ipairs(CASES) do
 local ap=P.heading({autopilot={active=true,state=c.state,displayState=c.displayState}}).autopilot
 check(ap.state==c.state and ap.displayState==c.displayState,"payload keeps state and displayState")
end
''')

    def test_heading_displays_show_display_state(self):
        text = (project.ROOT / PATH).read_text(encoding="utf-8")
        start = text.index("local function finite(value)")
        sanitizer = text.index("local function sanitizeSnapshot(state)")
        end = text.index("\nend\n", sanitizer) + 5
        lua, _ = support.native_runtime()
        lua.execute("local timeout,pollInterval=2,0.25\nlocal config={}\n" + text[start:end] + self.cases() + r'''
for _,c in ipairs(CASES) do
 local snap=sanitizeSnapshot({vessel={valid=true,heading=90,forwardSpeed=2,altitude=160,verticalSpeed=0},
  targets={heading=90,altitude=160},modes={heading='SEL',throttle='SEL'},
  autopilot={active=true,state=c.state,displayState=c.displayState,requestedHeading=90,distance=40,crossTrack=0}})
 local expected='AP - '..c.shown
 local s=drawHorizontalHeading(snap,57,10)
 local row=table.concat(s.rows[1].chars)
 assert(row:sub(1,#expected)==expected and row:sub(#expected+1,#expected+1)==' ','text heading title: '..row)
 local labels={};local original=Pixel.text
 Pixel.text=function(image,x,y,value,...) labels[#labels+1]=value;return original(image,x,y,value,...) end
 assert(Pixel.frame(snap,'center',57,10,342,90))
 Pixel.text=original
 local titles=0
 for _,v in ipairs(labels) do
  if tostring(v):sub(1,5)=='AP - ' then assert(v==expected,'pixel title '..tostring(v)..' for '..expected);titles=titles+1 end
 end
 assert(titles>0,'pixel AP title drawn')
end
local recovering=sanitizeSnapshot({systemsStartup={active=true,phase='SUSPENDED',displayPhase='READY'}})
local hold,tone=altitudeHoldIndicatorRaw(recovering,false)
assert(hold=='LIFT PAUSED' and tone=='yellow','recovery takes priority over the last READY label')
''')

    def test_navigator_header_and_chevron_show_display_state(self):
        NavigatorGraphicsTests.setUpClass()
        NavigatorGraphicsTests().runtime().execute(self.cases() + """
local ui,s=navFixture(342,216,'NAV')
s.autopilot.active=true
s.autopilot.route={kind='waypoints',index=1,entries={{name='ONE',x=1,z=2}}}
for _,c in ipairs(CASES) do
 s.autopilot.state=c.state;s.autopilot.displayState=c.displayState
 TEXTS={};assert(ui:draw(s))
 assert(hasText('AP - '..c.shown),'navigator header AP - '..c.shown)
 local third=c.shown=='FINAL' and 'FINAL' or 'DECEL'
 local other=third=='FINAL' and 'DECEL' or 'FINAL'
 local found,stray=false,false
 for _,text in ipairs(TEXTS) do found=found or text==third;stray=stray or text==other end
 assert(found and not stray,'third chevron reads '..third)
end
""")


class HeadingDestinationNameTests(unittest.TestCase):
    def test_long_destination_names_end_in_two_dots(self):
        text = (project.ROOT / PATH).read_text(encoding="utf-8")
        start = text.index("local function finite(value)")
        end = text.index("-- Summary: Build and flush the selected cached display view.")
        lua, _ = support.native_runtime()
        lua.execute("local timeout,pollInterval=2,0.25\nlocal config={}\n" + text[start:end] + r'''
local function top(name,width)
 local snap={vessel={valid=true,heading=90,forwardSpeed=2,altitude=160,verticalSpeed=0},targets={heading=90,speed=3,altitude=160},
  modes={heading='SEL',throttle='SEL'},anchor='OFF',autopilot={active=true,state='CRUISE',destinationName=name,cruiseSpeed=3,distance=40,crossTrack=0}}
 return table.concat(drawHorizontalHeading(snap,width,10).rows[1].chars)
end
local row=top("3000000, -3000000",30)
assert(row:find(" 3000000.. ",1,true),"a long name keeps its start and ends in two dots: "..row)
row=top("12, 34",30)
assert(row:find(" 12, 34 ",1,true),"a short name is shown whole: "..row)
''')


# ======================================================================
# From test_ship_boiler_display: Ship page chamber headers show each chamber's lowest measured boiler efficiency.
# ======================================================================
import unittest

import project
from tests import test_builder as support




# ======================================================================
# From test_stale_status_text: Stale data is named with its age once it has been stale for more than 10 s.
# ======================================================================
import re
import unittest

import project
from tests import test_builder as support

FINITE = "local function finite(v) return type(v)=='number' and v==v and v~=math.huge and v~=-math.huge end\n"


def extract(path, name):
    text = (project.ROOT / path).read_text(encoding="utf-8")
    return re.search(r"function " + re.escape(name) + r"\(.*?\nend\n", text, re.S).group(0), text


class StaleStatusTextTests(unittest.TestCase):
    def lua(self, prefix, function, body):
        lua, _ = support.native_runtime()
        lua.execute(prefix + FINITE + function + body)

    def test_silent_chamber_is_named_after_ten_seconds_with_its_age(self):
        function, text = extract("source/core/avionics/io.lua", "IO:staleStatusText")
        self.lua("IO={STALE_NOTICE_SECONDS=10}\n", function, r'''
local io={}
assert(IO.staleStatusText(io,"FL",8,100)==nil,"no fault inside 10 s")
assert(IO.staleStatusText(io,"FL",12.4,100)=="CHAMBER FL SILENT 12 S; CHECK POWER AND LINK")
''')
        self.assertIn("{ self:staleStatusText(quadrant, age, now) }", text)
        self.assertNotIn('"STALE STATUS"', text)
        self.assertNotIn('" LIFT STATUS STALE"', text)

    def test_chamber_unheard_since_core_start_counts_from_first_snapshot(self):
        function, _ = extract("source/core/avionics/io.lua", "IO:staleStatusText")
        self.lua("IO={STALE_NOTICE_SECONDS=10}\n", function, r'''
local io={}
assert(IO.staleStatusText(io,"BR",nil,50)==nil)
assert(IO.staleStatusText(io,"BR",nil,58)==nil)
assert(IO.staleStatusText(io,"BR",nil,62)=="CHAMBER BR SILENT SINCE CORE START (12 S); CHECK POWER AND LINK")
assert(IO.staleStatusText(io,"BR",1,63)==nil and io.silentSince.BR==nil,"a fresh status resets the count")
''')

    def test_propulsion_roles_are_named_with_age(self):
        function, text = extract("source/core/avionics/thrust.lua", "Thrust.staleText")
        self.lua("Thrust={STALE_NOTICE_SECONDS=10}\n", function, r'''
assert(Thrust.staleText("THRUST-LB","STATUS",6)=="WAITING FOR THRUST-LB STATUS")
assert(Thrust.staleText("THRUST-LB","STATUS",14.2)=="THRUST-LB STATUS STALE 14 S")
assert(Thrust.staleText("PRIMARY-LEFT","READBACK",nil)=="PRIMARY-LEFT READBACK UNAVAILABLE")
''')
        for old in ('"STATUS STALE"', '"NO STATUS"', '"CONTROLLER STATUS STALE"', '"CONTROLLER READBACK STALE"'):
            self.assertNotIn(old, text)



# ======================================================================
# From test_supervision_text: Propulsion stops with a message that says how long the core supervisor has been silent.
# ======================================================================
import unittest

import project
from tests import test_builder as support


class SupervisionTextTests(unittest.TestCase):
    def worker(self):
        lua, _ = support.native_runtime()
        source = (project.ROOT / "source/core/avionics/propulsion_worker.lua").read_text(encoding="utf-8")
        lua.execute("W=(function()\n" + source + "\nend)()")
        return lua

    def test_messages_name_the_cause(self):
        lua = self.worker()
        lua.execute('''
assert(W.supervisionText(10,nil)=="CORE SUPERVISION NEVER REPORTED; CHECK CORE")
assert(W.supervisionText(10,12)=="CORE SUPERVISION CLOCK WENT BACKWARDS; CHECK CORE")
assert(W.supervisionText(15,10)=="WAITING FOR CORE SUPERVISION")
assert(W.supervisionText(22.4,10)=="CORE SUPERVISION SILENT 12 S; SERVER LAG OR CORE STALL")
''')

    def test_leveling_pauses_drives(self):
        self.worker().execute("""
local run={phase='READY',forceLevel=true}
local flight={activeSystemsRun=function() return run end,restart={},controls={targets={speed=12}}}
local stops,updates=0,0
local io={thrust={stop=function(self,io,r) stops=stops+1;self.reason=r end,
 update=function(self,io,now,c) updates=updates+1;assert(c.targets.speed==12) end}}
W.step(io,flight,10,10)
W.step(io,flight,11,11)
assert(stops==1 and updates==0)
run.forceLevel=nil
W.step(io,flight,12,12)
assert(updates==1)
""")

    def test_step_stops_propulsion_with_that_text(self):
        lua = self.worker()
        lua.execute('''
local reason
local io={thrust={stop=function(self,io,r) reason=r end}}
W.step(io,{},22,10)
assert(reason=="CORE SUPERVISION SILENT 12 S; SERVER LAG OR CORE STALL",reason)
reason=nil;W.step(io,{},20,nil)
assert(reason=="CORE SUPERVISION NEVER REPORTED; CHECK CORE",reason)
''')


# ======================================================================
# From test_vent_balloon_hint: A vent without a balloon points at the boiler when the trim probe still sees one.
# ======================================================================
import re
import unittest

import project
from tests import test_builder as support


class VentBalloonHintTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        text = (project.ROOT / "source/core/avionics/flight.lua").read_text(encoding="utf-8")
        cls.function = re.search(r"function Flight:ventBalloonIssue\(.*?\nend\n", text, re.S).group(0)
        cls.text = text

    def run_case(self, body):
        lua, _ = support.native_runtime()
        lua.execute("Flight={}\n" + self.function + body)

    def test_probe_sees_balloon_points_at_boiler(self):
        self.run_case('''
local n={balloon={source="probe",hasBalloonValid=true,hasBalloon=true},providers={probe={controlRole="fine"}}}
local text=Flight:ventBalloonIssue(n,"BR","vent3")
assert(text=="BR VENT vent3 FAIL; CHECK BOILER",text)
''')

    def test_no_attached_balloon_comes_only_from_the_probe(self):
        self.run_case('''
local n={balloon={source="probe",hasBalloonValid=true,hasBalloon=false},providers={probe={controlRole="fine"},vent3={gasOutputValid=true,attached=false}}}
assert(Flight:ventBalloonIssue(n,"BR","vent3")=="BR PROBE FAIL: CHECK BALLOON INTEGRITY")
''')

    def test_unconfirmed_vent_faults_resolve_to_the_boiler(self):
        self.run_case('''
local noLift={balloon={source="probe",hasBalloonValid=false},providers={probe={controlRole="fine"},vent3={gasOutputValid=false}}}
assert(Flight:ventBalloonIssue(noLift,"BR","vent3")=="BR VENT vent3 LIFT FAIL; CHECK BOILER")
local ventSource={balloon={source="vent1",hasBalloonValid=true,hasBalloon=false},providers={vent1={controlRole="bulk",gasOutputValid=true}}}
local text=Flight:ventBalloonIssue(ventSource,"BR","vent1")
assert(text=="CHAMBER BR UNCONFIRMED; CHECK PROBE; CHECK BOILER",text)
assert(Flight:ventBalloonIssue({},"BR","vent3")=="CHAMBER BR UNCONFIRMED; CHECK PROBE; CHECK BOILER")
''')

    def test_both_vent_checks_use_the_hint(self):
        self.assertEqual(self.text.count("self:ventBalloonIssue(n,q,name)"), 1)
        self.assertEqual(self.text.count('q.." PROBE FAIL: CHECK BALLOON INTEGRITY"'), 2)
        self.assertIn("self:ventBalloonIssue(n,q,source)", self.text)


class ChamberProviderFaultTests(unittest.TestCase):
    """The chamber computers word vent and probe faults the same way as the core."""

    def test_hardware_wording(self):
        # Boiler and balloon-actuator wording belongs to the retained chamber lift adapter.
        for name in ("chamber-hardware.lua",):
            text = (project.ROOT / "source/library/packages/common" / name).read_text(encoding="utf-8")
            self.assertIn('" LIFT FAIL; CHECK BOILER"', text)
            self.assertIn('" FAIL: CHECK BALLOON INTEGRITY"', text)
            self.assertIn('"BULK VENTS GIVE NO BALLOON READING; CHECK BOILER"', text)
            self.assertNotIn("balloon attachment is not verified\",not probeActive", text)

    def test_parser_keeps_vent_faults_as_worded(self):
        text = (project.ROOT / "source/library/packages/common/chamber-lift.lua").read_text(encoding="utf-8")
        function = re.search(r"local function addProviderFaults\(.*?\nend\n", text, re.S).group(0)
        lua, _ = support.native_runtime()
        lua.execute("local function addFault(list,f) list[#list+1]=f end\n" + function.replace("local function addProviderFaults", "function addProviderFaults") + '''
local snap={faults={"VENT v1 LIFT FAIL; CHECK BOILER","PROVIDER_UNREADY:v2"},
  providers={v1={error="provider is inactive; provider reports no attached balloon"},v2={error="missing getGasOutput"}}}
local out={};addProviderFaults(out,snap,{})
assert(out[1]=="VENT v1 LIFT FAIL; CHECK BOILER",out[1])
assert(out[2]=="PROVIDER_UNREADY:v2 | missing getGasOutput",out[2])
out={};addProviderFaults(out,snap,{v1=true});assert(#out==1,"suppressed vent is skipped")
''')


class NavigatorAndKillCheckTests(unittest.TestCase):

    def test_kill_check_follows_the_probe_rule(self):
        text = (project.ROOT / "source/core/avionics/io.lua").read_text(encoding="utf-8")
        function = re.search(r"function IO:emergencyLiftStopStateVerified\(.*?\nend\n", text, re.S).group(0)
        self.assertNotIn("ATTACHED BALLOON STATUS NOT VERIFIED", function)
        self.assertNotIn("FINE PROBE ATTACHMENT NOT VERIFIED", function)
        lua, _ = support.native_runtime()
        lua.execute("IO={}\nlocal function finite(v) return type(v)=='number' and v==v and v~=math.huge and v~=-math.huge end\n"
                    "local function integer(v,a,b) return type(v)=='number' and v%1==0 and v>=a and v<=b end\n"
                    "local function text(v) return tostring(v) end\nlocal function steamCount() return 1 end\n" + function + '''
local function make(source,hasBalloon,probeAttached)
  local node={boot="b",emergencyStopMode="BULK_OFF_PROBE_ON",emergencyStopLatched=true,emergencyStopVerified=true,armed=false,
    balloon={source=source,hasBalloonValid=true,hasBalloon=hasBalloon,gasMixValid=true,liftValid=true,lift=1},
    providers={vent={present=true,targetValid=true,targetAmount=0,signalValid=true,signalStrength=0,controlRole="bulk"},
      probe={present=true,targetValid=true,targetAmount=5,minimumNonzeroTarget=5,signalValid=true,signalStrength=15,
        controlRole="fine",attachedValid=true,attached=probeAttached}}}
  return {nodes={FR=node},nodeFresh=function() return true end}
end
local ok,why=IO.emergencyLiftStopStateVerified(make("vent",false,true),"FR","b",0)
assert(why~="FR PROBE FAIL: CHECK BALLOON INTEGRITY" and not tostring(why):find("UNCONFIRMED",1,true),"a vent reading is not decisive: "..tostring(why))
ok,why=IO.emergencyLiftStopStateVerified(make("probe",false,true),"FR","b",0)
assert(why=="FR PROBE FAIL: CHECK BALLOON INTEGRITY",tostring(why))
ok,why=IO.emergencyLiftStopStateVerified(make("vent",true,false),"FR","b",0)
assert(why=="FR PROBE FAIL: CHECK BALLOON INTEGRITY",tostring(why))
local io=make("vent",true,true);io.nodes.FR.balloon.liftValid=false
ok,why=IO.emergencyLiftStopStateVerified(io,"FR","b",0)
assert(why=="CHAMBER FR UNCONFIRMED; CHECK PROBE",tostring(why))
''')


# ======================================================================
# From test_ap_request_labels: The bridge request line names AP's request while AP is engaged.
# ======================================================================
import re
import unittest

import project
from tests import test_builder as support








class NavigatorGraphicsTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.builder, cls.source, cls.packed = collected_checkout()

    def runtime(self):
        lua, _ = support.native_runtime()
        bundle = self.packed['library']['/packages/navigation/main.lua'].decode()
        lua.globals().UI = lua.execute(bundle, self.builder.bundling.MAGIC, '/avionics/ui.lua')
        lua.execute(NAV_PIXEL_HARNESS)
        return lua

    def test_all_pages_modes_and_editors_render_in_bounds(self):
        self.runtime().execute("""
for _,size in ipairs({{342,216},{456,288},{600,324}}) do
 for _,page in ipairs({'FLIGHT','NAV','SHIP','SETTINGS'}) do
  local ui,s,m=navFixture(size[1],size[2],page)
  for _,ship in ipairs({'LIFT','PROP','TRIM'}) do
   ui.shipView=ship;assert(ui:draw(s))
  end
  for _,mode in ipairs({'single','route'}) do
   ui.navSection='ADVANCED';ui.navMode=mode;assert(ui:draw(s))
  end
  ui:openEditor('x','X',704,{type='ap_edit',key='x'});assert(ui:draw(s))
  ui:openEditor('name','NAME','Harbour',{type='ap_edit',key='name'});assert(ui:draw(s))
 end
end
""")

    def test_current_and_next_waypoint_and_chevrons(self):
        self.runtime().execute("""
local ui,s=navFixture(342,216,'NAV')
s.autopilot.active=true;s.autopilot.state='CRUISE'
s.autopilot.route={kind='waypoints',index=1,entries={{name='ONE',x=1,z=2},{name='TWO',x=3,z=4}}}
assert(ui:draw(s));assert(hasText('ONE') and hasText('NEXT TWO'))
assert(hasText('AP - CRUISE') and not hasText('SYSTEMS ONLINE'))
assert(not hasText('ENGAGE AP') and not hasText('MAIN'))
s.autopilot.route.index=2;assert(ui:draw(s));assert(hasText('TWO') and not hasText('NEXT '))
""")

    def test_disassembled_brand_and_navigation_lock(self):
        self.runtime().execute("""
local ui,s,m=navFixture(342,216,'NAV')
s.assembly={state='DISASSEMBLED',assembled=false}
local palette={}
m.setPaletteColor=function(index,value) palette[index]=value end
assert(ui:draw(s))
assert(ui.page=='FLIGHT' and hasText('WHIRLPOOL AERONAUTICAL WORKS'))
assert(hasText('VESSEL DISASSEMBLED') and not hasText('ENGAGE AP'))
assert(palette[1024]==0x622A87,'owner accent is applied to the monitor')
assert(ui:touch(120,207,s)==nil,'Navigation footer is disabled')
assert(ui:activate({localAction='page',page='NAV'},s)==nil)
local page=ui:touch(210,207,s)
assert(page and page.page=='SHIP','Ship remains accessible')
""")

    def test_disassembled_vessel_keeps_lift_maintenance(self):
        self.runtime().execute("""
local ui,s=navFixture(342,216,'SETTINGS')
s.assembly={state='DISASSEMBLED',assembled=false}
s.maintenance={disassembled=true,locked=false}
ui.settingsView='MAINTENANCE'
local BUTTONS={}
local button=UI.Pixel.button
UI.Pixel.button=function(self,x,y,w,h,label,action,enabled,...)
 BUTTONS[label]=enabled~=false
 return button(self,x,y,w,h,label,action,enabled,...)
end
assert(ui:draw(s))
-- Probe reset, hardware recheck and every lift restart scope stay enabled.
for _,label in ipairs({'PROBE RESET','HARDWARE RECHECK','ALL','FL','FR','BL','BR'}) do
 assert(BUTTONS[label]==true,label..' enabled while disassembled')
end
local function region(kind,field,value)
 for _,r in ipairs(ui.regions) do
  if r.action.type==kind and (field==nil or r.action[field]==value) then return r end
 end
end
local sent=ui:touch(region('maintenance_probe_cycle').x+5,region('maintenance_probe_cycle').y+5,s)
assert(sent and sent.type=='maintenance_probe_cycle','probe reset is sent')
sent=ui:touch(region('maintenance_review','scope','FL').x+5,region('maintenance_review','scope','FL').y+5,s)
assert(sent and sent.type=='maintenance_review' and sent.scope=='FL','restart review is sent')
-- The restart confirmation goes straight to confirm: the altitude lock is lifted.
s.maintenance.review={token='7:1',scope='FL'}
assert(ui:draw(s));assert(hasText('CONFIRM LIFT RESTART'))
local confirm;for _,r in ipairs(ui.regions) do if r.action.type=='maintenance_confirm' then confirm=r end end
assert(confirm and not region('maintenance_override'),'confirm without override')
-- Actions that create lift or thrust stay locked.
s.maintenance.review=nil;assert(ui:draw(s))
UI.Pixel.button=button
""")

    def test_disassembled_vessel_keeps_the_settings_keyboard(self):
        self.runtime().execute("""
local ui,s=navFixture(342,216,'SETTINGS')
s.assembly={state='DISASSEMBLED',assembled=false}
local entry={key='target_speed',label='Target speed',value=5,min=0,max=10}
ui:activate({localAction='setting_edit',entry=entry},s)
assert(ui:draw(s));assert(ui.editor and hasText('SAVE'),'settings keyboard stays open while disassembled')
-- Touch keys and the physical keyboard both type into it; a redraw keeps it.
ui:activate({localAction='key',key='CLEAR'},s);ui:activate({localAction='key',key='7'},s)
assert(ui:draw(s));ui:input('char','.');ui:input('char','5')
assert(ui:draw(s));assert(ui.editor and ui.editor.buffer=='7.5',tostring(ui.editor and ui.editor.buffer))
local saved=ui:activate({localAction='key',key='SAVE'},s)
assert(saved and saved.type=='setting_update' and saved.key=='target_speed' and saved.value==7.5,'setting saved')
-- A local display setting stays open too.
ui:activate({localAction='setting_edit',entry={key='brightness',label='Brightness',value=1,min=0,max=2,localSetting=true}},s)
assert(ui:draw(s));assert(ui.editor,'display setting editor stays open')
ui.editor=nil
-- A navigation editor closes with the locked NAV page.
ui:openEditor('name','NAME','HOME',{type='destination_edit',index=1,key='name'})
assert(ui:draw(s));assert(ui.editor==nil,'navigation editor closes while disassembled')
""")

    def test_disassembled_ship_shows_saved_gas_and_probe_only(self):
        self.runtime().execute("""
local ui,s=navFixture(342,216,'SHIP')
s.assembly={state='DISASSEMBLED',retainedGasM3={FL=43210,FR=0}}
s.nodes={FL={online=true,providers={steam={targetValid=true,targetAmount=44000}}}}
ui.shipView='TRIM';assert(ui:draw(s))
assert(ui.shipView=='LIFT' and hasText('LIFT CHAMBERS'))
assert(hasText('GAS 43210') and hasText('GAS 0') and hasText('TGT 44000'))
assert(hasText('PROBE') and hasText('SAVED GAS M3'))
assert(not hasText('ONLINE') and not hasText('OFFLINE') and not hasText('MAIN ENGINES'))
for _,region in ipairs(ui.regions) do
 assert(not (region.action.localAction=='ship' and region.action.view~='LIFT'))
end
ui:activate({localAction='ship',view='PROP'},s);assert(ui.shipView=='LIFT')
s.displayStale=true;assert(ui:draw(s))
assert(not hasText('GAS 43210') and not hasText('TGT 44000'))
s.displayStale=false;s.assembly={state='ASSEMBLED',assembled=true}
ui.shipView='PROP';assert(ui:draw(s));assert(hasText('MAIN ENGINES'))
""")

    def test_ap_flight_data_pages(self):
        lua=self.runtime()
        lua.execute("""
local ui,s=navFixture(342,216,'NAV')
s.autopilot.active=true;s.autopilot.state='CRUISE';s.autopilot.route={kind='waypoints',index=1,entries=s.autopilot.playlist}
s.autopilot.distance=1200;s.autopilot.requestedSpeed=3.5;s.autopilot.requestedHeading=91
s.vessel.position={x=-409.8,y=210,z=1291.4};s.autopilot.playlist[1].z=-1288
local function region(kind,page)
 for _,r in ipairs(ui.regions) do if r.action.localAction==kind and r.action.page==page then return r end end
end
-- Page 1: distance and position, with the destination's X and Z as targets; only > is live.
assert(ui:draw(s))
assert(hasText('DIST B') and hasText('1200.0') and hasText('POSITION X, Z') and hasText('-409.8, 1291.4'))
assert(hasText('1.0, -1288.0') and not hasText('TARGET 1.0, -1288.0'),'destination X, Z without the TARGET word')
-- ETA under DIST: distance over the destination's cruise speed (1200 / 3 = 400 s), as on the ROUTE page.
assert(hasText('ETA 6:40'))
assert(hasText('0%') and not hasText('ROUTE PROGRESS') and not hasText('ROUTE DEVIATION') and not hasText('CROSS-TRACK'))
s.autopilot.distance=nil;assert(ui:draw(s));assert(hasText('ETA --'));s.autopilot.distance=1200;assert(ui:draw(s))
assert(not hasText('POS X') and not hasText('POS Z'),'one position field')
assert(not hasText('SPD B/S') and not hasText('HDG DEG') and not hasText('ALT Y'))
assert(region('ap_data_page',1).enabled==false and region('ap_data_page',2).enabled==true)
-- > turns to page 2: speed, heading and altitude with core's targets; only < is live.
local r=region('ap_data_page',2);assert(ui:touch(r.x+5,r.y+5,s)==nil);assert(ui:draw(s))
assert(hasText('SPD B/S') and hasText('TARGET 3.5') and hasText('HDG DEG') and hasText('TARGET 91.0') and hasText('ALT Y') and hasText('TARGET 210.0'))
assert(not hasText('DIST B') and not hasText('POSITION'))
assert(region('ap_data_page',1).enabled==true and region('ap_data_page',2).enabled==false)
-- No position while the vessel snapshot is stale; the page stays until AP ends.
r=region('ap_data_page',1);ui:touch(r.x+5,r.y+5,s);s.displayStale=true;assert(ui:draw(s))
assert(hasText('--, --') and not hasText('-409.8'))
s.displayStale=false;ui:touch(region('ap_data_page',2).x+5,region('ap_data_page',2).y+5,s)
s.autopilot.active=false;assert(ui:draw(s));s.autopilot.active=true;assert(ui:draw(s))
assert(hasText('DIST B'),'a new AP session starts on page 1')
""")

    def test_ap_route_progress_line(self):
        lua=self.runtime()
        lua.execute("""
local ui,s=navFixture(342,216,'NAV')
local entries={{name='A',x=0,z=0,cruiseSpeed=2},{name='B',x=100,z=0,cruiseSpeed=2},{name='C',x=200,z=0,cruiseSpeed=2}}
s.autopilot.active=true;s.autopilot.state='CRUISE';s.autopilot.route={kind='waypoints',index=1,entries=entries}
local function colour(x,y) return ui.previous[y+1]:byte(x+1) end
local PURPLE,WHITE,GRAY=10,0,7
-- AP engages 100 B before A: the route is 300 B long and progress starts at 0.
s.autopilot.distance=100;assert(ui:draw(s))
assert(hasText('0%') and not hasText('ROUTE PROGRESS'),'a white percentage left of the track, no label')
assert(colour(34,178)==PURPLE and colour(120,178)==GRAY,'chevron tip at the start of the scale, track ahead gray')
-- One scale from x 34 (start) to x 202 (destination centre): A at 1/3 is x 90, B at 2/3 is x 146.
assert(colour(90,178)==WHITE and colour(90,176)==WHITE and colour(88,177)==WHITE,'waypoint A is a small filled circle')
assert(colour(146,178)==WHITE and colour(146,175)~=WHITE,'waypoint B is a 5x5 circle, not a tick')
assert(colour(202,178)==WHITE and colour(202,174)==WHITE and colour(198,178)==WHITE,'filled destination circle')
-- Halfway to B: 150 B of 300 remain.
s.autopilot.route.index=2;s.autopilot.distance=50;assert(ui:draw(s))
assert(hasText('50%'))
assert(colour(118,178)==PURPLE and colour(60,178)==PURPLE and colour(160,178)==GRAY,'chevron tip at x 118, track behind it purple')
assert(colour(90,176)==PURPLE and colour(146,176)==WHITE,'A passed, B ahead')
-- Arrived at C: the chevron reaches the circle and the circle turns purple.
s.autopilot.route.index=3;s.autopilot.distance=0;assert(ui:draw(s))
assert(hasText('100%') and colour(196,178)==PURPLE and colour(202,178)==PURPLE and colour(194,174)~=PURPLE,'on arrival the purple circle replaces the chevron')
-- A new AP session measures its own route length again; seen first between A and B, the route
-- counts from A (200 B of legs), so 20 B before B with 100 B after it is 40%.
s.autopilot.active=false;assert(ui:draw(s));s.autopilot.active=true
s.autopilot.route.index=2;s.autopilot.distance=20;assert(ui:draw(s))
assert(hasText('40%'))
-- No distance from core: no chevron and no percentage.
s.autopilot.distance=nil;assert(ui:draw(s))
assert(not hasText('0%') and colour(60,178)==GRAY and colour(110,178)==GRAY,'no purple track or chevron')
""")

    def test_cruise_altitude_settings_and_abort(self):
        nav=(project.ROOT/'source/core/avionics/navigation_settings.lua').read_text(encoding='utf-8')
        lua=self.runtime()
        lua.execute('NAVSET=(function() '+nav+' end)()')
        lua.execute("""
local ui,s=navFixture(342,216,'SETTINGS')
s.settings=s.settings or {};s.settings.entries={}
for _,f in ipairs(NAVSET.fields) do
 s.settings.entries[#s.settings.entries+1]={key='nav_'..f.group..'_'..f.key,label=f.label,value=f.default,
  min=f.min,max=f.max,step=f.step,group=f.group=='anchor' and 'NAV ANCHOR' or 'NAV AUTOPILOT'}
end
local SELECTED={}
local button=UI.Pixel.button
UI.Pixel.button=function(self,x,y,w,h,label,action,enabled,selected,danger,...)
 SELECTED[label]={selected=selected==true,danger=danger==true,enabled=enabled~=false}
 return button(self,x,y,w,h,label,action,enabled,selected,danger,...)
end
local function region(field,value,extra,extraValue)
 for _,r in ipairs(ui.regions) do
  local a=r.action
  if (a[field]==value) and (extra==nil or a[extra]==extraValue) then return r end
 end
end
local function tap(r) return ui:touch(r.x+5,r.y+5,s) end
-- General page: CRUISE ALTITUDE with ON / OFF, its Y and cruise acceleration.
ui.settingsView='NAV AUTOPILOT';SELECTED={};assert(ui:draw(s))
assert(hasText('Cruise altitude') and hasText('CRUISE Y 250.0') and hasText('Cruise acceleration b/s^2 0.500'))
assert(not SELECTED.ON and not SELECTED.OFF,'cruise altitude is a checkbox')
-- On by default: a white X in the box at the row's right end, and a tap sends 0.
local function white(x,y) return ui.previous[y+1]:byte(x+1)==0 end
local switch
for _,e in ipairs(s.settings.entries) do if e.key=='nav_autopilot_cruise_altitude_enabled' then switch=e end end
assert(white(324,55) and white(331,55) and white(328,59),'checked by default')
local off=tap(region('key','nav_autopilot_cruise_altitude_enabled','value',0))
assert(off.type=='setting_update' and off.value==0)
switch.value=0
assert(ui:draw(s));assert(not white(328,59),'unchecked when off')
local on=tap(region('key','nav_autopilot_cruise_altitude_enabled','value',1))
assert(on.type=='setting_update' and on.value==1)
switch.value=1;assert(ui:draw(s))
local up=tap(region('key','nav_autopilot_cruise_altitude','value',255));assert(up and up.type=='setting_update','+ raises the cruise Y by its 5-block step')
assert(not hasText('Alignment settling'),'the advanced settings are on their own pages')
-- ADVANCED ROUTE SETTINGS: six groups; ALIGNMENT carries the depart margin.
tap(region('view','NAV AUTOPILOT ADVANCED'));assert(ui:draw(s))
for _,g in ipairs({'ALIGNMENT','STEERING','TURNS','SPEED / TRACKING','APPROACH / ARRIVAL','RECOVERY / DRIFT'}) do assert(hasText(g)) end
tap(region('view','ALIGNMENT'));assert(ui:draw(s))
assert(hasText('Depart within blocks of cruise 25.000') and hasText('Alignment tolerance'))
-- Every autopilot setting but the three on the general page sits in exactly one group.
local seen={}
for _,g in ipairs({'ALIGNMENT','STEERING','TURNS','SPEED / TRACKING','APPROACH / ARRIVAL','RECOVERY / DRIFT'}) do
 ui.settingsView=g
 for page=0,3 do ui.settingsOffset=page*6;assert(ui:draw(s))
  for _,r in ipairs(ui.regions) do if r.action.localAction=='setting_edit' then
   local key=r.action.entry.key;assert(not seen[key] or seen[key]==g,key);seen[key]=g end end
 end
end
local count=0
for _,f in ipairs(NAVSET.fields) do if f.group=='autopilot' then
 local key='nav_autopilot_'..f.key
 if ({cruise_altitude_enabled=true,cruise_altitude=true,speed_ramp=true})[f.key] then assert(not seen[key],key)
 else assert(seen[key],key..' is in no group');count=count+1 end
end end
assert(count==28)
-- BACK climbs the hierarchy.
ui.settingsView='APPROACH / ARRIVAL';assert(ui:draw(s));tap(region('view','NAV AUTOPILOT ADVANCED'))
assert(ui.settingsView=='NAV AUTOPILOT ADVANCED');assert(ui:draw(s));tap(region('view','NAV AUTOPILOT'))
assert(ui.settingsView=='NAV AUTOPILOT')

-- AP page: the altitude status, and ABORT while a change can be stopped.
s.page='NAV';s.autopilot.active=true;s.autopilot.state='DECEL'
s.autopilot.route={kind='single',index=1,entries={{name='LOW HARBOUR',x=1200,z=-3400,altitude=120,cruiseSpeed=10}}}
s.autopilot.altitudeChange={phase='APPROACH',target=120,direction='DESCENT',abortable=true}
SELECTED={};assert(ui:draw(s))
assert(hasText('DESCENDING TO Y 120.0') and SELECTED['ABORT DESCENT'].danger)
local abort=region('type','ap_altitude_abort');assert(abort and abort.enabled)
assert(tap(abort).type=='ap_altitude_abort')
s.emergencyLift={latched=true};s.fleetBoot={ready=false};assert(ui:draw(s))
assert(region('type','ap_altitude_abort').enabled,'always available');s.emergencyLift=nil;s.fleetBoot=nil
s.autopilot.altitudeChange={phase='APPROACH',target=270,direction='CLIMB',abortable=true}
SELECTED={};assert(ui:draw(s));assert(hasText('CLIMBING TO Y 270.0') and SELECTED['ABORT CLIMB'])
s.autopilot.altitudeChange={phase='ABORTED',target=250,direction='DESCENT',abortable=false}
assert(ui:draw(s));assert(hasText('DESCENT ABORTED:') and hasText('CRUISE Y 250.0') and not region('type','ap_altitude_abort'))
s.autopilot.altitudeChange={phase='CLIMB_TO_CRUISE',target=250,direction='CLIMB',abortable=false}
assert(ui:draw(s));assert(hasText('CLIMBING TO CRUISE Y') and not region('type','ap_altitude_abort'))
-- Anchored after final arrival (AP off): the AP page stays with ABORT, without CANCEL AP.
s.autopilot.active=false;s.autopilot.state='ARRIVAL'
s.autopilot.altitudeChange={phase='ANCHORED',target=120,direction='DESCENT',abortable=true}
assert(ui:draw(s));assert(hasText('LOW HARBOUR') and region('type','ap_altitude_abort') and not region('type','ap_disengage'))
-- Once she is at the destination Y, the usual destination page returns.
s.autopilot.altitudeChange=nil;assert(ui:draw(s));assert(hasText('ENGAGE AP') and not region('type','ap_altitude_abort'))
""")

    def test_toggle_setting_rows_are_checkboxes(self):
        self.runtime().execute("""
local ui,s=navFixture(342,216,'SETTINGS')
s.settings={entries={
 {key='heading_selection_rate',label='Heading start deg/s',value=40,min=.1,max=900,step=1,group='SEL HEADING'},
 {key='heading_hold_rounding',label='Round held scroll to whole deg',value=1,min=0,max=1,step=1,group='SEL HEADING',toggle=true}}}
local function row()
 for _,r in ipairs(ui.regions) do if r.action.key=='heading_hold_rounding' then return r end end
end
local function px(x,y) return ui.previous[y+1]:byte(x+1) end
ui.settingsView='SEL HEADING';assert(ui:draw(s))
assert(hasText('Round held scroll to whole deg') and not hasText('Round held scroll to whole deg 1.000'))
local r=row()
-- One touch area over the label and the box at the right edge; a white X while on.
assert(r.x==5 and r.w>=300 and r.enabled)
assert(px(321,r.y)==0 and px(335,r.y+14)==0,'box outline at the right edge')
assert(px(324,r.y+3)==0 and px(331,r.y+3)==0 and px(328,r.y+7)==0,'white X')
local sent=ui:touch(60,r.y+5,s)
assert(sent.type=='setting_update' and sent.key=='heading_hold_rounding' and sent.value==0,'tapping the label turns it off')
s.settings.entries[2].value=0;assert(ui:draw(s))
r=row();assert(px(328,r.y+7)~=0,'empty box while off')
sent=ui:touch(328,r.y+5,s);assert(sent.value==1,'tapping the box turns it on')
-- The shared Pixel checkbox: gray and unclickable while disabled.
local frame=UI.Pixel.new()
frame:checkbox(10,20,100,'Test',true,{type='setting_update',key='x',value=0},false)
assert(frame.regions[1].x==10 and frame.regions[1].w==100 and frame.regions[1].h==15 and not frame.regions[1].enabled)
""")

    def test_ap_handover_strip(self):
        self.runtime().execute("""
local ui,s=navFixture(342,216,'FLIGHT')
s.autopilot.active=true;s.autopilot.state='HANDOVER';s.autopilot.displayState='HANDOVER'
s.autopilot.handover={reason='AP CANCELLED FROM NAVIGATOR',complete=false,
 altitude={done=false,value=.42},speed={done=false,value=12.4},heading={done=false,value=1.8}}
local function region(kind)
 for _,r in ipairs(ui.regions) do if r.action.type==kind or r.action.localAction==kind then return r end end
end
assert(ui:draw(s))
assert(hasText('AP - HANDOVER') and hasText('AP HANDOVER') and hasText('SETTLING'))
assert(hasText('VS +0.42') and hasText('12.4 B/S') and hasText('YAW 1.8'))
local x=region('ap_handover_skip');assert(x and x.enabled and x.x==318 and x.y==149)
for _,r in ipairs(ui.regions) do
 assert(r==x or r.y+r.h<=146 or r.y>=196,'no page touch under the strip')
end
assert(ui:touch(x.x+8,x.y+8,s).type=='ap_handover_skip')
-- Locked values replace the live ones as each condition is met.
s.autopilot.handover.altitude={done=true,value=.04,locked=271.3}
s.autopilot.handover.heading={done=true,value=.1,locked=209}
assert(ui:draw(s));assert(hasText('Y 271.3') and hasText('SEL 209.0') and hasText('SETTLING'))
-- COMPLETE after the handover; the X still answers (it closes the strip).
s.autopilot.active=false;s.autopilot.handover.complete=true;s.autopilot.handover.speed={done=true,value=0}
assert(ui:draw(s));assert(hasText('COMPLETE') and region('ap_handover_skip').enabled)
-- Always available: an armed lift kill, a fleet not ready or another page do not block it.
s.emergencyLift={latched=true};s.fleetBoot={ready=false};s.page='SETTINGS'
assert(ui:draw(s));assert(region('ap_handover_skip').enabled)
-- No handover: no strip.
s.autopilot.handover=nil;assert(ui:draw(s));assert(not hasText('AP HANDOVER') and not region('ap_handover_skip'))
""")

    def test_refused_request_leaves_the_status_line_after_its_notice(self):
        self.runtime().execute("""
local ui,s=navFixture(342,216,'FLIGHT')
s.bridgeRequest={status='REJECTED',reason='AUTOPILOT ALREADY ACTIVE',seq=4,answeredAt=os.clock()}
assert(ui:draw(s));assert(hasText('AUTOPILOT ALREADY ACTIVE'))
-- REJECTED_NOTICE_SECONDS after core's answer the status line returns to the ship's state.
s.bridgeRequest.answeredAt=os.clock()-UI.REJECTED_NOTICE_SECONDS-1
assert(ui:draw(s));assert(not hasText('AUTOPILOT ALREADY ACTIVE') and hasText('SYSTEMS NORMAL'))
""")

    def test_status_line_is_blank_while_systems_are_stopped(self):
        self.runtime().execute("""
local ui,s=navFixture(342,216,'FLIGHT')
assert(ui:draw(s));assert(hasText('SYSTEMS NORMAL'))
s.systemsStartup={active=false,available=true,phase='STOPPED'}
assert(ui:draw(s));assert(not hasText('SYSTEMS NORMAL') and hasText('SYSTEMS OFF'))
-- A fault still shows while systems are stopped.
s.faults={'CHAMBER FL OFFLINE'}
assert(ui:draw(s));assert(hasText('CHAMBER FL OFFLINE'))
""")

    def test_disabled_start_explains_power_and_links_to_propulsion(self):
        self.runtime().execute("""
local ui,s=navFixture(342,216,'FLIGHT')
s.systemsStartup={active=false,available=true,phase='STOPPED'}
s.propulsionPower={state='OFF'}
ui.systemsMenu=true
assert(ui:draw(s))
assert(ui:touch(210,32,s)==nil and not ui.reviewKind)
assert(ui:draw(s) and hasText('NO PROPULSION POWER'))
local link=ui:touch(260,50,s)
assert(link.type=='page' and link.page=='SETTINGS' and ui.settingsView=='PROPULSION')
assert(not ui.systemsMenu and not ui.blockedHint)
""")

    def test_level_vessel_progress_hide_reopen_and_cancel(self):
        self.runtime().execute("""
local ui,s=navFixture(342,216,'SHIP')
ui.shipView='TRIM'
s.trimControl={forceLevel=false}
assert(ui:draw(s) and hasText('LEVEL VESSEL'))
assert(ui:touch(205,183,s)==nil and ui.reviewKind=='level')
assert(ui:draw(s))
assert(ui:touch(211,171,s).type=='level_reset')
assert(ui:draw(s) and not ui.reviewKind)
local t={forceLevel=true,balanceTarget=35700,levelSpreadBlocks=92.4}
s.trimControl=t
s.vessel.pitch=27.4;s.vessel.roll=30.3
assert(ui:draw(s) and hasText('LEVELING VESSEL') and hasText('EQUALIZING CHAMBERS'))
assert(hasText('PITCH +27.4  ROLL +30.3') and hasText('PROPULSION PAUSED DURING PROCEDURE'))
assert(hasText('CANCEL') and not hasText('CANCEL LEVELING'))
assert(ui:touch(80,175,s)==nil and not ui.reviewKind)
assert(ui:draw(s) and hasText('VIEW LEVELING'))
ui:touch(200,181,s)
t.balanceTarget=nil;t.levelBraking=true;t.recoveryY=200
assert(ui:draw(s) and hasText('BRAKING TILT') and hasText('RECOVERING TO Y 200.0'))
t.recoveryY=nil;t.levelSpreadBlocks=3;t.levelBraking=false
assert(ui:draw(s) and hasText('ACTIVELY LEVELING'))
t.levelSpreadBlocks=0.8;t.stableSeconds=1.3
assert(ui:draw(s) and hasText('STEADY  1.3 / 2.0 S'))
ui:touch(70,174,s)
s.page='FLIGHT'
assert(ui:draw(s) and hasText('LEVELING IN PROGRESS'))
ui:touch(15,184,s)
assert(ui:draw(s) and hasText('LEVELING VESSEL'))
s.displayStale=true
assert(ui:draw(s) and hasText('CORE STALE') and not ui:touch(250,176,s))
s.displayStale=false
assert(ui:draw(s) and ui:touch(250,176,s).type=='level_cancel')
t.forceLevel=false
assert(ui:draw(s) and not ui.reviewKind and not hasText('LEVELING VESSEL'))
""")

    def test_preflight_confirm_cancel_and_power_recheck(self):
        self.runtime().execute("""
local ui,s=navFixture(342,216,'FLIGHT')
s.systemsStartup={active=false,available=true,phase='STOPPED'}
s.propulsionPower={state='ON'}
s.targets.altitude=235
ui.systemsMenu=true
assert(ui:draw(s))
assert(ui:touch(210,32,s)==nil and ui.reviewKind=='preflight')
assert(ui:draw(s) and hasText('PRELAUNCH VERIFICATION'))
assert(hasText('PLANNED CLIMB         +25.0 B'))
assert(ui:touch(70,170,s)==nil and not ui.reviewKind)
ui.systemsMenu=true
assert(ui:draw(s))
ui:touch(210,32,s)
assert(ui:draw(s))
s.propulsionPower.state='OFF'
assert(ui:touch(220,170,s)==nil,'verify power even between frames')
assert(ui:draw(s))
assert(ui:touch(220,170,s)==nil)
assert(ui:draw(s) and hasText('NO PROPULSION POWER'))
s.propulsionPower.state='ON'
assert(ui:draw(s))
local a=ui:touch(220,170,s)
assert(a.type=='start_systems' and a.altitude==nil and not ui.reviewKind)
""")

    def test_stalled_launch_warning_tracks_progress_and_clears(self):
        self.runtime().execute("""
local ui,s=navFixture(342,216,'FLIGHT')
s.systemsStartup={active=true,phase='MAIN_LIFT',displayPhase='STATIC INFLATION'}
s.nodes={}
for _,id in ipairs({'FL','FR','BL','BR'}) do
 s.nodes[id]={online=true,balloon={hasBalloonValid=true,hasBalloon=true,gasMixValid=true,gasMixAmount=100}}
end
assert(ui:draw(s))
ui.launchWatch.at=os.clock()-16
s.nodes.FL.balloon.gasMixAmount=125
assert(ui:draw(s) and not ui.launchWatch.stalled)
ui.launchWatch.at=os.clock()-16
assert(ui:draw(s) and ui.launchWatch.stalled)
s.systemsStartup={active=true,phase='LAUNCH',displayPhase='CAPTURING PITCH ZERO',launchTarget=215}
s.trimControl={pitchHeightError=2}
assert(ui:draw(s))
ui.launchWatch.at=os.clock()-16
s.vessel.altitude=210.01
assert(ui:draw(s) and hasText('LAUNCH STALLED: CHECK'))
assert(ui:touch(12,185,s)==nil and ui.reviewKind=='stall')
assert(ui:draw(s) and hasText('BACK'))
s.vessel.altitude=210.5
assert(ui:draw(s) and not ui.reviewKind and not ui.launchWatch.stalled)
ui.launchWatch.at=os.clock()-16
s.trimControl.pitchHeightError=1
assert(ui:draw(s) and not ui.launchWatch.stalled)
ui.launchWatch.at=os.clock()-16
s.systemsStartup.phase='READY'
assert(ui:draw(s) and not ui.launchWatch)
""")

    def test_launch_shows_its_phase_until_core_reports_ready(self):
        self.runtime().execute("""
local ui,s=navFixture(342,216,'FLIGHT')
local function shows(system,line,header)
 s.systemsStartup=system
 assert(ui:draw(s))
 assert(hasText(line),line)
 assert(hasText(header),header)
end
shows({active=true,phase='PROBING',displayPhase='PROBING'},'LAUNCH PHASE: PROBING','SYS LAUNCHING')
shows({active=true,phase='VENT_IGNITION',displayPhase='OPENING STEAM VENTS'},'LAUNCH PHASE: OPENING STEAM VENTS','SYS LAUNCHING')
shows({active=true,phase='MAIN_LIFT',displayPhase='STATIC INFLATION'},'LAUNCH PHASE: STATIC INFLATION','SYS LAUNCHING')
shows({active=true,phase='LAUNCH',displayPhase='CAPTURING PITCH ZERO'},'LAUNCH PHASE: CAPTURING PITCH ZERO','SYS LAUNCHING')
-- Core reports displayPhase READY during MAIN_LIFT once the pilot changes the selected altitude.
shows({active=true,phase='MAIN_LIFT',displayPhase='READY'},'LAUNCH PHASE: ACQUIRING SEL ALT','SYS LAUNCHING')
assert(not hasText('SYSTEMS NORMAL') and not hasText('SYSTEMS ONLINE'))
shows({active=true,phase='RESTARTING'},'SYSTEMS RESTARTING','SYS RESTARTING')
shows({active=true,phase='SUSPENDED',displayPhase='READY'},'ALT FAIL: CHECK CTL','LIFT RECOVERY')
assert(not hasText('LAUNCH PHASE') and not hasText('SYS LAUNCHING'))
shows({active=true,phase='READY',displayPhase='READY'},'SYSTEMS NORMAL','SYSTEMS ONLINE')
assert(not hasText('LAUNCH PHASE'))
-- The ISSUES list shows the launch phase only in place of an empty list.
s.systemsStartup={active=true,phase='MAIN_LIFT',displayPhase='STATIC INFLATION'}
ui.page='SETTINGS';ui.settingsView='ISSUES';assert(ui:draw(s))
assert(hasText('LAUNCH PHASE: STATIC INFLATION'))
-- A fault replaces it on the status line and the list holds only the fault.
s.faults={'CHAMBER FL OFFLINE'};assert(ui:draw(s))
assert(hasText('CHAMBER FL OFFLINE') and not hasText('LAUNCH PHASE'))
""")

    def test_route_page_holds_forced_stops(self):
        self.runtime().execute("""
local ui,s=navFixture(342,216,'NAV')
local entries={}
for i=1,6 do entries[i]={name='WP'..i,x=i*1000,z=0,altitude=210,cruiseSpeed=10} end
entries[3].forcedStop=true;entries[3].forcedReason='ARC NEEDS 1055 BLOCKS, LEG 600'
s.autopilot.active=true;s.autopilot.state='CRUISE';s.autopilot.distance=500;s.autopilot.cruiseSpeed=10
s.autopilot.route={kind='waypoints',index=2,entries=entries}
ui.apView='ROUTE';ui.routeOffset=0;assert(ui:draw(s))
local function region(kind,field,value)
 for _,r in ipairs(ui.regions) do
  local a=r.action
  if (a.type==kind or a.localAction==kind) and (field==nil or a[field]==value) then return r end
 end
end
-- WP3's AT WP shows pivot (white bar and triangle) on an enabled button: she stops,
-- turns and continues on her own. WP4's still toggles fly through.
local function px(x,y) return ui.previous[y+1]:byte(x+1) end
local x,y=258+23,58+2*21+6
assert(px(x,y)==0 and px(x,y+6)==0 and px(x+1,y+3)~=0,'pivot bar')
assert(px(x+2,y+1)==0 and px(x+2,y+5)==0 and px(x+4,y+3)==0 and px(x+4,y+2)~=0,'pivot triangle')
local forced=region('ap_waypoint_stop','index',3);assert(forced and forced.enabled and forced.action.stop==true)
assert(region('ap_waypoint_stop','index',4).enabled)
-- Touching it chooses stop and wait and shows why she stops here in place of the page title.
local chosen=ui:touch(forced.x+5,forced.y+5,s)
assert(chosen and chosen.type=='ap_waypoint_stop' and chosen.index==3 and chosen.stop==true)
assert(ui:draw(s))
assert(hasText('WP3 STOPS: ARC NEEDS 1055 BLOCKS, LEG 600') and not hasText('ROUTE  WAYPOINT 2/6'))
-- Chosen: pause bars (gray on the white fill); touching it again goes back to the pivot.
entries[3].stop=true;assert(ui:draw(s))
assert(px(x,y)==7 and px(x+1,y+6)==7 and px(x+3,y)==7 and px(x+4,y+6)==7 and px(x+2,y+3)~=7,'pause bars')
forced=region('ap_waypoint_stop','index',3);assert(forced.action.stop==false)
-- Final approach to the current waypoint (WP2) locks its choice: disabled, mark kept,
-- and a touch names the reason in place of the page title.
entries[2].stop=true;entries[2].choiceLocked=true;entries[2].lockReason='FINAL APPROACH TO WP2'
ui.unavailableNotice=nil;assert(ui:draw(s))
local locked=region('ap_waypoint_stop','index',2);assert(locked and not locked.enabled)
local ly=58+21+6
assert(px(x,ly)==7 and px(x+3,ly)==7,'pause kept')
assert(ui:touch(locked.x+5,locked.y+5,s)==nil);assert(ui:draw(s))
assert(hasText('FINAL APPROACH TO WP2') and not hasText('ROUTE  WAYPOINT 2/6'))
assert(region('ap_waypoint_stop','index',3).enabled,'later waypoints stay open')
-- The notice ends after UNAVAILABLE_NOTICE_SECONDS.
ui.unavailableNotice.at=os.clock()-UI.UNAVAILABLE_NOTICE_SECONDS-1;assert(ui:draw(s))
assert(hasText('ROUTE  WAYPOINT 2/6') and not hasText('WP3 STOPS') and ui.unavailableNotice==nil)
""")

    def test_en_route_waypoint_page(self):
        self.runtime().execute("""
local ui,s=navFixture(342,216,'NAV')
local entries={}
for i=1,7 do entries[i]={name='WP'..i,x=i*1000,z=0,altitude=210,cruiseSpeed=10} end
entries[3].stop=true
s.autopilot.active=true;s.autopilot.state='CRUISE';s.autopilot.distance=500;s.autopilot.cruiseSpeed=10
s.autopilot.route={kind='waypoints',index=2,entries=entries}
-- Record each button's selected and enabled flags by label.
local BUTTONS={}
local button=UI.Pixel.button
UI.Pixel.button=function(self,x,y,w,h,label,action,enabled,selected,...)
 BUTTONS[#BUTTONS+1]={label=label,y=y,selected=selected==true,enabled=enabled~=false}
 return button(self,x,y,w,h,label,action,enabled,selected,...)
end
local function draw() BUTTONS={};assert(ui:draw(s)) end
local function find(label,y) for _,b in ipairs(BUTTONS) do if b.label==label and (y==nil or b.y==y) then return b end end end
local function region(kind,field,value)
 for _,r in ipairs(ui.regions) do
  local a=r.action
  if (a.type==kind or a.localAction==kind) and (field==nil or a[field]==value) then return r end
 end
end
local function tap(r) return ui:touch(r.x+5,r.y+5,s) end
-- WAYPOINT n/m opens the ROUTE page; the right-hand area of the AP page stays free.
draw();assert(hasText('WAYPOINT 2/7') and not hasText('AT WAYPOINTS'))
assert(tap(region('ap_view','view','ROUTE'))==nil and ui.apView=='ROUTE')
draw();assert(hasText('ROUTE  WAYPOINT 2/7') and find('< BACK'))
-- Opened one row above the current waypoint: rows 1-5, row 1 passed, row 2 current.
assert(hasText('WP1') and hasText('>2') and hasText('WP5') and not hasText('WP6'))
assert(hasText('500') and hasText('0:50'),'current: core distance at cruise speed')
assert(hasText('1500') and hasText('2:30'),'next: one more 1000-block leg')
-- AT WP buttons show the choice: pause on a white fill for WP3 (STOP), play in an
-- outline for the others; the passed row has none. Read from the screen pixels
-- of the 5x7 cell centred in the 52-pixel button at x 258.
local function px(x,y) return ui.previous[y+1]:byte(x+1) end
local function mark(row)
 local x,y=258+23,58+(row-1)*21+6
 local glyph,back=px(x,y),px(x+2,y)
 if glyph==back then return 'none' end
 if px(x+1,y+6)==glyph and px(x+3,y)==glyph and px(x+4,y+6)==glyph and back~=15 then return 'pause' end
 if px(x,y+6)==glyph and px(x+3,y+3)==glyph and px(x+3,y)==back and px(x+4,y+3)==back and back==15 then return 'play' end
end
assert(mark(1)=='none' and mark(2)=='play' and mark(3)=='pause' and mark(4)=='play')
assert(not hasText('STOP') and not hasText('THRU'))
-- A button sends the opposite choice.
local toggle=region('ap_waypoint_stop','index',3);assert(toggle.action.stop==false)
local sent=tap(toggle);assert(sent.type=='ap_waypoint_stop' and sent.index==3 and sent.stop==false)
-- Scrolling reaches the last waypoint, which reads END.
for _=1,2 do tap(region('route_scroll','delta',1));draw() end
assert(hasText('WP7') and hasText('END') and not hasText('WP2'))
assert(mark(5)~='pause' and mark(5)~='play' and not region('ap_waypoint_stop','index',7),'the last waypoint ends on the anchor')
assert(not region('route_scroll','delta',1).enabled,'the list ends at the last waypoint')
-- DIRECT TO needs a selected row other than the current one.
assert(not find('DIRECT TO').enabled)
tap(region('route_select','index',6));draw()
local direct=region('ap_direct','index',6);assert(direct and find('DIRECT TO 6').enabled)
sent=tap(direct);assert(sent.type=='ap_direct' and sent.index==6)
-- DETAILS shows the selected waypoint read-only; CLOSE or a touch outside closes it.
assert(not find('ALL STOP') and not find('ALL THRU'))
tap(region('route_details','index',6));assert(ui.routeDetails==6);draw()
assert(hasText('WAYPOINT 6/7') and hasText('ALTITUDE Y') and hasText('SPEED B/S'))
assert(hasText('6000.0') and hasText('210.0') and hasText('10.0'))
assert(not region('ap_direct') and region('route_details','index',nil),'the box captures every touch but CLOSE')
tap(region('route_details','index',nil));assert(ui.routeDetails==nil)
ui.routeSelected=nil;draw();assert(region('route_details','index',2),'no selection: the current waypoint')
tap(region('route_details','index',2));draw();assert(ui:touch(5,5,s)==nil and ui.routeDetails==nil)
-- CONTINUE only while she waits.
assert(not find('CONTINUE').enabled)
s.autopilot.state='WAITING';s.autopilot.displayState='WAITING';s.autopilot.route.waiting=true
ui.routeOffset=0;draw()
assert(find('CONTINUE').enabled and tap(region('ap_continue')).type=='ap_continue')
assert(hasText('WAIT') and not region('ap_waypoint_stop','index',2),'the current waypoint reads WAIT')
-- An armed lift kill blocks CONTINUE and DIRECT TO, as it blocks engaging.
s.emergencyLift={latched=true};ui.routeSelected=6;draw()
assert(not find('CONTINUE').enabled and not find('DIRECT TO 6').enabled)
s.emergencyLift=nil
-- BACK returns to the AP page; the route ending closes the page.
tap(region('ap_view','view',nil));assert(ui.apView==nil)
ui:activate({localAction='ap_view',view='ROUTE'},s);s.autopilot.active=false;draw();assert(ui.apView==nil)
-- Single destinations keep DESTINATION with no link.
s.autopilot.active=true;s.autopilot.route={kind='single',index=1,entries={entries[1]}}
draw();assert(hasText('DESTINATION') and not region('ap_view'))
""")

    def test_stale_actions_and_resize_are_rejected(self):
        self.runtime().execute("""
local ui,s,m=navFixture(342,216,'NAV');assert(ui:draw(s))
s.displayStale=true
assert(ui:touch(100,183,s)==nil)
s.displayStale=false;assert(ui:draw(s));m.width=456
assert(ui:touch(100,183,s)==nil,'resize invalidates old hit regions')
""")

    def test_kill_modal_captures_touch_and_expires(self):
        self.runtime().execute("""
local ui,s=navFixture(342,216,'SHIP');assert(ui:draw(s))
ui.systemsMenu=true;assert(ui:draw(s))
assert(hasText('KILL LIFT') and not hasText('RECOVER LIFT'))
ui:touch(250,101,s);assert(ui.killReview)
assert(ui:draw(s));assert(hasText('Locks Systems until disarmed.'))
assert(ui:touch(100,200,s)==nil,'modal captures footer')
s.displayStale=true;assert(ui:touch(240,170,s)==nil)
s.displayStale=false;NOW=12;assert(ui:draw(s));assert(not ui.killReview)
ui.killReview=NOW;assert(ui:draw(s))
local action=ui:touch(240,170,s);assert(action.type=='emergency_kill_lift')
""")

    def test_editor_commit_and_route_order_controls(self):
        self.runtime().execute("""
local ui,s=navFixture(342,216,'NAV')
ui:openEditor('x','X',0,{type='ap_edit',key='x'})
ui:editorKey('CLEAR');ui:editorKey('-');ui:editorKey('7')
local a=ui:editorKey('SAVE');assert(a.type=='ap_edit' and a.value==-7)
ui:openEditor('name','NAME','WP',{type='ap_route_edit',index=1,key='name'})
assert(ui:draw(s))
ui:touch(10,80,s);ui:touch(310,80,s)
assert(ui.editor.buffer=='WP10')
a=ui:touch(220,182,s);assert(a.type=='ap_route_edit' and a.value=='WP10')
ui.navSection='ADVANCED';ui.navMode='route';assert(ui:draw(s))
assert(hasText('START ROUTE') and not hasText('START HERE'))
a=ui:touch(100,184,s);assert(a.type=='ap_route_engage' and a.index==nil)
""")

    def test_plus_slot_after_last_waypoint_adds_and_selects_a_new_one(self):
        self.runtime().execute("""
local ui,s=navFixture(342,216,'NAV')
ui.navSection='ADVANCED';ui.navMode='route'
assert(#s.autopilot.playlist==2);assert(ui:draw(s))
local function plus() for _,t in ipairs(TEXTS) do if t=='+' then return true end end return false end
assert(plus(),'+ in the slot after the last waypoint')
local a=ui:touch(50,140,s);assert(a and a.type=='ap_route_new','third slot is +')
-- The core's updated route arrives: the new waypoint is selected and the list shows it and +.
s.autopilot.playlist[3]={name='WP 3',x=5,z=6,altitude=200,cruiseSpeed=3}
TEXTS={};assert(ui:draw(s))
assert(ui.selectedWaypoint==3 and ui.newWaypoint==nil and ui.listOffset==1)
assert(hasText('3 WP 3') and plus())
a=ui:touch(50,140,s);assert(a and a.type=='ap_route_new','+ follows the new last waypoint')
-- Four slots: the up/down arrows beside the list scroll one row, within the list.
assert(ui:draw(s));ui:touch(140,100,s);assert(ui.listOffset==0,'up scrolls to the top')
assert(ui:draw(s));ui:touch(140,100,s);assert(ui.listOffset==0,'no scrolling above the top')
assert(ui:draw(s));ui:touch(140,135,s);assert(ui.listOffset==1,'down scrolls one row')
assert(ui:draw(s));ui:touch(140,135,s);assert(ui.listOffset==1,'no scrolling past the + slot')
-- Choosing from saved destinations has no + slot.
s.autopilot.playlist[4]=nil;ui.newWaypoint=nil;ui.addFromSaved=true;ui.listOffset=0
TEXTS={};assert(ui:draw(s));assert(not plus())
""")

    def test_unavailable_engage_buttons_show_their_reason_after_a_touch(self):
        self.runtime().execute("""
local ui,s=navFixture(342,216,'NAV')
local function count(value) local n=0;for _,t in ipairs(TEXTS) do if t==value then n=n+1 end end;return n end
-- Empty route: touching START ROUTE sends nothing and shows the reason for 3 s.
ui.navSection='ADVANCED';ui.navMode='route';s.autopilot.playlist={}
assert(ui:draw(s));assert(hasText('START ROUTE') and not hasText('NO WAYPOINTS'))
assert(ui:touch(100,184,s)==nil,'an unavailable button sends nothing')
assert(ui:draw(s));assert(hasText('NO WAYPOINTS') and not hasText('START ROUTE'))
NOW=NOW+2.9;assert(ui:draw(s));assert(hasText('NO WAYPOINTS'),'still shown before 3 s')
NOW=NOW+0.2;assert(ui:draw(s));assert(hasText('START ROUTE') and not hasText('NO WAYPOINTS'),'label returns after 3 s')
-- A core lock is named in preference to the page's own reason.
s.emergencyLift={latched=true};s.autopilot.playlist={{name='ONE',x=1,z=2,altitude=210,cruiseSpeed=3},{name='TWO',x=3,z=4,altitude=210,cruiseSpeed=3}}
assert(ui:draw(s));assert(not hasText('KILL LIFT ARMED'))
ui:touch(100,184,s);assert(ui:draw(s));assert(hasText('KILL LIFT ARMED') and not hasText('START ROUTE'))
-- The reason clears as soon as the button becomes available, and the button then engages.
s.emergencyLift=nil;assert(ui:draw(s));assert(hasText('START ROUTE') and ui.unavailableNotice==nil)
local a=ui:touch(100,184,s);assert(a and a.type=='ap_route_engage')
-- An open MOVE preview: START ROUTE names it.
ui.selectedWaypoint=1;assert(ui:draw(s));assert(ui:touch(300,168,s)==nil and ui.moving)
assert(ui:draw(s));ui:touch(100,184,s);assert(ui:draw(s));assert(hasText('FINISH MOVE'))
ui.moving=nil
-- GO TO with no saved destinations, then with stale core status.
ui.navMode='single';s.autopilot.library.entries={}
assert(ui:draw(s));assert(hasText('GO TO'))
assert(ui:touch(100,184,s)==nil);assert(ui:draw(s));assert(hasText('NO DESTINATIONS') and not hasText('GO TO'))
s.autopilot.library.entries={{name='ONE',x=1,z=2}};s.displayStale=true;NOW=NOW+5
assert(ui:draw(s));assert(hasText('GO TO'))
assert(count('CORE STALE')==1,'the header already reads CORE STALE')
ui:touch(100,184,s);assert(ui:draw(s));assert(count('CORE STALE')==2 and not hasText('GO TO'))
-- Leaving the page clears the reason.
s.displayStale=false;ui:touch(10,205,s);assert(ui.unavailableNotice==nil)
""")

    def test_engage_buttons_name_the_anchor_and_core_engage_refusals(self):
        self.runtime().execute("""
local ui,s=navFixture(342,216,'NAV')
local function shows(touchY,text)
 assert(ui:draw(s));assert(ui:touch(100,touchY,s)==nil,'refused button sends nothing')
 assert(ui:draw(s));local ok=hasText(text);ui.unavailableNotice=nil;return ok
end
-- The anchor holding position blocks all three engage buttons.
s.anchorControl={active=true}
ui.navSection='MAIN';assert(shows(182,'RELEASE ANCHOR'),'ENGAGE AP')
ui.navSection='ADVANCED';ui.navMode='route';assert(shows(184,'RELEASE ANCHOR'),'START ROUTE')
ui.navMode='single';assert(shows(184,'RELEASE ANCHOR'),'GO TO')
s.anchorControl={active=false}
-- The core's engage refusal, shortened.
s.autopilot.available=false;s.autopilot.engageReason='ENABLE PROPULSION FIRST'
ui.navSection='MAIN';assert(shows(182,'ENABLE PROPULSION'))
assert(not hasText('ENABLE PROPULSION FIRST'),'shown in its short form')
s.autopilot.engageReason='ESTABLISH ALTITUDE HOLD / FINISH SYSTEMS OPERATION'
assert(shows(182,'SYSTEMS NOT READY'))
s.autopilot.engageReason='thrust-ls: STATUS STALE'
assert(shows(182,'PROPULSION NOT READY'))
-- The draft-only refusal applies to ENGAGE AP, not to a route or a saved destination.
s.autopilot.engageReason='SET DESTINATION X/Z, CRUISE SPEED AND ALTITUDE'
assert(shows(182,'SET DESTINATION'))
ui.navSection='ADVANCED';ui.navMode='route';assert(ui:draw(s))
local a=ui:touch(100,184,s);assert(a and a.type=='ap_route_engage','START ROUTE stays available')
""")

    def test_saved_destination_list_shows_arrows_only_when_longer_than_three(self):
        self.runtime().execute("""
local ui,s=navFixture(342,216,'NAV')
ui.navSection='ADVANCED';ui.navMode='single'
local function arrows() for _,r in ipairs(ui.regions) do if r.x==133 then return true end end return false end
assert(#s.autopilot.library.entries==2);assert(ui:draw(s));assert(not arrows(),'two saved destinations need no arrows')
ui.navMode='route';ui.addFromSaved=true;assert(ui:draw(s));assert(not arrows(),'nor while adding from saved')
ui.addFromSaved=nil;ui.navMode='single'
for i=3,4 do s.autopilot.library.entries[i]={name='D'..i,x=i,z=i} end
assert(ui:draw(s));assert(arrows(),'four do')
""")

    def test_move_previews_a_waypoint_position_and_confirms_one_move(self):
        self.runtime().execute("""
local ui,s=navFixture(342,216,'NAV')
ui.navSection='ADVANCED';ui.navMode='route'
s.autopilot.playlist={}
for i,n in ipairs({'ONE','TWO','THREE','FOUR','FIVE'}) do s.autopilot.playlist[i]={name=n,x=i,z=0,altitude=210,cruiseSpeed=3} end
ui.selectedWaypoint=2;assert(ui:draw(s))
assert(hasText('MOVE') and hasText('ADD FROM SAVED'))
assert(ui:touch(300,168,s)==nil and ui.moving and ui.moving.from==2,'MOVE starts a preview')
TEXTS={};assert(ui:draw(s))
assert(hasText('CONFIRM') and hasText('CANCEL') and not hasText('ADD FROM SAVED'))
-- The arrows beside the list shift it; the list follows the yellow waypoint.
ui:touch(140,135,s);assert(ui:draw(s));ui:touch(140,135,s);assert(ui:draw(s))
assert(ui.moving.to==4 and ui.listOffset==1 and ui.selectedWaypoint==2,'preview only; route unchanged')
assert(s.autopilot.playlist[2].name=='TWO')
TEXTS={};assert(ui:draw(s));assert(hasText('4 TWO') and hasText('3 FOUR'))
ui:touch(140,135,s);assert(ui:draw(s));ui:touch(140,135,s);assert(ui.moving.to==5,'stops at the end')
assert(ui:draw(s));ui:touch(140,100,s);assert(ui.moving.to==4)
-- Rows, EDIT, REMOVE and + are unavailable while moving.
assert(ui:draw(s));assert(ui:touch(50,100,s)==nil and ui.moving.to==4)
local a=ui:touch(50,168,s)
assert(a and a.type=='ap_route_move' and a.index==2 and a.to==4,'CONFIRM sends one move')
assert(ui.moving==nil and ui.selectedWaypoint==4)
-- CANCEL restores the order without an action.
assert(ui:draw(s));ui:touch(300,168,s);assert(ui:draw(s));ui:touch(140,135,s);assert(ui:draw(s))
assert(ui:touch(300,168,s)==nil and ui.moving==nil)
-- Leaving the page cancels the preview.
assert(ui:draw(s));ui:touch(300,168,s);assert(ui.moving)
assert(ui:draw(s));local page=ui:touch(30,205,s);assert(page and page.type=='page' and ui.moving==nil,'page change cancels MOVE')
ui.page='NAV'
-- A route that changes underneath ends the preview.
assert(ui:draw(s));ui:touch(300,168,s);assert(ui.moving)
s.autopilot.playlist[6]={name='SIX',x=6,z=0,altitude=210,cruiseSpeed=3};assert(ui:draw(s));assert(ui.moving==nil)
""")

    def test_plus_without_a_writable_disk_asks_to_add_route_only(self):
        self.runtime().execute("""
local ui,s=navFixture(342,216,'NAV')
ui.navSection='ADVANCED';ui.navMode='route'
s.autopilot.library.writable=false;s.autopilot.library.reason='DESTINATION DISK READ ONLY'
assert(ui:draw(s))
assert(ui:touch(50,140,s)==nil and ui.reviewKind=='waypoint','+ opens the warning first')
TEXTS={};assert(ui:draw(s))
assert(hasText('WAYPOINT NOT SAVED AS DESTINATION') and hasText('DESTINATION DISK READ ONLY') and hasText('CONFIRM'))
local a=ui:touch(250,170,s)
assert(a and a.type=='ap_route_new' and a.routeOnly==true and ui.reviewKind==nil,'confirm adds route only')
-- Cancel closes it without an action.
assert(ui:draw(s));assert(ui:touch(50,140,s)==nil and ui.reviewKind=='waypoint');assert(ui:draw(s))
assert(ui:touch(80,170,s)==nil and ui.reviewKind==nil)
""")

    def test_emergency_and_mode_actions_revalidate_current_locks(self):
        self.runtime().execute("""
local ui,s=navFixture(342,216,'FLIGHT');assert(ui:draw(s))
s.fleetBoot={ready=false,reason='COMMISSIONING'}
assert(ui:activate({type='cockpit_mode',axis='heading',mode='SEL'},s)==nil)
assert(ui:activate({type='systems_stop'},s).type=='systems_stop')
s.emergencyLift={pending=true}
assert(ui:activate({type='emergency_kill_lift'},s)==nil)
s.emergencyLift={latched=true,disarming=true}
assert(ui:activate({type='disarm_lift_kill'},s)==nil)
s.fleetBoot={ready=true};s.emergencyLift={}
s.autopilot.active=true
assert(ui:activate({type='cockpit_mode',axis='heading',mode='MANUAL'},s)==nil)
assert(ui:activate({type='ap_disengage'},s).type=='ap_disengage')
""")

    def test_dropdown_captures_background_and_sensor_validity(self):
        self.runtime().execute("""
local ui,s=navFixture(342,216,'FLIGHT');ui.systemsMenu=true;assert(ui:draw(s))
assert(ui:touch(40,207,s)==nil and not ui.systemsMenu,'outside click closes without activating footer')
s.vessel.validFields={heading=false};assert(ui:draw(s));assert(hasText('HDG --'))
s.faults={'FL CHECK BOILER'};assert(ui:draw(s));assert(hasText('FL CHECK BOILER'))
s.page='SETTINGS';ui.settingsView='GENERAL';assert(ui:draw(s))
assert(hasText('FL CHECK BOILER'))
""")

    def test_settings_pagination_preserves_all_groups(self):
        self.runtime().execute("""
local ui,s=navFixture(342,216,'SETTINGS')
s.settings={entries={}}
for i=1,11 do s.settings.entries[i]={group='PROPULSION',key='P'..i,label='P'..i,value=i,min=0,max=100,step=1} end
ui.settingsView='PROPULSION';assert(ui:draw(s));assert(ui.settingsPageSize==3)
ui:activate({localAction='settings_page',count=11},s);assert(ui.settingsOffset==3)
assert(ui:draw(s));assert(hasText('P4') and hasText('P6') and not hasText('P3'))
ui.settingsView='TARGET';assert(ui:draw(s));assert(hasText('GENERAL LIMITS'))
ui.settingsView='PID';assert(ui:draw(s));assert(hasText('TRIM PID'))
ui.settingsView='NAV';assert(ui:draw(s));assert(hasText('ANCHOR SETTINGS') and hasText('AUTOPILOT SETTINGS'))
assert(not hasText('DIGITAL ANCHOR'),'the anchor control lives on the navigation page')
""")

    def test_settings_arrows_clamp_pages_and_credits_return(self):
        self.runtime().execute("""
local ui,s=navFixture(342,216,'SETTINGS');s.coreVersion='4.0.0';s.coreBuild='1234ABCD'
assert(ui:draw(s));assert(not hasText('CREDITS'))
for _,region in ipairs(ui.regions) do
 assert(not (region.action.localAction=='settings' and region.action.view=='SYSTEMS'))
end
local headings=0;for _,text in ipairs(TEXTS) do if text=='SETTINGS' then headings=headings+1 end end
assert(headings==2,'only the global header and footer name Settings')
assert(ui:touch(15,160,s)==nil,'first page disables previous')
ui:touch(320,160,s);assert(ui.settingsOffset==8)
assert(ui:draw(s));assert(hasText('CREDITS'))
assert(ui:touch(320,160,s)==nil,'last page disables next')
ui:touch(80,38,s);assert(ui.settingsView=='CREDITS')
assert(ui:draw(s));assert(hasText('AMARYLLIS CORE SYS v4.0.0 | BUILD 1234ABCD'))
assert(hasText('PRINCIPAL DESIGN & CONSTRUCTION'))
assert(hasText('FLIGHT TESTING AND TUNING'))
assert(hasText('Crashed endearingly, many, many times.'))
local names=0;for _,text in ipairs(TEXTS) do if text=='DarkLugia4000' then names=names+1 end end
assert(names==3)
s.coreVersion=nil;assert(ui:draw(s));assert(hasText('AMARYLLIS CORE SYS v-- | BUILD 1234ABCD'))
s.coreBuild=nil;assert(ui:draw(s));assert(hasText('AMARYLLIS CORE SYS v-- | BUILD --'))
ui:touch(30,30,s);assert(ui.settingsView=='GENERAL')
assert(ui:draw(s));assert(ui.settingsOffset==0)
ui.systemsMenu=true;assert(ui:draw(s));assert(hasText('START SYSTEMS') or hasText('STOP SYSTEMS'))
""")

    def test_core_build_identity_comes_from_installed_bundle(self):
        text = (project.ROOT / 'source/core/avionics/io.lua').read_text(encoding='utf-8')
        function = re.search(r'function IO.readCoreVersion\(.*?\nend\n', text, re.S).group(0)
        lua, _ = support.native_runtime()
        lua.execute('IO={}\n' + function + """
local raw='-- Amaryllis runtime bundle v1\\n-- index:INDEX_A\\nlocal sources={}'
local closes=0
local fs={open=function(path,mode)
 assert(path=='/avionics/main.lua' and mode=='r')
 return {read=function(limit)assert(limit==66000);return raw end,close=function()closes=closes+1 end}
end}
local metadata={schemaVersion=1,role='core',files={{}},releaseVersion='4.0.0'}
local json={unserializeJSON=function()return metadata end}
local version,first=IO.readCoreVersion(fs,json)
assert(version=='4.0.0' and first and #first==8 and closes==1)
local sameVersion,sameBuild=IO.readCoreVersion(fs,json)
assert(sameVersion==version and sameBuild==first)
raw=raw:gsub('INDEX_A','INDEX_B')
local nextVersion,nextBuild=IO.readCoreVersion(fs,json);assert(nextVersion==version and nextBuild~=first)
metadata.releaseVersion=nil
local oldVersion,oldBuild=IO.readCoreVersion(fs,json);assert(oldVersion==nil and oldBuild==nextBuild)
metadata.releaseVersion='not a release'
local invalidVersion,validBuild=IO.readCoreVersion(fs,json);assert(invalidVersion==nil and validBuild==nextBuild)
raw='local unpacked=true';assert(IO.readCoreVersion(fs,json)==nil)
raw='-- Amaryllis runtime bundle v1\\n-- index:BROKEN\\n'
json.unserializeJSON=function()error('bad json')end
assert(IO.readCoreVersion(fs,json)==nil)
assert(IO.readCoreVersion(nil,json)==nil)
""")

    def test_credits_scrolls_with_fixed_chrome_and_flower(self):
        self.runtime().execute("""
local ui,s=navFixture(342,216,'SETTINGS');ui.settingsView='CREDITS'
assert(ui:draw(s));local top={};for y,row in ipairs(ui.previous) do top[y]=row end
local petals=0
for y=90,134 do for x=149,193 do
 local color=ui.previous[y+1]:byte(x+1)
 if color==10 or color==2 or color==6 then petals=petals+1 end
end end
assert(petals>100,'flower appears between builder title and vessel name')
assert(ui:touch(310,30,s)==nil and ui.creditsOffset==0,'top disables upward scrolling')
ui:touch(330,30,s);assert(ui.creditsOffset==16)
for i=1,10 do assert(ui:draw(s));ui:touch(330,30,s) end
assert(ui.creditsOffset==UI.CREDITS_SCROLL_MAX)
assert(ui:draw(s))
for y=1,20 do assert(ui.previous[y]==top[y],'global header stays fixed') end
for y=21,44 do assert(ui.previous[y]:sub(1,300)==top[y]:sub(1,300),'Back and title stay fixed') end
for y=195,216 do assert(ui.previous[y]==top[y],'main navigation stays fixed') end
assert(ui.previous[120]~=top[120],'viewport content moves')
assert(ui:touch(330,30,s)==nil and ui.creditsOffset==UI.CREDITS_SCROLL_MAX)
for i=1,10 do assert(ui:draw(s));ui:touch(310,30,s) end
assert(ui.creditsOffset==0,'touch arrows clamp at the top')
ui.systemsMenu=true;assert(ui:draw(s));ui:touch(330,30,s)
assert(ui.creditsOffset==0,'menu captures touches over scroll controls')
ui:activate({localAction='settings',view='GENERAL'},s)
ui:activate({localAction='credits_scroll',delta=16},s)
assert(ui.creditsOffset==0,'other settings pages do not scroll credits')
""")

    def test_navigation_anchor_tab_engages_and_releases_the_anchor(self):
        self.runtime().execute("""
local ui,s=navFixture(342,216,'NAV')
assert(ui:draw(s));assert(hasText('MAIN') and hasText('ADVANCED') and hasText('ANCHOR'))
local a=ui:touch(240,30,s);assert(a==nil and ui.navSection=='ANCHOR','third tab opens the anchor')
s.anchorControl={available=true,point={x=12,z=13},horizontalSpeed=.2}
s.vessel.position={x=15,y=210,z=17}
TEXTS={};assert(ui:draw(s))
assert(hasText('POSITION HOLD OFF') and hasText('ENGAGE ANCHOR'))
assert(hasText('ANCHOR POINT') and hasText('X 12.0 Z 13.0'))
assert(hasText('CURRENT POSITION') and hasText('X 15.0 Z 17.0'))
assert(hasText('5.0') and hasText('0.2'),'distance from the point, and speed')
-- Core's own distance wins when it reports one.
s.anchorControl.distance=4.2;TEXTS={};assert(ui:draw(s));assert(hasText('4.2'))
s.anchorControl.distance=nil
-- A stale or unavailable position shows -- rather than an old value.
s.vessel.positionUnavailable=true;TEXTS={};assert(ui:draw(s));assert(hasText('X -- Z --') and not hasText('X 15.0 Z 17.0'))
s.vessel.positionUnavailable=nil
a=ui:touch(170,148,s);assert(a and a.type=='anchor_engage')
s.anchorControl={active=true,point={x=12,z=13},horizontalSpeed=0}
TEXTS={};assert(ui:draw(s));assert(hasText('POSITION HOLD ACTIVE') and hasText('RELEASE ANCHOR'))
a=ui:touch(170,148,s);assert(a and a.type=='anchor_cancel')
-- Unavailable and inactive: the button is disabled.
s.anchorControl={available=false};assert(ui:draw(s));assert(ui:touch(170,148,s)==nil)
assert(ui:draw(s));ui:touch(100,30,s);assert(ui.navSection=='MAIN')
""")

    def test_small_or_unsupported_monitors_fail_explicitly(self):
        self.runtime().execute("""
local ui,s=navFixture(240,80,'FLIGHT');local ok,why=ui:draw(s)
assert(not ok and why=='NAVIGATOR NEEDS 342 X 216 PIXELS')
local renderer,reason=UI.new({getSize=function()return 57,24 end},{})
assert(renderer==nil and reason=='NAVIGATOR REQUIRES CC: GRAPHICS')
""")

    def test_speed_trend_and_propeller_follow_fresh_samples(self):
        self.runtime().execute("""
local ui,s=navFixture(342,216,'FLIGHT')
s.vessel.at=1;local trend=ui:speedTrend(s);assert(trend=='--')
s.vessel.at=2;s.vessel.forwardSpeed=5;trend=ui:speedTrend(s);assert(trend=='UP')
local slope=ui.speedSlope;ui:speedTrend(s);assert(ui.speedSlope==slope,'same sample retains trend')
s.displayStale=true;trend=ui:speedTrend(s);assert(trend=='--' and ui.speedSlope==nil)
s.displayStale=false;s.thrust={units={['primary-left']={online=true,statusFresh=true,readings={{speedRaw=128,validity={speedRaw=true}}}}}}
assert(ui:draw(s));NOW=2;assert(ui:draw(s));local angle=ui.propellerAngles.left;assert(angle>0)
s.thrust.units['primary-left'].statusFresh=false;NOW=3;assert(ui:draw(s));assert(ui.propellerAngles.left==angle)
""")

    def test_flight_chambers_separate_readiness_and_control_states(self):
        self.runtime().execute("""
local ui,s=navFixture(342,216,'FLIGHT')
s.nodes={FL={online=true,ready=true,thrustControlState='RDY',liftControlState='CMD',faults={}}}
s.thrust={roles={['thrust-lb']={available=true,thrustControlState='RDY'}}}
assert(ui:draw(s));assert(hasText('ONLINE') and hasText('THR RDY') and hasText('LIFT CMD'))
assert(hasText('GAS '))
s.nodes.FL.liftControlState='FAULT';s.nodes.FL.ready=false
assert(ui:draw(s));assert(hasText('LIFT FAULT'))
s.displayStale=true;assert(ui:draw(s));assert(hasText('OFFLINE') and hasText('THR FAULT') and not hasText('THR RDY'))
""")

    def test_chamber_ready_requires_core_controller_status_and_old_stop_notice_clears(self):
        self.runtime().execute("""
local ui,s=navFixture(342,216,'FLIGHT')
s.nodes={BL={online=true,ready=true,thrustControlState='RDY',liftControlState='RDY'}}
s.thrust={roles={['thrust-ls']={available=false,reason='NO CONTROLLER STATUS'}}}
s.autopilot={active=false,state='OFF',reason='STOP SYSTEMS'}
assert(ui:draw(s));assert(hasText('THR FAULT') and not hasText('THR RDY'))
assert(hasText('SYSTEMS NORMAL') and not hasText('STOP SYSTEMS'),'new run supersedes old stop notice')
s.thrust.roles['thrust-ls']={available=true,thrustControlState='RDY'}
assert(ui:draw(s));assert(hasText('THR RDY'))
s.thrust.roles['thrust-ls'].thrustControlState='CMD'
assert(ui:draw(s));assert(hasText('THR CMD') and not hasText('THR RDY'))
s.thrust.roles['thrust-ls'].available=false
assert(ui:draw(s));assert(not hasText('THR RDY') and not hasText('THR CMD'))
s.autopilot.reason='PROPULSION DISABLED'
s.settings=s.settings or {}
s.settings.thrust={enabled=false,enableAvailable=true}
assert(ui:draw(s));assert(not hasText('PROPULSION DISABLED') and hasText('PROP DISABLED IN SETTINGS'))
s.settings.thrust.enabled=true
assert(ui:draw(s));assert(hasText('SYSTEMS ONLINE') and not hasText('PROPULSION DISABLED'))
s.autopilot.active=true
assert(ui:draw(s));assert(hasText('PROPULSION DISABLED'),'active AP faults still surface')
s.autopilot.active=false
s.autopilot.reason='PAUSING SYSTEMS'
assert(ui:draw(s));assert(hasText('SYSTEMS ONLINE') and not hasText('PAUSING SYSTEMS'))
s.systemsStartup.phase='PAUSING';s.systemsStartup.reason='WAITING FOR VERTICAL SPEED'
assert(ui:draw(s));assert(hasText('PAUSING SYSTEMS') and hasText('WAITING FOR VERTICAL SPEED'))
s.systemsStartup.phase='READY';s.systemsStartup.pauseTimeout='PAUSE TIMED OUT: WAITING FOR VERTICAL SPEED'
assert(ui:draw(s));assert(hasText('PAUSE TIMED OUT') and not hasText('PAUSING SYSTEMS'))
s.systemsStartup.pauseTimeout=nil
-- Other autopilot faults still surface.
s.autopilot.reason='ABSOLUTE POSITION UNAVAILABLE'
assert(ui:draw(s));assert(hasText('ABSOLUTE POSITION UNAVAILABLE'))
s.page='SETTINGS';ui.settingsView='PROPULSION';s.autopilot.reason=nil
s.settings=s.settings or {};s.settings.thrust={enabled=false,enableAvailable=false,
 enableReason='thrust-ls: NO CONTROLLER STATUS'}
assert(ui:draw(s));assert(hasText('PROPULSION: thrust-ls: NO CONTROLLER STATUS'))
s.page='FLIGHT';assert(ui:draw(s));assert(hasText('PROPULSION: thrust-ls: NO CONTROLLER STATUS'))
""")

    def test_grouped_chambers_live_evidence_and_raw_faults(self):
        self.runtime().execute("""
local ui,s=navFixture(342,216,'FLIGHT')
ui.flightIssues=true
assert(UI.Pixel.font['@'] and UI.Pixel.font['@']~=UI.Pixel.font['?'])
s.nodes={}
for i,id in ipairs({'FL','FR','BL','BR'}) do
 local name='@remote:back:hot_air_burner_'..i
 local raw='PROVIDER_ACTIVITY_UNKNOWN:'..name
 s.nodes[id]={id=i+8,online=true,liftControlState='FAULT',faults={raw},
  providers={[name]={controlRole='fine',activeValid=false,signalValid=true,signalStrength=0,
   targetValid=true,targetAmount=5,minimumNonzeroTarget=5}},
  activityHistory={[name]={active=false,age=7}}}
 s.faults[#s.faults+1]=id..': '..raw
end
assert(ui:draw(s) and hasText('4 CHAMBERS') and hasText('LIFT ACTIVITY UNKNOWN'))
assert(#ui.regions>0 and not hasText('2 / 2'))
assert(not ui:touch(80,63,s))
assert(ui:draw(s) and hasText('FL #9 >') and hasText('BR #12 >'))
ui:touch(24,147,s)
assert(ui:draw(s) and hasText('FL #9') and hasText('OFF  7.0 S AGO'))
assert(hasText('LINK 0/15   TARGET 5   MIN 5') and hasText('TARGET IS AT MINIMUM. OPEN LIFT ON FL AND CHECK IF'))
local p=s.nodes.FL.providers['@remote:back:hot_air_burner_1']
p.signalValid=false
assert(ui:draw(s) and hasText('SIGNAL UNVERIFIED. CHECK THE LINK READING ON THE') and not hasText('TARGET IS AT MINIMUM. OPEN LIFT ON FL AND CHECK IF'))
ui:touch(246,152,s)
assert(ui:draw(s) and hasText('FL: PROVIDER_ACTIVITY_UNKNOWN:@remote:back:hot_air_bu') and hasText('rner_1'))
s.nodes.FL.faults={};s.nodes.FL.liftControlState='RDY';table.remove(s.faults,1)
assert(ui:draw(s) and hasText('ISSUE NO LONGER LISTED'))
ui:touch(120,140,s)
assert(ui:draw(s) and hasText('3 CHAMBERS'))
s.page='SETTINGS';ui.settingsView='ISSUES'
assert(ui:draw(s) and hasText('3 CHAMBERS'))
ui:touch(80,63,s)
assert(ui:draw(s) and hasText('FR #10 >'))
ui:touch(20,30,s)
assert(ui:draw(s) and hasText('3 CHAMBERS') and ui.settingsView=='ISSUES')
""")

    def test_live_rejection_and_link_evidence(self):
        self.runtime().execute("""
local ui,s=navFixture(342,216,'FLIGHT')
ui.flightIssues=true
local d={nodeId=10,statusFresh=false,statusAgeSeconds=48,
 statusRejection={sender=10,reason='INVALID RUNDOWN WRITE TRACE',age=.2}}
s.thrust={roles={['thrust-ls']=d}}
assert(ui:draw(s) and hasText('STATUS REJECTED'))
ui:touch(25,60,s)
assert(ui:draw(s) and hasText('LAST REJECTED STATUS  0.2 S AGO') and hasText('48.0 S AGO'))
ui:touch(220,154,s)
assert(ui:draw(s) and hasText('INVALID RUNDOWN WRITE TRACE'))
d.statusFresh=true;d.lastRejected=d.statusRejection;d.statusRejection=nil
assert(ui:draw(s) and hasText('ISSUE NO LONGER LISTED'))
ui:touch(101,140,s)
s.propulsionPower={state='OFF',level=0,lastPoweredAge=134}
assert(ui:draw(s) and hasText('PROPULSION POWER OFF') and not hasText('STATUS REJECTED'))
ui:touch(20,55,s)
assert(ui:draw(s) and hasText('2 MIN 14 S AGO') and hasText('POWER LINK  0 / 15'))
s.displayStale=true
assert(ui:draw(s) and hasText('WAITING FOR FRESH CORE STATUS') and not hasText('POWER LINK  0 / 15'))
""")

    def test_heading_guidance_depends_on_actual_drive_evidence(self):
        self.runtime().execute("""
local ui,s=navFixture(342,216,'FLIGHT')
s.thrust={headingControl={state='SATURATED',measuredYawRate=.2,targetYawRate=.9},roles={}}
ui.flightIssues=true
assert(ui:draw(s));ui:touch(10,62,s)
assert(ui:draw(s) and hasText('TURN +0.20   REQ +0.90 DEG/S') and not hasText('ALL 8 DRIVES'))
for _,role in ipairs({'lb','rb','ls','rs'}) do
 local d={online=true,statusFresh=true,readbackFresh=true,requested={},readbacks={}}
 s.thrust.roles['thrust-'..role]=d
 for _,side in ipairs({'p','s'}) do
  local id='lateral-'..role..'-'..side
  d.requested[id]=side=='p' and 1 or 0
  d.readbacks[id]={valid=true,shiftLevel=d.requested[id]*256}
 end
end
assert(ui:draw(s) and hasText('ALL 8 DRIVES WITHIN 2 PCT OF REQUESTED OUTPUT.'))
local drive=s.thrust.roles['thrust-ls']
drive.nodeId=11;drive.readbacks['lateral-ls-p'].shiftLevel=128
assert(ui:draw(s) and hasText('BL PORT   REQ 100%  APPLIED 50%') and hasText('thrust-ls #11'))
drive.readbackFresh=false
assert(ui:draw(s) and not hasText('APPLIED 50%') and not hasText('ALL 8 DRIVES'))
""")

    def test_issue_paging_unverified_faults_and_current_trace(self):
        self.runtime().execute("""
local ui,s=navFixture(342,216,'SETTINGS')
ui.settingsView='ISSUES'
s.faults={'ONE','TWO','THREE','FOUR'}
s.thrust={roles={['thrust-ls']={nodeId=10,statusFresh=true,statusAgeSeconds=.5,
 primaryRundownWriteIssue='INVALID RUNDOWN WRITE TRACE'}}}
assert(ui:draw(s) and hasText('1 / 2') and not hasText('FOUR'))
ui:touch(322,180,s)
assert(ui:draw(s) and hasText('2 / 2') and hasText('FOUR') and hasText('RUNDOWN TRACE INVALID'))
ui:touch(90,65,s)
assert(ui:draw(s) and hasText('DIAGNOSTICS') and not hasText('NEXT CHECK'))
ui:touch(20,30,s)
assert(ui:draw(s) and hasText('2 / 2'))
ui:touch(70,95,s)
assert(ui:draw(s) and hasText('CORE ACCEPTED STATUS BUT REJECTED THE TRACE.') and not hasText('STATUS REJECTED'))
s.thrust.roles['thrust-ls'].primaryRundownWriteIssue=nil
assert(ui:draw(s) and hasText('ISSUE NO LONGER LISTED'))
ui:touch(100,140,s)
s.faults={}
assert(ui:draw(s) and hasText('1 / 1'))
""")

    def test_efficiency_history_and_paged_reports_follow_live_faults(self):
        self.runtime().execute("""
local ui,s=navFixture(342,216,'FLIGHT')
ui.flightIssues=true
s.nodes={FL={id=9,online=true,providers={vent={boilerEfficiencyValid=true,boilerEfficiency=.82}}},
 FR={id=7,online=true,providers={vent={boilerEfficiencyValid=true,boilerEfficiency=.71}}}}
s.faults={'FL/vent LOW BOILER EFFICIENCY 82.0%; CHECK BOILER (REQUIRED 100%)',
 'FR/vent LOW BOILER EFFICIENCY 71.0%; CHECK BOILER (REQUIRED 100%)'}
assert(ui:draw(s) and hasText('2 CHAMBERS'))
ui:touch(25,60,s);assert(ui:draw(s));ui:touch(15,145,s)
assert(ui:draw(s) and hasText('BOILER EFFICIENCY  82.0%   REQ 100%') and hasText('CHECK WATER AND HEAT'))
s.nodes.FL.providers.vent.boilerEfficiency=1
assert(ui:draw(s) and hasText('EFFICIENCY NOW MEETS THE REQUIREMENT.') and not hasText('CHECK WATER AND HEAT'))
s.nodes.FL.providers.vent.boilerEfficiencyValid=false
assert(ui:draw(s) and hasText('ISSUE NO LONGER LISTED'))
ui:touch(130,140,s)
s.faults={string.rep('A',330)..'FINAL_CODE'}
assert(ui:draw(s));ui:touch(22,65,s);assert(ui:draw(s));ui:touch(230,151,s)
assert(ui:draw(s) and hasText('MORE 1 / 2'))
ui:touch(220,148,s)
assert(ui:draw(s) and hasText('FINAL_CODE'))
""")

    def test_kill_lift_notice_follows_latch_after_disarm(self):
        self.runtime().execute("""
local ui,s=navFixture(342,216,'FLIGHT')
s.autopilot={active=false,reason='KILL LIFT'}
s.emergencyLift={latched=true}
assert(ui:draw(s) and hasText('KILL LIFT ARMED'))
s.emergencyLift.latched=false
s.systemsStartup={active=false,phase='STOPPED'}
assert(ui:draw(s) and not hasText('KILL LIFT'))
s.page='SETTINGS';ui.settingsView='ISSUES'
assert(ui:draw(s) and hasText('STATUS CLEAR') and not hasText('KILL LIFT'))
s.page='FLIGHT';s.systemsStartup={active=true,phase='READY'}
assert(ui:draw(s) and hasText('SYSTEMS NORMAL') and not hasText('KILL LIFT'))
s.autopilot.reason='KILL LIFT FAILED'
assert(ui:draw(s) and hasText('KILL LIFT FAILED'))
assert(s.autopilot.reason=='KILL LIFT FAILED')
""")

    def test_controller_alert_opens_shared_live_issues(self):
        self.runtime().execute("""
local ui,s=navFixture(342,216,'FLIGHT')
s.thrust={headingControl={state='SATURATED',measuredYawRate=-.18,targetYawRate=-.3}}
s.altitudeControl={target=211,verticalSpeedTarget=.14}
assert(ui:draw(s));assert(hasText('HDG WARNING: CHECK CTL') and not hasText('HEADING CONTROL SATURATED'))
ui:touch(169,115,s)
assert(ui:draw(s));assert(hasText('ALTITUDE CONTROL') and hasText('ASCENDING') and hasText('REQ +0.14'))
ui:touch(10,186,s)
assert(ui:draw(s));assert(hasText('CURRENT ISSUES') and hasText('HEADING CONTROL SATURATED'))
s.thrust.headingControl.state='TRACKING';s.trimControl={authorityLimited=true}
assert(ui:draw(s));assert(hasText('TRIM AUTHORITY LIMITED') and not hasText('HEADING CONTROL SATURATED'))
ui:touch(15,30,s)
assert(ui:draw(s));assert(hasText('ALTITUDE CONTROL') and hasText('ALT WARNING: CHECK CTL'))
s.page='SETTINGS';ui.settingsView='ISSUES'
assert(ui:draw(s));assert(hasText('TRIM AUTHORITY LIMITED'))
s.trimControl={};assert(ui:draw(s));assert(not hasText('TRIM AUTHORITY LIMITED'))
""")

    def test_flight_gas_uses_balloon_inventory_instead_of_provider_flow(self):
        self.runtime().execute("""
local ui,s=navFixture(342,216,'FLIGHT')
s.nodes={FL={online=true,ready=true,thrustControlState='RDY',liftControlState='CMD',
 balloon={hasBalloonValid=true,hasBalloon=true,gasMixValid=true,gasMixAmount=38285},
 providers={steam={gasOutputValid=true,gasOutput=.12,targetValid=true,targetAmount=40000}}}}
assert(ui:draw(s));assert(hasText('GAS 38285') and not hasText('GAS 0.12'))
s.page='SHIP';ui.shipView='LIFT';assert(ui:draw(s));assert(hasText('GAS 38285') and not hasText('GAS 0.12'))
assert(hasText('ONLINE'))
s.page='FLIGHT'
s.nodes.FL.balloon.gasMixValid=false;assert(ui:draw(s));assert(not hasText('GAS 38285'))
s.nodes.FL.balloon.gasMixValid=true;s.nodes.FL.balloon.gasMixAmount=0
assert(ui:draw(s));assert(hasText('GAS 0'))
s.displayStale=true;assert(ui:draw(s));assert(not hasText('GAS 0'))
""")

    def test_engine_health_distinguishes_missing_and_temporary_loss(self):
        self.runtime().execute("""
local ui,s=navFixture(342,216,'FLIGHT')
s.thrust={units={['primary-left']={discovered=false},['primary-right']={discovered=true,online=false,statusFresh=false}}}
assert(ui:engineTone(s,'left')=='red' and ui:engineTone(s,'right')=='yellow')
assert(ui:draw(s))
s.displayStale=true;assert(ui:engineTone(s,'left')=='yellow')
s.displayStale=false;s.thrust.units['primary-left']={discovered=true,online=true,statusFresh=true,available=false,readings={}}
assert(ui:engineTone(s,'left')=='red')
s.thrust.units['primary-left']={discovered=true,online=true,statusFresh=true,available=true,readings={{speedRaw=0,validity={speedRaw=true}}}}
assert(ui:engineTone(s,'left')=='white','stopped engine remains healthy')
""")

    def test_propulsion_power_dims_flight_engines_and_has_a_ship_readout(self):
        self.runtime().execute("""
local ui,s=navFixture(342,216,'FLIGHT')
s.thrust={units={},requested={['primary-left']=0.2,['primary-right']=0.3}}
for _,side in ipairs({'left','right'}) do
    s.thrust.units['primary-'..side]={discovered=true,online=true,statusFresh=true,available=true,
        readings={{speedRaw=0,validity={speedRaw=true}}}}
end
local tones={}
local original=ui.propeller
ui.propeller=function(self,f,x,y,side,value,now,size,tone)
    tones[side]=tone
    return original(self,f,x,y,side,value,now,size,tone)
end
s.propulsionPower={state='ON',level=7}
assert(ui:draw(s) and not hasText('PROP POWER') and tones.left=='white' and tones.right=='white')
assert(hasText('L 20') and hasText('R 30'))
s.propulsionPower={state='OFF',level=0}
assert(ui:draw(s) and not hasText('PROP POWER') and tones.left=='gray' and tones.right=='gray')
assert(not hasText('L 20') and not hasText('R 30'))
s.thrust.units['primary-left'].discovered=false
s.thrust.units['primary-right'].statusFresh=false
assert(ui:draw(s) and tones.left=='red' and tones.right=='yellow')
s.thrust.units['primary-left'].discovered=true
s.thrust.units['primary-right'].statusFresh=true
s.propulsionPower=nil
assert(ui:draw(s) and tones.left=='white' and tones.right=='white')
assert(hasText('L 20') and hasText('R 30'))
s.page='SHIP';ui.shipView='PROP'
s.propulsionPower={state='OFF',level=0}
assert(ui:draw(s) and hasText('PROP POWER OFF'))
s.displayStale=true
assert(ui:draw(s) and hasText('PROP POWER --') and not hasText('PROP POWER OFF'))
s.displayStale=false;s.propulsionPower=nil
assert(ui:draw(s) and hasText('PROP POWER --'))
""")

    def test_confirmed_propulsion_power_loss_replaces_the_enable_button(self):
        self.runtime().execute("""
local ui,s=navFixture(342,216,'SETTINGS')
ui.settingsView='PROPULSION'
s.settings={thrust={enabled=false,enableAvailable=true}}
s.systemsStartup={active=false,available=true}
local function enabled(kind)
    for _,r in ipairs(ui.regions) do
        if r.action.type==kind then return r.enabled end
    end
    return false
end
s.propulsionPower={state='OFF',level=0}
assert(ui:draw(s) and hasText('NO PROPULSION POWER') and not enabled('propulsion_enable'))
assert(not ui:systemItems(s)[1].enabled)
s.propulsionPower={state='ON',level=5}
assert(ui:draw(s) and hasText('ENABLE PROPULSION') and enabled('propulsion_enable'))
assert(ui:systemItems(s)[1].enabled)
s.systemsStartup={active=true,phase='READY',pauseAvailable=true}
local pause=ui:systemItems(s)[1]
assert(pause.label=='PAUSE SYSTEMS' and pause.action.type=='pause_systems' and pause.enabled)
s.systemsStartup={active=true,phase='PAUSING'}
assert(ui:systemItems(s)[1].label=='PAUSING SYSTEMS' and not ui:systemItems(s)[1].enabled)
s.systemsStartup={active=true,phase='PAUSED',pauseVerified=true}
local resume=ui:systemItems(s)[1]
assert(resume.label=='RESUME SYSTEMS' and resume.action.type=='resume_systems' and resume.enabled)
assert(ui:systemItems(s)[2].action.type=='systems_stop' and ui:systemItems(s)[2].enabled)
assert(ui:draw(s) and hasText('SYSTEMS PAUSED'))
""")

    def test_fault_code_separators_render_as_word_spaces(self):
        self.runtime().execute("""
local ui,s=navFixture(342,216,'FLIGHT')
s.faults={'FL: SYSTEMS_COMMAND_REJECTED:SYSTEMS_PROBE_REQUIRED'}
assert(ui:draw(s));assert(hasText('FL: SYSTEMS COMMAND REJECTED: SYSTEMS PROBE REQUIRED'))
assert(s.faults[1]=='FL: SYSTEMS_COMMAND_REJECTED:SYSTEMS_PROBE_REQUIRED')
assert(UI.Pixel.font['_'] and UI.Pixel.font['_']~=UI.Pixel.font['?'])
""")

    def test_header_and_frames_are_cached(self):
        self.runtime().execute("""
local ui,s,m=navFixture(342,216,'SHIP');assert(ui:draw(s))
assert(hasText('A.E.V. AMARYLLIS') and hasText('SYSTEMS ONLINE'))
local count=WRITES;assert(ui:draw(s));assert(WRITES==count)
ui:close();assert(MODE==0)
""")

NAV_PIXEL_HARNESS=r"""
NOW=1;os.clock=function()return NOW end
TEXTS={};WRITES=0;MODE=0
local original=UI.Pixel.text
UI.Pixel.text=function(self,x,y,value,...)
 TEXTS[#TEXTS+1]=tostring(value);return original(self,x,y,value,...)
end
function hasText(value)
 for _,text in ipairs(TEXTS) do if text:find(value,1,true) then return true end end
 return false
end
function navFixture(width,height,page)
 local m={width=width,height=height,getSize=function()return width,height end,
  setTextScale=function()end,setGraphicsMode=function(v)MODE=v end,setFrozen=function()end,
  setPaletteColor=function()end}
 m.getSize=function()return m.width,m.height end
 m.drawPixels=function(x,y,rows,w,h)
  WRITES=WRITES+1
  if type(rows)=='table' then
   assert(x>=0 and y>=0 and y+#rows<=m.height)
   for _,row in ipairs(rows) do assert(x+#row<=m.width);for i=1,#row do assert(row:byte(i)<=15)end end
  end
 end
 local ui=assert(UI.new(m,{}));ui.page=page
 local s={page=page,dataFresh=true,vessel={valid=true,heading=90,forwardSpeed=3,altitude=210,verticalSpeed=0,pitch=0,roll=0},
  systemsStartup={active=true,phase='READY',available=false},systemsRestart={available=true},
  modes={heading='SEL',throttle='SEL',lateral='MANUAL'},targets={heading=90,speed=3,altitude=210},
  cockpitControl={available=true},autopilot={active=false,available=true,destination={name='HOME',x=1,z=2,altitude=210,cruiseSpeed=3},
  library={writable=true,entries={{name='ONE',x=1,z=2},{name='TWO',x=3,z=4}}},
  playlist={{name='ONE',x=1,z=2,altitude=210,cruiseSpeed=3},{name='TWO',x=3,z=4,altitude=250,cruiseSpeed=5}}},faults={}}
 local oldDraw=ui.draw
 ui.draw=function(self,snapshot)TEXTS={};return oldDraw(self,snapshot)end
 return ui,s,m
end
"""


if __name__ == "__main__":
    unittest.main()
