# Lighting Family Audit

**Date:** 2026-12-14  
**Scope:** Global Illumination, Ambient Occlusion, Reflections, Virtual Lights, their Framework/Kernel/Common/Ray-Tracing/Motion dependencies, the catalog/resource manifests and the EchelonFX Harness.

## Executive result

The audit covered 422 annotated uniform declarations across the four effects. 421 are visible controls; the remaining declaration is a hidden frame counter. Counts are GI 80, AO 78, Reflections 81 and Virtual Lights 183 (including that hidden declaration).

The implementation is screen-space and depth-buffer driven. It is not a replacement for engine geometry access or hardware ray tracing: off-screen and depth-occluded geometry is unavailable. The strongest quality paths are therefore the current gathers, GTAO/HBAO, hierarchical depth, temporal accumulation, VNDF sampling and conservative SSR techniques, with the Framework providing shared state and motion data.

This branch contains targeted correctness and resource-accounting fixes, refreshed catalog contracts, tooltip wrapping and regression checks. The existing cross-platform Harness workflow is enabled at .github/workflows/shader-harness.yml. Compiler/runtime status is taken from the workflow run; source review alone is not treated as proof of visual correctness.

## Dependency map

| Dependency | Lighting-family responsibility |
|---|---|
| EchelonFX_Framework.fx | Owns global quality and shared-system controls, publishes the Framework control texture and captures the pristine pre-effect frame. |
| EchelonFX_Kernel.fxh | Resolves local overrides versus Framework values; centralizes quality, depth, ray-tracing, adaptive-sampling, blending and debug state. |
| EchelonFX_Common.fxh | Shared math/lighting cores and the effect-aware compositor. EFX_CompositeScoping and EFX_CompositeMasked apply effect-region rules consistently. |
| EchelonFX_RayTracing.fxh | Shared view-space reconstruction, ray marches, safe normalization, GGX VNDF sampling, temporal history validation/clamping, spatial filtering, scene-mip and cross-effect lighting buses. |
| EchelonFX_Motion.fxh | Shared Framework motion-vector publication/consumption contract used by temporal consumers and Virtual Lights world-anchor integration. |

GI, AO and Reflections include Common, Kernel and RayTracing. Virtual Lights includes those dependencies plus Motion directly. RayTracing itself includes Common and Motion. Shared buses are declared centrally and written by their designated effect: the AO Hi-Z and bent-normal resources, the GI scene-mip pyramid, and the Reflections radiance history. Consumers do not allocate duplicate copies.

## Effect findings

### Global Illumination

- Six deterministic gather implementations: Fast Neighborhood, Depth-Weighted Gather, Diffuse Color Bleed, Edge-Aware Clamped Gather, Multi-Scale Edge-Aware Indirect and Light-Source Emitter Gather.
- Four optional ray-tracing implementations: Diffuse Rays, Diffuse Rays + Hit Bounce, Temporal Diffuse Rays and Glossy VNDF Rays.
- Four-pass technique: scene-mip copy, estimate, composite and history store.
- Three resource-policy entries: shared half-resolution six-level SceneMips, full-resolution temporal handoff and persistent frame-tagged history.
- Override Ray Tracing is the local RT enable; there is no separate local RTEnable uniform.

The source reuses pre-sampled center depth, cached cardinal depth taps and shared geometry across gather/RT/SSIL work. The composite has a neutral zero-region path. The SceneMips resource policy previously counted only mip 0; it now declares six mip levels and sums the actual integer dimensions at each resolution, including floor truncation for odd dimensions.

### Ambient Occlusion

- Ten screen-space implementations: Compact SSAO, Horizon-Weighted SSAO, Multi-Radius SSAO, Depth-Bilateral AO, Short-Range Contact AO, Ground-Truth GTAO, Thickness-Aware Bitmask GTAO, Solid-Angle GTAO, Multi-Layer GTAO and HBAO+.
- Seven RT implementations, including temporal contact/Hi-Z variants and multi-bounce visibility.
- Nine-pass technique: six Hi-Z construction passes, estimate, composite and history store.
- Ten resource-policy entries cover temporal payload/history, smoothed normals, six Hi-Z levels and bent normals.
- Override Ray Tracing is the local RT enable; the catalog had incorrectly retained the removed RTEnable name and now points to OverrideRT.

The source gates the estimator with the resolved depth region and strength/intensity state. GTAO uses slice/step grids; HBAO+ uses a separate slice ladder. The quality profile now records Long-Range and Hi-Z budgets independently rather than describing only the baseline march.

### Reflections

- Six implementations: Stochastic SSR, Adaptive Thickness SSR, Linear Trace SSR, Exponential Trace SSR, Glossy Blend SSR and Hi-Z Conservative SSR.
- Four-pass technique: conservative-trace prepass, estimate, composite and history store.
- Four resources: temporal payload, RG8 conservative-trace prepass, hit normals and persistent reflection history.
- Reflections is screen-space. Its old local RT override was intentionally removed because it did not select an independent RT path; the catalog now correctly has no RT enable entry.

