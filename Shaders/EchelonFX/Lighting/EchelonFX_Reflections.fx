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

EchelonFX | Reflections

Reconstructs reflections with screen-space ray traversal, roughness-aware
sampling, and optional temporal reuse.

===============================================================================*/

// ---------------------------------------------------------------------------
// Reflection coordinate and contribution contracts
// ---------------------------------------------------------------------------
// EFX_SSR_View uses +x right, +y up and normalized linear depth on +z.
// Reconstructed normals face toward the camera. Reference-derived terms that
// assume the opposite normal orientation are converted at their call sites.
//
// Most implementations march in normalized view space. The conservative DDA
// uses the pixel-scaled metric view space produced by
// EFX_SSR_UVToPixelView / EFX_SSR_PixelViewToScreen. Metric depth conversion
// is centralized in EFX_SSR_NormalizedToMetricDepth and
// EFX_SSR_MetricToNormalizedDepth; the far-plane scale is not applied
// independently in individual estimators.
//
// Each estimator retains its own reach law, stride, hit band and refinement.
// The shared setup resolves surface eligibility and source selection. A
// rejected surface contributes neither a reflection region nor history.
// Temporal accumulation consumes only current, valid published motion.
// Spatial filtering weights misses by hit coverage so empty taps do not pull
// sparse reflections toward black. The composite preserves the source image
// while applying the normalized reflection contribution.
//
// ---------------------------------------------------------------------------
// ---------------------------------------------------------------------------
// Shared controls
// ---------------------------------------------------------------------------
// Main Reflections group: Implementation, Quality, Resolution, Strength and Intensity.
//
// Reflections : Surface Eligibility & Source: Surface Target Mode, Surface
// Angle Threshold, Reflection Source, Environment Color, Sky Fallback,
// Source Brightness Limit and Reflection Brightness Threshold.
//
// Reflections : Camera Projection: Positioning Space, Camera Field of View
// Source, Camera Field of View and Field of View Axis.
//
// Reflections : Ray Tracing: Ray Length, Thickness Scale,
// Roughness, Lobe Roughness, Jitter Pattern and Stride Jitter.
//
// Reflections : Surface Reconstruction & Filtering: Filter Resolution,
// Detail, Detail Frame Source, Detail Radius, Normal Sample Radius,
// Normal-Aware Filter, Filter Radius, Roughness Cone Tracing, Surface
// Roughness, Bent Normal Guidance and Specular Occlusion.
//
// Reflections : Hit Confidence & Edge Validation: Confidence Threshold,
// Geometry Edge Masking and Reflection Motion Fade.
//
// Reflections : Fresnel & Composite Response: Reflection Exponent and Base
// Reflectivity (F0).
//
// Adaptive Sampling, Motion Vectors, Blending, Film Grain, Depth Buffer,
// Debanding & Dithering and Debug use the shared
// framework contracts. Payload and history resources remain persistent when
// their contents are reused across frames.
// ===========================================================================
// ===========================================================================

#include "../Core/EchelonFX_Kernel.fxh"
#include "../Core/EchelonFX_Upsampling.fxh"
#include "../Core/EchelonFX_AdaptiveSampling.fxh"
#include "../Core/EchelonFX_FilmGrain.fxh"
#include "../Core/EchelonFX_RayTracing.fxh"
#include "../Core/EchelonFX_CameraProjection.fxh"
#include "../Core/EchelonFX_RayTracingSpatial.fxh"
#include "../Core/EchelonFX_RayTracingAOBus.fxh"
#include "../Core/EchelonFX_RayTracingSceneBus.fxh"
#include "../Core/EchelonFX_RayTracingOklab.fxh"
#include "../Core/EchelonFX_RayTracingReflections.fxh"
#include "../Core/EchelonFX_RayTracingSpecular.fxh"
#include "../Core/EchelonFX_RayTracingTemporal.fxh"
#include "../Core/EchelonFX_RadianceReservoir.fxh"

texture2D EchelonFX_SSR_USRR_History < pooled = false; >
{
    Width = BUFFER_WIDTH;
    Height = BUFFER_HEIGHT;
    Format = RGBA16F;
};
sampler2D EFX_SSR_USRR_HistoryPoint
{
    Texture = EchelonFX_SSR_USRR_History;
    AddressU = CLAMP; AddressV = CLAMP;
    MagFilter = POINT; MinFilter = POINT;
};
texture2D EchelonFX_SSR_USRR_HistoryMeta < pooled = false; >
{
    Width = BUFFER_WIDTH;
    Height = BUFFER_HEIGHT;
    Format = RGBA16F;
};
sampler2D EFX_SSR_USRR_HistoryMetaPoint
{
    Texture = EchelonFX_SSR_USRR_HistoryMeta;
    AddressU = CLAMP; AddressV = CLAMP;
    MagFilter = POINT; MinFilter = POINT;
};
texture2D EchelonFX_SSR_USRR_HistoryNormal < pooled = false; >
{
    Width = BUFFER_WIDTH;
    Height = BUFFER_HEIGHT;
    Format = RG16F;
};
texture2D EFX_SSR_HitHistory < pooled = false; >
{
    Width = BUFFER_WIDTH;
    Height = BUFFER_HEIGHT;
    Format = RG16F; // RG: previous-frame reflected-source UV; (-1,-1) = invalid
};
sampler2D EFX_SSR_HitHistoryPoint
{
    Texture = EFX_SSR_HitHistory;
    AddressU = CLAMP; AddressV = CLAMP;
    MagFilter = POINT; MinFilter = POINT;
};
sampler2D EFX_SSR_USRR_HistoryNormalPoint
{
    Texture = EchelonFX_SSR_USRR_HistoryNormal;
    AddressU = CLAMP; AddressV = CLAMP;
    MagFilter = POINT; MinFilter = POINT;
};

// ---------------------------------------------------------------------------
// Resources.
//   EFX_SSR_Temporal      : current-frame radiance/region handoff.
//   EFX_SSR_HitNormals    : current receiver normal (RG) and reflected-hit UV
//                           (BA) from the estimate MRT.
//   EFX_SSR_RTF           : current-frame thickness/roughness prepass payload.
//   EFX_SSR_HitHistory    : persistent previous-frame reflected-source UV.
//   EchelonFX_SSR_USRR_HistoryMeta: per-pixel depth/frame/epoch and reservoir
//                           version metadata, also used to validate hit history.
//   EchelonFX_ReflectionHistory: shared persistent frame-tagged accumulation
//                           consumed by the GI multi-bounce reader.
// The three current-frame intermediates are consumed entirely by this
// technique and are eligible for cross-effect pooling; frame histories remain
// unpooled.
// ---------------------------------------------------------------------------
texture2D EFX_SSR_Temporal < pooled = true; > { Width = BUFFER_WIDTH; Height = BUFFER_HEIGHT; Format = RGBA16F; };
sampler2D EFX_SSR_TemporalPoint { Texture = EFX_SSR_Temporal; AddressU = CLAMP; AddressV = CLAMP; MinFilter = POINT; MagFilter = POINT; };

texture2D EFX_SSR_HitNormals < pooled = true; > { Width = BUFFER_WIDTH; Height = BUFFER_HEIGHT; Format = RGBA16F; };
sampler2D EFX_SSR_HitNormalsPoint { Texture = EFX_SSR_HitNormals; AddressU = CLAMP; AddressV = CLAMP; MinFilter = POINT; MagFilter = POINT; };

// Fixed-size, frame-local trace targets. Half/Quarter passes write a depth
// guide, traced payload and receiver/hit metadata. The following full-resolution
// estimate pass reconstructs the selected grid and evaluates full-resolution
// fallback rays at unsupported, mixed-depth and disoccluded receiver pixels.
texture2D EFX_SSR_HalfTemporal < pooled = true; >
{ Width = (BUFFER_WIDTH + 1) / 2; Height = (BUFFER_HEIGHT + 1) / 2; Format = RGBA16F; };
sampler2D EFX_SSR_HalfTemporalPoint
{ Texture = EFX_SSR_HalfTemporal; AddressU = CLAMP; AddressV = CLAMP; MinFilter = POINT; MagFilter = POINT; };
texture2D EFX_SSR_HalfHitNormals < pooled = true; >
{ Width = (BUFFER_WIDTH + 1) / 2; Height = (BUFFER_HEIGHT + 1) / 2; Format = RGBA16F; };
sampler2D EFX_SSR_HalfHitNormalsPoint
{ Texture = EFX_SSR_HalfHitNormals; AddressU = CLAMP; AddressV = CLAMP; MinFilter = POINT; MagFilter = POINT; };

texture2D EFX_SSR_QuarterTemporal < pooled = true; >
{ Width = (BUFFER_WIDTH + 3) / 4; Height = (BUFFER_HEIGHT + 3) / 4; Format = RGBA16F; };
sampler2D EFX_SSR_QuarterTemporalPoint
{ Texture = EFX_SSR_QuarterTemporal; AddressU = CLAMP; AddressV = CLAMP; MinFilter = POINT; MagFilter = POINT; };
texture2D EFX_SSR_QuarterHitNormals < pooled = true; >
{ Width = (BUFFER_WIDTH + 3) / 4; Height = (BUFFER_HEIGHT + 3) / 4; Format = RGBA16F; };
sampler2D EFX_SSR_QuarterHitNormalsPoint
{ Texture = EFX_SSR_QuarterHitNormals; AddressU = CLAMP; AddressV = CLAMP; MinFilter = POINT; MagFilter = POINT; };

// Representative-depth guides for the reduced-resolution trace grids.
// R = nearest depth, G/B = representative source-pixel offset from the coarse
// pixel center, A = the min/max depth range across the source footprint.
texture2D EFX_SSR_HalfDepthGuide < pooled = true; >
{ Width = (BUFFER_WIDTH + 1) / 2; Height = (BUFFER_HEIGHT + 1) / 2; Format = RGBA16F; };
sampler2D EFX_SSR_HalfDepthGuidePoint
{ Texture = EFX_SSR_HalfDepthGuide; AddressU = CLAMP; AddressV = CLAMP; MinFilter = POINT; MagFilter = POINT; };

texture2D EFX_SSR_QuarterDepthGuide < pooled = true; >
{ Width = (BUFFER_WIDTH + 3) / 4; Height = (BUFFER_HEIGHT + 3) / 4; Format = RGBA16F; };
sampler2D EFX_SSR_QuarterDepthGuidePoint
{ Texture = EFX_SSR_QuarterDepthGuide; AddressU = CLAMP; AddressV = CLAMP; MinFilter = POINT; MagFilter = POINT; };

/* Reduced rough-filter scratch; ray tracing, hit metadata and histories stay full resolution. */
texture2D EFX_SSR_HalfRoughGuide < pooled = true; >
{ Width = (BUFFER_WIDTH + 1) / 2; Height = (BUFFER_HEIGHT + 1) / 2; Format = RGBA16F; };
sampler2D EFX_SSR_HalfRoughGuidePoint
{ Texture = EFX_SSR_HalfRoughGuide; AddressU = CLAMP; AddressV = CLAMP; MinFilter = POINT; MagFilter = POINT; };
texture2D EFX_SSR_HalfRoughRadiance < pooled = true; >
{ Width = (BUFFER_WIDTH + 1) / 2; Height = (BUFFER_HEIGHT + 1) / 2; Format = RGBA16F; };
sampler2D EFX_SSR_HalfRoughRadiancePoint
{ Texture = EFX_SSR_HalfRoughRadiance; AddressU = CLAMP; AddressV = CLAMP; MinFilter = POINT; MagFilter = POINT; };
texture2D EFX_SSR_QuarterRoughGuide < pooled = true; >
{ Width = (BUFFER_WIDTH + 3) / 4; Height = (BUFFER_HEIGHT + 3) / 4; Format = RGBA16F; };
sampler2D EFX_SSR_QuarterRoughGuidePoint
{ Texture = EFX_SSR_QuarterRoughGuide; AddressU = CLAMP; AddressV = CLAMP; MinFilter = POINT; MagFilter = POINT; };
texture2D EFX_SSR_QuarterRoughRadiance < pooled = true; >
{ Width = (BUFFER_WIDTH + 3) / 4; Height = (BUFFER_HEIGHT + 3) / 4; Format = RGBA16F; };
sampler2D EFX_SSR_QuarterRoughRadiancePoint
{ Texture = EFX_SSR_QuarterRoughRadiance; AddressU = CLAMP; AddressV = CLAMP; MinFilter = POINT; MagFilter = POINT; };
// RG stores receiver-normal octahedral data; BA stores current reflected-hit UV.

// The conservative-DDA reference's RTF prepass target (its RTFTex): R = the
// thickness-continuity walk output [0,1], G = the color-gradient roughness
// [0,1]. Written by the technique's first pass, sampled by the march at every
// step (its drtf) and by the composite (its merging coefficients). RG8
// carries both channels at a quarter of the RGBA16F payload cost. It is
// frame-local scratch and is eligible for cross-effect pooling.
texture2D EFX_SSR_RTF < pooled = true; > { Width = BUFFER_WIDTH; Height = BUFFER_HEIGHT; Format = RG8; };
sampler2D EFX_SSR_RTFPoint { Texture = EFX_SSR_RTF; AddressU = CLAMP; AddressV = CLAMP; MinFilter = POINT; MagFilter = POINT; };

// Per-effect min-depth pyramid. All levels are frame-local and consumed only
// by this technique, so pooling is safe and avoids persistent GPU allocation.
texture2D EFX_SSR_HiZMip0 < pooled = true; > { Width = BUFFER_WIDTH;      Height = BUFFER_HEIGHT;      Format = R16F; };
texture2D EFX_SSR_HiZMip1 < pooled = true; > { Width = BUFFER_WIDTH / 2;  Height = BUFFER_HEIGHT / 2;  Format = R16F; };
texture2D EFX_SSR_HiZMip2 < pooled = true; > { Width = BUFFER_WIDTH / 4;  Height = BUFFER_HEIGHT / 4;  Format = R16F; };
texture2D EFX_SSR_HiZMip3 < pooled = true; > { Width = BUFFER_WIDTH / 8;  Height = BUFFER_HEIGHT / 8;  Format = R16F; };
texture2D EFX_SSR_HiZMip4 < pooled = true; > { Width = BUFFER_WIDTH / 16; Height = BUFFER_HEIGHT / 16; Format = R16F; };
texture2D EFX_SSR_HiZMip5 < pooled = true; > { Width = BUFFER_WIDTH / 32; Height = BUFFER_HEIGHT / 32; Format = R16F; };
sampler2D EFX_SSR_HiZMip0Point { Texture = EFX_SSR_HiZMip0; AddressU = CLAMP; AddressV = CLAMP; MinFilter = POINT; MagFilter = POINT; };
sampler2D EFX_SSR_HiZMip1Point { Texture = EFX_SSR_HiZMip1; AddressU = CLAMP; AddressV = CLAMP; MinFilter = POINT; MagFilter = POINT; };
sampler2D EFX_SSR_HiZMip2Point { Texture = EFX_SSR_HiZMip2; AddressU = CLAMP; AddressV = CLAMP; MinFilter = POINT; MagFilter = POINT; };
sampler2D EFX_SSR_HiZMip3Point { Texture = EFX_SSR_HiZMip3; AddressU = CLAMP; AddressV = CLAMP; MinFilter = POINT; MagFilter = POINT; };
sampler2D EFX_SSR_HiZMip4Point { Texture = EFX_SSR_HiZMip4; AddressU = CLAMP; AddressV = CLAMP; MinFilter = POINT; MagFilter = POINT; };
sampler2D EFX_SSR_HiZMip5Point { Texture = EFX_SSR_HiZMip5; AddressU = CLAMP; AddressV = CLAMP; MinFilter = POINT; MagFilter = POINT; };

// ===========================================================================
// Reflections group. Always visible as the technique's primary group

uniform int EFX_SSR_Implementation <
    ui_category = "Reflections"; ui_label = "Implementation"; ui_type = "combo";
    ui_items = "Linear Trace SSR\0Exponential Trace SSR\0Stochastic SSR\0Adaptive Thickness SSR\0Glossy Blend SSR\0Hi-Z Conservative SSR\0";
    ui_tooltip =
        "Selects the screen-space reflection traversal method. Linear\n"
        "and Exponential use deterministic depth marches; Stochastic\n"
        "uses GGX visible-normal sampling; Adaptive Thickness varies\n"
        "the hit search; Glossy Blend supports rough lobes; Hierarchical\n"
        "Conservative uses a per-effect min-depth pyramid. Off-screen\n"
        "geometry is unavailable, and temporal reuse requires valid\n"
        "motion data.\n"; ui_category_closed = 1;> = 0;

// Translate the ranked UI selection to the original shader implementation ID.
int EFX_SSR_Implementation_Stable()
{
    const int selected = EFX_SSR_Implementation;
    switch (selected)
    {
        case 0: return 2;
        case 1: return 3;
        case 2: return 0;
        case 3: return 1;
        case 4: return 4;
        case 5: return 5;
        default: return selected;
    }
}
#define EFX_SSR_Implementation EFX_SSR_Implementation_Stable()

uniform int EFX_SSR_Quality <
    ui_category = "Reflections"; ui_label = "Quality"; ui_type = "combo";
    ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0";
    ui_tooltip =
        "Controls per-ray traversal and hit-refinement budgets.\n"
        "Higher tiers increase ray steps and refinement where\n"
        "supported. Resolution independently controls the trace\n"
        "sample grid. Global follows Framework Quality.\n"
        "";
> = 1;

uniform int EFX_SSR_Resolution <
    ui_category = "Reflections"; ui_label = "Resolution"; ui_type = "combo";
    ui_items = "Full\0Half\0Quarter\0Global\0";
    ui_tooltip =
        "Controls the resolution of the reflection ray-sample grid.\n"
        "Full traces every receiver pixel. Half and Quarter select a\n"
        "nearest-depth representative per 2x2 or 4x4 footprint.\n"
        "Depth/normal-guided reconstruction restores full-resolution\n"
        "radiance and hit metadata; mixed-depth, edge and unsupported\n"
        "receivers are re-evaluated at full resolution. Global follows\n"
        "Framework Resolution. Quality controls ray budgets; Filter\n"
        "Resolution independently controls the rough-reflection filter.\n"
        "";
> = 0;

uniform float EFX_SSR_Strength < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Reflections"; ui_label = "Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05;
    ui_tooltip =
        "Reflection blend strength (the composite opacity on the\n"
        "reflection layer). 0 = neutral (skips all tracing); 1 = the\n"
        "full blend. Use Intensity for brighter reflections.\n"
        "";
> = 1.0;

uniform float EFX_SSR_Intensity < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Reflections"; ui_label = "Intensity"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.05;
    ui_tooltip =
        "Reflection brightness multiplier on the hit color (applied\n"
        "in the composite). 1 = natural; up to 4 for HDR-strength\n"
        "reflections.\n"
        "";
> = 1.0;

uniform int EFX_SSR_CameraProjectionHeader < ui_type = "radio"; ui_category = "Reflections"; ui_label = " "; ui_text = "\nReflections : Camera Projection"; ui_tooltip =
        "Section label, not a functional control: the settings below\n"
        "define the camera projection used to reconstruct view-space\n"
        "reflection rays from scene depth. This header is inert and\n"
        "has no effect on the image.\n"
        ""; > = 0;

uniform int EFX_SSR_PositioningSpace < ui_category = "Reflections"; ui_label = "Positioning Space"; ui_type = "combo"; ui_items = "View Space (Camera-Relative)\0Receiver-Tangent (Depth + Normal)\0Screen Space (Display-Fixed)\0Motion-Weighted (Flow-Compensated)\0"; ui_tooltip =
        "View Space scales the roughness cone by projected hit distance.\n"
        "Receiver-Tangent contracts the cone along the depth-derived\n"
        "receiver normal. Screen Space uses a fixed display footprint.\n"
        "Motion-Weighted uses the View-Space cone and attenuates history\n"
        "by flow confidence and speed. Camera Movement Response controls\n"
        "reprojection in every space; 0 uses only the current trace."; > = 0;

uniform int EFX_SSR_FOVSource < ui_category = "Reflections"; ui_label = "Camera Field of View Source"; ui_type = "combo"; ui_items = "Framework\0Custom\0"; ui_tooltip =
        "Selects the camera field-of-view source. Framework uses\n"
        "the shared vertical field of view; Custom uses the local\n"
        "Camera Field of View and Field of View Axis controls.\n"
        "The local values are used when the Framework is inactive.\n"
        ""; > = 0;

uniform float EFX_SSR_FieldOfView < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Reflections"; ui_label = "Camera Field of View"; ui_min = 30.0; ui_max = 120.0; ui_step = 1.0;
    ui_tooltip =
        "Local camera field of view in degrees. Used when Camera\n"
        "Field of View Source is Custom or when the Framework is\n"
        "inactive; otherwise the Framework's vertical field of view\n"
        "is inherited.\n"
        "";
> = 75.0;

uniform int EFX_SSR_FieldOfViewAxis <
    ui_category = "Reflections"; ui_label = "Field of View Axis"; ui_type = "combo";
    ui_items = "Vertical\0Horizontal\0";
    ui_tooltip =
        "Axis convention for the custom Camera Field of View. Used\n"
        "when Camera Field of View Source is Custom, or when the\n"
        "Framework is inactive; the Framework field of view is\n"
        "always vertical.\n"
        "";
> = 0;

uniform float EFX_SSR_CameraResponse < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Reflections"; ui_label = "Camera Movement Response"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_tooltip =
        "Applies camera movement to the reflection trace origin in\n"
        "every Positioning Space and scales motion-validated history\n"
        "when enabled. View uses depth-derived cursor parallax;\n"
        "Receiver-Tangent adds local depth-normal projection;\n"
        "Screen uses a display-plane shift; Motion-Weighted uses\n"
        "confidence/speed-weighted Framework flow. 0 bypasses\n"
        "movement and motion sampling, which also disables the\n"
        "temporal history and the jitter-phase rotation. Normals\n"
        "are reconstructed\n"
        "from depth.\n"
        "";
> = 1.0;

uniform int EFX_SSR_SurfaceGroupHeader < ui_type = "radio"; ui_category = "Reflections"; ui_label = " "; ui_text = "\nReflections : Surface Eligibility & Source"; ui_tooltip =
        "Section label, not a functional control: the settings below\n"
        "select eligible receiving surfaces and reflection sources,\n"
        "provide miss fallbacks, and condition source radiance.\n"
        ""; > = 0;

uniform int EFX_SSR_SurfaceTarget <
    ui_category = "Reflections"; ui_label = "Surface Target Mode"; ui_type = "combo";
    ui_items = "All\0Floors\0Walls\0Ceilings\0Floors + Ceilings\0Floors + Walls\0Walls + Ceiling\0";
    ui_tooltip =
        "Receiver orientation gating, applied identically to all\n"
        "six implementations: the gate resolves once in the shared\n"
        "setup and folds into the published region, so it costs one\n"
        "comparison per core, a rejected receiver traces nothing,\n"
        "publishes a closed region and leaves no history.\n"
        "";
> = 0;

uniform float EFX_SSR_SurfaceAngle < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Reflections"; ui_label = "Surface Angle Threshold"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05;
    ui_tooltip =
        "The |normal.y| orientation band separating\n"
        "floors/walls/ceilings for the Surface Target Mode. 0.5 =\n"
        "the default. Only effective when Surface Target Mode is\n"
        "not All.\n"
        "";
> = 0.5;

uniform int EFX_SSR_ReflectionSource <
    ui_category = "Reflections"; ui_label = "Reflection Source"; ui_type = "combo";
    ui_items = "Current Frame (reference)\0Pristine Frame\0";
    ui_tooltip =
        "Which image the reflection samples. Current Frame is the\n"
        "consistent choice: the reflected world is the scene as it\n"
        "has been rendered, including any AO or SSGI the suite\n"
        "applied before this effect, so a reflection can never be\n"
        "brighter than its surroundings.\n"
        "";
> = 0;

uniform float3 EFX_SSR_EnvironmentColor <
    ui_category = "Reflections"; ui_label = "Environment Color"; ui_type = "color";
    ui_tooltip =
        "Environment fill for rays that exhausted their budget or\n"
        "left the screen frustum: instead of a black hole on the\n"
        "reflective surface, the miss composites this color, shaped\n"
        "by the same Fresnel, Intensity and depth fade as a\n"
        "confirmed hit. Black (the default) keeps the no-fill\n"
        "behavior.\n"
        "";
> = float3(0.0, 0.0, 0.0);

uniform int EFX_SSR_SkyFallback <
    ui_category = "Reflections"; ui_label = "Sky Fallback"; ui_type = "combo";
    ui_items = "Off\0Pristine Frame\0Environment Color\0";
    ui_tooltip =
        "Fill for rays that exit the frame pointing upward (applied\n"
        "to every implementation). Off keeps the miss unfilled (the\n"
        "environment term alone). Pristine Frame projects the ray\n"
        "into the framework-captured pristine pre-effect frame and\n"
        "fetches the sky there.\n"
        "";
> = 0;

uniform float EFX_SSR_SourceClamp < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Reflections"; ui_label = "Source Brightness Limit"; ui_min = 0.0; ui_max = 8.0; ui_step = 0.25;
    ui_tooltip =
        "Bounds the reflected sample's luminance to this multiple\n"
        "of the receiving surface's own. 0 (default) is off.\n"
        "";
> = 0.0;

uniform float EFX_SSR_ReflectionThreshold < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Reflections"; ui_label = "Reflection Brightness Threshold"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_tooltip =
        "Pixel brightness threshold controlling which source pixels\n"
        "are eligible to be reflected. Only source pixels whose\n"
        "luminance exceeds this threshold contribute fully.\n"
        "";
> = 0.0;

uniform int EFX_SSR_RTAdvancedHeader < ui_type = "radio"; ui_category = "Reflections"; ui_label = " "; ui_text = "\nReflections : Ray Tracing"; ui_tooltip =
        "Section label, not a functional control. The controls\n"
        "below configure ray reach, thickness, roughness and march\n"
        "sampling. Controls unused by the selected implementation\n"
        "are ignored.\n"
        "This header is inert and has no effect on the image.\n"
        ""; > = 0;

uniform float EFX_SSR_RayLength < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Reflections"; ui_label = "Ray Length"; ui_min = 0.001; ui_max = 0.2; ui_step = 0.001;
    ui_tooltip =
        "Scales the ray reach for each reflection implementation.\n"
        "Higher values extend the search but may increase\n"
        "screen-edge misses or false hits. On Adaptive Thickness\n"
        "it sets the stride density and on Conservative DDA the\n"
        "step budget (the frame itself bounds every ray).\n"
        "";
> = 0.02;

uniform float EFX_SSR_ThicknessScale < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Reflections"; ui_label = "Thickness Scale"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.05;
    ui_tooltip =
        "Multiplier on EVERY implementation's own acceptance band:\n"
        "Stochastic's dynamic thickness, Adaptive Thickness'\n"
        "thickness threshold, Linear Trace's depth thickness,\n"
        "Exponential's accept range, Glossy Blend's ray depth and\n"
        "Hi-Z Conservative's prepass-fed thickness window.\n"
        "";
> = 1.0;

uniform float EFX_SSR_Roughness < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Reflections"; ui_label = "Roughness"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_tooltip =
        "Ray-direction scatter, consumed by every implementation\n"
        "through its own mechanism: Stochastic and Adaptive\n"
        "Thickness jitter the reflection normal, Linear Trace\n"
        "applies a light direction jitter, Exponential raises its\n"
        "stride jitter amount, Glossy Blend drives the\n"
        "mirror/hemisphere blend exponent, Hi-Z Conservative adds a\n"
        "bounded lobe jitter. Values below 0.1 trace a pure mirror\n"
        "on Linear, Exponential, Adaptive Thickness and Hi-Z.\n"
        "";
> = 0.1;
uniform float EFX_SSR_SurfaceRoughness < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Reflections"; ui_label = "Surface Roughness"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05;
    ui_tooltip =
        "Screen-space roughness proxy derived from receiver orientation,\n"
        "not material roughness. It provides a controllable fallback\n"
        "when no material G-buffer is available; it cannot recover\n"
        "per-pixel material properties from a post-process frame.\n"
        "";
> = 0.0;
uniform float EFX_SSR_LobeBias < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Reflections"; ui_label = "Off-Specular Peak"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05;
    ui_tooltip =
        "Biases rough reflection directions toward the surface\n"
        "normal at grazing angles (the off-specular peak), so the\n"
        "lobe stays inside the frame and fewer rough reflections\n"
        "are lost at screen edges. Scales with Roughness; 0 keeps\n"
        "the pure mirror direction.\n"
        "";
> = 0.0;

// Mirror direction with the off-specular peak: the bias grows with the
// squared roughness and the grazing angle (1 - N.V), so mirrors (Roughness
// 0) and face-on receivers keep the exact reflection.
float3 EFX_SSR_MirrorDir(float3 viewDir, float3 n, float rough)
{
    float3 r = reflect(-viewDir, n);
    const float k = saturate(EFX_SSR_LobeBias)
        * (1.0 - saturate(dot(n, viewDir))) * (1.0 - saturate(dot(n, viewDir)))
        * saturate(rough * 2.0);
    return (k > 0.0) ? EFX_SafeNormalize(lerp(r, n, k)) : r;
}

uniform float EFX_SSR_LobeRoughness < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Reflections"; ui_label = "Lobe Roughness"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_tooltip =
        "Lobe roughness for Glossy Blend SSR (impl 4). At 0 the\n"
        "shared Roughness slider defines the lobe; above 0 this\n"
        "value overrides the lobe shape for Glossy Blend only,\n"
        "while other implementations keep using Roughness.\n"
        "";
> = 0.0;

uniform int EFX_SSR_JitterPattern <
    ui_category = "Reflections"; ui_label = "Jitter Pattern"; ui_type = "combo";
    ui_items = "Off\0Interleaved Gradient\0Blue Noise\0";
    ui_tooltip =
        "Off disables temporal phase rotation and keeps the phase\n"
        "frame-stable. Interleaved Gradient selects the procedural\n"
        "IGN phase; Blue Noise selects the Framework blue-noise tile.\n"
        "Both active patterns rotate over time when valid motion\n"
        "is published.";
> = 1;

uniform float EFX_SSR_StrideJitter < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Reflections"; ui_label = "Stride Jitter"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05;
    ui_tooltip =
        "Amplitude of the per-pixel march-phase jitter for the\n"
        "Stochastic and Adaptive Thickness marches, and of the\n"
        "Glossy march's stride noise (Linear and Conservative\n"
        "DDA use fixed strides). 1 (default) is the full amplitude.\n"
        "";
> = 1.0;

uniform int EFX_SSR_SurfaceDetailHeader2 < ui_type = "radio"; ui_category = "Reflections"; ui_label = " "; ui_text = "\nReflections : Surface Reconstruction & Filtering"; ui_tooltip =
        "Section label, not a functional control: the settings below\n"
        "configure detail and normal reconstruction, spatial and\n"
        "roughness-dependent filtering.\n"
        ""; > = 0;
uniform float EFX_SSR_Detail < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Reflections"; ui_label = "Detail"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05;
    ui_tooltip =
        "Detail perturbs the traced normal with backbuffer luma\n"
        "gradients before the march, so reflections follow surface\n"
        "micro-detail. 0 (the default) traces the geometric normal\n"
        "only.\n"
        "";
> = 0.0;
uniform int EFX_SSR_UsePristineFrame <
    ui_category = "Reflections"; ui_label = "Detail Frame Source"; ui_type = "combo";
    ui_items = "Current Frame\0Pristine Frame\0";
    ui_tooltip =
        "Which frame the Detail control's luma gradients are\n"
        "computed from. Current Frame samples the live back buffer\n"
        "(the default).\n"
        "";
> = 0;
uniform float EFX_SSR_DetailRadius < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Reflections"; ui_label = "Detail Radius"; ui_min = 1.0; ui_max = 8.0; ui_step = 0.5;
    ui_tooltip =
        "Tap spacing of the luma gradient Detail uses, in pixels\n"
        "multiplied by Detail. 1 is the one-pixel gradient at\n"
        "Detail 1 (maximum detail, maximum shimmer); widening it\n"
        "low-passes the gradient so the bump reflects broader\n"
        "surface shape instead of per-pixel noise.\n"
        "No effect while Detail is 0.\n"
        "";
> = 1.0;
uniform float EFX_SSR_NormalRadius < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Reflections"; ui_label = "Normal Sample Radius"; ui_min = 1.0; ui_max = 4.0; ui_step = 0.25;
    ui_tooltip =
        "Sets pixel spacing for depth-based normal reconstruction.\n"
        "Wider spacing smooths noisy normals on grazing surfaces\n"
        "without extra samples.\n"
        "";
> = 2.0;
uniform float EFX_SSR_BentNormalBias < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Reflections"; ui_label = "Bent Normal Guidance"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05;
    ui_tooltip =
        "Reorients rough reflection lobes toward the least-occluded\n"
        "direction (the shared Lighting-family bent-normal bus,\n"
        "published by the Ambient Occlusion effect's GTAO\n"
        "implementations): the trace normal blends toward the bent\n"
        "normal proportionally to roughness, so rough lobes sample\n"
        "unoccluded space instead of tracing rays their own\n"
        "geometry blocks.\n"
        "";
> = 0.0;
uniform int EFX_SSR_RoughResolution <
    ui_category = "Reflections"; ui_label = "Filter Resolution"; ui_type = "combo";
    ui_items = "Full\0Half\0Quarter\0Global\0";
    ui_tooltip =
        "Resolution of the post-trace rough-reflection spatial filter.\n"
        "Ray tracing resolution is the separate Resolution control;\n"
        "sharp detail, normals, hit UV metadata, Hi-Z and all temporal\n"
        "histories remain full resolution. Half/Quarter\n"
        "reconstruct filtered radiance with depth/range/normal guidance.\n"
        "Global follows Framework Resolution; unsupported footprints\n"
        "use the full-resolution filter.\n";
> = 3;
uniform float EFX_SSR_FilterRadius < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Reflections"; ui_label = "Filter Radius"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05;
    ui_tooltip =
        "Radius, in pixels, of the roughness-driven spatial filter,\n"
        "applied to every implementation. 0 (the default)\n"
        "contributes no radius of its own - the kernel then follows\n"
        "Roughness alone (no filter and no cost at Roughness 0).\n"
        "";
> = 0.0;
uniform float EFX_SSR_NormalAwareFilter < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Reflections"; ui_label = "Normal-Aware Filter"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05;
    ui_tooltip =
        "Adds a normal-agreement edge stop to the composite's\n"
        "spatial filter, fed by the estimate pass's stored receiver\n"
        "normals (its MRT second target): catches creases and\n"
        "corners where depth is continuous but orientation changes,\n"
        "so rough-reflection noise smooths without bleeding across\n"
        "the crease.\n"
        "";
> = 0.0;
uniform int EFX_SSR_ConeTracing <
    ui_category = "Reflections"; ui_label = "Roughness Cone Tracing"; ui_type = "combo";
    ui_items = "Off\0On\0";
    ui_tooltip =
        "Sample the shared scene mip pyramid for hit colors at a\n"
        "roughness-derived level-of-detail: a hit at distance d\n"
        "with roughness r reads the mip level of its cone footprint\n"
        "(the physically correct blur for rough reflections, which\n"
        "a mirror never triggers). The pyramid is published by the\n"
        "Global Illumination technique: it must be enabled and run\n"
        "before this effect, or hits keep full-resolution color.\n"
        "";
> = 0;
uniform float EFX_SSR_SpecularOcclusion < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Reflections"; ui_label = "Specular Occlusion"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05;
    ui_tooltip =
        "Reduces reflected hit radiance where the shared\n"
        "bent-normal data indicates occlusion. Requires Ambient\n"
        "Occlusion to publish bent normals.\n"
        "";
> = 0.0;

uniform int EFX_SSR_HitResponseGroupHeader < ui_type = "radio"; ui_category = "Reflections"; ui_label = " "; ui_text = "\nReflections : Hit Confidence & Edge Validation"; ui_tooltip =
        "Section label, not a functional control: the settings below\n"
        "govern hit confidence, screen-border fading and\n"
        "geometry-edge rejection.\n"
        ""; > = 0;

