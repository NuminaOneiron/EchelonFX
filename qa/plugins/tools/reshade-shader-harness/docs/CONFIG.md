# Configuration Reference

All configuration lives in `qa/plugins/tools/reshade-shader-harness/config/`. Every file carries a `_doc` pointer back to this document. Values shown are the shipped defaults.

## `harness.config.json` — main configuration

```json
{
  "schemaVersion": 1,
  "paths": { ... },
  "discovery": { ... },
  "runtimeDefaults": { ... },
  "visual": { ... },
  "performance": { ... },
  "report": { ... },
  "coverage": { ... },
  "backup": { ... },
  "upstream": { ... },
  "autoUpdate": { ... }
}
```

All paths resolve relative to the shader-harness root (`qa/plugins/tools/reshade-shader-harness/`). Loading a config file from a
different location relocates the whole configuration root: satellite configs
(`targets.json`, `stress-scenarios.json`, `perf-thresholds.json`,
`warnings-allowlist.json`) load from the config file's own parent directory
tree, not from the default `qa/plugins/tools/reshade-shader-harness/config/`.

### `paths` (all relative to the shader-harness root (`qa/plugins/tools/reshade-shader-harness/`))

| Field | Default | Meaning |
|---|---|---|
| `shadersRoot` | `../../../Shaders` | Production shader tree; groups are discovered here |
| `texturesRoot` | `../../../Textures` | Production texture tree |
| `sandbox` | `sandbox` | Sandbox root (`working/`, `output/`, `input/` beneath) |
| `reports` | `reports` | Reports root (`latest/`, `history/`, `baselines/` beneath) |
| `artifacts` | `artifacts` | Artifacts root (logs, compiler-output, captures, metrics, diffs) |
| `fixtures` | `fixtures` | Fixture root (self-tests) |
| `headerHarnessRoot` | `fixtures/header-harnesses` | Header-harness fixture effects (per group subdirectory; consumed by the coverage.headers gate) |
| `reshadeFxc` | `tools/bin/reshade-fxc` | Path to the native compiler binary |

### `discovery`

| Field | Default | Meaning |
|---|---|---|
| `shaderExtensions` | `[".fx"]` | Extensions counted as effect files |
| `includeExtensions` | `[".fxh", ".h"]` | Extensions counted as include files |
| `includeRootFilesAsGroup` | `true` | Whether loose files at the shader root form a group (the shipped config enables it; the `_root` group collects them) |

Texture sources are extension-agnostic: dependency resolution probes every sibling file name against the actual image headers, so no texture-extension list exists to maintain.

### `upstream`

| Field | Default | Meaning |
|---|---|---|
| `spirvHeadersRef` | `main` | Git ref fetched for the SPIR-V headers (`KhronosGroup/SPIRV-Headers`, unified1 include tree) when the vendored compiler updates. `main` tracks a floating branch — a breaking upstream header change would flow into the next compiler build; pin a release tag for reproducible headers. Recorded in `tools/native/reshade-fxc/vendor/upstream.json`; `harness update-deps` warns while a floating ref is in effect |

### `runtimeDefaults` — the default compile scenario

Values injected via the native tool's runtime-emulation flags for every compile unless a stress scenario overrides them:

| Field | Default | Meaning |
|---|---|---|
| `reshadeVersion` | `60800` | `__RESHADE__` (ReShade 6.8.0; kept in sync with the vendored compiler by `harness update-deps`) |
| `renderer` | `45056` (0xb000) | `__RENDERER__` (D3D11) |
| `vendor` / `device` / `application` | `0` | `__VENDOR__` / `__DEVICE__` / `__APPLICATION__` |
| `colorSpace` | `1` | `BUFFER_COLOR_SPACE` (sRGB) |
| `colorFormat` | `2` | `BUFFER_COLOR_FORMAT` (`r32g32b32a32_float`) |
| `colorBitDepth` | `8` | `BUFFER_COLOR_BIT_DEPTH` |
| `bufferWidth` / `bufferHeight` | `800` / `600` | `BUFFER_WIDTH` / `BUFFER_HEIGHT` |
| `performanceMode` | `0` | `__RESHADE_PERFORMANCE_MODE__` |
| `permutation` | `0` | `__RESHADE_PERMUTATION__` |

