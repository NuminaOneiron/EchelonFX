# EchelonFX 20-effect audit record

This document records the five family review passes for `work/echelonfx`. Scope is the 20 requested effects plus `Shaders/EchelonFX/Core/EchelonFX_Framework.fx` and their transitive includes.

Effect-source baseline reviewed: `8c9e25c3a794013d67a4ec6b00263a8f2219781a`. Subsequent commits in this review series modify the Harness, tests, workflow and audit record; they do not change the 20 effect shader sources.

## Shared Framework and quality contract

`EchelonFX_Framework.fx` directly includes:

- `EchelonFX_Kernel.fxh`
- `EchelonFX_ChromaticAberration.fxh`
- `EchelonFX_FilmGrain.fxh`
- `EchelonFX_Motion.fxh`

The Framework does **not** directly include `EchelonFX_AdaptiveSampling.fxh`. Adaptive sampling is an effect-local dependency included directly by Volumetric Fog, Volumetric Dust, Global Illumination, Ambient Occlusion, Reflections and Virtual Lights.

The Kernel directly includes ReShade's `ReShade.fxh`, `ReShadeUI.fxh`, and `EchelonFX_Common.fxh`; Common includes `EchelonFX_Platform.fxh`, which also consumes `ReShade.fxh`. Motion includes ReShade, ReShadeUI and Common; Film Grain includes Common, Kernel and Linear HDR; Chromatic Aberration and Detail Analysis include Common. This keeps shared service dependencies explicit rather than treating effect-local sampling helpers as Framework services.

Every reviewed effect that exposes a Quality selector uses the ordered tiers `Performance`, `Balanced`, `Quality`, `Ultra`, `Global`. The shared Global path is resolved through the Framework/Kernel contract. Resolution selectors, where present, use `Full`, `Half`, `Quarter`, `Global`. Effects without an Implementation selector are identified explicitly below.

## Pass 1/5 — Cinematic Effects

### Depth of Field

- Implementation order: Fast Defocus → Foreground/Background Separated → Soft Circle of Confusion → Polygonal Bokeh → Anamorphic Bokeh → Physically-based Bokeh.
- Quality selector: Performance / Balanced / Quality / Ultra / Global.
- Direct includes: `EchelonFX_Kernel.fxh`, `EchelonFX_FASTSampling.fxh`, `EchelonFX_DepthUsable.fxh`, `EchelonFX_FilmGrain.fxh`, `EchelonFX_ChromaticAberration.fxh`, `EchelonFX_Upsampling.fxh`, `EchelonFX_SceneColor.fxh`.

### Adaptive Lens

- No effect-level `Implementation` selector is declared. The Film Grain subgroup has its own Implementation list (None, Emulsion, Energy Conservative, Digital Sensor, Gaussian Multiplicative, Rotated Perlin, Density Perlin, Simplex Gradient, Quantized Halide, Correlated Grain); Chromatic Aberration has its own Implementation list (None, RGB Shift, Radial Zoom, Spectral Dispersion, Spectral Fringe, Lens Profile).
- Quality selector: Performance / Balanced / Quality / Ultra / Global.
- Direct includes: `EchelonFX_Kernel.fxh`, `EchelonFX_LinearHDR.fxh`, `EchelonFX_Compositing.fxh`, `EchelonFX_FilmGrain.fxh`, `EchelonFX_ChromaticAberration.fxh`, `EchelonFX_SceneColor.fxh`, `EchelonFX_LightShaftCore.fxh`, `EchelonFX_DirtCatalog.fxh`.

### Volumetric Fog

- Implementation order: Distance Fog → Homogeneous Fog → Depth Band Fog → Scattered Fog.
- Quality selector: Performance / Balanced / Quality / Ultra / Global.
- Resolution selector: Full / Half / Quarter / Global.
- Direct includes: `EchelonFX_Kernel.fxh`, `EchelonFX_FASTSampling.fxh`, `EchelonFX_Upsampling.fxh`, `EchelonFX_RayTracingState.fxh`, `EchelonFX_AdaptiveSampling.fxh`, `EchelonFX_FilmGrain.fxh`, `EchelonFX_VolumetricCore.fxh`, `EchelonFX_VolumetricDepthLight.fxh`, `EchelonFX_VolumetricFogCore.fxh`, `EchelonFX_RayTracingVolumetric.fxh`, `EchelonFX_CameraProjection.fxh`, `EchelonFX_RadianceReservoir.fxh`.

### Volumetric Dust

- Implementation order: Dust Haze → Dust Motes → Haze + Motes (Composite).
- Quality selector: Performance / Balanced / Quality / Ultra / Global.
- Resolution selector: Full / Half / Quarter / Global.
- Direct includes: `EchelonFX_Kernel.fxh`, `EchelonFX_FASTSampling.fxh`, `EchelonFX_Upsampling.fxh`, `EchelonFX_RayTracingState.fxh`, `EchelonFX_AdaptiveSampling.fxh`, `EchelonFX_FilmGrain.fxh`, `EchelonFX_VolumetricCore.fxh`, `EchelonFX_VolumetricNoiseColor.fxh`, `EchelonFX_VolumetricDepthLight.fxh`, `EchelonFX_VolumetricDustCore.fxh`, `EchelonFX_RayTracingVolumetric.fxh`, `EchelonFX_CameraProjection.fxh`, `EchelonFX_RadianceReservoir.fxh`.

Shared cinematic services include depth usability, camera projection, scene color, volumetric sampling/noise, adaptive sampling, temporal motion and radiance reservoirs. Fog and Dust keep their reduced-resolution estimates reconstructed before their full-resolution composite/reservoir handoff.

## Pass 2/5 — Color Effects

### Bloom

- Implementation order: Dual-Filter Bloom → Multi-Scale Bloom → Orton Glow → HDR Highlight Bloom.
- Quality selector: Performance / Balanced / Quality / Ultra / Global.
- Direct includes: `EchelonFX_Kernel.fxh`, `EchelonFX_LinearHDR.fxh`, `EchelonFX_Compositing.fxh`, `EchelonFX_QualityScaling.fxh`, `EchelonFX_FilmGrain.fxh`, `EchelonFX_GatherKernels.fxh`, `EchelonFX_BrightPass.fxh`.

### Diffusion

- Implementation order: Black Pro-Mist → Pro-Mist / Soft FX → Vintage Film Halation → Optical Printing Glow.
- Quality selector: Performance / Balanced / Quality / Ultra / Global.
- Direct includes: `EchelonFX_Kernel.fxh`, `EchelonFX_Compositing.fxh`, `EchelonFX_QualityScaling.fxh`, `EchelonFX_FilmGrain.fxh`, `EchelonFX_GatherKernels.fxh`.

### HDR

- Implementation order: Highlight Expansion → Adaptive Normalization → Guided Range Recovery.
- Quality selector: Performance / Balanced / Quality / Ultra / Global.
- Direct includes: `EchelonFX_Kernel.fxh`, `EchelonFX_LinearHDR.fxh`, `EchelonFX_Compositing.fxh`, `EchelonFX_QualityScaling.fxh`, `EchelonFX_FilmGrain.fxh`, `EchelonFX_ExposureMetering.fxh`.

### Color Tone

- Implementation order: Off → LUT-Only → Custom Pipeline.
- Quality selector: Performance / Balanced / Quality / Ultra / Global.
- Direct includes: `EchelonFX_Kernel.fxh`, `EchelonFX_LinearHDR.fxh`, `EchelonFX_Compositing.fxh`, `EchelonFX_FilmGrain.fxh`, `EchelonFX_LUTCatalog.fxh`.

Color-family shared services use linear-HDR conversion, shared compositing, quality scaling, film-grain integration, gather kernels, exposure metering and catalog-backed LUTs. LUT catalogs are included as shader data, not fetched at runtime through a separate external dependency.
## Pass 3/5 — Lighting Effects

### Global Illumination

- Implementation order: Fast Neighborhood → Depth-Weighted Gather → Diffuse Color Bleed → Edge-Aware Clamped Gather → Multi-Scale Edge-Aware Indirect → Light-Source Emitter Gather.
- Quality selector: Performance / Balanced / Quality / Ultra / Global.
- Resolution selector: Full / Half / Quarter / Global.
- Direct includes: `EchelonFX_Kernel.fxh`, `EchelonFX_FASTSampling.fxh`, `EchelonFX_RayTracingState.fxh`, `EchelonFX_AdaptiveSampling.fxh`, `EchelonFX_Compositing.fxh`, `EchelonFX_Upsampling.fxh`, `EchelonFX_FilmGrain.fxh`, `EchelonFX_RayTracing.fxh`, `EchelonFX_CameraProjection.fxh`, `EchelonFX_RayTracingSpatial.fxh`, `EchelonFX_RayTracingAOBus.fxh`, `EchelonFX_RayTracingSceneBus.fxh`, `EchelonFX_RayTracingOklab.fxh`, `EchelonFX_RayTracingGI.fxh`, `EchelonFX_RayTracingEstimators.fxh`, `EchelonFX_RayTracingSpecular.fxh`, `EchelonFX_RayTracingTemporal.fxh`, `EchelonFX_RayTracingSpatialFilter.fxh`, `EchelonFX_RadianceReservoir.fxh`.

### Reflections

- Implementation order: Linear Trace SSR → Exponential Trace SSR → Stochastic SSR → Adaptive Thickness SSR → Glossy Blend SSR → Hi-Z Conservative SSR.
- Quality selector: Performance / Balanced / Quality / Ultra / Global.
- Resolution selector: Full / Half / Quarter / Global.
- Direct includes: `EchelonFX_Kernel.fxh`, `EchelonFX_Upsampling.fxh`, `EchelonFX_AdaptiveSampling.fxh`, `EchelonFX_FilmGrain.fxh`, `EchelonFX_RayTracing.fxh`, `EchelonFX_CameraProjection.fxh`, `EchelonFX_RayTracingSpatial.fxh`, `EchelonFX_RayTracingAOBus.fxh`, `EchelonFX_RayTracingSceneBus.fxh`, `EchelonFX_RayTracingOklab.fxh`, `EchelonFX_RayTracingReflections.fxh`, `EchelonFX_RayTracingSpecular.fxh`, `EchelonFX_RayTracingTemporal.fxh`, `EchelonFX_RadianceReservoir.fxh`.

### Ambient Occlusion

- Implementation order: Compact SSAO → Horizon-Weighted SSAO → Multi-Radius SSAO → Depth-Bilateral AO → Short-Range Contact AO → Ground-Truth GTAO → Thickness-Aware Bitmask GTAO → Solid-Angle GTAO → Multi-Layer GTAO → HBAO+.
- Quality selector: Performance / Balanced / Quality / Ultra / Global.
- Resolution selector: Full / Half / Quarter / Global.
- Direct includes: `EchelonFX_Kernel.fxh`, `EchelonFX_FASTSampling.fxh`, `EchelonFX_RayTracingState.fxh`, `EchelonFX_AdaptiveSampling.fxh`, `EchelonFX_Compositing.fxh`, `EchelonFX_Upsampling.fxh`, `EchelonFX_QualityScaling.fxh`, `EchelonFX_FilmGrain.fxh`, `EchelonFX_RayTracing.fxh`, `EchelonFX_CameraProjection.fxh`, `EchelonFX_RayTracingSpatial.fxh`, `EchelonFX_RayTracingAOBus.fxh`, `EchelonFX_RayTracingHiZ.fxh`, `EchelonFX_RayTracingEstimators.fxh`, `EchelonFX_RayTracingAO.fxh`, `EchelonFX_RayTracingTemporal.fxh`, `EchelonFX_RayTracingSpatialScalar.fxh`, `EchelonFX_RadianceReservoir.fxh`.

