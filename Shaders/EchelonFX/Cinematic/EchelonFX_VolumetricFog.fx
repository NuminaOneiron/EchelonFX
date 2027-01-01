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

EchelonFX | Volumetric Fog

Renders depth-aware atmospheric fog with selectable density models and
scene-light scattering.

===============================================================================*/

#include "../Core/EchelonFX_Kernel.fxh"
#include "../Core/EchelonFX_FASTSampling.fxh"
#include "../Core/EchelonFX_Upsampling.fxh"
#include "../Core/EchelonFX_RayTracingState.fxh"
#include "../Core/EchelonFX_AdaptiveSampling.fxh"
#include "../Core/EchelonFX_FilmGrain.fxh"
#include "../Core/EchelonFX_VolumetricCore.fxh"
#include "../Core/EchelonFX_VolumetricDepthLight.fxh"
#include "../Core/EchelonFX_VolumetricFogCore.fxh"
#include "../Core/EchelonFX_RayTracingVolumetric.fxh"
#include "../Core/EchelonFX_RayTracingTemporal.fxh"
#include "../Core/EchelonFX_CameraProjection.fxh"
#include "../Core/EchelonFX_RadianceReservoir.fxh"

texture2D EchelonFX_Fog_USRR_History < pooled = false; >
{
    Width = BUFFER_WIDTH;
    Height = BUFFER_HEIGHT;
    Format = RGBA16F;
};
sampler2D EFX_Fog_USRR_HistoryPoint
{
    Texture = EchelonFX_Fog_USRR_History;
    AddressU = CLAMP; AddressV = CLAMP;
    MagFilter = POINT; MinFilter = POINT;
};
texture2D EchelonFX_Fog_USRR_HistoryMeta < pooled = false; >
{
    Width = BUFFER_WIDTH;
    Height = BUFFER_HEIGHT;
    Format = RGBA16F;
};
sampler2D EFX_Fog_USRR_HistoryMetaPoint
{
    Texture = EchelonFX_Fog_USRR_HistoryMeta;
    AddressU = CLAMP; AddressV = CLAMP;
    MagFilter = POINT; MinFilter = POINT;
};
// Motion-compensated temporal history of the fog contribution (the shared
// Motion Vectors consumer contract): RGB the clamped source-relative
// contribution entering the next frame's reprojection, A the exact frame
// tag of the writing frame (a negative tag marks an unusable texel).
texture2D EchelonFX_Fog_History < pooled = false; >
{
    Width = BUFFER_WIDTH;
    Height = BUFFER_HEIGHT;
    Format = RGBA16F;
};
sampler2D EFX_Fog_HistoryPoint
{
    Texture = EchelonFX_Fog_History;
    AddressU = CLAMP; AddressV = CLAMP;
    MagFilter = POINT; MinFilter = POINT;
};

/*
 * Reduced-resolution physical fog layers. RGB stores resolved scattering
 * color and A stores opacity (1 - transmittance). Receiver validation,
 * regional composition, local post-processing and persistent histories
 * remain full resolution.
 */
texture2D EFX_Fog_HalfDepthGuide < pooled = true; >
{ Width = (BUFFER_WIDTH + 1) / 2; Height = (BUFFER_HEIGHT + 1) / 2; Format = RGBA16F; };
sampler2D EFX_Fog_HalfDepthGuidePoint
{ Texture = EFX_Fog_HalfDepthGuide; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; };
texture2D EFX_Fog_QuarterDepthGuide < pooled = true; >
{ Width = (BUFFER_WIDTH + 3) / 4; Height = (BUFFER_HEIGHT + 3) / 4; Format = RGBA16F; };
sampler2D EFX_Fog_QuarterDepthGuidePoint
{ Texture = EFX_Fog_QuarterDepthGuide; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; };
texture2D EFX_Fog_HalfLayer < pooled = true; >
{ Width = (BUFFER_WIDTH + 1) / 2; Height = (BUFFER_HEIGHT + 1) / 2; Format = RGBA16F; };
sampler2D EFX_Fog_HalfLayerPoint
{ Texture = EFX_Fog_HalfLayer; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; };
texture2D EFX_Fog_QuarterLayer < pooled = true; >
{ Width = (BUFFER_WIDTH + 3) / 4; Height = (BUFFER_HEIGHT + 3) / 4; Format = RGBA16F; };
sampler2D EFX_Fog_QuarterLayerPoint
{ Texture = EFX_Fog_QuarterLayer; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; };



// ---------------------------------------------------------------------------
// 1. Volumetric Fog (the primary group: the shared selectors and scene-aware
//    responses, then the Spatial Response / Structure / Lighting / Color /
//    Animation radio header sections - the same per-element section layout
//    the Volumetric Dust effect's element groups use)
// ---------------------------------------------------------------------------
uniform int EFX_Fog_Implementation < ui_category = "Volumetric Fog"; ui_label = "Implementation"; ui_type = "combo"; ui_items = "Distance Fog\0Homogeneous Fog\0Depth Band Fog\0Scattered Fog\0"; ui_tooltip =
        "Distance Fog uses exponential extinction; Homogeneous Fog\n"
        "applies a density-keyed power law over the fog span; Depth\n"
        "Band Fog limits fog to a selected depth interval; Scattered\n"
        "Fog adds a scene-light gather. Ray-traced illumination is\n"
        "configured separately. Requires usable game depth.";  ui_category_closed = 1;> = 0;

uniform int EFX_Fog_Quality < ui_category = "Volumetric Fog"; ui_label = "Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip =
        "Processing fidelity. Scattered Fog scales its spiral\n"
        "sample count 4/8/12/16 from Performance through Ultra\n"
        "(higher tiers gather more light at a proportionally higher\n"
        "sample cost). The Ray Tracing layer scales its ray/step\n"
        "budgets through the same ladder (rays 2/2/3/4, steps\n"
        "3/4/6/8). Global follows Framework Quality.\n"
        ""; > = 1;
uniform int EFX_Fog_Resolution <
    ui_category = "Volumetric Fog";
    ui_label = "Resolution";
    ui_type = "combo";
    ui_items = "Full\0Half\0Quarter\0Global\0";
    ui_tooltip =
        "Resolution of the physical fog scattering and transmittance\n"
        "estimate. Half and Quarter reduce only the volumetric\n"
        "estimation grid. Depth validation, regional composition and\n"
        "temporal histories remain full resolution. Global follows\n"
        "Framework Resolution.\n";
    
> = 3;




uniform float EFX_Fog_SceneLuminanceAdaptation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Volumetric Fog"; ui_label = "Scene Luminance Adaptation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "How strongly the fog adapts to the scene's tone-mapped\n"
        "brightness: dark scenes show less fog, bright scenes more\n"
        "(the fog quiets in the dark instead of glowing\n"
        "artificially). 0 (the default) disables the adaptation.\n"
        ""; > = 0.0;

// Camera projection and motion response for the fog volume.
uniform int EFX_Fog_CameraProjectionHeader < ui_type = "radio"; ui_category = "Volumetric Fog"; ui_label = " "; ui_text = "\nVolumetric Fog : Camera Projection"; ui_tooltip =
        "Section label, not a functional control. The settings below\n"
        "define the fog volume's positioning space, camera projection\n"
        "and response to trusted camera motion.\n"
        ""; > = 0;

uniform int EFX_Fog_PositionSpace < ui_category = "Volumetric Fog"; ui_label = "Positioning Space"; ui_type = "combo"; ui_items = "View Space (Camera-Relative)\0Motion-Weighted (Flow-Compensated)\0Screen Space (Display-Fixed)\0Receiver-Tangent (Depth + Normal)\0"; ui_tooltip =
        "View Space is depth-proportional camera placement. Motion-\n"
        "Weighted adds trusted Framework flow, weighted by confidence\n"
        "and speed. Screen Space keeps a display-fixed base with 2D\n"
        "movement. Receiver-Tangent combines flow with cursor parallax\n"
        "using a local normal reconstructed from ReShade depth, not a\n"
        "game-authored normal map. Camera Movement Response controls\n"
        "all four modes; 0 bypasses mouse, depth-neighborhood and\n"
        "motion sampling."; > = 0;
uniform int EFX_Fog_FOVSource < ui_category = "Volumetric Fog"; ui_label = "Camera Field of View Source"; ui_type = "combo"; ui_items = "Framework\0Custom\0"; ui_tooltip =
        "Selects the camera field-of-view source. Framework\n"
        "inherits the shared vertical field of view while the\n"
        "Framework is active; Custom uses the local Camera Field of\n"
        "View and Field of View Axis controls. If the Framework is\n"
        "inactive, the local values are used as the fallback.\n"
        "This choice is independent of the Ray Tracing override.\n"
        ""; > = 0;

uniform float EFX_Fog_FieldOfView < __UNIFORM_SLIDER_FLOAT1 ui_category = "Volumetric Fog"; ui_label = "Camera Field of View"; ui_min = 30.0; ui_max = 120.0; ui_step = 1.0; ui_tooltip =
        "Local camera field of view in degrees. Used when Camera\n"
        "Field of View Source is Custom, or when the Framework is\n"
        "inactive; otherwise the Framework vertical field of view\n"
        "is inherited.\n"
        ""; > = 75.0;

uniform int EFX_Fog_FieldOfViewAxis < ui_category = "Volumetric Fog"; ui_label = "Field of View Axis"; ui_type = "combo"; ui_items = "Vertical\0Horizontal\0"; ui_tooltip =
        "Axis convention for the local Camera Field of View. Used\n"
        "when Camera Field of View Source is Custom, or when the\n"
        "Framework is inactive; the Framework field of view is\n"
        "always vertical.\n"
        ""; > = 0;

uniform float EFX_Fog_CameraResponse < __UNIFORM_SLIDER_FLOAT1 ui_category = "Volumetric Fog"; ui_label = "Camera Movement Response"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Controls cursor/flow movement and depth-aware multi-baseline\n"
        "normal refinement as one response. View uses depth-proportional\n"
        "cursor-plane parallax; Motion-Weighted uses confidence/speed-\n"
        "weighted flow; Screen Space uses a 2D display-plane shift;\n"
        "Receiver-Tangent combines flow with a depth-derived local\n"
        "normal. 0 bypasses movement, refinement and mouse/motion\n"
        "sampling, suspends the motion-compensated contribution\n"
        "history (the history is still stored) and suspends\n"
        "radiance-reservoir temporal reuse for this element.\n"
        ""; > = 1.0;

uniform int EFX_Fog_StructureHeader < ui_type = "radio"; ui_category = "Volumetric Fog"; ui_label = " "; ui_text = "\nVolumetric Fog : Structure"; ui_tooltip =
        "Section label, not a functional control. The settings\n"
        "below define fog density, radius, depth range, falloff,\n"
        "edge protection and humidity floor.\n"
        ""; > = 0;
uniform float EFX_Fog_Strength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Volumetric Fog"; ui_label = "Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Master fog strength: the blend between the scene and the\n"
        "fogged result inside the raw fog layer. 0 is fully\n"
        "neutral: the fog computation is skipped entirely and the\n"
        "frame passes through untouched.\n"
        ""; > = 1.0;

uniform float EFX_Fog_Density < __UNIFORM_SLIDER_FLOAT1 ui_category = "Volumetric Fog"; ui_label = "Fog Density"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip =
        "Base extinction density of the fog. Distance/Scattered:\n"
        "scales the exponential falloff. Homogeneous: moves the\n"
        "extinction exponent from thin (steep) to thick (shallow).\n"
        "Depth Band: interior fill level. Path-Traced layer: the\n"
        "optical depth the screen-space path rays absorb through. 0\n"
        "disables the fog in every implementation while Humidity is\n"
        "also 0 (neutral bypass).\n"
        ""; > = 1.0;

uniform float EFX_Fog_Radius < __UNIFORM_SLIDER_FLOAT1 ui_category = "Volumetric Fog"; ui_label = "Fog Radius"; ui_min = 2.0; ui_max = 64.0; ui_step = 1.0; ui_tooltip =
        "The shared radius, in screen pixels. Scattered Fog: the\n"
        "radius of the spiral gather disk around each pixel (larger\n"
        "radii diffuse light from farther sources into the fog at a\n"
        "proportionally higher sample cost). Path-traced layer: the\n"
        "anchor disk radius. Every implementation: the neighborhood\n"
        "scale of the Ambient Color Response ring (while that\n"
        "response is above 0).\n"
        ""; > = 24.0;

uniform float EFX_Fog_FogStart < __UNIFORM_SLIDER_FLOAT1 ui_category = "Volumetric Fog"; ui_label = "Fog Start"; ui_min = 0.0; ui_max = 0.95; ui_step = 0.005; ui_tooltip =
        "Linearized depth where the fog begins: the near boundary\n"
        "of the extinction span for Distance and Scattered Fog, and\n"
        "of the fog slice for Depth Band (Homogeneous keys its\n"
        "power-law response to the same span).\n"
        ""; > = 0.1;

uniform float EFX_Fog_FogEnd < __UNIFORM_SLIDER_FLOAT1 ui_category = "Volumetric Fog"; ui_label = "Fog End"; ui_min = 0.05; ui_max = 1.0; ui_step = 0.005; ui_tooltip =
        "Linearized depth where the fog reaches full density: the\n"
        "far boundary of the extinction span for Distance and\n"
        "Scattered Fog, and of the fog slice for Depth Band\n"
        "(Homogeneous runs its density power law across the same\n"
        "span).\n"
        ""; > = 0.95;

uniform float EFX_Fog_FogHeight < __UNIFORM_SLIDER_FLOAT1 ui_category = "Volumetric Fog"; ui_label = "Fog Height"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "0 preserves the existing fog exactly. Higher values\n"
        "extend a smooth opacity fade from the top farther down\n"
        "the screen. The top becomes clear while fog returns to\n"
        "full strength below the transition. Only resolved\n"
        "opacity is masked; density, depth and camera\n"
        "projection remain unchanged.\n"
        ""; > = 0.0;
uniform float EFX_Fog_HeightFalloff < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Volumetric Fog"; ui_label = "Height Falloff"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01;
    ui_tooltip =
        "World-anchored height gradient: the fog decays\n"
        "exponentially above the camera-relative Height\n"
        "Offset, so the fog band stays anchored to the world\n"
        "horizon when the camera pitches (unlike Fog Height,\n"
        "the display-fixed opacity mask). One slider unit\n"
        "halves the fog per 0.5 camera-relative height units.\n"
        "0 (the default) disables the gradient entirely.\n"
        "";
> = 0.0;
uniform float EFX_Fog_HeightOffset < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Volumetric Fog"; ui_label = "Height Offset"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.01;
    ui_tooltip =
        "Camera-relative view-space height the Height Falloff\n"
        "gradient starts from: positive values lift the fog\n"
        "band above the camera, negative values keep fog below\n"
        "it. Only active while Height Falloff is above 0.\n"
        "";
> = 0.0;

uniform float EFX_Fog_FogCurve < __UNIFORM_SLIDER_FLOAT1 ui_category = "Volumetric Fog"; ui_label = "Fog Curve"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.05; ui_tooltip =
        "Shape of the extinction response. 1 = linear. Above 1\n"
        "concentrates the fog toward the far end of the span; below\n"
        "1 makes fog appear early and ramp slowly. Applies to\n"
        "Distance, Homogeneous (final response shaping) and\n"
        "Scattered; Depth Band uses it to sharpen or soften its\n"
        "interior.\n"
        ""; > = 1.0;

uniform float EFX_Fog_EdgeProtection < __UNIFORM_SLIDER_FLOAT1 ui_category = "Volumetric Fog"; ui_label = "Edge Protection"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Protects scene structure from the fog. Scattered Fog:\n"
        "strictness of the per-tap depth gate (high = only\n"
        "same-surface taps scatter, silhouettes stay clean). Depth\n"
        "Band: softness of the band boundaries (high = wide\n"
        "feather). Homogeneous: highlight protection (bright pixels\n"
        "resist fogging). Distance Fog ignores this control.\n"
        ""; > = 0.5;

// Hidden source uniforms are declared by each effect; ReShade does not merge
// declarations between effects. The depth-availability source is retained for
// the Framework-off fallback. With Framework active, depth validity comes from
// the shared control texture. Frame-time input uses ReShade's frametime source
// in milliseconds.
uniform float EFX_Fog_Timer < source = "timer"; hidden = true; >;
uniform float EFX_Fog_FrameTimeMs < source = "frametime"; hidden = true; >;
uniform int   EFX_Fog_FrameCount < source = "framecount"; hidden = true; >;
uniform bool  EFX_Fog_DepthAvailable < source = "bufready_depth"; hidden = true; >;
uniform float EFX_Fog_Humidity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Volumetric Fog"; ui_label = "Humidity"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Atmospheric humidity: adds a baseline haze floor and\n"
        "softens the density curve.\n"
        ""; > = 0.0;

// ===========================================================================
// 2. Volumetric Fog: Lighting (scene-brightness driven illumination and
//    in-scattered radiance controls, a radio header section inside the
//    "Volumetric Fog" group; the hidden runtime source uniforms above are
//    invisible in the panel and belong to the whole effect)
// ===========================================================================

uniform int EFX_Fog_LightingHeader < ui_type = "radio"; ui_category = "Volumetric Fog"; ui_label = " "; ui_text = "\nVolumetric Fog : Lighting"; ui_tooltip =
        "Section label, not a functional control. The settings\n"
        "below control in-scattered radiance, glow, visibility\n"
        "gain, scene-light response and phase asymmetry.\n"
        ""; > = 0;
uniform float EFX_Fog_Scattering < __UNIFORM_SLIDER_FLOAT1 ui_category = "Volumetric Fog"; ui_label = "Scattering Intensity"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.01; ui_tooltip =
        "The base fog-light intensity multiplier. It shapes the\n"
        "scene-luminance response in every fog model and the\n"
        "gathered spiral radiance in Scattered Fog. It is visibly\n"
        "effective only while Color Scattering is above 0; the\n"
        "Scattered Fog gather also requires either Scattering\n"
        "Intensity above 0 or both Glow Gain and Visibility above\n"
        "0.\n"
        ""; > = 0.0;
uniform float EFX_Fog_MultiScatter < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Volumetric Fog"; ui_label = "Multi-Scatter Energy"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_tooltip =
        "Returns the energy higher-order scattering adds in dense\n"
        "media (the production multi-scatter octave compensation):\n"
        "thick fog stays bright and translucent instead of going\n"
        "dark and muddy as optical depth grows. Scales the fog\n"
        "light by a tapered aggregate of higher-order scattering\n"
        "built from the resolved optical depth - no extra samples.\n"
        "0 (the default) keeps the single-scattering result exactly.\n"
        "";
> = 0.0;
uniform float EFX_Fog_BrightnessThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Volumetric Fog"; ui_label = "Brightness Threshold"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip =
        "The scene-luminance threshold used by the base fog-light\n"
        "response. Scene pixels brighter than this threshold\n"
        "illuminate the fog more strongly. This response is visibly\n"
        "used only while Color Scattering is above 0 and either\n"
        "Scattering Intensity is above 0, or the Scattered Fog\n"
        "model has both Glow Gain and Visibility above 0. The\n"
        "threshold is compared against tone-mapped luminance,\n"
        "which stays below 1 (SDR content tops out near 0.5), so\n"
        "values above 0.5 respond to HDR content only. 0.35 is\n"
        "the balanced default.\n"
        ""; > = 0.35;
