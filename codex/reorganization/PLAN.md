# Amaryllis source reorganization

[Progress and session template](PROGRESS.md) | [Baseline](BASELINE.md) | [Acceptance criteria](ACCEPTANCE.md)

A maintainer should be able to locate a behaviour, identify its inputs and outputs, change it and find the tests that verify it. Preserve the behaviour of installed ships throughout.

## Working agreement

Use a clean, recorded starting revision on `codex/source-reorganization`. Confirm the baseline before moving files. Keep each phase independently reviewable and passing. Record the commit, validation evidence and outstanding issues in the acceptance log. Stop at a regression until resolved. Track unrelated bugs separately and fix them in separate commits after equivalence is established.

## Milestones

Follow the milestone order below. Phase numbers remain stable for references across sessions. Time ranges estimate active work. Update them after the inventory. Log each session in [Progress](PROGRESS.md), including incomplete work. Run the [validation checklist](ACCEPTANCE.md) after each phase.

### I. Repository foundations (2–3 hours)

| Phase | Deliverable | Exit evidence |
|---|---|---|
| 1. Inventory | Map entry points, imports, dynamic consumers, globals, configuration owners and installed paths. | Complete baseline and initial navigation timings |
| 2. Documentation | Index current owner, pilot, architecture, systems, reference and development guides in docs/README.md. Archive superseded material with replacement links. | Link check and coverage matrix |
| 5a. Catalogue tooling | Define inventory inputs and scaffold generation and drift checks. | Reproducible inventory of the starting tree |

### II. Architecture (3–5 hours)

| Phase | Deliverable | Exit evidence |
|---|---|---|
| 6. Core | Move one subsystem at a time. Update imports, bundle collection, state reader, tests and installer paths together. | Source and bundled execution agree after each move |
| 7. Navigator | Separate page rendering, shared graphics and overlays where ownership is distinct. | Compare rendered states, touch regions and refresh cadence |

### III. Developer experience (3–5 hours)

| Phase | Deliverable | Exit evidence |
|---|---|---|
| 3. Readability | Document module ownership and function inputs, state changes, results, units, timing and failure paths. Add sections following execution order. | Review sample from each subsystem against its implementation |
| 4. Editor support | Add LuaLS definitions for external APIs and internal contracts. Keep development files out of releases. | Diagnostics and cross-module navigation checks |
| 5b. Catalogue | Generate a source map and configuration reference from authoritative definitions. Include callers, tests and docs. Mark dynamically resolved dependencies. | Repeat generation produces no diff and drift checks pass |

### IV. Consolidation (2–4 hours)

| Phase | Deliverable | Exit evidence |
|---|---|---|
| 8. Tests | Share fixtures and organize tests by behaviour. Preserve discovery and test selection. | Original assertions and scenarios accounted for |
| 9. Cleanup | Remove verified dead paths and consolidate equivalent logic. Check older saves, dynamic imports and migration consumers first. | Removal ledger with evidence and regression tests |
| 10a. Distribution | Review development-only payload and optimize packaging where measured. | Compare installed sizes and prove bundle round-trip equivalence |

### V. Qualification (1–3 hours)

| Phase | Deliverable | Exit evidence |
|---|---|---|
| 10b. Final validation | Regenerate references, run full regression and simulator checks, compare installed sizes, control timing and recovery. Repeat navigation exercises. | Completed baseline comparison, signed-off scorecard and all gates passing |

## Ownership decisions

Use flight.lua and flight/ as the first example of a public entry point and private helpers. Evaluate propulsion, navigation, controls, telemetry, network, runtime, diagnostics and common utilities as Core boundaries. Keep hardware and installation contracts stable. Assign shared code to the narrowest owner that actually uses it.

Use snake_case for internal Lua filenames, directories and new configuration keys, PascalCase for modules, camelCase for functions and locals, and UPPER_SNAKE_CASE for constants. Preserve public identifiers and serialized keys. Document exceptions required by existing packages. Keep familiar mathematical names such as dt and kp.

## Required developer references

- [ ] Architecture, source map, fleet roles and runtime cycle including worker and yield boundaries
- [ ] Startup, airborne adoption, shutdown, emergency lift and recovery
- [ ] Vertical control, steam trim, leveling, propulsion, steering and strafe
- [ ] Anchor, route guidance, autopilot phases and braking
- [ ] Protocols, telemetry, snapshots, persistence and diagnostic faults
- [ ] Configuration defaults, shipped tuning, installation overrides, learned values, runtime state and external physics dependencies including gyro settings
- [ ] Fleet registration, installation, self-update and rollback
- [ ] Navigator, heading graphics and input handling
- [ ] Development setup, testing, simulator, builds and release process

Each topic needs a current linked reference. Reuse existing pages where possible. Record the owner, inputs, outputs, units, update cadence, failure behaviour, persistence and relevant tests for each control stage.