Linear Trace previously mapped Quality and Ultra to the same 32-step, four-bisection budget. It now maps the tiers to 16/0, 32/0, 32/2 and 32/4 (march steps / hit-refinement steps). This makes the two highest tiers distinct without increasing the Balanced reference march length.

## Quality and Implementation contracts

All four Quality selectors expose the same ordered levels: **Performance → Balanced → Quality → Ultra → Global**. The first four are local numeric tiers; Global resolves through the Framework-aware EFX_Kernel_Quality contract. The source validator pins Implementation item order to the catalogued algorithm order.

The resource manifest records these source budgets before adaptive-sampling reduction:

| Effect / method | Performance | Balanced | Quality | Ultra |
|---|---:|---:|---:|---:|
| GI deterministic gather taps | 4 | 6 | 8 | 12 |
| GI RT rays / march steps | 1 / 8 | 2 / 12 | 4 / 16 | 8 / 24 |
| GI SSIL rays / steps | 4 / 6 | 8 / 10 | 12 / 14 | 16 / 20 |
| AO screen-space depth/shadow taps | 4 | 8 | 12 | 16 |
| AO baseline RT rays / steps | 1 / 8 | 2 / 12 | 4 / 16 | 8 / 24 |
| AO Long-Range rays / steps | 1 / 12 | 1 / 14 | 2 / 18 | 4 / 22 |
| AO Hi-Z steps | 4 | 8 | 16 | 32 |
| AO GTAO slices × steps | 2 × 2 | 3 × 3 | 9 × 3 | 9 × 9 |
| AO HBAO+ slices | 1 | 2 | 3 | 4 |
| Virtual Lights base march steps per enabled light | 4 | 6 | 8 | 12 |

Reflections has implementation-specific ladders, so the manifest stores them separately:

| SSR implementation | March steps P/B/Q/U | Refinement steps P/B/Q/U |
|---|---|---|
| Stochastic | 16 / 32 / 48 / 64 | 2 / 4 / 4 / 4 |
| Adaptive Thickness | 12 / 32 / 64 / 128 | 2 / 2 / 2 / 2 |
| Linear Trace | 16 / 32 / 32 / 32 | 0 / 0 / 2 / 4 |
| Exponential Trace | 12 / 20 / 28 / 36 | 2 / 3 / 4 / 4 |
| Glossy Blend | 17 / 65 / 161 / 321 | 0 / 0 / 0 / 0 |
| Hi-Z Conservative | 128 / 256 / 384 / 512 | 0 / 0 / 0 / 0 |

Adaptive Sampling is opt-in with Fixed Quality as its default. The Framework frame-time guard uses ReShade frametime in milliseconds; it is not a GPU-only timer. Virtual Lights is now included in the catalog adaptive-sampling consumer list, matching its step-budget resolver.

## Override and region-scoping audit

When a local override is enabled, the effect uses its local values; when disabled, the corresponding Framework-published settings apply. Global full-screen Framework stages must not be duplicated by an effect-local stage in its normal output path.

The final composite already masks blending, chromatic-aberration fringe and local grain by the resolved effect region. Reflections also weights its local D&D result by its reflection composite weight. The changes in this branch close two post-composite gaps:

1. GI and AO local Debanding & Dithering strengths are now scaled by saturate(depthRegion × effectPresence), and the local stage is skipped when that coverage is zero.
2. Virtual Lights uses the same depth-region × combined-light-presence scale for local D&D. Its main pixel shader exits before the three per-light evaluations and occlusion marches when the depth region is zero. Effect diagnostics 6–9 remain available; full-screen shared D&D previews remain available when the local override is off.

This keeps local D&D inside the selected depth range and actual effect contribution while leaving Framework-global full-screen processing as the normal output path when local overrides are off. Grain and CA remain compositor-masked. Depth, RT, adaptive sampling and motion-vector state are resolved through the shared Kernel/Framework contracts rather than independent global copies.

## Resource accounting

The resource-policy inventory now matches the catalog private texture names for the four effects:

- GI: three entries, with SceneMips including all six generated mip levels using exact per-level integer dimensions.
- AO: ten entries, including all six explicit Hi-Z textures.
- Reflections: four entries, including persistent reflection-radiance history.
- Virtual Lights: two fixed 3×1 RGBA16F ping-pong anchor buffers, both non-pooled. Their total payload is 48 bytes; both remain live for the anchor update/save handoff.

These are declared logical texture-footprint estimates. They are not driver-level VRAM measurements and do not include undocumented driver alignment or runtime overhead.

## UI and source hygiene

- All four Implementation selectors are compared against catalog order by the source validator.
- All four Quality selectors are pinned to the five shared choices and must resolve through EFX_Kernel_Quality.
- Override toggles remain the first declaration in their ReShade category and retain ui_category_toggle = 1.
- Long uniform tooltips use explicit line breaks and are wrapped to a maximum 200-character line length by the Harness check. Hidden frame/time source uniforms are not user-facing controls and do not require UI tooltips.
- Lighting catalog notes no longer contain chronological round/revision logs; they describe the current architecture and screen-space limitations.

