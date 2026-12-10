/*===============================================================================

 _____     _          _             _______  __
| ____|___| |__   ___| | ___  _ __ |  ___\ \/ /
|  _| / __| '_ \ / _ \ |/ _ \| '_ \| |_   \  /
| |__| (__| | | |  __/ | (_) | | | | _|  /  \
|_____\___|_| |_|\___|_|\___/|_| |_|_|   /_/\_\

MIT License

Copyright (c) 2026 Numina Oneiron

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.

===============================================================================

EchelonFX | Framework

Publishes shared rendering controls and per-frame state for quality, depth,
motion, blending, film grain, chromatic aberration and diagnostics.

===============================================================================*/


#include "EchelonFX_Kernel.fxh"
#include "EchelonFX_ChromaticAberration.fxh"
#include "EchelonFX_FilmGrain.fxh"
#include "EchelonFX_Motion.fxh"


// uniform has no read site in the EchelonFX tree (the 24-probe variation scan
// is the authoritative depth-presence signal on every ReShade version - it
// samples the always-bound DepthBufferTex directly and subsumes both the
// availability check and the degenerate-content check). It is kept because
// ReShade's runtime may gate the depth-buffer binding for a technique on the
// presence of a bufready_depth uniform declared in that technique (version-
// dependent semantics); removing it without verifying 4.x runtime depth-
// loading could regress the framework's own variation scan. Harmless on 5.0+
// (stays false, never read).
uniform bool EFX_Framework_DepthReady < source = "bufready_depth"; hidden = true; >;
uniform int EFX_Motion_FrameCount < source = "framecount"; hidden = true; >;
// True only while ReShade is capturing a screenshot. Published into control
// texel 9.w so the shared debug compositor (EFX_DebugOutput) can collapse the
// diagnostic views to the processed frame while the capture runs: screenshots
// must never accidentally record a Raw Effect / Absolute Difference / Depth
// Buffer / effect-specific diagnostic view that was left selected. The Split
// Screen A/B view (1) and Normal output (0) are deliberately unaffected - a
// deliberately framed A/B comparison screenshot stays valid. Framework-only:
// when the framework effect is disabled the flag never publishes and the
// debug views behave exactly as before. On ReShade versions older than the
// development pin the 'screenshot' source is unknown, the uniform never sets
// and the behavior is likewise identical.
uniform bool EFX_Framework_ScreenshotActive < source = "screenshot"; hidden = true; >;
// Millisecond timer salt for the film-grain implementations whose lineage
// carries a temporal signature (the Rotated Perlin drift). The remaining
// implementations are temporally stable by the suite's stability policy and
// never read it.
uniform float EFX_Framework_Timer < source = "timer"; hidden = true; >;

// ---------------------------------------------------------------------------
// 1. Global Quality. Consumed when an effect's own quality selector is set to
//    its trailing "Global" entry. FIRST group of the framework file.
// ---------------------------------------------------------------------------
uniform int EFX_Framework_Quality <
    ui_category = "Quality";
    ui_label = "Quality";
    ui_type = "combo";
    ui_items = "Performance\0Balanced\0Quality\0Ultra\0";
    ui_tooltip = "******************************************************************************\n*                                                                            *\n*                           EchelonFX | Framework                            *\n*                                                                            *\n******************************************************************************\n\n* Description:                                                               *\n* Publishes shared rendering controls and per-frame state for quality,       *\n* depth, motion, blending, film grain, chromatic aberration and diagnostics. *\n\n* Implementations:                                                           *\n* 1. Fixed Quality: Keeps the requested adaptive-sampling budget fixed.      *\n* 2. Depth/Edge Adaptive: Weights the sample budget by local depth and edge  *\n*                         complexity.                                        *\n* 3. Frame-Time Guard: Scales the sample budget using measured frame time    *\n*                      and a target.                                         *\n* 4. Hybrid Adaptive: Combines scene-complexity weighting with frame-time    *\n*                     scaling.                                               *\n\n* Usage:                                                                     *\n* The selected policy applies while Adaptive Sampling is enabled and an      *\n* effect does not override the framework policy.                             *\n******************************************************************************";
 ui_category_closed = 1;> = 1;


// 2. Global Blending. SECOND group. The global composite method and opacity
//    apply to every EchelonFX effect's regional composite across the entire
//    screen (the aggregate of every effect's region is wherever an effect
//    renders); an effect's own 'Override Blending Mode' toggle is what
//    restricts a LOCAL blend configuration to that effect's active region.
// ---------------------------------------------------------------------------
uniform int EFX_Framework_Blend <
    ui_category = "Blending";
    ui_label = "Blend Mode";
    ui_type = "combo";
    ui_items = "Normal\0Add\0Screen\0Multiply\0Overlay\0Soft Light\0Hard Light\0Difference\0Lighten\0Darken\0Color Dodge\0Color Burn\0Exclusion\0Hue\0Saturation\0Color\0Luminosity\0Linear Burn\0Linear Dodge\0Vivid Light\0Linear Light\0Pin Light\0Hard Mix\0";
    ui_tooltip = "Global composite method applied by every EchelonFX effect that has not\nenabled its own 'Override Blending Mode'. Normal keeps each effect's\nown regional composition; Add through Darken are the classic\nper-channel blends; Color Dodge through Hard Mix extend the set with\nthe Photoshop-style separable equations and the W3C non-separable\nHue/Saturation/Color/Luminosity modes; every non-Normal mode activates\nonly inside each effect's affected region. Exemption: the structural\nreconstruction effects (Spatial Anti-Aliasing, Temporal Stabilization,\nSpatial Denoiser, Atrous Denoiser) always composite in Normal mode -\nartistic blend modes on a restorative layer would amplify the source\ninstead of mixing an effect layer (Add on an anti-aliased image\ndoubles it, Multiply squares it). Per-effect overrides live in each\neffect's own Blending group.";
 ui_category_closed = 1;> = 0;
uniform float EFX_Framework_Opacity <
    __UNIFORM_SLIDER_FLOAT1
    ui_category = "Blending";
    ui_label = "Opacity";
    ui_min = 0.0; ui_max = 1.0; ui_step = 0.05;
    ui_tooltip = "Global final mix between the game image and each effect's result (0 =\neffect invisible, 1 = full effect). Applies to every effect that has\nnot enabled 'Override Blending Mode', with the same exemption as the\nBlend Mode above: the structural reconstruction effects (Spatial\nAnti-Aliasing, Temporal Stabilization, Spatial Denoiser, Atrous\nDenoiser) always composite at full opacity (a partial-strength\nrestoration layer would leave the artifact it removes half-active).";
> = 1.0;

// ---------------------------------------------------------------------------
// 3. Global Film Grain. The suite's shared grain synthesizer. The Enable
//    toggle is intentionally the FIRST setting of the group; the Implementation
//    selector and the six shared emulsion controls follow (Amount, Size,
//    Anchor, Shadow Reach, Highlight Reach, Color Decorrelation). The group is
//    published into control texels 10/11 and applied by this effect's own
//    full-screen FilmGrain pass, so the global grain is on the frame every
//    downstream EchelonFX effect consumes. The framework owns the full-screen
//    application: per-effect "Override Film Grain" toggles in the effects' own
//    Film Grain groups layer additional region-restricted grain on top of the
//    effect's output, mirroring the Override Chromatic Aberration contract.
//    THIRD group.
// ---------------------------------------------------------------------------
uniform bool EFX_Framework_GrainEnable <
    ui_category = "Film Grain";
    ui_label = "Enable Film Grain";
    ui_tooltip = "Master switch of the shared film-grain system. When enabled, the\nselected grain implementation is synthesized and applied globally\nacross the entire screen by the framework's own full-screen grain pass\n- ordered after the motion estimator, so the estimator and its frame\nhistory stay grain-free while every downstream effect consumes the\ngrainy frame. The synthesis is bypassed at zero cost when the\nImplementation is None or the Film Grain Amount is 0. When disabled,\nno global grain is applied and only effects with their own 'Override\nFilm Grain' toggle enabled contribute grain inside their affected\nregions. Per-effect overrides live in each effect's own Film Grain\ngroup.";
 ui_category_closed = 1;> = false;
uniform int EFX_Framework_GrainImplementation <
    ui_category = "Film Grain";
    ui_label = "Implementation";
    ui_type = "combo";
    ui_items = "None\0Emulsion\0Digital Sensor\0Energy Conservative\0Rotated Perlin\0Gaussian Multiplicative\0Density Perlin\0Quantized Halide\0Simplex Gradient\0Correlated Grain\0";
    ui_tooltip = "Grain synthesis method of the shared film-grain system. Every\nimplementation consumes the same six shared controls below (Amount,\nSize, Anchor, Shadow Reach, Highlight Reach, Color Decorrelation), so\nthe emulsion response window and the grain-size lattice are universal.\nEmulsion: a temporally stable bilinear value-noise cell field. Digital\nSensor: Box-Muller gaussian sensor noise added inside a quasi-HDR\nround trip, monochrome or per-channel dye layers by Color\nDecorrelation. Energy Conservative: gamma-shaped white noise\nre-centered to zero mean so bright and dark excursions balance after\nthe display transform. Rotated Perlin: three independently rotated 3D\nPerlin fields with a slow continuous drift as the temporal signature.\nGaussian Multiplicative: a Box-Muller gaussian gain around 1.0 - the\ngrain modulates the local exposure instead of adding light. Density\nPerlin: z-layered smooth Perlin with density shaping and the highlight\nnegative-noise trick. Quantized Halide: stochastic quantization grain\n(uniform noise injected right before the level floor). Simplex\nGradient: gradient-noise grain through the per-channel anti-clip\nguard, vanishing at pure black and pure white.";
> = 0;
uniform float EFX_Framework_GrainAmount <
    __UNIFORM_SLIDER_FLOAT1
    ui_category = "Film Grain";
    ui_label = "Film Grain Amount";
    ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_tooltip = "Strength of the synthesized film grain, normalized across all\nimplementations (0 bypasses before any noise evaluation at zero cost).\nThe same slider drives every implementation: perturbation magnitude\nfor the additive lineages, gain deviation for the multiplicative\nlineage, quantization coarseness for the Quantized Halide lineage, and\ndensity for the sparser shaping of the Perlin lineages.";
> = 0.0;
uniform float EFX_Framework_GrainSize <
    __UNIFORM_SLIDER_FLOAT1
    ui_category = "Film Grain";
    ui_label = "Film Grain Size";
    ui_min = 0.25; ui_max = 4.0; ui_step = 0.05;
    ui_tooltip = "Grain cell size in pixels: small values give fine-grained emulsions,\nlarge values the coarse grain of high-ISO film stocks. The lattice is\nbilinearly smoothed where the lineage samples cells, so large sizes\nstay smooth-edged (no cell blocks).";
> = 1.0;
uniform float EFX_Framework_GrainAnchor <
    __UNIFORM_SLIDER_FLOAT1
    ui_category = "Film Grain";
    ui_label = "Grain Anchor";
    ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_tooltip = "The luminance the grain response is centered on (grain strongest here,\nthe film's exposure middle-gray anchor). The response fades into the\nclear negative's deep shadows (Grain Shadow Reach below) and the\ndye-density-compressed highlights (Grain Highlight Reach below).\nShared by every implementation.";
> = 0.18;
uniform float EFX_Framework_GrainShadowReach <
    __UNIFORM_SLIDER_FLOAT1
    ui_category = "Film Grain";
    ui_label = "Grain Shadow Reach";
    ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_tooltip = "How far below the anchor the grain response fades out (the clear\nnegative's shadow floor): 0 keeps full grain to pure black, larger\nvalues quiet the deep shadows like a real emulsion. Shared by every\nimplementation.";
> = 0.18;
uniform float EFX_Framework_GrainHighlightReach <
    __UNIFORM_SLIDER_FLOAT1
    ui_category = "Film Grain";
    ui_label = "Grain Highlight Reach";
    ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_tooltip = "How far above the anchor the grain response fades out (the\ndye-density-compressed highlight floor): 0 keeps full grain through\npure white, larger values quiet the highlights like a real emulsion.\nShared by every implementation.";
> = 0.5;
uniform float EFX_Framework_GrainDecorrelation <
    __UNIFORM_SLIDER_FLOAT1
    ui_category = "Film Grain";
    ui_label = "Grain Color Decorrelation";
    ui_min = 0.0; ui_max = 1.0; ui_step = 0.05;
    ui_tooltip = "Mix between fully-correlated monochrome grain (classic silver-halide\nblack-and-white structure) and independent per-channel dye-layer grain\n(color film structure). 0 = monochrome; 1 = fully decorrelated color\ngrain. Shared by every implementation.";
> = 0.0;

// ---------------------------------------------------------------------------
// 4. Global Depth Buffer. The presence-detection toggle is intentionally the
//    FIRST setting of the group and the depth-buffer baseline the SECOND
//    (gated by the detection toggle). FOURTH group.
// ---------------------------------------------------------------------------
uniform bool EFX_Framework_DepthDetection <
    ui_category = "Depth Buffer";
    ui_label = "Depth Buffer Presence Detection";
    ui_tooltip = "Automatically identifies whether a usable depth buffer is present.\nGame menus and pre-rendered cinematics frequently stop producing\ndepth, which otherwise makes depth-dependent effects render corrupted\nor distorted output. While this toggle is enabled and no usable depth\nis detected, effects that require depth (Depth of Field, Ambient\nOcclusion, Global Illumination and the like) deactivate instantly and\nreactivate automatically the moment depth returns, while effects that\nuse depth only as a region gate fall back to full-screen coverage.\nDetection is a degenerate-content scan: a cleared, dummy or constant\ndepth plane counts as unavailable. The toggle also gates 'Depth Buffer\nBaseline' below: while detection is disabled, the baseline is\npublished as 0 (standard whole-depth behavior) so depth-buffer effects\napply across the entire frame.";
 ui_category_closed = 1;> = true;
