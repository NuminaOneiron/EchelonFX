# Harness CLI Reference

Every command, flag, output format and exit code of `harness`, the ReShade shader harness CLI. The launcher `tools/harness/bin/harness` (bash) / `bin/harness.cmd` (Windows) prefers Bun and falls back to Node.js (Node 22.6–22.17 and 23.0–23.5 use `--experimental-strip-types`; Node 22.18+ and 23.6+ strip types by default).

Invocation: `harness <command> [args] [options]`

## Exit code contract

| Code | Constant | Meaning |
|---|---|---|
| `0` | `EXIT_OK` | Pass (or informational success) |
| `1` | `EXIT_FAILURES` | Validation failures (failed gates, missing dependencies, report says fail) |
| `2` | `EXIT_USAGE` | Usage error: unknown command, unknown option, unknown group, unknown target, missing flag value |
| `3` | `EXIT_ENVIRONMENT` | Environment missing — most commonly `reshade-fxc` not built; `harness doctor` diagnoses and also exits 3. (`prepare` with unresolved includes/textures exits 1 instead) |
| `4` | `EXIT_INTERNAL` | Internal error (unexpected exception; message and stack logged with `--verbose`) |

The native compiler `reshade-fxc` has its own exit codes: `0` = success, `1` = usage error, `2` = preprocessing/compilation error.

## Commands

### `harness list`

Lists all discoverable shader groups under `shadersRoot` (default `../../../Shaders`), with effect-file and preset counts. Always exits 0.

```sh
harness list
# Discovered 44 shader group(s) under .../Shaders:
#   AstrayFX — 10 effect file(s)
#   SweetFX — 17 effect file(s), 3 preset(s)
#   ...
```

### `harness prepare <group>`

Copies the group plus its full dependency closure (includes, resolved textures, presets) into an isolated sandbox at `sandbox/working/<runId>/` and writes a `manifest.json` (effects, includes, textures, presets, missing entries). Missing includes/textures are reported as warnings and cause exit code 1.

```sh
harness prepare SweetFX
harness prepare SweetFX --run-id myfix     # named sandbox, reusable across runs
```

Pipeline commands (`validate`/`test`/`stress`/`benchmark`) prepare a sandbox automatically if one with that run id does not exist. Edit files under `sandbox/working/<runId>/Shaders/` to make changes, then re-run with `--run-id <id>`.

### `harness check-collisions`

Codebase-wide cross-effect texture collision check. The ReShade runtime merges same-named texture declarations across every loaded effect (source/runtime.cpp): a name declared with a different semantic hard-fails the later effect (this is what broke `SweetFX/SMAA.fx` against `dragoncosmico/FakeRaytracingFull.fx`), and a differing non-semantic description (width/height/depth/levels/format) silently rebinds the effect onto the first declaration's texture (what rebinded `dragoncosmico/SSVS.fx`'s RGBA8 `ShadowTex` onto `NiceGuy_Lamps.fx`'s R16f buffer). Per-effect compilation cannot see any of this, so this command parses every effect with the vendored compiler (`--dump-textures`: scope-mangled unique names, const-folded dimensions, semantic, format, levels, `pooled`/`source` annotations) and simulates the runtime's merge rules over all declarations at once.

```sh
harness check-collisions
```

Findings: `SEM-TEX-NAME-SEMANTIC-CONFLICT` / `SEM-TEX-NAME-DESCRIPTION-CONFLICT` / `SEM-TEX-NAME-SOURCE-CONFLICT` (errors, exit 1) and `SEM-TEX-NAME-SHARED-SCRATCH` (info: identical non-pooled scratch shared across effects — allowlist with a reason when the chaining is intentional, as done for the Barbatos/ZenteonFX/BFBFX/LumeniteFX frameworks and the ecosystem-wide `texMotionVectors` convention). Pooled textures with identical descriptions are shared memory by design and never reported. Runs in CI before the per-group sweep (both `run-local.sh` and `run-local.ps1`).

### `harness validate <group>`

Fast gate check: sandbox isolation, full compile matrix, dependency resolution, static analysis (numerics, portability, semantics, perf model findings), gates, report. No goldens, no stress, no benchmark, no visual.

```sh
harness validate SweetFX
harness validate SweetFX --target d3d11-sm50 --target vulkan-spirv
harness validate SweetFX -D RESHADE_DEPTH_INPUT_IS_REVERSED=1
harness validate SweetFX --json
```

