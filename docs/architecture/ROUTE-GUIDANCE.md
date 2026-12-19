# Course route guidance

Course route guidance steers Amaryllis along each leg by heading and schedules her speed from one
continuous law. It lives in `source/core/avionics/navigation/route_guidance.lua`.
`autopilot.lua` keeps engagement, safety checks, suspension, checkpoints and the
anchor handover, and hands each validated vessel sample to this module.

This is the sole AP controller. Earlier model selections and retired tuning
fields are removed when configuration is loaded. Existing alignment settling
time is retained under `align_settle_seconds`.

## Measured behaviour it is built around

Fitted from 40 debug recordings (October and November 2026):

| Quantity | Value | Source |
| --- | --- | --- |
| Yaw response | 2 s delay, 6 s time constant, 1.05 deg/s per unit yaw demand (RMS error 0.028 deg/s) | 100 s ALIGN turn, 2026-11-28 |
| Yaw at full demand, at rest | 0.97 deg/s median, p90 1.04 | 507 samples |
| Sideways thrust | 5–12 s before any motion, then about 1.4 b/s within 1 s | manual strafe runs, from position |
| Forward | thrust lags 1.22e6 × output by 1.5 s rising, 2.5 s falling; acceleration 5.04e-6 × thrust − v/4.8 s | runs 0-1795875910958 (v158, bearing thrust), 0-1795709962162, 0-1795874433509; [PROPULSION-FIT.md](../diagnostics/PROPULSION-FIT.md) |
| Steady sideways drift on route flights | none measurable: learned heading bias 0.00 deg, median lateral demand about 0 | three route flights at 3–15 b/s |

Lateral drives act too late to correct position, so heading carries position
correction and the laterals only trim a steady drift.

## Modes and reported states

| Mode | Reported state | Primaries | What happens |
| --- | --- | --- | --- |
| ALIGN | `ALIGN` | idle | Turn toward the look-ahead heading. Settled after `align_settle_seconds` within `align_tolerance_deg` at under 0.6 deg/s, or 10 s within twice that at under 1 deg/s. The leg line is then redrawn from the current position, so drift during the slow turn is not an offset. |
| TRACK | `ACCEL`, `CRUISE` or `DECEL` | selected speed | Steer along the leg; the speed request rises, holds or falls. |
| FINAL (recorded `ap_guidance_mode`) | `DECEL` | selected speed | Gliding in to the destination or a pivot waypoint below `final_hold_speed`: heading holds the leg direction and the lateral drives close the offset. |
| Anchor hand-over | `ARRIVAL`, then reported `ARRIVED` | anchor | The anchor brakes and translates to the destination; reported arrival requires the destination anchor to settle. |
| Wait at a waypoint | `WAITING` | anchor | Stop-and-wait routes only: the anchor holds her on an intermediate waypoint until the pilot continues (see Waypoints). |
| Pilot handover | `HANDOVER` | selected speed 0 | After a pilot cancel: altitude, speed and rotation settle before the pilot takes over (see Cancelling). |

The navigator's phase bar shows ALIGN › ACCEL/CRUISE › DECEL/FINAL › ARRIVAL. The
third chevron and every AP status display (navigator header, heading displays,
remote AP) read FINAL during final approach. They all show the AP snapshot's
`displayState` (`AP:displayState`), which replaces DECEL with FINAL; the
reported `state` stays DECEL. WAITING lights ARRIVAL.

ALIGN runs at engagement, after a sharp-turn waypoint, after CONTINUE from a
waiting waypoint, after a suspension
longer than `resume_seconds`, and when the heading error exceeds
`realign_heading_deg` below 2 b/s. A suspension of up to `resume_seconds`
resumes TRACK with the speed request restarting from measured speed.

## Steering

