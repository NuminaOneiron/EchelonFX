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

EchelonFX | Volumetric Dust

Renders depth-aware dust haze and animated motes with optional ray-traced
volumetric lighting.

===============================================================================*/

#include "../Core/EchelonFX_Kernel.fxh"
#include "../Core/EchelonFX_FASTSampling.fxh"
#include "../Core/EchelonFX_Upsampling.fxh"
#include "../Core/EchelonFX_RayTracingState.fxh"
#include "../Core/EchelonFX_AdaptiveSampling.fxh"
#include "../Core/EchelonFX_FilmGrain.fxh"
#include "../Core/EchelonFX_VolumetricCore.fxh"
#include "../Core/EchelonFX_VolumetricNoiseColor.fxh"
#include "../Core/EchelonFX_VolumetricDepthLight.fxh"
#include "../Core/EchelonFX_VolumetricDustCore.fxh"
#include "../Core/EchelonFX_RayTracingVolumetric.fxh"
#include "../Core/EchelonFX_RayTracingTemporal.fxh"
#include "../Core/EchelonFX_CameraProjection.fxh"
#include "../Core/EchelonFX_RadianceReservoir.fxh"

texture2D EchelonFX_Dust_USRR_History < pooled = false; >
{
    Width = BUFFER_WIDTH;
    Height = BUFFER_HEIGHT;
    Format = RGBA16F;
};
sampler2D EFX_Dust_USRR_HistoryPoint
{
    Texture = EchelonFX_Dust_USRR_History;
    AddressU = CLAMP; AddressV = CLAMP;
    MagFilter = POINT; MinFilter = POINT;
};
texture2D EchelonFX_Dust_USRR_HistoryMeta < pooled = false; >
{
    Width = BUFFER_WIDTH;
    Height = BUFFER_HEIGHT;
    Format = RGBA16F;
};
sampler2D EFX_Dust_USRR_HistoryMetaPoint
{
    Texture = EchelonFX_Dust_USRR_HistoryMeta;
    AddressU = CLAMP; AddressV = CLAMP;
    MagFilter = POINT; MinFilter = POINT;
};
// Motion-compensated temporal history of the dust contribution (the shared
// Motion Vectors consumer contract): RGB the clamped source-relative
// contribution entering the next frame's reprojection, A the exact frame
// tag of the writing frame (a negative tag marks an unusable texel).
texture2D EchelonFX_Dust_History < pooled = false; >
{
    Width = BUFFER_WIDTH;
    Height = BUFFER_HEIGHT;
    Format = RGBA16F;
};
sampler2D EFX_Dust_HistoryPoint
{
    Texture = EchelonFX_Dust_History;
    AddressU = CLAMP; AddressV = CLAMP;
    MagFilter = POINT; MinFilter = POINT;
};

/*
 * Reduced-resolution haze-only scratch. The guide stores representative
 * nearest depth in R and footprint depth range in A; the haze payload stores
 * final tinted scattering radiance in RGB and transmittance in A. Mote
 * geometry, mote extinction/radiance, path-traced lighting and all temporal
 * surfaces remain full resolution.
 */
texture2D EFX_Dust_HalfDepthGuide < pooled = true; >
{ Width = (BUFFER_WIDTH + 1) / 2; Height = (BUFFER_HEIGHT + 1) / 2; Format = RGBA16F; };
sampler2D EFX_Dust_HalfDepthGuidePoint
{ Texture = EFX_Dust_HalfDepthGuide; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; };
texture2D EFX_Dust_QuarterDepthGuide < pooled = true; >
{ Width = (BUFFER_WIDTH + 3) / 4; Height = (BUFFER_HEIGHT + 3) / 4; Format = RGBA16F; };
sampler2D EFX_Dust_QuarterDepthGuidePoint
{ Texture = EFX_Dust_QuarterDepthGuide; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; };
texture2D EFX_Dust_HalfHazeLayer < pooled = true; >
{ Width = (BUFFER_WIDTH + 1) / 2; Height = (BUFFER_HEIGHT + 1) / 2; Format = RGBA16F; };
sampler2D EFX_Dust_HalfHazeLayerPoint
{ Texture = EFX_Dust_HalfHazeLayer; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; };
texture2D EFX_Dust_QuarterHazeLayer < pooled = true; >
{ Width = (BUFFER_WIDTH + 3) / 4; Height = (BUFFER_HEIGHT + 3) / 4; Format = RGBA16F; };
sampler2D EFX_Dust_QuarterHazeLayerPoint
{ Texture = EFX_Dust_QuarterHazeLayer; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; };



// ===========================================================================
// 1. Volumetric Dust (the primary group: the shared selectors and the
//    scene-aware responses both elements read)
// ===========================================================================
uniform int EFX_Dust_Implementation < ui_category = "Volumetric Dust"; ui_label = "Implementation"; ui_type = "combo"; ui_items = "Dust Haze\0Dust Motes\0Haze + Motes (Composite)\0"; ui_tooltip =
        "Choose haze, animated motes, or both in one shared\n"
        "volume march. Ray-traced lighting is configured separately\n"
        "in the Ray Tracing group. Requires usable game depth.";  ui_category_closed = 1;> = 0;

uniform int EFX_Dust_Quality < ui_category = "Volumetric Dust"; ui_label = "Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip =
        "Base volume-march quality is 8/12/16/20 steps. When motes are\n"
        "enabled, particle-aware coverage may raise the shared march to\n"
        "at most 48 steps, with a finer coverage step per higher tier\n"
        "for smoother particle integration; haze-only keeps the base\n"
        "ladder. The Ray Tracing budget remains 2/2/3/4 rays and\n"
        "3/4/6/8 steps. Global follows the shared Framework quality\n"
        "level.\n"; > = 1;
uniform int EFX_Dust_Resolution <
    ui_category = "Volumetric Dust";
    ui_label = "Resolution";
    ui_type = "combo";
    ui_items = "Full\0Half\0Quarter\0Global\0";
    ui_tooltip =
        "Resolution of the Dust Haze estimator only. Half and Quarter\n"
        "reduce the haze march; particle detail and the mote march,\n"
        "path-traced lighting, receiver validation, USRR and temporal\n"
        "histories stay full resolution. Global follows Framework.\n";
    
> = 3;




uniform float EFX_Dust_AtmosphericPerspective < __UNIFORM_SLIDER_FLOAT1 ui_category = "Volumetric Dust"; ui_label = "Atmospheric Perspective"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Per-step depth fade: near dust is denser, far dust is\n"
        "sparser, for both the haze density and the mote swarm\n"
        "(normalized against each element's march distance). Mote\n"
        "SIZE with depth is governed by the Near/Far Depth Size\n"
        "pair, which is always active. 0 keeps the density uniform\n"
        "with depth.\n"
        ""; > = 0.0;

uniform float EFX_Dust_SceneLuminanceAdaptation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Volumetric Dust"; ui_label = "Scene Luminance Adaptation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "How strongly the dust adapts to the scene's tone-mapped\n"
        "brightness: dark scenes have less visible dust, bright\n"
        "scenes more (the dust quiets in the dark instead of\n"
        "glowing artificially). The haze scales its density; the\n"
        "motes keep their geometric occupancy and scale their\n"
        "entire visibility - scattered light, glints and any\n"
        "emission - through a squared response that fades point\n"
        "particles deeper into the dark than the extended haze.\n"
        "0 disables the adaptation.\n"
        ""; > = 0.0;

// Shared camera projection for the haze and mote elements.
uniform int EFX_Dust_CameraProjectionHeader < ui_type = "radio"; ui_category = "Volumetric Dust"; ui_label = " "; ui_text = "\nVolumetric Dust : Camera Projection"; ui_tooltip =
        "Section label, not a functional control. The settings below\n"
        "define the shared positioning space and camera projection\n"
        "used by both volumetric dust elements.\n"
        ""; > = 0;

uniform int EFX_Dust_PositionSpace < ui_category = "Volumetric Dust"; ui_label = "Positioning Space"; ui_type = "combo"; ui_items = "View Space (Camera-Relative)\0Motion-Weighted (Flow-Compensated)\0Screen Space (Display-Fixed)\0Receiver-Tangent (Depth + Normal)\0"; ui_tooltip =
        "View Space is the primary depth-proportional camera frame.\n"
        "Motion-Weighted adds trusted Framework flow, weighted by\n"
        "vector confidence and motion speed. Screen Space keeps a\n"
        "display-fixed base with optional 2D camera movement.\n"
        "Receiver-Tangent combines flow with cursor-ray parallax from\n"
        "a local surface normal reconstructed from ReShade depth;\n"
        "the view-space projection remains dominant. Both elements\n"
        "share the Camera Movement Response control. 0 bypasses\n"
        "movement. Normals are depth-derived, not game-authored\n"
        "normal maps.\n"
        ""; > = 0;
uniform int EFX_Dust_FOVSource < ui_category = "Volumetric Dust"; ui_label = "Camera Field of View Source"; ui_type = "combo"; ui_items = "Framework\0Custom\0"; ui_tooltip =
        "Selects the camera field-of-view source. Framework\n"
        "inherits the shared vertical field of view while the\n"
        "Framework is active; Custom uses the local Camera Field of\n"
        "View and Field of View Axis controls. If the Framework is\n"
        "inactive, the local values are used as the fallback.\n"
        "This choice is independent of the Ray Tracing override.\n"
        ""; > = 0;

uniform float EFX_Dust_FieldOfView < __UNIFORM_SLIDER_FLOAT1 ui_category = "Volumetric Dust"; ui_label = "Camera Field of View"; ui_min = 30.0; ui_max = 120.0; ui_step = 1.0; ui_tooltip =
        "Local camera field of view in degrees. Used when Camera\n"
        "Field of View Source is Custom, or when the Framework is\n"
        "inactive; otherwise the Framework vertical field of view\n"
        "is inherited.\n"
        ""; > = 75.0;

uniform int EFX_Dust_FieldOfViewAxis < ui_category = "Volumetric Dust"; ui_label = "Field of View Axis"; ui_type = "combo"; ui_items = "Vertical\0Horizontal\0"; ui_tooltip =
        "Axis convention for the local Camera Field of View. Used\n"
        "when Camera Field of View Source is Custom, or when the\n"
        "Framework is inactive; the Framework field of view is\n"
        "always vertical.\n"
        ""; > = 0;

uniform float EFX_Dust_CameraResponse < __UNIFORM_SLIDER_FLOAT1 ui_category = "Volumetric Dust"; ui_label = "Camera Movement Response"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "The shared movement response of BOTH dust elements (the\n"
        "haze and the motes move as one camera): cursor/flow\n"
        "movement and depth-aware multi-baseline normal refinement\n"
        "resolve through this single control. View Space uses\n"
        "cursor-plane parallax; Motion-Weighted uses confidence/\n"
        "speed-weighted flow; Screen Space uses a 2D display\n"
        "shift; Receiver-Tangent combines flow with a local\n"
        "depth-derived normal. 0 bypasses movement, refinement and\n"
        "mouse/motion sampling for both elements, suspends the\n"
        "motes' Movement Fade and the motion-compensated contribution\n"
        "history (the history is still stored), and suspends\n"
        "radiance-reservoir temporal reuse.\n"
        ""; > = 1.0;

// ===========================================================================

// 2. Dust Haze (the haze element's own group: every section a radio header
//    subgroup inside the "Dust Haze" group - Structure, Lighting, Color,
//    Atmospheric Motion, in that order)
// ===========================================================================

uniform int EFX_Dust_Haze_StructureHeader < ui_type = "radio"; ui_category = "Dust Haze"; ui_label = " "; ui_text = "\nDust Haze : Structure"; ui_tooltip =
        "Section label, not a functional control. The settings\n"
        "below define base density, reach, the noise field's scale,\n"
        "amplitude and clustering, organic plume/billow shaping,\n"
        "humidity floor and medium extinction.\n"
        ""; ui_category_closed = 1; > = 0;
uniform float EFX_Dust_Haze_Strength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Haze"; ui_label = "Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "The haze element's master contribution gate. 0 bypasses\n"
        "the haze entirely (its march steps, density evaluations\n"
        "and transmittance are skipped); 1.0 is the full haze.\n"
        ""; > = 0.65;
uniform float EFX_Dust_Haze_Density < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Haze"; ui_label = "Density"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip =
        "The haze's base volume density multiplier (its\n"
        "Beer-Lambert extinction and in-scattering scale with it).\n"
        "Adds to the Humidity floor of the Dust Haze:\n"
        "Structure section; zero both to neutralize the haze.\n"
        ""; > = 0.85;
uniform float EFX_Dust_Haze_MaxDistance < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Haze"; ui_label = "Max Distance"; ui_min = 1.0; ui_max = 128.0; ui_step = 1.0; ui_tooltip =
        "The haze march's maximum reach in view-space units: the\n"
        "march length is the scene depth x Max Distance, clamped to\n"
        "Max Distance. In the composite the larger of the two\n"
        "elements' distances sets the shared march length. Longer\n"
        "marches spread the same step count over more distance\n"
        "(coarser sampling per unit).\n"
        ""; > = 65.0;

uniform float EFX_Dust_Haze_Extinction < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Haze"; ui_label = "Extinction"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip =
        "The haze's Beer-Lambert extinction coefficient: how\n"
        "strongly the haze body darkens the scene behind it. The\n"
        "haze density multiplies this coefficient inside its own\n"
        "transmittance (the haze never dims the motes' radiance).\n"
        ""; > = 0.28;

uniform float EFX_Dust_Haze_Humidity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Haze"; ui_label = "Humidity"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Adds a baseline density floor to the haze (a humid, heavy\n"
        "air read). The floor joins the haze's base Density before\n"
        "the march; zero both to neutralize the haze.\n"
        ""; > = 0.0;
uniform float EFX_Dust_Haze_PlumeStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Haze"; ui_label = "Plume Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Adds broad, vertically stretched, softly connected density\n"
        "columns to the base haze. Low-frequency domain warping bends\n"
        "their edges into rising organic plumes. 0 preserves the\n"
        "existing uniform haze field with no additional noise work.\n"
        ""; > = 0.0;
uniform float EFX_Dust_Haze_SmokeBillows < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Haze"; ui_label = "Smoke Billows"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Adds broad, curled density pockets through a warped 3D noise\n"
        "field, creating softer smoke-like billows inside the haze.\n"
        "Higher values deepen the light and shadow variation between\n"
        "billows. 0 disables the additional field completely.\n"
        ""; > = 0.0;
uniform float EFX_Dust_Haze_NoiseScale < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Haze"; ui_label = "Noise Scale"; ui_min = 0.01; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Spatial frequency of the haze's 3D noise field: lower\n"
        "values produce broader, smoother haze banks; higher values\n"
        "chop the haze into fine patches.\n"
        ""; > = 0.12;
uniform float EFX_Dust_Haze_NoiseStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Haze"; ui_label = "Noise Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Amplitude of the haze's noise modulation on its base\n"
        "density.\n"
        ""; > = 0.75;
uniform float EFX_Dust_Haze_ClusterStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Haze"; ui_label = "Cluster Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "How strongly the upper band of the noise field (above 0.4)\n"
        "clusters into denser patches - the dusty clumps inside the\n"
        "general haze.\n"
        ""; > = 0.28;
uniform float EFX_Dust_Haze_LightShaftStructure < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Haze"; ui_label = "Light-Shaft Structure"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Lighting-aware placement of the noise field: the haze\n"
        "sample position is drawn toward the screen-space light\n"
        "direction (estimated from the source luminance gradient),\n"
        "with the pull growing along the march depth, so the haze\n"
        "structure streaks and bends toward illuminated regions\n"
        "instead of sitting on the screen as a static veil. 0 keeps\n"
        "the plain depth-sampled field exactly.\n"
        ""; > = 0.0;

// ===========================================================================
// 2a. Dust Haze: Lighting (the haze element's own response chain, a radio
//     header subgroup inside the "Dust Haze" group)
// ===========================================================================
uniform int EFX_Dust_Haze_LightingHeader < ui_type = "radio"; ui_category = "Dust Haze"; ui_label = " "; ui_text = "\nDust Haze : Lighting"; ui_tooltip =
        "Section label, not a functional control. The settings\n"
        "below control in-scattered radiance, the scene-light\n"
        "response chain (threshold, response, contrast, curve and\n"
        "pivot), the dark-scene density floor, the depth-perceptual\n"
        "distance attenuation, phase asymmetry and visibility gain.\n"
        ""; > = 0;
uniform float EFX_Dust_Haze_Scattering < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Haze"; ui_label = "Scattering Intensity"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.01; ui_tooltip =
        "The haze's in-scattered radiance intensity: how brightly\n"
        "the haze glows from scattered scene light. Higher values\n"
        "produce a brighter, more luminous haze; 0 = the haze is\n"
        "dark (only extinction, no glow).\n"
        ""; > = 0.0;
uniform float EFX_Dust_MultiScatter < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Dust Haze"; ui_label = "Multi-Scatter Energy"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_tooltip =
        "Returns the energy higher-order scattering adds in dense\n"
        "media (the production multi-scatter octave compensation):\n"
        "thick haze and dense mote clouds stay bright and\n"
        "translucent instead of going dark and muddy as optical\n"
        "depth grows. Scales each element's scattering radiance\n"
        "by a tapered aggregate of higher-order scattering built\n"
        "from its own resolved optical depth - no extra samples.\n"
        "Applies to both the haze and the mote elements.\n"
        "0 (the default) keeps the single-scattering result exactly.\n"
        "";
> = 0.0;

uniform float EFX_Dust_Haze_BrightnessThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Haze"; ui_label = "Brightness Threshold"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip =
        "The scene luminance threshold that illuminates the haze:\n"
        "scene pixels brighter than this threshold light the haze\n"
        "up (the brightness gate that concentrates the haze around\n"
        "light shafts). The threshold is compared against tone-mapped\n"
        "luminance, which stays below 1 (SDR content tops out near\n"
        "0.5).\n"
        ""; > = 0.35;

uniform float EFX_Dust_Haze_LightResponse < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Haze"; ui_label = "Luminance Response"; ui_min = 0.0; ui_max = 3.0; ui_step = 0.01; ui_tooltip =
        "How strongly the haze responds to scene brightness. At 0\n"
        "the haze is uniformly visible; at 1.0 the haze is\n"
        "significantly brighter near illuminated areas.\n"
        ""; > = 1.2;

uniform float EFX_Dust_Haze_LightingContrast < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Haze"; ui_label = "Lighting Contrast"; ui_min = 0.25; ui_max = 2.0; ui_step = 0.05; ui_tooltip =
        "Shapes the contrast of the haze's scene-driven\n"
        "illumination after its Brightness Threshold gate. Below 1\n"
        "flattens the response; above 1 makes bright regions\n"
        "contribute more strongly and dim regions less. The legacy\n"
        "contrast value also affects Haze density modulation; the\n"
        "new curve and pivot affect radiance only.\n"
        ""; > = 1.0;
uniform int EFX_Dust_Haze_LightingCurve < ui_category = "Dust Haze"; ui_label = "Lighting Response Curve"; ui_type = "combo"; ui_items = "Direct Contrast\0Smooth S-Curve\0Rational S-Curve\0"; ui_tooltip =
        "Direct Contrast keeps the linear transfer. Smooth S-Curve\n"
        "uses a cubic transition; Rational S-Curve provides stronger\n"
        "midtone separation. Curve choice 0 keeps the direct transfer.\n"
        ""; > = 0;
uniform float EFX_Dust_Haze_ContrastPivotOffset < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Haze"; ui_label = "Contrast Pivot Offset"; ui_min = -0.25; ui_max = 0.25; ui_step = 0.01; ui_tooltip =
        "Moves the existing 0.5 contrast pivot within a bounded range.\n"
        "Negative values move it toward shadows; positive values move\n"
        "it toward highlights. 0 preserves the original pivot.\n"
        ""; > = 0.0;
uniform float EFX_Dust_Haze_DarkFloor < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Haze"; ui_label = "Dark Floor"; ui_min = 0.0; ui_max = 0.5; ui_step = 0.01; ui_tooltip =
        "Minimum haze density so the haze never fully disappears in\n"
        "dark scenes (the floor the noise-modulated, light-gated\n"
        "density is clamped to from below).\n"
        ""; > = 0.05;
uniform float EFX_Dust_Haze_DistanceAttenuation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Haze"; ui_label = "Distance Attenuation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Depth-perceptual falloff of the haze's in-scattered light\n"
        "(the Global Illumination Oklab distance attenuation applied\n"
        "to the haze march): the light scattered by each march step\n"
        "is compressed in perceptual lightness as the step recedes\n"
        "from the camera, so near haze stays luminous while distant\n"
        "haze settles into the depth instead of reading as a flat\n"
        "screen veil. Subtle at low values and rising smoothly toward\n"
        "a 30x lightness divisor at 1. 0 keeps the depth-uniform\n"
        "response exactly.\n"
        ""; > = 0.0;


uniform float EFX_Dust_Haze_Anisotropy < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Haze"; ui_label = "Anisotropy"; ui_min = -0.85; ui_max = 0.85; ui_step = 0.01; ui_tooltip =
        "The Henyey-Greenstein phase function asymmetry of the\n"
        "haze's light response. Positive values produce\n"
        "forward-scattering; negative values back-scattering; 0 =\n"
        "isotropic. The Ray Tracing layer's phase-shaped\n"
        "implementations fold both elements' asymmetries into\n"
        "their phase response, weighted by deployed strength.\n"
        ""; > = 0.0;

uniform float EFX_Dust_Haze_Visibility < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Haze"; ui_label = "Visibility"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.01; ui_tooltip =
        "Gain on the haze's in-scattered radiance, applied after\n"
        "the extinction: higher values make the haze glow brighter\n"
        "(a bright, dense-air read), lower values leave clear air\n"
        "with faint haze, 0 leaves only the extinction (dark haze).\n"
        ""; > = 0.0;

uniform int EFX_Dust_Haze_ColorHeader < ui_type = "radio"; ui_category = "Dust Haze"; ui_label = " "; ui_text = "\nDust Haze : Color"; ui_tooltip =
        "Section label, not a functional control. The settings\n"
        "below resolve the haze palette, chroma adaptation and\n"
        "color response.\n"
        ""; > = 0;
uniform int EFX_Dust_Haze_ColorPreset < ui_category = "Dust Haze"; ui_label = "Color Preset"; ui_type = "combo"; ui_items = "Natural\0Chroma\0Chromaticity Luma\0Luminance Hue\0Source\0Custom\0"; ui_tooltip =
        "Natural, Chroma, Chromaticity Luma, Luminance Hue, Source,\n"
        "Custom. Natural is the default. The hybrid modes use the\n"
        "haze Color control as the palette anchor.\n"
        ""; > = 0;

uniform float3 EFX_Dust_Haze_CustomColor < ui_category = "Dust Haze"; ui_label = "Color"; ui_type = "color"; ui_tooltip =
        "The haze's dust color (used when the Color Preset is\n"
        "Custom). The default matches the haze's Natural preset, so\n"
        "Custom starts exactly where Natural is.\n"
        ""; > = float3(0.78, 0.72, 0.60);

uniform float EFX_Dust_Haze_ColorAdaptation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Haze"; ui_label = "Color Adaptation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "The haze's chroma adaptation: progressively couples the\n"
        "resolved haze color toward the scene's dominant\n"
        "light-source chromaticity (the shared 8-tap\n"
        "luminance-weighted ring estimate, fetched once per pixel\n"
        "for both elements), keeping the color's own luminance -\n"
        "warm scene light warms the dust, cool light cools it,\n"
        "neutral light leaves it untouched.\n"
        ""; > = 0.0;