uniform float EFX_SSR_ConfidenceThreshold < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Reflections"; ui_label = "Confidence Threshold"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05;
    ui_tooltip =
        "Applies one normalized geometric confidence test to every\n"
        "tracer: screen-border distance and local hit-depth\n"
        "continuity. It is independent of each method's artistic\n"
        "distance / fade response. 0 disables the extra depth taps;\n"
        "higher values reject more low-confidence silhouette hits.\n"
        "";
> = 0.0;

uniform float EFX_SSR_HitDistanceFade < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Reflections"; ui_label = "Hit-Distance Confidence Fade"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05;
    ui_tooltip =
        "Fades reflection coverage with the screen distance between a\n"
        "receiver and its hit: far-traveled hits are the least reliable\n"
        "(thin geometry, disocclusion, screen edges). 0 (the default)\n"
        "keeps every hit's confidence; 1 fades linearly to zero across\n"
        "the screen width.";
> = 0.0;

uniform float EFX_SSR_RoughEdgeFade < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Reflections"; ui_label = "Rough Edge Fade"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05;
    ui_tooltip =
        "Fades reflections whose hit lands near the screen border,\n"
        "earlier for rough reflections than for mirrors (their lobe\n"
        "already reaches past the frame). 0 keeps every border hit\n"
        "at full confidence.\n"
        "";
> = 0.0;

uniform float EFX_SSR_GeometryEdgeMask < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Reflections"; ui_label = "Geometry Edge Masking"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05;
    ui_tooltip =
        "Fades reflections out tightly around object silhouettes,\n"
        "where a screen-space trace is most likely to be wrong (a\n"
        "strength dial over the edge-mask threshold). The mask\n"
        "compares receiver normals with all four axial neighbours;\n"
        "a disagreement marks a depth / normal discontinuity.\n"
        "";
> = 0.0;

uniform int EFX_SSR_CompositeResponseHeader < ui_type = "radio"; ui_category = "Reflections"; ui_label = " "; ui_text = "\nReflections : Fresnel & Composite Response"; ui_tooltip =
        "Section label, not a functional control: the settings below\n"
        "define the Fresnel response - the reflection angle exponent\n"
        "and normal-incidence base reflectivity. Primary Strength\n"
        "and Intensity remain above this subgroup. This header is\n"
        "inert and has no effect on the image.\n"
        ""; > = 0;

uniform float EFX_SSR_FresnelExponent < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Reflections"; ui_label = "Reflection Exponent"; ui_min = 1.0; ui_max = 10.0; ui_step = 0.1;
    ui_tooltip =
        "Schlick angle-falloff power applied in the composite. 5 is the\n"
        "conventional exponent; the 1.0 default spreads reflections\n"
        "across more of the surface. Higher values restrict reflections\n"
        "to flatter grazing angles. Glossy Blend uses a\n"
        "roughness-lerped exponent (lerp(4, 0, roughness)) instead\n"
        "of this value, so rough glossy surfaces keep full-strength\n"
        "Fresnel.\n"
        "";
> = 1.0;

uniform float EFX_SSR_F0 < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Reflections"; ui_label = "Base Reflectivity (F0)"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005;
    ui_tooltip =
        "Uniform normal-incidence reflectivity for the Schlick term.\n"
        "0.04 is a dielectric approximation. Without material\n"
        "buffers this is not a per-pixel metallic F0 and cannot\n"
        "represent different surface materials in one frame.\n"
        "";
> = 0.04;
uniform float EFX_SSR_MultiScatter < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Reflections"; ui_label = "Multi-Scatter Compensation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01;
    ui_tooltip =
        "Restores the energy a single-scatter Fresnel term loses to\n"
        "repeated microfacet bounces (the Fdez-Aguera multi-scatter\n"
        "closed form), so rough and metallic surfaces keep their\n"
        "reflection brightness at grazing angles instead of\n"
        "dimming. 0 (the default) keeps the single-scatter Schlick\n"
        "term; 1 applies the full compensation.\n"
        "";
> = 0.0;

// ===========================================================================
// Hidden source uniforms
// ===========================================================================
// Hidden source uniforms are declared by each effect; ReShade does not merge
// declarations between effects. The depth-availability source is retained for
// the Framework-off fallback. With Framework active, depth validity comes from
// the shared control texture. Frame-time input uses ReShade's frametime source
// in milliseconds.
uniform float EFX_SSR_Timer < source = "timer"; hidden = true; >;
uniform float EFX_SSR_FrameTimeMs < source = "frametime"; hidden = true; >;
uniform int   EFX_SSR_FrameCount < source = "framecount"; hidden = true; >;
uniform bool  EFX_SSR_DepthAvailable < source = "bufready_depth"; hidden = true; >;
// ===========================================================================
// Blending group.
// ===========================================================================
uniform bool EFX_SSR_OverrideBlend < ui_category = "Blending"; ui_category_toggle = 1; ui_label = "Override Blending Mode"; ui_tooltip =
        "When enabled, this effect uses its local Blend Mode and\n"
        "Opacity. Otherwise, it follows the Framework blending\n"
        "settings.\n"
        "";  ui_category_closed = 1;> = false;
uniform int EFX_SSR_Blend < ui_category = "Blending"; ui_label = "Blend Mode"; ui_type = "combo";
    ui_items = "Normal\0Add\0Screen\0Multiply\0Overlay\0Soft Light\0Hard Light\0Difference\0Lighten\0Darken\0Color Dodge\0Color Burn\0Exclusion\0Hue\0Saturation\0Color\0Luminosity\0Linear Burn\0Linear Dodge\0Vivid Light\0Linear Light\0Pin Light\0Hard Mix\0";
    ui_tooltip =
        "Selects how this effect is composited with the source\n"
        "image. Normal uses the standard effect composite; other\n"
        "modes apply the selected blend operation.\n"
        ""; > = 0;
uniform float EFX_SSR_Opacity < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Blending"; ui_label = "Opacity"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Final mix between the game image and the\n"
        "reflection-composited result.\n"
        ""; > = 1.0;

uniform bool EFX_SSR_OverrideGrain <
    ui_category = "Film Grain";
    ui_category_toggle = 1;
    ui_label = "Override Film Grain";
    ui_tooltip =
        "Adds this effect's local Film Grain within its active\n"
        "region, after the Framework's full-screen grain pass.\n"
        "Disabled: no local grain is added.";
 ui_category_closed = 1;> = false;
uniform int EFX_SSR_Grain <
    ui_category = "Film Grain";
    ui_label = "Implementation";
    ui_type = "combo";
    ui_items = "None\0Emulsion\0Energy Conservative\0Digital Sensor\0Gaussian Multiplicative\0Rotated Perlin\0Density Perlin\0Simplex Gradient\0Quantized Halide\0Correlated Grain\0";
    ui_tooltip =
        "Selects the grain pattern used by this effect when\n"
        "Override Film Grain is enabled. The available patterns\n"
        "match the Framework grain system.\n"
        "";
> = 0;
uniform float EFX_SSR_GrainAmount < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Film Grain Amount"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the framework's Film Grain Amount - only\n"
        "active when Override Film Grain is enabled. Strength of\n"
        "the grain (0 bypasses before any noise evaluation).\n"
        ""; > = 0.0;
uniform float EFX_SSR_GrainSize < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Film Grain Size"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.05; ui_tooltip =
        "LOCAL override of the framework's Film Grain Size - only\n"
        "active when Override Film Grain is enabled. Grain cell\n"
        "size in pixels.\n"
        ""; > = 1.0;
uniform float EFX_SSR_GrainAnchor < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Anchor"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the framework's Grain Anchor - only\n"
        "active when Override Film Grain is enabled. The luminance\n"
        "the grain response is centered on.\n"
        ""; > = 0.18;
uniform float EFX_SSR_GrainShadowReach < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Shadow Reach"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the framework's Grain Shadow Reach -\n"
        "only active when Override Film Grain is enabled. How far\n"
        "below the anchor the grain response fades out.\n"
        ""; > = 0.18;
uniform float EFX_SSR_GrainHighlightReach < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Highlight Reach"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the framework's Grain Highlight Reach -\n"
        "only active when Override Film Grain is enabled. How far\n"
        "above the anchor the grain response fades out.\n"
        ""; > = 0.5;
uniform float EFX_SSR_GrainDecorrelation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Color Decorrelation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "LOCAL override of the framework's Grain Color\n"
        "Decorrelation - only active when Override Film Grain is\n"
        "enabled. Mix between monochrome grain and independent\n"
        "per-channel dye-layer grain.\n"
        ""; > = 0.0;

uniform float EFX_SSR_GrainAnimationSpeed < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Film Grain"; ui_label = "Grain Animation Speed";
    ui_min = 0.0; ui_max = 4.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the Framework Grain Animation Speed.\n"
        "0 freezes the selected pattern; 1 is nominal; higher values\n"
        "accelerate its flicker or shimmer. Used only while Override\n"
        "Film Grain is enabled.";
> = 1.0;

// ===========================================================================
// Depth Buffer group.
// ===========================================================================
uniform bool  EFX_SSR_OverrideDepth < ui_category = "Depth Buffer"; ui_category_toggle = 1; ui_label = "Override Depth Buffer"; ui_tooltip =
        "When enabled, this effect uses its local Depth Range\n"
        "settings. Otherwise, it follows the Framework depth\n"
        "settings.\n"
        "";  ui_category_closed = 1;> = false;
uniform int   EFX_SSR_DepthLayer < ui_category = "Depth Buffer"; ui_label = "Depth Range"; ui_type = "combo"; ui_items = "Full Screen\0Foreground\0Midground\0Background\0Midground + Background\0Custom Range\0"; ui_tooltip =
        "Limits where the effect renders, in ReShade normalized\n"
        "linearized depth.\n"
        ""; > = 0;
uniform float EFX_SSR_DepthNear < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Near Depth Layer"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip =
        "Near culling point for the Custom Range preset.\n"
        ""; > = 0.0;
uniform float EFX_SSR_DepthFar < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Far Depth Layer"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip =
        "Far culling point for the Custom Range preset.\n"
        ""; > = 1.0;
uniform float EFX_SSR_DepthCull < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Culling Softness"; ui_min = 0.0; ui_max = 0.25; ui_step = 0.005; ui_tooltip =
        "Width of the smooth transition at both culling points.\n"
        ""; > = 0.02;

// ===========================================================================
// ===========================================================================
// Adaptive Sampling group.
// ===========================================================================
uniform bool EFX_SSR_OverrideAS < ui_category = "Adaptive Sampling"; ui_category_toggle = 1; ui_label = "Override Adaptive Sampling"; ui_tooltip =
        "When enabled, this effect uses its own Sampling Policy\n"
        "selection below instead of the global setting published by\n"
        "the 'EchelonFX | Framework' effect's Adaptive Sampling\n"
        "group. Disabled by default: the effect follows the\n"
        "framework's global Enable Adaptive Sampling master switch.\n"
        "Preset-stored per-effect values are kept and reapply the\n"
        "moment this is enabled.\n"
        "";  ui_category_closed = 1;> = false;
uniform int EFX_SSR_SamplingPolicy <
    ui_category = "Adaptive Sampling"; ui_label = "Sampling Policy"; ui_type = "combo";
    ui_items = "Fixed Quality\0Depth/Edge Adaptive\0Frame-Time Guard\0Hybrid Adaptive\0";
    ui_tooltip =
        "Opt-in adaptive trace budget. The policy scales the march\n"
        "step budget of every implementation, while the bisection\n"
        "refinement follows the Quality ladder. The depth/edge\n"
        "modes fetch two extra depth samples for complexity; frame\n"
        "time is ReShade's last-frame duration, not a GPU-only\n"
        "timer.\n"
        "";
> = 0;
uniform float EFX_SSR_TargetFrameTimeMs < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Adaptive Sampling"; ui_label = "Target Frame Time (Ms)"; ui_min = 8.0; ui_max = 50.0; ui_step = 0.5; ui_tooltip =
        "Frame budget (milliseconds) at which the frame-time guard\n"
        "starts reducing samples; requires a non-fixed sampling\n"
        "policy.\n"
        ""; > = 16.7;
uniform float EFX_SSR_MinimumBudgetRatio < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Adaptive Sampling"; ui_label = "Minimum Sample Budget Ratio"; ui_min = 0.25; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Lower bound on the trace budget under frame-time pressure,\n"
        "as a ratio of the requested count (clamped to 0.25-1.0).\n"
        ""; > = 0.5;

// Motion Vectors group (consumer side of EchelonFX_Motion.fxh).
// ===========================================================================
uniform bool EFX_SSR_OverrideMotion < ui_category = "Motion Vectors"; ui_category_toggle = 1; ui_label = "Override Motion Vectors"; ui_tooltip =
        "When enabled, this effect uses its own Motion Vectors\n"
        "settings (below) instead of the global settings published\n"
        "by the Framework.\n"
        "";  ui_category_closed = 1;> = false;

uniform float EFX_SSR_MotionConfidence < __UNIFORM_SLIDER_FLOAT1 ui_category = "Motion Vectors"; ui_label = "Confidence Threshold"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Consumer-side acceptance threshold on the published\n"
        "vectors' confidence, applied while 'Override Motion\n"
        "Vectors' is enabled. Higher values reject uncertain\n"
        "reprojections harder - fewer ghosting artifacts at the\n"
        "cost of more pixels falling back to the current-frame\n"
        "trace.\n"
        ""; > = 0.5;
uniform float EFX_SSR_HistoryWeight < __UNIFORM_SLIDER_FLOAT1 ui_category = "Motion Vectors"; ui_label = "History Weight"; ui_min = 0.0; ui_max = 0.95; ui_step = 0.05; ui_tooltip =
        "How much of the previous-frame reflection the temporal\n"
        "resolve carries forward (the exponential-moving-average\n"
        "history weight ceiling), applied to all six\n"
        "implementations when the Framework publishes motion\n"
        "vectors. The effective ceiling drops to 0.5 whenever\n"
        "the pixel's motion exceeds one pixel.\n"
        ""; > = 0.85;
uniform int EFX_SSR_HistoryClamp < ui_category = "Motion Vectors"; ui_label = "History Clamp"; ui_type = "combo"; ui_items = "Padded Range\0Variance Moments\0YCoCg Variance\0"; ui_tooltip =
        "Box shape of the store-time ghost clamp that confines the\n"
        "payload entering the history (the shared store clamp; the\n"
        "same nine neighborhood fetches in all modes). Padded Range\n"
        "(default) is the classic [min, max] box widened by 25% of\n"
        "its range per side.\n"
        ""; > = 0;
uniform float EFX_SSR_AdaptiveFeedback < __UNIFORM_SLIDER_FLOAT1 ui_category = "Motion Vectors"; ui_label = "Adaptive Feedback"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Divergence-driven reduction of the history blend: when the\n"
        "history diverges from the current-frame trace the feedback\n"
        "drops toward 80% of the History Weight, so genuinely\n"
        "changing reflections re-converge faster without lowering\n"
        "the noise resolution of static areas. 0 keeps the fixed\n"
        "EMA (default). Applies to all six implementations.\n"
        ""; > = 0.0;
uniform float EFX_SSR_MotionDecay < __UNIFORM_SLIDER_FLOAT1 ui_category = "Motion Vectors"; ui_label = "Motion Decay"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Motion-distance decay of the history blend: a reprojection\n"
        "that moves the history fetch far across the frame (256 px\n"
        "or more at full gain) receives no history at all, cutting\n"
        "the smear trails a noisy vector leaves on fast pans. 0\n"
        "keeps the fixed EMA (default). Applies to all six\n"
        "implementations.\n"
        ""; > = 0.0;
uniform float EFX_SSR_MotionFade < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Motion Vectors"; ui_label = "Reflection Motion Fade"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05;
    ui_tooltip =
        "Scales the temporal history weight down as the\n"
        "reprojection moves farther (a history fetched 16 px or\n"
        "more away at full gain receives no weight), so reflections\n"
        "fade during fast camera or object movement instead of\n"
        "smearing. 0 keeps the history weight untouched. Needs\n"
        "Temporal Accumulation and published motion vectors.\n"
        "";
> = 0.0;
uniform float EFX_SSR_OklabTemporal < __UNIFORM_SLIDER_FLOAT1 ui_category = "Motion Vectors"; ui_label = "Oklab Temporal Blend"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Perceptual temporal blending: interpolates the\n"
        "current-frame reflection trace with the reprojected\n"
        "history in Oklab perceptual color space instead of linear\n"
        "RGB, eliminating the hue-popping artifact during temporal\n"
        "convergence. 0 (the default) keeps the linear blend.\n"
        ""; > = 0.0;
uniform float EFX_SSR_CatmullRomHistory < __UNIFORM_SLIDER_FLOAT1 ui_category = "Motion Vectors"; ui_label = "History Sharpening"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Applies a zero-extra-fetch Laplacian sharpen to the\n"
        "validated four-tap, depth-rejected bilinear history.\n"
        "0 preserves the bilinear result; higher values reduce\n"
        "temporal softening. This is not Catmull-Rom filtering.\n"
        ""; > = 0.0;

uniform bool EFX_SSR_UseMotionHistory <
    ui_category = "Motion Vectors"; ui_label = "Temporal Accumulation";
    ui_tooltip =
        "Reprojects the previous frame's reflection through the\n"
        "framework's published motion vectors and blends it in\n"
        "(History Weight below).\n"
        "";
> = false;

// ===========================================================================
// Debanding & Dithering group.
// ===========================================================================
uniform bool EFX_SSR_OverrideDD < ui_category = "Debanding & Dithering"; ui_category_toggle = 1; ui_label = "Override Debanding & Dithering"; ui_tooltip =
        "Adds local debanding and dithering within this effect's\n"
        "active region, after the Framework's full-screen pass.\n"
        "Disabled: no local DD is applied.";  ui_category_closed = 1;> = false;
uniform int EFX_SSR_DebandMode < ui_category = "Debanding & Dithering"; ui_label = "Debanding System"; ui_type = "combo"; ui_items = "Off\0Standard\0Advanced\0"; ui_tooltip =
        "Per-effect counterpart of the framework's 'Debanding\n"
        "system' selector, applied to this effect's composite\n"
        "output only while 'Override Debanding & Dithering' is\n"
        "enabled. Off costs nothing; Standard runs one neighborhood\n"
        "pass at the resolved sampling quality; Advanced runs two\n"
        "passes, the second at a doubled radius.\n"
        ""; > = 0;
uniform float EFX_SSR_DebandStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Debanding Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Per-effect counterpart of the framework's 'Debanding\n"
        "strength' slider: how far threshold-accepted neighborhood\n"
        "evidence may pull this effect's output toward the local\n"
        "average. Applies only while 'Override Debanding &\n"
        "Dithering' is enabled.\n"
        ""; > = 0.75;
uniform float EFX_SSR_DebandThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Banding Detection Threshold"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.05; ui_tooltip =
        "Per-effect counterpart of the framework's 'Banding\n"
        "detection threshold' slider, in LSB units of the resolved\n"
        "output bit depth: samples within this distance count as\n"
        "banding evidence, anything beyond is preserved as detail.\n"
        "Applies only while 'Override Debanding & Dithering' is\n"
        "enabled.\n"
        ""; > = 1.0;
uniform int EFX_SSR_DebandSampling < ui_category = "Debanding & Dithering"; ui_label = "Sampling Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip =
        "Per-effect counterpart of the framework's 'Sampling\n"
        "quality' selector: Performance and Balanced sample 4 taps\n"
        "in one iteration, Quality and Ultra run two iterations (8\n"
        "taps) with Ultra fading acceptance smoothly. Global\n"
        "follows the shared quality level. Applies only while\n"
        "'Override Debanding & Dithering' is enabled.\n"
        ""; > = 4;
uniform int EFX_SSR_DitherMode < ui_category = "Debanding & Dithering"; ui_label = "Dithering System"; ui_type = "combo"; ui_items = "Off\0Ordered\0Blue Noise\0"; ui_tooltip =
        "Per-effect counterpart of the framework's 'Dithering\n"
        "system' selector, applied to this effect's composite\n"
        "output after debanding: Off, Ordered (deterministic 8x8\n"
        "Bayer) or Blue Noise (the framework-shared\n"
        "high-pass-ranked dither tile).\n"
        ""; > = 0;
uniform float EFX_SSR_DitherStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Dithering Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Per-effect counterpart of the framework's 'Dithering\n"
        "strength' slider: 1.0 is the classic full-scale dither\n"
        "(+/- 0.5 LSB of the resolved output bit depth). Applies\n"
        "only while 'Override Debanding & Dithering' is enabled.\n"
        ""; > = 1.0;
uniform int EFX_SSR_OutputBitDepth < ui_category = "Debanding & Dithering"; ui_label = "Output Bit Depth"; ui_type = "combo"; ui_items = "Auto\06-bit\08-bit\010-bit\016-bit\0"; ui_tooltip =
        "Per-effect counterpart of the framework's 'Output bit\n"
        "depth' selector: Auto resolves through ReShade's runtime\n"
        "macros. Applies only while 'Override Debanding &\n"
        "Dithering' is enabled.\n"
        ""; > = 0;

// ===========================================================================
// Debug group (declared last so it sorts last).
// ===========================================================================
uniform int EFX_SSR_Debug < ui_category = "Debug"; ui_label = "Debug View"; ui_type = "combo";
    ui_items = "Normal\0Split Screen A/B\0Raw Effect\0Absolute Difference\0Signed Contribution\0Depth Buffer\0Reflection / Confidence\0Banding Detection\0Debanding Contribution\0Dithering Signal\0";
    ui_tooltip =
        "Selects diagnostic views for reflection luminance, hit\n"
        "confidence, trace status, depth, and shared\n"
        "debanding/dithering output.\n"
        "";
 ui_category_closed = 1;> = 0;

// Resolved Debug View with the suite screenshot guard: while ReShade captures
// a screenshot and the Framework is active, every diagnostic view (2 and
// above) collapses to Normal for this frame. Every pass resolves its mode
// through this helper so the estimator never stores view-6 intermediates (and
// the stores never poison their histories) during a capture.
int EFX_SSR_DebugMode(bool frameworkActive, float4 fw2)
{
    const int raw = EFX_Kernel_Debug(EFX_SSR_Debug, frameworkActive, (int)fw2.a);
    return (raw >= 2 && frameworkActive && EFX_Kernel_Texel(9).w > 0.5) ? 0 : raw;
}

// ===========================================================================
// Shared constants.
// ===========================================================================
// The near plane of ReShade's OWN depth linearization. This must be 1.0, not the
// spatial reference's 0.5: ReShade.fxh's GetLinearizedDepth hardcodes
// `const float N = 1.0;` and returns  dn = d / (FAR - d*(FAR - 1)), which solves
// to  z_view = dn*(FAR - 1) + 1  - a linear depth normalized over [1 m, FAR].
// The projection scale below must therefore be lerp(1/FAR, 1, depth); using 0.5
// reconstructs every view position too close to the camera by 0.5*(1 - depth)
// metres, which compresses the whole reflection laterally toward the screen
// centre: -33% at 1.5 m, -25% at 2 m, -10% at 5 m, -5% at 10 m. It is a shared,
// systematic, sub-pixel-invisible error on all six implementations, and the
// reference cannot expose it because a plausible-looking mirror hides it.
static const float SSR_NEAR_PLANE       = 1.0;      // ReShade's hardcoded linearization N
// Receiver cutoff (the spatial reference's DEPTH_BOUNDARY default). Receivers at
// or beyond this normalized depth are treated as sky: no trace, closed region,
// poisoned history. Deliberately tighter than the shared marcher sky constant
// EFX_RT_SKY_Z = 0.999, exactly as the reference is.
static const float SSR_DEPTH_BOUNDARY   = 0.85;     // Stochastic SSR DEPTH_BOUNDARY (shared receiver cutoff)
static const float SSR_DEPTH_FADE_START = 0.75;     // Stochastic SSR DEPTH_FADE_START
static const float SSR_TAIL_FEATHERING  = 0.0;      // Stochastic SSR TAIL_FEATHERING
static const float SSR_EPSILON          = 1e-6;

static const float SSR_MIRROR_VALID_EPSILON = 0.001;
static const float SSR_PI                   = 3.14159265;  // the glossy-blend reference's cos(raybias * PI)
// The framework's Depth Buffer Baseline floors the near boundary of every depth
// range. Reflections are the one effect whose domain is the FAR part of the depth
// buffer (it already rejects receivers past SSR_DEPTH_BOUNDARY), so a near-UI
// baseline can only narrow that domain - and at the tooltip's own recommended
// value (80) it collapses the live band to [0.80, 0.85], i.e. 5% of the depth,
// which reads as "reflections do not render" in every implementation while the
// references (which have no baseline) are unaffected. The clamp below lets the
// baseline exclude at most a quarter of the reflection domain.
static const float SSR_BASELINE_MAX_FRACTION = 0.75;
// Debug view 6 state codes (blue channel).
static const float SSR_DEBUG_STATE_OUT_OF_RANGE = 0.75;
static const float SSR_DEBUG_STATE_GATED        = 0.50;
static const float SSR_DEBUG_STATE_NO_DEPTH     = 1.00;

// The Ray Length slider's neutral value: 0.02 reproduces every reference default.
static const float SSR_RAY_LENGTH_NEUTRAL     = 0.02;
// Surface Target softness (the documented approximation, see the gate below):
// half-width of the orientation ramp about the Surface Angle Threshold.
static const float SSR_SURFACE_GATE_SOFTNESS  = 0.05;

// ---------------------------------------------------------------------------
// REFERENCE CONSTANT REGISTER
// ---------------------------------------------------------------------------
// Every number the march cores use is declared here under the reference that
// owns it, carrying the reference's own symbol name and shipped default, so each
// march body reads like the reference line it came from and a line-by-line audit
// needs no second file open. Nothing is shared between implementations: two
// references that happen to use 0.01 for different purposes keep two constants,
// because they mean two different things and must be tunable independently.
//
// Only the genuinely cross-implementation quantities stay above this block: the
// receiver cutoff (SSR_DEPTH_BOUNDARY), the depth fade (SSR_DEPTH_FADE_START),
// the shared tail feathering, the dielectric F0 and the Ray Length neutral.
// ---------------------------------------------------------------------------
// ---- Stochastic SSR (the stochastic-lineage mirror march) -----------------
static const float SSR_STOCHASTIC_RAY_LENGTH_SCALE   = 9.0;    // RAY_LENGTH_SCALE
static const float SSR_STOCHASTIC_ORIGIN_BIAS        = -0.0004;// RAY_ORIGIN_BIAS
static const float SSR_STOCHASTIC_BIAS_DEPTH_SCALE   = 0.01;   // depth * RAY_ORIGIN_BIAS * 0.01
static const float SSR_STOCHASTIC_GATE_FRACTION      = 0.1;    // gateThreshold = reach * 0.1
static const float SSR_STOCHASTIC_EXTRA_THICKNESS    = 0.01;   // extraThickness
static const float SSR_STOCHASTIC_THICKNESS_SCALE    = 0.05;   // currentPos.z * 0.05
static const float SSR_STOCHASTIC_REFINE_SLOPE       = 0.01;   // finalDiff < z * 0.01 + 0.01
static const float SSR_STOCHASTIC_REFINE_FLOOR       = 0.01;
static const float SSR_STOCHASTIC_EDGE_FADE_WIDTH    = 0.05;   // smoothstep(0, 0.05, edgeFade)
// ---- Adaptive Thickness SSR (the adaptive-thickness lineage) ---------------
static const float SSR_ADAPTIVE_MAX_DIST               = 4.0;    // SSR_MAX_DIST
static const float SSR_ADAPTIVE_DIST_FADE              = 10.0;   // SSR_DIST_FADE
static const float SSR_ADAPTIVE_FADE_DISTANCE          = 4.999;  // FadeDistance default
static const float SSR_ADAPTIVE_THICKNESS_THRESHOLD    = 0.003;  // THICKNESS_THRESHOLD
static const float SSR_ADAPTIVE_NDOTV_FLOOR            = 0.2;    // max(NdotV, 0.2)
static const float SSR_ADAPTIVE_STEP_THICKNESS_SCALE   = 1.5;    // rayStepSizeZ * 1.5
static const float SSR_ADAPTIVE_RAY_DEPTH_SCALE        = 0.2;    // * (1 + rayDepth * 0.2)
static const int   SSR_ADAPTIVE_MAX_MISSES             = 4;      // MAX_MISSES
static const float SSR_ADAPTIVE_HEAD_ON_LIMIT          = 0.9;    // dot(viewDir, normal) > 0.9
static const float SSR_ADAPTIVE_ORIGIN_BIAS_BASE       = 0.0005; // (0.0005 + depth * 0.02)
static const float SSR_ADAPTIVE_ORIGIN_BIAS_DEPTH      = 0.02;
static const float SSR_ADAPTIVE_JITTER_SCALE           = 0.15;   // EnableRayJitter scale
static const float SSR_ADAPTIVE_EDGE_MASK_FLOOR        = 0.001;  // smoothstep(0, 0.001, edgeDist)
static const float SSR_ADAPTIVE_SKY_FALLBACK_DEPTH     = 1.2;    // depth * 1.2 + 0.012
static const float SSR_ADAPTIVE_SKY_FALLBACK_BASE      = 0.012;
static const float SSR_ADAPTIVE_SKY_FALLBACK_MAX       = 10.0;
static const float SSR_ADAPTIVE_SKY_FALLBACK_TOP       = 0.2;    // smoothstep(0, 0.2, uv.y): fade zone at the top of the frame
static const float SSR_ADAPTIVE_SKY_FALLBACK_UPWARD    = 5.0;    // rayDir.y * 5
static const float SSR_ADAPTIVE_DEGENERATE_EPSILON     = 1.0e-4; // dot(deltaUV, deltaUV) guard (verbatim: ||deltaUV|| < 0.01)
static const float SSR_ADAPTIVE_GEO_MASK_LOW           = 0.05;   // smoothstep(0.05, EDGE_MASK_THRESHOLD, ..)
static const float SSR_ADAPTIVE_GEO_MASK_THRESHOLD     = 1.0;    // EDGE_MASK_THRESHOLD
// ---- Linear Trace SSR (the linear-trace lineage) --------------------------
static const float SSR_LINEAR_STEP_SCALE           = 2.0;    // viewPos.z * 2.0
static const float SSR_LINEAR_DEPTH_THICKNESS      = 0.01;   // DepthThickness
static const float SSR_LINEAR_DEPTH_MIN            = 0.001;  // sampleDepth > 0.001
static const float SSR_LINEAR_DEPTH_MAX            = 0.999;  // sampleDepth < 0.999
static const float SSR_LINEAR_JITTER_SCALE         = 0.1;    // shared-Roughness approximation
static const float SSR_LINEAR_BAND_STRIDE_SCALE    = 1.5;    // minimum stride-consistent band width
// ---- Exponential Trace SSR (the exponential-stride lineage) ---------------
static const float SSR_EXPONENTIAL_RAY_INC               = 1.6;    // SSR_RAY_INC
static const float SSR_EXPONENTIAL_ACCEPT_RANGE          = 2.5;    // SSR_ACCEPT_RANGE
static const float SSR_EXPONENTIAL_JITTER_BASE           = 0.25;   // SSR_JITTER_AMOUNT
static const float SSR_EXPONENTIAL_JITTER_ROUGHNESS      = 0.75;   // 0.25 + roughness * 0.75
static const float SSR_EXPONENTIAL_STEP_BASE             = 0.2;    // ray.step base
static const float SSR_EXPONENTIAL_STEP_JITTER           = 0.05;   // + 0.05 * jitter * amount
static const float SSR_EXPONENTIAL_GRAZING_FLOOR         = 1e-3;   // rcp(1e-3 + saturate(...))
static const float SSR_EXPONENTIAL_STEP_FLOOR            = 1e-7;
static const float SSR_EXPONENTIAL_FADE_DIST             = 0.8;    // SSR_FADE_DIST: saturate(1 - depth / 0.8)
// ---- Glossy Blend SSR (the glossy-blend lineage) --------------------------
static const float SSR_GLOSSY_STEP_SCALE               = 0.01;   // position.z * 0.01
static const float SSR_GLOSSY_STEP_NOISE               = 1.0;    // STEPNOISE
// SSR_GLOSSY_RAY_INC (the lineage's RAYINC=2.0) is now quality-scaled inline
// in EFX_SSR_TraceGlossyBlend via the lineage's own RayIncPreset
// {2.0, 1.14, 1.045, 1.02} - see the trace function for the derivation.
static const float SSR_GLOSSY_RAY_DEPTH                = 5.0;    // RAYDEPTH
static const float SSR_GLOSSY_INV_TONEMAPPER_FLOOR     = 1.001;  // InvTonemapper denominator
static const float SSR_GLOSSY_EXPONENT_FLOOR           = 1e-6;
static const float SSR_GLOSSY_INV_TONEMAPPER_DENOM_FLOOR = 1.0e-3;
static const float SSR_GLOSSY_DEPTH_FADE               = 0.8;    // depthfade: FadeFac = 1 - pow(depth, ITM(0.8))
static const float SSR_GLOSSY_FRESNEL_EXPONENT         = 4.0;    // EXP (lerped to 0 by roughness, exactly as the reference)
// ---- Hi-Z Conservative SSR (the conservative-DDA lineage) -----------------
static const float SSR_CONSERVATIVE_HIZ_DEPTH_BIAS           = 0.001;  // keeps R16F min-depth conservative
static const float SSR_CONSERVATIVE_HIZ_MIN_ADVANCE          = 1.0e-7;   // prevents zero-progress cell-boundary steps
static const float SSR_HIT_REPROJECTION_TOLERANCE_PIXELS      = 2.5;    // provider motion is pixel-quantized
static const float SSR_CONSERVATIVE_LIFT_STEP                = 0.1;    // normalize(increment) * 0.1 (world units)
static const float SSR_CONSERVATIVE_STEP_GROWTH              = 1.05;   // step > maxSteps: *= 1.05
static const float SSR_CONSERVATIVE_THICKNESS_BASE           = 0.01;   // (0.01 + thickness)
static const float SSR_CONSERVATIVE_THICKNESS_SCALE          = 320.0;  // * 320
static const float SSR_CONSERVATIVE_THICKNESS_DEPTH_BIAS     = 0.25;   // * (0.25 + depth)
static const float SSR_CONSERVATIVE_THICKNESS_DEPTH_WEIGHT   = 2.0;    // * saturate(depth * 2)
static const float SSR_CONSERVATIVE_SNAP_GROWTH              = 2.5;    // * (1 + depth * 2.5)
static const float SSR_CONSERVATIVE_SNAP_FLOOR               = 0.01;   // max(0.01, ...)
static const float SSR_CONSERVATIVE_BEHIND_DISTANCE_SCALE    = 2.0;    // + distance(...) * 2.0
static const float SSR_CONSERVATIVE_BEHIND_WINDOW_SCALE      = 2.0;    // + 2 * abs(behind.z - scene.z)
static const float SSR_CONSERVATIVE_BEHIND_Z_WINDOW          = 50.0;   // z >= screen.z + 50 && window >= 50
static const float SSR_CONSERVATIVE_NORMAL_DISAGREEMENT      = 0.2;    // distance(hitN, targetN) >= 0.2
static const float SSR_CONSERVATIVE_NORMAL_RETRY_DELTA       = 16.0;   // neighbor z delta that invalidates a normal
static const float SSR_CONSERVATIVE_AVOID_THIN               = 0.75;   // fGIAvoidThin (window < depth * 100 * 0.75 rejects)
static const float SSR_CONSERVATIVE_ROUGHNESS_PROMOTION      = 0.1;    // drtf.y >= 0.1 promotes behind-hits
static const float SSR_CONSERVATIVE_ROUGHNESS_INFLATE        = 0.005;  // depth += depth * roughness * 0.1 * 0.05
static const int   SSR_CONSERVATIVE_THICKNESS_RADIUS         = 4;      // the thickness walk radius
static const float SSR_CONSERVATIVE_THICKNESS_CONTINUITY     = 0.015;  // depthLimit = refDepth * 0.015
static const float SSR_CONSERVATIVE_ROUGHNESS_CONTRAST       = 4.0;    // luma-contrast roughness scale
static const float SSR_CONSERVATIVE_MERGING_ROUGHNESS        = 0.5;    // fSSRMergingRoughness
static const float SSR_CONSERVATIVE_MERGING_ORIENTATION      = 0.5;    // fSSRMergingOrientation
static const float SSR_CONSERVATIVE_DISTANCE_FADE            = 0.9;    // fDistanceFading (linear back to source past 0.9)
static const float SSR_CONSERVATIVE_SKY_DEPTH                = 0.999;  // fSkyDepth
static const float3 SSR_CONSERVATIVE_PREFERRED_ORIENTATION   = float3(0.0, 0.89442719, -0.4472136); // normalize(0, up, toward-camera)
static const float SSR_CONSERVATIVE_JITTER_SCALE             = 0.12;   // shared-Roughness approximation
static const int   SSR_CONSERVATIVE_STEP_BUDGET_MULTIPLIER   = 2;      // step < maxSteps * 2
static const int   SSR_CONSERVATIVE_LOOP_GUARD               = 1024;   // Absolute safety cap for the runtime-derived march budget.
// The suite's shared Roughness default, the baseline the mirror-only lineages
// (Adaptive Thickness, Linear Trace, Exponential, Conservative DDA) compensate
// so their shipped state reproduces each reference's pure mirror.
static const float SSR_ROUGHNESS_SHARED_DEFAULT             = 0.1;

