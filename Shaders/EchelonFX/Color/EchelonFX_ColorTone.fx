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

EchelonFX | Color Tone

Applies display tone mapping, color grading and 3D LUT transforms through a
selectable processing pipeline.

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
uniform int EFX_ColorTone_Implementation < ui_category = "Color Tone"; ui_label = "Implementation"; ui_type = "combo"; ui_items = "Off\0Custom Pipeline\0LUT-Only\0"; ui_tooltip = "******************************************************************************\n*                                                                            *\n*                           EchelonFX | Color Tone                           *\n*                                                                            *\n******************************************************************************\n\n* Description:                                                               *\n* Applies display tone mapping, color grading and 3D LUT transforms through  *\n* a selectable processing pipeline.                                          *\n\n* Implementations:                                                           *\n* 1. Off: Bypasses tone mapping, color grading and LUT sampling.             *\n* 2. Custom Pipeline: Runs the configured tone mapper, grading transforms    *\n*                     and 3D LUT.                                            *\n* 3. LUT-Only: Applies the selected LUT while bypassing tone mapping and     *\n*              grading.                                                      *\n\n* Usage:                                                                     *\n* Place after HDR Highlight Expansion when that HDR method is enabled; the   *\n* expanded values need a downstream tone mapper.                             *\n******************************************************************************";  ui_category_closed = 1;> = 1;
uniform int EFX_ColorTone_Quality < ui_category = "Color Tone"; ui_label = "Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip = "Sampling fidelity of the LUT dispatch: the interpolation resolves\nagainst each profile's detected cube tiers (the built-in looks ship\n17/33/65 cubes; the dispatch samples the tier ladder 17-point /\n17-trilinear / 33-trilinear / 65-trilinear from Performance to Ultra,\nmatching the LUT Interpolation tooltip). Global follows the shared\nquality level of the 'EchelonFX | Framework' effect. The analytic\ntone-mapping operators and grading transforms have no\nquality-dependent path by design (identical output at every tier)."; > = 1;

// ---------------------------------------------------------------------------
// "LUTs" group - the independent 3D LUT stage. Catalog metadata supplies
// profile selection, domain, size tiers and texel-center mapping.
// ---------------------------------------------------------------------------
uniform int EFX_ColorTone_LUTProfile < ui_category = "LUTs"; ui_label = "LUT Selection"; ui_type = "combo"; ui_items = EFX_CATALOG_LUT_ITEMS; ui_tooltip = "3D LUT applied after grading. Off (the initial selection) bypasses the\nwhole stage: no LUT fetch, no domain handling, no interpolation and no\nstrength mix run. LUT quality tiers are detected per profile: the\nbuilt-in looks ship 17/33/65 cubes and the dispatch follows the\nquality ladder (17-point at Performance, 17/33/65 trilinear from\nBalanced up - the same ladder the Quality and LUT Interpolation\ntooltips document).";  ui_category_closed = 1;> = 0;
uniform float EFX_ColorTone_LUTStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "LUTs"; ui_label = "LUT Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Mix of the selected LUT into the graded image."; > = 0.6;
uniform int EFX_ColorTone_LUTDomain < ui_category = "LUTs"; ui_label = "LUT Domain Handling"; ui_type = "combo"; ui_items = "Clamp to domain\0Fade outside domain\0Extrapolate beyond domain\0"; ui_tooltip = "How input outside the catalog domain (an LUT describes an SDR cube,\nwhile the upstream HDR reconstruction can leave values above white) is\ntreated. Clamp to domain (the default): out-of-range energy collapses\ninto the cube boundary. Fade outside domain hands expanded energy off\nsoftly; Extrapolate beyond domain lets the LUT shape in-domain color\nwhile the excess passes through."; > = 0;
uniform int EFX_ColorTone_LUTInterpolation < ui_category = "LUTs"; ui_label = "LUT Interpolation Quality"; ui_type = "combo"; ui_items = "Match quality tier\0Force linear (trilinear)\0Force point (nearest)\0Sharpened (trilinear + nearest)\0"; ui_tooltip = "Interpolation of the cube lookup. Match quality tier keeps the\ngenerated dispatch's mapping (point on the profile's smallest detected\ntier at Performance; trilinear from Balanced up). The force entries\noverride for every tier. The Sharpened entry blends the trilinear\nresult 50/50 toward the nearest voxel of the nominal grid (a sharpened\nlookup that crisps color transitions; the grid assumes the built-in\n17/33/65 cube divisions - a custom single-size LUT family dispatches\nits only tier at every quality, so the sharpening targets the nominal\ngrid rather than the custom cube's voxels, a limitation of the\nsharpened form)."; > = 0;
#if EFX_CATALOG_LUT_DIRECT_AVAILABLE
uniform int EFX_ColorTone_LUTSource < ui_category = "LUTs"; ui_label = "LUT Source"; ui_type = "combo"; ui_items = "Atlas panels (RGBA8)\0Direct cube (RGBA32F)\0"; ui_tooltip = "Storage of the LUT catalog. Atlas panels (default): the generated\nRGBA8 slice-grid panels in Textures/EchelonFX/LUTs - 8-bit data,\nuniversally bilinear-filterable on every backend, lowest VRAM. Direct\ncube: ReShade parses the .cube sources at effect load into RGBA32F\ntexture3D data and the LUT stage samples them with hardware trilinear\nfiltering - full float precision without generated panels, at roughly\n4x the VRAM (resident for every declared tier) and unavailable on D3D9\n(float volume textures are not linearly filterable there); on drivers\nthat cannot linearly filter 32-bit float textures this path degrades\nto nearest-voxel sampling. The path is compiled in by defining\nEFX_LUT_DIRECT_CUBE as 1 and reloading; the atlas remains the initial\nselection either way."; > = 0;
#endif


// ---------------------------------------------------------------------------
// Shared framework systems. Order: Blending -> Film Grain -> Depth Buffer ->
// Debanding & Dithering -> Debug. Each group resolves through the centralized
// EchelonFX kernel contract with its own Override toggle first; disabling an
// override inherits the framework globals, enabling it uses the local values
// (stored local values are never destroyed by switching). This effect carries
// NO Chromatic Aberration group: it is not a chromatic-aberration-capable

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
uniform int EFX_ColorTone_TMOperator < ui_category = "Tone Mapping"; ui_label = "Implementation"; ui_type = "combo"; ui_items = "Off\0Filmic Shoulder\0Reinhard\0Extended Reinhard\0ACES-Fit Approximation\0Parametric Filmic\0AgX (Base)\0Piecewise Filmic\0"; ui_tooltip = "Tone-mapping operator applied to the stage input (the HDR effect's\nreconstruction output when ordered after 'EchelonFX | HDR', otherwise\nthe raw frame). Off (default-off entry) bypasses the entire stage at\nzero cost. Filmic Shoulder is the neutral Hable-style rational\nshoulder. Reinhard is the classic x/(1+x). Extended Reinhard is the\ncanonical Reinhard 2002 extended form. ACES-Fit Approximation is the\ncompact Narkowicz-style fit. Parametric Filmic exposes the shoulder\nand toe through the Shoulder/Toe strength sliders. AgX (Base) is the\nBlender 4.x display transform. Piecewise Filmic is the Holland\n3-segment power curve. Every shared setting below is consumed by every\noperator: the Black level input remap, the Middle gray curve key, the\nWhite point (curve normalization on the white-anchored operators,\ninput-range re-key on the fixed reference transforms), the Highlight\nroll-off and the Tone-mapping strength mix, plus the post-curve\nHighlight desaturation.";  ui_category_closed = 1;> = 0;
uniform float EFX_ColorTone_TMStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Tone Mapping"; ui_label = "Tone-Mapping Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Mix between the stage input and the operator output. 0 bypasses the\ntone-mapping stage entirely - no operator curve, no black-level remap,\nno middle-gray key, no highlight roll-off and no highlight\ndesaturation."; > = 1.0;
uniform float EFX_ColorTone_WhitePoint < __UNIFORM_SLIDER_FLOAT1 ui_category = "Tone Mapping"; ui_label = "White Point"; ui_min = 0.5; ui_max = 16.0; ui_step = 0.5; ui_tooltip = "Input anchor of the tone-curve highlight roll-off, consumed by every\noperator: Filmic Shoulder, Parametric Filmic and Extended Reinhard map\nexactly this input to white (all three curves are normalized at the\nanchor), while the four fixed reference transforms (Reinhard, ACES-Fit\nApproximation, AgX (Base), Piecewise Filmic) take it as an input-range\nre-key of the linear signal - 4.0 is their calibrated neutral, lower\nvalues pull the shoulder engagement earlier, higher values extend the\nlinear reach."; > = 4.0;
uniform float EFX_ColorTone_MiddleGray < __UNIFORM_SLIDER_FLOAT1 ui_category = "Tone Mapping"; ui_label = "Middle Gray"; ui_min = 0.2; ui_max = 0.8; ui_step = 0.01; ui_tooltip = "Curve key: the input value anchored at mid-gray output. Lower values\nre-key the curve brighter (camera-style key). 0.5 is neutral."; > = 0.5;
uniform float EFX_ColorTone_HighlightRollOff < __UNIFORM_SLIDER_FLOAT1 ui_category = "Tone Mapping"; ui_label = "Highlight Roll-Off"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Extra shoulder compression above mid-white: softens the final stops\ntoward white for all operators. 0 keeps the operator curve untouched."; > = 0.0;
uniform float EFX_ColorTone_BlackLevel < __UNIFORM_SLIDER_FLOAT1 ui_category = "Tone Mapping"; ui_label = "Black Level"; ui_min = 0.0; ui_max = 0.25; ui_step = 0.005; ui_tooltip = "Input floor remap ahead of every operator: values at or below the\nlevel map to black, the rest rescales into the remaining range. 0 is\nneutral."; > = 0.0;
uniform float EFX_ColorTone_HighlightDesaturation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Tone Mapping"; ui_label = "Highlight Desaturation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Pulls near-white highlight pixels toward neutral gray after the tone\ncurve to tame colored clipping; the effect ramps in above roughly half\nluma."; > = 0.0;
uniform int EFX_ColorTone_TMParametricHeader < ui_type = "radio"; ui_category = "Tone Mapping"; ui_label = " "; ui_text = "\nTone Mapping : Parametric Filmic"; ui_tooltip = "Section label, not a functional control: the settings below (if any)\nare specific to the Parametric Filmic tone-mapping operator. This\nheader is inert and has no effect on the image."; > = 0;
uniform float EFX_ColorTone_ShoulderStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Tone Mapping"; ui_label = "Shoulder Strength"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip = "Shoulder aggression of the Parametric Filmic operator (scales its\nrational shoulder constant). Neutral for the fixed-constant Filmic\nShoulder and for Reinhard/Extended Reinhard/ACES-Fit. At the joint\nminimum with Toe strength the operator renders the neutral Filmic\nShoulder curve instead."; > = 1.0;
uniform float EFX_ColorTone_ToeStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Tone Mapping"; ui_label = "Toe Strength"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip = "Toe depth of the Parametric Filmic operator (scales its shadow\nconstant). Neutral for the other operators. At the joint minimum with\nShoulder strength the operator renders the neutral Filmic Shoulder\ncurve instead."; > = 1.0;
uniform float EFX_ColorTone_AdaptiveToe < __UNIFORM_SLIDER_FLOAT1 ui_category = "Tone Mapping"; ui_label = "Adaptive Toe"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Scene-luma-driven toe scaling: deepens the tonemap toe in bright\nscenes (up to 8x for dramatic shadow crushing) and preserves shadow\ndetail in dark scenes. 0 (the default) keeps the static toe; 1 applies\nthe full scene-adaptive toe scaling."; > = 0.0;
uniform int EFX_ColorTone_TMPiecewiseHeader < ui_type = "radio"; ui_category = "Tone Mapping"; ui_label = " "; ui_text = "\nTone Mapping : Piecewise Filmic"; ui_tooltip = "Section label, not a functional control: the settings below (if any)\nare specific to the Piecewise Filmic tone-mapping operator. This\nheader is inert and has no effect on the image."; > = 0;
uniform float EFX_ColorTone_PiecewiseToeStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Tone Mapping"; ui_label = "Piecewise Toe Strength"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip = "Piecewise Filmic toe strength: controls the darkness of the toe\nregion. 1 (the default) is linear from 0 to the toe length; values\nabove 1 crush the toe (darker shadows, pow(t, strength)); values below\n1 harden the toe toward a step function at the toe length. Only\nconsumed by the Piecewise Filmic operator (index 7)."; > = 1.0;
uniform float EFX_ColorTone_PiecewiseToeLength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Tone Mapping"; ui_label = "Piecewise Toe Length"; ui_min = 0.0; ui_max = 0.5; ui_step = 0.01; ui_tooltip = "Piecewise Filmic toe length: how far the toe extends into the midtones\n(0 = no toe, 0.5 = toe reaches mid-gray). Only consumed by the\nPiecewise Filmic operator (index 7)."; > = 0.1;
uniform float EFX_ColorTone_PiecewiseShoulderLength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Tone Mapping"; ui_label = "Piecewise Shoulder Length"; ui_min = 0.5; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Piecewise Filmic shoulder length: where the shoulder begins (0.5 =\nshoulder from mid-gray, 1.0 = shoulder at whitepoint only). Only\nconsumed by the Piecewise Filmic operator (index 7)."; > = 0.8;
uniform float EFX_ColorTone_PiecewiseShoulderStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Tone Mapping"; ui_label = "Piecewise Shoulder Strength"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip = "Piecewise Filmic shoulder strength: controls the highlight compression\n(0 = linear, 1 = standard, 2 = hard shoulder). Only consumed by the\nPiecewise Filmic operator (index 7)."; > = 1.0;
uniform float EFX_ColorTone_PiecewiseShoulderAngle < __UNIFORM_SLIDER_FLOAT1 ui_category = "Tone Mapping"; ui_label = "Piecewise Shoulder Angle"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Piecewise Filmic shoulder angle: the overshoot past the whitepoint (0\n= no overshoot, 1 = maximum overshoot for a soft highlight roll-off).\nOnly consumed by the Piecewise Filmic operator (index 7)."; > = 0.0;


