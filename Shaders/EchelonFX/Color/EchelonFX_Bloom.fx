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

EchelonFX | Bloom

Extracts bright regions and spreads them across multiple scales to create a
controllable highlight glow.

===============================================================================*/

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
// Adaptation (the luminance-driven intensity and saturation controls).
// ---------------------------------------------------------------------------
uniform int EFX_Bloom_Implementation < ui_category = "Bloom"; ui_label = "Implementation"; ui_type = "combo"; ui_items = "Dual-Filter Bloom\0Multi-Scale Bloom\0Orton Glow\0HDR Highlight Bloom\0"; ui_tooltip =
        "Selects the bloom algorithm:\n"
        "Dual-Filter uses paired downsample and upsample filters.\n"
        "Multi-Scale combines blur responses at several scales.\n"
        "Orton Glow blends a threshold-free softened scene with\n"
        "the source.\n"
        "HDR Highlight Bloom adds a highlight-focused glow with\n"
        "controlled highlight roll-off.";  ui_category_closed = 1;> = 0;

// Translate the ranked UI selection to the pre-existing shader implementation ID.
int EFX_Bloom_Implementation_Stable()
{
    const int selected = EFX_Bloom_Implementation;
    switch (selected)
    {
        case 0: return 1;
        case 1: return 0;
        case 2: return 2;
        case 3: return 3;
        default: return selected;
    }
}
#define EFX_Bloom_Implementation EFX_Bloom_Implementation_Stable()

uniform int EFX_Bloom_Quality < ui_category = "Bloom"; ui_label = "Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip =
        "Controls the sampling footprint and reconstruction\n"
        "quality. Separable blur modes add radii at higher tiers;\n"
        "ring gathers use larger neighborhoods. Dual-Filter keeps\n"
        "its four-tap pattern and scales sample spacing. Symmetric\n"
        "Gaussian Sampling adds mirrored taps to separable modes.\n"
        "Global follows Framework Quality.\n"
        ""; > = 1;





uniform float EFX_Bloom_Strength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Bloom"; ui_label = "Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Master mix of the whole effect: 0 leaves the image\n"
        "untouched (the composite fast-paths to the source), 1\n"
        "applies the full bloom contribution. The wide diffusion\n"
        "glow and film halation live in the dedicated 'EchelonFX |\n"
        "Diffusion' effect with its own master pair.\n"
        ""; > = 1.0;

uniform float EFX_Bloom_Intensity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Bloom"; ui_label = "Intensity"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip =
        "Gain applied to the bloom layer before the Strength mix.\n"
        "Higher values brighten the glow; 0 disables its intensity.\n"
        ""; > = 1.05;

uniform int EFX_Bloom_GlowBodyHeader < ui_type = "radio"; ui_category = "Bloom"; ui_label = " "; ui_text = "\nBloom : Glow Body"; ui_tooltip =
        "Section label, not a functional control: the settings\n"
        "below shape the glow body itself - the master mix and the\n"
        "glow gain, the spatial extent and blur regulation of the\n"
        "kernels and the edge-aware tap rejection that stops the\n"
        "glow from bleeding across bright/dark edges. This header\n"
        "is inert and has no effect on the image.\n"
        ""; > = 0;

uniform float EFX_Bloom_Radius < __UNIFORM_SLIDER_FLOAT1 ui_category = "Bloom"; ui_label = "Radius"; ui_min = 0.5; ui_max = 4.0; ui_step = 0.1; ui_tooltip =
        "Scales the half-resolution blur distance of the bloom\n"
        "chain; the wide scale runs at 2.4x this radius and the\n"
        "sparse third scale beyond it. Dual-Filter Bloom scales its\n"
        "pyramid offsets, Orton Glow its variable radius.\n"
        ""; > = 1.0;
uniform bool EFX_Bloom_SymmetricKernel < ui_category = "Bloom"; ui_label = "Symmetric Gaussian Sampling"; ui_tooltip =
        "Optional centered sampling for separable blur modes.\n"
        "On adds mirrored taps at each radius to remove the\n"
        "directional bias of the one-sided kernel. Off keeps the\n"
        "one-sided tap path and its lower sample cost. Dual-Filter\n"
        "Bloom is centered by construction (its paired taps have\n"
        "no directional bias), so it has no one-sided path to fix.\n"
        ""; > = false;

uniform float EFX_Bloom_BlurIntensity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Bloom"; ui_label = "Blur Intensity"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Magnitude of the blur the active implementation applies to\n"
        "its extracted highlights - the regulation of how strongly\n"
        "the kernels blur, independent of the spatial Radius (which\n"
        "governs the blur extent only).\n"
        ""; > = 1.0;
uniform float EFX_Bloom_CurveSpread < __UNIFORM_SLIDER_FLOAT1 ui_category = "Bloom"; ui_label = "Bloom Curve Spread"; ui_min = 0.15; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Controls the scale blend: the pooled-scale weights in\n"
        "Multi-Scale and HDR Highlight Bloom, Orton Glow's wide/tight\n"
        "mix and Dual-Filter's coarse/fine balance. Lower values\n"
        "emphasize the wide haze; higher values retain more structure.\n"
        ""; > = 0.45;
uniform float EFX_Bloom_SpectralSpread < __UNIFORM_SLIDER_FLOAT1 ui_category = "Bloom"; ui_label = "Spectral Spread"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Wavelength-dependent glow spread (lens dispersion): the\n"
        "blue glow leans toward the wider scales and the red glow\n"
        "toward the tighter ones, so highlights gain a subtle\n"
        "spectral fringe instead of one neutral halo. Shifts the\n"
        "scale weights per channel, so the Multi-Scale, HDR and\n"
        "Orton implementations pay no extra samples. 0 keeps the\n"
        "wavelength-uniform glow exactly.\n"
        ""; > = 0.0;
uniform float EFX_Bloom_EdgeProtection < __UNIFORM_SLIDER_FLOAT1 ui_category = "Bloom"; ui_label = "Edge Protection"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Rejects color-dissimilar taps to stop glow bleeding across\n"
        "edges, and suppresses isolated bright firefly samples in\n"
        "the separable and downsample taps; the third-scale ring\n"
        "gather and the Dual-Filter upsample apply no firefly\n"
        "weighting. 0 disables both forms of rejection.\n"
        ""; > = 0.3;
uniform bool EFX_Bloom_KarisAverage < ui_category = "Bloom"; ui_label = "Karis Average"; ui_tooltip =
        "Weights every bloom downsample tap by 1/(1+luminance)\n"
        "(the Karis average) instead of the Edge Protection\n"
        "firefly curve, so one flickering supra-threshold\n"
        "highlight (a sun glint, a flash, bright UI) cannot\n"
        "dominate the blur-chain averages and pulse the bloom\n"
        "core frame to frame. Off keeps the firefly-weighted\n"
        "average unchanged.\n"
        ""; > = false;
