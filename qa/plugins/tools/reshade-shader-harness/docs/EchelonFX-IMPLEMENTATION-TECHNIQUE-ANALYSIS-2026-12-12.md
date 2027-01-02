# EchelonFX Implementation Technique Analysis and Complexity Ranking

**Repository:** NuminaOneiron/EchelonFX  
**Analyzed branch:** work/echelonfx  
**Analyzed source revision:** 52fa07d44940fa3370de52cecb18edde30b9204e  
**Analysis date:** 2026-12-12  
**Scope:** Every effect entry point under Shaders/EchelonFX, plus the shared Core shader modules and effect catalog.

> This report was prepared against the branch revision above. The only repository change made for this task is the addition of this report on work/echelonfx. No shader source, presets, project configuration, CI files, or main-branch references were modified.

## 1. Executive summary

The analyzed tree contains **21 EchelonFX effect files**: one shared Framework and twenty user-facing effects across Cinematic, Color, Detail, Lighting, and Reconstruction. The effects form a shared post-processing system rather than twenty-one unrelated shaders. The Framework publishes global state and full-frame services, while the effect files consume those services and provide local rendering algorithms.

The implementation breadth is substantial:

- The Framework provides shared Quality, Blending, Film Grain, Depth Buffer, Motion Vectors, Chromatic Aberration, Debanding/Dithering, and Debug contracts.
- Several effects expose multiple implementations under their primary group. Examples include six DoF models, nine sharpening models, ten AO models, six reflection tracers, and seven local-contrast models.
- Lighting and volumetric effects add independent Ray Tracing implementation selectors. These change the estimator, stride distribution, hit tests, transport model, or history path; they are not simply quality presets.
- Chromatic Aberration and Film Grain are shared algorithms with global Framework controls and opt-in local overrides. Repeated per-effect selectors do not represent duplicated independent implementations.
- Motion Vectors are produced once by the Framework. Consumer effects use the published vector/confidence/validity contract for temporal reprojection, filtering, and motion-aware placement; they are not independent motion-vector providers.
- The most advanced estimator family is volumetric path tracing: a bounded primary march with Beer-Lambert attenuation, depth-shell occlusion, Henyey-Greenstein sampled secondary directions, and a Russian-roulette multiple-scattering ladder. Other advanced systems include temporal history, motion-vector estimation, and hierarchical depth traversal.

The raw source inventory gives **117 declared render passes** across the 21 effect files. Adaptive Lens has the largest pass chain (38), followed by the Framework (14), HDR (11), and Ambient Occlusion (9). Pass count indicates pipeline structure and render-target traffic; it is not, by itself, a GPU-time ranking.

### Key interpretation

“Most advanced” in this report means greater algorithmic and pipeline sophistication: more sampling dimensions, more complex geometry/depth reasoning, additional passes or persistent state, temporal validation, or higher-order light transport. It does **not** mean best image quality in every scene, lowest frame time, or universally best default. A simple implementation can be the correct production choice when its cost/benefit is better for the target effect.

## 2. Scope, method, and terminology

### 2.1 Inventory method

The audit uses the recursive tree at the analyzed commit to enumerate every .fx file below Shaders/EchelonFX. Each entry point was read from work/echelonfx. Implementation combo declarations, additional technique selectors, pass declarations, direct Core includes, and the corresponding EFFECT_CATALOG.md descriptions were cross-checked.

The per-file metrics below are direct source metrics: source line count, direct Core include count, and pass names declared in that effect file. They do not include the transitive line count of headers. Shader compiler cost, physical VRAM usage, and runtime frame time were not measured as part of this analysis.

### 2.2 What “Ray Tracing” means in this repository

The EchelonFX Ray Tracing controls implement **screen-space, depth-buffer-driven ray marching and related estimators**. Rays are represented in view/screen coordinates and tested against the scene depth buffer; color is gathered from the captured scene. The code does not implement a hardware ray-tracing acceleration-structure pipeline. This distinction is especially important for Reflections: its own source explicitly describes the effect as depth-guided screen-space ray marching, not hardware ray tracing.

Consequences of screen-space methods include:
- They can only find geometry represented in the current frame's depth/color buffers.
- Off-screen geometry, hidden geometry, and information absent from the depth buffer cannot be recovered reliably.
- More sophisticated marching and temporal reconstruction improve the estimate but do not turn it into complete scene ray tracing.

### 2.3 Implementation selector versus quality selector

An **Implementation** selector changes the underlying algorithm or estimator. A **Quality** selector generally changes sample budgets, kernel support, or refinement depth for the selected algorithm. The Performance / Balanced / Quality / Ultra / Global ladder is not itself a ranked algorithm family; Global inherits the Framework quality level.

Likewise, Adaptive Sampling policies (Fixed Quality, Depth/Edge Adaptive, Frame-Time Guard, Hybrid Adaptive) are budget-allocation policies, not alternative lighting or reconstruction algorithms.

### 2.4 Shared contracts versus local effects

The Framework is intended to load before the other effects. It publishes global settings and frame data once. When a consumer's Override toggle is off, it inherits the Framework state. When the toggle is on, its local settings govern the relevant effect contribution or region. This is important for Film Grain, Chromatic Aberration, Depth Buffer, Ray Tracing, Adaptive Sampling, and Motion Vectors: a local control does not necessarily create a second full-screen provider or an independent data source.

## 3. Repository-wide architecture

### 3.1 Framework services

The Framework is the root of the EchelonFX effect family. Its source includes the shared Kernel, Chromatic Aberration, Film Grain, and Motion modules. Its pass sequence includes Framework controls/original-frame capture, Chromatic Aberration, the multi-stage motion estimation/publication/history chain, Film Grain, and Debanding/Dithering.

The intended ordering is meaningful:
1. Capture the original frame and establish shared inputs.
2. Estimate motion from the pristine input and publish the validated motion contract.
3. Run the Framework-owned global image services, including Chromatic Aberration and Film Grain.
4. Let downstream effects consume the published controls and processed frame.

Film Grain is deliberately applied after motion estimation so the estimator and its frame history do not track synthetic grain. Motion Vectors are published in a shared data contract and are not recomputed independently by each temporal consumer.

### 3.2 Shared Core modules

| Shared module | Responsibility | Important consumers / usage |
|---|---|---|
| EchelonFX_Kernel.fxh and common helpers | Common math, quality resolution, sampling, compositing and platform compatibility | All effect entry points |
| EchelonFX_ChromaticAberration.fxh | Shared lens-fringe sampling and compositing | Framework and CA-capable local effect paths |
| EchelonFX_FilmGrain.fxh | Grain response, noise synthesis, and shared application contract | Framework and local grain overrides |
| EchelonFX_Motion.fxh | Published motion-vector fetch, confidence/validity, reprojection, frame freshness and velocity helpers | Temporal Stabilization, AO/GI/Reflections consumers, and spatially anchored systems |
| EchelonFX_RayTracing.fxh | Shared depth/view reconstruction, jitter and ray-tracing base contract | AO, GI, Reflections and Virtual Lights |
| EchelonFX_RayTracingSpatial.fxh | Shared spatial ray/anchor positioning and integration helpers | Screen-space lighting and volumetric consumers |
| EchelonFX_RayTracingTemporal.fxh | Shared history validation, store-time clamp and temporal resolve | AO, GI, Reflections and related temporal paths |
| EchelonFX_RayTracingVolumetric.fxh | Shared screen-space volumetric march, phase functions, path tracing and hybrid estimator | Volumetric Dust and Volumetric Fog |
| EchelonFX_RayTracingAO.fxh / Estimators.fxh | AO-specific acceleration and estimator helpers | Ambient Occlusion |
| EchelonFX_RayTracingGI.fxh | VNDF sampling, reflection-bus freshness, albedo/vegetation confidence and related GI support | Global Illumination |
| EchelonFX_RayTracingReflections.fxh | Shared reflection-scene freshness and related reflection support | Reflections |

The shared headers reduce duplicated logic. AO, GI, Reflections, Dust, Fog and Virtual Lights reuse related estimators but retain effect-specific payloads and controls. Temporal consumers use common motion publication and history helpers rather than maintaining unrelated motion systems.

## 4. Complete per-file analysis

The following inventory includes every .fx file found below Shaders/EchelonFX at the analyzed branch revision.

### 4.1 Core

#### EchelonFX_Framework.fx

**Source metrics:** 1,876 lines; 4 direct includes; 14 passes.  
**Implementation selectors:**
- Film Grain: None, Emulsion, Digital Sensor, Energy Conservative, Rotated Perlin, Gaussian Multiplicative, Density Perlin, Quantized Halide, Simplex Gradient, Correlated Grain.
- Motion Vectors: Same-Pixel Validation, Nine-Point Local Match, Coarse-to-Fine Pyramid, Quantized Quarter-Res.
- Chromatic Aberration: None, RGB Shift, Radial Zoom, Spectral Dispersion, Spectral Fringe, Lens Profile.

**Implementation analysis**

The Framework is not a conventional single visual filter. It is the shared service and control plane for the suite. It publishes global quality and shared effect controls, detects whether useful depth is available, applies global image services, and provides the motion-vector estimate used by temporal consumers.

The motion-vector provider has four algorithms:
1. **Same-Pixel Validation** compares the current pixel with the same pixel in the previous frame. It performs no spatial search and is the lowest-cost estimator, but cannot robustly recover arbitrary displacement.
2. **Nine-Point Local Match** compares a bounded local pattern (center, four axial and four diagonal candidates). Optional subpixel refinement improves the match below a pixel.
3. **Coarse-to-Fine Pyramid** estimates larger displacement through a reduced-resolution seed followed by a higher-resolution refinement stage.
4. **Quantized Quarter-Res** estimates on a quarter-resolution representation and snaps the published flow to a two-pixel lattice. It is deliberately low-cost and lower precision, with ambiguity rejection.

The motion contract carries vector data together with confidence and explicit validity. This distinguishes “no motion” from “motion could not be trusted,” which is important for temporal consumers.

**Assessment:** The Framework is architecturally foundational and unusually important to total suite behavior. Its 14 passes and multi-stage motion pipeline make it more than a settings-only effect. Its motion estimator is a separate algorithm family and should be ranked independently from the visual effect implementations.