uniform float EFX_Fog_LightResponse < __UNIFORM_SLIDER_FLOAT1 ui_category = "Volumetric Fog"; ui_label = "Luminance Response"; ui_min = 0.0; ui_max = 3.0; ui_step = 0.01; ui_tooltip =
        "How strongly the base fog-light response varies with scene\n"
        "brightness. At 0 the response is uniform; at 1.0 the fog\n"
        "responds more strongly near illuminated regions. This\n"
        "control is visibly used only while Color Scattering is\n"
        "above 0 and either Scattering Intensity is above 0, or the\n"
        "Scattered Fog model has both Glow Gain and Visibility\n"
        "above 0.\n"
        ""; > = 1.2;
uniform float EFX_Fog_LightingContrast < __UNIFORM_SLIDER_FLOAT1 ui_category = "Volumetric Fog"; ui_label = "Lighting Contrast"; ui_min = 0.25; ui_max = 2.0; ui_step = 0.05; ui_tooltip =
        "Shapes the contrast of the base scene-driven fog\n"
        "illumination after the Brightness Threshold gate. Below 1\n"
        "flattens the response; above 1 makes bright regions\n"
        "contribute more strongly and dim regions less. Visibly\n"
        "used only while Color Scattering is above 0.\n"
        ""; > = 1.0;
uniform int EFX_Fog_LightingCurve < ui_category = "Volumetric Fog"; ui_label = "Lighting Response Curve"; ui_type = "combo"; ui_items = "Direct Contrast\0Smooth S-Curve\0Rational S-Curve\0"; ui_tooltip =
        "Direct Contrast keeps the linear transfer. Smooth S-Curve\n"
        "uses a cubic transition; Rational S-Curve provides stronger\n"
        "midtone separation. Curve choice 0 keeps the direct transfer.\n"
        ""; > = 0;
uniform float EFX_Fog_ContrastPivotOffset < __UNIFORM_SLIDER_FLOAT1 ui_category = "Volumetric Fog"; ui_label = "Contrast Pivot Offset"; ui_min = -0.25; ui_max = 0.25; ui_step = 0.01; ui_tooltip =
        "Moves the existing 0.5 contrast pivot within a bounded range.\n"
        "Negative values move it toward shadows; positive values move\n"
        "it toward highlights. 0 preserves the original pivot.\n"
        ""; > = 0.0;


uniform float EFX_Fog_AtmosphericPerspective < __UNIFORM_SLIDER_FLOAT1 ui_category = "Volumetric Fog"; ui_label = "Atmospheric Perspective"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Depth-shaped scattering glow: the fog's luminous\n"
        "in-scattering builds toward the far end of the fog span\n"
        "(Fog Start -> Fog End), following aerial perspective\n"
        "(atmosphere accumulates with distance), while the\n"
        "extinction body keeps its shape. Needs Color Scattering\n"
        "above 0. 0 (the default) keeps the glow depth-uniform.\n"
        ""; > = 0.0;

uniform float EFX_Fog_Anisotropy < __UNIFORM_SLIDER_FLOAT1 ui_category = "Volumetric Fog"; ui_label = "Anisotropy"; ui_min = -0.85; ui_max = 0.85; ui_step = 0.01; ui_tooltip =
        "The Henyey-Greenstein phase function asymmetry parameter.\n"
        "Positive values produce forward-scattering; negative\n"
        "values produce back-scattering; 0 = isotropic. Shapes the\n"
        "Ray Tracing layer's phase and the fog light's, the latter\n"
        "only while Color Scattering is above 0.\n"
        ""; > = 0.0;

uniform float EFX_Fog_GlowGain < __UNIFORM_SLIDER_FLOAT1 ui_category = "Volumetric Fog"; ui_label = "Glow Gain"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.05; ui_tooltip =
        "Output gain of the Scattered model's diffused scene light\n"
        "(bright sources glowing through the haze). The path-traced\n"
        "layer's radiance is scaled by its own Lighting Strength.\n"
        ""; > = 0.0;

uniform float EFX_Fog_Visibility < __UNIFORM_SLIDER_FLOAT1 ui_category = "Volumetric Fog"; ui_label = "Visibility"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.01; ui_tooltip =
        "Gain on the light gathered by Scattered Fog: higher values\n"
        "make the gathered glow brighter, 0 removes it (the\n"
        "path-traced layer has its own Lighting Strength). Optical\n"
        "depth and the extinction body are unchanged; Distance,\n"
        "Homogeneous and Depth Band Fog ignore this control.\n"
        ""; > = 0.0;

// ===========================================================================
// 3. Volumetric Fog: Color (color presets, humidity, visibility and the
//    ambient color response, a radio header section inside the "Volumetric
//    Fog" group)
// ===========================================================================

uniform int EFX_Fog_ColorHeader < ui_type = "radio"; ui_category = "Volumetric Fog"; ui_label = " "; ui_text = "\nVolumetric Fog : Color"; ui_tooltip =
        "Section label, not a functional control. The settings\n"
        "below resolve the fog palette, chroma adaptation and color\n"
        "response.\n"
        ""; > = 0;
uniform int EFX_Fog_ColorPreset < ui_category = "Volumetric Fog"; ui_label = "Color Preset"; ui_type = "combo"; ui_items = "Natural\0Chroma\0Chromaticity Luma\0Luminance Hue\0Source\0Custom\0"; ui_tooltip =
        "Natural, Chroma, Chromaticity Luma, Luminance Hue, Source,\n"
        "Custom. Natural is the default. The hybrid modes use the\n"
        "Fog Color control as the palette anchor.\n"
        ""; > = 0;

uniform float3 EFX_Fog_CustomColor < ui_category = "Volumetric Fog"; ui_label = "Color"; ui_type = "color"; ui_tooltip =
        "The fog's color (used when the Color Preset is Custom).\n"
        "The default matches the fog's Natural preset, so Custom\n"
        "starts exactly where Natural is.\n"
        ""; > = float3(0.65, 0.72, 0.80);

uniform float EFX_Fog_ColorAdaptation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Volumetric Fog"; ui_label = "Color Adaptation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "The fog's chroma adaptation: progressively couples the\n"
        "resolved fog color toward the scene's dominant\n"
        "light-source chromaticity (the shared 8-tap\n"
        "luminance-weighted ring estimate), keeping the fog color's\n"
        "own luminance - warm scene light warms the haze, cool\n"
        "light cools it, neutral light leaves it untouched.\n"
        ""; > = 0.0;

uniform float EFX_Fog_ColorScattering < __UNIFORM_SLIDER_FLOAT1 ui_category = "Volumetric Fog"; ui_label = "Color Scattering"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Master blend for the base scene-light tint and its\n"
        "Brightness Threshold, Luminance Response and Lighting\n"
        "Contrast controls. At 0 the base light-response chain is\n"
        "intentionally neutral and the scattered-light gather is\n"
        "skipped; values above 0 expose the scene-luminance\n"
        "adaptation.\n"
        ""; > = 0.0;

uniform float EFX_Fog_AmbientColorResponse < __UNIFORM_SLIDER_FLOAT1 ui_category = "Volumetric Fog"; ui_label = "Ambient Color Response"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "How much the ambient scene color influences the fog color.\n"
        ""; > = 0.0;

uniform float EFX_Fog_AtmosphericTint < __UNIFORM_SLIDER_FLOAT1 ui_category = "Volumetric Fog"; ui_label = "Atmospheric Tint"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "The fog's aerial-perspective COLOR drift: as depth grows,\n"
        "the fog color drifts toward the shared aerial palette (a\n"
        "cool, desaturated morning-haze tone), keeping its own\n"
        "luminance - the color response of aerial perspective,\n"
        "independent of the Atmospheric Perspective intensity\n"
        "control (which shapes the luminous scattering, not the\n"
        "palette).\n"
        ""; > = 0.0;

uniform float EFX_Fog_Saturation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Volumetric Fog"; ui_label = "Saturation"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip =
        "Scales fog color chroma around luminance. 1 is neutral;\n"
        "below 1 desaturates the fog and above 1 increases its\n"
        "color intensity.\n"
        ""; > = 1.0;

uniform int EFX_Fog_AnimationHeader < ui_type = "radio"; ui_category = "Volumetric Fog"; ui_label = " "; ui_text = "\nVolumetric Fog : Atmospheric Motion"; ui_tooltip =
        "Section label, not a functional control. The settings\n"
        "below control atmospheric drift, turbulence, gusts, motion\n"
        "speed, motion strength and the animated Fog Height edge.\n"
        ""; > = 0;
uniform bool EFX_Fog_WindEnable < ui_category = "Volumetric Fog"; ui_label = "Enable Fog Motion"; ui_tooltip =
        "Atmospheric motion modulates shared fog parameters. Density\n"
        "patches thin and thicken, Fog Start/End breathe, Fog Curve\n"
        "warps its response, and the Fog Height gradient edge drifts\n"
        "with the same animated noise field.\n"
        ""; > = false;
uniform int EFX_Fog_WindBehavior < ui_category = "Volumetric Fog"; ui_label = "Motion Behavior"; ui_type = "combo"; ui_items = "Drift\0Drift + Turbulence\0Drift + Gusts\0Drift + Turbulence + Gusts\0"; ui_tooltip =
        "The behavioral variation layers of the atmospheric motion.\n"
        "Drift: the temporal + scene-depth advection of the noise\n"
        "field (the base behavior, always active). Turbulence:\n"
        "domain-warps the motion field through decorrelated noise\n"
        "octaves, adding swirling dispersion so fog curls instead\n"
        "of sliding. Gusts: periodic temporal density pulses\n"
        "traveling through the depth-anchored phase.\n"
        ""; > = 0;
uniform float EFX_Fog_WindSpeed < __UNIFORM_SLIDER_FLOAT1 ui_category = "Volumetric Fog"; ui_label = "Motion Speed"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip =
        "Temporal velocity of the motion field (and of the gust\n"
        "fronts through the depth-anchored phase). 0 slows the\n"
        "drift to its base floor (the field still creeps at the\n"
        "built-in minimum rate); set Motion Strength to 0 to freeze\n"
        "the motion entirely.\n"
        ""; > = 0.3;
uniform float EFX_Fog_WindStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Volumetric Fog"; ui_label = "Motion Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Overall atmospheric motion intensity: how far density\n"
        "patches thin and thicken, how far Fog Start/End and the\n"
        "Fog Height fade edge breathe, and how strongly the response\n"
        "curve warps. 0 = no visible motion; 1 = the full field.\n"
        ""; > = 0.5;
