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

EchelonFX | Ambient Occlusion

Estimates ambient occlusion from screen-space depth and optional ray-traced
visibility.

===============================================================================*/

#include "../Core/EchelonFX_Kernel.fxh"
#include "../Core/EchelonFX_FASTSampling.fxh"
#include "../Core/EchelonFX_RayTracingState.fxh"
#include "../Core/EchelonFX_AdaptiveSampling.fxh"
#include "../Core/EchelonFX_Compositing.fxh"
#include "../Core/EchelonFX_Upsampling.fxh"
#include "../Core/EchelonFX_QualityScaling.fxh"
#include "../Core/EchelonFX_FilmGrain.fxh"
#include "../Core/EchelonFX_RayTracing.fxh"
#include "../Core/EchelonFX_CameraProjection.fxh"
#include "../Core/EchelonFX_RayTracingSpatial.fxh"
#include "../Core/EchelonFX_RayTracingAOBus.fxh"
#include "../Core/EchelonFX_RayTracingHiZ.fxh"
#include "../Core/EchelonFX_RayTracingEstimators.fxh"
#include "../Core/EchelonFX_RayTracingAO.fxh"
#include "../Core/EchelonFX_RayTracingTemporal.fxh"
#include "../Core/EchelonFX_RayTracingSpatialScalar.fxh"
#include "../Core/EchelonFX_RadianceReservoir.fxh"

texture2D EchelonFX_AO_USRR_History < pooled = false; >
{
    Width = BUFFER_WIDTH;
    Height = BUFFER_HEIGHT;
    Format = RGBA16F;
};
sampler2D EFX_AO_USRR_HistoryPoint
{
    Texture = EchelonFX_AO_USRR_History;
    AddressU = CLAMP; AddressV = CLAMP;
    MagFilter = POINT; MinFilter = POINT;
};
texture2D EchelonFX_AO_USRR_HistoryMeta < pooled = false; >
{
    Width = BUFFER_WIDTH;
    Height = BUFFER_HEIGHT;
    Format = RGBA16F;
};
sampler2D EFX_AO_USRR_HistoryMetaPoint
{
    Texture = EchelonFX_AO_USRR_HistoryMeta;
    AddressU = CLAMP; AddressV = CLAMP;
    MagFilter = POINT; MinFilter = POINT;
};
texture2D EchelonFX_AO_USRR_HistoryNormal < pooled = false; >
{
    Width = BUFFER_WIDTH;
    Height = BUFFER_HEIGHT;
    Format = RG16F;
};
sampler2D EFX_AO_USRR_HistoryNormalPoint
{
    Texture = EchelonFX_AO_USRR_HistoryNormal;
    AddressU = CLAMP; AddressV = CLAMP;
    MagFilter = POINT; MinFilter = POINT;
};



// ---------------------------------------------------------------------------
// Temporal accumulation storage for all ray-traced AO estimators.
// EFX_AO_Temporal is a frame-local handoff between AOEstimate, AOUSRRLayer
// and AOStoreHistory; it is eligible for cross-effect pooling because its
// contents are consumed only inside this technique. EchelonFX_AOHistory
// (declared once in EchelonFX_RayTracingAOBus.fxh) is the persistent
// previous-frame store (R = accumulated occlusion, G = exact frame tag) and
// must remain unpooled.
// The full-resolution handoff stores occlusion and region in R/G. Its
// RGBA16F payload also carries shadow visibility and temporal resample
// support in diagnostic mode without requiring another render target.
// ---------------------------------------------------------------------------
texture2D EFX_AO_Temporal < pooled = true; >
{
    Width = BUFFER_WIDTH;
    Height = BUFFER_HEIGHT;
    Format = RGBA16F;
};
sampler2D EFX_AO_TemporalPoint
{
    Texture = EFX_AO_Temporal;
    AddressU = CLAMP; AddressV = CLAMP;
    MagFilter = POINT; MinFilter = POINT;
};


// Reduced-resolution estimator targets. The final Temporal and BentNormals
// buses remain full resolution; only estimator evaluation and its guide data
// use the selected coarse grid. Coarse payload and bent-normal surfaces are
// frame-local scratch and are safe for pooling within this technique.
texture2D EFX_AO_HalfDepthGuide < pooled = true; >
{ Width = (BUFFER_WIDTH + 1) / 2; Height = (BUFFER_HEIGHT + 1) / 2; Format = RGBA16F; };
sampler2D EFX_AO_HalfDepthGuidePoint
{ Texture = EFX_AO_HalfDepthGuide; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; };

texture2D EFX_AO_QuarterDepthGuide < pooled = true; >
{ Width = (BUFFER_WIDTH + 3) / 4; Height = (BUFFER_HEIGHT + 3) / 4; Format = RGBA16F; };
sampler2D EFX_AO_QuarterDepthGuidePoint
{ Texture = EFX_AO_QuarterDepthGuide; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; };

texture2D EFX_AO_TemporalHalf < pooled = true; >
{ Width = (BUFFER_WIDTH + 1) / 2; Height = (BUFFER_HEIGHT + 1) / 2; Format = RGBA16F; };
sampler2D EFX_AO_TemporalHalfPoint
{ Texture = EFX_AO_TemporalHalf; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; };

texture2D EFX_AO_TemporalQuarter < pooled = true; >
{ Width = (BUFFER_WIDTH + 3) / 4; Height = (BUFFER_HEIGHT + 3) / 4; Format = RGBA16F; };
sampler2D EFX_AO_TemporalQuarterPoint
{ Texture = EFX_AO_TemporalQuarter; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; };

texture2D EFX_AO_BentNormalsHalf < pooled = true; >
{ Width = (BUFFER_WIDTH + 1) / 2; Height = (BUFFER_HEIGHT + 1) / 2; Format = RG16F; };
sampler2D EFX_AO_BentNormalsHalfPoint
{ Texture = EFX_AO_BentNormalsHalf; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; };

texture2D EFX_AO_BentNormalsQuarter < pooled = true; >
{ Width = (BUFFER_WIDTH + 3) / 4; Height = (BUFFER_HEIGHT + 3) / 4; Format = RG16F; };
sampler2D EFX_AO_BentNormalsQuarterPoint
{ Texture = EFX_AO_BentNormalsQuarter; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; };
// The persistent history is the shared EchelonFX_AOHistory texture
// declared once in EchelonFX_RayTracingAOBus.fxh (RG16F: R = accumulated
// occlusion, G = exact frame tag): sharing the declaration lets the
// Lighting-family cross-effect buses use its every-frame store tag as the
// AO-technique-ran-this-frame freshness probe (EFX_RT_AOBusFresh), the
// same merged-by-name mechanism the framework motion-vector contract
// uses. EFX_AO_HistoryPoint is spelled EFX_RT_AOHistoryPoint there.

// Hi-Z min-depth pyramid (the stochastic AO lineage): the six shared
// EchelonFX_HiZMip0..5 textures declared once in EchelonFX_RayTracingHiZ.fxh
// (each storing the minimum linearized depth over its 2^k block). The
// Hi-Z Visibility Rays implementation (RT impl 4) marches a single cosine
// ray through the pyramid with conservative-stepping leaps: at a step
// whose mip-selected floor depth is far beyond the current ray position,
// the march leaps forward by the gap instead of paying a wasted texel
// fetch. The pyramid is regenerated every frame by six reduction passes
// that run before the estimate pass (the SEM-DEAD-MIP-READ contract: a
// chain without a live producer reads stale data). The separate-texture
// form (not a single MipLevels=6 texture) follows the reference:
// ReShade's GenerateMipMaps uses box-average, not the min-reduction the
// Hi-Z traversal needs. ReShade techniques cannot skip passes, so the
// reduction work is gated INSIDE the pass shaders on the resolved
// consumer predicate (EFX_AO_PyramidConsumed): the pyramid's only
// consumers are this effect's Hi-Z estimators (RT impls 4 and 6, under
// the resolved Ray Tracing switch) and the GTAO far-field mip taps
// behind the Far-Field Mip Sampling toggle. With both inactive every
// EFX_RT_HiZSample site is dynamically dead, so the six passes write a
// constant 0 instead of walking the reduction chain - roughly 1.33x
// full-screen pixel-shaded work avoided per frame in the deterministic
// configurations. Uniforms are per-frame constant, so a consumer
// activating re-enables regeneration on that same frame (pass order
// still guarantees the estimate reads same-frame fresh data); no other
// effect reads the pyramid (the Reflections effect's Hi-Z Conservative
// SSR is a direct-depth DDA that reads the depth buffer itself, and every
// cross-effect consumer of the AO technique's buses reads the bent-normal
// and history buses through their own freshness probes).

// Frame-local edge-preserving smoothed-normal target (RG16F octahedral).
// Written by the mip-0 prepass and consumed by AOEstimate only when Normal
// Smoothing is enabled. Eligible for cross-effect pooling; it is not a
// persistent history or a cross-effect bus. One full-resolution RG16F target.
texture2D EFX_AO_SmoothedNormals < pooled = true; >
{
    Width = BUFFER_WIDTH;
    Height = BUFFER_HEIGHT;
    Format = RG16F;
};
sampler2D EFX_AO_SmoothedNormalsPoint
{
    Texture = EFX_AO_SmoothedNormals;
    AddressU = CLAMP; AddressV = CLAMP;
    MagFilter = POINT; MinFilter = POINT;
};

// Tuning factor of the AO radius mapping applied in the estimate pass:
// View Space and Receiver-Tangent share a receiver-depth-scaled base radius;
// tangent mode projects each tap along the receiver plane. Screen Space keeps
// a display-fixed radius. All modes retain the conservative near-field cap.

// radius: min(0.06 / 0.5, 0.12) * 0.15 = 0.018 screen units at depth 0.5.
static const float EFX_AO_RadiusScaleFactor = 0.15;

uniform int EFX_AO_Implementation < ui_category = "Ambient Occlusion"; ui_label = "Implementation"; ui_type = "combo"; ui_items = "Compact SSAO\0Horizon-Weighted SSAO\0Multi-Radius SSAO\0Depth-Bilateral AO\0Short-Range Contact AO\0Ground-Truth GTAO\0Thickness-Aware Bitmask GTAO\0Solid-Angle GTAO\0Multi-Layer GTAO\0HBAO+\0"; ui_tooltip =
        "Selects the screen-space ambient-occlusion estimator.\n"
        "Options progress from compact and horizon-based SSAO through\n"
        "multi-radius and depth-bilateral estimators to GTAO variants\n"
        "and HBAO+. Ray-traced AO options are in the Ray Tracing group.";  ui_category_closed = 1;> = 0;

uniform int EFX_AO_Quality < ui_category = "Ambient Occlusion"; ui_label = "Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip =
        "Controls sampling quality for this effect. Higher tiers\n"
        "increase sample density or filter detail where supported,\n"
        "at higher GPU cost, and scale the sampling radius from\n"
        "0.75x (Performance) to 1.5x (Ultra). Multi-Radius SSAO\n"
        "needs Balanced or higher for its second radius. Global\n"
        "follows Framework Quality.\n"
        ""; > = 1;
uniform int EFX_AO_Resolution < ui_category = "Ambient Occlusion"; ui_label = "Resolution"; ui_type = "combo"; ui_items = "Full\0Half\0Quarter\0Global\0"; ui_tooltip =
        "Resolution of the AO estimator. Half uses half width and\n"
        "height; Quarter uses one-quarter width and height.\n"
        "Depth-guided reconstruction restores AO and bent normals\n"
        "to full resolution before history, USRR and compositing.\n"
        "Global follows Framework Resolution; without the Framework,\n"
        "Global resolves to Full."; ui_category_closed = 1;> = 3;



uniform float EFX_AO_Strength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ambient Occlusion"; ui_label = "Strength"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip =
        "Maximum ambient occlusion darkening applied through the\n"
        "composite. 0 renders the effect fully neutral in every\n"
        "blend mode: the composite carries the source image through\n"
        "untouched and all AO sampling (axis taps, the occlusion\n"
        "ring, the ray march, the adaptive-policy evaluation and\n"
        "the optional shadow march) is bypassed for that\n"
        "configuration.\n"
        ""; > = 0.65;

uniform float EFX_AO_Intensity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ambient Occlusion"; ui_label = "Intensity"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip =
        "Occlusion intensity multiplier - fine-tunes the shadow\n"
        "density on top of the Strength magnitude. Composes with\n"
        "Strength (effective occlusion = Strength x Intensity) so\n"
        "Strength remains the coarse magnitude / bypass control and\n"
        "Intensity is the fine multiplier. 1 = the default\n"
        "occlusion.\n"
        ""; > = 1.0;

uniform int EFX_AO_CameraProjectionHeader < ui_type = "radio"; ui_category = "Ambient Occlusion"; ui_label = " "; ui_text = "\nAmbient Occlusion : Camera Projection"; ui_tooltip =
        "Section label, not a functional control: the settings\n"
        "below define the AO sampling footprint, the camera projection\n"
        "shared by deterministic and ray-traced reconstruction, and\n"
        "the response of motion-reprojected ray-traced history.\n"
        "This header is inert and has no effect on the image.\n"
        ""; > = 0;
uniform int EFX_AO_PositioningSpace < ui_category = "Ambient Occlusion"; ui_label = "Positioning Space"; ui_type = "combo"; ui_items = "View Space (Camera-Relative)\0Receiver-Tangent (Depth + Normal)\0Screen Space (Display-Fixed)\0Motion-Weighted (Flow-Compensated)\0"; ui_tooltip =
        "View Space uses a depth-proportional camera-relative footprint.\n"
        "Receiver-Tangent projects taps onto the depth-derived receiver\n"
        "plane. Screen Space keeps the footprint fixed in display\n"
        "UV while allowing validated motion-reprojected RT history.\n"
        "Motion-Weighted uses the View-Space footprint and scales history\n"
        "by flow confidence and speed. Camera Movement Response controls\n"
        "history in every space; 0 skips motion sampling. Deterministic\n"
        "AO is current-frame only and does not use temporal reprojection.\n"; > = 0;
uniform int EFX_AO_FOVSource < ui_category = "Ambient Occlusion"; ui_label = "Camera Field of View Source"; ui_type = "combo"; ui_items = "Framework\0Custom\0"; ui_tooltip =
        "Framework inherits the shared vertical FOV, independent\n"
        "of the Ray Tracing override. Custom uses the local Camera\n"
        "Field of View and Field of View Axis controls. If the\n"
        "Framework is inactive, local values are used as fallback.\n"
        ""; > = 0;
uniform float EFX_AO_FieldOfView < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ambient Occlusion"; ui_label = "Camera Field of View"; ui_min = 30.0; ui_max = 120.0; ui_step = 1.0; ui_tooltip =
        "Local camera field of view in degrees. Used when Camera\n"
        "Field of View Source is Custom, or when the Framework is\n"
        "inactive; otherwise the Framework vertical field of view\n"
        "is inherited.\n"
        ""; > = 75.0;
uniform int EFX_AO_FieldOfViewAxis < ui_category = "Ambient Occlusion"; ui_label = "Field of View Axis"; ui_type = "combo"; ui_items = "Vertical\0Horizontal\0"; ui_tooltip =
        "Axis convention for the custom Camera Field of View. Used\n"
        "when Camera Field of View Source is Custom, or when the\n"
        "Framework is inactive; the Framework field of view is\n"
        "always vertical.\n"
        ""; > = 0;
uniform float EFX_AO_CameraResponse < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ambient Occlusion"; ui_label = "Camera Movement Response"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Applies camera movement to AO sampling footprints in every\n"
        "Positioning Space and scales temporal RT history when enabled.\n"
        "View uses depth-derived cursor parallax; Receiver-Tangent adds\n"
        "local depth-normal projection; Screen uses a display-plane\n"
        "shift; Motion-Weighted uses confidence/speed-weighted Framework\n"
        "flow. 0 bypasses movement and motion sampling; deterministic\n"
        "AO remains current-frame only. Normals are reconstructed from\n"
        "depth.\n"; > = 1.0;
uniform int EFX_AO_DepthEdgeHeader < ui_type = "radio"; ui_category = "Ambient Occlusion"; ui_label = " "; ui_text = "\nAmbient Occlusion : Depth & Edge Protection"; ui_tooltip =
        "Section label, not a functional control: the settings\n"
        "below govern depth-aware occluder rejection, self-\n"
        "occlusion tolerance, edge-preserving normal reconstruction\n"
        "for screen-space and ray-traced estimators. This header is\n"
        "inert and has no effect on the image.\n"
        ""; > = 0;

uniform float EFX_AO_DepthFalloff < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ambient Occlusion"; ui_label = "Depth Falloff"; ui_min = 0.01; ui_max = 0.30; ui_step = 0.005; ui_tooltip =
        "Soft view-depth window for deterministic and HBAO+\n"
        "occluders, scaled by the receiver depth. Samples outside\n"
        "this window fade out instead of creating distant halos.\n"
        "It also floors the ray-traced hit band. GTAO uses its\n"
        "separate GTAO Radius Falloff control.\n"
        ""; > = 0.1;

uniform float EFX_AO_Bias < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ambient Occlusion"; ui_label = "Depth Bias"; ui_min = 0.0; ui_max = 0.03; ui_step = 0.001; ui_tooltip =
        "Depth offset subtracted from neighbor comparisons to keep\n"
        "surfaces from occluding themselves (view-depth units). It\n"
        "also offsets the Screen-Space shadow march. The Thickness-\n"
        "Aware Bitmask and Multi-Layer GTAO cores use Occluder\n"
        "Thickness instead; it is neutral for the ray-traced\n"
        "estimator, whose hits are confirmed geometrically by the\n"
        "shared march's first-stride self-intersection guard and\n"
        "hit band.\n"
        ""; > = 0.003;

uniform float EFX_AO_NormalSmoothing < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ambient Occlusion"; ui_label = "Normal Smoothing"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Edge-preserving smoothing of the reconstructed surface\n"
        "normals (a prefiltered-depth approach: the mip-0 prepass\n"
        "additionally reconstructs the normal from four axis pairs\n"
        "and four diagonal pairs, blending them weighted by depth\n"
        "agreement so only same-surface pairs contribute - flat and\n"
        "curved surfaces smooth, silhouette edges keep their hard\n"
        "normal).\n"
        ""; > = 0.0;

uniform float EFX_AO_IndoorOutdoor < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ambient Occlusion"; ui_label = "Indoor/Outdoor Adaptation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Adapts Depth Falloff and Depth Bias to scene enclosure,\n"
        "and attenuates ray-traced occlusion and directional shadows\n"
        "in open outdoor areas. The receiver cutoff tightens toward\n"
        "the shared sky boundary; 1 excludes sky from AO, including\n"
        "reduced-resolution reconstruction and temporal reuse. 0\n"
        "preserves the original far-plane cutoff and skips the probe."; > = 0.0;


uniform int EFX_AO_KernelHeader < ui_type = "radio"; ui_category = "Ambient Occlusion"; ui_label = " "; ui_text = "\nAmbient Occlusion : Radius & Kernel Geometry"; ui_tooltip =
        "Section label, not a functional control: the settings\n"
        "below define the occlusion kernel's reach and\n"
        "implementation-specific geometric inputs - the view-relative\n"
        "Occlusion Radius, HBAO+ View Bias, geometric horizon fusion,\n"
        "occluder thickness and far-field sampling. This header is\n"
        "inert and has no effect on the image.\n"
        ""; > = 0;
uniform float EFX_AO_Radius < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ambient Occlusion"; ui_label = "Occlusion Radius"; ui_min = 0.005; ui_max = 0.12; ui_step = 0.005; ui_tooltip =
        "View-relative occlusion radius. The screen-space kernel is\n"
        "derived as radius / pixel depth, capped at a 0.12 screen\n"
        "footprint so the sampled neighborhood keeps a consistent\n"
        "world-space size and shadows scale naturally with distance\n"
        "instead of painting artificial halos around nearby objects.\n"
        ""; > = 0.06;
uniform float EFX_AO_HBAOViewBias < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ambient Occlusion"; ui_label = "HBAO+ View Bias"; ui_min = 0.0; ui_max = 0.5; ui_step = 0.01; ui_tooltip =
        "Adjusts HBAO+ self-occlusion at grazing angles. Higher\n"
        "values reduce false occlusion on shallow surfaces; other\n"
        "implementations ignore this control.\n"
        ""; > = 0.1;

uniform float EFX_AO_GeometricHorizonFusion < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ambient Occlusion"; ui_label = "Geometric Horizon Fusion"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Blend between the linear depth-response occlusion (0) and\n"
        "the geometric horizon estimate (1) in the\n"
        "neighborhood-ring estimators. The geometric form divides\n"
        "the occluder's depth difference by the view-space distance\n"
        "to the sample - the physically accurate horizon elevation\n"
        "- while the linear form is the default depthDelta x\n"
        "depthResponse approximation.\n"
        ""; > = 0.5;

uniform float EFX_AO_GTAOThickness < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ambient Occlusion"; ui_label = "Occluder Thickness"; ui_min = 0.0; ui_max = 0.25; ui_step = 0.001; ui_tooltip =
        "Assumed occluder thickness of the Thickness-Aware Bitmask\n"
        "and Multi-Layer GTAO implementations, in normalized view\n"
        "depth (a fraction of the far plane): how far surfaces\n"
        "extend behind their visible edge when testing occlusion.\n"
        "0 disables the occlusion these estimators measure; large\n"
        "values converge to the classic solid-horizon GTAO coverage.\n"
        ""; > = 0.01;

uniform float EFX_AO_GTAORadiusFalloff < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ambient Occlusion"; ui_label = "GTAO Radius Falloff"; ui_min = 0.01; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Controls where GTAO fades toward the edge of its sampling\n"
        "radius. It is a dimensionless fraction, independent of\n"
        "receiver depth and separate from the shared Depth Falloff\n"
        "view-depth window. Lower values confine weighting closer\n"
        "to the radius edge; higher values extend it inward.\n"
        ""; > = 0.05;

uniform int EFX_AO_GTAOFarFieldMips < ui_category = "Ambient Occlusion"; ui_label = "Far-Field Mip Sampling"; ui_type = "combo"; ui_items = "Off\0Confidence-Weighted\0Unattenuated\0"; ui_tooltip =
        "Selects how distant GTAO horizon samples use the shared\n"
        "Hi-Z depth pyramid. Mip sampling accelerates far-field\n"
        "reads but can make the horizon more conservative.\n"
        ""; > = 0;

uniform float EFX_AO_ContactRadiusScale < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ambient Occlusion"; ui_label = "Contact Radius Scale"; ui_min = 0.05; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Radius of the Multi-Layer GTAO implementation's contact\n"
        "layer, as a fraction of the Occlusion Radius (the coarse\n"
        "layer's radius). Small values (0.05-0.25) produce a tight\n"
        "contact-darkening layer under the broad ambient layer; 1.0\n"
        "makes both layers share the full radius (the composition\n"
        "then mostly darkens edges twice - a legal but degenerate\n"
        "setting).\n"
        ""; > = 0.25;

uniform int EFX_AO_ResponseHeader < ui_type = "radio"; ui_category = "Ambient Occlusion"; ui_label = " "; ui_text = "\nAmbient Occlusion : Composite Response Shaping"; ui_tooltip =
        "Section label, not a functional control: the settings\n"
        "below shape the occlusion response against the scene it\n"
        "darkens - the response-shaping pair: the scene Luminance\n"
        "Protection and the Source Ambient Removal, both applied\n"
        "where the composite merges the occlusion into the image.\n"
        "This header is inert and has no effect on the image.\n"
        ""; > = 0;
uniform float EFX_AO_LuminanceProtection < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ambient Occlusion"; ui_label = "Luminance Protection"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Scene luminance protection: reduces the occlusion term in\n"
        "extreme-luminance regions so AO does not over-darken\n"
        "already-dark scenes (crushed blacks) or already-bright\n"
        "highlights (false muddy shading). The reduction peaks at\n"
        "pure black and pure white (full removal at 1) and is zero\n"
        "at midtone (unchanged).\n"
        ""; > = 0.0;
uniform float EFX_AO_SourceAmbientRemoval < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ambient Occlusion"; ui_label = "Source Ambient Removal"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Source-ambient removal: increases the occlusion on bright\n"
        "pixels where the game's flat ambient is strongest, so the\n"
        "AO replaces rather than stacks on top of the engine's\n"
        "ambient. 0 (the default) keeps the default occlusion; 1\n"
        "fully removes the source ambient from bright areas.\n"
        ""; > = 0.0;

uniform float EFX_AO_ShadowSpread < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ambient Occlusion"; ui_label = "Dark-Region AO Attenuation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Reduces total AO darkening in already-dark source regions\n"
        "to preserve detail and avoid crushing existing shadows.\n"
        "This shapes the complete AO response, not just the\n"
        "directional screen-space shadow contribution.\n"
        "0 disables the attenuation.\n"
        ""; > = 0.0;
uniform float EFX_AO_MultiBounce < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ambient Occlusion"; ui_label = "Multi-Bounce Interreflection"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Lets light bounce off nearby open surfaces into occluded\n"
        "receivers, so a single-bounce occlusion estimate no longer\n"
        "crushes corners that still receive indirect light. The\n"
        "four neighbouring pixels' occlusion stands in for the\n"
        "local sky visibility. 0 (the default) keeps the single-\n"
        "bounce result; 1 applies the full bounce compensation.\n"
        ""; > = 0.0;
uniform float EFX_AO_AlbedoBounce < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ambient Occlusion"; ui_label = "Albedo Bounce Compensation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Lifts and tints occlusion by the surface's own color\n"
        "(the multi-bounce interreflection fit): saturated\n"
        "surfaces interreflect, so their ambient occlusion is\n"
        "both lighter and hue-shifted instead of uniformly\n"
        "darkened by white single-bounce AO. The source pixel\n"
        "stands in for the albedo (the standard post-process\n"
        "form). 0 (the default) keeps white single-bounce\n"
        "occlusion; 1 applies the full multi-bounce fit.\n"
        ""; > = 0.0;
uniform float EFX_AO_ResponseGamma < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ambient Occlusion"; ui_label = "Response Gamma"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Response curve of the final occlusion for every\n"
        "implementation: positive values thin faint occlusion\n"
        "(cleaner flat surfaces, deeper contact), negative values\n"
        "deepen faint occlusion (a heavier, moodier wash). 0 keeps\n"
        "the linear response.\n"
        ""; > = 0.0;
// Thickness-Aware Bitmask GTAO cluster (implementation-exclusive settings
// stay inside the primary group under an inert radio text header, the
// established preset-section convention - never a standalone category).

// Shadow Casting group (the screen-space-shadows-lineage directional visibility march; see the
// scope note in the file header for why it is hosted here under a unique name).

uniform bool EFX_AO_Shadows < ui_category = "Shadow Casting"; ui_label = "Enable Screen-Space Shadows"; ui_tooltip =
        "Independent directional shadow pass; it runs when AO is\n"
        "disabled and does not depend on the selected AO\n"
        "Implementation. It uses visible depth only and is not a\n"
        "shadow map. Quality and depth-range settings remain shared\n"
        "with the Ambient Occlusion effect.\n"
        "";  ui_category_closed = 1;> = false;
uniform float EFX_AO_ShadowDirectionX < __UNIFORM_SLIDER_FLOAT1 ui_category = "Shadow Casting"; ui_label = "Light Direction X"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Horizontal component of the screen-space direction the\n"
        "shadow march steps toward, normalized together with the Y\n"
        "component (so only the orientation matters). X and Y both\n"
        "near zero bypass the march entirely - the term resolves to\n"
        "fully unshadowed at no sampling cost.\n"
        ""; > = 0.45;