// Color Grading controls are ordered by visual impact: the master switch,
// Film Look preset and strength, then global contrast, saturation, gamma,
// temperature, tint and vibrance. Specialized corrections follow in the
// subgroup order Lift Gamma Gain, Split Tone, Lab Shift and Hue Palette.
// Gamut Mapping belongs to Lab Shift and is applied as the final grading step.
// ---------------------------------------------------------------------------
uniform bool EFX_ColorTone_UseColorGrading < ui_category = "Color Grading"; ui_label = "Enable Color Grading"; ui_tooltip = "Master switch of the whole Color Grading stage. When unchecked\n(default), ALL color grading calculations are circumvented wherever\ntechnically feasible: the contrast, gamma, temperature/tint,\nshadow/midtone/highlight color, saturation, vibrance, hue-palette and\nfilm-look transforms are skipped and gamut mapping (the final grading\noperation) does not run. Checked, the stage is fully operational. The\ngrading-dependent diagnostics (Color-Grading Transform, Gamut-Mapping\nSignal, Film-Look Contribution) keep computing while it is off so the\nstage can be tuned before enabling.";  ui_category_closed = 1;> = false;

uniform int EFX_ColorTone_FilmLook < ui_category = "Color Grading"; ui_label = "Film Look"; ui_type = "combo"; ui_items = "Off\0Agfa Precisa 100\0Agfa Ultra Color 100\0Agfa Vista 200\0Fuji 160C\0Fuji 3510 Print\0Fuji 400H\0Fuji 800Z\0Fuji Astia 100F\0Fuji FP 100C\0Fuji Provia 100F\0Fuji Provia 400F\0Fuji Provia 400X\0Fuji Sensia 100\0Fuji Superia 1600\0Fuji Superia 400\0Fuji Superia 800\0Fuji Superia HG 1600\0Fuji Superia Reala 100\0Fuji Superia X-Tra 800\0Fuji Velvia 100\0Fuji Velvia 50\0Fuji X-Trans III Astia\0Fuji X-Trans III Classic Chrome\0Fuji X-Trans III Pro Neg Hi\0Fuji X-Trans III Pro Neg Std\0Fuji X-Trans III Provia\0Fuji X-Trans III Sepia\0Fuji X-Trans III Velvia\0Jodak Ektachrome 100VS\0Kodak 2383 Print\0Kodak 2393 Print\0Kodak E-100 GX Ektachrome 100\0Kodak Ektar 100\0Kodak Elite 100 Xpro\0Kodak Elite Chrome 200\0Kodak Elite Chrome 400\0Kodak Elite Color 200\0Kodak Elite Color 400\0Kodak Kodachrome 200\0Kodak Kodachrome 25\0Kodak Kodachrome 64\0Kodak Portra 160\0Kodak Portra 400\0Kodak Portra 800\0Lomography Redscale 100\0Lomography X-Pro Slide 200\0Polaroid 669\0Polaroid 690\0Polaroid PX-680\0Polaroid PX-70\0Polaroid Polachrome\0Polaroid Time Zero Expired\0"; ui_tooltip = "Creative film grades: 52 film-stock emulation looks baked from .cube\n3D LUTs into one packed panel atlas and sampled trilinearly in the\ndisplay-referred domain, selected by this combo, weighted by Film Look\nStrength and reported by the Film-Look Contribution debug view. Off\ndisables the film-look stage entirely. The combo lists every stock in\nthe collection (Agfa, Fuji, Kodak, Lomography and Polaroid families)."; > = 0;

uniform float EFX_ColorTone_FilmLookStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Film Look Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Mix of the selected film-look LUT grade into the graded image; 0\nbypasses the look."; > = 0.75;

uniform float EFX_ColorTone_Contrast < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Contrast"; ui_min = 0.5; ui_max = 2.0; ui_step = 0.05; ui_tooltip = "S-curve contrast around the pivot: values above 1 blend toward the\ncanonical smoothstep contrast curve, values below 1 flatten toward the\npivot. Applied per channel. Only active while 'Use color grading' is\nchecked."; > = 1.0;

uniform float EFX_ColorTone_Saturation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Saturation"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip = "Mix between the color and its luminance: 0 is monochrome, 1 unchanged,\n2 doubled saturation."; > = 1.0;

uniform float EFX_ColorTone_Gamma < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Gamma"; ui_min = 0.5; ui_max = 2.0; ui_step = 0.05; ui_tooltip = "Display gamma correction of the graded result; values above 1 brighten\nthe midtones."; > = 1.0;

uniform float EFX_ColorTone_Temperature < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Color Temperature"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Warm/cool white-balance axis: positive warms (red up, blue down),\nnegative cools. Linear channel-gain approximation of the Kelvin axis -\nnot a full white-point transform."; > = 0.0;

uniform float EFX_ColorTone_Tint < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Tint"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Green/magenta axis: positive shifts toward green, negative toward\nmagenta."; > = 0.0;

uniform float EFX_ColorTone_Vibrance < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Vibrance"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Saturation-weighted chroma boost: the less saturated a pixel already\nis, the more it gains, so already-vivid content is preserved. Negative\nvalues desaturate, pulling muted content toward gray first while vivid\ncontent stays protected."; > = 0.0;

uniform float3 EFX_ColorTone_VibranceBalance < ui_category = "Color Grading"; ui_label = "Vibrance Balance"; ui_type = "color"; ui_tooltip = "Per-channel weighting of the Vibrance dial (the RGB-balance\nrefinement): neutral white (1,1,1) applies the vibrance mix uniformly;\nlowering a channel protects that channel's content from the chroma\nboost - useful for skin tones (lower green/red) or brand colors.\nChannels are clamped at zero, never inverted."; > = float3(1.0, 1.0, 1.0);

uniform int EFX_ColorTone_LGGHeader < ui_type = "radio"; ui_category = "Color Grading"; ui_label = " "; ui_text = "\nColor Grading : Lift Gamma Gain"; ui_tooltip = "Section label, not a functional control. The settings below configure\nlift gamma gain."; > = 0;

