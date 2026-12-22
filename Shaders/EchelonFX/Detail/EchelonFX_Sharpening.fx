/*===============================================================================

 _____     _          _             _______  __
| ____|___| |__   ___| | ___  _ __ |  ___\ \/ /
|  _| / __| '_ \ / _ \ |/ _ \ | '_ \| |_   \  /
| |__| (__| | | |  __/ | (_) | | | |  _|  /  \
|_____\___|_| |_\___/|_|\___/|_| |_|_|   /_/\_\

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

EchelonFX | Sharpening

Enhances local detail with spatial sharpening and shared edge protection.

===============================================================================*/

/*
 * EchelonFX Sharpening — pure spatial sharpening in a dedicated single-pass
 * detail effect. Nine implementations:
 *   0. Adaptive Contrast              - gated unsharp mask
 *   1. High-Pass Residual             - plain unsharp amplification
 *   2. Edge-Adaptive Amplification    - contrast-adaptive (CAS-style) filter
 *   3. Weighted Neural-Style Residual - fixed hand-derived 3x3 weight set
 *   4. Directional Edge Sharpening    - orientation-selective 5-tap unsharp
 *                                       with local-contrast-increase gating
 *                                       and luma-scaled strength (the directional
 *                                       edge-sharpening lineage)
 *   5. Multi-Scale Residual           - fine + coarse Gaussian frequency
 *                                       bands with edge response and shadow
 *                                       recovery (residual decomposition
 *                                       methodology)
 *   6. Robust Contrast Adaptive (RCAS) - FSR clip-solved negative-lobe
 *                                       sharpener with a built-in noise
 *                                       gate; cannot ring or overshoot by
 *                                       construction, so the dedicated
 *                                       anti-ringing/anti-haloing limiters
 *                                       are superseded by its own clip solve
 *   7. Variable-Sigma (NVGFE)        - NVIDIA GFE image-sharpening
 *                                       methodology (original implementation):
 *                                       variable-sigma 3x3 convolution with
 *                                       a squared-range denoise gate and
 *                                       highlight/shadow falloff
 *   8. Local-Laplacian Sharpen       - per-tap sin+tanh remap of the detail
 *                                       band against its Gaussian base
 *                                       (bounded detail reshaping; the
 *                                       dedicated Remap Strength slider is
 *                                       its response character)
 * semantics; 4-8 are original EchelonFX implementations following the studied
 * methodologies of the NVIDIA Image Scaling sharpen pass, multi-band
 * residual sharpening, AMD FSR RCAS, NVIDIA GFE image sharpening, and
 * local-Laplacian pyramid reshaping without copying any third-party code.
 * All local-contrast
 * and general-contrast functionality lives in the separate
 * EchelonFX_LocalContrast.fx effect file.
 *
 * The unified contract controls reach each implementation as documented in
 * their tooltips: Strength and Radius reach every implementation through
 * documented compatibility mappings; Edge Protection reaches every
 * implementation except RCAS (the neural-style mode consumes it through its
 * quality-stage artifact-suppression cross, 0.5 the shipped reference
 * coefficient), while Intensity reaches every implementation through the
 * shared response scale and Detail through the per-implementation character
 * mappings each tooltip names - RCAS consumes neither Detail nor Edge
 * Protection, because its clip-solved lobe supersedes both by construction. Dedicated anti-ringing and anti-haloing
 * limiters bound the shared residual, and Strength 0 is exactly neutral
 * for every implementation in every blend mode (the shared Detail
 * exact-identity bypass returns the untouched source before any analysis
 * fetch or response math; the effect diagnostic view 6 alone keeps them
 * alive and evaluates the response at unit strength so the edge / residual
 * mask stays tunable before enabling - view 6 discards the composite, so
 * the rendered output stays exactly neutral).
 * The Quality selector scales the analysis neighborhood (dilation rings and
 * per-implementation refinement stages); Global follows the framework quality
 * level. Original EchelonFX implementation; no copied third-party shader
 * code. Requires ReShade 5.0+. Full-screen single-pass filter, no private
 * texture. No chromatic aberration: a detail/structural effect carries none.
 */

#include "../Core/EchelonFX_Kernel.fxh"
#include "../Core/EchelonFX_QualityScaling.fxh"
#include "../Core/EchelonFX_FilmGrain.fxh"
#include "../Core/EchelonFX_DetailAnalysis.fxh"

/*
 * Sharpening group — Implementation first, Quality second.
 */
uniform int EFX_Sharp_Implementation <
    ui_category = "Sharpening"; ui_label = "Implementation"; ui_type = "combo";
    ui_items = "High-Pass Residual\0Adaptive Contrast\0Edge-Adaptive Amplification\0Weighted Neural-Style Residual\0Directional Edge Sharpening\0Multi-Scale Residual\0Variable-Sigma (NVGFE)\0Robust Contrast Adaptive (RCAS)\0Local-Laplacian Sharpen\0";
    ui_tooltip =
        "********************************************************\n"
        "*                                                      *\n"
        "*                EchelonFX | Sharpening                *\n"
        "*                                                      *\n"
        "********************************************************\n"
        "* Description:                                         *\n"
        "* Enhances visible image detail with spatial           *\n"
        "* sharpening and edge protection.                      *\n"
        "*                                                      *\n"
        "* Implementations:                                     *\n"
        "* 1. High-Pass Residual: Amplifies the high-frequency  *\n"
        "*    image residual.                                   *\n"
        "* 2. Adaptive Contrast: Applies unsharp masking with   *\n"
        "*    contrast-aware gating.                            *\n"
        "* 3. Edge-Adaptive Amplification: Adjusts sharpening   *\n"
        "*    according to local edge contrast.                 *\n"
        "* 4. Weighted Neural-Style Residual: Uses a weighted   *\n"
        "*    asymmetric neighborhood response.                 *\n"
        "* 5. Directional Edge Sharpening: Sharpens detail      *\n"
        "*    along detected edge directions.                   *\n"
        "* 6. Multi-Scale Residual: Combines fine and coarse    *\n"
        "*    detail bands.                                     *\n"
        "* 7. Variable-Sigma (NVGFE): Adapts sharpening across  *\n"
        "*    variable Gaussian support.                        *\n"
        "* 8. Robust Contrast Adaptive (RCAS): Uses a           *\n"
        "*    contrast-adaptive kernel with artifact control.   *\n"
        "* 9. Local-Laplacian Sharpen: Uses nonlinear           *\n"
        "*    local-Laplacian detail remapping.                 *\n"
        "*                                                      *\n"
        "* Usage:                                               *\n"
        "* Sharpens visible detail; it does not reconstruct     *\n"
        "* missing image information.                           *\n"
        "*                                                      *\n"
        "********************************************************";
 ui_category_closed = 1;> = 1;

// Translate the ranked UI selection to the original shader implementation ID.
int EFX_Sharp_Implementation_Stable()
{
    const int selected = EFX_Sharp_Implementation;
    switch (selected)
    {
        case 0: return 1;
        case 1: return 0;
        case 2: return 2;
        case 3: return 3;
        case 4: return 4;
        case 5: return 5;
        case 6: return 7;
        case 7: return 6;
        case 8: return 8;
        default: return selected;
    }
}
#define EFX_Sharp_Implementation EFX_Sharp_Implementation_Stable()


uniform int EFX_Sharp_Quality <
    ui_category = "Sharpening"; ui_label = "Quality"; ui_type = "combo";
    ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0";
    ui_tooltip =
        "Controls sampling quality for this effect. Higher tiers\n"
        "increase sample density or filter detail where supported,\n"
        "at higher GPU cost. Global follows Framework Quality.\n"
        "";
> = 1;

uniform float EFX_Sharp_Strength < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Sharpening"; ui_label = "Strength"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05;
    ui_tooltip =
        "Detail amplification applied to the sharpening residual;\n"
        "each implementation shapes the gain differently. 0 is\n"
        "exactly neutral for every implementation in every blend\n"
        "mode: the composite returns the untouched source before\n"
        "any analysis fetch, response math, limiter chain or\n"
        "composite work runs.\n"
        "";
> = 0.6;

uniform float EFX_Sharp_Intensity < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Sharpening"; ui_label = "Intensity"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05;
    ui_tooltip =
        "Scales the sharpening response on top of Strength. 0.5 is\n"
        "the neutral response; higher values increase the selected\n"
        "kernel's effect.\n"
        "";
> = 0.5;

uniform float EFX_Sharp_Radius < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Sharpening"; ui_label = "Radius (Pixels)"; ui_min = 0.5; ui_max = 4.0; ui_step = 0.5;
    ui_tooltip =
        "Scales the pixel offsets of the analysis neighborhood for\n"
        "every implementation (including the Local-Laplacian base\n"
        "taps, jointly with the shared quality scale). 1.0 is the\n"
        "classic per-texel sharpening footprint; larger values\n"
        "widen the frequency band the sharpening reacts to.\n"
        "";
> = 1.0;

uniform float EFX_Sharp_Detail < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Sharpening"; ui_label = "Detail"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05;
    ui_tooltip =
        "Balances fine texture against broader detail structures.\n"
        "RCAS ignores this control because its sharpening lobe is\n"
        "solved separately.\n"
        "";
> = 0.5;

uniform int EFX_Sharp_TonalTargetingHeader < ui_type = "radio"; ui_category = "Sharpening"; ui_label = " "; ui_text = "\nSharpening : Tonal Targeting"; ui_tooltip =
        "Section label, not a functional control. The settings\n"
        "below restrict sharpening by highlight and shadow\n"
        "luminance.\n"
        ""; > = 0;

