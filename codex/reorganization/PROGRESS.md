# Amaryllis reorganization progress

[Plan](PLAN.md) | [Baseline](BASELINE.md) | [Acceptance criteria](ACCEPTANCE.md)

## Resume here

- **Status** Planning documents prepared. Implementation has not started.
- **Next** Milestone I, phase 1. Check the working tree and branch, preserve the planning files, confirm the baseline revision and establish the isolated branch before editing source.
- **Candidate baseline** `a7875e389c2ba7406a1bae68ade93fb45c4c84a3` on local main. Only the Git inventory has been measured.
- **Planned branch** `codex/source-reorganization`
- **Last verified implementation commit** None yet.
- **Open work** Capture test, storage and performance baselines. Freeze review inventories and navigation checkpoints before restructuring.

## Milestone tracker

| Milestone | Phases in execution order | Estimate | Status | Evidence |
|---|---|---|---|---|
| I. Repository foundations | 1, 2, 5a | 2–3 h | Pending | [Initial inventory](BASELINE.md) |
| II. Architecture | 6, 7 | 3–5 h | Pending | — |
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

### 2026-12-12 · Session 00 · Planning

- **Model** GPT-6 (Codex). Reasoning effort and usage unavailable.
- **Completed** Organized the plan into five milestones and added the progress tracker and reusable session template.
- **Verification** Planning only. No runtime tests run or implementation phases signed off.
- **Next action** Start milestone I with the working-tree and revision check above.
