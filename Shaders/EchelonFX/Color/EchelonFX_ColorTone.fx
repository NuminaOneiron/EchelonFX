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

EchelonFX | Color Tone

Shapes tone and color with selectable tone-mapping, analytical grading, Film
Look, and 3D LUT stages.

===============================================================================*/

#include "../Core/EchelonFX_Kernel.fxh"
#include "../Core/EchelonFX_LinearHDR.fxh"
#include "../Core/EchelonFX_Compositing.fxh"
#include "../Core/EchelonFX_FilmGrain.fxh"

// LUT profiles and their quality tiers are supplied by the EchelonFX
// catalog. Built-in profiles keep stable selection indices; custom profiles
// append after them. Each profile can expose multiple cube-size tiers.
//
// The default storage uses RGBA8 slice-grid panels. Defining
// EFX_LUT_DIRECT_CUBE=1 enables direct RGBA32F cube sampling (higher precision
// at roughly four times the LUT texture memory; unavailable on D3D9). The
// atlas path remains available when the direct source is compiled in.
#ifndef EFX_LUT_DIRECT_CUBE
#define EFX_LUT_DIRECT_CUBE 0
#endif
#include "../Catalogs/EchelonFX_LUTCatalog.fxh"

// Per-effect runtime source uniforms (the suite-wide frame-sources contract:
// each effect declares its own hidden source uniforms - ReShade merges nothing;
// bufready_depth is silently dropped on ReShade 5.0+, so EFX_ColorTone_DepthAvailable is
// only the 4.x framework-off fallback - the live depth-presence verdict comes
// from the framework control texture).
uniform float EFX_ColorTone_Timer < source = "timer"; hidden = true; >;
uniform int   EFX_ColorTone_FrameCount < source = "framecount"; hidden = true; >;
uniform bool  EFX_ColorTone_DepthAvailable < source = "bufready_depth"; hidden = true; >;
// ---------------------------------------------------------------------------
// "Color Tone" group - the effect's primary group. Implementation first,
// Quality second (with the trailing Global entry resolving through the
// shared framework quality level).
// ---------------------------------------------------------------------------
uniform int EFX_ColorTone_Implementation < ui_category = "Color Tone"; ui_label = "Implementation"; ui_type = "combo"; ui_items = "Off\0LUT-Only\0Custom Pipeline\0"; ui_tooltip =
        "Selects the color-processing path in increasing processing\n"
        "scope: Off bypasses tone mapping, grading, and LUT sampling;\n"
        "LUT-Only applies the dedicated Film Look and selected 3D LUT;\n"
        "Custom Pipeline runs tone mapping, optional color grading,\n"
        "Film Look, and the general LUT stage.\n"
        "LUT paths add texture fetches. Quality changes catalog\n"
        "resolution and interpolation, not the analytic stages.";  ui_category_closed = 1;> = 0;

// Translate the ranked UI selection to the pre-existing shader implementation ID.
int EFX_ColorTone_Implementation_Stable()
{
    const int selected = EFX_ColorTone_Implementation;
    switch (selected)
    {
        case 0: return 0;
        case 1: return 2;
        case 2: return 1;
        default: return selected;
    }
}
#define EFX_ColorTone_Implementation EFX_ColorTone_Implementation_Stable()

uniform int EFX_ColorTone_Quality < ui_category = "Color Tone"; ui_label = "Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip =
        "Controls LUT sampling quality. Higher tiers select larger\n"
        "catalog entries where available; analytic stages are\n"
        "unchanged. Global follows Framework Quality.\n"
        ""; > = 1;





// ---------------------------------------------------------------------------
// "LUTs" group - the independent 3D LUT stage and the film-look LUT atlas.
// The film-look controls have their own subgroup; their transform is an
// independent LUT stage after optional analytical grading and before
// gamut compression (when active) and the general LUT stage.
// ---------------------------------------------------------------------------
uniform int EFX_ColorTone_LUTProfile < ui_category = "LUTs"; ui_label = "LUT Selection"; ui_type = "combo"; ui_items = EFX_CATALOG_LUT_ITEMS; ui_tooltip =
        "3D LUT applied after optional grading and Film Look. Off\n"
        "(the initial selection) bypasses the whole stage: no LUT\n"
        "fetch, no domain handling, no interpolation and no\n"
        "strength mix run.\n"
        "";  ui_category_closed = 1;> = 0;
uniform float EFX_ColorTone_LUTStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "LUTs"; ui_label = "LUT Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Mix of the selected LUT into the processed image.\n"
        ""; > = 0.6;
uniform int EFX_ColorTone_LUTDomain < ui_category = "LUTs"; ui_label = "LUT Domain Handling"; ui_type = "combo"; ui_items = "Clamp to domain\0Fade outside domain\0Extrapolate beyond domain\0"; ui_tooltip =
        "How input outside the catalog domain (an LUT describes an\n"
        "SDR cube, while the upstream HDR reconstruction can leave\n"
        "values above white) is treated. Clamp to domain (the\n"
        "default): out-of-range energy collapses into the cube\n"
        "boundary.\n"
        ""; > = 0;
uniform float EFX_ColorTone_LUTReferenceWhite < __UNIFORM_SLIDER_FLOAT1 ui_category = "LUTs"; ui_label = "LUT Reference White"; ui_min = 0.25; ui_max = 8.0; ui_step = 0.05; ui_tooltip =
        "Scene-referred white the LUT input is anchored at:\n"
        "1.0 (the default) maps display white to the cube's top\n"
        "corner, exactly the existing behavior; higher values\n"
        "let above-white HDR content use the LUT's full tonal\n"
        "range instead of clamping into its edge, so the grade\n"
        "keeps shaping highlight headroom. The domain handling\n"
        "modes key on the same anchor.\n"
        ""; > = 1.0;
uniform int EFX_ColorTone_LUTInterpolation < ui_category = "LUTs"; ui_label = "LUT Interpolation Quality"; ui_type = "combo"; ui_items = "Match quality tier\0Force linear (trilinear)\0Force point (nearest)\0Sharpened (trilinear + nearest)\0"; ui_tooltip =
        "Match quality uses point sampling at Performance and\n"
        "trilinear sampling above it. Force Linear or Point overrides\n"
        "that choice. Sharpened blends trilinear with a nearest-\n"
        "voxel lookup and raises Performance to Balanced.\n"
        ""; > = 0;
#if EFX_CATALOG_LUT_DIRECT_AVAILABLE
uniform int EFX_ColorTone_LUTSource < ui_category = "LUTs"; ui_label = "LUT Source"; ui_type = "combo"; ui_items = "Atlas panels (RGBA8)\0Direct cube (RGBA32F)\0"; ui_tooltip =
        "Storage of the LUT catalog. Atlas panels (default): the\n"
        "generated RGBA8 slice-grid panels in\n"
        "Textures/EchelonFX/LUTs - 8-bit data, universally\n"
        "bilinear-filterable on every backend, lowest VRAM.\n"
        ""; > = 0;
#endif

uniform int EFX_ColorTone_FilmLookHeader < ui_type = "radio"; ui_category = "LUTs"; ui_label = " "; ui_text = "\nLUTs : Film Look"; ui_tooltip =
        "Section label only. The controls below select a film-stock\n"
        "emulation from the dedicated LUT atlas. The look is an\n"
        "independent LUT stage after optional analytical grading\n"
        "and before gamut compression (when active) and the\n"
        "general LUT stage in both active pipeline modes.\n"
        ""; > = 0;
uniform int EFX_ColorTone_FilmLook < ui_category = "LUTs"; ui_label = "Film Look"; ui_type = "combo"; ui_items = "Off\0Agfa Precisa 100\0Agfa Ultra Color 100\0Agfa Vista 200\0Fuji 160C\0Fuji 3510 Print\0Fuji 400H\0Fuji 800Z\0Fuji Astia 100F\0Fuji FP 100C\0Fuji Provia 100F\0Fuji Provia 400F\0Fuji Provia 400X\0Fuji Sensia 100\0Fuji Superia 1600\0Fuji Superia 400\0Fuji Superia 800\0Fuji Superia HG 1600\0Fuji Superia Reala 100\0Fuji Superia X-Tra 800\0Fuji Velvia 100\0Fuji Velvia 50\0Fuji X-Trans III Astia\0Fuji X-Trans III Classic Chrome\0Fuji X-Trans III Pro Neg Hi\0Fuji X-Trans III Pro Neg Std\0Fuji X-Trans III Provia\0Fuji X-Trans III Sepia\0Fuji X-Trans III Velvia\0Kodak Ektachrome 100VS\0Kodak 2383 Print\0Kodak 2393 Print\0Kodak E-100 GX Ektachrome 100\0Kodak Ektar 100\0Kodak Elite 100 Xpro\0Kodak Elite Chrome 200\0Kodak Elite Chrome 400\0Kodak Elite Color 200\0Kodak Elite Color 400\0Kodak Kodachrome 200\0Kodak Kodachrome 25\0Kodak Kodachrome 64\0Kodak Portra 160\0Kodak Portra 400\0Kodak Portra 800\0Lomography Redscale 100\0Lomography X-Pro Slide 200\0Polaroid 669\0Polaroid 690\0Polaroid PX-680\0Polaroid PX-70\0Polaroid Polachrome\0Polaroid Time Zero Expired\0"; ui_tooltip =
        "Creative film grades: 52 film-stock emulation looks baked\n"
        "from .cube 3D LUTs into one packed panel atlas and sampled\n"
        "trilinearly in the display-referred domain, selected by\n"
        "this combo, weighted by Film Look Strength and reported by\n"
        "the Film-Look Contribution debug view. Runs in both LUT-Only\n"
        "and Custom Pipeline, independently of Enable Color Grading;\n"
        "Implementation Off bypasses all processing stages.\n"
        ""; > = 0;

uniform float EFX_ColorTone_FilmLookStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "LUTs"; ui_label = "Film Look Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Mix of the selected film-look LUT grade into the image; 0\n"
        "bypasses the look. Active in LUT-Only and Custom Pipeline,\n"
        "independently of Enable Color Grading.\n"
        ""; > = 0.75;

// ---------------------------------------------------------------------------
// "Tone Mapping" group - the tone mapping stage. Applied first in the
// processing order. The "Off" operator (the initial selection) bypasses the
// whole stage - no operator curve, no black remap, no middle-gray key, no
// roll-off, no strength mix and no highlight desaturation - at zero cost.
// The operators are analytic curves: they have no quality-dependent path
// (identical output at every quality tier, documented).
//
// Tone Mapping keeps its implementation and common response controls in the
// parent group. Operator-specific parameters are separated into the
// Parametric Filmic and Piecewise Filmic subgroups.
uniform int EFX_ColorTone_TMOperator < ui_category = "Tone Mapping"; ui_label = "Implementation"; ui_type = "combo"; ui_items = "Off\0Reinhard\0Extended Reinhard\0Filmic Shoulder\0ACES-Fit Approximation\0Parametric Filmic\0AgX (Base)\0Piecewise Filmic\0Khronos PBR Neutral\0"; ui_tooltip =
        "Tone-mapping operator, ordered from simple rational\n"
        "compression (Reinhard and Extended Reinhard), through\n"
        "filmic and fitted curves (Filmic Shoulder and ACES-Fit),\n"
        "then parameterized/advanced filmic operators (Parametric\n"
        "Filmic, AgX Base, Piecewise Filmic) and the color-preserving\n"
        "Khronos PBR Neutral curve. Off bypasses the stage.\n"
        "SDR tone-mapping uses gamma-2.2 unless Exact sRGB Transfer\n"
        "is enabled. Oklab/Lab keep exact SDR transfer. PQ/HLG remain\n"
        "encoded; tone curves receive encoded data, while AgX assumes\n"
        "linear sRGB.\n"
        "\n"
        "";  ui_category_closed = 1;> = 0;

// Translate the ranked UI selection to the pre-existing shader implementation ID.
int EFX_ColorTone_TMOperator_Stable()
{
    const int selected = EFX_ColorTone_TMOperator;
    switch (selected)
    {
        case 0: return 0;
        case 1: return 2;
        case 2: return 3;
        case 3: return 1;
        case 4: return 4;
        case 5: return 5;
        case 6: return 6;
        case 7: return 7;
        case 8: return 8;
        default: return selected;
    }
}
#define EFX_ColorTone_TMOperator EFX_ColorTone_TMOperator_Stable()

uniform float EFX_ColorTone_TMStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Tone Mapping"; ui_label = "Tone-Mapping Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Mix between the stage input and the operator output. 0\n"
        "bypasses the tone-mapping stage entirely - no operator\n"
        "curve, no black-level remap, no middle-gray key, no\n"
        "highlight roll-off and no highlight desaturation.\n"
        ""; > = 1.0;
uniform float EFX_ColorTone_WhitePoint < __UNIFORM_SLIDER_FLOAT1 ui_category = "Tone Mapping"; ui_label = "White Point"; ui_min = 0.5; ui_max = 16.0; ui_step = 0.5; ui_tooltip =
        "Sets the input value mapped to white by the tone curve.\n"
        "Higher values extend the linear range; lower values engage\n"
        "highlight roll-off earlier.\n"
        ""; > = 4.0;
