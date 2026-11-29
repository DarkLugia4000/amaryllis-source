"""Measured propulsion model and the selected-zero brake that uses it.

propulsion_model.lua carries the chain fitted on 2026-11-28 from main-bearing
readings: output -> thrust (1.5 s rise / 2.5 s decay lag) -> hull acceleration
5.04e-6 * thrust - v / 4.8 s. These tests check the Lua module against an
independent Python implementation and the brake's use of it in thrust.lua.
"""
import math
import unittest

from tests import test_flight

C, RISE, DECAY, K, DRAG, RUNDOWN = 1.22e6, 1.5, 2.5, 5.04e-6, 4.8, .08


def reference_end_speed(v, u, T, h=.1):
    t = 0
    while t < 30:
        u = min(0, u + RUNDOWN * h) if u < 0 else max(0, u - RUNDOWN * h)
        goal = C * u
        tau = DECAY if abs(goal) < abs(T) or goal * T < 0 else RISE
        T = goal + (T - goal) * math.exp(-h / tau)
        v += (K * T - v / DRAG) * h
        t += h
        if u == 0 and abs(T) < 2e4:
            break
    return v


class PropulsionModelTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        test_flight.AutopilotTests.setUpClass()
        cls.base = test_flight.AutopilotTests

    def lua(self):
        return self.base('test_settings_validate_new_fields_and_keep_existing_values').runtime()

    def test_release_forecast_matches_the_reference_chain(self):
        lua = self.lua()
        model = lua.eval("require('avionics.propulsion_model')")
        for v, u, T in ((4.64, -.25, -14549), (7.22, -.29, -101607), (9.9, .32, 408000), (2.0, 0, 50000), (12.4, -.05, 60000)):
            with self.subTest(v=v, u=u, T=T):
                end = lua.eval("function(m,v,u,T) return (m.releaseEndSpeed(v,u,T)) end")(model, v, u, T)
                self.assertAlmostEqual(end, reference_end_speed(v, u, T), places=9)

    def test_fitted_steady_state_holds_cruise(self):
        # 0.32 output at cruise holds 9.9 b/s on run 0-1795875910958; the shipped
        # constants give 9.44 b/s there and tools/propulsion_fit.py's fit 9.55 b/s.
        self.assertAlmostEqual(K * C * .3203 * DRAG, 9.9, delta=.5)

    BRAKE = r"""
local ap,io,c,thrust=fixture()
local applied={left=.3,right=.3}
thrust.speedApplied=function() return {left=applied.left,right=applied.right} end
local seq=0
local function readings(total,at,mirror)
    seq=seq+1
    local sign=mirror and -1 or 1
    thrust.units['primary-left']={statusAt=at,status={seq=seq,available=true,readings={
        {name='l',thrustRaw=sign*total*2/3,speedRaw=0,validity={thrustRaw=true,speedRaw=true}}}}}
    thrust.units['primary-right']={statusAt=at,status={seq=seq,available=true,readings={
        {name='r',thrustRaw=sign*total/3,speedRaw=0,validity={thrustRaw=true,speedRaw=true}}}}}
end
local function cruise(at,mirror)
    c.targets.speed=10;c.modes.throttle='SEL'
    applied.left,applied.right=.32,.32;readings(400000,at,mirror)
    sample(io,at,0,0,90,9.9,0);thrust:speedDriveRequest(io,at,c)
end
local function brake(at,speed,output,total,readAt)
    c.targets.speed=0;c.modes.throttle='SEL'
    applied.left,applied.right=output,output;readings(total,readAt or at)
    sample(io,at,0,0,90,speed,0);thrust:speedDriveRequest(io,at,c)
    return thrust.speedControl
end
"""

    def test_brake_releases_from_measured_thrust_once_the_sign_is_verified(self):
        self.lua().execute(self.BRAKE + r"""
for i=1,3 do cruise(i) end
assert(thrust.primaryThrustSign==1,'three agreeing cruise readings verify the thrust sign')
thrust:resetSpeedLoop()
-- Reverse is building but little is committed: keep braking.
local s=brake(10,8,-.05,0)
assert(s.brakeModel=='THRUST' and not s.zeroCoast and s.brakeForecastEndBps>.3,tostring(s.brakeForecastEndBps))
-- Committed reverse impulse already stops her: release now, before she backs up.
s=brake(11,4.64,-.25,-150000)
assert(s.brakeModel=='THRUST' and s.zeroCoast,'release while residual reverse thrust remains')
assert(s.brakeForecastEndBps<=.3)
-- The latch holds while the outputs decay.
s=brake(12,3.9,-.2,-120000)
assert(s.zeroCoast and s.brakeModel=='THRUST')
-- With little reverse thrust committed, releasing at 8 b/s would leave her rolling at
-- about 0.54 b/s, so the thrust model keeps braking.
thrust:resetSpeedLoop()
s=brake(20,8,-.25,-5000)
assert(s.brakeModel=='THRUST' and not s.zeroCoast and s.brakeForecastEndBps>.3,tostring(s.brakeForecastEndBps))
""")

    def test_brake_falls_back_to_the_output_forecast(self):
        self.lua().execute(self.BRAKE + r"""
-- Unverified sign: a mirrored bearing never verifies, so the output forecast stays in charge.
for i=1,3 do cruise(i,true) end
assert(thrust.primaryThrustSign==nil)
thrust:resetSpeedLoop()
local s=brake(10,8,-.05,0)
assert(s.brakeModel=='OUTPUT' and s.brakeForecastEndBps==nil)
-- Verified sign but a stale reading (older than 1.5 s): output forecast.
for i=20,22 do cruise(i) end
assert(thrust.primaryThrustSign==1)
thrust:resetSpeedLoop()
s=brake(30,8,-.05,0,28)
assert(s.brakeModel=='OUTPUT')
-- Three opposing readings withdraw a verified sign.
for i=40,42 do cruise(i,true) end
assert(thrust.primaryThrustSign==nil)
""")


if __name__ == '__main__':
    unittest.main()