### Virtual Lights

- No effect-level `Implementation` selector is declared. The Ray Tracing subgroup has an Implementation list (Binary Occlusion Rays → Standard Ray Tracing (Light-Shaft Occlusion) → Volumetric Raymarching); Chromatic Aberration has its own Implementation list (None, RGB Shift, Radial Zoom, Spectral Dispersion, Spectral Fringe, Lens Profile). Light slots and volumetric controls remain separate.
- Quality selector: Performance / Balanced / Quality / Ultra / Global.
- Resolution selector: Full / Half / Quarter / Global.
- Direct includes: `EchelonFX_Kernel.fxh`, `EchelonFX_Upsampling.fxh`, `EchelonFX_RayTracingState.fxh`, `EchelonFX_AdaptiveSampling.fxh`, `EchelonFX_Compositing.fxh`, `EchelonFX_FilmGrain.fxh`, `EchelonFX_ChromaticAberration.fxh`, `EchelonFX_HighlightCore.fxh`, `EchelonFX_LightShaftCore.fxh`, `EchelonFX_VolumetricCore.fxh`, `EchelonFX_VolumetricNoiseColor.fxh`, `EchelonFX_VolumetricVirtualLightsCore.fxh`, `EchelonFX_RayTracing.fxh`, `EchelonFX_CameraProjection.fxh`, `EchelonFX_RayTracingSpatial.fxh`, `EchelonFX_Motion.fxh`, `EchelonFX_RadianceReservoir.fxh`.

Lighting-family dependencies form a shared service graph: the ray-tracing scene/AO buses, camera projection, Oklab/specular helpers, adaptive and temporal sampling, motion validity, radiance reservoirs, and shared compositing. The GI SSIL activation gate is independent of the primary GI implementation/strength path; the AO directional-shadow activation gate is independent of the AO implementation/strength path.

The Framework-off contribution fix covers all six reservoir consumers: AO, GI, Reflections, Virtual Lights, Volumetric Fog and Volumetric Dust. Their current-frame contribution passes now compute the local contribution even without the Framework publisher, while the contribution alpha remains ineligible for reservoir reuse. Their final composites start from the current contribution and only select reservoir history when the Framework is active and the stored contribution is valid.
## Pass 4/5 — Detail Effects

### Local Contrast

- Implementation order: Local Contrast → Contrast-Adaptive Detail Clamp → Noise-Aware Detail Recovery → Amplitude-Gated Contrast → Edge-Protective Kuwahara → Adaptive Block-Range Normalization → Exposure-Fusion Contrast.
- Quality selector: Performance / Balanced / Quality / Ultra / Global.
- Direct includes: `EchelonFX_Kernel.fxh`, `EchelonFX_QualityScaling.fxh`, `EchelonFX_FilmGrain.fxh`, `EchelonFX_DetailAnalysis.fxh`.

### Sharpening

- Implementation order: High-Pass Residual → Adaptive Contrast → Edge-Adaptive Amplification → Weighted Neural-Style Residual → Directional Edge Sharpening → Multi-Scale Residual → Variable-Sigma (NVGFE) → Robust Contrast Adaptive (RCAS) → Laplacian-Inspired Detail Remap.
- Quality selector: Performance / Balanced / Quality / Ultra / Global.
- Direct includes: `EchelonFX_Kernel.fxh`, `EchelonFX_QualityScaling.fxh`, `EchelonFX_FilmGrain.fxh`, `EchelonFX_DetailAnalysis.fxh`.

### Relief

- Implementation order: Directional Emboss → Smart Emboss (Contrast-Weighted) → Color-Derived Relief → Depth-Gradient Relief → Parallax Height Relief.
- Quality selector: Performance / Balanced / Quality / Ultra / Global.
- Direct includes: `EchelonFX_Kernel.fxh`, `EchelonFX_QualityScaling.fxh`, `EchelonFX_FilmGrain.fxh`.

### Clarity

- Implementation order: Blend-Curve Clarity → Midtone-Keyed Gather → Octave Punch.
- Quality selector: Performance / Balanced / Quality / Ultra / Global.
- Direct includes: `EchelonFX_Kernel.fxh`, `EchelonFX_QualityScaling.fxh`, `EchelonFX_FilmGrain.fxh`, `EchelonFX_GatherKernels.fxh`.

The Detail family shares the Kernel, quality scaling and film-grain integration. Local Contrast and Sharpening use the common Detail Analysis service; Clarity uses shared gather kernels. The Relief shader has no extra detail-analysis/gather include, keeping its specialized relief path independent.
## Pass 5/5 — Reconstruction Effects

### Spatial AA

- Implementation order: Luma Edge AA → Color Edge AA → Soft Spatial AA → Directional 8-Tap Resolve → SMAA-Style Edge Detect.
- Quality selector: Performance / Balanced / Quality / Ultra / Global.
- Direct include: `EchelonFX_Kernel.fxh`.

### Temporal Stabilization

- No `Implementation` selector is declared; the effect is a single temporal resolve pipeline with configurable history/motion validation and stabilization.
- Quality selector: Performance / Balanced / Quality / Ultra / Global.
- Direct includes: `EchelonFX_Kernel.fxh`, `EchelonFX_DepthUsable.fxh`, `EchelonFX_Neighborhood.fxh`, `EchelonFX_Motion.fxh`, `EchelonFX_RayTracingTemporal.fxh`.

### Spatial Denoiser

- Implementation order: Cross-Bilateral 5-Tap → Atrous-Inspired 9-Tap → Impulse / Firefly Clamp → Variance-Guided Adaptive Filter.
- Quality selector: Performance / Balanced / Quality / Ultra / Global.
- Direct includes: `EchelonFX_Kernel.fxh`, `EchelonFX_Neighborhood.fxh`.

### Atrous Denoiser

- Implementation order: Conservative 0.75/1.5/3 → Standard 1/2/4 → Wide 2/4/8.
- Quality selector: Performance / Balanced / Quality / Ultra / Global.
- Direct includes: `EchelonFX_Kernel.fxh`, `EchelonFX_DepthUsable.fxh`, `EchelonFX_Neighborhood.fxh`.

The Reconstruction family uses the shared Kernel, Neighborhood moments/filter helpers, usable-depth contract and Motion validity/temporal helpers. The temporal resolve is the only member without an Implementation selector; its control surface selects quality and history/motion policies instead.

## Historical validation snapshot — branch head `da779ee5` (2026-12-31)

This snapshot records the 2026-12-31 fresh-eyes re-audit at branch head `da779ee5` (not the current branch state): two texel-4 guard fixes per effect family below, the VL anchor epoch term, per-light coarse shaft validity, SpatialAA/Denoiser screenshot guards, the fetch-once and neutral-path skips, the Kuwahara sector-variance calibration, the Clarity midtone feather fix, and nine opt-in default-off upgrades - Sharpening Halo Cancellation, Clarity Detail Sigmoid, AO Albedo Bounce Compensation, Fog/Dust Multi-Scatter Energy, Fog Height Falloff, Temporal Stabilization Velocity Rejection, Bloom Karis Average, ColorTone LUT Reference White, SpatialAA Diagonal Refinement):

- The integrated shader validation compiled `6,183/6,183` selector/quality permutations across nine targets; all `2,748/2,748` required-target cases passed, with no required or informational compile failures and zero warnings.
- The integrated validator reported `6,418+ passed, 0 failed` checks across the 21 effect/framework entries; the family audits passed (Cinematic `485`, Lighting `847`, Color `271`, Detail `1,489`, Reconstruction `511`); the UI audit passed for 21 effects and 1,609 documented controls; the presentation validation passed (71 source headers, 21 main tooltips, 2 generated catalog headers).
- Regression goldens, performance thresholds (ALU weight 21,754; samples/passes unchanged at 1,283/155) and the full stress scenario set PASS against the refreshed structural golden (1,686 uniforms, 170 textures).
- These figures are validation evidence for the recorded branch snapshot, not a claim that shader image quality or real-game performance was measured. Static audits and compilation cannot substitute for in-game captures and GPU timing on target hardware.

At branch head `bc443b548a28abefa70030f9ac74ba561bcad7b7`:

- The integrated shader validation compiled `6,183/6,183` selector/quality permutations across nine targets; all `2,748/2,748` required-target cases passed, with no required or informational compile failures.
- The integrated validator reported `6,407 passed, 0 failed` checks across the 21 effect/framework entries.
- Family source audits passed: Cinematic `485`, Lighting `847`, Color `271`, Detail `1,489`, Reconstruction `511` checks. The UI audit passed for 21 effects, 1,597 visible controls and 95 radio subgroups.
- The deep-validation workflow was **not fully green**: its source-presentation inventory reported two catalog-header mismatches after the catalog-generation step. The shader-harness workflow also failed the generated-catalog freshness gate; its Vulkan chain step was skipped as a consequence, so no fresh GPU-chain pass is claimed. The Windows GPU-report verifier self-test was itself **skipped** after that earlier failure; the later enforcement step incorrectly treated the skip as a failure. A follow-up workflow change makes both GPU diagnostics run even after earlier step failures.

These figures are validation evidence for the recorded branch snapshot, not a claim that shader image quality or real-game performance was measured. Static audits and compilation cannot substitute for in-game captures and GPU timing on target hardware.

## Cross-cutting findings and validation evidence

- All 20 requested effect sources declare one production technique, and the shared Framework is reviewed as an additional dependency root.
- Direct includes are resolved from the checked-out tree; their recursive shared dependencies converge on the Kernel/Common/Platform, ReShade, Motion, Camera Projection, ray-tracing and reservoir services. The deep-validation dependency gate passed on the effect-source baseline.
- Every declared Quality selector uses the same five ordered entries: Performance, Balanced, Quality, Ultra, Global. The Implementation selector lists above progress from lower-cost/basic methods to increasingly specialized/advanced methods; effects without an Implementation selector are not given a synthetic one.
- The source audit and selector/quality compile sweep are separate checks: a successful compile permutation proves a supported configuration compiles, while the source-contract audit checks settings wiring, shared-control consumption, numerical constraints, resource contracts and UI metadata.
- The Framework-off current-contribution defect was corrected for AO, GI, Reflections, Virtual Lights, Volumetric Fog and Volumetric Dust. The final composite continues to use the current-frame contribution without a Framework publisher; reservoir reuse remains gated by Framework activity and contribution validity.
- The non-zero current-contribution GPU check is distinct from the perceptual non-black check. The contribution texture may legitimately have a small mean delta on the synthetic scene; explicit non-zero checks require a finite mean signal of at least (10^{-6}), while the principal estimator/final composite outputs retain the non-black gate.
- No blanket shader rewrites were made where the static/source-contract audit did not expose a defect. Enhancements remain opt-in or rely on existing neutral defaults; performance/resource changes must retain the zero/default no-op contract.

Completed CI evidence before the final Harness-backup and GPU-verifier amendments:
- Deep validation run `52599008640` on the effect-source baseline completed successfully, including integrated compile/regression/stress, resource budget, cross-effect texture collision, source-contract and architecture audits.
- Shader-harness run `52599008682` confirmed the six isolated Vulkan chains execute with valid pass-to-pass bindings; its only failure was the overly strict black heuristic on low-amplitude AO/Dust contribution targets. The verifier now has a separate mean-signal assertion for those two targets, and the final composite/non-black requirements remain active.
- Newer runs are required to validate the modified Harness backup implementation, this non-zero contribution verifier and the final branch snapshot. Their results are recorded in GitHub Actions and are not assumed to pass until completed.


## 2026-12-31 — Runtime-warning resolution and compile-time optimization (work/echelonfx)

