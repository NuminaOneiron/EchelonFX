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

EchelonFX | Global Illumination

Adds screen-space indirect lighting with optional stochastic ray tracing.

===============================================================================*/

#include "../Core/EchelonFX_Kernel.fxh"
#include "../Core/EchelonFX_RayTracingState.fxh"
#include "../Core/EchelonFX_AdaptiveSampling.fxh"
#include "../Core/EchelonFX_Compositing.fxh"
#include "../Core/EchelonFX_FilmGrain.fxh"

#include "../Core/EchelonFX_RayTracing.fxh"
#include "../Core/EchelonFX_RayTracingAOBus.fxh"
#include "../Core/EchelonFX_RayTracingSceneBus.fxh"
#include "../Core/EchelonFX_RayTracingOklab.fxh"
#include "../Core/EchelonFX_RayTracingGI.fxh"
#include "../Core/EchelonFX_RayTracingEstimators.fxh"
#include "../Core/EchelonFX_RayTracingSpecular.fxh"
#include "../Core/EchelonFX_RayTracingTemporal.fxh"
#include "../Core/EchelonFX_RayTracingSpatialFilter.fxh"
#include "../Core/EchelonFX_RadianceReservoir.fxh"

texture2D EchelonFX_SSGI_USRR_HistoryNormal < pooled = false; >
{
    Width = BUFFER_WIDTH;
    Height = BUFFER_HEIGHT;
    Format = RG16F;
};
sampler2D EFX_SSGI_USRR_HistoryNormalPoint
{
    Texture = EchelonFX_SSGI_USRR_HistoryNormal;
    AddressU = CLAMP; AddressV = CLAMP;
    MagFilter = POINT; MinFilter = POINT;
};


// ---------------------------------------------------------------------------
// Temporal accumulation storage. EFX_SSGI_Temporal is the per-frame handoff
// between estimate and composite (RGB = indirect radiance, A = region factor).
// EFX_SSGI_History stores frame-tagged radiance for stochastic ray-traced
// temporal implementations. EFX_SSGI_GatherHistory is an isolated,
// motion-reprojected radiance history for deterministic gather modes. The
// deterministic gather computes its projected footprint from a fixed, edge-aware
// spatial blend of current-frame receiver depth. These resources are never
// pooled.
// ---------------------------------------------------------------------------
texture2D EFX_SSGI_Temporal < pooled = false; >
{
    Width = BUFFER_WIDTH;
    Height = BUFFER_HEIGHT;
    Format = RGBA16F;
};
sampler2D EFX_SSGI_TemporalPoint
{
    Texture = EFX_SSGI_Temporal;
    AddressU = CLAMP; AddressV = CLAMP;
    MagFilter = POINT; MinFilter = POINT;
};
texture2D EFX_SSGI_History < pooled = false; >
{
    Width = BUFFER_WIDTH;
    Height = BUFFER_HEIGHT;
    Format = RGBA16F;
};
sampler2D EFX_SSGI_HistoryPoint
{
    Texture = EFX_SSGI_History;
    AddressU = CLAMP; AddressV = CLAMP;
    MagFilter = POINT; MinFilter = POINT;
};

// Dedicated deterministic-gather history. Kept separate from the stochastic
// RT history so changing gather temporal controls cannot contaminate RT modes.
// RGBA payload: RGB = clamped gather radiance, A = frame tag.
// RGBA metadata: R = linear depth, G = frame tag, B = frame epoch,
// A = metadata interface version.
texture2D EchelonFX_SSGI_GatherHistory < pooled = false; >
{
    Width = BUFFER_WIDTH;
    Height = BUFFER_HEIGHT;
    Format = RGBA16F;
};
sampler2D EFX_SSGI_GatherHistoryPoint
{
    Texture = EchelonFX_SSGI_GatherHistory;
    AddressU = CLAMP; AddressV = CLAMP;
    MagFilter = POINT; MinFilter = POINT;
};
texture2D EchelonFX_SSGI_GatherHistoryMeta < pooled = false; >
{
    Width = BUFFER_WIDTH;
    Height = BUFFER_HEIGHT;
    Format = RGBA16F;
};
sampler2D EFX_SSGI_GatherHistoryMetaPoint
{
    Texture = EchelonFX_SSGI_GatherHistoryMeta;
    AddressU = CLAMP; AddressV = CLAMP;
    MagFilter = POINT; MinFilter = POINT;
};
texture2D EchelonFX_SSGI_GatherRadiusHistory < pooled = false; >
{
    Width = BUFFER_WIDTH;
    Height = BUFFER_HEIGHT;
    Format = RG16F;
};
sampler2D EFX_SSGI_GatherRadiusHistoryPoint
{
    Texture = EchelonFX_SSGI_GatherRadiusHistory;
    AddressU = CLAMP; AddressV = CLAMP;
    MagFilter = POINT; MinFilter = POINT;
};

// Per-frame radius emitted by the estimate MRT and copied into persistent
// history after compositing. R = resolved radius, G = positioning-space id.
texture2D EchelonFX_SSGI_GatherRadiusCurrent < pooled = true; >
{
    Width = BUFFER_WIDTH;
    Height = BUFFER_HEIGHT;
    Format = RG16F;
};
sampler2D EFX_SSGI_GatherRadiusCurrentPoint
{
    Texture = EchelonFX_SSGI_GatherRadiusCurrent;
    AddressU = CLAMP; AddressV = CLAMP;
    MagFilter = POINT; MinFilter = POINT;
};

// Scene mip pyramid (the depth-damped RT / uber-RT lineage): the shared
// EchelonFX_SceneMips texture declared once in EchelonFX_RayTracingSceneBus.fxh -
// a half-resolution RGBA16F copy of the backbuffer with six auto-generated
// mip levels, sampled at cone-tracing LODs in the gather so far neighbors
// reach across large surfaces with very few taps (the cone-tracing fill
// that single-resolution color fetches cannot match). Sharing the
// declaration lets the Reflections effect's roughness cone tracing read
// the same pyramid through the EFX_RT_SceneMipsFresh probe (this effect's
// scene copy pass is the writer; a stale pyramid safely degrades the
// Reflections consumer to full-resolution hit colors).

// Antipodal 12-direction ring shared by the deterministic gather and the Hit
// Bounce implementation: axes and diagonals first (their depths are cached
// and reused as the first four taps), then four corner fillers that complete
// the antipodal pairs of the outer ring, so the pattern's first moment
// vanishes and the gather carries no directional bias.
static const float2 EFX_SSGI_Dirs[12] = {
    float2(1,0), float2(-1,0), float2(0,1), float2(0,-1),
    float2(0.7071,0.7071), float2(-0.7071,0.7071), float2(0.7071,-0.7071), float2(-0.7071,-0.7071),
    float2(0.9239,0.3827), float2(0.3827,0.9239), float2(-0.9239,-0.3827), float2(-0.3827,-0.9239)
};

// Global Illumination group. Implementation, Quality, Strength and Intensity
// are the primary controls. The radio subgroups then follow the UI order:
// Sampling Space & Camera Projection, Gather Geometry & Radiance Response,
// Depth & Edge Protection, and Scene Adaptation & Protection. The
// implementation-specific Emitter Threshold stays with the gather-response
// controls rather than creating a one-control subgroup. Indirect Lighting is
// a separate category immediately below the primary group and feeds the same
// indirect-lighting pipeline.
// ===========================================================================

uniform int EFX_SSGI_Implementation < ui_category = "Global Illumination"; ui_label = "Implementation"; ui_type = "combo"; ui_items = "Fast Neighborhood\0Depth-Weighted Gather\0Diffuse Color Bleed\0Edge-Aware Clamped Gather\0Multi-Scale Edge-Aware Indirect\0Light-Source Emitter Gather\0"; ui_tooltip =
        "********************************************************\n"
        "*                                                      *\n"
        "*           EchelonFX | Global Illumination            *\n"
        "*                                                      *\n"
        "********************************************************\n"
        "* Description:                                         *\n"
        "* Adds screen-space indirect lighting from nearby      *\n"
        "* scene color, with optional stochastic ray tracing.   *\n"
        "*                                                      *\n"
        "* Implementations:                                     *\n"
        "* 1. Fast Neighborhood: Gathers nearby scene color     *\n"
        "*    with a compact neighborhood.                      *\n"
        "* 2. Depth-Weighted Gather: Weights nearby color by    *\n"
        "*    depth similarity.                                 *\n"
        "* 3. Diffuse Color Bleed: Transfers nearby surface     *\n"
        "*    color into the indirect-light estimate.           *\n"
        "* 4. Edge-Aware Clamped Gather: Limits gathered        *\n"
        "*    contributions across color and depth edges.       *\n"
        "* 5. Multi-Scale Edge-Aware Indirect: Combines         *\n"
        "*    edge-aware gathers at multiple scales.            *\n"
        "* 6. Light-Source Emitter Gather: Gathers indirect     *\n"
        "*    light around detected bright emitters.            *\n"
        "* 7. Ray-Traced GI: Includes Diffuse Rays, Diffuse     *\n"
        "*    Rays + Hit Bounce, Temporal Diffuse Rays, and Glo *\n"
        "*    VNDF Rays.                                        *\n"
        "*                                                      *\n"
        "* Usage:                                               *\n"
        "* Screen-space modes use scene depth and color.        *\n"
        "* Ray-traced modes use shared Ray Tracing settings;    *\n"
        "* temporal modes also require valid Framework motion   *\n"
        "* data.                                                *\n"
        "*                                                      *\n"
        "********************************************************";  ui_category_closed = 1;> = 1;

uniform int EFX_SSGI_Quality < ui_category = "Global Illumination"; ui_label = "Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip =
        "Controls sampling quality for this effect. Higher tiers\n"
        "increase sample density or filter detail where supported,\n"
        "at higher GPU cost. Global follows Framework Quality."; > = 1;

uniform float EFX_SSGI_Strength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "Strength"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip =
        "Blend strength of the indirect lighting layer (the\n"
        "composite opacity multiplier). 0 renders the effect\n"
        "neutral in every blend mode: the estimator is bypassed and\n"
        "the composite reconstructs the source image untouched."; > = 1.0;

uniform float EFX_SSGI_Intensity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "Intensity"; ui_min = 0.0; ui_max = 3.0; ui_step = 0.05; ui_tooltip =
        "Multiplier on the accumulated indirect radiance added to\n"
        "the image. 0 renders the effect neutral in every blend\n"
        "mode: the estimator is bypassed, the stored payload is\n"
        "zero and the composite reconstructs the source image\n"
        "untouched (the effect-specific diagnostic view keeps the\n"
        "estimator for tuning)."; > = 0.25;

// Camera Projection is independent of the Ray Tracing enable switch: the
// deterministic gather and ray-traced estimator share one aspect-correct
// camera projection. Positioning Space controls whether the gather footprint
// is camera-relative, motion-anchored, or fixed to the display.
uniform int EFX_SSGI_CameraProjectionHeader < ui_type = "radio"; ui_category = "Global Illumination"; ui_label = " "; ui_text = "\nGlobal Illumination : Sampling Space & Camera Projection"; ui_tooltip =
        "Section label, not a functional control. The settings below\n"
        "resolve the gather's positioning space and the camera\n"
        "projection shared by the deterministic and ray-traced\n"
        "estimators."; > = 0;
uniform int EFX_SSGI_PositioningSpace < ui_category = "Global Illumination"; ui_label = "Positioning Space"; ui_type = "combo"; ui_items = "View Space (Camera-Relative)\0World Space (Motion-Anchored)\0Screen Space (Display-Fixed)\0"; ui_tooltip =
        "Controls the deterministic gather footprint. View Space\n"
        "and World Space use a depth-proportional footprint; Screen\n"
        "Space keeps the footprint fixed to the display. When\n"
        "Camera Movement Response is enabled and valid Framework\n"
        "motion vectors are available, gathered radiance is\n"
        "reprojected in all three positioning modes."; > = 0;
uniform int EFX_SSGI_FOVSource < ui_category = "Global Illumination"; ui_label = "Camera Field of View Source"; ui_type = "combo"; ui_items = "Framework\0Custom\0"; ui_tooltip =
        "Selects the camera field-of-view source. Framework\n"
        "inherits the shared vertical field of view; Custom uses\n"
        "the local Camera Field of View and Field of View Axis\n"
        "controls. If the Framework is inactive, local values are\n"
        "used as the fallback."; > = 0;
uniform float EFX_SSGI_FieldOfView < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "Camera Field of View"; ui_min = 30.0; ui_max = 120.0; ui_step = 1.0; ui_tooltip =
        "Local camera field of view in degrees. Used when Camera\n"
        "Field of View Source is Custom, or when the Framework is\n"
        "inactive; otherwise the Framework vertical field of view\n"
        "is inherited."; > = 75.0;
uniform int EFX_SSGI_FieldOfViewAxis < ui_category = "Global Illumination"; ui_label = "Field of View Axis"; ui_type = "combo"; ui_items = "Vertical\0Horizontal\0"; ui_tooltip =
        "Axis convention for the custom Camera Field of View. Used\n"
        "when Camera Field of View Source is Custom, or when the\n"
        "Framework is inactive; the Framework field of view is\n"
        "always vertical."; > = 0;

uniform float EFX_SSGI_CameraResponse < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "Camera Movement Response"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Controls how strongly motion-reprojected gather history\n"
        "stabilizes indirect lighting during camera pans, camera\n"
        "rotation and moving-object motion. 0 uses the current-frame\n"
        "estimate; higher values retain more validated history.\n"
        "Requires fresh Framework motion vectors."; > = 0.85;
uniform int EFX_SSGI_ResponseHeader < ui_type = "radio"; ui_category = "Global Illumination"; ui_label = " "; ui_text = "\nGlobal Illumination : Gather Geometry & Radiance Response"; ui_tooltip =
        "Section label, not a functional control: the settings below\n"
        "configure the gather footprint, temporal response speed and\n"
        "frequency, motion and optional mouse-input adaptation, scene-\n"
        "change rejection, gathered-radiance saturation and emitters.\n"
        "Primary Strength and Intensity remain above this subgroup."; > = 0;

uniform float EFX_SSGI_Radius < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "Gather Radius"; ui_min = 0.001; ui_max = 0.06; ui_step = 0.001; ui_tooltip =
        "Base gather radius in normalized screen units, calibrated\n"
        "at linearized depth 1. View/World positioning applies inverse\n"
        "depth through a fixed five-tap, edge-aware spatial blend in\n"
        "log-radius space; Screen Space uses this radius directly.\n"
        "The ray-traced estimator also uses it for view-space reach."; > = 0.02;

// Frame-time-normalized convergence rate for deterministic gather radiance.
// Lower speeds retain more validated motion-reprojected history; 1 is
// immediate response with no temporal accumulation.
uniform float EFX_SSGI_GatherResponseSpeed < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "Gather Response Speed"; ui_min = 0.05; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Controls how quickly gathered lighting follows changes\n"
        "in the current scene. Lower values retain more validated\n"
        "history for smoother transitions; 1.0 follows the current\n"
        "frame immediately. The response is normalized for frame time."; > = 0.35;

// Reduce history when current radiance differs from the reprojected estimate.
// This preserves accumulation on stable receivers while letting real scene
// changes converge without long-lived ghosting.
uniform float EFX_SSGI_GatherChangeSensitivity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "Gather Change Sensitivity"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Controls how quickly temporal history fades when gathered\n"
        "radiance changes. Higher values react faster to new lighting,\n"
        "disocclusions and scene changes, reducing trails; lower values\n"
        "favor longer, smoother transitions on stable surfaces."; > = 0.65;

// Temporal response-rate multiplier. The estimate still runs every frame;
// this changes the convergence rate relative to elapsed frame time.
uniform float EFX_SSGI_GatherUpdateFrequency < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "Gather Update Frequency"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.25; ui_tooltip =
        "Scales the frame-time-normalized gather response rate. 0.25x\n"
        "smooths transitions more slowly; 4.0x follows new estimates\n"
        "more quickly. The shader continues updating every frame; this\n"
        "controls temporal convergence frequency, not frame skipping."; > = 1.0;
uniform float EFX_SSGI_GatherMotionSensitivity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "Gather Motion Sensitivity"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Controls how strongly screen-space motion-vector velocity\n"
        "widens the gather history's depth acceptance during camera\n"
        "rotation, pans and moving-object motion. Higher values react\n"
        "to smaller screen-space displacements."; > = 0.6;
uniform float EFX_SSGI_GatherMouseResponse < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "Gather Mouse Input Response"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Optional mouse-delta hint for games where mouse movement drives\n"
        "the camera. It supplements, but does not replace, Framework\n"
        "motion vectors. 0 ignores cursor movement; higher values make\n"
        "the gather more tolerant of rapid input-driven screen motion."; > = 0.0;
uniform float2 EFX_SSGI_MouseDelta < source = "mousedelta"; hidden = true; >;

uniform float EFX_SSGI_ColorBleed < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "Color Bleed"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Saturation of the indirect light: 0 = achromatic\n"
        "(luma-only / gray GI), 1 = full neighbor color. Applied to\n"
        "every implementation (gather and ray-traced) as a true\n"
        "saturation blend, so the control produces a perceptible\n"
        "color-bleed response at every value. The default 0.35\n"
        "gives a moderate color tint."; > = 0.35;

// The emitter threshold is implementation-specific, but remains with the
// gather-response controls rather than creating a one-control subgroup.
uniform float EFX_SSGI_EmitterThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "Emitter Threshold"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Minimum neighbor luminance for a sampled pixel to act as a\n"
        "light emitter in the Light-Source Emitter Gather: only\n"
        "neighbors brighter than this radiate indirect light onto\n"
        "the receiver. Lower values let dim surfaces bleed light\n"
        "(softer, washy); higher values restrict the gather to\n"
        "genuinely bright sources (crisper spill, quieter\n"
        "estimate)."; > = 0.3;

uniform int EFX_SSGI_RejectionHeader < ui_type = "radio"; ui_category = "Global Illumination"; ui_label = " "; ui_text = "\nGlobal Illumination : Depth & Edge Protection"; ui_tooltip =
        "Section label, not a functional control: the settings\n"
        "below govern depth-aware neighbor acceptance and edge\n"
        "preservation - the depth-rejection rate, depth tolerance,\n"
        "luminance-edge weighting and scene-enclosure adaptation.\n"
        "The per-sample radiance clamp remains with Scene Adaptation\n"
        "& Protection. This header is inert and has no effect on the\n"
        "image."; > = 0;
uniform float EFX_SSGI_DepthFalloff < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "Depth Falloff"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip =
        "Relative depth-rejection rate around each implementation's\n"
        "tuned base (Fast Neighborhood, Diffuse Color Bleed and\n"
        "Light-Source Emitter Gather reject softly, the others\n"
        "sharply). The midpoint (0.5) is the default behavior;\n"
        "higher rejects neighbors across smaller depth differences\n"
        "for tighter contact lighting, lower admits deeper geometry\n"
        "into the gather."; > = 0.5;

uniform float EFX_SSGI_DepthBias < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "Depth Bias"; ui_min = 0.0; ui_max = 0.03; ui_step = 0.001; ui_tooltip =
        "Depth tolerance subtracted from neighbor depth differences\n"
        "before the bilateral weight, in normalized linearized\n"
        "depth. Small values keep curved or rough surfaces from\n"
        "over-rejecting their own bleeding light; 0 keeps the exact\n"
        "comparison."; > = 0.0;

uniform float EFX_SSGI_EdgeProtection < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "Edge Protection"; ui_min = 0.0; ui_max = 6.0; ui_step = 0.05; ui_tooltip =
        "Strength of the luminance-edge weighting that separates\n"
        "the gather across brightness steps; higher keeps indirect\n"
        "light from crossing strong radiance edges."; > = 2.5;

uniform float EFX_SSGI_IndoorOutdoor < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "Indoor/Outdoor Adaptation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Adapts depth rejection to scene enclosure: indoor areas\n"
        "use tighter Depth Falloff, while open outdoor areas use a\n"
        "looser falloff and additional Depth Bias tolerance. The\n"
        "classifier also attenuates ray-traced and indirect\n"
        "contributions in open areas. 0 disables adaptation."; > = 0.0;

uniform int EFX_SSGI_AdaptationHeader < ui_type = "radio"; ui_category = "Global Illumination"; ui_label = " "; ui_text = "\nGlobal Illumination : Scene Adaptation & Protection"; ui_tooltip =
        "Section label, not a functional control: the settings\n"
        "below adapt or protect the GI contribution - albedo\n"
        "confidence, vegetation and brightness protection, the\n"
        "pre-gather HDR lightmap conditioning, brightness-adaptive\n"
        "sampling and the per-sample radiance contribution clamp.\n"
        "This header is inert and has no effect on the image."; > = 0;
uniform float EFX_SSGI_AlbedoExtraction < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "Albedo Extraction"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Albedo-modulated GI: estimates the surface albedo from a\n"
        "5-tap cross-neighborhood moment statistic and modulates\n"
        "the GI contribution so it does not leak through edges or\n"
        "over-brighten textured surfaces (flat regions get full GI,\n"
        "textured/edge regions get reduced GI)."; > = 0.0;

uniform float EFX_SSGI_VegetationProtection < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "Vegetation Protection"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Depth-noise gate: detects foliage and alpha-tested\n"
        "surfaces (rapidly varying depth) and suppresses the GI\n"
        "there so it does not smear through leaves. Uses only the\n"
        "hardware ddx/ddy of the depth - no extra fetches. 0 (the\n"
        "default) keeps the full confidence on all surfaces; 1\n"
        "applies the full vegetation suppression."; > = 0.0;

uniform float EFX_SSGI_BrightnessProtection < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "Brightness Protection"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Prevents the GI from brightening already-bright areas: lit\n"
        "surfaces with high luminance receive progressively less GI\n"
        "contribution, preventing over-brightening when the GI\n"
        "intensity is high."; > = 0.0;

uniform float EFX_SSGI_HDRLightmap < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "HDR Lightmap"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Tonemap-inverse lightmap: recovers HDR-ish radiance from\n"
        "the display-encoded backbuffer before gathering, so bright\n"
        "sources contribute proportionally more to the GI (the\n"
        "inverse Reinhard lifts bright areas up to 10x at display\n"
        "white)."; > = 0.0;