Source: [Framework source](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Core/EchelonFX_Framework.fx), [motion implementation selector](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Core/EchelonFX_Framework.fx#L467), [grain selector](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Core/EchelonFX_Framework.fx#L157), [CA selector](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Core/EchelonFX_Framework.fx#L609).

### 4.2 Cinematic

#### EchelonFX_AdaptiveLens.fx

**Source metrics:** 4,922 lines; 9 direct includes; 38 passes.  
**Selectors:** shared Film Grain and Chromatic Aberration. No single top-level Implementation selector.

**Implementation analysis**

Adaptive Lens is a composite optical-effects pipeline rather than one algorithm with several interchangeable modes. Its main feature groups are Lens Dirt, Lens Flare, and Lens Vignette.

The implementation combines:
- Bright-region detection and a multi-stage ambient-dirt blur chain. The pass list contains a bright pass followed by twelve horizontal/vertical filter pairs, making this the largest explicit pass chain in the suite.
- Lens-flare source processing, sprite/Chapman-source handling and flare blur.
- Anamorphic streak construction and softness stages.
- A coarse light-shaft estimate, tracking, and saved pivot state.
- Vignette motion-response and motion-history passes, followed by the final composite.

Its optical contributions are driven by existing scene illumination rather than generating arbitrary new light energy. Shared CA is routed through the common CA module, while the effect's own optical source passes can use source-specific processing.

**Assessment:** Highest pipeline breadth and pass count in the suite. This makes Adaptive Lens the largest explicit multi-pass optical composition, though it does not have the same per-ray transport complexity as volumetric path tracing. Its 38 passes are a structural cost warning: enabling multiple subfeatures can create a much larger render graph than a one-pass effect.

Source: [Adaptive Lens source](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Cinematic/EchelonFX_AdaptiveLens.fx), [Film Grain selector](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Cinematic/EchelonFX_AdaptiveLens.fx#L1190), [Chromatic Aberration selector](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Cinematic/EchelonFX_AdaptiveLens.fx#L1253).

#### EchelonFX_DepthOfField.fx

**Source metrics:** 2,129 lines; 6 direct includes; 6 passes; five declared texture/sampler resources.  
**Primary Implementation selector:** Fast Defocus, Foreground/Background Separated, Soft Circle of Confusion, Polygonal Bokeh, Anamorphic Bokeh, Physically-based Bokeh.  
**Other selectors:** shared Film Grain and Chromatic Aberration.

**Implementation analysis**

Depth of Field uses depth to construct a circle-of-confusion (CoC) response and separate foreground/background blur behavior. The implementation choices are materially different:

1. **Fast Defocus** uses a static depth-ramp defocus response and avoids per-tap depth sampling. It is the lowest-cost and least geometry-aware option.
2. **Foreground/Background Separated** classifies near and far samples into distinct layers, accounts for occlusion, and composites the near layer over the far layer.
3. **Soft Circle of Confusion** uses smooth field classification and tap-specific CoC weighting for a softer isotropic blur.
4. **Polygonal Bokeh** gathers through a configurable polygonal aperture and weights highlights to shape the bokeh.
5. **Anamorphic Bokeh** uses a stretched elliptical aperture to reproduce horizontally elongated optical blur.
6. **Physically-based Bokeh** derives CoC from a thin-lens model using focal length and f-number. Its near/far CoC asymmetry models a property that a simple linear depth ramp does not capture.

The six passes split focus solve/store, CoC tile generation, near/far layer generation and final composition. Half-resolution near/far layer buffers reduce the cost of the two separated blur fields. Shared CA is gated by the active DoF contribution, rather than blindly applying a fringe to the entire frame.

**Assessment:** The algorithm ladder moves from cheap depth-driven blur to layered reconstruction and shaped apertures, with the physically-based thin-lens model being the most optically sophisticated option. It is a multi-pass, depth-dependent effect, not a simple blur kernel.

Source: [Depth of Field source](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Cinematic/EchelonFX_DepthOfField.fx), [primary selector](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Cinematic/EchelonFX_DepthOfField.fx#L80), [CA selector](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Cinematic/EchelonFX_DepthOfField.fx#L439).

#### EchelonFX_VolumetricDust.fx

**Source metrics:** 1,924 lines; 9 direct includes; 1 pass.  
**Primary selector:** Dust Haze, Dust Motes, Haze + Motes (Composite).  
**Ray Tracing selector:** Screen-Space Path March, Exponential-Stride Path March, Long-Range Scatter Rays, Volumetric Path Tracing, Hybrid Screen-Space + Volumetric.  
**Other selector:** shared Film Grain.

**Implementation analysis**

The primary selector determines which dust element is rendered:
- **Dust Haze** renders the fine haze component, with depth-anchored density and lighting response.
- **Dust Motes** renders three-dimensional screen-space particles using hash-cell placement, motion/wander, glint and spawn/hold/fade lifecycle behavior.
- **Haze + Motes (Composite)** evaluates both inside one volume march, maintaining independent transmittance so one element does not incorrectly extinguish the other's contribution.

The optional Ray Tracing layer is additive to the haze/mote body. Its five choices change the path/lighting estimator:
1. **Screen-Space Path March:** uniform ray strides with depth-shell occlusion and Beer-Lambert integration.
2. **Exponential-Stride Path March:** near-origin steps are more densely distributed, extending useful reach under a bounded step budget.
3. **Long-Range Scatter Rays:** increases reach (catalogued as 2.5x) using receiver-front-loaded stride distribution and a reduced ray count.
4. **Volumetric Path Tracing:** adds bounded secondary scattering segments, phase-sampled through the shared Henyey-Greenstein functions.
5. **Hybrid Screen-Space + Volumetric:** merges the marched screen-space evidence with an analytic single-scatter integral.

**Assessment:** The dust body is a one-pass volumetric model, but it has a high-complexity optional transport layer. Volumetric Path Tracing and Hybrid are the most sophisticated lighting alternatives in this file; the Composite primary option itself combines two separately parameterized media in one march.

Source: [Volumetric Dust source](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Cinematic/EchelonFX_VolumetricDust.fx), [dust mode selector](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Cinematic/EchelonFX_VolumetricDust.fx#L45), [Ray Tracing selector](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Cinematic/EchelonFX_VolumetricDust.fx#L689).

#### EchelonFX_VolumetricFog.fx

**Source metrics:** 1,624 lines; 8 direct includes; 1 pass.  
**Primary selector:** Distance Fog, Homogeneous Fog, Depth Band Fog, Scattered Fog.  
**Ray Tracing selector:** the same five options used by Volumetric Dust.  
**Other selector:** shared Film Grain.

**Implementation analysis**

The base fog selector changes the density model:
1. **Distance Fog** uses exponential extinction over linearized depth. This is the most straightforward per-pixel fog law.
2. **Homogeneous Fog** applies a Koschmieder-style power-law response over a selected depth span and adds highlight protection.
3. **Depth Band Fog** restricts the fog to a soft depth slice, including near/far skip and transition rules.
4. **Scattered Fog** uses a bounded golden-angle spiral to gather bright scene color around each pixel. Every tap is depth-gated to avoid bleeding across silhouettes. This produces glow in the fog body without adding a separate god-ray shaft effect.

The optional Ray Tracing layer is the same shared volumetric-light estimator as Dust, so the two effects share the same march, stride laws, Beer-Lambert attenuation, shell-blocking, path-tracing and hybrid components.

**Assessment:** Scattered Fog is more computationally involved than analytic distance/height density, while the separate RT layer provides the larger jump in sophistication. Volumetric Path Tracing is the top-end option for multiple-scattering behavior; Hybrid is a distinct quality/cost compromise, not simply a quality preset.

Source: [Volumetric Fog source](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Cinematic/EchelonFX_VolumetricFog.fx), [fog selector](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Cinematic/EchelonFX_VolumetricFog.fx#L46), [Ray Tracing selector](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Cinematic/EchelonFX_VolumetricFog.fx#L496).

### 4.3 Color

#### EchelonFX_Bloom.fx

**Source metrics:** 1,105 lines; 7 direct includes; 7 passes.  
**Primary selector:** Multi-Scale Bloom, Dual-Filter Bloom, Orton Glow, HDR Highlight Bloom.  
**Other selector:** shared Film Grain.

**Implementation analysis**

- **Multi-Scale Bloom** progressively extracts and diffuses highlights over two pooled scales, then reconstructs a sparse third scale before compositing.
- **Dual-Filter Bloom** uses an offset Kawase-style downsample/upsample pyramid. It is designed as a relatively cheap wide glow with an energy-normalized fold.
- **Orton Glow** is threshold-free and photographic: a luminance-modulated variable-radius blur is mixed through a curve and a double-screen-style blend while preserving pure brightening.
- **HDR Highlight Bloom** builds on the multiscale chain but uses a tighter highlight curve and an ACES-Fit transform on the bloom layer so highlight values roll off rather than simply accumulating additively.

The seven passes are Extract, two A-scale blur stages, two B-scale stages, third-scale reconstruction and Composite.

**Assessment:** Dual-Filter is the practical low-cost option. Multi-Scale is the more explicit multi-scale diffusion chain. Orton adds luminance-dependent radius/response, while HDR Highlight Bloom has the most elaborate highlight handling.

Source: [Bloom source](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Color/EchelonFX_Bloom.fx), [implementation selector](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Color/EchelonFX_Bloom.fx#L65).

#### EchelonFX_ColorTone.fx

**Source metrics:** 1,573 lines; 5 direct includes; 1 pass; one declared 3D LUT texture/sampler pair.  
**Pipeline selector:** Off, Custom Pipeline, LUT-Only.  
**Tone Mapping selector:** Off, Filmic Shoulder, Reinhard, Extended Reinhard, ACES-Fit Approximation, Parametric Filmic, AgX (Base), Piecewise Filmic.  
**Other selector:** shared Film Grain.

**Implementation analysis**

This file is a modular color-transform pipeline:
- **Off** is the full bypass.
- **Custom Pipeline** runs the configured tone-mapping, grading and 3D-LUT stages.
- **LUT-Only** bypasses tone mapping and grading and applies only the selected LUT.

The Tone Mapping selector provides eight curve/operator families. They are not eight separate render pipelines: they are alternative pointwise tone operators inside the same Color Tone effect. The 3D LUT stage adds a sampled color transform, while grading includes additional color-space and gamut handling.

**Assessment:** The effect has a broad color-processing feature set but only one composite pass. Its sophistication is primarily in color math and stage composition rather than multi-pass spatial processing. Custom Pipeline is the broadest mode; LUT-Only is narrower, not inherently inferior.

Source: [Color Tone source](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Color/EchelonFX_ColorTone.fx), [pipeline selector](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Color/EchelonFX_ColorTone.fx#L60), [tone operator selector](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Color/EchelonFX_ColorTone.fx#L120).

#### EchelonFX_Diffusion.fx

**Source metrics:** 913 lines; 4 direct includes; 2 passes.  
**Primary selector:** Pro-Mist / Soft FX, Black Pro-Mist, Vintage Film Halation, Optical Printing Glow.  
**Other selector:** shared Film Grain.

**Implementation analysis**

- **Pro-Mist / Soft FX** is a bidirectional gather with a highlight-keyed soft bloom, shaped by Threshold/Knee controls to preserve shadow detail.
- **Black Pro-Mist** is a gentler contrast-reducing photographic blend that lifts midtones while retaining darker blacks.
- **Vintage Film Halation** models spectral red-channel backscatter from bright highlights into the film base.
- **Optical Printing Glow** uses cascaded multi-radius gathering to combine broad soft wash and a tighter highlight core.

**Assessment:** Black Pro-Mist is the least involved blend-style implementation. Pro-Mist adds directional gathering and highlight gating. Halation adds a spectral/emulsion model; Optical Printing Glow has the most involved multi-radius optical construction.

Source: [Diffusion source](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Color/EchelonFX_Diffusion.fx), [implementation selector](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Color/EchelonFX_Diffusion.fx#L54).

#### EchelonFX_HDR.fx

**Source metrics:** 1,517 lines; 7 direct includes; 11 passes.  
**Source Implementation selector:** Guided Range Recovery, Highlight Expansion, Adaptive Normalization.  
**Other selector:** shared Film Grain.

**Implementation analysis**

- **Guided Range Recovery** separates local base/detail through an edge-aware guided analysis, then reconstructs highlights and shadows using local response terms.
- **Highlight Expansion** inverse-tonemaps clipped/near-clipped highlights into higher headroom for a downstream tone operator to map back.
- **Adaptive Normalization** measures per-channel scene bounds over time and adapts normalization toward the display range with highlight/shadow-respect controls.

The 11-pass pipeline contains exposure statistics/adaptation/history stages, normalization min/max and history stages, guided-base preparation, and final composition. The architecture is substantially more stateful and multi-pass than Color Tone.

**Assessment:** Highlight Expansion is conceptually the narrowest reconstruction method. Adaptive Normalization adds temporal metering state. Guided Range Recovery has the most involved local edge-aware base/detail reconstruction in this effect. Their benefits are scene- and downstream-pipeline-dependent.

**Documentation discrepancy:** EFFECT_CATALOG.md describes a four-item list beginning with “None,” but the current source combo declaration at line 63 exposes only the three methods above. The report treats the current source selector as authoritative and records this as a catalog/source mismatch requiring documentation or UI reconciliation.

Source: [HDR source](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Color/EchelonFX_HDR.fx), [source selector](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Color/EchelonFX_HDR.fx#L63), [catalog HDR section](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/EFFECT_CATALOG.md#L1012).

### 4.4 Detail

#### EchelonFX_Clarity.fx

**Source metrics:** 714 lines; 4 direct includes; 1 pass.  
**Primary selector:** Midtone-Keyed Gather, Octave Punch, Blend-Curve Clarity.  
**Other selector:** shared Film Grain.

**Implementation analysis**

- **Midtone-Keyed Gather** is a classic clarity-style deviation from a wide local average, with a luminance-shaped mask that is neutral on uniform regions.
- **Octave Punch** gathers two rings at different spatial scales and mixes them using radius-shaped weights. A band-discrepancy gate suppresses halos when the scales disagree.
- **Blend-Curve Clarity** applies a soft-light-style curve to luminance. Its neutral midpoint gives an identity response on uniform areas.

**Assessment:** Blend-Curve Clarity is the simplest pointwise response. Midtone-Keyed Gather adds local spatial information. Octave Punch is the most sophisticated of the three because it compares two spatial bands and adds a halo-suppression condition.

Source: [Clarity source](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Detail/EchelonFX_Clarity.fx), [implementation selector](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Detail/EchelonFX_Clarity.fx#L47).

#### EchelonFX_LocalContrast.fx

**Source metrics:** 1,080 lines; 4 direct includes; 2 passes.  
**Primary selector:** Local Contrast, Contrast-Adaptive Detail Clamp, Noise-Aware Detail Recovery, Edge-Protective Kuwahara, CLAHE Luma Normalization, Amplitude-Gated Contrast, Exposure-Fusion Contrast.  
**Other selector:** shared Film Grain.

**Implementation analysis**

1. **Local Contrast** is a gated wide-radius unsharp-mask response.
2. **Contrast-Adaptive Detail Clamp** uses rational gain and an envelope clamp to control the amplified residual.
3. **Noise-Aware Detail Recovery** gates amplification according to noise evidence.
4. **Edge-Protective Kuwahara** uses variance-weighted quadrant means so the detail source respects local edge orientation.
5. **CLAHE Luma Normalization** performs per-block local range normalization using minimum/mean/maximum statistics, a contrast floor and optional S-curve.
6. **Amplitude-Gated Contrast** applies a piecewise-cosine gain curve over detail amplitude while avoiding edge amplification.
7. **Exposure-Fusion Contrast** combines exposure-weighted representations to recover detail across highlights and shadows.

The two-pass structure separates block-statistics preparation from the final Local Contrast stage.

**Assessment:** The first three are variants of local residual enhancement with progressively stronger protection. Kuwahara and CLAHE move into region/statistics-based processing. Exposure Fusion is the broadest multi-exposure reconstruction method and the most advanced option in this family.

Source: [Local Contrast source](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Detail/EchelonFX_LocalContrast.fx), [implementation selector](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Detail/EchelonFX_LocalContrast.fx#L53).

#### EchelonFX_Relief.fx

**Source metrics:** 1,054 lines; 3 direct includes; 1 pass.  
**Primary selector:** Color-Derived Relief, Depth-Gradient Relief, Directional Emboss, Smart Emboss (Contrast-Weighted), Parallax Height Relief.  
**Other selector:** shared Film Grain.

**Implementation analysis**

- **Color-Derived Relief** builds an edge-aware luminance heightfield normal and applies Lambert-style shading.
- **Depth-Gradient Relief** reconstructs a planar-proxy normal from the depth gradient and applies Lambert shading.
- **Directional Emboss** uses a second-difference profile steered by a selected light direction.
- **Smart Emboss** weights diagonal differences according to local contrast.
- **Parallax Height Relief** displaces screen-space UVs along a luminance-derived heightfield using occlusion-weighted stepping, slope micro-shading, and displacement-fade compositing.

**Assessment:** The first four are image-space shading/embossing approximations. Parallax Height Relief is the most sophisticated because it adds iterative heightfield displacement and visibility-like stepping. It is explicitly a screen-space approximation, not full geometry parallax occlusion mapping.

Source: [Relief source](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Detail/EchelonFX_Relief.fx), [implementation selector](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Detail/EchelonFX_Relief.fx#L36).

#### EchelonFX_Sharpening.fx

**Source metrics:** 1,283 lines; 4 direct includes; 1 pass.  
**Primary selector:** Adaptive Contrast, High-Pass Residual, Edge-Adaptive Amplification, Weighted Neural-Style Residual, Directional Edge Sharpening, Multi-Scale Residual, Robust Contrast Adaptive (RCAS), Variable-Sigma (NVGFE), Local-Laplacian Sharpen.  
**Other selector:** shared Film Grain.

**Implementation analysis**

- **High-Pass Residual** is the simplest plain unsharp-residual amplification.
- **Adaptive Contrast** gates an unsharp response by local contrast.
- **Edge-Adaptive Amplification** uses a contrast-adaptive filter in the CAS family.
- **Weighted Neural-Style Residual** uses a fixed hand-derived 3×3 weight pattern; the name describes the filter lineage and does not imply a trained runtime neural network.
- **Directional Edge Sharpening** uses orientation-selective five-tap filtering, local-contrast increase gating, and luminance-scaled strength.
- **Multi-Scale Residual** separates fine and coarse Gaussian residual bands and applies edge response and shadow recovery.
- **Robust Contrast Adaptive (RCAS)** uses a clip-solved negative-lobe sharpening kernel and a noise gate to control overshoot/ringing.
- **Variable-Sigma (NVGFE)** varies a 3×3 convolution's sigma and adds squared-range noise rejection plus highlight/shadow falloff.
- **Local-Laplacian Sharpen** remaps detail against a Gaussian base with a bounded sin/tanh response, avoiding the unconstrained ringing behavior of ordinary unsharp masks.

**Assessment:** High-Pass Residual is the baseline. Directional and Multi-Scale methods add spatially selective or frequency-separated response. RCAS and Variable-Sigma add strong noise/overshoot control. Local-Laplacian is the most elaborate remapping strategy because it shapes the detail residual through a bounded nonlinear response.

Source: [Sharpening source](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Detail/EchelonFX_Sharpening.fx), [implementation selector](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Detail/EchelonFX_Sharpening.fx#L99).

### 4.5 Lighting

#### EchelonFX_AmbientOcclusion.fx

**Source metrics:** 2,780 lines; 13 direct includes; 9 passes.  
**Primary deterministic selector:** Compact SSAO, Horizon-Weighted SSAO, Multi-Radius SSAO, Depth-Bilateral AO, Short-Range Contact AO, Ground-Truth GTAO, Thickness-Aware Bitmask GTAO, Solid-Angle GTAO, Multi-Layer GTAO, HBAO+.  
**Ray Tracing selector:** Stochastic Contact Rays, Long-Range Visibility Rays, Temporal Contact Rays, Exponential-March Contact Rays, Hi-Z Visibility Rays, Hemisphere Multi-Bounce Rays, Temporal Hi-Z Visibility Rays.  
**Other selector:** shared Film Grain.

**Implementation analysis**

AO exposes two distinct selector families. The primary selector chooses the deterministic screen-space estimator; Enable Ray Tracing activates a separate ray-marched visibility estimator family.

Deterministic variants:
1. **Compact SSAO** is the baseline compact depth-neighborhood estimator.
2. **Horizon-Weighted SSAO** weights occlusion according to sampled depth horizons.
3. **Multi-Radius SSAO** adds multiple spatial radii to retain both contact and broader shadowing.
4. **Depth-Bilateral AO** rejects samples across depth discontinuities.
5. **Short-Range Contact AO** focuses on small-scale contact darkening.
6. **Ground-Truth GTAO** evaluates horizon/slice visibility using a GTAO-style integration.
7. **Thickness-Aware Bitmask GTAO** includes estimated depth thickness in its bitmask horizon tests.
8. **Solid-Angle GTAO** integrates the subtended blocker horizon angle directly, producing a smoother/less contrasty angular response.
9. **Multi-Layer GTAO** combines two GTAO estimates at broad and contact radii using multiplicative visibility composition.
10. **HBAO+** provides an additional horizon-based AO implementation in the current source selector.

Ray-traced variants:
1. **Stochastic Contact Rays** traces a linear-stride cosine-distributed visibility ray over the local occlusion-radius footprint.
2. **Long-Range Visibility Rays** extends reach to 2.5x using receiver-front-loaded quadratic stride and fewer rays.
3. **Temporal Contact Rays** accumulates the stochastic estimator over frames via the shared Framework motion-vector provider.
4. **Exponential-March Contact Rays** front-loads near-field march steps through the exponential stride law and applies distance falloff.
5. **Hi-Z Visibility Rays** traverses a manually generated min-depth pyramid. Conservative leaps skip empty depth intervals.
6. **Hemisphere Multi-Bounce Rays** traces a secondary cosine ray after a primary hit and combines the resulting visibility.
7. **Temporal Hi-Z Visibility Rays** combines the hierarchical Hi-Z marcher with the temporal history path.

The pass chain creates six min-depth pyramid levels, estimates AO, composites the result, and stores temporal history. This is a significant structural distinction from compact one-pass filters.

**Assessment:** Multi-Layer GTAO is the strongest deterministic composition; the ray-traced family is more advanced overall. Temporal Hi-Z Visibility Rays combines two expensive dimensions: hierarchical depth traversal and temporally validated history. Hemisphere Multi-Bounce Rays adds secondary transport, but it does not provide temporal stability by itself.

**Documentation discrepancy:** The current source declares ten deterministic implementations, including HBAO+ at index 9. The current EFFECT_CATALOG.md says “9 variants” and lists only indices 0–8. The source tooltip also lists the tenth HBAO+ option, so this is a catalog omission rather than an unexplained parser artifact.

Source: [Ambient Occlusion source](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Lighting/EchelonFX_AmbientOcclusion.fx), [primary selector](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Lighting/EchelonFX_AmbientOcclusion.fx#L131), [Ray Tracing selector](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Lighting/EchelonFX_AmbientOcclusion.fx#L489), [catalog AO section](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/EFFECT_CATALOG.md#L1445).

#### EchelonFX_GlobalIllumination.fx

**Source metrics:** 2,229 lines; 14 direct includes; 6 passes.  
**Primary deterministic selector:** Fast Neighborhood, Depth-Weighted Gather, Diffuse Color Bleed, Edge-Aware Clamped Gather, Multi-Scale Edge-Aware Indirect, Light-Source Emitter Gather.  
**Ray Tracing selector:** Diffuse Rays, Diffuse Rays + Hit Bounce, Temporal Diffuse Rays, Glossy VNDF Rays.  
**Other selector:** shared Film Grain.

**Implementation analysis**

The deterministic gather family ranges from a simple local neighborhood to scale- and content-aware indirect radiance:
1. **Fast Neighborhood** uses a compact radial neighborhood with soft depth rejection.
2. **Depth-Weighted Gather** increases the gather reach and tightens depth-based rejection.
3. **Diffuse Color Bleed** transfers the chroma of nearby surfaces into the indirect estimate.
4. **Edge-Aware Clamped Gather** adds luminance-edge weighting and clamps extreme neighboring contributions.
5. **Multi-Scale Edge-Aware Indirect** combines three radial bands to retain both near and broader indirect contributions.
6. **Light-Source Emitter Gather** treats bright neighbors above an emitter threshold as radiance sources.

The separate ray-traced family is:
1. **Diffuse Rays:** each validated ray hit contributes the hit pixel's radiance with distance falloff.
2. **Diffuse Rays + Hit Bounce:** each hit adds a small brightness-weighted neighborhood estimate as a bounded approximate second bounce.
3. **Temporal Diffuse Rays:** accumulates diffuse ray estimates through the shared Framework motion provider to resolve stochastic noise over time.
4. **Glossy VNDF Rays:** samples a GGX visible-normal distribution function (VNDF), retaining grazing-angle energy that a basic cosine-hemisphere sampler can lose.

Additional systems include optional screen-space indirect lighting, bent-normal guidance from AO, cross-effect reflection radiance, albedo and vegetation confidence, firefly/contribution limiting, spatial filtering, and Oklab-aware distance/temporal blending.

The six passes copy the source scene, respond to motion-anchored gather offsets, estimate, composite, store history, and store gather-offset metadata.

**Assessment:** Light-Source Emitter Gather is the broadest deterministic model because it identifies high-radiance emitters instead of treating every neighboring sample as a generic diffuse contributor. Glossy VNDF Rays is the most sophisticated ray-distribution model. Temporal Diffuse Rays is the temporal-stability branch; its extra frame state is a different complexity dimension from VNDF sampling itself.

Source: [Global Illumination source](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Lighting/EchelonFX_GlobalIllumination.fx), [primary selector](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Lighting/EchelonFX_GlobalIllumination.fx#L142), [Ray Tracing selector](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Lighting/EchelonFX_GlobalIllumination.fx#L489), [catalog GI section](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/EFFECT_CATALOG.md#L1559).

#### EchelonFX_Reflections.fx

**Source metrics:** 3,328 lines; 10 direct includes; 4 passes.  
**Primary selector:** Stochastic SSR, Adaptive Thickness SSR, Linear Trace SSR, Exponential Trace SSR, Glossy Blend SSR, Hi-Z Conservative SSR.  
**Other selector:** shared Film Grain.

**Implementation analysis**

Reflections is a screen-space reflection (SSR) effect. All six choices are variants of a depth-buffer reflection marcher and hit-resolution method:
1. **Stochastic SSR** uses a jittered view-space mirror march, dynamic two-band thickness acceptance, bisection refinement and distance/edge fades.
2. **Adaptive Thickness SSR** adjusts hit thickness using grazing angle, ray step and ray depth, and adds surface-target gating and UV-space hit refinement.
3. **Linear Trace SSR** uses a simpler perspective-scaled linear mirror march with first-hit-wins acceptance; higher quality tiers add crossing refinement.
4. **Exponential Trace SSR** increases stride through the march, uses a stratified/jittered phase, and applies graze and distance fades with Fresnel response.
5. **Glossy Blend SSR** combines mirror and hemisphere directions according to roughness, using decorrelated sampling dimensions and implementation-specific stride presets.
6. **Hi-Z Conservative SSR** uses a direct-depth DDA traversal in corrected pixel-scaled view space, snapped cell-crossing strides, a dedicated thickness/roughness prepass, conservative multi-window hit tests and normal-disagreement gating.

The four passes are SSRThickness, SSREstimate, SSRComposite and SSRStoreHistory. The Hi-Z Conservative method uses an RTF prepass target. The temporal resolve uses the shared motion/history infrastructure rather than each reference algorithm's own private flow texture.

**Assessment:** Linear Trace is the simplest marcher. Exponential Trace and Stochastic SSR add stride/jitter sophistication. Adaptive Thickness adds a more involved hit-acceptance model. Glossy Blend adds roughness-driven directional sampling. Hi-Z Conservative SSR is the most complex single reflection path because it couples a preprocessing texture, DDA cell traversal, thickness continuity and conservative hit tests.

**Limitation:** SSR cannot show off-screen or hidden geometry. The Hi-Z option is not a full scene depth hierarchy for hardware ray tracing; it is a screen-space depth traversal method. It directly reads depth and does not require AO's min-depth pyramid.

Source: [Reflections source](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Lighting/EchelonFX_Reflections.fx), [implementation selector](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Lighting/EchelonFX_Reflections.fx#L130), [catalog Reflections section](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/EFFECT_CATALOG.md).

#### EchelonFX_VirtualLights.fx

**Source metrics:** 2,620 lines; 13 direct includes; 3 passes.  
**Ray Tracing selector:** Binary Occlusion Rays, Standard Ray Tracing (Light-Shaft Occlusion), Volumetric Raymarching.  
**Other selectors:** shared Film Grain and Chromatic Aberration.

**Implementation analysis**

Virtual Lights places three configurable lights in a depth-aware screen/view-space representation. Each light has its own position, color, intensity, softness, bloom, luminance response and animation/positioning behavior. The light contribution is adapted to the scene and optionally anchored over time.

Its Ray Tracing selector changes the visibility and light-collection model:
1. **Binary Occlusion Rays** uses a deterministic low-cost march. A blocker is treated as fully lit/occluded.
2. **Standard Ray Tracing (Light-Shaft Occlusion)** uses a depth-shell blocker so thin and shallow blockers can attenuate light partially rather than switching abruptly between fully visible and fully blocked.
3. **Volumetric Raymarching** adds Beer-Lambert attenuation and in-scattered scene-light collection along unblocked portions of the ray.

Adaptive Sampling can allocate probes by fixed quality, depth/edge complexity, frame-time guard, or a hybrid of those signals. World-space/motion-anchored light placement consumes the Framework motion publication rather than creating an independent general-purpose motion-vector provider.

**Assessment:** Binary Occlusion is the low-cost path; Standard Ray Tracing improves blocker response; Volumetric Raymarching is the most involved of the three because it gathers radiance and integrates attenuation, not only visibility.

Source: [Virtual Lights source](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Lighting/EchelonFX_VirtualLights.fx), [Ray Tracing selector](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Lighting/EchelonFX_VirtualLights.fx#L1381), [CA selector](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Lighting/EchelonFX_VirtualLights.fx#L1478).

### 4.6 Reconstruction

#### EchelonFX_AtrousDenoiser.fx

**Source metrics:** 618 lines; 3 direct includes; 3 passes.  
**Primary selector:** Standard 1/2/4, Conservative 0.75/1.5/3, Wide 2/4/8.

**Implementation analysis**

This effect performs three edge-aware à-trous-inspired iterations at dilations selected by the Implementation combo. It uses two pooled half-resolution RGBA16F scratch buffers and a three-stage pass chain. Quality levels increase the B-spline kernel support (3×3, 5×5 and 7×7 families) and blend strength.

The Implementation choices do **not** choose different denoising algorithms. They select the dilation schedule:
- Standard 1/2/4.
- Conservative 0.75/1.5/3.
- Wide 2/4/8.

**Assessment:** These three options are spacing/coverage variants of the same three-pass filter. They should not be represented as three increasingly advanced algorithms. Quality determines the filter support; Implementation determines the inter-pass sampling dilation. This implementation is explicitly à-trous-inspired and is not a full SVGF pipeline or a signal-aware ray-tracing denoiser.

Source: [Atrous Denoiser source](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Reconstruction/EchelonFX_AtrousDenoiser.fx), [implementation selector](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Reconstruction/EchelonFX_AtrousDenoiser.fx#L38).

#### EchelonFX_SpatialAA.fx

**Source metrics:** 632 lines; 1 direct include; 1 pass.  
**Primary selector:** Luma Edge AA, Color Edge AA, Soft Spatial AA, Directional 8-Tap Resolve, SMAA-Style Edge Detect.

**Implementation analysis**

- **Luma Edge AA** detects local luma range and blends a weighted spatial average.
- **Color Edge AA** detects per-channel color range, which can catch chromatic edges that luma-only analysis underweights.
- **Soft Spatial AA** uses a softer weighted neighborhood that includes the center sample.
- **Directional 8-Tap Resolve** resolves over eight neighbors along the direction perpendicular to the detected edge gradient.
- **SMAA-Style Edge Detect** uses a luma cross, dominant gradient direction, second-order pattern discrimination (U/L/Z-like patterns), and a subpixel offset blend.

Depth-aware edge gating can suppress smoothing across foreground/background discontinuities. The SMAA-style selector has the most sophisticated pattern classification and subpixel positioning in this file.

**Assessment:** Luma and Color Edge AA are compact local filters. Directional 8-Tap is more spatially selective. SMAA-Style Edge Detect is the most advanced selector in this single-pass family.

Source: [Spatial AA source](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Reconstruction/EchelonFX_SpatialAA.fx), [implementation selector](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Reconstruction/EchelonFX_SpatialAA.fx#L31).

#### EchelonFX_SpatialDenoiser.fx

**Source metrics:** 570 lines; 2 direct includes; 1 pass.  
**Primary selector:** Cross-Bilateral 5-Tap, Atrous-Inspired 9-Tap, Impulse / Firefly Clamp, Variance-Guided Adaptive Filter.

**Implementation analysis**

- **Cross-Bilateral 5-Tap** combines the center and four axial neighbors with rational bilateral weights.
- **Atrous-Inspired 9-Tap** applies one sparse 3×3 wavelet-style neighborhood pass. It is not the iterative multi-pass à-trous filter in AtrousDenoiser.
- **Impulse / Firefly Clamp** detects isolated high-frequency outliers using a robust local estimate derived from the axial neighbors.
- **Variance-Guided Adaptive Filter** estimates local first/second moments and filters flat regions more strongly while preserving the center signal near high-contrast detail.

**Assessment:** Cross-Bilateral is the most conventional edge-aware baseline. The 9-Tap option increases support, Impulse Clamp targets outlier noise, and Variance-Guided Adaptive is the most content-adaptive implementation.

Source: [Spatial Denoiser source](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Reconstruction/EchelonFX_SpatialDenoiser.fx), [implementation selector](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Reconstruction/EchelonFX_SpatialDenoiser.fx#L32).

#### EchelonFX_TemporalStabilization.fx

**Source metrics:** 951 lines; 5 direct includes; 4 passes.  
**Modes:** Temporal Stabilization, Motion Blur (Estimated Flow), Filtered Motion Blur. There is no selector literally labelled Implementation.

**Implementation analysis**

- **Temporal Stabilization** reprojects validated previous-frame color using the shared Framework motion vector publication, depth and history validity. History is clamped/rejected when confidence, depth, motion or current-frame evidence is insufficient.
- **Motion Blur (Estimated Flow)** converts the estimated current-to-previous flow into a screen-space blur response. It is not true object velocity from game geometry.
- **Filtered Motion Blur** uses a shutter-angle-style filtered gather with velocity clipping, depth rejection, R2 jitter and asymmetric shutter weighting.

The effect exposes motion confidence, history weight, adaptive feedback, history clamp modes, motion-aligned clamp, motion decay and disocclusion rescue. Its persistent color/depth history must not be pooled because the texture contents deliberately survive from frame to frame.

**Assessment:** This file's main complexity is temporal correctness, not a large spatial kernel. Temporal Stabilization adds reprojection and history rejection; Filtered Motion Blur adds a more involved spatial gather over estimated flow. The source deliberately consumes the Framework motion provider, not a local independent flow estimator.

Source: [Temporal Stabilization source](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Reconstruction/EchelonFX_TemporalStabilization.fx), [catalog Temporal Stabilization section](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/EFFECT_CATALOG.md).

## 5. Cross-cutting implementation families

### 5.1 Chromatic Aberration

The Framework and local CA-capable effects expose a shared selector with six entries:

| Mode | Method | Relative sampling cost / complexity |
|---|---|---|
| None | Returns the unmodified source before displaced sampling | No-op; cheapest |
| RGB Shift | Radial red/blue channel displacement around the screen center | Two displaced channel fetches |
| Radial Zoom | Red/blue samples are moved using opposing radial scale factors | Two displaced channel fetches; similar cost class to RGB Shift |
| Lens Profile | Aspect-corrected radial displacement with a power-law radius response | Two displaced channel fetches plus radial/power math |
| Spectral Dispersion | Seven wavelength-weighted samples with a Cauchy-like wavelength displacement | Seven color samples; physically ordered spectral spread |
| Spectral Fringe | Eight radial samples with per-channel hue weights | Eight color samples; broad multi-sample fringe |

The mode ordering above is a rough implementation-cost progression, not a visual-quality score. RGB Shift and Radial Zoom are close in cost. Lens Profile adds a more involved radial distortion model but still uses only two displaced color samples. Spectral Dispersion and Spectral Fringe pay for multiple samples in exchange for a richer fringe.

The shared helper normalizes the spectral contribution per channel so a flat input does not acquire a spurious color cast. The None path returns the original source before the expensive sample path, which is the intended exact bypass.

Source: [Chromatic Aberration core](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Core/EchelonFX_ChromaticAberration.fxh#L59).

### 5.2 Film Grain

Film Grain is one shared synthesis family. The current source selectors expose ten entries including None, and the current shader source includes Correlated Grain as the final entry. The catalog text describes the following established methods:

- **Emulsion:** temporally stable bilinear value-noise cell field.
- **Digital Sensor:** Box-Muller Gaussian sensor noise in a quasi-HDR round trip to preserve highlight headroom.
- **Energy Conservative:** gamma-shaped zero-mean white noise.
- **Rotated Perlin:** multiple rotated 3D Perlin fields with slow drift.
- **Gaussian Multiplicative:** multiplicative Gaussian gain around one.
- **Density Perlin:** layered Perlin noise with density shaping and a highlight response trick.
- **Quantized Halide:** stochastic quantization grain.
- **Simplex Gradient:** simplex gradient noise with per-channel anti-clipping protection.
- **Correlated Grain:** present in the current source combo, but missing from the current human-readable catalog's item list.
- **None:** exact bypass.

All grain methods share Amount, Size, Anchor, Shadow Reach, Highlight Reach and Color Decorrelation controls. A zero amount or None selection is intended to bypass the noise evaluation. The per-effect grain selector is a local override of the same common implementation family, not a separate grain engine in every effect.

Source: [Film Grain core](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Core/EchelonFX_FilmGrain.fxh#L55), [Framework grain selector](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Core/EchelonFX_Framework.fx#L157).

### 5.3 Motion Vectors and temporal history

The motion-vector estimator is a Framework-owned service with four alternatives: Same-Pixel Validation, Nine-Point Local Match, Coarse-to-Fine Pyramid, and Quantized Quarter-Res. These differ in search footprint, resolution, subpixel precision and the handling of ambiguous candidate matches.

Consumers use the same published contract:
- validate that the provider published this frame;
- read vector, confidence and validity;
- map the current UV to previous-frame UV;
- reject or reduce history when confidence, depth, motion or disocclusion checks fail;
- clamp old history against the current local range/moments;
- blend the remaining accepted history.

The motion helper contains publication freshness, reprojection and velocity helpers. The temporal history helper contains store-time clamp and shared temporal resolve logic. AO, GI and Reflections use this infrastructure for temporally resolved estimates. Temporal Stabilization consumes it as its main operating mode. Virtual Lights uses motion data for spatial anchoring. A consumer-side Motion Vectors group controls acceptance and history response; it does not create a new Framework-independent field of object velocities.

This is screen-space optical flow estimated from consecutive frames. It is not guaranteed per-object motion from engine geometry. Fast object motion, occlusion changes, lighting changes, animation noise and depth-buffer discontinuities can all reduce correspondence confidence.

Sources: [Framework motion selector](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Core/EchelonFX_Framework.fx#L467), [motion helper](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Core/EchelonFX_Motion.fxh#L303), [temporal history helper](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Core/EchelonFX_RayTracingTemporal.fxh#L339).

### 5.4 Shared volumetric ray transport

Dust and Fog share the same volumetric helper implementation. Its primary march:
- walks from receiver to a selected screen-space anchor;
- samples scene depth and color;
- tests each sample against the receiver's depth shell;
- integrates Beer-Lambert transmittance over each stride;
- accumulates in-scattered light weighted by midpoint transmittance;
- uses linear, quadratic, or exponential stride distributions;
- accepts a bounded jitter phase;
- limits the primary step count to eight.

The Volumetric Path Tracing implementation extends this base march with at most two secondary bounce segments, two samples per segment, a Henyey-Greenstein phase-sampled direction, and Russian-roulette continuation controlled by single-scattering albedo. The Hybrid implementation is a distinct composition of screen-space march evidence and an analytic single-scatter integral.

These are sophisticated screen-space transport approximations, not unrestricted volumetric path tracing through a full scene representation. Their bounded loops and bounded secondary work keep the workload predictable. The source contains a Shader Model 3 path that keeps constant-index fully unrolled loops, while newer shader models can use bounded dynamic loops.

Source: [Volumetric ray-tracing core](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Core/EchelonFX_RayTracingVolumetric.fxh#L81).

## 6. Complexity ranking: basic to advanced

### 6.1 Ranking criteria

The ranking is an engineering complexity classification, not a claim that one named algorithm is always higher quality. The principal dimensions are:
- **Sampling footprint:** one pixel, small neighborhood, multi-ring, aperture, or ray path.
- **Geometry reasoning:** color/luma only, depth edge protection, reconstructed view-space geometry, horizon/normal analysis, depth traversal.
- **State:** stateless spatial processing versus temporal reprojection and persistent history.
- **Transport:** direct visibility or gather versus secondary rays and multiple scattering.
- **Pipeline cost:** one pass versus staged reductions, intermediate buffers and multi-frame history.

### 6.2 Cross-suite complexity tiers

| Tier | Complexity class | Typical implementation techniques | Examples in EchelonFX |
|---|---|---|---|
| 0 | Identity / bypass | No filtering or transformation | Color Tone Off; Film Grain None; Chromatic Aberration None; zero-strength paths |
| 1 | Direct transform / small local response | Pointwise tone curves, channel remaps, simple finite differences, compact edge or residual operation | Tone Mapping operators; RGB Shift; Radial Zoom; High-Pass Residual; Directional Emboss; Luma Edge AA |
| 2 | Fixed small-neighborhood filter | Small tap set, bilateral weights, local clamping or edge test | Cross-Bilateral 5-Tap; Impulse / Firefly Clamp; Compact SSAO; Fast Defocus; basic SSAO/GI neighborhoods |
| 3 | Wider or multi-scale spatial filter | Multiple rings, multi-radius gather, separable or down/up blur, more extensive kernel support | Multi-Radius SSAO; Octave Punch; Dual-Filter Bloom; Multi-Scale Bloom; Atrous Denoiser; Multi-Scale Residual sharpening |
| 4 | Depth-/geometry-aware reconstruction | CoC classification, normals/horizons, aperture shapes, local statistics, parallax or subpixel pattern analysis | GTAO/HBAO+; Polygonal/Anamorphic Bokeh; CLAHE; Kuwahara; SMAA-Style AA; Parallax Height Relief |
| 5 | Screen-space ray marching | Per-pixel ray direction, depth-buffer traversal, hit tolerance and distance attenuation | Basic AO rays; GI diffuse rays; Linear/Exponential SSR; Standard Virtual-Light occlusion; volumetric screen-space path march |
| 6 | Hierarchical, stochastic or temporally reconstructed estimator | Min-depth pyramid/DDA, stochastic directional sampling, VNDF, temporal reprojection/history validation, adaptive ray budgets | Hi-Z Visibility Rays; Hi-Z Conservative SSR; Glossy VNDF GI; Temporal Contact Rays; Temporal Stabilization; Temporal Diffuse Rays |
| 7 | Multiple transport / composite volumetric estimator | Secondary ray segments, sampled phase functions, multiple scattering, analytic+sampled transport merge | Hemisphere Multi-Bounce AO; Volumetric Path Tracing; Hybrid Screen-Space + Volumetric |

**Important qualification:** Tiers 5–7 are not a universal performance ladder. Temporal history can cost more memory but reduce the number of samples needed per frame. Hi-Z can reduce ray-march work but requires an additional reduction pyramid. Multi-bounce improves transport coverage but adds secondary samples. A performance-aware default may intentionally choose a lower tier.

### 6.3 Within-family rankings

The sequences below order each family by the approximate increase in algorithmic or pipeline sophistication. Where modes are primarily trade-offs rather than strict supersets, that is stated explicitly.

#### Depth of Field

Fast Defocus  
→ Foreground/Background Separated  
→ Soft Circle of Confusion  
→ Polygonal Bokeh  
→ Anamorphic Bokeh  
→ Physically-based Bokeh

The main increase is from simple depth-ramp blur, to near/far layer management, to tap-specific CoC weighting, to shaped apertures, and finally to thin-lens CoC asymmetry. Polygonal and Anamorphic Bokeh are different aperture models, not a universal quality ordering; physically-based Bokeh has the strongest optical model.

#### Ambient Occlusion — deterministic

Compact SSAO  
→ Horizon-Weighted SSAO  
→ Short-Range Contact AO / Depth-Bilateral AO  
→ Multi-Radius SSAO  
→ Ground-Truth GTAO / HBAO+  
→ Thickness-Aware Bitmask GTAO  
→ Solid-Angle GTAO  
→ Multi-Layer GTAO

This is a practical complexity progression, not a proven frame-time order. HBAO+, GTAO and bitmask methods use distinct horizon models. Solid-Angle GTAO changes the integration form, while Multi-Layer GTAO composes two scales and is the broadest deterministic architecture.

#### Ambient Occlusion — ray-traced

Stochastic Contact Rays  
→ Long-Range Visibility Rays / Exponential-March Contact Rays  
→ Hi-Z Visibility Rays  
→ Hemisphere Multi-Bounce Rays  
→ Temporal Contact Rays  
→ Temporal Hi-Z Visibility Rays

Long-range and exponential stepping are different stride/reach trade-offs and should be viewed as siblings. Hi-Z adds a min-depth hierarchy. Multi-Bounce adds secondary visibility transport. Temporal variants add the separate cost and quality dimension of frame history; Temporal Hi-Z combines that stateful resolve with hierarchical traversal.

#### Global Illumination — deterministic

Fast Neighborhood  
→ Depth-Weighted Gather  
→ Diffuse Color Bleed  
→ Edge-Aware Clamped Gather  
→ Multi-Scale Edge-Aware Indirect  
→ Light-Source Emitter Gather

The final two increase spatial/content reasoning. Emitter Gather is not necessarily always slower than Multi-Scale: it adds radiance classification, while Multi-Scale expands the gather footprint. They are different advanced strategies.

#### Global Illumination — ray-traced

Diffuse Rays  
→ Diffuse Rays + Hit Bounce  
→ Temporal Diffuse Rays  
→ Glossy VNDF Rays

Hit Bounce adds a bounded second-bounce approximation. Temporal Diffuse Rays adds a history path. Glossy VNDF Rays is the most sophisticated sampling distribution, but temporal accumulation and VNDF sampling are orthogonal features; the former adds state, the latter improves the physically motivated glossy direction distribution.

#### Reflections

Linear Trace SSR  
→ Exponential Trace SSR  
→ Stochastic SSR  
→ Adaptive Thickness SSR  
→ Glossy Blend SSR  
→ Hi-Z Conservative SSR

This is an approximate algorithmic ranking. The Linear marcher is the simplest baseline. Exponential stepping and stochastic phase alter coverage. Adaptive Thickness adds hit acceptance logic. Glossy Blend samples a roughness-dependent direction family. Hi-Z Conservative uses an additional RTF prepass, DDA cell traversal and conservative multi-window hit tests. The Stochastic and Adaptive Thickness methods can trade places for different settings because stochastic phase is not a strict superset of adaptive thickness.

#### Volumetric Fog / Dust — shared Ray Tracing family

Screen-Space Path March  
→ Exponential-Stride Path March / Long-Range Scatter Rays  
→ Hybrid Screen-Space + Volumetric  
→ Volumetric Path Tracing

The first is the base march. Exponential and Long-Range are stride/reach variants, not strictly ordered against each other. Hybrid adds an analytic single-scatter integral. Volumetric Path Tracing adds bounded phase-sampled secondary scattering and Russian-roulette continuation; it is the highest-complexity transport model in the current suite.

#### Virtual Lights — Ray Tracing

Binary Occlusion Rays  
→ Standard Ray Tracing (Light-Shaft Occlusion)  
→ Volumetric Raymarching

The sequence moves from binary visibility to partial depth-shell attenuation and then to attenuation plus gathered in-scattered scene radiance.

#### Spatial Anti-Aliasing

Luma Edge AA  
→ Color Edge AA  
→ Soft Spatial AA  
→ Directional 8-Tap Resolve  
→ SMAA-Style Edge Detect

The final method performs the most detailed local pattern classification and subpixel edge positioning. Directional 8-Tap is a distinct directional resolve, not a lower-quality implementation of SMAA.

#### Spatial Denoising

Cross-Bilateral 5-Tap  
→ Atrous-Inspired 9-Tap  
→ Impulse / Firefly Clamp  
→ Variance-Guided Adaptive Filter

The last two are not just wider kernels: they add robust outlier or local-variance reasoning.

#### Sharpening

High-Pass Residual  
→ Adaptive Contrast  
→ Edge-Adaptive Amplification  
→ Weighted Neural-Style Residual  
→ Directional Edge Sharpening  
→ Multi-Scale Residual  
→ Variable-Sigma (NVGFE) / Robust Contrast Adaptive (RCAS)  
→ Local-Laplacian Sharpen

The RCAS and Variable-Sigma methods are different advanced noise/overshoot-control strategies; their relative cost is implementation- and compiler-dependent. Local-Laplacian is placed last for its bounded nonlinear remapping of detail against a Gaussian base, not because it is guaranteed to be the best-looking sharpener on every input.

#### Local Contrast

Local Contrast  
→ Contrast-Adaptive Detail Clamp  
→ Noise-Aware Detail Recovery  
→ Amplitude-Gated Contrast  
→ Edge-Protective Kuwahara  
→ CLAHE Luma Normalization  
→ Exposure-Fusion Contrast

Kuwahara and CLAHE add region/statistics-based analysis; Exposure Fusion combines multi-exposure representations and is the broadest reconstruction model.

#### Bloom

Dual-Filter Bloom  
→ Multi-Scale Bloom  
→ Orton Glow  
→ HDR Highlight Bloom

Dual-Filter is the low-cost wide blur. Multi-Scale adds the more explicit staged diffusion chain. Orton introduces luminance-modulated radius and photographic compositing. HDR Highlight Bloom layers highlight roll-off and tone mapping onto multi-scale bloom. This is not a strict visual-quality order.

#### Diffusion

Black Pro-Mist  
→ Pro-Mist / Soft FX  
→ Vintage Film Halation  
→ Optical Printing Glow

Black Pro-Mist is the simplest contrast/halation blend. Pro-Mist adds highlight-keyed gathering. Vintage Film Halation adds spectral red backscatter. Optical Printing Glow uses cascaded multi-radius optical passes.

#### Clarity

Blend-Curve Clarity  
→ Midtone-Keyed Gather  
→ Octave Punch

Octave Punch has two scale bands and an agreement-based halo-suppression gate.

#### Relief

Directional Emboss  
→ Smart Emboss (Contrast-Weighted)  
→ Color-Derived Relief / Depth-Gradient Relief  
→ Parallax Height Relief

The first two use local image differences. The next pair derive a surface-normal-like signal from color or depth. Parallax Height Relief adds heightfield displacement and occlusion-weighted stepping.

#### HDR

Highlight Expansion  
→ Adaptive Normalization  
→ Guided Range Recovery

This is a conceptual complexity order: highlight expansion is a targeted inverse-tonemap reconstruction; adaptive normalization measures scene bounds over time; guided recovery adds local edge-aware base/detail decomposition. The exact order of GPU cost should be measured rather than inferred from the names.

#### Chromatic Aberration

RGB Shift / Radial Zoom  
→ Lens Profile  
→ Spectral Dispersion  
→ Spectral Fringe

The first two use two displaced channel samples, with Lens Profile adding a radial power model. Spectral Dispersion uses seven wavelength samples; Spectral Fringe uses an eight-tap sweep. Spectral Dispersion versus Spectral Fringe is a trade-off between wavelength-driven refraction and stylized tap weighting, not a visual-quality ranking.

#### Motion Vectors

Same-Pixel Validation  
→ Quantized Quarter-Res  
→ Nine-Point Local Match  
→ Coarse-to-Fine Pyramid

Same-Pixel has no search. Quantized Quarter-Res adds a reduced-resolution estimate but deliberately quantizes the result. Nine-Point performs the bounded local match at full resolution with optional subpixel refinement. Coarse-to-Fine handles larger displacements through multi-resolution search. The two middle methods trade precision, coverage and cost; this order is about estimator sophistication rather than guaranteed performance.

#### Film Grain

The current selector is not a single linear quality ladder. Emulsion, Digital Sensor, Energy Conservative, Rotated Perlin, Gaussian Multiplicative, Density Perlin, Quantized Halide, Simplex Gradient and Correlated Grain represent different noise-generation lineages and statistics. The most meaningful grouping is:
- compact/stable procedural noise: Emulsion and Energy Conservative;
- Gaussian/sensor-domain synthesis: Digital Sensor and Gaussian Multiplicative;
- structured gradient fields: Rotated Perlin, Density Perlin and Simplex Gradient;
- quantization/emulsion response: Quantized Halide;
- additional correlated-noise variant: Correlated Grain.

The source does not provide a defensible universal quality/cost ordering for all grain modes. A measured GPU-cost table and image-statistics comparison would be more meaningful than forcing an ordinal sequence.

#### Temporal Stabilization

Temporal Stabilization  
→ Motion Blur (Estimated Flow)  
→ Filtered Motion Blur

The first mode uses reprojected history, validation and clamping. The motion-blur modes convert estimated flow into a spatial shutter response; Filtered Motion Blur adds a filtered gather and more sophisticated weighting. This ordering concerns algorithm breadth, not the quality of a final image. The effect depends on the Framework motion provider and does not receive guaranteed engine-object velocities.

#### Atrous Denoiser

Standard 1/2/4, Conservative 0.75/1.5/3 and Wide 2/4/8 are **not a basic-to-advanced ranking**. They are alternative dilation schedules for the same three-pass à-trous-inspired filter. The wider schedule reaches larger spatial separations; the conservative schedule keeps neighboring iterations closer. Quality separately changes the B-spline kernel support.

### 6.4 Highest-complexity implementations in the suite

From the combined spatial, temporal and transport dimensions, the strongest candidates for the top end of the current implementation set are:

1. **Volumetric Path Tracing (Dust/Fog):** shared bounded primary transport plus phase-sampled secondary scattering with Russian-roulette continuation.
2. **Hi-Z Conservative SSR:** additional thickness/roughness prepass, depth DDA traversal, conservative cell crossing and sophisticated hit acceptance.
3. **Temporal Hi-Z Visibility Rays (AO):** hierarchical min-depth visibility traversal plus shared motion/history reprojection.
4. **Glossy VNDF Rays (GI):** GGX visible-normal sampling for a physically motivated glossy lobe, retaining grazing-angle energy.
5. **Multi-Layer GTAO:** separate contact and broad-radius horizon estimates composed as visibility.
6. **Filtered Motion Blur / Temporal Stabilization:** shared flow, temporal reprojection, confidence/validity checks, depth rejection, history clamp and filtered shutter reconstruction.
7. **Adaptive Lens pipeline:** the largest explicit render-pass chain (38) combining independent optical stages, blur pyramids, shaft tracking, saved pivot and motion-response history.

These are not interchangeable winners. Volumetric Path Tracing leads in transport complexity; Hi-Z Conservative SSR leads in depth-traversal/hit-test sophistication; Temporal Stabilization leads in temporal history architecture; Adaptive Lens leads in pass-chain breadth.

## 7. Per-file implementation inventory at a glance

| Effect file | Main implementation choices | Additional implementation systems | Passes |
|---|---|---|---:|
| Framework | Motion: 4 methods | Film Grain; Chromatic Aberration; global services | 14 |
| Adaptive Lens | Lens Dirt / Flare / Vignette components | Film Grain; Chromatic Aberration; flare/shaft/vignette temporal sub-pipelines | 38 |
| Depth of Field | 6 DoF models | Film Grain; Chromatic Aberration | 6 |
| Volumetric Dust | Haze / Motes / Composite | 5 volumetric RT methods; Film Grain | 1 |
| Volumetric Fog | 4 fog density models | 5 volumetric RT methods; Film Grain | 1 |
| Bloom | 4 bloom models | Film Grain | 7 |
| Color Tone | 3 pipeline modes; 8 tone operators | 3D LUT; Film Grain | 1 |
| Diffusion | 4 optical diffusion/halation models | Film Grain | 2 |
| HDR | 3 range reconstruction models in source | Exposure history; Film Grain | 11 |
| Clarity | 3 clarity models | Film Grain | 1 |
| Local Contrast | 7 contrast/detail models | Block-statistics stage; Film Grain | 2 |
| Relief | 5 relief/emboss models | Depth/color heightfield; Film Grain | 1 |
| Sharpening | 9 sharpening models | Film Grain | 1 |
| Ambient Occlusion | 10 deterministic AO methods | 7 RT estimators; motion/history; Hi-Z; Film Grain | 9 |
| Global Illumination | 6 deterministic gather methods | 4 RT estimators; indirect lighting; motion/history; Film Grain | 6 |
| Reflections | 6 SSR methods | shared temporal history; Chromatic Aberration / Film Grain overrides | 4 |
| Virtual Lights | 3 virtual lights | 3 RT visibility/volume methods; adaptive sampling; CA and Film Grain | 3 |
| Atrous Denoiser | 3 dilation schedules | Quality-dependent B-spline support | 3 |
| Spatial AA | 5 edge/resolve methods | Optional depth-aware edge gating | 1 |
| Spatial Denoiser | 4 spatial filter methods | Shared neighborhood helpers | 1 |
| Temporal Stabilization | 3 output modes | Shared motion provider; persistent color/depth history | 4 |

## 8. Findings and recommendations

### 8.1 The implementation architecture is meaningfully modular

The shared Framework, CA, grain, motion, ray-tracing and temporal helpers reduce duplicated logic. That is especially valuable where AO, GI, Reflections, Dust, Fog and Virtual Lights use related estimators but need different effect-specific payloads. The shared contracts make the different effects more consistent and easier to validate.

### 8.2 Preserve the distinction between selectors and shared controls

The following concepts should continue to be documented separately:
- the primary effect's visual implementation;
- its optional Ray Tracing estimator;
- its local Chromatic Aberration or Film Grain override;
- its temporal consumer controls;
- its quality and adaptive sampling budget.

Collapsing them into one undifferentiated “Implementation” list would hide important dependencies and lead to incorrect performance assumptions.

### 8.3 Keep “screen-space ray tracing” explicit in UI and documentation

The current reflection catalog accurately identifies SSR as screen-space ray marching, not hardware ray tracing. That distinction should remain explicit in user-facing descriptions for AO, GI, Reflections, Virtual Lights and volumetric lighting. “Screen-Space Ray Marching” or “Screen-Space Ray Tracing” is clearer than an unqualified claim of hardware ray tracing.

### 8.4 Resolve current catalog/source drift

The selector/catalog discrepancies found in this review have been corrected on `work/echelonfx`:

1. **Ambient Occlusion:** the catalog now lists all ten deterministic options in live UI order. HBAO+ is UI index 6; the stable adapter maps it to internal estimator ID 9. The earlier wording that called it UI index 9 conflated the UI index with its internal identifier.
2. **Film Grain:** the catalog now matches all ten source choices in order, including Energy Conservative before Digital Sensor and the Correlated Grain model at the end.
3. **HDR:** the live selector has three choices, in order: Highlight Expansion, Adaptive Normalization and Guided Range Recovery. There is no None selector; Strength 0 leaves the reconstruction contribution neutral, while Exposure remains independently configurable.
4. **Reflections:** the catalog now matches the six live radio subgroups, the six implementation choices in UI order, their stable internal-ID mapping, and the subgroup control membership. The Surface Target (seven options), Sky Fallback (three options) and Detail Frame Source (two options) metadata are documented from their actual declarations.
5. **Tooltip formatting:** duplicated backslash-newline escapes were normalized in Volumetric Dust, Volumetric Fog, Color Tone, Framework, Ambient Occlusion and Atrous Denoiser. The validator now rejects reintroduction of these malformed escapes.
6. **Historical architecture inventory:** the dated architecture report's 22-file figure is retained as historical. The current source tree still has 21 entry-point `.fx` files (Framework + 20 consumer effects).

The validator now compares AO, Grain, HDR and Reflections selector metadata with the catalog, checks the AO/HDR/Reflections stable-index adapters, verifies the six Reflections control groups and their declaration order, and checks the corrected tooltip escape convention. This prevents these specific source/catalog discrepancies from silently returning.

### 8.5 Avoid calling à-trous schedule choices separate algorithms

AtrousDenoiser's three Implementation options change dilation values only. It is important to document this as one filter with three schedules, not three entirely different denoising algorithms. The quality tier controls the kernel support separately. The distinction improves clarity when ranking implementation sophistication.

### 8.6 Make the advanced dependencies visible

The most expensive configurations are not necessarily the ones with the largest primary effect name or the most options. Useful diagnostics/documentation should call out:
- AO Hi-Z pyramid generation and its consumer gating;
- multi-pass HDR exposure/normalization state;
- Adaptive Lens's 38-pass optical chain;
- persistent temporal history textures and their invalidation requirements;
- ray-march sample budgets and adaptive policies;
- volumetric multiple-scattering secondary sample limits;
- SSR's RTF prepass and full-resolution intermediate data.

### 8.7 Benchmark before promoting an algorithm as the default

The ranking in this report is analytical, not a measured benchmark. Before changing defaults, collect per-effect/per-selector GPU time at fixed resolution and at least Performance/Quality/Ultra budgets. Include both warm and scene-transition cases for temporal effects. For each visual family, compare:
- frame time and variance;
- texture fetch and arithmetic cost;
- render-target bandwidth and declared buffer footprint;
- stability under camera pans, animated lighting and disocclusion;
- edge/halo/firefly behavior;
- behavior when the depth buffer is unavailable or invalid.

For temporal estimators, report both single-frame cost and steady-state convergence behavior. For adaptive policies, record the actual resolved ray/sample budget rather than only the user-selected quality name.

## 9. Final ranking summary

The overall progression from basic to advanced can be summarized as:

1. **Identity and direct transforms:** bypasses, color curves, simple channel offsets and basic per-pixel responses.
2. **Compact local filters:** small luma/color neighborhoods, high-pass residuals, bilateral filters and simple SSAO/GI gathers.
3. **Wide and multi-scale spatial processing:** multi-radius gathers, bloom/diffusion pyramids, clarity bands, à-trous iterations, multi-scale sharpening.
4. **Depth- and geometry-aware reconstruction:** foreground/background layers, CoC and bokeh models, GTAO/HBAO+, normal/horizon reasoning, CLAHE/Kuwahara, parallax relief.
5. **Screen-space ray marching:** depth-tested visibility and radiance paths for AO, GI, SSR, Virtual Lights, Dust and Fog.
6. **Hierarchical, stochastic and temporal reconstruction:** Hi-Z/DDA depth traversal, VNDF direction sampling, motion-vector matching, temporal reprojection, history rejection and adaptive sample control.
7. **Multi-bounce and volumetric transport:** secondary visibility/scattering rays, Henyey-Greenstein phase sampling, Russian-roulette continuation and hybrid analytic/sampled transport.

**Overall assessment:** EchelonFX spans basic post-processing through advanced screen-space reconstruction and bounded stochastic volumetric transport. The most sophisticated systems are not simply the selectors with the most options: they are the systems that combine geometric depth reasoning, multi-dimensional sampling, shared temporal data, persistent history, and/or secondary light transport. The strongest engineering value of the current design is the shared contract layer that allows these advanced algorithms to coexist without each effect implementing its own unrelated motion, grain, chromatic-aberration or temporal infrastructure.

---

## Appendix A — Source inventory and selector anchors

All links below are branch-pinned to work/echelonfx. Line anchors point to the primary selector or relevant source file.

| Effect | Source | Main selector anchor |
|---|---|---|
| Framework | [EchelonFX_Framework.fx](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Core/EchelonFX_Framework.fx) | [Motion L467](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Core/EchelonFX_Framework.fx#L467) |
| Adaptive Lens | [EchelonFX_AdaptiveLens.fx](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Cinematic/EchelonFX_AdaptiveLens.fx) | [CA L1253](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Cinematic/EchelonFX_AdaptiveLens.fx#L1253) |
| Depth of Field | [EchelonFX_DepthOfField.fx](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Cinematic/EchelonFX_DepthOfField.fx) | [DoF L80](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Cinematic/EchelonFX_DepthOfField.fx#L80) |
| Volumetric Dust | [EchelonFX_VolumetricDust.fx](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Cinematic/EchelonFX_VolumetricDust.fx) | [Dust L45](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Cinematic/EchelonFX_VolumetricDust.fx#L45), [RT L689](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Cinematic/EchelonFX_VolumetricDust.fx#L689) |
| Volumetric Fog | [EchelonFX_VolumetricFog.fx](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Cinematic/EchelonFX_VolumetricFog.fx) | [Fog L46](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Cinematic/EchelonFX_VolumetricFog.fx#L46), [RT L496](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Cinematic/EchelonFX_VolumetricFog.fx#L496) |
| Bloom | [EchelonFX_Bloom.fx](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Color/EchelonFX_Bloom.fx) | [L65](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Color/EchelonFX_Bloom.fx#L65) |
| Color Tone | [EchelonFX_ColorTone.fx](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Color/EchelonFX_ColorTone.fx) | [Pipeline L60](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Color/EchelonFX_ColorTone.fx#L60), [Tone L120](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Color/EchelonFX_ColorTone.fx#L120) |
| Diffusion | [EchelonFX_Diffusion.fx](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Color/EchelonFX_Diffusion.fx) | [L54](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Color/EchelonFX_Diffusion.fx#L54) |
| HDR | [EchelonFX_HDR.fx](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Color/EchelonFX_HDR.fx) | [L63](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Color/EchelonFX_HDR.fx#L63) |
| Clarity | [EchelonFX_Clarity.fx](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Detail/EchelonFX_Clarity.fx) | [L47](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Detail/EchelonFX_Clarity.fx#L47) |
| Local Contrast | [EchelonFX_LocalContrast.fx](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Detail/EchelonFX_LocalContrast.fx) | [L53](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Detail/EchelonFX_LocalContrast.fx#L53) |
| Relief | [EchelonFX_Relief.fx](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Detail/EchelonFX_Relief.fx) | [L36](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Detail/EchelonFX_Relief.fx#L36) |
| Sharpening | [EchelonFX_Sharpening.fx](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Detail/EchelonFX_Sharpening.fx) | [L99](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Detail/EchelonFX_Sharpening.fx#L99) |
| Ambient Occlusion | [EchelonFX_AmbientOcclusion.fx](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Lighting/EchelonFX_AmbientOcclusion.fx) | [AO L131](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Lighting/EchelonFX_AmbientOcclusion.fx#L131), [RT L489](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Lighting/EchelonFX_AmbientOcclusion.fx#L489) |
| Global Illumination | [EchelonFX_GlobalIllumination.fx](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Lighting/EchelonFX_GlobalIllumination.fx) | [GI L142](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Lighting/EchelonFX_GlobalIllumination.fx#L142), [RT L489](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Lighting/EchelonFX_GlobalIllumination.fx#L489) |
| Reflections | [EchelonFX_Reflections.fx](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Lighting/EchelonFX_Reflections.fx) | [L130](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Lighting/EchelonFX_Reflections.fx#L130) |
| Virtual Lights | [EchelonFX_VirtualLights.fx](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Lighting/EchelonFX_VirtualLights.fx) | [RT L1381](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Lighting/EchelonFX_VirtualLights.fx#L1381), [CA L1478](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Lighting/EchelonFX_VirtualLights.fx#L1478) |
| Atrous Denoiser | [EchelonFX_AtrousDenoiser.fx](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Reconstruction/EchelonFX_AtrousDenoiser.fx) | [L38](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Reconstruction/EchelonFX_AtrousDenoiser.fx#L38) |
| Spatial AA | [EchelonFX_SpatialAA.fx](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Reconstruction/EchelonFX_SpatialAA.fx) | [L31](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Reconstruction/EchelonFX_SpatialAA.fx#L31) |
| Spatial Denoiser | [EchelonFX_SpatialDenoiser.fx](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Reconstruction/EchelonFX_SpatialDenoiser.fx) | [L32](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Reconstruction/EchelonFX_SpatialDenoiser.fx#L32) |
| Temporal Stabilization | [EchelonFX_TemporalStabilization.fx](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Reconstruction/EchelonFX_TemporalStabilization.fx) | [source file](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Reconstruction/EchelonFX_TemporalStabilization.fx) |

## Appendix B — Reference documents

- [EchelonFX README](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/README.md)
- [EchelonFX Effect Catalog](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/EFFECT_CATALOG.md)
- [EchelonFX Ray Tracing Volumetric Core](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Core/EchelonFX_RayTracingVolumetric.fxh)
- [EchelonFX Chromatic Aberration Core](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Core/EchelonFX_ChromaticAberration.fxh)
- [EchelonFX Motion Core](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Core/EchelonFX_Motion.fxh)
- [EchelonFX Film Grain Core](https://github.com/NuminaOneiron/EchelonFX/blob/work/echelonfx/Shaders/EchelonFX/Core/EchelonFX_FilmGrain.fxh)