uniform float EFX_Dust_Haze_ColorScattering < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Haze"; ui_label = "Color Scattering"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Luminance-driven scattering tint: drives the haze\n"
        "color's brightness with the local haze light (the pixel's\n"
        "own luminance) while keeping its chroma offsets - bright\n"
        "sources genuinely tint the haze around them.\n"
        ""; > = 0.0;

uniform float EFX_Dust_Haze_AmbientColorResponse < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Haze"; ui_label = "Ambient Color Response"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Uses one cached 9-tap ambient estimate to modulate the haze\n"
        "palette by chroma and illumination without replacing its\n"
        "configured color. 0 keeps the pure palette.\n"
        ""; > = 0.0;

uniform float EFX_Dust_Haze_AtmosphericTint < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Haze"; ui_label = "Atmospheric Tint"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "The haze's aerial-perspective COLOR drift: as depth grows,\n"
        "the haze color drifts toward the shared aerial palette (a\n"
        "cool, desaturated morning-haze tone), keeping its own\n"
        "luminance - the color response of aerial perspective,\n"
        "independent of the Atmospheric Perspective control (which\n"
        "shapes the per-step density and size fade, not the\n"
        "palette).\n"
        ""; > = 0.0;

uniform float EFX_Dust_Haze_Saturation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Haze"; ui_label = "Saturation"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip =
        "Chroma of the resolved haze color: 0 = the luma-only gray\n"
        "of the resolved palette, 1 = the palette as-is, above 1 =\n"
        "exaggerated chroma.\n"
        ""; > = 1.0;

uniform int EFX_Dust_Haze_AnimationHeader < ui_type = "radio"; ui_category = "Dust Haze"; ui_label = " "; ui_text = "\nDust Haze : Atmospheric Motion"; ui_tooltip =
        "Section label, not a functional control. The settings\n"
        "below are the haze element's atmospheric motion: the\n"
        "master switch, the Drift / Turbulence / Gusts behavior\n"
        "layers, the speed and strength of the advection and the\n"
        "two envelope amplitudes.\n"
        ""; > = 0;
uniform bool EFX_Dust_Haze_WindEnable < ui_category = "Dust Haze"; ui_label = "Enable Dust Motion"; ui_tooltip =
        "Master switch of the haze's atmospheric motion: the wind\n"
        "advects the haze's noise field through the volume\n"
        "(temporal + scene-depth anchored, so the motion does not\n"
        "shift with the camera) and modulates its density.\n"
        ""; > = true;
uniform int EFX_Dust_Haze_WindBehavior < ui_category = "Dust Haze"; ui_label = "Motion Behavior"; ui_type = "combo"; ui_items = "Drift\0Drift + Turbulence\0Drift + Gusts\0Drift + Turbulence + Gusts\0"; ui_tooltip =
        "The haze motion's behavior layers: Drift (the baseline\n"
        "temporal + depth-anchored advection), Turbulence (a domain\n"
        "warp of the motion field), Gusts (periodic density\n"
        "pulses).\n"
        ""; > = 0;
uniform float EFX_Dust_Haze_WindSpeed < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Haze"; ui_label = "Motion Speed"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip =
        "Rate of the haze's drift and of its turbulence/gust\n"
        "phases.\n"
        ""; > = 0.3;
uniform float EFX_Dust_Haze_WindStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Haze"; ui_label = "Motion Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Amplitude of the haze's motion: the wind offset's reach\n"
        "and the density breathing the motion induces.\n"
        ""; > = 0.5;
uniform float EFX_Dust_Haze_WindTurbulence < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Haze"; ui_label = "Turbulence"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Strength of the turbulence domain warp (behaviors 1 and 3\n"
        "only).\n"
        ""; > = 0.35;
uniform float EFX_Dust_Haze_WindGusts < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Haze"; ui_label = "Gusts"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Strength of the periodic density pulses (behaviors 2 and 3\n"
        "only).\n"
        ""; > = 0.3;

// ===========================================================================
// 3. Dust Mote (the mote element's own group: every section a radio header
//    subgroup inside the "Dust Mote" group - Structure, Sprite & Lifecycle,
//    Lighting, Color, Atmospheric Motion, in that order)
// ===========================================================================

uniform int EFX_Dust_Mote_StructureHeader < ui_type = "radio"; ui_category = "Dust Mote"; ui_category_closed = 1; ui_label = " "; ui_text = "\nDust Mote : Structure"; ui_tooltip =
        "Section label, not a functional control. The settings\n"
        "below define particle distribution, scale, depth response,\n"
        "clumping, softness and medium extinction.\n"
        ""; > = 0;

uniform float EFX_Dust_Mote_Strength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "The mote element's master contribution gate. 0 bypasses\n"
        "the motes entirely (their march steps, density evaluations\n"
        "and transmittance are skipped); 1.0 is the full mote\n"
        "swarm.\n"
        ""; > = 0.65;
uniform float EFX_Dust_Mote_Density < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Density"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip =
        "The motes' base volume density multiplier (their\n"
        "Beer-Lambert extinction and in-scattering scale with it).\n"
        "Adds to the Humidity floor of the Dust Mote:\n"
        "Structure section; zero both to neutralize the motes.\n"
        ""; > = 0.85;
uniform float EFX_Dust_Mote_MaxDistance < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Max Distance"; ui_min = 1.0; ui_max = 128.0; ui_step = 1.0; ui_tooltip =
        "The mote march's maximum reach in view-space units: the\n"
        "march length is the scene depth x Max Distance, clamped to\n"
        "Max Distance. In the composite the larger of the two\n"
        "elements' distances sets the shared march length. The mote\n"
        "cell field rescales with the march, so near-camera space\n"
        "stays populated with foreground motes at every scene\n"
        "depth.\n"
        ""; > = 65.0;

uniform float EFX_Dust_Mote_Size < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Size"; ui_min = 0.1; ui_max = 8.0; ui_step = 0.1; ui_tooltip =
        "The mote hash-cell base scale, normalized to the march\n"
        "reach at full depth: smaller cells pack more, smaller\n"
        "motes; larger cells produce fewer, larger particles. The\n"
        "cell scale follows the march, so the same setting reads\n"
        "consistently from the foreground to the far field.\n"
        ""; > = 2.0;
uniform float EFX_Dust_Mote_NearSize < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Near Depth Size"; ui_min = 0.25; ui_max = 3.0; ui_step = 0.05; ui_tooltip =
        "The mote size multiplier in near-camera space (the camera\n"
        "end of the march). The near/far pair is always active and\n"
        "interpolates from this value toward the Far Depth Size\n"
        "across the march, so close motes read larger and farther\n"
        "motes smaller.\n"
        ""; > = 0.85;
uniform float EFX_Dust_Mote_FarSize < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Far Depth Size"; ui_min = 0.25; ui_max = 3.0; ui_step = 0.05; ui_tooltip =
        "The mote size multiplier at the far end of the march. The\n"
        "near/far pair is always active and interpolates from the\n"
        "Near Depth Size toward this value across the march.\n"
        ""; > = 0.5;
uniform float EFX_Dust_Mote_Threshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Threshold"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "The stable per-cell mote acceptance threshold: cells whose\n"
        "hash is at or above it contain a particle. Lower values\n"
        "fill the volume with motes; higher values thin the swarm.\n"
        "Particle placement is independent of local screen brightness.\n"
        ""; > = 0.7;
uniform float EFX_Dust_Mote_RadiusMin < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Radius Min"; ui_min = 0.0; ui_max = 0.5; ui_step = 0.01; ui_tooltip =
        "The minimum per-mote radius (as a fraction of the cell):\n"
        "the base radius every mote's per-cell variation builds\n"
        "from. The final radius is clamped to 0.08-0.48 of the\n"
        "cell.\n"
        ""; > = 0.22;
uniform float EFX_Dust_Mote_RadiusVar < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Radius Variation"; ui_min = 0.0; ui_max = 0.5; ui_step = 0.01; ui_tooltip =
        "The per-mote radius variation range (added on top of the\n"
        "Radius Min through the per-cell hash): how much motes\n"
        "differ in size from their neighbors.\n"
        ""; > = 0.12;
uniform float EFX_Dust_Mote_OrganicClumping < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Organic Clumping"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Groups nearby occupied cells into broader, more coherent\n"
        "three-dimensional patches. A low-frequency field modulates\n"
        "cell occupancy and subtly varies particle radius within each\n"
        "patch. 0 preserves the existing independent-cell layout.\n"
        ""; > = 0.0;
uniform float EFX_Dust_Mote_ParticleSoftness < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Particle Softness"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Controls the radial falloff of the 3D particle volume. Higher\n"
        "values soften the edge transition and reduce high-contrast\n"
        "specks without enlarging the outer radius. When the optional\n"
        "sprite atlas is enabled, this also suppresses low-alpha atlas\n"
        "fragments. 0 preserves the original hard-profile response.\n"
        ""; > = 0.0;

uniform float EFX_Dust_Mote_Extinction < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Extinction"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip =
        "The motes' Beer-Lambert extinction coefficient: how\n"
        "strongly the mote body darkens the scene behind it. The\n"
        "mote density multiplies this coefficient inside its own\n"
        "transmittance (the motes never dim the haze's radiance).\n"
        ""; > = 0.28;

uniform float EFX_Dust_Mote_Humidity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Humidity"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Adds a baseline density floor to the motes (a humid, heavy\n"
        "air read). The floor joins the motes' base Density before\n"
        "the march; zero both to neutralize the motes.\n"
        ""; > = 0.0;







uniform int EFX_Dust_Mote_SpriteLifecycleHeader < ui_type = "radio"; ui_category = "Dust Mote"; ui_label = " "; ui_text = "\nDust Mote : Sprite & Lifecycle"; ui_tooltip =
        "Section label, not a functional control. The settings\n"
        "below cover the mote sprite rendering, the production\n"
        "lifecycle envelope and the camera-movement fade.\n"
        ""; > = 0;
uniform bool EFX_Dust_Mote_UseSpriteTexture < ui_category = "Dust Mote"; ui_label = "Use Sprite Texture"; ui_tooltip =
        "Optional stylized 4x4 sprite-atlas modulation. When enabled,\n"
        "the atlas alpha shapes particle coverage/extinction and its\n"
        "RGB adds a subtle albedo tint. The sprites are smooth,\n"
        "hole-free grains; particles smaller than a few pixels blend\n"
        "toward the sprite's mean coverage so thin, faint motes stay\n"
        "clean instead of grainy. UVs remain tile-inset.\n"
        ""; > = false;
uniform float EFX_Dust_Mote_SpriteRelief < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Sprite Relief"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Shades each sprite with its normal map against the\n"
        "screen-space light direction (the source luminance\n"
        "gradient), so textured motes read as lit 3D grains: the side\n"
        "facing the light brightens, the far side darkens. Under even\n"
        "lighting the dome normal still gives a soft spherical\n"
        "shading. Needs Use Sprite Texture; 0 keeps flat sprites.\n"
        ""; > = 0.0;
uniform bool EFX_Dust_Mote_LifecycleEnable < ui_category = "Dust Mote"; ui_label = "Enable Lifecycle"; ui_tooltip =
        "The production mote spawn/hold/fade envelope: each mote\n"
        "cell carries a deterministic spawn time derived from its\n"
        "hash, and the mote's age within its lifetime determines a\n"
        "fade-in / hold / fade-out. The lifecycle is decorrelated\n"
        "per cell so individual motes fade in and out independently\n"
        "(the 'random generation' behavior).\n"
        ""; > = true;
uniform float EFX_Dust_Mote_Lifetime < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Lifetime"; ui_min = 0.5; ui_max = 20.0; ui_step = 0.5; ui_tooltip =
        "The length of one mote lifecycle cycle in seconds (spawn,\n"
        "hold, fade, respawn).\n"
        ""; > = 5.0;
uniform float EFX_Dust_Mote_SpawnRate < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Spawn Rate"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "The lifecycle duty cycle: at 1.0 each mote is alive for\n"
        "its full lifetime; at 0.5 it is alive for half the\n"
        "lifetime then respawns after a gap; at 0 no mote ever\n"
        "spawns.\n"
        ""; > = 0.7;
uniform float EFX_Dust_Mote_FadeDuration < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Fade Duration"; ui_min = 0.05; ui_max = 3.0; ui_step = 0.05; ui_tooltip =
        "Smooth fade-in and fade-out duration. Each fade is clamped to\n"
        "half the alive window so short duty cycles can still reach\n"
        "full opacity before the particle fades out.\n"
        ""; > = 0.8;

uniform float EFX_Dust_Mote_SizeOverLife < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Size Over Life"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Grows (+) or shrinks (-) each mote across its lifetime: the\n"
        "spawn size at fade-in, the final size at fade-out. Needs\n"
        "Enable Lifecycle; without it motes keep a constant size.\n"
        "0 (the default) = constant size.\n"
        ""; > = 0.0;

uniform float EFX_Dust_Mote_MotionFade < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Movement Fade"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Fades the mote swarm smoothly while the camera moves\n"
        "(cursor movement and, when the Framework publishes it,\n"
        "per-pixel camera flow), so the particles do not read as a\n"
        "static pattern attached to the view. The fade follows the\n"
        "movement speed and scales with the shared Camera Movement\n"
        "Response (0 response bypasses the movement sampling), so it\n"
        "covers exactly the motion the positioning response leaves\n"
        "uncompensated and the swarm returns at full strength as the\n"
        "camera settles. 0 keeps the motes at full strength; higher\n"
        "values fade the swarm at progressively gentler movement.\n"
        ""; > = 0.0;
uniform float EFX_Dust_Mote_MovementSpawn < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Movement Spawn"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Movement-driven spawning: the mote lattice advects along the\n"
        "trusted Framework camera flow (its direction and speed,\n"
        "depth-proportional like Motion-Weighted positioning), so new\n"
        "particles stream into view from the leading edge while the\n"
        "camera moves instead of the swarm staying fixed to the\n"
        "screen. Adds to the Positioning Space compensation in every\n"
        "space. Needs published motion vectors; 0 keeps the lattice\n"
        "camera-anchored exactly.\n"
        ""; > = 0.0;
uniform float EFX_Dust_Mote_LightWeightedSpawn < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Light-Weighted Spawn"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Spawns motes according to the scene: the per-cell occupancy\n"
        "is biased by the pixel's brightness gate (bright, lit regions\n"
        "spawn more motes, dark regions fewer) and weighted toward the\n"
        "near march depth where particles are legible, so the swarm\n"
        "concentrates in light beams. 0 keeps the volume-stable,\n"
        "light-independent distribution exactly.\n"
        ""; > = 0.0;

// ===========================================================================
// 3a. Dust Mote: Lighting (the mote element's own response chain plus the
//     mote-only sparkle controls, a radio header subgroup inside the
//     "Dust Mote" group)
// ===========================================================================
uniform int EFX_Dust_Mote_LightingHeader < ui_type = "radio"; ui_category = "Dust Mote"; ui_label = " "; ui_text = "\nDust Mote : Lighting"; ui_tooltip =
        "Section label, not a functional control. The settings\n"
        "below control in-scattered radiance, scene-light response,\n"
        "phase asymmetry, glints, emission and visibility gain.\n"
        ""; > = 0;
uniform float EFX_Dust_Mote_Scattering < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Scattering Intensity"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.01; ui_tooltip =
        "The scene-light in-scattering intensity. Higher values add\n"
        "more light-driven radiance; 0 disables only this scattering\n"
        "term, while the separate Light Emission control can still\n"
        "make particles visible.\n"
        ""; > = 0.75;

uniform float EFX_Dust_Mote_BrightnessThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Brightness Threshold"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip =
        "The scene luminance threshold that illuminates the motes:\n"
        "scene pixels brighter than this threshold increase\n"
        "particle scattering (glints use their own Glint\n"
        "Threshold). This affects lighting only; particle count\n"
        "and size remain independent of local screen brightness.\n"
        "The threshold is compared against tone-mapped luminance,\n"
        "which stays below 1 (SDR content tops out near 0.5).\n"
        ""; > = 0.35;

uniform float EFX_Dust_Mote_LightResponse < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Luminance Response"; ui_min = 0.0; ui_max = 3.0; ui_step = 0.01; ui_tooltip =
        "How strongly the motes respond to scene brightness. At 0\n"
        "the motes are uniformly visible; at 1.0 the motes are\n"
        "significantly brighter near illuminated areas.\n"
        ""; > = 1.2;

uniform float EFX_Dust_Mote_LightingContrast < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Lighting Contrast"; ui_min = 0.25; ui_max = 2.0; ui_step = 0.05; ui_tooltip =
        "Shapes the contrast of the motes' scene-driven\n"
        "illumination after their Brightness Threshold gate. Below\n"
        "1 flattens the response; above 1 makes bright regions\n"
        "contribute more strongly and dim regions less. Mote\n"
        "density and extinction are unaffected. 1.0 preserves the\n"
        "current lighting response.\n"
        ""; > = 1.0;
uniform int EFX_Dust_Mote_LightingCurve < ui_category = "Dust Mote"; ui_label = "Lighting Response Curve"; ui_type = "combo"; ui_items = "Direct Contrast\0Smooth S-Curve\0Rational S-Curve\0"; ui_tooltip =
        "Linear applies the direct contrast transfer without extra\n"
        "curve shaping. Smooth S-Curve uses a cubic transition; the\n"
        "Rational S-Curve gives stronger midtone separation.\n"
        ""; > = 0;
uniform float EFX_Dust_Mote_ContrastPivotOffset < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Contrast Pivot Offset"; ui_min = -0.25; ui_max = 0.25; ui_step = 0.01; ui_tooltip =
        "Moves the existing 0.5 contrast pivot within a bounded range.\n"
        "Negative values move it toward shadows; positive values move\n"
        "it toward highlights. 0 preserves the original pivot.\n"
        ""; > = 0.0;


uniform float EFX_Dust_Mote_Anisotropy < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Anisotropy"; ui_min = -0.85; ui_max = 0.85; ui_step = 0.01; ui_tooltip =
        "Controls the dual-lobe HG-inspired response used for mote\n"
        "scattering. Positive values emphasize the forward lobe;\n"
        "negative values emphasize the reverse lobe; 0 is isotropic.\n"
        "The image-space light estimate uses a luminance proxy, not\n"
        "a reconstructed world-space light direction.\n"
        ""; > = 0.0;

uniform float EFX_Dust_Mote_GlintThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Glint Threshold"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip =
        "The scene luminance above which a mote glints (sparkles).\n"
        ""; > = 0.8;

uniform float EFX_Dust_Mote_GlintStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Glint Strength"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.05; ui_tooltip =
        "How brightly glinting motes sparkle above their base\n"
        "radiance (the glint bloom real dust exhibits in direct\n"
        "light).\n"
        ""; > = 0.0;

uniform float EFX_Dust_Mote_LightEmission < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Light Emission"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.05; ui_tooltip =
        "Opt-in particle self-emission, independent of scene-light\n"
        "scattering: motes glow from their own light rather than\n"
        "the scene's. Realistic dust reacts to scene light only, so\n"
        "the default is 0; raise it for a deliberate magical or\n"
        "ember-like read. The emission joins the scattered light in\n"
        "the scene-luminance visibility scaling.\n"
        ""; > = 0.0;

uniform float EFX_Dust_Mote_Visibility < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Visibility"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.01; ui_tooltip =
        "Gain on the motes' in-scattered radiance after extinction.\n"
        "Lower values produce faint particles; 0 deliberately\n"
        "leaves only particulate extinction.\n"
        ""; > = 1.0;

uniform int EFX_Dust_Mote_ColorHeader < ui_type = "radio"; ui_category = "Dust Mote"; ui_label = " "; ui_text = "\nDust Mote : Color"; ui_tooltip =
        "Section label, not a functional control. The settings\n"
        "below resolve the particle palette, chroma adaptation and\n"
        "color response.\n"
        ""; > = 0;
uniform int EFX_Dust_Mote_ColorPreset < ui_category = "Dust Mote"; ui_label = "Color Preset"; ui_type = "combo"; ui_items = "Natural\0Chroma\0Chromaticity Luma\0Luminance Hue\0Source\0Custom\0"; ui_tooltip =
        "Natural, Chroma, Chromaticity Luma, Luminance Hue, Source,\n"
        "Custom. Natural is the default. The hybrid modes use the\n"
        "mote Color control as the palette anchor.\n"
        ""; > = 0;

uniform float3 EFX_Dust_Mote_CustomColor < ui_category = "Dust Mote"; ui_label = "Color"; ui_type = "color"; ui_tooltip =
        "The motes' dust color (used when the Color Preset is\n"
        "Custom). The default matches the motes' Natural preset, so\n"
        "Custom starts exactly where Natural is.\n"
        ""; > = float3(0.78, 0.72, 0.60);

uniform float EFX_Dust_Mote_ColorAdaptation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Color Adaptation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "The mote's chroma adaptation: progressively couples the\n"
        "resolved motes color toward the scene's dominant\n"
        "light-source chromaticity (the shared 8-tap\n"
        "luminance-weighted ring estimate, fetched once per pixel\n"
        "for both elements), keeping the color's own luminance -\n"
        "warm scene light warms the dust, cool light cools it,\n"
        "neutral light leaves it untouched.\n"
        ""; > = 0.0;

uniform float EFX_Dust_Mote_ColorScattering < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Color Scattering"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Luminance-driven scattering tint: drives the mote\n"
        "color's brightness with the local mote light (the pixel's\n"
        "own luminance) while keeping its chroma offsets - bright\n"
        "sources genuinely tint the motes around them.\n"
        ""; > = 0.0;

uniform float EFX_Dust_Mote_AmbientColorResponse < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Ambient Color Response"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Uses one cached 9-tap ambient estimate to modulate the mote\n"
        "palette by chroma and illumination without replacing its\n"
        "configured color. 0 keeps the pure palette.\n"
        ""; > = 0.0;

uniform float EFX_Dust_Mote_AtmosphericTint < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Atmospheric Tint"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "The motes' aerial-perspective COLOR drift: as depth\n"
        "grows, the motes color drifts toward the shared aerial\n"
        "palette (a cool, desaturated morning-haze tone), keeping\n"
        "its own luminance - the color response of aerial\n"
        "perspective, independent of the Atmospheric Perspective\n"
        "control (which shapes the per-step density and size fade,\n"
        "not the palette).\n"
        ""; > = 0.0;

uniform float EFX_Dust_Mote_Saturation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Saturation"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip =
        "Chroma of the resolved mote color: 0 = the luma-only gray\n"
        "of the resolved palette, 1 = the palette as-is, above 1 =\n"
        "exaggerated chroma.\n"
        ""; > = 1.0;

uniform int EFX_Dust_Mote_AnimationHeader < ui_type = "radio"; ui_category = "Dust Mote"; ui_label = " "; ui_text = "\nDust Mote : Atmospheric Motion"; ui_tooltip =
        "Section label, not a functional control. The settings\n"
        "below are the mote element's atmospheric motion: the\n"
        "master switch, the Drift / Turbulence / Gusts behavior\n"
        "layers, the speed and strength of the advection, the two\n"
        "envelope amplitudes and the mote-only floating drift pair\n"
        "(the dancing flake motion).\n"
        ""; > = 0;
uniform bool EFX_Dust_Mote_WindEnable < ui_category = "Dust Mote"; ui_label = "Enable Dust Motion"; ui_tooltip =
        "Master switch of the motes' atmospheric motion: the wind\n"
        "advects the motes' cell field through the volume (temporal\n"
        "+ scene-depth anchored, so the motion does not shift with\n"
        "the camera) and modulates their density.\n"
        ""; > = true;