uniform int EFX_Bloom_HighlightExtractionHeader < ui_type = "radio"; ui_category = "Bloom"; ui_label = " "; ui_text = "\nBloom : Highlight Extraction"; ui_tooltip =
        "Section label, not a functional control: the settings\n"
        "below decide what enters the bloom chain - the luminance\n"
        "threshold where the knee begins, the soft-knee width below\n"
        "it and the expansion headroom that pushes bright\n"
        "highlights into the glow. This header is inert and has no\n"
        "effect on the image.\n"
        ""; > = 0;
uniform float EFX_Bloom_Threshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Bloom"; ui_label = "Highlight Threshold"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.005; ui_tooltip =
        "Luminance where the bloom knee begins, in the\n"
        "inverse-tonemapped expanded range. HDR Highlight Bloom\n"
        "uses gamma-2.2 for SDR unless Exact sRGB Transfer is on;\n"
        "scRGB is linear and PQ/HLG remain encoded (not absolute-nit).\n"
        "Other implementations use their source domain, so the\n"
        "same threshold can select different highlights. Orton\n"
        "Glow ignores this control and extracts the full scene.\n"
        ""; > = 0.30;
uniform float EFX_Bloom_Knee < __UNIFORM_SLIDER_FLOAT1 ui_category = "Bloom"; ui_label = "Highlight Knee"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip =
        "Width of the quadratic soft knee below the Highlight\n"
        "threshold, as a fraction of the threshold. The fine 0.01\n"
        "step gives precise control across all implementations. 0\n"
        "produces a hard cut; larger values ramp highlights in\n"
        "smoothly and suppress threshold popping. Orton Glow\n"
        "ignores the knee because its extraction is threshold-free.\n"
        ""; > = 0.5;
uniform float EFX_Bloom_MaxBrightness < __UNIFORM_SLIDER_FLOAT1 ui_category = "Bloom"; ui_label = "Highlight Expansion Ceiling"; ui_min = 1.0; ui_max = 128.0; ui_step = 0.25; ui_tooltip =
        "Headroom multiplier of the inverse-Reinhard expansion;\n"
        "higher values push brighter highlights into the bloom\n"
        "chain and prevent bright sources from overwhelming the\n"
        "scene. The fine 0.25 step gives precise control. HDR\n"
        "Highlight Bloom uses it directly as the white point of the\n"
        "forward tonemap.\n"
        ""; > = 12.0;
uniform int EFX_Bloom_HighlightColorHeader < ui_type = "radio"; ui_category = "Bloom"; ui_label = " "; ui_text = "\nBloom : Highlight Color"; ui_tooltip =
        "Section label, not a functional control: the settings\n"
        "below tune the color quality of the extracted highlight\n"
        "layer - its saturation and its color-multiplier tint. This\n"
        "header is inert and has no effect on the image.\n"
        ""; > = 0;
uniform float EFX_Bloom_HighlightSaturation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Bloom"; ui_label = "Highlight Saturation"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip =
        "Saturation of the extracted highlight layer: 0 renders a\n"
        "monochrome glow, 1 keeps the highlight colors, 2 doubles\n"
        "their chroma.\n"
        ""; > = 1.0;
uniform float3 EFX_Bloom_HighlightTint < ui_category = "Bloom"; ui_label = "Highlight Tint"; ui_type = "color"; ui_tooltip =
        "Color multiplier on the extracted highlight layer. Neutral\n"
        "white by default.\n"
        ""; > = float3(1.0, 1.0, 1.0);
uniform int EFX_Bloom_SceneAdaptationHeader < ui_type = "radio"; ui_category = "Bloom"; ui_label = " "; ui_text = "\nBloom : Scene Adaptation"; ui_tooltip =
        "Section label, not a functional control: the settings\n"
        "below adapt the glow to the scene content - the\n"
        "luminance-weighted intensity scaling and the bright-scene\n"
        "desaturation (both neutral at their 0 defaults). This\n"
        "header is inert and has no effect on the image.\n"
        ""; > = 0;
uniform float EFX_Bloom_SceneIntensity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Bloom"; ui_label = "Scene-Adaptive Intensity"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip =
        "Scene-adaptive bloom intensity: scales the bloom\n"
        "contribution by the local source luminance so brighter\n"
        "areas receive proportionally more bloom and dark areas\n"
        "receive less (the 0.25 floor prevents bloom from fully\n"
        "dying in shadows). 0 (the default) keeps the static\n"
        "intensity.\n"
        ""; > = 0.0;
uniform float EFX_Bloom_SceneSaturation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Bloom"; ui_label = "Scene-Adaptive Saturation"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip =
        "Scene-luma-driven bloom desaturation: desaturates the\n"
        "bloom toward its own luminance in bright scenes\n"
        "(simulating the eye's adaptation to bright light) and\n"
        "keeps it saturated in dark scenes. 0 (the default) keeps\n"
        "the static saturation; values up to 2 apply progressively\n"
        "stronger scene-adaptive desaturation across all\n"
        "implementations.\n"
        ""; > = 0.0;

// ---------------------------------------------------------------------------
// Shared framework systems. Order: Blending -> Film Grain -> Depth Buffer ->
// Debanding & Dithering -> Debug. Each group resolves through the centralized
// EchelonFX kernel contract with its own Override toggle first; disabling an
// override inherits the framework globals, enabling it uses the local values
// (stored local values are never destroyed by switching).
// ---------------------------------------------------------------------------

uniform bool EFX_Bloom_ExactSRGB < ui_category = "Color Management"; ui_category_closed = 1; ui_label = "Exact sRGB Transfer"; ui_tooltip =
        "Use piecewise sRGB in HDR Highlight Bloom for SDR. Off keeps\n"
        "the existing gamma-2.2 approximation. scRGB stays linear;\n"
        "PQ/HLG remain encoded and are not decoded by this option.\n"
        ""; > = false;

float3 EFX_Bloom_ToLinearHDR(float3 c)
{
#if EFX_BUFFER_IS_HDR
    return EFX_ToLinearHDR(c);
#else
    return EFX_Bloom_ExactSRGB ? EFX_ToLinearHDRExactSRGB(c) : EFX_ToLinearHDR(c);
#endif
}
float3 EFX_Bloom_FromLinearHDR(float3 c)
{
#if EFX_BUFFER_IS_HDR
    return EFX_FromLinearHDR(c);
#else
    return EFX_Bloom_ExactSRGB ? EFX_FromLinearHDRExactSRGB(c) : EFX_FromLinearHDR(c);
#endif
}

uniform bool EFX_Bloom_OverrideBlend < ui_category = "Blending"; ui_category_toggle = 1; ui_label = "Override Blending Mode"; ui_tooltip =
        "When enabled, this effect uses its local Blend Mode and\n"
        "Opacity. Otherwise, it follows the Framework blending\n"
        "settings.\n"
        "";  ui_category_closed = 1;> = false;
uniform int EFX_Bloom_Blend < ui_category = "Blending"; ui_label = "Blend Mode"; ui_type = "combo"; ui_items = "Normal\0Add\0Screen\0Multiply\0Overlay\0Soft Light\0Hard Light\0Difference\0Lighten\0Darken\0Color Dodge\0Color Burn\0Exclusion\0Hue\0Saturation\0Color\0Luminosity\0Linear Burn\0Linear Dodge\0Vivid Light\0Linear Light\0Pin Light\0Hard Mix\0"; ui_tooltip =
        "Selects how this effect is composited with the source\n"
        "image. Normal uses the standard effect composite; other\n"
        "modes apply the selected blend operation.\n"
        ""; > = 0;
