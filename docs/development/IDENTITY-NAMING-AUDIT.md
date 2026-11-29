# Application identity naming and redundancy audit

Date: 27 November 2026

## Implemented naming contract

Local `/avionics/config.json` identity uses four fields:

| Canonical field | Legacy input spellings accepted during migration |
| --- | --- |
| `computerId` | `computerID`, `computer_id` |
| `app_core_id` | `coreId`, `coreID`, `core_id` |
| `label` | `computerLabel`, `computer_label` |
| `role` | `fleet_role` |

### The three core IDs (28 November 2026)

Each auxiliary computer records its core at three layers. They are kept as
independent cross-checks and named by layer:

| Layer | File and key | Earlier name |
| --- | --- | --- |
| Boot config, read before any app | `/config.json` `boot_core_id` | `core_id` (older: `server_id`) |
| Install receipt | `/avionics/config.json` `install.installer_core_id`, `install.installer_computer_id` | `install.coreID`, `install.computerID` |
| Running app | `/avionics/config.json` `app_core_id` | `coreId` |

The migrator renames the app and receipt names wherever a config is loaded.
Boot-config readers (bootstrap installer, auxiliary startup, console) run before
or without it and accept `boot_core_id`, then `core_id`, then `server_id`; all
names present must agree. Writers use only the new names. The desktop updater
renames all three on every auxiliary computer it updates. Status packets and
`status.json` keep their `installedCoreID` / `installedComputerID` fields.

The former auxiliary installer wrote eleven identity keys for these four values.
It now writes four. Seven repeated keys are eliminated from each of the fourteen
auxiliary application configs. Core and the standalone state reader use the same
canonical identity names.

The shared [Lua migrator](../../source/library/packages/common/app-identity.lua)
resolves legacy input before applications read identity. It checks all aliases and
scalar values before mutating the config, rejects conflicting values, removes the
old names and preserves other settings and the installation receipt. Zero is a
valid computer ID. IDs are integers in 0..65535; labels/roles are nonblank strings
of at most 128 bytes, with control characters rejected.

Existing files remain readable by the updated programs. Fresh installations,
web updates, desktop updates and subsequent core configuration saves write the
canonical form. Loading a file does not itself rewrite that file. Desktop update
planning also checks the canonical identity against the independently loaded
fleet assignment before writing anything.

## Scope and trace

The audit covered maintained Lua, Python and JSON under `source`, `disk-builder`
and `tools`, with test fixtures checked as consumers. Build caches, generated
installer output and runtime saves were excluded. A file inventory and exact-byte
comparison were recorded under `output/tests/identity-audit/`. Shared-module
expansion and all sixteen installed roles are covered by the build tests.

| Finding | Evidence | Resolution |
| --- | --- | --- |
| Installer manufactured ID/label/role aliases | `assets/installer.lua`, `makePreparedFiles` | Writes only canonical application fields; clears legacy aliases before committing. |
| Different application readers demanded different spellings | Heading loader, navigator storage, chamber/thrust hardware loaders, primary loader, core storage/IO and state reader | All use the shared migrator and canonical fields. |
| Update merges would restore removed aliases | `assets/setup.lua`, `updater.py` | Normalize retained config before writing; preserve settings and reject conflicting identity. |
| A settings save could resurrect legacy fields from disk | Core `Storage.saveConfigChanges` | Normalize the stored document before merging accepted edits. |
| State update request handling assumed old uppercase config fields | `state_update.lua` | Reads canonical config; accepts legacy config through the same migration boundary. Wire packet fields remain stable. |
| Bootstrap core/server aliases silently preferred one value | Installer `normalizeConfig` | Rejects disagreeing `core_id` and `server_id` values. The existing bootstrap protocol is retained. |
| Heading program checked the same OS/config label twice | `common/heading-main.lua` startup checks | One captured OS label and one receipt/config comparison. |
| Navigator's request and receipt objects used different internal core-ID spellings | `navigation/main.lua`, Receiver and Requests | Both internal objects use `coreId`; packet contracts remain unchanged. |
| Four thrust entry wrappers were byte-identical | `packages/thrust/{lb,rb,ls,rs}/main.lua` | One [shared thrust entry](../../source/library/packages/common/thrust-main.lua), expanded by the existing package-family machinery. |

## Repetitions that serve different purposes

These were inspected and retained:

- **Application identity versus `install` identity.** The application describes its
  configured role; the receipt pins the committed package, computer, label and core.
  Runtime checks compare those records with the OS identity and fleet registry.
