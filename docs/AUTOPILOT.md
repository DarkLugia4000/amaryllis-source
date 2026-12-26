# Amaryllis autopilot

Amaryllis flies to a single destination or along an ordered waypoint route. Autopilot sets heading, forward speed and lateral demand through the propulsion controller, and supplies an altitude target to the lift controller. The digital anchor takes over horizontal positioning at the final destination and at intermediate waypoints where the pilot chooses to wait.

## Plan and engage

1. Establish altitude hold and enable propulsion. For an ordinary START SYSTEMS run, wait for **READY**. Release any active digital anchor before engaging onboard AP.
2. For a single destination, open **NAVIGATION → MAIN** and enter world **X**, **Z**, destination altitude (**Y**) and cruise speed in blocks per second. **USE CURRENT POSITION** copies X and Z. **SAVED DESTINATIONS** opens the destination library under **ADVANCED**. A saved destination keeps its name when you edit altitude or speed. Changing X or Z returns the display name to the coordinates.
3. Check clearance along the route, including turns and the climb or descent at each stopping point. Guidance uses coordinates and motion telemetry. Terrain and obstacle clearance are the pilot's responsibility.
4. Choose **ENGAGE AP** for the selected destination, **GO TO** for a saved destination, or **START ROUTE** for a waypoint list. If the action is unavailable, tapping it shows the blocking reason briefly.

Engagement checks the destination, lift and propulsion readiness, cockpit inputs, vessel identity and assembly, and usable navigation measurements. The controller needs fresh world position, world-frame horizontal velocity, bow orientation, heading and signed forward speed. It also checks propulsion nodes, shaft telemetry and readiness of the heading and speed controls. The selectable cruise-speed range starts at 0.1 b/s and tops out at the lower of the cockpit limit and 30 b/s. Core caps destination altitude at its configured ceiling.

Minecraft headings are **N = −Z**, **E = +X**, **S = +Z**, and **W = −X**. For example, from X 0 / Z 0 to X 0 / Z −544 the leg runs north. The bearing is measured from the actual leg origin.

## What the flight phases mean

| Phase | What Core commands |
| --- | --- |
| **ALIGN** | Keeps the main propellers idle while the laterals turn the vessel toward the leg. The normal alignment gate requires heading error within 4° and yaw at or below 0.6°/s for 3 seconds with shipped settings. A looser gate can also pass after 10 seconds within twice the heading tolerance and at or below 1°/s. The leg starts at the position where alignment settles, so drift during the turn does not become an offset to correct on departure. |
| **ACCEL** | Ramps the requested speed on fresh observations. The request stays near measured speed while the vessel catches up. The cruise-altitude departure gate, tracking quality, turns and the next stop can hold it below the entered cruise speed. |
| **CRUISE** | Tracks the current leg at its cruise request when the speed limits allow. Heading corrects the position on the leg. Slow lateral trim compensates for sustained sideways drift. |
| **DECEL** | Reduces the speed request to fit the next turn or stopping point. The glide accounts for measured speed, remaining distance and propulsion response delay. A short leg may never reach cruise. |
| **FINAL** | On a stopping approach, holds the leg bearing and uses lateral thrust to close the remaining cross-track offset. This replaces the DECEL label when the final approach controller is active. The shipped entry speed threshold is 6 b/s, with an additional distance gate. |
| **ARRIVAL / ARRIVED** | At the last waypoint, route guidance releases propulsion authority to the destination's digital anchor. ARRIVAL is the anchor-owned approach. ARRIVED means the anchor has settled and the reported altitude is within 5 blocks of the destination Y when both values are available. Altitude hold continues to settle at the target. |

### How it follows a leg

The route controller projects the vessel onto the leg and aims ahead along it. It also projects the steering position forward using filtered world velocity. Shipped settings use 10 seconds of look-ahead travel, bounded to 40–250 blocks, 10 seconds of steering prediction and a maximum intercept of 30° from the leg bearing. In final approach the heading holds the leg bearing and the lateral speed request closes the offset gradually, with a shipped maximum of 0.5 b/s.

The speed request respects the lowest applicable limit from cruise speed, the approach glide, a planned turn, tracking quality or the departure climb. Tracking quality falls with heading error and cross-track distance. With shipped settings, the heading contribution starts reducing speed above 10° and reaches crawl at 45°. The offset contribution starts above 20 blocks and reaches crawl at 60. The lower of the two quality scores governs. The shipped crawl speed is 1 b/s. At low speed, a large heading error can trigger **ALIGN** again.

### Cruise altitude and descent

Cruise altitude is enabled by default at **Y250**, bounded by the configured flight limits. After engaging or restarting a leg through **ALIGN**, **DIRECT TO** or **CONTINUE**, forward travel waits until the vessel reaches the departure margin below cruise Y. The shipped margin is 25 blocks. With cruise altitude disabled, AP uses the current waypoint's Y.

On the approach to a final destination or a stop-and-wait waypoint, the target changes to its Y when the stopping glide begins. **ABORT CLIMB** or **ABORT DESCENT** during the approach restores cruise altitude through the anchored stop. Using the same action during an altitude change already in progress while anchored holds the current Y. An automatic pivot between legs normally stays at cruise altitude when cruise altitude is enabled.

## Waypoint routes

Build the route under **NAVIGATION → ADVANCED → WAYPOINT ROUTE**. **ADD FROM SAVED** imports a library entry. The **+** slot captures the vessel's current X/Z and uses the selected draft altitude and speed, with the cockpit altitude target as the fallback. It also saves a linked destination when the destination disk is writable. With no writable disk, the route-only option is available through confirmation. **MOVE** reorders a selected row. A new route starts at the first row and supports up to 64 waypoints.