Look-ahead steering: aim at a point on the leg line
`clamp(lookahead_seconds × speed, lookahead_min_blocks, lookahead_max_blocks)`
ahead of the vessel, where speed is the larger of measured and cruise speed. The
aim heading is bounded to `intercept_limit_deg` either side of the leg bearing.
Once the waypoint is within the look-ahead the aim is the waypoint, but never
closer than `lookahead_min_blocks` to the steering position; past that it
follows the leg line beyond the waypoint. On 2026-11-28 the aim was the
destination itself: as the 10 s prediction reached it at about 78 blocks out,
the aim swung to the 30 degree limit and stayed there, and the full yaw demand
(which takes the lateral drives first) pushed her 6 blocks off a line she had
held within 0.15 blocks.

The vessel position used for steering is predicted `predict_seconds` ahead along
her filtered velocity. Her heading answers about 8 s late; steering from the
current position under-damps and leaves a slow swing after turns (20–44 blocks
in simulation, reduced to 2–7 blocks with a 10 s prediction).

Heading commands carry `headingLead`, which makes core's heading loop subtract
4 s of measured yaw rate as it already does during acquisition. Without it a
5 deg correction overshoots by about 30% and rings for minutes.

Lateral trim integrates `-(sideways speed + offset / 60)` at
`lateral_trim_gain` per second, ignoring sideways speed below 0.05 b/s, and is
projected onto the lateral drives. With no drift it stays near zero.

Final approach starts on a leg that ends in a stop (destination or pivot) when
she is slower than `final_hold_speed` and within the glide distance from that
speed plus the arrival radius (about 83 blocks), so a slow start on a long leg
does not count. From then until hand-over the heading target is the leg
bearing, and the laterals ask for a sideways speed of offset /
`final_lateral_seconds` toward the line, at most `final_lateral_speed`, ignoring
the last 0.3 blocks. An integral of the sideways speed error (0.15 per b/s per
second) adds to the frozen trim so a small command still moves her; the
lateral response to small demands is not yet measured. Heading moves her
sideways at most `speed × sin(intercept_limit_deg)`, under 3 b/s here, and the
held heading keeps yaw demand off the lateral drives.

Backwards sample timestamps and gaps over three seconds reset the velocity filter
and alignment settling history. Duplicate timestamps do not advance the filter.

Velocity is filtered by the median of the last five distinct samples, then
smoothed over 1.5 s. This removes single- and double-sample spikes such as the
-1.5 b/s readings recorded at rest, and the 0.03–0.08 b/s quantization steps.

## Speed schedule

The speed request is the lowest of:

- cruise speed;
- the approach glide before the final waypoint or a sharp-turn waypoint
  (source `ARRIVAL`): a fixed `glide_deceleration` down to
  `final_approach_speed` at the arrival radius;
- the same glide down to the turn speed where a fly-through turn begins
  (source `TURN`); once she is within 0.5 b/s of the turn speed it does not
  command below it, so a turn planned at full speed is entered at full speed;
- the planned turn speed while the fly-through arc is flown (source `TURN`), so
  the arc's radius matches her speed;