uniform int EFX_Dust_Mote_WindBehavior < ui_category = "Dust Mote"; ui_label = "Motion Behavior"; ui_type = "combo"; ui_items = "Drift\0Drift + Turbulence\0Drift + Gusts\0Drift + Turbulence + Gusts\0"; ui_tooltip =
        "The mote motion's behavior layers: Drift (the baseline\n"
        "temporal + depth-anchored advection), Turbulence (a domain\n"
        "warp of the motion field), Gusts (periodic density\n"
        "pulses).\n"
        ""; > = 0;
uniform float EFX_Dust_Mote_WindSpeed < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Motion Speed"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip =
        "Rate of the motes' drift and of their turbulence/gust\n"
        "phases.\n"
        ""; > = 0.3;
uniform float EFX_Dust_Mote_WindStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Motion Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Amplitude of the motes' motion: the wind offset's reach\n"
        "and the density breathing the motion induces.\n"
        ""; > = 0.5;
uniform float EFX_Dust_Mote_WindTurbulence < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Turbulence"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Strength of the turbulence domain warp (behaviors 1 and 3\n"
        "only).\n"
        ""; > = 0.35;
uniform float EFX_Dust_Mote_WindGusts < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Gusts"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Strength of the periodic density pulses (behaviors 2 and 3\n"
        "only).\n"
        ""; > = 0.3;
uniform float EFX_Dust_Mote_FloatSpeed < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Float Speed"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip =
        "Rate of the mote-only floating drift (the dancing flake\n"
        "motion on top of the shared wind).\n"
        ""; > = 0.4;
uniform float EFX_Dust_Mote_FloatStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Float Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Amplitude of the mote-only floating drift, advecting the\n"
        "motes' cell field through the volume. 0 leaves the motes\n"
        "on the wind alone.\n"
        ""; > = 0.5;

uniform float EFX_Dust_Mote_Wander < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "3D Wander"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Amplitude of the per-mote 3D wander: each mote drifts\n"
        "around its cell anchor in view space with a per-cell\n"
        "decorrelated phase (the lateral wander shifts the mote\n"
        "across its cell; the depth wander modulates its apparent\n"
        "size, reading as motes drifting toward and away from the\n"
        "camera). 0 pins every mote to its cell anchor.\n"
        ""; > = 0.25;

uniform float EFX_Dust_Mote_WanderSpeed < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Wander Speed"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip =
        "Rate of the per-mote 3D wander phases.\n"
        ""; > = 0.4;
// 4. Blending (centralized EchelonFX blending + standardized local override)
//    Override region-scoping: when Override Blending Mode is enabled, the
//    blend mode and opacity are restricted to the areas where volumetric
//    dust is active (the dust presence factor); the same presence scoping
//    applies whenever the resolved mode is an artistic one, including a
//    Framework-published mode. Normal mode uses the depth region only.
// ===========================================================================
uniform bool  EFX_Dust_OverrideBlend < ui_category = "Blending"; ui_category_toggle = 1; ui_label = "Override Blending Mode"; ui_tooltip =
        "When enabled, this effect uses its local Blend Mode and\n"
        "Opacity. Otherwise, it follows the Framework blending\n"
        "settings.\n"
        "";  ui_category_closed = 1;> = false;
uniform int   EFX_Dust_Blend         < ui_category = "Blending"; ui_label = "Blend Mode"; ui_type = "combo"; ui_items = "Normal\0Add\0Screen\0Multiply\0Overlay\0Soft Light\0Hard Light\0Difference\0Lighten\0Darken\0Color Dodge\0Color Burn\0Exclusion\0Hue\0Saturation\0Color\0Luminosity\0Linear Burn\0Linear Dodge\0Vivid Light\0Linear Light\0Pin Light\0Hard Mix\0"; ui_tooltip =
        "Selects how this effect is composited with the source\n"
        "image. Normal uses the standard effect composite; other\n"
        "modes apply the selected blend operation.\n"
        ""; > = 0;
uniform float EFX_Dust_Opacity       < __UNIFORM_SLIDER_FLOAT1 ui_category = "Blending"; ui_label = "Opacity"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Final mix between the game image and the composited dust\n"
        "result.\n"
        ""; > = 1.0;

uniform bool EFX_Dust_OverrideGrain <
    ui_category = "Film Grain";
    ui_category_toggle = 1;
    ui_label = "Override Film Grain";
    ui_tooltip =
        "Adds this effect's local Film Grain within its active\n"
        "region, after the Framework's full-screen grain pass.\n"
        "Disabled: no local grain is added.";
 ui_category_closed = 1;> = false;
uniform int EFX_Dust_Grain <
    ui_category = "Film Grain";
    ui_label = "Implementation";
    ui_type = "combo";
    ui_items = "None\0Emulsion\0Energy Conservative\0Digital Sensor\0Gaussian Multiplicative\0Rotated Perlin\0Density Perlin\0Simplex Gradient\0Quantized Halide\0Correlated Grain\0";
    ui_tooltip =
        "Selects the grain synthesis family used by this effect when\n"
        "Override Film Grain is enabled. The order groups the\n"
        "emulsion response first, then energy-conservative and\n"
        "sensor-domain noise, structured gradient fields, and\n"
        "quantized/correlated variants. These are distinct noise\n"
        "models, not a strict image-quality scale.\n"
        "";
> = 0;
uniform float EFX_Dust_GrainAmount < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Film Grain Amount"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the framework's Film Grain Amount - only\n"
        "active when Override Film Grain is enabled. Strength of\n"
        "the grain (0 bypasses before any noise evaluation).\n"
        ""; > = 0.0;
uniform float EFX_Dust_GrainSize < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Film Grain Size"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.05; ui_tooltip =
        "LOCAL override of the framework's Film Grain Size - only\n"
        "active when Override Film Grain is enabled. Grain cell\n"
        "size in pixels.\n"
        ""; > = 1.0;
uniform float EFX_Dust_GrainAnchor < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Anchor"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the framework's Grain Anchor - only\n"
        "active when Override Film Grain is enabled. The luminance\n"
        "the grain response is centered on.\n"
        ""; > = 0.18;
uniform float EFX_Dust_GrainShadowReach < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Shadow Reach"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the framework's Grain Shadow Reach -\n"
        "only active when Override Film Grain is enabled. How far\n"
        "below the anchor the grain response fades out.\n"
        ""; > = 0.18;
uniform float EFX_Dust_GrainHighlightReach < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Highlight Reach"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the framework's Grain Highlight Reach -\n"
        "only active when Override Film Grain is enabled. How far\n"
        "above the anchor the grain response fades out.\n"
        ""; > = 0.5;
uniform float EFX_Dust_GrainDecorrelation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Color Decorrelation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "LOCAL override of the framework's Grain Color\n"
        "Decorrelation - only active when Override Film Grain is\n"
        "enabled. Mix between monochrome grain and independent\n"
        "per-channel dye-layer grain.\n"
        ""; > = 0.0;

uniform float EFX_Dust_GrainAnimationSpeed < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Film Grain"; ui_label = "Grain Animation Speed";
    ui_min = 0.0; ui_max = 4.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the Framework Grain Animation Speed.\n"
        "0 freezes the selected pattern; 1 is nominal; higher values\n"
        "accelerate its flicker or shimmer. Used only while Override\n"
        "Film Grain is enabled.";
> = 1.0;

// ===========================================================================
// 6. Depth Buffer (centralized EchelonFX depth system + local override)
//    Override presence-scaling: when Override Depth Buffer is enabled, the
//    depth range is restricted to the areas where volumetric dust is active
//    (the dust presence factor). When the Override setting is disabled, the
//    global full-screen settings from EchelonFX_Framework.fx apply.
// ===========================================================================
uniform bool  EFX_Dust_OverrideDepth  < ui_category = "Depth Buffer"; ui_category_toggle = 1; ui_label = "Override Depth Buffer"; ui_tooltip =
        "When enabled, this effect uses its local Depth Range\n"
        "settings. Otherwise, it follows the Framework depth\n"
        "settings.\n"
        "";  ui_category_closed = 1;> = false;
uniform int   EFX_Dust_DepthLayer     < ui_category = "Depth Buffer"; ui_label = "Depth Range"; ui_type = "combo"; ui_items = "Full Screen\0Foreground\0Midground\0Background\0Midground + Background\0Custom Range\0"; ui_tooltip =
        "Limits where the dust renders, in ReShade normalized\n"
        "linearized depth. Full Screen preserves full-frame\n"
        "behavior; the named presets gate the dust to one depth\n"
        "band of the scene; Custom Range uses the two sliders\n"
        "below.\n"
        ""; > = 0;
uniform float EFX_Dust_DepthNear      < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Near Depth Layer"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip =
        "Near culling point for the Custom Range preset, in\n"
        "normalized linearized depth.\n"
        ""; > = 0.0;
uniform float EFX_Dust_DepthFar       < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Far Depth Layer"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip =
        "Far culling point for the Custom Range preset, in\n"
        "normalized linearized depth.\n"
        ""; > = 1.0;
uniform float EFX_Dust_DepthCull      < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Culling Softness"; ui_min = 0.0; ui_max = 0.25; ui_step = 0.005; ui_tooltip =
        "Width of the smooth transition at both culling points.\n"
        ""; > = 0.02;

// ===========================================================================
// ===========================================================================
// 7. Ray Tracing (the screen-space path-traced dust layer; the shared
//    system group, following the same structural layout the Ambient
//    Occlusion and Global Illumination effects use). The path-traced layer
//    is ADDITIVE: it computes the dust volume's in-scattered light with
//    screen-space path tracing (jittered depth-screened rays that collect
//    scene light and absorb it through the Beer-Lambert dust body) and
//    works in tandem with the mote and haze systems above - it never
//    replaces them. The estimator family lives in
//    Core/EchelonFX_RayTracingVolumetric.fxh (one shared march core, the volumetric
//    path tracer and the hybrid merge serve the dust and the volumetric
//    fog's path-traced layers).
// ===========================================================================
uniform bool EFX_Dust_OverrideRT < ui_category = "Ray Tracing"; ui_category_toggle = 1; ui_label = "Override Ray Tracing"; ui_tooltip =
        "When enabled, this effect runs its screen-space\n"
        "path-traced dust layer (selected below) regardless of the\n"
        "global Enable Ray Tracing toggle in 'EchelonFX |\n"
        "Framework'. The override is the enable: there is no\n"
        "separate local Enable Ray Tracing toggle.\n"
        "";  ui_category_closed = 1;> = false;
uniform int EFX_Dust_RTImplementation < ui_category = "Ray Tracing"; ui_label = "Implementation"; ui_type = "combo"; ui_items = "Screen-Space Path March\0Exponential-Stride Path March\0Long-Range Scatter Rays\0Hybrid Screen-Space + Volumetric\0Volumetric Path Tracing\0"; ui_tooltip =
        "Selects the dust-lighting estimator from simpler to more\n"
        "advanced: uniform screen-space marching, exponential-step\n"
        "marching, long-range scatter, hybrid analytic single\n"
        "scattering, then secondary-scattering volumetric path\n"
        "tracing.\n"
        "\n"
        "Quality scales the bounded ray and step budgets."; > = 0;

