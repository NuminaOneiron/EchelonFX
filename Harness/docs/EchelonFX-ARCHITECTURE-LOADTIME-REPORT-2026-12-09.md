# EchelonFX Architecture and Load-Time Optimization Report

> **Revision scope and historical-data notice.** Sections 1–14.5 below are retained as an archival record of earlier 22-effect / 116-pass revisions and their measurements. They are not the current baseline for this workstream. The authoritative starting snapshot is the 21-effect baseline at `71263fdc8eaf21204fc9435c00b9abf9c833e4e9`; current measurements and validation for `work/echelonfx` are recorded in Sections 15–17. Do not use the earlier 22-effect counts as the current suite inventory.

**Scope:** `Shaders/EchelonFX` and its `Harness/` validation suite  
**Branch:** `work/echelonfx`  
**Current workstream baseline revision:** `71263fdc8eaf21204fc9435c00b9abf9c833e4e9`  
**Current measured revision:** `9d83a3b083ccef39eddfcb2dac8a00d124e2890b`  
**Baseline Harness run:** `EchelonFX_20261209-131903_7qud` (2026-12-09 13:19:03–13:20:22 UTC)  
**Measured Harness run:** `EchelonFX_20261209-163152_tr7l` (2026-12-09 16:31:52–16:32:44 UTC; CI run `48350013090`)

This report records actual source and Harness measurements. It separates structural compile-input reductions from compiler timing observations and does not claim unmeasured GPU or cold-start gains.

## 1. Executive result

The first safe optimization isolated the ray-tracing volumetric estimators from the base ray-tracing header. The moved source remains intact and is now parsed only by Volumetric Dust and Volumetric Fog. Ambient Occlusion, Global Illumination, Reflections, and Virtual Lights no longer preprocess those unused estimators.

- All 22 effect files, 22 techniques, and 116 passes remain.
- All technique names and preset-visible uniform names remain unchanged.
- The complete volumetric estimator implementation was moved without changing its function bodies.
- Preprocessed translation-unit output fell by **28,615 bytes** across the 22 effects (**1.05%**).
- Each of the four non-volumetric ray-tracing consumers dropped **7,155 preprocessed bytes**.
- Dust and Fog changed by only +2 and +3 preprocessed bytes, respectively, due to the new opt-in include boundary.
- 198/198 compiler matrix invocations, 697/697 selector/quality permutations, and 31/31 stress scenarios passed.
- The EchelonFX source validator reported 3,472 passed checks and zero failures; include-hygiene reported zero findings.

This is a structural improvement, not a cross-effect shader binary cache. ReShade compiles separate `.fx` translation units; a shared include does not mean that a function is compiled once for every effect.

## 2. Baseline and measured source inventory

| Metric | Baseline | Measured | Change |
|---|---:|---:|---:|
| `.fx` effect files | 22 | 22 | 0 |
| EchelonFX `.fxh` headers | 20 | 21 | +1 |
| Techniques | 22 | 22 | 0 |
| Passes | 116 | 116 | 0 |
| Golden uniform names | 1,494 | 1,494 | 0 |
| Parser-visible `.fx` uniform declarations | — | 1,492 | inventory scope |
| Non-hidden `.fx` uniform declarations | — | 1,417 | inventory scope |
| Golden texture names | 100 | 100 | 0 |
| Parser-visible sampler declarations in `.fx` files | — | 49 | inventory scope |
| Raw `.fx` bytes | 2,436,580 | 2,436,520 | −60 |
| Raw `.fxh` bytes | 431,642 | 432,441 | +799 |
| Combined EchelonFX `.fx` + `.fxh` bytes | 2,868,222 | 2,868,961 | +739 |
| Preprocessed output bytes, all 22 effects | 2,723,836 | 2,695,221 | **−28,615** |

The two uniform figures intentionally have different scopes. The golden contains 1,494 distinct uniform names across the preset contract. The generated architecture inventory records 1,492 declarations found directly in the 22 effect files; 1,417 are not marked hidden. The JSON inventory includes each direct effect declaration's type, default, UI group, label, min/max/step/unit annotations, hidden flag, and complete annotation map.

The golden texture-name count is 100. The architecture parser separately records 49 texture declarations and 49 sampler declarations in the `.fx` translation units; those parser counts are not a replacement for the golden's full texture-name contract.

## 3. Compile-input reduction and include-graph finding

### Ray-tracing volumetric extraction

| Source | Before | After |
|---|---:|---:|
| `EchelonFX_RayTracing.fxh` raw bytes | 106,094 | 80,863 |
| `EchelonFX_RayTracingVolumetric.fxh` raw bytes | — | 26,030 |
| Base ray-tracing header change | — | **−25,231 (−23.78%)** |

The 25,231-byte volumetric block was moved from the end of `EchelonFX_RayTracing.fxh` into the new `EchelonFX_RayTracingVolumetric.fxh`. The new module imports the base ray-tracing core and exposes the original functions and result structures. It retains `#pragma once`.

The optional module contains the original implementations of:

- `EFX_RT_VolumetricStrideWeight`
- `EFX_RT_VolumetricMarchRay`
- `EFX_RT_HGPhase`
- `EFX_RT_HGSampleDirection`
- `EFX_RT_VolumetricPathTraceRay`
- `EFX_RT_HybridVolumetricRay`
- The volumetric march/path-trace result structures and supporting definitions

Only these effects include the optional module:

| Effect | Optional volumetric module | Base RT core | Direct Motion include |
|---|---|---|---|
| Volumetric Dust | Yes | inherited through module | removed as redundant |
| Volumetric Fog | Yes | inherited through module | removed as redundant |
| Ambient Occlusion | No | Yes | inherited |
| Global Illumination | No | Yes | inherited |
| Reflections | No | Yes | inherited |
| Virtual Lights | No | Yes | inherited |

The preprocessed compiler output confirms the actual benefit:

| Effect | Before `.pp` bytes | After `.pp` bytes | Delta | Passes |
|---|---:|---:|---:|---:|
| Ambient Occlusion | 185,698 | 178,543 | −7,155 | 9 |
| Global Illumination | 169,086 | 161,931 | −7,155 | 4 |
| Reflections | 209,605 | 202,450 | −7,155 | 4 |
| Virtual Lights | 244,044 | 236,889 | −7,155 | 3 |
| Volumetric Dust | 175,046 | 175,048 | +2 | 1 |
| Volumetric Fog | 154,223 | 154,226 | +3 | 1 |
| Other 16 effects | unchanged | unchanged | 0 | unchanged |

The preprocessor removes comments and formatting, so the emitted source reduction per non-volumetric consumer is 7,155 bytes rather than the raw header block's 25,231 bytes. The four reductions total 28,620 bytes; the two volumetric effects add 5 bytes combined, for the measured suite-wide net reduction of 28,615 bytes.

Dust and Fog now get the same base ray-tracing and motion dependencies transitively through the optional module. Their direct Motion includes were removed; no Motion functions or state were removed.

### Current transitive include graph

The current source inventory records 80 direct include directives in `.fx` files and 364 traversed EchelonFX include edges when the per-effect transitive closures are accumulated. The aggregated directed include graph contains 109 unique edges, has a maximum depth of three, and reports zero unresolved includes and zero cycles. The 22 `.fx` files contain 288 parsed function definitions with 288 unique signatures and no duplicate signatures across effect translation units. The architecture report emits each effect's transitive header list, per-effect depth, unique include edges, unresolved references, and cycle findings as structured JSON.

The most important include boundary is now explicit:

```
Volumetric Dust ─┐
                 ├─ RayTracingVolumetric ─ RayTracing ─ Motion / Common / Platform
Volumetric Fog ──┘

Ambient Occlusion ─────── RayTracing ─ Motion / Common / Platform
Global Illumination ───── RayTracing ─ Motion / Common / Platform
Reflections ───────────── RayTracing ─ Motion / Common / Platform
Virtual Lights ────────── RayTracing ─ Motion / Common / Platform
```

The moved volumetric block is no longer in the preprocessed output of the four non-volumetric consumers.

## 4. Compile-cost and structural complexity offenders

Compiler wall times below are the median of nine target-specific compiler invocations in one Harness run (one invocation per target, not a repeated cold-cache distribution). The structural rankings are therefore the stronger attribution signal. Timings are shown for prioritization only.

### Current compile-cost ranking

| Rank | Effect | Median ms | Preprocessed bytes | Passes | Samples/pixel | ALU weight | Loops | Branches in loops |
|---:|---|---:|---:|---:|---:|---:|---:|---:|
| 1 | Adaptive Lens | 82 | 243,789 | 38 | 326 | 1,988 | 18 | 16 |
| 2 | Reflections | 82 | 202,450 | 4 | 43 | 874 | 12 | 71 |
| 3 | Ambient Occlusion | 68 | 178,543 | 9 | 55 | 865 | 12 | 82 |
| 4 | Virtual Lights | 59 | 236,889 | 3 | 22 | 565 | 6 | 15 |
| 5 | Volumetric Dust | 58 | 175,048 | 1 | 9 | 570 | 10 | 26 |
| 6 | Global Illumination | 55 | 161,931 | 4 | 33 | 687 | 8 | 63 |
| 7 | Volumetric Fog | 53 | 154,226 | 1 | 8 | 525 | 10 | 18 |
| 8 | Depth of Field | 46 | 138,769 | 6 | 39 | 759 | 17 | 17 |
| 9 | Color Tone | 37 | 121,205 | 1 | 10 | 474 | 2 | 10 |
| 10 | HDR | 37 | 112,251 | 11 | 25 | 574 | 8 | 14 |

### Pass-count ranking

| Rank | Effect | Passes | Preprocessed bytes |
|---:|---|---:|---:|
| 1 | Adaptive Lens | 38 | 243,789 |
| 2 | Framework | 14 | 122,074 |
| 3 | HDR | 11 | 112,251 |
| 4 | Ambient Occlusion | 9 | 178,543 |
| 5 | Bloom | 7 | 94,882 |
| 6 | Depth of Field | 6 | 138,769 |
| 7 | Reflections | 4 | 202,450 |
| 8 | Global Illumination | 4 | 161,931 |
| 9 | Temporal Stabilization | 4 | 88,411 |
| 10 | Virtual Lights | 3 | 236,889 |

Adaptive Lens is the largest source, has 38 passes, and the highest estimated samples/pixel and ALU weight. Reflections and Ambient Occlusion have high compile complexity despite lower pass counts because of loop/branch and ray-march structure. Virtual Lights has the second-largest preprocessed source but only three passes. Pass count alone is not a compiler-cost proxy.

The four non-volumetric ray-tracing consumers remain in the top 10 after the extraction, but each has a smaller translation unit. This is expected: the extraction removes one unused subsystem, not the algorithms those effects actually use.

### Before/after timing observation

The before/after compiler medians for the four changed ray-tracing translation units were:

| Effect | Baseline median | Final median | Observed delta |
|---|---:|---:|---:|
| Ambient Occlusion | 75 ms | 68 ms | −9.3% |
| Global Illumination | 62 ms | 55 ms | −11.3% |
| Reflections | 90 ms | 82 ms | −8.9% |
| Virtual Lights | 66 ms | 59 ms | −10.6% |

These are per-target wall-time medians from one invocation per target in each run, not repeated cold-cache distributions. Most untouched effects were within roughly 0–6% of their baseline medians, and two changed effects show a modest reduction in the final run. This is directionally consistent with less preprocessing, but it is not a controlled repeated benchmark and does not establish a causal compiler-time improvement. The preprocessed byte reduction is directly attributable and reproducible from the two compiler outputs.

