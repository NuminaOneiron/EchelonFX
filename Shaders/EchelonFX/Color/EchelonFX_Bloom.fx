/*=============================================================================

 _____     _          _             _______  __
| ____|___| |__   ___| | ___  _ __ |  ___\ \/ /
|  _| / __| '_ \ / _ \ |/ _ \| '_ \| |_   \  /
| |__| (__| | | |  __/ | (_) | | | |  _|  /  \
|_____\___|_| |_|\___|_|\___/|_| |_|_|   /_/\_\

This file is open-source and provided to the community "as is" without any express or implied warranties. It may be used and copied freely and without restriction.

===============================================================================

EchelonFX | Bloom

Bloom with four implementations: Multi-Scale, Dual-Filter, Orton
Glow and HDR Highlight Bloom. Thresholds the bright pass with a
soft knee, scales the wide bloom separately and composites through
the shared blending contract inside the effect's affected region.

=============================================================================*/


#include "../Core/EchelonFX_Kernel.fxh"
#include "../Core/EchelonFX_LinearHDR.fxh"
#include "../Core/EchelonFX_Compositing.fxh"
#include "../Core/EchelonFX_QualityScaling.fxh"
#include "../Core/EchelonFX_FilmGrain.fxh"
#include "../Core/EchelonFX_GatherKernels.fxh"
#include "../Core/EchelonFX_BrightPass.fxh"


texture EFX_Bloom_ExtractTex < pooled = true; > { Width = (BUFFER_WIDTH + 1) / 2; Height = (BUFFER_HEIGHT + 1) / 2; Format = RGBA16F; };
texture EFX_Bloom_HorizontalTex < pooled = true; > { Width = (BUFFER_WIDTH + 1) / 2; Height = (BUFFER_HEIGHT + 1) / 2; Format = RGBA16F; };
texture EFX_Bloom_BlurTex < pooled = true; > { Width = (BUFFER_WIDTH + 1) / 2; Height = (BUFFER_HEIGHT + 1) / 2; Format = RGBA16F; };
texture EFX_Bloom_Scale3Tex < pooled = true; > { Width = (BUFFER_WIDTH + 1) / 2; Height = (BUFFER_HEIGHT + 1) / 2; Format = RGBA16F; };
sampler EFX_Bloom_ExtractSampler { Texture = EFX_Bloom_ExtractTex; MinFilter = Linear; MagFilter = Linear; AddressU = Clamp; AddressV = Clamp; };
sampler EFX_Bloom_HorizontalSampler { Texture = EFX_Bloom_HorizontalTex; MinFilter = Linear; MagFilter = Linear; AddressU = Clamp; AddressV = Clamp; };
sampler EFX_Bloom_BlurSampler { Texture = EFX_Bloom_BlurTex; MinFilter = Linear; MagFilter = Linear; AddressU = Clamp; AddressV = Clamp; };
sampler EFX_Bloom_Scale3Sampler { Texture = EFX_Bloom_Scale3Tex; MinFilter = Linear; MagFilter = Linear; AddressU = Clamp; AddressV = Clamp; };