// Translate the ranked UI selection to the original shader implementation ID.
// This keeps the algorithm associated with each label unchanged after reordering.
int EFX_Dust_RTImplementation_Stable()
{
    const int selected = EFX_Dust_RTImplementation;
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
#define EFX_Dust_RTImplementation EFX_Dust_RTImplementation_Stable()

uniform float EFX_Dust_RTRayLength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "Ray Length"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.05; ui_tooltip =
        "Shared ray march reach multiplier of the path-traced dust\n"
        "layer. Scales the rays' optical-depth integration reach\n"
        "(how much dust volume each ray absorbs through). The\n"
        "screen-space gather disk itself is set by Gather Radius\n"
        "for every implementation.\n"
        ""; > = 1.0;
uniform int EFX_Dust_RTJitterPattern < ui_category = "Ray Tracing"; ui_label = "Jitter Pattern"; ui_type = "combo"; ui_items = "Off\0Interleaved Gradient\0Blue Noise\0"; ui_tooltip =
        "Off disables temporal decorrelation and keeps the phase\n"
        "frame-stable. Interleaved Gradient selects the procedural\n"
        "IGN phase and enables frame-to-frame golden-ratio\n"
        "rotation. Blue Noise selects the shared blue-noise phase\n"
        "and enables the same rotation.\n"
        ""; > = 0;
uniform int EFX_Dust_RTAdvancedHeader < ui_type = "radio"; ui_category = "Ray Tracing"; ui_label = " "; ui_text = "\nRay Tracing : Advanced"; ui_tooltip =
        "Section label, not a functional control. The settings\n"
        "below are the advanced parameters of the path-traced dust\n"
        "layer: march tuning (Gather Radius, March Step Length,\n"
        "Occlusion Shell Thickness, Occluded-Step Extinction) and\n"
        "scattering controls (Scattering Albedo for Volumetric Path\n"
        "Tracing, Hybrid Weight for Hybrid Screen-Space + Volumetric).\n"
        ""; > = 0;
#if EFX_FAST_SAMPLING_AVAILABLE
uniform bool EFX_Dust_RTUseFAST < ui_category = "Ray Tracing"; ui_label = "FAST Spatiotemporal Samples"; ui_tooltip =
        "Use EA's FAST disk samples for path-traced light gathers.\n"
        "Procedural motes and deterministic marches are unchanged.\n"
        "Requires ReShade 5.9+. Disabled by default."; > = false;
#endif
uniform float EFX_Dust_RTGatherRadius < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "Gather Radius"; ui_min = 4.0; ui_max = 64.0; ui_step = 1.0; ui_tooltip =
        "Screen-space radius of the path rays' anchor disk around\n"
        "each pixel, in pixels: how far from the pixel the rays'\n"
        "collected scene light may originate. Larger radii collect\n"
        "light from farther scene regions into the dust volume at\n"
        "the same ray budget (sparser anchoring); smaller radii\n"
        "concentrate the collection locally (denser, tighter glow).\n"
        ""; > = 24.0;
uniform float EFX_Dust_RTStepLength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "March Step Length"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.05; ui_tooltip =
        "Scales each march step's share of the ray's optical depth\n"
        "(the Beer-Lambert integration granularity): higher values\n"
        "make each step absorb more of the dust body (coarser,\n"
        "faster-converging extinction), lower values integrate\n"
        "finer extinction steps. 1.0 is neutral.\n"
        ""; > = 1.0;
uniform float EFX_Dust_RTOcclusionBias < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "Occlusion Shell Thickness"; ui_min = 0.0; ui_max = 0.1; ui_step = 0.002; ui_tooltip =
        "Depth shell of the path rays' occlusion test, in normalized\n"
        "linearized depth: geometry closer to the camera than the\n"
        "tested point by less than this thickness partly blocks the\n"
        "ray's in-scatter collection (the block ramps up across the\n"
        "shell); geometry farther in front counts as foreground and\n"
        "does not block. Larger values widen the occluding band.\n"
        ""; > = 0.02;
uniform float EFX_Dust_RTOccludedStepExtinction < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "Occluded-Step Extinction"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "How much Beer-Lambert extinction from fully blocked\n"
        "steps is carried into later in-scattering. 0 preserves the\n"
        "legacy result and skips this work; 1 applies the full\n"
        "optical-depth share. Applies to every ray-march implementation,\n"
        "including Hybrid and Volumetric Path Tracing."; > = 0.0;

uniform float EFX_Dust_RTScatteringAlbedo < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "Scattering Albedo"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Single-scattering albedo of the Volumetric Path Tracing\n"
        "implementation: the per-step probability that a ray\n"
        "scatters (a Henyey-Greenstein secondary direction is\n"
        "sampled and a short depth-screened secondary segment\n"
        "traced) instead of passing straight through.\n"
        ""; > = 0.5;
uniform float EFX_Dust_RTHybridWeight < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "Hybrid Weight"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Merge weight of the Hybrid Screen-Space + Volumetric\n"
        "implementation: how much of the layer's radiance comes\n"
        "from the analytic volumetric term versus the screen-space\n"
        "march evidence.\n"
        ""; > = 0.5;

uniform float EFX_Dust_RTLightingStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "Path-Traced Lighting Strength"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip =
        "Master gain for the additive path-traced dust-light layer.\n"
        "This gain only contributes while Override Ray Tracing is\n"
        "enabled or the Framework's global Enable Ray Tracing\n"
        "switch is on. 0 (the default) skips its ray march and\n"
        "contribution while leaving the haze/mote density and\n"
        "extinction body unchanged; values above 0 opt into\n"
        "path-traced in-scattering.\n"
        ""; > = 0.0;

// ===========================================================================
// 8. Adaptive Sampling (the shared system group; governs the path-traced
//     dust layer's ray/step budgets - the policy applies to the path-traced
//     implementation selected in the Ray Tracing group, and the mote and
//     haze systems keep their own quality-ladder budgets).
//     The Override toggle follows the shared GI/AO contract.
// ===========================================================================
uniform bool EFX_Dust_OverrideAS < ui_category = "Adaptive Sampling"; ui_category_toggle = 1; ui_label = "Override Adaptive Sampling"; ui_tooltip =
        "When enabled, this effect uses its own Sampling Policy\n"
        "selection below instead of the global setting published by\n"
        "the 'EchelonFX | Framework' effect's Adaptive Sampling\n"
        "group. Disabled by default: the effect follows the\n"
        "framework's global Enable Adaptive Sampling master switch\n"
        "(Fixed Quality while that switch is off).\n"
        "";  ui_category_closed = 1;> = false;
uniform int EFX_Dust_SamplingPolicy < ui_category = "Adaptive Sampling"; ui_label = "Sampling Policy"; ui_type = "combo"; ui_items = "Fixed Quality\0Depth/Edge Adaptive\0Frame-Time Guard\0Hybrid Adaptive\0"; ui_tooltip =
        "Local sample-budget policy for the Ray Tracing path-march\n"
        "while 'Override Adaptive Sampling' is enabled: Fixed\n"
        "Quality (the quality ladder only), Depth/Edge Adaptive\n"
        "(weights the budget by the local dust opacity: a denser\n"
        "medium earns more rays), Frame-Time Guard (ReShade's\n"
        "last-frame time scales the budget) or Hybrid Adaptive\n"
        "(combines both).\n"
        ""; > = 0;
uniform float EFX_Dust_TargetFrameTimeMs < __UNIFORM_SLIDER_FLOAT1 ui_category = "Adaptive Sampling"; ui_label = "Target Frame Time (Ms)"; ui_min = 8.0; ui_max = 50.0; ui_step = 0.5; ui_tooltip =
        "Frame budget (milliseconds) at which the frame-time guard\n"
        "starts reducing the Ray Tracing path-march budgets;\n"
        "requires the Frame-Time Guard or Hybrid Adaptive policy\n"
        "override, or the framework's policy selecting this\n"
        "effect).\n"
        ""; > = 16.7;
uniform float EFX_Dust_MinimumBudgetRatio < __UNIFORM_SLIDER_FLOAT1 ui_category = "Adaptive Sampling"; ui_label = "Minimum Sample Budget Ratio"; ui_min = 0.25; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Lower bound on the Ray Tracing path-march sample budget\n"
        "under frame-time pressure, as a ratio of the requested\n"
        "count (clamped to 0.25-1.0).\n"
        ""; > = 0.5;

// ===========================================================================
// 9. Motion Vectors (the shared Motion Vectors consumer contract; the
//    Dust Haze field, the mote lattice and the contribution history all
//    consume the vectors published by the Framework through the canonical
//    EchelonFX_Motion.fxh contract - no local re-estimation, and no local
//    override of the provider's Implementation or Quality).
//    The motion-compensated history blends the source-relative dust
//    contribution with the shared EFX_RT_TemporalHistory chain and stores
//    it through EFX_RT_TemporalStoreClamp (the Ambient Occlusion store
//    contract): the RGB payload is the clamped contribution, the frame tag
//    rides in alpha, and diagnostic / out-of-region / post-processed texels
//    are tagged negative so the next frame restarts from its own estimate.
// ===========================================================================
uniform bool EFX_Dust_OverrideMotion < ui_category = "Motion Vectors"; ui_category_toggle = 1; ui_label = "Override Motion Vectors"; ui_tooltip =
        "When enabled, the dust systems apply their local Confidence\n"
        "Threshold to the vectors published by the Framework. When\n"
        "disabled, the Framework provider's validity and confidence\n"
        "gate decides which vectors the haze field, the mote lattice\n"
        "and the contribution history accept. The shared estimator\n"
        "and its quality settings remain controlled by Framework.";  ui_category_closed = 1;> = false;
uniform float EFX_Dust_MotionConfidence < __UNIFORM_SLIDER_FLOAT1 ui_category = "Motion Vectors"; ui_label = "Confidence Threshold"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Consumer-side acceptance threshold on the published\n"
        "vectors' confidence, applied while 'Override Motion\n"
        "Vectors' is enabled. Higher values reject uncertain\n"
        "reprojections harder - fewer ghosting artifacts at the\n"
        "cost of more pixels falling back to the current-frame\n"
        "dust estimate."; > = 0.5;
uniform float EFX_Dust_HistoryWeight < __UNIFORM_SLIDER_FLOAT1 ui_category = "Motion Vectors"; ui_label = "History Weight"; ui_min = 0.0; ui_max = 0.95; ui_step = 0.05; ui_tooltip =
        "Reference blend for the previous-frame dust contribution at\n"
        "60 FPS, normalized by the current frame time and scaled by\n"
        "the shared Camera Movement Response. The reprojection is\n"
        "validated against the receiver motion and depth before any\n"
        "history is reused, which settles sub-pixel mote shimmer and\n"
        "the haze field's residual noise. Higher values stabilize the\n"
        "dust more but can trail lighting and wind changes. 0 keeps\n"
        "only the current frame."; > = 0.85;
uniform int EFX_Dust_HistoryClamp < ui_category = "Motion Vectors"; ui_label = "History Clamp"; ui_type = "combo"; ui_items = "Padded Range\0Variance Moments\0YCoCg Variance\0"; ui_tooltip =
        "Box shape of the store-time ghost clamp that confines the\n"
        "contribution entering the history (the shared store clamp;\n"
        "the same nine neighborhood fetches in all modes). Padded\n"
        "Range (default) is the classic [min, max] box widened by\n"
        "25% of its range per side."; > = 0;
uniform float EFX_Dust_AdaptiveFeedback < __UNIFORM_SLIDER_FLOAT1 ui_category = "Motion Vectors"; ui_label = "Adaptive Feedback"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Divergence-driven reduction of the history blend: when the\n"
        "history diverges from the current-frame dust estimate, the\n"
        "feedback drops toward 80% of the History Weight, so\n"
        "genuinely changing dust and lighting re-converge faster\n"
        "without lowering the stability of static areas."; > = 0.0;
uniform float EFX_Dust_MotionDecay < __UNIFORM_SLIDER_FLOAT1 ui_category = "Motion Vectors"; ui_label = "Motion Decay"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Motion-distance decay of the history blend: a reprojection\n"
        "that moves the history fetch far across the frame (256 px\n"
        "or more at full gain) receives no history, cutting smear\n"
        "trails from noisy vectors on fast pans. 0 keeps the fixed\n"
        "exponential blend."; > = 0.0;
uniform float EFX_Dust_HistorySharpening < __UNIFORM_SLIDER_FLOAT1 ui_category = "Motion Vectors"; ui_label = "History Sharpening"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Adds a zero-extra-fetch Laplacian detail boost to the\n"
        "validated four-tap history resample. Higher values restore\n"
        "local mote and haze detail but can amplify temporal noise.\n"
        "0 keeps the depth-weighted bilinear history unchanged."; > = 0.0;

// 10. Debanding & Dithering (centralized EchelonFX DD + local override)
//    Override contribution-region scoping: when Override Debanding & Dithering is
//    enabled, the processed composite is restricted to the
//    areas where volumetric dust is active (the dust presence factor). When
//    the Override setting is disabled, the global full-screen settings from
//    EchelonFX_Framework.fx apply.
// ===========================================================================
uniform bool  EFX_Dust_OverrideDD        < ui_category = "Debanding & Dithering"; ui_category_toggle = 1; ui_label = "Override Debanding & Dithering"; ui_tooltip =
        "Adds local debanding and dithering within this effect's\n"
        "active region, after the Framework's full-screen pass.\n"
        "Disabled: no local DD is applied.";  ui_category_closed = 1;> = false;
uniform int   EFX_Dust_DebandMode        < ui_category = "Debanding & Dithering"; ui_label = "Debanding System"; ui_type = "combo"; ui_items = "Off\0Standard\0Advanced\0"; ui_tooltip =
        "Per-effect counterpart of the framework's 'Debanding\n"
        "system' selector, applied to this effect's composite\n"
        "output only while 'Override Debanding & Dithering' is\n"
        "enabled. Off costs nothing; Standard runs one neighborhood\n"
        "pass at the resolved sampling quality; Advanced runs two\n"
        "passes, the second at a doubled radius.\n"
        ""; > = 0;
uniform float EFX_Dust_DebandStrength    < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Debanding Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Per-effect counterpart of the framework's 'Debanding\n"
        "strength' slider. Applies only while 'Override Debanding &\n"
        "Dithering' is enabled.\n"
        ""; > = 0.75;
uniform float EFX_Dust_DebandThreshold   < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Banding Detection Threshold"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.05; ui_tooltip =
        "Per-effect counterpart of the framework's 'Banding\n"
        "detection threshold' slider, in LSB units of the resolved\n"
        "output bit depth. Applies only while 'Override Debanding &\n"
        "Dithering' is enabled.\n"
        ""; > = 1.0;
uniform int   EFX_Dust_DebandSampling    < ui_category = "Debanding & Dithering"; ui_label = "Sampling Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip =
        "Per-effect counterpart of the framework's 'Sampling\n"
        "quality' selector for the debanding neighborhood. Global\n"
        "follows the shared quality level of the 'EchelonFX |\n"
        "Framework' effect. Applies only while 'Override Debanding\n"
        "& Dithering' is enabled.\n"
        ""; > = 4;
uniform int   EFX_Dust_DitherMode        < ui_category = "Debanding & Dithering"; ui_label = "Dithering System"; ui_type = "combo"; ui_items = "Off\0Ordered\0Blue Noise\0"; ui_tooltip =
        "Per-effect counterpart of the framework's 'Dithering\n"
        "system' selector, applied after debanding right before the\n"
        "quantizing output write. Applies only while 'Override\n"
        "Debanding & Dithering' is enabled.\n"
        ""; > = 0;
uniform float EFX_Dust_DitherStrength    < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Dithering Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Per-effect counterpart of the framework's 'Dithering\n"
        "strength' slider: 1.0 is the classic full-scale dither\n"
        "(+/- 0.5 LSB of the resolved output bit depth). Applies\n"
        "only while 'Override Debanding & Dithering' is enabled.\n"
        ""; > = 1.0;
uniform int   EFX_Dust_OutputBitDepth    < ui_category = "Debanding & Dithering"; ui_label = "Output Bit Depth"; ui_type = "combo"; ui_items = "Auto\06-bit\08-bit\010-bit\016-bit\0"; ui_tooltip =
        "Per-effect counterpart of the framework's 'Output bit\n"
        "depth' selector: Auto resolves through ReShade's runtime\n"
        "color-depth macros. Applies only while 'Override Debanding\n"
        "& Dithering' is enabled.\n"
        ""; > = 0;

// ===========================================================================
// 11. Debug (centralized EchelonFX debug routing)
//    0-5 shared contract: Normal, Split Screen A/B, Raw Effect, Absolute
//    Difference, Signed Contribution, Depth Buffer.
//    6-8 effect-specific: Dust Opacity (the combined dust amount mask from
//    both systems' independent transmittances), Scattering Radiance (the
//    combined in-scattered radiance from both systems before tint), Density
//    Field (the volumetric density noise sampled at the current cell, max
//    of both systems).
//    9-10 effect-specific subsystem diagnostics: Haze Subsystem (the haze
//    system's own opacity + radiance rendered in isolation), Mote Subsystem
//    (the mote system's own opacity + radiance rendered in isolation).
//    11 the Ray Tracing layer's collected radiance.
//    12-14 shared Debanding & Dithering diagnostics: Banding Detection,
//    Debanding Contribution, Dithering Signal (debugBase 12).
// ===========================================================================
uniform int EFX_Dust_Debug <
    ui_category = "Debug";
    ui_label = "Debug View";
    ui_type = "combo";
    ui_items = "Normal\0Split Screen A/B\0Raw Effect\0Absolute Difference\0Signed Contribution\0Depth Buffer\0Dust Opacity\0Scattering Radiance\0Density Field\0Haze Subsystem\0Mote Subsystem\0Path-Traced Light\0Banding Detection\0Debanding Contribution\0Dithering Signal\0";
    ui_tooltip =
        "Diagnostic views. 0-5 are the shared debug views (Normal,\n"
        "Split Screen A/B against the framework-captured pristine\n"
        "frame, Raw Effect, Absolute Difference, Signed\n"
        "Contribution and the Depth Buffer layer view; views 3 and\n"
        "4 fold in the blending, chromatic aberration and\n"
        "depth-range contributions). 6-11 are the dust views\n"
        "(Dust Opacity, Scattering Radiance, Density Field, Haze\n"
        "Subsystem, Mote Subsystem, Path-Traced Light) and 12-14\n"
        "the Debanding & Dithering views (Banding Detection,\n"
        "Debanding Contribution, Dithering Signal).\n"
        "";
 ui_category_closed = 1;> = 0;

// ===========================================================================
// Hidden source uniforms
// ===========================================================================
// Hidden source uniforms are declared by each effect; ReShade does not merge
// declarations between effects. The depth-availability source is retained for
// the Framework-off fallback. With Framework active, depth validity comes from
// the shared control texture.
uniform float EFX_Dust_Timer < source = "timer"; hidden = true; >;
uniform float EFX_Dust_FrameTime < source = "frametime"; hidden = true; >;
uniform int   EFX_Dust_FrameCount < source = "framecount"; hidden = true; >;
uniform bool  EFX_Dust_DepthAvailable < source = "bufready_depth"; hidden = true; >;
// ===========================================================================
// Dust mote sprite textures (the 4x4 sprite sheet for textured motes and its
// tangent-space normal companion; both share the 64x64 tile layout)
// ===========================================================================
texture EFX_Dust_MoteTex < source = "EchelonFX/EFX_DustMoteSet.png"; > { Width = 256; Height = 256; Format = RGBA8; };
sampler EFX_Dust_MoteSampler { Texture = EFX_Dust_MoteTex; MinFilter = Linear; MagFilter = Linear; AddressU = Clamp; AddressV = Clamp; };
texture EFX_Dust_MoteNormalTex < source = "EchelonFX/EFX_DustMoteNormalSet.png"; > { Width = 256; Height = 256; Format = RGBA8; };
sampler EFX_Dust_MoteNormalSampler { Texture = EFX_Dust_MoteNormalTex; MinFilter = Linear; MagFilter = Linear; AddressU = Clamp; AddressV = Clamp; };
// ===========================================================================
// Shared constants for the mote contribution, warm glint tint, per-cell
// silhouette variation and depth-anchored field advection. These values keep
// the tuned reference response while leaving the user-facing controls intact.
// ===========================================================================
static const float  EFX_DUST_MOTE_CONTRIBUTION_SCALE   = 0.5;
static const float3 EFX_DUST_GLINT_TINT                = float3(1.0, 0.95, 0.85);
static const float  EFX_DUST_GLINT_TINT_AMOUNT         = 0.3;
static const float  EFX_DUST_MOTE_SHAPE_VARIATION      = 0.55;
// Mean alpha of the sprite atlas tiles weighted by the particle's own
// falloff profile (the generator reports this value in the atlas provenance
// file). Sub-pixel sprites blend toward it so their coverage carries the
// sprite's energy without sub-pixel aliasing.
static const float  EFX_DUST_SPRITE_MEAN_COVERAGE      = 0.835;
static const float  EFX_DUST_MOTE_FIELD_ADVECTION_SCALE = 0.35;

// ===========================================================================
// Element: Haze Density
//
// The volumetric haze density at a view-space position, gated by:
//   - scene brightness (the haze glows where the scene is bright)
//   - scene luminance adaptation (dark scenes have less visible haze)
//   - atmospheric perspective (per-step depth fade: near denser, far
//     sparser)
//   - the depth-anchored haze wind offset (the noise field advects
//     through the volume)
//   - the optional light-aligned domain warp (the procedural field is
//     drawn toward the screen-space light direction; zero when the
//     Light-Shaft Structure control is off)
//
// The Dark Floor is applied after scene adaptation and atmospheric fade.
// It preserves a small haze contribution when the procedural density is low.
// ===========================================================================
float EFX_Dust_HazeDensity(float3 pos, float stepDepth, float marchDistance,
                           float brightGate, float lightResponse,
                           float sceneLumaAdapt, float atmosphericPerspective,
                           float3 windOffset, float2 lightWarp)
{
    float3 p = pos * EFX_Dust_Haze_NoiseScale + windOffset;
    p.xy += lightWarp;
    float n = EFX_VCore_FBM(p);
    float cluster = smoothstep(0.4, 0.8, n) * EFX_Dust_Haze_ClusterStrength;
    float density = n * EFX_Dust_Haze_NoiseStrength + cluster;

    // Optional broad plume columns. An anisotropic 3D domain is warped in
    // its horizontal plane so the columns bend and merge rather than reading
    // as vertical cylinders. This entire extra field is skipped at zero.
#if EFX_API_D3D9
    [flatten]
#else
    // Plume Strength is uniform; skip its warped 3D FBM field when disabled.
    [branch]
#endif
    if (EFX_Dust_Haze_PlumeStrength > 0.0)
    {
        const float2 plumeWarp = EFX_VCore_DomainWarp(
            p.xz * 0.19 + float2(p.y * 0.07, -p.y * 0.11));
        const float3 plumeDomain = float3(
            p.x * 0.19 + plumeWarp.x * 0.34,
            p.y * 0.065,
            p.z * 0.19 + plumeWarp.y * 0.34);
        const float plumeNoise = EFX_VCore_FBM(plumeDomain + float3(3.7, 11.2, 5.9));
        const float plumeMask = smoothstep(0.34, 0.73, plumeNoise);
        const float plumeDensity = plumeMask * (0.35 + 0.85 * n);
        density = lerp(density, max(density, plumeDensity),
                       saturate(EFX_Dust_Haze_PlumeStrength));
    }

    // Optional smoke billows use a lower-frequency curled domain. They modulate
    // the base/plume density with broad pockets instead of adding a second
    // independent layer of pixel-scale grain.
#if EFX_API_D3D9
    [flatten]
#else
    // Smoke Billows is uniform; skip its warped 3D FBM field when disabled.
    [branch]
#endif
    if (EFX_Dust_Haze_SmokeBillows > 0.0)
    {
        float3 billowDomain = p * 0.46 + float3(17.3, 4.1, 23.7);
        const float2 billowWarp = EFX_VCore_DomainWarp(
            billowDomain.xz + float2(billowDomain.y * 0.21, -billowDomain.y * 0.16));
        billowDomain.xz += billowWarp * 0.55;
        const float billowNoise = EFX_VCore_FBM(billowDomain);
        const float billowMask = smoothstep(0.31, 0.72, billowNoise);
        const float billowModulation = lerp(0.48, 1.62, billowMask);
        density *= lerp(1.0, billowModulation,
                        saturate(EFX_Dust_Haze_SmokeBillows));
    }

    density *= 1.0 + brightGate * lightResponse;

    // Scene luminance adaptation: dark scenes have less visible haze.
    density *= sceneLumaAdapt;

    // Atmospheric perspective: per-step depth fade — near dust is denser,
    // far dust is sparser. The fade is normalized against the march distance.
    float depthFade = EFX_VCore_AtmosphericFade(stepDepth, marchDistance, atmosphericPerspective);
    density *= depthFade;

    // Dark floor: minimum contribution so the haze never fully disappears.
    density = max(density, EFX_Dust_Haze_DarkFloor);
    return max(density, 0.0);
}

// ===========================================================================
// Mote-specific dual-lobe phase response. The available light estimate is
// screen-space luminance rather than a world-space light vector, so this is
// deliberately a bounded approximation rather than a claim of full angular
// light transport. The weaker reverse lobe preserves a backscatter cue
// missing from a single forward HG lobe without changing the isotropic case.
float EFX_Dust_MotePhaseResponse(float luminance, float response, float asymmetry)
{
    const float g = clamp(asymmetry, -0.85, 0.85);
    [flatten] if (abs(g) <= 1.0e-4)
        return response;

    const float cosTheta = clamp(luminance * 2.0 - 1.0, -1.0, 1.0);
    const float forwardPhase = EFX_VCore_HGPhase(cosTheta, g);
    const float reversePhase = EFX_VCore_HGPhase(cosTheta, -0.35 * g);
    const float dualLobePhase = lerp(reversePhase, forwardPhase, 0.82);
    // Bound the luminance-proxy phase gain so highlight pixels cannot turn
    // the approximation into extreme particle sparkles or unstable radiance.
    const float phaseScale = clamp(dualLobePhase * 0.25, 0.25, 3.0);
    return response * lerp(1.0, phaseScale, saturate(abs(g)));
}

// ===========================================================================
// Element: Mote Density (stable three-dimensional particles)
//
// Each occupied hash cell contains one persistent particle. A separate
// deterministic shape hash selects a rounded grain, flattened flake, elongated
// fiber or broad soft mote, plus its orientation, size and atlas tile. The
// distance field is genuinely three-dimensional; its low-amplitude smooth
// edge warp avoids identical procedural spheres without introducing noisy
// high-frequency grain. Scene luminance affects lighting, never occupancy,
// particle size, or the particle's volume-space silhouette.
//
// The caller passes the cell size; it rescales the lattice with the march
// reach (the near-camera cell scale) so foreground receivers march a fully
// populated field, and interpolates the Near/Far Depth Size pair across the
// march so close motes read larger than distant ones. The spawn bias is the
// caller-resolved Light-Weighted Spawn offset (exactly 0 when that control
// is off, so the default occupancy is bit-identical).
//
// The sprite atlas UV is generated from the particle's local XY footprint.
// Its alpha is sampled by the caller and multiplies density before both
// Beer-Lambert extinction and in-scattering; RGB is used as a subtle albedo.
// ===========================================================================
float EFX_Dust_MoteDensity(float3 pos, float moteSize,
                           float timeSeconds, float spawnBias,
                           out float2 moteTexUV, out float2 moteSpriteFrame)
{
    moteTexUV = 0.0;
    moteSpriteFrame = float2(1.0, 0.0);

    const float safeMoteSize = max(moteSize, 0.1);
    const float3 cell = floor(pos / safeMoteSize);
    const float3 localPos = frac(pos / safeMoteSize);
    const float3 hashPosition = cell * 17.0;
    const float cellHashX = EFX_VCore_Hash31(
        dot(hashPosition, float3(127.1, 311.7, 74.7)));

    // Particle placement is independent of local screen brightness by
    // default: the volume-stable occupancy threshold never reads the pixel
    // luminance. The opt-in Light-Weighted Spawn is the only path that lets
    // the scene light bias occupancy, and it does so through the dedicated
    // spawn-bias parameter resolved once per march step by the caller.
    // Resolve the occupancy channel first so empty cells avoid two sine hashes
    // and all subsequent particle-morphology work.
    float effectiveThreshold = saturate(EFX_Dust_Mote_Threshold) + spawnBias;
    float clusterField = 0.5;
    // Low-frequency volume clustering biases entire neighborhoods toward
    // occupancy or clear air. At zero, retain the original independent-cell
    // threshold exactly and avoid the extra FBM evaluation.
#if EFX_API_D3D9
    [flatten]
#else
    // Organic Clumping is uniform; skip the extra cell-cluster FBM when disabled.
    [branch]
#endif
    if (EFX_Dust_Mote_OrganicClumping > 0.0)
    {
        clusterField = EFX_VCore_FBM(
            cell * 0.13 + float3(7.1, 19.7, 31.3));
        const float clusterBias = (0.5 - clusterField)
                                * 0.55 * saturate(EFX_Dust_Mote_OrganicClumping);
        effectiveThreshold = saturate(effectiveThreshold + clusterBias);
    }
    [flatten] if (cellHashX < effectiveThreshold)
        return 0.0;

    // Only accepted cells need the other two channels. The scalar X hash
    // above is algebraically identical to Hash33's first channel.
    const float3 cellHash = float3(
        cellHashX,
        EFX_VCore_Hash31(dot(hashPosition, float3(269.5, 183.3, 246.1))),
        EFX_VCore_Hash31(dot(hashPosition, float3(113.5, 271.9, 124.6))));

    // Decorrelate morphology and sprite selection from lifecycle phase and
    // occupancy so neighboring cells do not share the same particle profile.
    const float3 shapeHash = EFX_VCore_Hash33(
        cell * 17.0 + float3(17.17, 31.41, 47.23));

    float lifecycleOpacity = 1.0;
    // Size Over Life: the lifecycle's companion size multiplier (1.0 when
    // the feature is off or the mote is outside its alive window).
    float moteSizeLifeFactor = 1.0;
#if EFX_API_D3D9
    [flatten]
#else
    // Lifecycle Enable is uniform; skip per-mote age/fade evaluation when disabled.
    [branch]
#endif
    if (EFX_Dust_Mote_LifecycleEnable)
    {
        lifecycleOpacity = EFX_VCore_MoteLifecycleOpacity(
            cellHash.z, timeSeconds, EFX_Dust_Mote_Lifetime,
            EFX_Dust_Mote_SpawnRate, EFX_Dust_Mote_FadeDuration);
        moteSizeLifeFactor = EFX_VCore_MoteLifecycleSizeFactor(
            cellHash.z, timeSeconds, EFX_Dust_Mote_Lifetime,
            EFX_Dust_Mote_SpawnRate, EFX_Dust_Mote_SizeOverLife);
        [flatten] if (lifecycleOpacity <= 0.0)
            return 0.0;
    }

    // Each mote follows a deterministic smooth 3D trajectory. Time is not
    // randomized per frame, so paused/static frames do not gain shimmer.
    float3 moteCenter = cellHash;
    const float wanderAmp = max(EFX_Dust_Mote_Wander, 0.0) * safeMoteSize * 0.5;
#if EFX_API_D3D9
    [flatten]
#else
    // Wander is uniform; avoid per-mote trigonometry when disabled.
    [branch]
#endif
    if (EFX_Dust_Mote_Wander > 0.0)
    {
        const float wt = timeSeconds * max(EFX_Dust_Mote_WanderSpeed, 0.0);
        const float3 phase = cellHash * 6.2831853;
        const float3 wander = wanderAmp * float3(
            sin(wt * 0.73 + phase.x) * cos(wt * 0.19 + phase.y),
            sin(wt * 0.51 + phase.y) * cos(wt * 0.27 + phase.z),
            sin(wt * 0.37 + phase.z) * cos(wt * 0.13 + phase.x));
        moteCenter += wander / safeMoteSize;
    }

    const float3 delta = localPos - moteCenter;
    const float shapeClass = floor(shapeHash.x * 4.0);
    // One-hot masks replace the varying four-way if/else chain. Particle
    // shape classes differ per occupied cell, so branchless selection avoids
    // serializing divergent lanes while retaining the exact class constants.
    const float classGe1 = step(0.5, shapeClass);
    const float classGe2 = step(1.5, shapeClass);
    const float classGe3 = step(2.5, shapeClass);
    const float class0 = 1.0 - classGe1;
    const float class1 = classGe1 - classGe2;
    const float class2 = classGe2 - classGe3;
    const float class3 = classGe3;
    float3 shapeAxis =
          float3(1.0, 0.92, 1.05) * class0
        + float3(1.18, 0.92, 0.72) * class1
        + float3(0.54, 1.42, 0.82) * class2
        + float3(1.22, 1.06, 0.92) * class3;
    const float classRadiusScale =
          0.78 * class0
        + 0.88 * class1
        + 0.78 * class2
        + 1.08 * class3;

    const float rotation = shapeHash.y * 6.2831853;
    const float rotationSin = sin(rotation);
    const float rotationCos = cos(rotation);
    const float2 rotatedDelta = float2(
        delta.x * rotationCos - delta.y * rotationSin,
        delta.x * rotationSin + delta.y * rotationCos);

    // Keep the shape variation hash-stable and smooth. Radius is clamped to
    // the cell scale so it cannot become numerically unbounded.
    shapeAxis.x *= max(
        1.0 + (shapeHash.y - 0.5) * EFX_DUST_MOTE_SHAPE_VARIATION, 0.25);
    // Use the hash linearly instead of squaring it: squaring over-populates
    // the smallest-radius tail and makes distant motes read as fine grain.
    // Linear sampling keeps the configured radius range while balancing the
    // particle population toward fuller, more legible solid bodies.
    const float sizeSample = shapeHash.z;
    const float organicRadiusBias =
        (clusterField - 0.5) * 0.10 * saturate(EFX_Dust_Mote_OrganicClumping);
    const float radiusBase = saturate(EFX_Dust_Mote_RadiusMin)
                           + sizeSample * saturate(EFX_Dust_Mote_RadiusVar)
                           + organicRadiusBias;
    // moteSizeLifeFactor is exactly 1.0 unless Size Over Life is used with
    // Enable Lifecycle, so the default radius is bit-identical.
    const float moteRadius = clamp(
        radiusBase * lerp(0.82, 1.18, shapeHash.y) * classRadiusScale * moteSizeLifeFactor,
        0.08, 0.48);

    const float3 scaledDelta = float3(
        rotatedDelta.x / max(moteRadius * shapeAxis.x, EFX_EPSILON),
        rotatedDelta.y / max(moteRadius * shapeAxis.y, EFX_EPSILON),
        delta.z / max(moteRadius * shapeAxis.z, EFX_EPSILON));
    const float distanceToSurface = length(scaledDelta);
    const float edgeWarp = 1.0 + 0.035
        * sin(scaledDelta.x * 2.4 + shapeHash.y * 6.2831853)
        * sin(scaledDelta.y * 2.1 + shapeHash.z * 6.2831853);
    const float normalizedDistance = distanceToSurface / max(edgeWarp, 0.90);
    const float particleSoftness = saturate(EFX_Dust_Mote_ParticleSoftness);
    // Softness broadens the radial transition but does not grow the particle's
    // outer radius; large motes therefore remain the same size as softness rises.
    const float softenedEdge = 1.0;
    [flatten] if (normalizedDistance >= softenedEdge)
        return 0.0;

    // Zero softness keeps the original squared falloff exactly. Positive
    // values widen and soften the rim, reducing isolated high-contrast specks.
    const float falloffStart = lerp(0.58, 0.42, particleSoftness);
    const float falloff = 1.0 - smoothstep(falloffStart, softenedEdge, normalizedDistance);
    const float density = (particleSoftness > 0.0
        ? falloff * lerp(falloff, 1.0, particleSoftness * 0.65)
        : falloff * falloff) * lifecycleOpacity;

    // Atlas UV generation is draw-uniform optional work. The solid 3D
    // particle profile does not consume these coordinates, so keep the
    // hash/tiling and inset arithmetic out of the default mote march.
#if EFX_API_D3D9
    [flatten]
#else
    [branch]
#endif
    if (EFX_Dust_Mote_UseSpriteTexture)
    {
        const float2 localUV = float2(
            rotatedDelta.x / max(moteRadius * shapeAxis.x, EFX_EPSILON),
            rotatedDelta.y / max(moteRadius * shapeAxis.y, EFX_EPSILON)) * 0.5 + 0.5;
        const float spriteSeed = frac(shapeHash.z * 0.754877666
                                     + shapeHash.y * 0.569840296
                                     + shapeHash.x * 0.438289);
        const float spriteIndex = floor(spriteSeed * 16.0);
        const float spriteRow = floor(spriteIndex * 0.25);
        const float spriteCol = spriteIndex - spriteRow * 4.0;

        // The 256x256 atlas has 64x64 tiles. Insetting by half a tile texel
        // keeps bilinear taps inside the chosen cell, avoiding adjacent-tile bleed.
        const float moteAtlasInset = 1.0 / 128.0;
        const float2 insetUV = lerp(moteAtlasInset, 1.0 - moteAtlasInset,
                                    saturate(localUV));
        moteTexUV = insetUV * 0.25 + float2(spriteCol, spriteRow) * 0.25;
        // The sprite's in-plane frame (cosine, sine of its rotation) lets the
        // caller rotate the atlas normal into view axes for relief shading.
        moteSpriteFrame = float2(rotationCos, rotationSin);
    }
    return max(density, 0.0);
}

// Screen-space light direction (shared by the sprite relief shading and the
// light-aligned haze field): the source luminance gradient across the pixel
// gives the direction toward brighter content in view axes (+x right, +y up)
// and a bounded gradient strength. Four point fetches, gathered only while a
// consumer needs them; all fetches are tex2Dlod-based (the shared
// no-implicit-derivative policy).
void EFX_Dust_LightDirection(float2 uv, out float2 lightDir, out float lightStrength)
{
    const float2 px = ReShade::PixelSize;
    const float lumaL = EFX_Luma(EFX_SampleColor(EFX_ClampUV(uv - float2(px.x, 0.0))).rgb);
    const float lumaR = EFX_Luma(EFX_SampleColor(EFX_ClampUV(uv + float2(px.x, 0.0))).rgb);
    const float lumaU = EFX_Luma(EFX_SampleColor(EFX_ClampUV(uv - float2(0.0, px.y))).rgb);
    const float lumaD = EFX_Luma(EFX_SampleColor(EFX_ClampUV(uv + float2(0.0, px.y))).rgb);
    // uv.y grows downward while the view +y axis grows upward.
    const float2 gradient = float2(lumaR - lumaL, lumaU - lumaD);
    const float gradientLength = length(gradient);
    lightDir = gradient / max(gradientLength, EFX_EPSILON);
    // A luminance swing of 1/8 across the pixel pair reads as a fully
    // directional light edge; softer gradients scale the pull down.
    lightStrength = saturate(gradientLength * 8.0);
}

// ===========================================================================
// Main pixel shader
//
// The streamlined single-pass composite: whichever elements the
// Implementation selector deploys (haze alone, motes alone, or both
// together) resolve in ONE shared march - one view-ray reconstruction, then
// per-element density evaluations, per-element lighting gates, per-element
// wind evaluations, per-element palettes and independent transmittances.
// The two elements never interfere with each other (a thick haze does NOT
// occlude the motes behind it, and a dense mote swarm does NOT dim the
// haze): each maintains its own transmittance and radiance, and the final
// composite adds both radiances to the scene additively, with each
// element's strength gating its own contribution.
//
// dustDepthOut receives the receiver depth the march resolved against (-1
// when the composite bypassed the march) and motionOut the raw Framework
// motion sample the positioning consumed (zero when no motion was fetched):
// the full-resolution layer pass reuses both for the motion-compensated
// contribution history instead of re-sampling depth and motion.
// ===========================================================================
// Resolve one aspect-correct camera projection for positioning and ray reconstruction.
// The Framework publishes a vertical FOV; the local axis selector is used
// only for Custom or when the Framework is inactive.
void EFX_Dust_CameraTangentPair(bool frameworkActive, float frameworkFov,
                            out float tanV, out float tanH)
{
    EFX_CameraProjection_TangentPair(
        frameworkActive, frameworkFov,
        EFX_Dust_FOVSource, EFX_Dust_FieldOfView,
        EFX_Dust_FieldOfViewAxis, tanV, tanH);
}

float4 EFX_Dust_CompositeCore(float4 pos, float2 uv, float4 src,
                              bool hazeOnlyEstimate, float4 coarseHazeLayer,
                              bool useReducedHaze, float receiverDepth,
                              out float4 hazeLayerOut,
                              out int debugModeOut, out int blendModeOut,
                              out float dustDepthOut, out float4 motionOut)
{
    // Haze payload is neutral until an eligible coarse estimator publishes it.
    hazeLayerOut = float4(0.0, 0.0, 0.0, 1.0);
    debugModeOut = 0;
    blendModeOut = EFX_KERNEL_BLEND_MODE;
    dustDepthOut = -1.0;
    motionOut = 0.0.xxxx;

    float4 EFX_FW0 = EFX_Kernel_Texel(0);
    float4 EFX_FW1 = EFX_Kernel_Texel(1);
    float4 EFX_FW2 = EFX_Kernel_Texel(2);
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_Dust_FrameCount);

    const EFX_DepthState depthState = EFX_Kernel_DepthState(
        EFX_Dust_OverrideDepth, EFX_Dust_DepthLayer, EFX_Dust_DepthNear, EFX_Dust_DepthFar,
        EFX_Dust_DepthCull, EFX_Dust_DepthAvailable, EFX_FWActive, EFX_FW0, EFX_FW1);
    const int   blendMode = EFX_Kernel_PickI(EFX_Dust_OverrideBlend, EFX_Dust_Blend,   EFX_FWActive, (int)EFX_FW2.x, EFX_KERNEL_BLEND_MODE);
    blendModeOut = blendMode;
    const float opacity   = EFX_Kernel_PickF(EFX_Dust_OverrideBlend, EFX_Dust_Opacity, EFX_FWActive,      EFX_FW2.y, EFX_KERNEL_OPACITY);
    const int   quality   = EFX_Kernel_Quality(EFX_Dust_Quality, EFX_FWActive, (int)EFX_FW2.z, EFX_KERNEL_QUALITY);
    const int   debugMode = EFX_Kernel_Debug(EFX_Dust_Debug, EFX_FWActive, (int)EFX_FW2.a);
    debugModeOut = debugMode;

    // Framework DD controls: texel 4 feeds the shared diagnostic preview and
    // the local override's Global sampling entry (see below); texel 5 feeds
    // the override-off preview only. Normal output already inherits the
    // Framework's full-screen DebandDither pass.
    // Texel 4 is needed for the override-off shared preview AND under the
    // override while the local Sampling Quality is Global (the resolver's
    // two-hop reads the framework's sampling tier from texel 4.w in that
    // combination, so zeroing it would silently demote the local Global
    // entry to the Performance tier). Texel 5 is never consumed under the
    // override (every texel-5 field routes to the local controls).
    const bool ddLocalGlobalSampling = EFX_Dust_OverrideDD && EFX_FWActive
        && clamp(EFX_Dust_DebandSampling, 0, EFX_QUALITY_GLOBAL) == EFX_QUALITY_GLOBAL;
    const bool ddNeeded = EFX_FWActive
        && ((!EFX_Dust_OverrideDD && (debugMode >= 12 && debugMode <= 14))
            || ddLocalGlobalSampling);
    float4 EFX_FW4 = ddNeeded ? EFX_Kernel_Texel(4) : float4(0.0, 0.0, 0.0, 0.0);
    float4 EFX_FW5 = (ddNeeded && !EFX_Dust_OverrideDD)
                   ? EFX_Kernel_Texel(5) : float4(0.0, 0.0, 0.0, 0.0);
    // Only the local grain override is consumed by this effect. Framework-
    // global grain is applied by the Framework pass, so leave the unused
    // global grain control inputs neutral rather than reading extra texels.
    float4 EFX_FW10 = 0.0.xxxx;
    float4 EFX_FW11 = 0.0.xxxx;
    const EFX_GrainState grainState = EFX_Kernel_GrainState(EFX_Dust_OverrideGrain, EFX_Dust_Grain, EFX_Dust_GrainAmount, EFX_Dust_GrainSize,
                                                            EFX_Dust_GrainAnchor, EFX_Dust_GrainShadowReach, EFX_Dust_GrainHighlightReach,
                                                            EFX_Dust_GrainDecorrelation, EFX_Dust_GrainAnimationSpeed, EFX_FWActive, EFX_FW10, EFX_FW11);
    const EFX_DebandDitherState ddState = EFX_Kernel_DebandDitherState(
        EFX_Dust_OverrideDD, EFX_Dust_DebandMode, EFX_Dust_DebandStrength, EFX_Dust_DebandThreshold,
        EFX_Dust_DebandSampling, EFX_Dust_DitherMode, EFX_Dust_DitherStrength, EFX_Dust_OutputBitDepth,
        EFX_FWActive, EFX_FW4, EFX_FW5, (int)EFX_FW2.z);
    // Ray Tracing resolution (the shared override contract): texels 7-8
    // carry the framework's global Ray Tracing switch and the shared RT
    // parameters. The Override Ray Tracing toggle routes the layer to this
    // effect's own uniforms; otherwise the framework's shared values apply
    // and the framework's global Enable Ray Tracing master switch governs
    // the layer's enable state (the override IS the enable when on).
    const bool rtControlsNeeded = !EFX_Dust_OverrideRT && EFX_FWActive;
    // FOV inheritance is independent of the Ray Tracing override: when the
    // source selector is Framework, CameraTangentPair still needs texel 7.z.
    const bool frameworkFovNeeded = EFX_FWActive && EFX_Dust_FOVSource == 0;
    float4 EFX_FW7RT = (rtControlsNeeded || frameworkFovNeeded)
        ? EFX_Kernel_Texel(7) : 0.0.xxxx;
    float4 EFX_FW8RT = rtControlsNeeded ? EFX_Kernel_Texel(8) : 0.0.xxxx;
    const EFX_RTGlobalState rtState = EFX_Kernel_RTState(EFX_Dust_OverrideRT, EFX_FWActive, EFX_FW7RT, EFX_FW8RT,
                                                         EFX_Dust_RTRayLength,
                                                         EFX_Dust_RTJitterPattern);
    // Adaptive Sampling resolution (the shared override contract): texel
    // 6.y carries the framework's global Adaptive Sampling master switch,
    // texel 6.z the global policy. Without the local override a framework
    // switch that is off resolves the policy to Fixed Quality (0); with the
    // override the local combo index maps onto the shared policy codes.
    // The policy scales the Ray Tracing path-march budget.
    const bool asControlsNeeded = !EFX_Dust_OverrideAS && EFX_FWActive;
    float4 EFX_FW6AS = asControlsNeeded ? EFX_Kernel_Texel(6) : float4(0.0, 0.0, 0.0, 0.0);
    float4 EFX_FW9AS = 0.0.xxxx;
    // The minimum-budget channel (texel 9.y) is consumed only by
    // Frame-Time Guard and Hybrid Adaptive (policy 2/3). Fixed Quality
    // returns the requested count, and Depth/Edge Adaptive uses only its
    // already-available complexity signal. This uniform-coherent gate avoids
    // a per-pixel control-texture fetch whenever the shared floor is unused.
    if (!EFX_Dust_OverrideAS && EFX_FWActive && EFX_FW6AS.y > 0.5 && EFX_FW6AS.z >= 2.0)
    {
        EFX_FW9AS = EFX_Kernel_Texel(9);
    }
    const EFX_AdaptiveSamplingState adaptiveState = EFX_Kernel_AdaptiveSamplingState(EFX_Dust_OverrideAS, EFX_Dust_SamplingPolicy, EFX_Dust_TargetFrameTimeMs, EFX_Dust_MinimumBudgetRatio, 0.0, EFX_FWActive, EFX_FW6AS, EFX_FW9AS);
    const int samplingPolicyResolved = adaptiveState.policy;

    // -------------------------------------------------------------------------
    // Element deployment: the Implementation selector deploys the haze and
    // mote elements individually or together (the single-pass composite).
    // Uniform-derived, so it resolves before any per-pixel work.
    // -------------------------------------------------------------------------
    bool enableHaze = false;
    bool enableMote = false;

    if (EFX_Dust_Implementation == 0)
    {
        // Dust Haze: the haze element alone.
        enableHaze = true;
    }
    else if (EFX_Dust_Implementation == 1)
    {
        // Dust Motes: the mote element alone.
        enableMote = true;
    }
    else
    {
        // Haze + Motes (Composite) and any hand-edited out-of-range value:
        // both elements in the single shared march.
        enableHaze = true;
        enableMote = true;
    }

    if (hazeOnlyEstimate)
    {
        enableHaze = true;
        enableMote = false;
    }

    const float hazeStrength = enableHaze ? saturate(EFX_Dust_Haze_Strength) : 0.0;
    const float moteStrength = enableMote ? saturate(EFX_Dust_Mote_Strength) : 0.0;

    // Per-element base densities with each system's own Humidity floor. The
    // floor is part of the element's density by contract (the Density tooltip
    // documents the combination): an element with Density 0 still carries its
    // Humidity floor, so zeroing Density alone does not bypass that element -
    // zero both Density and Humidity for the true neutral.
    float hazeDensity = max(EFX_Dust_Haze_Density + saturate(EFX_Dust_Haze_Humidity) * 0.10, 0.0);
    float moteDensity = max(EFX_Dust_Mote_Density + saturate(EFX_Dust_Mote_Humidity) * 0.10, 0.0);

    // Early-Bypass (single-exit form): the composite is exactly the source
    // when the depth is unusable (the dust can't run without depth) or when
    // neither element is active (no haze strength above 0 with a positive
    // density, no mote strength above 0 with a positive density). The bypass
    // skips the kernel body below through an explicit [branch] on the hoisted
    // flag: the depth fetch, the motion-vector sample, both wind evaluations,
    // the entire march, the per-element scattering sums and the composite-
    // masked path's presence/region rescaling all fold out (bit-identical fast
    // path to the source; the out-parameters keep their neutral publishes -
    // dustDepthOut stays -1 and motionOut stays unfetched). The bypass shares
    // the full path's one Debanding & Dithering stage and one debug
    // compositor: the hoisted presence is zero, so the scoped stage is a
    // no-op on normal output, while the shared previews (12-14) render on the
    // untouched source through the same stage exactly as the removed exit did
    // (ddPreview pins the scope at 1.0 in both override states). The
    // effect-specific diagnostics (6-11) keep their truthful zero readout
    // (the constant black return below), and the Depth Buffer view tints an
    // unusable depth magenta exactly as before, through the shared tail's
    // diagnostic argument.
    const bool anyActive = (hazeStrength > 0.0 && hazeDensity > 0.0) ||
                           (moteStrength > 0.0 && moteDensity > 0.0);
    const bool bypass = !depthState.usable || !anyActive;
    float4 raw = src;
    float4 finalColor = src;
    float region = 0.0;
    float dustPresence = 0.0;
    [branch] if (bypass && debugMode >= 6 && debugMode <= 11)
        return float4(0.0.xxx, 1.0);
    [branch] if (!bypass)
    {
        const float dustDepth = (receiverDepth >= 0.0) ? receiverDepth : EFX_SampleDepth(uv);
        // Published for the layer pass's motion-compensated history (the shared
        // temporal chain's relative-depth rejection reads the receiver depth).
        dustDepthOut = dustDepth;
        // Keep the density enable as a draw-uniform predicate for the
        // per-step branch hint. Reduced-layer ownership is pixel-dependent, so it
        // remains a separate guard and is folded only into the work-activity flag.
        const bool hazeConfiguredEnabled = hazeStrength > 0.0 && hazeDensity > 0.0;
        const bool hazeEvalEnabled = hazeConfiguredEnabled && !useReducedHaze;
        const bool moteEvalEnabled = moteStrength > 0.0 && moteDensity > 0.0;

        // Mote sizing controls are draw-uniform. Clamp them once per receiver
        // pixel rather than rebuilding the same bounds at every march step.
        const float moteBaseSize = max(EFX_Dust_Mote_Size, 0.1);
        // The march interpolates the original raw Near/Far values. Their clamped
        // counterparts are used only by the adaptive step-coverage estimate.
        const float moteNearSize = EFX_Dust_Mote_NearSize;
        const float moteFarSize = EFX_Dust_Mote_FarSize;
        const float moteNearSizeForBudget = max(moteNearSize, 0.25);
        const float moteFarSizeForBudget = max(moteFarSize, 0.25);

        // Reduced haze is reconstructed only by the full-resolution owner pass.
        const float lumaC = EFX_Luma(src.rgb);

        // Scene luminance adaptation (shared: both elements read the same
        // scene): dark scenes have less visible dust, bright scenes have more.
        // The adaptation uses the pixel's tone-mapped luminance so it tracks the
        // scene's actual brightness rather than a fixed threshold.
        float toneMappedLuma = EFX_VCore_ToneMappedLuma(lumaC);
        float sceneLumaAdapt = EFX_VCore_SceneLumaAdapt(toneMappedLuma, EFX_Dust_SceneLuminanceAdaptation);

        // Per-element max distance — the march uses the larger of the two so both
        // elements fit inside a single view ray. Each element's distance is gated
        // by its own activity so an inactive element does not extend the march.
        const float hazeMaxDistance = hazeConfiguredEnabled ? max(EFX_Dust_Haze_MaxDistance, 0.01) : 0.0;
        const float moteMaxDistance = moteEvalEnabled ? max(EFX_Dust_Mote_MaxDistance, 0.01) : 0.0;
        const float maxDistance = max(hazeMaxDistance, moteMaxDistance);
        const float marchDistance = min(saturate(dustDepth) * maxDistance, maxDistance);

        // Near-camera mote field scaling (the foreground fix): the mote cell
        // lattice rescales with the march reach, so every march - however short
        // its receiver - crosses a similarly populated field. Without this, near
        // receivers march a volume thinner than one hash cell (the frustum spans
        // only a few absolute units near the camera), and every sample lands in
        // the corner of the origin cell while the mote centers sit at random
        // interior points: no foreground motes at all. At full depth the scale is
        // exactly 1 (the legacy lattice, bit-identical); shorter marches compress
        // the lattice into near-camera space where foreground motes then exist.
        const float moteCellScale = marchDistance / max(maxDistance, EFX_EPSILON);

        // Positioning Mode resolution (the centralized EFX_Spatial_ contract,
        // Core/EchelonFX_RayTracingSpatial.fxh): one tangent pair for every consumer
        // (the element march's haze and mote sample positions AND the path-
        // traced layer's rays all reconstruct through the same aspect-corrected
        // pair). The Camera Field of View follows the FOV Source control (the
        // framework FOV or the custom one) independently of the Ray Tracing
        // override - one camera, one FOV per effect).
        float tanV, tanH;
        EFX_Dust_CameraTangentPair(EFX_FWActive, EFX_FW7RT.z, tanV, tanH);
        const int positionSpace = (EFX_Dust_PositionSpace >= 0 && EFX_Dust_PositionSpace <= 3) ? EFX_Dust_PositionSpace : 0;
        // Consolidated Camera Movement Response (the Volumetric Dust : Camera
        // Projection subgroup): one shared control drives both elements'
        // positioning-space movement. Each element still gates the response by
        // its own activity so an inactive element performs no per-step
        // positioning math; at response 0 the shared helpers return exact
        // neutral offsets.
        const float sharedCameraResponse = saturate(EFX_Dust_CameraResponse);
        const float hazeCameraResponse = hazeEvalEnabled
            ? sharedCameraResponse : 0.0;
        const float moteCameraResponse = moteEvalEnabled
            ? sharedCameraResponse : 0.0;
        const float maxCameraResponse = max(hazeCameraResponse, moteCameraResponse);

        // Share one depth-derived cursor surface fit across the two elements.
        // The combined Camera Movement Response also drives normal refinement.
        float3 mouseOffsetPerDepth = 0.0.xxx;
        if (maxCameraResponse > 0.0 && (positionSpace == 0 || positionSpace == 3))
            mouseOffsetPerDepth = EFX_Spatial_HybridMouseOffsetPerDepthRefined(
                tanV, tanH, maxCameraResponse);

        // Share one trusted Framework flow sample. A zero response bypasses both
        // publication checks and the per-pixel motion texture fetch. The mote
        // Movement Fade and Movement Spawn controls and the motion-compensated
        // contribution history also read the flow, so they keep the fetch alive
        // independently of the positioning-space selection. The consumer-side
        // Confidence Threshold (the Motion Vectors group) applies only while
        // Override Motion Vectors is enabled; otherwise the Framework provider's
        // own validity gate decides.
        const float motionConfidenceThreshold = EFX_Dust_OverrideMotion ? EFX_Dust_MotionConfidence : -1.0;
        const bool motionFadeActive = moteEvalEnabled && EFX_Dust_Mote_MotionFade > 0.0
            && moteCameraResponse > 0.0;
        const bool movementSpawnActive = moteEvalEnabled && EFX_Dust_Mote_MovementSpawn > 0.0;
        const bool historyChainActive = !hazeOnlyEstimate && EFX_Dust_HistoryWeight > 0.0
            && sharedCameraResponse > 0.0;
        bool motionValid = false;
        float2 motionUV = 0.0.xx;
        float motionConfidence = 0.0;
        float4 motionSample = 0.0.xxxx;
        const bool motionConsumerActive = (maxCameraResponse > 0.0
            && (positionSpace == 1 || positionSpace == 2 || positionSpace == 3)
            && (hazeEvalEnabled || moteEvalEnabled))
            || motionFadeActive || movementSpawnActive
            || (historyChainActive && (hazeEvalEnabled || moteEvalEnabled));
    #if EFX_API_D3D9
        [flatten]
    #else
        [branch]
    #endif
        if (motionConsumerActive && EFX_Motion_Published(EFX_Dust_FrameCount))
        {
            motionSample = EFX_Motion_Sample(uv);
            motionValid = EFX_Motion_IsValid(motionSample)
                && (motionConfidenceThreshold < 0.0
                    || EFX_Motion_Confidence(motionSample) >= motionConfidenceThreshold);
            motionConfidence = EFX_Motion_Confidence(motionSample);
            motionUV = motionSample.rg;
        }
        motionOut = motionSample;
        const float motionPixels = length(motionUV * float2(BUFFER_WIDTH, BUFFER_HEIGHT));
        const float2 receiverTangentMotionUV = (positionSpace == 3 && motionValid)
            ? motionUV * EFX_CameraProjection_MotionWeightedFactor(
                motionConfidence, motionPixels)
            : motionUV;

        const float timeSeconds = EFX_Dust_Timer * 0.001;
        const float atmosphericPerspective = saturate(EFX_Dust_AtmosphericPerspective);

        // Per-element depth-anchored wind evaluations (each system's own chain).
        // The wind phase is anchored to the scene depth so the motion does NOT
        // shift with the camera. The ComputeWind helper modulates the passed
        // density by its motion/gust factors; seeding it with the element's base
        // density exposes the multiplicative factor directly. An inactive
        // element skips its wind evaluation entirely (its density stays at the
        // base value the march never consumes).
        float3 hazeWindOffset = 0.0.xxx;
        float3 moteWindOffset = 0.0.xxx;
        [flatten] if (hazeEvalEnabled)
        {
            EFX_VCore_ComputeWind(EFX_Dust_Haze_WindEnable, EFX_Dust_Haze_WindBehavior,
                                  EFX_Dust_Haze_WindSpeed, EFX_Dust_Haze_WindStrength,
                                  EFX_Dust_Haze_WindTurbulence, EFX_Dust_Haze_WindGusts,
                                  dustDepth, timeSeconds,
                                  hazeDensity, hazeWindOffset);
        }
    #if EFX_API_D3D9
        [flatten]
    #else
        // Mote activation is uniform; skip wind and float evaluation when the element is inactive.
        [branch]
    #endif
        if (moteStrength > 0.0 && moteDensity > 0.0)
        {
            EFX_VCore_ComputeWind(EFX_Dust_Mote_WindEnable, EFX_Dust_Mote_WindBehavior,
                                  EFX_Dust_Mote_WindSpeed, EFX_Dust_Mote_WindStrength,
                                  EFX_Dust_Mote_WindTurbulence, EFX_Dust_Mote_WindGusts,
                                  dustDepth, timeSeconds,
                                  moteDensity, moteWindOffset);
            // Mote floating motion (the dancing flake drift on top of the
            // mote wind). Anchored to the scene depth so the float phase
            // varies with depth. The combined mote offset advects the motes'
            // cell field through the heritage advection scale below.
            EFX_VCore_MoteFloatMotion(dustDepth, timeSeconds,
                                      EFX_Dust_Mote_FloatSpeed, EFX_Dust_Mote_FloatStrength,
                                      moteWindOffset);
        }

        // Per-element dust color resolution (each system's own palette + post-
        // process chain: the chroma adaptation, the ambient environmental
        // coloration, the atmospheric tint, the luminance-preserving scattering
        // tint and the saturation). The centralized preset resolver carries the
        // palette; the Chroma preset uses the pixel's LOCAL luminance-normalized
        // light chromaticity (no neighborhood fetch, so a bright source elsewhere
        // cannot ghost into the haze or motes). The Color Adaptation path keeps
        // the shared 8-tap ring, gathered only while an element's adaptation is
        // above 0, so the neutral configuration pays nothing for it.
        // The selected implementation and each element's strength/density pair
        // determine whether its color chain can reach the output. Disabled
        // elements skip preset resolution and all optional neighborhood work.
        const bool hazeColorActive = hazeEvalEnabled;
        const bool moteColorActive = moteStrength > 0.0 && moteDensity > 0.0;
        const bool hazeUsesChromaPreset = hazeColorActive && EFX_Dust_Haze_ColorPreset == EFX_PRESET_CHROMA;
        const bool moteUsesChromaPreset = moteColorActive && EFX_Dust_Mote_ColorPreset == EFX_PRESET_CHROMA;
        const float3 dustPresetChroma = (hazeUsesChromaPreset || moteUsesChromaPreset)
            ? EFX_VCore_LocalChroma(src.rgb) : 1.0.xxx;
        const bool hazeNeedsColorAdaptation = hazeColorActive && EFX_Dust_Haze_ColorAdaptation > 0.0;
        const bool moteNeedsColorAdaptation = moteColorActive && EFX_Dust_Mote_ColorAdaptation > 0.0;
        const float3 dustEnvChroma = (hazeNeedsColorAdaptation || moteNeedsColorAdaptation)
            ? EFX_VCore_DominantChroma(uv, src.rgb) : 1.0.xxx;

        // Ambient Color Response for haze and motes reads the same source image
        // at the same radius. Gather it once and share the exact result across
        // whichever elements are active, matching Virtual Lights' per-pixel
        // environment-cache pattern.
        const bool anyAmbientColorResponse =
            (hazeColorActive && EFX_Dust_Haze_AmbientColorResponse > 0.0)
            || (moteColorActive && EFX_Dust_Mote_AmbientColorResponse > 0.0);
        float3 dustAmbientChroma = 1.0.xxx;
        float dustAmbientLuma = 0.0;
        if (anyAmbientColorResponse)
        {
            const float3 ambientEstimate = EFX_VCore_AmbientColor(uv, src.rgb, 3.0);
            dustAmbientLuma = EFX_Luma(ambientEstimate);
            dustAmbientChroma = ambientEstimate * rcp(max(dustAmbientLuma, EFX_EPSILON));
        }

        float3 hazeColor = 0.0.xxx;
        float3 moteColor = 0.0.xxx;
        if (hazeColorActive)
        {
            hazeColor = EFX_ResolveColorPreset(EFX_Dust_Haze_ColorPreset, float3(0.78, 0.72, 0.60),
                                               EFX_Dust_Haze_CustomColor, src.rgb, dustPresetChroma);
        }
        if (moteColorActive)
        {
            moteColor = EFX_ResolveColorPreset(EFX_Dust_Mote_ColorPreset, float3(0.78, 0.72, 0.60),
                                               EFX_Dust_Mote_CustomColor, src.rgb, dustPresetChroma);
        }

        // One rolled call site keeps the post-process helper body shared. Active
        // elements retain their original haze-then-mote order; an inactive
        // element contributes no color and incurs no optional color processing.
        float3 elementColor = 0.0.xxx;
        [loop]
        for (int element = 0; element < 2; ++element)
        {
            const bool isHaze = (element == 0);
            const bool elementActive = isHaze ? hazeColorActive : moteColorActive;
            [branch]
            if (elementActive)
            {
                elementColor = isHaze ? hazeColor : moteColor;
                EFX_VCore_ApplyColorPostProcess(
                    elementColor, lumaC.xxx, dustAmbientChroma, dustAmbientLuma,
                    isHaze ? EFX_Dust_Haze_Saturation : EFX_Dust_Mote_Saturation,
                    isHaze ? EFX_Dust_Haze_ColorScattering : EFX_Dust_Mote_ColorScattering,
                    isHaze ? EFX_Dust_Haze_AmbientColorResponse : EFX_Dust_Mote_AmbientColorResponse,
                    isHaze ? EFX_Dust_Haze_ColorAdaptation : EFX_Dust_Mote_ColorAdaptation,
                    dustEnvChroma,
                    isHaze ? EFX_Dust_Haze_AtmosphericTint : EFX_Dust_Mote_AtmosphericTint,
                    dustDepth);
                if (isHaze)
                    hazeColor = elementColor;
                else
                    moteColor = elementColor;
            }
        }

        // Per-element scattering/extinction coefficients and visibility
        // multipliers.
        const float hazeExtinctionCoef = max(EFX_Dust_Haze_Extinction, 0.0);
        const float hazeScatteringCoef = max(EFX_Dust_Haze_Scattering, 0.0);
        float hazeVisibility           = max(EFX_Dust_Haze_Visibility, 0.0);
        const float moteExtinctionCoef = max(EFX_Dust_Mote_Extinction, 0.0);
        const float moteScatteringCoef = max(EFX_Dust_Mote_Scattering, 0.0);
        const float moteVisibility     = max(EFX_Dust_Mote_Visibility, 0.0);

        // Quality-scaled march step count.
        int requestedSteps = (quality == 0) ? 8 : (quality == 1 ? 12 : (quality == 2 ? 16 : 20));
        int stepCount = requestedSteps;
        if (moteEvalEnabled)
        {
            // The Near/Far Depth Size pair is always active, so the smallest
            // cell any march must resolve is the far-end size on the scaled
            // lattice (the near-camera compression included).
            const float smallestDepthScale = min(moteNearSizeForBudget, moteFarSizeForBudget);
            const float smallestMoteCell = max(
                moteBaseSize * smallestDepthScale * moteCellScale, 1.0e-4);
            const float tierStepScale = lerp(0.38, 0.28,
                                             saturate((float)quality / 3.0));
            // The floor bounds the coverage step per tier: Performance marches
            // coarser than a mote cell (cheaper), Quality and Ultra finer than the
            // default's 0.75, so the tiers stay monotonic at every depth (the
            // 48-step cap bounds the far field). The floor scales with the
            // lattice so every depth keeps the same coverage-steps-per-cell
            // ratio: a foreground march resolves its compressed cells exactly
            // like the full-depth march resolves the legacy lattice.
            const float tierStepFloor = ((quality == 0) ? 1.5 : ((quality == 2) ? 0.6 : ((quality == 3) ? 0.5 : 0.75)))
                                        * moteCellScale;
            const float targetMoteStep = max(smallestMoteCell * tierStepScale, tierStepFloor);
            const int moteCoverageSteps = min(
                int(ceil(marchDistance / max(targetMoteStep, 1.0e-4))), 48);
            stepCount = max(requestedSteps, moteCoverageSteps);
        }

        // The deterministic per-pixel spatial offset below breaks regular march
        // bands. There is deliberately no frame-random temporal jitter: without a
        // validated history reprojection path it would make stationary motes shimmer.

        // ---- Independent transmittances per element (no-interference contract) ----
        // The haze and mote elements maintain fully independent transmittances:
        // neither element's extinction affects the other's radiance accumulation.
        // The combined dust amount for the composite is the product of the two
        // (1 - hazeT * moteT), which gives the screen-darkening factor without
        // one element occluding the other's in-scattered radiance.
        float hazeTransmittance = 1.0;
        float moteTransmittance = 1.0;
        float3 hazeRadiance = 0.0.xxx;
        float3 moteRadiance = 0.0.xxx;
        float densityFieldDebug = 0.0;

        // Per-element light responses are independent from particle placement.
        // Haze still uses its scene-brightness gate to shape the haze density;
        // the mote response uses brightness only to scale scattering and glints.
        // The phase response modulates (rather than dominates) each active
        // element's light response.
        float hazeBrightGate = 0.0;
        float hazeLightResponseVal = 0.0;
        float moteLightResponseVal = 0.0;
        [flatten] if (hazeEvalEnabled)
        {
            hazeBrightGate = EFX_VCore_ContrastResponse(EFX_VCore_BrightnessGate(toneMappedLuma, EFX_Dust_Haze_BrightnessThreshold), EFX_Dust_Haze_LightingContrast);
            hazeLightResponseVal = EFX_VCore_HGLightResponse(lumaC,
                EFX_VCore_LightResponseAdvanced(
                    toneMappedLuma, EFX_Dust_Haze_BrightnessThreshold,
                    EFX_Dust_Haze_LightResponse, EFX_Dust_Haze_LightingContrast,
                    EFX_Dust_Haze_LightingCurve, EFX_Dust_Haze_ContrastPivotOffset,
                    0.0, 0.0),
                EFX_Dust_Haze_Anisotropy);
        }

        // Screen-space light direction, gathered once per pixel and shared by
        // the sprite relief shading and the light-aligned haze field. Neither
        // consumer is active in the neutral configuration, so the default march
        // pays nothing for the four gradient fetches.
        const bool spriteReliefActive = moteEvalEnabled && EFX_Dust_Mote_UseSpriteTexture
            && EFX_Dust_Mote_SpriteRelief > 0.0;
        const bool lightShaftActive = hazeEvalEnabled && EFX_Dust_Haze_LightShaftStructure > 0.0;
        float2 dustLightDir = 0.0.xx;
        float dustLightStrength = 0.0;
        if (spriteReliefActive || lightShaftActive)
            EFX_Dust_LightDirection(uv, dustLightDir, dustLightStrength);
        // The sprite light sits in the screen plane toward the brighter content
        // and tilts toward the viewer, so a dome normal reads as a lit sphere
        // even under even lighting (the gradient direction is then zero).
        const float3 spriteLightVector = normalize(float3(dustLightDir * 0.8, 0.6));
        const float spriteRelief = saturate(EFX_Dust_Mote_SpriteRelief);
        // Light-aligned haze pull per unit of march depth (noise-field units).
        const float lightShaftPull = saturate(EFX_Dust_Haze_LightShaftStructure)
            * dustLightStrength * 0.75;

        // Light-Weighted Spawn (opt-in): the pixel's own mote brightness gate
        // biases the per-cell occupancy; the depth weighting (applied per step)
        // favors the near march depth where particles are legible.
        float lightSpawnBase = 0.0;
        [branch] if (moteEvalEnabled && EFX_Dust_Mote_LightWeightedSpawn > 0.0)
        {
            const float moteSpawnGate = EFX_VCore_ContrastResponse(
                EFX_VCore_BrightnessGate(toneMappedLuma, EFX_Dust_Mote_BrightnessThreshold),
                EFX_Dust_Mote_LightingContrast);
            lightSpawnBase = saturate(EFX_Dust_Mote_LightWeightedSpawn)
                * (moteSpawnGate - 0.35) * 0.4;
        }

        // Oklab distance attenuation (the Global Illumination Ray Tracing
        // attenuation ported to the haze march). The eighth-power curve stays
        // subtle at low settings and rises toward a 30x lightness divisor; the
        // divisor is neutral at control zero. The haze payload is an untinted
        // scalar until the post-march palette, so dividing its Oklab lightness
        // by d divides the linear radiance by d^3 exactly.
        const float distanceAttenuationControl = saturate(EFX_Dust_Haze_DistanceAttenuation);
        const float distanceAttenuationCoeff = 1.0 + 29.0 * pow(distanceAttenuationControl, 8.0);
    #if EFX_API_D3D9
        [flatten]
    #else
        // Mote strength is uniform; skip the phase-response math when mote lighting is inactive.
        [branch]
    #endif
        if (moteStrength > 0.0)
        {
            // The mote light response stays pure scene-light scattering: the
            // scene-luminance VISIBILITY scaling (including this term, the glints
            // and any opt-in emission) is applied once, after the march, so the
            // whole element dims coherently in dark scenes.
            moteLightResponseVal = EFX_Dust_MotePhaseResponse(lumaC,
                EFX_VCore_LightResponseAdvanced(
                    toneMappedLuma, EFX_Dust_Mote_BrightnessThreshold,
                    EFX_Dust_Mote_LightResponse, EFX_Dust_Mote_LightingContrast,
                    EFX_Dust_Mote_LightingCurve, EFX_Dust_Mote_ContrastPivotOffset,
                    0.0, 0.0),
                EFX_Dust_Mote_Anisotropy);
        }

        // The mote wind's cell-field advection (the wind offset + the floating
        // drift advect the mote hash lattice through the heritage scale, so the
        // wind and float controls genuinely move the particles through space).
        // The advection scales with the lattice: a compressed near-camera field
        // advects by the same fraction of its cells as the full-depth field.
        float3 moteAdvect = 0.0.xxx;
        [branch] if (moteEvalEnabled)
            moteAdvect = moteWindOffset * EFX_DUST_MOTE_FIELD_ADVECTION_SCALE
                       * moteCellScale;

        // Loop-invariant hoists (the Fog march's documented hoisting discipline):
        // the per-step length, the glint chain (a function of the pixel's own
        // luminance and uniforms only) and the mote emission floor are resolved
        // once before the march instead of on every accepted step.
        const float stepLen = marchDistance / float(stepCount);
        // Per-step radiance weight: the Riemann step length, normalized so the
        // 12-step Balanced tier at full march distance keeps the reference energy
        // (higher tiers evaluate more, shorter steps and sum to the same total).
        // Because stepLen / maxDistance is saturate(dustDepth) / stepCount, the
        // weight equals 12 / stepCount at full depth and scales the in-scattered
        // radiance with the march distance exactly like the extinction term, so
        // the volume stays uniform with depth.
        const float radianceStepWeight = (stepLen / max(maxDistance, EFX_EPSILON)) * 12.0;
        // The mote element normalizes its own step weight to its OWN march:
        // discrete particles each scatter a fixed amount, so a mote's brightness
        // must not depend on how deep the receiver behind it is. At full depth
        // this equals the haze weight exactly (bit-identical legacy energy);
        // shorter marches keep their foreground motes at full per-particle
        // energy while their total column still dims through the extinction.
        const float moteRadianceStepWeight = (stepLen / max(marchDistance, EFX_EPSILON)) * 12.0;
        const float moteGlint = smoothstep(EFX_Dust_Mote_GlintThreshold, EFX_Dust_Mote_GlintThreshold + 0.25, lumaC);
        const float glintBoost = 1.0 + moteGlint * EFX_Dust_Mote_GlintStrength;
        // Glints shift the neutral mote emission toward the warm-white tint as
        // the glint response increases.
        const float3 moteGlintColor = lerp(1.0.xxx, EFX_DUST_GLINT_TINT, moteGlint * EFX_DUST_GLINT_TINT_AMOUNT * saturate(EFX_Dust_Mote_GlintStrength));
        const float moteLightEmission = max(EFX_Dust_Mote_LightEmission, 0.0);

        // Camera-movement fade (the mote lifecycle's movement response, the
        // Sprite & Lifecycle group's Movement Fade control): the swarm smoothly
        // dims while the camera moves so the particles do not read as a static
        // pattern attached to the view, and returns at full strength as the
        // camera settles. Cursor movement (the shared mouse delta) and, when the
        // Framework publishes it, the per-pixel camera flow drive one motion
        // magnitude; the fade scales with the shared Camera Movement Response,
        // so a zero response bypasses the movement samplings and keeps the swarm
        // at full strength exactly.
        float moteMotionFade = 1.0;
    #if EFX_API_D3D9
        [flatten]
    #else
        // The control is uniform; skip the movement samplings when disabled.
        [branch]
    #endif
        if (motionFadeActive)
        {
            float cameraMotionPixels = length(EFX_CameraProjection_MouseDelta);
            if (motionValid)
                cameraMotionPixels = max(cameraMotionPixels, motionPixels);
            moteMotionFade = 1.0 - saturate(EFX_Dust_Mote_MotionFade) * moteCameraResponse
                * smoothstep(0.0, 32.0, cameraMotionPixels);
        }

        // A static blue-noise phase distributes residual depth-integration error
        // across pixels without introducing frame-random temporal shimmer.
        const float2 marchPixel = floor(uv / ReShade::PixelSize);
        const float marchJitter = EFX_RT_JitterEx(marchPixel, false, 1);
        [loop] for (int i = 0; i < stepCount && marchDistance > 0.0 && (hazeEvalEnabled || moteEvalEnabled); ++i)
        {
            float stepT = ((float)i + marchJitter) / float(stepCount);
            float stepDepth = stepT * marchDistance;
            // Positioning Mode (the centralized EFX_Spatial_ contract): the
            // per-element noise sample positions resolve through the shared
            // EFX_Spatial_MarchPosition component. The depth stays at
            // stepDepth for the depth-based fade in every space (the
            // positioning affects WHERE the noise field is sampled, not how
            // the depth-based responses read the ray).
            // Both elements read the shared Camera Movement Response (gated by
            // each element's activity). Inactive elements avoid all per-step
            // positioning math; at response 0 the shared helpers return exact
            // neutral offsets.
            float3 hazePos = 0.0.xxx;
            if (hazeEvalEnabled)
            {
                float3 hazeCameraOffset = 0.0.xxx;
                if (positionSpace == 0)
                    hazeCameraOffset = EFX_Spatial_ViewMouseOffset(
                        mouseOffsetPerDepth, stepDepth, hazeCameraResponse);
                else if (positionSpace == 1)
                    hazeCameraOffset = EFX_Spatial_MotionAnchorOffsetWeighted(
                        motionUV, motionValid, motionConfidence, stepDepth,
                        tanV, tanH, hazeCameraResponse);
                else if (positionSpace == 2)
                    hazeCameraOffset = EFX_Spatial_ScreenCameraOffset(
                        motionUV, motionValid, motionConfidence, marchDistance,
                        tanV, tanH, hazeCameraResponse);

                hazePos = positionSpace == 3
                    ? EFX_Spatial_HybridMarchPosition(
                        uv, stepDepth, marchDistance, dustDepth, receiverTangentMotionUV, motionValid,
                        hazeCameraResponse, mouseOffsetPerDepth, tanV, tanH)
                    : EFX_Spatial_MarchPosition(positionSpace, uv, stepDepth,
                                                marchDistance, hazeCameraOffset,
                                                tanV, tanH);
            }

            float3 motePos = 0.0.xxx;
            [branch] if (moteEvalEnabled)
            {
                float3 moteCameraOffset = 0.0.xxx;
                if (positionSpace == 0)
                    moteCameraOffset = EFX_Spatial_ViewMouseOffset(
                        mouseOffsetPerDepth, stepDepth, moteCameraResponse);
                else if (positionSpace == 1)
                    moteCameraOffset = EFX_Spatial_MotionAnchorOffsetWeighted(
                        motionUV, motionValid, motionConfidence, stepDepth,
                        tanV, tanH, moteCameraResponse);
                else if (positionSpace == 2)
                    moteCameraOffset = EFX_Spatial_ScreenCameraOffset(
                        motionUV, motionValid, motionConfidence, marchDistance,
                        tanV, tanH, moteCameraResponse);

                motePos = positionSpace == 3
                    ? EFX_Spatial_HybridMarchPosition(
                        uv, stepDepth, marchDistance, dustDepth, receiverTangentMotionUV, motionValid,
                        moteCameraResponse, mouseOffsetPerDepth, tanV, tanH) + moteAdvect
                    : EFX_Spatial_MarchPosition(positionSpace, uv, stepDepth,
                                                marchDistance, moteCameraOffset,
                                                tanV, tanH) + moteAdvect;
            }

            float hazeD = 0.0;
            float moteD = 0.0;
            float2 moteTexUV = 0.0;
            float2 moteSpriteFrame = float2(1.0, 0.0);
            float4 moteSpriteSample = float4(1.0, 1.0, 1.0, 1.0);
            const float depthRatio = EFX_VCore_DepthRatio(stepDepth, marchDistance);

            // Reuse the draw-uniform enable test while retaining a separate
            // per-pixel guard for receivers already supplied by the coarse layer.
            [branch]
            if (hazeConfiguredEnabled)
            {
                [branch]
                if (!useReducedHaze)
                {
                    // Light-Shaft Structure (opt-in): the noise domain is drawn
                    // toward the screen-space light direction, more so as the
                    // step recedes, so the field structure streaks toward
                    // illuminated regions with depth instead of sitting on the
                    // screen. Zero pull keeps the plain field bit-identical.
                    float2 hazeLightWarp = 0.0.xx;
                    [flatten] if (lightShaftActive)
                        hazeLightWarp = dustLightDir * (lightShaftPull * depthRatio);
                    hazeD = EFX_Dust_HazeDensity(hazePos, stepDepth, marchDistance,
                        hazeBrightGate, hazeLightResponseVal, sceneLumaAdapt, atmosphericPerspective,
                        hazeWindOffset, hazeLightWarp);
                }
            }

            // moteEvalEnabled is the same strength/density predicate used for
            // position generation and light-response setup; reuse it here rather
            // than repeating both comparisons on every march step.
            [branch]
            if (moteEvalEnabled)
            {
                // Mote size scales across the march — larger at the camera end,
                // smaller at the far end (the always-active Near/Far Depth Size
                // pair) — and the lattice itself compresses with the march (the
                // near-camera cell scale above), so foreground receivers sample a
                // fully populated field.
                const float moteSizeFade = lerp(moteNearSize, moteFarSize, depthRatio);
                const float effectiveMoteSize = moteBaseSize * moteSizeFade * moteCellScale;
                // Movement Spawn (opt-in): the lattice advects along the trusted
                // camera flow (direction and speed, depth-proportional like the
                // Motion-Weighted positioning), so fresh cells stream into view
                // while the camera moves. Zero spawn keeps the lattice exactly
                // camera-anchored.
                float3 moteSpawnOffset = 0.0.xxx;
                [branch] if (movementSpawnActive && motionValid)
                    moteSpawnOffset = EFX_Spatial_MotionAnchorOffset(
                        motionUV, motionValid, stepDepth, tanV, tanH,
                        EFX_Dust_Mote_MovementSpawn);
                // Light-Weighted Spawn (opt-in): the light bias fades to half
                // toward the far end of the march (the near field is legible).
                const float moteSpawnBias = lightSpawnBase * (1.0 - 0.5 * depthRatio);
                moteD = EFX_Dust_MoteDensity(motePos + moteSpawnOffset, effectiveMoteSize,
                    timeSeconds, moteSpawnBias, moteTexUV, moteSpriteFrame);
                // Atmospheric perspective thins far motes (the same density fade
                // the haze applies; 0 keeps the swarm uniform with depth).
                moteD *= EFX_VCore_AtmosphericFade(stepDepth, marchDistance, atmosphericPerspective);
                // Camera-movement fade (hoisted above): the swarm smoothly dims
                // while the camera moves; 1.0 when the control is bypassed.
                moteD *= moteMotionFade;
                // Atlas alpha is actual particle coverage, so it masks the
                // density before Beer-Lambert extinction and radiance integrate it.
                [branch] if (EFX_Dust_Mote_UseSpriteTexture && moteD > 0.0)
                {
                    moteSpriteSample = tex2Dlod(
                        EFX_Dust_MoteSampler, float4(moteTexUV, 0.0, 0.0));
                    float spriteCoverage = saturate(moteSpriteSample.a);
                    if (EFX_Dust_Mote_ParticleSoftness > 0.0)
                    {
                        // Compress low-alpha atlas texture so faint pixel-scale
                        // fragments do not survive as isolated bright speckles.
                        const float cleanSpriteCoverage = smoothstep(
                            0.08, 0.92, spriteCoverage);
                        spriteCoverage = lerp(spriteCoverage, cleanSpriteCoverage,
                            saturate(EFX_Dust_Mote_ParticleSoftness));
                    }
                    // Footprint-aware coverage: a particle whose lattice cell
                    // spans only a few pixels cannot resolve its sprite, and the
                    // point-sampled alpha aliases into grain and holes. Blend the
                    // sampled alpha toward the sprite's mean coverage as the cell
                    // shrinks, so thin faint motes keep the sprite's energy
                    // without the sub-pixel noise.
                    const float spriteCellPixels = effectiveMoteSize * float(BUFFER_HEIGHT)
                        * rcp(max(2.0 * tanV * stepDepth, EFX_EPSILON));
                    const float unresolvedSprite = 1.0 - smoothstep(1.5, 6.0, spriteCellPixels);
                    spriteCoverage = lerp(spriteCoverage, EFX_DUST_SPRITE_MEAN_COVERAGE, unresolvedSprite);
                    moteD *= spriteCoverage;
                    // Sprite Relief (opt-in): the tangent-space dome normal,
                    // rotated into view axes by the particle's sprite frame,
                    // shades the albedo against the screen-space light direction.
                    [branch] if (spriteReliefActive)
                    {
                        const float4 normalSample = tex2Dlod(
                            EFX_Dust_MoteNormalSampler, float4(moteTexUV, 0.0, 0.0));
                        float3 spriteNormal = normalSample.xyz * 2.0 - 1.0;
                        spriteNormal = normalize(float3(
                            spriteNormal.x * moteSpriteFrame.x - spriteNormal.y * moteSpriteFrame.y,
                            spriteNormal.x * moteSpriteFrame.y + spriteNormal.y * moteSpriteFrame.x,
                            spriteNormal.z));
                        spriteNormal = normalize(float3(spriteNormal.xy * spriteRelief, spriteNormal.z));
                        const float spriteShade = lerp(1.0, 0.55 + 0.9 * saturate(dot(spriteNormal, spriteLightVector)), spriteRelief);
                        moteSpriteSample.rgb *= spriteShade;
                    }
                }
            }

            // Track the density field for the Debug view (the volumetric
            // density noise sampled at the current cell). The max-of-elements
            // form keeps the diagnostic non-zero whenever either element
            // contributes at this step.
            densityFieldDebug = max(densityFieldDebug, max(hazeD, moteD));

            // Per-element contributions (density * element density * element
            // strength; the mote element additionally carries the heritage
            // contribution scale).
            const float hazeContribution = hazeD * hazeDensity * hazeStrength;
            const float moteContribution = moteD * moteDensity * EFX_DUST_MOTE_CONTRIBUTION_SCALE * moteStrength;

            // ---- Independent Beer-Lambert extinction per element ----
            // Each element's transmittance only affects its own radiance
            // accumulation. The step length is marchDistance / stepCount.

            [flatten] if (hazeContribution > 0.0)
            {
                float hazeSigma = hazeContribution * hazeExtinctionCoef;
                float hazeStepT = EFX_VCore_StepTransmittance(hazeSigma, stepLen);
                float hazeMidT = EFX_VCore_MidTransmittance(hazeTransmittance, hazeStepT);
                // Oklab distance attenuation (opt-in): the step's share of the
                // reference march depth sets the lightness divisor, so only
                // genuinely distant haze recedes regardless of the receiver.
                // At control zero the gain is exactly 1.
                float hazeDistanceGain = 1.0;
                [flatten] if (distanceAttenuationControl > 0.0)
                {
                    const float distanceT = saturate(stepDepth / max(maxDistance, EFX_EPSILON));
                    const float distanceDivisor = max(1.0,
                        distanceAttenuationCoeff * distanceT + 1.0 - distanceT);
                    hazeDistanceGain = rcp(distanceDivisor * distanceDivisor * distanceDivisor);
                }
                // Accumulate untinted in-scattered radiance here. The palette is
                // applied once after the march, so it is not squared and the
                // Scattering Radiance diagnostic continues to show pre-tint data.
                hazeRadiance += hazeMidT * (hazeLightResponseVal * hazeScatteringCoef) * hazeContribution * radianceStepWeight * hazeDistanceGain;
                hazeTransmittance *= hazeStepT;
            }

            [flatten] if (moteContribution > 0.0)
            {
                // The glint chain (moteGlint/glintBoost/moteGlintColor) is hoisted
                // above the march (loop-invariant: it depends only on the pixel's
                // luminance and uniforms).
                // Sprite RGB is a restrained albedo tint; its alpha has already
                // shaped the density and extinction before this radiance block.
                const float3 moteLightColor = moteGlintColor * moteSpriteSample.rgb;
                // Mote light emission control (hoisted above the march).
                float moteSigma = moteContribution * moteExtinctionCoef;
                float moteStepT = EFX_VCore_StepTransmittance(moteSigma, stepLen);
                float moteMidT = EFX_VCore_MidTransmittance(moteTransmittance, moteStepT);
                // Accumulate sprite-tinted scattering plus independent particle
                // self-emission. The composite applies moteColor once, while
                // moteGlintColor gives the particle light a restrained warm shift.
                // The mote weight is march-normalized (see the hoist above): each
                // particle scatters a fixed amount regardless of receiver depth.
                moteRadiance += moteMidT * moteLightColor
                    * (moteLightResponseVal * moteScatteringCoef + moteLightEmission)
                    * glintBoost * moteContribution * moteRadianceStepWeight;
                moteTransmittance *= moteStepT;
            }
        }

        [branch] if (hazeOnlyEstimate)
        {
            // Store final tinted haze radiance plus transmittance. Reapplying the
            // haze palette after reconstruction would double-tint the payload.
            hazeLayerOut = float4(
                max(hazeColor * hazeRadiance * hazeVisibility, 0.0.xxx),
                saturate(hazeTransmittance));
            return float4(0.0.xxx, src.a);
        }

        if (useReducedHaze)
        {
            hazeRadiance = max(coarseHazeLayer.rgb, 0.0.xxx);
            hazeTransmittance = saturate(coarseHazeLayer.a);
            hazeColor = 1.0.xxx;
            hazeVisibility = 1.0;
        }

        // -------------------------------------------------------------------------
        // Ray Tracing layer: the screen-space path-traced dust light. ADDITIVE
        // to the haze and mote elements (the reference PT-fog methodology:
        // jittered depth-screened rays collect the in-scattered scene light and
        // absorb it through the Beer-Lambert dust body). The estimator family
        // lives in Core/EchelonFX_RayTracingVolumetric.fxh; its ray/step budget scales
        // through the Adaptive Sampling group.
        // -------------------------------------------------------------------------
        // Combined dust amount (hoisted ahead of the Ray Tracing block: the PT
        // activity gate and the adaptive complexity probe below consume it - the
        // product of the two transmittances gives the screen-darkening factor
        // without one element occluding the other's in-scattered radiance, the
        // no-interference contract).
        const float dustAmount = saturate(1.0 - hazeTransmittance * moteTransmittance);
        const float rtLightingStrength = max(EFX_Dust_RTLightingStrength, 0.0);

        float3 ptDustLight = 0.0.xxx;
        float ptDustOcclusion = 0.0;
        // Activity gate: the collected light joins the composite only through
        // saturate(dustAmount * 2.0), so at dustAmount 0 (both transmittances
        // survived at 1.0 - the empty-medium fast path) the rays were provably
        // discarded work. The gate folds the whole block out there (the debug
        // view's PT readout renders the same truthful zero the composite would).
        if (rtState.enabled && rtState.rayLength > 0.0 && dustAmount > 0.0
            && (rtLightingStrength > 0.0 || debugMode == 11))
        {

            // Ray/step budget (the quality ladder, scaled by the resolved adaptive
            // sampling policy): rays 2/2/3/4 and steps 3/4/6/8 from Performance
            // through Ultra - bounded fetch counts comparable to the fog's
            // path-traced layer (the same shared estimator family).
            const int requestedRaysPT = (quality <= 0) ? 2 : ((quality == 1) ? 2 : ((quality == 2) ? 3 : 4));
            const int requestedStepsPT = (quality <= 0) ? 3 : ((quality == 1) ? 4 : ((quality == 2) ? 6 : 8));
            // Fixed Quality ignores the adaptive complexity scalar. Keep its
            // default at 1 and evaluate per-pixel dust opacity only for the
            // Depth/Edge Adaptive and Hybrid Adaptive policies; denser dust then
            // receives a larger ray/step budget than clear regions.
            float dustAdaptiveComplexity = 1.0;
            if (samplingPolicyResolved == 1 || samplingPolicyResolved == 3)
                dustAdaptiveComplexity = saturate(dustAmount * 2.0);
            // The frame-time guard's budget resolution: while Override Adaptive
            // Sampling is off, the FRAMEWORK's own global target and floor (its
            // Adaptive Sampling group: texel 6.w and texel 9.y) drive the guard - the
            // local sliders are inert exactly as their tooltips document. With the
            // framework inactive the shipped local defaults keep rendering
            // identical.
            const float asTargetMs   = adaptiveState.targetFrameTimeMs;
            const float asMinRatio   = adaptiveState.minimumBudgetRatio;
            const int rayBudget = EFX_AdaptiveSampleCount(requestedRaysPT, 1, samplingPolicyResolved, dustAdaptiveComplexity,
                                                          EFX_Dust_FrameTime, asTargetMs, asMinRatio);
            const int stepBudget = EFX_AdaptiveSampleCount(requestedStepsPT, 2, samplingPolicyResolved, dustAdaptiveComplexity,
                                                           EFX_Dust_FrameTime, asTargetMs, asMinRatio);
            // The stride schedule per RT implementation (the shared march
            // taxonomy; identical to the fog's path-traced layer).
            const int strideMode = (EFX_Dust_RTImplementation == 1) ? 2 : ((EFX_Dust_RTImplementation == 2) ? 1 : 0);
            const float rayReach = rtState.rayLength * ((EFX_Dust_RTImplementation == 2) ? 2.5 : 1.0);
            // Adaptive sampling enforces a positive ray budget. Convert to
            // unsigned before halving so the integer operation stays non-negative.
            const int marchRays = (EFX_Dust_RTImplementation == 2) ? max((int)((uint)rayBudget / 2u), 1) : rayBudget;
            // The optical depth each ray integrates: the combined dust body
            // density (haze + mote, the elements the layer works in tandem with)
            // over the ray's reach, shaped by the advanced March Step Length
            // control.
            const float dustOpticalDepth = (hazeDensity * hazeStrength + moteDensity * moteStrength)
                                         * rayReach * max(EFX_Dust_RTStepLength, 0.05) * 0.5;
            // The rays reconstruct through the SAME shared tangent pair the
            // element march uses above (the centralized EFX_Spatial_ contract:
            // one resolved Camera Field of View, one aspect-corrected pair for
            // every consumer - the per-block pair call was consolidated).
            const float jitterPhase = EFX_RT_JitterEx(floor(uv / ReShade::PixelSize),
                                                      rtState.temporalJitter, rtState.jitterPattern);
            // The rays' anchors: a stratified uniform distribution over the
            // advanced Gather Radius disk.
            const float gatherRadiusPx = max(EFX_Dust_RTGatherRadius, 0.0);
            const float2 pxPT = ReShade::PixelSize;
            // The RT phase-shaped implementations fold both elements'
            // anisotropies into their phase response (the shared layer
            // illuminates both systems), weighted by each deployed element's
            // strength (deployed = positive strength AND positive density) so an
            // undeployed or density-neutralized element's slider cannot steer the
            // phase.
            const float hazePhaseWeight = hazeConfiguredEnabled ? hazeStrength : 0.0;
            const float motePhaseWeight = moteEvalEnabled ? moteStrength : 0.0;
            const float rtAnisoWeight = hazePhaseWeight + motePhaseWeight;
            const float rtAnisotropy = (rtAnisoWeight > EFX_EPSILON)
                ? (hazePhaseWeight * EFX_Dust_Haze_Anisotropy + motePhaseWeight * EFX_Dust_Mote_Anisotropy) / rtAnisoWeight
                : 0.5 * (EFX_Dust_Haze_Anisotropy + EFX_Dust_Mote_Anisotropy);
            // Phase gate for the single-scatter march (implementations 0-2): the
            // same HG response the haze light receives (screen-luminance phase
            // proxy) gates its in-scatter; the path-traced and hybrid estimators
            // consume rtAnisotropy through their own phase parameter. An
            // isotropic 0 resolves the neutral 1.0 gate (bit-identical).
            const float rtPhaseGate = EFX_VCore_HGLightResponse(lumaC, 1.0, rtAnisotropy);
            float3 lightSumPT = 0.0.xxx;
            float occlSumPT = 0.0;
            [loop]
            for (int rPT = 0; rPT < marchRays; ++rPT)
            {
                float2 anchorUV;
    #if EFX_FAST_SAMPLING_AVAILABLE
                if (EFX_Dust_RTUseFAST)
                {
                    const float2 disk = EFX_FAST_UniformCircleSample(
                        floor(uv / pxPT), EFX_RT_FASTSampleIndex((float)marchRays, (float)rPT));
                    anchorUV = EFX_ClampUV(uv + disk * pxPT * gatherRadiusPx);
                }
                else
    #endif
                {
                    const float2 xiPT = EFX_RT_SampleXi(jitterPhase * 91.7, rPT);
                    const float anchorAngle = xiPT.x * 6.2831853;
                    const float anchorDist = sqrt(xiPT.y) * gatherRadiusPx;
                    anchorUV = EFX_ClampUV(
                        uv + float2(cos(anchorAngle) * pxPT.x, sin(anchorAngle) * pxPT.y) * anchorDist);
                }
                // The estimator dispatch (the shared estimator family in
                // Core/EchelonFX_RayTracingVolumetric.fxh): implementations 0-2 share
                // the single-scatter march core (they differ only in their
                // stride schedule and reach); implementation 3 runs the
                // volumetric path tracer (the bounded multiple-scattering
                // ladder, its event probability the Scattering Albedo
                // control); implementation 4 runs the hybrid estimator (the
                // march merged with the closed-form analytic single-scatter
                // integral, weighted by the Hybrid Weight control). All
                // three estimator structs carry the same
                // light/transmittance/occlusion contract, so the downstream
                // plumbing is shared across every implementation.
                [branch] if (EFX_Dust_RTImplementation == 3)
                {
                    const EFX_RT_VolumetricPT marchPT = EFX_RT_VolumetricPathTraceRay(uv, dustDepth, anchorUV,
                                                                                      stepBudget, strideMode,
                                                                                      dustOpticalDepth, jitterPhase,
                                                                                      max(EFX_Dust_RTOcclusionBias, 1.0e-4),
                                                                                      1.0.xxx, rtAnisotropy,
                                                                                      saturate(EFX_Dust_RTScatteringAlbedo),
                                                                                      EFX_Dust_RTOccludedStepExtinction);
                    lightSumPT += marchPT.light;
                    occlSumPT += marchPT.occlusion;
                }
                else if (EFX_Dust_RTImplementation == 4)
                {
                    const EFX_RT_VolumetricMarch marchHybrid = EFX_RT_HybridVolumetricRay(uv, dustDepth, anchorUV,
                                                                                          stepBudget, strideMode,
                                                                                          dustOpticalDepth, jitterPhase,
                                                                                          max(EFX_Dust_RTOcclusionBias, 1.0e-4),
                                                                                          1.0.xxx, rtAnisotropy,
                                                                                          src.rgb, saturate(EFX_Dust_RTHybridWeight),
                                                                                          tanV, tanH, EFX_Dust_RTOccludedStepExtinction);
                    lightSumPT += marchHybrid.light;
                    occlSumPT += marchHybrid.occlusion;
                }
                else
                {
                    const EFX_RT_VolumetricMarch marchPT0 = EFX_RT_VolumetricMarchRay(uv, dustDepth, anchorUV,
                                                                                      stepBudget, strideMode,
                                                                                      dustOpticalDepth, jitterPhase,
                                                                                      max(EFX_Dust_RTOcclusionBias, 1.0e-4),
                                                                                      rtPhaseGate.xxx, EFX_Dust_RTOccludedStepExtinction);
                    lightSumPT += marchPT0.light;
                    occlSumPT += marchPT0.occlusion;
                }
            }
            const float rayInvPT = rcp(max((float)marchRays, 1.0));
            ptDustLight = lightSumPT * rayInvPT;
            ptDustOcclusion = occlSumPT * rayInvPT;
            // The blocked evidence softly dims the collected radiance (the same
            // bounded form the fog's path-traced layer applies).
            ptDustLight *= 1.0 - ptDustOcclusion * 0.35;
        }
        // Per-element opacities (1 - T) — each element's screen-darkening factor.
        // (The combined dustAmount was hoisted ahead of the Ray Tracing block,
        // which consumes it for the PT activity gate and the adaptive complexity.)
        const float hazeAmount = EFX_VCore_OpacityFromTransmittance(hazeTransmittance);
        const float moteAmount = EFX_VCore_OpacityFromTransmittance(moteTransmittance);

        // Per-element scattering contributions (radiance * visibility), with the
        // opt-in multi-scatter energy compensation: each element's radiance is
        // scaled by the tapered higher-order aggregate E(tau) of its own
        // resolved optical depth (tau = -ln(transmittance)), the same octave
        // form Volumetric Fog applies - thick haze and dense mote clouds stay
        // bright and translucent instead of going dark and muddy. Extinction is
        // untouched; 0 keeps E = 1 exactly.
        float multiScatterGainHaze = 1.0;
        float multiScatterGainMote = 1.0;
        [branch] if (EFX_Dust_MultiScatter > 0.0)
        {
            const float amount = saturate(EFX_Dust_MultiScatter);
            const float tauHaze = -log2(max(hazeTransmittance, 1.0e-4)) * 0.6931471805599453;
            const float tauMote = -log2(max(moteTransmittance, 1.0e-4)) * 0.6931471805599453;
            const float octaveH1 = 1.0 - exp2(-tauHaze * 0.5 * 1.4426950408889634);
            const float octaveH2 = 1.0 - exp2(-tauHaze * 0.25 * 1.4426950408889634);
            const float octaveH3 = 1.0 - exp2(-tauHaze * (1.0 / 6.0) * 1.4426950408889634);
            multiScatterGainHaze = 1.0 + amount * (0.30 * octaveH1 + 0.12 * octaveH2 + 0.05 * octaveH3);
            const float octaveM1 = 1.0 - exp2(-tauMote * 0.5 * 1.4426950408889634);
            const float octaveM2 = 1.0 - exp2(-tauMote * 0.25 * 1.4426950408889634);
            const float octaveM3 = 1.0 - exp2(-tauMote * (1.0 / 6.0) * 1.4426950408889634);
            multiScatterGainMote = 1.0 + amount * (0.30 * octaveM1 + 0.12 * octaveM2 + 0.05 * octaveM3);
        }
        const float3 hazeScatter = max(hazeRadiance * hazeVisibility * multiScatterGainHaze, 0.0.xxx);
        // Scene-luminance visibility scaling (the mote redesign's adaptation):
        // the motes' ENTIRE additive element - scattered light, glints and any
        // opt-in emission - scales with the scene's tone-mapped brightness
        // through a squared response. Point-like particles carry no
        // self-shadowing surface, so they fade deeper into the dark than the
        // extended haze medium (whose gentler linear adaptation drives its
        // density). Geometric occupancy is untouched; 0 keeps the unadapted
        // result exactly.
        const float moteLumaAdapt = lerp(1.0, sceneLumaAdapt * sceneLumaAdapt,
                                         saturate(EFX_Dust_SceneLuminanceAdaptation));
        const float3 moteScatter = max(
            moteRadiance * moteVisibility * multiScatterGainMote * moteLumaAdapt, 0.0.xxx);
        // Combined dust result: the haze and mote radiances are added
        // additively to the scene (each element's own palette tints its own
        // radiance; the elements stay distinct through their structure). The
        // path-traced layer's collected radiance joins the additive composition,
        // gated by the combined dust amount so the light glows only where the
        // dust volume actually exists (the same local-glow contract the
        // elements' own radiances follow).
        float3 dustResult = hazeColor * hazeScatter + moteColor * moteScatter
                          + ptDustLight * rtLightingStrength * saturate(dustAmount * 2.0);

        // Element diagnostic signals.
        const float3 hazeSubsystemColor = saturate(hazeColor * hazeScatter + hazeAmount.xxx * 0.25);
        const float3 moteSubsystemColor = saturate(moteColor * moteScatter + moteAmount.xxx * 0.25);
        const float3 scatterDebug = saturate(hazeScatter + moteScatter);

        // Effect-specific diagnostic views (6-11) bypass the composite + DD stage
        // entirely and return their diagnostic signal directly (the shared
        // exemption policy; the DD debug base is 12).
        float3 diagnostic = 0.0.xxx;
        if (debugMode == 6) diagnostic = dustAmount.xxx;             // Dust Opacity (combined)
        else if (debugMode == 7) diagnostic = scatterDebug;          // Scattering Radiance (combined)
        else if (debugMode == 8) diagnostic = densityFieldDebug.xxx; // Density Field (combined)
        else if (debugMode == 9) diagnostic = hazeSubsystemColor;    // Haze Subsystem
        else if (debugMode == 10) diagnostic = moteSubsystemColor;   // Mote Subsystem
        else if (debugMode == 11) diagnostic = ptDustLight;          // Path-Traced Light
        [branch] if (debugMode >= 6 && debugMode <= 11)
            return float4(diagnostic, 1.0);

        // Apply extinction to the source once, then add the haze/mote and
        // path-traced radiance. Each element's Strength already scales its
        // extinction and radiance inside the march, so the composite adds the
        // evaluated volume directly (a second blend here squared the response).
        float3 rawDust = dustResult + src.rgb * (1.0 - dustAmount);
        raw = float4(rawDust, src.a);
        region = EFX_Kernel_DepthGateD(dustDepth, depthState, 1.0);
        // Presence scaling: every artistic blend mode - the local Override's or
        // a Framework-published one - is restricted to the areas where dust is
        // active (the dust presence factor); Normal mode uses the depth region.
        dustPresence = saturate(dustAmount * 4.0);
        // Keep opacity independent from dust presence. The raw layer already
        // contains extinction; artistic blend modes fold presence into the region
        // so untouched source pixels are not blended with themselves. Normal mode
        // needs only the depth region because its raw layer is the source at zero
        // density.
        float effectiveOpacity = opacity;
        float effectiveRegion = (blendMode != 0) ? region * dustPresence : region;
        // Artistic blend modes already carry dust presence in the region;
        // Normal mode uses a depth-only region, so its grain delta is scaled here.
        const float grainPresence = (blendMode != 0) ? 1.0 : dustPresence;
        float3 grainDelta = EFX_Kernel_FilmGrainDelta(EFX_Dust_OverrideGrain, grainState, pos.xy, raw.rgb, grainPresence, EFX_Dust_Timer * 0.001, debugMode);
        finalColor = EFX_CompositeMasked(src, raw, blendMode, effectiveOpacity, effectiveRegion, grainDelta);
    }

    // Shared Debanding & Dithering stage, single-site form (the Reconstruction
    // family's contract, now suite-wide): one scoped call covers every override
    // state. Override ON blends the local systems only into this effect's active
    // contribution region (the resolved scope; the scoped kernel returns the
    // composite before any sampler work at scope 0). The shared diagnostic views
    // render their on-demand preview at full scope in both override states
    // (ddPreview pins the scope at 1.0). Override OFF normal output passes
    // through untouched (scope exactly 0) and inherits the Framework's
    // full-screen DebandDither pass, which has already covered the frame exactly
    // once before any EchelonFX effect runs - the global settings are never
    // applied a second time.
    const bool ddPreview = (debugMode >= 12 && debugMode <= 14);
    const float ddScope = ddPreview ? 1.0 : (EFX_Dust_OverrideDD ? saturate(region * dustPresence) : 0.0);
    finalColor = EFX_Kernel_DebandDitherScoped(finalColor, uv, pos.xy, ddState, debugMode, 12, ddScope);
    // Override OFF, normal output: inherits the framework's full-screen
    // debanding & dithering application (no per-effect re-application).
    return EFX_DebugOutput(src, raw, finalColor, debugMode,
                           (bypass && !depthState.usable) ? float3(1.0, 0.0, 1.0) : 0.0.xxx, uv, EFX_FWActive,
                           depthState.layer, depthState.nearBound, depthState.farBound,
                           depthState.cull, depthState.usable);
}

