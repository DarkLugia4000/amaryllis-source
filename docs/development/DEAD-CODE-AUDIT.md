# Dead, unreachable and deprecated code audit

Date: 2026-11-30

Cleanup status: confirmed candidates 1-4 below have been addressed. The older
interfaces and offline utility in findings 5-9 remain available. Locations and
counts in the findings record the pre-cleanup audit snapshot.

The cleanup removed the unreachable heading tail/compass helper, the unused
readback helper and their summary metadata. It removed unused local bindings
while retaining staged-file validation, live sensor calls and positional event
payloads. New defaults omit the two no-op timing fields and `role_labels`;
validation accepts older stored configurations carrying those extra fields.
The unused registry label-map construction is removed; authoritative registry
labels and hardware routing remain in use. Historical fixtures remain intact.

Cleanup validation: all 478 tests passed in isolated suite processes, and
project validation and whitespace checks passed.

## 2026-12-01 sweep

Method: the lexical function scan over every Lua file in `source/` and
`disk-builder/assets/` (qualified references across the repository, local
references within the file), a scan for local declarations that are never read
again, pyflakes and vulture over the Python files, the documentation summary
catalog against the defined functions, `config.json` keys against their Lua
readers, every relative Markdown link, line endings and trailing whitespace.

Removed:

- `source/core/avionics/recorder.lua`, the older START SYSTEMS CSV recorder.
  No module requires it; core records through `debug_recorder.lua`. Its
  section entry in `source_notes.py` went with it.
- `update-recovery.lua`: 15 exported names (paths, constants and file helpers)
  that only the file itself uses.
- `web-setup.lua`: `UPDATE_BOOT`, the boot program of the earlier in-place
  update, which only the replaced `startCoreUpdate` wrote, and an unused
  `pcall` return.
- `flight.lua`: the unused third return binding of `capBalancedTargets`;
  `chamber-hardware.lua`: the unused `copy` alias.
- Tests: the unused `native_source` helper (test_state), two unused
  simulation bindings (test_route_guidance), a self-reassigning
  `term.redirect` in the update harness, two lines of trailing whitespace.
- `runtime_metrics.lua` mixed LF and CRLF lines; it is CRLF throughout.

Documentation: `Amaryllis-Core-File-Responsibilities.md` had 84 broken links.
Records that exist only on an installed core are now plain names, and package
rows link the maintained module under `source/library/packages/`. It gains
rows for `config_registry.lua`, `mathx.lua`, `media.lua`, `runtime_state.lua`,
`state_update.lua`, `common/console.lua`, `installer/web/`,
`installer/local-library/`, `installer/update/` and `update-recovery.lua`;
the saved-data table describes the `pilot-presets.json` and
`vessel-state.json` section documents and the files they import.

Checked: every summary catalog entry names an existing function; every
`config.json` key has a Lua reader; the only Lua functions without a caller
are the runtime loader's file-handle methods and `env.dofile` (retained, see
below); pyflakes reports only the repeated import blocks of the merged test
modules.

Open for the owner:

- Findings 5-9 below are unchanged: the fixed-50 vent protocol, the
  `altitude_engage` controller, the non-independent sensor mode, the `ops.lua`
  remote AP app and `calibrate()` in `tools/flight_model.py`.
- `benchmark()` and `hotpath_benchmark()` in `tests/test_flight.py` have no caller.
- The merged test modules repeat their import blocks (about 70 redefinitions).
- `thrust.lua` line 876 TODO: replace the output-based primary rundown with
  measured shaft decay once shaft RPM is recorded.
- 37 links in `docs/plans/UI-PRESENTATION-PLAN.md`,
  `docs/plans/NAVIGATOR-INFORMATION-PLAN.md` and the maintenance catalogue
  point into `diagnostics/` and `releases/`, which `.gitignore` excludes; they
  resolve on the owner's machine only.
- Adler-32 is written out in four standalone files (`setup.lua`,
  `web-setup.lua`, `update-recovery.lua`, `core-media.lua`) and the release
  label in `web-setup.lua` and `panel-console.lua`. Each file runs without the
  others; sharing them would need a loader.

## Scope and method

Reviewed the current working tree, including the pending flight refactor and
the already-removed naming shims. Those earlier changes are not new findings.

- Inventoried 108 tracked Lua/Python files: 84 Lua and 24 Python, approximately
  59,527 lines including tests and the Lua fixture.
- Scanned all 83 production/asset/tool Lua files with the repository's lexical
  scanner, including named-function scopes, local bindings and duplicate
  `elseif` conditions. Inspected the resulting reference candidates manually.