// Per-effect runtime source uniforms (the suite-wide frame-sources contract:
// each effect declares its own hidden source uniforms - ReShade merges nothing;
// bufready_depth is silently dropped on ReShade 5.0+, so EFX_Bloom_DepthAvailable is
// only the 4.x framework-off fallback - the live depth-presence verdict comes
// from the framework control texture).
uniform float EFX_Bloom_Timer < source = "timer"; hidden = true; >;
uniform int   EFX_Bloom_FrameCount < source = "framecount"; hidden = true; >;
uniform bool  EFX_Bloom_DepthAvailable < source = "bufready_depth"; hidden = true; >;
// ---------------------------------------------------------------------------
// "Bloom" group - the effect's primary group. Implementation first, Quality
// second (with the trailing Global entry resolving through the shared
// framework quality level), then the unified bloom control contract arranged
// into functional radio sub-groups: Glow Body (master mix, glow gain and the
// spatial character of the kernels), Highlight Extraction (the bright pass),
// Highlight Color (the highlight layer's saturation/tint pair) and Scene
// Adaptation (the luminance-driven intensity/saturation pair). Temporal
// persistence, depth focus, tone curve and firefly suppression were removed;
// the Gaussian bloom-curve recombination now uses the fixed mean/spread
// constants (1.0 / 0.45) directly.
// ---------------------------------------------------------------------------
uniform int EFX_Bloom_Implementation < ui_category = "Bloom"; ui_label = "Implementation"; ui_type = "combo"; ui_items = "Multi-Scale Bloom\0Dual-Filter Bloom\0Orton Glow\0HDR Highlight Bloom\0"; ui_tooltip = "Active bloom implementation. Multi-Scale Bloom (0) is the progressive separable diffusion chain (two pooled scales plus a sparse third scale, mixed by the Gaussian bloom curve). Dual-Filter Bloom (1) rebuilds the glow from a Kawase-style offset down/up pyramid - the cheapest wide glow. Orton Glow (2) is the threshold-free photographic effect: luminance-modulated variable-radius blur with a double-screen brightening preserve (set Highlight threshold to 0 for the classic full-frame Orton look). HDR Highlight Bloom (3) runs the multi-scale chain with a tighter curve and a forward ACES tonemap on the bloom layer, so large highlights roll off physically instead of clipping. Note: the ACES fit's toe attenuates the dimmest bloom contributions (the fit's origin slope is ~0.21), so impl 3 reads dimmer on faint glow than the other implementations at equal Intensity - tune Intensity per implementation. Every implementation fully consumes Strength, Intensity, Scene-Adaptive Intensity, Scene-Adaptive Saturation, Highlight Threshold, Highlight Knee, Highlight Expansion Ceiling, Radius, Blur Intensity, Highlight Saturation, Highlight Tint and Edge Protection. Setting the master Strength to 0 bypasses the whole chain (the composite fast-paths to the source).";  ui_category_closed = 1;> = 0;
uniform int EFX_Bloom_Quality < ui_category = "Bloom"; ui_label = "Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip = "Sampling fidelity of every stage: separable blur taps per side (2/3/5/7), the shared radius scale (0.75x/1.0x/1.25x/1.5x) and the third-scale reconstruction rings grow with each tier. Global follows the shared quality level of the 'EchelonFX | Framework' effect. Artistic settings are never modified."; > = 1;
uniform int EFX_Bloom_GlowBodyHeader < ui_type = "radio"; ui_category = "Bloom"; ui_label = " "; ui_text = "\nBloom: Glow Body"; ui_tooltip = "Section label, not a functional control: the settings below shape the glow body itself - the master mix and the glow gain, the spatial extent and blur regulation of the kernels and the edge-aware tap rejection that stops the glow from bleeding across bright/dark edges. This header is inert and has no effect on the image."; > = 0;
uniform float EFX_Bloom_Strength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Bloom"; ui_label = "Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Master mix of the whole effect: 0 leaves the image untouched (the composite fast-paths to the source), 1 applies the full bloom contribution. The wide diffusion glow and film halation live in the dedicated 'EchelonFX | Diffusion' effect with its own master pair."; > = 1.0;
uniform float EFX_Bloom_Intensity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Bloom"; ui_label = "Intensity"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip = "Gain of the bloom glow layer before the Strength mix. The default 1.05 keeps the Dual-Filter chain's glow at its intended magnitude now that its up stages are energy-normalized (a constant field passes the chain unchanged); presets tuned before that normalization may want to re-tune."; > = 1.05;
uniform float EFX_Bloom_Radius < __UNIFORM_SLIDER_FLOAT1 ui_category = "Bloom"; ui_label = "Radius"; ui_min = 0.5; ui_max = 4.0; ui_step = 0.1; ui_tooltip = "Scales the half-resolution blur distance of the bloom chain; the wide scale runs at 2.4x this radius and the sparse third scale beyond it. Dual-Filter Bloom scales its pyramid offsets, Orton Glow its variable radius."; > = 1.0;
uniform float EFX_Bloom_BlurIntensity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Bloom"; ui_label = "Blur Intensity"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Magnitude of the blur the active implementation applies to its extracted highlights - the regulation of how strongly the kernels blur, independent of the spatial Radius (which governs the blur extent only). 1.0 runs every blur stage at the full kernel; lower values blend each blur stage back toward its un-blurred input, so the glow cores stay tighter and less diffuse; 0 collapses the chain to the raw bright pass and the kernel passes then short-circuit entirely (no blur taps run anywhere). Applies to all four implementations uniformly."; > = 1.0;
uniform float EFX_Bloom_CurveSpread < __UNIFORM_SLIDER_FLOAT1 ui_category = "Bloom"; ui_label = "Bloom Curve Spread"; ui_min = 0.15; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Width of the Gaussian weighting across the multi-scale chain's three scales (the crisp base half-resolution kernel, the 2.4x-radius wide band and the sparse third band beyond it): lower values concentrate the mix on the wide band (a smoother, haze-like glow); higher values blend more of the crisp base and the sparse third scale in (a broader, more structured glow with a tighter core). The default 0.45 weights the wide band at about 86 percent with 7 percent each of base and third. Applies to Multi-Scale Bloom and HDR Highlight Bloom (the two multi-scale implementations); Dual-Filter Bloom and Orton Glow rebuild their glow without the three-scale mix, so the dial is inert for them."; > = 0.45;
uniform float EFX_Bloom_EdgeProtection < __UNIFORM_SLIDER_FLOAT1 ui_category = "Bloom"; ui_label = "Edge Protection"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Edge-aware tap rejection in the bloom chain: taps are weighted down when their color differs from the center (highlight glow stops bleeding across bright/dark edges)."; > = 0.3;
uniform int EFX_Bloom_HighlightExtractionHeader < ui_type = "radio"; ui_category = "Bloom"; ui_label = " "; ui_text = "\nBloom: Highlight Extraction"; ui_tooltip = "Section label, not a functional control: the settings below decide what enters the bloom chain - the luminance threshold where the knee begins, the soft-knee width below it and the expansion headroom that pushes bright highlights into the glow. This header is inert and has no effect on the image."; > = 0;
uniform float EFX_Bloom_Threshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Bloom"; ui_label = "Highlight Threshold"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.005; ui_tooltip = "Luminance where the bloom knee begins, in the inverse-tonemapped expanded range. Domain note: HDR Highlight Bloom keys this threshold in linear light (its input is converted to linear first), while the other implementations key it in the display-referred signal as sampled, so the same dial value selects different highlight populations per implementation. The fine 0.005 step gives precise luminance control within an implementation. Orton Glow maps it to an optional highlight-isolation mask (0 = classic threshold-free Orton); every other implementation uses it as the knee anchor."; > = 0.30;
uniform float EFX_Bloom_Knee < __UNIFORM_SLIDER_FLOAT1 ui_category = "Bloom"; ui_label = "Highlight Knee"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip = "Width of the quadratic soft knee below the Highlight threshold, as a fraction of the threshold. The fine 0.01 step gives precise control across all implementations. 0 produces a hard cut; larger values ramp highlights in smoothly and suppress threshold popping."; > = 0.5;
uniform float EFX_Bloom_MaxBrightness < __UNIFORM_SLIDER_FLOAT1 ui_category = "Bloom"; ui_label = "Highlight Expansion Ceiling"; ui_min = 1.0; ui_max = 128.0; ui_step = 0.25; ui_tooltip = "Headroom multiplier of the inverse-Reinhard expansion; higher values push brighter highlights into the bloom chain and prevent bright sources from overwhelming the scene. The fine 0.25 step gives precise control. HDR Highlight Bloom uses it directly as the white point of the forward tonemap. Note: Orton Glow is threshold-free at Highlight Threshold 0, making the highlight-keyed expansion partially inert for that implementation at that setting. The expansion ceiling still applies to the extract pass but the Orton composite does not gate on the threshold."; > = 12.0;
uniform int EFX_Bloom_HighlightColorHeader < ui_type = "radio"; ui_category = "Bloom"; ui_label = " "; ui_text = "\nBloom: Highlight Color"; ui_tooltip = "Section label, not a functional control: the settings below tune the color quality of the extracted highlight layer - its saturation and its color-multiplier tint. This header is inert and has no effect on the image."; > = 0;
uniform float EFX_Bloom_HighlightSaturation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Bloom"; ui_label = "Highlight Saturation"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip = "Saturation of the extracted highlight layer: 0 renders a monochrome glow, 1 keeps the highlight colors, 2 doubles their chroma."; > = 1.0;
uniform float3 EFX_Bloom_HighlightTint < ui_category = "Bloom"; ui_label = "Highlight Tint"; ui_type = "color"; ui_tooltip = "Color multiplier on the extracted highlight layer. Neutral white by default."; > = float3(1.0, 1.0, 1.0);
uniform int EFX_Bloom_SceneAdaptationHeader < ui_type = "radio"; ui_category = "Bloom"; ui_label = " "; ui_text = "\nBloom: Scene Adaptation"; ui_tooltip = "Section label, not a functional control: the settings below adapt the glow to the scene content - the luminance-weighted intensity scaling and the bright-scene desaturation (both neutral at their 0 defaults). This header is inert and has no effect on the image."; > = 0;
uniform float EFX_Bloom_SceneIntensity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Bloom"; ui_label = "Scene-Adaptive Intensity"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip = "Scene-adaptive bloom intensity: scales the bloom contribution by the local source luminance so brighter areas receive proportionally more bloom and dark areas receive less (the 0.25 floor prevents bloom from fully dying in shadows). 0 (the default) keeps the static intensity; values up to 2 apply progressively stronger scene-adaptive scaling across all implementations."; > = 0.0;
uniform float EFX_Bloom_SceneSaturation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Bloom"; ui_label = "Scene-Adaptive Saturation"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip = "Scene-luma-driven bloom desaturation: desaturates the bloom toward its own luminance in bright scenes (simulating the eye's adaptation to bright light) and keeps it saturated in dark scenes. 0 (the default) keeps the static saturation; values up to 2 apply progressively stronger scene-adaptive desaturation across all implementations."; > = 0.0;
// The former 'Pass Optimization' toggle was removed (dead control): it only
// chose between a black write and an Extract copy inside BloomScale3 for
// implementations that never read that buffer - the tooltip itself disclosed
// that the composite-stage output was identical at both settings. The pass
// now always takes the black-write path (the default behavior, bit-identical).
// Glare / Star-Burst, Glare Threshold, Glare Tint R/G/B removed
// (not necessary for bloom implementations).

// ---------------------------------------------------------------------------
// Shared framework systems. Order: Blending -> Film Grain -> Depth Buffer ->
// Debanding & Dithering -> Debug. Each group resolves through the centralized
// EchelonFX kernel contract with its own Override toggle first; disabling an
// override inherits the framework globals, enabling it uses the local values
// (stored local values are never destroyed by switching).
// ---------------------------------------------------------------------------


uniform bool EFX_Bloom_OverrideBlend < ui_category = "Blending"; ui_category_toggle = 1; ui_label = "Override Blending Mode"; ui_tooltip = "When enabled, uses its own Blend Mode and Opacity. Blending is implicitly active for this effect regardless of the framework's Blending settings. The blend region is scoped to the bloom presence under the artistic blend modes (the suite-wide composite rule), so the local blend only re-touches the parts of the frame where bloom is actually contributing.";  ui_category_closed = 1;> = false;
uniform int EFX_Bloom_Blend < ui_category = "Blending"; ui_label = "Blend Mode"; ui_type = "combo"; ui_items = "Normal\0Add\0Screen\0Multiply\0Overlay\0Soft Light\0Hard Light\0Difference\0Lighten\0Darken\0Color Dodge\0Color Burn\0Exclusion\0Hue\0Saturation\0Color\0Luminosity\0Linear Burn\0Linear Dodge\0Vivid Light\0Linear Light\0Pin Light\0Hard Mix\0"; ui_tooltip = "Composite method for the bloom layer: Normal composites the layer through the effect's own regional composition; Add through Darken are the classic per-channel blends; Color Dodge through Hard Mix extend the set with the Photoshop-style separable equations and the W3C non-separable Hue/Saturation/Color/Luminosity modes."; > = 0;
uniform float EFX_Bloom_Opacity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Blending"; ui_label = "Opacity"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Final mix between the game image and the composited bloom result."; > = 1.0;

uniform bool EFX_Bloom_OverrideGrain <
    ui_category = "Film Grain";
    ui_category_toggle = 1;
    ui_label = "Override Film Grain";
    ui_tooltip = "When enabled, this effect applies its own film grain (the settings below) restricted to the areas or regions where this effect is active, layered on top of the framework's global full-screen grain pass. When disabled, no local grain is applied here and the frame inherits the framework's global Film Grain settings.";
 ui_category_closed = 1;> = false;
uniform int EFX_Bloom_Grain <
    ui_category = "Film Grain";
    ui_label = "Implementation";
    ui_type = "combo";
    ui_items = "None\0Emulsion\0Digital Sensor\0Energy Conservative\0Rotated Perlin\0Gaussian Multiplicative\0Density Perlin\0Quantized Halide\0Simplex Gradient\0Correlated Grain\0";
    ui_tooltip = "LOCAL grain synthesis method, only active when Override Film Grain is enabled - the same shared EFX_Grain_Apply family the framework's Film Grain Implementation routes to (Emulsion value-noise cells, Digital Sensor gaussians, Energy Conservative white noise, Rotated Perlin fields, Gaussian Multiplicative gain, Density Perlin, Quantized Halide, Simplex Gradient).";
> = 0;
uniform float EFX_Bloom_GrainAmount < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Film Grain Amount"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "LOCAL override of the framework's Film Grain Amount - only active when Override Film Grain is enabled. Strength of the grain (0 bypasses before any noise evaluation)."; > = 0.0;
uniform float EFX_Bloom_GrainSize < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Film Grain Size"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.05; ui_tooltip = "LOCAL override of the framework's Film Grain Size - only active when Override Film Grain is enabled. Grain cell size in pixels."; > = 1.0;
uniform float EFX_Bloom_GrainAnchor < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Anchor"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "LOCAL override of the framework's Grain Anchor - only active when Override Film Grain is enabled. The luminance the grain response is centered on."; > = 0.18;
uniform float EFX_Bloom_GrainShadowReach < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Shadow Reach"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "LOCAL override of the framework's Grain Shadow Reach - only active when Override Film Grain is enabled. How far below the anchor the grain response fades out."; > = 0.18;
uniform float EFX_Bloom_GrainHighlightReach < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Highlight Reach"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "LOCAL override of the framework's Grain Highlight Reach - only active when Override Film Grain is enabled. How far above the anchor the grain response fades out."; > = 0.5;
uniform float EFX_Bloom_GrainDecorrelation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Color Decorrelation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "LOCAL override of the framework's Grain Color Decorrelation - only active when Override Film Grain is enabled. Mix between monochrome grain and independent per-channel dye-layer grain."; > = 0.0;

uniform bool  EFX_Bloom_OverrideDepth < ui_category = "Depth Buffer"; ui_category_toggle = 1; ui_label = "Override Depth Buffer"; ui_tooltip = "When enabled, uses its own Depth Buffer settings, scoped by the effect presence factor. Depth is implicitly active for this effect. When disabled, the global full-screen settings from EchelonFX_Framework.fx apply.";  ui_category_closed = 1;> = false;
uniform int   EFX_Bloom_DepthLayer < ui_category = "Depth Buffer"; ui_label = "Depth Range"; ui_type = "combo"; ui_items = "Full Screen\0Foreground\0Midground\0Background\0Midground + Background\0Custom Range\0"; ui_tooltip = "Limits where the effect renders, in ReShade normalized linearized depth."; > = 0;
uniform float EFX_Bloom_DepthNear < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Near Depth Layer"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip = "Near culling point for the Custom Range preset."; > = 0.0;
uniform float EFX_Bloom_DepthFar < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Far Depth Layer"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip = "Far culling point for the Custom Range preset."; > = 1.0;
uniform float EFX_Bloom_DepthCull < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Culling Softness"; ui_min = 0.0; ui_max = 0.25; ui_step = 0.005; ui_tooltip = "Width of the smooth transition at both culling points."; > = 0.02;
// ---------------------------------------------------------------------------
// Debanding & Dithering group - the per-effect counterpart of the
// framework globals, applied to this effect's composite output through the
// shared kernel stage (Override toggle first; inherits the framework globals
// while OFF; stored values survive switching in either direction).
// ---------------------------------------------------------------------------
uniform bool EFX_Bloom_OverrideDD < ui_category = "Debanding & Dithering"; ui_category_toggle = 1; ui_label = "Override Debanding & Dithering"; ui_tooltip = "When enabled, uses its own Debanding & Dithering settings, restricted to the areas or regions where the bloom is active (outside the composite region the stage passes through untouched). DD is implicitly active for this effect (the local modes apply even if the framework's modes are Off). With the effect fully neutral (Strength and Intensity at 0) the effect's composite output is the pass-through frame itself, so the local systems apply across it while the override is enabled. When disabled, the global full-screen settings from EchelonFX_Framework.fx apply.";  ui_category_closed = 1;> = false;
uniform int EFX_Bloom_DebandMode < ui_category = "Debanding & Dithering"; ui_label = "Debanding System"; ui_type = "combo"; ui_items = "Off\0Standard\0Advanced\0"; ui_tooltip = "Per-effect counterpart of the framework's 'Debanding system' selector, applied to this effect's composite output only while 'Override Debanding & Dithering' is enabled. Off costs nothing; Standard runs one neighborhood pass at the resolved sampling quality; Advanced runs two passes, the second at a doubled radius, for wider banding steps. The acceptance threshold is bit-depth aware, edges and detail above the threshold are preserved, and the stage is skipped entirely while both systems are Off."; > = 0;
uniform float EFX_Bloom_DebandStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Debanding Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Per-effect counterpart of the framework's 'Debanding strength' slider: how far threshold-accepted neighborhood evidence may pull this effect's output toward the local average. Applies only while 'Override Debanding & Dithering' is enabled."; > = 0.75;
uniform float EFX_Bloom_DebandThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Banding Detection Threshold"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.05; ui_tooltip = "Per-effect counterpart of the framework's 'Banding detection threshold' slider, in LSB units of the resolved output bit depth: samples within this distance count as banding evidence, anything beyond is preserved as detail. Applies only while 'Override Debanding & Dithering' is enabled."; > = 1.0;
uniform int EFX_Bloom_DebandSampling < ui_category = "Debanding & Dithering"; ui_label = "Sampling Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip = "Per-effect counterpart of the framework's 'Sampling quality' selector: Performance and Balanced sample 4 taps in one iteration, Quality and Ultra run two iterations (8 taps) with Ultra fading acceptance smoothly. Global follows the shared quality level of the 'EchelonFX | Framework' effect. Applies only while 'Override Debanding & Dithering' is enabled."; > = 4;
uniform int EFX_Bloom_DitherMode < ui_category = "Debanding & Dithering"; ui_label = "Dithering System"; ui_type = "combo"; ui_items = "Off\0Ordered\0Blue Noise\0"; ui_tooltip = "Per-effect counterpart of the framework's 'Dithering system' selector, applied to this effect's composite output after debanding: Off, Ordered (deterministic 8x8 Bayer) or Blue Noise (the framework-shared original high-pass-ranked dither tile, point-sampled and tiled). Both are temporally stable and bounded to half an LSB of the resolved output bit depth. Applies only while 'Override Debanding & Dithering' is enabled."; > = 0;
uniform float EFX_Bloom_DitherStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Dithering Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Per-effect counterpart of the framework's 'Dithering strength' slider: 1.0 is the classic full-scale dither (+/- 0.5 LSB of the resolved output bit depth). Applies only while 'Override Debanding & Dithering' is enabled."; > = 1.0;
uniform int EFX_Bloom_OutputBitDepth < ui_category = "Debanding & Dithering"; ui_label = "Output Bit Depth"; ui_type = "combo"; ui_items = "Auto\06-bit\08-bit\010-bit\016-bit\0"; ui_tooltip = "Per-effect counterpart of the framework's 'Output bit depth' selector: Auto resolves through ReShade's runtime color-space macros (reported back-buffer depth, 10 bits on the HDR10 encodings, half an FP16 mantissa step on scRGB); the manual entries override the detection. Applies only while 'Override Debanding & Dithering' is enabled."; > = 0;


uniform int EFX_Bloom_Debug < ui_category = "Debug"; ui_label = "Debug View"; ui_type = "combo"; ui_items = "Normal\0Split Screen A/B\0Raw Effect\0Absolute Difference\0Signed Contribution\0Depth Buffer\0Extracted Highlights\0Wide Bloom Scale\0Implementation Identifier\0Banding Detection\0Debanding Contribution\0Dithering Signal\0"; ui_tooltip = "Diagnostic views; 0-5 are the shared EchelonFX debug views (Normal, Split Screen A/B against the framework-captured pristine frame, Raw Effect, Absolute Difference, Signed Contribution and the Depth Buffer layer view - views 3 and 4 fold in the blending and depth-range contributions). 6 re-computes the threshold and soft-knee bright pass on demand. 7 shows the wide bloom scale buffer (for Dual-Filter Bloom, the assembled up-chain result), and 8 identifies the active implementation by a color bar at the bottom of the screen (white = Multi-Scale, amber = Dual-Filter, green = Orton Glow, rose = HDR Highlight Bloom). Views 9-11 show the shared Debanding & Dithering diagnostics: 9 Banding Detection (green acceptance evidence of the debanding neighborhood over a dimmed image), 10 Debanding Contribution (signed processed-minus-composite x4) and 11 Dithering Signal (the bounded dither offset x8 at the resolved bit depth and strength). Debug views never modify settings or the non-debug rendering path.";  ui_category_closed = 1;> = 0;

// ---------------------------------------------------------------------------
// Shared helpers. Every implementation resolves its kernels through these
// functions (plus the folded Common-core tap/ring/bright-pass helpers) so the
// tiers can never drift apart.
// ---------------------------------------------------------------------------
// Per-implementation base radius factor (implementations are isotropic).
float EFX_Bloom_RadiusFactor()
{
    // 3 = HDR Highlight Bloom: the tonemapped multi-scale chain runs on the
    // tighter 0.9x base spacing (its highlight rolloff reads best with a
    // tighter glow core). 2 = Orton Glow keeps the standard 1.0 base and
    // modulates the radius per pixel by luminance instead
    return (EFX_Bloom_Implementation == 3) ? 0.9 : 1.0;
}

// Base tap spacing in UV for one bloom scale. wideMul is 1.0 for the
// scale-1 chain and 2.4 for the scale-2 wide chain (kernel radius scales
// with spacing).
float2 EFX_Bloom_BlurSpacing(float wideMul, int quality)
{
    return ReShade::PixelSize * (2.0 * EFX_Bloom_Radius * EFX_QualityScale(quality) * EFX_Bloom_RadiusFactor() * wideMul);
}

// True normalized Gaussian weight (the physically motivated separable-kernel
// lineage, the SOTA camera-bloom ground truth): exp(-t^2/(2*sigma^2)) for tap
// distance t and standard deviation sigma. The historical smoothstep-bell
// approximation falls off too slowly at the outer taps (weight ~0.10 at
// distance 2.5, ~0.88 at distance 7) which pushes bloom energy into
// neighboring highlights and produces a softer, less-defined glow than a real
// camera bloom; the Gaussian's exp(-t^2/2sigma^2) falloff matches the
// camera-optics Airy disk central lobe (well-approximated by a Gaussian after
// diffraction through a real aperture) and resolves a sharper, more defined
// glow with proper energy preservation (the per-side divisor at the call site
// keeps the chain energy-neutral across every quality tier).
float EFX_Bloom_GaussianWeight(float tap, float sigma)
{
    float s2 = max(2.0 * sigma * sigma, 1.0e-6);
    return exp(-(tap * tap) / s2);
}

// SOTA: adaptive firefly suppression coefficient. The shared EFX_KernelTap
// applies a 1/(1 + firefly*luma) weight that dampens high-luma taps, preventing
// single bright pixels (fireflies, specular hotspots, emissive UI) from
// contaminating the bloom veil with a square bloom core. The coefficient is
// scaled by Edge Protection so the dial's existing "stop bleeding across
// bright/dark edges" semantic extends to firefly suppression - at EP 0 the
// firefly path is bypassed (bit-identical), at EP 1 a luma-1 tap gets
// half-weight. The depth-edge rejection stays off (the Bloom chain does not
// consume per-tap depth); the Common-core helper's depthEdge=false signature
// is preserved.
float EFX_Bloom_FireflyCoeff()
{
    return saturate(EFX_Bloom_EdgeProtection) * 0.5;
}

// One weighted tap of the bloom chain kernel: the folded Common-core tap
// (bell weight x edge-aware rejection x firefly suppression) bound to this
// effect's Edge Protection control. The firefly coefficient is passed in by
// the caller, hoisted once per kernel pass (EFX_Bloom_FireflyCoeff() is a
// pure cascade of uniform-derived values, identical for every tap - the
// former per-tap call form re-evaluated the cascade up to 14 times per
// LineStage pixel for the same value). Per-tap depth-edge rejection stays
// off (the Common-core helper's depthEdge=false signature is preserved, no
// per-tap depth fetch).
void EFX_Bloom_WeightTap(sampler2D src, float2 uv, float2 offset, float baseWeight,
                         float fireflyCoeff, float3 centerColor, inout float3 accum, inout float weightSum)
{
    EFX_KernelTap(src, uv, offset, baseWeight, fireflyCoeff, EFX_Bloom_EdgeProtection,
                  false, 0.0, centerColor, accum, weightSum);
}

// Separable Gaussian line kernel with the quality tap ladder (2/3/5/7 taps
// per side). The sigma scales with quality so Ultra's 7-tap kernel spreads
// further while staying normalized (the divisor at the call site absorbs the
// wider footprint, so a constant field passes the chain unchanged). The
// Gaussian replaces the shipped smoothstep bell (which fell off too slowly
// and produced a less-defined glow) - the SOTA camera-bloom kernel. axis is
// the per-tap UV step. The sigma stays constant per quality ladder: the kernel
// spacing (the per-tap UV step) already scales with the master Radius dial
// (see EFX_Bloom_BlurSpacing), so the effective pixel-space sigma tracks the
// dial coherently (sigma_pixel = sigma_tap * spacing), which is the correct
// signal-processing shape (a wider radius stretches the same Gaussian over
// more pixels instead of producing a sharper core).
void EFX_Bloom_LineTaps(sampler2D src, float2 uv, float2 axis, int quality,
                        float3 centerColor, inout float3 accum, inout float weightSum)
{
    // Sigma widens with the quality ladder: tighter kernels stay tight at
    // Performance (sigma 1.2, 2-tap); wider kernels spread the glow at Ultra
    // (sigma 2.0, 7-tap) so the multi-scale bloom's wide band reaches its
    // documented extent without the bell approximation's slow falloff.
    float sigma = (quality >= 3) ? 2.0 : ((quality >= 2) ? 1.7 : ((quality >= 1) ? 1.4 : 1.2));
    const float firefly = EFX_Bloom_FireflyCoeff();
    EFX_Bloom_WeightTap(src, uv, axis * 1.0, EFX_Bloom_GaussianWeight(1.0, sigma), firefly, centerColor, accum, weightSum);
    EFX_Bloom_WeightTap(src, uv, axis * 2.0, EFX_Bloom_GaussianWeight(2.0, sigma), firefly, centerColor, accum, weightSum);
    if (quality >= 1)
    {
        EFX_Bloom_WeightTap(src, uv, axis * 3.0, EFX_Bloom_GaussianWeight(3.0, sigma), firefly, centerColor, accum, weightSum);
    }
    if (quality >= 2)
    {
        EFX_Bloom_WeightTap(src, uv, axis * 4.0, EFX_Bloom_GaussianWeight(4.0, sigma), firefly, centerColor, accum, weightSum);
        EFX_Bloom_WeightTap(src, uv, axis * 5.0, EFX_Bloom_GaussianWeight(5.0, sigma), firefly, centerColor, accum, weightSum);
    }
    if (quality >= 3)
    {
        EFX_Bloom_WeightTap(src, uv, axis * 6.0, EFX_Bloom_GaussianWeight(6.0, sigma), firefly, centerColor, accum, weightSum);
        EFX_Bloom_WeightTap(src, uv, axis * 7.0, EFX_Bloom_GaussianWeight(7.0, sigma), firefly, centerColor, accum, weightSum);
    }
}

// Multi-ring gather wrapper (the third-scale reconstruction kernel): the
// folded Common-core ring gather bound to this effect's Edge Protection.
// Per-tap depth-edge rejection was removed; the Common-core helper's
// signature is unchanged, so the neutral depthEdge=false / centerDepth=0.0
// constants are forwarded in (no per-tap depth fetch).
float3 EFX_Bloom_RingGather(sampler2D src, float2 uv, float2 stepPx, int quality, float falloff,
                            float3 centerColor)
{
    return EFX_RingGather(src, uv, stepPx, quality, falloff, EFX_Bloom_EdgeProtection,
                          false, 0.0, centerColor);
}

// Bloom bright pass: the folded Common-core inverse-Reinhard expansion into
// real highlight headroom + the Kino-style quadratic soft knee, then this
// stage's saturation and tint of the highlight layer. The threshold-free
// mapping (knee skipped while the threshold is 0) is owned by the shared
// curve, which covers the documented Orton Glow convention (bit-identical:
// at threshold 0 the shipped knee math evaluated to contribution 1 for
// every pixel with nonzero output).
// SOTA: the extract stage operates in linear-light when the HDR Highlight
// Bloom implementation is selected (impl 3). Real lens bloom is a linear
// optical phenomenon (the Airy diffraction pattern is a linear convolution of
// the linear-light source radiance), so the multi-scale chain runs in linear
// for the HDR impl. On scRGB / HDR10 back buffers the shared EFX_ToLinearHDR
// pair is the identity (EFX_BUFFER_IS_HDR - the conversion applies no gamma
// to already-correct content), so the chain consumes the buffer's native
// encoding undistorted. The
// sRGB back-buffer path (the LDR contract) gets the proper pow(2.2) round-trip
// so the blur resolves the physically-correct diffusion shape instead of the
// darkened non-linear sRGB blur. The non-HDR implementations keep their
// historical sRGB-domain processing (no conversion) so every other
// implementation's tuned defaults are preserved.
float3 EFX_Bloom_Extract(float3 c)
{
    c = max(c, 0.0);
    // Linear-light pre-conversion for the HDR Highlight Bloom impl only.
    // The conversion is folded into the bright-pass input so the entire
    // multi-scale chain operates in linear. The composite stage's HDR
    // tonemap and the FromLinearHDR conversion at the composite tail close
    // the round-trip. Other implementations skip the conversion (their
    // tuned sRGB-domain defaults are preserved).
    bool linearOptics = (EFX_Bloom_Implementation == 3);
    if (linearOptics)
        c = EFX_ToLinearHDR(c);
    float3 expanded = EFX_BrightPass(c, EFX_Bloom_Threshold, EFX_Bloom_Knee, EFX_Bloom_MaxBrightness);
    float exLuma = EFX_Luma(expanded);
    // Saturation weight clamped only below zero (the documented 0..2 range:
    // values above 1 extrapolate the chroma, 2 doubles it).
    expanded = lerp(exLuma.xxx, expanded, max(EFX_Bloom_HighlightSaturation, 0.0));
    expanded *= EFX_Bloom_HighlightTint;
    return expanded;
}

// Master contribution gate shared by every pass: when the master Strength or
// Intensity slider zeroes the whole contribution, the kernel passes
// short-circuit (their result can never reach the composite) unless a buffer
// diagnostic view (6-8) is active. The composite pass-through path shares
// the same condition.
bool EFX_Bloom_MasterActive()
{
    return EFX_Bloom_Strength > 0.0 && EFX_Bloom_Intensity > 0.0;
}

// Blur magnitude regulation of the bloom implementations: 1.0 runs every
// blur stage at the full kernel (the default behavior), lower values
// blend each stage back toward its un-blurred input, 0 collapses the chain
// to the raw bright pass (the kernel passes then short-circuit to their
// center copies). Saturate guards stored values outside the 0-1 range.
float EFX_Bloom_BlurAmount()
{
    return saturate(EFX_Bloom_BlurIntensity);
}

// ---------------------------------------------------------------------------
// Passes 2-5: the active implementation fills the shared bloom buffers.
// Quality resolves through the shared framework Global mechanism (the kernel
// stages fetch control texels 0 and 2 — the active sentinel and the
// Quality/Debug pair; texel 1 carries no Bloom-relevant state, so the stages
// fetch the two-texel pair rather than the full uniform triplet).
// ---------------------------------------------------------------------------
// Dual-filter down stage: four diagonal offset taps around the center
// (sampler passed as a parameter - ReShade FX forbids sampler-typed locals).
// The result blends toward the un-blurred center by the Blur intensity
// magnitude (1.0 = full kernel, bit-identical to the default behavior).
float4 EFX_Bloom_DownStage(float2 uv, int stage, int quality, sampler2D srcSampler)
{
    float2 offset = EFX_Bloom_BlurSpacing(1.0, quality) * 0.5 * (stage == 0 ? 1.0 : 2.0);
    float3 center = tex2Dlod(srcSampler, float4(EFX_ClampUV(uv), 0.0, 0.0)).rgb;
    const float firefly = EFX_Bloom_FireflyCoeff();
    float3 accum = center;
    float weightSum = 1.0;
    EFX_Bloom_WeightTap(srcSampler, uv,  offset, 0.25, firefly, center, accum, weightSum);
    EFX_Bloom_WeightTap(srcSampler, uv, -offset, 0.25, firefly, center, accum, weightSum);
    EFX_Bloom_WeightTap(srcSampler, uv, float2( offset.x, -offset.y), 0.25, firefly, center, accum, weightSum);
    EFX_Bloom_WeightTap(srcSampler, uv, float2(-offset.x,  offset.y), 0.25, firefly, center, accum, weightSum);
    return float4(lerp(center, accum / max(weightSum, EFX_EPSILON), EFX_Bloom_BlurAmount()), 1.0);
}

// Dual-filter up stage: blurred coarse level recombined with a finer stored
// level - the ENERGY-NORMALIZED fold. The naive dual-filter recombination
// (avg4(coarse) + fine, both terms at full weight) doubles the flat-field
// energy through every up stage (c -> 2c -> 3c across the two up stages), a
// ~3x pump absorbed only by the Intensity dial (verified against the
// canonical dual-filter reference and the documented normalized-kernel
// form; the shipped down kernel was already energy-neutral). The fold is a
// convex combination instead - half the blurred coarse mean + half the fine
// level - so a constant field passes the up chain unchanged (c -> c -> c)
// and the Intensity dial means the same thing here as on the multi-scale
// implementations (the shipped Intensity default was retuned 0.35 -> 1.05
// to preserve the shipped default-layer magnitude exactly). The sampler
// pair is passed in: stage 2 blurs the coarse Blur level and folds the base
// extract; stage 3 blurs the HorizontalTex result and folds the coarse
// level back (the pyramid folds its intermediate level into the base). The
// result blends toward the finer (less blurred) level by the Blur intensity
// magnitude, so the whole pyramid scales coherently with the dial.
float4 EFX_Bloom_UpStage(float2 uv, int stage, int quality, sampler2D upSampler, sampler2D fineSampler)
{
    float2 offset = EFX_Bloom_BlurSpacing(1.0, quality) * (stage == 2 ? 1.0 : 2.0);
    float3 up = tex2Dlod(upSampler, float4(EFX_ClampUV(uv + offset), 0.0, 0.0)).rgb;
    up += tex2Dlod(upSampler, float4(EFX_ClampUV(uv - offset), 0.0, 0.0)).rgb;
    up += tex2Dlod(upSampler, float4(EFX_ClampUV(uv + float2(offset.x, -offset.y)), 0.0, 0.0)).rgb;
    up += tex2Dlod(upSampler, float4(EFX_ClampUV(uv + float2(-offset.x, offset.y)), 0.0, 0.0)).rgb;
    float3 fine = tex2Dlod(fineSampler, float4(EFX_ClampUV(uv), 0.0, 0.0)).rgb;
    return float4(lerp(fine, up * 0.125 + fine * 0.5, EFX_Bloom_BlurAmount()), 1.0);
}

// Separable stage (Multi-Scale Bloom, HDR Highlight Bloom, and the two blur
// stages of Orton Glow). Scale 1 (stages 0-1) lands in BlurTex, scale 2
// (stages 2-3, 2.4x spacing) in ExtractTex. Orton Glow modulates the radius
// per pixel by the source luminance - dark regions blur tightly, bright
// regions smear wide (the documented Orton behavior). The kernel result blends toward
// the un-blurred center by the Blur intensity magnitude
// (1.0 = full kernel, bit-identical to the default behavior).
float4 EFX_Bloom_LineStage(float2 uv, int stage, int quality, sampler2D srcSampler, bool orton)
{
    float wideMul = (stage >= 2) ? 2.4 : 1.0;
    float2 axis = EFX_Bloom_BlurSpacing(wideMul, quality);
    float3 center = tex2Dlod(srcSampler, float4(EFX_ClampUV(uv), 0.0, 0.0)).rgb;
    if (orton)
        axis *= lerp(0.3, 1.3, saturate(EFX_Luma(center) * 1.6));
    // Axis selection: stages 0 and 2 run horizontal (0 deg), stages 1 and 3
    // run vertical (90 deg) - the standard H/V separable chain.
    float2 stepAxis = (stage == 0 || stage == 2)
        ? float2(axis.x, 0.0)
        : float2(0.0, axis.y);
    float3 accum = center;
    float weightSum = 1.0;
    EFX_Bloom_LineTaps(srcSampler, uv, stepAxis, quality, center, accum, weightSum);
    return float4(lerp(center, accum / max(weightSum, EFX_EPSILON), EFX_Bloom_BlurAmount()), 1.0);
}

// Dedicated entry points. Every pass may reference only samplers that are
// legal for its render target (the ReShade FX compiler rejects a texture
// sampled and written in the same pass even inside runtime-dead branches):
//   Stage1 (RT Horizontal): reads the extract (dual-filter down 1 / separable H)
//   Stage2 (RT Blur):       reads Horizontal  (dual-filter down 2 / separable V)
//   Stage3 (RT Horizontal): reads Blur + Extract (dual-filter up 1 / separable H wide)
//   Stage4 (RT Extract):    reads Horizontal + Blur (dual-filter up 2 / separable V wide)
// Each resolves quality through the shared framework Global mechanism.
float4 EFX_Bloom_Stage1PS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    float4 EFX_FW0 = EFX_Kernel_Texel(0);
    float4 EFX_FW2 = EFX_Kernel_Texel(2);
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_Bloom_FrameCount);
    const int quality = EFX_Kernel_Quality(EFX_Bloom_Quality, EFX_FWActive, (int)EFX_FW2.z, EFX_KERNEL_QUALITY);
    const int debugMode = EFX_Kernel_Debug(EFX_Bloom_Debug, EFX_FWActive, (int)EFX_FW2.a);
    // Pass-through fast path: a zeroed master contribution can never reach
    // the composite and with the Blur intensity at zero every kernel
    // collapses to its center copy anyway, so the kernel taps are skipped in
    // all cases (the buffer diagnostics 6-8 keep their full computation).
    if ((!EFX_Bloom_MasterActive() || EFX_Bloom_BlurAmount() <= 0.0) && !(debugMode >= 6 && debugMode <= 8))
        return float4(tex2Dlod(EFX_Bloom_ExtractSampler, float4(EFX_ClampUV(uv), 0.0, 0.0)).rgb, 1.0);
    if (EFX_Bloom_Implementation == 1)
        return EFX_Bloom_DownStage(uv, 0, quality, EFX_Bloom_ExtractSampler);
    return EFX_Bloom_LineStage(uv, 0, quality, EFX_Bloom_ExtractSampler, EFX_Bloom_Implementation == 2);
}
float4 EFX_Bloom_Stage2PS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    float4 EFX_FW0 = EFX_Kernel_Texel(0);
    float4 EFX_FW2 = EFX_Kernel_Texel(2);
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_Bloom_FrameCount);
    const int quality = EFX_Kernel_Quality(EFX_Bloom_Quality, EFX_FWActive, (int)EFX_FW2.z, EFX_KERNEL_QUALITY);
    const int debugMode = EFX_Kernel_Debug(EFX_Bloom_Debug, EFX_FWActive, (int)EFX_FW2.a);
    // Pass-through fast path (see stage 1; fires on a zeroed master
    // contribution or a zeroed Blur intensity).
    if ((!EFX_Bloom_MasterActive() || EFX_Bloom_BlurAmount() <= 0.0) && !(debugMode >= 6 && debugMode <= 8))
        return float4(tex2Dlod(EFX_Bloom_HorizontalSampler, float4(EFX_ClampUV(uv), 0.0, 0.0)).rgb, 1.0);
    if (EFX_Bloom_Implementation == 1)
        return EFX_Bloom_DownStage(uv, 1, quality, EFX_Bloom_HorizontalSampler);
    return EFX_Bloom_LineStage(uv, 1, quality, EFX_Bloom_HorizontalSampler, EFX_Bloom_Implementation == 2);
}
float4 EFX_Bloom_Stage3PS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    float4 EFX_FW0 = EFX_Kernel_Texel(0);
    float4 EFX_FW2 = EFX_Kernel_Texel(2);
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_Bloom_FrameCount);
    const int quality = EFX_Kernel_Quality(EFX_Bloom_Quality, EFX_FWActive, (int)EFX_FW2.z, EFX_KERNEL_QUALITY);
    const int debugMode = EFX_Kernel_Debug(EFX_Bloom_Debug, EFX_FWActive, (int)EFX_FW2.a);
    // Pass-through fast path (see stage 1; fires on a zeroed master
    // contribution or a zeroed Blur intensity).
    if ((!EFX_Bloom_MasterActive() || EFX_Bloom_BlurAmount() <= 0.0) && !(debugMode >= 6 && debugMode <= 8))
        return float4(tex2Dlod(EFX_Bloom_BlurSampler, float4(EFX_ClampUV(uv), 0.0, 0.0)).rgb, 1.0);
    if (EFX_Bloom_Implementation == 1)
        return EFX_Bloom_UpStage(uv, 2, quality, EFX_Bloom_BlurSampler, EFX_Bloom_ExtractSampler);
    return EFX_Bloom_LineStage(uv, 2, quality, EFX_Bloom_BlurSampler, EFX_Bloom_Implementation == 2);
}
float4 EFX_Bloom_Stage4PS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    float4 EFX_FW0 = EFX_Kernel_Texel(0);
    float4 EFX_FW2 = EFX_Kernel_Texel(2);
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_Bloom_FrameCount);
    const int quality = EFX_Kernel_Quality(EFX_Bloom_Quality, EFX_FWActive, (int)EFX_FW2.z, EFX_KERNEL_QUALITY);
    const int debugMode = EFX_Kernel_Debug(EFX_Bloom_Debug, EFX_FWActive, (int)EFX_FW2.a);
    // Pass-through fast path (see stage 1; fires on a zeroed master
    // contribution or a zeroed Blur intensity).
    if ((!EFX_Bloom_MasterActive() || EFX_Bloom_BlurAmount() <= 0.0) && !(debugMode >= 6 && debugMode <= 8))
        return float4(tex2Dlod(EFX_Bloom_HorizontalSampler, float4(EFX_ClampUV(uv), 0.0, 0.0)).rgb, 1.0);
    if (EFX_Bloom_Implementation == 1)
        return EFX_Bloom_UpStage(uv, 3, quality, EFX_Bloom_HorizontalSampler, EFX_Bloom_BlurSampler);
    return EFX_Bloom_LineStage(uv, 3, quality, EFX_Bloom_HorizontalSampler, EFX_Bloom_Implementation == 2);
}

