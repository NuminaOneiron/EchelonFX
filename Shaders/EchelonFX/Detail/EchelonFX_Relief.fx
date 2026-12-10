/*===============================================================================

 _____     _          _             _______  __
| ____|___| |__   ___| | ___  _ __ |  ___\ \/ /
|  _| / __| '_ \ / _ \| '_ \| |_   \  /
| |__| (__| | | |  __/ | (_) | | | | _|  /  \
|_____\___|_| |_|\___|_|___|_| |_|_|   /_/\_\\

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

EchelonFX | Relief

Adds screen-space relief shading from color or depth, with controllable
direction, scale and height response.

===============================================================================*/


#include "../Core/EchelonFX_Kernel.fxh"
#include "../Core/EchelonFX_QualityScaling.fxh"
#include "../Core/EchelonFX_FilmGrain.fxh"

/*
 * Relief group — Implementation first, Quality second.
 */
uniform int EFX_Relief_Implementation < ui_category = "Relief"; ui_label = "Implementation"; ui_type = "combo"; ui_items = "Color-Derived Relief\0Depth-Gradient Relief\0Directional Emboss\0Smart Emboss (Contrast-Weighted)\0Parallax Height Relief\0"; ui_tooltip = "******************************************************************************\n*                                                                            *\n*                             EchelonFX | Relief                             *\n*                                                                            *\n******************************************************************************\n\n* Description:                                                               *\n* Adds screen-space relief shading from color or depth, with controllable    *\n* direction, scale and height response.                                      *\n\n* Implementations:                                                           *\n* 1. Color-Derived Relief: Uses this processing method in the effect's       *\n* shared pipeline.                                                           *\n* 2. Depth-Gradient Relief: through a planar view proxy (needs valid game    *\n* depth), a light-direction-steered second-difference emboss with an         *\n* optional…                                                                  *\n* 3. Directional Emboss: Uses this processing method in the effect's shared  *\n* pipeline.                                                                  *\n* 4. Smart Emboss (Contrast-Weighted): Uses this processing method in the    *\n* effect's shared pipeline.                                                  *\n* 5. Parallax Height Relief: Uses this processing method in the effect's     *\n* shared pipeline.                                                           *\n\n* Usage:                                                                     *\n* Relief technique: edge-aware color-heightfield relief, depth-gradient      *\n* relief through a planar view proxy (needs valid game depth), a             *\n* light-direction-steered second-difference…                                 *\n******************************************************************************";  ui_category_closed = 1;> = 0;
uniform int EFX_Relief_Quality < ui_category = "Relief"; ui_label = "Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip = "Scales the gradient sample spacing through the shared quality scale\n(0.75x/1.0x/1.25x/1.5x), supersamples the directional emboss profile\n(2/4/6/8 tap pairs), widens the smart-emboss support (the far diagonal\npair at Quality and above) and refines the parallax stepping\n(4/8/12/16 steps; the POM-style binary-search intersection refinement\nruns at every tier on top of the tier's step base, so Ultra's denser\n16-step base yields the finer sub-step accuracy). The depth-normal\nreconstruction uses soft cross-bilateral depth weighting at every\nquality (both sides of each axis contribute, weighted by their depth\ncontinuity, so smooth or noisy depth averages instead of snapping).\nGlobal follows the shared quality level of the 'EchelonFX | Framework'\neffect."; > = 1;
uniform float EFX_Relief_Strength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Relief"; ui_label = "Strength"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip = "Relief / emboss intensity. 0 folds the response term out entirely (the\nimplementation switch, the Lambert deviation scale, the\nemboss/pedestal response and the parallax displacement all multiply\nthe evaluation strength); 1 applies the full response (for the\ncolor/depth gradient paths the full Lambert shading range); higher\nvalues push further on the color-derived, depth-gradient and\ndirectional-emboss paths, while Smart Emboss and Parallax Height\nRelief reach their maximum response at 1. 0 is exactly neutral in\nevery blend mode: the composite returns the untouched source before\nany implementation sampling, hoisted depth fetch or composite work\nruns; the own diagnostic view keeps its strength-independent readouts."; > = 0.35;
uniform float EFX_Relief_Intensity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Relief"; ui_label = "Intensity"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Response shaping shared by every implementation: the color-field\ngradient-to-normal gain (Depth-Gradient Relief falls back to the same\ncolor field when no usable depth is present; with usable depth it\nscales the reconstructed depth-normal slope exactly like a\nheight-scale, 1.0x at the 0.5 reference), the directional-emboss\nresponse scale (1.0x at the 0.5 reference, 0.25x-1.75x across the\nslider) and its bright-flank guard floor, the smart-emboss weighting\nfloor and the parallax height response curve. 0.5 is the neutral\nreference response."; > = 0.5;
uniform float EFX_Relief_Contrast < __UNIFORM_SLIDER_FLOAT1 ui_category = "Relief"; ui_label = "Contrast"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Contrast adaptivity of the relief source: scales the flat-area\nprotection of the color gradient (low-contrast areas stay untouched),\nthe Lambert shading range of the color/depth-gradient paths\n(0.65..1.25 at the 0.5 default, compressed toward 0.8..1.1 at 0 and\nexpanded to 0.5..1.4 at 1), the emboss response compression, the\nsmart-emboss weighted-tap engagement and the parallax heightfield\nconditioning; the flat-area protection term applies to the color-field\npath only (with usable depth, Depth-Gradient Relief's normal derives\nfrom real scene geometry and the Contrast response hands over to the\nshading-range mapping). 0.5 is the neutral reference response."; > = 0.5;
uniform float EFX_Relief_Scale < __UNIFORM_SLIDER_FLOAT1 ui_category = "Relief"; ui_label = "Relief Scale"; ui_min = 0.5; ui_max = 4.0; ui_step = 0.25; ui_tooltip = "Scales the sample spacing of the gradient/normal and emboss taps, on\ntop of the quality scale. Higher values read broader surface forms;\nlower values read finer surface texture. Parallax Height Relief\ndisplaces instead of re-sampling: its displacement reach is governed\nby Relief Scale together with Radius and Height."; > = 1.0;
uniform float EFX_Relief_Radius < __UNIFORM_SLIDER_FLOAT1 ui_category = "Relief"; ui_label = "Radius (Pixels)"; ui_min = 0.5; ui_max = 4.0; ui_step = 0.5; ui_tooltip = "Scales the tap offsets of the emboss and smart-emboss paths, the\ndepth-gradient normal's neighbor spacing (together with Relief Scale)\nand the parallax displacement distance (together with Relief Scale and\nHeight)."; > = 1.0;
uniform float EFX_Relief_Height < __UNIFORM_SLIDER_FLOAT1 ui_category = "Relief"; ui_label = "Height"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Heightfield amplitude, shared by every implementation. Color-Derived\nand Depth-Gradient Relief scale their pseudo-normal slope with it\nthrough a shared exponential gain (1.0x at the 0.5 default, 0.25x at 0\nto 4x at 1: 0 flattens the slope to a near-uniform Lambert plate, 4x\npushes the shading to its saturated extreme); Smart Emboss scales its\nweighted-response amplitude through it; Parallax Height Relief maps it\nto the maximum displacement linearly (0 to 24 pixels at Relief Scale\nand Radius 1 and full Strength, capped at 32 px); Directional Emboss\ndrives its luma pedestal with it directly - the pedestal amplitude\nscales through max(0, 3 x Height - 1), so the pedestal is zero below\nHeight = 1/3 and Height 0 removes it."; > = 0.5;

uniform int EFX_Relief_SurfaceDetailHeader < ui_type = "radio"; ui_category = "Relief"; ui_label = " "; ui_text = "\nRelief : Surface Detail & Artifact Control"; ui_tooltip = "Section label, not a functional control. The settings below shape\nsurface detail and suppress relief artifacts."; > = 0;

uniform float EFX_Relief_Detail < __UNIFORM_SLIDER_FLOAT1 ui_category = "Relief"; ui_label = "Detail"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Fine-versus-broad balance: at Quality and above the normal paths blend\na second gradient evaluated at twice the spacing (0.5 already blends\n25% of the wide pass, 1.0 the full 50%; at 0 the wide fetches fold out\nentirely, zero extra samples), and the smart emboss blends a far\ndiagonal pair the same way; the directional emboss scales its centered\ntap profile's reach with it (0.5x at 0 for fine ridges, 1.5x at 1 for\nbroad relief forms, 1.0x at the 0.5 reference), and the parallax path\nscales its light-facing slope micro-shading gain with it (finer\nmicro-shading at 0, stronger at 1). Below Quality the wide-pass blends\nare inert."; > = 0.5;

uniform float EFX_Relief_HaloGuardLimit < __UNIFORM_SLIDER_FLOAT1 ui_category = "Relief"; ui_label = "Halo Guard"; ui_min = 0.0; ui_max = 0.5; ui_step = 0.01; ui_tooltip = "The emboss halo-guard limit: the +/- envelope around the source that\nDirectional Emboss and Smart Emboss outputs are clamped to - the\nentire output envelope of the two emboss implementations. Lower values\nkeep the emboss tighter to the source (cleaner plates, weaker relief\ncontrast); higher values allow stronger emboss deviation (deeper\ngrooves, but rising halo risk around strong edges). 0.15 (the default)\nis the calibrated fixed constant; 0 collapses the emboss to the\nsource. Inert for the Lambert and parallax paths (their responses are\nalready bounded by their own strength contracts)."; > = 0.15;

uniform int EFX_Relief_LightingDirectionHeader < ui_type = "radio"; ui_category = "Relief"; ui_label = " "; ui_text = "\nRelief : Lighting Direction"; ui_tooltip = "Section label, not a functional control. The settings below define\nvirtual illumination direction."; > = 0;

uniform float EFX_Relief_LightingAngle < __UNIFORM_SLIDER_FLOAT1 ui_category = "Relief"; ui_label = "Lighting Angle"; ui_min = -180.0; ui_max = 180.0; ui_step = 5.0; ui_tooltip = "Rotates the relief light direction from the default direction (0\ndegrees). Positive rotates clockwise as seen on screen; negative\ncounter-clockwise. 0 reproduces the default fixed-direction behavior\nexactly for the Lambert paths; the emboss and parallax consumers keep\na sub-degree direction bias for visual continuity, so 0 is visually\nidentical there. Rotating a non-zero light vector cannot produce a\nzero vector, so no angle can produce an undefined direction. Applies\nto Color-Derived Relief, Depth-Gradient Relief (Lambert shading),\nDirectional Emboss and Parallax Height Relief (both its displacement\ndirection and its slope micro-shading); Smart Emboss does not use a\nlight direction (it is per-channel local-contrast-weighted)."; > = 0.0;

uniform float EFX_Relief_LightElevation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Relief"; ui_label = "Light Elevation"; ui_min = 0.1; ui_max = 0.95; ui_step = 0.01; ui_tooltip = "The relief light's elevation above the image plane (the z component of\nthe light direction, normalized together with the Lighting Angle's\nscreen-space direction): it decides how much surface slope converts to\ndiffuse swing in the Lambert paths - lower elevations graze the\nsurface (slope differences exaggerate into strong light/shadow\ncontrast, a dramatic raking-light read), higher elevations press the\nlight overhead (softer, more even shading that lifts texture detail\nwithout deep shading). 0.8 (the default) is the calibrated fixed\nelevation. Applies to Color-Derived Relief and Depth-Gradient Relief;\nthe emboss paths key on the Lighting Angle's screen-space direction\nalone, and Parallax Height Relief displaces geometrically (no light\nvector)."; > = 0.8;