uniform float EFX_Fog_WindTurbulence < __UNIFORM_SLIDER_FLOAT1 ui_category = "Volumetric Fog"; ui_label = "Turbulence"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Amplitude of the turbulence layer (Motion Behavior: Drift\n"
        "+ Turbulence or the full combination): how strongly\n"
        "decorrelated noise octaves domain-warp the motion field,\n"
        "curling the fog into swirling dispersion instead of\n"
        "uniform temporal breathing.\n"
        ""; > = 0.35;
uniform float EFX_Fog_WindGusts < __UNIFORM_SLIDER_FLOAT1 ui_category = "Volumetric Fog"; ui_label = "Gusts"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Amplitude of the gust layer (Motion Behavior: Drift +\n"
        "Gusts or the full combination): the periodic temporal\n"
        "density pulses that push the fog apart and let it regroup\n"
        "- traveling fronts through the depth-anchored phase at the\n"
        "configured intensity level.\n"
        ""; > = 0.3;

uniform int EFX_Fog_OrganicBoundariesHeader < ui_type = "radio"; ui_category = "Volumetric Fog"; ui_label = " "; ui_text = "\nVolumetric Fog : Organic Boundaries"; ui_tooltip =
        "Section label, not a functional control. These settings\n"
        "also shape the Fog Height fade edge with shared noise\n"
        "scale, strength and drift.\n"
        ""; > = 0;

uniform bool EFX_Fog_BoundaryIrregularity < ui_category = "Volumetric Fog"; ui_label = "Enable Organic Boundaries"; ui_tooltip =
        "When enabled, Fog Start/End and the Fog Height fade edge\n"
        "become organic, uneven and dynamic. Shared boundary noise\n"
        "creates wavy, irregular opacity transitions that drift\n"
        "over time without moving the fog volume.\n"
        ""; > = false;
uniform float EFX_Fog_BoundaryNoiseScale < __UNIFORM_SLIDER_FLOAT1 ui_category = "Volumetric Fog"; ui_label = "Boundary Noise Scale"; ui_min = 1.0; ui_max = 50.0; ui_step = 1.0; ui_tooltip =
        "Spatial frequency of the irregular Fog Start/End and Fog\n"
        "Height fade-edge noise. Higher values create finer edge\n"
        "variations; lower values create broader waves.\n"
        ""; > = 10.0;
uniform float EFX_Fog_BoundaryNoiseStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Volumetric Fog"; ui_label = "Boundary Noise Strength"; ui_min = 0.0; ui_max = 0.5; ui_step = 0.01; ui_tooltip =
        "Amplitude of the per-pixel Fog Start/End and Fog Height\n"
        "fade-edge wobble. Higher values make the top fade edge\n"
        "more irregular without changing camera positioning.\n"
        ""; > = 0.1;
uniform float EFX_Fog_BoundaryDriftSpeed < __UNIFORM_SLIDER_FLOAT1 ui_category = "Volumetric Fog"; ui_label = "Boundary Drift Speed"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip =
        "Temporal drift speed of the irregular Fog Start/End and\n"
        "Fog Height fade edges. This motion remains independent\n"
        "of the main wind system.\n"
        ""; > = 0.3;

uniform int EFX_Fog_LightPulseHeader < ui_type = "radio"; ui_category = "Volumetric Fog"; ui_label = " "; ui_text = "\nVolumetric Fog : Light Pulse"; ui_tooltip =
        "Section label, not a functional control. The settings\n"
        "below control pulse timing, intensity and color.\n"
        ""; > = 0;

uniform bool EFX_Fog_PulseEnable < ui_category = "Volumetric Fog"; ui_label = "Enable Light Pulse"; ui_tooltip =
        "Brightens the fog layer periodically (a light source\n"
        "pulsing through the haze). The pulse adds luminous energy\n"
        "in the Pulse Color, weighted by the local fog amount, so\n"
        "it glows only where fog exists.\n"
        ""; > = false;
uniform float EFX_Fog_PulseInterval < __UNIFORM_SLIDER_FLOAT1 ui_category = "Volumetric Fog"; ui_label = "Pulse Interval"; ui_min = 0.5; ui_max = 30.0; ui_step = 0.1; ui_tooltip =
        "Period of the pulsation in seconds.\n"
        ""; > = 4.0;
uniform float EFX_Fog_PulseDepth < __UNIFORM_SLIDER_FLOAT1 ui_category = "Volumetric Fog"; ui_label = "Pulse Depth"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Amplitude of the pulsation: how far the fog brightens\n"
        "toward the Pulse Color at each pulse peak.\n"
        ""; > = 0.5;
uniform float3 EFX_Fog_PulseColor < ui_category = "Volumetric Fog"; ui_label = "Pulse Color"; ui_type = "color"; ui_tooltip =
        "Color of the pulsing light added to the fog layer.\n"
        ""; > = float3(1.0, 0.85, 0.6);

// ---------------------------------------------------------------------------

// 4. Blending (centralized EchelonFX blending + standardized local override)
// ---------------------------------------------------------------------------
uniform bool EFX_Fog_OverrideBlend < ui_category = "Blending"; ui_category_toggle = 1; ui_label = "Override Blending Mode"; ui_tooltip =
        "When enabled, this effect uses its local Blend Mode and\n"
        "Opacity. Otherwise, it follows the Framework blending\n"
        "settings.\n"
        "";  ui_category_closed = 1;> = false;
uniform int EFX_Fog_Blend < ui_category = "Blending"; ui_label = "Blend Mode"; ui_type = "combo"; ui_items = "Normal\0Add\0Screen\0Multiply\0Overlay\0Soft Light\0Hard Light\0Difference\0Lighten\0Darken\0Color Dodge\0Color Burn\0Exclusion\0Hue\0Saturation\0Color\0Luminosity\0Linear Burn\0Linear Dodge\0Vivid Light\0Linear Light\0Pin Light\0Hard Mix\0"; ui_tooltip =
        "Selects how this effect is composited with the source\n"
        "image. Normal uses the standard effect composite; other\n"
        "modes apply the selected blend operation.\n"
        ""; > = 0;
uniform float EFX_Fog_Opacity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Blending"; ui_label = "Opacity"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Final mix between the game image and the composited fog\n"
        "result.\n"
        ""; > = 1.0;

uniform bool EFX_Fog_OverrideGrain <
    ui_category = "Film Grain";
    ui_category_toggle = 1;
    ui_label = "Override Film Grain";
    ui_tooltip =
        "Adds this effect's local Film Grain within its active\n"
        "region, after the Framework's full-screen grain pass.\n"
        "Disabled: no local grain is added.";
 ui_category_closed = 1;> = false;
uniform int EFX_Fog_Grain <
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
uniform float EFX_Fog_GrainAmount < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Film Grain Amount"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the framework's Film Grain Amount - only\n"
        "active when Override Film Grain is enabled. Strength of\n"
        "the grain (0 bypasses before any noise evaluation).\n"
        ""; > = 0.0;
uniform float EFX_Fog_GrainSize < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Film Grain Size"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.05; ui_tooltip =
        "LOCAL override of the framework's Film Grain Size - only\n"
        "active when Override Film Grain is enabled. Grain cell\n"
        "size in pixels.\n"
        ""; > = 1.0;
uniform float EFX_Fog_GrainAnchor < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Anchor"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the framework's Grain Anchor - only\n"
        "active when Override Film Grain is enabled. The luminance\n"
        "the grain response is centered on.\n"
        ""; > = 0.18;
uniform float EFX_Fog_GrainShadowReach < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Shadow Reach"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the framework's Grain Shadow Reach -\n"
        "only active when Override Film Grain is enabled. How far\n"
        "below the anchor the grain response fades out.\n"
        ""; > = 0.18;
uniform float EFX_Fog_GrainHighlightReach < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Highlight Reach"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the framework's Grain Highlight Reach -\n"
        "only active when Override Film Grain is enabled. How far\n"
        "above the anchor the grain response fades out.\n"
        ""; > = 0.5;
uniform float EFX_Fog_GrainDecorrelation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Color Decorrelation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "LOCAL override of the framework's Grain Color\n"
        "Decorrelation - only active when Override Film Grain is\n"
        "enabled. Mix between monochrome grain and independent\n"
        "per-channel dye-layer grain.\n"
        ""; > = 0.0;

uniform float EFX_Fog_GrainAnimationSpeed < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Film Grain"; ui_label = "Grain Animation Speed";
    ui_min = 0.0; ui_max = 4.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the Framework Grain Animation Speed.\n"
        "0 freezes the selected pattern; 1 is nominal; higher values\n"
        "accelerate its flicker or shimmer. Used only while Override\n"
        "Film Grain is enabled.";
> = 1.0;

// ---------------------------------------------------------------------------
// 5. Depth Buffer (centralized EchelonFX depth system + local override)
// ---------------------------------------------------------------------------
uniform bool EFX_Fog_OverrideDepth < ui_category = "Depth Buffer"; ui_category_toggle = 1; ui_label = "Override Depth Buffer"; ui_tooltip =
        "When enabled, this effect uses its local Depth Range\n"
        "settings. Otherwise, it follows the Framework depth\n"
        "settings.\n"
        "";  ui_category_closed = 1;> = false;
uniform int EFX_Fog_DepthLayer < ui_category = "Depth Buffer"; ui_label = "Depth Range"; ui_type = "combo"; ui_items = "Full Screen\0Foreground\0Midground\0Background\0Midground + Background\0Custom Range\0"; ui_tooltip =
        "Limits where the fog renders, in ReShade normalized\n"
        "linearized depth. Full Screen preserves full-frame\n"
        "behavior at zero extra gate cost; the named presets gate\n"
        "the fog to one depth band of the scene; Custom Range uses\n"
        "the two sliders below.\n"
        ""; > = 0;
uniform float EFX_Fog_DepthNear < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Near Depth Layer"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip =
        "Near culling point for the Custom Range preset, in\n"
        "normalized linearized depth (0 = near plane). Ignored by\n"
        "the other presets.\n"
        ""; > = 0.0;
uniform float EFX_Fog_DepthFar < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Far Depth Layer"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip =
        "Far culling point for the Custom Range preset, in\n"
        "normalized linearized depth (1 = far plane / sky). Ignored\n"
        "by the other presets.\n"
        ""; > = 1.0;
uniform float EFX_Fog_DepthCull < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Culling Softness"; ui_min = 0.0; ui_max = 0.25; ui_step = 0.005; ui_tooltip =
        "Width of the smooth transition at both culling points. 0\n"
        "produces a hard step; larger values feather the near/far\n"
        "boundaries so the gate never shows as a visible edge.\n"
        ""; > = 0.02;

// ---------------------------------------------------------------------------
// 6. Ray Tracing adds screen-space volumetric illumination to the selected
// base fog model. The Override toggle is the group's enable control;
// implementation and shared ray controls follow, with march-specific
// settings collected in the Advanced subgroup.
// ---------------------------------------------------------------------------
uniform bool EFX_Fog_OverrideRT < ui_category = "Ray Tracing"; ui_category_toggle = 1; ui_label = "Override Ray Tracing"; ui_tooltip =
        "When enabled, this effect runs its screen-space\n"
        "path-traced fog layer (selected below) regardless of the\n"
        "global Enable Ray Tracing toggle in 'EchelonFX |\n"
        "Framework'. The override is the enable: there is no\n"
        "separate local Enable Ray Tracing toggle. Path-Traced\n"
        "Lighting Strength must also be above 0 for the layer\n"
        "to contribute.\n"
        "";  ui_category_closed = 1;> = false;
uniform int EFX_Fog_RTImplementation < ui_category = "Ray Tracing"; ui_label = "Implementation"; ui_type = "combo"; ui_items = "Screen-Space Path March\0Exponential-Stride Path March\0Long-Range Scatter Rays\0Hybrid Screen-Space + Volumetric\0Volumetric Path Tracing\0"; ui_tooltip =
        "Selects the fog-lighting estimator from simpler to more\n"
        "advanced: uniform screen-space marching, exponential-step\n"
        "marching, long-range scatter, hybrid analytic single\n"
        "scattering, then secondary-scattering volumetric path\n"
        "tracing.\n"
        "\n"
        "Quality scales the bounded ray and step budgets."; > = 0;

// Preserve original shader implementation IDs after UI ranking.
int EFX_Fog_RTImplementation_Stable()
{
    const int selected = EFX_Fog_RTImplementation;
    switch (selected)
    {
        case 0: return 0;
        case 1: return 1;
        case 2: return 2;
        case 3: return 4;
        case 4: return 3;
        default: return selected;
    }
}
#define EFX_Fog_RTImplementation EFX_Fog_RTImplementation_Stable()

uniform float EFX_Fog_RTRayLength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "Ray Length"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.05; ui_tooltip =
        "Shared ray march reach multiplier of the path-traced fog\n"
        "layer. Scales the rays' optical-depth integration reach\n"
        "(how much fog each ray absorbs through). The screen-space\n"
        "gather disk itself is set by Fog Radius for every\n"
        "implementation.\n"
        ""; > = 1.0;
uniform int EFX_Fog_RTJitterPattern < ui_category = "Ray Tracing"; ui_label = "Jitter Pattern"; ui_type = "combo"; ui_items = "Off\0Interleaved Gradient\0Blue Noise\0"; ui_tooltip =
        "Off disables temporal decorrelation and keeps the phase\n"
        "frame-stable. Interleaved Gradient selects the procedural\n"
        "IGN phase and enables frame-to-frame golden-ratio\n"
        "rotation. Blue Noise selects the shared blue-noise phase\n"
        "and enables the same rotation.\n"
        ""; > = 0;
uniform float EFX_Fog_RTLightingStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "Path-Traced Lighting Strength"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip =
        "Master gain for the additive path-traced fog-light layer.\n"
        "This gain only contributes while Override Ray Tracing is\n"
        "enabled or the Framework's global Enable Ray Tracing\n"
        "switch is on.\n"
        ""; > = 0.0;

uniform int EFX_Fog_RTAdvancedHeader < ui_type = "radio"; ui_category = "Ray Tracing"; ui_label = " "; ui_text = "\nRay Tracing : Advanced"; ui_tooltip =
        "Section label, not a functional control. The settings\n"
        "below are the advanced parameters of the path-traced fog\n"
        "layer: march tuning (FAST Spatiotemporal Samples, March\n"
        "Step Length, Occlusion Shell Thickness, Occluded-Step\n"
        "Extinction) and scattering controls (Scattering Albedo for\n"
        "Volumetric Path Tracing, Hybrid Weight for Hybrid\n"
        "Screen-Space + Volumetric). The layer's output gain is the\n"
        "Path-Traced Lighting Strength control above this section.\n"
        ""; > = 0;
#if EFX_FAST_SAMPLING_AVAILABLE
uniform bool EFX_Fog_RTUseFAST < ui_category = "Ray Tracing"; ui_label = "FAST Spatiotemporal Samples"; ui_tooltip =
        "Use EA's FAST disk samples for fog gather-ray anchors.\n"
        "Ray count, radius and march estimator remain unchanged.\n"
        "Requires ReShade 5.9+. Disabled by default."; > = false;
#endif
uniform float EFX_Fog_RTStepLength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "March Step Length"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.05; ui_tooltip =
        "Optical-depth multiplier applied to every march step of\n"
        "the path-traced layer: higher values thicken the fog\n"
        "along each ray (faster Beer-Lambert extinction), lower\n"
        "values thin it. The ray and step counts are unchanged.\n"
        "1.0 is neutral.\n"
        ""; > = 1.0;
uniform float EFX_Fog_RTOcclusionBias < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "Occlusion Shell Thickness"; ui_min = 0.0; ui_max = 0.1; ui_step = 0.002; ui_tooltip =
        "Depth shell of the path rays' occlusion test, in normalized\n"
        "linearized depth: geometry closer to the camera than the\n"
        "tested point by less than this thickness partly blocks the\n"
        "ray's in-scatter collection (the block ramps up across the\n"
        "shell); geometry farther in front counts as foreground and\n"
        "does not block. Larger values widen the occluding band.\n"
        ""; > = 0.02;
uniform float EFX_Fog_RTOccludedStepExtinction < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "Occluded-Step Extinction"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "How much Beer-Lambert extinction from fully blocked\n"
        "steps is carried into later in-scattering. 0 preserves the\n"
        "legacy result and skips this work; 1 applies the full\n"
        "optical-depth share. Applies to every ray-march implementation,\n"
        "including Hybrid and Volumetric Path Tracing."; > = 0.0;

uniform float EFX_Fog_RTScatteringAlbedo < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "Scattering Albedo"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Single-scattering albedo of the Volumetric Path Tracing\n"
        "implementation: the per-step probability that a ray\n"
        "scatters (a Henyey-Greenstein secondary direction is\n"
        "sampled and a short depth-screened secondary segment\n"
        "traced) instead of passing straight through.\n"
        ""; > = 0.5;
uniform float EFX_Fog_RTHybridWeight < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "Hybrid Weight"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Merge weight of the Hybrid Screen-Space + Volumetric\n"
        "implementation: how much of the layer's radiance comes\n"
        "from the analytic volumetric term versus the screen-space\n"
        "march evidence.\n"
        ""; > = 0.5;
// 7. Adaptive Sampling group (the shared system group; governs the Scattered
// Fog spiral budget and the Ray Tracing path-march budget - the analytic
// implementations are loop-free and unaffected). The Override toggle follows
// the shared GI/AO contract: OFF
// resolves the policy through the framework's global Adaptive Sampling
// master switch (Fixed Quality when the framework is off or its switch is
// off); ON uses the local selection below.
uniform bool EFX_Fog_OverrideAS < ui_category = "Adaptive Sampling"; ui_category_toggle = 1; ui_label = "Override Adaptive Sampling"; ui_tooltip =
        "When enabled, this effect uses its own Sampling Policy\n"
        "selection below instead of the global setting published by\n"
        "the 'EchelonFX | Framework' effect's Adaptive Sampling\n"
        "group. Disabled by default: the effect follows the\n"
        "framework's global Enable Adaptive Sampling master switch\n"
        "(Fixed Quality while that switch is off).\n"
        "";  ui_category_closed = 1;> = false;
uniform int EFX_Fog_SamplingPolicy < ui_category = "Adaptive Sampling"; ui_label = "Sampling Policy"; ui_type = "combo"; ui_items = "Fixed Quality\0Depth/Edge Adaptive\0Frame-Time Guard\0Hybrid Adaptive\0"; ui_tooltip =
        "Selects how adaptive sampling allocates the Scattered Fog\n"
        "and ray-march budgets: Fixed Quality, Depth/Edge Adaptive,\n"
        "Frame-Time Guard, or Hybrid Adaptive.\n"
        ""; > = 0;
uniform float EFX_Fog_TargetFrameTimeMs < __UNIFORM_SLIDER_FLOAT1 ui_category = "Adaptive Sampling"; ui_label = "Target Frame Time (Ms)"; ui_min = 8.0; ui_max = 50.0; ui_step = 0.5; ui_tooltip =
        "Frame budget (milliseconds) at which the frame-time guard\n"
        "starts reducing the Scattered Fog sample count and the Ray\n"
        "Tracing path-march budgets; requires the Frame-Time Guard\n"
        "or Hybrid Adaptive policy override, or the framework's\n"
        "policy selecting this effect).\n"
        ""; > = 16.7;
uniform float EFX_Fog_MinimumBudgetRatio < __UNIFORM_SLIDER_FLOAT1 ui_category = "Adaptive Sampling"; ui_label = "Minimum Sample Budget Ratio"; ui_min = 0.25; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Lower bound on the Scattered Fog and Ray Tracing\n"
        "path-march sample budgets under frame-time pressure, as a\n"
        "ratio of the requested count (clamped to 0.25-1.0).\n"
        ""; > = 0.5;

// ---------------------------------------------------------------------------
// 8. Motion Vectors (the shared Motion Vectors consumer contract; the fog
//    noise positioning, the volumetric light shafts and the contribution
//    history all consume the vectors published by the Framework through the
//    canonical EchelonFX_Motion.fxh contract - no local re-estimation, and
//    no local override of the provider's Implementation or Quality).
//    The motion-compensated history blends the source-relative fog
//    contribution with the shared EFX_RT_TemporalHistory chain and stores it
//    through EFX_RT_TemporalStoreClamp (the Ambient Occlusion store
//    contract): RGB the clamped contribution, A the frame tag, with
//    diagnostic / post-processed / bypassed texels tagged negative.
// ---------------------------------------------------------------------------
uniform bool EFX_Fog_OverrideMotion < ui_category = "Motion Vectors"; ui_category_toggle = 1; ui_label = "Override Motion Vectors"; ui_tooltip =
        "When enabled, the fog systems apply their local Confidence\n"
        "Threshold to the vectors published by the Framework. When\n"
        "disabled, the Framework provider's validity and confidence\n"
        "gate decides which vectors the noise positioning, the light\n"
        "shafts and the contribution history accept. The shared\n"
        "estimator and its quality settings remain controlled by\n"
        "Framework.";  ui_category_closed = 1;> = false;
uniform float EFX_Fog_MotionConfidence < __UNIFORM_SLIDER_FLOAT1 ui_category = "Motion Vectors"; ui_label = "Confidence Threshold"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Consumer-side acceptance threshold on the published\n"
        "vectors' confidence, applied while 'Override Motion\n"
        "Vectors' is enabled. Higher values reject uncertain\n"
        "reprojections harder - fewer ghosting artifacts at the\n"
        "cost of more pixels falling back to the current-frame\n"
        "fog estimate."; > = 0.5;
uniform float EFX_Fog_HistoryWeight < __UNIFORM_SLIDER_FLOAT1 ui_category = "Motion Vectors"; ui_label = "History Weight"; ui_min = 0.0; ui_max = 0.95; ui_step = 0.05; ui_tooltip =
        "Reference blend for the previous-frame fog contribution at\n"
        "60 FPS, normalized by the current frame time and scaled by\n"
        "the shared Camera Movement Response. The reprojection is\n"
        "validated against the receiver motion and depth before any\n"
        "history is reused, which settles residual noise in the\n"
        "noise field and the path-traced light. Higher values\n"
        "stabilize the fog more but can trail lighting and wind\n"
        "changes. 0 keeps only the current frame."; > = 0.85;
uniform int EFX_Fog_HistoryClamp < ui_category = "Motion Vectors"; ui_label = "History Clamp"; ui_type = "combo"; ui_items = "Padded Range\0Variance Moments\0YCoCg Variance\0"; ui_tooltip =
        "Box shape of the store-time ghost clamp that confines the\n"
        "contribution entering the history (the shared store clamp;\n"
        "the same nine neighborhood fetches in all modes). Padded\n"
        "Range (default) is the classic [min, max] box widened by\n"
        "25% of its range per side."; > = 0;
uniform float EFX_Fog_AdaptiveFeedback < __UNIFORM_SLIDER_FLOAT1 ui_category = "Motion Vectors"; ui_label = "Adaptive Feedback"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Divergence-driven reduction of the history blend: when the\n"
        "history diverges from the current-frame fog estimate, the\n"
        "feedback drops toward 80% of the History Weight, so\n"
        "genuinely changing fog and lighting re-converge faster\n"
        "without lowering the stability of static areas."; > = 0.0;
uniform float EFX_Fog_MotionDecay < __UNIFORM_SLIDER_FLOAT1 ui_category = "Motion Vectors"; ui_label = "Motion Decay"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Motion-distance decay of the history blend: a reprojection\n"
        "that moves the history fetch far across the frame (256 px\n"
        "or more at full gain) receives no history, cutting smear\n"
        "trails from noisy vectors on fast pans. 0 keeps the fixed\n"
        "exponential blend."; > = 0.0;
uniform float EFX_Fog_HistorySharpening < __UNIFORM_SLIDER_FLOAT1 ui_category = "Motion Vectors"; ui_label = "History Sharpening"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Adds a zero-extra-fetch Laplacian detail boost to the\n"
        "validated four-tap history resample. Higher values restore\n"
        "local fog structure but can amplify temporal noise. 0 keeps\n"
        "the depth-weighted bilinear history unchanged."; > = 0.0;

// ---------------------------------------------------------------------------
// 9. Debanding & Dithering (centralized EchelonFX DD + local override)
// ---------------------------------------------------------------------------
uniform bool EFX_Fog_OverrideDD < ui_category = "Debanding & Dithering"; ui_category_toggle = 1; ui_label = "Override Debanding & Dithering"; ui_tooltip =
        "Adds local debanding and dithering within this effect's\n"
        "active region, after the Framework's full-screen pass.\n"
        "Disabled: no local DD is applied.";  ui_category_closed = 1;> = false;
uniform int EFX_Fog_DebandMode < ui_category = "Debanding & Dithering"; ui_label = "Debanding System"; ui_type = "combo"; ui_items = "Off\0Standard\0Advanced\0"; ui_tooltip =
        "Per-effect counterpart of the framework's 'Debanding\n"
        "system' selector, applied to this effect's composite\n"
        "output only while 'Override Debanding & Dithering' is\n"
        "enabled. Fog gradients are especially banding-prone, so\n"
        "the shared system applies here like on every integrating\n"
        "effect.\n"
        ""; > = 0;
uniform float EFX_Fog_DebandStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Debanding Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Per-effect counterpart of the framework's 'Debanding\n"
        "strength' slider. Applies only while 'Override Debanding &\n"
        "Dithering' is enabled.\n"
        ""; > = 0.75;
uniform float EFX_Fog_DebandThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Banding Detection Threshold"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.05; ui_tooltip =
        "Per-effect counterpart of the framework's 'Banding\n"
        "detection threshold' slider, in LSB units of the resolved\n"
        "output bit depth. Applies only while 'Override Debanding &\n"
        "Dithering' is enabled.\n"
        ""; > = 1.0;
uniform int EFX_Fog_DebandSampling < ui_category = "Debanding & Dithering"; ui_label = "Sampling Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip =
        "Per-effect counterpart of the framework's 'Sampling\n"
        "quality' selector for the debanding neighborhood. Global\n"
        "follows the shared quality level of the 'EchelonFX |\n"
        "Framework' effect. Applies only while 'Override Debanding\n"
        "& Dithering' is enabled.\n"
        ""; > = 4;
uniform int EFX_Fog_DitherMode < ui_category = "Debanding & Dithering"; ui_label = "Dithering System"; ui_type = "combo"; ui_items = "Off\0Ordered\0Blue Noise\0"; ui_tooltip =
        "Per-effect counterpart of the framework's 'Dithering\n"
        "system' selector, applied after debanding right before the\n"
        "quantizing output write. Applies only while 'Override\n"
        "Debanding & Dithering' is enabled.\n"
        ""; > = 0;
uniform float EFX_Fog_DitherStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Dithering Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Per-effect counterpart of the framework's 'Dithering\n"
        "strength' slider: 1.0 is the classic full-scale dither\n"
        "(+/- 0.5 LSB of the resolved output bit depth). Applies\n"
        "only while 'Override Debanding & Dithering' is enabled.\n"
        ""; > = 1.0;
uniform int EFX_Fog_OutputBitDepth < ui_category = "Debanding & Dithering"; ui_label = "Output Bit Depth"; ui_type = "combo"; ui_items = "Auto\06-bit\08-bit\010-bit\016-bit\0"; ui_tooltip =
        "Per-effect counterpart of the framework's 'Output bit\n"
        "depth' selector: Auto resolves through ReShade's runtime\n"
        "color-depth macros. Applies only while 'Override Debanding\n"
        "& Dithering' is enabled.\n"
        ""; > = 0;

// ---------------------------------------------------------------------------
// 10. Debug (centralized EchelonFX debug routing)
// ---------------------------------------------------------------------------
uniform int EFX_Fog_Debug < ui_category = "Debug"; ui_label = "Debug View"; ui_type = "combo"; ui_items = "Normal\0Split Screen A/B\0Raw Effect\0Absolute Difference\0Signed Contribution\0Depth Buffer\0Fog Amount\0Fog Color\0Animation Signal\0Motion Field\0Banding Detection\0Debanding Contribution\0Dithering Signal\0Path-Traced Light\0"; ui_tooltip =
        "Diagnostic views. 0-5 are the shared debug views (Normal,\n"
        "Split Screen A/B against the framework-captured pristine\n"
        "frame, Raw Effect, Absolute Difference, Signed\n"
        "Contribution, Depth Buffer). View 6 shows the computed fog\n"
        "amount. View 7 shows the final fog color including the\n"
        "ambient coloration, the scattering tint and the animation\n"
        "light; 8 the animation signal, 9 the motion field and 13 the\n"
        "path-traced light; 10-12 preview the Debanding & Dithering\n"
        "systems.\n"
        "";  ui_category_closed = 1;> = 0;

// ===========================================================================
// Shared helpers
// ===========================================================================
// Two-octave value noise built on the shared deterministic hash from
// EchelonFX_Common.fxh (no texture fetches, no temporal term of its own -
// the drift comes from the wind offset, not from the hash).
float EFX_Fog_ValueNoise(float2 p)
{
    float2 i = floor(p);
    float2 f = frac(p);
    f = f * f * (3.0 - 2.0 * f);
    float a = EFX_Deband_Hash12(i);
    float b = EFX_Deband_Hash12(i + float2(1.0, 0.0));
    float c = EFX_Deband_Hash12(i + float2(0.0, 1.0));
    float d = EFX_Deband_Hash12(i + float2(1.0, 1.0));
    return lerp(lerp(a, b, f.x), lerp(c, d, f.x), f.y);
}

float EFX_Fog_NoiseField(float2 p)
{
    return saturate(0.65 * EFX_Fog_ValueNoise(p) + 0.35 * EFX_Fog_ValueNoise(p * 2.17 + 11.31));
}

// Resolves the fog color from the active Color Preset through the shared
// centralized preset resolver (Core/EchelonFX_SceneColor.fxh): Natural uses
// the fog's own tailored misty blue-grey (the same value the Color control
// defaults to); Chroma couples the tint to the pixel's own light-source
// chromaticity through the local luminance-normalized estimate - no
// neighborhood fetch, so a bright source elsewhere cannot ghost into the
// fog; Chromaticity Luma and Luminance Hue derive from source chroma/luma and
// the Fog Color control; Source applies the pixel's source (scene) color,
// clamped non-negative; Custom uses the Fog Color control. The chroma
// adaptation (the shared
// EFX_VCore_ColorAdaptation law) then couples the resolved palette toward
// the neighborhood's dominant chromaticity on top of ANY preset - its 8-tap
// ring is fetched only while the control is above 0, and the whole step is
// skipped at the default 0 (bit-identical).
// Returns a non-negative RGB.
float3 EFX_Fog_ResolveColor(float2 uv, float3 sourceColor)
{
    const float3 fogPresetChroma = (EFX_Fog_ColorPreset == EFX_PRESET_CHROMA)
        ? EFX_VCore_LocalChroma(sourceColor) : 1.0.xxx;
    const float3 fogEnvChroma = (EFX_Fog_ColorAdaptation > 0.0)
        ? EFX_VCore_DominantChroma(uv, sourceColor) : 1.0.xxx;
    const float3 color = EFX_ResolveColorPreset(EFX_Fog_ColorPreset, float3(0.65, 0.72, 0.80),
                                                 EFX_Fog_CustomColor, sourceColor, fogPresetChroma);
    float3 resolved = max(color, 0.0.xxx);
    resolved = EFX_VCore_ColorAdaptation(resolved, fogEnvChroma, EFX_Fog_ColorAdaptation);
    return resolved;
}

// ===========================================================================
// Composite pixel shader
// ===========================================================================
// Resolve one aspect-correct camera projection for positioning and ray reconstruction.
// The Framework publishes a vertical FOV; the local axis selector is used
// only for Custom or when the Framework is inactive.
void EFX_Fog_CameraTangentPair(bool frameworkActive, float frameworkFov,
                            out float tanV, out float tanH)
{
    EFX_CameraProjection_TangentPair(
        frameworkActive, frameworkFov,
        EFX_Fog_FOVSource, EFX_Fog_FieldOfView,
        EFX_Fog_FieldOfViewAxis, tanV, tanH);
}

float4 EFX_Fog_CompositeCore(float4 pos, float2 uv, float4 src, bool physicalOnly, float receiverDepth,
                             out float4 physicalLayerOut, out float fogDepthOut, out float4 motionOut)
{
    // Every early exit publishes a neutral physical layer. fogDepthOut (-1
    // until the march resolves a receiver) and motionOut (zero until the
    // positioning fetches the Framework flow) feed the layer pass's
    // motion-compensated contribution history without re-sampling.
    physicalLayerOut = float4(src.rgb, 0.0);
    fogDepthOut = -1.0;
    // Negative validity marks "flow not fetched" so the layer pass can fetch
    // it for the history chain on paths that never consumed the flow.
    motionOut = float4(0.0, 0.0, 0.0, -1.0);

    // EchelonFX framework control resolution: each per-system Override toggle
    // routes that system to this effect's own uniforms; otherwise the global
    // values published by the "EchelonFX | Framework" effect apply. When the
    // framework is not running, the shipped EchelonFX defaults keep
    // rendering identical.
    float4 EFX_FW0 = EFX_Kernel_Texel(0);
    float4 EFX_FW1 = EFX_Kernel_Texel(1);
    float4 EFX_FW2 = EFX_Kernel_Texel(2);
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_Fog_FrameCount);
    const EFX_DepthState depthState = EFX_Kernel_DepthState(EFX_Fog_OverrideDepth, EFX_Fog_DepthLayer, EFX_Fog_DepthNear, EFX_Fog_DepthFar, EFX_Fog_DepthCull, EFX_Fog_DepthAvailable, EFX_FWActive, EFX_FW0, EFX_FW1);
    const int blendMode = EFX_Kernel_PickI(EFX_Fog_OverrideBlend, EFX_Fog_Blend, EFX_FWActive, (int)EFX_FW2.x, EFX_KERNEL_BLEND_MODE);
    const float opacity = EFX_Kernel_PickF(EFX_Fog_OverrideBlend, EFX_Fog_Opacity, EFX_FWActive, EFX_FW2.y, EFX_KERNEL_OPACITY);
    const int quality = EFX_Kernel_Quality(EFX_Fog_Quality, EFX_FWActive, (int)EFX_FW2.z, EFX_KERNEL_QUALITY);
    const int debugMode = EFX_Kernel_Debug(EFX_Fog_Debug, EFX_FWActive, (int)EFX_FW2.a);
    // Framework DD controls: texel 4 feeds the shared diagnostic preview and
    // the local override's Global sampling entry (see below); texel 5 feeds
    // the override-off preview only. Normal output inherits the Framework's
    // earlier full-screen DD pass.
    // Texel 4 is needed for the override-off shared preview AND under the
    // override while the local Sampling Quality is Global (the resolver's
    // two-hop reads the framework's sampling tier from texel 4.w in that
    // combination, so zeroing it would silently demote the local Global
    // entry to the Performance tier). Texel 5 is never consumed under the
    // override (every texel-5 field routes to the local controls).
    const bool ddLocalGlobalSampling = EFX_Fog_OverrideDD && EFX_FWActive
        && clamp(EFX_Fog_DebandSampling, 0, EFX_QUALITY_GLOBAL) == EFX_QUALITY_GLOBAL;
    const bool ddNeeded = EFX_FWActive
        && ((!EFX_Fog_OverrideDD && (debugMode >= 10 && debugMode <= 12))
            || ddLocalGlobalSampling);
    float4 EFX_FW4 = ddNeeded ? EFX_Kernel_Texel(4) : float4(0.0, 0.0, 0.0, 0.0);
    float4 EFX_FW5 = (ddNeeded && !EFX_Fog_OverrideDD)
                   ? EFX_Kernel_Texel(5) : float4(0.0, 0.0, 0.0, 0.0);
    // Adaptive Sampling policy uses the same enum mapping locally and in the
    // Framework. Inherited mode resolves the global master switch and policy;
    // local override selects the effect's policy directly.
    const bool asControlsNeeded = !EFX_Fog_OverrideAS && EFX_FWActive;
    float4 EFX_FW6AS = asControlsNeeded ? EFX_Kernel_Texel(6) : float4(0.0, 0.0, 0.0, 0.0);
    // This effect applies only its local grain override. Framework-global
    // grain is processed by the Framework pass, so no global grain control
    // texels are needed in this effect's state resolver.
    float4 EFX_FW10 = 0.0.xxxx;
    float4 EFX_FW11 = 0.0.xxxx;
    const EFX_GrainState grainState = EFX_Kernel_GrainState(EFX_Fog_OverrideGrain, EFX_Fog_Grain, EFX_Fog_GrainAmount, EFX_Fog_GrainSize,
                                                            EFX_Fog_GrainAnchor, EFX_Fog_GrainShadowReach, EFX_Fog_GrainHighlightReach,
                                                            EFX_Fog_GrainDecorrelation, EFX_Fog_GrainAnimationSpeed, EFX_FWActive, EFX_FW10, EFX_FW11);
    // Ray Tracing resolution (the shared GI/AO contract): texels 7-8
    // carry the framework's global Ray Tracing switch and the shared RT
    // parameters. The Override Ray Tracing toggle routes the layer to this
    // effect's own uniforms; otherwise the framework's shared values apply and
    // the framework's global Enable Ray Tracing master switch governs the
    // layer's enable state (the override IS the enable when on).
    const bool rtControlsNeeded = !EFX_Fog_OverrideRT && EFX_FWActive;
    // FOV inheritance is independent of the Ray Tracing override: when the
    // source selector is Framework, CameraTangentPair still needs texel 7.z.
    const bool frameworkFovNeeded = EFX_FWActive && EFX_Fog_FOVSource == 0;
    float4 EFX_FW7RT = (rtControlsNeeded || frameworkFovNeeded)
        ? EFX_Kernel_Texel(7) : 0.0.xxxx;
    float4 EFX_FW8RT = rtControlsNeeded ? EFX_Kernel_Texel(8) : 0.0.xxxx;
    const EFX_RTGlobalState rtState = EFX_Kernel_RTState(EFX_Fog_OverrideRT, EFX_FWActive, EFX_FW7RT, EFX_FW8RT,
                                                         EFX_Fog_RTRayLength,
                                                         EFX_Fog_RTJitterPattern);
    float4 EFX_FW9AS = 0.0.xxxx;
    // The global minimum-budget floor is consumed only by Frame-Time Guard
    // and Hybrid Adaptive. Local override and fixed/depth-edge policies do
    // not read texel 9.y, so skip that control fetch unless its shared value
    // can affect this frame's sample count.
    if (!EFX_Fog_OverrideAS && EFX_FWActive && EFX_FW6AS.y > 0.5 && EFX_FW6AS.z >= 2.0)
    {
        EFX_FW9AS = EFX_Kernel_Texel(9);
    }
    const EFX_AdaptiveSamplingState adaptiveState = EFX_Kernel_AdaptiveSamplingState(EFX_Fog_OverrideAS, EFX_Fog_SamplingPolicy, EFX_Fog_TargetFrameTimeMs, EFX_Fog_MinimumBudgetRatio, 0.0, EFX_FWActive, EFX_FW6AS, EFX_FW9AS);
    const int samplingPolicyResolved = adaptiveState.policy;
    // The frame-time guard's budget resolution: while Override Adaptive
    // Sampling is off, the FRAMEWORK's own global target and floor (its
    // Adaptive Sampling group: texel 6.w and texel 9.y) drive the guard - the
    // local sliders are inert exactly as their tooltips document. With the
    // framework inactive the shipped local defaults keep rendering
    // identical.
    const float asTargetMs   = adaptiveState.targetFrameTimeMs;
    const float asMinRatio   = adaptiveState.minimumBudgetRatio;
    const EFX_DebandDitherState ddState = EFX_Kernel_DebandDitherState(EFX_Fog_OverrideDD, EFX_Fog_DebandMode, EFX_Fog_DebandStrength, EFX_Fog_DebandThreshold, EFX_Fog_DebandSampling, EFX_Fog_DitherMode, EFX_Fog_DitherStrength, EFX_Fog_OutputBitDepth, EFX_FWActive, EFX_FW4, EFX_FW5, (int)EFX_FW2.z);
    const float strength = saturate(EFX_Fog_Strength);
    // The shared fog parameters as mutable locals: the Atmospheric Motion
    // animation strategically modulates them (density patches, boundary
    // breathing, response warping) before every implementation branch reads
    // them, so the motion reshapes the actual fog contract instead of only
    // multiplying the final amount.
    float fogStart = EFX_Fog_FogStart;
    float fogEnd = EFX_Fog_FogEnd;
    float density = max(EFX_Fog_Density, 0.0);
    float fogCurve = max(EFX_Fog_FogCurve, 0.05);
    // Early-Bypass (single-exit form): the composite is exactly the source
    // when the depth is unusable (every implementation needs the depth
    // buffer) or when the fog is not configured (Strength <= 0, or zero base
    // density with no Humidity). The bypass skips the kernel body below
    // through an explicit [branch] on the hoisted flag: the depth fetch, the
    // scene-brightness gate, every density model branch, the atmospheric
    // motion block, the band-mask depth gate and the composite-masked
    // contribution math all fold out (bit-identical fast path to the source;
    // the out-parameters keep their neutral publishes - fogDepthOut stays -1
    // and motionOut stays unfetched). The bypass shares the full path's one
    // Debanding & Dithering stage and one debug compositor: the hoisted
    // presence is zero, so the scoped stage is a no-op on normal output,
    // while the shared previews (10-12) render on the untouched source
    // through the same stage exactly as the removed exit did (ddPreview pins
    // the scope at 1.0 in both override states). The own diagnostics keep
    // their truthful readout - views 7-9 and 13 return the constant black
    // below on both bypass causes, and view 6 (Fog Amount) keeps the magenta
    // depth-unusable signal of the Depth Buffer view by passing through the
    // shared tail (the guard's usability term exempts exactly that view).
    const bool fogConfigured = strength > 0.0 && (density > 0.0 || EFX_Fog_Humidity > 0.0);
    const bool bypass = !depthState.usable || !fogConfigured;
    float4 rawFog = src;
    float4 finalColor = src;
    float region = 0.0;
    float fogPresence = 0.0;
    [branch] if (bypass && ((debugMode >= 6 && debugMode <= 9) || debugMode == 13)
                 && (depthState.usable || debugMode != 6))
        return float4(0.0.xxx, 1.0);
    [branch] if (!bypass)
    {
        // Depth and luma are sampled after the bypass: the bypass path needs
        // neither (its composite is the untouched source), so they cost nothing
        // in the neutral configuration. fogDepth is reused by the depth gate
        // below through EFX_Kernel_DepthGateD, so the gate never re-fetches the
        // texel it already holds.
        const float fogDepth = (receiverDepth >= 0.0) ? receiverDepth : EFX_SampleDepth(uv);
        fogDepthOut = fogDepth;
        const float lumaC = EFX_Luma(src.rgb);
        // Scene-light response, evaluated lazily below (Color Scattering block).
        // The Scattered glow term multiplies it by Color Scattering, so the
        // neutral 1.0 placeholder is inert while the block is skipped.
        float fogLightResponse = 1.0;

        // ---------------------------------------------------------------------
        // Positioning Space resolution (the centralized EFX_Spatial_ contract,
        // Core/EchelonFX_RayTracingSpatial.fxh): the fog's noise fields (the
        // atmospheric motion and the organic boundaries) anchor through the
        // shared four-space selection, the same contract the Volumetric Dust
        // effect's noise fields and the Virtual Lights anchors consume. One
        // shared tangent pair serves every consumer (the noise positioning here
        // AND the path-traced layer's rays below - the Ray Tracing group's
        // Camera Field of View contract; one camera, one FOV).
        // ---------------------------------------------------------------------
        const int positionSpace = (EFX_Fog_PositionSpace >= 0 && EFX_Fog_PositionSpace <= 3) ? EFX_Fog_PositionSpace : 0;
        const float cameraResponse = saturate(EFX_Fog_CameraResponse);
        float tanV, tanH;
        EFX_Fog_CameraTangentPair(EFX_FWActive, EFX_FW7RT.z, tanV, tanH);
        const bool spatialFieldActive =
            (EFX_Fog_WindEnable && EFX_Fog_WindStrength > 0.0)
            || EFX_Fog_BoundaryIrregularity;

        // View and Receiver-Tangent share one depth/normal cursor-plane fit.
        // Camera Movement Response also controls its multi-baseline refinement.
        float3 mouseOffsetPerDepth = 0.0.xxx;
        if (cameraResponse > 0.0 && spatialFieldActive
            && (positionSpace == 0 || positionSpace == 3))
            mouseOffsetPerDepth = EFX_Spatial_HybridMouseOffsetPerDepthRefined(
                tanV, tanH, cameraResponse);

        // Flow is consumed by Motion-Weighted, Screen Space and Receiver-Tangent
        // positioning and by the motion-compensated contribution history (the
        // full-resolution layer pass only; the coarse estimators never blend).
        // Zero response skips publication and per-pixel motion-texture sampling.
        // The consumer-side Confidence Threshold (the Motion Vectors group)
        // applies only while Override Motion Vectors is enabled; otherwise the
        // Framework provider's own validity gate decides.
        const float motionConfidenceThreshold = EFX_Fog_OverrideMotion ? EFX_Fog_MotionConfidence : -1.0;
        const bool historyChainActive = !physicalOnly && EFX_Fog_HistoryWeight > 0.0
            && cameraResponse > 0.0;
        float2 motionUV = 0.0.xx;
        bool motionValid = false;
        float motionConfidence = 0.0;
        float4 motionSample = 0.0.xxxx;
        const bool motionConsumerActive = (cameraResponse > 0.0 && spatialFieldActive
            && (positionSpace == 1 || positionSpace == 2 || positionSpace == 3))
            || historyChainActive;
    #if EFX_API_D3D9
        [flatten]
    #else
        [branch]
    #endif
        if (motionConsumerActive && EFX_Motion_Published(EFX_Fog_FrameCount))
        {
            motionSample = EFX_Motion_Sample(uv);
            motionValid = EFX_Motion_IsValid(motionSample)
                && (motionConfidenceThreshold < 0.0
                    || EFX_Motion_Confidence(motionSample) >= motionConfidenceThreshold);
            motionConfidence = EFX_Motion_Confidence(motionSample);
            motionUV = motionSample.rg;
            motionOut = motionSample;
        }

        const float2 screenCameraUV = (positionSpace == 2)
            ? EFX_Spatial_ScreenCameraOffsetUV(
                motionUV, motionValid, motionConfidence, cameraResponse)
            : 0.0.xx;
        const float motionPixels = length(motionUV * float2(BUFFER_WIDTH, BUFFER_HEIGHT));
        const float2 receiverTangentMotionUV = (positionSpace == 3 && motionValid)
            ? motionUV * EFX_CameraProjection_MotionWeightedFactor(
                motionConfidence, motionPixels)
            : motionUV;

        // View Space is depth-anchored. Screen Space remains display-fixed,
        // while Receiver-Tangent preserves at least 75% of view-space placement.
        float noisePhaseBase = EFX_VCore_DepthAnchoredPhase(fogDepth);
        const float screenPhaseBase = dot(
            uv - screenCameraUV, float2(BUFFER_ASPECT_RATIO, 1.0)) * 5.0;
        [flatten] if (positionSpace == 2)
            noisePhaseBase = screenPhaseBase;
        else if (positionSpace == 3)
            noisePhaseBase = lerp(
                noisePhaseBase, screenPhaseBase,
                EFX_CameraProjection_HybridDepthWeight(fogDepth, fogDepth, 1.0));

        // View = cursor/depth parallax; Motion-Weighted = confidence-weighted
        // flow; Screen = screenCameraUV above; Receiver-Tangent combines flow
        // with the depth-derived cursor-plane movement.
        float2 noiseLateral = 0.0.xx;
        if (cameraResponse > 0.0 && spatialFieldActive && positionSpace == 0)
        {
            const float3 viewPosition = EFX_RT_ViewPos(uv, fogDepth, tanV, tanH);
            noiseLateral = viewPosition.xy + EFX_Spatial_ViewMouseOffset(
                mouseOffsetPerDepth, fogDepth, cameraResponse).xy;
        }
        else if (cameraResponse > 0.0 && spatialFieldActive && positionSpace == 1)
        {
            const float3 viewPosition = EFX_RT_ViewPos(uv, fogDepth, tanV, tanH);
            noiseLateral = viewPosition.xy + EFX_Spatial_MotionAnchorOffsetWeighted(
                motionUV, motionValid, motionConfidence, fogDepth,
                tanV, tanH, cameraResponse).xy;
        }
        else if (cameraResponse > 0.0 && spatialFieldActive && positionSpace == 3)
        {
            noiseLateral = EFX_Spatial_HybridMarchPosition(
                uv, fogDepth, 1.0, fogDepth, receiverTangentMotionUV, motionValid,
                cameraResponse, mouseOffsetPerDepth, tanV, tanH).xy;
        }

        // -------------------------------------------------------------------------
        // Fog density models. Each branch produces fogAmount in [0,1] and a
        // per-implementation fog light term (the scene light that illuminates the
        // fog), then the shared post-processing applies identically to all.
        // -------------------------------------------------------------------------
        float fogAmount = 0.0;
        // Wind and Organic Boundaries may deform only the screen-space
        // Fog Height gradient edge; the fog's spatial field remains untouched.
        float fogHeightBoundaryOffset = 0.0;
        float fogLight = lumaC;
        float3 scatteringColor = 0.0.xxx;
        // Density/extinction remains active independently; this gate controls
        // only the additive scattered-light and path-traced lighting systems.
        const bool fogScatteringActive = EFX_Fog_ColorScattering > 0.0
            && (EFX_Fog_Scattering > 0.0
                || (EFX_Fog_GlowGain > 0.0 && EFX_Fog_Visibility > 0.0));
        const float rtLightingStrength = max(EFX_Fog_RTLightingStrength, 0.0);
        float animDebug = 0.0;
        // The Motion Field diagnostic (view 9) renders the modulation signal:
        // 0 when the atmospheric motion is off (no motion is the truthful
        // readout, matching the neutral bypass path), the noise field when the
        // motion block below runs.
        float noiseDebug = 0.0;

        // Atmospheric Motion: temporal + scene-depth modulation of the shared
        // fog contract. The motion derives exclusively from the fog's own
        // inherent shared settings: it temporally modulates Fog Density
        // (patches thin and thicken, plus the gust fronts), Fog Start/Fog End
        // (boundary breathing with decorrelated octaves) and Fog Curve
        // (response warping). The noise domain anchors through the centralized
        // Positioning Space selection resolved above (the depth-anchored phase
        // in View Space, the motion-compensated lateral domain in Motion-Weighted,
        // the display-keyed phase in Screen Space).
    #if EFX_API_D3D9
        [flatten]
    #else
        [branch]
    #endif
        if (EFX_Fog_WindEnable && EFX_Fog_WindStrength > 0.0)
        {
            const float motionStrength = saturate(EFX_Fog_WindStrength);
            const float t = EFX_Fog_Timer * 0.001 * (0.05 + EFX_Fog_WindSpeed * 0.30);
            // Drift: a slow temporal + depth noise domain. The phase base is the
            // Positioning Space anchor (resolved above: the depth-anchored phase
            // in View Space or Motion-Weighted, the display-keyed phase in Screen Space) and
            // the Motion-Weighted lateral term rides through noiseLateral (scaled by
            // the same 5.0 phase-per-unit contract as the depth anchor, so the
            // lateral structure matches the depth structure's spatial
            // frequency).
            float2 p = float2(noisePhaseBase + t + noiseLateral.x * 5.0,
                              t * 0.7 + noiseLateral.y * 5.0);
            // Turbulence layer: domain-warp through decorrelated noise octaves
            // (swirling dispersion - fog curls instead of uniform breathing).
    #if EFX_API_D3D9
            [flatten]
    #else
            [branch]
    #endif
            if ((EFX_Fog_WindBehavior == 1 || EFX_Fog_WindBehavior == 3) && EFX_Fog_WindTurbulence > 0.0)
            {
                float2 warp = float2(EFX_Fog_NoiseField(p * 0.53 + 4.7), EFX_Fog_NoiseField(p * 0.53 + 9.3));
                p += (warp - 0.5) * (EFX_Fog_WindTurbulence * 6.0);
            }
            const float motion = EFX_Fog_NoiseField(p);
            // Gust layer: periodic temporal density pulses (traveling fronts
            // through the depth-anchored phase).
            float gustMod = 1.0;
    #if EFX_API_D3D9
            [flatten]
    #else
            [branch]
    #endif
            if ((EFX_Fog_WindBehavior == 2 || EFX_Fog_WindBehavior == 3) && EFX_Fog_WindGusts > 0.0)
            {
                const float gustPhase = t * 3.14159 - noisePhaseBase * 0.5;
                const float gust = 0.5 + 0.5 * sin(gustPhase);
                gustMod = lerp(1.0, 0.35 + 0.9 * gust, saturate(EFX_Fog_WindGusts));
            }
            // Density: patches thin toward nothing and thicken elsewhere.
            density *= lerp(1.0, 0.35 + 1.3 * motion, motionStrength) * gustMod;
            // Boundaries: Fog Start and Fog End breathe with decorrelated octaves
            // (sampled at offset domains so the edges move independently of the
            // density patches).
            const float edgeA = EFX_Fog_NoiseField(p * 0.71 + 17.2);
            const float edgeB = EFX_Fog_NoiseField(p * 0.77 + 29.4);
            fogStart = saturate(fogStart + (edgeA - 0.5) * 0.08 * motionStrength);
            fogEnd = saturate(fogEnd + (edgeB - 0.5) * 0.08 * motionStrength);
            // Reuse the existing wind octaves to animate the Fog Height edge.
            // This changes only the later screen-space opacity gradient.
            fogHeightBoundaryOffset += ((edgeA + edgeB) * 0.5 - 0.5)
                                       * 0.04 * motionStrength;
            // Response shape: Fog Curve warps with a third decorrelated octave.
            const float curveN = EFX_Fog_NoiseField(p * 0.83 + 41.6);
            fogCurve = max(fogCurve * lerp(1.0, 0.5 + curveN, motionStrength * 0.35), 0.05);
            noiseDebug = saturate(motion * gustMod);
        }

        // Organic boundary irregularity: per-pixel noise modulates
        // fogStart/fogEnd to create wavy, uneven, dynamic edges.
    #if EFX_API_D3D9
        [flatten]
    #else
        [branch]
    #endif
        if (EFX_Fog_BoundaryIrregularity)
        {
            // The boundary noise phase under the Positioning Space selection:
            // View Space keys it on the scene depth (the boundary stays fixed
            // to the fog at each depth - the grounding), Motion-Weighted adds
            // the motion-compensated lateral term (the same noiseLateral the
            // wind domain consumes, scaled by the boundary's own noise scale so
            // the lateral frequency matches the boundary's depth frequency),
            // display-fixed form returns).
            float2 bShift = noiseLateral * EFX_Fog_BoundaryNoiseScale;
            float boundaryPhase = fogDepth * EFX_Fog_BoundaryNoiseScale;
            const float screenBoundaryPhase =
                dot(uv - screenCameraUV, float2(BUFFER_ASPECT_RATIO, 1.0))
                * EFX_Fog_BoundaryNoiseScale;
            [flatten] if (positionSpace == 2)
                boundaryPhase = screenBoundaryPhase;
            else if (positionSpace == 3)
                boundaryPhase = lerp(boundaryPhase, screenBoundaryPhase,
                    EFX_CameraProjection_HybridDepthWeight(fogDepth, fogDepth, 1.0));
            float driftT = EFX_Fog_Timer * 0.001 * EFX_Fog_BoundaryDriftSpeed;
            float boundaryNoise = EFX_Fog_NoiseField(float2(boundaryPhase + driftT + bShift.x, driftT * 0.7 + bShift.y));
            float boundaryNoise2 = EFX_Fog_NoiseField(float2(boundaryPhase * 1.3 + 11.7 - driftT * 0.5 + bShift.x * 1.3, driftT * 0.3 + bShift.y));
            float wobble = (boundaryNoise - 0.5) * EFX_Fog_BoundaryNoiseStrength;
            float wobble2 = (boundaryNoise2 - 0.5) * EFX_Fog_BoundaryNoiseStrength;
            fogStart = saturate(fogStart + wobble);
            fogEnd = saturate(fogEnd + wobble2);
            // Reuse these decorrelated boundary samples for the Fog Height
            // gradient edge, without altering volume-space coordinates.
            fogHeightBoundaryOffset += ((boundaryNoise + boundaryNoise2) * 0.5 - 0.5)
                                       * EFX_Fog_BoundaryNoiseStrength * 0.5;
        }

        // Humidity: a baseline haze floor plus a softened density curve.
        const float fogHumidity = saturate(EFX_Fog_Humidity);
        if (fogHumidity > 0.0)
        {
            density = density + 0.10 * fogHumidity;
            fogCurve = lerp(fogCurve, max(fogCurve * 0.7, 0.25), fogHumidity);
        }

        // Inverted-span normalization is shared by every density model. Sort
        // the bounds once, then use an epsilon-bounded span for the continuous
        // extinction models. This keeps inverted or nearly equal bounds stable
        // and prevents the implementations from diverging at the same settings.
        // Runs after the wind's boundary breathing, so a transient inversion
        // near equal boundaries cannot survive into the dispatch either. Equal
        // boundaries keep the 0.001 hairline span (the extinction models need a
        // span; the Depth Band model selects nothing at zero width).
        if (fogStart > fogEnd)
        {
            const float spanSwap = fogStart;
            fogStart = fogEnd;
            fogEnd = spanSwap;
        }
        const float fogSpan = max(fogEnd - fogStart, 0.001);

        // Fog Height fades fog out from the top of the display and returns
        // to full opacity below the selected transition. This is an opacity
        // mask only; it does not transform the volume or camera projection.
        const float fogHeight = saturate(EFX_Fog_FogHeight);
        float fogHeightMask = 1.0;
        [flatten] if (fogHeight > 0.0)
        {
            // Reuse the atmospheric boundary signal to animate the fade extent.
            // The neutral zero setting bypasses the mask bit-for-bit.
            const float fadeEnd = max(
                saturate(fogHeight * (1.0 + fogHeightBoundaryOffset)), EFX_EPSILON);
            fogHeightMask = smoothstep(0.0, fadeEnd, saturate(uv.y));
        }

        // Opt-in world-anchored height falloff: unlike the display-fixed mask
        // above, the exponential gradient keys on the pixel's view-space height
        // (reconstructed from the positioning block's tanV and the fog depth
        // already held), so the fog band stays anchored to the world horizon
        // when the camera pitches. One falloff unit halves the fog per 0.5
        // camera-relative height units above the offset; 0 is an exact bypass.
        float fogHeightFalloffMask = 1.0;
        [flatten] if (EFX_Fog_HeightFalloff > 0.0)
        {
            const float viewHeight = (1.0 - 2.0 * uv.y) * tanV * fogDepth;
            const float aboveOffset = max(viewHeight - EFX_Fog_HeightOffset, 0.0);
            fogHeightFalloffMask = exp2(-max(EFX_Fog_HeightFalloff, 0.0) * aboveOffset * 2.0);
        }
 

        if (EFX_Fog_Implementation == 1)
        {
            // Homogeneous Fog: Koschmieder-style exponent extinction. The density
            // control IS the exponent of the power law over the fog span.
            float spanPos = saturate((fogDepth - fogStart) / fogSpan);
            float exponent = lerp(8.0, 0.35, saturate(density * 0.5));
            fogAmount = pow(spanPos, exponent);
            fogAmount = pow(fogAmount, fogCurve);
            // Highlight protection: bright pixels resist fogging via a luminance
            // smoothstep (bright => 0, dark => 1); Edge Protection scales the
            // protection through a quadratic ease-in (the nested lerp produces
            // a protect^2 response, so low values affect the result gently).
            float highlightMask = 1.0 - smoothstep(0.55, 1.0, lumaC);
            float protect = saturate(EFX_Fog_EdgeProtection);
            fogAmount *= lerp(1.0, lerp(1.0, highlightMask, protect), protect);
        }
        else if (EFX_Fog_Implementation == 2)
        {
            // Depth Band Fog: a soft smoothstep slice between Fog Start and
            // Fog End; Edge Protection widens the boundary feather. The shared
            // hoisted normalization above guarantees an ordered span for every
            // implementation.
            // The shared mask skips feathering at near and far depth bounds,
            // clamps the transition to half the band, and returns zero for a
            // zero-width range. This keeps narrow bands well-defined.
            float band = EFX_DepthBandMask(fogDepth, fogStart, fogEnd,
                                           saturate(EFX_Fog_EdgeProtection) * 0.25);
            fogAmount = saturate(band * density);
            fogAmount = pow(fogAmount, fogCurve);
        }
        else if (EFX_Fog_Implementation == 3)
        {
            // Scattered Fog: bounded golden-angle spiral diffusion of bright
            // scene color, depth-gated per tap so silhouettes do not bleed.
            // Pre-span early out: a pixel before Fog Start carries spanPos 0,
            // whose extinction product zeroes every contribution the spiral
            // gathers - the whole gather folds out there (uniform-coherent
            // dynamic branch: flat near-field warps exit together).
            if (fogDepth > fogStart)
            {
            // The spiral gather only feeds the opt-in lighting/color chain.
            // Keep the density/opacity calculation below active when disabled.
            if (fogScatteringActive && fogHeightMask > EFX_EPSILON)
            {
            int requestedCount = (quality == 0) ? 4 : ((quality == 1) ? 8 : ((quality == 2) ? 12 : 16));
            // Adaptive complexity is normalized depth span multiplied by fog
            // density. Thick, deep fog receives more spiral samples; clear or
            // near-field pixels receive fewer. Fixed Quality ignores this value.
            float fogAdaptiveComplexity = 1.0;
            if (samplingPolicyResolved == 1 || samplingPolicyResolved == 3)
                fogAdaptiveComplexity = saturate(pow(saturate((fogDepth - fogStart) / fogSpan), fogCurve) * density * 2.0);
            // The minimum budget halves the requested count via arithmetic
            // (SM3-safe: the bitwise shift requires SM4 integer ALU, which D3D9
            // lacks), floored at 2 so the spiral always keeps a usable cover.
            int sampleCount = EFX_AdaptiveSampleCount(requestedCount, max(2, (int)((float)requestedCount * 0.5)),
                samplingPolicyResolved, fogAdaptiveComplexity, EFX_Fog_FrameTimeMs,
                asTargetMs, asMinRatio);
            float edgeThreshold = lerp(0.25, 0.005, saturate(EFX_Fog_EdgeProtection));
            // Clamp the uniform Fog Radius once before the spiral loop; the
            // resolved radius is reused by every tap.

            const float scatterR = max(EFX_Fog_Radius, 0.0);
            float3 scatterAccum = 0.0.xxx;
            float scatterWeight = 0.0;
            // Dynamic uniform bound (the march-core loop form): the resolved
            // sample count is a per-draw constant (the quality ladder and the
            // frame-time policy are uniform-resolved), so the loop exits at
            // the budget instead of running a fixed 16 iterations with a
            // tail-guard - the dead iterations cost nothing at every tier
            // (Performance resolves 4 of 16). No break/continue in the body
            // (the suite's documented-safe loop form).
            // Use the original frame-stable hash phase for the golden-angle
            // scatter. The optional blue-noise rotation path has been removed.
            const float2 scatterPixel = floor(uv / ReShade::PixelSize);
            const float spiralNoise = EFX_Deband_Hash12(scatterPixel);
            const float spiralPhase = spiralNoise * 6.2831853;
            [loop]
            for (int i = 0; i < sampleCount; ++i)
            {
                float fi = (float)i + 0.5;
                float tapAngle = fi * 2.39996323 + spiralPhase;
                float tapDist = sqrt(fi / (float)sampleCount) * scatterR;
                float2 tapUV = EFX_ClampUV(uv + float2(cos(tapAngle), sin(tapAngle)) * (tapDist * ReShade::PixelSize));
                float tapDepth = EFX_SampleDepth(tapUV);
                // Fetch color only for depth-accepted taps. This avoids up to 16
                // unnecessary color samples per pixel at Ultra quality when
                // strict Edge Protection rejects the tap.
                if (abs(tapDepth - fogDepth) < edgeThreshold)
                {
                    float3 tapColor = EFX_SampleColor(tapUV).rgb;
                    float tapW = saturate(EFX_Luma(tapColor) * 2.0);
                    scatterAccum += tapColor * tapW;
                    scatterWeight += tapW;
                }
            }
            scatteringColor = scatterAccum / max(scatterWeight, EFX_EPSILON);
            // Empty-scatter neutral fallback: when no tap was accepted the
            // diffused field is black, so the Color Scattering tint would darken
            // the fog below its base color. The shared contract says Scattered
            // Fog uses its diffused field as the fog light - the documented
            // neutral fallback when the field is empty is the pixel's own
            // luminance, matching every other implementation.
            fogLight = (scatterWeight > EFX_EPSILON) ? EFX_Luma(scatteringColor) : lumaC;
            }
            // Use the same extinction convention as Distance Fog: the call site passes the
            // plain density*spanPos' product; the shared core extinction term
            // (EFX_VCore_ExtinctionTerm, the canonical exponential-extinction
            // implementation in EchelonFX_VolumetricFogCore.fxh) performs the natural-
            // to-base-2 conversion internally.
            float spanPos = saturate((fogDepth - fogStart) / fogSpan);
            fogAmount = EFX_VCore_ExtinctionTerm(pow(spanPos, fogCurve) * density);
            }
        }
        else
        {
            // Distance Fog (impl 0 and any hand-edited out-of-range value):
            // exponential extinction over linearized depth. The shared core
            // converts the natural-exponential optical depth to base-2 internally.
            // Pass the plain density-times-depth term here; multiplying by
            // log2(e) at the call site would apply the conversion twice and make
            // the fog approximately 1.44 times denser than the documented model.
            float spanPos = saturate((fogDepth - fogStart) / fogSpan);
            fogAmount = EFX_VCore_ExtinctionTerm(pow(spanPos, fogCurve) * density);
        }

        // Scene luminance adaptation (the shared EFX_VCore_SceneLumaAdapt core,
        // the same contract both Volumetric Dust elements consume): dark scenes
        // carry less visible fog, bright scenes more - the fog quiets in the dark
        // instead of glowing artificially. Applied to the resolved fog amount
        // after every density model, before the color post-process and the
        // composite (the Fog Amount diagnostic reads the adapted amount - the
        // truthful value the composite consumes). 0 (the default) resolves the
        // neutral 1.0 factor, bit-identical.
        fogAmount = saturate(fogAmount * EFX_VCore_SceneLumaAdapt(EFX_VCore_ToneMappedLuma(lumaC),
                                                                   EFX_Fog_SceneLuminanceAdaptation));
        // Opt-in multi-scatter energy (the production multi-scatter octave
        // compensation): single-scattering in-scatter falls behind extinction as
        // optical depth grows, so dense fog goes dark and muddy. The tapered
        // aggregate of three higher-order octaves E(tau) = 1 + sum a_n (1 -
        // 2^(-b_n tau)) restores that energy to the fog light (extinction
        // untouched); tau derives from the resolved model extinction (the
        // height mask below is an artistic opacity mask, not physical
        // extinction, so the gain resolves before it). 0 keeps E = 1 exactly.
        float multiScatterGain = 1.0;
        [branch] if (EFX_Fog_MultiScatter > 0.0 && fogAmount > 0.0)
        {
            const float opticalDepth = -log2(max(1.0 - fogAmount, 1.0e-4)) * 0.6931471805599453;
            const float octave1 = 1.0 - exp2(-opticalDepth * 0.5 * 1.4426950408889634);
            const float octave2 = 1.0 - exp2(-opticalDepth * 0.25 * 1.4426950408889634);
            const float octave3 = 1.0 - exp2(-opticalDepth * (1.0 / 6.0) * 1.4426950408889634);
            multiScatterGain = 1.0 + saturate(EFX_Fog_MultiScatter)
                             * (0.30 * octave1 + 0.12 * octave2 + 0.05 * octave3);
        }
        // Apply Fog Height and the optional world-anchored height falloff to the
        // resolved opacity shared by all density models. Later lighting and
        // compositing consume this masked value; density, depth, reconstructed
        // positions and camera projection stay unchanged.
        fogAmount *= fogHeightMask * fogHeightFalloffMask;

        // -------------------------------------------------------------------------
        // Ray Tracing layer the screen-space path-traced fog light.
        // ADDITIVE to every base density model above (the reference PT-fog
        // methodology: jittered screen-space path rays collect the in-scattered
        // scene light and absorb it through the Beer-Lambert body, with the
        // shared depth-shell occlusion handling so light never bleeds through the
        // receiver's own surface). The layer computes the LIGHT while the base
        // model keeps owning the fog body; its ray/step budget scales through the
        // Adaptive Sampling group exactly like the Scattered gather.
        // The march core is the shared reusable component in
        // Core/EchelonFX_RayTracingVolumetric.fxh: one estimator serves the fog
        // and the volumetric dust's path-traced layer, so the methodology can
        // never drift apart between the two consumers).
        // -------------------------------------------------------------------------
        float3 ptLight = 0.0.xxx;
        float ptOcclusion = 0.0;
        // Activity gate: the collected light joins the composite only through
        // saturate(fogAmount * 2.0), so at fogAmount 0 (the near-field band
        // before Fog Start, or a fully-adapted-away scene luminance) the rays
        // were provably discarded work - up to 4 rays x 8 steps x 2 fetches per
        // pixel across the entire near field. The gate folds the whole block out
        // there (the debug view's PT readout renders the same truthful zero the
        // composite would).
        if (rtState.enabled && rtState.rayLength > 0.0 && fogAmount > 0.0)
        {
            // Phase gate for the single-scatter march (implementations 0-2): the
            // shared Anisotropy control reaches the path-traced and hybrid
            // estimators through their own phase parameter, so the same HG
            // response the base fog light receives (screen-luminance phase proxy)
            // gates the single-scatter in-scatter. Isotropic 0 resolves the
            // neutral 1.0 gate (bit-identical).
            const float rtPhaseGate = EFX_VCore_HGLightResponse(lumaC, 1.0, EFX_Fog_Anisotropy);
            // The additive light layer is strictly opt-in. Keep the explicit
            // path-traced diagnostic available when requested, but skip all
            // ray-budget and march work in the normal zero-light configuration.
            if (rtLightingStrength > 0.0 || debugMode == 13)
            {
            // Ray/step budget (the quality ladder, scaled by the resolved adaptive
            // sampling policy): rays 2/2/3/4 and steps 3/4/6/8 from Performance
            // through Ultra - bounded fetch counts comparable to the Scattered
            // gather's spiral.
            const int requestedRays = (quality <= 0) ? 2 : ((quality == 1) ? 2 : ((quality == 2) ? 3 : 4));
            const int requestedSteps = (quality <= 0) ? 3 : ((quality == 1) ? 4 : ((quality == 2) ? 6 : 8));
            // Real per-pixel complexity signal for the Depth/Edge Adaptive and
            // Hybrid Adaptive policies (the Dust RT layer's pattern): the
            // resolved fog opacity - a denser medium interacts with more light,
            // so the path-march budget concentrates where the fog is thick and
            // the budget is concentrated. Dead-policy gating resolves the
            // adaptive policies to bit-identical Fixed Quality (dead selections);
            // resolved-policy gating skips the saturate arithmetic at the fixed
            // policy (the budget call discards the result there anyway).
            float fogAdaptiveComplexity = 1.0;
            if (samplingPolicyResolved == 1 || samplingPolicyResolved == 3)
                fogAdaptiveComplexity = saturate(fogAmount * 2.0);
            const int rayBudget = EFX_AdaptiveSampleCount(requestedRays, 1, samplingPolicyResolved, fogAdaptiveComplexity,
                                                          EFX_Fog_FrameTimeMs, asTargetMs, asMinRatio);
            const int stepBudget = EFX_AdaptiveSampleCount(requestedSteps, 2, samplingPolicyResolved, fogAdaptiveComplexity,
                                                           EFX_Fog_FrameTimeMs, asTargetMs, asMinRatio);
            // The stride schedule per RT implementation (the shared march
            // taxonomy). Long-Range Scatter Rays: 2.5x reach on top of the shared
            // Ray Length, a quadratic (receiver-front-loaded) stride distribution
            // and a reduced ray count. Exponential-Stride Path March: the shared
            // exponential growth. Screen-Space Path March: the linear reference.
            // Volumetric Path Tracing: the linear reference primary march with
            // the bounded multiple-scattering ladder on top. Hybrid Screen-Space
            // + Volumetric: the linear reference primary march merged with the
            // closed-form analytic single-scatter term.
            const int strideMode = (EFX_Fog_RTImplementation == 1) ? 2 : ((EFX_Fog_RTImplementation == 2) ? 1 : 0);
            const float rayReach = rtState.rayLength * ((EFX_Fog_RTImplementation == 2) ? 2.5 : 1.0);
            // Adaptive sampling enforces a positive ray budget. Convert to
            // unsigned before halving so the integer operation stays non-negative.
            const int marchRays = (EFX_Fog_RTImplementation == 2) ? max((int)((uint)rayBudget / 2u), 1) : rayBudget;
            // The optical depth each ray integrates: the fog's own density over
            // the ray's reach, shaped by the advanced March Step Length control
            // (the Beer-Lambert integration granularity).
            const float rayOpticalDepth = density * rayReach * max(EFX_Fog_RTStepLength, 0.05) * 0.5;
            // View-space reconstruction contract: the shared tangent pair hoisted
            // above (the Positioning Space resolution) serves this layer too - the
            // layer's occlusion shell is depth-space, the FOV keeps the RT
            // group's view-space contract for the shared estimator family, and
            // one resolved FOV drives the noise positioning and the rays alike.
            //
            // The per-pixel stochastic phase: the shared IGN / blue-noise source
            // with the Jitter Pattern golden-ratio decorrelation (frame-stable
            // when Jitter Pattern is off).
            const float jitterPhase = EFX_RT_JitterEx(floor(uv / ReShade::PixelSize),
                                                      rtState.temporalJitter, rtState.jitterPattern);
            // The rays' anchors: a stratified uniform distribution over the shared
            // Fog Radius disk (the R2 lattice decorrelates consecutive rays; the
            // square-root radius keeps the distribution uniform over the disk).
            const float fogRadiusPx = max(EFX_Fog_Radius, 0.0);
            const float2 px = ReShade::PixelSize;
            float3 lightSum = 0.0.xxx;
            float occlSum = 0.0;
            [loop]
            // Dynamic uniform bound (marchRays resolves per draw from the quality ladder
            // and the Adaptive Sampling policy): the fixed 4 with an inner guard ran up to
            // two dead iterations at Performance/Balanced.
            for (int r = 0; r < marchRays; ++r)
            {
                float2 anchorUV;
    #if EFX_FAST_SAMPLING_AVAILABLE
                if (EFX_Fog_RTUseFAST)
                {
                    const float2 disk = EFX_FAST_UniformCircleSample(
                        floor(uv / px), EFX_RT_FASTSampleIndex((float)marchRays, (float)r));
                    anchorUV = EFX_ClampUV(uv + disk * px * fogRadiusPx);
                }
                else
    #endif
                {
                    const float2 xi = EFX_RT_SampleXi(jitterPhase * 91.7, r);
                    const float anchorAngle = xi.x * 6.2831853;
                    const float anchorDist = sqrt(xi.y) * fogRadiusPx;
                    anchorUV = EFX_ClampUV(
                        uv + float2(cos(anchorAngle) * px.x, sin(anchorAngle) * px.y) * anchorDist);
                }
                // The estimator dispatch (the shared march family in
                // Core/EchelonFX_RayTracingVolumetric.fxh): implementations 0-2 share the
                // single-scatter march core (they differ only in their stride
                // schedule and reach); implementation 3 runs the volumetric
                // path tracer (the bounded multiple-scattering ladder, its
                // event probability the Scattering Albedo control, its phase
                // the shared Anisotropy); implementation 4 runs the hybrid
                // estimator (the march merged with the closed-form analytic
                // single-scatter integral, weighted by the Hybrid Weight
                // control). All three estimator structs carry the same
                // light/transmittance/occlusion contract, so the downstream
                // plumbing is shared across every implementation.
                if (EFX_Fog_RTImplementation == 3)
                {
                    const EFX_RT_VolumetricPT marchPT = EFX_RT_VolumetricPathTraceRay(uv, fogDepth, anchorUV,
                                                                                      stepBudget, strideMode,
                                                                                      rayOpticalDepth, jitterPhase,
                                                                                      max(EFX_Fog_RTOcclusionBias, 1.0e-4),
                                                                                      1.0.xxx, EFX_Fog_Anisotropy,
                                                                                      saturate(EFX_Fog_RTScatteringAlbedo),
                                                                                      EFX_Fog_RTOccludedStepExtinction);
                    lightSum += marchPT.light;
                    occlSum += marchPT.occlusion;
                }
                else if (EFX_Fog_RTImplementation == 4)
                {
                    const EFX_RT_VolumetricMarch marchHybrid = EFX_RT_HybridVolumetricRay(uv, fogDepth, anchorUV,
                                                                                          stepBudget, strideMode,
                                                                                          rayOpticalDepth, jitterPhase,
                                                                                          max(EFX_Fog_RTOcclusionBias, 1.0e-4),
                                                                                          1.0.xxx, EFX_Fog_Anisotropy,
                                                                                          src.rgb, saturate(EFX_Fog_RTHybridWeight),
                                                                                          tanV, tanH, EFX_Fog_RTOccludedStepExtinction);
                    lightSum += marchHybrid.light;
                    occlSum += marchHybrid.occlusion;
                }
                else
                {
                    const EFX_RT_VolumetricMarch march = EFX_RT_VolumetricMarchRay(uv, fogDepth, anchorUV,
                                                                                   stepBudget, strideMode,
                                                                                   rayOpticalDepth, jitterPhase,
                                                                                   max(EFX_Fog_RTOcclusionBias, 1.0e-4),
                                                                                   rtPhaseGate.xxx, EFX_Fog_RTOccludedStepExtinction);
                    lightSum += march.light;
                    occlSum += march.occlusion;
                }
            }
            const float rayInv = rcp(max((float)marchRays, 1.0));
            ptLight = lightSum * rayInv;
            ptOcclusion = occlSum * rayInv;
            // The blocked evidence softly dims the collected radiance (rays whose
            // shell evidence is heavy carry less trustworthy light) - bounded so
            // the per-step suppression stays the primary occlusion response.
            ptLight *= 1.0 - ptOcclusion * 0.35;
            }
        }

        // -------------------------------------------------------------------------
        // Fog color: base color, ambient environmental coloration, scene-light
        // scattering tint, animation light.
        // -------------------------------------------------------------------------
        // Path-traced radiance remains an independent additive layer (matching
        // Volumetric Dust); it is not folded into the base fog-scattering
        // response, which would make it depend on two unrelated sets of controls.
        // The shaped fog light feeds only the scattering tint below, which is a
        // no-op at Color Scattering 0 (the shipped default); the whole chain is
        // skipped there (bit-identical: the tint returns the color unchanged).
        if (EFX_Fog_ColorScattering > 0.0)
        {
        // Scene-brightness gate: pixels brighter than the threshold illuminate
        // the fog; the response controls how strongly the fog glows near them.
        // Routed through the shared VCore lighting subsystem (the same
        // ToneMappedLuma / BrightnessGate / LightResponse cores the Volumetric
        // Dust effect consumes - one shared implementation instead of a
        // per-effect copy; the core returns the neutral 1.0 when threshold or
        // response is 0). Evaluated here, inside the only consumer, so the
        // default Color Scattering 0 configuration skips it entirely.
        fogLightResponse = EFX_VCore_LightResponseAdvanced(
            EFX_VCore_ToneMappedLuma(lumaC), EFX_Fog_BrightnessThreshold,
            EFX_Fog_LightResponse, EFX_Fog_LightingContrast,
            EFX_Fog_LightingCurve, EFX_Fog_ContrastPivotOffset,
            0.0, 0.0);
        fogLight *= fogLightResponse;
        fogLight *= max(EFX_Fog_Scattering, 0.0);
        // Atmospheric Perspective (the Volumetric Dust principles): the fog's
        // luminous scattering response builds toward the far end of the fog span
        // - the aerial-perspective law, atmosphere accumulates with distance -
        // while the fog body keeps its extinction shape (the same span-normalized
        // fade the dust elements apply to their per-step responses). 0 (the
        // default) is the neutral 1.0 factor, bit-identical.
        fogLight *= lerp(1.0, saturate((fogDepth - fogStart) / fogSpan), saturate(EFX_Fog_AtmosphericPerspective));

        // Henyey-Greenstein phase shaping for the fog light (routed through the
        // shared EFX_VCore_HGLightResponse core, the Volumetric Dust effect's
        // phase response - one shared implementation instead of a per-effect
        // copy). The phase angle resolves from the screen-space luminance proxy
        // (luma-mapped to [-1,1]), the same convention the shared core uses; a
        // 2D post pass carries no true view/light angle. Neutral at the
        // isotropic default (the core returns the response unchanged there).
        fogLight = EFX_VCore_HGLightResponse(lumaC, fogLight, EFX_Fog_Anisotropy);
        }

        float3 fogColor = EFX_Fog_ResolveColor(uv, src.rgb);
        fogColor *= multiScatterGain;
        // Ambient environmental coloration (the centralized shared source): a
        // bounded wide-radius ambient estimate — the shared
        // EFX_VCore_AmbientColorLayered core (an 8-tap coarse ring at 0.3 x
        // frame height blended with a fine 4-tap cross at 0.1, both isotropic
        // in pixels and scaled by the shared Fog Radius over its shipped 24.0
        // default — the ring is bit-identical at the default configuration)
        // supplies the environment's chroma and illumination; the fog color
        // keeps its base character but is re-weighted by that estimate (fog
        // chroma x environment chroma, brightness coupled to the ambient light
        // level). Bounded: the environment chroma is per-unit-luma normalized
        // and the brightness coupling saturates. Skipped entirely at response 0
        // (12 marginal fetches; the pixel itself anchors both rings).
        if (EFX_Fog_AmbientColorResponse > 0.0)
        {
            // Radius: scaled proportionally by the shared Fog Radius (the fog's
            // cross-pixel neighborhood scale - every implementation utilizes Fog
            // Radius through this ambient estimate, the Scattered spiral through
            // its own disk, the path-traced layer through its anchor disk; the
            // 24.0 normalizer is the shipped Fog Radius default).
            const float ambScale = max(EFX_Fog_Radius, 0.0) / 24.0;
            const float3 combinedEnv = EFX_VCore_AmbientColorLayered(uv, src.rgb, ambScale);
            const float envLuma = EFX_Luma(combinedEnv);
            const float3 envChroma = combinedEnv * rcp(max(envLuma, EFX_EPSILON));
            const float3 ambientFog = saturate(fogColor * envChroma * saturate(0.5 + envLuma));
            fogColor = lerp(fogColor, ambientFog, saturate(EFX_Fog_AmbientColorResponse));
        }
        // Luminance-preserving scattering tint (the shared EFX_VCore_
        // ScatteringTint core: chroma offsets kept, brightness driven by the
        // implementation's fog light - the pixel's own luminance, or the
        // diffused scattered field on the Scattered model; the same component
        // the Volumetric Dust color post-process chain consumes). The aerial
        // atmospheric tint (the shared EFX_VCore_AtmosphericTint law) drifts the
        // fog color toward the cool aerial palette with depth BEFORE the
        // light-driven tint and the chroma shaping - the color response of
        // aerial perspective, independent of the Atmospheric Perspective
        // intensity shaping above. Skipped entirely at 0 (the default,
        // bit-identical).
        fogColor = EFX_VCore_AtmosphericTint(fogColor, fogDepth, EFX_Fog_AtmosphericTint);
        // The tint core replaces the fog's luminance with the light scalar, so the
        // scalar is the fog's own luminance plus the in-scattered scene light:
        // neutral (bit-identical) at Scattering Intensity 0 instead of collapsing
        // the fog toward black, and the scene-luminance adaptation above it.
        [flatten]
        if (EFX_Fog_ColorScattering > 0.0)
            fogColor = EFX_VCore_ScatteringTint(fogColor, EFX_Luma(fogColor) + fogLight, EFX_Fog_ColorScattering);
        // Scattered model adds its diffused scene light on top, so bright sources
        // genuinely glow through the haze.
        if (EFX_Fog_Implementation == 3)
        {
            const float3 glow = scatteringColor * saturate(EFX_Fog_ColorScattering)
                * max(EFX_Fog_GlowGain, 0.0) * max(EFX_Fog_Visibility, 0.0) * fogLightResponse;
            // Only a nonzero glow is clamped into range: with the glow off the fog
            // color is left unclamped exactly like the other density models.
            if (any(glow != 0.0))
                fogColor = saturate(fogColor + glow);
        }
        // The path-traced layer's collected radiance is independent of the
        // base scene-light tint chain and adds to every density model, including
        // Scattered. Its own strength and the resolved fog opacity are the only
        // output gates; the shared path estimator handles depth-shell occlusion.
        if (rtState.enabled && rtLightingStrength > 0.0)
            fogColor = saturate(fogColor + ptLight * rtLightingStrength * saturate(fogAmount * 2.0));

        // Fog Saturation shapes chroma around the shared Rec.709 luminance.
        // Values below 1 desaturate toward gray; values above 1 exaggerate
        // chroma. Apply it before the animation light so the pulse retains its
        // own color. A value of 1 is an exact no-op.
        // Keep the documented [0,2] control range; saturate would clamp values
        // above 1 and disable the stylized oversaturation range. The Rec.709
        // pivot preserves perceived luminance before channel clamping.
        [flatten]
        if (EFX_Fog_Saturation != 1.0)
            fogColor = lerp(EFX_Luma(fogColor).xxx, fogColor, max(EFX_Fog_Saturation, 0.0));

        // Animation: the light pulse, weighted by the local fog amount so the
        // animated light glows only where fog exists. Bounded: the sin term
        // lives in [0,1] and the depth slider in [0,1].
        float pulseBright = 0.0;
        if (EFX_Fog_PulseEnable && EFX_Fog_PulseDepth > 0.0)
        {
            float pulsePhase = 0.5 + 0.5 * sin(6.2831853 * EFX_Fog_Timer * 0.001 / max(EFX_Fog_PulseInterval, 0.1));
            pulseBright = saturate(EFX_Fog_PulseDepth) * pulsePhase;
        }
        animDebug = saturate(pulseBright);
        // Add the pulse before compositing; the resolved fog opacity gates it
        // once alongside the rest of the fog color.
        fogColor = saturate(fogColor + EFX_Fog_PulseColor * pulseBright);

        // RGB is physical scattering; A is opacity (one minus transmittance).
        // Publish before regional blending and post-processing.
        physicalLayerOut = float4(max(fogColor, 0.0.xxx), saturate(fogAmount));
        [branch] if (physicalOnly)
            return physicalLayerOut;

        // -------------------------------------------------------------------------
        // Composite through the shared systems (identical contract for every
        // implementation): region gate, artistic blending, DD stage, debug routing.
        // -------------------------------------------------------------------------
        // Effect-specific diagnostics return their signal directly before the
        // final blend and local Debanding/Dithering stages.
        [branch] if (debugMode >= 6 && debugMode <= 9)
        {
            float3 diagnostic = (debugMode == 6) ? fogAmount.xxx
                              : (debugMode == 7) ? fogColor
                              : (debugMode == 8) ? animDebug.xxx
                              : noiseDebug.xxx;
            return float4(diagnostic, 1.0);
        }
        // The path-traced light diagnostic (view 13): the RT layer's
        // collected radiance with its occlusion dimming; black while the layer is
        // disabled (the truthful zero readout). Lives outside the 6-9 window so
        // the shared DD diagnostic window (10-12) stays contiguous.
        if (debugMode == 13)
            return float4(ptLight, 1.0);
        rawFog = float4(lerp(src.rgb, fogColor, saturate(fogAmount * strength)), src.a);
        // Reuse the pixel's resolved linearized depth so the gate does not fetch
        // the same texel again. Pass neutral presence: rawFog already carries fog
        // opacity, and the gate must not apply that fade a second time.
        region = EFX_Kernel_DepthGateD(fogDepth, depthState, 1.0);
        fogPresence = saturate(fogAmount * 4.0);
        // Keep opacity independent of presence. Artistic blend modes scope the
        // composite region so untouched source pixels are not blended with
        // themselves; Normal mode already returns the source where fog is absent.
        float effectiveOpacity = opacity;
        float effectiveRegion = (blendMode != 0) ? region * fogPresence : region;
        // Artistic blend modes already carry fog presence in the region;
        // Normal mode uses a depth-only region, so its grain delta is scaled here.
        const float grainPresence = (blendMode != 0) ? 1.0 : fogPresence;
        float3 grainDelta = EFX_Kernel_FilmGrainDelta(EFX_Fog_OverrideGrain, grainState, pos.xy, rawFog.rgb, grainPresence, EFX_Fog_Timer * 0.001, debugMode);
        finalColor = EFX_CompositeMasked(src, rawFog, blendMode, effectiveOpacity, effectiveRegion, grainDelta);
    }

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
        // Explicit shared DD diagnostics are full-frame previews under both
        // override states (ddPreview pins the scope at 1.0).
    const bool ddPreview = (debugMode >= 10 && debugMode <= 12);
    const float ddScope = ddPreview ? 1.0 : (EFX_Fog_OverrideDD ? saturate(region * fogPresence) : 0.0);
    finalColor = EFX_Kernel_DebandDitherScoped(finalColor, uv, pos.xy, ddState, debugMode, 10, ddScope);
    return EFX_DebugOutput(src, rawFog, finalColor, debugMode,
                           (bypass && !depthState.usable) ? float3(1.0, 0.0, 1.0) : 0.0.xxx, uv, EFX_FWActive,
                           depthState.layer, depthState.nearBound, depthState.farBound,
                           depthState.cull, depthState.usable);
}


// ---------------------------------------------------------------------------
// Resolution selection and representative-depth guides.
// ---------------------------------------------------------------------------
int EFX_Fog_ResolvedResolution()
{
    int result = EFX_Kernel_Resolution(EFX_Fog_Resolution, false, 0);
    if (EFX_Fog_Resolution == EFX_KERNEL_RESOLUTION_GLOBAL)
    {
        const float4 fw0 = EFX_Kernel_Texel(0);
        const bool frameworkActive = EFX_Kernel_FrameworkActive(fw0, EFX_Fog_FrameCount);
        const int frameworkResolution = frameworkActive
            ? (int)EFX_Kernel_Texel(8).y : EFX_KERNEL_RESOLUTION_FULL;
        result = EFX_Kernel_Resolution(EFX_Fog_Resolution, frameworkActive, frameworkResolution);
    }
    return result;
}
bool EFX_Fog_CoarsePathAllowed()
{
    const float4 fw0 = EFX_Kernel_Texel(0);
    const bool frameworkActive = EFX_Kernel_FrameworkActive(fw0, EFX_Fog_FrameCount);
    const float4 fw1 = EFX_Kernel_Texel(1);
    const float4 fw2 = EFX_Kernel_Texel(2);
    // Without usable depth the coarse estimator would build depth guides and
    // enter the composite only to return at the depth gate.
    const bool depthUsable = (frameworkActive || EFX_Fog_DepthAvailable)
        && EFX_Kernel_DepthValid(fw1, frameworkActive);
    const int debugMode = EFX_Kernel_Debug(EFX_Fog_Debug, frameworkActive, (int)fw2.a);
    const int blendMode = EFX_Kernel_PickI(EFX_Fog_OverrideBlend, EFX_Fog_Blend,
                                            frameworkActive, (int)fw2.x, EFX_KERNEL_BLEND_MODE);
    // A selected override should block coarse estimation only when its
    // local stage would actually add work and change the final pixels.
    // Neutral override configurations remain eligible for the bit-identical
    // reduced-resolution fog path.
    const bool localGrainActive = EFX_Fog_OverrideGrain
        && EFX_Fog_Grain > 0 && EFX_Fog_GrainAmount > 0.0;
    const bool localDDActive = EFX_Fog_OverrideDD
        && ((EFX_Fog_DebandMode > 0 && EFX_Fog_DebandStrength > 0.0)
            || (EFX_Fog_DitherMode > 0 && EFX_Fog_DitherStrength > 0.0));
    return debugMode == 0 && blendMode == 0
        && !localGrainActive && !localDDActive && depthUsable
        && EFX_Fog_Strength > 0.0
        && (EFX_Fog_Density > 0.0 || EFX_Fog_Humidity > 0.0);
}
float4 EFX_Fog_BuildDepthGuideHalf(float4 pos, float2 uv)
{
    const float2 px = ReShade::PixelSize;
    const int2 sourceBase = (int2)pos.xy * 2;
    float minimumDepth = 1.0, maximumDepth = 0.0;
    float2 representativeOffset = 0.0.xx;
    [unroll] for (int y = 0; y < 2; ++y)
    {
        [unroll] for (int x = 0; x < 2; ++x)
        {
            const int2 sourcePixel = min(sourceBase + int2(x, y), int2(BUFFER_WIDTH - 1, BUFFER_HEIGHT - 1));
            const float2 sampleUV = (float2(sourcePixel) + 0.5) * px;
            const float depth = EFX_SampleDepth(sampleUV);
            maximumDepth = max(maximumDepth, depth);
            if (depth < minimumDepth)
            {
                minimumDepth = depth;
                representativeOffset = (sampleUV - uv) / px;
            }
        }
    }
    return float4(minimumDepth, representativeOffset, max(maximumDepth - minimumDepth, 0.0));
}
float4 EFX_Fog_BuildDepthGuideQuarter(float4 pos, float2 uv)
{
    const float2 px = ReShade::PixelSize;
    const int2 sourceBase = (int2)pos.xy * 4;
    float minimumDepth = 1.0, maximumDepth = 0.0;
    float2 representativeOffset = 0.0.xx;
    // Keep the 16-tap quarter-resolution depth reduction as a rolled loop
    // to reduce generated shader size across Fog permutations.
    [loop] for (int y = 0; y < 4; ++y)
    {
        [loop] for (int x = 0; x < 4; ++x)
        {
            const int2 sourcePixel = min(sourceBase + int2(x, y), int2(BUFFER_WIDTH - 1, BUFFER_HEIGHT - 1));
            const float2 sampleUV = (float2(sourcePixel) + 0.5) * px;
            const float depth = EFX_SampleDepth(sampleUV);
            maximumDepth = max(maximumDepth, depth);
            if (depth < minimumDepth)
            {
                minimumDepth = depth;
                representativeOffset = (sampleUV - uv) / px;
            }
        }
    }
    return float4(minimumDepth, representativeOffset, max(maximumDepth - minimumDepth, 0.0));
}
void EFX_Fog_EstimateHalfPS(float4 pos : SV_Position, float2 uv : TEXCOORD,
                            out float4 guideOut : SV_Target0, out float4 layerOut : SV_Target1)
{
    if (EFX_Fog_ResolvedResolution() != EFX_KERNEL_RESOLUTION_HALF)
    {
        guideOut = float4(1.0, 0.0, 0.0, 1.0); layerOut = 0.0.xxxx; return;
    }
    if (!EFX_Fog_CoarsePathAllowed())
    {
        guideOut = float4(1.0, 0.0, 0.0, 1.0); layerOut = 0.0.xxxx; return;
    }
    guideOut = EFX_Fog_BuildDepthGuideHalf(pos, uv);
    const float2 sampleUV = EFX_ClampUV(uv + guideOut.gb * ReShade::PixelSize);
    const float4 samplePos = float4(sampleUV / ReShade::PixelSize, pos.zw);
    const float4 source = EFX_SampleColor(sampleUV);
    float4 physicalLayer;
    float ignoredFogDepth;
    float4 ignoredMotion;
    EFX_Fog_CompositeCore(samplePos, sampleUV, source, true, guideOut.r, physicalLayer, ignoredFogDepth, ignoredMotion);
    layerOut = physicalLayer;
}
void EFX_Fog_EstimateQuarterPS(float4 pos : SV_Position, float2 uv : TEXCOORD,
                              out float4 guideOut : SV_Target0, out float4 layerOut : SV_Target1)
{
    if (EFX_Fog_ResolvedResolution() != EFX_KERNEL_RESOLUTION_QUARTER)
    {
        guideOut = float4(1.0, 0.0, 0.0, 1.0); layerOut = 0.0.xxxx; return;
    }
    if (!EFX_Fog_CoarsePathAllowed())
    {
        guideOut = float4(1.0, 0.0, 0.0, 1.0); layerOut = 0.0.xxxx; return;
    }
    guideOut = EFX_Fog_BuildDepthGuideQuarter(pos, uv);
    const float2 sampleUV = EFX_ClampUV(uv + guideOut.gb * ReShade::PixelSize);
    const float4 samplePos = float4(sampleUV / ReShade::PixelSize, pos.zw);
    const float4 source = EFX_SampleColor(sampleUV);
    float4 physicalLayer;
    float ignoredFogDepth;
    float4 ignoredMotion;
    EFX_Fog_CompositeCore(samplePos, sampleUV, source, true, guideOut.r, physicalLayer, ignoredFogDepth, ignoredMotion);
    layerOut = physicalLayer;
}

// Full-resolution receiver wrapper. Estimator cores must never sample their own MRTs.
float4 EFX_Fog_CompositeBody(float4 pos, float2 uv, float4 src,
                            bool allowCoarse, bool physicalOnly,
                            out float4 physicalLayerOut,
                            out float fogDepthOut, out float4 motionOut)
{
    float receiverDepth = -1.0;
    float4 result = 0.0.xxxx;
    physicalLayerOut = 0.0.xxxx;
    fogDepthOut = -1.0;
    motionOut = float4(0.0, 0.0, 0.0, -1.0);
    bool coarseResultReady = false;
    if (allowCoarse)
    {
        const int resolvedResolution = EFX_Fog_ResolvedResolution();
        if (resolvedResolution == EFX_KERNEL_RESOLUTION_HALF
            || resolvedResolution == EFX_KERNEL_RESOLUTION_QUARTER)
        {
            if (EFX_Fog_CoarsePathAllowed())
            {
                const float4 fw0 = EFX_Kernel_Texel(0);
                const float4 fw1 = EFX_Kernel_Texel(1);
                const float4 fw2 = EFX_Kernel_Texel(2);
                const bool frameworkActive = EFX_Kernel_FrameworkActive(fw0, EFX_Fog_FrameCount);
                const EFX_DepthState depthState = EFX_Kernel_DepthState(
                    EFX_Fog_OverrideDepth, EFX_Fog_DepthLayer, EFX_Fog_DepthNear,
                    EFX_Fog_DepthFar, EFX_Fog_DepthCull, EFX_Fog_DepthAvailable,
                    frameworkActive, fw0, fw1);
                if (depthState.usable)
                {
                    receiverDepth = EFX_SampleDepth(uv);
                    float4 coarseLayer = 0.0.xxxx;
                    if (resolvedResolution == EFX_KERNEL_RESOLUTION_HALF)
                    {
                        const float2 coarseTexel = rcp(float2(
                            (BUFFER_WIDTH + 1) / 2, (BUFFER_HEIGHT + 1) / 2));
                        coarseLayer = EFX_BilateralUpsampleRGBA(
                            uv, receiverDepth, EFX_Fog_HalfLayerPoint,
                            EFX_Fog_HalfDepthGuidePoint, coarseTexel, 0.02);
                    }
                    else
                    {
                        const float2 coarseTexel = rcp(float2(
                            (BUFFER_WIDTH + 3) / 4, (BUFFER_HEIGHT + 3) / 4));
                        coarseLayer = EFX_BilateralUpsampleRGBA(
                            uv, receiverDepth, EFX_Fog_QuarterLayerPoint,
                            EFX_Fog_QuarterDepthGuidePoint, coarseTexel, 0.02);
                    }
                    if (coarseLayer.a >= 0.0)
                    {
                        const int blendMode = EFX_Kernel_PickI(
                            EFX_Fog_OverrideBlend, EFX_Fog_Blend,
                            frameworkActive, (int)fw2.x, EFX_KERNEL_BLEND_MODE);
                        const float opacity = EFX_Kernel_PickF(
                            EFX_Fog_OverrideBlend, EFX_Fog_Opacity,
                            frameworkActive, fw2.y, EFX_KERNEL_OPACITY);
                        const int debugMode = EFX_Kernel_Debug(
                            EFX_Fog_Debug, frameworkActive, (int)fw2.a);
                        physicalLayerOut = coarseLayer;
                        const float3 fogColor = max(coarseLayer.rgb, 0.0.xxx);
                        const float fogOpacity = saturate(coarseLayer.a * saturate(EFX_Fog_Strength));
                        const float4 rawFog = float4(lerp(src.rgb, fogColor, fogOpacity), src.a);
                        const float region = EFX_Kernel_DepthGateD(receiverDepth, depthState, 1.0);
                        const float4 finalColor = EFX_CompositeMasked(
                            src, rawFog, blendMode, opacity, region, 0.0.xxx);
                        result = EFX_DebugOutput(
                            src, rawFog, finalColor, debugMode, 0.0.xxx, uv,
                            frameworkActive, depthState.layer, depthState.nearBound,
                            depthState.farBound, depthState.cull, depthState.usable);
                        // The coarse path resolved its own receiver depth and
                        // never fetched the flow (motionOut stays negative).
                        fogDepthOut = receiverDepth;
                        coarseResultReady = true;
                    }
                }
            }
        }
    }
    if (!coarseResultReady)
        result = EFX_Fog_CompositeCore(
            pos, uv, src, physicalOnly, receiverDepth, physicalLayerOut, fogDepthOut, motionOut);
    return result;
}

float4 EFX_Fog_USRRLayerPS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    // The final composite always consumes Current.rgb, even when the
    // Framework control block is absent. Keep building the current-frame
    // contribution from the Kernel's local fallback settings; the alpha
    // channel below only marks it eligible for Framework reservoir reuse.
    const float4 fw0 = EFX_Kernel_Texel(0);
    const bool frameworkActive = EFX_Kernel_FrameworkActive(fw0, EFX_Fog_FrameCount);
    const float4 source = EFX_SampleColor(uv);
    float4 physicalLayer;
    float fogDepth = -1.0;
    float4 motionSample = 0.0.xxxx;
    const float4 finalEffect = EFX_Fog_CompositeBody(pos, uv, source, true, false, physicalLayer, fogDepth, motionSample);
    float3 contribution = finalEffect.rgb - source.rgb;
    const float4 fw2 = EFX_Kernel_Texel(2);
    const int debugMode = EFX_Kernel_Debug(EFX_Fog_Debug, frameworkActive, (int)fw2.a);
    const int blendMode = EFX_Kernel_PickI(
        EFX_Fog_OverrideBlend, EFX_Fog_Blend, frameworkActive,
        (int)fw2.x, EFX_KERNEL_BLEND_MODE);
    const bool localGrainActive = EFX_Fog_OverrideGrain && EFX_Fog_Grain > 0 && EFX_Fog_GrainAmount > 0.0;
    const bool localDDActive = EFX_Fog_OverrideDD && ((EFX_Fog_DebandMode > 0 && EFX_Fog_DebandStrength > 0.0) || (EFX_Fog_DitherMode > 0 && EFX_Fog_DitherStrength > 0.0));
    const bool localPostProcess = localGrainActive || localDDActive;
    // Motion-compensated temporal history (the shared Motion Vectors consumer
    // contract, the Ambient Occlusion temporal chain): the source-relative
    // contribution is reprojected through the published motion vector,
    // validated against the receiver depth and the previous frame tag, and
    // blended with the frame-time-normalized History Weight scaled by the
    // shared Camera Movement Response. The chain runs only for a resolved
    // Normal composite that actually resolved a receiver (the body publishes
    // -1 when it bypassed), never for diagnostic views or source-dependent
    // local post-processing. The coarse reconstruction path never fetched the
    // flow, so the fetch happens here, once, only when the chain can consume
    // it. Without published motion the shared helper rejects the history and
    // the contribution stays bit-identical to the current frame.
    [branch]
    if (EFX_Fog_HistoryWeight > 0.0 && EFX_Fog_CameraResponse > 0.0
        && fogDepth >= 0.0 && debugMode == 0 && blendMode == 0 && !localPostProcess)
    {
        if (motionSample.a < 0.0)
            motionSample = EFX_Motion_Published(EFX_Fog_FrameCount) ? EFX_Motion_Sample(uv) : 0.0.xxxx;
        const float cameraHistoryWeight = EFX_TimeNormalizedHistoryWeight(
            EFX_Fog_HistoryWeight, EFX_Fog_FrameTimeMs) * saturate(EFX_Fog_CameraResponse);
        const float confidenceThreshold = EFX_Fog_OverrideMotion ? EFX_Fog_MotionConfidence : -1.0;
        const float4 history = EFX_RT_TemporalHistory(
            uv, fogDepth, EFX_Fog_HistoryPoint, motionSample, (float)EFX_Fog_FrameCount,
            confidenceThreshold, false, false, contribution, cameraHistoryWeight,
            EFX_Fog_AdaptiveFeedback, EFX_Fog_MotionDecay, EFX_Fog_HistorySharpening);
        contribution = lerp(contribution, history.rgb, history.a);
    }
    // The stored value is a source-relative contribution. Reusing it after
    // an artistic blend would transplant a delta that depends on a different
    // source pixel. Keep the current composite, but make it ineligible for
    // temporal/spatial reservoir reuse unless the resolved blend is Normal.
    const float valid = (frameworkActive && debugMode == 0 && !localPostProcess && blendMode == 0
                         && dot(contribution, contribution) > 1.0e-10) ? 1.0 : 0.0;
    return float4(contribution, valid);
}

