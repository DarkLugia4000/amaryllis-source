-- Section: Feedback primitive | Elapsed-time PID controller
-- A proportional-integral-derivative controller used by the altitude hold (outer
-- loop: altitude -> vertical-speed target; inner loop: vertical speed -> support
-- effort) and by the level trim. Each step uses the measured elapsed time
-- between samples. The derivative is taken on the measurement, so a new target
-- changes only the proportional term. The integral is bounded and stops growing
-- while the output is held at a limit in the error's direction.
-- Computes only from its arguments and its own state: gains g, integral i,
-- filtered derivative d and the previous measurement.
local finite = require("avionics.mathx").finite
local PID = {}

-- Summary: Create a controller with the given gains and zeroed integral and derivative.
-- Input gains: kp, ki, kd (output per unit error, per unit integral, per unit
-- derivative), integral_limit (bound on the integral, in error x seconds) and
-- derivative_filter_seconds (time constant of the derivative filter).
-- Result: the controller; previous is unset until the first step or reset.
function PID.new(gains)
    local controller = {
        g = gains,
        i = 0,
        d = 0,
    }
    return setmetatable(controller, { __index = PID })
end

-- Summary: Clear integral and derivative state and seed the previous measurement.
-- Input measurement: the current measured value. Seeding it makes the next
-- step's derivative start from this value; nil makes the next derivative 0.
function PID:reset(measurement)
    self.i = 0
    self.d = 0
    self.previous = measurement
end

-- Section: Feedback primitive | Stepping the controller
-- Summary: Advance the PID terms using elapsed time, measured derivative and bounded integration.
-- Inputs: target and measurement in the controlled unit (blocks, or blocks per
-- second); dt, seconds since the previous step; minimum and maximum, the output
-- limits for this step.
-- State changes: d (filtered derivative), previous (this measurement) and,
-- unless held at a limit, i (integral).
-- Results: the output clamped to [minimum, maximum], and true when the
-- unclamped output fell outside those limits.
-- Fails with an error when dt is outside (0, 3] seconds: a longer gap means the
-- samples no longer describe one continuous control interval.
function PID:step(target, measurement, dt, minimum, maximum)
    assert(dt > 0 and dt <= 3, "PID sample interval must be in (0,3] seconds")
    local g = self.g
    local error = target - measurement

    -- Derivative on the measurement: -(change in measurement) / dt, 0 on the first
    -- step. Using the measurement instead of the error keeps a new target (the
    -- pilot selecting another altitude or speed) out of the derivative term.
    local rawD = self.previous and -(measurement - self.previous) / dt or 0
    -- First-order filter with time constant derivative_filter_seconds; alpha is
    -- the fraction of the new value taken this step.
    local alpha = dt / (g.derivative_filter_seconds + dt)
    self.d = self.d + alpha * (rawD - self.d)
    self.previous = measurement

    -- Candidate integral: error x dt added, bounded to +/-integral_limit.
    local candidate = math.max(
        -g.integral_limit,
        math.min(g.integral_limit, self.i + error * dt)
    )
    local output = g.kp * error + g.ki * candidate + g.kd * self.d

    -- Accept the candidate unless the output it gives is beyond a limit in the
    -- error's direction, where integrating would only drive it further into
    -- that limit. An error opposing the stored integral (self.i * error < 0) is
    -- always integrated, so a learned offset can unwind even while the
    -- proportional and derivative terms hold the output at the opposite limit.
    local opposesStoredIntegral = self.i * error < 0
    local beyondInErrorDirection =
        (output > maximum and error > 0) or
        (output < minimum and error < 0)
    if opposesStoredIntegral or not beyondInErrorDirection then
        self.i = candidate
    end

    -- Output from the accepted integral, then clamped to the step's limits.
    output = g.kp * error + g.ki * self.i + g.kd * self.d
    local clamped = math.max(minimum, math.min(maximum, output))
    local limited = output < minimum or output > maximum
    return clamped, limited
end

-- Summary: Refresh measurement history after an acknowledged sample without integrating error.
-- Re-anchor the derivative after a gap longer than maxGapSeconds.
function PID.observe(pid,measurement,elapsed,maxGapSeconds)
    if not pid or not finite(measurement) then return end
    local gains=pid.g
    if finite(elapsed) and elapsed>0 and elapsed<=maxGapSeconds and
        gains and finite(gains.derivative_filter_seconds) and gains.derivative_filter_seconds>=0 and
        finite(pid.previous) and finite(pid.d) then
        local alpha=elapsed/(gains.derivative_filter_seconds+elapsed)
        local rawDerivative=-(measurement-pid.previous)/elapsed
        pid.d=pid.d+alpha*(rawDerivative-pid.d)
    else
        -- Long ACK waits are deliberately not fed to the next PID sample as a
        -- single derivative or integral interval. Re-anchor to current data.
        pid.d=0
    end
    pid.previous=measurement
end

return PID
