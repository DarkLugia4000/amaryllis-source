"""Course route guidance in closed loop.

The real autopilot and route_guidance Lua modules fly tools.flight_model.PlanarPlant,
steered through the reference HeadingLoop or Core's actual heading controller.
The plant uses
the recorded Amaryllis yaw response (2 s delay, 6 s lag, about 1 deg/s) and a
closed selected-speed loop. These scenarios check guidance behaviour, not
physical flight performance.
"""
import math
import random
import unittest

from tests.test_builder import table
from tests import test_flight
from tools.flight_model import HeadingLoop, PlanarPlant

SIM_HARNESS = r"""
function course_fixture(heading,x,z,entries)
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
    sample(io,0,x,z,heading,0,0)
    local controls={available=true,modes={heading='MANUAL',throttle='DIRECT',lateral='MANUAL'},
        targets={heading=heading,speed=0,altitude=160},speedTargetUuid='ship',headingTargetUuid='ship',
        request=0,yaw=0,sideways=0,holds={},fresh=function() return true end}
    local ap=AP.new(config)
    local list={}
    for i,e in ipairs(entries) do list[i]={name='WP'..i,x=e[1],z=e[2],altitude=e[4] or 160,cruiseSpeed=e[3] or 10} end
    if #list>1 then ap.playlist=list;assert(ap:engage(io,controls,0,true))
    else ap.draft=list[1];assert(ap:engage(io,controls,0)) end
    io.autopilot=ap
    SIM={ap=ap,io=io,controls=controls}
    return ap
end
function sim_step(at,x,z,heading,vx,vz,appliedYaw)
    local s=SIM
    sample(s.io,at,x,z,heading,vx,vz)
    local proxy,why=s.ap:update(s.io,at,s.controls)
    if not proxy then return false,why,s.ap.state,s.ap.active end
    local yaw,requestedRate
    if appliedYaw and s.ap.active then
        local thrust=s.io.thrust
        local levels=assert(Thrust.mixLateral(0,appliedYaw,thrust.config.thrust.lateral_mixer))
        for _,q in ipairs({'lb','rb','ls','rs'}) do
            thrust.controllers['thrust-'..q]={statusAt=at,status={applied=levels,readbackAgeSeconds=0}}
        end
        yaw=thrust:headingDriveDemand(s.io,at,proxy)
        requestedRate=thrust.headingControl.targetYawRate
    end
    return true,proxy.targets.heading,proxy.modes.throttle,proxy.targets.speed or 0,proxy.sideways or 0,
        proxy.routeLateralAuthority==true,s.ap.state,s.ap.active,yaw,requestedRate
end
"""


class Sim:
    """Run the Lua autopilot against the planar plant at a fixed sample interval."""

    def __init__(self, lua, plant, entries, *, dt=0.5, noise=0.0, spikes=(), seed=1, outage=None, snapshots=False,
                 core_heading=False):
        self.lua, self.plant, self.dt = lua, plant, dt
        self.loop = HeadingLoop()
        self.core_heading = core_heading
        self.applied_yaw = 0.0
        self.noise, self.spikes, self.outage = noise, set(spikes), outage
        self.rng = random.Random(seed)
        self.ap = lua.globals().course_fixture(plant.heading, plant.x, plant.z,
                                                table(lua, [list(e) for e in entries]))
        self.log = []
        # Optionally log the AP snapshot's displayState, as every AP status display receives it.
        self.snapshot = lua.eval('function(at) return SIM.ap:snapshot(SIM.io,SIM.controls,at).displayState end') if snapshots else None

    def run(self, seconds):
        g = self.lua.globals()
        steps = int(seconds / self.dt)
        heading_target, speed_target, side, acquisition = self.plant.heading, 0.0, 0.0, False
        for i in range(1, steps + 1):
            at = i * self.dt
            vx, vz = self.plant.velocity()
            if self.noise:
                vx += self.rng.uniform(-self.noise, self.noise)
                vz += self.rng.uniform(-self.noise, self.noise)
            if i in self.spikes:
                vx -= 1.5
                vz += 1.5
            outage = self.outage and self.outage[0] <= at < self.outage[1]
            g.SIM.io.identityReady = not outage
            result = g.sim_step(at, self.plant.x, self.plant.z, self.plant.heading, vx, vz,
                                self.applied_yaw if self.core_heading else None)
            ok = result[0]
            yaw, requested_rate = 0.0, None
            if ok:
                heading_target, throttle, speed, side, acquisition, state, active, yaw, requested_rate = result[1:]
                speed_target = 0.0 if throttle == 'DIRECT' else speed
            else:
                state, active = result[2], result[3]
                speed_target, side, acquisition = 0.0, 0.0, False
            ap = self.ap
            self.log.append(dict(t=at, x=self.plant.x, z=self.plant.z, heading=self.plant.heading,
                                 speed=self.plant.speed, target=speed_target, state=state, active=active,
                                 cross=ap.crossTrack, index=ap.route.index if ap.route else None,
                                 mode=(ap.course.mode if ap.course else None), ok=ok,
                                 final=bool(ap.course and ap.course.final), side=side,
                                 altitude=g.SIM.controls.targets.altitude,
                                 yawRate=self.plant.yaw_rate, requestedYawRate=requested_rate,
                                 displayState=self.snapshot(at) if self.snapshot else None))
            if not active:
                break
            if self.core_heading:
                # The lateral drives release before reversing. Feed the plant
                # and the next Core readback from the same applied output.
                goal = 0.0 if yaw * self.applied_yaw < 0 else yaw
                slew = (0.10 if abs(goal) < abs(self.applied_yaw) else 0.16) * self.dt
                self.applied_yaw += max(-slew, min(slew, goal - self.applied_yaw))
                yaw = self.applied_yaw
            else:
                yaw = self.loop.step(heading_target, self.plant.heading, self.dt, acquisition) if ok else 0.0
            self.plant.step(yaw, speed_target, side, self.dt)
        return self.log


class RouteGuidanceTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        test_flight.AutopilotTests.setUpClass()
        cls.base = test_flight.AutopilotTests

    def lua(self):
        case = self.base('test_settings_validate_new_fields_and_keep_existing_values')
        lua = case.runtime()
        lua.execute(SIM_HARNESS)
        return lua

    def fly(self, plant, entries, seconds=900, **options):
        sim = Sim(self.lua(), plant, entries, **options)
        return sim, sim.run(seconds)

    @staticmethod
    def anchor_handover(log):
        return log[-1]['state'] in ('ARRIVAL', 'ARRIVED')

    def test_settings_reject_inconsistent_values(self):
        self.lua().execute("""
local N=require('avionics.navigation_settings')
local c=clone(CONFIG);assert(N.ensure(c));assert(c.navigation.autopilot.guidance_model==nil,'one controller needs no model selector')
c.navigation.autopilot.align_settle_seconds=0;assert(not N.ensure(c))
c=clone(CONFIG);assert(N.ensure(c));c.navigation.autopilot.lookahead_min_blocks=100;c.navigation.autopilot.lookahead_max_blocks=60;assert(not N.ensure(c))
c=clone(CONFIG);assert(N.ensure(c));c.navigation.autopilot.quality_heading_limit_deg=3;assert(not N.ensure(c))
c=clone(CONFIG);assert(N.ensure(c));c.navigation.autopilot.quality_offset_limit_blocks=2;assert(not N.ensure(c))
""")

    def test_retired_selection_cannot_change_course_controller(self):
        self.lua().execute("""
local ap=course_fixture(90,0,0,{{2000,0,10}})
local settings=ap.config.navigation.autopilot
settings.guidance_model=1
settings.cross_gain=.9
settings.tracking_position_tolerance=.1
settings.drift_heading_rate=0/0
assert(sim_step(.5,0,0,90,0,0))
assert(ap.state=='ALIGN' and ap.course.mode=='ALIGN')
assert(settings.guidance_model==nil and settings.cross_gain==nil)
assert(settings.tracking_position_tolerance==nil and settings.drift_heading_rate==nil)
for at=1,6,.5 do assert(sim_step(at,0,0,90,0,0)) end
assert(ap.course.mode=='TRACK' and ap.state=='ACCEL')
local saved=ap:checkpoint()
assert(saved.headingBias==nil)
local snap=ap:snapshot(SIM.io,SIM.controls,6)
assert(snap.headingBias==nil and snap.captureSettledSeconds==nil)
assert(snap.guidance.model==nil and snap.guidance.mode=='TRACK')
""")

    def test_alignment_dwell_migration_preserves_current_tuning(self):
        self.lua().execute("""
local N=require('avionics.navigation_settings')
local c=clone(CONFIG)
c.navigation={autopilot={capture_settle_seconds=7,lookahead_seconds=12,speed_ramp=.7,
 guidance_model=1,velocity_ki=.1,tracking_growth_seconds=2}}
assert(N.ensure(c))
local ap=c.navigation.autopilot
assert(ap.align_settle_seconds==7 and ap.lookahead_seconds==12 and ap.speed_ramp==.7)
assert(ap.capture_settle_seconds==nil and ap.velocity_ki==nil and ap.tracking_growth_seconds==nil)
ap.capture_settle_seconds=9;ap.align_settle_seconds=4
assert(N.ensure(c) and ap.align_settle_seconds==4 and ap.capture_settle_seconds==nil)
assert(N.ensure(c) and ap.align_settle_seconds==4,'migration is idempotent')
""")

    def test_glide_profile_reaches_final_approach_speed_at_the_gate(self):
        self.lua().execute("""
local R=require('avionics.route_guidance')
local t=require('avionics.navigation_settings').values(clone(CONFIG),'autopilot')
assert(t.glide_deceleration==.75 and t.final_approach_speed==1 and t.glide_response_seconds==8)
assert(math.abs(R.glideLimit(0,1,t)-(-6+math.sqrt(36+1)))<1e-9,'at the gate the limit is just under the exit speed')
for _,v in ipairs({5,10,20,28}) do
  local d=R.glideDistance(v,1,t)
  assert(math.abs(d-((v*v-1)/1.5+8*v))<1e-9)
  assert(math.abs(R.glideLimit(d,1,t)-v)<1e-9,'limit and distance are inverses')
end
assert(R.glideDistance(.8,1,t)==0 and R.glideLimit(-5,2,t)<2)
""")

    def fly_turn(self, angle, speed, leg=None, minimum=None):
        """Fly two legs joined by a fly-through turn; log speed and whether the arc is active.

        minimum, when given, replaces fly_through_min_speed (b/s).
        """
        r = math.radians(angle)
        L = leg or max(3000, speed * 250)
        plant = PlanarPlant(heading=90)
        sim = Sim(self.lua(), plant, [(L, 0, speed), (L + L * math.cos(r), L * math.sin(r), speed)])
        if minimum is not None:
            sim.lua.globals().SIM.io.config.navigation.autopilot.fly_through_min_speed = minimum
        arcs = []
        step = plant.step

        def hooked(*args):
            course = sim.ap.course
            arcs.append((plant.speed, bool(course and course.arc), sim.ap.route.index))
            return step(*args)
        plant.step = hooked
        log = sim.run(4000)
        second = [x for x in log if x['index'] == 2]
        # Offset after the planned arc: it lasts angle / planned turn rate seconds.
        rate = sim.lua.globals().SIM.io.config.navigation.autopilot.turn_rate_deg_s
        peak = max(abs(x['cross']) for x in second if x['t'] > second[0]['t'] + angle / rate)
        return peak, log, arcs

    def test_shallow_turns_start_early_enough_to_meet_the_new_leg(self):
        # Her heading answers about 6.5 s late (2026-12-01 turn-rate recording). With
        # the arc planned at 0.6 deg/s and the turn started 5 s of travel early, turns
        # at 20 b/s ended 10.7 (10 degrees), 11.9 (20) and 8.7 (60) blocks off the new
        # leg. Planned at 0.45 deg/s and started 7 s early: 6.2, 5.7 and 4.9.
        self.assertLess(self.fly_turn(20, 20)[0], 6.5)
        self.assertLess(self.fly_turn(10, 20)[0], 7)
        self.assertLess(self.fly_turn(60, 20)[0], 5.5)

    def test_full_speed_turns_are_entered_at_the_selected_speed(self):
        # The glide's response allowance commanded about 3 b/s below a full-speed turn's
        # exit speed over its last 80 blocks: 10 b/s turns were entered at 6.4 b/s.
        peak, log, arcs = self.fly_turn(60, 10)
        switch = next(i for i, x in enumerate(arcs) if x[2] == 2)
        around = [x[0] for x in arcs[switch - 60:switch + 60]]
        self.assertGreater(min(around), 9.5)

    def test_turn_speed_is_held_while_the_arc_is_flown(self):
        # On a 600-block leg a 45 degree turn is planned at 5.7 b/s (its arc must fit
        # half the leg; 7.6 b/s when planned at 0.6 deg/s). With no fly-through minimum
        # (the default 50% of 20 b/s makes this turn a stop and pivot). The new leg's cruise limit used to take over at the waypoint
        # switch, so she accelerated on the arc and swung 12.6 blocks wide (60 degrees:
        # 15.3, and 124 blocks for a 60 degree turn in a trace).
        peak, log, arcs = self.fly_turn(45, 20, leg=600, minimum=0)
        on_arc = [x[0] for x in arcs if x[1]]
        self.assertTrue(on_arc)
        self.assertLess(max(on_arc), 8.2)
        self.assertLess(peak, 9)

    def test_turn_exemption_ends_with_the_arc(self):
        # The arc is swept while its turn timer (arc time + 30 s cap) still runs. A
        # 100-block offset then must limit speed and resume lateral trim: the timer
        # alone must not keep tracking quality at 1 and the full selected speed.
        L = 3000
        plant = PlanarPlant(heading=90)
        sim = Sim(self.lua(), plant, [(L, 0, 10), (L, L, 10)])
        moved, seen = [], []
        step = plant.step

        def hooked(*args):
            result = step(*args)
            c = sim.ap.course
            t = sim.log[-1]['t'] if sim.log else 0
            if c and c.turnUntil and t < c.turnUntil:
                if c.arc is None and not moved:
                    plant.x += 100  # 100 blocks off the new leg, which runs along +z
                    moved.append(t)
                elif moved and c.arc is None:
                    seen.append((c.quality, c.speedLimitSource, c.speedLimit, c.trim))
            return result
        plant.step = hooked
        sim.run(900)
        self.assertTrue(moved, 'the arc was swept while the turn timer still ran')
        self.assertTrue(seen, 'samples remain inside the timer after the offset')
        self.assertLess(min(q for q, *_ in seen), 0.05)
        self.assertTrue(any(source == 'TRACKING' and limit < 2 for _, source, limit, _ in seen),
                        'tracking quality limits speed near crawl')
        self.assertNotEqual(seen[0][3], seen[-1][3], 'lateral trim resumes after the arc')

    def test_turn_plan_flies_through_gentle_turns_and_pivots_sharp_ones(self):
        self.lua().execute("""
local R=require('avionics.route_guidance')
local t=require('avionics.navigation_settings').values(clone(CONFIG),'autopilot')
local A={x=0,z=0};local B={x=2000,z=0}
local function at(deg) local r=math.rad(deg);return {x=2000+2000*math.cos(r),z=2000*math.sin(r),cruiseSpeed=10} end
local p20=R.turnPlan(A,B,at(20),10,t);assert(not p20.pivot and math.abs(p20.angle-20)<1e-6 and p20.speed==10)
local p60=R.turnPlan(A,B,at(60),10,t);assert(not p60.pivot and p60.speed==10)
local lead=R.turnLead(p60,10);assert(math.abs(lead-10/math.rad(t.turn_rate_deg_s)*math.tan(math.rad(30)))<1e-6,'lead is radius times tan(half angle)')
local p120=R.turnPlan(A,B,at(120),10,t);assert(p120.pivot and p120.speed==0)
assert(p120.reason=='ANGLE' and R.turnReason(p120,t)=='TURN 120 DEG, PIVOT ABOVE 90')
assert(R.turnReason(p60,t)==nil and p60.reason==nil)
-- A short following leg limits the lead, so the turn speed falls. Down to
-- fly_through_min_speed (5 b/s) she slows and flies through: a 1000-block leg
-- fits a 60 degree arc at 6.8 b/s.
local function after(length,speed) local r=math.rad(60);return {x=2000+length*math.cos(r),z=length*math.sin(r),cruiseSpeed=speed or 10} end
assert(t.fly_through_min_speed==5)
local slow=R.turnPlan(A,B,after(1000),10,t)
assert(not slow.pivot and math.abs(slow.speed-6.80)<.01 and slow.minimumSpeed==5,tostring(slow.speed))
-- Below it the waypoint stops and pivots: a 200-block leg would need 1.4 b/s. A
-- 5 b/s arc needs a 736-block shorter leg (2 x 5 / 0.45 deg/s x tan 30).
local short=R.turnPlan(A,B,after(200),10,t)
assert(short.pivot and short.speed==0 and short.reason=='ARC')
assert(R.turnReason(short,t)=='ARC NEEDS 736 BLOCKS, LEG 200',R.turnReason(short,t))
-- The minimum is in b/s, whatever the selected speed: at 20 b/s the same arc still
-- flies through at 6.8 b/s (half the selected speed would have been 10).
local fast=R.turnPlan(A,B,after(1000,20),20,t)
assert(not fast.pivot and math.abs(fast.speed-6.80)<.01 and fast.minimumSpeed==5)
-- Selected slower than the minimum: the selected speed is the floor, so a 3 b/s
-- route flies through any arc that fits at 3 b/s.
local slow3=R.turnPlan(A,B,after(600,3),3,t)
assert(not slow3.pivot and slow3.speed==3 and slow3.minimumSpeed==3)
-- With no minimum it flies through down to crawl speed, as before.
t.fly_through_min_speed=0
short=R.turnPlan(A,B,after(200),10,t);assert(not short.pivot and short.speed<10 and short.speed>=t.crawl_speed)
local tiny=R.turnPlan(A,B,{x=2000+8,z=14,cruiseSpeed=10},10,t);assert(tiny.pivot and tiny.reason=='ARC')
local same=R.turnPlan(A,B,{x=2000,z=0,cruiseSpeed=10},10,t);assert(same.pivot and R.turnReason(same,t)=='WAYPOINTS TOO CLOSE')
""")

    def test_turn_too_tight_to_fly_fast_enough_stops_and_pivots(self):
        # 45 degrees at 20 b/s on 400-block legs fits only at 3.8 b/s, under the 5 b/s
        # fly-through minimum: WP1 becomes a stop and pivot, said once in the log, marked
        # in the snapshot for the ROUTE page, and fly-through is refused there.
        r = math.radians(45)
        plant = PlanarPlant(heading=90)
        sim = Sim(self.lua(), plant, [(400, 0, 20), (400 + 400 * math.cos(r), 400 * math.sin(r), 20)])
        sim.lua.execute("LOGS={};os.__amaryllisLog=function(m) LOGS[#LOGS+1]=m end")
        log = sim.run(900)
        messages = list(sim.lua.globals().LOGS.values())
        pivots = [m for m in messages if 'STOP AND PIVOT AT WP1' in m]
        self.assertEqual(len(pivots), 1, messages)
        self.assertRegex(pivots[0], r'^Core autopilot: STOP AND PIVOT AT WP1: ARC NEEDS 528 BLOCKS, LEG (399|400)$')
        second = [row for row in log if row['index'] == 2]
        self.assertEqual(second[0]['mode'], 'ALIGN', 'stopped at WP1 and pivots')
        self.assertLess(min(row['speed'] for row in log if row['index'] == 1 and row['t'] > 20), 1.5)
        self.assertTrue(self.anchor_handover(log), log[-1])
        # A fresh engage: the snapshot marks WP1; its choice is the pivot or stop and wait.
        sim = Sim(self.lua(), PlanarPlant(heading=90), [(400, 0, 20), (400 + 400 * math.cos(r), 400 * math.sin(r), 20)])
        sim.run(1)
        snap = sim.lua.eval("""function(at) local e=SIM.ap:snapshot(SIM.io,SIM.controls,at).route.entries[1]
            return e.forcedStop,e.forcedReason end""")
        forced, why = snap(1)
        self.assertTrue(forced)
        self.assertRegex(why, r'^ARC NEEDS 528 BLOCKS, LEG (399|400)$')
        self.assertTrue(sim.lua.eval('function() return SIM.ap:setWaypointStop(true,1) end')()[0], 'stop and wait')
        ok, message = sim.lua.eval('function() return SIM.ap:setWaypointStop(false,1) end')()
        self.assertTrue(ok)
        self.assertEqual(message, 'STOP AND PIVOT AT WP1', 'false chooses the pivot')
        self.assertFalse(sim.lua.eval('function() return SIM.ap.route.entries[1].stop end')())
        # A gentle turn on long legs still flies through and is not marked.
        sim = Sim(self.lua(), PlanarPlant(heading=90), [(3000, 0, 20), (6000, 600, 20)])
        sim.run(1)
        self.assertIsNone(sim.lua.eval(
            'function(at) return SIM.ap:snapshot(SIM.io,SIM.controls,at).route.entries[1].forcedStop end')(1))
        self.assertTrue(sim.lua.eval('function() return SIM.ap:setWaypointStop(false,1) end')()[0])

    def test_stop_and_pivot_holds_the_arrival_altitude_until_aligned(self):
        # A 120 degree turn stops and pivots at WP1 (Y 160). The next leg is at Y 200:
        # through the pivot's ALIGN the altitude target stays at the Y she arrived with,
        # and changes to Y 200 only once she sets off along the new leg.
        r = math.radians(120)
        sim, log = self.fly(PlanarPlant(heading=90),
                            [(1000, 0, 10, 160), (1000 + 1000 * math.cos(r), 1000 * math.sin(r), 10, 200)])
        pivot = [row for row in log if row['index'] == 2 and row['mode'] == 'ALIGN']
        self.assertTrue(pivot, 'WP1 stops and pivots')
        self.assertTrue(all(row['altitude'] == 160 for row in pivot), {row['altitude'] for row in pivot})
        leg = [row for row in log if row['index'] == 2 and row['mode'] == 'TRACK']
        # The update in which ALIGN settles still holds; the next one targets the leg's Y.
        self.assertTrue(len(leg) > 1 and all(row['altitude'] == 200 for row in leg[1:]), 'the new leg flies at its own Y')
        self.assertTrue(all(row['altitude'] == 160 for row in log if row['index'] == 1))
        self.assertTrue(self.anchor_handover(log), log[-1])

    def test_predictive_rejoin_from_both_sides_at_measured_speeds(self):
        lua = self.lua()
        cases = [(v, sign * offset, 90, 0) for v in (2, 6.4, 13, 20)
                 for sign in (-1, 1) for offset in (20, 40, 50)]
        # New World (8) initial conditions, rotated onto an eastbound leg.
        cases.extend([(16.9, -23.28, 86.21, .22), (13.84, -38.9, 92.03, 1.02)])
        for speed, offset, heading, rate in cases:
            with self.subTest(speed=speed, offset=offset):
                plant = PlanarPlant(heading=90, speed=speed)
                sim = Sim(lua, plant, [(35000, 0, speed)], core_heading=True, snapshots=True)
                lua.globals().sim_step(0, 0, 0, 90, speed, 0, 0)
                sim.ap.course.mode = "TRACK"
                sim.ap.state = "CRUISE"
                sim.ap.speedTarget = speed
                sim.ap.primaryIdle = False
                plant.z, plant.heading, plant.yaw_rate = offset, heading, rate
                rows = sim.run(210)
                self.assertLess(max(-math.copysign(1, offset) * r["z"] for r in rows), 5)
                self.assertTrue(all(abs(r["z"])<=5 for r in rows[-20:]))
                self.assertEqual(rows[-1]["state"], "CRUISE")
                if abs(offset)>=40 and speed>=13:
                    self.assertTrue(any(r["displayState"]=="REJOIN" for r in rows))

    def test_aligned_start_reaches_cruise_tracks_the_line_and_anchors(self):
        sim, log = self.fly(PlanarPlant(heading=90), [(2000, 0, 10)])
        self.assertTrue(self.anchor_handover(log), log[-1])
        self.assertGreater(max(r['speed'] for r in log), 9.5, 'reaches cruise')
        self.assertLess(max(abs(r['cross'] or 0) for r in log), 1.0)
        self.assertNotIn('ACQ', {r['state'] for r in log})
        self.assertNotIn('CAPTURE', {r['state'] for r in log})
        states = [r['state'] for r in log]
        self.assertIn('CRUISE', states)
        self.assertIn('DECEL', states)
        final = log[-1]
        self.assertLess(math.hypot(final['x'] - 2000, final['z']), 30)
        self.assertLess(final['speed'], 1.5, 'the glide brings her in at final approach speed')
        # The glide starts about (10^2 - 1) / (2 * 0.75) + 8 * 10 = 146 blocks before the 12-block radius.
        decel = next(r for r in log if r['state'] == 'DECEL')
        self.assertGreater(2000 - decel['x'], 140)
        self.assertLess(2000 - decel['x'], 200)

    def test_destination_behind_aligns_slowly_then_redraws_the_line(self):
        plant = PlanarPlant(heading=270, drift=0.05)
        sim, log = self.fly(plant, [(1500, 0, 8)], seconds=1200)
        self.assertTrue(self.anchor_handover(log), log[-1])
        align = [r for r in log if r['mode'] == 'ALIGN']
        self.assertGreater(len(align) * 0.5, 120, 'a 180 degree turn takes minutes at about 1 deg/s')
        self.assertTrue(all(r['target'] == 0 for r in align), 'primaries idle while aligning')
        track = [r for r in log if r['mode'] == 'TRACK']
        self.assertLess(abs(track[0]['cross']), 0.5, 'the leg line starts where alignment finished')
        self.assertLess(max(abs(r['cross']) for r in track), 3.0)

    def test_steady_sideways_drift_is_held_by_heading_and_trim(self):
        # Recorded flights show no steady drift; 0.1 and 0.4 b/s are deliberate stress cases.
        for drift, limit in ((0.1, 3.0), (0.4, 8.0)):
            with self.subTest(drift=drift):
                sim, log = self.fly(PlanarPlant(heading=90, drift=drift), [(3000, 0, 12)], seconds=900)
                self.assertTrue(self.anchor_handover(log), log[-1])
                cruise = [r for r in log if r['state'] == 'CRUISE']
                self.assertTrue(cruise)
                self.assertLess(max(abs(r['cross']) for r in cruise), limit)

    def test_aim_stays_a_minimum_look_ahead_in_front_near_the_waypoint(self):
        # Recorded 2026-11-28: steering from 10 s ahead aimed straight at the destination,
        # so as that point reached it the aim swung to the 30 degree limit and stayed there.
        self.lua().execute("""
local R=require('avionics.route_guidance');local AP=require('avionics.autopilot')
local N=require('avionics.navigation_settings');local c=clone(CONFIG);assert(N.ensure(c))
local t=c.navigation.autopilot;local leg=AP.bearing(1,0)
local function off(x,z)
    local h=R.pursuit(AP.bearing,{x=0,z=0},{x=1000,z=0},{x=x,z=z},25,t)
    return (h-leg+180)%360-180
end
-- 1 block off the line: 5 short of, at, and 5 past the destination.
for _,x in ipairs({995,1000,1005}) do
    local d=off(x,1);assert(math.abs(d)<2 and d<0,x..': '..d)
end
-- Far out the aim is still the look-ahead point (250 blocks at 25 b/s).
assert(math.abs(off(500,10)-math.deg(math.atan(-10/250)))<1e-6)
""")

    def test_final_approach_holds_heading_and_corrects_with_laterals(self):
        for name, plant, offset in (('drift and noise', PlanarPlant(heading=90, drift=0.2), 0.0),
                                    ('3-block offset', PlanarPlant(heading=90), 3.0)):
            with self.subTest(name):
                L = 4000
                if offset:
                    step = plant.step
                    moved = []

                    def hooked(*args, plant=plant, step=step, moved=moved):
                        result = step(*args)
                        if not moved and L - plant.x < 90:
                            plant.z += offset
                            moved.append(True)
                        return result
                    plant.step = hooked
                noise = 0.08 if not offset else 0.0
                sim, log = self.fly(plant, [(L, 0, 25)], seconds=900, noise=noise,
                                    spikes=range(40, 1800, 97) if noise else (), snapshots=True)
                self.assertTrue(self.anchor_handover(log), log[-1])
                final = [r for r in log if r['final']]
                self.assertTrue(final, 'final approach engaged')
                self.assertLess(final[0]['speed'], 6.0)
                self.assertGreater(final[0]['x'], L - 90, 'engaged near the destination only')
                self.assertLess(max(abs((r['heading'] - 90 + 180) % 360 - 180) for r in final), 1.5,
                                'heading held on the leg')
                self.assertTrue(any(r['side'] * r['cross'] < 0 for r in final), 'laterals push toward the line')
                self.assertLess(abs(log[-1]['cross']), 1.0)
                self.assertTrue(all((r['displayState'] == 'FINAL') == (r['final'] and r['state'] == 'DECEL')
                                    for r in log if r['active']),
                                'the AP snapshot reports final approach to the navigator')

    def test_slow_leg_start_is_not_final_approach(self):
        sim, log = self.fly(PlanarPlant(heading=90), [(1500, 0, 4)], seconds=900)
        self.assertTrue(self.anchor_handover(log), log[-1])
        first = next(r for r in log if r['final'])
        self.assertGreater(first['x'], 1500 - 90)

    def test_noise_and_spikes_do_not_reset_tracking(self):
        spikes = range(40, 1200, 97)
        sim, log = self.fly(PlanarPlant(heading=90), [(2500, 0, 10)], noise=0.08, spikes=spikes, seed=7)
        self.assertTrue(self.anchor_handover(log), log[-1])
        modes = [r['mode'] for r in log if r['mode']]
        first_track = modes.index('TRACK')
        self.assertNotIn('ALIGN', modes[first_track:], 'noise never sends her back to alignment')
        reached = next(r['t'] for r in log if r['speed'] >= 9.5)
        self.assertLess(reached, 120)

    def test_gentle_waypoint_turns_fly_through(self):
        for angle in (20, 60):
            with self.subTest(angle=angle):
                r = math.radians(angle)
                entries = [(2000, 0, 10), (2000 + 2000 * math.cos(r), 2000 * math.sin(r), 10)]
                sim, log = self.fly(PlanarPlant(heading=90), entries, seconds=1800)
                self.assertTrue(self.anchor_handover(log), log[-1])
                second = [row for row in log if row['index'] == 2]
                self.assertNotIn('ALIGN', {row['mode'] for row in second}, 'no stop at the waypoint')
                switch = second[0]
                self.assertGreater(switch['speed'], 5, 'she keeps way on through the turn')
                # The turn starts radius * tan(angle / 2) early, so she begins well off the
                # next leg's line; once the arc is flown she is back on it.
                lead = switch['speed'] / math.radians(.6) * math.tan(r / 2)
                settled = [row for row in second if row['t'] > switch['t'] + 2 * lead / switch['speed'] + 60
                           and row['state'] != 'DECEL']
                self.assertTrue(settled)
                # Shallow turns have short arcs compared with her heading lag, so they settle wider.
                self.assertLess(max(abs(row['cross']) for row in settled), 8.0 if angle < 30 else 3.0)

    def test_core_heading_flies_moving_waypoint_turns_under_the_rate_cap(self):
        for angle, speed in ((20, 10), (-20, 20), (60, 10), (35, 20), (20, 30)):
            with self.subTest(angle=angle, speed=speed):
                turn = math.radians(angle)
                leg = max(2000, 170 * speed)
                entries = [(leg, 0, speed), (leg + leg * math.cos(turn), leg * math.sin(turn), speed)]
                sim = Sim(self.lua(), PlanarPlant(heading=90), entries, core_heading=True)
                cap = sim.ap.config.thrust.heading_control.maximum_yaw_rate_degrees_per_second
                log = sim.run(1800)
                self.assertTrue(self.anchor_handover(log), log[-1])
                rates = [abs(row['requestedYawRate']) for row in log if row['requestedYawRate'] is not None]
                self.assertTrue(rates)
                self.assertLessEqual(max(rates), cap)
                second = [row for row in log if row['index'] == 2]
                self.assertTrue(second)
                self.assertNotIn('ALIGN', {row['mode'] for row in second})
                start = second[0]['t']
                arc_seconds = abs(angle) / 0.6
                arc = [row for row in second if row['t'] <= start + arc_seconds]
                self.assertGreater(min(row['speed'] for row in arc), 0.8 * speed)
                settled = [row for row in second if start + arc_seconds + 60 < row['t'] < start + arc_seconds + 100
                           and row['state'] != 'DECEL']
                self.assertTrue(settled)
                self.assertLess(max(abs(row['cross']) for row in settled), 8)

    def test_sharp_waypoint_turn_stops_and_pivots(self):
        r = math.radians(120)
        entries = [(1500, 0, 10), (1500 + 1500 * math.cos(r), 1500 * math.sin(r), 10)]
        sim, log = self.fly(PlanarPlant(heading=90), entries, seconds=1500)
        self.assertTrue(self.anchor_handover(log), log[-1])
        second = [row for row in log if row['index'] == 2]
        self.assertEqual(second[0]['mode'], 'ALIGN')
        self.assertLess(second[0]['speed'], 2.5, 'she slows for the pivot')

    def wait_and_continue(self, entries, *, choose=None, stops=None, wait_seconds=60, seconds=2400):
        """Fly a route that stops at waypoints; continue each wait after wait_seconds.

        choose(sim, at) returns True on the step that should mark every upcoming
        waypoint before the last to stop; stops lists route indexes marked before
        take-off; with neither, every waypoint before the last stops from the start. Returns the sim, its log, the
        log messages and one record per continue (time, waypoint index, anchor
        state before and after, continueRoute's result).
        """
        plant = PlanarPlant(heading=90)
        sim = Sim(self.lua(), plant, entries, snapshots=True)
        # The autopilot logs only through a Lua function, so collect messages in Lua.
        sim.lua.execute("LOGS={};os.__amaryllisLog=function(m) LOGS[#LOGS+1]=m end")
        choice = sim.lua.eval('function(index) return SIM.ap:setWaypointStop(true,index) end')
        last = len(entries)
        for index in stops if stops is not None else (range(1, last) if choose is None else ()):
            self.assertTrue(choice(index)[0])
        resume = sim.lua.eval('function(at) return SIM.ap:continueRoute(SIM.io,SIM.controls,at) end')
        anchor = sim.lua.eval("""function()
            local a=SIM.io.positionAnchor
            if not a then return false end
            return a.active,a.point and a.point.x,a.point and a.point.z end""")
        continues, waiting_since, chosen = [], {}, [choose is None]

        step = plant.step

        def hooked(*args):
            at = (len(sim.log) + 1) * sim.dt
            ap = sim.ap
            if not chosen[0] and choose(sim, at):
                for index in range(ap.route.index, last):
                    self.assertTrue(choice(index)[0])
                chosen[0] = True
            if ap.active and ap.state == 'WAITING':
                index = ap.route.index
                since = waiting_since.setdefault(index, at)
                if at - since >= wait_seconds:
                    before = tuple(anchor())
                    result = tuple(resume(at))
                    continues.append(dict(t=at, index=index, before=before, after=tuple(anchor()), result=result))
            return step(*args)
        plant.step = hooked
        log = sim.run(seconds)
        return sim, log, list(sim.lua.globals().LOGS.values()), continues

    def test_stop_and_wait_holds_at_waypoint_until_continued(self):
        # A 20 degree turn is normally flown through (test_gentle_waypoint_turns_fly_through).
        r = math.radians(20)
        entries = [(2000, 0, 10), (2000 + 2000 * math.cos(r), 2000 * math.sin(r), 10)]
        sim, log, messages, continues = self.wait_and_continue(entries)
        waiting = [row for row in log if row['state'] == 'WAITING']
        self.assertTrue(waiting, 'she waits at the first waypoint')
        self.assertEqual({row['index'] for row in waiting}, {1}, 'the wait keeps the reached waypoint current')
        self.assertEqual({row['displayState'] for row in waiting}, {'WAITING'})
        self.assertEqual({row['target'] for row in waiting}, {0.0}, 'route guidance sends no demand while waiting')
        first = waiting[0]
        self.assertLessEqual(math.hypot(first['x'] - 2000, first['z']), 12 + 1, 'the wait starts within the arrival radius')
        self.assertLess(waiting[-1]['speed'], 1.0)
        self.assertIn('Core autopilot: WAYPOINT WP1; WAITING FOR CONTINUE', messages)
        # One continue, after the 60 s wait, from the anchor on the waypoint.
        self.assertEqual(len(continues), 1, continues)
        resumed = continues[0]
        self.assertEqual(resumed['result'], (True, 'CONTINUING TO WP2'))
        self.assertEqual(resumed['before'], (True, 2000, 0), 'the anchor holds her on the waypoint')
        self.assertFalse(resumed['after'][0], 'continue releases the anchor')
        self.assertGreaterEqual(resumed['t'] - first['t'], 60)
        after = [row for row in log if row['t'] >= resumed['t']]
        self.assertEqual((after[0]['index'], after[0]['mode']), (2, 'ALIGN'), 'she aligns for the next leg')
        self.assertNotIn('WAITING', {row['state'] for row in after})
        self.assertTrue(self.anchor_handover(log), log[-1])

    def test_stop_chosen_too_late_flies_through_and_stops_at_the_next(self):
        # A 5 degree turn starts about 121 blocks before WP1 (its arc lead plus 7 s of
        # anticipation at 10 b/s), inside the 146-block glide from 10 b/s: chosen 135
        # blocks out, the stop applies from WP2.
        r1, r2 = math.radians(5), math.radians(25)
        wp2 = (2000 + 2000 * math.cos(r1), 2000 * math.sin(r1))
        entries = [(2000, 0, 10), (*wp2, 10), (wp2[0] + 2000 * math.cos(r2), wp2[1] + 2000 * math.sin(r2), 10)]

        def choose(sim, at):
            return sim.ap.route.index == 1 and math.hypot(sim.plant.x - 2000, sim.plant.z) < 135
        sim, log, messages, continues = self.wait_and_continue(entries, choose=choose, seconds=3000)
        self.assertIn('Core autopilot: STOP AT WP1 CHOSEN TOO LATE TO STOP; FLYING THROUGH', messages)
        second = [row for row in log if row['index'] == 2]
        self.assertGreater(second[0]['speed'], 5, 'she keeps way on through WP1')
        self.assertNotIn('ALIGN', {row['mode'] for row in second if row['t'] < continues[0]['t']})
        self.assertEqual([c['index'] for c in continues], [2], 'the only wait is at WP2')
        self.assertEqual(continues[0]['before'][:1], (True,))
        self.assertAlmostEqual(continues[0]['before'][1], wp2[0], places=6)
        self.assertTrue(self.anchor_handover(log), log[-1])

    def test_only_waypoints_marked_to_stop_wait(self):
        # Three gentle turns; only WP2 is marked. WP1 and WP3 are flown through.
        legs = [(2000, 0), (2000, 20), (2000, 40), (2000, 60)]
        entries, x, z = [], 0.0, 0.0
        for length, angle in legs:
            x += length * math.cos(math.radians(angle)); z += length * math.sin(math.radians(angle))
            entries.append((x, z, 10))
        sim, log, messages, continues = self.wait_and_continue(entries, stops=[2], seconds=4000)
        self.assertEqual([c['index'] for c in continues], [2])
        self.assertEqual({row['index'] for row in log if row['state'] == 'WAITING'}, {2})
        third = [row for row in log if row['index'] == 3]
        self.assertEqual(third[0]['mode'], 'ALIGN', 'after CONTINUE')
        fourth = [row for row in log if row['index'] == 4]
        self.assertGreater(fourth[0]['speed'], 5, 'WP3 is flown through')
        self.assertTrue(self.anchor_handover(log), log[-1])

    def test_direct_to_skips_ahead_from_cruise(self):
        entries = [(2000, 0, 10), (2000, 1500, 10), (4000, 0, 10)]
        plant = PlanarPlant(heading=90)
        sim = Sim(self.lua(), plant, entries)
        direct = sim.lua.eval('function(at) return SIM.ap:directTo(SIM.io,SIM.controls,at,3) end')
        sent = []
        step = plant.step

        def hooked(*args):
            at = (len(sim.log) + 1) * sim.dt
            if not sent and at >= 120:
                sent.append((at, tuple(direct(at)), plant.speed))
            return step(*args)
        plant.step = hooked
        log = sim.run(2400)
        at, result, speed = sent[0]
        self.assertEqual(result, (True, 'DIRECT TO WP3'))
        self.assertGreater(speed, 5, 'sent while cruising')
        self.assertNotIn(2, {row['index'] for row in log}, 'WP2 is skipped')
        after = [row for row in log if row['t'] >= at]
        self.assertEqual((after[0]['index'], after[0]['mode']), (3, 'ALIGN'))
        self.assertTrue(self.anchor_handover(log), log[-1])
        self.assertLess(math.hypot(log[-1]['x'] - 4000, log[-1]['z']), 13)

    def cruise_flight(self, entries, *, stops=(), abort_on=None, seconds=3000):
        """Fly a route with cruise altitude on (Y 250, depart within 25) from Y 160.

        Altitude follows the autopilot's altitude target at up to 2 b/s. stops marks
        waypoint indexes to stop at; abort_on(row) returns True on the step to press
        ABORT. Each WAITING is continued 30 s after she reaches the waypoint's Y.
        Returns the sim, its log (with altitude, target and altitude status per row)
        and the log messages.
        """
        lua = self.lua()
        lua.execute("CRUISE_ALTITUDE_ON=true;ALTITUDE=160;VERTICAL_SPEED=0")
        plant = PlanarPlant(heading=90)
        sim = Sim(lua, plant, entries)
        lua.execute("LOGS={};os.__amaryllisLog=function(m) LOGS[#LOGS+1]=m end")
        g = lua.globals()
        for index in stops:
            self.assertTrue(lua.eval('function(i) return SIM.ap:setWaypointStop(true,i) end')(index)[0])
        status = lua.eval("""function(at) local c=SIM.ap:snapshot(SIM.io,SIM.controls,at).altitudeChange
            if not c then return nil end return c.phase,c.target,c.direction,c.abortable end""")
        abort = lua.eval('function() return SIM.ap:abortAltitudeChange(SIM.io,SIM.controls) end')
        resume = lua.eval('function(at) return SIM.ap:continueRoute(SIM.io,SIM.controls,at) end')
        rows, aborted, reached = [], [], {}
        step = plant.step

        def hooked(*args):
            at = (len(sim.log) + 1) * sim.dt
            target = g.SIM.controls.targets.altitude
            altitude = g.ALTITUDE
            move = max(-1.0, min(1.0, target - altitude))  # 2 b/s over 0.5 s
            g.ALTITUDE, g.VERTICAL_SPEED = altitude + move, move / sim.dt
            phase = status(at)
            row = dict(t=at, altitude=g.ALTITUDE, target=target, phase=phase[0] if phase else None,
                       abortable=phase[3] if phase else None, index=sim.ap.route.index, state=sim.ap.state,
                       speed=plant.speed, x=plant.x, z=plant.z)
            rows.append(row)
            if abort_on and not aborted and abort_on(row):
                aborted.append((at, tuple(abort())))
            if sim.ap.active and sim.ap.state == 'WAITING':
                if abs(g.ALTITUDE - target) <= 1:
                    since = reached.setdefault(sim.ap.route.index, at)
                    if at - since >= 30:
                        resume(at)
            return step(*args)
        plant.step = hooked
        sim.run(seconds)
        return sim, rows, list(g.LOGS.values()), aborted

    def test_cruise_altitude_climb_cruise_and_approach_descent(self):
        # From Y 160: WP1 (marked STOP, Y 140), then the destination (Y 120), cruise 250.
        sim, rows, messages, _ = self.cruise_flight([(3000, 0, 10, 140), (6000, 0, 10, 120)], stops=(1,))
        moving = [r for r in rows if r['speed'] > 0.5]
        first_move = moving[0]
        self.assertGreaterEqual(first_move['altitude'], 225, 'leaves only within 25 blocks of cruise')
        gate = [r for r in rows if r['t'] < first_move['t'] and r['phase'] == 'CLIMB_TO_CRUISE']
        self.assertTrue(gate and all(not r['abortable'] for r in gate))
        # The descent to WP1 starts with the approach glide, while moving.
        approach = next(r for r in rows if r['index'] == 1 and r['target'] == 140)
        cruise = [r for r in rows if r['index'] == 1 and r['speed'] > 9 and r['t'] < approach['t']]
        self.assertTrue(cruise and {r['target'] for r in cruise} == {250}, 'cruise altitude en route')
        self.assertGreater(approach['speed'], 5)
        self.assertGreater(3000 - approach['x'], 100, 'well before the arrival radius')
        self.assertEqual(approach['phase'], 'APPROACH')
        self.assertTrue(approach['abortable'])
        self.assertIn('Core autopilot: APPROACH WP1: ALTITUDE TO Y 140.0', messages)
        # She waits at Y 140, then climbs back to cruise before leaving WP1.
        waiting = [r for r in rows if r['state'] == 'WAITING']
        self.assertTrue(waiting and {r['target'] for r in waiting} == {140})
        self.assertLessEqual(abs(waiting[-1]['altitude'] - 140), 1)
        leg2 = [r for r in rows if r['index'] == 2]
        leave = next(r for r in leg2 if r['speed'] > 0.5)
        self.assertGreaterEqual(leave['altitude'], 225)
        self.assertEqual(leg2[0]['target'], 250)
        # The final approach descends to Y 120; the anchor finishes it, then ARRIVED.
        final = next(r for r in leg2 if r['target'] == 120)
        self.assertGreater(final['speed'], 5)
        g = sim.lua.globals()
        self.assertFalse(sim.ap.active)
        self.assertEqual(sim.ap.arrivalAltitude, 120)
        self.assertEqual(g.SIM.controls.targets.altitude, 120)
        g.SIM.io.positionAnchor.state = 'ANCHORED'
        state = sim.lua.eval('function() return SIM.ap:reportedState(SIM.io) end')
        change = sim.lua.eval('function() local c=SIM.ap:altitudeSnapshot(SIM.io) return c and c.phase,c and c.abortable end')
        g.SIM.io.vessel.altitude = 128
        self.assertEqual(state(), 'ARRIVAL', 'not ARRIVED more than 5 blocks above the destination Y')
        self.assertEqual(tuple(change()), ('ANCHORED', True))
        # Within 5 blocks the run is complete: ARRIVED, no altitude status, logged once.
        sim.lua.execute("LOGS={};os.__amaryllisLog=function(m) LOGS[#LOGS+1]=m end")
        g.SIM.io.vessel.altitude = 124.5
        self.assertEqual(state(), 'ARRIVED')
        self.assertIsNone(change()[0])
        # Altitude hold finishes the last blocks; moving off again does not bring the
        # descent status (or the AP page) back.
        for y in (126, 128, 112, 120.2):
            g.SIM.io.vessel.altitude = y
            self.assertEqual(state(), 'ARRIVED', y)
            self.assertIsNone(change()[0], y)
        self.assertEqual(list(g.LOGS.values()), ['Core autopilot: ARRIVED: WP2; RUN COMPLETE'])
        self.assertEqual(g.SIM.controls.targets.altitude, 120, 'altitude hold keeps the destination Y')

    def test_sharp_turn_pivots_at_cruise_or_waits_at_its_own_y_when_chosen(self):
        # WP1 (Y 140) turns 120 degrees: guidance stops there either way. Left on the
        # pivot she stops, turns and continues at cruise Y 250 with no wait; chosen to
        # stop and wait, she descends to Y 140 on the approach and waits for CONTINUE.
        r = math.radians(120)
        entries = [(3000, 0, 10, 140), (3000 + 3000 * math.cos(r), 3000 * math.sin(r), 10, 120)]
        sim, rows, messages, _ = self.cruise_flight(entries)
        self.assertNotIn('WAITING', {row['state'] for row in rows})
        self.assertTrue(any('STOP AND PIVOT AT WP1: TURN 120 DEG, PIVOT ABOVE 90' in m for m in messages), messages)
        self.assertEqual({row['target'] for row in rows if row['index'] == 1 and row['altitude'] >= 225}, {250})
        pivot = [row for row in rows if row['index'] == 2 and row['state'] == 'ALIGN']
        self.assertTrue(pivot and {row['target'] for row in pivot} == {250}, 'the pivot stays at cruise Y')
        sim, rows, messages, _ = self.cruise_flight(entries, stops=(1,))
        waiting = [row for row in rows if row['state'] == 'WAITING']
        self.assertTrue(waiting and {row['index'] for row in waiting} == {1}, 'she waits at WP1')
        self.assertEqual({row['target'] for row in waiting}, {140}, 'at its own Y')
        self.assertIn('Core autopilot: APPROACH WP1: ALTITUDE TO Y 140.0', messages)

    def test_final_approach_locks_the_current_waypoint_choice(self):
        # A 120 degree turn at WP1: she glides in and enters final approach. From then
        # WP1's AT WP choice is locked (core refuses it, the snapshot marks it) unless
        # final_choice_override is on. The override is a checkbox setting.
        r = math.radians(120)
        sim = Sim(self.lua(), PlanarPlant(heading=90), [(1000, 0, 10), (1000 + 1000 * math.cos(r), 1000 * math.sin(r), 10), (0, 3000, 10)])
        choose = sim.lua.eval('function(stop) return SIM.ap:setWaypointStop(stop,1) end')
        snap = sim.lua.eval("""function(at) local e=SIM.ap:snapshot(SIM.io,SIM.controls,at).route.entries[1]
            return e.choiceLocked,e.lockReason end""")
        sim.run(1)
        self.assertTrue(choose(True)[0], 'open before final approach')
        self.assertIsNone(snap(1)[0])
        seen = []
        step = sim.plant.step

        def hooked(*args):
            if sim.ap.course and sim.ap.course.final and sim.ap.route.index == 1 and not seen:
                at = (len(sim.log) + 1) * sim.dt
                seen.append((tuple(choose(False)), tuple(snap(at))))
                sim.lua.globals().SIM.io.config.navigation.autopilot.final_choice_override = 1
                seen.append((tuple(choose(True)), tuple(snap(at))))
                sim.lua.globals().SIM.io.config.navigation.autopilot.final_choice_override = 0
            return step(*args)
        sim.plant.step = hooked
        sim.run(400)
        self.assertTrue(seen, 'she reached final approach to WP1')
        (refused, locked), (allowed, open_) = seen
        self.assertEqual(refused, (False, 'FINAL APPROACH TO WP1'))
        self.assertEqual(locked, (True, 'FINAL APPROACH TO WP1'))
        self.assertTrue(allowed[0], 'the override lifts the lock')
        self.assertIsNone(open_[0])
        entry = sim.lua.eval("""function() for _,e in ipairs(require('avionics.flight.settings').entries(SIM.io.config)) do
            if e.key=='nav_autopilot_final_choice_override' then return e.toggle,e.value,e.group end end end""")()
        self.assertEqual(tuple(entry), (True, 0, 'NAV AUTOPILOT'))

    def test_wait_altitude_status_ends_once_reached(self):
        # Waiting at a stop waypoint: the descent status shows until she is within 5
        # blocks of its Y, then stays gone while altitude hold settles her.
        self.lua().execute("""
local R=require('avionics.route_guidance');local AP=require('avionics.autopilot')
local entry={name='WP1',x=100,z=0,altitude=140}
local ap={config=clone(CONFIG),course={waitAnchored=true},route={index=1,entries={entry,{name='WP2',x=900,z=0}}}}
local io={positionAnchor={active=true}}
local function wait(y)
 local controls={targets={}}
 R.wait(ap,io,1,controls,{altitude=y,position={x=100,z=0},heading=90},entry,AP)
 return ap.altitudeStatus and ap.altitudeStatus.direction or nil,controls.targets.altitude
end
local d,target=wait(160);assert(d=='DESCENT' and target==140)
assert(wait(146)=='DESCENT','more than 5 blocks above')
assert(wait(144.5)==nil,'within 5 blocks: done')
for _,y in ipairs({146,150,136,140.3}) do local d2,t2=wait(y);assert(d2==nil and t2==140,y) end
-- An approach abort stays in force after the stop hands over to the anchor.
ap.config.navigation={autopilot={cruise_altitude_enabled=1,cruise_altitude=250}}
ap.route.altitudeAbort=1
local abortedDirection,abortedTarget=wait(245)
assert(abortedDirection==nil and abortedTarget==250)
-- The next wait (another waypoint) starts fresh.
ap.route.index=2;local e2={name='WP2',x=900,z=0,altitude=200}
local controls={targets={}};R.wait(ap,io,1,controls,{altitude=160,position={x=900,z=0},heading=90},e2,AP)
assert(ap.altitudeStatus and ap.altitudeStatus.direction=='CLIMB')
""")

    def test_abort_descent_keeps_cruise_through_anchored_arrival(self):
        sim, rows, messages, aborted = self.cruise_flight(
            [(3000, 0, 10, 120)], abort_on=lambda r: r['phase'] == 'APPROACH' and r['altitude'] < 245)
        at, result = aborted[0]
        self.assertEqual(result, (True, 'DESCENT ABORTED'))
        after = [r for r in rows if r['t'] > at and r['index'] == 1]
        flying = [r for r in after if r['state'] != 'ARRIVAL']
        self.assertTrue(flying and {r['target'] for r in flying} == {250}, 'back to cruise')
        self.assertTrue(all(r['phase'] == 'ABORTED' and not r['abortable'] for r in flying))
        self.assertIn('Core autopilot: DESCENT ABORTED; HOLDING CRUISE Y 250.0', messages)
        # Arrival hands off to the anchor at the same cruise target.
        g = sim.lua.globals()
        self.assertFalse(sim.ap.active)
        self.assertEqual((g.SIM.controls.targets.altitude, sim.ap.arrivalAltitude), (250, 250))
        self.assertTrue(g.SIM.io.positionAnchor.active)

    def test_altitude_abort_when_anchored_holds_height_and_other_rules(self):
        self.lua().execute("""
CRUISE_ALTITUDE_ON=true
-- After final arrival: the anchor holds her; ABORT holds the present height.
local ap=course_fixture(90,0,0,{{2000,0,10,120}})
ALTITUDE=250;sim_step(.5,0,0,90,0,0);ap.course.mode='TRACK';ap.state='CRUISE'
ALTITUDE=231;assert(sim_step(1,1995,0,90,0,0))
assert(not ap.active and ap.arrivalAltitude==120 and SIM.controls.targets.altitude==120)
local c=ap:altitudeSnapshot(SIM.io)
assert(c.phase=='ANCHORED' and c.direction=='DESCENT' and c.target==120 and c.abortable)
SIM.io.positionAnchor.state='ANCHORED';assert(ap:reportedState(SIM.io)=='ARRIVAL')
ALTITUDE=201.5;sample(SIM.io,2,1995,0,90,0,0)
local ok,why=ap:abortAltitudeChange(SIM.io,SIM.controls)
assert(ok and why=='DESCENT HELD' and SIM.controls.targets.altitude==201.5 and ap.arrivalAltitude==201.5)
assert(ap:reportedState(SIM.io)=='ARRIVED' and ap:altitudeSnapshot(SIM.io)==nil)
assert(not ap:abortAltitudeChange(SIM.io,SIM.controls),'nothing left to abort')

-- Waiting at a stop waypoint: ABORT holds her there; the wait keeps the held height.
ALTITUDE=250
ap=course_fixture(90,0,0,{{2000,0,10,140},{4000,0,10,120}})
assert(ap:setWaypointStop(true,1));sim_step(.5,0,0,90,0,0);ap.course.mode='TRACK';ap.state='CRUISE'
ALTITUDE=200;assert(sim_step(1,1995,0,90,0,0))
assert(ap.state=='WAITING' and SIM.controls.targets.altitude==140)
assert(ap:altitudeSnapshot(SIM.io).phase=='ANCHORED')
assert(select(2,ap:abortAltitudeChange(SIM.io,SIM.controls))=='DESCENT HELD')
ALTITUDE=199;sim_step(2,1995,0,90,0,0)
assert(SIM.controls.targets.altitude==200 and ap.route.altitudeHold.y==200 and ap:altitudeSnapshot(SIM.io)==nil)
-- The checkpoint keeps it; restore validates it.
local saved=ap:checkpoint()
assert(saved.route.altitudeHold.index==1 and AP.new(SIM.io.config):restore(saved))
local function restores(change) local copy=clone(saved);change(copy);return AP.new(SIM.io.config):restore(copy) end
assert(not restores(function(x) x.route.altitudeHold={index=1} end))
assert(not restores(function(x) x.route.altitudeAbort=9 end))
assert(restores(function(x) x.route.altitudeAbort=2 end))

-- A destination above cruise: cruise en route, then ABORT CLIMB on the approach.
ALTITUDE=250
ap=course_fixture(90,0,0,{{3000,0,10,270}})
sim_step(.5,0,0,90,0,0);ap.course.mode='TRACK';ap.state='CRUISE';ap.speedTarget=10
assert(sim_step(1,1000,0,90,10,0) and SIM.controls.targets.altitude==250)
assert(sim_step(1.5,2900,0,90,6,0) and SIM.controls.targets.altitude==270)
c=ap:altitudeSnapshot(SIM.io);assert(c.phase=='APPROACH' and c.direction=='CLIMB')
assert(select(2,ap:abortAltitudeChange(SIM.io,SIM.controls))=='CLIMB ABORTED' and SIM.controls.targets.altitude==250)

-- Cruise above the ceiling is clamped to it; with cruise altitude off, the
-- route flies at the entry's Y from the start, as before.
local config=clone(CONFIG);assert(require('avionics.navigation_settings').ensure(config))
config.navigation.autopilot.cruise_altitude=300
assert(require('avionics.route_guidance').cruiseAltitude(config,config.navigation.autopilot)==config.altitude_control.altitude_ceiling)
config.navigation.autopilot.cruise_altitude_enabled=0
assert(require('avionics.route_guidance').cruiseAltitude(config,config.navigation.autopilot)==nil)
CRUISE_ALTITUDE_ON=false;ALTITUDE=160
ap=course_fixture(90,0,0,{{2000,0,10,180}})
assert(SIM.controls.targets.altitude==180 and ap:altitudeSnapshot(SIM.io)==nil)
ALTITUDE=nil
""")

    def test_cancel_settles_speed_rotation_and_altitude_before_handover(self):
        # Cancel mid-turn at cruise: speed comes down to zero, the turn stops, the
        # altitude locks, and only then does the pilot get control.
        r = math.radians(20)
        entries = [(2000, 0, 10), (2000 + 2000 * math.cos(r), 2000 * math.sin(r), 10)]
        plant = PlanarPlant(heading=90)
        sim = Sim(self.lua(), plant, entries)
        sim.lua.execute("""LOGS={};os.__amaryllisLog=function(m) LOGS[#LOGS+1]=m end
            SIM.controls.modes.throttle='SEL';SIM.controls.targets.speed=7""")
        disengage = sim.lua.eval('function(at) return SIM.ap:disengage(SIM.io,SIM.controls,"AP CANCELLED FROM NAVIGATOR",at) end')
        handover = sim.lua.eval('function(at) return SIM.ap:handoverSnapshot(at) end')
        sent = []
        step = plant.step

        def hooked(*args):
            at = (len(sim.log) + 1) * sim.dt
            course = sim.ap.course
            # Cancel once she is turning on the arc (planned at 0.45 deg/s) faster than 0.3 deg/s.
            yaw = (sim.log[-1]['heading'] - sim.log[-2]['heading']) / sim.dt if len(sim.log) > 1 else 0
            if not sent and course is not None and course.arc is not None and abs(yaw) > 0.3:
                sent.append((at, tuple(disengage(at)), plant.speed, yaw))
            return step(*args)
        plant.step = hooked
        log = sim.run(900)
        at, result, speed, yaw = sent[0]
        self.assertEqual(result, (True, 'HANDOVER STARTED'))
        self.assertGreater(speed, 5, 'cancelled at cruise, during the turn arc')
        during = [row for row in log if row['t'] > at and row['active']]
        self.assertTrue(during and {row['state'] for row in during} == {'HANDOVER'})
        self.assertEqual({row['target'] for row in during}, {0.0}, 'SEL speed 0 throughout')
        last = log[-1]
        self.assertFalse(last['active'], 'handed over')
        self.assertLess(abs(last['speed']), 0.2)
        self.assertLess(last['t'] - at, 60)
        # Turn stopped: the last 2 s of heading change under 0.3 deg/s.
        settled = [row['heading'] for row in log if row['t'] >= last['t'] - 2]
        self.assertLess(abs(settled[-1] - settled[0]) / 2, 0.3)
        controls = sim.lua.globals().SIM.controls
        self.assertEqual(controls.modes.heading, 'SEL')
        self.assertAlmostEqual(controls.targets.heading, last['heading'] % 360, delta=0.5)
        self.assertEqual(controls.targets.speed, 0)
        self.assertEqual((controls.targets.altitude, controls.altitudeHandover), (160, None))
        messages = list(sim.lua.globals().LOGS.values())
        self.assertIn('Core autopilot: HANDOVER: ALTITUDE LOCKED Y 160.0', messages)
        self.assertTrue(any(m.startswith('Core autopilot: HANDOVER: HEADING LOCKED') for m in messages))
        self.assertIn('Core autopilot: AP HANDED OVER; PILOT IN CONTROL', messages)
        # COMPLETE stays in the snapshot for 2 s, then clears.
        shown = handover(last['t'] + 1.9)
        self.assertTrue(shown.complete and shown.altitude.done and shown.speed.done and shown.heading.done)
        self.assertIsNone(handover(last['t'] + 2.1))

    def test_handover_conditions_skip_and_early_end(self):
        self.lua().execute("""
local function start(vs)
 local ap=course_fixture(90,0,0,{{2000,0,10},{4000,0,10}})
 SIM.controls.targets.altitude=200
 assert(select(2,ap:disengage(SIM.io,SIM.controls,'TEST',1))=='HANDOVER STARTED')
 assert(ap.active and ap.state=='HANDOVER' and SIM.controls.altitudeHandover==true)
 assert(ap:checkpoint()==nil,'a reboot does not resume a cancelled route')
 return ap
end
local function step(ap,at,heading,vs,speed,altitude)
 sample(SIM.io,at,0,0,heading,speed or 0,0)
 SIM.io.vessel.verticalSpeed=vs or 0;SIM.io.vessel.altitude=altitude or 160
 return ap:update(SIM.io,at,SIM.controls)
end
-- Altitude: vertical speed held under 0.2 b/s for 2 s locks her altitude. She
-- turns at 1 deg/s and moves at 1 b/s meanwhile, so nothing else settles.
local ap=start()
local function turning(t) return 90+(t-2) end
for _,x in ipairs({{2,.5},{3,.15},{4,.25},{4.5,.1},{6,.1}}) do step(ap,x[1],turning(x[1]),x[2],1) end
assert(not ap.handover.altitude.done,'1.5 s under the limit is not enough')
step(ap,6.5,turning(6.5),.1,1,163.4)
assert(ap.handover.altitude.done and ap.handover.altitude.locked==163.4)
assert(SIM.controls.targets.altitude==163.4 and SIM.controls.altitudeHandover==nil,'normal hold at the locked altitude')
assert(not ap.handover.heading.done and not ap.handover.speed.done)
-- Rotation: at 1 deg/s the heading target follows her; stopped for 2 s it locks.
local proxy=step(ap,7,95,0,1)
assert(math.abs(ap.handover.heading.value-1)<1e-9 and proxy.targets.heading==95 and not ap.handover.heading.done)
for _,t in ipairs({7.5,8,9,9.5}) do step(ap,t,95,0,1) end
assert(ap.handover.heading.done and ap.handover.heading.locked==95)
-- Speed is still above the limit: no handover yet; the AP flies SEL 0 on the locked heading.
proxy=step(ap,10,95,0,1)
assert(ap.active and proxy.modes.throttle=='SEL' and proxy.targets.speed==0 and proxy.targets.heading==95)
-- X hands over at once: pilot levers, selections kept, no locks added.
local ok,why=ap:skipHandover(SIM.io,SIM.controls)
assert(ok and why=='PILOT IN CONTROL' and not ap.active and ap.handover==nil and ap.reason=='HANDOVER SKIPPED; PILOT IN CONTROL')
assert(not ap:skipHandover(SIM.io,SIM.controls),'nothing left to skip')

-- X before the altitude locks: altitude hold returns to the route's target.
ap=start();step(ap,2,90,.5)
assert(ap:skipHandover(SIM.io,SIM.controls) and SIM.controls.targets.altitude==200 and SIM.controls.altitudeHandover==nil)

-- A second cancel (Navigator CANCEL AP) during the handover hands over at once.
ap=start()
local F=require('avionics.flight').new(SIM.io.config);F.controls=SIM.controls
assert(F:request(SIM.io,{type='ap_disengage'},2) and not ap.active and ap.handover==nil)
-- ... and through Flight:request the first cancel starts one; the X action skips it.
ap=start();ap:cancel(SIM.io,SIM.controls,'RESET')
ap=course_fixture(90,0,0,{{2000,0,10},{4000,0,10}});F=require('avionics.flight').new(SIM.io.config);F.controls=SIM.controls
assert(F:request(SIM.io,{type='ap_disengage'},1) and ap.state=='HANDOVER')
assert(F:request(SIM.io,{type='ap_handover_skip'},2) and not ap.active)
assert(not F:request(SIM.io,{type='ap_handover_skip'},2))

-- Lost telemetry during a handover hands over at once instead of retrying.
ap=start();SIM.io.identityReady=false
local out=step(ap,2,90)
assert(out==SIM.controls and not ap.active and ap.reason=='HANDOVER ENDED EARLY: CORE IDENTITY UNVERIFIED')
SIM.io.identityReady=true

-- Waiting on a waypoint anchor is already stopped and held: cancel is immediate.
ap=course_fixture(90,0,0,{{2000,0,10},{4000,500,10}})
assert(ap:setWaypointStop(true,1));sim_step(.5,0,0,90,0,0)
ap.course.mode='TRACK';ap.state='CRUISE';assert(sim_step(1,1995,2,90,0,0))
assert(ap.state=='WAITING')
assert(ap:disengage(SIM.io,SIM.controls,'TEST',2) and not ap.active and ap.handover==nil)

-- A completed handover: COMPLETE for 2 s, closable with X.
ap=start()
for t=2,5,.5 do step(ap,t,90) end
assert(not ap.active and ap.handover.complete)
assert(ap:snapshot(SIM.io,SIM.controls,6).handover.complete)
local ok,why=ap:skipHandover(SIM.io,SIM.controls)
assert(ok and why=='HANDOVER CLOSED' and ap:snapshot(SIM.io,SIM.controls,6).handover==nil)
""")

    def test_waiting_survives_reboot_and_anchor_release_ends_the_route(self):
        self.lua().execute("""
local function waitingAtFirst()
 local ap=course_fixture(90,0,0,{{2000,0,10},{4000,500,10}})
 assert(ap:setWaypointStop(true,1))
 sim_step(.5,0,0,90,0,0)
 ap.course.mode='TRACK';ap.state='CRUISE'
 SIM.controls.targets.speed=6;SIM.controls.request=.5
 assert(sim_step(1,1995,2,90,0,0))
 assert(SIM.controls.targets.speed==0 and SIM.controls.request==0,'waiting clears pilot drive')
 assert(ap.active and ap.state=='WAITING' and ap.route.waiting==true and ap.route.index==1)
 local anchor=SIM.io.positionAnchor
 assert(anchor.active and anchor.point.x==2000 and anchor.point.z==0)
 assert(ap:snapshot(SIM.io,SIM.controls,1).state=='WAITING')
 return ap
end

-- Reboot without and with the anchor restored: the restored route waits at WP1.
for _,anchorRestored in ipairs({false,true}) do
 local ap=waitingAtFirst()
 local saved=ap:checkpoint()
 assert(saved.route.waiting==true and saved.route.entries[1].stop==true and saved.route.entries[2].stop==nil)
 local again=AP.new(SIM.io.config)
 assert(again:restore(saved))
 SIM.ap=again;SIM.io.autopilot=again
 if not anchorRestored then SIM.io.positionAnchor=nil end
 assert(sim_step(2,1996,2,90,0,0))
 assert(again.state=='WAITING' and again.route.index==1)
 assert(SIM.io.positionAnchor.active and SIM.io.positionAnchor.point.x==2000)
 local ok,why=again:continueRoute(SIM.io,SIM.controls,3)
 assert(ok and why=='CONTINUING TO WP2' and again.route.index==2 and again.state=='ALIGN')
 assert(not SIM.io.positionAnchor.active and again.route.waiting==nil)
 assert(not again:continueRoute(SIM.io,SIM.controls,3),'continue only while waiting')
end

-- The pilot releases the anchor during the wait: the route ends, nothing re-anchors.
local ap=waitingAtFirst()
SIM.io.positionAnchor:cancel(SIM.controls)
assert(sim_step(2,1996,2,90,0,0))
assert(not ap.active and ap.reason=='ANCHOR RELEASED WHILE WAITING AT WP1')
assert(not SIM.io.positionAnchor.active)

-- Checkpoint validation: the choice is a boolean, and a wait needs a next waypoint.
local saved=waitingAtFirst():checkpoint()
local function restores(change) local c=clone(saved);change(c);return AP.new(SIM.io.config):restore(c) end
assert(restores(function() end))
assert(not restores(function(c) c.route.entries[1].stop='yes' end))
assert(not restores(function(c) c.route.waiting=false end))
assert(not restores(function(c) c.route.index=2 end),'no wait at the last waypoint')

-- Per-waypoint choices: upcoming waypoints before the last only.
local ap=course_fixture(90,0,0,{{2000,0,10},{4000,0,10},{6000,0,10},{8000,0,10}})
for i=1,4 do assert(ap.route.entries[i].stop==nil,'a new route flies through every waypoint') end
assert(not ap:setWaypointStop('yes',2))
assert(not ap:setWaypointStop(true),'a waypoint index is required')
assert(ap:setWaypointStop(true,2) and ap.route.entries[2].stop==true and ap.route.entries[1].stop==nil)
assert(not ap:setWaypointStop(true,4),'the last waypoint always ends on the anchor')
assert(not ap:setWaypointStop(true,1.5) and not ap:setWaypointStop(true,0))
ap.route.index=2
assert(not ap:setWaypointStop(true,1),'a passed waypoint cannot change')
assert(ap:setWaypointStop(false,2) and ap.route.entries[2].stop==false)
-- Choices belong to the route: the next route starts with none, from the saved playlist.
ap:cancel(SIM.io,SIM.controls,'TEST')
assert(ap:engage(SIM.io,SIM.controls,5,true) and ap.route.entries[2].stop==nil)
assert(ap.playlist[2].stop==nil,'the saved playlist is not marked')
ap:cancel(SIM.io,SIM.controls,'TEST')
ap.draft=ap.playlist[1]
assert(ap:engage(SIM.io,SIM.controls,6) and ap.route.entries[1].stop==nil,'single destinations never wait')

-- DIRECT TO: any other waypoint, from her present position, re-aligning.
local ap=course_fixture(90,0,0,{{2000,0,10},{4000,500,10},{6000,0,10}})
sim_step(.5,0,0,90,0,0)
ap.course.mode='TRACK';ap.state='CRUISE';ap.course.stopIndex=1
sample(SIM.io,1,300,20,90,10,0)
assert(not ap:directTo(SIM.io,SIM.controls,1,1),'not the current waypoint')
assert(not ap:directTo(SIM.io,SIM.controls,1,4) and not ap:directTo(SIM.io,SIM.controls,1,'2'))
local ok,why=ap:directTo(SIM.io,SIM.controls,1,3)
assert(ok and why=='DIRECT TO WP3' and ap.route.index==3 and ap.state=='ALIGN')
assert(ap.start.x==300 and ap.start.z==20 and ap.course.stopIndex==nil)
assert(ap:directTo(SIM.io,SIM.controls,1,1) and ap.route.index==1,'earlier waypoints too')
-- From a wait: the anchor is released and the wait ends.
local ap=waitingAtFirst()
local ok,why=ap:directTo(SIM.io,SIM.controls,2,2)
assert(ok and ap.route.index==2 and ap.route.waiting==nil and not SIM.io.positionAnchor.active and ap.state=='ALIGN')

-- Core's operator actions reach the autopilot through Flight:request.
local ap=waitingAtFirst()
local F=require('avionics.flight').new(SIM.io.config);F.controls=SIM.controls
assert(F:request(SIM.io,{type='ap_waypoint_stop',index=1,stop=false},2) and ap.route.entries[1].stop==false)
assert(not F:request(SIM.io,{type='ap_waypoint_stop',stop=true},2),'no route-wide choice')
assert(not F:request(SIM.io,{type='ap_waypoint_stop',stop='no'},2))
assert(not F:request(SIM.io,{type='ap_waypoint_stop',index=2,stop=true},2),'the last waypoint cannot stop')
F.emergency.latched=true
assert(select(2,F:request(SIM.io,{type='ap_continue'},2))=='SYSTEMS OPERATION IN PROGRESS' and ap.route.waiting)
F.emergency.latched=nil
local ok,why=F:request(SIM.io,{type='ap_continue'},2)
assert(ok and why=='CONTINUING TO WP2' and ap.route.index==2)
assert(select(2,F:request(SIM.io,{type='ap_continue'},2))=='NOT WAITING AT A WAYPOINT')
F.emergency.latched=true
assert(select(2,F:request(SIM.io,{type='ap_direct',index=1},2))=='SYSTEMS OPERATION IN PROGRESS' and ap.route.index==2)
F.emergency.latched=nil
assert(F:request(SIM.io,{type='ap_direct',index=1},2) and ap.route.index==1)
""")

    def test_short_outage_resumes_tracking_and_long_outage_realigns(self):
        _, short = self.fly(PlanarPlant(heading=90), [(3000, 0, 10)], outage=(150, 153))
        modes = [r['mode'] for r in short if r['t'] > 153 and r['mode']]
        self.assertEqual(modes[0], 'TRACK')
        self.assertNotIn('ALIGN', modes)
        self.assertTrue(any(not r['ok'] for r in short), 'the outage suspended guidance')
        _, long = self.fly(PlanarPlant(heading=90), [(3000, 0, 10)], outage=(150, 165))
        after = [r['mode'] for r in long if r['t'] > 165 and r['mode']]
        self.assertEqual(after[0], 'ALIGN')

    def test_final_overshoot_hands_to_anchor_without_turnback(self):
        self.lua().execute("""
for _,offset in ipairs({15,25,36,300,-25,-300}) do
 local ap=course_fixture(90,0,0,{{2000,0,10}})
 sim_step(.5,0,0,90,0,0)
 ap.course.mode='TRACK';ap.state='CRUISE';ap.speedTarget=10
 SIM.controls.modes.heading='SEL';SIM.controls.targets.heading=0
 sim_step(1,2001,offset,90,10,0)
 local anchor=SIM.io.positionAnchor
 assert(not ap.active and ap.state=='ARRIVAL' and anchor.active)
 assert(anchor.point.x==2000 and anchor.point.z==0,'anchor must target the actual destination')
 assert(ap.headingTarget==90 and SIM.controls.targets.heading==90,'anchor approach retains current heading')
 assert(ap:reportedState(SIM.io)=='ARRIVAL','handover is not settled arrival')
 assert(ap:snapshot(SIM.io,SIM.controls,1).state=='ARRIVAL')
 local Debug=require('avionics.debug_recorder')
 local recorder=Debug.new({clock=function() return 1 end});recorder.enabled=true;recorder.sequence=0
 recorder:capture({},SIM.io,1,{})
 assert(recorder.queue[1]:find(',ARRIVAL,0,',1,true),'recordings must report approach, not completed arrival')
 anchor.state='ANCHORED'
 assert(ap:reportedState(SIM.io)=='ARRIVED')
 assert(ap:snapshot(SIM.io,SIM.controls,1).state=='ARRIVED')
 anchor.active=false
 assert(ap:reportedState(SIM.io)=='OFF')
end
""")

    def test_offset_turn_starts_at_planned_station_without_waiting_for_inbound(self):
        self.lua().execute("""
local R=require('avionics.route_guidance')
for _,offset in ipairs({25,-25,55,-55,80,-80,300}) do
 local angle=math.rad(20)
 local ap=course_fixture(90,0,0,{{2000,0,10},{2000+2000*math.cos(angle),2000*math.sin(angle),10}})
 sim_step(.5,0,0,90,10,0)
 ap.course.mode='TRACK';ap.state='CRUISE';ap.speedTarget=10
 local tuning=require('avionics.navigation_settings').values(SIM.io.config,'autopilot')
 local plan=R.turnPlan(ap.start,ap.route.entries[1],ap.route.entries[2],10,tuning)
 -- The turn starts TURN_ANTICIPATION_SECONDS of travel at the turn speed (10 b/s,
 -- her closing speed) before the arc's tangent point.
 local lead=R.turnLead(plan,10)+math.min(10,plan.speed)*R.TURN_ANTICIPATION_SECONDS
 sim_step(1,2000-lead-1,offset,90,10,0)
 assert(ap.route.index==1,'do not start before the scheduled station')
 sim_step(1.5,2000-lead+.5,offset,90,10,0)
 assert(ap.active and ap.route.index==2 and ap.course.mode=='TRACK','turn station advances without convergence delay')
 assert(not SIM.io.positionAnchor or not SIM.io.positionAnchor.active)
 if math.abs(offset)<=60 then assert(ap.course.arc,'normal residual offsets join the planned arc')
 else
  assert(not ap.course.arc and not ap.course.turnUntil,'large offset uses outbound tracking without an invented late arc')
  assert(ap.course.quality<1 or math.abs(ap.crossTrack)<=tuning.quality_offset_blocks,'outbound tracking applies its normal quality limit')
 end
end
""")

    def test_consecutive_fast_shallow_turns_keep_scheduled_entries(self):
        angle = math.radians(20)
        p1 = (3000, 0)
        p2 = (p1[0] + 1500 * math.cos(angle), p1[1] + 1500 * math.sin(angle))
        p3 = (p2[0] + 3000 * math.cos(2 * angle), p2[1] + 3000 * math.sin(2 * angle))
        entries = [(p1[0], p1[1], 25), (p2[0], p2[1], 25), (p3[0], p3[1], 25)]
        sim, log = self.fly(PlanarPlant(heading=90), entries, seconds=900, noise=.08)
        self.assertTrue(self.anchor_handover(log), log[-1])
        third = next(row for row in log if row['index'] == 3)
        remaining = (p2[0] - third['x']) * math.cos(angle) + (p2[1] - third['z']) * math.sin(angle)
        lead = 25 / math.radians(.6) * math.tan(angle / 2)
        self.assertGreaterEqual(remaining, lead - 30, 'the second arc must not wait for inbound convergence')
        self.assertNotIn('ALIGN', {row['mode'] for row in log if row['index'] > 1})

    def test_velocity_filter_rebases_on_backward_clock_and_keeps_duplicates_inert(self):
        self.lua().execute("""
local R=require('avionics.route_guidance');local s={}
R.filterVelocity(s,{at=100,linearVelocity={x=8,z=1}})
local x,z=R.filterVelocity(s,{at=50,linearVelocity={x=0,z=0}})
assert(x==0 and z==0 and #s.velocitySamples==1 and s.velocityAt==50)
R.filterVelocity(s,{at=50,linearVelocity={x=99,z=99}})
assert(s.vx==0 and s.vz==0 and #s.velocitySamples==1)
local x2,z2=R.filterVelocity(s,{at=54,linearVelocity={x=2,z=3}})
assert(x2==2 and z2==3 and #s.velocitySamples==1,'long gaps also reset the filter')
""")

    def test_alignment_cannot_complete_from_settling_before_a_sample_gap(self):
        self.lua().execute("""
local ap=course_fixture(90,0,0,{{2000,0,10}})
for _,at in ipairs({.5,1,1.5,2}) do sim_step(at,0,0,90,0,0) end
assert(ap.course.mode=='ALIGN')
sim_step(10,0,0,90,0,0)
assert(ap.course.mode=='ALIGN' and ap.course.alignSince==nil)
sim_step(10.5,0,0,90,0,0)
assert(ap.course.mode=='ALIGN' and ap.course.alignSince==10.5)
""")

    def test_recording_columns_report_course_guidance(self):
        lua = self.lua()
        lua.execute("""
local ap=course_fixture(90,0,0,{{2000,0,10}})
sim_step(.5,0,0,90,0,0)
local Debug=require('avionics.debug_recorder')
local recorder=Debug.new({clock=function() return 1 end});recorder.enabled=true;recorder.sequence=0
SIM.io.vessel.linearVelocity={x=3,y=0,z=.5}
recorder:capture({},SIM.io,1,{})
local row=recorder.queue[1]
local tail=row:match((',([^,\\n]*)'):rep(30)..'\\n$')
assert(tail,'guidance columns present')
local cells={};for cell in (row:gsub('\\n$','')..','):gmatch('([^,]*),') do cells[#cells+1]=cell end
local n=#cells-13  -- the prop reading and brake columns follow the guidance columns
assert(cells[n-15]=='ALIGN','course mode')
assert(math.abs(tonumber(cells[n-2])-0.5)<1e-9,'sideways speed from vessel velocity: right of a ship heading east is south (+z)')
assert(math.abs(tonumber(cells[n-3])-(math.deg(math.atan2(3,-.5))%360))<1e-6,'course over ground')
""")


    def test_recording_columns_report_main_prop_bearings(self):
        self.lua().execute("""
local ap=course_fixture(90,0,0,{{2000,0,10}})
sim_step(.5,0,0,90,0,0)
local thrust=SIM.io.thrust
thrust.units['primary-left']={statusAt=0.6,status={seq=41,readings={
  {name='a',speedRaw=31,thrustRaw=1200,validity={speedRaw=true,thrustRaw=true}},
  {name='b',speedRaw=29,thrustRaw=800,validity={speedRaw=true,thrustRaw=true}},
  {name='c',validity={speedRaw=false,thrustRaw=false}}}}}
thrust.units['primary-right']={statusAt=0.2,status={seq=40,readings={}}}
local Debug=require('avionics.debug_recorder')
local recorder=Debug.new({clock=function() return 1 end});recorder.enabled=true;recorder.sequence=0
recorder:capture({},SIM.io,1,{})
local cells={};for cell in (recorder.queue[1]:gsub('\\n$','')..','):gmatch('([^,]*),') do cells[#cells+1]=cell end
local n=#cells-3  -- the brake columns follow the prop readings
local unpack=table.unpack or unpack
local left={unpack(cells,n-9,n-5)}
local right={unpack(cells,n-4,n)}
assert(left[1]=='31' and left[2]=='2000' and left[3]=='2','first valid speed, summed thrust, valid bearing count')
assert(tonumber(left[4]) and math.abs(tonumber(left[4])-0.4)<1e-9 and left[5]=='41','status age and sequence')
assert(right[1]=='' and right[2]=='' and right[3]=='' and tonumber(right[4]) and math.abs(tonumber(right[4])-0.8)<1e-9 and right[5]=='40','a side without valid readings still fills its five cells')
""")