- Parsed all 24 Python files with Python's AST. Checked the 15 implementation
  files for unreferenced definitions/imports and statements following direct
  return, raise, break or continue statements.
- Searched callers, string-based program paths, configuration keys, tests,
  shared-module mappings, installer assets and entry points. Collected and
  bundled the current source successfully for all 14 auxiliary roles.
- Reviewed explicit legacy/deprecation markers and whether current entry
  points can reach their branches. Reviewed the two workflow entry points.

This is a static repository audit, not a claim of complete runtime coverage.
Manual CraftOS programs, external imports, dynamically named calls and old
installed computers can use interfaces absent from the maintained callers.
Counts alone are candidates; the findings below include their reachability.

## Confirmed cleanup candidates

### 1. Unreachable heading-only renderer and its compass helper

Location: [heading-main.lua](../../source/library/packages/common/heading-main.lua),
`frame`, lines 791-817; `compass`, lines 412-436.

The dispatcher first returns `drawHorizontalHeading` whenever
`display ~= "center"`, also covering wide/short center displays. It next
returns `drawCenter` for `display == "center"`. Every possible display value
has returned before the older heading-only renderer starting at line 793.

The unreachable tail contains the only call to `compass`. Therefore the
25-line helper is dead as well. Removing the tail and helper removes about
50 implementation lines, plus its associated comment. The active text fallback
uses `drawHorizontalHeading`/`drawCenter`; it does not need this dead tail.

### 2. Unused transmission readback helper

Location: [endpoint-hardware.lua](../../source/library/packages/common/endpoint-hardware.lua),
`Hardware.readReadbacks`, lines 411-418.

This exported eight-line helper has no caller in implementation files, generated
role mappings, tests or documented command entry points. Its name otherwise
appears in the documentation-summary table and historical changelog. Current
controllers use the lower-level readback operations directly. It is a removal
candidate, with its stale summary entry, rather than a required adapter.

### 3. Settings that are stored/validated but have no runtime consumer

Locations: [config.json](../../source/core/avionics/config.json),
[storage.lua](../../source/core/avionics/storage.lua),
[io.lua](../../source/core/avionics/io.lua).

| Field | Current references | Finding |
| --- | --- | --- |
| `network.commission_wait_seconds` | Default at config line 160; positive-number validation at storage line 46; historical recording fixture | No runtime timeout reads it. Changing it has no current operational effect. |
| `vent_startup_ack_seconds` | Default at config line 275; validation at storage lines 153-155; historical fixture | No ACK path reads it. It belongs to the old vent-start feature family below. |
| `role_labels` | Default map at config line 170; rebuilt from the fleet registry at IO line 346 | No runtime code reads this mirror. The label-map construction and assignment are write-only within the repository; fleet labels themselves remain actively used through the registry. |

These should be retired together with their validation/write sites. Historical
recording fixtures describe earlier inputs and should not be rewritten merely
to remove the old names. `role_labels` may still be serialized as configuration
metadata; the finding is that it has no operational reader.

### 4. Unused locals and discarded return bindings

Confirmed small candidates include:

| Location | Binding | Required treatment |
| --- | --- | --- |
| `chamber-hardware.lua:1238` | `role` and its only consumer, unused `expected` | Both assignments can be removed; `validateConfig` and `expectedTrimFrequency` remain. |
| Both maintained `common/console.lua` copies, `readInstallConfig:432` | `id` | The `os.getComputerID()` result has no consumer. Keep the two console sources synchronized as required by the builder. |
| Both console copies, `reloadTask:1004` | `first` | Event payload is unused. |
| `storage.lua:41` | `ok`, `reason` | Unused declaration. |
| `vessel_sources.lua:316,521` | `backupIDAt`, `pressureAt` | Returned timestamps are unused at these call sites; keep the live backup reads. |
| `thrust.lua:922` | `age` | Discarded middle return; preserve the third return `seq`. |
| `main.lua:687` | `message`, `protocol` | Unused trailing event payloads in this supervisor. |
| `state_reader.lua:220` | `c` | Unused modem reply-channel slot; preserve the payload's position. |
| `state_wire.lua:320,334` | `reply` | Unused modem reply-channel slot in both workers. |
| `endpoint-hardware.lua:113` | `verified` | Remove only the binding, retaining `assert(readJSON(...))`; the read validates the staged file before replacement. |

The `_` binding at `route_guidance.lua:337` intentionally discards an intermediate
return. It is not a dead-code defect. Shortening event tuples or deleting
validation calls indiscriminately would change behavior.