uniform float3 EFX_ColorTone_LiftColor < ui_type = "color"; ui_category = "Color Grading"; ui_label = "Lift Color"; ui_tooltip = "LiftGammaGain shadow tint: the per-channel RGB color added to the\nshadows via the ASC-CDL slope-offset-power form. Neutral gray (0.5) at\nstrength 0 leaves the image unchanged."; > = float3(0.5, 0.5, 0.5);

uniform float3 EFX_ColorTone_GammaColor < ui_type = "color"; ui_category = "Color Grading"; ui_label = "Gamma Color"; ui_tooltip = "LiftGammaGain midtone tint: the per-channel RGB gamma shift for the\nmidtones. Neutral gray (0.5) at strength 0 leaves the image unchanged."; > = float3(0.5, 0.5, 0.5);

uniform float3 EFX_ColorTone_GainColor < ui_type = "color"; ui_category = "Color Grading"; ui_label = "Gain Color"; ui_tooltip = "LiftGammaGain highlight tint: the per-channel RGB gain for the\nhighlights. Neutral gray (0.5) at strength 0 leaves the image\nunchanged."; > = float3(0.5, 0.5, 0.5);

uniform float EFX_ColorTone_LGGStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "LGG Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "LiftGammaGain master strength: 0 (the default) bypasses the LGG stage;\n1 applies the full per-channel RGB lift/gamma/gain color grading."; > = 0.0;

uniform int EFX_ColorTone_SplitToneHeader < ui_type = "radio"; ui_category = "Color Grading"; ui_label = " "; ui_text = "\nColor Grading : Split Tone"; ui_tooltip = "Section label, not a functional control. The settings below configure\nsplit tone."; > = 0;

uniform float3 EFX_ColorTone_ShadowColor < ui_category = "Color Grading"; ui_label = "Shadow Color"; ui_type = "color"; ui_tooltip = "Multiplicative split-tone color for the shadow band (band weights are\nsmooth luminance windows). Neutral white disables the band."; > = float3(1.0, 1.0, 1.0);

uniform float EFX_ColorTone_ShadowExposure < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Shadow Exposure"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Per-zone exposure for the shadow band (shadows/midtones/highlights):\nbrightens or darkens the shadows independently of midtones and\nhighlights. 0 (the default) is neutral."; > = 0.0;

uniform float EFX_ColorTone_ShadowContrast < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Shadow Contrast"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip = "Per-zone contrast for the shadow band (shadows/midtones/highlights).\n1.0 (the default) is neutral."; > = 1.0;

uniform float3 EFX_ColorTone_MidtoneColor < ui_category = "Color Grading"; ui_label = "Midtone Color"; ui_type = "color"; ui_tooltip = "Multiplicative split-tone color for the midtone band. Neutral white\ndisables the band."; > = float3(1.0, 1.0, 1.0);

uniform float EFX_ColorTone_MidtoneExposure < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Midtone Exposure"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Per-zone exposure for the midtone band (shadows/midtones/highlights).\n0 (the default) is neutral."; > = 0.0;

uniform float EFX_ColorTone_MidtoneContrast < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Midtone Contrast"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip = "Per-zone contrast for the midtone band (shadows/midtones/highlights).\n1.0 (the default) is neutral."; > = 1.0;

uniform float3 EFX_ColorTone_HighlightColor < ui_category = "Color Grading"; ui_label = "Highlight Color"; ui_type = "color"; ui_tooltip = "Multiplicative split-tone color for the highlight band. Neutral white\ndisables the band."; > = float3(1.0, 1.0, 1.0);

uniform float EFX_ColorTone_HighlightExposure < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Highlight Exposure"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Per-zone exposure for the highlight band\n(shadows/midtones/highlights). 0 (the default) is neutral."; > = 0.0;

uniform float EFX_ColorTone_HighlightContrast < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Highlight Contrast"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip = "Per-zone contrast for the highlight band\n(shadows/midtones/highlights). 1.0 (the default) is neutral."; > = 1.0;

uniform float EFX_ColorTone_SplitBalance < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Split-Tone Balance"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Split-tone zone balance: shifts the shadow/highlight zone boundary.\nPositive values widen the highlight zone (more of the frame gets the\nhighlight tint); negative values widen the shadow zone. 0 (the\ndefault) keeps the default zone boundaries."; > = 0.0;

uniform int EFX_ColorTone_LabShiftHeader < ui_type = "radio"; ui_category = "Color Grading"; ui_label = " "; ui_text = "\nColor Grading : Lab Shift"; ui_tooltip = "Section label, not a functional control. The settings below configure\nlab shift."; > = 0;

uniform float EFX_ColorTone_LabA < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Lab a* (Green-Red)"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.02; ui_tooltip = "CIE Lab a* axis adjustment: shifts the green-red axis in perceptually\nuniform Lab color space (positive = toward red, negative = toward\ngreen). Unlike RGB Temperature, Lab shifts are brightness-independent\n(the same perceptual magnitude at all brightness levels). 0 (the\ndefault) is neutral."; > = 0.0;

uniform float EFX_ColorTone_LabB < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Lab b* (Blue-Yellow)"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.02; ui_tooltip = "CIE Lab b* axis adjustment: shifts the blue-yellow axis in\nperceptually uniform Lab color space (positive = toward yellow,\nnegative = toward blue). 0 (the default) is neutral."; > = 0.0;

uniform float EFX_ColorTone_GamutCompression < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Gamut Mapping"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Luminance-preserving gamut mapping, applied as the final grading\noperation before the LUT stage: compresses out-of-range chroma toward\nthe luminance axis after grading; 0 lets channels clip independently."; > = 0.0;

uniform int EFX_ColorTone_HuePaletteHeader < ui_type = "radio"; ui_category = "Color Grading"; ui_label = " "; ui_text = "\nColor Grading : Hue Palette"; ui_tooltip = "Section label, not a functional control. The settings below configure\nhue palette."; > = 0;

uniform float EFX_ColorTone_HueRedSaturation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Red Saturation"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Hue Palette, red band: shifts the saturation of red-keyed content\nproportionally (0 neutral, +1 pushes the band toward full saturation,\n-1 drains it toward gray)."; > = 0.0;

uniform float EFX_ColorTone_HueRedExposure < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Red Exposure"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Hue Palette, red band: exposure gain of red-keyed content in stops (0\nneutral, +1 about +2 stops, -1 about -2 stops)."; > = 0.0;

uniform float EFX_ColorTone_HueOrangeSaturation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Orange Saturation"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Hue Palette, orange band: shifts the saturation of orange-keyed\ncontent proportionally (0 neutral, +1 pushes the band toward full\nsaturation, -1 drains it toward gray)."; > = 0.0;

uniform float EFX_ColorTone_HueOrangeExposure < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Orange Exposure"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Hue Palette, orange band: exposure gain of orange-keyed content in\nstops (0 neutral, +1 about +2 stops, -1 about -2 stops)."; > = 0.0;

uniform float EFX_ColorTone_HueYellowSaturation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Yellow Saturation"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Hue Palette, yellow band: shifts the saturation of yellow-keyed\ncontent proportionally (0 neutral, +1 pushes the band toward full\nsaturation, -1 drains it toward gray)."; > = 0.0;

uniform float EFX_ColorTone_HueYellowExposure < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Yellow Exposure"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Hue Palette, yellow band: exposure gain of yellow-keyed content in\nstops (0 neutral, +1 about +2 stops, -1 about -2 stops)."; > = 0.0;

uniform float EFX_ColorTone_HueGreenSaturation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Green Saturation"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Hue Palette, green band: shifts the saturation of green-keyed content\nproportionally (0 neutral, +1 pushes the band toward full saturation,\n-1 drains it toward gray)."; > = 0.0;

uniform float EFX_ColorTone_HueGreenExposure < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Green Exposure"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Hue Palette, green band: exposure gain of green-keyed content in stops\n(0 neutral, +1 about +2 stops, -1 about -2 stops)."; > = 0.0;

uniform float EFX_ColorTone_HueAquaSaturation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Aqua Saturation"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Hue Palette, aqua band: shifts the saturation of aqua-keyed content\nproportionally (0 neutral, +1 pushes the band toward full saturation,\n-1 drains it toward gray)."; > = 0.0;

uniform float EFX_ColorTone_HueAquaExposure < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Aqua Exposure"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Hue Palette, aqua band: exposure gain of aqua-keyed content in stops\n(0 neutral, +1 about +2 stops, -1 about -2 stops)."; > = 0.0;

uniform float EFX_ColorTone_HueBlueSaturation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Blue Saturation"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Hue Palette, blue band: shifts the saturation of blue-keyed content\nproportionally (0 neutral, +1 pushes the band toward full saturation,\n-1 drains it toward gray)."; > = 0.0;

uniform float EFX_ColorTone_HueBlueExposure < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Blue Exposure"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Hue Palette, blue band: exposure gain of blue-keyed content in stops\n(0 neutral, +1 about +2 stops, -1 about -2 stops)."; > = 0.0;

uniform float EFX_ColorTone_HuePurpleSaturation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Purple Saturation"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Hue Palette, purple band: shifts the saturation of purple-keyed\ncontent proportionally (0 neutral, +1 pushes the band toward full\nsaturation, -1 drains it toward gray)."; > = 0.0;

uniform float EFX_ColorTone_HuePurpleExposure < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Purple Exposure"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Hue Palette, purple band: exposure gain of purple-keyed content in\nstops (0 neutral, +1 about +2 stops, -1 about -2 stops)."; > = 0.0;

uniform float EFX_ColorTone_HueMagentaSaturation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Magenta Saturation"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Hue Palette, magenta band: shifts the saturation of magenta-keyed\ncontent proportionally (0 neutral, +1 pushes the band toward full\nsaturation, -1 drains it toward gray)."; > = 0.0;

uniform float EFX_ColorTone_HueMagentaExposure < __UNIFORM_SLIDER_FLOAT1 ui_category = "Color Grading"; ui_label = "Magenta Exposure"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Hue Palette, magenta band: exposure gain of magenta-keyed content in\nstops (0 neutral, +1 about +2 stops, -1 about -2 stops)."; > = 0.0;


// ---------------------------------------------------------------------------
// Shared framework systems. Order: Blending -> Film Grain -> Depth Buffer ->
// Debanding & Dithering -> Debug. Each group resolves through the centralized
// EchelonFX kernel contract with its own Override toggle first; disabling an
// override inherits the framework globals, enabling it uses the local values
// (stored local values are never destroyed by switching). This effect carries
// NO Chromatic Aberration group: it is not a chromatic-aberration-capable

