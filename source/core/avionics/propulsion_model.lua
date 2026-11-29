local Mathx = require("avionics.mathx")
-- Section: Propulsion model | Main-propeller thrust lag and hull response fitted to recorded stops.
-- Fitted 2026-11-28. Thrust gain and lags rest on the one run with main-bearing
-- readings (0-1795875910958, build v158: a ramp and stops from 9.9 and 20.4 b/s);
-- hull response and release rate also use runs 0-1795709962162 (v145) and
-- 0-1795874433509 (v152). Evidence, fit and replay: docs/diagnostics/PROPULSION-FIT.md,
-- reproduced by tools/propulsion_fit.py. The chain is:
--   applied output u (transmission shift ratio, both primaries averaged)
--   -> prop speed: immediate (getSpeed is about 256 * u)
--   -> bearing thrust T (getThrust, both primaries summed): first-order lag toward
--      1.22e6 * u, 1.5 s while its magnitude rises and 2.5 s while it falls
--      (a whole-run grid search gives 2.1 / 2.3 s; both replay the stops equally)
--   -> hull: acceleration = 5.04e-6 * T - v / 4.8 s
-- Driven by recorded output, the chain reproduces six stops from 4.9-29 b/s with
-- speed RMS 0.11-1.02 b/s (2.17 b/s at 29 b/s). Values are vessel-specific raw
-- bearing units.
local finite,clamp=Mathx.finite,Mathx.clamp
local M={}

M.CHAIN={thrustPerOutput=1.22e6,riseSeconds=1.5,decaySeconds=2.5,accelPerThrust=5.04e-6,
    dragSeconds=4.8,rundownPerSecond=.08}
-- Residual thrust below this is treated as spent when forecasting a release.
local SPENT_THRUST=2e4
local STEP=.1
local HORIZON=30

-- Summary: Advance bearing thrust toward the steady value for an output over h seconds.
function M.thrustStep(thrust,output,h,chain)
    chain=chain or M.CHAIN
    local goal=chain.thrustPerOutput*output
    local falling=math.abs(goal)<math.abs(thrust) or goal*thrust<0
    local tau=falling and chain.decaySeconds or chain.riseSeconds
    return goal+(thrust-goal)*math.exp(-h/tau)
end

-- Summary: Speed along the travel direction once the drive has died out after a release now.
-- Inputs are signed along travel (positive = the direction being braked against):
-- speed in b/s, applied output and measured bearing thrust. After release the
-- endpoints wind the output to zero at rundownPerSecond; thrust follows with its
-- lag and drag acts throughout. Returns the end speed and the seconds forecast.
function M.releaseEndSpeed(speed,output,thrust,chain)
    chain=chain or M.CHAIN
    if not (finite(speed) and finite(output) and finite(thrust)) then return nil end
    local t=0
    while t<HORIZON do
        if output<0 then output=math.min(0,output+chain.rundownPerSecond*STEP)
        else output=math.max(0,output-chain.rundownPerSecond*STEP) end
        thrust=M.thrustStep(thrust,output,STEP,chain)
        speed=speed+(chain.accelPerThrust*thrust-speed/chain.dragSeconds)*STEP
        t=t+STEP
        if output==0 and math.abs(thrust)<SPENT_THRUST then break end
    end
    return speed,t
end

-- Summary: Project a bearing thrust reading to now, assuming the output held since it was read.
function M.project(thrust,output,age,chain)
    if not (finite(thrust) and finite(output) and finite(age)) then return nil end
    return M.thrustStep(thrust,output,clamp(age,0,3),chain)
end

return M