## Dormant or older paths requiring a retirement decision

### 5. Old fixed-50 vent-start protocol

`IO:buildLiftCommand` at `io.lua:1743` contains the
`continuous == "startup"` / `"START VENTS AT 50"` branch. Its only maintained
caller is `sendAltitudeCommand` at line 2063, which always supplies `true` and
`"CONFIRM SUPPORTED HARDWARE"`. The fixed-50 branch is therefore unreachable
from the current sender graph.

However, `chamber-lift.lua` still accepts `message.startup`, and chamber hardware
still validates/applies that protocol. This is an older externally callable
protocol, not an entirely unreachable receiver implementation. Retiring it
means removing the sender branch, receiver handling, startup configuration,
hardware checks and related documentation together. Ordinary START SYSTEMS
uses `sendSystemsCommand` and is a different active path.

### 6. Older manual altitude-engage controller

`Flight:request` still handles `altitude_engage` via `Flight:engage`; the legacy
enabled-without-`systemsRun` update path remains executable. Current navigator
controls do not emit that action, although their request bookkeeping and remote
pilot-override list still recognize it.

This is callable through an explicit core action and is not proven dead.
Removing it is an interface retirement, including `sendAltitudeCommand` and
the older lift-command authority, rather than a safe unused-function deletion.

### 7. Non-independent sensor sampling mode

Core sets `independentVesselSources` and `independentAssemblerSources` to true
at `main.lua:564-565`; the state reader constructs both as true at
`state_reader.lua:68`. The synchronous sensor-reader branch at `io.lua:859-898`
and inline assembler sampling guarded by the false flag at
`vessel_sources.lua:254` are not selected by those maintained entry points.

Tests explicitly exercise the non-independent mode, including
`tests/test_flight.py:1574`. An `IO.new` caller can also use the default mode.
Classify this as an older/test interface until its supported entry contract is
decided. The active independent-source fallback and `Sources.legacyInputs`
must remain; their names do not imply they are dead.

### 8. Separate remote AP application

`remote_install.lua:143` still loads and validates the 9,562-byte
`remote_ap_client.lua`, includes it in the remote build fingerprint, and writes
it to `ops.lua` at line 192. The provisioned startup at line 98 launches
`main.lua`, whose unified remote application already handles AP requests.
No maintained launcher invokes `ops.lua`.

The old app is shipped and can be started manually, so this is a redundant
provisioned compatibility application rather than a wholly unreferenced file.
Retirement should update provisioning, size checks/fingerprint construction,
tests and file-responsibility documentation. Removing only the source would
break provisioning.

### 9. Unused offline calibration entry point

`tools/flight_model.py:93` defines `calibrate(recording)`. No maintained code,
test, CLI entry or documentation invokes it. The plant classes in that module
are actively used by tests and must remain.

This fitting utility may still be useful through a manual Python import.
Either expose/document and test that workflow, or remove the unused routine
and imports that become unused after its removal. Repository references alone
do not establish that an offline utility is obsolete.

## Checked and retained

- `disk-builder/bundling.py:246` / `library_source` is called by a release
  expansion test. Current bundles still emit `sourceManifest`, so its recovery
  branch is live under that test; it is not an abandoned format parser.
- Python `from __future__ import annotations` statements are compiler directives,
  not unused imports. No ordinary unused implementation imports were confirmed.
- Identity aliases, old primary-drive-limit migration and sectioned persistent
  state import are active upgrade boundaries with dedicated tests.
- The floppy installer is explicitly deprecated in the README but intentionally
  retained as a fallback. Its setup/download paths remain connected.
- `reconnect-diagnostics.lua` is a documented manual command. Absence of an
  automatic caller does not make it dead.
- The matching core/package console sources are an enforced editing/build
  relationship, not an accidental leftover duplicate.
- `env.dofile` in the bundle loader is consumed through the execution
  environment; a single literal member reference is not evidence of dead code.
- No second old AP guidance model was found. The maintained AP uses the course
  guidance module; older altitude authority is a separate issue listed above.

## Suggested cleanup order

1. Remove the proven dead heading tail/compass helper, unused readback helper,
   and harmless local bindings, retaining validation calls and tuple positions.
2. Retire no-op configuration fields with an explicit upgrade policy.
3. Decide which older externally callable interfaces remain supported before
   removing the vent protocol, old altitude controller, old sensor mode or
   separately provisioned remote AP app.

The initial audit changed documentation only. Its subsequent cleanup is
described above; validation results are recorded in the root comms.md handoff.