(`defines` may be added programmatically — the CLI's `--define`/`-D` populates it — but cannot override the built-in runtime macros, matching real runtime behavior.)

### `visual` — visual regression tolerances

| Field | Default | Meaning |
|---|---|---|
| `defaultColorSpace` | `"srgb"` | Comparison pipeline when `--color-space` is not given |
| `pixelTolerance` | `0.004` | Per-channel scene-linear delta considered "same" |
| `maxDeltaTolerance` | `0.02` | Maximum tolerated per-channel delta anywhere in the image |
| `psnrFloor` | `42.0` | Minimum tolerated PSNR (dB) in scene-linear light |
| `percentOverToleranceLimit` | `0.001` | Maximum fraction (0.1%) of channels over the pixel tolerance |
| `perceptualDerivativeMeanLimit` | `0.02` | Optional clean-room perceptual-derivative mean threshold; absence disables this metric gate |
| `perceptualDerivativeP99Limit` | `0.06` | Optional perceptual-derivative P99 threshold; absence disables this metric gate |

### `performance` — cost-model parameters

| Field | Default | Meaning |
|---|---|---|
| `assumedBufferWidth` / `assumedBufferHeight` | `1920` / `1080` | Assumed back-buffer size for textures without explicit dimensions |
| `bytesPerPixelByFormat` | RGBA8=4, RGBA16=8, RGBA16F=8, RGBA32F=16, RG16F=4, RG32F=8, R16F=4, R32F=4, R8=1, RG8=2, RGB10A2=4 | Bytes per pixel per texture format for footprint estimation (unknown formats default to 4). The value must match the resource audit's `formatsBytesPerPixel` table (`Shaders/EchelonFX/resource-policy.json`) — the two accounting surfaces were cross-checked in cycle 6 after RG16F was found over-counted as 8 |

### `report`

| Field | Default | Meaning |
|---|---|---|
| `historyKeepRuns` | `30` | Newest runs kept in `reports/history/` (pruning is best-effort) |

### `sandbox` — run-directory retention

| Field | Default | Meaning |
|---|---|---|
| `keepRuns` | `10` | After each pipeline run, all but the newest `keepRuns` run directories per kind (`sandbox/working/`, `sandbox/output/`) are pruned. The live run is never pruned even when an explicit `--run-id` reuses an older directory; `0` or a negative value disables pruning (unbounded history). `harness clean` remains the manual full sweep. Regression oracle: `sandboxRetention` in the harness self-test. |

Sandbox working areas (`sandbox/working/`, `sandbox/output/`) are keyed by run id and reused across runs; the pipeline self-prunes to the newest `keepRuns` directories and `harness clean` sweeps everything on demand (see USAGE.md).

### `coverage` — header-harness exclusions

| Field | Default | Meaning |
|---|---|---|
| `headerExclusions` | `[]` | Documented exclusions from the `coverage.headers` gate: files with a shader include extension that are not ReShade FX code (e.g. add-on data files). Each entry carries `group`, `file` and `reason`. |

### `backup` — version markers and backup archives

Documented in full in [VERSIONING-AND-BACKUPS.md](VERSIONING-AND-BACKUPS.md).

| Field | Default | Meaning |
|---|---|---|
| `revertingSandbox` | `"auto"` | Where archives live: `auto` detects a managed reverting sandbox (writable sibling `upload/` of the codebase root → `upload/Backups/`), `true` forces that location (errors loudly when absent), `false` forces the in-repo `Backups/` directory. Single location either way — no mirror or duplicate copies. |
| `keepMax` | `8` | Folder-wide retention cap (full and group-scoped archives in one pool); when a new archive exceeds it the oldest are removed first. Code-level fallback default if the key is absent: 10 |
| `dir` | — | Explicit backup directory (absolute, or relative to the codebase root); overrides `revertingSandbox` |

## `targets.json` — compile matrix

### `targets` (9 entries)

Each entry: `label`, `backend` (`hlsl` | `glsl` | `spirv` | `dxbc` | `dxil`), `shaderModel` (or null), `renderer` (hex string), optional `vulkanSemantics` (bool), `api`, `required` (bool), `rationale` (string). The full matrix with all values is documented in [API-COMPATIBILITY.md](API-COMPATIBILITY.md). Summary:

| Target | Backend | SM | Renderer | Required |
|---|---|---|---|---|
| `d3d9-sm30` | hlsl | 30 | `0x9000` | no |
| `d3d10-sm40` | hlsl | 40 | `0xa000` | no |
| `d3d11-sm41` | hlsl | 41 | `0xb100` | no |
| `d3d11-sm50` | hlsl | 50 | `0xb000` | **yes** |
| `d3d12-sm60` | hlsl | 60 | `0xc000` | no |
| `d3d12-sm66` | hlsl | 66 | `0xc000` | **yes** |
| `opengl-glsl` | glsl | — | `0x14600` | **yes** |
| `vulkan-glsl` | glsl (vulkan semantics) | — | `0x423000` | no |
| `vulkan-spirv` | spirv | — | `0x423000` | **yes** |

### `colorSpaceScenarios` (3 entries)

Each entry: `label`, `colorSpace`, `colorFormat`, `colorBitDepth` — see [COLOR-PIPELINES.md](COLOR-PIPELINES.md):

| Name | (colorSpace, colorFormat, bitDepth) |
|---|---|
| `srgb` | (1, 28, 8) |
| `scrgb` | (2, 10, 16) |
| `hdr10-hlg` | (4, 10, 16) |

## `stress-scenarios.json` — stress permutations

Each scenario: `label`, `kind` (`defines` | `colorspace` | `buffer` | `version` | `flags` | `repeat`), plus kind-specific data. `defaultScenarioSet` lists the scenarios run by `harness stress` (all 7 by default; restrict with `--scenario`).

| Scenario | Kind | Values | Count |
|---|---|---|---|
| `depth-input-permutations` | defines | 5 sets of `RESHADE_DEPTH_INPUT_IS_REVERSED` / `IS_UPSIDE_DOWN` / `IS_LOGARITHMIC` | 5 |
| `color-space-permutations` | colorspace | `srgb`, `scrgb`, `hdr10-hlg` | 3 |
| `resolution-extremes` | buffer | 1x1, 4x4, 640x480, 1280x720, 1366x768, 1920x1080, 2560x1440, 3840x2160, 7681x4321 | 9 |
| `reshade-version-range` | version | 40800, 50000, 60100, 60500, 60800 | 5 |
| `performance-mode` | flags | performanceMode 0/1 | 2 |
| `permutation-flag` | flags | permutation 0/1 | 2 |
| `repeat-stability` | repeat | 5 identical repeat compiles | 5 |

Total: 31 permutations. Define keys that collide with runtime built-ins are passed via the corresponding scenario flags (the file's `description` notes this).

## `perf-thresholds.json` — regression thresholds

### `staticMetrics` (higher-is-worse; only regressions fail, improvements pass)

| Metric | Threshold |
|---|---|
| `totalSamplesPerPixel` | `maxRegressionPercent: 10` |
| `totalPasses` | `maxAbsoluteDelta: 0` |
| `totalTechniques` | `maxAbsoluteDelta: 0` |
| `estimatedAluWeight` | `maxRegressionPercent: 15` |
| `totalTextureFootprintBytes` | `maxRegressionPercent: 10` |
| `redundantSampleExpressions` | `maxRegressionPercent: 0` |

`maxAbsoluteDelta` fails when the value changes by more than the absolute amount (for integer counts where percent is meaningless).

### `externalTiming` (frame-time ingest and comparison)

| Field | Value | Meaning |
|---|---|---|
| `framerateRegressionPercent` | `5.0` | Maximum mean-frame-time regression before the external timing comparison fails |
| `minSamplesForDecision` | `60` | Minimum measured samples required after warm-up is discarded |
| `warmupSamples` | `10` | Initial valid samples discarded before calculating mean, P99 and FPS |

The benchmark discards the first `warmupSamples` valid readings, then requires at least `minSamplesForDecision` measured samples. It records measured-sample count, mean, P99 and FPS, together with a frame-time capture-policy version and the configured sample counts. A short capture is reported as ignored rather than used for a decision. Legacy baselines or captures recorded with different sample policies are marked non-comparable; their means are not used for a regression decision, and the next accepted capture establishes the matching baseline.

### `compileTime`

| Field | Value | Meaning |
|---|---|---|
| `maxRegressionPercent` | `50` | Wall-clock compile time of the full target matrix per effect file |
| `absoluteFloorMs` | `800` | The relative regression only fails when the absolute delta also reaches this floor, so machine-load jitter on fast compiles is not reported as a shader regression (raised from 500 after a measured same-machine sweep jitter of +30% median on a shared cloud CPU) |

### `compileTimeMedian`

| Field | Value | Meaning |
|---|---|---|
| `maxRegressionPercent` | `30` | Median compile duration across the target matrix (successful compiles only). Robust single-number cost gate: unlike `compileTimeMsTotal` it does not scale with effect count and is far less sensitive to parallel-load jitter. Fails only when the regression exceeds both `maxRegressionPercent` AND `absoluteFloorMs`. |
| `absoluteFloorMs` | `400` | Same jitter-tolerance floor semantics as `compileTime`: the relative regression must also reach this absolute delta to fail (raised from 100 after measured same-machine sweep jitter of +30% median / +130 ms on a shared cloud CPU) |

Baselines carry an `environment.cpu` fingerprint (recorded on every baseline write). When a baseline was recorded on a different CPU than the current machine, compile-time wall-clock regressions are downgraded to `info` (reported, non-gating): wall-clock comparisons across machines say nothing about the shaders. Static cost metrics are hardware-independent and always gate.

## Static analysis rules (new)

Two rules were added from defects observed in a real ReShade runtime log:

- **`PORT-UNROLL-SAMPLE-LOOP`** (warning): a forced `[unroll]` on a loop with a statically resolvable trip count >= 16 (literal, `[unroll(N)]`, or a named `static const`) that samples textures or contains a `break`. d3dcompiler only attempts a full unroll when it can resolve the trip count; the observed failure (SimpleSSR.fx, The Callisto Protocol, D3D12) was a 32-iteration march with a break that the driver flattened and rejected as X3511 "unable to unroll loop ... (313 iterations)". Small literal tap loops (2/4/8 taps — SMAA, qUINT, CShade idioms) and dynamic-bound loops (drivers fall back to real loops) are not flagged.
- **`SEM-DEAD-MIP-READ`** (warning): a literal mip level > 0 sampled from a texture whose mip chain can never contain data — no `source` image, no storage access, and no pass renders to it with `GenerateMipmaps = true`. The runtime clears mip 0 and generates the chain once at creation (all zeros) and only regenerates it after `GenerateMipmaps` passes, so such reads are provably constant zero: dead logic and wasted bandwidth (the RadiantGI "Large Radius Blurred Luma Mask" shipped dead for years this way). Findings are reported per texture+level and are deliberate review candidates — activating the chain (`GenerateMipmaps`) is a visual change, so each site needs an individual decision.

### FXC parity layer (`analyze/fxccompat.ts`)

The vendored ReShade FX compiler validates FX semantics, but end-user pipelines additionally run the D3D HLSL compiler (d3dcompiler_47 / FXC), whose failure classes the FX compiler cannot see. Four rules mirror those diagnostics; all are grounded in the two wild failures that motivated them — EchelonFX_VolumetricFog.fx (X3571 + X3511 on D3D11, Alien Isolation) and GShade-Shaders/MotionFocus.fx ("out of memory during compilation", a 96 x 54 statically-resolvable `tex2Dlod` cascade):

- **`FXC-POW-NEGATIVE-DOMAIN`** (error, numerics): `pow(f, e)` whose base is *provably* negative-capable under a conservative interval tracker (saturate/abs/max/min/clamp/lerp/smoothstep/step/frac envelopes, uniform `ui_min`/`ui_max` annotations, sampler storage-format ranges for UNORM targets, square-form `x * x`, call-site-memoized pure-function return envelopes), with an exponent that is not a small non-negative integer literal (integer literal exponents expand to multiplies — no `log2` path, no FXC diagnostic — and are never flagged). This is the runtime X3571 class *and* a real NaN production at the proven values.
- **`FXC-POW-NEGATIVE-RISK`** (warning, numerics): the FXC X3571 shape where the base sign is merely *unprovable* (dynamic/non-integer exponent, unknown base). Non-gating advisory: thousands of legacy packs live with exactly these X3571s; the EchelonFX suite carries none.
- **`FXC-UNROLL-CASCADE-FAILURE`** (error, portability, targets: the HLSL matrix): a loop chain whose resolvable trip counts multiply with the innermost body's fetch/ALU weight beyond the expansion budgets (error at >= 1024 unrolled fetches or >= 40000 scalar ops). Covers explicit `[unroll]`, implicit-LOD (gradient) flattening, and FXC auto-unroll of attribute-less loops with resolvable trip counts (macro arithmetic like `2160/2` and `BUFFER_WIDTH/192f` resolves). Unresolvable bounds and any `[loop]` in the chain never fire. This is the "forced to unroll loop, but unrolling failed" / compile-OOM class.
- **`FXC-UNROLL-CASCADE-RISK`** (info, portability): the same cost model at the advisory budgets (>= 128 unrolled fetches / >= 8000 scalar ops) — the reviewed, still-plausible expansion range. Informational by design (same policy as `PERF-BRANCH-IN-LOOP`): review notes without gate impact.

## `quality-gates.json` — the 14 gates (descriptive catalog)

The enforced gate set and its status logic live in `tools/harness/src/gates.ts` (the single source of truth); this file is the documentation catalog they are described against and is intentionally not loaded at runtime. Each entry: `description` (shown in reports) and `required` (bool). The full table with semantics is in [QUALITY-GATES.md](QUALITY-GATES.md):

| Gate | Required |
|---|---|
| `compile.requiredTargets` | yes |
| `compile.informationalTargets` | no |
| `compile.noNewWarnings` | yes |
| `dependencies.resolved` | yes |
| `static.numerics` | yes |
| `static.portability` | yes |
| `static.semantics` | yes |
| `regression.goldens` | yes |
| `stress.scenarios` | yes |
| `performance.thresholds` | yes |
| `coverage.headers` | yes |
| `visual.tolerance` | no |
| `report.complete` | yes |

## `warnings-allowlist.json` — documented exceptions

### Entry format

```json
{
  "group": "CShade",
  "file": "CShade/shared/cMath.fxh",
  "rule": "NUMERIC-DIV-BY-LITERAL-ZERO",
  "contextHash": "a3eb34164184",
  "reason": "Intentional: CMath_GetNAN() is a documented NaN generator (0.0 / 0.0 is its entire purpose)."
}
```

| Field | Meaning |
|---|---|
| `group` | Group name the exception applies to |
| `file` | File path relative to the group's sandbox Shaders root |
| `rule` | Rule id. For compiler warnings: `COMPILE-WARNING:<code>` (e.g. `COMPILE-WARNING:X3022`) or `COMPILE-WARNING:*` for all codes |
| `contextHash` | First **12 hex characters of the sha256 of the offending source line**. Allowlist entries survive line-number shifts but not content changes |
| `reason` | Mandatory human justification |

### The shipped entries

- `CShade/shared/cMath.fxh` (`NUMERIC-DIV-BY-LITERAL-ZERO`, context-hashed): the intentional `0.0 / 0.0` inside `CMath_GetNAN()`, whose entire documented purpose is to generate a NaN. The two `NUMERIC-POW-NEGATIVE-BASE` findings in the same file (`pow(-1, Sign)`) are **not** allowlisted — they are reported as genuine latent hazards.
- Two `BX-Shade` entries (`SEM-INVALID-UNIFORM-SOURCE`, whole headers): FFXIV ReShade fork extension uniform sources that stock ReShade leaves at their initializer values.
- Fifteen `SEM-TEX-NAME-SHARED-SCRATCH` entries with `file: "*"`, consumed by `harness check-collisions`: documented intentional cross-effect texture sharing — the Barbatos gbuffer framework (11 effects), the ZenteonFX `zfw` framework (9 effects), the BFBFX Zen framework (AO/GI/ZenWork), Marty McFly's shared gbuffer across iMMERSE/METEOR, LumeniteFX's kernel, qUINT's `CommonTex`, PD80's shared noise images, SHADERDECK's shared lod buffers, AstrayFX's `TexFlareShared`, and the ecosystem-wide motion-vector conventions (`texMotionVectors`, `MotVectTexVort`, `MotionVectorsTex`) used by DH/MaxG3D/NiceGuy/ZN/Shades. All declarations resolve to identical descriptions, so the runtime merges them cleanly; the entries document that the coupling is by design.

`SEM-TEX-NAME-SHARED-SCRATCH` findings are informational only and never gate; the allowlist entries keep the run log clean while preserving the audit trail.

### Regenerating hashes

When an allowlisted line changes (or new findings need documenting), re-run `harness validate <group>`: unmatched findings are reported with their current `contextHash` values in the report JSON, which can be copied into the allowlist with a reason. Entries whose hash no longer matches simply stop applying — the finding resurfaces.

## autoUpdate

| Key | Default | Meaning |
|---|---|---|
| `autoUpdate.enabled` | `true` | Every harness run (prepare/validate/test/stress/benchmark/selftest/doctor) performs a throttled network check and auto-applies + rebuilds the vendored ReShade FX compiler when a newer upstream release exists. Set `false` to pin the compiler and rely on `harness update-deps`. |
| `autoUpdate.checkIntervalHours` | `24` | Minimum hours between network checks. Failures (offline/rate limits) degrade gracefully: the run proceeds against the pinned compiler. |

The vendored compiler pin state lives in `tools/native/reshade-fxc/vendor/upstream.json`; `harness doctor` reports it.

### Per-group stress coverage overrides

`config/stress-scenarios.json` supports optional `effectLimitByGroup`, a map from group name to positive integer effect cap. Example: `{"EchelonFX": 16}` ensures all sixteen EchelonFX production effects are exercised by each selected stress permutation. Invalid/non-positive values fall back to the default cap of eight.
