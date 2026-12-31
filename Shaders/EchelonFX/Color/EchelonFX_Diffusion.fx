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

EchelonFX | Diffusion

Softens bright highlights with selectable film-style diffusion models and
optional halation.

===============================================================================*/

#include "../Core/EchelonFX_Kernel.fxh"
#include "../Core/EchelonFX_Compositing.fxh"
#include "../Core/EchelonFX_QualityScaling.fxh"
#include "../Core/EchelonFX_FilmGrain.fxh"
#include "../Core/EchelonFX_GatherKernels.fxh"

// Dedicated diffusion-source buffer: the stage's own ungated half-resolution
// scene copy (the stage is separated from the Bloom effect and consumes no
// bloom buffer).
texture EFX_Diffusion_SourceTex < pooled = true; > { Width = (BUFFER_WIDTH + 1) / 2; Height = (BUFFER_HEIGHT + 1) / 2; Format = RGBA16F; };
sampler EFX_Diffusion_SourceSampler { Texture = EFX_Diffusion_SourceTex; MinFilter = Linear; MagFilter = Linear; AddressU = Clamp; AddressV = Clamp; };

// Per-effect runtime source uniforms (the suite-wide frame-sources contract:
// each effect declares its own hidden source uniforms - ReShade merges nothing;
// bufready_depth is silently dropped on ReShade 5.0+, so EFX_Diffusion_DepthAvailable is
// only the 4.x framework-off fallback - the live depth-presence verdict comes
// from the framework control texture).
uniform float EFX_Diffusion_Timer < source = "timer"; hidden = true; >;
uniform int   EFX_Diffusion_FrameCount < source = "framecount"; hidden = true; >;
uniform bool  EFX_Diffusion_DepthAvailable < source = "bufready_depth"; hidden = true; >;
// ---------------------------------------------------------------------------
// "Diffusion" group - the effect's primary group. Implementation first,
// Quality second (with the trailing Global entry resolving through the
// shared framework quality level), then the shared diffusion controls.
// The core veil controls shape the selected implementation; the optional
// Halation group configures its separately gated spectral-scatter stage.
// ---------------------------------------------------------------------------
uniform int EFX_Diffusion_Implementation < ui_category = "Diffusion"; ui_label = "Implementation"; ui_type = "combo"; ui_items = "Black Pro-Mist\0Pro-Mist / Soft FX\0Vintage Film Halation\0Optical Printing Glow\0"; ui_tooltip =
        "Selects the diffusion model:\n"
        "Black Pro-Mist adds a contrast veil that lifts the shadows.\n"
        "Pro-Mist / Soft FX creates a highlight-keyed soft veil.\n"
        "Vintage Film Halation adds warm spectral backscatter.\n"
        "Optical Printing Glow combines broad and tight gathers.";  ui_category_closed = 1;> = 1;

// Translate the ranked UI selection to the original shader implementation ID.
int EFX_Diffusion_Implementation_Stable()
{
    const int selected = EFX_Diffusion_Implementation;
    switch (selected)
    {
        case 0: return 1;
        case 1: return 0;
        case 2: return 2;
        case 3: return 3;
        default: return selected;
    }
}
#define EFX_Diffusion_Implementation EFX_Diffusion_Implementation_Stable()

uniform int EFX_Diffusion_Quality < ui_category = "Diffusion"; ui_label = "Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip =
        "Sampling fidelity of the gathers: the diffusion and\n"
        "halation gather rings (4/8/12/16 taps) grow with each\n"
        "tier, and the gather spacing scales 0.75x/1.0x/1.25x/1.5x\n"
        "with the same tiers (the shared radius scale). Global\n"
        "follows the shared quality level of the 'EchelonFX |\n"
        "Framework' effect. Artistic settings are never modified.\n"
        ""; > = 1;
uniform float EFX_Diffusion_Strength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Diffusion"; ui_label = "Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Master mix of the whole effect: 0 leaves the image\n"
        "untouched, 1 applies the full diffusion and halation\n"
        "contribution. The 0..1 range at a 0.05 step gives precise\n"
        "control over the master mix, useful for counteracting\n"
        "Bloom over-brightening when layering with 'EchelonFX |\n"
        "Bloom'.\n"
        ""; > = 1.0;
uniform float EFX_Diffusion_Intensity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Diffusion"; ui_label = "Intensity"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Gain of the combined diffusion and halation veil layer\n"
        "before the Strength mix. The 0..1 range matches the\n"
        "bounded screen composite: the veil lifts the scene by at\n"
        "most its own value scaled by (1 - base), so even the full\n"
        "1.0 cannot clip or over-brighten.\n"
        ""; > = 0.3;
uniform float EFX_Diffusion_Amount < __UNIFORM_SLIDER_FLOAT1 ui_category = "Diffusion"; ui_label = "Diffusion Amount"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip =
        "Amount of the wide diffusion glow gathered from the\n"
        "stage's own scene-light source. 0 disables the wide gather\n"
        "entirely; the widened 0..2 range at a fine 0.01 step gives\n"
        "precise control over the wide-layer weight against the\n"
        "decoupled halation sub-stage below (Enable Halation).\n"
        ""; > = 0.25;
uniform float EFX_Diffusion_Scale < __UNIFORM_SLIDER_FLOAT1 ui_category = "Diffusion"; ui_label = "Diffusion Scale"; ui_min = 1.0; ui_max = 8.0; ui_step = 0.25; ui_tooltip =
        "Position of the diffusion in the scale hierarchy, in\n"
        "multiples of the stage's own tight-scale spacing: 1 sits\n"
        "at the tight scale, 8 is an enormous soft wash.\n"
        "Independent of the Bloom Radius. Optical Printing Glow\n"
        "blends two gathers (a half-scale tight wash and a\n"
        "full-scale broad halo) so this dial drives both radii\n"
        "coherently.\n"
        ""; > = 3.0;

uniform float EFX_Diffusion_Radius < __UNIFORM_SLIDER_FLOAT1 ui_category = "Diffusion"; ui_label = "Diffusion Radius"; ui_min = 0.1; ui_max = 4.0; ui_step = 0.01; ui_tooltip =
        "Fine trim on the diffusion gather radius on top of the\n"
        "Diffusion scale. The widened 0.1..4 range at a fine 0.01\n"
        "step gives precise radius control from very tight cores to\n"
        "very wide washes.\n"
        ""; > = 1.0;

uniform int EFX_Diffusion_SourceHeader < ui_type = "radio"; ui_category = "Diffusion"; ui_label = " "; ui_text = "\nDiffusion : Source & Thresholding"; ui_tooltip =
        "Section label, not a functional control. The settings\n"
        "below select source highlights and shadows that contribute\n"
        "to diffusion.\n"
        ""; > = 0;

