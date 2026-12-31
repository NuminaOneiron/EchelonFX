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

EchelonFX | Global Illumination

Adds indirect illumination using screen-space scene gathers or optional
ray-traced estimators.

===============================================================================*/

#include "../Core/EchelonFX_Kernel.fxh"
#include "../Core/EchelonFX_FASTSampling.fxh"
#include "../Core/EchelonFX_RayTracingState.fxh"
#include "../Core/EchelonFX_AdaptiveSampling.fxh"
#include "../Core/EchelonFX_Compositing.fxh"
#include "../Core/EchelonFX_Upsampling.fxh"
#include "../Core/EchelonFX_FilmGrain.fxh"

#include "../Core/EchelonFX_RayTracing.fxh"
#include "../Core/EchelonFX_CameraProjection.fxh"
#include "../Core/EchelonFX_RayTracingSpatial.fxh"
#include "../Core/EchelonFX_RayTracingAOBus.fxh"
#include "../Core/EchelonFX_RayTracingSceneBus.fxh"
#include "../Core/EchelonFX_RayTracingOklab.fxh"
#include "../Core/EchelonFX_RayTracingGI.fxh"
#include "../Core/EchelonFX_RayTracingEstimators.fxh"
#include "../Core/EchelonFX_RayTracingSpecular.fxh"
#include "../Core/EchelonFX_RayTracingTemporal.fxh"
#include "../Core/EchelonFX_RayTracingSpatialFilter.fxh"
#include "../Core/EchelonFX_RadianceReservoir.fxh"


// ---------------------------------------------------------------------------
// Persistent USRR history. The per-frame Current / Resolved / Weights scratch
// textures are shared by the Framework reservoir module; only history is
// effect-owned so GI cannot consume another lighting effect's temporal state.
// ---------------------------------------------------------------------------
texture2D EchelonFX_SSGI_USRR_History < pooled = false; >
{
    Width = BUFFER_WIDTH;
    Height = BUFFER_HEIGHT;
    Format = RGBA16F;
};
sampler2D EFX_SSGI_USRR_HistoryPoint
{
    Texture = EchelonFX_SSGI_USRR_History;
    AddressU = CLAMP; AddressV = CLAMP;
    MagFilter = POINT; MinFilter = POINT;
};
texture2D EchelonFX_SSGI_USRR_HistoryMeta < pooled = false; >
{
    Width = BUFFER_WIDTH;
    Height = BUFFER_HEIGHT;
    Format = RGBA16F;
};
sampler2D EFX_SSGI_USRR_HistoryMetaPoint
{
    Texture = EchelonFX_SSGI_USRR_HistoryMeta;
    AddressU = CLAMP; AddressV = CLAMP;
    MagFilter = POINT; MinFilter = POINT;
};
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
// Per-frame estimate handoff and persistent temporal history.
// Temporal stores the current radiance/region result only within this
// technique and is eligible for cross-effect pooling. History is read from
// the previous frame and remains unpooled. Gather depth/tag/epoch are packed
// into the existing USRR metadata history, avoiding a separate full-res
// R16F depth target.
// ---------------------------------------------------------------------------
texture2D EFX_SSGI_Temporal < pooled = true; >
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

// Reduced-resolution estimator targets. These are frame-local scratch; the
// full-resolution EFX_SSGI_Temporal target remains the sole handoff consumed
// by the existing history, normal, USRR and composite stages.
texture2D EFX_SSGI_HalfDepthGuide < pooled = true; >
{ Width = (BUFFER_WIDTH + 1) / 2; Height = (BUFFER_HEIGHT + 1) / 2; Format = RGBA16F; };
sampler2D EFX_SSGI_HalfDepthGuidePoint
{ Texture = EFX_SSGI_HalfDepthGuide; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; };

texture2D EFX_SSGI_QuarterDepthGuide < pooled = true; >
{ Width = (BUFFER_WIDTH + 3) / 4; Height = (BUFFER_HEIGHT + 3) / 4; Format = RGBA16F; };
sampler2D EFX_SSGI_QuarterDepthGuidePoint
{ Texture = EFX_SSGI_QuarterDepthGuide; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; };

texture2D EFX_SSGI_TemporalHalf < pooled = true; >
{ Width = (BUFFER_WIDTH + 1) / 2; Height = (BUFFER_HEIGHT + 1) / 2; Format = RGBA16F; };
sampler2D EFX_SSGI_TemporalHalfPoint
{ Texture = EFX_SSGI_TemporalHalf; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; };

texture2D EFX_SSGI_TemporalQuarter < pooled = true; >
{ Width = (BUFFER_WIDTH + 3) / 4; Height = (BUFFER_HEIGHT + 3) / 4; Format = RGBA16F; };
sampler2D EFX_SSGI_TemporalQuarterPoint
{ Texture = EFX_SSGI_TemporalQuarter; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; };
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

// Per-pixel receiver depth, frame tag and epoch are packed into the
// existing persistent USRR metadata plane, avoiding another full-screen
// R16F allocation.
texture2D EFX_SSGI_GatherFrameMeta < pooled = false; >
{
    Width = 1;
    Height = 1;
    Format = RGBA16F; // R: frame tag, G: epoch, B: Positioning Space, A: record valid
};
sampler2D EFX_SSGI_GatherFrameMetaPoint
{
    Texture = EFX_SSGI_GatherFrameMeta;
    AddressU = CLAMP; AddressV = CLAMP;
    MagFilter = POINT; MinFilter = POINT;
};
// A per-frame, GI-local openness/freshness handoff; no later effect reads it.
texture2D EFX_SSGI_EnvironmentState < pooled = true; >
{
    Width = 1;
    Height = 1;
    Format = RGBA16F; // R: openness, G: frame tag, B: epoch, A: valid
};
sampler2D EFX_SSGI_EnvironmentStatePoint
{
    Texture = EFX_SSGI_EnvironmentState;
    AddressU = CLAMP; AddressV = CLAMP;
    MagFilter = POINT; MinFilter = POINT;
};

// Scene-global openness is measured once per frame and reused by all pixels.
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

// Global Illumination is the primary group. Implementation and Quality come
// first; the remaining controls are organized beneath functional subsection
// headers so related gather, rejection and scene-adaptation settings stay
// together. Indirect Lighting follows as a separate optional estimator.
// ===========================================================================

uniform int EFX_SSGI_Implementation < ui_category = "Global Illumination"; ui_label = "Implementation"; ui_type = "combo"; ui_items = "Fast Neighborhood\0Depth-Weighted Gather\0Diffuse Color Bleed\0Edge-Aware Clamped Gather\0Multi-Scale Edge-Aware Indirect\0Light-Source Emitter Gather\0"; ui_tooltip =
        "Selects the deterministic screen-space gather method.\n"
        "Fast Neighborhood is the lowest-cost baseline; Depth-Weighted\n"
        "Gather tightens depth rejection; Diffuse Color Bleed widens the\n"
        "soft gather; Edge-Aware Clamped Gather adds radiance-edge\n"
        "weighting and clamping; Multi-Scale adds radial bands; Emitter\n"
        "Gather adds bright-source gating and a broader bounce estimate.\n"
        "Ray-traced estimators use the separate Ray Tracing selector.";  ui_category_closed = 1;> = 0;

uniform int EFX_SSGI_Quality < ui_category = "Global Illumination"; ui_label = "Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip =
        "Controls sampling quality for this effect. Higher tiers\n"
        "increase sample density or filter detail where supported,\n"
        "at higher GPU cost. Global follows Framework Quality."; > = 1;
uniform int EFX_SSGI_Resolution < ui_category = "Global Illumination"; ui_label = "Resolution"; ui_type = "combo"; ui_items = "Full\0Half\0Quarter\0Global\0"; ui_tooltip =
        "Resolution of the indirect-light estimator. Half uses half\n"
        "width and height; Quarter uses one-quarter width and height.\n"
        "Depth-guided reconstruction restores the estimate to full\n"
        "resolution before temporal history, USRR and compositing.\n"
        "Global follows Framework Resolution; without the Framework,\n"
        "Global resolves to Full."; > = 3;


// Internal estimator resolution is independent of Quality. Only the expensive
// GI estimate is reduced; the reconstructed temporal handoff, receiver-normal
// data, USRR and final composite remain full resolution.

uniform float EFX_SSGI_Strength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "Strength"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip =
        "Blend strength of the indirect lighting layer (the\n"
        "composite opacity multiplier; values above 1 only have an\n"
        "effect while Opacity is below 1). While the primary estimator\n"
        "is enabled it also scales the Screen-Space Indirect\n"
        "Lighting composite. 0 disables the primary estimator; with\n"
        "Screen-Space Indirect Lighting off the composite reconstructs\n"
        "the source image untouched."; > = 1.0;

uniform float EFX_SSGI_Intensity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "Intensity"; ui_min = 0.0; ui_max = 3.0; ui_step = 0.05; ui_tooltip =
        "Multiplier on the accumulated indirect radiance added to\n"
        "the image. While the primary estimator is enabled it is\n"
        "the master gain of the combined payload, so it also scales\n"
        "Screen-Space Indirect Lighting. 0 disables the primary\n"
        "estimator: with Screen-Space Indirect Lighting off the\n"
        "composite reconstructs the source image untouched (the\n"
        "effect-specific diagnostic view keeps the estimator for\n"
        "tuning)."; > = 0.25;

// Camera projection is independent of the Ray Tracing enable switch: both the
// deterministic gather and the optional ray-traced estimator share one
// aspect-correct projection. The View Space path can use depth-validated temporal
// reprojection of the deterministic gather through the framework motion bus.
uniform int EFX_SSGI_CameraProjectionHeader < ui_type = "radio"; ui_category = "Global Illumination"; ui_label = " "; ui_text = "\nGlobal Illumination : Camera Projection"; ui_tooltip =
        "Section label, not a functional control. The settings below\n"
        "resolve the gather's sampling footprint and the camera\n"
        "projection shared by the deterministic and ray-traced\n"
        "estimators."; > = 0;
uniform int EFX_SSGI_PositioningSpace < ui_category = "Global Illumination"; ui_label = "Positioning Space"; ui_type = "combo"; ui_items = "View Space (Camera-Relative)\0Receiver-Tangent (Depth + Normal)\0Screen Space (Display-Fixed)\0Motion-Weighted (Flow-Compensated)\0"; ui_tooltip =
        "View Space uses a depth-proportional camera-relative gather.\n"
        "Receiver-Tangent projects taps onto the depth-derived receiver\n"
        "plane. Screen Space keeps the spatial footprint fixed in\n"
        "display UV while allowing validated temporal reprojection.\n"
        "Motion-Weighted uses the View-Space footprint and weights\n"
        "history by flow confidence and speed. Camera Movement Response\n"
        "applies in every space; 0 skips motion sampling and uses the\n"
        "current-frame estimate."; > = 0;
uniform int EFX_SSGI_FOVSource < ui_category = "Global Illumination"; ui_label = "Camera Field of View Source"; ui_type = "combo"; ui_items = "Framework\0Custom\0"; ui_tooltip =
        "Selects the camera field-of-view source. Framework\n"
        "inherits the shared vertical field of view; Custom uses\n"
        "the local Camera Field of View and Field of View Axis\n"
        "controls. If the Framework is inactive, local values are\n"
        "used as the fallback. This choice is independent of the\n"
        "Ray Tracing override."; > = 0;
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
uniform float EFX_SSGI_CameraResponse < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "Camera Movement Response"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Applies camera movement to the GI trace origin and gather\n"
        "footprint in each Positioning Space, and scales temporal\n"
        "history when enabled. View uses depth-derived cursor\n"
        "parallax; Receiver-Tangent adds local depth-normal projection;\n"
        "Screen uses a display-plane shift; Motion-Weighted uses\n"
        "confidence/speed-weighted Framework flow. 0 bypasses\n"
        "movement and motion sampling. Normals are reconstructed\n"
        "from depth.\n"
        ""; > = 1.0;

uniform int EFX_SSGI_RejectionHeader < ui_type = "radio"; ui_category = "Global Illumination"; ui_label = " "; ui_text = "\nGlobal Illumination : Depth & Edge Protection"; ui_tooltip =
        "Section label, not a functional control: the settings\n"
        "below govern depth-aware sample rejection and edge\n"
        "protection: depth falloff, depth tolerance, luminance-edge\n"
        "weighting, contribution clamping and indoor/outdoor\n"
        "adaptation. This header is inert and has no effect on the\n"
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
        "light from crossing strong radiance edges. Edge-Aware\n"
        "Clamped Gather and Multi-Scale apply the full weight, the\n"
        "other neighborhood gathers half of it; Light-Source Emitter\n"
        "Gather and the ray-traced estimators are not edge-weighted."; > = 2.5;

uniform float EFX_SSGI_ContributionLimit < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "Contribution Limit"; ui_min = 0.0; ui_max = 8.0; ui_step = 0.25; ui_tooltip =
        "Opt-in firefly clamp: bounds each accepted sample's\n"
        "indirect radiance to this multiple of its source luminance\n"
        "(the gather clamps against the neighbor's luminance, the\n"
        "ray-traced estimator against the hit pixel's, the\n"
        "Light-Source Emitter Gather against the emitter's). Edge-Aware\n"
        "Clamped Gather and Multi-Scale cap contributions at 1.25x,\n"
        "so higher limits match 1.25 on them."; > = 0.0;

uniform float EFX_SSGI_IndoorOutdoor < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "Indoor/Outdoor Adaptation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Adapts deterministic gathers, ray-traced GI and SSIL to\n"
        "scene enclosure: the classifier and the SSIL response are\n"
        "fully applied at 1; 0 disables the adaptation. Sky receivers\n"
        "and sky gather taps are excluded at every value."; > = 0.0;

uniform int EFX_SSGI_ResponseHeader < ui_type = "radio"; ui_category = "Global Illumination"; ui_label = " "; ui_text = "\nGlobal Illumination : Gather & Response"; ui_tooltip =
        "Section label, not a functional control: the settings\n"
        "below shape gather reach, scattering, radiance filtering,\n"
        "depth rejection, color bleed and diffuse indirect energy.\n"
        "Zero bypasses optional filters and bounce transfer; neutral\n"
        "gain leaves the estimator's energy calibration unchanged.\n"
        "This header is inert and has no effect on the image."; > = 0;

uniform float EFX_SSGI_Radius < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "Gather Radius"; ui_min = 0.001; ui_max = 0.06; ui_step = 0.001; ui_tooltip =
        "Base gather radius in normalized screen units at depth 1.\n"
        "The deterministic gather scales its screen footprint by\n"
        "inverse receiver depth to preserve view-space reach; Screen\n"
        "Space remains display-fixed. The ray-traced estimator maps\n"
        "the same radius to a view-space ray reach at the receiver,\n"
        "scaled by its Ray Length setting."; > = 0.02;

// Gather controls are neutral at zero: Spread scales reach and dark-region
// response; Scatter changes ray directions and secondary transfer; Smoothness
// filters accepted radiance; Softness adjusts depth rejection; Lighting
// Adaptation modulates receiver energy.
uniform float EFX_SSGI_GatherSpread < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "Gather Spread"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Extends deterministic, RT and SSIL reach up to 1.75x.\n"
        "It also broadens distance attenuation and lifts dark-region\n"
        "indirect energy, fading to neutral through midtones. It does\n"
        "not increase sample counts. 0 preserves the base response."; > = 0.0;
uniform float EFX_SSGI_GatherScatter < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "Gather Scatter"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Broadens diffuse RT/SSIL directions toward a uniform\n"
        "hemisphere, widens the glossy VNDF lobe and softens\n"
        "secondary-hit and emitter transfer. 0 preserves each\n"
        "implementation's base direction and transfer response."; > = 0.0;
uniform float EFX_SSGI_GatherJitter < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "Gather Temporal Jitter"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Rotates the deterministic gather's outer taps by a per-pixel\n"
        "phase that advances every frame, so the motion-validated\n"
        "history accumulates differently rotated rings and the\n"
        "fixed ring pattern no longer bands. The four cardinal\n"
        "taps keep their positions. 0 (the default) keeps the\n"
        "fixed ring; 1 uses the full rotation range. Light-Source\n"
        "Emitter Gather advances its ring phase with it too. No\n"
        "effect at Performance (the four cardinal taps stay fixed).\n"
        ""; > = 0.0;
uniform float EFX_SSGI_GatherSmoothness < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "Gather Smoothness"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Blends gather radiance toward progressively softer scene\n"
        "mips. Higher values visibly blur deterministic gathers and\n"
        "emitter bounce while also softening RT/SSIL hit color and\n"
        "easing validated temporal feedback. 0 keeps sharp source\n"
        "samples and adds no gather-filter texture reads."; > = 0.0;
uniform float EFX_SSGI_GatherSoftness < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "Gather Softness"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Softens local bilateral depth rejection and widens RT/SSIL\n"
        "march hit thickness. Higher values accept small depth\n"
        "differences more readily; Gather Smoothness controls\n"
        "radiance blur. Sky escapes remain rejected as geometry."; > = 0.0;
uniform float EFX_SSGI_GatherLightingAdaptation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "Gather Lighting Adaptation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Adapts deterministic, ray-traced and SSIL indirect energy to\n"
        "the receiver's scene luminance. Dark regions receive a gentler\n"
        "contribution; brighter regions retain more. 0 is neutral."; > = 0.0;

uniform float EFX_SSGI_ColorBleed < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "Color Bleed"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Controls chroma only: 0 converts indirect radiance to\n"
        "its luminance, while 1 preserves the source hue and\n"
        "saturation. It no longer changes source energy."; > = 0.35;

uniform float EFX_SSGI_DiffuseGain < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "Diffuse Gain"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.05; ui_tooltip =
        "Scales diffuse indirect radiance across gather and ray paths.\n"
        "1.0 preserves the established response; 0 disables the\n"
        "diffuse contribution from every supported implementation."; > = 1.0;
uniform float EFX_SSGI_DiffuseBounce < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "Diffuse Bounce"; ui_min = 0.0; ui_max = 1.5; ui_step = 0.05; ui_tooltip =
        "Blends accepted gather radiance toward a broader scene-mip\n"
        "neighborhood to diffuse visible source energy and approximate\n"
        "a broader bounce. 0 bypasses the extra scene-color fetch."; > = 0.35;

uniform int EFX_SSGI_AdaptationHeader < ui_type = "radio"; ui_category = "Global Illumination"; ui_label = " "; ui_text = "\nGlobal Illumination : Scene Adaptation & Protection"; ui_tooltip =
        "Section label, not a functional control: the settings\n"
        "below adapt the GI to the scene content -\n"
        "albedo-confidence modulation, vegetation protection,\n"
        "brightness protection, the pre-gather HDR lightmap\n"
        "conditioning and the brightness-adaptive sample budget.\n"
        "This header is inert and has no effect on the image."; > = 0;
uniform float EFX_SSGI_AlbedoExtraction < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "Surface Uniformity"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Uses local luminance variance as a surface-uniformity\n"
        "heuristic. Uniform regions retain more GI; textured or\n"
        "high-variance regions receive less. This is not measured\n"
        "material albedo and may suppress legitimate texture detail."; > = 0.0;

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
        "Blend amount for the selected pseudo-HDR source curve.\n"
        "0 preserves the original backbuffer exactly; 1 applies\n"
        "the full conditioned result. The HDR curve controls below\n"
        "only act while this is above 0. The conditioned frame also\n"
        "feeds the shared scene mip pyramid, so rough Reflections\n"
        "hits read the same curve. This cannot recover true\n"
        "scene-linear radiance from a display-encoded image."; > = 0.0;
uniform int EFX_SSGI_HDRCurve < ui_category = "Global Illumination"; ui_label = "HDR Source Curve"; ui_type = "combo"; ui_items = "Bounded Inverse Reinhard\0Soft Highlight Lift\0Exponential Inverse\0Power-Law Lift\0Rational Highlight Expansion\0"; ui_tooltip =
        "Selects the source-to-pseudo-HDR transfer function. Inverse\n"
        "Reinhard retains the existing highlight recovery; Soft Lift\n"
        "is restrained; Exponential expands near-white values; Power\n"
        "Law lifts midtones; Rational Expansion gives a gentler shoulder.\n"
        "None reconstructs the game's original scene-linear radiance.\n"
        "Requires HDR Lightmap above 0.\n"; > = 0;
uniform float EFX_SSGI_HDRExposure < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "HDR Exposure"; ui_min = -4.0; ui_max = 4.0; ui_step = 0.1; ui_tooltip =
        "Exposure compensation in EV, applied before the selected\n"
        "source curve. Negative values protect highlights; positive\n"
        "values lift the source before conditioning. 0 is neutral.\n"
        "Requires HDR Lightmap above 0.\n"; > = 0.0;
uniform float EFX_SSGI_HDRWhitePoint < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "HDR White Point"; ui_min = 1.01; ui_max = 4.0; ui_step = 0.01; ui_tooltip =
        "Highlight reference for Inverse Reinhard, Exponential\n"
        "Inverse and Rational Expansion. The 1.10 default preserves\n"
        "the original inverse-Reinhard mapping; higher values\n"
        "soften expansion around display white.\n"
        "Requires HDR Lightmap above 0.\n"; > = 1.1;
uniform float EFX_SSGI_HDRCurveStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "HDR Curve Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Blends from the exposure-adjusted source to the selected\n"
        "curve. 0 bypasses curve shaping; 1 applies it fully. Use\n"
        "Exposure, White Point and Gamma to change its response.\n"
        "Requires HDR Lightmap above 0.\n"; > = 1.0;
uniform float EFX_SSGI_HDRGamma < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "HDR Curve Gamma"; ui_min = 0.25; ui_max = 1.5; ui_step = 0.01; ui_tooltip =
        "Exponent for Power-Law Lift. Below 1 lifts midtones;\n"
        "above 1 compresses them. Other curve modes ignore it.\n"
        "Requires HDR Lightmap above 0.\n"; > = 0.75;
uniform float EFX_SSGI_HDRChromaPreservation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "HDR Chroma Preservation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Blends independent RGB-channel mapping toward a single\n"
        "luminance-derived scale. 1 preserves source chromaticity\n"
        "and avoids per-channel hue shifts; 0 keeps legacy RGB mapping.\n"
        "Requires HDR Lightmap above 0.\n"; > = 0.0;

