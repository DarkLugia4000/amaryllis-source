"""Disk, web and live-update installers."""

# ======================================================================
# From test_disk_setup: Real keyboard commissioning and assignment-reset transactions in isolated memory.
# ======================================================================
from pathlib import Path
import copy
import json
import tempfile
import unittest
import project
from tests.test_builder import native_runtime, table, python_value

ROOT = Path(__file__).resolve().parents[1]
HOME = ROOT / "disk-builder"
DISK_KEYS = {'left':203,'right':205,'up':200,'down':208,'enter':28,'escape':1,'numPadEnter':156}
_CACHE = ROOT / '.cache'
_CACHE.mkdir(exist_ok=True)
_MEDIA_TEMP = tempfile.TemporaryDirectory(prefix='disk-setup-', dir=_CACHE)
DISK_MEDIA, _ = project.builder_module().build(project.ROOT, Path(_MEDIA_TEMP.name))
DISK_MEDIA = DISK_MEDIA / 'media'
BIOS_PRINT = """
function print(...) end
function printError(...) end
"""

TERMINAL = r"""
screen={width=51,height=19,x=1,y=1,fg=1,bg=32768,rows={},foreground={},background={}}
local function color(c)for n=0,15 do if c==2^n then return("0123456789abcdef"):sub(n+1,n+1)end end;return"0"end
local function blank(y)
 screen.rows[y]=string.rep(" ",screen.width)
 screen.foreground[y]=string.rep(color(screen.fg),screen.width)
 screen.background[y]=string.rep(color(screen.bg),screen.width)
end
term={}
function term.getSize()return screen.width,screen.height end
function term.getCursorPos()return screen.x,screen.y end
function term.setCursorPos(x,y)screen.x,screen.y=x,y end
function term.setTextColor(c)screen.fg=c end
term.setTextColour=term.setTextColor
function term.setBackgroundColor(c)screen.bg=c end
function term.getTextColour()return screen.fg end
function term.isColour()return true end
function term.setCursorBlink()end
function term.clear()for y=1,screen.height do blank(y)end end
function term.write(text)
 text=tostring(text);local y=screen.y
 for n=1,#text do
  local x=screen.x+n-1
  if y>=1 and y<=screen.height and x>=1 and x<=screen.width then
   local function put(row,c)return row:sub(1,x-1)..c..row:sub(x+1)end
   screen.rows[y]=put(screen.rows[y],text:sub(n,n))
   screen.foreground[y]=put(screen.foreground[y],color(screen.fg))
   screen.background[y]=put(screen.background[y],color(screen.bg))
  end
 end
 screen.x=screen.x+#text
end
function term.scroll(n)
 for y=1,screen.height-n do
  screen.rows[y]=screen.rows[y+n];screen.foreground[y]=screen.foreground[y+n];screen.background[y]=screen.background[y+n]
 end
 for y=screen.height-n+1,screen.height do blank(y)end
end
term.clear()
colors={red=16384};expect=function()end
keys={left=203,right=205,up=200,down=208,enter=28,numPadEnter=156,escape=1}
os.pullEvent=function()
 local e,a=coroutine.yield("INPUT")
 if e=="terminate"then error("Terminated")end
 return e,a
end
read=function()error("Keyboard UI must not call read()")end
sleep=function()end
"""

class Fixture:
    def __init__(self,identity=27,assignments=None,local_role=None,imported=False,pending=False,disk=None,local_files=None,release_override=None):
        """Initialize the real installer with a terminal and isolated computer/disk records."""
        self.release=copy.deepcopy(release_override or json.loads((DISK_MEDIA/'release.json').read_bytes()))
        self.roles=self.release['roles'];self.id=identity
        files={('/disk/'+p.relative_to(DISK_MEDIA).as_posix()):p.read_bytes().decode('utf-8') for p in DISK_MEDIA.rglob('*')if p.is_file()}
        if disk is not None:files={k:v for k,v in disk.items()if k.startswith('/disk/')}
        self.lua,self.files=native_runtime(files)
        self.lua.execute(TERMINAL);self.lua.execute(BIOS_PRINT)
        self.labels=[]
        self.lua.globals().os.getComputerID=lambda:self.id
        self.lua.globals().os.getComputerLabel=lambda:self.labels[-1]if self.labels else self.roles.get(local_role or '',{}).get('label','')
        self.lua.globals().os.setComputerLabel=self.labels.append
        self.lua.globals().printError=self.lua.eval('printError')
        self.lua.globals().textutils=self.lua.table_from({
            'unserializeJSON':lambda raw:table(self.lua,json.loads(raw)),
            'serializeJSON':lambda value:json.dumps(python_value(value),sort_keys=True,separators=(',',':'))})
        self.lua.globals().shell=self.lua.table_from({'run':lambda *args:True})
        self.writes=[]
        original_open=self.lua.globals().fs.open
        def opened(path,mode):
            if mode in ('w','wb'):self.writes.append(path)
            return original_open(path,mode)
        self.lua.globals().fs.open=opened
        def move(a,b):
            assert b not in self.files,'fs.move must not overwrite an existing file'
            self.files[b]=self.files.pop(a)
        self.lua.globals().fs.move=move
        if disk is None:
            assigned={'core':{'id':0,'label':self.roles['core']['label']}}
            for role,cid in (assignments or {}).items():assigned[role]={'id':cid,'label':self.roles[role]['label']}
            self.files['/disk/deployment.json']=json.dumps({'schemaVersion':1,'releaseId':self.release['releaseId'],
                'assignmentRevision':0,'imported':imported,'computers':assigned})
        if local_role is not None:
            self.files['/amaryllis-install.json']=json.dumps({'releaseId':self.release['releaseId'],'role':local_role,'id':identity,'pending':pending})
            self.files['/config.json']=json.dumps({'target_role':'auto','core_id':0})
        self.files.update(local_files or {})
        self.lua.globals().setup=self.lua.execute((HOME/'assets/setup.lua').read_text(encoding='utf-8'))
        self.lua.execute("""
        co=coroutine.create(function()setup.main("/disk")end)
        function step(e,k)
            local ok,value=coroutine.resume(co,e,k);assert(ok,value)
            return coroutine.status(co)
        end
        """)
        self.lua.globals().step()

    def key(self,name,count=1):
        for _ in range(count):self.lua.globals().step('key',DISK_KEYS[name])
        return self
    def event(self,event,arg=None):
        self.lua.globals().step(event,arg);return self
    def text(self):
        return '\n'.join(python_value(self.lua.globals().screen)['rows'])
    def frame(self):
        return python_value(self.lua.globals().screen)
    def deployment(self):
        return json.loads(self.files['/disk/deployment.json'])
    def disk(self):
        return {k:v for k,v in self.files.items()if k.startswith('/disk/')}
    def local(self):
        return {k:v for k,v in self.files.items()if not k.startswith('/disk/')}
    def yes(self):
        return self.key('left').key('enter')

class ResetTests(unittest.TestCase):
    def core(self):
        """Create a complete registered fleet with retained program and lift records."""
        roles=json.loads((DISK_MEDIA/'release.json').read_bytes())['roles']
        assignments={role:number for number,role in enumerate(roles,40) if role!='core'}
        f=Fixture(identity=0,assignments=assignments,local_role='core')
        f.files['/fleet.json']=json.dumps({'schemaVersion':1,'computers':f.deployment()['computers']})
        f.files['/fleet.json.bak']=f.files['/fleet.json']
        f.files['/fleet.json.tmp']='old staging'
        f.files['/startup.lua']='return "retained startup"'
        f.files['/avionics/main.lua']='return "retained application"'
        f.files['/avionics/config.json']=json.dumps({'computer_id':0,'thrust':{'enabled':True}})
        f.files['/avionics/data/hover-offset.json']='retained learning'
        f.files['/avionics/data/restart.json']='retained lift checkpoint'
        f.files['/disk/role-repair.json']=json.dumps({'pending':True})
        f.files['/installer/first-boot.json']='{"schemaVersion":1}'
        f.lua.execute('peripheral=setmetatable({},{__index=function()error("Unexpected actuator access")end});redstone=peripheral')
        return f

    def reset(self,f):
        """Execute the actual reset API against the selected simulated core."""
        f.lua.globals().setup.unassignCore('/disk',table(f.lua,f.release),f.id)

    def test_core_action_is_red_and_confirmation_defaults_cancel(self):
        """Verify core action is red and confirmation defaults cancel."""
        f=self.core();f.key('down')
        self.assertIn('> Unassign core',f.text())
        row=next(i for i,r in enumerate(f.frame()['rows']) if '> Unassign core' in r)
        self.assertEqual(f.frame()['foreground'][row][3:16],'e'*13)
        before=dict(f.files);f.key('enter')
        self.assertIn('Reset installation?',f.text())
        self.assertIn('> CANCEL',f.text())
        self.assertIn('register all 16 computers again',' '.join(f.text().split()))
        f.key('enter')
        self.assertEqual(f.files,before)

    def test_confirmed_reset_clears_assignments_and_backups_preserving_lift_data(self):
        """Verify confirmed reset clears assignments and backups preserving lift data."""
        f=self.core();before=dict(f.files)
        f.key('down').key('enter').yes()
        self.assertIn('Installation reset',f.text())
        state=f.deployment()
        self.assertEqual(state['computers'],{})
        self.assertFalse(state['imported']);self.assertFalse(state['reset']['pending'])
        self.assertEqual(state['assignmentRevision'],0)
        for name in ('/fleet.json','/fleet.json.bak','/fleet.json.tmp','/disk/role-repair.json','/installer/first-boot.json'):
            self.assertNotIn(name,f.files)
        for name,value in before.items():
            if name.startswith('/disk/') or name.startswith('/fleet.json') or name=='/installer/first-boot.json':continue
            self.assertEqual(f.files[name],value,name)
        f.key('enter');self.assertIn('Install core',f.text())
        self.assertNotIn('Unassign core',f.text())

    def test_core_install_is_single_use_but_interrupted_install_can_resume(self):
        """Verify core install is single use but interrupted install can resume."""
        f=self.core();before=dict(f.files)
        with self.assertRaisesRegex(Exception,'already assigned'):
            f.lua.globals().setup.installCore('/disk',table(f.lua,f.release),0)
        self.assertEqual(f.files,before)
        self.reset(f)
        f.lua.globals().setup.installCore('/disk',table(f.lua,f.release),0)
        for name in ('/startup.lua','/avionics/main.lua','/avionics/config.json','/avionics/data/restart.json'):
            self.assertEqual(f.files[name],before[name])
        self.assertEqual(f.deployment()['computers']['core']['id'],0)
        with self.assertRaisesRegex(Exception,'already assigned'):
            f.lua.globals().setup.installCore('/disk',table(f.lua,f.release),0)

    def test_wrong_computer_and_running_core_cannot_reset(self):
        """Verify wrong computer and running core cannot reset."""
        f=self.core();before=dict(f.files)
        with self.assertRaisesRegex(Exception,'Insert this disk into core #0'):
            f.lua.globals().setup.unassignCore('/disk',table(f.lua,f.release),27)
        f.lua.globals().os["__amaryllisFleetRegistry"]=f.lua.table()
        with self.assertRaisesRegex(Exception,"Close core's runtime"):
            self.reset(f)
        self.assertEqual(f.files,before)

    def test_read_only_disk_cannot_start_reset(self):
        f=self.core();before=dict(f.files)
        f.lua.globals().fs.isReadOnly=lambda p:p=='/disk'
        with self.assertRaisesRegex(Exception,'must be writable'):self.reset(f)
        self.assertEqual(f.files,before)

    def test_interrupted_reset_resumes_from_its_persisted_disk_record(self):
        """Verify interrupted reset resumes from its persisted disk record."""
        f=self.core();remove=f.lua.globals().fs.delete
        def fail_once(path):
            if path=='/fleet.json.bak':raise OSError('injected reset interruption')
            remove(path)
        f.lua.globals().fs.delete=fail_once
        with self.assertRaisesRegex(Exception,'injected reset interruption'):self.reset(f)
        self.assertTrue(f.deployment()['reset']['pending'])
        with self.assertRaisesRegex(Exception,'Finish resetting'):
            f.lua.globals().setup.installCore('/disk',table(f.lua,f.release),0)
        g=Fixture(identity=0,disk=f.disk(),local_files=f.local())
        self.assertIn('Resume installation reset',g.text())
        self.reset(g)
        self.assertFalse(g.deployment()['reset']['pending'])
        self.assertNotIn('/fleet.json.bak',g.files)

    def test_complete_existing_fleet_can_register_again_and_import(self):
        """Verify complete existing fleet can register again and import."""
        f=self.core();previous=copy.deepcopy(f.deployment()['computers'])
        self.reset(f)
        f.lua.globals().setup.installCore('/disk',table(f.lua,f.release),0)
        disk=f.disk()
        for role,entry in previous.items():
            if role=='core':continue
            retained={'/startup.lua':'retained startup','/avionics/main.lua':'retained program',
                '/avionics/config.json':'{"saved":true}','/avionics/data/calibration.json':'retained calibration'}
            g=Fixture(identity=entry['id'],local_role=role,disk=disk,local_files=retained)
            bootstrap=g.files['/config.json']
            g.lua.globals().setup.installAuxiliary('/disk',table(g.lua,g.release),role,entry['id'])
            for path,value in retained.items():self.assertEqual(g.files[path],value)
            self.assertEqual(g.files['/config.json'],bootstrap)
            disk=g.disk()
        f.files.update(disk)
        f.lua.globals().setup.importFleet('/disk',table(f.lua,f.release),0)
        self.assertEqual(json.loads(f.files['/fleet.json'])['computers'],previous)
        # Core's next start runs the first-boot installation.
        self.assertEqual(json.loads(f.files['/installer/first-boot.json'])['releaseId'],f.release['releaseId'])
        self.assertTrue(f.deployment()['imported'])
        self.assertNotIn('reset',f.deployment())

    def test_other_computer_directed_to_registered_core(self):
        f=Fixture();f.key('down')
        self.assertIn('Unassign core',f.text())
        self.assertIn('Insert this disk into core #0',f.text())
        before=dict(f.files);f.key('enter');self.assertEqual(f.files,before)


class KeyboardInstallerTests(unittest.TestCase):
    def test_left_right_pages_up_down_focus_and_wrap(self):
        """Verify left right pages up down focus and wrap."""
        f=Fixture();self.assertIn('< Setup  1/6 >',f.text())
        f.key('right');self.assertIn('< Chambers  2/6 >',f.text());self.assertIn('> chamber-fl',f.text())
        f.key('down');self.assertIn('> chamber-fr',f.text())
        f.key('right');self.assertIn('< Thrust  3/6 >',f.text())
        f.key('left');self.assertIn('> chamber-fr',f.text())
        f.key('left',2);self.assertIn('< Assignments  6/6 >',f.text())
        f.key('right');self.assertIn('< Setup  1/6 >',f.text())

    def test_char_input_does_not_choose_or_confirm(self):
        f=Fixture();before=dict(f.files)
        f.event('char','A').event('char','chamber-fl')
        self.assertIn('< Setup',f.text());self.assertEqual(f.files,before)
        f.key('right').key('enter');self.assertIn('> NO',f.text())
        f.event('char','YES').key('enter')
        self.assertEqual(f.files,before);self.assertEqual(f.writes,[])

    def test_confirmation_defaults_no_and_right_cancels(self):
        f=Fixture();before=dict(f.files)
        f.key('right').key('enter')
        self.assertIn('Register computer',f.text());self.assertIn('> NO',f.text())
        f.key('left');self.assertIn('> YES',f.text())
        f.key('right').key('enter');self.assertIn('< Chambers',f.text());self.assertEqual(f.files,before)

    def test_enter_confirms_selected_role_and_real_bootstrap_install(self):
        """Verify enter confirms selected role and real bootstrap install."""
        f=Fixture();f.key('right').key('down').key('enter').yes()
        self.assertIn('Computer registered',f.text())
        self.assertEqual(f.deployment()['computers']['chamber_fr']['id'],27)
        self.assertEqual(json.loads(f.files['/amaryllis-install.json'])['role'],'chamber_fr')
        self.assertFalse(json.loads(f.files['/amaryllis-install.json'])['pending'])
        self.assertIn('/installer/commissioning.lua',f.files)
        self.assertEqual(f.labels[-1],f.roles['chamber_fr']['label'])
        f.key('enter');self.assertIn('Already assigned to #27.',f.text())

    def test_assigned_chamber_is_gray_inspectable_and_cannot_activate(self):
        """Verify assigned chamber is gray inspectable and cannot activate."""
        f=Fixture(assignments={'chamber_fl':9});before=dict(f.files)
        f.key('right')
        self.assertIn('Already assigned to #9.',f.text())
        frame=f.frame()
        self.assertEqual(frame['foreground'][6][3:17],'7'*14)
        f.key('enter')
        self.assertIn('< Chambers',f.text());self.assertNotIn('Register computer',f.text())
        self.assertEqual(f.files,before);self.assertEqual(f.writes,[])
        f.key('down').key('enter');self.assertIn('Assign chamber-fr',f.text())

    def test_all_assigned_auxiliary_groups_prevent_duplicate_registration(self):
        roles=['chamber_fl','primary_l','navigator','state']
        for page,role in zip([1,2,3,4],roles):
            f=Fixture(assignments={role:33});f.key('right',page)
            self.assertIn('Already assigned to #33.',f.text())
            before=dict(f.files);f.key('enter');self.assertEqual(f.files,before);self.assertEqual(f.writes,[])

    def test_merged_assignments_list_has_all_expected_roles_ids_and_placeholders(self):
        """Verify merged assignments list has all expected roles ids and placeholders."""
        f=Fixture(assignments={'chamber_fl':9,'state':1})
        f.key('left');self.assertIn('< Assignments  6/6 >',f.text())
        self.assertIn('core',f.text());self.assertIn('#0',f.text());self.assertIn('chamber-fl',f.text())
        seen=set()
        names=set(['core','state','bridge','hdg-l','hdg-r','hdg-m','chamber-fl','chamber-fr','chamber-bl','chamber-br',
                   'primary-l','primary-r','thrust-lb','thrust-rb','thrust-ls','thrust-rs'])
        for _ in range(16):
            text=f.text()
            for name in names:
                if name in text:seen.add(name)
            f.key('down')
        self.assertEqual(seen,names);self.assertIn(' - ',f.text())
        self.assertIn('state',f.text());self.assertIn('#1',f.text())

    def test_unassigned_computer_cannot_relabel_other_computers_from_assignments(self):
        f=Fixture(assignments={'chamber_fl':9});before=dict(f.files)
        f.key('left').key('down',5).key('enter')
        self.assertIn('No local assignment',f.text());self.assertEqual(f.files,before)

    def test_one_computer_correction_uses_assignment_screen_and_keeps_bootstrap_trust(self):
        """Verify one computer correction uses assignment screen and keeps bootstrap trust."""
        f=Fixture(assignments={'thrust-lb':27},local_role='thrust-lb')
        trust=f.files['/config.json']
        f.key('left').key('down',5).key('enter')
        self.assertIn('Save assignment correction',f.text());self.assertIn('thrust-lb -> chamber-fl',f.text())
        f.yes()
        self.assertIn('Assignment correction',f.text())
        self.assertEqual(f.deployment()['computers']['chamber_fl']['id'],27)
        self.assertNotIn('thrust-lb',f.deployment()['computers'])
        self.assertEqual(json.loads(f.files['/amaryllis-install.json'])['role'],'chamber_fl')
        self.assertEqual(f.files['/config.json'],trust)
        self.assertFalse(json.loads(f.files['/disk/role-repair.json'])['pending'])

    def test_swap_requires_both_computers_and_can_finish_from_merged_screen(self):
        """Verify swap requires both computers and can finish from merged screen."""
        f=Fixture(assignments={'thrust-lb':27,'chamber_fl':28},local_role='thrust-lb')
        f.key('left').key('down',5).key('enter')
        self.assertIn('#28: chamber-fl -> thrust-lb',f.text())
        f.yes()
        self.assertTrue(json.loads(f.files['/disk/role-repair.json'])['pending'])
        self.assertEqual(f.deployment()['computers']['thrust-lb']['id'],27)
        g=Fixture(identity=28,local_role='chamber_fl',disk=f.disk())
        g.key('left').key('enter')
        self.assertIn('Assignment correction',g.text());self.assertIn('Apply correction',g.text())
        g.key('enter').yes()
        self.assertFalse(json.loads(g.files['/disk/role-repair.json'])['pending'])
        self.assertEqual(g.deployment()['computers']['chamber_fl']['id'],27)
        self.assertEqual(g.deployment()['computers']['thrust-lb']['id'],28)

    def test_imported_and_installed_assignments_stay_locked(self):
        for imported,existing in [(True,{}),(False,{'/avionics/main.lua':'return true'})]:
            f=Fixture(assignments={'thrust-lb':27},local_role='thrust-lb',imported=imported,local_files=existing)
            before=dict(f.files);f.key('left').key('down',5).key('enter')
            self.assertIn('Correction unavailable',f.text());self.assertEqual(f.files,before)

    def test_pending_registration_on_same_computer_can_resume(self):
        f=Fixture(assignments={'chamber_fl':27},local_role='chamber_fl',pending=True)
        f.key('right');self.assertIn('Resume this computer',f.text())
        f.key('enter').yes()
        self.assertFalse(json.loads(f.files['/amaryllis-install.json'])['pending'])
        self.assertIn('/startup.lua',f.files)

    def test_new_core_install_through_keyboard_ui_preserves_propulsion_disabled(self):
        """Verify new core install through keyboard ui preserves propulsion disabled."""
        f=Fixture(identity=0)
        deployment=f.deployment();deployment['computers']={}
        f.files['/disk/deployment.json']=json.dumps(deployment)
        f.key('down').key('enter').yes()
        self.assertIn('Core installed',f.text())
        cfg=json.loads(f.files['/avionics/config.json'])
        self.assertEqual(cfg['computerId'],0);self.assertFalse(cfg['thrust']['enabled'])
        self.assertFalse(json.loads(f.files['/amaryllis-install.json'])['pending'])
        self.assertIn('/fleet.json',f.files)
        # An installer disk carries no web-only files: core draws its install screen in text.
        self.assertNotIn('/installer/progress_pixels.lua',f.files)

    def test_state_reader_can_be_installed_from_its_page(self):
        f=Fixture();f.key('right',4).key('enter').yes()
        self.assertEqual(f.deployment()['computers']['state']['id'],27)
        self.assertEqual(json.loads(f.files['/avionics/config.json'])['role'],'state')
        self.assertIn('/startup.lua',f.files)

    def test_interrupted_registration_is_resumable_from_the_same_gray_role_page(self):
        """Verify interrupted registration is resumable from the same gray role page."""
        f=Fixture();opened=f.lua.globals().fs.open;fail=[True]
        def fail_startup(path,mode):
            if path=='/startup.lua.amaryllis-tmp'and mode=='w'and fail[0]:
                fail[0]=False
                return None,'simulated write failure'
            return opened(path,mode)
        f.lua.globals().fs.open=fail_startup
        f.key('right').key('enter').yes()
        self.assertIn('Action unavailable',f.text())
        self.assertTrue(json.loads(f.files['/amaryllis-install.json'])['pending'])
        f.key('enter');self.assertIn('Resume this computer',f.text())
        f.key('enter').yes()
        self.assertFalse(json.loads(f.files['/amaryllis-install.json'])['pending'])
        self.assertIn('/startup.lua',f.files)

    def test_pending_swap_cannot_be_cancelled_or_imported_half_complete(self):
        """Verify pending swap cannot be cancelled or imported half complete."""
        f=Fixture(assignments={'thrust-lb':27,'chamber_fl':28},local_role='thrust-lb')
        f.key('left').key('down',5).key('enter').yes()
        f.key('enter').key('enter')
        self.assertIn('Apply correction on this computer',f.text())
        before=f.disk();f.key('down').key('enter').yes()
        self.assertIn('Action unavailable',f.text());self.assertEqual(f.disk(),before)
        f.key('enter').key('escape')
        self.assertIn('< Setup',f.text())
        f.key('down',3).key('enter').yes()
        self.assertIn('Action unavailable',f.text());self.assertEqual(f.disk(),before)

    def test_escape_cancels_confirmation_returns_setup_then_leaves(self):
        f=Fixture();before=dict(f.files)
        f.key('right').key('enter').key('escape')
        self.assertIn('< Chambers',f.text());f.key('escape');self.assertIn('< Setup',f.text())
        f.key('escape');self.assertEqual(f.lua.eval('coroutine.status(co)'),'dead')
        self.assertEqual(f.files,before)

    def test_no_core_explains_registration_block(self):
        f=Fixture()
        deployment=f.deployment();deployment['computers']={}
        f.files['/disk/deployment.json']=json.dumps(deployment)
        f.key('right');self.assertIn('Install core first.',f.text())
        before=dict(f.files);f.key('enter');self.assertEqual(f.files,before)

    def test_term_resize_keeps_selection_and_assignment_scroll(self):
        f=Fixture();f.key('left').key('down',14)
        before=dict(f.files);f.lua.globals().screen.width=40
        f.event('term_resize');self.assertIn('thrust-rs',f.text())
        frame=f.frame();self.assertTrue(all(len(row)==40 for row in frame['rows']))
        self.assertEqual(f.files,before)