uniform float EFX_ColorTone_MiddleGray < __UNIFORM_SLIDER_FLOAT1 ui_category = "Tone Mapping"; ui_label = "Middle Gray"; ui_min = 0.2; ui_max = 0.8; ui_step = 0.01; ui_tooltip =
        "Curve key: the input value anchored at mid-gray output.\n"
        "Lower values re-key the curve brighter (camera-style key).\n"
        "0.5 is neutral.\n"
        ""; > = 0.5;
uniform float EFX_ColorTone_HighlightRollOff < __UNIFORM_SLIDER_FLOAT1 ui_category = "Tone Mapping"; ui_label = "Highlight Roll-Off"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Extra shoulder compression above mid-white: scales the\n"
        "operator output down by up to 25%% at display white for all\n"
        "operators. 0 keeps the operator curve untouched.\n"
        ""; > = 0.0;
uniform float EFX_ColorTone_BlackLevel < __UNIFORM_SLIDER_FLOAT1 ui_category = "Tone Mapping"; ui_label = "Black Level"; ui_min = 0.0; ui_max = 0.25; ui_step = 0.005; ui_tooltip =
        "Input floor remap ahead of every operator: values at or\n"
        "below the level map to black, the rest rescales into the\n"
        "remaining range. 0 is neutral.\n"
        ""; > = 0.0;
uniform float EFX_ColorTone_HighlightDesaturation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Tone Mapping"; ui_label = "Highlight Desaturation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Pulls near-white highlight pixels toward neutral gray\n"
        "after the tone curve to tame colored clipping; the effect\n"
        "ramps in above roughly half luma.\n"
        ""; > = 0.0;

uniform bool EFX_ColorTone_ExactSRGB < ui_category = "Tone Mapping"; ui_label = "Exact sRGB Transfer"; ui_tooltip =
        "Use piecewise sRGB for SDR tone mapping. Off preserves the\n"
        "gamma-2.2 approximation. scRGB stays linear; PQ/HLG remain\n"
        "encoded and are not decoded by this option. Oklab/Lab keep\n"
        "their existing exact SDR transfer.\n"
        ""; > = false;

float3 EFX_ColorTone_ToLinearHDR(float3 c)
{
#if EFX_BUFFER_IS_HDR
    return EFX_ToLinearHDR(c);
#else
    return EFX_ColorTone_ExactSRGB ? EFX_ToLinearHDRExactSRGB(c) : EFX_ToLinearHDR(c);
#endif
}
float3 EFX_ColorTone_FromLinearHDR(float3 c)
{
#if EFX_BUFFER_IS_HDR
    return EFX_FromLinearHDR(c);
#else
    return EFX_ColorTone_ExactSRGB ? EFX_FromLinearHDRExactSRGB(c) : EFX_FromLinearHDR(c);
#endif
}

uniform int EFX_ColorTone_TMParametricHeader < ui_type = "radio"; ui_category = "Tone Mapping"; ui_label = " "; ui_text = "\nTone Mapping : Parametric Filmic"; ui_tooltip =
        "Section label, not a functional control: the settings\n"
        "below (if any) are specific to the Parametric Filmic\n"
        "tone-mapping operator. This header is inert and has no\n"
        "effect on the image.\n"
        ""; > = 0;
uniform float EFX_ColorTone_ShoulderStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Tone Mapping"; ui_label = "Shoulder Strength"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip =
        "Shoulder aggression of the Parametric Filmic operator\n"
        "(scales its rational shoulder constant). Neutral for the\n"
        "fixed-constant Filmic Shoulder and for Reinhard/Extended\n"
        "Reinhard/ACES-Fit. At the joint minimum with Toe strength\n"
        "the operator renders the neutral Filmic Shoulder curve\n"
        "instead.\n"
        ""; > = 1.0;
uniform float EFX_ColorTone_ToeStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Tone Mapping"; ui_label = "Toe Strength"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip =
        "Toe depth of the Parametric Filmic operator (scales its\n"
        "shadow constant). Neutral for the other operators. At the\n"
        "joint minimum with Shoulder strength the operator renders\n"
        "the neutral Filmic Shoulder curve instead.\n"
        ""; > = 1.0;
uniform float EFX_ColorTone_AdaptiveToe < __UNIFORM_SLIDER_FLOAT1 ui_category = "Tone Mapping"; ui_label = "Adaptive Toe"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Scene-luma-driven toe scaling: deepens the tonemap toe in\n"
        "bright scenes (up to 8x for dramatic shadow crushing) and\n"
        "preserves shadow detail in dark scenes. 0 (the default)\n"
        "keeps the static toe; 1 applies the full scene-adaptive\n"
        "toe scaling.\n"
        ""; > = 0.0;
uniform int EFX_ColorTone_TMPiecewiseHeader < ui_type = "radio"; ui_category = "Tone Mapping"; ui_label = " "; ui_text = "\nTone Mapping : Piecewise Filmic"; ui_tooltip =
        "Section label, not a functional control: the settings\n"
        "below (if any) are specific to the Piecewise Filmic\n"
        "tone-mapping operator. This header is inert and has no\n"
        "effect on the image.\n"
        ""; > = 0;
uniform float EFX_ColorTone_PiecewiseToeStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Tone Mapping"; ui_label = "Piecewise Toe Strength"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip =
        "Piecewise Filmic toe strength: controls the darkness of\n"
        "the toe region. 1 (the default) is linear from 0 to the\n"
        "toe length; values above 1 crush the toe (darker shadows,\n"
        "pow(t, strength)); values below 1 harden the toe toward a\n"
        "step function at the toe length. Only consumed by the\n"
        "Piecewise Filmic operator (index 7).\n"
        ""; > = 1.0;
uniform float EFX_ColorTone_PiecewiseToeLength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Tone Mapping"; ui_label = "Piecewise Toe Length"; ui_min = 0.0; ui_max = 0.5; ui_step = 0.01; ui_tooltip =
        "Piecewise Filmic toe length: how far the toe extends into\n"
        "the midtones (0 = no toe, 0.5 = toe reaches mid-gray).\n"
        "Only consumed by the Piecewise Filmic operator (index 7).\n"
        ""; > = 0.1;
uniform float EFX_ColorTone_PiecewiseShoulderLength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Tone Mapping"; ui_label = "Piecewise Shoulder Length"; ui_min = 0.5; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Piecewise Filmic shoulder length: where the shoulder\n"
        "begins (0.5 = shoulder from mid-gray, 1.0 = shoulder at\n"
        "whitepoint only). Only consumed by the Piecewise Filmic\n"
        "operator (index 7).\n"
        ""; > = 0.8;
uniform float EFX_ColorTone_PiecewiseShoulderStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Tone Mapping"; ui_label = "Piecewise Shoulder Strength"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip =
        "Piecewise Filmic shoulder strength: controls the highlight\n"
        "compression (0 = linear, 1 = standard, 2 = hard shoulder).\n"
        "Only consumed by the Piecewise Filmic operator (index 7).\n"
        ""; > = 1.0;
uniform float EFX_ColorTone_PiecewiseShoulderAngle < __UNIFORM_SLIDER_FLOAT1 ui_category = "Tone Mapping"; ui_label = "Piecewise Shoulder Angle"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Piecewise Filmic shoulder angle: the overshoot past the\n"
        "whitepoint (0 = no overshoot, 1 = maximum overshoot for a\n"
        "soft highlight roll-off). Only consumed by the Piecewise\n"
        "Filmic operator (index 7).\n"
        ""; > = 0.0;

// Color Grading controls are ordered by visual impact: the master switch,
// then global contrast, saturation, gamma, temperature, tint and vibrance.
// Film Look has its own LUTs subgroup and runs after optional analytical
// grading, before gamut compression (when active) and the general LUT.
// Specialized corrections follow in the subgroup order Lift Gamma Gain,
// Split Tone, Lab Shift and Hue Palette.
// Gamut Mapping belongs to Lab Shift and is applied as the final grading step.
// ---------------------------------------------------------------------------
uniform bool EFX_ColorTone_UseColorGrading < ui_category = "Color Grading"; ui_label = "Enable Color Grading"; ui_tooltip =
        "Enables analytical grading in Custom Pipeline. When off,\n"
        "tone mapping and LUT processing can still run; only the\n"
        "color-grading stage is bypassed.\n"
        "";  ui_category_closed = 1;> = false;

uniform float EFX_ColorTone_Contrast < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Contrast"; ui_min = 0.5; ui_max = 2.0; ui_step = 0.05; ui_tooltip =
        "S-curve contrast around the pivot: values above 1 blend\n"
        "toward the canonical smoothstep contrast curve, values\n"
        "below 1 flatten toward the pivot. Applied per channel.\n"
        "Only active while 'Use color grading' is checked.\n"
        ""; > = 1.0;

uniform float EFX_ColorTone_Saturation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Saturation"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip =
        "Mix between the color and its luminance: 0 is monochrome,\n"
        "1 unchanged, 2 doubled saturation.\n"
        ""; > = 1.0;

uniform float EFX_ColorTone_Gamma < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Gamma"; ui_min = 0.5; ui_max = 2.0; ui_step = 0.05; ui_tooltip =
        "Display gamma correction of the graded result; values\n"
        "above 1 brighten the midtones.\n"
        ""; > = 1.0;

uniform float EFX_ColorTone_Temperature < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Color Temperature"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Warm/cool white-balance axis: positive warms (red up, blue\n"
        "down), negative cools. Linear channel-gain approximation\n"
        "of the Kelvin axis - not a full white-point transform.\n"
        ""; > = 0.0;

uniform float EFX_ColorTone_Tint < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Tint"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Green/magenta axis: positive shifts toward green, negative\n"
        "toward magenta.\n"
        ""; > = 0.0;

uniform float EFX_ColorTone_Vibrance < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Vibrance"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Saturation-weighted chroma boost: the less saturated a\n"
        "pixel already is, the more it gains, so already-vivid\n"
        "content is preserved. Negative values desaturate, pulling\n"
        "muted content toward gray first while vivid content stays\n"
        "protected.\n"
        ""; > = 0.0;

uniform float3 EFX_ColorTone_VibranceBalance < ui_category = "Color Grading"; ui_label = "Vibrance Balance"; ui_type = "color"; ui_tooltip =
        "Per-channel weighting of the Vibrance dial (the\n"
        "RGB-balance refinement): neutral white (1,1,1) applies the\n"
        "vibrance mix uniformly; lowering a channel protects that\n"
        "channel's content from the chroma boost - useful for skin\n"
        "tones (lower green/red) or brand colors. Channels are\n"
        "clamped at zero, never inverted.\n"
        ""; > = float3(1.0, 1.0, 1.0);

uniform int EFX_ColorTone_LGGHeader < ui_type = "radio"; ui_category = "Color Grading"; ui_label = " "; ui_text = "\nColor Grading : Lift Gamma Gain"; ui_tooltip =
        "Section label, not a functional control. The settings\n"
        "below configure lift gamma gain.\n"
        ""; > = 0;

uniform float3 EFX_ColorTone_LiftColor < ui_type = "color"; ui_category = "Color Grading"; ui_label = "Lift Color"; ui_tooltip =
        "LiftGammaGain shadow tint: the per-channel RGB color added\n"
        "to the shadows via the ASC-CDL slope-offset-power form.\n"
        "Neutral gray (0.5) at strength 0 leaves the image\n"
        "unchanged.\n"
        ""; > = float3(0.5, 0.5, 0.5);

uniform float3 EFX_ColorTone_GammaColor < ui_type = "color"; ui_category = "Color Grading"; ui_label = "Gamma Color"; ui_tooltip =
        "LiftGammaGain midtone tint: the per-channel RGB gamma\n"
        "shift for the midtones. Neutral gray (0.5) at strength 0\n"
        "leaves the image unchanged.\n"
        ""; > = float3(0.5, 0.5, 0.5);

uniform float3 EFX_ColorTone_GainColor < ui_type = "color"; ui_category = "Color Grading"; ui_label = "Gain Color"; ui_tooltip =
        "LiftGammaGain highlight tint: the per-channel RGB gain for\n"
        "the highlights. Neutral gray (0.5) at strength 0 leaves\n"
        "the image unchanged.\n"
        ""; > = float3(0.5, 0.5, 0.5);

uniform float EFX_ColorTone_LGGStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "LGG Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "LiftGammaGain master strength: 0 (the default) bypasses\n"
        "the LGG stage; 1 applies the full per-channel RGB\n"
        "lift/gamma/gain color grading.\n"
        ""; > = 0.0;

uniform int EFX_ColorTone_SplitToneHeader < ui_type = "radio"; ui_category = "Color Grading"; ui_label = " "; ui_text = "\nColor Grading : Split Tone"; ui_tooltip =
        "Section label, not a functional control. The settings\n"
        "below configure split tone.\n"
        ""; > = 0;