uniform float EFX_SSGI_BrightnessAdaptive < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "Brightness Adaptive"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Brightness-adaptive sample count: darker receiver pixels\n"
        "get MORE gather samples (inverse-brightness scaling)\n"
        "because dark areas have the lowest signal-to-noise ratio\n"
        "and benefit most from extra taps; bright areas already\n"
        "carry strong signal and get fewer."; > = 0.0;

uniform float EFX_SSGI_ContributionLimit < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "Contribution Limit"; ui_min = 0.0; ui_max = 8.0; ui_step = 0.25; ui_tooltip =
        "Opt-in firefly clamp: bounds each accepted sample's\n"
        "indirect radiance to this multiple of its source luminance\n"
        "(the gather clamps against the neighbor's luminance, the\n"
        "ray-traced estimator against the hit pixel's, the\n"
        "Light-Source Emitter Gather against the emitter's)."; > = 0.0;

// Indirect Lighting group (the linear-trace SSIL lineage): a depth-aware
// color gather that estimates one-bounce indirect light from nearby surfaces.
// Positioned directly below the Global Illumination group the
// SSIL sub-stage is part of the same indirect pipeline and runs alongside the
// main SSGI implementation (requires the main SSGI stage to be active:
// Intensity > 0 or a GI diagnostic view). Off by default; when enabled the
// contribution is added to the indirect layer.

uniform bool EFX_SSGI_UseIndirectLighting < ui_category = "Indirect Lighting"; ui_label = "Enable Screen-Space Indirect Lighting"; ui_tooltip =
        "Toggle the screen-space indirect lighting sub-stage: a\n"
        "depth-aware color gather that estimates one-bounce\n"
        "indirect lighting from nearby surfaces. When enabled, the\n"
        "indirect lighting contribution is added to the indirect\n"
        "layer alongside the main SSGI implementation (requires the\n"
        "main SSGI Intensity above 0 or a GI diagnostic view to\n"
        "activate the stage).";  ui_category_closed = 1;> = false;

uniform float EFX_SSGI_IndirectIntensity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Indirect Lighting"; ui_label = "Indirect Intensity"; ui_min = 0.0; ui_max = 5.0; ui_step = 0.05; ui_tooltip =
        "Strength of the indirect lighting contribution: how much\n"
        "of the gathered one-bounce indirect light is added to the\n"
        "image. 1.0 = the neutral intensity; values above 1.0\n"
        "over-brighten the bounce; 0 = no indirect lighting."; > = 1.5;

uniform float EFX_SSGI_IndirectRadius < __UNIFORM_SLIDER_FLOAT1 ui_category = "Indirect Lighting"; ui_label = "Indirect Radius"; ui_min = 0.001; ui_max = 0.06; ui_step = 0.001; ui_tooltip =
        "Gather radius for the indirect lighting in normalized\n"
        "screen units: how far the indirect light gather reaches to\n"
        "collect bounced light from nearby surfaces."; > = 0.02;

uniform float EFX_SSGI_IndirectColorBleed < __UNIFORM_SLIDER_FLOAT1 ui_category = "Indirect Lighting"; ui_label = "Color Bleeding"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "How much neighboring surface color tints the bounced\n"
        "light: 0 = achromatic indirect lighting (white bounce); 1\n"
        "= full color bleeding (the neighbor\\'s hue carries\n"
        "through)."; > = 0.5;

uniform float EFX_SSGI_Spread < __UNIFORM_SLIDER_FLOAT1 ui_category = "Indirect Lighting"; ui_label = "Spread & Scattering"; ui_min = 0.0; ui_max = 1.5; ui_step = 0.05; ui_tooltip =
        "Pushes global illumination into dark regions so light\n"
        "penetrates shadows and unlit corners more effectively. The\n"
        "boost is dark-targeted (a smoothstep from 0.2 to 0.6) so\n"
        "it lifts genuinely dark areas most, tapers smoothly\n"
        "through mid-dark regions, and never touches midtones,\n"
        "highlights, light sources or already-lit surfaces (luma >\n"
        "0.6)."; > = 0.0;


// ===========================================================================
// Hidden source uniforms
// ===========================================================================
// Per-effect runtime source uniforms (the suite-wide frame-sources contract:
// each effect declares its own hidden source uniforms - ReShade merges nothing;
// bufready_depth is silently dropped on ReShade 5.0+, so EFX_SSGI_DepthAvailable is
// only the 4.x framework-off fallback - the live depth-presence verdict comes
// from the framework control texture). The adaptive-sampling frame-time input
// is EFX_SSGI_FrameTimeMs (the documented ReShade frametime source, milliseconds).
uniform float EFX_SSGI_Timer < source = "timer"; hidden = true; >;
uniform float EFX_SSGI_FrameTimeMs < source = "frametime"; hidden = true; >;
uniform int   EFX_SSGI_FrameCount < source = "framecount"; hidden = true; >;
uniform bool  EFX_SSGI_DepthAvailable < source = "bufready_depth"; hidden = true; >;

// Blending group (Override toggle first; inherits the framework globals while OFF).
uniform bool EFX_SSGI_OverrideBlend < ui_category = "Blending"; ui_category_toggle = 1; ui_label = "Override Blending Mode"; ui_tooltip =
        "When enabled, this effect uses its local Blend Mode and\n"
        "Opacity. Otherwise, it follows the Framework blending\n"
        "settings.";  ui_category_closed = 1;> = false;
uniform int EFX_SSGI_Blend < ui_category = "Blending"; ui_label = "Blend Mode"; ui_type = "combo"; ui_items = "Normal\0Add\0Screen\0Multiply\0Overlay\0Soft Light\0Hard Light\0Difference\0Lighten\0Darken\0Color Dodge\0Color Burn\0Exclusion\0Hue\0Saturation\0Color\0Luminosity\0Linear Burn\0Linear Dodge\0Vivid Light\0Linear Light\0Pin Light\0Hard Mix\0"; ui_tooltip =
        "Selects how this effect is composited with the source\n"
        "image. Normal uses the standard effect composite; other\n"
        "modes apply the selected blend operation."; > = 0;
uniform float EFX_SSGI_Opacity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Blending"; ui_label = "Opacity"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Final mix between the game image and the indirect-lit\n"
        "result."; > = 1.0;

// Film Grain group (Override toggle first; the local grain rides this effect's
// own output inside its region while ON - the framework's global full-screen
// grain pass covers the frame while OFF).
uniform bool EFX_SSGI_OverrideGrain < ui_category = "Film Grain"; ui_category_toggle = 1; ui_label = "Override Film Grain"; ui_tooltip =
        "When enabled, this effect uses its local Film Grain\n"
        "settings within its active region. Otherwise, it follows\n"
        "the Framework grain settings.";  ui_category_closed = 1;> = false;
uniform int EFX_SSGI_Grain < ui_category = "Film Grain"; ui_label = "Implementation"; ui_type = "combo"; ui_items = "None\0Emulsion\0Energy Conservative\0Digital Sensor\0Gaussian Multiplicative\0Rotated Perlin\0Density Perlin\0Simplex Gradient\0Quantized Halide\0Correlated Grain\0"; ui_tooltip =
        "Selects the shared grain family. The order groups emulsion,\n"
        "energy-conservative and sensor-domain noise, structured\n"
        "gradient fields, then quantized and correlated variants.\n"
        "These are distinct noise models, not a quality scale."; > = 0;
uniform float EFX_SSGI_GrainAmount < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Film Grain Amount"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the framework's Film Grain Amount - only\n"
        "active when Override Film Grain is enabled. Strength of\n"
        "the grain (0 bypasses before any noise evaluation)."; > = 0.0;
uniform float EFX_SSGI_GrainSize < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Film Grain Size"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.05; ui_tooltip =
        "LOCAL override of the framework's Film Grain Size - only\n"
        "active when Override Film Grain is enabled. Grain cell\n"
        "size in pixels."; > = 1.0;
uniform float EFX_SSGI_GrainAnchor < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Anchor"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the framework's Grain Anchor - only\n"
        "active when Override Film Grain is enabled. The luminance\n"
        "the grain response is centered on."; > = 0.18;
uniform float EFX_SSGI_GrainShadowReach < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Shadow Reach"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the framework's Grain Shadow Reach -\n"
        "only active when Override Film Grain is enabled. How far\n"
        "below the anchor the grain response fades out."; > = 0.18;
uniform float EFX_SSGI_GrainHighlightReach < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Highlight Reach"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the framework's Grain Highlight Reach -\n"
        "only active when Override Film Grain is enabled. How far\n"
        "above the anchor the grain response fades out."; > = 0.5;
uniform float EFX_SSGI_GrainDecorrelation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Color Decorrelation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "LOCAL override of the framework's Grain Color\n"
        "Decorrelation - only active when Override Film Grain is\n"
        "enabled. Mix between monochrome grain and independent\n"
        "per-channel dye-layer grain."; > = 0.0;

// Depth Buffer group (Override toggle first; inherits the framework globals while OFF).
uniform bool  EFX_SSGI_OverrideDepth < ui_category = "Depth Buffer"; ui_category_toggle = 1; ui_label = "Override Depth Buffer"; ui_tooltip =
        "When enabled, this effect uses its local Depth Range\n"
        "settings. Otherwise, it follows the Framework depth\n"
        "settings.";  ui_category_closed = 1;> = false;
uniform int   EFX_SSGI_DepthLayer < ui_category = "Depth Buffer"; ui_label = "Depth Range"; ui_type = "combo"; ui_items = "Full Screen\0Foreground\0Midground\0Background\0Midground + Background\0Custom Range\0"; ui_tooltip =
        "Limits where the effect renders, in ReShade normalized\n"
        "linearized depth."; > = 0;
uniform float EFX_SSGI_DepthNear < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Near Depth Layer"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip =
        "Near culling point for the Custom Range preset."; > = 0.0;
uniform float EFX_SSGI_DepthFar < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Far Depth Layer"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip =
        "Far culling point for the Custom Range preset."; > = 1.0;
uniform float EFX_SSGI_DepthCull < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Culling Softness"; ui_min = 0.0; ui_max = 0.25; ui_step = 0.005; ui_tooltip =
        "Width of the smooth transition at both culling points."; > = 0.02;

uniform bool EFX_SSGI_OverrideRT < ui_category = "Ray Tracing"; ui_category_toggle = 1; ui_label = "Override Ray Tracing"; ui_tooltip =
        "When enabled, this effect runs its own ray-traced GI\n"
        "implementation (selected below) regardless of the global\n"
        "Enable Ray Tracing toggle in 'EchelonFX | Framework'. The\n"
        "override IS the enable - there is no separate local Enable\n"
        "Ray Tracing toggle.";  ui_category_closed = 1;> = false;
uniform int EFX_SSGI_RTImplementation < ui_category = "Ray Tracing"; ui_label = "Implementation"; ui_type = "combo"; ui_items = "Diffuse Rays\0Diffuse Rays + Hit Bounce\0Temporal Diffuse Rays\0Glossy VNDF Rays\0"; ui_tooltip =
        "Selects the stochastic indirect-light estimator. Diffuse\n"
        "Rays are the base path; Hit Bounce adds a bounded second\n"
        "bounce; Temporal Diffuse and Glossy VNDF retain their\n"
        "built-in history path. Temporal Denoising can extend the\n"
        "same validated history to the first two implementations."; > = 0;
uniform float EFX_SSGI_RTRayLength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "Ray Length"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.05; ui_tooltip =
        "Local override for the shared Ray Tracing ray march reach\n"
        "multiplier. Applies only while 'Override Ray Tracing' is\n"
        "enabled; otherwise the framework global from 'EchelonFX |\n"
        "Framework' is inherited."; > = 1.0;


uniform int EFX_SSGI_RTJitterPattern < ui_category = "Ray Tracing"; ui_label = "Jitter Pattern"; ui_type = "combo"; ui_items = "Off\0Interleaved Gradient\0Blue Noise\0"; ui_tooltip =
        "Off disables temporal decorrelation and keeps the phase\n"
        "frame-stable. Interleaved Gradient selects the procedural\n"
        "IGN phase; Blue Noise selects the shared high-pass-ranked\n"
        "blue-noise phase. Both non-Off patterns rotate each frame\n"
        "and are recommended with temporal denoising."; > = 2;
uniform int EFX_SSGI_RTAdvancedHeader < ui_type = "radio"; ui_category = "Ray Tracing"; ui_label = " "; ui_text = "\nRay Tracing : Advanced"; ui_tooltip =
        "Section label, not a functional control: the settings\n"
        "below are implementation-specific advanced parameters that\n"
        "apply only to selected ray-tracing implementations above.\n"
        "This header is inert and has no effect on the image."; > = 0;
uniform float EFX_SSGI_RTRoughness < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "Glossy Roughness"; ui_min = 0.05; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Perceptual roughness of the glossy indirect lobe the\n"
        "Glossy VNDF Rays implementation traces. 0.05 keeps a\n"
        "near-mirror glossy indirect (sharp, directional bounce);\n"
        "1.0 spreads the lobe across the whole visible hemisphere\n"
        "(approaching the diffuse cosine estimator)."; > = 0.5;
uniform float EFX_SSGI_BentNormalGuidance < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "Bent Normal Guidance"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Uses Ambient Occlusion's bent-normal data to steer diffuse\n"
        "rays toward less-occluded directions. Requires Ambient\n"
        "Occlusion to publish bent normals."; > = 0.0;
uniform float EFX_SSGI_SpecularOcclusion < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "Specular Occlusion"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Reduces glossy indirect light according to visibility from\n"
        "the shared bent-normal data. Requires Ambient Occlusion to\n"
        "publish bent normals."; > = 0.0;
uniform bool EFX_SSGI_BNStratification < ui_category = "Ray Tracing"; ui_label = "Rank/Offset Stratification"; ui_tooltip =
        "Uses blue-noise rank and offset samples for ray placement,\n"
        "improving spatial distribution of low ray counts and\n"
        "temporal convergence."; > = false;
uniform float EFX_SSGI_CrossEffectBounce < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "Cross-Effect Bounce"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Includes accumulated reflection radiance at ray-hit pixels\n"
        "when estimating indirect bounce. Requires Reflections to\n"
        "publish its history."; > = 0.0;
uniform float EFX_SSGI_RTSpatialFilter < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "Spatial Filter"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Strength of the depth-aware 3x3 bilateral filter applied\n"
        "after temporal accumulation. It reduces residual ray noise\n"
        "while rejecting taps across depth and radiance edges. 0\n"
        "disables spatial filtering; the default is a light cleanup."; > = 0.35;
uniform bool EFX_SSGI_RTTemporalDenoising < ui_category = "Ray Tracing"; ui_label = "Temporal Denoising"; ui_tooltip =
        "Extends validated motion-reprojected history accumulation to\n"
        "Diffuse Rays and Diffuse Rays + Hit Bounce. Temporal Diffuse\n"
        "and Glossy VNDF retain their built-in history path. Uses the\n"
        "History Weight and requires fresh Framework motion vectors."; > = true;
uniform float EFX_SSGI_OklabDistance < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "Oklab Distance Attenuation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Perceptual distance falloff: replaces the linear RGB\n"
        "distance falloff with an Oklab lightness-channel division\n"
        "that darkens distant hits in line with human brightness\n"
        "perception instead of linearly."; > = 0.0;

uniform float3 EFX_SSGI_SkyColor < ui_category = "Ray Tracing"; ui_label = "Sky Ambient Color"; ui_type = "color"; ui_tooltip =
        "Sky-ambient fill color for sky-escape rays: when a\n"
        "ray-traced GI ray escapes to the far plane (sky), it\n"
        "contributes this color as ambient fill scaled by the\n"
        "cosine falloff and march distance, so outdoor scenes\n"
        "receive sky light from upward-facing directions."; > = float3(0.0, 0.0, 0.0);

uniform float EFX_SSGI_MultiBounce < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "Multi-Bounce"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip =
        "Multi-bounce indirect lighting via history feedback: the\n"
        "hit color is brightened by the GI already accumulated at\n"
        "the hit pixel in previous frames, so over multiple frames\n"
        "the GI converges toward true multi-bounce indirect\n"
        "lighting. 0 (the default) is single-bounce; higher values\n"
        "strengthen the feedback."; > = 0.0;

uniform bool EFX_SSGI_OverrideAS < ui_category = "Adaptive Sampling"; ui_category_toggle = 1; ui_label = "Override Adaptive Sampling"; ui_tooltip =
        "When enabled, this effect uses its own Sampling Policy\n"
        "selection below instead of the global setting published by\n"
        "the 'EchelonFX | Framework' effect's Adaptive Sampling\n"
        "group. Disabled by default: the effect follows the\n"
        "framework's global Enable Adaptive Sampling master switch.\n"
        "Preset-stored per-effect values are kept and reapply the\n"
        "moment this is enabled.";  ui_category_closed = 1;> = false;
uniform int EFX_SSGI_SamplingPolicy < ui_category = "Adaptive Sampling"; ui_label = "Sampling Policy"; ui_type = "combo"; ui_items = "Fixed Quality\0Depth/Edge Adaptive\0Frame-Time Guard\0Hybrid Adaptive\0"; ui_tooltip =
        "Opt-in adaptive gather budget (deterministic gather and\n"
        "ray-traced estimator alike: the policy scales the gather\n"
        "taps and the estimator's step budget, while the ray count\n"
        "follows the Quality ladder). The first four depth samples\n"
        "are reused for complexity and weighting; frame time is not\n"
        "a GPU-only timer."; > = 0;
uniform float EFX_SSGI_TargetFrameTimeMs < __UNIFORM_SLIDER_FLOAT1 ui_category = "Adaptive Sampling"; ui_label = "Target Frame Time (Ms)"; ui_min = 8.0; ui_max = 50.0; ui_step = 0.5; ui_tooltip =
        "Frame budget (milliseconds) at which the frame-time guard\n"
        "starts reducing samples; requires a non-fixed sampling\n"
        "policy."; > = 16.7;
uniform float EFX_SSGI_MinimumBudgetRatio < __UNIFORM_SLIDER_FLOAT1 ui_category = "Adaptive Sampling"; ui_label = "Minimum Sample Budget Ratio"; ui_min = 0.25; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Lower bound on the gather budget under frame-time\n"
        "pressure, as a ratio of the requested count (clamped to\n"
        "0.25-1.0)."; > = 0.5;
uniform float EFX_SSGI_DepthRejectThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Adaptive Sampling"; ui_label = "Skip Low Depth-Weight Color Taps"; ui_min = 0.0; ui_max = 0.25; ui_step = 0.01; ui_tooltip =
        "Skips the color lookup when the depth bilateral weight is\n"
        "negligible. Set to 0 to disable the early rejection. With\n"
        "Override Adaptive Sampling off the framework's global Skip\n"
        "Low Depth-Weight Color threshold applies; with it on this\n"
        "local slider applies."; > = 0.02;

// Motion Vectors group (consumer side of the shared framework provider;
// every temporal GI path consumes the published vectors through the
// canonical EchelonFX_Motion.fxh contract - no local re-estimation, and no
// local override of the provider's Implementation or Quality).
uniform bool EFX_SSGI_OverrideMotion < ui_category = "Motion Vectors"; ui_category_toggle = 1; ui_label = "Override Motion Vectors"; ui_tooltip =
        "When enabled, this effect uses its own Motion Vectors\n"
        "settings (below) instead of the global settings published\n"
        "by the Framework.";  ui_category_closed = 1;> = false;
uniform float EFX_SSGI_MotionConfidence < __UNIFORM_SLIDER_FLOAT1 ui_category = "Motion Vectors"; ui_label = "Confidence Threshold"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Consumer-side acceptance threshold on the published\n"
        "vectors' confidence, applied while 'Override Motion\n"
        "Vectors' is enabled. Higher values reject uncertain\n"
        "reprojections harder - fewer ghosting artifacts at the\n"
        "cost of more pixels falling back to the current-frame\n"
        "estimate (which reads as more visible stochastic noise\n"
        "there)."; > = 0.5;
uniform float EFX_SSGI_HistoryWeight < __UNIFORM_SLIDER_FLOAT1 ui_category = "Motion Vectors"; ui_label = "History Weight"; ui_min = 0.0; ui_max = 0.95; ui_step = 0.05; ui_tooltip =
        "How much validated previous-frame ray-traced radiance is\n"
        "retained. Applies to all four RT implementations when\n"
        "Temporal Denoising is enabled (the Temporal Diffuse and\n"
        "Glossy VNDF modes always use history). Higher values reduce\n"
        "stochastic noise but can trail real lighting changes; 0\n"
        "uses only the current-frame ray estimate."; > = 0.85;
uniform int EFX_SSGI_HistoryClamp < ui_category = "Motion Vectors"; ui_label = "History Clamp"; ui_type = "combo"; ui_items = "Padded Range\0Variance Moments\0YCoCg Variance\0"; ui_tooltip =
        "Box shape of the store-time ghost clamp that confines the\n"
        "payload entering the history (the shared store clamp; the\n"
        "same nine neighborhood fetches in all modes). Padded Range\n"
        "(default) is the classic [min, max] box widened by 25% of\n"
        "its range per side."; > = 0;
uniform float EFX_SSGI_AdaptiveFeedback < __UNIFORM_SLIDER_FLOAT1 ui_category = "Motion Vectors"; ui_label = "Adaptive Feedback"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Divergence-driven reduction of the history blend: when the\n"
        "history diverges from the current-frame estimate, the\n"
        "feedback drops toward 80% of the History Weight, so\n"
        "genuinely changing indirect light re-converges faster\n"
        "without lowering the noise resolution of static areas."; > = 0.0;
uniform float EFX_SSGI_MotionDecay < __UNIFORM_SLIDER_FLOAT1 ui_category = "Motion Vectors"; ui_label = "Motion Decay"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Motion-distance decay of the history blend: a reprojection\n"
        "that moves the history fetch far across the frame (256 px\n"
        "or more at full gain) receives no history at all, cutting\n"
        "the smear trails a noisy vector leaves on fast pans. 0\n"
        "keeps the fixed EMA (default). Applies to every RT mode\n"
        "that has temporal denoising active."; > = 0.0;
