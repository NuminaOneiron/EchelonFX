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

EchelonFX | Clarity

Enhances local midtone contrast with wide-radius luminance analysis, halo
control and edge protection.

===============================================================================*/


#include "../Core/EchelonFX_Kernel.fxh"
#include "../Core/EchelonFX_QualityScaling.fxh"
#include "../Core/EchelonFX_FilmGrain.fxh"
#include "../Core/EchelonFX_GatherKernels.fxh"

// Per-effect runtime source uniforms (the suite-wide frame-sources contract:
// each effect declares its own hidden source uniforms - ReShade merges nothing;
// bufready_depth is silently dropped on ReShade 5.0+, so EFX_Clarity_DepthAvailable is
// only the 4.x framework-off fallback - the live depth-presence verdict comes
// from the framework control texture).
uniform float EFX_Clarity_Timer < source = "timer"; hidden = true; >;
uniform int   EFX_Clarity_FrameCount < source = "framecount"; hidden = true; >;
uniform bool  EFX_Clarity_DepthAvailable < source = "bufready_depth"; hidden = true; >;
// ---------------------------------------------------------------------------
// "Clarity" group - the effect's primary group. Implementation first, Quality
// second (with the trailing Global entry resolving through the shared
// framework quality level), then the unified clarity control contract.
// ---------------------------------------------------------------------------
uniform int EFX_Clarity_Implementation < ui_category = "Clarity"; ui_label = "Implementation"; ui_type = "combo"; ui_items = "Midtone-Keyed Gather\0Octave Punch\0Blend-Curve Clarity\0"; ui_tooltip = "******************************************************************************\n*                                                                            *\n*                            EchelonFX | Clarity                             *\n*                                                                            *\n******************************************************************************\n\n* Description:                                                               *\n* Enhances local midtone contrast with wide-radius luminance analysis, halo  *\n* control and edge protection.                                               *\n\n* Implementations:                                                           *\n* 1. Midtone-Keyed Gather: Uses a wide luminance gather to add a             *\n*                          midtone-weighted detail difference.               *\n* 2. Octave Punch: Combines two detail rings four times apart with           *\n*                  radius-weighted mixing.                                   *\n* 3. Blend-Curve Clarity: Applies a soft-light luminance curve that          *\n*                         moderates contrast near tonal extremes.            *\n\n* Usage:                                                                     *\n* The Clarity Mask and Luma Base diagnostics remain available at Strength 0. *\n******************************************************************************";  ui_category_closed = 1;> = 0;
uniform int EFX_Clarity_Quality < ui_category = "Clarity"; ui_label = "Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip = "Sampling fidelity of the clarity gather: the ring taps (4/8/12/16)\ngrow with each tier and the gather spacing scales\n0.75x/1.0x/1.25x/1.5x with the same tiers (the shared radius scale).\nOctave Punch runs two rings, so its tap count doubles at every tier.\nQuality and Ultra additionally engage the cross-bilateral depth-aware\ngather (one depth fetch per ring tap): ring taps are weighted by depth\nsimilarity to the center texel so the wide halo stops bleeding across\nobject silhouettes (Performance and Balanced keep the raw color-only\ngather, the cheaper path); the depth-aware gather additionally\nrequires a positive Edge Protection to run. Global follows the shared\nquality level of the 'EchelonFX | Framework' effect. Artistic settings\nare never modified."; > = 1;
uniform float EFX_Clarity_Strength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Clarity"; ui_label = "Strength"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip = "Master mix of the whole effect: 0 leaves the image untouched for every\nimplementation (the gathers fold out entirely and the composite\nreturns the exact untouched frame in every blend mode); 1 applies the\nfull clarity response; above 1 is deliberate overdrive (the midtone\nkey and, on Octave Punch, the halo suppression keep it usable;\nBlend-Curve Clarity continues its bounded soft-light deviation with\nthe same raw scaling the additive modes apply to their deviations)."; > = 0.5;
uniform float EFX_Clarity_Intensity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Clarity"; ui_label = "Intensity"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Response shaping shared by every implementation: a direct response\nscale (0.25x at 0 to 1.75x at 1, exactly neutral at the 0.5 reference)\napplied on top of Strength, so the deviation each implementation\nresolves can be pushed or dampened without touching the gather or the\nHalo Balance curve. 0.5 is the default reference response."; > = 0.5;
uniform float EFX_Clarity_Radius < __UNIFORM_SLIDER_FLOAT1 ui_category = "Clarity"; ui_label = "Radius (Pixels)"; ui_min = 0.5; ui_max = 8.0; ui_step = 0.25; ui_tooltip = "Halo width in multiples of the base gather spacing - the clarity-scale\ncontrol. Higher values read broader, softer punch; lower values\ntighten toward local-contrast territory (keep detail-scale radii in\nthe dedicated 'EchelonFX | Local Contrast' effect). Octave Punch's\ncoarse ring sits at 4x this spacing."; > = 3.0;
uniform int EFX_Clarity_TonalHaloHeader < ui_type = "radio"; ui_category = "Clarity"; ui_label = " "; ui_text = "\nClarity : Tonal & Halo Shaping"; ui_tooltip = "Section label, not a functional control. The settings below target\ntonal range and control halo and edge response."; > = 0;