void EFX_Fog_USRRResolvePS(float4 pos : SV_Position, float2 uv : TEXCOORD,
                           out float4 reservoirState : SV_Target0,
                           out float weightSum : SV_Target1)
{
    const float4 fw0 = EFX_Kernel_Texel(0);
    const bool frameworkActive = EFX_Kernel_FrameworkActive(fw0, EFX_Fog_FrameCount);
    if (!frameworkActive)
    {
        reservoirState = 0.0.xxxx;
        weightSum = 0.0;
        return;
    }

    // Resolve the framework switch before touching the full-resolution
    // contribution surface. USRR is disabled by default, so this avoids one
    // point sample per pixel in the common bypass configuration.
    const float4 settings0 = EFX_Kernel_Texel(13);
    if (settings0.x <= 0.5)
    {
        reservoirState = 0.0.xxxx;
        weightSum = 0.0;
        return;
    }

    // The composite consumes the current contribution directly when both
    // reuse weights are zero; no resolve scratch or contribution fetch is
    // needed in this configuration.
    if (settings0.y <= 0.0 && settings0.z <= 0.0)
    {
        reservoirState = 0.0.xxxx;
        weightSum = 0.0;
        return;
    }

    const float4 current = tex2Dlod(EFX_USRR_CurrentPoint, float4(EFX_ClampUV(uv), 0.0, 0.0));
    if (current.a <= 0.0)
    {
        reservoirState = float4(current.rgb, 0.0);
        weightSum = 0.0;
        return;
    }

    const float4 settings1 = EFX_Kernel_Texel(14);
    const float centerDepth = EFX_SampleDepth(uv);
    if (centerDepth >= 0.99999)
    {
        reservoirState = float4(current.rgb, 1.0);
        weightSum = 1.0;
        return;
    }

    // Motion is needed only by temporal reuse. Spatial-only mode never
    // samples the Framework motion field or its publication metadata.
    float4 motion = 0.0.xxxx;
    bool motionPublished = false;
    if (settings0.y > 0.0 && EFX_Fog_CameraResponse > 0.0)
    {
        motionPublished = EFX_Motion_Published(EFX_Fog_FrameCount);
        [branch] if (motionPublished)
            motion = EFX_Motion_Sample(uv);
    }

    float4 previousReservoir = 0.0.xxxx;
    float4 previousMeta = 0.0.xxxx;
    float2 previousUV;
    if (settings0.y > 0.0 && motionPublished && EFX_Motion_IsValid(motion)
        && EFX_Motion_Confidence(motion) >= settings1.y
        && EFX_Motion_ReprojectionInFrame(uv, motion, previousUV))
    {
        previousReservoir = tex2Dlod(EFX_Fog_USRR_HistoryPoint, float4(previousUV, 0.0, 0.0));
        previousMeta = tex2Dlod(EFX_Fog_USRR_HistoryMetaPoint, float4(previousUV, 0.0, 0.0));
    }

    float4 leftSample = 0.0.xxxx, rightSample = 0.0.xxxx;
    float4 upSample = 0.0.xxxx, downSample = 0.0.xxxx;
    float leftDepth = 1.0, rightDepth = 1.0, upDepth = 1.0, downDepth = 1.0;
    if (settings0.z > 0.0)
    {
        const float2 radiusUV = ReShade::PixelSize * max(settings0.w, 1.0);
        const float2 halfTexel = ReShade::PixelSize * 0.5;
        const float2 leftUV = uv - float2(radiusUV.x, 0.0);
        if (leftUV.x >= halfTexel.x && leftUV.y >= halfTexel.y
            && leftUV.x <= 1.0 - halfTexel.x && leftUV.y <= 1.0 - halfTexel.y)
        {
            leftSample = tex2Dlod(EFX_USRR_CurrentPoint, float4(leftUV, 0.0, 0.0));
            if (leftSample.a > 0.0) leftDepth = EFX_SampleDepth(leftUV);
        }
        const float2 rightUV = uv + float2(radiusUV.x, 0.0);
        if (rightUV.x >= halfTexel.x && rightUV.y >= halfTexel.y
            && rightUV.x <= 1.0 - halfTexel.x && rightUV.y <= 1.0 - halfTexel.y)
        {
            rightSample = tex2Dlod(EFX_USRR_CurrentPoint, float4(rightUV, 0.0, 0.0));
            if (rightSample.a > 0.0) rightDepth = EFX_SampleDepth(rightUV);
        }
        const float2 upUV = uv - float2(0.0, radiusUV.y);
        if (upUV.x >= halfTexel.x && upUV.y >= halfTexel.y
            && upUV.x <= 1.0 - halfTexel.x && upUV.y <= 1.0 - halfTexel.y)
        {
            upSample = tex2Dlod(EFX_USRR_CurrentPoint, float4(upUV, 0.0, 0.0));
            if (upSample.a > 0.0) upDepth = EFX_SampleDepth(upUV);
        }
        const float2 downUV = uv + float2(0.0, radiusUV.y);
        if (downUV.x >= halfTexel.x && downUV.y >= halfTexel.y
            && downUV.x <= 1.0 - halfTexel.x && downUV.y <= 1.0 - halfTexel.y)
        {
            downSample = tex2Dlod(EFX_USRR_CurrentPoint, float4(downUV, 0.0, 0.0));
            if (downSample.a > 0.0) downDepth = EFX_SampleDepth(downUV);
        }
    }

    reservoirState = EFX_USRR_ResolveCandidates(
        current, uv, EFX_Fog_FrameCount, centerDepth, 0.0.xxx,
        previousReservoir, previousMeta, 0.0.xxx, motion, motionPublished,
        leftSample, leftDepth, 0.0.xxx, rightSample, rightDepth, 0.0.xxx,
        upSample, upDepth, 0.0.xxx, downSample, downDepth, 0.0.xxx,
        settings0, settings1, false, true, weightSum);
}

