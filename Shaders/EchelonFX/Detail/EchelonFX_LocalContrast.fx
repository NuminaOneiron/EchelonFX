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

EchelonFX | Local Contrast

Enhances neighborhood contrast with edge-aware filtering, local histogram
adjustment and adaptive tonal gain.

===============================================================================*/


#include "../Core/EchelonFX_Kernel.fxh"
#include "../Core/EchelonFX_QualityScaling.fxh"
#include "../Core/EchelonFX_FilmGrain.fxh"
#include "../Core/EchelonFX_DetailAnalysis.fxh"


// Low-resolution block statistics for the CLAHE Luma Normalization
// implementation (4): R = block min luma, G = block max luma (B/A unused,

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
    ui_items = "Local Contrast\0Contrast-Adaptive Detail Clamp\0Noise-Aware Detail Recovery\0Edge-Protective Kuwahara\0CLAHE Luma Normalization\0Amplitude-Gated Contrast\0Exposure-Fusion Contrast\0";
    ui_tooltip = "******************************************************************************\n*                                                                            *\n*                         EchelonFX | Local Contrast                         *\n*                                                                            *\n******************************************************************************\n\n* Description:                                                               *\n* Enhances neighborhood contrast with edge-aware filtering, local histogram  *\n* adjustment and adaptive tonal gain.                                        *\n\n* Implementations:                                                           *\n* 1. Local Contrast: Applies a guided-filter-gated wide-radius unsharp mask. *\n* 2. Contrast-Adaptive Detail Clamp: Reduces gain on strong edges and limits *\n*                                    output to the local range.              *\n* 3. Noise-Aware Detail Recovery: Suppresses amplification in flat regions   *\n*                                 where noise would be magnified.            *\n* 4. Edge-Protective Kuwahara: Uses variance-weighted quadrant means to      *\n*                              preserve edges in the local detail estimate.  *\n* 5. CLAHE Luma Normalization: Stretches each block's luminance range with a *\n*                              contrast floor and clip ceiling.              *\n* 6. Amplitude-Gated Contrast: Shapes gain by detail amplitude to limit      *\n*                              noise and extreme responses.                  *\n* 7. Exposure-Fusion Contrast: Fuses re-exposed samples to recover highlight *\n*                              and shadow detail.                            *\n\n* Usage:                                                                     *\n* CLAHE Luma Normalization and Exposure-Fusion Contrast are tuned for SDR    *\n* [0,1]. The other five methods support extended-range input.                *\n******************************************************************************";
 ui_category_closed = 1;> = 0;

uniform int EFX_LC_Quality <
    ui_category = "Local Contrast"; ui_label = "Quality"; ui_type = "combo";
    ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0";
    ui_tooltip = "Analysis quality for the quality-scaled implementations: the\nunsharp-family modes add dilation rings to the detail source\n(Performance 1 axial ring, Balanced adds the diagonal ring, Quality a\nsecond dilated ring, Ultra a third), Edge-Protective Kuwahara widens\nits variance support, CLAHE analyzes larger blocks, Amplitude-Gated\nContrast joins the diagonal edge-avoiding gates at Balanced and widens\nthe broad mean at Quality/Ultra, and Exposure-Fusion Contrast\nevaluates more exposures (2/3/4/5). The shared quality scale also\ntightens the analysis sample spacing at Performance (0.75x) and widens\nit at Quality/Ultra (1.25x/1.5x). Global follows the shared quality\nlevel of the 'EchelonFX | Framework' effect.";
> = 1;

uniform float EFX_LC_Strength < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Local Contrast"; ui_label = "Strength"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05;
    ui_tooltip = "Detail amplification applied to the wide-radius contrast residual;\neach implementation shapes the gain differently. 0 is exactly neutral\nfor every implementation in every blend mode: the composite returns\nthe untouched source before any analysis neighborhood, CLAHE\nblock-statistics pass, response math or composite work runs. Values\nabove 1 are deliberate overdrive; the clamp-margin, bounded-ratio and\ntone-gate forms keep the response bounded.";
> = 0.4;
uniform float EFX_LC_Intensity < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Local Contrast"; ui_label = "Intensity"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05;
    ui_tooltip = "Response shaping shared by every implementation: a direct response\nscale (0.25x at 0 to 1.75x at 1, exactly neutral at the 0.5 reference)\napplied on top of Strength, plus each implementation's response\ncharacter - the Local Contrast range-gate softness, the Kuwahara\nsector decisiveness, the CLAHE S-curve amount, the edge-avoiding\ncontrast exponent, and the exposure prior center (shared with Detail,\nwhich also owns the noise gate width and the CLAHE normalization\nfloor). 0.5 is the default reference response.";
> = 0.5;

uniform float EFX_LC_DetailRadius < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Local Contrast"; ui_label = "Radius (Pixels)"; ui_min = 0.5; ui_max = 4.0; ui_step = 0.5;
    ui_tooltip = "Scales the pixel offsets of the analysis neighborhood for every\nimplementation except CLAHE Luma Normalization (which analyzes fixed\nquarter-resolution block statistics instead). 1.0 is a classic\nper-texel neighborhood; larger values widen the contrast band the\nenhancement reacts to, shifting from fine texture toward large-scale\nlocal contrast.";
