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

EchelonFX | Local Contrast

Enhances local contrast with edge-aware, noise-aware, and multiscale processing
methods.

===============================================================================*/

#include "../Core/EchelonFX_Kernel.fxh"
#include "../Core/EchelonFX_QualityScaling.fxh"
#include "../Core/EchelonFX_FilmGrain.fxh"
#include "../Core/EchelonFX_DetailAnalysis.fxh"

// Low-resolution block statistics for the Adaptive Block-Range Normalization
// implementation (4): R = block min luma, G = block max luma, B unused; the
// neutral sentinel written while the statistics are not needed is 0.5 in
// R/G/B with A = 1.

// Fixed quarter-resolution storage; the analyzed block size is a
// runtime loop scaled by the Quality selector, so quality does not change
// texture descriptors. Transient per-frame data, pooled.
// Extended-range contract: the half-precision (RGBA16F) store preserves the
// measured luma range unclamped, so on scRGB/HDR10 content (pixel values
// above 1.0, and slightly negative out-of-gamut luma) the block bounds stay
// representative and the normalization maps the real measured range; SDR
// backbuffers additionally gain finer bound precision (half-precision float
// statistics instead of 8-bit quantized bounds).
texture EFX_LC_BlockStats < pooled = true; > { Width = (BUFFER_WIDTH + 3) / 4; Height = (BUFFER_HEIGHT + 3) / 4; Format = RGBA16F; };
sampler2D EFX_LC_BlockStatsSampler { Texture = EFX_LC_BlockStats; AddressU = CLAMP; AddressV = CLAMP; MinFilter = LINEAR; MagFilter = LINEAR; };

/*
 * Local Contrast group — Implementation first, Quality second.
 */
uniform int EFX_LC_Implementation <
    ui_category = "Local Contrast"; ui_label = "Implementation"; ui_type = "combo";
    ui_items = "Local Contrast\0Contrast-Adaptive Detail Clamp\0Noise-Aware Detail Recovery\0Amplitude-Gated Contrast\0Edge-Protective Kuwahara\0Adaptive Block-Range Normalization\0Exposure-Fusion Contrast\0";
    ui_tooltip =
        "Selects guided residual, adaptive edge/noise control,\n"
        "sector-based Kuwahara, block-range normalization and\n"
        "exposure fusion. Block-range mode uses local min/max\n"
        "bounds, not histogram equalization.\n";
 ui_category_closed = 1;> = 0;

// Translate the ranked UI selection to the original shader implementation ID.
int EFX_LC_Implementation_Stable()
{
    const int selected = EFX_LC_Implementation;
    switch (selected)
    {
        case 0: return 0;
        case 1: return 1;
        case 2: return 2;
        case 3: return 5;
        case 4: return 3;
        case 5: return 4;
        case 6: return 6;
        default: return selected;
    }
}
#define EFX_LC_Implementation EFX_LC_Implementation_Stable()


uniform int EFX_LC_Quality <
    ui_category = "Local Contrast"; ui_label = "Quality"; ui_type = "combo";
    ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0";
    ui_tooltip =
        "Controls sampling quality for this effect. Higher tiers\n"
        "increase sample density or filter detail where supported,\n"
        "at higher GPU cost. Global follows Framework Quality.\n"
        "";
> = 1;

uniform float EFX_LC_Strength < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Local Contrast"; ui_label = "Strength"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05;
    ui_tooltip =
        "Detail amplification applied to the wide-radius contrast\n"
        "residual; each implementation shapes the gain differently.\n"
        "0 is exactly neutral for every implementation in every\n"
        "blend mode: the composite returns the untouched source\n"
        "before any analysis neighborhood, response math or\n"
        "composite work runs (the small quarter-resolution\n"
        "statistics pass still writes its neutral sentinel).\n"
        "";
> = 0.4;
uniform float EFX_LC_Intensity < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Local Contrast"; ui_label = "Intensity"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05;
    ui_tooltip =
        "Scales the response of each local-contrast method on top\n"
        "of Strength. 0.5 is the neutral response.\n"
        "";
> = 0.5;

uniform float EFX_LC_DetailRadius < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Local Contrast"; ui_label = "Radius (Pixels)"; ui_min = 0.5; ui_max = 4.0; ui_step = 0.5;
    ui_tooltip =
        "Scales the pixel offsets of the analysis neighborhood for\n"
        "every implementation except Adaptive Block-Range\n"
        "Normalization (which uses fixed quarter-resolution block\n"
        "instead). 1.0 is a classic per-texel neighborhood; larger\n"
        "values widen the contrast band the enhancement reacts to,\n"
        "shifting from fine texture toward large-scale local\n"
        "contrast.\n"
        "";
> = 1.5;

uniform float EFX_LC_Detail < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Local Contrast"; ui_label = "Detail"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05;
    ui_tooltip =
        "Balances fine texture against broader tonal structure.\n"
        "Each implementation applies the control to its own detail\n"
        "or analysis range. The guided Local Contrast mode runs\n"
        "an axial-only analysis at Performance and has no Detail\n"
        "response there; the other modes keep their own\n"
        "(clamp-margin, noise-gate, Kuwahara, block-range,\n"
        "fusion-prior) response.\n"
        "";
> = 0.5;

uniform int EFX_LC_TonalEdgeHeader < ui_type = "radio"; ui_category = "Local Contrast"; ui_label = " "; ui_text = "\nLocal Contrast : Tonal Targeting & Edge Protection"; ui_tooltip =
        "Section label, not a functional control. The settings\n"
        "below limit local contrast by luminance and protect strong\n"
        "edges.\n"
        ""; > = 0;

uniform float EFX_LC_EdgeProtection < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Local Contrast"; ui_label = "Edge Protection"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05;
    ui_tooltip =
        "Controls edge and halo suppression in implementations that\n"
        "use edge gating. Block-Range and Exposure-Fusion use their\n"
        "tonal and exposure-based protection.\n"
        "";
> = 0.5;

uniform float EFX_LC_HighlightThreshold < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Local Contrast"; ui_label = "Highlight Threshold"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.02;
    ui_tooltip =
        "Luma above which the enhancement fades out over a soft\n"
        "knee (up to 0.2 wide, clamped to the remaining bright\n"
        "range at high thresholds), protecting blown highlights\n"
        "from over-amplification. 1.0 disables highlight\n"
        "protection; lower values protect more of the bright range.\n"
        "";
> = 0.8;

uniform float EFX_LC_ShadowThreshold < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Local Contrast"; ui_label = "Shadow Threshold"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.02;
    ui_tooltip =
        "Luma below which the enhancement fades in over a soft knee\n"
        "(up to 0.2 wide, clamped to the remaining dark range at\n"
        "low thresholds), protecting crushed shadows from noise\n"
        "amplification. 0.0 disables shadow protection; higher\n"
        "values protect more of the dark range.\n"
        "";
> = 0.2;

// Blending group (Override toggle first; inherits the framework globals while OFF).
uniform bool EFX_LC_OverrideBlend < ui_category = "Blending"; ui_category_toggle = 1; ui_label = "Override Blending Mode"; ui_tooltip =
        "When enabled, this effect uses its local Blend Mode and\n"
        "Opacity. Otherwise, it follows the Framework blending\n"
        "settings.\n"
        "";  ui_category_closed = 1;> = false;