uniform float EFX_AO_ShadowDirectionY < __UNIFORM_SLIDER_FLOAT1 ui_category = "Shadow Casting"; ui_label = "Light Direction Y"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "Vertical component of the screen-space light direction\n"
        "(see Light Direction X). Negative values move the march\n"
        "toward the top of the screen - texture-space Y points\n"
        "down.\n"
        ""; > = -0.45;
uniform float EFX_AO_ShadowDistance < __UNIFORM_SLIDER_FLOAT1 ui_category = "Shadow Casting"; ui_label = "Shadow Distance"; ui_min = 0.005; ui_max = 0.2; ui_step = 0.005; ui_tooltip =
        "Total screen-space march distance toward the light, in\n"
        "normalized UV units, split evenly across the shadow\n"
        "samples (the march core is linear). Longer distances catch\n"
        "occluders farther from the receiver at the same sample\n"
        "cost; the penumbra half-width grows quadratically with the\n"
        "marched distance.\n"
        ""; > = 0.05;
uniform float EFX_AO_ShadowStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Shadow Casting"; ui_label = "Shadow Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "How strongly occluded pixels darken, independently of AO\n"
        "Strength, Intensity and Implementation. 0 bypasses the\n"
        "shadow march entirely (fully unshadowed, no sampling cost).\n"
        ""; > = 0.6;
uniform float EFX_AO_Penumbra < __UNIFORM_SLIDER_FLOAT1 ui_category = "Shadow Casting"; ui_label = "Penumbra Softness"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Simulated penumbra of the Screen-Space shadow core: per-step\n"
        "march offsets widen quadratically with distance so occluder\n"
        "edges soften like physically penumbral shadows, at a width\n"
        "that does not change with Quality. 0 gives hard contact\n"
        "shadows. The View-Space core uses Penumbra Span instead.\n"
        ""; > = 0.5;
// Tier 2 opt-in shadow-march cores (the shared EchelonFX_RayTracing.fxh
// foundation set): the view-space march (EFX_RT_ScreenShadowMarch over the
// shared EFX_RT_ShellBlocker contract) is the SIGMA/RTGI-lineage upgrade of
// the shipped march, and the shared blue-noise rank offset
// (EFX_RT_BNRankOffset) decorrelates its stride sampling spatially and
// temporally. All three cores default OFF (the shipped screen-space march
// and its interleaved-gradient dither stay authoritative).
uniform int EFX_AO_ShadowMarchCore < ui_category = "Shadow Casting"; ui_label = "Shadow March Core"; ui_type = "combo"; ui_items = "Screen-Space (UV March)\0View-Space (Shared Core)\0"; ui_tooltip =
        "Opt-in march cores for the directional shadow term.\n"
        "Screen-Space (UV March): a linear UV march with quadratic\n"
        "perpendicular penumbra spread and frame-stable\n"
        "interleaved-gradient dither (default). View-Space (Shared\n"
        "Core): a view-space march toward the light with the shell\n"
        "thickness and penumbra controls the other lighting effects\n"
        "share.\n"
        ""; > = 0;
uniform float EFX_AO_ShadowThickness < __UNIFORM_SLIDER_FLOAT1 ui_category = "Shadow Casting"; ui_label = "Shadow Shell Thickness"; ui_min = 0.0; ui_max = 0.25; ui_step = 0.001; ui_tooltip =
        "Occluder thickness of the View-Space (Shared Core) shadow\n"
        "march, in normalized view depth (a fraction of the far\n"
        "plane - the same unit the GTAO Occluder Thickness control\n"
        "uses): how far in front of a blocker's visible depth the\n"
        "shared occluder-shell test still counts it.\n"
        ""; > = 0.01;
uniform float EFX_AO_ShadowPenumbraSpan < __UNIFORM_SLIDER_FLOAT1 ui_category = "Shadow Casting"; ui_label = "Penumbra Span"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Penumbra-widening span of the View-Space (Shared Core)\n"
        "shadow march (the shared foundation's influence law): each\n"
        "blocked step's transmittance contribution fades linearly\n"
        "along the march, so blockers near the receiver shade at\n"
        "full strength and blockers beyond this fraction of the\n"
        "march contribute nothing. 0 applies full weight along the\n"
        "whole march (hard shadows); contact shadows stay crisp\n"
        "while distant occluders soften.\n"
        ""; > = 0.5;
uniform bool EFX_AO_ShadowBlueNoise < ui_category = "Shadow Casting"; ui_label = "Blue-Noise Stride Decorrelation"; ui_tooltip =
        "Uses blue-noise samples to vary march strides across\n"
        "pixels and frames, reducing visible banding. Applies only\n"
        "to the View-Space Shared Core shadow march.\n"
        ""; > = false;

// ===========================================================================
// Hidden source uniforms
// ===========================================================================
// Hidden source uniforms are declared by each effect; ReShade does not merge
// declarations between effects. The depth-availability source is retained for
// the Framework-off fallback. With Framework active, depth validity comes from
// the shared control texture. Frame-time input uses ReShade's frametime source
// in milliseconds.
uniform float EFX_AO_Timer < source = "timer"; hidden = true; >;
uniform float EFX_AO_FrameTimeMs < source = "frametime"; hidden = true; >;
uniform int   EFX_AO_FrameCount < source = "framecount"; hidden = true; >;
uniform bool  EFX_AO_DepthAvailable < source = "bufready_depth"; hidden = true; >;

// Blending group (Override toggle first; inherits the framework globals while OFF).
uniform bool EFX_AO_OverrideBlend < ui_category = "Blending"; ui_category_toggle = 1; ui_label = "Override Blending Mode"; ui_tooltip =
        "When enabled, this effect uses its local Blend Mode and\n"
        "Opacity. Otherwise, it follows the Framework blending\n"
        "settings.\n"
        "";  ui_category_closed = 1;> = false;
uniform int EFX_AO_Blend < ui_category = "Blending"; ui_label = "Blend Mode"; ui_type = "combo"; ui_items = "Normal\0Add\0Screen\0Multiply\0Overlay\0Soft Light\0Hard Light\0Difference\0Lighten\0Darken\0Color Dodge\0Color Burn\0Exclusion\0Hue\0Saturation\0Color\0Luminosity\0Linear Burn\0Linear Dodge\0Vivid Light\0Linear Light\0Pin Light\0Hard Mix\0"; ui_tooltip =
        "Selects how this effect is composited with the source\n"
        "image. Normal uses the standard effect composite; other\n"
        "modes apply the selected blend operation.\n"
        ""; > = 0;
uniform float EFX_AO_Opacity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Blending"; ui_label = "Opacity"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Final mix between the game image and the AO-shaded result.\n"
        ""; > = 1.0;

// Film Grain group. The Framework grain pass remains full-screen; this
// toggle adds a local grain stage only within the AO contribution region.
uniform bool EFX_AO_OverrideGrain < ui_category = "Film Grain"; ui_category_toggle = 1; ui_label = "Override Film Grain"; ui_tooltip =
        "Adds this effect's local Film Grain within its active\n"
        "region, after the Framework's full-screen grain pass.\n"
        "Disabled: no local grain is added.";  ui_category_closed = 1;> = false;
uniform int EFX_AO_Grain < ui_category = "Film Grain"; ui_label = "Implementation"; ui_type = "combo"; ui_items = "None\0Emulsion\0Energy Conservative\0Digital Sensor\0Gaussian Multiplicative\0Rotated Perlin\0Density Perlin\0Simplex Gradient\0Quantized Halide\0Correlated Grain\0"; ui_tooltip =
        "Selects the grain pattern used by this effect when\n"
        "Override Film Grain is enabled. The available patterns\n"
        "match the Framework grain system.\n"
        ""; > = 0;
uniform float EFX_AO_GrainAmount < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Film Grain Amount"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the framework's Film Grain Amount - only\n"
        "active when Override Film Grain is enabled. Strength of\n"
        "the grain (0 bypasses before any noise evaluation).\n"
        ""; > = 0.0;
uniform float EFX_AO_GrainSize < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Film Grain Size"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.05; ui_tooltip =
        "LOCAL override of the framework's Film Grain Size - only\n"
        "active when Override Film Grain is enabled. Grain cell\n"
        "size in pixels.\n"
        ""; > = 1.0;
uniform float EFX_AO_GrainAnchor < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Anchor"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the framework's Grain Anchor - only\n"
        "active when Override Film Grain is enabled. The luminance\n"
        "the grain response is centered on.\n"
        ""; > = 0.18;
uniform float EFX_AO_GrainShadowReach < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Shadow Reach"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the framework's Grain Shadow Reach -\n"
        "only active when Override Film Grain is enabled. How far\n"
        "below the anchor the grain response fades out.\n"
        ""; > = 0.18;
uniform float EFX_AO_GrainHighlightReach < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Highlight Reach"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the framework's Grain Highlight Reach -\n"
        "only active when Override Film Grain is enabled. How far\n"
        "above the anchor the grain response fades out.\n"
        ""; > = 0.5;
uniform float EFX_AO_GrainDecorrelation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Color Decorrelation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "LOCAL override of the framework's Grain Color\n"
        "Decorrelation - only active when Override Film Grain is\n"
        "enabled. Mix between monochrome grain and independent\n"
        "per-channel dye-layer grain.\n"
        ""; > = 0.0;

uniform float EFX_AO_GrainAnimationSpeed < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Film Grain"; ui_label = "Grain Animation Speed";
    ui_min = 0.0; ui_max = 4.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the Framework Grain Animation Speed.\n"
        "0 freezes the selected pattern; 1 is nominal; higher values\n"
        "accelerate its flicker or shimmer. Used only while Override\n"
        "Film Grain is enabled.";
> = 1.0;

// Depth Buffer group (Override toggle first; inherits the framework globals while OFF).
uniform bool  EFX_AO_OverrideDepth < ui_category = "Depth Buffer"; ui_category_toggle = 1; ui_label = "Override Depth Buffer"; ui_tooltip =
        "When enabled, this effect uses its local Depth Range\n"
        "settings. Otherwise, it follows the Framework depth\n"
        "settings.\n"
        "";  ui_category_closed = 1;> = false;
uniform int   EFX_AO_DepthLayer < ui_category = "Depth Buffer"; ui_label = "Depth Range"; ui_type = "combo"; ui_items = "Full Screen\0Foreground\0Midground\0Background\0Midground + Background\0Custom Range\0"; ui_tooltip =
        "Limits where the effect renders, in ReShade normalized\n"
        "linearized depth.\n"
        ""; > = 0;
uniform float EFX_AO_DepthNear < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Near Depth Layer"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip =
        "Near culling point for the Custom Range preset.\n"
        ""; > = 0.0;
uniform float EFX_AO_DepthFar < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Far Depth Layer"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip =
        "Far culling point for the Custom Range preset.\n"
        ""; > = 1.0;
uniform float EFX_AO_DepthCull < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Culling Softness"; ui_min = 0.0; ui_max = 0.25; ui_step = 0.005; ui_tooltip =
        "Width of the smooth transition at both culling points.\n"
        ""; > = 0.02;

// Ray Tracing group (shared contract with the other Lighting effects; the
// traversal, jitter, ray generation and normal reconstruction live in
// EchelonFX_RayTracing.fxh).
uniform bool EFX_AO_OverrideRT < ui_category = "Ray Tracing"; ui_category_toggle = 1; ui_label = "Override Ray Tracing"; ui_tooltip =
        "When enabled, this effect runs its own ray-traced AO\n"
        "implementation (selected below) regardless of the global\n"
        "Enable Ray Tracing toggle in 'EchelonFX | Framework'. The\n"
        "override IS the enable - there is no separate local Enable\n"
        "Ray Tracing toggle.\n"
        "";  ui_category_closed = 1;> = false;
uniform int EFX_AO_RTImplementation < ui_category = "Ray Tracing"; ui_label = "Implementation"; ui_type = "combo"; ui_items = "Stochastic Contact Rays\0Long-Range Visibility Rays\0Exponential-March Contact Rays\0Hi-Z Visibility Rays\0Hemisphere Multi-Bounce Rays\0Temporal Contact Rays\0Temporal Hi-Z Visibility Rays\0"; ui_tooltip =
        "Selects the primary AO visibility estimator: contact rays,\n"
        "extended-range and exponential marching, hierarchical Hi-Z,\n"
        "secondary-hemisphere multi-bounce, or temporal-jittered\n"
        "contact / Hi-Z variants. All ray-traced estimators can use\n"
        "the shared motion-validated history when History Weight and\n"
        "fresh Framework motion vectors permit it; the two Temporal\n"
        "choices additionally rotate their ray sampling per frame.\n"
        ""; > = 0;

// Translate the ranked UI selection to the original shader implementation ID.
int EFX_AO_RTImplementation_Stable()
{
    const int selected = EFX_AO_RTImplementation;
    switch (selected)
    {
        case 0: return 0;
        case 1: return 1;
        case 2: return 3;
        case 3: return 4;
        case 4: return 5;
        case 5: return 2;
        case 6: return 6;
        default: return selected;
    }
}
#define EFX_AO_RTImplementation EFX_AO_RTImplementation_Stable()

uniform float EFX_AO_RTRayLength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "Ray Length"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.05; ui_tooltip =
        "Local override for the shared Ray Tracing ray march reach\n"
        "multiplier. Applies only while 'Override Ray Tracing' is\n"
        "enabled; otherwise the framework global from 'EchelonFX |\n"
        "Framework' is inherited.\n"
        ""; > = 1.0;

uniform int EFX_AO_RTJitterPattern < ui_category = "Ray Tracing"; ui_label = "Jitter Pattern"; ui_type = "combo"; ui_items = "Off\0Interleaved Gradient\0Blue Noise\0"; ui_tooltip =
        "Off disables optional temporal decorrelation for the\n"
        "standard AO estimators. Temporal Contact Rays and Temporal\n"
        "Hi-Z Visibility Rays retain the intrinsic per-frame\n"
        "rotation they had before this selector change, using the\n"
        "IGN phase when Off is selected.\n"
        ""; > = 0;
uniform int EFX_AO_RTAdvancedHeader < ui_type = "radio"; ui_category = "Ray Tracing"; ui_label = " "; ui_text = "\nRay Tracing : Advanced"; ui_tooltip =
        "Section label, not a functional control. The controls\n"
        "below are implementation-specific ray-tracing parameters\n"
        "for the selected effect path. Unused controls are ignored.\n"
        "This header is inert and has no effect on the image.\n"
        ""; > = 0;
#if EFX_FAST_SAMPLING_AVAILABLE
uniform bool EFX_AO_RTUseFAST < ui_category = "Ray Tracing"; ui_label = "FAST Spatiotemporal Samples"; ui_tooltip =
        "Use EA's UniformCircle FAST sample volume for AO rays.\n"
        "Maps disk samples to a cosine-weighted hemisphere. Existing\n"
        "ray budgets, march and temporal validation remain. Requires\n"
        "ReShade 5.9+. Disabled by default."; > = false;
#endif
uniform float EFX_AO_RTSpatialFilter < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "Spatial Filter"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Strength of the depth-aware bilateral spatial filter\n"
        "applied to the temporally-resolved payload in the\n"
        "composite stage (after temporal accumulation). Reduces the\n"
        "per-pixel stochastic noise that causes jittering and\n"
        "flickering when ray tracing is enabled.\n"
        ""; > = 0.0;
uniform float EFX_AO_HiZThickness < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "Hi-Z Thickness Window"; ui_min = 0.1; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Depth-thickness window of the Hi-Z Visibility Rays\n"
        "implementation, as a fraction of the current position's\n"
        "view depth: how far surfaces extend behind their visible\n"
        "edge when testing the conservative-leap and hit\n"
        "conditions.\n"
        ""; > = 0.6;


uniform bool EFX_AO_OverrideAS < ui_category = "Adaptive Sampling"; ui_category_toggle = 1; ui_label = "Override Adaptive Sampling"; ui_tooltip =
        "When enabled, this effect uses its own Sampling Policy\n"
        "selection below instead of the global setting published by\n"
        "the 'EchelonFX | Framework' effect's Adaptive Sampling\n"
        "group. Disabled by default: the effect follows the\n"
        "framework's global Enable Adaptive Sampling master switch.\n"
        "Preset-stored per-effect values are kept and reapply the\n"
        "moment this is enabled.\n"
        "";  ui_category_closed = 1;> = false;
uniform int EFX_AO_SamplingPolicy < ui_category = "Adaptive Sampling"; ui_label = "Sampling Policy"; ui_type = "combo"; ui_items = "Fixed Quality\0Depth/Edge Adaptive\0Frame-Time Guard\0Hybrid Adaptive\0"; ui_tooltip =
        "Opt-in budgeting for deterministic AO taps, HBAO+ slices,\n"
        "GTAO slices / radial steps, ray-march steps and directional\n"
        "shadow samples. Edge modes reuse cached depth taps; the\n"
        "frame-time guard uses ReShade's last-frame time, not GPU-only\n"
        "timing. Fixed Quality preserves the selected tier.\n"
        ""; > = 0;
uniform float EFX_AO_TargetFrameTimeMs < __UNIFORM_SLIDER_FLOAT1 ui_category = "Adaptive Sampling"; ui_label = "Target Frame Time (Ms)"; ui_min = 8.0; ui_max = 50.0; ui_step = 0.5; ui_tooltip =
        "Frame budget (milliseconds) at which the frame-time guard\n"
        "starts reducing samples; requires a non-fixed sampling\n"
        "policy.\n"
        ""; > = 16.7;
uniform float EFX_AO_MinimumBudgetRatio < __UNIFORM_SLIDER_FLOAT1 ui_category = "Adaptive Sampling"; ui_label = "Minimum Sample Budget Ratio"; ui_min = 0.25; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Lower bound on the sample budget under frame-time\n"
        "pressure, as a ratio of the requested count (clamped to\n"
        "0.25-1.0).\n"
        ""; > = 0.5;

// Motion Vectors group (consumer side of the shared Framework provider):
// every ray-traced AO estimator can use the published vectors through the
// canonical EchelonFX_Motion.fxh contract for optional history validation.
// Temporal Contact Rays and Temporal Hi-Z Visibility Rays additionally rotate
// their sampling phase per frame. Vectors are never re-estimated locally, and
// the provider's Implementation / Quality are not overridden here.
// Note: the "Oklab Temporal Blend" control exposed by the Global Illumination
// and Reflections Motion Vectors groups is intentionally absent here. The AO
// payload is scalar occlusion stored in an RG16F target (the value replicated
// to RGB at composite); Oklab perceptual interpolation of a replicated scalar
// reduces bit-for-bit to a linear lerp, so the control would be a no-op and
// is omitted rather than presented as a misleading setting.
uniform bool EFX_AO_OverrideMotion < ui_category = "Motion Vectors"; ui_category_toggle = 1; ui_label = "Override Motion Vectors"; ui_tooltip =
        "When enabled, this effect uses its own Motion Vectors\n"
        "settings (below) instead of the global settings published\n"
        "by the Framework.\n"
        "";  ui_category_closed = 1;> = false;
uniform float EFX_AO_MotionConfidence < __UNIFORM_SLIDER_FLOAT1 ui_category = "Motion Vectors"; ui_label = "Confidence Threshold"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Consumer-side acceptance threshold on the published\n"
        "vectors' confidence, applied while 'Override Motion\n"
        "Vectors' is enabled. Higher values reject uncertain\n"
        "reprojections harder - fewer ghosting artifacts at the\n"
        "cost of more pixels falling back to the current-frame\n"
        "estimate (which reads as more visible stochastic noise\n"
        "there).\n"
        ""; > = 0.5;
uniform float EFX_AO_HistoryWeight < __UNIFORM_SLIDER_FLOAT1 ui_category = "Motion Vectors"; ui_label = "History Weight"; ui_min = 0.0; ui_max = 0.95; ui_step = 0.05; ui_tooltip =
        "How much of the previous-frame occlusion the temporal\n"
        "implementations (all ray-traced AO modes) carry forward.\n"
        "The effective feedback is this value multiplied by Camera\n"
        "Movement Response; deterministic AO remains current-frame\n"
        "only.\n"
        ""; > = 0.85;
uniform int EFX_AO_HistoryClamp < ui_category = "Motion Vectors"; ui_label = "History Clamp"; ui_type = "combo"; ui_items = "Padded Range\0Variance Moments\0"; ui_tooltip =
        "Box shape of the store-time ghost clamp that confines the\n"
        "payload entering the history (the shared store clamp; the\n"
        "same nine neighborhood fetches in both modes). Padded\n"
        "Range (default) is the classic [min, max] box widened by\n"
        "25% of its range per side. Variance Moments uses the\n"
        "neighborhood mean plus/minus 1.25 standard deviations\n"
        "with a relax term, so the box follows local contrast\n"
        "instead of its extremes.\n"
        ""; > = 0;
uniform float EFX_AO_AdaptiveFeedback < __UNIFORM_SLIDER_FLOAT1 ui_category = "Motion Vectors"; ui_label = "Adaptive Feedback"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Divergence-driven reduction of the history blend: when the\n"
        "history diverges from the current-frame occlusion, the\n"
        "feedback drops toward 80% of the History Weight, so\n"
        "genuinely changing occlusion re-converges faster without\n"
        "lowering the noise resolution of static areas.\n"
        ""; > = 0.0;
uniform float EFX_AO_MotionDecay < __UNIFORM_SLIDER_FLOAT1 ui_category = "Motion Vectors"; ui_label = "Motion Decay"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Motion-distance decay of the history blend: a reprojection\n"
        "that moves the history fetch far across the frame (256 px\n"
        "or more at full gain) receives no history at all, cutting\n"
        "the smear trails a noisy vector leaves on fast pans. 0\n"
        "keeps the fixed EMA (default). Applies to all RT\n"
        "implementations.\n"
        ""; > = 0.0;
uniform float EFX_AO_CatmullRomHistory < __UNIFORM_SLIDER_FLOAT1 ui_category = "Motion Vectors"; ui_label = "History Sharpening"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Applies a zero-extra-fetch Laplacian sharpen to the\n"
        "validated four-tap, depth-rejected bilinear history.\n"
        "0 preserves the bilinear result; higher values reduce\n"
        "temporal softening. This is not Catmull-Rom filtering.\n"
        ""; > = 0.0;

// Debanding & Dithering group. The Framework pass remains full-screen;
// this toggle adds local processing only within the AO contribution region.
uniform bool EFX_AO_OverrideDD < ui_category = "Debanding & Dithering"; ui_category_toggle = 1; ui_label = "Override Debanding & Dithering"; ui_tooltip =
        "Adds local debanding and dithering within this effect's\n"
        "active region, after the Framework's full-screen pass.\n"
        "Disabled: no local DD is applied.";  ui_category_closed = 1;> = false;
uniform int EFX_AO_DebandMode < ui_category = "Debanding & Dithering"; ui_label = "Debanding System"; ui_type = "combo"; ui_items = "Off\0Standard\0Advanced\0"; ui_tooltip =
        "Per-effect counterpart of the framework's 'Debanding\n"
        "system' selector, applied to this effect's composite\n"
        "output only while 'Override Debanding & Dithering' is\n"
        "enabled. Off costs nothing; Standard runs one neighborhood\n"
        "pass at the resolved sampling quality; Advanced runs two\n"
        "passes, the second at a doubled radius, for wider banding\n"
        "steps.\n"
        ""; > = 0;
uniform float EFX_AO_DebandStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Debanding Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Per-effect counterpart of the framework's 'Debanding\n"
        "strength' slider: how far threshold-accepted neighborhood\n"
        "evidence may pull this effect's output toward the local\n"
        "average. Applies only while 'Override Debanding &\n"
        "Dithering' is enabled.\n"
        ""; > = 0.75;
uniform float EFX_AO_DebandThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Banding Detection Threshold"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.05; ui_tooltip =
        "Per-effect counterpart of the framework's 'Banding\n"
        "detection threshold' slider, in LSB units of the resolved\n"
        "output bit depth: samples within this distance count as\n"
        "banding evidence, anything beyond is preserved as detail.\n"
        "Applies only while 'Override Debanding & Dithering' is\n"
        "enabled.\n"
        ""; > = 1.0;
uniform int EFX_AO_DebandSampling < ui_category = "Debanding & Dithering"; ui_label = "Sampling Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip =
        "Per-effect counterpart of the framework's 'Sampling\n"
        "quality' selector: Performance and Balanced sample 4 taps\n"
        "in one iteration, Quality and Ultra run two iterations (8\n"
        "taps) with Ultra fading acceptance smoothly. Global\n"
        "follows the shared quality level of the 'EchelonFX |\n"
        "Framework' effect. Applies only while 'Override Debanding\n"
        "& Dithering' is enabled.\n"
        ""; > = 4;
uniform int EFX_AO_DitherMode < ui_category = "Debanding & Dithering"; ui_label = "Dithering System"; ui_type = "combo"; ui_items = "Off\0Ordered\0Blue Noise\0"; ui_tooltip =
        "Per-effect counterpart of the framework's 'Dithering\n"
        "system' selector, applied to this effect's composite\n"
        "output after debanding: Off, Ordered (deterministic 8x8\n"
        "Bayer) or Blue Noise (the framework-shared\n"
        "high-pass-ranked dither tile, point-sampled and tiled).\n"
        ""; > = 0;
uniform float EFX_AO_DitherStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Dithering Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Per-effect counterpart of the framework's 'Dithering\n"
        "strength' slider: 1.0 is the classic full-scale dither\n"
        "(+/- 0.5 LSB of the resolved output bit depth). Applies\n"
        "only while 'Override Debanding & Dithering' is enabled.\n"
        ""; > = 1.0;
uniform int EFX_AO_OutputBitDepth < ui_category = "Debanding & Dithering"; ui_label = "Output Bit Depth"; ui_type = "combo"; ui_items = "Auto\06-bit\08-bit\010-bit\016-bit\0"; ui_tooltip =
        "Per-effect counterpart of the framework's 'Output bit\n"
        "depth' selector: Auto resolves through ReShade's runtime\n"
        "macros (reported back-buffer depth, 10 bits on the HDR10\n"
        "encodings, half an FP16 mantissa step on scRGB); the\n"
        "manual entries override the detection. Applies only while\n"
        "'Override Debanding & Dithering' is enabled.\n"
        ""; > = 0;

uniform int EFX_AO_Debug < ui_category = "Debug"; ui_label = "Debug View"; ui_type = "combo"; ui_items = "Normal\0Split Screen A/B\0Raw Effect\0Absolute Difference\0Signed Contribution\0Depth Buffer\0AO / Shadow / Depth\0Indoor/Outdoor Classifier\0Banding Detection\0Debanding Contribution\0Dithering Signal\0"; ui_tooltip =
        "Selects diagnostic views for stored occlusion, shadow\n"
        "contribution, depth, estimator output, and shared\n"
        "debanding/dithering.\n"
        "";  ui_category_closed = 1;> = 0;