// The emboss halo-guard limit is now the user-tunable Halo Guard control
// below (default = the shipped 0.15 constant); the light direction is the

static const float2 EFX_RELIEF_LIGHT_DIRECTION = float2(-0.4, -0.3);

// Shared Height amplitude contract: an exponential slope/amplitude gain that
// every gain-driven implementation resolves (1.0x - the shipped response -
// at the 0.5 reference, 0.25x at 0, 4x at 1). Each gain-driven path applies
// it to its own height-driven quantity (gradient slope or emboss amplitude);
// the directional-emboss luma pedestal


// produces a perceptible, monotonic response in every implementation.
float EFX_Relief_HeightGain()
{
    return exp2(lerp(-2.0, 2.0, EFX_Relief_Height));
}

// Resolved 2-D light direction after the Lighting Angle rotation. 0 degrees
// is byte-identical to the shipped fixed-direction behavior; the rotation
// is applied here so every consumer (the Lambert path of Color-Derived and
// Depth-Gradient Relief, the directional emboss, and the parallax march and
// its slope micro-shading)
// sees one consistent, user-tunable direction. Smart Emboss does not use a
// light direction (it is per-channel weighted) and is unaffected.
float2 EFX_Relief_LightDir()
{
    float2 lightBase = EFX_RELIEF_LIGHT_DIRECTION;
    float a = radians(EFX_Relief_LightingAngle);
    float cs = cos(a), sn = sin(a);
    return float2(lightBase.x * cs - lightBase.y * sn, lightBase.x * sn + lightBase.y * cs);
}

// Guarded 2-D emboss/parallax light direction. The +0.001 x-bias only
// degrades gracefully for (0,0); the exact pair (-0.001, 0) cancels it, so
// the magnitude check falls back to +X instead of normalizing a zero vector
// (NaN). Shared by the directional-emboss and parallax paths.
float2 EFX_Relief_LightDirUnit()
{
    float2 lightVec = EFX_Relief_LightDir() + float2(0.001, 0.0);
    return (dot(lightVec, lightVec) > 1.0e-10) ? normalize(lightVec) : float2(1.0, 0.0);
}

// Shared +/- contrast halo guard: clamps an embossed result to the documented
// fixed fraction (EFX_RELIEF_HALO_LIMIT) around the untouched source. The
// min/max pair brackets both polarities of the source, so extended-range
// (negative) values stay bracketed too. Shared by the directional-emboss and
// smart-emboss paths.
float3 EFX_Relief_HaloGuard(float3 embossed, float3 srcRGB)
{
    // The guard limit is the Halo Guard control (saturate()d: the slider's
    // 0..0.5 range is already safe, the clamp only guards hand-edited
    // presets).
    const float limit = saturate(EFX_Relief_HaloGuardLimit);
    float3 guardLo = min(srcRGB * (1.0 - limit), srcRGB * (1.0 + limit));
    float3 guardHi = max(srcRGB * (1.0 - limit), srcRGB * (1.0 + limit));
    return clamp(embossed, guardLo, guardHi);
}

// Blending group (Override toggle first; inherits the framework globals while OFF).
uniform bool EFX_Relief_OverrideBlend < ui_category = "Blending"; ui_category_toggle = 1; ui_label = "Override Blending Mode"; ui_tooltip = "When enabled, uses its own Blend Mode and Opacity, restricted to the\nareas or regions where this effect is active (the effect's own\nregional composition gates the blend exactly like the effect itself).\nBlending is implicitly active for this effect regardless of the\nframework's Blending settings. When disabled, the global full-screen\nBlending settings from EchelonFX_Framework.fx apply.";  ui_category_closed = 1;> = false;
uniform int EFX_Relief_Blend < ui_category = "Blending"; ui_label = "Blend Mode"; ui_type = "combo"; ui_items = "Normal\0Add\0Screen\0Multiply\0Overlay\0Soft Light\0Hard Light\0Difference\0Lighten\0Darken\0Color Dodge\0Color Burn\0Exclusion\0Hue\0Saturation\0Color\0Luminosity\0Linear Burn\0Linear Dodge\0Vivid Light\0Linear Light\0Pin Light\0Hard Mix\0"; ui_tooltip = "Composite method for the relief layer: Normal composites the layer\nthrough the effect's own regional composition; Add through Darken are\nthe classic per-channel blends; Color Dodge through Hard Mix extend\nthe set with the Photoshop-style separable equations and the W3C\nnon-separable Hue/Saturation/Color/Luminosity modes."; > = 0;
uniform float EFX_Relief_Opacity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Blending"; ui_label = "Opacity"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Final mix between the game image and the relief-shaded result."; > = 1.0;

uniform bool EFX_Relief_OverrideGrain <
    ui_category = "Film Grain";
    ui_category_toggle = 1;
    ui_label = "Override Film Grain";
    ui_tooltip = "When enabled, this effect applies its own film grain (the settings\nbelow) restricted to the areas or regions where this effect is active,\nlayered on top of the framework's global full-screen grain pass. When\ndisabled, no local grain is applied here and the frame inherits the\nframework's global Film Grain settings.";
 ui_category_closed = 1;> = false;
uniform int EFX_Relief_Grain <
    ui_category = "Film Grain";
    ui_label = "Implementation";
    ui_type = "combo";
    ui_items = "None\0Emulsion\0Digital Sensor\0Energy Conservative\0Rotated Perlin\0Gaussian Multiplicative\0Density Perlin\0Quantized Halide\0Simplex Gradient\0Correlated Grain\0";
    ui_tooltip = "LOCAL grain synthesis method, only active when Override Film Grain is\nenabled - the same synthesis methods the framework's Film Grain\nImplementation selector offers (Emulsion value-noise cells, Digital\nSensor gaussians, Energy Conservative white noise, Rotated Perlin\nfields, Gaussian Multiplicative gain, Density Perlin, Quantized\nHalide, Simplex Gradient).";
