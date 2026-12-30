/*===============================================================================

 _____     _          _             _______  __
| ____|___| |__   ___| | ___  _ __ |  ___\ \/ /
|  _| / __| '_ \ / _ \ |/ _ \| '_ \| |_   \  /
| |__| (__| | | |  __/ | (_) | | | |  _|  /  \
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

Enhances local contrast and midtone detail through selectable spatial
responses.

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
uniform int EFX_Clarity_Implementation < ui_category = "Clarity"; ui_label = "Implementation"; ui_type = "combo"; ui_items = "Blend-Curve Clarity\0Midtone-Keyed Gather\0Octave Punch\0"; ui_tooltip =
        "Selects the clarity response: blend-curve, midtone-keyed\n"
        "gather, or multi-octave enhancement. Higher quality tiers\n"
        "increase spatial support and halo suppression.\n";  ui_category_closed = 1;> = 1;

// Translate the ranked UI selection to the original shader implementation ID.
int EFX_Clarity_Implementation_Stable()
{
    const int selected = EFX_Clarity_Implementation;
    switch (selected)
    {
        case 0: return 2;
        case 1: return 0;
        case 2: return 1;
        default: return selected;
    }
}
#define EFX_Clarity_Implementation EFX_Clarity_Implementation_Stable()

uniform int EFX_Clarity_Quality < ui_category = "Clarity"; ui_label = "Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip =
        "Controls sampling quality for this effect. Higher tiers\n"
        "increase sample density or filter detail where supported,\n"
        "at higher GPU cost. Global follows Framework Quality.\n"
        ""; > = 1;
uniform float EFX_Clarity_Strength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Clarity"; ui_label = "Strength"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip =
        "Controls the final clarity mix. 0 bypasses the gathers; 1\n"
        "applies the full response; values above 1 increase the\n"
        "effect.\n"
        ""; > = 0.5;
uniform float EFX_Clarity_Intensity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Clarity"; ui_label = "Intensity"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Response shaping shared by every implementation: a direct\n"
        "response scale (0.25x at 0 to 1.75x at 1, exactly neutral\n"
        "at the 0.5 reference) applied on top of Strength, so the\n"
        "deviation each implementation resolves can be pushed or\n"
        "dampened without touching the gather or the Halo Balance\n"
        "curve. 0.5 is the default reference response.\n"
        ""; > = 0.5;
uniform float EFX_Clarity_Radius < __UNIFORM_SLIDER_FLOAT1 ui_category = "Clarity"; ui_label = "Radius (Pixels)"; ui_min = 0.5; ui_max = 8.0; ui_step = 0.25; ui_tooltip =
        "Halo width in multiples of the base gather spacing - the\n"
        "clarity-scale control. Higher values read broader, softer\n"
        "punch; lower values tighten toward local-contrast\n"
        "territory (keep detail-scale radii in the dedicated\n"
        "'EchelonFX | Local Contrast' effect). Octave Punch's\n"
        "coarse ring sits at 4x this spacing.\n"
        ""; > = 3.0;
uniform int EFX_Clarity_TonalHaloHeader < ui_type = "radio"; ui_category = "Clarity"; ui_label = " "; ui_text = "\nClarity : Tonal & Halo Shaping"; ui_tooltip =
        "Section label, not a functional control. The settings\n"
        "below target tonal range and control halo and edge\n"
        "response.\n"
        ""; > = 0;

uniform float EFX_Clarity_MidtoneLow < __UNIFORM_SLIDER_FLOAT1 ui_category = "Clarity"; ui_label = "Midtone Range Low"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Low bound of the midtone key window, in luma: pixels below\n"
        "fade out over a feather of 20% of the bound on either\n"
        "side of it (the bound itself is the half-opacity point,\n"
        "the photo-editor BlendIf convention). 0 disables the low\n"
        "exclusion entirely.\n"
        ""; > = 0.2;
uniform float EFX_Clarity_MidtoneHigh < __UNIFORM_SLIDER_FLOAT1 ui_category = "Clarity"; ui_label = "Midtone Range High"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "High bound of the midtone key window, in luma: pixels\n"
        "above fade out over the same 20% feather on either side, so\n"
        "highlights and sky keep their punch untouched. 1 disables\n"
        "the high exclusion entirely. A window collapsed to a\n"
        "single point (Low = High) yields a small bounded bump -\n"
        "never a NaN.\n"
        ""; > = 0.8;
uniform float EFX_Clarity_HaloBalance < __UNIFORM_SLIDER_FLOAT1 ui_category = "Clarity"; ui_label = "Halo Balance"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Skews the shaped response between the darkening and\n"
        "brightening halo sides through the quintic response curve:\n"
        "0 keys the curve fully to the darkening side, 1 to the\n"
        "brightening side, 0.5 applies it symmetrically (the\n"
        "shipped character; the mask stays exactly neutral at\n"
        "uniform areas for every setting).\n"
        ""; > = 0.5;
uniform float EFX_Clarity_DetailSigmoid < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Clarity"; ui_label = "Detail Sigmoid"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05;
    ui_tooltip =
        "Compresses the clarity deviation through a soft sigmoid:\n"
        "identical to the linear response for subtle detail,\n"
        "smoothly saturated for large deviations, so high\n"
        "Strength stays free of clipping and the harsh\n"
        "over-processed look. 0 is off (the shipped linear\n"
        "response). Blend-Curve Clarity needs no sigmoid (its\n"
        "soft-light response is bounded by construction).\n"
        "";
> = 0.0;
uniform float EFX_Clarity_EdgeProtection < __UNIFORM_SLIDER_FLOAT1 ui_category = "Clarity"; ui_label = "Edge Protection"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Reduces gather weights across strong color or depth edges\n"
        "to limit halo bleed and preserve silhouettes. The depth-edge\n"
        "term needs the Quality or Ultra tier and usable depth. 0\n"
        "disables edge rejection.\n"
        ""; > = 0.3;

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
uniform bool EFX_Clarity_OverrideBlend < ui_category = "Blending"; ui_category_toggle = 1; ui_label = "Override Blending Mode"; ui_tooltip =
        "When enabled, this effect uses its local Blend Mode and\n"
        "Opacity. Otherwise, it follows the Framework blending\n"
        "settings.\n"
        "";  ui_category_closed = 1;> = false;
uniform int EFX_Clarity_Blend < ui_category = "Blending"; ui_label = "Blend Mode"; ui_type = "combo"; ui_items = "Normal\0Add\0Screen\0Multiply\0Overlay\0Soft Light\0Hard Light\0Difference\0Lighten\0Darken\0Color Dodge\0Color Burn\0Exclusion\0Hue\0Saturation\0Color\0Luminosity\0Linear Burn\0Linear Dodge\0Vivid Light\0Linear Light\0Pin Light\0Hard Mix\0"; ui_tooltip =
        "Selects how this effect is composited with the source\n"
        "image. Normal uses the standard effect composite; other\n"
        "modes apply the selected blend operation.\n"
        ""; > = 0;
uniform float EFX_Clarity_Opacity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Blending"; ui_label = "Opacity"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Final mix between the game image and the composited\n"
        "clarity result.\n"
        ""; > = 1.0;

uniform bool EFX_Clarity_OverrideGrain <
    ui_category = "Film Grain";
    ui_category_toggle = 1;
    ui_label = "Override Film Grain";
    ui_tooltip =
        "When enabled, this effect uses its local Film Grain\n"
        "settings within its active region. Otherwise, it follows\n"
        "the Framework grain settings.\n"
        "";
 ui_category_closed = 1;> = false;
uniform int EFX_Clarity_Grain <
    ui_category = "Film Grain";
    ui_label = "Implementation";
    ui_type = "combo";
    ui_items = "None\0Emulsion\0Energy Conservative\0Digital Sensor\0Gaussian Multiplicative\0Rotated Perlin\0Density Perlin\0Simplex Gradient\0Quantized Halide\0Correlated Grain\0";
    ui_tooltip =
        "Selects the shared grain family. The order groups emulsion,\n"
        "energy-conservative and sensor-domain noise, structured\n"
        "gradient fields, then quantized and correlated variants.\n"
        "These are distinct noise models, not a quality scale.\n"
        "";
> = 0;
uniform float EFX_Clarity_GrainAmount < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Film Grain Amount"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the framework's Film Grain Amount - only\n"
        "active when Override Film Grain is enabled. Strength of\n"
        "the grain (0 bypasses before any noise evaluation).\n"
        ""; > = 0.0;
uniform float EFX_Clarity_GrainSize < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Film Grain Size"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.05; ui_tooltip =
        "LOCAL override of the framework's Film Grain Size - only\n"
        "active when Override Film Grain is enabled. Grain cell\n"
        "size in pixels.\n"
        ""; > = 1.0;
uniform float EFX_Clarity_GrainAnchor < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Anchor"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the framework's Grain Anchor - only\n"
        "active when Override Film Grain is enabled. The luminance\n"
        "the grain response is centered on.\n"
        ""; > = 0.18;
uniform float EFX_Clarity_GrainShadowReach < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Shadow Reach"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the framework's Grain Shadow Reach -\n"
        "only active when Override Film Grain is enabled. How far\n"
        "below the anchor the grain response fades out.\n"
        ""; > = 0.18;
uniform float EFX_Clarity_GrainHighlightReach < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Highlight Reach"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the framework's Grain Highlight Reach -\n"
        "only active when Override Film Grain is enabled. How far\n"
        "above the anchor the grain response fades out.\n"
        ""; > = 0.5;
uniform float EFX_Clarity_GrainDecorrelation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Color Decorrelation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "LOCAL override of the framework's Grain Color\n"
        "Decorrelation - only active when Override Film Grain is\n"
        "enabled. Mix between monochrome grain and independent\n"
        "per-channel dye-layer grain.\n"
        ""; > = 0.0;

uniform float EFX_Clarity_GrainAnimationSpeed < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Film Grain"; ui_label = "Grain Animation Speed";
    ui_min = 0.0; ui_max = 4.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the Framework Grain Animation Speed.\n"
        "0 freezes the selected pattern; 1 is nominal; higher values\n"
        "accelerate its flicker or shimmer. Used only while Override\n"
        "Film Grain is enabled.";
> = 1.0;

uniform bool  EFX_Clarity_OverrideDepth < ui_category = "Depth Buffer"; ui_category_toggle = 1; ui_label = "Override Depth Buffer"; ui_tooltip =
        "When enabled, this effect uses its local Depth Range\n"
        "settings. Otherwise, it follows the Framework depth\n"
        "settings.\n"
        "";  ui_category_closed = 1;> = false;
uniform int   EFX_Clarity_DepthLayer < ui_category = "Depth Buffer"; ui_label = "Depth Range"; ui_type = "combo"; ui_items = "Full Screen\0Foreground\0Midground\0Background\0Midground + Background\0Custom Range\0"; ui_tooltip =
        "Limits where the effect renders, in ReShade normalized\n"
        "linearized depth.\n"
        ""; > = 0;
uniform float EFX_Clarity_DepthNear < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Near Depth Layer"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip =
        "Near culling point for the Custom Range preset.\n"
        ""; > = 0.0;
uniform float EFX_Clarity_DepthFar < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Far Depth Layer"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip =
        "Far culling point for the Custom Range preset.\n"
        ""; > = 1.0;
uniform float EFX_Clarity_DepthCull < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Culling Softness"; ui_min = 0.0; ui_max = 0.25; ui_step = 0.005; ui_tooltip =
        "Width of the smooth transition at both culling points.\n"
        ""; > = 0.02;

// ---------------------------------------------------------------------------
// Debanding & Dithering group - the per-effect counterpart of the
// framework globals, applied to this effect's composite output through the
// shared kernel stage (Override toggle first; inherits the framework globals
// while OFF; stored values survive switching in either direction).
// ---------------------------------------------------------------------------
uniform bool EFX_Clarity_OverrideDD < ui_category = "Debanding & Dithering"; ui_category_toggle = 1; ui_label = "Override Debanding & Dithering"; ui_tooltip =
        "When enabled, this effect uses its local debanding and\n"
        "dithering settings within its active region. Otherwise, it\n"
        "follows the Framework settings.\n"
        "";  ui_category_closed = 1;> = false;
uniform int EFX_Clarity_DebandMode < ui_category = "Debanding & Dithering"; ui_label = "Debanding System"; ui_type = "combo"; ui_items = "Off\0Standard\0Advanced\0"; ui_tooltip =
        "Per-effect counterpart of the framework's 'Debanding\n"
        "system' selector, applied to this effect's composite\n"
        "output only while 'Override Debanding & Dithering' is\n"
        "enabled. Off costs nothing; Standard runs one neighborhood\n"
        "pass at the resolved sampling quality; Advanced runs two\n"
        "passes, the second at a doubled radius, for wider banding\n"
        "steps.\n"
        ""; > = 0;
uniform float EFX_Clarity_DebandStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Debanding Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Per-effect counterpart of the framework's 'Debanding\n"
        "strength' slider: how far threshold-accepted neighborhood\n"
        "evidence may pull this effect's output toward the local\n"
        "average. Applies only while 'Override Debanding &\n"
        "Dithering' is enabled.\n"
        ""; > = 0.75;
uniform float EFX_Clarity_DebandThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Banding Detection Threshold"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.05; ui_tooltip =
        "Per-effect counterpart of the framework's 'Banding\n"
        "detection threshold' slider, in LSB units of the resolved\n"
        "output bit depth: samples within this distance count as\n"
        "banding evidence, anything beyond is preserved as detail.\n"
        "Applies only while 'Override Debanding & Dithering' is\n"
        "enabled.\n"
        ""; > = 1.0;
uniform int EFX_Clarity_DebandSampling < ui_category = "Debanding & Dithering"; ui_label = "Sampling Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip =
        "Per-effect counterpart of the framework's 'Sampling\n"
        "quality' selector: Performance and Balanced sample 4 taps\n"
        "in one iteration, Quality and Ultra run two iterations (8\n"
        "taps) with Ultra fading acceptance smoothly. Global\n"
        "follows the shared quality level of the 'EchelonFX |\n"
        "Framework' effect. Applies only while 'Override Debanding\n"
        "& Dithering' is enabled.\n"
        ""; > = 4;
uniform int EFX_Clarity_DitherMode < ui_category = "Debanding & Dithering"; ui_label = "Dithering System"; ui_type = "combo"; ui_items = "Off\0Ordered\0Blue Noise\0"; ui_tooltip =
        "Per-effect counterpart of the framework's 'Dithering\n"
        "system' selector, applied to this effect's composite\n"
        "output after debanding: Off, Ordered (deterministic 8x8\n"
        "Bayer) or Blue Noise (the framework-shared original\n"
        "high-pass-ranked dither tile, point-sampled and tiled).\n"
        ""; > = 0;
uniform float EFX_Clarity_DitherStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Dithering Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Per-effect counterpart of the framework's 'Dithering\n"
        "strength' slider: 1.0 is the classic full-scale dither\n"
        "(+/- 0.5 LSB of the resolved output bit depth). Applies\n"
        "only while 'Override Debanding & Dithering' is enabled.\n"
        ""; > = 1.0;
uniform int EFX_Clarity_OutputBitDepth < ui_category = "Debanding & Dithering"; ui_label = "Output Bit Depth"; ui_type = "combo"; ui_items = "Auto\06-bit\08-bit\010-bit\016-bit\0"; ui_tooltip =
        "Per-effect counterpart of the framework's 'Output bit\n"
        "depth' selector: Auto follows ReShade's runtime\n"
        "back-buffer format (reported back-buffer depth, 10 bits on\n"
        "the HDR10 encodings, half an FP16 mantissa step on scRGB);\n"
        "the manual entries override the detection. Applies only\n"
        "while 'Override Debanding & Dithering' is enabled.\n"
        ""; > = 0;

uniform int EFX_Clarity_Debug < ui_category = "Debug"; ui_label = "Debug View"; ui_type = "combo"; ui_items = "Normal\0Split Screen A/B\0Raw Effect\0Absolute Difference\0Signed Contribution\0Depth Buffer\0Clarity Mask\0Luma Base\0Implementation Identifier\0Banding Detection\0Debanding Contribution\0Dithering Signal\0"; ui_tooltip =
        "Diagnostic views; 0-5 are the shared EchelonFX debug views\n"
        "(Normal, Split Screen A/B against the framework-captured\n"
        "pristine frame, Raw Effect, Absolute Difference, Signed\n"
        "Contribution and the Depth Buffer layer view - views 3 and\n"
        "4 fold in the blending and depth-range contributions).\n"
        "";  ui_category_closed = 1;> = 0;

// ---------------------------------------------------------------------------
// Shared helpers (file-local implementation support; the wide gather itself
// resolves through the folded Common-core ring helper bound to this effect's
// Edge Protection, so the tiers can never drift apart from the other Detail
// effects' kernels).
// ---------------------------------------------------------------------------

// Feather the low and high luma boundaries independently. A low bound of
 // 0 disables shadow exclusion; a high bound of 1 disables highlight
 // exclusion. Bounds are order-normalized, and each upper edge is forced
 // above its lower edge so smoothstep never receives reversed boundaries.
 // A collapsed window remains finite and produces a bounded response.
float EFX_Clarity_MidKey(float luma)
{
    float lo = min(EFX_Clarity_MidtoneLow, EFX_Clarity_MidtoneHigh);
    float hi = max(EFX_Clarity_MidtoneLow, EFX_Clarity_MidtoneHigh);
    float lowEdge0 = max(lo - 0.2 * lo, 1.0e-4);
    float lowEdge1 = max(lo + 0.2 * lo, lowEdge0 + 1.0e-6);
    float lowMask = (lo <= 0.0) ? 1.0 : smoothstep(lowEdge0, lowEdge1, luma);
    // The high feather shrinks near white (min(0.2 * hi, 1.0 - hi)) so the
    // bound stays the ramp's half-opacity point for every hi < 1.0; a
    // clamped upper edge would compress the ramp against white and fade the
    // mask early (0.29 instead of 0.5 at the bound for hi = 0.9).
    float hiFeather = min(0.2 * hi, 1.0 - hi);
    float highEdge0 = max(hi - hiFeather, 1.0e-4);
    float highEdge1 = max(hi + hiFeather, highEdge0 + 1.0e-6);
    float highMask = (hi >= 1.0) ? 1.0 : 1.0 - smoothstep(highEdge0, highEdge1, luma);
    return saturate(lowMask * highMask);
}

// Opt-in deviation sigmoid: the soft-clipper form d / sqrt(1 + (d/B)^2) has
// a unit slope at zero (subtle detail keeps its exact linear response) and
// saturates smoothly at +/-B, bounding large deviations so high Strength
// cannot drive the luma toward clip. 0 keeps the linear deviation exactly.
float EFX_Clarity_DeviationSigmoid(float deviation, float strength)
{
    const float bound = 0.2;
    const float shaped = deviation * rsqrt(1.0 + (deviation / bound) * (deviation / bound));
    return lerp(deviation, shaped, saturate(strength));
}

// Quintic smoothstep response curve (the polynomial form - never a pow on a
// possibly-negative base): exact-neutral at 0.5 (the mask's uniform-area
// value), so the Halo Balance skew can never break the uniform-area
// neutrality.
float EFX_Clarity_Quintic(float x)
{
    return x * x * x * (x * (x * 6.0 - 15.0) + 10.0);
}

// Shape the deviation between center luma and the wide local band. Halo
 // Balance skews the quintic response toward darkening or brightening; 0.5
 // keeps it symmetric. Saturation keeps the curve and its soft-light
 // consumer within their intended domains.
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
    float3 result = srcColor;
    if (!(lumaC <= EFX_EPSILON))
    {
        // Keep the restored chroma and clamp its gain to prevent inversion.
        const float gain = clamp(outLuma / lumaC, 0.0, 64.0);
        result = srcColor * gain;
    }
    return result;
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
    // effect-specific early returns or the shared DD previews. The guard
    // follows the kernel's EFX_DebugOutput wrapper idiom (the fetch hoisted
    // into a ternary with an inert sentinel): HLSL's non-short-circuiting
    // && would otherwise evaluate the control-texture read on every
    // composite pixel, so the read happens only while a diagnostic view is
    // selected AND the framework is active. With the framework inactive the
    // guard is inert.
    const float4 screenshotState = (debugMode >= 2 && EFX_FWActive)
        ? EFX_Kernel_Texel(9) : float4(1.0, 0.0, 0.5, 0.0);
    if (screenshotState.w > 0.5)
        debugMode = 0;
    // Pooled Debanding & Dithering control-texel fetches (the Sharpening
    // composite's form): texels 4/5 are consumed only while Override DD is
    // enabled or a shared DD diagnostic view is selected, so their fetches
    // fold into that condition - the default configuration skips two control
    // fetches per pixel (bit-identical: the state the skipped fetches would
    // resolve is never consumed).
    // Resolve DD controls only for an active local application or an explicit preview.
    const bool ddPreview = (debugMode >= 9 && debugMode <= 11);
    const bool ddApply = EFX_Clarity_OverrideDD && EFX_Clarity_Strength > 0.0 && opacity > 0.0
                     && (debugMode < 6 || debugMode > 8);
    const bool ddNeeded = ddPreview || ddApply;
    // The Framework DD texels: every texel-5 field resolves from the local
    // controls while the override is on, but texel 4.w carries the shared
    // sampling-quality tier that a local Global sampling selection follows
    // through the kernel's two-hop resolution - so texel 4 is also fetched
    // while the override runs with Sampling at Global. Texel 5 is read only
    // by the override-off diagnostic preview of the framework stage.
    const bool ddLocalGlobalSampling = EFX_Clarity_OverrideDD
        && clamp(EFX_Clarity_DebandSampling, 0, EFX_QUALITY_GLOBAL) == EFX_QUALITY_GLOBAL;
    float4 EFX_FW4 = 0.0.xxxx;
    float4 EFX_FW5 = 0.0.xxxx;
    [branch] if (ddNeeded && (!EFX_Clarity_OverrideDD || ddLocalGlobalSampling))
    {
        EFX_FW4 = EFX_Kernel_Texel(4);
    }
    [branch] if (ddNeeded && !EFX_Clarity_OverrideDD)
    {
        EFX_FW5 = EFX_Kernel_Texel(5);
    }
    const EFX_DebandDitherState ddState = EFX_Kernel_DebandDitherState(EFX_Clarity_OverrideDD, EFX_Clarity_DebandMode, EFX_Clarity_DebandStrength, EFX_Clarity_DebandThreshold, EFX_Clarity_DebandSampling, EFX_Clarity_DitherMode, EFX_Clarity_DitherStrength, EFX_Clarity_OutputBitDepth, EFX_FWActive, EFX_FW4, EFX_FW5, (int)EFX_FW2.z);
    // Keep buffer diagnostics available at Strength 0. Normal rendering
    // returns the original source before local gathers or compositing.
    const bool strengthActive = (EFX_Clarity_Strength > 0.0) || (debugMode >= 6 && debugMode <= 8);
    if (!strengthActive)
    {

        // Strength 0 makes the effect contribution neutral. Return the source
        // directly instead of evaluating blend modes that cannot change it.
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
        return EFX_DebugOutputCached(src, src, finalColor, debugMode, 0.0.xxx, uv, EFX_FWActive,
                               depthState.layer, depthState.nearBound, depthState.farBound,
                               depthState.cull, depthState.usable, screenshotState);
    }

    const float lumaC = EFX_Luma(src.rgb);
    // Shared Intensity response scale: a direct, always-visible response
    // multiplier on top of Strength (0.25x at 0, exactly 1.0x - the
    // shipped behavior - at the 0.5 reference, 1.75x at 1). Every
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
        // Octave Punch combines local gathers at the base spacing and
        // four times that spacing. Radius weights the coarse band; the
        // shared Halo Balance curve shapes the combined response. Disagreement
        // between the bands reduces the enhancement where their local
        // structure is inconsistent.
        float3 fineRGB = EFX_RingGather(ReShade::BackBuffer, uv, spacing, quality, 1.0,
                                        EFX_Clarity_EdgeProtection, gatherDepthEdge, gatherCenterDepth, src.rgb);
        float3 coarseRGB = EFX_RingGather(ReShade::BackBuffer, uv, spacing * 4.0, quality, 1.0,
                                          EFX_Clarity_EdgeProtection, gatherDepthEdge, gatherCenterDepth, src.rgb);
        float fineLuma = EFX_Luma(fineRGB);
        float coarseLuma = EFX_Luma(coarseRGB);
        float coarseWeight = lerp(0.35, 0.65, saturate(EFX_Clarity_Radius / 8.0));
        bandLuma = lerp(fineLuma, coarseLuma, coarseWeight);
        // Use the same shaped mask and midtone key as the other methods.
        // This keeps Halo Balance active for the two-scale implementation.
        shapedMask = EFX_Clarity_ShapedMask(lumaC, bandLuma);
        midKey = EFX_Clarity_MidKey(lumaC);
        // Band-disagreement confidence: retain the response when the
        // center-to-band deviation is larger than the difference between
        // the fine and coarse bands. An exponential falloff further reduces
        // enhancement where the two scales disagree.
        float deviation = abs(lumaC - bandLuma);
        float bandDisagreement = abs(coarseLuma - fineLuma);
        float guidedA = deviation / (deviation + bandDisagreement * 4.0 + 1.0e-4);
        float suppression = exp2(-bandDisagreement * 6.0) * guidedA;
        outLuma = lumaC + EFX_Clarity_Strength * midKey * suppression * responseGain
                 * EFX_Clarity_DeviationSigmoid(shapedMask - 0.5, EFX_Clarity_DetailSigmoid);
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
            outLuma = lumaC + EFX_Clarity_Strength * midKey * responseGain
                     * EFX_Clarity_DeviationSigmoid(shapedMask - 0.5, EFX_Clarity_DetailSigmoid);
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
    // Binary presence skips local grain outside the effective contribution;
    // EFX_CompositeMasked applies depth region and opacity exactly once.
    // Build local grain state only when the effect contributes to this pixel.
    const bool grainNeeded = EFX_Clarity_OverrideGrain && region > 0.0 && opacity > 0.0 && debugMode < 6;
    // The only state that consumes a grain state here is the local override, and
    // the kernel then resolves every field from the local sliders, so the
    // Framework grain texels are never read: zeros are passed unconditionally.
    float4 EFX_FW10 = 0.0.xxxx;
    float4 EFX_FW11 = 0.0.xxxx;
    const EFX_GrainState grainState = EFX_Kernel_GrainState(EFX_Clarity_OverrideGrain, EFX_Clarity_Grain, EFX_Clarity_GrainAmount, EFX_Clarity_GrainSize,
                                                            EFX_Clarity_GrainAnchor, EFX_Clarity_GrainShadowReach, EFX_Clarity_GrainHighlightReach,
                                                            EFX_Clarity_GrainDecorrelation, EFX_Clarity_GrainAnimationSpeed, EFX_FWActive, EFX_FW10, EFX_FW11);

    float3 grainDelta = EFX_Kernel_FilmGrainDelta(EFX_Clarity_OverrideGrain, grainState, pos.xy, raw.rgb,
                                                        grainNeeded ? 1.0 : 0.0,
                                                        EFX_Clarity_Timer * 0.001, debugMode);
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
            // Scope to the actual composited contribution: depth coverage multiplied by opacity.

            // The shared helper skips zero-contribution pixels and blends partial coverage once.

            finalColor = EFX_Kernel_DebandDitherScoped(finalColor, uv, pos.xy, ddState,

                                                        debugMode, 9,

                                                        saturate(region) * saturate(opacity));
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

    return EFX_DebugOutputCached(src, raw, finalColor, debugMode, 0.0.xxx, uv, EFX_FWActive,
                           depthState.layer, depthState.nearBound, depthState.farBound,
                           depthState.cull, depthState.usable, screenshotState);
}

technique EchelonFX_Clarity <
    enabled = false;
    ui_label = "EchelonFX | Clarity";
    ui_tooltip =
        "****************************************************************\n"
        "*                                                              *\n"
        "*                     EchelonFX | Clarity                      *\n"
        "*                                                              *\n"
        "****************************************************************\n"
        "\n"
        "Description:\n"
        "Enhances local contrast and midtone detail with selectable\n"
        "spatial processing methods.\n"
        "\n"
        "Implementations:\n"
        "1. Blend-Curve Clarity: Shapes local contrast with a\n"
        "   blend-curve response.\n"
        "\n"
        "2. Midtone-Keyed Gather: Concentrates the detail response\n"
        "   around midtone regions.\n"
        "\n"
        "3. Octave Punch: Combines responses from multiple spatial\n"
        "   scales to strengthen local detail contrast.\n"
        "\n"
        "Usage:\n"
        "Quality changes spatial support and halo suppression; it does\n"
        "not change the selected implementation.\n"
        "\n"
        "****************************************************************";
    ui_category_order = "Clarity\0Blending\0Film Grain\0Depth Buffer\0Debanding & Dithering\0Debug\0";
>
{
    pass Composite { VertexShader = PostProcessVS; PixelShader = EFX_Clarity_Pixel; }
}
