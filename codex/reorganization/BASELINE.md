# Reorganization baseline

[Plan](PLAN.md) | [Acceptance criteria](ACCEPTANCE.md)

## Planning snapshot

Captured 2026-12-12 before creating these documents. Local main was clean and one commit ahead of origin/main. The candidate revision is `a7875e389c2ba7406a1bae68ade93fb45c4c84a3`. Recheck before implementation if the starting revision changes.

| Tracked path | Files | Git blob bytes |
|---|---:|---:|
| source/core | 61 | 1,464,955 |
| source/library | 49 | 838,985 |
| source/calibration | 1 | 860 |
| source/baseline.json | 1 | 20,654 |
| **Total** | **112** | **2,325,454** |

Reproduce with `git ls-tree -rl <revision> source`, summing blob sizes by path. These figures include configuration and manifests. Measure bundled and installed sizes separately.

## Measurements to collect

Record both revisions, OS, Python, Lua/Cobalt and builder versions, fixture hashes and exact commands. A dash means unmeasured. Historical suite counts and bundle sizes from prior refactors do not establish this baseline.

| Metric | Before | After | Evidence |
|---|---:|---:|---|
| Production Lua physical / code / comment / blank lines | 40,787 / - / - / - | - | Physical lines measured; language-aware code/comment/blank split not yet measured. |
| Production Lua bytes / modules / functions | 2,277,777 / 80 / - | - | Raw source file bytes and module count measured; function count not yet measured. |
| Test code lines / bytes / named checks | 14,278 / 761,510 / 535 named methods and functions at source baseline | - | The registered post-change four-area run discovered and passed 598 tests; it includes the new inventory tests and is not the pre-change baseline case count. |
| Substantial duplicate groups / lines | - | - | - |
| Core package payload bytes | 1,758,922 | - | Clean local builder report at baseline revision; includes the bundled core files plus 860 B calibration. |
| Installed bytes by computer role and peak update usage | Role package bytes captured below; peak usage - | - | Package byte counts from generated manifests; peak temporary storage is not measured. |
| Installer disk-space gate | 2 focused WebUpdateTests passed in 15.843 s | Tests verify insufficient disk/core capacity refusal before writing and capacity accounting against simulated drive contents. Exact-byte fixture thresholds do not measure live update peak space. |
| Mean / p95 control time, ms | - | - | No controlled in-runtime baseline available. Simulator process wall time must not be used as control-tick CPU time. |
| Allocated bytes per control update | - | - | - |
| Payload bytes by message type and send rate | - | - | - |
| Hardware dispatch and display refresh rates | - | - | - |
| Persistent writes per scenario | - | - | - |
| Timed navigation exercises | - | - | Human unfamiliar with the codebase must complete these in an editor. Agent search times are not comparable to this acceptance measure. |
| Source, vessel, UI, install, build and combined results | Source check pass; vessel 262; UI 97; install 136; build 103; combined 598 passed | - | `python project.py test vessel ui install build` passed with zero failures and errors on `a1febbe`. |
| Native scenarios, simulator and supported Python CI | Cobalt 35; flight simulator 12; Python 3.12 CI - | - | Cobalt 0.9.9 on ATLauncher delta Java / `cc-tweaked-1.21.1-forge-1.120.2`. Flight suite is fixed-step simulation, not live performance telemetry. |

## Phase 1 baseline capture

Captured 2026-12-12 on `codex/source-reorganization`. The source baseline is commit `a7875e389c2ba7406a1bae68ade93fb45c4c84a3`, whose source tree matches the phase 1 branch. Commit `4fbe37553c4e739862c82f3626b1304912b69b29` adds the planning documents only. The build below reports that commit and a dirty tree because the planning and catalogue work files were present; its package input is the unchanged source tree. No source changes have been made for the reorganization.

| Measure | Captured value | Method and limitation |
|---|---:|---|
| Tracked source files / Git blob bytes | 112 / 2,325,454 | `git ls-tree -rl a7875e389c2ba7406a1bae68ade93fb45c4c84a3 source`; matches the generated catalogue's 112-file, 2,325,454-byte total. Git blob sizes include all tracked source files, including JSON and manifests. |
| Production Lua files / bytes / physical lines | 80 / 2,277,777 / 40,787 | Sum `Path.read_bytes()` lengths and newline counts across `source/**/*.lua`; physical lines count newline characters plus a final unterminated line. The line count agrees with the catalogue. This is a physical-line baseline, not a Lua-aware code/comment split. |
| Test Python modules / bytes / physical lines | 9 / 761,510 / 14,278 | The nine `tests/test_*.py` modules at the source baseline, excluding the later-added inventory generator test. Counts use raw bytes and physical newlines. |
| Test methods and functions named `test_*` | 535 | Static AST count of test methods directly in test classes plus top-level test functions. This is not the runner's expanded case count; subtests and generated cases are not expanded. |
| Clean local installer build at `86a9b42` | Builder 3.0.0; media 4,026,196 B; minimum media capacity 4,042,579 B; archive 1,051,776 B | `& "$env:USERPROFILE\AppData\Local\Python\pythoncore-3.14-64\python.exe" project.py build --output .cache/baseline-milestone-ii` (Python 3.14.7). Clean worktree at start. Local-only output, not installed or published. Report validates 69 core source files, stable source, archive and objects. Lua compilation and in-game acceptance are false. Build uses 10 saved hover bands. |
| Core payload / state payload / source library | 1,758,922 B / 549,140 B / 4,323,418 B | Core includes its manifest-listed files and 860 B calibration. State is the sum of the state entries in `media/release.json`. Library is the builder report total. |
| Role package payloads | See per-role table below | Fresh role payload size is the sum of the role's bundled `main.lua`, `config.json` and shared console object listed in `media/library.json`, following `PATHS` in `disk-builder/bundling.py`. `With receiver` adds permanent `/startup.lua` and `/installer.lua` sizes from the archive bootstrap manifest (63,912 B). These are exact packaged bytes, not measured filesystem allocation or peak update/rollback storage. |
| Historical role payloads | Not used for current figures | `output/analysis/installed-size-audit/installed-sizes.json` (last modified 2026-12-01) records an older bundle and is retained only as historical context. |
| Runtime and test environment | Windows; Python 3.14.7; Cobalt 0.9.9 | Python executable: `%USERPROFILE%\AppData\Local\Python\pythoncore-3.14-64\python.exe`. Cobalt pin and SHA-256 are in `tests/fixtures/cobalt.json`. This baseline has not run the supported Python 3.12 CI environment. |
| Maintained flight simulation | 12 tests; 3.790 s host wall time | Owner ran `python -m unittest tests.test_flight.FlightModelTests` using Python 3.14.7. Host wall time is not a measure of per-tick CPU time. |