uniform float EFX_Diffusion_Threshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Diffusion"; ui_label = "Diffusion Threshold"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.005; ui_tooltip =
        "Sets the highlight key used by all four diffusion styles.\n"
        "It also sets veil gamma from 0.6 to 3.0, changing how\n"
        "quickly the gathered glow rises through the tonal range.\n"
        "The separate Halation stage uses its own Knee ramp.\n"
        "PQ/HLG source values remain encoded, not linearized.\n"
        ""; > = 0.30;
uniform float EFX_Diffusion_Knee < __UNIFORM_SLIDER_FLOAT1 ui_category = "Diffusion"; ui_label = "Diffusion Knee"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Controls the width of the core highlight-key transition and\n"
        "the separate Halation bright-mass ramp. Lower values sharpen\n"
        "both transitions; the shader enforces a small minimum width.\n"
        ""; > = 0.5;
uniform float EFX_Diffusion_ShadowVeil < __UNIFORM_SLIDER_FLOAT1 ui_category = "Diffusion"; ui_label = "Shadow Veil"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Controls the residual shadow wash in Pro-Mist / Soft FX,\n"
        "Black Pro-Mist and Vintage Film Halation, and scales the\n"
        "unkeyed tight-wash residual of Optical Printing Glow (its\n"
        "highlight key and broad halo stay fixed). The separate\n"
        "Halation sub-stage is unaffected.\n"
        ""; > = 0.5;

uniform int EFX_Diffusion_SpatialColorHeader < ui_type = "radio"; ui_category = "Diffusion"; ui_label = " "; ui_text = "\nDiffusion : Spatial & Color Refinement"; ui_tooltip =
        "Section label, not a functional control. The settings\n"
        "below shape spatial falloff, color response and edge\n"
        "preservation.\n"
        ""; > = 0;

uniform float EFX_Diffusion_Falloff < __UNIFORM_SLIDER_FLOAT1 ui_category = "Diffusion"; ui_label = "Diffusion Falloff"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.05; ui_tooltip =
        "Shape of the diffusion kernel falloff: values below 1\n"
        "fatten the tails into a long optical scatter (Pro-Mist and\n"
        "Optical Printing Glow lean into this for the creamy\n"
        "long-tail look), values above 1 tighten the glow toward\n"
        "the center (Black Pro-Mist's tighter controlled flare).\n"
        ""; > = 1.0;
uniform float EFX_Diffusion_Desaturation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Diffusion"; ui_label = "Diffusion Desaturation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "How far the wide diffusion layer is pulled toward\n"
        "monochrome - the classic photographic diffusion look keeps\n"
        "the wide glow colorless.\n"
        ""; > = 0.75;
uniform float EFX_Diffusion_EdgeProtection < __UNIFORM_SLIDER_FLOAT1 ui_category = "Diffusion"; ui_label = "Edge Protection"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Edge-aware tap rejection in the diffusion and halation\n"
        "gathers: taps are weighted down when their color differs\n"
        "from the center (the glow stops bleeding across\n"
        "bright/dark edges). Every implementation consumes this\n"
        "dial through the shared EFX_RingGather helper.\n"
        ""; > = 0.3;
uniform int EFX_Diffusion_HalationHeader < ui_type = "radio"; ui_category = "Diffusion"; ui_label = " "; ui_text = "\nDiffusion : Halation"; ui_tooltip =
        "Section label, not a functional control: the settings\n"
        "below control the halation (the warm spectral backscatter\n"
        "of bright light through the film/lens base), decoupled\n"
        "from the Diffusion implementation. Halation runs\n"
        "independently of the wide-glow gather and can be enabled\n"
        "with any implementation. This header is inert and has no\n"
        "effect on the image.\n"
        ""; > = 0;
uniform bool EFX_Diffusion_UseHalation < ui_category = "Diffusion"; ui_label = "Enable Halation"; ui_tooltip =
        "Toggle the halation sub-stage independently of the\n"
        "Diffusion implementation. When enabled, the warm spectral\n"
        "backscatter gather runs alongside the wide diffusion glow\n"
        "(Halation Strength must also be above 0); when disabled,\n"
        "halation is skipped entirely (the Halation Strength, Radius\n"
        "and Spectral settings below have no\n"
        "effect; Halation Tint still colors the Vintage Film\n"
        "Halation implementation).\n"
        ""; > = false;
uniform float EFX_Diffusion_HalationStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Diffusion"; ui_label = "Halation Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Controls the amount of tinted, low-frequency film halation\n"
        "around bright areas. Requires Enable Halation.\n"
        ""; > = 0.0;
uniform float EFX_Diffusion_HalationRadius < __UNIFORM_SLIDER_FLOAT1 ui_category = "Diffusion"; ui_label = "Halation Radius"; ui_min = 0.25; ui_max = 3.0; ui_step = 0.05; ui_tooltip =
        "Radius of the halation gather in multiples of the\n"
        "diffusion stage's own tight-scale spacing (independent of\n"
        "the Bloom Radius). With the Spectral Halation dial above 0\n"
        "this is the red channel's radius - the green and blue\n"
        "channels scatter tighter from there (see that dial).\n"
        ""; > = 1.0;
uniform float EFX_Diffusion_HalationSpectral < __UNIFORM_SLIDER_FLOAT1 ui_category = "Diffusion"; ui_label = "Spectral Halation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Wavelength-scaled scatter width of the halation (the\n"
        "film-stock physics: longer wavelengths penetrate the\n"
        "emulsion base deeper and backscatter wider, so the red\n"
        "halo is the widest and the blue the tightest - the flat\n"
        "single-radius gather is a simplification of that\n"
        "behavior).\n"
        ""; > = 0.0;
uniform float3 EFX_Diffusion_HalationTint < ui_category = "Diffusion"; ui_label = "Halation Tint"; ui_type = "color"; ui_tooltip =
        "Color of the halation scatter. The warm red-orange default\n"
        "reproduces the film-stock red-halation look; cool tints\n"
        "give a sci-fi bloom feel. Also keys the Vintage Film\n"
        "Halation implementation, which keeps at least the default\n"
        "warm magnitude in every channel.\n"
        ""; > = float3(1.0, 0.55, 0.35);

// ---------------------------------------------------------------------------
// Shared framework systems. Order: Blending -> Film Grain -> Depth Buffer ->
// Debanding & Dithering -> Debug. Each group resolves through the
// centralized EchelonFX kernel contract with its own Override toggle
// first; disabling an override inherits the framework globals, enabling it
// uses the local values (stored local values are never destroyed by
// switching). The Framework's full-screen chromatic-aberration pass covers
// the whole back buffer, so no per-effect fringe is composited here.
// ---------------------------------------------------------------------------
uniform bool EFX_Diffusion_OverrideBlend < ui_category = "Blending"; ui_category_toggle = 1; ui_label = "Override Blending Mode"; ui_tooltip =
        "When enabled, this effect uses its local Blend Mode and\n"
        "Opacity. Otherwise, it follows the Framework blending\n"
        "settings.\n"
        "";  ui_category_closed = 1;> = false;