### `harness test <group>`

`validate` plus regression goldens, the performance benchmark (baseline compare) and visual regression (when capture pairs are supplied). First run records goldens/perf baselines and reports `baseline-created` for those dimensions.

```sh
harness test SweetFX
harness test SweetFX --run-id myfix
```

### `harness stress <group>`

Re-runs the compile matrix (required targets only) across all stress scenario permutations — 31 by default: 5 depth-input flag sets, 3 color spaces (sRGB/scRGB/HLG), 9 resolution extremes (1x1 .. 7681x4321), 5 ReShade versions (40800/50000/60100/60500/60800), performance mode on/off, permutation flag 0/1, and 5 repeat-compile stability runs.

Workload cap: all effects for groups with <= 8 effect files, otherwise the first 8 (effects are processed in sorted order). All permutations run regardless. A per-group override (`effectLimitByGroup` in `config/stress-scenarios.json`) can raise the cap when every production effect of a group needs coverage (EchelonFX: 21 — every production effect of the group, production effects keep priority over fixtures).

Effects with an intentional minimum-ReShade-version `#error` guard are recorded as expected skips under older `reshade-version-range` permutations (visible in the report scenario detail), never as silent passes or failures.

```sh
harness stress SweetFX
harness stress SweetFX --scenario color-space-permutations
harness stress SweetFX --scenario depth-input-permutations --scenario resolution-extremes
```

### `harness benchmark <group>`

Static performance cost model plus baseline comparison, and (like `test`) visual regression when captures are supplied. On the first run a baseline is recorded in `reports/baselines/<group>.json`; subsequent runs compare metrics against thresholds in `config/perf-thresholds.json`, then refresh the baseline on a pass and preserve it on a fail (a persistent regression keeps failing until fixed, or the baseline is re-recorded by deleting the file). If `sandbox/input/<group>/frametime.csv` exists, external frametime measurements are ingested (see below).

Compile-time metrics are reported as three numbers: `compileTimeMsTotal`
(whole matrix wall-clock, legacy), and since the research-integration update
`compileTimeMsMedian` / `compileTimeMsMad` — the median and median-absolute-
deviation across the matrix's successful compiles (research §15 statistics).
The `compileTimeMedian` threshold in `config/perf-thresholds.json` gates the
median (percent + absolute floor); the MAD is reported as context. First run
after adoption records the new baseline keys as `info` and does not fail.

```sh
harness benchmark SweetFX
```

### `harness report <group>`

Regenerates the Markdown report (`reports/latest/<group>.md`) from the latest JSON run. Exits 1 if the recorded overall verdict is `fail`. Useful after editing a report or checking history.

```sh
harness report SweetFX
```

### `harness promote <group>`

Builds the review package for promoting sandbox changes back to production (see [PROMOTION.md](PROMOTION.md)). Without `--apply` nothing is written to production. Requires a prior pipeline run (report in `reports/latest/<group>.json`) and the sandbox still existing (`--run-id` to point at a kept sandbox).

```sh
harness promote SweetFX                      # package only, for review
harness promote SweetFX --apply              # apply after gates pass (git backup branch first)
harness promote SweetFX --apply --force      # apply despite failed gates; waiver recorded
```

### `harness update-deps`

Updates the vendored ReShade FX compiler (tools/native/reshade-fxc/vendor) to the latest upstream crosire/reshade release: resolves the newest `vX.Y.Z` tag without the GitHub REST API (git ls-remote, releases.atom fallback), downloads the release tarball, syncs the pinned vendored file set byte-identically, refreshes the SPIR-V headers, rewrites `version.h`/provenance, rebuilds `reshade-fxc`, and smoke-tests every backend. Runs automatically (throttled, default once per 24h, config `autoUpdate`) before harness runs; `--check` reports without applying.

```sh
harness update-deps --check
harness update-deps
```

### `harness doctor`

Environment and toolchain capability report: OS/arch/runtime, CPU, best-effort GPU probe (informational only), `reshade-fxc` availability/version/backends (from `reshade-fxc.build.json`), shader and texture tree counts, and honest notes about platform limitations. Exits 3 if `reshade-fxc` is missing.

```sh
harness doctor
```