// ===========================================================================
// Technique
// ===========================================================================

// ---------------------------------------------------------------------------
// Reduced-resolution Dust Haze estimator and representative-depth guides.
// ---------------------------------------------------------------------------
int EFX_Dust_ResolvedResolution()
{
    int result = EFX_Kernel_Resolution(EFX_Dust_Resolution, false, 0);
    if (EFX_Dust_Resolution == EFX_KERNEL_RESOLUTION_GLOBAL)
    {
        const float4 fw0 = EFX_Kernel_Texel(0);
        const bool frameworkActive = EFX_Kernel_FrameworkActive(fw0, EFX_Dust_FrameCount);
        const int frameworkResolution = frameworkActive
            ? (int)EFX_Kernel_Texel(8).y : 0;
        result = EFX_Kernel_Resolution(EFX_Dust_Resolution, frameworkActive, frameworkResolution);
    }
    return result;
}
bool EFX_Dust_CoarseHazeAllowed()
{
    const float4 fw0 = EFX_Kernel_Texel(0);
    const float4 fw1 = EFX_Kernel_Texel(1);
    const float4 fw2 = EFX_Kernel_Texel(2);
    const bool frameworkActive = EFX_Kernel_FrameworkActive(fw0, EFX_Dust_FrameCount);
    const EFX_DepthState depthState = EFX_Kernel_DepthState(
        EFX_Dust_OverrideDepth, EFX_Dust_DepthLayer, EFX_Dust_DepthNear,
        EFX_Dust_DepthFar, EFX_Dust_DepthCull, EFX_Dust_DepthAvailable,
        frameworkActive, fw0, fw1);
    bool allowed = false;
    if (depthState.usable)
    {
        const int debugMode = EFX_Kernel_Debug(EFX_Dust_Debug, frameworkActive, (int)fw2.a);
        const int blendMode = EFX_Kernel_PickI(
            EFX_Dust_OverrideBlend, EFX_Dust_Blend, frameworkActive,
            (int)fw2.x, EFX_KERNEL_BLEND_MODE);
        const float hazeDensity = max(
            EFX_Dust_Haze_Density + saturate(EFX_Dust_Haze_Humidity) * 0.10, 0.0);
        allowed = EFX_Dust_Implementation != 1
            && saturate(EFX_Dust_Haze_Strength) > 0.0
            && hazeDensity > 0.0
            && debugMode == 0 && blendMode == EFX_KERNEL_BLEND_MODE;
    }
    return allowed;
}