uniform int EFX_Diffusion_Blend < ui_category = "Blending"; ui_label = "Blend Mode"; ui_type = "combo"; ui_items = "Normal\0Add\0Screen\0Multiply\0Overlay\0Soft Light\0Hard Light\0Difference\0Lighten\0Darken\0Color Dodge\0Color Burn\0Exclusion\0Hue\0Saturation\0Color\0Luminosity\0Linear Burn\0Linear Dodge\0Vivid Light\0Linear Light\0Pin Light\0Hard Mix\0"; ui_tooltip =
        "Selects how this effect is composited with the source\n"
        "image. Normal uses the standard effect composite; other\n"
        "modes apply the selected blend operation.\n"
        ""; > = 0;
uniform float EFX_Diffusion_Opacity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Blending"; ui_label = "Opacity"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Final mix between the game image and the composited\n"
        "diffusion result.\n"
        ""; > = 1.0;

uniform bool EFX_Diffusion_OverrideGrain <
    ui_category = "Film Grain";
    ui_category_toggle = 1;
    ui_label = "Override Film Grain";
    ui_tooltip =
        "When enabled, this effect uses its local Film Grain\n"
        "settings within its active region. Otherwise, it follows\n"
        "the Framework grain settings.\n"
        "";
 ui_category_closed = 1;> = false;
uniform int EFX_Diffusion_Grain <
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
uniform float EFX_Diffusion_GrainAmount < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Film Grain Amount"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the framework's Film Grain Amount - only\n"
        "active when Override Film Grain is enabled. Strength of\n"
        "the grain (0 bypasses before any noise evaluation).\n"
        ""; > = 0.0;
uniform float EFX_Diffusion_GrainSize < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Film Grain Size"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.05; ui_tooltip =
        "LOCAL override of the framework's Film Grain Size - only\n"
        "active when Override Film Grain is enabled. Grain cell\n"
        "size in pixels.\n"
        ""; > = 1.0;
uniform float EFX_Diffusion_GrainAnchor < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Anchor"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the framework's Grain Anchor - only\n"
        "active when Override Film Grain is enabled. The luminance\n"
        "the grain response is centered on.\n"
        ""; > = 0.18;
uniform float EFX_Diffusion_GrainShadowReach < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Shadow Reach"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the framework's Grain Shadow Reach -\n"
        "only active when Override Film Grain is enabled. How far\n"
        "below the anchor the grain response fades out.\n"
        ""; > = 0.18;
uniform float EFX_Diffusion_GrainHighlightReach < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Highlight Reach"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the framework's Grain Highlight Reach -\n"
        "only active when Override Film Grain is enabled. How far\n"
        "above the anchor the grain response fades out.\n"
        ""; > = 0.5;
uniform float EFX_Diffusion_GrainDecorrelation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Color Decorrelation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "LOCAL override of the framework's Grain Color\n"
        "Decorrelation - only active when Override Film Grain is\n"
        "enabled. Mix between monochrome grain and independent\n"
        "per-channel dye-layer grain.\n"
        ""; > = 0.0;

uniform float EFX_Diffusion_GrainAnimationSpeed < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Film Grain"; ui_label = "Grain Animation Speed";
    ui_min = 0.0; ui_max = 4.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the Framework Grain Animation Speed.\n"
        "0 freezes the selected pattern; 1 is nominal; higher values\n"
        "accelerate its flicker or shimmer. Used only while Override\n"
        "Film Grain is enabled.";
> = 1.0;

uniform bool  EFX_Diffusion_OverrideDepth < ui_category = "Depth Buffer"; ui_category_toggle = 1; ui_label = "Override Depth Buffer"; ui_tooltip =
        "When enabled, this effect uses its local Depth Range\n"
        "settings. Otherwise, it follows the Framework depth\n"
        "settings.\n"
        "";  ui_category_closed = 1;> = false;
uniform int   EFX_Diffusion_DepthLayer < ui_category = "Depth Buffer"; ui_label = "Depth Range"; ui_type = "combo"; ui_items = "Full Screen\0Foreground\0Midground\0Background\0Midground + Background\0Custom Range\0"; ui_tooltip =
        "Limits where the effect renders, in ReShade normalized\n"
        "linearized depth.\n"
        ""; > = 0;
uniform float EFX_Diffusion_DepthNear < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Near Depth Layer"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip =
        "Near culling point for the Custom Range preset.\n"
        ""; > = 0.0;
uniform float EFX_Diffusion_DepthFar < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Far Depth Layer"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip =
        "Far culling point for the Custom Range preset.\n"
        ""; > = 1.0;
uniform float EFX_Diffusion_DepthCull < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Culling Softness"; ui_min = 0.0; ui_max = 0.25; ui_step = 0.005; ui_tooltip =
        "Width of the smooth transition at both culling points.\n"
        ""; > = 0.02;
// ---------------------------------------------------------------------------
// Debanding & Dithering group - the per-effect counterpart of the
// framework globals, applied to this effect's composite output through the
// shared kernel stage (Override toggle first; inherits the framework globals
// while OFF; stored values survive switching in either direction). When the
// Override is ON, the processed output is blended only within the diffusion
// contribution region (diffusion presence multiplied by the selected depth gate).
// ---------------------------------------------------------------------------
uniform bool EFX_Diffusion_OverrideDD < ui_category = "Debanding & Dithering"; ui_category_toggle = 1; ui_label = "Override Debanding & Dithering"; ui_tooltip =
        "When enabled, this effect uses its local debanding and\n"
        "dithering settings within its active region. Otherwise, it\n"
        "follows the Framework settings.\n"
        "";  ui_category_closed = 1;> = false;
uniform int EFX_Diffusion_DebandMode < ui_category = "Debanding & Dithering"; ui_label = "Debanding System"; ui_type = "combo"; ui_items = "Off\0Standard\0Advanced\0"; ui_tooltip =
        "Per-effect counterpart of the framework's 'Debanding\n"
        "system' selector, applied to this effect's composite\n"
        "output only while 'Override Debanding & Dithering' is\n"
        "enabled. Off costs nothing; Standard runs one neighborhood\n"
        "pass at the resolved sampling quality; Advanced runs two\n"
        "passes, the second at a doubled radius, for wider banding\n"
        "steps.\n"
        ""; > = 0;
uniform float EFX_Diffusion_DebandStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Debanding Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Per-effect counterpart of the framework's 'Debanding\n"
        "strength' slider: how far threshold-accepted neighborhood\n"
        "evidence may pull this effect's output toward the local\n"
        "average. Applies only while 'Override Debanding &\n"
        "Dithering' is enabled.\n"
        ""; > = 0.75;