// ---------------------------------------------------------------------------
uniform bool EFX_ColorTone_OverrideBlend < ui_category = "Blending"; ui_category_toggle = 1; ui_label = "Override Blending Mode"; ui_tooltip = "When enabled, uses its own Blend Mode and Opacity, restricted to the\nareas where this effect's tone-mapping and color-grading are active\n(the colorTone presence factor). Blending is implicitly active for\nthis effect regardless of the framework's Blending settings. When\ndisabled, the global full-screen Blending settings from\nEchelonFX_Framework.fx apply.";  ui_category_closed = 1;> = false;
uniform int EFX_ColorTone_Blend < ui_category = "Blending"; ui_label = "Blend Mode"; ui_type = "combo"; ui_items = "Normal\0Add\0Screen\0Multiply\0Overlay\0Soft Light\0Hard Light\0Difference\0Lighten\0Darken\0Color Dodge\0Color Burn\0Exclusion\0Hue\0Saturation\0Color\0Luminosity\0Linear Burn\0Linear Dodge\0Vivid Light\0Linear Light\0Pin Light\0Hard Mix\0"; ui_tooltip = "Composite method for the display-transformed result: Normal composites\nthe result through the effect's own regional composition; Add through\nDarken are the classic per-channel blends; Color Dodge through Hard\nMix extend the set with the Photoshop-style separable equations and\nthe W3C non-separable Hue/Saturation/Color/Luminosity modes."; > = 0;
uniform float EFX_ColorTone_Opacity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Blending"; ui_label = "Opacity"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Final mix between the game image and the processed result."; > = 1.0;

// Film Grain group (Override toggle first; the local grain rides this effect's
// own output inside its region while ON - the framework's global full-screen
// grain pass covers the frame while OFF).
uniform bool EFX_ColorTone_OverrideGrain < ui_category = "Film Grain"; ui_category_toggle = 1; ui_label = "Override Film Grain"; ui_tooltip = "When enabled, this effect applies its own film grain (the settings\nbelow) restricted to the areas or regions where this effect is active,\nlayered on top of the framework's global full-screen grain pass. When\ndisabled, no local grain is applied here and the frame inherits the\nframework's global Film Grain settings.";  ui_category_closed = 1;> = false;
uniform int EFX_ColorTone_Grain < ui_category = "Film Grain"; ui_label = "Implementation"; ui_type = "combo"; ui_items = "None\0Emulsion\0Digital Sensor\0Energy Conservative\0Rotated Perlin\0Gaussian Multiplicative\0Density Perlin\0Quantized Halide\0Simplex Gradient\0Correlated Grain\0"; ui_tooltip = "LOCAL grain synthesis method, only active when Override Film Grain is\nenabled - the same shared EFX_Grain_Apply family the framework's Film\nGrain Implementation routes to (Emulsion value-noise cells, Digital\nSensor gaussians, Energy Conservative white noise, Rotated Perlin\nfields, Gaussian Multiplicative gain, Density Perlin, Quantized\nHalide, Simplex Gradient)."; > = 0;
uniform float EFX_ColorTone_GrainAmount < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Film Grain Amount"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "LOCAL override of the framework's Film Grain Amount - only active when\nOverride Film Grain is enabled. Strength of the grain (0 bypasses\nbefore any noise evaluation)."; > = 0.0;
uniform float EFX_ColorTone_GrainSize < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Film Grain Size"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.05; ui_tooltip = "LOCAL override of the framework's Film Grain Size - only active when\nOverride Film Grain is enabled. Grain cell size in pixels."; > = 1.0;
uniform float EFX_ColorTone_GrainAnchor < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Anchor"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "LOCAL override of the framework's Grain Anchor - only active when\nOverride Film Grain is enabled. The luminance the grain response is\ncentered on."; > = 0.18;
uniform float EFX_ColorTone_GrainShadowReach < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Shadow Reach"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "LOCAL override of the framework's Grain Shadow Reach - only active\nwhen Override Film Grain is enabled. How far below the anchor the\ngrain response fades out."; > = 0.18;
uniform float EFX_ColorTone_GrainHighlightReach < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Highlight Reach"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "LOCAL override of the framework's Grain Highlight Reach - only active\nwhen Override Film Grain is enabled. How far above the anchor the\ngrain response fades out."; > = 0.5;
uniform float EFX_ColorTone_GrainDecorrelation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Color Decorrelation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "LOCAL override of the framework's Grain Color Decorrelation - only\nactive when Override Film Grain is enabled. Mix between monochrome\ngrain and independent per-channel dye-layer grain."; > = 0.0;

uniform bool EFX_ColorTone_OverrideDepth < ui_category = "Depth Buffer"; ui_category_toggle = 1; ui_label = "Override Depth Buffer"; ui_tooltip = "When enabled, uses its own Depth Buffer settings, restricted to the\nareas where this effect's tone-mapping and color-grading are active\n(the colorTone presence factor). Depth is implicitly active for this\neffect regardless of the framework's Depth Detection toggle. When\ndisabled, the global full-screen settings from EchelonFX_Framework.fx\napply.";  ui_category_closed = 1;> = false;
uniform int EFX_ColorTone_DepthLayer < ui_category = "Depth Buffer"; ui_label = "Depth Range"; ui_type = "combo"; ui_items = "Full Screen\0Foreground\0Midground\0Background\0Midground + Background\0Custom Range\0"; ui_tooltip = "Limits where the processed result contributes, in ReShade normalized\nlinearized depth. Because every stage here is a global color\ntransform, the mask controls only the final contribution. Full Screen\npreserves full-frame behavior at zero extra cost; Foreground,\nMidground and Background gate the effect to one depth third of the\nscene; Custom Range uses the two sliders below. The near and far\nlayers are the culling points; Culling softness widens them into a\nsmooth transition."; > = 0;
uniform float EFX_ColorTone_DepthNear < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Near Depth Layer"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip = "Near culling point for the Custom Range preset, in normalized\nlinearized depth (0 = near plane). Ignored by the other presets."; > = 0.0;
uniform float EFX_ColorTone_DepthFar < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Far Depth Layer"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip = "Far culling point for the Custom Range preset, in normalized\nlinearized depth (1 = far plane / sky). Ignored by the other presets."; > = 1.0;
uniform float EFX_ColorTone_DepthCull < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Culling Softness"; ui_min = 0.0; ui_max = 0.25; ui_step = 0.005; ui_tooltip = "Width of the smooth transition at both culling points. 0 produces a\nhard step; larger values feather the near/far boundaries so the gate\nnever shows as a visible edge."; > = 0.02;

// Debanding & Dithering group (Override toggle first; inherits the framework globals while OFF).
uniform bool EFX_ColorTone_OverrideDD < ui_category = "Debanding & Dithering"; ui_category_toggle = 1; ui_label = "Override Debanding & Dithering"; ui_tooltip = "When enabled, uses its own Debanding & Dithering settings, restricted\nto the areas where this effect's tone-mapping and color-grading are\nactive (the colorTone presence factor; outside them the composite\npasses through untouched). DD is implicitly active for this effect\n(the local modes apply even if the framework's modes are Off). When\ndisabled, the global full-screen settings from EchelonFX_Framework.fx\napply.";  ui_category_closed = 1;> = false;
uniform int EFX_ColorTone_DebandMode < ui_category = "Debanding & Dithering"; ui_label = "Debanding System"; ui_type = "combo"; ui_items = "Off\0Standard\0Advanced\0"; ui_tooltip = "Per-effect counterpart of the framework's 'Debanding system' selector,\napplied to this effect's composite output only while 'Override\nDebanding & Dithering' is enabled. Off costs nothing; Standard runs\none neighborhood pass at the resolved sampling quality; Advanced runs\ntwo passes, the second at a doubled radius, for wider banding steps.\nThe acceptance threshold is bit-depth aware, edges and detail above\nthe threshold are preserved, and the stage is skipped entirely while\nboth systems are Off."; > = 0;
uniform float EFX_ColorTone_DebandStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Debanding Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Per-effect counterpart of the framework's 'Debanding strength' slider:\nhow far threshold-accepted neighborhood evidence may pull this\neffect's output toward the local average. Applies only while 'Override\nDebanding & Dithering' is enabled."; > = 0.75;
uniform float EFX_ColorTone_DebandThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Banding Detection Threshold"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.05; ui_tooltip = "Per-effect counterpart of the framework's 'Banding detection\nthreshold' slider, in LSB units of the resolved output bit depth:\nsamples within this distance count as banding evidence, anything\nbeyond is preserved as detail. Applies only while 'Override Debanding\n& Dithering' is enabled."; > = 1.0;
uniform int EFX_ColorTone_DebandSampling < ui_category = "Debanding & Dithering"; ui_label = "Sampling Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip = "Per-effect counterpart of the framework's 'Sampling quality' selector:\nPerformance and Balanced sample 4 taps in one iteration, Quality and\nUltra run two iterations (8 taps) with Ultra fading acceptance\nsmoothly. Global follows the shared quality level of the 'EchelonFX |\nFramework' effect. Applies only while 'Override Debanding & Dithering'\nis enabled."; > = 4;
uniform int EFX_ColorTone_DitherMode < ui_category = "Debanding & Dithering"; ui_label = "Dithering System"; ui_type = "combo"; ui_items = "Off\0Ordered\0Blue Noise\0"; ui_tooltip = "Per-effect counterpart of the framework's 'Dithering system' selector,\napplied to this effect's composite output after debanding: Off,\nOrdered (deterministic 8x8 Bayer) or Blue Noise (the framework-shared\noriginal high-pass-ranked dither tile, point-sampled and tiled). Both\nare temporally stable and bounded to half an LSB of the resolved\noutput bit depth. Applies only while 'Override Debanding & Dithering'\nis enabled."; > = 0;
uniform float EFX_ColorTone_DitherStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Dithering Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Per-effect counterpart of the framework's 'Dithering strength' slider:\n1.0 is the classic full-scale dither (+/- 0.5 LSB of the resolved\noutput bit depth). Applies only while 'Override Debanding & Dithering'\nis enabled."; > = 1.0;
uniform int EFX_ColorTone_OutputBitDepth < ui_category = "Debanding & Dithering"; ui_label = "Output Bit Depth"; ui_type = "combo"; ui_items = "Auto\06-bit\08-bit\010-bit\016-bit\0"; ui_tooltip = "Per-effect counterpart of the framework's 'Output bit depth' selector:\nAuto resolves through ReShade's runtime color-space macros (reported\nback-buffer depth, 10 bits on the HDR10 encodings, half an FP16\nmantissa step on scRGB); the manual entries override the detection.\nApplies only while 'Override Debanding & Dithering' is enabled."; > = 0;