> = 1.5;

uniform float EFX_LC_Detail < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Local Contrast"; ui_label = "Detail"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05;
    ui_tooltip = "Fine-versus-broad balance shared by every implementation: for the\nunsharp-family modes it biases the analysis weight between the\ntightest ring (fine texture) and the dilated rings (broad tonal\nstructure); the clamp implementations widen their envelope margin with\nit and Noise-Aware Detail Recovery widens its noise gate;\nEdge-Protective Kuwahara blends its detail source between the dilated\nband mean (0), the Kuwahara mean (0.5) and the tight ring mean (1);\nCLAHE Luma Normalization maps it to its block-range floor (tight local\nadaptation at 1, gentle at 0); Amplitude-Gated Contrast shifts its\nedge-avoiding average between the broad frame mean and the tightest\nring; Exposure-Fusion Contrast also centers its exposure prior with\nit. At the Performance quality tier the neighborhood is a single axial\nring, so the ring-weight bias (Local Contrast, Contrast-Adaptive\nDetail Clamp, Noise-Aware Detail Recovery) is inert there; the\nclamp-margin, Kuwahara band-blend, noise-gate, block-floor,\nedge-avoiding-average and exposure-prior mappings still apply. Neutral\nat 0.5.";
> = 0.5;

uniform int EFX_LC_TonalEdgeHeader < ui_type = "radio"; ui_category = "Local Contrast"; ui_label = " "; ui_text = "\nLocal Contrast : Tonal Targeting & Edge Protection"; ui_tooltip = "Section label, not a functional control. The settings below limit\nlocal contrast by luminance and protect strong edges."; > = 0;

uniform float EFX_LC_EdgeProtection < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Local Contrast"; ui_label = "Edge Protection"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05;
    ui_tooltip = "Strength of the edge and halo gating shared by the unsharp-family,\nKuwahara and Amplitude-Gated modes: attenuates enhancement where the\nlocal envelope is already wide, tightens the rational gain falloff,\nstrengthens the Kuwahara halo mask and scales the Amplitude-Gated\nedge-avoiding average's luma-agreement sensitivity (identity at the\n0.5 default; higher = stronger edge avoidance). CLAHE Luma\nNormalization and Exposure-Fusion Contrast do not use a high-pass edge\ngate (CLAHE is a tonal remap that already preserves high-contrast\nblocks by not stretching them; Exposure-Fusion blends by exposure\ndisagreement, not edge contrast). 0 disables edge gating; 0.5 is the\ndefault reference response.";
> = 0.5;

uniform float EFX_LC_HighlightThreshold < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Local Contrast"; ui_label = "Highlight Threshold"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.02;
    ui_tooltip = "Luma above which the enhancement fades out over a soft knee (up to 0.2\nwide, clamped to the remaining bright range at high thresholds),\nprotecting blown highlights from over-amplification. 1.0 disables\nhighlight protection; lower values protect more of the bright range.";
> = 0.8;

uniform float EFX_LC_ShadowThreshold < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Local Contrast"; ui_label = "Shadow Threshold"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.02;
    ui_tooltip = "Luma below which the enhancement fades in over a soft knee (up to 0.2\nwide, clamped to the remaining dark range at low thresholds),\nprotecting crushed shadows from noise amplification. 0.0 disables\nshadow protection; higher values protect more of the dark range.";
> = 0.2;

// Blending group (Override toggle first; inherits the framework globals while OFF).
uniform bool EFX_LC_OverrideBlend < ui_category = "Blending"; ui_category_toggle = 1; ui_label = "Override Blending Mode"; ui_tooltip = "When enabled, uses its own Blend Mode and Opacity, restricted to the\nareas or regions where this effect is active (the effect's own\nregional composition gates the blend exactly like the effect itself).\nBlending is implicitly active for this effect regardless of the\nframework's Blending settings. When disabled, the global full-screen\nBlending settings from EchelonFX_Framework.fx apply.";  ui_category_closed = 1;> = false;

uniform int EFX_LC_Blend <
    ui_category = "Blending"; ui_label = "Blend Mode"; ui_type = "combo";
    ui_items = "Normal\0Add\0Screen\0Multiply\0Overlay\0Soft Light\0Hard Light\0Difference\0Lighten\0Darken\0Color Dodge\0Color Burn\0Exclusion\0Hue\0Saturation\0Color\0Luminosity\0Linear Burn\0Linear Dodge\0Vivid Light\0Linear Light\0Pin Light\0Hard Mix\0";
    ui_tooltip = "Composite method for the enhanced layer: Normal composites the layer\nthrough the effect's own regional composition; Add through Darken are\nthe classic per-channel blends; Color Dodge through Hard Mix extend\nthe set with the Photoshop-style separable equations and the W3C\nnon-separable Hue/Saturation/Color/Luminosity modes.";
> = 0;

uniform float EFX_LC_Opacity < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Blending"; ui_label = "Opacity"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05;
    ui_tooltip = "Final mix between the game image and the enhanced result.";
> = 1.0;

