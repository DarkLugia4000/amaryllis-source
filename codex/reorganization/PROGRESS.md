# Amaryllis reorganization progress

[Plan](PLAN.md) | [Baseline](BASELINE.md) | [Acceptance criteria](ACCEPTANCE.md)

## Resume here

- **Status** Phase 6 remains in progress. The navigation module move is uncommitted; source, inventory, focused loader/navigation, vessel and Cobalt checks pass.
- **Next** Audit remaining Core modules and package mappings, then select the next bounded Phase 6 slice. Keep runtime performance, peak update storage, navigation timing and Python 3.12 checks open.
- **Candidate baseline** Source revision `a7875e389c2ba7406a1bae68ade93fb45c4c84a3`; planning commit `4fbe37553c4e739862c82f3626b1304912b69b29`. Current branch `codex/source-reorganization`; documentation commit `5c2f839` and inventory tooling commit `a1febbe` are on top.
- **Planned branch** `codex/source-reorganization`
- **Last verified implementation commit** `cd55832`, first Core layout slice.
- **Last verified tooling commit** `a1febbe`; pre-move `python project.py test vessel ui install build` passed 598 tests with zero failures and errors.
- **Open work** Audit and move remaining Core modules with package mappings. Navigator separation remains. Navigation timings, live runtime/performance and total update/rollback peak storage remain unmeasured. Python 3.12 CI and in-game acceptance are outstanding.

## Milestone tracker

| Milestone | Phases in execution order | Estimate | Status | Evidence |
|---|---|---|---|---|
| I. Repository foundations | 1, 2, 5a | 2–3 h | References and inventory delivered; full baseline qualification pending | [Baseline](BASELINE.md), [source inventory](INVENTORY.md), [navigation](NAVIGATION.md) |
| II. Architecture | 6, 7 | 3–5 h | Phase 6 first slice verified and committed; Core audit/moves and Navigator separation remain | [Baseline](BASELINE.md), [acceptance log](ACCEPTANCE.md) |
| III. Developer experience | 3, 4, 5b | 3–5 h | Pending | — |
| IV. Consolidation | 8, 9, 10a | 2–4 h | Pending | — |
| V. Qualification | 10b | 1–3 h | Pending | — |

## Model handoff

At the start of each session, check the current branch, HEAD and uncommitted changes against the latest entry. Resolve discrepancies before continuing. Preserve work from other sessions.

Before stopping or changing models, update **Resume here** and the tracker, then append a copy of the template under **Session log**. Keep prior entries intact. Record partial changes and failed checks even when there is no commit. Link detailed results in the acceptance log. Mark a phase verified only when its required checks pass.

Use the model identifier shown in the client. Record unavailable usage metrics as unknown. Keep model information in this log and out of Git author fields and commit messages.

## Session template

### YYYY-MM-DD · Session NN · Milestone / phase

- **Model and reasoning effort** …
- **Start / end / time zone** …
- **Active work time** …
- **Usage** Allowance remaining at start and end, reset time, and tokens if reported. Flag any reset or shared usage.
- **Branch and revisions** Starting HEAD, ending HEAD and last verified commit.
- **Scope** Intended outcome and acceptance checks.
- **Completed** Specific changes, affected files and commit IDs.
- **Decisions** Why each consequential choice was made and which contracts must remain intact.
- **Verification** Commands, pass/fail counts, skipped checks and reasons, evidence links.
- **Measurements** Before/after deltas and outstanding measurements.
- **Uncommitted work** Files, owner and what still needs checking.
- **Blockers or regressions** Reproduction steps and last known passing state.
- **Next action** Exact file, function or command to start with and expected result.
- **Status** In progress / blocked / ready for review / verified.

## Session log

### 2026-12-17 · Navigation Core slice · Milestone II / phase 6