uniform int EFX_ColorTone_Debug < ui_category = "Debug"; ui_label = "Debug View"; ui_type = "combo"; ui_items = "Normal\0Split Screen A/B\0Raw Effect\0Absolute Difference\0Signed Contribution\0Depth Buffer\0Implementation Identifier\0Tone-Mapping Output\0Color-Grading Transform\0Gamut-Mapping Signal\0LUT Contribution\0Film-Look Contribution\0Banding Detection\0Debanding Contribution\0Dithering Signal\0"; ui_tooltip = "Diagnostic views; 0-5 are the shared EchelonFX debug views (Normal,\nSplit Screen A/B against the framework-captured pristine frame, Raw\nEffect, Absolute Difference, Signed Contribution and the Depth Buffer\nlayer view). 6 identifies the active implementation by a color bar at\nthe bottom of the screen (gray = Off, white = Custom Pipeline, amber =\nLUT-Only). 7 shows the tone-mapping operator output (computed for the\nview even while LUT-Only bypasses the stage, so the curve can be tuned\nbefore switching), 8 the color-grading transform delta, 9 the\ngamut-mapping signal, 10 the LUT contribution and 11 the film-look\ncontribution. The exposure and HDR reconstruction diagnostics live in\nthe dedicated 'EchelonFX | HDR' effect. Views 12-14 show the shared\nDebanding & Dithering diagnostics: 12 Banding Detection, 13 Debanding\nContribution and 14 Dithering Signal. Debug views never modify\nsettings or the non-debug rendering path.";  ui_category_closed = 1;> = 0;

// ---------------------------------------------------------------------------
// Film looks: the ONLY available options are the Film Look LUT collection
// 52 film-stock emulations baked from the.cube 3D LUT
// collection into one packed RGBA8 panel atlas, fetched trilinearly and mixed

// their entries replaced by the updated collection. The selector is uniform
// for the entire draw; the atlas fetch adds two texture taps (one per z
// slice) only while a LUT look is selected.
// ---------------------------------------------------------------------------

// ---------------------------------------------------------------------------
// (updated) - Film Look LUT atlas. 52 film-stock.cube 3D LUTs
// (13x13x13, domain [0,1]) baked into one RGBA8 panel atlas: each look
// occupies a 52x52 panel (4x4 tiles of 13px), panels stacked vertically in
// combo order (look index 1 -> row 0, 52 -> row 51). The tile encoding and the fetch
// mirror the generated EchelonFX_LUTCatalog convention (r fastest, then g,
// then the slice index; bilinear in-tile interpolation plus a slice lerp),
// so the LUT looks sample exactly like the catalog's own LUT profiles.
// Emitted by the Film Look atlas converter; provenance:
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

    // (updated) - the Film Look LUT collection: the Film Look

    // grades - Print Contrast, Bleach Bypass, Teal & Amber, Silver Retention
    // and Night Exterior - were removed and their entries replaced by the
    // updated LUT collection). Look 0 (Off) bypasses; looks 1..COUNT fetch
    // the packed atlas trilinearly, weighted by the same Film Look Strength
    // mix below. The out-of-atlas guard collapses hand-edited presets beyond
    // the collection to the identity (the same out-of-contract policy the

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
float3 EFX_ColorTone_LUTFetch(float3 color, uint profile, int quality)
{
#if EFX_CATALOG_LUT_DIRECT_AVAILABLE
    if (EFX_ColorTone_LUTSource == 1) return EFX_Catalog_LUTSampleDirect(color, profile, quality);
#endif
    return EFX_Catalog_LUTSample(color, profile, quality);
}
float3 EFX_ColorTone_ApplyLUT(float3 color, int dispatchQuality)
{
    if (EFX_ColorTone_LUTProfile == 0 || EFX_ColorTone_LUTStrength <= 0.0) return color;
    int q = dispatchQuality;
    if (EFX_ColorTone_LUTInterpolation == 1) q = max(q, 1); // force linear at every tier
    else if (EFX_ColorTone_LUTInterpolation == 2) q = 0;    // force point (nearest voxel of the smallest detected tier)
    float3 inDomain = saturate(color);
    float3 lut = EFX_ColorTone_LUTFetch(inDomain, (uint)EFX_ColorTone_LUTProfile, q);
    // Tetrahedral sharpening (the REGRADE lineage, applied as a one-extra-fetch
    // Laplacian sharpen on the trilinear result): reduces the trilinear
    // smoothing by pushing the result toward the nearest voxel. Not a full
    // tetrahedral barycentric interpolation (that requires 4 catalog voxel
    // fetches), but captures the sharpening benefit at the cost of one extra
    // catalog sample of the dispatched tier.
    if (EFX_ColorTone_LUTInterpolation == 3)
    {
        // Sharpen toward the nearest voxel OF THE DISPATCHED TIER (16/32/64

        // 16-division grid + quality-0 fetch sampled the smallest cube even
        // at Quality/Ultra, blending the coarser 17-point lookup into the
        // 33/65 trilinear result (a resolution downgrade, not sharpening).
        // Single-size custom families clamp every quality to their only
        // tier, so the same-tier fetch stays correct there while the grid
        // division follows the nominal tier.
        float gridDiv = (q >= 3) ? 64.0 : ((q == 2) ? 32.0 : 16.0);
        float3 nearest = round(inDomain * gridDiv) / gridDiv;
        float3 nearestLut = EFX_ColorTone_LUTFetch(saturate(nearest), (uint)EFX_ColorTone_LUTProfile, q);
        lut = lerp(lut, nearestLut, 0.5); // 50% sharpening toward nearest
    }
    float outside = max(max(color.r, max(color.g, color.b)) - 1.0, 0.0);
    if (EFX_ColorTone_LUTDomain == 1)  // Fade outside domain: HDR-expanded energy hands off softly
        lut = lerp(lut, color, saturate(outside * 2.0));
    else if (EFX_ColorTone_LUTDomain == 2) // Extrapolate beyond domain: LUT shapes in-domain, energy passes through
        lut += max(color, 0.0) - inDomain;
    return lerp(color, lut, saturate(EFX_ColorTone_LUTStrength));
}

// ---------------------------------------------------------------------------
// Shared tone mapping operators (all original EchelonFX math; the rational
// shoulder family follows the documented filmic rational-curve constant model).
// ---------------------------------------------------------------------------
float3 EFX_ColorTone_Hable(float3 x, float A, float B, float C, float D, float E, float F)
{
    return ((x * (A * x + C * B) + D * E) / max(x * (A * x + B) + D * F, EFX_EPSILON)) - E / F;
}

// AgX (Base): the Blender 4.x display transform's minimal analytic form.
// Matrices are the documented Blender AgX reference matrices (Rec.2020-derived,
// re-derived from the published LUT-generation references), the sigmoid is
// the display-encoded contrast polynomial fit from the published minimal
// implementations (the "minimal AgX" form adopted by real-time tone
// mappers), and the output is linearized back to display-linear so the result feeds the
// shared grading stages in the same domain as every other operator. The
// transform carries its own middle-gray key (the EV bounds bake the 0.18
// reference), so it is White point neutral by design; the shared Highlight
// roll-off and Tone-mapping strength mix still apply. Look variants (Punchy,
// Golden) are deliberately not duplicated here - the shared Film-Look stage
// provides look shaping for every operator identically. Evaluation form: the
// Filament minimal-AgX shape - the Rec.2020-derived inset/outset matrices
// apply directly to the linear sRGB working color with NO working-gamut
// conversion (Filament's own documented simplification; Blender/three.js
// insert a linear-sRGB <-> Rec.2020 conversion around the matrices, which
// shifts the result slightly - the shipped form is Filament-faithful, and
// the sigmoid + EV bounds + degree-7 fit are coefficient-identical to both).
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

// Piecewise Filmic tonemapper (the Holland lineage, simplified): a 3-segment
// power-curve operator with independent toe/mid/shoulder control. The toe
// region (0 to toeLength) uses a power curve; the mid region (toeLength to
// shoulderLength) is linear; the shoulder region (shoulderLength to 1+)
// uses a power curve with optional overshoot. The junctions are C0-continuous
// (the simplified form; the full Holland solver adds C1-continuity).
float3 EFX_ColorTone_Piecewise(float3 x)
{
    float toeLen = saturate(EFX_ColorTone_PiecewiseToeLength);
    float shldrLen = saturate(max(EFX_ColorTone_PiecewiseShoulderLength, toeLen + 0.01));
    float toeStr = max(EFX_ColorTone_PiecewiseToeStrength, 0.01);
    float shldrStr = max(EFX_ColorTone_PiecewiseShoulderStrength, 0.01);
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
            // keeps t in [0, 1] for non-negative c) and defines the power curve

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
            float sh = 1.0 - pow(1.0 - saturate(t), shldrStr);
            y[i] = lerp(shldrLen, 1.0, sh);
            // Overshoot: a bump above 1 that decays back.
            if (angle > 0.0 && t > 0.0 && t < 1.0)
                y[i] += angle * 0.15 * sin(t * 3.14159) * (1.0 - t);
        }
    }
    return y;
}