uniform float EFX_Framework_DepthBaseline <
    __UNIFORM_SLIDER_FLOAT1
    ui_category = "Depth Buffer";
    ui_label = "Depth Buffer Baseline";
    ui_min = 0.0; ui_max = 100.0; ui_step = 1.0;
    ui_tooltip = "Establishes a global floor on the near boundary of every depth range\nacross all effects, so effects utilizing the depth buffer do not apply\nto game UI elements. 0 (the default) keeps the standard behavior where\nevery depth range covers exactly the span its preset names. Raise it\nto exclude near-screen UI elements: at 80 (a typical threshold past\nwhich most game UI ends) the Full Screen range becomes [0.80, 1]\ninstead of [0, 1] and the Custom Range Near commences at 0.80 rather\nthan 0, so depth-buffer effects start applying only past the UI\nthreshold. The slider is in whole-number percent (0-100). Gated by\n'Depth Buffer Presence Detection' above: while detection is disabled\nthe published baseline is 0, so the standard whole-depth behavior\napplies regardless of the slider value. Applies to every effect:\n'Override Depth Buffer' reroutes the range, near, far and culling only\n- the baseline always stays this global value.";
> = 0.0;
uniform int EFX_Framework_DepthLayer <
    ui_category = "Depth Buffer";
    ui_label = "Depth Range";
    ui_type = "combo";
    ui_items = "Full Screen\0Foreground\0Midground\0Background\0Midground + Background\0Custom Range\0";
    ui_tooltip = "Global depth range applied by every EchelonFX effect that has not\nenabled its own 'Override Depth Buffer'. Full Screen preserves\nfull-frame behavior at zero extra cost; Foreground, Midground and\nBackground gate each effect to one depth third of the scene; Midground\n+ Background gates to the back two-thirds (everything except the\nforeground); Custom Range uses the two sliders below. The near and far\nlayers are the culling points; Culling softness widens them into a\nsmooth transition. Per-effect overrides live in each effect's own\nDepth Buffer group. The depth-buffer baseline above floors the near\nboundary of every preset (a baseline of 0.80 makes Foreground\ndegenerate, Background [0.80, 1] and Custom Range near max(customNear,\n0.80)).";
> = 0;
uniform float EFX_Framework_DepthNear <
    __UNIFORM_SLIDER_FLOAT1
    ui_category = "Depth Buffer";
    ui_label = "Near Depth Layer";
    ui_min = 0.0; ui_max = 1.0; ui_step = 0.005;
    ui_tooltip = "Global near culling point for the Custom Range preset, in normalized\nlinearized depth (0 = near plane). Ignored by the other presets.\nApplies to every effect that has not enabled 'Override Depth Buffer'.";
> = 0.0;
uniform float EFX_Framework_DepthFar <
    __UNIFORM_SLIDER_FLOAT1
    ui_category = "Depth Buffer";
    ui_label = "Far Depth Layer";
    ui_min = 0.0; ui_max = 1.0; ui_step = 0.005;
    ui_tooltip = "Global far culling point for the Custom Range preset, in normalized\nlinearized depth (1 = far plane / sky). Ignored by the other presets.\nApplies to every effect that has not enabled 'Override Depth Buffer'.";
> = 1.0;
uniform float EFX_Framework_DepthCull <
    __UNIFORM_SLIDER_FLOAT1
    ui_category = "Depth Buffer";
    ui_label = "Culling Softness";
    ui_min = 0.0; ui_max = 0.25; ui_step = 0.005;
    ui_tooltip = "Global width of the smooth transition at both culling points. 0\nproduces a hard step; larger values feather the near/far boundaries so\nthe gate never shows as a visible edge. Applies to every effect that\nhas not enabled 'Override Depth Buffer'.";
> = 0.02;


// ---------------------------------------------------------------------------
// 5. Global Ray Tracing. FIFTH group. The global master switch for every ray-tracing / ray-marching
//    estimator in the suite (Global Illumination, Ambient Occlusion,
//    Volumetric Fog and Volumetric Dust - the four effects with local Ray
//    Tracing groups and ray-traced implementations; Reflections always
//    ray-marches through its six ported reference cores and is configured by
//    its own settings). The toggle is
//    published into control texel 5.w so consumers can inherit it without
//    enabling their own 'Override Ray Tracing' toggle. When OFF, every
//    consumer falls back to its deterministic (non-stochastic) estimator;
//    when ON, each effect runs its own ray-traced implementation as
//    configured in its local 'Ray Tracing' group.
// ---------------------------------------------------------------------------
uniform bool EFX_Framework_RayTracingEnable <
    ui_category = "Ray Tracing";
    ui_label = "Enable Ray Tracing";
    ui_tooltip = "Global master switch for every ray-tracing and ray-marching estimator\n(Global Illumination, Ambient Occlusion, Volumetric Fog and Volumetric\nDust - the four effects with local Ray Tracing groups and ray-traced\nimplementations; Reflections always ray-marches and is configured by\nits own settings). When off, every effect that has not enabled\n'Override Ray Tracing' uses its deterministic (non-stochastic)\nestimator - the stable low-noise default. When on, each effect runs\nits own ray-traced implementation as configured in its local Ray\nTracing group. Ray tracing costs more than the deterministic\nestimators and leaves single-frame stochastic noise that the temporal\nimplementations resolve over frames through the shared motion-vector\nprovider (enable Motion Vectors too for the temporal ray-traced\nimplementations).";
 ui_category_closed = 1;> = false;

uniform float EFX_Framework_RayLength < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Ray Tracing";
    ui_label = "Ray Length";
    ui_min = 0.25; ui_max = 4.0; ui_step = 0.05;
    ui_tooltip = "Shared reach multiplier for every ray-tracing and ray-marching\nimplementation. Scales the march length as a multiple of the effect's\nown radius/footprint converted to view units at the receiver depth.\n1.0 (the default) keeps each implementation's calibrated reach; higher\nvalues trace farther (more global transport, more noise on a fixed\nbudget); lower values trace shorter (tighter, more local, less noise).";
> = 1.0;

uniform float EFX_Framework_CameraFOV < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Ray Tracing";
    ui_label = "Camera Field of View";
    ui_min = 30.0; ui_max = 120.0; ui_step = 1.0;
    ui_tooltip = "Shared approximate vertical field of view of the game camera\n(aspect-corrected), used by every ray-tracing/ray-marching\nimplementation to reconstruct view-space positions, surface normals\nand ray lobes. Match the game's FoV for correct perspective; the\ndeterministic (non-ray-traced) estimators also consume it where they\nreconstruct view space.";
> = 75.0;

uniform int EFX_Framework_JitterPattern <
    ui_category = "Ray Tracing";
    ui_label = "Jitter Pattern";
    ui_type = "combo"; ui_items = "Off\0Interleaved Gradient\0Blue Noise\0";
    ui_tooltip = "Off (the default) disables temporal decorrelation and keeps the phase\nframe-stable, matching the fixed-phase (no frame-to-frame rotation)\nbehavior of Off. Interleaved Gradient uses the procedural IGN phase\nand enables frame-to-frame golden-ratio decorrelation. Blue Noise uses\nthe shared blue-noise phase and enables the same decorrelation. Either\nnon-Off selection enables Jitter; temporal accumulation is recommended\nto resolve the resulting per-frame noise.";
> = 0;

// ---------------------------------------------------------------------------
// 6. Global Adaptive Sampling. SIXTH group. The global master switch for the adaptive sampling
//    policies (Depth/Edge Adaptive, Frame-Time Guard, Hybrid Adaptive) in
//    every consumer effect (Global Illumination, Ambient Occlusion,
//    Reflections, Volumetric Dust and Volumetric Fog). The toggle is
//    published into control texel 6.y. When OFF, every consumer's sampling
//    policy resolves to Fixed Quality (the quality ladder only); when ON,
//    each effect uses its own Sampling Policy selection.
// ---------------------------------------------------------------------------
uniform bool EFX_Framework_AdaptiveSamplingEnable <
    ui_category = "Adaptive Sampling";
    ui_label = "Enable Adaptive Sampling";
    ui_tooltip = "Global master switch for the adaptive sampling policies in every\nconsumer effect (Global Illumination, Ambient Occlusion, Reflections,\nVolumetric Dust and Volumetric Fog). When off, every effect that has\nnot enabled 'Override Adaptive Sampling' resolves its sampling policy\nto Fixed Quality - only the quality ladder scales the sample budgets.\nWhen on, each effect uses its own Sampling Policy selection\n(Depth/Edge Adaptive weights the budget by local depth/edge\ncomplexity, Frame-Time Guard scales the budget by the measured frame\ntime against the target, Hybrid Adaptive combines both).";
 ui_category_closed = 1;> = false;

uniform int EFX_Framework_SamplingPolicy < ui_category = "Adaptive Sampling"; ui_label = "Sampling Policy"; ui_type = "combo"; ui_items = "Fixed Quality\0Depth/Edge Adaptive\0Frame-Time Guard\0Hybrid Adaptive\0"; ui_tooltip = "Global default sampling policy for the adaptive sampling consumers,\napplied while 'Enable Adaptive Sampling' is on and the effect's own\nOverride Adaptive Sampling is off. Fixed Quality keeps the requested\nbudget; Depth/Edge Adaptive weights it by local depth/edge complexity;\nFrame-Time Guard scales it by the measured frame time against the\ntarget; Hybrid Adaptive combines both."; > = 0;
uniform float EFX_Framework_TargetFrameTimeMs < __UNIFORM_SLIDER_FLOAT1 ui_category = "Adaptive Sampling"; ui_label = "Target Frame Time (Ms)"; ui_min = 8.0; ui_max = 50.0; ui_step = 0.5; ui_tooltip = "Global default frame-time target for the Frame-Time Guard and Hybrid\nAdaptive policies, in milliseconds (16.7 ms = 60 FPS): the sample\nbudget starts shrinking at 90% of this budget and reaches full\nreduction at 135%. Inherited by every consumer whose Override Adaptive\nSampling is off."; > = 16.7;
uniform float EFX_Framework_MinimumBudgetRatio < __UNIFORM_SLIDER_FLOAT1 ui_category = "Adaptive Sampling"; ui_label = "Minimum Sample Budget Ratio"; ui_min = 0.25; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Global default lower bound on the sample budget under frame-time\npressure: the budget is never scaled below this fraction of the\nrequested samples. Inherited by every consumer whose Override Adaptive\nSampling is off."; > = 0.5;
uniform float EFX_Framework_SkipLowDepthWeightColor < __UNIFORM_SLIDER_FLOAT1 ui_category = "Adaptive Sampling"; ui_label = "Skip Low Depth-Weight Color"; ui_min = 0.0; ui_max = 0.25; ui_step = 0.01; ui_tooltip = "Global default threshold for skipping color taps when the depth\nbilateral weight is negligible. 0 disables the early rejection.\nApplied full-screen by every effect that reads the setting and has not\nenabled its own 'Override Adaptive Sampling' (Global Illumination's\nSkip Low Depth-Weight Color Taps)."; > = 0.02;


// ---------------------------------------------------------------------------

// ---------------------------------------------------------------------------
// 7. Motion Vectors. The group's single shared motion-vector provider.
//    SEVENTH group. "Implementation" is intentionally the FIRST setting and
//    "Quality" the second, matching every other EchelonFX effect's primary
//    group contract. The settings are consumed only by this file's own
//    estimator passes (the published vector contract is quality-agnostic),
//    so this group needs no control-texture texel: the 13x1 layout is
//    unchanged for these uniforms and no consumer reads them.
//
//    Implementations (all original EchelonFX code; the estimation FAMILIES
//    follow techniques documented from the studied reference estimators -
//    pyramid candidate search, reduced-resolution estimation - without
//    reusing any external code; see the quality matrix in the technique
//    comment below):
//      0 Same-Pixel Validation     - zero-search correspondence check of the
//                                    same pixel against the previous frame;
//                                    confidence from color agreement, modu-
//                                    lated by the local stability span.
//      1 Nine-Point Local Match    - bounded small-window block matching
//                                    (center + 4 axial + 4 diagonal candi-
//                                    dates) with optional half-texel subpixel
//                                    refinement (the retained

//                                    Stabilization effect, generalized).
//      2 Coarse-to-Fine Pyramid    - two-level multiscale search (1/16 seed
//                                    grid, 1/4 refinement) for large dis-
//                                    placements at bounded cost, published
//                                    through the same full-resolution contract.
//      3 Quantized Quarter-Res     - reduced-resolution (1/4) estimation with
//                                    the flow snapped to a half-coarse-texel
//                                    grid (a 2-px lattice at full resolution):
//                                    the deliberate low-cost / stepped-precision
//                                    point of the family with candidate-margin
//                                    ambiguity rejection.
// ---------------------------------------------------------------------------
uniform bool EFX_Motion_Enable <
    ui_category = "Motion Vectors";
    ui_label = "Enable Motion Vectors";
    ui_tooltip = "Master switch of the shared motion-vector provider, disabled by\ndefault. While disabled, the provider publishes the explicit invalid\nstate (validity flag 0) every frame - stale vectors are never left\navailable - and only the publication passes and the per-frame history\ncopies continue so re-enabling converges immediately. Temporal\nStabilization and the other temporal consumers read the published\nfield; disabling the provider makes them fall back to their\ncurrent-frame behavior, and disabling Temporal Stabilization (or\nsetting its strength to zero) never disables this provider. Effects\nwith Override Motion Vectors enabled still consume the published field\nwhen available.";
 ui_category_closed = 1;> = false;
uniform int EFX_Motion_Implementation <
    ui_category = "Motion Vectors";
    ui_label = "Implementation";
    ui_type = "combo";
    ui_items = "Same-Pixel Validation\0Nine-Point Local Match\0Coarse-to-Fine Pyramid\0Quantized Quarter-Res\0";
    ui_tooltip = "Active motion-vector estimation algorithm of the shared provider.\nSame-Pixel Validation checks the same pixel's correspondence against\nthe previous frame (cheapest, zero search). Nine-Point Local Match\nruns bounded small-window block matching (center, 4 axial and 4\ndiagonal candidates) with optional subpixel refinement. Coarse-to-Fine\nPyramid searches a 1/16 seed grid and refines at 1/4 resolution for\nlarge displacements at bounded cost. Quantized Quarter-Res estimates\nat 1/4 resolution and snaps the flow to a 2-pixel lattice: the\ndeliberate low-cost, stepped-precision point of the family. All\nimplementations publish the identical versioned\nvector/confidence/validity contract and differ only in estimation\nquality and cost. Switching implementations preserves every shared\nsetting; the published field is rebuilt from scratch each frame, so no\nstale vectors survive the transition.";