### `harness selftest [filter]`

Runs all Harness self-tests. An optional substring filter runs only matching suites (e.g. `harness selftest color`). Exits 1 if any assertion fails. See [SELF-TESTS.md](SELF-TESTS.md).

```sh
harness selftest
harness selftest integration
```

### `harness version [sync]`

Version-marker status: the `version-N` run counter at the codebase root, the backup directory (with detection reason), the newest backup archive, the retention count against the cap, and the freshness verdict (marker vs newest backup). Exits 3 when the codebase is behind the newest backup. `harness version sync` re-aligns the marker to the newest backup version after a manual restore (never lowers it). See [VERSIONING-AND-BACKUPS.md](VERSIONING-AND-BACKUPS.md).

```sh
harness version            # status + freshness check
harness version sync       # after a manual unzip restore
```

### `harness backup [restore|<group>]`

Creates a compact versioned ZIP of `Shaders/`, `Textures/`, the essential Harness tree and the `version-N` marker. The default omits generated run data, caches, logs, temporary files, build intermediates and optional GPU runtime binaries. Add `--with-gpu` to include lavapipe, vkexec, glslang and SPIR-V tools. `harness backup <group>` creates a group-scoped snapshot with the same Harness profile; `restore` restores the newest full archive, while `restore <group>` restores only that group's shader and texture files. Full and group archives share one retention pool. A successful `promote <group> --apply` also creates a compact full backup. External captures under `sandbox/input/` and `artifacts/captures/` are not bundled. See [VERSIONING-AND-BACKUPS.md](VERSIONING-AND-BACKUPS.md).

```sh
harness backup                    # compact snapshot
harness backup --with-gpu         # include optional GPU tools
harness backup EchelonFX          # group snapshot
harness backup restore            # restore newest full snapshot
harness backup restore EchelonFX  # restore group shader/texture files
```

### `harness clean [--all|--obsolete]`

Removes `sandbox/working/` and `sandbox/output/` contents. With `--all` also clears `reports/history/`, every regenerable `artifacts/` transient (logs, compiler-output, metrics, diffs, ci, preprocessed, texture-dumps, deps-update, runtime-warning-audit) and stale `*.last-run.json` golden snapshots. With `--obsolete` prunes only regenerable state past its configured retention (old sandbox runs, report history, transient artifacts, stale golden snapshots) and reports the bytes freed. `artifacts/captures/` (externally supplied user inputs) is kept; perf baselines (`reports/baselines/`) and goldens (`tests/regression/goldens/`) are always kept. `--all` and `--obsolete` are mutually exclusive. Always exits 0.

Pipeline runs also self-prune: after each run only the newest `sandbox.keepRuns` (config, default 10) working/output run directories are kept; the live run is never pruned and `keepRuns: 0` disables retention (unbounded history). `clean` remains the manual full sweep.

## Global options

| Option | Applies to | Meaning |
|---|---|---|
| `--config <path>` | all | Config file (default: `config/harness.config.json`, resolved relative to the shader-harness root (`qa/plugins/tools/reshade-shader-harness/`)) |
| `--json` | all | Machine-readable mode: stdout carries only the final JSON object, all console output moves to stderr (see below) |
| `--strict` | pipeline | Escalate compiler warnings and informational-target failures to failures |
| `--run-id <id>` | prepare/pipeline/promote | Use/label a specific run id; reuses an existing sandbox |
| `--target <name>` | pipeline | Restrict compile matrix to specific target(s); repeatable. Unknown target = exit 2 |
| `--color-space <name>` | test/benchmark | Visual comparison color space: `srgb`, `scrgb` or `hlg` (default from config: `srgb`) |
| `--define K=V` / `-D K=V` | pipeline | Extra preprocessor define for the compile-matrix stage of validate/test/benchmark; repeatable. Bare `-D KEY` defines `KEY=1`. Stress permutations do NOT ingest these defines — each scenario carries its own define set by design. Note: `-D` cannot override ReShade built-in runtime defines (first-wins preprocessor, matching the real runtime) — use stress scenarios/flags for those |
| `--scenario <name>` | stress | Restrict stress to specific scenario(s); repeatable |
| `--allowlist <path>` | pipeline | Warnings allowlist file (default: `config/warnings-allowlist.json`) |
| `--tolerance <json>` | — | JSON override for visual tolerances, e.g. `{"pixelTolerance":0.004,"maxDeltaTolerance":0.02,"psnrFloor":42,"percentOverToleranceLimit":0.001,"perceptualDerivativeMeanLimit":0.02,"perceptualDerivativeP99Limit":0.06}`; defaults come from `config/harness.config.json` (`visual` section) |
| `--timeout <ms>` | pipeline | Per-compile timeout in ms (default: 120000) |
| `--concurrency <n>` | pipeline | Parallel compiles (default: 8) |
| `--force` | promote | Force promotion past failed gates; each failed gate is recorded as a waiver in the package manifest |
| `--apply` | promote | Apply the promotion patch to production after gates pass |
| `--with-gpu` | backup | Include the optional lavapipe/Vulkan and GLSL/SPIR-V runtime tools in the archive |
| `--verbose` | all | Debug logging (includes stack traces on internal errors) |
| `--quiet` | all | Console shows errors only (JSONL logs are still written) |
| `--no-color` | all | Disable ANSI colors |
| `--check` | update-deps | Report-only dependency check (parsed globally; any other command warns and ignores it) |
| `--all` | clean | Extend the clean to history/artifact transients (parsed globally; any other command warns and ignores it) |
| `-h`, `--help` | all | Print usage; exits 0. Bare `harness` prints usage and exits 2 |