uniform float3 EFX_ColorTone_ShadowColor < ui_category = "Color Grading"; ui_label = "Shadow Color"; ui_type = "color"; ui_tooltip =
        "Multiplicative split-tone color for the shadow band (band\n"
        "weights are smooth luminance windows). Neutral white\n"
        "disables the band.\n"
        ""; > = float3(1.0, 1.0, 1.0);

uniform float EFX_ColorTone_ShadowExposure < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Shadow Exposure"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Exposure offset for the shadow band: brightens or\n"
        "darkens the shadows independently of midtones and\n"
        "highlights. 0 (the default) is neutral.\n"
        ""; > = 0.0;

uniform float EFX_ColorTone_ShadowContrast < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Shadow Contrast"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip =
        "Contrast for the shadow band, applied independently of\n"
        "midtones and highlights. 1.0 (the default) is neutral.\n"
        ""; > = 1.0;

uniform float3 EFX_ColorTone_MidtoneColor < ui_category = "Color Grading"; ui_label = "Midtone Color"; ui_type = "color"; ui_tooltip =
        "Multiplicative split-tone color for the midtone band.\n"
        "Neutral white disables the band.\n"
        ""; > = float3(1.0, 1.0, 1.0);

uniform float EFX_ColorTone_MidtoneExposure < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Midtone Exposure"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Exposure offset for the midtone band, applied\n"
        "independently of shadows and highlights.\n"
        "0 (the default) is neutral.\n"
        ""; > = 0.0;

uniform float EFX_ColorTone_MidtoneContrast < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Midtone Contrast"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip =
        "Contrast for the midtone band, applied independently of\n"
        "shadows and highlights. 1.0 (the default) is neutral.\n"
        ""; > = 1.0;

uniform float3 EFX_ColorTone_HighlightColor < ui_category = "Color Grading"; ui_label = "Highlight Color"; ui_type = "color"; ui_tooltip =
        "Multiplicative split-tone color for the highlight band.\n"
        "Neutral white disables the band.\n"
        ""; > = float3(1.0, 1.0, 1.0);

uniform float EFX_ColorTone_HighlightExposure < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Highlight Exposure"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Exposure offset for the highlight band, applied\n"
        "independently of shadows and midtones.\n"
        "0 (the default) is neutral.\n"
        ""; > = 0.0;

uniform float EFX_ColorTone_HighlightContrast < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Highlight Contrast"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip =
        "Contrast for the highlight band, applied independently\n"
        "of shadows and midtones. 1.0 (the default) is neutral.\n"
        ""; > = 1.0;

uniform float EFX_ColorTone_SplitBalance < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Split-Tone Balance"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Split-tone zone balance: shifts the shadow/highlight zone\n"
        "boundary. Positive values widen the highlight zone (more\n"
        "of the frame gets the highlight tint); negative values\n"
        "widen the shadow zone. 0 (the default) keeps the default\n"
        "zone boundaries.\n"
        ""; > = 0.0;

uniform int EFX_ColorTone_LabShiftHeader < ui_type = "radio"; ui_category = "Color Grading"; ui_label = " "; ui_text = "\nColor Grading : Lab Shift"; ui_tooltip =
        "Section label only. Lab shifts use linear sRGB for SDR\n"
        "buffers and linear scRGB for scRGB buffers. They are\n"
        "skipped on PQ/HLG because this compatibility path does\n"
        "not linearize their encoded Rec.2020 signals.\n"
        ""; > = 0;

uniform float EFX_ColorTone_LabA < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Lab a* (Green-Red)"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.02; ui_tooltip =
        "CIE Lab a* shift: positive moves toward red; negative\n"
        "moves toward green. The transform decodes SDR sRGB to\n"
        "linear light before conversion and preserves linear scRGB.\n"
        "It is bypassed for encoded PQ/HLG inputs in this version.\n"
        "0 is neutral.\n"
        ""; > = 0.0;

uniform float EFX_ColorTone_LabB < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Lab b* (Blue-Yellow)"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.02; ui_tooltip =
        "CIE Lab b* shift: positive moves toward yellow; negative\n"
        "moves toward blue. The transform decodes SDR sRGB to\n"
        "linear light before conversion and preserves linear scRGB.\n"
        "It is bypassed for encoded PQ/HLG inputs in this version.\n"
        "0 is neutral.\n"
        ""; > = 0.0;

uniform float EFX_ColorTone_GamutCompression < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Gamut Mapping"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Luminance-preserving gamut mapping, applied as the final\n"
        "grading operation before the LUT stage: compresses\n"
        "out-of-range chroma toward the luminance axis after\n"
        "grading; 0 lets channels clip independently.\n"
        ""; > = 0.0;

uniform int EFX_ColorTone_HuePaletteHeader < ui_type = "radio"; ui_category = "Color Grading"; ui_label = " "; ui_text = "\nColor Grading : Hue Palette"; ui_tooltip =
        "Section label, not a functional control. The settings\n"
        "below configure hue palette.\n"
        ""; > = 0;

uniform float EFX_ColorTone_HueRedSaturation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Red Saturation"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Hue Palette, red band: shifts the saturation of red-keyed\n"
        "content proportionally (0 neutral, +1 pushes the band\n"
        "toward full saturation, -1 drains it toward gray).\n"
        ""; > = 0.0;

uniform float EFX_ColorTone_HueRedExposure < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Red Exposure"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Hue Palette, red band: exposure gain of red-keyed content\n"
        "in stops (0 neutral, +1 about +2 stops, -1 about -2\n"
        "stops).\n"
        ""; > = 0.0;

uniform float EFX_ColorTone_HueOrangeSaturation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Orange Saturation"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Hue Palette, orange band: shifts the saturation of\n"
        "orange-keyed content proportionally (0 neutral, +1 pushes\n"
        "the band toward full saturation, -1 drains it toward\n"
        "gray).\n"
        ""; > = 0.0;

uniform float EFX_ColorTone_HueOrangeExposure < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Orange Exposure"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Hue Palette, orange band: exposure gain of orange-keyed\n"
        "content in stops (0 neutral, +1 about +2 stops, -1 about\n"
        "-2 stops).\n"
        ""; > = 0.0;

uniform float EFX_ColorTone_HueYellowSaturation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Yellow Saturation"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Hue Palette, yellow band: shifts the saturation of\n"
        "yellow-keyed content proportionally (0 neutral, +1 pushes\n"
        "the band toward full saturation, -1 drains it toward\n"
        "gray).\n"
        ""; > = 0.0;

uniform float EFX_ColorTone_HueYellowExposure < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Yellow Exposure"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Hue Palette, yellow band: exposure gain of yellow-keyed\n"
        "content in stops (0 neutral, +1 about +2 stops, -1 about\n"
        "-2 stops).\n"
        ""; > = 0.0;

uniform float EFX_ColorTone_HueGreenSaturation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Green Saturation"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Hue Palette, green band: shifts the saturation of\n"
        "green-keyed content proportionally (0 neutral, +1 pushes\n"
        "the band toward full saturation, -1 drains it toward\n"
        "gray).\n"
        ""; > = 0.0;

uniform float EFX_ColorTone_HueGreenExposure < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Green Exposure"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Hue Palette, green band: exposure gain of green-keyed\n"
        "content in stops (0 neutral, +1 about +2 stops, -1 about\n"
        "-2 stops).\n"
        ""; > = 0.0;

uniform float EFX_ColorTone_HueAquaSaturation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Aqua Saturation"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Hue Palette, aqua band: shifts the saturation of\n"
        "aqua-keyed content proportionally (0 neutral, +1 pushes\n"
        "the band toward full saturation, -1 drains it toward\n"
        "gray).\n"
        ""; > = 0.0;

uniform float EFX_ColorTone_HueAquaExposure < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Aqua Exposure"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Hue Palette, aqua band: exposure gain of aqua-keyed\n"
        "content in stops (0 neutral, +1 about +2 stops, -1 about\n"
        "-2 stops).\n"
        ""; > = 0.0;

uniform float EFX_ColorTone_HueBlueSaturation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Blue Saturation"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Hue Palette, blue band: shifts the saturation of\n"
        "blue-keyed content proportionally (0 neutral, +1 pushes\n"
        "the band toward full saturation, -1 drains it toward\n"
        "gray).\n"
        ""; > = 0.0;

uniform float EFX_ColorTone_HueBlueExposure < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Blue Exposure"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Hue Palette, blue band: exposure gain of blue-keyed\n"
        "content in stops (0 neutral, +1 about +2 stops, -1 about\n"
        "-2 stops).\n"
        ""; > = 0.0;

uniform float EFX_ColorTone_HuePurpleSaturation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Purple Saturation"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Hue Palette, purple band: shifts the saturation of\n"
        "purple-keyed content proportionally (0 neutral, +1 pushes\n"
        "the band toward full saturation, -1 drains it toward\n"
        "gray).\n"
        ""; > = 0.0;

uniform float EFX_ColorTone_HuePurpleExposure < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Purple Exposure"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Hue Palette, purple band: exposure gain of purple-keyed\n"
        "content in stops (0 neutral, +1 about +2 stops, -1 about\n"
        "-2 stops).\n"
        ""; > = 0.0;

uniform float EFX_ColorTone_HueMagentaSaturation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Magenta Saturation"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Hue Palette, magenta band: shifts the saturation of\n"
        "magenta-keyed content proportionally (0 neutral, +1 pushes\n"
        "the band toward full saturation, -1 drains it toward\n"
        "gray).\n"
        ""; > = 0.0;

uniform float EFX_ColorTone_HueMagentaExposure < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Magenta Exposure"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Hue Palette, magenta band: exposure gain of magenta-keyed\n"
        "content in stops (0 neutral, +1 about +2 stops, -1 about\n"
        "-2 stops).\n"
        ""; > = 0.0;

// ---------------------------------------------------------------------------
// Shared framework systems. Order: Blending -> Film Grain -> Depth Buffer ->
// Debanding & Dithering -> Debug. Each group resolves through the centralized
// EchelonFX kernel contract with its own Override toggle first; disabling an
// override inherits the framework globals, enabling it uses the local values
// (stored local values are never destroyed by switching). This effect carries
// NO Chromatic Aberration group: it is not a chromatic-aberration-capable
// effect.
// ---------------------------------------------------------------------------


uniform bool EFX_ColorTone_OverrideBlend < ui_category = "Blending"; ui_category_toggle = 1; ui_label = "Override Blending Mode"; ui_tooltip =
        "When enabled, this effect uses its local Blend Mode and\n"
        "Opacity. Otherwise, it follows the Framework blending\n"
        "settings.\n"
        "";  ui_category_closed = 1;> = false;
uniform int EFX_ColorTone_Blend < ui_category = "Blending"; ui_label = "Blend Mode"; ui_type = "combo"; ui_items = "Normal\0Add\0Screen\0Multiply\0Overlay\0Soft Light\0Hard Light\0Difference\0Lighten\0Darken\0Color Dodge\0Color Burn\0Exclusion\0Hue\0Saturation\0Color\0Luminosity\0Linear Burn\0Linear Dodge\0Vivid Light\0Linear Light\0Pin Light\0Hard Mix\0"; ui_tooltip =
        "Selects how this effect is composited with the source\n"
        "image. Normal uses the standard effect composite; other\n"
        "modes apply the selected blend operation.\n"
        ""; > = 0;
uniform float EFX_ColorTone_Opacity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Blending"; ui_label = "Opacity"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Final mix between the game image and the processed result.\n"
        ""; > = 1.0;

// Film Grain group (Override toggle first; the local grain rides this effect's
// own output inside its region while ON - the framework's global full-screen
// grain pass covers the frame while OFF).
uniform bool EFX_ColorTone_OverrideGrain < ui_category = "Film Grain"; ui_category_toggle = 1; ui_label = "Override Film Grain"; ui_tooltip =
        "When enabled, this effect uses its local Film Grain\n"
        "settings within its active region. Otherwise, it follows\n"
        "the Framework grain settings.\n"
        "";  ui_category_closed = 1;> = false;
uniform int EFX_ColorTone_Grain < ui_category = "Film Grain"; ui_label = "Implementation"; ui_type = "combo"; ui_items = "None\0Emulsion\0Energy Conservative\0Digital Sensor\0Gaussian Multiplicative\0Rotated Perlin\0Density Perlin\0Simplex Gradient\0Quantized Halide\0Correlated Grain\0"; ui_tooltip =
        "Selects the shared grain family. The order groups emulsion,\n"
        "energy-conservative and sensor-domain noise, structured\n"
        "gradient fields, then quantized and correlated variants.\n"
        "These are distinct noise models, not a quality scale.\n"
        ""; > = 0;
uniform float EFX_ColorTone_GrainAmount < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Film Grain Amount"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the framework's Film Grain Amount - only\n"
        "active when Override Film Grain is enabled. Strength of\n"
        "the grain (0 bypasses before any noise evaluation).\n"
        ""; > = 0.0;
uniform float EFX_ColorTone_GrainSize < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Film Grain Size"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.05; ui_tooltip =
        "LOCAL override of the framework's Film Grain Size - only\n"
        "active when Override Film Grain is enabled. Grain cell\n"
        "size in pixels.\n"
        ""; > = 1.0;