uniform bool EFX_LC_OverrideGrain <
    ui_category = "Film Grain";
    ui_category_toggle = 1;
    ui_label = "Override Film Grain";
    ui_tooltip = "When enabled, this effect applies its own film grain (the settings\nbelow) restricted to the areas or regions where this effect is active,\nlayered on top of the framework's global full-screen grain pass. When\ndisabled, no local grain is applied here and the frame inherits the\nframework's global Film Grain settings.";
 ui_category_closed = 1;> = false;
uniform int EFX_LC_Grain <
    ui_category = "Film Grain";
    ui_label = "Implementation";
    ui_type = "combo";
    ui_items = "None\0Emulsion\0Digital Sensor\0Energy Conservative\0Rotated Perlin\0Gaussian Multiplicative\0Density Perlin\0Quantized Halide\0Simplex Gradient\0Correlated Grain\0";
    ui_tooltip = "LOCAL grain synthesis method, only active when Override Film Grain is\nenabled - the same synthesis methods the framework's Film Grain\nImplementation selector offers (Emulsion value-noise cells, Digital\nSensor gaussians, Energy Conservative white noise, Rotated Perlin\nfields, Gaussian Multiplicative gain, Density Perlin, Quantized\nHalide, Simplex Gradient).";
> = 0;
uniform float EFX_LC_GrainAmount < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Film Grain"; ui_label = "Film Grain Amount"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_tooltip = "LOCAL override of the framework's Film Grain Amount - only active when\nOverride Film Grain is enabled. Strength of the grain (0 bypasses\nbefore any noise evaluation).";
> = 0.0;
uniform float EFX_LC_GrainSize < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Film Grain"; ui_label = "Film Grain Size"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.05;
    ui_tooltip = "LOCAL override of the framework's Film Grain Size - only active when\nOverride Film Grain is enabled. Grain cell size in pixels.";
> = 1.0;
uniform float EFX_LC_GrainAnchor < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Film Grain"; ui_label = "Grain Anchor"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_tooltip = "LOCAL override of the framework's Grain Anchor - only active when\nOverride Film Grain is enabled. The luminance the grain response is\ncentered on.";
> = 0.18;
uniform float EFX_LC_GrainShadowReach < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Film Grain"; ui_label = "Grain Shadow Reach"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_tooltip = "LOCAL override of the framework's Grain Shadow Reach - only active\nwhen Override Film Grain is enabled. How far below the anchor the\ngrain response fades out.";
> = 0.18;
uniform float EFX_LC_GrainHighlightReach < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Film Grain"; ui_label = "Grain Highlight Reach"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_tooltip = "LOCAL override of the framework's Grain Highlight Reach - only active\nwhen Override Film Grain is enabled. How far above the anchor the\ngrain response fades out.";
> = 0.5;
uniform float EFX_LC_GrainDecorrelation < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Film Grain"; ui_label = "Grain Color Decorrelation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05;
    ui_tooltip = "LOCAL override of the framework's Grain Color Decorrelation - only\nactive when Override Film Grain is enabled. Mix between monochrome\ngrain and independent per-channel dye-layer grain.";
> = 0.0;

// Depth Buffer group (Override toggle first; inherits the framework globals while OFF).
// Per-effect runtime source uniforms (the suite-wide frame-sources contract:
// each effect declares its own hidden source uniforms - ReShade merges nothing;
// bufready_depth is silently dropped on ReShade 5.0+, so EFX_LC_DepthAvailable is
// only the 4.x framework-off fallback - the live depth-presence verdict comes
// from the framework control texture).
uniform float EFX_LC_Timer < source = "timer"; hidden = true; >;
uniform int   EFX_LC_FrameCount < source = "framecount"; hidden = true; >;
uniform bool  EFX_LC_DepthAvailable < source = "bufready_depth"; hidden = true; >;
uniform bool  EFX_LC_OverrideDepth < ui_category = "Depth Buffer"; ui_category_toggle = 1; ui_label = "Override Depth Buffer"; ui_tooltip = "When enabled, uses its own Depth Buffer settings, scoped by the effect\npresence factor. Depth is implicitly active for this effect. When\ndisabled, the global full-screen settings from EchelonFX_Framework.fx\napply.";  ui_category_closed = 1;> = false;
uniform int   EFX_LC_DepthLayer < ui_category = "Depth Buffer"; ui_label = "Depth Range"; ui_type = "combo"; ui_items = "Full Screen\0Foreground\0Midground\0Background\0Midground + Background\0Custom Range\0"; ui_tooltip = "Limits where the effect renders, in ReShade normalized linearized\ndepth."; > = 0;
uniform float EFX_LC_DepthNear < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Near Depth Layer"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip = "Near culling point for the Custom Range preset."; > = 0.0;
uniform float EFX_LC_DepthFar < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Far Depth Layer"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip = "Far culling point for the Custom Range preset."; > = 1.0;
uniform float EFX_LC_DepthCull < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Culling Softness"; ui_min = 0.0; ui_max = 0.25; ui_step = 0.005; ui_tooltip = "Width of the smooth transition at both culling points."; > = 0.02;