// ===========================================================================
// Unit conversions. These functions are the only place where the far-plane
// scale is applied, keeping normalized and metric depth out of march bodies.
// ===========================================================================
float EFX_SSR_NormalizedToMetricDepth(float normalizedDepth)
{
    return normalizedDepth * RESHADE_DEPTH_LINEARIZATION_FAR_PLANE;
}

float EFX_SSR_MetricToNormalizedDepth(float metricDepth)
{
    return metricDepth * rcp(RESHADE_DEPTH_LINEARIZATION_FAR_PLANE);
}

float EFX_SSR_OneMeterNormalized()
{
    return EFX_SSR_MetricToNormalizedDepth(1.0);
}

// The Ray Length slider scales each implementation's reference reach.
float EFX_SSR_RayLengthScale()
{
    return EFX_SSR_RayLength / SSR_RAY_LENGTH_NEUTRAL;
}

// ===========================================================================
// Projection helpers (the stochastic reference's UVToViewSpace / ViewSpaceToUV, verbatim).
// ===========================================================================
// The ONE depth-space conversion of this file: ReShade's normalized linear depth
// -> the march's space coordinate. Because ReShade normalizes over [1 m, FAR],
// z_view = depth*(FAR-1) + 1, so the space coordinate is z_view/FAR =
// depth*(1 - 1/FAR) + 1/FAR.
float EFX_SSR_DepthToSpace(float depth, float nearRatio, float diffRatio)
{
    return mad(depth, diffRatio, nearRatio);
}

// ISOTROPIC view space: the same scale on x, y AND z, so the space is exactly
// metric/FAR and a unit direction is a true direction.
//
// The anisotropic form returned `depth` as z while scaling x/y by the projection
// scale. Those are not the same number: x/y carry z_view/FAR (proportional to
// metres) and z carried the normalized depth, so the space was anisotropic by
// z_view/(FAR*depth) = 1 + 1/z_view -- 3.0x at 1.5 m, 2.0x at 2 m, 1.25x at 5 m,
// 1.11x at 10 m. Every unit ray direction therefore had its z component divided
// by that factor, so reflections marched 67% too shallow at 1.5 m, 50% at 2 m and
// 20% at 5 m and landed progressively too far across the screen. It is shared by
// all six implementations and cannot be corrected by any per-core work.
float3 EFX_SSR_UVToViewSpace(float2 uv, float depth, float tanHalfFOVY, float tanHalfFOVX,
                             float nearRatio, float diffRatio)
{
    float projection_scale = EFX_SSR_DepthToSpace(depth, nearRatio, diffRatio);
    float ndc_x = mad(uv.x, 2.0, -1.0);
    float ndc_y = mad(uv.y, -2.0, 1.0);
    return float3(ndc_x * tanHalfFOVX * projection_scale,
                  ndc_y * tanHalfFOVY * projection_scale,
                  projection_scale);
}

float2 EFX_SSR_ViewSpaceToUV(float3 view_pos, float tanHalfFOVY, float tanHalfFOVX)
{
    // view_pos.z IS the projection scale now (the isotropic space), so the
    // inverse needs no near/far lerp - dividing by z is exact.
    float inv_projection_scale = rcp(max(view_pos.z, 1.0e-9));
    float ndc_x = view_pos.x * rcp(tanHalfFOVX) * inv_projection_scale;
    float ndc_y = view_pos.y * rcp(tanHalfFOVY) * inv_projection_scale;
    return float2(mad(ndc_x, 0.5, 0.5), mad(ndc_y, -0.5, 0.5));
}

// ---------------------------------------------------------------------------
// The conservative-DDA reference's own world (its getWorldPosition /
// getScreenPosition), reproduced in its native pixel-scaled coordinate system. The reference's
// world is  wp = ((uv - 0.5) * depth, depth) * (W, H, FAR)  with y pointing
// DOWN the screen and z in FAR-PLANE UNITS - every one of its constants (the
// 0.1 lift, the 1-unit DDA cells, the x320 thickness window, the +50
// behind-clause, the screen-diagonal march cap, the 16-unit normal retry) is
// written in those units. Keeping z normalized instead of converting it to far-plane units would scale
// every z magnitude by FAR (~1000x) and degenerated the hit windows: the x320
// window grew past the entire depth range at depth > ~0.2, so window 3 always
// passed and the mixed-unit distances admitted anything.
//
// The reference's world is exact METRIC view space (y-down) when the game's
// focal length in pixels equals FAR - its FOV Correction control exists to
// fix the shear when it does not. The port derives the correction
// analytically from the effect's own Camera Field Of View instead
// (corr = FAR / focal), so the space is always isotropic and the manual
// correction is never needed:
//   wp.x = (uv.x - 0.5) * d * W * corr = (uv.x - 0.5) * 2 * tanH * z_view
// with z_view = d * FAR, i.e. the same metric x the canonical space produces,
// with y negated. Directions crossing between the two spaces must therefore
// take the full Jacobian (x * W/(2*tanH), y * -H/(2*tanV), z * FAR) - never a
// bare axis flip, which is ~1000x off on the lateral components and was the
// second root cause of the reflections appearing in unnatural positions.
// ---------------------------------------------------------------------------
float EFX_SSR_PixelViewCorrection(float tanV)
{
    // Focal length in pixels from the vertical FOV; corr = FAR / focal makes
    // the pixel-view isotropic (the reference's fovCorrectedBufferSize).
    float focalPixels = 0.5 * (float)BUFFER_HEIGHT / max(tanV, 1.0e-4);
    return RESHADE_DEPTH_LINEARIZATION_FAR_PLANE / max(focalPixels, 1.0);
}

float3 EFX_SSR_UVToPixelView(float2 uv, float depth, float correction)
{
    return float3((uv.x - 0.5) * depth * (float)BUFFER_WIDTH * correction,
                  (uv.y - 0.5) * depth * (float)BUFFER_HEIGHT * correction,
                  depth * RESHADE_DEPTH_LINEARIZATION_FAR_PLANE);
}

// The reference's getScreenPosition: (uv.xy, normalized z). The z bounds make
// the in-screen test reject points behind the camera or beyond the far plane.
float3 EFX_SSR_PixelViewToScreen(float3 pos, float correction)
{
    float3 r = pos * float3((float)BUFFER_RCP_WIDTH / correction,
                            (float)BUFFER_RCP_HEIGHT / correction,
                            rcp(RESHADE_DEPTH_LINEARIZATION_FAR_PLANE));
    r.xy *= rcp(max(r.z, 1.0e-9));
    return float3(r.x + 0.5, r.y + 0.5, r.z);
}

// ---------------------------------------------------------------------------
// The reference's normal reconstruction, in ITS world (computeNormal +
// getNormal): cross(center - north, center - east) over one-pixel neighbors,
// negated to point OUT of the surface (toward the camera), with the >16-unit
// neighbor-delta validity retry (reversed neighbors) exactly as its normal
// prepass does. Both normals of the disagreement gate come from this one
// function, so the comparison is space-consistent.
// ---------------------------------------------------------------------------
// Caller-held-depth form: identical reconstruction, but the center texel's
// linearized depth is supplied by the caller instead of being re-fetched.
// Two call sites already hold the exact value (the trace setup's centerDepth
// and the conservative bounce's pre-inflation DRTF fetch), so the re-fetch
// was a duplicate point sample of the same coordinate on the same path.
float3 EFX_SSR_PixelViewNormalD(float2 uv, float correction, float centerDepthHeld)
{
    float2 px = ReShade::PixelSize;
    float dC = centerDepthHeld;
    float3 pC = EFX_SSR_UVToPixelView(uv, dC, correction);
    float2 uvN = uv - float2(0.0, px.y); // north = one pixel up-screen
    float2 uvE = uv + float2(px.x, 0.0); // east  = one pixel right
    float3 pN = EFX_SSR_UVToPixelView(uvN, EFX_SampleDepth(uvN), correction);
    float3 pE = EFX_SSR_UVToPixelView(uvE, EFX_SampleDepth(uvE), correction);
    float3 n = cross(pC - pN, pC - pE);
    float mD = max(abs(pC.z - pN.z), abs(pC.z - pE.z));
    if (mD > SSR_CONSERVATIVE_NORMAL_RETRY_DELTA)
    {
        // Retry with the neighbors reversed (the reference's reverse pass).
        float2 uvS = uv + float2(0.0, px.y);
        float2 uvW = uv - float2(px.x, 0.0);
        float3 pS = EFX_SSR_UVToPixelView(uvS, EFX_SampleDepth(uvS), correction);
        float3 pW = EFX_SSR_UVToPixelView(uvW, EFX_SampleDepth(uvW), correction);
        n = cross(pC - pS, pC - pW);
    }
    float n2 = dot(n, n);
    return (n2 > 0.0) ? -n * rsqrt(n2) : float3(0.0, 0.0, -1.0);
}

// Fetching wrapper for call sites that do not hold the center texel's depth
// (the disagreement gate's hit normal): identical reconstruction, one extra
// point fetch.
float3 EFX_SSR_PixelViewNormal(float2 uv, float correction)
{
    return EFX_SSR_PixelViewNormalD(uv, correction, EFX_SampleDepth(uv));
}

// ===========================================================================
// Normal reconstruction (the stochastic reference's PS_ReconstructNormals, verbatim: the
// short-side cross form). Returns the outward normal, which in this projection
// points TOWARD the camera.
// ===========================================================================
float3 EFX_SSR_ReconstructNormal(float2 uv, float centerDepth, float tanHalfFOVY, float tanHalfFOVX,
                                 float nearRatio, float diffRatio)
{
    // The reconstruction baseline is a control: at 1 px the neighbour taps sit on
    // the depth buffer's own noise on grazing surfaces, which flips the derived
    // tangent frame between frames and shows up as reflections that shift as the
    // camera moves. The references invest real hardware in this (the stochastic reference's 9x9
    // smooth-normal prepass, the glossy-blend reference's separate SNH/SNV passes, the adaptive-thickness reference's normal
    // smoothing); widening the baseline is the zero-fetch approximation of the same
    // stabilisation.
    float2 offsetX = float2(ReShade::PixelSize.x * max(EFX_SSR_NormalRadius, 1.0), 0.0);
    float2 offsetY = float2(0.0, ReShade::PixelSize.y * max(EFX_SSR_NormalRadius, 1.0));
    // The caller already holds the center fetch at every call site.
    float3 pC = EFX_SSR_UVToViewSpace(uv, centerDepth, tanHalfFOVY, tanHalfFOVX, nearRatio, diffRatio);
    float3 pL = EFX_SSR_UVToViewSpace(uv - offsetX, EFX_SampleDepth(uv - offsetX), tanHalfFOVY, tanHalfFOVX, nearRatio, diffRatio);
    float3 pR = EFX_SSR_UVToViewSpace(uv + offsetX, EFX_SampleDepth(uv + offsetX), tanHalfFOVY, tanHalfFOVX, nearRatio, diffRatio);
    float3 pT = EFX_SSR_UVToViewSpace(uv - offsetY, EFX_SampleDepth(uv - offsetY), tanHalfFOVY, tanHalfFOVX, nearRatio, diffRatio);
    float3 pB = EFX_SSR_UVToViewSpace(uv + offsetY, EFX_SampleDepth(uv + offsetY), tanHalfFOVY, tanHalfFOVX, nearRatio, diffRatio);
    float3 diffX2 = pR - pC;
    float3 diffX1 = pC - pL;
    float3 diffY2 = pB - pC;
    float3 diffY1 = pC - pT;
    // SOFT pick instead of the reference's binary one. A binary pick between two
    // candidates that both sit on the depth buffer's noise floor flips frame to
    // frame as the camera moves, which is what makes reflections appear to shift;
    // widening the baseline makes each candidate noisier and the flip more likely.
    // Weighting the two by their inverse squared length removes the discontinuity at
    // no fetch cost, and an opposite-direction pair (a real silhouette) keeps the
    // shorter candidate so the cross product never collapses.
    float lenX2 = dot(diffX2, diffX2);
    float lenX1 = dot(diffX1, diffX1);
    float3 ddx;
    if (dot(diffX2, diffX1) <= 0.0) ddx = (lenX2 < lenX1) ? diffX2 : diffX1;
    else
    {
        float wx2 = rcp(1.0 + lenX2);
        float wx1 = rcp(1.0 + lenX1);
        ddx = (diffX2 * wx2 + diffX1 * wx1) * rcp(max(wx2 + wx1, 1e-20));
    }
    float lenY2 = dot(diffY2, diffY2);
    float lenY1 = dot(diffY1, diffY1);
    float3 ddy;
    if (dot(diffY2, diffY1) <= 0.0) ddy = (lenY2 < lenY1) ? diffY2 : diffY1;
    else
    {
        float wy2 = rcp(1.0 + lenY2);
        float wy1 = rcp(1.0 + lenY1);
        ddy = (diffY2 * wy2 + diffY1 * wy1) * rcp(max(wy2 + wy1, 1e-20));
    }
    // DO NOT use EFX_SafeNormalize here. Its EFX_EPSILON floor
    // (v * rsqrt(max(dot(v,v), 1e-6))) is calibrated for unit-scale vectors, and
    // this cross product is not one: the reconstruction differences are one pixel
    // of a NORMALIZED-depth projection, so |cross| runs 7e-12 at 2 m to 1.7e-6 at
    // the far plane and dot(cross,cross) is 4e-23..3e-12 - below the 1e-6 floor
    // across the ENTIRE depth range. The floor therefore always wins, rsqrt
    // returns 1000, and the returned "normal" has length 1e-9..1e-3 instead of 1.
    // A null normal makes reflect(-viewDir, normal) return the view direction
    // unchanged, so every implementation marched straight down the camera ray and
    // sampled unrelated screen content: reflections that render, but are wrong on
    // every core at once. Normalize against the vector's own length (exact-zero
    // guard only), exactly as the references' HLSL normalize() does.
    float3 n = cross(ddx, ddy);
    float n2 = dot(n, n);
    return (n2 > 0.0) ? n * rsqrt(n2) : float3(0.0, 0.0, -1.0);
}

// ===========================================================================
// Bump detail (the stochastic reference's CalculateBumpyNormal, verbatim). Perturbs the
// geometric normal with backbuffer luma gradients.
// ===========================================================================
// Pristine-frame luma source for the Detail gradient. When the
// EFX_SSR_UsePristineFrame combo selects Pristine Frame AND the framework is running, the
// gradient is computed from the framework-captured pristine pre-effect frame
// (EchelonFX_FrameworkOriginal) instead of the live frame. This makes the
// Detail control's behavior deterministic regardless of which EchelonFX
// effects are ordered upstream. Bit-identical at default (Current Frame): the
// live back buffer is sampled, the default behavior unchanged.
float3 EFX_SSR_DetailSource(float2 uv, bool frameworkActive)
{
    return (EFX_SSR_UsePristineFrame == 1 && frameworkActive)
        ? tex2Dlod(EFX_FrameworkOriginalSampler, float4(EFX_ClampUV(uv), 0.0, 0.0)).rgb
        : EFX_SampleColor(uv).rgb;
}
float3 EFX_SSR_CalculateBumpyNormal(float2 uv, float3 geoNormal, float bumpScale, bool frameworkActive)
{
    float3 result = geoNormal;
    if (!(bumpScale <= 0.0))
    {
        // Bump strength controls perturbation amplitude; radius controls tap
        // spacing, widening the luma-gradient footprint to reduce shimmer.
        float2 texelSize = ReShade::PixelSize * max(EFX_SSR_DetailRadius, 1.0) * bumpScale;
        const float3 lumaWeights = float3(0.299, 0.587, 0.114);
        float lumaCenter = dot(EFX_SSR_DetailSource(uv, frameworkActive), lumaWeights);
        float lumaRight  = dot(EFX_SSR_DetailSource(uv + float2(texelSize.x, 0.0), frameworkActive), lumaWeights);
        float lumaBottom = dot(EFX_SSR_DetailSource(uv + float2(0.0, texelSize.y), frameworkActive), lumaWeights);
        float dx = (lumaRight - lumaCenter) * 2.5;
        float dy = (lumaBottom - lumaCenter) * 2.5;
        float3 up = (abs(geoNormal.z) < 0.999) ? float3(0.0, 0.0, 1.0) : float3(1.0, 0.0, 0.0);
        float3 tangent = EFX_SafeNormalize(cross(up, geoNormal));
        float3 bitangent = cross(geoNormal, tangent);
        float3 bumpVec = normalize(float3(-dx, -dy, 1.0));
        result = EFX_SafeNormalize(tangent * bumpVec.x + bitangent * bumpVec.y + geoNormal * bumpVec.z);
    }
    return result;
}

// ===========================================================================
// Depth fade (the stochastic reference's CalculateDepthFade, verbatim).
// ===========================================================================
float EFX_SSR_CalculateDepthFade(float depth)
{
    float fadeStartDepth = SSR_DEPTH_BOUNDARY * SSR_DEPTH_FADE_START;
    float fadeRange = SSR_DEPTH_BOUNDARY - fadeStartDepth;
    return 1.0 - saturate((depth - fadeStartDepth) / fadeRange);
}

// ---------------------------------------------------------------------------
// PER-IMPLEMENTATION RECEIVER BOUNDARY. Each reference rejects receivers at
// its own sky depth; the shared 0.85 is ONLY the stochastic lineage's
// DEPTH_BOUNDARY. Applying it to the other five truncated their domains
// (the adaptive-thickness, linear-trace and conservative-DDA references all
// trace to ~0.999; the glossy-blend reference gates at its SkyDepth 0.99; the
// exponential-stride reference's fade is already zero at 0.8, so receivers
// past that are skipped as fully-faded work).
// ---------------------------------------------------------------------------
float EFX_SSR_ReceiverBoundary(int impl)
{
    float boundary = 0.999;
    if (impl == 0) boundary = SSR_DEPTH_BOUNDARY;
    else if (impl == 3) boundary = SSR_EXPONENTIAL_FADE_DIST;
    else if (impl == 4) boundary = 0.99;
    return boundary;
}

// ---------------------------------------------------------------------------
// PER-IMPLEMENTATION COMPOSITE DEPTH FADE. Each reference fades the
// reflection with receiver depth through its own law; the shared ramp is only
// the stochastic lineage's. Applied to the layer (equivalent to the weight
// under the conservation composite, whose blend weight carries the layer's
// own magnitude).
// ---------------------------------------------------------------------------
float EFX_SSR_CompositeDepthFade(int impl, float depth)
{
    float result = 1.0 - saturate((depth - SSR_CONSERVATIVE_DISTANCE_FADE) / (1.0 - SSR_CONSERVATIVE_DISTANCE_FADE));
    if (impl == 0)
        result = EFX_SSR_CalculateDepthFade(depth);
    else if (impl == 1 || impl == 2)
        result = 1.0;
    else if (impl == 3)
        result = saturate(1.0 - depth / SSR_EXPONENTIAL_FADE_DIST);
    else if (impl == 4)
    {
        float itm = SSR_GLOSSY_DEPTH_FADE / max(SSR_GLOSSY_INV_TONEMAPPER_FLOOR - SSR_GLOSSY_DEPTH_FADE, 1.0e-3);
        result = 1.0 - pow(saturate(depth), itm);
    }
    return result;
}

bool EFX_SSR_IsOOB(float2 uv)
{
    return any(uv < 0.0) || any(uv > 1.0);
}

// ===========================================================================
// Surface Target gate is resolved once in the common receiver setup and folded
// into the shared active region before implementation dispatch. The selector
// indices are stable: 0 All, 1 Floors, 2 Walls, 3 Ceilings,
// 4 Floors + Ceilings, 5 Floors + Walls, 6 Walls + Ceiling. Y is up.
// The three smooth class factors partition the orientation domain continuously:
// the wall factor is the complement of the floor/ceiling factors, and combined
// modes sum their two class masks so the class boundary does not fade a receiver
// that is eligible under either side of the combination.
float EFX_SSR_SurfaceTargetGate(float3 normal)
{
    const int mode = EFX_SSR_SurfaceTarget;
    float result = 1.0; // All (index 0), invalid values, and mode > 6.

    if (mode >= 1 && mode <= 6)
    {
        const float threshold = saturate(EFX_SSR_SurfaceAngle);
        const float softness = SSR_SURFACE_GATE_SOFTNESS;
        const float floorFactor = smoothstep(threshold - softness, threshold + softness, normal.y);
        const float ceilingFactor = smoothstep(threshold - softness, threshold + softness, -normal.y);
        const float wallFactor = saturate(1.0 - max(floorFactor, ceilingFactor));

        if (mode == 1) result = saturate(floorFactor);
        else if (mode == 2) result = wallFactor;
        else if (mode == 3) result = saturate(ceilingFactor);
        else if (mode == 4) result = saturate(max(floorFactor, ceilingFactor));
        else if (mode == 5) result = saturate(floorFactor + wallFactor);
        else if (mode == 6) result = saturate(wallFactor + ceilingFactor);
    }
    return result;
}

// ===========================================================================
// Geometry edge mask (the adaptive-thickness reference's PS_TraceRays geoMask). The reference compares the
// receiver's normal with its four axis neighbours and fades the reflection where
// any of them disagrees, which hides the tracing errors that cluster on silhouettes.
// Resolved once per pixel and carried to every core through the trace setup, so
// the feature is shared by all six implementations instead of living in one.
// Zero-cost when disabled: the caller's uniform branch skips the two normal
// reconstructions entirely.
// ===========================================================================
float EFX_SSR_ResolveGeometryEdgeMask(float2 uv, float3 normal, float tanV, float tanH,
                               float nearRatio, float diffRatio)
{
    float strength = EFX_SSR_GeometryEdgeMask;
    float result = 1.0;
    if (!(strength <= 0.0))
    {
        float2 px = ReShade::PixelSize;
        float2 uvR = uv + float2(px.x, 0.0);
        float2 uvL = uv - float2(px.x, 0.0);
        float2 uvD = uv + float2(0.0, px.y);
        float2 uvU = uv - float2(0.0, px.y);
        float3 nR = EFX_SSR_ReconstructNormal(uvR, EFX_SampleDepth(uvR), tanV, tanH, nearRatio, diffRatio);
        float3 nL = EFX_SSR_ReconstructNormal(uvL, EFX_SampleDepth(uvL), tanV, tanH, nearRatio, diffRatio);
        float3 nD = EFX_SSR_ReconstructNormal(uvD, EFX_SampleDepth(uvD), tanV, tanH, nearRatio, diffRatio);
        float3 nU = EFX_SSR_ReconstructNormal(uvU, EFX_SampleDepth(uvU), tanV, tanH, nearRatio, diffRatio);
        float disagreement = max(max(length(normal - nR), length(normal - nL)),
                                 max(length(normal - nD), length(normal - nU)));
        float geoMask = 1.0 - smoothstep(SSR_ADAPTIVE_GEO_MASK_LOW, SSR_ADAPTIVE_GEO_MASK_THRESHOLD, disagreement);
        result = saturate(lerp(1.0, geoMask, strength));
    }
    return result;
}

// ===========================================================================
// Bayer ordered dither (the exponential-stride reference's bayer(), unrolled for max_level = 3). Used by the
// Exponential core exactly as its reference uses it. The reference's integer
// `% 2` is expressed arithmetically (the suite's SM3 portability rule bans
// integer modulo).
// ===========================================================================
float EFX_SSR_Bayer4x4(float2 pixel)
{
    float finalBayer = 0.0;
    float finalDivisor = 0.0;
    {
        float layerMult = 4.0;
        float2 bc = floor(pixel * 0.25);
        bc = bc - floor(bc * 0.5) * 2.0;
        float line0202 = bc.x * 2.0;
        finalBayer += lerp(line0202, 3.0 - line0202, bc.y) / 3.0 * layerMult;
        finalDivisor += layerMult;
    }
    {
        float layerMult = 16.0;
        float2 bc = floor(pixel * 0.5);
        bc = bc - floor(bc * 0.5) * 2.0;
        float line0202 = bc.x * 2.0;
        finalBayer += lerp(line0202, 3.0 - line0202, bc.y) / 3.0 * layerMult;
        finalDivisor += layerMult;
    }
    {
        float layerMult = 64.0;
        float2 bc = floor(pixel);
        bc = bc - floor(bc * 0.5) * 2.0;
        float line0202 = bc.x * 2.0;
        finalBayer += lerp(line0202, 3.0 - line0202, bc.y) / 3.0 * layerMult;
        finalDivisor += layerMult;
    }
    return finalBayer / finalDivisor;
}

// ===========================================================================
// Quality -> (Ray Resolution, Hit Refinement) per implementation. Every ladder
// is the reference's own budget, extended across the four tiers.
// ===========================================================================
void EFX_SSR_ResolveQuality(int quality, int impl, out int maxSteps, out int binarySteps)
{
    // Balanced preserves each implementation's reference step budget.
    // Performance reduces traversal work; Quality and Ultra add samples
    // or hit refinement within that implementation's trace model.
    if (impl == 0)      // Stochastic: the stochastic reference's MAX_STEPS 32 / BINARY_SEARCH_STEPS 4.
    {
        maxSteps = (quality == 0) ? 16 : ((quality == 1) ? 32 : ((quality == 2) ? 48 : 64));
        binarySteps = (quality == 0) ? 2 : ((quality == 1) ? 4 : 4);
    }
    else if (impl == 1) // Adaptive Thickness: the adaptive-thickness reference's 12 / 32 / 128, 2-iteration bisection.
    {
        maxSteps = (quality == 0) ? 12 : ((quality == 1) ? 32 : ((quality == 2) ? 64 : 128));
        binarySteps = 2;
    }
    else if (impl == 2) // Linear Trace: constant-stride mirror march (first hit wins; Quality and Ultra add the crossing bisection).
    {
        // Each tier has a distinct workload: Performance 16 steps, Balanced
        // 32 steps, Quality 32 + 2 crossing refinements, Ultra 32 + 4.
        // The refinement loop is statically bounded at four iterations.
        maxSteps = (quality == 0) ? 16 : 32;
        binarySteps = (quality == 0) ? 0 : ((quality == 1) ? 0 : ((quality == 2) ? 2 : 4));
    }
    else if (impl == 3) // Exponential: the exponential-stride reference's 20 steps / 3-4 refinements.
    {
        maxSteps = (quality == 0) ? 12 : ((quality == 1) ? 20 : ((quality == 2) ? 28 : 36));
        binarySteps = (quality == 0) ? 2 : ((quality == 1) ? 3 : ((quality == 2) ? 4 : 4));
    }
    else if (impl == 4) // Glossy Blend: the glossy-blend lineage's own 17 / 65 / 161 / 321 ladder (the lineage's preset 4 = 501 is not used - 321 is the highest tier that fits the real-time budget).
    {
        maxSteps = (quality == 0) ? 17 : ((quality == 1) ? 65 : ((quality == 2) ? 161 : 321));
        binarySteps = 0;
    }
    else                // Conservative DDA: the conservative-DDA reference's own 256-stride budget is the BALANCED tier.
    {
        maxSteps = (quality == 0) ? 128 : ((quality == 1) ? 256 : ((quality == 2) ? 384 : 512));
        binarySteps = 0;
    }
}

// ===========================================================================
// Shared hit-color fetch (the Roughness Cone Tracing control). Default path is
// the exact full-resolution backbuffer sample every reference uses (none of
// the six fetch mips); with cone tracing on AND the shared scene mip pyramid
// fresh, the hit color comes from the pyramid at the LOD matching the cone
// footprint. A stale pyramid falls back safely.
// Hit color stays at full resolution by default. Distance-based mip
// averaging would blur mirror reflections and alter radiance on distant hits;
// roughness-cone sampling remains the explicit option for controlled blur.
// ===========================================================================
float3 EFX_SSR_FetchHitColor(float2 hitUV, float2 receiverUV, float pristineSource, float3 receiverNormal)
{
    float3 sceneColor = (pristineSource > 0.5)
        ? tex2Dlod(EFX_FrameworkOriginalSampler, float4(EFX_ClampUV(hitUV), 0.0, 0.0)).rgb
        : EFX_SampleColor(hitUV).rgb;
    float3 result = sceneColor;
    if (EFX_SSR_ConeTracing == 1 && EFX_RT_SceneMipsFresh((float)EFX_SSR_FrameCount))
    {
        float2 hitDelta = hitUV - receiverUV;
        float hitScreenDist = length(hitDelta) * max((float)BUFFER_WIDTH, (float)BUFFER_HEIGHT);
        if (EFX_SSR_PositioningSpace == 1)
            hitScreenDist *= EFX_CameraProjection_TangentFootprintScale(receiverNormal, hitDelta);
        else if (EFX_SSR_PositioningSpace == 2)
            hitScreenDist = 2.0;
        float rough2 = EFX_SSR_Roughness * EFX_SSR_Roughness;
        float coneLod = clamp(log2(max(hitScreenDist * rough2 * 4.0, 1.0)), 0.0, 5.0);
        if (coneLod > 0.0)
            result = tex2Dlod(EFX_RT_SceneMipsLinear, float4(EFX_ClampUV(hitUV), 0.0, coneLod)).rgb;
    }
    // Threshold and source clamp apply to the final hit color (cone-traced or
    // not), so a blurred mip sample cannot bypass either gate.
    if (EFX_SSR_ReflectionThreshold > 0.0)
    {
        float hitLuma = EFX_Luma(result);
        if (hitLuma < EFX_SSR_ReflectionThreshold)
            result *= saturate(hitLuma / max(EFX_SSR_ReflectionThreshold, 1.0e-4));
    }
    if (EFX_SSR_SourceClamp > 0.0)
    {
        float3 receiverColor = EFX_SampleColor(receiverUV).rgb;
        float receiverLuma = max(EFX_Luma(receiverColor), 1.0e-3);
        float hitLuma = max(EFX_Luma(result), 0.0);
        float bound = receiverLuma * EFX_SSR_SourceClamp;
        if (hitLuma > bound) result *= bound * rcp(max(hitLuma, 1.0e-4));
    }
    return result;
}

// ===========================================================================
// Shared march setup, built once per pixel in the Estimate pass. Every core
// receives the SAME validated receiver state (single source of truth), and the
// explicit normalized/metric reach fields are filled by the named conversions.
// ===========================================================================
struct EFX_SSR_TraceSetup
{
    float2 uv;
    float3 startPos;
    float3 viewDir;          // receiver -> camera (unit)
    float3 normal;           // outward, TOWARD the camera (unit)
    float  centerDepth;      // normalized linearized depth
    float  depthEdgeMask;    // resolved in uniform control flow (fwidth)
    float  tanV;
    float  tanH;
    float  nearRatio;
    float  diffRatio;
    int    maxSteps;
    int    binarySteps;
    float  rayInc;           // the quality tier's OWN stride growth (Glossy; frozen before any adaptive reduction)
    float  rayLengthScale;   // Ray Length / neutral (each core's native reach law)
    float  roughness;
    float  surfaceGate;      // 0 = receiver rejected by Surface Target Mode
    float  pristineSource;   // 1 = sample the framework's pristine capture
    float  pristineAvailable; // 1 = the framework capture is fresh this frame
    float  accumulating;     // 1 = a temporal history is being resolved this frame
    float  thicknessScale;   // shared multiplier on this core's own acceptance band
    float  scatterScale;     // ray-scatter amplitude (reduced with no accumulation)
    float2 pixel;            // SV_Position.xy (per-pixel phase sources)
};

struct EFX_SSR_TraceResult
{
    float3 radiance;
    float  confidence;
    float3 rayDir;         // the direction actually marched (0 = the setup's mirror direction)
    float2 hitUV;
    float  normalizedDistance;
    float  metricDistance;
    float  edgeAttenuation;
    float  hit;
    float  skyFallback;
    float  miss;
    float  exhausted;        // the march ran and found no hit (environment fill eligible)
};

EFX_SSR_TraceResult EFX_SSR_TraceResultEmpty()
{
    EFX_SSR_TraceResult result;
    result.radiance = 0.0.xxx;
    result.confidence = 0.0;
    result.hitUV = 0.0.xx;
    result.rayDir = 0.0.xxx;
    result.normalizedDistance = 0.0;
    result.metricDistance = 0.0;
    result.edgeAttenuation = 0.0;
    result.hit = 0.0;
    result.skyFallback = 0.0;
    result.miss = 1.0;
    result.exhausted = 0.0;
    return result;
}

void EFX_SSR_TraceResultFinalize(inout EFX_SSR_TraceResult result)
{
    // Finalize runs only after a march, so a miss here is an exhausted ray -
    // unlike the empty results of rejected receivers, depth bypasses and
    // confidence-culled hits, which never reach this line.
    result.exhausted = (result.miss > 0.5) ? 1.0 : 0.0;
    result.radiance = max(result.radiance, 0.0.xxx);
    result.confidence = saturate(result.confidence);
    result.hitUV = EFX_ClampUV(result.hitUV);
    result.normalizedDistance = max(result.normalizedDistance, 0.0);
    result.metricDistance = max(result.metricDistance, 0.0);
    result.edgeAttenuation = saturate(result.edgeAttenuation);
    result.hit = saturate(result.hit);
    result.skyFallback = saturate(result.skyFallback);
    result.miss = saturate(result.miss);
}

// ===========================================================================
// Implementation 0 - Stochastic SSR.
//   Lineage: the stochastic-lineage jittered mirror march. 1:1 - jittered
//   mirror direction, negative origin bias, dynamic two-layer thickness,
//   binary refinement, edge + distance fade.
// ===========================================================================

// Heitz GGX visible-normal sampling. It samples only microfacets visible from
// the receiver view direction, avoiding wasted back-facing NDF samples. This
// provides rough-ray directions, not a complete BRDF/PDF estimator: the
// post-process has no material G-buffer from which to evaluate per-pixel F0.
float3 EFX_SSR_SampleGGXVNDF(float2 xi, float3 viewDir, float3 normal, float roughness)
{
    float3 tangent, bitangent;
    EFX_RT_TangentFrame(normal, tangent, bitangent);
    float3 V = EFX_SafeNormalize(float3(dot(viewDir, tangent),
                                        dot(viewDir, bitangent),
                                        dot(viewDir, normal)));
    float3 result = reflect(-viewDir, normal);
    if (!(V.z <= 1.0e-4))
    {
        float alpha = max(roughness * roughness, 1.0e-3);
        float3 Vh = EFX_SafeNormalize(float3(alpha * V.x, alpha * V.y, V.z));
        float lensq = dot(Vh.xy, Vh.xy);
        float3 T1 = (lensq > 1.0e-8)
            ? float3(-Vh.y, Vh.x, 0.0) * rsqrt(lensq)
            : float3(1.0, 0.0, 0.0);
        float3 T2 = cross(Vh, T1);

        float radius = sqrt(saturate(xi.x));
        float phi = 6.28318530718 * frac(xi.y);
        float diskX = radius * cos(phi);
        float diskY = radius * sin(phi);
        diskY = lerp(sqrt(max(0.0, 1.0 - diskX * diskX)),
                     diskY, 0.5 * (1.0 + Vh.z));

        float nhZ = sqrt(max(0.0, 1.0 - diskX * diskX - diskY * diskY));
        float3 Nh = T1 * diskX + T2 * diskY + Vh * nhZ;
        float3 Ne = EFX_SafeNormalize(float3(alpha * Nh.x, alpha * Nh.y, max(Nh.z, 0.0)));
        float3 H = EFX_SafeNormalize(tangent * Ne.x + bitangent * Ne.y + normal * Ne.z);
        float3 sampledDirection = reflect(-viewDir, H);
        if (dot(sampledDirection, normal) > 1.0e-4)
            result = EFX_SafeNormalize(sampledDirection);
    }
    return result;
}

