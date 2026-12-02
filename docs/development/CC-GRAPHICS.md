# CC: Graphics display preparation

## Current scope

The shared heading-display program supports an optional CC: Graphics backend
for all three heading monitors, using a bundled bitmap font and 16-colour pixel
mode. At pixel dimensions of at least 240 by 80, the graphical layout places
current heading above its fixed marker and target heading below its moving
amber marker. Targets beyond the visible heading span use edge arrows with
their values kept within the instrument. The right column contains a moving
altitude tape, measured altitude, an amber target value and marker, altitude
hold status and vertical speed. Gray vertical-motion lines fill the space right
of the current-altitude pointer, over the tape's rows: 1 pixel tall, 5 pixels
apart, 14 pixels wide level with the pointer and curving to 8 pixels at the
tape's ends. They scroll down while climbing and up while descending at
12/sqrt(5) x sqrt(|V/S|) pixels per second (1.7 at 0.1 b/s, 5.4 at 1 b/s,
12 at the 5 b/s cap), stand still below 0.05 b/s and are absent while vertical
speed is unavailable. The background is black and target values
have no `SEL` prefix. AP deviation/distance, strafe progress and anchor state
remain available in their applicable modes.

Monitors at least 300 pixels wide show speed, heading and altitude from left
to right. The speed dial spans 0..40 b/s with signed measured speed below it.
Its header follows the active throttle mode: `MAN THR`, `SEL SPD` or `DIR RPM`.
The yellow selector below measured speed shows requested acceleration, speed
or verified RPM respectively, with the corresponding unit in the footer.
An amber speed-dial rim marker is present only for selected-speed requests.
The horizontal dividers continue across all three columns. The compact core
display packet includes the bounded propulsion request fields consumed here;
update core along with the heading packages for acceleration/RPM values.

Native instruments use a 5-by-7 bitmap font with a six-pixel character advance
before integer scaling. Numerals distinguish zero from O, one from I, five
from S and eight from B. The smaller character-layout fallback retains its
original font.

A fresh `DISASSEMBLED` snapshot replaces the instruments with a static purple
six-petal flower, `VESSEL DISASSEMBLED` and the vessel name. Stale telemetry,
uncertain assembly, fleet startup and other existing display issues retain
their wrapped status screens. Smaller monitors use the existing character
layout rasterized into pixels.

The navigator uses a dedicated CC: Graphics renderer with a 342-by-216 logical
canvas. Its previous character renderer has been removed. Larger monitors scale
the canvas while preserving its aspect ratio; smaller monitors report the
minimum resolution on the computer console. Navigator has no text-renderer
fallback. The heading displays retain their separate fallback described below.

Navigator pages share the vessel name, current page, Systems dropdown and footer.
The green Systems status is replaced in the same position by the purple AP phase
while autopilot is active. Flight shows mode selectors, measured speed, primary
engine requests and animated shaft icons, heading-controller status, attitude and
four lift chambers in two divided envelopes. Ship contains detailed Lift, Prop
and Trim views. Settings retains configuration groups, diagnostics and maintenance.