// Debanding & Dithering group (Override toggle first; inherits the framework globals while OFF).
uniform bool EFX_LC_OverrideDD < ui_category = "Debanding & Dithering"; ui_category_toggle = 1; ui_label = "Override Debanding & Dithering"; ui_tooltip = "When enabled, uses its own Debanding & Dithering settings, restricted\nto the areas or regions where this effect is active (outside the\nregion the stage passes the composite through untouched). DD is\nimplicitly active for this effect (the local modes apply even if the\nframework's modes are Off). When disabled, the global full-screen\nsettings from EchelonFX_Framework.fx apply.";  ui_category_closed = 1;> = false;
uniform int EFX_LC_DebandMode < ui_category = "Debanding & Dithering"; ui_label = "Debanding System"; ui_type = "combo"; ui_items = "Off\0Standard\0Advanced\0"; ui_tooltip = "Per-effect counterpart of the framework's 'Debanding system' selector,\napplied to this effect's composite output only while 'Override\nDebanding & Dithering' is enabled. Off costs nothing; Standard runs\none neighborhood pass at the resolved sampling quality; Advanced runs\ntwo passes, the second at a doubled radius, for wider banding steps."; > = 0;
uniform float EFX_LC_DebandStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Debanding Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Per-effect counterpart of the framework's 'Debanding strength' slider:\nhow far threshold-accepted neighborhood evidence may pull this\neffect's output toward the local average. Applies only while 'Override\nDebanding & Dithering' is enabled."; > = 0.75;
uniform float EFX_LC_DebandThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Banding Detection Threshold"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.05; ui_tooltip = "Per-effect counterpart of the framework's 'Banding detection\nthreshold' slider, in LSB units of the resolved output bit depth:\nsamples within this distance count as banding evidence, anything\nbeyond is preserved as detail. Applies only while 'Override Debanding\n& Dithering' is enabled."; > = 1.0;
uniform int EFX_LC_DebandSampling < ui_category = "Debanding & Dithering"; ui_label = "Sampling Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip = "Per-effect counterpart of the framework's 'Sampling quality' selector:\nPerformance and Balanced sample 4 taps in one iteration, Quality and\nUltra run two iterations (8 taps) with Ultra fading acceptance\nsmoothly. Global follows the shared quality level of the 'EchelonFX |\nFramework' effect. Applies only while 'Override Debanding & Dithering'\nis enabled."; > = 4;
uniform int EFX_LC_DitherMode < ui_category = "Debanding & Dithering"; ui_label = "Dithering System"; ui_type = "combo"; ui_items = "Off\0Ordered\0Blue Noise\0"; ui_tooltip = "Per-effect counterpart of the framework's 'Dithering system' selector,\napplied to this effect's composite output after debanding: Off,\nOrdered (deterministic 8x8 Bayer) or Blue Noise (the framework-shared\noriginal high-pass-ranked dither tile, point-sampled and tiled). Both\nare temporally stable and bounded to half an LSB of the resolved\noutput bit depth. Applies only while 'Override Debanding & Dithering'\nis enabled."; > = 0;
uniform float EFX_LC_DitherStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Dithering Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Per-effect counterpart of the framework's 'Dithering strength' slider:\n1.0 is the classic full-scale dither (+/- 0.5 LSB of the resolved\noutput bit depth). Applies only while 'Override Debanding & Dithering'\nis enabled."; > = 1.0;
uniform int EFX_LC_OutputBitDepth < ui_category = "Debanding & Dithering"; ui_label = "Output Bit Depth"; ui_type = "combo"; ui_items = "Auto\06-bit\08-bit\010-bit\016-bit\0"; ui_tooltip = "Per-effect counterpart of the framework's 'Output bit depth' selector:\nAuto follows ReShade's runtime back-buffer format (reported\nback-buffer depth, 10 bits on the HDR10 encodings, half an FP16\nmantissa step on scRGB); the manual entries override the detection.\nApplies only while 'Override Debanding & Dithering' is enabled."; > = 0;

// Debug group (last).
uniform int EFX_LC_Debug <
    ui_category = "Debug"; ui_label = "Debug View"; ui_type = "combo";
    ui_items = "Normal\0Split Screen A/B\0Raw Effect\0Absolute Difference\0Signed Contribution\0Depth Buffer\0Detail / Luma Mask\0Banding Detection\0Debanding Contribution\0Dithering Signal\0";
    ui_tooltip = "Diagnostic views; 0-5 are the shared EchelonFX debug views (Normal,\nSplit Screen A/B against the framework-captured pristine frame, Raw\nEffect, Absolute Difference, Signed Contribution and the Depth Buffer\nlayer view), 6 shows the active implementation's diagnostic mask (the\ndetail residual for Contrast-Adaptive Detail Clamp and the other\nunsharp-family modes, noise gate, Kuwahara halo mask, CLAHE\nnormalization gain, amplitude-band gain weight, fusion weight spread).\nViews 7-9 show the shared Debanding & Dithering diagnostics: 7 Banding\nDetection (green acceptance evidence of the debanding neighborhood\nover a dimmed image), 8 Debanding Contribution (signed\nprocessed-minus-composite x4) and 9 Dithering Signal (the bounded\ndither offset x8 at the resolved bit depth and strength).";
 ui_category_closed = 1;> = 0;

// ---------------------------------------------------------------------------
// Shared contract helpers (file-local implementation support, not framework
// systems).
// ---------------------------------------------------------------------------

// Highlight/shadow protection gates from the shared contract thresholds,
// resolving through the shared Common-core EFX_ToneGate (the mathematical