float4 EFX_Fog_USRRCompositePS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    const float4 source = EFX_SampleColor(uv);
    const float4 current = tex2Dlod(EFX_USRR_CurrentPoint, float4(EFX_ClampUV(uv), 0.0, 0.0));
    float3 contribution = current.rgb;
    const float4 fw0 = EFX_Kernel_Texel(0);
    const bool frameworkActive = EFX_Kernel_FrameworkActive(fw0, EFX_Fog_FrameCount);
    if (frameworkActive && current.a > 0.0)
    {
        const float4 settings0 = EFX_Kernel_Texel(13);
        // Current is already the complete result when both reuse controls
        // are zero; do not read the unused resolve and weight scratch.
        if (settings0.x > 0.5
            && (settings0.y > 0.0 || settings0.z > 0.0))
        {
            const float4 state = tex2Dlod(EFX_USRR_ResolvedPoint, float4(EFX_ClampUV(uv), 0.0, 0.0));
            const float weight = tex2Dlod(EFX_USRR_WeightsPoint, float4(EFX_ClampUV(uv), 0.0, 0.0)).r;
            if (state.a > 0.0 && weight > 0.0)
                contribution = EFX_USRR_EstimateMode(state, weight, true);
        }
    }
    return float4(source.rgb + contribution, source.a);
}