uniform float EFX_Diffusion_DebandThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Banding Detection Threshold"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.05; ui_tooltip =
        "Per-effect counterpart of the framework's 'Banding\n"
        "detection threshold' slider, in LSB units of the resolved\n"
        "output bit depth: samples within this distance count as\n"
        "banding evidence, anything beyond is preserved as detail.\n"
        "Applies only while 'Override Debanding & Dithering' is\n"
        "enabled.\n"
        ""; > = 1.0;
uniform int EFX_Diffusion_DebandSampling < ui_category = "Debanding & Dithering"; ui_label = "Sampling Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip =
        "Per-effect counterpart of the framework's 'Sampling\n"
        "quality' selector: Performance and Balanced sample 4 taps\n"
        "in one iteration, Quality and Ultra run two iterations (8\n"
        "taps) with Ultra fading acceptance smoothly. Global\n"
        "follows the shared quality level of the 'EchelonFX |\n"
        "Framework' effect. Applies only while 'Override Debanding\n"
        "& Dithering' is enabled.\n"
        ""; > = 4;
uniform int EFX_Diffusion_DitherMode < ui_category = "Debanding & Dithering"; ui_label = "Dithering System"; ui_type = "combo"; ui_items = "Off\0Ordered\0Blue Noise\0"; ui_tooltip =
        "Per-effect counterpart of the framework's 'Dithering\n"
        "system' selector, applied to this effect's composite\n"
        "output after debanding: Off, Ordered (deterministic 8x8\n"
        "Bayer) or Blue Noise (the framework-shared original\n"
        "high-pass-ranked dither tile, point-sampled and tiled).\n"
        ""; > = 0;
uniform float EFX_Diffusion_DitherStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Dithering Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Per-effect counterpart of the framework's 'Dithering\n"
        "strength' slider: 1.0 is the classic full-scale dither\n"
        "(+/- 0.5 LSB of the resolved output bit depth). Applies\n"
        "only while 'Override Debanding & Dithering' is enabled.\n"
        ""; > = 1.0;
uniform int EFX_Diffusion_OutputBitDepth < ui_category = "Debanding & Dithering"; ui_label = "Output Bit Depth"; ui_type = "combo"; ui_items = "Auto\06-bit\08-bit\010-bit\016-bit\0"; ui_tooltip =
        "Per-effect counterpart of the framework's 'Output bit\n"
        "depth' selector: Auto resolves through ReShade's runtime\n"
        "color-space macros (reported back-buffer depth, 10 bits on\n"
        "the HDR10 encodings, half an FP16 mantissa step on scRGB);\n"
        "the manual entries override the detection. Applies only\n"
        "while 'Override Debanding & Dithering' is enabled.\n"
        ""; > = 0;

uniform int EFX_Diffusion_Debug < ui_category = "Debug"; ui_label = "Debug View"; ui_type = "combo"; ui_items = "Normal\0Split Screen A/B\0Raw Effect\0Absolute Difference\0Signed Contribution\0Depth Buffer\0Diffusion Buffer\0Halation Contribution\0Implementation Identifier\0Banding Detection\0Debanding Contribution\0Dithering Signal\0"; ui_tooltip =
        "Diagnostic views; 0-5 are the shared EchelonFX debug views\n"
        "(Normal, Split Screen A/B against the framework-captured\n"
        "pristine frame, Raw Effect, Absolute Difference, Signed\n"
        "Contribution and the Depth Buffer layer view - views 3 and\n"
        "4 fold in the blending and depth-range contributions).\n"
        "";  ui_category_closed = 1;> = 0;

// ---------------------------------------------------------------------------
// Shared helpers. The gathers resolve through the folded Common-core
// tap/ring helpers bound to this effect's Edge Protection so the tiers can
// never drift apart from the Bloom effect's kernels.
// ---------------------------------------------------------------------------
// The stage's own base spacing: one tight-scale unit is the separable
// chain's base spacing at the neutral Radius 1, scaled by the quality ladder
// only - deliberately NOT tied to any Bloom-effect control.
float2 EFX_Diffusion_Spacing(float mul, int quality)
{
    return ReShade::PixelSize * (2.0 * EFX_QualityScale(quality) * mul);
}

// Multi-ring gather wrapper: the folded Common-core ring gather bound to
// this effect's Edge Protection. Falloff reshapes the ring weights
// (pow < 1 fattens the tails, > 1 tightens the core). The gathers never tap
// individually, so the effect routes exclusively through the ring helper
// (no per-tap depth rejection - the shared composite Depth Buffer group
// handles the regional gate).
float3 EFX_Diffusion_RingGather(sampler2D src, float2 uv, float2 stepPx, int quality, float falloff,
                                float3 centerColor)
{
    return EFX_RingGather(src, uv, stepPx, quality, falloff, EFX_Diffusion_EdgeProtection,
                          false, 0.0, centerColor);
}

// One framework depth-state resolution shared by every pass that needs it
// (the composite gate) - the shared resolver is called exactly once
// textually and the result fans out.
EFX_DepthState EFX_Diffusion_EffectDepthState(bool frameworkActive, float4 texel0, float4 texel1)
{
    return EFX_Kernel_DepthState(EFX_Diffusion_OverrideDepth, EFX_Diffusion_DepthLayer, EFX_Diffusion_DepthNear, EFX_Diffusion_DepthFar, EFX_Diffusion_DepthCull, EFX_Diffusion_DepthAvailable, frameworkActive, texel0, texel1);
}

// Master contribution gate shared by every pass. Work is needed only when
// at least one contributing sub-stage is active: the wide Diffusion Amount
// or enabled nonzero-strength Halation. Strength and Intensity remain the
// master gain pair. Diagnostic views keep their own early-out exemptions.
bool EFX_Diffusion_MasterActive()
{
    const bool wideActive = EFX_Diffusion_Amount > 0.0;
    const bool halationActive = EFX_Diffusion_UseHalation && EFX_Diffusion_HalationStrength > 0.0;
    return EFX_Diffusion_Strength > 0.0
        && EFX_Diffusion_Intensity > 0.0
        && (wideActive || halationActive);
}

// ---------------------------------------------------------------------------
// Highlight-keyed shaping window shared by every implementation. Threshold
// selects the luminance center and Knee controls the transition width. A
// threshold of zero includes all nonzero luminance values.
float EFX_Diffusion_HighlightKey(float luma)
{
    const float t = max(EFX_Diffusion_Threshold, 0.0);
    float result = 1.0;
    if (!(t <= 0.0))
    {
        const float knee = max(EFX_Diffusion_Knee, 0.05);
        // The smoothstep window is centered on the threshold and widened by knee.
        const float halfWindow = max(t * knee, 0.05);
        result = smoothstep(t - halfWindow, t + halfWindow, luma);
    }
    return result;
}