uniform int EFX_LC_Blend <
    ui_category = "Blending"; ui_label = "Blend Mode"; ui_type = "combo";
    ui_items = "Normal\0Add\0Screen\0Multiply\0Overlay\0Soft Light\0Hard Light\0Difference\0Lighten\0Darken\0Color Dodge\0Color Burn\0Exclusion\0Hue\0Saturation\0Color\0Luminosity\0Linear Burn\0Linear Dodge\0Vivid Light\0Linear Light\0Pin Light\0Hard Mix\0";
    ui_tooltip =
        "Selects how this effect is composited with the source\n"
        "image. Normal uses the standard effect composite; other\n"
        "modes apply the selected blend operation.\n"
        "";
> = 0;

uniform float EFX_LC_Opacity < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Blending"; ui_label = "Opacity"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05;
    ui_tooltip =
        "Final mix between the game image and the enhanced result.\n"
        "";
> = 1.0;

uniform bool EFX_LC_OverrideGrain <
    ui_category = "Film Grain";
    ui_category_toggle = 1;
    ui_label = "Override Film Grain";
    ui_tooltip =
        "When enabled, this effect uses its local Film Grain\n"
        "settings within its active region. Otherwise, it follows\n"
        "the Framework grain settings.\n"
        "";
 ui_category_closed = 1;> = false;
uniform int EFX_LC_Grain <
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
uniform float EFX_LC_GrainAmount < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Film Grain"; ui_label = "Film Grain Amount"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_tooltip =
        "LOCAL override of the framework's Film Grain Amount - only\n"
        "active when Override Film Grain is enabled. Strength of\n"
        "the grain (0 bypasses before any noise evaluation).\n"
        "";
> = 0.0;
uniform float EFX_LC_GrainSize < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Film Grain"; ui_label = "Film Grain Size"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.05;
    ui_tooltip =
        "LOCAL override of the framework's Film Grain Size - only\n"
        "active when Override Film Grain is enabled. Grain cell\n"
        "size in pixels.\n"
        "";
> = 1.0;
uniform float EFX_LC_GrainAnchor < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Film Grain"; ui_label = "Grain Anchor"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_tooltip =
        "LOCAL override of the framework's Grain Anchor - only\n"
        "active when Override Film Grain is enabled. The luminance\n"
        "the grain response is centered on.\n"
        "";
> = 0.18;
uniform float EFX_LC_GrainShadowReach < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Film Grain"; ui_label = "Grain Shadow Reach"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_tooltip =
        "LOCAL override of the framework's Grain Shadow Reach -\n"
        "only active when Override Film Grain is enabled. How far\n"
        "below the anchor the grain response fades out.\n"
        "";
> = 0.18;
uniform float EFX_LC_GrainHighlightReach < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Film Grain"; ui_label = "Grain Highlight Reach"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_tooltip =
        "LOCAL override of the framework's Grain Highlight Reach -\n"
        "only active when Override Film Grain is enabled. How far\n"
        "above the anchor the grain response fades out.\n"
        "";
> = 0.5;
uniform float EFX_LC_GrainDecorrelation < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Film Grain"; ui_label = "Grain Color Decorrelation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05;
    ui_tooltip =
        "LOCAL override of the framework's Grain Color\n"
        "Decorrelation - only active when Override Film Grain is\n"
        "enabled. Mix between monochrome grain and independent\n"
        "per-channel dye-layer grain.\n"
        "";
> = 0.0;

uniform float EFX_LC_GrainAnimationSpeed < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Film Grain"; ui_label = "Grain Animation Speed";
    ui_min = 0.0; ui_max = 4.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the Framework Grain Animation Speed.\n"
        "0 freezes the selected pattern; 1 is nominal; higher values\n"
        "accelerate its flicker or shimmer. Used only while Override\n"
        "Film Grain is enabled.";
> = 1.0;

// Depth Buffer group (Override toggle first; inherits the framework globals while OFF).
// Per-effect runtime source uniforms (the suite-wide frame-sources contract:
// each effect declares its own hidden source uniforms - ReShade merges nothing;
// bufready_depth is silently dropped on ReShade 5.0+, so EFX_LC_DepthAvailable is
// only the 4.x framework-off fallback - the live depth-presence verdict comes
// from the framework control texture).
uniform float EFX_LC_Timer < source = "timer"; hidden = true; >;
uniform int   EFX_LC_FrameCount < source = "framecount"; hidden = true; >;
uniform bool  EFX_LC_DepthAvailable < source = "bufready_depth"; hidden = true; >;
uniform bool  EFX_LC_OverrideDepth < ui_category = "Depth Buffer"; ui_category_toggle = 1; ui_label = "Override Depth Buffer"; ui_tooltip =
        "When enabled, this effect uses its local Depth Range\n"
        "settings. Otherwise, it follows the Framework depth\n"
        "settings.\n"
        "";  ui_category_closed = 1;> = false;
uniform int   EFX_LC_DepthLayer < ui_category = "Depth Buffer"; ui_label = "Depth Range"; ui_type = "combo"; ui_items = "Full Screen\0Foreground\0Midground\0Background\0Midground + Background\0Custom Range\0"; ui_tooltip =
        "Limits where the effect renders, in ReShade normalized\n"
        "linearized depth.\n"
        ""; > = 0;
uniform float EFX_LC_DepthNear < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Near Depth Layer"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip =
        "Near culling point for the Custom Range preset.\n"
        ""; > = 0.0;
uniform float EFX_LC_DepthFar < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Far Depth Layer"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip =
        "Far culling point for the Custom Range preset.\n"
        ""; > = 1.0;
uniform float EFX_LC_DepthCull < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Culling Softness"; ui_min = 0.0; ui_max = 0.25; ui_step = 0.005; ui_tooltip =
        "Width of the smooth transition at both culling points.\n"
        ""; > = 0.02;

// Debanding & Dithering group (Override toggle first; inherits the framework globals while OFF).
uniform bool EFX_LC_OverrideDD < ui_category = "Debanding & Dithering"; ui_category_toggle = 1; ui_label = "Override Debanding & Dithering"; ui_tooltip =
        "When enabled, this effect uses its local debanding and\n"
        "dithering settings within its active region. Otherwise, it\n"
        "follows the Framework settings.\n"
        "";  ui_category_closed = 1;> = false;
uniform int EFX_LC_DebandMode < ui_category = "Debanding & Dithering"; ui_label = "Debanding System"; ui_type = "combo"; ui_items = "Off\0Standard\0Advanced\0"; ui_tooltip =
        "Per-effect counterpart of the framework's 'Debanding\n"
        "system' selector, applied to this effect's composite\n"
        "output only while 'Override Debanding & Dithering' is\n"
        "enabled. Off costs nothing; Standard runs one neighborhood\n"
        "pass at the resolved sampling quality; Advanced runs two\n"
        "passes, the second at a doubled radius, for wider banding\n"
        "steps.\n"
        ""; > = 0;
uniform float EFX_LC_DebandStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Debanding Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Per-effect counterpart of the framework's 'Debanding\n"
        "strength' slider: how far threshold-accepted neighborhood\n"
        "evidence may pull this effect's output toward the local\n"
        "average. Applies only while 'Override Debanding &\n"
        "Dithering' is enabled.\n"
        ""; > = 0.75;
uniform float EFX_LC_DebandThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Banding Detection Threshold"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.05; ui_tooltip =
        "Per-effect counterpart of the framework's 'Banding\n"
        "detection threshold' slider, in LSB units of the resolved\n"
        "output bit depth: samples within this distance count as\n"
        "banding evidence, anything beyond is preserved as detail.\n"
        "Applies only while 'Override Debanding & Dithering' is\n"
        "enabled.\n"
        ""; > = 1.0;
