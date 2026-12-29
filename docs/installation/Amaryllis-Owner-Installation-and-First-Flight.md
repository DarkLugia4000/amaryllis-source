# A.E.V. Amaryllis

## Owner's installation and first-flight guide

This guide covers preparing the ship, installing its 16 computers through
Pastebin, checking the hardware, making a first flight and maintaining the
installation. It applies to the Amaryllis vessel and its matching mod environment.
Computer IDs and peripheral bindings belong to each installation.

[Preparation](#1-prepare-the-instance) · [Computer map](#3-identify-the-computers) ·
[Web installation](#4-install-through-pastebin) · [Recovery](#5-correct-registration-mistakes) ·
[First flight](#8-start-lift-and-make-a-first-flight) · [Updates](#11-update-the-software) ·
[Troubleshooting](#12-troubleshooting-and-recordings)

## 1. Prepare the instance

You need the Amaryllis schematic, the matching mod environment, and permission to
edit the active ComputerCraft server configuration. The project targets Minecraft
1.21.1 / NeoForge with CC: Tweaked, Create Aeronautics, Sable, CC: Sable,
CC: Avionics and the vessel's other hardware integrations. Use the mod versions
supplied with the schematic or its matching modpack.

Web installation requires access to Pastebin and GitHub from the computers.
No installer floppy is required. A separate writable data disk and disk drive
are useful later for debug recordings.

### ComputerCraft configuration

With Minecraft and the server completely closed, locate and back up the active
`computercraft-server.toml`. Depending on the installation, it may be in the
instance's `config/` folder or the save/server's `serverconfig/` folder. Establish
which file the server actually uses if several copies exist. On multiplayer,
the server administrator applies these settings.

Edit existing keys and sections in place:

```toml
computer_space_limit = 4500000
floppy_space_limit = 4500000

[execution]
computer_threads = 2

[http]
enabled = true
```

- **Storage:** the values are bytes. Make sure each limit is at least 4,500,000
  bytes, preserving higher existing values. If a generated installer's README
  specifies a larger media requirement, use that value. Debug recordings need
  additional free disk space.
- **Execution:** **2 computer threads** is the documented setup baseline. Keep
  a deliberately configured higher worker count if appropriate for the server;
  increasing it further can be done at user discretion.
- **HTTP:** HTTP access is required for the Pastebin installer to work. Preserve
  the other HTTP rules and unrelated settings. `[http] enabled = true` is the
  TOML form of `http.enabled`; do not duplicate existing tables.

Alternatively, use **ComputerCraft settings…** in the Windows builder, or
`windows-settings/Configure ComputerCraft.cmd` in a generated installation
package. Load the active configuration, select the capacities and worker count,
preview the changes and apply them. The helper backs up the file; it initially
shows the existing worker count, so select 2 when applying the baseline.

Restart Minecraft/server after editing. See the
[configuration helper guide](../../disk-builder/README.md#computercraft-settings)
for its backup and restore procedure.

## 2. Place and inspect the vessel

Back up the destination before placing the schematic. Choose a site with room
for the whole hull, an unobstructed departure path and suitable physical support
for commissioning. Keep the physics assembler inactive during computer setup.

For a Create `.nbt` schematic:

1. Put the file in the instance's `schematics/` folder.
2. Use a Schematic Table and Empty Schematic to select and upload it.
3. Position the preview with enough clearance for the hull and moving machinery. 
   DO NOT ROTATE THE SCHEMATIC.
4. After placing, inspect for missing blocks, disconnected machinery and unintended attachments
   to surrounding structures.

For a Sable schematic:

1. Place the file in the instance's `Sable-Schematics\` folder.
2. Use the Sable Blueprint Tool to select it. 
3. Look in the sky, and place the blueprint. 

## 3. Identify the computers

Every computer aboard Amaryllis is labelled with a sign, specifiying the role to
select in the installer.

Facing the bow, left is port and right is starboard. FL/FR are the bow chambers;
BL/BR are the stern chambers.

| Name shown in setup | Internal role | Responsibility |
|---|---|---|
| core | `core` | Central flight controller and package distributor |
| state | `state` | Vessel and cockpit reader |
| bridge | `navigator` | Interactive bridge interface |
| hdg-l | `heading-left` | Left flight instrument display |
| hdg-m | `heading-main` | Main flight instrument display |
| hdg-r | `heading-right` | Right flight instrument display |
| chamber-fl | `chamber_fl` | Front-left lift chamber |
| chamber-fr | `chamber_fr` | Front-right lift chamber |
| chamber-bl | `chamber_bl` | Rear-left lift chamber |
| chamber-br | `chamber_br` | Rear-right lift chamber |
| thrust-lb | `thrust-lb` | Front-left thrust controller |
| thrust-rb | `thrust-rb` | Front-right thrust controller |
| thrust-ls | `thrust-ls` | Rear-left thrust and left primary actuation |
| thrust-rs | `thrust-rs` | Rear-right thrust and right primary actuation |
| primary-l | `primary_l` | Left primary-propeller bearing readback |
| primary-r | `primary_r` | Right primary-propeller bearing readback |


## 4. Install through Pastebin

Run the following at each computer's shell:

```text
pastebin run bn1RbWtb
```

The loader is published at [pastebin.com/bn1RbWtb](https://pastebin.com/bn1RbWtb).
It downloads the web setup file from a published release. Computers registering with a
core use that core's release, even if a newer release is available elsewhere.

### Install core first

1. On the computer labelled core, run the command first.
2. Choose **1 Install core on this computer**.
3. Check and confirm the displayed computer ID.
4. Wait for the download and installation to finish. Core opens its registration
   screen; leave that screen running.

Until assignments are imported, rebooting core returns to registration. Do not
start flight systems during commissioning.

### Register the other 15 computers

1. Run the command on the next computer and choose **2 Register this computer
   with core**.
2. If several cores answer, select the intended one.
3. Use the up/down keys to select the role on the computer's sign. The list also
   shows each role's current holder. Press **Enter** and confirm the role.
4. Wait for the payload installation and automatic reboot.
5. Repeat for all remaining roles.

State installs its reader programs immediately. The other 14 computers receive
commissioning receivers and wait for core to distribute their full packages.
Connect state to core with its wired modems before checking operational readiness.

### Review, import and start core

1. Return to core. Confirm the registration screen reaches **16/16**.
2. Compare every role and ID with your computer map. Correct mistakes before
   importing; see section 5.
3. Press **Enter** and confirm **Import assignments and start core?**
4. Core restarts into **FIRST BOOT INSTALLATION** and sends the **14 wireless auxiliary
   packages** from its pinned release, one computer at a time. Flight software waits
   until they are in. Keep those computers powered and reachable. With CC: Graphics
   installed the screen is drawn in pixels; otherwise in text.
5. Each computer's row reads DONE once its package is verified. **NO REPLY** marks a
   computer that has not contacted core for 30 s while nothing else is installing; check
   its power and wireless modem. When all 14 are DONE, **Zeroing lift** lists the chambers still
   waiting for confirmation. Keep the ship supported. Core turns off both lift links per
   chamber and parks the unpowered steam vents at 50 and the trim burner at 5.
   Once all four chambers confirm, Core counts
   down 3 seconds and restarts with Systems offline. The trim probes stay off until
   **Start Systems**. If a quadrant stays listed, check its modem, providers and link bridge.
6. To start flight software before every package is in, press **S**, then **Y**. Core
   restarts into the standard UI and its background installer finishes the remaining
   computers; **N** returns to the table.

While the vessel is unassembled, a flight-readiness message such as
`VESSEL NOT ASSEMBLED` can be expected. It is separate from package installation.
Continue when every computer runs its intended role and state telemetry reaches
core. Web installation does not require leaving an installer floppy inserted.

## 5. Correct registration mistakes

For a commissioning screen, hold **Ctrl+T** to return to the shell, then rerun
`pastebin run bn1RbWtb`.

| Situation | Recovery |
|---|---|
| Wrong ordinary auxiliary role before import | Rerun web setup on that computer and select the correct role. Core moves the assignment when the change is permitted. |
| Intended role belongs to another ID | Select that role on core's registration screen, press **Backspace**, confirm clearing it, then register the intended computer. |
| Remove this computer's registration | Choose **3 Remove this computer's registration** on that computer. It removes the commissioning receiver or state-reader programs and asks core to clear the role. An installed auxiliary package is retained. |
| Assignments already imported and need a reset | Press **R** on core's setup screen and confirm. Core restarts into registration with assignments cleared. Programs and settings remain; register the fleet again. |
| Uninstall core before import | Press **U** on core's setup screen and confirm deletion of core's files. Imported installations require a reset before this action. |
| Core/state role change is refused | Read the refusal and use the installer removal/reset path; these roles cannot be moved through the ordinary auxiliary role-change operation. |

After corrections, review all 16 assignments again. Ensure you do not duplicate computers (e.g. by placing multiple, breaking the initial computers, or spawning another Amaryllis.)

## 6. Check machinery and hardware bindings

On Deck 0 (Cargo & Machinery): 
Ensure at least one biodiesel tank has fuel present. 

On Deck 1 (Lift): Find the room labeled "Auxillary Engine Control". 
Follow the Instructions on the signs until the engines start. Check Max Engine Throttle (Analog Lever 0),
and ensure you have at least 800k-1m SU total. 
Ensure the "Propulsion Ready" lamp is lit. If not, flick the Overstress Lever a couple times.


## 7. Assemble and verify controls

Assemble the vessel using its physics assembler after checking the selected
structure. Wait for the VESSEL DISASSEMBLED status to disappear on all monitors, and confirm 
the telemetry is active and filled.
. Confirm heading agrees with the bow's
actual direction and altitude/vertical speed are plausible. On first assembly, this should be 90.0 (east). If this is not the case, you likely rotated the schematic, return to "placing the schematic". 

Check cockpit inputs individually, beginning from neutral. The nine signals are
heading left/right, strafe left/right, forward/reverse propulsion, altitude
up/down and AP disconnect. State's cockpit reader shows raw values from 0 to 15,
measurement ages, the configured frequency pair and read errors.

The schematic's control bindings determine the actual keys. Verify them against
the raw inputs before using operating thrust. Settings can change selector steps
and hold rates, so use the configured values rather than assuming a fixed step.

| Control mode | Input behavior |
|---|---|
| Heading MANUAL | Steering requests a turn directly. |
| Heading SEL | Steering changes a heading target. Holding both heading inputs returns the target to the current heading. |
| Throttle MAN | Moving the throttle lever (Mouse UP/DOWN) increases or decreases an acceleration value. |
| Throttle SEL | Moving the throttle lever changes a speed target. Pressing the mouse button resets the target to 0 |
| Throttle DIRECT | Inputs shaft output directly, similar to a throttle lever bound to a redstone link. |
| Strafe MANUAL | Strafe input requests sideways thrust while held. |
| Strafe SEL | Input changes a sideways offset; both inputs brake and return to manual strafe. |
| Altitude | Up/down changes the retained altitude target, with configured tap and hold behavior. |

Selected strafe requests up to **1 b/s** on long offsets, tapering toward the
slow approach between 20 and 6 blocks remaining. Under **COCKPIT INPUTS > STRAFE
SETTINGS**, **Selected strafe max b/s** changes this ceiling; **Strafe deceleration
b/s^2** and **Strafe response delay s** control the stopping forecast. The shipped
deceleration is 0.08 b/s^2 and response delay is 3 seconds. These are initial tuning
values for the faster profile. Selected positioning can apply reverse thrust
below the general strafe-brake minimum when its stopping budget reaches the target.
Manual release braking, heading balance and the 100-block offset limit are unchanged.

Levers act at their current positions after ordinary handovers. A held throttle
can produce **THRUST NOT NEUTRAL**. Anchor release requires every lever to return
to neutral before cockpit input acts again. See the
[pilot reference](PILOT-REFERENCE.md) for readouts and advisories.

## 8. Start lift and prepare first flight

1. Confirm the departure path, fuel/water supply, mechanical power, hardware
   readiness and fresh telemetry. Keep inputs neutral.
2. Select an initial altitude within the configured limits and sufficient for
   the entire hull. Displayed altitude is the vessel's reference Y coordinate,
   not the clearance beneath its lowest block.
3. Open **SETTINGS** and choose **START SYSTEMS**, also available under
   **LIFT MAINTENANCE**. Read any blocking reason.
4. Observe startup verification, inflation and altitude acquisition. All four
   chambers must respond. `READY` identifies the control phase; compare actual
   altitude, target and vertical speed to assess settling.
5. Check propulsion availability under **SETTINGS → PROPULSION**. Enabling it
   requires Start Systems readiness. If disabled, read the displayed reason
   before proceeding; settled startup can enable it automatically.
6. On **FLIGHT**, select throttle **SEL**, request approximately **1 b/s** and
   release the input. Confirm forward motion in a clear direction.
7. Return selected speed to **0** and observe the complete stop. Main propellers
   take time to reverse and wind down; a zero command is not an immediate stop.
8. Select heading **SEL** and make a small heading change. Confirm the correct
   turn direction and allow it to settle.
9. Test a small lateral movement and stop. Then test a small altitude change,
   observing actual altitude and vertical speed until the response settles.

First-flight checks pass when lift, forward/reverse response, heading and lateral
control act in the intended directions and the vessel settles without an
unresolved essential-system fault. Increase speed only after these checks.

## 9. Use autopilot and the anchor

After onboard manual checks pass:

1. Open **NAVIGATION → MAIN** and enter the destination X/Z, **ALTITUDE** and
   **SPEED B/S** (cruise speed). **USE CURRENT POSITION** copies the vessel's
   position; **SAVED DESTINATIONS** opens the saved list under **ADVANCED**.
   A destination entered here is named by its coordinates (for example
   `704, 704`) on the AP page, the route and the heading monitors. A saved
   destination keeps its name until X or Z is entered or **USE CURRENT
   POSITION** is pressed; altitude and speed changes keep it.
2. Review coordinate signs, altitude, speed and clearance for the full hull.
3. Choose a short, unobstructed low-speed route for the first AP test. Release
   an active digital anchor (**NAVIGATION → ANCHOR → RELEASE ANCHOR**, or the
   AP-disconnect input) and return controls to neutral.
4. Select **ENGAGE AP** and resolve any displayed blocking reason.
5. Observe the phase bar: **ALIGN → ACCEL / CRUISE → DECEL → ARRIVAL**. ALIGN
   turns her onto the route heading before powered travel. ACCEL and CRUISE
   follow the cruise speed and slow her when she is well off the route line or
   heading. DECEL is the approach glide; a short route can go directly into
   DECEL. Below about 6 b/s near the destination the third chevron reads
   **FINAL**: heading is held on the route line and the lateral drives correct
   the sideways offset.
6. Within 12 blocks AP hands over to the digital anchor at the destination
   (**ARRIVAL**), then reports **ARRIVED** once the anchor holds. Check actual
   motion and position as the anchor finishes stopping the vessel.

For a route with several stops, use **NAVIGATION → ADVANCED → WAYPOINT ROUTE**.
**ADD FROM SAVED** adds a saved destination; the **+** slot after the last
waypoint adds one at the vessel's current position and saves it as a saved
destination. **MOVE** reorders the selected waypoint with the arrows beside the
list, then **CONFIRM**. **START ROUTE** engages AP along the route. Gentle turns
are flown through on an arc; turns above 90 degrees stop and turn in place.

With **CRUISE ALTITUDE** on (**SETTINGS → NAV / ANCHOR → AUTOPILOT SETTINGS**,
default on at Y 250), she climbs in place after aligning and leaves once within
25 blocks of cruise (**ADVANCED ROUTE SETTINGS → ALIGNMENT**), flies the route
at cruise, and changes to each stopping point's Y from the start of its approach
glide; the anchor holds her while the change finishes. Destinations below the
terrain on the way can then be entered at their own Y. The navigation screen
shows the climb or descent beside the destination; **ABORT DESCENT** (or
**ABORT CLIMB**) on the approach returns her to cruise and keeps that target
through the anchored stop. During an altitude change already in progress while
anchored, the action holds her present height. She reports **ARRIVED** once
anchored and within 5 blocks of the active altitude target. Turn it off to fly each leg at its waypoint's
Y, as before.

While a route runs, touch **WAYPOINT n/m** on the navigation screen to open the
**ROUTE** page; **< BACK** returns. Each waypoint has a row with its remaining
distance and time at its cruise speed (waits and turns not included); passed
waypoints are gray and the current one is purple with **>**. **AT WP** on each
upcoming waypoint before the last is a button showing its choice: play for fly
through (every waypoint starts this way), pause on a white fill for stop and
wait. Touching it switches. A waypoint whose turn she cannot fly through
(sharper than 90 degrees, or an arc too long for its legs at the fly-through
minimum speed, 5 b/s; **NAV AUTOPILOT ADVANCED > TURNS**) starts on pivot, a
bar followed by a play triangle: she stops there, turns, and continues by
herself at the altitude she arrived with. Touching it switches between pivot
and pause, and shows why she stops there in yellow at the top of the page, for
example `WP3 STOPS: ARC NEEDS 528 BLOCKS, LEG 400`. Once she is in final
approach to a waypoint (**AP - FINAL**), its AT WP is locked and a touch shows
`FINAL APPROACH TO <name>`; **Change AT WP in final approach** under **NAV
AUTOPILOT ADVANCED > TURNS** keeps it changeable. At a pause
waypoint she glides to a stop and the anchor holds her there (**AP -
WAITING**); **CONTINUE** releases the anchor and flies the next leg. Marked too
late to stop, she flies through that waypoint. Touch a row, then **DIRECT TO**
to fly straight to that waypoint (earlier or later) from where she is; she
re-aligns first, and waypoints in between are skipped. **DETAILS** shows the
selected waypoint's X and Z, altitude and selected speed (the current waypoint's
when no row is selected); **CLOSE** or a touch outside closes it. While she waits, **CANCEL AP** ends the route
and leaves the anchor holding her; releasing the anchor ends the route and
returns the levers.

If
**ENGAGE AP**, **START ROUTE** or **GO TO** is unavailable, touching it shows a
short reason on the button for 3 seconds, for example **RELEASE ANCHOR** while
the anchor holds position.

Use **CANCEL AP** on the navigation screen, or the configured AP-disconnect
input, to cancel AP. AP then settles her before handing over (**AP -
HANDOVER**): she stops climbing or sinking and holds the altitude where she
levels off, brakes to a stop, and lets any turn stop, then holds that heading
in **SEL HDG**. A strip at the bottom of every Navigator page shows **ALT**,
**SPEED** and **HEADING**, each turning green when settled for 2 seconds; it
reads **COMPLETE** at handover and closes 2 seconds later. The **X** on the
strip, or a second cancel, hands over at once with the levers acting at their
current position. While she waits on a waypoint anchor, cancel hands over at
once and the anchor keeps holding. The digital anchor uses active propulsion for horizontal positioning;
altitude control still supplies lift. Release the anchor and neutralize inputs
before resuming cockpit commands. With AP off, the AP-disconnect input releases
the anchor as **RELEASE ANCHOR** does; while AP waits on a waypoint anchor, the
first press ends AP and a second press releases the anchor.

AP does not plan terrain clearance or automatic landing. Impact/obstruction
warnings react to measured behavior. Monitor route deviation and actual motion;
route-tracking and braking tuning remain under refinement. Remote AP requires a
separately paired and authorized computer. Unattended travel also requires
verified chunk loading for the vessel's computers and physics along the route.

## 10. Dock and stop systems

Reduce selected speed to zero and verify actual speed. Use the anchor where
appropriate, then lower the altitude in small steps while observing hull
clearance. Establish physical support before deliberately removing lift.

Choose **STOP SYSTEMS**, review the screen and confirm only when shutdown is
intended. **STOP SYSTEMS removes main steam lift and can cause a rapid descent.**
It retains trim probes for telemetry. Complete the vessel's fuel, boiler and
mechanical shutdown only after support and the software stop are established.

| Interruption | Meaning |
|---|---|
| Telemetry/command loss | Recovery attempts to preserve established lift where supported and revalidate control. Read the cause and actual motion. |
| STOP SYSTEMS | Deliberate removal of main lift and running intent. |
| KILL LIFT | Emergency lift removal with a latched restart lock. Inspect the cause, then use **DISARM KILL** before a deliberate restart. |
| RESTART SYSTEMS | Reloads core and navigator; it does not reboot the entire chamber/propulsion fleet. |

## 11. Update the software

### Web-installed systems

Core updates through an update disk. The disk holds the new core programs and
a backup of every core file the update replaces, about 3.7 MB for the current
release, so ComputerCraft's `floppy_space_limit` must allow that (the Windows
builder's ComputerCraft settings use 4500000). Core's own drive only needs room
for one file at a time.

Core's screens name a release by its version and the `main` commit it was
built from, for example `v4.0.0 (main 1a2b3c4)`; `*` after the commit marks a
build with uncommitted edits, and a build made outside Git shows its release
ID instead (`v4.0.0 (id 73037d18068e)`). The completion screen also shows the
release ID (`amaryllis-...`). On GitHub, each commit on the `release` branch is
named `Release <release ID> from <main commit>`.

During the update, core's terminal shows the phase list (PREPARING, READY,
APPLYING, VERIFYING BOOT, COMPLETE; RESTORING during a restore), the file being
written with its own bar, a bar for all files, the disk and core's free space.

1. Support the vessel and stop flight systems before opening update setup.
   While the vessel is disassembled, core can update with systems still
   running: disassembly already suspends lift control, and systems resume
   after reassembly.
2. Attach a disk drive to core and insert a blank disk, or a disk labelled
   `amaryllis-update`. Core labels a blank disk `amaryllis-update`. Other files
   on a labelled update disk are kept. Debug and waypoint disks are refused for
   updates, and the recorder and waypoint library skip the update disk.
3. On core's panel, open **Tools > Update core**. It shows the installed release,
   the update disk core would use, whether systems are stopped (RUNNING,
   DISASSEMBLED when the vessel's disassembly lifts the lock) and whether
   assignments are imported. **Check for update and install** looks up the newest
   release on the `release` branch and asks before updating; it reports
   **NO NEWER RELEASE** when core already runs it. Running
   `pastebin run bn1RbWtb` on core and pressing **W** does the same. Import
   assignments first if setup says they have not been imported.
4. Core downloads the release, checks the space on its drive and on the disk,
   writes the new files and the backups to the disk and reads each one back.
   **CORE UPDATE READY** names the disk. Core's programs are unchanged at this
   point; its startup now runs the update launcher. Press a key; core restarts.
5. Core replaces its programs from the disk (**APPLYING**), restarts, and runs
   the new programs once under the launcher (**VERIFYING BOOT**). Once core's
   runtime reports a valid core identity and core reads one role package from
   its package store or its web release, the update is confirmed. Core restarts,
   asks the state reader to update over the wired link, removes the update
   files from the disk and shows **UPDATE COMPLETE: SAFE TO REMOVE DISK**. It
   then restarts and serves the new wireless packages without the disk.
6. Check state and all auxiliaries for successful installation and role startup.
   If state did not update, run the loader on state and use **4 Update this state
   reader to the newest release**, after updating core.
7. Verify versions and fresh telemetry before recommissioning the affected controls.

If the update stops, **CORE UPDATE STOPPED** shows its phase and the reason.

| Phase | Actions |
|---|---|
| READY (programs unchanged) | **Enter** retries; **C** cancels, and core restarts on its current programs. |
| APPLYING, VERIFYING BOOT | **Enter** retries; **R** restores the previous release from the update disk. |
| RESTORING, COMPLETE | **Enter** retries. |

A restart at any point continues the update where it stopped: replacement and
restoration resume at the first file not yet recorded. The update accepts only
the disk it started with (its disk ID and transaction ID); **INSERT UPDATE DISK
#N** names it, and inserting a disk retries. Settings, learned calibration,
fleet assignments and vessel data stay through the update and through a
restore. A web update removes an obsolete package store after the new core
passes its package check. If the local store still matches the new catalog,
the updater verifies all its objects on the web before removing it. Core
serves packages from its pinned web release.

The release repository retains package objects for core's pinned release. Do not reset registrations
just to perform an ordinary supported update. Read displayed retry/failure
messages and allow interrupted update recovery to finish.

### Repair fleet

On core, open **Tools > Repair fleet** to reinstall the registered wireless
roles from the installed web release and request a wired state reader update.
Stop systems or disassemble the vessel, then confirm. Core verifies the
published package objects before removing its local store. Keep core and the
auxiliary computers online, with HTTP enabled. The tool reports wireless
roles that did not confirm and the state reader's response.

Installing unpublished source from Windows keeps a local package store.
To switch such an installation to web packages, use **Tools > Update core**
and confirm the published build. The tool uses core's installed updater and
downloads the published payload. It can return to the same web release core
originally used, replacing the local programs and retaining settings and
fleet assignments.

### Local source updates

Use the Windows builder's **Update existing ship…** action to select the target,
preview changes and apply them with an external backup. IDs, stored settings,
learning and runtime data are preserved by the managed updater.

Replacing program files does not reload a running program. Restart affected
computers, including both propulsion controllers when a change spans main-engine
control. **RESTART SYSTEMS** alone reloads core and navigator. Follow the
[builder/updater guide](../../disk-builder/README.md#update-an-existing-ship).

The [floppy installer](../../disk-builder/README.md#installer-floppy-disk-deprecated)
is largely deprecated. Existing disk installations use their matching disk or
managed update path; web setup does not automatically convert a disk-installed
core into a web installation.

## 12. Troubleshooting and recordings

| Symptom | First checks |
|---|---|
| HTTP disabled or loader cannot download | Confirm the active config enables HTTP, restart the server after editing, and check Pastebin/GitHub access and the configured HTTP rules. |
| No core found | Leave core on registration, check power and modem range, and select the intended core if several answer. |
| Role taken or wrong role | Use section 5; compare role signs, physical computers and distinct IDs. |
| Import blocked | All 16 roles must be assigned correctly. Complete corrections before confirming import. |
| Not enough space | Check computer/floppy limits, free space and the package's stated requirement. |
| Fresh-computer/preflight refusal | Inspect existing installation state. Use a fresh computer for a new installation or the supported update/reset path for an existing one. |
| Auxiliary waiting for core | Verify its ID/role, core's running installation service, package source and modem connection. A web install does not need an installer floppy. |
| State disconnected | Check its registration, power, wired modem/cable connection and sensor network. |
| Stale readings or missing controller | Inspect actual motion, then source ages, peripheral availability, controller power, links and server lag. A heartbeat alone does not prove fresh measurements. |
| THRUST NOT NEUTRAL | Throttle was held during handover. Release it if the resulting demand was unintended. |
| ANCHOR RELEASED: SET … TO NEUTRAL | Neutralize the named input; all levers must be neutral before cockpit control resumes. |
| START SYSTEMS NOT READY | Read startup's phase/blocking reason before attempting propulsion enable. |
| Probe or vent fault | Inspect balloon integrity, the trim probe and the affected vent's boiler/water/heat supply. |
| POSSIBLE DUPLICATE ID | Check copied computers or vessel copies sharing IDs, including loaded copies elsewhere. |
| Update/receipt mismatch | Allow the supported update recovery to finish; inspect the affected role's installation status and exact error before resetting. |

### Separate waypoint and debug drives

Core supports multiple attached disk drives, including wired-network drives.
Keep the waypoint library and debug recordings on separate disks. For fresh disks,
use these disk labels (the drive's peripheral name is independent of the label):

- `amaryllis-waypoints`: saved destinations used to build the waypoint playlist.
- `amaryllis-debug`: debug recordings.

Core automatically names an unlabelled disk after its first successful destination
save or recording start. Existing valid waypoint libraries are named when read.
Custom labels are preserved. Browsing a blank disk does not assign its purpose.
For two fresh disks, insert one, save a destination or start its first recording,
then insert the other. If both are already inserted, label them manually once.

Set the labels with `disk.setLabel("<drive name or side>", "<label>")` in the Lua
prompt. Existing `amaryllis-destinations.json` files (including recovery backups)
identify waypoint disks automatically; an existing `amaryllis-logs` folder
identifies a debug disk. Installer disks are excluded from both selections.

A legacy disk containing both the destination library and logs remains supported.
A single unassigned disk can be used without a reserved label. With multiple
unassigned disks, label the intended disks first. Insert only one disk for each
purpose; multiple waypoint libraries or multiple debug disks require removing the
extra same-purpose disk. An active recording stays pinned to its original disk
and stops if that disk is removed or replaced. Unrelated disk insertions do not
redirect it. Active AP uses its copied route even if the waypoint disk is removed.

For a debug recording, insert a separate writable data disk in a drive accessible
to core. Open **SETTINGS → DEBUG → START DEBUG RECORDING**, reproduce the
behavior, then stop recording. Recording stays on through a core reboot (an
update or restart) until you stop it; each boot starts a new run file. Preserve the CSV, event CSV and run metadata under
`/amaryllis-logs/` on that disk. Leave sufficient free space for the run.

When reporting a fault, include the software release, schematic revision,
affected roles/IDs, exact messages, screenshots, whether the vessel was assembled
and supported, and the relevant recording. Verify that updated programs actually
restarted before treating a run as validation of a new version.