uniform float EFX_SSGI_BrightnessAdaptive < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "Brightness Adaptive"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Brightness-adaptive sample count (inverse-brightness\n"
        "scaling): bright receiver pixels, which already carry strong\n"
        "signal, get fewer gather samples while darker pixels keep the\n"
        "full budget. The count never drops below 4 and never exceeds\n"
        "the Quality budget, so it has no effect at Performance. The\n"
        "ray-traced estimators scale their step budget with it the\n"
        "same way (bright receivers march fewer steps)."; > = 0.0;

// Light-Source Emitter Gather cluster (implementation-exclusive settings stay
// inside the primary group's Scene Adaptation & Protection subgroup, next to
// the brightness-adaptive sample budget - never a standalone category).

uniform float EFX_SSGI_EmitterThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "Bright Source Threshold"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Minimum visible-pixel luminance for a sample to behave as\n"
        "a bright source (Light-Source Emitter Gather only). This is\n"
        "a screen-brightness heuristic, not an emissive-material\n"
        "mask; bright diffuse surfaces can also pass the threshold."; > = 0.3;
uniform float EFX_SSGI_SoftKnee < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "Soft Knee"; ui_min = 0.0; ui_max = 0.5; ui_step = 0.01; ui_tooltip =
        "Softens the Bright Source Threshold transition (Light-Source\n"
        "Emitter Gather only). 0 uses a hard threshold; larger values\n"
        "reduce abrupt changes when source brightness varies slightly\n"
        "between frames."; > = 0.08;


// Indirect Lighting group (the linear-trace SSIL lineage): an independent
// depth-aware one-bounce color gather. It shares the GI camera, quality and
// depth services, but does not require the primary GI estimator to be active
// and is not dispatched by the GI Implementation selector.

uniform bool EFX_SSGI_UseIndirectLighting < ui_category = "Indirect Lighting"; ui_label = "Enable Screen-Space Indirect Lighting"; ui_tooltip =
        "Toggle the screen-space indirect lighting sub-stage: a\n"
        "depth-aware color gather that estimates one-bounce\n"
        "indirect lighting from nearby surfaces. It runs independently\n"
        "of the primary GI Implementation and remains active when\n"
        "primary GI Strength or Intensity is zero. It shares the GI\n"
        "camera projection, depth range and Quality settings.";  ui_category_closed = 1;> = false;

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

uniform float EFX_SSGI_IndirectFalloff < __UNIFORM_SLIDER_FLOAT1 ui_category = "Indirect Lighting"; ui_label = "Distance Falloff"; ui_min = 0.0; ui_max = 3.0; ui_step = 0.05; ui_tooltip =
        "Shapes the distance fade for accepted SSIL hits. 1 keeps\n"
        "the current smoothstep curve; values above 1 favor nearer\n"
        "hits, while 0 removes distance attenuation."; > = 1.0;
uniform float EFX_SSGI_IndirectThickness < __UNIFORM_SLIDER_FLOAT1 ui_category = "Indirect Lighting"; ui_label = "Hit Thickness"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip =
        "Scales the depth thickness used to accept SSIL march hits.\n"
        "1 preserves the current tolerance; 0 uses the minimum safe\n"
        "thickness and rejects more ambiguous intersections."; > = 1.0;
uniform float EFX_SSGI_IndirectNormalInfluence < __UNIFORM_SLIDER_FLOAT1 ui_category = "Indirect Lighting"; ui_label = "Normal Influence"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Blends the receiver/hit normal agreement weight toward 1.\n"
        "1 retains current normal rejection; 0 disables that weight."; > = 1.0;
uniform float EFX_SSGI_IndirectSampleDensity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Indirect Lighting"; ui_label = "Sample Density"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip =
        "Scales the quality-based SSIL ray count before the shared\n"
        "residual march-budget clamp. 1 preserves the current count;\n"
        "0 disables SSIL rays without affecting other GI estimators."; > = 1.0;







// ===========================================================================
// Hidden source uniforms
// ===========================================================================
// Hidden source uniforms are declared by each effect; ReShade does not merge
// declarations between effects. The depth-availability source is retained for
// the Framework-off fallback. With Framework active, depth validity comes from
// the shared control texture. Frame-time input uses ReShade's frametime source
// in milliseconds.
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

// Film Grain group. The Framework grain pass remains full-screen; this
// toggle adds a local grain stage only within the GI contribution region.
uniform bool EFX_SSGI_OverrideGrain < ui_category = "Film Grain"; ui_category_toggle = 1; ui_label = "Override Film Grain"; ui_tooltip =
        "Adds this effect's local Film Grain within its active\n"
        "region, after the Framework's full-screen grain pass.\n"
        "Disabled: no local grain is added.";  ui_category_closed = 1;> = false;
uniform int EFX_SSGI_Grain < ui_category = "Film Grain"; ui_label = "Implementation"; ui_type = "combo"; ui_items = "None\0Emulsion\0Energy Conservative\0Digital Sensor\0Gaussian Multiplicative\0Rotated Perlin\0Density Perlin\0Simplex Gradient\0Quantized Halide\0Correlated Grain\0"; ui_tooltip =
        "Selects the grain pattern used by this effect when\n"
        "Override Film Grain is enabled. The available patterns\n"
        "match the Framework grain system."; > = 0;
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

uniform float EFX_SSGI_GrainAnimationSpeed < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Film Grain"; ui_label = "Grain Animation Speed";
    ui_min = 0.0; ui_max = 4.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the Framework Grain Animation Speed.\n"
        "0 freezes the selected pattern; 1 is nominal; higher values\n"
        "accelerate its flicker or shimmer. Used only while Override\n"
        "Film Grain is enabled.";
> = 1.0;

// Depth Buffer group (Override toggle first; inherits the framework globals while OFF).
uniform bool  EFX_SSGI_OverrideDepth < ui_category = "Depth Buffer"; ui_category_toggle = 1; ui_label = "Override Depth Buffer"; ui_tooltip =
        "When enabled, GI uses its local depth range and culling\n"
        "settings. The Framework's global Depth Buffer Baseline\n"
        "still applies as a shared near-depth floor. Otherwise,\n"
        "the Framework depth range and culling settings are used.";  ui_category_closed = 1;> = false;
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
        "When enabled, this effect's ray-marched GI runs regardless\n"
        "of the Framework's global Enable Ray Tracing switch, and\n"
        "its local Ray Length and Jitter Pattern are used. When\n"
        "disabled, the Framework controls ray tracing and supplies\n"
        "those shared parameters.";  ui_category_closed = 1;> = false;
uniform int EFX_SSGI_RTImplementation < ui_category = "Ray Tracing"; ui_label = "Implementation"; ui_type = "combo"; ui_items = "Diffuse Rays\0Diffuse Rays + Hit Bounce\0Temporal Diffuse Rays\0Glossy VNDF Rays\0Two-Bounce Diffuse Path Tracing\0"; ui_tooltip =
        "Selects the stochastic indirect-light estimator. Hit Bounce\n"
        "adds a filtered neighborhood around each primary hit. Two-Bounce\n"
        "Path Tracing launches a second diffuse screen-space ray from\n"
        "the primary hit. Temporal Diffuse, Glossy VNDF and Two-Bounce\n"
        "modes use validated motion history when available."; > = 0;
uniform float EFX_SSGI_RTRayLength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "Ray Length"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.05; ui_tooltip =
        "Local override for the shared Ray Tracing reach multiplier.\n"
        "It scales both the primary and secondary segments of Two-Bounce\n"
        "Path Tracing and the reach of Screen-Space Indirect Lighting.\n"
        "Applies only while Override Ray Tracing is enabled (or the\n"
        "Framework is off); otherwise the Framework's shared value is\n"
        "inherited."; > = 1.0;

uniform int EFX_SSGI_RTJitterPattern < ui_category = "Ray Tracing"; ui_label = "Jitter Pattern"; ui_type = "combo"; ui_items = "Off\0Interleaved Gradient\0Blue Noise\0"; ui_tooltip =
        "Off keeps primary and secondary path samples frame-stable.\n"
        "Interleaved Gradient uses the procedural IGN phase with\n"
        "golden-ratio frame rotation; Blue Noise uses the shared\n"
        "blue-noise phase with the same rotation. Both path segments\n"
        "derive their samples from this shared pattern."; > = 0;
uniform int EFX_SSGI_RTAdvancedHeader < ui_type = "radio"; ui_category = "Ray Tracing"; ui_label = " "; ui_text = "\nRay Tracing : Advanced"; ui_tooltip =
        "Section label, not a functional control. The controls\n"
        "below are implementation-specific ray-tracing parameters\n"
        "for the selected effect path. Unused controls are ignored.\n"
        "This header is inert and has no effect on the image.\n"
        ""; > = 0;
uniform float EFX_SSGI_HitBounceStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "Hit Bounce Strength"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip =
        "Scales the geometry-filtered four-neighbor contribution\n"
        "around each primary ray hit in Diffuse Rays + Hit Bounce.\n"
        "0 disables that neighborhood gather."; > = 0.5;
uniform float EFX_SSGI_PathBounceStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "Path Bounce Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Scales the second screen-space ray segment in Two-Bounce\n"
        "Diffuse Path Tracing. The primary hit colour is used as a\n"
        "bounded reflectance proxy because no material/albedo buffer\n"
        "is exposed. 0 disables the secondary path segment."; > = 0.5;
uniform float EFX_SSGI_RTSpatialFilter < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "Spatial Filter"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Strength of the depth-aware bilateral spatial filter\n"
        "applied to the temporally-resolved payload in the\n"
        "composite stage (after temporal accumulation). Reduces the\n"
        "per-pixel stochastic noise that causes jittering and\n"
        "flickering when ray tracing is enabled."; > = 0.0;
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
#if EFX_FAST_SAMPLING_AVAILABLE
uniform bool EFX_SSGI_RTUseFAST < ui_category = "Ray Tracing"; ui_label = "FAST Spatiotemporal Samples"; ui_tooltip =
        "Use EA's FAST sample volume for standard diffuse cosine rays.\n"
        "Two-Bounce Path Tracing keeps both segments on the shared\n"
        "jitter/rank sequence. Glossy VNDF, hit tests and history are\n"
        "unchanged. Requires ReShade 5.9+. Disabled by default."; > = false;
#endif
uniform float EFX_SSGI_CrossEffectBounce < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "Cross-Effect Bounce"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Adds validated reflection radiance at GI ray-hit pixels.\n"
        "Independent of Multi-Bounce; enable Reflections before GI\n"
        "so its current-frame history is available."; > = 0.0;

uniform float EFX_SSGI_OklabDistance < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "Oklab Distance Attenuation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Perceptual distance falloff: replaces the linear RGB\n"
        "distance falloff with an Oklab lightness-channel division\n"
        "that darkens distant hits in line with human brightness\n"
        "perception instead of linearly."; > = 0.0;

uniform float3 EFX_SSGI_SkyColor < ui_category = "Ray Tracing"; ui_label = "Sky Horizon Color"; ui_type = "color"; ui_tooltip =
        "Horizon colour used for rays that escape to the sky.\n"
        "It is blended toward Sky Zenith Color by ray elevation."; > = float3(0.0, 0.0, 0.0);
uniform float3 EFX_SSGI_SkyZenithColor < ui_category = "Ray Tracing"; ui_label = "Sky Zenith Color"; ui_type = "color"; ui_tooltip =
        "Zenith colour used for rays that escape to the sky.\n"
        "Together with Sky Horizon Color it forms a simple\n"
        "directional environment gradient."; > = float3(0.0, 0.0, 0.0);

uniform float EFX_SSGI_MultiBounce < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "Multi-Bounce"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip =
        "Adds bounded previous-frame GI at validated primary ray hits.\n"
        "Motion, depth, frame and normal checks reject uncertain history.\n"
        "This temporal screen-space reuse is distinct from the explicit\n"
        "second ray segment in Two-Bounce Diffuse Path Tracing."; > = 0.0;
uniform float EFX_SSGI_HitFormFactor < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "Hit Form Factor"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Weights each ray-traced hit by the cosine geometry term\n"
        "between the hit surface and the receiver (the form factor):\n"
        "hits seen from behind or lying behind the receiver's own\n"
        "surface stop leaking light. 0 keeps the distance-only\n"
        "falloff (the default); 1 applies the full form factor.\n"
        "Costs the hit-normal reconstruction while above 0.\n"
        ""; > = 0.0;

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

// Motion Vectors group (consumer side of the shared framework provider; the
// temporal RT implementations and deterministic view-space gather (including its Receiver-Tangent mode)
// consume the published vectors through
// the canonical EchelonFX_Motion.fxh contract - no local re-estimation, and
// no local override of the provider's Implementation or Quality).
uniform bool EFX_SSGI_OverrideMotion < ui_category = "Motion Vectors"; ui_category_toggle = 1; ui_label = "Override Motion Vectors"; ui_tooltip =
        "When enabled, GI applies its local Confidence Threshold\n"
        "to the vectors published by the Framework. When disabled,\n"
        "the Framework provider's validity and confidence gate\n"
        "decides which vectors GI accepts. The shared estimator\n"
        "and its quality settings remain controlled by Framework.";  ui_category_closed = 1;> = false;
uniform float EFX_SSGI_MotionConfidence < __UNIFORM_SLIDER_FLOAT1 ui_category = "Motion Vectors"; ui_label = "Confidence Threshold"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Consumer-side acceptance threshold on the published\n"
        "vectors' confidence, applied while 'Override Motion\n"
        "Vectors' is enabled. Higher values reject uncertain\n"
        "reprojections harder - fewer ghosting artifacts at the\n"
        "cost of more pixels falling back to the current-frame\n"
        "estimate (which reads as more visible stochastic noise\n"
        "there)."; > = 0.5;
uniform float EFX_SSGI_HistoryWeight < __UNIFORM_SLIDER_FLOAT1 ui_category = "Motion Vectors"; ui_label = "History Weight"; ui_min = 0.0; ui_max = 0.95; ui_step = 0.05; ui_tooltip =
        "Reference blend for the previous-frame estimate at 60 FPS.\n"
        "Deterministic gathers normalize this response by current\n"
        "frame time and validate receiver motion and depth before\n"
        "reusing history; temporal ray-tracing implementations use\n"
        "the same frame-time-normalized response. Higher values\n"
        "reduce noise faster but can trail lighting changes. 0 keeps\n"
        "only the current frame."; > = 0.85;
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
        "or more at full gain) receives no history, cutting smear\n"
        "trails from noisy vectors on fast pans. 0 keeps the fixed\n"
        "EMA (default). Applies to temporal ray tracing and the\n"
        "deterministic gathers in every Positioning Space."; > = 0.0;
uniform float EFX_SSGI_OklabTemporal < __UNIFORM_SLIDER_FLOAT1 ui_category = "Motion Vectors"; ui_label = "Oklab Temporal Blend"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Blends validated temporal history in Oklab instead of\n"
        "linear RGB for the deterministic gathers in every\n"
        "Positioning Space and the Temporal Diffuse Rays and Glossy\n"
        "VNDF estimators. 0 keeps linear blending; 1 uses full\n"
        "Oklab interpolation. No effect when History Weight is 0\n"
        "or history is rejected."; > = 0.0;
uniform float EFX_SSGI_CatmullRomHistory < __UNIFORM_SLIDER_FLOAT1 ui_category = "Motion Vectors"; ui_label = "History Sharpening"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Adds a zero-extra-fetch Laplacian detail boost to the\n"
        "validated four-tap history resample. Higher values restore\n"
        "local detail but can amplify temporal noise. 0 keeps the\n"
        "depth-weighted bilinear history unchanged."; > = 0.0;

// Debanding & Dithering group. The Framework pass remains full-screen;
// this toggle adds local processing only within the GI contribution region.
uniform bool EFX_SSGI_OverrideDD < ui_category = "Debanding & Dithering"; ui_category_toggle = 1; ui_label = "Override Debanding & Dithering"; ui_tooltip =
        "Adds local debanding and dithering within this effect's\n"
        "active region, after the Framework's full-screen pass.\n"
        "Disabled: no local DD is applied.";  ui_category_closed = 1;> = false;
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

uniform int EFX_SSGI_Debug < ui_category = "Debug"; ui_label = "Debug View"; ui_type = "combo"; ui_items = "Normal\0Split Screen A/B\0Raw Effect\0Absolute Difference\0Signed Contribution\0Depth Buffer\0Indirect Radiance / Gather Weights\0Indoor/Outdoor Classifier\0Banding Detection\0Debanding Contribution\0Dithering Signal\0"; ui_tooltip =
        "Diagnostic views; 0-5 follow the shared EchelonFX debug\n"
        "contract (Normal, Split Screen A/B against the\n"
        "framework-captured pristine frame, Raw Effect, Absolute\n"
        "Difference, Signed Contribution and the Depth Buffer layer\n"
        "view); 6 shows the indirect radiance / gather weights, 7 the\n"
        "Indoor/Outdoor classifier and 8-10 preview the Debanding &\n"
        "Dithering systems.";  ui_category_closed = 1;> = 0;

// ---------------------------------------------------------------------------
// Oklab encode/decode for the Oklab Distance Attenuation control is delegated
// to the shared EFX_RT_RGBtoOKL / EFX_RT_OKLtoRGB helpers in
// EchelonFX_RayTracing.fxh (the same encode/decode EFX_OklabLerp uses for the
// temporal blend). SSGI consumes the lightness channel directly without going
// through the full lerp, so the encode/decode are exposed as standalone calls
// here. See EchelonFX_RayTracing.fxh for the implementation.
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
    EFX_CameraProjection_TangentPair(
        frameworkActive, frameworkFov,
        EFX_SSGI_FOVSource, EFX_SSGI_FieldOfView,
        EFX_SSGI_FieldOfViewAxis, tanV, tanH);
}

// Color Bleed controls chroma only: both ends have identical luminance.
float3 EFX_SSGI_ApplyColorBleed(float3 radiance, float amount)
{
    const float3 nonnegative = max(radiance, 0.0);
    const float luminance = max(EFX_Luma(nonnegative), 0.0);
    return lerp(luminance.xxx, nonnegative, saturate(amount));
}

// Map one display-referred channel into bounded pseudo-HDR source radiance.
// The legacy modes retain their original transfer functions at the default
// exposure, white point and curve strength. The new modes are intentionally
// named as approximations: a post-tonemap backbuffer cannot reveal the game's
// true scene-linear radiance.
float EFX_SSGI_HDRMapScalar(float source)
{
    const float exposure = exp2(clamp(EFX_SSGI_HDRExposure, -4.0, 4.0));
    const float x = max(source, 0.0) * exposure;
    const float whitePoint = max(EFX_SSGI_HDRWhitePoint, 1.01);
    float mapped = x;

    if (EFX_SSGI_HDRCurve == 0)
    {
        // Existing bounded inverse-Reinhard approximation.
        mapped = x / max(whitePoint - x, 0.001);
    }
    else if (EFX_SSGI_HDRCurve == 1)
    {
        // Existing soft highlight lift, unchanged at the default settings.
        const float sdr = min(x, 1.0);
        const float softLift = sdr + 0.5 * sdr * sdr * (1.0 - sdr);
        mapped = max(x, softLift);
    }
    else if (EFX_SSGI_HDRCurve == 2)
    {
        // Approximate the inverse of an exponential display shoulder.
        // Add the above-white tail separately so HDR-like inputs remain
        // monotonic instead of collapsing to a single maximum value.
        const float normalized = min(x / whitePoint, 0.9999);
        mapped = -log(max(1.0 - normalized, 1.0e-4)) * whitePoint
            + max(x - whitePoint, 0.0);
    }
    else if (EFX_SSGI_HDRCurve == 3)
    {
        // A simple midtone lift/compression curve with an adjustable exponent.
        mapped = pow(abs(max(x, 0.0)), clamp(EFX_SSGI_HDRGamma, 0.25, 1.5));
    }
    else
    {
        // A monotonic rational expansion with a gradually increasing shoulder.
        const float normalized = x / whitePoint;
        mapped = x * (1.0 + normalized) / (1.0 + 0.5 * normalized);
    }

    const float curveStrength = saturate(EFX_SSGI_HDRCurveStrength);
    mapped = x + (mapped - x) * curveStrength;
    return min(max(mapped, 0.0), 16.0);
}

// Apply the same source transform to the full-resolution gather reads and to
// the shared mip-pyramid writer. Chroma Preservation optionally applies the
// scalar curve to luminance and scales RGB uniformly, avoiding channel-wise
// hue shifts while retaining the source's chromaticity.
float3 EFX_SSGI_ApplyHDRSourceCurve(float3 source)
{
    const float blend = saturate(EFX_SSGI_HDRLightmap);
    float3 result = source;
    if (blend > 0.0)
    {
        const float3 nonnegative = max(source, 0.0);
        const float3 channelMapped = float3(
            EFX_SSGI_HDRMapScalar(nonnegative.r),
            EFX_SSGI_HDRMapScalar(nonnegative.g),
            EFX_SSGI_HDRMapScalar(nonnegative.b));

        const float sourceLuma = max(EFX_Luma(nonnegative), 0.0);
        const float mappedLuma = EFX_SSGI_HDRMapScalar(sourceLuma);
        // Limit the uniform chroma scale by the brightest channel.
        const float chromaScale = min(
            mappedLuma / max(sourceLuma, 1.0e-5),
            16.0 / max(max(nonnegative.r, max(nonnegative.g, nonnegative.b)), 1.0e-5));
        const float3 luminanceMapped = nonnegative * chromaScale;
        const float3 conditioned = lerp(
            channelMapped, luminanceMapped, saturate(EFX_SSGI_HDRChromaPreservation));
        result = lerp(source, conditioned, blend);
    }
    return result;
}