EFX_SSR_TraceResult EFX_SSR_TraceStochastic(EFX_SSR_TraceSetup s, float2 noise)
{
    EFX_SSR_TraceResult result = EFX_SSR_TraceResultEmpty();
    // Surface Target: the gate arrives pre-folded into the published region, so
    // this core pays one comparison instead of a masked multiply per hit. That is
    // the optimal-performance form of the reference's orientationIntensity, which
    // it applies as a finalMask multiplier; the visible result is identical
    // because the region factor scales the whole composite layer.
    if (s.surfaceGate <= 0.0) return result;
    // REFERENCE: dynamicRayLengthNormalized = min(RAY_LENGTH_SCALE * depth, 1.0 - depth).
    // The shared slider supplies the reach scale, so the shipped default reproduces
    // RAY_LENGTH_SCALE = 9 exactly.
    float dynamicRayLengthNormalized = min(SSR_STOCHASTIC_RAY_LENGTH_SCALE * s.rayLengthScale * s.centerDepth,
                                           1.0 - s.centerDepth);
    if (dynamicRayLengthNormalized <= SSR_EPSILON) return result;
    // Loop-invariant: the hit-test gate threshold depends only on the ray
    // reach and a compile-time constant, never on the march step - hoisted
    // beside the step size instead of being re-derived per hit candidate
    // (bit-identical value).
    const float gateThreshold = dynamicRayLengthNormalized * SSR_STOCHASTIC_GATE_FRACTION;
    float stepSize = dynamicRayLengthNormalized / float(max(s.maxSteps, 1));
    float3 mirrorDir = EFX_SSR_MirrorDir(s.viewDir, s.normal, s.roughness);
    if (dot(mirrorDir, mirrorDir) < SSR_MIRROR_VALID_EPSILON) return result;

    // GGX visible-normal sampling avoids wasting rough-lobe rays on
    // back-facing microfacets. The R2 sequence reuses the existing per-pixel
    // phase and does not add a texture fetch.
    float2 vndfXi = EFX_RT_SampleXi(noise.x, 1);
    float3 rayDir = (s.roughness > 1.0e-4)
        ? EFX_SSR_SampleGGXVNDF(vndfXi, s.viewDir, s.normal,
                                saturate(s.roughness * s.scatterScale))
        : mirrorDir;
    result.rayDir = rayDir;
    if (dot(rayDir, s.normal) <= 0.0) rayDir = mirrorDir;

    // REFERENCE: biasedOffset = RAY_ORIGIN_BIAS + (depth * RAY_ORIGIN_BIAS * 0.01);
    //            biasedStartPos = StartPos - (normal * biasedOffset);
    // The negative bias lifts the origin along the outward normal, so the first
    // sample cannot band-hit the receiver's own surface.
    float biasedOffset = SSR_STOCHASTIC_ORIGIN_BIAS + (s.centerDepth * SSR_STOCHASTIC_ORIGIN_BIAS * SSR_STOCHASTIC_BIAS_DEPTH_SCALE);
    float3 biasedStartPos = s.startPos - (s.normal * biasedOffset);
    // STRIDE PHASE. The stochastic reference jitters the start offset and the per-step advance by a
    // uniform [0,1) phase on the assumption that its temporal blend averages them.
    // With accumulation off there is nothing to average, so that jitter IS the grain
    // and it modulates the stride into visible bands on magnified (near) geometry.
    // Held at the midpoint the march becomes a deterministic equal-stride advance -
    // the linear-trace reference's behaviour - and only the roughness jitter remains.
    float jitterAmp = clamp(EFX_SSR_StrideJitter, 0.0, 1.0);
    float phaseStart = (s.accumulating > 0.5) ? lerp(0.5, noise.x, jitterAmp) : 0.5;
    float phaseStep = (s.accumulating > 0.5) ? lerp(0.5, noise.y, jitterAmp) : 0.5;
    float t = stepSize * phaseStart;

    float3 spec = 0.0.xxx;
    bool hitFound = false;
    float distanceRatio = 0.0;
    float2 finalUV = 0.0.xx;

    [loop] for (int i = 0; i < s.maxSteps; i++)
    {
        if (t >= dynamicRayLengthNormalized) break;
        float3 currentPos = biasedStartPos + rayDir * t;
        float2 hitUV = EFX_SSR_ViewSpaceToUV(currentPos, s.tanV, s.tanH);
        if (EFX_SSR_IsOOB(hitUV)) break;

        float sceneDepth = EFX_SampleDepth(hitUV);
        // Use a positive if-guard instead of a dynamic `continue` (fxc X3511
        // safety for [loop] shaders — break/continue inside a [loop] can be
        // rejected at runtime even when the offline compile passes). When
        // sceneDepth exceeds the receiver cutoff, advance by a full stride and
        // skip the per-step hit test; otherwise run the hit test and the
        // phase-adjusted advance.
        if (sceneDepth <= SSR_DEPTH_BOUNDARY)
        {
            float3 scenePos = EFX_SSR_UVToViewSpace(hitUV, sceneDepth, s.tanV, s.tanH, s.nearRatio, s.diffRatio);
            float depthDiff = currentPos.z - scenePos.z;

            if (depthDiff > 0.0) // REFERENCE: passed behind the surface.
            {
                float extraThickness = (t > gateThreshold) ? SSR_STOCHASTIC_EXTRA_THICKNESS : 0.0;
                float dynamicThickness = ((currentPos.z * SSR_STOCHASTIC_THICKNESS_SCALE) + extraThickness) * s.thicknessScale;
                if (depthDiff < dynamicThickness)
                {
                    float bsT = t;
                    float bsStep = stepSize;
                    float3 bsPos = currentPos;
                    float2 bsUV = hitUV;
                    float3 bsScenePos = scenePos;
                    [loop] for (int j = 0; j < s.binarySteps; j++)
                    {
                        bsStep *= 0.5;
                        bsT += (bsPos.z > bsScenePos.z) ? -bsStep : bsStep;
                        bsPos = biasedStartPos + rayDir * bsT;
                        bsUV = EFX_SSR_ViewSpaceToUV(bsPos, s.tanV, s.tanH);
                        bsScenePos = EFX_SSR_UVToViewSpace(bsUV, EFX_SampleDepth(bsUV), s.tanV, s.tanH, s.nearRatio, s.diffRatio);
                    }
                    // REFERENCE: abs(finalDepthDiff) < (pos.z * 0.01 + 0.01).
                    if (abs(bsPos.z - bsScenePos.z) < bsPos.z * SSR_STOCHASTIC_REFINE_SLOPE + SSR_STOCHASTIC_REFINE_FLOOR)
                    {
                        hitFound = true;
                        distanceRatio = bsT / dynamicRayLengthNormalized;
                        finalUV = bsUV;
                        break;
                    }
                }
            }
            t += stepSize * phaseStep;
        }
        else
        {
            t += stepSize;
        }
    }

    if (hitFound)
    {
        float3 hitColor = EFX_SSR_FetchHitColor(finalUV, s.uv, s.pristineSource, s.normal);
        float2 edgeFadeUV = abs(finalUV * 2.0 - 1.0);
        float edgeFade = saturate(1.0 - max(edgeFadeUV.x, edgeFadeUV.y));
        edgeFade = smoothstep(0.0, SSR_STOCHASTIC_EDGE_FADE_WIDTH, edgeFade);
        float maxDistFade = pow(saturate(1.0 - distanceRatio), SSR_TAIL_FEATHERING + SSR_EPSILON);
        float mask = maxDistFade * edgeFade;
        // UNMASKED radiance: the trace mask travels as `confidence` and becomes the
        // composite's blend weight, so the reflection replaces the surface in
        // proportion to its coverage instead of being added in proportion to its
        // brightness.
        spec = hitColor;
        result.confidence = mask;
        result.edgeAttenuation = edgeFade;
    }
    result.radiance = spec;
    result.hitUV = finalUV;
    result.normalizedDistance = distanceRatio * dynamicRayLengthNormalized;
    result.metricDistance = EFX_SSR_NormalizedToMetricDepth(result.normalizedDistance);
    result.hit = hitFound ? 1.0 : 0.0;
    result.skyFallback = 0.0;
    result.miss = hitFound ? 0.0 : 1.0;
    EFX_SSR_TraceResultFinalize(result);
    return result;
}

// Normalize roughness-jittered surface normals without allowing a
// degenerate perturbation to inject NaNs into any reflection marcher. For all
// non-degenerate inputs this is the same vector normalization as normalize();
// the original surface normal is the deterministic fallback at grazing angles.
float3 EFX_SSR_NormalizeJitterNormal(float3 candidate, float3 surfaceNormal)
{
    const float candidateLengthSq = dot(candidate, candidate);
    if (candidateLengthSq > EFX_EPSILON)
        return candidate * rsqrt(candidateLengthSq);

    const float fallbackLengthSq = dot(surfaceNormal, surfaceNormal);
    if (fallbackLengthSq <= EFX_EPSILON)
        return float3(0.0, 0.0, -1.0);
    return surfaceNormal * rsqrt(fallbackLengthSq);
}

// ===========================================================================
// Implementation 1 - Adaptive Thickness SSR.
// Reference: the adaptive-thickness reference's PS_TraceRays + its RT_TraceRay (linear
// branch). 1:1 - head-on rejection, K = 1/z interpolation over the march
// segment, grazing-compensated thickness floored by the local z travel,
// consecutive-miss termination, 2-iteration joint UV/K bisection.
// ===========================================================================
EFX_SSR_TraceResult EFX_SSR_TraceAdaptiveThickness(EFX_SSR_TraceSetup s, float2 noise)
{
    EFX_SSR_TraceResult result = EFX_SSR_TraceResultEmpty();
    if (s.surfaceGate <= 0.0) return result; // Surface Target (folded into the region)
    // Keep the maximum reach in normalized-depth units. Screen bounds
    // terminate the march; clamping to 1 - receiverDepth would make the
    // requested reach shrink with scene depth.
    float maxDist = SSR_ADAPTIVE_MAX_DIST * s.rayLengthScale;
    if (maxDist <= SSR_EPSILON) return result;
    float3 mirrorDir = EFX_SSR_MirrorDir(s.viewDir, s.normal, s.roughness);
    if (dot(mirrorDir, mirrorDir) < SSR_MIRROR_VALID_EPSILON) return result;

    // REFERENCE: EnableRayJitter -> blue-noise jitter of the reflection normal.
    float3 jitterN = EFX_SSR_NormalizeJitterNormal(
        s.normal + float3((noise * 2.0 - 1.0) * (s.roughness * s.scatterScale * SSR_ADAPTIVE_JITTER_SCALE), 0.0),
        s.normal);
    float3 rayDir = reflect(-s.viewDir, jitterN);
    // A jittered direction that dips under the surface falls back to the
    // mirror direction.
    if (dot(rayDir, s.normal) < 0.0) rayDir = mirrorDir;

    // REFERENCE: r.origin += r.direction * (0.0005 + (depth * 0.02)).
    float3 origin = s.startPos + rayDir * (SSR_ADAPTIVE_ORIGIN_BIAS_BASE + s.centerDepth * SSR_ADAPTIVE_ORIGIN_BIAS_DEPTH);
    // REFERENCE: if (dot(viewDir, normal) > 0.9 || r.direction.z < 0.0) reject.
    // This projection's normal points toward the camera, which is exactly the
    // reference's convention, so the test ports verbatim.
    if (dot(s.viewDir, s.normal) > SSR_ADAPTIVE_HEAD_ON_LIMIT || rayDir.z < 0.0) return result;
    // The sky fallback tests the direction actually marched; a rejected ray
    // publishes none (the setup's mirror direction stands in for it).
    result.rayDir = rayDir;

    float3 endPos = origin + rayDir * maxDist;
    float2 startUV = EFX_SSR_ViewSpaceToUV(origin, s.tanV, s.tanH);
    float2 endUV = EFX_SSR_ViewSpaceToUV(endPos, s.tanV, s.tanH);
    float startK = 1.0 / max(abs(origin.z), 1e-10);
    float endK = 1.0 / max(abs(endPos.z), 1e-10);
    float2 deltaUV = endUV - startUV;
    float deltaK = endK - startK;
    float stepSize = 1.0 / float(max(s.maxSteps, 1));
    float2 stepUV = deltaUV * stepSize;
    float stepK = deltaK * stepSize;
    // REFERENCE: `if (dot(deltaUV, deltaUV) < 0.0001) return false;` - the
    // degenerate-ray guard, verbatim (deltaUV is [0,1]-normalized UV in both
    // shaders, so the threshold transfers unchanged: ||deltaUV|| < 0.01).
    if (dot(deltaUV, deltaUV) < SSR_ADAPTIVE_DEGENERATE_EPSILON) return result;

    // REFERENCE: RT_GetThickness -> thicknessThreshold * (1/max(NdotV,0.2)) * edgeMask.
    float NdotV = max(abs(dot(s.normal, s.viewDir)), SSR_ADAPTIVE_NDOTV_FLOOR);
    float baseThickness = (SSR_ADAPTIVE_THICKNESS_THRESHOLD / NdotV) * s.depthEdgeMask * s.thicknessScale;

    // REFERENCE: EnableRayJitter -> a per-pixel jitter of the march's start
    // phase (t0 = stepSize * ray_jitter). The port routes the shared Stride
    // Jitter control as its amplitude: 1 is the reference's ON default, 0 holds
    // the phase at the midpoint. Frame-stable (the shared phase only advances
    // while a history averages it), so there is no shimmer at any setting.
    float jitterAmp = clamp(EFX_SSR_StrideJitter, 0.0, 1.0);
    float t0 = stepSize * ((s.accumulating > 0.5) ? lerp(0.5, noise.x, jitterAmp) : 0.5);
    float2 currUV = startUV + deltaUV * t0;
    float currK = startK + deltaK * t0;
    float prevRayDepth = 1.0 / max(abs(currK - stepK), 1e-10);

    bool hitFound = false;
    float2 hitUV = 0.0.xx;
    int consecutiveMisses = 0;
    // REFERENCE: static const int MAX_MISSES = 4.
    [loop] for (int i = 0; i < s.maxSteps; i++)
    {
        if (any(currUV < 0.0) || any(currUV > 1.0)) break;
        float rayDepth = 1.0 / max(currK, 1e-10);
        // The march works in the isotropic space; the sample must be expressed in
        // it too before the two are subtracted (one conversion, here).
        float sceneDepth = EFX_SSR_DepthToSpace(EFX_SampleDepth(currUV), s.nearRatio, s.diffRatio);
        float depthDiff = rayDepth - sceneDepth;
        float rayStepSizeZ = abs(rayDepth - prevRayDepth);
        // REFERENCE: adaptiveThickness = max(thickness, rayStepSizeZ * 1.5) * (1 + rayDepth * 0.2).
        float adaptiveThickness = max(baseThickness, rayStepSizeZ * SSR_ADAPTIVE_STEP_THICKNESS_SCALE)
                                * (1.0 + rayDepth * SSR_ADAPTIVE_RAY_DEPTH_SCALE);

        if (depthDiff > 0.0 && depthDiff < adaptiveThickness)
        {
            consecutiveMisses = 0;
            // REFERENCE: 2-iteration UV-space bisection. The tested K is the
            // midpoint of the CURRENT bracket (the reference re-derives a fixed
            // K; the bracket form is the correct reconstruction of the same
            // search and is what its own comment describes).
            float2 loUV = currUV - stepUV;
            float2 hiUV = currUV;
            float kLo = currK - stepK;
            float kHi = currK;
            [unroll] for (int j = 0; j < 4; ++j)
            {
                if (j < s.binarySteps)
                {
                    float2 midUV = (loUV + hiUV) * 0.5;
                    float midK = (kLo + kHi) * 0.5;
                    float midRayDepth = 1.0 / max(abs(midK), 1e-10);
                    // The bracket test must compare like with like: midRayDepth is a
                    // space coordinate, the sample is a normalized depth.
                    float midSceneDepth = EFX_SSR_DepthToSpace(EFX_SampleDepth(midUV), s.nearRatio, s.diffRatio);
                    if (midRayDepth > midSceneDepth) { hiUV = midUV; kHi = midK; }
                    else                                     { loUV = midUV; kLo = midK; }
                }
            }
            hitUV = hiUV;
            hitFound = true;
            break;
        }
        if (depthDiff > adaptiveThickness)
        {
            consecutiveMisses++;
            if (consecutiveMisses >= SSR_ADAPTIVE_MAX_MISSES) break;
        }
        else consecutiveMisses = 0;
        prevRayDepth = rayDepth;
        currUV += stepUV;
        currK += stepK;
    }

    // REFERENCE: finalMask = reflectionAlpha * fresnelFade * orientationIntensity,
    // where fresnelFade = max(0, dot(-viewDir, rayDir))^2. The composite owns
    // Fresnel, so only the reference's own grazing term is folded here - and the
    // reference applies it to the validated hit only.
    float fresnelFadeNV = max(0.0, dot(-s.viewDir, rayDir));
    float fresnelFade = fresnelFadeNV * fresnelFadeNV;

    float3 spec = 0.0.xxx;
    float mask = 0.0;
    float hitDistance = 0.0;
    float2 resultUV = hitUV;
    if (hitFound)
    {
        float3 hitColor = EFX_SSR_FetchHitColor(hitUV, s.uv, s.pristineSource, s.normal);
        // REFERENCE: distFactor saturate(1 - length(hitPos - viewPos)/SSR_DIST_FADE)
        // with SSR_DIST_FADE = 10. The reference measures that length in its own
        // normalized-depth space, so the port uses the same space (no conversion).
        float3 hitPos = EFX_SSR_UVToViewSpace(hitUV, EFX_SampleDepth(hitUV), s.tanV, s.tanH, s.nearRatio, s.diffRatio);
        float distFactor = saturate(1.0 - length(hitPos - s.startPos) / SSR_ADAPTIVE_DIST_FADE);
        hitDistance = length(hitPos - s.startPos);
        // REFERENCE: depthFade = saturate((FadeDistance - depth)/FadeDistance)^2.
        float depthFade = saturate((SSR_ADAPTIVE_FADE_DISTANCE - s.centerDepth) / SSR_ADAPTIVE_FADE_DISTANCE);
        depthFade *= depthFade;
        float2 edgeDist = min(hitUV, 1.0 - hitUV);
        float screenFade = smoothstep(0.0, SSR_ADAPTIVE_EDGE_MASK_FLOOR, min(edgeDist.x, edgeDist.y));
        // REFERENCE: finalMask = reflectionAlpha * fresnelFade * orientationIntensity.
        // The reference's orientationIntensity is the Surface Target gate; here the
        // shared gate is folded into the published region (one place, one cost),
        // which scales this whole layer identically.
        mask = distFactor * depthFade * screenFade * fresnelFade;
        spec = hitColor;
    }
    result.radiance = spec;
    result.confidence = mask;
    result.hitUV = resultUV;
    result.normalizedDistance = hitDistance;
    result.metricDistance = EFX_SSR_NormalizedToMetricDepth(hitDistance);
    result.edgeAttenuation = saturate(mask);
    result.hit = hitFound ? 1.0 : 0.0;
    result.skyFallback = 0.0;
    result.miss = hitFound ? 0.0 : 1.0;
    EFX_SSR_TraceResultFinalize(result);
    return result;
}

// ===========================================================================
// Implementation 2 - Linear Trace SSR.
// Reference: the linear-trace reference's trace function. Constant linear march in the
// reference's own projection, positive-z guard, perspective-scaled step,
// first valid depth-band hit, first hit wins.
//   Documented acceptance-band rule: the acceptance band is floored by the stride's
//   own z travel. The reference's bare `DepthThickness * z` is thinner than its
//   own stride, so it steps clean over most crossings; every other reference
//   makes its band stride-consistent, and this restores that property without
//   changing the methodology (constant stride, first hit wins).
// ===========================================================================
EFX_SSR_TraceResult EFX_SSR_TraceLinear(EFX_SSR_TraceSetup s, float2 noise)
{
    EFX_SSR_TraceResult result = EFX_SSR_TraceResultEmpty();
    if (s.surfaceGate <= 0.0) return result; // Surface Target (folded into the region)
    // REFERENCE: reflectDir = reflect(normalize(viewPos), normal); if (z <= 0) return.
    float3 eyedir = -s.viewDir;
    float3 reflectDir = EFX_SSR_MirrorDir(s.viewDir, s.normal, s.roughness);
    if (reflectDir.z <= 0.0) return result;

    // The reference is mirror-only; Roughness applies the shared light jitter so
    // the control is functional here too (bounded so it cannot reverse the ray).
    if (s.roughness > 0.0)
    {
        float3 jitterN = EFX_SSR_NormalizeJitterNormal(
            s.normal + float3((noise * 2.0 - 1.0) * (s.roughness * s.scatterScale * SSR_LINEAR_JITTER_SCALE), 0.0),
            s.normal);
        float3 jitterDir = reflect(eyedir, jitterN);
        if (dot(jitterDir, s.normal) > 0.0 && jitterDir.z > 0.0) reflectDir = jitterDir;
    }

    // Scale the reference step by receiver depth, then apply Ray Length
    // once to the step size so the slider remains a linear reach control.
    float stepBase = SSR_RAY_LENGTH_NEUTRAL * s.rayLengthScale * (s.startPos.z * SSR_LINEAR_STEP_SCALE);
    if (stepBase <= SSR_EPSILON) return result;
    float3 rayPos = s.startPos;
    float3 prevPos = s.startPos;
    float3 hitColor = 0.0.xxx;
    float hitAlpha = 0.0;
    float2 hitUV = s.uv;
    float hitDistance = 0.0;
    // The stride's own z travel sets the reference band's minimum thickness.
    float strideZ = abs(stepBase * reflectDir.z);

    [loop] for (int i = 0; i < s.maxSteps; i++)
    {
        prevPos = rayPos;
        rayPos += reflectDir * stepBase;
        float2 sampleUV = EFX_SSR_ViewSpaceToUV(rayPos, s.tanV, s.tanH);
        // The projected ray is a straight line (reflectDir.z > 0 is guaranteed
        // upstream), so once it leaves the frame it can never re-enter or hit:
        // stop marching instead of paying the remaining iterations.
        if (all(sampleUV >= 0.0) && all(sampleUV <= 1.0))
        {
            float sampleDepthRaw = EFX_SampleDepth(sampleUV);
            if (sampleDepthRaw > SSR_LINEAR_DEPTH_MIN && sampleDepthRaw < SSR_LINEAR_DEPTH_MAX)
            {
                float sampleDepth = EFX_SSR_DepthToSpace(sampleDepthRaw, s.nearRatio, s.diffRatio);
                float diffFromBand = rayPos.z - sampleDepth;
                // REFERENCE: DepthThickness * rayPos.z, with the stride as its minimum.
                float thickness = max(SSR_LINEAR_DEPTH_THICKNESS * rayPos.z, strideZ * SSR_LINEAR_BAND_STRIDE_SCALE) * s.thicknessScale;
                if (diffFromBand > 0.0 && diffFromBand < thickness)
                {
                    hitUV = sampleUV;
                    // QUALITY REFINEMENT (surpass, Quality/Ultra tiers): bisect
                    // the crossing between the last in-front sample (prevPos)
                    // and the first behind-band sample, using the band test as
                    // the predicate. The constant stride, the band law and the
                    // first-hit semantics are untouched - this only locates the
                    // crossing between the two samples instead of quantizing it
                    // to a full stride.
                    [unroll] for (int j = 0; j < 4; ++j)
                    {
                        if (j < s.binarySteps)
                        {
                            float3 mid = (prevPos + rayPos) * 0.5;
                            float2 midUV = EFX_SSR_ViewSpaceToUV(mid, s.tanV, s.tanH);
                            float midDepth = EFX_SSR_DepthToSpace(EFX_SampleDepth(midUV), s.nearRatio, s.diffRatio);
                            if (mid.z - midDepth > 0.0)
                            {
                                rayPos = mid;   // still behind: keep bisecting toward prevPos
                                hitUV = midUV;
                            }
                            else prevPos = mid; // in front: advance the bracket
                        }
                    }
                    hitColor = EFX_SSR_FetchHitColor(hitUV, s.uv, s.pristineSource, s.normal);
                    // REFERENCE: hitColor.a = 1 - (i / 32) - the distance proxy.
                    // Normalized by the reference's fixed 32-step budget rather
                    // than the tier's step count, so the same hit fades the same
                    // at every tier and whenever the adaptive policy cuts the
                    // budget (the stride does not depend on the step count).
                    hitAlpha = saturate(1.0 - (float)i * (1.0 / 32.0));
                    hitDistance = length(rayPos - s.startPos);
                    break;
                }
            }
        } else break;
    }

    result.radiance = hitColor;
    result.confidence = hitAlpha;
    result.hitUV = hitUV;
    result.normalizedDistance = hitDistance;
    result.metricDistance = EFX_SSR_NormalizedToMetricDepth(hitDistance);
    result.edgeAttenuation = hitAlpha;
    result.hit = (hitAlpha > 0.0) ? 1.0 : 0.0;
    result.miss = (hitAlpha > 0.0) ? 0.0 : 1.0;
    EFX_SSR_TraceResultFinalize(result);
    return result;
}

// ===========================================================================
// Implementation 3 - Exponential Trace SSR.
// Reference: the exponential-stride reference's PS_SSR. Bayer-style phase, grazing-aware exponential
// stride, signed acceptance band, loop-reset refinement, last-valid-UV
// restoration, reference graze/distance fade.
//   Unit boundary: the reference's positions, steps and acceptance band are
//   metric. The port converts the step ONCE through
//   EFX_SSR_MetricToNormalizedDepth; the band is compared in normalized units
//   because both sides are normalized after that conversion.
// ===========================================================================
EFX_SSR_TraceResult EFX_SSR_TraceExponential(EFX_SSR_TraceSetup s, float2 noise)
{
    EFX_SSR_TraceResult result = EFX_SSR_TraceResultEmpty();
    if (s.surfaceGate <= 0.0) return result; // Surface Target (folded into the region)
    float rayInc = SSR_EXPONENTIAL_RAY_INC;
    float acceptRange = SSR_EXPONENTIAL_ACCEPT_RANGE;
    // REFERENCE: jitter amount = SSR_JITTER_AMOUNT (default 0.25, a fixed UI
    // uniform). The shared Roughness control raises it above the suite's own
    // default (compensated at the setup so the shipped state is exactly 0.25),
    // keeping the control functional for this core without shifting the
    // reference default.
    float jitterAmt = SSR_EXPONENTIAL_JITTER_BASE + s.roughness * SSR_EXPONENTIAL_JITTER_ROUGHNESS;
    // The shared temporal phase retains the reference's frame-stable per-pixel Bayer phase
    // (`jitter = bayer(vpos, 3) - 0.5`); the shared stratified phase replaces
    // the decorrelation source while the Bayer term keeps modulating the
    // stride. The fused term averages the two sources, keeping the reference's
    // exact +/-0.5 amplitude.
    float bayer = EFX_SSR_Bayer4x4(s.pixel) - 0.5;
    float phase = noise.x - 0.5;
    float stridePhase = 0.5 * (bayer + phase);

    float3 eyedir = -s.viewDir;
    float3 mirrorDir = EFX_SSR_MirrorDir(s.viewDir, s.normal, s.roughness);
    if (dot(mirrorDir, mirrorDir) < SSR_MIRROR_VALID_EPSILON) return result;
    // The shared Roughness also scatters the march direction (the Linear
    // core's bounded normal jitter, decorrelated from the stride phase); the
    // Exponential default is the compensated pure mirror, so 0 keeps it.
    if (s.roughness > 0.0)
    {
        float2 dirNoise = EFX_RT_SampleXi(noise.y, 3);
        float3 jitterN = EFX_SSR_NormalizeJitterNormal(
            s.normal + float3((dirNoise * 2.0 - 1.0) * (s.roughness * s.scatterScale * SSR_LINEAR_JITTER_SCALE), 0.0),
            s.normal);
        float3 jitterDir = reflect(eyedir, jitterN);
        if (dot(jitterDir, s.normal) > 0.0 && jitterDir.z > 0.0) mirrorDir = jitterDir;
    }

    // REFERENCE: rcp(1e-3 + saturate(1 - dot(ray.dir, scene.eyedir))).
    float grazing = 1.0 / (SSR_EXPONENTIAL_GRAZING_FLOOR + saturate(1.0 - dot(mirrorDir, eyedir)));
    // REFERENCE: ray.step = (0.2 + 0.05*jitter*JITTER_AMOUNT) * sqrt(depth) * grazing.
    // scene.depth is the normalized depth; the step lands in metric units in the
    // reference (it is added to metric positions), so it is converted once here.
    float metricStep = (SSR_EXPONENTIAL_STEP_BASE + SSR_EXPONENTIAL_STEP_JITTER * stridePhase * jitterAmt)
                     * sqrt(max(s.centerDepth, 0.0)) * grazing;
    metricStep *= s.rayLengthScale;
    float step = max(EFX_SSR_MetricToNormalizedDepth(metricStep), SSR_EXPONENTIAL_STEP_FLOOR);
    float3 rayPos = s.startPos + mirrorDir * step;

    bool hit = false;
    float2 hitUV = s.uv;
    float2 lastTraceUV = s.uv;
    int numRefines = s.binarySteps;
    int k = 0;

    [loop] for (int j = 0; j < s.maxSteps; j++)
    {
        float2 traceUV = EFX_SSR_ViewSpaceToUV(rayPos, s.tanV, s.tanH);
        if (EFX_SSR_IsOOB(traceUV)) break;
        // Only in-bounds positions may seed the refinement fallback (a clamped
        // border texel would bleed the screen edge into the reflection).
        lastTraceUV = traceUV;
        float sceneZ = EFX_SampleDepth(traceUV);
        float3 scenePos = EFX_SSR_UVToViewSpace(traceUV, sceneZ, s.tanV, s.tanH, s.nearRatio, s.diffRatio);
        float errorZ = scenePos.z - rayPos.z;

        // REFERENCE: error.z < 0 && error.z > -SSR_ACCEPT_RANGE * ray.step.
        if (errorZ < 0.0 && errorZ > -acceptRange * step * s.thicknessScale)
        {
            if (k < numRefines)
            {
                // REFERENCE resets its loop counter (`j = 0`) so the refinement
                // schedule always has the full step budget; the for-loop's
                // post-increment makes j = -1 the equivalent reset.
                j = -1;
                step /= rayInc;
                rayPos -= mirrorDir * step;
                step *= rayInc / float(max(s.maxSteps, 1));
                k++;
            }
            else
            {
                hit = true;
                hitUV = traceUV;
                break;
            }
        }
        rayPos += mirrorDir * step;
        step *= rayInc;
    }
    // REFERENCE: trace.hit = (k != 0) - a refinement implies an initial
    // intersection, and the sample position is the last traced one.
    if (k > 0) hitUV = lastTraceUV;
    hit = hit || (k > 0);

    float3 spec = 0.0.xxx;
    float mask = 0.0;
    float normalizedDistance = 0.0;
    if (hit)
    {
        float3 hitColor = EFX_SSR_FetchHitColor(hitUV, s.uv, s.pristineSource, s.normal);
        // REFERENCE: fade = saturate(dot(scene.eyedir, ray.dir)) *
        //                    saturate(1 - dot(-scene.eyedir, scene.normal)).
        // Normal convention: the reference's
        // reconstructed normals point TOWARD the camera - the same physical
        // convention as this file's (its cross(Δy, Δx) in a y-down chart, and
        // its Schlick term only functions with NdotV >= 0) - so NO sign flip
        // applies: the faithful translation of dot(-eyedir, normal) is
        // dot(viewDir, normal) = NdotV, and the factor is the reference's own
        // graze fade 1 - NdotV (0 on head-on receivers, 1 at grazing - exactly
        // where SSR is visible). The alternative `1 + NdotV` form is
        // 1 on every front-facing receiver, which deleted the reference's
        // graze fade and over-brightened head-on receivers by up to ~7.5x.
        float fade = saturate(dot(eyedir, mirrorDir)) * saturate(1.0 - dot(s.viewDir, s.normal));
        // REFERENCE applies Schlick inside the trace; the shared composite owns
        // Fresnel, so the trace contributes the reference's graze/distance term
        // only (mathematically identical placement, one application).
        mask = fade;
        spec = hitColor;
        normalizedDistance = length(rayPos - s.startPos);
    }
    result.radiance = spec;
    result.confidence = mask;
    result.hitUV = hitUV;
    result.normalizedDistance = normalizedDistance;
    result.metricDistance = EFX_SSR_NormalizedToMetricDepth(normalizedDistance);
    result.edgeAttenuation = mask;
    result.hit = hit ? 1.0 : 0.0;
    result.miss = hit ? 0.0 : 1.0;
    EFX_SSR_TraceResultFinalize(result);
    return result;
}

