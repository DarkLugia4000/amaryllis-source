# Amaryllis documentation

Start here to find the maintained owner, pilot, architecture, systems, reference and development material. The source tree is authoritative for runtime behavior; operational guides describe supported use, while evidence and history pages record specific investigations or earlier implementations.

## Start by role

- **Owner / installer:** [Owner installation and first-flight guide](installation/Amaryllis-Owner-Installation-and-First-Flight.md), [chamber hardware setup](installation/Amaryllis-chamber-hardware-setup.md), [chamber and thrust migration](installation/Amaryllis-chamber-thrust-migration.md), and the [Disk Builder guide](../disk-builder/README.md).
- **Pilot:** [Pilot reference](installation/PILOT-REFERENCE.md) and [Autopilot guide](AUTOPILOT.md).
- **Developer:** [Architecture and file responsibilities](architecture/Amaryllis-Core-File-Responsibilities.md), [development workflow](development/WORKFLOW.md), [control tuning reference](development/TUNING-REFERENCE.md), and [flight model](development/FLIGHT-MODEL.md).
- **Maintainer:** [Maintenance catalogue](maintenance/Amaryllis-Maintenance-Catalogue.md), [state and telemetry architecture](architecture/STATE_MODULE.md), [route guidance](architecture/ROUTE-GUIDANCE.md), and [primary braking model](architecture/PRIMARY-BRAKING-MODEL.md).

## Current reference coverage

“Current” means a maintained guide or architecture note that describes the present interface or design. Follow its source links when behavior or configuration details matter. Historical notes and captured diagnostics are useful evidence, but do not treat them as current operating instructions without checking the linked source.

| Topic | Current reference | Coverage |
|---|---|---|
| Architecture and module ownership | [Core file responsibilities](architecture/Amaryllis-Core-File-Responsibilities.md) | Partial; source map and execution-cycle detail remain incomplete. |
| Owner setup, installation, update and rollback | [Owner installation](installation/Amaryllis-Owner-Installation-and-First-Flight.md), [Disk Builder](../disk-builder/README.md) | Current guides. |
| Pilot controls, startup, shutdown and recovery | [Pilot reference](installation/PILOT-REFERENCE.md), [Autopilot](AUTOPILOT.md) | Current guides; emergency-lift coverage should be checked against source. |
| Vertical control and steam trim | [Tuning reference](development/TUNING-REFERENCE.md), [flight model](development/FLIGHT-MODEL.md) | Partial; function-level stage map is in [navigation exercises](../codex/reorganization/NAVIGATION.md). |
| Route guidance and AP braking | [Route guidance](architecture/ROUTE-GUIDANCE.md), [primary braking model](architecture/PRIMARY-BRAKING-MODEL.md), [Autopilot](AUTOPILOT.md) | Current architecture notes; phase details continue to evolve. |
| Navigator, heading graphics and input | [CC Graphics](development/CC-GRAPHICS.md) | Partial; input-to-Core request path is linked in [navigation exercises](../codex/reorganization/NAVIGATION.md). |
| Telemetry, snapshots, persistence and faults | [State module](architecture/STATE_MODULE.md), [runtime globals](architecture/RUNTIME-GLOBALS.md), [sensor fallback](architecture/SENSOR_FALLBACK.md) | Current architecture notes; protocol and persisted-format reference is incomplete. |
| Configuration defaults, shipped tuning and learned values | [Tuning reference](development/TUNING-REFERENCE.md), [Disk Builder](../disk-builder/README.md) | Partial; external physics dependencies and gyro settings need a consolidated reference. |
| Fleet roles, registration and repair | [Maintenance catalogue](maintenance/Amaryllis-Maintenance-Catalogue.md), [Disk Builder](../disk-builder/README.md) | Current utility and install references; role assignment internals are linked in [navigation exercises](../codex/reorganization/NAVIGATION.md). |
| Development setup, testing, simulator and release | [Development workflow](development/WORKFLOW.md), [Disk Builder](../disk-builder/README.md) | Current workflow; simulator and release detail may require source/tool verification. |