// Screen-space shadows with penumbra, marched toward a screen-space light
// direction (relative-depth weighting after the directional visibility idea). A sample that
// sits in front of the receiver depth darkens it proportionally to how close
// its depth is to the receiver, so occluders far from the receiver fade. The
// march core is linear, so the total marched distance is exactly
// EFX_AO_ShadowDistance, while the penumbra half-width grows quadratically
// with marched distance and is dithered by a deterministic per-pixel hash:
// occluder edges soften without temporal flicker. Only depth-visible
// geometry participates; this is not a shadow map. All depth reads go through
// EFX_SampleDepth (ReShade::GetLinearizedDepth under the hood), keeping the
// dynamic loop gradient-free.
float EFX_AO_ShadowTerm(float2 uv, float centerDepth, int samples)
{
    // Zero samples are a neutral, no-shadow request. Keep the sample and
    // direction guards explicit so both denominator floors remain visible to
    // FXC's range analysis and the shader contract audit.
    float shadow = 1.0;
    if (samples <= 0)
    {
        shadow = 1.0;
    }
    else
    {
        float2 dirXY = float2(EFX_AO_ShadowDirectionX, EFX_AO_ShadowDirectionY);
        float dirLen = length(dirXY);
        if (dirLen >= 1.0e-4)
        {
            const float sampleCount = max((float)samples, 1.0);
            const float2 dirUnit = dirXY / max(dirLen, 1.0e-4);
            const float2 perpUnit = float2(-dirUnit.y, dirUnit.x);
            float2 marchStep = dirUnit * (EFX_AO_ShadowDistance / sampleCount);
            float jitter = EFX_RT_IGN(floor(uv / ReShade::PixelSize));
            const float depthWindowFloor = max(centerDepth, 0.02);
            const float strengthShare = EFX_AO_ShadowStrength / sampleCount;
            [loop] for (int i = 1; i <= samples; ++i)
            {
                float fi = (float)i;
                // The penumbra widens quadratically with the marched fraction of
                // Shadow Distance, so its width is independent of the sample
                // count (1.2 = 8 x 0.15 keeps the Balanced eight-sample width).
                const float marchedFrac = fi / sampleCount;
                const float spread = EFX_AO_ShadowDistance * 1.2 * EFX_AO_Penumbra * marchedFrac * marchedFrac;
                float2 sampleUV = uv + marchStep * fi + perpUnit * ((jitter - 0.5) * spread);
                float2 halfTexel = ReShade::PixelSize * 0.5;
                if (sampleUV.x <= halfTexel.x || sampleUV.y <= halfTexel.y
                    || sampleUV.x >= 1.0 - halfTexel.x || sampleUV.y >= 1.0 - halfTexel.y)
                    break;
                float sampleDepth = EFX_SampleDepth(sampleUV);
                float weight = saturate(1.0 - abs(sampleDepth - centerDepth) / depthWindowFloor);
                if (sampleDepth < centerDepth - EFX_AO_Bias)
                    shadow -= strengthShare * weight;
            }
        }
    }
    return saturate(shadow);
}

// Shared AO camera projection keeps deterministic and ray-traced
// reconstruction on the same FOV source. The Framework publishes vertical
// FOV; the axis selector applies to a custom/local FOV.
void EFX_AO_CameraTangentPair(bool frameworkActive, float frameworkFov,
                              out float tanV, out float tanH)
{
    EFX_CameraProjection_TangentPair(
        frameworkActive, frameworkFov,
        EFX_AO_FOVSource, EFX_AO_FieldOfView,
        EFX_AO_FieldOfViewAxis, tanV, tanH);
}

// View Space and Receiver-Tangent retain the depth-relative base radius;
// the latter then applies receiver-normal projection to each screen-space tap.
// Screen Space removes the receiver-depth scale but keeps the conservative cap.
float EFX_AO_RadiusUV(float centerDepth, int positionSpace)
{
    float radius = min(EFX_AO_Radius / max(centerDepth, 0.02), 0.12);
    if (positionSpace == 2)
        radius = min(EFX_AO_Radius, 0.12);
    return radius * EFX_AO_RadiusScaleFactor;
}
// Optional view-space shadow march. It maps the screen-space direction
// through the shared camera tangents, converts the requested UV reach to
// receiver-relative view distance, and uses the selected shared jitter phase.
// The default UV march remains unchanged unless this alternate core is selected.
float EFX_AO_ShadowTermViewSpace(float2 uv, float centerDepth, int samples,
                                 float tanV, float tanH, float rayLengthScale)
{
    float result = 1.0;
    float2 dirXY = float2(EFX_AO_ShadowDirectionX, EFX_AO_ShadowDirectionY);
    const float directionLength = length(dirXY);
    if (!(directionLength < 1.0e-4))
    {
        float3 lightDirection = EFX_SafeNormalize(float3(dirXY.x * tanH, -dirXY.y * tanV, 0.0));
        float rayLength = EFX_AO_ShadowDistance * 2.0 * max(centerDepth, 0.02)
            * length(float2(dirXY.x * tanH, dirXY.y * tanV))
            * rcp(max(directionLength, EFX_EPSILON)) * rayLengthScale;
        float2 pixelPos = floor(uv / ReShade::PixelSize);
        float jitterPhase = EFX_RT_IGN(pixelPos);
        if (EFX_AO_ShadowBlueNoise)
        {
            float bnRank = 0.0;
            float bnOffset = 0.0;
            float bnFramePhase = EFX_RT_TemporalFramePhase(64.0);
            EFX_RT_BNRankOffset(pixelPos, bnFramePhase, bnRank, bnOffset);
            jitterPhase = frac(bnRank + bnOffset);
        }
        float binaryOcclusion = 0.0;
        float softTransmittance = 1.0;
        EFX_RT_ScreenShadowMarch(uv, centerDepth, lightDirection, rayLength, samples,
                                 EFX_AO_ShadowThickness, tanV, tanH, jitterPhase,
                                 EFX_AO_ShadowPenumbraSpan,
                                 binaryOcclusion, softTransmittance);
        result = lerp(1.0, softTransmittance, EFX_AO_ShadowStrength);
    }
    return result;
}

// Bounded fast arccosine of the GTAO port (the adaptive-thickness reference's GTAO_FastACos,
// polynomial form; the reference's SM4 bit-trick sqrt path falls back to the
// plain sqrt on the SM3-compatible branch, which is the form kept here). The
// sqrt argument is floored at zero so rounding past the unit interval cannot
// produce a NaN.
float EFX_AO_FastACos(float inX)
{
    float x = abs(inX);
    float res = -0.156583 * x + 1.57079632679;
    res *= sqrt(max(1.0 - x, 0.0));
    return (inX >= 0.0) ? res : 3.14159265359 - res;
}

// ---------------------------------------------------------------------------
// Hi-Z pyramid generation (the stochastic AO lineage). Six passes
// run before the estimate pass: the first writes the full-resolution
// linearized depth verbatim (and, as its MRT second target, the
// edge-preserving smoothed normal when Normal Smoothing is enabled), then
// each reduction pass samples the 2x2 neighborhood of the previous mip and
// keeps the minimum (the conservative floor the Hi-Z traversal leaps
// across). The separate-texture form (not a single MipLevels=6 texture
// with GenerateMipMaps) follows the reference: ReShade's auto-mip uses
// box-average, not min-reduction.
// ---------------------------------------------------------------------------
// Resolved pyramid-consumer predicate (uniform-coherent, evaluated in the
// prepasses): the shared Hi-Z pyramid's only consumers are the Hi-Z
// Visibility Rays implementation (RT impl 4 and its temporal Hi-Z sibling 6,
// under the resolved Ray Tracing switch) and the GTAO far-field mip taps
// behind the Far-Field Mip Sampling toggle (which live only in the
// deterministic GTAO dispatch - implementations 5-8 with the resolved Ray
// Tracing switch OFF; the RT branch runs its own estimators instead). When
// every EFX_RT_HiZSample call site is dynamically dead, the pyramid contents
// provably cannot reach any output and the six generation passes write a
// constant 0 instead of walking the reduction chain (uniforms are
// per-frame constant: a consumer activating re-enables regeneration on
// that same frame, and the prepasses run before the estimate pass in the
// technique, so the estimate still reads same-frame fresh data).
bool EFX_AO_EstimatorBypassed()
{
    bool bypassed = false;
    // Keep reduced/full estimate passes alive when Shadow Casting is enabled.
    if (!((EFX_AO_Strength > 0.0 && EFX_AO_Intensity > 0.0)
        || (EFX_AO_Shadows && EFX_AO_ShadowStrength > 0.0
            && EFX_AO_ShadowDistance > 0.0)))
    {
        const float4 fw0 = EFX_Kernel_Texel(0);
        const float4 fw2 = EFX_Kernel_Texel(2);
        const bool frameworkActive = EFX_Kernel_FrameworkActive(fw0, EFX_AO_FrameCount);
        const int debugMode = EFX_Kernel_Debug(EFX_AO_Debug, frameworkActive, (int)fw2.a);
        bypassed = debugMode != 6;
    }
    return bypassed;
}

// The smoothed normal feeds the GTAO receiver normals (implementations 5-8),
// the ray-traced estimator's normal approximation and the Receiver-Tangent
// footprint; the ring estimators and HBAO+ in View Space without ray tracing
// never read it, so the prepass is skipped for them.
bool EFX_AO_SmoothedNormalConsumed()
{
    if (EFX_AO_NormalSmoothing <= 0.0)
        return false;
    // The smoothed normals are read only by a running estimator; a bypassed
    // estimator (no AO, no shadows, no raw-AO diagnostic) must not run the
    // full-screen normal prepass (the same fold EFX_AO_PyramidConsumed
    // applies to the mip-0 pyramid half of the pass).
    if (EFX_AO_EstimatorBypassed())
        return false;
    if (EFX_AO_Implementation >= 5 && EFX_AO_Implementation <= 8)
        return true;
    if (EFX_AO_PositioningSpace == 1)
        return true;
    if (EFX_AO_OverrideRT)
        return true;
    const float4 EFX_FW0 = EFX_Kernel_Texel(0);
    const bool frameworkActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_AO_FrameCount);
    return frameworkActive && EFX_Kernel_Texel(7).x > 0.5;
}

bool EFX_AO_PyramidConsumed()
{
    const float4 EFX_FW0 = EFX_Kernel_Texel(0);
    const bool frameworkActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_AO_FrameCount);
    bool rtEnabled = EFX_AO_OverrideRT;
    if (frameworkActive && !EFX_AO_OverrideRT)
    {
        const float4 frameworkRT = EFX_Kernel_Texel(7);
        rtEnabled = frameworkRT.x > 0.5;
    }

    bool consumed = false;
    if (EFX_AO_GTAOFarFieldMips > 0 && !rtEnabled
        && EFX_AO_Implementation >= 5 && EFX_AO_Implementation <= 8)
        consumed = true;
    else
        consumed = rtEnabled && (EFX_AO_RTImplementation == 4 || EFX_AO_RTImplementation == 6);
    // The pyramid is read only by a running estimator; a bypassed estimator
    // (no AO, no shadows, no raw-AO diagnostic) must not rebuild it.
    return consumed && !EFX_AO_EstimatorBypassed();
}
float EFX_AO_ReduceHiZ(float2 uv, sampler2D prevMip, int prevLevel)
{
    float result = 0.0;
    if (EFX_AO_PyramidConsumed())
    {
        float scale = pow(2.0, (float)prevLevel);
        float2 prevTexel = ReShade::PixelSize * scale;
        float2 o = prevTexel * 0.25;
        float d0 = tex2Dlod(prevMip, float4(uv + float2(-o.x, -o.y), 0.0, 0.0)).r;
        float d1 = tex2Dlod(prevMip, float4(uv + float2( o.x, -o.y), 0.0, 0.0)).r;
        float d2 = tex2Dlod(prevMip, float4(uv + float2(-o.x,  o.y), 0.0, 0.0)).r;
        float d3 = tex2Dlod(prevMip, float4(uv + float2( o.x,  o.y), 0.0, 0.0)).r;
        result = min(min(d0, d1), min(d2, d3));
    }
    return result;
}
// Depth prefilter pass (the prefiltered-depth lineage's first pass): writes
// the linearized depth to the shared pyramid's mip 0 and, through the MRT
// second target, the edge-preserving smoothed normal. The smoothing
// reconstructs four cross-section normals from the center plus the four
// axis pairs and four diagonal pairs (9 depth taps total: the center plus
// 8 neighbors) and blends them weighted by each pair's depth agreement
// with the center - only same-surface pairs contribute, so flat and curved
// surfaces smooth while silhouette edges keep the surviving axis' hard
// normal (the bilateral edge preservation). The whole normal half sits
// behind the uniform Normal Smoothing slider: at 0 (the default) the eight
// neighbor fetches never execute and the target writes the no-data

void EFX_AO_GenerateHiZMip0PS(float4 pos : SV_Position, float2 uv : TEXCOORD,
                              out float depthOut : SV_Target0,
                              out float2 normalOut : SV_Target1)
{
    // Pyramid-consumer gate: with no live consumer the mip-0 depth cannot
    // reach any output - write the deterministic 0 instead of fetching the
    // full-resolution depth (the smoothed-normal MRT below keeps its own
    // Normal Smoothing gate and samples the depth buffer directly, so it
    // keeps reading the true center depth, not the gated target value).
    // The center-depth fetch itself folds into the same gate union: in the
    // default configuration (no pyramid consumer, Normal Smoothing 0) both
    // consumers of centerDepthRaw are dead (depthOut is forced to 0, the
    // smoothing branch returns before reading dC), so the fetch was a dead
    // full-screen depth read on every frame (bit-identical: the value is
    // never consumed there).
    const bool pyramidConsumed = EFX_AO_PyramidConsumed();
    const bool smoothedNormalNeeded = EFX_AO_SmoothedNormalConsumed();
    const bool mip0DepthNeeded = pyramidConsumed || smoothedNormalNeeded;
    float centerDepthRaw = mip0DepthNeeded ? EFX_SampleDepth(uv) : 0.0;
    depthOut = pyramidConsumed ? centerDepthRaw : 0.0;
    normalOut = float2(2.0, 2.0); // the octahedral no-data sentinel
    if (!smoothedNormalNeeded) return;
    const float2 px = ReShade::PixelSize;
    const float2 uvCenter = EFX_ClampUV(uv);
    const float2 uvL = EFX_ClampUV(uvCenter - float2(px.x, 0.0));
    const float2 uvR = EFX_ClampUV(uvCenter + float2(px.x, 0.0));
    const float2 uvU = EFX_ClampUV(uvCenter - float2(0.0, px.y));
    const float2 uvD = EFX_ClampUV(uvCenter + float2(0.0, px.y));
    const float2 uvTL = EFX_ClampUV(uvCenter - px);
    const float2 uvBR = EFX_ClampUV(uvCenter + px);
    const float2 uvTR = EFX_ClampUV(uvCenter + float2(px.x, -px.y));
    const float2 uvBL = EFX_ClampUV(uvCenter + float2(-px.x, px.y));

    // Pair every neighbor depth with its own screen coordinate. Reusing the
    // center UV for both endpoints collapses each cross-section onto one ray.
    const float dC = centerDepthRaw;
    const float dL = EFX_SampleDepth(uvL);
    const float dR = EFX_SampleDepth(uvR);
    const float dU = EFX_SampleDepth(uvU);
    const float dD = EFX_SampleDepth(uvD);
    const float dTL = EFX_SampleDepth(uvTL);
    const float dBR = EFX_SampleDepth(uvBR);
    const float dTR = EFX_SampleDepth(uvTR);
    const float dBL = EFX_SampleDepth(uvBL);
    const float4 EFX_FW0 = EFX_Kernel_Texel(0);
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_AO_FrameCount);
    const float4 EFX_FW7RT = (EFX_FWActive && EFX_AO_FOVSource == 0)
        ? EFX_Kernel_Texel(7) : 0.0.xxxx;
    float smTanV, smTanH;
    EFX_AO_CameraTangentPair(EFX_FWActive, EFX_FW7RT.z, smTanV, smTanH);

    // Reconstruct each 3D position once and reuse it across every pair.
    const float3 pC = EFX_RT_ViewPos(uvCenter, dC, smTanV, smTanH);
    const float3 pL = EFX_RT_ViewPos(uvL, dL, smTanV, smTanH);
    const float3 pR = EFX_RT_ViewPos(uvR, dR, smTanV, smTanH);
    const float3 pU = EFX_RT_ViewPos(uvU, dU, smTanV, smTanH);
    const float3 pD = EFX_RT_ViewPos(uvD, dD, smTanV, smTanH);
    const float3 pTL = EFX_RT_ViewPos(uvTL, dTL, smTanV, smTanH);
    const float3 pBR = EFX_RT_ViewPos(uvBR, dBR, smTanV, smTanH);
    const float3 pTR = EFX_RT_ViewPos(uvTR, dTR, smTanV, smTanH);
    const float3 pBL = EFX_RT_ViewPos(uvBL, dBL, smTanV, smTanH);

    // The receiver-relative agreement window reduces contributions from
    // pairs that cross a depth discontinuity.
    const float agree = max(EFX_AO_DepthFalloff * max(dC, 0.05), 1.0e-3);
    float3 nAccum = 0.0.xxx;
    float wAccum = 0.0;
    [unroll] for (int pair = 0; pair < 4; ++pair)
    {
        float dA, dB;
        float3 pA, pB;
        if (pair == 0)      { dA = dL;  dB = dR;  pA = pL;  pB = pR; }
        else if (pair == 1) { dA = dU;  dB = dD;  pA = pU;  pB = pD; }
        else if (pair == 2) { dA = dTL; dB = dBR; pA = pTL; pB = pBR; }
        else                { dA = dTR; dB = dBL; pA = pTR; pB = pBL; }

        // Normalize each pair before weighting so depth-gradient magnitude
        // cannot dominate the blend; exact-zero pairs contribute no direction.
        const float3 pairCross = cross(pC - pA, pB - pC);
        const float pairCross2 = dot(pairCross, pairCross);
        const float3 nPair = (pairCross2 > 0.0)
            ? pairCross * rsqrt(pairCross2) : 0.0.xxx;
        const float wPair = exp2(-(abs(dA - dC) + abs(dB - dC)) / agree);
        nAccum += nPair * wPair;
        wAccum += wPair;
    }

    // Fall back to the four-axis differential when pair evidence is absent
    // or cancels; the shared helper supplies its camera-facing degenerate case.
    const float3 smoothed = (wAccum > 1.0e-4 && dot(nAccum, nAccum) > 0.0)
        ? EFX_SafeNormalize(nAccum)
        : EFX_RT_NormalFromPositions(pC, pL, pR, pU, pD);
    normalOut = EFX_RT_OctEncode(smoothed);
}
float EFX_AO_ReduceHiZMip1PS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target { return EFX_AO_ReduceHiZ(uv, EFX_RT_HiZMip0Point, 0); }
float EFX_AO_ReduceHiZMip2PS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target { return EFX_AO_ReduceHiZ(uv, EFX_RT_HiZMip1Point, 1); }
float EFX_AO_ReduceHiZMip3PS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target { return EFX_AO_ReduceHiZ(uv, EFX_RT_HiZMip2Point, 2); }
float EFX_AO_ReduceHiZMip4PS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target { return EFX_AO_ReduceHiZ(uv, EFX_RT_HiZMip3Point, 3); }
float EFX_AO_ReduceHiZMip5PS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target { return EFX_AO_ReduceHiZ(uv, EFX_RT_HiZMip4Point, 4); }

// Smoothed-normal prepass fetch (the shared read for the GTAO and
// ray-traced estimator substitutions): one textual fetch site, so the two
// mutually exclusive estimator branches never duplicate the sampler
// expression (the redundant-sample policy).
float3 EFX_AO_SmoothedNormalAt(float2 uv)
{
    float2 smOct = tex2Dlod(EFX_AO_SmoothedNormalsPoint, float4(EFX_ClampUV(uv), 0.0, 0.0)).rg;
    return EFX_RT_OctDecode(smOct);
}

// ---------------------------------------------------------------------------
// Shared GTAO slice estimator (the Ground-Truth / Thickness-Aware Bitmask /
// Solid-Angle / Multi-Layer implementations' common core, extracted so the
// Multi-Layer implementation can run it twice at two radii over one shared