// Artistic diffuse-lobe broadening shared by primary RT rays, secondary
// path segments and SSIL. At scatter=0 this returns the original cosine-ray
// generator exactly. Increasing scatter blends toward a uniform-hemisphere
// direction while remaining above the geometric surface.
float3 EFX_SSGI_ScatteredCosineDirection(float2 xi, float3 normal,
                                        float3 tangent, float3 bitangent,
                                        float scatter)
{
    const float amount = saturate(scatter);
    float3 result = EFX_RT_CosineDirection(xi, normal, tangent, bitangent);
    if (amount > 0.0)
    {
        const float cosineTheta = saturate(xi.x);
        const float sineTheta = sqrt(max(1.0 - cosineTheta * cosineTheta, 0.0));
        const float phi = 6.28318530718 * xi.y;
        const float3 uniformDirection = normalize(
            normal * cosineTheta
            + tangent * (sineTheta * cos(phi))
            + bitangent * (sineTheta * sin(phi)));
        result = EFX_SafeNormalize(lerp(
            result, uniformDirection, 0.65 * amount));
    }
    return result;
}

float EFX_SSGI_SoftSourceWeight(float luminance, float threshold, float softKnee)
{
    const float knee = max(softKnee, 0.0);
    const float hardWeight = step(threshold, luminance);
    const float softWeight = smoothstep(max(threshold - knee, 0.0),
                                        threshold + max(knee, 1.0e-4),
                                        luminance);
    return lerp(hardWeight, softWeight, step(1.0e-4, knee));
}

// Reconstruct a surface normal from live depth. Far-plane hits are invalid.
void EFX_SSGI_ReconstructNormal(float2 uv, float tanV, float tanH,
                               out float depth, out float3 normal,
                               out float valid)
{
    const float2 px = ReShade::PixelSize;
    const float2 huv = EFX_ClampUV(uv);
    depth = EFX_SampleDepth(huv);
    normal = 0.0.xxx;
    valid = 0.0;
    if (depth <= 0.0 || depth >= EFX_RT_SKY_Z) return;
    const float2 uvL = EFX_ClampUV(huv - float2(px.x, 0.0));
    const float2 uvR = EFX_ClampUV(huv + float2(px.x, 0.0));
    const float2 uvU = EFX_ClampUV(huv - float2(0.0, px.y));
    const float2 uvD = EFX_ClampUV(huv + float2(0.0, px.y));
    const float dL = EFX_SampleDepth(uvL), dR = EFX_SampleDepth(uvR);
    const float dU = EFX_SampleDepth(uvU), dD = EFX_SampleDepth(uvD);
    const float3 pC = EFX_RT_ViewPos(huv, depth, tanV, tanH);
    const float3 pL = EFX_RT_ViewPos(uvL, dL, tanV, tanH);
    const float3 pR = EFX_RT_ViewPos(uvR, dR, tanV, tanH);
    const float3 pU = EFX_RT_ViewPos(uvU, dU, tanV, tanH);
    const float3 pD = EFX_RT_ViewPos(uvD, dD, tanV, tanH);
    normal = EFX_RT_NormalFromPositions(pC, pL, pR, pU, pD);
    valid = (dot(normal, normal) > 1.0e-4) ? 1.0 : 0.0;
}

// Previous GI at a ray hit is reused only if reprojection, frame/epoch,
// depth and stored receiver normal identify the same surface. Existing USRR
// metadata/normal textures are reused; no extra full-resolution history.
float3 EFX_SSGI_HistoryBounceSample(float2 hitUV, float hitDepth,
                                   float3 hitNormal, int positionSpace,
                                   out float support)
{
    float3 result = 0.0.xxx;
    support = 0.0;

    // Retain the original no-read gate for disabled/first-frame bounce reuse.
    const bool historyAvailable = !(
        EFX_SSGI_FrameCount <= 0 || EFX_SSGI_MultiBounce <= 0.0
        || EFX_SSGI_CameraResponse <= 0.0
        || !EFX_Motion_Published(EFX_SSGI_FrameCount));
    if (historyAvailable)
    {
        const int previousFrame = EFX_PreviousFrameIndex(EFX_SSGI_FrameCount);
        const float expectedTag = EFX_FrameTag(previousFrame);
        const float expectedEpoch = EFX_FrameEpoch(previousFrame);
        const float4 frameMeta = tex2Dlod(
            EFX_SSGI_GatherFrameMetaPoint, float4(0.5, 0.5, 0.0, 0.0));
        // Channel B records the estimator that wrote the history: the
        // deterministic gather publishes its Positioning Space (0-3) and a
        // ray-traced frame publishes -1. Bounce reuse is a scaled additive
        // term, not a temporal blend, so history from either estimator is
        // accepted; anything else is an unread or foreign record.
        const bool estimatorMatches = abs(frameMeta.b - (float)positionSpace) < 0.25
            || abs(frameMeta.b + 1.0) < 0.25;
        const bool frameMetaValid = !(
            frameMeta.a < 0.5
            || abs(frameMeta.r - expectedTag) >= 0.25
            || abs(frameMeta.g - expectedEpoch) >= 0.25
            || !estimatorMatches);
        if (frameMetaValid)
        {
            const float4 motion = EFX_Motion_Sample(hitUV);
            if (EFX_Motion_IsValid(motion))
            {
                const float confidence = EFX_Motion_Confidence(motion);
                const float confidenceThreshold = EFX_SSGI_OverrideMotion
                    ? EFX_SSGI_MotionConfidence : -1.0;
                const bool confidenceValid = !(
                    confidenceThreshold >= 0.0 && confidence < confidenceThreshold);
                if (confidenceValid)
                {
                    float2 previousUV = 0.0.xx;
                    if (EFX_Motion_ReprojectionInFrame(hitUV, motion, previousUV))
                    {
                        const float4 previousGI = tex2Dlod(
                            EFX_SSGI_HistoryPoint, float4(previousUV, 0.0, 0.0));
                        const float4 previousMeta = tex2Dlod(
                            EFX_SSGI_USRR_HistoryMetaPoint, float4(previousUV, 0.0, 0.0));
                        const float2 previousNormalEncoded = tex2Dlod(
                            EFX_SSGI_USRR_HistoryNormalPoint, float4(previousUV, 0.0, 0.0)).rg;
                        const bool previousMetaValid = !(
                            abs(previousGI.a - expectedTag) >= 0.25
                            || abs(previousMeta.g - expectedTag) >= 0.25
                            || abs(previousMeta.b - expectedEpoch) >= 0.25
                            || previousMeta.r <= 0.0 || previousMeta.r >= EFX_RT_SKY_Z);
                        const bool previousNormalValid = !any(abs(previousNormalEncoded) > 1.5);
                        if (previousMetaValid && previousNormalValid)
                        {
                            const float relativeDepthDelta = abs(previousMeta.r - hitDepth)
                                / max(max(previousMeta.r, hitDepth), 0.02);
                            const float depthTolerance = max(0.005, 0.01 + EFX_SSGI_DepthBias);
                            const float depthSupport = 1.0 - smoothstep(
                                depthTolerance, depthTolerance * 3.0, relativeDepthDelta);
                            const float3 previousNormal = EFX_USRR_DecodeNormal(previousNormalEncoded);
                            const float normalAgreement = dot(
                                EFX_SafeNormalize(hitNormal), EFX_SafeNormalize(previousNormal));
                            const float normalSupport = smoothstep(0.70, 0.95, normalAgreement);
                            const float motionPixels = EFX_Motion_VelocityPixels(motion);
                            const float motionSupport = 1.0 - saturate(
                                motionPixels / EFX_RT_TEMPORAL_MOTION_PIXELS)
                                * saturate(EFX_SSGI_MotionDecay);
                            const float motionWeight = (positionSpace == 3)
                                ? EFX_CameraProjection_MotionWeightedFactor(confidence, motionPixels)
                                : 1.0;
                            support = saturate(confidence) * depthSupport * normalSupport
                                * motionSupport * motionWeight * saturate(EFX_SSGI_CameraResponse);
                            result = max(previousGI.rgb, 0.0);
                        }
                    }
                }
            }
        }
    }
    return result;
}

// Resolve the previous receiver's depth along its current-to-previous motion
// vector, then convert that depth back into the prior gather footprint. The
// previous depth is stored by this effect at the end of the preceding frame;
// it is never approximated by sampling the CURRENT depth buffer at previousUV.
// Four independently validated point taps provide a bilinear, edge-aware
// history support mask. The shared History Weight is normalized by frame time;
// Gather Smoothness optionally eases the validated radius transition. Log-radius
// interpolation keeps proportional changes smooth across the perspective range.
float EFX_SSGI_TemporalGatherRadius(float2 uv, float receiverDepth,
                                    float currentRadius, int positionSpace,
                                    float depthGradient,
                                    out float2 previousUVOut,
                                    out float4 historyWeightsOut,
                                    out float feedbackCeilingOut,
                                    out float historyValidOut)
{
    float result = currentRadius;
    previousUVOut = uv;
    historyWeightsOut = 0.0.xxxx;
    feedbackCeilingOut = 0.0;
    historyValidOut = 0.0;

    const bool historyAvailable = !(
        EFX_SSGI_FrameCount <= 0
        || EFX_SSGI_CameraResponse <= 0.0
        || EFX_SSGI_HistoryWeight <= 0.0
        || !EFX_Motion_Published(EFX_SSGI_FrameCount));
    if (historyAvailable)
    {
        const float4 motion = EFX_Motion_Sample(uv);
        if (EFX_Motion_IsValid(motion))
        {
            const float confidenceThreshold = EFX_SSGI_OverrideMotion
                ? EFX_SSGI_MotionConfidence : -1.0;
            const float confidence = EFX_Motion_Confidence(motion);
            const bool confidenceValid = !(
                confidenceThreshold >= 0.0 && confidence < confidenceThreshold);
            if (confidenceValid)
            {
                float2 previousUV = 0.0.xx;
                if (EFX_Motion_ReprojectionInFrame(uv, motion, previousUV))
                {
                    // The global record rejects stale history, frame-tag wrap,
                    // another Positioning Space, or the ray-traced gather path.
                    const int previousFrame = EFX_PreviousFrameIndex(EFX_SSGI_FrameCount);
                    const float4 frameMeta = tex2Dlod(
                        EFX_SSGI_GatherFrameMetaPoint, float4(0.5, 0.5, 0.0, 0.0));
                    const bool frameMetaValid = !(
                        frameMeta.a < 0.5
                        || abs(frameMeta.r - EFX_FrameTag(previousFrame)) >= 0.25
                        || abs(frameMeta.g - EFX_FrameEpoch(previousFrame)) >= 0.25
                        || abs(frameMeta.b - (float)positionSpace) >= 0.25);
                    if (frameMetaValid)
                    {
                        // Reconstruct the previous-frame bilinear footprint in texel-center space.
                        const float2 frameSize = float2(BUFFER_WIDTH, BUFFER_HEIGHT);
                        const float2 texelPosition = previousUV * frameSize - 0.5;
                        const float2 lowerTexel = (floor(texelPosition) + 0.5) / frameSize;
                        const float2 fraction = frac(texelPosition);
                        const float2 texelStep = ReShade::PixelSize;
                        const float2 uv00 = EFX_ClampUV(lowerTexel);
                        const float2 uv10 = EFX_ClampUV(lowerTexel + float2(texelStep.x, 0.0));
                        const float2 uv01 = EFX_ClampUV(lowerTexel + float2(0.0, texelStep.y));
                        const float2 uv11 = EFX_ClampUV(lowerTexel + texelStep);

                        const float4 previousMeta00 = tex2Dlod(EFX_SSGI_USRR_HistoryMetaPoint, float4(uv00, 0.0, 0.0));
                        const float4 previousMeta10 = tex2Dlod(EFX_SSGI_USRR_HistoryMetaPoint, float4(uv10, 0.0, 0.0));
                        const float4 previousMeta01 = tex2Dlod(EFX_SSGI_USRR_HistoryMetaPoint, float4(uv01, 0.0, 0.0));
                        const float4 previousMeta11 = tex2Dlod(EFX_SSGI_USRR_HistoryMetaPoint, float4(uv11, 0.0, 0.0));
                        const float4 previousDepths = float4(
                            previousMeta00.r, previousMeta10.r, previousMeta01.r, previousMeta11.r);
                        const float expectedPixelTag = EFX_FrameTag(previousFrame);
                        const float expectedPixelEpoch = EFX_FrameEpoch(previousFrame);
                        const float4 validDepths = float4(
                            (previousDepths.x > 0.0 && previousDepths.x < EFX_RT_SKY_Z
                             && abs(previousMeta00.g - expectedPixelTag) < 0.25
                             && abs(previousMeta00.b - expectedPixelEpoch) < 0.25) ? 1.0 : 0.0,
                            (previousDepths.y > 0.0 && previousDepths.y < EFX_RT_SKY_Z
                             && abs(previousMeta10.g - expectedPixelTag) < 0.25
                             && abs(previousMeta10.b - expectedPixelEpoch) < 0.25) ? 1.0 : 0.0,
                            (previousDepths.z > 0.0 && previousDepths.z < EFX_RT_SKY_Z
                             && abs(previousMeta01.g - expectedPixelTag) < 0.25
                             && abs(previousMeta01.b - expectedPixelEpoch) < 0.25) ? 1.0 : 0.0,
                            (previousDepths.w > 0.0 && previousDepths.w < EFX_RT_SKY_Z
                             && abs(previousMeta11.g - expectedPixelTag) < 0.25
                             && abs(previousMeta11.b - expectedPixelEpoch) < 0.25) ? 1.0 : 0.0);

                        const float motionPixels = EFX_Motion_VelocityPixels(motion);
                        const float motionTolerance = lerp(0.025, 0.15, saturate(motionPixels / 64.0));
                        // Tighten tolerance near a current-frame depth edge to
                        // avoid pulling radius history across silhouettes.
                        const float relativeDepthGradient = depthGradient / max(receiverDepth, 0.02);
                        const float edgeFactor = saturate(relativeDepthGradient * 16.0);
                        const float depthTolerance = max(
                            0.005, motionTolerance * lerp(1.0, 0.5, edgeFactor));
                        const float4 relativeDepthDelta = abs(previousDepths - receiverDepth)
                            / max(max(previousDepths, receiverDepth), 0.02);
                        const float4 depthWeights = exp2(-relativeDepthDelta / depthTolerance);
                        const float4 bilinearWeights = float4(
                            (1.0 - fraction.x) * (1.0 - fraction.y),
                            fraction.x * (1.0 - fraction.y),
                            (1.0 - fraction.x) * fraction.y,
                            fraction.x * fraction.y);
                        const float4 historyWeights = bilinearWeights * validDepths * depthWeights;
                        const float support = dot(historyWeights, float4(1.0, 1.0, 1.0, 1.0));

                        if (support >= EFX_RT_TEMPORAL_MIN_SUPPORT)
                        {
                            const float previousDepth = dot(previousDepths, historyWeights)
                                / max(support, EFX_EPSILON);
                            float previousRadius = (positionSpace == 2)
                                ? currentRadius
                                : (EFX_SSGI_Radius
                                    * (1.0 + 0.75 * saturate(EFX_SSGI_GatherSpread))
                                    / max(previousDepth, 0.02));
                            if (EFX_SSGI_Implementation == 2 && positionSpace != 2)
                                previousRadius *= 1.15;

                            // Match radiance history's frame-time-normalized History Weight response.
                            const float historyWeight = min(
                                EFX_TimeNormalizedHistoryWeight(saturate(EFX_SSGI_HistoryWeight), EFX_SSGI_FrameTimeMs), 0.95);
                            float feedbackCeiling = historyWeight * saturate(EFX_SSGI_CameraResponse);
                            if (positionSpace == 3)
                                feedbackCeiling *= EFX_CameraProjection_MotionWeightedFactor(
                                    confidence, motionPixels);
                            else if (EFX_SSGI_OverrideMotion)
                                feedbackCeiling *= confidence;
                            if (EFX_SSGI_MotionDecay > 0.0)
                                feedbackCeiling *= 1.0 - saturate(motionPixels / EFX_RT_TEMPORAL_MOTION_PIXELS)
                                    * EFX_SSGI_MotionDecay;

                            previousUVOut = previousUV;
                            historyWeightsOut = historyWeights;
                            feedbackCeilingOut = saturate(feedbackCeiling);
                            historyValidOut = 1.0;

                            const float linearRadiusFeedback = feedbackCeiling * saturate(support);
                            const float easedRadiusFeedback = lerp(
                                linearRadiusFeedback,
                                smoothstep(0.0, 0.70, linearRadiusFeedback),
                                saturate(EFX_SSGI_GatherSmoothness));
                            result = exp2(lerp(log2(max(currentRadius, EFX_EPSILON)),
                                               log2(max(previousRadius, EFX_EPSILON)),
                                               min(easedRadiusFeedback, 0.95)));
                        }
                    }
                }
            }
        }
    }
    return result;
}

// Resolve gathered radiance using the exact same reprojected previous-depth
// taps used by the radius filter. Each radiance texel must carry the previous
// frame tag independently; a missing/depth-rejected tap reduces support rather
// than invalidating the other three. This avoids comparing a reprojected
// previous receiver against depth sampled at that coordinate in the CURRENT
// frame, which is not the same surface after camera motion.
float4 EFX_SSGI_ResolveGatherRadiance(float2 previousUV,
                                     float4 previousDepthWeights,
                                     float3 currentRadiance,
                                     float feedbackCeiling)
{
    const float4 rejected = float4(currentRadiance, 0.0);
    float4 result = rejected;
    // Keep history sampling entirely behind the original zero-feedback gate.
    if (!(feedbackCeiling <= 0.0))
    {
        const float2 frameSize = float2(BUFFER_WIDTH, BUFFER_HEIGHT);
        const float2 texelPosition = previousUV * frameSize - 0.5;
        const float2 lowerTexel = (floor(texelPosition) + 0.5) / frameSize;
        const float2 texelStep = ReShade::PixelSize;
        const float2 uv00 = EFX_ClampUV(lowerTexel);
        const float2 uv10 = EFX_ClampUV(lowerTexel + float2(texelStep.x, 0.0));
        const float2 uv01 = EFX_ClampUV(lowerTexel + float2(0.0, texelStep.y));
        const float2 uv11 = EFX_ClampUV(lowerTexel + texelStep);

        const float4 history00 = tex2Dlod(EFX_SSGI_HistoryPoint, float4(uv00, 0.0, 0.0));
        const float4 history10 = tex2Dlod(EFX_SSGI_HistoryPoint, float4(uv10, 0.0, 0.0));
        const float4 history01 = tex2Dlod(EFX_SSGI_HistoryPoint, float4(uv01, 0.0, 0.0));
        const float4 history11 = tex2Dlod(EFX_SSGI_HistoryPoint, float4(uv11, 0.0, 0.0));

        const float expectedTag = EFX_FrameTag(EFX_PreviousFrameIndex(EFX_SSGI_FrameCount));
        const float4 tapTags = float4(history00.a, history10.a, history01.a, history11.a);
        const float4 validTags = float4(
            abs(tapTags.x - expectedTag) < 0.25 ? 1.0 : 0.0,
            abs(tapTags.y - expectedTag) < 0.25 ? 1.0 : 0.0,
            abs(tapTags.z - expectedTag) < 0.25 ? 1.0 : 0.0,
            abs(tapTags.w - expectedTag) < 0.25 ? 1.0 : 0.0);
        const float4 weights = previousDepthWeights * validTags;
        const float support = dot(weights, float4(1.0, 1.0, 1.0, 1.0));

        // A failed support test leaves the initialized no-feedback result.
        if (support >= EFX_RT_TEMPORAL_MIN_SUPPORT)
        {
            float3 history = (history00.rgb * weights.x + history10.rgb * weights.y
                            + history01.rgb * weights.z + history11.rgb * weights.w)
                            / max(support, EFX_EPSILON);

            // Optional sharpening reuses the four taps already resident.
            const float historySharpening = saturate(EFX_SSGI_CatmullRomHistory);
            if (historySharpening > 0.0
                && all(validTags > 0.5)
                && all(previousDepthWeights > 0.0))
            {
                const float3 cornerAverage = (history00.rgb + history10.rgb
                                            + history01.rgb + history11.rgb) * 0.25;
                history += historySharpening * (history - cornerAverage);
            }

            float feedback = feedbackCeiling * saturate(support);
            if (EFX_SSGI_AdaptiveFeedback > 0.0)
            {
                const float divergence = max(abs(history.r - currentRadiance.r),
                    max(abs(history.g - currentRadiance.g), abs(history.b - currentRadiance.b)));
                feedback *= lerp(EFX_RT_TEMPORAL_ADAPT_DROP, 1.0,
                    saturate(1.0 - divergence * EFX_RT_TEMPORAL_ADAPT_GAIN
                             * EFX_SSGI_AdaptiveFeedback));
            }

            const float linearFeedback = saturate(feedback);
            const float easedFeedback = lerp(
                linearFeedback, smoothstep(0.0, 0.70, linearFeedback),
                saturate(EFX_SSGI_GatherSmoothness));
            result = float4(history, min(easedFeedback, 0.95));
        }
    }
    return result;
}

// Optional depth-aware gather-radiance reconstruction. The shared scene
// pyramid is HDR-conditioned by SSGI_SceneCopy, so filtered samples remain
// in the same radiance domain as the full-resolution source. Confidence fades
// suppress sky mixing and strong depth discontinuities. At zero smoothness
// the original source is returned without an additional fetch.
float3 EFX_SSGI_SmoothGatherRadiance(float3 fullResolutionColor,
                                     float2 sampleUV,
                                     float receiverDepth,
                                     float sampleDepth,
                                     float smoothness)
{
    // Single-exit form with an explicit [branch]: the previous conditional
    // return (fetch and return lerp inside the if, fall-through return after)
    // lowers to flatten semantics under fxc, which evaluates the mip fetch
    // speculatively and merges the two return paths into a potentially
    // uninitialized value (warning X4000). The branch keeps the fetch off the
    // zero-smoothness path - implementing the documented no-extra-fetch
    // contract - and the pre-initialized result gives every path a defined
    // value.
    float3 result = fullResolutionColor;
    const float strength = saturate(smoothness);
    [branch] if (strength > 0.0)
    {
        const float skyConfidence = saturate(
            (EFX_RT_SKY_Z - max(receiverDepth, sampleDepth)) * 12.5);
        const float depthConfidence = saturate(
            1.0 - abs(receiverDepth - sampleDepth) * 16.0);
        const float filterWeight = strength * skyConfidence * depthConfidence;
        const float mipLevel = 2.0 * strength;
        const float3 mipRadiance = tex2Dlod(
            EFX_RT_SceneMipsLinear, float4(sampleUV, 0.0, mipLevel)).rgb;
        result = lerp(fullResolutionColor, mipRadiance, filterWeight);
    }
    return result;
}