## Scenario control

### `--target <name>` — compile matrix restriction

Valid values are the target names from `config/targets.json` (see [API-COMPATIBILITY.md](API-COMPATIBILITY.md) for the full matrix):

`d3d9-sm30`, `d3d10-sm40`, `d3d11-sm41`, `d3d11-sm50`, `d3d12-sm60`, `d3d12-sm66`, `opengl-glsl`, `vulkan-glsl`, `vulkan-spirv`

Without `--target`, all 9 targets are compiled. Note that restricting the matrix also restricts gate evidence: the `compile.requiredTargets` gate evaluates only the targets that were actually compiled.

### `--scenario <name>` — stress scenario restriction

Valid values are the scenario names from `config/stress-scenarios.json`:

| Scenario | Permutations |
|---|---|
| `depth-input-permutations` | 5 combinations of `RESHADE_DEPTH_INPUT_IS_REVERSED` / `IS_UPSIDE_DOWN` / `IS_LOGARITHMIC` |
| `color-space-permutations` | `srgb`, `scrgb`, `hdr10-hlg` |
| `resolution-extremes` | 1x1, 4x4, 640x480, 1280x720, 1366x768, 1920x1080, 2560x1440, 3840x2160, 7681x4321 |
| `reshade-version-range` | 40800, 50000, 60100, 60500, 60800 |
| `performance-mode` | off, on (`__RESHADE_PERFORMANCE_MODE__`) |
| `permutation-flag` | 0, 1 (`__RESHADE_PERMUTATION__`) |
| `repeat-stability` | 5 identical repeat compiles (nondeterminism / state-leak detection) |

## Visual regression input format

Visual validation compares **externally captured** renders (e.g. ReShade screenshots taken with the base and the candidate shader versions). Place inputs in `sandbox/input/<group>/`. The harness never captures images itself.

**Auto-discovery** — for each pair `X.base.png` + `X.candidate.png` (also `.bmp`/`.tga`):

```
sandbox/input/SweetFX/
├── Scene01.base.png
├── Scene01.candidate.png
├── Scene02.base.png
└── Scene02.candidate.png
```

**Explicit list** — a `pairs.json` in the same directory:

```json
[
  { "base": "Scene01.base.png", "candidate": "Scene01.candidate.png" },
  { "base": "hdr-scene.base.png", "candidate": "hdr-scene.candidate.png", "colorSpace": "hlg" }
]
```

Comparison happens in scene-linear light for the selected color space (`--color-space`, default from config) with tolerances from `config/harness.config.json`. Failing comparisons write a heat-map diff image to `artifacts/diffs/<runId>/`. When no pairs are supplied, the `visual.tolerance` gate is **skipped** — never reported as passed.

**JPEG/DDS are not decoded** (header/dimension probes only) — convert captures to PNG or BMP before use. Interlaced PNGs are rejected by the decoder.

## External frametime ingest