uniform float EFX_Bloom_Opacity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Blending"; ui_label = "Opacity"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Final mix between the game image and the composited bloom\n"
        "result.\n"
        ""; > = 1.0;

uniform bool EFX_Bloom_OverrideGrain <
    ui_category = "Film Grain";
    ui_category_toggle = 1;
    ui_label = "Override Film Grain";
    ui_tooltip =
        "When enabled, this effect uses its local Film Grain\n"
        "settings within its active region. Otherwise, it follows\n"
        "the Framework grain settings.\n"
        "";
 ui_category_closed = 1;> = false;
uniform int EFX_Bloom_Grain <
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
uniform float EFX_Bloom_GrainAmount < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Film Grain Amount"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the framework's Film Grain Amount - only\n"
        "active when Override Film Grain is enabled. Strength of\n"
        "the grain (0 bypasses before any noise evaluation).\n"
        ""; > = 0.0;
uniform float EFX_Bloom_GrainSize < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Film Grain Size"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.05; ui_tooltip =
        "LOCAL override of the framework's Film Grain Size - only\n"
        "active when Override Film Grain is enabled. Grain cell\n"
        "size in pixels.\n"
        ""; > = 1.0;
uniform float EFX_Bloom_GrainAnchor < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Anchor"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the framework's Grain Anchor - only\n"
        "active when Override Film Grain is enabled. The luminance\n"
        "the grain response is centered on.\n"
        ""; > = 0.18;
uniform float EFX_Bloom_GrainShadowReach < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Shadow Reach"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the framework's Grain Shadow Reach -\n"
        "only active when Override Film Grain is enabled. How far\n"
        "below the anchor the grain response fades out.\n"
        ""; > = 0.18;
uniform float EFX_Bloom_GrainHighlightReach < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Highlight Reach"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the framework's Grain Highlight Reach -\n"
        "only active when Override Film Grain is enabled. How far\n"
        "above the anchor the grain response fades out.\n"
        ""; > = 0.5;
uniform float EFX_Bloom_GrainDecorrelation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Color Decorrelation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "LOCAL override of the framework's Grain Color\n"
        "Decorrelation - only active when Override Film Grain is\n"
        "enabled. Mix between monochrome grain and independent\n"
        "per-channel dye-layer grain.\n"
        ""; > = 0.0;

uniform float EFX_Bloom_GrainAnimationSpeed < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Film Grain"; ui_label = "Grain Animation Speed";
    ui_min = 0.0; ui_max = 4.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the Framework Grain Animation Speed.\n"
        "0 freezes the selected pattern; 1 is nominal; higher values\n"
        "accelerate its flicker or shimmer. Used only while Override\n"
        "Film Grain is enabled.";
> = 1.0;

uniform bool  EFX_Bloom_OverrideDepth < ui_category = "Depth Buffer"; ui_category_toggle = 1; ui_label = "Override Depth Buffer"; ui_tooltip =
        "When enabled, this effect uses its local Depth Range\n"
        "settings. Otherwise, it follows the Framework depth\n"
        "settings.\n"
        "";  ui_category_closed = 1;> = false;
uniform int   EFX_Bloom_DepthLayer < ui_category = "Depth Buffer"; ui_label = "Depth Range"; ui_type = "combo"; ui_items = "Full Screen\0Foreground\0Midground\0Background\0Midground + Background\0Custom Range\0"; ui_tooltip =
        "Limits where the effect renders, in ReShade normalized\n"
        "linearized depth.\n"
        ""; > = 0;
uniform float EFX_Bloom_DepthNear < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Near Depth Layer"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip =
        "Near culling point for the Custom Range preset.\n"
        ""; > = 0.0;
uniform float EFX_Bloom_DepthFar < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Far Depth Layer"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip =
        "Far culling point for the Custom Range preset.\n"
        ""; > = 1.0;
uniform float EFX_Bloom_DepthCull < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Culling Softness"; ui_min = 0.0; ui_max = 0.25; ui_step = 0.005; ui_tooltip =
        "Width of the smooth transition at both culling points.\n"
        ""; > = 0.02;
// ---------------------------------------------------------------------------
// Debanding & Dithering group - the per-effect counterpart of the
// framework globals, applied to this effect's composite output through the
// shared kernel stage (Override toggle first; inherits the framework globals
// while OFF; stored values survive switching in either direction).
// ---------------------------------------------------------------------------
uniform bool EFX_Bloom_OverrideDD < ui_category = "Debanding & Dithering"; ui_category_toggle = 1; ui_label = "Override Debanding & Dithering"; ui_tooltip =
        "When enabled, this effect uses its local debanding and\n"
        "dithering settings within its active region. Otherwise, it\n"
        "follows the Framework settings.\n"
        "";  ui_category_closed = 1;> = false;
uniform int EFX_Bloom_DebandMode < ui_category = "Debanding & Dithering"; ui_label = "Debanding System"; ui_type = "combo"; ui_items = "Off\0Standard\0Advanced\0"; ui_tooltip =
        "Per-effect counterpart of the framework's 'Debanding\n"
        "system' selector, applied to this effect's composite\n"
        "output only while 'Override Debanding & Dithering' is\n"
        "enabled. Off costs nothing; Standard runs one neighborhood\n"
        "pass at the resolved sampling quality; Advanced runs two\n"
        "passes, the second at a doubled radius, for wider banding\n"
        "steps.\n"
        ""; > = 0;
uniform float EFX_Bloom_DebandStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Debanding Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Per-effect counterpart of the framework's 'Debanding\n"
        "strength' slider: how far threshold-accepted neighborhood\n"
        "evidence may pull this effect's output toward the local\n"
        "average. Applies only while 'Override Debanding &\n"
        "Dithering' is enabled.\n"
        ""; > = 0.75;
uniform float EFX_Bloom_DebandThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Banding Detection Threshold"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.05; ui_tooltip =
        "Per-effect counterpart of the framework's 'Banding\n"
        "detection threshold' slider, in LSB units of the resolved\n"
        "output bit depth: samples within this distance count as\n"
        "banding evidence, anything beyond is preserved as detail.\n"
        "Applies only while 'Override Debanding & Dithering' is\n"
        "enabled.\n"
        ""; > = 1.0;
uniform int EFX_Bloom_DebandSampling < ui_category = "Debanding & Dithering"; ui_label = "Sampling Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip =
        "Per-effect counterpart of the framework's 'Sampling\n"
        "quality' selector: Performance and Balanced sample 4 taps\n"
        "in one iteration, Quality and Ultra run two iterations (8\n"
        "taps) with Ultra fading acceptance smoothly. Global\n"
        "follows the shared quality level of the 'EchelonFX |\n"
        "Framework' effect. Applies only while 'Override Debanding\n"
        "& Dithering' is enabled.\n"
        ""; > = 4;