uniform float EFX_ColorTone_GrainAnchor < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Anchor"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the framework's Grain Anchor - only\n"
        "active when Override Film Grain is enabled. The luminance\n"
        "the grain response is centered on.\n"
        ""; > = 0.18;
uniform float EFX_ColorTone_GrainShadowReach < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Shadow Reach"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the framework's Grain Shadow Reach -\n"
        "only active when Override Film Grain is enabled. How far\n"
        "below the anchor the grain response fades out.\n"
        ""; > = 0.18;
uniform float EFX_ColorTone_GrainHighlightReach < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Highlight Reach"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the framework's Grain Highlight Reach -\n"
        "only active when Override Film Grain is enabled. How far\n"
        "above the anchor the grain response fades out.\n"
        ""; > = 0.5;
uniform float EFX_ColorTone_GrainDecorrelation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Color Decorrelation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "LOCAL override of the framework's Grain Color\n"
        "Decorrelation - only active when Override Film Grain is\n"
        "enabled. Mix between monochrome grain and independent\n"
        "per-channel dye-layer grain.\n"
        ""; > = 0.0;

uniform float EFX_ColorTone_GrainAnimationSpeed < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Film Grain"; ui_label = "Grain Animation Speed";
    ui_min = 0.0; ui_max = 4.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the Framework Grain Animation Speed.\n"
        "0 freezes the selected pattern; 1 is nominal; higher values\n"
        "accelerate its flicker or shimmer. Used only while Override\n"
        "Film Grain is enabled.";
> = 1.0;

uniform bool EFX_ColorTone_OverrideDepth < ui_category = "Depth Buffer"; ui_category_toggle = 1; ui_label = "Override Depth Buffer"; ui_tooltip =
        "When enabled, this effect uses its local Depth Range\n"
        "settings. Otherwise, it follows the Framework depth\n"
        "settings.\n"
        "";  ui_category_closed = 1;> = false;
uniform int EFX_ColorTone_DepthLayer < ui_category = "Depth Buffer"; ui_label = "Depth Range"; ui_type = "combo"; ui_items = "Full Screen\0Foreground\0Midground\0Background\0Midground + Background\0Custom Range\0"; ui_tooltip =
        "Limits where the processed result contributes, in ReShade\n"
        "normalized linearized depth. Because every stage here is a\n"
        "global color transform, the mask controls only the final\n"
        "contribution.\n"
        ""; > = 0;
uniform float EFX_ColorTone_DepthNear < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Near Depth Layer"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip =
        "Near culling point for the Custom Range preset, in\n"
        "normalized linearized depth (0 = near plane). Ignored by\n"
        "the other presets.\n"
        ""; > = 0.0;
uniform float EFX_ColorTone_DepthFar < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Far Depth Layer"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip =
        "Far culling point for the Custom Range preset, in\n"
        "normalized linearized depth (1 = far plane / sky). Ignored\n"
        "by the other presets.\n"
        ""; > = 1.0;
uniform float EFX_ColorTone_DepthCull < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Culling Softness"; ui_min = 0.0; ui_max = 0.25; ui_step = 0.005; ui_tooltip =
        "Width of the smooth transition at both culling points. 0\n"
        "produces a hard step; larger values feather the near/far\n"
        "boundaries so the gate never shows as a visible edge.\n"
        ""; > = 0.02;

// Debanding & Dithering group (Override toggle first; inherits the framework globals while OFF).
uniform bool EFX_ColorTone_OverrideDD < ui_category = "Debanding & Dithering"; ui_category_toggle = 1; ui_label = "Override Debanding & Dithering"; ui_tooltip =
        "When enabled, this effect uses its local debanding and\n"
        "dithering settings within its active region. Otherwise, it\n"
        "follows the Framework settings.\n"
        "";  ui_category_closed = 1;> = false;
uniform int EFX_ColorTone_DebandMode < ui_category = "Debanding & Dithering"; ui_label = "Debanding System"; ui_type = "combo"; ui_items = "Off\0Standard\0Advanced\0"; ui_tooltip =
        "Per-effect counterpart of the framework's 'Debanding\n"
        "system' selector, applied to this effect's composite\n"
        "output only while 'Override Debanding & Dithering' is\n"
        "enabled. Off costs nothing; Standard runs one neighborhood\n"
        "pass at the resolved sampling quality; Advanced runs two\n"
        "passes, the second at a doubled radius, for wider banding\n"
        "steps.\n"
        ""; > = 0;
uniform float EFX_ColorTone_DebandStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Debanding Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Per-effect counterpart of the framework's 'Debanding\n"
        "strength' slider: how far threshold-accepted neighborhood\n"
        "evidence may pull this effect's output toward the local\n"
        "average. Applies only while 'Override Debanding &\n"
        "Dithering' is enabled.\n"
        ""; > = 0.75;
uniform float EFX_ColorTone_DebandThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Banding Detection Threshold"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.05; ui_tooltip =
        "Per-effect counterpart of the framework's 'Banding\n"
        "detection threshold' slider, in LSB units of the resolved\n"
        "output bit depth: samples within this distance count as\n"
        "banding evidence, anything beyond is preserved as detail.\n"
        "Applies only while 'Override Debanding & Dithering' is\n"
        "enabled.\n"
        ""; > = 1.0;
uniform int EFX_ColorTone_DebandSampling < ui_category = "Debanding & Dithering"; ui_label = "Sampling Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip =
        "Per-effect counterpart of the framework's 'Sampling\n"
        "quality' selector: Performance and Balanced sample 4 taps\n"
        "in one iteration, Quality and Ultra run two iterations (8\n"
        "taps) with Ultra fading acceptance smoothly. Global\n"
        "follows the shared quality level of the 'EchelonFX |\n"
        "Framework' effect. Applies only while 'Override Debanding\n"
        "& Dithering' is enabled.\n"
        ""; > = 4;
uniform int EFX_ColorTone_DitherMode < ui_category = "Debanding & Dithering"; ui_label = "Dithering System"; ui_type = "combo"; ui_items = "Off\0Ordered\0Blue Noise\0"; ui_tooltip =
        "Per-effect counterpart of the framework's 'Dithering\n"
        "system' selector, applied to this effect's composite\n"
        "output after debanding: Off, Ordered (deterministic 8x8\n"
        "Bayer) or Blue Noise (the framework-shared original\n"
        "high-pass-ranked dither tile, point-sampled and tiled).\n"
        ""; > = 0;
uniform float EFX_ColorTone_DitherStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Dithering Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Per-effect counterpart of the framework's 'Dithering\n"
        "strength' slider: 1.0 is the classic full-scale dither\n"
        "(+/- 0.5 LSB of the resolved output bit depth). Applies\n"
        "only while 'Override Debanding & Dithering' is enabled.\n"
        ""; > = 1.0;
uniform int EFX_ColorTone_OutputBitDepth < ui_category = "Debanding & Dithering"; ui_label = "Output Bit Depth"; ui_type = "combo"; ui_items = "Auto\06-bit\08-bit\010-bit\016-bit\0"; ui_tooltip =
        "Per-effect counterpart of the framework's 'Output bit\n"
        "depth' selector: Auto resolves through ReShade's runtime\n"
        "color-space macros (reported back-buffer depth, 10 bits on\n"
        "the HDR10 encodings, half an FP16 mantissa step on scRGB);\n"
        "the manual entries override the detection. Applies only\n"
        "while 'Override Debanding & Dithering' is enabled.\n"
        ""; > = 0;

uniform int EFX_ColorTone_Debug < ui_category = "Debug"; ui_label = "Debug View"; ui_type = "combo"; ui_items = "Normal\0Split Screen A/B\0Raw Effect\0Absolute Difference\0Signed Contribution\0Depth Buffer\0Implementation Identifier\0Tone-Mapping Output\0Color-Grading Transform\0Gamut-Mapping Signal\0LUT Contribution\0Film-Look Contribution\0Banding Detection\0Debanding Contribution\0Dithering Signal\0"; ui_tooltip =
        "Diagnostic views; 0-5 are the shared EchelonFX debug views\n"
        "(Normal, Split Screen A/B against the framework-captured\n"
        "pristine frame, Raw Effect, Absolute Difference, Signed\n"
        "Contribution and the Depth Buffer layer view). 6\n"
        "identifies the active implementation by a color bar at the\n"
        "bottom of the screen (gray = Off, white = Custom Pipeline,\n"
        "amber = LUT-Only).\n"
        "";  ui_category_closed = 1;> = 0;

// ---------------------------------------------------------------------------
// Film looks use the embedded 52-entry LUT atlas. Each 13^3 look is stored
// in a compact RGBA8 panel layout and sampled trilinearly. The selector is
// uniform for the draw, and the two-slice lookup runs only for an active look.
// ---------------------------------------------------------------------------

// ---------------------------------------------------------------------------
// Atlas layout: each 13^3 look occupies a 52x52 panel built from sixteen
// 13x13 tiles. Four tiles span each row; four rows encode the blue slices.
// The 52 look panels are stacked vertically in selector order. Tile addressing
// follows the generated LUT catalog convention: red varies fastest, then
// green, then blue. Generated by the Film Look atlas converter; provenance:
// Textures/EchelonFX/EFX_FilmLookAtlas.provenance.json.
// ---------------------------------------------------------------------------
texture2D EFX_ColorTone_FilmLookAtlas < source = "EchelonFX/EFX_FilmLookAtlas.png"; > { Width = 52; Height = 2704; Format = RGBA8; };
sampler2D EFX_ColorTone_FilmLookAtlasSampler { Texture = EFX_ColorTone_FilmLookAtlas; MinFilter = Linear; MagFilter = Linear; AddressU = Clamp; AddressV = Clamp; };

#define EFX_FILMLOOK_LUT_BASE    1
#define EFX_FILMLOOK_LUT_COUNT   52
#define EFX_FILMLOOK_LUT_SIZE    13.0
#define EFX_FILMLOOK_LUT_COLUMNS 4.0
static const float2 EFX_FILMLOOK_ATLAS_DIMS = float2(52.0, 52.0 * (float)EFX_FILMLOOK_LUT_COUNT);

// Tile-local UV for one slice of one look's panel: rg are the in-tile texel
// coordinates (already scaled to [0, size-1] by the caller), sliceIndex
// selects the z slice tile, lookRow selects the atlas row (look - base).
float2 EFX_ColorTone_FilmLookLUTUV(float2 rg, float sliceIndex, float lookRow)
{
    float sliceRow = floor(sliceIndex / EFX_FILMLOOK_LUT_COLUMNS);
    float sliceColumn = sliceIndex - sliceRow * EFX_FILMLOOK_LUT_COLUMNS;
    float2 tileOrigin = float2(sliceColumn * EFX_FILMLOOK_LUT_SIZE,
                               lookRow * EFX_FILMLOOK_LUT_SIZE * EFX_FILMLOOK_LUT_COLUMNS
                               + sliceRow * EFX_FILMLOOK_LUT_SIZE);
    return (tileOrigin + rg + 0.5) / EFX_FILMLOOK_ATLAS_DIMS;
}

// Trilinear Film Look LUT fetch: bilinear inside the two neighboring z
// slices, lerped by the blue coordinate (the same form the generated catalog
// fetch uses). The input is clamped into the atlas domain (saturate), which
// matches the analytic looks' own saturate(color) behavior.
float3 EFX_ColorTone_FilmLookLUT(float3 inputColor, int look)
{
    float lookRow = (float)(look - EFX_FILMLOOK_LUT_BASE);
    float3 p = saturate(inputColor) * (EFX_FILMLOOK_LUT_SIZE - 1.0);
    float z0 = floor(p.z);
    float z1 = min(z0 + 1.0, EFX_FILMLOOK_LUT_SIZE - 1.0);
    float3 c0 = tex2D(EFX_ColorTone_FilmLookAtlasSampler, EFX_ColorTone_FilmLookLUTUV(p.xy, z0, lookRow)).rgb;
    float3 c1 = tex2D(EFX_ColorTone_FilmLookAtlasSampler, EFX_ColorTone_FilmLookLUTUV(p.xy, z1, lookRow)).rgb;
    return lerp(c0, c1, p.z - z0);
}

float3 EFX_ColorTone_FilmLookTransform(float3 color, int look)
{
    float3 c = saturate(color);
    float3 graded = c;

    // Apply the selected atlas LUT; unsupported selector values remain neutral.
    if (look >= EFX_FILMLOOK_LUT_BASE && look < EFX_FILMLOOK_LUT_BASE + EFX_FILMLOOK_LUT_COUNT)
        graded = EFX_ColorTone_FilmLookLUT(c, look);

    return saturate(lerp(c, graded, saturate(EFX_ColorTone_FilmLookStrength)));
}