// ===========================================================================
// Implementation 4 - Glossy Blend SSR.
// Reference: the glossy-blend reference's RayMarch + DoRayMarch.
//   rdir = lerp(mirror, uniform hemisphere dir,
//               pow(1 - (0.5*cos(raybias*PI) + 0.5), rsqrt(InvTonemapper(roughness))));
//   exponential stride from `(1 + noise*STEPNOISE) * position.z * 0.01`,
//   hit band `Check < bias && Check > -RAYDEPTH * max(steplength, 1)`.
//   The hemisphere draw uses three decorrelated random channels. The
//   interpolated direction remains unnormalized, preserving the reference's
//   shortened mid-blend strides.
//   Unit boundary: position.z / steplength / the one-metre floor are metric in
//   the reference; every term is converted once through the named helpers.
// ===========================================================================
EFX_SSR_TraceResult EFX_SSR_TraceGlossyBlend(EFX_SSR_TraceSetup s, float4 noise)
{
    EFX_SSR_TraceResult result = EFX_SSR_TraceResultEmpty();
    if (s.surfaceGate <= 0.0) return result; // Surface Target (folded into the region)
    float3 eyedir = -s.viewDir;
    float3 mirrorDir = EFX_SSR_MirrorDir(s.viewDir, s.normal, s.roughness);
    if (dot(mirrorDir, mirrorDir) < SSR_MIRROR_VALID_EPSILON) return result;

    // REFERENCE: raydirR = normalize(noise*2 - 1); if (dot(raydirR, Normal) > 0) raydirR *= -1.
    // THREE decorrelated channels (the reference draws a float3; the stride
    // phase below draws from a fourth, independent channel exactly as the
    // reference feeds its march IGNoise separately from the direction noise).
    // The reference's normal points away from the camera and the draw is
    // rejected when it points into the surface's far hemisphere; with this
    // file's camera-facing normal the same rule is `dot(raydirR, normal) < 0`.
    float3 drawVec = noise.xyz * 2.0 - 1.0;
    float drawLen = dot(drawVec, drawVec);
    float3 randomDir = (drawLen > 0.0) ? drawVec * rsqrt(drawLen) : float3(0.0, 0.0, 1.0);
    if (dot(randomDir, s.normal) < 0.0) randomDir = -randomDir;

    // REFERENCE: raybias = dot(raydirG, raydirR);
    //            weight = pow(1 - (0.5*cos(raybias*PI) + 0.5), rsqrt(InvTonemapper(roughness))).
    // Lobe Roughness override (consistent alpha = roughness^2 semantics across
    // the implementations). At 0 (the default) it drives the lobe shape
    // through the reference's InvTonemapper formulation
    // (bit-identical); above 0, this control overrides the lobe shape for the
    // Glossy Blend only - other implementations are unaffected.
    float lobeRoughness = (EFX_SSR_LobeRoughness > 0.0) ? EFX_SSR_LobeRoughness : s.roughness;
    float raybias = dot(mirrorDir, randomDir);
    float invTonemapper = lobeRoughness / max(SSR_GLOSSY_INV_TONEMAPPER_FLOOR - lobeRoughness, SSR_GLOSSY_INV_TONEMAPPER_DENOM_FLOOR);
    float exponent = rsqrt(max(invTonemapper, SSR_GLOSSY_EXPONENT_FLOOR));
    float blendWeight = (lobeRoughness > 0.0)
        ? pow(saturate(1.0 - (0.5 * cos(raybias * SSR_PI) + 0.5)), exponent)
        : 0.0;
    // REFERENCE: raydir = lerp(raydirG, raydirR, weight) - NOT renormalized
    // (the shortened mid-blend direction is part of the methodology: it takes
    // proportionally shorter strides, concentrating rough-lobe samples near
    // the origin exactly as the reference's march does).
    float3 rayDir = lerp(mirrorDir, randomDir, saturate(blendWeight));
    result.rayDir = rayDir;

    // REFERENCE: bias = -position.z * rcp(FAR_PLANE) - a normalized-depth form,
    // compared against a METRIC Check. Converting the whole band to normalized
    // units (bias and floor alike) preserves the same physical window. The
    // The reach scale multiplies the STRIDE only; scaling the
    // acceptance bias would silently couple the hit band to Ray Length.
    float oneMeter = EFX_SSR_OneMeterNormalized();
    float bias = -s.startPos.z * oneMeter;
    // REFERENCE: steplength = (1 + noise*STEPNOISE) * position.z * 0.01 (metric),
    // drawn from the INDEPENDENT stride channel (the reference's IGNoise).
    const float strideJitterAmp = clamp(EFX_SSR_StrideJitter, 0.0, 1.0);
    float metricStep = (1.0 + noise.w * SSR_GLOSSY_STEP_NOISE * strideJitterAmp) * EFX_SSR_NormalizedToMetricDepth(s.startPos.z) * SSR_GLOSSY_STEP_SCALE;
    float steplength = max(EFX_SSR_MetricToNormalizedDepth(metricStep) * s.rayLengthScale, 1.0e-8);
    // Quality-scaled stride growth (the glossy-blend lineage's own RayIncPreset
    // {2.0, 1.14, 1.045, 1.02}: the stride growth DECREASES at higher quality
    // tiers because the step count rises (17/65/161/321) and tighter growth
    // concentrates those samples near the origin where SSR detail matters most.
    // Resolved from the QUALITY TIER (setup.rayInc, frozen before any adaptive
    // budget reduction) - re-deriving it from a runtime-reduced step count let
    // the frame-time guard silently flip a 161-step Quality tier to the 65-step
    // tier's aggressive 1.14 growth.
    float rayInc = s.rayInc;
    float3 rayPos = s.startPos + rayDir * steplength;

    bool hit = false;
    float2 hitUV = s.uv;
    float traveled = 0.0;

    [loop] for (int i = 0; i < s.maxSteps; i++)
    {
        float2 traceUV = EFX_SSR_ViewSpaceToUV(rayPos, s.tanV, s.tanH);
        if (EFX_SSR_IsOOB(traceUV)) break;
        float sceneZ = EFX_SSR_DepthToSpace(EFX_SampleDepth(traceUV), s.nearRatio, s.diffRatio);
        float check = sceneZ - rayPos.z;
        // REFERENCE: check < bias && check > -RAYDEPTH * max(steplength, 1).
        if (check < bias && check > -SSR_GLOSSY_RAY_DEPTH * max(steplength, oneMeter) * s.thicknessScale)
        {
            hit = true;
            hitUV = traceUV;
            traveled = length(rayPos - s.startPos);
            break;
        }
        rayPos += rayDir * steplength;
        steplength *= rayInc;
    }

    float3 spec = 0.0.xxx;
    float mask = 0.0;
    if (hit)
    {
        float3 hitColor = EFX_SSR_FetchHitColor(hitUV, s.uv, s.pristineSource, s.normal);
        // REFERENCE: FinalColor.a = a * FadeFac with
        // FadeFac = 1 - pow(depth, InvTonemapper(depthfade)). The composite owns
        // the shared depth fade, so the trace reports the hit itself; keeping the
        // reference form here would apply the fade twice.
        mask = 1.0;
        spec = hitColor;
    }
    result.radiance = spec;
    result.confidence = mask;
    result.hitUV = hitUV;
    result.normalizedDistance = traveled;
    result.metricDistance = EFX_SSR_NormalizedToMetricDepth(traveled);
    result.edgeAttenuation = mask;
    result.hit = hit ? 1.0 : 0.0;
    result.miss = hit ? 0.0 : 1.0;
    EFX_SSR_TraceResultFinalize(result);
    return result;
}

// ===========================================================================
// Implementation 5 - Hi-Z Conservative SSR.
// Reference: the conservative-DDA reference's traceSSR (the direct-depth
// conservative DDA - no pyramid, no AO dependency), implemented
// inside the reference's own pixel-scaled world (EFX_SSR_UVToPixelView /
// EFX_SSR_PixelViewToScreen: y-down, z in far-plane units, FOV-corrected so
// the space is exact metric view space). The march direction
// imported from the canonical space with only its y flipped - dropping the
// Jacobian's ~1000x lateral scale - and kept z normalized, degenerating every
// z-calibrated constant; together those two defects collapsed every ray's
// projection toward the screen centre and admitted false hits through windows
// that always passed, which is why the reflections appeared in unnatural
// positions. The rewrite keeps ONE space end to end: positions, normals, the
// mirror direction, the DDA and the hit test all live in the pixel-view.
//
// The reference's per-pixel surface data (its RTF prepass) is reproduced as
// the technique's first pass: a frame-stable thickness-continuity walk plus a
// color-gradient roughness estimate, published through EFX_SSR_RTF (RG8). The
// march consumes it through getDRTF's exact window law
//   drtf.z = (0.01 + thickness) * depth * 320 * (0.25 + depth)
// (kept verbatim in the reference's own mixed units - normalized depth in,
// far-plane z units out, calibrated for the reference's FAR ~ 1000).
// ===========================================================================

// ---------------------------------------------------------------------------
// The RTF prepass (the reference's PS_RTFS: roughnessPass + thicknessPass).
// The reference walks a per-frame RANDOM direction and temporally smooths the
// result; the port's walk direction is FRAME-STABLE (a per-pixel hash), so the
// thickness field itself is temporally stable and no smoothing pass is needed
// - a documented improvement, not a loss. Runs as the technique's first pass
// and early-outs to zero for every other implementation (one uniform branch;
// the debug view keeps it alive at Strength 0 exactly as the estimator).
// ---------------------------------------------------------------------------
void EFX_SSR_RTFPS(float4 pos : SV_Position, float2 uv : TEXCOORD,
                   out float4 rtfOut : SV_Target0, out float hizOut : SV_Target1)
{
    // Framework-resolved debug routing (the shared pattern): the prepass stays
    // alive at Strength 0 while the effect's diagnostic view needs it.
    float4 EFX_FW0 = EFX_Kernel_Texel(0);
    float4 EFX_FW2 = EFX_Kernel_Texel(2);
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_SSR_FrameCount);
    const int debugMode = EFX_SSR_DebugMode(EFX_FWActive, EFX_FW2);
    if (EFX_SSR_Implementation != 5) { rtfOut = 0.0.xxxx; hizOut = 1.0; return; }
    if ((EFX_SSR_Strength <= 0.0 || EFX_SSR_Intensity <= 0.0) && debugMode != 6) { rtfOut = 0.0.xxxx; hizOut = 1.0; return; }
    float depth = EFX_SampleDepth(uv);
    // Down-bias the R16F minimum to prevent round-up from invalidating rejection.
    // Candidate hits are revalidated against original full-resolution depth.
    hizOut = max(depth - SSR_CONSERVATIVE_HIZ_DEPTH_BIAS, 0.0);
    // Sky carries no thickness information: treat it as a continuous surface
    // with zero roughness (the reference returns 1000 for its window).
    if (depth >= SSR_CONSERVATIVE_SKY_DEPTH)
    {
        hizOut = 1.0; // sky is not an occluding depth sample
        rtfOut = float4(1.0, 0.0, 0.0, 0.0);
        return;
    }
    // REFERENCE (thicknessPass): walk up to 4 pixels along a hashed direction,
    // both ways, counting how far the surface stays continuous (per-step depth
    // rise <= refDepth * 0.015); the result is normalized to [0,1].
    float phase = EFX_RT_JitterFromSelection(pos.xy, false, EFX_SSR_JitterPattern);
    float2 orientVec = EFX_RT_SampleXi(phase, 3) - 0.5;
    float2 orientation = orientVec * rsqrt(max(dot(orientVec, orientVec), EFX_EPSILON));
    float2 thickness = 0.0;
    float previousXdepth = depth;
    float previousYdepth = depth;
    float depthLimit = depth * SSR_CONSERVATIVE_THICKNESS_CONTINUITY;
    bool validPos = true;
    bool validNeg = true;
    [loop] for (int d = 1; d <= SSR_CONSERVATIVE_THICKNESS_RADIUS; d++)
    {
        float2 stepUV = orientation * ReShade::PixelSize * float(d);
        if (validPos)
        {
            float2 c = uv + stepUV;
            float dd = (all(c >= 0.0) && all(c <= 1.0)) ? EFX_SampleDepth(c) : depth;
            if (dd - previousXdepth <= depthLimit) { thickness.x = float(d); previousXdepth = dd; }
            else validPos = false;
        }
        if (validNeg)
        {
            float2 c = uv - stepUV;
            float dd = (all(c >= 0.0) && all(c <= 1.0)) ? EFX_SampleDepth(c) : depth;
            if (dd - previousYdepth <= depthLimit) { thickness.y = float(d); previousYdepth = dd; }
            else validNeg = false;
        }
    }
    thickness /= float(SSR_CONSERVATIVE_THICKNESS_RADIUS);
    float thicknessOut = (thickness.x + thickness.y) * 0.5;
    // REFERENCE (roughnessPass, distilled): a color-gradient roughness - the
    // luma contrast over a 2-pixel cross, the quantity the reference's walk
    // measures - scaled so visibly textured surfaces land above the 0.1
    // promotion threshold and smooth surfaces below it.
    float2 px = ReShade::PixelSize * 2.0;
    float lC = EFX_Luma(EFX_SampleColor(uv).rgb);
    float lR = EFX_Luma(EFX_SampleColor(uv + float2(px.x, 0.0)).rgb);
    float lU = EFX_Luma(EFX_SampleColor(uv - float2(0.0, px.y)).rgb);
    float roughnessOut = saturate((abs(lR - lC) + abs(lU - lC)) * SSR_CONSERVATIVE_ROUGHNESS_CONTRAST);
    rtfOut = float4(thicknessOut, roughnessOut, 0.0, 0.0);
}

// Five min-reduction passes complete the per-effect hierarchy. Inactive
// configurations write the far-plane sentinel, never stale pooled contents.
bool EFX_SSR_HiZBuildActive()
{
    bool active = false;
    if (EFX_SSR_Implementation == 5)
    {
        if (EFX_SSR_Strength > 0.0 && EFX_SSR_Intensity > 0.0)
            active = true;
        else
        {
            float4 fw0 = EFX_Kernel_Texel(0);
            float4 fw2 = EFX_Kernel_Texel(2);
            bool fwActive = EFX_Kernel_FrameworkActive(fw0, EFX_SSR_FrameCount);
            active = EFX_SSR_DebugMode(fwActive, fw2) == 6;
        }
    }
    return active;
}
float EFX_SSR_ReduceHiZ(float2 uv, sampler2D previousMip, int previousLevel)
{
    float result = 1.0;
    if (EFX_SSR_HiZBuildActive())
    {
        float2 previousTexel = ReShade::PixelSize * pow(2.0, (float)previousLevel);
        float2 offset = previousTexel * 0.25;
        float d0 = tex2Dlod(previousMip, float4(uv + float2(-offset.x, -offset.y), 0.0, 0.0)).r;
        float d1 = tex2Dlod(previousMip, float4(uv + float2( offset.x, -offset.y), 0.0, 0.0)).r;
        float d2 = tex2Dlod(previousMip, float4(uv + float2(-offset.x,  offset.y), 0.0, 0.0)).r;
        float d3 = tex2Dlod(previousMip, float4(uv + float2( offset.x,  offset.y), 0.0, 0.0)).r;
        result = min(min(d0, d1), min(d2, d3));
    }
    return result;
}
float EFX_SSR_ReduceHiZMip1PS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target { return EFX_SSR_ReduceHiZ(uv, EFX_SSR_HiZMip0Point, 0); }
float EFX_SSR_ReduceHiZMip2PS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target { return EFX_SSR_ReduceHiZ(uv, EFX_SSR_HiZMip1Point, 1); }
float EFX_SSR_ReduceHiZMip3PS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target { return EFX_SSR_ReduceHiZ(uv, EFX_SSR_HiZMip2Point, 2); }
float EFX_SSR_ReduceHiZMip4PS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target { return EFX_SSR_ReduceHiZ(uv, EFX_SSR_HiZMip3Point, 3); }
float EFX_SSR_ReduceHiZMip5PS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target { return EFX_SSR_ReduceHiZ(uv, EFX_SSR_HiZMip4Point, 4); }

// Exact projective distance to the next boundary of the selected 2^mip cell.
// The rational projection is solved analytically so a depth leap cannot jump
// across an untested screen-space tile.
float EFX_SSR_HiZCellExitDistance(float3 position, float3 direction, float correction, int mip,
                                      out bool stationary, out float pixelSpeed)
{
    float exitResult = SSR_CONSERVATIVE_LIFT_STEP;
    stationary = false;
    pixelSpeed = 0.0;

    float3 screen = EFX_SSR_PixelViewToScreen(position, correction);
    float2 dimensions = float2((float)BUFFER_WIDTH, (float)BUFFER_HEIGHT);
    float2 pixel = screen.xy * dimensions;
    float cellSize = exp2((float)mip);
    float2 cellOrigin = floor(pixel / cellSize) * cellSize;
    float invZ2 = rcp(max(position.z * position.z, 1.0e-8));
    float2 pixelVelocity = float2(
        (direction.x * position.z - position.x * direction.z) * RESHADE_DEPTH_LINEARIZATION_FAR_PLANE / correction,
        (direction.y * position.z - position.y * direction.z) * RESHADE_DEPTH_LINEARIZATION_FAR_PLANE / correction) * invZ2;
    float2 boundary = cellOrigin;
    boundary.x += (pixelVelocity.x > 0.0) ? cellSize : 0.0;
    boundary.y += (pixelVelocity.y > 0.0) ? cellSize : 0.0;
    if (pixelVelocity.x < 0.0 && abs(pixel.x - cellOrigin.x) < 1.0e-3) boundary.x -= cellSize;
    if (pixelVelocity.y < 0.0 && abs(pixel.y - cellOrigin.y) < 1.0e-3) boundary.y -= cellSize;

    float tX = 1.0e20;
    float tY = 1.0e20;
    if (abs(pixelVelocity.x) > 1.0e-5)
    {
        float kX = (boundary.x - dimensions.x * 0.5) * correction / RESHADE_DEPTH_LINEARIZATION_FAR_PLANE;
        float denominatorX = direction.x - kX * direction.z;
        if (abs(denominatorX) > 1.0e-7)
        {
            float candidateX = (kX * position.z - position.x) / denominatorX;
            if (candidateX > 1.0e-7) tX = candidateX;
        }
    }
    if (abs(pixelVelocity.y) > 1.0e-5)
    {
        float kY = (boundary.y - dimensions.y * 0.5) * correction / RESHADE_DEPTH_LINEARIZATION_FAR_PLANE;
        float denominatorY = direction.y - kY * direction.z;
        if (abs(denominatorY) > 1.0e-7)
        {
            float candidateY = (kY * position.z - position.y) / denominatorY;
            if (candidateY > 1.0e-7) tY = candidateY;
        }
    }
    pixelSpeed = max(abs(pixelVelocity.x), abs(pixelVelocity.y));
    stationary = pixelSpeed <= 1.0e-5;
    if (!stationary)
    {
        float exitDistance = min(tX, tY);
        if (exitDistance >= 1.0e19)
            stationary = true;
        else
            exitResult = max(exitDistance, SSR_CONSERVATIVE_HIZ_MIN_ADVANCE);
    }
    return exitResult;
}

// Static sampler chain avoids dynamic sampler indexing on SM3-class targets.
float EFX_SSR_HiZDepth(float2 uv, int mip)
{
    return (mip >= 5) ? tex2Dlod(EFX_SSR_HiZMip5Point, float4(uv, 0.0, 0.0)).r
        : (mip >= 4) ? tex2Dlod(EFX_SSR_HiZMip4Point, float4(uv, 0.0, 0.0)).r
        : (mip >= 3) ? tex2Dlod(EFX_SSR_HiZMip3Point, float4(uv, 0.0, 0.0)).r
        : (mip >= 2) ? tex2Dlod(EFX_SSR_HiZMip2Point, float4(uv, 0.0, 0.0)).r
        : (mip >= 1) ? tex2Dlod(EFX_SSR_HiZMip1Point, float4(uv, 0.0, 0.0)).r
        : tex2Dlod(EFX_SSR_HiZMip0Point, float4(uv, 0.0, 0.0)).r;
}

// ---------------------------------------------------------------------------
// The reference's getDRTF at a trace position: the (roughness-inflated) depth,
// the RTF roughness, and the thickness window. The shared Thickness Scale
// multiplies the window (1.0 = the reference value).
// ---------------------------------------------------------------------------
void EFX_SSR_ConservativeDRTF(float2 uv, float thicknessScale, out float depth, out float roughness, out float window, out float rawDepth)
{
    depth = EFX_SampleDepth(uv);
    rawDepth = depth; // the pre-inflation linearized depth (the bounce-hit normal reuses it instead of re-fetching the texel)
    float2 rtf = tex2Dlod(EFX_SSR_RTFPoint, float4(EFX_ClampUV(uv), 0.0, 0.0)).xy;
    roughness = rtf.y;
    // REFERENCE: drtf.x += drtf.x * drtf.y * fNormalRoughness * 0.05.
    depth += depth * roughness * SSR_CONSERVATIVE_ROUGHNESS_INFLATE;
    // REFERENCE: drtf.z = (0.01 + thickness) * drtf.x * 320 * (0.25 + drtf.x).
    window = (SSR_CONSERVATIVE_THICKNESS_BASE + rtf.x) * depth
           * SSR_CONSERVATIVE_THICKNESS_SCALE
           * (SSR_CONSERVATIVE_THICKNESS_DEPTH_BIAS + depth) * thicknessScale;
}

// ---------------------------------------------------------------------------
// The reference's hit(): the thin-surface pre-gate, then the three windows -
// first-behind distance, behind-depth, and the x320 thickness window - all in
// the pixel-view's far-plane z units.
// ---------------------------------------------------------------------------
bool EFX_SSR_ConservativeHit(float3 currentWp, float3 screenWp, float depth, float window, float3 behindWp)
{
    // Thin-geometry rejection remains the first gate; all accepted cases are
    // accumulated into a single result instead of returning from nested tests.
    bool hit = false;
    if (window >= depth * 100.0 * SSR_CONSERVATIVE_AVOID_THIN
        && currentWp.z >= screenWp.z)
    {
        hit = currentWp.z <= behindWp.z
            + distance(screenWp, behindWp) * SSR_CONSERVATIVE_BEHIND_DISTANCE_SCALE;
        if (!hit)
            hit = currentWp.z <= screenWp.z
                + SSR_CONSERVATIVE_BEHIND_WINDOW_SCALE * abs(behindWp.z - screenWp.z);
        if (!hit)
            hit = currentWp.z <= screenWp.z
                + window * saturate(depth * SSR_CONSERVATIVE_THICKNESS_DEPTH_WEIGHT);
    }
    return hit;
}

EFX_SSR_TraceResult EFX_SSR_TraceHiZConservative(EFX_SSR_TraceSetup s, float2 noise)
{
    EFX_SSR_TraceResult result = EFX_SSR_TraceResultEmpty();
    if (s.surfaceGate <= 0.0) return result; // Surface Target (folded into the region)

    // ---- The reference's own world, end to end ------------------------------
    float correction = EFX_SSR_PixelViewCorrection(s.tanV);
    float3 refWp = EFX_SSR_UVToPixelView(s.uv, s.centerDepth, correction);
    float3 N = EFX_SSR_PixelViewNormalD(s.uv, correction, s.centerDepth);
    // REFERENCE: lightVector = normalize(reflect(targetWp, targetNormal)) - the
    // camera->receiver POSITION vector mirrored about the pixel-view normal.
    // Building the direction HERE (not importing it from the canonical space)
    // is the core of the coordinate conversion: the two spaces share metric x/z but differ in
    // their y orientation or their lateral scale, so a bare y-flip without
    // the lateral scale correction collapses every reflection toward the
    // screen centre.
    // The pixel-view reflection vector carries the same off-specular bias
    // as the scene-view cores (refWp is the pixel-view eye direction).
    float3 rayVec = EFX_SSR_MirrorDir(-EFX_SafeNormalize(refWp), N, s.roughness) * length(refWp);
    float rayLen2 = dot(rayVec, rayVec);
    if (rayLen2 < SSR_MIRROR_VALID_EPSILON) return result;
    float3 rayDir = rayVec * rsqrt(rayLen2);
    // The shared sky fallback consumes result.rayDir in the canonical view
    // space (y up, unit depth); the pixel-view march direction is y-down and
    // far-plane scaled, so publish the canonical mirror direction instead.
    result.rayDir = reflect(-s.viewDir, s.normal);

    // The reference is a mirror tracer; Roughness adds the suite's bounded
    // lobe jitter (documented extension - the reference blurs rough
    // reflections through its merging coefficients, not its ray directions).
    // Compensated at the setup: the shipped default is the pure mirror.
    if (s.roughness > 0.0)
    {
        float3 jitterN = EFX_SSR_NormalizeJitterNormal(
            N + float3((noise * 2.0 - 1.0) * (s.roughness * s.scatterScale * SSR_CONSERVATIVE_JITTER_SCALE), 0.0),
            N);
        float3 jitterVec = reflect(refWp, jitterN);
        if (dot(jitterVec, N) > 0.0 && jitterVec.z > 0.0) rayDir = normalize(jitterVec);
    }

    // ---- First sample and the bounce ---------------------------------------
    // REFERENCE: incrementVector = normalize(dir) * 0.1; currentWp += increment.
    float3 incrementVector = rayDir * SSR_CONSERVATIVE_LIFT_STEP;
    float3 currentPos = refWp + incrementVector;
    float3 screen = EFX_SSR_PixelViewToScreen(currentPos, correction);
    float firstDepth, firstRough, firstWindow, firstDepthRaw;
    EFX_SSR_ConservativeDRTF(screen.xy, s.thicknessScale, firstDepth, firstRough, firstWindow, firstDepthRaw);
    float3 screenWp = EFX_SSR_UVToPixelView(screen.xy, firstDepth, correction);
    // REFERENCE: hit(currentWp, screenWp, drtf, 0) - all three windows with the
    // ORIGIN as the behind anchor (window 1 degenerates to 2*|screenWp|), and
    // the bounce is UNCONDITIONAL on a pass - no normal comparison. It exists
    // to separate the ray from the receiver's own coplanar shell or adjacent
    // geometry before the march starts.
    if (EFX_SSR_ConservativeHit(currentPos, screenWp, firstDepth, firstWindow, 0.0.xxx))
    {
        float3 hitN = EFX_SSR_PixelViewNormalD(screen.xy, correction, firstDepthRaw);
        rayDir = reflect(rayDir, hitN);
    }

    // ---- The march (the reference's traceSSR, RT Precision >= 2 DDA) --------
    float3 refVector = rayDir;
    incrementVector = refVector * SSR_CONSERVATIVE_LIFT_STEP;
    int stepBehind = 0;
    bool behind = false;
    float3 behindWp = 0.0.xxx;
    float3 beforeBehind = 0.0.xxx;
    float3 previousWp = refWp;
    // REFERENCE: maxDist = sqrt(W^2 + H^2) - the screen diagonal in the
    // pixel-view's own units; the shared Ray Length scales it .
    float maxDist = sqrt((float)BUFFER_WIDTH * (float)BUFFER_WIDTH +
                         (float)BUFFER_HEIGHT * (float)BUFFER_HEIGHT) * s.rayLengthScale;
    // Ray Length also scales the DDA step budget (1x keeps the quality-tier
    // count; the screen exit still binds every ray before the budget at 1x).
    int maxSteps = max(8, (int)round((float)s.maxSteps * s.rayLengthScale));
    // Derive the loop bound from the selected ray budget instead of exposing
    // the compiler to a fixed 1024-iteration loop. The cap and the step guard
    // preserve the previous maximum traversal budget for every quality tier.
    int maxIterations = min(maxSteps * SSR_CONSERVATIVE_STEP_BUDGET_MULTIPLIER + 1,
                            SSR_CONSERVATIVE_LOOP_GUARD);
    float dist = 0.0;
    int step = -1;
    bool hitFound = false;
    float2 hitUV = s.uv;
    float3 hitWp = 0.0.xxx;

    int guard = 0;
    [loop] while (guard < maxIterations)
    {
        // Explicit while avoids the FXC/ReShade for-loop lowering path while
        // preserving the original bounded iteration count.
        guard++;
        if (step >= maxSteps * SSR_CONSERVATIVE_STEP_BUDGET_MULTIPLIER || dist >= maxDist) break;
        step++;
        if (step > maxSteps) incrementVector *= SSR_CONSERVATIVE_STEP_GROWTH;

        dist += length(incrementVector);
        currentPos += incrementVector;
        screen = EFX_SSR_PixelViewToScreen(currentPos, correction);
        // REFERENCE inScreen(float3): the uv bounds AND the z bounds (a point
        // behind the camera or beyond the far plane ends the march).
        if (screen.x < 0.0 || screen.x > 1.0 || screen.y < 0.0 || screen.y > 1.0 ||
            screen.z < 0.0 || screen.z > 1.0) break;

        float sceneDepth = 0.0;
        float sceneRough = 0.0;
        float sceneWindow = 0.0;
        bool skippedByHiZ = false;
        bool terminateByHiZ = false;

        // Coarse-to-fine min-depth traversal. A ray in front of a tile's
        // minimum depth cannot intersect geometry in that tile. Advance only
        // to the exact projective cell boundary (or the first possible depth
        // crossing), then test candidate cells at finer levels.
        // Keep the six-level hierarchy as flow control. Unrolling this
        // texture-heavy scan inside the ray loop multiplies the generated
        // instruction body and can make FXC fail its loop-expansion limit.
        int mip = 5;
        [loop] while (mip >= 0)
        {
            float minimumDepth = EFX_SSR_HiZDepth(screen.xy, mip);
            if (screen.z < minimumDepth)
            {
                bool stationaryProjection;
                float pixelSpeed;
                float advance = EFX_SSR_HiZCellExitDistance(currentPos, refVector, correction, mip,
                                                              stationaryProjection, pixelSpeed);
                // A ray with no screen-space motion that travels toward the camera
                // or remains at constant depth cannot meet a farther visible surface.
                if (stationaryProjection && refVector.z <= 1.0e-6)
                {
                    terminateByHiZ = true;
                    break;
                }
                bool depthLimitedAdvance = false;
                if (refVector.z > 1.0e-6)
                {
                    float depthAdvance = (minimumDepth * RESHADE_DEPTH_LINEARIZATION_FAR_PLANE
                                          - currentPos.z) / refVector.z;
                    if (depthAdvance > 0.0 && (stationaryProjection || depthAdvance < advance))
                    {
                        // With a stationary screen projection the ray remains in
                        // this same tile, so jump directly to its nearest possible
                        // depth crossing instead of repeating tiny metric steps.
                        advance = depthAdvance;
                        depthLimitedAdvance = true;
                    }
                }
                advance = max(advance, SSR_CONSERVATIVE_HIZ_MIN_ADVANCE);
                // Cross only a tiny fraction of a screen pixel after a cell exit.
                // A depth-limited advance uses a much smaller metric epsilon so it
                // cannot jump beyond the conservative min-depth crossing.
                float cellEpsilon = (!stationaryProjection && !depthLimitedAdvance)
                    ? min(1.0e-3 / max(pixelSpeed, 1.0e-5),
                          1.0e-3 / max(abs(refVector.z), 1.0e-6))
                    : (1.0e-3 / max(abs(refVector.z), 1.0e-6));
                currentPos += refVector * (advance + cellEpsilon);
                previousWp = currentPos;
                dist += advance + cellEpsilon;
                incrementVector = 0.0.xxx;
                stepBehind = 0;
                behind = false;
                skippedByHiZ = true;
                break;
            }

            if (mip == 0)
            {
                // The pyramid is only a conservative rejection structure.
                // Confirm potential hits using exact full-resolution depth.
                sceneDepth = EFX_SampleDepth(screen.xy);
                float2 rtf = tex2Dlod(EFX_SSR_RTFPoint, float4(EFX_ClampUV(screen.xy), 0.0, 0.0)).xy;
                sceneRough = rtf.y;
                sceneDepth += sceneDepth * sceneRough * SSR_CONSERVATIVE_ROUGHNESS_INFLATE;
                sceneWindow = (SSR_CONSERVATIVE_THICKNESS_BASE + rtf.x) * sceneDepth
                            * SSR_CONSERVATIVE_THICKNESS_SCALE
                            * (SSR_CONSERVATIVE_THICKNESS_DEPTH_BIAS + sceneDepth) * s.thicknessScale;
            }

            mip--;
        }

        if (terminateByHiZ) break;
        if (!skippedByHiZ)
        {
            float3 swp = EFX_SSR_UVToPixelView(screen.xy, sceneDepth, correction);
            behind = currentPos.z > swp.z;
            if (behind)
            {
                stepBehind++;
                if (stepBehind == 1) { behindWp = swp; beforeBehind = previousWp; }
            }

            if (EFX_SSR_ConservativeHit(currentPos, swp, sceneDepth, sceneWindow, behindWp))
            {
                bool isHitBehind = (stepBehind > 1) ||
                    (currentPos.z >= swp.z + SSR_CONSERVATIVE_BEHIND_Z_WINDOW && sceneWindow >= SSR_CONSERVATIVE_BEHIND_Z_WINDOW);
                if (!isHitBehind)
                {
                    hitFound = true;
                    hitWp = currentPos;
                }
                else if (sceneRough >= SSR_CONSERVATIVE_ROUGHNESS_PROMOTION)
                {
                    hitFound = true;
                    hitWp = beforeBehind;
                }
                else break;
                if (hitFound) hitUV = EFX_SSR_PixelViewToScreen(hitWp, correction).xy;
                break;
            }

            // Retain the existing fine DDA step for candidate cells.
            if (step <= maxSteps)
            {
                float2 nextWp = float2(refVector.x > 0.0 ? ceil(currentPos.x + 1.0) : floor(currentPos.x - 1.0),
                                       refVector.y > 0.0 ? ceil(currentPos.y + 1.0) : floor(currentPos.y - 1.0));
                float2 dWp = abs(nextWp - currentPos.xy);
                float minD = min(dWp.x, dWp.y);
                incrementVector = refVector * max(SSR_CONSERVATIVE_SNAP_FLOOR,
                                                   minD * (1.0 + sceneDepth * SSR_CONSERVATIVE_SNAP_GROWTH));
            }
            else if (dot(incrementVector, incrementVector) <= 1.0e-12)
            {
                // A post-skip candidate beyond the fine-step budget still needs
                // forward progress; resume with the bounded reference stride.
                incrementVector = refVector * SSR_CONSERVATIVE_LIFT_STEP;
            }

            if (!behind) stepBehind = 0;
            previousWp = currentPos;
        }
    }

    // ---- The still-going-into-the-scene fallback ----------------------------
    // REFERENCE: `if (incrementVector.z > 0 && inScreen(...)) accept` -
    // UNCONDITIONAL on any crossing; a bisection gate in the former
    // implementation introduced the deviation that emptied the screen
    // edges). A ray that leaves the screen
    // while still travelling into the scene reflects the exit region instead
    // of nothing, which is what makes the reference's edges read complete.
    // The gate reads the ray direction itself: a Hi-Z skip zeroes the
    // increment vector on its way to the screen edge.
    if (!hitFound && refVector.z > 0.0)
    {
        float3 scr = EFX_SSR_PixelViewToScreen(currentPos, correction);
        if (scr.x >= 0.0 && scr.x <= 1.0 && scr.y >= 0.0 && scr.y <= 1.0 && scr.z >= 0.0 && scr.z <= 1.0)
        {
            hitFound = true;
            hitWp = currentPos;
            hitUV = scr.xy;
        }
    }

    // ---- The normal-disagreement gate ---------------------------------------
    // REFERENCE: distance(hitNormal, targetNormal) >= 0.2 - both normals from
    // the same pixel-view reconstruction. Rejects coplanar self-hits.
    if (hitFound)
    {
        float3 hitN = EFX_SSR_PixelViewNormal(hitUV, correction);
        if (distance(hitN, N) < SSR_CONSERVATIVE_NORMAL_DISAGREEMENT) hitFound = false;
    }

    // ---- The result ----------------------------------------------------------
    // REFERENCE: a hit carries alpha 1 - no edge fade, no distance fade; the
    // composite owns the reference's merging coefficients (brightness dimming,
    // roughness damping, orientation bias) and the distance fading.
    float3 spec = 0.0.xxx;
    float hitDistance = 0.0;
    if (hitFound)
    {
        spec = EFX_SSR_FetchHitColor(hitUV, s.uv, s.pristineSource, s.normal);
        result.confidence = 1.0;
        hitDistance = length(hitWp - refWp);
    }
    result.radiance = spec;
    result.hitUV = hitUV;
    result.normalizedDistance = EFX_SSR_MetricToNormalizedDepth(hitDistance);
    result.metricDistance = hitDistance;
    result.edgeAttenuation = result.confidence;
    result.hit = hitFound ? 1.0 : 0.0;
    result.skyFallback = 0.0;
    result.miss = hitFound ? 0.0 : 1.0;
    EFX_SSR_TraceResultFinalize(result);
    return result;
}