// inline block - the GTAO quality ladder, the radius/falloff mapping, the
// horizon march with round()-snapped screen offsets, the per-implementation
// integration (arc integral / bitmask wedge union / solid-angle span) and
// the per-lineage slice normalization - plus two opt-in extensions that
// default to bit-identical behavior:
//   - Far-Field Mip Sampling (the prefiltered-depth lineage's mip-chain
//     sampling): horizon taps more than four pixels from the receiver fetch
//     the shared Hi-Z min-depth pyramid at the matching level, with a
//     level-scaled confidence attenuating the conservative-nearest horizon.
//   - The bent-normal accumulation (the arc-integral implementations 5 and
//     7): per slice, the unoccluded arc's midpoint direction weighted by
//     the arc's angular span and the slice's projected normal length - the
//     average least-occluded direction, the standard AO byproduct the
//     Lighting-family bent-normal bus publishes. The bitmask core (impl 6,
//     and both layers of impl 8) has no arc to integrate; it and any
//     degenerate accumulation fall back to the geometric receiver normal.
// Parameters: uv/centerDepth locate the receiver; radiusUV is the (already
// quality- and implementation-scaled) screen-space radius;
// gtaoFalloffFractionInput the GTAO Radius Falloff fraction (the radial
// distance weight band, independent of the shared Depth Falloff window);
// tanVG/tanHG/posCG/vsNormal the caller's camera model and (optionally
// smoothed) receiver normal; quality drives the slice x step ladder;
// edgeComplexity the adaptive policy's probe; asTargetMs/asMinRatio the
// caller's resolved frame-time guard budgets. Returns the occlusion in
// [0,1]; bentNormal carries the least-occluded direction.
// ---------------------------------------------------------------------------
float EFX_AO_GTAOVisibility(float2 uv, float centerDepth, float radiusUV, float gtaoFalloffFractionInput,
                            float2 gtaoNoise, float tanVG, float tanHG, float3 posCG, float3 vsNormal,
                            int quality, float edgeComplexity, int samplingPolicy,
                            float asTargetMs, float asMinRatio,
                            out float3 bentNormal)
{
    bentNormal = vsNormal;
    float2 pxG = ReShade::PixelSize;
    // GTAO quality tiers: slices x steps 2x2 / 3x3 / 9x3 / 9x9
    // (dual-direction sampling makes the tap count twice the
    // slice x step product; Ultra peaks at 162 depth taps plus
    // the 5-tap normal reconstruction - the reference's own
    // Ultra budget).
    int gtaoSlices;
    int gtaoSteps;
    if (quality == 0)      { gtaoSlices = 2; gtaoSteps = 2; }
    else if (quality == 1) { gtaoSlices = 3; gtaoSteps = 3; }
    else if (quality == 2) { gtaoSlices = 9; gtaoSteps = 3; }
    else                   { gtaoSlices = 9; gtaoSteps = 9; }
    // The caller passes the estimate pass's resolved policy (the shared
    // override contract): re-resolving the framework state here cost two
    // extra control-texel fetches per invocation - twice that under the
    // Multi-Layer dispatch, which runs this core twice. The frame-time guard
    // budgets ride the same contract (resolved once in the estimate pass).
    // Adapt both azimuthal slices and radial steps. This reduces the
    // quadratic worst-case workload under spatial or frame-time pressure,
    // while Fixed Quality preserves the requested grid exactly.
    gtaoSlices = max(EFX_AdaptiveSampleCount(gtaoSlices, 1, samplingPolicy,
        edgeComplexity,
        EFX_AO_FrameTimeMs, asTargetMs, asMinRatio), 1);
    gtaoSteps = max(EFX_AdaptiveSampleCount(gtaoSteps, 1, samplingPolicy,
        edgeComplexity,
        EFX_AO_FrameTimeMs, asTargetMs, asMinRatio), 1);
    // The quality ladder and adaptive resolver request at least one sample;
    // retain an explicit floor at every arithmetic denominator as well so
    // FXC can prove the division is defined after inlining this helper.
    const float gtaoSliceCount = max((float)gtaoSlices, 1.0);
    const float gtaoStepCount = max((float)gtaoSteps, 1.0);
    // View size of one screen pixel at the receiver depth (the
    // reference's NDCToViewMul_x_PixelSize * viewspaceZ).
    float2 pixelViewSize = float2(2.0 * tanHG, 2.0 * tanVG) * pxG * max(centerDepth, 1.0e-3);
    float effectRadius = radiusUV * 2.0 * tanVG * max(centerDepth, 0.02);
    // GTAO Radius Falloff is a dimensionless fraction of the effect
    // radius. The weight band spans R*(1-f) to R and fades to zero at
    // the disc edge. It is independent of the shared receiver-scaled
    // view-depth Depth Falloff window.
    float falloffFraction = clamp(gtaoFalloffFractionInput, 0.01, 1.0);
    float falloffRange = max(falloffFraction * effectRadius, 1.0e-6);
    float falloffMul = -1.0 / falloffRange;
    float falloffFrom = effectRadius * (1.0 - falloffFraction);
    float falloffAdd = falloffFrom / falloffRange + 1.0;
    float visibilityG = 0.0;
    // The multi-contact AO solid-angle lineage's weighted-normalization
    // denominator (the reference's sliceweight accumulator):
    // impl 7 divides by the SUM of the per-slice projected
    // normal lengths, not by the slice count (see the post-loop
    // normalization below).
    float slicesumW = 0.0;
    float screenspaceRadius = effectRadius / max(pixelViewSize.x, 1.0e-6);
    // The reference's sub-10-pixel-radius micro-visibility bias:
    // kernels below ~10 pixels cannot resolve contact geometry,
    // so the estimate gains a small unoccluded floor instead of
    // collapsing to a hard zero. GTAO-core placements only
    // (impls 5/6, plus the Multi-Layer GTAO composition 8 whose two
    // layers each run this core): the bias is a pre-loop additive that
    // the reference itself divides by the slice count. The multi-contact AO
    // solid-angle lineage (impl 7) has no such bias in its
    // reference, and the weighted normalization below would
    // scale a pre-loop additive incoherently, so impl 7 skips
    // it entirely.
    if (EFX_AO_Implementation != 7)
        visibilityG += saturate((10.0 - screenspaceRadius) * 0.01) * 0.5;
    float minS = 1.3 / max(screenspaceRadius, 1.0e-3);
    float2 noise2G = gtaoNoise;
    float3 viewVecG = EFX_SafeNormalize(-posCG);
    // Bent-normal accumulation (the arc-integral implementations): the
    // per-slice unoccluded arc's midpoint direction in the slice plane,
    // weighted by the arc's angular span and the slice's projected normal
    // length - the average least-occluded direction.
    float3 bentAccum = 0.0.xxx;
    [loop] for (int slice = 0; slice < gtaoSlices; ++slice)
    {
        float sliceK = ((float)slice + noise2G.x) / gtaoSliceCount;
        float phi = sliceK * 3.14159265359;
        float sinPhi = sin(phi);
        float cosPhi = cos(phi);
        float2 omega = float2(cosPhi, -sinPhi) * screenspaceRadius;
        if (EFX_AO_PositioningSpace == 1)
            omega *= EFX_CameraProjection_TangentFootprintScale(vsNormal, omega);
        float3 directionVec = float3(cosPhi, sinPhi, 0.0);
        float3 orthoDirectionVec = directionVec - (dot(directionVec, viewVecG) * viewVecG);
        float3 axisVec = EFX_SafeNormalize(cross(orthoDirectionVec, viewVecG));
        float3 projectedNormalVec = vsNormal - axisVec * dot(vsNormal, axisVec);
        float signNorm = sign(dot(orthoDirectionVec, projectedNormalVec));
        float projectedLength = length(projectedNormalVec);
        float cosNorm = saturate(dot(projectedNormalVec, viewVecG) / max(projectedLength, 1.0e-5));
        float n = signNorm * EFX_AO_FastACos(cosNorm);
        if (EFX_AO_Implementation == 5 || EFX_AO_Implementation == 7)
        {
            // ---------------------------------------------------------
            // Ground-Truth GTAO core: horizon march + arc or
            // solid-angle integration (the adaptive-thickness reference's horizon-arc form
            // for impl 5; the multi-contact AO AO_TYPE=1 form
            // for impl 7).
            // ---------------------------------------------------------
            float lowHorizonCos0 = cos(n + 1.57079632679);
            float lowHorizonCos1 = cos(n - 1.57079632679);
            float horizonCos0 = lowHorizonCos0;
            float horizonCos1 = lowHorizonCos1;
            for (int stepG = 0; stepG < gtaoSteps; ++stepG)
            {
                float stepBaseNoise = (float)(slice + stepG * gtaoSteps) * 0.6180339887;
                float stepNoise = frac(noise2G.y + stepBaseNoise);
                float sG = ((float)stepG + stepNoise) / gtaoStepCount;
                sG = sG * sG; // SampleDistributionPower 2.0 (exact square form)
                sG += minS;
                float2 sampleOffset = round(sG * omega) * pxG;
                float2 sampleScreenPos0 = uv + sampleOffset;
                float2 sampleScreenPos1 = uv - sampleOffset;
                // Far-field mip sampling (opt-in, the prefiltered-depth
                // lineage): taps beyond four pixels fetch the shared Hi-Z
                // min-depth pyramid at the level matching their pixel
                // stride. The min reduction is the conservative
                // nearest-surface horizon - it can only darken the cell's
                // horizon - so a level-scaled confidence attenuates the
                // far taps' weight to compensate (level 1 keeps full
                // weight, each further level sheds 1/(1+0.25*(level-1))).
                // The selection is resolved BEFORE any fetch so a far tap
                // consumes exactly one depth sample (the shipped order
                // fetched the full-resolution texel first and overwrote it
                // on the mip path - two fetches where one suffices; the
                // consumed value per path is unchanged).
                float mipConf = 1.0;
                bool useFarMipG = false;
                int lodG = 1;
                if (EFX_AO_GTAOFarFieldMips > 0)
                {
                    // Convert the UV offset to pixel units before measuring
                    // the stride, keeping mip selection aspect-ratio aware.
                    float distPix = length(sampleOffset / max(pxG, float2(1.0e-6, 1.0e-6)));
                    if (distPix > 4.0)
                    {
                        lodG = (int)clamp(log2(distPix) - 2.0, 1.0, 5.0);
                        useFarMipG = true;
                        // Confidence-Weighted (1) sheds 1/(1+0.25*(level-1)) per
                        // level; Unattenuated (2) keeps every mip tap at full weight.
                        if (EFX_AO_GTAOFarFieldMips == 1)
                            mipConf = 1.0 / (1.0 + (float)(lodG - 1) * 0.25);
                    }
                }
                float sampleDepth0 = useFarMipG ? EFX_RT_HiZSample(sampleScreenPos0, lodG) : EFX_SampleDepth(sampleScreenPos0);
                float sampleDepth1 = useFarMipG ? EFX_RT_HiZSample(sampleScreenPos1, lodG) : EFX_SampleDepth(sampleScreenPos1);
                float3 samplePos0 = EFX_RT_ViewPos(sampleScreenPos0, sampleDepth0, tanVG, tanHG);
                float3 samplePos1 = EFX_RT_ViewPos(sampleScreenPos1, sampleDepth1, tanVG, tanHG);
                float3 sampleDelta0 = samplePos0 - posCG;
                float3 sampleDelta1 = samplePos1 - posCG;
                // Reuse each tap's raw distance for both falloff and
                // horizon normalization. Only the direction denominator needs
                // the epsilon floor; the falloff retains the unfloored length.
                float sampleDist0 = length(sampleDelta0);
                float sampleDist1 = length(sampleDelta1);
                // Depth Bias reaches this core as a view-depth push of each
                // tap away from the receiver before its horizon cosine (the
                // view-space form of the ring's depth offset; 0 keeps the
                // exact comparison).
                sampleDelta0.z += EFX_AO_Bias;
                sampleDelta1.z += EFX_AO_Bias;
                float3 sampleHorizonVec0 = sampleDelta0 / max(sampleDist0, 1.0e-5);
                float3 sampleHorizonVec1 = sampleDelta1 / max(sampleDist1, 1.0e-5);
                float weight0 = saturate(sampleDist0 * falloffMul + falloffAdd) * mipConf;
                float weight1 = saturate(sampleDist1 * falloffMul + falloffAdd) * mipConf;
                float shc0 = dot(sampleHorizonVec0, viewVecG);
                float shc1 = dot(sampleHorizonVec1, viewVecG);
                shc0 = lerp(lowHorizonCos0, shc0, weight0);
                shc1 = lerp(lowHorizonCos1, shc1, weight1);
                horizonCos0 = max(horizonCos0, shc0);
                horizonCos1 = max(horizonCos1, shc1);
            }
            projectedLength = lerp(projectedLength, 1.0, 0.05);
            float h0 = -EFX_AO_FastACos(horizonCos1);
            float h1 = EFX_AO_FastACos(horizonCos0);
            // Bent-normal accumulation (the arc-integral lineages): the
            // unoccluded arc [h0, h1]'s midpoint direction in the slice
            // plane, weighted by the arc's angular span and the slice's
            // projected normal length.
            float3 sliceSide = EFX_SafeNormalize(orthoDirectionVec);
            float midH = (h0 + h1) * 0.5;
            bentAccum += (viewVecG * cos(midH) + sliceSide * sin(midH)) * max(h1 - h0, 0.0) * projectedLength;
            if (EFX_AO_Implementation == 7)
            {
                // Solid-Angle GTAO (the multi-contact AO
                // AO_TYPE=1 lineage): integrates the horizon
                // angle subtended directly as (h1 - h0) / PI
                // instead of the cosine-weighted arc form.
                // Smoother, less contrasty AO; faster (no
                // sin/cos of h in the integration). The
                // reference normalizes by the sum of the
                // per-slice projected normal lengths (its
                // sliceweight accumulator), so the projected
                // length weights the denominator as well as the
                // numerator - the suite's 5% floor (applied
                // above) keeps that denominator bounded away
                // from zero on grazing slices.
                visibilityG += projectedLength * (h1 - h0) * 0.31830988618; // 1/PI
                slicesumW += projectedLength;
            }
            else
            {
                float iarc0 = (cosNorm + 2.0 * h0 * sin(n) - cos(2.0 * h0 - n)) * 0.25;
                float iarc1 = (cosNorm + 2.0 * h1 * sin(n) - cos(2.0 * h1 - n)) * 0.25;
                visibilityG += projectedLength * (iarc0 + iarc1);
            }
        }
        else
        {
            // ---------------------------------------------------------
            // Thickness-Aware Bitmask GTAO core (the bounded-filter AO /
            // bitmask-GTAO lineage): each sample marks the angular
            // WEDGE between its front horizon and its assumed back
            // face (the occluder pushed EFX_AO_GTAOThickness view
            // units away from the camera along the view ray), and
            // the slice visibility is 1 - projectedLength x (the
            // union of those wedges over a 32-sector half-circle).
            // A thin occluder therefore blocks only its own angular
            // thickness (light passes behind it) while a large
            // thickness converges to the classic solid-horizon
            // coverage. The sector union runs as two integer-valued
            // float bitmaps (< 2^16, exact in fp32) with pure
            // floor/exp2 arithmetic - the SM3-safe replacement for
            // the references' uint bitfield ops (ps_3_0 has no
            // shift/mask/countbits integer ALU); each sector is
            // counted on first touch only, so overlapping wedges
            // union instead of stacking. The GTAO Radius Falloff
            // band shrinks a wedge toward its midpoint as the
            // sample leaves the radius band, and the sky (never an
            // occluder) collapses its wedge to zero width - the
            // same skip the references apply to far-plane samples.
            // Documented deviations from the references: the
            // radius-bounded round()-snapped stride replaces
            // the bounded-filter AO lineage's dead-radius fullscreen t*t march (the shared
            // view-relative radius semantics), the suite's 5%
            // projected-length floor keeps grazing slices from
            // vanishing (the shared normalization), and the GTAO
            // FinalValuePower/0.03-floor response shaping does not
            // apply (uniform-arc coverage is this lineage's
            // response, not a horizon integral).
            // ---------------------------------------------------------
            float maskLo = 0.0;
            float maskHi = 0.0;
            float covered = 0.0;
            for (int stepG = 0; stepG < gtaoSteps; ++stepG)
            {
                float stepBaseNoise = (float)(slice + stepG * gtaoSteps) * 0.6180339887;
                float stepNoise = frac(noise2G.y + stepBaseNoise);
                float sG = ((float)stepG + stepNoise) / gtaoStepCount;
                sG = sG * sG; // the shared front-loaded distribution
                sG += minS;
                float2 sampleOffset = round(sG * omega) * pxG;
                // Far-field mip selection (opt-in, shared with the arc
                // core above): the pixel stride of this tap selects the
                // pyramid level; the level-scaled confidence attenuates
                // the wedge weight.
                float mipConf = 1.0;
                bool useMip = false;
                int lodG = 1;
                if (EFX_AO_GTAOFarFieldMips > 0)
                {
                    // Convert the UV offset to pixel units before measuring
                    // the stride, keeping mip selection aspect-ratio aware.
                    float distPix = length(sampleOffset / max(pxG, float2(1.0e-6, 1.0e-6)));
                    if (distPix > 4.0)
                    {
                        lodG = (int)clamp(log2(distPix) - 2.0, 1.0, 5.0);
                        if (EFX_AO_GTAOFarFieldMips == 1)
                            mipConf = 1.0 / (1.0 + (float)(lodG - 1) * 0.25);
                        useMip = true;
                    }
                }
                [unroll] for (int side = 0; side < 2; ++side)
                {
                    float sideSign = (side == 0) ? 1.0 : -1.0;
                    float2 sampleScreenPos = uv + sampleOffset * sideSign;
                    float sampleDepth = useMip ? EFX_RT_HiZSample(sampleScreenPos, lodG) : EFX_SampleDepth(sampleScreenPos);
                    float3 samplePos = EFX_RT_ViewPos(sampleScreenPos, sampleDepth, tanVG, tanHG);
                    float3 sampleDelta = samplePos - posCG;
                    float sampleDist = length(sampleDelta);
                    // The wedge the sample subtends: from the front
                    // horizon (the visible surface point) to the
                    // assumed back face (the thickness push-out).
                    // Keep the denominator strictly positive on the only path that divides.
                    float3 frontDir = (sampleDist > 1.0e-5)
                        ? sampleDelta / sampleDist : 0.0.xxx;
                    float3 backDelta = sampleDelta - viewVecG * EFX_AO_GTAOThickness;
                    float3 backDir = backDelta / max(length(backDelta), 1.0e-5);
                    float phiF = EFX_AO_FastACos(saturate(dot(frontDir, viewVecG)));
                    float phiB = EFX_AO_FastACos(saturate(dot(backDir, viewVecG)));
                    // Arc mapping (the bitmask-GTAO lineage's form): the slice's
                    // signed normal angle n (defined here with the opposite sign
                    // convention to the lineage's N_angle - the lineage defines
                    // N_angle = -sign(dot(projN, T)) * acos(cosN) where T is the
                    // slice tangent; EchelonFX's n = +sign(dot(orthoDir, projN)) *
                    // FastACos(cosNorm) with orthoDir == T, so n_EFX = -N_angle.
                    // The signed-angle form below preserves the slice wedge
                    // orientation for tilted and grazing receiver normals.
                    float2 extent = saturate(((sideSign * -float2(phiF, phiB)) + n + 1.57079632679) / 3.14159265359);
                    float weight = (sampleDepth >= EFX_RT_SKY_Z)
                        ? 0.0
                        : saturate(sampleDist * falloffMul + falloffAdd) * mipConf;
                    float wedgeMid = (extent.x + extent.y) * 0.5;
                    float2 wedge = lerp(float2(wedgeMid, wedgeMid), extent, weight);
                    // Sorted edges: smoothstep never receives
                    // reversed or equal inputs.
                    wedge = smoothstep(0.0, 1.0, float2(min(wedge.x, wedge.y), max(wedge.x, wedge.y)));
                    // Quantize onto the 32 sectors and union the
                    // span (the references' start/len quantization
                    // in float arithmetic). The span is based on
                    // the CLAMPED start: a degenerate wedge at the
                    // extreme edge (wedge == 1.0, zero length)
                    // clamps its floor to 31 and then yields

                    // (floor(1.0 * 32) = 32 + ceil(0) = 32) marked
                    // sector 31 covered for a zero-width wedge
                    // (spurious occlusion at the grazing extreme).
                    // Non-degenerate wedges (floor <= 31) are

                    int startSector = (int)min(floor(wedge.x * 32.0), 31.0);
                    int endSector = (int)min(startSector + ceil((wedge.y - wedge.x) * 32.0), 32.0);
                    // The D3D11 compiler emits X3557 and forces this local
                    // accumulator loop to unroll. A fixed 32-sector bound makes
                    // that behavior explicit; the wedge guard preserves the
                    // original active [startSector, endSector) range and order.
                    [unroll] for (int sector = 0; sector < 32; ++sector)
                    {
                        if (sector >= startSector && sector < endSector)
                        {
                            float hi = step(15.5, (float)sector);
                            float sectorBit = exp2((float)sector - hi * 16.0);
                            float mask = (hi < 0.5) ? maskLo : maskHi;
                            float q = floor(mask * rcp(max(sectorBit, EFX_EPSILON)));
                            float bit = q - 2.0 * floor(q * 0.5);
                            covered += 1.0 - bit;
                            float newMask = mask + sectorBit * (1.0 - bit);
                            maskLo = (hi < 0.5) ? newMask : maskLo;
                            maskHi = (hi < 0.5) ? maskHi : newMask;
                        }
                    }
                }
            }
            // Slice visibility (the references' normalization): a
            // slice whose normal projects fully onto the plane
            // sees occlusion = projectedLength x covered/32; the
            // suite's 5% floor toward the full hemisphere keeps
            // grazing slices from vanishing (the shared
            // normalization the Ground-Truth GTAO core applies).
            visibilityG += 1.0 - lerp(projectedLength, 1.0, 0.05) * (covered * 0.03125);
        }
    }
    // Slice normalization per lineage: the GTAO arc-integral
    // (impl 5) and the bitmask (impl 6) divide by the slice
    // count (their references' form, the adaptive-thickness reference's
    // horizon estimator visibility *= rcp(sliceCount)); the multi-contact AO solid-angle
    // lineage (impl 7) divides by the accumulated projected
    // normal lengths (the reference's slicesum - the weighted
    // mean that makes a grazing slice contribute proportionally
    // less through its denominator too, not just its numerator).
    visibilityG *= (EFX_AO_Implementation == 7)
        ? rcp(max(slicesumW, 1.0e-6))
        : rcp(gtaoSliceCount);
    if (EFX_AO_Implementation == 5)
    {
        // The GTAO response shaping (FinalValuePower 0.8 and
        // the 0.03 visibility floor) belongs to the arc-integral
        // lineage only - the multi-contact AO AO_TYPE=1 reference applies a
        // plain saturate, which the ao mapping below carries.
        visibilityG = pow(abs(max(1.0e-5, visibilityG)), 0.8); // FinalValuePower 0.8
        visibilityG = max(0.03, visibilityG);
    }
    // Bent normal: the accumulated least-occluded direction when the arc
    // integration produced one, the geometric receiver normal otherwise
    // (the bitmask lineage and any degenerate accumulation). The length
    // test keeps a fully-occluded receiver (zero accumulator) on the
    // geometric normal instead of normalizing a zero vector.
    float bentLen = length(bentAccum);
    if (bentLen > 1.0e-4)
        bentNormal = bentAccum / max(bentLen, 1.0e-4);
    // The estimator yields VISIBILITY (1 = unoccluded); the effect
    // contract carries occlusion, so the mapping inverts it.
    return saturate(1.0 - visibilityG);
}

// ---------------------------------------------------------------------------
// Estimate pass: computes current-frame occlusion and stores the payload in
// EFX_AO_Temporal (R = occlusion, G = region). Diagnostic frames additionally
// carry shadow visibility in G and actual temporal resample support in B; the
// store pass poisons diagnostic history tags.
// payload is the physical estimate: the composite applies the Strength
// mapping (every non-temporal configuration stores the shipped applied
// form, which the composite uses verbatim - bit-exact with the single-pass
// result). The diagnostic view 6 renders the stored slots directly.
// ---------------------------------------------------------------------------
// Preserve the historical far-geometry cutoff at zero while progressively
// moving the receiver boundary to the shared sky threshold at full adaptation.
float EFX_AO_SkyDepthThreshold()
{
    return lerp(0.99999, EFX_RT_SKY_Z, saturate(EFX_AO_IndoorOutdoor));
}