## Research basis and applicability

The changes retain methods that fit ReShade post-process constraints rather than claiming full scene-level GI:

- **GTAO:** Jimenez et al., *Practical Real-Time Strategies for Accurate Indirect Occlusion* (Activision research). Its horizon-based formulation and spatiotemporal strategy are appropriate for screen-space depth inputs. [Research page](https://research.activision.com/publications/archives/atvi-tr-16-01practical-realtime-strategies-for-accurate-indirect-occlusion).
- **GGX VNDF:** Heitz, *Sampling the GGX Distribution of Visible Normals*, JCGT 2018. The paper explains why visible-normal importance sampling reduces variance compared with sampling the full normal distribution. [JCGT paper](https://jcgt.org/published/0007/04/01/).
- **Screen-space ray tracing:** McGuire and Mara, *Efficient GPU Screen-Space Ray Tracing*, JCGT 2014. Perspective-correct DDA avoids the oversampling of naive linear ray marching and provides a sound basis for the conservative screen-space trace family. [JCGT paper](https://jcgt.org/published/0003/04/04/).
- **Temporal reconstruction:** Schied et al., *Spatiotemporal Variance-Guided Filtering*, HPG 2017. SVGF demonstrates the value of temporal accumulation plus variance-guided multi-scale filtering for low-sample GI. This is a research direction, not a claim that this ReShade implementation is a complete SVGF implementation. [NVIDIA research page](https://research.nvidia.com/labs/rtr/publication/schied2017spatiotemporal/).
- **Runtime constraints:** ReShade FX exposes shader-declared textures/passes and compiles effects for supported graphics backends; the Harness compiler matrix and platform policy therefore remain important compatibility gates. [ReShade FX overview](https://www.reshade.dev/features.html).

A complete SVGF port or true off-screen/global geometry solution was not added: that would require additional history/statistics resources, denoising passes and/or geometry information unavailable to a generic post-process shader. Adding such a path without reference captures and runtime profiling would risk increasing cost while overstating fidelity.

## Harness and validation

The existing Harness provides a nine-target compile matrix, source/catalog/resource assertions, runtime-warning and uninitialized-return audits, stress permutations, repeat-compile stability checks and static resource estimates.

Stress scenarios include:
- depth reversed/upside-down/logarithmic permutations;
- sRGB, scRGB and HDR10-HLG output paths;
- 1×1 through 7681×4321 resolution extremes;
- ReShade version values 4.08, 5.00, 6.01, 6.05 and 6.08;
- performance-mode and permutation flags; and
- five repeat compiles for nondeterminism detection.

This branch enables the repository existing Ubuntu/Windows GitHub Actions workflow at .github/workflows/shader-harness.yml. The source and metadata checks are deterministic; actual compiler outcomes must be read from the workflow run. Compile success does not prove visual quality. Visual comparison still requires captured baseline/candidate frames, and runtime performance needs representative hardware measurements.

## Remaining validation boundaries

- No claim is made here that every effect permutation was executed in a live game or validated across physical GPU vendors.
- The Harness compile matrix exercises compiler targets and declared stress dimensions; it does not exhaustively enumerate all 421 visible UI control values.
- Visual regression, depth-buffer correctness per game, temporal ghosting, disocclusion behavior and frame-time impact require representative captures/runtime tests.
- Screen-space GI/AO/SSR remain bounded by the depth/color buffers: off-screen illumination and hidden geometry cannot be reconstructed by these passes alone.

## Change summary

- Scope local GI/AO/Virtual Lights D&D by the selected depth region and actual effect contribution.
- Early-out Virtual Lights before per-light evaluation outside its active depth region while retaining diagnostics.
- Make Linear Trace SSR Quality and Ultra refinement tiers distinct.
- Correct GI/AO catalog RT-enable names and add Virtual Lights to the adaptive-sampling contract.
- Align quality-profile metadata with the actual GI/AO/SSR/Virtual Lights shader budgets.
- Account for all six actual GI SceneMips levels at each audited resolution and both persistent Virtual Lights anchor textures.
- Wrap long tooltips and enforce line-length checks.
- Add source/resource regression checks for region scoping, selector order, override mapping, quality profiles and resource footprints.
- Enable the existing cross-platform shader Harness workflow and stage its required catalog image-resizer companion on both OS runners.

## CI follow-up

The initial workflow attempt exposed an existing Harness setup defect before the EchelonFX source validator ran: the catalog self-test requires the companion `efx_texresize` process, but the local POSIX and Windows runners only ensured that `efx_catalog` was present. The runner now builds the resizer from its checked-in native source and stages it beside the catalog executable before self-test/regeneration. This makes sibling process lookup deterministic and avoids relying on PATH or a platform-specific shipped executable location.

The initial failure was not a shader compile failure. Both native ReShade FX compiler builds succeeded, both Harness self-test suites passed, and the MinimalValid smoke effect compiled without warnings. The run stopped at catalog self-test due to the missing companion executable. The subsequent workflow run is the authoritative validation of the fixed runner and the Lighting source/resource checks.