float3 EFX_ColorTone_ToneMap(float3 inputColor, int op)
{
    // Off (operator 0) bypasses the whole stage at zero cost, exactly like a
    // zeroed strength mix; no curve, remap, key, roll-off or desaturation runs.
    // The operator arrives as a parameter so the composite and the

    // Tone Mapping Implementation selector under Custom Pipeline now exposes
    // every operator directly).
    if (op <= 0 || EFX_ColorTone_TMStrength <= 0.0) return inputColor;
    // SOTA: linear-light tone mapping (the EFX_ToLinearHDR/EFX_FromLinearHDR
    // contract). The tone-mapping operators (Reinhard, Extended Reinhard,
    // ACES-Fit, Parametric Filmic, AgX, Piecewise Filmic, Filmic Shoulder)
    // are all designed for LINEAR-light input - the ACES reference's 0.18
    // middle gray is a linear value, the Reinhard x/(1+x) form is the
    // canonical linear-domain tonemap, and the Hable rational's shoulder

    // applied the operators to gamma-encoded values, which pre-compressed
    // the highlight rolloff (the gamma curve's pow(2.2) shape compresses
    // highlights before the operator sees them, so the operator's shoulder
    // lands too early) and shifted the middle-gray key (0.18 sRGB is much
    // brighter than 0.18 linear). On scRGB / HDR10 back buffers the shared
    // EFX_ToLinearHDR pair is the identity (EFX_BUFFER_IS_HDR - no gamma is
    // applied to already-correct content); the sRGB back-buffer path (the
    // LDR contract) gets the proper pow(2.2) round-trip so the operators
    // resolve the physically-correct tonemap shape. The round-trip closes
    // at the tail: the tonemapped result is converted back to the display
    // domain before the highlight roll-off and the strength mix, so the
    // lerp with the original sRGB inputColor blends values in the same
    // encoding.
    float3 x = EFX_ToLinearHDR(max(inputColor, 0.0));
    float black = saturate(EFX_ColorTone_BlackLevel);
    if (black > 0.0) x = max((x - black) / max(1.0 - black, 1.0e-4), 0.0);
    x *= 0.5 / max(EFX_ColorTone_MiddleGray, 0.05); // middle gray re-keys the curve
    float wp = max(EFX_ColorTone_WhitePoint, 0.5);
    // White Point re-key for the four fixed reference transforms (Reinhard,
    // ACES-Fit, AgX (Base), Piecewise Filmic): their curves are calibrated at
    // the neutral 4.0 anchor, so the shared White Point scales the linear
    // input range instead (4.0 = neutral, lower re-keys the shoulder earlier,
    // higher extends the linear reach). The three white-normalized operators
    // (Filmic Shoulder, Extended Reinhard, Parametric Filmic) consume the
    // White Point through their own curve normalization below, so they do not
    // double-apply the re-key.
    if (op == 2 || op == 4 || op == 6 || op == 7)
        x *= wp / 4.0;
    float3 y;
    if (op == 2)
        y = x / (1.0 + x); // Reinhard (white point neutral, documented)
    else if (op == 3)
        y = x * (1.0 + x / (wp * wp)) / (1.0 + x); // Extended Reinhard (canonical Reinhard 2002 Eq 4 form: maps exactly the White point input to white)
    else if (op == 4)
        y = EFX_ColorTone_ACESFit(x); // ACES-Fit (saturating, white point neutral)
    else if (op == 5)
    {
        // Parametric Filmic: shoulder/toe strength drive the rational constants.
        // Both constants zero (both sliders at their joint minimum) flatten the
        // rational curve to a single value - every non-black input would
        // normalize to white and black input would go negative. Resolve that
        // degenerate corner to the neutral Filmic Shoulder constants (the
        // operator-6 curve), mirroring the Middle-gray floor above; identical
        // for every other value the sliders can reach. The D constant (the toe
        // term) additionally carries a tiny positive floor: at toe exactly 0
        // the raw form loses the origin anchor (hable(0) = -E/F < 0 while
        // lim x->0+ = C - E/F > 0), crushing black with a visible step; the
        // floor keeps the curve anchored through the origin and is identical
        // to the raw form for every toe >= 0.005.
        float shoulder = max(EFX_ColorTone_ShoulderStrength, 0.0);
        float toe = max(EFX_ColorTone_ToeStrength, 0.0);
        if (shoulder <= 0.0 && toe <= 0.0) { shoulder = 1.0; toe = 1.0; }
        float toeD = max(0.20 * toe, 1.0e-3); // hoisted shared constant
        // #3 Adaptive toe (the filmic-adaptation lineage):
        // scale the toe depth by the input's luma (bright scenes get deeper
        // toe for shadow contrast). 0 (the default) is bit-identical.
        if (EFX_ColorTone_AdaptiveToe > 0.0)
        {
            float sceneLuma = saturate(EFX_Luma(max(inputColor, 0.0)));
            toeD *= lerp(1.0, 1.0 + 7.0 * EFX_ColorTone_AdaptiveToe, sceneLuma);
        }
        float3 mapped = EFX_ColorTone_Hable(x, 0.22 * shoulder, 0.30, 0.10, toeD, 0.01, 0.30);
        y = mapped / max(EFX_ColorTone_HableScalar(wp, 0.22 * shoulder, 0.30, 0.10, toeD, 0.01, 0.30), EFX_EPSILON);
    }
    else if (op == 6)
        y = EFX_ColorTone_AgX(x); // AgX (Base): fixed display transform, White point neutral
    else if (op == 7)
        y = EFX_ColorTone_Piecewise(x); // Piecewise Filmic (Holland lineage): 3-segment power curve
    else
    {
        // Filmic Shoulder: fixed neutral constants, normalized at the white point.
        y = EFX_ColorTone_Hable(x, 0.22, 0.30, 0.10, 0.20, 0.01, 0.30)
          / max(EFX_ColorTone_HableScalar(wp, 0.22, 0.30, 0.10, 0.20, 0.01, 0.30), EFX_EPSILON);
    }
    // SOTA: close the linear-light round-trip - convert the tonemapped result
    // back to the display domain (sRGB gamma for LDR, identity for scRGB/HDR10)
    // so the highlight roll-off and the strength mix operate in the source's
    // encoding. The conversion is identity on scRGB/HDR10 back buffers.
    y = EFX_FromLinearHDR(max(y, 0.0));
    float roll = saturate(EFX_ColorTone_HighlightRollOff);
    if (roll > 0.0)
    {
        // Extra shoulder compression above mid-white for every operator.
        // Applied in the display domain (sRGB) so the smoothstep thresholds
        // match the perceptual display range.
        float hi = smoothstep(0.5, 1.0, saturate(EFX_Luma(max(y, 0.0))));
        y *= 1.0 - roll * 0.25 * hi * hi;
    }
    return lerp(inputColor, y, saturate(EFX_ColorTone_TMStrength));
}


    // encode/decode pair it consumes - forward references are not legal in
    // ReShade FX.)

// ---------------------------------------------------------------------------
// SOTA: Oklab perceptual color space encode/decode (the Oklab perceptual-
// uniformity lineage, the same matrices EFX_RT_RGBtoOKL/EFX_RT_OKLtoRGB in
// EchelonFX_RayTracing.fxh use). Oklab is the perceptually uniform color
// space by Björn Ottosson, 2020 - the encode converts sRGB to Oklab L/a/b
// via the closed-form LMS-pow-cube-root -> Oklab matrix; the decode inverts
// it (Oklab -> LMS-cube -> sRGB). Negative LMS values are handled via
// sign()*pow(abs(), 1/3) so the cube root is well-defined for negative
// inputs (no NaN). Used by the SOTA saturation step in EFX_ColorTone_Grade
// (perceptual-uniform chroma scaling) and the SOTA highlight desaturation
// in the composite (perceptual chroma rolloff near white). Local to this
// file because ColorTone does not include EchelonFX_RayTracing.fxh (the
// lighting-group header that owns the canonical encode/decode); the
// matrices are coefficient-identical to the canonical form.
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

// The tone-mapping stage body: the resolved operator followed by the SOTA
// Oklab perceptual highlight desaturation (the Oklab perceptual-uniformity
// lineage). The near-white rolloff desaturates in Oklab chroma space
// (perceptually uniform) instead of the shipped RGB luma lerp: at
// Highlight Desaturation 0 the Oklab form is bit-identical to the

// fully collapsed to the Oklab L axis (perceptual gray), which is the SOTA
// "tame colored clipping" target - the RGB form's BT.709 luma left a subtle
// hue shift in the rolloff that the Oklab form eliminates. Consolidated
// into one helper consumed by BOTH the composite stage and the tone-mapping