uniform float EFX_SSGI_OklabTemporal < __UNIFORM_SLIDER_FLOAT1 ui_category = "Motion Vectors"; ui_label = "Oklab Temporal Blend"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Perceptual temporal blending: interpolates the\n"
        "current-frame GI estimate with the reprojected history in\n"
        "Oklab perceptual color space instead of linear RGB,\n"
        "eliminating the hue-popping artifact during temporal\n"
        "convergence. 0 (the default) keeps the linear lerp; 1\n"
        "applies the full Oklab interpolation."; > = 0.0;
uniform float EFX_SSGI_CatmullRomHistory < __UNIFORM_SLIDER_FLOAT1 ui_category = "Motion Vectors"; ui_label = "Catmull-Rom History"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Sharpened history resample (Catmull-Rom, applied as a\n"
        "0-extra-fetch Laplacian sharpen on the existing 4-tap\n"
        "bilinear resample): reduces the temporal blur cascade on\n"
        "high-feedback configurations. 0 (the default) keeps the\n"
        "bilinear resample; 1 applies the full sharpening."; > = 0.0;

// Debanding & Dithering group (Override toggle first; while OFF the framework's full-screen pass applies and the composite passes through untouched).
uniform bool EFX_SSGI_OverrideDD < ui_category = "Debanding & Dithering"; ui_category_toggle = 1; ui_label = "Override Debanding & Dithering"; ui_tooltip =
        "When enabled, this effect uses its local debanding and\n"
        "dithering settings within its active region. Otherwise, it\n"
        "follows the Framework settings.";  ui_category_closed = 1;> = false;
uniform int EFX_SSGI_DebandMode < ui_category = "Debanding & Dithering"; ui_label = "Debanding System"; ui_type = "combo"; ui_items = "Off\0Standard\0Advanced\0"; ui_tooltip =
        "Per-effect counterpart of the framework's 'Debanding\n"
        "system' selector, applied to this effect's composite\n"
        "output only while 'Override Debanding & Dithering' is\n"
        "enabled. Off costs nothing; Standard runs one neighborhood\n"
        "pass at the resolved sampling quality; Advanced runs two\n"
        "passes, the second at a doubled radius, for wider banding\n"
        "steps."; > = 0;
uniform float EFX_SSGI_DebandStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Debanding Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Per-effect counterpart of the framework's 'Debanding\n"
        "strength' slider: how far threshold-accepted neighborhood\n"
        "evidence may pull this effect's output toward the local\n"
        "average. Applies only while 'Override Debanding &\n"
        "Dithering' is enabled."; > = 0.75;
uniform float EFX_SSGI_DebandThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Banding Detection Threshold"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.05; ui_tooltip =
        "Per-effect counterpart of the framework's 'Banding\n"
        "detection threshold' slider, in LSB units of the resolved\n"
        "output bit depth: samples within this distance count as\n"
        "banding evidence, anything beyond is preserved as detail.\n"
        "Applies only while 'Override Debanding & Dithering' is\n"
        "enabled."; > = 1.0;
uniform int EFX_SSGI_DebandSampling < ui_category = "Debanding & Dithering"; ui_label = "Sampling Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip =
        "Per-effect counterpart of the framework's 'Sampling\n"
        "quality' selector: Performance and Balanced sample 4 taps\n"
        "in one iteration, Quality and Ultra run two iterations (8\n"
        "taps) with Ultra fading acceptance smoothly. Global\n"
        "follows the shared quality level of the 'EchelonFX |\n"
        "Framework' effect. Applies only while 'Override Debanding\n"
        "& Dithering' is enabled."; > = 4;
uniform int EFX_SSGI_DitherMode < ui_category = "Debanding & Dithering"; ui_label = "Dithering System"; ui_type = "combo"; ui_items = "Off\0Ordered\0Blue Noise\0"; ui_tooltip =
        "Per-effect counterpart of the framework's 'Dithering\n"
        "system' selector, applied to this effect's composite\n"
        "output after debanding: Off, Ordered (deterministic 8x8\n"
        "Bayer) or Blue Noise (the framework-shared\n"
        "high-pass-ranked dither tile, point-sampled and tiled)."; > = 0;
uniform float EFX_SSGI_DitherStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Dithering Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Per-effect counterpart of the framework's 'Dithering\n"
        "strength' slider: 1.0 is the classic full-scale dither\n"
        "(+/- 0.5 LSB of the resolved output bit depth). Applies\n"
        "only while 'Override Debanding & Dithering' is enabled."; > = 1.0;
uniform int EFX_SSGI_OutputBitDepth < ui_category = "Debanding & Dithering"; ui_label = "Output Bit Depth"; ui_type = "combo"; ui_items = "Auto\06-bit\08-bit\010-bit\016-bit\0"; ui_tooltip =
        "Per-effect counterpart of the framework's 'Output bit\n"
        "depth' selector: Auto resolves through ReShade's runtime\n"
        "macros (reported back-buffer depth, 10 bits on the HDR10\n"
        "encodings, half an FP16 mantissa step on scRGB); the\n"
        "manual entries override the detection. Applies only while\n"
        "'Override Debanding & Dithering' is enabled."; > = 0;

uniform int EFX_SSGI_Debug < ui_category = "Debug"; ui_label = "Debug View"; ui_type = "combo"; ui_items = "Normal\0Split Screen A/B\0Raw Effect\0Absolute Difference\0Signed Contribution\0Depth Buffer\0Indirect Radiance / Gather Weights\0Indoor/Outdoor Classifier\0Banding Detection\0Debanding Contribution\0Dithering Signal\0USRR Effective Sample Mass\0"; ui_tooltip =
        "Diagnostic views; 0-5 follow the shared EchelonFX debug\n"
        "contract (Normal, Split Screen A/B against the\n"
        "framework-captured pristine frame, Raw Effect, Absolute\n"
        "Difference, Signed Contribution and the Depth Buffer layer\n"
        "view). View 11 visualizes USRR effective sample mass,\n"
        "normalized to the shared reservoir support cap.";   ui_category_closed = 1;> = 0;

// ---------------------------------------------------------------------------
// Oklab encode/decode for the Oklab Distance Attenuation control is delegated
// to the shared EFX_RT_RGBtoOKL / EFX_RT_OKLtoRGB helpers in
// EchelonFX_RayTracing.fxh (the same encode/decode EFX_OklabLerp uses for the
// temporal blend). SSGI consumes the lightness channel directly without going
// through the full lerp, so the encode/decode are exposed as standalone calls
// here. See EchelonFX_RayTracing.fxh for the implementation.
// ---------------------------------------------------------------------------

// ---------------------------------------------------------------------------
// ---------------------------------------------------------------------------
// Resolve the GI camera model once for every estimator. The Framework
// publishes a vertical FOV; the local axis selector applies only to Custom
// or when the Framework is inactive. Keeping this independent from
// EFX_Kernel_RTState makes the deterministic gather use the same projection
// whether ray tracing is enabled or not.
void EFX_SSGI_CameraTangentPair(bool frameworkActive, float frameworkFov,
                                out float tanV, out float tanH)
{
    const bool inheritFrameworkFov = frameworkActive && (EFX_SSGI_FOVSource == 0);
    const float cameraFov = inheritFrameworkFov ? frameworkFov : EFX_SSGI_FieldOfView;
    EFX_RT_TangentPair(cameraFov, tanV, tanH);
    if (!inheritFrameworkFov && EFX_SSGI_FieldOfViewAxis == 1)
    {
        const float aspect = (float)BUFFER_WIDTH / (float)BUFFER_HEIGHT;
        tanH = tan(radians(clamp(EFX_SSGI_FieldOfView, 30.0, 120.0)) * 0.5);
        tanV = tanH * rcp(aspect);
    }
}

// Spatially stabilize the projected gather footprint first, then apply a
// motion-reprojected temporal response below. The center receiver has the
// strongest contribution; four one-pixel neighbors contribute through a
// continuous bilateral weight in log-depth space. This limits local depth
// noise before temporal history tracks the same receiver across frames.
float EFX_SSGI_SmoothedGatherRadius(float2 uv, float centerDepth, int positionSpace)
{
    float baseRadius = EFX_SSGI_Radius * (1.0 + EFX_SSGI_Spread * 0.5);
    if (EFX_SSGI_Implementation == 2)
        baseRadius *= 1.15;

    // Screen Space is display-fixed; it has no perspective radius to smooth.
    if (positionSpace == 2)
        return baseRadius;

    const float safeCenterDepth = max(centerDepth, 0.02);
    const float centerLogDepth = log2(safeCenterDepth);

    // The center sample is deliberately weighted four times as strongly as
    // one neighbor. In a locally continuous surface, the four neighbors can
    // therefore contribute up to half of the filtered radius; their weights
    // fade continuously at depth discontinuities.
    float weightedLogScale = -centerLogDepth * 2.0;
    float weightSum = 2.0;
    const float2 pixel = ReShade::PixelSize;

    float leftDepth = EFX_SampleDepth(uv - float2(pixel.x, 0.0));
    float rightDepth = EFX_SampleDepth(uv + float2(pixel.x, 0.0));
    float upDepth = EFX_SampleDepth(uv - float2(0.0, pixel.y));
    float downDepth = EFX_SampleDepth(uv + float2(0.0, pixel.y));

    float leftDelta = abs(log2(max(leftDepth, 0.02)) - centerLogDepth);
    float rightDelta = abs(log2(max(rightDepth, 0.02)) - centerLogDepth);
    float upDelta = abs(log2(max(upDepth, 0.02)) - centerLogDepth);
    float downDelta = abs(log2(max(downDepth, 0.02)) - centerLogDepth);

    float leftWeight = 0.5 * exp2(-leftDelta * 8.0) * (leftDepth < EFX_RT_SKY_Z ? 1.0 : 0.0);
    float rightWeight = 0.5 * exp2(-rightDelta * 8.0) * (rightDepth < EFX_RT_SKY_Z ? 1.0 : 0.0);
    float upWeight = 0.5 * exp2(-upDelta * 8.0) * (upDepth < EFX_RT_SKY_Z ? 1.0 : 0.0);
    float downWeight = 0.5 * exp2(-downDelta * 8.0) * (downDepth < EFX_RT_SKY_Z ? 1.0 : 0.0);

    weightedLogScale += -log2(max(leftDepth, 0.02)) * leftWeight;
    weightedLogScale += -log2(max(rightDepth, 0.02)) * rightWeight;
    weightedLogScale += -log2(max(upDepth, 0.02)) * upWeight;
    weightedLogScale += -log2(max(downDepth, 0.02)) * downWeight;
    weightSum += leftWeight + rightWeight + upWeight + downWeight;

    // Averaging in log space preserves proportional perspective scaling.
    const float smoothedDepthScale = exp2(weightedLogScale / max(weightSum, EFX_EPSILON));
    return baseRadius * smoothedDepthScale;
}


// Resolve motion activity from the framework's screen-space flow plus an
// optional ReShade mouse-delta hint. Motion vectors remain authoritative;
// mouse input only widens the tolerance when the game camera is mouse-driven.
float EFX_SSGI_GatherMotionActivity(float motionPixels, float mouseActivity)
{
    const float motionThreshold = lerp(96.0, 16.0,
        saturate(EFX_SSGI_GatherMotionSensitivity));
    const float vectorActivity = saturate(motionPixels / max(motionThreshold, 1.0));
    return max(vectorActivity, saturate(mouseActivity));
}

// Frame-time-normalized temporal response. The frequency control scales the
// convergence rate without skipping estimate passes or introducing frame
// cadence changes.
float EFX_SSGI_GatherResponseFrameScale()
{
    const float frameTimeMs = (EFX_SSGI_FrameTimeMs > 0.0)
        ? EFX_SSGI_FrameTimeMs : 16.6667;
    const float frameScale = clamp(frameTimeMs / 16.6667, 0.25, 4.0);
    return clamp(frameScale
        * clamp(EFX_SSGI_GatherUpdateFrequency, 0.25, 4.0), 0.25, 4.0);
}

// Motion-reproject the depth-projected gather radius. The radius history is
// sampled at the previous receiver UV, never at the same display pixel. The
// paired GatherHistoryMeta records validate previous receiver depth, frame tag,
// epoch and metadata version; the radius texture's G channel rejects history
// across Positioning Space changes. Missing/invalid motion falls back to the
// current spatially-smoothed radius without temporal lag.
float EFX_SSGI_TemporalGatherRadius(float2 uv, float receiverDepth,
                                    float currentRadius, int positionSpace,
                                    float mouseMotionActivity)
{
    if (positionSpace == 2 || EFX_SSGI_CameraResponse <= 0.0
        || EFX_SSGI_GatherResponseSpeed >= 1.0
        || EFX_SSGI_FrameCount <= 1
        || !EFX_Motion_Published(EFX_SSGI_FrameCount))
        return currentRadius;

    const float4 motion = EFX_Motion_Sample(uv);
    const float confidenceThreshold = EFX_SSGI_OverrideMotion
        ? EFX_SSGI_MotionConfidence : 0.05;
    if (!EFX_Motion_IsValid(motion)
        || EFX_Motion_Confidence(motion) < confidenceThreshold)
        return currentRadius;

    float2 previousUV = uv;
    if (!EFX_Motion_ReprojectionInFrame(uv, motion, previousUV))
        return currentRadius;

    const float2 frameSize = float2(BUFFER_WIDTH, BUFFER_HEIGHT);
    const float2 texelPosition = previousUV * frameSize - 0.5;
    const float2 lowerTexel = (floor(texelPosition) + 0.5) / frameSize;
    const float2 fraction = frac(texelPosition);
    const float2 texelStep = ReShade::PixelSize;
    const float2 uv00 = EFX_ClampUV(lowerTexel);
    const float2 uv10 = EFX_ClampUV(lowerTexel + float2(texelStep.x, 0.0));
    const float2 uv01 = EFX_ClampUV(lowerTexel + float2(0.0, texelStep.y));
    const float2 uv11 = EFX_ClampUV(lowerTexel + texelStep);

    const float2 radius00 = tex2Dlod(EFX_SSGI_GatherRadiusHistoryPoint, float4(uv00, 0.0, 0.0)).rg;
    const float2 radius10 = tex2Dlod(EFX_SSGI_GatherRadiusHistoryPoint, float4(uv10, 0.0, 0.0)).rg;
    const float2 radius01 = tex2Dlod(EFX_SSGI_GatherRadiusHistoryPoint, float4(uv01, 0.0, 0.0)).rg;
    const float2 radius11 = tex2Dlod(EFX_SSGI_GatherRadiusHistoryPoint, float4(uv11, 0.0, 0.0)).rg;
    const float4 meta00 = tex2Dlod(EFX_SSGI_GatherHistoryMetaPoint, float4(uv00, 0.0, 0.0));
    const float4 meta10 = tex2Dlod(EFX_SSGI_GatherHistoryMetaPoint, float4(uv10, 0.0, 0.0));
    const float4 meta01 = tex2Dlod(EFX_SSGI_GatherHistoryMetaPoint, float4(uv01, 0.0, 0.0));
    const float4 meta11 = tex2Dlod(EFX_SSGI_GatherHistoryMetaPoint, float4(uv11, 0.0, 0.0));

    const int previousFrame = EFX_PreviousFrameIndex(EFX_SSGI_FrameCount);
    const float expectedTag = EFX_FrameTag(previousFrame);
    const float expectedEpoch = EFX_FrameEpoch(previousFrame);
    const bool tap00Valid = abs(radius00.g - (float)positionSpace) < 0.25
        && abs(meta00.g - expectedTag) < 0.25
        && abs(meta00.b - expectedEpoch) < 0.25
        && abs(meta00.a - 1.0) < 0.05
        && meta00.r >= 0.0 && meta00.r < 0.99999;
    const bool tap10Valid = abs(radius10.g - (float)positionSpace) < 0.25
        && abs(meta10.g - expectedTag) < 0.25
        && abs(meta10.b - expectedEpoch) < 0.25
        && abs(meta10.a - 1.0) < 0.05
        && meta10.r >= 0.0 && meta10.r < 0.99999;
    const bool tap01Valid = abs(radius01.g - (float)positionSpace) < 0.25
        && abs(meta01.g - expectedTag) < 0.25
        && abs(meta01.b - expectedEpoch) < 0.25
        && abs(meta01.a - 1.0) < 0.05
        && meta01.r >= 0.0 && meta01.r < 0.99999;
    const bool tap11Valid = abs(radius11.g - (float)positionSpace) < 0.25
        && abs(meta11.g - expectedTag) < 0.25
        && abs(meta11.b - expectedEpoch) < 0.25
        && abs(meta11.a - 1.0) < 0.05
        && meta11.r >= 0.0 && meta11.r < 0.99999;

    // Motion widens the relative-depth envelope from 2.5% at rest to 10%
    // during rapid screen motion. Sensitivity and optional mouse input tune
    // when that widening engages; per-tap rejection still protects edges.
    const float motionPixels = EFX_Motion_VelocityPixels(motion);
    const float motionActivity = EFX_SSGI_GatherMotionActivity(
        motionPixels, mouseMotionActivity);
    const float depthTolerance = lerp(0.025, 0.10, motionActivity);
    const float receiverScale = max(receiverDepth, 0.02);
    const float relativeDepth00 = abs(meta00.r - receiverDepth)
        / max(receiverScale, max(meta00.r, 0.02));
    const float relativeDepth10 = abs(meta10.r - receiverDepth)
        / max(receiverScale, max(meta10.r, 0.02));
    const float relativeDepth01 = abs(meta01.r - receiverDepth)
        / max(receiverScale, max(meta01.r, 0.02));
    const float relativeDepth11 = abs(meta11.r - receiverDepth)
        / max(receiverScale, max(meta11.r, 0.02));
    const float4 depthWeights = float4(
        tap00Valid ? exp2(-relativeDepth00 / depthTolerance) : 0.0,
        tap10Valid ? exp2(-relativeDepth10 / depthTolerance) : 0.0,
        tap01Valid ? exp2(-relativeDepth01 / depthTolerance) : 0.0,
        tap11Valid ? exp2(-relativeDepth11 / depthTolerance) : 0.0);
    const float4 bilinearWeights = float4(
        (1.0 - fraction.x) * (1.0 - fraction.y),
        fraction.x * (1.0 - fraction.y),
        (1.0 - fraction.x) * fraction.y,
        fraction.x * fraction.y);
    const float4 historyWeights = bilinearWeights * depthWeights;
    const float support = dot(historyWeights, float4(1.0, 1.0, 1.0, 1.0));
    if (support < 0.20)
        return currentRadius;

    const float previousRadius = (
        radius00.r * historyWeights.x
        + radius10.r * historyWeights.y
        + radius01.r * historyWeights.z
        + radius11.r * historyWeights.w) / max(support, EFX_EPSILON);

    const float frameScale = EFX_SSGI_GatherResponseFrameScale();
    const float responseSpeed = clamp(EFX_SSGI_GatherResponseSpeed, 0.05, 1.0);
    const float responseAlpha = saturate(1.0 - pow(1.0 - responseSpeed, frameScale));
    const float confidenceRetention = smoothstep(
        confidenceThreshold, min(confidenceThreshold + 0.4, 1.0),
        EFX_Motion_Confidence(motion));
    const float radiusFeedback = saturate(
        (1.0 - responseAlpha)
        * saturate(EFX_SSGI_CameraResponse)
        * saturate(support)
        * confidenceRetention);

    // Log-space interpolation makes proportional radius changes transition
    // smoothly as the receiver moves through the camera's perspective field.
    return exp2(lerp(
        log2(max(currentRadius, EFX_EPSILON)),
        log2(max(previousRadius, EFX_EPSILON)),
        radiusFeedback));
}

// Apply a fixed smooth transition around the shared depth-acceptance threshold.
// The former per-effect shadow feather/influence sliders duplicated the shared
// depth-rejection control and made the gather response harder to tune.
float EFX_SSGI_GatherDepthWeight(float depthWeight, float rejectThreshold)
{
    const float threshold = saturate(rejectThreshold);
    const float feather = 0.06;
    const float lower = max(threshold - feather, 0.0);
    const float upper = min(threshold + feather, 1.0);
    const float transition = smoothstep(lower, max(upper, lower + 1.0e-4),
                                        saturate(depthWeight));
    return saturate(depthWeight) * transition;
}

// Estimate pass: computes the current-frame indirect estimate (deterministic
// gather or ray-traced estimator, with the temporal resolve for the Temporal
// Diffuse Rays implementation) and stores the payload into EFX_SSGI_Temporal
// (RGB = indirect radiance, A = resolved region factor). The diagnostic view
// 6 hands its intermediates through the same payload slots, and the composite
// pass renders them directly.
// ---------------------------------------------------------------------------
void EFX_SSGI_EstimatePS(float4 pos : SV_Position, float2 uv : TEXCOORD, out float4 payloadOut : SV_Target0, out float2 normalOut : SV_Target1, out float2 radiusOut : SV_Target2)
{
    // Invalid by default. The deterministic gather publishes its resolved
    // radius and positioning-space id after the current-frame radius is computed.
    radiusOut = float2(0.0, -1.0);
    // EchelonFX framework control resolution: each per-system Override toggle
    // routes that system to this effect's own uniforms; otherwise the global
    // values published by the "EchelonFX | Framework" effect apply. When the
    // framework is not running, the shipped EchelonFX defaults keep
    // rendering identical.
    float4 EFX_FW0 = EFX_Kernel_Texel(0);
    float4 EFX_FW1 = EFX_Kernel_Texel(1);
    float4 EFX_FW2 = EFX_Kernel_Texel(2);
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_SSGI_FrameCount);
    // Ray Tracing resolution (the shared override contract): texel 7.x carries
    // the framework's global Enable Ray Tracing master switch. Without the
    // local override, the framework switch gates the ray-traced estimator;
    // without the framework the local Override Ray Tracing toggle applies.
    float4 EFX_FW7RT = EFX_Kernel_Texel(7);
    float4 EFX_FW8RT = EFX_Kernel_Texel(8);
    const EFX_RTGlobalState rtState = EFX_Kernel_RTState(EFX_SSGI_OverrideRT, EFX_FWActive, EFX_FW7RT, EFX_FW8RT, EFX_SSGI_RTRayLength, EFX_SSGI_FieldOfView, EFX_SSGI_RTJitterPattern);
    const bool rtEnableResolved = rtState.enabled;
    const bool rtTemporalActive = rtEnableResolved
        && (EFX_SSGI_RTTemporalDenoising
            || EFX_SSGI_RTImplementation == 2
            || EFX_SSGI_RTImplementation == 3);
    const int positionSpace = clamp(EFX_SSGI_PositioningSpace, 0, 2);
    // Adaptive Sampling resolution (the shared override contract): texel 6.y
    // carries the framework's global Adaptive Sampling master switch. Without
    // the local override, a framework switch that is off resolves the policy
    // to Fixed Quality (0); without the framework the local selection applies.
    float4 EFX_FW6AS = EFX_Kernel_Texel(6);
    float4 EFX_FW9AS = 0.0.xxxx;
    // Global Illumination also consumes texel 9.z as the shared color-tap
    // rejection threshold, independently of the sample-budget policy. Read
    // it whenever the framework route is active; the local override selects
    // only this effect's local threshold and budget controls.
    if (!EFX_SSGI_OverrideAS && EFX_FWActive)
    {
        EFX_FW9AS = EFX_Kernel_Texel(9);
    }
    const EFX_AdaptiveSamplingState adaptiveState = EFX_Kernel_AdaptiveSamplingState(EFX_SSGI_OverrideAS, EFX_SSGI_SamplingPolicy, EFX_SSGI_TargetFrameTimeMs, EFX_SSGI_MinimumBudgetRatio, EFX_SSGI_DepthRejectThreshold, EFX_FWActive, EFX_FW6AS, EFX_FW9AS);
    const int samplingPolicyResolved = adaptiveState.policy;
    // The frame-time guard's budget resolution: while Override Adaptive
    // Sampling is off, the FRAMEWORK's own global target and floor (its
    // Adaptive Sampling group: texel 6.w and texel 9.y) drive the guard - the
    // local sliders are inert exactly as their tooltips document. With the
    // framework inactive the shipped local defaults keep rendering
    // identical.
    // Texel 9 is fetched only while the framework route is selected. The
    // budget channel (.y) is consumed by Frame-Time Guard and Hybrid Adaptive;
    // the Skip Low Depth-Weight Color threshold (.z) is independently
    // consumed by GI even when the sample-budget policy is Fixed Quality.
    // The local override selects both per-effect values and avoids this fetch.
    // Skip Low Depth-Weight Color Taps (the shared Skip Low Depth-Weight Color
    // setting): Override Adaptive Sampling OFF -> the framework's global
    // threshold (control texel 9.z), ON -> this effect's local slider; the
    // local value also applies when the framework is not running.
    const float depthRejectResolved = adaptiveState.skipLowDepthWeightThreshold;
    const float asTargetMs   = adaptiveState.targetFrameTimeMs;
    const float asMinRatio   = adaptiveState.minimumBudgetRatio;
    // Centralized depth-range resolution through the shared kernel contract.
    const EFX_DepthState depthState = EFX_Kernel_DepthState(EFX_SSGI_OverrideDepth, EFX_SSGI_DepthLayer, EFX_SSGI_DepthNear, EFX_SSGI_DepthFar, EFX_SSGI_DepthCull, EFX_SSGI_DepthAvailable, EFX_FWActive, EFX_FW0, EFX_FW1);
    const int quality = EFX_Kernel_Quality(EFX_SSGI_Quality, EFX_FWActive, (int)EFX_FW2.z, EFX_KERNEL_QUALITY);
    const int debugMode = EFX_Kernel_Debug(EFX_SSGI_Debug, EFX_FWActive, (int)EFX_FW2.a);
    if (!depthState.usable)
    {
        // Documented neutral fallback for unusable depth: a zero payload and
        // a zero region factor; the composite pass reconstructs the source
        // image untouched and renders the shared depth diagnostic itself.
        // (The backbuffer sample below sits after this early-out so menu and
        // cinematic frames skip the fetch entirely.)
        payloadOut = float4(0.0, 0.0, 0.0, 0.0); normalOut = float2(2.0, 2.0); return;
    }
    float centerDepth = EFX_SampleDepth(uv);
    // Region-first gather gating: the composite fades the raw layer back
    // toward the source by the stored region factor in every blend mode, so
    // wherever the gate is zero (the sky far plane, pixels outside the
    // selected depth range, or the uniform-coherent Intensity-0 bypass) the
    // estimate is provably discarded and skipped. The gate consumes the
    // receiver depth already sampled for the estimator through the
    // bit-identical pre-sampled-depth form (EFX_Kernel_DepthGateD) instead of
    // re-fetching the same texel inside the uv-form gate. The uniform half of
    // the estimator activity (Intensity 0 without the diagnostic view) folds
    // into the presence factor, so the stored region factor is exactly the
    // factor the composite applies - zero whenever the effect cannot
    // contribute, which keeps the composite neutral in every blend mode.
    // Early-Bypass: present — Strength <= 0 (or Intensity <= 0) folds into
    // giUniformActive = 0; the region factor becomes zero and the giActive
    // branch below never enters, so the gather, the ray-traced estimator,
    // the SSIL sub-stage and the backbuffer fetch are all skipped for those
    // pixels (bit-identical fast path to the source through the composite's
    // zero-region gate; debug 6 keeps the estimator alive through the
    // exemption). The strength-zero gate is uniform-coherent (per draw).
    const float giUniformActive = (EFX_SSGI_Intensity > 0.0 && EFX_SSGI_Strength > 0.0 || debugMode == 6) ? 1.0 : 0.0;
    const float geoPresence = (centerDepth < 0.99999) ? 1.0 : 0.0;
    // Vegetation protection (the adaptive-thickness reference lineage): suppresses the GI on
    // foliage/alpha-tested surfaces (high depth-noise). 0 = bit-identical.
    float vegConf = EFX_VegetationConfidence(centerDepth, EFX_SSGI_VegetationProtection);
    const float region = EFX_Kernel_DepthGateD(centerDepth, depthState, geoPresence * giUniformActive * vegConf);
    const bool giActive = region > 0.0;
    float3 indirect = 0.0.xxx;
    float3 usrrReceiverNormal = 0.0.xxx;
    float diagnosticWeightSum = 0.0;
    float diagnosticEdgeSum = 0.0;
    int diagnosticTaps = 0;
    // Ray-traced intermediates for the effect-specific diagnostic (real
    // measured quantities over the traced rays, not synthesized data).
    float rtHitFraction = 0.0;
    float rtMeanHitT = 0.0;
    // Temporal resample support for the diagnostic (the history validity the
    // resolve actually applied).
    float temporalSupport = 0.0;
    // The mousedelta source is a screen-pixel hint, not a camera-angle
    // measurement. Keep it at estimate-function scope because both the
    // deterministic gather and its later radiance resolve consume the value.
    // The opt-in guard leaves the default path free of input-dependent work.
    float mouseMotionActivity = 0.0;
    if (EFX_SSGI_GatherMouseResponse > 0.0)
    {
        const float mouseReferencePixels = max((float)BUFFER_HEIGHT * 0.02, 2.0);
        mouseMotionActivity = saturate(length(EFX_SSGI_MouseDelta)
            / mouseReferencePixels) * saturate(EFX_SSGI_GatherMouseResponse);
    }
    if (giActive)
    {
        // The backbuffer sample rides inside the active gate so inactive
        // pixels (Intensity 0 without debug 6, sky far plane, out-of-range
        // depth) skip the fetch entirely — one backbuffer fetch saved per
        // inactive pixel (bit-identical on the active path: src is referenced
        // only inside this branch, at the BrightnessAdaptive scaling and the
        // deterministic gather's centerLuma).
        float4 src = EFX_SampleColor(uv);
        // ---------------------------------------------------------------
        // Shared estimator geometry (hoisted): the ray-traced branch, the
        // deterministic gather and the SSIL sub-stage all reconstruct the
        // same view-space setup from the same four 1px-neighborhood depth
        // taps, the same FoV tangent pair, the same normal reconstruction,
        // the same indoor/outdoor classifier and the same complexity probe.

        // comment called the re-fetch "unavoidable given the pass structure"
        // - only because the branch structure hid the taps from each other).
        // Hoisting pays the block once for every consumer: identical
        // operations on identical inputs keep every consumer's values
        // bit-identical, and running SSIL alongside the RT/gather estimator
        // no longer pays a second 4-fetch ring, ten view-space conversions,
        // a second normal reconstruction and a second classifier pass.
        // ---------------------------------------------------------------
        float2 px = ReShade::PixelSize;
        // Aspect-correct view-space camera model (Ray-Tracing FoV control).
        // The in-file clamp keeps a hand-edited preset value outside the
        // slider span from collapsing the tangent to zero (the projection
        // would divide by it); the Kernel resolvers clamp the same way.
        float giTanV, giTanH;
        EFX_SSGI_CameraTangentPair(EFX_FWActive, EFX_FW7RT.z, giTanV, giTanH);
        float3 giPosC = EFX_RT_ViewPos(uv, centerDepth, giTanV, giTanH);
        float giDl = EFX_SampleDepth(uv - float2(px.x, 0));
        float giDr = EFX_SampleDepth(uv + float2(px.x, 0));
        float giDu = EFX_SampleDepth(uv - float2(0, px.y));
        float giDd = EFX_SampleDepth(uv + float2(0, px.y));
        float3 giPosL = EFX_RT_ViewPos(uv - float2(px.x, 0), giDl, giTanV, giTanH);
        float3 giPosR = EFX_RT_ViewPos(uv + float2(px.x, 0), giDr, giTanV, giTanH);
        float3 giPosU = EFX_RT_ViewPos(uv - float2(0, px.y), giDu, giTanV, giTanH);
        float3 giPosD = EFX_RT_ViewPos(uv + float2(0, px.y), giDd, giTanV, giTanH);
        float3 giNormal = EFX_RT_NormalFromPositions(giPosC, giPosL, giPosR, giPosU, giPosD);
        usrrReceiverNormal = giNormal;
        // Indoor/outdoor classifier (shared EFX_IndoorFactor): reuses the
        // four cardinal depths sampled above - zero extra fetches. The
        // derived emphases attenuate the RT/SSIL payloads and modulate the
        // gather's Depth Falloff in open areas; at IndoorOutdoor = 0 they
        // are 1.0 (bit-identical, no-op).
        float giIndoor = EFX_IndoorFactor(centerDepth, float4(giDl, giDr, giDu, giDd));
        // Tier-2 environment openness probe (shared EFX_EnvironmentOpenness):
        // four corner taps at 3% screen distance detect background/sky/
        // horizon beyond the 1px cardinal ring. Combined as indoor * (1 -
        // openness) so it only suppresses enclosure (a doorway/porch receiver
        // reads enclosed at 1px but the wide probe catches the open sky
        // beyond). Gated by IndoorOutdoor (uniform-coherent): at 0 the probe
        // fetches are skipped and openness is 0 (bit-identical).
        float giOpenness = 0.0;
        if (EFX_SSGI_IndoorOutdoor > 0.0)
            giOpenness = EFX_EnvironmentOpenness(uv, centerDepth);
        giIndoor *= (1.0 - giOpenness);
        // Complexity probe reuses the cardinal taps (uniform-coherent: at
        // the fixed policy the arithmetic is skipped). The gather keeps its
        // own radius-scaled axis-tap signal below - a deliberately finer
        // complexity measure for its tap-count scaling.
        float giEdgeComplexity = 1.0;
        // Resolved-policy gating (the shared override contract): the raw
        // local uniform would run the complexity arithmetic even while the
        // framework's global master switch resolves the policy to Fixed
        // Quality, whose budget call then discards the result.
        if (samplingPolicyResolved == 1 || samplingPolicyResolved == 3)
        {
            float giDepthRange = max(max(abs(centerDepth - giDl), abs(centerDepth - giDr)),
                                     max(abs(centerDepth - giDu), abs(centerDepth - giDd)));
            giEdgeComplexity = saturate(giDepthRange * 32.0);
        }
        // The ray-traced estimator's gate sits at the march's sky escape
        // (EFX_RT_SKY_Z): a receiver at or beyond it would only trace rays
        // that sky-escape - correct but wasted work - so the RT branch hands
        // those receivers to the deterministic gather below (its own

        // pass the gather's bilateral test, so the ring reads mostly-sky
        // radiance there, and the temporal implementations resolve that
        // gather estimate non-temporally in this narrow band - the
        // documented convergence exception).
        //
        if (rtEnableResolved && centerDepth < EFX_RT_SKY_Z)
        {
            // ---------------------------------------------------------------
            // Ray-traced indirect estimator (shared contract,
            // EchelonFX_RayTracing.fxh): quality-scaled cosine-hemisphere
            // rays marched through the depth buffer; each validated hit
            // contributes the hit pixel's radiance with a linear distance
            // falloff. Sky escapes contribute nothing (the sun disk would
            // blow the layer out through the same fetch), matching the
            // deterministic gather's depth-rejection behavior at the far
            // plane. Temporal Diffuse Rays (implementation 2) runs the
            // Diffuse Rays estimator and then resolves the validated
            // history through the shared motion-vector contract.
            // ---------------------------------------------------------------
            // Shared estimator geometry (the hoisted block above): view-space
            // positions, normal, indoor/outdoor emphasis and complexity all
            // come from the block every estimator consumes. rtEmphasis
            // attenuates the RT payload in open areas; at IndoorOutdoor = 0
            // it is 1.0 (bit-identical, no-op).
            float rtEmphasis = lerp(1.0, giIndoor, EFX_SSGI_IndoorOutdoor);
            // reference ray/step ladder: power-of-2 ray counts (1/2/4/8) exploit
            // the R2 stratification of EFX_RT_SampleXi at dyadic sample counts
            // (the lattice's optimal stratification points), so each tier's
            // added rays halve the per-pixel variance instead of just adding
            // one more direction. Step counts 8/12/16/24 keep the front-load
            // near-origin density while extending the far reach at Ultra for

            int rtRays = (quality == 0) ? 1 : ((quality == 1) ? 2 : ((quality == 2) ? 4 : 8));
            int rtSteps = (quality == 0) ? 8 : ((quality == 1) ? 12 : ((quality == 2) ? 16 : 24));
            rtSteps = EFX_AdaptiveSampleCount(rtSteps, min(4, rtSteps), samplingPolicyResolved,
                giEdgeComplexity, EFX_SSGI_FrameTimeMs, asTargetMs, asMinRatio);
            // Screen-radius footprint converted to a view-space reach at the
            // receiver depth, scaled by the Ray Length multiplier (the
            // documented mapping; the Radius control's gather meaning is
            // unchanged).
            // Spread geometry reach (the linear-trace BounceSpread lineage): scales
            // the RT ray length so higher Spread pushes indirect light further
            // along the hemisphere rays (1.5 full-scale -> 1.75x reach) without
            // touching the tap count or the Radius gather semantics. At Spread =
            // 0 the factor is 1.0 (bit-identical). The magnitude lift rides the
            // composite payload (spreadBoost below), not the estimator input, so
            // the temporal history is not poisoned by the reach scaling.
            float rayLen = EFX_SSGI_Radius * 2.0 * giTanV * max(centerDepth, 0.05) * rtState.rayLength * (1.0 + EFX_SSGI_Spread * 0.5);
            // Bent-normal hemisphere centering (the shared Lighting-family
            // bent-normal bus): recenter the diffuse/glossy hemisphere on
            // the least-occluded direction behind the guidance slider. The
            // blend agreement-scales (a bent normal dipping toward the
            // tangent plane fades the guidance) so the hemisphere never
            // reorients below its own surface; a stale bus or a no-data
            // sentinel keeps the geometric hemisphere. 0 (the default)
            // skips the fetch entirely (bit-identical).
            float3 hemisphereNormal = giNormal;
            if (EFX_SSGI_BentNormalGuidance > 0.0 && EFX_RT_AOBusFresh((float)EFX_SSGI_FrameCount))
            {
                bool bentValid;
                float3 bentDir = EFX_RT_BentNormalSample(uv, bentValid);
                if (bentValid)
                {
                    float guideScale = EFX_SSGI_BentNormalGuidance * saturate(dot(bentDir, giNormal) * 4.0);
                    hemisphereNormal = EFX_SafeNormalize(lerp(giNormal, bentDir, saturate(guideScale)));
                }
            }
            float3 tangent, bitangent;
            EFX_RT_TangentFrame(hemisphereNormal, tangent, bitangent);
            float jitter = EFX_RT_JitterEx(pos.xy, rtState.temporalJitter, rtState.jitterPattern);
            // Tier 2 wiring: the blue-noise rank/offset stratified sample
            // pair (opt-in, the Jimenez/Drobot lineage over the suite's
            // shared 64x64 high-pass-ranked dither tile). Two decorrelated
            // rank/offset fetches (a half-tile shifted second draw) source
            // the two stratified dimensions below; the pair's frame-phase
            // rotation follows the shared Jitter Pattern selector (off =
            // frame-stable, the same policy EFX_RT_JitterEx applies). The
            // uniform-coherent gate keeps both fetches off the default path.
            float bnRankX, bnOffsetX, bnRankY, bnOffsetY;
            if (EFX_SSGI_BNStratification)
            {
                float bnFramePhase = rtState.temporalJitter
                    ? (EFX_RT_FrameIndex - 64.0 * floor(EFX_RT_FrameIndex / 64.0)) : 0.0;
                EFX_RT_BNRankOffset(pos.xy, bnFramePhase, bnRankX, bnOffsetX);
                EFX_RT_BNRankOffset(pos.xy + float2(31.0, 31.0), bnFramePhase, bnRankY, bnOffsetY);
            }
            else
            {
                bnRankX = 0.0; bnOffsetX = 0.0; bnRankY = 0.0; bnOffsetY = 0.0;
            }
            float3 accum = 0.0;
            float hitCount = 0.0;
            float hitTAccum = 0.0;
            // The hit statistics feed only the view-6 diagnostic readout
            // (rtMeanHitT is consumed by the view-6 ternary alone): the
            // accumulators ride a uniform-coherent gate so non-diagnostic
            // frames skip the bookkeeping inside the march loop.
            const bool hitStatsNeeded = (debugMode == 6);
            [loop] for (int ray = 0; ray < rtRays; ++ray)
            {
                // Tier 2 wiring: the per-ray sample coordinate rides the
                // opt-in blue-noise rank/offset stratified pair (each
                // dimension its own stratified 1D sequence - spatial rank
                // rotation + phase shift, temporally rotated) or the shared
                // R2 lattice anchored at the jitter phase (the default).
                float2 xi = EFX_SSGI_BNStratification
                    ? float2(EFX_RT_BNSample(bnRankX, bnOffsetX, ray, rtRays),
                             EFX_RT_BNSample(bnRankY, bnOffsetY, ray, rtRays))
                    : EFX_RT_SampleXi(jitter, ray);
                float3 rayDir;
                if (EFX_SSGI_RTImplementation == 3)
                {
                    // Glossy VNDF Rays (the variance-moments GI lineage): the reflected
                    // half vector is sampled from the GGX visible-normal
                    // distribution (Heitz 2018, the shared EFX_RT_VNDFNormal),
                    // so the glossy indirect lobe keeps its grazing-angle
                    // energy where a cosine hemisphere would wash it out.
                    // EFX_RT_NormalFromPositions returns the camera-facing
                    // normal (toward -z), and EFX_RT_MarchView marches a
                    // direction toward the camera plane until it crosses it,
                    // so the valid lobe is the one above THAT hemisphere. The

                    // it rejected the physically valid toward-camera lobe and
                    // kept back-facing rays. Test the geometric hemisphere
                    // instead and fall back to the cosine direction only when
                    // the sample drops below the surface.
                    float3 viewDir = EFX_SafeNormalize(giPosC);
                    float roughProxy = saturate(EFX_SSGI_RTRoughness);
                    float3 sampledNormal = EFX_RT_VNDFNormal(xi, -viewDir, hemisphereNormal, roughProxy * roughProxy);
                    float3 vndfDir = reflect(viewDir, sampledNormal);
                    rayDir = (dot(vndfDir, hemisphereNormal) > 1.0e-3) ? vndfDir
                        : EFX_RT_CosineDirection(xi, hemisphereNormal, tangent, bitangent);
                }
                else
                {
                    rayDir = EFX_RT_CosineDirection(xi, hemisphereNormal, tangent, bitangent);
                }
                // Stride-consistent hit band from the ray's own depth travel,
                // floored so the first strides cannot miss a grazing surface
                // through a sub-texel band.
                float strideZ = abs(rayDir.z) * rayLen / (float)rtSteps;
                float thicknessZ = max(strideZ * 1.25, 1.0e-3);
                EFX_RT_MarchResult march = EFX_RT_MarchView(giPosC, rayDir, rayLen, rtSteps, thicknessZ,
                    giTanV, giTanH, 2, (quality == 0) ? 1 : 0, 1); // refineSteps=2 (bisection on the crossing interval — was 0, leaving hit UVs at coarse stride precision and forcing the LOD up)
                if (march.hit && !march.sky)
                {
                    float hitScreenDist = length(march.uv - uv) * max(BUFFER_WIDTH, BUFFER_HEIGHT);
                    // reference cone-tracing LOD: the cone half-angle combines
                    // with the hit distance to select the mip LOD, so the
                    // gather averages the hit's neighborhood at the
                    // footprint the cone actually covers (the Crassin voxel
                    // cone-tracing lineage). The Glossy VNDF implementation
                    // derives its cone half-angle from its own perceptual
                    // roughness (the lobe's physical cone width - a
                    // near-mirror lobe at 0.05 keeps a tiny footprint, a
                    // fully rough lobe at 1.0 spans the prefiltered pyramid);
                    // this restores the cone term through a control the

                    // LOD in every configuration). The diffuse
                    // implementations keep the exact screen-distance form
                    // (coneSpread 0, bit-identical to the shipped behavior).
                    float coneSpread = (EFX_SSGI_RTImplementation == 3) ? EFX_SSGI_RTRoughness : 0.0;
                    float coneLodTerm = coneSpread * hitScreenDist * 0.5;
                    float hitLod = clamp(log2(max((hitScreenDist + coneLodTerm) / 2.0, 1.0)), 0.0, 5.0);
                    float3 hitColor = tex2Dlod(EFX_RT_SceneMipsLinear, float4(march.uv, 0.0, hitLod)).rgb;
                    // Multi-bounce via history feedback (the variance-moments GI lineage):
                    // the hit color is brightened by the GI already accumulated
                    // at the hit pixel in previous frames, so over multiple
                    // frames the GI converges toward true multi-bounce indirect
                    // lighting. Opt-in via the Multi-Bounce slider; 0 (the
                    // default) is single-bounce (bit-identical).
                    if (EFX_SSGI_MultiBounce > 0.0)
                    {
                        // History freshness for the raw history fetch: the
                        // multi-bounce boost consumes the history texel
                        // directly (there is no motion reprojection here -
                        // the hit may sit anywhere on screen), so the texel's
                        // own frame tag is the validity gate. A texel not
                        // written by the PREVIOUS frame's store pass (the
                        // technique disabled, the first frame, a diagnostic-
                        // frame poison tag) contributes nothing instead of
                        // leaking a stale payload into the energy feedback.
                        // reference stability: the feedback is luminance-bounded so
                        // the multiplicative accumulation cannot diverge even
                        // when the hit luminance exceeds 1/MultiBounce (HDR
                        // pixels, an HDR Lightmap lift, or a firefly that
                        // survived its own ContributionLimit clamp). The
                        // luminance floor (max(prevLuma, 1e-3)) guards the
                        // rcp against a zero-history case; the per-frame
                        // bound (1 + MultiBounce * min(prevLuma, 4.0)) keeps
                        // the multiplicative gain in a stable range while
                        // preserving the documented single-bounce behavior at
                        // 0.
                        float4 prevGI4 = tex2Dlod(EFX_SSGI_HistoryPoint, float4(march.uv, 0.0, 0.0));
                        float3 prevGI = (abs(prevGI4.a - EFX_FrameTag(EFX_PreviousFrameIndex(EFX_SSGI_FrameCount))) < 0.25)
                            ? prevGI4.rgb : 0.0.xxx;
                        // Luminance-normalized, bounded feedback: identical to

                        // stays under 4.0, and capped above so HDR history
                        // cannot diverge the accumulation. prevLuma floor
                        // guards the rcp.
                        float prevLuma = max(EFX_Luma(prevGI), 1.0e-3);
                        float bounceScale = EFX_SSGI_MultiBounce * min(prevLuma, 4.0) / prevLuma;
                        hitColor *= (1.0 + prevGI * bounceScale);
                        hitColor = min(hitColor, 16.0); // bounded headroom
                        // Cross-effect bounce (the shared Lighting-family
                        // reflection-radiance bus): the multi-bounce
                        // brightening additionally considers the reflected
                        // radiance accumulated at the hit pixel (the
                        // Reflections effect's history), so a mirror or wet
                        // surface feeding a GI ray contributes its
                        // reflections to the bounce. Gated on the control
                        // and the shared freshness probe; a stale bus
                        // safely skips the term (bit-identical at 0).
                        if (EFX_SSGI_CrossEffectBounce > 0.0 && EFX_RT_ReflectionBusFresh((float)EFX_SSGI_FrameCount))
                        {
                            // reference stability: the cross-effect bounce is
                            // luminance-bounded by the same form as the
                            // primary multi-bounce feedback (normalized by
                            // its own luminance, capped at 4.0), so a
                            // bright reflection history cannot diverge the
                            // GI accumulation. The reflection history's
                            // 0.0001 floor is unconditional on the SSR side;
                            // its same-depth neighborhood clamp applies only
                            // while SSR's Temporal Accumulation is enabled
                            // (the bus is read regardless of that setting),
                            // so the luminance bound here - not the SSR
                            // clamp - is what guarantees non-divergence in

                            // claimed the SSR clamp as an unconditional
                            // precondition; it is a best-effort stabilizer,
                            // not a guarantee). It is

                            // prevReflLuma stays under 4.0.
                            float3 prevRefl = tex2Dlod(EFX_RT_ReflectionHistoryPoint, float4(march.uv, 0.0, 0.0)).rgb;
                            float prevReflLuma = max(EFX_Luma(prevRefl), 1.0e-3);
                            float crossBounceScale = EFX_SSGI_CrossEffectBounce * min(prevReflLuma, 4.0) / prevReflLuma;
                            hitColor *= (1.0 + prevRefl * crossBounceScale);
                            hitColor = min(hitColor, 16.0); // bounded headroom
                        }
                    }
                    // Linear distance falloff: near hits carry the indirect
                    // event at full strength, far hits fade (the geometric
                    // analogue of the gather's bilateral falloff).
                    float3 radiance;
                    if (EFX_SSGI_OklabDistance > 0.0)
                    {
                        // Oklab distance attenuation (the uber-RT lineage):
                        // divide the Oklab lightness channel by a distance-
                        // dependent factor for a perceptually uniform falloff.
                        // Coefficient note: the divisor's distance term is
                        // (coefficient - 1) * t, so attenuation engages only

                        // pow(s, 8) * 30 curve stayed below 1 across the lower
                        // two-thirds of the slider (s <~ 0.65) and those steps
                        // did nothing. The remapped coefficient 1 + 29 * s^8
                        // keeps both anchors (no attenuation at 0 - the
                        // control stays off there - and the same coefficient
                        // 30 at the maximum) and rises monotonically from the

                        // upper range it reads at most one coefficient unit
                        // (3% of the maximum) above the old curve, converging
                        // exactly at the maximum.
                        float oklCoeff = 1.0 + 29.0 * pow(max(EFX_SSGI_OklabDistance, 0.0), 8.0);
                        float3 okl = EFX_RT_RGBtoOKL(hitColor);
                        okl.x /= max(1.0, oklCoeff * march.t + 1.0 - march.t);
                        radiance = EFX_RT_OKLtoRGB(okl);
                    }
                    else
                        radiance = hitColor * (1.0 - march.t);
                    // Color Bleed saturation control (matching the gather
                    // form, applied to the ray-traced hit radiance so the
                    // control is meaningful in RT mode too): 0 = achromatic

                    // form was too subtle (hitChroma ~1 for most colors, so

                    // RT-neutral form left the slider dead in RT mode.
                    float hitLuma = EFX_Luma(hitColor);
                    radiance = lerp(hitLuma.xxx, radiance, saturate(EFX_SSGI_ColorBleed));
                    // Opt-in firefly clamp against the hit pixel's luminance
                    // (the Contribution limit semantics, shared domain).
                    radiance = (EFX_SSGI_ContributionLimit > 0.0)
                        ? min(radiance, max(EFX_Luma(hitColor), 0.0).xxx * EFX_SSGI_ContributionLimit)
                        : radiance;
                    if (EFX_SSGI_RTImplementation == 1)
                    {
                        // Approximate second transport bounce: a small
                        // brightness-weighted absolute-radiance gather around
                        // the hit feeds half of its mean into the layer
                        // (bounded 4-tap ring, the same domain contract as the
                        // deterministic gather).
                        float2 bounceRadius = px * 3.0;
                        float3 bounceAccum = 0.0;
                        [unroll] for (int b = 0; b < 4; ++b)
                        {
                            float2 bounceUV = march.uv + EFX_SSGI_Dirs[b] * bounceRadius;
                            float3 bounceColor = tex2Dlod(EFX_RT_SceneMipsLinear, float4(bounceUV, 0.0, 0.0)).rgb;
                            bounceAccum += bounceColor * EFX_Luma(bounceColor);
                        }
                        radiance += bounceAccum * (0.125 * (1.0 - march.t));
                    }
                    accum += radiance;
                    if (hitStatsNeeded) { hitCount += 1.0; hitTAccum += march.t; }
                }
                // Sky-as-ambient (the bounded-filter / uber-RT lineage): sky-escape
                // rays contribute a sky-color ambient term scaled by the
                // cosine falloff and the march distance, so outdoor scenes
                // get sky fill instead of zero indirect from sky directions.
                // The default sky color (black) produces zero contribution

                else if (march.sky && any(EFX_SSGI_SkyColor > 0.0))
                {
                    float skyAmbient = saturate(dot(giNormal, rayDir));
                    accum += EFX_SSGI_SkyColor * skyAmbient * (1.0 - march.t);
                    if (hitStatsNeeded) { hitCount += 1.0; hitTAccum += march.t; }
                }
            }
            indirect = accum / max((float)rtRays, 1.0);
            // Tier 2 wiring: bent-normal specular occlusion (the shared
            // EFX_RT_SpecularOcclusion foundation, the Horvath bent-cone
            // energy law) on the glossy indirect evidence (opt-in, applied
            // once per receiver - the visibility cone is a pixel property,
            // not a per-ray one). The bent normal comes from the shared
            // Lighting-family bus (the same source Bent Normal Guidance
            // reads); a stale bus safely keeps the unoccluded term. 0 (the
            // default) is bit-identical.
            if (EFX_SSGI_SpecularOcclusion > 0.0 && EFX_SSGI_RTImplementation == 3
                && EFX_RT_AOBusFresh((float)EFX_SSGI_FrameCount))
            {
                bool soValid;
                float3 soBent = EFX_RT_BentNormalSample(uv, soValid);
                if (soValid)
                {
                    float soTerm = EFX_RT_SpecularOcclusion(-EFX_SafeNormalize(giPosC), soBent,
                                                            EFX_SSGI_RTRoughness);
                    indirect *= lerp(1.0, soTerm, saturate(EFX_SSGI_SpecularOcclusion));
                }
            }
            rtHitFraction = hitCount / max((float)rtRays, 1.0);
            rtMeanHitT = hitTAccum / max(hitCount, 1.0);
            if (rtTemporalActive)
            {
                // Resolve validated history through the shared motion-vector
                // contract and blend it under History Weight. This includes
                // Diffuse Rays and Hit Bounce when Temporal Denoising is on;
                // Temporal Diffuse and Glossy VNDF always use this path. A
                // rejected or expired history (no publication, invalid vector,
                // failed confidence, out-of-bounds reprojection, stale frame
                // tag or disocclusion) degrades to the current-frame estimate,
                // never an unvalidated ghost. The helper returns
                // the final feedback factor (History Weight scaled by the
                // resample support and, when enabled, the adaptive-feedback
                // and motion-decay modulations).
                // Neutral bypass (the shared AO/SSR pattern): the chain's
                // feedback is the History Weight scaled by only-decreasing
                // modulations, so at History Weight 0 with Oklab Temporal off
                // the blend is the identity and every fetch/validation below
                // is dead work (the documented "0 keeps only the current
                // frame"; the diagnostic's temporalSupport reads 0 either
                // way). The Oklab path is exempt from the bypass: its
                // encode/decode round trip is not bit-exact, so it must keep
                // running even at zero feedback.
                if ((EFX_SSGI_HistoryWeight > 0.0 || EFX_SSGI_OklabTemporal > 0.0)
                    && EFX_Motion_Published(EFX_SSGI_FrameCount))
                {
                    float4 motion = EFX_Motion_Sample(uv);
                    // The consumer-side confidence threshold applies only
                    // while Override Motion Vectors is enabled; otherwise the
                    // provider's publish-side gate governs (the -1 sentinel
                    // selects the contract default inside the shared helper).
                    float confidenceThreshold = EFX_SSGI_OverrideMotion ? EFX_SSGI_MotionConfidence : -1.0;
                    float4 history = EFX_RT_TemporalHistory(uv, centerDepth, EFX_SSGI_HistoryPoint,
                        motion, (float)EFX_SSGI_FrameCount, confidenceThreshold,
                        false, false, indirect, EFX_SSGI_HistoryWeight,
                        EFX_SSGI_AdaptiveFeedback, EFX_SSGI_MotionDecay, EFX_SSGI_CatmullRomHistory);
                    temporalSupport = history.a;
                    // Oklab temporal blend (the uber-RT Oklab-blend lineage): at 0 the
                    // blend is the shipped linear lerp (bit-identical); at 1
                    // the full Oklab perceptual interpolation replaces it. The
                    // uniform-coherent branch skips the perceptual conversion
                    // when disabled, matching the SSR pattern — the RT path is
                    // gated to temporal impls only, but the neutral OklabTemporal
                    // = 0 configuration must still skip the work.
                    float3 linearBlend = lerp(indirect, history.rgb, history.a);
                    if (EFX_SSGI_OklabTemporal > 0.0)
                        indirect = lerp(linearBlend, EFX_OklabLerp(indirect, history.rgb, history.a), EFX_SSGI_OklabTemporal);
                    else
                        indirect = linearBlend;
                }
            }
            // Indoor/outdoor RT gating: attenuate the RT estimate (the current
            // frame accumulator and the temporal-resolved blend alike) in open
            // areas so the ray-traced GI emphasizes enclosed spaces and fades
            // in open outdoor scenes where rays escape to sky. At IndoorOutdoor
            // = 0 rtEmphasis is 1.0 (bit-identical, no-op multiply).
            indirect *= rtEmphasis;
        }
        else
        {
        // Deterministic gather: the six deterministic implementations are technically
        // distinct parameterizations of one shared hemisphere-projected,
        // distance-weighted kernel sampling the scene mip pyramid at
        // cone-tracing LODs (the HBAO/GTAO/depth-damped-RT lineage).
        float3 accum = 0.0;
        float weightSum = 0.0;
        // Resolve feature flags once. The loop uses scalar interpolation rather than
        // divergent per-sample implementation branches where possible.
        float useExtendedRadius = (EFX_SSGI_Implementation != 0) ? 1.0 : 0.0;
        float multiScaleMode = (EFX_SSGI_Implementation == 4) ? 1.0 : 0.0;
        // Per-implementation tuned rejection base rates (soft 18 / sharp 65),
        // scaled by the Depth falloff control; the control's midpoint maps to
        // exactly 1.0, so the shipped default reproduces the shipped rate.
        float depthFalloff = ((EFX_SSGI_Implementation == 1 || EFX_SSGI_Implementation == 3 || EFX_SSGI_Implementation == 4) ? 65.0 : 18.0)
            * exp2((EFX_SSGI_DepthFalloff - 0.5) * 2.0);

        // too subtle - the chromaticRatio has magnitude ~1, so the lerp barely
        // changed anything - and it was 0 for the default impl, so Color Bleed
        // had no effect at all there).
        float edgeAware = (EFX_SSGI_Implementation == 3 || EFX_SSGI_Implementation == 4) ? 1.0 : 0.0;
        // Compute the current receiver's perspective-projected radius using
        // a fixed, edge-aware spatial blend. The original gather directions,
        // quality-selected tap count and radiance weights remain unchanged.
        float depthRadius = EFX_SSGI_SmoothedGatherRadius(uv, centerDepth, positionSpace);
        if (!rtEnableResolved)
            depthRadius = EFX_SSGI_TemporalGatherRadius(
                uv, centerDepth, depthRadius, positionSpace, mouseMotionActivity);
        radiusOut = float2(depthRadius, (float)positionSpace);
        // View-space normal reconstruction and the hemisphere projection run
        // on the shared estimator geometry hoisted above (the
        // HBAO/GTAO/SSIL lineage): the receiver normal projects samples onto
        // the upper hemisphere, so samples above the surface contribute more
        // than grazing-angle samples. This closes the quality gap identified

        // “bilateral weight already approximates this” tradeoff was wrong for
        // edge-aware and multi-scale implementations).
        // Indoor/outdoor Depth Falloff adaptation: the shared giIndoor factor
        // (already folded with the openness probe) adapts the rejection rate
        // to the depth environment - tighter contact indoors (x1.4, sharper
        // rejection), looser outdoors (x0.6, smoother across vast depth
        // ranges). At IndoorOutdoor = 0 the modulation is identity
        // (bit-identical). The same factor gates the extra Depth Bias
        // tolerance in the gather loops below.
        depthFalloff *= lerp(1.0, lerp(0.6, 1.4, giIndoor), EFX_SSGI_IndoorOutdoor);
        // Cache the same four cardinal depths used by the gather. Multi-scale mode
        // uses 0.75 radius for these four offsets, exactly matching its first loop band.
        // The Light-Source Emitter Gather (impl 5) consumes neither the axis
        // depths nor the edge-complexity probe they feed unless the adaptive
        // sampling policy needs the complexity signal for its tap count -
        // skip the four fetches there (they were paid unconditionally).
        float edgeComplexity = 1.0;
        float4 axisDepths = float4(0.0, 0.0, 0.0, 0.0);
        if (EFX_SSGI_Implementation != 5 || samplingPolicyResolved == 1 || samplingPolicyResolved == 3)
        {
            float axisScale = (multiScaleMode > 0.5) ? 0.75 : 1.0;
            float2 axisRadius = depthRadius * axisScale;
            axisDepths = float4(
                EFX_SampleDepth(uv + float2(axisRadius.x, 0.0)),
                EFX_SampleDepth(uv - float2(axisRadius.x, 0.0)),
                EFX_SampleDepth(uv + float2(0.0, axisRadius.y)),
                EFX_SampleDepth(uv - float2(0.0, axisRadius.y)));
            if (samplingPolicyResolved == 1 || samplingPolicyResolved == 3)
            {
                float depthRange = max(max(abs(axisDepths.x - centerDepth), abs(axisDepths.y - centerDepth)),
                                       max(abs(axisDepths.z - centerDepth), abs(axisDepths.w - centerDepth)));
                edgeComplexity = saturate(depthRange * 32.0);
            }
        }
        int requestedSamples = (quality == 0) ? 4 : ((quality == 1) ? 6 : ((quality == 2) ? 8 : 12));
        if (EFX_SSGI_BrightnessAdaptive > 0.0)
        {
            float bScale = lerp(1.0, 1.0 - saturate(EFX_Luma(src.rgb)), EFX_SSGI_BrightnessAdaptive);
            requestedSamples = max(min(4, requestedSamples), 1 + (int)ceil(bScale * (float)(requestedSamples - 1)));
        }
        int count = EFX_AdaptiveSampleCount(requestedSamples, min(4, requestedSamples),
            samplingPolicyResolved, edgeComplexity, EFX_SSGI_FrameTimeMs,
            asTargetMs, asMinRatio);
        if (EFX_SSGI_Implementation == 5)
        {
            // -------------------------------------------------------------
            // Light-Source Emitter Gather (the linear-trace SSGI lineage):
            // sampled neighbors whose luminance clears the Emitter
            // Threshold act as light emitters and contribute their ABSOLUTE
            // radiance (color x luminance - the reference's brightness-
            // squared energy form), scaled by the soft bilateral depth
            // weight and a radial falloff across the disc; the estimate is
            // the plain mean over the taps, so non-emitter taps contribute
            // exactly zero instead of re-normalizing the result.
            // Ported deviations, each deliberate and documented:
            //   - the reference's random-angle/random-radius disc becomes
            //     the shared 12-direction ring with a golden-ratio radial
            //     distribution (bias-free first moment, deterministic,
            //     bounded - no per-pixel rand() hash);
            //   - the reference's per-sample normal agreement is now provided
            //     via the shared receiver normal reconstruction (the giNormal
            //     computed above) projected onto each emitter direction — the

            //     approximation by the bilateral depth weight;
            //   - the reference gates the RECEIVER by brightness and
            //     spreads the seeded buffer with two separable blur
            //     cascades; the single-pass architecture replaces both with
            //     the direct emitter gather plus the shared region/depth
            //     gating, and the ray-traced Hit Bounce supplies the second bounce.
            // The ring jitter reuses the shared interleaved gradient noise
            // (frame-stable - a fixed dither, no shimmer). The rejection rate
            // reuses the enclosing depthFalloff directly: at impl 5 the base
            // is the soft 18.0 (impl 5 is outside the sharp {1,3,4} set) and
            // the shared indoor modulation (the same lerp form the hoisted
            // classifier applies to every estimator) keeps the identity, so

            // bit-exact duplicate (one exp2 + two lerps saved per pixel).
            float ringJitter = EFX_RT_IGN(pos.xy);
            [loop] for (int i = 0; i < count; ++i)
            {
                // Golden-ratio radial distribution over the disc, kept off
                // the receiver texel (radial in [0.15, 1)).
                float radial = 0.15 + 0.85 * frac(ringJitter + (float)i * 0.6180339887);
                float2 emitterUV = uv + EFX_SSGI_Dirs[i] * (depthRadius * radial);
                float neighborDepth = EFX_SampleDepth(emitterUV);
                // View-space hemisphere projection (the HBAO/GTAO lineage):
                // weight by the cosine of the angle between the receiver
                // normal and the direction to the emitter, so emitters above
                // the receiver surface contribute more than below-horizon ones.
                float3 giEmitterPos = EFX_RT_ViewPos(emitterUV, neighborDepth, giTanV, giTanH);
                float giEmitterNDotD = max(0.0, dot(giNormal, EFX_SafeNormalize(giEmitterPos - giPosC)));
                float depthDifference = max(abs(neighborDepth - centerDepth) - EFX_SSGI_DepthBias, 0.0);
                // Indoor/outdoor Depth Bias adaptation: extra rejection
                // tolerance outdoors to suppress self-occlusion noise across
                // vast depth ranges. At IndoorOutdoor = 0 the extra is 0.
                depthDifference = max(depthDifference - (1.0 - giIndoor) * 0.008 * EFX_SSGI_IndoorOutdoor, 0.0);
                float depthWeight = exp2(-depthDifference * depthFalloff);
                // Reject negligible bilateral weights before sampling color (the
                // shared early-rejection policy), expressed as a positive if-guard
                // instead of a dynamic continue: the suite's loop-shape discipline
                // avoids runtime-guarded continue/break even inside [loop] bodies (the
                // AO gather's early-reject and every march form the same shape; some
                // drivers reject dynamic continues at runtime even when the offline
                // compile passes). Bit-identical: the guarded body is the same code.
                const float gatherDepthWeight = EFX_SSGI_GatherDepthWeight(
                    depthWeight, depthRejectResolved);
                if (gatherDepthWeight > EFX_EPSILON)
                {
                    float emitterScreenDist = length(emitterUV - uv) * max(BUFFER_WIDTH, BUFFER_HEIGHT);
                    float emitterLod = clamp(log2(max(emitterScreenDist / 2.0, 1.0)), 0.0, 5.0);
                    float3 neighbor = tex2Dlod(EFX_RT_SceneMipsLinear, float4(emitterUV, 0.0, emitterLod)).rgb;
                    float neighborLuma = EFX_Luma(neighbor);
                    // Gather-confidence diagnostics (view 6): the depth weights
                    // that actually applied, over accepted taps (the shared
                    // green-channel readout semantics). Uniform-coherent gate:
                    // non-diagnostic frames skip the bookkeeping (the consumer
                    // ternary only reads it under view 6).
                    if (debugMode == 6)
                    {
                    diagnosticWeightSum += gatherDepthWeight;
                    diagnosticTaps += 1;
                    }
                    // The emitter gate: only neighbors brighter than the
                    // threshold radiate. An arithmetic select keeps the loop
                    // branch-free per tap.
                    float emitterGate = (neighborLuma > EFX_SSGI_EmitterThreshold) ? 1.0 : 0.0;
                    // Radial falloff across the disc (the reference's
                    // 1 - smoothstep(0, radius, dist) form; edges 0 < 1 legal).
                    float radialFalloff = 1.0 - smoothstep(0.0, 1.0, radial);
                    float attenuation = gatherDepthWeight * radialFalloff * emitterGate * giEmitterNDotD;
                    // Color Bleed (the shared saturation blend, the same lerp from
                    // luma to full color the shared gather and the ray-traced hit
                    // path apply): 0 renders the emitter light achromatic, 1 keeps
                    // the emitter's full color - the control now holds its documented
                    // meaning in this implementation too (it was silently always
                    // full color here, more saturated than every other implementation
                    // at the same setting).
                    float3 fullColor = neighbor * neighborLuma;
                    float3 radiance = lerp(neighborLuma.xxx, fullColor, saturate(EFX_SSGI_ColorBleed));
                    // The shared firefly clamp against the emitter's luminance.
                    radiance = (EFX_SSGI_ContributionLimit > 0.0)
                        ? min(radiance, max(neighborLuma, 0.0).xxx * EFX_SSGI_ContributionLimit)
                        : radiance;
                    accum += radiance * attenuation;
                }
            }
            // The reference normalizes by the tap count (Intensity / Samples
            // in its terms): non-emitter taps legitimately contribute zero.
            indirect = accum / max((float)count, 1.0);
        }
        else
        {
        float centerLuma = EFX_Luma(src.rgb);
        [loop] for (int i = 0; i < count; ++i)
        {
            float extendedSample = useExtendedRadius * step(4.0, (float)i);
            float scale = lerp(1.0, 1.75, extendedSample);
            if (multiScaleMode > 0.5)
                scale = (i < 4) ? 0.75 : ((i < 8) ? 1.65 : 2.5);
            float2 sampleUV = uv + EFX_SSGI_Dirs[i] * depthRadius * scale;
            float neighborDepth = (i < 4) ? EFX_AxisDepthAt(axisDepths, i) : EFX_SampleDepth(sampleUV);
            // View-space hemisphere projection (the HBAO/GTAO lineage):
            // weight by the cosine of the angle between the receiver normal
            // and the direction to the sample, so samples above the surface
            // contribute more than grazing-angle samples. Plus a view-space
            // distance falloff (the geometric analogue of the SSIL reference’s
            // 1 - step/16 form).
            float3 giSamplePos = EFX_RT_ViewPos(sampleUV, neighborDepth, giTanV, giTanH);
            float3 giToSample = giSamplePos - giPosC;
            float giNDotD = max(0.0, dot(giNormal, EFX_SafeNormalize(giToSample)));
            float giDistFalloff = 1.0 / (1.0 + length(giToSample) * 8.0);
            // Depth bias: a tolerance subtracted from the depth difference so
            // curved or rough surfaces do not over-reject their own bleeding

            float depthDifference = max(abs(neighborDepth - centerDepth) - EFX_SSGI_DepthBias, 0.0);
            // Indoor/outdoor Depth Bias adaptation: extra rejection tolerance
            // outdoors (vast depth ranges self-occlude less). At IndoorOutdoor
            // = 0 the extra is 0 (bit-identical).
            depthDifference = max(depthDifference - (1.0 - giIndoor) * 0.008 * EFX_SSGI_IndoorOutdoor, 0.0);
            float depthWeight = exp2(-depthDifference * depthFalloff);
            // Reject negligible bilateral weights before sampling color. This saves a
            // color read at disocclusions/depth edges with negligible lost contribution,
            // expressed as a positive if-guard instead of a dynamic continue: the
            // suite's loop-shape discipline avoids runtime-guarded continue/break
            // even inside [loop] bodies (the AO gather's early-reject and every
            // march form the same shape; some drivers reject dynamic continues at
            // runtime even when the offline compile passes). Bit-identical: the
            // guarded body is the same code.
            const float gatherDepthWeight = EFX_SSGI_GatherDepthWeight(
                depthWeight, depthRejectResolved);
            if (gatherDepthWeight > EFX_EPSILON)
            {
                float sampleScreenDist = length(sampleUV - uv) * max(BUFFER_WIDTH, BUFFER_HEIGHT);
                float sampleLod = clamp(log2(max(sampleScreenDist / 2.0, 1.0)), 0.0, 5.0);
                float3 neighbor = tex2Dlod(EFX_RT_SceneMipsLinear, float4(sampleUV, 0.0, sampleLod)).rgb;
                float neighborLuma = EFX_Luma(neighbor);
                float lumaDifference = abs(neighborLuma - centerLuma);
                float lumaEdgeWeight = rcp(1.0 + lumaDifference * EFX_SSGI_EdgeProtection);
                // Gather-confidence diagnostics (view 6): the weights that actually
                // applied, accumulated over accepted taps only (uniform-coherent
                // gate as above).
                if (debugMode == 6)
                {
                diagnosticWeightSum += gatherDepthWeight;
                diagnosticEdgeSum += lumaEdgeWeight;
                diagnosticTaps += 1;
                }
                float weight = gatherDepthWeight * giNDotD * giDistFalloff / (1.0 + (float)i * 0.08);
                weight *= lerp(1.0, lumaEdgeWeight, max(edgeAware, 0.5));
                // Gather absolute neighbor radiance (brightness-weighted, the
                // reference SSIL/SSGI lineage): allows color bleed between

                // form which only gathered light from neighbors brighter than the
                // receiver (a white wall next to a red wall of the same brightness
                // got zero red bleed). The brightness weighting (neighbor x luma)
                // naturally limits dark-neighbor contributions.
                // Color Bleed: a proper saturation control (0 = achromatic / luma-

                // too subtle (chromaticRatio ~1 for most colors) and gated off for
                // the first two implementations. This lerp from luma to full color
                // is a true saturation blend with perceptible impact at every value.
                float3 fullColor = neighbor * neighborLuma;
                float3 radiance = lerp(neighborLuma.xxx, fullColor, saturate(EFX_SSGI_ColorBleed));
                radiance = lerp(radiance, min(radiance, max(neighborLuma, 0.0).xxx * 1.25), edgeAware);
                // Opt-in firefly clamp: bounds each accepted sample's radiance to
                // ContributionLimit times the nonnegative neighbor luminance. 0
                // (the default) disables the clamp; the edge-aware implementations
                // apply their built-in tighter 1.25x bound above regardless, so a
                // limit above 1.25 never relaxes them.
                radiance = (EFX_SSGI_ContributionLimit > 0.0)
                    ? min(radiance, max(neighborLuma, 0.0).xxx * EFX_SSGI_ContributionLimit)
                    : radiance;
                accum += radiance * weight;
                weightSum += weight;
            }
        }
        indirect = accum / max(weightSum, EFX_EPSILON);
        }
        }
    // Screen-Space Indirect Lighting (the SSIL lineage): a hemisphere ray
    // march that estimates one-bounce indirect light by tracing cosine-
    // distributed rays from the receiver and gathering the first-hit color
    // along each ray. The linear-trace SSIL reference methodology: hemisphere
    // rays with first-hit color gather, distance attenuation, and color bleed.
    // Quality-scaled ray/step counts for practical real-time performance.
    // Lives inside the giActive scope so it shares the hoisted estimator
    // geometry (the SSIL gate re-derives as giActive here).
    // Neutral bypass (uniform-coherent): the SSIL contribution is multiplied
    // by EFX_SSGI_IndirectIntensity at the accumulation below, so at 0 the
    // entire 4-16 ray x 6-20 step march is dead work (the tooltip's "0 = no
    // indirect lighting"). The != 0.0 form skips only the exactly-zero
    // magnitude, so any nonzero preset value keeps the march. The march's
    // accumulator is a sum of nonnegative products for real (non-negative)
    // backbuffer content, so the skipped add is exactly +0.0 and the payload
    // (and the diagnostic's readout of it) is bit-identical.
    if (EFX_SSGI_UseIndirectLighting && EFX_SSGI_IndirectIntensity != 0.0)
    {
        // Emphasis and hemisphere frame from the shared estimator geometry
        // hoisted above (the SSIL reference reconstructs normals via cross
        // product of depth differentials; the shared EFX_RT_NormalFromPositions
        // uses the exponential-stride reference side-selection trick for
        // perspective-correct normals): the SSIL sub-stage is a ray march
        // (EFX_RT_MarchView) and shares the RT outdoor-artifact problem, so it
        // is gated by the same indoor/outdoor adaptation (restricted in open
        // areas, emphasized indoors) without re-fetching the cardinal ring the
        // branches already sampled.
        float ssilEmphasis = lerp(1.0, giIndoor, EFX_SSGI_IndoorOutdoor);
        float3 ssilTangent, ssilBitangent;
        EFX_RT_TangentFrame(giNormal, ssilTangent, ssilBitangent);
        float ssilJitter = EFX_RT_JitterEx(pos.xy, rtState.temporalJitter, rtState.jitterPattern);
        // Quality-scaled ray and step counts. Both axes are strictly monotonic
        // across the ladder (rays 4/8/12/16, steps 6/10/14/20) so every quality
        // tier meaningfully increases both the angular resolution and the
        // radial fidelity - the reference dense hemisphere at Ultra (16 rays x 20
        // steps = 320 march samples) reduces per-pixel variance ~4x vs the

        // R2 stratification of EFX_RT_SampleXi well-stratified at every level.
        int ssilRays = (quality == 0) ? 4 : ((quality == 1) ? 8 : ((quality == 2) ? 12 : 16));
        int ssilSteps = (quality == 0) ? 6 : ((quality == 1) ? 10 : ((quality == 2) ? 14 : 20));
        // The SSIL step budget follows the shared adaptive-sampling policy
        // (the Sampling Policy contract's "estimator's step budget"; the ray
        // count follows the Quality ladder like the RT estimator's).
        ssilSteps = EFX_AdaptiveSampleCount(ssilSteps, min(4, ssilSteps), samplingPolicyResolved,
            giEdgeComplexity, EFX_SSGI_FrameTimeMs, asTargetMs, asMinRatio);
        // View-space ray length from the Indirect Radius control.
        // Spread geometry reach (the linear-trace BounceSpread lineage): scales
        // the SSIL ray length so higher Spread pushes the indirect-light rays
        // further (1.5 full-scale -> 1.75x reach) without changing the ray/step
        // counts. At Spread = 0 the factor is 1.0 (bit-identical).
        float ssilRayLen = max(EFX_SSGI_IndirectRadius, 0.001) * 2.0 * giTanV * max(centerDepth, 0.05) * (1.0 + EFX_SSGI_Spread * 0.5);
        float ssilThicknessZ = max(ssilRayLen / (float)ssilSteps * 1.25, 1.0e-3);
        float3 ssilAccum = 0.0;
        float ssilHitCount = 0.0;
        [loop] for (int r = 0; r < ssilRays; ++r)
        {
            float2 xi = EFX_RT_SampleXi(ssilJitter, r);
            float3 rayDir = EFX_RT_CosineDirection(xi, giNormal, ssilTangent, ssilBitangent);
            EFX_RT_MarchResult march = EFX_RT_MarchView(giPosC, rayDir, ssilRayLen, ssilSteps, ssilThicknessZ,
                giTanV, giTanH, 2, 0, 1); // refineSteps=2 (the variance-moments GI lineage: bisection on the crossing interval — was 0)
            if (march.hit && !march.sky)
            {
                float ssilHitScreenDist = length(march.uv - uv) * max(BUFFER_WIDTH, BUFFER_HEIGHT);
                float ssilHitLod = clamp(log2(max(ssilHitScreenDist / 2.0, 1.0)), 0.0, 5.0);
                float3 hitColor = tex2Dlod(EFX_RT_SceneMipsLinear, float4(march.uv, 0.0, ssilHitLod)).rgb;
                // Distance attenuation (the SSIL lineage's smoothstep falloff):
                // near hits contribute full strength, far hits fade through a
                // smoothstep rather than a linear ramp - the smoothstep holds
                // full strength longer through the near field (where the bounce
                // light is most accurate) and rolls off more gently into the far
                // field, matching the lineage's `1 - smoothstep(0, 1, step/16)`.
                float attenuation = 1.0 - smoothstep(0.0, 1.0, march.t);
                // Normal-agreement bilateral weight (the SSIL lineage's
                // normalWeight = max(0, dot(receiverNormal, hitNormal))^2):
                // favors hits on similarly-oriented surfaces so bounce light
                // arrives from directions the receiver actually faces, suppressing
                // light leaking through walls/floors where the hit surface faces
                // away from the receiver. Gated at Balanced and above: Performance
                // skips the 5-tap hit-normal reconstruction (the validated
                // EFX_RT_NormalFromPositions with side selection) to keep the
                // contact-ray budget at the Performance floor; the weight defaults
                // to 1.0 there so every validated hit contributes at full

                float normalWeight = 1.0;
                if (quality >= 1)
                {
                    float2 hpx = ReShade::PixelSize;
                    float2 huv = EFX_ClampUV(march.uv);
                    float hzC = EFX_SampleDepth(huv);
                    float hzL = EFX_SampleDepth(EFX_ClampUV(huv - float2(hpx.x, 0.0)));
                    float hzR = EFX_SampleDepth(EFX_ClampUV(huv + float2(hpx.x, 0.0)));
                    float hzU = EFX_SampleDepth(EFX_ClampUV(huv - float2(0.0, hpx.y)));
                    float hzD = EFX_SampleDepth(EFX_ClampUV(huv + float2(0.0, hpx.y)));
                    float3 hpC = EFX_RT_ViewPos(huv, hzC, giTanV, giTanH);
                    float3 hpL = EFX_RT_ViewPos(EFX_ClampUV(huv - float2(hpx.x, 0.0)), hzL, giTanV, giTanH);
                    float3 hpR = EFX_RT_ViewPos(EFX_ClampUV(huv + float2(hpx.x, 0.0)), hzR, giTanV, giTanH);
                    float3 hpU = EFX_RT_ViewPos(EFX_ClampUV(huv - float2(0.0, hpx.y)), hzU, giTanV, giTanH);
                    float3 hpD = EFX_RT_ViewPos(EFX_ClampUV(huv + float2(0.0, hpx.y)), hzD, giTanV, giTanH);
                    float3 hitNormal = EFX_RT_NormalFromPositions(hpC, hpL, hpR, hpU, hpD);
                    normalWeight = max(0.0, dot(giNormal, hitNormal));
                    normalWeight *= normalWeight;
                }
                // Brightness-weighted radiance (matching the deterministic
                // gather's neighbor x luma form — the SSIL/SSGI lineage),
                // modulated by the normal-agreement bilateral weight.
                float hitLuma = EFX_Luma(hitColor);
                float3 radiance = hitColor * hitLuma * attenuation * normalWeight;
                // Color bleeding: lerp between achromatic (luma) and full color.
                float3 indirectColor = lerp(hitLuma.xxx, radiance, saturate(EFX_SSGI_IndirectColorBleed));
                ssilAccum += indirectColor;
                ssilHitCount += 1.0;
            }
        }
        if (ssilHitCount > 0.0)
            // Design note: the SSIL contribution is added AFTER the temporal
            // blend but BEFORE the payload store, so under the temporal
            // implementations the history carries RT + SSIL while the
            // current-frame payload handed to the resolve is RT-only. The
            // adaptive-feedback divergence signal therefore sees a constant
            // SSIL offset, and SSIL changes trail through the EMA for
            // roughly 1/(1 - History Weight) frames - a documented
            // interaction, not a corruption (the accumulated form is still
            // the correct full indirect field).
            indirect += (ssilAccum / ssilHitCount) * EFX_SSGI_IndirectIntensity * ssilEmphasis;
    }
    }

    // Motion-compensated temporal stabilization for deterministic gather radiance.
    // The current estimate remains the source of truth. Reprojection follows the
    // Framework's current-to-previous motion field, and every bilinear history tap
    // is validated independently against its stored frame identity and receiver
    // depth. Depth tolerance widens smoothly with measured motion so valid history
    // survives camera pans without admitting unbounded cross-surface reuse.
    if (!rtEnableResolved && EFX_SSGI_CameraResponse > 0.0
        && EFX_SSGI_GatherResponseSpeed < 1.0
        && EFX_SSGI_FrameCount > 1 && debugMode != 6
        && EFX_Motion_Published(EFX_SSGI_FrameCount))
    {
        const float4 gatherMotion = EFX_Motion_Sample(uv);
        const float gatherConfidenceThreshold = EFX_SSGI_OverrideMotion
            ? EFX_SSGI_MotionConfidence : 0.05;
        if (EFX_Motion_IsValid(gatherMotion)
            && EFX_Motion_Confidence(gatherMotion) >= gatherConfidenceThreshold)
        {
            float2 previousUV = uv;
            if (EFX_Motion_ReprojectionInFrame(uv, gatherMotion, previousUV))
            {
                const float2 frameSize = float2(BUFFER_WIDTH, BUFFER_HEIGHT);
                const float2 texelPosition = previousUV * frameSize - 0.5;
                const float2 lowerTexel = (floor(texelPosition) + 0.5) / frameSize;
                const float2 fraction = frac(texelPosition);
                const float2 texelStep = ReShade::PixelSize;
                const float2 historyUV00 = EFX_ClampUV(lowerTexel);
                const float2 historyUV10 = EFX_ClampUV(lowerTexel + float2(texelStep.x, 0.0));
                const float2 historyUV01 = EFX_ClampUV(lowerTexel + float2(0.0, texelStep.y));
                const float2 historyUV11 = EFX_ClampUV(lowerTexel + texelStep);

                const float4 history00 = tex2Dlod(EFX_SSGI_GatherHistoryPoint, float4(historyUV00, 0.0, 0.0));
                const float4 history10 = tex2Dlod(EFX_SSGI_GatherHistoryPoint, float4(historyUV10, 0.0, 0.0));
                const float4 history01 = tex2Dlod(EFX_SSGI_GatherHistoryPoint, float4(historyUV01, 0.0, 0.0));
                const float4 history11 = tex2Dlod(EFX_SSGI_GatherHistoryPoint, float4(historyUV11, 0.0, 0.0));
                const float4 meta00 = tex2Dlod(EFX_SSGI_GatherHistoryMetaPoint, float4(historyUV00, 0.0, 0.0));
                const float4 meta10 = tex2Dlod(EFX_SSGI_GatherHistoryMetaPoint, float4(historyUV10, 0.0, 0.0));
                const float4 meta01 = tex2Dlod(EFX_SSGI_GatherHistoryMetaPoint, float4(historyUV01, 0.0, 0.0));
                const float4 meta11 = tex2Dlod(EFX_SSGI_GatherHistoryMetaPoint, float4(historyUV11, 0.0, 0.0));

                const int previousFrame = EFX_PreviousFrameIndex(EFX_SSGI_FrameCount);
                const float expectedTag = EFX_FrameTag(previousFrame);
                const float expectedEpoch = EFX_FrameEpoch(previousFrame);
                const bool tap00Valid = abs(history00.a - expectedTag) < 0.25
                    && abs(meta00.g - expectedTag) < 0.25
                    && abs(meta00.b - expectedEpoch) < 0.25
                    && abs(meta00.a - 1.0) < 0.05
                    && meta00.r >= 0.0 && meta00.r < 0.99999;
                const bool tap10Valid = abs(history10.a - expectedTag) < 0.25
                    && abs(meta10.g - expectedTag) < 0.25
                    && abs(meta10.b - expectedEpoch) < 0.25
                    && abs(meta10.a - 1.0) < 0.05
                    && meta10.r >= 0.0 && meta10.r < 0.99999;
                const bool tap01Valid = abs(history01.a - expectedTag) < 0.25
                    && abs(meta01.g - expectedTag) < 0.25
                    && abs(meta01.b - expectedEpoch) < 0.25
                    && abs(meta01.a - 1.0) < 0.05
                    && meta01.r >= 0.0 && meta01.r < 0.99999;
                const bool tap11Valid = abs(history11.a - expectedTag) < 0.25
                    && abs(meta11.g - expectedTag) < 0.25
                    && abs(meta11.b - expectedEpoch) < 0.25
                    && abs(meta11.a - 1.0) < 0.05
                    && meta11.r >= 0.0 && meta11.r < 0.99999;

                // Motion widens the relative-depth envelope from 2.5% at rest
                // to 10% during a fast pan. Per-tap weighting still fades
                // mismatched receivers instead of accepting a binary surface test.
                const float motionPixels = EFX_Motion_VelocityPixels(gatherMotion);
                const float motionActivity = EFX_SSGI_GatherMotionActivity(
                    motionPixels, mouseMotionActivity);
                const float depthTolerance = lerp(0.025, 0.10, motionActivity);
                const float receiverScale = max(centerDepth, 0.02);
                const float relativeDepth00 = abs(meta00.r - centerDepth)
                    / max(receiverScale, max(meta00.r, 0.02));
                const float relativeDepth10 = abs(meta10.r - centerDepth)
                    / max(receiverScale, max(meta10.r, 0.02));
                const float relativeDepth01 = abs(meta01.r - centerDepth)
                    / max(receiverScale, max(meta01.r, 0.02));
                const float relativeDepth11 = abs(meta11.r - centerDepth)
                    / max(receiverScale, max(meta11.r, 0.02));
                const float4 depthWeights = float4(
                    tap00Valid ? exp2(-relativeDepth00 / depthTolerance) : 0.0,
                    tap10Valid ? exp2(-relativeDepth10 / depthTolerance) : 0.0,
                    tap01Valid ? exp2(-relativeDepth01 / depthTolerance) : 0.0,
                    tap11Valid ? exp2(-relativeDepth11 / depthTolerance) : 0.0);
                const float4 bilinearWeights = float4(
                    (1.0 - fraction.x) * (1.0 - fraction.y),
                    fraction.x * (1.0 - fraction.y),
                    (1.0 - fraction.x) * fraction.y,
                    fraction.x * fraction.y);
                const float4 historyWeights = bilinearWeights * depthWeights;
                const float support = dot(historyWeights, float4(1.0, 1.0, 1.0, 1.0));

                if (support >= 0.20)
                {
                    const float3 reprojectedHistory =
                        (history00.rgb * historyWeights.x
                        + history10.rgb * historyWeights.y
                        + history01.rgb * historyWeights.z
                        + history11.rgb * historyWeights.w)
                        / max(support, EFX_EPSILON);

                    // Reduce history only where the current estimate materially
                    // differs. Stable receivers accumulate during motion; genuine
                    // lighting changes and disocclusions converge more quickly.
                    const float3 radianceDelta = abs(reprojectedHistory - indirect);
                    const float divergence = max(radianceDelta.r,
                        max(radianceDelta.g, radianceDelta.b))
                        / max(max(EFX_Luma(reprojectedHistory), EFX_Luma(indirect)), 0.05);
                    const float changeExponent = lerp(2.0, 12.0,
                        saturate(EFX_SSGI_GatherChangeSensitivity));
                    const float changeRetention = exp2(-divergence * changeExponent);
                    const float frameScale = EFX_SSGI_GatherResponseFrameScale();
                    const float responseSpeed = clamp(EFX_SSGI_GatherResponseSpeed, 0.05, 1.0);
                    const float responseAlpha = saturate(
                        1.0 - pow(1.0 - responseSpeed, frameScale));
                    const float confidenceRetention = smoothstep(
                        gatherConfidenceThreshold,
                        min(gatherConfidenceThreshold + 0.4, 1.0),
                        EFX_Motion_Confidence(gatherMotion));
                    const float gatherFeedback = saturate(
                        (1.0 - responseAlpha)
                        * saturate(EFX_SSGI_CameraResponse)
                        * saturate(support)
                        * confidenceRetention
                        * changeRetention);
                    indirect = lerp(indirect, reprojectedHistory, gatherFeedback);
                    temporalSupport = support * confidenceRetention * changeRetention;
                }
            }
        }
    }

    // Diagnostic handoff: the effect-specific view renders the estimator's
    // real intermediates through the payload slots (the composite pass
    // returns them directly); the region factor rides in alpha unchanged.
    float diagnosticTapsF = max((float)diagnosticTaps, 1.0);
    float3 payload = (debugMode == 6)
        ? (rtEnableResolved
            ? float3(saturate(EFX_Luma(indirect) * 4.0),
                     rtTemporalActive ? temporalSupport : rtHitFraction,
                     rtTemporalActive ? EFX_SSGI_HistoryWeight * temporalSupport : rtMeanHitT)
            : float3(saturate(EFX_Luma(indirect) * 4.0), diagnosticWeightSum / diagnosticTapsF, diagnosticEdgeSum / diagnosticTapsF))
        : indirect;
    payloadOut = float4(payload, region);
    normalOut = EFX_USRR_EncodeNormal(usrrReceiverNormal);
}

