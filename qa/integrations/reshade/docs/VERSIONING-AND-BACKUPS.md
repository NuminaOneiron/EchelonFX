# Versioning and Backups

Harness keeps one empty `version-N` marker and versioned ZIP snapshots. The marker detects filesystem reverts; a full backup restores the source tree.

## Commands

```sh
harness backup                 # full backup
harness backup --with-gpu      # include optional GPU runtime/toolchain binaries
harness backup EchelonFX       # group snapshot
harness backup restore         # restore newest full archive
harness backup restore EchelonFX
```

Full archives use `reshade-shaders-vN-yyyymmdd-hhmmss.zip`. Group archives include the group name and share the retention pool, but do not participate in the full-backup freshness guard.

## Contents and exclusions

Full backups retain shader sources, all runtime textures, Harness source/config/docs/CI/scripts/tests, active regression goldens, performance baselines, required compiler/catalog tools, native rebuild sources, the `.github/**` workflow/configuration tree, and the allowlisted root files `.gitattributes`, `.gitignore`, `LICENSE` and `README.md`, plus version markers. The Git object database, arbitrary untracked root files and local credentials are not included. Optional GPU runtime binaries are omitted by default; `--with-gpu` includes them. Native sources and build scripts remain in either profile.

`Textures/EchelonFX/` is the canonical asset tree. Every file is stored as a normal `Textures/` ZIP entry. Manual extraction and `harness backup restore` both recreate the tree. The catalog generator reads those files in place and reports missing asset directories; restore the project from a backup if they are deleted. ZIP entries are compressed independently, so a package-free archive can be slightly larger than the former single-container snapshot; this avoids a second asset format and keeps each runtime file directly accessible.

Backups exclude sandbox runs, generated `artifacts/`, report history and `reports/latest/`, root runtime-GPU reports, `.last-run` snapshots, loose SPIR-V outputs, caches, logs, scratch/backup/temp files, inactive golden backups, native build intermediates, static libraries and duplicate compiler/build outputs. Externally supplied visual captures under `sandbox/input/` or `artifacts/captures/` must be preserved separately.

ZIP writing is streamed with bounded buffers, incremental CRC and a disk-backed central directory; ZIP64 is used when required. Entries use DEFLATE level 9 only when it reduces their size, otherwise the original bytes are stored. PNG optimization is lossless and separately verifies decoded samples and metadata. No texture is downsampled or lossily re-encoded by backup creation. Restore streams each entry to a temporary file and checks size/CRC before replacement.

## Storage and retention

The vault is selected in this order: configured `backup.dir`; writable sibling `upload/Backups/` in reverting-sandbox environments; otherwise `<repository>/Backups/`. Full and group archives share `backup.keepMax` (8 in the shipped config; code fallback 10), with oldest archives removed first.

## Restore and freshness

`harness backup restore` overlays the latest full archive (including the GitHub workflow tree and selected root metadata) and syncs the version marker. `harness backup restore <group>` restores that group's shader/texture snapshot; it does not restore Harness files or move the marker. A group archive is not a standalone source tree because shared root includes live outside the group.

Before sandbox work or production promotion, the freshness guard requires the marker to be at least as new as the latest full archive. Restore a stale tree before continuing. `harness version sync` is manual recovery and never lowers the marker.

## Cleanup and tests

`harness clean --obsolete` prunes expired sandbox runs, report history and regenerable artifacts; `--all` also clears reports/artifacts. Neither removes active goldens or performance baselines. Backup/ZIP/version self-tests cover loose texture inclusion, full/group restore, exclusions, integrity, retention, marker rules, freshness and vault placement.

See [USAGE.md](USAGE.md), [SELF-TESTS.md](SELF-TESTS.md), [ASSET-INVENTORY.md](ASSET-INVENTORY.md) and `tools/harness/src/backup.ts`.