uniform int EFX_LC_DebandSampling < ui_category = "Debanding & Dithering"; ui_label = "Sampling Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip =
        "Per-effect counterpart of the framework's 'Sampling\n"
        "quality' selector: Performance and Balanced sample 4 taps\n"
        "in one iteration, Quality and Ultra run two iterations (8\n"
        "taps) with Ultra fading acceptance smoothly. Global\n"
        "follows the shared quality level of the 'EchelonFX |\n"
        "Framework' effect. Applies only while 'Override Debanding\n"
        "& Dithering' is enabled.\n"
        ""; > = 4;
uniform int EFX_LC_DitherMode < ui_category = "Debanding & Dithering"; ui_label = "Dithering System"; ui_type = "combo"; ui_items = "Off\0Ordered\0Blue Noise\0"; ui_tooltip =
        "Per-effect counterpart of the framework's 'Dithering\n"
        "system' selector, applied to this effect's composite\n"
        "output after debanding: Off, Ordered (deterministic 8x8\n"
        "Bayer) or Blue Noise (the framework-shared original\n"
        "high-pass-ranked dither tile, point-sampled and tiled).\n"
        ""; > = 0;
uniform float EFX_LC_DitherStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Dithering Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Per-effect counterpart of the framework's 'Dithering\n"
        "strength' slider: 1.0 is the classic full-scale dither\n"
        "(+/- 0.5 LSB of the resolved output bit depth). Applies\n"
        "only while 'Override Debanding & Dithering' is enabled.\n"
        ""; > = 1.0;
uniform int EFX_LC_OutputBitDepth < ui_category = "Debanding & Dithering"; ui_label = "Output Bit Depth"; ui_type = "combo"; ui_items = "Auto\06-bit\08-bit\010-bit\016-bit\0"; ui_tooltip =
        "Per-effect counterpart of the framework's 'Output bit\n"
        "depth' selector: Auto follows ReShade's runtime\n"
        "back-buffer format (reported back-buffer depth, 10 bits on\n"
        "the HDR10 encodings, half an FP16 mantissa step on scRGB);\n"
        "the manual entries override the detection. Applies only\n"
        "while 'Override Debanding & Dithering' is enabled.\n"
        ""; > = 0;

// Debug group (last).
uniform int EFX_LC_Debug <
    ui_category = "Debug"; ui_label = "Debug View"; ui_type = "combo";
    ui_items = "Normal\0Split Screen A/B\0Raw Effect\0Absolute Difference\0Signed Contribution\0Depth Buffer\0Detail / Luma Mask\0Banding Detection\0Debanding Contribution\0Dithering Signal\0";
    ui_tooltip =
        "Selects diagnostic views for the detail residual, noise\n"
        "gate, Kuwahara mask, block-range gain, fusion weights, depth,\n"
        "and debanding/dithering.\n"
        "";
 ui_category_closed = 1;> = 0;

// ---------------------------------------------------------------------------
// Shared contract helpers (file-local implementation support, not framework
// systems).
// ---------------------------------------------------------------------------

// Bind the effect's highlight and shadow thresholds to the shared tone gate.
float EFX_LC_ToneGate(float lumaCenter)
{
    return EFX_ToneGate(lumaCenter, EFX_LC_HighlightThreshold, EFX_LC_ShadowThreshold);
}

// Smooth amplitude response: it rises from the near-noise floor (1/255)
 // to a peak around 7/255, then eases to half gain by 21/255. The smooth
 // falloff avoids a hard response change in textured regions.
float EFX_LC_AmplitudeGain(float amplitude, float peak)
{
    const float bandA = 1.0 / 255.0;
    const float bandB = 7.0 / 255.0;
    const float bandC = 21.0 / 255.0;
    float x = saturate((amplitude - bandA) / max(bandB - bandA, EFX_EPSILON));
    float rise = 0.5 - 0.5 * cos(x * 3.14159265); // quarter-wave cosine ramp: 0 -> peak
    float fall = 0.75 + 0.25 * cos(saturate((amplitude - bandB) / max(bandC - bandB, EFX_EPSILON)) * 3.14159265); // peak -> half peak
    return (amplitude >= bandC) ? (peak * 0.5) // settle at half the peak
                                : (rise * fall * peak);
}

// ---------------------------------------------------------------------------
// Pass 1: block statistics for the block-range normalization implementation. Quarter-resolution
// storage; each stat texel summarizes a quality-scaled BLOCK x BLOCK source
// region. Neutral output while another implementation is selected.
// ---------------------------------------------------------------------------
float4 EFX_LC_StatsPixel(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    // The block-range statistics are consumed only by the block-range
    // normalization implementation; any other selection writes the neutral
    // sentinel before touching the control texture (the uniform early-out is
    // hoisted above the fetches).
    if (EFX_LC_Implementation != 4) return float4(0.5, 0.5, 0.5, 1.0);
    // Texels 0 and 2 are fetched (the kernel-only 0+2 contract for non-depth-
    // resolving passes); texel 1 is not consumed by this pass.
    float4 EFX_FW0 = EFX_Kernel_Texel(0);
    float4 EFX_FW2 = EFX_Kernel_Texel(2);
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_LC_FrameCount);
    const int debugMode = EFX_Kernel_Debug(EFX_LC_Debug, EFX_FWActive, (int)EFX_FW2.a);
    // Strength 0 skips the block scan; diagnostic view 6 keeps it active. The
    // fixed technique still schedules this quarter-resolution pass, which
    // writes a neutral sentinel whenever the statistics are not needed.
    // [branch]: uniform-coherent gate; the block scan below stays skipped
    // outside its diagnostic view.
    [branch] if (!(EFX_LC_Strength > 0.0) && debugMode != 6)
        return float4(0.5, 0.5, 0.5, 1.0);
    // Resolve the effective quality exactly like the main pass so the trailing
    // Global entry follows the framework quality level (reading the raw uniform
    // would treat Global as an extra tier above Ultra).
    const int statsQuality = EFX_Kernel_Quality(EFX_LC_Quality, EFX_FWActive, (int)EFX_FW2.z, EFX_KERNEL_QUALITY);
    int block = (statsQuality == 3) ? 10
              : ((statsQuality == 2) ? 8
              : ((statsQuality == 1) ? 6 : 4));
    float halfBlock = (float)block * 0.5;
    // Initialize extrema to the finite RGBA16F representable endpoints.
    float lmin = 65504.0;
    float lmax = -65504.0;
    [loop]
    for (int y = 0; y < block; ++y)
    {
        [loop]
        for (int x = 0; x < block; ++x)
        {
            float2 offset = (float2(float(x), float(y)) - halfBlock + 0.5) * ReShade::PixelSize;
            float l = EFX_Luma(EFX_SampleColor(uv + offset).rgb);
            lmin = min(lmin, l);
            lmax = max(lmax, l);
        }
    }
    // Preserve measured bounds in RGBA16F, including extended-range luma
    // above 1.0 and slightly negative out-of-gamut values.
    return float4(lmin, lmax, 0.0, 1.0);
}