// ---------------------------------------------------------------------------
// Shared LUT stage wrapper: storage dispatch (the RGBA8 panel path is the
// default and universal storage; the direct .cube path exists only when the
// opt-in define compiled the catalog's direct block in) + interpolation
// dispatch (the generated dispatch maps quality 0 to a nearest-voxel sample
// of the profile's smallest detected tier, 1 to trilinear on that tier and
// 2/3 to the higher detected tiers; missing sizes clamp to the nearest
// available tier, so single-size LUTs render at every quality) plus the
// explicit domain handling for out-of-domain energy.
// ---------------------------------------------------------------------------
float3 EFX_ColorTone_LUTFetch(float3 color, uint profile, int quality, bool nearestSample)
{
#if EFX_CATALOG_LUT_DIRECT_AVAILABLE
    if (EFX_ColorTone_LUTSource == 1)
        return EFX_Catalog_LUTSampleDirect(color, profile, quality, nearestSample);
#endif
    return EFX_Catalog_LUTSample(color, profile, quality, nearestSample);
}
float3 EFX_ColorTone_ApplyLUT(float3 color, int dispatchQuality)
{
    float3 result = color;
    if (!(EFX_ColorTone_LUTProfile == 0 || EFX_ColorTone_LUTStrength <= 0.0))
    {
        int q = dispatchQuality;
        const bool sharpened = EFX_ColorTone_LUTInterpolation == 3;
        if (EFX_ColorTone_LUTInterpolation == 1 || sharpened)
            q = max(q, 1);
        else if (EFX_ColorTone_LUTInterpolation == 2)
            q = 0;
        // Scene-referred reference white: the LUT input is scaled by 1/ref
        // before the fetch, so above-white HDR content maps into the cube's
        // full range instead of clamping into its edge (1.0 keeps the
        // original input domain bit-identically; the outside tests and the
        // extrapolation excess below key on the same anchor).
        const float refWhite = max(EFX_ColorTone_LUTReferenceWhite, 0.05);
        const float3 inDomain = (refWhite == 1.0)
            ? saturate(color) : saturate(color / refWhite);
        float3 lut = EFX_ColorTone_LUTFetch(
            inDomain, (uint)EFX_ColorTone_LUTProfile, q, false);
        if (sharpened)
        {
            // Blend trilinear filtering with a true nearest-voxel lookup from
            // the same catalog tier. The catalog applies texel-center rounding
            // for both atlas and direct 3D-texture storage.
            const float3 nearestLut = EFX_ColorTone_LUTFetch(
                inDomain, (uint)EFX_ColorTone_LUTProfile, q, true);
            lut = lerp(lut, nearestLut, 0.5);
        }
        const float outside = max(max(color.r, max(color.g, color.b)) - refWhite, 0.0);
        if (EFX_ColorTone_LUTDomain == 1)
            lut = lerp(lut, color, saturate(outside * 2.0));
        else if (EFX_ColorTone_LUTDomain == 2)
        {
            // The extrapolation excess is measured against the same anchor:
            // the LUT result covers [0, refWhite], so the above-anchor excess
            // re-adds on top of the scaled result (identical to the original
            // form at refWhite = 1.0).
            lut = lut * refWhite + max(color, 0.0) - inDomain * refWhite;
        }
        result = lerp(color, lut, saturate(EFX_ColorTone_LUTStrength));
    }
    return result;
}

// ---------------------------------------------------------------------------
// Shared tone mapping operators (all original EchelonFX math; the rational
// shoulder family follows the documented filmic rational-curve constant model).
// ---------------------------------------------------------------------------
float3 EFX_ColorTone_Hable(float3 x, float A, float B, float C, float D, float E, float F)
{
    return ((x * (A * x + C * B) + D * E) / max(x * (A * x + B) + D * F, EFX_EPSILON)) - E / F;
}

// Minimal AgX-style analytic transform. Its inset/outset matrices expect
// linear sRGB. The shared working-domain helper approximates linear sRGB for
// LDR and preserves linear scRGB, but leaves PQ/HLG in encoded Rec.2020 form;
// the matrix path is therefore not colorimetrically valid for PQ/HLG inputs.
// The curve's sigmoid window is anchored at a 0.18 middle-gray key
// internally; the shared Middle Gray and White Point staging below scales
// the input into that window exactly like every other operator. Film Look
// remains a separate stage.
static const float3x3 EFX_ColorTone_AgXInset = float3x3(
    0.85662715331598305, 0.095121240538158805, 0.0482516061458583,
    0.13731897292984699, 0.76124199060259101, 0.101439036467562,
    0.11189821299994999, 0.076799418603190298, 0.81130236839685899);
static const float3x3 EFX_ColorTone_AgXOutset = float3x3(
    1.12710058181444, -0.110606643096603, -0.0164939387178346,
    -0.141329763498438, 1.15782370221627, -0.0164939387178343,
    -0.141329763498438, -0.110606643096603, 1.25193640659504);
float3 EFX_ColorTone_AgX(float3 v)
{
    v = max(v, 0.0);
    v = mul(EFX_ColorTone_AgXInset, v);
    v = log2(max(v, 1.0e-10));
    // Display-encoded sigmoid fit over the [-12.47393, 4.026069] EV window
    // (log2 of the 2^-10..2^6.5 range keyed at the 0.18 middle gray).
    v = saturate((v - (-12.47393)) / (4.026069 - (-12.47393)));
    float3 x2 = v * v;
    float3 x4 = x2 * x2;
    float3 x6 = x4 * x2;
    v = -17.86 * x6 * v + 78.01 * x6 - 126.7 * x4 * v + 92.06 * x4
      - 28.72 * x2 * v + 4.361 * x2 - 0.1718 * v + 0.002857;
    v = mul(EFX_ColorTone_AgXOutset, v);
    return pow(max(v, 0.0), 2.2); // display-encoded fit -> display-linear
}

// Scalar form of the rational shoulder, used for the white-point normalization:
// the normalizer is a uniform-only scalar (it is evaluated at wp.xxx and only
// its .r lane is consumed), so evaluating it per pixel as a float3 recomputed
// the same value three times. The scalar lane is bit-identical to the vector
// form's .r (IEEE elementwise ops on identical inputs), at a third of the ALU.
float EFX_ColorTone_HableScalar(float x, float A, float B, float C, float D, float E, float F)
{
    return ((x * (A * x + C * B) + D * E) / max(x * (A * x + B) + D * F, EFX_EPSILON)) - E / F;
}

float3 EFX_ColorTone_ACESFit(float3 x)
{
    // Compact ACES-fit approximation; not the full ACES Output Transform.
    return saturate((x * (2.51 * x + 0.03)) / max(x * (2.43 * x + 0.59) + 0.14, EFX_EPSILON));
}

// Three-segment filmic curve with independently controlled toe, linear
// midrange and shoulder. The simplified junctions are C0-continuous.
float3 EFX_ColorTone_Piecewise(float3 x)
{
    float toeLen = saturate(EFX_ColorTone_PiecewiseToeLength);
    float shldrLen = saturate(max(EFX_ColorTone_PiecewiseShoulderLength, toeLen + 0.01));
    float toeStr = max(EFX_ColorTone_PiecewiseToeStrength, 0.01);
    float shldrStr = max(EFX_ColorTone_PiecewiseShoulderStrength, 0.0);
    // Zero disables the shoulder shaping and leaves a linear shoulder.
    // Positive values retain the existing power-curve response.
    float shldrExponent = (shldrStr > 0.0) ? shldrStr : 1.0;
    float angle = saturate(EFX_ColorTone_PiecewiseShoulderAngle);
    float3 y;
    // Toe region: power curve from (0,0) to (toeLen, toeLen).
    [unroll] for (int i = 0; i < 3; ++i)
    {
        float c = x[i];
        if (c <= toeLen)
        {
            float t = c / max(toeLen, EFX_EPSILON);
            // max(t, 0.0) is bit-identical on the guarded branch (c <= toeLen
            // keeps t in [0, 1] for non-negative c) and defines the power
            // curve for the rare negative input.
            y[i] = toeLen * pow(max(t, 0.0), toeStr);
        }
        else if (c <= shldrLen)
        {
            // Mid region: linear from (toeLen, toeLen) to (shldrLen, shldrLen).
            float t = (c - toeLen) / max(shldrLen - toeLen, EFX_EPSILON);
            y[i] = lerp(toeLen, shldrLen, t);
        }
        else
        {
            // Shoulder region: power curve from (shldrLen, shldrLen) toward 1
            // with optional overshoot (the angle lifts the curve above 1 then
            // settles back).
            float t = (c - shldrLen) / max(1.0 - shldrLen, EFX_EPSILON);
            float sh = 1.0 - pow(1.0 - saturate(t), shldrExponent);
            y[i] = lerp(shldrLen, 1.0, sh);
            // Overshoot: a bump above 1 that decays back.
            if (angle > 0.0 && t > 0.0 && t < 1.0)
                y[i] += angle * 0.15 * sin(t * 3.14159) * (1.0 - t);
        }
    }
    return y;
}
// Khronos PBR Neutral tone mapper (KhronosGroup/ToneMapping, PBR_Neutral;
// Apache-2.0), a color-preserving curve for PBR content: base colors up to
// 0.76 per channel pass through unchanged (saturated darks are pulled back
// toward black by a small minimum-channel offset first), the peak is then
// compressed by a rational shoulder toward 1.0, and only the compressed
// range is blended toward the compressed peak so the hue never shifts.
float3 EFX_ColorTone_PBRNeutral(float3 color)
{
    const float startCompression = 0.8 - 0.04;
    const float desaturation = 0.15;
    float x = min(color.r, min(color.g, color.b));
    float offset = (x < 0.08) ? (x - 6.25 * x * x) : 0.04;
    color -= offset;
    float peak = max(color.r, max(color.g, color.b));
    if (peak < startCompression) return color;
    const float d = 1.0 - startCompression;
    float newPeak = 1.0 - (d * d) / max(peak + d - startCompression, EFX_EPSILON);
    color *= newPeak / max(peak, EFX_EPSILON);
    float g = 1.0 - 1.0 / max(desaturation * (peak - newPeak) + 1.0, EFX_EPSILON);
    return lerp(color, newPeak.xxx, g);
}

float3 EFX_ColorTone_ToneMap(float3 inputColor, int op)
{
    float3 result = inputColor;
    // Operator Off and zero strength retain a no-work return path: no curve,
    // remap, key, roll-off or desaturation is evaluated.
    if (!(op <= 0 || EFX_ColorTone_TMStrength <= 0.0))
    {
        // Operators use the shared working-domain helpers: SDR input receives
        // a gamma-2.2 approximation, scRGB is linear, and PQ/HLG remain encoded
        // in the compatibility path. The latter are not physically linear.
        float3 x = EFX_ColorTone_ToLinearHDR(max(inputColor, 0.0));
        float black = saturate(EFX_ColorTone_BlackLevel);
        if (black > 0.0) x = max((x - black) / max(1.0 - black, 1.0e-4), 0.0);
        // Shared staging for every operator: the middle-gray key, then the
        // white-point re-key for the operators that map 1.0 to display white
        // natively (Reinhard, ACES, AgX, Piecewise Filmic and PBR Neutral). The
        // input is scaled by 4.0 / White Point so a higher White Point keeps
        // more of the range linear and a lower one engages the shoulder
        // earlier - the same direction as the operators that normalize at the
        // anchor. Both scales are exact identities at their defaults
        // (0.5 and 4.0).
        x *= 0.5 / max(EFX_ColorTone_MiddleGray, 0.05);
        float wp = max(EFX_ColorTone_WhitePoint, 0.5);
        if (op == 2 || op == 4 || op == 6 || op == 7 || op == 8)
            x *= 4.0 / wp;
        float3 y;
        if (op == 2)
            y = x / (1.0 + x);
        else if (op == 3)
            y = x * (1.0 + x / (wp * wp)) / (1.0 + x);
        else if (op == 4)
            y = EFX_ColorTone_ACESFit(x);
        else if (op == 5)
        {
            float shoulder = max(EFX_ColorTone_ShoulderStrength, 0.0);
            float toe = max(EFX_ColorTone_ToeStrength, 0.0);
            if (shoulder <= 0.0 && toe <= 0.0) { shoulder = 1.0; toe = 1.0; }
            float toeD = max(0.20 * toe, 1.0e-3);
            if (EFX_ColorTone_AdaptiveToe > 0.0)
            {
                float sceneLuma = saturate(EFX_Luma(max(inputColor, 0.0)));
                toeD *= lerp(1.0, 1.0 + 7.0 * EFX_ColorTone_AdaptiveToe, sceneLuma);
            }
            float3 mapped = EFX_ColorTone_Hable(x, 0.22 * shoulder, 0.30, 0.10, toeD, 0.01, 0.30);
            y = mapped / max(
                EFX_ColorTone_HableScalar(wp, 0.22 * shoulder, 0.30, 0.10, toeD, 0.01, 0.30),
                EFX_EPSILON);
        }
        else if (op == 6)
            y = EFX_ColorTone_AgX(x);
        else if (op == 7)
            y = EFX_ColorTone_Piecewise(x);
        else if (op == 8)
            y = EFX_ColorTone_PBRNeutral(x);
        else
        {
            y = EFX_ColorTone_Hable(x, 0.22, 0.30, 0.10, 0.20, 0.01, 0.30)
              / max(EFX_ColorTone_HableScalar(wp, 0.22, 0.30, 0.10, 0.20, 0.01, 0.30), EFX_EPSILON);
        }
        y = EFX_ColorTone_FromLinearHDR(max(y, 0.0));
        float roll = saturate(EFX_ColorTone_HighlightRollOff);
        if (roll > 0.0)
        {
            float hi = smoothstep(0.5, 1.0, saturate(EFX_Luma(max(y, 0.0))));
            y *= 1.0 - roll * 0.25 * hi * hi;
        }
        result = lerp(inputColor, y, saturate(EFX_ColorTone_TMStrength));
    }
    return result;
}