uniform float EFX_Clarity_MidtoneLow < __UNIFORM_SLIDER_FLOAT1 ui_category = "Clarity"; ui_label = "Midtone Range Low"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Low bound of the midtone key window, in luma: pixels below fade out of\nthe effect over a feather whose width is 20% of the bound (the bound\nitself is the half-opacity point, the photo-editor BlendIf\nconvention). 0 disables the low exclusion entirely."; > = 0.2;
uniform float EFX_Clarity_MidtoneHigh < __UNIFORM_SLIDER_FLOAT1 ui_category = "Clarity"; ui_label = "Midtone Range High"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "High bound of the midtone key window, in luma: pixels above fade out\nover the same 20%-of-bound feather, so highlights and sky keep their\npunch untouched. 1 disables the high exclusion entirely. A window\ncollapsed to a single point (Low = High) yields a small bounded bump -\nnever a NaN."; > = 0.8;
uniform float EFX_Clarity_HaloBalance < __UNIFORM_SLIDER_FLOAT1 ui_category = "Clarity"; ui_label = "Halo Balance"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Skews the shaped response between the darkening and brightening halo\nsides through the quintic response curve: 0 keys the curve fully to\nthe darkening side, 1 to the brightening side, 0.5 applies it\nsymmetrically (the shipped character; the mask stays exactly neutral\nat uniform areas for every setting). Neutral for the raw gather width\n- use Radius for that. Every implementation consumes the curve:\nMidtone-Keyed Gather and Blend-Curve Clarity through the single-ring\nshaped mask, and Octave Punch through the same shaped mask evaluated\non its octave-mixed band (its band-discrepancy suppression keys on the\nraw band delta and stacks on top of the curve)."; > = 0.5;
uniform float EFX_Clarity_EdgeProtection < __UNIFORM_SLIDER_FLOAT1 ui_category = "Clarity"; ui_label = "Edge Protection"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Edge-aware tap rejection in the clarity gather: taps are weighted down\nwhen their color differs from the center, so the wide halo stops\nbleeding across strong object edges and flat-area noise is not smeared\ninto the mask; at Quality and above with a usable depth buffer the\nsame control also scales the depth-similarity weighting of the\ndepth-aware gather (see Quality). 0 keeps the gather raw (and disables\nthe depth-aware gather)."; > = 0.3;

// ---------------------------------------------------------------------------
// Shared framework systems. Order: Blending -> Film Grain -> Depth Buffer ->
// Debanding & Dithering -> Debug. Each group resolves through the centralized
// EchelonFX kernel contract with its own Override toggle first; disabling an
// override inherits the framework globals, enabling it uses the local values
// (stored local values are never destroyed by switching). This effect carries
// NO Chromatic Aberration group: it is not a chromatic-aberration-capable
// effect (the Detail-family rule - fringing after the wide halo
// recombination would fringe the halos themselves, a lens-stage concern
// owned by the optics-capable effects).
// ---------------------------------------------------------------------------
uniform bool EFX_Clarity_OverrideBlend < ui_category = "Blending"; ui_category_toggle = 1; ui_label = "Override Blending Mode"; ui_tooltip = "When enabled, uses its own Blend Mode and Opacity, restricted to the\nareas or regions where this effect is active (the effect's own\nregional composition gates the blend exactly like the effect itself).\nBlending is implicitly active for this effect regardless of the\nframework's Blending settings. When disabled, the global full-screen\nBlending settings from EchelonFX_Framework.fx apply.";  ui_category_closed = 1;> = false;
uniform int EFX_Clarity_Blend < ui_category = "Blending"; ui_label = "Blend Mode"; ui_type = "combo"; ui_items = "Normal\0Add\0Screen\0Multiply\0Overlay\0Soft Light\0Hard Light\0Difference\0Lighten\0Darken\0Color Dodge\0Color Burn\0Exclusion\0Hue\0Saturation\0Color\0Luminosity\0Linear Burn\0Linear Dodge\0Vivid Light\0Linear Light\0Pin Light\0Hard Mix\0"; ui_tooltip = "Composite method for the clarity result: Normal composites the result\nthrough the effect's own regional composition; Add through Darken are\nthe classic per-channel blends; Color Dodge through Hard Mix extend\nthe set with the Photoshop-style separable equations and the W3C\nnon-separable Hue/Saturation/Color/Luminosity modes."; > = 0;
uniform float EFX_Clarity_Opacity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Blending"; ui_label = "Opacity"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Final mix between the game image and the composited clarity result."; > = 1.0;

uniform bool EFX_Clarity_OverrideGrain <
    ui_category = "Film Grain";
    ui_category_toggle = 1;
    ui_label = "Override Film Grain";
    ui_tooltip = "When enabled, this effect applies its own film grain (the settings\nbelow) restricted to the areas or regions where this effect is active,\nlayered on top of the framework's global full-screen grain pass. When\ndisabled, no local grain is applied here and the frame inherits the\nframework's global Film Grain settings.";
 ui_category_closed = 1;> = false;
uniform int EFX_Clarity_Grain <
    ui_category = "Film Grain";
    ui_label = "Implementation";
    ui_type = "combo";
    ui_items = "None\0Emulsion\0Digital Sensor\0Energy Conservative\0Rotated Perlin\0Gaussian Multiplicative\0Density Perlin\0Quantized Halide\0Simplex Gradient\0Correlated Grain\0";
    ui_tooltip = "LOCAL grain synthesis method, only active when Override Film Grain is\nenabled - the same synthesis methods the framework's Film Grain\nImplementation selector offers (Emulsion value-noise cells, Digital\nSensor gaussians, Energy Conservative white noise, Rotated Perlin\nfields, Gaussian Multiplicative gain, Density Perlin, Quantized\nHalide, Simplex Gradient).";
> = 0;
uniform float EFX_Clarity_GrainAmount < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Film Grain Amount"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "LOCAL override of the framework's Film Grain Amount - only active when\nOverride Film Grain is enabled. Strength of the grain (0 bypasses\nbefore any noise evaluation)."; > = 0.0;
uniform float EFX_Clarity_GrainSize < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Film Grain Size"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.05; ui_tooltip = "LOCAL override of the framework's Film Grain Size - only active when\nOverride Film Grain is enabled. Grain cell size in pixels."; > = 1.0;
uniform float EFX_Clarity_GrainAnchor < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Anchor"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "LOCAL override of the framework's Grain Anchor - only active when\nOverride Film Grain is enabled. The luminance the grain response is\ncentered on."; > = 0.18;
uniform float EFX_Clarity_GrainShadowReach < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Shadow Reach"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "LOCAL override of the framework's Grain Shadow Reach - only active\nwhen Override Film Grain is enabled. How far below the anchor the\ngrain response fades out."; > = 0.18;
uniform float EFX_Clarity_GrainHighlightReach < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Highlight Reach"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "LOCAL override of the framework's Grain Highlight Reach - only active\nwhen Override Film Grain is enabled. How far above the anchor the\ngrain response fades out."; > = 0.5;
uniform float EFX_Clarity_GrainDecorrelation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Color Decorrelation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "LOCAL override of the framework's Grain Color Decorrelation - only\nactive when Override Film Grain is enabled. Mix between monochrome\ngrain and independent per-channel dye-layer grain."; > = 0.0;