> = 1;
uniform int EFX_Motion_Quality <
    ui_category = "Motion Vectors";
    ui_label = "Quality";
    ui_type = "combo";
    ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0";
    ui_tooltip = "Estimation quality of the shared motion-vector provider: Performance\nruns the lowest-cost configuration of the selected implementation\n(reduced candidate budgets, no refinement); Balanced is the practical\naccuracy/cost compromise; Quality widens the search coverage and adds\nsubpixel refinement; Ultra maximizes the worthwhile fidelity (widest\ncandidate budget and refinement ladder) within the bounded budget.\nGlobal follows the Quality level of this framework effect, exactly\nlike every other EchelonFX Global entry. Every implementation\ninterprets the same tier semantics. Quality never changes the\npublished contract (units, channels, confidence semantics).";
> = 1;
uniform float EFX_Motion_SearchRadius <
    __UNIFORM_SLIDER_FLOAT1
    ui_category = "Motion Vectors";
    ui_label = "Motion Search Radius (Pixels)";
    ui_min = 1.0; ui_max = 16.0; ui_step = 1.0;
    ui_tooltip = "Maximum per-stage candidate offset of the search-based\nimplementations, in full-resolution pixels. Nine-Point Local Match\nplaces its axial and diagonal candidates exactly this many pixels from\nthe center; Quantized Quarter-Res maps it onto its 1/4 grid (rounded\nradius / 4, tier-capped - at the default radius the cap already binds\nat Balanced and every higher tier, so the upper tiers only add reach\nonce this slider is raised). Neutral for Same-Pixel Validation (no\nsearch) and for Coarse-to-Fine Pyramid: the pyramid's reach follows\nits own quality-tier ladder on the 1/16 seed grid (16-pixel texels,\nbeyond this slider's 1-16 pixel domain). The published field is\nbounded by Maximum Accepted Displacement regardless.";
> = 6.0;
uniform float EFX_Motion_ConfidenceThreshold <
    __UNIFORM_SLIDER_FLOAT1
    ui_category = "Motion Vectors";
    ui_label = "Confidence Threshold";
    ui_min = 0.0; ui_max = 1.0; ui_step = 0.05;
    ui_tooltip = "Minimum raw estimation confidence for a vector to be published as\nvalid. Matches below the threshold publish with the validity flag 0\n(untrusted) instead of pretending to be accurate zero motion -\nambiguous or failed matches can never masquerade as valid zero\nvectors. 0 disables the publish-side rejection. With 'Preserve raw\nestimate' the raw confidence in the published B channel stays separate\nfrom this acceptance threshold, so consumers can apply their own\nstricter policies; with 'Erase' the B channel is zeroed along with the\nmotion vector.";
> = 0.25;
uniform bool EFX_Motion_Subpixel <
    ui_category = "Motion Vectors";
    ui_label = "Subpixel Refinement";
    ui_tooltip = "Allows Nine-Point Local Match to refine the winning candidate below\none pixel (half-texel cardinal steps at Quality, an additional\nquarter-texel iteration at Ultra, bounded by the quality ladder). With\nthe toggle off, Nine-Point Local Match's Quality and Ultra tiers\nresolve the same 9-candidate integer search as Balanced. Neutral for\nSame-Pixel Validation (no search), for Coarse-to-Fine Pyramid (its\nrefinement stages are tier-driven) and for Quantized Quarter-Res (its\nflow snaps to the 2-pixel lattice by design) - the setting keeps its\nstored value for the other implementations.";
> = true;
uniform bool EFX_Motion_AdaptiveSearch <
    ui_category = "Motion Vectors";
    ui_label = "Adaptive Search";
    ui_tooltip = "Permits the search-based implementations to stop early once a\nnear-exact match is found (a match cost at or below the shared\nnear-exact bound, an absolute color-delta constant), skipping the\nremaining candidate stages of the selected quality tier. All three\nsearch-based implementations honor it - Nine-Point Local Match between\nits candidate rings, Coarse-to-Fine Pyramid after the seed match and\nQuantized Quarter-Res after the zero-offset match - and it never\nexceeds the tier budget: it only avoids work inside it. Same-Pixel\nValidation has no search to shorten.";
> = true;
uniform bool EFX_Motion_DepthAssist <
    ui_category = "Motion Vectors";
    ui_label = "Depth-Assisted Validation";
    ui_tooltip = "Adds the same epoch-validated relative-depth penalty to candidate\nmatching in all four implementations, suppressing matches across depth\ndiscontinuities. Same-Pixel and Nine-Point evaluate it at full\nresolution; Coarse-to-Fine and Quantized Quarter-Res combine their\nluma costs with one center-depth comparison per candidate at the\nactive estimation scale. This center-depth approximation preserves\nshared depth-discontinuity rejection without a full-resolution depth\ngather. Depth is sampled only when this toggle is enabled and the\nFramework reports usable depth; otherwise matching remains\ncolor/luma-only.";
> = true;
uniform float EFX_Motion_AmbiguityReject <
    __UNIFORM_SLIDER_FLOAT1
    ui_category = "Motion Vectors";
    ui_label = "Ambiguity Rejection";
    ui_min = 0.0; ui_max = 1.0; ui_step = 0.05;
    ui_tooltip = "Rejects matches whose best candidate does not clearly win: when the\nnormalized margin between the best and the runner-up cost falls below\nthis fraction, the match is treated as ambiguous and publishes as\nuntrusted (validity 0) instead of guessing. 0 disables the rejection.\nSame-Pixel Validation has a single hypothesis and is never ambiguous;\nNine-Point Local Match and Quantized Quarter-Res track their candidate\nmargins directly; Coarse-to-Fine Pyramid evaluates the margin at its\n1/4 refinement level.";
> = 0.0;
uniform float EFX_Motion_MaxDisplacement <
    __UNIFORM_SLIDER_FLOAT1
    ui_category = "Motion Vectors";
    ui_label = "Maximum Accepted Displacement (Pixels)";
    ui_min = 1.0; ui_max = 256.0; ui_step = 1.0;
    ui_tooltip = "Largest current-to-previous displacement the provider publishes as\nvalid, in full-resolution pixels. Matches beyond this bound are\npublished as invalid at the publish boundary regardless of the\nimplementation that produced them (the coarse pyramid levels reach\nfarthest and rely on this bound most). 96 pixels covers every\nrealistic post-processing reprojection while keeping edge stretching\nbounded.";
> = 96.0;
uniform int EFX_Motion_InvalidMode <
    ui_category = "Motion Vectors";
    ui_label = "Invalid-Vector Handling";
    ui_type = "combo";
    ui_items = "Erase (zero vectors)\0Preserve raw estimate\0";
    ui_tooltip = "What the RG channels of an INVALID publication carry (the validity\nflag is 0 either way, and every conforming consumer must gate on that\nflag before interpreting the field): Erase zeroes the displacement so\nno downstream reader can ever observe a motion value that was not\naccepted as valid; Preserve keeps the raw best estimate and its\nconfidence visible for diagnostics. The default is the conservative\nErase.";
> = 0;


// ---------------------------------------------------------------------------
// 8. Global Chromatic Aberration. Consumed only by the chromatic-aberration
//    capable effects (color- and light-transport effects); structural,
//    restorative and detail effects (denoisers, anti-aliasing,
//    local contrast, sharpening, relief, clarity, temporal stabilization)
//    deliberately do not incorporate the chromatic-aberration system, and
//    neither does the HDR color effect (a color-grading effect, not a
//    chromatic one) nor the Lighting effects (ambient occlusion, SSGI, SSR

//
//    The Lens Profile shape parameters (red/blue amplitudes and radial
//    power) are now hardcoded sentinels (1.0, 1.0, 2.0) published into
//    control texel 3 .y/.z/.w - the lens description is one physical
//    constant, not a user-tunable global, so the three Lens Profile
//    sliders (Lens Red Amplitude, Lens Blue Amplitude, Lens Radial Power)

//    displaced-source fetches now do a direct back-buffer sample instead of
//    the Gaussian scatter blur); the texel 9 .y channel it once occupied now
//    carries the adaptive-sampling minimum budget ratio
//    (EFX_Framework_MinimumBudgetRatio, published alongside the spread in
//    .x and the reserved depth-weight color threshold in .z).
//
//    The global CA application is this effect's own full-screen CAPS pass
//    (between the pristine capture and the motion estimation below): the
//    resolved style is painted across the entire frame, and an effect's
//    'Override Chromatic Aberration' toggle layers the LOCAL style only
//    inside that effect's active region on top of it. EIGHTH group.
// ---------------------------------------------------------------------------
uniform int EFX_Framework_CA <
    ui_category = "Chromatic Aberration";
    ui_label = "Implementation";
    ui_type = "combo";
    ui_items = "None\0RGB Shift\0Radial Zoom\0Spectral Dispersion\0Spectral Fringe\0Lens Profile\0";
    ui_tooltip = "Global lens-fringe style, applied across the entire frame by the\nframework's own full-screen chromatic-aberration pass. An effect's\n'Override Chromatic Aberration' toggle layers that effect's local\nstyle inside its active region on top of the global pass and reroutes\nonly the style and strength (the spread always stays the global\nvalue). None costs nothing. RGB Shift translates the red/blue channels\nradially; Radial Zoom scales them about the screen center; Spectral\nDispersion sweeps a 7-wavelength prism-style dispersion\n(Cauchy-equation wavelength-dependent offset, shorter wavelengths bend\nmore; CIE-palette RGB weighting, DC-normalized so flat fields\nreproduce exactly); Spectral Fringe sweeps an 8-tap energy-normalized\nwavelength spread along the radial direction; Lens Profile applies the\nphysical radial model: an aspect-corrected displacement (circular on\nany display shape) that grows as radius^power with the red/blue\namplitudes fixed at 1.0. Per-effect overrides live in each effect's\nown Chromatic Aberration group.";
 ui_category_closed = 1;> = 0;
uniform float EFX_Framework_CAStrength <
    __UNIFORM_SLIDER_FLOAT1
    ui_category = "Chromatic Aberration";
    ui_label = "CA Strength";
    ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_tooltip = "Global displacement magnitude of the chromatic-aberration style,\napplied across the entire frame by the framework's full-screen pass. 0\ndisables the fringing entirely (the pass is bypassed at zero cost).\nEffects with 'Override Chromatic Aberration' enabled use their own\nstrength inside their region instead.";
> = 0.1;
uniform float EFX_Framework_CASpread <
    __UNIFORM_SLIDER_FLOAT1
    ui_category = "Chromatic Aberration";
    ui_label = "CA Spread";
    ui_min = 0.0; ui_max = 2.0; ui_step = 0.01;
    ui_tooltip = "Global spatial spread of the chromatic-aberration fringe. 1.0 (the\ndefault) keeps each style's calibrated displacement; higher values\nwiden the fringe area; lower values tighten it (0 collapses the\ndisplaced taps onto the center pixel). Applies to every CA mode (RGB\nShift, Radial Zoom, Spectral Dispersion, Spectral Fringe, Lens\nProfile) and always stays this global value - per-effect overrides\nreroute only the style and strength.";
> = 1.0;


// ---------------------------------------------------------------------------
// 9. Global Debanding & Dithering. The global systems are applied by this
//    effect's own full-screen DebandDither pass (the last pass of the
//    technique): debanding first (reconstruct quantized gradients), dithering
//    last (mask residual quantization at the resolved output bit depth), so
//    the debanded and dithered frame is what every downstream EchelonFX effect
//    consumes - exactly one full-screen application regardless of which (or
//    how many) effects are active. The per-effect kernel stage
//    (EFX_Kernel_DebandDither) applies ONLY while an effect's Override
//    Debanding & Dithering toggle is enabled, restricted to the areas or
//    regions where that effect is active (mirroring the Override Film Grain
//    contract); with the override off the effect's composite passes through
//    untouched and inherits this full-screen application. The resolved
//    systems are published into control texels 4/5 for that per-effect
//    resolver (EFX_Kernel_DebandDitherState) and its three shared diagnostic
//    views. Both systems default to Off. NINTH group.
// ---------------------------------------------------------------------------
uniform int EFX_Framework_DebandMode <
    ui_category = "Debanding & Dithering";
    ui_label = "Debanding System";
    ui_type = "combo";
    ui_items = "Off\0Standard\0Advanced\0";
    ui_tooltip = "Global debanding system, applied across the entire frame by the\nframework's own full-screen pass (after the film-grain pass, before\nevery other EchelonFX effect): it reconstructs colors that output\nquantization destroyed by averaging threshold-accepted back-buffer\nneighbors along a deterministic rotated sampling pattern (no temporal\nrandomness, so the image stays stable frame to frame). Off costs\nnothing. Standard runs one neighborhood pass at the resolved sampling\nquality; Advanced runs two passes, the second at a doubled radius, for\nwider banding steps. Detection, strength and sampling follow the\ncontrols below; the acceptance threshold is bit-depth aware (one unit\nequals one LSB of the resolved output bit depth), so the same slider\nstays correct at 8, 10 or 16 bits. Edges, texture and effect\ncontributions above the threshold are preserved, not blurred. Effects\nwith 'Override Debanding & Dithering' enabled apply their own\nconfiguration inside their region instead of inheriting this one.";
 ui_category_closed = 1;> = 0;
uniform float EFX_Framework_DebandStrength <
    __UNIFORM_SLIDER_FLOAT1
    ui_category = "Debanding & Dithering";
    ui_label = "Debanding Strength";
    ui_min = 0.0; ui_max = 1.0; ui_step = 0.05;
    ui_tooltip = "Global intensity of the debanding reconstruction: how far accepted\nneighborhood evidence may pull a pixel toward the local average. 0\nleaves the image untouched; 1 applies the full weighted average of\naccepted samples. Acceptance is threshold-gated, so raising the\nstrength never blurs edges or fine detail that exceeds the Banding\ndetection threshold.";
> = 0.75;
uniform float EFX_Framework_DebandThreshold <
    __UNIFORM_SLIDER_FLOAT1
    ui_category = "Debanding & Dithering";
    ui_label = "Banding Detection Threshold";
    ui_min = 0.0; ui_max = 4.0; ui_step = 0.05;
    ui_tooltip = "Global sensitivity of the banding detector, in LSB units of the\nresolved output bit depth (1.0 = one least-significant-bit step at\n8/10/16 bits, resolved from Output bit depth below). Neighborhood\nsamples within this distance of the pixel count as banding evidence\nand are averaged; anything beyond is preserved as detail. Lower values\nreact only to exact quantization steps; higher values also smooth\nsmall-scale gradients at the cost of some micro-detail.";