float4 EFX_Dust_BuildDepthGuideHalf(float4 pos, float2 uv)
{
    const float2 px = ReShade::PixelSize;
    const int2 sourceBase = (int2)pos.xy * 2;
    float minimumDepth = 1.0;
    float maximumDepth = 0.0;
    float2 representativeOffset = 0.0.xx;
    [unroll] for (int y = 0; y < 2; ++y)
    {
        [unroll] for (int x = 0; x < 2; ++x)
        {
            const int2 sourcePixel = min(sourceBase + int2(x, y),
                int2(BUFFER_WIDTH - 1, BUFFER_HEIGHT - 1));
            const float2 sampleUV = EFX_ClampUV((float2(sourcePixel) + 0.5) * px);
            const float depth = EFX_SampleDepth(sampleUV);
            maximumDepth = max(maximumDepth, depth);
            if (depth < minimumDepth)
            {
                minimumDepth = depth;
                representativeOffset = (sampleUV - uv) / px;
            }
        }
    }
    return float4(minimumDepth, representativeOffset,
                  max(maximumDepth - minimumDepth, 0.0));
}

float4 EFX_Dust_BuildDepthGuideQuarter(float4 pos, float2 uv)
{
    const float2 px = ReShade::PixelSize;
    const int2 sourceBase = (int2)pos.xy * 4;
    float minimumDepth = 1.0;
    float maximumDepth = 0.0;
    float2 representativeOffset = 0.0.xx;
    // Keep the 16-tap quarter-resolution depth reduction as a rolled loop
    // to reduce generated shader size across Dust permutations.
    [loop] for (int y = 0; y < 4; ++y)
    {
        [loop] for (int x = 0; x < 4; ++x)
        {
            const int2 sourcePixel = min(sourceBase + int2(x, y),
                int2(BUFFER_WIDTH - 1, BUFFER_HEIGHT - 1));
            const float2 sampleUV = EFX_ClampUV((float2(sourcePixel) + 0.5) * px);
            const float depth = EFX_SampleDepth(sampleUV);
            maximumDepth = max(maximumDepth, depth);
            if (depth < minimumDepth)
            {
                minimumDepth = depth;
                representativeOffset = (sampleUV - uv) / px;
            }
        }
    }
    return float4(minimumDepth, representativeOffset,
                  max(maximumDepth - minimumDepth, 0.0));
}