// ===========================================================================
// Shared sky fallback (the adaptive-thickness reference's PS_TraceRays EnableRayFallback), applied to
// every implementation through the shared result contract so the specialized
// feature is not limited to one core.
// ===========================================================================
EFX_SSR_TraceResult EFX_SSR_ApplySkyFallback(EFX_SSR_TraceSetup s, EFX_SSR_TraceResult result, float3 rayDir)
{
    bool fallbackActive = !(EFX_SSR_SkyFallback == 0 || result.miss <= 0.0 || rayDir.y <= 0.0);
    if (fallbackActive)
    {
        float adaptiveDist = min(s.centerDepth * SSR_ADAPTIVE_SKY_FALLBACK_DEPTH + SSR_ADAPTIVE_SKY_FALLBACK_BASE,
                                 SSR_ADAPTIVE_SKY_FALLBACK_MAX);
        float3 fallbackPos = s.startPos + rayDir * adaptiveDist;
        float2 fallbackUV = EFX_SSR_ViewSpaceToUV(fallbackPos, s.tanV, s.tanH);
        // Reject off-screen fallback coordinates rather than clamping them
        // into repeated edge samples.
        fallbackActive = !EFX_SSR_IsOOB(fallbackUV);
        if (fallbackActive)
        {
            float fresnelFadeNV = max(0.0, dot(-s.viewDir, rayDir));
            float fresnelFade = fresnelFadeNV * fresnelFadeNV;
            // uv.y is 0 at the top of the frame: the mask fades the fallback out
            // over the top band and keeps it full toward the bottom, where
            // floor receivers reflect the sky.
            float fallbackMask = smoothstep(0.0, SSR_ADAPTIVE_SKY_FALLBACK_TOP, s.uv.y)
                               * saturate(rayDir.y * SSR_ADAPTIVE_SKY_FALLBACK_UPWARD) * fresnelFade;
            fallbackActive = !(fallbackMask <= 0.0);
            if (fallbackActive)
            {
                // The Pristine Frame fallback reads the framework capture whenever
                // it is fresh, independently of the Reflection Source hit policy.
                float3 fallbackColor = (EFX_SSR_SkyFallback == 2)
                    ? EFX_SSR_EnvironmentColor
                    : EFX_SSR_FetchHitColor(fallbackUV, s.uv,
                        (EFX_SSR_SkyFallback == 1) ? s.pristineAvailable : s.pristineSource, s.normal);
                result.radiance = fallbackColor;
                result.confidence = fallbackMask;
                result.hitUV = fallbackUV;
                result.edgeAttenuation = fallbackMask;
                result.skyFallback = 1.0;
                result.miss = 0.0;
                EFX_SSR_TraceResultFinalize(result);
            }
        }
    }
    return result;
}

// ===========================================================================
// Local depth-variation fallback. Framework metadata is authoritative when it is
// healthy, but a stale/zero variation verdict must not disable SSR when the
// bound depth texture demonstrably varies at the receiver. Constant or dummy
// depth stays rejected.
// ===========================================================================
float EFX_SSR_LocalDepthVariation(float2 uv, float centerDepth)
{
    float2 radius = ReShade::PixelSize * 8.0;
    float d0 = EFX_SampleDepth(uv + float2(radius.x, 0.0));
    float d1 = EFX_SampleDepth(uv - float2(radius.x, 0.0));
    float d2 = EFX_SampleDepth(uv + float2(0.0, radius.y));
    float d3 = EFX_SampleDepth(uv - float2(0.0, radius.y));
    float d4 = EFX_SampleDepth(uv + radius);
    float d5 = EFX_SampleDepth(uv - radius);
    float d6 = EFX_SampleDepth(uv + float2(radius.x, -radius.y));
    float d7 = EFX_SampleDepth(uv + float2(-radius.x, radius.y));
    float dMin = min(centerDepth, min(min(min(d0, d1), min(d2, d3)), min(min(d4, d5), min(d6, d7))));
    float dMax = max(centerDepth, max(max(max(d0, d1), max(d2, d3)), max(max(d4, d5), max(d6, d7))));
    return dMax - dMin;
}

float EFX_SSR_GeometricHitConfidence(float2 hitUV)
{
    float2 dimensions = float2((float)BUFFER_WIDTH, (float)BUFFER_HEIGHT);
    float2 pixel = saturate(hitUV) * dimensions;
    float edgePixels = min(min(pixel.x, pixel.y),
                           min(dimensions.x - pixel.x, dimensions.y - pixel.y));
    float screenConfidence = smoothstep(0.5, 4.0, edgePixels);

    float hitDepth = EFX_SampleDepth(hitUV);
    float2 px = ReShade::PixelSize;
    float dR = EFX_SampleDepth(EFX_ClampUV(hitUV + float2(px.x, 0.0)));
    float dL = EFX_SampleDepth(EFX_ClampUV(hitUV - float2(px.x, 0.0)));
    float dD = EFX_SampleDepth(EFX_ClampUV(hitUV + float2(0.0, px.y)));
    float dU = EFX_SampleDepth(EFX_ClampUV(hitUV - float2(0.0, px.y)));
    float discontinuity = max(max(abs(dR - hitDepth), abs(dL - hitDepth)),
                              max(abs(dD - hitDepth), abs(dU - hitDepth)));
    float depthTolerance = max(hitDepth * 0.005, 0.001);
    float depthConfidence = 1.0 - smoothstep(depthTolerance,
                                              depthTolerance * 4.0,
                                              discontinuity);
    return saturate(screenConfidence * depthConfidence);
}

// ===========================================================================
// Estimate pass: resolve the shared setup, dispatch, apply the optional
// motion-validated temporal resolve, publish radiance + region.
// ===========================================================================
// Resolve one camera projection for the estimate and composite passes.
// The framework publishes a vertical FOV; the local axis selector applies
// only when the local override is active (or the framework is inactive).
void EFX_SSR_CameraTangentPair(bool frameworkActive, float frameworkFov,
                               out float tanV, out float tanH)
{
    EFX_CameraProjection_TangentPair(
        frameworkActive, frameworkFov,
        EFX_SSR_FOVSource, EFX_SSR_FieldOfView,
        EFX_SSR_FieldOfViewAxis, tanV, tanH);
}

int EFX_SSR_ResolveTraceResolution(bool frameworkActive)
{
    int frameworkResolution = 0;
    if (frameworkActive && EFX_SSR_Resolution == EFX_KERNEL_RESOLUTION_GLOBAL)
        frameworkResolution = (int)EFX_Kernel_Texel(8).y;
    return EFX_Kernel_Resolution(EFX_SSR_Resolution, frameworkActive, frameworkResolution);
}
float2 EFX_SSR_TraceDimensions(int traceResolution)
{
    return (traceResolution == EFX_KERNEL_RESOLUTION_QUARTER)
        ? float2((BUFFER_WIDTH + 3) / 4, (BUFFER_HEIGHT + 3) / 4)
        : (traceResolution == EFX_KERNEL_RESOLUTION_HALF)
        ? float2((BUFFER_WIDTH + 1) / 2, (BUFFER_HEIGHT + 1) / 2)
        : float2(BUFFER_WIDTH, BUFFER_HEIGHT);
}
// Build representative-depth guides from the actual source-pixel footprint.
// The nearest receiver is traced so foreground geometry is not replaced by a
// background sample at the coarse pixel center. The footprint range identifies
// mixed foreground/background blocks for full-resolution re-evaluation.
float4 EFX_SSR_BuildTraceDepthGuideHalf(float4 pos, float2 uv)
{
    const float2 px = ReShade::PixelSize;
    const int2 sourceBase = (int2)pos.xy * 2;
    float minimumDepth = 1.0;
    float maximumDepth = 0.0;
    // Store the winning source pixel, not its offset. The offset is evaluated
    // once after the unrolled gather; strict '<' retains first-sample tie order.
    int2 representativePixel = int2(-1, -1);
    [unroll] for (int y = 0; y < 2; ++y)
    {
        [unroll] for (int x = 0; x < 2; ++x)
        {
            const int2 sourcePixel = min(sourceBase + int2(x, y),
                int2(BUFFER_WIDTH - 1, BUFFER_HEIGHT - 1));
            const float2 sampleUV = (float2(sourcePixel) + 0.5) * px;
            const float depth = EFX_SampleDepth(sampleUV);
            maximumDepth = max(maximumDepth, depth);
            const bool representativeChanged = depth < minimumDepth;
            minimumDepth = representativeChanged ? depth : minimumDepth;
            representativePixel = representativeChanged ? sourcePixel : representativePixel;
        }
    }
    const float2 representativeOffset = (representativePixel.x >= 0)
        ? (((float2(representativePixel) + 0.5) * px - uv) / px)
        : 0.0.xx;
    return float4(minimumDepth, representativeOffset,
                  max(maximumDepth - minimumDepth, 0.0));
}

float4 EFX_SSR_BuildTraceDepthGuideQuarter(float4 pos, float2 uv)
{
    const float2 px = ReShade::PixelSize;
    const int2 sourceBase = (int2)pos.xy * 4;
    float minimumDepth = 1.0;
    float maximumDepth = 0.0;
    // Roll the 16-tap reduction instead of expanding 16 copies of the
    // depth-sampling body into every SSR quarter-resolution entry point.
    // The nested loop order and strict '<' tie-break remain unchanged.
    int2 representativePixel = int2(-1, -1);
    [loop] for (int y = 0; y < 4; ++y)
    {
        [loop] for (int x = 0; x < 4; ++x)
        {
            const int2 sourcePixel = min(sourceBase + int2(x, y),
                int2(BUFFER_WIDTH - 1, BUFFER_HEIGHT - 1));
            const float2 sampleUV = (float2(sourcePixel) + 0.5) * px;
            const float depth = EFX_SampleDepth(sampleUV);
            maximumDepth = max(maximumDepth, depth);
            const bool representativeChanged = depth < minimumDepth;
            minimumDepth = representativeChanged ? depth : minimumDepth;
            representativePixel = representativeChanged ? sourcePixel : representativePixel;
        }
    }
    const float2 representativeOffset = (representativePixel.x >= 0)
        ? (((float2(representativePixel) + 0.5) * px - uv) / px)
        : 0.0.xx;
    return float4(minimumDepth, representativeOffset,
                  max(maximumDepth - minimumDepth, 0.0));
}

// Reconstruct the full-resolution receiver normal with the same camera,
// detail and optional bent-normal guidance used by the trace core.
float3 EFX_SSR_ReconstructReceiverNormal(float2 uv, float centerDepth,
                                         bool frameworkActive)
{
    // A neutral normal is the explicit invalid/far-plane result. Initialize
    // before the gate so FXC can prove the wrapper return on every path.
    float3 result = 0.0.xxx;
    if (centerDepth > 1.0e-4
        && centerDepth < EFX_SSR_ReceiverBoundary(EFX_SSR_Implementation))
    {
        const float4 fw7Fov = (frameworkActive && EFX_SSR_FOVSource == 0)
            ? EFX_Kernel_Texel(7) : 0.0.xxxx;
        float tanV, tanH;
        EFX_SSR_CameraTangentPair(frameworkActive, fw7Fov.z, tanV, tanH);
        const float nearRatio = EFX_SSR_MetricToNormalizedDepth(SSR_NEAR_PLANE);
        const float diffRatio = 1.0 - nearRatio;
        float3 normal = EFX_SSR_ReconstructNormal(
            uv, centerDepth, tanV, tanH, nearRatio, diffRatio);
        if (EFX_SSR_Detail > 0.0)
            normal = EFX_SSR_CalculateBumpyNormal(uv, normal, EFX_SSR_Detail, frameworkActive);

        if (EFX_SSR_BentNormalBias > 0.0 && EFX_SSR_Roughness > 0.0
            && EFX_RT_AOBusFresh((float)EFX_SSR_FrameCount))
        {
            bool bentValid = false;
            const float3 bent = EFX_RT_BentNormalSample(uv, bentValid);
            if (bentValid)
            {
                float bentScale = EFX_SSR_BentNormalBias * saturate(EFX_SSR_Roughness * 2.0);
                bentScale *= saturate(dot(bent, normal) * 4.0);
                normal = EFX_SafeNormalize(lerp(normal, bent, saturate(bentScale)));
            }
        }
        result = EFX_SafeNormalize(normal);
    }
    return result;
}

// Bilateral lifting of a coarse trace into one full-resolution receiver.
// Radiance is coverage-premultiplied. Normals are compared to the full-res
// receiver; reflected-hit UVs are discrete and selected from the strongest
// compatible contributor, never averaged across different reflected surfaces.
float4 EFX_SSR_ReconstructReducedTracePayload(
    float2 uv, float receiverDepth, float3 receiverNormal,
    sampler2D coarsePayload, sampler2D coarseMetadata, sampler2D coarseGuide,
    float2 dimensions, out float4 hitMeta, out float support)
{
    // Initialize the no-support outputs before reading the four coarse taps.
    // A successful receiver below overwrites both sentinels together.
    hitMeta = float4(2.0, 2.0, -1.0, -1.0);
    support = 0.0;
    float4 result = 0.0.xxxx;

    const float2 p = clamp(uv * dimensions - 0.5, 0.0.xx, dimensions - 1.0);
    const float2 p0 = floor(p);
    const float2 p1 = min(p0 + 1.0, dimensions - 1.0);
    const float2 f = p - p0;
    const float2 uv00 = (p0 + 0.5) / dimensions;
    const float2 uv10 = (float2(p1.x, p0.y) + 0.5) / dimensions;
    const float2 uv01 = (float2(p0.x, p1.y) + 0.5) / dimensions;
    const float2 uv11 = (p1 + 0.5) / dimensions;

    const float4 c00 = tex2Dlod(coarsePayload, float4(uv00, 0.0, 0.0));
    const float4 c10 = tex2Dlod(coarsePayload, float4(uv10, 0.0, 0.0));
    const float4 c01 = tex2Dlod(coarsePayload, float4(uv01, 0.0, 0.0));
    const float4 c11 = tex2Dlod(coarsePayload, float4(uv11, 0.0, 0.0));
    const float4 m00 = tex2Dlod(coarseMetadata, float4(uv00, 0.0, 0.0));
    const float4 m10 = tex2Dlod(coarseMetadata, float4(uv10, 0.0, 0.0));
    const float4 m01 = tex2Dlod(coarseMetadata, float4(uv01, 0.0, 0.0));
    const float4 m11 = tex2Dlod(coarseMetadata, float4(uv11, 0.0, 0.0));
    const float4 g00 = tex2Dlod(coarseGuide, float4(uv00, 0.0, 0.0));
    const float4 g10 = tex2Dlod(coarseGuide, float4(uv10, 0.0, 0.0));
    const float4 g01 = tex2Dlod(coarseGuide, float4(uv01, 0.0, 0.0));
    const float4 g11 = tex2Dlod(coarseGuide, float4(uv11, 0.0, 0.0));

    const float4 bilinear = float4((1.0 - f.x) * (1.0 - f.y),
                                   f.x * (1.0 - f.y),
                                   (1.0 - f.x) * f.y,
                                   f.x * f.y);
    const float depthThreshold = max(receiverDepth * 0.02, 0.001);
    const float depthScale = max(receiverDepth, 0.05);
    const float4 depthWeight = exp2(-float4(abs(g00.r - receiverDepth),
        abs(g10.r - receiverDepth), abs(g01.r - receiverDepth),
        abs(g11.r - receiverDepth)) / depthThreshold);
    const float4 rangeWeight = exp2(-float4(g00.a, g10.a, g01.a, g11.a)
        / (depthScale * depthThreshold));

    const bool v00 = all(abs(m00.xy) <= 1.5);
    const bool v10 = all(abs(m10.xy) <= 1.5);
    const bool v01 = all(abs(m01.xy) <= 1.5);
    const bool v11 = all(abs(m11.xy) <= 1.5);
    const float3 n00 = v00 ? EFX_RT_OctDecode(m00.xy) : 0.0.xxx;
    const float3 n10 = v10 ? EFX_RT_OctDecode(m10.xy) : 0.0.xxx;
    const float3 n01 = v01 ? EFX_RT_OctDecode(m01.xy) : 0.0.xxx;
    const float3 n11 = v11 ? EFX_RT_OctDecode(m11.xy) : 0.0.xxx;
    const float4 normalWeight = float4(
        v00 ? smoothstep(0.70, 0.95, saturate(dot(receiverNormal, n00))) : 0.0,
        v10 ? smoothstep(0.70, 0.95, saturate(dot(receiverNormal, n10))) : 0.0,
        v01 ? smoothstep(0.70, 0.95, saturate(dot(receiverNormal, n01))) : 0.0,
        v11 ? smoothstep(0.70, 0.95, saturate(dot(receiverNormal, n11))) : 0.0);
    const float4 baseWeight = bilinear * depthWeight * rangeWeight * normalWeight;
    const float baseSum = dot(baseWeight, 1.0.xxxx);
    const float4 coverage = saturate(float4(c00.a, c10.a, c01.a, c11.a));
    const float4 weights = baseWeight * coverage;
    const float coveredSum = dot(weights, 1.0.xxxx);

    if (!(baseSum <= 1.0e-4))
    {
        // Surface support differs from ray-hit coverage: a valid receiver
        // whose rays missed remains supported and does not trigger a retrace.
        support = 1.0;
        const float3 radiance = (coveredSum > 1.0e-4)
            ? (c00.rgb * weights.x + c10.rgb * weights.y
             + c01.rgb * weights.z + c11.rgb * weights.w) / coveredSum
            : 0.0.xxx;

        float bestHitWeight = 0.0;
        float2 hitUV = float2(-1.0, -1.0);
        if (v00 && all(m00.zw >= 0.0) && all(m00.zw <= 1.0) && weights.x > bestHitWeight)
        { bestHitWeight = weights.x; hitUV = m00.zw; }
        if (v10 && all(m10.zw >= 0.0) && all(m10.zw <= 1.0) && weights.y > bestHitWeight)
        { bestHitWeight = weights.y; hitUV = m10.zw; }
        if (v01 && all(m01.zw >= 0.0) && all(m01.zw <= 1.0) && weights.z > bestHitWeight)
        { bestHitWeight = weights.z; hitUV = m01.zw; }
        if (v11 && all(m11.zw >= 0.0) && all(m11.zw <= 1.0) && weights.w > bestHitWeight)
        { bestHitWeight = weights.w; hitUV = m11.zw; }

        hitMeta = float4(EFX_RT_OctEncode(receiverNormal), hitUV);
        result = float4(radiance, saturate(coveredSum / baseSum));
    }
    return result;
}

float4 EFX_SSR_SampleReducedTracePayload(
    float2 uv, float receiverDepth, int traceResolution, float3 receiverNormal,
    out float4 hitMeta, out float support)
{
    // Keep the wrapper's out contract defined independently of the selected
    // resolution path; the reconstruction helper overwrites these only when
    // it has validated support for this receiver.
    hitMeta = float4(2.0, 2.0, -1.0, -1.0);
    support = 0.0;
    float4 result = 0.0.xxxx;
    if (traceResolution == EFX_KERNEL_RESOLUTION_QUARTER)
    {
        result = EFX_SSR_ReconstructReducedTracePayload(uv, receiverDepth, receiverNormal,
            EFX_SSR_QuarterTemporalPoint, EFX_SSR_QuarterHitNormalsPoint,
            EFX_SSR_QuarterDepthGuidePoint,
            EFX_SSR_TraceDimensions(EFX_KERNEL_RESOLUTION_QUARTER), hitMeta, support);
    }
    else
    {
        result = EFX_SSR_ReconstructReducedTracePayload(uv, receiverDepth, receiverNormal,
            EFX_SSR_HalfTemporalPoint, EFX_SSR_HalfHitNormalsPoint,
            EFX_SSR_HalfDepthGuidePoint,
            EFX_SSR_TraceDimensions(EFX_KERNEL_RESOLUTION_HALF), hitMeta, support);
    }
    return result;
}

void EFX_SSR_EstimateCore(float2 uv, int targetResolution, bool forceFullResolution,
                          out float4 payloadOut, out float4 normalOut)
{
    // Neutral defaults make every output path explicit to FXC, including
    // paths that return before the selected trace implementation executes.
    payloadOut = 0.0.xxxx;
    normalOut = float4(2.0, 2.0, -1.0, -1.0);
    float4 EFX_FW0 = EFX_Kernel_Texel(0);
    float4 EFX_FW1 = EFX_Kernel_Texel(1);
    float4 EFX_FW2 = EFX_Kernel_Texel(2);
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_SSR_FrameCount);
    const EFX_DepthState depthState = EFX_Kernel_DepthState(EFX_SSR_OverrideDepth, EFX_SSR_DepthLayer, EFX_SSR_DepthNear, EFX_SSR_DepthFar, EFX_SSR_DepthCull, EFX_SSR_DepthAvailable, EFX_FWActive, EFX_FW0, EFX_FW1);
    const int quality = EFX_Kernel_Quality(EFX_SSR_Quality, EFX_FWActive, (int)EFX_FW2.z, EFX_KERNEL_QUALITY);
    const int debugMode = EFX_SSR_DebugMode(EFX_FWActive, EFX_FW2);
    // Clamp once in the estimator scope shared by spatial and temporal paths.
    const int positionSpace = clamp(EFX_SSR_PositioningSpace, 0, 3);
    const int selectedResolution = EFX_SSR_ResolveTraceResolution(EFX_FWActive);
    const int traceResolution = (debugMode == 6 || forceFullResolution)
        ? EFX_KERNEL_RESOLUTION_FULL : selectedResolution;
    if (targetResolution != traceResolution)
    {
        payloadOut = 0.0.xxxx;
        normalOut = float4(2.0, 2.0, -1.0, -1.0);
        return;
    }
    const float2 pixelCoord = uv * float2(BUFFER_WIDTH, BUFFER_HEIGHT);
    // Adaptive Sampling resolution (the shared override contract): texel 6.y
    // carries the framework's global Adaptive Sampling master switch. Without
    // the local override, a framework switch that is off resolves the policy
    // to Fixed Quality (0); without the framework the local selection applies.
    // Lazy texel 6 (the sibling GI/AO form): the adaptive-sampling resolver
    // never reads it under the local override or without the framework, so
    // the fetch folds into that predicate.
    float4 EFX_FW6AS = 0.0.xxxx;
    [branch] if (!EFX_SSR_OverrideAS && EFX_FWActive)
    {
        EFX_FW6AS = EFX_Kernel_Texel(6);
    }
    float4 EFX_FW9AS = 0.0.xxxx;
    // The minimum-budget channel (texel 9.y) is consumed only by
    // Frame-Time Guard and Hybrid Adaptive (policy 2/3). Fixed Quality
    // returns the requested count, and Depth/Edge Adaptive uses only its
    // already-available complexity signal. This uniform-coherent gate avoids
    // a per-pixel control-texture fetch whenever the shared floor is unused.
    if (!EFX_SSR_OverrideAS && EFX_FWActive && EFX_FW6AS.y > 0.5 && EFX_FW6AS.z >= 2.0)
    {
        EFX_FW9AS = EFX_Kernel_Texel(9);
    }
    const EFX_AdaptiveSamplingState adaptiveState = EFX_Kernel_AdaptiveSamplingState(EFX_SSR_OverrideAS, EFX_SSR_SamplingPolicy, EFX_SSR_TargetFrameTimeMs, EFX_SSR_MinimumBudgetRatio, 0.0, EFX_FWActive, EFX_FW6AS, EFX_FW9AS);
    const int samplingPolicyResolved = adaptiveState.policy;

    float centerDepth = EFX_SampleDepth(uv);
    // Uniform-control-flow derivative: the Adaptive Thickness core consumes this
    // depth-edge mask, and ddx/ddy inside a dynamically non-uniform branch would
    // be undefined behaviour - so it resolves here, before any per-pixel branch,
    // for every pixel and rides to the trace through the setup.
    const float traceStride = (traceResolution == EFX_KERNEL_RESOLUTION_QUARTER) ? 4.0
        : (traceResolution == EFX_KERNEL_RESOLUTION_HALF) ? 2.0 : 1.0;
    const float centerDepthEdgeMask = 1.0
        - smoothstep(0.0, 0.002, fwidth(centerDepth) / traceStride);
    // Early-Bypass: present — Strength <= 0 (and not debug 6) folds into
    // ssrUniformActive = 0; the region factor becomes zero and the ssrActive
    // branch below never enters, so the receiver normal reconstruction, the
    // per-implementation trace (Stochastic / Adaptive Thickness / Linear /
    // Exponential / Glossy / Hi-Z Conservative), the hit color fetch
    // and the temporal history read are all skipped (bit-identical fast path
    // to the source through the composite's zero-region gate; debug 6 keeps
    // the estimator alive through the exemption). The strength-zero gate is
    // uniform-coherent (per draw).
    // Intensity 0 is as neutral as Strength 0 (the composite scales the traced
    // layer by both), so it folds into the same uniform-coherent bypass.
    const float ssrUniformActive = ((EFX_SSR_Strength > 0.0 && EFX_SSR_Intensity > 0.0) || debugMode == 6) ? 1.0 : 0.0;
    // PER-IMPLEMENTATION RECEIVER BOUNDARY (see the helper above): each
    // reference rejects receivers at its own sky depth, so the shared depth
    // gate, the baseline clamp and the history store all follow the selected
    // implementation's own domain. The near bound only excludes the depth
    // buffer's no-data sentinel (the references trace everything above it).
    const float receiverBoundary = EFX_SSR_ReceiverBoundary(EFX_SSR_Implementation);
    const float geoPresence = (centerDepth > 1.0e-4 && centerDepth < receiverBoundary) ? 1.0 : 0.0;

    // Framework variation verdict. A non-trivial receiver depth plus local
    // neighbourhood variation proves the depth buffer is bound and varying;
    // constant/dummy depth remains rejected even when the Framework is active.
    float localDepthVariation = 0.0;
    if (EFX_FWActive && !depthState.usable)
        localDepthVariation = EFX_SSR_LocalDepthVariation(uv, centerDepth);
    const bool localDepthProbe = (centerDepth > 0.0 && centerDepth < 1.0) &&
        (!EFX_FWActive || localDepthVariation > 5.0e-4);
    if (!depthState.usable && !localDepthProbe)
    {
        // Debug view 6 paints this path blue: a black diagnostic frame then means
        // "the march ran and missed", not "the effect never executed".
        payloadOut = float4(0.0, 0.0, (debugMode == 6) ? SSR_DEBUG_STATE_NO_DEPTH : 0.0, 0.0);
        normalOut = float4(2.0, 2.0, -1.0, -1.0); // no receiver normal / hit UV
        return;
    }
    // Depth-gate state with the framework baseline clamped into the reflection
    // domain (see SSR_BASELINE_MAX_FRACTION). Everything else about the resolved
    // state is untouched, so the Depth Range presets behave exactly as documented.
    EFX_DepthState gateState = depthState;
    gateState.baseline = min(depthState.baseline, receiverBoundary * SSR_BASELINE_MAX_FRACTION);
    // Mutable: the Surface Target factor is folded in once the receiver normal
    // resolves (see below), so the published alpha stays the effect's region.
    float region = EFX_Kernel_DepthGateD(centerDepth, gateState, geoPresence * ssrUniformActive);
    const bool ssrActive = region > 0.0;

    float3 payload = 0.0.xxx;
    float rtHitConfidence = 0.0;
    float2 ssrTraceNormalOct = float2(2.0, 2.0);
    float2 ssrCurrentHitUV = float2(-1.0, -1.0);
    bool ssrActiveNormalValid = false;

    if (ssrActive)
    {
        // FOV -> tangent pair, honouring the selected axis. tanH = tanV * aspect is
        // exact for a symmetric frustum, so the vertical form is used internally in
        // both cases: a horizontal FOV is converted once here rather than leaking a
        // second convention into the projection.
        const float4 EFX_FW7Fov = (EFX_FWActive && EFX_SSR_FOVSource == 0)
            ? EFX_Kernel_Texel(7) : 0.0.xxxx;
        float tanV, tanH;
        EFX_SSR_CameraTangentPair(EFX_FWActive, EFX_FW7Fov.z, tanV, tanH);
        float nearRatio = EFX_SSR_MetricToNormalizedDepth(SSR_NEAR_PLANE);
        float diffRatio = 1.0 - nearRatio;

        float3 startPos = EFX_SSR_UVToViewSpace(uv, centerDepth, tanV, tanH, nearRatio, diffRatio);
        float3 viewDir = EFX_SafeNormalize(-startPos);
        float3 normal = EFX_SSR_ReconstructNormal(uv, centerDepth, tanV, tanH, nearRatio, diffRatio);
        if (EFX_SSR_Detail > 0.0) normal = EFX_SSR_CalculateBumpyNormal(uv, normal, EFX_SSR_Detail, EFX_FWActive);
        // Bent Normal Guidance (the shared Lighting-family bent-normal bus).
        if (EFX_SSR_BentNormalBias > 0.0 && EFX_SSR_Roughness > 0.0 && EFX_RT_AOBusFresh((float)EFX_SSR_FrameCount))
        {
            bool bentValid;
            float3 bent = EFX_RT_BentNormalSample(uv, bentValid);
            if (bentValid)
            {
                float bentScale = EFX_SSR_BentNormalBias * saturate(EFX_SSR_Roughness * 2.0);
                bentScale *= saturate(dot(bent, normal) * 4.0);
                normal = EFX_SafeNormalize(lerp(normal, bent, saturate(bentScale)));
            }
        }

        // Surface Target gate: resolved once, applied to every implementation.
        // A gated receiver traces nothing, publishes a closed region (so the
        // composite skips the spatial filter, whose taps would otherwise blend a
        // neighbour's reflection onto it) and leaves the history poisoned .
        float targetGate = EFX_SSR_SurfaceTargetGate(normal);
        if (targetGate <= 0.0)
        {
            // Fully rejected receiver: no march, closed region, poisoned history.
            payloadOut = float4(0.0, 0.0, (debugMode == 6) ? SSR_DEBUG_STATE_GATED : 0.0, 0.0);
            normalOut = float4(EFX_RT_OctEncode(normal), -1.0, -1.0);
            return;
        }
        // Geometry edge masking rides the same region factor as the Surface
        // Target gate: one multiply for the whole layer, shared by every
        // implementation, and skipped entirely while the control is 0.
        float geoMask = EFX_SSR_ResolveGeometryEdgeMask(uv, normal, tanV, tanH, nearRatio, diffRatio);
        // Fold the Surface Target factor into the published region: one multiply
        // for the whole layer, so every implementation gets the reference's
        // orientation gate at the reference's own cost (the composite fades the
        // layer, the conservation term and the history by it uniformly).
        region *= targetGate * geoMask;
        ssrTraceNormalOct = EFX_RT_OctEncode(normal);
        ssrActiveNormalValid = true;

        int maxSteps, binarySteps;
        EFX_SSR_ResolveQuality(quality, EFX_SSR_Implementation, maxSteps, binarySteps);
        // The Glossy core's stride growth is the QUALITY TIER's own (its
        // RayIncPreset), frozen here BEFORE the adaptive budget reduction -
        // deriving it from a runtime-reduced step count let the frame-time
        // guard silently flip a 161-step Quality tier to the 65-step tier's
        // aggressive growth.
        float tierRayInc = (quality == 0) ? 2.0 : ((quality == 1) ? 1.14 : ((quality == 2) ? 1.045 : 1.02));
        if (EFX_SSR_Implementation != 4) tierRayInc = 0.0; // only the Glossy core consumes it

        // Adaptive budget (the shared contract, applied to every implementation).
        float edgeComplexity = 1.0;
        if (samplingPolicyResolved == 1 || samplingPolicyResolved == 3)
        {
            float2 px = ReShade::PixelSize;
            float dr = abs(EFX_SampleDepth(uv + float2(px.x, 0.0)) - centerDepth);
            float du = abs(EFX_SampleDepth(uv + float2(0.0, px.y)) - centerDepth);
            edgeComplexity = saturate(max(dr, du) * 32.0);
        }
        // The frame-time guard's budget resolution: while Override Adaptive
        // Sampling is off, the FRAMEWORK's own global target and floor (its
        // Adaptive Sampling group: texel 6.w and texel 9.y) drive the guard - the
        // local sliders are inert exactly as their tooltips document. With the
        // framework inactive the shipped local defaults keep rendering
        // identical.
        const float asTargetMs   = adaptiveState.targetFrameTimeMs;
        const float asMinRatio   = adaptiveState.minimumBudgetRatio;
        maxSteps = EFX_AdaptiveSampleCount(maxSteps, min(4, maxSteps), samplingPolicyResolved,
            edgeComplexity,
            EFX_SSR_FrameTimeMs, asTargetMs, asMinRatio);

        // Shared, temporally decorrelated phase. Every implementation consumes it.
        // Advance the jitter phase only while valid motion publication and
        // temporal accumulation are both active. Without a history consumer,
        // hold the phase so the residual pattern remains spatially stable and
        // can be smoothed by the spatial filter.
        // Single motion fetch shared by the jitter phase and the temporal resolve
        // below: the default form sampled the same texel twice on every path
        // where the phase fetch happened at all (same sampler, same coordinate).
        float4 ssrMotion = 0.0.xxxx;
        bool ssrMotionPublished = false;
        const bool ssrSpatialFlowNeeded = positionSpace != 0;
        if ((EFX_SSR_UseMotionHistory || ssrSpatialFlowNeeded)
            && EFX_SSR_CameraResponse > 0.0)
        {
            ssrMotionPublished = EFX_Motion_Published(EFX_SSR_FrameCount);
            if (ssrMotionPublished) ssrMotion = EFX_Motion_Sample(uv);
        }
        // Spatial flow alone must not activate temporal jitter/history.
        bool temporalPhase = EFX_SSR_UseMotionHistory
            && ssrMotionPublished && EFX_Motion_IsValid(ssrMotion);

        float2 ssrSpatialUV = uv;
        float traceDepth = centerDepth;
        float3 traceStartPos = startPos;
        float3 traceViewDir = viewDir;
        if (EFX_SSR_CameraResponse > 0.0)
        {
            const int ssrSpatialMode = (positionSpace == 3) ? 1
                : (positionSpace == 1) ? 3
                : positionSpace;
            const float ssrMotionConfidence = EFX_Motion_IsValid(ssrMotion)
                ? EFX_Motion_Confidence(ssrMotion) : 0.0;
            const float ssrMotionThreshold = EFX_SSR_OverrideMotion
                ? EFX_SSR_MotionConfidence : -1.0;
            const bool ssrSpatialMotionValid = ssrMotionPublished
                && EFX_Motion_IsValid(ssrMotion)
                && ssrMotionConfidence >= ssrMotionThreshold;
            const float2 cameraOffset = EFX_Spatial_CameraMovementUV(
                ssrSpatialMode, uv, centerDepth, normal, ssrMotion.rg,
                ssrSpatialMotionValid, ssrMotionConfidence,
                tanV, tanH, EFX_SSR_CameraResponse);
            if (dot(cameraOffset, cameraOffset) > 1.0e-12)
            {
                ssrSpatialUV = EFX_ClampUV(uv + cameraOffset);
                const float candidateDepth = EFX_SampleDepth(ssrSpatialUV);
                if (candidateDepth > 1.0e-4 && candidateDepth < receiverBoundary)
                {
                    traceDepth = candidateDepth;
                    traceStartPos = EFX_SSR_UVToViewSpace(
                        ssrSpatialUV, traceDepth, tanV, tanH, nearRatio, diffRatio);
                    traceViewDir = EFX_SafeNormalize(-traceStartPos);
                }
                else
                    ssrSpatialUV = uv;
            }
        }
        float jitter = EFX_RT_JitterFromSelection(pixelCoord, temporalPhase, EFX_SSR_JitterPattern);
        float2 noise = EFX_RT_SampleXi(jitter, 0);
        // The Glossy core draws its hemisphere direction from THREE
        // decorrelated channels (the reference's float3 draw) and its stride
        // phase from a fourth, independent one (the reference feeds its march
        // IGNoise separately from its direction noise).
        // The two extra stride-noise channels are read by the Glossy core only.
        float4 glossyNoise = noise.xyxy;
        [branch] if (EFX_SSR_Implementation == 4)
            glossyNoise = float4(noise, EFX_RT_SampleXi(jitter, 1).x, EFX_RT_SampleXi(jitter, 2).x);

        EFX_SSR_TraceSetup setup;
        setup.uv = ssrSpatialUV;
        setup.startPos = traceStartPos;
        setup.viewDir = traceViewDir;
        setup.normal = normal;
        setup.centerDepth = traceDepth;
        setup.depthEdgeMask = centerDepthEdgeMask;
        setup.tanV = tanV;
        setup.tanH = tanH;
        setup.nearRatio = nearRatio;
        setup.diffRatio = diffRatio;
        setup.maxSteps = max(maxSteps, 1);
        setup.binarySteps = binarySteps;
        setup.rayInc = tierRayInc;
        setup.rayLengthScale = EFX_SSR_RayLengthScale();
        // PER-LINEAGE ROUGHNESS INTERPRETATION. The stochastic reference's own
        // default IS 0.1 (its ROUGHNESS), so it consumes the shared value
        // directly. The four mirror-only lineages (Adaptive Thickness, Linear
        // Trace, Exponential, Conservative DDA) trace pure mirrors at their own
        // defaults, so the shared 0.1 is compensated: the shipped state is the
        // exact mirror, and raising Roughness above the suite default scatters
        // those four exactly as the slider promises.
        float effectiveRoughness = saturate(EFX_SSR_Roughness + EFX_SSR_SurfaceRoughness * (1.0 - abs(normal.z)));
        if (EFX_SSR_Implementation == 1 || EFX_SSR_Implementation == 2 || EFX_SSR_Implementation == 3 || EFX_SSR_Implementation == 5)
            effectiveRoughness = saturate((effectiveRoughness - SSR_ROUGHNESS_SHARED_DEFAULT) / (1.0 - SSR_ROUGHNESS_SHARED_DEFAULT));
        setup.roughness = effectiveRoughness;
        setup.surfaceGate = targetGate;
        // Reference default: sample the current frame (the live back buffer), exactly
        // as all six references do. PristineFrame is opt-in for trace inspection.
        setup.pristineSource = (EFX_SSR_ReflectionSource == 1 && EFX_FWActive) ? 1.0 : 0.0;
        setup.pristineAvailable = EFX_FWActive ? 1.0 : 0.0;
        setup.accumulating = temporalPhase ? 1.0 : 0.0;
        setup.thicknessScale = clamp(EFX_SSR_ThicknessScale, 0.25, 4.0);
        // Without a history to average it, full-amplitude scatter is per-pixel dither.
        // The filter above widens with Roughness, so a reduced amplitude still reads
        // as a glossy blur while keeping the dither under what the filter can absorb.
        setup.scatterScale = (temporalPhase ? 1.0 : 0.35);
        setup.pixel = pixelCoord;

        EFX_SSR_TraceResult traced = EFX_SSR_TraceResultEmpty();
        float3 traceRayDir = reflect(-traceViewDir, normal);
        if      (EFX_SSR_Implementation == 0) traced = EFX_SSR_TraceStochastic(setup, noise);
        else if (EFX_SSR_Implementation == 1) traced = EFX_SSR_TraceAdaptiveThickness(setup, noise);
        else if (EFX_SSR_Implementation == 2) traced = EFX_SSR_TraceLinear(setup, noise);
        else if (EFX_SSR_Implementation == 3) traced = EFX_SSR_TraceExponential(setup, noise);
        else if (EFX_SSR_Implementation == 4) traced = EFX_SSR_TraceGlossyBlend(setup, glossyNoise);
        else                                  traced = EFX_SSR_TraceHiZConservative(setup, noise);

        // Shared sky fallback (the adaptive-thickness reference's EnableRayFallback for every core).
        // The fallback tests the direction actually marched; cores that follow
        // the setup's mirror direction publish no direction of their own.
        float3 fallbackRayDir = (dot(traced.rayDir, traced.rayDir) > 0.5) ? traced.rayDir : traceRayDir;
        traced = EFX_SSR_ApplySkyFallback(setup, traced, fallbackRayDir);

        // Hit-distance confidence fade (opt-in): coverage decreases with the
        // screen distance between receiver and hit. 0 keeps every confidence
        // (the branch is uniform-coherent and skipped entirely at the default).
        const float hitDistanceFade = saturate(EFX_SSR_HitDistanceFade);
        if (hitDistanceFade > 0.0 && traced.hit > 0.0)
        {
            float2 travelPx = (traced.hitUV - setup.uv) * float2(BUFFER_WIDTH, BUFFER_HEIGHT);
            float screenTravel = saturate(length(travelPx) / max((float)BUFFER_WIDTH, (float)BUFFER_HEIGHT));
            traced.confidence *= 1.0 - hitDistanceFade * screenTravel;
        }
        // Rough Edge Fade (Stachowiak): reflections that hit near the screen
        // border fade out, and rough reflections fade earlier than mirrors
        // because their lobe already reaches beyond the frame. 0 keeps every
        // border hit at full confidence (no evaluation on the default path).
        if (EFX_SSR_RoughEdgeFade > 0.0 && traced.hit > 0.0)
        {
            float2 edgeMin = min(traced.hitUV, 1.0 - traced.hitUV);
            float edgePx = min(edgeMin.x * (float)BUFFER_WIDTH, edgeMin.y * (float)BUFFER_HEIGHT);
            float edgeSigma = lerp(2.0, 32.0, saturate(setup.roughness)) * EFX_SSR_RoughEdgeFade;
            traced.confidence *= exp2(-(edgePx * edgePx) / (2.0 * edgeSigma * edgeSigma));
        }

        // Confidence cull: drop the weak long-range / near-silhouette hits that carry
        // most of the visible noise. 0 keeps every hit the reference keeps.
        if (EFX_SSR_ConfidenceThreshold > 0.0
            && traced.hit > 0.0
            && EFX_SSR_GeometricHitConfidence(traced.hitUV) < EFX_SSR_ConfidenceThreshold)
        {
            traced.confidence = 0.0;
            traced.hit = 0.0;
            traced.miss = 1.0;
            traced.radiance = 0.0.xxx;
        }
        // Tier 2 wiring: bent-normal specular occlusion (the shared
        // EFX_RT_SpecularOcclusion foundation, the Horvath bent-cone energy
        // law) on the traced hit radiance (opt-in, applied before the payload
        // assignment so the temporal history, the spatial filter and the
        // composite all consume the occluded radiance consistently; hit-gated
        // so the sky fallback and environment fill keep their documented
        // meaning). The bent normal comes from the shared Lighting-family bus
        // - the same source Bent Normal Guidance reads; a stale bus safely keeps
        // the unoccluded term. 0 (the default) is bit-identical.
        if (EFX_SSR_SpecularOcclusion > 0.0 && traced.hit > 0.0
            && EFX_RT_AOBusFresh((float)EFX_SSR_FrameCount))
        {
            bool soValid;
            float3 soBent = EFX_RT_BentNormalSample(uv, soValid);
            if (soValid)
            {
                float soTerm = EFX_RT_SpecularOcclusion(viewDir, soBent, EFX_SSR_Roughness);
                traced.radiance *= lerp(1.0, soTerm, saturate(EFX_SSR_SpecularOcclusion));
            }
        }
        payload = traced.radiance;
        if (traced.hit > 0.0)
            ssrCurrentHitUV = traced.hitUV;

        // Environment fill. Applied only for an explicit exhausted-ray miss -
        // never for a depth bypass, a rejected receiver or a confidence-culled
        // hit - so a black environment stays neutral and the Confidence
        // Threshold still removes the reflections it culls.
        if (traced.miss > 0.0 && traced.exhausted > 0.0
            && traced.skyFallback <= 0.0 && any(EFX_SSR_EnvironmentColor > 0.0))
        {
            payload = EFX_SSR_EnvironmentColor;
            // An explicit environment fill is a deliberate replacement, so it gets
            // full coverage; otherwise a miss would contribute nothing.
            traced.confidence = 1.0;
        }
        rtHitConfidence = traced.confidence;
        // Publish composite coverage as depth-region times trace confidence.
        // The compositor uses this mask so misses remain neutral and dim,
        // valid reflections are not inferred from their radiance.
        region *= saturate(traced.confidence);

        // Temporal resolve through the shared motion-vector-validated history.
        // The current-frame result is authoritative: history can only improve it,
        // and every rejection path leaves it untouched.
        // Neutral bypass: the shared chain's feedback is the (bounded) History
        // Weight scaled by only-decreasing modulations, so at History Weight 0
        // with Oklab temporal off the blend is the identity and the whole block
        // is dead work (the documented "0 keeps only the current frame"). The
        // Oklab path is exempt from the bypass: its encode/decode round trip is
        // not bit-exact, so it must keep running even at zero feedback.
        float3 currentFramePayload = payload;
        if (EFX_SSR_UseMotionHistory
            && (EFX_SSR_HistoryWeight > 0.0 || EFX_SSR_OklabTemporal > 0.0)
            && ssrMotionPublished)
        {
            float4 motion = ssrMotion;
            float confidenceThreshold = EFX_SSR_OverrideMotion ? EFX_SSR_MotionConfidence : -1.0;
            // The provider's vectors are ESTIMATED on a discrete lattice (the
            // Nine-Point Match publishes one of nine integer offsets inside its
            // search radius, so nothing exists between 0 and 6 px). That error is a
            // BIAS, not noise: it does not average away with a longer history, it
            // smears by (memory x bias) - at 0.85 the memory is 5.7 frames, so a
            // 1-2 px bias trails 6-11 px. The weight is therefore bounded here at
            // 0.5 when the estimated flow drives the resolve, halving that trail;
            // the control still tunes within the bound.
            // Motion-vector magnitude in pixels (motion.rg are normalized UV
            // displacement, Motion.fxh lines 31-35). The 16-px reference is
            // this effect's own short-range fade scale (the shared temporal
            // helper's motion-decay normalization is the wider 256-px form).
            float motionPixels = length(motion.rg * float2(BUFFER_WIDTH, BUFFER_HEIGHT));
            float motionFade = 1.0 - saturate(motionPixels / 16.0) * EFX_SSR_MotionFade;
            // Below the provider's one-pixel quantization floor, motion is
            // effectively at rest. Restore the history ceiling toward the
            // control's 0.95 maximum; larger motion approaches the 0.5 bound.
            float hwCeil = lerp(0.95, 0.5, saturate(motionPixels));
            // Reduce the history ceiling with receiver depth because distant
            // surfaces accumulate more reprojection error under camera motion.
            float depthAtt = lerp(1.0, 0.5, saturate(centerDepth / EFX_SSR_ReceiverBoundary(EFX_SSR_Implementation)));
            float historyWeight = EFX_TimeNormalizedHistoryWeight(
                min(EFX_SSR_HistoryWeight, hwCeil), EFX_SSR_FrameTimeMs)
                * motionFade * depthAtt * saturate(EFX_SSR_CameraResponse);
            if (positionSpace == 3)
                historyWeight *= EFX_CameraProjection_MotionWeightedFactor(
                    EFX_Motion_Confidence(motion), motionPixels);
            // Receiver reprojection alone cannot detect a moving / disoccluded
            // reflected source. Reproject the current hit independently and require
            // it to match the hit coordinate stored at the previous receiver UV.
            float2 previousReceiverUV = float2(0.0, 0.0);
            float2 expectedPreviousHitUV = float2(0.0, 0.0);
            bool sourceHistoryValid = all(ssrCurrentHitUV >= 0.0)
                && all(ssrCurrentHitUV <= 1.0)
                && EFX_Motion_ReprojectionInFrame(uv, motion, previousReceiverUV);
            if (sourceHistoryValid)
            {
                float4 hitMotion = EFX_Motion_Sample(ssrCurrentHitUV);
                sourceHistoryValid = EFX_Motion_IsValid(hitMotion)
                    && EFX_Motion_Confidence(hitMotion) >= confidenceThreshold
                    && EFX_Motion_ReprojectionInFrame(ssrCurrentHitUV, hitMotion, expectedPreviousHitUV);
            }
            if (sourceHistoryValid)
            {
                float2 previousHitUV = tex2Dlod(EFX_SSR_HitHistoryPoint,
                    float4(previousReceiverUV, 0.0, 0.0)).rg;
                const float2 previousHitMeta = tex2Dlod(EFX_SSR_USRR_HistoryMetaPoint,
                    float4(previousReceiverUV, 0.0, 0.0)).gb;
                int previousFrame = EFX_PreviousFrameIndex(EFX_SSR_FrameCount);
                bool previousHitFresh = abs(previousHitMeta.x - EFX_FrameTag(previousFrame)) < 0.25
                    && abs(previousHitMeta.y - EFX_FrameEpoch(previousFrame)) < 0.25;
                float2 hitErrorPixels = (previousHitUV - expectedPreviousHitUV)
                    * float2((float)BUFFER_WIDTH, (float)BUFFER_HEIGHT);
                sourceHistoryValid = previousHitFresh
                    && all(previousHitUV >= 0.0) && all(previousHitUV <= 1.0)
                    && dot(hitErrorPixels, hitErrorPixels)
                       <= SSR_HIT_REPROJECTION_TOLERANCE_PIXELS * SSR_HIT_REPROJECTION_TOLERANCE_PIXELS;
            }
            historyWeight *= sourceHistoryValid ? 1.0 : 0.0;
            float4 history = EFX_RT_TemporalHistory(uv, centerDepth, EFX_RT_ReflectionHistoryPoint,
                motion, (float)EFX_SSR_FrameCount, confidenceThreshold,
                false, false, currentFramePayload, historyWeight,
                EFX_SSR_AdaptiveFeedback, EFX_SSR_MotionDecay, EFX_SSR_CatmullRomHistory);
            payload = lerp(payload, history.rgb, history.a);
            if (EFX_SSR_OklabTemporal > 0.0)
                payload = lerp(payload, EFX_OklabLerp(currentFramePayload, history.rgb, history.a), EFX_SSR_OklabTemporal);
        }
        // Reuse history only when the motion provider publishes a valid
        // vector. Without reprojection, same-UV history is misaligned by
        // camera motion and creates trails. Otherwise the current trace
        // stands alone, with its frame-stable phase avoiding temporal shimmer.
    }

    // Diagnostic handoff (view 6): radiance magnitude + hit confidence + support.
    // Debug view 6 channel contract:
    //   red   = reflection luminance x4
    //   green = hit confidence (0 on a miss, the per-implementation fade or the
    //           sky-fallback mask on a hit)
    //   blue  = state code: 0 = traced, SSR_DEBUG_STATE_OUT_OF_RANGE = the Depth
    //           Range preset excluded this pixel, SSR_DEBUG_STATE_GATED = Surface
    //           Target / geometry edge mask rejected it, SSR_DEBUG_STATE_NO_DEPTH =
    //           no usable depth buffer. A black frame is therefore unambiguous.
    float stateCode = ssrActive ? 0.0 : SSR_DEBUG_STATE_OUT_OF_RANGE;
    float3 diagnostic = (debugMode == 6)
        ? float3(saturate(EFX_Luma(payload) * 4.0), rtHitConfidence, stateCode)
        : payload;
    payloadOut = float4(diagnostic, region);
    normalOut = float4(ssrActiveNormalValid ? ssrTraceNormalOct : float2(2.0, 2.0),
                       ssrCurrentHitUV);
}