> = 1.0;
uniform int EFX_Framework_DebandSampling <
    ui_category = "Debanding & Dithering";
    ui_label = "Sampling Quality";
    ui_type = "combo";
    ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0";
    ui_tooltip = "Global debanding neighborhood: Performance samples 4 taps at up to 4\npx radius in one iteration; Balanced widens to 8 px; Quality adds a\nsecond iteration (8 taps, reach up to 12 px); Ultra extends the reach\nto 20 px and fades sample acceptance smoothly instead of dropping it\n(8 taps). Every level changes both the sampling footprint and the\nfiltering behavior. Global follows the shared quality level of the\n'EchelonFX | Framework' effect, so the debanding neighborhood tracks\nthe same quality system as every other EchelonFX feature.";
> = 4;
uniform int EFX_Framework_DitherMode <
    ui_category = "Debanding & Dithering";
    ui_label = "Dithering System";
    ui_type = "combo";
    ui_items = "Off\0Ordered\0Blue Noise\0";
    ui_tooltip = "Global dithering system, applied by the framework's full-screen pass\nafter debanding. Off costs nothing. Ordered applies a deterministic\n8x8 Bayer matrix (stable spatial grid, no texture fetch). Blue Noise\nsamples the shared 64x64 high-pass-ranked, blue-noise-inspired tile\n(point-sampled and tiled; not a spectrally certified STBP set). Both\nare temporally stable by design - no frame-varying term - and their\namplitude is exactly bounded to half an LSB of the resolved output bit\ndepth scaled by Dithering Strength, so dithering can never push a\ncolor beyond one quantization step.";
> = 0;
uniform float EFX_Framework_DitherStrength <
    __UNIFORM_SLIDER_FLOAT1
    ui_category = "Debanding & Dithering";
    ui_label = "Dithering Strength";
    ui_min = 0.0; ui_max = 1.0; ui_step = 0.05;
    ui_tooltip = "Global amplitude of the dithering signal. 1.0 is the classic\nfull-scale dither (+/- 0.5 LSB of the resolved output bit depth);\nlower values scale the perturbation down proportionally. 0 disables\nthe perturbation entirely. Applied in the output color domain after\ndebanding.";
> = 1.0;
uniform int EFX_Framework_OutputBitDepth <
    ui_category = "Debanding & Dithering";
    ui_label = "Output Bit Depth";
    ui_type = "combo";
    ui_items = "Auto\06-bit\08-bit\010-bit\016-bit\0";
    ui_tooltip = "Output precision the dithering amplitude and the debanding threshold\nare computed against. Auto follows the back buffer: the reported bit\ndepth on standard SDR back buffers, 10 bits on the HDR10 (PQ/HLG)\nencodings and an FP16 mantissa step on scRGB, so dithering and banding\ndetection stay correctly scaled when the display chain changes. The\nmanual entries override the detection where it is unavailable or known\nto be wrong (for example a 10-bit display chain that reports 8).";
> = 0;


// ---------------------------------------------------------------------------
// 10. Global Debug. Drives every EchelonFX effect's diagnostic output while it
//    is not set to Normal; the Normal entry hands control back to each
//    effect's own Debug group. The "Split screen side" selector is
//    intentionally the FIRST setting of the group and, like the Depth Buffer
//    group's presence detection, is a framework-only setting with no
//    per-effect counterpart. TENTH (last) group.
// ---------------------------------------------------------------------------
uniform int EFX_Framework_DebugSplit <
    ui_category = "Debug";
    ui_label = "Split Screen Side";
    ui_type = "combo";
    ui_items = "Right\0Left\0";
    ui_tooltip = "Which half of the shared Split Screen A/B diagnostic shows the\nprocessed output. Right (default): the pristine pre-effect frame\ncaptured by this framework on the left half and the processed frame on\nthe right half. Left swaps the halves: the processed frame on the left\nand the pristine frame on the right. Applies to every effect's Split\nScreen A/B view - both the global Debug view below and each effect's\nown Debug group entry - and is chain-safe under both layouts.\nFramework-only setting with no per-effect counterpart.";
 ui_category_closed = 1;> = 0;
uniform int EFX_Framework_Debug <
    ui_category = "Debug";
    ui_label = "Debug View";
    ui_type = "combo";
    ui_items = "Normal\0Split Screen A/B\0Raw Effect\0Absolute Difference\0Signed Contribution\0Depth Buffer\0";
    ui_tooltip = "Global diagnostic view applied to every EchelonFX effect. Normal hands\ncontrol back to each effect's own Debug group. Split Screen A/B is\nchain-safe and shows the pristine pre-effect frame captured by this\nframework on one half and the fully processed frame on the other half;\nthe 'Split screen side' selector above decides which half shows which\n(Right default: pristine left, processed right). Raw Effect, Absolute\nDifference and Signed Contribution inspect each effect's layer (for a\nsingle-effect inspection, set the Debug view inside that effect's own\nDebug group). Depth Buffer renders the linearized depth buffer with\nthe background, foreground and midground bands color-coded, highlights\nthe resolved depth range (Full Screen shows all three bands, Custom\nRange highlights its near/far span) and flags an unusable depth buffer\nin magenta. The effect-specific diagnostic views are only available\nfrom each effect's own Debug group.";
> = 0;

// Sparse 24-point 6x4 grid over the depth buffer. An absent, dummy or freshly
// cleared depth plane is exactly constant, while any real rendered scene
// varies across the frame. EFX_SampleDepth applies ReShade's documented
// linearization and clamping; the grid UVs stay inside [0,1]. The x axis
// spans 6 columns and the y axis 4 rows, so the divisor must differ per axis
// (a single /6.0 divisor confined the probe rows to the top 58.3% of the
// frame and let constant upper regions mask real depth below).
float EFX_Framework_DetectDepthVariation()
{
    float dmin = 2.0;
    float dmax = -1.0;
    [unroll]
    for (int i = 0; i < 24; ++i)
    {
        // Unsigned divide/modulo: fxc does not emit its signed-integer
        // divide/modulo runtime diagnostic (X3556) for the unsigned form
        // (same policy as EFX_FrameTag in EchelonFX_Common.fxh).
        uint gx = (uint)i % 6u;
        uint gy = (uint)i / 6u;
        float2 uv = (float2(float(gx), float(gy)) + 0.5) / float2(6.0, 4.0);
        float d = EFX_SampleDepth(uv);
        dmin = min(dmin, d);
        dmax = max(dmax, d);
    }
    return (dmax - dmin) > 1.0e-3 ? 1.0 : 0.0;
}

// Control publisher: one pass, thirteen output texels (slot = pixel index).
// Depth presence is consumed only by texel 1, so the 24-probe variation scan
// runs only in that slot's invocation: the other eleven slots return their
// static uniforms without touching the depth buffer (11/12 of the scan cost

// evaluated the same expression per invocation and discarded it in eleven of
// the twelve slots).
float4 EFX_Framework_Pixel(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    float4 outColor;
    int slot = (int)pos.x;
    if (slot == 0)
        outColor = float4(float(EFX_Framework_DepthLayer), EFX_Framework_DepthNear, EFX_Framework_DepthFar, EFX_KERNEL_MAGIC);
    else if (slot == 1)
        outColor = float4(EFX_Framework_DepthCull,
            EFX_Framework_DepthDetection ? EFX_Framework_DetectDepthVariation() : 1.0,
            float(EFX_Framework_CA), EFX_Framework_CAStrength);
    else if (slot == 2)
        outColor = float4(float(EFX_Framework_Blend), EFX_Framework_Opacity, float(EFX_Framework_Quality), float(EFX_Framework_Debug));
    else if (slot == 3)
        // CA lens parameters (red amplitude, blue amplitude, radial power) are
        // now hardcoded sentinels (1.0, 1.0, 2.0); the .y/.z/.w channels are
        // reserved and consumers fall back to EFX_KERNEL_CA_LENS for them.
        outColor = float4(float(EFX_Framework_DebugSplit), 1.0, 1.0, 2.0);
    else if (slot == 4)
        outColor = float4(float(EFX_Framework_DebandMode), EFX_Framework_DebandStrength, EFX_Framework_DebandThreshold, float(EFX_Framework_DebandSampling));
    else if (slot == 5)
        outColor = float4(float(EFX_Framework_DitherMode), EFX_Framework_DitherStrength, float(EFX_Framework_OutputBitDepth), float(EFX_Framework_RayTracingEnable));
    else if (slot == 6) // depth-buffer baseline; independent of presence detection.
        outColor = float4(saturate(EFX_Framework_DepthBaseline / 100.0),
                          float(EFX_Framework_AdaptiveSamplingEnable), float(EFX_Framework_SamplingPolicy), EFX_Framework_TargetFrameTimeMs);
    else if (slot == 7) // Ray Tracing globals: enable + shared reach/FOV and derived Jitter Pattern state.
        outColor = float4(float(EFX_Framework_RayTracingEnable),
                          EFX_Framework_RayLength, EFX_Framework_CameraFOV,
                          ((EFX_Framework_JitterPattern > 0) ? 1.0 : 0.0));
    else if (slot == 8) // Ray Tracing globals continued: Jitter Pattern is published as Off (0), Interleaved Gradient (1) or Blue Noise (2). Ray Spread and Dispersion

        // Scatter / Dispersion parameter of EFX_Kernel_RTState (no overload
        // accepts them); the framework publishes 0.0 here so the channels
        // stay reserved and inert for the backward-compatible texel layout.
        outColor = float4(float(EFX_Framework_JitterPattern),
                          0.0, 0.0,
                          0.0);
    else if (slot == 9) // CA globals continued (CA Spread in .x) plus the framework's
        // Adaptive Sampling global defaults (Minimum Sample Budget Ratio in
        // .y, Skip Low Depth-Weight Color in .z, published alongside the
        // per-effect Adaptive Sampling contract) and the screenshot guard in
        // .w: 1.0 only while ReShade captures a screenshot, collapsing the
        // shared debug compositor's diagnostic views to Normal output for
        // that frame.
        outColor = float4(EFX_Framework_CASpread, EFX_Framework_MinimumBudgetRatio, EFX_Framework_SkipLowDepthWeightColor, EFX_Framework_ScreenshotActive ? 1.0 : 0.0);
    else if (slot == 10) // Film Grain globals: enable, implementation, amount, size.
        outColor = float4(EFX_Framework_GrainEnable ? 1.0 : 0.0,
                          float(EFX_Framework_GrainImplementation),
                          EFX_Framework_GrainAmount, EFX_Framework_GrainSize);
    else if (slot == 11) // Film Grain globals continued: anchor, shadow reach,
        // highlight reach, color decorrelation (the shared emulsion response
        // window every grain implementation consumes).
        outColor = float4(EFX_Framework_GrainAnchor, EFX_Framework_GrainShadowReach,
                          EFX_Framework_GrainHighlightReach, EFX_Framework_GrainDecorrelation);
    else // slot 12: the freshness record - the current frame tag and epoch,
        // written EVERY frame this technique runs. The shared
        // EFX_Kernel_FrameworkActive verdict in EchelonFX_Kernel.fxh validates
        // this record so disabling the framework in the ReShade panel
        // deactivates every framework-driven consumer path on the next frame
        // (control texels keep their last written values while the technique
        // is off, so the texel-0 magic alone cannot distinguish "running" from

        // exactly representable in RGBA16F.
        outColor = float4(EFX_FrameTag(EFX_Motion_FrameCount), EFX_FrameEpoch(EFX_Motion_FrameCount), 1.0, 1.0);
    return outColor;
}

// Pristine-frame capture: copies the game's back buffer exactly as it was
// before any EchelonFX effect ran this frame. This pass must run before every
// other EchelonFX effect (keep the framework ordered first), because the
// Split Screen A/B debug view of every effect uses this texture as its
// "original" half. tex2Dlod keeps the copy free of implicit derivatives.
float4 EFX_Framework_OriginalPixel(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    // The shared half-texel clamp keeps the capture consistent with every
    // other back-buffer read in the suite (bit-identical here: the vertex
    // stage's [0,1] UVs resolve to the same texels under CLAMP addressing,
    // and interior pixels are unaffected).
    return tex2Dlod(ReShade::BackBuffer, float4(EFX_ClampUV(uv), 0.0, 0.0));
}

// Full-screen chromatic-aberration pass. The framework is the CA publisher
// (EFX_Framework_Pixel writes the resolved CA mode/strength/spread into the
// control texture every effect consumes), but publication alone does not paint

// effect's affected region (the local EFX_CA_Fringe call in each effect's
// composite), so when OverrideCA was OFF the fringe appeared only where the
// effect happened to render (e.g. the DoF circle of confusion) and the rest of
// the frame stayed clean. This pass closes that gap by applying the framework's
// own resolved CA style across the entire frame directly to the back buffer.
// It runs AFTER FrameworkOriginalCapture (so the pristine pre-CA frame is
// preserved for the Split Screen A/B diagnostic and the motion estimator's
// current-frame source) and BEFORE the motion estimation passes (so the
// estimator's current-vs-previous color delta stays a pure motion signal, not a
// CA-modified one). The CA mode/strength/spread are read from this effect's
// own globals directly - no control-texel fetch is needed (we ARE the
// publisher). The lens shape is the hardcoded shared sentinel (1.0, 1.0, 2.0);
// EFX_CA_Source ignores the lens parameter for every mode that does not read
// it (modes 1-4 after the reorder) and consumes the hardcoded radial-power
// form for Lens Profile (mode 5), so the literal float3(1.0, 1.0, 2.0) is the
// same value the framework publishes into control texel 3 .yzw. When the
// resolved Implementation is None (mode 0) or Strength is <= 0, the pass
// returns the untouched source (bit-identical, no extra sampling).
float4 EFX_Framework_CAPS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    float4 src = EFX_SampleColor(uv);
    // Resolve CA from the framework's own globals (no texel fetch needed -
    // we're the publisher).
    int caMode = EFX_Framework_CA;
    float caStrength = EFX_Framework_CAStrength;
    float caSpread = EFX_Framework_CASpread;
    float3 caLens = float3(1.0, 1.0, 2.0); // hardcoded defaults (lens params were removed)
    // Bypass when None or strength <= 0.
    if (caMode <= 0 || caStrength <= 0.0)
        return src;
    float3 fringe = EFX_CA_Fringe(src.rgb, uv, caMode, caStrength, caLens, caSpread, 0.0);
    return float4(src.rgb + fringe, src.a);
}