void EFX_Dust_EstimateHalfPS(float4 pos : SV_Position, float2 uv : TEXCOORD,
                              out float4 guideOut : SV_Target0,
                              out float4 hazeOut : SV_Target1)
{
    // Resolution is a draw-uniform. Return before evaluating coarse eligibility
    // so the unused Half estimator does not read Framework/depth controls
    // across its entire target while Full or Quarter is selected.
    if (EFX_Dust_ResolvedResolution() != EFX_KERNEL_RESOLUTION_HALF)
    {
        guideOut = float4(1.0, 0.0, 0.0, 1.0);
        hazeOut = float4(0.0, 0.0, 0.0, 1.0);
        return;
    }
    if (!EFX_Dust_CoarseHazeAllowed())
    {
        guideOut = float4(1.0, 0.0, 0.0, 1.0);
        hazeOut = float4(0.0, 0.0, 0.0, 1.0);
        return;
    }
    guideOut = EFX_Dust_BuildDepthGuideHalf(pos, uv);
    const float2 sampleUV = EFX_ClampUV(uv + guideOut.gb * ReShade::PixelSize);
    const float4 samplePos = float4(sampleUV / ReShade::PixelSize, pos.zw);
    const float4 source = EFX_SampleColor(sampleUV);
    float4 hazeLayer;
    int ignoredDebugMode, ignoredBlendMode;
    float ignoredDustDepth;
    float4 ignoredMotion;
    EFX_Dust_CompositeCore(samplePos, sampleUV, source, true, float4(0.0, 0.0, 0.0, 1.0), false, guideOut.r, hazeLayer, ignoredDebugMode, ignoredBlendMode, ignoredDustDepth, ignoredMotion);
    hazeOut = hazeLayer;
}

