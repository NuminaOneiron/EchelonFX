# Tooling conventions

This document codifies the command-line contract every standalone tool in
`Harness/scripts/` follows. The `harness` CLI itself keeps its own, richer
contract (see `docs/USAGE.md`); everything here applies on top of it to the
standalone TypeScript (`bun scripts/<name>.ts`) and Python
(`python3 Harness/scripts/<name>.py`) tools.

## Invocation

- TypeScript tools run under Bun or Node >= 22.6 with type stripping; CI
  resolves the runner through `$JS_RUNNER`.
- Python tools run under Python >= 3.10.
- **C tools** (`tools/native/*/*.c` — reshade-fxc, vkexec, efx_catalog,
  efx_texresize) are compiled binaries: build with the bundled `build.sh` /
  `build.cmd` (gcc / clang / cc / tcc / MSVC, C99) or let
  the harness build them on demand into `Harness/tools/bin/`. The
  Both EchelonFX tools also ship as Windows PE executables under
  `Shaders/EchelonFX/Tools/`; their source remains under
  `Harness/tools/native/`. Build the pair with `efx_catalog/build.sh` or
  `build.cmd`. The scripts stage matching binaries together under the
  platform-specific Harness bin directory and run each native self-test.
  Harness checks the reported `--version` values before using a prebuilt pair;
  an older packaged PE is not accepted in place of the current source build.
  `efx_catalog` first validates the four required dirt PNGs and nine built-in
  `.cube` files, then standardizes LensDirt, generates both catalog headers,
  optimizes each cube-derived PNG atlas, and catalogs valid unpaired PNG
  atlas sources. Same-family CUBE and PNG tiers share one case-insensitive
  selector profile, ordered by detected size; duplicate family/size entries
  across formats are rejected before dirt resizing. `--check` builds expected
  headers and cube panels in scratch,
  checks live generated-panel SHA-256 values, and never writes to runtime
  assets. `--watch` hashes dirt PNG, LUT `.cube` and LUT `.png` contents, so
  same-size edits are detected. The current sources are catalog v20 and
  resizer v3. The checked-in Windows catalog PE is still binary v18 and is
  marked `rebuildRequired`; the resizer PE is binary v3 and matches source.
  Windows CI builds and self-tests both tools with
  `EFX_SKIP_PORTABLE_PACKAGE=1`, preserving the checked-in portable files, and
  uploads the source-built pair from `Harness/tools/bin/win32-x64/` as a
  workflow artifact. CI does not commit the binary or update manifest pins;
  the catalog artifact must be copied into the repository and the SHA-256 /
  version metadata updated before the package is considered refreshed. Linux
  CI retains the package opt-out. The paired build scripts stage both tools
  together. The Linux catalog build additionally cross-builds BOTH portable
  Windows executables when MinGW-w64 or Zig is available, avoiding a
  catalog/resizer source-version mismatch.
  `efx_texresize` uses Lanczos3 with premultiplied alpha. Its integrated PNG
  optimizer recompresses IDAT losslessly, preserves non-IDAT chunks byte-for-
  byte, and verifies decoded scanlines; same-size images skip resampling but
  are still optimized when a smaller encoding is available. Harness-managed
  validation additionally restores supported color metadata and checks the
  resized outputs before replacement. Both tools accept `--root` and
  `--version`; both support `--self-test`, and the catalog tool also
  supports `--check` and `--watch`.
- Every tool resolves its roots from the harness configuration
  (`loadConfigs()` for TS, the `ROOT = <repo>/Harness/..` derivation or the
  `--root` override for Python). No tool depends on the caller's working
  directory.

## Flags

| Flag | Meaning |
| --- | --- |
| `--group NAME` | Restrict the run to one shader group. Single-value everywhere except the two documented repeatable exceptions (`runtime-gpu.ts` and `audit-uninit-return.py` accept `--group` multiple times; the `harness` CLI takes the group as a positional argument instead; `runtime-gpu.ts` additionally accepts `--effect SUBSTR`). An unknown name is a **usage error (exit 2)**, never a silent zero-findings run. |
| `--except NAME` | Repeatable group exclusion (audit-family scripts). Unknown names are ignored by design (exclusions are subtractive). |
| `--json` | Machine-readable mode: stdout carries exactly one JSON document; human logs go to stderr where both streams exist. |
| `--self-test` | Embedded deterministic assertion suite. Combinable with other flags except where a tool documents otherwise (the argparse-based Python tools keep `--self-test` standalone-argument or equivalent rules as documented in their usage text). |
| `--strict` | Escalate: gate scripts exit 1 on findings that are advisory otherwise. |
| `--write` | Allow the tool to write its managed artifact (provenance manifest, warning baseline). Everything else is read-only. |
| `-h` / `--help` | Print usage and exit 0. Required on Python argparse tools; TS standalone scripts print their usage line on unknown-argument errors (exit 2) and treat bare `-h` the same way where a hand-rolled parser accepts it. |