// Full-screen film-grain pass. The framework is the Film Grain publisher
// (EFX_Framework_Pixel writes the resolved enable/implementation/amount/size
// and the emulsion window into control texels 10/11), and this pass paints the
// actual grain across the entire frame directly on the back buffer. It runs as
// the LAST pass of the technique: after the motion provider, so the estimator
// and its frame history stay grain-free (their current-frame source is the
// pristine capture), and before every other EchelonFX effect, so the grainy
// frame is what each downstream effect consumes. The grain values are read
// from this effect's own globals directly - no control-texel fetch is needed
// (we ARE the publisher). The synthesis delegates to the shared
// EFX_Grain_Apply dispatcher in EchelonFX_FilmGrain.fxh, so the global pass and
// every effect's local 'Override Film Grain' application run the identical
// implementation family. When the master Enable is off, the Implementation is
// None, or the Amount is 0, the pass returns the untouched source
// (bit-identical, no noise evaluation).
float4 EFX_Framework_GrainPS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    float4 src = EFX_SampleColor(uv);
    if (!EFX_Framework_GrainEnable || EFX_Framework_GrainImplementation <= 0 || EFX_Framework_GrainAmount <= 0.0)
        return src;
    float3 delta = EFX_Grain_Apply(pos.xy, src.rgb, EFX_Framework_GrainImplementation,
                                   EFX_Framework_GrainAmount, EFX_Framework_GrainSize,
                                   EFX_Framework_GrainAnchor, EFX_Framework_GrainShadowReach,
                                   EFX_Framework_GrainHighlightReach, EFX_Framework_GrainDecorrelation,
                                   EFX_Framework_Timer * 0.001);
    return float4(src.rgb + delta, src.a);
}

// Full-screen debanding & dithering pass. The framework is the Debanding &
// Dithering publisher (EFX_Framework_Pixel writes the resolved systems into
// control texels 4/5 for the per-effect contract), and this pass paints the
// global configuration across the entire frame directly on the back buffer -
// the same full-screen application contract as the chromatic-aberration and
// film-grain passes above. It runs as the LAST pass of the technique: after
// the film-grain pass, so the debanding neighborhood evaluates the final
// framework frame and the dithering signal is the last operation before the
// quantizing back-buffer write, and before every other EchelonFX effect, so
// the debanded and dithered frame is what each downstream effect consumes.
// This closes the coverage gap of the per-effect kernel stage: the shared
// kernel stage (EFX_Kernel_DebandDither) applies only while an effect's
// Override Debanding & Dithering is enabled (region-restricted to the
// effect's active areas), so with the override off the global systems were

// was debanded and dithered once per chained effect and not at all when no
// effect was enabled. This pass makes the global systems framework-native:
// exactly one full-screen application regardless of which (or how many)
// effects are active, and every effect with its override off passes its
// composite through untouched instead of re-applying the shared settings.
// The values are read from this effect's own globals directly - no
// control-texel fetch is needed (we ARE the publisher). The stage delegates
// to the exact shared helpers the per-effect kernel stage uses
// (EFX_Deband_Apply, EFX_Dither_Pattern), so the global pass and every
// effect's local application run the identical implementation family. When
// both systems are Off the pass returns the untouched source (bit-identical,
// no extra sampling). The Sampling quality selector carries its trailing
// Global entry and resolves through the same EFX_Kernel_Quality mechanism
// every quality selector uses.
float4 EFX_Framework_DebandDitherPS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    float4 src = EFX_SampleColor(uv);
    if (EFX_Framework_DebandMode <= 0 && EFX_Framework_DitherMode <= 0)
        return src;
    int resolvedBits = EFX_Dither_ResolvedBitDepth(EFX_Framework_OutputBitDepth);
    int sampling = EFX_Kernel_Quality(EFX_Framework_DebandSampling, true, EFX_Framework_Quality, EFX_KERNEL_DEBAND_SAMPLING);
    // Debanding first (reconstruct quantized gradients), dithering last (mask
    // residual quantization at the resolved output bit depth) - the same stage
    // order the shared kernel application documents.
    float3 color = EFX_Deband_Apply(src.rgb, uv, pos.xy, EFX_Framework_DebandMode,
                                    sampling, EFX_Framework_DebandStrength,
                                    EFX_Framework_DebandThreshold, resolvedBits);
    if (EFX_Framework_DitherMode > 0 && EFX_Framework_DitherStrength > 0.0)
    {
        float amplitude = saturate(EFX_Framework_DitherStrength) * EFX_Dither_LSB(resolvedBits);
        color += (EFX_Dither_Pattern(pos.xy, EFX_Framework_DitherMode) - 0.5) * amplitude;
    }
    return float4(color, src.a);
}

// ---------------------------------------------------------------------------
// Motion-vector provider (Motion Vectors group, SEVENTH framework group).
//
// The provider estimates current-to-previous screen-space motion from the
// pristine pre-effect capture (this technique's FrameworkOriginalCapture pass
// runs immediately before the estimator passes) and the ReShade depth buffer,
// and publishes the versioned vector/confidence/validity contract declared in
// EchelonFX_Motion.fxh. It never reads a downstream composited image, so
// there is no feedback cycle from Temporal Stabilization or any other
// consumer, and vector quality is independent of every consumer's settings.
//
// Estimation families follow techniques documented from the studied reference
// estimators (pyramid candidate search, reduced-resolution estimation, bounded
// neighborhood matching). All code below is original EchelonFX implementation;
// no external shader text was copied (the reference licenses — CC BY-NC,
// all-rights-reserved, permission-gated and unlicensed files — forbid reuse;
// see the group README).
//
// Quality configuration matrix (resolved tier: Performance/Balanced/Quality/
// Ultra; the Global entry follows the framework Quality uniform):
//
//  Same-Pixel Validation     P: center match only
//                            B: + 4-neighbor stability span
//                            Q: + 8-neighbor stability span
//                            U: + 12-neighbor span (adds a 2 px axial ring)
//  Nine-Point Local Match    P: 5 candidates (center + 4 axial at the search
//                               radius), no refinement
//                            B: 9 candidates (adds the 4 diagonal offsets)
//                            Q: 9 candidates + half-texel subpixel iteration
//                               (Subpixel refinement enabled)
//                            U: 9 candidates + half- and quarter-texel
//                               subpixel iterations
//  Coarse-to-Fine Pyramid    P: 1/16 seed grid radius 2 (25 candidates,
//                               single-texel luma + optional depth cost), bilinear seed
//                               upsample, no fine refinement
//                            B: seed radius 3 (49), 5-candidate fine
//                               tournament, 4 axial +/-1 fine-texel refinement
//                            Q: seed radius 4 (81), + 4 diagonal refinements
//                            U: seed radius 5 (121), + 2 extra diagonal
//                               half-step candidates (the quarter-res luma is
//                               POINT-sampled, so the half-step offsets resolve
//                               to whole-texel hypotheses - an additional
//                               perturbation test around the winner, not true
//                               sub-texel refinement; the tier's real fidelity
//                               gain over Q is the wider seed radius plus the
//                               extra hypothesis check)
//  Quantized Quarter-Res     P: 9 candidates at 1 coarse texel (4 px reach)
//                            B: 2 coarse texels (8 px)
//                            Q: 3 coarse texels (12 px)
//                            U: 4 coarse texels (16 px)
//                            (all tiers: the candidate radius is additionally
//                            capped by Motion search radius / 4; the flow is
//                            snapped to the half-coarse-texel = 2 px lattice)
//
// Effective search reach: Nine-Point covers +/- Motion search radius px
// (max +/- 16); the Pyramid's seed level reaches +/- radius x 16 px at 1/16
// (up to +/- 80 px at Ultra) plus the fine refinements; Quantized covers its
// coarse-texel reach. Every tier's candidate/refinement budget above is a
// hard bound (Adaptive search may only skip work inside it, never extend it),
// and Maximum accepted displacement clamps the published result regardless
// of the implementation.
//
// Shared-setting mappings per implementation:
//  - Motion search radius: direct for Nine-Point and mapped onto coarse
//    texels for Quantized (radius/4, tier-capped); neutral for Same-Pixel
//    (no search) and for the Pyramid (its seed-grid reach is the documented
//    tier ladder, per the Search Radius tooltip's neutral-fallback clause).
//  - Subpixel refinement: consumed by Nine-Point only (half-texel at
//    Quality, quarter-texel at Ultra); neutral for Same-Pixel, Quantized
//    (the quantization lattice is its contract) and the Pyramid (whose
//    refinement stages are tier-driven, including the Ultra half-fine-texel
//    candidates the quality ladder defines).
//  - Confidence threshold / Maximum accepted displacement / Invalid-vector
//    handling: enforced once at the publish boundary for every implementation.
//  - Depth-assisted validation: folds the same relative-depth penalty into
//    candidate matching for all four implementations. Full-resolution paths
//    use color deltas; reduced-resolution paths combine their luma windows
//    with one center-depth sample per candidate at the active estimation
//    scale. Previous-depth epoch is checked at every candidate; when the
//    toggle is off or depth is unusable, no depth fetch is performed.
//  - Ambiguity rejection: best-vs-runner-up margin for the search-based
//    implementations; Same-Pixel has a single hypothesis and is never
//    ambiguous.
// ---------------------------------------------------------------------------

// Resolved provider quality: routed through the shared EFX_Kernel_Quality
// mechanism (the provider IS the framework effect, so the framework is always
// "active" from its own perspective) - the same inheritance semantics every
// EchelonFX Global entry implements, from the single source of truth rather
// than a private copy of the rule.
int EFX_Motion_ResolvedQuality()
{
    return EFX_Kernel_Quality(EFX_Motion_Quality, true, EFX_Framework_Quality, EFX_KERNEL_QUALITY);
}

// History freshness: the meta record must carry the current interface
// version, the PREVIOUS frame's tag and the matching epoch term (the provider
// ran and stored its history last frame). A cleared/never-written meta (all
// zeros) fails the checks; a framework that stopped running expires the
// publication through the tag mismatch, and a provider disabled for exactly
// one tag period (2047 frames) is caught by the epoch term instead of
// re-validating a 2047-frames-old history for one frame. The provider's own
// per-pixel depth history additionally validates its epoch tag at every
// sample site (see EFX_Motion_MatchCost).
bool EFX_Motion_HistoryFresh()
{
    if (EFX_Motion_FrameCount <= 0)
        return false;
    // The shared meta-freshness definition (EFX_Motion_MetaFresh in
    // EchelonFX_Motion.fxh) against the PREVIOUS frame index - the frame the
    // provider's history pass wrote. The early-out above guarantees
    // EFX_Motion_FrameCount >= 1 here so the helper's max is a no-op, but
    // the helper form documents the intent.
    return EFX_Motion_MetaFresh(EFX_PreviousFrameIndex(EFX_Motion_FrameCount));
}

// Depth-assist gate: the user toggle folded with the framework's own depth-
// presence verdict (texel 1.y, the 24-probe variation scan published by the
// FrameworkControls pass earlier in this technique). The variation scan
// samples the always-bound DepthBufferTex directly, so it is authoritative on

// dropped in ReShade 5.0; the per-effect *_DepthAvailable uniform is retained
// for the 4.x framework-off fallback but is no longer a hard gate when the
// framework runs - see EFX_Kernel_DepthState).
bool EFX_Motion_DepthValid()
{
    // This switch is uniform across the provider draw. Return before reading
    // the Framework control texture when depth assistance is not requested.
    if (!EFX_Motion_DepthAssist)
        return false;
    return EFX_Kernel_Texel(1).y > 0.5;
}

// Shared relative-depth penalty used by all motion-estimation resolutions.
// The previous depth sample must belong to the expected history epoch; a
// missing, stale or disabled depth source contributes exactly zero. Keeping
// this early-out before tex2Dlod makes Depth-Assisted Validation a true
// no-depth-fetch path when the setting is off or Framework depth is unusable.
float EFX_Motion_DepthCost(float2 previousUV, float currentDepth,
                           bool depthValid, float expectedEpoch)
{
    if (!depthValid)
        return 0.0;
    float2 previousDepth = tex2Dlod(EFX_Motion_PrevDepthPoint, float4(previousUV, 0.0, 0.0)).rg;
    if (previousDepth.r > 0.0 && abs(previousDepth.g - expectedEpoch) < 0.25)
    {
        float depthDelta = abs(currentDepth - previousDepth.r) / max(abs(currentDepth), 0.025);
        return min(depthDelta, 1.0) * 0.35;
    }
    return 0.0;
}

// Match cost of one previous-frame candidate position. Retained from the
// Temporal Stabilization estimator (max-channel color delta,
// optional relative depth term, tiny displacement regularizer that resolves
// flat-area ties toward zero flow), retargeted from the stabilizer's
// accumulated history to the provider's pristine-frame history. The depth
// history validates its own epoch tag per sample site, so a stale or
// re-seeded depth plane can never silently contribute a bogus depth term;
// a stored depth of exactly 0 means "no depth stored" and disables the term.
float EFX_Motion_MatchCost(float2 prevUV, float3 currentColor, float currentDepth,
                           bool depthValid, float expectedEpoch, float2 offsetUV)
{
    float2 halfTexel = ReShade::PixelSize * 0.5;
    if (prevUV.x < halfTexel.x || prevUV.y < halfTexel.y ||
        prevUV.x > 1.0 - halfTexel.x || prevUV.y > 1.0 - halfTexel.y)
        return 1000.0;
    float3 previousColor = tex2Dlod(EFX_Motion_PrevColorLinear, float4(prevUV, 0.0, 0.0)).rgb;
    float3 delta = abs(currentColor - previousColor);
    float cost = max(delta.r, max(delta.g, delta.b)) * 2.0;
    cost += EFX_Motion_DepthCost(prevUV, currentDepth, depthValid, expectedEpoch);
    float2 offsetPx = offsetUV / max(ReShade::PixelSize, float2(EFX_EPSILON, EFX_EPSILON));
    cost += dot(offsetPx, offsetPx) * 0.00002;
    return cost;
}

// Candidate bookkeeping shared by the search-based implementations: keeps the
// best and second-best costs so the ambiguity margin is derivable without a
// second pass over the candidates.
void EFX_Motion_Candidate(float2 uv, float2 offsetUV, float3 currentColor, float currentDepth,
                          bool depthValid, float expectedEpoch,
                          inout float2 bestOffset, inout float bestCost, inout float secondCost)
{
    float cost = EFX_Motion_MatchCost(uv + offsetUV, currentColor, currentDepth, depthValid, expectedEpoch, offsetUV);
    if (cost < bestCost)
    {
        secondCost = bestCost;
        bestCost = cost;
        bestOffset = offsetUV;
    }
    else if (cost < secondCost)
    {
        secondCost = cost;
    }
}