void EFX_AO_EstimateCore(float4 pos, float2 uv,
                             out float4 payloadOut, out float2 bentOut)
{
    // Deterministic MRT defaults for every early/bypass path.
    payloadOut = 0.0.xxxx;
    bentOut = float2(2.0, 2.0);

    // EchelonFX framework control resolution: each per-system Override toggle
    // routes that system to this effect's own uniforms; otherwise the global
    // values published by the "EchelonFX | Framework" effect apply. When the
    // framework is not running, the shipped EchelonFX defaults keep
    // rendering identical.
    float4 EFX_FW0 = EFX_Kernel_Texel(0);
    float4 EFX_FW1 = EFX_Kernel_Texel(1);
    float4 EFX_FW2 = EFX_Kernel_Texel(2);
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_AO_FrameCount);
    // Ray Tracing resolution (the shared override contract): texel 7.x carries
    // the framework's global Enable Ray Tracing master switch. Without the
    // local override, the framework switch gates the ray-traced estimator;
    // without the framework the local Override Ray Tracing toggle applies.
    const bool rtControlsNeeded = EFX_FWActive && !EFX_AO_OverrideRT;
    const bool frameworkFovNeeded = EFX_FWActive && EFX_AO_FOVSource == 0;
    const float4 EFX_FW7RT = (rtControlsNeeded || frameworkFovNeeded)
        ? EFX_Kernel_Texel(7) : 0.0.xxxx;
    const float4 EFX_FW8RT = rtControlsNeeded
        ? EFX_Kernel_Texel(8) : 0.0.xxxx;
    const EFX_RTGlobalState rtState = EFX_Kernel_RTState(EFX_AO_OverrideRT, EFX_FWActive, EFX_FW7RT, EFX_FW8RT, EFX_AO_RTRayLength, EFX_AO_RTJitterPattern);
    const bool rtEnableResolved = rtState.enabled;
    const int positionSpace = clamp(EFX_AO_PositioningSpace, 0, 3);
    // Motion history is consumed only by active AO pixels. Keep the
    // vector fetch behind the depth/contribution gate so pixels outside the
    // effect's selected region do not sample the Framework motion texture.
    float4 aoTemporalMotion = 0.0.xxxx;
    bool aoTemporalMotionAvailable = false;
    float aoMotionThreshold = EFX_AO_OverrideMotion ? EFX_AO_MotionConfidence : -1.0;
    bool aoFastTemporalActive = false;
    // Adaptive Sampling resolution (the shared override contract): texel 6.y
    // carries the framework's global Adaptive Sampling master switch. Without
    // the local override, a framework switch that is off resolves the policy
    // to Fixed Quality (0); without the framework the local selection applies.
    // HLSL's conditional operator evaluates both operands. Use an explicit
    // uniform branch so the local-override and framework-off routes skip the
    // Framework texel read.
    float4 EFX_FW6AS = 0.0.xxxx;
    float4 EFX_FW9AS = 0.0.xxxx;
    [branch] if (!EFX_AO_OverrideAS && EFX_FWActive)
    {
        EFX_FW6AS = EFX_Kernel_Texel(6);
    }
    // The minimum-budget channel (texel 9.y) is consumed only by
    // Frame-Time Guard and Hybrid Adaptive (policy 2/3). Fixed Quality
    // returns the requested count, and Depth/Edge Adaptive uses only its
    // already-available complexity signal. This uniform-coherent gate avoids
    // a per-pixel control-texture fetch whenever the shared floor is unused.
    if (!EFX_AO_OverrideAS && EFX_FWActive && EFX_FW6AS.y > 0.5 && EFX_FW6AS.z >= 2.0)
    {
        EFX_FW9AS = EFX_Kernel_Texel(9);
    }
    const EFX_AdaptiveSamplingState adaptiveState = EFX_Kernel_AdaptiveSamplingState(EFX_AO_OverrideAS, EFX_AO_SamplingPolicy, EFX_AO_TargetFrameTimeMs, EFX_AO_MinimumBudgetRatio, 0.0, EFX_FWActive, EFX_FW6AS, EFX_FW9AS);
    const int samplingPolicyResolved = adaptiveState.policy;
    // The frame-time guard's budget resolution: while Override Adaptive
    // Sampling is off, the FRAMEWORK's own global target and floor (its
    // Adaptive Sampling group: texel 6.w and texel 9.y) drive the guard - the
    // local sliders are inert exactly as their tooltips document. With the
    // framework inactive the shipped local defaults keep rendering
    // identical.
    // The guard above reads texel 9 only when the framework-selected policy
    // is Frame-Time Guard or Hybrid Adaptive. The policy-0 helper returns
    // the requested count immediately; policy 1 never reads the budget floor.
    // Both paths remain bit-identical while avoiding a redundant control fetch.
    const float asTargetMs   = adaptiveState.targetFrameTimeMs;
    const float asMinRatio   = adaptiveState.minimumBudgetRatio;
    // Centralized depth-range resolution through the shared kernel contract.
    const EFX_DepthState depthState = EFX_Kernel_DepthState(EFX_AO_OverrideDepth, EFX_AO_DepthLayer, EFX_AO_DepthNear, EFX_AO_DepthFar, EFX_AO_DepthCull, EFX_AO_DepthAvailable, EFX_FWActive, EFX_FW0, EFX_FW1);
    const int quality = EFX_Kernel_Quality(EFX_AO_Quality, EFX_FWActive, (int)EFX_FW2.z, EFX_KERNEL_QUALITY);
    int debugMode = EFX_Kernel_Debug(EFX_AO_Debug, EFX_FWActive, (int)EFX_FW2.a);
    // Screenshot guard (the suite contract): while ReShade captures a
    // screenshot, every diagnostic view (2 and above) collapses to Normal
    // for this frame so no diagnostic can leak into the capture through
    // this pass. The fetch runs only while a diagnostic view is selected;
    // with the framework inactive the guard is inert.
    if (debugMode >= 2 && EFX_FWActive && EFX_Kernel_Texel(9).w > 0.5)
        debugMode = 0;
    if (!depthState.usable)
    {
        // Documented neutral fallback for unusable depth: a zero payload and
        // a zero region factor; the composite pass reconstructs the source
        // image untouched and renders the shared depth diagnostic itself.
        // The bent-normal bus carries the no-data sentinel (the Lighting
        // family's consumers keep their own reconstructed normals there).
        payloadOut = float4(0.0, 0.0, 0.0, 0.0);
        bentOut = float2(2.0, 2.0);
        return;
    }

    // Sixteen-direction gather basis. The first twelve vectors serve the
    // 4/8/12-tap tiers; the final four extend azimuth coverage for Ultra's
    // 16-tap path. Preserve the order because selector and quality logic
    // indexes this table directly.

    const float2 directions[16] = {
        float2(1.0, 0.0), float2(-1.0, 0.0), float2(0.0, 1.0), float2(0.0, -1.0),
        float2(0.7071068, 0.7071068), float2(-0.7071068, 0.7071068),
        float2(0.7071068, -0.7071068), float2(-0.7071068, -0.7071068),
        float2(0.9659258, 0.2588190), float2(-0.9659258, 0.2588190),
        float2(0.2588190, -0.9659258), float2(-0.2588190, -0.9659258),
        float2(0.2588190, 0.9659258), float2(-0.2588190, 0.9659258),
        float2(-0.9659258, -0.2588190), float2(0.9659258, -0.2588190)
    };
    // AO and directional shadows have independent activation gates. The
    // shared receiver region remains live when either can contribute;
    // diagnostic view 6 also keeps the AO estimator available for inspection.
    const bool aoActive =
        (EFX_AO_Strength > 0.0 && EFX_AO_Intensity > 0.0) || debugMode == 6;
    const bool shadowActive = EFX_AO_Shadows
        && EFX_AO_ShadowStrength > 0.0 && EFX_AO_ShadowDistance > 0.0;
    const bool aoWorkActive = aoActive || shadowActive;
    // Bent-normal bus payload (the Lighting-family cross-effect bus): the
    // no-data sentinel by default; GTAO arc-integral estimators publish their
    // least-occluded arc direction, while ray-traced estimators publish a
    // confidence-blended primary-hemisphere visibility-weighted direction.
    // The bitmask estimator retains its geometric-normal fallback. GI/SSR
    // consumers validate EFX_RT_AOBusFresh before reading the bus.
    float2 bentBus = float2(2.0, 2.0);
    // The GTAO dispatch's bent normal (set by the branch below; oct-encoded
    // into bentBus at the branch exit).
    float3 gtaoBentNormal = float3(0.0, 0.0, 1.0);
    float centerDepth = EFX_SampleDepth(uv);
    // At zero adaptation, preserve the deterministic estimator's historical
    // far-plane cutoff. Full adaptation uses the same sky boundary as the
    // shared ray marchers, excluding the far/sky receiver band entirely.
    float geoPresence = (centerDepth < EFX_AO_SkyDepthThreshold()) ? 1.0 : 0.0;
    // Pre-sampled-depth gate form: the estimate pass already holds the
    // pixel's linearized depth (sampled above for the geo-presence probe),
    // so the D-form consumes it instead of re-fetching the same texel the
    // uv form would (bit-identical - identical clamp and linearization -
    // one depth fetch saved per pixel in every non-collapsed configuration,
    // the same pattern the SSGI/VolumetricFog/DepthOfField estimates use).
    float region = EFX_Kernel_DepthGateD(centerDepth, depthState, geoPresence * (aoWorkActive ? 1.0 : 0.0));
    // Non-View spaces consume Framework flow for spatial placement even
    // when the deterministic AO estimator has no temporal history. Reuse
    // the same vector if a ray-traced temporal consumer is also active.
    const bool aoSpatialFlowNeeded = positionSpace != 0;
    const bool aoTemporalFlowNeeded = aoActive && rtEnableResolved
        && EFX_AO_HistoryWeight > 0.0;
    if (aoWorkActive && region > 0.0 && EFX_AO_CameraResponse > 0.0
        && (aoSpatialFlowNeeded || aoTemporalFlowNeeded)
        && EFX_Motion_Published(EFX_AO_FrameCount))
    {
        aoTemporalMotion = EFX_Motion_Sample(uv);
        aoTemporalMotionAvailable = true;
    }
    aoFastTemporalActive =
        aoTemporalFlowNeeded && aoTemporalMotionAvailable
        && EFX_Motion_IsValid(aoTemporalMotion)
        && EFX_Motion_Confidence(aoTemporalMotion) >= aoMotionThreshold;
    float ao = 0.0;
    float shadowTerm = 1.0;
    float shadowVisibility = 1.0;
    float aoRTGate = 1.0;
    // Temporal resample support for the effect-specific diagnostic.

    float temporalSupport = 0.0;
    // AO estimators resolve their own edge-complexity measure. The separate
    // Shadow Casting budget is derived from the fixed cardinal depth ring.
    float edgeComplexity = 1.0;
    if (aoWorkActive && region > 0.0)
    {

        // Resolve projection lazily: the RT sky fast path does not need
        // view-space tangents. HBAO+, GTAO and ray tracing share the same
        // camera model; the first active consumer resolves it for the pixel.
        float cameraTanV = 0.0;
        float cameraTanH = 0.0;
        bool cameraProjectionResolved = false;
        // Four cardinal 1px depth taps shared by the indoor/outdoor classifier,
        // the RT normal reconstruction and the GTAO dispatch's normal
        // reconstruction. Hoisted above every consumer to avoid duplicate
        // fetches: each consumer reads the same sampler at the same 1 px UV
        // expression, so the shared ring is bit-identical for all of them
        // (4 fetches saved per pixel in each combined configuration).
        // Uniform-coherent guard: zero extra cost when none of the consumers
        // is active.
        float2 px = ReShade::PixelSize;
        float dl = 0.0, dr = 0.0, du = 0.0, dd = 0.0;
        if (EFX_AO_IndoorOutdoor > 0.0 || (aoActive && rtEnableResolved)
            || positionSpace == 1
            || (shadowActive && (samplingPolicyResolved == 1 || samplingPolicyResolved == 3))
            || (aoActive && ((EFX_AO_Implementation >= 5 && EFX_AO_Implementation <= 8)
                             || EFX_AO_Implementation == 9)))
        {
            dl = EFX_SampleDepth(uv - float2(px.x, 0));
            dr = EFX_SampleDepth(uv + float2(px.x, 0));
            du = EFX_SampleDepth(uv - float2(0, px.y));
            dd = EFX_SampleDepth(uv + float2(0, px.y));
            // HBAO+ uses the same cardinal ring to drive its adaptive
            // slice budget without introducing a second complexity pass.
            if (EFX_AO_Implementation == 9
                && (samplingPolicyResolved == 1 || samplingPolicyResolved == 3))
            {
                float hbaoDepthRange = max(max(abs(centerDepth - dl), abs(centerDepth - dr)),
                                           max(abs(centerDepth - du), abs(centerDepth - dd)));
                edgeComplexity = saturate(hbaoDepthRange * 32.0);
            }
        }
        // Shadow Casting uses its own edge-complexity signal, independent
        // of the selected AO Implementation's footprint and sample schedule.
        float shadowEdgeComplexity = 1.0;
        if (shadowActive && (samplingPolicyResolved == 1 || samplingPolicyResolved == 3))
        {
            const float shadowDepthRange = max(
                max(abs(centerDepth - dl), abs(centerDepth - dr)),
                max(abs(centerDepth - du), abs(centerDepth - dd)));
            shadowEdgeComplexity = saturate(shadowDepthRange * 32.0);
        }
        // Camera Movement Response drives both camera movement and the
        // multi-baseline cursor-plane refinement. Receiver-Tangent obtains
        // its normal from the same depth ring used by the AO estimators.
        // The original receiver UV/depth remain authoritative for gating and
        // temporal validation; only the spatial sampling footprint moves.
        float2 aoSpatialUV = uv;
        float3 aoSpatialReceiverNormal = float3(0.0, 0.0, -1.0);
        if (EFX_AO_CameraResponse > 0.0)
        {
            if (!cameraProjectionResolved)
            {
                EFX_AO_CameraTangentPair(EFX_FWActive, EFX_FW7RT.z, cameraTanV, cameraTanH);
                cameraProjectionResolved = true;
            }
            if (positionSpace == 1)
            {
                const float3 spatialPosC = EFX_RT_ViewPos(uv, centerDepth, cameraTanV, cameraTanH);
                const float3 spatialPosL = EFX_RT_ViewPos(uv - float2(px.x, 0.0), dl, cameraTanV, cameraTanH);
                const float3 spatialPosR = EFX_RT_ViewPos(uv + float2(px.x, 0.0), dr, cameraTanV, cameraTanH);
                const float3 spatialPosU = EFX_RT_ViewPos(uv - float2(0.0, px.y), du, cameraTanV, cameraTanH);
                const float3 spatialPosD = EFX_RT_ViewPos(uv + float2(0.0, px.y), dd, cameraTanV, cameraTanH);
                aoSpatialReceiverNormal = EFX_RT_NormalFromPositions(
                    spatialPosC, spatialPosL, spatialPosR, spatialPosU, spatialPosD);
                if (EFX_AO_NormalSmoothing > 0.0)
                    aoSpatialReceiverNormal = EFX_SafeNormalize(lerp(
                        aoSpatialReceiverNormal, EFX_AO_SmoothedNormalAt(uv),
                        EFX_AO_NormalSmoothing));
            }
            const int aoSpatialMode = (positionSpace == 3) ? 1
                : (positionSpace == 1) ? 3
                : positionSpace;
            const bool aoSpatialMotionValid = aoTemporalMotionAvailable
                && EFX_Motion_IsValid(aoTemporalMotion)
                && EFX_Motion_Confidence(aoTemporalMotion) >= aoMotionThreshold;
            const float aoSpatialMotionConfidence = aoSpatialMotionValid
                ? EFX_Motion_Confidence(aoTemporalMotion) : 0.0;
            const float2 aoCameraOffset = EFX_Spatial_CameraMovementUV(
                aoSpatialMode, uv, centerDepth, aoSpatialReceiverNormal,
                aoTemporalMotion.rg, aoSpatialMotionValid,
                aoSpatialMotionConfidence, cameraTanV, cameraTanH,
                EFX_AO_CameraResponse);
            aoSpatialUV = EFX_ClampUV(uv + aoCameraOffset);
        }

        // Indoor/outdoor classifier (shared EFX_IndoorFactor): rtEmphasis gates
        // the RT occlusion and the Shadow Casting directional march in open
        // areas (vast outdoor depth ranges produce march streak/band artifacts)
        // and adapts Depth Bias / Depth Falloff indoors. Gated by IndoorOutdoor
        // (uniform-coherent): at 0 the classifier is skipped and rtEmphasis is
        // 1.0 (bit-identical).
        float indoor = 1.0;
        // The classifier feeds the RT gate, the shadow march and the ring /
        // HBAO+ depth windows; the GTAO cores (GTAO Radius Falloff) skip it
        // while ray tracing and shadows are off.
        const bool indoorConsumed = EFX_AO_IndoorOutdoor > 0.0
            && (rtEnableResolved || shadowActive
                || !(EFX_AO_Implementation >= 5 && EFX_AO_Implementation <= 8));
        if (indoorConsumed)
        {
            indoor = EFX_IndoorFactor(centerDepth, float4(dl, dr, du, dd));
            // Tier-2 environment openness probe (shared EFX_EnvironmentOpenness):
            // four corner taps at a 10% inset plus the screen centre detect
            // background/sky/horizon beyond the 1px cardinal ring. Combined as indoor * (1 -
            // openness) so it only suppresses enclosure (the 1px ring cannot see
            // past a doorway/porch cover; the wide probe catches the open sky
            // beyond). Already inside the consumer gate above, so zero extra
            // cost when the adaptation is disabled or has no reader.
            float openness = EFX_EnvironmentOpenness();
            indoor *= (1.0 - openness);
        }
        float rtEmphasis = lerp(1.0, indoor, EFX_AO_IndoorOutdoor);
        if (aoActive && rtEnableResolved)
        {
            // ---------------------------------------------------------------
            // Ray-traced occlusion estimator (shared contract,
            // EchelonFX_RayTracing.fxh): quality-scaled cosine-hemisphere
            // visibility rays; each validated non-sky hit occludes its
            // direction with a squared distance falloff, so near occluders
            // count fully and distant hits fade instead of flattening the
            // estimate. The sky far plane is an explicit unoccluded escape.
            // A sky receiver (centerDepth at the far plane) is unoccluded by
            // definition: ao stays 0 without fetching anything. The gate uses
            // the shared RT contract's EFX_RT_SKY_Z - the same threshold the
            // GI estimators gate on - so receivers at or beyond the shared sky
            // plane skip the estimator entirely instead of tracing rays that
            // can only sky-escape (identical zero-occlusion result, no march).
            // ---------------------------------------------------------------
            if (centerDepth < EFX_RT_SKY_Z)
            {
                if (!cameraProjectionResolved)
                {
                    EFX_AO_CameraTangentPair(EFX_FWActive, EFX_FW7RT.z, cameraTanV, cameraTanH);
                    cameraProjectionResolved = true;
                }
                // Aspect-correct view-space camera model resolved by the
                // AO Camera Projection subgroup (Framework vertical FOV or
                // the local custom FOV/axis pair).
                float tanV = cameraTanV;
                float tanH = cameraTanH;
                float3 posC = EFX_RT_ViewPos(uv, centerDepth, tanV, tanH);
                float3 posL = EFX_RT_ViewPos(uv - float2(px.x, 0), dl, tanV, tanH);
                float3 posR = EFX_RT_ViewPos(uv + float2(px.x, 0), dr, tanV, tanH);
                float3 posU = EFX_RT_ViewPos(uv - float2(0, px.y), du, tanV, tanH);
                float3 posD = EFX_RT_ViewPos(uv + float2(0, px.y), dd, tanV, tanH);
                float3 normalApprox = EFX_RT_NormalFromPositions(posC, posL, posR, posU, posD);
                float3 rtBentAccum = 0.0.xxx;
                float rtBentVisibilityWeight = 0.0;
                // Normal Smoothing substitution (shared with the GTAO path
                // above): the prepass's edge-preserving blended normal under
                // the slider, always same-frame fresh (the prepass runs
                // earlier in this technique). At the default 0 the fetch
                // never executes (bit-identical).
                if (EFX_AO_NormalSmoothing > 0.0)
                {
                    normalApprox = EFX_SafeNormalize(lerp(normalApprox, EFX_AO_SmoothedNormalAt(uv), EFX_AO_NormalSmoothing));
                }
                // Bent-normal bus: the ray-traced path publishes its
                // reconstructed geometric normal (a valid least-occluded
                // direction estimate; the true bent normal is the GTAO
                // arc-integral product).
                bentBus = EFX_RT_OctEncode(normalApprox);
                // Complexity probe reuses the normal-estimation depth taps.
                // Resolved-policy gating (the shared override contract): the
                // raw local uniform would run the arithmetic even while the
                // framework's global master switch resolves the policy to
                // Fixed Quality, whose budget call then discards the result.
                if (samplingPolicyResolved == 1 || samplingPolicyResolved == 3)
                {
                    float depthRange = max(max(abs(centerDepth - dl), abs(centerDepth - dr)),
                                           max(abs(centerDepth - du), abs(centerDepth - dd)));
                    edgeComplexity = saturate(depthRange * 32.0);
                }
                // The screen footprint of the view-relative radius, converted
                // to a view-space reach at the receiver depth and scaled by
                // the Ray Length multiplier (the documented mapping; the
                // radius control's deterministic meaning is unchanged).
                // The quality tier scales the march reach exactly as it
                // scales the deterministic estimators' sampling radius.
                float radiusUV = EFX_AO_RadiusUV(centerDepth, positionSpace)
                    * EFX_QualityScale(quality);
                float rayLen = radiusUV * 2.0 * tanV * max(centerDepth, 0.02) * rtState.rayLength;
                // reference ray/step ladder: power-of-2 ray counts (1/2/4/8) exploit
                // the R2 stratification of EFX_RT_SampleXi at dyadic sample
                // Ray count grows with quality for better angular coverage;
                // step count extends the march while retaining dense
                // near-origin sampling. Hi-Z estimators use their own ladder.
                int rtRays = (quality == 0) ? 1 : ((quality == 1) ? 2 : ((quality == 2) ? 4 : 8));
                int rtSteps = (quality == 0) ? 8 : ((quality == 1) ? 12 : ((quality == 2) ? 16 : 24));
                int strideMode = 0;
                if (EFX_AO_RTImplementation == 1)
                {
                    // Long-Range Visibility Rays: 2.5x reach, half the rays,
                    // receiver-front-loaded quadratic stride distribution.
                    // Halve via arithmetic (SM3-safe): integer division
                    // requires SM4 ALU (the compiler's PORT-SM4-BITWISE
                    // portability rule, same class as the bitwise shift).
                    rayLen *= 2.5;
                    rtRays = (int)max((float)rtRays * 0.5, 1.0);
                    rtSteps = (quality == 0) ? 12 : ((quality == 1) ? 14 : ((quality == 2) ? 18 : 22));
                    strideMode = 1;
                }
                else if (EFX_AO_RTImplementation == 3)
                {
                    // Exponential-March Contact Rays (the stochastic AO
                    // lineage): the shared exponential stride (strideMode 2,
                    // growth 1.35) front-loads the near-field where AO is
                    // strongest, so a fixed step budget resolves fine
                    // contact detail near the receiver while still reaching
                    // the full occlusion radius (the stride-consistent hit
                    // band inside the shared march widens proportionally,
                    // so late long strides never tunnel). The exp(-dist*15)
                    // falloff below is the distinct character from the
                    // linear-stride Stochastic Contact Rays.
                    strideMode = 2;
                }
                // The shared adaptive budget drives the step ladder of the
                // estimators that march rtSteps; the Hi-Z estimators (4/6)
                // route their own hzSteps ladder through the same policy
                // below, so scaling rtSteps here would be dead work for them.
                if (EFX_AO_RTImplementation != 4 && EFX_AO_RTImplementation != 6)
                    rtSteps = EFX_AdaptiveSampleCount(rtSteps, min(4, rtSteps), samplingPolicyResolved,
                        edgeComplexity, EFX_AO_FrameTimeMs, asTargetMs, asMinRatio);
                rtSteps = max(rtSteps, 1);
                // Hit-band floor: the same soft depth window the deterministic
                // estimator uses, so the march never rejects a hit the window
                // would have admitted; the stride-consistent widening keeps
                // fast rays from tunneling through thin geometry.
                float falloffWindow = max(EFX_AO_DepthFalloff * max(centerDepth, 0.05), 1.0e-3);
                // Indoor/outdoor Depth Falloff adaptation: widen the occluder
                // window indoors (more nearby geometry contributes), narrow it
                // outdoors (reject distant-geometry noise across vast ranges).
                // At IndoorOutdoor = 0 the modulation is identity (bit-identical).
                falloffWindow *= lerp(1.0, lerp(0.6, 1.4, indoor), EFX_AO_IndoorOutdoor);
                float3 tangent, bitangent;
                EFX_RT_TangentFrame(normalApprox, tangent, bitangent);
                const bool aoJitterRotates = rtState.temporalJitter
                    || EFX_AO_RTImplementation == 2 || EFX_AO_RTImplementation == 6;
                float jitter = EFX_RT_JitterEx(pos.xy, aoJitterRotates, rtState.jitterPattern);
                if (EFX_AO_RTImplementation == 4 || EFX_AO_RTImplementation == 6)
                {
                    // -----------------------------------------------------------
                    // Hi-Z Visibility Rays (the stochastic AO lineage):
                    // a single cosine-hemisphere ray marched through the
                    // manually-reduced min-depth pyramid with conservative-
                    // stepping leaps. The pyramid stores the minimum
                    // linearized depth over each 2^k block; at each step the
                    // march reads the mip level matching its pixel stride,
                    // and when the min-depth floor is far beyond the ray
                    // position (the gap exceeds the base step's view-z), the
                    // march advances t by the gap to leap across the empty
                    // block instead of paying wasted texel fetches. The hit
                    // test uses a depth-thickness window (a fraction of the
                    // current view depth), and the occlusion is
                    // (1-depthDiff/maxThickness)^2 * (1-normalizedDist)^1.2
                    // * 1.4, clamped to [0,1]. The first validated hit
                    // records the occlusion and breaks.
                    // -----------------------------------------------------------
                    float3 hzRayDir;
#if EFX_FAST_SAMPLING_AVAILABLE
                    if (EFX_AO_RTUseFAST)
                    {
                        const float2 hzDisk = EFX_FAST_UniformCircleSample(
                            pos.xy, aoFastTemporalActive
                                ? EFX_RT_FASTSampleIndex(1.0, 0.0) : 0.0);
                        hzRayDir = EFX_FAST_CosineDirection(
                            hzDisk, normalApprox, tangent, bitangent);
                    }
                    else
#endif
                    {
                        const float2 hzXi = EFX_RT_SampleXi(jitter, 0);
                        hzRayDir = EFX_RT_CosineDirection(
                            hzXi, normalApprox, tangent, bitangent);
                    }
                    float3 hzRayOrigin = EFX_RT_ViewPos(aoSpatialUV, centerDepth, tanV, tanH)
                        + normalApprox * (max(centerDepth, 0.02) * 5.0e-4);
                    int hzSteps = (quality == 0) ? 4 : ((quality == 1) ? 8 : ((quality == 2) ? 16 : 32));
                    // The shared Sampling Policy contract scales the march step
                    // budget of every implementation (bit-identical at the
                    // default Fixed Quality policy, which returns the request
                    // unchanged): the Hi-Z ladder routes through the same
                    // resolver as the t-march estimators, so the opt-in
                    // policies modulate the leap budget too.
                    hzSteps = max(EFX_AdaptiveSampleCount(hzSteps, min(4, hzSteps), samplingPolicyResolved,
                        edgeComplexity, EFX_AO_FrameTimeMs, asTargetMs, asMinRatio), 1);
                    const float hzStepCount = max((float)hzSteps, 1.0);
                    float hzOcclusion = 0.0;
                    float hzT = 0.0;
                    float2 hzPrevUV = aoSpatialUV;
                    // Loop-invariant: the z slope of the ray in parameter space
                    // depends only on the ray direction and length, never on
                    // the march step - hoisted so the leap math stops
                    // re-deriving it every iteration (bit-identical value).
                    const float dzPerT = hzRayDir.z * rayLen;
                    [loop] for (int hzS = 0; hzS < hzSteps; ++hzS)
                    {
                        if (hzT >= 1.0) break;
                        float3 hzRayPos = hzRayOrigin + hzRayDir * (rayLen * hzT);
                        if (hzRayPos.z <= 1.0e-4) break;
                        float2 hzUV = EFX_RT_ViewToUV(hzRayPos, tanV, tanH);
                        if (hzUV.x <= px.x * 0.5 || hzUV.y <= px.y * 0.5 || hzUV.x >= 1.0 - px.x * 0.5 || hzUV.y >= 1.0 - px.y * 0.5) break;
                        // Select the Hi-Z level from the projected screen-space
                        // stride in pixels; larger steps use coarser levels while
                        // preserving the view-space hit interval.
                        float2 hzStepDelta = (hzUV - hzPrevUV) * float2(BUFFER_WIDTH, BUFFER_HEIGHT);
                        float hzStepPix = max(length(hzStepDelta), 1.0);
                        int hzMip = (int)clamp(log2(hzStepPix), 0.0, 5.0);
                        float hzDepth = EFX_RT_HiZSample(hzUV, hzMip);
                        // Hit test (the stochastic AO lineage): the floor
                        // gates a mip-0 true-surface fetch, and the thickness
                        // window anchors to the CURRENT march position's view
                        // depth (the reference's maxThickness = currentPos.z *
                        // fraction; the former shipped form, centerDepth *
                        // fraction, narrowed the band for deeper-going rays
                        // as their z grew past it and widened it for
                        // shallower-going rays - the opposite of the
                        // reference's position-anchored form). The true-surface
                        // read is gated on the floor test: the true surface is
                        // never shallower than the block minimum, so a non-
                        // positive floor difference can never hit and the
                        // empty-space leaps that pass it stay single-fetch
                        // like the reference (its leap precedes the sceneDepth
                        // fetch).

                        float hzMaxThickness = max(hzRayPos.z * EFX_AO_HiZThickness, 1.0e-3);
                        float hzFloorDiff = hzRayPos.z - hzDepth;
                        // First-sample self-intersection guard (the shared Hi-Z
                        // contract the Reflections Hi-Z Conservative SSR port
                        // implements): the hzT = 0 sample sits at the (already
                        // normal-lifted) origin itself, so a hit test there can
                        // only fire on the receiver's own surface shell - when
                        // the lifted origin projects onto a nearer neighbor
                        // texel at a depth discontinuity, or a substituted
                        // normal (the Normal Smoothing prepass blend) leaves
                        // the lift with a positive floor difference, the test
                        // recorded the receiver's own texel as a full-strength
                        // occluder (a saturate((1-small)^2 * 1.4) black fringe
                        // along silhouettes). Every subsequent sample has a
                        // full stride behind it and tests normally.
                        if (hzS > 0 && hzFloorDiff > 0.0)
                        {
                            // True surface depth: the reference fetches
                            // a dedicated full-res depth texture (sDepth), not the HiZ pyramid floor.
                            // The HiZ mip-0 equals linearized depth verbatim (EFX_AO_GenerateHiZMip0PS
                            // copies it), so EFX_SampleDepth is the exact equivalent and avoids
                            // textually duplicating the floor ternary's mip-0 branch. The internal
                            // clamp is a no-op on the already-in-bounds hzUV (the loop breaks on OOB).
                            float hzSceneDepth = EFX_SampleDepth(hzUV);
                            float hzDepthDiff = hzRayPos.z - hzSceneDepth;
                            if (hzDepthDiff > 0.0 && hzDepthDiff < hzMaxThickness)
                            {
                                float hzW = (1.0 - hzDepthDiff / hzMaxThickness);
                                hzW = hzW * hzW * pow(abs(saturate(1.0 - hzT)), 1.2) * 1.4;
                                hzOcclusion = saturate(hzOcclusion + hzW);
                                break;
                            }
                        }
                        // Conservative leap, direction-aware: bound the free
                        // travel by the region's closest surface along the ray's
                        // OWN z direction. Deeper-going rays (+z, the minority
                        // around a camera-facing normal) reach the min-depth
                        // floor as their z grows toward it; shallower-going
                        // rays (-z, the cosine-dominant direction) cross the
                        // floor as their z drops toward it. Both leap to the
                        // Surface-side band entry is 10% above the min-depth
                        // floor. The leap lands at this same entry regardless
                        // of the nominal step budget. If the target is behind
                        // the ray, no conservative leap is available; advance
                        // by the base interval.
                        float bandTarget = hzDepth + hzMaxThickness * 0.1;
                        float leapZ = (hzRayDir.z > 0.0)
                            ? (bandTarget - hzRayPos.z)
                            : (hzRayPos.z - bandTarget);
                        if (leapZ > 0.0)
                            hzT += leapZ / max(abs(dzPerT), EFX_EPSILON);
                        else
                            hzT += 1.0 / hzStepCount;
                        hzPrevUV = hzUV;
                    }
                    ao = hzOcclusion;
                    // A single Hi-Z ray provides limited directional
                    // evidence; confidence blending avoids trusting one
                    // noisy sample as the entire bent-normal direction.
                    float hzVisibility = 1.0 - saturate(hzOcclusion);
                    rtBentAccum = hzRayDir * hzVisibility;
                    rtBentVisibilityWeight = hzVisibility;
                }
                if (EFX_AO_RTImplementation != 4 && EFX_AO_RTImplementation != 6)
                {
                float occludedAccum = 0.0;
                [loop] for (int ray = 0; ray < rtRays; ++ray)
                {
                    const float2 xi = EFX_RT_SampleXi(jitter, ray);
                    float3 rayDir;
#if EFX_FAST_SAMPLING_AVAILABLE
                    if (EFX_AO_RTUseFAST)
                    {
                        const float2 disk = EFX_FAST_UniformCircleSample(
                            pos.xy, aoFastTemporalActive
                                ? EFX_RT_FASTSampleIndex(
                                    (float)rtRays * ((EFX_AO_RTImplementation == 5) ? 2.0 : 1.0),
                                    (float)ray)
                                : (float)ray);
                        rayDir = EFX_FAST_CosineDirection(
                            disk, normalApprox, tangent, bitangent);
                    }
                    else
#endif
                    {
                        rayDir = EFX_RT_CosineDirection(
                            xi, normalApprox, tangent, bitangent);
                    }
                    float strideZ = abs(rayDir.z) * rayLen / max((float)rtSteps, 1.0);
                    float thicknessZ = max(strideZ * 1.25, falloffWindow);
                    // Contact-ray origin bias (the stochastic AO lineage): the
                    // ray starts lifted off the receiver along its own normal,
                    // so the staircase depth pattern of a sloped surface cannot
                    // band-hit its own steps in the first strides (the
                    // first-sample guard handles the texel itself; this handles
                    // the next few strides on grazing geometry).
                    float3 rayOrigin = EFX_RT_ViewPos(aoSpatialUV, centerDepth, tanV, tanH)
                        + normalApprox * (max(centerDepth, 0.02) * 5.0e-4);
                    EFX_RT_MarchResult march = EFX_RT_MarchView(rayOrigin, rayDir, rayLen, rtSteps, thicknessZ,
                        tanV, tanH, 0, strideMode, 1);
                    float primaryFalloff = 0.0;
                    if (march.hit && !march.sky)
                    {
                        // Normalize hit distance by receiver depth for the
                        // exponential implementation. Other implementations
                        // use a squared end-of-ray fade based on march.t.
                        float normalizedDist = march.t * rayLen / max(centerDepth, 0.02);
                        float falloff = (EFX_AO_RTImplementation == 3)
                            ? exp(-normalizedDist * 15.0)
                            : (1.0 - march.t) * (1.0 - march.t);
                        primaryFalloff = falloff;
                        // Hemisphere Multi-Bounce (impl 5): spawn a secondary
                        // cosine ray at the hit surface and accumulate the
                        // combined multi-bounce visibility 1-(1-p)(1-s).
                        if (EFX_AO_RTImplementation == 5)
                        {
                            float hitDepth = EFX_SampleDepth(march.uv);
                            float3 hPosC = EFX_RT_ViewPos(march.uv, hitDepth, tanV, tanH);
                            float3 hPosL = EFX_RT_ViewPos(march.uv - float2(px.x, 0.0), EFX_SampleDepth(march.uv - float2(px.x, 0.0)), tanV, tanH);
                            float3 hPosR = EFX_RT_ViewPos(march.uv + float2(px.x, 0.0), EFX_SampleDepth(march.uv + float2(px.x, 0.0)), tanV, tanH);
                            float3 hPosU = EFX_RT_ViewPos(march.uv - float2(0.0, px.y), EFX_SampleDepth(march.uv - float2(0.0, px.y)), tanV, tanH);
                            float3 hPosD = EFX_RT_ViewPos(march.uv + float2(0.0, px.y), EFX_SampleDepth(march.uv + float2(0.0, px.y)), tanV, tanH);
                            float3 hitNormal = EFX_RT_NormalFromPositions(hPosC, hPosL, hPosR, hPosU, hPosD);
                            float3 secTan, secBitan;
                            EFX_RT_TangentFrame(hitNormal, secTan, secBitan);
                            const float2 secXi = EFX_RT_SampleXi(jitter, ray + 100);
                            float3 secDir;
#if EFX_FAST_SAMPLING_AVAILABLE
                            if (EFX_AO_RTUseFAST)
                            {
                                const float2 secPixel = floor(march.uv / px);
                                const float2 secDisk = EFX_FAST_UniformCircleSample(
                                    secPixel, aoFastTemporalActive
                                        ? EFX_RT_FASTSampleIndex((float)(rtRays * 2),
                                            (float)rtRays + (float)ray)
                                        : (float)rtRays + (float)ray);
                                secDir = EFX_FAST_CosineDirection(
                                    secDisk, hitNormal, secTan, secBitan);
                            }
                            else
#endif
                            {
                                secDir = EFX_RT_CosineDirection(
                                    secXi, hitNormal, secTan, secBitan);
                            }
                            float3 secOrigin = hPosC + hitNormal * (max(hitDepth, 0.02) * 5.0e-4);
                            float secRayLen = rayLen * 0.4;
                            // Arithmetic halving (the suite's SM3 portability
                            // rule - integer division requires SM4 ALU,
                            // PORT-SM4-BITWISE): half the primary march steps,
                            // floored at 4.
                            int secSteps = max((int)((float)rtSteps * 0.5), 4);
                            float secStrideZ = abs(secDir.z) * secRayLen / (float)secSteps;
                            float secThicknessZ = max(secStrideZ * 1.25, falloffWindow);
                            EFX_RT_MarchResult secMarch = EFX_RT_MarchView(secOrigin, secDir, secRayLen, secSteps, secThicknessZ, tanV, tanH, 0, strideMode, 1);
                            float secFalloff = (secMarch.hit && !secMarch.sky) ? (1.0 - secMarch.t) * (1.0 - secMarch.t) : 0.0;
                            falloff = 1.0 - (1.0 - falloff) * (1.0 - secFalloff);
                        }
                        occludedAccum += falloff;
                    }
                    // The cosine-weighted ray direction already includes the
                    // cosine term. Use primary visibility for the bent normal;
                    // secondary bounce is separate indirect visibility.
                    float rayVisibility = 1.0 - saturate(primaryFalloff);
                    rtBentAccum += rayDir * rayVisibility;
                    rtBentVisibilityWeight += rayVisibility;
                }
                float occlusion = occludedAccum / max((float)rtRays, 1.0);
                ao = saturate(occlusion);
                }
                // Publish a visibility-weighted ray-traced bent direction.
                // Confidence blending keeps low-ray-count estimates stable;
                // fully occluded or degenerate samples retain the geometric
                // receiver normal rather than normalizing a zero vector.
                float rtBentLength2 = dot(rtBentAccum, rtBentAccum);
                if (rtBentVisibilityWeight > 1.0e-4 && rtBentLength2 > 1.0e-8)
                {
                    float3 sampledBent = rtBentAccum * rsqrt(rtBentLength2);
                    float bentConfidence = 1.0 - exp(-0.5 * rtBentVisibilityWeight);
                    float3 stableBent = EFX_SafeNormalize(lerp(normalApprox, sampledBent, bentConfidence));
                    bentBus = EFX_RT_OctEncode(stableBent);
                }
                // All RT implementations route through the shared motion-vector-
                // validated history (not just impls 2 and 6) so every implementation
                // gets the temporal stabilization that eliminates the per-frame
                // shimmering the AO occlusion's binary hit/miss signal is prone to
                // at silhouette edges (a small depth change flips a ray between
                // hit and miss; the accumulation averages the flips out). GI's
                // radiance payload changes smoothly with depth, so the same
                // per-frame depth variation is imperceptible there; AO's occlusion
                // flips discretely, so the temporal chain is needed for every impl.
                {
                    // Temporal resolve: resolve the validated history
                    // through the shared motion-vector contract and blend it
                    // under the History Weight. A rejected or expired history
                    // (no publication, invalid vector, failed confidence,
                    // out-of-bounds reprojection, stale frame tag, disocclusion)
                    // degrades to the current-frame estimate - the noise floor
                    // of the base estimator, never a ghost.
                    // Neutral bypass: the shared chain's feedback factor is
                    // History Weight x saturate(weightSum) with only-decreasing
                    // modulations, so at History Weight 0 the blend is the
                    // identity and every fetch/validation below is dead work
                    // (the documented "0 keeps only the current frame"); the
                    // debug-6 temporal support stays exactly 0 either way.
                    // Reuse the publication result from the region-gated
                    // motion fetch above; no second Framework lookup is needed.
                    if (aoTemporalMotionAvailable && EFX_AO_HistoryWeight > 0.0)
                    {
                        float4 motion = aoTemporalMotion;
                        float confidenceThreshold = EFX_AO_OverrideMotion ? EFX_AO_MotionConfidence : -1.0;
                        // The AO history layout is RG16F: the frame tag rides
                        // in green (an RG16F sampler fills alpha with 1, so
                        // the shared chain must read the tag from the channel
                        // the layout actually carries). The helper returns
                        // the final feedback factor (History Weight scaled by
                        // the resample support and, when enabled, the
                        // adaptive-feedback and motion-decay modulations).
                        float cameraHistoryWeight = EFX_TimeNormalizedHistoryWeight(
                            EFX_AO_HistoryWeight, EFX_AO_FrameTimeMs)
                            * saturate(EFX_AO_CameraResponse);
                        if (positionSpace == 3)
                        {
                            cameraHistoryWeight *= EFX_CameraProjection_MotionWeightedFactor(
                                EFX_Motion_Confidence(motion),
                                EFX_Motion_VelocityPixels(motion));
                        }
                        float4 history = EFX_RT_TemporalHistory(uv, centerDepth, EFX_RT_AOHistoryPoint,
                            motion, (float)EFX_AO_FrameCount, confidenceThreshold,
                            true, true, ao.xxx, cameraHistoryWeight,
                            EFX_AO_AdaptiveFeedback, EFX_AO_MotionDecay, EFX_AO_CatmullRomHistory);
                        temporalSupport += history.a;
                        ao = lerp(ao, history.r, history.a);
                    }
                }
            }
        }
        else if (aoActive)
        {
            // reference deterministic gather ladder: 4/8/12/16 samples (was 4/6/8/12).
            // The denser kernel at the higher tiers reduces per-pixel variance
            // ~2x at Ultra (16 vs 12 taps) for the same depth-aware bilateral
            // weight, and the dyadic intermediate (8 at Balanced) matches the
            // R2 stratification of the ray-traced path's hemisphere sampler.
            int requestedSamples = (quality == 0) ? 4 : ((quality == 1) ? 8 : ((quality == 2) ? 12 : 16));
            float contactMode = (EFX_AO_Implementation == 4) ? 1.0 : 0.0;
            // View-relative radius: the screen-space footprint shrinks with distance so a
            // given radius covers a consistent world-space neighborhood. Without this,
            // near-field geometry inflates the kernel and paints artificial halos.
            float radiusUV = EFX_AO_RadiusUV(centerDepth, positionSpace);
            radiusUV *= EFX_QualityScale(quality) * lerp(1.0, 0.38, contactMode);
            // Soft depth window for occluders, scaled by the receiver's own depth.
            float falloffWindow = max(EFX_AO_DepthFalloff * max(centerDepth, 0.05), 1.0e-3);
            // Indoor/outdoor Depth Falloff adaptation: widen indoors (more
            // nearby occluders), narrow outdoors (reject distant-geometry
            // noise). At IndoorOutdoor = 0 identity (bit-identical).
            falloffWindow *= lerp(1.0, lerp(0.6, 1.4, indoor), EFX_AO_IndoorOutdoor);
            // Floored divisor hoisted out of the per-tap loops (bit-identical
            // value; the floor was re-derived for every HBAO+ tap).
            const float falloffWindowFloor = max(falloffWindow, EFX_EPSILON);
            float3 aoFootprintNormal = float3(0.0, 0.0, 1.0);
            if (positionSpace == 1 && !(EFX_AO_Implementation >= 5 && EFX_AO_Implementation <= 8))
            {
                if (!cameraProjectionResolved)
                {
                    EFX_AO_CameraTangentPair(EFX_FWActive, EFX_FW7RT.z, cameraTanV, cameraTanH);
                    cameraProjectionResolved = true;
                }
                float3 footprintPosC = EFX_RT_ViewPos(uv, centerDepth, cameraTanV, cameraTanH);
                float3 footprintPosL = EFX_RT_ViewPos(uv - float2(px.x, 0.0), dl, cameraTanV, cameraTanH);
                float3 footprintPosR = EFX_RT_ViewPos(uv + float2(px.x, 0.0), dr, cameraTanV, cameraTanH);
                float3 footprintPosU = EFX_RT_ViewPos(uv - float2(0.0, px.y), du, cameraTanV, cameraTanH);
                float3 footprintPosD = EFX_RT_ViewPos(uv + float2(0.0, px.y), dd, cameraTanV, cameraTanH);
                aoFootprintNormal = EFX_RT_NormalFromPositions(footprintPosC, footprintPosL, footprintPosR, footprintPosU, footprintPosD);
                if (EFX_AO_NormalSmoothing > 0.0)
                    aoFootprintNormal = EFX_SafeNormalize(lerp(aoFootprintNormal, EFX_AO_SmoothedNormalAt(uv), EFX_AO_NormalSmoothing));
            }
            if (EFX_AO_Implementation == 5 || EFX_AO_Implementation == 6 || EFX_AO_Implementation == 7 || EFX_AO_Implementation == 8)
            {
                // ---------------------------------------------------------
                // Shared GTAO slice scaffolding (all four GTAO estimators,
                // including the Multi-Layer dispatch below): normal
                // reconstruction, the view-space camera model and the
                // adaptive complexity probe are common; the estimator core
                // (the GTAO slice ladder, the radius/falloff mapping, the
                // per-implementation integration and the bent-normal
                // accumulation) lives in EFX_AO_GTAOVisibility above, so the
                // Multi-Layer implementation can run it twice at two radii
                // over this one scaffolding.
                //
                float2 pxG = ReShade::PixelSize;
                // Reuse the four cardinal depths fetched for the shared
                // estimator setup; the GTAO ring requires no extra depth reads.
                float dlG = dl;
                float drG = dr;
                float duG = du;
                float ddG = dd;
                // View-space camera model shared by the AO estimators.
                if (!cameraProjectionResolved)
                {
                    EFX_AO_CameraTangentPair(EFX_FWActive, EFX_FW7RT.z, cameraTanV, cameraTanH);
                    cameraProjectionResolved = true;
                }
                float tanVG = cameraTanV;
                float tanHG = cameraTanH;
                float3 posCG = EFX_RT_ViewPos(uv, centerDepth, tanVG, tanHG);
                float3 posLG = EFX_RT_ViewPos(uv - float2(pxG.x, 0), dlG, tanVG, tanHG);
                float3 posRG = EFX_RT_ViewPos(uv + float2(pxG.x, 0), drG, tanVG, tanHG);
                float3 posUG = EFX_RT_ViewPos(uv - float2(0, pxG.y), duG, tanVG, tanHG);
                float3 posDG = EFX_RT_ViewPos(uv + float2(0, pxG.y), ddG, tanVG, tanHG);
                float3 vsNormal = EFX_RT_NormalFromPositions(posCG, posLG, posRG, posUG, posDG);
                // Keep the GTAO view vector anchored to the shifted spatial
                // receiver, while the normal itself remains reconstructed
                // from the original receiver's depth neighborhood.
                float3 aoSpatialPosCG = EFX_RT_ViewPos(
                    aoSpatialUV, centerDepth, tanVG, tanHG);
                // Share one deterministic slice-noise sample between the broad
                // and contact GTAO layers in the Multi-Layer implementation.
                float2 gtaoNoise = EFX_RT_SampleXi(EFX_RT_IGN(pos.xy), 0);
                // Normal Smoothing substitution (the prefiltered-depth
                // lineage): replace the single-cross reconstruction with the
                // mip-0 prepass's edge-preserving blended normal behind the
                // slider. The prepass runs unconditionally earlier in this
                // technique, so the read is always same-frame fresh; at the
                // default 0 the fetch never executes (bit-identical).
                if (EFX_AO_NormalSmoothing > 0.0)
                {
                    vsNormal = EFX_SafeNormalize(lerp(vsNormal, EFX_AO_SmoothedNormalAt(uv), EFX_AO_NormalSmoothing));
                }
                // Adaptive complexity reuses the normal-estimation depth taps
                // (the shared probe, same form as the ring estimators; gated on
                // the RESOLVED policy per the shared override contract).
                if (samplingPolicyResolved == 1 || samplingPolicyResolved == 3)
                {
                    float depthRangeG = max(max(abs(centerDepth - dlG), abs(centerDepth - drG)),
                                            max(abs(centerDepth - duG), abs(centerDepth - ddG)));
                    edgeComplexity = saturate(depthRangeG * 32.0);
                }
                if (EFX_AO_Implementation == 8)
                {
                    // -----------------------------------------------------
                    // Multi-Layer GTAO (the two-layer composition lineage):
                    // the broad ambient layer at the full Occlusion Radius
                    // and the contact layer at the radius scaled by the
                    // Contact Radius Scale control, composed as
                    // 1 - (1 - coarse) x (1 - contact) so the two layers
                    // compose multiplicatively - each keeps its own
                    // meaning (broad ambient shadowing / tight contact
                    // darkening) instead of a single radius compromising
                    // between them. Both layers share the scaffolding (one
                    // normal reconstruction, one complexity probe) and the
                    // full slice x step ladder, so the implementation costs
                    // roughly twice a single GTAO estimate. Both layers run
                    // the bitmask core, so the published bent normal is the
                    // coarse layer's geometric receiver normal (the bitmask
                    // lineage has no arc to integrate).
                    // -----------------------------------------------------
                    float3 bentCoarse, bentContact;
                    float aoCoarse = EFX_AO_GTAOVisibility(aoSpatialUV, centerDepth, radiusUV, EFX_AO_GTAORadiusFalloff,
                        gtaoNoise, tanVG, tanHG, aoSpatialPosCG, vsNormal, quality, edgeComplexity, samplingPolicyResolved, asTargetMs, asMinRatio, bentCoarse);
                    float aoContact = EFX_AO_GTAOVisibility(aoSpatialUV, centerDepth, radiusUV * EFX_AO_ContactRadiusScale, EFX_AO_GTAORadiusFalloff,
                        gtaoNoise, tanVG, tanHG, aoSpatialPosCG, vsNormal, quality, edgeComplexity, samplingPolicyResolved, asTargetMs, asMinRatio, bentContact);
                    ao = 1.0 - (1.0 - aoCoarse) * (1.0 - aoContact);
                    gtaoBentNormal = bentCoarse;
                }
                else
                {
                    ao = EFX_AO_GTAOVisibility(aoSpatialUV, centerDepth, radiusUV, EFX_AO_GTAORadiusFalloff,
                        gtaoNoise, tanVG, tanHG, aoSpatialPosCG, vsNormal, quality, edgeComplexity, samplingPolicyResolved, asTargetMs, asMinRatio, gtaoBentNormal);
                }
                // Bent-normal bus: the GTAO dispatch's least-occluded
                // direction (the true arc-integral bent normal under the
                // Ground-Truth and Solid-Angle implementations, the geometric
                // receiver normal under the Bitmask lineage).
                bentBus = EFX_RT_OctEncode(gtaoBentNormal);
            }
            else if (EFX_AO_Implementation == 9)
            {
                // -----------------------------------------------------
                // HBAO+ (the NVIDIA horizon-based AO lineage with
                // viewing-angle bias and multi-quad sampling): each
                // slice samples four taps along its direction at
                // increasing radii using the (t+0.5)/4 spacing (the
                // lineage's multi-quad scheme that covers the full
                // occlusion radius without a wasted zero-radius
                // first sample), the horizon angle is recovered
                // from foreground depth rise over reconstructed view-space
                // lateral distance, the explicit view-bias subtracts from the
                // horizon sine to suppress the self-occlusion that
                // plagues near-viewing angles, and the per-slice
                // occlusion accumulates across the slices. Distinct
                // character from the GTAO estimators (smoother, less
                // contrasty) thanks to the explicit bias and the
                // multi-quad radial distribution. Shares the
                // view-relative radius and the shared depth-falloff
                // window. Quality requests 1/2/3/4 slices at
                // Performance / Balanced / Quality / Ultra, with adaptive
                // policies allowed to reduce slices under complexity or
                // frame-time pressure. Four radial taps remain fixed.
                // Strength and
                // Intensity are applied at the composite stage as
                // for every other implementation; the estimator
                // itself yields raw occlusion in [0,1].
                // -----------------------------------------------------
                int requestedHbaoSlices = (quality == 0) ? 1
                                        : (quality == 1) ? 2
                                        : (quality == 2) ? 3 : 4;
                int hbaoSlices = max(EFX_AdaptiveSampleCount(
                    requestedHbaoSlices, 1, samplingPolicyResolved,
                    edgeComplexity, EFX_AO_FrameTimeMs,
                    asTargetMs, asMinRatio), 1);
                // Per-pixel deterministic jitter so the slice
                // directions rotate per-pixel without temporal
                // flicker (the shared IGN hash + R2 sequence the
                // ray-traced estimator uses). The x channel rotates
                // the slice angle, the y channel is reserved for a
                // future per-tap stride dither.
                float2 hbaoNoise = EFX_RT_SampleXi(EFX_RT_IGN(pos.xy), 0);
                // HBAO+ now uses the shared camera model because a valid
                // horizon angle requires consistent view-space distances.
                if (!cameraProjectionResolved)
                {
                    EFX_AO_CameraTangentPair(EFX_FWActive, EFX_FW7RT.z, cameraTanV, cameraTanH);
                    cameraProjectionResolved = true;
                }
                float3 hbaoCenterPos = EFX_RT_ViewPos(aoSpatialUV, centerDepth, cameraTanV, cameraTanH);
                float hbaoSliceInv = rcp(max((float)hbaoSlices, 1.0));
                float hbaoAccum = 0.0;
                [loop] for (int s = 0; s < 4; ++s)
                {
                    // Positive if-guard (uniform-coherent per quality
                    // tier; the variable slice count is expressed as
                    // a guarded body, not a dynamic continue - the
                    // suite's SM3 portability rule).
                    [flatten] if (s < hbaoSlices)
                    {
                        float sliceAngle = ((float)s + hbaoNoise.x) * 3.14159265359 * hbaoSliceInv;
                        float2 sliceDir = float2(cos(sliceAngle), sin(sliceAngle));
                        float sliceFootprintScale = (positionSpace == 1)
                            ? EFX_CameraProjection_TangentFootprintScale(aoFootprintNormal, sliceDir) : 1.0;
                        // Multi-quad radial distribution: (t+0.5)/4
                        // places each tap at the midpoint of its
                        // quarter, so the four taps cover the full
                        // occlusion radius without a wasted
                        // zero-radius first sample.
                        float maxHorizon = 0.0;
                        [loop] for (int t = 0; t < 4; ++t)
                        {
                            float sampleRadius = ((float)t + 0.5) * 0.25 * radiusUV * sliceFootprintScale;
                            float2 sampleUV = aoSpatialUV + sliceDir * sampleRadius;
                            float2 hbaoHalfTexel = ReShade::PixelSize * 0.5;
                            // Out-of-screen geometry is unknown; do not
                            // synthesize an occluder from clamped border depth.
                            if (sampleUV.x >= hbaoHalfTexel.x && sampleUV.y >= hbaoHalfTexel.y
                                && sampleUV.x <= 1.0 - hbaoHalfTexel.x
                                && sampleUV.y <= 1.0 - hbaoHalfTexel.y)
                            {
                                float sampleDepth = EFX_SampleDepth(sampleUV);
                                float3 samplePos = EFX_RT_ViewPos(sampleUV, sampleDepth, cameraTanV, cameraTanH);
                                float3 sampleDelta = samplePos - hbaoCenterPos;
                                // Linear depth grows away from the camera,
                                // so a nearer sample raises the horizon.
                                // Measure rise and lateral distance in the
                                // same reconstructed view-space coordinate system.
                                float horizonRise = centerDepth - sampleDepth - EFX_AO_Bias;
                                float lateralDistance = length(sampleDelta.xy);
                                float horizon = atan2(horizonRise, max(lateralDistance, EFX_EPSILON));
                                // Depth Falloff rejects unrelated far geometry
                                // before it can influence the slice horizon.
                                float falloffWeight = saturate(1.0 - abs(sampleDepth - centerDepth) / falloffWindowFloor);
                                horizon *= falloffWeight;
                                maxHorizon = max(maxHorizon, horizon);
                            }
                        }
                        // Viewing-angle bias (the HBAO+ lineage's
                        // small constant): subtracting it from the
                        // horizon angle suppresses the self-occlusion
                        // that plagues near-viewing angles, and the
                        // max(.,0) clamps the slice's contribution to
                        // non-negative occlusion.
                        float viewBias = EFX_AO_HBAOViewBias;
                        float occ = max(sin(maxHorizon - viewBias), 0.0);
                        hbaoAccum += occ * hbaoSliceInv;
                    }
                }
                // hbaoAccum is the mean per-slice occlusion (the sine of the
                // blocking horizon), which is already the effect's occlusion
                // contract; the composite darkens by (1 - ao).
                ao = saturate(hbaoAccum);
            }
            else
            {
                // Cache the cardinal depths because they are the first four AO taps anyway.
                // Adaptive modes derive local geometric complexity from these same samples,
                // so no additional depth reads are required for the decision.
                float axisFootprintX = (positionSpace == 1)
                    ? EFX_CameraProjection_TangentFootprintScale(aoFootprintNormal, float2(1.0, 0.0)) : 1.0;
                float axisFootprintY = (positionSpace == 1)
                    ? EFX_CameraProjection_TangentFootprintScale(aoFootprintNormal, float2(0.0, 1.0)) : 1.0;
                float4 axisDepths = float4(
                    EFX_SampleDepth(aoSpatialUV + float2(radiusUV * axisFootprintX, 0.0)),
                    EFX_SampleDepth(aoSpatialUV - float2(radiusUV * axisFootprintX, 0.0)),
                    EFX_SampleDepth(aoSpatialUV + float2(0.0, radiusUV * axisFootprintY)),
                    EFX_SampleDepth(aoSpatialUV - float2(0.0, radiusUV * axisFootprintY)));
                if (samplingPolicyResolved == 1 || samplingPolicyResolved == 3)
                {
                    float depthRange = max(max(abs(axisDepths.x - centerDepth), abs(axisDepths.y - centerDepth)),
                                           max(abs(axisDepths.z - centerDepth), abs(axisDepths.w - centerDepth)));
                    edgeComplexity = saturate(depthRange * 32.0);
                }
                int sampleCount = max(EFX_AdaptiveSampleCount(requestedSamples, min(4, requestedSamples),
                    samplingPolicyResolved, edgeComplexity, EFX_AO_FrameTimeMs,
                    asTargetMs, asMinRatio), 1);
                float occlusionSum = 0.0;
                float weightSum = 0.0;
                float horizonAccum = 0.0;
                float maxHorizon = 0.0;
                // Selector flags are uniform for a draw, so loop iterations do not branch per pixel.
                float multiRadius = (EFX_AO_Implementation == 2) ? 1.0 : 0.0;
                float bilateral = (EFX_AO_Implementation == 3) ? 1.0 : 0.0;
                float depthResponse = (EFX_AO_Implementation == 1) ? 80.0 : lerp(55.0, 125.0, contactMode);
                float avgWeight = (EFX_AO_Implementation == 1) ? 0.65 : ((EFX_AO_Implementation == 4) ? 1.25 : 1.0);
                float horizonWeight = (EFX_AO_Implementation == 1) ? 0.45 : ((EFX_AO_Implementation == 2) ? 0.3 : ((EFX_AO_Implementation == 3) ? 0.2 : ((EFX_AO_Implementation == 4) ? 0.15 : 0.0)));
                // The geometric horizon uses receiver-relative view-space
                // distance. The depth-delta sign rejects samples in front of
                // the receiver, so a separate normal-agreement factor is not
                // needed for this deterministic gather.
                if (!cameraProjectionResolved)
                {
                    EFX_AO_CameraTangentPair(EFX_FWActive, EFX_FW7RT.z, cameraTanV, cameraTanH);
                    cameraProjectionResolved = true;
                }
                float aoTanV = cameraTanV;
                float aoTanH = cameraTanH;
                float3 aoPosC = EFX_RT_ViewPos(aoSpatialUV, centerDepth, aoTanV, aoTanH);
                // Loop-invariant: the indoor/outdoor depth-bias offset is the
                // same scalar for every tap of the gather (uniforms and the
                // indoor classification are resolved before the loop), so it
                // is subtracted from a hoisted constant instead of being
                // re-derived per tap (bit-identical value).
                const float indoorBiasOffset = (1.0 - indoor) * 0.005 * EFX_AO_IndoorOutdoor;

                [loop] for (int i = 0; i < sampleCount; ++i)
                {
                    float extraRadius = multiRadius * step(4.0, (float)i);
                    float radiusScale = lerp(1.0, 1.8, extraRadius);
                    // Multi-Radius revisits the cardinal directions on the wider ring so
                    // the outer taps form a true second radial scale; the clamp keeps the
                    // discarded select operand in bounds for every i.
                    int dirIndex = (multiRadius > 0.5 && i >= 4) ? clamp(i - 4, 0, 11) : i;
                    float directionFootprint = (positionSpace == 1)
                        ? EFX_CameraProjection_TangentFootprintScale(aoFootprintNormal, directions[dirIndex]) : 1.0;
                    float2 sampleUV = aoSpatialUV + directions[dirIndex] * (radiusUV * radiusScale * directionFootprint);
                    float sampleDepth = (i < 4) ? EFX_AxisDepthAt(axisDepths, i) : EFX_SampleDepth(sampleUV);
                    float3 samplePos = EFX_RT_ViewPos(sampleUV, sampleDepth, aoTanV, aoTanH);
                    float3 toSample = samplePos - aoPosC;
                    float depthDelta = centerDepth - sampleDepth - EFX_AO_Bias;
                    // Indoor/outdoor Depth Bias adaptation: extra tolerance
                    // outdoors to suppress self-occlusion noise across vast
                    // depth ranges. At IndoorOutdoor = 0 the extra is 0.
                    depthDelta -= indoorBiasOffset;
                    // Depth-difference soft window (EFX_AO_DepthFalloff): occluders far
                    // from the receiver depth fade out of the estimate instead of
                    // darkening it, which is what removes far-wall/background halos.
                    float falloffWeight = saturate(1.0 - abs(sampleDepth - centerDepth) / falloffWindow);
                    // HBAO-style geometric horizon (the HBAO/GTAO reference lineage):
                    // the sine of the horizon angle is the depth difference divided by
                    // the view-space distance to the sample — more physically accurate
                    // than the linear depthDelta * depthResponse approximation, which
                    // doesn't account for the geometric relationship between the depth
                    // difference and the distance. Blended with the existing linear
                    // occlusion through the exposed Geometric Horizon Fusion slider
                    // (the 0.5 default is the reference-tuned 50/50 blend, bit-identical

                    float geometricHorizon = saturate(depthDelta / max(length(toSample), EFX_EPSILON));
                    float sampleOcclusion = lerp(saturate(depthDelta * depthResponse), geometricHorizon, EFX_AO_GeometricHorizonFusion);
                    float edgeWeight = lerp(1.0, rcp(1.0 + abs(sampleDepth - centerDepth) * 80.0), bilateral);
                    float sampleWeight = edgeWeight * falloffWeight;
                    occlusionSum += sampleOcclusion * sampleWeight;
                    weightSum += sampleWeight;
                    // GTAO-style horizon integration: each direction contributes only its
                    // elevation gain over the running maximum height (H - maxH
                    // accumulation), so already-occluded azimuths never count twice. The
                    // elevation proxy is windowed by the same falloff so far geometry
                    // cannot raise the horizon.
                    float elevation = sampleOcclusion * falloffWeight;
                    horizonAccum += max(elevation - maxHorizon, 0.0);
                    maxHorizon = max(maxHorizon, elevation);
                }

                // The gain accumulator telescopes to the running horizon maximum, so it
                // is already normalized to [0, 1] and needs no division by sample count.
                // Weight-floor normalization: when most ring taps sit outside the depth
                // window the occlusion ratio decays toward zero instead of being
                // amplified by the few remaining samples, so halos cannot reappear at
                // silhouettes; with the default falloff the floor never binds on flat
                // surfaces and the estimate stays the plain weighted average.
                float occlusion = occlusionSum / max(weightSum, 0.35 * (float)sampleCount);
                occlusion = saturate(occlusion * avgWeight + horizonAccum * horizonWeight);
                ao = occlusion;
            }
        }
        // The march additionally requires a live term: strength 0 subtracts
        // exactly nothing from the running shadow (each contribution multiplies
        // by 0), and a zero march distance samples only the receiver texel, so
        // both degenerate settings resolve to the fully-unshadowed 1.0 the
        // initialization already holds. Skipping keeps every configuration that
        // cannot darken bit-exact while removing the 4-16 march taps.
        if (shadowActive && centerDepth < EFX_AO_SkyDepthThreshold())
        {
            // Shadow marching uses its own quality ladder (4/8/12/16), routes
            // through the shared adaptive policy, and stays clamped to 16 taps.
            int shadowRequested = (quality == 0) ? 4 : ((quality == 1) ? 8 : ((quality == 2) ? 12 : 16));
            int shadowCount = EFX_AdaptiveSampleCount(shadowRequested, min(4, shadowRequested),
                samplingPolicyResolved, shadowEdgeComplexity, EFX_AO_FrameTimeMs,
                asTargetMs, asMinRatio);
            // The shadow budget uses its own fixed depth ring, so the selected
            // AO Implementation cannot change the directional shadow samples.
            // The optional view-space core still shares camera and RT settings.
            if (EFX_AO_ShadowMarchCore == 0)
                shadowTerm = EFX_AO_ShadowTerm(aoSpatialUV, centerDepth, min(shadowCount, 16));
            else
            {
                if (!cameraProjectionResolved)
                {
                    EFX_AO_CameraTangentPair(EFX_FWActive, EFX_FW7RT.z, cameraTanV, cameraTanH);
                    cameraProjectionResolved = true;
                }
                shadowTerm = EFX_AO_ShadowTermViewSpace(aoSpatialUV, centerDepth, min(shadowCount, 16),
                                                        cameraTanV, cameraTanH, rtState.rayLength);
            }
        }
        // AO temporal payload and directional shadow visibility stay separate:
        // AO's RT emphasis is carried only in aoRTGate, while Shadow Casting
        // applies the shared outdoor emphasis to its independent visibility.
        // A neutral shadowTerm of 1.0 leaves the shadow contribution unchanged.
        aoRTGate = (aoActive && rtEnableResolved) ? rtEmphasis : 1.0;
        shadowVisibility = lerp(1.0, shadowTerm, rtEmphasis);
    }
    // Every estimator publishes pre-Strength occlusion. The composite applies
    // Strength once, so temporal history remains independent of display strength.
    float payload = ao;

    // View 6 reports combined visible occlusion in R, raw directional shadow
    // visibility in G and actual temporal support in B.
    const float diagnosticOcclusion = 1.0
        - (1.0 - saturate(payload * aoRTGate)) * shadowVisibility;
    float3 diagnostic = (debugMode == 6)
        ? float3(saturate(diagnosticOcclusion), shadowTerm, temporalSupport)
        : saturate(payload).xxx;
    // RGBA16F handoff: R = AO payload, G = active region,
    // B = independent shadow visibility, A = RT-only AO emphasis.
    payloadOut = (debugMode == 6)
        ? float4(diagnostic, 0.0)
        : float4(payload, region, shadowVisibility, aoRTGate);
    bentOut = bentBus;

}