uniform float EFX_Sharp_HighlightThreshold < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Sharpening"; ui_label = "Highlight Threshold"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.02;
    ui_tooltip =
        "Luma above which the sharpening residual fades out over a\n"
        "soft knee (up to 0.2 wide, clamped to the remaining bright\n"
        "range), protecting blown highlights from amplified ringing\n"
        "- the same BlendIf-style dark/light keying the Local\n"
        "Contrast effect's threshold pair uses.\n"
        "";
> = 1.0;

uniform float EFX_Sharp_ShadowThreshold < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Sharpening"; ui_label = "Shadow Threshold"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.02;
    ui_tooltip =
        "Luma below which the sharpening residual fades in over a\n"
        "soft knee (up to 0.2 wide, clamped to the remaining dark\n"
        "range), protecting crushed shadows from noise\n"
        "amplification. 0.0 (the default) disables shadow\n"
        "protection entirely; higher values restrict the sharpening\n"
        "away from the dark range.\n"
        "";
> = 0.0;

uniform int EFX_Sharp_EdgeProtectionHeader < ui_type = "radio"; ui_category = "Sharpening"; ui_label = " "; ui_text = "\nSharpening : Edge & Artifact Protection"; ui_tooltip =
        "Section label, not a functional control. The settings\n"
        "below protect edges and suppress ringing, halos and\n"
        "unstable detail.\n"
        ""; > = 0;

uniform float EFX_Sharp_EdgeProtection < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Sharpening"; ui_label = "Edge Protection"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05;
    ui_tooltip =
        "Controls edge gating before the shared limiters. Higher\n"
        "values suppress sharpening near strong edges to reduce\n"
        "halos and ringing.\n"
        "";
> = 0.5;

uniform float EFX_Sharp_AntiRinging < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Sharpening"; ui_label = "Anti-Ringing"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05;
    ui_tooltip =
        "Clamps the sharpening residual to the fetched neighborhood\n"
        "luma envelope (center + axial taps at Performance, where\n"
        "the diagonal ring is skipped; the diagonal taps join the\n"
        "envelope at Balanced and above - the dilated rings never\n"
        "enter it): the residual is limited to a multiple of the\n"
        "local luma range, from 2x at 0 (loose) down to 0.5x at 1\n"
        "(tight).\n"
        "";
> = 0.5;

uniform float EFX_Sharp_AntiHaloing < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Sharpening"; ui_label = "Anti-Haloing"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05;
    ui_tooltip =
        "Soft-knee halo suppression: bounds the residual magnitude\n"
        "against local contrast (limit = lerp(0.25, 0.02, value) x\n"
        "(0.25 + local contrast)) and scales the residual smoothly\n"
        "toward that limit instead of hard-clipping, so sharpened\n"
        "edges never push bright/dark halo bands far beyond their\n"
        "surroundings.\n"
        "";
> = 0.5;
uniform float EFX_Sharp_DepthEdgeMask < __UNIFORM_SLIDER_FLOAT1 ui_category = "Sharpening"; ui_label = "Depth-Edge Mask"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Depth-gradient silhouette mask: suppresses sharpening at\n"
        "depth discontinuities (object silhouette edges) to prevent\n"
        "halos across object boundaries. Unlike the Depth Buffer\n"
        "range gate (which culls by depth VALUE), this mask culls\n"
        "by depth GRADIENT: it detects silhouette edges where the\n"
        "depth changes sharply and attenuates the residual there.\n"
        ""; > = 0.0;
uniform float EFX_Sharp_DepthEdgeSensitivity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Sharpening"; ui_label = "Depth-Edge Sensitivity"; ui_min = 10.0; ui_max = 200.0; ui_step = 5.0; ui_tooltip =
        "Sets how strongly the depth-edge mask responds to depth\n"
        "changes. Higher values suppress sharpening at more gradual\n"
        "depth boundaries.\n"
        ""; > = 50.0;
uniform float EFX_Sharp_FireflySuppression < __UNIFORM_SLIDER_FLOAT1 ui_category = "Sharpening"; ui_label = "Firefly Suppression"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "High axial-contrast suppression: detects neighborhoods\n"
        "with large N-S and E-W luma spans (the already-computed\n"
        "local contrast metric) and suppresses the sharpening\n"
        "residual there, because sharpening across a strong axial\n"
        "edge amplifies haloing.\n"
        ""; > = 0.0;

// misleading control): its pipeline converted the source to linear, added the
// residual "in linear space" as the exact endpoint delta
// ToLinear(c + r) - ToLinear(c) and converted the composite back - which
// algebraically reduces to FromLinear(ToLinear(c + r)) = c + r, the exact
// display-referred composite. The linear add of the same endpoint IS the
// identity by construction, and on the extended-range HDR back buffers the
// conversion pair is the identity as well, so the toggle changed nothing
// anywhere while paying two float3 pow round-trips per pixel when enabled.
// (A genuine linear pipeline would have to move the analysis and limiter
// envelopes into linear light - a different, stronger effect than the toggle
// ever documented.) The depth-edge mask still multiplies the residual before
// the composite exactly as before; the residual diagnostic keeps its plain
// display-referred read.
uniform float EFX_Sharp_LaplacianRemapStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Sharpening"; ui_label = "Local-Laplacian Remap Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Per-tap remap strength for Local-Laplacian Sharpen:\n"
        "controls the sin+tanh bump function applied to the center\n"
        "pixel against its 4-tap Gaussian base (the remapped center\n"
        "minus the base forms the residual). Higher = more\n"
        "aggressive detail reshaping. Only consumed by the\n"
        "Local-Laplacian Sharpen implementation.\n"
        ""; > = 0.5;

// Blending group (Override toggle first; inherits the framework globals while OFF).
uniform bool EFX_Sharp_OverrideBlend < ui_category = "Blending"; ui_category_toggle = 1; ui_label = "Override Blending Mode"; ui_tooltip =
        "When enabled, this effect uses its local Blend Mode and\n"
        "Opacity. Otherwise, it follows the Framework blending\n"
        "settings.\n"
        "";  ui_category_closed = 1;> = false;

uniform int EFX_Sharp_Blend <
    ui_category = "Blending"; ui_label = "Blend Mode"; ui_type = "combo";
    ui_items = "Normal\0Add\0Screen\0Multiply\0Overlay\0Soft Light\0Hard Light\0Difference\0Lighten\0Darken\0Color Dodge\0Color Burn\0Exclusion\0Hue\0Saturation\0Color\0Luminosity\0Linear Burn\0Linear Dodge\0Vivid Light\0Linear Light\0Pin Light\0Hard Mix\0";
    ui_tooltip =
        "Selects how this effect is composited with the source\n"
        "image. Normal uses the standard effect composite; other\n"
        "modes apply the selected blend operation.\n"
        "";
> = 0;

uniform float EFX_Sharp_Opacity < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Blending"; ui_label = "Opacity"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05;
    ui_tooltip =
        "Final mix between the game image and the sharpened result.\n"
        "";
> = 1.0;

uniform bool EFX_Sharp_OverrideGrain <
    ui_category = "Film Grain";
    ui_category_toggle = 1;
    ui_label = "Override Film Grain";
    ui_tooltip =
        "When enabled, this effect uses its local Film Grain\n"
        "settings within its active region. Otherwise, it follows\n"
        "the Framework grain settings.\n"
        "";
 ui_category_closed = 1;> = false;
uniform int EFX_Sharp_Grain <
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
uniform float EFX_Sharp_GrainAmount < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Film Grain"; ui_label = "Film Grain Amount"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_tooltip =
        "LOCAL override of the framework's Film Grain Amount - only\n"
        "active when Override Film Grain is enabled. Strength of\n"
        "the grain (0 bypasses before any noise evaluation).\n"
        "";
> = 0.0;
uniform float EFX_Sharp_GrainSize < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Film Grain"; ui_label = "Film Grain Size"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.05;
    ui_tooltip =
        "LOCAL override of the framework's Film Grain Size - only\n"
        "active when Override Film Grain is enabled. Grain cell\n"
        "size in pixels.\n"
        "";
> = 1.0;
uniform float EFX_Sharp_GrainAnchor < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Film Grain"; ui_label = "Grain Anchor"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_tooltip =
        "LOCAL override of the framework's Grain Anchor - only\n"
        "active when Override Film Grain is enabled. The luminance\n"
        "the grain response is centered on.\n"
        "";
> = 0.18;
uniform float EFX_Sharp_GrainShadowReach < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Film Grain"; ui_label = "Grain Shadow Reach"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_tooltip =
        "LOCAL override of the framework's Grain Shadow Reach -\n"
        "only active when Override Film Grain is enabled. How far\n"
        "below the anchor the grain response fades out.\n"
        "";
> = 0.18;
uniform float EFX_Sharp_GrainHighlightReach < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Film Grain"; ui_label = "Grain Highlight Reach"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_tooltip =
        "LOCAL override of the framework's Grain Highlight Reach -\n"
        "only active when Override Film Grain is enabled. How far\n"
        "above the anchor the grain response fades out.\n"
        "";
> = 0.5;
uniform float EFX_Sharp_GrainDecorrelation < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Film Grain"; ui_label = "Grain Color Decorrelation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05;
    ui_tooltip =
        "LOCAL override of the framework's Grain Color\n"
        "Decorrelation - only active when Override Film Grain is\n"
        "enabled. Mix between monochrome grain and independent\n"
        "per-channel dye-layer grain.\n"
        "";