// Confidence and ambiguity resolution shared by the search-based
// implementations: confidence is the bounded cost-to-tolerance mapping
// (EFX_MOTION_COST_TOLERANCE, fixed by contract), optionally zeroed by the
// ambiguity margin gate. The margin normalization maps "clear win" to 1 and
// "tie" to 0. Same-Pixel Validation deliberately bypasses this helper: its
// single hypothesis is never ambiguous. The returned alpha is the explicit
// estimator-ran bit consumed by the publish boundary (alpha 1.0 here, alpha
// 0.0 from every estimator early-out - see EFX_Framework_MotionPublishPixel).
float4 EFX_Motion_Finish(float2 bestOffset, float bestCost, float secondCost)
{
    float confidence = saturate(1.0 - bestCost / max(EFX_MOTION_COST_TOLERANCE, 0.001));
    if (EFX_Motion_AmbiguityReject > 0.0)
    {
        float margin = saturate((secondCost - bestCost) / max(secondCost, 1.0e-4));
        if (margin < EFX_Motion_AmbiguityReject)
            confidence = 0.0;
    }
    return float4(bestOffset, confidence, 1.0);
}

// Full-resolution estimate pass: implementations 0 (Same-Pixel Validation)
// and 1 (Nine-Point Local Match). Uniform-coherent early-out when a reduced-
// resolution implementation is selected, the provider is disabled, or the
// history is not fresh - the early-out writes alpha 0, the publish
// boundary's explicit not-run bit (independent of the user's Confidence
// Threshold, which is documented to accept 0 - see EFX_Motion_Finish).
float4 EFX_Framework_MotionEstimateFPixel(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    if (!EFX_Motion_Enable || EFX_Motion_Implementation >= 2 || !EFX_Motion_HistoryFresh())
        return 0.0.xxxx;

    float3 currentColor = tex2Dlod(EFX_FrameworkOriginalSampler, float4(EFX_ClampUV(uv), 0.0, 0.0)).rgb;
    bool depthValid = EFX_Motion_DepthValid();
    float currentDepth = 0.0;
    float expectedEpoch = 0.0;
    if (depthValid)
    {
        currentDepth = EFX_SampleDepth(uv);
        expectedEpoch = EFX_FrameEpoch(EFX_PreviousFrameIndex(EFX_Motion_FrameCount));
    }
    int quality = EFX_Motion_ResolvedQuality();

    if (EFX_Motion_Implementation == 0)
    {
        // Same-Pixel Validation: the zero-offset correspondence is the only
        // hypothesis (never ambiguous), and the local stability span of the
        // CURRENT frame modulates the confidence: flat, temporally stable
        // neighborhoods validate zero motion, while high-contrast detail
        // (where sub-pixel motion hides as texture) demotes it.
        float cost = EFX_Motion_MatchCost(uv, currentColor, currentDepth, depthValid, expectedEpoch, 0.0.xx);
        float2 px = ReShade::PixelSize;
        float span = 0.0;
        if (quality >= 1)
        {
            float3 n = tex2Dlod(EFX_FrameworkOriginalSampler, float4(EFX_ClampUV(uv - float2(0.0, px.y)), 0.0, 0.0)).rgb;
            float3 s = tex2Dlod(EFX_FrameworkOriginalSampler, float4(EFX_ClampUV(uv + float2(0.0, px.y)), 0.0, 0.0)).rgb;
            float3 e = tex2Dlod(EFX_FrameworkOriginalSampler, float4(EFX_ClampUV(uv + float2(px.x, 0.0)), 0.0, 0.0)).rgb;
            float3 w = tex2Dlod(EFX_FrameworkOriginalSampler, float4(EFX_ClampUV(uv - float2(px.x, 0.0)), 0.0, 0.0)).rgb;
            span = max(max(abs(n.r - currentColor.r), abs(n.g - currentColor.g)), abs(n.b - currentColor.b));
            span = max(span, max(max(abs(s.r - currentColor.r), abs(s.g - currentColor.g)), abs(s.b - currentColor.b)));
            span = max(span, max(max(abs(e.r - currentColor.r), abs(e.g - currentColor.g)), abs(e.b - currentColor.b)));
            span = max(span, max(max(abs(w.r - currentColor.r), abs(w.g - currentColor.g)), abs(w.b - currentColor.b)));
        }
        if (quality >= 2)
        {
            float3 ne = tex2Dlod(EFX_FrameworkOriginalSampler, float4(EFX_ClampUV(uv + px * float2( 1, -1)), 0.0, 0.0)).rgb;
            float3 nw = tex2Dlod(EFX_FrameworkOriginalSampler, float4(EFX_ClampUV(uv + px * float2(-1, -1)), 0.0, 0.0)).rgb;
            float3 se = tex2Dlod(EFX_FrameworkOriginalSampler, float4(EFX_ClampUV(uv + px * float2( 1,  1)), 0.0, 0.0)).rgb;
            float3 sw = tex2Dlod(EFX_FrameworkOriginalSampler, float4(EFX_ClampUV(uv + px * float2(-1,  1)), 0.0, 0.0)).rgb;
            span = max(span, max(max(abs(ne.r - currentColor.r), abs(ne.g - currentColor.g)), abs(ne.b - currentColor.b)));
            span = max(span, max(max(abs(nw.r - currentColor.r), abs(nw.g - currentColor.g)), abs(nw.b - currentColor.b)));
            span = max(span, max(max(abs(se.r - currentColor.r), abs(se.g - currentColor.g)), abs(se.b - currentColor.b)));
            span = max(span, max(max(abs(sw.r - currentColor.r), abs(sw.g - currentColor.g)), abs(sw.b - currentColor.b)));
        }
        if (quality >= 3)
        {
            float3 n2 = tex2Dlod(EFX_FrameworkOriginalSampler, float4(EFX_ClampUV(uv - float2(0.0, 2.0 * px.y)), 0.0, 0.0)).rgb;
            float3 s2 = tex2Dlod(EFX_FrameworkOriginalSampler, float4(EFX_ClampUV(uv + float2(0.0, 2.0 * px.y)), 0.0, 0.0)).rgb;
            float3 e2 = tex2Dlod(EFX_FrameworkOriginalSampler, float4(EFX_ClampUV(uv + float2(2.0 * px.x, 0.0)), 0.0, 0.0)).rgb;
            float3 w2 = tex2Dlod(EFX_FrameworkOriginalSampler, float4(EFX_ClampUV(uv - float2(2.0 * px.x, 0.0)), 0.0, 0.0)).rgb;
            span = max(span, max(max(abs(n2.r - currentColor.r), abs(n2.g - currentColor.g)), abs(n2.b - currentColor.b)));
            span = max(span, max(max(abs(s2.r - currentColor.r), abs(s2.g - currentColor.g)), abs(s2.b - currentColor.b)));
            span = max(span, max(max(abs(e2.r - currentColor.r), abs(e2.g - currentColor.g)), abs(e2.b - currentColor.b)));
            span = max(span, max(max(abs(w2.r - currentColor.r), abs(w2.g - currentColor.g)), abs(w2.b - currentColor.b)));
        }
        float confidence = saturate(1.0 - cost / max(EFX_MOTION_COST_TOLERANCE, 0.001));
        confidence *= 1.0 - saturate(span * 6.0);
        return float4(0.0, 0.0, confidence, 1.0);
    }

    // Nine-Point Local Match: the retained estimator generalized
    // (center + axial candidates at every tier, the diagonal ring joins at
    // Balanced, subpixel refinement at Quality/Ultra behind Subpixel
    // refinement; Adaptive search may skip the remaining stages once a
    // near-exact match is found - inside the tier budget, never beyond it).
    float2 radius = ReShade::PixelSize * clamp(EFX_Motion_SearchRadius, 1.0, 16.0);
    float2 bestOffset = 0.0.xx;
    float bestCost = EFX_Motion_MatchCost(uv, currentColor, currentDepth, depthValid, expectedEpoch, 0.0.xx);
    float secondCost = 1000.0;
    if (bestCost > EFX_MOTION_NEAR_EXACT_COST || !EFX_Motion_AdaptiveSearch)
    {
        EFX_Motion_Candidate(uv, float2( radius.x, 0.0), currentColor, currentDepth, depthValid, expectedEpoch, bestOffset, bestCost, secondCost);
        EFX_Motion_Candidate(uv, float2(-radius.x, 0.0), currentColor, currentDepth, depthValid, expectedEpoch, bestOffset, bestCost, secondCost);
        EFX_Motion_Candidate(uv, float2(0.0,  radius.y), currentColor, currentDepth, depthValid, expectedEpoch, bestOffset, bestCost, secondCost);
        EFX_Motion_Candidate(uv, float2(0.0, -radius.y), currentColor, currentDepth, depthValid, expectedEpoch, bestOffset, bestCost, secondCost);
    }
    if (quality >= 1 && (bestCost > EFX_MOTION_NEAR_EXACT_COST || !EFX_Motion_AdaptiveSearch))
    {
        EFX_Motion_Candidate(uv, float2( radius.x,  radius.y), currentColor, currentDepth, depthValid, expectedEpoch, bestOffset, bestCost, secondCost);
        EFX_Motion_Candidate(uv, float2(-radius.x,  radius.y), currentColor, currentDepth, depthValid, expectedEpoch, bestOffset, bestCost, secondCost);
        EFX_Motion_Candidate(uv, float2( radius.x, -radius.y), currentColor, currentDepth, depthValid, expectedEpoch, bestOffset, bestCost, secondCost);
        EFX_Motion_Candidate(uv, float2(-radius.x, -radius.y), currentColor, currentDepth, depthValid, expectedEpoch, bestOffset, bestCost, secondCost);
    }
    if (quality >= 2 && EFX_Motion_Subpixel
        && (bestCost > EFX_MOTION_NEAR_EXACT_COST || !EFX_Motion_AdaptiveSearch))
    {
        float2 halfStep = ReShade::PixelSize * 0.5;
        float2 candidate = bestOffset + float2( halfStep.x, 0.0);
        EFX_Motion_Candidate(uv, candidate, currentColor, currentDepth, depthValid, expectedEpoch, bestOffset, bestCost, secondCost);
        candidate = bestOffset + float2(-halfStep.x, 0.0);
        EFX_Motion_Candidate(uv, candidate, currentColor, currentDepth, depthValid, expectedEpoch, bestOffset, bestCost, secondCost);
        candidate = bestOffset + float2(0.0,  halfStep.y);
        EFX_Motion_Candidate(uv, candidate, currentColor, currentDepth, depthValid, expectedEpoch, bestOffset, bestCost, secondCost);
        candidate = bestOffset + float2(0.0, -halfStep.y);
        EFX_Motion_Candidate(uv, candidate, currentColor, currentDepth, depthValid, expectedEpoch, bestOffset, bestCost, secondCost);
    }
    if (quality >= 3 && EFX_Motion_Subpixel
        && (bestCost > EFX_MOTION_NEAR_EXACT_COST || !EFX_Motion_AdaptiveSearch))
    {
        float2 quarterStep = ReShade::PixelSize * 0.25;
        float2 candidate = bestOffset + float2( quarterStep.x, 0.0);
        EFX_Motion_Candidate(uv, candidate, currentColor, currentDepth, depthValid, expectedEpoch, bestOffset, bestCost, secondCost);
        candidate = bestOffset + float2(-quarterStep.x, 0.0);
        EFX_Motion_Candidate(uv, candidate, currentColor, currentDepth, depthValid, expectedEpoch, bestOffset, bestCost, secondCost);
        candidate = bestOffset + float2(0.0,  quarterStep.y);
        EFX_Motion_Candidate(uv, candidate, currentColor, currentDepth, depthValid, expectedEpoch, bestOffset, bestCost, secondCost);
        candidate = bestOffset + float2(0.0, -quarterStep.y);
        EFX_Motion_Candidate(uv, candidate, currentColor, currentDepth, depthValid, expectedEpoch, bestOffset, bestCost, secondCost);
    }
    return EFX_Motion_Finish(bestOffset, bestCost, secondCost);
}

// Quarter-resolution luma pair for the reduced-resolution implementations:
// R = current pristine-frame luma, G = previous-frame luma. 4-tap box at the
// quarter-grid centers. Uniform-coherent early-out for the full-resolution
// implementations.
float2 EFX_Framework_MotionLumaQPixel(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    if (!EFX_Motion_Enable || EFX_Motion_Implementation < 2)
        return 0.0.xx;
    float2 px = ReShade::PixelSize;
    float3 curr = tex2Dlod(EFX_FrameworkOriginalSampler, float4(EFX_ClampUV(uv - px * 0.5), 0.0, 0.0)).rgb
                + tex2Dlod(EFX_FrameworkOriginalSampler, float4(EFX_ClampUV(uv + px * float2(0.5, -0.5)), 0.0, 0.0)).rgb
                + tex2Dlod(EFX_FrameworkOriginalSampler, float4(EFX_ClampUV(uv + px * float2(-0.5, 0.5)), 0.0, 0.0)).rgb
                + tex2Dlod(EFX_FrameworkOriginalSampler, float4(EFX_ClampUV(uv + px * 0.5), 0.0, 0.0)).rgb;
    float3 prev = tex2Dlod(EFX_Motion_PrevColorLinear, float4(EFX_ClampUV(uv - px * 0.5), 0.0, 0.0)).rgb
                + tex2Dlod(EFX_Motion_PrevColorLinear, float4(EFX_ClampUV(uv + px * float2(0.5, -0.5)), 0.0, 0.0)).rgb
                + tex2Dlod(EFX_Motion_PrevColorLinear, float4(EFX_ClampUV(uv + px * float2(-0.5, 0.5)), 0.0, 0.0)).rgb
                + tex2Dlod(EFX_Motion_PrevColorLinear, float4(EFX_ClampUV(uv + px * 0.5), 0.0, 0.0)).rgb;
    return float2(EFX_Luma(curr * 0.25), EFX_Luma(prev * 0.25));
}