Unknown flags are always a usage error (exit 2). Tools never silently ignore
an unrecognized argument.

## Exit codes

The five-class contract matches the `harness` CLI (`docs/USAGE.md`); the
standalone tools use the subset that applies to them:

| Code | Meaning |
| --- | --- |
| 0 | Pass: no findings (or the checked property holds, or `--self-test` passed, or a generator wrote/verified current outputs). |
| 1 | Findings: the tool found what it looks for, in the negative (bounds violations, drift, budget overruns, self-test failure). |
| 2 | Usage error: unknown flag, missing required flag, unknown `--group`. |
| 3 | Environment: a missing or unusable input the caller must fix outside the tool — absent vendored compiler, no `reports/latest/*.json` yet, no baseline/manifest on a verify run, corrupt or schema-incompatible stored state, missing Python dependency, unreadable or incomparable input files, malformed catalog inputs. |
| 4 | Internal error (unexpected crash). The `harness` CLI uses it; standalone tools let the runtime surface the failure (non-zero, unclassified). |

Two deliberately different families share this contract:

- **Gates** (round-8+ tools: array-bounds, technique-graph, uniform-defaults,
  provenance-manifest, freshness-gate, warning-trend, runtime-gpu,
  backend-cross-validate, equivalence-check, visual-diff, register-pressure)
  exit **1 on findings**. They are CI-wirable assertions.
- **Informational audits** (`audit-*.ts` family except where noted) exit **0
  even with findings**: their residue is triaged inventory, not a gate, and
  wiring them as pass/fail gates is a deliberate, documented decision (see
  `docs/CI.md`). They still exit 2 on usage errors and 3 on environment
  problems. The `audit-*.py` scripts are the opposite family by design:
  despite the `audit-` name they are CI-wirable **gates** —
  `audit-uninit-return.py` and `audit-runtime-warning-classes.py` exit **1 on
  findings** (and 3 when input files were unreadable), matching the TS gate
  family's semantics.

## Output format

- Human mode: a one-line summary (`<tool>: N scanned, M finding(s)` or the
  tool's documented banner form) followed by per-finding lines prefixed with
  a bracketed kind (`[KIND] [group] file:line — detail`). Errors and usage
  go to stderr; findings go to stdout.
- `--json` mode: stdout is exactly one `JSON.stringify(..., null, 2)`
  document (Python: `json.dumps(..., sort_keys=True)` for the compact
  generators, indent-2 for validators). No human lines interleave.
- Self-test mode: per-assertion `ok <name>` / `FAIL <name>` lines and a
  final `<tool> self-test: N/M passed` line; any FAIL exits 1.

## Self-tests

Every gate and generator carries a `--self-test` suite built on real
parsers/compilers/temp trees — never mocks for behavior the real
implementation can provide. The suite must be deterministic (fixed seeds,
no network, no wall-clock dependencies). `harness selftest` covers the CLI
itself; per-script suites cover the standalone tools.

## Determinism and path handling

- Tools never emit wall-clock timestamps into artifacts whose content should
  be reproducible (the provenance manifest is content-derived only; generator
  outputs are byte-stable for unchanged inputs).
- Path comparisons are case-insensitive where the host filesystem is.
- Written artifacts go to their documented managed locations
  (`reports/`, `artifacts/`, `ci/`), never into the shader tree except by the
  generators' documented generated blocks.

## Deviations (accepted, documented)

- `audit-compute-rules.ts` predates the import-safety guard and runs on
  import; it is a developer-invoked inventory tool and is excluded from
  programmatic import. (`audit-unused-assets.ts` used to share this
  deviation; it now parses the standard flags and still runs on import.)
- `fuzz-compute-rules.ts` is itself a pure test file: it runs on import and
  communicates via `process.exitCode`. Its mutation loops use a seeded LCG
  (fixed seed) per the determinism rule above.
- `gpu-doctor.ts` is a capability report, not a gate: findings never affect
  the exit code unless `--strict` is passed.
- `audit-dead-exports.ts` accepts the standard `--root DIR` form and, for
  compatibility, the legacy bare positional; with neither it audits the
  harness tree (its historical default).
- On the hand-rolled TS parsers, `-h`/`--help` (where accepted) exits 2 with
  the usage block rather than 0 - only the argparse-based Python tools treat
  help as a successful exit. This is accepted, documented behavior.


`efx_catalog` and `efx_texresize` are the EchelonFX native tools. The runtime assets remain as ordinary files under `Textures/EchelonFX/` and are included directly in backups. Mutating catalog runs standardize LensDirt PNGs, regenerate the selector headers and produce cube-derived LUT panels. `efx_texresize --optimize-file` accepts only metadata-free RGBA8 LUT panels and verifies every decoded sample, including alpha, before replacement. The paired catalog build script builds and stages both tools.