// ---------------------------------------------------------------------------
// Pass 2: main composite.
// ---------------------------------------------------------------------------
float4 EFX_LC_Pixel(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    float4 src = EFX_SampleColor(uv);
    // EchelonFX framework control resolution: each per-system Override toggle
    // routes that system to this effect's own uniforms; otherwise the global
    // values published by the "EchelonFX | Framework" effect apply. When the
    // framework is not running, the shipped EchelonFX defaults keep
    // rendering identical.
    float4 EFX_FW0 = EFX_Kernel_Texel(0);
    float4 EFX_FW1 = EFX_Kernel_Texel(1);
    float4 EFX_FW2 = EFX_Kernel_Texel(2);
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_LC_FrameCount);
    // Centralized depth-range resolution: the per-effect Override toggle routes
    // to this effect's own uniforms, otherwise the framework globals apply
    // through the shared
    // EFX_Kernel_DepthState / EFX_Kernel_DepthGate contract in the kernel header.
    const EFX_DepthState depthState = EFX_Kernel_DepthState(EFX_LC_OverrideDepth, EFX_LC_DepthLayer, EFX_LC_DepthNear, EFX_LC_DepthFar, EFX_LC_DepthCull, EFX_LC_DepthAvailable, EFX_FWActive, EFX_FW0, EFX_FW1);
    const int blendMode = EFX_Kernel_PickI(EFX_LC_OverrideBlend, EFX_LC_Blend, EFX_FWActive, (int)EFX_FW2.x, EFX_KERNEL_BLEND_MODE);
    const float opacity = EFX_Kernel_PickF(EFX_LC_OverrideBlend, EFX_LC_Opacity, EFX_FWActive, EFX_FW2.y, EFX_KERNEL_OPACITY);
    const int quality = EFX_Kernel_Quality(EFX_LC_Quality, EFX_FWActive, (int)EFX_FW2.z, EFX_KERNEL_QUALITY);
    int debugMode = EFX_Kernel_Debug(EFX_LC_Debug, EFX_FWActive, (int)EFX_FW2.a);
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
    // Debanding & Dithering resolution through the shared kernel contract.
    // Pooled Debanding & Dithering control-texel fetches (the Sharpening
    // composite's form): texels 4/5 are consumed only while Override DD is
    // enabled or a shared DD diagnostic view is selected, so their fetches
    // fold into that condition - the default configuration skips two control
    // fetches per pixel (bit-identical: the state the skipped fetches would
    // resolve is never consumed).
    // Resolve DD controls only for an active local application or an explicit preview.
    const bool ddPreview = (debugMode >= 7 && debugMode <= 9);
    const bool ddApply = EFX_LC_OverrideDD && EFX_LC_Strength > 0.0 && opacity > 0.0
                     && debugMode != 6;
    const bool ddNeeded = ddPreview || ddApply;
    // The Framework DD texels: every texel-5 field resolves from the local
    // controls while the override is on, but texel 4.w carries the shared
    // sampling-quality tier that a local Global sampling selection follows
    // through the kernel's two-hop resolution - so texel 4 is also fetched
    // while the override runs with Sampling at Global. Texel 5 is read only
    // by the override-off diagnostic preview of the framework stage.
    const bool ddLocalGlobalSampling = EFX_LC_OverrideDD
        && clamp(EFX_LC_DebandSampling, 0, EFX_QUALITY_GLOBAL) == EFX_QUALITY_GLOBAL;
    float4 EFX_FW4 = 0.0.xxxx;
    float4 EFX_FW5 = 0.0.xxxx;
    [branch] if (ddNeeded && (!EFX_LC_OverrideDD || ddLocalGlobalSampling))
    {
        EFX_FW4 = EFX_Kernel_Texel(4);
    }
    [branch] if (ddNeeded && !EFX_LC_OverrideDD)
    {
        EFX_FW5 = EFX_Kernel_Texel(5);
    }
    const EFX_DebandDitherState ddState = EFX_Kernel_DebandDitherState(EFX_LC_OverrideDD, EFX_LC_DebandMode, EFX_LC_DebandStrength, EFX_LC_DebandThreshold, EFX_LC_DebandSampling, EFX_LC_DitherMode, EFX_LC_DitherStrength, EFX_LC_OutputBitDepth, EFX_FWActive, EFX_FW4, EFX_FW5, (int)EFX_FW2.z);
    // Pass-through fast path (single-exit form): at Strength 0 - outside the
    // own diagnostic view(s), which keep their full computation for tuning -
    // the response is provably zero, so the kernel body below is skipped
    // entirely: the analysis fetch, the response math, the limiter chain, the
    // local grain and the composite (bit-identical fast path to the source:
    // the layer starts out as the source and the region as zero, so an
    // artistic blend mode would otherwise recompose the untouched source with
    // itself - Add doubles it, Multiply squares it)
    // (the small quarter-resolution statistics pass still writes its neutral
    // sentinel).
    // The bypass shares the full path's one Debanding & Dithering stage and
    // one debug compositor: the scoped stage is a no-op on normal output
    // (scope 0), while the shared diagnostic views keep their full-frame
    // on-demand preview through the same stage in both override states.
    const bool bypass = !(EFX_LC_Strength > 0.0) && debugMode != 6;
    float4 raw = src;
    float4 finalColor = src;
    float region = 0.0;
    float3 diagnostic = 0.0.xxx;

    [branch] if (!bypass)
    {
        float2 px = ReShade::PixelSize * EFX_LC_DetailRadius * EFX_QualityScale(quality);
        float3 c = src.rgb;
        float lumaC = EFX_Luma(c);
        float amount = EFX_LC_Strength;
        float toneGate = EFX_LC_ToneGate(lumaC);
        // Shared Intensity response scale: a direct, always-visible response
        // multiplier on top of Strength (0.25x at 0, exactly 1.0 - the shipped
        // behavior - at the 0.5 reference, 1.75x at 1). Every implementation
        // consumes it; each branch adds its own response character on top.
        float responseGain = lerp(0.25, 1.75, EFX_LC_Intensity);
        // Edge Protection scales edge-aware suppression. Implementations 1-2
        // use this coefficient directly; guided filtering, block-range
        // normalization, Kuwahara and exposure fusion apply their own edge handling.
        float edgeCoeff = max(0.0, 0.7 + (EFX_LC_EdgeProtection - 0.5) * 4.0);
        float3 result = c;

        // Strength and Implementation are draw-uniform. Strength 0 returns
        // earlier except in diagnostic view 6. Block-range normalization reads
        // its own block statistics; the other implementations consume the shared
        // pixel neighborhood. Zero-initialized tap outputs are read only when
        // their producer runs.
        const bool lcResponse = (amount > 0.0) || (debugMode == 6);
        float3 n3 = 0.0.xxx, s3 = 0.0.xxx, e3 = 0.0.xxx, w3 = 0.0.xxx;
        float3 ne3 = 0.0.xxx, nw3 = 0.0.xxx, se3 = 0.0.xxx, sw3 = 0.0.xxx;
        float3 average = 0.0.xxx;
        float3 axialSum = 0.0.xxx;
        float4 axialLuma = 0.0.xxxx;
        float4 diagLuma = 0.0.xxxx;
        float lumaMin = 0.0;
        float lumaMax = 0.0;
        float3 lcRing1Average = 0.0.xxx;   // per-band means returned by the shared fetch;
        float3 lcDilatedAverage = 0.0.xxx; // consumed by the Kuwahara band blend (the
                                           // amplitude-gated path consumes the total
                                           // weighted mean, not these per-band values)
        float3 highPass = 0.0.xxx;
        float localContrast = 0.0;
        float axialLumaMin = 0.0;
        float axialLumaMax = 0.0;
        float3 lo = 0.0.xxx;
        float3 hi = 0.0.xxx;
        float contrast = 0.0;
        if (lcResponse && EFX_LC_Implementation != 4)
        {
            // Shared neighborhood fetch: every tap color is returned so the axial and
            // diagonal envelopes below reuse them in-register (no re-sampling).
            // Impl 4 (block-range normalization) reads the quarter-res block statistics instead, so it
            // never pays the 4-24-tap fetch.
            EFX_RingNeighborhood(uv, px, quality, EFX_LC_Detail, average, axialSum, axialLuma, diagLuma,
                                 n3, s3, e3, w3, ne3, nw3, se3, sw3, lumaMin, lumaMax,
                                 lcRing1Average, lcDilatedAverage);
            // Impl-scoped envelopes (uniform-coherent selector gates; the fetch above
            // stays common because every non-block-range implementation reads its taps, but
            // each derived envelope below feeds only ONE implementation family, so
            // gating it on the selector folds the unused min/max chains out for the
            // others instead of keeping them live on every composite pixel):
            //   highPass + axial color envelope + scalar contrast -> the unsharp
            //     family (implementations 0-2; 0 consumes only highPass, 1-2 the
            //     full envelope set), plus the debug-6 residual diagnostic seed;
            //   axial luma extremes -> the Kuwahara halo estimate (implementation 3).
            // Bit-identical for every consumer: the expressions and their values are
            // unchanged, they are only computed where a consumer exists (the
            // zero-initialized fallbacks keep their "read only behind the assigning
            // predicate" contract).
            if (EFX_LC_Implementation <= 2)
            {
                highPass = c - average;
                localContrast = abs(axialLuma.x - axialLuma.y) + abs(axialLuma.z - axialLuma.w);
                // Axial color envelope (center + four axial taps; the shipped footprint),
                // built from the neighborhood's returned taps.
                lo = min(c, min(min(n3, s3), min(e3, w3)));
                hi = max(c, max(max(n3, s3), max(e3, w3)));
                contrast = max(max(hi.r - lo.r, hi.g - lo.g), hi.b - lo.b);
                if (debugMode == 6)
                    diagnostic = saturate(abs(EFX_Luma(highPass)) * 8.0).xxx;
            }
            if (EFX_LC_Implementation == 3)
            {
                axialLumaMin = min(lumaC, min(min(axialLuma.x, axialLuma.y), min(axialLuma.z, axialLuma.w)));
                axialLumaMax = max(lumaC, max(max(axialLuma.x, axialLuma.y), max(axialLuma.z, axialLuma.w)));
            }
        }

        // [branch]: uniform implementation selector - exactly one arm's
        // gathers and response run (a flatten would evaluate every arm's
        // work and keep one result). The selector is draw-uniform, so the
        // branch never diverges.
        [branch] if (lcResponse && EFX_LC_Implementation == 0)
        {
            // Guided-detail residual. The local variance controls
            // a = variance / (variance + epsilon): near strong structure a
            // approaches 1 and suppresses amplification; in flatter areas it
            // approaches 0 and preserves the local detail residual. Performance
            // uses the four axial samples; higher tiers add the diagonal samples
            // already returned by the shared neighborhood fetch. Edge Protection
            // increases regularization, and the epsilon floor keeps the reciprocal
            // finite.
            float lumaSum = dot(axialLuma, 1.0.xxxx);
            float lumaSqSum = dot(axialLuma, axialLuma);
            float lumaCount = 4.0;
            if (quality != 0)
            {
                lumaSum += dot(diagLuma, 1.0.xxxx);
                lumaSqSum += dot(diagLuma, diagLuma);
                lumaCount = 8.0;
            }
            const float lumaMean = lumaSum * rcp(lumaCount);
            float localVar = max(lumaSqSum * rcp(lumaCount) - lumaMean * lumaMean, 0.0);
            float epsGF = lerp(0.1, 0.001, saturate(EFX_LC_EdgeProtection));
            // The guided-filter local linear model's closed-form
            // reduction applies because the guide here carries the
            // same signal (the ring span variance), so the shared
            // EFX_GuidedCoefficients solve (EchelonFX_Neighborhood.fxh) reduces to the
            // exact closed form a = localVar / (localVar + eps) with a zero
            // b intercept - materialized directly here so the helper call's dead
            // b half of the solve stays out of this gate's compiled path. The
            // shared core remains the law for every guided-model consumer.
            float guidedA = localVar * rcp(max(localVar + epsGF, EFX_EPSILON));
            // max(., 0.0) is bit-identical at runtime: the guided coefficient is
            // localVar / (localVar + eps) with a positive eps, so 1 - a lies in
            // (0, 1] for every reachable input; the floor only defines the pow at
            // the fp32 rounding edge (a raw pow there can produce NaN).
            float guidedGate = (EFX_LC_EdgeProtection <= 0.0)
                ? 1.0
                : pow(max(1.0 - guidedA, 0.0), lerp(0.4, 1.6, EFX_LC_Intensity));
            result = c + highPass * amount * responseGain * guidedGate * toneGate;
        }
        else if (lcResponse && EFX_LC_Implementation == 1)
        {
            // Contrast-Adaptive Detail Clamp: rational gain falloff on strong
            // edges, clamped to a margin around the local envelope. Intensity
            // scales the response; Detail widens the clamp margin.
            float adaptiveGain = amount * rsqrt(1.0 + contrast * lerp(0.0, 16.0, EFX_LC_EdgeProtection));
            float3 margin = (hi - lo) * lerp(0.03, 0.232, EFX_LC_Detail);
            float edgeGate = saturate(1.0 - localContrast * edgeCoeff);
            result = clamp(c + highPass * adaptiveGain * responseGain * edgeGate * toneGate, lo - margin, hi + margin);
        }
        else if (lcResponse && EFX_LC_Implementation == 2)
        {
            // Noise-Aware Detail Recovery: attenuates amplification in
            // nearly-flat regions where post-process enhancement most visibly
            // magnifies quantization noise. Intensity scales the response;
            // Detail widens the noise gate's transition band and raises its
            // pass threshold (more low-contrast content is rejected as noise
            // at higher Detail), and widens the clamp margin.
            float noiseScale = lerp(0.6, 1.4, EFX_LC_Detail);
            float noiseGate = smoothstep(0.008 * noiseScale, 0.055 * noiseScale, localContrast + contrast * 0.25);
            float adaptiveGain = amount * rsqrt(1.0 + contrast * lerp(0.0, 20.0, EFX_LC_EdgeProtection)) * noiseGate;
            float3 margin = (hi - lo) * lerp(0.03, 0.232, EFX_LC_Detail);
            float edgeGate = saturate(1.0 - localContrast * edgeCoeff);
            result = clamp(c + highPass * adaptiveGain * responseGain * edgeGate * toneGate, lo - margin, hi + margin);
            diagnostic = noiseGate.xxx;
        }
        else if (lcResponse && EFX_LC_Implementation == 3)
        {
            // Edge-Protective Kuwahara: quadrant means weighted by inverse
            // variance so flat sectors dominate and the detail source is
            // edge-respecting by construction; a halo estimate from the axial
            // luma extremes suppresses amplification across contrast boundaries
            // (Kuwahara-unsharp methodology, original implementation). Quality
            // upgrades the variance model (Performance uses an axial-only
            // quadrant proxy, Balanced and above evaluate the canonical
            // quadrant variance over all four members), widens the variance
            // support (the ring-1 luma span joins at Quality) and sharpens the
            // sector selectivity (the sector exponent rises with Intensity and
            // +2 at Ultra; the calibrated variance scale keeps every exponent
            // in its discriminative range).
            float3 qNE, qSE, qSW, qNW;
            float vNE, vSE, vSW, vNW;
            // Variance terms are explicit squared differences (d * d):
            // pow(diff, 2.0) is UNDEFINED for a negative base on the GLSL/SPIR-V
            // backends (it lowers to exp2(2 * log2(diff)) -> NaN), and the sector
            // mean/center and axial luma differences here are signed by nature, so
            // one negative sample poisoned the whole quadrant-weight chain on
            // those APIs. Squaring is defined on every backend and strictly
            // cheaper (no log2/exp2 pair per term).
            if (quality != 0)
            {
                // Diagonal colors reuse the shared neighborhood fetch (identical
                // coordinates; no additional samples).
                qNE = (c + n3 + ne3 + e3) * 0.25;
                qSE = (c + e3 + se3 + s3) * 0.25;
                qSW = (c + s3 + sw3 + w3) * 0.25;
                qNW = (c + w3 + nw3 + n3) * 0.25;
                // True per-quadrant luma variance: E[x^2] - E[x]^2 over the
                // quadrant's own four members (center, its two axial taps and its
                // diagonal tap - every luma already in registers from the shared
                // neighborhood fetch). The quadrant variance treats all orientations
                // equally and tracks diagonal edges correctly (an axial-difference
                // proxy would bias sector selection toward axial structures).
                // E[x^2] - E[x]^2 can round slightly negative on near-constant
                // quadrants in fp32, and pow(negative, exp) is the exact NaN path
                // the comment below warns about - hence the max(var, 0) clamp.
                float lN = axialLuma.x, lS = axialLuma.y, lE = axialLuma.z, lW = axialLuma.w;
                float lNE = diagLuma.x, lNW = diagLuma.y, lSE = diagLuma.z, lSW = diagLuma.w;
                float mNE = 0.25 * (lumaC + lN + lE + lNE);
                float mSE = 0.25 * (lumaC + lE + lS + lSE);
                float mSW = 0.25 * (lumaC + lS + lW + lSW);
                float mNW = 0.25 * (lumaC + lW + lN + lNW);
                vNE = max(0.25 * (lumaC * lumaC + lN * lN + lE * lE + lNE * lNE) - mNE * mNE, 0.0);
                vSE = max(0.25 * (lumaC * lumaC + lE * lE + lS * lS + lSE * lSE) - mSE * mSE, 0.0);
                vSW = max(0.25 * (lumaC * lumaC + lS * lS + lW * lW + lSW * lSW) - mSW * mSW, 0.0);
                vNW = max(0.25 * (lumaC * lumaC + lW * lW + lN * lN + lNW * lNW) - mNW * mNW, 0.0);
            }
            else
            {
                // Performance: axial-only quadrant approximations (3 taps each).
                qNE = (c + n3 + e3) / 3.0;
                qSE = (c + e3 + s3) / 3.0;
                qSW = (c + s3 + w3) / 3.0;
                qNW = (c + w3 + n3) / 3.0;
                float dNE = EFX_Luma(qNE) - lumaC;
                float dSE = EFX_Luma(qSE) - lumaC;
                float dSW = EFX_Luma(qSW) - lumaC;
                float dNW = EFX_Luma(qNW) - lumaC;
                vNE = dNE * dNE;
                vSE = dSE * dSE;
                vSW = dSW * dSW;
                vNW = dNW * dNW;
            }
            if (quality >= 2)
            {
                // Widen the variance support from Quality upward with the ring-1
                // luma span (the shared neighborhood folds lumaMin/lumaMax from
                // the axial and diagonal rings; the dilated rings contribute
                // through their own band means, not this envelope).
                float ring1Span = abs(lumaMax - lumaMin);
                vNE += ring1Span * ring1Span * 0.25;
                vSE += ring1Span * ring1Span * 0.25;
                vSW += ring1Span * ring1Span * 0.25;
                vNW += ring1Span * ring1Span * 0.25;
            }
            // Sector-variance calibration: SDR quadrant variance is bounded
            // (four [0,1] luma taps give var <= 0.25, ~0.44 with the ring-support
            // term), so the raw values sit far below the rcp(1 + v^exp) knee and
            // the weights collapsed to a uniform mean (the edge-protective
            // selectivity the implementation is named after was inert). Scaling
            // the variance into the knee's discriminative range (a hard SDR edge
            // quadrant lands at ~1.5, ~3.5 with ring support) restores flat-
            // sector dominance; a flat quadrant (var 0) still weighs exactly 1,
            // and extended-range HDR variance simply saturates the weight to ~0.
            const float vSectorScale = 8.0;
            float sectorExp = lerp(2.0, 6.0, EFX_LC_Intensity) + ((quality >= 3) ? 2.0 : 0.0);
            float wNE = rcp(1.0 + pow(max(vNE * vSectorScale, 0.0), sectorExp));
            float wSE = rcp(1.0 + pow(max(vSE * vSectorScale, 0.0), sectorExp));
            float wSW = rcp(1.0 + pow(max(vSW * vSectorScale, 0.0), sectorExp));
            float wNW = rcp(1.0 + pow(max(vNW * vSectorScale, 0.0), sectorExp));
            float wSum = wNE + wSE + wSW + wNW;
            float3 kuwahara = (qNE * wNE + qSE * wSE + qSW * wSW + qNW * wNW) / max(wSum, EFX_EPSILON);
            // Detail-driven detail-source band blend: below the neutral point the
            // Kuwahara mean broadens toward the dilated band mean (large-scale
            // local contrast), above it tightens toward the ring-1 mean (fine
            // texture); exactly the Kuwahara mean at the 0.5 reference. Both band
            // means come from the shared neighborhood fetch (no extra samples).
            float3 kuwaharaBase = (EFX_LC_Detail < 0.5)
                ? lerp(lcDilatedAverage, kuwahara, EFX_LC_Detail * 2.0)
                : lerp(kuwahara, lcRing1Average, (EFX_LC_Detail - 0.5) * 2.0);
            float3 kuwaharaDetail = c - kuwaharaBase;
            float haloEstimate = (axialLumaMax - axialLumaMin) / max(axialLumaMax, 0.05);
            float haloMask = lerp(1.0, saturate(1.0 - haloEstimate * 1.2), EFX_LC_EdgeProtection);
            result = c + kuwaharaDetail * amount * responseGain * haloMask * toneGate;
            diagnostic = haloMask.xxx;
        }
        else if (lcResponse && EFX_LC_Implementation == 4)
        {
            // Adaptive Block-Range Normalization: stretch local luma using
            // bilinearly sampled per-block minima and maxima. A minimum span
            // stabilizes nearly flat blocks, while a bounded stretch ratio
            // prevents excessive amplification. An optional smooth S-curve shapes
            // normalized luma; a bounded luma ratio preserves the original chroma.
            // This is block min/max normalization, not histogram/CDF equalization.
            // Plain tex2D: no loop and no derivative dependence here, so the
            // entry point keeps the suite's standard fetch form.
            float4 stats = tex2D(EFX_LC_BlockStatsSampler, uv);
            float mn = stats.r;
            float mx = stats.g;
            // Detail maps the block-range floor: tight local adaptation at 1
            // (small floor), gentle broad normalization at 0 (large floor); the
            // 0.5 reference reproduces the shipped floor exactly.
            float rangeFloor = lerp(0.5, 0.05, EFX_LC_Detail);
            // Keep the measured span separate from the minimum span used for
            // normalization; the epsilon protects perfectly flat blocks.
            float originalSpan = max(mx - mn, EFX_EPSILON);
            float span = max(mx - mn, rangeFloor);
            float mid = (mn + mx) * 0.5;
            // Bound low-contrast expansion to 2x..8x. High-contrast blocks
            // remain unchanged; low-contrast blocks cannot be stretched beyond
            // the selected ratio, avoiding excessive amplification of noise.
            float stretchLimit = lerp(2.0, 8.0, saturate(EFX_LC_Detail));
            float stretchFactor = span / originalSpan;
            if (stretchFactor > stretchLimit)
            {
                span = originalSpan * stretchLimit;
            }
            mn = mid - span * 0.5;
            mx = mid + span * 0.5;
            float normalized = saturate((lumaC - mn) / max(mx - mn, EFX_EPSILON));
            float scAmount = saturate((EFX_LC_Intensity - 0.5) * 2.0); // S-curve off at the neutral reference
            float curved = normalized * normalized * (3.0 - 2.0 * normalized);
            float outLuma = lerp(normalized, curved, scAmount);
            // Intensity response scale: the normalization excursion scales around
            // 1.0 (exactly the un-scaled remap at the 0.5 reference).
            // Symmetric regularization of the ratio (the same 0.05 on both
            // sides): it keeps the exact ratio where lumaC >> 0.05, preserves the
            // remap's direction and relaxes toward neutral (1.0) at black, so
            // sensor noise in crushed shadows is never amplified by a
            // tiny-denominator gain. Non-positive luma (out-of-gamut extended-range
            // pixels) leaves the ratio at 1.0: a zero or negative denominator would
            // otherwise read NaN or invert the remap.
            float ratio = (lumaC > 0.0)
                ? clamp((outLuma + 0.05) / (lumaC + 0.05), 0.25, 4.0) : 1.0;
            ratio = clamp(1.0 + (ratio - 1.0) * responseGain, 0.25, 4.0);
            float3 remapped = c * ratio;
            result = lerp(c, remapped, saturate(amount * 0.5) * toneGate);
            diagnostic = saturate(abs(outLuma - lumaC) * 6.0).xxx;
        }
        else if (lcResponse && EFX_LC_Implementation == 5)
        {
            // Amplitude-Gated Contrast: the detail source is an edge-avoiding
            // average (ring taps weighted by luma agreement with the center — the
            // contrast-gated IIR methodology), amplified through the shared
            // amplitude-band gain curve (original implementation). Intensity
            // shapes the gate exponent AND scales the gain-curve peak; Detail
            // shifts the average between the tightest ring and the broad frame
            // mean and tightens the diagonal contribution at the fine end.
            // Edge Protection scales the gate exponent (sharpness of the edge-
            // avoiding falloff): identity at the 0.5 default (factor 1.0); higher =
            // a sharper, more binary edge-avoidance gate = stronger protection.
            // EP=0 honors the shared contract "0 disables edge gating": the gate
            // is forced fully open (1.0) so no edge attenuation applies, matching
            // the unsharp-family and Kuwahara modes.
            float exponent = lerp(2.0, 12.0, EFX_LC_Intensity) * lerp(0.5, 1.5, EFX_LC_EdgeProtection);
            float4 gate = (EFX_LC_EdgeProtection <= 0.0) ? 1.0.xxxx
                          : pow(saturate(1.0 - abs(axialLuma - lumaC)), exponent);
            float lumaAvg = (axialLuma.x * gate.x + axialLuma.y * gate.y + axialLuma.z * gate.z + axialLuma.w * gate.w)
                          / max(gate.x + gate.y + gate.z + gate.w, EFX_EPSILON);
            // Detail-driven diagonal contribution: the shipped 0.35 mix at the
            // 0.5 reference, falling to the pure axial average at 1 (fine).
            float diagMix = 0.35 * (1.0 - saturate((EFX_LC_Detail - 0.5) * 2.0));
            if (quality != 0)
            {
                float4 diagGate = (EFX_LC_EdgeProtection <= 0.0) ? 1.0.xxxx
                                 : pow(saturate(1.0 - abs(diagLuma - lumaC)), exponent);
                float diagAvg = (diagLuma.x * diagGate.x + diagLuma.y * diagGate.y + diagLuma.z * diagGate.z + diagLuma.w * diagGate.w)
                              / max(diagGate.x + diagGate.y + diagGate.z + diagGate.w, EFX_EPSILON);
                lumaAvg = lerp(lumaAvg, diagAvg, diagMix);
            }
            // Detail-driven broad shift below the neutral point: blend the edge-
            // avoiding average toward the broad frame mean (large-scale local
            // contrast). Neutral (zero blend) at 0.5 and above.
            if (EFX_LC_Detail < 0.5)
            {
                lumaAvg = lerp(lumaAvg, EFX_Luma(average), (0.5 - EFX_LC_Detail) * 2.0 * 0.75);
            }
            float detailAmp = abs(lumaC - lumaAvg);
            float gain = EFX_LC_AmplitudeGain(detailAmp, amount * responseGain);
            float shaped = (lumaC - lumaAvg) * rcp(max(detailAmp, EFX_EPSILON)) * gain; // signed detail, normalized gain
            // Relative normalization against the pixel's own luma requires a
            // positive reference: for non-positive pixel luma (outside the [0,1]
            // SDR contract, reachable on extended-range back buffers) the epsilon
            // guard would amplify by 1/EFX_EPSILON with an inverted sense (huge
            // finite blowout), so the pixel passes through unmodified instead.
            // Bounded-ratio contract (shared with the block-range normalization and Exposure-Fusion
            // modes): the additive form renders 1 + rel as the effective luma
            // ratio, and although shaped itself is gain-normalized, lumaC can sit
            // arbitrarily close to zero, which would let the ratio replace a
            // near-black pixel wholesale (full-range swing). The clamp binds the
            // remap to the same [0.25, 4] ratio window the other ratio-form
            // implementations guarantee. Bit-identical whenever |rel| stays
            // inside the bound (the common case), for every positive pixel luma.
            float rel = (lumaC > 0.0) ? shaped * rcp(max(lumaC, EFX_EPSILON)) : 0.0;
            rel = clamp(rel, -0.75, 3.0);
            result = c + c * rel * toneGate;
            // Debug view 6 shows the amplitude-gain curve evaluated at unit peak
            // strength so the mask stays tunable while Strength is 0 (the same
            // always-live diagnostic policy Sharpening documents; the rendered
            // response above keeps the strength-scaled gain).
            diagnostic = (debugMode == 6)
                ? saturate(EFX_LC_AmplitudeGain(detailAmp, max(amount, 1.0) * responseGain) * 2.0).xxx
                : 0.0.xxx;
        }
        else if (lcResponse && EFX_LC_Implementation == 6)
        {
            // Exposure-Fusion Contrast: fuse K re-exposed unsharp responses,
            // each re-exposed around the anchor exposure, with the midpoint
            // centered by the Detail/Intensity controls (exposure-fusion
            // methodology, original implementation). K = 2/3/4/5 by quality.
            int exposureCount = (quality <= 0) ? 2 : ((quality == 1) ? 3 : ((quality == 2) ? 4 : 5));
            float blurLuma = EFX_Luma(average);
            float priorCenter = lerp(0.6, 1.9, (EFX_LC_Detail + EFX_LC_Intensity) * 0.5);
            float fuseSum = 0.0;
            float weightSum = 0.0;
            float wMin = 2.0;
            float wMax = -1.0;
            // Loop-invariant response product, hoisted out of the unrolled chain.
            float fusionResponse = amount * responseGain;
            // Static-bound [unroll] with a positive tail guard: fxc fails an
            // [unroll] loop whose 'continue' path reassigns the induction variable
            // (runtime X3511), so the tail is predicated instead of skipped.
            [unroll]
            for (int k = 0; k < 5; ++k)
            {
                if (k < exposureCount)
                {
                    float exposure = 0.35 + 0.4 * float(k);
                    float exposedLuma = EFX_Luma(saturate(c * exposure));
                    float disagreement = (exposedLuma - blurLuma) * (exposedLuma - blurLuma);
                    float prior = exp(-12.5 * (exposure - priorCenter) * (exposure - priorCenter));
                    float weight = disagreement * prior;
                    float enhanced = saturate(exposedLuma + (exposedLuma - blurLuma) * fusionResponse);
                    fuseSum += enhanced * weight;
                    weightSum += weight;
                    wMin = min(wMin, weight);
                    wMax = max(wMax, weight);
                }
            }
            float fusedLuma = (weightSum > EFX_EPSILON) ? fuseSum / weightSum : lumaC;
            // Symmetric ratio regularization (see the block-range normalization branch):
            // direction-preserving below the 0.05 knee, neutral for non-positive luma.
            float ratio = (lumaC > 0.0)
                ? clamp((fusedLuma + 0.05) / (lumaC + 0.05), 0.25, 4.0) : 1.0;
            result = lerp(c, c * ratio, saturate(amount * 0.5) * toneGate);
            diagnostic = saturate((wMax - wMin) * 4.0).xxx;
        }
        // Any other selector value (hand-edited presets; ReShade clamps UI
        // selections, not preset files) keeps the pre-initialized neutral
        // result = c - the same out-of-contract policy the Sharpening, Bloom and
        // Diffusion composites use (a stale preset value would have silently
        // rendered a different implementation than the one selected).

        // Full-screen pass: region is the shared depth-range gate (presence 1.0),
        // collapsing to full screen when no usable game depth buffer is available.
        region = EFX_Kernel_DepthGate(uv, depthState, 1.0);
        raw = float4(result, src.a);
        // Local grain is synthesized only when the depth region and opacity both
        // contribute. Binary presence is an early-out, not a blend weight: the shared
        // compositor applies region and opacity exactly once to the grain delta.
        // Build local grain state only when the effect contributes to this pixel.
        const bool grainNeeded = EFX_LC_OverrideGrain && region > 0.0 && opacity > 0.0 && debugMode < 6;
        // The only state that consumes a grain state here is the local override, and
        // the kernel then resolves every field from the local sliders, so the
        // Framework grain texels are never read: zeros are passed unconditionally.
        float4 EFX_FW10 = 0.0.xxxx;
        float4 EFX_FW11 = 0.0.xxxx;
        const EFX_GrainState grainState = EFX_Kernel_GrainState(EFX_LC_OverrideGrain, EFX_LC_Grain, EFX_LC_GrainAmount, EFX_LC_GrainSize,
                                                                EFX_LC_GrainAnchor, EFX_LC_GrainShadowReach, EFX_LC_GrainHighlightReach,
                                                                EFX_LC_GrainDecorrelation, EFX_LC_GrainAnimationSpeed, EFX_FWActive, EFX_FW10, EFX_FW11);
        float3 grainDelta = EFX_Kernel_FilmGrainDelta(EFX_LC_OverrideGrain, grainState, pos.xy, raw.rgb,
                                                            grainNeeded ? 1.0 : 0.0,
                                                            EFX_LC_Timer * 0.001, debugMode);
        finalColor = EFX_CompositeMasked(src, raw, blendMode, opacity, region, grainDelta);
    }

    // Shared Debanding & Dithering stage: debanding first, dithering last.
    // The effect-specific diagnostic 6 bypasses it (its content never reaches
    // the composite - EFX_DebugOutput renders the diagnostic slot there), the
    // documented exemption policy the depth-of-field and bloom composites use.
    if (debugMode != 6)
        {

            // The Strength-0 and view-6 paths returned above, so view 6 never
            // reaches this stage.
                        // Shared Debanding & Dithering stage, single-site form (the Reconstruction
            // family's contract, now suite-wide): one scoped call covers every override
            // state. Override ON (with the effect active) blends the local systems only
            // into this effect's composited contribution (depth coverage times opacity);
            // the shared diagnostic views render their full-frame on-demand preview at
            // scope 1 in both override states; Override OFF normal output passes through
            // untouched (scope exactly 0 - the scoped kernel returns the composite before
            // any sampler work) and inherits the Framework's full-screen DebandDither
            // pass, which has already covered the frame exactly once before any EchelonFX
            // effect runs - the global settings are never applied a second time.
            const bool ddPreview = (debugMode >= 7 && debugMode <= 9);
            const float ddScope = (EFX_LC_OverrideDD && !bypass) ? saturate(region) * saturate(opacity) : (ddPreview ? 1.0 : 0.0);
            finalColor = EFX_Kernel_DebandDitherScoped(finalColor, uv, pos.xy, ddState, debugMode, 7, ddScope);
            // Override OFF, normal output: inherits the framework's full-screen
            // debanding & dithering application (no per-effect re-application).
        }
    return EFX_DebugOutputCached(src, raw, finalColor, debugMode, diagnostic, uv, EFX_FWActive,
                           depthState.layer, depthState.nearBound, depthState.farBound,
                           depthState.cull, depthState.usable, screenshotState);
}

