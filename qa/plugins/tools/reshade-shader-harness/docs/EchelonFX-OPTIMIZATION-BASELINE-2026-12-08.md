# EchelonFX Optimization Baseline — 2026-12-08

## Scope and provenance

- Repository: `NuminaOneiron/EchelonFX`
- Working branch: `work/echelonfx`
- Inspected starting commit: `faa63c55e292a5039205290f0dd694d6348d7e55`
- Baseline type: source/tree/golden inspection plus review of the latest committed Harness documentation and reports.
- This document is an **inspection snapshot**, not a completed cold-cache runtime baseline. Missing measurements are marked unavailable; no timing or validation results have been inferred.

The latest `main` commit is titled `Updated visual effects` and dated 2026-12-08 14:08 UTC. Its changes include all EchelonFX effect sources, shared headers, the validator, the goldens and the compiler-baseline file. The stored compiler-baseline timestamp is 08:08 UTC, so its timing predates that commit and is not a current-source timing baseline.

## Source and symbol inventory

| Metric | Inspected value | Interpretation |
|---|---:|---|
| `.fx` files | 22 | One Framework effect plus 21 user-facing effects |
| Techniques | 22 | Golden symbol snapshot |
| Passes | **116** | Golden snapshot and source pass declarations; supplied anchor of 115 is stale |
| Uniform symbols | 1,494 | Golden snapshot; includes hidden/source-driven uniforms |
| Non-hidden uniform declarations | 1,417 | Source-derived count after excluding 77 declarations marked `hidden = true`; not yet a Harness-generated UI-control count |
| UI-exposed uniform anchor | 1,392 | Not confirmed; differs from the source-derived non-hidden count by 25 |
| Texture symbols | 100 | Golden snapshot |
| Samplers | 20 | 18 sampler blocks in the effect sources plus the 2 ReShade built-ins |
| Total `.fx` source bytes | 2,418,023 | Git tree byte sizes, before include expansion |

The 1,392 exposed-uniform anchor cannot be reconciled from the committed golden alone. It must be recomputed with the Harness parser's exact UI-exposure rules before controls are consolidated.

## Per-file source size and pass count

Byte sizes are Git tree sizes. Pass counts are source declaration counts, reconciled to the 115-pass golden total.

| Effect file | Source bytes | Passes |
|---|---:|---:|
| Cinematic/EchelonFX_AdaptiveLens.fx | 345,017 | 38 |
| Cinematic/EchelonFX_DepthOfField.fx | 145,707 | 6 |

| Cinematic/EchelonFX_VolumetricDust.fx | 131,431 | 1 |
| Cinematic/EchelonFX_VolumetricFog.fx | 111,149 | 1 |
| Color/EchelonFX_Bloom.fx | 78,205 | 7 |
| Color/EchelonFX_ColorTone.fx | 110,430 | 1 |
| Color/EchelonFX_Diffusion.fx | 64,218 | 2 |
| Color/EchelonFX_HDR.fx | 104,894 | 11 |
| Core/EchelonFX_Framework.fx | 113,137 | 14 |
| Detail/EchelonFX_Clarity.fx | 50,180 | 1 |
| Detail/EchelonFX_LocalContrast.fx | 67,351 | 2 |
| Detail/EchelonFX_Relief.fx | 73,547 | 1 |
| Detail/EchelonFX_Sharpening.fx | 85,458 | 1 |
| Lighting/EchelonFX_AmbientOcclusion.fx | 198,132 | 9 |
| Lighting/EchelonFX_GlobalIllumination.fx | 148,979 | 4 |
| Lighting/EchelonFX_Reflections.fx | 224,680 | 4 |
| Lighting/EchelonFX_VirtualLights.fx | 190,577 | 3 |
| Reconstruction/EchelonFX_AtrousDenoiser.fx | 39,102 | 3 |
| Reconstruction/EchelonFX_SpatialAA.fx | 38,750 | 1 |
| Reconstruction/EchelonFX_SpatialDenoiser.fx | 34,533 | 1 |
| Reconstruction/EchelonFX_TemporalStabilization.fx | 62,546 | 4 |
| **Total** | **2,435,629** | **116** |

## Ranked pass-count offenders