Navigation has three tabs. Main edits the destination X/Z, altitude and cruise
speed. Advanced contains Single Destination and Waypoint Route views using the
same removable-disk destination library. Anchor shows the digital anchor's
position hold: anchor point and current position side by side, distance from the
point (core's value, else computed from the two) and speed, with ENGAGE ANCHOR /
RELEASE ANCHOR. Current position shows -- while the vessel position is stale or
unavailable. The anchor's tuning stays under Settings > NAV / ANCHOR > ANCHOR
SETTINGS. Saved entries can include altitude and speed; older entries
inherit those fields from the draft when selected or added to a route. The ordered
playlist is stored with the draft in `/avionics/data/navigation.json`. The slot
after the last waypoint is a + button: it appends a waypoint at the vessel's
current position (named `WP n`, the first number not already a saved name, with
the draft's altitude and speed), saves it as a saved destination, and selects it
for editing. Without a writable destination disk the navigator first warns that
the waypoint will be added to the route only, and adds it after CONFIRM. Core
refuses + without a fresh position or with 64 waypoints.

The arrows beside the list scroll it one row when it is longer than three rows.
MOVE outlines the selected waypoint in yellow: the arrows then shift it up and
down (the list follows it), ADD FROM SAVED becomes CONFIRM, and MOVE becomes
CANCEL. The new order is a local preview until CONFIRM sends it to core as one
move; EDIT, REMOVE, START ROUTE and + are unavailable meanwhile. Leaving the
page or view, or a route that changes underneath, ends the preview.

Touching ENGAGE AP, START ROUTE or GO TO while it is unavailable sends nothing;
for 3 s (`UI.UNAVAILABLE_NOTICE_SECONDS`) the button shows a short reason in
yellow in place of its label. The first that applies is named: a core lock (CORE
STALE, FLEET NOT READY, KILL LIFT ARMED, which blocks ENGAGE AP and START ROUTE);
the page's own reason (NO WAYPOINTS, FINISH MOVE, NO DESTINATIONS); RELEASE
ANCHOR while the anchor holds position; then the core's engage refusal in short
form (for example ENABLE PROPULSION, SYSTEMS NOT READY, PROPULSION NOT READY,
NO POSITION; SET DESTINATION applies to ENGAGE AP only). An unrecognised refusal
is shown as sent, cut to the button. The reason clears early once the button
becomes available, and on leaving the page.

Waypoints added with + or from saved destinations are linked to their saved
destination by name (`linked` in the playlist). Editing a linked waypoint
updates the saved destination and any other waypoint linked to it, and is
refused if the destination disk cannot be written. Editing or renaming a saved
destination updates its linked waypoints; deleting it leaves them in the route,
unlinked. The destination disk is written first and restored if the route
cannot be saved. Starting a
route always copies the list from its first entry. Reordering or editing the saved
list leaves an already flying copy intact. Intermediate arrivals acquire the next
leg; only the final arrival hands control to the digital anchor.

While AP is active, Navigation shows a dedicated progress page with phase chevrons,
the current target and coordinates, actual and requested values, distance and
cross-track deviation. A waypoint route also shows the next queued entry, except
on its final leg. Cancel AP remains available on this page.

The Systems dropdown contains Start, Stop, Restart and the red Kill Lift action.
Kill Lift opens a ten-second confirmation and changes to Disarm Kill while latched.
Recover Lift is absent from the new interface. Core retains the existing command
validation, acknowledged request transport and actuator authority.

## Core's first-boot installation screen

Core's package installer screen (`disk-builder/assets/install-screen.lua`,
installed as `/installer/progress.lua`) draws on core's own terminal during first
boot. Its pixel renderer is the separate web-only file
`disk-builder/assets/install-pixels.lua` (`/installer/progress_pixels.lua`):
web installs and core's web update write it, disk installs leave it out and draw
in text. When that file is installed and the native terminal offers `setGraphicsMode` and `drawPixels` and holds
at least 306 by 171 pixels (core's 51 by 19 terminal), it uses mode 1 with the
navigator's 5-by-7 font, scaled by whole steps and centred; otherwise, and in the
installer's multishell tab, it draws the same content in text. A failed or
undersized pixel draw returns the terminal to text mode and continues in text.

The pixel layout: title and core ID; the installed count at double size with
elapsed time; one segment per computer coloured by its state (a sending computer's
segment fills with its percent); the computer being served with its file, a
transfer bar and KiB; a two-column table of the 14 package computers with a state
square, ID, role and state (DONE, WAIT, CHECK, OFFER, a send percent, VERIFY,
FAULT, NO REPLY, NO ID); and the S skip key with the state reader note. The skip
confirmation is a yellow-outlined box listing unfinished computers with the Y and
N keys. IDs show as plain numbers because the font has no `#` glyph.

## Requirements and installation

Install [CC: Graphics](https://modrinth.com/mod/cc-graphics/) for Minecraft
1.21.1 / NeoForge alongside CC: Tweaked 1.117.0 or newer. The mod lists client
and server support; use the matching mod environment on both sides.

Build and distribute the updated source through the normal project installer
or updater. Refresh core and the navigator together for ordered routes, and
refresh heading packages when their instruments change. Monitor resolution is
queried through `getSize(1)`.

Graphics is selected automatically when the monitor exposes `setGraphicsMode`
and `drawPixels`. To force the existing text renderer on a heading computer,
add `"graphicsMode": "text"` to its `/avionics/config.json`, preserving valid
JSON, then restart the program. Removing that property restores automatic
selection. This local override is not an installer menu or core setting.

## Frame handling and recovery

The heading backend uses zero-based pixel coordinates and byte rows with palette
indices 0 through 15. It batches adjacent changed rows into `drawPixels` calls;
an identical frame sends no pixel data. `setFrozen`, when available, holds
presentation while those batches are written. The existing receiver refresh
and status-packet cadence determine redraws; this adds no animation timer.

A failed heading graphics draw attempts to unfreeze the monitor, restores text mode,
and paints the text frame. That attachment stays on text until reattachment
or program restart. If restoring text mode itself fails, normal display fault
reporting applies. Attachment resets graphics mode so a previous program cannot
leave an explicitly text-configured display hidden. Termination restores text
mode and paints the existing stale-data frame.

## Validation and remaining work

Settings uses bounded previous/next page arrows with disabled endpoint controls.
Credits has its own clipped vertical viewport, with fixed Back and scroll
controls. On-screen touch arrows scroll the page. The flower sits between the builder title and vessel name.
Credits is on General Settings page two; Systems controls are in the header
dropdown. Credits shows the owner's design, core systems and flight-testing
attribution. Its version line uses core's installed bundle index fingerprint,
published as `coreVersion`; an unavailable build identity shows `v--`.

While disassembled, Navigator's Flight page shows the Whirlpool Aeronautical
Works cyclone wreath and Amaryllis flower using the selected `#622A87` purple
accent. Navigation is disabled. Ship exposes only LIFT with the existing
bow-left chamber diagram: PROBE replaces connection state, GAS shows retained
provider ceilings in m3, and TGT shows fresh provider targets or the retained
ceiling when unavailable. These are saved amounts, not measured balloon
inventory or live lift. A stale core snapshot hides the numeric readings.
Settings stays fully usable: its touch and physical keyboard editors remain
open and save, and Lift Maintenance keeps probe reset, hardware recheck and
lift restarts.

Host regression checks exercise pixel bounds and palette bytes, full initial
painting, frame caching, resizing, stale-data redraws, graphics-write failure,
text override, missing graphics methods and cleanup. Additional checks exercise
heading wrap, distant targets, assembly freshness, recovery modes and multiple
monitor dimensions. The normal display,
builder and release checks also cover the shared heading package.

In-game validation remains required for actual monitor API compatibility,
font readability, palette appearance and redraw cost. Test all three monitor
sizes and the core-unreachable and vessel-disassembled screens. Frame rate and
redraw cost still need to be measured in game.

The standalone pixel fill reproduced a blank-output interaction with CC:
Tweaked Unicode Support 1.0.1; updating that mod restored visible graphics in
the tested setup. A successful pixel write alone cannot detect that client
rendering problem, so use the standalone fill when checking compatibility.

Navigator maps zero-based pixel `monitor_touch` coordinates through the current
canvas scale and offset. A resize invalidates old touch regions until the next
frame. Dropdowns and confirmations capture background touches. Fresh receipt and
current control locks are rechecked before sending commands; core validates them
again. Navigator emits changed pixel rows and restores text mode on termination,
rebind or drawing failure, with the fault reported on its computer console.

Run `python tools/navigator_preview.py` with the project's Lupa environment to
capture production Lua frames under `output/tests/navigator-graphics`. Run the
same command with `--png` in an environment with Pillow to create enlarged PNGs
and a contact sheet. These previews use fixture telemetry and the actual packaged
renderer. In-game checks are still needed for touch alignment, rendering cost,
readability and end-to-end waypoint flight on the vessel.

API reference: [CraftOS-PC graphics mode](https://www.craftos-pc.cc/docs/gfxmode).