> = 0;
uniform float EFX_Relief_GrainAmount < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Film Grain Amount"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "LOCAL override of the framework's Film Grain Amount - only active when\nOverride Film Grain is enabled. Strength of the grain (0 bypasses\nbefore any noise evaluation)."; > = 0.0;
uniform float EFX_Relief_GrainSize < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Film Grain Size"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.05; ui_tooltip = "LOCAL override of the framework's Film Grain Size - only active when\nOverride Film Grain is enabled. Grain cell size in pixels."; > = 1.0;
uniform float EFX_Relief_GrainAnchor < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Anchor"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "LOCAL override of the framework's Grain Anchor - only active when\nOverride Film Grain is enabled. The luminance the grain response is\ncentered on."; > = 0.18;
uniform float EFX_Relief_GrainShadowReach < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Shadow Reach"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "LOCAL override of the framework's Grain Shadow Reach - only active\nwhen Override Film Grain is enabled. How far below the anchor the\ngrain response fades out."; > = 0.18;
uniform float EFX_Relief_GrainHighlightReach < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Highlight Reach"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "LOCAL override of the framework's Grain Highlight Reach - only active\nwhen Override Film Grain is enabled. How far above the anchor the\ngrain response fades out."; > = 0.5;
uniform float EFX_Relief_GrainDecorrelation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Color Decorrelation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "LOCAL override of the framework's Grain Color Decorrelation - only\nactive when Override Film Grain is enabled. Mix between monochrome\ngrain and independent per-channel dye-layer grain."; > = 0.0;

// Depth Buffer group (Override toggle first; inherits the framework globals while OFF).
// Per-effect runtime source uniforms (the suite-wide frame-sources contract:
// each effect declares its own hidden source uniforms - ReShade merges nothing;
// bufready_depth is silently dropped on ReShade 5.0+, so EFX_Relief_DepthAvailable is
// only the 4.x framework-off fallback - the live depth-presence verdict comes
// from the framework control texture).
uniform float EFX_Relief_Timer < source = "timer"; hidden = true; >;
uniform int   EFX_Relief_FrameCount < source = "framecount"; hidden = true; >;
uniform bool  EFX_Relief_DepthAvailable < source = "bufready_depth"; hidden = true; >;
uniform bool  EFX_Relief_OverrideDepth < ui_category = "Depth Buffer"; ui_category_toggle = 1; ui_label = "Override Depth Buffer"; ui_tooltip = "When enabled, uses its own Depth Buffer settings, scoped by the effect\npresence factor. Depth is implicitly active for this effect. When\ndisabled, the global full-screen settings from EchelonFX_Framework.fx\napply.";  ui_category_closed = 1;> = false;
uniform int   EFX_Relief_DepthLayer < ui_category = "Depth Buffer"; ui_label = "Depth Range"; ui_type = "combo"; ui_items = "Full Screen\0Foreground\0Midground\0Background\0Midground + Background\0Custom Range\0"; ui_tooltip = "Limits where the effect renders, in ReShade normalized linearized\ndepth."; > = 0;
uniform float EFX_Relief_DepthNear < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Near Depth Layer"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip = "Near culling point for the Custom Range preset."; > = 0.0;
uniform float EFX_Relief_DepthFar < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Far Depth Layer"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip = "Far culling point for the Custom Range preset."; > = 1.0;
uniform float EFX_Relief_DepthCull < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Culling Softness"; ui_min = 0.0; ui_max = 0.25; ui_step = 0.005; ui_tooltip = "Width of the smooth transition at both culling points."; > = 0.02;

// Debanding & Dithering group (Override toggle first; inherits the framework globals while OFF).
uniform bool EFX_Relief_OverrideDD < ui_category = "Debanding & Dithering"; ui_category_toggle = 1; ui_label = "Override Debanding & Dithering"; ui_tooltip = "When enabled, uses its own Debanding & Dithering settings, restricted\nto the areas or regions where this effect is active (outside the\nregion the stage passes the composite through untouched). DD is\nimplicitly active for this effect (the local modes apply even if the\nframework's modes are Off). When disabled, the global full-screen\nsettings from EchelonFX_Framework.fx apply.";  ui_category_closed = 1;> = false;
uniform int EFX_Relief_DebandMode < ui_category = "Debanding & Dithering"; ui_label = "Debanding System"; ui_type = "combo"; ui_items = "Off\0Standard\0Advanced\0"; ui_tooltip = "Per-effect counterpart of the framework's 'Debanding system' selector,\napplied to this effect's composite output only while 'Override\nDebanding & Dithering' is enabled. Off costs nothing; Standard runs\none neighborhood pass at the resolved sampling quality; Advanced runs\ntwo passes, the second at a doubled radius, for wider banding steps."; > = 0;
uniform float EFX_Relief_DebandStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Debanding Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Per-effect counterpart of the framework's 'Debanding strength' slider:\nhow far threshold-accepted neighborhood evidence may pull this\neffect's output toward the local average. Applies only while 'Override\nDebanding & Dithering' is enabled."; > = 0.75;
uniform float EFX_Relief_DebandThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Banding Detection Threshold"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.05; ui_tooltip = "Per-effect counterpart of the framework's 'Banding detection\nthreshold' slider, in LSB units of the resolved output bit depth:\nsamples within this distance count as banding evidence, anything\nbeyond is preserved as detail. Applies only while 'Override Debanding\n& Dithering' is enabled."; > = 1.0;
uniform int EFX_Relief_DebandSampling < ui_category = "Debanding & Dithering"; ui_label = "Sampling Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip = "Per-effect counterpart of the framework's 'Sampling quality' selector:\nPerformance and Balanced sample 4 taps in one iteration, Quality and\nUltra run two iterations (8 taps) with Ultra fading acceptance\nsmoothly. Global follows the shared quality level of the 'EchelonFX |\nFramework' effect. Applies only while 'Override Debanding & Dithering'\nis enabled."; > = 4;
uniform int EFX_Relief_DitherMode < ui_category = "Debanding & Dithering"; ui_label = "Dithering System"; ui_type = "combo"; ui_items = "Off\0Ordered\0Blue Noise\0"; ui_tooltip = "Per-effect counterpart of the framework's 'Dithering system' selector,\napplied to this effect's composite output after debanding: Off,\nOrdered (deterministic 8x8 Bayer) or Blue Noise (the framework-shared\noriginal high-pass-ranked dither tile, point-sampled and tiled). Both\nare temporally stable and bounded to half an LSB of the resolved\noutput bit depth. Applies only while 'Override Debanding & Dithering'\nis enabled."; > = 0;
uniform float EFX_Relief_DitherStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Dithering Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Per-effect counterpart of the framework's 'Dithering strength' slider:\n1.0 is the classic full-scale dither (+/- 0.5 LSB of the resolved\noutput bit depth). Applies only while 'Override Debanding & Dithering'\nis enabled."; > = 1.0;
uniform int EFX_Relief_OutputBitDepth < ui_category = "Debanding & Dithering"; ui_label = "Output Bit Depth"; ui_type = "combo"; ui_items = "Auto\06-bit\08-bit\010-bit\016-bit\0"; ui_tooltip = "Per-effect counterpart of the framework's 'Output bit depth' selector:\nAuto follows ReShade's runtime back-buffer format (reported\nback-buffer depth, 10 bits on the HDR10 encodings, half an FP16\nmantissa step on scRGB); the manual entries override the detection.\nApplies only while 'Override Debanding & Dithering' is enabled."; > = 0;

// Debug group (last).
uniform int EFX_Relief_Debug < ui_category = "Debug"; ui_label = "Debug View"; ui_type = "combo"; ui_items = "Normal\0Split Screen A/B\0Raw Effect\0Absolute Difference\0Signed Contribution\0Depth Buffer\0Gradient / Pseudo-Normal\0Banding Detection\0Debanding Contribution\0Dithering Signal\0"; ui_tooltip = "Diagnostic views; 0-5 are the shared EchelonFX debug views (Normal,\nSplit Screen A/B against the framework-captured pristine frame, Raw\nEffect, Absolute Difference, Signed Contribution and the Depth Buffer\nlayer view), 6 shows the active implementation's relief information:\nthe reconstructed pseudo-normal for the normal paths (magenta when the\ndepth-gradient path is selected but depth is unavailable), the\ndirectional emboss response, the contrast-weighted emboss response or\nthe parallax heightfield. Views 7-9 show the shared Debanding &\nDithering diagnostics: 7 Banding Detection (green acceptance evidence\nof the debanding neighborhood over a dimmed image), 8 Debanding\nContribution (signed processed-minus-composite x4) and 9 Dithering\nSignal (the bounded dither offset x8 at the resolved bit depth and\nstrength).";  ui_category_closed = 1;> = 0;