// Resolve local/Framework resolution independently of Quality. The shared
// resolver clamps hand-edited values and returns Full when Framework is absent.
int EFX_AO_ResolvedResolution()
{
    const float4 fw0 = EFX_Kernel_Texel(0);
    const bool frameworkActive = EFX_Kernel_FrameworkActive(fw0, EFX_AO_FrameCount);
    const float4 fw8 = (frameworkActive && EFX_AO_Resolution == EFX_KERNEL_RESOLUTION_GLOBAL)
        ? EFX_Kernel_Texel(8) : 0.0.xxxx;
    return EFX_Kernel_Resolution(EFX_AO_Resolution, frameworkActive, (int)fw8.y);
}

// True when the active estimator writes a real bent normal to the bent-normal
// bus: the GTAO cores on the deterministic path, or any core under the
// ray-traced estimator. Ring-gather and HBAO+ estimators publish the
// octahedral no-data sentinel by contract, so a sentinel upsample is their
// expected result, not evidence of a sky-contaminated footprint.
bool EFX_AO_BentNormalPublished()
{
    if (EFX_AO_Implementation >= 5 && EFX_AO_Implementation <= 8)
        return true;
    // Framework-inherited Ray Tracing master switch (texel 7.x), the same
    // resolution EFX_AO_PyramidConsumed applies.
    if (EFX_AO_OverrideRT)
        return true;
    const float4 fw0 = EFX_Kernel_Texel(0);
    const bool frameworkActive = EFX_Kernel_FrameworkActive(fw0, EFX_AO_FrameCount);
    return frameworkActive && EFX_Kernel_Texel(7).x > 0.5;
}