// this wrapper binds the effect's uniform pair to the shared form).
float EFX_LC_ToneGate(float lumaCenter)
{
    return EFX_ToneGate(lumaCenter, EFX_LC_HighlightThreshold, EFX_LC_ShadowThreshold);
}

// The quality-scaled, Detail-biased analysis neighborhood is the shared
// EFX_RingNeighborhood in Core/EchelonFX_Common.fxh (identical ring structure

// color so the implementations below never re-sample the same taps).

// Amplitude-band gain transfer (adaptive-IIR local contrast methodology):
// the gain rises from 0 at 1/255 to the full peak at 7/255 (quarter-wave
// cosine ramp), then decays smoothly back to half the peak at 21/255 and
// settles there beyond the band, so sub-noise and extreme-amplitude detail
// are damped while mid-amplitude texture gets the full response. The three

// 21/255 and then jumped straight to half the peak - a response cliff that
// popped on high-detail regions as their amplitude crossed the boundary).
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
// Pass 1: block statistics for the CLAHE implementation. Quarter-resolution
// storage; each stat texel summarizes a quality-scaled BLOCK x BLOCK source
// region. Neutral output while another implementation is selected.
// ---------------------------------------------------------------------------
float4 EFX_LC_StatsPixel(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    // Texels 0 and 2 are fetched (the kernel-only 0+2 contract for non-depth-
    // resolving passes); texel 1 is not consumed by this pass.
    float4 EFX_FW0 = EFX_Kernel_Texel(0);
    float4 EFX_FW2 = EFX_Kernel_Texel(2);
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_LC_FrameCount);
    const int debugMode = EFX_Kernel_Debug(EFX_LC_Debug, EFX_FWActive, (int)EFX_FW2.a);
    // Uniform-coherent early-out mirroring the main pass's own bypass policy:
    // with Strength 0 the CLAHE response term saturate(amount * 0.5) is
    // exactly 0, the response branches fold out and the main pass provably
    // never reads the statistics - so the full block loop is skipped unless
    // the effect diagnostic (view 6) keeps the response alive, exactly like
    // the main pass's own exemption.
    if (!(EFX_LC_Strength > 0.0) && debugMode != 6)
        return float4(0.5, 0.5, 0.5, 1.0);
    if (EFX_LC_Implementation != 4) return float4(0.5, 0.5, 0.5, 1.0);
    // Resolve the effective quality exactly like the main pass: the trailing
    // Global entry must follow the framework quality level. (Reading the raw
    // uniform rendered Global as an extra-superior 12-texel block regardless
    // of the framework level while the main pass behaved differently.)
    const int statsQuality = EFX_Kernel_Quality(EFX_LC_Quality, EFX_FWActive, (int)EFX_FW2.z, EFX_KERNEL_QUALITY);
    int block = (statsQuality == 3) ? 10
              : ((statsQuality == 2) ? 8
              : ((statsQuality == 1) ? 6 : 4));
    float halfBlock = (float)block * 0.5;
    // Half-float range sentinels (the target format's representable span):

    // that window, contradicting the documented unclamped extended-range
    // contract above (scRGB luma above 2.0 read as min = 2.0 on bright HDR
    // content, mis-anchoring the CLAHE normalization).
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
    // Unclamped store: the RGBA16F target represents the full measured range
    // (values above 1.0 and slightly negative out-of-gamut luma included), so
    // the CLAHE remap normalizes against real block bounds on extended-range
    // back buffers instead of bounds clamped at display white.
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
    // effect-specific early returns or the shared DD previews. The fetch runs
    // only while a diagnostic view is selected (the composite path pays
    // nothing); with the framework inactive the guard is inert.
    if (debugMode >= 2 && EFX_FWActive && EFX_Kernel_Texel(9).w > 0.5)
        debugMode = 0;
    // Debanding & Dithering resolution through the shared kernel contract.
    // Pooled Debanding & Dithering control-texel fetches (the Sharpening
    // composite's form): texels 4/5 are consumed only while Override DD is
    // enabled or a shared DD diagnostic view is selected, so their fetches
    // fold into that condition - the default configuration skips two control
    // fetches per pixel (bit-identical: the state the skipped fetches would
    // resolve is never consumed).
    const bool ddNeeded = EFX_LC_OverrideDD || (debugMode >= 7 && debugMode <= 9);
    float4 EFX_FW4 = ddNeeded ? EFX_Kernel_Texel(4) : float4(0.0, 0.0, 0.0, 0.0);
    float4 EFX_FW5 = ddNeeded ? EFX_Kernel_Texel(5) : float4(0.0, 0.0, 0.0, 0.0);
    // Lazy grain texels (the shared resolution shape the AdaptiveLens composite
    // documents): with Override Film Grain off the two grain control texels
    // are never consumed (EFX_Kernel_FilmGrainDelta returns the zero delta
    // before reading the state), so their fetches fold into the override
    // condition - the default configuration skips two control fetches per
    // pixel. Bit-identical whenever the override is on (the identical
    // resolution, one predicate earlier).
    float4 EFX_FW10 = EFX_LC_OverrideGrain ? EFX_Kernel_Texel(10) : 0.0.xxxx;
    float4 EFX_FW11 = EFX_LC_OverrideGrain ? EFX_Kernel_Texel(11) : 0.0.xxxx;
    const EFX_GrainState grainState = EFX_Kernel_GrainState(EFX_LC_OverrideGrain, EFX_LC_Grain, EFX_LC_GrainAmount, EFX_LC_GrainSize,
                                                            EFX_LC_GrainAnchor, EFX_LC_GrainShadowReach, EFX_LC_GrainHighlightReach,
                                                            EFX_LC_GrainDecorrelation, EFX_FWActive, EFX_FW10, EFX_FW11);
    const EFX_DebandDitherState ddState = EFX_Kernel_DebandDitherState(EFX_LC_OverrideDD, EFX_LC_DebandMode, EFX_LC_DebandStrength, EFX_LC_DebandThreshold, EFX_LC_DebandSampling, EFX_LC_DitherMode, EFX_LC_DitherStrength, EFX_LC_OutputBitDepth, EFX_FWActive, EFX_FW4, EFX_FW5, (int)EFX_FW2.z);
    // Strength-0 exact-identity bypass (the shared Detail contract - Clarity's
    // form, now held by every Detail effect): at Strength 0 the response is
    // provably zero (saturate(amount * 0.5) is 0 outside the own diagnostic
    // view 6; the block-statistics pass already folds out under the same
    // verdict), so the analysis fetch, the response math and the composite
    // are dead work - and an artistic blend mode would have recomposed the
    // untouched source WITH ITSELF (Add doubles it, Multiply squares it), a
    // non-identity output for a neutral setting. The direct source return is
    // exact in every blend mode. The own diagnostic view (6) keeps the full
    // path; the shared views 0-5 and the DD previews 7-9 render through
    // EFX_DebugOutput / the DD stage exactly as before. With Override DD on
    // the region-restricted application is inert here (no active region) and
    // is skipped; with it off the framework's full-screen pass covers the
    // frame exactly once.
    if (!(EFX_LC_Strength > 0.0) && debugMode != 6)
    {
        float4 bypassColor = src;
        if (debugMode >= 7 && debugMode <= 9)
            bypassColor = EFX_Kernel_DebandDither(bypassColor, uv, pos.xy, ddState, debugMode, 7);
        return EFX_DebugOutput(src, src, bypassColor, debugMode, 0.0.xxx, uv, EFX_FWActive,
                               depthState.layer, depthState.nearBound, depthState.farBound,
                               depthState.cull, depthState.usable);
    }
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
    // Edge Protection leverage matches Sharpening's (max(0, 0.7 + (EP-0.5)*4)):

    // reference; the upper half (0.5->1.0) widens to 2.7 so the slider has

    // was too weak — EP 0..1 only attenuated the residual ~14% at typical
    // contrast; this ~doubles the leverage, consistent with Sharpening).
    // Implementations 1-2 consume it as their edge gate; implementation 0
    // resolves its gate through the shared guided-filter coefficients
    // instead, and the CLAHE/Kuwahara/fusion implementations gate through
    // their own response shapes.
    float edgeCoeff = max(0.0, 0.7 + (EFX_LC_EdgeProtection - 0.5) * 4.0);
    float3 result = c;
    float3 diagnostic = 0.0.xxx;

    // Uniform-coherent response gate (the strength and selector are uniform
    // for a draw, so these conditions never diverge per pixel): the Strength-0
    // exact-identity bypass above already returned for the neutral
    // configuration in every blend mode; below it each response term
    // multiplies or blends by the strength - and the CLAHE
    // implementation never reads
    // the analysis neighborhood, so the shared fetch (4-24 back-buffer
    // taps) and the response branches fold out entirely unless there is
    // response or diagnostic work to do. The zero-initialized fallbacks are
    // only ever read behind the same predicate that assigns them.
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
        // Impl 4 (CLAHE) reads the quarter-res block statistics instead, so it
        // never pays the 4-24-tap fetch.
        EFX_RingNeighborhood(uv, px, quality, EFX_LC_Detail, average, axialSum, axialLuma, diagLuma,
                             n3, s3, e3, w3, ne3, nw3, se3, sw3, lumaMin, lumaMax,
                             lcRing1Average, lcDilatedAverage);
        // Impl-scoped envelopes (uniform-coherent selector gates; the fetch above
        // stays common because every non-CLAHE implementation reads its taps, but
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

    if (lcResponse && EFX_LC_Implementation == 0)
    {
        // Local Contrast: wide-radius unsharp driven by a guided-filter
        // variance gate (He et al. 2010 — the state-of-the-art edge-aware
        // local contrast mechanism). The guided filter's linear coefficient
        //   a = localVar / (localVar + eps)
        // bounds the filter's output within the local input range by
        // construction, so the detail extracted (1 - a) * highPass cannot
        // create halos across edges: a -> 1 on edges (gate -> 0, no
        // amplification across the edge), a -> 0 on flat regions (gate -> 1,
        // full amplification of genuine local detail). This supersedes the

        // was an ad-hoc approximation of the same property without the
        // variance-domain derivation.
        // The variance is the TRUE ring-1 variance over the taps already in

        // over-estimates every textured distribution with an outlier by >= 2x,
        // clamping the gate near zero on textured regions the guided model
        // should enhance - while on true edges (a two-point distribution at
        // span extremes) the bound IS the true variance, so edge protection is
        // unchanged. The regularization eps is scaled by
        // Edge Protection: large eps at EP -> 0 (loose gating, full
        // enhancement up to the edge — the contract's "0 disables edge
        // gating" maps to the EP <= 0 special case which bypasses the guided
        // gate entirely, gate = 1.0); small eps at EP -> 1 (tight gating,
        // strong halo suppression). The calibration matches the shipped
        // range-gate response at the 0.5 reference (eps ~0.05 reproduces the

        // renders close to the default behavior while the slider endpoints
        // deliver the full SOTA range. Intensity shapes the gate softness AND
        // scales the response (preserved).

        // it fed was superseded by the variance-confidence form below.)
        // True variance from the ring-1 taps: the axial four always, the
        // diagonal four at Balanced and above (Performance's ring is
        // axial-only). Zero extra fetches - the taps are already in registers.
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
        // Tier 2 wiring: the guided-filter local linear model's closed-form

        // same signal (the ring span variance), so the shared
        // EFX_GuidedCoefficients solve (EchelonFX_Common.fxh) reduces to the
        // exact closed form a = localVar / (localVar + eps) with a zero
        // b intercept - materialized directly here so the helper call's dead
        // b half of the solve stays out of this gate's compiled path. The
        // shared core remains the law for every guided-model consumer.
        float guidedA = localVar * rcp(max(localVar + epsGF, EFX_EPSILON));
        // max(., 0.0) is bit-identical at runtime: the guided coefficient is
        // localVar / (localVar + eps) with a positive eps, so 1 - a lies in
        // (0, 1] for every reachable input; the floor only defines the pow at
        // the fp32 rounding edge (the raw pow produced NaN there).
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
        // sector weighting (sector exponent +2 at Ultra).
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

            // an axial cross difference) biased sector selection toward axial
            // structures; the canonical quadrant variance treats all
            // orientations equally and tracks diagonal edges correctly.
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
        float sectorExp = lerp(2.0, 6.0, EFX_LC_Intensity) + ((quality >= 3) ? 2.0 : 0.0);
        float wNE = rcp(1.0 + pow(vNE, sectorExp));
        float wSE = rcp(1.0 + pow(vSE, sectorExp));
        float wSW = rcp(1.0 + pow(vSW, sectorExp));
        float wNW = rcp(1.0 + pow(vNW, sectorExp));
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
        // CLAHE Luma Normalization: per-block min/max luma range stretch with
        // a contrast floor AND a true clip limit (the state-of-the-art CLAHE
        // methodology — the contrast limit caps the maximum stretch factor so
        // high-variance blocks do not over-amplify, the same property the
        // histogram clip limit enforces in the full CLAHE algorithm),
        // bilinearly interpolated between blocks, plus an optional smoothstep
        // S-curve. Chroma is preserved through a bounded luma-ratio
        // reconstruction (CLAHE methodology, original implementation).

        // pixel-center uv domain it is the identity, and its full-res
        // half-texel clamp is a no-op against this quarter-res texture with
        // CLAMP addressing - the first stats texel center sits far inside the
        // clamp bound.)
        float4 stats = tex2Dlod(EFX_LC_BlockStatsSampler, float4(uv, 0.0, 0.0));
        float mn = stats.r;
        float mx = stats.g;
        // Detail maps the block-range floor: tight local adaptation at 1
        // (small floor), gentle broad normalization at 0 (large floor); the
        // 0.5 reference reproduces the shipped floor exactly.
        float rangeFloor = lerp(0.5, 0.05, EFX_LC_Detail);
        // Original block span (clamped to a tiny epsilon to avoid 0/0 on
        // perfectly flat blocks). The clip limit compares the stretched span
        // against this original — the CLAHE contract is "limit the
        // amplification of the local histogram", which in the min/max form
        // is exactly the stretch factor.
        float originalSpan = max(mx - mn, EFX_EPSILON);
        float span = max(mx - mn, rangeFloor);
        float mid = (mn + mx) * 0.5;
        // CLAHE clip limit: cap the stretch factor at a user-tunable ceiling
        // (2x at Detail 0 -> 8x at Detail 1, the same control that owns the
        // range floor — together they shape the local adaptation strength).
        // High-variance blocks (mx - mn large) are unaffected because the
        // stretch factor is already <= 1 (the range floor does not engage);
        // low-variance blocks (mx - mn small) are bounded to the clip ceiling
        // instead of being stretched by the full rangeFloor/(mx-mn) ratio.

        // stretch factor is below the clip ceiling (bit-identical for
        // in-contract block statistics where span == max(mx-mn, rangeFloor)
        // and the resulting stretch is <= the ceiling).
        float clipCeiling = lerp(2.0, 8.0, saturate(EFX_LC_Detail));
        float stretchFactor = span / originalSpan;
        if (stretchFactor > clipCeiling)
        {
            span = originalSpan * clipCeiling;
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

        // remap below lumaC 0.05 and could invert its direction (a pixel the
        // remap said to brighten x3 at lumaC 0.01 read 0.73 - darkened). The
        // symmetric form keeps the exact ratio where lumaC >> 0.05, preserves
        // the remap's direction everywhere and relaxes smoothly to neutral
        // (1.0) at black, so sensor noise in crushed shadows is never
        // amplified by a tiny-denominator gain.
        float ratio = clamp((outLuma + 0.05) / (lumaC + 0.05), 0.25, 4.0);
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
        // Bounded-ratio contract (shared with the CLAHE and Exposure-Fusion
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
        // Symmetric ratio regularization (see the CLAHE branch): direction-
        // preserving below the 0.05 knee, exactly neutral at black.
        float ratio = clamp((fusedLuma + 0.05) / (lumaC + 0.05), 0.25, 4.0);
        result = lerp(c, c * ratio, saturate(amount * 0.5) * toneGate);
        diagnostic = saturate((wMax - wMin) * 4.0).xxx;
    }
    // Any other selector value (hand-edited presets; ReShade clamps UI
    // selections, not preset files) keeps the pre-initialized neutral
    // result = c - the same out-of-contract policy the Sharpening, Bloom and

    // rendered a different implementation than the one selected).

    // Full-screen pass: region is the shared depth-range gate (presence 1.0),
    // collapsing to full screen when no usable game depth buffer is available.
    float region = EFX_Kernel_DepthGate(uv, depthState, 1.0);
    float4 raw = float4(result, src.a);
    // The grain presence rides the Strength gate (the shared Strength-0 neutral
    // contract Clarity's bypass documents): at Strength 0 the effect has no
    // active regions, so the LOCAL grain layer is inert exactly like the
    // response itself (the framework's global full-screen grain pass still
    // covers the frame when the override is off).
    float3 grainDelta = EFX_Kernel_FilmGrainDelta(EFX_LC_OverrideGrain, grainState, pos.xy, raw.rgb, (EFX_LC_Strength > 0.0) ? 1.0 : 0.0, EFX_LC_Timer * 0.001, debugMode);
    float4 finalColor = EFX_CompositeMasked(src, raw, blendMode, opacity, region, grainDelta);
    // Shared Debanding & Dithering stage: debanding first, dithering last.
    // The effect-specific diagnostic 6 bypasses it (its content never reaches
    // the composite - EFX_DebugOutput renders the diagnostic slot there), the
    // documented exemption policy the depth-of-field and bloom composites use.
    if (debugMode != 6)
        {

            // here: the Strength-0/debug-6 bypass above already returned, and
            // view 6 never reaches the DD stage.)
            if (EFX_LC_OverrideDD)
            {
                // Override Debanding & Dithering ON: the shared stage is restricted to
                // the areas or regions where this effect is active - outside the region
                // the composite passes through untouched. OFF inherits the framework's
                // global full-screen settings, applied across this effect's output.
                float4 ddProcessed = EFX_Kernel_DebandDither(finalColor, uv, pos.xy, ddState, debugMode, 7);
                finalColor = float4(lerp(finalColor.rgb, ddProcessed.rgb, saturate(region)), finalColor.a);
            }
            else if (debugMode >= 7 && debugMode <= 9)
            {
                // Override OFF + shared Debanding & Dithering diagnostic view: render
                // the on-demand preview of the resolved (global) systems. The global
                // application itself lives in the framework's full-screen DebandDither
                // pass, which covers the entire frame exactly once before any EchelonFX
                // effect runs - the composite passes through untouched here, so the
                // shared settings are never applied a second time.
                finalColor = EFX_Kernel_DebandDither(finalColor, uv, pos.xy, ddState, debugMode, 7);
            }
            // Override OFF, normal output: inherits the framework's full-screen
            // debanding & dithering application (no per-effect re-application).
        }
    return EFX_DebugOutput(src, raw, finalColor, debugMode, diagnostic, uv, EFX_FWActive,
                           depthState.layer, depthState.nearBound, depthState.farBound,
                           depthState.cull, depthState.usable);
}