- a tracking-quality limit: full cruise up to `quality_heading_deg` of filtered
  heading error and `quality_offset_blocks` of offset, falling linearly to
  `crawl_speed` at `quality_heading_limit_deg` or `quality_offset_limit_blocks`
  (source `TRACKING`). It is suspended only while a planned turn arc is active;
  the turn timer (the arc's planned duration plus 30 s) caps the suspension, and
  it ends as soon as the arc is swept. Lateral trim pauses during the arc and
  through the rest of the timer only while she stays within
  `quality_offset_limit_blocks` and `quality_heading_limit_deg`, so the
  post-turn transient does not wind it up; resuming trim as the arc ended
  tripled the post-turn offset in simulation (45-90 degree turns at 20 b/s:
  3.6-3.8 blocks with the pause, 11-12 without). A deviation beyond those limits
  resumes trim at once. A direct join of the outbound leg gets no suspension.

### Approach glide

The glide limit is the speed from which a constant deceleration `a`
(`glide_deceleration`) reaches the exit speed `v_e` at the gate, after
`t` = `glide_response_seconds` of travel at the current speed:
`v = -a·t + sqrt((a·t)² + v_e² + 2·a·d)`, where `d` is the distance to the gate
less the travel during the sample's age. The gate is the arrival radius for
arrivals and pivots, and the turn start for fly-through turns.

How she sheds speed: the endpoints release forward output at about 0.08 per
second, the main bearings' thrust follows the output with a 2.5 s lag while
falling, and drag slows her at v/4.8 per second (chain fitted from main-bearing
readings, `PRIMARY-BRAKING-MODEL.md`). Reverse thrust is strong but core's
speed loop only reverses for a zero target, because `reverse_brake_margin_bps`
is not configured. The glide therefore relies on output release and drag, and
the response allowance covers the release and the thrust lag. Allowing reverse
braking during the glide gave less consistent results (0.1–1.0 b/s), so it
stays off.

Defaults: 0.75 b/s², 8 s allowance, 1 b/s exit speed at the radius. Simulated
on the measured chain, from a straight leg:

| Allowance | Cruise | Glide starts before the radius | Glide time | Speed at the radius |
| ---: | ---: | ---: | ---: | ---: |
| 8 s (default) | 5 b/s | 54 blocks | 22 s | 0.25 b/s |
| 8 s | 10 b/s | 144 blocks | 33 s | 0.24 b/s |
| 8 s | 20 b/s | 417 blocks | 49 s | 0.25 b/s |
| 8 s | 28 b/s | 745 blocks | 62 s | 0.23 b/s |
| 7 s | 10 / 20 / 28 b/s | 134 / 397 / 717 blocks | 27 / 42 / 54 s | 0.51–0.55 b/s |
| 6 s | 10 / 20 / 28 b/s | 124 / 377 / 689 blocks | 22 / 37 / 49 s | 0.96–0.98 b/s |

With 8 s she sheds most of her speed before the radius and crawls the last
blocks; 6 s meets the 1 b/s exit speed with a shorter glide.
The glide replaced the earlier coast-down forecast (`Thrust:routeApproachLimit`
and `Thrust.primaryStoppingDistance`), which depended on the fitted shaft rundown
and output readbacks; both were removed once nothing called them.

A higher limit raises the request by at most `speed_ramp` b/s² and never more
than `speed_lead` above measured speed. A lower limit applies at once. The
state is DECEL while the request falls or a braking limit holds it below cruise,
ACCEL below cruise otherwise, and CRUISE at cruise.

## Waypoints

The final destination hands over to the digital anchor when inside the arrival
radius (the glide ends there at final approach speed), or when its
along-track plane has been passed. The anchor has no configured distance cap:
it targets the actual destination even after a wide overshoot. Guidance retains
the vessel's present heading at handover, so final positioning does not command
a turn back toward the route. The reported phase is ARRIVAL while the destination
anchor is active and approaching, ARRIVED once it reports ANCHORED, and OFF if
that anchor is released or moved. Return-speed limits still apply; large misses
can require a long anchor approach. The anchor does not plan around obstacles.

Fly-through entry is scheduled by the along-track turn station, not by reaching
a narrow inbound corridor. Within the larger of three arrival radii and
`quality_offset_limit_blocks` (normally 60 blocks), the vessel joins the planned
arc. Beyond this entry region, the waypoint index advances at the same scheduled
station and normal outbound look-ahead tracking takes over, with its normal speed
quality limit and no arc exemption. Guidance does not wait to converge onto the
old inbound line and then start the nominal arc late. Stop/pivot waypoints retain
the normal waypoint-proximity requirement.

For an intermediate waypoint the turn angle between the legs decides:

- **Fly through.** Turn radius is speed ÷ `turn_rate_deg_s`; the arc begins
  radius × tan(angle ÷ 2) before the waypoint. That lead may use at most half of
  either leg, which caps the turn speed. The path becomes line, arc tangent to
  both legs, line; look-ahead steering follows the arc and on into the next leg.
  The turn starts 7 s of travel at the turn speed before the arc (fixed
  `TURN_ANTICIPATION_SECONDS` in route_guidance.lua), because her heading answers
  late; triggered at the arc itself, a short arc was spent getting the turn
  started and she overshot the new leg. The 2026-12-01 turn-rate recording
  measured the same response at 2, 6.4 and 20.5 b/s: 0.88 deg/s per unit yaw
  demand after a 2.5 s delay and a 4 s time constant (0.5 deg/s reached 6.5 s
  after full demand, about 0.9 deg/s sustained). Turn rate does not change with
  speed; the turn radius grows with it. Planning near that sustained rate leaves
  no room for the delay: in simulation 0.75 deg/s and 0.9 deg/s gave larger
  offsets than 0.6. A 0.45 deg/s plan with 7 s of anticipation gave the lowest
  worst-case offset after 10-90 degree turns at 10-28 b/s (7.7 blocks, from 14.0
  with 0.6 deg/s and 5 s).
- **Stop and pivot**, when the angle exceeds `pivot_angle_deg` (reason ANGLE) or
  the capped turn speed falls below `fly_through_min_speed` (5 b/s; the selected
  speed when that is lower, never below `crawl_speed`; reason ARC): brake to the
  waypoint, ALIGN, continue. Slowing for a turn is accepted down to that minimum.
  Through the pivot she holds the altitude target she arrived with; the next
  leg's altitude applies once ALIGN settles and she sets off. The core logs
  `STOP AND PIVOT AT <name>: <reason>` once per waypoint; `R.turnReason` words
  it (`TURN 120 DEG, PIVOT ABOVE 90`, `ARC NEEDS 528 BLOCKS, LEG 400`: the
  shorter leg a fly-through at the minimum speed needs, and the shorter leg the
  route has). `R.turnCheck` plans any upcoming waypoint as guidance will; the AP
  snapshot marks those that pivot with `forcedStop` and `forcedReason`. On those
  `AP:setWaypointStop(false, i)` chooses the pivot (logged `STOP AND PIVOT AT
  <name>`) and `true` chooses stop and wait. The navigator ROUTE page shows their
  AT WP as pivot (a bar and a triangle) or stop (pause), toggled by touch, and
  names the reason in place of the page title when touched.
- **Final approach lock.** Once she is in final approach to the current waypoint
  (guidance mode FINAL, AP - FINAL), its choice is locked: `AP:setWaypointStop`
  refuses it (`FINAL APPROACH TO <name>`), the snapshot marks the entry
  `choiceLocked` with `lockReason`, and the ROUTE page shows its AT WP disabled,
  naming the reason when touched. `final_choice_override` (navigator TURNS,
  checkbox, off by default) lifts the lock.
- **Stop and wait**, on an intermediate waypoint whose `entry.stop` is set
  (navigator ROUTE page, opened from WAYPOINT n/m: the row's AT WP button set to pause; action
  `ap_waypoint_stop` with `index`, `AP:setWaypointStop`). A new route starts with
  every waypoint flown through. The turn plan becomes a pivot, so she glides to final
  approach speed at the arrival radius as for a destination. Inside the radius
  `route.waiting` is set and `R.wait` engages the anchor on the waypoint and
  returns the pilot's controls, which the anchor replaces with its hold (the
  anchor runs after route guidance in `Thrust:update`). State is WAITING; the
  route index stays on the reached waypoint. CONTINUE on the ROUTE page
  (`ap_continue`,
  `AP:continueRoute`) releases the anchor without the neutral-lever latch,
  advances the index, starts the next leg at her position and ALIGNs.
  The choice applies to a waypoint while the glide from her present speed
  still fits before the arrival radius, and is then kept for that waypoint;
  chosen later, she flies through it (logged as CHOSEN TOO LATE) and stops at
  the next. The checkpoint keeps each `entry.stop` and `waiting`, so after a
  reboot or a suspension she resumes waiting and re-engages the anchor if it
  was not restored. An anchor that goes off during the wait was released by
  the pilot: the route ends (`ANCHOR RELEASED WHILE WAITING AT ...`). CANCEL AP
  during the wait ends the route and leaves the anchor holding.