// Third-scale reconstruction (Multi-Scale Bloom / HDR Highlight Bloom): the
// wide sparse gather the composite used to run inline at full resolution
// (4-16 full-resolution taps plus per-tap depth sampling) relocated to a
// half-resolution pass, so the composite pays one bilinear fetch instead and
// the whole ring cost moves to quarter rate. The gather is a wide low-pass by
// construction, so evaluating it at half-res pixel centers and letting the
// composite's bilinear fetch restore full resolution keeps the reconstruction
// visually equivalent while removing the heaviest composite-side tap chain.
// Uniform-coherent early-out: only the two implementations that mix the third
// scale consume this buffer, and only while the master contribution is live
// and the Blur intensity is non-zero (the composite's BlurAmount = 0 form
// lerps toward the un-blurred center and never reads the buffer). Debug views
// 6-8 (effect diagnostics + Implementation Identifier) keep the pass running
// for impl 0/3 - debug 8 reads Scale3 (its return is saturate(bloom * 0.4),
// and bloom for impl 0/3 reads Scale3), and debug 6-7 use the same exemption
// as the four kernel stages (the pass fills a buffer the composite's debug 6-7
// early-returns never read, negligible cost on the diagnostic-only path).
float4 EFX_Bloom_Scale3PS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    float4 EFX_FW0 = EFX_Kernel_Texel(0);
    float4 EFX_FW2 = EFX_Kernel_Texel(2);
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_Bloom_FrameCount);
    const int debugMode = EFX_Kernel_Debug(EFX_Bloom_Debug, EFX_FWActive, (int)EFX_FW2.a);
    // The third-scale ring gather runs for impl 0/3 (the Gaussian-curve
    // implementations that recombine the pooled scales with the third-scale
    // reconstruction - see the composite branch) while the master
    // contribution is live and the Blur intensity is non-zero. Debug views
    // 6-8 (effect diagnostics + Implementation Identifier) also keep the
    // pass running so the composite's debug-8 identifier view shows the
    // complete bloom for impl 0/3 - the four kernel stages use the same
    // exemption. (A black return under debug 8 + master-off would leave the
    // identifier view missing the third scale.)
    bool implUsesScale3 = (EFX_Bloom_Implementation == 0 || EFX_Bloom_Implementation == 3);
    if (!implUsesScale3 ||
        ((!EFX_Bloom_MasterActive() || EFX_Bloom_BlurAmount() <= 0.0) && !(debugMode >= 6 && debugMode <= 8)))
        return float4(0.0, 0.0, 0.0, 1.0);
    const int quality = EFX_Kernel_Quality(EFX_Bloom_Quality, EFX_FWActive, (int)EFX_FW2.z, EFX_KERNEL_QUALITY);
    float3 center = tex2Dlod(EFX_Bloom_BlurSampler, float4(EFX_ClampUV(uv), 0.0, 0.0)).rgb;
    float3 scale3 = EFX_Bloom_RingGather(EFX_Bloom_BlurSampler, uv, EFX_Bloom_BlurSpacing(2.4, quality) * 2.2, quality, 1.0, center);
    return float4(scale3, 1.0);
}