void EFX_Fog_USRRStorePS(float4 pos : SV_Position, float2 uv : TEXCOORD,
                         out float4 historyOut : SV_Target0,
                         out float4 metaOut : SV_Target1)
{
    const float tag = EFX_FrameTag(EFX_Fog_FrameCount);
    const float epoch = EFX_FrameEpoch(EFX_Fog_FrameCount);
    const float invalidTag = -(tag + 1.0);
    const float4 fw0 = EFX_Kernel_Texel(0);
    const bool frameworkActive = EFX_Kernel_FrameworkActive(fw0, EFX_Fog_FrameCount);
    const float4 settings0 = frameworkActive ? EFX_Kernel_Texel(13) : 0.0.xxxx;

    // Every frame must overwrite persistent history, including bypass frames,
    // so stale reservoirs cannot become valid after the Framework is re-enabled.
    // No temporal consumer exists while temporal reuse is disabled. Clear
    // history before dependent texture reads so re-enabling cannot revive it.
    if (EFX_Fog_FrameCount <= 0 || !frameworkActive
        || settings0.x <= 0.5 || settings0.y <= 0.0)
    {
        historyOut = 0.0.xxxx;
        metaOut = float4(0.0, invalidTag, epoch, 0.0);
        return;
    }

    const float4 current = tex2Dlod(EFX_USRR_CurrentPoint, float4(EFX_ClampUV(uv), 0.0, 0.0));
    if (current.a <= 0.0)
    {
        historyOut = 0.0.xxxx;
        metaOut = float4(0.0, invalidTag, epoch, 0.0);
        return;
    }

    const float4 state = tex2Dlod(EFX_USRR_ResolvedPoint, float4(EFX_ClampUV(uv), 0.0, 0.0));
    const float weight = tex2Dlod(EFX_USRR_WeightsPoint, float4(EFX_ClampUV(uv), 0.0, 0.0)).r;
    if (state.a <= 0.0 || weight <= 0.0)
    {
        historyOut = 0.0.xxxx;
        metaOut = float4(0.0, invalidTag, epoch, 0.0);
        return;
    }

    const float depth = EFX_SampleDepth(uv);
    if (depth >= 0.99999)
    {
        historyOut = 0.0.xxxx;
        metaOut = float4(0.0, invalidTag, epoch, 0.0);
        return;
    }

    historyOut = float4(state.rgb, weight);
    metaOut = float4(depth, tag, epoch, EFX_USRR_EncodeHistoryMeta(state.a));
}

