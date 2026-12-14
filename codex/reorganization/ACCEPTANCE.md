# Reorganization acceptance

[Plan](PLAN.md) | [Baseline](BASELINE.md)

**Status: Pending.** Require every hard gate, every category minimum and a weighted score of at least 92% before merging. Missing evidence leaves the decision pending.

## Hard gates

- [ ] Existing assertions, tolerances, control-stage fixtures and historical migration fingerprints preserved. No disabled regressions or regenerated expectations to mask changes.
- [ ] Flight, leveling, steam trim, calibration, propulsion, steering, strafe, anchor and AP outputs equivalent. Preserve arithmetic order, rounding and PID history.
- [ ] Startup, airborne adoption, shutdown, emergency handling, interlocks, command order, acknowledgements, retry timing and restart recovery equivalent.
- [ ] Navigator and heading output, touch handling, both input timers and refresh intervals preserved.
- [ ] Network contracts, saved data, configuration identity, defaults and fallback behaviour compatible. Existing ships install, update, repair and roll back successfully.
- [ ] All validation below passes. Source and bundled execution agree.
- [ ] Core and each auxiliary installation stay at or below baseline size. Peak update and recovery usage fits configured storage. No development-only payload.
- [ ] Mean and p95 control time and allocation per update each stay within 105% of baseline. Payload sizes and persistent writes do not increase. Transmission and hardware command frequencies remain unchanged.

## Navigation exercises

Time a maintainer unfamiliar with the code using the repository alone. Start each task from the repository root. Record elapsed time and the verified answer for each applicable checkpoint. Freeze the answers and applicable checkpoints before the final round.

| Checkpoint | Maximum |
|---|---:|
| Find responsible subsystem | 30 s |
| Find implementing function | 2 min |
| Identify configuration origin | 2 min |
| Trace input to dispatch | 5 min |
| Identify relevant tests | 1 min |

| Exercise | Before | After | Evidence |
|---|---|---|---|
| Selected altitude to vertical speed demand | - | - | - |
| Steam trim distribution | - | - | - |
| AP braking decision | - | - | - |
| Propulsion power startup interlock | - | - | - |
| Navigator touch to Core request | - | - | - |
| Telemetry rejection | - | - | - |
| Shipped calibration installation | - | - | - |
| Fleet role assignment | - | - | - |

## Scorecard

Score each category as passed checks divided by applicable checks times 100. Use individual timed checkpoints for navigation. For other rows, freeze an itemized inventory of the checks below before implementation. Attach evidence for each pass and justify every exclusion. Unmeasured checks earn no credit. Sum each percentage multiplied by its weight as a fraction.

| Category | Weight | Minimum | Result |
|---|---:|---:|---:|
| Navigation | 20% | 90% | - |
| Architecture | 15% | 90% | - |
| Readability | 15% | 90% | - |
| Documentation | 15% | 95% | - |
| Consolidation | 10% | 85% | - |
| IDE support | 10% | 90% | - |
| Tests | 10% | 90% | - |
| Distribution | 5% | 95% | - |

### Review inventory

- **Architecture**: Every module has an owner and purpose. No new dependency cycles, unexplained globals, competing configuration definitions or unexplained filename exceptions. Review ordinary paths deeper than three directories below avionics.
- **Readability**: Document every function and shared data structure. Check units, bounds, threshold rationale, retries, failure paths and comments against code. Remove obsolete or conversational commentary.
- **Documentation**: Complete the plan checklist. Check links, active paths, configuration keys, protocols, persisted formats, computer roles and generated reference drift. Archive superseded instructions.
- **Consolidation**: Aim for 5–10% fewer production code lines where justified and 50% fewer substantial duplicate groups. Remove proven dead code and redundant wrappers. Record retained exceptions. Never sacrifice clarity or compatibility for a quota.
- **IDE support**: Verify LuaLS configuration, external APIs, public signatures, shared types, completion and cross-module definitions. Resolve internal imports and globals. Document narrow exceptions without blanket suppression.
- **Tests**: Map original cases to current tests, verify discovery and subsystem selection, review duplicated fixtures and preserve coverage.
- **Distribution**: Verify manifests, dependency collection, reproducible builds, payload boundaries and absence of local paths, abandoned toggles or temporary artifacts.