- **Direct to.** DIRECT TO on the ROUTE page (`ap_direct`, `AP:directTo`) makes
  any other waypoint current, earlier or later, from her present position: a
  wait's anchor is released, the leg starts where she is and she ALIGNs as after
  a long telemetry outage (primaries idle). Skipped waypoints keep their entries.

At 10 b/s and 0.45 deg/s the radius is about 1,270 blocks, so a 60 degree turn
starts about 735 blocks before the waypoint (plus 70 blocks of anticipation).

## Cancelling

A pilot cancel (navigator CANCEL AP `ap_disengage`, the AP-disconnect input,
remote AP cancel) calls `AP:disengage`, which starts a handover: state
HANDOVER, route guidance off, the AP still flying through `guidanceControls`.
`AP:handoverStep` runs each update after the usual input checks:

- **Altitude.** `controls.altitudeHandover` makes the READY hold
  (`acquisitionVerticalDemand`) command zero vertical speed instead of the
  outer loop's demand, with the outer integral held and the target approach
  skipped. When vertical speed has stayed under `AP.HANDOVER_VERTICAL_SPEED`
  (0.2 b/s) for `AP.HANDOVER_SETTLE_SECONDS` (2 s), the altitude target becomes
  her altitude (within the ceiling) and the flag clears: normal hold resumes
  there.