// Planar screen-space view proxy: linearized depth expands to a pseudo view
// position with viewZ = depth * far plane and viewXY = (uv * 2 - 1) * viewZ.
// This is an honest screen-space proxy, not true camera reconstruction (no
// FOV/aspect/projection terms); ratios inside the proxy are still consistent
// for normal and march-direction purposes because the missing terms cancel.
// The FAR_PLANE constant scales every view position uniformly, so the normal
// and normal directions this file derives from positions are invariant to its
// value (the ReShade.fxh default 1000.0 and any Generic Depth addon override
// yield the same directions). Callers that already hold the center texel's
// depth pass it in so the center position is reconstructed without
// re-fetching the same texel.
float3 EFX_Relief_ViewPos(float2 uv, float centerDepth)
{
    float viewZ = centerDepth * RESHADE_DEPTH_LINEARIZATION_FAR_PLANE;
    // Square-pixel planar proxy: the NDC x axis spans the frustum's full
    // tangent, so a pixel step in x covers aspect times the world distance of

    // degree frustum; the aspect ratio does NOT cancel in the cross product,
    // so x tilts read ~1.78x steeper than y tilts on 16:9 (anisotropic
    // Lambert shading on slanted surfaces). Float division: the macros are
    // integer literals.
    const float aspect = (float)BUFFER_WIDTH / (float)BUFFER_HEIGHT;
    return float3((uv * 2.0 - 1.0) * float2(aspect, 1.0) * viewZ, viewZ);
}

 // Edge-aware color-heightfield gradient. The luma gradient is weighted by local
// luma stability (the luma span of the tapped neighborhood) so flat areas stay
// untouched, and - when game depth is available - gated per axis at depth
// discontinuities so color normals never straddle geometry silhouettes.
// flatWeight scales the flat-area protection (the shared Contrast control);
// gradientScale maps the gradient to normal space (the shared Intensity control).
float2 EFX_Relief_ColorGradient(float2 uv, float2 px, bool depthPresent, float flatWeight, float gradientScale, float4 neighborDepth)
{
    float3 e = EFX_SampleColor(uv + float2( px.x, 0.0)).rgb;
    float3 w = EFX_SampleColor(uv + float2(-px.x, 0.0)).rgb;
    float3 s = EFX_SampleColor(uv + float2(0.0,  px.y)).rgb;
    float3 n = EFX_SampleColor(uv + float2(0.0, -px.y)).rgb;
    // Hoisted neighbor lumas: the gradient and the span weight read the SAME

    // spelled out each EFX_Luma twice; bit-identical values, half the luma ALU).
    float4 neighborLuma = float4(EFX_Luma(e), EFX_Luma(w), EFX_Luma(n), EFX_Luma(s));
    float2 gradient = float2(neighborLuma.x - neighborLuma.y, neighborLuma.w - neighborLuma.z);
    float lumaSpan = max(max(neighborLuma.x, neighborLuma.y), max(neighborLuma.z, neighborLuma.w))
                   - min(min(neighborLuma.x, neighborLuma.y), min(neighborLuma.z, neighborLuma.w));
    float2 weight = saturate(lumaSpan * flatWeight).xx;
    if (depthPresent)
    {
        // The four neighbor depths arrive pre-fetched by the caller (same
        // offsets EFX_Relief_DepthNormal reads), so the depth gate and the
        // depth-normal reconstruction share one fetch of each axial
        // linearized-depth texel instead of re-fetching.
        weight = min(weight, saturate(1.0 - float2(abs(neighborDepth.x - neighborDepth.y), abs(neighborDepth.z - neighborDepth.w)) * 40.0));
    }
    return gradient * weight * gradientScale;
}

// Edge-aware central differences on the view proxy. Across depth discontinuities
// the difference that straddles the edge (larger |delta z|) is discarded in favor
// of the shallower on-surface side, so reconstructed normals never span two
// surfaces. cross(dx, dy) keeps this file's screen-plane normal convention
// (z = +1 for front-parallel surfaces), matching the shared light direction and
// the pre-existing depth-gradient path; the opposite cross order would flip the
// diffuse response in this y-down proxy. centerDepth is the caller's
// already-fetched center texel depth (shared instead of re-fetched); the four
// neighbor positions reuse the caller's pre-fetched neighbor depths
// (EFX_Relief_NeighborDepths, identical offsets to the color-gradient gate).
float3 EFX_Relief_DepthNormal(float2 uv, float2 px, float centerDepth, float4 neighborDepth)
{
    float3 pC = EFX_Relief_ViewPos(uv, centerDepth);
    float3 pR = EFX_Relief_ViewPos(uv + float2(px.x, 0.0), neighborDepth.x);
    float3 pL = EFX_Relief_ViewPos(uv - float2(px.x, 0.0), neighborDepth.y);
    float3 pU = EFX_Relief_ViewPos(uv + float2(0.0,  px.y), neighborDepth.z);
    float3 pD = EFX_Relief_ViewPos(uv - float2(0.0,  px.y), neighborDepth.w);
    float3 dxR = pR - pC; float3 dxL = pC - pL;
    float3 dyU = pU - pC; float3 dyD = pC - pD;
    // Soft cross-bilateral depth weighting (the state-of-the-art depth-normal
    // reconstruction methodology): weight each side by the inverse of its
    // depth discontinuity magnitude (1 / (1 + |dz| * edgeScale)). When both
    // sides have similar |dz| (a smooth surface or noisy depth), both
    // contribute — averaging reduces noise without biasing the normal. When
    // one side has a much larger |dz| (a silhouette edge), it is suppressed
    // smoothly instead of being hard-selected against, so the normal
    // transitions continuously across the edge instead of snapping. This

    // selection. The edgeScale is calibrated to the view-space z range so
    // the weight falls to ~0.5 at a depth step of one third the far plane
    // (a typical silhouette edge), matching the hard selection's behavior at
    // its threshold while remaining continuous everywhere else.
    float edgeScale = 3.0 / max(RESHADE_DEPTH_LINEARIZATION_FAR_PLANE, 1.0);
    float wR = 1.0 / (1.0 + abs(dxR.z) * edgeScale);
    float wL = 1.0 / (1.0 + abs(dxL.z) * edgeScale);
    float3 dx = (dxR * wR + dxL * wL) / max(wR + wL, EFX_EPSILON);
    float wU = 1.0 / (1.0 + abs(dyU.z) * edgeScale);
    float wD = 1.0 / (1.0 + abs(dyD.z) * edgeScale);
    float3 dy = (dyU * wU + dyD * wD) / max(wU + wD, EFX_EPSILON);
    float3 c = cross(dx, dy);
    // Degenerate cross (every position collapsed to the origin - a uniform
    // zero-depth region with usable depth, or coincident sample positions):
    // SafeNormalize returns the zero vector, which drives the
    // Lambert paths to black. The flat front-parallel normal (z = +1,
    // the file's convention) is the documented degenerate fallback (the
    // flat surface's neutral shading, not a zeroed response). Bit-identical for
    // every non-degenerate cross (the SafeNormalize math is preserved).
    return (dot(c, c) <= EFX_EPSILON) ? float3(0.0, 0.0, 1.0)
                                     : c * rsqrt(dot(c, c));
}

// The four axial neighbor depths (E/W and +y/-y), fetched once per spacing and
// shared by EFX_Relief_DepthNormal and the depth gate inside
// EFX_Relief_ColorGradient (both read exactly these texels).
float4 EFX_Relief_NeighborDepths(float2 uv, float2 px)
{
    return float4(EFX_SampleDepth(uv + float2( px.x, 0.0)),
                  EFX_SampleDepth(uv - float2(px.x, 0.0)),
                  EFX_SampleDepth(uv + float2(0.0,  px.y)),
                  EFX_SampleDepth(uv - float2(0.0,  px.y)));
}

// Luma heightfield for the parallax path, conditioned by the shared Contrast
// control (neutral at 0.5) and the Intensity response curve (neutral at 0.5).
// The luma form lets the center tap reuse the texel the pixel body already
// holds (src at the same uv) instead of re-fetching the same back-buffer
// sample; the march taps keep the uv form for their displaced positions.
float EFX_Relief_ParallaxHeightFromLuma(float luma, float contrastGain, float heightGamma)
{
    float h = saturate((luma - 0.5) * contrastGain + 0.5);
    return pow(h, heightGamma);
}

float EFX_Relief_ParallaxHeight(float2 uv, float contrastGain, float heightGamma)
{
    return EFX_Relief_ParallaxHeightFromLuma(EFX_Luma(EFX_SampleColor(uv).rgb), contrastGain, heightGamma);
}