uniform int EFX_Bloom_DitherMode < ui_category = "Debanding & Dithering"; ui_label = "Dithering System"; ui_type = "combo"; ui_items = "Off\0Ordered\0Blue Noise\0"; ui_tooltip =
        "Per-effect counterpart of the framework's 'Dithering\n"
        "system' selector, applied to this effect's composite\n"
        "output after debanding: Off, Ordered (deterministic 8x8\n"
        "Bayer) or Blue Noise (the framework-shared original\n"
        "high-pass-ranked dither tile, point-sampled and tiled).\n"
        ""; > = 0;
uniform float EFX_Bloom_DitherStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Dithering Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Per-effect counterpart of the framework's 'Dithering\n"
        "strength' slider: 1.0 is the classic full-scale dither\n"
        "(+/- 0.5 LSB of the resolved output bit depth). Applies\n"
        "only while 'Override Debanding & Dithering' is enabled.\n"
        ""; > = 1.0;
uniform int EFX_Bloom_OutputBitDepth < ui_category = "Debanding & Dithering"; ui_label = "Output Bit Depth"; ui_type = "combo"; ui_items = "Auto\06-bit\08-bit\010-bit\016-bit\0"; ui_tooltip =
        "Per-effect counterpart of the framework's 'Output bit\n"
        "depth' selector: Auto resolves through ReShade's runtime\n"
        "color-space macros (reported back-buffer depth, 10 bits on\n"
        "the HDR10 encodings, half an FP16 mantissa step on scRGB);\n"
        "the manual entries override the detection. Applies only\n"
        "while 'Override Debanding & Dithering' is enabled.\n"
        ""; > = 0;

uniform int EFX_Bloom_Debug < ui_category = "Debug"; ui_label = "Debug View"; ui_type = "combo"; ui_items = "Normal\0Split Screen A/B\0Raw Effect\0Absolute Difference\0Signed Contribution\0Depth Buffer\0Extracted Highlights\0Bloom Buffer (Wide Scale)\0Implementation Identifier\0Banding Detection\0Debanding Contribution\0Dithering Signal\0"; ui_tooltip =
        "Diagnostic views; 0-5 are the shared EchelonFX debug views\n"
        "(Normal, Split Screen A/B against the framework-captured\n"
        "pristine frame, Raw Effect, Absolute Difference, Signed\n"
        "Contribution and the Depth Buffer layer view - views 3 and\n"
        "4 fold in the blending and depth-range contributions).\n"
        "";  ui_category_closed = 1;> = 0;

// ---------------------------------------------------------------------------
// Shared helpers. Every implementation resolves its kernels through these
// functions (plus the folded Common-core tap/ring/bright-pass helpers) so the
// tiers can never drift apart.
// ---------------------------------------------------------------------------
// Per-implementation base radius factor (implementations are isotropic).
float EFX_Bloom_RadiusFactor()
{
    // HDR Highlight Bloom uses tighter base spacing. Orton Glow keeps the
    // standard radius and modulates it per pixel by luminance.
    return (EFX_Bloom_Implementation == 3) ? 0.9 : 1.0;
}

// Base tap spacing in UV for one bloom scale. wideMul is 1.0 for the
// scale-1 chain and 2.4 for the scale-2 wide chain (kernel radius scales
// with spacing).
float2 EFX_Bloom_BlurSpacing(float wideMul, int quality)
{
    return ReShade::PixelSize * (2.0 * EFX_Bloom_Radius * EFX_QualityScale(quality) * EFX_Bloom_RadiusFactor() * wideMul);
}

// Gaussian tap weight. The line kernel pairs offsets around the center and
// normalizes by the accumulated weights, preserving constant fields across
// the finite sampling footprint.
float EFX_Bloom_GaussianWeight(float tap, float sigma)
{
    float s2 = max(2.0 * sigma * sigma, 1.0e-6);
    return exp(-(tap * tap) / s2);
}

// Edge Protection also controls firefly suppression where it is applied
// (the separable and downsample taps; the third-scale ring gather passes
// the coefficient as zero). Each such tap is weighted by
// 1 / (1 + coefficient * luminance), reducing isolated bright samples that
// would otherwise create a concentrated bloom core. At Edge Protection 0
// this term is neutral; at 1, a unit-luminance tap receives two-thirds of its
// base weight. Per-tap depth rejection remains disabled for Bloom.
float EFX_Bloom_FireflyCoeff()
{
    // Karis average (opt-in): the full 1/(1+luma) tap weighting of the
    // bright-pass downsample lineage - one flickering outlier self-attenuates
    // before it ever enters the blur chain. Off keeps the Edge Protection
    // firefly curve bit-identically.
    if (EFX_Bloom_KarisAverage)
        return 1.0;
    return saturate(EFX_Bloom_EdgeProtection) * 0.5;
}

// One weighted bloom tap. The caller computes the shared firefly coefficient
// once per pixel and passes it to every tap. Edge rejection uses this effect's
// Edge Protection setting; depth-edge rejection is disabled.
void EFX_Bloom_WeightTap(sampler2D src, float2 uv, float2 offset, float baseWeight,
                         float fireflyCoeff, float3 centerColor, inout float3 accum, inout float weightSum)
{
    EFX_KernelTap(src, uv, offset, baseWeight, fireflyCoeff, EFX_Bloom_EdgeProtection,
                  false, 0.0, centerColor, accum, weightSum);
}