// Optional diffuse transfer shared by the six deterministic gather
// implementations. It samples the scene-color mip pyramid written by
// SSGISceneCopy; no ray march, hardware RT query or RT enable is required.
// Depth/sky confidence prevents broad mips from blending across discontinuities.
// Zero bounce returns before the additional texture fetch.
float3 EFX_SSGI_ApplyDiffuseBounce(float3 radiance,
                                  float2 sampleUV,
                                  float2 receiverUV,
                                  float receiverDepth,
                                  float sampleDepth,
                                  float bounce)
{
    // Single-exit form with an explicit [branch] for the same reason as
    // EFX_SSGI_SmoothGatherRadiance above: the conditional return lowers to a
    // speculative flatten of the mip fetch under fxc and merges into a
    // potentially uninitialized return value (warning X4000). The branch also
    // keeps the documented zero-bounce fast path free of the extra fetch.
    float3 result = radiance;
    const float strength = saturate(bounce / 1.5);
    [branch] if (strength > 0.0)
    {
        const float skyConfidence = saturate(
            (EFX_RT_SKY_Z - max(receiverDepth, sampleDepth)) * 12.5);
        const float depthConfidence = saturate(
            1.0 - abs(receiverDepth - sampleDepth) * 16.0);
        const float sampleScreenDist = length(sampleUV - receiverUV)
            * max(BUFFER_WIDTH, BUFFER_HEIGHT);
        const float bounceLod = clamp(
            log2(max(sampleScreenDist / 2.0, 1.0)) + 1.0 + 2.0 * strength,
            0.0, 5.0);
        const float3 broadRadiance = EFX_SSGI_ApplyColorBleed(
            tex2Dlod(EFX_RT_SceneMipsLinear, float4(sampleUV, 0.0, bounceLod)).rgb,
            EFX_SSGI_ColorBleed);
        const float bounceWeight = strength * skyConfidence * depthConfidence;
        result = lerp(radiance, broadRadiance, bounceWeight);
    }
    return result;
}