uniform bool  EFX_Clarity_OverrideDepth < ui_category = "Depth Buffer"; ui_category_toggle = 1; ui_label = "Override Depth Buffer"; ui_tooltip = "When enabled, uses its own Depth Buffer settings, scoped by the effect\npresence factor. Depth is implicitly active for this effect. When\ndisabled, the global full-screen settings from EchelonFX_Framework.fx\napply.";  ui_category_closed = 1;> = false;
uniform int   EFX_Clarity_DepthLayer < ui_category = "Depth Buffer"; ui_label = "Depth Range"; ui_type = "combo"; ui_items = "Full Screen\0Foreground\0Midground\0Background\0Midground + Background\0Custom Range\0"; ui_tooltip = "Limits where the effect renders, in ReShade normalized linearized\ndepth."; > = 0;
uniform float EFX_Clarity_DepthNear < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Near Depth Layer"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip = "Near culling point for the Custom Range preset."; > = 0.0;
uniform float EFX_Clarity_DepthFar < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Far Depth Layer"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip = "Far culling point for the Custom Range preset."; > = 1.0;
uniform float EFX_Clarity_DepthCull < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Culling Softness"; ui_min = 0.0; ui_max = 0.25; ui_step = 0.005; ui_tooltip = "Width of the smooth transition at both culling points."; > = 0.02;

// ---------------------------------------------------------------------------
// Debanding & Dithering group - the per-effect counterpart of the
// framework globals, applied to this effect's composite output through the
// shared kernel stage (Override toggle first; inherits the framework globals
// while OFF; stored values survive switching in either direction).
// ---------------------------------------------------------------------------
uniform bool EFX_Clarity_OverrideDD < ui_category = "Debanding & Dithering"; ui_category_toggle = 1; ui_label = "Override Debanding & Dithering"; ui_tooltip = "When enabled, uses its own Debanding & Dithering settings, restricted\nto the areas or regions where this effect is active (outside the\nregion the stage passes the composite through untouched). DD is\nimplicitly active for this effect (the local modes apply even if the\nframework's modes are Off). When disabled, the global full-screen\nsettings from EchelonFX_Framework.fx apply.";  ui_category_closed = 1;> = false;
uniform int EFX_Clarity_DebandMode < ui_category = "Debanding & Dithering"; ui_label = "Debanding System"; ui_type = "combo"; ui_items = "Off\0Standard\0Advanced\0"; ui_tooltip = "Per-effect counterpart of the framework's 'Debanding system' selector,\napplied to this effect's composite output only while 'Override\nDebanding & Dithering' is enabled. Off costs nothing; Standard runs\none neighborhood pass at the resolved sampling quality; Advanced runs\ntwo passes, the second at a doubled radius, for wider banding steps.\nThe acceptance threshold is bit-depth aware, edges and detail above\nthe threshold are preserved, and the stage is skipped entirely while\nboth systems are Off."; > = 0;
uniform float EFX_Clarity_DebandStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Debanding Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Per-effect counterpart of the framework's 'Debanding strength' slider:\nhow far threshold-accepted neighborhood evidence may pull this\neffect's output toward the local average. Applies only while 'Override\nDebanding & Dithering' is enabled."; > = 0.75;
uniform float EFX_Clarity_DebandThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Banding Detection Threshold"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.05; ui_tooltip = "Per-effect counterpart of the framework's 'Banding detection\nthreshold' slider, in LSB units of the resolved output bit depth:\nsamples within this distance count as banding evidence, anything\nbeyond is preserved as detail. Applies only while 'Override Debanding\n& Dithering' is enabled."; > = 1.0;
uniform int EFX_Clarity_DebandSampling < ui_category = "Debanding & Dithering"; ui_label = "Sampling Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip = "Per-effect counterpart of the framework's 'Sampling quality' selector:\nPerformance and Balanced sample 4 taps in one iteration, Quality and\nUltra run two iterations (8 taps) with Ultra fading acceptance\nsmoothly. Global follows the shared quality level of the 'EchelonFX |\nFramework' effect. Applies only while 'Override Debanding & Dithering'\nis enabled."; > = 4;
uniform int EFX_Clarity_DitherMode < ui_category = "Debanding & Dithering"; ui_label = "Dithering System"; ui_type = "combo"; ui_items = "Off\0Ordered\0Blue Noise\0"; ui_tooltip = "Per-effect counterpart of the framework's 'Dithering system' selector,\napplied to this effect's composite output after debanding: Off,\nOrdered (deterministic 8x8 Bayer) or Blue Noise (the framework-shared\noriginal high-pass-ranked dither tile, point-sampled and tiled). Both\nare temporally stable and bounded to half an LSB of the resolved\noutput bit depth. Applies only while 'Override Debanding & Dithering'\nis enabled."; > = 0;
uniform float EFX_Clarity_DitherStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Dithering Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Per-effect counterpart of the framework's 'Dithering strength' slider:\n1.0 is the classic full-scale dither (+/- 0.5 LSB of the resolved\noutput bit depth). Applies only while 'Override Debanding & Dithering'\nis enabled."; > = 1.0;
uniform int EFX_Clarity_OutputBitDepth < ui_category = "Debanding & Dithering"; ui_label = "Output Bit Depth"; ui_type = "combo"; ui_items = "Auto\06-bit\08-bit\010-bit\016-bit\0"; ui_tooltip = "Per-effect counterpart of the framework's 'Output bit depth' selector:\nAuto follows ReShade's runtime back-buffer format (reported\nback-buffer depth, 10 bits on the HDR10 encodings, half an FP16\nmantissa step on scRGB); the manual entries override the detection.\nApplies only while 'Override Debanding & Dithering' is enabled."; > = 0;

