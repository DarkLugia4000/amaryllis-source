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
| Planning | Git inventory only | [Baseline](BASELINE.md) | Implementation pending |