// ---------------------------------------------------------------------------
float3 EFX_SSGI_USRRNormalAt(float2 uv)
{
    const float2 encoded = tex2Dlod(EFX_USRR_NormalCurrentPoint,
                                    float4(EFX_ClampUV(uv), 0.0, 0.0)).rg;
    return EFX_USRR_DecodeNormal(encoded);
}

// ---------------------------------------------------------------------------
// Resolve the current GI estimate and compatible temporal/spatial candidates.
// The paired MRT outputs preserve selected radiance + M separately from W.
// ---------------------------------------------------------------------------
void EFX_SSGI_USRRResolvePS(float4 pos : SV_Position, float2 uv : TEXCOORD,
                            out float4 reservoirState : SV_Target0,
                            out float weightSum : SV_Target1)
{
    const float4 current = tex2Dlod(EFX_SSGI_TemporalPoint, float4(EFX_ClampUV(uv), 0.0, 0.0));
    const float4 fw0 = EFX_Kernel_Texel(0);
    const bool frameworkActive = EFX_Kernel_FrameworkActive(fw0, EFX_SSGI_FrameCount);
    const float4 fw2 = EFX_Kernel_Texel(2);
    const int debugMode = EFX_Kernel_Debug(EFX_SSGI_Debug, frameworkActive, (int)fw2.a);
    const float4 settings0 = EFX_Kernel_Texel(13);

    if (!frameworkActive || settings0.x <= 0.5 || current.a <= 0.0 || debugMode == 6)
    {
        reservoirState = float4(current.rgb, 0.0);
        weightSum = 0.0;
        return;
    }

    const float4 settings1 = EFX_Kernel_Texel(14);
    if (settings0.y <= 0.0 && settings0.z <= 0.0)
    {
        reservoirState = float4(current.rgb, 1.0);
        weightSum = EFX_USRR_Target(current.rgb);
        return;
    }

    const float centerDepth = EFX_SampleDepth(uv);
    if (centerDepth >= 0.99999)
    {
        reservoirState = float4(current.rgb, 1.0);
        weightSum = EFX_USRR_Target(current.rgb);
        return;
    }

    const float3 centerNormal = EFX_SSGI_USRRNormalAt(uv);
    const float4 motion = EFX_Motion_Sample(uv);
    const bool motionPublished = EFX_Motion_Published(EFX_SSGI_FrameCount);
    float4 previousReservoir = 0.0.xxxx;
    float4 previousMeta = 0.0.xxxx;
    float3 previousNormal = 0.0.xxx;
    float2 previousUV;
    if (settings0.y > 0.0 && motionPublished && EFX_Motion_IsValid(motion)
        && EFX_Motion_Confidence(motion) >= settings1.y
        && EFX_Motion_ReprojectionInFrame(uv, motion, previousUV))
    {
        previousReservoir = tex2Dlod(EFX_USRR_HistoryPoint, float4(previousUV, 0.0, 0.0));
        previousMeta = tex2Dlod(EFX_USRR_HistoryMetaPoint, float4(previousUV, 0.0, 0.0));
        previousNormal = EFX_USRR_DecodeNormal(tex2Dlod(
            EFX_SSGI_USRR_HistoryNormalPoint, float4(previousUV, 0.0, 0.0)).rg);
    }

    float4 leftSample = 0.0.xxxx, rightSample = 0.0.xxxx;
    float4 upSample = 0.0.xxxx, downSample = 0.0.xxxx;
    float leftDepth = 1.0, rightDepth = 1.0, upDepth = 1.0, downDepth = 1.0;
    float3 leftNormal = 0.0.xxx, rightNormal = 0.0.xxx;
    float3 upNormal = 0.0.xxx, downNormal = 0.0.xxx;

    if (settings0.z > 0.0)
    {
        const float2 radiusUV = ReShade::PixelSize * max(settings0.w, 1.0);
        const float2 halfTexel = ReShade::PixelSize * 0.5;

        const float2 leftUV = uv - float2(radiusUV.x, 0.0);
        if (leftUV.x >= halfTexel.x && leftUV.y >= halfTexel.y
            && leftUV.x <= 1.0 - halfTexel.x && leftUV.y <= 1.0 - halfTexel.y)
        {
            leftSample = tex2Dlod(EFX_SSGI_TemporalPoint, float4(leftUV, 0.0, 0.0));
            if (leftSample.a > 0.0)
            {
                leftDepth = EFX_SampleDepth(leftUV);
                leftNormal = EFX_SSGI_USRRNormalAt(leftUV);
            }
        }

        const float2 rightUV = uv + float2(radiusUV.x, 0.0);
        if (rightUV.x >= halfTexel.x && rightUV.y >= halfTexel.y
            && rightUV.x <= 1.0 - halfTexel.x && rightUV.y <= 1.0 - halfTexel.y)
        {
            rightSample = tex2Dlod(EFX_SSGI_TemporalPoint, float4(rightUV, 0.0, 0.0));
            if (rightSample.a > 0.0)
            {
                rightDepth = EFX_SampleDepth(rightUV);
                rightNormal = EFX_SSGI_USRRNormalAt(rightUV);
            }
        }

        const float2 upUV = uv - float2(0.0, radiusUV.y);
        if (upUV.x >= halfTexel.x && upUV.y >= halfTexel.y
            && upUV.x <= 1.0 - halfTexel.x && upUV.y <= 1.0 - halfTexel.y)
        {
            upSample = tex2Dlod(EFX_SSGI_TemporalPoint, float4(upUV, 0.0, 0.0));
            if (upSample.a > 0.0)
            {
                upDepth = EFX_SampleDepth(upUV);
                upNormal = EFX_SSGI_USRRNormalAt(upUV);
            }
        }

        const float2 downUV = uv + float2(0.0, radiusUV.y);
        if (downUV.x >= halfTexel.x && downUV.y >= halfTexel.y
            && downUV.x <= 1.0 - halfTexel.x && downUV.y <= 1.0 - halfTexel.y)
        {
            downSample = tex2Dlod(EFX_SSGI_TemporalPoint, float4(downUV, 0.0, 0.0));
            if (downSample.a > 0.0)
            {
                downDepth = EFX_SampleDepth(downUV);
                downNormal = EFX_SSGI_USRRNormalAt(downUV);
            }
        }
    }

    reservoirState = EFX_USRR_ResolveCandidates(
        current, uv, EFX_SSGI_FrameCount, centerDepth, centerNormal,
        previousReservoir, previousMeta, previousNormal, motion, motionPublished,
        leftSample, leftDepth, leftNormal, rightSample, rightDepth, rightNormal,
        upSample, upDepth, upNormal, downSample, downDepth, downNormal,
        settings0, settings1, true, false, weightSum);
}