// verbatim duplicate had to be kept in sync by hand).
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
                float3 lab = EFX_ColorTone_RGBtoOKL(tmSafe);
                lab.y = lerp(lab.y, 0.0, desatAmount);
                lab.z = lerp(lab.z, 0.0, desatAmount);
                result = max(EFX_ColorTone_OKLtoRGB(lab), 0.0);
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
        if (maxc == c.r) h6 = frac((c.g - c.b) / chroma);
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
// Color grading stage. Order: contrast, gamma, temperature/tint,
// shadow/midtone/highlight color, saturation, vibrance, the per-hue palette,
// film look. Gamut mapping runs afterwards as the final grading operation
// (see composite). The filmDelta output feeds the Film-Look Contribution
// debug view only.
// ---------------------------------------------------------------------------
float3 EFX_ColorTone_Grade(float3 inputColor, out float3 filmDelta)
{
    filmDelta = 0.0.xxx;
    float3 c = max(inputColor, 0.0);
    // Contrast: canonical smoothstep S-curve above 1, pivot flattening below.
    // The S-curve is evaluated on the [0,1] domain and the excess energy
    // passes through linearly: extended-range input (the upstream HDR
    // implementations produce real headroom above 1, and Extended Reinhard
    // crosses white) is bounded by identity above the pivot instead of the
    // unbounded quadratic extrapolation c*c (which amplified an 8x highlight
    // to 64x at Contrast 2). Bit-identical for every in-domain value
    // (c - saturate(c) = 0).
    float s = EFX_ColorTone_Contrast;
    float3 cs = saturate(c);
    float3 sc = cs * cs * (3.0 - 2.0 * cs) + (c - cs);
    float3 flattened = 0.5 + (c - 0.5) * 0.5;
    c = (s > 1.0) ? lerp(c, sc, saturate(s - 1.0)) : lerp(c, flattened, saturate(1.0 - s));
    // Gamma.
    c = pow(max(c, 0.0), 1.0 / max(EFX_ColorTone_Gamma, 0.05));
    // Temperature and tint: linear channel-gain axes (documented approximation).
    c *= float3(1.0 + 0.10 * EFX_ColorTone_Temperature, 1.0, 1.0 - 0.10 * EFX_ColorTone_Temperature);
    c *= float3(1.0 - 0.04 * EFX_ColorTone_Tint, 1.0 + 0.08 * EFX_ColorTone_Tint, 1.0 - 0.04 * EFX_ColorTone_Tint);
    // Shadow/midtone/highlight split-tone through smooth luminance band weights.
    float yb = saturate(EFX_Luma(saturate(c)));
    // #4 Split-tone balance (the REGRADE lineage): shift the

    float bal = EFX_ColorTone_SplitBalance * 0.3;
    // `- bal` (not `+ bal`): positive SplitBalance must widen the HIGHLIGHT zone

    // `+ bal` form shifted both bounds upward, widening the shadow zone instead
    // (the exact opposite). The sign flip makes positive bal shift bounds
    // downward (highlight starts sooner) and negative bal shift upward (shadow
    // extends further). Default 0.0 is bit-identical.
    float wShadow = 1.0 - smoothstep(0.05 - bal, 0.55 - bal, yb);
    float wHigh = smoothstep(0.45 - bal, 0.95 - bal, yb);
    float wMid = saturate(1.0 - wShadow - wHigh);
    c = lerp(c, c * EFX_ColorTone_ShadowColor, 0.5 * wShadow);
    c = lerp(c, c * EFX_ColorTone_MidtoneColor, 0.5 * wMid);
    c = lerp(c, c * EFX_ColorTone_HighlightColor, 0.5 * wHigh);
    // Per-zone SMH exposure + contrast (the reference grading-suite lineage): the zone masks
    // (wShadow/wMid/wHigh) are already computed above for the split-tone.
    // At default (exposure=0, contrast=1) this is bit-identical.
    float smExp = wShadow * EFX_ColorTone_ShadowExposure + wMid * EFX_ColorTone_MidtoneExposure + wHigh * EFX_ColorTone_HighlightExposure;
    c = max(c + smExp * 0.5, 0.0);
    float smContrast = wShadow * EFX_ColorTone_ShadowContrast + wMid * EFX_ColorTone_MidtoneContrast + wHigh * EFX_ColorTone_HighlightContrast;
    if (smContrast != 1.0)
    {
        float3 cs2 = saturate(c);
        c = lerp(c, cs2 * cs2 * (3.0 - 2.0 * cs2) + (c - cs2), saturate(smContrast - 1.0));
    }
    // LiftGammaGain (the REGRADE lineage): the ASC-CDL slope-offset-power form
    // with per-channel RGB color. At strength 0 (default) bit-identical.
    if (EFX_ColorTone_LGGStrength > 0.0)
    {
        float3 lift = (EFX_ColorTone_LiftColor - 0.5) * 2.0;   // [-1,1] offset
        float3 gamma = EFX_ColorTone_GammaColor * 2.0;          // [0,2] power
        float3 gain = EFX_ColorTone_GainColor * 2.0;           // [0,2] slope
        float3 lgg = pow(saturate(max(c * gain + lift, 0.0)), 1.0 / max(gamma, 0.05));
        c = lerp(c, lgg, EFX_ColorTone_LGGStrength);
    }
    // #11 Lab A/B adjustments (the REGRADE lineage): shift the
    // a* (green-red) and b* (blue-yellow) axes in perceptually uniform Lab color
    // space. 0 (the default) is bit-identical. The RGB->XYZ->Lab->XYZ->RGB
    // round-trip is a closed-form matrix multiply + cube-root nonlinearity.
    if (EFX_ColorTone_LabA != 0.0 || EFX_ColorTone_LabB != 0.0)
    {
        // sRGB -> XYZ (D65)
        float3 xyz = float3(
            0.4124564 * c.r + 0.3575761 * c.g + 0.1804375 * c.b,
            0.2126729 * c.r + 0.7151522 * c.g + 0.0721750 * c.b,
            0.0193339 * c.r + 0.1191920 * c.g + 0.9503041 * c.b);
        xyz /= float3(0.95047, 1.0, 1.08883); // normalize to D65 reference white
        // max(v, 0.0) is bit-identical on the selected branch (the ternary only
        // selects pow when v > 0.008856) and removes the NaN the discarded
        // lane's raw pow produced for negative XYZ components (HLSL ternaries
        // evaluate both sides; the D3D compiler flags the raw shape as X3571).
        float3 f = float3(
            (xyz.x > 0.008856) ? pow(max(xyz.x, 0.0), 0.3333333) : (7.787 * xyz.x + 0.137931),
            (xyz.y > 0.008856) ? pow(max(xyz.y, 0.0), 0.3333333) : (7.787 * xyz.y + 0.137931),
            (xyz.z > 0.008856) ? pow(max(xyz.z, 0.0), 0.3333333) : (7.787 * xyz.z + 0.137931));
        // Lab shift
        float L = 116.0 * f.y - 16.0;
        float a = 500.0 * (f.x - f.y) + EFX_ColorTone_LabA * 50.0;
        float b_lab = 200.0 * (f.y - f.z) + EFX_ColorTone_LabB * 50.0;
        // Lab -> XYZ
        float fy = (L + 16.0) / 116.0;
        float fx = fy + a / 500.0;
        float fz = fy - b_lab / 200.0;
        float3 xyz2 = float3(
            (fx > 0.206897) ? fx * fx * fx : (fx - 0.137931) / 7.787,
            (fy > 0.206897) ? fy * fy * fy : (fy - 0.137931) / 7.787,
            (fz > 0.206897) ? fz * fz * fz : (fz - 0.137931) / 7.787);
        xyz2 *= float3(0.95047, 1.0, 1.08883);
        // XYZ -> sRGB
        c = float3(
            3.2404542 * xyz2.x - 1.5371385 * xyz2.y - 0.4985314 * xyz2.z,
            -0.9692660 * xyz2.x + 1.8760108 * xyz2.y + 0.0415560 * xyz2.z,
            0.0556434 * xyz2.x - 0.2040259 * xyz2.y + 1.0572252 * xyz2.z);
        c = max(c, 0.0);
    }
    // SOTA: Oklab perceptual saturation (the Oklab perceptual-uniformity
    // lineage). Saturation is applied in Oklab by scaling the a/b chroma
    // channels directly, which preserves perceptual hue and lightness while
    // scaling the chroma uniformly in perceptual space. At Saturation=1 the
    // Oklab form is bit-identical to the default RGB lerp (the chroma is
    // unchanged); at Saturation=0 the gray value is the Oklab L (a perceptual
    // luma, slightly different from the BT.709 luma the RGB form produces -
    // the documented SOTA improvement: perceptually uniform desaturation);
    // at Saturation=2 the chroma doubles in perceptual space (the RGB form's
    // chroma doubling has a slightly different perceptual magnitude at
    // different hues - the Oklab form is uniform across hues). The uniform-
    // coherent skip at Saturation=1 avoids the Oklab round-trip (the default
    // configuration pays nothing).
    float sat = max(EFX_ColorTone_Saturation, 0.0);
    if (abs(sat - 1.0) > 1.0e-4)
    {
        float3 lab = EFX_ColorTone_RGBtoOKL(max(c, 0.0));
        lab.y *= sat;
        lab.z *= sat;
        c = max(EFX_ColorTone_OKLtoRGB(lab), 0.0);
    }
    // Saturation-weighted vibrance with the per-channel balance (the tonemapping
    // reference lineage): neutral white balance reproduces the shipped scalar mix
    // bit-identically (the factor is the same scalar broadcast per channel);
    // clamped-at-zero channels protect their content from the boost.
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
    // Film look (strength gated inside the transform).
    if (EFX_ColorTone_FilmLook != 0 && EFX_ColorTone_FilmLookStrength > 0.0)
    {
        float3 before = c;
        c = EFX_ColorTone_FilmLookTransform(c, EFX_ColorTone_FilmLook);
        filmDelta = c - before;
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
    float hiScale = (hiC > 1.0) ? (1.0 - yGamut) / max(hiC - yGamut, EFX_EPSILON) : 1.0;
    float loScale = (loC < 0.0) ? (0.0 - yGamut) / min(loC - yGamut, -EFX_EPSILON) : 1.0;
    float gamutScale = saturate(min(hiScale, loScale));
    return (EFX_ColorTone_GamutCompression <= 0.0) ? inputColor
         : lerp(inputColor, yGamut.xxx + chroma * gamutScale, saturate(EFX_ColorTone_GamutCompression));
}

// ---------------------------------------------------------------------------
// Composite. The full documented processing order: tone mapping (plus
// highlight desaturation) -> color grading -> gamut mapping -> LUT -> one
// shared blending pass -> the shared Debanding & Dithering stage -> the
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
    if (debugMode >= 2 && EFX_FWActive && EFX_Kernel_Texel(9).w > 0.5)
        debugMode = 0;
    // Pooled control-texel fetches (the Bloom/Diffusion lazy pattern): the
    // DD pair folds into the Override-DD/diagnostic consumption condition and
    // the grain pair into the Override-Grain condition - the default
    // no-override frame skips all four control fetches (bit-identical: the
    // states the skipped fetches would resolve are never consumed).
    const bool ctDDNeeded = EFX_ColorTone_OverrideDD || (debugMode >= 12 && debugMode <= 14);
    const bool ctGrainNeeded = EFX_ColorTone_OverrideGrain && debugMode < 6;
    float4 EFX_FW4 = ctDDNeeded ? EFX_Kernel_Texel(4) : float4(0.0, 0.0, 0.0, 0.0);
    float4 EFX_FW5 = ctDDNeeded ? EFX_Kernel_Texel(5) : float4(0.0, 0.0, 0.0, 0.0);
    const EFX_DebandDitherState ddState = EFX_Kernel_DebandDitherState(EFX_ColorTone_OverrideDD, EFX_ColorTone_DebandMode, EFX_ColorTone_DebandStrength, EFX_ColorTone_DebandThreshold, EFX_ColorTone_DebandSampling, EFX_ColorTone_DitherMode, EFX_ColorTone_DitherStrength, EFX_ColorTone_OutputBitDepth, EFX_FWActive, EFX_FW4, EFX_FW5, (int)EFX_FW2.z);
    float4 EFX_FW10 = ctGrainNeeded ? EFX_Kernel_Texel(10) : float4(0.0, 0.0, 0.0, 0.0);
    float4 EFX_FW11 = ctGrainNeeded ? EFX_Kernel_Texel(11) : float4(0.0, 0.0, 0.0, 0.0);
    const EFX_GrainState grainState = EFX_Kernel_GrainState(EFX_ColorTone_OverrideGrain, EFX_ColorTone_Grain, EFX_ColorTone_GrainAmount, EFX_ColorTone_GrainSize,
                                                            EFX_ColorTone_GrainAnchor, EFX_ColorTone_GrainShadowReach, EFX_ColorTone_GrainHighlightReach,
                                                            EFX_ColorTone_GrainDecorrelation, EFX_FWActive, EFX_FW10, EFX_FW11);

    // Implementation gate. Off (0) leaves every stage output at the input -
    // the composite below then resolves to the exact passthrough (raw = src,
    // bit-exact on every display encoding).
    float3 stageInput = max(src.rgb, 0.0);
    float3 postTM = stageInput;
    float3 postGrade = stageInput;
    float3 postGamut = stageInput;
    float3 postLUT = stageInput;
    float3 filmDelta = 0.0.xxx;
    // Operator resolution: the Custom Pipeline and LUT-Only implementations

    // ACES-Fit, AgX Base - are now picked directly through the selector).
    // Resolved once here so the composite and the tone-mapping diagnostic
    // share the exact same operator.
    int tmOperator = EFX_ColorTone_TMOperator;
    if (EFX_ColorTone_Implementation != 0)
    {
        // 1. Tone mapping stage. Runs for the Custom Pipeline (operator per
        //    the selector); LUT-Only bypasses it regardless of its settings.
        //    The Off operator (selection 0) bypasses the whole stage inside
        //    EFX_ColorTone_ToneMap; the migrated highlight desaturation is
        //    part of the stage and is skipped with it - for BOTH bypass
        //    forms (the Off operator and a zeroed Tone-mapping strength
        //    resolve identically: no curve, remap, key, roll-off, strength
        //    mix or desaturation).
        if (EFX_ColorTone_Implementation == 1)
        {
            postTM = EFX_ColorTone_ToneMapStage(stageInput, tmOperator);
        }

        // 2. Color grading stage, then gamut mapping as the final grading op.
        //    The 'Use color grading' master toggle bypasses the grading
        //    transform at zero cost; the grading-dependent diagnostics
        //    (8 transform, 9 gamut, 11 film look) keep computing while it is
        //    off so the stage can be tuned before enabling (the documented
        //    exemption policy - and the tuning path also works while
        //    LUT-Only is selected).
        const bool gradeRuns = (EFX_ColorTone_Implementation != 2 && EFX_ColorTone_UseColorGrading) || debugMode == 8 || debugMode == 9 || debugMode == 11;
        // Hoisted once: the clamped tone-mapped base feeds the bypass

        // the gradeRuns call).
        float3 tmClamped = max(postTM, 0.0);
        postGrade = tmClamped;
        postGamut = postGrade;
        if (gradeRuns)
            postGrade = EFX_ColorTone_Grade(tmClamped, filmDelta);
        if (gradeRuns)
            postGamut = EFX_ColorTone_GamutCompress(postGrade);

        // 3. LUT stage (runs for every implementation except Off; the
        //    Off-profile/zero-strength bypass lives inside ApplyLUT). The
        //    whole stage block additionally runs under the LUT Contribution
        //    diagnostic (view 10) while Off is selected, so the selected
        //    LUT can be previewed before switching implementations - the
        //    same tuning-exemption policy the grading diagnostics (8/9/11)
        //    and the tone-mapping diagnostic (7) carry.
        postLUT = EFX_ColorTone_ApplyLUT(postGamut, quality);
    }
    else if (debugMode == 10)
    {
        // View-10 tuning exemption under Implementation Off: populate the
        // LUT stage output alone (parts 1 and 2 stay bypassed - postTM and
        // postGrade keep the passthrough), so LUT Contribution shows the
        // real LUT delta instead of the flat mid-gray the bypass produced.
        postLUT = EFX_ColorTone_ApplyLUT(max(postTM, 0.0), quality);
    }

    // 4. One shared blending pass over the result, then the shared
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

    // Off operator (or zero Tone-Mapping Strength), color grading off and
    // an idle LUT (Off profile or zero strength) - or LUT-Only with an
    // idle LUT - provably reproduces the stage input (each stage's internal
    // bypass returns it unchanged), so the composite takes the region-0.0
    // bypass form too: an artistic blend override without an active effect
    // layer must never blend the untouched frame with itself (e.g.
    // Difference -> black, Add -> double). The effect-specific diagnostic
    // views 6-11 keep their tuning exemption (the stage math stays live
    // under them).
    const bool ctStagesIdle = (EFX_ColorTone_Implementation == 2)
        ? (EFX_ColorTone_LUTProfile == 0 || EFX_ColorTone_LUTStrength <= 0.0)
        : ((tmOperator <= 0 || EFX_ColorTone_TMStrength <= 0.0)
           && !EFX_ColorTone_UseColorGrading
           && (EFX_ColorTone_LUTProfile == 0 || EFX_ColorTone_LUTStrength <= 0.0));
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
    // the luminance delta between the graded output and the original
    // source, amplified so even subtle tonal shifts register). When the
    // Override settings are disabled, the global full-screen settings from
    // EchelonFX_Framework.fx apply (the colorTonePresence factor is unused).
    float colorTonePresence = saturate(EFX_Luma(abs(raw.rgb - src.rgb)) * 4.0);
    // Composite scoping (the suite-wide rule, centralized in
    // EFX_CompositeScoping): the presence scopes the composite REGION under
    // the artistic blend modes only - closing the residual idle gap the
    // stage-toggle enumeration above could not see (an active pipeline with
    // every dial neutral produces raw == src, which an artistic mode would
    // otherwise blend with itself: Add doubles the frame, Difference blacks

    // presence into the opacity under Override Blending as well (the
    // squared-presence defect) and dimmed legitimately active grading at
    // partial coverage.
    float effectiveOpacity, effectiveRegion, grainPresence;
    EFX_CompositeScoping(blendMode, opacity, region, colorTonePresence,
                         effectiveOpacity, effectiveRegion, grainPresence);
    // Local film grain (Override Film Grain contract): when the override is
    // ON, the shared EFX_Grain_Apply family rides this effect's own output
    // (raw) scaled by the color-tone presence factor, so the grain lands only
    // where the effect actively contributes; the region gate inside
    // EFX_CompositeMasked restricts it exactly like the CA fringe. When the
    // override is OFF the framework's global full-screen grain pass covers the
    // frame and no local grain applies.
    // Grain presence: applied exactly once (the helper keys it on the blend
    // mode - under the artistic modes the composite's region term already
    // carries the presence, so the delta must not pre-scale by it again).
    float3 grainDelta = EFX_Kernel_FilmGrainDelta(EFX_ColorTone_OverrideGrain, grainState, pos.xy, raw.rgb, grainPresence, EFX_ColorTone_Timer * 0.001, debugMode);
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
        if (EFX_ColorTone_OverrideDD)
        {

        // Local DD is blended only into the effect's active contribution
        // region. The scoped kernel returns the composite before sampler work
        // when the region is zero; the Framework route remains full-screen.
finalColor = EFX_Kernel_DebandDitherScoped(finalColor, uv, pos.xy, ddState, debugMode, 12, saturate(region * colorTonePresence));
        }
        else if (debugMode >= 12 && debugMode <= 14)
        {
            finalColor = EFX_Kernel_DebandDither(finalColor, uv, pos.xy, ddState, debugMode, 12);
        }
    }

    // Effect-specific diagnostics. View 6 (the implementation identifier)
    // travels through the shared debug compositor's diagnostic slot.
    if (debugMode == 7)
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
        return float4(saturate(abs(postGamut - postGrade) * 4.0), 1.0);
    if (debugMode == 10)
        return float4(saturate(0.5 + (postLUT - postGamut) * 4.0), 1.0);
    if (debugMode == 11)
        return float4(saturate(abs(filmDelta) * 4.0), 1.0);
    float3 idColor = (EFX_ColorTone_Implementation == 1) ? float3(1.0, 1.0, 1.0)
                   : (EFX_ColorTone_Implementation == 2) ? float3(1.0, 0.70, 0.30)
                   : float3(0.25, 0.25, 0.25);
    return EFX_DebugOutput(src, raw, finalColor, debugMode,
                           uv.y > 0.92 ? idColor : saturate(max(postLUT, 0.0) * 0.4), uv, EFX_FWActive,
                           depthState.layer, depthState.nearBound, depthState.farBound,
                           depthState.cull, depthState.usable);
}