# ======================================================================
# From test_disk_launcher: The installer disk's startup.lua runs setup.lua the way ComputerCraft runs programs.
# ======================================================================
import unittest

from lupa.lua52 import LuaRuntime

import project

# ComputerCraft gives each program its own environment holding shell and multishell; _G does not
# have them, and loadfile() without an environment argument loads into _G.
HARNESS = r"""
fs = {getDir = function(p) return p:match("^(.*)/") or "" end,
      combine = function(a, b) return a .. "/" .. b end}
printError = function(message) ERROR = message end
local real_load = load
loadfile = function(path, mode, env)
    assert(path == "disk/setup.lua", "unexpected path " .. tostring(path))
    return real_load(SETUP, "@" .. path, "t", env or _G)
end
SETUP = [[
local Setup = {}
function Setup.main(media)
    STARTED = {media = media, shell = shell ~= nil and shell.run("/startup.lua")}
end
return Setup
]]
local program_env = setmetatable({shell = {
    getRunningProgram = function() return "disk/startup.lua" end,
    run = function(path) RAN = path; return true end,
}}, {__index = _G})
PROGRAM_ENV = program_env
LAUNCH = function(source) return assert(real_load(source, "@disk/startup.lua", "t", program_env))() end
"""


class DiskLauncherTests(unittest.TestCase):
    def test_setup_receives_the_program_shell(self):
        lua = LuaRuntime(unpack_returned_tuples=True)
        lua.execute(HARNESS)
        lua.globals().LAUNCH((project.HOME / "assets/startup.lua").read_text(encoding="utf-8"))
        self.assertIsNone(lua.globals().ERROR)
        started = lua.globals().PROGRAM_ENV.STARTED or lua.globals().STARTED
        self.assertEqual(started.media, "disk")
        self.assertIs(started.shell, True, "setup.lua could not see shell")
        self.assertEqual(lua.globals().RAN, "/startup.lua")
        self.assertIsNone(lua.globals().shell, "the harness must not expose shell as a global")


# ======================================================================
# From test_disk_download: The web installer-disk downloader against a built media folder served as a fake web host.
# ======================================================================
from pathlib import Path
import json
import tempfile
import unittest

from lupa.lua52 import LuaRuntime
import project

ROOT = project.ROOT
b = project.builder_module()

# Minimal ComputerCraft surface: an in-memory filesystem, one disk drive mounted
# at /disk, http served from Python, scripted keyboard answers.
FAKES = r'''
local FILES,DIRS,OUT,ANSWERS,CAPACITY=...
local function norm(p) p=("/"..p):gsub("/+","/"):gsub("/$","");if p=="" then p="/" end;return p end
local function children(dir)
    local seen,list={},{};local prefix=dir=="/" and "/" or dir.."/"
    local function add(p) local rest=p:sub(#prefix+1);local name=rest:match("^[^/]+")
        if p:sub(1,#prefix)==prefix and name and not seen[name] then seen[name]=true;list[#list+1]=name end end
    for p in pairs(FILES) do add(p) end;for p in pairs(DIRS) do add(p) end
    table.sort(list);return list
end
fs={}
function fs.combine(a,b) return (norm(a.."/"..b):sub(2)) end
function fs.getDir(p) p=norm(p);return (p:match("^(.*)/[^/]*$") or ""):sub(2) end
function fs.exists(p) p=norm(p);return FILES[p]~=nil or DIRS[p]~=nil end
function fs.isDir(p) return DIRS[norm(p)]~=nil end
function fs.list(p) return children(norm(p)) end
function fs.makeDir(p) DIRS[norm(p)]=true end
function fs.getSize(p) return #(FILES[norm(p)] or "") end
local function used() local n=0;for p,d in pairs(FILES) do if p:sub(1,6)=="/disk/" then n=n+#d end end;return n end
function fs.getFreeSpace(p) return CAPACITY-used() end
function fs.delete(p) p=norm(p)
    for k in pairs(FILES) do if k==p or k:sub(1,#p+1)==p.."/" then FILES[k]=nil end end
    for k in pairs(DIRS) do if k==p or k:sub(1,#p+1)==p.."/" then DIRS[k]=nil end end
end
function fs.move(a,b) FILES[norm(b)]=FILES[norm(a)];FILES[norm(a)]=nil end
function fs.open(p,mode) p=norm(p)
    if mode:sub(1,1)=="r" then local d=FILES[p];if not d then return nil end
        return {readAll=function() return d end,close=function() end} end
    local parts={};return {write=function(s) parts[#parts+1]=s end,close=function() FILES[p]=table.concat(parts) end}
end
DIRS["/disk"]=true
peripheral={getNames=function() return {"left"} end,getType=function() return "drive" end}
local label
disk={hasData=function() return true end,getMountPath=function() return "disk" end,
    getLabel=function() return label end,setLabel=function(_,l) label=l end}
function print(...) local t={} for i=1,select("#",...) do t[#t+1]=tostring((select(i,...))) end;OUT(table.concat(t," ")) end
function write(s) OUT(tostring(s)) end
function printError(s) OUT("ERROR "..tostring(s)) end
function read() return ANSWERS() end
function sleep() end
'''


class DiskDownloadTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temp = tempfile.TemporaryDirectory(prefix="disk-download-", dir=ROOT / ".cache")
        out = Path(cls.temp.name)
        result, _ = b.build(ROOT, out)
        cls.media = result / "media"
        cls.index = json.loads((cls.media / "download.json").read_bytes())
        cls.script = (cls.media / "download.lua").read_bytes()

    @classmethod
    def tearDownClass(cls):
        cls.temp.cleanup()

    def run_download(self, disk=None, answers=(), capacity=10_000_000, corrupt=None, args=("ama/release",)):
        lua = LuaRuntime(unpack_returned_tuples=True, encoding=None)
        files = lua.table_from({("/disk/" + k).encode(): v for k, v in (disk or {}).items()})
        dirs = lua.table_from({})
        output, queue, requests = [], list(answers), []
        def serve(url):
            url = url.decode()
            requests.append(url)
            prefix = "https://raw.githubusercontent.com/ama/release/main/media/"
            path = self.media / url.removeprefix(prefix)
            if not url.startswith(prefix) or not path.is_file():
                return 404, b""
            data = path.read_bytes()
            if corrupt and url.endswith(corrupt):
                data = data[:-1] + b"?"
            return 200, data
        lua.execute(FAKES, files, dirs, lambda s: output.append(s.decode()), lambda: queue.pop(0).encode(), capacity)
        g = lua.globals()
        g.SERVE = serve
        lua.execute(rb'''
http={get=function(request)
    local code,data=SERVE(request.url)
    return {getResponseCode=function() return code end,readAll=function() return data end,close=function() end}
end}
local cjson={}
textutils={unserializeJSON=function(s) return PYJSON(s) end,serializeJSON=function(t) return '{"base":"'..t.base..'"}' end}
''')
        def pyjson(s):
            def conv(v):
                if isinstance(v, dict):
                    return lua.table_from({k.encode(): conv(x) for k, x in v.items()})
                if isinstance(v, list):
                    return lua.table_from([conv(x) for x in v])
                return v.encode() if isinstance(v, str) else v
            try:
                return conv(json.loads(s))
            except ValueError:
                return None
        g.PYJSON = pyjson
        chunk = lua.eval("function(src,...) return assert(load(src,'=download.lua'))(...) end")
        chunk(self.script, *[a.encode() for a in args])
        disk_after = {k.decode().removeprefix("/disk/"): v for k, v in files.items()}
        return disk_after, "\n".join(output), requests

    def expected(self):
        return {f["path"]: (self.media / f["path"]).read_bytes() for f in self.index["files"]}

    def assert_complete(self, disk):
        for path, data in self.expected().items():
            self.assertEqual(disk.get(path), data, path)

    def test_index_lists_every_media_file_with_startup_last(self):
        listed = [f["path"] for f in self.index["files"]]
        on_disk = sorted(p.relative_to(self.media).as_posix() for p in self.media.rglob("*") if p.is_file())
        self.assertEqual(sorted(listed + ["download.json", "loader.lua"]), on_disk)
        self.assertEqual(listed[-1], "startup.lua")
        self.assertTrue(all(p.startswith("objects/") for p in listed[:-len(b.DOWNLOAD_LAST)]))
        self.assertEqual(listed[-len(b.DOWNLOAD_LAST):], list(b.DOWNLOAD_LAST))

    def test_blank_disk_becomes_a_complete_installer_disk(self):
        disk, out, _ = self.run_download()
        self.assert_complete(disk)
        self.assertIn("Disk ready: " + self.index["releaseId"], out)
        self.assertIn("download-source.json", disk)
        self.assertNotIn("ERROR", out)

    def test_corrupt_download_never_leaves_a_bootable_disk(self):
        bad = next(f["path"] for f in self.index["files"] if f["path"].startswith("objects/"))
        disk, out, _ = self.run_download(corrupt=bad)
        self.assertIn("Checksum mismatch", out)
        self.assertNotIn("startup.lua", disk)

    def test_too_small_disk_is_refused_before_writing(self):
        disk, out, _ = self.run_download(capacity=100_000)
        self.assertIn("floppy_space_limit", out)
        self.assertEqual(disk, {})

    def test_other_files_are_kept_on_cancel(self):
        disk, out, _ = self.run_download({"notes.txt": b"keep"}, answers=["2"])
        self.assertEqual(disk, {"notes.txt": b"keep"})
        self.assertIn("Cancelled", out)

    def test_other_files_are_erased_when_chosen(self):
        disk, _, _ = self.run_download({"notes.txt": b"x"}, answers=["1"])
        self.assertNotIn("notes.txt", disk)
        self.assert_complete(disk)

    def test_same_release_repair_keeps_progress_and_fetches_only_damage(self):
        disk = dict(self.expected())
        damaged = next(p for p in disk if p.startswith("objects/"))
        disk[damaged] = b"broken"
        disk["deployment.json"] = b'{"progress":1}'
        after, out, requests = self.run_download(disk, answers=["1"])
        self.assertIn("keeps progress", out)
        self.assert_complete(after)
        self.assertEqual(after["deployment.json"], b'{"progress":1}')
        fetched = [r.rsplit("/media/", 1)[1] for r in requests]
        self.assertEqual(sorted(fetched), sorted(["download.json", damaged, "startup.lua"]))

    def test_same_release_replace_clears_progress(self):
        disk = dict(self.expected());disk["deployment.json"] = b"{}"
        after, out, _ = self.run_download(disk, answers=["2"])
        self.assertIn("clears progress", out)
        self.assertNotIn("deployment.json", after)
        self.assert_complete(after)

    def test_other_release_with_progress_explains_and_waits_for_choice(self):
        disk = {"release.json": b'{"releaseId":"amaryllis-old"}', "role-repair.json": b"{}", "startup.lua": b"old"}
        after, out, _ = self.run_download(disk, answers=["2"])
        self.assertIn("amaryllis-old", out)
        self.assertIn("cleared by a new release", out)
        self.assertEqual(after["startup.lua"], b"old")

    def test_saved_address_is_used_on_later_runs(self):
        first, _, _ = self.run_download()
        _, out, requests = self.run_download(first, answers=["1"], args=())
        self.assertTrue(requests[0].startswith("https://raw.githubusercontent.com/ama/release/main/media/"))
        self.assertIn("Nothing to download", out)


# ======================================================================
# From test_web_setup: Web install: core and other computers run web-setup.lua against a built release served as a fake web host.
# ======================================================================
from pathlib import Path
import json
import re
import tempfile
import unittest
import zlib

import project
from tests.test_builder import native_runtime, table, python_value

ROOT = project.ROOT
BASE = "https://raw.githubusercontent.com/ama/release/0123456789abcdef0123456789abcdef01234567/media/"
_TEMP = tempfile.TemporaryDirectory(prefix="web-setup-", dir=ROOT / ".cache")
_RESULT, _ = project.builder_module().build(ROOT, Path(_TEMP.name))
# The web release: media/ plus the web-only files, laid out as the release workflow publishes them.
WEB_MEDIA = project.builder_module().publish_web(_RESULT, Path(_TEMP.name) / "published")
# A second, newer release for web updates: the same source with one changed core
# file and one changed state reader file, so core and the state reader get new
# programs and a new release ID.
BASE2 = "https://raw.githubusercontent.com/ama/release/89abcdef0123456789abcdef0123456789abcdef/media/"
_SOURCE2 = Path(_TEMP.name) / "newer"
import shutil as _shutil
_shutil.copytree(ROOT / "source", _SOURCE2 / "source")
_shutil.copy2(ROOT / "VERSION", _SOURCE2 / "VERSION")
_STEAM_SEED = {"schemaVersion": 1, "roll": 12, "pitch": -6}
(_SOURCE2 / "source/calibration/avionics/data/steam-level-bias.json").write_text(
    json.dumps(_STEAM_SEED), encoding="utf-8")
for _name in ("mathx.lua", "state_update.lua"):
    _path = _SOURCE2 / "source/core/avionics" / _name
    _path.write_bytes(_path.read_bytes() + b"-- newer release\n")
(Path(_TEMP.name) / "out2").mkdir()
_RESULT2, _ = project.builder_module().build(_SOURCE2, Path(_TEMP.name) / "out2")
WEB_MEDIA2 = project.builder_module().publish_web(_RESULT2, Path(_TEMP.name) / "published2")
# Release 1 as published before update-recovery.lua existed: its index lacks that file.
BASE_OLD = "https://raw.githubusercontent.com/ama/release/fedcba9876543210fedcba9876543210fedcba98/media/"
WEB_MEDIA_OLD = Path(_TEMP.name) / "older-media"
_shutil.copytree(WEB_MEDIA, WEB_MEDIA_OLD)
(WEB_MEDIA_OLD / "update-recovery.lua").unlink()
_index = json.loads((WEB_MEDIA_OLD / "download.json").read_text())
_index["files"] = [f for f in _index["files"] if f["path"] != "update-recovery.lua"]
_index["web"] = [f for f in _index.get("web", []) if f["path"] != "update-recovery.lua"]
(WEB_MEDIA_OLD / "download.json").write_text(json.dumps(_index))
MEDIA_FOR = {BASE: WEB_MEDIA, BASE2: WEB_MEDIA2, BASE_OLD: WEB_MEDIA_OLD}
WEB_KEYS = {"one": 2, "two": 3, "three": 4, "r": 19, "u": 22, "y": 21, "n": 49, "q": 16, "up": 200, "down": 208, "enter": 28, "backspace": 14, "w": 17}
WEB_CHARS = {"one": "1", "two": "2", "three": "3", "w": "w", "r": "r", "u": "u", "y": "y", "n": "n", "q": "q"}
KEY_Z = 44  # the key marked Y on a QWERTZ keyboard reports the US-layout position of Z

ENVIRONMENT = r"""
term.clearLine=function() local x,y=term.getCursorPos();term.setCursorPos(1,y);term.write(string.rep(" ",screen.width));term.setCursorPos(x,y) end
CLOCK=0
os.clock=function() return CLOCK end
local queuedEvents={}
os.queueEvent=function(...) queuedEvents[#queuedEvents+1]=table.pack(...) end
local pull=os.pullEvent
os.pullEvent=function(filter)
    while true do
        local event
        if #queuedEvents>0 then event=table.remove(queuedEvents,1)
        else event=table.pack(coroutine.yield("INPUT")) end
        if event[1]=="terminate" then error("Terminated") end
        if not filter or event[1]==filter then return table.unpack(event,1,event.n) end
    end
end
os.reboot=function() REBOOTED=true;while true do coroutine.yield("REBOOT") end end
os.startTimer=function() return 1 end
os.cancelTimer=function() end
keys={one=2,two=3,three=4,r=19,u=22,y=21,n=49,q=16,up=200,down=208,enter=28,backspace=14,left=203,right=205,escape=1,numPadEnter=156}
colors={white=1,gray=128,cyan=512,yellow=16,red=16384,lime=32,black=32768}
peripheral={getNames=function() return {"top"} end,getType=function() return "modem" end}
rednet={open=function() end,
    send=function(to,message,protocol) NET_SEND(ID,to,message,protocol);return true end,
    broadcast=function(message,protocol) NET_SEND(ID,nil,message,protocol);return true end,
    receive=function(protocol,timeout)
        local sender,message=coroutine.yield("RECEIVE")
        if sender==nil then CLOCK=CLOCK+(timeout or 1) end
        return sender,message,protocol
    end}
http={get=function(request)
    local url=type(request)=="table" and request.url or request
    local code,data=SERVE(url)
    return {getResponseCode=function() return code end,readAll=function() return data end,close=function() end}
end}
"""