technique EchelonFX_LocalContrast <
    enabled = false;
    ui_label = "EchelonFX | Local Contrast";
    ui_tooltip =
        "********************************************************\n"
        "*                                                      *\n"
        "*              EchelonFX | Local Contrast              *\n"
        "*                                                      *\n"
        "********************************************************\n"
        "\n"
        "Seven wide-radius local contrast methods behind one\n"
        "shared set of controls. Detail radius and edge\n"
        "protection shape the response.\n"
        "\n"
        "Local Contrast: gated wide-radius unsharp mask\n"
        "Contrast-Adaptive Detail Clamp: edge-aware gain\n"
        "  clamped to the local envelope\n"
        "Noise-Aware Detail Recovery: suppresses\n"
        "  amplification in flat, noise-prone regions\n"
        "Edge-Protective Kuwahara: variance-weighted\n"
        "  quadrant means as edge-respecting detail\n"
        "CLAHE Luma Normalization: block luma-range\n"
        "  stretch with a contrast floor\n"
        "Amplitude-Gated Contrast: gain keyed to detail\n"
        "  amplitude, damping sub-noise and extremes\n"
        "Exposure-Fusion Contrast: fuses re-exposed\n"
        "  versions to recover highlight/shadow detail\n"
        "\n"
        "CLAHE adds one quarter-resolution block-statistics\n"
        "pass; every other mode pays only the main pass.\n"
        "Ships disabled by default - enable it in the\n"
        "technique list.\n"
        "\n"
        "********************************************************\n"
        "";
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