uniform int EFX_Clarity_Debug < ui_category = "Debug"; ui_label = "Debug View"; ui_type = "combo"; ui_items = "Normal\0Split Screen A/B\0Raw Effect\0Absolute Difference\0Signed Contribution\0Depth Buffer\0Clarity Mask\0Luma Base\0Implementation Identifier\0Banding Detection\0Debanding Contribution\0Dithering Signal\0"; ui_tooltip = "Diagnostic views; 0-5 are the shared EchelonFX debug views (Normal,\nSplit Screen A/B against the framework-captured pristine frame, Raw\nEffect, Absolute Difference, Signed Contribution and the Depth Buffer\nlayer view - views 3 and 4 fold in the blending and depth-range\ncontributions). 6 shows the midtone-keyed clarity mask (the shaped\nresponse before Strength; Octave Punch shows the same shaped mask over\nits octave-mixed band), 7 the wide luma base the gather produced\n(Octave Punch shows the octave-mixed band), so the stage stays tunable\nat any dial setting; both stay live while Strength is 0. 8 identifies\nthe active implementation by a color bar at the bottom of the screen\n(gray = bypassed at Strength 0, white = Midtone-Keyed Gather, cyan =\nOctave Punch, amber = Blend-Curve Clarity). Views 9-11 show the shared\nDebanding & Dithering diagnostics: 9 Banding Detection, 10 Debanding\nContribution and 11 Dithering Signal. Debug views never modify\nsettings or the non-debug rendering path.";  ui_category_closed = 1;> = 0;

// ---------------------------------------------------------------------------
// Shared helpers (file-local implementation support; the wide gather itself
// resolves through the folded Common-core ring helper bound to this effect's
// Edge Protection, so the tiers can never drift apart from the other Detail
// effects' kernels).
// ---------------------------------------------------------------------------

// Feathered midtone key window: the photo-editor BlendIf model where each
// bound is the half-opacity point of a feather whose width is 20% of the
// bound (the clarity control reference's +-20% feather). Both boundary forms
// skip exactly (Low 0 lifts the low exclusion, High 1 lifts the high
// exclusion) and the window
// is order-normalized so hand-edited presets can never reverse the ramps.
// Both ramps are also EDGE-ORDERED: hand-edited presets can push a bound so
// close to its skip value that the raw 20%-of-bound feather would collapse
// or invert (High 0 puts the raw ramp at smoothstep(1e-4, 0.0) - reversed
// edges, undefined per the HLSL smoothstep spec), so the upper edge is
// floored just above the lower one. A window collapsed to a point yields a
// small bounded bump (the two ramps multiply), never a NaN and never an
// implementation-defined value.
float EFX_Clarity_MidKey(float luma)
{
    float lo = min(EFX_Clarity_MidtoneLow, EFX_Clarity_MidtoneHigh);
    float hi = max(EFX_Clarity_MidtoneLow, EFX_Clarity_MidtoneHigh);
    float lowEdge0 = max(lo - 0.2 * lo, 1.0e-4);
    float lowEdge1 = max(lo + 0.2 * lo, lowEdge0 + 1.0e-6);
    float lowMask = (lo <= 0.0) ? 1.0 : smoothstep(lowEdge0, lowEdge1, luma);
    float highEdge0 = max(hi - 0.2 * hi, 1.0e-4);
    float highEdge1 = max(min(hi + 0.2 * hi, 1.0), highEdge0 + 1.0e-6);
    float highMask = (hi >= 1.0) ? 1.0 : 1.0 - smoothstep(highEdge0, highEdge1, luma);
    return saturate(lowMask * highMask);
}

// Quintic smoothstep response curve (the polynomial form - never a pow on a
// possibly-negative base): exact-neutral at 0.5 (the mask's uniform-area
// value), so the Halo Balance skew can never break the uniform-area
// neutrality.
float EFX_Clarity_Quintic(float x)
{
    return x * x * x * (x * (x * 6.0 - 15.0) + 10.0);
}

// Shaped clarity mask: the clarity control reference's carrier form
// (luma + (1 - wide luma)) / 2, exact-neutral at 0.5 wherever the pixel
// equals its wide local average,
// skewed by the Halo Balance dial through the quintic curve (0 keys the
// curve to the darkening side, 1 to the brightening side, 0.5 applies it
// symmetrically). Saturate keeps the carrier in [0, 1] for extended-range
// inputs so the curve and the soft-light consumer stay in their domains.
float EFX_Clarity_ShapedMask(float lumaC, float bandLuma)
{
    float s = saturate((lumaC + (1.0 - bandLuma)) * 0.5);
    float curve = EFX_Clarity_Quintic(s);
    float darkWeight = saturate(1.0 - EFX_Clarity_HaloBalance);
    float lightWeight = saturate(EFX_Clarity_HaloBalance);
    return (s < 0.5) ? lerp(s, curve, darkWeight) : lerp(s, curve, lightWeight);
}

// Scalar soft-light (the W3C pegged form, the scalar case of the shared
// EFX_Blend mode-5 equation): exact identity at blend 0.5, darkens below and
// brightens above with a response that saturates toward the extremes - the
// nonlinear blend-curve character. (The parameters avoid 'base', a reserved
// word in the HLSL grammar the in-game D3D compiler enforces.)
float EFX_Clarity_SoftLight(float baseLuma, float blendMask)
{
    float b = saturate(baseLuma);
    float e = saturate(blendMask);
    float low = b - (1.0 - 2.0 * e) * b * (1.0 - b);
    float high = b + (2.0 * e - 1.0) * (sqrt(max(b, 0.0)) - b);
    return lerp(low, high, step(0.5, e));
}