// Persist selected candidate X and accumulated W after compositing.
float4 EFX_SSGI_USRRStoreHistoryPS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    const float4 fw0 = EFX_Kernel_Texel(0);
    const bool frameworkActive = EFX_Kernel_FrameworkActive(fw0, EFX_SSGI_FrameCount);
    if (!frameworkActive)
        return 0.0.xxxx;

    const float4 fw2 = EFX_Kernel_Texel(2);
    const int debugMode = EFX_Kernel_Debug(EFX_SSGI_Debug, frameworkActive, (int)fw2.a);
    const float4 settings0 = EFX_Kernel_Texel(13);
    if (settings0.x <= 0.5 || debugMode == 6 || debugMode == 11)
        return 0.0.xxxx;

    const float4 state = tex2Dlod(EFX_USRR_ResolvedPoint, float4(EFX_ClampUV(uv), 0.0, 0.0));
    const float weight = tex2Dlod(EFX_USRR_WeightsPoint, float4(EFX_ClampUV(uv), 0.0, 0.0)).r;
    if (state.a <= 0.0 || weight <= 0.0)
        return 0.0.xxxx;

    return float4(state.rgb, weight);
}

// Metadata invalidation is explicit; .w packs the history API version + M.
float4 EFX_SSGI_USRRStoreMetaPS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    const float tag = EFX_FrameTag(EFX_SSGI_FrameCount);
    const float epoch = EFX_FrameEpoch(EFX_SSGI_FrameCount);
    const float invalidTag = -(tag + 1.0);

    if (EFX_SSGI_FrameCount <= 0)
        return float4(0.0, invalidTag, epoch, 0.0);

    const float4 fw0 = EFX_Kernel_Texel(0);
    const bool frameworkActive = EFX_Kernel_FrameworkActive(fw0, EFX_SSGI_FrameCount);
    if (!frameworkActive)
        return float4(0.0, invalidTag, epoch, 0.0);

    const float4 fw2 = EFX_Kernel_Texel(2);
    const int debugMode = EFX_Kernel_Debug(EFX_SSGI_Debug, frameworkActive, (int)fw2.a);
    const float4 settings0 = EFX_Kernel_Texel(13);
    if (settings0.x <= 0.5 || debugMode == 6 || debugMode == 11)
        return float4(0.0, invalidTag, epoch, 0.0);

    const float4 state = tex2Dlod(EFX_USRR_ResolvedPoint, float4(EFX_ClampUV(uv), 0.0, 0.0));
    if (state.a <= 0.0)
        return float4(0.0, invalidTag, epoch, 0.0);

    const float depth = EFX_SampleDepth(uv);
    if (depth >= 0.99999)
        return float4(0.0, invalidTag, epoch, 0.0);

    return float4(depth, tag, epoch, EFX_USRR_EncodeHistoryMeta(state.a));
}