- **Speed.** SEL speed 0 until forward speed has stayed under
  `AP.HANDOVER_SPEED` (0.2 b/s) for 2 s.
- **Rotation.** The heading target follows her heading, which commands the turn
  to stop. Yaw rate is the heading change between samples; under
  `AP.HANDOVER_YAW_RATE` (0.3 deg/s) for 2 s the heading locks.

A met condition stays met. With all three met, heading mode becomes SEL on the
locked heading, a SEL speed target becomes 0 and `AP:cancel` hands over. The
snapshot's `handover` (`AP:handoverSnapshot`) feeds the navigator strip and
reads complete for `AP.HANDOVER_COMPLETE_SECONDS` (2 s). There is no time limit.

Handed over at once instead (`AP:cancel`): a second pilot cancel, the strip's X
(`ap_handover_skip`, `AP:skipHandover`; it also closes a completed strip), a
cancel while waiting on a waypoint anchor (the anchor keeps holding), an input
that would otherwise suspend the route (logged `HANDOVER ENDED EARLY: ...`),
and every safety cancel (impact, identity change, disassembly, propulsion
disabled, STOP SYSTEMS, kill lift). A handover is not checkpointed, so a reboot
does not resume the cancelled route.

## Cruise altitude

`cruise_altitude_enabled` (default on) makes routes fly at `cruise_altitude`
(default Y 250, clamped at use to `altitude_control.altitude_ceiling` and
`minimum_world_y`; `R.cruiseAltitude`). Off, each leg flies at its entry's Y from
the start, as before. On, route guidance sets the altitude target each update:

- **Leaving.** Engage sets the target to cruise. After each ALIGN (engage, pivot,
  CONTINUE, DIRECT TO, realign) the speed limit is 0 (source CLIMB) until she is
  within `cruise_depart_margin` (default 25) below cruise (`s.climbGate`); she
  finishes the climb moving. Above cruise she leaves at once.