// ---------------------------------------------------------------------------
// Pass 0: bright pass into the half-resolution extract target.
//
// Performance Opportunity: a tile-level threshold gate (skip the extract when
// the tile's max luma is below HighlightThreshold) would make the downstream
// blur passes near-free in dim scenes via sampler-cache hits on zero texels.
// The current pass extracts every pixel; only the master Strength/Intensity
// zero check (the EFX_Bloom_MasterActive fast-path below) and the buffer
// diagnostic exemptions short-circuit it whole.
//
// Early-Bypass: present — EFX_Bloom_MasterActive (Strength > 0 AND Intensity >
// 0) is checked once per pixel; when false (and no buffer diagnostic view 6-8
// is active) the extract returns a constant zero texel and the composite's
// own MasterActive fast-path skips the chain fetches as well.
// ---------------------------------------------------------------------------
float4 EFX_Bloom_ExtractPS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    float4 EFX_FW0 = EFX_Kernel_Texel(0);
    float4 EFX_FW2 = EFX_Kernel_Texel(2);
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_Bloom_FrameCount);
    const int debugMode = EFX_Kernel_Debug(EFX_Bloom_Debug, EFX_FWActive, (int)EFX_FW2.a);
    if (!EFX_Bloom_MasterActive() && !(debugMode >= 6 && debugMode <= 8))
        return float4(0.0, 0.0, 0.0, 1.0);
    return float4(EFX_Bloom_Extract(EFX_SampleColor(uv).rgb), 1.0);
}