float4 EFX_Relief_Pixel(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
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
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_Relief_FrameCount);
    // Centralized depth-range resolution: the per-effect Override toggle routes
    // to this effect's own uniforms, otherwise the framework globals apply

    // EFX_Kernel_DepthState / EFX_Kernel_DepthGate contract in the kernel header.
    const EFX_DepthState depthState = EFX_Kernel_DepthState(EFX_Relief_OverrideDepth, EFX_Relief_DepthLayer, EFX_Relief_DepthNear, EFX_Relief_DepthFar, EFX_Relief_DepthCull, EFX_Relief_DepthAvailable, EFX_FWActive, EFX_FW0, EFX_FW1);
    const int blendMode = EFX_Kernel_PickI(EFX_Relief_OverrideBlend, EFX_Relief_Blend, EFX_FWActive, (int)EFX_FW2.x, EFX_KERNEL_BLEND_MODE);
    const float opacity = EFX_Kernel_PickF(EFX_Relief_OverrideBlend, EFX_Relief_Opacity, EFX_FWActive, EFX_FW2.y, EFX_KERNEL_OPACITY);
    const int quality = EFX_Kernel_Quality(EFX_Relief_Quality, EFX_FWActive, (int)EFX_FW2.z, EFX_KERNEL_QUALITY);
    int debugMode = EFX_Kernel_Debug(EFX_Relief_Debug, EFX_FWActive, (int)EFX_FW2.a);
    // Screenshot guard (the shared EFX_DebugOutput contract applied to this
    // effect's own early-return diagnostic paths): while ReShade captures a
    // screenshot, every diagnostic view (2 and above) collapses to Normal for
    // this frame, so no diagnostic can leak into a screenshot through the
    // effect-specific early returns or the shared DD previews. The fetch runs
    // only while a diagnostic view is selected (the composite path pays
    // nothing); with the framework inactive the guard is inert.
    if (debugMode >= 2 && EFX_FWActive && EFX_Kernel_Texel(9).w > 0.5)
        debugMode = 0;
    // Debanding & Dithering resolution through the shared kernel contract
    // Pooled Debanding & Dithering control-texel fetches (the Sharpening
    // composite's form): texels 4/5 are consumed only while Override DD is
    // enabled or a shared DD diagnostic view is selected, so their fetches
    // fold into that condition - the default configuration skips two control
    // fetches per pixel (bit-identical: the state the skipped fetches would
    // resolve is never consumed).
    const bool ddNeeded = EFX_Relief_OverrideDD || (debugMode >= 7 && debugMode <= 9);
    float4 EFX_FW4 = ddNeeded ? EFX_Kernel_Texel(4) : float4(0.0, 0.0, 0.0, 0.0);
    float4 EFX_FW5 = ddNeeded ? EFX_Kernel_Texel(5) : float4(0.0, 0.0, 0.0, 0.0);
    // Lazy grain texels (the shared resolution shape the AdaptiveLens composite
    // documents): with Override Film Grain off the two grain control texels
    // are never consumed (EFX_Kernel_FilmGrainDelta returns the zero delta
    // before reading the state), so their fetches fold into the override
    // condition - the default configuration skips two control fetches per
    // pixel. Bit-identical whenever the override is on (the identical
    // resolution, one predicate earlier).
    float4 EFX_FW10 = EFX_Relief_OverrideGrain ? EFX_Kernel_Texel(10) : 0.0.xxxx;
    float4 EFX_FW11 = EFX_Relief_OverrideGrain ? EFX_Kernel_Texel(11) : 0.0.xxxx;
    const EFX_GrainState grainState = EFX_Kernel_GrainState(EFX_Relief_OverrideGrain, EFX_Relief_Grain, EFX_Relief_GrainAmount, EFX_Relief_GrainSize,
                                                            EFX_Relief_GrainAnchor, EFX_Relief_GrainShadowReach, EFX_Relief_GrainHighlightReach,
                                                            EFX_Relief_GrainDecorrelation, EFX_FWActive, EFX_FW10, EFX_FW11);
    const EFX_DebandDitherState ddState = EFX_Kernel_DebandDitherState(EFX_Relief_OverrideDD, EFX_Relief_DebandMode, EFX_Relief_DebandStrength, EFX_Relief_DebandThreshold, EFX_Relief_DebandSampling, EFX_Relief_DitherMode, EFX_Relief_DitherStrength, EFX_Relief_OutputBitDepth, EFX_FWActive, EFX_FW4, EFX_FW5, (int)EFX_FW2.z);
    float2 px = ReShade::PixelSize * EFX_Relief_Scale * EFX_QualityScale(quality);
    // Selector flags are uniform for a draw, so these branches never diverge per pixel.
    // Strength-0 exact-identity bypass (the shared Detail contract - Clarity's
    // form, now held by every Detail effect): at Strength 0 the response is
    // provably zero (reliefResponse is false outside the own diagnostic view
    // 6), so the implementation switch, its sample chains, the hoisted depth
    // fetch and the composite are dead work - and an artistic blend mode
    // would have recomposed the untouched source WITH ITSELF (Add doubles
    // it, Multiply squares it), a non-identity output for a neutral setting.
    // The direct source return is exact in every blend mode. The own
    // diagnostic view (6) stays live (its analysis readouts - pseudo-normal,
    // emboss response, heightfield - are strength-independent); the shared
    // views 0-5 and the DD previews 7-9 render through EFX_DebugOutput / the
    // DD stage exactly as before. With Override DD on the region-restricted
    // application is inert here (no active region) and is skipped; with it
    // off the framework's full-screen pass covers the frame exactly once.
    if (EFX_Relief_Strength <= 0.0 && debugMode != 6)
    {
        float4 bypassColor = src;
        if (debugMode >= 7 && debugMode <= 9)
            bypassColor = EFX_Kernel_DebandDither(bypassColor, uv, pos.xy, ddState, debugMode, 7);
        return EFX_DebugOutput(src, src, bypassColor, debugMode, 0.0.xxx, uv, EFX_FWActive,
                               depthState.layer, depthState.nearBound, depthState.farBound,
                               depthState.cull, depthState.usable);
    }
    // The residual Strength gate below the bypass: the diagnostic view (6)
    // evaluates every body at its unit-strength readout, exactly as before.
    const bool reliefResponse = (EFX_Relief_Strength > 0.0) || (debugMode == 6);
    // Hoisted center-depth fetch shared by the depth gate and the depth-
    // consuming implementation (1 = Depth-Gradient Relief): under a named
    // depth-range preset every pixel already pays one depth sample for the
    // shared gate, so that implementation consumes the gate's sample instead
    // of re-fetching the same texel. The fetch is
    // uniform-coherent: Full Screen with a ZERO baseline keeps its zero depth
    // cost for the depth-free implementations (the gate collapses and ignores
    // d, the documented bit-identical equivalence of the two gate forms). A
    // POSITIVE framework baseline changes that contract: the pre-sampled-depth
    // gate floors its near boundary at the baseline, so Full Screen behaves
    // like Custom Range [baseline, 1] and the gate consumes d - the caller
    // MUST fetch (the EFX_Kernel_DepthGateD header documents this caller-side
    // obligation). Omitting the baseline term here used to suppress the
    // depth-free implementations entirely under the framework's shipped 80
    // percent baseline (d = 0 always fell below the floored near bound). The
    // fetch predicate carries exactly the gate-consumes-d conditions (the
    // DepthGateD caller-side obligation: the gate must see the real depth
    // whenever it consumes d, regardless of the effect's response amount); the
    // Strength-0 bypass folds the response term out so the only cost at
    // Strength 0 is the gate's own sample where the gate consumes d (named
    // presets or a positive baseline) - matching the documented DepthGateD
    // bit-identical equivalence where the gate collapses (Full Screen + zero
    // baseline: no fetch). The Clarity composite implements the same
    // obligation through its gateNeedsDepth predicate. The implementation
    // term (the center-depth consumer 1) additionally folds behind the
    // response gate: with the response folded out its branch never runs,
    // so the collapsed-gate + Strength-0 combination no longer pays the
    // fetch (bit-identical: nothing consumed it).
    const bool gateFetched = depthState.usable
        && (depthState.layer > 0 || depthState.baseline > 0.0
            || (reliefResponse && EFX_Relief_Implementation == 1));
    float gateDepth = gateFetched ? EFX_SampleDepth(uv) : 0.0;
    float3 nLit = float3(0.0, 0.0, 1.0); // pseudo-normal in the file's screen convention, for debug view 6
    float3 rawRGB = src.rgb;
    float3 diagnostic = nLit * 0.5 + 0.5;
    if (reliefResponse && (EFX_Relief_Implementation == 0 || EFX_Relief_Implementation == 1))
    {
        // Selectors 0 (color) and 1 (depth): gradient pseudo-normal + Lambert
        // shading. Selector 1 falls back to the color field when no valid
        // depth is present. Intensity scales the gradient-to-normal gain and
        // the depth-normal slope (reference 32 / 1.0x at 0.5); Contrast scales
        // the flat-area protection and the Lambert shading range (reference
        // coefficient 12 / the shipped 0.65..1.25 sweep at 0.5); Radius
        // widens the depth-normal tap spacing (1.0x at the default); Detail
        // blends a second, wider gradient at Quality and above.
        // Depth-gradient spacing: Radius joins Relief Scale on the depth
        // normal's neighbor taps (broader reads for wider surface forms);
        // the color path keeps its Scale-only spacing (the documented split).
        const float2 pxN = (EFX_Relief_Implementation == 1) ? px * EFX_Relief_Radius : px;
        // Axial neighbor depths per spacing, fetched once and shared by both

        // guarded so depth-incapable configurations stay at zero depth taps).
        float4 nd1 = 0.0.xxxx;
        float4 nd2 = 0.0.xxxx;
        if (depthState.usable)
        {
            nd1 = EFX_Relief_NeighborDepths(uv, pxN);
            // The wide neighbor depths feed only the Detail-weighted wide
            // stages below: Detail 0 folds them out (uniform-coherent, the
            // documented zero-extra-sample neutrality).
            if (quality >= 2 && EFX_Relief_Detail > 0.0) nd2 = EFX_Relief_NeighborDepths(uv, pxN * 2.0);
        }
        if (EFX_Relief_Implementation == 1 && depthState.usable)
        {
            // Center texel shared by the normal reconstruction, its
            // Detail-driven wide pass and any further consumer below: the
            // hoisted gate sample (identical texel, identical clamp and
            // linearization).
            float centerDepth = gateDepth;
            nLit = EFX_Relief_DepthNormal(uv, pxN, centerDepth, nd1);
            if (quality >= 2)
            {
                // Detail-driven second gradient at Quality and above, matching
                // the color path: a wider depth normal at twice the spacing
                // blends broad surface forms into the reconstruction (the

                // the documented Detail control did nothing here). Detail 0
                // seeds the blend with the narrow normal so the lerp weight-0
                // result and the SafeNormalize tail stay bit-identical while
                // the wide reconstruction folds out.
                float3 wideNormal = nLit;
                if (EFX_Relief_Detail > 0.0)
                    wideNormal = EFX_Relief_DepthNormal(uv, pxN * 2.0, centerDepth, nd2);
                nLit = EFX_SafeNormalize(lerp(nLit, wideNormal, EFX_Relief_Detail * 0.5));
            }
            // Height scales the shading slope of the depth-derived normal (the
            // shared amplitude contract) and Intensity scales the reconstructed
            // slope exactly like the color path's gradient-to-normal gain -
            // the same lerp(0.6, 1.4) mapping, 1.0x at the 0.5 reference, so
            // the shipped default renders bit-identically while the shared
            // Intensity control shapes the depth path like every sibling. The
            // proxy depth itself is real scene geometry - the gains apply to
            // the reconstructed surface slope only, exactly like a material
            // height-scale on a normal map.
            nLit = EFX_SafeNormalize(float3(nLit.xy * EFX_Relief_HeightGain() * lerp(0.6, 1.4, EFX_Relief_Intensity), nLit.z));
        }
        else
        {
            // Color path (selector 0, and selector 1 without usable depth):
            // the gradient-to-normal gain and flat-area protection resolve
            // here (they are color-path-only controls).
            float gradientScale = 32.0 * lerp(0.6, 1.4, EFX_Relief_Intensity);
            float flatWeight = lerp(4.0, 20.0, EFX_Relief_Contrast);
            float2 colorGradient = EFX_Relief_ColorGradient(uv, px, depthState.usable, flatWeight, gradientScale, nd1);
            if (quality >= 2)
            {
                // Detail 0 seeds the blend with the narrow gradient (weight-0
                // lerp identity) so the wide evaluation folds out entirely.
                float2 wideGradient = colorGradient;
                if (EFX_Relief_Detail > 0.0)
                    wideGradient = EFX_Relief_ColorGradient(uv, px * 2.0, depthState.usable, flatWeight, gradientScale, nd2);
                colorGradient = lerp(colorGradient, wideGradient, EFX_Relief_Detail * 0.5);
            }
            // Height scales the luma-heightfield slope before the normal
            // reconstruction (the shared amplitude contract; 1.0x at the 0.5
            // reference keeps the default response bit-identical).
            colorGradient *= EFX_Relief_HeightGain();
            nLit = EFX_SafeNormalize(float3(-colorGradient, 1.0));
        }
        // Light direction: the shipped default rotated by the Lighting

        // so the Strength-0 bypass and the non-Lambert modes (smart emboss,
        // directional emboss, parallax) never pay the rotation
        // trig + normalize.
        float3 lightDir = EFX_SafeNormalize(float3(EFX_Relief_LightDir(), EFX_Relief_LightElevation));
        float diffuse = saturate(dot(nLit, lightDir));
        // Strength scales the Lambert deviation around the untouched image
        // (1.0): 0 leaves the image exactly untouched - the shared contract

        // lerp(0.65, 1.25, 0) = 0.65 and darkened the whole frame at Strength

        // Contrast scales the shading range itself: the shipped
        // 0.65..1.25 sweep at the 0.5 reference (bit-identical), compressed
        // toward 0.8..1.1 at 0 (gentler relief) and expanded to 0.5..1.4 at 1
        // (dramatic relief) - the contrast-adaptivity convention the
        // directional emboss applies to its response.
        float shadeLow = lerp(0.8, 0.5, EFX_Relief_Contrast);
        float shadeHigh = lerp(1.1, 1.4, EFX_Relief_Contrast);
        rawRGB = src.rgb * (1.0 + (lerp(shadeLow, shadeHigh, diffuse) - 1.0) * EFX_Relief_Strength);
        diagnostic = nLit * 0.5 + 0.5;
    }
    else if (reliefResponse && EFX_Relief_Implementation == 2)
    {
        // Directional Emboss: second-difference emboss steered by the light
        // direction (the studied angular-emboss methodology; the Lighting
        // Angle rotates the direction), supersampled
        // along the direction by quality, with a bright-flank guard, the

        // the shared +/- contrast halo guard. Shared-contract responses:
        // Relief Scale and Radius scale the tap spacing (px carries Scale;
        // Radius multiplies the offsets), Contrast compresses/expands the
        // response (the 0.5 reference is the shipped 1.0x), Intensity
        // applies the direct response scale on top of Strength (1.0x at the
        // 0.5 reference, 0.25x-1.75x across the slider) and floors the
        // bright-flank guard, and Detail scales the centered tap profile's
        // spread (0.5x reach at 0 for fine ridges, 1.5x at 1 for broad relief
        // forms; 1.0x - the shipped footprint - at the 0.5 reference).
        float2 dir = EFX_Relief_LightDirUnit();
        int tapCount = (quality <= 0) ? 2 : ((quality == 1) ? 4 : ((quality == 2) ? 6 : 8));
        float embossSum = 0.0;
        float lumaC = EFX_Luma(src.rgb); // hoisted: invariant across the tap chain
        // Detail-driven profile spread: scales the centered tap offsets so the
        // emboss profile reads finer (0) or broader (1) surface forms without
        // touching the spacing the Scale/Radius controls own.
        const float profileSpread = lerp(0.5, 1.5, EFX_Relief_Detail);
        // Loop-invariant tap geometry, hoisted out of the unrolled chain: the
        // centered-spread shift and the full per-tap step are the same for every
        // iteration, and the hoisted products keep the exact left-to-right

        // so every offset is bit-identical while the per-iteration work drops to
        // one scalar multiply + one vector multiply.
        const float centerShift = (float(tapCount) - 1.0) * 0.5;
        const float2 dirStep = dir * px * EFX_Relief_Radius * profileSpread;
        // Static-bound [unroll] with a positive tail guard: fxc fails an
        // [unroll] loop whose 'continue' path reassigns the induction variable
        // (runtime X3511), so the tail is predicated instead of skipped.
        // The +-offset pairs mirror each other: for every t in the upper half
        // fi is the negation of the lower half's fi, so the same two texels
        // were fetched twice (4/8/12/16 fetches for 2/4/6/8 unique positions).
        // Half the loop covers every position once and counts each pair twice.
        [unroll]
        for (int t = 0; t < 4; ++t)
        {
            if (float(t) < float(tapCount) * 0.5)
            {
                float fi = float(t) - centerShift; // centered spread (the negative half)
                float2 offset = dirStep * fi;
                float l1 = EFX_Luma(EFX_SampleColor(uv - offset).rgb);
                float l3 = EFX_Luma(EFX_SampleColor(uv + offset).rgb);
                embossSum += 2.0 * (2.0 * lumaC - l1 - l3);
            }
        }
        // The response factors associate as (base x contrast-curve) x Strength
        // x the Intensity response scale so the same embossBase feeds the
        // unit-strength diagnostic below.
        // The response is single-polarity by construction: max(0, .) keeps
        // only positive second differences (convex ridge evidence), so the
        // emboss darkens ridged peaks and never brightens local minima - the
        // Height-driven pedestal below is the implementation's only
        // brightening term (documented one-sided character).
        float embossBase = max(0.0, embossSum / float(tapCount)) * lerp(0.5, 1.5, EFX_Relief_Contrast);
        // Intensity: the direct response scale (1.0x at the 0.5 reference,
        // 0.25x at 0 to 1.75x at 1) applied on top of Strength.
        float emboss = embossBase * EFX_Relief_Strength * lerp(0.25, 1.75, EFX_Relief_Intensity);
        // Bright-flank guard: attenuate on bright pixels (the studied
        // luminance^2 guard, floored by Intensity).
        float guard = saturate(lumaC * lumaC) * lerp(0.6, 1.0, EFX_Relief_Intensity);

        // Height-driven pedestal (linear in Height, identity at the 0.5 default;

        // was too weak; clamped to 0 below 0.33 so Height 0 still removes the
        // pedestal). Stays linear-in-Height per the documented contract.
        float pedestal = (lumaC - 0.5) * EFX_Relief_Strength * max(0.0, 3.0 * EFX_Relief_Height - 1.0);
        float3 embossed = src.rgb - (emboss * (1.0 - guard)).xxx + pedestal.xxx;
        rawRGB = EFX_Relief_HaloGuard(embossed, src.rgb);
        // Debug view 6 shows the emboss response at unit strength (the
        // always-live diagnostic policy the bypass comment above promises;
        // the strength-scaled form read black at Strength 0).
        diagnostic = saturate(embossBase * 4.0).xxx;
    }
    else if (reliefResponse && EFX_Relief_Implementation == 3)
    {
        // Smart Emboss (Contrast-Weighted): three center-symmetric differences on
        // the color, each weighted per channel by its own local contrast, summed
        // back onto the center, clamped to the +/- contrast halo guard, then mixed
        // by strength. Polarity follows the studied emboss convention (pressed in
        // along the bright diagonal). Radius scales the tap offsets, Intensity
        // sets the weighting floor, Contrast sharpens the weight response, and a
        // far diagonal pair joins at Quality weighted by Detail.
        float2 o = px * EFX_Relief_Radius;
        float3 c00 = EFX_SampleColor(uv - o).rgb;
        float3 c10 = EFX_SampleColor(uv - float2(0.0, o.y)).rgb;
        float3 c01 = EFX_SampleColor(uv - float2(o.x, 0.0)).rgb;
        float3 c21 = EFX_SampleColor(uv + float2(o.x, 0.0)).rgb;
        float3 c12 = EFX_SampleColor(uv + float2(0.0, o.y)).rgb;
        float3 c22 = EFX_SampleColor(uv + o).rgb;
        // Smart-emboss weight floor: identity at the 0.5 Intensity default
        // (0.3); widened range 0.58..0.02 for a stronger Intensity response (the

        float weightFloor = max(0.02, 0.3 + (0.5 - EFX_Relief_Intensity) * 0.56);
        float weightGain = lerp(0.75, 3.75, EFX_Relief_Contrast);

        // Contrast: the weighted-tap engagement sweeps 0.2..1.0 with the
        // shared contrast-adaptivity control, 0.6 at the 0.5 reference
        // (a 20% reduction from the shipped 0.75 default).
        float smartWeight = lerp(0.2, 1.0, EFX_Relief_Contrast);
        // Weight-ratio contract: the +0.25 term keeps the denominator strictly
        // positive for every in-contract [0,1] color (>= 0.25). Extended-range
        // back buffers can present deeply negative tap pairs (both taps at
        // exactly -0.125 make the ratio 0/0), so every ratio denominator is
        // guarded with max(., EFX_EPSILON) (the near pairs and the
        // far pair alike) - on spec-undefined backends where
        // saturate(NaN) = NaN the unguarded form would propagate NaN through
        // embossDelta into the framebuffer.
        float3 w00 = lerp(float3(1.0, 1.0, 1.0), weightGain * saturate(abs(c00 - c22) / max(c00 + c22 + 0.25, EFX_EPSILON)) + weightFloor, smartWeight);
        float3 w01 = lerp(float3(1.0, 1.0, 1.0), weightGain * saturate(abs(c01 - c21) / max(c01 + c21 + 0.25, EFX_EPSILON)) + weightFloor, smartWeight);
        float3 w10 = lerp(float3(1.0, 1.0, 1.0), weightGain * saturate(abs(c10 - c12) / max(c10 + c12 + 0.25, EFX_EPSILON)) + weightFloor, smartWeight);
        float3 embossDelta = w00 * (c00 - c22) + w01 * (c01 - c21) + w10 * (c10 - c12);
        if (quality >= 2)
        {
            // Far diagonal pair at Quality: broadens the emboss support,
            // weighted by the shared Detail control. Detail 0 folds the pair
            // out entirely (its blend weight is exactly 0, so the delta
            // contribution is zero - the two wide fetches are saved).
            if (EFX_Relief_Detail > 0.0)
            {
                float3 f00 = EFX_SampleColor(uv - o * 2.0).rgb;
                float3 f22 = EFX_SampleColor(uv + o * 2.0).rgb;
                float3 wf = lerp(float3(1.0, 1.0, 1.0), weightGain * saturate(abs(f00 - f22) / max(f00 + f22 + 0.25, EFX_EPSILON)) + weightFloor, smartWeight);
                embossDelta += wf * (f00 - f22) * EFX_Relief_Detail * 0.5;
            }
        }
        // Height scales the emboss response amplitude (the shared amplitude
        // contract): the weighted heightfield differences are proportional to
        // the implied surface height, so the gain applies to the whole delta;
        // 1.0x at the 0.5 reference keeps the default response.
        float3 summed = src.rgb - embossDelta * EFX_Relief_HeightGain();
        rawRGB = lerp(src.rgb, EFX_Relief_HaloGuard(summed, src.rgb), saturate(EFX_Relief_Strength));
        diagnostic = saturate(abs(summed - src.rgb) * 4.0).xxx;
    }
    else if (reliefResponse && EFX_Relief_Implementation == 4)
    {
        // Parallax Height Relief: treat the luma as a heightfield and
        // displace the sample UV along the light direction with
        // occlusion-weighted steep-parallax stepping (a screen-space parallax
        // approximation — height from color, not a material height map, and
        // not true POM). Quality scales the step count (4/8/12/16); the
        // intersection refinement between the two straddling steps runs at
        // EVERY tier (the state-of-the-art POM binary-search refinement,

        // sub-step-accurate contact point is reachable at every quality;
        // the tiers keep their distinction through the step base - Ultra's
        // denser 16-step base yields the finer sub-step accuracy). Contrast
        // conditions the heightfield, Intensity shapes its response, Relief
        // Scale x Radius x Height sets the maximum displacement (Relief Scale
        // joins the reach so the shared spacing control reads broader surface
        // forms here too; 1.0 = the shipped reach). The

        // (0.35 px at the shipped defaults, visually invisible) to a
        // meaningful 0..24 px Height mapping at Radius 1 (capped at 32 px).
        // Two additional response shapings make the approximation read as
        // relief instead of a directional smear: light-facing slope
        // micro-shading at the displaced position (the heightfield's own
        // Lambert term - two extra taps, exactly neutral on flat fields) and
        // displacement-fade compositing (the displaced sample blends in by
        // the resolved displacement, so flat heightfields keep their original
        // texel instead of a one-step-shifted neighbor).
        float contrastGain = lerp(0.4, 1.6, EFX_Relief_Contrast);
        float heightGamma = lerp(1.5, 0.5, EFX_Relief_Intensity);
        float height0 = EFX_Relief_ParallaxHeightFromLuma(EFX_Luma(src.rgb), contrastGain, heightGamma); // the center texel the body already holds
        float2 dir = EFX_Relief_LightDirUnit();
        // EFX_Relief_Strength has ui_min = 0.0, so min(Strength, 1.0) is already
        // in [0, 1]; the outer saturate() was redundant (idempotent on a value
        // already in [0, 1]).
        float maxDisp = min(EFX_Relief_Scale * EFX_Relief_Radius * (EFX_Relief_Height * 24.0), 32.0) * min(EFX_Relief_Strength, 1.0);
        float2 delta = -dir * maxDisp * ReShade::PixelSize; // total UV displacement
        int steps = (quality <= 0) ? 4 : ((quality == 1) ? 8 : ((quality == 2) ? 12 : 16));
        float tHit = 0.0;
        // Height-space occlusion test: the ray descends from the entry surface
        // height (height0 at t=0, shrinking as height0 * (1 - t)); a tap is an
        // occluder exactly when its own surface height reaches the ray, i.e.
        // diff = tapHeight - rayHeight >= 0. The seed is the exact t=0
        // difference: at the center tap the surface height IS height0, so the

        // the ray HEIGHT against the tap DEPTH (1 - tapHeight) - two opposite
        // spaces - so it required height0*(1-t) + tapHeight >= 1 instead of
        // height0*(1-t) <= tapHeight: genuine occluders darker than that bound
        // were never hit and bright flat areas sheared by a full step while
        // dark ones stayed put.)
        float prevDiff = 0.0;
        float currDiff = prevDiff;
        bool hit = false;
        // [loop] with an early-out hit break: the branch is coherent (the
        // whole ray terminates together on flat heightfields) and is the
        // point of the occlusion-weighted stepping - unrolling all steps
        // would evaluate the full march for every pixel. The analyzer's
        // PERF-BRANCH-IN-LOOP note is accepted for the same reason.
        [loop]
        for (int i = 1; i <= steps; ++i)
        {
            float t = (float)i / (float)steps;
            float tapHeight = EFX_Relief_ParallaxHeight(uv + delta * t, contrastGain, heightGamma);
            // Occluded where the descending ray drops to/below the tapped
            // surface height (both quantities in height space).
            currDiff = tapHeight - height0 * (1.0 - t);
            if (currDiff >= 0.0)
            {
                tHit = t;
                hit = true;
                break;
            }
            prevDiff = currDiff;
        }
        float tParallax = 0.0;
        if (hit)
        {
            // Intersection refinement (POM-style): interpolate between the
            // straddling steps for a sub-step-accurate contact point. The
            // zero crossing lies between prevDiff (previous step) and currDiff
            // (hit step), so denom = currDiff - prevDiff is positive and
            // currDiff/denom lies in [0,1]; the initialized prevDiff = 0
            // covers first-step hits (their crossing resolves back to t = 0,
            // which is what keeps flat heightfields displacement-free at

            // left the Performance/Balanced rays resolving a flat field at
            // its first step boundary, shearing every flat region by one
            // step at those tiers). The refinement is ~5 ALU - the marching
            // ladder (4/8/12/16 steps) remains the tiers' real cost/fidelity

            // sign, so saturate() zeroed the fraction and the refinement
            // never left the step boundary at any setting.)
            // The prevDiff <= 0.0 predicate is invariantly true on every hit
            // (prevDiff is only assigned from steps that failed currDiff >= 0,
            // or stays at the 0.0 seed) - it documents the straddle contract
            // rather than filtering a real case; keep it in sync with the loop
            // if the hit condition is ever relaxed.
            if (prevDiff <= 0.0)
            {
                float denom = currDiff - prevDiff;
                // Degenerate zero-width straddle (diff identical on both
                // steps, e.g. the ray grazing a perfectly flat field): the
                // crossing lies at or before the previous step, so the
                // previous step position is used - for first-step hits that
                // is exactly t = 0, matching the refined result of every
                // non-degenerate flat field.
                tParallax = (denom > EFX_EPSILON)
                    ? tHit - (1.0 / float(steps)) * saturate(currDiff / denom)
                    : tHit - (1.0 / float(steps));
            }
            else
            {
                tParallax = tHit;
            }
        }
        // A resolved displacement of exactly 0 (flat heightfields, refined
        // first-step hits, Height 0, Strength 0 under the diagnostic view)
        // samples the center texel the body already holds.
        float2 uvD = uv + delta * tParallax;
        float3 displaced = (tParallax == 0.0) ? src.rgb : EFX_SampleColor(uvD).rgb;
        // Light-facing slope micro-shading: two taps one spacing step either
        // side of the displaced position along the light direction; slopes
        // rising toward the light brighten and slopes falling away darken -
        // the heightfield's own Lambert response, which is what makes the
        // displaced texel read as a lit surface instead of a smear. Detail
        // scales the shading gain (finer micro-shading at 0, stronger at 1;
        // the 0.5 reference is the shipped balance) and Strength gates it.
        // Exactly 1.0 on flat fields (equal taps), so uniform areas are never
        // tinted; clamped to [0.25, 1.75] so extended-range luma cannot
        // overdrive the shading.
        float hToward = EFX_Luma(EFX_SampleColor(uvD + dir * px).rgb);
        float hAway = EFX_Luma(EFX_SampleColor(uvD - dir * px).rgb);
        float slopeShade = clamp(1.0 + (hToward - hAway) * lerp(1.0, 4.0, EFX_Relief_Detail) * saturate(EFX_Relief_Strength), 0.25, 1.75);
        // Displacement-fade compositing: the displaced sample blends in by
        // the resolved displacement (tParallax is the march FRACTION in
        // [0, 1], so x2 reaches full strength at half the march and near-flat
        // heightfields keep their original texel), smoothing the step-


        // composite: it saturated at 2/steps (0.5 / 0.25 / 0.167 / 0.125 at
        // 4 / 8 / 12 / 16 steps), so the same heightfield hit at t = 0.2
        // replaced 40% of the texel at Performance and 100% at Ultra - the
        // fade is now tier-invariant.
        float fade = saturate(tParallax * 2.0);
        rawRGB = lerp(src.rgb, displaced * slopeShade, fade);
        diagnostic = height0.xxx;
    }
    float4 raw = float4(rawRGB, src.a);
    // Full-screen pass: region is the shared depth-range gate (presence 1.0),
    // collapsing to full screen when no usable game depth buffer is available —
    // the implementations keep their own depth fallbacks (the color heightfield)
    // independent of the region gate.
    float region = EFX_Kernel_DepthGateD(gateDepth, depthState, 1.0);
    // The grain presence rides the Strength gate (the shared Strength-0 neutral
    // contract Clarity's bypass documents): at Strength 0 the effect has no
    // active regions, so the LOCAL grain layer is inert exactly like the
    // response itself (the framework's global full-screen grain pass still
    // covers the frame when the override is off).
    float3 grainDelta = EFX_Kernel_FilmGrainDelta(EFX_Relief_OverrideGrain, grainState, pos.xy, raw.rgb, (EFX_Relief_Strength > 0.0) ? 1.0 : 0.0, EFX_Relief_Timer * 0.001, debugMode);
    float4 finalColor = EFX_CompositeMasked(src, raw, blendMode, opacity, region, grainDelta);
    // Shared Debanding & Dithering stage: debanding first, dithering last.
    // The effect-specific diagnostic 6 bypasses it (its content never reaches
    // the composite - EFX_DebugOutput renders the diagnostic slot there), the
    // documented exemption policy the depth-of-field and bloom composites use.
    if (debugMode != 6)
        {

            // Strength-0/debug-6 bypass above already returned, and view 6
            // never reaches the DD stage.)
            if (EFX_Relief_OverrideDD)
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
    float3 fallbackDiagnostic = (EFX_Relief_Implementation == 1 && !depthState.usable) ? float3(1.0, 0.0, 1.0) : diagnostic;
    return EFX_DebugOutput(src, raw, finalColor, debugMode, fallbackDiagnostic, uv, EFX_FWActive,
                           depthState.layer, depthState.nearBound, depthState.farBound,
                           depthState.cull, depthState.usable);
}
technique EchelonFX_Relief <
    enabled = false;
    ui_label = "EchelonFX | Relief";
    ui_tooltip =
        "********************************************************\n"
        "*                                                      *\n"
        "*                  EchelonFX | Relief                  *\n"
        "*                                                      *\n"
        "********************************************************\n"
        "\n"
        "Screen-space relief shading that reconstructs surface\n"
        "micro-relief from color or the depth buffer.\n"
        "\n"
        "Color-Derived Relief: edge-aware\n"
        "  color-heightfield relief\n"
        "Depth-Gradient Relief: relief through a planar\n"
        "  view proxy; needs valid game depth\n"
        "Directional Emboss: light-direction-steered\n"
        "  second-difference emboss, optional pedestal\n"
        "Smart Emboss (Contrast-Weighted): per-channel\n"
        "  local-contrast-weighted emboss\n"
        "Parallax Height Relief: luma-heightfield\n"
        "  displacement, occlusion-weighted stepping\n"
        "\n"
        "Depth paths use a planar screen-space proxy.\n"
        "Without a usable depth buffer the depth-gradient\n"
        "path falls back to the color field. Not geometry\n"
        "or material bump mapping.\n"
        "\n"
        "********************************************************\n"
        "";
    ui_category_order = "Relief\0Blending\0Film Grain\0Depth Buffer\0Debanding & Dithering\0Debug\0";
>
{
    pass Relief { VertexShader=PostProcessVS; PixelShader=EFX_Relief_Pixel; }
}