class Computer:
    """One computer running web-setup.lua. By default it runs the loader's copy for
    `base`; with boot=True it runs whatever its /startup.lua would run, with no
    arguments, as after a restart. With wired set to a list, peripheral.wrap
    returns a wired modem whose transmissions are appended to that list as
    (channel, reply channel, packet). prepare(computer), when given, runs
    before the program starts, to add drives or other environment."""
    def __init__(self, network, identity, files=None, base=BASE, boot=False, missing=(), wired=None, prepare=None,
                 command=None):
        self.network, self.id = network, identity
        self.missing = set(missing)  # URLs answered with HTTP 404
        self.lua, self.files = native_runtime(files or {})
        self.inbox, self.requests = [], []
        network[identity] = self
        g = self.lua.globals()
        self.lua.execute(TERMINAL)
        self.lua.execute(ENVIRONMENT)
        g.ID = identity
        g.os.getComputerID = lambda: identity
        self.labels = []
        g.os.setComputerLabel = self.labels.append
        g.os.getComputerLabel = lambda: self.labels[-1] if self.labels else None
        g.print = lambda *a: None
        g.printError = lambda *a: self.errors.append(" ".join(str(x) for x in a))
        self.errors = []
        g.textutils = self.lua.table_from({
            "unserializeJSON": lambda raw: self.decode(raw),
            "serializeJSON": lambda value: json.dumps(python_value(value), sort_keys=True, separators=(",", ":"))})
        g.SERVE = self.serve
        g.NET_SEND = self.send
        def delete(path):
            for name in [n for n in self.files if n == path or n.startswith(path.rstrip("/") + "/")]:
                self.files.pop(name)
        g.fs.delete = delete
        def move(source, target):
            # As in ComputerCraft: a file or a whole folder moves, and the target must not exist.
            prefix = source.rstrip("/")
            names = [n for n in self.files if n == prefix or n.startswith(prefix + "/")]
            if not names:
                raise RuntimeError(source + ": No such file")
            if any(n == target.rstrip("/") or n.startswith(target.rstrip("/") + "/") for n in self.files):
                raise RuntimeError(target + ": File exists")
            for name in names:
                self.files[target.rstrip("/") + name[len(prefix):]] = self.files.pop(name)
        g.fs.move = move
        if wired is not None:
            g.SENT = lambda channel, reply, packet: wired.append((channel, reply, python_value(packet)))
            self.lua.execute("""peripheral.wrap=function(name)
 return {isWireless=function() return false end,open=function() end,
  transmit=function(channel,reply,packet) SENT(channel,reply,packet) end}
end""")
        if prepare:
            prepare(self)
        if boot:
            startup = self.files["/startup.lua"]
            path = next(p for p in ("/installer/update/recovery.lua", "/installer/web-next/web-setup.lua",
                                    "/installer/web/web-setup.lua", "/amaryllis-web/web-setup.lua")
                        if p in startup and p in self.files)
            source = self.files[path]
        elif command == "panel-update":
            source = '''
local computerID,decode=os.getComputerID,textutils.unserializeJSON
os.getComputerID=function() return computerID() end
textutils.unserializeJSON=function(raw) return decode(raw) end
local file=assert(fs.open("/avionics/main.lua","r"))
local bundle=assert(load(file.readAll()))
file.close()
local console=bundle("__amaryllis_bundle_entry_v1","/avionics/common/console.lua")
console.start({"update"})
'''
        else:
            source = (MEDIA_FOR[base] / "web-setup.lua").read_bytes().decode("utf-8")
        g.SOURCE = source
        self.lua.execute('co=coroutine.create(function(...) UPDATE_RESULT=assert(load(SOURCE,"=web-setup.lua",nil,_ENV))(...) end)')
        self.state = self.resume(None) if boot else self.resume(base, command, g.REMOTE_UPDATE)

    def decode(self, raw):
        try:
            return table(self.lua, json.loads(raw))
        except ValueError:
            return None

    def serve(self, url):
        self.requests.append(url)
        if url in getattr(self, "missing", ()):
            return 404, ""
        for base, media in MEDIA_FOR.items():
            if url.startswith(base):
                path = media / url[len(base):]
                return (200, path.read_bytes().decode("utf-8")) if path.is_file() else (404, "")
        return 404, ""

    def send(self, sender, to, message, protocol):
        value = python_value(message)
        targets = [to] if to is not None else [n for n in self.network if n != sender]
        for target in targets:
            if target in self.network:
                self.network[target].inbox.append((sender, value, protocol))

    def resume(self, *args):
        result = self.lua.eval("function(...) return coroutine.resume(co,...) end")(*args)
        ok, value = (result if isinstance(result, tuple) else (result, None))[:2]
        assert ok, value
        assert not self.errors, self.errors
        return value or "DONE"

    def run(self, timeout=False):
        """Advance until the computer waits for input; a wait for a message times out only when allowed."""
        for _ in range(500):
            if self.state == "RECEIVE":
                if self.inbox:
                    sender, value, _ = self.inbox.pop(0)
                    self.state = self.resume(sender, table(self.lua, value))
                elif timeout:
                    self.state = self.resume(None);timeout = False
                else:
                    return self
            elif self.state == "INPUT" and self.inbox:
                sender, value, protocol = self.inbox.pop(0)
                self.state = self.resume("rednet_message", sender, table(self.lua, value), protocol)
            else:
                return self
        raise AssertionError("computer did not settle")

    def key(self, *names):
        """Press keys as ComputerCraft reports them: a "key" event, then a "char" event for printable keys."""
        for name in names:
            self.press(WEB_KEYS[name], WEB_CHARS.get(name))
        return self

    def press(self, code, char=None):
        """Send one physical key code and, when given, the character it typed."""
        assert self.state == "INPUT", self.state
        self.state = self.resume("key", code)
        if char is not None:
            assert self.state == "INPUT", self.state
            self.state = self.resume("char", char)
        settle(self.network)
        return self

    def json(self, path):
        return json.loads(self.files[path])

    def text(self):
        return "\n".join(python_value(self.lua.globals().screen)["rows"])


def settle(network):
    """Deliver messages until every computer is idle; a waiting receive times out only on a quiet network."""
    for _ in range(500):
        busy = False
        for computer in list(network.values()):
            before = (computer.state, len(computer.inbox), computer.lua.globals().CLOCK)
            computer.run()
            busy = busy or (computer.state, len(computer.inbox), computer.lua.globals().CLOCK) != before
        if busy:
            continue
        waiting = [c for c in network.values() if c.state == "RECEIVE"]
        if not waiting:
            return
        for computer in waiting:
            computer.run(timeout=True)
    raise AssertionError("network did not settle")


class WebSetupTests(unittest.TestCase):
    def core(self):
        network = {}
        core = Computer(network, 0)
        core.key("one", "y", "y")
        self.assertIn("1/16 registered", core.text())
        return network, core

    def test_letters_follow_the_typed_character_on_any_layout(self):
        network = {}
        core = Computer(network, 0)
        core.key("one")
        self.assertIn("Install core on computer #0? (y/n)", core.text())
        core.press(WEB_KEYS["y"], "z")  # QWERTZ: the key at the US Y position types z
        self.assertIn("Install core on computer #0? (y/n)", core.text())
        core.press(KEY_Z, "y")          # QWERTZ: the key marked Y reports keys.z and types y
        self.assertIn("Make #0 fleet Core?", core.text())
        self.assertNotIn("/amaryllis-install.json", core.files)
        core.key("n")
        self.assertNotIn("/startup.lua", core.files)
        core.key("one", "y", "y")
        self.assertIn("1/16 registered", core.text())

    def test_core_installs_from_the_web_and_opens_registration(self):
        _, core = self.core()
        release = core.json("/installer/web/release.json")
        self.assertEqual(release["version"], (ROOT / "VERSION").read_text().strip())
        self.assertIn("Amaryllis v" + release["version"], core.text())
        journal = core.json("/amaryllis-install.json")
        self.assertEqual((journal["role"], journal["id"], journal["pending"]), ("core", 0, False))
        self.assertEqual(core.json("/installer/web/source.json")["base"], BASE)
        self.assertIn("/avionics/main.lua", core.files)
        path = "/avionics/data/hover-offset.json"
        expected = json.loads((ROOT / "source/calibration" / path.lstrip("/")).read_bytes())
        self.assertEqual(core.json(path), expected)
        self.assertNotIn("/avionics/data/level-bias.json", core.files)
        # The web-only pixel install screen comes with a web install.
        pixels = (HOME / "assets/install-pixels.lua").read_text(encoding="utf-8")
        self.assertEqual(core.files["/installer/progress_pixels.lua"], pixels)
        self.assertEqual(core.json("/installer/web/deployment.json")["computers"]["core"]["id"], 0)
        self.assertTrue(all(r.startswith(BASE) for r in core.requests))
        self.assertIn("/installer/web/web-setup.lua", core.files["/startup.lua"], "core boots into registration until import")
        self.assertIn("/installer/web/core-startup.lua", core.files)

    def test_web_setup_installs_fine_steam_calibration_when_published(self):
        core = Computer({}, 0, base=BASE2).key("one", "y", "y")
        self.assertIn("1/16 registered", core.text())
        self.assertEqual(core.json("/avionics/data/steam-level-bias.json"), _STEAM_SEED)
        self.assertNotIn("/avionics/data/level-bias.json", core.files)

    def test_core_screen_holds_steady_while_the_ship_transmits(self):
        _, core = self.core()
        core.lua.execute("""
DRAWS={clear=0,write=0}
local clear,write=term.clear,term.write
term.clear=function(...) DRAWS.clear=DRAWS.clear+1;return clear(...) end
term.write=function(...) DRAWS.write=DRAWS.write+1;return write(...) end
""")
        before = core.text()
        for _ in range(20):
            core.state = core.resume("modem_message", "top", 65533, 1, core.lua.table())
            core.state = core.resume("rednet_message", 7, core.lua.table(), "amaryllis.status")
            core.state = core.resume("timer", 1)
        draws = core.lua.globals().DRAWS
        self.assertEqual((draws.clear, draws.write), (0, 0), "traffic for other programs does not redraw the screen")
        self.assertEqual(core.text(), before)
        core.key("down")
        self.assertEqual(draws.clear, 0, "a redraw writes over the old screen")
        self.assertGreater(draws.write, 0)
        self.assertNotEqual(core.text(), before, "a key press still redraws")

    def test_computer_finds_core_registers_and_installs_its_receiver(self):
        network, core = self.core()
        node = Computer(network, 5)
        node.key("two")
        settle(network)
        self.assertIn("REGISTER #5 WITH CORE #0", node.text())
        self.assertIn("Amaryllis v" + (ROOT / "VERSION").read_text().strip(), node.text())
        node.key("enter", "y")  # first role in the list
        first = json.loads((WEB_MEDIA / "release.json").read_text())["roleOrder"][0]
        self.assertIn("Registered as " + first, node.text())
        node.key("enter")
        self.assertTrue(node.lua.globals().REBOOTED)
        self.assertEqual(core.json("/installer/web/deployment.json")["computers"][first]["id"], 5)
        self.assertEqual(node.json("/config.json")["boot_core_id"], 0)
        self.assertNotIn("core_id", node.json("/config.json"))
        self.assertEqual(node.json("/amaryllis-install.json")["role"], first)
        self.assertIn("/installer.lua", node.files)
        self.assertFalse(any(p.startswith("/amaryllis-web") for p in node.files))
        self.assertIn("#5 registered as " + first, core.text())

    def test_taken_role_is_refused_on_the_computer(self):
        network, core = self.core()
        Computer(network, 5).key("two").key("enter", "y", "enter")
        other = Computer(network, 6)
        other.key("two", "enter")
        self.assertIn("Role taken", other.text())

    def test_registered_computer_moves_to_another_role_before_import(self):
        network, core = self.core()
        order = json.loads((WEB_MEDIA / "release.json").read_text())["roleOrder"]
        first = Computer(network, 5).key("two").key("enter", "y", "enter")
        again = Computer(network, 5, dict(first.files))
        again.key("two", "down", "enter", "y")
        self.assertIn("Role changed", again.text())
        computers = core.json("/installer/web/deployment.json")["computers"]
        self.assertNotIn(order[0], computers)
        self.assertEqual(computers[order[1]]["id"], 5)
        self.assertEqual(again.json("/amaryllis-install.json")["role"], order[1])

    def test_core_imports_once_every_role_is_registered(self):
        network, core = self.core()
        order = json.loads((WEB_MEDIA / "release.json").read_text())["roleOrder"]
        for number, _ in enumerate(order):
            Computer(network, 10 + number).key("two").key(*(["down"] * number), "enter", "y", "enter")
        self.assertIn("16/16 registered", core.text())
        core.key("enter", "y")
        self.assertIn("Assignments imported", core.text())
        core.key("enter")
        self.assertTrue(core.lua.globals().REBOOTED)
        self.assertNotIn("web-setup", core.files["/startup.lua"], "core's own startup is back after import")
        self.assertNotIn("/installer/web/core-startup.lua", core.files)
        fleet = core.json("/fleet.json")["computers"]
        self.assertEqual({r: fleet[r]["id"] for r in order}, {r: 10 + n for n, r in enumerate(order)})

    def test_core_rerun_continues_registration_on_its_pinned_release(self):
        network, core = self.core()
        again = Computer({}, 0, dict(core.files))
        self.assertIn("1/16 registered", again.text())


class WebUndoTests(unittest.TestCase):
    def registered(self):
        network = {}
        core = Computer(network, 0).key("one", "y", "y")
        order = json.loads((WEB_MEDIA / "release.json").read_text())["roleOrder"]
        nodes = [Computer(network, 10 + n).key("two").key(*(["down"] * n), "enter", "y", "enter") for n in range(len(order))]
        return network, core, nodes, order

    def test_reset_after_import_clears_assignments_and_computers_keep_their_programs(self):
        network, core, nodes, order = self.registered()
        core.key("enter", "y", "enter")
        rerun = Computer(network, 0, dict(core.files))
        rerun.key("r", "y")
        self.assertIn("Resetting installation", rerun.text())
        rerun.key("enter")
        self.assertIn("web-setup", rerun.files["/startup.lua"], "core restarts into registration")
        network.pop(0)
        booted = Computer(network, 0, dict(rerun.files))
        state = booted.json("/installer/web/deployment.json")
        self.assertEqual(list(state["computers"]), ["core"])
        self.assertEqual(state["reset"]["previous"][order[0]]["id"], 10)
        self.assertNotIn("/installer/web/reset-pending.json", booted.files)
        again = Computer(network, 10, dict(nodes[0].files))
        again.key("two", "enter", "y")
        self.assertIn("Existing programs and settings kept", again.text())
        self.assertEqual(booted.json("/installer/web/deployment.json")["computers"][order[0]]["id"], 10)

    def test_uninstall_core_before_import_removes_its_files(self):
        network = {}
        core = Computer(network, 0).key("one", "y", "y", "u", "y")
        self.assertIn("Core uninstalled", core.text())
        self.assertEqual([p for p in core.files if not p.startswith("/rom")], [])

    def test_uninstall_is_refused_after_import(self):
        network, core, _, _ = self.registered()
        core.key("enter", "y", "enter")
        rerun = Computer(network, 0, dict(core.files)).key("u")
        self.assertIn("Reset installation (R) before uninstalling core", rerun.text())
        self.assertIn("/avionics/main.lua", rerun.files)

    def test_computer_removes_its_registration_and_core_clears_the_role(self):
        network, core = {}, None
        core = Computer(network, 0).key("one", "y", "y")
        node = Computer(network, 5).key("two").key("enter", "y", "enter")
        first = json.loads((WEB_MEDIA / "release.json").read_text())["roleOrder"][0]
        network.pop(5)
        rerun = Computer(network, 5, dict(node.files))
        self.assertIn("3  Remove this computer's registration (" + first + ")", rerun.text())
        rerun.key("three", "y")
        self.assertIn("Registration removed", rerun.text())
        self.assertFalse(any(p in rerun.files for p in ("/startup.lua", "/config.json", "/amaryllis-install.json", "/installer.lua")))
        self.assertNotIn(first, core.json("/installer/web/deployment.json")["computers"])

    def test_registered_computer_restarts_without_a_key(self):
        network = {}
        Computer(network, 0).key("one", "y", "y")
        node = Computer(network, 5).key("two").key("enter", "y")
        self.assertIn("Restarting in 3 s", node.text())
        for _ in range(3):
            self.assertFalse(node.lua.globals().REBOOTED)
            node.state = node.resume("timer", 1)
        self.assertTrue(node.lua.globals().REBOOTED)

    def test_removal_before_the_package_arrives_clears_the_avionics_folder(self):
        network = {}
        Computer(network, 0).key("one", "y", "y")
        node = Computer(network, 5).key("two").key("enter", "y", "enter")
        files = dict(node.files)
        files["/avionics/common/console.lua"] = "-- partly copied package"
        network.pop(5)
        rerun = Computer(network, 5, files).key("three", "y")
        self.assertFalse(any(p.startswith("/avionics") for p in rerun.files))

    def test_empty_avionics_folder_counts_as_a_fresh_computer(self):
        # The wireless installer creates /avionics before the package arrives; a
        # registration removed before then can leave the folder with nothing in it.
        network = {}
        core = Computer(network, 0).key("one", "y", "y")
        node = Computer(network, 5)
        node.lua.execute("""
local exists,isDir,list=fs.exists,fs.isDir,fs.list
local function empty(p) return p=="/avionics" or p=="/avionics/data" end
fs.exists=function(p) return empty(p) or exists(p) end
fs.isDir=function(p) return empty(p) or isDir(p) end
fs.list=function(p)
 if p=="/avionics" and not exists(p) then return {"data"} end
 if p=="/avionics/data" and not exists(p) then return {} end
 return list(p)
end""")
        node.key("two").key("enter", "y", "enter")
        self.assertIn("Registered as", node.text())
        first = RELEASE1["roleOrder"][0]
        self.assertEqual(core.json("/installer/web/deployment.json")["computers"][first]["id"], 5)
        self.assertFalse(json.loads(node.files["/amaryllis-install.json"])["pending"])

    def test_state_reader_registration_can_be_removed(self):
        network = {}
        core = Computer(network, 0).key("one", "y", "y")
        order = json.loads((WEB_MEDIA / "release.json").read_text())["roleOrder"]
        state = Computer(network, 7).key("two").key(*(["down"] * order.index("state")), "enter", "y", "enter")
        self.assertIn("/avionics/config.json", state.files)
        network.pop(7)
        rerun = Computer(network, 7, dict(state.files)).key("three", "y")
        self.assertFalse(any(p.startswith("/avionics") for p in rerun.files))
        self.assertNotIn("state", core.json("/installer/web/deployment.json")["computers"])


RELEASE1 = json.loads((WEB_MEDIA / "release.json").read_text())
RELEASE2 = json.loads((WEB_MEDIA2 / "release.json").read_text())
INTENT_RUNNING = json.dumps({"schemaVersion": 1, "previous": {},
                             "sections": {"systemsIntent": {"schemaVersion": 1, "active": True}}})