- **En route.** Cruise. Fly-through waypoints do not change it.
- **Approach.** At a stopping point (the destination, or a waypoint stopping
  here) the target becomes the entry's Y once the approach glide begins: the
  glide distance from her speed to `final_approach_speed` reaches the distance
  left to the arrival radius (`s.approachIndex`, logged `APPROACH <name>:
  ALTITUDE TO Y`). Above cruise she climbs on the approach.
- **Anchored.** The anchor holds position only; the lift finishes the change.
  WAITING keeps the waypoint's Y and CONTINUE climbs back to cruise. At the
  destination `ap.arrivalAltitude` is the entry's Y, and ARRIVED needs her
  within `AP.ALTITUDE_REACHED_BLOCKS` (5) of it as well as a settled anchor.
  That completes the run (`ap.arrivalDone`, logged `ARRIVED: <name>; RUN
  COMPLETE`): ARRIVED stays reported and no altitude status returns while the
  anchor and altitude hold finish the last blocks, so the navigator stays off
  the AP page. A waypoint wait (`s.waitReachedIndex`) and an approach
  (`s.approachReachedIndex`) end their status the same way once within the
  margin.
- **Abort** (`ap_altitude_abort`, `AP:abortAltitudeChange`, offered while
  `altitudeChange.abortable`). On an approach: the target returns to cruise
  (`route.altitudeAbort`) and stays there through the anchored stop.
  During a change already in progress while anchored, the target becomes her
  present Y (`route.altitudeHold`, or `ap.arrivalAltitude` with `arrivalHeld`).
  Both are checkpointed and validated on restore.

The snapshot's `altitudeChange` (`AP:altitudeSnapshot`) carries `phase`
(CLIMB_TO_CRUISE, APPROACH, ABORTED, ANCHORED), `target`, `direction` and
`abortable` for the navigator's status line and ABORT DESCENT / ABORT CLIMB.

## Settings

All under `navigation.autopilot`. The navigator's Settings > Nav > Autopilot page
holds cruise altitude (ON / OFF and Y) and cruise acceleration (`speed_ramp`);
ADVANCED ROUTE SETTINGS holds the rest in six groups: ALIGNMENT (with
`cruise_depart_margin`), STEERING, TURNS, SPEED / TRACKING, APPROACH / ARRIVAL and
RECOVERY / DRIFT.
The defaults below live only in `navigation_settings.lua`; `config.json` ships no
navigation section, and a ship's saved values are kept through updates.

| Setting | Default | Meaning |
| --- | ---: | --- |
| `cruise_altitude_enabled` | 1 | Cruise altitude on (1) or off (0) |
| `cruise_altitude` | 250 | Cruise altitude Y, within the ceiling and minimum world Y |
| `cruise_depart_margin` | 25 | Leave once within this many blocks below cruise |
| `align_settle_seconds` | 3 | Fresh heading settling interval before acceleration |
| `lookahead_seconds` | 10 | Look-ahead distance in seconds of travel |
| `lookahead_min_blocks` | 40 | Shortest look-ahead |
| `lookahead_max_blocks` | 250 | Longest look-ahead |
| `predict_seconds` | 10 | Steering prediction along current velocity |
| `intercept_limit_deg` | 30 | Largest angle the aim heading may make with the leg |
| `align_tolerance_deg` | 4 | ALIGN settles within this heading error |
| `realign_heading_deg` | 60 | Heading error that returns to ALIGN below 2 b/s |
| `turn_rate_deg_s` | 0.45 | Planned turn rate for waypoint arcs (new installations; existing ones keep their stored value) |
| `pivot_angle_deg` | 90 | Sharper turns stop and pivot |
| `fly_through_min_speed` | 5 | Lowest fly-through turn speed in b/s (the selected speed when that is lower); turns that fit only slower stop and pivot |
| `final_choice_override` | 0 | 1 keeps the current waypoint's AT WP choice changeable in final approach (checkbox) |
| `crawl_speed` | 1 | Lowest tracking speed and smallest fly-through turn speed |
| `glide_deceleration` | 0.75 | Approach glide deceleration, b/s² |
| `final_approach_speed` | 1 | Speed the glide reaches at the arrival radius, b/s |
| `glide_response_seconds` | 8 | Travel at current speed allowed before the glide deceleration takes hold (output release and thrust lag) |
| `quality_heading_deg` / `quality_heading_limit_deg` | 10 / 45 | Heading error for full speed / crawl |
| `quality_offset_blocks` / `quality_offset_limit_blocks` | 20 / 60 | Offset for full speed / crawl |
| `resume_seconds` | 6 | Longest suspension that resumes tracking without ALIGN |
| `speed_lead` | 1 | Largest speed request above measured speed |
| `lateral_trim_gain` | 0.03 | Lateral drift trim gain; 0 disables |
| `final_hold_speed` | 6 | Final approach (heading held, lateral correction) below this speed, b/s |
| `final_lateral_seconds` | 20 | Final approach closes the offset at offset / this, b/s |
| `final_lateral_speed` | 0.5 | Largest final-approach sideways speed request, b/s |