float2 EFX_SSGI_USRRStoreNormalPS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    const float4 fw0 = EFX_Kernel_Texel(0);
    const bool frameworkActive = EFX_Kernel_FrameworkActive(fw0, EFX_SSGI_FrameCount);
    if (!frameworkActive || EFX_SSGI_FrameCount <= 0)
        return float2(2.0, 2.0);

    const float4 fw2 = EFX_Kernel_Texel(2);
    const int debugMode = EFX_Kernel_Debug(EFX_SSGI_Debug, frameworkActive, (int)fw2.a);
    const float4 settings0 = EFX_Kernel_Texel(13);
    if (settings0.x <= 0.5 || debugMode == 6 || debugMode == 11)
        return float2(2.0, 2.0);

    const float4 state = tex2Dlod(EFX_USRR_ResolvedPoint, float4(EFX_ClampUV(uv), 0.0, 0.0));
    if (state.a <= 0.0)
        return float2(2.0, 2.0);
    return tex2Dlod(EFX_USRR_NormalCurrentPoint, float4(EFX_ClampUV(uv), 0.0, 0.0)).rg;
}

// ---------------------------------------------------------------------------
// Composite pass: reconstructs the raw layer from the stored payload
// (source + radiance x Intensity - exactly the shipped single-pass form),
// resolves the shared blending / depth / Debanding &
// Dithering contracts and routes through the shared compositor and debug
// compositor. A zero payload and zero region factor (the neutral contract)
// reconstruct the source bit-exactly in every blend mode.
// ---------------------------------------------------------------------------
float4 EFX_SSGI_CompositePS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    float4 src = EFX_SampleColor(uv);
    float4 EFX_FW0 = EFX_Kernel_Texel(0);
    float4 EFX_FW1 = EFX_Kernel_Texel(1);
    float4 EFX_FW2 = EFX_Kernel_Texel(2);
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_SSGI_FrameCount);
    // Ray Tracing resolution (the shared override contract): texel 7.x carries
    // the framework's global Enable Ray Tracing master switch. Without the
    // local override, the framework switch gates the ray-traced estimator;
    // without the framework the local Override Ray Tracing toggle applies.
    float4 EFX_FW5 = EFX_Kernel_Texel(5);
    float4 EFX_FW7RT = EFX_Kernel_Texel(7);
    float4 EFX_FW8RT = EFX_Kernel_Texel(8);
    const EFX_RTGlobalState rtState = EFX_Kernel_RTState(EFX_SSGI_OverrideRT, EFX_FWActive, EFX_FW7RT, EFX_FW8RT, EFX_SSGI_RTRayLength, EFX_SSGI_FieldOfView, EFX_SSGI_RTJitterPattern);
    const bool rtEnableResolved = rtState.enabled;
    const EFX_DepthState depthState = EFX_Kernel_DepthState(EFX_SSGI_OverrideDepth, EFX_SSGI_DepthLayer, EFX_SSGI_DepthNear, EFX_SSGI_DepthFar, EFX_SSGI_DepthCull, EFX_SSGI_DepthAvailable, EFX_FWActive, EFX_FW0, EFX_FW1);
    const int blendMode = EFX_Kernel_PickI(EFX_SSGI_OverrideBlend, EFX_SSGI_Blend, EFX_FWActive, (int)EFX_FW2.x, EFX_KERNEL_BLEND_MODE);
    const float opacity = EFX_Kernel_PickF(EFX_SSGI_OverrideBlend, EFX_SSGI_Opacity, EFX_FWActive, EFX_FW2.y, EFX_KERNEL_OPACITY);
    int debugMode = EFX_Kernel_Debug(EFX_SSGI_Debug, EFX_FWActive, (int)EFX_FW2.a);
    // Screenshot guard (the suite contract Virtual Lights implements locally
    // and Reflections adopts): while ReShade captures a screenshot, every
    // diagnostic view (2 and above) collapses to Normal for this frame, so no
    // diagnostic can leak into a screenshot through this pass's own early
    // returns (views 6 and 7 below) or the DD exemption gates - the shared
    // EFX_DebugOutput guard at the composite cannot see those returns. The
    // fetch runs only while a diagnostic view is selected; with the framework
    // inactive the guard is inert.
    if (debugMode >= 2 && EFX_FWActive && EFX_Kernel_Texel(9).w > 0.5)
        debugMode = 0;
    float4 EFX_FW4 = EFX_Kernel_Texel(4);
    const EFX_DebandDitherState ddState = EFX_Kernel_DebandDitherState(EFX_SSGI_OverrideDD, EFX_SSGI_DebandMode, EFX_SSGI_DebandStrength, EFX_SSGI_DebandThreshold, EFX_SSGI_DebandSampling, EFX_SSGI_DitherMode, EFX_SSGI_DitherStrength, EFX_SSGI_OutputBitDepth, EFX_FWActive, EFX_FW4, EFX_FW5, (int)EFX_FW2.z);
    // Lazy grain texels: provably dead in BOTH override states (the suite-
    // wide proof - GrainState reads only locals under the override;
    // FilmGrainDelta returns the zero delta before reading the state with
    // the override off, and the state is this effect's only texel consumer).
    // Bit-identical; saves two control-texture fetches per pixel in the
    // override-off (default) configuration.
    float4 EFX_FW10 = 0.0.xxxx;
    float4 EFX_FW11 = 0.0.xxxx;
    const EFX_GrainState grainState = EFX_Kernel_GrainState(EFX_SSGI_OverrideGrain, EFX_SSGI_Grain, EFX_SSGI_GrainAmount, EFX_SSGI_GrainSize,
                                                            EFX_SSGI_GrainAnchor, EFX_SSGI_GrainShadowReach, EFX_SSGI_GrainHighlightReach,
                                                            EFX_SSGI_GrainDecorrelation, EFX_FWActive, EFX_FW10, EFX_FW11);
    if (!depthState.usable)
        return EFX_DebugOutput(src, src, src, debugMode, float3(1.0, 0.0, 1.0), uv, EFX_FWActive,
                               depthState.layer, depthState.nearBound, depthState.farBound, depthState.cull, depthState.usable);
    // The effect-specific diagnostic handoff: view 6 renders the estimator
    // intermediates the estimate pass stored in the payload slots. The
    // payload fetch is hoisted above the diagnostic branch so both forms

    // sampler, same coordinate - was bit-identical: exactly one fetch
    // executes per path, now written once). debugMode already carries the
    // screenshot-collapsed view.
    float4 stored = tex2Dlod(EFX_SSGI_TemporalPoint, float4(EFX_ClampUV(uv), 0.0, 0.0));
    if (debugMode == 6)
        return float4(stored.rgb, 1.0);
    if (debugMode == 7)
    {
        // Indoor/Outdoor classifier diagnostic: visualizes the shared
        // EFX_IndoorFactor + EFX_EnvironmentOpenness probe that drives the
        // Indoor/Outdoor Adaptation, so the indoor/outdoor transition is
        // visible per-pixel as the scene changes. Green = enclosed (indoor,
        // ray tracing emphasized), blue = open (outdoor, ray tracing
        // curtailed), over a dimmed source for scene context. Renders the
        // base classification even when Indoor/Outdoor Adaptation is 0 (the
        // openness probe applies only while the adaptation is enabled,
        // matching the estimate pass). Works whether or not the GI estimator
        // itself is enabled - it needs only the depth buffer.
        float2 px = ReShade::PixelSize;
        float dbgDepth = EFX_SampleDepth(uv);
        float dl = EFX_SampleDepth(uv - float2(px.x, 0.0));
        float dr = EFX_SampleDepth(uv + float2(px.x, 0.0));
        float du = EFX_SampleDepth(uv - float2(0.0, px.y));
        float dd = EFX_SampleDepth(uv + float2(0.0, px.y));
        float indoor = EFX_IndoorFactor(dbgDepth, float4(dl, dr, du, dd));
        // Always apply the screen-level openness probe in the debug view
        // (regardless of the IndoorOutdoor Adaptation setting) so the
        // diagnostic shows the full classifier: local depth factor x (1 -
        // screen-level openness). This lets the user see the classification
        // even with the adaptation disabled.
        float openness = EFX_EnvironmentOpenness(uv, dbgDepth);
        indoor *= (1.0 - openness);
        float3 dbg = float3(0.0, indoor * 0.85, (1.0 - indoor) * 0.85) + src.rgb * 0.15;
        return float4(dbg, 1.0);
    }
    if (debugMode == 11)
    {
        // Effective represented mass: one is the current GI estimate only;
        // higher values indicate accepted temporal/spatial reservoir reuse.
        const float4 diagnosticReservoir = tex2Dlod(
            EFX_USRR_ResolvedPoint, float4(EFX_ClampUV(uv), 0.0, 0.0));
        float support = saturate(diagnosticReservoir.a / EFX_USRR_MAX_RESERVOIR_MASS);
        return float4(support, support, support, 1.0);
    }

    // Master-off preserves the original GI payload and avoids both USRR
    // scratch reads. When enabled, reconstruct selected X using accumulated W
    // and represented mass M.
    float3 payload = stored.rgb;
    if (EFX_FWActive && EFX_Kernel_Texel(13).x > 0.5)
    {
        const float4 reservoir = tex2Dlod(
            EFX_USRR_ResolvedPoint, float4(EFX_ClampUV(uv), 0.0, 0.0));
        const float weightSum = tex2Dlod(
            EFX_USRR_WeightsPoint, float4(EFX_ClampUV(uv), 0.0, 0.0)).r;
        payload = EFX_USRR_Estimate(reservoir, weightSum);
    }
    // The region factor the estimate pass resolved (depth range x presence x
    // the uniform-coherent Intensity/Debug activity) - applied exactly once,
    // here, through the shared compositor. Extracted before the spatial filter
    // so the filter can skip when the effect is bypassed (region == 0).
    float region = stored.a;
    // Spatial filter: smooth the raw RT estimate to reduce stochastic noise.
    // Skipped when the effect is bypassed (region == 0) to save the depth
    // fetch + 8 neighborhood taps on inactive pixels.
    if (rtEnableResolved && EFX_SSGI_RTSpatialFilter > 0.0 && region > 0.0)
    {
        float centerDepth = EFX_SampleDepth(uv);
        // Depth-adaptive bilateral threshold (the AO/SSR forms): relative to
        // the receiver depth so the filter tightens near contact edges and
        // widens for distant geometry - bit-identical at the mid-range

        // conditioned at the extremes (the shared scale-invariant form).
        payload = EFX_RT_SpatialFilter(uv, payload, EFX_SSGI_TemporalPoint, centerDepth, EFX_SSGI_RTSpatialFilter, max(centerDepth * 0.02, 0.005));
    }
    // Albedo-modulated GI (the albedo-modulated GI lineage): modulates
    // the GI payload by the surface albedo confidence so flat regions get full
    // GI and textured/edge regions get reduced GI. 0 = bit-identical (full GI).
    // (Pinned contract form: the modulation multiplies the payload exactly
    // once, here. The confidence FETCH is gated on region > 0: the estimate
    // pass guarantees the stored payload is exactly zero wherever the region
    // gate closed (sky, outside the depth range, the Intensity-0 bypass), so
    // the factor multiplies into a zero payload and the raw layer reduces to
    // src.rgb either way - skipping the five back-buffer fetches on inactive
    // pixels is bit-identical, the same region-gate contract the spatial
    // filter above follows.)
    float albedoConf = 1.0;
    if (EFX_SSGI_AlbedoExtraction > 0.0 && region > 0.0)
        albedoConf = lerp(1.0, EFX_AlbedoConfidence(src.rgb, uv), EFX_SSGI_AlbedoExtraction);
    // Hoisted scene luminance (bit-identical value): the Brightness
    // Protection gate and the Spread & Scattering boost both consume the
    // receiver's own luminance - the second dot product was a duplicate
    // recomputation of the same expression on the same input (the AO
    // composite already hoists its single lumaC this way).
    const float srcLuma = EFX_Luma(src.rgb);
    // Brightness protection (the uber-RT brightness-scatter lineage): prevents
    // the GI from brightening already-bright areas, so lit surfaces don't
    // blow out when the GI is strong. Opt-in via the Brightness Protection
    // slider; 0 (the default) is bit-identical (no gate applied).
    float brightnessGate = 1.0 - saturate((srcLuma - 0.5) * 2.0 * EFX_SSGI_BrightnessProtection);
    payload *= brightnessGate;
    // Spread & Scattering: push GI into dark regions so light penetrates
    // shadows and unlit corners. The boost is dark-targeted (smoothstep
    // 0.2 -> 0.6) so it lifts genuinely dark areas most, tapers smoothly
    // through the dark-to-mid transition, and never touches midtones,

    // leaked boost into near-bright midtones and dim light sources. The 0.8
    // cap (extended from 0.6) gives more pronounced shadow penetration while
    // the sharp dark gate confines the headroom to dark pixels so the
    // scene-wide average barely moves even at the extended 1.5 slider
    // maximum. Composes with the Brightness Protection gate. At Spread = 0
    // the boost is 1.0 (bit-identical). Applied before the pinned raw-layer
    // reconstruction so the existing composite contract is untouched.
    float spreadBoost = 1.0 + EFX_SSGI_Spread * 0.8 * (1.0 - smoothstep(0.2, 0.6, srcLuma));
    payload *= spreadBoost;
    float4 raw = float4(src.rgb + albedoConf * payload * EFX_SSGI_Intensity, src.a);
    // Composite scoping (the suite-wide rule, centralized in
    // EFX_CompositeScoping): the presence scopes the composite REGION under
    // the artistic blend modes only, the grain presence pre-scales the delta

    // the region's artistic-mode presence fold into a presence-squared grain
    // at partial coverage), and the user's opacity applies as-is - with the
    // GI's deliberate master-scale fold on top (the raw layer carries the
    // full-strength indirect light; opacity x Strength is the single
    // strength apply, exactly as Reflections composes its own).
    float giPresence = saturate(EFX_Luma(payload) * EFX_SSGI_Intensity * 4.0);
    float effectiveOpacity, effectiveRegion, grainPresence;
    EFX_CompositeScoping(blendMode, opacity, region, giPresence,
                         effectiveOpacity, effectiveRegion, grainPresence);
    effectiveOpacity = saturate(effectiveOpacity * EFX_SSGI_Strength);
    // Local film grain (Override Film Grain contract): when the override is
    // ON, the shared EFX_Grain_Apply family rides the GI output, so the
    // grain lands only where the indirect light actively contributes; the
    // region gate inside EFX_CompositeMasked restricts it exactly like the
    // CA fringe. When the override is OFF the framework's global full-screen
    // grain pass covers the frame and no local grain applies.
    float3 grainDelta = EFX_Kernel_FilmGrainDelta(EFX_SSGI_OverrideGrain, grainState, pos.xy, raw.rgb, grainPresence, EFX_SSGI_Timer * 0.001, debugMode);
    float4 finalColor = EFX_CompositeMasked(src, raw, blendMode, effectiveOpacity, effectiveRegion, grainDelta);
    // Shared Debanding & Dithering stage: the effect-specific diagnostics 6-7
    // bypass it (their content never reaches the composite - the direct
    // returns above render the diagnostic slots), the documented exemption
    // policy the depth-of-field and bloom composites use.
    if (debugMode < 6 || debugMode > 7)
    {
        if (EFX_SSGI_OverrideDD)
        {

        // Local DD is blended only into the effect's active contribution
        // region. The scoped kernel returns the composite before sampler work
        // when the region is zero; the Framework route remains full-screen.
finalColor = EFX_Kernel_DebandDitherScoped(finalColor, uv, pos.xy, ddState, debugMode, 8, saturate(region * giPresence));
        }
        else if (debugMode >= 8 && debugMode <= 10)
        {
            // Override OFF + shared Debanding & Dithering diagnostic view: render
            // the on-demand preview of the resolved (global) systems. The global
            // application itself lives in the framework's full-screen DebandDither
            // pass, which covers the entire frame exactly once before any EchelonFX
            // effect runs - the composite passes through untouched here, so the
            // shared settings are never applied a second time.
            finalColor = EFX_Kernel_DebandDither(finalColor, uv, pos.xy, ddState, debugMode, 8);
        }
        // Override OFF, normal output: inherits the framework's full-screen
        // debanding & dithering application (no per-effect re-application).
    }
    return EFX_DebugOutput(src, raw, finalColor, debugMode, 0.0.xxx, uv, EFX_FWActive,
                           depthState.layer, depthState.nearBound, depthState.farBound,
                           depthState.cull, depthState.usable);
}