AP flies a copy of the waypoint list. The saved draft and playlist are stored in Core's navigation state. The portable destination library uses `amaryllis-destinations.json` on its disk. Linked entries synchronize edits between the draft playlist and the library. Touch **WAYPOINT n/m** during flight to open the active **ROUTE** page.

| Route control | Effect |
| --- | --- |
| **AT WP → FLY THROUGH** | The default choice for intermediate waypoints. Guidance plans an arc tangent to both legs, apportions at most half of the shorter leg to the turn lead, and reduces speed to fit. A late or wide approach can join the outbound leg under normal tracking limits. |
| **Forced pivot** | Turns above the pivot angle (90° shipped), coincident waypoints, or arcs too long to fly at the minimum planned speed cause an automatic stop-and-turn. The route page explains why. Core continues after aligning with the next leg. |
| **AT WP → STOP AND WAIT** | If there is enough stopping distance, AP glides to the waypoint and engages the anchor. **WAITING** holds there until **CONTINUE** releases the anchor and aligns for the next leg. A stop selected too late can be flown through. |
| **DIRECT TO** | Rebuilds the leg from the current vessel position to any other row, earlier or later. A wait anchor is released and the vessel aligns again. Skipped entries stay in the route. |
| **DETAILS** | Shows X/Z, altitude and cruise speed for the selected row, or for the current waypoint when no row is selected. |

The final waypoint hands off to the anchor within the configured **arrival radius**, which ships at 12 blocks. Passing the plane through the final waypoint also triggers handoff, even outside that radius. The anchor then brakes and translates to the destination without a route turn-back. Intermediate stops and pivots still require proximity.

## Digital anchor and pilot handover

**NAVIGATION → ANCHOR → ENGAGE ANCHOR** captures the current X/Z when used manually. AP gives it the exact waypoint X/Z on arrival or during a wait. Engaging the anchor zeros selected speed, direct RPM demand and manual acceleration. In manual acceleration mode, neutral holds zero speed after release until the next pilot thrust input. Release keeps the zero selection and waits for neutral levers. The anchor uses propulsion to brake, coast and translate along the vessel's forward and sideways axes, while lift continues to hold Y. The 12-block AP handoff radius is distinct from the anchor's shipped 0.5-block position tolerance and 0.2 b/s settled-speed threshold. After capture, the default 2-block hold band allows small drift to settle before the anchor corrects again.

**CANCEL AP** normally starts **HANDOVER**. Core aims for zero vertical and forward speed and lets yaw settle. Each condition must hold for 2 seconds. The shipped tolerances are below 0.2 b/s on each speed channel and 0.3°/s yaw. On completion, Core holds the captured altitude and heading, transfers heading to **SEL HDG**, and sets selected speed to zero if the pilot is in selected-speed mode. The **X** on the handover strip or a second cancel hands control back immediately. Cancel during a waypoint wait ends the route and leaves the anchor engaged. Releasing that anchor directly also ends the waiting route.

## Recovery and what to read on the displays

- **AP RETRYING** indicates a route-control input is temporarily unavailable. The route and active waypoint are retained. The shipped short-gap window is 6 seconds. A short interruption in track can resume from measured speed. A longer interruption re-aligns the retained route. A waypoint wait returns to the anchor. During an absolute-position gap, propulsion can briefly keep its last valid guidance before falling back to limited heading/speed control.
- **LIFT RECOVERY** is the lift controller revalidating its telemetry while retaining applied lift. It is separate from route alignment. Verify lift and propulsion status before diagnosing a speed or altitude limitation as a guidance issue.
- A confirmed obstruction impact can cancel AP. Confirmed propulsion power loss, disabled propulsion, disassembly or vessel identity change can also end route control. A supported systems restart can restore a local route from its checkpoint. Remote routes and an in-progress pilot handover are excluded from route checkpointing.
- The AP page shows the current waypoint and next waypoint when present, distance to the current target, measured and requested speed, heading and altitude, and cross-track offset. For debugging, compare requested speed with measured speed and read the cap source in the recording. The controller publishes `CRUISE`, `TURN`, `ARRIVAL`, `CLIMB` or `TRACKING` as the active speed-limit source.

## Settings and code

The main controls are under **SETTINGS → NAV / ANCHOR → AUTOPILOT SETTINGS**. **ADVANCED ROUTE SETTINGS** groups alignment, steering, turns, speed and tracking, approach and arrival, and recovery and drift. Anchor tuning has its own **ANCHOR SETTINGS** page. Values in this reference are shipped defaults. An installed Core may have saved tuning.

| Source | Responsibility |
| --- | --- |
| [autopilot.lua](../source/core/avionics/navigation/autopilot.lua) | Navigation drafts, active route, engagement and recovery, pilot handover and snapshots. |
| [route_guidance.lua](../source/core/avionics/navigation/route_guidance.lua) | Leg geometry, alignment, steering, turn arcs, glide limits, cruise altitude and waypoint transitions. |
| [anchor.lua](../source/core/avionics/anchor.lua) | Horizontal brake, coast, return and hold at an X/Z point. |
| [thrust.lua](../source/core/avionics/thrust.lua) and [flight.lua](../source/core/avionics/flight.lua) | Execute guidance through the heading, speed, lateral thrust and altitude controllers. |
| [navigation_settings.lua](../source/core/avionics/navigation_settings.lua) | Authoritative settings, defaults and bounds. |
| [remote_ap.lua](../source/core/avionics/remote_ap.lua) | Authorized remote dispatch through the same single-destination controller. |

For installation and first-flight controls, see the [owner guide](installation/Amaryllis-Owner-Installation-and-First-Flight.md#9-use-autopilot-and-the-anchor) and [pilot reference](installation/PILOT-REFERENCE.md).