// ---------------------------------------------------------------------------
// Oklab working-domain conversion. The Oklab matrices below operate on
// linear sRGB, not gamma-encoded display RGB. scRGB is already linear;
// ordinary/unknown back buffers use the exact sRGB transfer functions.
// PQ and HLG are Rec.2020 display encodings, so this sRGB transform is not
// valid for them; callers use the luminance-based fallback in those modes.
// ---------------------------------------------------------------------------
float3 EFX_ColorTone_ToOklabLinear(float3 displayRGB)
{
#if defined(BUFFER_COLOR_SPACE) && (BUFFER_COLOR_SPACE == 2)
    return displayRGB; // scRGB is linear-light RGB.
#elif defined(BUFFER_COLOR_SPACE) && (BUFFER_COLOR_SPACE >= 3)
    return displayRGB; // PQ/HLG are handled by the non-Oklab fallback.
#else
    return EFX_SRGBToLinear(displayRGB);
#endif
}
float3 EFX_ColorTone_FromOklabLinear(float3 linearRGB)
{
#if defined(BUFFER_COLOR_SPACE) && (BUFFER_COLOR_SPACE == 2)
    return linearRGB; // scRGB remains linear-light RGB.
#elif defined(BUFFER_COLOR_SPACE) && (BUFFER_COLOR_SPACE >= 3)
    return linearRGB; // PQ/HLG are handled by the non-Oklab fallback.
#else
    return EFX_LinearToSRGB(linearRGB);
#endif
}
// ---------------------------------------------------------------------------
// Oklab transforms used by perceptual saturation and highlight desaturation.
// Signed cube roots keep negative intermediate LMS values finite.
// ---------------------------------------------------------------------------
float3 EFX_ColorTone_RGBtoOKL(float3 c)
{
    float3 lms = float3(
        0.4122214708 * c.r + 0.5363325364 * c.g + 0.0514459929 * c.b,
        0.2119034982 * c.r + 0.6806995451 * c.g + 0.1073969566 * c.b,
        0.0883024649 * c.r + 0.2817188746 * c.g + 0.6299787005 * c.b);
    float3 cube = float3(sign(lms.x) * pow(abs(lms.x), 0.3333333),
                         sign(lms.y) * pow(abs(lms.y), 0.3333333),
                         sign(lms.z) * pow(abs(lms.z), 0.3333333));
    return float3(
        0.2104542553 * cube.x + 0.7936177850 * cube.y - 0.0040720468 * cube.z,
        1.9779984951 * cube.x - 2.4285922050 * cube.y + 0.4505937099 * cube.z,
        0.0259040371 * cube.x + 0.7827717662 * cube.y - 0.8086757660 * cube.z);
}
float3 EFX_ColorTone_OKLtoRGB(float3 lab)
{
    float3 cube = float3(
        lab.x + 0.3963377774 * lab.y + 0.2158037573 * lab.z,
        lab.x - 0.1055613458 * lab.y - 0.0638541728 * lab.z,
        lab.x - 0.0894841775 * lab.y - 1.2914855480 * lab.z);
    float3 lms = cube * cube * cube;
    return float3(
        4.0767416621 * lms.x - 3.3077115913 * lms.y + 0.2309699292 * lms.z,
        -1.2684380046 * lms.x + 2.6097574011 * lms.y - 0.3413193965 * lms.z,
        -0.0041960863 * lms.x - 0.7034186147 * lms.y + 1.7076147010 * lms.z);
}

// Apply the selected tone mapper, then optionally reduce highlight chroma in
// Oklab space. The desaturation mask approaches neutral near display white.
float3 EFX_ColorTone_ToneMapStage(float3 inputColor, int tmOperator)
{
    float3 result = EFX_ColorTone_ToneMap(inputColor, tmOperator);
    if (tmOperator > 0 && EFX_ColorTone_TMStrength > 0.0)
    {
        float desat = EFX_ColorTone_HighlightDesaturation;
        if (desat > 0.0)
        {
            float3 tmSafe = max(result, 0.0);
            float highlightMask = smoothstep(0.55, 0.98, saturate(EFX_Luma(tmSafe)));
            float desatAmount = highlightMask * desat;
            if (desatAmount > 0.0)
            {
#if defined(BUFFER_COLOR_SPACE) && (BUFFER_COLOR_SPACE >= 3)
                // PQ/HLG use a Rec.2020 transfer and luminance scale. Do not
                // feed their encoded values to the linear-sRGB Oklab matrix.
                result = lerp(tmSafe, EFX_Luma(tmSafe).xxx, desatAmount);
#else
                float3 linearColor = EFX_ColorTone_ToOklabLinear(tmSafe);
                float3 lab = EFX_ColorTone_RGBtoOKL(linearColor);
                lab.y = lerp(lab.y, 0.0, desatAmount);
                lab.z = lerp(lab.z, 0.0, desatAmount);
                result = max(EFX_ColorTone_FromOklabLinear(EFX_ColorTone_OKLtoRGB(lab)), 0.0);
#endif
            }
        }
    }
    return result;
}

// ---------------------------------------------------------------------------
// Per-hue palette helpers (the hue-palette control model reference,
// re-derived). The conversions are file-local like the film looks - only the
// mathematical core is ever promoted to the shared Common core. HSV is used
// instead of HSL because the grading input can carry real extended-range
// energy above white (the upstream HDR reconstruction), which HSL's value
// term cannot represent; HSV's value channel is unbounded above.
// ---------------------------------------------------------------------------
float3 EFX_ColorTone_RgbToHsv(float3 c)
{
    float maxc = max(c.r, max(c.g, c.b));
    float minc = min(c.r, min(c.g, c.b));
    float chroma = maxc - minc;
    float h = 0.0;
    float s = 0.0;
    if (chroma > 1.0e-5 && maxc > 1.0e-5)
    {
        s = chroma / maxc;
        float h6;
        if (maxc == c.r)
        {
            // The red-sector offset spans [-1, 1]. Wrap negative values
            // into [5, 6] before normalization so the red-to-magenta hue
            // interval stays contiguous (red sits at both sector ends).
            h6 = (c.g - c.b) / chroma;
            if (h6 < 0.0) h6 += 6.0;
        }
        else if (maxc == c.g) h6 = (c.b - c.r) / chroma + 2.0;
        else h6 = (c.r - c.g) / chroma + 4.0;
        h = frac(h6 / 6.0);
    }
    return float3(h, s, maxc);
}

float3 EFX_ColorTone_HsvToRgb(float3 hsv)
{
    float chroma = hsv.z * hsv.y;
    float h6 = hsv.x * 6.0;
    float x = chroma * (1.0 - abs(frac(h6) * 2.0 - 1.0));
    float m = hsv.z - chroma;
    float3 rgb = (h6 < 1.0) ? float3(chroma, x, 0.0)
               : (h6 < 2.0) ? float3(x, chroma, 0.0)
               : (h6 < 3.0) ? float3(0.0, chroma, x)
               : (h6 < 4.0) ? float3(0.0, x, chroma)
               : (h6 < 5.0) ? float3(x, 0.0, chroma)
               : float3(chroma, 0.0, x);
    return rgb + m;
}

// One hue-band shaping step: raised-cosine mask around the band center
// (circular hue distance, band half-width 1/8 so neighbors touch exactly at
// their centers), ramped out for near-neutral pixels (pure gray has no hue
// to key on - without the ramp the hue-0 convention would key gray to the
// red band). The saturation dial shifts the band's chroma ratio
// proportionally; the exposure dial scales the band's value in stops.
// Degenerate dials are clamped at the call (UI bounds -1..1; preset files
// are not), and the mask bounds every term to zero contribution at its rim.
float3 EFX_ColorTone_HueBand(float3 hsv, float center, float satDial, float expDial)
{
    float d = abs(frac(hsv.x - center + 0.5) - 0.5);
    float mask = (d < 0.125) ? 0.5 + 0.5 * cos(3.14159265 * d * 8.0) : 0.0;
    mask *= saturate(hsv.y * 10.0);
    float3 shaped = hsv;
    shaped.y = saturate(shaped.y + satDial * mask);
    shaped.z *= lerp(1.0, exp2(clamp(expDial, -1.0, 1.0) * 2.0), mask);
    return shaped;
}

// Uniform-coherent stage gate: the palette is skipped entirely while every
// dial sits at its neutral default (exact float zeros), so the shipped
// configuration pays nothing and no band math runs.
bool EFX_ColorTone_HuePaletteActive()
{
    return EFX_ColorTone_HueRedSaturation != 0.0 || EFX_ColorTone_HueRedExposure != 0.0
        || EFX_ColorTone_HueOrangeSaturation != 0.0 || EFX_ColorTone_HueOrangeExposure != 0.0
        || EFX_ColorTone_HueYellowSaturation != 0.0 || EFX_ColorTone_HueYellowExposure != 0.0
        || EFX_ColorTone_HueGreenSaturation != 0.0 || EFX_ColorTone_HueGreenExposure != 0.0
        || EFX_ColorTone_HueAquaSaturation != 0.0 || EFX_ColorTone_HueAquaExposure != 0.0
        || EFX_ColorTone_HueBlueSaturation != 0.0 || EFX_ColorTone_HueBlueExposure != 0.0
        || EFX_ColorTone_HuePurpleSaturation != 0.0 || EFX_ColorTone_HuePurpleExposure != 0.0
        || EFX_ColorTone_HueMagentaSaturation != 0.0 || EFX_ColorTone_HueMagentaExposure != 0.0;
}