// Separable Gaussian kernel. Symmetric Gaussian Sampling optionally adds
// mirrored taps for a centered response; when disabled the legacy one-sided
// path remains unchanged. Quality controls the 2/3/5/7 radius ladder and sigma.
void EFX_Bloom_LineTaps(sampler2D src, float2 uv, float2 axis, int quality,
                        float3 centerColor, inout float3 accum, inout float weightSum)
{
    // Sigma widens with the quality ladder: tighter kernels stay tight at
    // Performance (sigma 1.2, 2-tap); wider kernels spread the glow at Ultra
    // (sigma 2.0, 7-tap) so the multi-scale bloom's wide band reaches its
    // documented extent without the bell approximation's slow falloff.
    float sigma = (quality >= 3) ? 2.0 : ((quality >= 2) ? 1.7 : ((quality >= 1) ? 1.4 : 1.2));
    const float firefly = EFX_Bloom_FireflyCoeff();
    if (EFX_Bloom_SymmetricKernel)
    {
        // Paired offsets keep the tap layout centered. Content-aware edge
        // and firefly weights may still adapt independently per sample.
        const float2 offset1 = axis;
        const float2 offset2 = axis * 2.0;
        const float weight1 = EFX_Bloom_GaussianWeight(1.0, sigma);
        const float weight2 = EFX_Bloom_GaussianWeight(2.0, sigma);
        EFX_Bloom_WeightTap(src, uv,  offset1, weight1, firefly, centerColor, accum, weightSum);
        EFX_Bloom_WeightTap(src, uv, -offset1, weight1, firefly, centerColor, accum, weightSum);
        EFX_Bloom_WeightTap(src, uv,  offset2, weight2, firefly, centerColor, accum, weightSum);
        EFX_Bloom_WeightTap(src, uv, -offset2, weight2, firefly, centerColor, accum, weightSum);
        if (quality >= 1)
        {
            const float2 offset3 = axis * 3.0;
            const float weight3 = EFX_Bloom_GaussianWeight(3.0, sigma);
            EFX_Bloom_WeightTap(src, uv,  offset3, weight3, firefly, centerColor, accum, weightSum);
            EFX_Bloom_WeightTap(src, uv, -offset3, weight3, firefly, centerColor, accum, weightSum);
        }
        if (quality >= 2)
        {
            const float2 offset4 = axis * 4.0;
            const float2 offset5 = axis * 5.0;
            const float weight4 = EFX_Bloom_GaussianWeight(4.0, sigma);
            const float weight5 = EFX_Bloom_GaussianWeight(5.0, sigma);
            EFX_Bloom_WeightTap(src, uv,  offset4, weight4, firefly, centerColor, accum, weightSum);
            EFX_Bloom_WeightTap(src, uv, -offset4, weight4, firefly, centerColor, accum, weightSum);
            EFX_Bloom_WeightTap(src, uv,  offset5, weight5, firefly, centerColor, accum, weightSum);
            EFX_Bloom_WeightTap(src, uv, -offset5, weight5, firefly, centerColor, accum, weightSum);
        }
        if (quality >= 3)
        {
            const float2 offset6 = axis * 6.0;
            const float2 offset7 = axis * 7.0;
            const float weight6 = EFX_Bloom_GaussianWeight(6.0, sigma);
            const float weight7 = EFX_Bloom_GaussianWeight(7.0, sigma);
            EFX_Bloom_WeightTap(src, uv,  offset6, weight6, firefly, centerColor, accum, weightSum);
            EFX_Bloom_WeightTap(src, uv, -offset6, weight6, firefly, centerColor, accum, weightSum);
            EFX_Bloom_WeightTap(src, uv,  offset7, weight7, firefly, centerColor, accum, weightSum);
            EFX_Bloom_WeightTap(src, uv, -offset7, weight7, firefly, centerColor, accum, weightSum);
        }
    }
    else
    {
        // Compatibility path: preserve the original positive-offset tap order.
        EFX_Bloom_WeightTap(src, uv, axis * 1.0, EFX_Bloom_GaussianWeight(1.0, sigma), firefly, centerColor, accum, weightSum);
        EFX_Bloom_WeightTap(src, uv, axis * 2.0, EFX_Bloom_GaussianWeight(2.0, sigma), firefly, centerColor, accum, weightSum);
        if (quality >= 1)
            EFX_Bloom_WeightTap(src, uv, axis * 3.0, EFX_Bloom_GaussianWeight(3.0, sigma), firefly, centerColor, accum, weightSum);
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
}

float3 EFX_Bloom_RingGather(sampler2D src, float2 uv, float2 stepPx, int quality, float falloff,
                            float3 centerColor)
{
    return EFX_RingGather(src, uv, stepPx, quality, falloff, EFX_Bloom_EdgeProtection,
                          false, 0.0, centerColor);
}

// Bright-pass extraction applies shared highlight expansion and a soft knee,
// then adjusts highlight saturation and tint. HDR Highlight Bloom uses the
// shared working-domain conversion: approximate linearization for LDR, linear
// scRGB, and encoded-domain pass-through for PQ/HLG.
float3 EFX_Bloom_Extract(float3 c)
{
    c = max(c, 0.0);
    // Resolve the HDR Highlight Bloom working domain before extraction. LDR
    // uses the shared gamma-2.2 approximation and scRGB is linear; PQ/HLG are
    // passed through unchanged in their encoded domain. The composite returns
    // the result to the original source encoding before blending.
    bool hdrWorkingDomain = (EFX_Bloom_Implementation == 3);
    if (hdrWorkingDomain)
        c = EFX_Bloom_ToLinearHDR(c);
    // Orton Glow uses the full scene rather than a thresholded highlight
    // selection. Keep its extraction independent of the threshold/knee UI.
    const float threshold = (EFX_Bloom_Implementation == 2) ? 0.0 : EFX_Bloom_Threshold;
    float3 expanded = EFX_BrightPass(c, threshold, EFX_Bloom_Knee, EFX_Bloom_MaxBrightness);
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

// Dual-filter up stage. Four coarse samples contribute half the output
// weight and the finer level contributes the other half, preserving a
// constant field. BlurIntensity blends the result toward the fine level.
float4 EFX_Bloom_UpStage(float2 uv, int stage, int quality, sampler2D upSampler, sampler2D fineSampler)
{
    float2 offset = EFX_Bloom_BlurSpacing(1.0, quality) * (stage == 2 ? 1.0 : 2.0);
    float3 up = tex2Dlod(upSampler, float4(EFX_ClampUV(uv + offset), 0.0, 0.0)).rgb;
    up += tex2Dlod(upSampler, float4(EFX_ClampUV(uv - offset), 0.0, 0.0)).rgb;
    up += tex2Dlod(upSampler, float4(EFX_ClampUV(uv + float2(offset.x, -offset.y)), 0.0, 0.0)).rgb;
    up += tex2Dlod(upSampler, float4(EFX_ClampUV(uv + float2(-offset.x, offset.y)), 0.0, 0.0)).rgb;
    float3 fine = tex2Dlod(fineSampler, float4(EFX_ClampUV(uv), 0.0, 0.0)).rgb;
    // Curve Spread shifts the coarse/fine balance on this single-pyramid
    // implementation (the default 0.45 yields the original half/half
    // split); the two factors always sum to 2, so a constant field is
    // preserved.
    const float coarseWeight = 1.0 - (EFX_Bloom_CurveSpread - 0.45) * 0.6;
    const float fineWeight = 2.0 - coarseWeight;
    return float4(lerp(fine, up * (0.125 * coarseWeight) + fine * (0.5 * fineWeight), EFX_Bloom_BlurAmount()), 1.0);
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
    // [branch]: uniform-coherent pass-through; the blur kernel below stays
    // skipped on master-off frames instead of being speculatively evaluated.
    [branch] if ((!EFX_Bloom_MasterActive() || EFX_Bloom_BlurAmount() <= 0.0) && !(debugMode >= 6 && debugMode <= 8))
        return float4(tex2Dlod(EFX_Bloom_ExtractSampler, float4(EFX_ClampUV(uv), 0.0, 0.0)).rgb, 1.0);
    // [branch]: uniform implementation selector; only the selected
    // implementation's kernel executes (a flatten would run both).
    [branch] if (EFX_Bloom_Implementation == 1)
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
    // [branch]: uniform-coherent pass-through; the blur kernel below stays
    // skipped on master-off frames instead of being speculatively evaluated.
    [branch] if ((!EFX_Bloom_MasterActive() || EFX_Bloom_BlurAmount() <= 0.0) && !(debugMode >= 6 && debugMode <= 8))
        return float4(tex2Dlod(EFX_Bloom_HorizontalSampler, float4(EFX_ClampUV(uv), 0.0, 0.0)).rgb, 1.0);
    // [branch]: uniform implementation selector; only the selected
    // implementation's kernel executes (a flatten would run both).
    [branch] if (EFX_Bloom_Implementation == 1)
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
    // [branch]: uniform-coherent pass-through; the blur kernel below stays
    // skipped on master-off frames instead of being speculatively evaluated.
    [branch] if ((!EFX_Bloom_MasterActive() || EFX_Bloom_BlurAmount() <= 0.0) && !(debugMode >= 6 && debugMode <= 8))
        return float4(tex2Dlod(EFX_Bloom_BlurSampler, float4(EFX_ClampUV(uv), 0.0, 0.0)).rgb, 1.0);
    // [branch]: uniform implementation selector; only the selected
    // implementation's kernel executes (a flatten would run both).
    [branch] if (EFX_Bloom_Implementation == 1)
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
    // [branch]: uniform-coherent pass-through; the blur kernel below stays
    // skipped on master-off frames instead of being speculatively evaluated.
    [branch] if ((!EFX_Bloom_MasterActive() || EFX_Bloom_BlurAmount() <= 0.0) && !(debugMode >= 6 && debugMode <= 8))
        return float4(tex2Dlod(EFX_Bloom_HorizontalSampler, float4(EFX_ClampUV(uv), 0.0, 0.0)).rgb, 1.0);
    // [branch]: uniform implementation selector; only the selected
    // implementation's kernel executes (a flatten would run both).
    [branch] if (EFX_Bloom_Implementation == 1)
        return EFX_Bloom_UpStage(uv, 3, quality, EFX_Bloom_HorizontalSampler, EFX_Bloom_BlurSampler);
    return EFX_Bloom_LineStage(uv, 3, quality, EFX_Bloom_HorizontalSampler, EFX_Bloom_Implementation == 2);
}

// Third-scale reconstruction for Multi-Scale Bloom and HDR Highlight Bloom.
// The wide sparse gather runs at half resolution; the composite consumes one
// bilinear sample instead of evaluating its tap neighborhood at full
// resolution. The gather is a wide low-pass, so half-resolution pixel centers
// provide the intended coarse response while moving sampling work out of the
// full-resolution composite. The pass runs only for implementations that use
// this scale and when their contribution/diagnostic path needs the buffer.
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
    // Dual-Filter joins only while Spectral Spread is above zero: its blue
    // fringe reads the wide level this pass produces.
    bool implUsesScale3 = (EFX_Bloom_Implementation == 0 || EFX_Bloom_Implementation == 3
        || (EFX_Bloom_Implementation == 1 && EFX_Bloom_SpectralSpread > 0.0));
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
float4 EFX_Bloom_ExtractPS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    float4 EFX_FW0 = EFX_Kernel_Texel(0);
    float4 EFX_FW2 = EFX_Kernel_Texel(2);
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_Bloom_FrameCount);
    const int debugMode = EFX_Kernel_Debug(EFX_Bloom_Debug, EFX_FWActive, (int)EFX_FW2.a);
    // [branch]: uniform-coherent pass-through; the bright-pass extraction
    // below stays skipped on master-off frames.
    [branch] if (!EFX_Bloom_MasterActive() && !(debugMode >= 6 && debugMode <= 8))
        return float4(0.0, 0.0, 0.0, 1.0);
    return float4(EFX_Bloom_Extract(EFX_SampleColor(uv).rgb), 1.0);
}