// Post-gather gamma shaping shared by every implementation. The Diffusion
// Threshold slider maps to the veil's gamma - low values lift the veil's
// mids (the soft photographic wash), ~0.33 is the neutral point, and higher
// values gate the veil toward the scene's luminance mass.
float3 EFX_Diffusion_VeilGamma(float3 veil)
{
    float veilGamma = lerp(0.6, 3.0, saturate(EFX_Diffusion_Threshold / 2.0));
    return pow(max(saturate(veil), 0.0), veilGamma);
}

// ---------------------------------------------------------------------------
// Gather the unthresholded scene frame. Every source region can contribute
// to the veil; luminance shaping is applied after gathering through the
// per-layer gamma. The final composite is a bounded screen blend.
float3 EFX_Diffusion_SourceTap(float3 c)
{
    return max(c, 0.0);
}

// ---------------------------------------------------------------------------
// Pass 0: diffusion source. Writes the stage's OWN half-resolution
// scene-light buffer - the stage consumes no bloom buffer and no bloom
// highlight control, so it renders identically with every bloom
// implementation, including when Bloom is bypassed via Strength=0. Runs
// only while a consumer exists: the master contribution non-zero (with
// Strength or Intensity at zero the composite short-circuits and nothing
// reads the extracted source), with the buffer diagnostics 6-8 keeping the
// extraction computed so the stage can be tuned before enabling.
// ---------------------------------------------------------------------------
float4 EFX_Diffusion_SourcePS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    // The extraction is ungated by depth; only the framework activity and
    // the debug slot are read here (the depth texel 1 has no consumer).
    float4 EFX_FW0 = EFX_Kernel_Texel(0);
    float4 EFX_FW2 = EFX_Kernel_Texel(2);
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_Diffusion_FrameCount);
    const int debugMode = EFX_Kernel_Debug(EFX_Diffusion_Debug, EFX_FWActive, (int)EFX_FW2.a);
    // Master-contribution gate (the same early-out the bloom kernel stages
    // carry): with the master Strength or Intensity at zero the composite
    // short-circuits to the pass-through state and no consumer exists for the
    // extracted source, so the extraction is skipped unless a buffer
    // diagnostic (6-8) keeps the stage computed for tuning.
    // [branch]: uniform-coherent pass-through; the ring gathers below stay
    // skipped on master-off frames instead of being speculatively evaluated.
    [branch] if (!EFX_Diffusion_MasterActive() && !(debugMode >= 6 && debugMode <= 8))
        return float4(0.0, 0.0, 0.0, 1.0);
    // The plain scene frame is the diffusion source, ungated (the shared
    // composite Depth Buffer group handles the regional gate).
    return float4(EFX_Diffusion_SourceTap(EFX_SampleColor(uv).rgb), 1.0);
}