- **Receipt `serverID` and `coreID`.** One identifies the installation transfer
  service, the other the flight core assignment. They currently coincide in the
  supported installation flow, but belong to different protocol relationships.
- **`serverSession`, `clientSession` and `coreSession`.** Installer transfer,
  requesting client and flight-runtime sessions have separate lifetimes.
- **Package version, JSON schema version and hardware config version.** A package
  revision is not the schema revision of every document inside it. Both
  `schemaVersion` and `schema_version` still exist across established document
  schemas; this pass does not rename unrelated schema/control fields.
- **Installer status fields for current versus installed packages.** During a
  replacement or recovery, an in-progress transfer and the last committed
  installation can legitimately differ.
- **Requested versus applied versus measured propulsion.** These are separate
  control and readback quantities, even when their numeric values coincide.
- **The maintained core console copy.** It is generated from the shared console
  with the core-specific Panel Home entry. The existing generator-consistency
  check remains active.

Network envelopes, receipts, registry records and remote-AP pairing documents
retain their existing field names. Their uppercase `coreID`/`computerID` fields
are protocol contracts, not extra aliases written into application config.

## Follow-up refactor

The follow-up refactor extracts shared behavior and preserves role-specific control:

1. **Chamber and thrust hardware adapters overlap substantially.** The audit
   found 1,570 shared unique nonblank lines between `chamber-hardware.lua` and
   `thrust-hardware.lua`. Their role-specific validation, discovery, writer and
   recovery behavior differs. Configuration loading, remote peripheral routing and
   the transmission adapter now live in `endpoint-hardware.lua`. Standalone thrust
   packages retain the shared loader and read-only corner-altitude sensor interface,
   and omit the unused lift-control implementation.
   Chamber lift logic remains in `chamber-hardware.lua`.
2. **Chamber thrust and standalone thrust controllers share an ancestry.** There
   were 998 shared unique nonblank lines between `chamber-thrust.lua` and
   `thrust-controller.lua`. `thrust-support.lua` now owns the identical target and
   direction interlocks, bounded session history, readback caching, role validation,
   modem discovery, hardware binding and authenticated restart handling. Packet
   processing, rundown and controller ticks remain in the role-specific modules.
3. **`primary_max_rpm` and `direct_max_request` represent a setting and its derived
   drive fraction.** `primary_max_rpm` is now the stored setting. The registry
   computes the fraction on demand; old fractions migrate using the existing
   nearest-RPM conversion. Load/settings-save, web update and offline update
   retain the commissioned cap. Migration runs before release defaults merge.
4. **Cockpit timeout settings remain unchanged by request.**
   `input_stale_seconds` gates the age of the latest lever state;
   `maximum_input_gap_seconds` bounds the interval between input samples. The UI
   currently updates both together. Their equal defaults alone do not establish
   that the two guards can be removed or merged.

## Maintenance and validation

The Lua migrator is the canonical runtime implementation. The setup program needs
it before application files exist, so its small embedded copy is generated by:

```text
python disk-builder/app_identity.py
```

The helper refreshes the generated setup block and the reviewed support-asset
hashes. The desktop updater has the equivalent Python migration; tests enforce
that both implementations accept the same alias contract and reject conflicts.

The shared module is included in core, state and all fourteen auxiliary bundles.
Package manifests were revised. Tests cover fresh installation, legacy input,
idempotence, scalar validation, conflict rejection without mutation, preserved
receipt/hardware data, all-role distribution, update/rollback and settings retention.
The installer fixture now delivers queued events, including checksum-loop yields
when setup files cross 64 KiB.

Full validation command:

```text
python project.py test
```

Changes are source changes. No live ComputerCraft installation is rewritten merely
by editing this repository.

## Follow-up verification (28 November 2026)

The full project suite passed: **424 tests, zero failures and zero errors**.
Coverage includes all sixteen role installations, source/bundle compilation and
roundtrips, readback freshness, direction and opposition interlocks, leased-command
recovery, synchronized primary rundown, restart handling, both update paths and
rollback. New checks exercise RPM migration before release defaults merge, live RPM
cap calculation, independent hardware factory bindings, and the actual chamber-link
corner sensor worker with a present or missing sensor. Settings-save checks retain
different values for the two input timers.

The four hardware/controller implementations and their extracted modules total
4,583 lines, compared with 7,108 lines in the previous committed implementations,
a net reduction of 2,525 lines. Input timing behavior remains unchanged.