void EFX_Dust_EstimateQuarterPS(float4 pos : SV_Position, float2 uv : TEXCOORD,
                                out float4 guideOut : SV_Target0,
                                out float4 hazeOut : SV_Target1)
{
    // As above, keep the unused Quarter target on a cheap uniform mismatch path.
    if (EFX_Dust_ResolvedResolution() != EFX_KERNEL_RESOLUTION_QUARTER)
    {
        guideOut = float4(1.0, 0.0, 0.0, 1.0);
        hazeOut = float4(0.0, 0.0, 0.0, 1.0);
        return;
    }
    if (!EFX_Dust_CoarseHazeAllowed())
    {
        guideOut = float4(1.0, 0.0, 0.0, 1.0);
        hazeOut = float4(0.0, 0.0, 0.0, 1.0);
        return;
    }
    guideOut = EFX_Dust_BuildDepthGuideQuarter(pos, uv);
    const float2 sampleUV = EFX_ClampUV(uv + guideOut.gb * ReShade::PixelSize);
    const float4 samplePos = float4(sampleUV / ReShade::PixelSize, pos.zw);
    const float4 source = EFX_SampleColor(sampleUV);
    float4 hazeLayer;
    int ignoredDebugMode, ignoredBlendMode;
    float ignoredDustDepth;
    float4 ignoredMotion;
    EFX_Dust_CompositeCore(samplePos, sampleUV, source, true, float4(0.0, 0.0, 0.0, 1.0), false, guideOut.r, hazeLayer, ignoredDebugMode, ignoredBlendMode, ignoredDustDepth, ignoredMotion);
    hazeOut = hazeLayer;
}

float4 EFX_Dust_USRRLayerPS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    // The final composite always consumes Current.rgb, even when the
    // Framework control block is absent. Keep building the current-frame
    // contribution from the Kernel's local fallback settings; the alpha
    // channel below only marks it eligible for Framework reservoir reuse.
    const float4 fw0 = EFX_Kernel_Texel(0);
    const bool frameworkActive = EFX_Kernel_FrameworkActive(fw0, EFX_Dust_FrameCount);
    const float4 source = EFX_SampleColor(uv);
    // Coarse texture reads are owned by this full-resolution pass.
    float4 coarseHazeLayer = float4(0.0, 0.0, 0.0, 1.0);
    bool useReducedHaze = false;
    float receiverDepth = -1.0;
    const int resolution = EFX_Dust_ResolvedResolution();
    if ((resolution == EFX_KERNEL_RESOLUTION_HALF
         || resolution == EFX_KERNEL_RESOLUTION_QUARTER)
        && EFX_Dust_CoarseHazeAllowed())
    {
        receiverDepth = EFX_SampleDepth(uv);
        if (resolution == EFX_KERNEL_RESOLUTION_HALF)
        {
            const float2 coarseTexel = rcp(float2(
                (BUFFER_WIDTH + 1) / 2, (BUFFER_HEIGHT + 1) / 2));
            coarseHazeLayer = EFX_BilateralUpsampleRGBA(
                uv, receiverDepth, EFX_Dust_HalfHazeLayerPoint,
                EFX_Dust_HalfDepthGuidePoint, coarseTexel, 0.02);
        }
        else
        {
            const float2 coarseTexel = rcp(float2(
                (BUFFER_WIDTH + 3) / 4, (BUFFER_HEIGHT + 3) / 4));
            coarseHazeLayer = EFX_BilateralUpsampleRGBA(
                uv, receiverDepth, EFX_Dust_QuarterHazeLayerPoint,
                EFX_Dust_QuarterDepthGuidePoint, coarseTexel, 0.02);
        }
        useReducedHaze = coarseHazeLayer.a >= 0.0;
    }
    float4 hazeLayer;
    int debugMode = 0;
    int blendMode = EFX_KERNEL_BLEND_MODE;
    float dustDepth = -1.0;
    float4 motionSample = 0.0.xxxx;
    const float4 finalEffect = EFX_Dust_CompositeCore(
        pos, uv, source, false, coarseHazeLayer, useReducedHaze,
        receiverDepth, hazeLayer, debugMode, blendMode, dustDepth, motionSample);
    float3 contribution = finalEffect.rgb - source.rgb;
    const bool localGrainActive = EFX_Dust_OverrideGrain && EFX_Dust_Grain > 0 && EFX_Dust_GrainAmount > 0.0;
    const bool localDDActive = EFX_Dust_OverrideDD && ((EFX_Dust_DebandMode > 0 && EFX_Dust_DebandStrength > 0.0) || (EFX_Dust_DitherMode > 0 && EFX_Dust_DitherStrength > 0.0));
    const bool localPostProcess = localGrainActive || localDDActive;
    // Motion-compensated temporal history (the shared Motion Vectors consumer
    // contract, the Ambient Occlusion temporal chain): the source-relative
    // contribution is reprojected through the published motion vector,
    // validated against the receiver depth and the previous frame tag, and
    // blended with the frame-time-normalized History Weight scaled by the
    // shared Camera Movement Response. The chain runs only for a resolved
    // Normal composite that actually marched (the core publishes -1 when it
    // bypassed), never for diagnostic views or source-dependent local post-
    // processing. Without published motion the shared helper rejects the
    // history and the contribution stays bit-identical to the current frame.
    [branch]
    if (EFX_Dust_HistoryWeight > 0.0 && EFX_Dust_CameraResponse > 0.0
        && dustDepth >= 0.0 && debugMode == 0 && blendMode == 0 && !localPostProcess)
    {
        const float cameraHistoryWeight = EFX_TimeNormalizedHistoryWeight(
            EFX_Dust_HistoryWeight, EFX_Dust_FrameTime) * saturate(EFX_Dust_CameraResponse);
        const float confidenceThreshold = EFX_Dust_OverrideMotion ? EFX_Dust_MotionConfidence : -1.0;
        const float4 history = EFX_RT_TemporalHistory(
            uv, dustDepth, EFX_Dust_HistoryPoint, motionSample, (float)EFX_Dust_FrameCount,
            confidenceThreshold, false, false, contribution, cameraHistoryWeight,
            EFX_Dust_AdaptiveFeedback, EFX_Dust_MotionDecay, EFX_Dust_HistorySharpening);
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

// Motion-compensated contribution history store (the Ambient Occlusion store
// contract): the layer's blended contribution enters the persistent history
// through the shared store clamp, and every frame overwrites the surface.
// The frame tag rides in alpha. Diagnostic views, non-Normal blends, local
// post-processing, bypassed marches and empty (zero-contribution) texels are
// tagged negative: a negative tag can never match the expected previous-frame
// tag, so the next frame restarts from its own estimate instead of blending
// a payload that was never a plain dust contribution.
float4 EFX_Dust_HistoryStorePS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    const float tag = EFX_FrameTag(EFX_Dust_FrameCount);
    const float4 fw0 = EFX_Kernel_Texel(0);
    const bool frameworkActive = EFX_Kernel_FrameworkActive(fw0, EFX_Dust_FrameCount);
    const float4 fw2 = EFX_Kernel_Texel(2);
    // The same debug/blend resolvers the layer pass ran (no screenshot guard
    // on either side), so the tag decision matches the blend decision that
    // produced the payload exactly.
    const int debugMode = EFX_Kernel_Debug(EFX_Dust_Debug, frameworkActive, (int)fw2.a);
    const int blendMode = EFX_Kernel_PickI(EFX_Dust_OverrideBlend, EFX_Dust_Blend,
        frameworkActive, (int)fw2.x, EFX_KERNEL_BLEND_MODE);
    const bool localGrainActive = EFX_Dust_OverrideGrain && EFX_Dust_Grain > 0 && EFX_Dust_GrainAmount > 0.0;
    const bool localDDActive = EFX_Dust_OverrideDD && ((EFX_Dust_DebandMode > 0 && EFX_Dust_DebandStrength > 0.0) || (EFX_Dust_DitherMode > 0 && EFX_Dust_DitherStrength > 0.0));
    const float4 current = tex2Dlod(EFX_USRR_CurrentPoint, float4(EFX_ClampUV(uv), 0.0, 0.0));
    const bool plainContribution = debugMode == 0 && blendMode == 0
        && !localGrainActive && !localDDActive
        && dot(current.rgb, current.rgb) > 1.0e-10;
    // The store clamp shapes only payload a later frame can consume (History
    // Weight above zero, a live Camera Movement Response and a published
    // motion provider - without a provider the shared chain rejects every
    // history before its first fetch); otherwise the contribution is stored
    // verbatim, exactly as the shared chain's neutral bypass requires.
    const bool historyChainActive = EFX_Dust_HistoryWeight > 0.0 && EFX_Dust_CameraResponse > 0.0
        && EFX_Motion_Published(EFX_Dust_FrameCount);
    float3 storedPayload = current.rgb;
    [branch] if (historyChainActive && plainContribution)
        storedPayload = EFX_RT_TemporalStoreClamp(current.rgb, uv, EFX_USRR_CurrentPoint, EFX_Dust_HistoryClamp);
    return float4(storedPayload, plainContribution ? tag : -(tag + 1.0));
}

void EFX_Dust_USRRResolvePS(float4 pos : SV_Position, float2 uv : TEXCOORD,
                            out float4 reservoirState : SV_Target0,
                            out float weightSum : SV_Target1)
{
    const float4 fw0 = EFX_Kernel_Texel(0);
    const bool frameworkActive = EFX_Kernel_FrameworkActive(fw0, EFX_Dust_FrameCount);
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
    // Consolidated Camera Movement Response (shared by both elements).
    const float maxCameraResponse = saturate(EFX_Dust_CameraResponse);
    if (settings0.y > 0.0 && maxCameraResponse > 0.0)
    {
        motionPublished = EFX_Motion_Published(EFX_Dust_FrameCount);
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
        previousReservoir = tex2Dlod(EFX_Dust_USRR_HistoryPoint, float4(previousUV, 0.0, 0.0));
        previousMeta = tex2Dlod(EFX_Dust_USRR_HistoryMetaPoint, float4(previousUV, 0.0, 0.0));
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
        current, uv, EFX_Dust_FrameCount, centerDepth, 0.0.xxx,
        previousReservoir, previousMeta, 0.0.xxx, motion, motionPublished,
        leftSample, leftDepth, 0.0.xxx, rightSample, rightDepth, 0.0.xxx,
        upSample, upDepth, 0.0.xxx, downSample, downDepth, 0.0.xxx,
        settings0, settings1, false, true, weightSum);
}

float4 EFX_Dust_USRRCompositePS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    const float4 source = EFX_SampleColor(uv);
    const float4 current = tex2Dlod(EFX_USRR_CurrentPoint, float4(EFX_ClampUV(uv), 0.0, 0.0));
    float3 contribution = current.rgb;
    const float4 fw0 = EFX_Kernel_Texel(0);
    const bool frameworkActive = EFX_Kernel_FrameworkActive(fw0, EFX_Dust_FrameCount);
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

void EFX_Dust_USRRStorePS(float4 pos : SV_Position, float2 uv : TEXCOORD,
                          out float4 historyOut : SV_Target0,
                          out float4 metaOut : SV_Target1)
{
    const float tag = EFX_FrameTag(EFX_Dust_FrameCount);
    const float epoch = EFX_FrameEpoch(EFX_Dust_FrameCount);
    const float invalidTag = -(tag + 1.0);
    const float4 fw0 = EFX_Kernel_Texel(0);
    const bool frameworkActive = EFX_Kernel_FrameworkActive(fw0, EFX_Dust_FrameCount);
    const float4 settings0 = frameworkActive ? EFX_Kernel_Texel(13) : 0.0.xxxx;

    // Every frame must overwrite persistent history, including bypass frames,
    // so stale reservoirs cannot become valid after the Framework is re-enabled.
    // No temporal consumer exists while temporal reuse is disabled. Clear
    // history before dependent texture reads so re-enabling cannot revive it.
    if (EFX_Dust_FrameCount <= 0 || !frameworkActive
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

technique EchelonFX_VolumetricDust <
    enabled = false;
    ui_label = "EchelonFX | Volumetric Dust";
    ui_tooltip =
        "****************************************************************\n"
        "*                                                              *\n"
        "*                 EchelonFX | Volumetric Dust                  *\n"
        "*                                                              *\n"
        "****************************************************************\n"
        "\n"
        "Description:\n"
        "Renders depth-aware dust haze and animated motes, with\n"
        "optional scene-light scattering.\n"
        "\n"
        "Implementations:\n"
        "1. Dust Haze: Renders a continuous dust-density field along\n"
        "   the view ray.\n"
        "\n"
        "2. Dust Motes: Renders animated particle-like motes with\n"
        "   separate motion and lifecycle controls.\n"
        "\n"
        "3. Haze + Motes (Composite): Combines haze and motes in one\n"
        "   shared volume march.\n"
        "\n"
        "4. Screen-Space Path March (Ray Tracing): Traces lighting\n"
        "   paths using visible screen-space depth and color.\n"
        "\n"
        "5. Exponential-Stride Path March (Ray Tracing): Increases\n"
        "   ray-step spacing exponentially to extend the path.\n"
        "\n"
        "6. Long-Range Scatter Rays (Ray Tracing): Samples longer\n"
        "   visibility paths for distant scattering.\n"
        "\n"
        "7. Hybrid Screen-Space + Volumetric (Ray Tracing): Combines\n"
        "   screen-space hit checks with volumetric sampling.\n"
        "\n"
        "8. Volumetric Path Tracing (Ray Tracing): Estimates in-volume\n"
        "   lighting by sampling along volumetric paths.\n"
        "\n"
        "Usage:\n"
        "Requires usable game depth. Ray-traced lighting is selected\n"
        "separately in the Ray Tracing group and uses the Framework\n"
        "ray-tracing controls.\n"
        "\n"
        "****************************************************************";
    ui_category_order = "Volumetric Dust\0Dust Haze\0Dust Mote\0Blending\0Film Grain\0Depth Buffer\0Ray Tracing\0Adaptive Sampling\0Motion Vectors\0Debanding & Dithering\0Debug\0";
>
{
    pass DustEstimateHalf
    {
        VertexShader = PostProcessVS;
        PixelShader = EFX_Dust_EstimateHalfPS;
        RenderTarget0 = EFX_Dust_HalfDepthGuide;
        RenderTarget1 = EFX_Dust_HalfHazeLayer;
    }
    pass DustEstimateQuarter
    {
        VertexShader = PostProcessVS;
        PixelShader = EFX_Dust_EstimateQuarterPS;
        RenderTarget0 = EFX_Dust_QuarterDepthGuide;
        RenderTarget1 = EFX_Dust_QuarterHazeLayer;
    }
    pass DustUSRRLayer { VertexShader = PostProcessVS; PixelShader = EFX_Dust_USRRLayerPS; RenderTarget = EchelonFX_USRR_Current; }

    pass DustUSRRResolve
    {
        VertexShader = PostProcessVS;
        PixelShader = EFX_Dust_USRRResolvePS;
        RenderTarget0 = EchelonFX_USRR_Resolved;
        RenderTarget1 = EchelonFX_USRR_Weights;
    }
    pass DustUSRRComposite { VertexShader = PostProcessVS; PixelShader = EFX_Dust_USRRCompositePS; }
    pass DustUSRRStore
    {
        VertexShader = PostProcessVS;
        PixelShader = EFX_Dust_USRRStorePS;
        RenderTarget0 = EchelonFX_Dust_USRR_History;
        RenderTarget1 = EchelonFX_Dust_USRR_HistoryMeta;
    }
    pass DustHistoryStore { VertexShader = PostProcessVS; PixelShader = EFX_Dust_HistoryStorePS; RenderTarget = EchelonFX_Dust_History; }

}