class NavigatorPhaseTests(unittest.TestCase):
    def test_four_chevrons_map_course_states(self):
        from tests.test_builder import LuaRuntime
        from pathlib import Path
        root = Path(__file__).resolve().parents[1]
        lua = LuaRuntime(unpack_returned_tuples=True)
        P = lua.execute((root / 'source/library/packages/navigation/pixels.lua').read_text(encoding='utf-8'))
        purple = P.colors['purple']
        def lit(state):
            f = P.new()
            lua.eval('function(f, state) f:phases(state) end')(f, state)
            # Count purple across each chevron's fill row; labels cover only part of it.
            def filled(i):
                return sum(f.rows[34][x] == purple for x in range(5 + i * 84 + 12, 5 + i * 84 + 72)) > 20
            return [i for i in range(4) if filled(i)]
        expected = {'ALIGN': [0], 'ACCEL': [1], 'CRUISE': [1],
                    'DECEL': [2], 'ARRIVAL': [3], 'ARRIVED': [3], 'WAITING': [3], 'RETRYING (2)': []}
        for state, chevrons in expected.items():
            with self.subTest(state=state):
                self.assertEqual(lit(state), chevrons)

    def test_third_chevron_reads_final_on_final_approach(self):
        from tests.test_builder import LuaRuntime
        from pathlib import Path
        root = Path(__file__).resolve().parents[1]
        lua = LuaRuntime(unpack_returned_tuples=True)
        lua.execute("""
P=assert(load(...))()
local labels={}
function P:center(x,y,w,text) labels[#labels+1]=text end
function phaseLabels(state,final) labels={};P.new():phases(state,final);return table.concat(labels,',') end
""", (root / 'source/library/packages/navigation/pixels.lua').read_text(encoding='utf-8'))
        labels = lua.globals().phaseLabels
        self.assertEqual(labels('DECEL', True), 'ALIGN,CRUISE,FINAL,ARRIVAL')
        self.assertEqual(labels('DECEL', False), 'ALIGN,CRUISE,DECEL,ARRIVAL')
        self.assertEqual(labels('DECEL', None), 'ALIGN,CRUISE,DECEL,ARRIVAL')
        # Only DECEL is relabelled: arrival keeps ARRIVAL lit under its own name.
        self.assertEqual(labels('ARRIVAL', True), 'ALIGN,CRUISE,DECEL,ARRIVAL')


if __name__ == '__main__':
    unittest.main()