// Downsample full-resolution depth into a representative surface guide.
// R = nearest depth, G/B = representative source-pixel offset from the coarse
// center, A = min/max depth range across the source footprint. Integer source
// coordinates keep partial edge blocks at odd sizes inside the backbuffer.
float4 EFX_AO_BuildDepthGuideHalf(float4 pos, float2 uv)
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
    return float4(minimumDepth, representativeOffset,
                  max(maximumDepth - minimumDepth, 0.0));
}

float4 EFX_AO_BuildDepthGuideQuarter(float4 pos, float2 uv)
{
    const float2 px = ReShade::PixelSize;
    const int2 sourceBase = (int2)pos.xy * 4;
    float minimumDepth = 1.0;
    float maximumDepth = 0.0;
    float2 representativeOffset = 0.0.xx;
    // Keep the quarter-resolution 16-depth reduction compact in generated
    // HLSL. The rolled y/x traversal preserves tap order and min-depth ties.
    [loop] for (int y = 0; y < 4; ++y)
    {
        [loop] for (int x = 0; x < 4; ++x)
        {
            const int2 sourcePixel = min(sourceBase + int2(x, y),
                int2(BUFFER_WIDTH - 1, BUFFER_HEIGHT - 1));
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
    return float4(minimumDepth, representativeOffset,
                  max(maximumDepth - minimumDepth, 0.0));
}

// Coarse estimator wrappers publish both AO payload and octahedral bent
// normals. The underlying estimator continues to read full-resolution depth,
// Hi-Z and smoothed-normal guides at the representative receiver coordinate.
void EFX_AO_EstimateHalfPS(float4 pos : SV_Position, float2 uv : TEXCOORD,
                           out float4 guideOut : SV_Target0,
                           out float4 payloadOut : SV_Target1,
                           out float2 bentOut : SV_Target2)
{
    // Initialize all render targets before any bypass or resolution gate.
    guideOut = float4(1.0, 0.0, 0.0, 1.0);
    payloadOut = 0.0.xxxx;
    bentOut = float2(2.0, 2.0);

    if (EFX_AO_EstimatorBypassed())
    {
        guideOut = float4(1.0, 0.0, 0.0, 1.0);
        payloadOut = 0.0.xxxx;
        bentOut = float2(2.0, 2.0);
        return;
    }

    if (EFX_AO_ResolvedResolution() != EFX_KERNEL_RESOLUTION_HALF)
    {
        guideOut = float4(1.0, 0.0, 0.0, 1.0);
        payloadOut = 0.0.xxxx;
        bentOut = float2(2.0, 2.0);
        return;
    }
    // Guide generation and AO evaluation share one MRT draw at the selected
    // coarse grid. The guide remains available for full-resolution lifting.
    guideOut = EFX_AO_BuildDepthGuideHalf(pos, uv);
    const float2 sampleUV = EFX_ClampUV(uv + guideOut.gb * ReShade::PixelSize);
    const float4 samplePos = float4(sampleUV / ReShade::PixelSize, pos.zw);
    EFX_AO_EstimateCore(samplePos, sampleUV, payloadOut, bentOut);
}

void EFX_AO_EstimateQuarterPS(float4 pos : SV_Position, float2 uv : TEXCOORD,
                              out float4 guideOut : SV_Target0,
                              out float4 payloadOut : SV_Target1,
                              out float2 bentOut : SV_Target2)
{
    // Initialize all render targets before any bypass or resolution gate.
    guideOut = float4(1.0, 0.0, 0.0, 1.0);
    payloadOut = 0.0.xxxx;
    bentOut = float2(2.0, 2.0);

    if (EFX_AO_EstimatorBypassed())
    {
        guideOut = float4(1.0, 0.0, 0.0, 1.0);
        payloadOut = 0.0.xxxx;
        bentOut = float2(2.0, 2.0);
        return;
    }

    if (EFX_AO_ResolvedResolution() != EFX_KERNEL_RESOLUTION_QUARTER)
    {
        guideOut = float4(1.0, 0.0, 0.0, 1.0);
        payloadOut = 0.0.xxxx;
        bentOut = float2(2.0, 2.0);
        return;
    }
    guideOut = EFX_AO_BuildDepthGuideQuarter(pos, uv);
    const float2 sampleUV = EFX_ClampUV(uv + guideOut.gb * ReShade::PixelSize);
    const float4 samplePos = float4(sampleUV / ReShade::PixelSize, pos.zw);
    EFX_AO_EstimateCore(samplePos, sampleUV, payloadOut, bentOut);
}

// Bent normals are vectors, not colors: decode each valid octahedral sample,
// depth/range-weight the vectors, normalize, then re-encode the result.
float2 EFX_AO_BilateralUpsampleBent(float2 uv, float receiverDepth,
                                    sampler2D coarseBentPoint,
                                    sampler2D coarseGuidePoint,
                                    float2 coarseTexel, float depthThreshold)
{
    const float2 texelUV = uv / max(coarseTexel, EFX_EPSILON.xx) - 0.5;
    const float2 lower = floor(texelUV);
    const float2 f = frac(texelUV);
    const float2 baseUV = (lower + 0.5) * coarseTexel;
    const float2 uv00 = EFX_ClampUV(baseUV);
    const float2 uv10 = EFX_ClampUV(baseUV + float2(coarseTexel.x, 0.0));
    const float2 uv01 = EFX_ClampUV(baseUV + float2(0.0, coarseTexel.y));
    const float2 uv11 = EFX_ClampUV(baseUV + coarseTexel);
    const float2 e00 = tex2Dlod(coarseBentPoint, float4(uv00, 0.0, 0.0)).rg;
    const float2 e10 = tex2Dlod(coarseBentPoint, float4(uv10, 0.0, 0.0)).rg;
    const float2 e01 = tex2Dlod(coarseBentPoint, float4(uv01, 0.0, 0.0)).rg;
    const float2 e11 = tex2Dlod(coarseBentPoint, float4(uv11, 0.0, 0.0)).rg;
    const float4 g00 = tex2Dlod(coarseGuidePoint, float4(uv00, 0.0, 0.0));
    const float4 g10 = tex2Dlod(coarseGuidePoint, float4(uv10, 0.0, 0.0));
    const float4 g01 = tex2Dlod(coarseGuidePoint, float4(uv01, 0.0, 0.0));
    const float4 g11 = tex2Dlod(coarseGuidePoint, float4(uv11, 0.0, 0.0));
    const float4 spatial = float4((1.0 - f.x) * (1.0 - f.y),
                                  f.x * (1.0 - f.y),
                                  (1.0 - f.x) * f.y,
                                  f.x * f.y);
    const float depthScale = max(receiverDepth, 0.05);
    const float relativeThreshold = max(depthThreshold, 1.0e-4);
    float4 weights = spatial * float4(
        EFX_Upsample_DepthWeight(g00.r, receiverDepth, relativeThreshold),
        EFX_Upsample_DepthWeight(g10.r, receiverDepth, relativeThreshold),
        EFX_Upsample_DepthWeight(g01.r, receiverDepth, relativeThreshold),
        EFX_Upsample_DepthWeight(g11.r, receiverDepth, relativeThreshold));
    weights *= exp2(-float4(g00.a, g10.a, g01.a, g11.a)
                    / (depthScale * relativeThreshold));
    const bool v00 = all(abs(e00) < 1.5);
    const bool v10 = all(abs(e10) < 1.5);
    const bool v01 = all(abs(e01) < 1.5);
    const bool v11 = all(abs(e11) < 1.5);
    weights *= float4(v00 ? 1.0 : 0.0, v10 ? 1.0 : 0.0,
                      v01 ? 1.0 : 0.0, v11 ? 1.0 : 0.0);
    const float weightSum = weights.x + weights.y + weights.z + weights.w;
    float3 normalAccum = 0.0.xxx;
    if (v00) normalAccum += EFX_RT_OctDecode(e00) * weights.x;
    if (v10) normalAccum += EFX_RT_OctDecode(e10) * weights.y;
    if (v01) normalAccum += EFX_RT_OctDecode(e01) * weights.z;
    if (v11) normalAccum += EFX_RT_OctDecode(e11) * weights.w;

    float2 result = float2(2.0, 2.0);
    if (weightSum >= 1.0e-4 && dot(normalAccum, normalAccum) >= 1.0e-6)
        result = EFX_RT_OctEncode(normalAccum * rsqrt(dot(normalAccum, normalAccum)));
    return result;
}

// Full-resolution publication keeps the existing history, Lighting-family
// bent-normal bus, USRR and composite contracts unchanged.
void EFX_AO_EstimatePS(float4 pos : SV_Position, float2 uv : TEXCOORD,
                       out float4 payloadOut : SV_Target0,
                       out float2 bentOut : SV_Target1)
{
    payloadOut = 0.0.xxxx;
    bentOut = float2(2.0, 2.0);

    if (EFX_AO_EstimatorBypassed())
    {
        payloadOut = 0.0.xxxx;
        bentOut = float2(2.0, 2.0);
        return;
    }

    // Single dispatch of the estimator core. The previous fallback ladder
    // called EFX_AO_EstimateCore once per bail-out branch (three inline
    // copies of the full estimator pipeline per compiled pass); funneling
    // every bail-out into one call keeps the compiled pass to a single copy
    // while preserving the gate order, the gate inputs and the outputs
    // bit-for-bit.
    const int resolution = EFX_AO_ResolvedResolution();
    bool evaluateCore = (resolution == EFX_KERNEL_RESOLUTION_FULL);
    if (!evaluateCore)
    {
        const float receiverDepth = EFX_SampleDepth(uv);
        // A coarse AO estimate can contain nearby geometry within a footprint
        // that also covers sky. Keep that estimate off sky receiver pixels.
        if (receiverDepth >= EFX_AO_SkyDepthThreshold()) return;
        const bool bentNormalPublished = EFX_AO_BentNormalPublished();
        if (resolution == EFX_KERNEL_RESOLUTION_HALF)
        {
            const float2 coarseTexel = rcp(float2((BUFFER_WIDTH + 1) / 2,
                                                  (BUFFER_HEIGHT + 1) / 2));
            payloadOut = EFX_BilateralUpsampleRGBA(uv, receiverDepth,
                EFX_AO_TemporalHalfPoint, EFX_AO_HalfDepthGuidePoint,
                coarseTexel, 0.02);
            bentOut = EFX_AO_BilateralUpsampleBent(uv, receiverDepth,
                EFX_AO_BentNormalsHalfPoint, EFX_AO_HalfDepthGuidePoint,
                coarseTexel, 0.02);
        }
        else
        {
            const float2 coarseTexel = rcp(float2((BUFFER_WIDTH + 3) / 4,
                                                  (BUFFER_HEIGHT + 3) / 4));
            payloadOut = EFX_BilateralUpsampleRGBA(uv, receiverDepth,
                EFX_AO_TemporalQuarterPoint, EFX_AO_QuarterDepthGuidePoint,
                coarseTexel, 0.02);
            bentOut = EFX_AO_BilateralUpsampleBent(uv, receiverDepth,
                EFX_AO_BentNormalsQuarterPoint, EFX_AO_QuarterDepthGuidePoint,
                coarseTexel, 0.02);
        }
        // Keep thin silhouettes and disocclusions on the original estimator.
        evaluateCore = (payloadOut.a < 0.0
            || (bentNormalPublished && all(abs(bentOut) > 1.5)));
    }
    if (evaluateCore)
    {
        EFX_AO_EstimateCore(pos, uv, payloadOut, bentOut);
    }
}


// ---------------------------------------------------------------------------
// Composite pass: applies the Strength / Intensity mapping to the stored
// estimate, routes the result through the shared blending / Debanding &
// Dithering contracts, and renders the shared and effect-specific debug
// views. The sampled source is handed back so the caller does not re-fetch it.
// ---------------------------------------------------------------------------
void EFX_AO_CompositeBody(float4 pos, float2 uv, out float4 compositeOut,
                           out float4 sampledSource)
{
    float4 src = EFX_SampleColor(uv);
    compositeOut = src;
    sampledSource = src;
    float4 EFX_FW0 = EFX_Kernel_Texel(0);
    float4 EFX_FW1 = EFX_Kernel_Texel(1);
    float4 EFX_FW2 = EFX_Kernel_Texel(2);
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_AO_FrameCount);
    // Ray Tracing resolution (the shared override contract): texel 7.x carries
    // the framework's global Enable Ray Tracing master switch. Without the
    // local override, the framework switch gates the ray-traced estimator;
    // without the framework the local Override Ray Tracing toggle applies.
    const bool rtControlsNeeded = EFX_FWActive && !EFX_AO_OverrideRT;
    const float4 EFX_FW7RT = rtControlsNeeded
        ? EFX_Kernel_Texel(7) : 0.0.xxxx;
    // This pass consumes only the resolved RT enable flag; shared
    // ray length, camera FOV and jitter are resolved in the estimate pass.
    const float4 EFX_FW8RT = 0.0.xxxx;
    const EFX_RTGlobalState rtState = EFX_Kernel_RTState(EFX_AO_OverrideRT, EFX_FWActive, EFX_FW7RT, EFX_FW8RT, EFX_AO_RTRayLength, EFX_AO_RTJitterPattern);
    const bool rtEnableResolved = rtState.enabled;
    const EFX_DepthState depthState = EFX_Kernel_DepthState(EFX_AO_OverrideDepth, EFX_AO_DepthLayer, EFX_AO_DepthNear, EFX_AO_DepthFar, EFX_AO_DepthCull, EFX_AO_DepthAvailable, EFX_FWActive, EFX_FW0, EFX_FW1);
    const int blendMode = EFX_Kernel_PickI(EFX_AO_OverrideBlend, EFX_AO_Blend, EFX_FWActive, (int)EFX_FW2.x, EFX_KERNEL_BLEND_MODE);
    const float opacity = EFX_Kernel_PickF(EFX_AO_OverrideBlend, EFX_AO_Opacity, EFX_FWActive, EFX_FW2.y, EFX_KERNEL_OPACITY);
    int debugMode = EFX_Kernel_Debug(EFX_AO_Debug, EFX_FWActive, (int)EFX_FW2.a);
    // Screenshot guard (the suite contract): while ReShade captures a
    // screenshot, every diagnostic view (2 and above) collapses to Normal
    // for this frame so no diagnostic can leak into the capture through
    // this pass. The fetch runs only while a diagnostic view is selected;
    // with the framework inactive the guard is inert.
    if (debugMode >= 2 && EFX_FWActive && EFX_Kernel_Texel(9).w > 0.5)
        debugMode = 0;
    // Framework DD controls are needed only for shared diagnostic previews.
    // A local override resolves from local sliders; normal override-off output
    // already inherits the Framework's full-screen DD pass.
    // Texel 4 feeds the override-off shared preview AND the local override's
    // Global sampling entry (the resolver's two-hop reads the framework
    // sampling tier from texel 4.w in that combination, so zeroing it would
    // silently demote the local Global entry to the Performance tier). Texel
    // 5 is never consumed under the override (every texel-5 field routes to
    // the local controls).
    const bool ddLocalGlobalSampling = EFX_AO_OverrideDD && EFX_FWActive
        && clamp(EFX_AO_DebandSampling, 0, EFX_QUALITY_GLOBAL) == EFX_QUALITY_GLOBAL;
    const bool ddNeedsFramework = !EFX_AO_OverrideDD && EFX_FWActive && depthState.usable
        && (debugMode >= 8 && debugMode <= 10);
    float4 EFX_FW4 = (ddNeedsFramework || ddLocalGlobalSampling)
                   ? EFX_Kernel_Texel(4) : 0.0.xxxx;
    float4 EFX_FW5 = ddNeedsFramework ? EFX_Kernel_Texel(5) : 0.0.xxxx;
    const EFX_DebandDitherState ddState = EFX_Kernel_DebandDitherState(EFX_AO_OverrideDD, EFX_AO_DebandMode, EFX_AO_DebandStrength, EFX_AO_DebandThreshold, EFX_AO_DebandSampling, EFX_AO_DitherMode, EFX_AO_DitherStrength, EFX_AO_OutputBitDepth, EFX_FWActive, EFX_FW4, EFX_FW5, (int)EFX_FW2.z);
    // FilmGrainDelta is an exact zero when the local override is off; when
    // enabled, GrainState is resolved entirely from the effect-local sliders.
    float4 EFX_FW10 = 0.0.xxxx;
    float4 EFX_FW11 = 0.0.xxxx;
    const EFX_GrainState grainState = EFX_Kernel_GrainState(EFX_AO_OverrideGrain, EFX_AO_Grain, EFX_AO_GrainAmount, EFX_AO_GrainSize,
                                                            EFX_AO_GrainAnchor, EFX_AO_GrainShadowReach, EFX_AO_GrainHighlightReach,
                                                            EFX_AO_GrainDecorrelation, EFX_AO_GrainAnimationSpeed, EFX_FWActive, EFX_FW10, EFX_FW11);
    if (!depthState.usable)
    {
        compositeOut = EFX_DebugOutput(src, src, src, debugMode, float3(1.0, 0.0, 1.0), uv, EFX_FWActive,
                               depthState.layer, depthState.nearBound, depthState.farBound, depthState.cull, depthState.usable);
        return;
    }
    // The effect-specific diagnostic handoff: view 6 renders the estimator
    // intermediates the estimate pass stored in the payload slots. The
    // payload fetch is hoisted above the diagnostic branch so both forms

    // sampler, same coordinate - was bit-identical: exactly one fetch
    // executes per path, now written once).
    float4 stored4 = tex2Dlod(EFX_AO_TemporalPoint, float4(EFX_ClampUV(uv), 0.0, 0.0));
    if (debugMode == 6)
    {
        compositeOut = float4(stored4.rgb, 1.0);
        return;
    }
    // [branch]: uniform diagnostic-view guard; the classifier's five depth
    // fetches stay skipped on non-diagnostic frames.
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
        // matching the estimate pass). Works whether or not the AO estimator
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
        float openness = EFX_EnvironmentOpenness();
        indoor *= (1.0 - openness);
        float3 dbg = float3(0.0, indoor * 0.85, (1.0 - indoor) * 0.85) + src.rgb * 0.15;
        compositeOut = float4(dbg, 1.0);
        return;
    }
    float2 stored = stored4.rg;
    float payload = stored.r;
    // R/G retain temporal AO payload and region. B/A carry independent
    // shadow visibility and RT-only AO emphasis. Neutral bypass payloads
    // clear RGBA, so restore identity values whenever a feature is inactive.
    const bool aoPayloadActive =
        EFX_AO_Strength > 0.0 && EFX_AO_Intensity > 0.0;
    const bool shadowContributionActive = EFX_AO_Shadows
        && EFX_AO_ShadowStrength > 0.0 && EFX_AO_ShadowDistance > 0.0;
    const float shadowVisibility = shadowContributionActive
        ? saturate(stored4.b) : 1.0;
    const float aoRTGate = aoPayloadActive ? saturate(stored4.a) : 1.0;
    // Spatial filter: smooth the raw RT estimate to reduce stochastic noise
    // The region factor the estimate pass resolved (depth range x presence x
    // the uniform-coherent Strength/Debug activity). Extracted before the
    // spatial filter so the filter can skip when the effect is bypassed
    // (region == 0) — at Strength = 0 the estimate payload is already 0, so
    // filtering it costs 9 depth fetches + 8 temporal fetches to produce 0.
    float region = stored.g;
    if (aoPayloadActive && rtEnableResolved && EFX_AO_RTSpatialFilter > 0.0 && region > 0.0)
    {
        float centerDepth = EFX_SampleDepth(uv);
        // Scale the bilateral tolerance with receiver depth: the relative
        // term protects near contact edges, while the 0.005 floor keeps the
        // comparison stable at very small normalized depths.
        float bilateralDepthThreshold = max(centerDepth * 0.02, 0.005);
        // The scalar filter form: the RGBA16F handoff's green slot carries
        // the region factor, so the RGB form's per-channel color disagreement
        // would read the region factor as payload data (the scalar form
        // compares the occlusion channel only - see EFX_RT_SpatialFilterScalar).
        payload = EFX_RT_SpatialFilterScalar(uv, payload, EFX_AO_TemporalPoint, centerDepth, EFX_AO_RTSpatialFilter, bilateralDepthThreshold);
    }
    // Temporal and deterministic paths share a pre-Strength occlusion
    // payload. Apply Strength once here before the remaining response controls.
    float ao = saturate(payload * aoRTGate * EFX_AO_Strength);
    // Scene luminance protection (the uber-RT lineage): reduce the
    // occlusion term in extreme-luminance regions so AO does not over-darken
    // already-dark scenes (crushed blacks) or already-bright highlights
    // (false muddy shading). lumExtreme is the squared distance from the
    // midtone: 0 at luminance 0.5 (no reduction), reaching 1 at pure black
    // and pure white. Full protection therefore removes AO at those extremes.
    // 0 (the default) is bit-identical (no reduction).
    if (EFX_AO_LuminanceProtection > 0.0 || EFX_AO_SourceAmbientRemoval > 0.0 || EFX_AO_ShadowSpread > 0.0)
    {
        const float lumaC = EFX_Luma(src.rgb);
        const float lumExtreme = (2.0 * lumaC - 1.0) * (2.0 * lumaC - 1.0);
        ao *= max(1.0 - EFX_AO_LuminanceProtection * lumExtreme, 0.0);
        // Source-ambient removal (the uber-RT bRemoveAmbient lineage):
        // increases the occlusion on bright pixels where the game's flat
        // ambient is strongest, so the AO replaces rather than stacks on
        // top of the engine's ambient. Opt-in; 0 (the default) is
        // bit-identical.
        const float sourceAmbientGate = saturate(lumaC * 2.0 * EFX_AO_SourceAmbientRemoval);
        ao = saturate(ao + sourceAmbientGate * (1.0 - ao) * EFX_AO_SourceAmbientRemoval);
        // Dark-Region AO Attenuation reduces occlusion in already-dark source
        // regions. It fades across luminance 0.0-0.35 and leaves midtones and
        // brighter regions unchanged. At zero, attenuation is neutral. Applied
        // after Luminance Protection and Source Ambient Removal.
        ao *= lerp(1.0, smoothstep(0.0, 0.35, lumaC), EFX_AO_ShadowSpread);
    }
    // Intensity: fine-grained occlusion multiplier (composes with Strength).
    // At the default 1.0 this is bit-identical (no-op multiply). Applied after
    // the shaping passes so it scales the final occlusion magnitude.
    ao = saturate(ao * EFX_AO_Intensity);
    // Response gamma: a user-facing response curve for every implementation
    // (positive values thin faint occlusion, negative values deepen it). The
    // branch keeps 0 bit-identical (no pow evaluation on the default path).
    [branch] if (EFX_AO_ResponseGamma != 0.0)
        ao = pow(saturate(ao), exp2(-EFX_AO_ResponseGamma));
    // Opt-in interreflection (the obscurances model): a receiver beside open
    // sky receives light that bounced off those open directions, so the
    // single-bounce occlusion is relaxed in proportion to the neighbourhood's
    // visibility. Deep corners (occluded neighbours) are unchanged. The four
    // neighbouring stored-occlusion reads run only while the control is on.
    if (EFX_AO_MultiBounce > 0.0)
    {
        float2 aoTexel = ReShade::PixelSize;
        float neighbourAO = 0.25 * (
            tex2Dlod(EFX_AO_TemporalPoint, float4(EFX_ClampUV(uv + float2( aoTexel.x, 0.0)), 0.0, 0.0)).r
          + tex2Dlod(EFX_AO_TemporalPoint, float4(EFX_ClampUV(uv + float2(-aoTexel.x, 0.0)), 0.0, 0.0)).r
          + tex2Dlod(EFX_AO_TemporalPoint, float4(EFX_ClampUV(uv + float2(0.0,  aoTexel.y)), 0.0, 0.0)).r
          + tex2Dlod(EFX_AO_TemporalPoint, float4(EFX_ClampUV(uv + float2(0.0, -aoTexel.y)), 0.0, 0.0)).r);
        ao *= 1.0 - saturate(EFX_AO_MultiBounce) * 0.5 * saturate(1.0 - neighbourAO);
    }
    // AO Strength/Intensity shape only the AO payload. Shadow visibility is
    // composited independently, so Shadow Casting still works with AO disabled.
    // Opt-in albedo-compensated multi-bounce (the Jimenez/Bitetti GTAO
    // multi-bounce polynomial fit of the infinite-bounce integral): the
    // per-channel occlusion is lifted and tinted by the receiver's own
    // albedo, so colored surfaces keep interreflected ambient instead of the
    // uniform darkening of white single-bounce AO. The source pixel is the
    // albedo proxy (the standard post-process form); 0 keeps the scalar
    // single-bounce result bit-identically, and the presence factor below
    // keeps using the scalar occlusion either way.
    float3 aoColor = ao.xxx;
    [branch] if (EFX_AO_AlbedoBounce > 0.0)
    {
        const float3 albedo = saturate(src.rgb);
        const float3 mbA = 2.0404 * albedo - 0.3324;
        const float3 mbB = -4.7951 * albedo + 0.6417;
        const float3 mbC = 2.7552 * albedo + 0.6903;
        const float3 aoMultiBounce = saturate(max(((ao * mbA + mbB) * ao + mbC) * ao, 0.0.xxx));
        aoColor = lerp(ao.xxx, aoMultiBounce, saturate(EFX_AO_AlbedoBounce));
    }
    float4 raw = float4(src.rgb * (1.0 - aoColor) * shadowVisibility, src.a);
    // Either contribution can establish the active region for blending and
    // local grain. AO and Shadow Casting remain independent source terms.
    float aoPresence = saturate(max(ao * 4.0, (1.0 - shadowVisibility) * 4.0));
    float effectiveOpacity, effectiveRegion, grainPresence;
    EFX_CompositeScoping(blendMode, opacity, region, aoPresence,
                         effectiveOpacity, effectiveRegion, grainPresence);
    float3 grainDelta = EFX_Kernel_FilmGrainDelta(EFX_AO_OverrideGrain, grainState, pos.xy, raw.rgb, grainPresence, EFX_AO_Timer * 0.001, debugMode);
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
        const float ddScope = EFX_AO_OverrideDD ? saturate(region * aoPresence) : (ddPreview ? 1.0 : 0.0);
        finalColor = EFX_Kernel_DebandDitherScoped(finalColor, uv, pos.xy, ddState, debugMode, 8, ddScope);
        // Override OFF, normal output: inherits the framework's full-screen
        // debanding & dithering application (no per-effect re-application).
    }
    compositeOut = EFX_DebugOutput(src, raw, finalColor, debugMode, 0.0.xxx, uv, EFX_FWActive,
                           depthState.layer, depthState.nearBound, depthState.farBound,
                           depthState.cull, depthState.usable);
    return;
}