// ===========================================================================
// ---------------------------------------------------------------------------

void EFX_SSR_EstimateHalfPS(float4 pos : SV_Position, float2 uv : TEXCOORD,
                            out float4 guideOut : SV_Target0,
                            out float4 payloadOut : SV_Target1,
                            out float4 normalOut : SV_Target2)
{
    const float4 fw0 = EFX_Kernel_Texel(0);
    const float4 fw2 = EFX_Kernel_Texel(2);
    const bool frameworkActive = EFX_Kernel_FrameworkActive(fw0, EFX_SSR_FrameCount);
    const int debugMode = EFX_SSR_DebugMode(frameworkActive, fw2);
    // Strength/Intensity zero is a neutral fast path. Keep the dedicated
    // trace diagnostic (view 6) available even when normal output is disabled.
    if (debugMode != 6
        && (EFX_SSR_Strength <= 0.0 || EFX_SSR_Intensity <= 0.0))
    {
        guideOut = float4(1.0, 0.0, 0.0, 1.0);
        payloadOut = 0.0.xxxx;
        normalOut = float4(2.0, 2.0, -1.0, -1.0);
        return;
    }
    if (debugMode == 6
        || EFX_SSR_ResolveTraceResolution(frameworkActive) != EFX_KERNEL_RESOLUTION_HALF)
    {
        guideOut = float4(1.0, 0.0, 0.0, 1.0);
        payloadOut = 0.0.xxxx;
        normalOut = float4(2.0, 2.0, -1.0, -1.0);
        return;
    }

    guideOut = EFX_SSR_BuildTraceDepthGuideHalf(pos, uv);
    const float2 sampleUV = EFX_ClampUV(uv + guideOut.gb * ReShade::PixelSize);
    EFX_SSR_EstimateCore(sampleUV, EFX_KERNEL_RESOLUTION_HALF, false,
                         payloadOut, normalOut);
}

void EFX_SSR_EstimateQuarterPS(float4 pos : SV_Position, float2 uv : TEXCOORD,
                               out float4 guideOut : SV_Target0,
                               out float4 payloadOut : SV_Target1,
                               out float4 normalOut : SV_Target2)
{
    const float4 fw0 = EFX_Kernel_Texel(0);
    const float4 fw2 = EFX_Kernel_Texel(2);
    const bool frameworkActive = EFX_Kernel_FrameworkActive(fw0, EFX_SSR_FrameCount);
    const int debugMode = EFX_SSR_DebugMode(frameworkActive, fw2);
    // Skip the 4x4 depth guide when reflections are neutral; view 6
    // retains its dedicated trace-diagnostic behavior.
    if (debugMode != 6
        && (EFX_SSR_Strength <= 0.0 || EFX_SSR_Intensity <= 0.0))
    {
        guideOut = float4(1.0, 0.0, 0.0, 1.0);
        payloadOut = 0.0.xxxx;
        normalOut = float4(2.0, 2.0, -1.0, -1.0);
        return;
    }
    if (debugMode == 6
        || EFX_SSR_ResolveTraceResolution(frameworkActive) != EFX_KERNEL_RESOLUTION_QUARTER)
    {
        guideOut = float4(1.0, 0.0, 0.0, 1.0);
        payloadOut = 0.0.xxxx;
        normalOut = float4(2.0, 2.0, -1.0, -1.0);
        return;
    }

    guideOut = EFX_SSR_BuildTraceDepthGuideQuarter(pos, uv);
    const float2 sampleUV = EFX_ClampUV(uv + guideOut.gb * ReShade::PixelSize);
    EFX_SSR_EstimateCore(sampleUV, EFX_KERNEL_RESOLUTION_QUARTER, false,
                         payloadOut, normalOut);
}

// Full-resolution publication. Every downstream stage keeps its existing
// full-resolution payload/metadata interface, regardless of trace-grid size.
void EFX_SSR_EstimatePS(float4 pos : SV_Position, float2 uv : TEXCOORD,
                        out float4 payloadOut : SV_Target0,
                        out float4 normalOut : SV_Target1)
{
    const float4 fw0 = EFX_Kernel_Texel(0);
    const float4 fw2 = EFX_Kernel_Texel(2);
    const bool frameworkActive = EFX_Kernel_FrameworkActive(fw0, EFX_SSR_FrameCount);
    const int debugMode = EFX_SSR_DebugMode(frameworkActive, fw2);
    // A zero reflection contribution cannot affect the composite. Exit before
    // depth, normal, motion or reduced-grid reconstruction work; view 6 remains
    // available because its trace diagnostics intentionally bypass this gate.
    if (debugMode != 6
        && (EFX_SSR_Strength <= 0.0 || EFX_SSR_Intensity <= 0.0))
    {
        payloadOut = 0.0.xxxx;
        normalOut = float4(2.0, 2.0, -1.0, -1.0);
        return;
    }
    const int resolution = (debugMode == 6)
        ? EFX_KERNEL_RESOLUTION_FULL : EFX_SSR_ResolveTraceResolution(frameworkActive);

    // Single dispatch of the shared estimator core. The previous fallback
    // ladder invoked EFX_SSR_EstimateCore once per bail-out branch (six
    // inline copies of the full trace pipeline per compiled pass); funneling
    // every bail-out into one call keeps the compiled pass to a single copy
    // while preserving the gate order, the gate inputs, and the
    // force-full-resolution contract (forced only when the reduced-grid
    // publication bails out, never in native full mode).
    bool evaluateCore = true;
    float4 reconstructed = 0.0.xxxx;
    float4 reconstructedMeta = float4(2.0, 2.0, -1.0, -1.0);

    if (resolution != EFX_KERNEL_RESOLUTION_FULL)
    {
        evaluateCore = false;
        const float receiverDepth = EFX_SampleDepth(uv);
        const float3 receiverNormal = EFX_SSR_ReconstructReceiverNormal(
            uv, receiverDepth, frameworkActive);
        if (dot(receiverNormal, receiverNormal) <= 1.0e-6
            || EFX_SSR_SurfaceTargetGate(receiverNormal) < 0.999)
        {
            evaluateCore = true;
        }
        else
        {
            const float4 fw1 = EFX_Kernel_Texel(1);
            const EFX_DepthState depthState = EFX_Kernel_DepthState(
                EFX_SSR_OverrideDepth, EFX_SSR_DepthLayer, EFX_SSR_DepthNear,
                EFX_SSR_DepthFar, EFX_SSR_DepthCull, EFX_SSR_DepthAvailable,
                frameworkActive, fw0, fw1);
            if (!depthState.usable)
            {
                evaluateCore = true;
            }
            else
            {
                const float receiverBoundary =
                    EFX_SSR_ReceiverBoundary(EFX_SSR_Implementation);
                EFX_DepthState gateState = depthState;
                gateState.baseline = min(depthState.baseline,
                                         receiverBoundary * SSR_BASELINE_MAX_FRACTION);
                const float geoPresence = (receiverDepth > 1.0e-4
                    && receiverDepth < receiverBoundary) ? 1.0 : 0.0;
                const float ssrUniformActive = (EFX_SSR_Strength > 0.0
                    && EFX_SSR_Intensity > 0.0) ? 1.0 : 0.0;
                const float receiverDepthGate = EFX_Kernel_DepthGateD(
                    receiverDepth, gateState, geoPresence * ssrUniformActive);
                if (receiverDepthGate < 0.999)
                {
                    evaluateCore = true;
                }
                else
                {
                    const float2 dimensions = EFX_SSR_TraceDimensions(resolution);
                    const float2 guideUV = EFX_ClampUV(
                        (floor(uv * dimensions) + 0.5) / dimensions);
                    const float4 nearestGuide = (resolution == EFX_KERNEL_RESOLUTION_QUARTER)
                        ? tex2Dlod(EFX_SSR_QuarterDepthGuidePoint, float4(guideUV, 0.0, 0.0))
                        : tex2Dlod(EFX_SSR_HalfDepthGuidePoint, float4(guideUV, 0.0, 0.0));
                    const float depthTolerance = max(receiverDepth * 0.02, 0.001);
                    const bool mixedDepthFootprint =
                        nearestGuide.a > max(depthTolerance * 2.0, 0.002);
                    const bool representativeMismatch =
                        abs(nearestGuide.r - receiverDepth) > depthTolerance;

                    bool motionDisocclusion = false;
                    if (EFX_SSR_UseMotionHistory && EFX_SSR_CameraResponse > 0.0
                        && (EFX_SSR_HistoryWeight > 0.0 || EFX_SSR_OklabTemporal > 0.0)
                        && EFX_Motion_Published(EFX_SSR_FrameCount))
                    {
                        const float2 representativeUV = EFX_ClampUV(
                            guideUV + nearestGuide.gb * ReShade::PixelSize);
                        const float4 receiverMotion = EFX_Motion_Sample(uv);
                        const float4 representativeMotion = EFX_Motion_Sample(representativeUV);
                        const float motionConfidenceThreshold = EFX_SSR_OverrideMotion
                            ? EFX_SSR_MotionConfidence : -1.0;
                        const bool receiverMotionValid = EFX_Motion_IsValid(receiverMotion)
                            && EFX_Motion_Confidence(receiverMotion) >= motionConfidenceThreshold;
                        const bool representativeMotionValid =
                            EFX_Motion_IsValid(representativeMotion)
                            && EFX_Motion_Confidence(representativeMotion)
                                >= motionConfidenceThreshold;
                        const float motionDivergencePixels = length(
                            (receiverMotion.rg - representativeMotion.rg)
                            * float2(BUFFER_WIDTH, BUFFER_HEIGHT));
                        motionDisocclusion = (receiverMotionValid != representativeMotionValid)
                            || (receiverMotionValid && representativeMotionValid
                                && motionDivergencePixels > 1.0);
                    }

                    // The full-resolution geometry-edge verdict remains
                    // authoritative. Any attenuated boundary is re-evaluated
                    // rather than smearing across it.
                    bool geometryEdge = false;
                    if (EFX_SSR_GeometryEdgeMask > 0.0)
                    {
                        const float4 fw7Fov = (frameworkActive && EFX_SSR_FOVSource == 0)
                            ? EFX_Kernel_Texel(7) : 0.0.xxxx;
                        float tanV, tanH;
                        EFX_SSR_CameraTangentPair(frameworkActive, fw7Fov.z, tanV, tanH);
                        const float nearRatio =
                            EFX_SSR_MetricToNormalizedDepth(SSR_NEAR_PLANE);
                        const float diffRatio = 1.0 - nearRatio;
                        geometryEdge = EFX_SSR_ResolveGeometryEdgeMask(
                            uv, receiverNormal, tanV, tanH, nearRatio, diffRatio) < 0.999;
                    }

                    if (mixedDepthFootprint || representativeMismatch
                        || geometryEdge || motionDisocclusion)
                    {
                        evaluateCore = true;
                    }
                    else
                    {
                        float support;
                        reconstructed = EFX_SSR_SampleReducedTracePayload(
                            uv, receiverDepth, resolution, receiverNormal,
                            reconstructedMeta, support);
                        evaluateCore = (support <= 0.5);
                    }
                }
            }
        }
    }

    if (evaluateCore)
    {
        EFX_SSR_EstimateCore(uv, EFX_KERNEL_RESOLUTION_FULL,
                             resolution != EFX_KERNEL_RESOLUTION_FULL,
                             payloadOut, normalOut);
        return;
    }
    payloadOut = reconstructed;
    normalOut = reconstructedMeta;
}

float4 EFX_SSR_SampleTraceMeta(float2 uv)
{
    return tex2Dlod(EFX_SSR_HitNormalsPoint,
                    float4(EFX_ClampUV(uv), 0.0, 0.0));
}

float4 EFX_SSR_SampleTracePayload(float2 uv, out float4 hitMeta)
{
    // Every consumer reads the reconstructed full-resolution handoff.
    hitMeta = EFX_SSR_SampleTraceMeta(uv);
    return tex2Dlod(EFX_SSR_TemporalPoint,
                    float4(EFX_ClampUV(uv), 0.0, 0.0));
}

// Spatial filter. The shared helper uses fixed 3x3 offsets, so SSR scales
// tap spacing by Filter Radius to control the kernel footprint. A rotated
// eight-point ring distributes taps across the disc without an axis-aligned
// pattern. Coverage belongs in tap weights, not color: missed rays contribute
// neither radiance nor weight. The depth tolerance scales with receiver depth
// to protect near contact while remaining stable for distant receivers.
// ---------------------------------------------------------------------------
float3 EFX_SSR_SpatialFilter(float2 uv, float3 estimate,
                             float centerDepth, float radiusPixels, float strength,
                             float normalStop, float3 centerNormal)
{
    float3 result = estimate;
    if (!(strength <= 0.0))
    {
        const float2 px = ReShade::PixelSize * radiusPixels;
        const float3 centerN = centerNormal;
        const bool centerValid = dot(centerN, centerN) > 1.0e-6;
        float bilateralDepthThreshold = max(centerDepth * 0.02, 0.005);
        float3 accum = estimate;
        float weightSum = 1.0;
        float centerLuma = EFX_Luma(estimate);
        float lumaSum = centerLuma;
        float lumaSquaredSum = centerLuma * centerLuma;
        [unroll] for (int tap = 0; tap < 8; ++tap)
        {
            float angle = (float(tap) + 0.5) * 0.7853981634;
            float2 dir;
            sincos(angle, dir.y, dir.x);
            float2 sampleUV = EFX_ClampUV(uv + dir * px);
            float4 tapMeta;
            const float depthWeight = exp2(-abs(EFX_SampleDepth(sampleUV) - centerDepth)
                                            / bilateralDepthThreshold);
            float4 sampleData = EFX_SSR_SampleTracePayload(sampleUV, tapMeta);
            const float tapCoverage = saturate(sampleData.a);
            float3 delta = abs(sampleData.rgb - estimate);
            float weight = depthWeight * tapCoverage
                         / (1.0 + max(max(delta.x, delta.y), delta.z));
            if (normalStop > 0.0 && centerValid && all(abs(tapMeta.xy) <= 1.5))
                weight *= lerp(1.0, saturate(dot(centerN, EFX_RT_OctDecode(tapMeta.xy))), normalStop);
            accum += sampleData.rgb * weight;
            float sampleLuma = EFX_Luma(sampleData.rgb);
            lumaSum += sampleLuma * weight;
            lumaSquaredSum += sampleLuma * sampleLuma * weight;
            weightSum += weight;
        }
        float meanLuma = lumaSum / max(weightSum, EFX_EPSILON);
        float variance = max(lumaSquaredSum / max(weightSum, EFX_EPSILON) - meanLuma * meanLuma, 0.0);
        float varianceNeed = saturate(sqrt(variance) * 8.0);
        float adaptiveStrength = saturate(strength * lerp(0.5, 1.0, varianceNeed));
        result = lerp(estimate, accum / max(weightSum, EFX_EPSILON), adaptiveStrength);
    }
    return result;
}

// ===========================================================================

// The spatial filter follows the roughness the cores actually traced with:
// the mirror-only lineages' shared Roughness is compensated (their default
// traces pure mirrors), so a mirror is never filtered for a roughness it
// does not have. Filter Radius keeps its own scale in the kernel.
float EFX_SSR_FilterRoughness(float3 traceNormal)
{
    float roughness=saturate(EFX_SSR_Roughness+EFX_SSR_SurfaceRoughness*(1.0-abs(traceNormal.z)));
    if(EFX_SSR_Implementation==1||EFX_SSR_Implementation==2||EFX_SSR_Implementation==3||EFX_SSR_Implementation==5)
        roughness=saturate((roughness-SSR_ROUGHNESS_SHARED_DEFAULT)/(1.0-SSR_ROUGHNESS_SHARED_DEFAULT));
    return roughness;
}
float EFX_SSR_RoughFilterKernelPixels(float receiverDepth,float filterRoughness)
{
    const float boundary=EFX_SSR_ReceiverBoundary(EFX_SSR_Implementation);
    const float halfBoundary=max(boundary*0.5,1.0e-4);
    const float depthWiden=1.0+3.0*saturate((receiverDepth-halfBoundary)/halfBoundary);
    return clamp((2.5*filterRoughness+2.0*EFX_SSR_FilterRadius)*depthWiden,0.0,8.0);
}
float EFX_SSR_RoughFilterStrength(float filterRoughness)
{
    return saturate(0.25+0.75*saturate(filterRoughness*2.0));
}
int EFX_SSR_ResolveRoughResolution(bool frameworkActive)
{
    int frameworkResolution=0;
    if(frameworkActive&&EFX_SSR_RoughResolution==EFX_KERNEL_RESOLUTION_GLOBAL)
        frameworkResolution=(int)EFX_Kernel_Texel(8).y;
    return EFX_Kernel_Resolution(EFX_SSR_RoughResolution,frameworkActive,frameworkResolution);
}

/* Reconstruct premultiplied filtered radiance with depth-range and receiver-normal guidance. */
float4 EFX_SSR_BilateralUpsampleRough(float2 uv,float receiverDepth,
    sampler2D coarseRadiance,sampler2D coarseGuide,float2 coarseTexel,
    float depthThreshold,float normalStop)
{
    const float2 p=uv/max(coarseTexel,EFX_EPSILON.xx)-0.5;
    const float2 lo=floor(p),f=frac(p);
    const float2 c=(lo+0.5)*coarseTexel;
    const float2 u00=EFX_ClampUV(c),u10=EFX_ClampUV(c+float2(coarseTexel.x,0.0));
    const float2 u01=EFX_ClampUV(c+float2(0.0,coarseTexel.y)),u11=EFX_ClampUV(c+coarseTexel);
    const float4 c00=tex2Dlod(coarseRadiance,float4(u00,0.0,0.0));
    const float4 c10=tex2Dlod(coarseRadiance,float4(u10,0.0,0.0));
    const float4 c01=tex2Dlod(coarseRadiance,float4(u01,0.0,0.0));
    const float4 c11=tex2Dlod(coarseRadiance,float4(u11,0.0,0.0));
    const float4 g00=tex2Dlod(coarseGuide,float4(u00,0.0,0.0));
    const float4 g10=tex2Dlod(coarseGuide,float4(u10,0.0,0.0));
    const float4 g01=tex2Dlod(coarseGuide,float4(u01,0.0,0.0));
    const float4 g11=tex2Dlod(coarseGuide,float4(u11,0.0,0.0));
    float4 w=float4((1.0-f.x)*(1.0-f.y),f.x*(1.0-f.y),(1.0-f.x)*f.y,f.x*f.y);
    const float threshold=max(depthThreshold,1.0e-4),depthScale=max(receiverDepth,0.05);
    w*=float4(EFX_Upsample_DepthWeight(g00.r,receiverDepth,threshold),
              EFX_Upsample_DepthWeight(g10.r,receiverDepth,threshold),
              EFX_Upsample_DepthWeight(g01.r,receiverDepth,threshold),
              EFX_Upsample_DepthWeight(g11.r,receiverDepth,threshold));
    w*=exp2(-float4(g00.a,g10.a,g01.a,g11.a)/(depthScale*threshold));
    if(normalStop>0.0)
    {
        const float4 centerMeta=EFX_SSR_SampleTraceMeta(uv);
        if(all(abs(centerMeta.xy)<=1.5))
        {
            const float3 centerNormal=EFX_RT_OctDecode(centerMeta.xy);
            const float2 px=ReShade::PixelSize;
            const float4 n00=EFX_SSR_SampleTraceMeta(u00+g00.gb*px);
            const float4 n10=EFX_SSR_SampleTraceMeta(u10+g10.gb*px);
            const float4 n01=EFX_SSR_SampleTraceMeta(u01+g01.gb*px);
            const float4 n11=EFX_SSR_SampleTraceMeta(u11+g11.gb*px);
            if(all(abs(n00.xy)<=1.5))w.x*=lerp(1.0,saturate(dot(centerNormal,EFX_RT_OctDecode(n00.xy))),normalStop);
            if(all(abs(n10.xy)<=1.5))w.y*=lerp(1.0,saturate(dot(centerNormal,EFX_RT_OctDecode(n10.xy))),normalStop);
            if(all(abs(n01.xy)<=1.5))w.z*=lerp(1.0,saturate(dot(centerNormal,EFX_RT_OctDecode(n01.xy))),normalStop);
            if(all(abs(n11.xy)<=1.5))w.w*=lerp(1.0,saturate(dot(centerNormal,EFX_RT_OctDecode(n11.xy))),normalStop);
        }
    }
    const float sum=w.x+w.y+w.z+w.w;
    float4 result=float4(0.0,0.0,0.0,-1.0);
    if(!(sum<1.0e-4))
        result=(c00*w.x+c10*w.y+c01*w.z+c11*w.w)/sum;
    return result;
}
float4 EFX_SSR_BuildRoughDepthGuide(float4 pos,float2 uv,bool quarter)
{
    const int footprint=quarter?4:2;
    const float2 px=ReShade::PixelSize;
    const int2 base=(int2)pos.xy*footprint;
    float minimumDepth=1.0,maximumDepth=0.0;
    float2 representativeOffset=0.0.xx;
    // Both Half and Quarter variants share this helper; a rolled fixed
    // 4x4 loop avoids duplicating the depth-guide body in each permutation.
    [loop]for(int y=0;y<4;++y)
    {
        [loop]for(int x=0;x<4;++x)
        {
            if(x<footprint&&y<footprint)
            {
                const int2 pixel=min(base+int2(x,y),int2(BUFFER_WIDTH-1,BUFFER_HEIGHT-1));
                const float2 sampleUV=EFX_ClampUV((float2(pixel)+0.5)*px);
                const float d=EFX_SampleDepth(sampleUV);
                maximumDepth=max(maximumDepth,d);
                if(d<minimumDepth){minimumDepth=d;representativeOffset=(sampleUV-uv)/px;}
            }
        }
    }
    return float4(minimumDepth,representativeOffset,max(maximumDepth-minimumDepth,0.0));
}
void EFX_SSR_RoughFilterEstimatePS(float4 pos:SV_Position,float2 uv:TEXCOORD,
    out float4 guideOut:SV_Target0,out float4 radianceOut:SV_Target1,bool quarter)
{
    // The guide and radiance targets are valid even on every early-out path.
    guideOut = float4(1.0, 0.0, 0.0, 1.0);
    radianceOut = 0.0.xxxx;
    const int requested=quarter?EFX_KERNEL_RESOLUTION_QUARTER:EFX_KERNEL_RESOLUTION_HALF;
    const float4 fw0=EFX_Kernel_Texel(0),fw2=EFX_Kernel_Texel(2);
    const bool fwActive=EFX_Kernel_FrameworkActive(fw0,EFX_SSR_FrameCount);
    const int debugMode=EFX_SSR_DebugMode(fwActive, fw2);
    if(EFX_SSR_ResolveRoughResolution(fwActive)!=requested||debugMode!=0
       ||EFX_SSR_Strength<=0.0||EFX_SSR_Intensity<=0.0)
    {guideOut=float4(1.0,0.0,0.0,1.0);radianceOut=0.0.xxxx;return;}
    guideOut=EFX_SSR_BuildRoughDepthGuide(pos,uv,quarter);
    const float2 sampleUV=EFX_ClampUV(uv+guideOut.gb*ReShade::PixelSize);
    const float receiverDepth=EFX_SampleDepth(sampleUV);
    float4 traceMeta;
    const float4 source=EFX_SSR_SampleTracePayload(sampleUV,traceMeta);
    if(source.a<=1.0e-5){radianceOut=0.0.xxxx;return;}
    const float3 centerNormal=all(abs(traceMeta.xy)<=1.5)?EFX_RT_OctDecode(traceMeta.xy):0.0.xxx;
    const float filterRoughness=EFX_SSR_FilterRoughness(centerNormal);
    const float kernelPixels=EFX_SSR_RoughFilterKernelPixels(receiverDepth,filterRoughness);
    if(kernelPixels<=0.4){radianceOut=0.0.xxxx;return;}
    const float3 filtered=EFX_SSR_SpatialFilter(sampleUV,source.rgb,receiverDepth,kernelPixels,
        EFX_SSR_RoughFilterStrength(filterRoughness),EFX_SSR_NormalAwareFilter, centerNormal);
    radianceOut=float4(filtered*source.a,source.a);
}
void EFX_SSR_RoughFilterHalfPS(float4 pos:SV_Position,float2 uv:TEXCOORD,
    out float4 guideOut:SV_Target0,out float4 radianceOut:SV_Target1)
{EFX_SSR_RoughFilterEstimatePS(pos,uv,guideOut,radianceOut,false);}
void EFX_SSR_RoughFilterQuarterPS(float4 pos:SV_Position,float2 uv:TEXCOORD,
    out float4 guideOut:SV_Target0,out float4 radianceOut:SV_Target1)
{EFX_SSR_RoughFilterEstimatePS(pos,uv,guideOut,radianceOut,true);}