// Estimate pass: computes the current-frame indirect estimate (deterministic
// gather or ray-traced estimator, with the temporal resolve for the Temporal
// Diffuse Rays implementation) and stores the payload into EFX_SSGI_Temporal
// (RGB = indirect radiance, A = resolved region factor). The diagnostic view
// 6 hands its intermediates through the same payload slots, and the composite
// pass renders them directly.
// ---------------------------------------------------------------------------
float4 EFX_SSGI_EstimateCore(float4 pos, float2 uv)
{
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
    const bool rtControlsNeeded = EFX_FWActive && !EFX_SSGI_OverrideRT;
    const bool frameworkFovNeeded = EFX_FWActive && EFX_SSGI_FOVSource == 0;
    const float4 EFX_FW7RT = (rtControlsNeeded || frameworkFovNeeded)
        ? EFX_Kernel_Texel(7) : 0.0.xxxx;
    const float4 EFX_FW8RT = rtControlsNeeded
        ? EFX_Kernel_Texel(8) : 0.0.xxxx;
    const EFX_RTGlobalState rtState = EFX_Kernel_RTState(EFX_SSGI_OverrideRT, EFX_FWActive, EFX_FW7RT, EFX_FW8RT, EFX_SSGI_RTRayLength, EFX_SSGI_RTJitterPattern);
    const bool rtEnableResolved = rtState.enabled;
    // Invalid hand-edited selector values degrade to camera-relative View Space.
    const int positionSpace = clamp(EFX_SSGI_PositioningSpace, 0, 3);
    // HLSL's conditional operator evaluates both operands. Use an explicit
    // uniform branch so local/fallback routes skip the Framework texel read.
    float4 EFX_FW6AS = 0.0.xxxx;
    float4 EFX_FW9AS = 0.0.xxxx;
    // Global Illumination also consumes texel 9.z as the shared color-tap
    // rejection threshold, independently of the sample-budget policy. Read
    // both texels whenever the framework route is active; the local override
    // selects only this effect's local threshold and budget controls.
    [branch] if (!EFX_SSGI_OverrideAS && EFX_FWActive)
    {
        EFX_FW6AS = EFX_Kernel_Texel(6);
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
    int debugMode = EFX_Kernel_Debug(EFX_SSGI_Debug, EFX_FWActive, (int)EFX_FW2.a);
    // Screenshot guard (the suite contract): while ReShade captures a
    // screenshot, every diagnostic view (2 and above) collapses to Normal
    // for this frame so this pass stores the real accumulation payload
    // instead of view-6 intermediates. The fetch runs only while a
    // diagnostic view is selected; with the framework inactive it is inert.
    if (debugMode >= 2 && EFX_FWActive && EFX_Kernel_Texel(9).w > 0.5)
        debugMode = 0;
    // Motion history is consumed only by active GI pixels. Resolve its
    // single fetch after the depth/contribution gate so inactive receivers do
    // not sample the Framework motion texture.
    float4 giTemporalMotion = 0.0.xxxx;
    bool giTemporalMotionAvailable = false;
    float4 giCameraMotion = 0.0.xxxx;
    bool giCameraMotionAvailable = false;
    const float giMotionThreshold = EFX_SSGI_OverrideMotion ? EFX_SSGI_MotionConfidence : -1.0;
    bool giFastTemporalActive = false;
    // No depth-dependent work or scene-color fetch is evaluated when depth is unusable.
    float4 result = 0.0.xxxx;
    if (depthState.usable)
    {
    float centerDepth = EFX_SampleDepth(uv);
    // Primary GI and SSIL have independent activation gates. The shared
    // receiver region remains live whenever either feature can contribute,
    // while the Implementation selector controls only the primary estimator.
    // Diagnostic view 6 deliberately keeps the primary estimator available.
    const bool giEstimatorActive =
        (EFX_SSGI_Intensity > 0.0 && EFX_SSGI_Strength > 0.0) || debugMode == 6;
    const bool ssilActive =
        EFX_SSGI_UseIndirectLighting && EFX_SSGI_IndirectIntensity > 0.0;
    const float giUniformActive = (giEstimatorActive || ssilActive) ? 1.0 : 0.0;
    // The shared RT contract treats depths at or beyond SKY_Z as background;
    // a cutoff at the far plane itself would admit near-far-plane sky pixels
    // as receivers.
    const float geoPresence = (centerDepth < EFX_RT_SKY_Z) ? 1.0 : 0.0;
    // Vegetation protection (the adaptive-thickness reference lineage): suppresses the GI on
    // foliage/alpha-tested surfaces (high depth-noise). 0 = bit-identical.
    float vegConf = EFX_VegetationConfidence(centerDepth, EFX_SSGI_VegetationProtection);
    const float region = EFX_Kernel_DepthGateD(centerDepth, depthState, geoPresence * giUniformActive * vegConf);
    const bool giActive = region > 0.0;
    // Spatial modes consume Framework flow independently of the temporal
    // ray implementation. Keep the two availability flags separate so a
    // deterministic gather may move without reading GI history.
    const bool giSpatialFlowNeeded = positionSpace != 0;
    const bool giTemporalFlowNeeded = giEstimatorActive && rtEnableResolved
        && (EFX_SSGI_RTImplementation == 2 || EFX_SSGI_RTImplementation == 3 || EFX_SSGI_RTImplementation == 4)
        && EFX_SSGI_HistoryWeight > 0.0;
    if (giActive && EFX_SSGI_CameraResponse > 0.0
        && (giSpatialFlowNeeded || giTemporalFlowNeeded)
        && EFX_Motion_Published(EFX_SSGI_FrameCount))
    {
        giCameraMotion = EFX_Motion_Sample(uv);
        giCameraMotionAvailable = true;
        if (giTemporalFlowNeeded)
        {
            giTemporalMotion = giCameraMotion;
            giTemporalMotionAvailable = true;
        }
    }
    giFastTemporalActive =
        EFX_SSGI_RTImplementation == 2 && giTemporalMotionAvailable
        && EFX_Motion_IsValid(giTemporalMotion)
        && EFX_Motion_Confidence(giTemporalMotion) >= giMotionThreshold;
    float3 indirect = 0.0.xxx;
    // Shared by the primary RT estimator and the later optional SSIL stage.
    // Keep this in the enclosing active-pixel scope so deterministic gathers,
    // every ray-traced implementation and SSIL all compile with one resolved
    // receiver-light adaptation factor.
    float giLightingAdaptation = 1.0;
    // Set inside the estimator branches; the temporal resolves run after the
    // complete current-frame field (primary + gains + SSIL) has been assembled.
    bool rtBlendCandidate = false;
    bool gatherBlendCandidate = false;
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
    if (giActive)
    {

        // The backbuffer sample rides inside the active gate so inactive
        // pixels (Intensity 0 without debug 6, sky far plane, out-of-range
        // depth) skip the fetch entirely — one backbuffer fetch saved per
        // inactive pixel (bit-identical on the active path: src is referenced
        // only inside this branch, at the BrightnessAdaptive scaling and the
        // deterministic gather's centerLuma).
        // The fetch is needed by the lighting adaptation, the deterministic
        // gather's center luma and the brightness-adaptive budget; the
        // ray-traced path skips it while all three are off.
        float4 src = 0.0.xxxx;
        [branch] if (EFX_SSGI_GatherLightingAdaptation > 0.0
            || EFX_SSGI_BrightnessAdaptive > 0.0 || !rtEnableResolved)
            src = EFX_SampleColor(uv);
        // Receiver-scene adaptation: applied before the temporal resolve so the
        // history and the displayed estimate contain the same
        // luminance-conditioned signal. This optional response does not alter
        // depth or sample selection.
        if (EFX_SSGI_GatherLightingAdaptation > 0.0)
        {
            const float receiverSceneLuma = saturate(EFX_Luma(max(src.rgb, 0.0)));
            const float sceneLightResponse = lerp(
                0.35, 1.0, smoothstep(0.015, 0.65, receiverSceneLuma));
            giLightingAdaptation = lerp(
                1.0, sceneLightResponse,
                saturate(EFX_SSGI_GatherLightingAdaptation));
        }
        // Temporal gather state is computed once before the sample footprint is
        // built, then reused by the post-gather radiance resolve.
        float2 gatherHistoryPreviousUV = uv;
        float4 gatherHistoryDepthWeights = 0.0.xxxx;
        float gatherHistoryFeedbackCeiling = 0.0;
        float gatherHistoryValid = 0.0;
        // ---------------------------------------------------------------
        // Shared per-pixel geometry is reused by the RT estimator, the
        // deterministic gather, and the SSIL stage. The same axial depth
        // taps, camera projection, receiver normal, indoor/outdoor factor,
        // and complexity signal keep each estimator on consistent inputs
        // without repeating the neighborhood analysis.
        float2 px = ReShade::PixelSize;
        // Aspect-correct view-space camera model (Ray-Tracing FoV control).
        // The in-file clamp keeps a hand-edited preset value outside the
        // slider span from collapsing the tangent to zero (the projection
        // would divide by it); the Kernel resolvers clamp the same way.
        float giTanV, giTanH;
        EFX_SSGI_CameraTangentPair(EFX_FWActive, EFX_FW7RT.z, giTanV, giTanH);
        float3 giPosCOriginal = EFX_RT_ViewPos(uv, centerDepth, giTanV, giTanH);
        float giDl = EFX_SampleDepth(uv - float2(px.x, 0));
        float giDr = EFX_SampleDepth(uv + float2(px.x, 0));
        float giDu = EFX_SampleDepth(uv - float2(0, px.y));
        float giDd = EFX_SampleDepth(uv + float2(0, px.y));
        float3 giPosL = EFX_RT_ViewPos(uv - float2(px.x, 0), giDl, giTanV, giTanH);
        float3 giPosR = EFX_RT_ViewPos(uv + float2(px.x, 0), giDr, giTanV, giTanH);
        float3 giPosU = EFX_RT_ViewPos(uv - float2(0, px.y), giDu, giTanV, giTanH);
        float3 giPosD = EFX_RT_ViewPos(uv + float2(0, px.y), giDd, giTanV, giTanH);
        float3 giNormal = EFX_RT_NormalFromPositions(giPosCOriginal, giPosL, giPosR, giPosU, giPosD);
        float2 giSpatialUV = uv;
        if (EFX_SSGI_CameraResponse > 0.0)
        {
            const int giSpatialMode = (positionSpace == 3) ? 1
                : (positionSpace == 1) ? 3
                : positionSpace;
            const bool giSpatialMotionValid = giCameraMotionAvailable
                && EFX_Motion_IsValid(giCameraMotion)
                && EFX_Motion_Confidence(giCameraMotion) >= giMotionThreshold;
            const float giSpatialMotionConfidence = giSpatialMotionValid
                ? EFX_Motion_Confidence(giCameraMotion) : 0.0;
            const float2 giCameraOffset = EFX_Spatial_CameraMovementUV(
                giSpatialMode, uv, centerDepth, giNormal, giCameraMotion.rg,
                giSpatialMotionValid, giSpatialMotionConfidence,
                giTanV, giTanH, EFX_SSGI_CameraResponse);
            giSpatialUV = EFX_ClampUV(uv + giCameraOffset);
        }
        // The spatial ray origin moves, but receiver validation and temporal
        // history remain attached to the unshifted output pixel.
        float3 giPosC = EFX_RT_ViewPos(giSpatialUV, centerDepth, giTanV, giTanH);
        // Indoor/outdoor classifier (shared EFX_IndoorFactor): reuses the
        // four cardinal depths sampled above - zero extra fetches. The
        // derived emphases attenuate the RT/SSIL payloads and modulate the
        // gather's Depth Falloff in open areas; at IndoorOutdoor = 0 they
        // are 1.0 (bit-identical, no-op).
        float giIndoor = EFX_IndoorFactor(centerDepth, float4(giDl, giDr, giDu, giDd));
        float4 opennessState = 0.0.xxxx;
        [branch] if (EFX_SSGI_IndoorOutdoor > 0.0)
            opennessState = tex2Dlod(EFX_SSGI_EnvironmentStatePoint, float4(0.5, 0.5, 0.0, 0.0));
        const bool opennessFresh = opennessState.a > 0.5
            && abs(opennessState.g - EFX_FrameTag(EFX_SSGI_FrameCount)) < 0.25
            && abs(opennessState.b - EFX_FrameEpoch(EFX_SSGI_FrameCount)) < 0.25;
        const float giOpenness = (EFX_SSGI_IndoorOutdoor > 0.0 && opennessFresh)
            ? saturate(opennessState.r) : 0.0;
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
        // those receivers to the deterministic gather below (its own ring
        // taps still pass the gather's bilateral test, so the ring reads
        // mostly-sky radiance there, and the temporal implementations
        // resolve that gather estimate non-temporally in this narrow band -
        // the documented convergence exception).
        //
        int primaryRTWork = 0;
        if (giEstimatorActive && rtEnableResolved && centerDepth < EFX_RT_SKY_Z)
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
            // near-origin density while extending the far reach at Ultra
            // (the two-bounce secondary march below derives its own budget
            // from the same ladder at one-third the count).
            const bool rtPathMode = (EFX_SSGI_RTImplementation == 4);
            int rtRays = (quality == 0) ? 1 : ((quality == 1) ? 2 : ((quality == 2) ? 4 : 8));
            // Reuse the original clamped ray-count denominator for both
            // post-loop normalizations; keep division semantics unchanged.
            const float rtRayDenominator = max((float)rtRays, 1.0);
            int rtSteps = (quality == 0) ? 8 : ((quality == 1) ? 12 : ((quality == 2) ? 16 : 24));
            rtSteps = EFX_AdaptiveSampleCount(rtSteps, min(4, rtSteps), samplingPolicyResolved, giEdgeComplexity, EFX_SSGI_FrameTimeMs, asTargetMs, asMinRatio);
            // Brightness Adaptive also scales the ray-traced step budget: bright
            // receivers (strong signal) march fewer steps, dark receivers keep
            // the full budget. 0 keeps the quality-tier step count.
            if (EFX_SSGI_BrightnessAdaptive > 0.0)
            {
                const float rtBrightScale = lerp(1.0, 1.0 - saturate(EFX_Luma(max(src.rgb, 0.0))),
                                                 saturate(EFX_SSGI_BrightnessAdaptive));
                rtSteps = max(min(4, rtSteps), 1 + (int)ceil(rtBrightScale * (float)(rtSteps - 1)));
            }
            // Reserve a second, lower-cost march only for the explicit path
            // tracer. The max-tier cost is 8 * (24 + 8) = 256 depth steps,
            // matching the existing Ultra combined-march budget.
            const int secondarySteps = max((int)((float)rtSteps / 3.0), 2);
            primaryRTWork = rtRays * (rtSteps
                + ((rtPathMode && EFX_SSGI_PathBounceStrength > 0.0) ? secondarySteps : 0));
            // Screen-radius footprint converted to a view-space reach at the
            // receiver depth, scaled by the Ray Length multiplier (the
            // documented mapping; the Radius control's gather meaning is
            // unchanged).
            // Gather Spread scales RT ray length without changing tap count or
            // Radius semantics. Its 1.0 maximum gives 1.75x reach. The dark-region
            // energy lift remains on the composite payload so this estimator input
            // does not poison temporal history.
            float rayLen = EFX_SSGI_Radius * 2.0 * giTanV * max(centerDepth, 0.05)
                * rtState.rayLength * (1.0 + 0.75 * saturate(EFX_SSGI_GatherSpread));
            // Bent-normal hemisphere centering (the shared Lighting-family
            // bent-normal bus): recenter the diffuse/glossy hemisphere on
            // the least-occluded direction behind the guidance slider. The
            // blend agreement-scales (a bent normal dipping toward the
            // tangent plane fades the guidance) so the hemisphere never
            // reorients below its own surface; a stale bus or a no-data
            // sentinel keeps the geometric hemisphere. 0 (the default)
            // skips the fetch entirely (bit-identical).
            // Bus freshness is uniform across the frame: resolve it once per
            // pixel, and only while a consumer is enabled (0 skips the fetch).
            const bool giAOBusFresh = (EFX_SSGI_BentNormalGuidance > 0.0 || EFX_SSGI_SpecularOcclusion > 0.0)
                && EFX_RT_AOBusFresh((float)EFX_SSGI_FrameCount);
            const bool giReflectionBusFresh = EFX_SSGI_CrossEffectBounce > 0.0
                && EFX_RT_ReflectionBusFresh((float)EFX_SSGI_FrameCount);
            float3 hemisphereNormal = giNormal;
            if (EFX_SSGI_BentNormalGuidance > 0.0 && giAOBusFresh)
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
            float bnSecondaryRankX, bnSecondaryOffsetX;
            float bnSecondaryRankY, bnSecondaryOffsetY;
            if (EFX_SSGI_BNStratification)
            {
                // The public Jitter Pattern selects the shared temporal phase
                // for both rank/offset pairs. The secondary pair is fetched
                // only for active two-bounce paths, keeping the other modes'
                // opt-in stratification cost unchanged.
                const float bnFramePhase = rtState.temporalJitter
                    ? EFX_RT_TemporalFramePhase(64.0) : 0.0;
                EFX_RT_BNRankOffset(pos.xy, bnFramePhase, bnRankX, bnOffsetX);
                EFX_RT_BNRankOffset(pos.xy + float2(31.0, 31.0), bnFramePhase, bnRankY, bnOffsetY);
                if (rtPathMode && EFX_SSGI_PathBounceStrength > 0.0)
                {
                    EFX_RT_BNRankOffset(pos.xy + float2(17.0, 47.0),
                        bnFramePhase, bnSecondaryRankX, bnSecondaryOffsetX);
                    EFX_RT_BNRankOffset(pos.xy + float2(47.0, 17.0),
                        bnFramePhase, bnSecondaryRankY, bnSecondaryOffsetY);
                }
                else
                {
                    bnSecondaryRankX = 0.0; bnSecondaryOffsetX = 0.0;
                    bnSecondaryRankY = 0.0; bnSecondaryOffsetY = 0.0;
                }
            }
            else
            {
                bnRankX = 0.0; bnOffsetX = 0.0; bnRankY = 0.0; bnOffsetY = 0.0;
                bnSecondaryRankX = 0.0; bnSecondaryOffsetX = 0.0;
                bnSecondaryRankY = 0.0; bnSecondaryOffsetY = 0.0;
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
                    // former cosine-hemisphere sample here rejected the
                    // physically valid toward-camera lobe and kept
                    // back-facing rays. Test the geometric hemisphere instead
                    // and fall back to the cosine direction only when the
                    // sample drops below the surface.
                    float3 viewDir = EFX_SafeNormalize(giPosC);
                    float roughProxy = saturate(EFX_SSGI_RTRoughness
                        + 0.75 * saturate(EFX_SSGI_GatherScatter)
                        * (1.0 - EFX_SSGI_RTRoughness));
                    float3 sampledNormal = EFX_RT_VNDFNormal(xi, -viewDir, hemisphereNormal, roughProxy * roughProxy);
                    float3 vndfDir = reflect(viewDir, sampledNormal);
                    rayDir = (dot(vndfDir, hemisphereNormal) > 1.0e-3) ? vndfDir
                        : EFX_RT_CosineDirection(xi, hemisphereNormal, tangent, bitangent);
                }
                else
                {
#if EFX_FAST_SAMPLING_AVAILABLE
                    if (EFX_SSGI_RTUseFAST && EFX_SSGI_GatherScatter <= 0.0 && !rtPathMode)
                    {
                        const float2 disk = EFX_FAST_UniformCircleSample(
                            pos.xy, giFastTemporalActive
                                ? EFX_RT_FASTSampleIndex((float)rtRays, (float)ray)
                                : (float)ray);
                        rayDir = EFX_FAST_CosineDirection(
                            disk, hemisphereNormal, tangent, bitangent);
                    }
                    else
#endif
                    {
                        rayDir = EFX_SSGI_ScatteredCosineDirection(
                            xi, hemisphereNormal, tangent, bitangent, EFX_SSGI_GatherScatter);
                    }
                }
                // Stride-consistent hit band from the ray's own depth travel,
                // floored so the first strides cannot miss a grazing surface
                // through a sub-texel band.
                float strideZ = abs(rayDir.z) * rayLen / (float)rtSteps;
                // Depth Bias reaches the ray-traced estimators as a widening
                // of the accepted hit band (0 keeps the stride-only band).
                float thicknessZ = max(strideZ * 1.25
                    * (1.0 + 2.0 * saturate(EFX_SSGI_GatherSoftness))
                    + EFX_SSGI_DepthBias, 1.0e-3);
                EFX_RT_MarchResult march = EFX_RT_MarchView(giPosC, rayDir, rayLen, rtSteps, thicknessZ,
                    giTanV, giTanH, 2, (quality == 0) ? 1 : 0, 1); // Two bisection steps refine the hit interval before color sampling.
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
                    const float diffuseBounceLodBias = saturate(EFX_SSGI_DiffuseBounce / 1.5)
                        * ((EFX_SSGI_RTImplementation == 3)
                            ? saturate(EFX_SSGI_RTRoughness) : 1.0);
                    float hitLod = clamp(
                        log2(max((hitScreenDist + coneLodTerm) / 2.0, 1.0))
                        + 1.5 * saturate(EFX_SSGI_GatherSmoothness)
                        + diffuseBounceLodBias, 0.0, 5.0);
                    float3 hitColor = tex2Dlod(EFX_RT_SceneMipsLinear, float4(march.uv, 0.0, hitLod)).rgb;
                    float hitDepth = 1.0;
                    float hitNormalValid = 0.0;
                    float3 hitNormal = 0.0.xxx;
                    if (EFX_SSGI_MultiBounce > 0.0
                        || EFX_SSGI_HitFormFactor > 0.0
                        || (EFX_SSGI_RTImplementation == 1 && EFX_SSGI_HitBounceStrength > 0.0)
                        || (rtPathMode && EFX_SSGI_PathBounceStrength > 0.0))
                    {
                        EFX_SSGI_ReconstructNormal(march.uv, giTanV, giTanH,
                                                   hitDepth, hitNormal, hitNormalValid);
                    }
                    if (EFX_SSGI_MultiBounce > 0.0 && hitNormalValid > 0.5)
                    {
                        float historySupport;
                        float3 previousGI = EFX_SSGI_HistoryBounceSample(
                            march.uv, hitDepth, hitNormal, positionSpace, historySupport);
                        const float previousLuma = max(EFX_Luma(previousGI), 1.0e-3);
                        const float bounceScale = EFX_SSGI_MultiBounce
                            * min(previousLuma, 4.0) / previousLuma;
                        hitColor += previousGI * bounceScale * historySupport;
                    }
                    // Independent reflection source; validate the exact hit texel.
                    if (giReflectionBusFresh)
                    {
                        const float4 reflectionHistory = tex2Dlod(
                            EFX_RT_ReflectionHistoryPoint, float4(march.uv, 0.0, 0.0));
                        if (abs(reflectionHistory.a - EFX_FrameTag(EFX_SSGI_FrameCount)) < 0.25)
                        {
                            const float3 previousReflection = max(reflectionHistory.rgb, 0.0);
                            const float reflectionLuma = max(EFX_Luma(previousReflection), 1.0e-3);
                            const float reflectionScale = EFX_SSGI_CrossEffectBounce
                                * min(reflectionLuma, 4.0) / reflectionLuma;
                            hitColor += previousReflection * reflectionScale;
                        }
                    }
                    hitColor = min(hitColor, 16.0);

                    // Linear distance falloff: near hits carry the indirect
                    // event at full strength, far hits fade (the geometric
                    // analogue of the gather's bilateral falloff).
                    float3 radiance;
                    if (EFX_SSGI_OklabDistance > 0.0)
                    {
                        // Oklab distance attenuation (the uber-RT lineage):
                        // divide the Oklab lightness channel by a distance-
                        // dependent factor for a perceptually uniform falloff.
                        // The eighth-power curve remains subtle at low
                        // settings and rises smoothly toward 30. The divisor
                        // is 1 + (coefficient - 1) * march.t, so it is neutral
                        // at control zero and grows with the hit's ray fraction.
                        float oklCoeff = 1.0 + 29.0 * pow(max(EFX_SSGI_OklabDistance, 0.0), 8.0);
                        float3 okl = EFX_RT_RGBtoOKL(hitColor);
                        okl.x /= max(1.0, oklCoeff * march.t + 1.0 - march.t);
                        radiance = EFX_RT_OKLtoRGB(okl);
                    }
                    else
                        radiance = hitColor * (1.0 - march.t);
                    // Hit Form Factor (opt-in): the geometry term between the hit
                    // surface and the receiver. A hit seen from behind, or one
                    // behind the receiver's own surface plane, contributes nothing.
                    // 0 keeps the distance-only falloff bit-identically (scale 1).
                    if (EFX_SSGI_HitFormFactor > 0.0 && hitNormalValid > 0.5)
                    {
                        const float cosHit = saturate(dot(hitNormal, -rayDir));
                        const float cosRecv = saturate(dot(giNormal, rayDir));
                        const float formFactor = cosHit * cosRecv * rcp(1.0 + march.t * march.t * 4.0);
                        radiance *= lerp(1.0, formFactor / max(1.0 - march.t, 1.0e-3),
                                         saturate(EFX_SSGI_HitFormFactor));
                    }
                    radiance = EFX_SSGI_ApplyColorBleed(radiance, EFX_SSGI_ColorBleed);
                    if (EFX_SSGI_RTImplementation == 1
                        && EFX_SSGI_HitBounceStrength > 0.0
                        && hitNormalValid > 0.5)
                    {
                        const float hitScreenDepthScale = clamp(
                            hitDepth / max(centerDepth, 0.05), 0.5, 2.0);
                        const float2 bounceRadius = px * (3.0 * hitScreenDepthScale);
                        const float3 hitPos = EFX_RT_ViewPos(march.uv, hitDepth, giTanV, giTanH);
                        float3 bounceAccum = 0.0.xxx;
                        float bounceWeightSum = 0.0;
                        [unroll] for (int b = 0; b < 4; ++b)
                        {
                            const float2 bounceUV = EFX_ClampUV(
                                march.uv + EFX_SSGI_Dirs[b] * bounceRadius);
                            const float bounceDepth = EFX_SampleDepth(bounceUV);
                            if (bounceDepth > 0.0 && bounceDepth < EFX_RT_SKY_Z)
                            {
                                const float relativeDepthDelta = abs(bounceDepth - hitDepth)
                                    / max(max(bounceDepth, hitDepth), 0.02);
                                // Depth Falloff scales the neighbourhood tolerance
                                // around its 0.5 default (higher = tighter rejection).
                                const float rtFalloff = exp2((EFX_SSGI_DepthFalloff - 0.5) * 2.0);
                                const float depthTolerance = max(0.005, 0.01 + EFX_SSGI_DepthBias)
                                    * (1.0 + 2.0 * saturate(EFX_SSGI_GatherSoftness))
                                    / max(rtFalloff, 1.0e-3);
                                const float depthWeight = exp2(-relativeDepthDelta / depthTolerance);
                                const float3 bouncePos = EFX_RT_ViewPos(
                                    bounceUV, bounceDepth, giTanV, giTanH);
                                const float3 bounceDirection = EFX_SafeNormalize(bouncePos - hitPos);
                                const float baseOutgoingWeight = max(dot(hitNormal, bounceDirection), 0.0);
                                const float outgoingWeight = lerp(baseOutgoingWeight,
                                    sqrt(saturate(baseOutgoingWeight)), saturate(EFX_SSGI_GatherScatter));
                                const float distanceWeight = rcp(
                                    1.0 + length(bouncePos - hitPos) * 8.0);
                                const float bounceWeight = depthWeight
                                    * outgoingWeight * distanceWeight;
                                const float bounceScreenDist = length(bounceUV - march.uv)
                                    * max(BUFFER_WIDTH, BUFFER_HEIGHT);
                                const float bounceLod = clamp(
                                    log2(max(bounceScreenDist / 2.0, 1.0))
                                    + 1.5 * saturate(EFX_SSGI_GatherSmoothness), 0.0, 5.0);
                                const float3 bounceColor = tex2Dlod(
                                    EFX_RT_SceneMipsLinear, float4(bounceUV, 0.0, bounceLod)).rgb;
                                bounceAccum += EFX_SSGI_ApplyColorBleed(
                                    bounceColor, EFX_SSGI_ColorBleed) * bounceWeight;
                                bounceWeightSum += bounceWeight;
                            }
                        }
                        if (bounceWeightSum > EFX_EPSILON)
                            radiance += (bounceAccum / bounceWeightSum)
                                * EFX_SSGI_HitBounceStrength * (1.0 - march.t);
                    }
                    if (rtPathMode && EFX_SSGI_PathBounceStrength > 0.0
                        && hitNormalValid > 0.5)
                    {
                        const float3 hitPos = EFX_RT_ViewPos(
                            march.uv, hitDepth, giTanV, giTanH);
                        float3 secondaryTangent, secondaryBitangent;

                        // Continue the R2 sequence from the shared jitter phase.
                        // This means Off remains frame-stable, while IGN and
                        // Blue Noise decorrelate both path segments together.
                        const float2 secondaryXi = EFX_SSGI_BNStratification
                            ? float2(
                                EFX_RT_BNSample(bnSecondaryRankX, bnSecondaryOffsetX,
                                    ray, rtRays),
                                EFX_RT_BNSample(bnSecondaryRankY, bnSecondaryOffsetY,
                                    ray, rtRays))
                            : EFX_RT_SampleXi(jitter, ray + rtRays);

                        // The same optional AO bent-normal bus that guides
                        // primary rays can guide the secondary diffuse lobe.
                        // The geometric normal remains the ray-origin offset
                        // and the fallback whenever the bus is stale or invalid.
                        float3 secondaryHemisphereNormal = hitNormal;
                        if (EFX_SSGI_BentNormalGuidance > 0.0 && giAOBusFresh)
                        {
                            bool secondaryBentValid;
                            const float3 secondaryBentDirection =
                                EFX_RT_BentNormalSample(march.uv, secondaryBentValid);
                            if (secondaryBentValid)
                            {
                                const float secondaryGuideScale =
                                    EFX_SSGI_BentNormalGuidance
                                    * saturate(dot(secondaryBentDirection, hitNormal) * 4.0);
                                secondaryHemisphereNormal = EFX_SafeNormalize(lerp(
                                    hitNormal, secondaryBentDirection,
                                    saturate(secondaryGuideScale)));
                            }
                        }

                        EFX_RT_TangentFrame(
                            secondaryHemisphereNormal,
                            secondaryTangent, secondaryBitangent);
                        const float3 secondaryDirection =
                            EFX_SSGI_ScatteredCosineDirection(
                                secondaryXi, secondaryHemisphereNormal,
                                secondaryTangent, secondaryBitangent,
                                EFX_SSGI_GatherScatter);

                        // Reuse the exact primary reach after the shared Ray
                        // Length and Gather Spread multipliers have resolved.
                        const float secondaryRayLength = rayLen * 0.65;
                        const float secondaryStrideZ = abs(secondaryDirection.z)
                            * secondaryRayLength / (float)secondarySteps;
                        const float secondaryThicknessZ = max(
                            secondaryStrideZ * 1.25
                            * (1.0 + 2.0 * saturate(EFX_SSGI_GatherSoftness))
                            + EFX_SSGI_DepthBias,
                            1.0e-3);
                        const float3 secondaryOrigin = hitPos
                            + hitNormal * max(secondaryRayLength * 0.0025, 1.0e-4);
                        const EFX_RT_MarchResult secondaryMarch = EFX_RT_MarchView(
                            secondaryOrigin, secondaryDirection, secondaryRayLength,
                            secondarySteps, secondaryThicknessZ, giTanV, giTanH,
                            2, (quality == 0) ? 1 : 0, 1);

                        float3 secondaryRadiance = 0.0.xxx;
                        if (secondaryMarch.hit && !secondaryMarch.sky)
                        {
                            const float secondaryScreenDist = length(
                                secondaryMarch.uv - march.uv)
                                * max(BUFFER_WIDTH, BUFFER_HEIGHT);
                            const float secondaryLod = clamp(
                                log2(max(secondaryScreenDist / 2.0, 1.0))
                                + 1.5 * saturate(EFX_SSGI_GatherSmoothness),
                                0.0, 5.0);
                            const float3 secondaryColor = tex2Dlod(
                                EFX_RT_SceneMipsLinear,
                                float4(secondaryMarch.uv, 0.0, secondaryLod)).rgb;
                            secondaryRadiance = EFX_SSGI_ApplyColorBleed(
                                secondaryColor, EFX_SSGI_ColorBleed)
                                * (1.0 - secondaryMarch.t);
                        }
                        else if (secondaryMarch.sky
                            && (any(EFX_SSGI_SkyColor > 0.0)
                                || any(EFX_SSGI_SkyZenithColor > 0.0)))
                        {
                            const float secondaryElevation =
                                saturate(secondaryDirection.y * 0.5 + 0.5);
                            secondaryRadiance = EFX_SSGI_ApplyColorBleed(
                                lerp(EFX_SSGI_SkyColor, EFX_SSGI_SkyZenithColor,
                                     secondaryElevation),
                                EFX_SSGI_ColorBleed) * (1.0 - secondaryMarch.t);
                        }

                        // The post-process has no material/albedo buffer.
                        // Use a bounded primary-hit colour proxy for surface
                        // reflectance so this two-segment estimate cannot
                        // multiply unbounded display radiance at each bounce.
                        const float3 pathReflectance = saturate(
                            EFX_SSGI_ApplyColorBleed(
                                hitColor, EFX_SSGI_ColorBleed));
                        const float3 secondBounce = pathReflectance
                            * secondaryRadiance * EFX_SSGI_PathBounceStrength
                            * (1.0 - march.t) * 0.65;
                        radiance += secondBounce;
                    }
                    radiance = (EFX_SSGI_ContributionLimit > 0.0)
                        ? min(radiance, max(EFX_Luma(hitColor), 0.0).xxx
                            * EFX_SSGI_ContributionLimit)
                        : radiance;
                    accum += radiance;
                    if (hitStatsNeeded) { hitCount += 1.0; hitTAccum += march.t; }
                }
                // Sky-as-ambient (the bounded-filter / uber-RT lineage): sky-escape
                // rays contribute a sky-color ambient term scaled by the
                // cosine falloff and the march distance, so outdoor scenes
                // get sky fill instead of zero indirect from sky directions.
                // The default sky color (black) produces zero contribution

                else if (march.sky
                    && (any(EFX_SSGI_SkyColor > 0.0)
                        || any(EFX_SSGI_SkyZenithColor > 0.0)))
                {
                    float skyAmbient = saturate(dot(giNormal, rayDir));
                    float skyElevation = saturate(rayDir.y * 0.5 + 0.5);
                    float3 skyRadiance = lerp(
                        EFX_SSGI_SkyColor, EFX_SSGI_SkyZenithColor, skyElevation);
                    // Sky fill is indirect radiance too: it takes the same
                    // Color Bleed as hit radiance (no contribution clamp: a
                    // sky escape has no source pixel to clamp against).
                    accum += EFX_SSGI_ApplyColorBleed(skyRadiance, EFX_SSGI_ColorBleed)
                        * skyAmbient * (1.0 - march.t);
                    if (hitStatsNeeded) { hitCount += 1.0; hitTAccum += march.t; }
                }
            }
            indirect = accum / rtRayDenominator;
            // Tier 2 wiring: bent-normal specular occlusion (the shared
            // EFX_RT_SpecularOcclusion foundation, the Horvath bent-cone
            // energy law) on the glossy indirect evidence (opt-in, applied
            // once per receiver - the visibility cone is a pixel property,
            // not a per-ray one). The bent normal comes from the shared
            // Lighting-family bus (the same source Bent Normal Guidance
            // reads); a stale bus safely keeps the unoccluded term. 0 (the
            // default) is bit-identical.
            if (EFX_SSGI_SpecularOcclusion > 0.0 && EFX_SSGI_RTImplementation == 3
                && giAOBusFresh)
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
            rtHitFraction = hitCount / rtRayDenominator;
            rtMeanHitT = hitTAccum / max(hitCount, 1.0);
            rtBlendCandidate = true;
            // Loop-external gains are applied to the current-frame estimate
            // before the temporal resolve below (never after the blend: the
            // store keeps the blended result, so a post-blend gain would sit
            // inside the history feedback loop). Receiver-scene adaptation
            // first, then indoor/outdoor RT gating, which attenuates the RT
            // estimate in open areas so the ray-traced GI emphasizes enclosed
            // spaces and fades in outdoor scenes where rays escape to sky. At
            // IndoorOutdoor = 0 rtEmphasis is 1.0 (bit-identical, no-op
            // multiply).
            indirect *= giLightingAdaptation;
            indirect *= rtEmphasis;
        }
        else if (giEstimatorActive)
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

        // The luma-to-color blend gives Color Bleed a consistent meaning
        // across all deterministic gather variants.
        float edgeAware = (EFX_SSGI_Implementation == 3 || EFX_SSGI_Implementation == 4) ? 1.0 : 0.0;
        // Depth-proportional radius: scale the screen-space radius by 1/depth
        // so the view-space gather reach is consistent at all depths (matching
        // the AO approach and giving the deterministic gather the same
        // depth-aware reach the RT path achieves through its view-space ray
        // length). The 0.02 floor prevents division by zero on the near plane.
        // Gather Spread scales deterministic gather depth radius without changing
        // sample count or the Radius control's meaning. A value of 1.0 extends the
        // footprint to 1.75x; zero preserves the base radius.
        // View Space and the Receiver-Tangent mode share the same receiver-depth scale to keep the
        // reconstructed view-space reach consistent. Screen Space omits that
        // correction so the sampling footprint remains fixed on the display.
        float depthScale = (positionSpace == 2) ? 1.0 : rcp(max(centerDepth, 0.02));
        float depthRadius = EFX_SSGI_Radius * depthScale * (1.0 + 0.75 * saturate(EFX_SSGI_GatherSpread));
        // Implementation 2 (Diffuse Color Bleed) widens the gather radius
        // slightly for a broader color-bleed reach — its distinct character

        if (EFX_SSGI_Implementation == 2) depthRadius *= 1.15;
        // Stabilize the deterministic footprint along the same receiver using
        // the previous-frame depth field. This runs before axis-depth taps,
        // emitter positions or gather sample UVs are computed, so every
        // implementation consumes one coherent, temporally eased radius.
        if (!rtEnableResolved)
        {
            const float gatherDepthGradient = max(max(abs(centerDepth - giDl),
                                                        abs(centerDepth - giDr)),
                                                    max(abs(centerDepth - giDu),
                                                        abs(centerDepth - giDd)));
            depthRadius = EFX_SSGI_TemporalGatherRadius(
                uv, centerDepth, depthRadius, positionSpace, gatherDepthGradient,
                gatherHistoryPreviousUV, gatherHistoryDepthWeights,
                gatherHistoryFeedbackCeiling, gatherHistoryValid);
        }
        // View-space normal reconstruction adds a hemisphere constraint to
        // the depth bilateral weight, suppressing samples behind the receiver
        // surface and weighting front-facing contributions more strongly.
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
            float footprintScaleX = (positionSpace == 1)
                ? EFX_CameraProjection_TangentFootprintScale(giNormal, float2(1.0, 0.0)) : 1.0;
            float footprintScaleY = (positionSpace == 1)
                ? EFX_CameraProjection_TangentFootprintScale(giNormal, float2(0.0, 1.0)) : 1.0;
            axisDepths = float4(
                EFX_SampleDepth(giSpatialUV + float2(axisRadius.x * footprintScaleX, 0.0)),
                EFX_SampleDepth(giSpatialUV - float2(axisRadius.x * footprintScaleX, 0.0)),
                EFX_SampleDepth(giSpatialUV + float2(0.0, axisRadius.y * footprintScaleY)),
                EFX_SampleDepth(giSpatialUV - float2(0.0, axisRadius.y * footprintScaleY)));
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
            // Threshold act as light emitters and contribute their scene-mip
            // outgoing radiance (the prefiltered color, not multiplied by
            // luminance again; see the emission below), scaled by the soft
            // bilateral depth weight and a radial falloff across the disc;
            // the estimate is the plain mean over the taps, so non-emitter
            // taps contribute exactly zero instead of re-normalizing the
            // result.
            // A deterministic 12-direction ring uses golden-ratio radial
            // placement. Receiver normals and bilateral depth weights shape
            // valid emitter taps; region gating is applied before accumulation.
            // Optional Hit Bounce adds a secondary neighborhood contribution.
            // Gather Temporal Jitter advances the ring phase every frame on this
        // implementation too (0 keeps the frame-static IGN ring).
        float ringJitter = EFX_RT_IGN(pos.xy);
        if (EFX_SSGI_GatherJitter > 0.0)
            ringJitter = frac(ringJitter + (float)((uint)EFX_SSGI_FrameCount % 64u) * 0.61803398875
                              * saturate(EFX_SSGI_GatherJitter));
            [loop] for (int i = 0; i < count; ++i)
            {
                // Golden-ratio radial distribution over the disc, kept off
                // the receiver texel (radial in [0.15, 1)).
                float radial = 0.15 + 0.85 * frac(ringJitter + (float)i * 0.6180339887);
                float emitterFootprint = (positionSpace == 1)
                    ? EFX_CameraProjection_TangentFootprintScale(giNormal, EFX_SSGI_Dirs[i]) : 1.0;
                float2 emitterUV = EFX_ClampUV(
                    giSpatialUV + EFX_SSGI_Dirs[i] * (depthRadius * radial * emitterFootprint));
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
                // Limit softness to nearby depth variations. Once the
                // depth gap reaches the local-edge range, the original
                // falloff is restored so sky/geometry boundaries stay rejected.
                float localDepthSoftness = saturate(EFX_SSGI_GatherSoftness)
                    * (1.0 - smoothstep(0.03, 0.15, depthDifference));
                float depthWeight = exp2(-depthDifference * depthFalloff
                    * lerp(1.0, 0.25, localDepthSoftness));
                // Reject negligible bilateral weights before sampling color (the
                // shared early-rejection policy), expressed as a positive if-guard
                // instead of a dynamic continue: the suite's loop-shape discipline
                // avoids runtime-guarded continue/break even inside [loop] bodies (the
                // AO gather's early-reject and every march form the same shape; some
                // drivers reject dynamic continues at runtime even when the offline
                // compile passes). Bit-identical: the guarded body is the same code.
                if (neighborDepth < EFX_RT_SKY_Z && depthWeight >= depthRejectResolved)
                {
                    // The source gate uses the full-resolution texel so small bright
                    // emitters are not averaged below threshold before classification.
                    // Accepted radiance is softened afterward by the shared, depth-safe
                    // scene-mip diffusion helper.
                    // Evaluate the source gate and primary emitted radiance
                    // from the full-resolution backbuffer. The half-resolution
                    // color pyramid can average small bright sources below the
                    // threshold before the emitter gather ever sees them.
                    float3 neighbor = EFX_SSGI_ApplyHDRSourceCurve(EFX_SampleColor(emitterUV).rgb);
                    float neighborLuma = EFX_Luma(neighbor);
                    float3 filteredNeighbor = EFX_SSGI_SmoothGatherRadiance(
                        neighbor, emitterUV, centerDepth, neighborDepth,
                        EFX_SSGI_GatherSmoothness);
                    // Gather-confidence diagnostics (view 6): the depth weights
                    // that actually applied, over accepted taps (the shared
                    // green-channel readout semantics). Uniform-coherent gate:
                    // non-diagnostic frames skip the bookkeeping (the consumer
                    // ternary only reads it under view 6).
                    if (debugMode == 6)
                    {
                    diagnosticWeightSum += depthWeight;
                    diagnosticTaps += 1;
                    }
                    // The emitter gate: only neighbors brighter than the
                    // threshold radiate. An arithmetic select keeps the loop
                    // branch-free per tap.
                    float emitterGate = EFX_SSGI_SoftSourceWeight(
                        neighborLuma, EFX_SSGI_EmitterThreshold, EFX_SSGI_SoftKnee);
                    const float scatterSourceGate = saturate(
                        neighborLuma / max(EFX_SSGI_EmitterThreshold, 1.0e-3));
                    emitterGate = lerp(
                        emitterGate, scatterSourceGate, saturate(EFX_SSGI_GatherScatter));
                    // Radial falloff remains inside the existing sampling disc;
                    // spread reshapes attenuation without moving the emitter taps.
                    float radialFalloff = pow(
                        max(1.0 - smoothstep(0.0, 1.0, radial), 0.0),
                        lerp(1.0, 0.55, saturate(EFX_SSGI_GatherSpread)));
                    // Keep a small grazing-angle floor: visible source pixels
                    // often lie nearly tangent to the receiver in reconstructed
                    // view space, and a hard cosine cutoff discarded most emitters.
                    float emitterHemisphere = lerp(
                        0.20, 1.0, sqrt(saturate(giEmitterNDotD)));
                    emitterHemisphere = lerp(
                        emitterHemisphere, 1.0, 0.35 * saturate(EFX_SSGI_GatherScatter));
                    float attenuation = depthWeight * radialFalloff * emitterGate * emitterHemisphere;

                    // Scene-mip radiance is already the source's prefiltered
                    // outgoing light. Do not multiply it by luminance again:
                    // color*luma squared source brightness and suppressed normal emitters.
                    float3 radiance = EFX_SSGI_ApplyColorBleed(
                        filteredNeighbor, EFX_SSGI_ColorBleed) * 1.5;
                    // Emitter source calibration is applied before Diffuse
                    // Gain; Diffuse Gain is applied once to the completed
                    // indirect field so all GI estimators share one multiplier.
                    radiance = EFX_SSGI_ApplyDiffuseBounce(
                        radiance, emitterUV, uv, centerDepth, neighborDepth,
                        EFX_SSGI_DiffuseBounce);
                    // The contribution cap bounds primary and secondary source
                    // energy when the user opts into it.
                    radiance = (EFX_SSGI_ContributionLimit > 0.0)
                        ? min(radiance, max(neighborLuma, 0.0).xxx * EFX_SSGI_ContributionLimit)
                        : radiance;
                    accum += radiance * attenuation;
                    weightSum += attenuation;
                }
            }
            // Normalize accepted emitter taps, then retain their fractional
            // angular coverage. Sparse sources are not divided by every
            // non-emitting tap; isolated emitters still fade with coverage.
            const float emitterCoverage = saturate(
                weightSum / max((float)count * 0.35, 1.0));
            indirect = (accum / max(weightSum, EFX_EPSILON)) * emitterCoverage;
        }
        else
        {
        float centerLuma = EFX_Luma(EFX_SSGI_ApplyHDRSourceCurve(src.rgb));
        // Opt-in per-frame gather rotation: an interleaved-gradient per-pixel
        // phase advanced by the golden ratio each frame rotates the outer
        // taps (the cardinal taps keep their cached axial depths), and the
        // motion-validated history accumulates the rotated rings into a
        // supersampled gather. A shared rotation keeps antipodal pairs equal.
        float2 gatherJitterCS = float2(1.0, 0.0);
        [branch] if (EFX_SSGI_GatherJitter > 0.0)
        {
            float jitterPhase = frac(EFX_RT_IGN(pos.xy)
                + (float)((uint)EFX_SSGI_FrameCount % 64u) * 0.61803398875);
            float jitterAngle = jitterPhase * 6.28318530718 * saturate(EFX_SSGI_GatherJitter);
            gatherJitterCS = float2(cos(jitterAngle), sin(jitterAngle));
        }
        [loop] for (int i = 0; i < count; ++i)
        {
            float extendedSample = useExtendedRadius * step(4.0, (float)i);
            float scale = lerp(1.0, 1.75, extendedSample);
            if (multiScaleMode > 0.5)
                scale = (i < 4) ? 0.75 : ((i < 8) ? 1.65 : 2.5);
            float2 gatherDir = EFX_SSGI_Dirs[i];
            if (i >= 4)
                gatherDir = float2(gatherDir.x * gatherJitterCS.x - gatherDir.y * gatherJitterCS.y,
                                   gatherDir.x * gatherJitterCS.y + gatherDir.y * gatherJitterCS.x);
            float sampleFootprint = (positionSpace == 1)
                ? EFX_CameraProjection_TangentFootprintScale(giNormal, gatherDir) : 1.0;
            float2 sampleUV = EFX_ClampUV(
                giSpatialUV + gatherDir * depthRadius * scale * sampleFootprint);
            float neighborDepth = (i < 4) ? EFX_AxisDepthAt(axisDepths, i) : EFX_SampleDepth(sampleUV);
            // View-space hemisphere projection (the HBAO/GTAO lineage):
            // weight by the cosine of the angle between the receiver normal
            // and the direction to the sample, so samples above the surface
            // contribute more than grazing-angle samples. Plus a view-space
            // distance falloff (the geometric analogue of the SSIL reference’s
            // 1 - step/16 form).
            float3 giSamplePos = EFX_RT_ViewPos(sampleUV, neighborDepth, giTanV, giTanH);
            float3 giToSample = giSamplePos - giPosC;
            // Share the vector-length dot product between normalization and
            // distance falloff. This preserves EFX_SafeNormalize's exact
            // epsilon floor while avoiding a second identical dot reduction
            // in every accepted gather tap.
            const float giDistanceSq = dot(giToSample, giToSample);
            const float3 giSampleDirection = giToSample
                * rsqrt(max(giDistanceSq, EFX_EPSILON));
            const float giDistance = sqrt(giDistanceSq);
            float giNDotD = max(0.0, dot(giNormal, giSampleDirection));
            // A power-shaped inverse-distance kernel yields a stronger,
            // continuous spread response without moving the sample positions.
            const float baseDistanceFalloff = rcp(1.0 + giDistance * 8.0);
            float giDistFalloff = pow(abs(max(baseDistanceFalloff, 1.0e-4)), 
                lerp(1.0, 0.35, saturate(EFX_SSGI_GatherSpread)));
            // Depth bias: a tolerance subtracted from the depth difference so
            // curved or rough surfaces do not over-reject their own bleeding

            float depthDifference = max(abs(neighborDepth - centerDepth) - EFX_SSGI_DepthBias, 0.0);
            // Indoor/outdoor Depth Bias adaptation: extra rejection tolerance
            // outdoors (vast depth ranges self-occlude less). At IndoorOutdoor
            // = 0 the extra is 0 (bit-identical).
            depthDifference = max(depthDifference - (1.0 - giIndoor) * 0.008 * EFX_SSGI_IndoorOutdoor, 0.0);
            // Limit softness to nearby depth variations. Once the
            // depth gap reaches the local-edge range, the original
            // falloff is restored so sky/geometry boundaries stay rejected.
            float localDepthSoftness = saturate(EFX_SSGI_GatherSoftness)
                * (1.0 - smoothstep(0.03, 0.15, depthDifference));
            float depthWeight = exp2(-depthDifference * depthFalloff
                * lerp(1.0, 0.25, localDepthSoftness));
            // Reject negligible bilateral weights before sampling color. This saves a
            // color read at disocclusions/depth edges with negligible lost contribution,
            // expressed as a positive if-guard instead of a dynamic continue: the
            // suite's loop-shape discipline avoids runtime-guarded continue/break
            // even inside [loop] bodies (the AO gather's early-reject and every
            // march form the same shape; some drivers reject dynamic continues at
            // runtime even when the offline compile passes). Bit-identical: the
            // guarded body is the same code.
            if (neighborDepth < EFX_RT_SKY_Z && depthWeight >= depthRejectResolved)
            {
                // The shared scene pyramid starts at half resolution: even
                // its LOD 0 texels already average neighboring full-resolution
                // pixels. A depth test on this tap cannot undo a sky/geometry
                // mixture baked into that base texel, which caused the dark
                // ring artifacts in every regular gather implementation.
                // Keep full-resolution primary taps for accurate depth gating:
                // the scene pyramid starts at half resolution, so a depth test
                // cannot undo a sky/geometry mixture already baked into LOD 0.
                // After tap acceptance, Gather Smoothness optionally blends the
                // sample toward depth/sky-aware higher mips; at zero it adds no
                // texture read. The pyramid also serves emitter bounce and RT hits.
                float3 neighbor = EFX_SSGI_ApplyHDRSourceCurve(EFX_SampleColor(sampleUV).rgb);
                neighbor = EFX_SSGI_SmoothGatherRadiance(
                    neighbor, sampleUV, centerDepth, neighborDepth,
                    EFX_SSGI_GatherSmoothness);
                float neighborLuma = EFX_Luma(neighbor);
                float lumaDifference = abs(neighborLuma - centerLuma);
                float lumaEdgeWeight = rcp(1.0 + lumaDifference * EFX_SSGI_EdgeProtection);
                // Power shaping gives Scatter a wide response range while the
                // separate depth/sky test still controls geometric eligibility.
                lumaEdgeWeight = pow(abs(max(lumaEdgeWeight, 1.0e-4)), 
                    lerp(1.0, 0.20, saturate(EFX_SSGI_GatherScatter)));
                // Gather-confidence diagnostics (view 6): the weights that actually
                // applied, accumulated over accepted taps only (uniform-coherent
                // gate as above).
                if (debugMode == 6)
                {
                diagnosticWeightSum += depthWeight;
                diagnosticEdgeSum += lumaEdgeWeight;
                diagnosticTaps += 1;
                }
                // Radius-band weighting keeps the ring's vanishing first
                // moment: antipodal pairs share a band, so no pair member is
                // favoured (an index-based decay would bias every pixel toward
                // the +x/+y directions). The band factors preserve the mean
                // weight each radius band carried before.
                float bandWeight = (multiScaleMode > 0.5)
                    ? ((i < 4) ? 1.0 : (i < 8) ? 0.776 : 0.634)
                    : (extendedSample > 0.5 ? 0.705 : 1.0);
                float weight = depthWeight * giNDotD * giDistFalloff * bandWeight;
                // The edge-aware implementations take the full luma-edge
                // weight; the other neighborhood gathers take half of it
                // (documented in the Edge Protection tooltip).
                weight *= lerp(1.0, lumaEdgeWeight, max(edgeAware, 0.5));
                // Gather absolute neighbor radiance with luminance weighting.
                // This permits color bleed between similarly bright surfaces
                // while naturally limiting contributions from dark neighbors.
                // Color Bleed blends from achromatic luminance to full chroma.
                float3 radiance = EFX_SSGI_ApplyColorBleed(
                    neighbor, EFX_SSGI_ColorBleed);
                // Deterministic gather diffusion: blend each accepted sample
                // toward a broad, depth-safe mip neighborhood. This is a
                // screen-space color filter, not a ray-traced operation.
                radiance = EFX_SSGI_ApplyDiffuseBounce(
                    radiance, sampleUV, uv, centerDepth, neighborDepth,
                    EFX_SSGI_DiffuseBounce);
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
        // Apply receiver-scene adaptation before temporal storage so history
        // and the displayed gather contain the same luminance-conditioned signal.
        // This optional response does not alter depth or sample selection.
        // Receiver-scene adaptation (resolved once before the estimator
        // branches so the ray-traced estimate and the SSIL term see the same
        // luminance-conditioned scale).
        indirect *= giLightingAdaptation;
        gatherBlendCandidate = true;
        }
    // Screen-Space Indirect Lighting (the SSIL lineage): a hemisphere ray
    // march that estimates one-bounce indirect light by tracing cosine-
    // distributed rays from the receiver and gathering the first-hit color.
    // It shares receiver geometry with primary GI when both are enabled, but
    // its independent gate also runs with the primary estimator disabled.
    // Neutral bypass (uniform-coherent): the SSIL contribution is multiplied
    // by EFX_SSGI_IndirectIntensity at the accumulation below, so at 0 the
    // entire 4-16 ray x 6-20 step march is dead work (the tooltip's "0 = no
    // indirect lighting"). The != 0.0 form skips only the exactly-zero
    // magnitude, so any nonzero preset value keeps the march. The march's
    // accumulator is a sum of nonnegative products for real (non-negative)
    // backbuffer content, so the skipped add is exactly +0.0 and the payload
    // (and the diagnostic's readout of it) is bit-identical.
    // The deterministic gather runs whenever the receiver region is live
    // (Screen-Space Indirect Lighting keeps it alive for its shared ring), so
    // an inactive primary estimator must not leak its radiance into the
    // payload: zero it before the SSIL term is added. Debug view 6 keeps it.
    if (!giEstimatorActive && debugMode != 6)
        indirect = 0.0.xxx;
    if (ssilActive)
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
        // Quality-scaled requested ray and step counts. Both axes are strictly
        // monotonic across the ladder (rays 4/8/12/16, steps 6/10/14/20), so
        // every quality tier increases both the angular resolution and the
        // radial fidelity. The combined march budget below caps the ray
        // count after the primary RT march is paid for: without primary RT
        // the tiers resolve to 4/6/9/12 rays (steps unchanged); the primary
        // RT's share of the budget can starve SSIL further (down to none).
        int ssilRays = (quality == 0) ? 4 : ((quality == 1) ? 8 : ((quality == 2) ? 12 : 16));
        int ssilSteps = (quality == 0) ? 6 : ((quality == 1) ? 10 : ((quality == 2) ? 14 : 20));
        // SSIL density is rounded to a whole-ray count before adaptive
        // step and residual-work clamps; 1.0 preserves the quality ladder.
        ssilRays = (int)floor((float)ssilRays
            * max(EFX_SSGI_IndirectSampleDensity, 0.0) + 0.5);
        // The SSIL step budget follows the shared adaptive-sampling policy
        // (the Sampling Policy contract's "estimator's step budget"; the ray
        // count follows the Quality ladder like the RT estimator's).
        ssilSteps = EFX_AdaptiveSampleCount(ssilSteps, min(4, ssilSteps), samplingPolicyResolved, giEdgeComplexity, EFX_SSGI_FrameTimeMs, asTargetMs, asMinRatio);
        const int combinedMarchBudget = (quality == 0) ? 32
            : ((quality == 1) ? 64 : ((quality == 2) ? 128 : 256));
        const int remainingMarchBudget = max(
            combinedMarchBudget - primaryRTWork, 0);
        // The combined cap keeps the per-pixel march work (primary RT + SSIL)
        // bounded per tier: 32/64/128/256 samples. SSIL may be fully starved
        // when primary RT consumes the tier budget; no one-ray minimum is
        // forced that would exceed the combined cap.
        // The remaining budget is nonnegative and the step count is at
        // least one. Float division followed by int conversion therefore has
        // the same positive-domain truncation as integer division, while
        // avoiding FXC's X3556 signed-integer-division warning.
        ssilRays = min(ssilRays,
            (int)((float)remainingMarchBudget / (float)max(ssilSteps, 1)));
        // View-space ray length from the Indirect Radius control.
        // Gather Spread scales SSIL ray length without changing ray/step counts.
        // A value of 1.0 gives 1.75x reach; zero preserves Indirect Radius.
        float ssilRayLen = max(EFX_SSGI_IndirectRadius, 0.001) * 2.0
            * giTanV * max(centerDepth, 0.05) * rtState.rayLength
            * (1.0 + 0.75 * saturate(EFX_SSGI_GatherSpread));
        float ssilThicknessZ = max(ssilRayLen / (float)ssilSteps * 1.25
            * (1.0 + 2.0 * saturate(EFX_SSGI_GatherSoftness))
            * max(EFX_SSGI_IndirectThickness, 0.0), 1.0e-3);
        float3 ssilAccum = 0.0;
        float ssilHitCount = 0.0;
        [loop] for (int r = 0; r < ssilRays; ++r)
        {
            float2 xi = EFX_RT_SampleXi(ssilJitter, r);
            float3 rayDir = EFX_SSGI_ScatteredCosineDirection(
                xi, giNormal, ssilTangent, ssilBitangent, EFX_SSGI_GatherScatter);
            EFX_RT_MarchResult march = EFX_RT_MarchView(giPosC, rayDir, ssilRayLen, ssilSteps, ssilThicknessZ,
                giTanV, giTanH, 2, 0, 1); // Two bisection steps refine the hit interval before color sampling.
            if (march.hit && !march.sky)
            {
                float ssilHitScreenDist = length(march.uv - giSpatialUV) * max(BUFFER_WIDTH, BUFFER_HEIGHT);
                float ssilHitLod = clamp(
                    log2(max(ssilHitScreenDist / 2.0, 1.0))
                    + 1.5 * saturate(EFX_SSGI_GatherSmoothness), 0.0, 5.0);
                float3 hitColor = tex2Dlod(EFX_RT_SceneMipsLinear, float4(march.uv, 0.0, ssilHitLod)).rgb;
                // Distance attenuation (the SSIL lineage's smoothstep falloff):
                // near hits contribute full strength, far hits fade through a
                // smoothstep rather than a linear ramp - the smoothstep holds
                // full strength longer through the near field (where the bounce
                // light is most accurate) and rolls off more gently into the far
                // field, matching the lineage's `1 - smoothstep(0, 1, step/16)`.
                float attenuationBase = max(1.0 - smoothstep(0.0, 1.0, march.t), 1.0e-4);
                float attenuation = pow(attenuationBase,
                    max(EFX_SSGI_IndirectFalloff, 0.0));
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
                if (quality >= 1 && EFX_SSGI_IndirectNormalInfluence > 0.0)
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
                normalWeight = lerp(1.0, normalWeight,
                    saturate(EFX_SSGI_IndirectNormalInfluence));
                // Restore main-branch SSIL response: weight first-hit radiance
                // by hit luminance, then blend from achromatic luminance to color.
                // Reuse hitLuma for the optional contribution clamp.
                float hitLuma = EFX_Luma(hitColor);
                float3 radiance = hitColor * hitLuma * attenuation * normalWeight;
                radiance = (EFX_SSGI_ContributionLimit > 0.0)
                    ? min(radiance, max(hitLuma, 0.0).xxx
                        * EFX_SSGI_ContributionLimit)
                    : radiance;
                float3 indirectColor = lerp(hitLuma.xxx, radiance, saturate(EFX_SSGI_IndirectColorBleed));
                ssilAccum += indirectColor;
                ssilHitCount += 1.0;
            }
        }
        // The SSIL term joins the current-frame field before the temporal
        // resolve, so the history carries primary + SSIL at the ratio the
        // controls define (an additive term introduced after the blend would
        // be integrated by the stored history to 1 / (1 - History Weight)
        // times its value).
        if (ssilHitCount > 0.0)
            indirect += (ssilAccum / ssilHitCount) * EFX_SSGI_IndirectIntensity
                * ssilEmphasis * giLightingAdaptation;
    }
    // Shared gain covers deterministic and ray-traced primary GI plus SSIL.
    indirect *= EFX_SSGI_DiffuseGain;

    // Temporal resolves run on the complete current-frame field (primary
    // estimate, receiver-scene adaptation, RT emphasis, SSIL and the shared
    // gain) and the store keeps the blended result verbatim, so no loop-
    // external term is re-amplified or integrated by the stored history.
    if (rtBlendCandidate
        && (EFX_SSGI_RTImplementation == 2 || EFX_SSGI_RTImplementation == 3 || EFX_SSGI_RTImplementation == 4))
    {
        // Temporal Diffuse Rays, Glossy VNDF Rays and Two-Bounce Path Tracing: resolve the validated history
        // through the shared motion-vector contract and blend it
        // under the History Weight. A rejected or expired history
        // (no publication, invalid vector, failed confidence,
        // out-of-bounds reprojection, stale frame tag, disocclusion)
        // degrades to the current-frame estimate - the noise floor
        // of the base estimator, never a ghost. The helper returns
        // the final feedback factor (History Weight scaled by the
        // resample support and, when enabled, the adaptive-feedback
        // and motion-decay modulations).
        // History Weight is the only input that can make previous-
        // frame data contribute. At zero, the temporal result is the
        // current estimate regardless of blend color space, so skip
        // motion sampling and history validation entirely.
        // The active-region setup already resolved publication
        // and fetched the vector once; reuse that validity here.
        if (giTemporalMotionAvailable)
        {
            float4 motion = giTemporalMotion;
            // The consumer-side confidence threshold applies only
            // while Override Motion Vectors is enabled; otherwise the
            // provider's publish-side gate governs (the -1 sentinel
            // selects the contract default inside the shared helper).
            float confidenceThreshold = EFX_SSGI_OverrideMotion ? EFX_SSGI_MotionConfidence : -1.0;
            float4 history = EFX_RT_TemporalHistory(uv, centerDepth, EFX_SSGI_HistoryPoint,
                motion, (float)EFX_SSGI_FrameCount, confidenceThreshold,
                false, false, indirect,
                // Camera Movement Response scales the temporal feedback exactly as
                // it does on the deterministic gather path (feedbackCeiling).
                min(EFX_TimeNormalizedHistoryWeight(EFX_SSGI_HistoryWeight, EFX_SSGI_FrameTimeMs) * saturate(EFX_SSGI_CameraResponse), 0.95),
                EFX_SSGI_AdaptiveFeedback, EFX_SSGI_MotionDecay, EFX_SSGI_CatmullRomHistory);
            temporalSupport = history.a;
            // Smoothness increases the response of validated history
            // without changing its motion/depth acceptance tests. Its
            // eased form reaches 1.0 for any validated weight of 0.70
            // or more, so the 0.95 ceiling (the deterministic gather's
            // limit) keeps the current estimate in the output and
            // lighting changes still reach it.
            const float historyFeedback = min(lerp(
                history.a,
                smoothstep(0.0, 0.70, history.a),
                saturate(EFX_SSGI_GatherSmoothness)), 0.95);
            // Oklab affects only a validated, nonzero history blend.
            // Saturation also keeps out-of-range preset values bounded.
            const float3 linearBlend = lerp(indirect, history.rgb, historyFeedback);
            const float oklabBlend = saturate(EFX_SSGI_OklabTemporal);
            if (oklabBlend > 0.0 && historyFeedback > 0.0)
                indirect = lerp(linearBlend,
                    EFX_OklabLerp(indirect, history.rgb, historyFeedback), oklabBlend);
            else
                indirect = linearBlend;
            // An Oklab interpolation can land marginally out of gamut;
            // indirect radiance is never negative.
            indirect = max(indirect, 0.0.xxx);
        }
    }
    if (gatherBlendCandidate && !rtEnableResolved && gatherHistoryValid > 0.5)
    {
        // Per-radiance-tap frame tags continue to reduce history support at
        // disocclusions; validated depth and motion remain the acceptance gate.
        const float4 gatherHistory = EFX_SSGI_ResolveGatherRadiance(
            gatherHistoryPreviousUV, gatherHistoryDepthWeights,
            indirect, gatherHistoryFeedbackCeiling);
        temporalSupport = gatherHistory.a;
        const float3 linearGatherBlend = lerp(
            indirect, gatherHistory.rgb, gatherHistory.a);
        const float gatherOklabBlend = saturate(EFX_SSGI_OklabTemporal);
        if (gatherOklabBlend > 0.0 && gatherHistory.a > 0.0)
            indirect = lerp(linearGatherBlend,
                EFX_OklabLerp(indirect, gatherHistory.rgb, gatherHistory.a),
                gatherOklabBlend);
        else
            indirect = linearGatherBlend;
        // An Oklab interpolation can land marginally out of gamut; indirect
        // radiance is never negative.
        indirect = max(indirect, 0.0.xxx);
    }
    }
    // Diagnostic handoff: the effect-specific view renders the estimator's
    // real intermediates through the payload slots (the composite pass
    // returns them directly); the region factor rides in alpha unchanged.
    float diagnosticTapsF = max((float)diagnosticTaps, 1.0);
    float3 payload = (debugMode == 6)
        ? (rtEnableResolved
            ? float3(saturate(EFX_Luma(indirect) * 4.0),
                     (EFX_SSGI_RTImplementation == 2 || EFX_SSGI_RTImplementation == 3 || EFX_SSGI_RTImplementation == 4) ? temporalSupport : rtHitFraction,
                     (EFX_SSGI_RTImplementation == 2 || EFX_SSGI_RTImplementation == 3 || EFX_SSGI_RTImplementation == 4) ? EFX_SSGI_HistoryWeight * temporalSupport : rtMeanHitT)
            : float3(saturate(EFX_Luma(indirect) * 4.0), diagnosticWeightSum / diagnosticTapsF, diagnosticEdgeSum / diagnosticTapsF))
        : indirect;
    result = float4(payload, region);
    }
    return result;

}