// Motion-compensated contribution history store (the Ambient Occlusion store
// contract): the layer's blended contribution enters the persistent history
// through the shared store clamp, and every frame overwrites the surface.
// The frame tag rides in alpha. Diagnostic views, non-Normal blends, local
// post-processing, bypassed marches and empty (zero-contribution) texels are
// tagged negative: a negative tag can never match the expected previous-frame
// tag, so the next frame restarts from its own estimate instead of blending
// a payload that was never a plain fog contribution.
float4 EFX_Fog_HistoryStorePS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    const float tag = EFX_FrameTag(EFX_Fog_FrameCount);
    const float4 fw0 = EFX_Kernel_Texel(0);
    const bool frameworkActive = EFX_Kernel_FrameworkActive(fw0, EFX_Fog_FrameCount);
    const float4 fw2 = EFX_Kernel_Texel(2);
    // The same debug/blend resolvers the layer pass ran, so the tag decision
    // matches the blend decision that produced the payload exactly.
    const int debugMode = EFX_Kernel_Debug(EFX_Fog_Debug, frameworkActive, (int)fw2.a);
    const int blendMode = EFX_Kernel_PickI(EFX_Fog_OverrideBlend, EFX_Fog_Blend,
        frameworkActive, (int)fw2.x, EFX_KERNEL_BLEND_MODE);
    const bool localGrainActive = EFX_Fog_OverrideGrain && EFX_Fog_Grain > 0 && EFX_Fog_GrainAmount > 0.0;
    const bool localDDActive = EFX_Fog_OverrideDD && ((EFX_Fog_DebandMode > 0 && EFX_Fog_DebandStrength > 0.0) || (EFX_Fog_DitherMode > 0 && EFX_Fog_DitherStrength > 0.0));
    const float4 current = tex2Dlod(EFX_USRR_CurrentPoint, float4(EFX_ClampUV(uv), 0.0, 0.0));
    const bool plainContribution = debugMode == 0 && blendMode == 0
        && !localGrainActive && !localDDActive
        && dot(current.rgb, current.rgb) > 1.0e-10;
    // The store clamp shapes only payload a later frame can consume (History
    // Weight above zero, a live Camera Movement Response and a published
    // motion provider - without a provider the shared chain rejects every
    // history before its first fetch); otherwise the contribution is stored
    // verbatim, exactly as the shared chain's neutral bypass requires.
    const bool historyChainActive = EFX_Fog_HistoryWeight > 0.0 && EFX_Fog_CameraResponse > 0.0
        && EFX_Motion_Published(EFX_Fog_FrameCount);
    float3 storedPayload = current.rgb;
    [branch] if (historyChainActive && plainContribution)
        storedPayload = EFX_RT_TemporalStoreClamp(current.rgb, uv, EFX_USRR_CurrentPoint, EFX_Fog_HistoryClamp);
    return float4(storedPayload, plainContribution ? tag : -(tag + 1.0));
}