// ---------------------------------------------------------------------------
// Store pass: copies the accumulated payload into the frame-tagged history
// for the next frame's temporal resolve. The tag write is the history
// freshness contract: a resolve only accepts history whose tag equals the
// previous frame's tag, so history left behind by a disabled technique or a
// diagnostic frame (which poisons the tag deliberately - the diagnostic
// payload must never enter the accumulation) can never look fresh.
// ---------------------------------------------------------------------------
float4 EFX_SSGI_StorePS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    float4 EFX_FW0 = EFX_Kernel_Texel(0);
    float4 EFX_FW1 = EFX_Kernel_Texel(1);
    float4 EFX_FW2 = EFX_Kernel_Texel(2);
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_SSGI_FrameCount);
    float4 EFX_FW7RT = EFX_Kernel_Texel(7);
    float4 EFX_FW8RT = EFX_Kernel_Texel(8);
    const EFX_RTGlobalState rtState = EFX_Kernel_RTState(
        EFX_SSGI_OverrideRT, EFX_FWActive, EFX_FW7RT, EFX_FW8RT,
        EFX_SSGI_RTRayLength, EFX_SSGI_FieldOfView, EFX_SSGI_RTJitterPattern);
    const bool rtEnableResolved = rtState.enabled;
    const int debugMode = EFX_Kernel_Debug(EFX_SSGI_Debug, EFX_FWActive, (int)EFX_FW2.a);
    const float4 stored = tex2Dlod(
        EFX_SSGI_TemporalPoint, float4(EFX_ClampUV(uv), 0.0, 0.0));
    const float tag = EFX_FrameTag(EFX_SSGI_FrameCount);

    // Ray-traced stochastic modes use this frame-tagged history; the
    // deterministic gather uses its separate receiver-depth/radius histories.
    // Both accumulation paths validate motion and frame identity independently.
    const bool temporalHistoryActive = rtEnableResolved
        && (EFX_SSGI_RTTemporalDenoising
            || EFX_SSGI_RTImplementation == 2
            || EFX_SSGI_RTImplementation == 3)
        && (EFX_SSGI_HistoryWeight > 0.0
            || EFX_SSGI_OklabTemporal > 0.0);
    const bool historyValid = temporalHistoryActive
        && EFX_SSGI_FrameCount > 0 && debugMode != 6 && stored.a > 0.0;
    const float3 storedPayload = (historyValid)
        ? EFX_RT_TemporalStoreClamp(
            stored.rgb, uv, EFX_SSGI_TemporalPoint, EFX_SSGI_HistoryClamp)
        : stored.rgb;

    // Negative tags invalidate diagnostic, empty-region, and non-temporal
    // frames. The next valid history resolve then starts from the current
    // estimate rather than consuming stale radiance.
    return float4(storedPayload, historyValid ? tag : -(tag + 1.0));
}