The source anchor is clean commit `a7875e3`. At clean HEAD `86a9b42`, the owner ran the combined vessel, UI, install and build suites with 598 passed and no failures or errors. Native Cobalt passed 35 scenarios. The local clean build below also passed archive, object and source-stability checks. The build is packaging validation, not Lua compilation or in-game acceptance. A separate `FlightModelTests` simulator run passed 12 tests in 3.790 seconds on Python 3.14.7. That elapsed time is host-side test wall time, not per-tick CPU time. Python 3.12 is not installed locally. Remaining checks are listed in the [acceptance log](ACCEPTANCE.md).

| Installed role | Package payload | With permanent receiver |
|---|---:|---:|
| Core | 1,758,922 B | — |
| State | 549,140 B | — |
| Navigator | 287,773 B | 351,685 B |
| Heading left | 220,919 B | 284,831 B |
| Heading main | 220,921 B | 284,833 B |
| Heading right | 220,921 B | 284,833 B |
| Chamber BL | 474,704 B | 538,616 B |
| Chamber BR | 474,709 B | 538,621 B |
| Chamber FL | 474,374 B | 538,286 B |
| Chamber FR | 474,373 B | 538,285 B |
| Primary left | 211,152 B | 275,064 B |
| Primary right | 211,153 B | 275,065 B |
| Thrust LB | 261,082 B | 324,994 B |
| Thrust LS | 261,454 B | 325,366 B |
| Thrust RB | 261,082 B | 324,994 B |
| Thrust RS | 261,457 B | 325,369 B |

Reproduce the per-role sums by reading `media/library.json` and `media/release.json` from the build directory. For each role, sum the byte counts of its `/packages/<role>/main.lua`, `/packages/<role>/config.json`, and `/packages/common/console.lua` library entries. Translate role names to source package paths using `source/core/avionics/fleet.lua` and the corresponding package `manifest.json`; add the two bootstrap entries `/startup.lua` and `/installer.lua` for the receiver column. The role package file list is fixed by `disk-builder/bundling.py:PATHS`. These numbers describe fresh package bytes; persistent user configuration growth and temporary update/rollback storage remain open measurements.

The source catalogue and this baseline use different byte scopes: catalogue/Git totals include every file in `source`, while the Lua-only byte count excludes JSON and manifests. The physical Lua line total agrees at 40,787. Catalogue comment/code split is a static estimate that excludes full-line comments only; retain its stated parser limits when using it for comparisons.

### First Core move equivalence evidence

The Phase 6 first slice committed as `cd55832` moved `source/core/avionics/destinations.lua` to `source/core/avionics/navigation/destinations.lua`. A builder mapping retains the installed runtime path `avionics/destinations.lua`. The implementation team compared clean builds before and after the move and reports Core, State, calibration and auxiliary-library manifest outputs byte-identical by path, byte count and digest. Post-move vessel 262, UI 97, install 136, build 103, combined 598 and native Cobalt 35 passed. Source and inventory checks passed. Interim loader regressions were resolved by sharing ID mapping in `project.source_files` and registering source aliases for raw Lua/config-registry test runtimes, including fake `loadfile`.

### Measurements still requiring live or human runs

- **Navigation time** Have a developer unfamiliar with the repository time each exercise in the acceptance table from a fresh editor session. No agent proxy is substituted.
- **Update and recovery peak storage** Instrument the current ComputerCraft write sequence and account for retained settings, backup and staging files, or observe live core free space at each transition. The installer unit-test filesystem checks capacity per write but does not publish a sequence-wide peak.
- **Control runtime, allocation, protocol cadence, hardware dispatch and persistent-write rate** Collect from a reproducible live runtime recording or an explicitly instrumented simulator that measures these quantities. Existing flight test duration is not a substitute.
- **Lua compilation and in-game acceptance** The clean builder report marks both false. Validate the built output in the target Minecraft instance.
- **Python 3.12 CI** Run the supported CI interpreter when available.

## Counting and comparison rules

1. Use the same language-aware counter and version on both revisions. Count mixed lines as code, comment-only lines separately and multiline string content as code. Report tests, development definitions and generated files separately.
2. Freeze the duplicate detector, minimum block size, exclusions and baseline group list before cleanup. Review matches for equivalent semantics.
3. Build from clean checkouts with identical packaging options. Measure fresh installations for every role and record maximum temporary storage during update and rollback.
4. Replay identical startup, steady flight, navigation, recovery and emergency fixtures. Keep hardware, runtime, warmup and sampling windows fixed. Record repetitions, sample counts and run-to-run spread. Mark noisy or unavailable measurements inconclusive.
5. Report moved, consolidated, removed and introduced code separately. Include added documentation and net installed byte changes. A move alone saves zero lines.