// Chroma-preserving recomposition: the clarity math runs on luminance only,
// so the original chroma ratio is restored after the luma response (the
// guarded clarity form). Pure-black pixels (undefined chroma ratio) pass
// through untouched by construction - the branch is uniform-coherent per
// pixel and keeps zero-luma pixels exactly black instead of 0/0. The gain
// bound caps the recomposition multiplier at 64x: above every ratio an
// in-contract SDR pixel can produce (the largest channel/luma ratio of a
// [0,1] color is the BT.709 pure-blue form, 1/0.0722 = 13.85, and the
// clarity response's own overdrive stays well below the additional 4.6x
// factor 64 accommodates), while an extended-range buffer's near-zero-luma
// pixel with large opposing-sign channels - whose unbounded ratio would
// blow the recomposition far past the response's own envelope - is clamped
// to the same bounded gain (the extended-range guard the sibling Detail
// recompositions carry in their own documented forms).
float3 EFX_Clarity_Compose(float3 srcColor, float lumaC, float outLuma)
{
    if (lumaC <= EFX_EPSILON) return srcColor;
    // Two-sided gain clamp: the 64.0 ceiling guards the extended-range blowout
    // the sibling recompositions bound the same way, and the 0.0 floor keeps a
    // response that drives outLuma negative (reachable at in-range settings -
    // e.g. MidtoneLow 0 against a bright band) from INVERTING the pixel: the

    // negative gain (inverted color on FP16, black-crush on UNORM), violating
    // the technique's headline contract (luma-only math, the original chroma
    // restored - colors never shift, and certainly never invert). Floored at 0
    // the pixel goes to black, the truthful luma-only answer.
    float gain = clamp(outLuma / lumaC, 0.0, 64.0);
    return srcColor * gain;
}