// ---------------------------------------------------------------------------
// Composite pass: reconstructs the raw layer from the stored payload
// (source + radiance x Intensity - exactly the shipped single-pass form),
// resolves the shared blending / depth / Debanding &
// Dithering contracts and routes through the shared compositor and debug
// compositor. A zero payload and zero region factor (the neutral contract)
// reconstruct the source bit-exactly in every blend mode.
// ---------------------------------------------------------------------------

// Resolve local/Framework resolution once per pass invocation. Older Framework
// publishers leave texel 8.y at zero, which is the Full-resolution fallback.
int EFX_SSGI_ResolvedResolution()
{
    const float4 fw0 = EFX_Kernel_Texel(0);
    const bool frameworkActive = EFX_Kernel_FrameworkActive(fw0, EFX_SSGI_FrameCount);
    const float4 fw8 = (frameworkActive && EFX_SSGI_Resolution == EFX_KERNEL_RESOLUTION_GLOBAL)
        ? EFX_Kernel_Texel(8) : 0.0.xxxx;
    return EFX_Kernel_Resolution(EFX_SSGI_Resolution, frameworkActive, (int)fw8.y);
}

// The guide selects the nearest visible source sample in each coarse footprint.
// G/B store that source sample's offset from the coarse pixel center in full-res
// pixel units; A stores the footprint depth range for edge-aware reconstruction.
float4 EFX_SSGI_BuildDepthGuideHalf(float4 pos, float2 uv)
{
    const float2 px = ReShade::PixelSize;
    const int2 coarseIndex = (int2)pos.xy;
    const int2 sourceBase = coarseIndex * 2;
    float minimumDepth = 1.0;
    float maximumDepth = 0.0;
    float2 representativeOffset = 0.0.xx;
    [unroll] for (int y = 0; y < 2; ++y)
    {
        [unroll] for (int x = 0; x < 2; ++x)
        {
            // Address source pixel centers by integer coordinates. This keeps
            // odd-sized backbuffers aligned with ceil-half target dimensions.
            const int2 sourcePixel = min(sourceBase + int2(x, y),
                int2(BUFFER_WIDTH - 1, BUFFER_HEIGHT - 1));
            const float2 sampleUV = (float2(sourcePixel) + 0.5) * px;
            const float depth = EFX_SampleDepth(EFX_ClampUV(sampleUV));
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

float4 EFX_SSGI_BuildDepthGuideQuarter(float4 pos, float2 uv)
{
    const float2 px = ReShade::PixelSize;
    const int2 coarseIndex = (int2)pos.xy;
    const int2 sourceBase = coarseIndex * 4;
    float minimumDepth = 1.0;
    float maximumDepth = 0.0;
    float2 representativeOffset = 0.0.xx;
    [unroll] for (int y = 0; y < 4; ++y)
    {
        [unroll] for (int x = 0; x < 4; ++x)
        {
            // The final coarse cell may be partial at odd dimensions. Clamp
            // to the last real source pixel instead of sampling outside it.
            const int2 sourcePixel = min(sourceBase + int2(x, y),
                int2(BUFFER_WIDTH - 1, BUFFER_HEIGHT - 1));
            const float2 sampleUV = (float2(sourcePixel) + 0.5) * px;
            const float depth = EFX_SampleDepth(EFX_ClampUV(sampleUV));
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

// Coarse estimator passes evaluate only one representative receiver per
// footprint. The estimate is still reconstructed to a full-resolution target
// before any persistent history or reservoir stage consumes it.
bool EFX_SSGI_EstimatorBypassed()
{
    bool bypassed = false;
    // Either feature keeps the shared estimate/reconstruction passes alive.
    // When neither is active, resolve the Framework diagnostic exemption.
    if (!((EFX_SSGI_Strength > 0.0 && EFX_SSGI_Intensity > 0.0)
        || (EFX_SSGI_UseIndirectLighting && EFX_SSGI_IndirectIntensity > 0.0)))
    {
        const float4 fw0 = EFX_Kernel_Texel(0);
        const float4 fw2 = EFX_Kernel_Texel(2);
        const bool frameworkActive = EFX_Kernel_FrameworkActive(fw0, EFX_SSGI_FrameCount);
        int debugMode = EFX_Kernel_Debug(EFX_SSGI_Debug, frameworkActive, (int)fw2.a);
        // Screenshot guard (the suite contract): while ReShade captures a
        // screenshot, every diagnostic view (2 and above) collapses to Normal
        // for this frame so this pass stores the real accumulation payload
        // instead of view-6 intermediates. The fetch runs only while a
        // diagnostic view is selected; with the framework inactive it is inert.
        if (debugMode >= 2 && frameworkActive && EFX_Kernel_Texel(9).w > 0.5)
            debugMode = 0;
        bypassed = debugMode != 6;
    }
    return bypassed;
}

void EFX_SSGI_EstimateHalfPS(float4 pos : SV_Position, float2 uv : TEXCOORD,
                             out float4 guideOut : SV_Target0,
                             out float4 estimateOut : SV_Target1)
{
    if (EFX_SSGI_EstimatorBypassed())
    {
        guideOut = float4(1.0, 0.0, 0.0, 1.0);
        estimateOut = 0.0.xxxx;
        return;
    }

    if (EFX_SSGI_ResolvedResolution() != EFX_KERNEL_RESOLUTION_HALF)
    {
        guideOut = float4(1.0, 0.0, 0.0, 1.0);
        estimateOut = 0.0.xxxx;
        return;
    }
    // Build the guide and estimate in one MRT pass. This removes a separate
    // full coarse-grid draw while retaining the guide for later full-res lift.
    guideOut = EFX_SSGI_BuildDepthGuideHalf(pos, uv);
    const float2 sampleUV = EFX_ClampUV(uv + guideOut.gb * ReShade::PixelSize);
    const float4 samplePos = float4(sampleUV / ReShade::PixelSize, pos.zw);
    estimateOut = EFX_SSGI_EstimateCore(samplePos, sampleUV);
}

void EFX_SSGI_EstimateQuarterPS(float4 pos : SV_Position, float2 uv : TEXCOORD,
                                out float4 guideOut : SV_Target0,
                                out float4 estimateOut : SV_Target1)
{
    if (EFX_SSGI_EstimatorBypassed())
    {
        guideOut = float4(1.0, 0.0, 0.0, 1.0);
        estimateOut = 0.0.xxxx;
        return;
    }

    if (EFX_SSGI_ResolvedResolution() != EFX_KERNEL_RESOLUTION_QUARTER)
    {
        guideOut = float4(1.0, 0.0, 0.0, 1.0);
        estimateOut = 0.0.xxxx;
        return;
    }
    guideOut = EFX_SSGI_BuildDepthGuideQuarter(pos, uv);
    const float2 sampleUV = EFX_ClampUV(uv + guideOut.gb * ReShade::PixelSize);
    const float4 samplePos = float4(sampleUV / ReShade::PixelSize, pos.zw);
    estimateOut = EFX_SSGI_EstimateCore(samplePos, sampleUV);
}

// Full-resolution publication. Full mode evaluates the original estimator
// unchanged; reduced modes lift the coarse RGBA payload using its matching
// representative-depth guide. The alpha/region lane is reconstructed with the
// radiance so the existing region gates and USRR eligibility remain coherent.
float4 EFX_SSGI_EstimatePS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    if (EFX_SSGI_EstimatorBypassed())
    {
        return 0.0.xxxx;
    }

    // Single dispatch of the estimator core. The previous fallback ladder
    // called EFX_SSGI_EstimateCore once per bail-out branch (three inline
    // copies of the full estimator pipeline per compiled pass); funneling
    // every bail-out into one call keeps the compiled pass to a single copy
    // while preserving the gate order, the gate inputs and the outputs
    // bit-for-bit.
    const int resolution = EFX_SSGI_ResolvedResolution();
    bool evaluateCore = (resolution == EFX_KERNEL_RESOLUTION_FULL);
    float4 reconstructed = 0.0.xxxx;
    if (!evaluateCore)
    {
        const float receiverDepth = EFX_SampleDepth(uv);
        // A valid coarse estimate can cover nearby geometry and sky in the same
        // footprint. Never lift that geometry's radiance onto a sky receiver.
        if (receiverDepth >= EFX_RT_SKY_Z)
            return 0.0.xxxx;
        if (resolution == EFX_KERNEL_RESOLUTION_HALF)
        {
            const float2 coarseTexel = rcp(float2((BUFFER_WIDTH + 1) / 2,
                                                  (BUFFER_HEIGHT + 1) / 2));
            reconstructed = EFX_BilateralUpsampleRGBA(uv, receiverDepth,
                EFX_SSGI_TemporalHalfPoint, EFX_SSGI_HalfDepthGuidePoint,
                coarseTexel, 0.02);
        }
        else
        {
            const float2 coarseTexel = rcp(float2((BUFFER_WIDTH + 3) / 4,
                                                  (BUFFER_HEIGHT + 3) / 4));
            reconstructed = EFX_BilateralUpsampleRGBA(uv, receiverDepth,
                EFX_SSGI_TemporalQuarterPoint, EFX_SSGI_QuarterDepthGuidePoint,
                coarseTexel, 0.02);
        }
        // Reevaluate only receivers whose coarse footprint had no compatible
        // depth support; this preserves thin silhouettes and disocclusions.
        evaluateCore = (reconstructed.a < 0.0);
    }
    return evaluateCore ? EFX_SSGI_EstimateCore(pos, uv) : reconstructed;
}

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
    const bool rtControlsNeeded = EFX_FWActive && !EFX_SSGI_OverrideRT;
    const float4 EFX_FW7RT = rtControlsNeeded
        ? EFX_Kernel_Texel(7) : 0.0.xxxx;
    // This pass consumes only the resolved RT enable flag; shared
    // ray length, camera FOV and jitter are resolved in the estimate pass.
    const float4 EFX_FW8RT = 0.0.xxxx;
    const EFX_RTGlobalState rtState = EFX_Kernel_RTState(EFX_SSGI_OverrideRT, EFX_FWActive, EFX_FW7RT, EFX_FW8RT, EFX_SSGI_RTRayLength, EFX_SSGI_RTJitterPattern);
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
    // Framework DD controls are needed only for the shared DD diagnostic
    // preview. Normal output already inherits the Framework's full-screen
    // pass; the local override resolves from this effect's own uniforms.
    // Texel 4 feeds the override-off shared preview AND the local override's
    // Global sampling entry (the resolver's two-hop reads the framework
    // sampling tier from texel 4.w in that combination, so zeroing it would
    // silently demote the local Global entry to the Performance tier). Texel
    // 5 is never consumed under the override (every texel-5 field routes to
    // the local controls).
    const bool ddLocalGlobalSampling = EFX_SSGI_OverrideDD && EFX_FWActive
        && clamp(EFX_SSGI_DebandSampling, 0, EFX_QUALITY_GLOBAL) == EFX_QUALITY_GLOBAL;
    const bool ddNeedsFramework = !EFX_SSGI_OverrideDD && EFX_FWActive
        && depthState.usable && debugMode >= 8 && debugMode <= 10;
    float4 EFX_FW4 = (ddNeedsFramework || ddLocalGlobalSampling)
                   ? EFX_Kernel_Texel(4) : 0.0.xxxx;
    float4 EFX_FW5 = ddNeedsFramework ? EFX_Kernel_Texel(5) : 0.0.xxxx;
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
                                                            EFX_SSGI_GrainDecorrelation, EFX_SSGI_GrainAnimationSpeed, EFX_FWActive, EFX_FW10, EFX_FW11);
    // The three diagnostic/bypass exits below use explicit [branch] guards:
    // without them fxc flattens the conditional returns, speculatively
    // evaluating the debug dispatcher (and this view's neighborhood depth
    // fetches) on the normal path and merging the paths into a potentially
    // uninitialized return value (warning X4000). All three conditions are
    // uniform-coherent, so the branches cost nothing at runtime.
    [branch] if (!depthState.usable)
        return EFX_DebugOutput(src, src, src, debugMode, float3(1.0, 0.0, 1.0), uv, EFX_FWActive,
                               depthState.layer, depthState.nearBound, depthState.farBound, depthState.cull, depthState.usable);
    // Read the estimate payload once; the effect-specific diagnostic views
    // and the normal composite path share this sample.
    float4 stored = tex2Dlod(EFX_SSGI_TemporalPoint, float4(EFX_ClampUV(uv), 0.0, 0.0));
    [branch] if (debugMode == 6)
        return float4(stored.rgb, 1.0);
    [branch] if (debugMode == 7)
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
        const float4 opennessState = tex2Dlod(
            EFX_SSGI_EnvironmentStatePoint, float4(0.5, 0.5, 0.0, 0.0));
        const bool opennessFresh = opennessState.a > 0.5
            && abs(opennessState.g - EFX_FrameTag(EFX_SSGI_FrameCount)) < 0.25
            && abs(opennessState.b - EFX_FrameEpoch(EFX_SSGI_FrameCount)) < 0.25;
        indoor *= (1.0 - (opennessFresh ? saturate(opennessState.r) : 0.0));
        float3 dbg = float3(0.0, indoor * 0.85, (1.0 - indoor) * 0.85) + src.rgb * 0.15;
        return float4(dbg, 1.0);
    }
    float3 payload = stored.rgb;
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
    // Albedo confidence reduces indirect light on textured or edge-rich
    // surfaces. Sample it only inside the active region: outside that region
    // the stored payload is zero, so the raw layer is already the source.
    float albedoConf = 1.0;
    if (EFX_SSGI_AlbedoExtraction > 0.0 && region > 0.0)
        albedoConf = lerp(1.0, EFX_AlbedoConfidence(src.rgb, uv), EFX_SSGI_AlbedoExtraction);
    // Reuse the receiver luminance for both brightness protection and
    // Gather Spread rather than recomputing it.
    const float srcLuma = EFX_Luma(src.rgb);
    // Brightness protection (the uber-RT brightness-scatter lineage): prevents
    // the GI from brightening already-bright areas, so lit surfaces don't
    // blow out when the GI is strong. Opt-in via the Brightness Protection
    // slider; 0 (the default) is bit-identical (no gate applied).
    float brightnessGate = 1.0 - saturate((srcLuma - 0.5) * 2.0 * EFX_SSGI_BrightnessProtection);
    payload *= brightnessGate;
    // Gather Spread applies a bounded, luminance-dependent boost after
    // Brightness Protection. It is strongest in dark regions, fades through
    // the dark-to-mid transition, and is neutral when Gather Spread is zero.
    float spreadBoost = 1.0 + 1.2 * saturate(EFX_SSGI_GatherSpread) * (1.0 - smoothstep(0.2, 0.6, srcLuma));
    payload *= spreadBoost;
    // Primary GI Strength/Intensity remain the primary estimator's controls.
    // When only SSIL is active, treat those parent controls as identity values
    // so they cannot suppress the independently enabled Indirect Lighting.
    const bool primaryGIEnabled =
        EFX_SSGI_Strength > 0.0 && EFX_SSGI_Intensity > 0.0;
    const float giIntensityScale = primaryGIEnabled ? EFX_SSGI_Intensity : 1.0;
    const float giStrengthScale = primaryGIEnabled ? EFX_SSGI_Strength : 1.0;
    float4 raw = float4(src.rgb + albedoConf * payload * giIntensityScale, src.a);
    // Shared compositing still supplies blend mode and user opacity. Primary
    // GI Strength/Intensity become identity factors for SSIL-only frames.
    float giPresence = saturate(EFX_Luma(payload) * giIntensityScale * 4.0);
    float effectiveOpacity, effectiveRegion, grainPresence;
    EFX_CompositeScoping(blendMode, opacity, region, giPresence,
                         effectiveOpacity, effectiveRegion, grainPresence);
    effectiveOpacity = saturate(effectiveOpacity * giStrengthScale);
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
        const bool ddPreview = (debugMode >= 8 && debugMode <= 10);
        const float ddScope = EFX_SSGI_OverrideDD ? saturate(region * giPresence) : (ddPreview ? 1.0 : 0.0);
        finalColor = EFX_Kernel_DebandDitherScoped(finalColor, uv, pos.xy, ddState, debugMode, 8, ddScope);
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
    float4 EFX_FW1 = EFX_Kernel_Texel(1); // contractually mandated (uniform trio); unused locally
    float4 EFX_FW2 = EFX_Kernel_Texel(2);
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_SSGI_FrameCount);
    // Ray Tracing resolution (the shared override contract): texel 7.x carries
    // the framework's global Enable Ray Tracing master switch. Without the
    // local override, the framework switch gates the ray-traced estimator;
    // without the framework the local Override Ray Tracing toggle applies.
    const bool rtControlsNeeded = EFX_FWActive && !EFX_SSGI_OverrideRT;
    const float4 EFX_FW7RT = rtControlsNeeded
        ? EFX_Kernel_Texel(7) : 0.0.xxxx;
    // This pass consumes only the resolved RT enable flag; shared
    // ray length, camera FOV and jitter are resolved in the estimate pass.
    const float4 EFX_FW8RT = 0.0.xxxx;
    const EFX_RTGlobalState rtState = EFX_Kernel_RTState(EFX_SSGI_OverrideRT, EFX_FWActive, EFX_FW7RT, EFX_FW8RT, EFX_SSGI_RTRayLength, EFX_SSGI_RTJitterPattern);
    const bool rtEnableResolved = rtState.enabled;
    const int positionSpace = clamp(EFX_SSGI_PositioningSpace, 0, 3);
    int debugMode = EFX_Kernel_Debug(EFX_SSGI_Debug, EFX_FWActive, (int)EFX_FW2.a);
    // Screenshot guard (the suite contract): while ReShade captures a
    // screenshot, every diagnostic view (2 and above) collapses to Normal
    // for this frame so this pass stores the real accumulation payload
    // instead of view-6 intermediates. The fetch runs only while a
    // diagnostic view is selected; with the framework inactive it is inert.
    if (debugMode >= 2 && EFX_FWActive && EFX_Kernel_Texel(9).w > 0.5)
        debugMode = 0;
    float4 stored = tex2Dlod(EFX_SSGI_TemporalPoint, float4(EFX_ClampUV(uv), 0.0, 0.0));
    // Same-depth ghost clamp (the shared EFX_RT_TemporalStoreClamp): temporal
    // ray-tracing implementations and deterministic View Space gather (including its Receiver-Tangent mode)
    // read history back, so every other configuration stores the default
    // verbatim form and skips the clamp
    // neighborhood (uniform-coherent branch - no per-pixel divergence). The
    // clamp box shape follows the History Clamp control (Padded Range is the
    // validated default; Variance Moments is the variance-moments GI firefly cure).
    // Bypassed texels join the guard: out-of-region pixels (payload and
    // region factor both zero) and diagnostic frames have their tag poisoned
    // below and are never read back (the temporal resolve and the
    // multi-bounce reader both tag-check), so the nine-tap clamp is
    // unobservable there (the Reflections and AO stores guard the same way;
    // a zero History Weight additionally deadens the only blend consumer).
    const bool deterministicGatherHistory = !rtEnableResolved
        && EFX_SSGI_CameraResponse > 0.0
        && EFX_SSGI_HistoryWeight > 0.0;
    const bool temporalHistoryActive = deterministicGatherHistory
        || (rtEnableResolved && EFX_SSGI_CameraResponse > 0.0
            && (EFX_SSGI_RTImplementation == 2 || EFX_SSGI_RTImplementation == 3 || EFX_SSGI_RTImplementation == 4));
    float3 storedPayload = stored.rgb;
    [branch]
    if (temporalHistoryActive && EFX_SSGI_HistoryWeight > 0.0
        && stored.a > 0.0 && debugMode != 6)
        storedPayload = EFX_RT_TemporalStoreClamp(stored.rgb, uv, EFX_SSGI_TemporalPoint, EFX_SSGI_HistoryClamp);
    float tag = EFX_FrameTag(EFX_SSGI_FrameCount);
    // Diagnostic frames invalidate the store: their payload slots carry the
    // view-6 intermediates, not the accumulation payload. The negative tag
    // can never match a positive expected tag, so the next temporal frame
    // restarts from its current-frame estimate instead of blending garbage.
    // Out-of-region texels (payload and region factor both zero - the sky,
    // the disabled depth range, the intensity-0 bypass) are poisoned the same
    // way: without it, a surface re-entering the live region would reproject
    // onto a freshly-tagged zero payload and lerp toward black for roughly
    // 1/(1 - History Weight) frames before the accumulation recovers.
    return float4(storedPayload, (debugMode == 6 || stored.a <= 0.0) ? -(tag + 1.0) : tag);
}

// Publish the 1x1 frame, epoch and gather-mode record. Per-pixel receiver
// depth, tag and epoch are written into the existing USRR metadata history by
// the final store pass; this compact record rejects stale or mode-mismatched
// history globally before individual pixel metadata is sampled.


float4 EFX_SSGI_GatherFrameMetaStorePS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    // Global record validates per-pixel depth/tag/epoch for gather and bounce.
    const int positionSpace = clamp(EFX_SSGI_PositioningSpace, 0, 3);
    const float valid = (EFX_SSGI_FrameCount > 0) ? 1.0 : 0.0;
    // Channel B tags the estimator that wrote this frame's history: the
    // deterministic gather publishes its Positioning Space (0-3), while a
    // ray-traced frame publishes -1 so the deterministic temporal reader
    // (which only consumes history while RT is off) rejects a reservoir that
    // was filled by the other estimator instead of blending across the switch.
    const float4 fw0 = EFX_Kernel_Texel(0);
    const bool frameworkActive = EFX_Kernel_FrameworkActive(fw0, EFX_SSGI_FrameCount);
    // Only the resolved enable flag is consumed here; the shared ray length,
    // camera FOV and jitter are resolved in the estimate pass.
    const bool rtControlsNeeded = frameworkActive && !EFX_SSGI_OverrideRT;
    const float4 fw7 = rtControlsNeeded ? EFX_Kernel_Texel(7) : 0.0.xxxx;
    const float4 fw8 = 0.0.xxxx;
    const EFX_RTGlobalState rtState = EFX_Kernel_RTState(EFX_SSGI_OverrideRT, frameworkActive, fw7, fw8, EFX_SSGI_RTRayLength, EFX_SSGI_RTJitterPattern);
    const float estimatorTag = rtState.enabled ? -1.0 : (float)positionSpace;
    return float4(EFX_FrameTag(EFX_SSGI_FrameCount),
                  EFX_FrameEpoch(EFX_SSGI_FrameCount),
                  estimatorTag, valid);
}