### File size review

Count code-bearing lines. Record a cohesion rationale above each threshold. Splitting is optional.

| Kind | Preferred | Review above |
|---|---:|---:|
| Utility | 50–250 | 400 |
| Standard module | 150–500 | 750 |
| Complex controller | 300–800 | 1,200 |
| Facade | 200–600 | 1,000 |
| UI page | 100–400 | 600 |
| Runtime orchestrator | 300–800 | 1,200 |

## Validation log

Run after each independently reviewable phase.

```powershell
python project.py check
python project.py test vessel
python project.py test ui
python project.py test install
python project.py test build
```

At extraction milestones and completion, also verify the combined suite, native Cobalt scenarios, simulator, source and bundled execution, round-trip builds, state-reader dependencies, Windows Disk Builder, web installer, updater recovery, documentation, registry tooling, storage and supported Python 3.12 CI.

| Phase / revision | Checks and counts | Evidence | Issues / decision |
|---|---|---|---|
| Planning / `4fbe375` | Planning criteria prepared; source anchor `a7875e3` confirmed | [Plan](PLAN.md), [baseline](BASELINE.md) | Source changes not started |
| Phase 1 references / `5c2f839`, `a1febbe` | Documentation hub and navigation links added; catalogue generation and `python tools/source_inventory.py --check` pass; focused inventory tests 2 passed. Documentation relative links and source line anchors verified. | [Documentation hub](../../docs/README.md), [navigation answer key](NAVIGATION.md), [source inventory](INVENTORY.md) | Navigation timings have not been collected. Static catalogue import limits and unresolved imports are documented for review. |
| Phase 1 baseline / `a7875e3` source; verified tooling at `a1febbe` | `python project.py check` passed on Python 3.14.7. `python project.py test vessel ui install build` passed 598 with zero failures/errors: vessel 262, UI 97, install 136, build 103. Native Cobalt 35 passed on ATLauncher delta Java / `cc-tweaked-1.21.1-forge-1.120.2`. The fresh local build archive and object checks passed. Before registration of the catalogue test module, an initial build-area run passed 100/101 and the default combined run passed 595/596; both reported the same discovery failure. Fresh discovery and both source inventory tool tests passed after registration. | [Baseline measurements](BASELINE.md); local ignored build report at `.cache/baseline-build/Amaryllis-20261212-231346-436ee5f4a8a1-b3a6f2f5/build-report.json`; clean vessel results at `tests/vessel/results.json` | The four-area post-registration run passed. Python 3.12 CI, Lua compilation, simulator and in-game acceptance remain outstanding. Before-navigation timings and peak update/rollback storage remain unmeasured. Fresh package byte counts by role are recorded in the baseline, but actual filesystem allocation and temporary peak usage are not. No phase is signed off. |
| Milestone II pre-move checks / `86a9b42` | Clean builder run passed archive, object, source-stability checks. 12 `FlightModelTests` passed in 3.790 s host wall time. Two `WebUpdateTests` passed in 15.843 s, covering pre-write disk/core capacity refusal and simulated drive capacity accounting. | [Baseline measurements](BASELINE.md); the logged build artifacts in `.cache/baseline-milestone-ii` are local and ignored. | Capacity tests validate fixture limits and write refusal, not total live update/rollback peak. The simulator duration does not measure per-tick CPU. Navigation timings, live runtime/performance and in-game validation remain open. |
| Phase 6 first Core slice / `cd55832` | `source/core/avionics/destinations.lua` moved to `source/core/avionics/navigation/destinations.lua`. Builder source-path mapping keeps installed object at `avionics/destinations.lua`. Independent clean-build comparison reports Core, State, calibration and auxiliary-library manifest outputs byte-identical by path, byte count and digest. Post-move vessel 262, UI 97, install 136, build 103, combined 598 and native Cobalt 35 passed. Source and inventory checks passed. | Luna implementation team's clean-build comparison; owner-run post-move validations | Interim loader regressions were resolved by sharing ID mapping in `project.source_files` and registering source aliases for raw Lua/config-registry test runtimes, including fake `loadfile`. Remaining Core modules and package mappings need audit before further moves. Navigator separation is pending. |