## 5. Settings inventory and consolidation decisions

The generated `EchelonFX-architecture.json` report includes the per-effect uniform inventory. Each entry preserves the parser-visible name, type, default initializer, line, UI category, label, min/max/step, unit annotation, hidden flag, and all source annotations.

No uniform was renamed, removed, merged, or promoted in this change. This is deliberate: the existing framework already exposes shared settings and override groups, while many similarly named effect controls have implementation-specific units or meanings. A global alias without a complete per-implementation equivalence proof would create surprising preset mappings and would not necessarily reduce compiled code.

| Consolidation category | Result | Compatibility |
|---|---|---|
| Framework-owned quality | Unchanged | All four concrete quality tiers and local Global entries preserved |
| Shared depth/blend/grain/deband/temporal groups | Unchanged | Existing override gates and active-region behavior unchanged |
| Depth bias/falloff/thickness/ray reach/step length | No new promotion | Not merged without proof of equivalent units/semantics in every consumer |
| Coupled threshold/knee/radius/falloff/step controls | No merges | Independent existing granularity retained |
| Duplicate or ineffective controls | None removed in this change | No preset migration required |
| Shared-group ordering/UI categories | Unchanged | Framework file and effect UI declarations not edited |

A complete generated declaration inventory is included in the deep-validation workflow artifact. It is machine-readable so the old/new names and full annotations can be reviewed without compressing them into a lossy summary table.

## 6. Pass fusion and technique bundling

No pass or technique was removed, bypassed, fused, or bundled in this pass. Technique and pass counts remain exactly 22 and 116.

No compatible pass pair was proven equivalent under all selector states, quality tiers, output formats, history modes, depth availability modes, and override states. Several high-pass effects contain intentionally distinct quality/algorithm stages. Without image-space equivalence tests and target-specific MRT confirmation, merging these stages would violate the behavior-preservation constraint.

Bundling separate `.fx` effects into a single multi-technique file was rejected. Their existing technique names, uniform categories, per-effect settings, preset keys, and Framework override scopes are part of their compatibility surface. The source changes keep each effect identity and its own technique intact.

## 7. Reusable component boundaries

The source already contains reusable Framework/Core components. The optimization keeps and clarifies those boundaries rather than adding one more broad all-effects header.

| System | Shared implementation boundary | Current consumers / purpose | Decision |
|---|---|---|---|
| Utility and math | `EchelonFX_Kernel.fxh` → `EchelonFX_Common.fxh` → `EchelonFX_Platform.fxh` | All effects; quality, common math, packing, platform compatibility | Retain the common contract; no duplicate implementation added |
| Motion and temporal | `EchelonFX_Motion.fxh`, `EchelonFX_RayTracingTemporal.fxh`, `EchelonFX_RayTracingColor.fxh` | Framework, HDR, Dust/Fog, Virtual Lights, Temporal Stabilization, AO/GI/Reflections temporal paths | Keep separated by motion provider vs temporal ray-tracing/history responsibilities |
| Lighting and ray tracing | `EchelonFX_RayTracing.fxh` | AO, GI, Reflections, Virtual Lights, with Dust/Fog using the opt-in extension | Base core no longer carries volumetric estimators |
| Volumetric ray tracing | `EchelonFX_RayTracingVolumetric.fxh` | Volumetric Dust and Volumetric Fog | New focused opt-in component |
| Highlight/specular response | `EchelonFX_HighlightCore.fxh`, `EchelonFX_BrightPass.fxh` | Adaptive Lens and Virtual Lights; Bloom bright-pass | Keep separate contracts: light-highlight response is not interchangeable with a bloom extraction pass |
| Spatial filtering and neighborhoods | `EchelonFX_Neighborhood.fxh`, `EchelonFX_DetailAnalysis.fxh`, `EchelonFX_GatherKernels.fxh`, `EchelonFX_Upsampling.fxh` | Denoisers, local contrast/sharpening, Bloom/Diffusion/Clarity, DoF | Existing focused optional modules retained |
| Color and atmospheric | `EchelonFX_RayTracingColor.fxh`, LUT catalog, color/atmospheric effect-local operators | Temporal ray-tracing color handling, ColorTone, and the opt-in Sky Atmosphere path integrated into DepthOfField | No forced unification of distinct tone mapping and atmospheric models |
| Noise and grain | `EchelonFX_FilmGrain.fxh` plus Kernel sampling/blue-noise contracts | Shared effect grain and sampling | Existing shared module retained |

Header functions are not “compiled once” across all independent `.fx` translation units. The Framework can provide reusable intermediate textures and passes at runtime, but introducing those intermediates changes render ordering, resource lifetime, synchronization, and visual behavior. No Framework intermediate was added without equivalence and GPU-runtime validation.

## 8. Verification results

The deep-validation run on the measured revision completed successfully:

| Validation | Result |
|---|---:|
| Compiler matrix | 198 / 198 passed |
| Compiler targets | 9 |
| Compiler warnings | 0 |
| Selector and quality/implementation permutations | 697 / 697 passed |
| Selector definitions covered | 47 |
| Selector combo-item cases | 229 |
| Quality/implementation cases | 468 across 4 concrete quality levels |
| Full stress scenarios | 31 / 31 passed |
| Effects under stress | 22 |
| Source-contract validator | 4,814 passed, 0 failed in the follow-up run |
| Include-hygiene audit | 0 findings |
| Include-hygiene self-test | 20 assertions passed |
| Dead-function audit | No dead functions; self-test passed |
| Cross-effect texture collision audit | 22 effects; 91 names; 0 conflicts; 0 informational findings; 17 documented allowlisted shares |
| Resource audit self-test | 39 / 39 passed |
| Resource budgets | All 6 resolutions within declared budgets |
| Aggregated include graph | 109 unique edges; depth 3; 0 unresolved includes; 0 cycles |
| Compiler matrix preprocessed effects | 22 / 22 |
| Structural function parse errors | 0 |

The golden regression gate passed. This checks the existing effect, technique, uniform-name, and texture-name contract against the checked-in golden. It is not a test that launches ReShade and loads externally supplied legacy `.ini` preset files.

### Resource budget results

The strict declared-texture-footprint audit passed at all six configured resolutions. These estimates are manifest-derived resource budgets; they are not physical GPU-memory measurements and do not include driver/ReShade overhead.

| Resolution | Declared texture footprint | Budget result |
|---|---:|---|
| 640 × 480 | 123.7027 MiB | Pass |
| 1280 × 720 | 203.7713 MiB | Pass |
| 1920 × 1080 | 353.9026 MiB | Pass |
| 2560 × 1440 | 564.0800 MiB | Pass |
| 3840 × 2160 | 1,164.5945 MiB | Pass |
| 7681 × 4321 | 4,409.3773 MiB | Pass |

The cross-effect texture collision audit parsed all 22 effects, found 91 distinct scope-mangled texture names, and reported zero conflicts and zero informational findings; 17 intentional shared names were covered by existing allowlist entries. The dead-function audit self-test passed and the EchelonFX scan reported no dead functions. The generated architecture report parsed all 22 effects and 21 headers with zero parse errors.

The normal cross-platform `shader-harness` workflow also ran the EchelonFX source validator and resource-budget sweep. It scanned the two groups present in this branch. Its overall job was red because the full-suite provenance/GPU smoke stages expect the larger multi-group tree and a runnable lavapipe runtime; the EchelonFX deep workflow is the scoped validation result for this branch.

## 9. Remaining limitations and next opportunities

1. **Hardware rendering remains unverified.** The compiler matrix uses the ReShade FX compiler's HLSL/GLSL/SPIR-V validation paths. D3D target labels are shader-model compiler targets, not execution on a D3D GPU. The broad workflow reports that a usable lavapipe runtime is unavailable. No image-difference or physical frametime result is claimed.
2. **Legacy preset-load smoke tests remain outstanding.** Golden name compatibility passed and this change changes no uniform or technique identifiers, but representative user `.ini` files were not supplied or loaded by ReShade.
3. **Cold-load timings need controlled repetition.** The single-run-per-target wall-time medians vary across the runner environment; use repeated, pinned-runner samples before accepting them as causal speedups.
4. **Framework-wide parse volume remains substantial.** The 64 KB Kernel header and 44 KB Common header are on the universal path. Further splitting should begin with a measured function-to-consumer map and compiler-output proof, not a speculative move into more headers.
5. **No pass-count reduction was attempted.** A separate pass-fusion study should include render-target compatibility, active-region/override behavior, history semantics, and image-tolerance tests per implementation and quality tier.

The next highest-value structural investigation is a call-graph-driven split of the universally included Kernel/Common path, followed by repeated pinned-runner compile timings. Any further module split should preserve the single source of truth and must show measured reductions in the affected translation units before it is accepted.


## 10. Expanded follow-up: adaptive control fetches, compositing bypass, and liveness