Investigation of the provided ReShade runtime log (Batman Arkham Knight, D3D11/fxc backend): X4000 "use of potentially uninitialized variable" attributed to `F__EFX_Dust_CompositeCore`, `F__EFX_Fog_CompositeCore`, `F__EFX_SSGI_SmoothGatherRadiance`/`F__EFX_SSGI_ApplyDiffuseBounce`/`F__EFX_SSGI_CompositePS`, ~100 X3557/X3551 dead-loop notices in Ambient Occlusion, and extreme per-effect compile times (Reflections 580.8 s, AO 331.5 s, GI 305.3 s, Dust 125.9 s, Fog 94.7 s vs 5.8–8.2 s for the Reconstruction family).

Warning root causes and fixes:

- Source-level definite-assignment analysis of the generated HLSL (per-pass blobs via the vendored compiler's `-E` entry pruning) found **no genuine uninitialized path**: both composite cores initialize their out-parameters at entry and end in unconditional returns. The X4000 class arises from fxc's own lowering: uniform-derived guards whose bodies end in `return` (the debug dispatcher/bypass exits) are flattened, speculatively evaluating the guarded body and merging the paths into a potentially uninitialized return value — the pattern documented in JakobPCoder/ReshadeMotionEstimation#1. Fix: explicit `[branch]` on every return-bearing guard inside the flagged functions (Dust/Fog composite cores, GI composite pass; the attribute is uniform-coherent, so runtime cost is nil) and single-exit restructures of the two GI gather helpers (pre-initialized result + `[branch]`, which also implements their documented zero-strength no-extra-fetch contract).
- The dead-loop notices are the same DCE machinery viewed from the loop side: loop-carried writes that fxc removes inside inlined copies (e.g. the shadow march's `binaryOcclusion` accumulator, unread at its only call site — kept because the parameter is the pinned Tier-1 Core API's planned wiring). The dispatch consolidation below removes 2–5 inlined copies of every affected loop per compiled pass, cutting the warning multiplicities by the same factor. No loop in the suite is provably fully dead at source level (verified by flow analysis of every generated per-pass blob).

Compile-time root cause and fix:

- fxc compiles each pass as the fully inlined call tree of its entry point. The three slowest effects dispatched their estimator core once **per bail-out branch** — Reflections' `EFX_SSR_EstimatePS` held six textual call sites (five identical fallbacks), AO and GI three each — so every compiled estimate pass carried 3–6 inline copies of the full estimator pipeline (SSR estimate pass: ~105,000 generated lines after inline expansion). Measured per-pass inline volume correlates with the reported times at ~32–34.5 s per 10k lines for the RT family and ~6–11 s for the volumetric/composite family. Fix: funnel every bail-out into a single core call (gate order, gate inputs and outputs preserved; the half/quarter upsample branches merge behind one shared fallback condition). Per-pass inline volume: SSR estimate 105,382 → 22,268 lines (−78.9%), AO 45,529 → 16,554 (−63.6%), GI 41,957 → 14,620 (−65.2%); predicted fxc load time at the measured rates: Reflections ≈ 581 → 294 s, AO ≈ 332 → 238 s, GI ≈ 305 → 217 s. No pass count, technique, sample count or ALU weight changed (harness metrics identical); the Frontend compile-time metric moved +3.7% (~120 ms across 21 effects) from the added funnel structure and comments, which is unrelated to the fxc runtime cost.
- Dust/Fog/VL compile slower per line than the RT family's composite stack but hold no dispatch ladders; their remaining volume is the shared Deband/Dither/Grain kernel multiplication (e.g. `Deband_Hash12` inlined ×154), left untouched as a deep refactor with visual-regression risk out of scope for this change.

Validation: all family/contract audits pass (Lighting 847 checks, Cinematic 485, Color 271, Detail 1,508, Reconstruction 523, UI 1,609 controls/95 radio subgroups, adaptive-sampling contract 6 consumers — including the pre-existing Reflections guarded-texel-6 wiring gap this pass also repaired, requirements/tooling audits green); the offline runtime-warning audit regenerated all 21 effects clean; `harness validate` and `harness test --with-stress` PASS with the compile matrix at 687/687 per target and zero warnings; regression goldens refreshed in structural mode (metrics unchanged: 155 passes, 1,283 samples/pixel, ALU weight 21,752). fxc itself cannot execute in this Linux sandbox (DXBC needs Windows D3D), so per-effect wall-clock improvements are projected from the calibrated inline-volume model, not measured in-game.

## 2026-12-31 — Volumetric Dust redesign: foreground motes, consolidated camera response, shared-core lighting (work/echelonfx)

Task-driven rework of `EchelonFX_VolumetricDust.fx` (UI restructure, mote system redesign, control consolidation) plus the full 12-point directive re-audit for the file.

**Foreground mote regression — root cause and fix.** A numerical port of the mote march (hash lattice + density + coverage budget over a 96×54 ray grid) showed 100% of mote mass rendered behind the receiver at every depth and zero motes over near geometry: the march enters the corner of hash cell (0,0,0) (the frustum spans only a few absolute units near the camera, while the default cell is 2.0 normalized far-plane units), so every near-camera sample misses the mote centers at random interior positions. Near receivers (normalized depth 0.02) rendered 0% mote coverage. Fix: the mote cell lattice rescales with the march (`moteCellScale = marchDistance / maxDistance`, exactly 1 at full depth — the legacy lattice bit-identical), so every march crosses a similarly populated field; the coverage budget's tier floor scales with the lattice (same coverage-steps-per-cell at every depth); the wind/float advection scales with the lattice; and the mote radiance step weight normalizes to the element's own march (discrete particles each scatter a fixed amount — previously a near-camera particle rendered 20× dimmer than a far one; at full depth the two weights are identical). Simulated result: ~23% mote coverage at every receiver depth (previously 0%–24% varying), with the full-depth configuration unchanged (23.1%, 48 steps).

**Near/Far Depth Size.** The pair was gated by Atmospheric Perspective (0 default — both controls inert) and interpolated over a receiver-relative ratio. Now always active, interpolating across each march from the camera end (Near) to the far end (Far); Atmospheric Perspective keeps a real mote role as the density fade (the same `EFX_VCore_AtmosphericFade` the haze applies; 0 keeps the swarm uniform). Max Distance / Size tooltips now document the march-relative cell semantics.

**Motes as scene-lit particles.** Light Emission default 0.15 → 0.0 (opt-in self-emission; realistic dust reacts to scene light only). The scene-luminance adaptation moved from a linear multiply inside the mote light response to a single post-march visibility scaling over the element's entire additive contribution (scattered light, glints and emission) with a squared response — point particles fade deeper into the dark than the extended haze medium; 0 keeps the unadapted result exactly.

**Movement Fade (new, Dust Mote : Sprite & Lifecycle).** `EFX_Dust_Mote_MotionFade` [0–1], default 0: fades the swarm smoothly while the camera moves (cursor delta +, when published, per-pixel Framework flow — the flow fetch is kept alive by this control independently of the positioning space), masking the static attached-to-view read; 0 bypasses both samplings.

**Camera Movement Response consolidation.** The haze and mote per-element controls were removed in favor of one `EFX_Dust_CameraResponse` in the Volumetric Dust : Camera Projection subgroup (after Field of View Axis), driving both elements' positioning (each still gated by its own activity) and the USRR temporal-reuse motion gate. Note: the request named the "Volumetric Fog : Camera Projection" subgroup; the Fog effect is a separate file with its own control, so the consolidated control lives in this file's Camera Projection subgroup — the shared-camera semantic the request describes.

**UI restructure (Dust Haze).** The "Dust Haze : Noise Field" subgroup was removed: Noise Scale / Noise Strength / Cluster Strength moved into Dust Haze : Structure (after Smoke Billows); Dark Floor moved into Dust Haze : Lighting. Dust Haze : Lighting additionally gains the shared-core integrations Shadow Toe and Highlight Shoulder (the `EFX_VCore_AdvancedContrastResponse` parameters previously hardwired to 0; wired into the haze response chain, neutral at 0, off-labeled controls removed from the suite's retired list for this consumer only).

**Validator/harness lockstep.** Updated `audit-cinematic-family.py` (six pin groups: consolidated response, scaled-lattice budget, toe/shoulder wiring, defaults, structure ordering, motion-fade gating), `echelonfx_validate.py` (the same plus the toe/shoulder retired-list exception, and three pre-existing AO/GI pins broken by the prior session's estimate-ladder consolidation that this pass also repaired — the bent-normal count, the GI reconstruction fragment and the single-exit SmoothGatherRadiance form), `echelonfx-ui-contracts.json`, `EFFECT_CATALOG.md` (new/removed controls plus stale-description corrections: Threshold no longer documents brightness-modulated placement, Near/Far Size no longer documents the 1.5 default, PositionSpace documents the shared response). Goldens refreshed in structural mode (1,687 uniforms; ALU weight 21,752 → 21,776; passes/samples unchanged at 155/1,283).

Validation state: all 12 Python validators green (echelonfx_validate 6,421 checks; cinematic 485; UI 1,610 controls / 94 radio subgroups; presentation 1,610 documented controls; requirements, adaptive-sampling, resource, uninit-return, lighting/color/detail/reconstruction families); audit self-tests pass; the runtime-warning audit is clean for the edited file; `harness validate` and `harness test --with-stress` PASS with the compile matrix at 687/687 per target and zero warnings. The foreground/coverage claims are simulation-verified against the ported march math; per-particle brightness at partial depth is a deliberate behavior change of the redesign (fixed per-particle energy), identical at full depth. As always, static audits and compilation cannot substitute for in-game captures on target hardware.

## 2026-12-31 — Volumetric Dust: Motion Vectors framework, sprite atlas + normals, depth/light-aware haze (work/echelonfx)

Task-driven rework of `EchelonFX_VolumetricDust.fx` (motion-vector integration, sprite artifacts, haze noise field) plus the full 12-point directive re-audit for the file and its dependencies. The content of `echelonfx-work-branch-e28d384b.bundle` was verified present (`e28d384b` is an ancestor of the branch head).

**Motion Vectors framework (mirrors Ambient Occlusion / Global Illumination).** A new "Motion Vectors" group sits after Adaptive Sampling in the shared tail: `EFX_Dust_OverrideMotion` (default off), `EFX_Dust_MotionConfidence` (0.5), `EFX_Dust_HistoryWeight` (0.85), `EFX_Dust_HistoryClamp` (Padded Range / Variance Moments / YCoCg Variance), `EFX_Dust_AdaptiveFeedback`, `EFX_Dust_MotionDecay` and `EFX_Dust_HistorySharpening` (all 0). The consumer-side Confidence Threshold (`OverrideMotion ? MotionConfidence : -1.0`) gates the single trusted flow sample the haze positioning, the mote lattice and the Movement Fade consume. The source-relative dust contribution is reprojected in the full-resolution layer pass through the shared `EFX_RT_TemporalHistory` chain (frame-tag validation, in-frame reprojection, relative-depth rejection of the four history taps, frame-time-normalized History Weight scaled by the shared Camera Movement Response) and stored by a new seventh pass `DustHistoryStore` through `EFX_RT_TemporalStoreClamp` into `EchelonFX_Dust_History` (full-resolution RGBA16F, unpooled; RGB clamped contribution, A exact frame tag). The AO tag-poisoning contract is preserved: diagnostic views, non-Normal blends, local Grain/DD post-processing, bypassed marches and zero-contribution texels are tagged negative so the next frame restarts from its own estimate. Without a published motion provider the shared chain rejects every history before its first fetch and the store skips the clamp, so the Framework-off output is bit-identical to the previous build.

**Movement Fade × Camera Movement Response; movement- and light-driven spawning.** Movement Fade now scales with the consolidated Camera Movement Response (a zero response bypasses the movement samplings for the fade exactly as it does for positioning; at the default response 1 the fade is unchanged). Two opt-in controls join Dust Mote : Sprite & Lifecycle: `Movement Spawn` advects the mote hash lattice along the trusted camera flow through the shared `EFX_Spatial_MotionAnchorOffset` (direction and speed, depth-proportional), so fresh cells stream into view while the camera moves instead of the swarm staying fixed to the screen; `Light-Weighted Spawn` biases the per-cell occupancy by the pixel's mote brightness gate (bright regions spawn more, dark fewer; neutral at gate 0.35) weighted toward the near march depth. The default occupancy stays volume-stable and light-independent (the bias enters through a dedicated parameter and is exactly 0 at control 0).

**Sprite artifacts — root causes and fixes.** The previous atlas held soft blobs covering ~60% of each 64×64 tile with noisy low-alpha halos, so the procedural falloff zone (normalized distance 0.58–1) sampled the sprite's empty margin and the particle's visible edge became the sprite's noisy silhouette (grain and "fine holes"); the sampler also had no footprint handling, so sub-pixel sprites aliased. Fixes: (1) `qa/plugins/tools/reshade-shader-harness/scripts/generate-echelonfx-dust-mote-atlas.py` regenerates `EFX_DustMoteSet.png` as smooth, hole-free grains (solid core to 45% of the rim radius, monotone smoothstep rim, ≤6% three-harmonic silhouette variation, warm albedo with soft sphere shading; mean coverage 0.835 weighted by the particle falloff, baked as `EFX_DUST_SPRITE_MEAN_COVERAGE`) with a provenance JSON; `--check` compares decoded pixels so the harness PNG re-encode stays valid, and it runs in the deep-validation workflow and both local CI runners. (2) Analytic footprint softening blends the sampled alpha toward the mean coverage as the lattice cell shrinks below six pixels, carrying the sprite's energy without sub-pixel noise. (3) `EFX_DustMoteNormalSet.png` (hemisphere dome normals, same tile layout) drives the opt-in `Sprite Relief` control: the tangent-space normal, rotated into view axes by the particle's sprite frame, shades the sprite albedo against the screen-space light direction with a dome fallback under even lighting.

**Haze noise field and lighting.** Shadow Toe and Highlight Shoulder were removed; the shared advanced response chain is hardwired neutral for the haze again. `Distance Attenuation` (Dust Haze : Lighting) ports the Global Illumination Oklab distance attenuation onto the scalar, pre-palette haze radiance — the lightness divisor `1 + (coeff − 1)·t` with `coeff = 1 + 29·control^8`, applied as the cubed divisor on linear radiance (exact for a neutral payload), driven by the step's share of the reference march depth; neutral at 0. `Light-Shaft Structure` (Dust Haze : Structure) is the lighting-aware placement of the noise field: the haze sample domain is drawn toward the screen-space light direction (the source luminance gradient, one hoisted four-fetch estimate shared with Sprite Relief) with a pull that grows along the march depth, so the field structure streaks toward illuminated regions instead of reading as a screen-fixed veil. Evaluation recorded: Virtual Lights' "Depth Perception" (a light's depth-band attenuation about its own Z plane) does not transfer to the haze — the haze has no reference plane, its march is already receiver-relative and Atmospheric Perspective supplies the depth fade.

**Validator/harness lockstep.** `audit-cinematic-family.py` (toe/shoulder retirement, motion-consumer gating, spawn-bias and occupancy contract, sprite atlas/normal pins, pass list and resource lifetimes incl. `EchelonFX_Dust_History` (2–6) and `EFX_Dust_MoteNormalTex` (2–2), Motion Vectors consumer chain, atlas provenance/generator presence), `echelonfx_validate.py` (retired toe/shoulder, Distance Attenuation contract, Motion Vectors layout and consumer chain, Movement Fade scaling, temporal module consumer set), `audit-effects-requirements.py` (Dust gains the Motion override), `echelonfx-ui-contracts.json`, `EFFECT_CATALOG.md` (hand-maintained; intro paragraph now documents the Dust Motion Vectors consumer group), `effect-catalog.json` (consumer integration, private texture, notes), `resource-policy.json` (two new textures; budgets +15.8 MiB + 0.25 MiB at 1080p → Dust 58.85/64 MiB, raised proportionally at every resolution), `png-optimization-manifest.json` (harness optimizer re-encode of both atlases).

Validation state: all 12 Python validators green (echelonfx_validate 6,446 checks; cinematic 491; UI 1,620 controls / 94 radio subgroups; presentation 1,620 documented controls; requirements, adaptive-sampling, resource, uninit-return, lighting 847 / color 271 / detail 1,508 / reconstruction 523 families), audit self-tests pass, bun hygiene audits unchanged (informational only), the runtime-warning audit is clean for the edited file, and `harness validate` + `harness test --with-stress` PASS with the compile matrix at 687/687 per target and zero warnings. Goldens refreshed in structural mode: 1,697 uniforms (+12 −2), 172 textures, 156 passes (+`DustHistoryStore`), 1,294 samples/pixel (+11: the store pass's contribution read, publication probe and nine-tap clamp), ALU weight 21,776 → 21,898. fxc cannot execute in this Linux sandbox and no in-game capture was available, so the artifact fixes and the temporal stabilization are verified by construction, numerically (attenuation curve, spawn bias range, footprint curve, relief shading range, atlas profile monotonicity) and by the compile matrix — not by measured image output.

## 2026-12-31 — Twelve-effect directive pass: Cinematic, Color and Lighting families (work/echelonfx)

Re-audit of DepthOfField, AdaptiveLens, VolumetricFog, VolumetricDust, Bloom, Diffusion, HDR, ColorTone, GlobalIllumination, Reflections, AmbientOcclusion and VirtualLights against the 12-point directive, with the Framework and the Core include closure accounted for. The content of `echelonfx-work-branch-5ed3a5f2.bundle` was verified present (`origin/work/echelonfx` = `5ed3a5f2`).

**Survey method.** A static sweep over the 12 effects enumerated every uniform referenced only at its declaration (only the inert `ui_type = "radio"` section labels), every tooltip line wider than the suite's column budget (none; the only unlabeled uniforms are hidden source uniforms), numeric-hazard patterns (unguarded `pow`, `normalize`, `rcp` and division by a variable) and duplicated fetch expressions per function. Every flagged expression was read in context: all are floored, clamped, constant-bounded or branch-separated (Adaptive Lens ghost exponents `exp2(·) ≥ 1` with `distLen2 ≥ 1e-7`, guarded sinc and normalization sums; HDR `lumaC ≥ 1e-5`, `mxAvg ≥ 1e-3`; Reflections constant fade range and Bayer divisor). No defect was found in the hazard class, so none was invented.

**Volumetric Fog — Motion Vectors consumer framework (architecture consistency).** The Fog was the last volumetric consumer without the group the rest of the RT/volumetric family shares. It now mirrors Volumetric Dust, Ambient Occlusion and Global Illumination exactly: a "Motion Vectors" group after Adaptive Sampling (`OverrideMotion` default off, `MotionConfidence` 0.5, `HistoryWeight` 0.85, `HistoryClamp` Padded Range / Variance Moments / YCoCg, `AdaptiveFeedback`, `MotionDecay`, `HistorySharpening` at 0); the consumer-side Confidence Threshold gates the single trusted flow sample the noise positioning consumes; the source-relative fog contribution is reprojected in the layer pass through `EFX_RT_TemporalHistory` (receiver depth and frame-tag validation, History Weight scaled by the shared Camera Movement Response) and stored by a new seventh pass `FogHistoryStore` through `EFX_RT_TemporalStoreClamp` into `EchelonFX_Fog_History` (full-resolution RGBA16F, unpooled) with the AO tag-poisoning contract. The composite core and its full-resolution wrapper publish the resolved receiver depth (-1 on bypass) and the raw motion sample (negative validity = not fetched) so the layer pass never re-samples depth; the coarse Half/Quarter reconstruction path fetches the flow once, only when the chain can consume it. Without a published motion provider the chain rejects every history before its first fetch and the store skips the clamp, so Framework-off output is bit-identical. Resource policy: +15.8 MiB at 1080p → Fog 58.35/64 MiB, budgets raised proportionally at every resolution.

**Bloom — Spectral Spread (opt-in lens dispersion).** `EFX_Bloom_SpectralSpread` [0–1], default 0, in Bloom : Glow Body after Bloom Curve Spread: the blue glow leans toward the wider pooled scales and the red glow toward the tighter ones. The Gaussian scale weights are evaluated per channel through a new normalized `EFX_Bloom_ScaleWeights`, so the Multi-Scale and HDR Highlight recombinations and Orton Glow's wide/tight mix pay no extra samples; Dual-Filter opts into the third-scale pass and reads the two neighboring levels only while the control is above zero. Equal weights reproduce the wavelength-uniform result exactly.

**Reviewed and deliberately left unchanged.** Diffusion's `Enable Halation` + `Halation Strength 0` pair is a documented double gate (the toggle skips the stage, the strength scales it) and its defaults were preserved. Depth of Field already carries optical (cat's-eye) vignetting, spherical aberration, and physical / polygonal / anamorphic bokeh families, so no bokeh upgrade was added. Compile volume of the volumetric composites remains the one deferred performance item: the Dust and Fog layer passes each inline ~32k lines under fxc, of which ~18k is the shared Deband/Dither and Film Grain kernels duplicated at the early-exit sites (Dust core: `EFX_Kernel_DebandDither` ×3, `EFX_CompositeMasked` ×2) and the single 7k-line grain dispatch; consolidating the exits would cut roughly a fifth of the volume but restructures the debug paths of two shipping composites, so it stays recorded rather than attempted here.

**Lockstep.** `audit-cinematic-family.py` (Fog pass list, `EchelonFX_Fog_History` lifetime 2–6, motion-consumer gating, history chain, resource notes), `echelonfx_validate.py` (Fog composite-body call forms, temporal module consumer set, Fog Motion Vectors layout and chain), `audit-color-family.py` (Spectral Spread contract), `audit-effects-requirements.py` (Fog gains the Motion override), `echelonfx-ui-contracts.json`, `EFFECT_CATALOG.md` (intro paragraph now groups Fog with the other Motion Vectors consumers; Fog Motion Vectors and Bloom Spectral Spread entries), `effect-catalog.json` (Fog consumer integration, private texture, notes), `resource-policy.json`.

Validation state: all 12 Python validators green (echelonfx_validate 6,462 checks; cinematic 494; color 272; UI 1,628 controls / 94 radio subgroups; presentation 1,628 documented controls; requirements 1,069 tooltips; adaptive-sampling, resource, uninit-return, lighting 847 / detail 1,508 / reconstruction 523 families), audit self-tests pass, runtime-warning audits clean for both edited effects, `harness validate` and `harness test --with-stress` PASS with the compile matrix at 687/687 per target and zero warnings. Goldens refreshed in structural mode: 1,705 uniforms (+7 Fog, +1 Bloom), 173 textures (+`EchelonFX_Fog_History`), 157 passes (+`FogHistoryStore`), 1,304 samples/pixel (+10: the Fog store pass's contribution read, publication probe, meta probe and nine-tap clamp), ALU weight 21,898 → 21,979. fxc cannot execute in this sandbox and no in-game capture was available; the new chains are verified by construction, compilation and the static contracts, not by measured image output.

## 2026-12-31 — Twelve-effect directive pass 2: shared bokeh controls across every implementation, single-exit composites (work/echelonfx)

Second pass over the same twelve effects with the directive narrowed to additive, opt-in, zero-disables upgrades. `origin/work/echelonfx` = `5ed3a5f2` (the bundle content) was re-verified in the repository; the first pass (`e5f89f18`) is the local parent of this pass.

**Shared settings across implementations (coverage scan).** A lexical scan enumerated, for every effect with an Implementation selector, each uniform whose references never execute under some implementation: references are attributed through the chain of enclosing `Implementation == k` / `!= k` conditionals, a call-graph fixpoint assigns helper bodies to the implementations that can reach them, and the declaration annotation is excluded. The findings were read one by one. Depth of Field was the one effect whose tooltips promised more than the code delivered: Optical Vignette (cat's-eye edge darkening) and Spherical Aberration were consumed by the polygon bokeh only, while both tooltips described them as aperture properties. Both now apply to every implementation's bokeh gather: the circle and anamorphic ring ladders weight each ring by its radius fraction through the same `EFX_DOF_FieldVignette` pair the polygon path uses, and the new `EFX_DOF_SphericalAberrationScale` scales the outer rings' spatial offset (circle) or weight (anamorphic) by the sign of the aberration. At 0 both helpers return exactly 1.0 and the ladders are bit-identical to the previous form; the tooltips and `EFFECT_CATALOG.md` now state the every-implementation scope. The remaining scoped controls are documented in their tooltips and left as designed: Depth of Field's `CARadialPower`, `CAStreakAxis`, `Anamorphic*`, `BladeCurvature`, `BokehRotation`, `BokehShape` and `UseFASTCircleSampling` name the implementation they shape; Volumetric Fog's `EdgeProtection` belongs to the height fog, not Distance Fog; Global Illumination's `SoftKnee` and `EmitterThreshold` classify emitters; Color Tone's "Off" implementation consumes nothing by definition.

**Performance — single-exit composites (compile volume, identical output).** fxc inlines every textual call site, so each early exit of a composite duplicates the Debanding & Dithering kernel, the masked compositor and the debug compositor for that pass. Five composites were restructured so the bypasses skip the kernel body and share the single Debanding & Dithering stage and debug compositor of the full path; per-pass inlined-line counts (recursive call-site expansion of the generated HLSL):

| Pass | Before | After | Change |
| --- | --- | --- | --- |
| VolumetricDust layer | 31,833 | 27,486 | −13.7% |
| VolumetricFog layer | 32,675 | 28,331 | −13.3% |
| DepthOfField `Composite` | 25,558 | 16,556 | −35.3% |
| Bloom `Composite` | 20,026 | 15,734 | −21.4% |
| Diffusion `Composite` | 20,493 | 16,200 | −20.9% |

Output identity rests on two Core identities: `EFX_CompositeMasked(src, src, blend, opacity, 0, 0)` returns its source unchanged (the zero region short-circuits before any blend), and `EFX_Kernel_DebandDitherScoped(…, 1.0)` equals the unscoped kernel. In the merged form the layer starts out as the source, the composited output as the source and the effect presence as zero, so the scoped local Debanding & Dithering stage is a no-op on normal output (scope 0, no sampler work) while the shared diagnostic previews still run from the stage's override-off branch exactly as the removed exits ran them; the bypasses' debug tint (Depth of Field: magenta on unusable depth) is carried by the hoisted debug argument. The depth diagnostics that returned an explicit unavailable marker keep that line. Each `[branch]` body has pre-initialized results, so the fxc X4000 lowering class (memory of the runtime-warning pass) does not apply.

**Harness.** The cinematic and color audits and `echelonfx_validate.py` now pin the single-exit contract (one lazy Debanding & Dithering state, no per-bypass `EFX_FW4DD` resolver or duplicate masked compositor, hoisted zero presence) and accept both the early-return and the single-exit forms where an effect still uses the former. The color audit's check list was diffed against the previous head: the only change is the one-for-one swap of the bypass-block check for the single-exit check. The lighting audit's self-test 59 had been failing since `e28d384b` tightened the gather-smoothness checker to the single-exit form without updating its fixture; the fixture now mirrors the shader (64/64).

**Reviewed and left unchanged.** Color Tone's second `EFX_ColorTone_ToneMapStage` call is a diagnostic-only recompute and its two `ApplyLUT` calls are the implementation-dependent LUT placement; Adaptive Lens's two `EFX_AL_DirtFetch` calls read different textures. The volumetric layer passes still inline the Deband/Dither kernel twice and the film-grain dispatch once more than a frame needs (~7k lines each); removing those needs a deeper control-flow rewrite of the debug dispatcher and stays recorded. The png manifest `--check` mismatch reported in the previous pass is unchanged (cached entries are never re-verified by that optional tool; the harness gate `efx_catalog --check` is in sync).

Validation state: all 12 Python validators green (echelonfx_validate 6,463 checks; cinematic 494; color 272; lighting 847 and its self-test 64/64; UI 1,628 controls / 94 radio subgroups; presentation 1,628 documented controls; requirements 1,069 tooltips; adaptive-sampling, resource, uninit-return, detail 1,508, reconstruction 523), all audit self-tests pass, runtime-warning audits clean for the five edited effects, `efx_catalog --check` in sync, `harness validate` PASS and `harness test --with-stress` PASS (6,183/6,183 permutations across 9 targets, 0 warnings). Goldens refreshed in structural mode: counts unchanged at 1,705 uniforms / 173 textures / 157 passes / 1,304 samples per pixel; ALU weight 21,979 → 21,980 (the ring-ladder vignette and aberration scaling). fxc cannot execute in this sandbox and no in-game capture was available; the restructures are verified by compilation, the static contracts and the identities above, not by measured image output.

## 2026-12-31 — Twenty-effect directive pass: single-site Debanding & Dithering suite-wide, single-exit Detail composites (work/echelonfx)

Directive expanded to all twenty effects (the Cinematic, Color and Lighting families plus the Detail and Reconstruction families), with the Framework and the Core include closure accounted for. Repository state: `origin/work/echelonfx` = `5ed3a5f2`; local `e5f89f18` and `eab95023` (the two prior passes, delivered as bundles) are the parents of this pass.

**The suite's last structural compile-volume item, resolved.** fxc inlines every textual call site, and the shared Debanding & Dithering stage still existed in two forms: the Reconstruction family's single-site form (one scoped call, scope 0 = exact no-op) and the older two-branch form everywhere else (`if (OverrideDD) Scoped(...) else if (diagnostic window) plain kernel`) — plus, in the Detail family, a third copy inside the Strength-0 bypass. The measured anatomy per composite: one plain kernel site = 2,692 inlined lines, the scoped wrapper = 2,720, each debug-compositor site = 448, the single grain dispatch = 6,958. The two-branch stage also has a runtime cost: without `[branch]`, fxc flattens it, so both arms were speculatively evaluated on every composite pixel — the single-site form evaluates the kernel once.

All sixteen non-Reconstruction composites now use one scoped call whose scope expression preserves each effect's exact previous semantics: Override ON applies the local systems inside the effect's active contribution region; the shared diagnostic views preview at full scope (`ddPreview ? 1.0`), which for Depth of Field, Adaptive Lens, Volumetric Dust and Volumetric Fog is also the override-ON window behavior those effects already had; Override OFF normal output passes through at scope exactly 0 (the scoped kernel returns the composite before any sampler work) and inherits the Framework's full-screen pass. The four Detail composites additionally received the single-exit treatment (the recipe the Depth of Field, Bloom, Diffusion, Dust and Fog composites received in the previous pass): the Strength-0 bypass no longer returns; the kernel body is skipped through `[branch]` on the hoisted bypass flag, and the bypass shares the one Debanding & Dithering stage (its ungated full-frame preview is preserved by the `OverrideDD && !bypass` guard in the scope expression) and the one debug compositor. Per-pass inlined lines (recursive call-site expansion of the generated HLSL):

| Pass | Before | After | Change |
| --- | --- | --- | --- |
| LocalContrast composite | 19,923 | 14,030 | −29.6% |
| Sharpening composite | 20,136 | 14,243 | −29.3% |
| Relief composite | 20,095 | 14,200 | −29.3% |
| Clarity composite | 19,211 | 13,316 | −30.7% |
| DepthOfField composite | 16,556 | 13,837 | −16.4% |
| AdaptiveLens composite | 18,803 | 16,087 | −14.4% |
| Bloom composite | 15,734 | 13,023 | −17.2% |
| Diffusion composite | 16,200 | 13,489 | −16.7% |
| HDR composite | 16,551 | 13,840 | −16.4% |
| ColorTone composite | 25,810 | 23,099 | −10.5% |
| AmbientOcclusion layer | 16,814 | 14,103 | −16.1% |
| GlobalIllumination layer | 16,196 | 13,485 | −16.7% |
| Reflections layer | 17,544 | 14,833 | −15.5% |
| VirtualLights layer | 30,313 | 27,602 | −8.9% |
| VolumetricDust layer | 27,486 | 24,770 | −9.9% |
| VolumetricFog layer | 28,331 | 25,615 | −9.6% |
| **Total (16 passes)** | **308,968** | **263,819** | **−14.6%** |

Output identity rests on the two Core identities (`EFX_Kernel_DebandDitherScoped(…, 1.0)` equals the unscoped kernel; scope 0 returns the composite before any sampler work) and on the scope expressions reproducing each of the four override/diagnostic quadrants exactly as the removed branches did; every `[branch]` body has pre-initialized results, so the fxc X4000 lowering class does not apply.

**Color Tone.** The Tonemap Response diagnostic (view 7) intentionally evaluates the tonemap operator standalone (independently of the selected implementation, so it cannot reuse the main path's implementation-gated value); its plain `if` guard let fxc flatten and speculatively evaluate the full tonemap stage on every normal-frame pixel. The guard now carries `[branch]` — the suite's established form for return-bearing uniform guards — removing that work from non-diagnostic frames without changing any output.

**Detail and Reconstruction families — analysis.** All eight newly in-scope effects were read in full against the directive. Coverage scan (lexical implementation-conditional attribution plus call-graph fixpoint, now also handling OR-joined selector comparisons, which previously intersected where the shader unions): every control that does not reach every implementation is documented in its tooltip — Sharpening's RCAS ignores the shared limiters "bounded by construction", Subpixel Accuracy is SMAA-Style-only, Diagonal Refinement Directional-only, Robust Depth Agreement Impulse-Clamp-only, Relief's Halo Guard/Light Elevation/Lighting Angle splits, Clarity's sigmoid exemption for Blend-Curve, and the inert radio headers. No genuine coverage gap was found, so none was invented. The static survey over all twenty effects found no unused uniforms beyond the inert headers and no unguarded numeric hazards (every flagged `pow`/`normalize`/`rcp`/division was read in context: floored, clamped or branch-separated). Implementation ordering and the stable-ID maps (basic → advanced through the Quality tiers with Global trailing) verified for all selectors; the dead-function, include-hygiene, unused-asset and UI-annotation audits are clean.

**Harness.** The cinematic, color and detail audits and `echelonfx_validate.py` now pin the single-site contract (one `ddPreview` const, one scope expression combining the region/presence product with the preview term, no unscoped kernel call, one debug compositor in the Detail composites); the detail audit's check list was diffed against the previous head to confirm the one-for-one pin swaps (plus the new explicit-branch check). Two determinism fixes: the detail audit's per-category checks emitted in hash order (a plain `set` iterates per-process); the `efx_catalog --check` scratch directory `.efx_catalog_check/` (LUT tile verification) is now gitignored so `git status` stays clean after runs.

**Reviewed and left unchanged.** The remaining duplicated inline sites are deliberate: the inactive-bypass DD previews in Virtual Lights (override-off gated) and Volumetric Dust/Fog (ungated, matching their stage's full-frame preview rule) each keep one plain-DD site; the 6,958-line film-grain dispatch is already a single call site whose size is the Core dispatcher's own; Color Tone's two `ApplyLUT` sites are the implementation-dependent LUT placement. A possible future sweep: `[branch]` on the remaining heavy diagnostic-view returns (Temporal Stabilization's view 9 fetches its history texels speculatively under flattening).

Validation state: all 12 Python validators green (echelonfx_validate 6,463 checks; cinematic 494; color 272; detail 1,511; lighting 847; reconstruction 523; UI 1,628 controls / 94 radio subgroups; presentation 1,628 documented controls; requirements 1,069 tooltips; adaptive-sampling, resource, uninit-return), all audit self-tests pass, runtime-warning audits clean on all sixteen edited effects, dead-function/include/asset/UI-annotation audits clean, `efx_catalog --check` in sync, `harness validate` and `harness test --with-stress` PASS. fxc cannot execute in this sandbox and no in-game capture was available; the restructures are verified by compilation, the static contracts and the identities above, not by measured image output.

## 2027-01-01 — Twenty-effect directive pass 2: the volumetric and Virtual Lights composites complete the single-exit consolidation (work/echelonfx)

Second pass over the full twenty-effect directive. Repository state: `origin/work/echelonfx` = `5ed3a5f2`; the three local commits from the prior passes (`e5f89f18`, `eab95023`, `8294892e`, delivered as bundles) are this pass's parents.

**The last early-exit composites, consolidated.** After the previous pass every composite resolved its Debanding & Dithering through one scoped call, but three still carried an early-return bypass with its own plain-kernel preview and debug-compositor site — the Volumetric Dust and Volumetric Fog composite cores (`!usable depth || not configured`) and the Virtual Lights inactive-effect bypass (`!effectActive`). All three now use the single-exit form: the bypass skips the kernel body through `[branch]` on a hoisted flag, and the bypass shares the full path's one Debanding & Dithering stage and one debug compositor. The exactness argument per effect:

- **Dust / Fog**: the out-parameter contracts are preserved by construction (`dustDepthOut`/`fogDepthOut` keep their −1 publish and `motionOut` its unfetched sentinel — the pre-initialized publishes that the layer pass's motion-compensated history requires on a zero-contribution frame); the constant black returns for the effect-specific diagnostic windows stay as cheap constant guards ahead of the body (Fog keeps its view-6 exemption — Fog Amount passes through to the shared tail and keeps the magenta depth-unusable signal, exactly as the removed exit did); the ungated bypass previews match the stage's `ddPreview ? 1.0` scope term bit-for-bit (`EFX_Kernel_DebandDitherScoped(…, 1.0)` equals the plain kernel); the hoisted zero presence makes the scoped stage a no-op on normal bypass output in both override states; and the magenta depth-unusable tint rides the shared tail's diagnostic argument (`(bypass && !usable) ? magenta : 0`). The half/quarter estimate callers share the core, so their behavior is identical by construction — including the `physicalOnly` early return, which stays inside the body.
- **Virtual Lights**: only the inactive bypass merged. The unusable-depth and out-of-region exits stay inside the body as their own early returns — they publish `compositeDepth` (the sampled depth) and their own magenta diagnostic, and merging them would have changed what the layer pass receives on unusable-depth frames. The removed exit's override-off preview is reproduced exactly by the stage's override-off `ddPreview` term (and under the override the hoisted zero light presence keeps the scoped stage a no-op — a local override never processes a zero-contribution frame); `compositeDepth` keeps its neutral 1.0 publish on the inactive path, as before.

Measured per-pass inlined lines (recursive call-site expansion; every pass that inlines the shared core):

| Pass | Before | After | Change |
| --- | --- | --- | --- |
| VolumetricDust layer | 24,770 | 21,548 | −3,222 |
| VolumetricDust estimate half / quarter (each) | 23,779 | 20,557 | −3,222 |
| VolumetricFog layer | 25,615 | 22,393 | −3,222 |
| VolumetricFog estimate half / quarter (each) | 22,455 | 19,233 | −3,222 |
| VirtualLights layer | 27,602 | 24,417 | −3,185 |
| **Total (7 inlining passes)** | **170,475** | **148,088** | **−13.1%** |

With this, every composite in the suite resolves Debanding & Dithering, the debug compositor and (where present) the masked compositor through exactly one inline site per pass; the only remaining duplicated inline sites in the suite are the single-site-per-purpose ones (the Core grain dispatcher's 6,958 lines at its one call site, and Color Tone's implementation-dependent LUT placement pair).

**Verified and left unchanged.** The bilateral-upsample pairs in the Ambient Occlusion and Global Illumination estimate passes (flagged by the textual duplicate scan) are the Half vs Quarter resolution arms of a uniform selector — different samplers, not duplication. The `EFX_Kernel_FilmGrainDelta` dispatch remains one call site per effect whose size is the Core dispatcher's own.

**Harness.** Fourteen pinned fragments across `echelonfx_validate.py`, `audit-cinematic-family.py` and `audit-lighting-family.py` were re-pinned to the single-exit form (the re-indented bodies moved eight pinned strings by four spaces; the VL compositor-count pin went 4 → 3; the two inactive-bypass pins became the single-exit contract: hoisted bypass flag, `[branch]` wrap, hoisted zero presence, no `finalOff` kernel). The lighting audit's check list was diffed against the previous head and is byte-identical — pure re-pins, no checks added or removed. The stale two-branch Debanding & Dithering contract comments above the three stages were removed (superseded by the single-site comment) and the single-site comments' indentation normalized.

Validation state: all 12 Python validators green (echelonfx_validate 6,463 checks; cinematic 494; lighting 847; color 272; detail 1,511; reconstruction 523; UI 1,628 controls / 94 radio subgroups; presentation 1,628 documented controls; requirements 1,069 tooltips; adaptive-sampling, resource, uninit-return), all audit self-tests pass, runtime-warning audits clean on the three edited effects, `efx_catalog --check` in sync, `harness validate` PASS and `harness test --with-stress` PASS on every gate. No structural golden metric changed (the pass is pure control flow: uniforms, textures, passes, samples and the ALU weight are all identical), so the structural refresh was a no-op and the re-recorded baseline's createdAt/compile-time jitter was reverted — a confirming run against the restored baseline passes all gates. fxc cannot execute in this sandbox and no in-game capture was available; the restructures are verified by compilation, the static contracts and the identities above, not by measured image output.

## 2027-01-01 — Twenty-effect directive pass 3: guaranteed-skip branch attributes for the flattenable bypass gates (work/echelonfx)

Third pass over the full twenty-effect directive. Repository state: `origin/work/echelonfx` = `5ed3a5f2`; the four prior local commits (`e5f89f18`, `eab95023`, `8294892e`, `915c1883`) are this pass's parents.

**Background and inventory.** The suite's composite-core bypasses carry explicit `[branch]` attributes because fxc, without one, may flatten a uniform-coherent guard whose body ends in a return — speculatively evaluating the skipped work and merging the paths (the observed X4000 class; every prior single-exit merge documents it). Whether the in-game compiler actually flattens any particular guard cannot be measured from this sandbox, but the suite's own convention (and the observed warnings that established it) is to pin the guarantee with the attribute. A wrapper-aware static inventory (fetch detection through per-file helper call graphs, over every pass entry point) classified every plain uniform-coherent return-bearing guard into three classes:

1. *Huge-tail pass-entry gates* — the ~30 estimator/resolution/USRR gates whose skipped tail is an entire march or resolve core (AmbientOcclusion/GlobalIllumination `EstimatorBypassed()`, the resolution-mismatch gates in the Dust/Fog/AO/GI/VL estimate passes, the USRR resolve/store chains). Left unchanged: the compiler's flatten budget protects bodies of this size, the plain form is the suite's pervasive documented idiom, and the churn had no measurable payoff.
2. *Per-pixel guards* — SSR's `ssrActive` (a region test), AO/GI's `evaluateCore` (a payload flag), the USRR `current.a`/`centerDepth` gates. Left unchanged: `[branch]` on divergent conditions is not the suite's convention and changes occupancy characteristics.
3. *The flattenable medium class* — guards whose skipped work is a loop or a handful of fetches (plausibly within a flatten budget) and whose comments already promise a skip. **This pass's scope: 27 sites across six effects**, each given `[branch]` with a comment stating the guarantee:

- **Temporal Stabilization** (9): the resolve pass's three bypass gates (history reset, motion-blur output modes, the zero-feedback fold — whose comment already claims "the motion sample, the rescue scan, the reprojection, the history fetch and the 5-17 sample clamp neighborhood all fold out"; the attribute makes that fold a guarantee) and the Output pass's six diagnostic views 6-11 (views 9/11 fetch history color+depth through the shared wrappers, view 10 the resolved weight).
- **Ambient Occlusion** (1): the Indoor/Outdoor classifier diagnostic (view 7), whose body carries five depth fetches.
- **HDR** (6): the guided-base Strength bypass and Local-Adaptation-0 fold (the ring loop, up to 40 fetches at Ultra), the exposure-history statistics gate, and the three normalization-statistics gates (the metering/min-max scan loops).
- **Bloom** (9): the four blur-stage pass-throughs, the four per-stage implementation dispatches (a flatten would execute both the Dual-Filter and the Multi-Scale/Orton kernels and select), and the bright-pass extract gate.
- **Diffusion** (1): the source-pass master-off pass-through (the ring gathers).
- **Local Contrast** (1): the block-statistics gate (the block scan).

**Verification.** Output identity is structural: `[branch]` on a uniform-coherent condition is semantically identical to the plain form (the condition is draw-uniform, so there is no divergence), which is why no validator pin needed updating — every pinned fragment is substring-anchored on the guard text or call forms, and the attribute rides on its own line. All twelve validators and all self-tests pass unchanged; the generated HLSL carries the attributes through; per-pass inline volume is unchanged everywhere measured (attributes affect codegen, not textual inlining — TAA Resolve 2,134, TAA Output 6,347, HDR 13,840, LocalContrast stats 249, all identical to the pre-pass values); runtime-warning audits clean on all six effects; `efx_catalog --check` in sync.

Validation state: `harness validate` and `harness test` PASS with zero warnings and no structural golden change (the pass is pure control-flow annotation: uniforms, textures, passes, samples and the ALU weight are all identical, so the existing goldens remain authoritative). fxc cannot execute in this sandbox and no in-game capture was available; the runtime benefit (skipped speculative work on bypassed and non-diagnostic frames) is asserted from the compiler-behavior class the suite documented in the X4000 fixes, not from measured frames.

## 2027-01-01 — Twenty-effect directive pass 4: guaranteed-exclusive implementation dispatch ladders (work/echelonfx)

Fourth pass over the full twenty-effect directive. Repository state: `origin/work/echelonfx` = `5ed3a5f2`; the five prior local commits (`e5f89f18`, `eab95023`, `8294892e`, `915c1883`, `31474c34`) are this pass's parents.

**The remaining dispatch class.** The previous pass's Bloom stage fix ("a flatten would run both kernels") identified a class the earlier inventories missed because they only scanned return-bearing guards: the **assignment-form implementation dispatch ladders** — if/else-if chains over the uniform Implementation selector whose arms assign their result and fall through to a shared tail. Several of these ladders carry comments that already promise exclusivity ("a uniform-coherent selector: exactly one arm runs" — SpatialAA's resolve ladder), a promise a compiler flatten breaks by evaluating every arm's gathers and keeping one result. Eleven ladders across ten effects now carry `[branch]` on the ladder head (the attribute covers the whole if/else-if chain), each with the convention comment:

- **Depth of Field** — `EFX_DOF_FilterLayer`'s five-arm gather dispatch (polygon, anamorphic, hybrid, soft circle, axial/diagonal): the largest fetch-bearing ladder in the suite; a flatten would run up to four full ring ladders' worth of gathers per layer texel.
- **Bloom** — the composite's recombination ladder (Dual-Filter with its two spectral fetches; Orton; Multi-Scale/HDR with the pooled-scale fetches).
- **HDR** — the guided-analysis prepass's implementation gate (the whole ring ladder, up to 40 fetches at Ultra, stays skipped for the three implementations that never consume it) and the composite's three-arm implementation dispatch (Guided Range Recovery samples the guided base; Highlight Expansion; Adaptive Normalization).
- **Spatial Anti-Aliasing** — the five-arm resolve ladder (Soft Spatial's tier ladders, Directional's diagonal pairs and refinement, SMAA-Style's three gated fetch ladders, the Luma/Color ladder, out-of-contract).
- **Spatial Denoiser** — the four-arm filter ladder (Variance-Guided's own moment fetch ladders; Impulse Clamp; the Cross-Bilateral/Atrous pair's diagonal and second-order rings).
- **Relief** — the five-model ladder (Lambert paths, the Directional Emboss march, Smart Emboss's six taps, the Parallax Height march) — fetch-bearing in four of five arms.
- **Clarity** — the Octave-Punch-vs-single-gather split (two `EFX_RingGather` calls vs one).
- **Local Contrast** — the seven-implementation response ladder (ALU-heavy arms on the shared neighborhood; arm 4 reads the block statistics texture).
- **Sharpening** — the nine-implementation response ladder (the largest ALU ladder: a flatten would run all nine kernels' response math — CAS solve, NW kernel, directional fusion, multi-scale bands, RCAS solve, NVGFE sigma, Laplacian remap — and keep one result).
- **Diffusion** — the four-model response ladder on the shared gathers.

**Deliberately left plain.** The RT estimators' internal implementation branches (AO's horizon-model selection, GI's, SSR's) — huge bodies inside march loops, already consolidated to single dispatch sites in `e28d384b` and budget-protected by the same reasoning as the huge-tail pass-entry gates. Pure-ALU micro-gates inside composite bodies (DOF's `implCaMult` chain, LocalContrast's derived-envelope gates, Clarity's inner soft-light/additive split) — small enough that the compiler's flatten heuristic is the right cost model, and predication is often cheaper than a branch there. Color Tone's stage chain is a conditional pipeline (sequential stages with mode-dependent placement), not exclusive arms — its two `ApplyLUT` sites are the documented LUT-Only vs full-pipeline placement pair.

**Verification.** `[branch]` on a draw-uniform selector is semantically identical to the plain form (no divergence), so no validator pin needed updating — all twelve validators and every self-test pass unchanged; per-pass inline volume is identical everywhere measured (DepthOfField 13,837; HDR 13,840; Sharpening 14,243; SpatialAA 6,419 — all byte-for-byte the pre-pass values, confirming the attributes affect codegen only); runtime-warning audits clean on all ten effects; the include-hygiene, dead-function and unused-asset audits are clean; `efx_catalog --check` in sync.

Validation state: `harness validate` and `harness test` PASS with zero warnings and no structural golden change (pure control-flow annotation: uniforms, textures, passes, samples and the ALU weight are all identical, so the existing goldens remain authoritative). fxc cannot execute in this sandbox and no in-game capture was available; the runtime guarantee (only the selected implementation's gathers and response execute, instead of every arm's under a flatten) is asserted from the compiler-behavior class the suite documented in the X4000 fixes and from the ladders' own exclusivity comments, not from measured frames.

## 2027-01-01 — Twenty-effect directive pass 5: the Core film-grain dispatch joins the guaranteed-skip contract (work/echelonfx)

Fifth pass over the full twenty-effect directive. Repository state: `origin/work/echelonfx` = `5ed3a5f2`; the six prior local commits (`e5f89f18`, `eab95023`, `8294892e`, `915c1883`, `31474c34`, `c9ac10ac`) are this pass's parents.

**The last flattenable dispatch, in Core.** The two previous passes established the guaranteed-skip contract for bypass gates and implementation dispatch ladders in the twenty effects. One site of both classes remained, and it is the largest of each: `EFX_Kernel_FilmGrainDelta` in `Core/EchelonFX_FilmGrain.fxh` — the 6,958-line grain synthesis dispatch (all ten grain models) that inlines into every composite in the suite, and into the Framework's own full-screen grain pass through `EFX_Grain_Apply`. Its guard was the plain combined form `if (overrideGrain && debugMode < 6 && !(presence <= 0.0))`, whose comment already promised "the presence guard keeps inactive local overrides from evaluating any grain synthesis or hash/noise work" — a promise only an attribute guarantees. The fix required a split, because the combined condition mixes terms of two kinds:

- `overrideGrain` and `debugMode` are draw-uniform; `presence` is per-pixel in most callers (the contribution-region gate, e.g. Sharpening's `grainNeeded ? 1.0 : 0.0` folds the per-pixel `region > 0.0` into it). `[branch]` on the whole combined condition would be a divergent branch, which is not this suite's convention.
- The new form: `[branch] if (overrideGrain && debugMode < 6)` — the uniform gate, which makes the entire ten-model dispatch skip when Override Film Grain is off (the default on every effect) or a diagnostic view is active — wrapping the untouched per-pixel `if (!(presence <= 0.0))` (the complement form is preserved verbatim so the NaN predicate behavior is identical: `NaN <= 0` is false, so a NaN presence remains active exactly as before).

Two sibling sites in the same header joined the contract: `EFX_Grain_Apply`'s uniform activity gate (`!(implementation <= 0 || amount <= 0.0)` — the resolved implementation and amount are draw-uniform, so the None implementation or a zero amount now skips the whole synthesis) and the ten-model dispatch ladder head (`if (implementation == 1)` — assignment-form over a uniform selector with `result` pre-initialized; one `[branch]` covers the chain, so exactly one model's synthesis runs instead of all ten under a flatten). The Framework's full-screen grain pass calls `EFX_Grain_Apply` directly and inherits both annotations.

**Verification.** All three edits are semantically identical to the plain forms (the split `&&` evaluates the body under exactly the same condition; the attributes only constrain codegen), confirmed in the generated HLSL: the delta's uniform gate compiles to `[branch] if (overrideGrain && debugMode < 6)` with the presence check nested inside, and the pass carries the attributes through. All 21 effects compile; all twelve validators and every self-test pass (three pins that held the combined guard form — the lighting audit's `grain_bypass_single_exit`, the requirements audit's `grain_guarded_output` and `echelonfx_validate`'s RT-family grain-bypass conjunct — now accept the split form alongside the combined form); per-pass inline volume is within +2 lines of the previous values (the nested brace pair; Sharpening 14,245, HDR 13,842); runtime-warning audits clean; `efx_catalog --check` in sync.

Validation state: `harness validate` and `harness test` PASS with zero warnings and no structural golden change (pure control-flow annotation: uniforms, textures, passes, samples and the ALU weight are all identical, so the existing goldens remain authoritative). fxc cannot execute in this sandbox and no in-game capture was available; the runtime guarantee (the default override-off configuration of every composite and the Framework grain pass skips the ten-model synthesis instead of speculatively evaluating it) is asserted from the compiler-behavior class the suite documented in the X4000 fixes, not from measured frames.

## 2027-01-01 — Twenty-effect directive pass 6: numerical-stability sweep; explicit products for integer-literal powers (work/echelonfx)

Sixth pass over the full twenty-effect directive. Repository state: `origin/work/echelonfx` = `5ed3a5f2`; the seven prior local commits (`e5f89f18`, `eab95023`, `8294892e`, `915c1883`, `31474c34`, `c9ac10ac`, `e6f41b97`) are this pass's parents.

**The lens: the classes the structural audits do not cover.** The previous five passes consolidated control flow (single-site Debanding & Dithering, single-exit composites, guaranteed-skip bypass gates, guaranteed-exclusive dispatch ladders, the Core grain dispatch). This pass swept numerical stability and temporal independence mechanically across the twenty effects and every Core header, tracing each `pow` (93 sites), `rcp` (117), `log` (32), `normalize` (25) and `asin`/`acos` argument to its bound:

- `pow`: every dynamic-exponent base is explicitly non-negative (`abs(max(x, 0))`, `max(…, EPS)`, `saturate`), and every user-controlled exponent is floored above zero — the Fog curve through `max(…, 0.05)` at every reassignment, Relief's height gamma `lerp(1.5, 0.5, …)`, Color Tone's shoulder `> 0 ? … : 1.0`, and the Sharpening / Local Contrast / GI / SSR exponents as `lerp` or `rsqrt(max(…))` forms. No `pow(0, 0)` and no negative-base log path exists.
- `rcp`: every denominator without a guard on its own line is structurally positive (`1 + …` forms, `max(count, 1.0)`, integer texel counts) or guarded by its enclosing branch (`weightSum > 1e-4`, `[flatten] if (peak <= 1e-4) return`, `srcSum = max(…, EPS)`).
- `log` and `normalize`: all arguments floored or structurally non-zero (orthonormal recombinations, `z = 1` forms, explicit zero-length checks). The Dust sprite normal's zero vector is unreachable: the normal path is `[branch] if (spriteReliefActive)` and the atlas encodes a dome.
- Temporal: every temporal blend is a frame-rate-independent exponential — HDR adaptation, light-shaft pivot damping, the Adaptive Lens vignette response, Depth of Field, SSR and Fog; TAA through the opt-in Frame-Time Normalized control.
- Compile coverage: the harness already compiles every effect across `d3d9-sm30` … `d3d12-sm66` and the GLSL/SPIR-V targets (`qa/plugins/tools/reshade-shader-harness/config/targets.json`; `compile.ts` sets `__RENDERER__` per target), so the `EFX_API_D3D9` paths are not uncompiled.
- The session notes' deferred items (Dust/Fog layer-pass kernel duplication, the Color Tone view-7 tonemap recompute, the Core grain dispatch size, the TAA view-9 diagnostic return) were all closed by passes 3–5.

**The one constructive finding.** `pow(f, e)` with a small integer-literal exponent is the only class whose lowering depends on the backend. fxc strength-reduces `pow(x, 2.0)` to a multiply — [DirectXShaderCompiler issue #1244](https://github.com/microsoft/DirectXShaderCompiler/issues/1244) records it as the old compiler's behavior that DXC lacks — while DXC and the ReShade GLSL/SPIR-V lowerings emit `log2 → mul → exp2`. Four sites with structurally non-negative bases are now explicit products: Film Grain's Halide level count (`max(1 − amount, 0)` squared), Adaptive Lens's radial lens weight (a base of at least 0.25, squared) and its threshold fourth power (the bright field's peak is the clamped back-buffer read scaled by a square), and Depth of Field's `cos⁴` field-vignette base (`rsqrt(1 + r²)`). Bit-identical on fxc, which already emits the product; one to two fewer operations and no log-domain round trip on the other lowerings. The two eighth-power sites (GI's Oklab distance coefficient, Dust's haze attenuation) cost the same either way and are unchanged.

**Deliberately left unchanged, and why.** The twelve `pow(abs(max(x, 0.0)), e)` forms with dynamic exponents read as redundant — `abs` of a non-negative value — but they are the suite's X3571 suppression idiom for the real D3D compiler's negative-base heuristic (the VolumetricFog X3571 incident on D3D11). The vendored compiler never emits X3571, so this sandbox cannot detect a regression if the `abs` is removed; `echelonfx_validate` pins three of the forms for exactly that reason. Removing them would trade a documented wild-failure guard for at most one ALU op each.

**Verification.** All 21 effects compile with zero warnings; the twelve validators and every self-test pass (the Halide pin in `echelonfx_validate` now holds the product form); runtime-warning audits clean on Adaptive Lens, Depth of Field, Framework and Sharpening (the Core edit inlines into every composite); `efx_catalog --check` in sync. The static ALU estimate moves `22013 → 22015`: the estimator prices every math intrinsic as one operation, so the two fourth-power products count one operation more each while the squares are neutral — on real backends the cost is equal or lower. The structural golden was refreshed through the documented sequence for that intended change. fxc cannot execute in this sandbox and no in-game capture was available; the product forms' equivalence on fxc rests on the compiler's integer-exponent reduction cited above, not on observed assembly.

Validation state: `harness validate` PASS (189 compile combinations, zero warnings); `harness test` PASS on every gate after the structural golden refresh (the refresh sequence's `--with-stress` run passed its stress scenarios with the golden diff as the only failing gate, which the refresh script requires). The golden and the baseline differ from the previous revision only in `estimatedAluWeight` (plus the baseline's re-recorded timing thresholds).

## 2027-01-01 — Twenty-effect directive pass 7: shared-control consistency across effects; Reflections' trace resolution joins Global (work/echelonfx)

Seventh pass over the full twenty-effect directive. Repository state: `origin/work/echelonfx` = `5ed3a5f2`; the eight prior local commits (`e5f89f18` … `e01e979f`) are this pass's parents.

**The lens: names, defaults, ranges and units across effects** (the directive's consistency clause), which the per-effect audits cannot see. A string-aware parser enumerated all 1,701 uniforms in the twenty effects and the Framework and compared controls that share a category and label:

- **Local overrides mirror the Framework exactly.** Across the seven override categories (Blending, Film Grain, Depth Buffer, Ray Tracing, Adaptive Sampling, Motion Vectors, Debanding & Dithering), every local slider's range equals the Framework control it overrides — not one range mismatch in the suite. The only default difference is Motion Vectors' Confidence Threshold (Framework 0.25, every consumer 0.5), and it is two different quantities: the Framework's is the provider's publish threshold, the local one the consumer's acceptance threshold, which the consumer applies only while its override is enabled (`EFX_x_OverrideMotion ? EFX_x_MotionConfidence : -1.0` — with the override off it accepts everything the provider published as valid). Reviewed, unchanged.
- **Keyboard bindings do not collide**: F9 resets the Temporal Stabilization history, F10 reseeds HDR exposure adaptation; no other key is bound.
- **Shader comments carry no outdated meta-references**: the 43 candidate phrases ("this pass", "Pass 0:", "no longer visible") are all legitimate prose.
- **Reflections has no Ray Tracing override category by design**: all six of its implementations are screen-space techniques, so the "if applicable" Ray Tracing override correctly does not apply, and its Ray Length is a screen-space control in its own units.
- Label-only grouping produces 33 "inconsistent" groups, nearly all of them collisions between different quantities that share a word (per-light colors and intensities, sub-system Implementation selectors, each denoiser's own sigma defaults). Two were genuine asymmetries between the same quantity and are fixed below.

**Two fixes.**

1. *Reflections' Trace Resolution now defaults to Global.* Every sibling trace-resolution selector (Ambient Occlusion, Global Illumination, Virtual Lights, Volumetric Dust, Volumetric Fog) and Reflections' own Filter Resolution already defaulted to Global; only its Trace Resolution defaulted to Full, so lowering the Framework's Resolution silently left reflections at full density. Out of the box the resolved grid is identical — the Framework's Resolution defaults to Full, and Global resolves to Full without the Framework — so this only makes Reflections follow the centralized setting like its siblings. The validator pin (which had asserted the Full default) and two `EFFECT_CATALOG.md` sentences now state Global.
2. *Volumetric Fog's Motion Speed range extends to 2.0*, matching the Dust haze's control over the same motion field (both default to 0.3; existing values are unchanged).

**A standing check.** `echelonfx_validate` gains `shared_control_findings`: every local override in the seven categories must mirror its Framework control's range, and every Full/Half/Quarter/Global selector must default to Global. Verified on a mutated copy that it catches both classes (a Full-default selector; a Film Grain Amount range drifting from the Framework's), and that it reports nothing on the real tree.

**Verification.** All twelve validators and every self-test pass (6,463 checks in the main validator); Reflections and Volumetric Fog compile with zero warnings; `efx_catalog --check` in sync. The structural golden differs only in `uniformDetails[EFX_SSR_Resolution].d` (`0 → 3`) and was refreshed through the documented sequence. No in-game capture was available; the out-of-the-box equivalence rests on the Framework's own default (Full) and the Global fallback documented in every Resolution tooltip.

## 2027-01-01 — Twenty-effect directive pass 8: the UI-consistency contract — override toggles, category order and tooltip default claims (work/echelonfx)

Eighth pass over the full twenty-effect directive. Repository state: `origin/work/echelonfx` = `5ed3a5f2`; the nine prior local commits (`e5f89f18` … `45da7814`) are this pass's parents.

**The lens: the interface rules the directive states, checked mechanically across all 21 effects.**

- *Override toggles default to off* in all seven override categories, so the Framework's settings govern every effect until the user opts in.
- *The override categories keep one relative order* wherever they coexist: Blending › Film Grain › Depth Buffer › Ray Tracing › Adaptive Sampling › Motion Vectors › Chromatic Aberration › Debanding & Dithering. The eight distinct subsets present in the suite are all subsequences of that one order. Every override category is collapsed by default, and every local override slider's step matches the Framework control's.
- *Tooltips that state a default agree with the uniform*: 97 statements of a default value (95 matched by decimal-aware patterns, two phrased forms checked by hand — the Adaptive Lens side controls and Depth of Field's focal length, both "1.0 = … the default" with a 1.0 default) all match.
- *Quality is opt-in Global by design.* Every effect's Quality selector offers Performance / Balanced / Quality / Ultra / Global and defaults to Balanced, as does the Framework's own tier; the Framework tooltip documents the contract ("shared quality tier used by effects whose local Quality selector is set to Global"). Out of the box that resolves to the same tier the Framework defaults to. This is the one shared contract whose Framework value does not apply by default — the Resolution selectors default to Global — and it is uniform across all twenty effects, so it is a product decision rather than an inconsistency and is left unchanged.
- The explicitly declared textures show nothing over-provisioned; the resource audit remains the authority for the macro-declared remainder.

**A standing check.** `echelonfx_validate` gains `ui_consistency_findings`: an override toggle must default to false, the override categories must follow the suite order, and a tooltip's numeric default claim must equal the uniform's default (three decimal-aware claim patterns over a string-aware extraction of the tooltip literals). On a mutated copy it catches all three classes — an override defaulting to true, a relabeled category that breaks the order, a tooltip claiming 0.5 for a control that defaults to 0; on the real tree it reports nothing.

**Verification.** All twelve validators and every self-test pass (6,463 checks in the main validator). No shader changed in this pass; `harness validate` and `harness test` PASS with the goldens unchanged. No in-game capture was available.

## 2027-01-01 — Twenty-effect directive pass 9: Implementation controls default to their first (most basic) technique (work/echelonfx)

Ninth pass over the full twenty-effect directive. Repository state: the user applied `echelonfx-work-branch-a9b7c2f0.bundle`; `origin/work/echelonfx` = `a9b7c2f0` (verified through the GitHub connector — the remote tip is SHA-identical to the bundle's recorded head, so all ten prior commits landed), and this pass's parent is that tip. `main` remains untouched at `faa63c55`.

**The lens: point 7's contract, restated this pass as "defaults to the first option which is the most basic".** A survey of every Implementation-labeled selector in the twenty effects and the Framework found twelve of twenty primary selectors already conforming (Depth of Field, Adaptive Lens's sub-selectors, Volumetric Fog, Volumetric Dust, Global Illumination, Reflections, Ambient Occlusion, Virtual Lights, Local Contrast, Spatial AA, Spatial Denoiser, plus every sub-system selector — Film Grain model, Ray Tracing estimator, Chromatic Aberration, Tone Mapping operator). Eight defaulted to a more advanced technique:

| Effect | Selector | Old default | New default |
|---|---|---|---|
| Bloom | `EFX_Bloom_Implementation` | 1 (Multi-Scale Bloom) | 0 (Dual-Filter Bloom) |
| Diffusion | `EFX_Diffusion_Implementation` | 1 (Pro-Mist / Soft FX) | 0 (Black Pro-Mist) |
| HDR | `EFX_HDR_Implementation` | 2 (Guided Range Recovery) | 0 (Highlight Expansion) |
| Color Tone | `EFX_ColorTone_Implementation` | 2 (Custom Pipeline) | 0 (Off) |
| Clarity | `EFX_Clarity_Implementation` | 1 (Midtone-Keyed Gather) | 0 (Blend-Curve Clarity) |
| Relief | `EFX_Relief_Implementation` | 2 (Color-Derived Relief) | 0 (Directional Emboss) |
| Sharpening | `EFX_Sharp_Implementation` | 1 (Adaptive Contrast) | 0 (High-Pass Residual) |
| Atrous Denoiser | `EFX_ATR_Implementation` | 1 (Standard 1/2/4) | 0 (Conservative 0.75/1.5/3) |

This changes which implementation runs out of the box for the eight effects — the most basic technique, per the contract — while every technique remains available and unchanged. Color Tone's first option is "Off", so that effect is now neutral out of the box, matching the opt-in philosophy of point 1 (its Implementation 0 is the documented bypass). The Framework's own motion-estimator selector (default 1, Nine-Point Local Match) is the provider engine's choice rather than one of the twenty effects' technique controls, is outside this contract's scope, and is deliberately untouched.

**Investigated and left unchanged.** A naive comparison suggested the machine-readable catalog's `algorithms` lists disagree with `ui_items` order for ten effects; the validator's permutation-aware check (each effect's UI-to-stable-ID resolver) already enforces the real contract — the lists are in stable internal ID order, verified against every effect's remap — so this is a verified negative, not a defect. No tooltip or `EFFECT_CATALOG.md` prose states any of the eight defaults, so no documentation needed rewording.

**A standing check.** `echelonfx_validate` gains `implementation_default_findings`: every non-radio uniform labeled "Implementation" in the twenty effects must default to 0. On a mutated copy it catches a reverted default; on the real tree it reports nothing; the Framework file is excluded by design. The lighting-family audit has enforced the same rule for its four effects since its introduction (which is why they already conformed); the reconstruction audit's Atrous Denoiser spec pin now expects 0.

One authoring slip was caught immediately by the existing harness: writing the initializer as `>= 0;` (parsed as the comparison operator) failed all eight compiles and the reconstruction audit's selector pin; corrected to the annotation-closing `> = 0;` before anything was committed.

**Verification.** All eight effects compile with zero warnings; the twelve validators and every self-test pass (6,463 checks in the main validator; reconstruction audit 523); the catalog check is in sync. The structural golden differs in the eight selectors' recorded defaults and was refreshed through the documented sequence. No in-game capture was available; the out-of-box behavior change is the intended contract change itself.

Validation state: `harness validate` PASS; `harness test` PASS on every gate after the structural golden refresh (the refresh sequence's `--with-stress` run passed its stress scenarios with the golden diff as the only failing gate, as the refresh script requires). The golden differs from the previous revision only in the eight selectors' recorded defaults; the baseline only in its re-recorded timing thresholds.