// Sixteenth-resolution luma pair (the Coarse-to-Fine Pyramid's seed level).
float2 EFX_Framework_MotionLumaSPixel(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    if (!EFX_Motion_Enable || EFX_Motion_Implementation != 2)
        return 0.0.xx;
    float2 pxQ = ReShade::PixelSize * 4.0;
    // One fetch per tap serves both accumulations (R = current, G = previous).
    float4 a = tex2Dlod(EFX_Motion_LumaQPoint, float4(EFX_ClampUV(uv - pxQ * 0.5), 0.0, 0.0));
    float4 b = tex2Dlod(EFX_Motion_LumaQPoint, float4(EFX_ClampUV(uv + pxQ * float2(0.5, -0.5)), 0.0, 0.0));
    float4 c = tex2Dlod(EFX_Motion_LumaQPoint, float4(EFX_ClampUV(uv + pxQ * float2(-0.5, 0.5)), 0.0, 0.0));
    float4 d = tex2Dlod(EFX_Motion_LumaQPoint, float4(EFX_ClampUV(uv + pxQ * 0.5), 0.0, 0.0));
    // Componentwise average: R = current luma, G = previous luma. The pair

    // two-helper form (float2(sumR, 0) + float2(sumG, 0)) * 0.25 added both
    // sums into R and left G at exactly 0, so the seed search compared the
    // current luma against a constant zero - the previous frame never
    // participated in the Coarse-to-Fine Pyramid's seed match (the seed
    // degenerated to the darkest current-luma position in the window).
    return 0.25 * float2(a.r + b.r + c.r + d.r, a.g + b.g + c.g + d.g);
}

// Coarse flow seed of the Coarse-to-Fine Pyramid: bounded full-grid search at
// the sixteenth level (single-texel luma cost - a seed, refined at the fine
// level). RG carry the flow in UV units, B the seed cost.
float4 EFX_Framework_MotionSeedSPixel(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    if (!EFX_Motion_Enable || EFX_Motion_Implementation != 2 || !EFX_Motion_HistoryFresh())
        return 0.0.xxxx;
    int quality = EFX_Motion_ResolvedQuality();
    int radius = (quality == 0) ? 2 : ((quality == 1) ? 3 : ((quality == 2) ? 4 : 5));
    float2 texelS = ReShade::PixelSize * 16.0;
    float currentLuma = tex2Dlod(EFX_Motion_LumaSPoint, float4(EFX_ClampUV(uv), 0.0, 0.0)).r;
    bool depthValid = EFX_Motion_DepthValid();
    float currentDepth = 0.0;
    float expectedEpoch = 0.0;
    if (depthValid)
    {
        currentDepth = EFX_SampleDepth(uv);
        expectedEpoch = EFX_FrameEpoch(EFX_PreviousFrameIndex(EFX_Motion_FrameCount));
    }
    float2 halfTexel = texelS * 0.5;
    float bestCost = 1000.0;
    float2 bestOffset = 0.0.xx;
    // Direct dynamic loop bounds over the tier radius. The candidate set and
    // its evaluation order (dy ascending, then dx ascending) are identical to

    // best-cost tie-breaking produces bit-identical results. The [loop] form
    // needs no unroller and the body contains no continue/break (the fxc loop
    // policy the fixed-bound guard form worked around does not apply), and
    // the guards' 121 per-pixel evaluations collapse to the tier's own
    // (2*radius+1)^2 candidates (49 at the default Balanced, 121 only at
    // Ultra).
    [loop]
    for (int dy = -radius; dy <= radius; ++dy)
    {
        [loop]
        for (int dx = -radius; dx <= radius; ++dx)
        {
            float2 offset = float2(float(dx), float(dy)) * texelS;
            float2 prevUV = uv + offset;
            if (prevUV.x >= halfTexel.x && prevUV.y >= halfTexel.y &&
                prevUV.x <= 1.0 - halfTexel.x && prevUV.y <= 1.0 - halfTexel.y)
            {
                float cost = abs(currentLuma - tex2Dlod(EFX_Motion_LumaSPoint, float4(prevUV, 0.0, 0.0)).g);
                cost += EFX_Motion_DepthCost(prevUV, currentDepth, depthValid, expectedEpoch);
                if (cost < bestCost)
                {
                    bestCost = cost;
                    bestOffset = offset;
                }
            }
        }
    }
    // A seed that exhausted the grid without an in-bounds candidate stays at
    // zero flow with the in-register bestCost = 1000 (the unmatched
    // sentinel); the stored value is min(bestCost, 1.0) = 1.0 below (the
    // 1.0 publish-bound clamp), the fine level re-evaluates and the publish
    // threshold rejects untrustworthy results.
    return float4(bestOffset, min(bestCost, 1.0), 1.0);
}

// Shared fine-level luma cost of the reduced-resolution implementations:
// sparse 5-tap (center + 4 axial neighbors at +/- 1 fine texel) absolute
// luma difference between the current window and the shifted previous window.
// Out-of-bounds candidate policy (documented divergence from the
// full-resolution implementations, which REJECT out-of-bounds candidates
// with the maximum cost): at the reduced resolution the candidates clamp
// across the frame border (edge replication), because the quarter-res luma
// pyramid has no border margin to test against and the publish stage's
// displacement bound still rejects over-far flow either way.
// Pixel-invariant current-luma window for the fine cost. Fetch it once
// per pixel and reuse it across candidate offsets; only the previous-frame
// window varies between candidates.
struct EFX_Motion_FineLuma
{
    float c;  // center
    float e;  // east  (+texelQ.x)
    float w;  // west  (-texelQ.x)
    float n;  // north (-texelQ.y; ReShade +y is down, so -y is up/north)
    float s;  // south (+texelQ.y; +y is down/south)
    float currentDepth;  // current center depth shared by every candidate
    float expectedEpoch; // history epoch every previous-depth sample must match
    bool depthValid;     // false bypasses all depth samples for this pixel
};

EFX_Motion_FineLuma EFX_Motion_FetchFineLuma(float2 uv)
{
    float2 texelQ = ReShade::PixelSize * 4.0;
    EFX_Motion_FineLuma l;
    l.c = tex2Dlod(EFX_Motion_LumaQPoint, float4(EFX_ClampUV(uv), 0.0, 0.0)).r;
    l.e = tex2Dlod(EFX_Motion_LumaQPoint, float4(EFX_ClampUV(uv + float2( texelQ.x, 0.0)), 0.0, 0.0)).r;
    l.w = tex2Dlod(EFX_Motion_LumaQPoint, float4(EFX_ClampUV(uv + float2(-texelQ.x, 0.0)), 0.0, 0.0)).r;
    l.n = tex2Dlod(EFX_Motion_LumaQPoint, float4(EFX_ClampUV(uv + float2(0.0, -texelQ.y)), 0.0, 0.0)).r;
    l.s = tex2Dlod(EFX_Motion_LumaQPoint, float4(EFX_ClampUV(uv + float2(0.0,  texelQ.y)), 0.0, 0.0)).r;
    l.depthValid = EFX_Motion_DepthValid();
    l.currentDepth = 0.0;
    l.expectedEpoch = 0.0;
    if (l.depthValid)
    {
        l.currentDepth = EFX_SampleDepth(uv);
        l.expectedEpoch = EFX_FrameEpoch(EFX_PreviousFrameIndex(EFX_Motion_FrameCount));
    }
    return l;
}

// The fine cost reuses the pre-fetched current-luma window (luma) and
// fetches only the 5 previous-luma values (which vary per offsetUV).
float EFX_Motion_FineCost(float2 uv, float2 offsetUV, EFX_Motion_FineLuma luma)
{
    float2 texelQ = ReShade::PixelSize * 4.0;
    float cost = abs(luma.c - tex2Dlod(EFX_Motion_LumaQPoint, float4(EFX_ClampUV(uv + offsetUV), 0.0, 0.0)).g);
    cost += abs(luma.e - tex2Dlod(EFX_Motion_LumaQPoint, float4(EFX_ClampUV(uv + offsetUV + float2( texelQ.x, 0.0)), 0.0, 0.0)).g);
    cost += abs(luma.w - tex2Dlod(EFX_Motion_LumaQPoint, float4(EFX_ClampUV(uv + offsetUV + float2(-texelQ.x, 0.0)), 0.0, 0.0)).g);
    cost += abs(luma.n - tex2Dlod(EFX_Motion_LumaQPoint, float4(EFX_ClampUV(uv + offsetUV + float2(0.0, -texelQ.y)), 0.0, 0.0)).g);
    cost += abs(luma.s - tex2Dlod(EFX_Motion_LumaQPoint, float4(EFX_ClampUV(uv + offsetUV + float2(0.0,  texelQ.y)), 0.0, 0.0)).g);
    cost = cost / 5.0;
    // One depth sample at the candidate center complements the five-tap
    // luma window. This is the shared relative-depth approximation at quarter
    // resolution; the full-resolution variants use the same penalty in their
    // color-delta match cost.
    cost += EFX_Motion_DepthCost(EFX_ClampUV(uv + offsetUV), luma.currentDepth,
                                 luma.depthValid, luma.expectedEpoch);
    return cost;
}

// Fine-level bookkeeping for the reduced-resolution implementations.
void EFX_Motion_FineCandidate(float2 uv, float2 offsetUV, EFX_Motion_FineLuma luma, inout float2 bestOffset, inout float bestCost, inout float secondCost)
{
    float cost = EFX_Motion_FineCost(uv, offsetUV, luma);
    if (cost < bestCost)
    {
        secondCost = bestCost;
        bestCost = cost;
        bestOffset = offsetUV;
    }
    else if (cost < secondCost)
    {
        secondCost = cost;
    }
}

// Quarter-resolution estimate pass: implementations 2 (Coarse-to-Fine
// Pyramid) and 3 (Quantized Quarter-Res). Both publish through the identical
// full-resolution contract via the publish pass' bilinear upsample.
float4 EFX_Framework_MotionEstimateQPixel(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    if (!EFX_Motion_Enable || EFX_Motion_Implementation < 2 || !EFX_Motion_HistoryFresh())
        return 0.0.xxxx;

    int quality = EFX_Motion_ResolvedQuality();
    float2 texelQ = ReShade::PixelSize * 4.0;
    float2 bestOffset = 0.0.xx;
    float bestCost = 1000.0;
    float secondCost = 1000.0;
    // Reuse the current-luma window across all fine-level candidates; each
    // candidate fetches only the previous-frame values at its offset.
    EFX_Motion_FineLuma fineLuma = EFX_Motion_FetchFineLuma(uv);

    if (EFX_Motion_Implementation == 2)
    {
        // Coarse-to-Fine Pyramid, fine level. Seed from the sixteenth-level
        // search (bilinear; the tournament adds the five nearest coarse-texel (center + 4 axial)
        // flows at Balanced and above), then refine on the quarter grid.
        float2 seed = tex2Dlod(EFX_Motion_SeedSLinear, float4(EFX_ClampUV(uv), 0.0, 0.0)).rg;
        bestCost = EFX_Motion_FineCost(uv, seed, fineLuma);
        bestOffset = seed;
        // Adaptive search: a near-exact seed match skips the tournament and
        // the refinement stages (inside the tier budget, never beyond it) -
        // the same shared-bound early-out the Nine-Point candidates apply.
        const bool pyramidNearExact = EFX_Motion_AdaptiveSearch && bestCost <= EFX_MOTION_NEAR_EXACT_COST;
        if (quality >= 1 && !pyramidNearExact)
        {
            float2 texelS = ReShade::PixelSize * 16.0;
            float2 seedCenter = (floor(EFX_ClampUV(uv) / texelS) + 0.5) * texelS;
            EFX_Motion_FineCandidate(uv, tex2Dlod(EFX_Motion_SeedSLinear, float4(EFX_ClampUV(seedCenter), 0.0, 0.0)).rg, fineLuma, bestOffset, bestCost, secondCost);
            EFX_Motion_FineCandidate(uv, tex2Dlod(EFX_Motion_SeedSLinear, float4(EFX_ClampUV(seedCenter + float2( texelS.x, 0.0)), 0.0, 0.0)).rg, fineLuma, bestOffset, bestCost, secondCost);
            EFX_Motion_FineCandidate(uv, tex2Dlod(EFX_Motion_SeedSLinear, float4(EFX_ClampUV(seedCenter + float2(-texelS.x, 0.0)), 0.0, 0.0)).rg, fineLuma, bestOffset, bestCost, secondCost);
            EFX_Motion_FineCandidate(uv, tex2Dlod(EFX_Motion_SeedSLinear, float4(EFX_ClampUV(seedCenter + float2(0.0,  texelS.y)), 0.0, 0.0)).rg, fineLuma, bestOffset, bestCost, secondCost);
            EFX_Motion_FineCandidate(uv, tex2Dlod(EFX_Motion_SeedSLinear, float4(EFX_ClampUV(seedCenter + float2(0.0, -texelS.y)), 0.0, 0.0)).rg, fineLuma, bestOffset, bestCost, secondCost);
        }
        if (quality >= 1 && !pyramidNearExact)
        {
            EFX_Motion_FineCandidate(uv, bestOffset + float2( texelQ.x, 0.0), fineLuma, bestOffset, bestCost, secondCost);
            EFX_Motion_FineCandidate(uv, bestOffset + float2(-texelQ.x, 0.0), fineLuma, bestOffset, bestCost, secondCost);
            EFX_Motion_FineCandidate(uv, bestOffset + float2(0.0,  texelQ.y), fineLuma, bestOffset, bestCost, secondCost);
            EFX_Motion_FineCandidate(uv, bestOffset + float2(0.0, -texelQ.y), fineLuma, bestOffset, bestCost, secondCost);
        }
        if (quality >= 2 && !pyramidNearExact)
        {
            float2 diag = bestOffset + texelQ * float2( 1,  1);
            EFX_Motion_FineCandidate(uv, diag, fineLuma, bestOffset, bestCost, secondCost);
            diag = bestOffset + texelQ * float2(-1,  1);
            EFX_Motion_FineCandidate(uv, diag, fineLuma, bestOffset, bestCost, secondCost);
            diag = bestOffset + texelQ * float2( 1, -1);
            EFX_Motion_FineCandidate(uv, diag, fineLuma, bestOffset, bestCost, secondCost);
            diag = bestOffset + texelQ * float2(-1, -1);
            EFX_Motion_FineCandidate(uv, diag, fineLuma, bestOffset, bestCost, secondCost);
        }
        if (quality >= 3 && !pyramidNearExact)
        {
            float2 halfUp = bestOffset + texelQ * 0.5;
            EFX_Motion_FineCandidate(uv, halfUp, fineLuma, bestOffset, bestCost, secondCost);
            halfUp = bestOffset - texelQ * 0.5;
            EFX_Motion_FineCandidate(uv, halfUp, fineLuma, bestOffset, bestCost, secondCost);
        }
        return EFX_Motion_Finish(bestOffset, bestCost, secondCost);
    }

    // Quantized Quarter-Res: 9 candidates (zero + 8-neighborhood) on the
    // quarter grid, the flow snapped to the half-coarse-texel lattice (2 px
    // at full resolution) - the deliberate stepped-precision contract.
    int tierRadius = (quality == 0) ? 1 : ((quality == 1) ? 2 : ((quality == 2) ? 3 : 4));
    float coarseRadius = min((float)tierRadius, clamp(floor(EFX_Motion_SearchRadius * 0.25 + 0.5), 1.0, 4.0));
    float2 stepUV = texelQ * coarseRadius;
    bestCost = EFX_Motion_FineCost(uv, 0.0.xx, fineLuma);
    // Adaptive search: a near-exact zero-offset match skips the eight
    // neighbor candidates (inside the tier budget, never beyond it) - the
    // same shared-bound early-out every search-based implementation applies.
    if (!EFX_Motion_AdaptiveSearch || bestCost > EFX_MOTION_NEAR_EXACT_COST)
    {
        EFX_Motion_FineCandidate(uv, float2( stepUV.x, 0.0), fineLuma, bestOffset, bestCost, secondCost);
        EFX_Motion_FineCandidate(uv, float2(-stepUV.x, 0.0), fineLuma, bestOffset, bestCost, secondCost);
        EFX_Motion_FineCandidate(uv, float2(0.0,  stepUV.y), fineLuma, bestOffset, bestCost, secondCost);
        EFX_Motion_FineCandidate(uv, float2(0.0, -stepUV.y), fineLuma, bestOffset, bestCost, secondCost);
        EFX_Motion_FineCandidate(uv, stepUV, fineLuma, bestOffset, bestCost, secondCost);
        EFX_Motion_FineCandidate(uv, float2(-stepUV.x,  stepUV.y), fineLuma, bestOffset, bestCost, secondCost);
        EFX_Motion_FineCandidate(uv, float2( stepUV.x, -stepUV.y), fineLuma, bestOffset, bestCost, secondCost);
        EFX_Motion_FineCandidate(uv, -stepUV, fineLuma, bestOffset, bestCost, secondCost);
    }
    // Snap to the half-coarse-texel lattice AFTER selection (the quantized
    // contract; the lattice position is what the consumer receives).
    float2 lattice = texelQ * 0.5;
    bestOffset = round(bestOffset / lattice) * lattice;
    return EFX_Motion_Finish(bestOffset, bestCost, secondCost);
}