// Composite pass: Fresnel (per-implementation F0) + Intensity + conservation
// blend, routed through EFX_CompositeMasked with Strength as the opacity.
// ===========================================================================
float4 EFX_SSR_CompositeBody(float4 pos, float2 uv)
{
    float4 src = EFX_SampleColor(uv);
    float4 EFX_FW0 = EFX_Kernel_Texel(0);
    float4 EFX_FW1 = EFX_Kernel_Texel(1);
    float4 EFX_FW2 = EFX_Kernel_Texel(2);
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_SSR_FrameCount);
    const EFX_DepthState depthState = EFX_Kernel_DepthState(EFX_SSR_OverrideDepth, EFX_SSR_DepthLayer, EFX_SSR_DepthNear, EFX_SSR_DepthFar, EFX_SSR_DepthCull, EFX_SSR_DepthAvailable, EFX_FWActive, EFX_FW0, EFX_FW1);
    const int blendMode = EFX_Kernel_PickI(EFX_SSR_OverrideBlend, EFX_SSR_Blend, EFX_FWActive, (int)EFX_FW2.x, EFX_KERNEL_BLEND_MODE);
    const float opacity = EFX_Kernel_PickF(EFX_SSR_OverrideBlend, EFX_SSR_Opacity, EFX_FWActive, EFX_FW2.y, EFX_KERNEL_OPACITY);
    const int debugMode = EFX_SSR_DebugMode(EFX_FWActive, EFX_FW2);
    // Collapse diagnostics during screenshot capture before resolving any
    // optional diagnostic-only control state.
    // The framework grain pair is never consumed here: local grain uses
    // local controls, and override-off processing is already full-screen.
    float4 EFX_FW10 = 0.0.xxxx;
    float4 EFX_FW11 = 0.0.xxxx;
    // Texel 4 feeds the override-off shared preview AND the local override's
    // Global sampling entry (the resolver's two-hop reads the framework
    // sampling tier from texel 4.w in that combination, so zeroing it would
    // silently demote the local Global entry to the Performance tier). Texel
    // 5 is never consumed under the override (every texel-5 field routes to
    // the local controls). The EFX_FWActive term keeps both fetches off when
    // the framework is not running (the resolver falls back to the shipped
    // defaults either way).
    const bool ddLocalGlobalSampling = EFX_SSR_OverrideDD && EFX_FWActive
        && clamp(EFX_SSR_DebandSampling, 0, EFX_QUALITY_GLOBAL) == EFX_QUALITY_GLOBAL;
    const bool ddNeedsFramework = !EFX_SSR_OverrideDD && EFX_FWActive
        && (debugMode >= 7 && debugMode <= 9);
    float4 EFX_FW4 = (ddNeedsFramework || ddLocalGlobalSampling)
                   ? EFX_Kernel_Texel(4) : 0.0.xxxx;
    float4 EFX_FW5 = ddNeedsFramework ? EFX_Kernel_Texel(5) : 0.0.xxxx;
    const EFX_GrainState grainState = EFX_Kernel_GrainState(EFX_SSR_OverrideGrain, EFX_SSR_Grain, EFX_SSR_GrainAmount, EFX_SSR_GrainSize,
                                                            EFX_SSR_GrainAnchor, EFX_SSR_GrainShadowReach, EFX_SSR_GrainHighlightReach,
                                                            EFX_SSR_GrainDecorrelation, EFX_SSR_GrainAnimationSpeed, EFX_FWActive, EFX_FW10, EFX_FW11);
    const EFX_DebandDitherState ddState = EFX_Kernel_DebandDitherState(EFX_SSR_OverrideDD, EFX_SSR_DebandMode, EFX_SSR_DebandStrength, EFX_SSR_DebandThreshold, EFX_SSR_DebandSampling, EFX_SSR_DitherMode, EFX_SSR_DitherStrength, EFX_SSR_OutputBitDepth, EFX_FWActive, EFX_FW4, EFX_FW5, (int)EFX_FW2.z);
    const float receiverDepth = EFX_SampleDepth(uv);
    float4 traceMeta;
    const float4 stored = EFX_SSR_SampleTracePayload(uv, traceMeta);
    if (debugMode == 6) return float4(stored.rgb, 1.0);

    float3 payload = stored.rgb;
    float region = stored.a;
    float3 rawColor = src.rgb;
    float compositeWeight = 0.0;
    if (region > 0.0)
    {
        const float depth = receiverDepth;
        // The spatial filter is shared by all implementations. Filter Radius
        // controls tap spacing independently of Roughness, which controls the
        // filter blend. A zero radius returns the center sample without taps.
        // The traced roughness broadens the spatial filter to smooth the fixed
        // per-pixel ray pattern when temporal accumulation is disabled. Filter Radius
        // adds an independent user scale; both controls remain neutral at zero.
        // Distant receivers correlate with distant hits, and distant hits
        // jump more pixels per camera delta. Widen the kernel with receiver
        // depth so distant reflections get spatially stabilized without
        // forcing the user to raise Roughness or FilterRadius globally.
        const float3 filterNormal = all(abs(traceMeta.xy) <= 1.5) ? EFX_RT_OctDecode(traceMeta.xy) : 0.0.xxx;
        const float filterRoughness = EFX_SSR_FilterRoughness(filterNormal);
        const float kernelPixels = EFX_SSR_RoughFilterKernelPixels(depth, filterRoughness);
        if (kernelPixels > 0.4)
        {
            float4 coarseFiltered=float4(0.0,0.0,0.0,-1.0);
            const int roughResolution=EFX_SSR_ResolveRoughResolution(EFX_FWActive);
            if(debugMode==0&&roughResolution==EFX_KERNEL_RESOLUTION_HALF)
            {
                const float2 coarseTexel=rcp(float2((BUFFER_WIDTH+1)/2,(BUFFER_HEIGHT+1)/2));
                coarseFiltered=EFX_SSR_BilateralUpsampleRough(uv,depth,
                    EFX_SSR_HalfRoughRadiancePoint,EFX_SSR_HalfRoughGuidePoint,
                    coarseTexel,0.02,EFX_SSR_NormalAwareFilter);
            }
            else if(debugMode==0&&roughResolution==EFX_KERNEL_RESOLUTION_QUARTER)
            {
                const float2 coarseTexel=rcp(float2((BUFFER_WIDTH+3)/4,(BUFFER_HEIGHT+3)/4));
                coarseFiltered=EFX_SSR_BilateralUpsampleRough(uv,depth,
                    EFX_SSR_QuarterRoughRadiancePoint,EFX_SSR_QuarterRoughGuidePoint,
                    coarseTexel,0.02,EFX_SSR_NormalAwareFilter);
            }
            if(coarseFiltered.a>1.0e-4)payload=coarseFiltered.rgb/coarseFiltered.a;
            else
            {
                const float3 traceNormal = all(abs(traceMeta.xy)<=1.5)
                    ? EFX_RT_OctDecode(traceMeta.xy) : 0.0.xxx;
                payload=EFX_SSR_SpatialFilter(uv,payload,depth,kernelPixels,
                    EFX_SSR_RoughFilterStrength(filterRoughness),EFX_SSR_NormalAwareFilter, traceNormal);
            }
        }
        if (dot(payload, payload) > 0.0)
        {
            float depthFade = EFX_SSR_CompositeDepthFade(EFX_SSR_Implementation, depth);

            // Unified Base Reflectivity: the six implementations share

            // Fresnel term on top of their cores' own falloff - now receive the
            // shared Schlick term as well.
            float f0 = saturate(EFX_SSR_F0);
            const float4 EFX_FW7Fov = (EFX_FWActive && EFX_SSR_FOVSource == 0)
                ? EFX_Kernel_Texel(7) : 0.0.xxxx;
            float tanV, tanH;
            EFX_SSR_CameraTangentPair(EFX_FWActive, EFX_FW7Fov.z, tanV, tanH);
            float nearRatio = EFX_SSR_MetricToNormalizedDepth(SSR_NEAR_PLANE);
            float diffRatio = 1.0 - nearRatio;
            float3 surfacePos = EFX_SSR_UVToViewSpace(uv, depth, tanV, tanH, nearRatio, diffRatio);
            float3 viewDir = EFX_SafeNormalize(-surfacePos);
            float3 normal = EFX_SSR_ReconstructNormal(uv, depth, tanV, tanH, nearRatio, diffRatio);
            float NdotV = saturate(dot(normal, viewDir));
            // Fresnel: one shared Schlick term for every implementation.
            //   fresnel = f0 + (1 - f0) * pow(1 - NdotV, exponent)
            // The Glossy Blend port keeps its lineage's roughness-lerped exponent,
            // so rough glossy surfaces keep full-strength Fresnel; every other
            // implementation uses the Reflection Exponent slider directly. The

            float fresnelExponent = max(EFX_SSR_FresnelExponent, 1.0);
            if (EFX_SSR_Implementation == 4)
                fresnelExponent = lerp(SSR_GLOSSY_FRESNEL_EXPONENT, 0.0, saturate(EFX_SSR_Roughness));
            // Keep the Fresnel base positive so the zero-exponent case is
            // defined at maximum roughness and NdotV = 1:
            // pow(epsilon, 0) evaluates to 1 without producing NaN.
            float fresnel = f0 + (1.0 - f0) * pow(max(1.0 - NdotV, 1.0e-6), fresnelExponent);
            // Opt-in multi-scatter compensation (Fdez-Aguera 2019): the
            // single-scatter Schlick term drops the energy of repeated
            // microfacet bounces. The closed form adds it back from the
            // directionally averaged Fresnel; 0 skips the branch entirely.
            if (EFX_SSR_MultiScatter > 0.0)
            {
                float fresnelAvg = f0 + (1.0 - f0) / 21.0;
                float fresnelMS = (fresnelAvg * fresnelAvg * (1.0 - fresnel))
                    / max(1.0 - fresnelAvg * (1.0 - fresnel), EFX_EPSILON);
                fresnel = saturate(fresnel + fresnelMS * saturate(EFX_SSR_MultiScatter));
            }

            // The layer is the reflection itself (unmasked radiance x Intensity x
            // the implementation's own depth fade); `fresnel` moves into the blend
            // weight below.
            float3 spec = payload * EFX_SSR_Intensity * depthFade;
            // The conservative-DDA reference's merging coefficients: intensity x
            // (1 - brightness) x roughness damping x the orientation bias. Bright
            // surfaces reflect less (the white-on-white blowout guard), rough
            // surfaces reflect less, and up-screen/toward-camera receivers get the
            // preferred orientation's bias - the reference's own three dials at
            // their shipped values (0.5, 0.5).
            if (EFX_SSR_Implementation == 5)
            {
                float baseLuma = EFX_Luma(src.rgb);
                float2 rtf = tex2Dlod(EFX_SSR_RTFPoint, float4(EFX_ClampUV(uv), 0.0, 0.0)).xy;
                float rCoef = lerp(1.0, saturate(1.0 - rtf.y * 10.0), SSR_CONSERVATIVE_MERGING_ROUGHNESS);
                float oCoefRaw = saturate(dot(normal, SSR_CONSERVATIVE_PREFERRED_ORIENTATION));
                float o = SSR_CONSERVATIVE_MERGING_ORIENTATION;
                float oCoef = (1.0 - o) + lerp(1.0, oCoefRaw, o) * o;
                spec *= (1.0 - saturate(baseLuma)) * rCoef * oCoef;
            }
            // The reflected sample is a frame colour, so the layer belongs in the
            // display range: compress only the headroom above white (values at or
            // below 1 untouched) so Intensity still lifts a dim reflection without
            // turning a bright one into a bloom.
            float3 overWhite = max(spec - 1.0, 0.0);
            spec = min(spec, 1.0) + overWhite / (1.0 + overWhite);

            // Blend by the reflection layer's own magnitude so the composite
            // preserves the source contribution:
            //   lerp(src, spec / c, c) = src * (1 - c) + spec
            //   c = saturate(peak(spec)).
            // A zero-magnitude layer therefore leaves the source unchanged,
            // while a dark reflection cannot replace the receiver.
            float specPeak = max(spec.r, max(spec.g, spec.b));
            float conservation = saturate(specPeak);
            compositeWeight = saturate(region * fresnel) * conservation;
            rawColor = (conservation > 1.0e-4) ? spec * rcp(conservation) : spec;
        }
    }
    float4 raw = float4(rawColor, src.a);

    // compositeWeight is the final reflection contribution mask: it combines
    // the receiver-depth region, trace coverage, Fresnel response and reflected
    // radiance magnitude. It is passed to the composite exactly once and also
    // scopes local post-processing to pixels where reflections contribute.
    float effectiveOpacity = saturate(opacity * EFX_SSR_Strength);
    // Keep grain synthesis lazy on misses. The composite's contribution mask
    // applies the spatial fade once, so the delta receives only a binary
    // active-pixel gate rather than a second proportional scale.
    float3 grainDelta = EFX_Kernel_FilmGrainDelta(EFX_SSR_OverrideGrain, grainState, pos.xy, raw.rgb,
                                                   compositeWeight > 0.0 ? 1.0 : 0.0, EFX_SSR_Timer * 0.001, debugMode);
    float4 finalColor = EFX_CompositeMasked(src, raw, blendMode, effectiveOpacity, compositeWeight, grainDelta);

    if (debugMode != 6)
    {
        if (EFX_SSR_OverrideDD)
        {
            // The shared scoped kernel exits before neighborhood sampling when
            // the reflection contribution is zero, and blends the local result
            // only within the contribution mask.
            finalColor = EFX_Kernel_DebandDitherScoped(finalColor, uv, pos.xy, ddState,
                                                        debugMode, 7, saturate(compositeWeight));
        }
        else if (debugMode >= 7 && debugMode <= 9)
        {
            // Override OFF + shared Debanding & Dithering diagnostic
            // view: render the on-demand preview of the resolved (global)
            // systems. The global application itself lives in the framework's
            // full-screen DebandDither pass, which covers the entire frame
            // exactly once before any EchelonFX effect runs - the composite
            // passes through untouched here, so the shared settings are never
            // applied a second time.
            finalColor = EFX_Kernel_DebandDither(finalColor, uv, pos.xy, ddState, debugMode, 7);
        }
        // Override OFF, normal output: inherits the framework's full-screen
        // debanding & dithering application (no per-effect re-application).
    }
    return EFX_DebugOutput(src, raw, finalColor, debugMode, 0.0.xxx, uv, EFX_FWActive,
                           depthState.layer, depthState.nearBound, depthState.farBound, depthState.cull, depthState.usable);
}

// ===========================================================================
// Store pass: publish the resolved payload into the frame-tagged history.
// ===========================================================================
float4 EFX_SSR_StorePS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    float4 EFX_FW0 = EFX_Kernel_Texel(0);
    float4 EFX_FW1 = EFX_Kernel_Texel(1); // contractually mandated uniform trio
    float4 EFX_FW2 = EFX_Kernel_Texel(2);
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_SSR_FrameCount);
    const int debugMode = EFX_SSR_DebugMode(EFX_FWActive, EFX_FW2);
    const float tag = EFX_FrameTag(EFX_SSR_FrameCount);

    // With no contribution, publish an invalid history record directly.
    // This is bit-equivalent to the later stored.a <= 0 path and avoids both
    // the depth read and trace-payload fetch; diagnostic view 6 remains intact.
    if (debugMode != 6
        && (EFX_SSR_Strength <= 0.0 || EFX_SSR_Intensity <= 0.0))
    {
        return float4(0.0, 0.0, 0.0, -(tag + 1.0));
    }

    float depth = EFX_SampleDepth(uv);
    if (depth >= EFX_SSR_ReceiverBoundary(EFX_SSR_Implementation))
        return float4(0.0, 0.0, 0.0, -(tag + 1.0));

    float4 traceMeta;
    float4 stored = EFX_SSR_SampleTracePayload(uv, traceMeta);
    // Same-depth ghost clamp (the shared EFX_RT_TemporalStoreClamp). The 0.0001
    // floor marks valid history data so a fully-dark reflection keeps a nonzero
    // seed for the temporal blend (a zero seed would stay permanently dark).
    // The neighborhood clamp shapes payload that a LATER frame consumes
    // through the temporal blend; with Temporal Accumulation off (or a zero
    // History Weight) the blend weight is exactly 0 and the nine-tap clamp is
    // dead work on every pixel, so the verbatim form is stored instead. The
    // GI cross-effect bounce reads this history as a bus and bounds the
    // payload on its own side, so it never relies on the clamp.
    // Bypassed pixels (sky, out of range, Strength 0, Surface-Target gated)
    // and diagnostic frames join the guard: their stored payload is discarded
    // and the tag poisoned below, so the clamp is equally unobservable there
    // (AO's store pass guards the same way).
    float3 storedPayload = (EFX_SSR_UseMotionHistory && EFX_SSR_HistoryWeight > 0.0
                            && stored.a > 0.0 && debugMode != 6)
        ? max(EFX_RT_TemporalStoreClamp(stored.rgb, uv, EFX_SSR_TemporalPoint, EFX_SSR_HistoryClamp), 0.0001)
        : max(stored.rgb, 0.0001);
    // Diagnostic frames and bypassed pixels (sky, out of range, Strength 0,
    // Surface-Target gated) poison the tag AND publish a zero payload, so no
    // diagnostic or stale value can leak into the GI bounce reader.
    return float4((debugMode == 6 || stored.a <= 0.0) ? 0.0.xxx : storedPayload,
                  (debugMode == 6 || stored.a <= 0.0) ? -(tag + 1.0) : tag);
}
float3 EFX_SSR_USRRNormalAt(float2 uv, out float2 hitUV)
{
    const float4 metadata = EFX_SSR_SampleTraceMeta(uv);
    hitUV = metadata.zw;
    float3 normal = 0.0.xxx;
    if (!any(abs(metadata.xy) > 1.5))
        normal = EFX_RT_OctDecode(metadata.xy);
    return normal;
}

float4 EFX_SSR_USRRLayerPS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    // The final composite always consumes Current.rgb, even when the
    // Framework control block is absent. Keep building the current-frame
    // contribution from the Kernel's local fallback settings; the alpha
    // channel below only marks it eligible for Framework reservoir reuse.
    const float4 fw0 = EFX_Kernel_Texel(0);
    const bool frameworkActive = EFX_Kernel_FrameworkActive(fw0, EFX_SSR_FrameCount);
    const float4 finalEffect = EFX_SSR_CompositeBody(pos, uv);
    const float4 source = EFX_SampleColor(uv);
    const float3 contribution = finalEffect.rgb - source.rgb;
    const float4 fw2 = EFX_Kernel_Texel(2);
    const int debugMode = EFX_SSR_DebugMode(frameworkActive, fw2);
    const bool localGrainActive = EFX_SSR_OverrideGrain
        && EFX_SSR_Grain > 0 && EFX_SSR_GrainAmount > 0.0;
    const bool localDDActive = EFX_SSR_OverrideDD
        && ((EFX_SSR_DebandMode > 0 && EFX_SSR_DebandStrength > 0.0)
            || (EFX_SSR_DitherMode > 0 && EFX_SSR_DitherStrength > 0.0));
    const bool localPostProcess = localGrainActive || localDDActive;
    const float valid = (frameworkActive && debugMode == 0 && !localPostProcess
                         && dot(contribution, contribution) > 1.0e-10) ? 1.0 : 0.0;
    return float4(contribution, valid);
}

void EFX_SSR_USRRResolvePS(float4 pos : SV_Position, float2 uv : TEXCOORD,
                           out float4 reservoirState : SV_Target0,
                           out float weightSum : SV_Target1)
{
    const float4 current = tex2Dlod(EFX_USRR_CurrentPoint, float4(EFX_ClampUV(uv), 0.0, 0.0));
    const float4 fw0 = EFX_Kernel_Texel(0);
    const bool frameworkActive = EFX_Kernel_FrameworkActive(fw0, EFX_SSR_FrameCount);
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
    if (centerDepth >= 0.99999)
    {
        reservoirState = float4(current.rgb, 1.0);
        weightSum = 1.0;
        return;
    }
    float2 currentHitUV;
    const float3 centerNormal = EFX_SSR_USRRNormalAt(uv, currentHitUV);
    float4 motion = 0.0.xxxx;
    bool motionPublished = false;
    if (settings0.y > 0.0 && EFX_SSR_CameraResponse > 0.0)
    {
        motionPublished = EFX_Motion_Published(EFX_SSR_FrameCount);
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
        previousReservoir = tex2Dlod(EFX_SSR_USRR_HistoryPoint, float4(previousUV, 0.0, 0.0));
        previousMeta = tex2Dlod(EFX_SSR_USRR_HistoryMetaPoint, float4(previousUV, 0.0, 0.0));
        previousNormal = EFX_USRR_DecodeNormal(tex2Dlod(
            EFX_SSR_USRR_HistoryNormalPoint, float4(previousUV, 0.0, 0.0)).rg);
        if (previousReservoir.a > 0.0)
        {
            bool sourceStable = all(currentHitUV >= 0.0) && all(currentHitUV <= 1.0);
            float2 expectedPreviousHitUV = float2(0.0, 0.0);
            if (sourceStable)
            {
                float4 hitMotion = EFX_Motion_Sample(currentHitUV);
                sourceStable = EFX_Motion_IsValid(hitMotion)
                    && EFX_Motion_Confidence(hitMotion) >= settings1.y
                    && EFX_Motion_ReprojectionInFrame(currentHitUV, hitMotion, expectedPreviousHitUV);
            }
            if (sourceStable)
            {
                float2 previousHitUV = tex2Dlod(EFX_SSR_HitHistoryPoint,
                    float4(previousUV, 0.0, 0.0)).rg;
                const float2 previousHitMeta = previousMeta.gb;
                int previousFrame = EFX_PreviousFrameIndex(EFX_SSR_FrameCount);
                bool previousHitFresh = abs(previousHitMeta.x - EFX_FrameTag(previousFrame)) < 0.25
                    && abs(previousHitMeta.y - EFX_FrameEpoch(previousFrame)) < 0.25;
                float2 hitErrorPixels = (previousHitUV - expectedPreviousHitUV)
                    * float2((float)BUFFER_WIDTH, (float)BUFFER_HEIGHT);
                sourceStable = previousHitFresh
                    && all(previousHitUV >= 0.0) && all(previousHitUV <= 1.0)
                    && dot(hitErrorPixels, hitErrorPixels)
                       <= SSR_HIT_REPROJECTION_TOLERANCE_PIXELS * SSR_HIT_REPROJECTION_TOLERANCE_PIXELS;
            }
            if (!sourceStable)
            {
                previousReservoir = 0.0.xxxx;
                previousMeta = 0.0.xxxx;
                previousNormal = 0.0.xxx;
            }
        }
    }

    float4 leftSample = 0.0.xxxx, rightSample = 0.0.xxxx;
    float4 upSample = 0.0.xxxx, downSample = 0.0.xxxx;
    float leftDepth = 1.0, rightDepth = 1.0, upDepth = 1.0, downDepth = 1.0;
    float3 leftNormal = 0.0.xxx, rightNormal = 0.0.xxx;
    float3 upNormal = 0.0.xxx, downNormal = 0.0.xxx;
    float2 leftHitUV = float2(-1.0, -1.0), rightHitUV = float2(-1.0, -1.0);
    float2 upHitUV = float2(-1.0, -1.0), downHitUV = float2(-1.0, -1.0);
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
                leftNormal = EFX_SSR_USRRNormalAt(leftUV, leftHitUV);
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
                rightNormal = EFX_SSR_USRRNormalAt(rightUV, rightHitUV);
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
                upNormal = EFX_SSR_USRRNormalAt(upUV, upHitUV);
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
                downNormal = EFX_SSR_USRRNormalAt(downUV, downHitUV);
            }
        }
    }

    reservoirState = EFX_USRR_ResolveCandidates(
        current, uv, EFX_SSR_FrameCount, centerDepth, centerNormal,
        previousReservoir, previousMeta, previousNormal, motion, motionPublished,
        leftSample, leftDepth, leftNormal, rightSample, rightDepth, rightNormal,
        upSample, upDepth, upNormal, downSample, downDepth, downNormal,
        settings0, settings1, true, true, weightSum);
}

float4 EFX_SSR_USRRCompositePS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    const float4 source = EFX_SampleColor(uv);
    const float4 current = tex2Dlod(EFX_USRR_CurrentPoint, float4(EFX_ClampUV(uv), 0.0, 0.0));
    float3 contribution = current.rgb;
    const float4 fw0 = EFX_Kernel_Texel(0);
    const bool frameworkActive = EFX_Kernel_FrameworkActive(fw0, EFX_SSR_FrameCount);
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

void EFX_SSR_USRRStorePS(float4 pos : SV_Position, float2 uv : TEXCOORD,
                         out float4 historyOut : SV_Target0,
                         out float4 metaOut : SV_Target1,
                         out float2 normalOut : SV_Target2,
                         out float2 hitHistoryOut : SV_Target3)
{
    const float tag = EFX_FrameTag(EFX_SSR_FrameCount);
    const float epoch = EFX_FrameEpoch(EFX_SSR_FrameCount);

    // The final store runs after all temporal readers. Reuse this trace payload
    // and its metadata to publish reflected-hit UV alongside the USRR history.
    float4 traceMeta;
    const float4 tracePayload = EFX_SSR_SampleTracePayload(uv, traceMeta);
    const float2 receiverHitUV = traceMeta.zw;
    const float3 receiverNormal = any(abs(traceMeta.xy) > 1.5)
        ? 0.0.xxx : EFX_RT_OctDecode(traceMeta.xy);
    const float currentHistoryTag = tex2Dlod(EFX_RT_ReflectionHistoryPoint,
        float4(EFX_ClampUV(uv), 0.0, 0.0)).a;
    const bool currentHistoryFresh = abs(currentHistoryTag - tag) < 0.25;
    const bool validHit = EFX_SSR_FrameCount > 0 && tracePayload.a > 0.0
        && currentHistoryFresh && all(receiverHitUV >= 0.0)
        && all(receiverHitUV <= 1.0);
    hitHistoryOut = validHit ? receiverHitUV : float2(-1.0, -1.0);
    const float4 current = tex2Dlod(EFX_USRR_CurrentPoint, float4(EFX_ClampUV(uv), 0.0, 0.0));
    const float4 state = tex2Dlod(EFX_USRR_ResolvedPoint, float4(EFX_ClampUV(uv), 0.0, 0.0));
    const float weight = tex2Dlod(EFX_USRR_WeightsPoint, float4(EFX_ClampUV(uv), 0.0, 0.0)).r;
    const float4 fw0 = EFX_Kernel_Texel(0);
    const bool frameworkActive = EFX_Kernel_FrameworkActive(fw0, EFX_SSR_FrameCount);
    const float4 settings0 = frameworkActive ? EFX_Kernel_Texel(13) : 0.0.xxxx;
    const float depth = EFX_SampleDepth(uv);
    const bool valid = EFX_SSR_FrameCount > 0 && frameworkActive && settings0.x > 0.5
        && current.a > 0.0 && state.a > 0.0 && weight > 0.0
        && depth < 0.99999 && dot(receiverNormal, receiverNormal) > 1.0e-4;
    // Keep the generation stamp current even when the reservoir is invalid.
    // A zero payload and zero interface version still reject reservoir reuse;
    // the tag and epoch also validate reflected-hit UV history.
    if (!valid)
    {
        historyOut = 0.0.xxxx;
        metaOut = float4(0.0, tag, epoch, 0.0);
        normalOut = float2(2.0, 2.0);
        return;
    }
    historyOut = float4(state.rgb, weight);
    metaOut = float4(depth, tag, epoch, EFX_USRR_EncodeHistoryMeta(state.a));
    normalOut = EFX_USRR_EncodeNormal(receiverNormal);
}

technique EchelonFX_Reflections <
    enabled = false;
    ui_label = "EchelonFX | Reflections";
    ui_tooltip =
        "****************************************************************\n"
        "*                                                              *\n"
        "*                   EchelonFX | Reflections                    *\n"
        "*                                                              *\n"
        "****************************************************************\n"
        "\n"
        "Description:\n"
        "Reconstructs reflections by tracing visible scene depth and\n"
        "color with selectable traversal and rough-surface methods.\n"
        "\n"
        "Implementations:\n"
        "1. Linear Trace SSR: Uses a deterministic linear depth march.\n"
        "\n"
        "2. Exponential Trace SSR: Increases the spacing between depth\n"
        "   steps.\n"
        "\n"
        "3. Stochastic SSR: Samples visible surface directions using a\n"
        "   GGX visible-normal distribution.\n"
        "\n"
        "4. Adaptive Thickness SSR: Adapts the hit-search thickness\n"
        "   during traversal.\n"
        "\n"
        "5. Glossy Blend SSR: Supports broader reflection lobes on\n"
        "   rough surfaces.\n"
        "\n"
        "6. Hi-Z Conservative SSR: Traverses a per-effect hierarchical\n"
        "   min-depth pyramid.\n"
        "\n"
        "Usage:\n"
        "Requires scene color and usable depth. Screen-space\n"
        "reflections cannot show hidden or off-screen geometry.\n"
        "Temporal reuse requires valid motion data.\n"
        "\n"
        "****************************************************************";
    ui_category_order = "Reflections\0Blending\0Film Grain\0Depth Buffer\0Adaptive Sampling\0Motion Vectors\0Debanding & Dithering\0Debug\0";
>
{
    pass SSRThickness    { VertexShader = PostProcessVS; PixelShader = EFX_SSR_RTFPS;      RenderTarget0 = EFX_SSR_RTF; RenderTarget1 = EFX_SSR_HiZMip0; }
    pass SSRHiZReduceMip1 { VertexShader = PostProcessVS; PixelShader = EFX_SSR_ReduceHiZMip1PS; RenderTarget = EFX_SSR_HiZMip1; }
    pass SSRHiZReduceMip2 { VertexShader = PostProcessVS; PixelShader = EFX_SSR_ReduceHiZMip2PS; RenderTarget = EFX_SSR_HiZMip2; }
    pass SSRHiZReduceMip3 { VertexShader = PostProcessVS; PixelShader = EFX_SSR_ReduceHiZMip3PS; RenderTarget = EFX_SSR_HiZMip3; }
    pass SSRHiZReduceMip4 { VertexShader = PostProcessVS; PixelShader = EFX_SSR_ReduceHiZMip4PS; RenderTarget = EFX_SSR_HiZMip4; }
    pass SSRHiZReduceMip5 { VertexShader = PostProcessVS; PixelShader = EFX_SSR_ReduceHiZMip5PS; RenderTarget = EFX_SSR_HiZMip5; }
    pass SSREstimateHalf
    {
        VertexShader = PostProcessVS;
        PixelShader = EFX_SSR_EstimateHalfPS;
        RenderTarget0 = EFX_SSR_HalfDepthGuide;
        RenderTarget1 = EFX_SSR_HalfTemporal;
        RenderTarget2 = EFX_SSR_HalfHitNormals;
    }
    pass SSREstimateQuarter
    {
        VertexShader = PostProcessVS;
        PixelShader = EFX_SSR_EstimateQuarterPS;
        RenderTarget0 = EFX_SSR_QuarterDepthGuide;
        RenderTarget1 = EFX_SSR_QuarterTemporal;
        RenderTarget2 = EFX_SSR_QuarterHitNormals;
    }
    pass SSREstimate
    {
        VertexShader = PostProcessVS;
        PixelShader = EFX_SSR_EstimatePS;
        RenderTarget0 = EFX_SSR_Temporal;
        RenderTarget1 = EFX_SSR_HitNormals;
    }
    pass SSRRoughFilterHalf
    {
        VertexShader = PostProcessVS;
        PixelShader = EFX_SSR_RoughFilterHalfPS;
        RenderTarget0 = EFX_SSR_HalfRoughGuide;
        RenderTarget1 = EFX_SSR_HalfRoughRadiance;
    }
    pass SSRRoughFilterQuarter
    {
        VertexShader = PostProcessVS;
        PixelShader = EFX_SSR_RoughFilterQuarterPS;
        RenderTarget0 = EFX_SSR_QuarterRoughGuide;
        RenderTarget1 = EFX_SSR_QuarterRoughRadiance;
    }
    pass SSRUSRRLayer { VertexShader = PostProcessVS; PixelShader = EFX_SSR_USRRLayerPS; RenderTarget = EchelonFX_USRR_Current; }
    pass SSRStoreHistory { VertexShader = PostProcessVS; PixelShader = EFX_SSR_StorePS;      RenderTarget = EchelonFX_ReflectionHistory; }

    pass SSRUSRRResolve
    {
        VertexShader = PostProcessVS;
        PixelShader = EFX_SSR_USRRResolvePS;
        RenderTarget0 = EchelonFX_USRR_Resolved;
        RenderTarget1 = EchelonFX_USRR_Weights;
    }
    pass SSRUSRRComposite { VertexShader = PostProcessVS; PixelShader = EFX_SSR_USRRCompositePS; }
    pass SSRUSRRStore
    {
        VertexShader = PostProcessVS;
        PixelShader = EFX_SSR_USRRStorePS;
        RenderTarget0 = EchelonFX_SSR_USRR_History;
        RenderTarget1 = EchelonFX_SSR_USRR_HistoryMeta;
        RenderTarget2 = EchelonFX_SSR_USRR_HistoryNormal;
        RenderTarget3 = EFX_SSR_HitHistory;
    }

    // Final store: publish new USRR and reflected-hit histories only after the
    // temporal resolve and composite above have consumed the previous frame.

}