// ---------------------------------------------------------------------------
// Pass 6: composite. Implementation bloom recombination, one shared blending
// pass, the shared depth gate (through its pre-sampled-depth form: the chain
// gather and the gate share one depth fetch), the shared Debanding & Dithering
// stage and the shared debug compositor. The former shared diffusion/halation
// gathers moved to the dedicated EchelonFX_Diffusion.fx effect (order it
// after this effect).
//
// Temporal Accumulation Opportunity: the separable chain produces per-frame
// noise at the wide scales. A future temporal pass on the wide-scale buffer
// (reprojected through motion vectors with a luminance-clamped history)
// would eliminate visible 'boiling' on wide bloom. Requires: one RGBA16F
// history texture and one additional pass.
// ---------------------------------------------------------------------------
float4 EFX_Bloom_CompositePS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    float4 src = EFX_SampleColor(uv);
    float4 EFX_FW0 = EFX_Kernel_Texel(0);
    float4 EFX_FW2 = EFX_Kernel_Texel(2);
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_Bloom_FrameCount);
    const EFX_DepthState depthState = EFX_Kernel_DepthState(EFX_Bloom_OverrideDepth, EFX_Bloom_DepthLayer, EFX_Bloom_DepthNear, EFX_Bloom_DepthFar, EFX_Bloom_DepthCull, EFX_Bloom_DepthAvailable, EFX_FWActive, EFX_FW0, EFX_Kernel_Texel(1));
    const int blendMode = EFX_Kernel_PickI(EFX_Bloom_OverrideBlend, EFX_Bloom_Blend, EFX_FWActive, (int)EFX_FW2.x, EFX_KERNEL_BLEND_MODE);
    const float opacity = EFX_Kernel_PickF(EFX_Bloom_OverrideBlend, EFX_Bloom_Opacity, EFX_FWActive, EFX_FW2.y, EFX_KERNEL_OPACITY);
    const int quality = EFX_Kernel_Quality(EFX_Bloom_Quality, EFX_FWActive, (int)EFX_FW2.z, EFX_KERNEL_QUALITY);
    int debugMode = EFX_Kernel_Debug(EFX_Bloom_Debug, EFX_FWActive, (int)EFX_FW2.a);
    // Screenshot guard (the shared EFX_DebugOutput contract applied to this
    // effect's own early-return diagnostic paths): while ReShade captures a
    // screenshot, every diagnostic view (2 and above) collapses to Normal for
    // this frame, so no diagnostic can leak into a screenshot through the
    // effect-specific early returns or the shared DD previews. The fetch runs
    // only while a diagnostic view is selected (the composite path pays
    // nothing); with the framework inactive the guard is inert.
    if (debugMode >= 2 && EFX_FWActive && EFX_Kernel_Texel(9).w > 0.5)
        debugMode = 0;
    // Pooled control-texel fetches: texels 4/5 (the global Debanding &
    // Dithering pair) and texels 10/11 (the global Film Grain pair) are
    // consumed only by their override paths - EFX_Kernel_FilmGrainDelta
    // returns exactly 0.0.xxx while Override Film Grain is off (or an
    // effect-specific diagnostic view is selected) and the DD stage only runs
    // while Override DD is enabled or a shared DD diagnostic view is selected
    // - so their fetches fold into those conditions (bit-identical: the
    // states the skipped fetches would have resolved are never consumed).
    const bool ddNeeded = EFX_Bloom_OverrideDD || (debugMode >= 9 && debugMode <= 11);
    const bool grainNeeded = EFX_Bloom_OverrideGrain && debugMode < 6;
    float4 EFX_FW4 = ddNeeded ? EFX_Kernel_Texel(4) : float4(0.0, 0.0, 0.0, 0.0);
    float4 EFX_FW5 = ddNeeded ? EFX_Kernel_Texel(5) : float4(0.0, 0.0, 0.0, 0.0);
    float4 EFX_FW10 = grainNeeded ? EFX_Kernel_Texel(10) : float4(0.0, 0.0, 0.0, 0.0);
    float4 EFX_FW11 = grainNeeded ? EFX_Kernel_Texel(11) : float4(0.0, 0.0, 0.0, 0.0);
    const EFX_GrainState grainState = EFX_Kernel_GrainState(EFX_Bloom_OverrideGrain, EFX_Bloom_Grain, EFX_Bloom_GrainAmount, EFX_Bloom_GrainSize,
                                                            EFX_Bloom_GrainAnchor, EFX_Bloom_GrainShadowReach, EFX_Bloom_GrainHighlightReach,
                                                            EFX_Bloom_GrainDecorrelation, EFX_FWActive, EFX_FW10, EFX_FW11);
    const EFX_DebandDitherState ddState = EFX_Kernel_DebandDitherState(EFX_Bloom_OverrideDD, EFX_Bloom_DebandMode, EFX_Bloom_DebandStrength, EFX_Bloom_DebandThreshold, EFX_Bloom_DebandSampling, EFX_Bloom_DitherMode, EFX_Bloom_DitherStrength, EFX_Bloom_OutputBitDepth, EFX_FWActive, EFX_FW4, EFX_FW5, (int)EFX_FW2.z);

    // Pass-through fast path: with the master Strength or Intensity at zero
    // the composite output is exactly the untouched source, so the buffer
    // fetches are skipped. The buffer diagnostics 6-8 keep their full
    // computation; the shared debug views and the Debanding and Dithering
    // diagnostics stay available through the shared contract.
    // Early-Bypass: present — Strength=0 (or Intensity=0) skips both BlurTex
    // and ExtractTex fetches, the chain depth fetch and the contribution
    // math (bit-identical fast path to the source through the composite-masked
    // contract; debug 6-8 keep their full computation through the exemption).
    if (!EFX_Bloom_MasterActive() && !(debugMode >= 6 && debugMode <= 8))
    {
        float4 finalColor = EFX_CompositeMasked(src, src, blendMode, opacity, 0.0, 0.0.xxx);
        // Strength-0 bypass: this path is still the effect's live composite
        // output. With Override Debanding & Dithering enabled the local
        // systems apply across this effect's (pass-through) output; with the
        // override OFF the effect inherits the framework's full-screen
        // DebandDither pass - it has already covered the frame exactly once
        // before any EchelonFX effect runs, so the composite passes through
        // untouched here and only the shared diagnostic views 9-11 keep their
        // on-demand preview (the shared settings are never applied a second time).
        if (EFX_Bloom_OverrideDD || (debugMode >= 9 && debugMode <= 11))
            finalColor = EFX_Kernel_DebandDither(finalColor, uv, pos.xy, ddState, debugMode, 9);
        return EFX_DebugOutput(src, src, finalColor, debugMode, 0.0.xxx, uv, EFX_FWActive,
                               depthState.layer, depthState.nearBound, depthState.farBound,
                               depthState.cull, depthState.usable);
    }

    // One depth fetch shared by the composite depth gate (the chain gather
    // no longer consumes depth - per-tap depth-edge rejection and the in-chain
    // depth gate were removed with the depth-mask / focus machinery). The
    // gate previously re-fetched the same texel through its uv form.
    // gateNeedsDepth carries the positive-baseline term: the pre-sampled-depth
    // gate floors its near boundary at the framework baseline, so Full Screen
    // consumes d whenever a baseline is published (the DepthGateD caller-side
    // obligation) - omitting the term suppressed the whole effect under the
    // framework's shipped 80 percent baseline.
    const bool gateNeedsDepth = depthState.usable && (depthState.layer > 0 || depthState.baseline > 0.0);
    const float chainDepth = gateNeedsDepth ? EFX_SampleDepth(uv) : 0.0;

    // BlurTex (bloomA) feeds the Multi-Scale/Orton/HDR recombination only:
    // Dual-Filter (the only recombination that never consumes bloomA) skips
    // the fetch. The master-off fast path above returns before this point.
    float3 bloomA = 0.0.xxx;
    if (EFX_Bloom_Implementation != 1)
        bloomA = tex2Dlod(EFX_Bloom_BlurSampler, float4(EFX_ClampUV(uv), 0.0, 0.0)).rgb;
    float3 bloomB = tex2Dlod(EFX_Bloom_ExtractSampler, float4(EFX_ClampUV(uv), 0.0, 0.0)).rgb;
    float3 bloom;

    if (EFX_Bloom_Implementation == 1)
    {
        // Dual-Filter Bloom: the up-chain finished in ExtractTex (bloomB).
        // The coarse level in BlurTex is not consumed by this recombination
        // (the bloomA fetch above is skipped).
        bloom = bloomB;
    }
    else if (EFX_Bloom_Implementation == 2)
    {
        // Orton Glow: threshold-free photographic effect. The wide/tight glow
        // balance uses the fixed curve-mean constant (1.0). The screen
        // algebra is an SDR [0,1] operator: on extended-range buffers the
        // exact form 1-(1-src)(1-screened) reduces to src + (1-src)*screened,
        // whose (1-src) factor turns NEGATIVE above white (scRGB inverse
        // range) and clamped the Orton contribution to exactly 0 on the very
        // highlights the effect exists to glow - while the other
        // implementations bloom them. The preserve operand folds onto
        // saturate(src) with the above-white excess passed through
        // untouched: the excess is already at or beyond the screen
        // operator's ceiling, so the glow term now matches the other
        // implementations' energy there (bit-identical below white).
        float wideMix = saturate(0.35 + 0.3 * 1.0);
        float3 wide = lerp(bloomA, bloomB, wideMix);
        // The screen operator is an SDR [0,1] algebra on BOTH operands: the
        // preserve side folds onto saturate(src) above; the glow side folds
        // onto saturate(wide) here. The former unclamped form let the
        // bright-pass's inverse-Reinhard expansion push `wide` past 1 (the
        // shipped ceiling puts bloomA/B at ~12 on white cores), where
        // 1-(1-wide)^2 folds back DOWN (screened goes negative at wide >= 2)
        // and 1-(1-src)(1-screened) collapsed to <= src - the Orton
        // contribution died to exactly 0 on the halo ring around every
        // bright core while surviving on the wide < 2 mid field (the same
        // failure class the src-operand fix below documents, on the operand
        // it did not cover). saturate is bit-identical below wide = 1, so
        // every in-domain configuration renders exactly as before; above it
        // the glow now saturates at the screen operator's own ceiling
        // (screened = 1, the maximal legitimate contribution) instead of
        // inverting away.
        float3 wideClamped = saturate(wide);
        float3 screened = 1.0 - (1.0 - wideClamped) * (1.0 - wideClamped);
        float3 srcClamped = saturate(src.rgb);
        float3 orton = max(srcClamped, 1.0 - (1.0 - srcClamped) * (1.0 - screened));
        bloom = max(orton - srcClamped, 0.0.xxx);
    }
    else if (EFX_Bloom_Implementation == 0 || EFX_Bloom_Implementation == 3)
    {
        // Multi-Scale Bloom (0) / HDR Highlight Bloom (3): Gaussian
        // bloom-curve mix of the two pooled scales and the third-scale
        // reconstruction (its own half-resolution pass; see
        // EFX_Bloom_Scale3PS).
        // The mix is evaluated in the numerically stable factored form: the
        // raw Gaussian weights underflow for narrow spreads (spread 0.05 at
        // center 0.5 gives exp(-50) ~ 1.9e-22 per weight), and normalizing by
        // max(sum, EFX_EPSILON) then collapsed the valid mix toward black
        // because the epsilon floor mis-fires far above the true in-domain
        // weight sum. Factoring the nearest curve's weight out of the ratio
        // (subtract the smallest squared distance before exponentiating)
        // leaves the identical convex combination exactly representable: the
        // nearest scale always has weight exactly 1, so the denominator is
        // >= 1 and no epsilon guard is needed. Bit-identical to the raw form
        // whenever the center sits exactly on a scale (mean 0/1/2, including
        // the shipped default 1.0). The mean/spread constants (1.0 / 0.45)
        // are the shipped defaults (CurveSpread was re-exposed as the
        // Bloom Curve Spread control above; CurveMean stays retired - every
        // implementation centers at 1.0 except impl 3's pinned 0.75).
        // HDR Highlight Bloom centers its Gaussian mix at 0.75 (the
        // highlight-biased scale weighting); every other implementation
        // centers at 1.0 (the neutral curve through scale B). The
        // max(1.0 - 0.25, 0.0) spelling is the pinned regression form of
        // the 0.75 constant.
        float mean = (EFX_Bloom_Implementation == 3) ? max(1.0 - 0.25, 0.0) : 1.0;
        float spread = EFX_Bloom_CurveSpread;
        float spreadSq = 2.0 * max(spread * spread, 1.0e-6);
        float d0 = mean * mean;
        float d1 = (1.0 - mean) * (1.0 - mean);
        float d2 = (2.0 - mean) * (2.0 - mean);
        float dMin = min(d0, min(d1, d2));
        float w0 = exp(-(d0 - dMin) / spreadSq);
        float w1 = exp(-(d1 - dMin) / spreadSq);
        float w2 = exp(-(d2 - dMin) / spreadSq);
        // Hoist the per-pixel uniform-derived Blur magnitude once: the ternary
        // test and the lerp weight both read it, and the FX compiler does not
        // reliably CSE saturate(uniform) calls across a conditional branch.
        // Bit-identical to the prior double-call form (the value is a uniform
        // constant per draw).
        const float blurAmount = EFX_Bloom_BlurAmount();
        float3 scale3 = (blurAmount > 0.0)
            ? lerp(bloomA, tex2Dlod(EFX_Bloom_Scale3Sampler, float4(EFX_ClampUV(uv), 0.0, 0.0)).rgb, blurAmount)
            : bloomA;
        bloom = (bloomA * w0 + bloomB * w1 + scale3 * w2) / (w0 + w1 + w2);
        if (EFX_Bloom_Implementation == 3)
        {
            // HDR Highlight Bloom: ACES-Fit tonemap on the bloom layer
            // (the SOTA Narkowicz compact ACES approximation, replacing the
            // extended-Reinhard form). ACES-Fit preserves chromaticity
            // better than Reinhard in the highlight rolloff (the Reinhard
            // form desaturates the rolloff because its scalar multiplier
            // applies uniformly across all channels, while the ACES-Fit's
            // per-channel rational curve keeps the chroma ratio intact as
            // the highlight rolls off) and produces a more filmic shoulder
            // that prevents the bright bloom cores from clipping while
            // preserving their hue. The white point is the highlight
            // expansion ceiling (the documented pairing with the upstream
            // bright-pass expansion).
            // SOTA: the per-channel ACES rational is applied directly to the
            // bloom color (preserving per-channel hue ratios naturally -
            // the former scalar luma form applied a single multiplier to all
            // channels, which desaturated the highlight rolloff slightly).
            // The per-channel form is the documented ACES Output Transform
            // shape (each channel compressed independently through the
            // rational); the scalar form was a perceptual compromise that
            // over-preserved chroma in the deep rolloff. The per-channel
            // form is the SOTA shape - the rolloff matches the ACES
            // reference's hue behavior in the shoulder.
            // SOTA: when the linear-light pre-conversion is active (the HDR
            // impl above), the tonemapped output is converted back to the
            // display domain (sRGB gamma for LDR, identity for scRGB/HDR10)
            // so the composite contribution matches the source's display
            // encoding - the round-trip closes the linear-optics loop. The
            // conversion is a no-op on scRGB / HDR10 (already linear).
            float wp = max(EFX_Bloom_MaxBrightness, 1.0);
            float3 xn = max(bloom, 0.0) / wp;
            // Narkowicz compact ACES fit per channel: x*(2.51x+0.03) / (x*(2.43x+0.59)+0.14).
            // Saturating at x=1 -> ~1.0, soft shoulder above mid-white.
            float3 yn = (xn * (2.51 * xn + 0.03)) / max(xn * (2.43 * xn + 0.59) + 0.14, EFX_EPSILON.xxx);
            bloom = saturate(yn) * wp;
            // Close the linear-optics round-trip: the extract stage
            // converted to linear (EFX_ToLinearHDR) for impl 3; the
            // composite's tonemapped output goes back to the display
            // domain so the additive composite with the source stays in
            // the source's encoding. The conversion is identity on
            // scRGB/HDR10 back buffers.
            bloom = EFX_FromLinearHDR(bloom);
        }
    }
    else
    {
        // Out-of-contract stored values (ReShade clamps UI selections, not
        // preset files): the bypass form keeps every path definitely assigned.
        bloom = 0.0.xxx;
    }

    // Scene-adaptive intensity (the scene-adaptive bloom lineage):
    // scales the bloom contribution by the local source luminance so brighter
    // areas get proportionally more bloom. 0 (the default) is bit-identical
    // (sceneScale = 1.0). The luma is saturated: on extended-range (scRGB /
    // HDR10) pipelines unsaturated luma extrapolated past the documented
    // "full" settings (the saturation term could even invert chroma past its
    // monochrome target) - saturation caps both terms at the full-bright
    // point, exactly the SDR contract the lineage defines.
    float sceneLuma = saturate(EFX_Luma(src.rgb));

    // Outer max(0.25, ...): at SceneIntensity > 1.0 the lerp extrapolates past
    // its floored target, going negative on dark pixels (sceneLuma < 0.25) and
    // inverting the bloom contribution (subtracting instead of adding). The
    // outer floor preserves the documented "0.25 floor prevents bloom from
    // fully dying in shadows" at all slider values. Bit-identical at
    // SceneIntensity <= 1.0 (the result is already >= 0.25 there).
    float sceneScale = max(0.25, lerp(1.0, max(0.25, sceneLuma * 2.0), EFX_Bloom_SceneIntensity));
    // Scene-adaptive saturation (the scene-adaptive bloom lineage): desaturate
    // the bloom toward its own luminance in bright scenes. 0 = bit-identical.
    // The lerp factor is saturated (the same extrapolation guard the
    // intensity term applies above): an unsaturated product (Saturation 2 x
    // sceneLuma 1) extrapolated past the monochrome target and inverted the
    // bloom chroma against it.
    if (EFX_Bloom_SceneSaturation > 0.0)
        bloom = lerp(bloom, EFX_Luma(bloom).xxx, saturate(EFX_Bloom_SceneSaturation * sceneLuma));
    // Glare / Star-Burst removed (not necessary for bloom).
    float3 contribution = bloom * EFX_Bloom_Intensity * EFX_Bloom_Strength * sceneScale;
    float4 raw = float4(src.rgb + contribution, src.a);

    // Depth/effect-aware composite: one shared blending pass over the whole
    // contribution and the shared depth gate on the already-sampled chain
    // Depth. The chromatic aberration was removed; the fringeDelta
    // argument to EFX_CompositeMasked is always zero so the composite is a
    // straight blend of source + bloom contribution.
    float3 fringeDelta = 0.0.xxx;
    float region = EFX_Kernel_DepthGateD(chainDepth, depthState, 1.0);
    // Bloom-presence scoping (the suite-wide rule, centralized in
    // EFX_CompositeScoping): the presence scopes the composite REGION under
    // the artistic blend modes only - with the bloom content idle (nothing
    // clears the knee, or the master Strength bypassed the chain) the raw
    // layer equals the source, which an artistic mode would otherwise blend
    // with itself (Add doubles the untouched frame, Difference blacks it).
    // The user's opacity applies as-is: the raw layer already carries the
    // bloom's own fade through its contribution term, so the former form
    // that folded the presence into the opacity under Override Blending
    // applied the presence twice wherever both gates were active (the
    // squared-presence defect) and dimmed legitimately active bloom at
    // partial coverage.
    float bloomPresence = saturate(max(bloom.r, max(bloom.g, bloom.b)) * 4.0);
    float effectiveOpacity, effectiveRegion, grainPresence;
    EFX_CompositeScoping(blendMode, opacity, region, bloomPresence,
                         effectiveOpacity, effectiveRegion, grainPresence);
    // Grain presence: applied exactly once (the helper keys it on the blend
    // mode - under the artistic modes the composite's region term already
    // carries the presence, so the delta must not pre-scale by it again).
    float3 grainDelta = EFX_Kernel_FilmGrainDelta(EFX_Bloom_OverrideGrain, grainState, pos.xy, raw.rgb, grainPresence, EFX_Bloom_Timer * 0.001, debugMode);
    float4 finalColor = EFX_CompositeMasked(src, raw, blendMode, effectiveOpacity, effectiveRegion, fringeDelta + grainDelta);

    // Shared Debanding & Dithering stage: debanding first, dithering last,
    // applied to the composite output exactly once. The buffer diagnostics
    // 6-8 bypass it (their content never reaches the composite).
    if (debugMode < 6 || debugMode > 8)
    {
        if (EFX_Bloom_OverrideDD)
        {
            // Override ON: the LOCAL systems are scoped to the bloom presence
            // (strengths scaled by where bloom actively contributes), so the
            // local application lands exactly where the effect is active.
            EFX_DebandDitherState effectiveDD = ddState;
            effectiveDD.debandStrength *= bloomPresence;
            effectiveDD.ditherStrength *= bloomPresence;
            finalColor = EFX_Kernel_DebandDither(finalColor, uv, pos.xy, effectiveDD, debugMode, 9);
        }
        else if (debugMode >= 9 && debugMode <= 11)
        {
            // Override OFF + shared Debanding & Dithering diagnostic view: render
            // the on-demand preview of the resolved (global) systems. The global
            // application itself lives in the framework's full-screen DebandDither
            // pass, which covers the entire frame exactly once before any
            // EchelonFX effect runs - the composite passes through untouched
            // here, so the shared settings are never applied a second time.
            finalColor = EFX_Kernel_DebandDither(finalColor, uv, pos.xy, ddState, debugMode, 9);
        }
        // Override OFF, normal output: inherits the framework's full-screen
        // debanding & dithering application (no per-effect re-application).
    }

    if (debugMode == 7) return float4(saturate(bloomB * 4.0), 1.0);
    if (debugMode == 8)
    {
        // Implementation identifier: a color bar at the bottom of the screen.
        // Multi-Scale = white, Dual-Filter = amber, Orton Glow = green,
        // HDR Highlight Bloom = rose.
        float3 idColor = (EFX_Bloom_Implementation == 0) ? float3(1.0, 1.0, 1.0)
                       : (EFX_Bloom_Implementation == 1) ? float3(1.0, 0.70, 0.30)
                       : (EFX_Bloom_Implementation == 2) ? float3(0.40, 1.00, 0.50)
                       : (EFX_Bloom_Implementation == 3) ? float3(1.00, 0.50, 0.85)
                       : float3(1.0, 1.0, 1.0);
        return float4(uv.y > 0.92 ? idColor : saturate(bloom * 0.4), 1.0);
    }
    // Bright-pass diagnostic: consumed only by debug view 6 (every other
    // view returns before EFX_DebugOutput reads it), so the full extraction
    // runs only while that view is selected instead of on every composite
    // pixel.
    float3 diagnostic = (debugMode == 6) ? saturate(EFX_Bloom_Extract(src.rgb) * 2.0) : 0.0.xxx;
    return EFX_DebugOutput(src, raw, finalColor, debugMode, diagnostic, uv, EFX_FWActive,
                           depthState.layer, depthState.nearBound, depthState.farBound,
                           depthState.cull, depthState.usable);
}