technique EchelonFX_ColorTone <
    enabled = false;
    ui_label = "EchelonFX | Color Tone";
    ui_tooltip =
        "********************************************************\n"
        "*                                                      *\n"
        "*                EchelonFX | Color Tone                *\n"
        "*                                                      *\n"
        "********************************************************\n"
        "\n"
        "Display-transform processing: tone mapping,\n"
        "color grading and 3D LUT staging.\n"
        "\n"
        "Filmic Shoulder: neutral Hable-style rational shoulder\n"
        "Reinhard: classic x/(1+x)\n"
        "Extended Reinhard: Reinhard 2002 extended form\n"
        "ACES-Fit Approximation: compact Narkowicz-style fit\n"
        "Parametric Filmic: shoulder/toe strength sliders\n"
        "AgX (Base): Blender 4.x display transform\n"
        "Piecewise Filmic: Holland 3-segment power curve\n"
        "\n"
        "Pipeline modes: Off, Custom Pipeline and LUT-Only.\n"
        "Order after 'EchelonFX | HDR' so the operators\n"
        "map the expanded signal to the display range.\n"
        "Runs standalone on any LDR frame as well.\n"
        "\n"
        "********************************************************\n"
        "";
    ui_category_order = "Color Tone\0LUTs\0Tone Mapping\0Color Grading\0Blending\0Film Grain\0Depth Buffer\0Debanding & Dithering\0Debug\0";
>
{
    pass Composite { VertexShader = PostProcessVS; PixelShader = EFX_ColorTone_Pixel; }
}