// ---------------------------------------------------------------------------
// Pass 1: composite. The wide diffusion gather (one of the four researched-style
// implementations below) plus the tinted halation gather (both computed
// inside the composite pass - no extra gather passes, no double
// processing), one shared blending pass, the shared depth gate (through
// its pre-sampled-depth form: the gate fetches depth once), the shared
// Debanding & Dithering stage and the shared debug compositor. No
// diffusion contribution is ever processed twice.
// ---------------------------------------------------------------------------
float4 EFX_Diffusion_CompositePS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    float4 src = EFX_SampleColor(uv);
    float4 EFX_FW0 = EFX_Kernel_Texel(0);
    float4 EFX_FW1 = EFX_Kernel_Texel(1);
    float4 EFX_FW2 = EFX_Kernel_Texel(2);
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_Diffusion_FrameCount);
    const EFX_DepthState depthState = EFX_Diffusion_EffectDepthState(EFX_FWActive, EFX_FW0, EFX_FW1);
    const int blendMode = EFX_Kernel_PickI(EFX_Diffusion_OverrideBlend, EFX_Diffusion_Blend, EFX_FWActive, (int)EFX_FW2.x, EFX_KERNEL_BLEND_MODE);
    const float opacity = EFX_Kernel_PickF(EFX_Diffusion_OverrideBlend, EFX_Diffusion_Opacity, EFX_FWActive, EFX_FW2.y, EFX_KERNEL_OPACITY);
    const int quality = EFX_Kernel_Quality(EFX_Diffusion_Quality, EFX_FWActive, (int)EFX_FW2.z, EFX_KERNEL_QUALITY);
    int debugMode = EFX_Kernel_Debug(EFX_Diffusion_Debug, EFX_FWActive, (int)EFX_FW2.a);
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
    const bool ddFrameworkPreview = !EFX_Diffusion_OverrideDD
                                 && debugMode >= 9 && debugMode <= 11;
    const bool ddLocalGlobalSampling = EFX_Diffusion_OverrideDD
                                    && EFX_Diffusion_MasterActive()
                                    && clamp(EFX_Diffusion_DebandSampling, 0, EFX_QUALITY_GLOBAL) == EFX_QUALITY_GLOBAL;
    float4 EFX_FW4 = (ddFrameworkPreview || ddLocalGlobalSampling)
        ? EFX_Kernel_Texel(4) : float4(0.0, 0.0, 0.0, 0.0);
    float4 EFX_FW5 = ddFrameworkPreview
        ? EFX_Kernel_Texel(5) : float4(0.0, 0.0, 0.0, 0.0);
    const EFX_GrainState grainState = EFX_Kernel_GrainState(EFX_Diffusion_OverrideGrain, EFX_Diffusion_Grain, EFX_Diffusion_GrainAmount, EFX_Diffusion_GrainSize,
                                                            EFX_Diffusion_GrainAnchor, EFX_Diffusion_GrainShadowReach, EFX_Diffusion_GrainHighlightReach,
                                                            EFX_Diffusion_GrainDecorrelation, EFX_Diffusion_GrainAnimationSpeed, EFX_FWActive, float4(0.0, 0.0, 0.0, 0.0), float4(0.0, 0.0, 0.0, 0.0));
    const EFX_DebandDitherState ddState = EFX_Kernel_DebandDitherState(EFX_Diffusion_OverrideDD, EFX_Diffusion_DebandMode, EFX_Diffusion_DebandStrength, EFX_Diffusion_DebandThreshold, EFX_Diffusion_DebandSampling, EFX_Diffusion_DitherMode, EFX_Diffusion_DitherStrength, EFX_Diffusion_OutputBitDepth, EFX_FWActive, EFX_FW4, EFX_FW5, (int)EFX_FW2.z);

    // Pass-through fast path (single-exit form): with the master Strength,
    // Intensity or Amount at zero the composite output is exactly the
    // untouched source, so the kernel body below is skipped (bit-identical
    // fast path to the source: the layer starts out as the source, the
    // diffusion and halation gathers as zero and the presence as zero). The
    // gather diagnostics 6-8 keep their full computation; the shared debug
    // views and the Debanding and Dithering diagnostics stay available
    // through the one shared stage and debug compositor below: the local DD
    // scope is zero on normal output, and only the explicit Framework
    // diagnostic preview (override off, views 9-11) processes the untouched
    // source.
    const bool bypass = !EFX_Diffusion_MasterActive() && !(debugMode >= 6 && debugMode <= 8);
    float4 raw = src;
    float4 finalColor = src;
    float region = 0.0;
    float diffusionPresence = 0.0;
    // The gather diagnostics 6-8 (never bypassed) read these after the stage.
    float3 diffusion = 0.0.xxx;
    float3 halation = 0.0.xxx;

    [branch] if (!bypass)
    {
        // The composite depth gate fetches depth once. No per-tap depth
        // rejection runs in the gathers (the shared composite Depth Buffer group
        // handles the regional gate), so the fetch collapses to the
        // gate-predicate-only form.
        // gateNeedsDepth carries the positive-baseline term: the pre-sampled-
        // depth gate floors its near boundary at the framework baseline, so
        // Full Screen consumes d whenever a baseline is published.
        const bool gateNeedsDepth = depthState.usable && (depthState.layer > 0 || depthState.baseline > 0.0);
        const float chainDepth = gateNeedsDepth ? EFX_SampleDepth(uv) : 0.0;

        float3 diffuseCenter = tex2Dlod(EFX_Diffusion_SourceSampler, float4(EFX_ClampUV(uv), 0.0, 0.0)).rgb;
        // Wide gather: every active implementation gathers through its own
        // shaping below, zero-cost-skipped while the Amount is zero
        // (bit-identically zero contribution) through the plain ring gather
        // (no per-tap depth rejection).
        if (EFX_Diffusion_Amount > 0.0 || debugMode == 6)
        {
            float2 spacing = EFX_Diffusion_Spacing(1.0, quality) * EFX_Diffusion_Scale * EFX_Diffusion_Radius;
            float3 gathered = 0.0.xxx;
            float3 wide = 0.0.xxx;
            float3 tightWash = 0.0.xxx;
            // A shared full-radius gather feeds implementations 0-3. Optical
            // Printing additionally needs a half-radius wash. The rolled loop
            // keeps both radii behind one inline RingGather call site.
            const bool gatherImplementation = EFX_Diffusion_Implementation >= 0
                                           && EFX_Diffusion_Implementation <= 3;
            const int gatherCount = !gatherImplementation ? 0
                                  : (EFX_Diffusion_Implementation == 3 ? 2 : 1);
            const float gatherFalloff = (EFX_Diffusion_Implementation == 1)
                ? max(EFX_Diffusion_Falloff * 1.2, 0.25)
                : EFX_Diffusion_Falloff;
            [loop]
            for (int gatherIndex = 0; gatherIndex < gatherCount; ++gatherIndex)
            {
                const float gatherScale = (gatherIndex == 1) ? 0.5 : 1.0;
                const float3 gatherSample = EFX_Diffusion_RingGather(
                    EFX_Diffusion_SourceSampler, uv, spacing * gatherScale, quality,
                    gatherFalloff, diffuseCenter);
                if (gatherIndex == 0)
                    wide = gatherSample;
                else
                    tightWash = gatherSample;
            }
            // [branch]: uniform implementation selector - exactly one arm's
            // gathers and response run (a flatten would evaluate every arm's
            // work and keep one result). The selector is draw-uniform, so the
            // branch never diverges.
            [branch] if (EFX_Diffusion_Implementation == 0)
            {
                // Pro-Mist / Soft FX (0): a bidirectional gather with a highlight-
                // keyed soft bloom. The wide gather is the bidirectional pass
                // (the Schneider Digicon / Tiffen Soft-FX family's soft halation
                // around highlights while maintaining shadow detail). The
                // highlight-keyed bloom ramp is the Diffusion Threshold/Knee
                // window: the gathered luminance mass is keyed through
                // EFX_Diffusion_HighlightKey, so highlights bloom while the
                // shadow detail the wide gather lifted is preserved by the
                // (1 - key) residual. The desaturation dial pulls the bloom
                // toward monochrome (the classic Soft-FX look). The falloff dial
                // reshapes the ring weights (< 1 fattens the long optical scatter
                // tails, > 1 tightens the core).
                float wideLuma = EFX_Luma(wide);
                float key = EFX_Diffusion_HighlightKey(wideLuma);
                // The bidirectional blend: the keyed bloom lifts the highlights,
                // the (1 - key) residual preserves the shadow detail the wide
                // gather lifted - the Soft-FX contract, balanced by Shadow Veil.
                float3 bloomPart = wide * key;
                float3 shadowPart = wide * (1.0 - key) * EFX_Diffusion_ShadowVeil;
                gathered = bloomPart + shadowPart;
                gathered = lerp(gathered, EFX_Luma(gathered).xxx, saturate(EFX_Diffusion_Desaturation));
                gathered = EFX_Diffusion_VeilGamma(gathered);
            }
            else if (EFX_Diffusion_Implementation == 1)
            {
                // Black Pro-Mist (1): gentle halation with controlled flare around
                // highlights while darker shadows are preserved. The Tiffen Black
                // Pro-Mist reduces contrast and creates a gentle halation with
                // controlled flare - the black dot pattern in the filter absorbs
                // some of the scatter so the shadows stay darker than the
                // standard Pro-Mist. The wide gather is the same bidirectional
                // pass, but the Black Pro-Mist shaping:
                //   - desaturates the veil slightly more aggressively (the
                //     contrast-reduction look is naturally soft and
                //     monochrome-leaning; the desaturation dial is boosted by
                //     1.25x, clamped, so the default 0.75 reads as ~0.94);
                //   - applies a gentle contrast reduction (the shadows are
                //     lifted toward a floor at the threshold/2 mark so the
                //     darkest parts of the veil do not deepen the scene's
                //     shadows);
                //   - uses a tighter falloff bias (> 1 tightens the core - the
                //     controlled flare is more concentrated than the Pro-Mist's
                //     long scatter; the falloff dial is biased by 1.2x).
                float wideLuma = EFX_Luma(wide);
                float key = EFX_Diffusion_HighlightKey(wideLuma);
                // The Black Pro-Mist contract: the bloom lifts the highlights,
                // the shadow detail is preserved AND the darkest parts of the
                // veil are floored at half the threshold (the black-dot
                // absorption) so the scene's shadows are never deepened.
                float shadowFloor = max(EFX_Diffusion_Threshold, 0.05) * 0.5;
                float3 bloomPart = wide * key;
                float3 shadowPart = max(wide, shadowFloor.xxx) * (1.0 - key) * EFX_Diffusion_ShadowVeil;
                gathered = bloomPart + shadowPart;
                float bpmDesat = saturate(EFX_Diffusion_Desaturation * 1.25);
                gathered = lerp(gathered, EFX_Luma(gathered).xxx, bpmDesat);
                gathered = EFX_Diffusion_VeilGamma(gathered);
            }
            else if (EFX_Diffusion_Implementation == 2)
            {
                // Vintage Film Halation (2): the silver-halide emulsion's spectral
                // red-channel backscatter. Bright highlights create a warm red
                // glow that spreads through the film base - the silver-halide
                // emulsion's spectral response: longer wavelengths penetrate the
                // emulsion base deeper and backscatter wider, so the red channel
                // dominates the veil. The wide gather is the bidirectional pass,
                // but the Vintage Film Halation shaping:
                //   - the gather is tinted warm red-orange (the film-stock red-
                //     halation heritage; the same warm tint the decoupled
                //     halation sub-stage uses below);
                //   - the spectral backscatter is keyed through the
                //     Diffusion Threshold/Knee window (the bright-mass ramp is
                //     the post-gather shaping pattern);
                //   - the desaturation dial shapes the un-tinted residual (the
                //     warm backscatter dominates, so the desaturation pulls the
                //     non-tinted part of the veil toward monochrome; the tinted
                //     backscatter keeps its color).
                // The HalationTint (the same dial the decoupled halation sub-
                // stage uses below) supplies the warm red-orange; if Enable
                // Halation is also on, the decoupled sub-stage adds the wider
                // spectral scatter on top. This implementation deliberately
                // floors the tint at the silver-halide warm response (each
                // channel keeps at least the default warm magnitude), so the
                // vintage character always dominates while brighter user tint
                // components still pass through; the decoupled halation
                // sub-stage honors the dial without the floor.
                float wideLuma = EFX_Luma(wide);
                float key = EFX_Diffusion_HighlightKey(wideLuma);
                // The warm red-orange tint: the silver-halide spectral response.
                // Enforce the film-stock's warm red-orange floor, then normalize
                // to a unit maximum so the tint does not change overall gain.
                float3 tint = max(EFX_Diffusion_HalationTint, float3(1.0, 0.55, 0.35));
                tint /= max(max(tint.r, tint.g), tint.b);
                float3 bloomPart = wide * key;
                // The tinted backscatter: the keyed bloom is tinted warm red-
                // orange (the spectral response dominates), the residual is the
                // un-tinted wide gather (the desaturation dial shapes this part).
                float3 tintedBackscatter = EFX_Luma(bloomPart).xxx * tint;
                // The un-tinted residual is the shadow part of the wide gather,
                // shaped by the desaturation dial; the keyed bloom above is the
                // only tinted term (the keyed bloom must not re-enter the shadow
                // residual, which doubled the veil's shadow weight).
                float3 unTintedResidual = wide * (1.0 - key) * EFX_Diffusion_ShadowVeil;
                unTintedResidual = lerp(unTintedResidual, EFX_Luma(unTintedResidual).xxx,
                                        saturate(EFX_Diffusion_Desaturation));
                gathered = tintedBackscatter + unTintedResidual;
                gathered = EFX_Diffusion_VeilGamma(gathered);
            }
            else if (EFX_Diffusion_Implementation == 3)
            {
                // Optical Printing Glow (3): the analog optical printer's lens
                // bloom - a multi-stop soft glow that builds from repeated
                // optical passes, creating a creamy diffusion without the harsh
                // digital look. Two gathers at different radii are blended
                // through the Diffusion Threshold/Knee window: the half-scale
                // gather is the tight wash and the full-scale gather the broad
                // halo; the implementation blends them through the highlight
                // key. The falloff dial reshapes both ring weights; values < 1
                // fatten the long optical scatter tails for the creamy
                // optical-printer look.
                float3 broadHalo = wide;
                float tightLuma = EFX_Luma(tightWash);
                float broadLuma = EFX_Luma(broadHalo);
                // Each optical pass is keyed through the highlight window (the
                // repeated optical passes build the bloom from the highlights
                // outward).
                float tightKey = EFX_Diffusion_HighlightKey(tightLuma);
                float broadKey = EFX_Diffusion_HighlightKey(broadLuma);
                // The multi-stop blend: the tight wash contributes its keyed
                // bloom plus its residual (the creamy optical-printer base), the
                // broad halo contributes its keyed bloom on top (the concentrated
                // highlight). The 0.6 / 0.4 split mirrors the optical-printer's
                // wash-dominated look.
                // Shadow Veil scales the tight wash's residual on this
                // implementation too (1.2 x Shadow Veil: the default 0.5 yields
                // the 0.6 residual gain).
                float3 washPass = tightWash * tightKey + tightWash * (1.0 - tightKey) * (1.2 * saturate(EFX_Diffusion_ShadowVeil));
                float3 haloPass = broadHalo * broadKey * 0.4;
                gathered = washPass + haloPass;
                gathered = lerp(gathered, EFX_Luma(gathered).xxx, saturate(EFX_Diffusion_Desaturation));
                gathered = EFX_Diffusion_VeilGamma(gathered);
            }
            diffusion = gathered;
        }
        // Halation: threshold-independent tinted scatter (fixed falloff 1.0,
        // the default form) - "threshold-independent" means the halation
        // applies no additional threshold of its own beyond the stage's own
        // extracted scene-light source (the Diffusion Knee below still shapes
        // what scatters through the post-gather ramp). The halation sub-stage
        // is gated by the decoupled 'Enable Halation' toggle (it runs alongside
        // any active implementation; Enable Halation off skips the gather
        // entirely). Spectral Halation above 0 runs three channel-separated
        // gathers at wavelength-scaled radii (longer wavelengths backscatter
        // wider in the film base) instead of the single flat-radius gather;
        // the tint still applies on top. The view-7 Halation Contribution
        // diagnostic exempts BOTH the Enable Halation toggle and the Strength
        // dial (the documented buffer-diagnostic policy: the gather stays
        // computed while the diagnostic is active so the stage can be tuned
        // before enabling it).
        if (debugMode == 7 || (EFX_Diffusion_UseHalation && EFX_Diffusion_HalationStrength > 0.0))
        {
            float2 halSpacing = EFX_Diffusion_Spacing(1.0, quality) * EFX_Diffusion_HalationRadius;
            float spectral = saturate(EFX_Diffusion_HalationSpectral);
            // Spectral mode keeps three channel-separated radii. Flat mode
            // executes the same gather call site once and retains its full RGB.
            float3 hal3 = 0.0.xxx;
            const int halationGatherCount = (spectral > 0.0) ? 3 : 1;
            [loop]
            for (int channel = 0; channel < halationGatherCount; ++channel)
            {
                const float radiusScale = (channel == 0) ? 1.0
                    : (channel == 1) ? lerp(1.0, 0.78, spectral)
                                     : lerp(1.0, 0.6, spectral);
                const float3 channelGather = EFX_Diffusion_RingGather(
                    EFX_Diffusion_SourceSampler, uv, halSpacing * radiusScale,
                    quality, 1.0, diffuseCenter);
                if (spectral > 0.0)
                {
                    if (channel == 0) hal3.r = channelGather.r;
                    else if (channel == 1) hal3.g = channelGather.g;
                    else hal3.b = channelGather.b;
                }
                else
                    hal3 = channelGather;
            }
            // Flat and spectral paths share the same post-gather bright-mass ramp.
            hal3 *= smoothstep(0.0, max(EFX_Diffusion_Knee, 0.05), EFX_Luma(hal3));
            halation = hal3 * EFX_Diffusion_HalationTint;
        }
        float3 diffuseLayer = diffusion * EFX_Diffusion_Amount + halation * EFX_Diffusion_HalationStrength;
        float3 contribution = diffuseLayer * EFX_Diffusion_Intensity * EFX_Diffusion_Strength;
        // Screen-style veil: raise the [0,1] portion of the source most strongly
        // in dark regions, while preserving any above-white HDR excess below.
        float3 veil = saturate(contribution);
        // Screen-composite the clamped [0,1] part of the source while preserving
        // any above-white excess unchanged. Applying the screen term to values
        // above 1 would turn a positive veil into a reduction of HDR highlights.
        raw = float4(src.rgb + veil * (1.0 - saturate(src.rgb)), src.a);

        region = EFX_Kernel_DepthGateD(chainDepth, depthState, 1.0);
        // Diffusion-presence scoping: when the per-effect Override toggles are ON,
        // the blending opacity, depth-gated region and deband/dither strengths are
        // scaled by where diffusion is actually contributing to the frame. This
        // keeps the per-effect override from re-blending, re-gating or re-dithering
        // the unblurred parts of the image - matching DoF/AdaptiveLens/Fog/Dust.
        // Use the post-master screen-veil delta, not the pre-gain gather.
        // This keeps local overrides inactive where the veil is suppressed by
        // Strength/Intensity or by a source pixel already at display white.
        diffusionPresence = saturate(EFX_Luma(abs(raw.rgb - src.rgb)) * 4.0);
        // Composite scoping (the shared suite-wide rule): the raw layer already
        // carries the veil fade, so user opacity stays independent of presence;
        // under artistic blend modes presence gates the composite region so an
        // idle veil never blends the source with itself; grain presence follows
        // the same condition so it is applied exactly once.
        float effectiveOpacity, effectiveRegion, grainPresence;
        EFX_CompositeScoping(blendMode, opacity, region, diffusionPresence,
                             effectiveOpacity, effectiveRegion, grainPresence);
        float3 grainDelta = EFX_Kernel_FilmGrainDelta(EFX_Diffusion_OverrideGrain, grainState, pos.xy, raw.rgb, grainPresence, EFX_Diffusion_Timer * 0.001, debugMode);
        finalColor = EFX_CompositeMasked(src, raw, blendMode, effectiveOpacity, effectiveRegion, grainDelta);

        // Shared Debanding & Dithering stage: debanding first, dithering last,
        // applied to the composite output exactly once. The buffer diagnostics
        // 6-8 bypass it (their content never reaches the composite).
    }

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
        const float ddScope = EFX_Diffusion_OverrideDD ? saturate(region * diffusionPresence) : (ddPreview ? 1.0 : 0.0);
        finalColor = EFX_Kernel_DebandDitherScoped(finalColor, uv, pos.xy, ddState, debugMode, 9, ddScope);
        // Override OFF, normal output: inherits the framework's full-screen
        // debanding & dithering application (no per-effect re-application).
    }

    // Buffer diagnostics show the RAW gathered layers (x4, before the
    // Amount/Strength dials) so the gather itself stays tunable at any dial
    // setting - the dials are plain scalars on top of what these views show.
    if (debugMode == 6) return float4(saturate(diffusion * 4.0), 1.0);
    if (debugMode == 7) return float4(saturate(halation * 4.0), 1.0);
    if (debugMode == 8)
    {
        // Implementation identifier: a color bar at the bottom of the screen.
        // Pro-Mist / Soft FX = pure white, Black Pro-Mist = warm amber,
        // Vintage Film Halation = warm red, Optical Printing Glow = cream.
        float3 idColor = (EFX_Diffusion_Implementation == 0) ? float3(1.00, 1.00, 1.00)
                       : (EFX_Diffusion_Implementation == 1) ? float3(1.00, 0.70, 0.30)
                       : (EFX_Diffusion_Implementation == 2) ? float3(1.00, 0.40, 0.30)
                       : (EFX_Diffusion_Implementation == 3) ? float3(1.00, 0.92, 0.70)
                       : float3(0.55, 1.00, 0.75);
        return float4(uv.y > 0.92 ? idColor : saturate(diffusion * 0.4), 1.0);
    }
    return EFX_DebugOutputCached(src, raw, finalColor, debugMode, 0.0.xxx, uv, EFX_FWActive,
                                 depthState.layer, depthState.nearBound, depthState.farBound,
                                 depthState.cull, depthState.usable, fw9);
}