The table is a coverage guide, not a claim that every topic has a complete reference. The remaining gaps are recorded explicitly so that planning material is not mistaken for delivered documentation.

## Architecture

- [Core file responsibilities](architecture/Amaryllis-Core-File-Responsibilities.md)
- [State computer and cockpit telemetry](architecture/STATE_MODULE.md)
- [Vessel sensor fallback](architecture/SENSOR_FALLBACK.md)
- [Shared runtime values](architecture/RUNTIME-GLOBALS.md)
- [Course route guidance](architecture/ROUTE-GUIDANCE.md)
- [Primary braking model](architecture/PRIMARY-BRAKING-MODEL.md)

## Installation and operations

- [Owner installation and first-flight guide](installation/Amaryllis-Owner-Installation-and-First-Flight.md)
- [Chamber hardware setup](installation/Amaryllis-chamber-hardware-setup.md)
- [Split chamber and thrust installation](installation/Amaryllis-chamber-thrust-migration.md)
- [Builder, installer and updater instructions](../disk-builder/README.md)
- [Pilot reference](installation/PILOT-REFERENCE.md)
- [Maintenance paths and utilities](maintenance/Amaryllis-Maintenance-Catalogue.md)

## Diagnostics and evidence

These are dated records of observed behavior or measurements, not general operating procedures.

- [Cockpit timing investigation](diagnostics/COCKPIT_TIMING_RUN.md)
- [Lift debug recordings](diagnostics/LIFT_DEBUG_RUNS.md)
- [Pressure integration evidence](diagnostics/PRESSURE-EVIDENCE.md)
- [Propulsion fit](diagnostics/PROPULSION-FIT.md)

## Development

- [Development workflow](development/WORKFLOW.md)
- [CC Graphics display preparation](development/CC-GRAPHICS.md)
- [Control refactoring evidence and measurements](development/CONTROL-REFACTOR-EVIDENCE.md)
- [Flight and thrust tuning reference](development/TUNING-REFERENCE.md)
- [Offline flight model](development/FLIGHT-MODEL.md)
- [Git migration and verification](development/GIT-MIGRATION.md)
- [Maintenance delivery record](development/MAINTENANCE-ROADMAP.md)
- [Flight refactor record](development/FLIGHT-REFACTOR.md)
- [Dead-code audit record](development/DEAD-CODE-AUDIT.md)
- [Identity and naming audit](development/IDENTITY-NAMING-AUDIT.md)

## Plans and project records

Plans and handoffs capture intent at a point in time. Check their status sections and current source before treating planned work as implemented.

- [Computer systems plan](plans/Amaryllis-project-plan.md)
- [Next-session scope](plans/Amaryllis-next-session-plan.md)
- [Navigator information and warnings](plans/NAVIGATOR-INFORMATION-PLAN.md)
- [UI presentation](plans/UI-PRESENTATION-PLAN.md)
- [Post-graphics cleanup plan](plans/POST-GRAPHICS-CLEANUP.md)
- [Maintenance handoff, October 31](development/HANDOFF-CLAUDE.md)

## History

These are explicitly historical implementation notes or changelogs. They are retained for context and do not define current behavior.

- [Disk Builder changelog](../disk-builder/CHANGELOG.md)
- [Superseded owner installation draft (v3)](installation/Amaryllis-Owner-Installation-and-First-Flight-DRAFT-v3.md); use the [current owner installation guide](installation/Amaryllis-Owner-Installation-and-First-Flight.md) for present procedures.
- [Pre-Git project history](history/LEGACY-HISTORY.md)
- [Lift kill and chamber status update](history/KILL_AND_CHAMBER_STATUS.md)
- [Propulsion v104](history/PROPULSION-v104.md)
- [State module work notes](history/STATE_MODULE_WORK.md)
