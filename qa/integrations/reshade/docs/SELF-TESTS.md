# Self-Tests

`harness selftest [filter]` validates **the harness itself** — the analyzers, codecs, math, diff engine, dependency resolution, promotion diffing, the full pipeline and the CLI contract. It is the reason results from the harness can be trusted: every rule is proven to fire exactly where planted and only there, and the full pipeline is proven to pass a known-good fixture and fail a known-bad fixture with exactly the documented findings.

The live suite and assertion totals are printed by `harness selftest`; this document records coverage, not a pinned count.

The optional positional argument is a substring filter: `harness selftest color` runs only suites whose name contains `color` (matching is `name.includes(filter)`).

## Suite coverage

| Suite | Contract exercised |
|---|---|
| `color` | sRGB/HLG transfer anchors, round trips and negative-input behavior. |
| `image` | Pixel-exact PNG/BMP/TGA round trips, PNG lossless-recompression parity, source gamma/sRGB chunk restoration, RLE TGA decoding and dimension probes. |
| `pngAssets` | Manifest-tracked EchelonFX PNGs match file/sample/metadata hashes, dimensions, color type and alpha; dynamically cataloged untracked PNGs are structurally checked. |
| `diff` | Scene-linear sRGB/scRGB/HLG comparisons, tolerance failures and heat-map output. |
| `fxlang` | FX declarations, annotations, passes, comments, functions and `#line` source mapping. |
| `textureDimensions` | Safe dimension-expression evaluation, fallback cases and 3D texture depth. |
| `deps` | Successful and missing include/texture resolution on the fixture groups. |
| `headerCoverage` | Root/header-only group discovery, exclusions and orphan-header accounting. |
| `numerics` | Literal-domain hazards fire exactly where planted; safe expressions remain unflagged and locations map through `#line`. |
| `portability` | Shader-model, storage, compute and invalid-discard capability rules. |
| `compileArgs` | Renderer IDs and compiler arguments for every target. |
| `promote` | Unified-diff construction, overlapping-context hunk merging and `git apply --check`. |
| `configFxcKey` | Configured compiler path resolution. |
| `promoteApplyBinding` | `promote --apply` is bound to the latest reviewed package; forced overrides are recorded as waivers. |
| `integration-minimal` | The valid fixture completes the real pipeline and passes. |
| `integration-broken` | The intentionally broken fixture fails with its manifest-declared compile, static and gate findings. |
| `integration-stress-colorspaces` | The valid fixture survives sRGB, scRGB and HLG stress variants. |
| `cli` | Unknown commands, groups and sub-arguments return usage exit code 2. |
| `resources` | Cgroup-aware compile-memory budget, hard concurrency cap, persisted p90 history, Windows native peak-RSS report parsing, canonical EchelonFX tool resolution and shared-index nested/range query parity. |
| `phaseProfiler` | Synchronous/asynchronous phase timing aggregation and median/p90/max summaries. |
| `zip` | ZIP CRC/date handling, UTF-8 paths, STORE/DEFLATE, streaming sources, forced ZIP64 round trips, CRC/size validation, unsafe paths, corruption and truncation detection. |
| `versionMarker` | `version-N` lifecycle, single-marker invariant, monotonic sync and backup freshness guard. |
| `backup` | Archive naming, content round trips, exclusions, retention, restore, reverting-sandbox detection and `.gitignore` drift. |
| `generatedPermutations` | Quality tiers crossed independently with every `_Implementation`/`_RTImplementation` value; local Quality uses `Global` when present; per-target aggregation preserves required/informational gate roles and rejects inconsistent plans. |
| `crossEffect` | `--dump-textures` parsing and runtime-style texture merge conflicts, pooled resources and namespace isolation. |
| `newRules` | Forced-unroll sampling hazards and reads from mip chains that are never generated. |
| `fxcCompat` | FXC `pow` domain/X3571 analysis, helper return envelopes, nested unroll cost and gradient-forced sampling; the production DoF ring-loop regression guard. |
| `compilerDiag` | Real compiler exit codes, non-fatal warnings, feedback-loop errors, column-range X3511 diagnostic parsing and texture-dump fidelity. |
| `versionGuard` | Intentional minimum-ReShade-version guards are distinguished from unexpected compile failures. |
| `warningAllowlist` | Warnings match only their configured rule/context; drift and unknown warnings remain visible. |
| `computeRules` | Compute-reachable barriers, atomics and groupshared footprints; dead, pixel, comment and string cases stay silent. |
| `metricsStats` | Median/MAD, failed-run filtering, threshold behavior, texture allocation and regression-baseline persistence. |
| `loggerJsonPurity` | `--json` stdout contains only machine-readable JSON. |
| `reportRelativeArtifacts` | Persisted report artifact paths are Harness-root-relative. |
| `sandboxRetention` | Expired runs are pruned without removing active runs. |
| `pipelineTargetValidation` | Unknown targets fail before sandbox or report side effects. |
| `goldenPaths` | Golden paths use stable POSIX separators on every platform. |

A filtered run accepts a suite-name substring: `harness selftest color` runs
only names containing `color`. The live suite and assertion totals are
printed by the command.

## Fixture design

The fixtures live in `fixtures/` and are (re)generated deterministically before the suites run (`genfixtures.ts`, fixed LCG seed — identical content on every machine and rerun):

- **`fixtures/shader-groups/MinimalValid/`** — a deliberately small but complete, well-formed group (`Minimal.fx` + `shared/Helper.fxh`): uniforms with UI annotations, a source-image texture (`lut.png`), samplers, vertex+pixel entry points, a two-pass technique with a render target, guarded math. It **must pass every gate**. Its `Pass1` deliberately samples the same expression twice so `PERF-REDUNDANT-SAMPLE` fires — asserted by the fxlang/perf coverage.
- **`fixtures/shader-groups/BrokenKitchen/`** — a group that is **supposed to be broken; do not fix it**. `Broken.fx` contains compile-breaking defects (missing include, invalid texture format, sampler without `Texture`, unknown pass state); `Hazards.fx` compiles cleanly on every target but contains defects only static analysis detects. `manifest.json` documents exactly which findings are expected (`expectedCompileErrors`, `expectedStaticRules`, `expectedGatesFailed`), and the self-test asserts each one fires.
- **`fixtures/textures/`** — deterministic synthetic images (`pattern.tga`, `noise.png`, `lut.png`, `photo.bmp`, `tiny1x1.png`).
- **`fixtures/reference-images/`** — `ref.png`, `ref_identical.png`, `ref_perturbed.png` for the diff suite.

This pair is what makes the harness trustworthy: a continuous proof that known-good code passes and known-bad code fails, with the specific findings it must produce. The self-tests are wired into CI (see [CI.md](CI.md)) so the proof runs on every change.
