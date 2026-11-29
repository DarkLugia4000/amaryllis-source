# Autopilot track capture and acceleration

Historical notes for the iterative v149-v152 capture experiments. The maintained
default is now [course route guidance](ROUTE-GUIDANCE.md). Model 1 is the older
legacy fallback; these experimental hold-band and recapture details do not
describe either current implementation.


Route guidance holds a bounded, learned track heading and uses lateral thrust to
remove cross-track motion and position error. Forward acceleration depends on
fresh observations showing a settled track. This model is implemented in
`source/core/avionics/autopilot.lua`; settings live in `navigation_settings.lua`.

## Guidance sequence

1. **ACQ:** acquire the route heading with primary engines idle. The existing
   heading and yaw settling checks remain in force.
2. **CAPTURE / ARREST:** request zero route-normal velocity. The lateral velocity
   loop arrests drift, including drift that occurs while already offset from the
   centreline. Quiet velocity and heading must persist for the capture settling
   interval before lateral centring begins.
3. **CAPTURE / CENTER:** request bounded inward velocity proportional to the
   position error. Hold learned heading bias during this deliberate translation.
   Renewed outward motion outside the acceleration lane returns to ARREST.
   Position, velocity and heading must then remain settled for another capture
   settling interval before acceleration is permitted.
4. **ACCEL:** increase selected forward speed gently. Each stable fresh sample
   earns time toward the full configured acceleration rate. The speed request is
   also limited to a small lead over measured forward speed, so a slow engine
   response cannot accumulate a large unrealized acceleration request.
5. **CRUISE:** enter only after the requested cruise speed has been commanded,
   measured speed is within 0.1 b/s of it, and tracking remains settled for the
   capture settling interval. Ordinary measured speed dips retain established
   cruise; track loss and destination braking still take priority.

The heading target is the fixed leg bearing plus learned bias. Position error
is corrected with lateral thrust rather than by aiming the bow at the route.

## Acceleration permission and recapture

The inner hold lane is the smaller of `capture_position_tolerance` and
`tracking_position_tolerance`. A fresh sample inside this lane latches accepted
position. Positional centring resumes only beyond 1.5 times that bound (normally
0.5 blocks to enter hold and 0.75 blocks to leave it). Settling and acceleration
use the latched hold state, preventing boundary chatter. The quiet cross-speed bound is the smaller of
`capture_speed_tolerance` and `tracking_rate_tolerance`. Heading error must be
within 3 degrees and measured yaw rate at most 0.5 degrees/second.

Any unsettled sample pauses acceleration and the speed target stays at its
previous value, subject to the destination approach ceiling. Brief corrections
retain earned ramp authority. After `tracking_growth_seconds` of continuous
unsettled motion, credit decays one second per second; stable fresh samples build
it again. Full capture and telemetry gaps clear it.

Outward drift means non-quiet cross speed moving away from the centreline. Motion
toward the centreline does not count as outward growth. A change of drift direction
restarts qualification. Bounded outward drift pauses the ramp without forcing a
full stop-and-settle cycle.

For escalation, project deviation using current cross speed over the larger of
`lateral_lookahead_seconds` and `tracking_growth_seconds`. Outward growth sustained
for `tracking_growth_seconds` reduces speed only if that projection reaches the
outer hold boundary. The target then falls at `tracking_deceleration`, removing
unrealized acceleration demand first. If the threat persists for a further
qualification interval and cross speed has improved by less than 10% from the
initial threatened value, AP returns to CAPTURE / ARREST. An actual departure
from the accepted hold band triggers capture immediately. Cleared threats and
drift reversals restart escalation.

Once AP has begun accelerating, recapture retains SEL speed control. Initial
capture keeps the primaries idle. Destination approach limits can always lower
the target further. Stable capture must complete again before acceleration resumes.

## Lateral correction and heading learning