// ---------------------------------------------------------------------------
// Analytical color-grading stage. Order: contrast, gamma, temperature/tint,
// shadow/midtone/highlight color, saturation, vibrance and per-hue palette.
// The independent Film Look LUT stage is composed after this optional stage;
// gamut mapping follows Film Look when analytical grading is enabled.
// ---------------------------------------------------------------------------
float3 EFX_ColorTone_Grade(float3 inputColor)
{
    float3 c = max(inputColor, 0.0);
    // Contrast: canonical smoothstep S-curve above 1, pivot flattening below.
    // The S-curve is evaluated on the [0,1] domain and the excess energy
    // passes through linearly: extended-range input (the upstream HDR
    // implementations produce real headroom above 1, and Extended Reinhard
    // crosses white) is bounded by identity above the pivot instead of an
    // unbounded quadratic extrapolation c*c. Bit-identical for every
    // in-domain value (c - saturate(c) = 0).
    float s = EFX_ColorTone_Contrast;
    float3 cs = saturate(c);
    float3 sc = cs * cs * (3.0 - 2.0 * cs) + (c - cs);
    float3 flattened = 0.5 + (c - 0.5) * 0.5;
    c = (s > 1.0) ? lerp(c, sc, saturate(s - 1.0)) : lerp(c, flattened, saturate(1.0 - s));
    // Gamma. 1.0 is an exact identity and skips the pow.
    if (EFX_ColorTone_Gamma != 1.0)
        c = pow(max(c, 0.0), 1.0 / max(EFX_ColorTone_Gamma, 0.05));
    // Temperature and tint: linear channel-gain axes (documented approximation).
    c *= float3(1.0 + 0.10 * EFX_ColorTone_Temperature, 1.0, 1.0 - 0.10 * EFX_ColorTone_Temperature);
    c *= float3(1.0 - 0.04 * EFX_ColorTone_Tint, 1.0 + 0.08 * EFX_ColorTone_Tint, 1.0 - 0.04 * EFX_ColorTone_Tint);
    // Shadow/midtone/highlight split-tone through smooth luminance band weights.
    float yb = saturate(EFX_Luma(saturate(c)));
    // Positive balance moves both luminance boundaries downward, widening
    // the highlight region; negative balance moves them upward, widening
    // the shadow region. Zero leaves the default band positions unchanged.
    float bal = EFX_ColorTone_SplitBalance * 0.3;
    float wShadow = 1.0 - smoothstep(0.05 - bal, 0.55 - bal, yb);
    float wHigh = smoothstep(0.45 - bal, 0.95 - bal, yb);
    float wMid = saturate(1.0 - wShadow - wHigh);
    c = lerp(c, c * EFX_ColorTone_ShadowColor, 0.5 * wShadow);
    c = lerp(c, c * EFX_ColorTone_MidtoneColor, 0.5 * wMid);
    c = lerp(c, c * EFX_ColorTone_HighlightColor, 0.5 * wHigh);
    // Apply per-zone exposure and contrast using the split-tone weights.
    float smExp = wShadow * EFX_ColorTone_ShadowExposure + wMid * EFX_ColorTone_MidtoneExposure + wHigh * EFX_ColorTone_HighlightExposure;
    c = max(c + smExp * 0.5, 0.0);
    float smContrast = wShadow * EFX_ColorTone_ShadowContrast + wMid * EFX_ColorTone_MidtoneContrast + wHigh * EFX_ColorTone_HighlightContrast;
    if (smContrast != 1.0)
    {
        float3 cs2 = saturate(c);
        c = lerp(c, cs2 * cs2 * (3.0 - 2.0 * cs2) + (c - cs2), saturate(smContrast - 1.0));
    }
    // Lift, gamma and gain apply per-channel offset, power and slope.
    if (EFX_ColorTone_LGGStrength > 0.0)
    {
        float3 lift = (EFX_ColorTone_LiftColor - 0.5) * 2.0;   // [-1,1] offset
        float3 gamma = EFX_ColorTone_GammaColor * 2.0;          // [0,2] power
        float3 gain = EFX_ColorTone_GainColor * 2.0;           // [0,2] slope
        float3 lgg = pow(saturate(max(c * gain + lift, 0.0)), 1.0 / max(gamma, 0.05));
        c = lerp(c, lgg, EFX_ColorTone_LGGStrength);
    }
    // CIE Lab uses linear sRGB with a D65 reference white. The matrices
    // below therefore receive decoded SDR sRGB or already-linear scRGB.
    // PQ/HLG are encoded Rec.2020 signals in the current compatibility path;
    // without their EOTF/OOTF and display reference parameters, applying this
    // sRGB matrix would produce invalid Lab values. Keep the stage neutral
    // for those formats rather than returning a misleading color transform.
#if !defined(BUFFER_COLOR_SPACE) || (BUFFER_COLOR_SPACE < 3)
    if (EFX_ColorTone_LabA != 0.0 || EFX_ColorTone_LabB != 0.0)
    {
        float3 labInput = EFX_ColorTone_ToOklabLinear(max(c, 0.0));
        // Linear sRGB -> XYZ (D65), normalized to the CIE reference white.
        float3 xyz = float3(
            0.4124564 * labInput.r + 0.3575761 * labInput.g + 0.1804375 * labInput.b,
            0.2126729 * labInput.r + 0.7151522 * labInput.g + 0.0721750 * labInput.b,
            0.0193339 * labInput.r + 0.1191920 * labInput.g + 0.9503041 * labInput.b);
        xyz /= float3(0.95047, 1.0, 1.08883);
        // Clamp only the pow input in the selected cube-root branch. HLSL
        // evaluates both ternary operands, so the unguarded negative pow lane
        // can otherwise produce invalid intermediate values on some targets.
        float3 f = float3(
            (xyz.x > 0.008856) ? pow(max(xyz.x, 0.0), 0.3333333) : (7.787 * xyz.x + 0.137931),
            (xyz.y > 0.008856) ? pow(max(xyz.y, 0.0), 0.3333333) : (7.787 * xyz.y + 0.137931),
            (xyz.z > 0.008856) ? pow(max(xyz.z, 0.0), 0.3333333) : (7.787 * xyz.z + 0.137931));
        float L = 116.0 * f.y - 16.0;
        float a = 500.0 * (f.x - f.y) + EFX_ColorTone_LabA * 50.0;
        float b_lab = 200.0 * (f.y - f.z) + EFX_ColorTone_LabB * 50.0;
        // Convert the shifted Lab coordinates back through XYZ to linear sRGB.
        float fy = (L + 16.0) / 116.0;
        float fx = fy + a / 500.0;
        float fz = fy - b_lab / 200.0;
        float3 xyz2 = float3(
            (fx > 0.206897) ? fx * fx * fx : (fx - 0.137931) / 7.787,
            (fy > 0.206897) ? fy * fy * fy : (fy - 0.137931) / 7.787,
            (fz > 0.206897) ? fz * fz * fz : (fz - 0.137931) / 7.787);
        xyz2 *= float3(0.95047, 1.0, 1.08883);
        float3 labOutputLinear = float3(
            3.2404542 * xyz2.x - 1.5371385 * xyz2.y - 0.4985314 * xyz2.z,
            -0.9692660 * xyz2.x + 1.8760108 * xyz2.y + 0.0415560 * xyz2.z,
            0.0556434 * xyz2.x - 0.2040259 * xyz2.y + 1.0572252 * xyz2.z);
        c = max(EFX_ColorTone_FromOklabLinear(labOutputLinear), 0.0);
    }
#endif
    // Scale Oklab a/b chroma while retaining perceptual lightness. A value
    // of 1 is neutral and skips the transform; 0 removes chroma, while values
    // above 1 increase it uniformly in the perceptual color space.
    float sat = max(EFX_ColorTone_Saturation, 0.0);
    if (abs(sat - 1.0) > 1.0e-4)
    {
#if defined(BUFFER_COLOR_SPACE) && (BUFFER_COLOR_SPACE >= 3)
        // Preserve the native PQ/HLG path without assuming its Rec.2020
        // transfer or mastering-luminance scale is linear sRGB.
        c = lerp(EFX_Luma(c).xxx, c, sat);
#else
        float3 linearColor = EFX_ColorTone_ToOklabLinear(max(c, 0.0));
        float3 lab = EFX_ColorTone_RGBtoOKL(linearColor);
        lab.y *= sat;
        lab.z *= sat;
        c = max(EFX_ColorTone_FromOklabLinear(EFX_ColorTone_OKLtoRGB(lab)), 0.0);
#endif
    }
    // Saturation-weighted vibrance uses the shared balance control; the
    // nonnegative gain prevents the boost from inverting individual channels.
    // Uniform-coherent skip at Vibrance 0: the lerp factor is exactly 1
    // (1 + 0 * anything), so the stage is the identity and the luma/span
    // evaluation is dead work on the default configuration.
    if (EFX_ColorTone_Vibrance != 0.0)
    {
        float lum = EFX_Luma(c);
        float satSpan = max(c.r, max(c.g, c.b)) - min(c.r, min(c.g, c.b));
        c = lerp(lum.xxx, c, max(1.0.xxx + EFX_ColorTone_Vibrance * (1.0 - saturate(satSpan)) * max(EFX_ColorTone_VibranceBalance, 0.0), 0.0.xxx));
    }
    // Per-hue palette: eight evenly spaced raised-cosine hue bands, each
    // shaped by its own saturation shift and exposure gain (see the helpers
    // above). Uniform-coherent skip while every dial is neutral.
    if (EFX_ColorTone_HuePaletteActive())
    {
        float3 hsv = EFX_ColorTone_RgbToHsv(c);
        hsv = EFX_ColorTone_HueBand(hsv, 0.000, EFX_ColorTone_HueRedSaturation,     EFX_ColorTone_HueRedExposure);
        hsv = EFX_ColorTone_HueBand(hsv, 0.125, EFX_ColorTone_HueOrangeSaturation,  EFX_ColorTone_HueOrangeExposure);
        hsv = EFX_ColorTone_HueBand(hsv, 0.250, EFX_ColorTone_HueYellowSaturation,  EFX_ColorTone_HueYellowExposure);
        hsv = EFX_ColorTone_HueBand(hsv, 0.375, EFX_ColorTone_HueGreenSaturation,   EFX_ColorTone_HueGreenExposure);
        hsv = EFX_ColorTone_HueBand(hsv, 0.500, EFX_ColorTone_HueAquaSaturation,    EFX_ColorTone_HueAquaExposure);
        hsv = EFX_ColorTone_HueBand(hsv, 0.625, EFX_ColorTone_HueBlueSaturation,    EFX_ColorTone_HueBlueExposure);
        hsv = EFX_ColorTone_HueBand(hsv, 0.750, EFX_ColorTone_HuePurpleSaturation,  EFX_ColorTone_HuePurpleExposure);
        hsv = EFX_ColorTone_HueBand(hsv, 0.875, EFX_ColorTone_HueMagentaSaturation, EFX_ColorTone_HueMagentaExposure);
        c = EFX_ColorTone_HsvToRgb(hsv);
    }
    return c;
}

// Luminance-preserving gamut mapping: compress out-of-range chroma toward the
// luminance axis. Not a full ACES JMh transform (documented approximation).
float3 EFX_ColorTone_GamutCompress(float3 inputColor)
{
    float yGamut = EFX_Luma(inputColor);
    float3 chroma = inputColor - yGamut.xxx;
    float hiC = max(inputColor.r, max(inputColor.g, inputColor.b));
    float loC = min(inputColor.r, min(inputColor.g, inputColor.b));
    if (EFX_ColorTone_GamutCompression <= 0.0)
        return inputColor;
    float hiScale = (hiC > 1.0) ? (1.0 - yGamut) / max(hiC - yGamut, EFX_EPSILON) : 1.0;
    float loScale = (loC < 0.0) ? (0.0 - yGamut) / min(loC - yGamut, -EFX_EPSILON) : 1.0;
    float gamutScale = saturate(min(hiScale, loScale));
    return lerp(inputColor, yGamut.xxx + chroma * gamutScale, saturate(EFX_ColorTone_GamutCompression));
}