This section records the additional changes after the initial architecture report. The measured follow-up is the EchelonFX deep-validation run [48196237684](https://github.com/NuminaOneiron/EchelonFX/actions/runs/48196237684), on the work/echelonfx branch. Effect, technique, pass, uniform, texture, and sampler identifiers remain unchanged.

### 10.1 Adaptive-sampling control-path optimization

The shared adaptive-sampling resolver now preserves the continuous 0.0–0.25 Skip Low Depth-Weight Color threshold for both the Framework value and effect-local overrides. The former global route treated the float as a Boolean and compared it with 0.5, which could never activate for the slider's documented range. The resolver clamps the actual threshold and derives its enabled state from whether that threshold is positive.

Four consumers (Ambient Occlusion, Reflections, Volumetric Dust, and Volumetric Fog) initialize the optional Framework control texel to neutral and fetch it only when the Framework route is active, global adaptive sampling is enabled, the selected policy is Frame-Time Guard or Hybrid Adaptive, and the consumer has not enabled its local override. Fixed Quality and Depth/Edge Adaptive do not consume the minimum-budget ratio, so those paths skip the full-resolution control-texture read. Global Illumination retains its separate read when the Framework route is active because its Skip Low Depth-Weight Color threshold is consumed independently of the sample-budget policy, including under Fixed Quality.

The dedicated source-contract audit covers all five consumers. Its 14-case self-test and the five-consumer source audit pass. The shader-side control values and override names were not changed; no compile-time -D selector or runtime cache was introduced.

### 10.2 Empty-region compositing bypass

EFX_CompositeMasked now returns the untouched source color as soon as its resolved region mask is zero, before evaluating the selected artistic blend equation. This avoids blend-mode math for pixels where the effect has no contribution. Opacity-zero already had its own early return. The branch does not disable effect passes, alter regional masks, or skip required temporal publication/history writes.

No motion-history, exposure-history, focus-store, ping-pong, or other persistent-state pass was removed. Those passes maintain state used by later frames even when an output path is bypassed. The new source-contract check pins the zero-region return.

### 10.3 UI completeness and quality semantics

The eight previously undocumented Sky Atmosphere controls now have descriptions covering their depth, blend, grain, debanding, dithering, bit-depth, and debug behavior. A validator check now requires a tooltip for every visible control while excluding hidden runtime uniforms and intentional ui_text section headings.

The UI audit parses 1,494 uniform declarations: 77 source-bound/hidden declarations, 1,340 user-facing controls, and 76 intentional ui_text documentation blocks. It reports zero missing tooltips, zero missing numeric ranges, zero malformed combo declarations, and zero unused uniforms. All 22 techniques retain their labels and tooltips.

The quality contract remains four concrete levels (Performance, Balanced, Quality, Ultra) plus a trailing Global inheritance choice in effect selectors; the Framework provider itself retains the four concrete values. The depth-of-field and motion-vector tier schedules were not flattened or remapped. No quality control, override toggle, coupled setting, or preset-facing identifier was merged or renamed.

### 10.4 Liveness, duplicate, asset, and pressure audits

| Audit | Follow-up result | Decision |
|---|---|---|
| Include hygiene | 45 translation units, 109 include directives, zero unused or duplicate include edges | No further include removed |
| Dead shader functions | 477 functions in 42 definition files; no dead functions or fixture-only functions | Keep the two separately pinned Core API helpers |
| Uniform liveness and UI | 1,494 declarations; zero unused uniforms and zero missing visible-control tooltips | No uniform removed |
| Duplicate code/resources | 482 functions, 100 texture symbols, 119 samplers; zero duplicate functions or samplers and zero dead textures | No functions or samplers merged |
| Texture assets | All 31 raster assets referenced by production effects; zero duplicate-content assets and zero unreferenced raster assets | No image asset removed |
| Register-pressure estimate | 50 entry-point records; no entry exceeded the 4,096 scalar-slot or 2,048 unroll-budget advisory thresholds | No code reshaped from estimates alone |

The duplicate-resource scan reported 17 same-shape/format/mip candidates. These are informational candidates, not proven aliases: matching dimensions do not establish non-overlapping live ranges, equivalent contents, or compatible temporal lifetimes. The flagged set includes ping-pong and persistent history/store resources. No allocation was merged without proof that both source and destination state can never be required simultaneously. The register-pressure numbers are deterministic source heuristics, not compiler register counts or measured GPU occupancy.

### 10.5 Follow-up compile and stress measurements

The follow-up architecture inventory reports 22 effect files, 22 techniques, 116 passes, 21 EchelonFX headers, 109 unique include edges, maximum include depth 3, no unresolved includes, no include cycles, and 2,700,013 bytes of preprocessed source across the 22 effects.

The run completed 198/198 compiler invocations across nine HLSL/GLSL/SPIR-V validation targets with zero warnings. Summed compiler wall time was 4,636 ms; median invocation time was 19 ms with a 6 ms median absolute deviation. The reported per-child compiler peak RSS reached 15,466,496 bytes (median 7,890,944 bytes). Per-effect timings are one sample per target in one Linux runner session, not a repeated cold-cache distribution. They must not be read as a controlled load-time improvement.

The selector/quality/implementation test passed 697/697 cases (47 selectors, 229 selector combo cases, and 468 quality/implementation cases across four concrete quality levels). The stress suite passed all 31 scenarios, 88 compiler invocations per scenario (2,728 scenario compiles in total). All six configured resource-budget resolutions passed. These are declared-texture-footprint estimates; they are not physical VRAM measurements.

The measured preprocessed source is 4,792 bytes above the immediately preceding 2,695,221-byte report snapshot, reflecting the accumulated adaptive-sampling code/guards and UI/source documentation. It remains 23,823 bytes below the original 2,723,836-byte pre-extraction baseline. This source-size comparison does not demonstrate lower cold-load time. The source-level early-outs are designed to avoid unnecessary per-pixel work, but physical GPU execution and frame-time savings remain unmeasured.

The follow-up workflow is still a compiler/static-validation environment. It does not execute shaders on a physical GPU, produce visual-difference captures, load a live ReShade runtime, or test user-supplied legacy .ini presets. The broad multi-group Harness workflow may still report its separate environment/provenance limitations; the scoped EchelonFX deep-validation workflow is the verified result for this branch.


## 11. Refreshed baseline inventory — deep run 48196990082

This baseline was captured from `work/echelonfx` at commit `24101bceb26daffbd586937169907910430bab5d`. The scoped EchelonFX deep-validation workflow completed successfully on 2026-12-09 at 00:36 UTC. The generated architecture artifact is the authoritative machine-readable companion: `echelonfx-deep-48196990082-1`, containing `reports/latest/EchelonFX-architecture.json`, preprocessed outputs, regression metrics, and resource-audit output.

### 11.1 Inventory

| Metric | Current value |
|---|---:|
| Effect files (`.fx`) | 22 |
| EchelonFX headers (`.fxh`) | 21 |
| Techniques | 22 |
| Passes (parsed and compiler profile) | 116 |
| Uniform declarations in effect files | 1,492 |
| Visible effect uniform declarations | 1,417 |
| User-facing controls in the UI audit | 1,340 |
| Texture declarations | 49 |
| Sampler declarations | 49 |
| Parsed functions / unique signatures | 288 / 288 |
| Duplicate function signatures | 0 |
| Direct include directives in effect files | 80 |
| Unique transitive include edges | 109 |
| Transitive include-edge visits across effect closures | 364 |
| Maximum include depth | 3 |
| Unresolved includes / include cycles | 0 / 0 |
| Raw effect source bytes | 2,441,377 |
| Raw header source bytes | 433,157 |
| Combined EchelonFX source bytes | 2,874,534 |
| Aggregate preprocessed source bytes | 2,700,013 |

The UI audit parses 1,494 declarations: 1,340 user-facing controls, 77 source-bound declarations, and 77 hidden runtime declarations. It also recognizes 76 intentional `ui_text` headings. The generated architecture parser separately records 1,492 direct effect declarations, of which 1,417 are visible. These counts come from different parsers and scopes; they are both preserved rather than incorrectly collapsed into one number.

The 109-edge graph includes 101 EchelonFX-to-EchelonFX edges and eight host-API include edges. No paths outside the EchelonFX source tree are expanded in this report. Every effect has a maximum local include depth of three. The JSON artifact records each effect's complete transitive EchelonFX header closure and per-edge graph data.

### 11.2 Per-effect translation-unit baseline

The following table records the latest per-effect preprocessed output, compiler profile and parsed structure. Compiler milliseconds are a single-run profile observation, not repeated cold-cache measurements.

| Effect | Source bytes | Preprocessed bytes | Passes | Uniforms | Textures | Samplers | EchelonFX headers | Median compile ms |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| Adaptive Lens | 345,072 | 243,848 | 38 | 156 | 12 | 12 | 9 | 39 |
| Depth of Field | 145,857 | 138,828 | 6 | 75 | 5 | 5 | 7 | 24 |
| Sky Atmosphere | 20,541 | 65,690 | 1 | 44 | 0 | 0 | 4 | 13 |
| Volumetric Dust | 131,952 | 175,230 | 1 | 132 | 1 | 1 | 9 | 29 |
| Volumetric Fog | 111,576 | 154,406 | 1 | 90 | 0 | 0 | 9 | 27 |
| Bloom | 78,301 | 94,941 | 7 | 47 | 4 | 4 | 6 | 17 |
| Color Tone | 110,435 | 121,264 | 1 | 100 | 1 | 1 | 5 | 21 |
| Diffusion | 64,270 | 88,513 | 2 | 47 | 1 | 1 | 5 | 15 |
| HDR | 104,949 | 112,310 | 11 | 59 | 10 | 10 | 6 | 20 |
| Framework | 113,189 | 122,133 | 14 | 54 | 0 | 0 | 6 | 19 |
| Clarity | 50,231 | 78,579 | 1 | 37 | 0 | 0 | 5 | 14 |
| Local Contrast | 67,404 | 87,433 | 2 | 37 | 1 | 1 | 5 | 17 |
| Relief | 73,551 | 84,208 | 1 | 40 | 0 | 0 | 4 | 15 |
| Sharpening | 85,510 | 94,163 | 1 | 43 | 0 | 0 | 5 | 17 |
| Ambient Occlusion | 198,599 | 178,722 | 9 | 82 | 2 | 2 | 9 | 35 |
| Global Illumination | 149,149 | 162,068 | 4 | 84 | 2 | 2 | 9 | 29 |
| Reflections | 225,287 | 202,630 | 4 | 85 | 3 | 3 | 10 | 40 |
| Virtual Lights | 190,729 | 236,948 | 3 | 186 | 2 | 2 | 10 | 31 |
| Atrous Denoiser | 39,109 | 58,027 | 3 | 21 | 2 | 2 | 4 | 11 |
| Spatial AA | 38,711 | 54,111 | 1 | 18 | 0 | 0 | 3 | 11 |
| Spatial Denoiser | 34,540 | 57,491 | 1 | 19 | 0 | 0 | 4 | 12 |
| Temporal Stabilization | 62,415 | 88,470 | 4 | 36 | 3 | 3 | 7 | 15 |

### 11.3 Ranked compile-cost and pass-count offenders

Compile-cost ranking uses the measured per-effect median together with preprocessed source bytes and structural work estimates. The median figures are useful for triage, not causal attribution.

| Rank | Effect | Median ms | Preprocessed bytes | Passes | Samples/pixel | ALU weight | Loops | Branches in loops |
|---:|---|---:|---:|---:|---:|---:|---:|---:|
| 1 | Reflections | 40 | 202,630 | 4 | 43 | 874 | 12 | 71 |
| 2 | Adaptive Lens | 39 | 243,848 | 38 | 326 | 1,988 | 18 | 16 |
| 3 | Ambient Occlusion | 35 | 178,722 | 9 | 55 | 865 | 12 | 82 |
| 4 | Virtual Lights | 31 | 236,948 | 3 | 22 | 565 | 6 | 15 |
| 5 | Volumetric Dust | 29 | 175,230 | 1 | 9 | 570 | 10 | 26 |
| 6 | Global Illumination | 29 | 162,068 | 4 | 33 | 687 | 8 | 63 |
| 7 | Volumetric Fog | 27 | 154,406 | 1 | 8 | 525 | 10 | 18 |
| 8 | Depth of Field | 24 | 138,828 | 6 | 39 | 759 | 17 | 17 |
| 9 | Color Tone | 21 | 121,264 | 1 | 10 | 474 | 2 | 10 |
| 10 | HDR | 20 | 112,310 | 11 | 25 | 574 | 8 | 14 |

| Pass rank | Effect | Passes | Preprocessed bytes | Median ms |
|---:|---|---:|---:|---:|
| 1 | Adaptive Lens | 38 | 243,848 | 39 |
| 2 | Framework | 14 | 122,133 | 19 |
| 3 | HDR | 11 | 112,310 | 20 |
| 4 | Ambient Occlusion | 9 | 178,722 | 35 |
| 5 | Bloom | 7 | 94,941 | 17 |
| 6 | Depth of Field | 6 | 138,828 | 24 |
| 7 | Reflections | 4 | 202,630 | 40 |
| 8 | Global Illumination | 4 | 162,068 | 29 |
| 9 | Temporal Stabilization | 4 | 88,470 | 15 |
| 10 | Virtual Lights | 3 | 236,948 | 31 |

The largest universally reached headers remain Common (44,912 bytes) and Kernel (64,236 bytes). Their call sites are broadly distributed, but the complete effect closures remain shallow. Any further split must therefore be call-graph-driven and must demonstrate reduced preprocessed output for actual consumers; adding more header boundaries alone would not improve the current maximum include depth.

### 11.4 Harness and structural verification

| Validation | Latest result |
|---|---:|
| Compiler matrix | 198 / 198 passed |
| Compiler targets | 9 |
| Compiler warnings | 0 |
| Selector / quality / implementation permutations | 697 / 697 passed |
| Selectors / combo-item cases | 47 / 229 |
| Quality and implementation cases | 468 across four concrete quality tiers |
| Stress scenarios | 31 / 31 passed |
| Stress compiler invocations | 2,728 (88 per scenario) |
| Source-contract validator | 4,814 passed, 0 failed |
| Harness self-tests | 640 passed, 0 failed |
| Include-hygiene findings | 0 unused or duplicate edges |
| Dead shader functions | 0 across 477 definitions / 42 files |
| Fixture-only shader functions | 0 |
| Duplicate function definitions / duplicate samplers | 0 / 0 |
| Dead texture symbols | 0 |
| UI missing tooltips / malformed combos / missing ranges | 0 / 0 / 0 |
| Unreferenced raster assets / duplicate asset contents | 0 / 0 |
| Register-pressure advisory violations | 0 |
| Resource-budget resolutions | 6 / 6 passed |

The duplicate-code scan parsed 482 functions, 100 texture symbols, and 119 samplers. It identified 17 same-shape/format/mip texture consolidation candidates, but none is a proven alias. Matching descriptors do not prove equal content or compatible live ranges, and the candidates include ping-pong and persistent history resources. No texture allocation was merged.

The asset scan covered 31 raster assets; every asset is referenced by a production effect, and no duplicate-content asset was found. The register-pressure audit covered 50 entry points. Its scalar-slot and unroll weights stayed below its advisory thresholds; these remain static source estimates, not hardware register counts or measured occupancy.

### 11.5 Resource-budget baseline

All six declared texture-footprint budgets passed. These are manifest-derived texture estimates, not physical VRAM measurements.

| Resolution | Declared texture footprint | Result |
|---|---:|---|
| 640 × 480 | 123.7027 MiB | Pass |
| 1280 × 720 | 203.7713 MiB | Pass |
| 1920 × 1080 | 353.9026 MiB | Pass |
| 2560 × 1440 | 564.0800 MiB | Pass |
| 3840 × 2160 | 1,164.5945 MiB | Pass |
| 7681 × 4321 | 4,409.3773 MiB | Pass |

### 11.6 Interpretation and safe-refactor boundaries

The current scoped run reports zero critical numerical findings, zero required-target portability failures, zero structural semantic errors, zero unresolved dependencies, and zero compiler warnings. Static performance findings are informational estimates, not measured GPU bottlenecks.

The largest source and pass hotspots are now pinned to current measurements. Adaptive Lens has 38 passes, largely because its lens-dirt blur uses a multi-stage separable chain. Framework and HDR contain publication, exposure, and history paths. No stage was removed or fused because the current harness has no physical-GPU execution or image-space equivalence evidence across quality tiers, formats, and override states. The temporal and persistent-state passes remain required by their downstream consumers.

This baseline does not establish a cold-load improvement or GPU frame-time gain. It is the refreshed source and Harness reference against which the next changes must be measured.


## 12. Post-refactor measurements and final scoped validation

This section records the state after the opt-in helper split, integrated test/stress scheduling, and PNG-decoder cleanup correction. The final source and workflow validation completed successfully on 2026-12-09 in deep-validation run `48202088423`, commit `c7de92d5365fd3e88de8dc283d6e1dda49a1207f`. The generated architecture artifact is `echelonfx-deep-48202088423-1`; it contains the complete 130-edge include graph, per-effect transitive header closures, preprocessed translation units, and structural measurements.

### 12.1 Before/after aggregate structure

| Metric | Baseline (Section 11) | Post-refactor | Delta |
|---|---:|---:|---:|
| Effect files | 22 | 22 | 0 |
| EchelonFX headers | 21 | 24 | +3 |
| Techniques | 22 | 22 | 0 |
| Passes (parsed / compiler profile) | 116 / 116 | 116 / 116 | 0 |
| Effect uniform declarations | 1,492 | 1,492 | 0 |
| Visible effect uniform declarations | 1,417 | 1,417 | 0 |
| Textures / samplers | 49 / 49 | 49 / 49 | 0 |
| Parsed functions / unique signatures | 288 / 288 | 288 / 288 | 0 |
| Direct effect include directives | 80 | 101 | +21 |
| Unique transitive EchelonFX include edges | 109 | 130 | +21 |
| Transitive include-edge visits across effect closures | 364 | 385 | +21 |
| Maximum include depth | 3 | 3 | 0 |
| Unresolved includes / cycles | 0 / 0 | 0 / 0 | 0 |
| Raw effect source bytes | 2,441,377 | 2,442,376 | +999 |
| Raw header source bytes | 433,157 | 435,620 | +2,463 |
| Combined raw EchelonFX source bytes | 2,874,534 | 2,877,996 | +3,462 |
| Aggregate preprocessed source bytes | 2,700,013 | 2,682,165 | **−17,848 (−0.661%)** |

The raw source and include-edge counts increased because three optional headers were added and imported only by their consumers. That is deliberate: the effect translation units now parse less shared helper code even though their dependency graph has 21 additional edges. Include depth did not increase, and all includes remain resolved. No effect, technique, implementation, uniform, texture, sampler, asset, or pass was removed or renamed.

### 12.2 Optional Core helper modules

Three pure helper groups were moved from the universally included Common header into dedicated opt-in headers. Function bodies and comments were moved without changing the formulas or runtime settings.

| Module | Helpers | Direct effect consumers |
|---|---|---:|
| `EchelonFX_AdaptiveSampling.fxh` | `EFX_FrameTimePressure`, `EFX_AdaptiveSampleCount` | 6 |
| `EchelonFX_QualityScaling.fxh` | `EFX_QualityScale` | 8 |
| `EchelonFX_Compositing.fxh` | `EFX_CompositeScoping` | 7 |

The union is 15 effect translation units. Adaptive sampling is imported by Volumetric Dust, Volumetric Fog, Ambient Occlusion, Global Illumination, Reflections, and Virtual Lights. Quality scaling is imported by Ambient Occlusion, Bloom, Clarity, Diffusion, HDR, Local Contrast, Relief, and Sharpening. Compositing is imported by Adaptive Lens, Ambient Occlusion, Bloom, Color Tone, Global Illumination, HDR, and Virtual Lights. The small `EFX_AxisDepthAt` selector remains in Common because its only consumers are the closely related AO and GI paths and its source footprint does not justify another module boundary.

The modules are a single source of truth, not a cross-effect compiled binary. ReShade still compiles each effect translation unit independently; the split prevents consumers from parsing functions they do not use. The final preprocessor measurement, rather than the earlier estimate, is the reported saving: 17,848 bytes across the 22 effects.

### 12.3 Per-effect preprocessed output and include closure

| Effect | Preprocessed bytes | Passes | EchelonFX headers | Max depth |
|---|---:|---:|---:|---:|
| Adaptive Lens | 242,927 | 38 | 10 | 3 |
| Depth of Field | 137,254 | 6 | 7 | 3 |
| Sky Atmosphere | 64,116 | 1 | 4 | 3 |
| Volumetric Dust | 175,053 | 1 | 10 | 3 |
| Volumetric Fog | 154,228 | 1 | 10 | 3 |
| Bloom | 94,484 | 7 | 8 | 3 |
| Color Tone | 120,332 | 1 | 6 | 3 |
| Diffusion | 87,421 | 2 | 6 | 3 |
| HDR | 111,849 | 11 | 8 | 3 |
| Framework | 120,559 | 14 | 6 | 3 |
| Clarity | 77,487 | 1 | 6 | 3 |
| Local Contrast | 86,347 | 2 | 6 | 3 |
| Relief | 83,115 | 1 | 5 | 3 |
| Sharpening | 93,075 | 1 | 6 | 3 |
| Ambient Occlusion | 179,695 | 9 | 12 | 3 |
| Global Illumination | 162,551 | 4 | 11 | 3 |
| Reflections | 202,449 | 4 | 11 | 3 |
| Virtual Lights | 237,420 | 3 | 12 | 3 |
| Atrous Denoiser | 56,453 | 3 | 4 | 3 |
| Spatial AA | 52,537 | 1 | 3 | 3 |
| Spatial Denoiser | 55,917 | 1 | 4 | 3 |
| Temporal Stabilization | 86,896 | 4 | 7 | 3 |

The complete per-effect `transitiveEfxHeaderPaths` and edge records are retained in the architecture JSON artifact for run `48202088423`. The added module edges are limited to the consumer sets listed in Section 12.2.

### 12.4 Updated compile and structural hotspots

The current per-effect compile medians are observations from the single final Harness run, across the compiler targets in that run. They are useful for ranking within this run, but are not repeated cold-cache load-time benchmarks and must not be compared directly with the earlier run on a different hosted CPU.

| Compile rank | Effect | Median ms | Preprocessed bytes | Passes | Header bytes | Headers | Samples/pixel | ALU weight | Loops | Loop branches |
|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 1 | Adaptive Lens | 42 | 242,927 | 38 | 222,539 | 10 | 326 | 1,988 | 18 | 16 |
| 2 | Reflections | 42 | 202,449 | 4 | 288,318 | 11 | 43 | 874 | 12 | 71 |
| 3 | Ambient Occlusion | 36 | 179,695 | 9 | 279,155 | 12 | 55 | 865 | 12 | 82 |
| 4 | Virtual Lights | 32 | 237,420 | 3 | 318,209 | 12 | 22 | 565 | 6 | 15 |
| 5 | Volumetric Dust | 32 | 175,053 | 1 | 303,198 | 10 | 9 | 570 | 10 | 26 |
| 6 | Global Illumination | 30 | 162,551 | 4 | 278,017 | 11 | 33 | 687 | 8 | 63 |
| 7 | Volumetric Fog | 30 | 154,228 | 1 | 303,198 | 10 | 8 | 525 | 10 | 18 |
| 8 | Depth of Field | 26 | 137,254 | 6 | 186,541 | 7 | 39 | 759 | 17 | 17 |
| 9 | Color Tone | 21 | 120,332 | 1 | 159,440 | 6 | 10 | 474 | 2 | 10 |
| 10 | HDR | 21 | 111,849 | 11 | 163,507 | 8 | 25 | 574 | 8 | 14 |

| Include-volume rank | Effect | Transitive header bytes | Headers | Preprocessed bytes |
|---:|---|---:|---:|---:|
| 1 | Virtual Lights | 318,209 | 12 | 237,420 |
| 2 | Volumetric Dust | 303,198 | 10 | 175,053 |
| 3 | Volumetric Fog | 303,198 | 10 | 154,228 |
| 4 | Reflections | 288,318 | 11 | 202,449 |
| 5 | Ambient Occlusion | 279,155 | 12 | 179,695 |
| 6 | Global Illumination | 278,017 | 11 | 162,551 |
| 7 | Adaptive Lens | 222,539 | 10 | 242,927 |
| 8 | Depth of Field | 186,541 | 7 | 137,254 |
| 9 | Framework | 169,152 | 6 | 120,559 |
| 10 | Color Tone | 159,440 | 6 | 120,332 |

| Pass rank | Effect | Passes | Preprocessed bytes |
|---:|---|---:|---:|
| 1 | Adaptive Lens | 38 | 242,927 |
| 2 | Framework | 14 | 120,559 |
| 3 | HDR | 11 | 111,849 |
| 4 | Ambient Occlusion | 9 | 179,695 |
| 5 | Bloom | 7 | 94,484 |
| 6 | Depth of Field | 6 | 137,254 |
| 7 | Reflections | 4 | 202,449 |
| 8 | Global Illumination | 4 | 162,551 |
| 9 | Temporal Stabilization | 4 | 86,896 |
| 10 | Virtual Lights | 3 | 237,420 |

### 12.5 Harness duplicate compile-work removal

The deep workflow now runs the integrated command:

`test EchelonFX --with-stress --concurrency 2`

The integrated test pipeline performs the base compile matrix once, then selector/quality permutations, regression checks, benchmark comparison, and the configured stress scenarios. The previous workflow separately invoked `test` and `stress`, and each command independently ran the same base 198-case matrix. Removing the second base matrix saves 198 standard compiler invocations per deep run while preserving the same stress matrix and its version-guard classification, which uses the successful base compile result.

Final observed counts:

| Stage | Result |
|---|---:|
| Base compiler matrix | 198 / 198 across 9 targets, 0 shader compiler warnings |
| Selector and quality/implementation permutations | 697 / 697 |
| Selectors | 47 |
| Selector combo-item cases | 229 |
| Quality/implementation cases | 468 across 4 concrete quality tiers |
| Stress scenarios | 31 / 31 |
| Stress compiler invocations | 2,728 (31 × 4 required targets × 22 effects) |
| Golden regression | Pass |
| Static performance thresholds | Pass |
| Required and informational compile targets | Pass |

### 12.6 PNG decoder error-cleanup correction

The Harness PNG decoder previously declared and initialized its inflated-data buffer only after parsing the PNG chunks. Earlier malformed-chunk or CRC-validation branches could jump to the shared `done` label before that initialization, while the cleanup label unconditionally called `bb_free(&raw)`. This left an uninitialized pointer reachable by cleanup.

The buffer is now declared and initialized alongside the IDAT buffer before any chunk-validation branch can jump to the shared cleanup label. A targeted self-test constructs a valid PNG, corrupts the IHDR CRC without changing the probe fields, and verifies that decoding rejects the image through the error-cleanup path. The native regression step explicitly invokes `efx_texresize --self-test`; the final run reported **30/30 passed**, including `png decoder rejects corrupt IHDR CRC through cleanup`. The native compiler build no longer emits the previous `raw.d may be used uninitialized` warning.

### 12.7 Final Harness validation

Deep-validation run `48202088423` completed successfully on 2026-12-09 at commit `c7de92d5365fd3e88de8dc283d6e1dda49a1207f`.

| Validation | Final result |
|---|---:|
| Required compiler matrix | 198 / 198 passed |
| Shader compiler warnings | 0 |
| Selector / quality / implementation permutations | 697 / 697 passed |
| Stress scenarios | 31 / 31 passed |
| Stress compiler invocations | 2,728 |
| Harness self-tests | 640 passed, 0 failed |
| Source-contract and architecture validator | 4,823 passed, 0 failed |
| Adaptive-sampling self-test | 14 / 14 passed |
| Adaptive-sampling contract assertions | 20 passed, 0 failed |
| Native PNG texture-tool self-test | 30 / 30 passed |
| Resource-audit self-test | 39 / 39 passed |
| Resource-budget resolutions | 6 / 6 passed |
| Include graph | 130 edges, maximum depth 3, 0 unresolved includes, 0 cycles |
| Dead shader functions / fixture-only functions | 0 / 0 |
| Duplicate function signatures | 0 |
| Unreferenced raster assets / duplicate asset content | 0 / 0 |
| Register-pressure advisory violations | 0 |

The UI audit parsed 1,494 declarations: 77 source-bound, 77 hidden runtime declarations, and 1,340 user-facing controls. The source-contract validator reported no missing tooltips, invalid ranges, malformed combo choices, or unused user controls. All five quality choices (Performance, Balanced, Quality, Ultra, and Global inheritance) and all implementation selectors remain present. The six resource-budget results remain manifest-derived declared texture footprints, not physical VRAM measurements.

The visual-tolerance gate was skipped because no externally captured render pairs were supplied. Required D3D target validation on the Linux runner uses the Harness's documented HLSL compilation shim; this is not a native Windows DXBC/DXIL runtime test.

### 12.8 Pass-fusion and broader architectural decisions

Pass count remains 116 because the largest chains do not have a proven equivalent fused form:

- Adaptive Lens uses alternating horizontal/vertical render targets for its multi-stage separable lens-dirt blur. Replacing those passes with a single stage would change the sampling kernel or require a substantially different 2D convolution. No visual-equivalence captures were available to validate that change.
- Framework motion-vector generation publishes several intermediate estimates, final vectors, metadata, and persistent prior color/depth histories. These outputs have distinct downstream consumers and lifetimes; there is no demonstrated MRT fusion that preserves their ordering and formats.
- HDR exposure statistics, adaptation, history storage, normalization bounds, and guided base each feed later stages or persistent state. They were not collapsed without proof of equivalent reductions, history semantics, and format precision.

No pass or technique was removed, no MRT fusion was introduced, and no texture allocations were merged. The 17 same-shape texture candidates from the duplicate audit remain informational only; matching descriptors do not prove identical contents or compatible history lifetimes.

The work in this revision is deliberately bounded. It improves shared-header parse volume, removes one repeated Harness compile matrix, and fixes the verified native PNG cleanup defect. It does not claim that the full lighting, highlight/specular/bloom, spatial, temporal, atmospheric, and noise subsystems have all been consolidated into Framework-level intermediate passes. It also does not merge local uniforms or coupled controls: the inventory records their names and metadata, but a compatible shared semantic, unit, range, override-scope, and preset-migration mapping was not proven for the remaining candidates.

No physical GPU frame-time, occupancy, actual VRAM, image-space quality, or ReShade live-runtime performance claim is made from these static and compiler-side results.


## 13. Ray-tracing helper decomposition — commit 8f32bafb

This stage continues the opt-in include strategy with three consumer-specific ray-tracing modules. The original helper function bodies were relocated without changing their shader expressions, constants, branches, loops, numerical guards, signatures, or return semantics.

### 13.1 Module ownership and dependency boundaries

| Module | Helpers retained in the optional header | Consumers |
|---|---|---|
| `EchelonFX_RayTracingSpatial.fxh` | `EFX_Spatial_WorldOffset`, `EFX_Spatial_MarchPosition`, `EFX_Spatial_ScreenAnchor`, `EFX_Spatial_IntegrateAnchor` | Volumetric Dust/Fog through `EchelonFX_RayTracingVolumetric.fxh`, and Virtual Lights |
| `EchelonFX_RayTracingAO.fxh` | `EFX_RT_HiZSample`, `EFX_RT_ScreenShadowMarch` | Ambient Occlusion only |
| `EchelonFX_RayTracingGI.fxh` | `EFX_RT_VNDFNormal`, `EFX_AlbedoConfidence`, `EFX_VegetationConfidence`, `EFX_RT_BNSample` | Global Illumination only |

The base `EchelonFX_RayTracing.fxh` now contains the common view/depth reconstruction and ray-tracing contract, not the AO-only, GI-only, or positioning-space implementations. The AO and GI effects import their respective optional module after the base ray-tracing header and before their temporal extension. The volumetric extension imports the base ray-tracing header before the spatial extension; Virtual Lights uses the same base-then-spatial order.

This is source decomposition, not cross-effect binary sharing: each `.fx` remains an independent translation unit. The purpose is to keep unrelated helper bodies out of a consumer's preprocessed source. The additional module headers follow the EchelonFX file-header template and use the existing ReShade FX include mechanism.

### 13.2 Before/after structural inventory

| Metric | Previous validated revision (c7de92d) | Current (8f32bafb) | Delta |
|---|---:|---:|---:|
| Effect files | 22 | 22 | 0 |
| EchelonFX headers | 24 | 27 | +3 |
| Techniques | 22 | 22 | 0 |
| Passes | 116 | 116 | 0 |
| Effect uniform declarations | 1,492 | 1,492 | 0 |
| Visible effect uniform declarations | 1,417 | 1,417 | 0 |
| Texture declarations | 49 | 49 | 0 |
| Sampler declarations | 49 | 49 | 0 |
| Direct effect include directives | 101 | 104 | +3 |
| Unique transitive include edges | 130 | 137 | +7 |
| Transitive include-edge visits | 385 | 395 | +10 |
| Maximum include depth | 3 | 3 | 0 |
| Unresolved includes / cycles | 0 / 0 | 0 / 0 | 0 |
| Raw EchelonFX source bytes | 2,877,996 | 2,880,895 | +2,899 |
| Aggregate preprocessed source bytes | 2,682,165 | 2,660,805 | **−21,360 (−0.796%)** |

The raw source increase is the cost of three explicit module boundaries and their include declarations. The measured preprocessed output is lower because each effect now receives only the helper implementations it consumes. The include graph remains shallow and has no missing edges or cycles.

The base `EchelonFX_RayTracing.fxh` is 56,806 bytes at this revision, down from 80,863 bytes at the previous baseline (−24,057 bytes, −29.74%). The isolated headers are 13,492 bytes (Spatial), 5,578 bytes (AO), and 7,700 bytes (GI). Those raw sizes include the required file headers and dependency declarations; the preprocessed output below is the relevant source-volume measure.

### 13.3 Per-effect preprocessed output

| Effect | Previous preprocessed bytes | Current bytes | Delta |
|---|---:|---:|---:|
| Ambient Occlusion | 179,695 | 176,293 | −3,402 |
| Global Illumination | 162,551 | 159,498 | −3,053 |
| Reflections | 202,449 | 196,516 | −5,933 |
| Virtual Lights | 237,420 | 234,416 | −3,004 |
| Volumetric Dust | 175,053 | 172,069 | −2,984 |
| Volumetric Fog | 154,228 | 151,244 | −2,984 |
| Other 16 effects | unchanged | unchanged | 0 |

The AO/GI extraction produces a further 16,884-byte suite-wide reduction relative to the preceding spatial-only snapshot. The table reports total differences against the immediately preceding validated source baseline; it does not assign all of each per-effect delta to the latest AO/GI split alone.

### 13.4 Updated structural offenders

The following ranking is from the current architecture artifact. Compiler medians are single-run per-effect observations across the nine configured compiler targets; they are not repeated cold-cache measurements.

| Compile rank | Effect | Median ms | Preprocessed bytes | Passes | Transitive header bytes | Samples/pixel | ALU weight |
|---:|---|---:|---:|---:|---:|---:|---:|
| 1 | Adaptive Lens | 45 | 242,927 | 38 | 222,539 | 326 | 1,988 |
| 2 | Reflections | 43 | 196,516 | 4 | 264,261 | 43 | 874 |
| 3 | Ambient Occlusion | 39 | 176,293 | 9 | 260,676 | 55 | 865 |
| 4 | Virtual Lights | 34 | 234,416 | 3 | 307,644 | 22 | 565 |
| 5 | Volumetric Dust | 32 | 172,069 | 1 | 292,676 | 9 | 570 |
| 6 | Global Illumination | 32 | 159,498 | 4 | 261,660 | 33 | 687 |
| 7 | Volumetric Fog | 28 | 151,244 | 1 | 292,676 | 8 | 525 |
| 8 | Depth of Field | 26 | 137,254 | 6 | 186,541 | 39 | 759 |
| 9 | HDR | 21 | 111,849 | 11 | 163,507 | 25 | 574 |
| 10 | Color Tone | 20 | 120,332 | 1 | 159,440 | 10 | 474 |

The include-volume leaders are Virtual Lights (307,644 bytes), Volumetric Dust and Fog (292,676 each), Reflections (264,261), Global Illumination (261,660), Ambient Occlusion (260,676), Adaptive Lens (222,539), Depth of Field (186,541), Framework (169,152), and Temporal Stabilization (168,273). The pass-count ranking is unchanged: Adaptive Lens 38, Framework 14, HDR 11, Ambient Occlusion 9, Bloom 7, Depth of Field 6, Reflections/Global Illumination/Temporal Stabilization 4 each, and Virtual Lights 3.

### 13.5 Validation on the measured revision

The EchelonFX deep-validation workflow completed successfully on 2026-12-09 at commit `8f32bafb13cf9e1f4f9904787bb74ec6ed3f5d05`, run `48206455454`.

| Validation | Result |
|---|---:|
| Compiler matrix | 198 / 198 passed across 9 targets |
| Compiler warnings | 0 |
| Selector and quality/implementation permutations | 697 / 697 passed |
| Selector definitions / selector cases / quality cases | 47 / 229 / 468 |
| Stress scenarios | 31 / 31 passed (88 compiles per scenario) |
| EchelonFX source-contract checks | 4,774 passed, 0 failed |
| Include graph | 137 edges; maximum depth 3; 0 unresolved includes; 0 cycles |
| Golden compatibility gate | Pass |
| Static numerics / required-target portability / semantics | 0 critical findings / 0 violations / 0 critical defects |
| Resource-audit self-test | 39 / 39 passed |
| Declared resource budgets | 6 / 6 resolutions passed |

The baseline comparison reports `compileTimeMsTotal` improving from 3,673 ms to 2,315 ms and `compileTimeMsMedian` from 30 ms to 19 ms. This is a single hosted-run comparison and is useful as a directional compiler-side observation only; it does not establish a repeatable cold-load improvement. The static performance model retained 116 passes, 22 techniques, 774 samples per pixel in aggregate, 12,209 estimated ALU weight, and the same declared texture footprint.

The environment did not execute shaders on a physical GPU. The Linux compiler run uses real HLSL, GLSL, and SPIR-V generators; DXBC/DXIL labels are validated through the HLSL code-generation path rather than producing native D3D bytecode. Visual tolerance was skipped because no external capture pairs were provided. No GPU frame-time, actual VRAM use, ReShade live-runtime load time, or image-quality equivalence claim is made.

No effect, technique, pass, implementation, quality tier, uniform, texture, sampler, user control, setting group, preset-facing name, or shared override was removed or renamed. No pass fusion or technique bundling was attempted: this change was limited to include ownership and compiler input, and does not have physical-GPU visual-equivalence evidence for more invasive render-pipeline changes.


## 14. Consumer-specific VolumetricCore decomposition — commit 39bc7e4

This stage isolates helper implementations that are consumed by exactly one effect, while keeping shared numerical and color routines in the common VolumetricCore. The implementation bodies and public helper names were relocated intact; the three consuming effects import their focused module immediately after the shared base header.

### 14.1 Module ownership

| Module | Original helper implementations | Sole consumer |
|---|---|---|
| `EchelonFX_VolumetricDustCore.fxh` | Hash33, FBM, DomainWarp, DepthRatio, AtmosphericFade, ComputeWind, MoteFloatMotion, StepTransmittance, MidTransmittance, OpacityFromTransmittance, ApplyColorPostProcess, MoteLifecycleOpacity | Volumetric Dust |
| `EchelonFX_VolumetricFogCore.fxh` | ExtinctionTerm, AmbientColorLayered | Volumetric Fog |
| `EchelonFX_VolumetricVirtualLightsCore.fxh` | SurfaceTint | Virtual Lights |

The base retains the routines with multiple consumers, including ValueNoise3, DepthAnchoredPhase, ToneMappedLuma, SceneLumaAdapt, BrightnessGate, LightResponse, HGPhase, HGLightResponse, AmbientColor, ScatteringTint, ColorAdaptation, AtmosphericTint, DominantChroma and LocalChroma. This avoids reintroducing duplicate implementations simply to reduce include volume.

The existing regression validator now checks the original function ownership, absence of these effect-specific APIs from the base, module include guards, base-before-extension include order, and sole-consumer boundaries. It also keeps the mathematical extinction regression pinned to the Fog module, where its canonical formula now resides.

### 14.2 Structural inventory

| Metric | Previous validated revision (8f32bafb) | Current (39bc7e4) | Delta |
|---|---:|---:|---:|
| Effect files | 22 | 22 | 0 |
| EchelonFX headers | 27 | 30 | +3 |
| Techniques | 22 | 22 | 0 |
| Passes | 116 | 116 | 0 |
| Effect uniform declarations | 1,492 | 1,492 | 0 |
| Visible effect uniform declarations | 1,417 | 1,417 | 0 |
| Texture declarations / samplers | 49 / 49 | 49 / 49 | 0 / 0 |
| Parsed functions / unique signatures | 288 / 288 | 288 / 288 | 0 / 0 |
| Direct effect include directives | 104 | 107 | +3 |
| Unique transitive EchelonFX include edges | 137 | 140 | +3 |
| Transitive edge visits across effect closures | 395 | 398 | +3 |
| Maximum include depth | 3 | 3 | 0 |
| Unresolved includes / cycles | 0 / 0 | 0 / 0 | 0 / 0 |
| Raw EchelonFX source bytes | 2,880,895 | 2,884,057 | +3,162 |
| Aggregate preprocessed source bytes | 2,660,805 | 2,637,134 | **−23,671 (−0.890%)** |

The shared `EchelonFX_VolumetricCore.fxh` decreased from 33,138 bytes to 17,241 bytes (−15,897 bytes, approximately −48.0%). The three focused modules contain the relocated implementations and their contextual comments. The raw source grows slightly because it now has three explicit module boundaries; the aggregate preprocessed source falls because the effects no longer parse unrelated helper bodies.

### 14.3 Per-effect preprocessed output

| Effect | Previous bytes | Current bytes | Delta |
|---|---:|---:|---:|
| Adaptive Lens | 242,927 | 236,762 | −6,165 |
| Depth of Field | 137,254 | 131,089 | −6,165 |
| Volumetric Dust | 172,069 | 170,875 | −1,194 |
| Volumetric Fog | 151,244 | 146,490 | −4,754 |
| Virtual Lights | 234,416 | 229,023 | −5,393 |
| Other 17 effects | unchanged | unchanged | 0 |

The full 23,671-byte reduction is the sum of these five translation-unit deltas. The effects not consuming VolumetricCore are unchanged in preprocessed output.

### 14.4 Current compile-cost and structural rankings

The table ranks the latest architecture artifact by its compiler-cost composite and includes the measured structural components. Compile medians are single-run per-effect observations over the nine configured compiler targets; they are not repeated cold-cache measurements.

| Rank | Effect | Median ms | Preprocessed bytes | Passes | Header bytes | Headers | Samples/pixel | ALU weight | Loops | Loop branches |
|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 1 | Reflections | 43 | 196,516 | 4 | 264,261 | 11 | 43 | 874 | 12 | 71 |
| 2 | Adaptive Lens | 42 | 236,762 | 38 | 206,632 | 10 | 326 | 1,988 | 18 | 16 |
| 3 | Ambient Occlusion | 38 | 176,293 | 9 | 260,676 | 13 | 55 | 865 | 12 | 82 |
| 4 | Virtual Lights | 32 | 229,023 | 3 | 294,341 | 14 | 22 | 565 | 6 | 15 |
| 5 | Global Illumination | 32 | 159,498 | 4 | 261,660 | 12 | 33 | 687 | 8 | 63 |
| 6 | Volumetric Dust | 31 | 170,875 | 1 | 287,403 | 12 | 9 | 570 | 10 | 26 |
| 7 | Volumetric Fog | 28 | 146,490 | 1 | 282,436 | 12 | 8 | 525 | 10 | 18 |
| 8 | Depth of Field | 24 | 131,089 | 6 | 170,634 | 7 | 39 | 759 | 17 | 17 |
| 9 | Color Tone | 21 | 120,332 | 1 | 159,440 | 6 | 10 | 474 | 2 | 10 |
| 10 | HDR | 21 | 111,849 | 11 | 163,507 | 8 | 25 | 574 | 8 | 14 |

The current transitive include-volume leaders are Virtual Lights (294,341 bytes), Volumetric Dust (287,403), Volumetric Fog (282,436), Reflections (264,261), Global Illumination (261,660), Ambient Occlusion (260,676), Adaptive Lens (206,632), Depth of Field (170,634), Framework (169,152), and Color Tone (159,440).

The pass-count ranking remains Adaptive Lens (38), Framework (14), HDR (11), Ambient Occlusion (9), Bloom (7), Depth of Field (6), Reflections (4), Global Illumination (4), Temporal Stabilization (4), and Virtual Lights (3). Pass counts did not change in this refactor. The pass ranking is a runtime-structure indicator, not a substitute for measured GPU cost.

### 14.5 Dedicated EchelonFX validation

The dedicated deep-validation workflow completed successfully on 2026-12-09 for commit `39bc7e40087b4312b9a99d2e36a94b388b801c41`, run `48208513729`.

| Validation | Result |
|---|---:|
| Compiler matrix | 198 / 198 passed across 9 targets |
| Compiler warnings | 0 |
| Selector and quality/implementation permutations | 697 / 697 passed |
| Selector definitions / selector cases / quality cases | 47 / 229 / 468 |
| Stress scenarios | 31 / 31 passed |
| Source-contract checks | 4,790 passed, 0 failed |
| Golden compatibility | Pass |
| Include graph | 140 unique edges; depth 3; 0 unresolved includes; 0 cycles |
| Resource-audit self-test | 39 / 39 passed |
| Declared resource budgets | 6 / 6 resolutions passed |

The Harness benchmark comparison reports `compileTimeMsTotal` changing from 3,078 ms to 2,251 ms (−26.87%) and `compileTimeMsMedian` from 26 ms to 19 ms (−26.92%). These figures are a single hosted-run comparison and are directional only; they do not prove a controlled cold-load improvement. Preprocessed bytes measure compiler input after preprocessing, not generated machine-code size. Structural samples/ALU/loop metrics are source estimates, not GPU occupancy or frametime.

The generic all-groups `shader-harness` workflow remains a separate limitation. Its Linux job passed the EchelonFX source-contract and resource checks but failed the wider tree gates because the repository has no provenance manifest for that promotion gate and the environment cannot run lavapipe/vkexec for real GPU execution; the baseline sweep also reported missing expected groups. The Windows leg completed with a failure at generated catalog freshness validation (`efx_catalog: catalog is stale (a generated catalog header differs)`) after the native compiler and catalog tools built successfully. These cross-platform failures are not reported as EchelonFX shader compilation failures and were not hidden by weakening those gates.

No physical GPU execution, visual-tolerance capture comparison, live ReShade runtime load test, or user-supplied legacy `.ini` preset load was performed. No pass fusion, MRT merge, technique bundling, uniform consolidation or quality-tier change was introduced: this stage changes optional helper ownership only. The 22 effect identities, 22 techniques, 116 passes, 1,492 effect uniforms, 49 texture declarations, 49 samplers, implementation selectors, quality selections and shared Framework override contracts remain unchanged.


## 15. Scene-color helper isolation

The architecture baseline showed that Adaptive Lens and Depth of Field imported the full `EchelonFX_VolumetricCore.fxh` despite using only a small subset of its color API. Adaptive Lens uses the shared color-adaptation and dominant-chroma routines plus the shared preset resolver; Depth of Field uses the local-chroma routine and the same preset resolver. The volumetric header also contains unrelated volumetric noise, lighting, depth and scattering implementations.

The refactor moves the existing scene-color contract intact into `EchelonFX_SceneColor.fxh`: the three chroma/adaptation functions, the existing `EFX_PRESET_*` IDs and palette constants, and `EFX_ResolveColorPreset`. `EchelonFX_VolumetricCore.fxh` imports this focused header, so Volumetric Dust, Volumetric Fog and Virtual Lights continue to resolve the same helpers without duplicating implementation code. Adaptive Lens and Depth of Field replace the broad VolumetricCore include with the focused SceneColor include.

No effect, technique, pass, uniform, selector, preset ID, default, or function expression is removed or changed. The intended difference is reduced preprocessed input for Adaptive Lens and Depth of Field by excluding unrelated volumetric helper bodies. This is a source-boundary optimization, not a change to the GPU algorithms or a claim of measured frame-time improvement. CI compiler reports will provide the before/after preprocessed-byte and compile-time measurements.


## 16. Shared noise, depth-shell and optical helper isolation

The base `EchelonFX_RayTracing.fxh` needs both the interleaved-gradient noise function for its stochastic sampling path and the depth-shell predicate for its shared ray/occlusion consumers. Placing either inside the optional optical header caused unrelated effects to parse the radial light-shaft gather just to reach a shared primitive. The shell predicate is also used by AO and the volumetric march modules, so it cannot be owned by the optical-only module.

The unchanged `EFX_RT_IGN` function body now lives in the small, math-only `EchelonFX_Noise.fxh` header. Both the base ray-tracing core and the optional optical module import that one implementation; Adaptive Lens therefore receives IGN without importing the 56 KB ray-tracing base. The unchanged `EFX_RT_ShellBlocker` predicate lives in `EchelonFX_RayTracingDepth.fxh`, imported by the base ray-tracing core and by the optional optical module. AO, volumetric march, and Virtual Lights receive the predicate through the base contract. Adaptive Lens receives it through its optional optical path. The base header no longer imports the optical module; that module now contains only the radial light-shaft gather and is imported directly by Adaptive Lens.

The validator enforces one definition for each shared primitive, the base/optical import edges, and the optical module's single production consumer. The original function bodies and defaults remain unchanged.

This keeps one definition for IGN and preserves the deterministic noise function, every ray-jitter path, shell-occlusion math and radial light-shaft output. No quality selector, control, pass, technique or effect identity changes. The expected structural benefit is that AO, GI, Reflections, Volumetric Dust and Volumetric Fog no longer parse the optional optical routines; Adaptive Lens and Virtual Lights still do. CI preprocessed-byte and compile timing output will quantify the actual reduction.


## 17. Current branch baseline, measured deltas and validation

### 17.1 Current inventory and include graph

The starting snapshot for this workstream is the 21-effect tree at `71263fdc8eaf21204fc9435c00b9abf9c833e4e9`. The current measured tree is `9d83a3b083ccef39eddfcb2dac8a00d124e2890b`.

| Metric | Baseline | Current | Change |
|---|---:|---:|---:|
| Effect `.fx` files | 21 | 21 | 0 |
| Techniques | 21 | 21 | 0 |
| Passes | 115 | 115 | 0 |
| Uniform declarations | 1,493 | 1,493 | 0 |
| Visible / exposed UI uniforms | 1,421 | 1,421 | 0 |
| Texture declarations | 49 | 49 | 0 |
| Sampler declarations | 49 | 49 | 0 |
| EchelonFX headers | 33 | 38 | +5 |
| Direct effect include directives | 117 | 120 | +3 |
| Unique include graph edges | 155 | 165 | +10 |
| Transitive EchelonFX include-edge visits | 447 | 466 | +19 |
| Maximum include depth | 3 | 3 | 0 |
| Effect source bytes | 2,369,018 | 2,369,164 | +146 |
| Header source bytes | 445,873 | 451,465 | +5,592 |
| Total EchelonFX source bytes | 2,814,891 | 2,820,629 | +5,738 |
| Preprocessed output bytes (all 21 effects) | 2,578,287 | 2,566,322 | **−11,965 (−0.46%)** |
| Compiler invocations | 189 | 189 | 0 |
| Compiler warnings | 0 | 0 | 0 |

The five focused headers added in this workstream are `EchelonFX_SceneColor.fxh`, `EchelonFX_Noise.fxh`, `EchelonFX_RayTracingDepth.fxh`, `EchelonFX_RayTracingOklab.fxh`, and `EchelonFX_RayTracingReflections.fxh`. The include graph has **more** edges and visits, not fewer. The optimization is therefore not a reduction in graph cardinality; it is better ownership and less irrelevant source in consumers that do not need those helper bodies. The measured preprocessed input is 11,965 bytes lower despite the extra small headers and include declarations.

The source inventory remains stable: no effect/technique identity, public control, texture, sampler, or pass was removed. The 1,493/1,421 uniform figures are declaration/exposure inventory counts, not unique labels.

Static source-cost indicators remain 769 samples/pixel, estimated ALU weight 12,065, and a 326 maximum per-technique sample estimate. These are analysis estimates, not measurements of GPU execution, VRAM use, or frame time.

### 17.2 Per-effect preprocessed-source changes

The following translation units account for the net reduction. The remaining 13 effects are unchanged in preprocessed size relative to the baseline snapshot.

| Effect | Baseline bytes | Current bytes | Delta |
|---|---:|---:|---:|
| Adaptive Lens | 233,841 | 231,092 | −2,749 |
| Depth of Field | 141,467 | 137,715 | −3,752 |
| Ambient Occlusion | 176,617 | 174,369 | −2,248 |
| Volumetric Dust | 173,783 | 172,718 | −1,065 |
| Volumetric Fog | 149,510 | 148,445 | −1,065 |
| Virtual Lights | 232,338 | 231,267 | −1,071 |
| Global Illumination | 161,018 | 160,714 | −304 |
| Reflections | 196,036 | 196,325 | **+289** |
| Other 13 effects | unchanged | unchanged | 0 |
| **Suite total** | **2,578,287** | **2,566,322** | **−11,965** |

Reflections is a small per-effect regression (+289 preprocessed bytes): its new, consumer-specific Oklab and scene-mip modules add more include/guard overhead than the removed in-base declarations. The overall suite still improves because the other ray-tracing consumers no longer parse helper bodies that they do not call. This trade-off is recorded rather than hidden.

### 17.3 Current compile-cost and structural offenders

The ranking below is from the current compiler-profile run on an Intel Xeon Platinum 8573C host. The median is over nine target compiles for the effect. It is a same-run comparison of current hotspots, not a before/after CPU timing claim; the original baseline used a different host.

| Compile rank | Effect | Median compile ms | Preprocessed bytes | Transitive headers | Header bytes | Passes | ALU estimate |
|---:|---|---:|---:|---:|---:|---:|---:|
| 1 | Adaptive Lens | 48 | 231,092 | 13 | 197,379 | 38 | 2,010 |
| 2 | Reflections | 48 | 196,325 | 15 | 262,555 | 4 | 876 |
| 3 | Ambient Occlusion | 42 | 174,369 | 16 | 257,454 | 9 | 868 |
| 4 | Virtual Lights | 36 | 231,267 | 18 | 293,735 | 3 | 583 |
| 5 | Volumetric Dust | 36 | 172,718 | 16 | 286,355 | 1 | 582 |
| 6 | Global Illumination | 36 | 160,714 | 16 | 262,906 | 4 | 690 |
| 7 | Volumetric Fog | 32 | 148,445 | 16 | 281,388 | 1 | 536 |
| 8 | Depth of Field | 30 | 137,715 | 9 | 160,088 | 6 | 842 |
| 9 | Framework | 24 | 119,470 | 7 | 165,398 | 14 | 306 |
| 10 | Color Tone | 24 | 118,842 | 7 | 155,686 | 1 | 477 |

The largest transitive include-volume consumers are Virtual Lights (18 headers / 293,735 bytes), Volumetric Dust (16 / 286,355), Volumetric Fog (16 / 281,388), Global Illumination (16 / 262,906), Reflections (15 / 262,555), and Ambient Occlusion (16 / 257,454). Include volume alone is not sufficient to decide a split: the next refactor should be driven by function-level consumer analysis and should retain one implementation per shared API.

The pass-count ranking is:

| Pass rank | Effect | Passes | Current preprocessed bytes | Median compile ms | ALU estimate |
|---:|---|---:|---:|---:|---:|
| 1 | Adaptive Lens | 38 | 231,092 | 48 | 2,010 |
| 2 | Framework | 14 | 119,470 | 24 | 306 |
| 3 | HDR | 11 | 111,355 | 23 | 577 |
| 4 | Ambient Occlusion | 9 | 174,369 | 42 | 868 |
| 5 | Bloom | 7 | 93,681 | 20 | 574 |
| 6 | Depth of Field | 6 | 137,715 | 30 | 842 |
| 7 | Reflections | 4 | 196,325 | 48 | 876 |
| 8 | Global Illumination | 4 | 160,714 | 36 | 690 |
| 9 | Temporal Stabilization | 4 | 85,908 | 19 | 335 |
| 10 | Virtual Lights | 3 | 231,267 | 36 | 583 |

The 38-pass Adaptive Lens remains the clear pass-count outlier. No pass was removed or fused in this workstream. The blur, anamorphic, flare, temporal-history and pivot-history chains have ordering and ping-pong dependencies. A convolution rewrite or shared intermediate needs image-equivalence captures and a live ReShade runtime check before it can be called behavior-preserving.

### 17.4 Dedicated EchelonFX validation

The `echelonfx-deep-validation` workflow completed successfully for commit `9d83a3b083ccef39eddfcb2dac8a00d124e2890b`, run `48350013090`. The report run ID is `EchelonFX_20261209-163152_tr7l`.

| Validation | Result |
|---|---:|
| Effect / target compiler matrix | 189 / 189 passed across 9 targets |
| Compiler warnings | 0 |
| Selector and quality/implementation cases | 682 / 682 passed |
| Selector definitions | 45 |
| Stress scenarios | 31 / 31 passed |
| Stress compile operations | 2,604 |
| Unresolved includes | 0 |
| Include cycles | 0 |
| Duplicate function signatures | 0 |
| Critical numerical findings | 0 |
| Required-target portability violations | 0 |
| Semantic / structural critical findings | 0 |
| Regression golden | Pass |
| Static performance thresholds | Pass |
| Visual-tolerance capture comparison | Skipped — no before/after captures supplied |

The 189 compile invocations cover every effect on d3d9-sm30, d3d10-sm40, d3d11-sm41, d3d11-sm50, d3d12-sm60, d3d12-sm66, OpenGL GLSL, Vulkan GLSL, and Vulkan SPIR-V. The matrix validates the HLSL code-generation path for Direct3D targets; this run did not build a live ReShade runtime package or test a physical GPU.

### 17.5 Generic Harness limitations

The separate generic `shader-harness` workflow (run `48350012853`) remains failed. Its Linux job explicitly reports the production `EchelonFX` group as **PASS**, while the `_root` fixture group fails because its test fixtures deliberately contain broken include/resource declarations. The broader tree gates also cannot run the vendored `spirv-val` / `glslangValidator` checks or execute lavapipe/vkexec in that environment. The Windows job reaches the generated-catalog freshness checks but fails because generated LUT atlas files, a nonstandard dirt texture, and a generated catalog header are stale. These are Harness/repository-tree issues distinct from the dedicated EchelonFX production compile and validation result; they were not suppressed or allowlisted.

### 17.6 Scope and remaining work

This stage changes source ownership and import boundaries only. It preserves the 21 effects, 21 techniques, 115 passes, 1,493 uniform declarations, 1,421 exposed controls, texture/sampler inventory, selector values, quality choices, preset IDs, and Framework shared-setting behavior. The moved helper bodies are single-sourced and were not mathematically rewritten. The measured benefit is a 0.46% reduction in preprocessed translation-unit input; no controlled compile-time speedup or GPU frame-time improvement is claimed.

The include graph itself has grown from 155 to 165 unique edges, and transitive edge visits from 447 to 466, because the focused modules introduce explicit imports. This is an ownership improvement, not a smaller graph by raw edge count.

The remaining requested workstreams—unified shared settings, coupled-parameter migration, five-tier quality behavior redesign, Adaptive Lens/Framework pass fusion, cross-effect intermediate reuse, and comprehensive visual/runtime validation—are not complete. The current top structural targets remain Reflections, Virtual Lights, AO/GI and the volumetric effects for further header analysis; Adaptive Lens remains the pass-count hotspot. No user setting was merged or removed, no technique was bundled, and no pass fusion was attempted without visual-equivalence evidence.


## 18. Consumer-specific Oklab and history-bus helpers

The base ray-tracing header also contained Oklab encode/decode and interpolation even though only Global Illumination and Reflections call that family. It also held the reflection-history freshness probe used only by Global Illumination and the scene-mip freshness probe used only by Reflections.

The unchanged Oklab functions now live in `EchelonFX_RayTracingOklab.fxh`, imported only by Global Illumination and Reflections. `EFX_RT_ReflectionBusFresh` moved into the already focused `EchelonFX_RayTracingGI.fxh`; `EFX_RT_SceneMipsFresh` moved into the new `EchelonFX_RayTracingReflections.fxh`, imported only by Reflections. All three helpers retain their original frame-tag acceptance rules and source expressions.

This removes these single-consumer bodies from the base `EchelonFX_RayTracing.fxh` translation-unit input for AO, Virtual Lights, Dust and Fog. The validator enforces direct include ownership and ordering, single definitions, and unchanged Oklab matrix constants. No ray-march, temporal, color, uniform, quality, implementation, pass or technique semantics were changed.

## 19. Further consumer-scoped compile-input reduction

This section supersedes the earlier “current” measurements in sections 17.1–17.5. It records the validated source state at commit `7b36ebf5257e09abea393f66e07c1d7d32a8e55b` and deep-validation run `48360233073` (report run ID `EchelonFX_20261209-172053_6esh`).

### 19.1 Ray-tracing dependency ownership

The general ray-tracing header no longer owns resource declarations or large consumer-only implementations. The new focused modules are:

- `EchelonFX_RayTracingAOBus.fxh`: AO history, bent-normal resources, octahedral encode/decode and bus readers.
- `EchelonFX_RayTracingHiZ.fxh`: the six AO min-depth pyramid resources.
- `EchelonFX_RayTracingSceneBus.fxh`: scene-mip radiance and reflection-history resources.
- `EchelonFX_RayTracingEstimators.fxh`: AO/GI-only view-space marching, cosine sampling and environment classification.
- `EchelonFX_RayTracingSpecular.fxh`: bent-normal specular occlusion shared by GI and Reflections.
- `EchelonFX_RayTracingSpatialFilter.fxh` and `EchelonFX_RayTracingSpatialScalar.fxh`: separate RGB and scalar spatial-filter payloads.

The exponential-stride constant remains in the base ray-tracing contract because the volumetric marcher also consumes it. Moving it to the AO/GI-only module broke 95 generated Dust selector/quality cases; it was restored before the passing run. The validator now asserts both function ownership and this cross-family constant dependency.

### 19.2 Volumetric dependency ownership

The shared VolumetricCore was reduced from 10,513 to 8,062 source bytes. Unchanged helper bodies were moved to two focused modules:

- `EchelonFX_VolumetricNoiseColor.fxh`: hash, value-noise and ambient-color helpers used by Dust and Virtual Lights.
- `EchelonFX_VolumetricDepthLight.fxh`: light-response and depth-anchored phase helpers used by Dust and Fog.

The existing Dust-only, Fog-only and Virtual-Lights-only helper modules remain separate. Volumetric Dust imports both new modules; Fog imports DepthLight; Virtual Lights imports NoiseColor. All moved implementations remain single-sourced; no effect calculation or control was rewritten.

### 19.3 Measured source and preprocessor input

The previous validated checkpoint was run on a different host, so the compile-time medians are not suitable for a before/after timing comparison. The source-size comparison below uses the previous checkpoint’s preprocessed artifacts and the current checkpoint’s artifacts.

| Metric | Previous checkpoint | Current | Delta |
|---|---:|---:|---:|
| Effects | 21 | 21 | 0 |
| Headers | 38 | 47 | +9 |
| Techniques | 21 | 21 | 0 |
| Passes | 115 | 115 | 0 |
| Uniform declarations / exposed controls | 1,493 / 1,421 | 1,493 / 1,421 | 0 |
| Effect source bytes | 2,369,164 | 2,369,991 | +827 |
| Header source bytes | 451,465 | 443,583 | −7,882 |
| Total EchelonFX source bytes | 2,820,629 | 2,813,574 | −7,055 |
| Raw preprocessed bytes (all effects) | 2,566,322 | 2,542,573 | **−23,749 (−0.925%)** |
| Preprocessed bytes excluding `#line` mapping directives | 2,348,970 | 2,314,750 | **−34,220 (−1.457%)** |
| `#line` mapping-directive bytes | 217,352 | 227,823 | +10,471 |
| Compiler invocations | 189 | 189 | 0 |
| Compiler warnings | 0 | 0 | 0 |

The “preprocessed bytes excluding `#line` mapping directives” measure removes only source-location directives from the captured compiler inputs. It is a useful shader-payload comparison, not a claim about generated machine-code size or GPU execution cost. The additional header boundaries increased line-mapping metadata; raw preprocessed input still declined by 23,749 bytes.

Per-effect comparison (the non-directive payload is computed from the same preprocessed artifacts):

| Effect | Raw preprocessed delta | Shader payload delta (excluding `#line`) |
|---|---:|---:|
| Reflections | −6,728 bytes | **−8,365 bytes** |
| Virtual Lights | −5,863 bytes | **−6,193 bytes** |
| Volumetric Dust | −4,432 bytes | **−5,799 bytes** |
| Volumetric Fog | −6,566 bytes | **−7,234 bytes** |
| Ambient Occlusion | +730 bytes | **−2,193 bytes** |
| Global Illumination | +1,194 bytes | **−2,422 bytes** |
| Adaptive Lens | 0 bytes | 0 bytes |

AO and GI therefore do have smaller shader payloads, although their raw preprocessed files are slightly larger because their additional module boundaries emit more source-location metadata. The data does not support claiming a raw-file reduction for AO or GI. It does support a code-payload reduction for both. The overall suite reduction is not based on these two effects alone.

Current same-run compile hotspot profile (nine-target median, AMD EPYC 9V45 host; do not compare these medians to the prior Intel Xeon 8573C run):

| Rank | Effect | Median compile ms | Raw preprocessed bytes | Transitive headers | Passes |
|---:|---|---:|---:|---:|---:|
| 1 | Adaptive Lens | 37 | 231,092 | 13 | 38 |
| 2 | Reflections | 36 | 189,597 | 18 | 4 |
| 3 | Ambient Occlusion | 31 | 175,099 | 20 | 9 |
| 4 | Virtual Lights | 27 | 225,404 | 19 | 3 |
| 5 | Volumetric Dust | 26 | 168,286 | 18 | 1 |
| 6 | Global Illumination | 26 | 161,908 | 21 | 4 |
| 7 | Volumetric Fog | 23 | 141,879 | 17 | 1 |

These rankings identify current compile hotspots only. They are not a before/after performance result.

### 19.4 Adaptive Lens pass-chain investigation

The Adaptive Lens effect remains at 38 passes. Its pass sequence is:

1. Source generation: `AnamorphicSource`, `AnamorphicStreak`, `AnamorphicSoftness`, `ChapmanSource`.
2. Ambient-dirt source: `AmbientDirtBrightPass`.
3. Dirt diffusion: twelve ordered horizontal/vertical pairs, `AmbientDirtH1`/`AmbientDirtV1` through `AmbientDirtH12`/`AmbientDirtV12` (24 passes).
4. Flare blur: `FlarePass0`, `FlareBlurV`, `FlareBlurH`.
5. Shaft and final composition/history: `ShaftCoarse`, `ShaftTrack`, `ShaftSavePivot`, `VignetteMotionResponse`, `VignetteMotionHistory`, `AdaptiveLens`.

The twelve dirt-blur iterations are explicit ping-pong stages; the horizontal and vertical passes exchange the `EFX_AL_AlInTex` and `EFX_AL_AlOutTex` intermediates. The tracked shaft path also depends on the coarse/track/pivot sequence, and the vignette motion stages read/write temporal response/history state. These are not safe candidates for simple pass deletion or reordering.

A single-pass rewrite of the dirt chain would change the sampling pattern unless its kernel is constructed to reproduce the existing sequence. Replacing separable horizontal/vertical stages with a broad two-dimensional gather can also raise tap count and alter edge response. The tracked shaft and temporal history stages have explicit frame dependencies. No pass was fused, removed, reordered, or numerically rewritten.

The visual-diff tool is available at `Harness/scripts/visual-diff.ts` and can compare captured before/after PNGs. The current validation artifacts contain no matched Adaptive Lens image pairs, and the CI report marks `visual.tolerance` as skipped. Accordingly, the investigation is a static pass/resource dependency analysis only: **visual equivalence has not been established**. A candidate pass rewrite should remain unmerged until captures with identical scene, resolution, depth input, effect settings, quality tier, and frame-history warm-up can be compared against the unmodified chain.

### 19.5 Latest deep-validation result

Dedicated EchelonFX run: `48360233073` — **PASS**.

| Gate | Result |
|---|---:|
| Effect / target compiler matrix | 189 / 189 across 9 targets |
| Compiler warnings | 0 |
| Selector and quality/implementation permutations | 682 / 682 |
| Selector definitions | 45 |
| Quality levels exercised | 4 |
| Stress scenarios | 31 / 31 |
| Stress compile operations | 2,604 |
| Source-contract validator | 4,975 passed, 0 failed |
| Include resolution / cycles | 0 unresolved / 0 cycles |
| Duplicate function signatures | 0 |
| Critical numerical, portability and semantic findings | 0 |
| Golden regression | Pass |
| Static performance thresholds | Pass |
| Visual-tolerance comparison | Skipped — no matched captures |

The separate generic `shader-harness` workflow remains failed. Its EchelonFX source validator reports 4,975 passed and zero failed, and its standalone EchelonFX compiler checks pass. The generic Linux tree gate still fails on the unrelated `_root` harness fixtures and cannot run the unavailable `spirv-val`, `glslangValidator`, and runnable Vulkan host checks. The generic workflow result is not represented as an EchelonFX production-shader pass; the dedicated deep-validation workflow is the authoritative production-shader result.

### 19.6 Remaining scope

This workstream further reduces compile input but does not complete the broader optimization request. Shared setting consolidation, coupled-control mapping, the full five-tier quality behavior design, cross-effect intermediate reuse, any Adaptive Lens pass fusion, and visual/runtime validation remain outstanding. No quality option, preset identity, setting, effect, technique, or pass was removed as part of these changes.