| Rank | Effect | Passes |
|---:|---|---:|
| 1 | AdaptiveLens | 38 |
| 2 | Framework | 14 |
| 3 | HDR | 11 |
| 4 | AmbientOcclusion | 9 |
| 5 | Bloom | 7 |
| 6 | DepthOfField | 6 |
| 7 (tie) | GlobalIllumination | 4 |
| 7 (tie) | Reflections | 4 |
| 7 (tie) | TemporalStabilization | 4 |
| 10 (tie) | VirtualLights | 3 |
| 10 (tie) | AtrousDenoiser | 3 |

## Compile-cost candidates by source size — not compile-time rankings

No current per-effect compile-duration data is committed. The following is only a source-volume shortlist for prioritizing the first measured compile run; it must not be interpreted as measured compilation cost.

| Rank | Effect | `.fx` source bytes |
|---:|---|---:|
| 1 | AdaptiveLens | 345,017 |
| 2 | Reflections | 224,680 |
| 3 | AmbientOcclusion | 198,132 |
| 4 | VirtualLights | 190,577 |
| 5 | GlobalIllumination | 148,979 |
| 6 | DepthOfField | 145,707 |
| 7 | VolumetricDust | 131,431 |
| 8 | Framework | 113,137 |
| 9 | VolumetricFog | 111,149 |
| 10 | ColorTone | 110,430 |

## Transitive include graph

Every one of the 22 `.fx` files directly includes both `EchelonFX_Common.fxh` and `EchelonFX_Kernel.fxh`.

- `EchelonFX_Common.fxh` → `ReShade.fxh`, `ReShadeUI.fxh`, `EchelonFX_Platform.fxh`.
- `EchelonFX_Kernel.fxh` → `ReShade.fxh`, `ReShadeUI.fxh`, `EchelonFX_Common.fxh`.
- `EchelonFX_Motion.fxh` → `ReShade.fxh`, `ReShadeUI.fxh`, `EchelonFX_Common.fxh`.
- `EchelonFX_Platform.fxh` → `ReShade.fxh`.
- `EchelonFX_RayTracing.fxh` → `ReShade.fxh`, `EchelonFX_Common.fxh`, `EchelonFX_Motion.fxh`.
- `EchelonFX_DirtCatalog.fxh` and `EchelonFX_LUTCatalog.fxh` have no further includes.

Direct optional dependencies observed:

- `EchelonFX_Motion.fxh`: Framework, HDR, VolumetricDust, VolumetricFog, VirtualLights and TemporalStabilization.
- `EchelonFX_RayTracing.fxh`: AdaptiveLens, VolumetricDust, VolumetricFog, AmbientOcclusion, GlobalIllumination, Reflections, VirtualLights and TemporalStabilization. RayTracing itself imports Motion.
- Dirt catalog: AdaptiveLens.
- LUT catalog: ColorTone.

| Shared header | Bytes |
|---|---:|
| EchelonFX_Common.fxh | 161,828 |
| EchelonFX_RayTracing.fxh | 140,512 |
| EchelonFX_Kernel.fxh | 65,755 |
| EchelonFX_Motion.fxh | 20,763 |
| EchelonFX_Platform.fxh | 7,433 |
| EchelonFX_DirtCatalog.fxh | 8,833 |
| EchelonFX_LUTCatalog.fxh | 21,352 |
| ReShade.fxh | 3,607 |
| ReShadeUI.fxh | 5,552 |

The common per-effect include closure (Common + Kernel + Platform + ReShade + ReShadeUI) is 244,175 raw bytes before preprocessing. A Motion dependency adds 20,763 bytes; the RayTracing closure (including Motion) is 405,450 bytes. AdaptiveLens adds the 8,833-byte Dirt catalog; ColorTone adds the 21,352-byte LUT catalog.

These are unique raw source-byte sums for each effect's transitive include closure, **not preprocessed output sizes**. Exact per-effect preprocessed sizes require running the pinned ReShade preprocessor with the configured runtime scenario and recording the resulting `-P` output.

A conservative cleanup candidate is the direct Common include where Kernel already imports Common, and the direct Motion include where RayTracing already imports Motion. Include guards mean these redundant edges should not expand the header body twice today; expected savings are therefore limited to include-resolution/preprocessor work, not the full header sizes. No include has been removed in this baseline-only change.