`sandbox/input/<group>/frametime.csv` — one frame time in milliseconds per line. Lines starting with `#` or with a letter (headers) are skipped; values outside [0.01, 10000) ms are ignored. The first 10 valid samples are discarded as warm-up, then at least 60 measured samples are required (both values come from `externalTiming` in `config/perf-thresholds.json`). The harness computes measured-sample count, mean frame time, P99 and FPS, records them in the perf baseline/report, and prints them in the log. A shorter capture is warned about and ignored. The mean frame time is used for the external regression decision; P99 is retained as a diagnostic baseline/report value and is not independently gated. The baseline stores a capture-policy version plus the configured warm-up and measured-sample counts. Legacy measurements or baselines created with different sample settings are reported as non-comparable and are not used for a regression decision; the next accepted capture establishes a compatible baseline. When both the perf baseline and current run carry valid ingested frame-time means under the same policy, a regression beyond `externalTiming.framerateRegressionPercent` (default 5%) fails the `performance.thresholds` gate.

## Machine-readable output (`--json`)

With `--json`, stdout carries **only** the final JSON object — every human-readable
log line and step banner routes to stderr, so `harness <cmd> ... --json | jq` stays
pipeable for every command:

```json
{
  "exitCode": 0,
  "runId": "SweetFX_20261001-160505_ysd5",
  "overall": "pass",
  "report": "qa/plugins/tools/reshade-shader-harness/reports/latest/SweetFX.json"
}
```

- `exitCode` is always present. For pipeline commands (`validate`/`test`/`stress`/`benchmark`) the object also includes `runId`, `overall` (`pass` | `fail` | `baseline-created`) and `report` (Harness-root-relative path to the latest JSON report).
- On internal errors the object includes `error` with the message.
- Artifact paths persisted inside the report JSON (`artifacts.log`, `artifacts.compilerOutput`, `artifacts.preprocessed`) are Harness-root-relative with forward slashes, so reports stay reproducible across machines.

The full machine-readable result of a run is the report JSON itself (`reports/latest/<group>.json`, schema version 1) — see [ARCHITECTURE.md](ARCHITECTURE.md) for the schema overview.

## Structured logging

Every command writes a JSONL log to `artifacts/logs/<runId>.jsonl` (named `cmd_<command>_<epoch-ms>.jsonl` by default, or the `--run-id` label). Each record:

```json
{ "ts": "2026-10-01T16:05:05.902Z", "level": "info", "msg": "== Compile matrix ==", "data": null }
```

Levels: `debug` (only with `--verbose`), `info`, `warn`, `error`. Console output mirrors the log; `--quiet` suppresses everything but errors on the console while the JSONL file still receives all records. Pipeline runs also reference their log path in the report's `artifacts` section.

## Lossless EchelonFX PNG optimization

The specialized optimizer is a standalone maintenance script; it is not run implicitly by validation or backup. From the repository root:

```sh
node --experimental-strip-types qa/plugins/tools/reshade-shader-harness/scripts/optimize-png-assets.ts          # dry-run
node --experimental-strip-types qa/plugins/tools/reshade-shader-harness/scripts/optimize-png-assets.ts --apply  # replace only smaller, verified outputs
node --experimental-strip-types qa/plugins/tools/reshade-shader-harness/scripts/optimize-png-assets.ts --check  # verify manifest and current assets
```

It supports non-interlaced 8-bit PNG color types 0, 2, 3, 4 and 6. It preserves non-IDAT chunks and verifies decoded samples (including alpha) before replacement. Catalog-generated LUT panels are an exception: the native `efx_catalog` → `efx_texresize --optimize-file` path optimizes and hashes them before writing the catalog header. The v2 manifest records the per-file optimizer and pixel/metadata fingerprints; `--apply` never rewrites native catalog panels.

The Harness catalog gate preserves supported source color-space chunks around lens-dirt resizing, applies the Harness zlib optimizer to resized dirt PNGs, refreshes manifest data, and reruns catalog generation so the SHA-256 provenance matches the final files. Native LUT panel optimization is independent of Node and runs in the C companion tool. Both native tools expose `--version`; Harness rebuilds a stale/missing platform pair rather than silently selecting an older packaged executable. The checked-in Windows PE files are still older than source v15/v2; rebuild and self-test both using `qa/plugins/tools/reshade-shader-harness/tools/native/efx_catalog/build.cmd` on Windows before relying on them.