technique EchelonFX_VolumetricFog <
    enabled = false;
    ui_label = "EchelonFX | Volumetric Fog";
    ui_tooltip =
        "****************************************************************\n"
        "*                                                              *\n"
        "*                  EchelonFX | Volumetric Fog                  *\n"
        "*                                                              *\n"
        "****************************************************************\n"
        "\n"
        "Description:\n"
        "Renders depth-aware atmospheric fog using selectable density\n"
        "models and scene-light scattering.\n"
        "\n"
        "Implementations:\n"
        "1. Distance Fog: Applies distance-dependent exponential\n"
        "   extinction along the view ray.\n"
        "\n"
        "2. Homogeneous Fog: Uses a uniform density model across the\n"
        "   selected depth span.\n"
        "\n"
        "3. Depth Band Fog: Restricts fog to a selected interval of\n"
        "   scene depth.\n"
        "\n"
        "4. Scattered Fog: Adds scene-light scattering to the fog\n"
        "   response.\n"
        "\n"
        "5. Screen-Space Path March (Ray Tracing): Traces lighting\n"
        "   paths using visible screen-space depth and color.\n"
        "\n"
        "6. Exponential-Stride Path March (Ray Tracing): Increases\n"
        "   ray-step spacing exponentially to extend the path.\n"
        "\n"
        "7. Long-Range Scatter Rays (Ray Tracing): Samples longer\n"
        "   visibility paths for distant scattering.\n"
        "\n"
        "8. Hybrid Screen-Space + Volumetric (Ray Tracing): Combines\n"
        "   screen-space hit checks with volumetric sampling.\n"
        "\n"
        "9. Volumetric Path Tracing (Ray Tracing): Estimates in-volume\n"
        "   lighting by sampling along volumetric paths.\n"
        "\n"
        "Usage:\n"
        "Requires usable game depth. Ray-traced illumination is\n"
        "selected separately in the Ray Tracing group and uses the\n"
        "Framework ray-tracing controls.\n"
        "\n"
        "****************************************************************";
    ui_category_order = "Volumetric Fog\0Blending\0Film Grain\0Depth Buffer\0Ray Tracing\0Adaptive Sampling\0Motion Vectors\0Debanding & Dithering\0Debug\0";
>
{
    pass FogEstimateHalf
    {
        VertexShader = PostProcessVS;
        PixelShader = EFX_Fog_EstimateHalfPS;
        RenderTarget0 = EFX_Fog_HalfDepthGuide;
        RenderTarget1 = EFX_Fog_HalfLayer;
    }
    pass FogEstimateQuarter
    {
        VertexShader = PostProcessVS;
        PixelShader = EFX_Fog_EstimateQuarterPS;
        RenderTarget0 = EFX_Fog_QuarterDepthGuide;
        RenderTarget1 = EFX_Fog_QuarterLayer;
    }
    pass FogUSRRLayer { VertexShader = PostProcessVS; PixelShader = EFX_Fog_USRRLayerPS; RenderTarget = EchelonFX_USRR_Current; }

    pass FogUSRRResolve
    {
        VertexShader = PostProcessVS;
        PixelShader = EFX_Fog_USRRResolvePS;
        RenderTarget0 = EchelonFX_USRR_Resolved;
        RenderTarget1 = EchelonFX_USRR_Weights;
    }
    pass FogUSRRComposite { VertexShader = PostProcessVS; PixelShader = EFX_Fog_USRRCompositePS; }
    pass FogUSRRStore
    {
        VertexShader = PostProcessVS;
        PixelShader = EFX_Fog_USRRStorePS;
        RenderTarget0 = EchelonFX_Fog_USRR_History;
        RenderTarget1 = EchelonFX_Fog_USRR_HistoryMeta;
    }
    pass FogHistoryStore { VertexShader = PostProcessVS; PixelShader = EFX_Fog_HistoryStorePS; RenderTarget = EchelonFX_Fog_History; }

}

