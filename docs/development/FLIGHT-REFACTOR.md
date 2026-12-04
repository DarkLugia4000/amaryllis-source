# Flight controller refactor baseline

Revision `15d42b2`, measured on Python 3.14.7. CI validates Python 3.12.

| Measurement | Baseline |
|---|---:|
| Flight controller bytes | 380,234 |
| Physical lines | 6,408 |
| Lines containing non-comment Lua tokens | 5,630 |
| Core bundle bytes | 1,696,328 |
| Core payload bytes | 1,726,917 |
| State bundle bytes | 544,612 |
| Editor fields / registry entries | 129 / 93 |
| Vessel / UI / installer / build tests | 250 / 95 / 130 / 100 |

Source checks and all 575 combined tests passed on the base revision. The original Cobalt runner referenced a removed display test class. Its information scenarios also initialized an unused navigation renderer and lacked a logging function in the standalone Lua environment.

## Result

| Measurement | Before | After |
|---|---:|---:|
| Flight facade physical lines | 6,408 | 3,614 |
| Flight facade lines containing Lua tokens | 5,630 | 3,196 |
| Flight facade plus extracted modules, physical lines | 6,408 | 6,965 |
| Flight facade plus extracted modules, lines containing Lua tokens | 5,630 | 6,035 |
| Maintained core Lua bytes | 1,421,495 | 1,440,027 |
| Generated core bundle bytes | 1,696,328 | 1,673,528 |
| Generated core payload bytes | 1,726,917 | 1,704,117 |
| Generated state bundle bytes | 544,612 | 545,506 |
| Editor bounds copied from the registry in source | 55 | 0 |

Counts use physical lines and distinct line numbers of non-comment Lua tokens. The subsystem comparison covers the original Flight file and the eleven modules extracted from it. The source bytes include line endings. Bundle measurements use the standard project collector and packer.

Flight has 2,794 fewer lines. Across the extracted subsystem, explicit interfaces and module setup add 557 physical lines. The core bundle is 22,800 bytes smaller. The narrower facade is the architectural result, while the subsystem and bundle measurements show the overall cost separately.

## Ownership and internal interfaces

| Module | Responsibility |
|---|---|
| flight.lua | Public Flight entry points, action admission, operation ordering, legacy altitude hold, and coordination of startup, acknowledgement and recovery phases |
| flight/systems.lua | Active, retained and completed run state, initial command clocks, and four-chamber batch staging and send order |
| telemetry_recovery.lua | Verification of fresh chamber identity and retained maps during suspension and resumption |
| flight/vertical_control.lua | Outer and inner PID state, acquisition and hold demand, braking projections, and provider allocation |
| flight/lift_dynamics.lua | Successive physical observations, measured support response, supply stability and onset lag |
| flight/lift_model.lua | Verified gas strength, capacity, pressure, and limits on provider target maps |
| flight/leveling.lua | Trim PID state, chamber sample alignment, paired steam allocation, checkpoint and restore |
| flight/learning.lua | Hover offset and level bias records, band selection, learning and save attempts |
| flight/emergency.lua | Durable kill latch, retries and shutdown verification. Flight coordinates the interlock with disarm and systems intent. |
| flight/maintenance.lua | Reviewed chamber recheck, probe cycle and restart transactions |
| flight/tuning.lua | Bounded PID test, measurements and captured-ceiling restoration |
| flight/settings.lua | Editor descriptors and settings list publication |
| flight/snapshot.lua | Systems phase, retained result and control telemetry mapping for navigator snapshots |

The facade passes telemetry and run state to calculations, and maintenance, tuning, emergency and batch coordination use explicit callbacks for the Flight operations they need. The PID integral checkpoint restores the two integrals without rolling back measurement history. Restart retains the installed checkpoint fields. Its leveling part uses the leveling checkpoint and restore operations. Consumers that synchronize against the live run use the facade's active-run query.

## Configuration and consolidation

- The registry supplies 55 existing editor ranges. A Lua comparison verified that all 129 descriptors retained their order, paths, labels, steps and bounds. Nine tighter ranges remain local to the editor. Navigation and input tuning keep their own descriptors.
- The registry has distinct in-place normalization entry points for installed configurations and Flight construction. Startup shaping rejects invalid input and uses the existing defaults. Runtime clamp accessors still clamp their own values. Shipped configuration remains the source of installation tuning.
- Ground and airborne admission share identity fields and clocks. Each path still applies its own startup state and effects. The three lift paths share trim and cap evaluation, while each caller still selects its own fallback and dispatch.
- The existing recovery reconciliation, outer-loop back-calculation and trim measurement helpers were reused. The two unused normal/fast startup-rate aliases removed from Flight had no readers after the runtime lookup moved to the registry. The older altitude path is reachable through the bridge and remains supported. The eight-vent fallback is retained for installations without provider discovery.
- Settings descriptors are read on every refresh and the published list is replaced when a displayed value or configuration object changes. In a local Lua 5.2 microbenchmark of 5,000 unchanged refreshes, the median was 263 ms with reuse versus 665 ms forcing a new list each time. This measures the settings operation, not the overall core tick. Capacity is still refreshed at existing safety boundaries.

## Behavior fixes and remaining boundaries

- Hover and leveling persistence now distinguish attempts from confirmed writes. A failed write retains in-memory learning and retries on the existing 30-second hover and 60-second leveling cadence. The hover band stays 20 blocks and its lookup uses the exact or nearest learned band.
- Core update now verifies the systems interlock after confirmation and download, after staging and before installing the recovery startup. It checks again before reboot and cancels the prepared update if the interlock changed. Tests cover confirmation, download, staging and restart transitions and verify the stopped update keeps the existing core programs and systems intent.
- The facade still coordinates acknowledgement and recovery transitions and holds the acquisition display latch. The extracted snapshot builder only assembles output. The latch write stays in Flight at publication because moving it earlier changes when selected-altitude edits take effect in the display.
- The facade is above the 900–1,500-line aspiration. Any further split of startup verification, legacy hold or recovery should keep their command and acknowledgement ordering covered by the fixed traces.

## Verification

The source check, vessel (253), UI (95), installer (131), and build (100) suites passed. The combined run passed all 579 tests with zero failures and errors. The repaired native harness passed 34 Cobalt 0.9.9 scenarios. Existing control-stage expected data and migration fingerprints are unchanged. The final core bundle contains 64 modules and a 11,079-byte index, and the state bundle contains 20 modules. These checks cover source and bundled execution, installer and updater recovery, Windows builder use, and storage limits. The local suite used Python 3.14.7. Live vessel validation is outside this result.

## Follow-up consolidation

Fresh startup and telemetry recovery share the phase transition, baseline capture and PID clock reset. Each path still applies its own startup gas result and coarse-trim policy. Recovery shares retained-map and probe-envelope verification while preserving the trusted-rebind retry policy. Settings and manual trim share the save dispatch, and active systems snapshots share their common fields while retaining phase-specific fields and omissions.

Compared with the result above, Flight gained seven physical lines and lost six lines containing Lua tokens. The touched Lua files gained 38 physical lines in total. The core bundle shrank another 1,331 bytes to 1,672,197 bytes, and the state bundle remains 545,506 bytes.

Source verification, all 579 regression tests and all 34 native Cobalt scenarios passed. Additional Lua checks compared six recovery wait-or-abort outcomes with the prior revision and exercised a thrown manual-trim write, the full-file fallback and the merged save.