## Timing and memory baseline

The committed `qa/plugins/tools/reshade-shader-harness/reports/baselines/EchelonFX.json` records:

| Metric | Stored value |
|---|---:|
| Baseline timestamp | 2026-12-08 08:08:13 UTC |
| CPU fingerprint | AMD Ryzen 7 5700G with Radeon Graphics |
| Total compile time | 4,569 ms |
| Median compile time | 172 ms |
| Median absolute deviation | 31 ms |
| Total passes | 116 |
| Total techniques | 22 |
| Declared texture footprint metric | 394,414,620 bytes |
| Static estimated ALU weight | 12,209 |

This is a historical aggregate compiler baseline, not a verified cold-cache ReShade load measurement. It has no per-effect compile durations and no cold-cache marker. It predates the 14:08 UTC source update in the current starting commit.

Peak compiler memory is unavailable in the committed report. The Harness roadmap says compiler peak-RSS telemetry is local in `qa/plugins/tools/reshade-shader-harness/reports/metrics/compiler-memory.json` and is excluded from backups. No file with that telemetry was present in the tracked report tree.

The 394,414,620-byte texture footprint and ALU weight are static Harness metrics, not measured VRAM usage or GPU execution time.

## Harness evidence and status

| Area | Available evidence | Current status |
|---|---|---|
| Compile matrix | Roadmap documents 189/189 normal compiles with zero warnings on 2026-12-07 | Historical; not rerun against the 2026-12-08 source update |
| Selector permutations | Roadmap documents 682/682 on 2026-12-07 | Historical; not rerun against current source |
| Validator | Validator script is present; supplied anchor is 2,798 checks | Check count not executed/confirmed in this environment |
| Quality gates | 14 gate definitions in `qa/plugins/tools/reshade-shader-harness/config/quality-gates.json` | Gate definitions confirmed; no current run status report |
| Stress | Harness stress command and 31-scenario configuration exist | No current execution result available |
| GPU smoke | `runtime-gpu.ts`, `gpu-doctor.ts`, and vendored Vulkan/lavapipe assets exist | No current smoke result available |
| Goldens | Schema v2 golden is committed with 22 techniques, 1,494 uniforms, 100 textures and 116 passes | Snapshot is present; candidate comparison not run |
| Resource audit | `echelonfx_resource_audit.py` and `resource-policy.json` are present | No current command output available; estimator is not a GPU profiler |
| GitHub Actions | Repository Actions API returned zero workflow runs | No remote run artifacts to inspect |

The Harness optimization roadmap also records 880.318 ms of instrumented analysis phases for an EchelonFX run on 2026-12-07. That is an analyzer-phase diagnostic, not ReShade compilation time.

## Baseline gate before shader changes

The requested baseline is not complete until a controlled host run records:

1. Cold-cache ReShade effect load time and cold compiler duration, repeated enough to report a stable distribution.
2. Per-effect compiler duration for the same current source, plus child-process peak RSS/commit.
3. Per-effect preprocessed byte count from the pinned preprocessor under a fixed scenario.
4. Current full compile matrix, selector permutations, validator check count, stress suite, GPU smoke, golden comparison and resource audit.
5. A pixel-hash capture set for default and neutral configurations, plus representative old presets.

No shader or Harness implementation has been altered in this baseline-only commit. Pass fusion, include pruning, setting promotion and uniform consolidation are deferred until the missing baseline data and runtime verification are available. This avoids making unmeasured changes or claiming visual equivalence without output evidence.


## Source-level architecture changes after the baseline capture

Subsequent work on `work/echelonfx` applies a conservative include-graph refactor. Existing shader functions were moved intact into **10 guarded optional headers**; effects import a module only when they call its implementation. The common contract remains the canonical dependency of every effect through `EchelonFX_Kernel.fxh`.

### Optional implementation modules and consumers