// Publication boundary: the ONLY writer of the shared motion-vector texture.
// Applies the contract once for every implementation: confidence threshold,
// maximum accepted displacement, non-finite guards, the invalid-vector
// handling policy and the explicit invalid state. The reduced-resolution
// fields arrive bilinearly upsampled; the full-resolution fields point-sampled.
float4 EFX_Framework_MotionPublishPixel(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    // Provider disabled: every estimator pass early-outs to 0.0.xxxx (alpha
    // 0), so the verdict below is the explicit-invalid publish in either
    // invalid-handling mode - the full-resolution estimate fetch is dead work
    // while the provider is off (one RGBA16F read per pixel per frame).
    if (!EFX_Motion_Enable)
        return 0.0.xxxx;
    float4 estimate = (EFX_Motion_Implementation >= 2)
        ? tex2Dlod(EFX_Motion_EstimateQLinear, float4(EFX_ClampUV(uv), 0.0, 0.0))
        : tex2Dlod(EFX_Motion_EstimateFPoint, float4(EFX_ClampUV(uv), 0.0, 0.0));
    float2 motion = estimate.rg;
    float confidence = saturate(estimate.b);
    bool finite = motion.x == motion.x && motion.y == motion.y && estimate.b == estimate.b;
    // Validity carries the explicit not-run bit (estimate.a) INDEPENDENTLY of
    // the user's Confidence Threshold: every estimator early-out writes
    // 0.0.xxxx (alpha 0), and every real estimate path returns through
    // EFX_Motion_Finish (alpha 1.0). A Confidence Threshold of 0 is a
    // documented user setting ('disables the rejection'), and without this
    // bit the not-fresh-history early-out (first frame after load/reload, or
    // any frame where the estimator uniform-coherently skipped) would publish
    // valid zero vectors for one frame, contradicting the Motion.fxh

    // 'failing the threshold', which is false at threshold 0).
    bool valid = EFX_Motion_Enable
        && estimate.a > 0.5
        && finite
        && confidence >= EFX_Motion_ConfidenceThreshold
        && length(motion / max(ReShade::PixelSize, float2(EFX_EPSILON, EFX_EPSILON))) <= EFX_Motion_MaxDisplacement;
    if (!valid)
    {
        // Preserve raw estimate keeps the untrusted diagnostic value visible
        // (finite inputs only); the conservative default erases the field.
        if (EFX_Motion_InvalidMode == 1 && finite)
            return float4(motion, confidence, 0.0);
        return 0.0.xxxx;
    }
    return float4(motion, confidence, 1.0);
}

// Publication metadata (1x1): frame/epoch tags of the publishing frame, the
// status bits (bit0 provider enabled, bit1 depth-assisted path active) and
// the interface version. Written every frame the framework runs - including
// disabled frames - so the publication record never goes stale while the
// technique executes.
float4 EFX_Framework_MotionMetaPixel(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    float status = EFX_Motion_Enable ? 1.0 : 0.0;
    // All four estimators now evaluate the shared relative-depth penalty:
    // full-resolution color matching uses it per candidate, while reduced-
    // resolution matching combines a center-depth comparison with each
    // candidate's luma cost. Publish the status bit for every implementation
    // whenever the setting and Framework depth-presence verdict enable it.
    if (EFX_Motion_Enable && EFX_Motion_DepthValid())
        status += 2.0;
    return float4(EFX_FrameTag(EFX_Motion_FrameCount), EFX_FrameEpoch(EFX_Motion_FrameCount), status, EFX_MOTION_INTERFACE_VERSION);
}

// History stores: the provider's previous-frame color and depth. These run
// every frame after the estimator (independent of the Enable toggle) so the
// history stays continuously warm: re-enabling converges immediately, and
// the meta/tag contract above still rejects any mismatched history state.
float4 EFX_Framework_MotionStoreColorPixel(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    return tex2Dlod(EFX_FrameworkOriginalSampler, float4(EFX_ClampUV(uv), 0.0, 0.0));
}

float2 EFX_Framework_MotionStoreDepthPixel(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    // Gate on the framework's degenerate-content verdict (texel 1.y: the 24-
    // probe variation scan above). A bound-but-constant depth buffer
    // (cinematics, menus, loading screens) must NOT poison the depth history
    // with the constant value: at the next frame, when real depth returns,
    // MatchCost would activate the depth term against the constant
    // (previousDepth.r > 0 passes), produce a large depthDelta, contribute
    // 0.35 to the cost and zero out confidence for one frame. The sentinel
    // (depth = 0) keeps the depth term dormant through the transition. The
    // variation scan samples the always-bound DepthBufferTex directly, so it

    // source string was silently dropped in ReShade 5.0 and is no longer a
    // reliable gate - the framework's own scan subsumes both the availability
    // check and the degenerate-content check: a cleared or dummy depth plane
    // has zero variation and reads as unusable).
    float depth = 0.0;
    if (EFX_Kernel_Texel(1).y > 0.5)
        depth = EFX_SampleDepth(uv);
    return float2(depth, EFX_FrameEpoch(EFX_Motion_FrameCount));
}

technique EchelonFX_Framework <
    ui_label = "EchelonFX | Framework";
    ui_tooltip =
        "********************************************************\n"
        "*                                                      *\n"
        "*                EchelonFX | Framework                 *\n"
        "*                                                      *\n"
        "********************************************************\n"
        "\n"
        "The structural foundation of the EchelonFX group.\n"
        "Hosts the shared globals every effect inherits through\n"
        "its own per-system Override toggles.\n"
        "\n"
        "Quality: the group-wide quality level\n"
        "Blending: the shared blend mode\n"
        "Film Grain: global film-grain synthesis\n"
        "Depth Buffer: shared depth range and baseline\n"
        "Ray Tracing: shared ray-tracing controls\n"
        "Adaptive Sampling: global sample-budget policies\n"
        "Motion Vectors: the motion-vector provider\n"
        "  Same-Pixel Validation: zero-search same-pixel check\n"
        "  Nine-Point Local Match: small-window block matching\n"
        "  Coarse-to-Fine Pyramid: 1/16 seed, 1/4 refine\n"
        "  Quantized Quarter-Res: 1/4-res, 2px lattice\n"
        "Chromatic Aberration: shared CA style\n"
        "Debanding & Dithering: global deband and dither stage\n"
        "Debug: Split Screen A/B and diagnostic views\n"
        "\n"
        "Keep this technique enabled and ordered first -\n"
        "above every other EchelonFX effect.\n"
        "(Enable it once in the preset after installing or\n"
        "updating: ReShade stores the enabled state per preset,\n"
        "and the technique deliberately carries no 'enabled'\n"
        "annotation - an 'enabled = true' annotation makes\n"
        "ReShade force-enable the technique on every preset\n"
        "load, which would make it impossible to turn off.)\n"
        "Publishes the control texture, the pristine-frame\n"
        "capture, the motion field and the enabled global\n"
        "passes each frame.\n"
        "\n"
        "********************************************************\n"
        "";
    ui_category_order = "Quality\0Blending\0Film Grain\0Depth Buffer\0Ray Tracing\0Adaptive Sampling\0Motion Vectors\0Chromatic Aberration\0Debanding & Dithering\0Debug\0";
>
{
    pass FrameworkControls
    {
        VertexShader = PostProcessVS;
        PixelShader = EFX_Framework_Pixel;
        RenderTarget = EchelonFX_FrameworkControls;
    }
    pass FrameworkOriginalCapture
    {
        VertexShader = PostProcessVS;
        PixelShader = EFX_Framework_OriginalPixel;
        RenderTarget = EchelonFX_FrameworkOriginal;
    }
    // Full-screen chromatic-aberration pass. Writes directly to the back
    // buffer (no RenderTarget) so the CA'd frame is what every downstream
    // effect and the motion estimator see as the current frame. Ordered
    // after FrameworkOriginalCapture so the pristine pre-CA frame is
    // preserved for the Split Screen A/B diagnostic and the estimator's
    // current-frame source, and before the motion estimation passes so the
    // estimator's color delta stays a pure motion signal.
    pass ChromaticAberration
    {
        VertexShader = PostProcessVS;
        PixelShader = EFX_Framework_CAPS;
    }
    // Motion-vector provider. Order inside the technique: capture first (the
    // estimator's current-frame source), then the estimator's scratch chain,
    // then the publication boundary (vectors + 1x1 meta record), then the
    // history stores for the next frame. Every pass after the capture
    // uniform-coherently early-outs when its implementation is not selected
    // or the provider is disabled; the publish and meta passes always run so
    // a disabled provider publishes the explicit invalid state and the meta
    // record stays current.
    pass MotionLumaQ
    {
        VertexShader = PostProcessVS;
        PixelShader = EFX_Framework_MotionLumaQPixel;
        RenderTarget = EchelonFX_Motion_LumaQ;
    }
    pass MotionLumaS
    {
        VertexShader = PostProcessVS;
        PixelShader = EFX_Framework_MotionLumaSPixel;
        RenderTarget = EchelonFX_Motion_LumaS;
    }
    pass MotionSeedS
    {
        VertexShader = PostProcessVS;
        PixelShader = EFX_Framework_MotionSeedSPixel;
        RenderTarget = EchelonFX_Motion_SeedS;
    }
    pass MotionEstimateF
    {
        VertexShader = PostProcessVS;
        PixelShader = EFX_Framework_MotionEstimateFPixel;
        RenderTarget = EchelonFX_Motion_EstimateF;
    }
    pass MotionEstimateQ
    {
        VertexShader = PostProcessVS;
        PixelShader = EFX_Framework_MotionEstimateQPixel;
        RenderTarget = EchelonFX_Motion_EstimateQ;
    }
    pass MotionPublish
    {
        VertexShader = PostProcessVS;
        PixelShader = EFX_Framework_MotionPublishPixel;
        RenderTarget = EchelonFX_MotionVectors;
    }
    pass MotionMeta
    {
        VertexShader = PostProcessVS;
        PixelShader = EFX_Framework_MotionMetaPixel;
        RenderTarget = EchelonFX_MotionMeta;
    }
    pass MotionStoreColor
    {
        VertexShader = PostProcessVS;
        PixelShader = EFX_Framework_MotionStoreColorPixel;
        RenderTarget = EchelonFX_Motion_PrevColor;
    }
    pass MotionStoreDepth
    {
        VertexShader = PostProcessVS;
        PixelShader = EFX_Framework_MotionStoreDepthPixel;
        RenderTarget = EchelonFX_Motion_PrevDepth;
    }
    // Full-screen film-grain pass, deliberately ordered before the debanding
    // & dithering pass: the motion estimator and its frame-history stores
    // above consume the pristine pre-grain frame (their color deltas stay a
    // pure motion signal), and the grainy frame is what the debanding
    // neighborhood below evaluates. Writes directly to the back buffer (no
    // RenderTarget). Bypasses bit-identically when the Film Grain group is
    // disabled, its Implementation is None, or its Amount is 0.
    pass FilmGrain
    {
        VertexShader = PostProcessVS;
        PixelShader = EFX_Framework_GrainPS;
    }
    // Full-screen debanding & dithering pass, deliberately the LAST pass of
    // the technique: debanding first (reconstruct quantized gradients of the
    // final framework frame), dithering last (mask residual quantization at
    // the resolved output bit depth right before the quantizing back-buffer
    // write), and the debanded/dithered frame is what every downstream
    // EchelonFX effect consumes as its input. Writes directly to the back
    // buffer (no RenderTarget). Bypasses bit-identically when both shared
    // systems are Off. Every effect's own kernel stage applies the shared
    // settings ONLY while its Override Debanding & Dithering toggle is
    // enabled (region-restricted to the effect's active areas); with the
    // override off the effect's composite passes through untouched, because
    // this pass already covered the entire frame exactly once.
    pass DebandDither
    {
        VertexShader = PostProcessVS;
        PixelShader = EFX_Framework_DebandDitherPS;
    }
}