// ---------------------------------------------------------------------------
// Composite. The processing order is tone mapping (plus highlight
// desaturation) -> optional analytical grading -> Film Look -> optional
// gamut mapping -> general LUT -> blending -> Debanding & Dithering ->
// shared debug compositor, all behind the Implementation selector. No stage
// runs twice; the depth gate applies to the final contribution only.
// ---------------------------------------------------------------------------
float4 EFX_ColorTone_Pixel(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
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
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_ColorTone_FrameCount);
    const EFX_DepthState depthState = EFX_Kernel_DepthState(EFX_ColorTone_OverrideDepth, EFX_ColorTone_DepthLayer, EFX_ColorTone_DepthNear, EFX_ColorTone_DepthFar, EFX_ColorTone_DepthCull, EFX_ColorTone_DepthAvailable, EFX_FWActive, EFX_FW0, EFX_FW1);
    const int blendMode = EFX_Kernel_PickI(EFX_ColorTone_OverrideBlend, EFX_ColorTone_Blend, EFX_FWActive, (int)EFX_FW2.x, EFX_KERNEL_BLEND_MODE);
    const float opacity = EFX_Kernel_PickF(EFX_ColorTone_OverrideBlend, EFX_ColorTone_Opacity, EFX_FWActive, EFX_FW2.y, EFX_KERNEL_OPACITY);
    const int quality = EFX_Kernel_Quality(EFX_ColorTone_Quality, EFX_FWActive, (int)EFX_FW2.z, EFX_KERNEL_QUALITY);
    int debugMode = EFX_Kernel_Debug(EFX_ColorTone_Debug, EFX_FWActive, (int)EFX_FW2.a);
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
    // shared diagnostic consumes them. Local grain uses this effect's own
    // controls when enabled; otherwise Framework has already applied its
    // full-screen grain pass, so no Framework grain texels are needed here.
    // Framework texel 4 supplies the global Sampling tier only when the
    // local selector delegates to Global. Texel 5 is read only for the
    // override-off preview of the Framework's complete DD configuration.
    const bool ddFrameworkPreview = !EFX_ColorTone_OverrideDD
                                 && debugMode >= 12 && debugMode <= 14;
    const bool ddLocalGlobalSampling = EFX_ColorTone_OverrideDD
                                    && clamp(EFX_ColorTone_DebandSampling, 0, EFX_QUALITY_GLOBAL) == EFX_QUALITY_GLOBAL;
    float4 EFX_FW4 = (ddFrameworkPreview || ddLocalGlobalSampling)
        ? EFX_Kernel_Texel(4) : float4(0.0, 0.0, 0.0, 0.0);
    float4 EFX_FW5 = ddFrameworkPreview
        ? EFX_Kernel_Texel(5) : float4(0.0, 0.0, 0.0, 0.0);
    const EFX_DebandDitherState ddState = EFX_Kernel_DebandDitherState(EFX_ColorTone_OverrideDD, EFX_ColorTone_DebandMode, EFX_ColorTone_DebandStrength, EFX_ColorTone_DebandThreshold, EFX_ColorTone_DebandSampling, EFX_ColorTone_DitherMode, EFX_ColorTone_DitherStrength, EFX_ColorTone_OutputBitDepth, EFX_FWActive, EFX_FW4, EFX_FW5, (int)EFX_FW2.z);
    const EFX_GrainState grainState = EFX_Kernel_GrainState(EFX_ColorTone_OverrideGrain, EFX_ColorTone_Grain, EFX_ColorTone_GrainAmount, EFX_ColorTone_GrainSize,
                                                            EFX_ColorTone_GrainAnchor, EFX_ColorTone_GrainShadowReach, EFX_ColorTone_GrainHighlightReach,
                                                            EFX_ColorTone_GrainDecorrelation, EFX_ColorTone_GrainAnimationSpeed, EFX_FWActive,
                                                            float4(0.0, 0.0, 0.0, 0.0), float4(0.0, 0.0, 0.0, 0.0));

    // Implementation gate. Off (0) leaves every stage output at the input -
    // the composite below then resolves to the exact passthrough (raw = src,
    // bit-exact on every display encoding).
    float3 stageInput = max(src.rgb, 0.0);
    float3 postTM = stageInput;
    float3 postGrade = stageInput;
    float3 postFilmLook = stageInput;
    float3 postGamut = stageInput;
    float3 postLUT = stageInput;
    float3 filmDelta = 0.0.xxx;
    // Resolve the tone operator once so the processing stage and its
    // diagnostic use exactly the same selector value.
    int tmOperator = EFX_ColorTone_TMOperator;
    if (EFX_ColorTone_Implementation != 0)
    {
        if (EFX_ColorTone_Implementation == 1)
        {
            postTM = EFX_ColorTone_ToneMapStage(stageInput, tmOperator);
        }
        // 2. Analytical color grading. Its master toggle bypasses only this
        //    stage; Film Look is evaluated separately below, regardless of
        //    that toggle and in both LUT-Only and Custom Pipeline modes.
        //    Views 8 and 9 retain their grading/gamut tuning exemption.
        const bool gradeRuns = (EFX_ColorTone_Implementation != 2 && EFX_ColorTone_UseColorGrading) || debugMode == 8 || debugMode == 9;
        // Reuse the clamped tone-mapped base for grading and the neutral path.
        float3 tmClamped = max(postTM, 0.0);
        postGrade = tmClamped;
        if (gradeRuns)
            postGrade = EFX_ColorTone_Grade(tmClamped);

        // 3. Dedicated Film Look LUT stage. This remains live when analytical
        //    grading is disabled and when Implementation is LUT-Only. Its
        //    contribution is captured before gamut mapping for debug view 11.
        postFilmLook = postGrade;
        if (EFX_ColorTone_FilmLook != 0 && EFX_ColorTone_FilmLookStrength > 0.0)
        {
            const float3 filmInput = postFilmLook;
            postFilmLook = EFX_ColorTone_FilmLookTransform(filmInput, EFX_ColorTone_FilmLook);
            filmDelta = postFilmLook - filmInput;
        }

        // 4. Gamut mapping follows the film-look stage when the Custom Pipeline
        //    grading path is active. LUT-Only leaves analytic gamut mapping off.
        postGamut = postFilmLook;
        if (gradeRuns)
            postGamut = EFX_ColorTone_GamutCompress(postFilmLook);

        // 5. General catalog LUT stage. It runs in both active implementations
        //    after the dedicated Film Look LUT; Off-profile/zero-strength
        //    bypass is handled inside ApplyLUT.
        postLUT = EFX_ColorTone_ApplyLUT(postGamut, quality);
    }
    else if (debugMode == 10)
    {
        // Under Implementation Off, evaluate only the LUT stage from the
        // nonnegative stage input. Tone mapping, grading and gamut mapping
        // remain bypassed while the LUT Contribution diagnostic stays usable.
        postLUT = EFX_ColorTone_ApplyLUT(max(postTM, 0.0), quality);
    }

    // 6. One shared blending pass over the result, then the shared
    //    Debanding & Dithering stage (debanding first, dithering last) and
    //    the shared debug compositor. The effect-specific diagnostics
    //    7-11 bypass the shared stage (their content never reaches the
    //    composite; view 6 renders the diagnostic slot through the shared
    //    compositor) - the documented exemption policy. The shared
    //    diagnostic views 12-14 stay live.
    // Off (0) resolves to the exact passthrough: src is returned
    // unchanged, bit-exact on every display encoding (the stageInput clamp
    // exists for the stage math, not for the passthrough - clamping here
    // would crush negative scRGB luma the file promises to pass through).
    // The same neutral contract extends to an all-stages-idle active
    // implementation: an Off operator (or zero Tone-Mapping Strength), color
    // grading off, an idle Film Look (Off selection or zero strength) and an
    // idle general LUT - or LUT-Only with both LUT stages idle - reproduce
    // the stage input (each stage's internal bypass returns it unchanged), so
    // the composite takes the region-0.0 bypass form too: an artistic blend
    // override without an active effect layer must never blend the untouched
    // frame with itself (e.g. Difference -> black, Add -> double). The
    // effect-specific diagnostic views 6-11 keep their tuning exemption (the
    // stage math stays live under them).
    const bool filmLookIdle = EFX_ColorTone_FilmLook == 0 || EFX_ColorTone_FilmLookStrength <= 0.0;
    const bool generalLUTIdle = EFX_ColorTone_LUTProfile == 0 || EFX_ColorTone_LUTStrength <= 0.0;
    const bool ctStagesIdle = (EFX_ColorTone_Implementation == 2)
        ? (filmLookIdle && generalLUTIdle)
        : ((tmOperator <= 0 || EFX_ColorTone_TMStrength <= 0.0)
           && !EFX_ColorTone_UseColorGrading
           && filmLookIdle && generalLUTIdle);
    const bool ctNeutral = (EFX_ColorTone_Implementation == 0)
        || (ctStagesIdle && (debugMode < 6 || debugMode > 11));
    float4 raw = ctNeutral ? src : float4(postLUT, src.a);
    // The neutral composite therefore takes the region factor 0.0 - the same
    // bypass form the Bloom and Diffusion fast paths use - so the untouched
    // frame is returned in EVERY blend mode and opacity. The active pipelines
    // keep the real depth gate.
    float region = ctNeutral ? 0.0 : EFX_Kernel_DepthGate(uv, depthState, 1.0);
    // Presence-scaling override pattern: when the Override settings are
    // enabled, their effects are restricted to the areas where the color
    // tone effect is actually contributing (the color tone presence factor —
    // the luminance delta between the final tone/LUT output and the original
    // source, amplified so even subtle changes register). When an
    // override is disabled, its settings resolve to the Framework values.
    // The presence factor below still gates artistic blend modes so idle pixels
    // cannot be re-blended with themselves.
    float colorTonePresence = saturate(EFX_Luma(abs(raw.rgb - src.rgb)) * 4.0);
    // Composite scoping (the suite-wide rule, centralized in
    // EFX_CompositeScoping): the presence scopes the composite REGION under
    // the artistic blend modes only - closing the residual idle gap the
    // stage-toggle enumeration above could not see (an active pipeline with
    // every dial neutral produces raw == src, which an artistic mode would
    // otherwise blend with itself: Add doubles the frame, Difference blacks
    // it. Keep opacity independent of presence; folding presence into opacity
    // too would square the mask and dim valid partial grading.
    float effectiveOpacity, effectiveRegion, grainPresence;
    EFX_CompositeScoping(blendMode, opacity, region, colorTonePresence,
                         effectiveOpacity, effectiveRegion, grainPresence);
    // Local film grain (Override Film Grain contract): when the override is
    // ON, the shared EFX_Grain_Apply family rides this effect's own output
    // (raw) scaled by the color-tone presence factor, so the grain lands only
    // where the effect actively contributes; the final composite mask restricts
    // it to the same contribution region. When the override is off, the
    // Framework's global full-screen grain pass covers the
    // frame and no local grain applies.
    // Grain presence: applied exactly once (the helper keys it on the blend
    // mode - under the artistic modes the composite's region term already
    // carries the presence, so the delta must not pre-scale by it again).
    // The neutral path composites at region 0 (the grain delta is discarded
    // there), so the synthesis is skipped entirely while neutral - the same
    // skip HDR applies. The effect-specific debug views keep the full path.
    float3 grainDelta = ctNeutral ? 0.0.xxx
        : EFX_Kernel_FilmGrainDelta(EFX_ColorTone_OverrideGrain, grainState, pos.xy, raw.rgb, grainPresence, EFX_ColorTone_Timer * 0.001, debugMode);
    float4 finalColor = EFX_CompositeMasked(src, raw, blendMode, effectiveOpacity, effectiveRegion, grainDelta);
    // The shared Debanding & Dithering contract: with Override DD
    // ON, the LOCAL systems are scoped to the color-tone presence (the
    // strengths scaled by where the tone-mapping and color-grading actively
    // contribute). With the override OFF the composite passes through
    // untouched: the framework's own full-screen DebandDither pass has
    // already applied the shared global systems across the entire frame
    // exactly once (before any EchelonFX effect runs), so re-applying them
    // here would deband and dither the frame a second time. The shared DD
    // diagnostic views (12-14) stay available in both override states as
    // on-demand previews of the resolved systems.
    if (debugMode < 6 || debugMode > 11)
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
        const bool ddPreview = (debugMode >= 12 && debugMode <= 14);
        const float ddScope = EFX_ColorTone_OverrideDD ? saturate(region * colorTonePresence) : (ddPreview ? 1.0 : 0.0);
        finalColor = EFX_Kernel_DebandDitherScoped(finalColor, uv, pos.xy, ddState, debugMode, 12, ddScope);
    }

    // Effect-specific diagnostics. View 6 (the implementation identifier)
    // travels through the shared debug compositor's diagnostic slot.
    // [branch]: the guard's body ends in a return, so without the explicit
    // attribute fxc flattens it and speculatively evaluates the standalone
    // tonemap response on every normal-frame pixel.
    [branch] if (debugMode == 7)
    {
        // Tone-mapping output: computed for the view with the resolved
        // operator even while LUT-Only bypasses the stage, so the curve can
        // be tuned before switching. The shared EFX_ColorTone_ToneMapStage
        // helper is the composite's exact stage body (the operator plus the
        // Oklab highlight desaturation), so the diagnostic always shows
        // what the composite actually does.
        float3 tmDebug = EFX_ColorTone_ToneMapStage(stageInput, tmOperator);
        return float4(saturate(max(tmDebug, 0.0)), 1.0);
    }
    if (debugMode == 8)
        return float4(saturate(abs(postGrade - max(postTM, 0.0)) * 4.0), 1.0);
    if (debugMode == 9)
        return float4(saturate(abs(postGamut - postFilmLook) * 4.0), 1.0);
    if (debugMode == 10)
        return float4(saturate(0.5 + (postLUT - postGamut) * 4.0), 1.0);
    if (debugMode == 11)
        return float4(saturate(abs(filmDelta) * 4.0), 1.0);
    float3 idColor = (EFX_ColorTone_Implementation == 1) ? float3(1.0, 1.0, 1.0)
                   : (EFX_ColorTone_Implementation == 2) ? float3(1.0, 0.70, 0.30)
                   : float3(0.25, 0.25, 0.25);
    return EFX_DebugOutputCached(src, raw, finalColor, debugMode,
                                 uv.y > 0.92 ? idColor : saturate(max(postLUT, 0.0) * 0.4), uv, EFX_FWActive,
                                 depthState.layer, depthState.nearBound, depthState.farBound,
                                 depthState.cull, depthState.usable, fw9);
}

technique EchelonFX_ColorTone <
    enabled = false;
    ui_label = "EchelonFX | Color Tone";
    ui_tooltip =
        "****************************************************************\n"
        "*                                                              *\n"
        "*                    EchelonFX | Color Tone                    *\n"
        "*                                                              *\n"
        "****************************************************************\n"
        "\n"
        "Description:\n"
        "Shapes image tone and color with selectable tone mapping,\n"
        "grading, Film Look, and 3D LUT stages.\n"
        "\n"
        "Implementations:\n"
        "1. Off: Bypasses the effect's tone-mapping, grading, and LUT\n"
        "   pipeline.\n"
        "\n"
        "2. LUT-Only: Runs the dedicated Film Look stage and selected\n"
        "   3D LUT.\n"
        "\n"
        "3. Custom Pipeline: Runs tone mapping, optional grading, Film\n"
        "   Look, and the general LUT stage.\n"
        "\n"
        "4. Tone Mapping: Off: Leaves the tone-mapping stage bypassed.\n"
        "\n"
        "5. Tone Mapping: Reinhard: Compresses highlights with a simple\n"
        "   asymptotic curve.\n"
        "\n"
        "6. Tone Mapping: Extended Reinhard: Extends Reinhard mapping\n"
        "   with a configurable white point.\n"
        "\n"
        "7. Tone Mapping: Filmic Shoulder: Compresses highlights with a\n"
        "   film-style shoulder.\n"
        "\n"
        "8. Tone Mapping: ACES-Fit Approximation: Applies the fitted\n"
        "   ACES-style display transform.\n"
        "\n"
        "9. Tone Mapping: Parametric Filmic: Shapes the response with\n"
        "   configurable filmic curve parameters.\n"
        "\n"
        "10. Tone Mapping: AgX (Base): Uses the AgX base tone-mapping\n"
        "    response.\n"
        "\n"
        "11. Tone Mapping: Piecewise Filmic: Maps shadows, midtones,\n"
        "    and highlights with piecewise segments.\n"
        "\n"
        "12. Tone Mapping: Khronos PBR Neutral: Uses the neutral tone\n"
        "    mapper intended for PBR content.\n"
        "\n"
        "Usage:\n"
        "Film Look follows analytical grading and precedes optional\n"
        "gamut compression and the general LUT stage.\n"
        "\n"
        "****************************************************************";
    ui_category_order = "Color Tone\0LUTs\0Tone Mapping\0Color Grading\0Blending\0Film Grain\0Depth Buffer\0Debanding & Dithering\0Debug\0";
>
{
    pass Composite { VertexShader = PostProcessVS; PixelShader = EFX_ColorTone_Pixel; }
}