> = 0.0;

uniform float EFX_Sharp_GrainAnimationSpeed < __UNIFORM_SLIDER_FLOAT1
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
// bufready_depth is silently dropped on ReShade 5.0+, so EFX_Sharp_DepthAvailable is
// only the 4.x framework-off fallback - the live depth-presence verdict comes
// from the framework control texture).
uniform float EFX_Sharp_Timer < source = "timer"; hidden = true; >;
uniform int   EFX_Sharp_FrameCount < source = "framecount"; hidden = true; >;
uniform bool  EFX_Sharp_DepthAvailable < source = "bufready_depth"; hidden = true; >;
uniform bool  EFX_Sharp_OverrideDepth < ui_category = "Depth Buffer"; ui_category_toggle = 1; ui_label = "Override Depth Buffer"; ui_tooltip =
        "When enabled, this effect uses its local Depth Range\n"
        "settings. Otherwise, it follows the Framework depth\n"
        "settings.\n"
        "";  ui_category_closed = 1;> = false;
uniform int   EFX_Sharp_DepthLayer < ui_category = "Depth Buffer"; ui_label = "Depth Range"; ui_type = "combo"; ui_items = "Full Screen\0Foreground\0Midground\0Background\0Midground + Background\0Custom Range\0"; ui_tooltip =
        "Limits where the effect renders, in ReShade normalized\n"
        "linearized depth.\n"
        ""; > = 0;
uniform float EFX_Sharp_DepthNear < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Near Depth Layer"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip =
        "Near culling point for the Custom Range preset.\n"
        ""; > = 0.0;
uniform float EFX_Sharp_DepthFar < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Far Depth Layer"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip =
        "Far culling point for the Custom Range preset.\n"
        ""; > = 1.0;
uniform float EFX_Sharp_DepthCull < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Culling Softness"; ui_min = 0.0; ui_max = 0.25; ui_step = 0.005; ui_tooltip =
        "Width of the smooth transition at both culling points.\n"
        ""; > = 0.02;

// Debanding & Dithering group (Override toggle first; inherits the framework globals while OFF).
uniform bool EFX_Sharp_OverrideDD < ui_category = "Debanding & Dithering"; ui_category_toggle = 1; ui_label = "Override Debanding & Dithering"; ui_tooltip =
        "When enabled, this effect uses its local debanding and\n"
        "dithering settings within its active region. Otherwise, it\n"
        "follows the Framework settings.\n"
        "";  ui_category_closed = 1;> = false;
uniform int EFX_Sharp_DebandMode < ui_category = "Debanding & Dithering"; ui_label = "Debanding System"; ui_type = "combo"; ui_items = "Off\0Standard\0Advanced\0"; ui_tooltip =
        "Per-effect counterpart of the framework's 'Debanding\n"
        "system' selector, applied to this effect's composite\n"
        "output only while 'Override Debanding & Dithering' is\n"
        "enabled. Off costs nothing; Standard runs one neighborhood\n"
        "pass at the resolved sampling quality; Advanced runs two\n"
        "passes, the second at a doubled radius, for wider banding\n"
        "steps.\n"
        ""; > = 0;
uniform float EFX_Sharp_DebandStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Debanding Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Per-effect counterpart of the framework's 'Debanding\n"
        "strength' slider: how far threshold-accepted neighborhood\n"
        "evidence may pull this effect's output toward the local\n"
        "average. Applies only while 'Override Debanding &\n"
        "Dithering' is enabled.\n"
        ""; > = 0.75;
uniform float EFX_Sharp_DebandThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Banding Detection Threshold"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.05; ui_tooltip =
        "Per-effect counterpart of the framework's 'Banding\n"
        "detection threshold' slider, in LSB units of the resolved\n"
        "output bit depth: samples within this distance count as\n"
        "banding evidence, anything beyond is preserved as detail.\n"
        "Applies only while 'Override Debanding & Dithering' is\n"
        "enabled.\n"
        ""; > = 1.0;
uniform int EFX_Sharp_DebandSampling < ui_category = "Debanding & Dithering"; ui_label = "Sampling Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip =
        "Per-effect counterpart of the framework's 'Sampling\n"
        "quality' selector: Performance and Balanced sample 4 taps\n"
        "in one iteration, Quality and Ultra run two iterations (8\n"
        "taps) with Ultra fading acceptance smoothly. Global\n"
        "follows the shared quality level of the 'EchelonFX |\n"
        "Framework' effect. Applies only while 'Override Debanding\n"
        "& Dithering' is enabled.\n"
        ""; > = 4;
uniform int EFX_Sharp_DitherMode < ui_category = "Debanding & Dithering"; ui_label = "Dithering System"; ui_type = "combo"; ui_items = "Off\0Ordered\0Blue Noise\0"; ui_tooltip =
        "Per-effect counterpart of the framework's 'Dithering\n"
        "system' selector, applied to this effect's composite\n"
        "output after debanding: Off, Ordered (deterministic 8x8\n"
        "Bayer) or Blue Noise (the framework-shared original\n"
        "high-pass-ranked dither tile, point-sampled and tiled).\n"
        ""; > = 0;
uniform float EFX_Sharp_DitherStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Dithering Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Per-effect counterpart of the framework's 'Dithering\n"
        "strength' slider: 1.0 is the classic full-scale dither\n"
        "(+/- 0.5 LSB of the resolved output bit depth). Applies\n"
        "only while 'Override Debanding & Dithering' is enabled.\n"
        ""; > = 1.0;
uniform int EFX_Sharp_OutputBitDepth < ui_category = "Debanding & Dithering"; ui_label = "Output Bit Depth"; ui_type = "combo"; ui_items = "Auto\06-bit\08-bit\010-bit\016-bit\0"; ui_tooltip =
        "Per-effect counterpart of the framework's 'Output bit\n"
        "depth' selector: Auto follows ReShade's runtime\n"
        "back-buffer format (reported back-buffer depth, 10 bits on\n"
        "the HDR10 encodings, half an FP16 mantissa step on scRGB);\n"
        "the manual entries override the detection. Applies only\n"
        "while 'Override Debanding & Dithering' is enabled.\n"
        ""; > = 0;

// Debug group (last).
uniform int EFX_Sharp_Debug <
    ui_category = "Debug"; ui_label = "Debug View"; ui_type = "combo";
    ui_items = "Normal\0Split Screen A/B\0Raw Effect\0Absolute Difference\0Signed Contribution\0Depth Buffer\0Edge / Residual Mask\0Banding Detection\0Debanding Contribution\0Dithering Signal\0";
    ui_tooltip =
        "Selects diagnostic views for the edge and residual masks,\n"
        "depth data, and shared debanding/dithering output.\n"
        "";
 ui_category_closed = 1;> = 0;

// Fixed, hand-derived weight set following the neural-sharpening methodology
// (3x3 directional convolution, rectified positive/negative halves, dense
// recombination). These constants are optimized offline for luma residuals;
// this is not a trained network and makes no such claim.
static const float EFX_Sharp_NW[9] = {
    -0.0625, -0.09375, -0.0625,
    -0.09375, 0.625, -0.09375,
    -0.0625, -0.09375, -0.0625 };
// residual = Σ w_i * luma_i (center positive, neighbors negative)
// hidden positive part h+ = max(residual, 0), negative h- = min(residual, 0)
// dense recombination: out = h+ * 1.15 + h- * 0.85  (asymmetric response —
// bright overshoot damped less than dark undershoot, an empirically robust ratio)

// The quality-scaled, Detail-biased analysis neighborhood is the shared
// EFX_RingNeighborhood in Core/EchelonFX_Common.fxh (identical ring structure

// every fetched color so implementations can reuse taps without re-sampling).

// Local-Laplacian per-tap remap (the adaptive-sharpening reference lineage):
// The bump shape is a sin+tanh pair whose input range scales with strength
// (the bsx clamp width). The output magnitude is the 0.7 fixed bump amplitude
// the unnormalized form `strength * 0.7 * (...) / max(strength, 0.01)` cancelled
// the strength factor for every strength > 0.01 (a misleading no-op that hid
// the strength's true role: shaping the bump's input range, not its output
// height). The simplified form is bit-identical for every strength > 0.01 and
// at strength = 0 (bsx = 0 collapses sin + tanh to 0). Numerically stable:
// strength only enters through the bsx clamp, which is bounded to the
// sin+tanh domain; no division remains.
float3 EFX_Sharp_LocalLaplacianRemap(float3 x, float3 gaussian, float strength)
{
    float3 bsx = clamp(0.7 * strength * (x - gaussian), -1.5707963, 1.5707963);
    float3 curve = 0.7 * (sin(bsx * 3.14159) + tanh(bsx * 4.0));
    return x + curve;
}

