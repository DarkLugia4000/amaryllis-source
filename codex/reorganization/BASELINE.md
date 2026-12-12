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
| Production Lua physical / code / comment / blank lines | - | - | - |
| Production Lua bytes / modules / functions | - | - | - |
| Test code lines / bytes / discovered cases | - | - | - |
| Substantial duplicate groups / lines | - | - | - |
| Core bundle bytes | - | - | - |
| Installed bytes by computer role and peak update usage | - | - | - |
| Mean / p95 control time, ms | - | - | - |
| Allocated bytes per control update | - | - | - |
| Payload bytes by message type and send rate | - | - | - |
| Hardware dispatch and display refresh rates | - | - | - |
| Persistent writes per scenario | - | - | - |
| Timed navigation exercises | - | - | - |
| Source, vessel, UI, install, build and combined results | - | - | - |
| Native scenarios, simulator and supported Python CI | - | - | - |

## Counting and comparison rules

1. Use the same language-aware counter and version on both revisions. Count mixed lines as code, comment-only lines separately and multiline string content as code. Report tests, development definitions and generated files separately.
2. Freeze the duplicate detector, minimum block size, exclusions and baseline group list before cleanup. Review matches for equivalent semantics.
3. Build from clean checkouts with identical packaging options. Measure fresh installations for every role and record maximum temporary storage during update and rollback.
4. Replay identical startup, steady flight, navigation, recovery and emergency fixtures. Keep hardware, runtime, warmup and sampling windows fixed. Record repetitions, sample counts and run-to-run spread. Mark noisy or unavailable measurements inconclusive.
5. Report moved, consolidated, removed and introduced code separately. Include added documentation and net installed byte changes. A move alone saves zero lines.