// ---------------------------------------------------------------------------
// Composite. The single full-screen pass: the wide clarity gather(s) run
// here (no private textures, no extra passes - the Diffusion
// gather-on-the-fly pattern), then the implementation response, one shared
// blending pass, the shared depth gate (through its pre-sampled-depth form
// with the baseline-aware fetch predicate) and the shared Debanding &
// Dithering stage. No clarity contribution is ever processed twice.
// ---------------------------------------------------------------------------
float4 EFX_Clarity_Pixel(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    float4 src = EFX_SampleColor(uv);
    float4 EFX_FW0 = EFX_Kernel_Texel(0);
    float4 EFX_FW1 = EFX_Kernel_Texel(1);
    float4 EFX_FW2 = EFX_Kernel_Texel(2);
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_Clarity_FrameCount);
    const EFX_DepthState depthState = EFX_Kernel_DepthState(EFX_Clarity_OverrideDepth, EFX_Clarity_DepthLayer, EFX_Clarity_DepthNear, EFX_Clarity_DepthFar, EFX_Clarity_DepthCull, EFX_Clarity_DepthAvailable, EFX_FWActive, EFX_FW0, EFX_FW1);
    const int blendMode = EFX_Kernel_PickI(EFX_Clarity_OverrideBlend, EFX_Clarity_Blend, EFX_FWActive, (int)EFX_FW2.x, EFX_KERNEL_BLEND_MODE);
    const float opacity = EFX_Kernel_PickF(EFX_Clarity_OverrideBlend, EFX_Clarity_Opacity, EFX_FWActive, EFX_FW2.y, EFX_KERNEL_OPACITY);
    const int quality = EFX_Kernel_Quality(EFX_Clarity_Quality, EFX_FWActive, (int)EFX_FW2.z, EFX_KERNEL_QUALITY);
    int debugMode = EFX_Kernel_Debug(EFX_Clarity_Debug, EFX_FWActive, (int)EFX_FW2.a);
    // Screenshot guard (the shared EFX_DebugOutput contract applied to this
    // effect's own early-return diagnostic paths): while ReShade captures a
    // screenshot, every diagnostic view (2 and above) collapses to Normal for
    // this frame, so no diagnostic can leak into a screenshot through the
    // effect-specific early returns or the shared DD previews. The fetch runs
    // only while a diagnostic view is selected (the composite path pays
    // nothing); with the framework inactive the guard is inert.
    if (debugMode >= 2 && EFX_FWActive && EFX_Kernel_Texel(9).w > 0.5)
        debugMode = 0;
    // Pooled Debanding & Dithering control-texel fetches (the Sharpening
    // composite's form): texels 4/5 are consumed only while Override DD is
    // enabled or a shared DD diagnostic view is selected, so their fetches
    // fold into that condition - the default configuration skips two control
    // fetches per pixel (bit-identical: the state the skipped fetches would
    // resolve is never consumed).
    const bool ddNeeded = EFX_Clarity_OverrideDD || (debugMode >= 9 && debugMode <= 11);
    float4 EFX_FW4 = ddNeeded ? EFX_Kernel_Texel(4) : float4(0.0, 0.0, 0.0, 0.0);
    float4 EFX_FW5 = ddNeeded ? EFX_Kernel_Texel(5) : float4(0.0, 0.0, 0.0, 0.0);
    const EFX_DebandDitherState ddState = EFX_Kernel_DebandDitherState(EFX_Clarity_OverrideDD, EFX_Clarity_DebandMode, EFX_Clarity_DebandStrength, EFX_Clarity_DebandThreshold, EFX_Clarity_DebandSampling, EFX_Clarity_DitherMode, EFX_Clarity_DitherStrength, EFX_Clarity_OutputBitDepth, EFX_FWActive, EFX_FW4, EFX_FW5, (int)EFX_FW2.z);
    // Strength-0 bypass: with the master Strength at zero the composite
    // output is exactly the untouched source, so the gathers are skipped.
    // The buffer diagnostics 6-8 keep their full computation; the shared
    // debug views and the Debanding and Dithering diagnostics stay available
    // through the shared contract.
    // NOTE (do not unify): this file holds TWO EFX_Kernel_DebandDither call
    // sites - one in the bypass below, one in the main path further down. They
    // are mutually exclusive per pixel (the early return ends this path). The
    // bypass keeps the EXACT-IDENTITY contract in every blend mode: what was

    // source unblended) is now the provably identical direct source return -
    // see the comment inside the bypass. The sibling Detail files (Local
    // Contrast, Sharpening, Relief) hold the SAME two-site shape for the same
    // reason: their Strength-0 bypasses were aligned to this exact-identity

    // a non-identity output for a neutral setting). Unifying the DD call
    // sites (or routing a bypass back through the compositor) would silently
    // break the shared exact-identity contract.
    const bool strengthActive = (EFX_Clarity_Strength > 0.0) || (debugMode >= 6 && debugMode <= 8); // pinned: the Strength-0 bypass keeps the buffer diagnostics 6-8 alive
    if (!strengthActive)
    {

        // EFX_CompositeMasked machinery (including the artistic blend modes'
        // src-with-src recombination and the 23-mode dispatch) and then provably
        // discarded every result - with sourceColor == rawColor, region 0.0 and a
        // zero grain delta, every compositor branch returns sourceColor
        // bit-identically (Normal: lerp(src, src, 0); artistic:
        // lerp(src, blend(src, src), 0); opacity tail: lerp(src, src, opacity)),
        // which is exactly the exact-identity-in-every-blend-mode contract the
        // NOTE above pins. Returning the source directly keeps that contract
        // while skipping the dead blend evaluation.
        float4 finalColor = src;
        // Strength-0 bypass: the effect has no active regions, so with Override
        // Debanding & Dithering enabled the region-restricted APPLICATION is
        // inert and is skipped entirely. The shared Debanding & Dithering
        // diagnostic previews (debugMode 9-11) are on-demand tuning views, not
        // applications: they render for BOTH override states so the local
        // settings can be previewed before enabling, exactly like the override-
        // OFF case and the main path's preview (which shows the diagnostic
        // within the region when the override is on). With the override OFF
        // this is unchanged: the global application lives in the framework's
        // full-screen DebandDither pass, which covers the entire frame exactly
        // once before any EchelonFX effect runs, so the composite passes
        // through untouched in normal output (never applied a second time).
        if (debugMode >= 9 && debugMode <= 11)
            finalColor = EFX_Kernel_DebandDither(finalColor, uv, pos.xy, ddState, debugMode, 9);
        return EFX_DebugOutput(src, src, finalColor, debugMode, 0.0.xxx, uv, EFX_FWActive,
                               depthState.layer, depthState.nearBound, depthState.farBound,
                               depthState.cull, depthState.usable);
    }

    // Lazy grain resolution: the Strength-0 bypass above never reads the grain
    // state (its composite passes the zero delta by design), so the two grain
    // control texels and the state build sit below the early return and the
    // bypass path skips them entirely. Bit-identical on every active path -
    // the identical resolution, one statement later.
    // Lazy grain texels (the shared resolution shape the AdaptiveLens composite
    // documents): with Override Film Grain off the two grain control texels
    // are never consumed (EFX_Kernel_FilmGrainDelta returns the zero delta
    // before reading the state), so their fetches fold into the override
    // condition - the default configuration skips two control fetches per
    // pixel. Bit-identical whenever the override is on (the identical
    // resolution, one predicate earlier).
    float4 EFX_FW10 = EFX_Clarity_OverrideGrain ? EFX_Kernel_Texel(10) : 0.0.xxxx;
    float4 EFX_FW11 = EFX_Clarity_OverrideGrain ? EFX_Kernel_Texel(11) : 0.0.xxxx;
    const EFX_GrainState grainState = EFX_Kernel_GrainState(EFX_Clarity_OverrideGrain, EFX_Clarity_Grain, EFX_Clarity_GrainAmount, EFX_Clarity_GrainSize,
                                                            EFX_Clarity_GrainAnchor, EFX_Clarity_GrainShadowReach, EFX_Clarity_GrainHighlightReach,
                                                            EFX_Clarity_GrainDecorrelation, EFX_FWActive, EFX_FW10, EFX_FW11);

    const float lumaC = EFX_Luma(src.rgb);
    // Shared Intensity response scale: a direct, always-visible response
    // multiplier on top of Strength (0.25x at 0, exactly 1.0x - the

    // implementation consumes it on its resolved deviation.
    const float responseGain = lerp(0.25, 1.75, EFX_Clarity_Intensity);
    // The wide gather spacing: Radius multiples of the base spacing, scaled
    // by the shared quality radius scale. Floored against hand-edited presets
    // (ReShade clamps UI selections, not preset files) so the ring offsets
    // never collapse to zero.
    const float2 spacing = ReShade::PixelSize * (max(EFX_Clarity_Radius, 0.05) * EFX_QualityScale(quality));

    // Depth-aware cross-bilateral gather (the state-of-the-art halo
    // suppression for wide-radius clarity): at Quality+ with usable depth
    // and Edge Protection > 0, the RingGather taps are weighted by depth
    // similarity to the center texel (the cross-bilateral form), so the
    // wide halo stops bleeding across object silhouettes. The center
    // depth is fetched once here (shared with the depth gate below when
    // the gate also consumes depth — gateNeedsDepth and gatherNeedsDepth
    // are folded into one fetch predicate). Performance and Balanced keep
    // the raw color-only gather (the cheaper path); Quality and Ultra
    // engage the depth-aware form (the SOTA cross-bilateral gather).
    const bool gatherNeedsDepth = depthState.usable && quality >= 2 && EFX_Clarity_EdgeProtection > 0.0;
    const bool gateNeedsDepth = depthState.usable && (depthState.layer > 0 || depthState.baseline > 0.0);
    const float gatherCenterDepth = (gatherNeedsDepth || gateNeedsDepth) ? EFX_SampleDepth(uv) : 0.0;
    const bool gatherDepthEdge = gatherNeedsDepth;

    float bandLuma;
    float shapedMask;
    float midKey;
    float outLuma;

    if (EFX_Clarity_Implementation == 1)
    {
        // Octave Punch: two rings two octaves apart (the coarse spacing is
        // 4x the fine spacing - the fixed SM3-affordable stand-in for the
        // multi-octave pyramid), mixed with radius-shaped weights (larger
        // radii lean toward the coarse band), shaped through the shared
        // Halo Balance response curve, then the band-discrepancy
        // halo suppression: where the two bands disagree the response
        // scales down, so halos cannot form on structures one band sees
        // and the other does not. The clarity reference applies the band
        // ratio multiplicatively with an inverted mix; that form reduces
        // algebraically to this additive deviation (c * lerp(1, b/c, -w)
        // == c + w * (c - b)), implemented in the reduced form.
        float3 fineRGB = EFX_RingGather(ReShade::BackBuffer, uv, spacing, quality, 1.0,
                                        EFX_Clarity_EdgeProtection, gatherDepthEdge, gatherCenterDepth, src.rgb);
        float3 coarseRGB = EFX_RingGather(ReShade::BackBuffer, uv, spacing * 4.0, quality, 1.0,
                                          EFX_Clarity_EdgeProtection, gatherDepthEdge, gatherCenterDepth, src.rgb);
        float fineLuma = EFX_Luma(fineRGB);
        float coarseLuma = EFX_Luma(coarseRGB);
        float coarseWeight = lerp(0.35, 0.65, saturate(EFX_Clarity_Radius / 8.0));
        bandLuma = lerp(fineLuma, coarseLuma, coarseWeight);
        // The response routes through the shared shaped mask (the Halo
        // Balance curve over the octave-mixed band) exactly like the

        // form bypassed the curve, leaving the shared Halo Balance control
        // inert for this implementation. At the 0.5 reference the
        // half-quintic blend reproduces the raw carrier's midtone response
        // shape; the band-discrepancy suppression below stacks on top.
        shapedMask = EFX_Clarity_ShapedMask(lumaC, bandLuma);
        midKey = EFX_Clarity_MidKey(lumaC);
        // Guided-filter halo suppression (the state-of-the-art replacement

        // filter's signal-to-total ratio a = signal / (signal + noise)
        // bounds the response within the local evidence: signal = the
        // pixel's deviation from its octave-mixed band (genuine local
        // detail), noise = the band disagreement (the halo source). When
        // the deviation dominates, a -> 1 and the full response engages
        // (genuine detail passes). When the band disagreement dominates,
        // a -> 0 and the response is suppressed (the bands disagree, so the
        // displacement is likely a halo artifact). The original exponential
        // is retained as a secondary soft falloff so the suppression stays
        // smooth across the whole band-disagreement range. The two terms
        // compose multiplicatively: a hard floor on the guided ratio plus
        // a soft falloff on the disagreement magnitude.
        float deviation = abs(lumaC - bandLuma);
        float bandDisagreement = abs(coarseLuma - fineLuma);
        float guidedA = deviation / (deviation + bandDisagreement * 4.0 + 1.0e-4);
        float suppression = exp2(-bandDisagreement * 6.0) * guidedA;
        outLuma = lumaC + EFX_Clarity_Strength * midKey * suppression * responseGain * (shapedMask - 0.5);
    }
    else
    {
        // Single wide gather (Midtone-Keyed Gather and Blend-Curve Clarity
        // share the band; they differ in the response application below).
        float3 gatheredRGB = EFX_RingGather(ReShade::BackBuffer, uv, spacing, quality, 1.0,
                                            EFX_Clarity_EdgeProtection, gatherDepthEdge, gatherCenterDepth, src.rgb);
        bandLuma = EFX_Luma(gatheredRGB);
        shapedMask = EFX_Clarity_ShapedMask(lumaC, bandLuma);
        midKey = EFX_Clarity_MidKey(lumaC);
        if (EFX_Clarity_Implementation == 2)
        {
            // Blend-Curve Clarity: the shaped mask through the classic
            // soft-light equation on luminance (exact identity at the
            // neutral mask 0.5), midtone-keyed, then the Strength mix - the
            // nonlinear response holds contrast at the extremes. Above
            // Strength 1 the bounded soft-light deviation continues with the
            // same raw scaling the additive modes apply to their deviations
            // (the shared overdrive contract; the soft-light response is
            // bounded, so the extrapolation stays stable).
            // The W3C soft-light equation is defined on [0,1] and saturates a
            // base above 1 to white - on an HDR back buffer a 4.0 highlight
            // read 1.0 and was DARKENED toward it. Above the unit range the
            // base passes through (the mode stays a midtone tool; highlights
            // are left untouched, exactly as the range control promises).
            float blended = (lumaC >= 1.0) ? lumaC : EFX_Clarity_SoftLight(lumaC, shapedMask);
            float keyed = lerp(lumaC, blended, midKey);
            outLuma = lumaC + EFX_Clarity_Strength * responseGain * (keyed - lumaC);
        }
        else if (EFX_Clarity_Implementation == 0)
        {
            // Midtone-Keyed Gather: the additive deviation of the pixel
            // from its wide local average (the carrier form reduces to
            // (lumaC - band) / 2 around the exact-neutral 0.5), scaled by
            // Strength, the shared Intensity response scale and the
            // midtone key.
            outLuma = lumaC + EFX_Clarity_Strength * midKey * responseGain * (shapedMask - 0.5);
        }
        else
        {
            // Out-of-range preset values fall back to the neutral luma rather
            // than silently selecting a different implementation. The gather
            // still supplies defined values to the buffer diagnostics.
            outLuma = lumaC;
        }
    }

    // Buffer diagnostics 6 and 7 return before the composed/composite/deband
    // work (their display values — shapedMask, midKey, bandLuma — are all
    // computed above in the gather stage); debug 8 uses raw.rgb below so it
    // must stay after the composed/raw block.
    if (debugMode == 6)
        return float4(saturate(lerp(lumaC, shapedMask, midKey)).xxx, 1.0);
    if (debugMode == 7)
        return float4(saturate(bandLuma).xxx, 1.0);

    float3 composed = EFX_Clarity_Compose(src.rgb, lumaC, outLuma);
    // Shared chain-depth fetch (one sample per pixel, hoisted above into
    // gatherCenterDepth): consumed by the depth gate below AND by the
    // cross-bilateral gather at Quality+. The fetch predicate carries the
    // positive-baseline term (a published framework baseline promotes Full
    // Screen to a depth-fetching range and the DepthGateD caller must fetch)
    // and the gather's Quality+ depth-aware term; without either the fetch
    // folds out (the effect is depth-independent by design wherever nothing
    // consumes the depth - the clarity math itself never samples depth
    // directly). The chainDepth alias below preserves the gate's documented
    // variable name while reusing the single hoisted sample.
    const float chainDepth = gatherCenterDepth;
    if (debugMode == 8)
    {
        // The identifier bar carries the Strength-0 gray state the tooltip
        // promises: views 6-8 stay live while Strength is 0 (the documented
        // tune-before-enabling exemption), so the bar distinguishes the
        // bypassed state (gray) from the three active implementations
        // (white / cyan / amber). Sits before the composite: the view never
        // renders the composited output, so the EFX_CompositeMasked + grain
        // evaluation below it was dead work on this path.
        float3 idColor = (EFX_Clarity_Strength <= 0.0) ? float3(0.18, 0.18, 0.18)
                       : (EFX_Clarity_Implementation == 1) ? float3(0.30, 0.85, 1.00)
                       : (EFX_Clarity_Implementation == 2) ? float3(1.0, 0.70, 0.30)
                       : float3(1.0, 1.0, 1.0);
        return float4(uv.y > 0.92 ? idColor : saturate(composed * 0.4), 1.0);
    }
    float4 raw = float4(composed, src.a);

    // Depth/effect-aware composite: one shared blending pass over the
    // result and the shared depth gate on the already-sampled chain depth
    // (fetched once above; the gate never touches the gather).
    float region = EFX_Kernel_DepthGateD(chainDepth, depthState, 1.0);
    float3 grainDelta = EFX_Kernel_FilmGrainDelta(EFX_Clarity_OverrideGrain, grainState, pos.xy, raw.rgb, 1.0, EFX_Clarity_Timer * 0.001, debugMode);