technique EchelonFX_Diffusion <
    enabled = false;
    ui_label = "EchelonFX | Diffusion";
    ui_tooltip =
        "****************************************************************\n"
        "*                                                              *\n"
        "*                    EchelonFX | Diffusion                     *\n"
        "*                                                              *\n"
        "****************************************************************\n"
        "\n"
        "Description:\n"
        "Softens bright highlights with selectable diffusion responses\n"
        "and a separately controlled halation stage.\n"
        "\n"
        "Implementations:\n"
        "1. Black Pro-Mist: Adds a soft highlight veil with a darker\n"
        "   diffusion response.\n"
        "\n"
        "2. Pro-Mist / Soft FX: Creates a softer, highlight-keyed\n"
        "   diffusion veil.\n"
        "\n"
        "3. Vintage Film Halation: Adds warm, film-style light spread\n"
        "   around bright regions.\n"
        "\n"
        "4. Optical Printing Glow: Combines broad and tight light\n"
        "   gathers for an optical glow.\n"
        "\n"
        "Usage:\n"
        "Enable Halation controls the halation sub-stage independently\n"
        "of the selected diffusion model.\n"
        "\n"
        "****************************************************************";
    ui_category_order = "Diffusion\0Blending\0Film Grain\0Depth Buffer\0Debanding & Dithering\0Debug\0";
>
{
    pass Source { VertexShader = PostProcessVS; PixelShader = EFX_Diffusion_SourcePS; RenderTarget = EFX_Diffusion_SourceTex; }
    pass Composite { VertexShader = PostProcessVS; PixelShader = EFX_Diffusion_CompositePS; }
}