// ---------------------------------------------------------------------------
// Pass 6: composite. Implementation bloom recombination, one shared blending
// pass, the shared depth gate (through its pre-sampled-depth form: the chain
// gather and the gate share one depth fetch) and the shared Debanding &
// Dithering stage. The wide diffusion glow and film halation live in the
// dedicated EchelonFX_Diffusion.fx effect (order it after this effect).
// ---------------------------------------------------------------------------
// Normalized Gaussian curve weights over the three pooled scales (tight,
// medium, wide) for one spread value; the nearest scale carries weight 1 so
// the sum stays finite for narrow spreads. Spectral Spread evaluates this
// once per channel with a red-shifted and a blue-shifted spread.
float3 EFX_Bloom_ScaleWeights(float spread, float mean)
{
    const float spreadSq = 2.0 * max(spread * spread, 1.0e-6);
    const float d0 = mean * mean;
    const float d1 = (1.0 - mean) * (1.0 - mean);
    const float d2 = (2.0 - mean) * (2.0 - mean);
    const float dMin = min(d0, min(d1, d2));
    const float3 weights = float3(exp(-(d0 - dMin) / spreadSq),
                                  exp(-(d1 - dMin) / spreadSq),
                                  exp(-(d2 - dMin) / spreadSq));
    return weights / dot(weights, 1.0.xxx);
}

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
    float4 fw9 = float4(1.0, 0.0, 0.5, 0.0);
    [branch] if (debugMode >= 2 && EFX_FWActive)
    {
        fw9 = EFX_Kernel_Texel(9);
        if (fw9.w > 0.5)
            debugMode = 0;
    }
    // DD texels 4/5 are fetched only when a local override or an on-demand
    // shared diagnostic consumes them. Local grain always uses this effect's
    // own controls when enabled; when disabled, Framework has already applied
    // its full-screen grain pass. No Framework grain texels are consumed here.
    // Framework texel 4 is needed for a local Global sampling tier or a
    // global diagnostic preview. Texel 5 contains only global dither controls,
    // so fetch it exclusively for the override-off preview path.
    const bool ddFrameworkPreview = !EFX_Bloom_OverrideDD
                                 && debugMode >= 9 && debugMode <= 11;
    const bool ddLocalGlobalSampling = EFX_Bloom_OverrideDD
                                    && EFX_Bloom_MasterActive()
                                    && clamp(EFX_Bloom_DebandSampling, 0, EFX_QUALITY_GLOBAL) == EFX_QUALITY_GLOBAL;
    float4 EFX_FW4 = (ddFrameworkPreview || ddLocalGlobalSampling)
        ? EFX_Kernel_Texel(4) : float4(0.0, 0.0, 0.0, 0.0);
    float4 EFX_FW5 = ddFrameworkPreview
        ? EFX_Kernel_Texel(5) : float4(0.0, 0.0, 0.0, 0.0);
    const EFX_GrainState grainState = EFX_Kernel_GrainState(EFX_Bloom_OverrideGrain, EFX_Bloom_Grain, EFX_Bloom_GrainAmount, EFX_Bloom_GrainSize,
                                                            EFX_Bloom_GrainAnchor, EFX_Bloom_GrainShadowReach, EFX_Bloom_GrainHighlightReach,
                                                            EFX_Bloom_GrainDecorrelation, EFX_Bloom_GrainAnimationSpeed, EFX_FWActive, float4(0.0, 0.0, 0.0, 0.0), float4(0.0, 0.0, 0.0, 0.0));
    const EFX_DebandDitherState ddState = EFX_Kernel_DebandDitherState(EFX_Bloom_OverrideDD, EFX_Bloom_DebandMode, EFX_Bloom_DebandStrength, EFX_Bloom_DebandThreshold, EFX_Bloom_DebandSampling, EFX_Bloom_DitherMode, EFX_Bloom_DitherStrength, EFX_Bloom_OutputBitDepth, EFX_FWActive, EFX_FW4, EFX_FW5, (int)EFX_FW2.z);

    // Pass-through fast path (single-exit form): with the master Strength or
    // Intensity at zero the composite output is exactly the untouched source,
    // so the kernel body below is skipped (bit-identical fast path to the
    // source: the layer starts out as the source and the bloom presence as
    // zero). The buffer diagnostics 6-8 keep their full computation; the
    // shared debug views and the Debanding and Dithering diagnostics stay
    // available through the one shared stage and debug compositor below: the
    // local DD scope is zero on normal output, and only the explicit
    // Framework diagnostic preview (override off, views 9-11) processes the
    // untouched source.
    const bool bypass = !EFX_Bloom_MasterActive() && !(debugMode >= 6 && debugMode <= 8);
    float4 raw = src;
    float4 finalColor = src;
    float region = 0.0;
    float bloomPresence = 0.0;
    // The buffer diagnostics 7-8 (never bypassed) read these after the stage.
    float3 bloomB = 0.0.xxx;
    float3 bloom = 0.0.xxx;

    [branch] if (!bypass)
    {
        // Sample depth only when the resolved composite gate needs it. Bloom
        // gathers are depth-independent; the shared depth mask is applied once
        // during composition rather than rejecting individual blur taps.
        // Full Screen mode also needs the sample when the Framework publishes a
        // positive depth baseline, because the gate applies that baseline to the
        // near boundary.
        const bool gateNeedsDepth = depthState.usable && (depthState.layer > 0 || depthState.baseline > 0.0);
        const float chainDepth = gateNeedsDepth ? EFX_SampleDepth(uv) : 0.0;

        // BlurTex (bloomA) feeds the Multi-Scale/Orton/HDR recombination only:
        // Dual-Filter (the only recombination that never consumes bloomA) skips
        // the fetch. The master-off fast path above returns before this point.
        // Both recombination paths consume the same BlurTex texel at the same
        // coordinates: Multi-Scale/Orton/HDR use it as bloomA, while Dual-Filter
        // uses it only for the optional tight spectral fringe. The selectors are
        // draw-uniform, so this single guarded fetch preserves the original
        // mutually exclusive sampling behavior without duplicating the expression.
        const bool needsBlurSample = (EFX_Bloom_Implementation != 1)
                                  || (EFX_Bloom_SpectralSpread > 0.0);
        float3 bloomBlur = 0.0.xxx;
        [branch] if (needsBlurSample)
            bloomBlur = tex2Dlod(EFX_Bloom_BlurSampler, float4(EFX_ClampUV(uv), 0.0, 0.0)).rgb;
        float3 bloomA = (EFX_Bloom_Implementation != 1) ? bloomBlur : 0.0.xxx;
        bloomB = tex2Dlod(EFX_Bloom_ExtractSampler, float4(EFX_ClampUV(uv), 0.0, 0.0)).rgb;

        // [branch]: uniform implementation selector - exactly one arm's
        // gathers and response run (a flatten would evaluate every arm's
        // work and keep one result). The selector is draw-uniform, so the
        // branch never diverges.
        [branch] if (EFX_Bloom_Implementation == 1)
        {
            // Dual-Filter Bloom: the up-chain finished in ExtractTex (bloomB).
            // The coarse level in BlurTex is not consumed by this recombination
            // (the bloomA fetch above is skipped). Spectral Spread is the one
            // exception: its red/blue fringe pulls toward the neighboring scales
            // (two extra fetches, only while the control is above zero).
            bloom = bloomB;
            [flatten] if (EFX_Bloom_SpectralSpread > 0.0)
            {
                const float spectralShift = saturate(EFX_Bloom_SpectralSpread) * 0.25;
                const float3 tightLevel = bloomBlur;
                const float3 wideLevel = tex2Dlod(EFX_Bloom_Scale3Sampler, float4(EFX_ClampUV(uv), 0.0, 0.0)).rgb;
                bloom = float3(
                    lerp(bloomB.r, tightLevel.r, spectralShift),
                    bloomB.g,
                    lerp(bloomB.b, wideLevel.b, spectralShift));
            }
        }
        else if (EFX_Bloom_Implementation == 2)
        {
            // Orton Glow is threshold-free. Its screen-style curve is defined
            // over [0,1], so clamp the glow and source operands before applying
            // it. The original source remains untouched by this shaping, while
            // only a nonnegative glow delta is added to the extended-range frame.
            // The wide scale dominates the Orton mix (0.65 at the default Curve
            // Spread) over the tight one; Curve Spread is the scale blend on this
            // implementation too (lower = more wide wash, higher = more structure).
            const float wideMix = saturate(0.65 + (0.45 - EFX_Bloom_CurveSpread) * 0.6);
            // Spectral Spread (opt-in): per-channel wide/tight balance (blue
            // wider, red tighter). Equal weights reproduce the scalar lerp exactly.
            const float spectralShift = saturate(EFX_Bloom_SpectralSpread) * 0.25;
            float3 wide = lerp(bloomA, bloomB,
                float3(saturate(wideMix - spectralShift), wideMix, saturate(wideMix + spectralShift)));
            // Saturating the glow operand prevents the quadratic screen curve
            // from folding extended-range values back toward zero. Keeping the
            // source operand in the same [0,1] algebra and taking a nonnegative
            // delta preserves highlights above white in the original frame.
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
            // Factor the minimum squared distance out of all Gaussian
            // exponents. The nearest scale then has weight 1, keeping the
            // normalized sum finite for narrow spreads without an epsilon floor.
            // Bloom centers the mix at scale B (1.0); HDR Highlight Bloom uses
            // a highlight-biased center at 0.75.
            const float mean = (EFX_Bloom_Implementation == 3) ? 0.75 : 1.0;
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
            // reliably CSE saturate(uniform) calls across a conditional branch
            // (the value is constant per draw).
            const float blurAmount = EFX_Bloom_BlurAmount();
            float3 scale3 = (blurAmount > 0.0)
                ? lerp(bloomA, tex2Dlod(EFX_Bloom_Scale3Sampler, float4(EFX_ClampUV(uv), 0.0, 0.0)).rgb, blurAmount)
                : bloomA;
            bloom = (bloomA * w0 + bloomB * w1 + scale3 * w2) / (w0 + w1 + w2);
            // Spectral Spread (opt-in): red reads a tighter curve and blue a
            // wider one through the same three fetches (per-channel scale
            // weights). Zero spread keeps the shared weights bit-identical.
            [flatten] if (EFX_Bloom_SpectralSpread > 0.0)
            {
                const float spectralShift = saturate(EFX_Bloom_SpectralSpread) * 0.35;
                const float3 scalesR = EFX_Bloom_ScaleWeights(spread * (1.0 - spectralShift), mean);
                const float3 scalesB = EFX_Bloom_ScaleWeights(spread * (1.0 + spectralShift), mean);
                bloom = float3(
                    dot(scalesR, float3(bloomA.r, bloomB.r, scale3.r)),
                    dot(float3(w0, w1, w2) / (w0 + w1 + w2), float3(bloomA.g, bloomB.g, scale3.g)),
                    dot(scalesB, float3(bloomA.b, bloomB.b, scale3.b)));
            }
            if (EFX_Bloom_Implementation == 3)
            {
                // HDR Highlight Bloom: ACES-Fit tonemap on the bloom layer
                // (the reference Narkowicz compact ACES approximation, replacing the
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
                // Apply the compact ACES-fit rational independently to each
                // channel. Channel-wise compression shapes the highlight shoulder
                // while retaining more hue detail than a shared scalar multiplier.
                // The HDR working-domain conversion is reversed below before the
                // result is composited with the source.
                float wp = max(EFX_Bloom_MaxBrightness, 1.0);
                float3 xn = max(bloom, 0.0) / wp;
                // Narkowicz compact ACES fit per channel: x*(2.51x+0.03) / (x*(2.43x+0.59)+0.14).
                // Reaches about 0.80 at x = 1 and 0.92 at x = 2 (soft shoulder
                // above mid-white).
                float3 yn = (xn * (2.51 * xn + 0.03)) / max(xn * (2.43 * xn + 0.59) + 0.14, EFX_EPSILON.xxx);
                bloom = saturate(yn) * wp;
                // Close the HDR working-domain round-trip: the extract stage
                // uses EFX_ToLinearHDR for implementation 3; this converts LDR
                // approximately and preserves all HDR encodings unchanged. The
                // output is returned to the source encoding before compositing.
                bloom = EFX_Bloom_FromLinearHDR(bloom);
            }
        }
        else
        {
            // Out-of-contract stored values (ReShade clamps UI selections, not
            // preset files): the bypass form keeps every path definitely assigned.
            bloom = 0.0.xxx;
        }

        // Scale bloom gain with local source luminance. The 0.25 floor keeps
        // the contribution from disappearing in dark regions; at the default
        // Scene Intensity of 0, sceneScale is exactly 1.
        float sceneLuma = saturate(EFX_Luma(src.rgb));

        // Clamp the interpolated scale to its 0.25 floor so high Scene Intensity
        // values cannot invert the contribution on dark pixels.
        float sceneScale = max(0.25, lerp(1.0, max(0.25, sceneLuma * 2.0), EFX_Bloom_SceneIntensity));
        // Blend bright-scene bloom toward its own luminance. A zero setting
        // bypasses this adjustment; saturation of the blend weight prevents
        // extrapolation beyond the monochrome target.
        if (EFX_Bloom_SceneSaturation > 0.0)
            bloom = lerp(bloom, EFX_Luma(bloom).xxx, saturate(EFX_Bloom_SceneSaturation * sceneLuma));
        float3 contribution = bloom * EFX_Bloom_Intensity * EFX_Bloom_Strength * sceneScale;
        raw = float4(src.rgb + contribution, src.a);

        region = EFX_Kernel_DepthGateD(chainDepth, depthState, 1.0);
        // Bloom-presence scoping (the suite-wide rule, centralized in
        // EFX_CompositeScoping): the presence scopes the composite REGION under
        // the artistic blend modes only - with the bloom content idle (nothing
        // clears the knee, or the master Strength bypassed the chain) the raw
        // layer equals the source, which an artistic mode would otherwise blend
        // with itself (Add doubles the untouched frame, Difference blacks it).
        // The user's opacity applies as-is: the raw layer already carries the
        // bloom contribution. Folding presence into opacity as well would apply
        // the factor twice under Override Blending and dim valid bloom at partial
        // coverage.
        // Scope local post-processing to the contribution that actually
        // survives the master gains and screen composite. The intermediate glow
        // can be nonzero while Strength/Intensity or a near-white source leaves
        // little or no visible change in the frame.
        bloomPresence = saturate(EFX_Luma(abs(raw.rgb - src.rgb)) * 4.0);
        float effectiveOpacity, effectiveRegion, grainPresence;
        EFX_CompositeScoping(blendMode, opacity, region, bloomPresence,
                             effectiveOpacity, effectiveRegion, grainPresence);
        // Grain presence: applied exactly once (the helper keys it on the blend
        // mode - under the artistic modes the composite's region term already
        // carries the presence, so the delta must not pre-scale by it again).
        float3 grainDelta = EFX_Kernel_FilmGrainDelta(EFX_Bloom_OverrideGrain, grainState, pos.xy, raw.rgb, grainPresence, EFX_Bloom_Timer * 0.001, debugMode);
        finalColor = EFX_CompositeMasked(src, raw, blendMode, effectiveOpacity, effectiveRegion, grainDelta);

    }

    // Shared Debanding & Dithering stage: debanding first, dithering last,
    // applied to the composite output exactly once. The buffer diagnostics
    // 6-8 bypass it (their content never reaches the composite).
    if (debugMode < 6 || debugMode > 8)
    {
                // Shared Debanding & Dithering stage, single-site form (the Reconstruction
        // family's contract, now suite-wide): one scoped call covers every override
        // state. Override ON blends the local systems only into this effect's active
        // contribution region (the resolved scope; the scoped kernel returns the
        // composite before any sampler work at scope 0). The shared diagnostic views
        // render their on-demand preview at full scope. Override OFF normal output
        // passes through untouched (scope exactly 0) and inherits the Framework's
        // full-screen DebandDither pass, which has already covered the frame exactly
        // once before any EchelonFX effect runs - the global settings are never
        // applied a second time.
        const bool ddPreview = (debugMode >= 9 && debugMode <= 11);
        const float ddScope = EFX_Bloom_OverrideDD ? saturate(region * bloomPresence) : (ddPreview ? 1.0 : 0.0);
        finalColor = EFX_Kernel_DebandDitherScoped(finalColor, uv, pos.xy, ddState, debugMode, 9, ddScope);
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
    return EFX_DebugOutputCached(src, raw, finalColor, debugMode, diagnostic, uv, EFX_FWActive,
                                 depthState.layer, depthState.nearBound, depthState.farBound,
                                 depthState.cull, depthState.usable, fw9);
}