- **Model and reasoning effort** GPT-6 Luna; reasoning effort unavailable. Usage and exact session times unavailable.
- **Scope** Move autopilot and route guidance into the navigation source directory while retaining the existing runtime module IDs. Keep anchor separate.
- **Completed** Moved the two Lua files byte-identically, added builder path mappings, updated the test fixture and documentation links, and regenerated the inventory. All eight packaged Core/State files remain byte-identical to the prior build.
- **Decisions** Preserve runtime paths and historical fingerprints so both source and bundled loading retain their existing contracts.
- **Verification** Focused loader/navigation checks passed 100 tests. Source and inventory checks passed. Vessel passed 267/267 and native Cobalt passed 35/35.
- **Measurements** Source file contents and packaged Core/State bytes unchanged for this slice.
- **Uncommitted work** Navigation move, builder mapping, test fixture, documentation and inventory changes remain available for review. No commit made.
- **Next action** Review the verified navigation move before committing. Continue the broader Phase 6 audit afterward.
- **Status** In progress.

### 2026-12-12 · Session 01 · Milestone I / phase 1

- **Model and reasoning effort** GPT-6 (Codex); reasoning effort unavailable.
- **Start / end / time zone** 2026-12-12, Europe/Berlin; exact start and end times unavailable.
- **Active work time** Approximately ten minutes.
- **Usage** Allowance and token counts unavailable.
- **Branch and revisions** Source anchor `a7875e389c2ba7406a1bae68ade93fb45c4c84a3`; planning commit `4fbe375`, documentation commit `5c2f839` and inventory tooling commit `a1febbe` are on the current branch. No source architecture implementation commit.
- **Scope** Capture reproducible source, test and local bundle baselines; update acceptance evidence and leave a complete handoff checkpoint.
- **Completed** Expanded [baseline](BASELINE.md) with Git and working-tree count scopes, test counts, current role-by-role package payload sizes from the local build manifest, runtime versions and explicit measurement limits. Added focused results to the [acceptance log](ACCEPTANCE.md). The documentation and catalogue tooling have since been committed by the session owner. Generated a local-only installer build in ignored `.cache/baseline-build`; no source or release deployment changes.
- **Decisions** Anchor source comparison at `a7875e3`; treat `4fbe375` as planning-only. Do not treat the December 1 role-size JSON as current installed-size evidence. Git/catalogue byte totals include all tracked source files; Lua-only bytes exclude JSON and manifests.
- **Verification** `python project.py check` passed on Python 3.14.7. `python project.py test vessel ui install build` passed 598 tests with zero failures and errors at `a1febbe` (vessel 262, UI 97, install 136, build 103). Native Cobalt 35 passed using ATLauncher delta Java with `cc-tweaked-1.21.1-forge-1.120.2`. Before registration of the new catalogue test module, a build-area run passed 100/101 and the default combined run passed 595/596; both had the same discovery failure. Fresh discovery and both source inventory tool tests passed after registration. Local build passed source-stability, archive and object checks. It did not compile Lua or run in-game acceptance.
- **Measurements** Source: 112 tracked files / 2,325,454 Git blob bytes; 80 Lua files / 2,277,777 bytes / 40,787 physical lines. Tests: 9 Python modules / 761,510 bytes / 14,278 physical lines / 535 statically counted `test_*` functions and methods. Fresh local build: media 4,026,195 bytes, minimum media capacity 4,042,579 bytes, core 1,758,922 bytes, state 549,140 bytes, library 4,323,418 bytes; all 14 auxiliary role package sizes with and without permanent receiver are in [baseline](BASELINE.md). Peak temporary storage, full suite, simulator, performance, protocol, hardware and navigation timing remain unmeasured.
- **Uncommitted work** This session edited `codex/reorganization/BASELINE.md`, `PROGRESS.md` and `ACCEPTANCE.md`; concurrent inventory and documentation edits are owned by their respective work.
- **Blockers or regressions** None observed. The fresh package build was dirty because documentation and catalogue files were present; its source-tree fingerprint and source-stability check passed. It reports `luaCompiled: false` and `inGameAcceptance: false`.
- **Next action** Complete the before-navigation exercises and measure peak temporary storage; then rerun the inventory generator's `--check` and reconcile any catalogue drift before phase 1 sign-off.
- **Status** In progress.

### 2026-12-12 · Session 00 · Planning

- **Model** GPT-6 (Codex). Reasoning effort and usage unavailable.
- **Completed** Organized the plan into five milestones and added the progress tracker and reusable session template.
- **Verification** Planning only. No runtime tests run or implementation phases signed off.
- **Next action** Start milestone I with the working-tree and revision check above.