Centring uses anticipated offset: `crossTrack + crossSpeed * lateral_lookahead_seconds`.
The default three-second horizon matches the selected-strafe damping horizon.
This reduces or reverses inward demand before the centreline when momentum would
carry the vessel across it. It is velocity anticipation, not a fitted physical
stopping-distance estimate. Output slew and actual actuator response still apply.

Inside the latched band, positional centring demand is zero. The controller keeps
velocity anticipation as damping against existing motion, so it still arrests
residual drift. Heading learning is eligible in CENTER once position is held;
intentional translation outside the hold band continues to freeze it.

The lateral loop combines proportional cross-speed error with a bounded integral
term. The integral supplies sustained drift-arrest thrust that proportional
correction alone cannot hold at zero error. Fresh samples clear stored drive that opposes a significant velocity correction;
braking during positional centring does not accumulate more integral. Holding
zero cross speed uses normal bounded PI integration so sustained disturbances
can settle without repeated integral resets. Existing
integral opposing motion can remain, and small drift can still learn disturbance
compensation. Integral authority is limited to
normalized +/-1; demand saturation blocks further accumulation in the saturating
direction and permits unwinding. The existing output slew remains in force.

Heading learning is available during ARREST, ACCEL and CRUISE above its minimum
forward speed. It uses the existing four-second demand filter, 0.02 normalized
demand deadband, qualification interval, bias rate and bias limit. Learning is
paused during CENTER outside the hold band and while TRACK deliberately requests more than 0.01 b/s of
centring motion. It therefore does not learn an opposing heading from intentional
sideways translation. Lateral thrust can carry a disturbance while heading
learning qualifies and gradually offloads it.

## New defaults

All fields are under `navigation.autopilot`. Missing fields receive defaults;
existing commissioned settings are retained.

| Setting | Default | Meaning |
| --- | ---: | --- |
| `lateral_lookahead_seconds` | 3 s | Velocity anticipation for lateral centring |
| `velocity_ki` | 0.06 | Lateral velocity integral gain |
| `tracking_position_tolerance` | 0.5 blocks | Acceleration lane half-width |
| `tracking_rate_tolerance` | 0.05 b/s | Quiet route-normal velocity |
| `tracking_growth_seconds` | 1.5 s | Sustained outward-growth qualification |
| `tracking_deceleration` | 0.25 b/s squared | Recapture target reduction rate |
| `initial_acceleration` | 0.05 b/s squared | Initial selected-speed ramp |
| `acceleration_build_seconds` | 20 s | Stable tracking time to full ramp |
| `speed_target_lead` | 0.5 b/s | Maximum new target lead over actual speed |

The existing `speed_ramp` remains the full acceleration rate, normally 0.5 b/s
squared. The initial rate is capped at that value. Existing capture settling
is normally 3 seconds per settling stage. These values govern requests; actual
acceleration depends on engine response and vessel dynamics.

## Freshness, safety and diagnostics

Duplicate observations earn no settling time, acceleration time or integral
correction. A reversed sample clock or gap exceeding three seconds clears those
qualifications, clears the lateral integral and requires capture again. Existing
identity, assembly, propulsion readiness, impact cancellation, recovery, approach
braking and final anchor handover checks remain in place.

Recorder build `v152-qualified-recapture`, schema 10, appends these columns after the
existing columns, preserving their positions:

- `ap_tracking_stage`: ARREST, CENTER or TRACK.
- `ap_tracking_stable`: current acceleration qualification.
- `ap_tracking_outward`: current outward-growth observation.
- `ap_acceleration_bps2`: selected-speed ramp rate; zero during capture.
- `ap_acceleration_credit_s`: earned stable tracking time toward ramp; pauses during brief corrections.

Regression tests cover both drift directions, initial centring, acceleration
permission and build-up, persistent growth, recapture braking, duplicate/gapped
samples, heading-learning exclusions and destination braking priority. A simple
finite-response kinematic model checks bounded heading compensation under a
sustained sideways disturbance. These checks validate controller behavior, not
physical flight performance; the new thresholds and integral gain need a recorded
flight trial before being considered commissioned tuning.