`speed_ramp` limits cruise acceleration and `arrival_radius` sets the anchor handoff distance.

## Recording

Schema 11 removes the retired heading-bias, capture-settling and model-selection
columns (`ap_heading_bias`, `ap_capture_settled_s`, `ap_guidance_model`). Read
columns by their metadata names when comparing recordings across schemas.

Recorder build `v160-course-guidance` (schema 11) includes:
`ap_guidance_mode`, `ap_lookahead_blocks`,
`ap_heading_error_filtered`, `ap_speed_limit`, `ap_speed_limit_source`,
`ap_tracking_quality`, `ap_turn_angle_deg`, `ap_turn_speed`,
`ap_turn_lead_blocks`, `ap_turn_pivot`, `ap_approach_limit`,
`ap_stopping_distance`, `vessel_course_deg`, `vessel_sideways_speed`,
`ap_velocity_x_filtered`, `ap_velocity_z_filtered`.
`ap_guidance_mode` reads FINAL during final approach.
`vessel_course_deg` and `vessel_sideways_speed` come from the vessel's velocity
in every mode.

## Simulation

`tests/test_route_guidance.py` flies the real Lua modules against
`tools.flight_model.PlanarPlant` (the fitted yaw response, sideways delay, and
forward motion on the measured propulsion chain: output limits, the 1.5 s / 2.5 s
thrust lag, hull acceleration and drag, and zero-target reverse braking), steered through `HeadingLoop`, a copy of core's heading
cascade. Results with the defaults:

| Scenario | Result |
| --- | --- |
| Straight leg, 6–28 b/s | 0.3–1.1 blocks off the line; hands over at the 12-block radius at 0.23–0.25 b/s |
| Destination behind | about 3 minutes of ALIGN, then within 3 blocks |
| Velocity noise ±0.08 b/s and spikes | up to 2.8 blocks; never re-aligns |
| Steady drift 0.1 / 0.4 b/s | up to 1.9 / 5.6 blocks |
| 45–90 degree fly-through, 6–28 b/s | 1–6 blocks after the arc, entered at 95–100% of the selected speed |
| 20 degree fly-through, 6–28 b/s | 1.6–7 blocks after the arc (10 degrees: 2.6–11) |
| Short legs (turn speed below cruise), 20–60 degrees | 1.4–12 blocks; speed held at the turn speed on the arc |
| 120 degree waypoint | stops and pivots |
| 20 degree waypoint, stop and wait, 10 b/s | glides in from 156 blocks out; WAITING from 11.9 blocks at 0.24 b/s; after CONTINUE, ALIGN and the next leg |
| Stop chosen 120 blocks before a 5 degree waypoint at 10 b/s | flies through it; waits at the next |
| Four legs, only WP2 marked STOP | flies through WP1 and WP3; waits at WP2 |
| DIRECT TO WP3 at 120 s while cruising to WP1 | ALIGN, WP2 skipped, anchors within 13 blocks of WP3 |
| 3 s / 15 s telemetry outage | resumes tracking / re-aligns |
| Cancel at 10 b/s on a 20 degree arc, turning 0.5 deg/s | HANDOVER; hands over 15 s later at -0.05 b/s, heading locked in SEL |
| Handover flag on a READY hold climbing 0.58 b/s towards 275 (gas lag 2 s) | vertical command 0, integral held; levels at 269.3, 3.0 blocks above the flag point |
| Cruise 250 from Y 160, WP1 STOP at Y 140, destination Y 120, 10 b/s, 2 b/s vertical | speed 0 until Y 226; descent starts 156 blocks out; arrives at Y 183, anchor finishes; climbs to 226 before leaving WP1; ARRIVED only at Y 120 |
| ABORT DESCENT on the final approach | target back to 250 and held there through anchored arrival |