// Store the temporally resolved deterministic gather for the next frame.
// History is isolated from the stochastic RT payload and is always written
// after the composite, so the estimate pass never samples its own render target.
float4 EFX_SSGI_GatherStorePS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    const float4 fw0 = EFX_Kernel_Texel(0);
    const float4 fw2 = EFX_Kernel_Texel(2);
    const bool frameworkActive = EFX_Kernel_FrameworkActive(fw0, EFX_SSGI_FrameCount);
    const EFX_RTGlobalState rtState = EFX_Kernel_RTState(
        EFX_SSGI_OverrideRT, frameworkActive, EFX_Kernel_Texel(7), EFX_Kernel_Texel(8),
        EFX_SSGI_RTRayLength, EFX_SSGI_FieldOfView, EFX_SSGI_RTJitterPattern);
    const int debugMode = EFX_Kernel_Debug(EFX_SSGI_Debug, frameworkActive, (int)fw2.a);
    const float4 current = tex2Dlod(EFX_SSGI_TemporalPoint, float4(EFX_ClampUV(uv), 0.0, 0.0));
    const float tag = EFX_FrameTag(EFX_SSGI_FrameCount);
    const bool valid = !rtState.enabled && EFX_SSGI_CameraResponse > 0.0
        && EFX_SSGI_GatherResponseSpeed < 1.0
        && EFX_SSGI_FrameCount > 0 && debugMode != 6 && current.a > 0.0
        && EFX_SampleDepth(uv) < 0.99999;
    if (!valid)
        return float4(0.0, 0.0, 0.0, -(tag + 1.0));

    const float3 clampedRadiance = EFX_RT_TemporalStoreClamp(
        current.rgb, uv, EFX_SSGI_TemporalPoint, EFX_SSGI_HistoryClamp);
    return float4(clampedRadiance, tag);
}

// Store the receiver depth and frame identity paired with the radiance history.
// The epoch prevents a wrapped frame tag from accepting stale history.
// Persist the exact radius used by the estimate pass. This pass reads the
// transient MRT and writes a distinct history texture, avoiding read/write
// feedback on the persistent radius history sampled by the next frame.
float4 EFX_SSGI_GatherRadiusStorePS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    const float4 fw0 = EFX_Kernel_Texel(0);
    const float4 fw2 = EFX_Kernel_Texel(2);
    const bool frameworkActive = EFX_Kernel_FrameworkActive(fw0, EFX_SSGI_FrameCount);
    const EFX_RTGlobalState rtState = EFX_Kernel_RTState(
        EFX_SSGI_OverrideRT, frameworkActive, EFX_Kernel_Texel(7), EFX_Kernel_Texel(8),
        EFX_SSGI_RTRayLength, EFX_SSGI_FieldOfView, EFX_SSGI_RTJitterPattern);
    const int debugMode = EFX_Kernel_Debug(EFX_SSGI_Debug, frameworkActive, (int)fw2.a);
    const float4 current = tex2Dlod(EFX_SSGI_TemporalPoint, float4(EFX_ClampUV(uv), 0.0, 0.0));
    const float2 radius = tex2Dlod(EFX_SSGI_GatherRadiusCurrentPoint, float4(EFX_ClampUV(uv), 0.0, 0.0)).rg;

    const bool valid = !rtState.enabled && EFX_SSGI_CameraResponse > 0.0
        && EFX_SSGI_GatherResponseSpeed < 1.0
        && EFX_SSGI_FrameCount > 0 && debugMode != 6
        && current.a > 0.0 && radius.r > 0.0
        && radius.g >= 0.0 && radius.g <= 2.0;
    if (!valid)
        return float4(0.0, -1.0, 0.0, 0.0);

    return float4(radius, 0.0, 1.0);
}

float4 EFX_SSGI_GatherStoreMetaPS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    const float4 fw0 = EFX_Kernel_Texel(0);
    const float4 fw2 = EFX_Kernel_Texel(2);
    const bool frameworkActive = EFX_Kernel_FrameworkActive(fw0, EFX_SSGI_FrameCount);
    const EFX_RTGlobalState rtState = EFX_Kernel_RTState(
        EFX_SSGI_OverrideRT, frameworkActive, EFX_Kernel_Texel(7), EFX_Kernel_Texel(8),
        EFX_SSGI_RTRayLength, EFX_SSGI_FieldOfView, EFX_SSGI_RTJitterPattern);
    const int debugMode = EFX_Kernel_Debug(EFX_SSGI_Debug, frameworkActive, (int)fw2.a);
    const float4 current = tex2Dlod(EFX_SSGI_TemporalPoint, float4(EFX_ClampUV(uv), 0.0, 0.0));
    const float tag = EFX_FrameTag(EFX_SSGI_FrameCount);
    const float invalidTag = -(tag + 1.0);
    const float receiverDepth = EFX_SampleDepth(uv);
    const bool valid = !rtState.enabled && EFX_SSGI_CameraResponse > 0.0
        && EFX_SSGI_GatherResponseSpeed < 1.0
        && EFX_SSGI_FrameCount > 0 && debugMode != 6 && current.a > 0.0
        && receiverDepth < 0.99999;
    if (!valid)
        return float4(0.0, invalidTag, EFX_FrameEpoch(EFX_SSGI_FrameCount), 0.0);

    return float4(receiverDepth, tag,
                  EFX_FrameEpoch(EFX_SSGI_FrameCount), 1.0);
}

// Scene copy pass: copies the backbuffer into the mip pyramid. The
// GenerateMipMaps = true on the pass auto-generates the full mip chain
// after the copy, so the gather can sample at cone-tracing LODs.
float4 EFX_SSGI_SceneCopyPS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    float3 color = EFX_SampleColor(uv).rgb;
    // Tonemap-inverse lightmap (the depth-damped RT lineage): recover HDR-ish
    // radiance from the display-encoded backbuffer. The inverse Reinhard
    // (color / (1.1 - color)) lifts bright areas so they contribute more
    // to the GI gather. Opt-in via the HDR Lightmap slider; 0 (the default)
    // is bit-identical (raw backbuffer).
    if (EFX_SSGI_HDRLightmap > 0.0)
    {

        // blew up unbounded on HDR pixels (color > 1.1 made 1.1 - color
        // negative, the max(.,0.001) floor then yielded color/0.001 = 1000x+
        // lifts that swamped the GI gather). The floor at 0.0 keeps negative
        // HDR values from pulling the lift negative, and the min(.,16.0) caps
        // the gain so the tonemap white point (1.1) being exceeded stays
        // meaningful; SDR bright pixels (color ~= 1.0, hdr ~= 10) are
        // unchanged, so the opt-in behavior is bit-identical at the default 0.
        float3 c = max(color, 0.0);
        float3 hdr = min(c / max(1.1 - c, 0.001), 16.0);
        color = lerp(color, hdr, EFX_SSGI_HDRLightmap);
    }
    // The alpha carries the writing frame's tag: the shared pyramid's
    // freshness signal (every consumer reads mip 0's alpha through
    // EFX_RT_SceneMipsFresh; the auto-generated coarser mips average it,
    // which no consumer reads). The gather and every other consumer read
    // the RGB channels only, so the tag changes nothing about the stored
    // color (bit-identical).
    return float4(color, EFX_FrameTag(EFX_SSGI_FrameCount));
}

technique EchelonFX_GlobalIllumination <
    enabled = false;
    ui_label = "EchelonFX | Global Illumination";
    ui_tooltip =
        "********************************************************\n"
        "*                                                      *\n"
        "*           EchelonFX | Global Illumination            *\n"
        "*                                                      *\n"
        "********************************************************\n"
        "* Description:                                         *\n"
        "* Adds screen-space indirect lighting from nearby      *\n"
        "* scene color, with optional stochastic ray tracing.   *\n"
        "*                                                      *\n"
        "* Implementations:                                     *\n"
        "* 1. Fast Neighborhood: Gathers nearby scene color     *\n"
        "*    with a compact neighborhood.                      *\n"
        "* 2. Depth-Weighted Gather: Weights nearby color by    *\n"
        "*    depth similarity.                                 *\n"
        "* 3. Diffuse Color Bleed: Transfers nearby surface     *\n"
        "*    color into the indirect-light estimate.           *\n"
        "* 4. Edge-Aware Clamped Gather: Limits gathered        *\n"
        "*    contributions across color and depth edges.       *\n"
        "* 5. Multi-Scale Edge-Aware Indirect: Combines         *\n"
        "*    edge-aware gathers at multiple scales.            *\n"
        "* 6. Light-Source Emitter Gather: Gathers indirect     *\n"
        "*    light around detected bright emitters.            *\n"
        "* 7. Ray-Traced GI: Includes Diffuse Rays, Diffuse     *\n"
        "*    Rays + Hit Bounce, Temporal Diffuse Rays, and Glo *\n"
        "*    VNDF Rays.                                        *\n"
        "*                                                      *\n"
        "* Usage:                                               *\n"
        "* Screen-space modes use scene depth and color.        *\n"
        "* Ray-traced modes use shared Ray Tracing settings;    *\n"
        "* temporal modes also require valid Framework motion   *\n"
        "* data.                                                *\n"
        "*                                                      *\n"
        "********************************************************";
    ui_category_order = "Global Illumination\0Indirect Lighting\0Blending\0Film Grain\0Depth Buffer\0Ray Tracing\0Adaptive Sampling\0Motion Vectors\0Debanding & Dithering\0Debug\0";
>
{
    pass SSGISceneCopy { VertexShader = PostProcessVS; PixelShader = EFX_SSGI_SceneCopyPS; RenderTarget = EchelonFX_SceneMips; GenerateMipMaps = true; }
    pass SSGIEstimate { VertexShader = PostProcessVS; PixelShader = EFX_SSGI_EstimatePS; RenderTarget0 = EFX_SSGI_Temporal; RenderTarget1 = EchelonFX_USRR_NormalCurrent; RenderTarget2 = EchelonFX_SSGI_GatherRadiusCurrent; }
    pass SSGIUSRRResolve
    {
        VertexShader = PostProcessVS;
        PixelShader = EFX_SSGI_USRRResolvePS;
        RenderTarget0 = EchelonFX_USRR_Resolved;
        RenderTarget1 = EchelonFX_USRR_Weights;
    }
    pass SSGIComposite { VertexShader = PostProcessVS; PixelShader = EFX_SSGI_CompositePS; }
    pass SSGIUSRRStoreHistory { VertexShader = PostProcessVS; PixelShader = EFX_SSGI_USRRStoreHistoryPS; RenderTarget = EchelonFX_USRR_History; }
    pass SSGIUSRRStoreMeta { VertexShader = PostProcessVS; PixelShader = EFX_SSGI_USRRStoreMetaPS; RenderTarget = EchelonFX_USRR_HistoryMeta; }
    pass SSGIUSRRStoreNormal { VertexShader = PostProcessVS; PixelShader = EFX_SSGI_USRRStoreNormalPS; RenderTarget = EchelonFX_SSGI_USRR_HistoryNormal; }
    pass SSGIStoreHistory { VertexShader = PostProcessVS; PixelShader = EFX_SSGI_StorePS; RenderTarget = EFX_SSGI_History; }
    pass SSGIGatherStoreHistory { VertexShader = PostProcessVS; PixelShader = EFX_SSGI_GatherStorePS; RenderTarget = EchelonFX_SSGI_GatherHistory; }
    pass SSGIGatherStoreRadius { VertexShader = PostProcessVS; PixelShader = EFX_SSGI_GatherRadiusStorePS; RenderTarget = EchelonFX_SSGI_GatherRadiusHistory; }
    pass SSGIGatherStoreMeta { VertexShader = PostProcessVS; PixelShader = EFX_SSGI_GatherStoreMetaPS; RenderTarget = EchelonFX_SSGI_GatherHistoryMeta; }
}