technique EchelonFX_Bloom <
    enabled = false;
    ui_label = "EchelonFX | Bloom";
    ui_tooltip =
        "****************************************************************\n"
        "*                                                              *\n"
        "*                      EchelonFX | Bloom                       *\n"
        "*                                                              *\n"
        "****************************************************************\n"
        "\n"
        "Description:\n"
        "Extracts or softens scene highlights and blends the resulting\n"
        "glow back over the source image.\n"
        "\n"
        "Implementations:\n"
        "1. Dual-Filter Bloom: Builds the glow with paired downsample\n"
        "   and upsample filters.\n"
        "\n"
        "2. Multi-Scale Bloom: Combines blur responses from several\n"
        "   spatial scales.\n"
        "\n"
        "3. Orton Glow: Blends a softened, threshold-free scene with\n"
        "   the original image.\n"
        "\n"
        "4. HDR Highlight Bloom: Builds a highlight-focused glow with\n"
        "   controlled roll-off.\n"
        "\n"
        "Usage:\n"
        "Strength controls the final mix. Intensity controls\n"
        "bloom-layer gain before that mix.\n"
        "\n"
        "****************************************************************";
    ui_category_order = "Bloom\0Color Management\0Blending\0Film Grain\0Depth Buffer\0Debanding & Dithering\0Debug\0";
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