technique EchelonFX_LocalContrast <
    enabled = false;
    ui_label = "EchelonFX | Local Contrast";
    ui_tooltip =
        "****************************************************************\n"
        "*                                                              *\n"
        "*                  EchelonFX | Local Contrast                  *\n"
        "*                                                              *\n"
        "****************************************************************\n"
        "\n"
        "Description:\n"
        "Enhances local contrast and detail with adaptive neighborhood,\n"
        "edge, noise, and exposure-aware methods.\n"
        "\n"
        "Implementations:\n"
        "1. Local Contrast: Increases local luminance separation around\n"
        "   image details.\n"
        "\n"
        "2. Contrast-Adaptive Detail Clamp: Limits detail gain near\n"
        "   strong contrast transitions.\n"
        "\n"
        "3. Noise-Aware Detail Recovery: Adapts detail gain to\n"
        "   estimated local noise.\n"
        "\n"
        "4. Amplitude-Gated Contrast: Gates enhancement according to\n"
        "   local signal amplitude.\n"
        "\n"
        "5. Edge-Protective Kuwahara: Uses sector-based filtering while\n"
        "   protecting detected edges.\n"
        "\n"
        "6. Adaptive Block-Range Normalization: Remaps local luminance\n"
        "   using measured block minimum and maximum values.\n"
        "\n"
        "7. Exposure-Fusion Contrast: Combines local contrast responses\n"
        "   from exposure-weighted scene samples.\n"
        "\n"
        "Usage:\n"
        "Adaptive Block-Range Normalization uses local minimum and\n"
        "maximum bounds, not histogram equalization.\n"
        "\n"
        "****************************************************************";
    ui_category_order = "Local Contrast\0Blending\0Film Grain\0Depth Buffer\0Debanding & Dithering\0Debug\0";
>
{
    pass BlockStats
    {
        VertexShader = PostProcessVS;
        PixelShader = EFX_LC_StatsPixel;
        RenderTarget = EFX_LC_BlockStats;
    }
    pass LocalContrast
    {
        VertexShader = PostProcessVS;
        PixelShader = EFX_LC_Pixel;
    }
}
