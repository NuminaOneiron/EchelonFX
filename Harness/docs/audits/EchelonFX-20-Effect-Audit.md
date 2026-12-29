# EchelonFX 20-effect audit record

This document records the five family review passes for `work/echelonfx`. Scope is the 20 requested effects plus `Shaders/EchelonFX/Core/EchelonFX_Framework.fx` and their transitive includes.

Effect-source baseline reviewed: `8c9e25c3a794013d67a4ec6b00263a8f2219781a`. Subsequent commits in this review series modify the Harness, tests, workflow and audit record; they do not change the 20 effect shader sources.

## Shared Framework and quality contract

`EchelonFX_Framework.fx` directly includes:

- `EchelonFX_Kernel.fxh`
- `EchelonFX_AdaptiveSampling.fxh`
- `EchelonFX_ChromaticAberration.fxh`
- `EchelonFX_FilmGrain.fxh`
- `EchelonFX_Motion.fxh`

The Kernel then includes ReShade's `ReShade.fxh`, `ReShadeUI.fxh`, and `EchelonFX_Common.fxh`; Common includes `EchelonFX_Platform.fxh`, which also consumes `ReShade.fxh). Shared motion, film-grain and reservoir headers reuse the same Kernel/Common/Framework contracts rather than recreating those services.

Every reviewed effect that exposes a Quality selector uses the ordered tiers `Performance`, `Balanced`, `Quality`, `Ultra`, `Global`. The shared Global path is resolved through the Framework/Kernel contract. Resolution selectors, where present, use `Full`, `Half`, `Quarter`, `Global`. Effects without an Implementation selector are identified explicitly below.

## Pass 1/5 — Cinematic Effects

### Depth of Field

- Implementation order: Fast Defocus → Foreground/Background Separated → Soft Circle of Confusion → Polygonal Bokeh → Anamorphic Bokeh → Physically-based Bokeh.
- Quality selector: Performance / Balanced / Quality / Ultra / Global.
- Direct includes: `EchelonFX_Kernel.fxh`, `EchelonFX_FASTSampling.fxh`, `EchelonFX_DepthUsable.fxh`, `EchelonFX_FilmGrain.fxh`, `EchelonFX_ChromaticAberration.fxh`, `EchelonFX_Upsampling.fxh`, `EchelonFX_SceneColor.fxh`.

### Adaptive Lens

- No `Implementation` selector is declared; the effect's individual lens modules are controlled through their own feature/settings controls.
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

- No separate `Implementation` selector is declared; the effect is configured through the light slots and its shared volumetric/ray-tracing controls.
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