float4 finalColor = EFX_CompositeMasked(src, raw, blendMode, opacity, region, grainDelta);

    // Shared Debanding & Dithering stage: debanding first, dithering last,
    // applied to the composite output exactly once. The buffer diagnostics
    // 6-8 bypass it (their content never reaches the composite).
    if (debugMode < 6 || debugMode > 8)
    {
        if (EFX_Clarity_OverrideDD)
        {
            // Override Debanding & Dithering ON: the shared stage is restricted to
            // the areas or regions where this effect is active - outside the region
            // the composite passes through untouched. OFF inherits the framework's
            // global full-screen settings, applied across this effect's output.
            float4 ddProcessed = EFX_Kernel_DebandDither(finalColor, uv, pos.xy, ddState, debugMode, 9);
            finalColor = float4(lerp(finalColor.rgb, ddProcessed.rgb, saturate(region)), finalColor.a);
        }
        else if (debugMode >= 9 && debugMode <= 11)
        {
            // Override OFF + shared Debanding & Dithering diagnostic view: render
            // the on-demand preview of the resolved (global) systems. The global
            // application itself lives in the framework's full-screen DebandDither
            // pass, which covers the entire frame exactly once before any EchelonFX
            // effect runs - the composite passes through untouched here, so the
            // shared settings are never applied a second time.
            finalColor = EFX_Kernel_DebandDither(finalColor, uv, pos.xy, ddState, debugMode, 9);
        }
        // Override OFF, normal output: inherits the framework's full-screen
        // debanding & dithering application (no per-effect re-application).
    }

    return EFX_DebugOutput(src, raw, finalColor, debugMode, 0.0.xxx, uv, EFX_FWActive,
                           depthState.layer, depthState.nearBound, depthState.farBound,
                           depthState.cull, depthState.usable);
}