float4 EFX_Sharp_Pixel(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    float4 src = EFX_SampleColor(uv); // real back-buffer sample; alpha preserved
    // EchelonFX framework control resolution: each per-system Override toggle
    // routes that system to this effect's own uniforms; otherwise the global
    // values published by the "EchelonFX | Framework" effect apply. When the
    // framework is not running, the shipped EchelonFX defaults keep
    // rendering identical.
    float4 EFX_FW0 = EFX_Kernel_Texel(0);
    float4 EFX_FW1 = EFX_Kernel_Texel(1);
    float4 EFX_FW2 = EFX_Kernel_Texel(2);
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_Sharp_FrameCount);
    // Centralized depth-range resolution: the per-effect Override toggle routes
    // to this effect's own uniforms, otherwise the framework globals apply

    // EFX_Kernel_DepthState / EFX_Kernel_DepthGate contract in the kernel header.
    const EFX_DepthState depthState = EFX_Kernel_DepthState(EFX_Sharp_OverrideDepth, EFX_Sharp_DepthLayer, EFX_Sharp_DepthNear, EFX_Sharp_DepthFar, EFX_Sharp_DepthCull, EFX_Sharp_DepthAvailable, EFX_FWActive, EFX_FW0, EFX_FW1);
    const int blendMode = EFX_Kernel_PickI(EFX_Sharp_OverrideBlend, EFX_Sharp_Blend, EFX_FWActive, (int)EFX_FW2.x, EFX_KERNEL_BLEND_MODE);
    const float opacity = EFX_Kernel_PickF(EFX_Sharp_OverrideBlend, EFX_Sharp_Opacity, EFX_FWActive, EFX_FW2.y, EFX_KERNEL_OPACITY);
    const int quality = EFX_Kernel_Quality(EFX_Sharp_Quality, EFX_FWActive, (int)EFX_FW2.z, EFX_KERNEL_QUALITY);
    int debugMode = EFX_Kernel_Debug(EFX_Sharp_Debug, EFX_FWActive, (int)EFX_FW2.a);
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
    // Pooled Debanding & Dithering control-texel fetches: texels 4/5 are
    // consumed only while Override DD is enabled or a shared DD diagnostic
    // view is selected (the strength-0 preview path below renders them
    // on demand), so their fetches fold into that condition - the default
    // configuration skips two control fetches per pixel (bit-identical: the
    // state the skipped fetches would resolve is never consumed, the same
    // pooled-fetch form the Reconstruction family and the Color effects
    // document).
    const bool ddNeeded = EFX_Sharp_OverrideDD || (debugMode >= 7 && debugMode <= 9);
    float4 EFX_FW4 = ddNeeded ? EFX_Kernel_Texel(4) : float4(0.0, 0.0, 0.0, 0.0);
    float4 EFX_FW5 = ddNeeded ? EFX_Kernel_Texel(5) : float4(0.0, 0.0, 0.0, 0.0);
    // Lazy grain texels (the shared resolution shape the AdaptiveLens composite
    // documents): with Override Film Grain off the two grain control texels
    // are never consumed (EFX_Kernel_FilmGrainDelta returns the zero delta
    // before reading the state), so their fetches fold into the override
    // condition - the default configuration skips two control fetches per
    // pixel. Bit-identical whenever the override is on (the identical
    // resolution, one predicate earlier).
    float4 EFX_FW10 = EFX_Sharp_OverrideGrain ? EFX_Kernel_Texel(10) : 0.0.xxxx;
    float4 EFX_FW11 = EFX_Sharp_OverrideGrain ? EFX_Kernel_Texel(11) : 0.0.xxxx;
    const EFX_GrainState grainState = EFX_Kernel_GrainState(EFX_Sharp_OverrideGrain, EFX_Sharp_Grain, EFX_Sharp_GrainAmount, EFX_Sharp_GrainSize,
                                                            EFX_Sharp_GrainAnchor, EFX_Sharp_GrainShadowReach, EFX_Sharp_GrainHighlightReach,
                                                            EFX_Sharp_GrainDecorrelation, EFX_Sharp_GrainAnimationSpeed, EFX_FWActive, EFX_FW10, EFX_FW11);
    const EFX_DebandDitherState ddState = EFX_Kernel_DebandDitherState(EFX_Sharp_OverrideDD, EFX_Sharp_DebandMode, EFX_Sharp_DebandStrength, EFX_Sharp_DebandThreshold, EFX_Sharp_DebandSampling, EFX_Sharp_DitherMode, EFX_Sharp_DitherStrength, EFX_Sharp_OutputBitDepth, EFX_FWActive, EFX_FW4, EFX_FW5, (int)EFX_FW2.z);
    // Strength-0 exact-identity bypass (the shared Detail contract - Clarity's
    // form, now held by every Detail effect): at Strength 0 the response is
    // provably zero (amountEval is 0 outside the own residual view 6), so the
    // analysis fetch, the response math, the limiter chain and the composite
    // are dead work - and an artistic blend mode would
    // have recomposed the untouched source WITH ITSELF (Add doubles it,
    // Multiply squares it), a non-identity output for a neutral setting. The
    // direct source return is exact in every blend mode. The residual view (6)
    // evaluates at unit strength, so it keeps the full path; the shared views
    // 0-5 and the DD previews 7-9 render through EFX_DebugOutput / the DD
    // stage exactly as before. With Override DD on the region-restricted
    // application is inert here (no active region) and is skipped; with it
    // off the framework's full-screen pass covers the frame exactly once.
    if (EFX_Sharp_Strength <= 0.0 && debugMode != 6)
    {
        float4 bypassColor = src;
        if (debugMode >= 7 && debugMode <= 9)
            bypassColor = EFX_Kernel_DebandDither(bypassColor, uv, pos.xy, ddState, debugMode, 7);
        return EFX_DebugOutput(src, src, bypassColor, debugMode, 0.0.xxx, uv, EFX_FWActive,
                               depthState.layer, depthState.nearBound, depthState.farBound,
                               depthState.cull, depthState.usable);
    }
    // Radius scales the analysis offsets; the shared quality scale keeps the
    // Performance footprint tighter (0.75x), Quality broader (1.25x) and
    // Ultra broader still (1.5x).
    float2 px = ReShade::PixelSize * EFX_Sharp_Radius * EFX_QualityScale(quality);
    float3 c = src.rgb;
    float lumaC = EFX_Luma(c);
    float amount = EFX_Sharp_Strength;
    // Evaluation strength: the rendered response uses Strength exactly as
    // before. The effect diagnostic (view 6) alone evaluates the response at
    // unit strength when Strength is 0, so the edge / residual mask shows
    // the shape the effect would apply - the same always-live diagnostic
    // policy the LocalContrast and Relief effects document (their readouts
    // are strength-independent by construction; this one is the response
    // itself, so it is evaluated at unit strength instead). The value is
    // uniform-coherent, and view 6 discards the composite (EFX_DebugOutput
    // renders the diagnostic slot), so no rendered output changes.
    const float amountEval = (amount > 0.0) ? amount : ((debugMode == 6) ? 1.0 : 0.0);
    // Shared Intensity response scale: a direct, always-visible response
    // multiplier on top of Strength (0.25x at 0, exactly 1.0 - the shipped
    // behavior - at the 0.5 reference, 1.75x at 1). Every implementation
    // consumes it; each branch adds its own response character on top.
    float responseGain = lerp(0.25, 1.75, EFX_Sharp_Intensity);
    // Edge Protection edge-gate coefficient: identity at the 0.5 default (0.7);

    // range was too weak - EP 0..1 only attenuated the residual ~14% at typical
    // contrast; this ~doubles the leverage). Clamped >= 0 so EP=0 = no gating.
    float edgeCoeff = max(0.0, 0.7 + (EFX_Sharp_EdgeProtection - 0.5) * 4.0);
    // Center-anchored envelope fallback for the bypass below (the shared
    // fetch overwrites both when it runs; the fallback keeps the envelope at
    // zero width so the anti-ringing clamp stays exactly neutral on the
    // bypassed zero residual).
    float lumaMin = lumaC;
    float lumaMax = lumaC;
    float3 highPass = 0.0.xxx;
    float localContrast = 0.0;
    float3 residual = 0.0;

    // Uniform-coherent response gate: the Strength-0 exact-identity bypass
    // above already returned for the neutral configuration in every blend
    // mode; below it every residual term multiplies the evaluation strength
    // (the shared limiters are neutral on the zero residual), and the
    // analysis fetch (4-24 back-buffer taps) and the response math run only
    // under the effect diagnostic view 6 at unit strength when Strength is 0
    // (see amountEval above). The
    // shared anti-ringing/anti-haloing limiters, the firefly check and the
    // tone gate still execute unconditionally downstream: they are
    // mathematically neutral on the zero residual (~15 ALU, no fetches). The
    // zero-initialized fallbacks are only ever read behind the same predicate
    // that assigns them.
    float3 n3 = 0.0.xxx, s3 = 0.0.xxx, e3 = 0.0.xxx, w3 = 0.0.xxx;
    float3 ne3 = 0.0.xxx, nw3 = 0.0.xxx, se3 = 0.0.xxx, sw3 = 0.0.xxx;
    float3 average = 0.0.xxx;
    float3 axialSum = 0.0.xxx;
    float4 axialLuma = 0.0.xxxx;
    float4 diagLuma = 0.0.xxxx;
    float3 ring1Average = 0.0.xxx;
    float3 dilatedAverage = 0.0.xxx;
    if (amountEval > 0.0)
    {

        // file-local version). The axial color taps feed the CAS per-channel
        // envelope (Ultra), the RCAS min/max solve and the Local-Laplacian
        // Gaussian base; the diagonal taps and the aggregates feed the
        // remaining residuals; the ring luma envelope feeds the limiters.
        // RCAS (implementation 6) consumes only the axial cross and the
        // diagonal ring (its noise gate at quality >= 1): the dilated rings
        // are dead fetches for it (its branches bypass both limiters and the
        // firefly check that read them), so its fetch clamps to the ring-1
        // neighborhood while the pixel radius keeps the full tier ladder
        // (the tier distinction for RCAS stays real through the wider axial
        // reach at higher tiers).
        const int ringQuality = (EFX_Sharp_Implementation == 6) ? min(quality, 1) : quality;
        EFX_RingNeighborhood(uv, px, ringQuality, EFX_Sharp_Detail, average, axialSum, axialLuma, diagLuma,
                             n3, s3, e3, w3, ne3, nw3, se3, sw3, lumaMin, lumaMax, ring1Average, dilatedAverage);
        // Full 3x3 luma envelope (center + ring 1) shared by anti-ringing and the
        // contrast-adaptive mode; at Performance the diagonal taps are skipped, so
        // the envelope falls back to center + axial.
        lumaMin = min(lumaC, lumaMin);
        lumaMax = max(lumaC, lumaMax);
        highPass = c - average;
        localContrast = abs(axialLuma.x - axialLuma.y) + abs(axialLuma.z - axialLuma.w);
    }
    float ring = lumaMax - lumaMin; // local luma envelope shared by anti-ringing and mode 2
    // Ring-mean luma, hoisted once and gated on its only consumers (the
    // Detail<0.5 broad-band blends of the Neural-Style, Directional and

    // product for every implementation while only three of the nine read it
    // (uniform-coherent gate, bit-identical for the consumers).
    float averageLuma = 0.0;
    if (EFX_Sharp_Detail < 0.5 && (EFX_Sharp_Implementation == 3 || EFX_Sharp_Implementation == 4
                                   || EFX_Sharp_Implementation == 8))
        averageLuma = EFX_Luma(average);

    if (EFX_Sharp_Implementation == 0 && amountEval > 0.0)
    {
        // Adaptive Contrast: unsharp residual attenuated where the axial luma
        // contrast is already strong; Edge Protection scales the gate and
        // Intensity scales the response.
        float edgeGate = saturate(1.0 - localContrast * edgeCoeff);
        residual = highPass * amountEval * responseGain * edgeGate;
    }
    else if (EFX_Sharp_Implementation == 1 && amountEval > 0.0)
    {
        // High-Pass Residual: plain unsharp amplification with the shared
        // edge gate as its only edge handling (the plain-reference mode);
        // Intensity scales the response.
        float edgeGate = saturate(1.0 - localContrast * edgeCoeff * 0.5);
        residual = highPass * amountEval * responseGain * edgeGate;
    }
    else if (EFX_Sharp_Implementation == 2 && amountEval > 0.0)
    {
        // Edge-Adaptive Amplification: contrast-adaptive sharpening in the
        // AMD FidelityFX CAS style (original implementation, not copied code).
        // The response uses the CAS normalization with g the signed sharpness
        // product (g = -4 * peak):
        //   residual = g * (c - neighborhoodMean) / (1 - g),
        // which is exactly neutral at Strength 0, linear in Strength, and
        // stable for g < 1. The divisor floor at 0.25 is an intentional
        // high-strength soft cap, not a NaN guard (g <= 0.9 keeps 1 - g >=
        // 0.1, so no 0/0 exists): it engages above Strength ~1.67 at full
        // adaptivity and saturates the raw gain at 4x, so the top of the
        // documented 0..2 slider range compresses smoothly instead of
        // amplifying ninefold. Every Strength <= 1.65 resolves exactly as the
        // raw CAS formula. amplify rises for mid-range detail and
        // collapses toward 0 for near-white/blown-out neighborhoods.
        // Intensity blends the adaptive envelope (0 keeps a constant
        // non-adaptive weight, the full luma-envelope range is engaged at 0.5,
        // the fully-engaged neutral reference) and scales the final response.
        // Edge Protection tightens the amplification envelope so protected
        // settings cut the response in low-adaptivity regions harder.
        // Quality (quality 2+) promotes the envelope to the true per-channel
        // CAS soft min/max form (the AMD FidelityFX CAS methodology): mn/mx resolve per
        // RGB channel from the AXIAL taps of the same neighborhood the luma
        // envelope reads (the four axial colors + center, zero extra samples;
        // the luma envelope reads the full ring including diagonals at
        // Quality+), so saturated-chroma edges (equal luma, wide per-channel
        // span) damp instead of fringing; Performance and Balanced keep the
        // scalar luma envelope (cheaper — the SOTA per-channel form joins at
        // Quality where the diagonal ring already provides the full 8-tap
        // neighborhood). The Ultra tier is preserved bit-identically (it was
        // already per-channel; the Quality promotion makes the SOTA CAS form
        // reachable at the lower tier without altering Ultra's behavior).
        float3 gV;
        if (quality >= 2)
        {
            float3 mn3 = min(c, min(min(n3, s3), min(e3, w3)));
            float3 mx3 = max(c, max(max(n3, s3), max(e3, w3)));
            float3 amp3 = pow(saturate(min(mn3, 1.0.xxx - mx3) * rcp(max(mx3, 1.0e-4.xxx))),
                              (float3)lerp(1.0, 2.0, EFX_Sharp_EdgeProtection));
            gV = 0.45.xxx * max(amountEval, 0.0)
               * lerp(1.0.xxx, amp3, saturate(EFX_Sharp_Intensity * 2.0).xxx);
        }
        else
        {
            float amplify = pow(saturate(min(lumaMin, 1.0 - lumaMax) * rcp(max(lumaMax, 1.0e-4))),
                                lerp(1.0, 2.0, EFX_Sharp_EdgeProtection));
            gV = (0.45 * max(amountEval, 0.0)
                * lerp(1.0, amplify, saturate(EFX_Sharp_Intensity * 2.0))).xxx;
        }
        // 4-tap CAS neighborhood; the diagonal ring refines it to the full
        // 8-tap form at Quality and above (no extra samples: the diagonal
        // colors are shared with the analysis neighborhood).
        float3 casMean = axialSum * 0.25;
        if (quality >= 2)
        {
            casMean = (axialSum + ne3 + nw3 + se3 + sw3) * 0.125;
        }
        // Detail-driven neighborhood band balance: below the neutral point the
        // CAS mean broadens toward the dilated band mean (broader structure),
        // above it tightens toward the axial mean (fine texture); exactly the
        // quality-refined mean at the 0.5 reference. Band means come from the
        // shared fetch (no extra samples).
        if (EFX_Sharp_Detail < 0.5)
        {
            casMean = lerp(dilatedAverage, casMean, EFX_Sharp_Detail * 2.0);
        }
        else if (EFX_Sharp_Detail > 0.5)
        {
            casMean = lerp(casMean, axialSum * 0.25, (EFX_Sharp_Detail - 0.5) * 2.0);
        }
        residual = (gV * (c - casMean)) * rcp(max(1.0.xxx - gV, 0.25.xxx)) * responseGain;
    }
    else if (EFX_Sharp_Implementation == 3 && amountEval > 0.0)
    {
        // Weighted Neural-Style Residual: apply the fixed EFX_Sharp_NW weights
        // to the 3x3 luma neighborhood (row-major NW..SE, center at index 4),
        // then the rectified halves and dense recombination documented above.
        // Intensity spreads the asymmetric recombination around its reference
        // ratio (0.5 -> 1.15/0.85); the quality refinement adds the axial
        // artifact-suppression cross at Balanced and above. Diagonal luma
        // taps come from the shared neighborhood fetch (replaced by the
        // adjacent axial taps at Performance where the diagonal ring is
        // skipped; both southern corners reuse the south axial tap there,
        // which keeps the fallback kernel horizontally symmetric - the
        // diagonal ring restores the true corners at Balanced).
        float lNW3 = (quality != 0) ? diagLuma.y : axialLuma.w;
        float lNE3 = (quality != 0) ? diagLuma.x : axialLuma.z;
        float lSE3 = (quality != 0) ? diagLuma.z : axialLuma.y;
        float lSW3 = (quality != 0) ? diagLuma.w : axialLuma.y;
        float residualNW = EFX_Sharp_NW[0] * lNW3 + EFX_Sharp_NW[1] * axialLuma.x + EFX_Sharp_NW[2] * lNE3
                         + EFX_Sharp_NW[3] * axialLuma.w + EFX_Sharp_NW[4] * lumaC + EFX_Sharp_NW[5] * axialLuma.z
                         + EFX_Sharp_NW[6] * lSW3 + EFX_Sharp_NW[7] * axialLuma.y + EFX_Sharp_NW[8] * lSE3;
        // Detail-driven residual band balance: below the neutral point the
        // fixed-kernel residual broadens toward a ring-mean high-pass (the
        // same luma residual computed against the broad analysis mean);
        // exactly the fixed kernel at the 0.5 reference and above, where the
        // kernel IS the finest available support.
        if (EFX_Sharp_Detail < 0.5)
        {
            float broadResidualNW = lumaC - averageLuma;
            residualNW = lerp(broadResidualNW, residualNW, EFX_Sharp_Detail * 2.0);
        }
        float hPos = max(residualNW, 0.0);
        float hNeg = min(residualNW, 0.0);
        float posGain = lerp(1.0, 1.3, EFX_Sharp_Intensity);
        float negGain = 2.0 - posGain;
        float shaped = (hPos * posGain + hNeg * negGain) * responseGain;
        if (quality >= 1)
        {
            // Artifact suppression: attenuate the residual where the axial
            // contrast spike signals aliasing rather than texture. Edge
            // Protection scales the suppression (0 keeps the fixed kernel
            // unguarded - the shared "0 disables edge gating" contract - the
            // 0.5 reference is the shipped coefficient and 1 doubles it).
            shaped *= saturate(1.0 - localContrast * lerp(0.0, 3.0, EFX_Sharp_EdgeProtection));
        }
        // Apply the luma residual to the color proportionally (chroma
        // preserving) and scale by strength. On the [0,1] SDR contract the
        // color/luma ratio is bounded by the channel-luma relationship, so the
        // form cannot explode on dark pixels; on extended-range back buffers
        // the pixel luma itself can be non-positive while the channels are
        // large, where the epsilon guard would inflate the ratio with an
        // inverted sense - those pixels pass through unmodified instead (the
        // same guard the LocalContrast ratio forms document; bit-identical on
        // every positive-luma pixel). The limiters below provide the final
        // guarantee.
        residual = (lumaC > 0.0) ? c * (shaped * amountEval * rcp(max(lumaC, EFX_EPSILON))) : 0.0.xxx;
    }
    else if (EFX_Sharp_Implementation == 4 && amountEval > 0.0)
    {
        // Directional Edge Sharpening: orientation-selective 5-tap unsharp
        // along the four axis/diagonal directions (the directional
        // edge-sharpening lineage, original implementation). Each direction pair is
        // evaluated as 1.2*center - 0.6*(tap- + tap+), clamped to a
        // local-contrast-scaled ring, and the evaluated orientations are
        // combined and shaped by a genuine local-contrast-increase gate:
        // the near-flat response is attenuated (sharpening there would only
        // magnify noise) while structured detail passes at full strength.
        // Edge Protection scales the gate engagement itself (0 keeps the LTI
        // gate fully open — the documented "0 disables edge gating" — and
        // 0.5 is the shipped full response). Luma-scaled strength
        // sharpens darks more than brights (the luma-scaled strength lineage). The
        // horizontal/vertical pairs reuse the shared neighborhood's axial
        // taps; the diagonal pairs join at Balanced on the shared
        // neighborhood's diagonal luma taps (same offsets, no extra fetches -
        // the quality >= 1 branch below documents the reuse).
        float ringLimit = lerp(0.05, 0.35, EFX_Sharp_Intensity) * (0.3 + localContrast);
        float usmScale = amountEval * 0.5;
        float fused = 0.0;
        float fusedWeight = 0.0;
        // Hoisted unsharp center term: 1.2 * lumaC is identical in every
        // orientation response, so it is computed once (bit-identical values,
        // three fewer multiplies on the orientation-fused path).
        const float usmCenter = 1.2 * lumaC;
        // Direction 0 (horizontal) and 2 (vertical): their tap pairs sit exactly
        // on the shared neighborhood's axial taps, so the unsharp responses
        // reuse the fetched luma values (no additional samples).
        float usm0 = usmCenter - 0.6 * (axialLuma.w + axialLuma.z);
        float usm2 = usmCenter - 0.6 * (axialLuma.x + axialLuma.y);
        fused += (clamp(usm0, -ringLimit, ringLimit)) * 1.0;
        fusedWeight += 1.0;
        fused += (clamp(usm2, -ringLimit, ringLimit)) * 1.0;
        fusedWeight += 1.0;
        if (quality >= 1)
        {
            // Diagonal directions join at Balanced, reusing the shared
            // neighborhood's diagonal luma taps (NE/SW and NW/SE pairs at the

            // fractional-offset color taps the fetch had already paid for).
            float usm1 = usmCenter - 0.6 * (diagLuma.x + diagLuma.w);
            float usm3 = usmCenter - 0.6 * (diagLuma.y + diagLuma.z);
            fused += (clamp(usm1, -ringLimit, ringLimit)) * 1.0;
            fusedWeight += 1.0;
            fused += (clamp(usm3, -ringLimit, ringLimit)) * 1.0;
            fusedWeight += 1.0;
        }
        float directional = fused / max(fusedWeight, EFX_EPSILON);
        // Detail-driven residual band balance: below the neutral point the
        // orientation-fused residual broadens toward a ring-mean high-pass;
        // exactly the fused residual at the 0.5 reference and above.
        if (EFX_Sharp_Detail < 0.5)
        {
            float broadDirectional = lumaC - averageLuma;
            directional = lerp(broadDirectional, directional, EFX_Sharp_Detail * 2.0);
        }
        // Local-contrast-increase (LTI) gate: attenuates the near-flat
        // response and passes structured detail (the local-contrast-increase gating lineage).

        // this form reaches the full range, and Intensity shapes the gate
        // floor so higher settings keep more of the low-contrast response.
        float ltiGate = saturate((localContrast - 0.004) * 25.0);
        float lti = lerp(lerp(0.1, 0.6, EFX_Sharp_Intensity), 1.0, ltiGate);
        // Edge Protection scales the LTI engagement (unified-contract

        // 1 = deepest near-flat attenuation). Without this term the
        // implementation ignored Edge Protection entirely while the shared
        // contract documented a directional mapping.
        lti = lerp(1.0, lti, saturate(EFX_Sharp_EdgeProtection * 2.0));
        if (quality >= 2)
        {
            // Edge-map refinement at Quality: scale the LTI by the envelope
            // position so mid-tones sharpen hardest (the luma-position strength ramp lineage).
            float envelope = saturate((lumaC - 0.45) / 0.45);
            lti *= 1.0 - envelope * 0.5;
        }
        // Luma-scaled strength: darks sharpen more than brights; the shared
        // Intensity response scale rides on the usm scale.
        float scaleY = 1.0 - saturate((lumaC - 0.45) * 1.2) * 0.5;
        residual = (lumaC > 0.0) ? c * (directional * usmScale * responseGain * lti * scaleY * rcp(max(lumaC, EFX_EPSILON))) : 0.0.xxx;
    }
    else if (EFX_Sharp_Implementation == 5 && amountEval > 0.0)
    {
        // Multi-Scale Residual: fine and coarse luma frequency bands with
        // per-band gains, a residual clamp, an edge-response mask and shadow
        // recovery (residual decomposition methodology, original
        // implementation). The band ladder is quality-scaled and every level

        // average into the coarse source, which made the coarse band and its
        // Balanced stage dead at every quality level):
        //   Performance     - single fine band from the axial mean
        //   Balanced        - the diagonal ring joins as the coarse band
        //   Quality / Ultra - fine widens to the full ring-1 mean and the
        //                     coarse band moves to the dilated ring-2/3 mean
        float3 fineMean = axialSum * 0.25;
        float3 coarseMean = fineMean; // Performance: no coarse band
        if (quality >= 1)
        {
            coarseMean = ring1Average; // Balanced: coarse band = diagonal ring
            if (quality >= 2)
            {
                // Quality/Ultra fine band: the 1-2-1 binomial (B-spline
                // order-2) weights on the same ring-1 taps - a properly

                // ring mean's box response has sinc side lobes that aliased
                // periodic detail (fences, fabric) into moire.
                fineMean = (axialSum * 2.0 + ne3 + nw3 + se3 + sw3) * (1.0 / 12.0);
                coarseMean = dilatedAverage;  // Quality: coarse = dilated rings
            }
        }
        float fineResidual = lumaC - EFX_Luma(fineMean);
        float coarseResidual = (quality >= 1) ? (lumaC - EFX_Luma(coarseMean)) - fineResidual : 0.0;
        float fineGain = lerp(0.35, 1.65, EFX_Sharp_Detail);
        float coarseGain = 2.0 - fineGain;
        float bandResidual = fineResidual * fineGain + coarseResidual * coarseGain;
        bandResidual = clamp(bandResidual, -0.5, 0.5);
        float edgeMask = 1.0;
        if (quality >= 2)
        {
            // Edge-response mask at Quality: normalized residual magnitude
            // drives a soft mask so only structured detail is amplified.
            edgeMask = pow(saturate(abs(fineResidual) * 2.5), lerp(1.3, 0.7, EFX_Sharp_Intensity));
            edgeMask = lerp(1.0, edgeMask, EFX_Sharp_EdgeProtection);
        }
        float shadowGain = 1.0;
        if (quality >= 3)
        {
            // Shadow recovery at Ultra: lift amplification in dark regions.
            shadowGain = 1.0 + saturate((0.35 - lumaC) * 2.0) * lerp(0.0, 1.75, EFX_Sharp_Intensity);
        }
        residual = (lumaC > 0.0) ? c * (bandResidual * amountEval * responseGain * edgeMask * shadowGain * rcp(max(lumaC, EFX_EPSILON))) : 0.0.xxx;
    }

    else if (EFX_Sharp_Implementation == 6 && amountEval > 0.0)
    {
        // Robust Contrast Adaptive (RCAS): the FSR negative-lobe solver

        // RCAS solves - per channel, from the 5-tap axial cross
        // the shared fetch already returned - the maximum negative lobe weight
        // w for which (w*(n+e+w+s)+m)/(4*w+1) cannot clip out of [0,1]
        // (substituting 4x the ring min/max into the clip equations per the
        // FSR stabilization note), clamps the solved lobe to the documented
        // +/-0.1875 ceiling, then applies it. Overshoot is impossible by
        // construction, so the generic anti-ringing/anti-haloing limiters
        // below are intentionally bypassed for this mode. Strength and
        // Intensity drive the lobe multiplicatively exactly like FSR's
        // sharpness constant, saturating at 1: pushing the solved lobe beyond
        // its ceiling would reintroduce the clipping RCAS exists to prevent.

        // sharpness is a stops dial - the internal constant resolves as
        // exp2(-stops), 0 stops = maximum sharpness, each stop halves the
        // lobe - and the solved lobe is hard-clamped to the documented
        // FSR_RCAS_LIMIT of 0.25 - 1/16 = 0.1875. This contract drives the
        // solved lobe directly through Strength x responseGain instead of
        // exposing a stops dial.)
        float3 mn4 = min(min(n3, s3), min(e3, w3));
        float3 mx4 = max(max(n3, s3), max(e3, w3));
        // The reference's measured 0.99 ring ceiling keeps the solve's no-clip
        // guarantee with margin below the display ceiling on near-white rings.
        float3 mx4l = min(mx4, 0.99);
        // Degenerate-corner guards (eps floors on both rcp denominators):
        // bit-identical to the reference for every non-degenerate ring, and
        // exact no-sharpening in the two corners the reference resolves only
        // through inf/NaN in the clamp chain (all-black cross / uniform-white
        // cross with a bright center).
        float3 hitMin = mn4 * rcp(max(4.0 * mx4l, EFX_EPSILON));
        float3 hitMax = (1.0 - mx4l) * rcp(min(4.0 * mn4 - 4.0, -EFX_EPSILON));
        float3 lobe3 = max(-hitMin, hitMax);
        float lobe = max(-0.1875, min(max(lobe3.r, max(lobe3.g, lobe3.b)), 0.0))
                   * saturate(amountEval * responseGain);
        // Built-in noise gate (FSR_RCAS_DENOISE): a normalized 0.25-cross
        // high-pass on 2x lumas; strong normalized disagreement means grain
        // rather than structure and scales the lobe toward zero. Performance
        // evaluates the reference 5-tap form; Balanced and above widen the
        // gate's normalization envelope with the diagonal lumas the shared
        // fetch already returned (a more stable noise estimate, at zero
        // additional samples). All quantities stay in the reference's 2x-luma
        // units (b2 = 2*luma(tap), e2 = 2*lumaC).
        float l2c = lumaC * 2.0;
        float nz = 0.5 * (axialLuma.x + axialLuma.y + axialLuma.z + axialLuma.w) - l2c;
        float nzMax = max(max(axialLuma.x, axialLuma.y), max(axialLuma.z, axialLuma.w)) * 2.0;
        float nzMin = min(min(axialLuma.x, axialLuma.y), min(axialLuma.z, axialLuma.w)) * 2.0;
        if (quality >= 1)
        {
            float diagMax = max(max(diagLuma.x, diagLuma.y), max(diagLuma.z, diagLuma.w)) * 2.0;
            float diagMin = min(min(diagLuma.x, diagLuma.y), min(diagLuma.z, diagLuma.w)) * 2.0;
            nzMax = max(nzMax, diagMax);
            nzMin = min(nzMin, diagMin);
        }
        nzMax = max(nzMax, l2c);
        nzMin = min(nzMin, l2c);
        nz = saturate(abs(nz) * rcp(max(nzMax - nzMin, EFX_EPSILON)));
        lobe *= 1.0 - 0.5 * nz;
        // Resolve (the FSR form needs the medium-precision rcp to avoid
        // visible tonality changes on the 4*lobe+1 denominator).
        float3 pix = max(((n3 + s3 + e3 + w3) * lobe + c) * rcp(4.0 * lobe + 1.0), 0.0);
        residual = pix - c;
    }
    else if (EFX_Sharp_Implementation == 7 && amountEval > 0.0)
    {
        // Variable-Sigma (NVGFE): NVIDIA GFE image-sharpening methodology
        // (original EchelonFX implementation, not copied code). A variable-sigma
        // 3x3 convolution: the sharpening sigma scales with the local dynamic
        // range (broad contrast gets a stronger response), a squared-range
        // denoise gate suppresses the response where the range is noise-level,
        // and a highlight/shadow falloff eases the response near clipped
        // neighborhoods. The 4-tap axial mean is the analysis neighborhood at
        // every quality; the diagonal ring refines it to the full 8-tap form at
        // Quality and above (shared samples, no extra fetches). Detail balances
        // the neighborhood band the same way the CAS mode does. Edge Protection
        // tightens the sigma ceiling so protected settings cut the response in
        // low-range regions harder. Strength 0 is exactly neutral (the residual
        // is multiplied by amountEval); the shared anti-ringing/anti-haloing
        // limiters bound the response like every non-RCAS mode.
        float3 neighborMean = axialSum * 0.25;
        if (quality >= 2)
            neighborMean = (axialSum + ne3 + nw3 + se3 + sw3) * 0.125;
        if (EFX_Sharp_Detail < 0.5)
            neighborMean = lerp(dilatedAverage, neighborMean, EFX_Sharp_Detail * 2.0);
        else if (EFX_Sharp_Detail > 0.5)
            neighborMean = lerp(neighborMean, axialSum * 0.25, (EFX_Sharp_Detail - 0.5) * 2.0);
        // Variable sigma: scales with the local dynamic range (ring), clamped
        // to a stable operating ceiling that Edge Protection tightens.
        // Variable sigma ceiling: identity at the 0.5 default (0.325); widened

        // lerp(0.5, 0.15) range was too weak). Clamped >= 0.05 for stability.
        float sigmaCeil = max(0.05, 0.325 + (0.5 - EFX_Sharp_EdgeProtection) * 0.55);
        float sigma = saturate(ring * 2.0) * sigmaCeil + 0.05;
        // Squared-range denoise gate: smooth onset so flat/noise areas stay flat.
        float denoiseGate = saturate(ring * ring * 64.0);
        // Highlight/shadow falloff: ease the response near clipped neighborhoods.
        float toneFalloff = saturate(min(lumaMin, 1.0 - lumaMax) * 4.0);
        float3 hp = c - neighborMean;
        residual = hp * sigma * denoiseGate * toneFalloff * amountEval * responseGain;
    }
    // Local-Laplacian Sharpen (implementation 8, the adaptive-sharpening reference lineage):
    // per-tap remap via the sin+tanh bump, producing halo-free detail.
    // Consumes the shared analysis fetch's own axial ring (w3/e3/n3/s3 -

    // explicit re-fetch was the same four taps a second time) and applies
    // the EFX_Sharp_LocalLaplacianRemap function.
    else if (EFX_Sharp_Implementation == 8 && amountEval > 0.0)
    {
        // Radius and the shared quality scale set the base-tap offsets exactly

        // fixed ReShade::PixelSize bypassed both). The four taps come from the
        // shared neighborhood fetch above (same gate, same offsets - no
        // duplicate fetches).
        float3 gaussian8 = (w3 + e3 + n3 + s3) * 0.25;
        float3 remappedC = EFX_Sharp_LocalLaplacianRemap(c, gaussian8, EFX_Sharp_LaplacianRemapStrength);
        // Remapping the base against itself is the identity (the bump is zero
        // at zero deviation), so the reference term is the base itself.
        residual = (remappedC - gaussian8) * amountEval * responseGain;
        // Detail below the neutral point blends the residual toward the broad
        // ring-mean high-pass - the same fine-to-broad convention the
        // neural-style and directional modes follow (quality-safe: the broad
        // analysis mean exists at every tier).
        if (EFX_Sharp_Detail < 0.5)
        {
            float broadResidual8 = lumaC - averageLuma;
            residual = lerp(broadResidual8.xxx, residual, EFX_Sharp_Detail * 2.0);
        }
        // Edge Protection: the same axial-contrast gate Adaptive Contrast
        // applies before the shared limiters (see the Edge Protection tooltip).
        residual *= saturate(1.0 - localContrast * edgeCoeff);
    }

    // Shared anti-ringing: hard-clamp the residual to the local luma
    // envelope scaled by lerp(2.0, 0.5, AntiRinging) (0 = loose, 1 = tight).
    // RCAS (mode 6) bypasses both shared limiters: its clip-solved lobe
    // already bounds the resolved pixel to the display range by construction,
    // and re-limiting an already-solved response would only mute it (its
    // built-in noise gate covers the halo/noise axis natively).
    if (EFX_Sharp_Implementation != 6)
    {
        // Shared anti-ringing: hard-clamp the residual symmetrically to the
        // local luma envelope scaled by lerp(2.0, 0.5, AntiRinging) (0 = loose,

        float ringLimit = ring * lerp(2.0, 0.5, EFX_Sharp_AntiRinging);
        residual = clamp(residual, -ringLimit, ringLimit);

        // Shared anti-haloing: soft-knee limiter. The allowed magnitude grows with
        // local contrast (limit = lerp(0.25, 0.02, AntiHaloing) * (0.25 + LC)) and
        // the residual is scaled smoothly toward it (residual *= limit / (|residual| + eps)):
        // small residuals pass untouched, large ones compress toward the limit with
        // no hard discontinuity, so halos can never exceed a fraction of the
        // surrounding detail energy.
        float haloLimit = lerp(0.25, 0.02, EFX_Sharp_AntiHaloing) * (0.25 + localContrast);
        residual *= saturate(haloLimit / (abs(residual) + 1.0e-4));
    }

    // High axial-contrast suppression (the neural-sharpening reference
    // lineage): detects neighborhoods with large N-S and E-W luma
    // spans via the already-computed localContrast metric (|N-S| + |E-W|)
    // and suppresses the residual there, because sharpening across a
    // strong axial edge amplifies haloing. 0 = bit-identical.
    if (EFX_Sharp_FireflySuppression > 0.0 && EFX_Sharp_Implementation != 6)
        residual *= 1.0 - EFX_Sharp_FireflySuppression * saturate((localContrast - 0.25) * 4.0);

    // Shared highlight/shadow tone gate (the BlendIf dark/light keying model
    // the high-pass residual lineage carries and the one keying mechanism the
    // effect lacked suite-wide): scales the post-limiter residual by the luma
    // key so the sharpening can be restricted away from blown highlights and
    // crushed shadows. Both thresholds ship disabled (1.0/0.0 = the

    // scalar key preserves every implementation's response shape, including
    // RCAS's clip-solved range bound (scaling cannot reintroduce overshoot).
    residual *= EFX_ToneGate(lumaC, EFX_Sharp_HighlightThreshold, EFX_Sharp_ShadowThreshold);

    // its toggle - see the uniform-area note for the identity proof.)

    // Pre-sampled pixel depth shared by the gate and the depth-edge mask (the
    // DepthGateD form consumes it without the duplicate fetch the uv form
    // would take whenever both are active; the fetch predicate is the gate's
    // caller-side obligation plus the mask's own usable-depth term). The
    // gradient runs OUTSIDE the per-pixel region branch: ddx/ddy inside
    // dynamically non-uniform control flow is undefined behavior in HLSL, so
    // it is computed under the uniform mask predicate alone - chainDepth is
    // then assigned for every pixel (where the depth is absent or unusable it
    // reads 0, the gradient collapses, and the mask resolves to its neutral
    // 1.0 factor).
    const bool sharpGateNeedsDepth = depthState.usable && (depthState.layer > 0 || depthState.baseline > 0.0);
    // The mask's fetch term carries the usable verdict too (the same
    // depthState.usable gate every other depth fetch predicate in this file
    // family applies): while the framework's variation scan reports unusable
    // depth (menus, cinematics - exactly the condition that deactivates the
    // group's depth features), the plane is constant or dead, so fetching it
    // while the mask is enabled paid one depth tap per pixel for a provably
    // neutral mask (a constant plane has zero gradients; the resolved mask is
    // bit-identical at 1.0 with or without the fetch). Gating the fetch saves
    // that tap; the mask branch below folds out with it.
    // The mask rides the amount gate: at Strength 0 (outside the diagnostic)
    // the residual it scales is provably zero, so the depth fetch and the
    // gradient pair fold out of the dead path (the gate fetch below keeps
    // the region alive for the blend/grain/DD stages).
    const bool maskNeedsDepth = depthState.usable && EFX_Sharp_DepthEdgeMask > 0.0 && amountEval > 0.0;
    const float chainDepth = (maskNeedsDepth || sharpGateNeedsDepth) ? EFX_SampleDepth(uv) : 0.0;
    float depthEdge = 0.0;
    if (maskNeedsDepth)
        depthEdge = abs(ddx(chainDepth)) + abs(ddy(chainDepth));
    // Full-screen pass: region is the shared depth-range gate (presence 1.0),
    // collapsing to full screen when no usable game depth buffer is available.
    float region = EFX_Kernel_DepthGateD(chainDepth, depthState, 1.0);
    // Depth-edge gradient mask (the sharpening reference lineage): suppresses
    // sharpening at depth discontinuities (silhouette edges) to prevent halos
    // across object boundaries. Gated by maskNeedsDepth (the usable-depth
    // verdict AND the mask dial): the region factor is NOT a depth-availability
    // proxy - the gate returns the full presence factor when depth is
    // unusable - so the mask folds out on the usable verdict itself instead of
    // evaluating gradients on a dead plane; the region > 0 term is retained so

    // produced (the composite is region-0 either way). 0 = bit-identical.
    if (maskNeedsDepth && region > 0.0)
    {
        // Relative driver: the lineage's gradient / chainDepth normalization.
        // Near-field clamp: the relative form diverges as chainDepth -> 0, so
        // sub-LSB depth jitter on CLOSE smooth surfaces saturated the mask to
        // full suppression (the documented over-suppression defect). The
        // driver is capped by an absolute-gradient term: a genuine geometric
        // boundary still produces a large normalized-depth jump at near
        // field, while sensor-style jitter does not, so the mask now requires
        // either relative evidence at mid/far range or genuine absolute
        // evidence up close. min() can only lower the driver, so suppression
        // never increases anywhere - mid/far-range behavior where the
        // relative term binds stays unchanged.
        const float EFX_SHARP_EDGE_ABS_CAP = 400.0;
        float relativeDriver = depthEdge / max(chainDepth, EFX_EPSILON) * EFX_Sharp_DepthEdgeSensitivity;
        float maskDriver = min(relativeDriver, depthEdge * EFX_SHARP_EDGE_ABS_CAP);
        float depthEdgeMask = 1.0 - EFX_Sharp_DepthEdgeMask * saturate(maskDriver);
        residual *= depthEdgeMask;
    }
    // #16 Composite: the residual joins the source in display-referred space

    // to exactly this form - see the uniform-area note). The depth-edge mask
    // above multiplies the residual before the composite.
    c = c + residual;
    float4 raw = float4(c, src.a);
    // Local grain is synthesized only when the depth region and opacity both
    // contribute. Binary presence is an early-out, not a blend weight: the shared
    // compositor applies region and opacity exactly once to the grain delta.
    float3 grainDelta = EFX_Kernel_FilmGrainDelta(EFX_Sharp_OverrideGrain, grainState, pos.xy, raw.rgb,
                                                        (region > 0.0 && opacity > 0.0) ? 1.0 : 0.0,
                                                        EFX_Sharp_Timer * 0.001, debugMode);
    float4 finalColor = EFX_CompositeMasked(src, raw, blendMode, opacity, region, grainDelta);
    // Shared Debanding & Dithering stage: debanding first, dithering last.
    // The effect-specific diagnostic 6 bypasses it (its content never reaches
    // the composite - EFX_DebugOutput renders the diagnostic slot there), the
    // documented exemption policy the depth-of-field and bloom composites use.
    if (debugMode != 6)
        {

            // Strength-0/debug-6 bypass above already returned, and view 6
            // never reaches the DD stage.)
            if (EFX_Sharp_OverrideDD)
            {
                // Override Debanding & Dithering ON: the shared stage is restricted to
                // the areas or regions where this effect is active - outside the region
                // the composite passes through untouched. OFF inherits the framework's
                // global full-screen settings, applied across this effect's output.
                // Scope to the actual composited contribution: depth coverage multiplied by opacity.

                // The shared helper skips zero-contribution pixels and blends partial coverage once.

                finalColor = EFX_Kernel_DebandDitherScoped(finalColor, uv, pos.xy, ddState,

                                                            debugMode, 7,

                                                            saturate(region) * saturate(opacity));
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
    // Edge / residual mask: consumed only by debug view 6 (EFX_DebugOutput
    // discards the diagnostic slot in every other view), so the magnitude
    // runs only while that view is active instead of on every composite
    // pixel. The view is display-referred by contract (the residual already
    // carries the depth-edge mask factor).
    float3 diagnostic = 0.0.xxx;
    if (debugMode == 6)
    {
        diagnostic = saturate(length(residual) * 6.0).xxx;
    }
    return EFX_DebugOutput(src, raw, finalColor, debugMode, diagnostic, uv, EFX_FWActive,
                           depthState.layer, depthState.nearBound, depthState.farBound,
                           depthState.cull, depthState.usable);
}

technique EchelonFX_Sharpening <
    enabled = false;
    ui_label = "EchelonFX | Sharpening";
    ui_tooltip =
        "********************************************************\n"
        "*                                                      *\n"
        "*                EchelonFX | Sharpening                *\n"
        "*                                                      *\n"
        "********************************************************\n"
        "* Description:                                         *\n"
        "* Enhances visible image detail with spatial           *\n"
        "* sharpening and edge protection.                      *\n"
        "*                                                      *\n"
        "* Implementations:                                     *\n"
        "* 1. High-Pass Residual: Amplifies the high-frequency  *\n"
        "*    image residual.                                   *\n"
        "* 2. Adaptive Contrast: Applies unsharp masking with   *\n"
        "*    contrast-aware gating.                            *\n"
        "* 3. Edge-Adaptive Amplification: Adjusts sharpening   *\n"
        "*    according to local edge contrast.                 *\n"
        "* 4. Weighted Neural-Style Residual: Uses a weighted   *\n"
        "*    asymmetric neighborhood response.                 *\n"
        "* 5. Directional Edge Sharpening: Sharpens detail      *\n"
        "*    along detected edge directions.                   *\n"
        "* 6. Multi-Scale Residual: Combines fine and coarse    *\n"
        "*    detail bands.                                     *\n"
        "* 7. Variable-Sigma (NVGFE): Adapts sharpening across  *\n"
        "*    variable Gaussian support.                        *\n"
        "* 8. Robust Contrast Adaptive (RCAS): Uses a           *\n"
        "*    contrast-adaptive kernel with artifact control.   *\n"
        "* 9. Local-Laplacian Sharpen: Uses nonlinear           *\n"
        "*    local-Laplacian detail remapping.                 *\n"
        "*                                                      *\n"
        "* Usage:                                               *\n"
        "* Sharpens visible detail; it does not reconstruct     *\n"
        "* missing image information.                           *\n"
        "*                                                      *\n"
        "********************************************************";
    ui_category_order = "Sharpening\0Blending\0Film Grain\0Depth Buffer\0Debanding & Dithering\0Debug\0";
>
{
    pass Sharpen
    {
        VertexShader = PostProcessVS;
        PixelShader = EFX_Sharp_Pixel;
    }
}