// ---------------------------------------------------------------------------
// Store pass: copies the accumulated payload into the frame-tagged history
// for the next frame's temporal resolve. Diagnostic frames (view 6) poison
// the tag deliberately - their payload slots carry the view intermediates,
// not the accumulation payload, and a negative tag can never match a positive
// expected tag, so the next temporal frame restarts from its current-frame
// estimate instead of blending garbage.
// ---------------------------------------------------------------------------
float4 EFX_AO_StorePS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    float4 EFX_FW0 = EFX_Kernel_Texel(0);
    float4 EFX_FW1 = EFX_Kernel_Texel(1); // contractually mandated (uniform trio); unused locally
    float4 EFX_FW2 = EFX_Kernel_Texel(2);
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_AO_FrameCount);
    // Ray Tracing resolution (the shared override contract): texel 7.x carries
    // the framework's global Enable Ray Tracing master switch. Without the
    // local override, the framework switch gates the ray-traced estimator;
    // without the framework the local Override Ray Tracing toggle applies.
    const bool rtControlsNeeded = EFX_FWActive && !EFX_AO_OverrideRT;
    const float4 EFX_FW7RT = rtControlsNeeded
        ? EFX_Kernel_Texel(7) : 0.0.xxxx;
    // This pass consumes only the resolved RT enable flag; shared
    // ray length, camera FOV and jitter are resolved in the estimate pass.
    const float4 EFX_FW8RT = 0.0.xxxx;
    const EFX_RTGlobalState rtState = EFX_Kernel_RTState(EFX_AO_OverrideRT, EFX_FWActive, EFX_FW7RT, EFX_FW8RT, EFX_AO_RTRayLength, EFX_AO_RTJitterPattern);
    const bool rtEnableResolved = rtState.enabled;
    const int positionSpace = clamp(EFX_AO_PositioningSpace, 0, 3);
    const bool cameraHistoryActive =
        EFX_AO_CameraResponse > 0.0 && EFX_AO_HistoryWeight > 0.0;
    int debugMode = EFX_Kernel_Debug(EFX_AO_Debug, EFX_FWActive, (int)EFX_FW2.a);
    // Screenshot guard (the suite contract): while ReShade captures a
    // screenshot, every diagnostic view (2 and above) collapses to Normal
    // for this frame so no diagnostic can leak into the capture through
    // this pass. The fetch runs only while a diagnostic view is selected;
    // with the framework inactive the guard is inert.
    if (debugMode >= 2 && EFX_FWActive && EFX_Kernel_Texel(9).w > 0.5)
        debugMode = 0;
    float2 stored2 = tex2Dlod(EFX_AO_TemporalPoint, float4(EFX_ClampUV(uv), 0.0, 0.0)).rg;
    // Same-depth ghost clamp (the shared EFX_RT_TemporalStoreClamp): all RT
    // implementations route through the temporal chain (the binary hit/miss
    // occlusion signal needs temporal stabilization for every implementation,
    // not just the temporal variants - the documented shimmer cure).
    // The deterministic path (RT off) stores verbatim (no temporal chain).
    // The scalar occlusion clamps through the .r component (the neighborhood's
    // green channel carries the region factor - irrelevant here). The clamp
    // box shape follows the History Clamp control (Padded Range is the
    // validated default; Variance Moments is the variance-moments GI firefly cure).
    // Neutral bypass, bit-identical in both gated configurations: (a) History
    // Weight 0 - the stored payload feeds only the temporal chain's blend,
    // whose feedback is exactly 0, so the 9-tap clamp can never be consumed;
    // (b) zero-region texels - their tag is poisoned below, so a reprojection
    // onto them fails the freshness check and their stored value is never
    // read regardless of the clamp. The clamp only shapes payload that a
    // later frame can actually consume.
    float storedPayload = (rtEnableResolved && cameraHistoryActive && stored2.g > 0.0)
        ? EFX_RT_TemporalStoreClamp(stored2.r.xxx, uv, EFX_AO_TemporalPoint, EFX_AO_HistoryClamp).r
        : stored2.r;
    float tag = EFX_FrameTag(EFX_AO_FrameCount);
    // Diagnostic frames (view 6) poison the tag deliberately - their payload
    // slots carry the view intermediates, not the accumulation payload, and a
    // negative tag can never match a positive expected tag, so the next
    // temporal frame restarts from its current-frame estimate instead of
    // blending garbage. Out-of-region texels (zero region factor - the sky,
    // the disabled depth range, the Strength-0 bypass) are poisoned the same
    // way: without it, a surface re-entering the live region would reproject
    // onto a freshly-tagged zero payload (zero occlusion) and lose its
    // ambient occlusion for roughly 1/(1 - History Weight) frames before the
    // accumulation recovers.
    return float4(storedPayload, (debugMode == 6 || stored2.g <= 0.0) ? -(tag + 1.0) : tag, 0.0, 0.0);
}
float3 EFX_AO_USRRNormalAt(float2 uv)
{
    const float2 encoded = tex2Dlod(EFX_USRR_NormalCurrentPoint,
                                    float4(EFX_ClampUV(uv), 0.0, 0.0)).rg;
    float3 normal = 0.0.xxx;
    if (!any(abs(encoded) > 1.5))
        normal = EFX_RT_OctDecode(encoded);
    return normal;
}

void EFX_AO_USRRLayerPS(float4 pos : SV_Position, float2 uv : TEXCOORD,
                         out float4 layerOut : SV_Target0,
                         out float2 normalOut : SV_Target1)
{
    // The final composite always consumes Current.rgb, even when the
    // Framework control block is absent. Keep building the current-frame
    // contribution from the Kernel's local fallback settings; the alpha
    // channel below only marks it eligible for Framework reservoir reuse.
    const float4 fw0 = EFX_Kernel_Texel(0);
    const bool frameworkActive = EFX_Kernel_FrameworkActive(fw0, EFX_AO_FrameCount);
    float4 finalEffect;
    float4 source;
    EFX_AO_CompositeBody(pos, uv, finalEffect, source);
    const float3 contribution = finalEffect.rgb - source.rgb;
    const float4 fw2 = EFX_Kernel_Texel(2);
    const int debugMode = EFX_Kernel_Debug(EFX_AO_Debug, frameworkActive, (int)fw2.a);
    const bool localGrainActive = EFX_AO_OverrideGrain
        && EFX_AO_Grain > 0 && EFX_AO_GrainAmount > 0.0;
    const bool localDDActive = EFX_AO_OverrideDD
        && ((EFX_AO_DebandMode > 0 && EFX_AO_DebandStrength > 0.0)
            || (EFX_AO_DitherMode > 0 && EFX_AO_DitherStrength > 0.0));
    const bool localPostProcess = localGrainActive || localDDActive;
    const float valid = (frameworkActive && debugMode == 0 && !localPostProcess
                         && dot(contribution, contribution) > 1.0e-10) ? 1.0 : 0.0;
    layerOut = float4(contribution, valid);
    normalOut = float2(2.0, 2.0);

    // Publish the geometric normal in the contribution MRT. This avoids an
    // extra full-screen draw and performs the additional depth reads only for
    // valid contributors while Framework reservoir reuse is enabled.
    if (valid > 0.0)
    {
        const float4 settings0 = frameworkActive ? EFX_Kernel_Texel(13) : 0.0.xxxx;
        if (frameworkActive && settings0.x > 0.5
            && (settings0.y > 0.0 || settings0.z > 0.0))
        {
            const float depth = EFX_SampleDepth(uv);
            if (depth > 0.0 && depth < EFX_AO_SkyDepthThreshold())
            {
                const float4 fw7 = (frameworkActive && EFX_AO_FOVSource == 0)
                    ? EFX_Kernel_Texel(7) : 0.0.xxxx;
                float tanV, tanH;
                EFX_AO_CameraTangentPair(frameworkActive, fw7.z, tanV, tanH);
                const float2 px = ReShade::PixelSize;
                const float3 pC = EFX_RT_ViewPos(uv, depth, tanV, tanH);
                const float3 pL = EFX_RT_ViewPos(uv - float2(px.x, 0.0),
                    EFX_SampleDepth(uv - float2(px.x, 0.0)), tanV, tanH);
                const float3 pR = EFX_RT_ViewPos(uv + float2(px.x, 0.0),
                    EFX_SampleDepth(uv + float2(px.x, 0.0)), tanV, tanH);
                const float3 pU = EFX_RT_ViewPos(uv - float2(0.0, px.y),
                    EFX_SampleDepth(uv - float2(0.0, px.y)), tanV, tanH);
                const float3 pD = EFX_RT_ViewPos(uv + float2(0.0, px.y),
                    EFX_SampleDepth(uv + float2(0.0, px.y)), tanV, tanH);
                const float3 receiverNormal = EFX_RT_NormalFromPositions(pC, pL, pR, pU, pD);
                normalOut = EFX_USRR_EncodeNormal(receiverNormal);
            }
        }
    }
}

void EFX_AO_USRRResolvePS(float4 pos : SV_Position, float2 uv : TEXCOORD,
                         out float4 reservoirState : SV_Target0,
                         out float weightSum : SV_Target1)
{
    const float4 current = tex2Dlod(EFX_USRR_CurrentPoint, float4(EFX_ClampUV(uv), 0.0, 0.0));
    const float4 fw0 = EFX_Kernel_Texel(0);
    const bool frameworkActive = EFX_Kernel_FrameworkActive(fw0, EFX_AO_FrameCount);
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
    if (centerDepth >= EFX_AO_SkyDepthThreshold())
    {
        reservoirState = float4(current.rgb, 1.0);
        weightSum = 1.0;
        return;
    }
    // The dedicated AOUSRRNormal prepass writes geometric normals whenever
    // reservoir temporal or spatial reuse is active. Validation is therefore
    // independent of optional Normal Smoothing and always protects candidates.
    const bool useNormalValidation = true;
    float3 centerNormal = EFX_AO_USRRNormalAt(uv);
    float4 motion = 0.0.xxxx;
    bool motionPublished = false;
    if (settings0.y > 0.0 && EFX_AO_CameraResponse > 0.0)
    {
        motionPublished = EFX_Motion_Published(EFX_AO_FrameCount);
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
        previousReservoir = tex2Dlod(EFX_AO_USRR_HistoryPoint, float4(previousUV, 0.0, 0.0));
        previousMeta = tex2Dlod(EFX_AO_USRR_HistoryMetaPoint, float4(previousUV, 0.0, 0.0));
        if (useNormalValidation)
            previousNormal = EFX_USRR_DecodeNormal(tex2Dlod(
                EFX_AO_USRR_HistoryNormalPoint, float4(previousUV, 0.0, 0.0)).rg);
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
                const float depth = EFX_SampleDepth(leftUV);
                leftDepth = depth;
                if (depth < EFX_AO_SkyDepthThreshold())
                {
                    if (useNormalValidation)
                        leftNormal = EFX_AO_USRRNormalAt(leftUV);
                }
                else
                {
                    // Sky is not a reusable geometric reservoir candidate.
                    leftSample = 0.0.xxxx;
                    leftDepth = 1.0;
                }
            }
        }
        const float2 rightUV = uv + float2(radiusUV.x, 0.0);
        if (rightUV.x >= halfTexel.x && rightUV.y >= halfTexel.y
            && rightUV.x <= 1.0 - halfTexel.x && rightUV.y <= 1.0 - halfTexel.y)
        {
            rightSample = tex2Dlod(EFX_USRR_CurrentPoint, float4(rightUV, 0.0, 0.0));
            if (rightSample.a > 0.0)
            {
                const float depth = EFX_SampleDepth(rightUV);
                rightDepth = depth;
                if (depth < EFX_AO_SkyDepthThreshold())
                {
                    if (useNormalValidation)
                        rightNormal = EFX_AO_USRRNormalAt(rightUV);
                }
                else
                {
                    // Sky is not a reusable geometric reservoir candidate.
                    rightSample = 0.0.xxxx;
                    rightDepth = 1.0;
                }
            }
        }
        const float2 upUV = uv - float2(0.0, radiusUV.y);
        if (upUV.x >= halfTexel.x && upUV.y >= halfTexel.y
            && upUV.x <= 1.0 - halfTexel.x && upUV.y <= 1.0 - halfTexel.y)
        {
            upSample = tex2Dlod(EFX_USRR_CurrentPoint, float4(upUV, 0.0, 0.0));
            if (upSample.a > 0.0)
            {
                const float depth = EFX_SampleDepth(upUV);
                upDepth = depth;
                if (depth < EFX_AO_SkyDepthThreshold())
                {
                    if (useNormalValidation)
                        upNormal = EFX_AO_USRRNormalAt(upUV);
                }
                else
                {
                    // Sky is not a reusable geometric reservoir candidate.
                    upSample = 0.0.xxxx;
                    upDepth = 1.0;
                }
            }
        }
        const float2 downUV = uv + float2(0.0, radiusUV.y);
        if (downUV.x >= halfTexel.x && downUV.y >= halfTexel.y
            && downUV.x <= 1.0 - halfTexel.x && downUV.y <= 1.0 - halfTexel.y)
        {
            downSample = tex2Dlod(EFX_USRR_CurrentPoint, float4(downUV, 0.0, 0.0));
            if (downSample.a > 0.0)
            {
                const float depth = EFX_SampleDepth(downUV);
                downDepth = depth;
                if (depth < EFX_AO_SkyDepthThreshold())
                {
                    if (useNormalValidation)
                        downNormal = EFX_AO_USRRNormalAt(downUV);
                }
                else
                {
                    // Sky is not a reusable geometric reservoir candidate.
                    downSample = 0.0.xxxx;
                    downDepth = 1.0;
                }
            }
        }
    }

    reservoirState = EFX_USRR_ResolveCandidates(
        current, uv, EFX_AO_FrameCount, centerDepth, centerNormal,
        previousReservoir, previousMeta, previousNormal, motion, motionPublished,
        leftSample, leftDepth, leftNormal, rightSample, rightDepth, rightNormal,
        upSample, upDepth, upNormal, downSample, downDepth, downNormal,
        settings0, settings1, true, true, weightSum);
}

float4 EFX_AO_USRRCompositePS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    const float4 source = EFX_SampleColor(uv);
    const float4 current = tex2Dlod(EFX_USRR_CurrentPoint, float4(EFX_ClampUV(uv), 0.0, 0.0));
    float3 contribution = current.rgb;
    const float4 fw0 = EFX_Kernel_Texel(0);
    const bool frameworkActive = EFX_Kernel_FrameworkActive(fw0, EFX_AO_FrameCount);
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

void EFX_AO_USRRStorePS(float4 pos : SV_Position, float2 uv : TEXCOORD,
                        out float4 historyOut : SV_Target0,
                        out float4 metaOut : SV_Target1,
                        out float2 normalOut : SV_Target2)
{
    const float tag = EFX_FrameTag(EFX_AO_FrameCount);
    const float epoch = EFX_FrameEpoch(EFX_AO_FrameCount);
    const float invalidTag = -(tag + 1.0);
    const float4 current = tex2Dlod(EFX_USRR_CurrentPoint, float4(EFX_ClampUV(uv), 0.0, 0.0));
    const float4 state = tex2Dlod(EFX_USRR_ResolvedPoint, float4(EFX_ClampUV(uv), 0.0, 0.0));
    const float weight = tex2Dlod(EFX_USRR_WeightsPoint, float4(EFX_ClampUV(uv), 0.0, 0.0)).r;
    const float4 fw0 = EFX_Kernel_Texel(0);
    const bool frameworkActive = EFX_Kernel_FrameworkActive(fw0, EFX_AO_FrameCount);
    const float4 settings0 = frameworkActive ? EFX_Kernel_Texel(13) : 0.0.xxxx;
    const bool useNormalValidation = settings0.x > 0.5
        && (settings0.y > 0.0 || settings0.z > 0.0);
    // Lazy fetches: the normal is read only while normal validation is on,
    // and the depth only for a texel that can become a history record
    // (HLSL && does not short-circuit, so the gate is an explicit branch).
    float depth = 0.0;
    float3 receiverNormal = 0.0.xxx;
    [branch] if (useNormalValidation)
    {
        receiverNormal = EFX_AO_USRRNormalAt(uv);
        [branch] if (frameworkActive && current.a > 0.0 && state.a > 0.0 && weight > 0.0)
            depth = EFX_SampleDepth(uv);
    }
    // Do not retain a depth-only record: otherwise enabling reuse later
    // could accept this tagged history without a valid surface normal.
    const bool valid = EFX_AO_FrameCount > 0 && frameworkActive && settings0.x > 0.5
        && current.a > 0.0 && state.a > 0.0 && weight > 0.0
        && useNormalValidation && depth > 0.0 && depth < EFX_AO_SkyDepthThreshold()
        && dot(receiverNormal, receiverNormal) > 1.0e-4;
    if (!valid)
    {
        historyOut = 0.0.xxxx;
        metaOut = float4(0.0, invalidTag, epoch, 0.0);
        normalOut = float2(2.0, 2.0);
        return;
    }
    historyOut = float4(state.rgb, weight);
    metaOut = float4(depth, tag, epoch, EFX_USRR_EncodeHistoryMeta(state.a));
    normalOut = useNormalValidation
        ? EFX_USRR_EncodeNormal(receiverNormal) : float2(2.0, 2.0);
}

technique EchelonFX_AmbientOcclusion <
    enabled = false;
    ui_label = "EchelonFX | Ambient Occlusion";
    ui_tooltip =
        "****************************************************************\n"
        "*                                                              *\n"
        "*                EchelonFX | Ambient Occlusion                 *\n"
        "*                                                              *\n"
        "****************************************************************\n"
        "\n"
        "Description:\n"
        "Estimates local occlusion from scene depth using screen-space\n"
        "filters or optional ray-traced visibility.\n"
        "\n"
        "Implementations:\n"
        "1. Compact SSAO: Estimates nearby occlusion with a compact\n"
        "   screen-space sample pattern.\n"
        "\n"
        "2. Horizon-Weighted SSAO: Weights occlusion by the depth\n"
        "   horizon around each receiver.\n"
        "\n"
        "3. Multi-Radius SSAO: Combines occlusion estimates over\n"
        "   multiple screen-space radii.\n"
        "\n"
        "4. Depth-Bilateral AO: Filters the occlusion estimate using\n"
        "   depth-aware weights.\n"
        "\n"
        "5. Short-Range Contact AO: Targets small contact gaps and\n"
        "   nearby occluders.\n"
        "\n"
        "6. Ground-Truth GTAO: Integrates horizon visibility using a\n"
        "   ground-truth ambient-occlusion formulation.\n"
        "\n"
        "7. Thickness-Aware Bitmask GTAO: Uses thickness-aware bitmask\n"
        "   horizon visibility.\n"
        "\n"
        "8. Solid-Angle GTAO: Estimates occlusion from the subtended\n"
        "   solid angle.\n"
        "\n"
        "9. Multi-Layer GTAO: Combines multiple depth layers in the\n"
        "   horizon estimate.\n"
        "\n"
        "10. HBAO+: Uses a horizon-based ambient-occlusion estimator.\n"
        "\n"
        "11. Stochastic Contact Rays (Ray Tracing): Traces stochastic\n"
        "    short-range visibility rays.\n"
        "\n"
        "12. Long-Range Visibility Rays (Ray Tracing): Traces longer\n"
        "    rays for extended visibility coverage.\n"
        "\n"
        "13. Exponential-March Contact Rays (Ray Tracing): Uses\n"
        "    exponentially increasing steps for contact visibility.\n"
        "\n"
        "14. Hi-Z Visibility Rays (Ray Tracing): Uses hierarchical\n"
        "    depth to accelerate visibility traversal.\n"
        "\n"
        "15. Hemisphere Multi-Bounce Rays (Ray Tracing): Samples a\n"
        "    hemisphere and includes multi-bounce visibility response.\n"
        "\n"
        "16. Temporal Contact Rays (Ray Tracing): Accumulates\n"
        "    contact-ray estimates over validated frame history.\n"
        "\n"
        "17. Temporal Hi-Z Visibility Rays (Ray Tracing): Accumulates\n"
        "    Hi-Z visibility estimates over validated frame history.\n"
        "\n"
        "Usage:\n"
        "Requires usable game depth. Temporal ray-traced modes also\n"
        "require fresh Framework motion vectors. Screen-space\n"
        "estimators cannot see hidden or off-screen geometry.\n"
        "\n"
        "****************************************************************";
    ui_category_order = "Ambient Occlusion\0Shadow Casting\0Blending\0Film Grain\0Depth Buffer\0Ray Tracing\0Adaptive Sampling\0Motion Vectors\0Debanding & Dithering\0Debug\0";
>
{
    pass AOHiZGenMip0   { VertexShader = PostProcessVS; PixelShader = EFX_AO_GenerateHiZMip0PS; RenderTarget0 = EchelonFX_HiZMip0; RenderTarget1 = EFX_AO_SmoothedNormals; }
    pass AOHiZReduceMip1 { VertexShader = PostProcessVS; PixelShader = EFX_AO_ReduceHiZMip1PS; RenderTarget = EchelonFX_HiZMip1; }
    pass AOHiZReduceMip2 { VertexShader = PostProcessVS; PixelShader = EFX_AO_ReduceHiZMip2PS; RenderTarget = EchelonFX_HiZMip2; }
    pass AOHiZReduceMip3 { VertexShader = PostProcessVS; PixelShader = EFX_AO_ReduceHiZMip3PS; RenderTarget = EchelonFX_HiZMip3; }
    pass AOHiZReduceMip4 { VertexShader = PostProcessVS; PixelShader = EFX_AO_ReduceHiZMip4PS; RenderTarget = EchelonFX_HiZMip4; }
    pass AOHiZReduceMip5 { VertexShader = PostProcessVS; PixelShader = EFX_AO_ReduceHiZMip5PS; RenderTarget = EchelonFX_HiZMip5; }
    pass AOEstimateHalf
    {
        VertexShader = PostProcessVS;
        PixelShader = EFX_AO_EstimateHalfPS;
        RenderTarget0 = EFX_AO_HalfDepthGuide;
        RenderTarget1 = EFX_AO_TemporalHalf;
        RenderTarget2 = EFX_AO_BentNormalsHalf;
    }
    pass AOEstimateQuarter
    {
        VertexShader = PostProcessVS;
        PixelShader = EFX_AO_EstimateQuarterPS;
        RenderTarget0 = EFX_AO_QuarterDepthGuide;
        RenderTarget1 = EFX_AO_TemporalQuarter;
        RenderTarget2 = EFX_AO_BentNormalsQuarter;
    }
    pass AOEstimate { VertexShader = PostProcessVS; PixelShader = EFX_AO_EstimatePS; RenderTarget0 = EFX_AO_Temporal; RenderTarget1 = EchelonFX_BentNormals; }
    pass AOUSRRLayer { VertexShader = PostProcessVS; PixelShader = EFX_AO_USRRLayerPS; RenderTarget0 = EchelonFX_USRR_Current; RenderTarget1 = EchelonFX_USRR_NormalCurrent; }
    pass AOStoreHistory { VertexShader = PostProcessVS; PixelShader = EFX_AO_StorePS; RenderTarget = EchelonFX_AOHistory; }

    pass AOUSRRResolve
    {
        VertexShader = PostProcessVS;
        PixelShader = EFX_AO_USRRResolvePS;
        RenderTarget0 = EchelonFX_USRR_Resolved;
        RenderTarget1 = EchelonFX_USRR_Weights;
    }
    pass AOUSRRComposite { VertexShader = PostProcessVS; PixelShader = EFX_AO_USRRCompositePS; }
    pass AOUSRRStore
    {
        VertexShader = PostProcessVS;
        PixelShader = EFX_AO_USRRStorePS;
        RenderTarget0 = EchelonFX_AO_USRR_History;
        RenderTarget1 = EchelonFX_AO_USRR_HistoryMeta;
        RenderTarget2 = EchelonFX_AO_USRR_HistoryNormal;
    }

}