technique EchelonFX_Clarity <
    enabled = false;
    ui_label = "EchelonFX | Clarity";
    ui_tooltip =
        "********************************************************\n"
        "*                                                      *\n"
        "*                 EchelonFX | Clarity                  *\n"
        "*                                                      *\n"
        "********************************************************\n"
        "\n"
        "Midtone-keyed wide-radius luminance clarity:\n"
        "the photo-editor Clarity slider as an effect.\n"
        "\n"
        "Midtone-Keyed Gather: the classic clarity -\n"
        "  additive deviation from the wide luma average\n"
        "Octave Punch: two rings two octaves apart, mixed\n"
        "  with radius weights; guided-filter halo suppression\n"
        "Blend-Curve Clarity: soft-light equation on luma,\n"
        "  nonlinear; holds contrast at the extremes\n"
        "\n"
        "Luma-only math with the original chroma restored,\n"
        "so colors never shift.\n"
        "Strength 0 leaves the image untouched.\n"
        "Siblings: 'EchelonFX | Sharpening' and\n"
        "'EchelonFX | Local Contrast'.\n"
        "\n"
        "********************************************************\n"
        "";
    ui_category_order = "Clarity\0Blending\0Film Grain\0Depth Buffer\0Debanding & Dithering\0Debug\0";
>
{
    pass Composite { VertexShader = PostProcessVS; PixelShader = EFX_Clarity_Pixel; }
}