| Module | Effects importing it |
|---|---|
| `EchelonFX_Upsampling.fxh` | Depth of Field |
| `EchelonFX_FilmGrain.fxh` | Framework |
| `EchelonFX_Neighborhood.fxh` | Atrous Denoiser, Spatial Denoiser, Temporal Stabilization |
| `EchelonFX_ExposureMetering.fxh` | HDR |
| `EchelonFX_VolumetricCore.fxh` | Adaptive Lens, Depth of Field, Volumetric Dust, Volumetric Fog, Virtual Lights |
| `EchelonFX_ChromaticAberration.fxh` | Adaptive Lens, Depth of Field, Framework, Reflections, Virtual Lights |
| `EchelonFX_HighlightCore.fxh` | Adaptive Lens, Virtual Lights |
| `EchelonFX_GatherKernels.fxh` | Bloom, Diffusion, Clarity |
| `EchelonFX_BrightPass.fxh` | Bloom |
| `EchelonFX_DetailAnalysis.fxh` | Local Contrast, Sharpening |

The original implementations remain present once each. All 10 extracted function groups were compared against their source ranges in the original `main` Common header and matched exactly. New headers use `#pragma once`; modules with Common-helper dependencies declare that dependency explicitly.

### Source-size comparison

| Metric | Original `main` | Refactored branch |
|---|---:|---:|
| `.fx` files | 22 | 22 |
| `.fx` total bytes | 2,435,629 | 2,435,926 |
| `.fxh` files under EchelonFX | 7 | 17 |
| `.fxh` total bytes under EchelonFX | 426,476 | 430,513 |
| `EchelonFX_Common.fxh` bytes | 161,828 | 44,418 |
| Optional algorithm headers | 0 | 10, total 121,447 bytes |
| Techniques | 22 | 22 |
| Passes | 116 | 116 |
| Uniform declarations in `.fx` files | 1,492 | 1,492 |

The Common header is **117,410 bytes smaller (about 72.5%)**. The modest increase in total header package size comes from the 10 self-contained include wrappers; it is not an increase in algorithm duplication.

### Estimated aggregate include-text reduction

A source-volume estimate can be made from the Git tree byte sizes and the consumer roster above. It counts only the Common header and the 10 optional modules across the 22 effect translation units:

- Original: 161,828 bytes of Common source for each of 22 effect files.
- Refactored: 44,418 bytes of Common source for each effect, plus 359,595 bytes of optional-module source summed over the effects that import those modules.
- Estimated reduction across the 22 compile inputs: **2,223,425 raw source bytes** (about 2.12 MiB), or approximately 62.5% of the original Common-plus-optional-module input volume.

This is a **static raw-source estimate**, not a measured preprocessed-output size, compiler-time improvement, memory reduction or ReShade load-time improvement. It does not replace a real compiler sweep.

### Compatibility and preservation checks

Source inspection confirms:

- All 22 original `.fx` file paths remain present.
- All 22 techniques and 116 pass declarations remain.
- The 1,492 `.fx` uniform declarations remain; the 1,494-symbol golden count also includes shared-header symbols.
- No effect technique, pass, uniform, texture, sampler, selector value, UI category, override toggle, group order or preset-facing uniform was intentionally changed.
- Every effect imports `EchelonFX_Kernel.fxh` exactly once and no effect directly imports `EchelonFX_Common.fxh`.
- Optional-module imports match audited function-call consumers, including Framework's separately pinned Film Grain and Chromatic Aberration imports.
- The source-level validator checks optional-header existence, include guards, Common dependencies, core function ownership and the consumer roster.

These are source inspections and structural checks, **not an execution of the Python validator or the Harness compiler**.

### Deliberately not attempted

No pass or technique fusion, uniform promotion, UI-control merge/removal, quality-resolution rewrite or texture/resource change was made. Those changes have higher compatibility risk and require the runtime evidence specified in the task—especially preset-load tests, real compile measurements and output comparisons—to justify safely.

The following remain outstanding: current validator execution and its exact check count; compile matrix and selector permutations; stress and resource audit execution; GPU smoke; preprocessed byte measurements; cold-cache per-effect compile times; peak memory; visual/pixel-hash comparisons; and representative legacy-preset loading. No GPU validation or real compile-time result is claimed here.

The sentence in the original baseline section saying that no implementation had yet been altered described the state at the baseline-only commit. The source-level refactor described above was committed afterward on `work/echelonfx`; `main` remains unchanged.