float3 EFX_SSGI_USRRNormalAt(float2 uv)
{
    const float2 encoded = tex2Dlod(EFX_USRR_NormalCurrentPoint,
                                    float4(EFX_ClampUV(uv), 0.0, 0.0)).rg;
    return EFX_USRR_DecodeNormal(encoded);
}

// Build the receiver-normal field only when the Framework reservoir is enabled
// and at least one reuse mode is active. Sentinel normals reject reuse at sky
// pixels or when no valid surface normal is available.
float2 EFX_SSGI_USRRNormalPS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    const float4 temporal = tex2Dlod(
        EFX_SSGI_TemporalPoint, float4(EFX_ClampUV(uv), 0.0, 0.0));
    if (temporal.a <= 0.0)
        return float2(2.0, 2.0);
    const float4 fw0 = EFX_Kernel_Texel(0);
    const bool frameworkActive = EFX_Kernel_FrameworkActive(fw0, EFX_SSGI_FrameCount);
    const float4 settings0 = frameworkActive ? EFX_Kernel_Texel(13) : 0.0.xxxx;
    const bool reservoirNeedsNormal = frameworkActive && settings0.x > 0.5
        && (settings0.y > 0.0 || settings0.z > 0.0);
    if (!reservoirNeedsNormal && EFX_SSGI_MultiBounce <= 0.0)
        return float2(2.0, 2.0);
    const float4 fw7 = (frameworkActive && EFX_SSGI_FOVSource == 0)
        ? EFX_Kernel_Texel(7) : 0.0.xxxx;
    float tanV, tanH;
    EFX_SSGI_CameraTangentPair(frameworkActive, fw7.z, tanV, tanH);
    float depth, valid;
    float3 normal;
    EFX_SSGI_ReconstructNormal(uv, tanV, tanH, depth, normal, valid);
    return (valid > 0.5) ? EFX_USRR_EncodeNormal(normal) : float2(2.0, 2.0);
}