UPDATE_STUB = 'assert(loadfile("/installer/update/recovery.lua",nil,_ENV))(...)\n'
UPDATE_RECORD = "/installer/update/record.json"
# What a computer running the update launcher adds to the web setup environment:
# term.redirect and window.create as ComputerCraft runs them (a hidden window
# draws nowhere), os.pullEventRaw, and stand-ins for core's bundled program,
# which the launcher starts once during VERIFYING BOOT.
UPDATE_ENV = r"""
local native={}
for k,v in pairs(term) do native[k]=v end
local current=native
local function apply(target)
    for k in pairs(native) do term[k]=target[k] or native[k] end
end
term.current=function() return current end
term.redirect=function(target)
    local previous=current
    current=target
    apply(target)
    return previous
end
window={create=function(parent,x,y,w,h,visible)
    local hidden={}
    for k in pairs(native) do hidden[k]=function() end end
    hidden.getSize=function() return w,h end
    hidden.getCursorPos=function() return 1,1 end
    hidden.isColour=function() return true end
    return hidden
end}
os.pullEventRaw=os.pullEvent
colors.lightGray=256
-- Windows builds of Lua 5.2 (and the CI runner) hold a "%d" argument in a 32-bit long.
local format=string.format
string.format=function(pattern,...)
    local args=table.pack(...)
    local index=0
    for spec in pattern:gmatch("%%[-+ #0]*%d*%.?%d*([%a%%])") do
        if spec~="%" then
            index=index+1
            local value=args[index]
            if (spec=="d" or spec=="i") and type(value)=="number" and math.abs(value)>=2^31 then
                error("bad argument #"..(index+1).." to 'format' (not a number in proper range)",2)
            end
        end
    end
    return format(pattern,...)
end
local realLoadfile=loadfile
loadfile=function(path,...)
    if path=="/avionics/main.lua" and CORE_PROGRAM then return CORE_PROGRAM end
    return realLoadfile(path,...)
end
os.epoch=function() return 1764547200000 end
"""
CORE_PROGRAMS = {
    # Core's runtime publishes itself as this core with a valid identity, then runs on.
    "starts": 'CORE_PROGRAM=function() term.clear();term.setCursorPos(1,1);term.write("CORE SCREEN");'
              'os.__amaryllisRuntime={running=true,coreID=ID,identityValid=true};'
              'while true do os.pullEvent("never_happens") end end',
    "fails": 'CORE_PROGRAM=function() error("bundle failed to load",0) end',
}


class Drive:
    """One disk drive with a disk in it: ComputerCraft's disk ID, mount path and label,
    and the disk's capacity in bytes."""
    def __init__(self, name="left", id=5, mount="/disk", label=None, capacity=4_500_000):
        self.name, self.id, self.mount, self.label, self.capacity = name, id, mount, label, capacity


def cc_cost(text):
    """Space ComputerCraft charges for one file: its size, at least 500 bytes."""
    return max(len(text.encode("utf-8")), 500)


def attach(drives=(), core_capacity=4_000_000, program="starts"):
    """Prepare hook for Computer: mount the drives, enforce core's and each disk's
    capacity on every write (a write past it raises "Out of space", as in
    ComputerCraft), and install the update launcher's environment."""
    def prepare(computer):
        lua, files = computer.lua, computer.files
        g = lua.globals()
        lua.execute(UPDATE_ENV)
        lua.execute(CORE_PROGRAMS[program])
        by_name = {d.name: d for d in drives}
        def mount_of(path):
            return next((d for d in drives if path == d.mount or path.startswith(d.mount + "/")), None)
        def used(drive):
            return sum(cc_cost(v) for p, v in files.items() if mount_of(p) is drive)
        def capacity(drive):
            return drive.capacity if drive else core_capacity
        read_open = g.fs.open
        def open_file(path, mode):
            if mode not in ("w", "wb"):
                return read_open(path, mode)
            drive = mount_of(path)
            files[path] = ""
            def write(data):
                grown = files[path] + data
                if used(drive) - cc_cost(files[path]) + cc_cost(grown) > capacity(drive):
                    raise IOError("Out of space")
                files[path] = grown
            return lua.table_from({"write": write, "close": lambda: None})
        g.fs.open = open_file
        g.fs.getFreeSpace = lambda path: capacity(mount_of(path)) - used(mount_of(path))
        names = ["top"] + [d.name for d in drives]
        g.peripheral.getNames = lambda: table(lua, names)
        g.peripheral.getType = lambda name: "drive" if name in by_name else "modem"
        def set_label(name, value):
            by_name[name].label = value
        g.disk = lua.table_from({
            "getMountPath": lambda n: by_name[n].mount if n in by_name else None,
            "getID": lambda n: by_name[n].id if n in by_name else None,
            "getLabel": lambda n: by_name[n].label if n in by_name else None,
            "setLabel": set_label})
    return prepare


def on_disk(files, mount="/disk"):
    """The files on one disk, keyed by their full path."""
    return {p: v for p, v in files.items() if p.startswith(mount + "/")}


def on_core(files, mount="/disk"):
    """Core's own files: every file outside the disk's mount."""
    return {p: v for p, v in files.items() if not p.startswith(mount + "/")}


def program_files(files):
    """Core's files that an update replaces, restores or leaves alone, without the update's own records."""
    return {p: v for p, v in on_core(files).items() if not p.startswith("/installer/update")}