These check guidance logic against an approximate plant, not physical flight.

## Flight test card

Record each run on a debug disk.

1. **Straight leg, 10 b/s, 1,000+ blocks, aligned start.** Expect no ALIGN after
   the first, `ap_speed_limit_source` CRUISE then ARRIVAL, and arrival inside
   12 blocks. Check `cross_track` stays within about 2 blocks.
2. **Same leg at 20 b/s.**
3. **Destination behind.** Expect a slow ALIGN with primaries idle, then
   tracking from the redrawn line.
4. **Three-waypoint route with a 30–60 degree turn and a 120 degree turn.**
   Expect a fly-through arc on the first (source TURN before it) and a stop
   and pivot on the second.
5. **Stop and wait** on the route from run 4, one waypoint marked STOP. Expect
   a glide to it (source ARRIVAL), WAITING with the anchor settling on the
   waypoint, and after CONTINUE an ALIGN for the next leg. Then DIRECT TO the
   last waypoint from cruise: ALIGN, then tracking to it.
6. **Full-demand turns at cruise**, a few seconds each way, to measure yaw rate
   at speed. Recorded data above 5 b/s is thin.
7. **Selected-zero stops from 5, 10 and 15 b/s.** All recorded hard stops start
   at 25–29 b/s; these confirm the braking margin behind `glide_deceleration`
   at approach speeds.
8. **Final approach:** on runs 1 and 2, `ap_guidance_mode` turns FINAL below
   6 b/s, `heading_error` stays within a few degrees, `lateral_demand` follows
   `ap_lateral_demand` (yaw is not taking the laterals) and `cross_track` shrinks
   or holds until hand-over.
9. **Glide check:** on runs 1 and 2, compare `forward_speed` with
   `ap_speed_limit` while the source is ARRIVAL. She should follow the profile
   within about 0.5 b/s and reach the radius near `final_approach_speed`.
10. **Cancel handover:** cancel at cruise while climbing and while turning.
    Expect HANDOVER, vertical speed to zero and the altitude locked near where
    she levels, speed to zero, the turn stopping and SEL HDG on that heading,
    then COMPLETE. Repeat once with the strip's X: immediate handover.
11. **Cruise altitude** from low ground to a low destination over high ground.
    Expect a climb in place to within 25 of cruise, cruise en route, the descent
    from the start of the approach glide, and the anchor finishing it. Repeat
    with ABORT DESCENT on the approach (holds cruise through anchored arrival)
    and during a descent already in progress while anchored (holds her height).

Afterwards compare `cross_track` and the heading response with the simulation,
and adjust `predict_seconds`, `lookahead_seconds` and `turn_rate_deg_s` first.

The planar route simulations stop at anchor handover; they do not simulate or
establish completion time for the anchor's final approach. Separate controller
checks verify the handover target, retained heading and reported arrival state.