// The reservoir layer is the exact pre-USRR composite delta. Local grain and
// debanding overrides are excluded because their effect-specific post-process
// should not be folded into reusable radiance; diagnostics are excluded too.
float4 EFX_SSGI_USRRLayerPS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    // The final composite always consumes Current.rgb, even when the
    // Framework control block is absent. Keep building the current-frame
    // contribution from the Kernel's local fallback settings; the alpha
    // channel below only marks it eligible for Framework reservoir reuse.
    const float4 fw0 = EFX_Kernel_Texel(0);
    const bool frameworkActive = EFX_Kernel_FrameworkActive(fw0, EFX_SSGI_FrameCount);
    const float4 finalEffect = EFX_SSGI_CompositePS(pos, uv);
    const float4 source = EFX_SampleColor(uv);
    const float3 contribution = finalEffect.rgb - source.rgb;
    const float4 fw2 = EFX_Kernel_Texel(2);
    int debugMode = EFX_Kernel_Debug(EFX_SSGI_Debug, frameworkActive, (int)fw2.a);
    // Screenshot guard (the suite contract): while ReShade captures a
    // screenshot, every diagnostic view (2 and above) collapses to Normal
    // for this frame so this pass stores the real accumulation payload
    // instead of view-6 intermediates. The fetch runs only while a
    // diagnostic view is selected; with the framework inactive it is inert.
    if (debugMode >= 2 && frameworkActive && EFX_Kernel_Texel(9).w > 0.5)
        debugMode = 0;
    const bool localGrainActive = EFX_SSGI_OverrideGrain
        && EFX_SSGI_Grain > 0 && EFX_SSGI_GrainAmount > 0.0;
    const bool localDDActive = EFX_SSGI_OverrideDD
        && ((EFX_SSGI_DebandMode > 0 && EFX_SSGI_DebandStrength > 0.0)
            || (EFX_SSGI_DitherMode > 0 && EFX_SSGI_DitherStrength > 0.0));
    const bool localPostProcess = localGrainActive || localDDActive;
    const float valid = (frameworkActive && debugMode == 0 && !localPostProcess
                         && dot(contribution, contribution) > 1.0e-10) ? 1.0 : 0.0;
    return float4(contribution, valid);
}

void EFX_SSGI_USRRResolvePS(float4 pos : SV_Position, float2 uv : TEXCOORD,
                           out float4 reservoirState : SV_Target0,
                           out float weightSum : SV_Target1)
{
    const float4 current = tex2Dlod(EFX_USRR_CurrentPoint, float4(EFX_ClampUV(uv), 0.0, 0.0));
    const float4 fw0 = EFX_Kernel_Texel(0);
    const bool frameworkActive = EFX_Kernel_FrameworkActive(fw0, EFX_SSGI_FrameCount);
    if (!frameworkActive || current.a <= 0.0)
    {
        reservoirState = float4(current.rgb, 0.0);
        weightSum = 0.0;
        return;
    }
    const float4 settings0 = EFX_Kernel_Texel(13);
    if (settings0.x <= 0.5)
    {
        reservoirState = float4(current.rgb, 0.0);
        weightSum = 0.0;
        return;
    }
    const float4 settings1 = EFX_Kernel_Texel(14);
    if (settings0.y <= 0.0 && settings0.z <= 0.0)
    {
        reservoirState = float4(current.rgb, 1.0);
        weightSum = 1.0;
        return;
    }

    const float centerDepth = EFX_SampleDepth(uv);
    if (centerDepth >= EFX_RT_SKY_Z)
    {
        reservoirState = float4(current.rgb, 1.0);
        weightSum = 1.0;
        return;
    }
    const float3 centerNormal = EFX_SSGI_USRRNormalAt(uv);
    float4 motion = 0.0.xxxx;
    bool motionPublished = false;
    if (settings0.y > 0.0 && EFX_SSGI_CameraResponse > 0.0)
    {
        motionPublished = EFX_Motion_Published(EFX_SSGI_FrameCount);
        [branch] if (motionPublished)
            motion = EFX_Motion_Sample(uv);
    }
    float4 previousReservoir = 0.0.xxxx;
    float4 previousMeta = 0.0.xxxx;
    float3 previousNormal = 0.0.xxx;
    float2 previousUV;
    if (settings0.y > 0.0 && motionPublished && EFX_Motion_IsValid(motion)
        && EFX_Motion_Confidence(motion) >= settings1.y
        && EFX_Motion_ReprojectionInFrame(uv, motion, previousUV))
    {
        previousReservoir = tex2Dlod(EFX_SSGI_USRR_HistoryPoint, float4(previousUV, 0.0, 0.0));
        previousMeta = tex2Dlod(EFX_SSGI_USRR_HistoryMetaPoint, float4(previousUV, 0.0, 0.0));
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
            leftSample = tex2Dlod(EFX_USRR_CurrentPoint, float4(leftUV, 0.0, 0.0));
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
            rightSample = tex2Dlod(EFX_USRR_CurrentPoint, float4(rightUV, 0.0, 0.0));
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
            upSample = tex2Dlod(EFX_USRR_CurrentPoint, float4(upUV, 0.0, 0.0));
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
            downSample = tex2Dlod(EFX_USRR_CurrentPoint, float4(downUV, 0.0, 0.0));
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
        settings0, settings1, true, true, weightSum);
}

float4 EFX_SSGI_USRRCompositePS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    const float4 source = EFX_SampleColor(uv);
    const float4 current = tex2Dlod(EFX_USRR_CurrentPoint, float4(EFX_ClampUV(uv), 0.0, 0.0));
    float3 contribution = current.rgb;
    const float4 fw0 = EFX_Kernel_Texel(0);
    const bool frameworkActive = EFX_Kernel_FrameworkActive(fw0, EFX_SSGI_FrameCount);
    if (frameworkActive && current.a > 0.0)
    {
        const float4 settings0 = EFX_Kernel_Texel(13);
        if (settings0.x > 0.5)
        {
            const float4 state = tex2Dlod(EFX_USRR_ResolvedPoint, float4(EFX_ClampUV(uv), 0.0, 0.0));
            const float weight = tex2Dlod(EFX_USRR_WeightsPoint, float4(EFX_ClampUV(uv), 0.0, 0.0)).r;
            if (state.a > 0.0 && weight > 0.0)
                contribution = EFX_USRR_EstimateMode(state, weight, true);
        }
    }
    return float4(source.rgb + contribution, source.a);
}

void EFX_SSGI_USRRStorePS(float4 pos : SV_Position, float2 uv : TEXCOORD,
                         out float4 historyOut : SV_Target0,
                         out float4 metaOut : SV_Target1,
                         out float2 normalOut : SV_Target2)
{
    const float tag = EFX_FrameTag(EFX_SSGI_FrameCount);
    const float epoch = EFX_FrameEpoch(EFX_SSGI_FrameCount);
    const float invalidTag = -(tag + 1.0);
    const float4 current = tex2Dlod(EFX_USRR_CurrentPoint, float4(EFX_ClampUV(uv), 0.0, 0.0));
    const float4 state = tex2Dlod(EFX_USRR_ResolvedPoint, float4(EFX_ClampUV(uv), 0.0, 0.0));
    const float weight = tex2Dlod(EFX_USRR_WeightsPoint, float4(EFX_ClampUV(uv), 0.0, 0.0)).r;
    const float4 temporal = tex2Dlod(EFX_SSGI_TemporalPoint, float4(EFX_ClampUV(uv), 0.0, 0.0));
    const float4 fw0 = EFX_Kernel_Texel(0);
    const bool frameworkActive = EFX_Kernel_FrameworkActive(fw0, EFX_SSGI_FrameCount);
    const float4 settings0 = frameworkActive ? EFX_Kernel_Texel(13) : 0.0.xxxx;
    const float depth = EFX_SampleDepth(uv);
    const float3 receiverNormal = EFX_SSGI_USRRNormalAt(uv);
    const bool depthValid = EFX_SSGI_FrameCount > 0
        && temporal.a > 0.0 && depth > 0.0 && depth < EFX_RT_SKY_Z;
    const bool normalValid = depthValid
        && dot(receiverNormal, receiverNormal) > 1.0e-4;
    const bool reservoirValid = frameworkActive && settings0.x > 0.5
        && current.a > 0.0 && state.a > 0.0 && weight > 0.0 && normalValid;
    if (!reservoirValid)
    {
        historyOut = 0.0.xxxx;
        metaOut = depthValid
            ? float4(depth, tag, epoch, 0.0)
            : float4(1.0, invalidTag, epoch, 0.0);
        normalOut = normalValid
            ? EFX_USRR_EncodeNormal(receiverNormal) : float2(2.0, 2.0);
        return;
    }
    historyOut = float4(state.rgb, weight);
    metaOut = float4(depth, tag, epoch, EFX_USRR_EncodeHistoryMeta(state.a));
    normalOut = EFX_USRR_EncodeNormal(receiverNormal);
}


// Scene copy pass: copies the backbuffer into the mip pyramid. The
// GenerateMipMaps = true on the pass auto-generates the full mip chain
// after the copy, so the gather can sample at cone-tracing LODs.
float4 EFX_SSGI_EnvironmentOpennessPS(float4 pos : SV_Position,
                                                float2 uv : TEXCOORD) : SV_Target
{
    const float4 fw0 = EFX_Kernel_Texel(0);
    const float4 fw2 = EFX_Kernel_Texel(2);
    const bool frameworkActive = EFX_Kernel_FrameworkActive(fw0, EFX_SSGI_FrameCount);
    const int debugMode = EFX_Kernel_Debug(EFX_SSGI_Debug, frameworkActive, (int)fw2.a);
    const bool needsProbe = EFX_SSGI_IndoorOutdoor > 0.0 || debugMode == 7;
    const float openness = needsProbe
        ? EFX_EnvironmentOpenness() : 0.0;
    return float4(saturate(openness), EFX_FrameTag(EFX_SSGI_FrameCount),
                  EFX_FrameEpoch(EFX_SSGI_FrameCount),
                  (EFX_SSGI_FrameCount > 0) ? 1.0 : 0.0);
}

float4 EFX_SSGI_SceneCopyPS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    // This pass publishes the shared scene-color pyramid consumed by GI,
    // Reflections and other ray-tracing effects. It must refresh the shared
    // frame-tagged bus even when this effect's own estimator is neutral.
    // The same bounded transform is used by direct gather taps and the
    // shared scene-color pyramid, so emitter bounce, SSIL and RT consumers
    // remain in one radiance domain without reapplying the curve.
    float3 color = EFX_SSGI_ApplyHDRSourceCurve(EFX_SampleColor(uv).rgb);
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
        "****************************************************************\n"
        "*                                                              *\n"
        "*               EchelonFX | Global Illumination                *\n"
        "*                                                              *\n"
        "****************************************************************\n"
        "\n"
        "Description:\n"
        "Adds indirect diffuse lighting from visible scene color and\n"
        "depth using screen-space gathers or optional ray-traced\n"
        "estimators.\n"
        "\n"
        "Implementations:\n"
        "1. Fast Neighborhood: Gathers nearby scene color with a\n"
        "   compact neighborhood search.\n"
        "\n"
        "2. Depth-Weighted Gather: Weights gathered lighting by\n"
        "   receiver and sample depth.\n"
        "\n"
        "3. Diffuse Color Bleed: Transfers diffuse scene color from\n"
        "   nearby visible surfaces.\n"
        "\n"
        "4. Edge-Aware Clamped Gather: Clamps gathered radiance while\n"
        "   preserving depth edges.\n"
        "\n"
        "5. Multi-Scale Edge-Aware Indirect: Combines edge-aware\n"
        "   gathers across multiple spatial scales.\n"
        "\n"
        "6. Light-Source Emitter Gather: Uses bright visible emitters\n"
        "   to estimate diffuse contribution.\n"
        "\n"
        "7. Diffuse Rays (Ray Tracing): Traces diffuse rays to estimate\n"
        "   indirect illumination.\n"
        "\n"
        "8. Diffuse Rays + Hit Bounce (Ray Tracing): Adds a hit-point\n"
        "   bounce to the diffuse ray estimate.\n"
        "\n"
        "9. Temporal Diffuse Rays (Ray Tracing): Accumulates diffuse\n"
        "   ray estimates using validated history.\n"
        "\n"
        "10. Glossy VNDF Rays (Ray Tracing): Samples glossy directions\n"
        "    using a visible-normal distribution.\n"
        "\n"
        "11. Two-Bounce Diffuse Path Tracing (Ray Tracing): Traces a\n"
        "    two-bounce path for indirect diffuse lighting.\n"
        "\n"
        "Usage:\n"
        "Screen-Space Indirect Lighting is a separate stage and can run\n"
        "independently of the selected GI gather. Ray-traced modes\n"
        "require the Framework Ray Tracing service. Screen-space\n"
        "methods are limited to visible scene data; temporal modes\n"
        "require valid motion data.\n"
        "\n"
        "****************************************************************";
    ui_category_order = "Global Illumination\0Indirect Lighting\0Blending\0Film Grain\0Depth Buffer\0Ray Tracing\0Adaptive Sampling\0Motion Vectors\0Debanding & Dithering\0Debug\0";
>
{
    pass SSGIEnvironmentOpenness { VertexShader = PostProcessVS; PixelShader = EFX_SSGI_EnvironmentOpennessPS; RenderTarget = EFX_SSGI_EnvironmentState; }
    pass SSGISceneCopy { VertexShader = PostProcessVS; PixelShader = EFX_SSGI_SceneCopyPS; RenderTarget = EchelonFX_SceneMips; GenerateMipMaps = true; }
    pass SSGIEstimateHalf
    {
        VertexShader = PostProcessVS;
        PixelShader = EFX_SSGI_EstimateHalfPS;
        RenderTarget0 = EFX_SSGI_HalfDepthGuide;
        RenderTarget1 = EFX_SSGI_TemporalHalf;
    }
    pass SSGIEstimateQuarter
    {
        VertexShader = PostProcessVS;
        PixelShader = EFX_SSGI_EstimateQuarterPS;
        RenderTarget0 = EFX_SSGI_QuarterDepthGuide;
        RenderTarget1 = EFX_SSGI_TemporalQuarter;
    }
    pass SSGIEstimate { VertexShader = PostProcessVS; PixelShader = EFX_SSGI_EstimatePS; RenderTarget = EFX_SSGI_Temporal; }
    pass SSGIUSRRNormal { VertexShader = PostProcessVS; PixelShader = EFX_SSGI_USRRNormalPS; RenderTarget = EchelonFX_USRR_NormalCurrent; }
    pass SSGIUSRRLayer { VertexShader = PostProcessVS; PixelShader = EFX_SSGI_USRRLayerPS; RenderTarget = EchelonFX_USRR_Current; }
    pass SSGIStoreHistory { VertexShader = PostProcessVS; PixelShader = EFX_SSGI_StorePS; RenderTarget = EFX_SSGI_History; }
    pass SSGIStoreGatherFrameMeta { VertexShader = PostProcessVS; PixelShader = EFX_SSGI_GatherFrameMetaStorePS; RenderTarget = EFX_SSGI_GatherFrameMeta; }

    pass SSGIUSRRResolve
    {
        VertexShader = PostProcessVS;
        PixelShader = EFX_SSGI_USRRResolvePS;
        RenderTarget0 = EchelonFX_USRR_Resolved;
        RenderTarget1 = EchelonFX_USRR_Weights;
    }
    pass SSGIUSRRComposite { VertexShader = PostProcessVS; PixelShader = EFX_SSGI_USRRCompositePS; }
    pass SSGIUSRRStore
    {
        VertexShader = PostProcessVS;
        PixelShader = EFX_SSGI_USRRStorePS;
        RenderTarget0 = EchelonFX_SSGI_USRR_History;
        RenderTarget1 = EchelonFX_SSGI_USRR_HistoryMeta;
        RenderTarget2 = EchelonFX_SSGI_USRR_HistoryNormal;
    }
}