class WebUpdateTests(unittest.TestCase):
    """Core updates an installed ship from a newer web release through an update disk,
    keeping its assignments, settings and learning."""

    def imported(self, store=True, store_matches=True):
        """Install core and all 15 other computers from release 1, import, and give
        core a changed setting, an older config (one setting missing) and learned
        calibration, so the update has something to keep and something to add.
        With store, core also holds release 1's package store
        (/installer/local-library), as a local update leaves it: about 1.4 MB, so
        core's 4 MB drive is filled as on the ship. With store_matches=False
        the store's catalog belongs to another library."""
        network = {}
        core = Computer(network, 0).key("one", "y", "y")
        order = RELEASE1["roleOrder"]
        nodes = {}
        for n, role in enumerate(order):
            node = Computer(network, 10 + n).key("two").key(*(["down"] * n), "enter", "y", "enter")
            nodes[role] = node
        core.key("enter", "y", "enter")
        config = core.json("/avionics/config.json")
        config["cockpit"]["fine_heading_degrees"] = 3
        config["thrust"]["enabled"] = True
        del config["altitude_control"]["altitude_ceiling"]
        core.files["/avionics/config.json"] = json.dumps(config)
        core.files["/avionics/data/hover-offset.json"] = json.dumps({"schemaVersion": 1, "bandBlocks": 20,
                                                                     "bands": {"200": {"offset": 0.01, "samples": 9}}})
        if store:
            library = core.files["/installer/library.json"]
            for entry in json.loads(library)["files"]:
                core.files["/installer/local-library/objects/" + entry["object"]] = \
                    (WEB_MEDIA / "objects" / entry["object"]).read_bytes().decode("utf-8")
            core.files["/installer/local-library/catalog.json"] = library if store_matches else library + " "
        network.pop(0)
        return network, core, nodes, order

    def start(self, network, files, drives, missing=(), core_capacity=4_000_000):
        """Run the loader on core and choose W: update; returns the computer after preparation."""
        rerun = Computer(network, 0, dict(files), base=BASE2, missing=missing,
                         prepare=attach(drives, core_capacity))
        self.assertIn("W: update to v" + RELEASE2["version"] + " (id " + RELEASE2["releaseId"][len("amaryllis-"):] + ")",
                      rerun.text())
        rerun.key("w", "y")
        return rerun

    def boot(self, network, files, drives=(), program="starts", core_capacity=4_000_000, **options):
        """Restart core with the given files and drives; returns the booted computer."""
        network.pop(0, None)
        return Computer(network, 0, dict(files), boot=True, prepare=attach(drives, core_capacity, program), **options)

    def prepared(self, drive=None, **imported):
        """Install, import and prepare an update on a blank disk; returns network, core's
        files before the update and the files after preparation (core and disk)."""
        network, core, _, _ = self.imported(**imported)
        drive = drive or Drive()
        started = self.start(network, core.files, [drive])
        self.assertIn("CORE UPDATE READY", started.text())
        started.key("enter")
        self.assertTrue(started.lua.globals().REBOOTED)
        network.pop(0)
        return network, dict(core.files), dict(started.files), drive

    def record(self, files):
        return json.loads(files[UPDATE_RECORD])

    def until_complete(self, network, files, drive, disk_at_completion=True, core_capacity=4_000_000, **options):
        """Boot through APPLYING and VERIFYING BOOT, then COMPLETE; returns the final computer."""
        applied = self.boot(network, files, [drive], core_capacity=core_capacity)
        self.assertTrue(applied.lua.globals().REBOOTED, applied.text())
        self.assertEqual(self.record(applied.files)["phase"], "VERIFYING_BOOT")
        verified = self.boot(network, applied.files, [drive], core_capacity=core_capacity)
        self.assertTrue(verified.lua.globals().REBOOTED, verified.text())
        self.assertIn("+ Core identity valid: #0 core", verified.text())
        self.assertNotIn("CORE SCREEN", verified.text(), "core's own screens draw into a hidden window")
        self.assertEqual(self.record(verified.files)["phase"], "COMPLETE")
        files = verified.files if disk_at_completion else on_core(verified.files)
        done = self.boot(network, files, [drive] if disk_at_completion else [], core_capacity=core_capacity, **options)
        self.assertIn("UPDATE COMPLETE: SAFE TO REMOVE DISK", done.text())
        for _ in range(5):
            done.state = done.resume("timer", 1)
        self.assertTrue(done.lua.globals().REBOOTED, "core restarts into its programs without a key")
        return done

    def test_releases_differ(self):
        self.assertNotEqual(RELEASE1["releaseId"], RELEASE2["releaseId"])

    def test_preparation_stages_both_sets_and_leaves_core_s_programs_in_place(self):
        network, before, files, drive = self.prepared()
        self.assertEqual(drive.label, "amaryllis-update", "a blank disk is labelled for the update")
        record = self.record(files)
        self.assertEqual((record["phase"], record["disk"]["id"], record["from"], record["releaseId"]),
                         ("READY", 5, RELEASE1["releaseId"], RELEASE2["releaseId"]))
        transaction = json.loads(files["/disk/amaryllis-update/transaction.json"])
        self.assertEqual((transaction["transaction"], transaction["coreID"]), (record["transaction"], 0))
        core_main = next(e for e in RELEASE2["core"] if e["path"] == "/avionics/main.lua")
        staged = files["/disk/amaryllis-update/new/avionics/main.lua"]
        self.assertEqual(len(staged.encode("utf-8")), core_main["bytes"])
        self.assertEqual(f"{zlib.adler32(staged.encode()):08X}", core_main["adler32"])
        self.assertEqual(files["/disk/amaryllis-update/old/avionics/main.lua"], before["/avionics/main.lua"])
        self.assertEqual(files["/disk/amaryllis-update/old/avionics/config.json"], before["/avionics/config.json"])
        self.assertEqual(files["/disk/amaryllis-update/old/amaryllis-install.json"], before["/amaryllis-install.json"])
        self.assertEqual(files["/disk/amaryllis-update/old/startup.lua"], before["/startup.lua"])
        # Only core's update entry changed on core: its programs and package store are untouched.
        self.assertEqual(files["/startup.lua"], UPDATE_STUB)
        self.assertEqual(files["/installer/update/previous-startup.lua"], before["/startup.lua"])
        self.assertEqual(files["/installer/update/recovery.lua"],
                         (WEB_MEDIA2 / "update-recovery.lua").read_bytes().decode("utf-8"))
        changed = {p for p in set(before) | set(on_core(files)) if before.get(p) != files.get(p)}
        self.assertEqual({p for p in changed if not p.startswith("/installer/update/")}, {"/startup.lua"})
        # Only the core payload and its records go to the disk: no other role's packages.
        self.assertFalse(any("/packages/" in p or "/local-library/" in p for p in on_disk(files)))

    def test_update_through_the_disk_keeps_settings_calibration_and_assignments(self):
        network, before, files, drive = self.prepared()
        # Core's drive is as full as on the ship: an in-place update would need room for a second main.lua.
        free = 4_000_000 - sum(cc_cost(v) for v in on_core(before).values())
        self.assertLess(free, len(before["/avionics/main.lua"]))
        applied = self.boot(network, files, [drive])
        self.assertTrue(applied.lua.globals().REBOOTED)
        core_main = next(e for e in RELEASE2["core"] if e["path"] == "/avionics/main.lua")
        self.assertEqual(len(applied.files["/avionics/main.lua"].encode("utf-8")), core_main["bytes"])
        self.assertEqual(applied.files["/startup.lua"], UPDATE_STUB, "recovery stays active through the first restart")
        done = self.until_complete(network, files, drive)
        final = done.files
        self.assertEqual(final["/startup.lua"], (WEB_MEDIA2 / "objects" / next(
            e for e in RELEASE2["core"] if e["path"] == "/startup.lua")["object"]).read_bytes().decode("utf-8"))
        self.assertFalse(any(p.startswith("/installer/update") for p in final))
        self.assertEqual(on_disk(final), {}, "the disk's update folder is removed")
        self.assertEqual(drive.label, "amaryllis-update", "the disk keeps its label for the next update")
        journal = done.json("/amaryllis-install.json")
        self.assertEqual((journal["role"], journal["releaseId"], journal["pending"]), ("core", RELEASE2["releaseId"], False))
        self.assertEqual(done.json("/installer/web/source.json"), {"base": BASE2, "releaseId": RELEASE2["releaseId"]})
        state = done.json("/installer/web/deployment.json")
        previous = json.loads(before["/installer/web/deployment.json"])
        self.assertEqual((state["releaseId"], state["computers"], state["imported"], state["releaseHistory"]),
                         (RELEASE2["releaseId"], previous["computers"], True, [RELEASE1["releaseId"]]))
        self.assertEqual(final["/installer/library.json"], (WEB_MEDIA2 / "library.json").read_bytes().decode("utf-8"))
        # The update installs the web-only pixel install screen with core's programs.
        self.assertEqual(final["/installer/progress_pixels.lua"],
                         (HOME / "assets/install-pixels.lua").read_text(encoding="utf-8"))
        config = done.json("/avionics/config.json")
        self.assertEqual(config["cockpit"]["fine_heading_degrees"], 3, "a stored setting is kept")
        self.assertTrue(config["thrust"]["enabled"], "the propulsion state is kept")
        self.assertEqual(config["altitude_control"]["altitude_ceiling"], 280, "a missing setting gets its default")
        self.assertEqual(config["computerId"], 0)
        self.assertEqual(done.json("/avionics/data/hover-offset.json")["bands"]["200"]["samples"], 9,
                         "learned calibration is kept")
        for path in ("/fleet.json", "/avionics/data/hover-offset.json"):
            self.assertEqual(final[path], before[path])
        # The still-matching store is retired only after the web library has been verified.
        self.assertFalse(any(p.startswith("/installer/local-library/") for p in final))
        self.assertIn("web release", done.text())
        self.assertIn("Package store removed", done.text())

    def test_matching_local_store_survives_an_incomplete_web_library(self):
        network, _, files, drive = self.prepared()
        applied = self.boot(network, files, [drive])
        catalog = json.loads(files["/installer/library.json"])
        largest = max(catalog["files"], key=lambda entry: entry["bytes"])
        failed = self.boot(network, applied.files, [drive], missing={BASE2 + "objects/" + largest["object"]})
        for _ in range(10):
            if "PACKAGES UNAVAILABLE" in failed.text():
                break
            failed.state = failed.resume("timer", 1)
        self.assertIn("PACKAGES UNAVAILABLE", failed.text())
        self.assertIn("/installer/local-library/catalog.json", failed.files)
        self.assertEqual(self.record(failed.files)["phase"], "VERIFYING_BOOT")

    def test_fleet_repair_checks_web_before_removing_store_or_queueing_roles(self):
        network, core, _, _ = self.imported()
        catalog = json.loads(core.files["/installer/library.json"])
        expected_objects = {entry["object"] for entry in catalog["files"]}
        for unavailable in (False, True):
            with self.subTest(unavailable=unavailable):
                lua, files = native_runtime(dict(core.files))
                g = lua.globals()
                g.REPAIR = (ROOT / "source/core/installer/fleet_repair.lua").read_text(encoding="utf-8")
                g.MEDIA_SOURCE = (HOME / "assets/core-media.lua").read_text(encoding="utf-8")
                g.SERVER = (ROOT / "source/core/installer/server.lua").read_text(encoding="utf-8")
                g.CORE_ID = core.id
                g.textutils = lua.table_from(
                    {"unserializeJSON": lambda text: table(lua, json.loads(text))})
                requested = set()

                def get(request):
                    url = request["url"]
                    name = url.rsplit("/", 1)[-1]
                    requested.add(name)
                    data = None if unavailable else (WEB_MEDIA / "objects" / name).read_bytes().decode("utf-8")
                    return lua.table_from({"getResponseCode": lambda: 200 if data is not None else 404,
                                           "readAll": lambda: data or "", "close": lambda: None})

                g.http = lua.table_from({"get": get})
                # Match ComputerCraft's recursive deletion of a store folder.
                def delete(path):
                    for key in list(files):
                        if key == path or key.startswith(path + "/"):
                            files.pop(key)
                g.fs.delete = delete
                result = lua.execute(r'''
package.preload["installer.server"]=assert(load(SERVER))
package.preload["installer.media"]=assert(load(MEDIA_SOURCE))
os.getComputerID=function() return CORE_ID end
os.clock=function() return 1 end
os.startTimer=function() return 1 end
os.cancelTimer=function() end
os.__amaryllisRuntime={coreID=CORE_ID,identityValid=true,publishedAt=1,
    snapshot={systemsStartup={active=false}}}
peripheral={};disk={};sleep=function() end;print=function() end
os.pullEvent=function() return "char","y" end
os.pullEventRaw=function()
    local repair=os.__amaryllisFleetRepair
    local count=0
    for _ in pairs(repair.pending) do count=count+1 end
    QUEUED=count
    return "char","q"
end
local issue
printError=function(text) issue=text end
assert(load(REPAIR))().run()
return {queued=QUEUED,issue=issue,active=os.__amaryllisFleetRepair~=nil}
''')
                self.assertFalse(result["active"])
                if unavailable:
                    self.assertIsNone(result["queued"])
                    self.assertIn("Package download failed", result["issue"])
                    self.assertIn("/installer/local-library/catalog.json", files)
                else:
                    self.assertEqual(result["queued"], 14)
                    self.assertEqual(requested, expected_objects)
                    self.assertFalse(any(path.startswith("/installer/local-library/") for path in files))

    def test_completion_and_package_service_run_with_the_disk_removed(self):
        network, before, files, drive = self.prepared(store_matches=False)
        done = self.until_complete(network, files, drive, disk_at_completion=False)
        final = done.files
        self.assertFalse(any(p.startswith("/installer/local-library") for p in final),
                         "the store whose catalog differs from core's library is removed after the handover")
        self.assertIn("web release", done.text())
        self.assertNotEqual(final["/startup.lua"], UPDATE_STUB)
        # Core's package service (installer/media.lua) serves a role package with no disk attached.
        lua, _ = native_runtime({p: v for p, v in final.items()})
        g = lua.globals()
        g.SOURCE = (ROOT / "disk-builder/assets/core-media.lua").read_text(encoding="utf-8")
        def get(request):
            url = request["url"] if not isinstance(request, str) else request
            path = WEB_MEDIA2 / url[len(BASE2):]
            data = path.read_bytes().decode("utf-8") if url.startswith(BASE2) and path.is_file() else ""
            return lua.table_from({"getResponseCode": lambda: 200 if data else 404, "readAll": lambda: data, "close": lambda: None})
        g.HTTP = lua.table_from({"get": get})
        g.JSON = lua.table_from({"unserializeJSON": lambda raw: table(lua, json.loads(raw))})
        g.PERIPHERALS = lua.table_from({"getNames": lambda: table(lua, ["top"])})
        g.DISKS = lua.table_from({"getMountPath": lambda n: None, "getID": lambda n: None})
        entry = min(json.loads(final["/installer/library.json"])["files"], key=lambda e: e["bytes"])
        g.PATH = entry["path"]
        data = lua.execute(r"""
local Media=assert(load(SOURCE))()
local media=Media.new(fs,PERIPHERALS,DISKS,JSON,function() end,HTTP)
assert(media:refresh(),media.issue)
local h=assert(media.fs.open(PATH,"r"))
return h.readAll()""")
        self.assertEqual(data, (WEB_MEDIA2 / "objects" / entry["object"]).read_bytes().decode("utf-8"))

    def test_unrelated_files_on_a_labelled_disk_are_kept(self):
        drive = Drive(label="amaryllis-update")
        network, core, _, _ = self.imported()
        files = dict(core.files)
        files["/disk/notes.txt"] = "bring lava"
        started = self.start(network, files, [drive])
        self.assertIn("CORE UPDATE READY", started.text())
        started.key("enter")
        network.pop(0)
        done = self.until_complete(network, started.files, drive)
        self.assertEqual(on_disk(done.files), {"/disk/notes.txt": "bring lava"})

    def test_no_update_disk_means_no_update(self):
        network, core, _, _ = self.imported()
        for drives, reason in (([], "INSERT A BLANK DISK OR ONE LABELLED"),
                               ([Drive(), Drive("right", 6, "/disk2")], "SEVERAL BLANK DISKS"),
                               ([Drive(label="amaryllis-debug")], "INSERT A BLANK DISK OR ONE LABELLED")):
            files = dict(core.files)
            if drives and drives[0].label:
                files["/disk/amaryllis-logs/run.csv"] = "t"
            started = self.start(network, files, drives)
            self.assertIn("UPDATE NOT STARTED", started.text())
            self.assertIn(reason, started.text().replace("\n", " ").replace("  ", " "))
            self.assertEqual(started.files, files, "nothing is written")
            self.assertFalse(any(p.startswith("/installer/update") for p in started.files))
            network.pop(0)

    def test_too_little_space_on_the_disk_or_core_is_refused_before_writing(self):
        network, core, _, _ = self.imported()
        small = Drive(capacity=2_000_000)
        started = self.start(network, core.files, [small])
        self.assertIn("UPDATE NOT STARTED", started.text())
        self.assertIn("UPDATE DISK #5 NEEDS", started.text())
        self.assertEqual(started.files, core.files, "nothing is written to core or the disk")
        network.pop(0)
        files = dict(core.files)
        files["/installer/local-library/objects/filler"] = "x" * (4_000_000 - 8_000 -
                                                                  sum(cc_cost(v) for v in files.values()))
        full = self.start(network, files, [Drive()])
        self.assertIn("UPDATE NOT STARTED", full.text())
        self.assertIn("CORE NEEDS", full.text())
        self.assertEqual(full.files, files)

    def test_space_check_matches_what_the_drives_can_hold(self):
        """Both drives enforce their capacity on every write. A disk of exactly the
        reported size and a core given exactly the reported shortfall complete
        the whole update; one byte less on the disk is refused."""
        network, core, _, _ = self.imported()
        def number(pattern, computer):
            return int(re.search(pattern, computer.text().replace("\n", " ")).group(1))
        probe = self.start(network, core.files, [Drive(capacity=1_000_000)])
        need = number(r"NEEDS (\d+) BYTES", probe)
        network.pop(0)
        refused = self.start(network, core.files, [Drive(capacity=need - 1)])
        self.assertIn("UPDATE NOT STARTED", refused.text())
        network.pop(0)
        files = dict(core.files)
        files["/installer/local-library/objects/filler"] = "x" * (4_000_000 - 20_000 -
                                                                  sum(cc_cost(v) for v in files.values()))
        short = self.start(network, files, [Drive(capacity=need)])
        shortfall = number(r"CORE NEEDS (\d+) MORE", short)
        network.pop(0)
        capacity = 4_000_000 + shortfall
        drive = Drive(capacity=need)
        started = self.start(network, files, [drive], core_capacity=capacity)
        self.assertIn("CORE UPDATE READY", started.text())
        started.key("enter")
        network.pop(0)
        done = self.until_complete(network, started.files, drive, core_capacity=capacity)
        self.assertEqual(done.json("/amaryllis-install.json")["releaseId"], RELEASE2["releaseId"])

    def test_failed_download_leaves_core_and_the_disk_unchanged(self):
        network, core, _, _ = self.imported()
        main = next(e for e in RELEASE2["core"] if e["path"] == "/avionics/main.lua")
        started = self.start(network, core.files, [Drive()], missing={BASE2 + "objects/" + main["object"]})
        self.assertIn("UPDATE NOT STARTED", started.text())
        self.assertEqual(started.files, core.files)
        started.key("enter")
        self.assertIn("Update not started", started.text())
        self.assertIsNone(started.lua.globals().REBOOTED)

    def test_corrupt_core_object_reports_received_and_expected_values(self):
        network, core, _, _ = self.imported()
        main = next(e for e in RELEASE2["core"] if e["path"] == "/avionics/main.lua")
        def prepare(computer):
            attach([Drive()])(computer)
            computer.lua.execute("""
local objectURL=...
local get=http.get
http.get=function(request)
    if type(request)=="table" and request.url==objectURL then
        return {getResponseCode=function() return 200 end,
            readAll=function() return "bad" end, close=function() end}
    end
    return get(request)
end
""", BASE2 + "objects/" + main["object"])
        panel = Computer(network, 0, dict(core.files), base=BASE2, command="update", prepare=prepare)
        panel.key("y")
        self.assertIn("UPDATE NOT STARTED", panel.text())
        self.assertIn(f"Bytes: got 3, expected {main['bytes']}", panel.text())
        self.assertIn(f"Adler-32: got {zlib.adler32(b'bad'):08X}, expected {main['adler32']}", panel.text())
        self.assertEqual(panel.files, core.files)

    def test_cancel_before_replacement_keeps_the_installed_release(self):
        network, before, files, drive = self.prepared()
        # The disk is out at the restart: replacement cannot begin.
        stopped = self.boot(network, on_core(files))
        self.assertIn("CORE UPDATE STOPPED", stopped.text())
        self.assertIn("INSERT UPDATE DISK #5", stopped.text())
        self.assertIn("C: cancel", stopped.text())
        stopped.press(46, "c")
        stopped.press(21, "y")
        self.assertIn("UPDATE CANCELLED", stopped.text())
        self.assertEqual(program_files(stopped.files), on_core(before))
        self.assertFalse(any(p.startswith("/installer/update") for p in stopped.files))

    def test_swapped_disk_cannot_supply_the_update(self):
        network, before, files, drive = self.prepared()
        other = Drive(id=9, label="amaryllis-update")
        swapped = self.boot(network, {**on_core(files), **on_disk(files)}, [other])
        self.assertIn("INSERT UPDATE DISK #5", swapped.text())
        self.assertEqual(swapped.files["/avionics/main.lua"], before["/avionics/main.lua"])
        reused = dict(files)
        transaction = json.loads(reused["/disk/amaryllis-update/transaction.json"])
        transaction["transaction"] = "another"
        reused["/disk/amaryllis-update/transaction.json"] = json.dumps(transaction)
        again = self.boot(network, reused, [drive])
        self.assertIn("HOLDS ANOTHER TRANSACTION", again.text())
        self.assertEqual(again.files["/avionics/main.lua"], before["/avionics/main.lua"])

    def test_damaged_staged_file_stops_before_it_replaces_anything_and_restores(self):
        network, before, files, drive = self.prepared()
        path = "/disk/amaryllis-update/new/avionics/main.lua"
        files[path] = files[path][: len(files[path]) // 2]
        stopped = self.boot(network, files, [drive])
        self.assertIn("STAGED FILE DAMAGED: /avionics/main.lua", stopped.text())
        self.assertEqual(stopped.files["/avionics/main.lua"], before["/avionics/main.lua"])
        self.assertIn("R: restore", stopped.text())
        stopped.press(19, "r")
        stopped.press(21, "y")
        self.assertIn("PREVIOUS RELEASE RESTORED", stopped.text())
        self.assertEqual(program_files(stopped.files), on_core(before))

    def test_restart_during_replacement_resumes_and_finishes(self):
        network, before, files, drive = self.prepared()
        record = self.record(files)
        # Power is lost while main.lua is written: the steps before it are done and
        # recorded, and main.lua holds the first half of its new bytes.
        index = next(i for i, e in enumerate(record["files"]) if e["path"] == "/avionics/main.lua")
        for entry in record["files"][:index]:
            if entry.get("new"):
                files[entry["path"]] = files["/disk/amaryllis-update/new" + entry["path"]]
            else:
                files.pop(entry["path"], None)
        new_main = files["/disk/amaryllis-update/new/avionics/main.lua"]
        files["/avionics/main.lua"] = new_main[: len(new_main) // 2]
        record["phase"], record["applied"] = "APPLYING", index
        files[UPDATE_RECORD] = json.dumps(record)
        done = self.until_complete(network, files, drive)
        self.assertEqual(done.files["/avionics/main.lua"], new_main)
        self.assertEqual(done.json("/amaryllis-install.json")["releaseId"], RELEASE2["releaseId"])

    def test_failed_first_start_offers_restore_and_a_restart_during_restore_continues(self):
        network, before, files, drive = self.prepared()
        applied = self.boot(network, files, [drive])
        failed = self.boot(network, applied.files, [drive], program="fails")
        self.assertIn("CORE STOPPED: bundle failed to load", failed.text())
        self.assertIn("VERIFYING BOOT", failed.text())
        self.assertEqual(failed.files["/startup.lua"], UPDATE_STUB, "recovery stays core's startup")
        # Power is lost during the restore: the files before main.lua are back and
        # main.lua is a third written.
        files = dict(failed.files)
        record = self.record(files)
        index = next(i for i, e in enumerate(record["files"]) if e["path"] == "/avionics/main.lua")
        self.assertGreater(index, 0)
        for entry in record["files"][:index]:
            if entry.get("old"):
                files[entry["path"]] = files["/disk/amaryllis-update/old" + entry["path"]]
            else:
                files.pop(entry["path"], None)
        old_main = before["/avionics/main.lua"]
        files["/avionics/main.lua"] = old_main[: len(old_main) // 3]
        record["phase"], record["restored"] = "RESTORING", index
        files[UPDATE_RECORD] = json.dumps(record)
        restored = self.boot(network, files, [drive])
        self.assertIn("PREVIOUS RELEASE RESTORED", restored.text())
        self.assertEqual(program_files(restored.files), on_core(before))
        self.assertFalse(any(p.startswith("/installer/update") for p in restored.files))
        self.assertEqual(on_disk(restored.files), {})

    def test_restore_from_the_recovery_screen(self):
        network, before, files, drive = self.prepared()
        applied = self.boot(network, files, [drive])
        failed = self.boot(network, applied.files, [drive], program="fails")
        failed.press(19, "r")
        failed.press(21, "y")
        self.assertIn("PREVIOUS RELEASE RESTORED", failed.text())
        self.assertEqual(program_files(failed.files), on_core(before))

    def test_unreachable_packages_fail_the_first_start(self):
        network, before, files, drive = self.prepared(store_matches=False)
        applied = self.boot(network, files, [drive])
        objects = {BASE2 + "objects/" + e["object"] for e in json.loads(applied.files["/installer/library.json"])["files"]}
        failed = self.boot(network, applied.files, [drive], missing=objects)
        for _ in range(10):  # the download retries wait 1 and 2 seconds per address
            if "PACKAGES UNAVAILABLE" in failed.text():
                break
            failed.state = failed.resume("timer", 1)
        self.assertIn("PACKAGES UNAVAILABLE", failed.text())
        self.assertEqual(self.record(failed.files)["phase"], "VERIFYING_BOOT")

    def test_panel_update_command_confirms_and_prepares(self):
        """Core's panel (Tools > Update core) runs web setup with "update": the release
        comparison and confirmation, then the same preparation as W."""
        network, core, _, _ = self.imported()
        drive = Drive()
        rerun = Computer(network, 0, dict(core.files), base=BASE2, command="update", prepare=attach([drive]))
        self.assertIn("Newest     v" + RELEASE2["version"], rerun.text())
        self.assertIn("(y/n)", rerun.text())
        rerun.key("y")
        self.assertIn("CORE UPDATE READY", rerun.text())
        rerun.key("enter")
        self.assertTrue(rerun.lua.globals().REBOOTED)
        network.pop(0)
        same = Computer(network, 0, dict(core.files), base=BASE, command="update")
        self.assertIn("NO NEWER RELEASE", same.text())
        network.pop(0)
        core.files["/avionics/data/vessel-state.json"] = INTENT_RUNNING
        running = Computer(network, 0, dict(core.files), base=BASE2, command="update")
        self.assertIn("PAUSE or STOP SYSTEMS before updating core", running.text())
        self.assertNotIn(UPDATE_RECORD, running.files)

    def test_local_update_is_named_by_its_commit_and_offers_the_published_build(self):
        network, core, _, _ = self.imported()
        files = dict(core.files)
        journal = json.loads(files["/amaryllis-install.json"])
        journal.update(releaseId="amaryllis-0651f4271271",
                       source={"commit": "02aa07897f0741f8aa336119e21abf30c84a77eb", "dirty": False})
        files["/amaryllis-install.json"] = json.dumps(journal)
        local = Computer(network, 0, dict(files), base=BASE2)
        self.assertIn("Amaryllis main 02aa078 | CORE #0", local.text())
        self.assertIn("W: install published", local.text())
        network.pop(0)
        journal["releaseId"] = RELEASE2["releaseId"]
        files["/amaryllis-install.json"] = json.dumps(journal)
        current = Computer(network, 0, dict(files), base=BASE2, command="update")
        self.assertIn("Installed  main 02aa078", current.text())
        self.assertIn("Published  v" + RELEASE2["version"], current.text())
        self.assertIn("Install published build over local core? (y/n)", current.text())

    def test_local_build_can_return_to_its_original_web_release(self):
        network, core, _, _ = self.imported()
        files = dict(core.files)
        journal = json.loads(files["/amaryllis-install.json"])
        journal["releaseId"] = "amaryllis-f5265f456e65"
        files["/amaryllis-install.json"] = json.dumps(journal)
        files["/avionics/main.lua"] += "\n-- local build\n"
        drive = Drive()
        old_setup = 'error("remote web setup must not run from the panel")\n'
        index = json.loads((WEB_MEDIA / "download.json").read_bytes())
        entry = next(item for item in index["files"] if item["path"] == "web-setup.lua")
        entry.update(bytes=len(old_setup), adler32=f"{zlib.adler32(old_setup.encode()):08X}")

        def prepare(computer):
            attach([drive])(computer)

            def serve(url):
                if url == "https://api.github.com/repos/ama/release/commits/release":
                    return 200, BASE.split("/")[-3]
                if url == BASE + "download.json":
                    return 200, json.dumps(index)
                if url == BASE + "web-setup.lua":
                    return 200, old_setup
                return computer.serve(url)

            computer.lua.globals().SERVE = serve

        candidate = Computer(network, 0, files, command="panel-update", prepare=prepare)
        self.assertIn("Published  v" + RELEASE1["version"], candidate.text(), candidate.errors)
        candidate.key("y")
        self.assertIn("CORE UPDATE READY", candidate.text())
        candidate.key("enter")
        done = self.until_complete(network, candidate.files, drive)
        self.assertEqual(done.json("/amaryllis-install.json")["releaseId"], RELEASE1["releaseId"])
        self.assertEqual(done.json("/installer/web/source.json"), core.json("/installer/web/source.json"))
        self.assertEqual(done.files["/avionics/main.lua"], core.files["/avionics/main.lua"])
        self.assertEqual(done.files["/fleet.json"], files["/fleet.json"])
        self.assertEqual(done.json("/avionics/config.json")["cockpit"]["fine_heading_degrees"], 3)
        self.assertFalse(any(path.startswith("/installer/local-library/") for path in done.files))

    def test_failed_release_lookup_is_not_reported_as_current(self):
        network, core, _, _ = self.imported()
        rerun = Computer(network, 0, dict(core.files), base=BASE2, command="update",
                         missing={BASE2 + "download.json"})
        self.assertIn("RELEASE LOOKUP FAILED", rerun.text())
        self.assertIn("404", rerun.text())
        self.assertNotIn(UPDATE_RECORD, rerun.files)

    def test_console_keeps_the_update_tab_open_after_a_printed_failure(self):
        lua, _ = native_runtime({
            "/installer/web/source.json": json.dumps({"base": BASE, "releaseId": "x"}),
            "/installer/web_setup.lua": 'assert(select(2,...)=="update");printError("Amaryllis web setup: no modem")',
        })
        g = lua.globals()
        g.SOURCE = (ROOT / "source/library/packages/common/console.lua").read_text(encoding="utf-8")
        g.DECODE = lambda raw: table(lua, json.loads(raw))
        result = lua.execute(r"""
textutils={unserializeJSON=function(raw) return DECODE(raw) end}
local printed,waited={},false
print=function(text) printed[#printed+1]=tostring(text) end
printError=function(text) printed[#printed+1]="ERROR "..tostring(text) end
os.pullEvent=function(filter) waited=filter return filter end
http={get=function(request)
    assert(type(request)=="string" and request:find("api.github.com",1,true),"Panel downloaded updater code")
    return {readAll=function() return string.rep("a",40) end,close=function() end}
end}
local Console=assert(load(SOURCE))()
Console.runCoreUpdate()
return table.concat(printed,"|").."|waited:"..tostring(waited)""")
        self.assertIn("ERROR Amaryllis web setup: no modem", result)
        self.assertTrue(result.endswith("waited:key"), result)

    def test_core_pinned_to_a_release_before_the_update_disk_updates_through_it(self):
        network, core, _, _ = self.imported()
        files = dict(core.files)
        files["/installer/web/source.json"] = json.dumps({"base": BASE_OLD, "releaseId": RELEASE1["releaseId"]})
        files.pop("/installer/web/update-recovery.lua")
        started = self.start(network, files, [Drive()])
        self.assertIn("CORE UPDATE READY", started.text())

    def test_console_finds_the_newest_release_on_github(self):
        lua, _ = native_runtime({"/installer/web/source.json": json.dumps({"base": BASE, "releaseId": "x"})})
        g = lua.globals()
        g.SOURCE = (ROOT / "source/library/packages/common/console.lua").read_text(encoding="utf-8")
        g.DECODE = lambda raw: table(lua, json.loads(raw))
        lua.execute("textutils={unserializeJSON=function(raw) return DECODE(raw) end}")
        asked = []
        commit = "fedcba9876543210fedcba9876543210fedcba98"
        def get(url, headers=None):
            asked.append((url, python_value(headers)))
            return lua.table_from({"readAll": lambda: commit, "close": lambda: None})
        g.HTTP = lua.table_from({"get": get})
        base = lua.execute("local Console=assert(load(SOURCE))();return Console.newestReleaseBase(HTTP)")
        self.assertEqual(base, "https://raw.githubusercontent.com/ama/release/" + commit + "/media/")
        self.assertEqual(asked, [("https://api.github.com/repos/ama/release/commits/release",
                                  {"Accept": "application/vnd.github.sha"})])

    def test_update_is_refused_while_systems_run(self):
        network, core, _, _ = self.imported()
        core.files["/avionics/data/vessel-state.json"] = INTENT_RUNNING
        rerun = Computer(network, 0, dict(core.files), base=BASE2).key("w")
        self.assertIn("PAUSE or STOP SYSTEMS before updating core", rerun.text())
        self.assertNotIn("/installer/update/record.json", rerun.files)
        self.assertNotIn("recovery", rerun.files["/startup.lua"])

    def test_core_update_admits_only_a_fresh_verified_pause(self):
        network, core, _, _ = self.imported()
        state = json.loads(INTENT_RUNNING)
        state["sections"]["systemsIntent"]["paused"] = {"nodes": {}}
        core.files["/avionics/data/vessel-state.json"] = json.dumps(state)

        def prepare(verified, age):
            def setup(computer):
                attach([Drive()])(computer)
                computer.lua.execute(
                    "os.__amaryllisRuntime={running=true,identityValid=true,publishedAt=os.clock()-...,"
                    "snapshot={systemsStartup={phase='PAUSED',pauseVerified=" +
                    ("true" if verified else "false") + "}}}", age)
            return setup

        for verified, age in ((False, 0), (True, 3), (True, 0)):
            panel = Computer(network, 0, dict(core.files), base=BASE2, command="update",
                             prepare=prepare(verified, age))
            network.pop(0)
            if verified and age == 0:
                self.assertIn("(y/n)", panel.text())
                panel.key("y")
                self.assertIn("CORE UPDATE READY", panel.text())
            else:
                self.assertIn("PAUSE or STOP SYSTEMS before updating core", panel.text())

    def test_pocket_update_obeys_core_interlock_and_rechecks_management_access(self):
        network, core, _, _ = self.imported(store=False)

        def prepare(computer, revoke=False, release=RELEASE2["releaseId"]):
            attach([Drive()])(computer)
            computer.lua.execute("""
local release,revoke=...
local allowed=true
REMOTE_UPDATE={releaseId=release,authorized=function() return allowed end,report=function() end}
local serve=SERVE
SERVE=function(url)
    if revoke and url:find("/objects/",1,true) then allowed=false end
    return serve(url)
end
""", release, revoke)

        def run(command, running=False, **options):
            network.pop(0, None)
            files = dict(core.files)
            if running:
                files["/avionics/data/vessel-state.json"] = INTENT_RUNNING
            return Computer(network, 0, files, base=BASE2, command=command,
                            prepare=lambda computer: prepare(computer, **options))

        checked = run("remote-check", running=True)
        self.assertEqual(checked.lua.globals().UPDATE_RESULT.phase, "AVAILABLE")
        for options, reason in [
            ({"running": True}, "PAUSE or STOP SYSTEMS"),
            ({"release": "outdated"}, "PUBLISHED RELEASE CHANGED"),
            ({"revoke": True}, "REMOTE UPDATE AUTHORITY CHANGED"),
        ]:
            with self.subTest(options=options):
                refused = run("remote-install", **options)
                self.assertEqual(refused.lua.globals().UPDATE_RESULT.phase, "FAILED")
                self.assertIn(reason, refused.lua.globals().UPDATE_RESULT.reason)
                self.assertNotIn(UPDATE_RECORD, refused.files)
                self.assertEqual(refused.files["/startup.lua"], core.files["/startup.lua"])
        started = run("remote-install")
        self.assertTrue(started.lua.globals().REBOOTED)
        self.assertIn(UPDATE_RECORD, started.files)
        self.assertNotEqual(started.files["/startup.lua"], core.files["/startup.lua"])

    def test_disassembled_vessel_lifts_the_systems_lock(self):
        """A fresh DISASSEMBLED reading in core's published runtime snapshot lets W and the
        panel's Update core proceed while the saved systems intent still says running; a
        stale or assembled snapshot keeps the lock."""
        def runtime(state, age=0, running=True):
            def prepare(computer):
                attach([Drive()])(computer)
                computer.lua.execute(
                    "os.__amaryllisRuntime={running=%s,publishedAt=os.clock()-%s,snapshot={assembly={state='%s'}}}"
                    % ("true" if running else "false", age, state))
            return prepare
        network, core, _, _ = self.imported()
        core.files["/avionics/data/vessel-state.json"] = INTENT_RUNNING
        panel = Computer(network, 0, dict(core.files), base=BASE2, command="update", prepare=runtime("DISASSEMBLED"))
        self.assertNotIn("PAUSE or STOP SYSTEMS before updating core", panel.text())
        self.assertIn("(y/n)", panel.text())
        panel.key("y")
        self.assertIn("CORE UPDATE READY", panel.text())
        network.pop(0)
        w = Computer(network, 0, dict(core.files), base=BASE2, prepare=runtime("DISASSEMBLED")).key("w")
        self.assertNotIn("PAUSE or STOP SYSTEMS before updating core", w.text())
        self.assertIn("(y/n)", w.text())
        for name, prepare in (("assembled", runtime("ASSEMBLED")), ("stale", runtime("DISASSEMBLED", age=3)),
                              ("stopped", runtime("DISASSEMBLED", running=False))):
            network.pop(0)
            held = Computer(network, 0, dict(core.files), base=BASE2, command="update", prepare=prepare)
            self.assertIn("PAUSE or STOP SYSTEMS before updating core", held.text(), name)
            self.assertNotIn(UPDATE_RECORD, held.files, name)

    def test_update_rechecks_the_systems_lock_while_it_can_still_cancel(self):
        network, core, _, _ = self.imported()
        files = dict(core.files)
        files["/avionics/data/vessel-state.json"] = INTENT_RUNNING

        def prepare(computer):
            attach([Drive()])(computer)
            computer.lua.execute('''
os.__amaryllisRuntime={running=true,publishedAt=os.clock(),snapshot={assembly={state="DISASSEMBLED"}}}
function lockNow() os.__amaryllisRuntime.snapshot.assembly.state="ASSEMBLED" end
''')

        hooks = {
            "confirmation": 'os.__amaryllisRuntime.publishedAt=os.clock()-3',
            "download": '''
local get=http.get
http.get=function(request)
    local response=get(request)
    lockNow()
    return response
end
''',
            "staging": '''
local open=fs.open
fs.open=function(path,mode)
    if mode:find("w",1,true) and path:find("/amaryllis-update/new/",1,true) then lockNow() end
    return open(path,mode)
end
''',
        }
        for stage in (*hooks, "reboot"):
            with self.subTest(stage=stage):
                network.pop(0, None)
                candidate = Computer(network, 0, dict(files), base=BASE2, command="update", prepare=prepare)
                self.assertIn("(y/n)", candidate.text())
                if stage in hooks:
                    candidate.lua.execute(hooks[stage])
                    candidate.key("y")
                else:
                    candidate.key("y")
                    self.assertIn("CORE UPDATE READY", candidate.text())
                    candidate.lua.execute("lockNow()")
                    candidate.key("enter")
                self.assertIn("PAUSE or STOP SYSTEMS before updating core", candidate.text())
                self.assertFalse(candidate.lua.globals().REBOOTED)
                self.assertNotIn(UPDATE_RECORD, candidate.files)
                self.assertEqual(program_files(candidate.files), on_core(files))

    def test_no_update_is_offered_on_core_s_own_release(self):
        network, core, _, _ = self.imported()
        rerun = Computer(network, 0, dict(core.files))
        self.assertNotIn("W: update", rerun.text())

    def test_loader_during_an_open_update_leaves_it_to_the_launcher(self):
        network, before, files, drive = self.prepared()
        rerun = Computer(network, 0, dict(files), base=BASE2, prepare=attach([drive]))
        self.assertIn("CORE UPDATE IN PROGRESS", rerun.text())
        self.assertEqual(rerun.files, files)
        # A record left by a preparation that never handed over is removed.
        network.pop(0)
        stale = dict(files)
        stale["/startup.lua"] = before["/startup.lua"]
        again = Computer(network, 0, stale, base=BASE2, prepare=attach([drive]))
        self.assertIn("W: update to", again.text())
        self.assertFalse(any(p.startswith("/installer/update") for p in again.files))

    def test_interrupted_folder_swap_of_an_earlier_update_is_completed(self):
        network, before, files, drive = self.prepared()
        done = self.until_complete(network, files, drive)
        # An earlier release's web setup stopped between its two folder moves: the new
        # release sits in web-next, the old folder is gone and its update record is there.
        files = dict(done.files)
        for path in [p for p in files if p.startswith("/installer/web/")]:
            files["/installer/web-next/" + path[len("/installer/web/"):]] = files.pop(path)
        files["/installer/web-update.json"] = json.dumps({"base": BASE2, "releaseId": RELEASE2["releaseId"]})
        files["/installer/web-update-startup.lua"] = files["/startup.lua"]
        files["/startup.lua"] = 'local p="/installer/web-next/web-setup.lua"\nassert(loadfile(p,nil,_ENV))()\n'
        network.pop(0)
        resumed = Computer(network, 0, files, boot=True)
        self.assertIn("Core updated to " + RELEASE2["releaseId"], resumed.text())
        self.assertEqual(resumed.json("/installer/web/source.json")["releaseId"], RELEASE2["releaseId"])
        self.assertFalse(any(p.startswith("/installer/web-next") for p in resumed.files))
        self.assertFalse(any(r.startswith(BASE2 + "objects/") for r in resumed.requests), "no second download")

    def test_state_reader_is_asked_over_the_wired_modem(self):
        network, before, files, drive = self.prepared()
        applied = self.boot(network, files, [drive])
        verified = self.boot(network, applied.files, [drive])
        sent = []
        closing = self.boot(network, verified.files, [drive], wired=sent)
        self.assertEqual(closing.state, "INPUT")
        state_id = closing.json("/installer/web/deployment.json")["computers"]["state"]["id"]
        channel, reply, packet = sent[0]
        self.assertEqual((channel, reply), (45131, 45130))
        self.assertEqual({k: packet[k] for k in ("protocol", "kind", "sender", "target", "base", "releaseId")},
                         {"protocol": "amaryllis.state.v1", "kind": "state_update", "sender": 0,
                          "target": state_id, "base": BASE2, "releaseId": RELEASE2["releaseId"]})
        ack = table(closing.lua, {"protocol": "amaryllis.state.v1", "kind": "state_update_ack", "sender": state_id,
                                  "target": 0, "releaseId": RELEASE2["releaseId"], "ok": True})
        closing.state = closing.resume("modem_message", "back", 45130, 45131, ack)
        self.assertIn("UPDATE COMPLETE: SAFE TO REMOVE DISK", closing.text())
        self.assertIn("is updating itself", closing.text())

    def test_state_reader_updates_itself_and_keeps_its_settings(self):
        network, core, nodes, _ = self.imported()
        reader = nodes["state"]
        files = dict(reader.files)
        before = json.loads(files["/avionics/config.json"])
        # What avionics/state_update.lua stages before it restarts.
        files["/amaryllis-web/web-setup.lua"] = (WEB_MEDIA2 / "web-setup.lua").read_bytes().decode("utf-8")
        files["/amaryllis-web/update.json"] = json.dumps({"base": BASE2, "releaseId": RELEASE2["releaseId"], "coreID": 0})
        files["/amaryllis-web/state-startup.lua"] = files["/startup.lua"]
        files["/startup.lua"] = 'assert(loadfile("/amaryllis-web/web-setup.lua",nil,_ENV))()\n'
        network.pop(reader.id)
        sent = []
        marker = json.loads(files["/amaryllis-web/update.json"])
        marker["repairToken"] = "repair-1"
        files["/amaryllis-web/update.json"] = json.dumps(marker)
        updated = Computer(network, reader.id, files, boot=True, wired=sent)
        self.assertIn("State reader updated", updated.text())
        self.assertEqual(sent, [(45130, 45131, {"protocol": "amaryllis.state.v1", "kind": "state_update_result",
                         "sender": reader.id, "target": 0, "releaseId": RELEASE2["releaseId"],
                         "repairToken": "repair-1", "ok": True})])
        for _ in range(3):
            updated.state = updated.resume("timer", 1)
        self.assertTrue(updated.lua.globals().REBOOTED, "the state reader restarts without a key")
        self.assertEqual(updated.json("/amaryllis-install.json")["releaseId"], RELEASE2["releaseId"])
        config = updated.json("/avionics/config.json")
        # The update keeps the state reader's identity and writes it under app_core_id.
        self.assertEqual((config["computerId"], config["app_core_id"]),
                         (before["computerId"], before.get("app_core_id", before.get("coreId"))))
        entry = next(e for e in RELEASE2["state"] if e["path"] == "/avionics/main.lua")
        self.assertEqual(len(updated.files["/avionics/main.lua"]), entry["bytes"])
        self.assertNotIn("web-setup", updated.files["/startup.lua"])
        self.assertFalse(any(p.startswith("/amaryllis-web") for p in updated.files))

    def test_failed_state_update_returns_to_its_programs(self):
        network, core, nodes, _ = self.imported()
        reader = nodes["state"]
        files = dict(reader.files)
        own_startup = files["/startup.lua"]
        files["/amaryllis-web/web-setup.lua"] = (WEB_MEDIA2 / "web-setup.lua").read_bytes().decode("utf-8")
        files["/amaryllis-web/update.json"] = json.dumps({"base": BASE2, "releaseId": RELEASE2["releaseId"], "coreID": 0})
        files["/amaryllis-web/state-startup.lua"] = own_startup
        files["/startup.lua"] = 'assert(loadfile("/amaryllis-web/web-setup.lua",nil,_ENV))()\n'
        network.pop(reader.id)
        failed = Computer(network, reader.id, files, boot=True, missing={BASE2 + "release.json"})
        self.assertIn("keeps its current programs", failed.text())
        self.assertEqual(failed.files["/startup.lua"], own_startup)
        self.assertFalse(any(p.startswith("/amaryllis-web") for p in failed.files))

    def test_computer_from_the_earlier_release_keeps_its_programs_after_a_reset(self):
        network, core, nodes, order = self.imported()
        drive = Drive()
        started = self.start(network, core.files, [drive])
        started.key("enter")
        network.pop(0)
        done = self.until_complete(network, started.files, drive)
        network.pop(0)
        rerun = Computer(network, 0, on_core(done.files), base=BASE2).key("r", "y", "enter")
        network.pop(0)
        Computer(network, 0, dict(rerun.files), boot=True)
        first = nodes[order[0]]
        network.pop(first.id)
        again = Computer(network, first.id, dict(first.files), base=BASE2)
        again.key("two", "enter", "y")
        self.assertIn("Existing programs and settings kept", again.text())


class StateUpdateModuleTests(unittest.TestCase):
    """avionics/state_update.lua checks core's request and stages the state reader's update."""

    def run_stage(self, packet, missing=()):
        lua, files = native_runtime({"/startup.lua": "own startup"})
        def get(request):
            url = request["url"]
            for base, media in MEDIA_FOR.items():
                if url.startswith(base) and url not in missing:
                    path = media / url[len(base):]
                    if path.is_file():
                        data = path.read_bytes().decode("utf-8")
                        return lua.table_from({"getResponseCode": lambda: 200, "readAll": lambda: data, "close": lambda: None})
            return lua.table_from({"getResponseCode": lambda: 404, "readAll": lambda: "", "close": lambda: None})
        g = lua.globals()
        g.HTTP = lua.table_from({"get": get})
        g.JSON = lua.table_from({"unserializeJSON": lambda raw: table(lua, json.loads(raw)),
                                 "serializeJSON": lambda value: json.dumps(python_value(value))})
        g.IDENTITY_SOURCE=(ROOT/'source/library/packages/common/app-identity.lua').read_text(encoding='utf-8')
        lua.execute("package.preload['avionics.app_identity']=assert(load(IDENTITY_SOURCE))")
        g.SOURCE = (ROOT / "source/core/avionics/state_update.lua").read_text(encoding="utf-8")
        g.PACKET = table(lua, packet)
        ack, restart = lua.execute(r"""
local StateUpdate=assert(load(SOURCE))()
local ack,restart=StateUpdate.handle(PACKET,{coreID=0,computerID=7},{fs=fs,http=HTTP,textutils=JSON})
return ack,restart""")
        return (python_value(ack) if ack is not None else None), restart, files

    def test_bundled_state_reader_stages_its_update(self):
        # On the state reader /startup.lua is one of the bundle's own files, which
        # the bundle's fs refuses to move or rewrite.
        b = project.builder_module()
        entry = b"return {StateUpdate=require('avionics.state_update'),fs=fs}"
        sources = {"/avionics/app_identity.lua": (ROOT / "source/library/packages/common/app-identity.lua").read_bytes(),
                   "/avionics/state_update.lua": (ROOT / "source/core/avionics/state_update.lua").read_bytes(),
                   "/startup.lua": b"own startup", "/avionics/main.lua": entry}
        bundle = b.bundling.pack(sources, (b.HOME / "assets/runtime-loader.lua").read_bytes(),
                                 role="state-update-test", entry="/avionics/main.lua")
        lua, files = native_runtime({"/startup.lua": "own startup"})
        g = lua.globals()
        def get(request):
            path = WEB_MEDIA2 / request["url"][len(BASE2):]
            data = path.read_bytes().decode("utf-8")
            return lua.table_from({"getResponseCode": lambda: 200, "readAll": lambda: data, "close": lambda: None})
        g.HTTP = lua.table_from({"get": get})
        g.JSON = lua.table_from({"unserializeJSON": lambda raw: table(lua, json.loads(raw)),
                                 "serializeJSON": lambda value: json.dumps(python_value(value))})
        g.PACKET = table(lua, self.packet())
        ack, restart, refused = lua.execute(r"""
local bundled=assert(load(...))()
local StateUpdate=bundled.StateUpdate
local ok,issue=pcall(StateUpdate.handle,PACKET,{coreID=0,computerID=7},{fs=bundled.fs,http=HTTP,textutils=JSON})
local refused=not ok and tostring(issue):find("Bundled source is read only",1,true)~=nil
local ack,restart=StateUpdate.handle(PACKET,{coreID=0,computerID=7},{fs=StateUpdate.physicalFS(),http=HTTP,textutils=JSON})
return ack,restart,refused""", bundle.decode("utf-8"))
        self.assertTrue(refused, "the bundle's own fs refuses to move /startup.lua")
        self.assertTrue(python_value(ack)["ok"], python_value(ack))
        self.assertTrue(restart)
        self.assertEqual(files["/amaryllis-web/state-startup.lua"], "own startup")
        self.assertIn("/amaryllis-web/web-setup.lua", files["/startup.lua"])

    def packet(self, **changes):
        value = {"protocol": "amaryllis.state.v1", "kind": "state_update", "sender": 0, "target": 7,
                 "base": BASE2, "releaseId": RELEASE2["releaseId"]}
        value.update(changes)
        return value

    def test_repair_token_survives_the_reader_restart(self):
        ack, restart, files = self.run_stage(self.packet(repairToken="repair-1"))
        self.assertTrue(restart)
        self.assertEqual(ack["repairToken"], "repair-1")
        self.assertEqual(json.loads(files["/amaryllis-web/update.json"])["repairToken"], "repair-1")

    def test_request_from_core_stages_the_update(self):
        ack, restart, files = self.run_stage(self.packet())
        self.assertTrue(restart)
        self.assertEqual(ack, {"protocol": "amaryllis.state.v1", "kind": "state_update_ack", "sender": 7,
                               "target": 0, "releaseId": RELEASE2["releaseId"], "ok": True})
        self.assertEqual(files["/amaryllis-web/web-setup.lua"], (WEB_MEDIA2 / "web-setup.lua").read_bytes().decode("utf-8"))
        self.assertEqual(json.loads(files["/amaryllis-web/update.json"]),
                         {"base": BASE2, "releaseId": RELEASE2["releaseId"], "coreID": 0})
        self.assertEqual(files["/amaryllis-web/state-startup.lua"], "own startup")
        self.assertIn("/amaryllis-web/web-setup.lua", files["/startup.lua"])

    def test_requests_not_from_core_are_ignored(self):
        for changes in ({"sender": 3}, {"target": 8}, {"kind": "state_context"},
                        {"base": "https://example.com/release/media/"},
                        {"base": "https://raw.githubusercontent.com/ama/release/main/media/"}):
            ack, restart, files = self.run_stage(self.packet(**changes))
            self.assertIsNone(ack, changes)
            self.assertFalse(restart)
            self.assertEqual(files["/startup.lua"], "own startup")

    def test_failed_download_is_reported_and_changes_nothing(self):
        ack, restart, files = self.run_stage(self.packet(), missing={BASE2 + "web-setup.lua"})
        self.assertFalse(restart)
        self.assertFalse(ack["ok"])
        self.assertIn("HTTP 404", ack["error"])
        self.assertEqual(files["/startup.lua"], "own startup")
        self.assertFalse(any(p.startswith("/amaryllis-web") for p in files))

    def test_wrong_release_is_refused(self):
        ack, restart, _ = self.run_stage(self.packet(releaseId="amaryllis-other"))
        self.assertFalse(restart)
        self.assertIn("release index names", ack["error"])


class CoreWebMediaTests(unittest.TestCase):
    def test_local_library_serves_without_web_and_rejects_changed_objects(self):
        raw_catalog = (WEB_MEDIA / "library.json").read_bytes().decode("utf-8")
        catalog = json.loads(raw_catalog)
        physical = {"/installer/library.json": raw_catalog,
                    "/installer/local-library/catalog.json": raw_catalog,
                    "/installer/web/source.json": json.dumps({"base": BASE})}
        for entry in catalog["files"]:
            physical["/installer/local-library/objects/" + entry["object"]] = (
                WEB_MEDIA / "objects" / entry["object"]).read_bytes().decode("utf-8")
        lua, files = native_runtime(physical)
        lua.globals().SOURCE = (ROOT / "disk-builder/assets/core-media.lua").read_text(encoding="utf-8")
        lua.globals().JSON = lua.table_from({"unserializeJSON": lambda value: table(lua, json.loads(value))})
        media = lua.execute("""
local Media=assert(load(SOURCE))()
local unavailable={getNames=function()error('unexpected disk access')end}
local noHTTP={get=function()error('unexpected HTTP access')end}
local media=Media.new(fs,unavailable,{},JSON,function()end,noHTTP)
assert(media:refresh())
return media
""")
        for entry in catalog["files"]:
            handle = media.fs.open(entry["path"], "r")
            self.assertEqual(handle.readAll(), physical["/installer/local-library/objects/" + entry["object"]])
            handle.close()
        entry = catalog["files"][0]
        files["/installer/local-library/objects/" + entry["object"]] += "changed"
        rejected = media.fs.open(entry["path"], "r")
        self.assertIsNone(rejected[0])
        files["/installer/local-library/catalog.json"] = "changed"
        self.assertFalse(media.refresh(media))

    def test_core_serves_packages_from_its_web_release(self):
        lua, files = native_runtime({
            "/installer/library.json": (WEB_MEDIA / "library.json").read_bytes().decode("utf-8"),
            "/installer/web/source.json": json.dumps({"base": BASE}),
        })
        catalog = json.loads((WEB_MEDIA / "library.json").read_text())
        entry = catalog["files"][0]
        served = []
        def get(request):
            url = request["url"]
            served.append(url)
            data = (WEB_MEDIA / url[len(BASE):]).read_bytes().decode("utf-8")
            return lua.table_from({"getResponseCode": lambda: 200, "readAll": lambda: data, "close": lambda: None})
        lua.globals().HTTP = lua.table_from({"get": get})
        lua.globals().SOURCE = (ROOT / "disk-builder/assets/core-media.lua").read_text(encoding="utf-8")
        lua.globals().JSON = lua.table_from({"unserializeJSON": lambda raw: table(lua, json.loads(raw))})
        data = lua.execute(r'''
local Media=assert(load(SOURCE))()
local media=Media.new(fs,{getNames=function() return {} end},{},JSON,function() end,HTTP)
assert(media:refresh(),"web media is available")
local h=assert(media.fs.open(...,"r"))
return h.readAll()
''', entry["path"])
        self.assertEqual(data, (WEB_MEDIA / ("objects/" + entry["object"])).read_bytes().decode("utf-8"))
        self.assertEqual(served, [BASE + "objects/" + entry["object"]])

    def run_flaky_download(self, failures):
        lua, files = native_runtime({
            "/installer/library.json": (WEB_MEDIA / "library.json").read_bytes().decode("utf-8"),
            "/installer/web/source.json": json.dumps({"base": BASE}),
        })
        entry = json.loads((WEB_MEDIA / "library.json").read_text())["files"][0]
        lua.globals().BODY = lambda url: (WEB_MEDIA / url[len(BASE):]).read_bytes().decode("utf-8")
        lua.globals().SOURCE = (ROOT / "disk-builder/assets/core-media.lua").read_text(encoding="utf-8")
        lua.globals().JSON = lua.table_from({"unserializeJSON": lambda raw: table(lua, json.loads(raw))})
        result = lua.execute(r'''
local path,failures=...
local calls,closed,waits=0,0,{}
local HTTP={get=function(request)
  calls=calls+1
  if calls<=failures then
    return nil,"Timed out",{close=function() closed=closed+1 end}
  end
  local data=BODY(request.url)
  return {getResponseCode=function() return 200 end,readAll=function() return data end,close=function() end}
end}
local Media=assert(load(SOURCE))()
local media=Media.new(fs,{getNames=function() return {} end},{},JSON,function(s) waits[#waits+1]=s end,HTTP)
assert(media:refresh(),"web media is available")
local h,why=media.fs.open(path,"r")
return {data=h and h.readAll() or false,why=why or "",calls=calls,closed=closed,waits=#waits}
''', entry["path"], failures)
        return entry, dict(result.items())

    def test_web_package_download_retries_transient_failures(self):
        entry, result = self.run_flaky_download(2)
        self.assertEqual(result["data"], (WEB_MEDIA / ("objects/" + entry["object"])).read_bytes().decode("utf-8"))
        self.assertEqual(result["calls"], 3)
        self.assertEqual(result["closed"], 2, "failed responses release their HTTP request slot")

    def test_web_package_download_failure_names_the_reason(self):
        _, result = self.run_flaky_download(6)
        self.assertFalse(result["data"])
        self.assertEqual(result["calls"], 6, "three tries at the pinned release, then three at the newest")
        self.assertEqual(result["why"], "Package download failed: Timed out; newest release: Timed out")

    def test_object_missing_from_pinned_release_comes_from_newest_release(self):
        # The local updater replaces core's catalog but keeps the pinned web address.
        lua, files = native_runtime({
            "/installer/library.json": (WEB_MEDIA / "library.json").read_bytes().decode("utf-8"),
            "/installer/web/source.json": json.dumps({"base": BASE}),
        })
        entry = json.loads((WEB_MEDIA / "library.json").read_text())["files"][0]
        latest = "https://raw.githubusercontent.com/ama/release/release/media/"
        lua.globals().BODY = lambda url: (WEB_MEDIA / url[len(latest):]).read_bytes().decode("utf-8")
        lua.globals().PINNED, lua.globals().LATEST = BASE, latest
        lua.globals().SOURCE = (ROOT / "disk-builder/assets/core-media.lua").read_text(encoding="utf-8")
        lua.globals().JSON = lua.table_from({"unserializeJSON": lambda raw: table(lua, json.loads(raw))})
        result = lua.execute(r'''
local urls={}
local HTTP={get=function(request)
  urls[#urls+1]=request.url
  if request.url:sub(1,#PINNED)==PINNED then return nil,"Not Found",{close=function() end} end
  local data=BODY(request.url)
  return {getResponseCode=function() return 200 end,readAll=function() return data end,close=function() end}
end}
local Media=assert(load(SOURCE))()
local media=Media.new(fs,{getNames=function() return {} end},{},JSON,function() end,HTTP)
assert(media:refresh())
local h=assert(media.fs.open(...,"r"))
return {data=h.readAll(),urls=urls}
''', entry["path"])
        self.assertEqual(result["data"], (WEB_MEDIA / ("objects/" + entry["object"])).read_bytes().decode("utf-8"))
        self.assertEqual(list(result["urls"].values()),
                         [BASE + "objects/" + entry["object"], latest + "objects/" + entry["object"]],
                         "a missing object is not retried at the pinned address")

    def test_checked_web_package_is_cached_between_requests(self):
        lua, files = native_runtime({
            "/installer/library.json": (WEB_MEDIA / "library.json").read_bytes().decode("utf-8"),
            "/installer/web/source.json": json.dumps({"base": BASE}),
        })
        entry = json.loads((WEB_MEDIA / "library.json").read_text())["files"][0]
        lua.globals().HTTP = lua.table_from({"get": lambda request: None})
        lua.globals().SOURCE = (ROOT / "disk-builder/assets/core-media.lua").read_text(encoding="utf-8")
        lua.globals().CACHE = (ROOT / "source/core/installer/bundle_cache.lua").read_text(encoding="utf-8")
        lua.globals().JSON = lua.table_from({"unserializeJSON": lambda raw: table(lua, json.loads(raw))})
        loads = lua.execute(r'''
local Media=assert(load(SOURCE))()
local media=Media.new(fs,{getNames=function() return {} end},{},JSON,function() end,HTTP)
assert(media:refresh(),"web media is available")
local clock=0
local cache=assert(load(CACHE))().new(media.fs,function() return clock end)
local loads=0
local function loader() loads=loads+1;return {totalBytes=10} end
for request=1,3 do
  clock=clock+10  -- past the cache's 5 s recheck window, so the fingerprint decides
  assert(cache:get("role",{...},loader))
end
return loads
''', entry["path"])
        self.assertEqual(loads, 1, "a checked web package is reused while the release is unchanged")


# ======================================================================
# From test_live_update_status: After a live update the running old installer rewrites status.json with the old release; the new console repairs it.
# ======================================================================
import json
import re
import unittest

import project
from tests import test_builder as support

INSTALL = {"role": "navigator", "packageId": "amaryllis.navigator", "label": "ama-bridge", "installer_core_id": 3, "installID": "i-6",
           "clientSession": "c", "serverSession": "s", "coreSession": "k", "version": 13, "manifestChecksum": "NEW"}
STATUS = {"hasInstalled": True, "recoveryRequired": False, "state": "listening", "installedRole": "navigator",
          "installedPackageId": "amaryllis.navigator", "installedLabel": "ama-bridge", "installedComputerID": 6,
          "installedCoreID": 3, "installedInstallID": "i-6", "installedClientSession": "c", "installedServerSession": "s",
          "installedCoreSession": "k", "installedVersion": 13, "installedManifestChecksum": "OLD", "version": 13}


class LiveUpdateStatusTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        text = (project.ROOT / "source/library/packages/common/console.lua").read_text(encoding="utf-8")
        match = re.search(r"local function refreshLiveUpdateStatus\(.*?\nend\n", text, re.S)
        cls.function = match.group(0)

    def run_case(self, status, install=None):
        files = {"/installer/status.json": json.dumps(status)}
        lua, files = support.native_runtime(files)
        lua.globals().ENCODE = lambda value: json.dumps(support.python_value(value))
        lua.globals().LOGS = lua.table()
        lua.execute('''
textutils={serializeJSON=function(value) return ENCODE(value) end}
os.__amaryllisLog=function(message) LOGS[#LOGS+1]=message end
''' + self.function + "\nrefreshLiveUpdateStatus_fn=refreshLiveUpdateStatus")
        lua.globals().INSTALL = support.table(lua, install or INSTALL)
        lua.globals().STATUS = support.table(lua, status)
        lua.execute("RESULT=refreshLiveUpdateStatus_fn(INSTALL,STATUS,6)")
        return lua, files, support.python_value(lua.globals().RESULT), len(lua.globals().LOGS)

    def test_lagging_release_fields_are_refreshed_and_stored(self):
        lua, files, result, logs = self.run_case(dict(STATUS))
        self.assertEqual(result["installedManifestChecksum"], "NEW")
        self.assertEqual(json.loads(files["/installer/status.json"])["installedManifestChecksum"], "NEW")
        self.assertNotIn("/installer/status.json.tmp", files)
        self.assertEqual(logs, 1)

    def test_current_status_is_left_alone(self):
        _, files, result, logs = self.run_case(dict(STATUS, installedManifestChecksum="NEW"))
        self.assertEqual(result["installedManifestChecksum"], "NEW")
        self.assertEqual(logs, 0)

    def test_identity_or_recovery_differences_are_never_repaired(self):
        for change in ({"installedComputerID": 7}, {"installedInstallID": "other"}, {"installedCoreSession": "x"},
                       {"installedRole": "core"}, {"recoveryRequired": True}, {"state": "committing"}, {"hasInstalled": False}):
            with self.subTest(change=change):
                status = dict(STATUS, **change)
                _, files, result, logs = self.run_case(status)
                self.assertEqual(result["installedManifestChecksum"], "OLD")
                self.assertEqual(json.loads(files["/installer/status.json"])["installedManifestChecksum"], "OLD")
                self.assertEqual(logs, 0)


class CoreReachabilityTests(unittest.TestCase):
    """Validate auxiliary core-loss transitions independently of actuator services."""

    def runtime(self):
        lua, files = support.native_runtime({})
        lua.execute('''
NOW=100
os.clock=function() return NOW end
os.getComputerID=function() return 6 end
os.getComputerLabel=function() return 'bridge' end
os.queueEvent=function() end
''')
        text = (project.ROOT / 'source/library/packages/common/console.lua').read_text(encoding='utf-8')
        lua.globals().Console = lua.execute(text)
        lua.execute('''
REGISTRY={v=1,kind='fleet_registry',coreID=3,session='core-a',computers={
 core={id=3,label='ama-core'},navigator={id=6,label='bridge'}}}
function accept(sender)
 return Console.acceptRegistry(sender or 3,REGISTRY,'amaryllis.v1','navigator',6,3)
end
''')
        return lua

    def test_validated_core_traffic_times_out_and_recovers_without_touching_runtime(self):
        lua = self.runtime()
        lua.execute('''
assert(Console.connectionState(NOW,'navigator')=='CORE UNREACHABLE')
assert(Console.connectionState(NOW,'core')==nil)
assert(not accept(9))
assert(Console.connectionState(NOW,'navigator')=='CORE UNREACHABLE')
assert(accept())
local runtime={running=true,hardwareAvailable=true,faults={'LOCAL FAULT'},snapshot={lift=123}}
local capture={running=true,boot='node'}
local install={role='navigator',installer_core_id=3,label='bridge',packageId='p',version=1}
NOW=110
assert(Console.roleStatus(install,capture,runtime,1).networkState=='CONNECTED')
NOW=110.01
local status=Console.roleStatus(install,capture,runtime,2)
assert(status.networkState=='CORE UNREACHABLE' and status.faultSummary=='CORE UNREACHABLE')
assert(runtime.snapshot.lift==123 and runtime.running and runtime.faults[1]=='LOCAL FAULT')
assert(not accept(9) and Console.connectionState(NOW,'navigator')=='CORE UNREACHABLE')
REGISTRY.session='core-b';assert(accept())
assert(Console.connectionState(NOW,'navigator')=='CONNECTED')
REGISTRY.session='core-a';assert(not accept())
NOW=121
assert(Console.connectionState(NOW,'navigator')=='CORE UNREACHABLE')
REGISTRY.session='core-b';assert(accept())
assert(Console.roleStatus(install,capture,runtime,3).faultSummary=='LOCAL FAULT')
''')

    def test_wired_context_freshness_and_local_fault_history(self):
        lua = self.runtime()
        lua.execute('''
os.__amaryllisCoreLink={transport='wired',coreID=3,receivedAt=100,timeout=10}
assert(Console.connectionState(110,'state')=='CONNECTED')
assert(Console.connectionState(111,'state')=='CORE UNREACHABLE')
local previous={saved={source='lift',reason='LOCAL FAULT'}}
local capture={runtimeFaults=previous}
NOW=111
Console._test.observeRuntimeFaults({faultSummary='dependent timeout'},capture,function() error('unexpected log') end)
assert(capture.runtimeFaults==previous)
os.__amaryllisCoreLink.receivedAt=111
assert(Console.connectionState(111,'state')=='CONNECTED')
''')

    def test_every_auxiliary_role_uses_the_same_connection_policy(self):
        lua = self.runtime()
        lua.execute('''
local roles={'navigator','state','heading-left','heading-main','heading-right',
 'chamber_fl','chamber_fr','chamber_bl','chamber_br',
 'primary_l','primary_r','thrust-lb','thrust-rb','thrust-ls','thrust-rs'}
for _,role in ipairs(roles) do
 assert(Console.connectionState(100,role)=='CORE UNREACHABLE',role)
end
assert(accept())
for _,role in ipairs(roles) do
 assert(Console.connectionState(110,role)=='CONNECTED',role)
 assert(Console.connectionState(110.1,role)=='CORE UNREACHABLE',role)
end
assert(not Console.acceptRegistry(3,REGISTRY,'wrong','navigator',6,3))
assert(os.__amaryllisCoreLink.receivedAt==100)
''')

    def test_chamber_child_fault_is_subordinate_to_core_loss(self):
        lua = self.runtime()
        lua.globals().Link = lua.execute((project.ROOT / 'source/library/packages/common/chamber_link.lua').read_text())
        lua.execute('''
os.startTimer=function() return 1 end
os.pullEventRaw=function() return coroutine.yield() end
local relay
parallel={waitForAll=function(first) relay=coroutine.create(first) end}
Link.parent({app_core_id=3,role='chamber_fl',quadrant='FL',relayChildRole='thrust-lb',label='chamber-fl'})
assert(coroutine.resume(relay))
assert(coroutine.resume(relay,'timer',1))
local child=os.__amaryllisRuntime.components.thrust
assert(child.controlState=='CORE UNREACHABLE' and child.faultSummary=='CORE UNREACHABLE')
assert(#child.faults==1 and child.faults[1]:find('COM UNRESPONSIVE',1,true))
os.__amaryllisCoreLink={receivedAt=NOW,timeout=10}
assert(coroutine.resume(relay,'timer',1))
assert(child.networkState=='CONNECTED' and child.controlState=='FAULT')
assert(child.faultSummary:find('COM UNRESPONSIVE',1,true))
''')


class AutoRebootTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        text = (project.ROOT / "source/library/packages/common/console.lua").read_text(encoding="utf-8")
        cls.function = re.search(r"local function rebootForStatusMismatch\(.*?\nend\n", text, re.S).group(0)

    def lua(self, files):
        lua, files = support.native_runtime(files)
        lua.globals().ENCODE = lambda value: json.dumps(support.python_value(value))
        lua.globals().DECODE = lambda raw: support.table(lua, json.loads(raw))
        lua.execute('''
REBOOTS=0;NOW=1000000000;LOGS={}
textutils={serializeJSON=function(v) return ENCODE(v) end}
os.epoch=function() return NOW end
os.sleep=function() end
os.reboot=function() REBOOTS=REBOOTS+1 end
os.__amaryllisLog=function(m) LOGS[#LOGS+1]=m end
local function readJson(path)
  local h=fs.open(path,"r");if not h then return nil end
  return DECODE(h.readAll())
end
''' + self.function + "\nATTEMPT=rebootForStatusMismatch")
        return lua, files

    def test_two_automatic_reboots_per_hour_then_stops(self):
        lua, files = self.lua({})
        reason = "installed package receipt is not committed"
        results = [lua.eval("ATTEMPT")(reason) for _ in range(4)]
        self.assertEqual(results, [True, True, False, False])
        self.assertEqual(lua.globals().REBOOTS, 2)
        self.assertEqual(json.loads(files["/installer/auto-reboot.json"])["count"], 2)

    def test_counter_resets_after_an_hour(self):
        lua, files = self.lua({})
        reason = "installed package identity does not match its receipt"
        lua.eval("ATTEMPT")(reason); lua.eval("ATTEMPT")(reason)
        lua.execute("NOW=NOW+3600001")
        self.assertTrue(lua.eval("ATTEMPT")(reason))
        self.assertEqual(json.loads(files["/installer/auto-reboot.json"])["count"], 1)

    def test_other_reasons_never_reboot(self):
        lua, files = self.lua({})
        for reason in ("waiting for installed role package", "installed package receipt is invalid or recovery is pending", None):
            self.assertFalse(lua.eval("ATTEMPT")(reason))
        self.assertEqual(lua.globals().REBOOTS, 0)
        self.assertNotIn("/installer/auto-reboot.json", files)


if __name__ == "__main__":
    import unittest
    unittest.main()


# ======================================================================
# First-boot installation: core's package screen and the first-boot controller.
# ======================================================================
# The web-only pixel file is offered to Progress.loadPixels through fs and loadfile.
PIXEL_FILE = r"""
PIXELS_INSTALLED=true
fs={exists=function(p) return PIXELS_INSTALLED and p==Progress.PIXELS_PATH end}
function loadfile(path) return load(PIXEL_SOURCE,"=progress_pixels.lua") end
"""

SCREEN_HARNESS = r"""
NOW=0
CLOCK=function() return NOW end
ROLES={{2,'heading-left'},{3,'heading-main'},{4,'navigator'},{5,'heading-right'},{6,'chamber_fr'},
 {7,'thrust-rb'},{8,'thrust-lb'},{9,'chamber_fl'},{10,'chamber_bl'},{11,'thrust-ls'},{12,'thrust-rs'},
 {13,'chamber_br'},{14,'primary_r'},{15,'primary_l'}}
FLEET={computers={core={id=0,label='core'},state={id=1,label='state'}}}
FILES={}
for _,r in ipairs(ROLES) do FLEET.computers[r[2]]={id=r[1],label=r[2]};FILES[r[2]]=true end
-- A terminal that records text rows and, when graphics is enabled, pixel rows.
function makeScreen(graphics,pixelW,pixelH)
 local s={text={},pixels={},modes={},w=51,h=19}
 local cx,cy=1,1
 function s.getSize(mode) if mode==1 then return pixelW or 306,pixelH or 171 end return s.w,s.h end
 function s.setCursorPos(x,y) cx,cy=x,y end
 function s.setTextColor() end
 function s.setBackgroundColor() end
 function s.write(t)
  local line=s.text[cy] or string.rep(" ",s.w)
  s.text[cy]=(line:sub(1,cx-1)..t..line:sub(cx+#t)):sub(1,s.w);cx=cx+#t
 end
 if graphics then
  function s.setGraphicsMode(m) s.modes[#s.modes+1]=m end
  function s.drawPixels(x,y,a,w,h)
   if type(a)=="table" then for i,row in ipairs(a) do s.pixels[y+i]=row end
   else for yy=y,y+h-1 do s.pixels[yy+1]=string.rep(string.char(a),w) end end
  end
 end
 return s
end
function textOf(s) local out={} for y=1,s.h do out[y]=s.text[y] or "" end return table.concat(out,"\n") end
function report(p,id,role,state,extra)
 local st={state=state,targetRole=role,targetID=id,coreSession="c1"}
 for k,v in pairs(extra or {}) do st[k]=v end
 p:update(st)
end
"""


class InstallScreenTests(unittest.TestCase):
    """The package installer screen: rows, silence, completion, pixels and text."""

    def setUp(self):
        from lupa.lua52 import LuaRuntime
        self.lua = LuaRuntime(unpack_returned_tuples=True)
        self.lua.execute("os={}")
        self.lua.globals().Progress = self.lua.execute((HOME / "assets/install-screen.lua").read_text(encoding="utf-8"))
        self.lua.globals().PIXEL_SOURCE = (HOME / "assets/install-pixels.lua").read_text(encoding="utf-8")
        self.lua.execute(PIXEL_FILE)
        self.lua.execute(SCREEN_HARNESS)

    def run_lua(self, body):
        return self.lua.execute(body)

    def test_repair_uses_install_rows_and_waits_for_the_wired_commit(self):
        self.lua.globals().RECOVERY = (HOME / "assets/update-recovery.lua").read_text(encoding="utf-8")
        self.run_lua(r"""
            local screen=makeScreen(true)
            local p=Progress.new(screen,CLOCK,{repair=true,graphics=true,coreID=0})
            p:setFleet(FLEET,FILES)
            local status={headline="Waiting for wireless computers",reader="WAIT",keys="Q cancel pending"}
            os.__amaryllisInstallerProgress={original=true}
            report(p,2,"heading-left","installed")
            report(p,3,"heading-main","transferring",{bytesSent=12,bytesTotal=24})
            p:draw(p.status,true)
            assert(screen.pixels[171] and os.__amaryllisInstallerProgress.original)
            local frame=p:frame(p.status,51,19)
            assert(frame.model.installed==1 and frame.cells[1].state=="DONE" and frame.cells[2].state=="50%")
            p.repairFinal=true
            assert(p:frame(status,51,19).cells[3].state=="NO ACK")
            for _,r in ipairs(ROLES) do report(p,r[1],r[2],"installed") end
            status.reader="UPDATING"
            assert(not p:model(status).complete)
            status.reader="REPAIRED"
            assert(p:model(status).complete)
            p:close()
            assert(screen.modes[#screen.modes]==0)

            fs.open=function() return {readAll=function() return '{}' end,close=function() end} end
            textutils={unserializeJSON=function() return FLEET end}
            colors={}
            local recovery=assert(load(RECOVERY))("library")
            local sent,stages,step=0,0,0
            peripheral={getNames=function() return {"back"} end,getType=function() return "modem" end,
                wrap=function() return {isWireless=function() return false end,open=function() end,
                transmit=function(_,_,packet) sent=sent+1;assert(packet.repairToken=="new") end} end}
            os.clock=CLOCK
            os.startTimer=function() return 1 end
            os.cancelTimer=function() end
            local marker={readerID=1,repairToken="new",releaseId="test"}
            local function run(result)
                step=0
                os.pullEvent=function()
                    step=step+1
                    if step>3 or step==3 and result==nil then NOW=NOW+121;return "timer",1 end
                    return "modem_message","back",45130,45131,{protocol="amaryllis.state.v1",sender=1,target=0,
                        releaseId="test",kind=step==1 and "state_update_ack" or "state_update_result",
                        repairToken=step==2 and "old" or "new",ok=step<3 or result}
                end
                local _,outcome=recovery.pushStateUpdate(0,marker,function() stages=stages+1 end)
                return outcome
            end
            assert(run(true)=="DONE" and run(false)=="FAILED" and run(nil)=="NO ACK")
            assert(sent==3 and stages==3)
        """)

    def test_text_screen_shows_counts_transfer_and_send_percent(self):
        text = self.run_lua(r"""
            local s=makeScreen(false)
            local p=Progress.new(s,CLOCK,{firstBoot=true,coreID=0})
            p:setFleet(FLEET,FILES)
            for i=1,6 do report(p,ROLES[i][1],ROLES[i][2],"installed") end
            NOW=102
            report(p,8,'thrust-lb','transferring',{bytesSent=40960,bytesTotal=81920,fileIndex=4,filesTotal=10,currentPath='/avionics/thrust_support.lua'})
            p:draw(p.status,true)
            return textOf(s)
        """)
        self.assertIn("AMARYLLIS / FIRST BOOT INSTALLATION", text)
        self.assertIn("core 0", text)
        self.assertIn("Installed 6/14   Sending 1   Waiting 7   Faults 0", text)
        self.assertIn("Elapsed 1:42   Flight software starts when done", text)
        self.assertIn("#8  thrust-lb", text)
        self.assertIn("File 4/10  thrust_support.lua", text)
        self.assertIn("40.0 / 80.0 KiB   Retries 0", text)
        self.assertIn("#8 thrust-lb         50%", text)
        self.assertIn("#2 heading-left     DONE", text)
        self.assertIn("S skip to normal boot", text)
        self.assertIn("State 1: check wired link", text)

    def test_no_reply_needs_thirty_idle_seconds_without_contact(self):
        result = self.run_lua(r"""
            local p=Progress.new(makeScreen(false),CLOCK,{firstBoot=true})
            p:setFleet(FLEET,FILES)
            for i=1,14 do if ROLES[i][1]~=13 then report(p,ROLES[i][1],ROLES[i][2],"installed") end end
            -- Busy with another computer: silence is not judged.
            report(p,7,'thrust-rb','transferring',{bytesSent=1,bytesTotal=2})
            NOW=100
            local busy=p:shownState(p.rows.chamber_br,NOW)
            report(p,7,'thrust-rb','installed')
            NOW=129
            local early=p:shownState(p.rows.chamber_br,NOW)
            NOW=130
            local silent=p:shownState(p.rows.chamber_br,NOW)
            local detail=p:model().detail
            report(p,13,'chamber_br','checking')
            local answered=p:shownState(p.rows.chamber_br,NOW)
            return busy,early,silent,detail[1].text,detail[2].text,answered
        """)
        self.assertEqual(result[:3], ("WAIT", "WAIT", "NO REPLY"))
        self.assertEqual(result[3], "#13  chamber_br")
        self.assertEqual(result[4], "No reply for 2:10")
        self.assertEqual(result[5], "CHECK")

    def test_complete_requires_every_row_done_and_an_idle_service(self):
        result = self.run_lua(r"""
            local p=Progress.new(makeScreen(false),CLOCK,{firstBoot=true})
            p:setFleet(FLEET,FILES)
            for i=1,13 do report(p,ROLES[i][1],ROLES[i][2],"installed") end
            local partial=p:complete()
            report(p,15,'primary_l','transferring',{bytesSent=1,bytesTotal=2})
            local busy=p:complete()
            report(p,15,'primary_l','installed')
            local done=p:complete()
            p:update({state="no_modem",coreSession="c1",lastError="no wireless modem; retrying"})
            local modem=p:complete()
            p:update({state="waiting_for_client",coreSession="c1"})
            p:setCountdown(2.2)
            local detail=p:model().detail
            return partial,busy,done,modem,p:complete(),detail[1].text,detail[2].text
        """)
        self.assertEqual(result[:5], (False, False, True, False, True))
        self.assertEqual(result[5], "All 14 packages installed")
        self.assertEqual(result[6], "Restarting into normal boot in 3")

    def test_skip_prompt_lists_unfinished_computers_and_keys(self):
        text = self.run_lua(r"""
            local s=makeScreen(false)
            local p=Progress.new(s,CLOCK,{firstBoot=true})
            p:setFleet(FLEET,FILES)
            for i=1,14 do if ROLES[i][1]~=13 and ROLES[i][1]~=7 then report(p,ROLES[i][1],ROLES[i][2],"installed") end end
            report(p,7,'thrust-rb','transfer_failed',{lastError='transfer timed out'})
            p:setPrompt("skip")
            p:draw(p.status,true)
            return textOf(s)
        """)
        self.assertIn("SKIP TO NORMAL BOOT?", text)
        self.assertIn("#7 thrust-rb", text)
        self.assertIn("FAULT", text)
        self.assertIn("#13 chamber_br", text)
        self.assertIn("Y skip and restart     N keep waiting", text)

    def test_pixels_fill_the_canvas_at_whole_scale_and_cache_for_the_panel(self):
        result = self.run_lua(r"""
            local s=makeScreen(true)
            local p=Progress.new(s,CLOCK,{firstBoot=true,graphics=true,coreID=0})
            p:setFleet(FLEET,FILES)
            report(p,2,'heading-left','installed')
            p:draw(p.status,true)
            local cache=os.__amaryllisInstallerProgress
            local rows,width=0,nil
            for y,row in pairs(s.pixels) do rows=rows+1;width=width or #row end
            local big=makeScreen(true,612,342)
            local q=Progress.new(big,CLOCK,{firstBoot=true,graphics=true})
            q:setFleet(FLEET,FILES);q:draw({state="waiting_for_client"},true)
            local bigRows,bigWidth=0,nil
            for y,row in pairs(big.pixels) do bigRows=bigRows+1;bigWidth=math.max(bigWidth or 0,#row) end
            return s.modes[1],rows,width,bigRows,bigWidth,cache.rows['heading-left'].state,#cache.order,next(s.text)==nil
        """)
        self.assertEqual(result[0], 1)
        self.assertEqual(result[1:3], (171, 306))
        self.assertEqual(result[3:5], (342, 612))
        self.assertEqual(result[5:7], ("DONE", 14))
        self.assertTrue(result[7], "pixel drawing writes no text")

    def test_without_the_web_only_pixel_file_graphics_terminals_draw_text(self):
        result = self.run_lua(r"""
            PIXELS_INSTALLED=false
            local s=makeScreen(true)
            local p=Progress.new(s,CLOCK,{firstBoot=true,graphics=true})
            p:setFleet(FLEET,FILES);p:draw({state="waiting_for_client"},true)
            return p.graphics,#s.modes,textOf(s)
        """)
        self.assertFalse(result[0])
        self.assertEqual(result[1], 0, "graphics mode is never entered")
        self.assertIn("FIRST BOOT INSTALLATION", result[2])

    def test_small_or_text_terminals_draw_text(self):
        result = self.run_lua(r"""
            local small=makeScreen(true,200,100)
            local p=Progress.new(small,CLOCK,{firstBoot=true,graphics=true})
            p:setFleet(FLEET,FILES);p:draw({state="waiting_for_client"},true)
            local plain=makeScreen(false)
            local q=Progress.new(plain,CLOCK,{graphics=true})
            q:setFleet(FLEET,FILES);q:draw({state="waiting_for_client"},true)
            return p.graphics,textOf(small),q.graphics,textOf(plain)
        """)
        self.assertFalse(result[0])
        self.assertIn("FIRST BOOT INSTALLATION", result[1])
        self.assertFalse(result[2])
        self.assertIn("AMARYLLIS / PACKAGE INSTALLER", result[3])
        self.assertNotIn("skip", result[3])


FIRST_BOOT_HARNESS = r"""
NOW=0
REBOOTED=0
FILES={['/installer/first-boot.json']='{}'}
fsStub={exists=function(p) return FILES[p]~=nil end,delete=function(p) FILES[p]=nil end}
osStub={clock=function() return NOW end,reboot=function() REBOOTED=REBOOTED+1 end}
KEYS={s=31,y=21,n=49}
INPUT={}
local timerID=0
-- Cooperative stand-in for parallel.waitForAny: every round advances the
-- clock 0.5 s, fires the latest timer (or the next queued key) and resumes
-- each task with it; ends when any task finishes.
parallelStub={waitForAny=function(...)
 local tasks={}
 for i,fn in ipairs({...}) do tasks[i]=coroutine.create(fn) end
 for _,co in ipairs(tasks) do assert(coroutine.resume(co)) end
 for round=1,400 do
  NOW=NOW+0.5
  local event=table.remove(INPUT,1) or {"timer",timerID}
  for _,co in ipairs(tasks) do
   local ok,issue=coroutine.resume(co,table.unpack(event))
   assert(ok,issue)
   if coroutine.status(co)=="dead" then return end
  end
 end
 error("first boot did not finish")
end}
function startTimer() timerID=timerID+1 return timerID end
function pullEvent() return coroutine.yield() end
REGISTRY={requests=0,broadcasts=0}
rednetStub={receive=function() coroutine.yield() if PENDING_REQUEST then PENDING_REQUEST=nil
 return 9,{kind="registry_request"},"amaryllis.v1" end end}
IO={nodes={FL={boot="fl"},FR={boot="fr"},BL={boot="bl"},BR={boot="br"}},
 sendHello=function(self) self.lastHelloAt=NOW end,
 nodeFresh=function(self,q) return q~="BR" or NOW>=(BR_READY or 0) end,
 sendSystemsStop=function(self,q,zero,install)
  assert(zero and install)
  self.nodes[q].installZeroSeq=1
  return true,1
 end,
 shutdownWasApplied=function(self,q,seq) return seq==1 and NOW>=(ACK_AT or 0) end,
 identityReady=true,localID=0,session="s1",config={protocol="amaryllis.v1"},
 computers={core={id=0,label="core"}},
 openModems=function() return true end,
 broadcastFleetRegistry=function() REGISTRY.broadcasts=REGISTRY.broadcasts+1 end,
 handleRegistryRequest=function(self,sender) REGISTRY.requests=REGISTRY.requests+1 REGISTRY.sender=sender end}
-- Installer stand-in: reports every package installed after INSTALL_AFTER rounds.
INSTALL_AFTER=4
serverStub={run=function(injected)
 local progress=injected.progress
 local fleet={computers={}}
 local files={}
 for i=2,15 do fleet.computers["r"..i]={id=i,label="r"..i};files["r"..i]=true end
 progress:setFleet(fleet,files)
 for _=1,INSTALL_AFTER do coroutine.yield() end
 for i=2,15 do progress:update({state="installed",targetRole="r"..i,targetID=i,coreSession="c1"}) end
 progress:update({state="waiting_for_client",coreSession="c1"})
 while not injected.shouldStop() do coroutine.yield() end
 return true
end}
screenStub={getSize=function(mode) if mode==1 then return 306,171 end return 51,19 end,
 setGraphicsMode=function(m) LAST_MODE=m end,drawPixels=function() end,
 setCursorPos=function() end,setTextColor=function() end,setBackgroundColor=function() end,write=function() end}
termStub={native=function() return screenStub end,current=function() return screenStub end,
 setBackgroundColor=function() end,clear=function() end,setCursorPos=function() end}
function print() end
function deps(extra)
 local d={fs=fsStub,os=osStub,term=termStub,rednet=rednetStub,parallel=parallelStub,keys=KEYS,
  sleep=function() coroutine.yield() end,pullEvent=pullEvent,startTimer=startTimer,
  coreIO=function() return IO end,server=serverStub,Progress=Progress}
 for k,v in pairs(extra or {}) do d[k]=v end
 return d
end
"""


class FirstBootTests(unittest.TestCase):
    """The first-boot controller: marker, registry answers, completion and skip."""

    def setUp(self):
        from lupa.lua52 import LuaRuntime
        self.lua = LuaRuntime(unpack_returned_tuples=True)
        self.lua.execute("os={}")
        self.lua.globals().Progress = self.lua.execute((HOME / "assets/install-screen.lua").read_text(encoding="utf-8"))
        self.lua.globals().PIXEL_SOURCE = (HOME / "assets/install-pixels.lua").read_text(encoding="utf-8")
        self.lua.execute(PIXEL_FILE)
        self.lua.globals().FirstBoot = self.lua.execute((ROOT / "source/core/installer/first_boot.lua").read_text(encoding="utf-8"))
        self.lua.execute(FIRST_BOOT_HARNESS)

    def test_pending_needs_the_marker_and_no_open_core_update(self):
        result = self.lua.execute(r"""
            local first=FirstBoot.pending(fsStub)
            FILES['/installer/update/record.json']='{}'
            local updating=FirstBoot.pending(fsStub)
            FILES['/installer/update/record.json']=nil
            FILES['/installer/first-boot.json']=nil
            return first,updating,FirstBoot.pending(fsStub)
        """)
        self.assertEqual(result, (True, False, False))

    def test_all_packages_installed_counts_down_then_clears_marker_and_restarts(self):
        result = self.lua.execute(r"""
            PENDING_REQUEST=true
            local outcome=FirstBoot.run(deps())
            return outcome,FILES['/installer/first-boot.json']==nil,REBOOTED,NOW,REGISTRY.requests,REGISTRY.sender,
                REGISTRY.broadcasts>0,LAST_MODE,osStub.__amaryllisFleetRegistry.session
        """)
        self.assertEqual(result[0], "installed")
        self.assertTrue(result[1])
        self.assertEqual(result[2], 1)
        # Installed after round 4 (t=2 s); the 3 s countdown ends 3 s later.
        self.assertGreaterEqual(result[3], 5.0)
        self.assertLess(result[3], 6.0)
        self.assertEqual(result[4:6], (1, 9))
        self.assertTrue(result[6])
        self.assertEqual(result[7], 0, "the terminal returns to text mode")
        self.assertEqual(result[8], "s1")

    def test_zero_requires_every_chamber_and_clears_resume_state(self):
        self.lua.execute(r"""
            FILES["/avionics/data/systems-intent.json"]="active"
            FILES["/avionics/data/systems-restart.json"]="pending"
            BR_READY=10;ACK_AT=15
            assert(FirstBoot.run(deps())=="installed")
            assert(NOW>=18 and REBOOTED==1)
            assert(not FILES["/avionics/data/systems-intent.json"] and not FILES["/avionics/data/systems-restart.json"])
            for _,node in pairs(IO.nodes) do assert(node.installZeroSeq==1) end
        """)

    def test_skip_confirmation_waits_for_y_and_n_returns_to_the_table(self):
        result = self.lua.execute(r"""
            INSTALL_AFTER=1000
            INPUT={{"key",KEYS.s},{"key",KEYS.n},{"key",KEYS.s},{"key",KEYS.y}}
            local outcome=FirstBoot.run(deps())
            return outcome,FILES['/installer/first-boot.json']==nil,REBOOTED
        """)
        self.assertEqual(result, ("skipped", True, 1))

    def test_unverified_core_identity_raises_before_installing(self):
        with self.assertRaisesRegex(Exception, "Core identity: CORE LABEL DOES NOT MATCH FLEET REGISTRY"):
            self.lua.execute(r"""
                IO.identityReady=false
                IO.identityReason="CORE LABEL DOES NOT MATCH FLEET REGISTRY"
                FirstBoot.run(deps())
            """)
        self.assertEqual(self.lua.eval("REBOOTED"), 0)


class CoreStartupFirstBootTests(unittest.TestCase):
    """core's /startup.lua: first boot runs only on a plain start, and a failure continues to normal boot."""

    def run_startup(self, args, run_error=None):
        from lupa.lua52 import LuaRuntime
        lua = LuaRuntime(unpack_returned_tuples=True)
        lua.execute(r"""
            FILES={['/installer/first-boot.json']='{}'}
            CALLS={}
            fs={exists=function(p) return FILES[p]~=nil end,delete=function(p) FILES[p]=nil end}
            function printError(text) CALLS[#CALLS+1]="error: "..text end
            function sleep() end
            FirstBootStub={pending=function(api) return api.exists('/installer/first-boot.json') end,
                finish=function(api) api.delete('/installer/first-boot.json') end,
                run=function() CALLS[#CALLS+1]="first boot"; if RUN_ERROR then error(RUN_ERROR,0) end end}
            ConsoleStub={start=function(arguments) CALLS[#CALLS+1]="console "..tostring(arguments[1]) end}
            function loadfile(path)
                if path=="/installer/first_boot.lua" then return function() return FirstBootStub end end
                if path=="/avionics/common/console.lua" then return function() return ConsoleStub end end
            end
        """)
        lua.globals().RUN_ERROR = run_error
        chunk = lua.eval("load")((ROOT / "source/core/startup.lua").read_text(encoding="utf-8"))
        chunk(*args)
        calls = [lua.eval("CALLS")[i] for i in range(1, len(lua.eval("CALLS")) + 1)]
        return calls, lua.eval("FILES['/installer/first-boot.json']")

    def test_plain_start_runs_first_boot_before_the_console(self):
        calls, marker = self.run_startup(())
        self.assertEqual(calls, ["first boot", "console nil"])
        self.assertIsNotNone(marker, "the first-boot module removes its own marker")

    def test_worker_tabs_skip_first_boot(self):
        calls, marker = self.run_startup(("installer",))
        self.assertEqual(calls, ["console installer"])
        self.assertIsNotNone(marker)

    def test_failed_first_boot_retains_marker_and_blocks_flight(self):
        calls, marker = self.run_startup((), "Core identity: CORE ID DOES NOT MATCH FLEET REGISTRY")
        self.assertEqual(calls[0], "first boot")
        self.assertIn("error: First boot installation stopped: Core identity: CORE ID DOES NOT MATCH FLEET REGISTRY", calls)
        self.assertNotIn("console nil", calls)
        self.assertIsNotNone(marker)