technique EchelonFX_Bloom <
    enabled = false;
    ui_label = "EchelonFX | Bloom";
    ui_tooltip =
        "********************************************************\n"
        "*                                                      *\n"
        "*                  EchelonFX | Bloom                   *\n"
        "*                                                      *\n"
        "********************************************************\n"
        "\n"
        "Bloom with four implementations behind one\n"
        "shared settings contract.\n"
        "\n"
        "Multi-Scale Bloom: progressive separable\n"
        "  diffusion chain, two pooled scales + one sparse\n"
        "Dual-Filter Bloom: Kawase-style offset down/up\n"
        "  pyramid; the cheapest wide glow\n"
        "Orton Glow: threshold-free luminance-modulated\n"
        "  variable-radius blur with double-screen preserve\n"
        "HDR Highlight Bloom: multi-scale chain with a\n"
        "  forward ACES tonemap on the bloom layer\n"
        "\n"
        "Strength 0 bypasses the whole bloom chain.\n"
        "Order 'EchelonFX | Diffusion' after this effect\n"
        "for wide diffusion glow and film halation.\n"
        "\n"
        "********************************************************\n"
        "";
    ui_category_order = "Bloom\0Blending\0Film Grain\0Depth Buffer\0Debanding & Dithering\0Debug\0";
>
{
    pass Extract { VertexShader = PostProcessVS; PixelShader = EFX_Bloom_ExtractPS; RenderTarget = EFX_Bloom_ExtractTex; }
    pass BloomA1 { VertexShader = PostProcessVS; PixelShader = EFX_Bloom_Stage1PS; RenderTarget = EFX_Bloom_HorizontalTex; }
    pass BloomA2 { VertexShader = PostProcessVS; PixelShader = EFX_Bloom_Stage2PS; RenderTarget = EFX_Bloom_BlurTex; }
    pass BloomB1 { VertexShader = PostProcessVS; PixelShader = EFX_Bloom_Stage3PS; RenderTarget = EFX_Bloom_HorizontalTex; }
    pass BloomB2 { VertexShader = PostProcessVS; PixelShader = EFX_Bloom_Stage4PS; RenderTarget = EFX_Bloom_ExtractTex; }
    pass BloomScale3 { VertexShader = PostProcessVS; PixelShader = EFX_Bloom_Scale3PS; RenderTarget = EFX_Bloom_Scale3Tex; }
    pass Composite { VertexShader = PostProcessVS; PixelShader = EFX_Bloom_CompositePS; }
}
