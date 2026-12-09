/*=============================================================================

 _____     _          _             _______  __
| ____|___| |__   ___| | ___  _ __ |  ___\ \/ /
|  _| / __| '_ \ / _ \ |/ _ \| '_ \| |_   \  /
| |__| (__| | | |  __/ | (_) | | | |  _|  /  \
|_____\___|_| |_|\___|_|\___/|_| |_|_|   /_/\_\

This file is open-source and provided to the community "as is" without any express or implied warranties. It may be used and copied freely and without restriction.

===============================================================================

EchelonFX | Ambient Occlusion

Screen-space ambient occlusion with deterministic and opt-in ray-traced
estimators sharing the geometric controls (radius, depth falloff, bias)
and the response-shaping pair (luminance protection, source ambient
removal). Includes thickness-aware bitmask GTAO, HBAO+ and optional
screen-space shadow casting with penumbra control.

=============================================================================*/


#include "../Core/EchelonFX_Kernel.fxh"
#include "../Core/EchelonFX_RayTracingState.fxh"
#include "../Core/EchelonFX_AdaptiveSampling.fxh"
#include "../Core/EchelonFX_Compositing.fxh"
#include "../Core/EchelonFX_QualityScaling.fxh"
#include "../Core/EchelonFX_FilmGrain.fxh"
#include "../Core/EchelonFX_RayTracing.fxh"
#include "../Core/EchelonFX_RayTracingAO.fxh"
#include "../Core/EchelonFX_RayTracingTemporal.fxh"

// ---------------------------------------------------------------------------
// Temporal accumulation storage (the "Temporal Contact Rays" implementation).
// EFX_AO_Temporal is the per-frame handoff between the estimate and composite
// passes (R = accumulated occlusion, G = resolved region factor);
// EchelonFX_AOHistory (declared once in EchelonFX_RayTracing.fxh) is the
// persistent previous-frame store (R = accumulated
// occlusion, G = exact frame tag of the writing frame). Neither may be
// pooled: their contents are deliberately reused across passes and frames.
// The single-channel payload fits RG16F - half the footprint of the two
// RGBA16F targets the SSGI/SSR temporal implementations need.
// ---------------------------------------------------------------------------
texture2D EFX_AO_Temporal < pooled = false; >
{
    Width = BUFFER_WIDTH;
    Height = BUFFER_HEIGHT;
    Format = RG16F;
};
sampler2D EFX_AO_TemporalPoint
{
    Texture = EFX_AO_Temporal;
    AddressU = CLAMP; AddressV = CLAMP;
    MagFilter = POINT; MinFilter = POINT;
};
// The persistent history is the shared EchelonFX_AOHistory texture
// declared once in EchelonFX_RayTracing.fxh (RG16F: R = accumulated
// occlusion, G = exact frame tag): sharing the declaration lets the
// Lighting-family cross-effect buses use its every-frame store tag as the
// AO-technique-ran-this-frame freshness probe (EFX_RT_AOBusFresh), the
// same merged-by-name mechanism the framework motion-vector contract
// uses. EFX_AO_HistoryPoint is spelled EFX_RT_AOHistoryPoint there.

// Hi-Z min-depth pyramid (the stochastic AO lineage): the six shared
// EchelonFX_HiZMip0..5 textures declared once in EchelonFX_RayTracing.fxh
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

// Edge-preserving smoothed-normal prepass target (RG16F, octahedral
// encoding through the shared EFX_RT_OctEncode). Written by the mip-0
// prepass as its MRT second target whenever Normal Smoothing is enabled;
// read by the estimate pass's GTAO and ray-traced estimators behind the
// same slider. One full-resolution RG16F target - half the footprint of
// an RGBA16F normal buffer.
texture2D EFX_AO_SmoothedNormals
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

// Tuning factor of the view-relative radius mapping applied in the estimate
// pass:
//   radiusUV = min(EFX_AO_Radius / max(centerDepth, 0.02), 0.12) * EFX_AO_RadiusScaleFactor
// Dividing by depth keeps the sampled world-space neighborhood consistent at
// every distance, and the ratio cap stops near-field kernels from inflating
// into the artificial halos a raw screen-space radius painted around close
// objects. 0.15 reproduces the legacy mid-depth footprint at the default
// radius: min(0.06 / 0.5, 0.12) * 0.15 = 0.018 screen units at depth 0.5.
static const float EFX_AO_RadiusScaleFactor = 0.15;

uniform int EFX_AO_Implementation < ui_category = "Ambient Occlusion"; ui_label = "Implementation"; ui_type = "combo"; ui_items = "Compact SSAO\0Horizon-Weighted SSAO\0Multi-Radius SSAO\0Depth-Bilateral AO\0Short-Range Contact AO\0Ground-Truth GTAO\0Thickness-Aware Bitmask GTAO\0Solid-Angle GTAO\0Multi-Layer GTAO\0HBAO+\0"; ui_tooltip = "Occlusion variant: compact SSAO, horizon-weighted, multi-radius, depth-bilateral, short-range contact AO, the ground-truth GTAO port (the GTAO slice estimator: true dual-direction horizon arcs per slice with thin-occluder-safe falloff and the pixel-too-close guard - the highest-fidelity deterministic variant, at the highest tap count; its slices x steps ladder follows Quality), the thickness-aware bitmask GTAO (each sample marks the angular wedge between its front horizon and its assumed back face over a 32-sector half-circle, so thin occluders block only their own angular thickness while large thickness converges to the classic solid-horizon coverage; its Occluder Thickness control sits under the GTAO Bitmask header below, and it shares the GTAO slices x steps ladder), the solid-angle GTAO (integrates the horizon angle subtended directly as (h1 - h0) / PI instead of the cosine-weighted arc form - smoother, less contrasty AO that is also faster in the integration step (the horizon march is shared with the other GTAO variants; only the per-slice integration skips the sin/cos of the horizon angle); shares the GTAO slices x steps ladder but normalizes by the sum of the per-slice projected normal lengths rather than the slice count, and applies no response-curve shaping), the multi-layer GTAO (two thickness-aware bitmask GTAO estimates at two radii - the Occlusion Radius for the broad ambient layer and the radius scaled by the Contact Radius Scale control for the near-field contact layer - composed as 1 - (1 - coarse) x (1 - contact) so each layer keeps its own meaning: broad ambient shadowing and tight contact darkening compose instead of compromising on one radius; the contact layer runs the same slices x steps ladder, so the implementation costs roughly twice a single GTAO estimate; its Contact Radius Scale control sits under the Multi-Layer header below), or HBAO+ (horizon-based AO with viewing-angle bias and multi-quad sampling: each slice samples four taps along its direction at increasing radii using the (t+0.5)/4 spacing that covers the full occlusion radius without a wasted zero-radius first sample, the horizon angle is recovered from the depth difference against the screen-space radius, the explicit view-bias subtracts from the horizon sine to suppress the self-occlusion that plagues near-viewing angles, and the per-slice occlusion accumulates across the slices; distinct character from the GTAO estimators - smoother, less contrasty - thanks to the explicit bias and the multi-quad radial distribution; shares the view-relative radius and the shared depth-falloff window, with a 1/2/3/4 slices quality ladder at Performance/Balanced/Quality/Ultra and four taps per slice (4/8/12/16 total depth taps, matching the shared quality scale)). Every variant shares the view-relative radius, the depth falloff window and the visibility-to-occlusion response mapping; the variants differ in their horizon weighting, ring reach, bilateral rejection and per-implementation slice normalization. Applies to the deterministic estimator; enable Ray Tracing below for the stochastic estimators.";  ui_category_closed = 1;> = 0;
uniform int EFX_AO_Quality < ui_category = "Ambient Occlusion"; ui_label = "Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip = "Directional depth taps before adaptive reduction: 4/8/12/16 at Performance through Ultra; screen-space shadow marching uses 4/8/12/16; the Ground-Truth GTAO implementation maps the same ladder onto its slices x steps grid (2x2 / 3x3 / 9x3 / 9x9 dual-direction arcs, the GTAO quality tiers); the HBAO+ implementation maps the same ladder onto its slice count (1/2/3/4 slices at Performance/Balanced/Quality/Ultra, four taps per slice, 4/8/12/16 total depth taps). The ray-traced estimator scales 1/2/4/8 rays and 8/12/16/24 steps on the same ladder (the Long-Range Visibility variant uses 12/14/18/22 steps); the Hi-Z variant keeps a single ray and doubles its conservative march budget per tier (4/8/16/32 steps). The shared quality scale also widens radii where used. Global follows the shared quality level of the 'EchelonFX | Framework' effect."; > = 1;

uniform int EFX_AO_IntensityHeader < ui_type = "radio"; ui_category = "Ambient Occlusion"; ui_label = " "; ui_text = "\nAmbient Occlusion: Occlusion Intensity"; ui_tooltip = "Section label, not a functional control: the settings below set the occlusion magnitude - the master Strength (the composite's full bypass at zero) and the fine Intensity multiplier that composes with it. This header is inert and has no effect on the image."; > = 0;
uniform float EFX_AO_Strength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ambient Occlusion"; ui_label = "Strength"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip = "Maximum ambient occlusion darkening applied through the composite. 0 renders the effect fully neutral in every blend mode: the composite carries the source image through untouched and all AO sampling (axis taps, the occlusion ring, the ray march, the adaptive-policy evaluation and the optional shadow march) is bypassed for that configuration. Note that the optional screen-space shadows compose through the same occlusion term, so Strength 0 also suppresses them."; > = 0.65;
uniform float EFX_AO_Intensity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ambient Occlusion"; ui_label = "Intensity"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip = "Occlusion intensity multiplier - fine-tunes the shadow density on top of the Strength magnitude. Composes with Strength (effective occlusion = Strength x Intensity) so Strength remains the coarse magnitude / bypass control and Intensity is the fine multiplier. 1 = the default occlusion."; > = 1.0;

uniform int EFX_AO_KernelHeader < ui_type = "radio"; ui_category = "Ambient Occlusion"; ui_label = " "; ui_text = "\nAmbient Occlusion: Radius & Kernel Geometry"; ui_tooltip = "Section label, not a functional control: the settings below define the occlusion kernel's reach and geometric inputs - the view-relative Occlusion Radius, the Depth Falloff rejection window, the self-occlusion Depth Bias and the Normal Smoothing of the reconstructed normals the horizon estimators build on. This header is inert and has no effect on the image."; > = 0;
uniform float EFX_AO_Radius < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ambient Occlusion"; ui_label = "Occlusion Radius"; ui_min = 0.005; ui_max = 0.30; ui_step = 0.005; ui_tooltip = "View-relative occlusion radius. The screen-space kernel is derived as radius / pixel depth (capped near the camera), so the sampled neighborhood keeps a consistent world-space size and shadows scale naturally with distance instead of painting artificial halos around nearby objects. Values above roughly 0.12 converge to the capped constant footprint. The ray-traced estimator converts this footprint into its ray reach, scaled by its Ray Length setting (the Short-Range Contact AO implementation samples a 0.38x footprint of it)."; > = 0.06;
uniform float EFX_AO_DepthFalloff < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ambient Occlusion"; ui_label = "Depth Falloff"; ui_min = 0.01; ui_max = 0.30; ui_step = 0.005; ui_tooltip = "Soft depth window for occluders, scaled by the receiver's own depth. Samples whose depth differs from the receiver by more than this window fade out of the estimate, so far walls and background geometry stop darkening nearby objects; lower tightens occlusion to true contact, higher admits deeper occluders. The ray-traced estimator uses the same window as its hit-band floor. Semantic by implementation: SSAO-family implementations (0-4) and HBAO+ (9) use this as a depth-difference rejection window in normalized linearized depth; the GTAO implementations (5-8) consume it as a FalloffRange fraction instead - the fraction of the occlusion radius across which sample weights fade toward the disc edge (there higher values widen the soft edge band, smoother less contrasty AO edges, while lower values keep full-weight occlusion across more of the disc with a harder cutoff) - and that fraction rides the same depth scaling (slider x receiver depth, clamped to 0.01-1.0), so the effective fraction tracks the receiver's depth as well as the slider. The two readings are different physical quantities - presets are not portable between the SSAO and GTAO families."; > = 0.1;
uniform float EFX_AO_Bias < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ambient Occlusion"; ui_label = "Depth Bias"; ui_min = 0.0; ui_max = 0.03; ui_step = 0.001; ui_tooltip = "Depth offset subtracted from neighbor comparisons to keep surfaces from occluding themselves (view-depth units). Neutral for the ray-traced estimator: its hits are confirmed geometrically by the shared march's first-stride self-intersection guard and stride-consistent hit band, which take over this role."; > = 0.003;
uniform float EFX_AO_HBAOViewBias < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ambient Occlusion"; ui_label = "HBAO+ View Bias"; ui_min = 0.0; ui_max = 0.5; ui_step = 0.01; ui_tooltip = "The HBAO+ implementation's viewing-angle bias, subtracted from each slice's horizon angle before the occlusion accumulate: it suppresses the self-occlusion that plagues near-viewing-angle surfaces (grazing view rays reading their own receiver plane as an occluder), which is the main HBAO character knob - lower values keep more near-angle occlusion (darker grazing surfaces, but prone to self-shadow banding on flat walls), higher values clean the grazing angles further (flatter, cleaner plates, but contact shadows soften). 0.1 (the default) is the reference's tuned operating point. Inert for every other implementation (the deterministic non-HBAO estimators use Depth Bias; the ray-traced estimator's geometric hit confirmation takes over entirely)."; > = 0.1;
uniform float EFX_AO_NormalSmoothing < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ambient Occlusion"; ui_label = "Normal Smoothing"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Edge-preserving smoothing of the reconstructed surface normals (a prefiltered-depth approach: the mip-0 prepass additionally reconstructs the normal from four axis pairs and four diagonal pairs, blending them weighted by depth agreement so only same-surface pairs contribute - flat and curved surfaces smooth, silhouette edges keep their hard normal). Consumed by the GTAO implementations and the ray-traced estimator, whose horizon arcs and cosine hemispheres are only as clean as the normal they are built on: noisy depth (foliage, alpha-tested geometry, tessellated terrain) produces noisy normals and shimmering AO, which this suppresses at the source. 0 (the default) keeps the single-cross reconstruction; 1 applies the full blended normal. The prepass work is skipped entirely at 0 (uniform-coherent branch)."; > = 0.0;

uniform float EFX_AO_GeometricHorizonFusion < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ambient Occlusion"; ui_label = "Geometric Horizon Fusion"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Blend between the linear depth-response occlusion (0) and the geometric horizon estimate (1) in the neighborhood-ring estimators. The geometric form divides the occluder's depth difference by the view-space distance to the sample - the physically accurate horizon elevation - while the linear form is the default depthDelta x depthResponse approximation. The 0.5 default blends both 50/50."; > = 0.5;

uniform int EFX_AO_ResponseHeader < ui_type = "radio"; ui_category = "Ambient Occlusion"; ui_label = " "; ui_text = "\nAmbient Occlusion: Composite Response Shaping"; ui_tooltip = "Section label, not a functional control: the settings below shape the occlusion response against the scene it darkens - the response-shaping pair: the scene Luminance Protection and the Source Ambient Removal, both applied where the composite merges the occlusion into the image. This header is inert and has no effect on the image."; > = 0;
uniform float EFX_AO_LuminanceProtection < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ambient Occlusion"; ui_label = "Luminance Protection"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Scene luminance protection: reduces the occlusion term in extreme-luminance regions so AO does not over-darken already-dark scenes (crushed blacks) or already-bright highlights (false muddy shading). The reduction peaks at pure black and pure white (full removal at 1) and is zero at midtone (unchanged). 0 (the default) keeps the full-strength occlusion everywhere."; > = 0.0;
uniform float EFX_AO_SourceAmbientRemoval < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ambient Occlusion"; ui_label = "Source Ambient Removal"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Source-ambient removal: increases the occlusion on bright pixels where the game's flat ambient is strongest, so the AO replaces rather than stacks on top of the engine's ambient. 0 (the default) keeps the default occlusion; 1 fully removes the source ambient from bright areas."; > = 0.0;

// Thickness-Aware Bitmask GTAO cluster (implementation-exclusive settings
// stay inside the primary group under an inert radio text header, the
// established preset-section convention - never a standalone category).
uniform int EFX_AO_GTAOBitmaskHeader < ui_type = "radio"; ui_category = "Ambient Occlusion"; ui_label = " "; ui_text = "\nAmbient Occlusion: Thickness-Aware Bitmask GTAO"; ui_tooltip = "Section label, not a functional control: the setting below applies to the Thickness-Aware Bitmask GTAO and Multi-Layer GTAO implementations only. This header is inert and has no effect on the image."; > = 0;
uniform float EFX_AO_GTAOThickness < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ambient Occlusion"; ui_label = "Occluder Thickness"; ui_min = 0.0; ui_max = 0.25; ui_step = 0.001; ui_tooltip = "Assumed occluder thickness of the Thickness-Aware Bitmask GTAO implementation, in normalized view depth (a fraction of the far plane): how far surfaces extend behind their visible edge when testing occlusion. 0 disables the occlusion this estimator measures; large values converge to the classic solid-horizon GTAO coverage. Increase it if ambient occlusion bleeds through thin walls and fences, decrease it if object edges look inflated. Every other implementation is unaffected."; > = 0.01;
uniform int EFX_AO_GTAOMipHeader < ui_type = "radio"; ui_category = "Ambient Occlusion"; ui_label = " "; ui_text = "\nAmbient Occlusion: GTAO Far-Field Mips"; ui_tooltip = "Section label, not a functional control: the setting below applies to the GTAO implementations (Ground-Truth, Thickness-Aware Bitmask, Solid-Angle and Multi-Layer) only. This header is inert and has no effect on the image."; > = 0;
uniform int EFX_AO_GTAOFarFieldMips < ui_category = "Ambient Occlusion"; ui_label = "Far-Field Mip Sampling"; ui_type = "combo"; ui_items = "Off\0Confidence-Weighted\0Unattenuated\0"; ui_tooltip = "Far-sample acceleration for the GTAO horizon march (prefiltered mip-chain sampling): samples more than four pixels from the receiver fetch the shared Hi-Z min-depth pyramid at the matching level instead of the full-resolution depth - coarser texel reads that cache better and a naturally smoother far field, at the cost of the conservative nearest-surface horizon (the min reduction can only darken a cell's horizon). Off (the default) keeps every tap on the full-resolution depth buffer. Confidence-Weighted attenuates the far taps by a level-scaled confidence so the conservative horizon does not over-darken (the default ON behavior). Unattenuated takes every mip tap at full weight - the fastest and most conservative far field. Applies to every GTAO implementation (the Ground-Truth, Thickness-Aware Bitmask, Solid-Angle and Multi-Layer estimators share the horizon march)."; > = 0;
uniform int EFX_AO_MultiLayerHeader < ui_type = "radio"; ui_category = "Ambient Occlusion"; ui_label = " "; ui_text = "\nAmbient Occlusion: Multi-Layer GTAO"; ui_tooltip = "Section label, not a functional control: the setting below applies to the Multi-Layer GTAO implementation only. This header is inert and has no effect on the image."; > = 0;
uniform float EFX_AO_ContactRadiusScale < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ambient Occlusion"; ui_label = "Contact Radius Scale"; ui_min = 0.05; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Radius of the Multi-Layer GTAO implementation's contact layer, as a fraction of the Occlusion Radius (the coarse layer's radius). Small values (0.05-0.25) produce a tight contact-darkening layer under the broad ambient layer; 1.0 makes both layers share the full radius (the composition then mostly darkens edges twice - a legal but degenerate setting). Every other implementation is unaffected."; > = 0.25;
// Shadow Casting group (the screen-space-shadows-lineage directional visibility march; see the
// scope note in the file header for why it is hosted here under a unique name).
uniform bool EFX_AO_Shadows < ui_category = "Shadow Casting"; ui_label = "Enable Screen-Space Shadows"; ui_tooltip = "Marches toward a screen-space light direction and darkens pixels occluded in depth, like an inverted god-ray layer. Depth-relative weighting and adjustable penumbra widen occluder edges realistically; this sees only depth-buffer-visible geometry and is not a shadow map. The shadow term composes multiplicatively with the ambient occlusion estimate, so it renders only where the AO Strength is above zero (both are estimates of the same visibility, applied through one composite).";  ui_category_closed = 1;> = false;
uniform float EFX_AO_ShadowDirectionX < __UNIFORM_SLIDER_FLOAT1 ui_category = "Shadow Casting"; ui_label = "Light Direction X"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Horizontal component of the screen-space direction the shadow march steps toward, normalized together with the Y component (so only the orientation matters). X and Y both near zero bypass the march entirely - the term resolves to fully unshadowed at no sampling cost."; > = 0.45;
uniform float EFX_AO_ShadowDirectionY < __UNIFORM_SLIDER_FLOAT1 ui_category = "Shadow Casting"; ui_label = "Light Direction Y"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Vertical component of the screen-space light direction (see Light Direction X). Negative values move the march toward the top of the screen - texture-space Y points down."; > = -0.45;
uniform float EFX_AO_ShadowDistance < __UNIFORM_SLIDER_FLOAT1 ui_category = "Shadow Casting"; ui_label = "Shadow Distance"; ui_min = 0.005; ui_max = 0.2; ui_step = 0.005; ui_tooltip = "Total screen-space march distance toward the light, in normalized UV units, split evenly across the shadow samples (the march core is linear). Longer distances catch occluders farther from the receiver at the same sample cost; the penumbra half-width grows quadratically with the marched distance."; > = 0.05;
uniform float EFX_AO_ShadowStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Shadow Casting"; ui_label = "Shadow Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "How strongly occluded pixels darken. 0 bypasses the shadow march entirely (the term resolves to fully unshadowed at no sampling cost)."; > = 0.6;
uniform float EFX_AO_Penumbra < __UNIFORM_SLIDER_FLOAT1 ui_category = "Shadow Casting"; ui_label = "Penumbra Softness"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Simulated penumbra: per-step march offsets widen quadratically with distance so occluder edges soften like physically penumbral shadows. 0 gives hard contact shadows."; > = 0.5;
uniform float EFX_AO_ShadowSpread < __UNIFORM_SLIDER_FLOAT1 ui_category = "Shadow Casting"; ui_label = "Shadow Spread & Scattering"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Reduces the occlusion term in already-dark regions (prevents deep-shadow crushing and detail loss) while preserving full occlusion in midtones and bright regions where shadows are most visible. Lets raytraced shadows integrate naturally without excessive darkening of midtones, deep shadows, or the general environment. The attenuation ramps sharply in the deep-shadow band (a luminance smoothstep 0.0 -> 0.35): deep shadows (luma < 0.2) get AO reduced toward zero, but midtones (luma > 0.35) keep full AO. 0 = no attenuation (full AO everywhere, no effect)."; > = 0.0;
uniform float EFX_AO_IndoorOutdoor < __UNIFORM_SLIDER_FLOAT1 ui_category = "Shadow Casting"; ui_label = "Indoor/Outdoor Adaptation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Depth-aware indoor/outdoor classifier: indoor scenes have predominantly near depth (foreground surfaces, nearby geometry) and outdoor scenes have extended/far depth (distant terrain, horizon, sky). The local depth magnitude (the receiver depth + 1px cardinal average, near -> indoor) combines with the screen-level depth distribution + sky visibility (five fixed screen taps, predominantly far screen or visible sky -> outdoor) to emphasize the ray-traced AO estimator and this Shadow Casting directional march in enclosed spaces and restrict them in open areas where rays escape to sky and produce streak/band artifacts across vast depth ranges - ray tracing looks better in enclosed environments but artifacts in open areas, so the rtEmphasis factor curtails the RT occlusion and the shadow march toward zero outdoors. Also adapts the Depth Bias and Depth Falloff rejection: the falloff window widens indoors (x1.4 at the maximum) and tightens outdoors (x0.6), so enclosed spaces keep their occlusion across larger depth steps while open scenes reject it harder; the Depth Bias gains extra outdoor rejection tolerance. Applies equally to the Shadow Casting group and the AO ray-traced estimator. 0 = the classifier is disabled; 0.5 = the moderate adaptation strength; 1.0 = maximum indoor emphasis / outdoor restriction."; > = 0.0;
// Tier 2 opt-in shadow-march cores (the shared EchelonFX_RayTracing.fxh
// foundation set): the view-space march (EFX_RT_ScreenShadowMarch over the
// shared EFX_RT_ShellBlocker contract) is the SIGMA/RTGI-lineage upgrade of
// the legacy screen-space march, and the blue-noise rank/offset pair
// (EFX_RT_BNRankOffset) decorrelates its stride sampling spatially and
// temporally. All three cores default OFF (the shipped screen-space march
// and its interleaved-gradient dither stay authoritative).
uniform int EFX_AO_ShadowMarchCore < ui_category = "Shadow Casting"; ui_label = "Shadow March Core"; ui_type = "combo"; ui_items = "Screen-Space (UV March)\0View-Space (Shared Core)\0"; ui_tooltip = "Opt-in march cores for the directional shadow term. Screen-Space (UV March): a linear UV march with quadratic perpendicular penumbra spread and frame-stable interleaved-gradient dither (default). View-Space (Shared Core): a view-space march through the shared screen-shadow core - the receiver reconstructs its view-space ray toward the light (the Light Direction X/Y dials mapped through the shared camera model), each step compares the sampled scene depth against the ray's own depth at that step through the shared occluder-shell test, and one march resolves the soft transmittance with the penumbra-widening term (blockers farther from the receiver shade less), so thin occluders shade partially and penumbrae widen physically instead of through a fixed perpendicular offset. The march steps are perspective-correct (view-relative screen footprint, the same convention the occlusion radius uses) and the Shadow Distance dial keeps its normalized-UV meaning at the receiver depth. March quality follows the shared quality ladder and the adaptive sampling policy."; > = 0;
uniform float EFX_AO_ShadowThickness < __UNIFORM_SLIDER_FLOAT1 ui_category = "Shadow Casting"; ui_label = "Shadow Shell Thickness"; ui_min = 0.0; ui_max = 0.25; ui_step = 0.001; ui_tooltip = "Occluder thickness of the View-Space (Shared Core) shadow march, in normalized view depth (a fraction of the far plane - the same unit the GTAO Occluder Thickness control uses): how far in front of a blocker's visible depth the shared occluder-shell test still counts it. Thin occluders (fences, wires) need a thickness to shade at all; too large a value shades through thin walls. 0 disables the penetration form (only exact-depth geometry blocks - effectively nothing occludes, the term resolves fully unshadowed). Active only while Shadow March Core is View-Space (Shared Core)."; > = 0.01;
uniform float EFX_AO_ShadowPenumbraSpan < __UNIFORM_SLIDER_FLOAT1 ui_category = "Shadow Casting"; ui_label = "Penumbra Span"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Penumbra-widening span of the View-Space (Shared Core) shadow march (the shared foundation's influence law): each blocked step's transmittance contribution fades linearly along the march, so blockers near the receiver shade at full strength and blockers at the ray's end shade weakly - contact shadows stay crisp while distant occluders soften physically. 0 keeps full influence for the whole march (harder shadows); 1 fades the influence to the ray's end. Active only while Shadow March Core is View-Space (Shared Core)."; > = 0.5;
uniform bool EFX_AO_ShadowBlueNoise < ui_category = "Shadow Casting"; ui_label = "Blue-Noise Stride Decorrelation"; ui_tooltip = "Opt-in stride decorrelation for the View-Space (Shared Core) shadow march (the shared blue-noise rank/offset sampler): the march's stride sampling phase comes from the blue-noise rank/offset pair over the shared 64x64 high-pass-ranked dither tile instead of the white-noise interleaved-gradient hash - banding energy spreads as blue noise (invisible screen-space structure) and the pair's golden-ratio/R2 frame-phase rotation decorrelates the pattern over time. Active only while Shadow March Core is View-Space (Shared Core)."; > = false;


// Ray Tracing group (shared contract with the other Lighting effects; the
// traversal, jitter, ray generation and normal reconstruction live in
// EchelonFX_RayTracing.fxh).
uniform bool EFX_AO_OverrideRT < ui_category = "Ray Tracing"; ui_category_toggle = 1; ui_label = "Override Ray Tracing"; ui_tooltip = "When enabled, this effect runs its own ray-traced AO implementation (selected below) regardless of the global Enable Ray Tracing toggle in 'EchelonFX | Framework'. The override IS the enable - there is no separate local Enable Ray Tracing toggle.\nDisabled by default: the effect follows the framework's global Enable Ray Tracing master switch. When both this override and the global toggle are off, the effect uses its SSAO/GTAO screen-space implementations (Compact SSAO through HBAO+, selected by the Implementation control above) - the stable screen-space default.\nThe shared Ray Length, Camera Field of View, Temporal Jitter and Jitter Pattern are inherited from the framework's Ray Tracing group (no local duplicates).\nPreset-stored per-effect values are kept and reapply the moment this is enabled.";  ui_category_closed = 1;> = false;
uniform int EFX_AO_RTImplementation < ui_category = "Ray Tracing"; ui_label = "Implementation"; ui_type = "combo"; ui_items = "Stochastic Contact Rays\0Long-Range Visibility Rays\0Temporal Contact Rays\0Exponential-March Contact Rays\0Hi-Z Visibility Rays\0Hemisphere Multi-Bounce Rays\0Temporal Hi-Z Visibility Rays\0"; ui_tooltip = "Stochastic Contact Rays: the ray reach matches the Occlusion Radius footprint, with a linear stride - tight contact occlusion. Long-Range Visibility Rays: a 2.5x reach with a quadratic (receiver-front-loaded) stride distribution and a reduced ray count - broad large-scale occlusion. Temporal Contact Rays runs the Stochastic Contact Rays estimator and accumulates it over frames through the shared motion-vector provider of 'EchelonFX | Framework' (enable Motion Vectors there; the effect consumes the published vectors through the canonical contract and never re-estimates motion): the stochastic noise resolves over frames instead of standing still, at the cost of two payload textures and a convergence lag on genuinely changing occlusion. Exponential-March Contact Rays uses the shared exponential stride (strideMode 2, growth 1.35) that front-loads the near-field where AO is strongest, with an exp(-dist*15) falloff wrapper - a distinct march character from the linear-stride Stochastic Contact Rays. The normal-lifted origin applies to every ray-traced implementation. Hi-Z Visibility Rays marches a single cosine ray through a manually-reduced min-depth pyramid with conservative-stepping leaps: at a step whose mip-selected floor depth is far beyond the current ray position, the march leaps forward by the gap instead of paying a wasted texel fetch, so a fixed step budget covers far more ground than a linear or exponential stride. The hit test uses a depth-thickness window (a fraction of the current view depth) and the occlusion formula (1-depthDiff/maxThickness)^2 * (1-normalizedDist)^1.2 * 1.4. Requires the six-pass pyramid regeneration that runs before the estimate pass. Hemisphere Multi-Bounce Rays (impl 5) spawns a secondary cosine ray at each primary hit surface and accumulates the combined multi-bounce visibility (1 - (1-primary)*(1-secondary)) over the bounce chain - a physically-grounded multi-bounce occlusion estimator where the secondary ray is 40% of the primary length at half the step budget; the normal-lifted origin and the shared march apply to both bounces. Temporal Hi-Z Visibility Rays (impl 6) runs the Hi-Z Visibility Rays estimator with the forced per-frame noise rotation and the same temporal accumulation as Temporal Contact Rays - the higher per-frame variance of the single-ray Hi-Z march makes the accumulation correspondingly more valuable, so the noise resolves over frames instead of standing still.\nThe shared Ray Length, Camera Field of View, Temporal Jitter and Jitter Pattern (inherited from the framework's Ray Tracing group) apply to every implementation below."; > = 0;
uniform float EFX_AO_RTRayLength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "Ray Length"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.05; ui_tooltip = "Local override for the shared Ray Tracing ray march reach multiplier. Applies only while 'Override Ray Tracing' is enabled; otherwise the framework global from 'EchelonFX | Framework' is inherited."; > = 1.0;
// Ray Spread, Scatter and Dispersion removed (negligible impact,
// not consumed by the AO view-space march). Ray Length and Camera FOV retained.
uniform float EFX_AO_RTCameraFOV < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "Camera Field of View"; ui_min = 30.0; ui_max = 120.0; ui_step = 1.0; ui_tooltip = "Local override for the shared camera vertical FOV (degrees, aspect-corrected). Applies only while 'Override Ray Tracing' is enabled; otherwise the framework global is inherited."; > = 75.0;
uniform bool EFX_AO_RTTemporalJitter < ui_category = "Ray Tracing"; ui_label = "Temporal Jitter"; ui_tooltip = "Local override for the shared stochastic decorrelation toggle. Applies only while 'Override Ray Tracing' is enabled; otherwise the framework global is inherited."; > = false;
uniform int EFX_AO_RTJitterPattern < ui_category = "Ray Tracing"; ui_label = "Jitter Pattern"; ui_type = "combo"; ui_items = "Interleaved Gradient\0Blue Noise\0"; ui_tooltip = "Local override for the shared phase source (0 = IGN, 1 = Blue Noise). Applies only while 'Override Ray Tracing' is enabled; otherwise the framework global is inherited."; > = 0;
uniform int EFX_AO_RTAdvancedHeader < ui_type = "radio"; ui_category = "Ray Tracing"; ui_label = " "; ui_text = "\nRay Tracing: Advanced"; ui_tooltip = "Section label, not a functional control: the settings below are implementation-specific advanced parameters that apply only to selected ray-tracing implementations above. This header is inert and has no effect on the image."; > = 0;
uniform float EFX_AO_HiZThickness < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "Hi-Z Thickness Window"; ui_min = 0.1; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Depth-thickness window of the Hi-Z Visibility Rays implementation, as a fraction of the current position's view depth: how far surfaces extend behind their visible edge when testing the conservative-leap and hit conditions. 0.6 is the default; lower values tighten the hit test (sharper but noisier), higher values admit more geometry (softer but smear across depth discontinuities). Neutral for every other ray-tracing implementation."; > = 0.6;
uniform float EFX_AO_RTSpatialFilter < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "Spatial Filter"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Strength of the depth-aware bilateral spatial filter applied to the temporally-resolved payload in the composite stage (after temporal accumulation). Reduces the per-pixel stochastic noise that causes jittering and flickering when ray tracing is enabled. 0 (the default) = no filtering (unfiltered payload); 1 = full smoothing. Preserves silhouette edges through the depth-based bilateral weight."; > = 0.0;


uniform bool EFX_AO_OverrideAS < ui_category = "Adaptive Sampling"; ui_category_toggle = 1; ui_label = "Override Adaptive Sampling"; ui_tooltip = "When enabled, this effect uses its own Sampling Policy selection below instead of the global setting published by the 'EchelonFX | Framework' effect's Adaptive Sampling group.\nDisabled by default: the effect follows the framework's global Enable Adaptive Sampling master switch.\nPreset-stored per-effect values are kept and reapply the moment this is enabled.";  ui_category_closed = 1;> = false;
uniform int EFX_AO_SamplingPolicy < ui_category = "Adaptive Sampling"; ui_label = "Sampling Policy"; ui_type = "combo"; ui_items = "Fixed Quality\0Depth/Edge Adaptive\0Frame-Time Guard\0Hybrid Adaptive\0"; ui_tooltip = "Opt-in adaptive sample budgeting for the AO ring, the ray march, the Ground-Truth GTAO step budget and the screen-space shadow march. Edge modes reuse cached depth taps; frame-time guard uses ReShade's last-frame time, not GPU-only timing."; > = 0;
uniform float EFX_AO_TargetFrameTimeMs < __UNIFORM_SLIDER_FLOAT1 ui_category = "Adaptive Sampling"; ui_label = "Target Frame Time (Ms)"; ui_min = 8.0; ui_max = 50.0; ui_step = 0.5; ui_tooltip = "Frame budget (milliseconds) at which the frame-time guard starts reducing samples; requires a non-fixed sampling policy."; > = 16.7;
uniform float EFX_AO_MinimumBudgetRatio < __UNIFORM_SLIDER_FLOAT1 ui_category = "Adaptive Sampling"; ui_label = "Minimum Sample Budget Ratio"; ui_min = 0.25; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Lower bound on the sample budget under frame-time pressure, as a ratio of the requested count (clamped to 0.25-1.0)."; > = 0.5;

// ===========================================================================
// Hidden source uniforms
// ===========================================================================
// Per-effect runtime source uniforms (the suite-wide frame-sources contract:
// each effect declares its own hidden source uniforms - ReShade merges nothing;
// bufready_depth is silently dropped on ReShade 5.0+, so EFX_AO_DepthAvailable is
// only the 4.x framework-off fallback - the live depth-presence verdict comes
// from the framework control texture). The adaptive-sampling frame-time input
// is EFX_AO_FrameTimeMs (the documented ReShade frametime source, milliseconds).
uniform float EFX_AO_Timer < source = "timer"; hidden = true; >;
uniform float EFX_AO_FrameTimeMs < source = "frametime"; hidden = true; >;
uniform int   EFX_AO_FrameCount < source = "framecount"; hidden = true; >;
uniform bool  EFX_AO_DepthAvailable < source = "bufready_depth"; hidden = true; >;


// Blending group (Override toggle first; inherits the framework globals while OFF).
uniform bool EFX_AO_OverrideBlend < ui_category = "Blending"; ui_category_toggle = 1; ui_label = "Override Blending Mode"; ui_tooltip = "When enabled, uses its own Blend Mode and Opacity. Blending is implicitly active for this effect regardless of the framework's Blending settings.";  ui_category_closed = 1;> = false;
uniform int EFX_AO_Blend < ui_category = "Blending"; ui_label = "Blend Mode"; ui_type = "combo"; ui_items = "Normal\0Add\0Screen\0Multiply\0Overlay\0Soft Light\0Hard Light\0Difference\0Lighten\0Darken\0Color Dodge\0Color Burn\0Exclusion\0Hue\0Saturation\0Color\0Luminosity\0Linear Burn\0Linear Dodge\0Vivid Light\0Linear Light\0Pin Light\0Hard Mix\0"; ui_tooltip = "Composite method for the AO layer: Normal composites the layer through the effect's own regional composition; Add through Darken are the classic per-channel blends; Color Dodge through Hard Mix extend the set with the Photoshop-style separable equations and the W3C non-separable Hue/Saturation/Color/Luminosity modes. Artistic modes activate only inside the effect's depth region."; > = 0;
uniform float EFX_AO_Opacity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Blending"; ui_label = "Opacity"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Final mix between the game image and the AO-shaded result."; > = 1.0;


// Film Grain group (Override toggle first; the local grain rides this effect's
// own output inside its region while ON - the framework's global full-screen
// grain pass covers the frame while OFF).
uniform bool EFX_AO_OverrideGrain < ui_category = "Film Grain"; ui_category_toggle = 1; ui_label = "Override Film Grain"; ui_tooltip = "When enabled, this effect applies its own film grain (the settings below) restricted to the areas or regions where this effect is active, layered on top of the framework's global full-screen grain pass. When disabled, no local grain is applied here and the frame inherits the framework's global Film Grain settings.";  ui_category_closed = 1;> = false;
uniform int EFX_AO_Grain < ui_category = "Film Grain"; ui_label = "Implementation"; ui_type = "combo"; ui_items = "None\0Emulsion\0Digital Sensor\0Energy Conservative\0Rotated Perlin\0Gaussian Multiplicative\0Density Perlin\0Quantized Halide\0Simplex Gradient\0Correlated Grain\0"; ui_tooltip = "LOCAL grain synthesis method, only active when Override Film Grain is enabled - the same grain family the framework's Film Grain Implementation routes to (Emulsion value-noise cells, Digital Sensor gaussians, Energy Conservative white noise, Rotated Perlin fields, Gaussian Multiplicative gain, Density Perlin, Quantized Halide, Simplex Gradient)."; > = 0;
uniform float EFX_AO_GrainAmount < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Film Grain Amount"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "LOCAL override of the framework's Film Grain Amount - only active when Override Film Grain is enabled. Strength of the grain (0 bypasses before any noise evaluation)."; > = 0.0;
uniform float EFX_AO_GrainSize < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Film Grain Size"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.05; ui_tooltip = "LOCAL override of the framework's Film Grain Size - only active when Override Film Grain is enabled. Grain cell size in pixels."; > = 1.0;
uniform float EFX_AO_GrainAnchor < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Anchor"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "LOCAL override of the framework's Grain Anchor - only active when Override Film Grain is enabled. The luminance the grain response is centered on."; > = 0.18;
uniform float EFX_AO_GrainShadowReach < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Shadow Reach"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "LOCAL override of the framework's Grain Shadow Reach - only active when Override Film Grain is enabled. How far below the anchor the grain response fades out."; > = 0.18;
uniform float EFX_AO_GrainHighlightReach < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Highlight Reach"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "LOCAL override of the framework's Grain Highlight Reach - only active when Override Film Grain is enabled. How far above the anchor the grain response fades out."; > = 0.5;
uniform float EFX_AO_GrainDecorrelation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Color Decorrelation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "LOCAL override of the framework's Grain Color Decorrelation - only active when Override Film Grain is enabled. Mix between monochrome grain and independent per-channel dye-layer grain."; > = 0.0;

// Depth Buffer group (Override toggle first; inherits the framework globals while OFF).
uniform bool  EFX_AO_OverrideDepth < ui_category = "Depth Buffer"; ui_category_toggle = 1; ui_label = "Override Depth Buffer"; ui_tooltip = "When enabled, uses its own Depth Buffer settings, scoped by the effect presence factor. Depth is implicitly active for this effect. When disabled, the global full-screen settings from the EchelonFX Framework effect apply.";  ui_category_closed = 1;> = false;
uniform int   EFX_AO_DepthLayer < ui_category = "Depth Buffer"; ui_label = "Depth Range"; ui_type = "combo"; ui_items = "Full Screen\0Foreground\0Midground\0Background\0Midground + Background\0Custom Range\0"; ui_tooltip = "Limits where the effect renders, in ReShade normalized linearized depth."; > = 0;
uniform float EFX_AO_DepthNear < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Near Depth Layer"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip = "Near culling point for the Custom Range preset."; > = 0.0;
uniform float EFX_AO_DepthFar < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Far Depth Layer"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip = "Far culling point for the Custom Range preset."; > = 1.0;
uniform float EFX_AO_DepthCull < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Culling Softness"; ui_min = 0.0; ui_max = 0.25; ui_step = 0.005; ui_tooltip = "Width of the smooth transition at both culling points."; > = 0.02;

// Motion Vectors group (consumer side of the shared framework provider; the
// temporal implementations (Temporal Contact Rays, Temporal Hi-Z Visibility
// Rays) consume the published vectors through
// the canonical EchelonFX_Motion.fxh contract - no local re-estimation, and
// no local override of the provider's Implementation or Quality).
// Note: the "Oklab Temporal Blend" control exposed by the Global Illumination
// and Reflections Motion Vectors groups is intentionally absent here. The AO
// payload is scalar occlusion stored in an RG16F target (the value replicated
// to RGB at composite); Oklab perceptual interpolation of a replicated scalar
// reduces bit-for-bit to a linear lerp, so the control would be a no-op and
// is omitted rather than presented as a misleading setting.
uniform bool EFX_AO_OverrideMotion < ui_category = "Motion Vectors"; ui_category_toggle = 1; ui_label = "Override Motion Vectors"; ui_tooltip = "When enabled, this effect uses its own Motion Vectors settings (below) instead of the global settings published by the Framework. The override implicitly activates motion-vector consumption for this effect regardless of the global Enable Motion Vectors toggle - if the provider is not publishing (global toggle off), the effect falls back to its current-frame behavior without temporal reprojection.";  ui_category_closed = 1;> = false;
uniform float EFX_AO_MotionConfidence < __UNIFORM_SLIDER_FLOAT1 ui_category = "Motion Vectors"; ui_label = "Confidence Threshold"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Consumer-side acceptance threshold on the published vectors' confidence, applied while 'Override Motion Vectors' is enabled. Higher values reject uncertain reprojections harder - fewer ghosting artifacts at the cost of more pixels falling back to the current-frame estimate (which reads as more visible stochastic noise there)."; > = 0.5;
uniform float EFX_AO_HistoryWeight < __UNIFORM_SLIDER_FLOAT1 ui_category = "Motion Vectors"; ui_label = "History Weight"; ui_min = 0.0; ui_max = 0.95; ui_step = 0.05; ui_tooltip = "How much of the previous-frame occlusion the temporal implementations (Temporal Contact Rays and Temporal Hi-Z Visibility Rays) carry forward (the exponential-moving-average history weight ceiling). Higher values resolve the stochastic noise faster and further but trail genuinely changing occlusion for roughly 1/(1 - weight) frames; 0 keeps only the current frame. Applies to every ray-traced implementation whenever Motion Vectors are published, regardless of the Override Motion Vectors toggle (the framework publishes no global history weight)."; > = 0.85;
uniform int EFX_AO_HistoryClamp < ui_category = "Motion Vectors"; ui_label = "History Clamp"; ui_type = "combo"; ui_items = "Padded Range\0Variance Moments\0"; ui_tooltip = "Box shape of the store-time ghost clamp that confines the payload entering the history (the shared store clamp; the same nine neighborhood fetches in both modes). Padded Range (default) is the classic [min, max] box widened by 25% of its range per side. Variance Moments uses the neighborhood mean plus or minus 1.25 standard deviations, so a single hot estimate (a firefly) can no longer legitimize its own history spike. Applies to all RT implementations."; > = 0;
uniform float EFX_AO_AdaptiveFeedback < __UNIFORM_SLIDER_FLOAT1 ui_category = "Motion Vectors"; ui_label = "Adaptive Feedback"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Divergence-driven reduction of the history blend: when the history diverges from the current-frame occlusion, the feedback drops toward 80% of the History Weight, so genuinely changing occlusion re-converges faster without lowering the noise resolution of static areas. 0 keeps the fixed EMA (default); higher values tighten the divergence response. Applies to all RT implementations."; > = 0.0;
uniform float EFX_AO_MotionDecay < __UNIFORM_SLIDER_FLOAT1 ui_category = "Motion Vectors"; ui_label = "Motion Decay"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Motion-distance decay of the history blend: a reprojection that moves the history fetch far across the frame (256 px or more at full gain) receives no history at all, cutting the smear trails a noisy vector leaves on fast pans. 0 keeps the fixed EMA (default). Applies to all RT implementations."; > = 0.0;
uniform float EFX_AO_CatmullRomHistory < __UNIFORM_SLIDER_FLOAT1 ui_category = "Motion Vectors"; ui_label = "Catmull-Rom History"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Sharpened history resample (Catmull-Rom, applied as a 0-extra-fetch Laplacian sharpen on the existing 4-tap bilinear resample): reduces the temporal blur cascade on high-feedback configurations. 0 (the default) keeps the bilinear resample; 1 applies the full sharpening."; > = 0.0;

// Debanding & Dithering group (Override toggle first; inherits the framework globals while OFF).
uniform bool EFX_AO_OverrideDD < ui_category = "Debanding & Dithering"; ui_category_toggle = 1; ui_label = "Override Debanding & Dithering"; ui_tooltip = "When enabled, uses its own Debanding & Dithering settings (below), restricted to the areas or regions where the ambient occlusion effects are active - the local debanding and dithering strengths scale with the AO presence so they land only where the occlusion contributes. DD is implicitly active for this effect (the local modes apply even if the framework's modes are Off). When disabled, the composite passes through untouched and the frame inherits the global full-screen Debanding & Dithering settings of 'EchelonFX | Framework' (the shared diagnostic views 8-10 remain available as on-demand previews).";  ui_category_closed = 1;> = false;
uniform int EFX_AO_DebandMode < ui_category = "Debanding & Dithering"; ui_label = "Debanding System"; ui_type = "combo"; ui_items = "Off\0Standard\0Advanced\0"; ui_tooltip = "Per-effect counterpart of the framework's 'Debanding system' selector, applied to this effect's composite output only while 'Override Debanding & Dithering' is enabled. Off costs nothing; Standard runs one neighborhood pass at the resolved sampling quality; Advanced runs two passes, the second at a doubled radius, for wider banding steps."; > = 0;
uniform float EFX_AO_DebandStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Debanding Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Per-effect counterpart of the framework's 'Debanding strength' slider: how far threshold-accepted neighborhood evidence may pull this effect's output toward the local average. Applies only while 'Override Debanding & Dithering' is enabled."; > = 0.75;
uniform float EFX_AO_DebandThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Banding Detection Threshold"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.05; ui_tooltip = "Per-effect counterpart of the framework's 'Banding detection threshold' slider, in LSB units of the resolved output bit depth: samples within this distance count as banding evidence, anything beyond is preserved as detail. Applies only while 'Override Debanding & Dithering' is enabled."; > = 1.0;
uniform int EFX_AO_DebandSampling < ui_category = "Debanding & Dithering"; ui_label = "Sampling Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip = "Per-effect counterpart of the framework's 'Sampling quality' selector: Performance and Balanced sample 4 taps in one iteration, Quality and Ultra run two iterations (8 taps) with Ultra fading acceptance smoothly. Global follows the shared quality level of the 'EchelonFX | Framework' effect. Applies only while 'Override Debanding & Dithering' is enabled."; > = 4;
uniform int EFX_AO_DitherMode < ui_category = "Debanding & Dithering"; ui_label = "Dithering System"; ui_type = "combo"; ui_items = "Off\0Ordered\0Blue Noise\0"; ui_tooltip = "Per-effect counterpart of the framework's 'Dithering system' selector, applied to this effect's composite output after debanding: Off, Ordered (deterministic 8x8 Bayer) or Blue Noise (the framework-shared high-pass-ranked dither tile, point-sampled and tiled). Both are temporally stable and bounded to half an LSB of the resolved output bit depth. Applies only while 'Override Debanding & Dithering' is enabled."; > = 0;
uniform float EFX_AO_DitherStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Dithering Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Per-effect counterpart of the framework's 'Dithering strength' slider: 1.0 is the classic full-scale dither (+/- 0.5 LSB of the resolved output bit depth). Applies only while 'Override Debanding & Dithering' is enabled."; > = 1.0;
uniform int EFX_AO_OutputBitDepth < ui_category = "Debanding & Dithering"; ui_label = "Output Bit Depth"; ui_type = "combo"; ui_items = "Auto\06-bit\08-bit\010-bit\016-bit\0"; ui_tooltip = "Per-effect counterpart of the framework's 'Output bit depth' selector: Auto resolves through ReShade's runtime macros (reported back-buffer depth, 10 bits on the HDR10 encodings, half an FP16 mantissa step on scRGB); the manual entries override the detection. Applies only while 'Override Debanding & Dithering' is enabled."; > = 0;


uniform int EFX_AO_Debug < ui_category = "Debug"; ui_label = "Debug View"; ui_type = "combo"; ui_items = "Normal\0Split Screen A/B\0Raw Effect\0Absolute Difference\0Signed Contribution\0Depth Buffer\0AO / Shadow / Depth\0Indoor/Outdoor Classifier\0Banding Detection\0Debanding Contribution\0Dithering Signal\0"; ui_tooltip = "Diagnostic views; 0-5 follow the shared EchelonFX debug contract (Normal, Split Screen A/B against the framework-captured pristine frame, Raw Effect, Absolute Difference, Signed Contribution and the Depth Buffer layer view), 6 shows the stored occlusion (R, pre-Strength (the composite applies Strength uniformly; the estimate stores pre-Strength for the temporal accumulation)) and the shadow term (G); the RG16F temporal handoff carries exactly these two diagnostic slots, so the view has no third channel (the Depth Buffer view renders the linearized depth). Reads zero where no estimator runs (outside the live depth region). View 7 shows the indoor/outdoor classifier that drives the Indoor/Outdoor Adaptation (the shared indoor-factor + environment-openness probe): green = enclosed (indoor, ray tracing emphasized), blue = open (outdoor, ray tracing curtailed), over a dimmed source for scene context, so the indoor/outdoor transition is visible per-pixel as the scene changes. Renders the base classification even when Indoor/Outdoor Adaptation is 0 (the openness probe applies only while the adaptation is enabled, matching the estimate pass). Works whether or not the AO estimator is enabled - it needs only the depth buffer. Views 8-10 show the shared Debanding & Dithering diagnostics: 8 Banding Detection (green acceptance evidence of the debanding neighborhood over a dimmed image), 9 Debanding Contribution (signed processed-minus-composite x4) and 10 Dithering Signal (the bounded dither offset x8 at the resolved bit depth and strength).";  ui_category_closed = 1;> = 0;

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
    float2 dirXY = float2(EFX_AO_ShadowDirectionX, EFX_AO_ShadowDirectionY);
    float dirLen = length(dirXY);
    if (dirLen < 1.0e-4) return 1.0;
    float2 marchStep = (dirXY / dirLen) * (EFX_AO_ShadowDistance / (float)samples);
    float2 perpStep = float2(-marchStep.y, marchStep.x);
    // Deterministic interleaved-gradient hash (the shared EFX_RT_IGN source,
    // frame-stable): the penumbra dither never flickers across frames.
    float jitter = EFX_RT_IGN(floor(uv / ReShade::PixelSize));
    float shadow = 1.0;
    // Loop-invariant terms hoisted out of the march (bit-identical per-tap
    // values): the depth-window floor and the per-tap strength share depend
    // only on parameters, never on the induction variable.
    const float depthWindowFloor = max(centerDepth, 0.02);
    const float strengthShare = EFX_AO_ShadowStrength / (float)samples;
    [loop] for (int i = 1; i <= samples; ++i)
    {
        float fi = (float)i;
        // Penumbra: the offset widens quadratically with marched distance,
        // perpendicular to the light direction; penumbra 0 stays on-axis for
        // hard contact shadows.
        float spread = fi * fi * EFX_AO_Penumbra * 0.15;
        float2 sampleUV = uv + marchStep * fi + perpStep * ((jitter - 0.5) * spread);
        float sampleDepth = EFX_SampleDepth(sampleUV);
        float weight = saturate(1.0 - abs(sampleDepth - centerDepth) / depthWindowFloor);
        if (sampleDepth < centerDepth - EFX_AO_Bias)
            shadow -= strengthShare * weight;
    }
    return saturate(shadow);
}

// Tier 2 wiring: the shared view-space screen-shadow march core
// (EFX_RT_ScreenShadowMarch + EFX_RT_ShellBlocker, the SIGMA/RTGI lineage)
// behind the opt-in Shadow March Core selector. The mapping keeps every
// legacy control's meaning: Light Direction X/Y (screen-space, y down)
// converts into the view-space lateral direction through the shared camera
// model's tangents (dx*tanH, -dy*tanV - the exact axis law of
// EFX_RT_ViewToUV, so the march tracks the same screen line), the Shadow
// Distance dial converts to the view-space reach that covers the same
// screen span at the receiver depth (the suite's view-relative footprint
// law, scaled by the shared Ray Length multiplier like every RT consumer),
// and the stride sampling phase comes from the shared dither (the
// interleaved-gradient hash, or the opt-in blue-noise rank/offset pair).
// The resolved term is the shared march's penetration-based soft
// transmittance blended toward fully-unshadowed by the Shadow Strength
// dial (the legacy march's Strength scaling, applied to the shared core's
// product-form transmittance).
float EFX_AO_ShadowTermViewSpace(float2 uv, float centerDepth, int samples,
                                 float cameraFov, float rayLengthScale)
{
    float2 dirXY = float2(EFX_AO_ShadowDirectionX, EFX_AO_ShadowDirectionY);
    if (length(dirXY) < 1.0e-4) return 1.0;
    float tanV, tanH;
    EFX_RT_TangentPair(cameraFov, tanV, tanH);
    // Screen direction -> view-space lateral direction (y flips: view +y is
    // up, texture +y is down; the x/y tangent weights make the view-space
    // direction track exactly the screen-space line the legacy march steps
    // along, at every receiver depth).
    float3 lightDirection = EFX_SafeNormalize(float3(dirXY.x * tanH, -dirXY.y * tanV, 0.0));
    // Screen span -> view-space reach: the march must cover the same
    // normalized-UV distance the legacy march covers at the receiver depth
    // (UV delta per unit view offset = 1 / (2 * tan * z) per axis). The
    // legacy core normalizes the direction (Shadow Distance is the total
    // span regardless of the direction vector's magnitude - the Light
    // Direction tooltips document "normalized together ... so only the
    // orientation matters"), so the reach divides the tangent-weighted
    // magnitude by the direction's own length: the former form carried one
    // extra |dirXY| factor, under-covering the documented span at every
    // non-unit direction (63.6% at the shipped (0.45, -0.45) default, and
    // collapsing toward zero for small-but-valid magnitudes the >= 1e-4
    // guard lets through). Unit-length directions are bit-identical (the
    // division is by exactly 1.0).
    float rayLength = EFX_AO_ShadowDistance * 2.0 * max(centerDepth, 0.02)
        * length(float2(dirXY.x * tanH, dirXY.y * tanV))
        * rcp(max(length(dirXY), EFX_EPSILON)) * rayLengthScale;
    // Stride sampling phase: the frame-stable interleaved-gradient hash, or
    // the opt-in blue-noise rank/offset pair (spatially blue-noise,
    // temporally rotated through the tile's 64-frame wrap).
    float2 pixelPos = floor(uv / ReShade::PixelSize);
    float jitterPhase = EFX_RT_IGN(pixelPos);
    if (EFX_AO_ShadowBlueNoise)
    {
        float bnRank, bnOffset;
        float bnFramePhase = EFX_RT_FrameIndex - 64.0 * floor(EFX_RT_FrameIndex / 64.0);
        EFX_RT_BNRankOffset(pixelPos, bnFramePhase, bnRank, bnOffset);
        jitterPhase = frac(bnRank + bnOffset);
    }
    float binaryOcclusion, softTransmittance;
    EFX_RT_ScreenShadowMarch(uv, centerDepth, lightDirection, rayLength, samples,
                             EFX_AO_ShadowThickness, tanV, tanH, jitterPhase,
                             EFX_AO_ShadowPenumbraSpan,
                             binaryOcclusion, softTransmittance);
    // Strength maps the shared transmittance into the legacy term's domain:
    // 1.0 = the full penetration-based shadow, 0.5 = half strength, and the
    // call-site bypass keeps 0 at zero cost.
    return lerp(1.0, softTransmittance, EFX_AO_ShadowStrength);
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
bool EFX_AO_PyramidConsumed()
{
    // Exact mirror of the EFX_Kernel_RTState enabled verdict (texel 7 only -
    // texel 8 carries the ray-shape parameters, not the switch).
    bool rtEnabled;
    float4 EFX_FW0 = EFX_Kernel_Texel(0);
    if (EFX_Kernel_FrameworkActive(EFX_FW0, EFX_AO_FrameCount))
    {
        float4 EFX_FW7RT = EFX_Kernel_Texel(7);
        rtEnabled = EFX_AO_OverrideRT || EFX_FW7RT.x > 0.5;
    }
    else
    {
        rtEnabled = EFX_AO_OverrideRT;
    }
    // GTAO far-field taps: live only in the deterministic GTAO dispatch
    // (impls 5-8) - with RT resolved on the estimate pass runs the RT
    // estimators instead, and the toggle is inert on the non-GTAO
    // deterministic implementations (0-4, 9), so the six reduction passes
    // it would otherwise trigger are provably unread work there
    // (output-preserving: zeroed and regenerated pyramid contents are
    // indistinguishable when no call site executes).
    if (EFX_AO_GTAOFarFieldMips > 0 && !rtEnabled
        && EFX_AO_Implementation >= 5 && EFX_AO_Implementation <= 8) return true;
    // The Hi-Z estimators are selected by the RAY-TRACING implementation
    // selector (EFX_AO_RTImplementation 4 = Hi-Z Visibility Rays, 6 =
    // Temporal Hi-Z Visibility Rays); the deterministic selector
    // (EFX_AO_Implementation, 0-9) never reads the pyramid. The former
    // EFX_AO_Implementation test mis-gated both directions at once: with RT
    // enabled and a Hi-Z estimator selected it left the pyramid zeroed (the
    // march's conservative leaps degenerated - the min-depth floor of 0
    // produced a bogus band target near the camera plane, terminating most
    // rays after one sample), and with a non-Hi-Z RT estimator plus a
    // deterministic impl in {4, 6} it regenerated six full-screen reduction
    // passes nothing reads. No-op at the shipped defaults (OverrideRT off and
    // the framework's global RT master off => rtEnabled false => the pyramid
    // is zeroed either way and no Hi-Z estimator runs).
    return rtEnabled && (EFX_AO_RTImplementation == 4 || EFX_AO_RTImplementation == 6);
}

float EFX_AO_ReduceHiZ(float2 uv, sampler2D prevMip, int prevLevel)
{
    // Pyramid-consumer gate: with no live consumer the reduction chain's
    // result cannot reach any output - write the deterministic 0 instead of
    // paying the 4-tap gather (see EFX_AO_PyramidConsumed above).
    if (!EFX_AO_PyramidConsumed()) return 0.0;
    // The previous mip's texel size doubles per level (SM3-safe pow, not the
    // bitwise right-shift the reference's uint ALU would use).
    float scale = pow(2.0, (float)prevLevel);
    float2 prevTexel = ReShade::PixelSize * scale;
    float2 o = prevTexel * 0.25;
    float d0 = tex2Dlod(prevMip, float4(uv + float2(-o.x, -o.y), 0.0, 0.0)).r;
    float d1 = tex2Dlod(prevMip, float4(uv + float2( o.x, -o.y), 0.0, 0.0)).r;
    float d2 = tex2Dlod(prevMip, float4(uv + float2(-o.x,  o.y), 0.0, 0.0)).r;
    float d3 = tex2Dlod(prevMip, float4(uv + float2( o.x,  o.y), 0.0, 0.0)).r;
    return min(min(d0, d1), min(d2, d3));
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
// sentinel - the pass is bit-identical to the former depth-only form.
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
    const bool mip0DepthNeeded = EFX_AO_PyramidConsumed() || EFX_AO_NormalSmoothing > 0.0;
    float centerDepthRaw = mip0DepthNeeded ? EFX_SampleDepth(uv) : 0.0;
    depthOut = EFX_AO_PyramidConsumed() ? centerDepthRaw : 0.0;
    normalOut = float2(2.0, 2.0); // the octahedral no-data sentinel
    if (EFX_AO_NormalSmoothing <= 0.0) return;
    float2 px = ReShade::PixelSize;
    float dC = centerDepthRaw;
    float dL = EFX_SampleDepth(uv - float2(px.x, 0.0));
    float dR = EFX_SampleDepth(uv + float2(px.x, 0.0));
    float dU = EFX_SampleDepth(uv - float2(0.0, px.y));
    float dD = EFX_SampleDepth(uv + float2(0.0, px.y));
    float dTL = EFX_SampleDepth(uv - px);
    float dBR = EFX_SampleDepth(uv + px);
    float dTR = EFX_SampleDepth(uv + float2(px.x, -px.y));
    float dBL = EFX_SampleDepth(uv + float2(-px.x, px.y));
    // Ray Tracing resolution (the shared override contract): the camera FoV
    // is now a framework-published global consumed through the shared rtState
    // resolver (the local FoV uniform was removed alongside the RT enable
    // toggle). Resolved inside the NormalSmoothing gate so the texel fetches
    // are only paid when the smoothed-normal path actually runs.
    float4 EFX_FW0 = EFX_Kernel_Texel(0);
    float4 EFX_FW7RT = EFX_Kernel_Texel(7);
    float4 EFX_FW8RT = EFX_Kernel_Texel(8);
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_AO_FrameCount);
    const EFX_RTGlobalState rtState = EFX_Kernel_RTState(EFX_AO_OverrideRT, EFX_FWActive, EFX_FW7RT, EFX_FW8RT, EFX_AO_RTRayLength, EFX_AO_RTCameraFOV, EFX_AO_RTTemporalJitter, EFX_AO_RTJitterPattern);
    // View-space positions (the estimate's own camera model; the FoV comes
    // from the shared rtState resolver).
    float smTanV, smTanH;
    EFX_RT_TangentPair(rtState.cameraFov, smTanV, smTanH);
    float3 pC = EFX_RT_ViewPos(uv, dC, smTanV, smTanH);
    // Per-pair cross-section normals and depth-agreement weights. The
    // agreement window is the receiver's own depth window (the shared
    // Depth Falloff semantics): a pair whose depths drift from the center
    // by more than the window sits across a silhouette and contributes
    // (near) nothing.
    float agree = max(EFX_AO_DepthFalloff * max(dC, 0.05), 1.0e-3);
    float3 nAccum = 0.0.xxx;
    float wAccum = 0.0;
    // Four pair shapes (axis H, axis V, diagonal TL-BR, diagonal TR-BL);
    // each reconstructs a cross-section normal from the center and its
    // two opposing neighbors. The if-chain keeps the selection SM3-safe
    // (no dynamic indexing of a coordinate array).
    [unroll] for (int pair = 0; pair < 4; ++pair)
    {
        float dA, dB;
        if (pair == 0)      { dA = dL;  dB = dR; }
        else if (pair == 1) { dA = dU;  dB = dD; }
        else if (pair == 2) { dA = dTL; dB = dBR; }
        else                { dA = dTR; dB = dBL; }
        float3 pA = EFX_RT_ViewPos(uv, dA, smTanV, smTanH);
        float3 pB = EFX_RT_ViewPos(uv, dB, smTanV, smTanH);
        // The pair's cross-section normal: perpendicular to the line
        // through the pair, in the plane through the center. The sign
        // convention matches EFX_RT_NormalFromPositions (a camera-facing
        // surface's cross product points back toward the camera).
        // Normalized against its own length (the exact-normalize form with
        // an exact-zero guard, matching the sibling fallback path): the
        // SafeNormalize 1e-6 floor sat below every healthy 1-px cross
        // (|v|^2 ~ 1e-14..1e-11), so the helper returned a constant
        // ~1000x-scaled direction for all of them - benign while the scale
        // stayed common (the octahedral encode divides the scale out), but
        // a large-cross pair across an extreme depth discontinuity would
        // silently mix a differently-scaled vector into the weighted sum.
        // Own-length normalization keeps every pair a unit vector
        // regardless of its cross magnitude; an exactly-cancelled cross
        // contributes a zero vector (no direction evidence).
        float3 pairCross = cross(pC - pA, pB - pC);
        float pairCross2 = dot(pairCross, pairCross);
        float3 nPair = (pairCross2 > 0.0) ? pairCross * rsqrt(pairCross2) : float3(0.0, 0.0, 0.0);
        float wPair = exp2(-(abs(dA - dC) + abs(dB - dC)) / agree);
        nAccum += nPair * wPair;
        wAccum += wPair;
    }
    // Fall back to the plain cross normal when every pair disagreed (an
    // isolated pixel) OR the agreeing pairs' direction evidence cancelled
    // exactly (symmetric degenerate depth patterns): encoding a zero vector
    // would divide 0/0 in the octahedral encode, so the fallback supplies
    // the strongest same-surface evidence available instead.
    float3 smoothed = (wAccum > 1.0e-4 && dot(nAccum, nAccum) > 0.0) ? EFX_SafeNormalize(nAccum) : EFX_RT_NormalFromPositions(
        pC,
        EFX_RT_ViewPos(uv, dL, smTanV, smTanH), EFX_RT_ViewPos(uv, dR, smTanV, smTanH),
        EFX_RT_ViewPos(uv, dU, smTanV, smTanH), EFX_RT_ViewPos(uv, dD, smTanV, smTanH));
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
// scaffolding). The estimator core is the verbatim slice loop of the former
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
//     Lighting-family bent-normal bus publishes. The bitmask (impl 6) has
//     no arc to integrate; it and any degenerate accumulation fall back to
//     the geometric receiver normal.
// Parameters: uv/centerDepth locate the receiver; radiusUV is the (already
// quality- and implementation-scaled) screen-space radius; falloffWindow
// the shared depth window (consumed as the FalloffRange fraction);
// tanVG/tanHG/posCG/vsNormal the caller's camera model and (optionally
// smoothed) receiver normal; quality drives the slice x step ladder;
// edgeComplexity the adaptive policy's probe; asTargetMs/asMinRatio the
// caller's resolved frame-time guard budgets. Returns the occlusion in
// [0,1]; bentNormal carries the least-occluded direction.
// ---------------------------------------------------------------------------
float EFX_AO_GTAOVisibility(float2 uv, float centerDepth, float radiusUV, float falloffWindow,
                            float2 pixelPos, float tanVG, float tanHG, float3 posCG, float3 vsNormal,
                            int quality, float edgeComplexity, int samplingPolicy,
                            float asTargetMs, float asMinRatio, out float3 bentNormal)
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
    gtaoSteps = EFX_AdaptiveSampleCount(gtaoSteps, 1, samplingPolicy,
        edgeComplexity, EFX_AO_FrameTimeMs, asTargetMs, asMinRatio);
    // View size of one screen pixel at the receiver depth (the
    // reference's NDCToViewMul_x_PixelSize * viewspaceZ).
    float2 pixelViewSize = float2(2.0 * tanHG, 2.0 * tanVG) * pxG * max(centerDepth, 1.0e-3);
    float effectRadius = radiusUV * 2.0 * tanVG * max(centerDepth, 0.02);
    // The reference's falloff derivation (the adaptive-thickness reference's
    // horizon estimator): FalloffRange is a FRACTION of the effect radius,
    // so the weight band spans falloffFrom = R*(1-f) to R and
    // fades to exactly zero at the disc edge. The window value
    // feeds both roles (fraction and, through the radius product,
    // the band width) so the profile stays coherent; the 1e-6
    // floor guards the division at degenerate radius x fraction
    // products.
    float falloffFraction = clamp(falloffWindow, 0.01, 1.0);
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
    float2 noise2G = EFX_RT_SampleXi(EFX_RT_IGN(pixelPos), 0);
    float3 viewVecG = EFX_SafeNormalize(-posCG);
    // Bent-normal accumulation (the arc-integral implementations): the
    // per-slice unoccluded arc's midpoint direction in the slice plane,
    // weighted by the arc's angular span and the slice's projected normal
    // length - the average least-occluded direction.
    float3 bentAccum = 0.0.xxx;
    [loop] for (int slice = 0; slice < gtaoSlices; ++slice)
    {
        float sliceK = ((float)slice + noise2G.x) / (float)gtaoSlices;
        float phi = sliceK * 3.14159265359;
        float sinPhi = sin(phi);
        float cosPhi = cos(phi);
        float2 omega = float2(cosPhi, -sinPhi) * screenspaceRadius;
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
            [loop] for (int stepG = 0; stepG < gtaoSteps; ++stepG)
            {
                float stepBaseNoise = (float)(slice + stepG * gtaoSteps) * 0.6180339887;
                float stepNoise = frac(noise2G.y + stepBaseNoise);
                float sG = ((float)stepG + stepNoise) / (float)gtaoSteps;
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
                    // True pixel-space distance: convert the UV offset per
                    // axis through the pixel size, then take the length (the
                    // prior single-divisor form divided both axes by the x
                    // pixel size, overestimating y-dominant taps' stride by
                    // the aspect ratio - up to ~1.78x at 16:9 - and biasing
                    // their mip selection up to ~0.83 levels coarser).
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
                float sampleDist0 = max(length(sampleDelta0), 1.0e-5);
                float sampleDist1 = max(length(sampleDelta1), 1.0e-5);
                float3 sampleHorizonVec0 = sampleDelta0 / sampleDist0;
                float3 sampleHorizonVec1 = sampleDelta1 / sampleDist1;
                // The reference's thin-occluder falloff form (its
                // shipped compensation constant is 0.0, so the base
                // equals the plain distance; the compensation term is
                // kept visible for fidelity to the ported source).
                float falloffBase0 = length(float3(sampleDelta0.xy, sampleDelta0.z * 1.0));
                float falloffBase1 = length(float3(sampleDelta1.xy, sampleDelta1.z * 1.0));
                float weight0 = saturate(falloffBase0 * falloffMul + falloffAdd) * mipConf;
                float weight1 = saturate(falloffBase1 * falloffMul + falloffAdd) * mipConf;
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
            // union instead of stacking. The shared Depth Falloff
            // window shrinks a wedge toward its midpoint as the
            // sample leaves the range, and the sky (never an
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
            [loop] for (int stepG = 0; stepG < gtaoSteps; ++stepG)
            {
                float stepBaseNoise = (float)(slice + stepG * gtaoSteps) * 0.6180339887;
                float stepNoise = frac(noise2G.y + stepBaseNoise);
                float sG = ((float)stepG + stepNoise) / (float)gtaoSteps;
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
                    // True pixel-space distance: convert the UV offset per
                    // axis through the pixel size, then take the length (the
                    // prior single-divisor form divided both axes by the x
                    // pixel size, overestimating y-dominant taps' stride by
                    // the aspect ratio - up to ~1.78x at 16:9 - and biasing
                    // their mip selection up to ~0.83 levels coarser).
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
                    float sampleDist = max(length(sampleDelta), 1.0e-5);
                    // The wedge the sample subtends: from the front
                    // horizon (the visible surface point) to the
                    // assumed back face (the thickness push-out).
                    float3 frontDir = sampleDelta / sampleDist;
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
                    // The lineage's extent is (side*-fbh - N_angle + HALF_PI)/PI,
                    // which substituting -N_angle = +n becomes (side*-fbh + n +
                    // HALF_PI)/PI - the form below. (The prior `- n` was a sign
                    // flip that mirrored the bitmask wedge across the half-circle
                    // midline for any tilted normal; bit-identical at n=0, i.e.
                    // camera-facing normals, but wrong at grazing angles.)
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
                    // end == start - the former unclamped base
                    // (floor(1.0 * 32) = 32 + ceil(0) = 32) marked
                    // sector 31 covered for a zero-width wedge
                    // (spurious occlusion at the grazing extreme).
                    // Non-degenerate wedges (floor <= 31) are
                    // bit-identical to the former form.
                    int startSector = (int)min(floor(wedge.x * 32.0), 31.0);
                    int endSector = (int)min(startSector + ceil((wedge.y - wedge.x) * 32.0), 32.0);
                    [loop] for (int sector = startSector; sector < endSector; ++sector)
                    {
                        float hi = step(15.5, (float)sector);
                        float sectorBit = exp2((float)sector - hi * 16.0);
                        float mask = (hi < 0.5) ? maskLo : maskHi;
                        float q = floor(mask * rcp(sectorBit));
                        float bit = q - 2.0 * floor(q * 0.5);
                        covered += 1.0 - bit;
                        float newMask = mask + sectorBit * (1.0 - bit);
                        maskLo = (hi < 0.5) ? newMask : maskLo;
                        maskHi = (hi < 0.5) ? maskHi : newMask;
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
        : rcp((float)gtaoSlices);
    if (EFX_AO_Implementation == 5)
    {
        // The GTAO response shaping (FinalValuePower 0.8 and
        // the 0.03 visibility floor) belongs to the arc-integral
        // lineage only - the multi-contact AO AO_TYPE=1 reference applies a
        // plain saturate, which the ao mapping below carries.
        visibilityG = pow(max(1.0e-5, visibilityG), 0.8); // FinalValuePower 0.8
        visibilityG = max(0.03, visibilityG);
    }
    // Bent normal: the accumulated least-occluded direction when the arc
    // integration produced one, the geometric receiver normal otherwise
    // (the bitmask lineage and any degenerate accumulation). The length
    // test keeps a fully-occluded receiver (zero accumulator) on the
    // geometric normal instead of normalizing a zero vector.
    float bentLen = length(bentAccum);
    if (bentLen > 1.0e-4)
        bentNormal = bentAccum / bentLen;
    // The estimator yields VISIBILITY (1 = unoccluded); the effect
    // contract carries occlusion, so the mapping inverts it.
    return saturate(1.0 - visibilityG);
}

// ---------------------------------------------------------------------------
// Estimate pass: computes the current-frame occlusion (deterministic ring or
// ray-traced visibility estimator, with the temporal resolve for the Temporal
// Contact Rays implementation) and stores the payload into EFX_AO_Temporal
// (R = occlusion, G = resolved region factor - the RG16F handoff's two slots;
// on diagnostic frames the slots carry the view intermediates instead, R =
// occlusion and G = shadow term, and the store pass poisons the tag). The
// payload is the physical estimate: the composite applies the Strength
// mapping (every non-temporal configuration stores the shipped applied
// form, which the composite uses verbatim - bit-exact with the single-pass
// result). The diagnostic view 6 renders the stored slots directly.
// ---------------------------------------------------------------------------
void EFX_AO_EstimatePS(float4 pos : SV_Position, float2 uv : TEXCOORD,
                       out float4 payloadOut : SV_Target0,
                       out float2 bentOut : SV_Target1)
{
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
    float4 EFX_FW7RT = EFX_Kernel_Texel(7);
    float4 EFX_FW8RT = EFX_Kernel_Texel(8);
    const EFX_RTGlobalState rtState = EFX_Kernel_RTState(EFX_AO_OverrideRT, EFX_FWActive, EFX_FW7RT, EFX_FW8RT, EFX_AO_RTRayLength, EFX_AO_RTCameraFOV, EFX_AO_RTTemporalJitter, EFX_AO_RTJitterPattern);
    const bool rtEnableResolved = rtState.enabled;
    // Adaptive Sampling resolution (the shared override contract): texel 6.y
    // carries the framework's global Adaptive Sampling master switch. Without
    // the local override, a framework switch that is off resolves the policy
    // to Fixed Quality (0); without the framework the local selection applies.
    float4 EFX_FW6AS = EFX_Kernel_Texel(6);
    float4 EFX_FW9AS = 0.0.xxxx;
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
    const int debugMode = EFX_Kernel_Debug(EFX_AO_Debug, EFX_FWActive, (int)EFX_FW2.a);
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

    // 16-entry direction table: entries 0-11 are the shipped 12-tap set
    // (cardinal, diagonal and the 15-degree flanks) and MUST stay byte-stable
    // for the 4/8/12-tap tiers. Entries 12-15 complete the azimuth set
    // (75/105/195/345-degree flanks) for the Ultra 16-tap gather ladder -
    // the ladder was raised to 16 taps while the table still held 12, so the
    // outer four taps at Ultra read out of bounds (undefined directions) in
    // every non-Multi-Radius implementation. The added entries only affect
    // the previously undefined taps.
    const float2 directions[16] = {
        float2(1.0, 0.0), float2(-1.0, 0.0), float2(0.0, 1.0), float2(0.0, -1.0),
        float2(0.7071068, 0.7071068), float2(-0.7071068, 0.7071068),
        float2(0.7071068, -0.7071068), float2(-0.7071068, -0.7071068),
        float2(0.9659258, 0.2588190), float2(-0.9659258, 0.2588190),
        float2(0.2588190, -0.9659258), float2(-0.2588190, -0.9659258),
        float2(0.2588190, 0.9659258), float2(-0.2588190, 0.9659258),
        float2(-0.9659258, -0.2588190), float2(0.9659258, -0.2588190)
    };
    // Neutral bypass contract: with Strength 0 the applied estimate is
    // mathematically zero (saturate(occlusion * 0) = 0, and the shadow term
    // composes multiplicatively with that zero), so the raw layer is exactly
    // the source image and every axis/ring tap, ray march, adaptive-policy
    // evaluation and shadow march would be dead work. The estimator
    // therefore runs only while the effect can contribute AND the resolved
    // region is live (the composite provably discards the estimate
    // elsewhere); the uniform half of the activity folds into the region
    // gate's presence factor, so the stored region factor is exactly the
    // factor the composite applies - zero wherever the effect cannot
    // contribute, which keeps the composite neutral in every blend mode. The
    // effect-specific diagnostic (view 6) keeps the full path inside the
    // live region so its occlusion/shadow readout stays faithful at
    // Strength 0. The Strength/Debug half of the condition is
    // uniform-coherent (tunables); the region half is the same per-pixel
    // dynamic gate the composite applies.
    // Early-Bypass: present — Strength <= 0 or Intensity <= 0 (and not
    // debug 6) folds into aoActive = false; the region factor becomes zero
    // and the estimator branch below never enters, so the axis taps, the AO
    // ring, the GTAO dispatch, the ray march, the adaptive-policy evaluation
    // and the optional screen-space shadow march are all skipped
    // (bit-identical fast path to the source through the composite's
    // zero-region gate; debug 6 keeps the estimator alive through the
    // exemption). The Intensity term matches the GI/SSR uniform bypass:
    // at Intensity 0 the applied estimate is provably zero
    // (saturate(ao * 0) = 0, raw == src bit-exactly), so the full estimator
    // would be dead work. The bent-normal bus degrades to its (2, 2)
    // no-data sentinel exactly as it already does at Strength 0 (the
    // consumers' guidance sliders safely fall back), keeping the two master
    // gates' bus behavior identical. Both gates are uniform-coherent
    // (tunables, per draw).
    const bool aoActive = (EFX_AO_Strength > 0.0 && EFX_AO_Intensity > 0.0) || debugMode == 6;
    // Bent-normal bus payload (the Lighting-family cross-effect bus): the
    // no-data sentinel by default; the GTAO dispatch fills the true bent
    // normal (arc-integral implementations) or the geometric receiver
    // normal, and the ray-traced path publishes its reconstructed geometric
    // normal. Written to the shared EchelonFX_BentNormals MRT target at the
    // pass end; GI/SSR consumers validate EFX_RT_AOBusFresh and their own
    // guidance sliders before reading it.
    float2 bentBus = float2(2.0, 2.0);
    // The GTAO dispatch's bent normal (set by the branch below; oct-encoded
    // into bentBus at the branch exit).
    float3 gtaoBentNormal = float3(0.0, 0.0, 1.0);
    float centerDepth = EFX_SampleDepth(uv);
    // Region sky gate at 0.99999 (this effect's lineage): the last sliver of
    // the depth range is excluded from the region entirely. Deliberately
    // distinct from the shared marcher sky constant EFX_RT_SKY_Z = 0.999:
    // the RT estimators treat [0.999, 0.99999) receivers as live region
    // whose rays sky-escape (an unoccluded miss, the correct occlusion
    // answer for a receiver facing open sky), while the deterministic
    // estimators keep computing there (their far-geometry neighbors are
    // real data until the true far plane). Unifying the two thresholds
    // would silently remove occlusion from genuinely far geometry.
    float geoPresence = (centerDepth < 0.99999) ? 1.0 : 0.0;
    // Pre-sampled-depth gate form: the estimate pass already holds the
    // pixel's linearized depth (sampled above for the geo-presence probe),
    // so the D-form consumes it instead of re-fetching the same texel the
    // uv form would (bit-identical - identical clamp and linearization -
    // one depth fetch saved per pixel in every non-collapsed configuration,
    // the same pattern the SSGI/VolumetricFog/DepthOfField estimates use).
    float region = EFX_Kernel_DepthGateD(centerDepth, depthState, geoPresence * (aoActive ? 1.0 : 0.0));
    float ao = 0.0;
    float shadowTerm = 1.0;
    // Temporal resample support for the effect-specific diagnostic.
    // (The former rtHitFraction diagnostic intermediate was a dead store: no
    // diagnostic handoff ever read it, and the hitCount feeder existed solely
    // for it - both removed.)
    float temporalSupport = 0.0;
    // Adaptive complexity is derived inside whichever estimator runs; the
    // shadow march below reuses it, so it lives at this scope.
    float edgeComplexity = 1.0;
    if (aoActive && region > 0.0)
    {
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
        if (EFX_AO_IndoorOutdoor > 0.0 || rtEnableResolved
            || (EFX_AO_Implementation >= 5 && EFX_AO_Implementation <= 8))
        {
            dl = EFX_SampleDepth(uv - float2(px.x, 0));
            dr = EFX_SampleDepth(uv + float2(px.x, 0));
            du = EFX_SampleDepth(uv - float2(0, px.y));
            dd = EFX_SampleDepth(uv + float2(0, px.y));
        }
        // Indoor/outdoor classifier (shared EFX_IndoorFactor): rtEmphasis gates
        // the RT occlusion and the Shadow Casting directional march in open
        // areas (vast outdoor depth ranges produce march streak/band artifacts)
        // and adapts Depth Bias / Depth Falloff indoors. Gated by IndoorOutdoor
        // (uniform-coherent): at 0 the classifier is skipped and rtEmphasis is
        // 1.0 (bit-identical).
        float indoor = 1.0;
        if (EFX_AO_IndoorOutdoor > 0.0)
        {
            indoor = EFX_IndoorFactor(centerDepth, float4(dl, dr, du, dd));
            // Tier-2 environment openness probe (shared EFX_EnvironmentOpenness):
            // four corner taps at 3% screen distance detect background/sky/
            // horizon beyond the 1px cardinal ring. Combined as indoor * (1 -
            // openness) so it only suppresses enclosure (the 1px ring cannot see
            // past a doorway/porch cover; the wide probe catches the open sky
            // beyond). Already inside the IndoorOutdoor > 0 gate above, so zero
            // extra cost when the adaptation is disabled.
            float openness = EFX_EnvironmentOpenness(uv, centerDepth);
            indoor *= (1.0 - openness);
        }
        float rtEmphasis = lerp(1.0, indoor, EFX_AO_IndoorOutdoor);
        if (rtEnableResolved)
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
                // Aspect-correct view-space camera model (Ray-Tracing FoV).
                // The in-file clamp keeps a hand-edited preset value outside
                // the slider span from collapsing the tangent to zero; the
                // Kernel resolvers clamp the same way.
                float tanV, tanH;
                EFX_RT_TangentPair(rtState.cameraFov, tanV, tanH);
                float3 posC = EFX_RT_ViewPos(uv, centerDepth, tanV, tanH);
                float3 posL = EFX_RT_ViewPos(uv - float2(px.x, 0), dl, tanV, tanH);
                float3 posR = EFX_RT_ViewPos(uv + float2(px.x, 0), dr, tanV, tanH);
                float3 posU = EFX_RT_ViewPos(uv - float2(0, px.y), du, tanV, tanH);
                float3 posD = EFX_RT_ViewPos(uv + float2(0, px.y), dd, tanV, tanH);
                float3 normalApprox = EFX_RT_NormalFromPositions(posC, posL, posR, posU, posD);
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
                float radiusUV = min(EFX_AO_Radius / max(centerDepth, 0.02), 0.12) * EFX_AO_RadiusScaleFactor;
                float rayLen = radiusUV * 2.0 * tanV * max(centerDepth, 0.02) * rtState.rayLength;
                // SOTA ray/step ladder: power-of-2 ray counts (1/2/4/8) exploit
                // the R2 stratification of EFX_RT_SampleXi at dyadic sample
                // counts (the lattice's optimal stratification points), so each
                // tier's added rays halve the per-pixel variance instead of
                // just adding one more direction. Step counts 8/12/16/24 keep
                // the front-load near-origin density while extending the far
                // reach at Ultra for distant occluder events the former 16-step
                // march could not reach. The Hi-Z estimators (4/6) keep their
                // own hzSteps ladder below; this only governs the t-march
                // estimators (0/1/2/3/5).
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
                // The selector distinction (the temporal entries' documented
                // behavior): Temporal Contact Rays (2) and Temporal Hi-Z
                // Visibility Rays (6) force the per-frame noise rotation so
                // "the stochastic noise resolves over frames instead of
                // standing still" (the tooltips' contract) - the temporal
                // accumulation above converges the rotating noise to a smooth
                // result. The static siblings (0/4) keep the framework's
                // Temporal Jitter toggle verbatim: the standing-still noise
                // pattern is their documented character (stable, but the
                // grain pattern holds still until the camera moves). All
                // implementations still route through the temporal
                // accumulation chain (the shimmer cure stands).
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
                    float2 hzXi = EFX_RT_SampleXi(jitter, 0);
                    float3 hzRayDir = EFX_RT_CosineDirection(hzXi, normalApprox, tangent, bitangent);
                    float3 hzRayOrigin = posC + normalApprox * (max(centerDepth, 0.02) * 5.0e-4);
                    int hzSteps = (quality == 0) ? 4 : ((quality == 1) ? 8 : ((quality == 2) ? 16 : 32));
                    // The shared Sampling Policy contract scales the march step
                    // budget of every implementation (bit-identical at the
                    // default Fixed Quality policy, which returns the request
                    // unchanged): the Hi-Z ladder routes through the same
                    // resolver as the t-march estimators, so the opt-in
                    // policies modulate the leap budget too.
                    hzSteps = EFX_AdaptiveSampleCount(hzSteps, min(4, hzSteps), samplingPolicyResolved,
                        edgeComplexity, EFX_AO_FrameTimeMs, asTargetMs, asMinRatio);
                    float hzOcclusion = 0.0;
                    bool hzHit = false;
                    float hzT = 0.0;
                    float2 hzPrevUV = uv;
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
                        // Mip selection: the PIXEL distance traveled since
                        // the last position determines the pyramid level
                        // (log2 of the pixel stride, clamped to [0, 5]). A
                        // leap that covers many pixels reads a coarser mip.
                        // The delta is taken in UV space (screen footprint),
                        // not view space: the prior (pos - prevPos).xy form
                        // multiplied a view-space distance by the buffer size
                        // without the perspective division, biasing the
                        // selected level by log2(2·tan·z) — up to ~2 mips too
                        // coarse in the background (leap targets landed
                        // deeper than the true band entry, weakening the
                        // position-anchored hit band) and too fine near the
                        // camera (wasted fine-mip fetches, weaker leaps).
                        float2 hzStepDelta = (hzUV - hzPrevUV) * float2(BUFFER_WIDTH, BUFFER_HEIGHT);
                        float hzStepPix = max(length(hzStepDelta), 1.0);
                        int hzMip = (int)clamp(log2(hzStepPix), 0.0, 5.0);
                        float hzDepth = EFX_RT_HiZSample(hzUV, hzMip);
                        // Hit test (the stochastic AO lineage): the floor
                        // gates a mip-0 true-surface fetch, and the thickness
                        // window anchors to the CURRENT march position's view
                        // depth (the reference's maxThickness = currentPos.z *
                        // 0.6 form). The prior floor-anchored window
                        // (centerDepth * fraction) narrowed the band for
                        // deeper-going rays as their z grew past it and widened
                        // it for shallower-going rays - the opposite of the
                        // reference's position-anchored form. The true-surface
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
                                hzW = hzW * hzW * pow(1.0 - hzT, 1.2) * 1.4;
                                hzOcclusion = saturate(hzOcclusion + hzW);
                                hzHit = true;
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
                        // same target - just inside the hit band's surface-side
                        // edge (a 0.1 fraction of the thickness above the
                        // min depth) - so the next
                        // iteration's hit test resolves the crossing instead
                        // of stepping past it. The leap fires whenever the
                        // band target is AHEAD (leapZ > 0), landing exactly at
                        // the band entry regardless of the step budget: a
                        // coarse budget records the same 0.1-thickness entry
                        // weight as a fine one (an earlier leapZ > baseStepZ
                        // guard let coarse steps overshoot the target - deep-
                        // edge near-zero weights or a full band tunnel - so
                        // the same occluder darkened differently per quality
                        // level). When the target lies behind the ray's
                        // travel no footprint bound exists: take the
                        // conservative base step. The former unsigned-gap form
                        // leapt forward by the distance to an UNREACHABLE
                        // deeper surface on every -z ray - an arbitrary skip
                        // with no surface bound that could cross nearer
                        // occluders' hit bands untested (under-occlusion for
                        // the Hi-Z implementations).
                        float bandTarget = hzDepth + hzMaxThickness * 0.1;
                        float leapZ = (hzRayDir.z > 0.0)
                            ? (bandTarget - hzRayPos.z)
                            : (hzRayPos.z - bandTarget);
                        if (leapZ > 0.0)
                            hzT += leapZ / max(abs(dzPerT), EFX_EPSILON);
                        else
                            hzT += 1.0 / (float)hzSteps;
                        hzPrevUV = hzUV;
                    }
                    ao = hzOcclusion;
                }
                if (EFX_AO_RTImplementation != 4 && EFX_AO_RTImplementation != 6)
                {
                float occludedAccum = 0.0;
                [loop] for (int ray = 0; ray < rtRays; ++ray)
                {
                    float2 xi = EFX_RT_SampleXi(jitter, ray);
                    float3 rayDir = EFX_RT_CosineDirection(xi, normalApprox, tangent, bitangent);
                    float strideZ = abs(rayDir.z) * rayLen / (float)rtSteps;
                    float thicknessZ = max(strideZ * 1.25, falloffWindow);
                    // Contact-ray origin bias (the stochastic AO lineage): the
                    // ray starts lifted off the receiver along its own normal,
                    // so the staircase depth pattern of a sloped surface cannot
                    // band-hit its own steps in the first strides (the
                    // first-sample guard handles the texel itself; this handles
                    // the next few strides on grazing geometry).
                    float3 rayOrigin = posC + normalApprox * (max(centerDepth, 0.02) * 5.0e-4);
                    EFX_RT_MarchResult march = EFX_RT_MarchView(rayOrigin, rayDir, rayLen, rtSteps, thicknessZ,
                        tanV, tanH, 0, strideMode, 1);
                    if (march.hit && !march.sky)
                    {
                        // Distance falloff: the Stochastic, Long-Range and
                        // Temporal estimators use the squared (1-t)^2 form;
                        // the Exponential-March variant uses the exponential-AO
                        // lineage's exp(-normalizedDistance*15) where
                        // normalizedDistance = hitDistance / depth (the lineage's
                        // own normalization). march.t is the t-fraction along
                        // rayLen, so hitDistance ~= march.t * rayLen and
                        // normalizedDistance = march.t * rayLen / depth; rayLen
                        // already scales with depth (rayLen = radiusUV * 2 *
                        // tanV * depth * RayLength), so the depth cancels and
                        // the normalized distance reduces to march.t * radiusUV
                        // * 2 * tanV * RayLength - a value around 0.1 at the ray
                        // end for typical configs, giving exp(-1.5) ~= 0.22 there
                        // (a mild near-field weight, as the lineage intends).
                        // The prior exp(-march.t*15) used the raw t-fraction as
                        // the normalized distance, which was ~10x too aggressive
                        // (exp(-15) ~= 3e-7 at the ray end - near-zero
                        // occlusion for any hit past the first few percent of
                        // the march).
                        float normalizedDist = march.t * rayLen / max(centerDepth, 0.02);
                        float falloff = (EFX_AO_RTImplementation == 3)
                            ? exp(-normalizedDist * 15.0)
                            : (1.0 - march.t) * (1.0 - march.t);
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
                            float2 secXi = EFX_RT_SampleXi(jitter, ray + 100);
                            float3 secDir = EFX_RT_CosineDirection(secXi, hitNormal, secTan, secBitan);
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
                }
                float occlusion = occludedAccum / max((float)rtRays, 1.0);
                ao = saturate(occlusion);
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
                    if (EFX_AO_HistoryWeight > 0.0 && EFX_Motion_Published(EFX_AO_FrameCount))
                    {
                        float4 motion = EFX_Motion_Sample(uv);
                        float confidenceThreshold = EFX_AO_OverrideMotion ? EFX_AO_MotionConfidence : -1.0;
                        // The AO history layout is RG16F: the frame tag rides
                        // in green (an RG16F sampler fills alpha with 1, so
                        // the shared chain must read the tag from the channel
                        // the layout actually carries). The helper returns
                        // the final feedback factor (History Weight scaled by
                        // the resample support and, when enabled, the
                        // adaptive-feedback and motion-decay modulations).
                        float4 history = EFX_RT_TemporalHistory(uv, centerDepth, EFX_RT_AOHistoryPoint,
                            motion, (float)EFX_AO_FrameCount, confidenceThreshold,
                            true, true, ao.xxx, EFX_AO_HistoryWeight,
                            EFX_AO_AdaptiveFeedback, EFX_AO_MotionDecay, EFX_AO_CatmullRomHistory);
                        temporalSupport = history.a;
                        ao = lerp(ao, history.r, history.a);
                    }
                }
            }
        }
        else
        {
            // SOTA deterministic gather ladder: 4/8/12/16 samples (was 4/6/8/12).
            // The denser kernel at the higher tiers reduces per-pixel variance
            // ~2x at Ultra (16 vs 12 taps) for the same depth-aware bilateral
            // weight, and the dyadic intermediate (8 at Balanced) matches the
            // R2 stratification of the ray-traced path's hemisphere sampler.
            int requestedSamples = (quality == 0) ? 4 : ((quality == 1) ? 8 : ((quality == 2) ? 12 : 16));
            float contactMode = (EFX_AO_Implementation == 4) ? 1.0 : 0.0;
            // View-relative radius: the screen-space footprint shrinks with distance so a
            // given radius covers a consistent world-space neighborhood. Without this,
            // near-field geometry inflates the kernel and paints artificial halos.
            float radiusUV = min(EFX_AO_Radius / max(centerDepth, 0.02), 0.12) * EFX_AO_RadiusScaleFactor;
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
                // Performance Opportunity: rendering the GTAO estimate at
                // half-resolution with bilateral upsample would be ~4x
                // faster at Ultra (currently 81 horizon samples/pixel at
                // full resolution: the 9x9 dual-direction arc grid the
                // Ultra tier resolves; each sample is a depth fetch against
                // the receiver's view-space horizon). Half-res quarters the
                // pixel count while the bilateral upsample preserves
                // silhouette edges (the dominant AO feature).
                // ---------------------------------------------------------
                float2 pxG = ReShade::PixelSize;
                // The 1 px cardinal ring reuses the estimator's hoisted fetches
                // above (identical sampler, identical UV expression, identical
                // linearization - bit-identical values); the former re-fetch
                // paid 4 duplicate depth fetches per pixel whenever the
                // indoor/outdoor adaptation was active alongside a GTAO
                // implementation. The hoist guard includes the GTAO dispatch
                // (implementations 5-8) for exactly this consumer.
                float dlG = dl;
                float drG = dr;
                float duG = du;
                float ddG = dd;
                // View-space camera model (the Ray-Tracing FoV control; the
                // in-file clamp mirrors the other consumers).
                float tanVG, tanHG;
                EFX_RT_TangentPair(rtState.cameraFov, tanVG, tanHG);
                float3 posCG = EFX_RT_ViewPos(uv, centerDepth, tanVG, tanHG);
                float3 posLG = EFX_RT_ViewPos(uv - float2(pxG.x, 0), dlG, tanVG, tanHG);
                float3 posRG = EFX_RT_ViewPos(uv + float2(pxG.x, 0), drG, tanVG, tanHG);
                float3 posUG = EFX_RT_ViewPos(uv - float2(0, pxG.y), duG, tanVG, tanHG);
                float3 posDG = EFX_RT_ViewPos(uv + float2(0, pxG.y), ddG, tanVG, tanHG);
                float3 vsNormal = EFX_RT_NormalFromPositions(posCG, posLG, posRG, posUG, posDG);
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
                    // roughly twice a single GTAO estimate. The published
                    // bent normal comes from the coarse layer (the
                    // broad-scale least-occluded direction).
                    // -----------------------------------------------------
                    float3 bentCoarse, bentContact;
                    float aoCoarse = EFX_AO_GTAOVisibility(uv, centerDepth, radiusUV, falloffWindow,
                        pos.xy, tanVG, tanHG, posCG, vsNormal, quality, edgeComplexity, samplingPolicyResolved, asTargetMs, asMinRatio, bentCoarse);
                    float aoContact = EFX_AO_GTAOVisibility(uv, centerDepth, radiusUV * EFX_AO_ContactRadiusScale, falloffWindow,
                        pos.xy, tanVG, tanHG, posCG, vsNormal, quality, edgeComplexity, samplingPolicyResolved, asTargetMs, asMinRatio, bentContact);
                    ao = 1.0 - (1.0 - aoCoarse) * (1.0 - aoContact);
                    gtaoBentNormal = bentCoarse;
                }
                else
                {
                    ao = EFX_AO_GTAOVisibility(uv, centerDepth, radiusUV, falloffWindow,
                        pos.xy, tanVG, tanHG, posCG, vsNormal, quality, edgeComplexity, samplingPolicyResolved, asTargetMs, asMinRatio, gtaoBentNormal);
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
                // from the depth difference against the screen-space
                // radius, the explicit view-bias subtracts from the
                // horizon sine to suppress the self-occlusion that
                // plagues near-viewing angles, and the per-slice
                // occlusion accumulates across the slices. Distinct
                // character from the GTAO estimators (smoother, less
                // contrasty) thanks to the explicit bias and the
                // multi-quad radial distribution. Shares the
                // view-relative radius and the shared depth-falloff
                // window. Quality ladder: 1/2/3/4 slices at
                // Performance / Balanced / Quality / Ultra, four
                // taps per slice (4/8/12/16 total depth taps,
                // matching the shared quality scale). Strength and
                // Intensity are applied at the composite stage as
                // for every other implementation; the estimator
                // itself yields raw occlusion in [0,1].
                // -----------------------------------------------------
                int hbaoSlices = (quality == 0) ? 1
                               : (quality == 1) ? 2
                               : (quality == 2) ? 3 : 4;
                // Per-pixel deterministic jitter so the slice
                // directions rotate per-pixel without temporal
                // flicker (the shared IGN hash + R2 sequence the
                // ray-traced estimator uses). The x channel rotates
                // the slice angle, the y channel is reserved for a
                // future per-tap stride dither.
                float2 hbaoNoise = EFX_RT_SampleXi(EFX_RT_IGN(pos.xy), 0);
                float hbaoSliceInv = rcp((float)max(hbaoSlices, 1));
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
                        // Multi-quad radial distribution: (t+0.5)/4
                        // places each tap at the midpoint of its
                        // quarter, so the four taps cover the full
                        // occlusion radius without a wasted
                        // zero-radius first sample.
                        float maxHorizon = 0.0;
                        [loop] for (int t = 0; t < 4; ++t)
                        {
                            float sampleRadius = ((float)t + 0.5) * 0.25 * radiusUV;
                            float2 sampleUV = uv + sliceDir * sampleRadius;
                            float sampleDepth = EFX_SampleDepth(sampleUV);
                            // Horizon angle from the depth difference
                            // and the screen-space radius (the HBAO+
                            // lineage's geometric form). The depth-
                            // delta carries the shared Depth Bias so
                            // the horizon ignores the receiver's own
                            // surface shell (the suite's shared self-
                            // occlusion rejection).
                            float dz = sampleDepth - centerDepth - EFX_AO_Bias;
                            float horizon = atan2(dz, max(sampleRadius, EFX_EPSILON));
                            // Soft depth window so far geometry fades
                            // out of the estimate (the shared Depth
                            // Falloff). The weight scales the horizon
                            // so an out-of-window sample cannot raise
                            // the slice's horizon over a real
                            // occluder in the same slice.
                            float falloffWeight = saturate(1.0 - abs(sampleDepth - centerDepth) / falloffWindowFloor);
                            horizon *= falloffWeight;
                            maxHorizon = max(maxHorizon, horizon);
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
                ao = saturate(1.0 - hbaoAccum);
            }
            else
            {
                // Cache the cardinal depths because they are the first four AO taps anyway.
                // Adaptive modes derive local geometric complexity from these same samples,
                // so no additional depth reads are required for the decision.
                float4 axisDepths = float4(
                    EFX_SampleDepth(uv + float2(radiusUV, 0.0)),
                    EFX_SampleDepth(uv - float2(radiusUV, 0.0)),
                    EFX_SampleDepth(uv + float2(0.0, radiusUV)),
                    EFX_SampleDepth(uv - float2(0.0, radiusUV)));
                if (samplingPolicyResolved == 1 || samplingPolicyResolved == 3)
                {
                    float depthRange = max(max(abs(axisDepths.x - centerDepth), abs(axisDepths.y - centerDepth)),
                                           max(abs(axisDepths.z - centerDepth), abs(axisDepths.w - centerDepth)));
                    edgeComplexity = saturate(depthRange * 32.0);
                }
                int sampleCount = EFX_AdaptiveSampleCount(requestedSamples, min(4, requestedSamples),
                    samplingPolicyResolved, edgeComplexity, EFX_AO_FrameTimeMs,
                    asTargetMs, asMinRatio);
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
                // View-space receiver position for the geometric horizon (the
                // HBAO lineage): aoPosC anchors the per-sample view-space
                // distance the geometricHorizon term divides by. The receiver
                // normal is NOT reconstructed for the deterministic gather: the
                // former nDotD = max(0, dot(normal, normalize(toSample)))
                // multiplicative weight crushed valid occluders on camera-facing
                // surfaces (where the normal points at the camera and lateral
                // occluders gave nDotD ~= 0), which is why Compact SSAO (impl 0,
                // no horizon-accumulation boost) rendered invisible without ray
                // tracing. Normal-awareness stays in the geometricHorizon term
                // (depthDelta / view-space distance = the horizon sine), and
                // non-occluders are already excluded by the depthDelta sign, so
                // the nDotD weight was redundant as well as harmful. Removing it
                // also drops the 4 neighbor depth fetches + 4 ViewPos calls the
                // normal reconstruction cost per deterministic-gather pixel.
                float aoTanV, aoTanH;
                EFX_RT_TangentPair(rtState.cameraFov, aoTanV, aoTanH);
                float3 aoPosC = EFX_RT_ViewPos(uv, centerDepth, aoTanV, aoTanH);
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
                    float2 sampleUV = uv + directions[dirIndex] * (radiusUV * radiusScale);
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
                    // to the former fixed constant).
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
        if (EFX_AO_Shadows && EFX_AO_ShadowStrength > 0.0 && EFX_AO_ShadowDistance > 0.0 && centerDepth < 0.99999)
        {
            // Shadow marching uses its own quality ladder (4/8/12/16), routes
            // through the shared adaptive policy, and stays clamped to 16 taps.
            int shadowRequested = (quality == 0) ? 4 : ((quality == 1) ? 8 : ((quality == 2) ? 12 : 16));
            int shadowCount = EFX_AdaptiveSampleCount(shadowRequested, min(4, shadowRequested),
                samplingPolicyResolved, edgeComplexity, EFX_AO_FrameTimeMs,
                asTargetMs, asMinRatio);
            // Tier 2 wiring: the march core is opt-in (default = the
            // historical screen-space march, bit-identical); the shared
            // view-space core runs through the same quality ladder, the same
            // adaptive policy and the same shared Ray Length multiplier as
            // every RT consumer.
            if (EFX_AO_ShadowMarchCore == 0)
                shadowTerm = EFX_AO_ShadowTerm(uv, centerDepth, min(shadowCount, 16));
            else
                shadowTerm = EFX_AO_ShadowTermViewSpace(uv, centerDepth, min(shadowCount, 16),
                                                        rtState.cameraFov, rtState.rayLength);
        }
        // Physical payload: occlusion composed with the directional shadow
        // term (a visibility estimate like the occlusion itself), BEFORE the
        // artistic Strength - the composite applies Strength exactly once, so
        // the slider never poisons the temporal history. shadowTerm stays
        // exactly 1.0 whenever the march is skipped, so the composition is
        // exact in every skipped configuration. The indoor/outdoor classifier
        // gates both the RT occlusion (rtOcclusionGate) and the shadow application
        // (lerp toward 1.0 outdoors) so ray-traced AO and the directional
        // shadow march are pronounced indoors and limited in open areas. At
        // IndoorOutdoor = 0 rtEmphasis is 1.0 and both factors collapse to the
        // historical behavior (bit-identical). rtOcclusionGate gates ONLY the
        // RT occlusion term (1.0 when RT is disabled); the shadow term is gated
        // separately by rtEmphasis regardless of the RT toggle.
        float rtOcclusionGate = rtEnableResolved ? rtEmphasis : 1.0;
        ao *= rtOcclusionGate * lerp(1.0, shadowTerm, rtEmphasis);
    }
    // The stored payload: ALWAYS the physical pre-Strength occlusion (the
    // composite applies Strength exactly once, so the slider never poisons
    // the temporal history). The historical split — temporal stores carrying
    // the physical estimate while non-temporal stores carried the applied
    // saturate(occlusion * Strength) form — was collapsed when all RT
    // implementations were routed through the shared temporal chain: the
    // deterministic path stores pre-Strength as well, and the composite
    // applies Strength uniformly (bit-identical to the former
    // Strength-scaled store + verbatim composite read on that path).
    // Domain note (resolved): because every configuration now stores the
    // same pre-Strength domain, switching a temporal implementation on or
    // off no longer crosses a domain boundary — the former freshly-tagged
    // wrong-domain history transition artifact cannot occur; the only
    // transition cost is the ordinary first-frame history warm-up.
    float payload = ao;
    // Diagnostic handoff: the effect-specific view renders the estimator's
    // real intermediates through the payload slots (the composite pass
    // returns them directly); the region factor rides in G unchanged. The
    // pinned contract keeps all three intermediates in the slot expression;
    // the RG16F handoff target keeps exactly two lanes, so the documented
    // view-6 readout shows B = 0 (the third slot's lane never survives the
    // write - the expression remains the contract's documentation-of-intent).
    float3 diagnostic = (debugMode == 6)
        ? (rtEnableResolved
            ? float3(saturate(payload), shadowTerm,
                     temporalSupport)
            : float3(saturate(payload), shadowTerm, centerDepth))
        : saturate(payload).xxx;
    // RG16F handoff slot layout (the temporal contract): R = the payload slot
    // (the accumulated occlusion - or the diagnostic's occlusion slot on
    // diagnostic frames), G = the resolved region factor (or the diagnostic's
    // shadow slot, which the composite's debug branch renders without the
    // region gate and the store pass poisons the tag for). The write's upper
    // lanes never survive the RG16F render target, so the region factor MUST
    // ride the green slot on the accumulation path: the former
    // float4(payload.xxx, region) form wrote the payload into both visible
    // slots, so the composite read the occlusion value as its region gate
    // (the AO layer faded by its own estimate) and the store pass poisoned
    // zero-occlusion texels instead of zero-region ones.
    payloadOut = (debugMode == 6)
        ? float4(diagnostic, 0.0)
        : float4(payload, region, 0.0, 0.0);
    bentOut = bentBus;
}

// ---------------------------------------------------------------------------
// Composite pass: applies the Strength mapping to the stored payload (the
// historical single-pass form for every non-temporal configuration, which
// already carries it bit-exactly), routes the result through the shared
// blending / Debanding & Dithering contracts, and
// renders the shared and effect-specific debug views.
// ---------------------------------------------------------------------------
float4 EFX_AO_CompositePS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    float4 src = EFX_SampleColor(uv);
    float4 EFX_FW0 = EFX_Kernel_Texel(0);
    float4 EFX_FW1 = EFX_Kernel_Texel(1);
    float4 EFX_FW2 = EFX_Kernel_Texel(2);
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_AO_FrameCount);
    // Ray Tracing resolution (the shared override contract): texel 7.x carries
    // the framework's global Enable Ray Tracing master switch. Without the
    // local override, the framework switch gates the ray-traced estimator;
    // without the framework the local Override Ray Tracing toggle applies.
    float4 EFX_FW7RT = EFX_Kernel_Texel(7);
    float4 EFX_FW8RT = EFX_Kernel_Texel(8);
    const EFX_RTGlobalState rtState = EFX_Kernel_RTState(EFX_AO_OverrideRT, EFX_FWActive, EFX_FW7RT, EFX_FW8RT, EFX_AO_RTRayLength, EFX_AO_RTCameraFOV, EFX_AO_RTTemporalJitter, EFX_AO_RTJitterPattern);
    const bool rtEnableResolved = rtState.enabled;
    const EFX_DepthState depthState = EFX_Kernel_DepthState(EFX_AO_OverrideDepth, EFX_AO_DepthLayer, EFX_AO_DepthNear, EFX_AO_DepthFar, EFX_AO_DepthCull, EFX_AO_DepthAvailable, EFX_FWActive, EFX_FW0, EFX_FW1);
    const int blendMode = EFX_Kernel_PickI(EFX_AO_OverrideBlend, EFX_AO_Blend, EFX_FWActive, (int)EFX_FW2.x, EFX_KERNEL_BLEND_MODE);
    const float opacity = EFX_Kernel_PickF(EFX_AO_OverrideBlend, EFX_AO_Opacity, EFX_FWActive, EFX_FW2.y, EFX_KERNEL_OPACITY);
    const int debugMode = EFX_Kernel_Debug(EFX_AO_Debug, EFX_FWActive, (int)EFX_FW2.a);
    float4 EFX_FW4 = EFX_Kernel_Texel(4);
    float4 EFX_FW5 = EFX_Kernel_Texel(5);
    const EFX_DebandDitherState ddState = EFX_Kernel_DebandDitherState(EFX_AO_OverrideDD, EFX_AO_DebandMode, EFX_AO_DebandStrength, EFX_AO_DebandThreshold, EFX_AO_DebandSampling, EFX_AO_DitherMode, EFX_AO_DitherStrength, EFX_AO_OutputBitDepth, EFX_FWActive, EFX_FW4, EFX_FW5, (int)EFX_FW2.z);
    float4 EFX_FW10 = EFX_Kernel_Texel(10);
    float4 EFX_FW11 = EFX_Kernel_Texel(11);
    const EFX_GrainState grainState = EFX_Kernel_GrainState(EFX_AO_OverrideGrain, EFX_AO_Grain, EFX_AO_GrainAmount, EFX_AO_GrainSize,
                                                            EFX_AO_GrainAnchor, EFX_AO_GrainShadowReach, EFX_AO_GrainHighlightReach,
                                                            EFX_AO_GrainDecorrelation, EFX_FWActive, EFX_FW10, EFX_FW11);
    if (!depthState.usable)
        return EFX_DebugOutput(src, src, src, debugMode, float3(1.0, 0.0, 1.0), uv, EFX_FWActive,
                               depthState.layer, depthState.nearBound, depthState.farBound, depthState.cull, depthState.usable);
    // The effect-specific diagnostic handoff: view 6 renders the estimator
    // intermediates the estimate pass stored in the payload slots. The
    // payload fetch is hoisted above the diagnostic branch so both forms
    // share one fetch expression (the former textual duplicate - same
    // sampler, same coordinate - was bit-identical: exactly one fetch
    // executes per path, now written once).
    float4 stored4 = tex2Dlod(EFX_AO_TemporalPoint, float4(EFX_ClampUV(uv), 0.0, 0.0));
    if (debugMode == 6)
        return float4(stored4.rgb, 1.0);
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
        float openness = EFX_EnvironmentOpenness(uv, dbgDepth);
        indoor *= (1.0 - openness);
        float3 dbg = float3(0.0, indoor * 0.85, (1.0 - indoor) * 0.85) + src.rgb * 0.15;
        return float4(dbg, 1.0);
    }
    float2 stored = stored4.rg;
    float payload = stored.r;
    // Spatial filter: smooth the raw RT estimate to reduce stochastic noise
    // The region factor the estimate pass resolved (depth range x presence x
    // the uniform-coherent Strength/Debug activity). Extracted before the
    // spatial filter so the filter can skip when the effect is bypassed
    // (region == 0) — at Strength = 0 the estimate payload is already 0, so
    // filtering it costs 9 depth fetches + 8 temporal fetches to produce 0.
    float region = stored.g;
    if (rtEnableResolved && EFX_AO_RTSpatialFilter > 0.0 && region > 0.0)
    {
        float centerDepth = EFX_SampleDepth(uv);
        // SOTA depth-adaptive bilateral threshold: the hardcoded 0.01 was a
        // fixed compromise that over-blurred near-depth contact (where 0.01 is
        // a large fraction of the receiver depth - the AO contact darkening
        // smeared across the very silhouettes it is meant to sharpen) and
        // under-accepted far-depth neighbors (where the depth buffer's
        // precision is finer and the same world-distance produces a smaller
        // depth step - distant occlusion averaged too aggressively). The
        // depth-relative form max(centerDepth * 0.02, 0.005) keeps the
        // historical 0.01 behavior at the mid-range (centerDepth = 0.5),
        // tightens near edges (preserves contact sharpness where it is most
        // visible) and widens far (accepts the precision-matched neighbors
        // distant occlusion needs). Bit-identical at the mid-range default,
        // better-conditioned at the extremes.
        float bilateralDepthThreshold = max(centerDepth * 0.02, 0.005);
        // The scalar filter form: the RG16F handoff's green slot carries the
        // region factor, so the RGB form's per-channel color disagreement
        // would read the region factor as payload data (the scalar form
        // compares the occlusion channel only - see EFX_RT_SpatialFilterScalar).
        payload = EFX_RT_SpatialFilterScalar(uv, payload, EFX_AO_TemporalPoint, centerDepth, EFX_AO_RTSpatialFilter, bilateralDepthThreshold);
    }
    // All paths store pre-Strength occlusion (RT temporal + deterministic);
    // the composite applies Strength uniformly (bit-identical to the former
    // non-temporal Strength-scaled store + verbatim read at default).
    float ao = saturate(payload * EFX_AO_Strength);
    // Scene luminance protection (the uber-RT lineage): reduce the
    // occlusion term in extreme-luminance regions so AO does not over-darken
    // already-dark scenes (crushed blacks) or already-bright highlights
    // (false muddy shading). lumExtreme is the squared distance from the
    // midtone: 0 at midtone 0.5 (the occlusion term passes unchanged, as the
    // tooltip promises - the former l^2+(1-l)^2 form still cut midtone AO by
    // 50 percent at full protection), 1 at pure black or pure white.
    // 0 (the default) is bit-identical (no reduction).
    float lumaC = EFX_Luma(src.rgb);
    float lumExtreme = (2.0 * lumaC - 1.0) * (2.0 * lumaC - 1.0);
    ao *= (1.0 - EFX_AO_LuminanceProtection * lumExtreme);
    // Source-ambient removal (the uber-RT bRemoveAmbient lineage):
    // increases the occlusion on bright pixels where the game's flat
    // ambient is strongest, so the AO replaces rather than stacks on
    // top of the engine's ambient. Opt-in; 0 (the default) is
    // bit-identical.
    float sourceAmbientGate = saturate(lumaC * 2.0 * EFX_AO_SourceAmbientRemoval);
    ao = saturate(ao + sourceAmbientGate * (1.0 - ao) * EFX_AO_SourceAmbientRemoval);
    // Shadow Spread & Scattering: reduce the occlusion term in already-dark
    // regions (prevents deep-shadow crushing and detail loss) while preserving
    // full occlusion in midtones and bright regions where shadows are most
    // visible. The attenuation ramps sharply in the dark band (smoothstep
    // 0.0 -> 0.35): deep shadows (luma < 0.1) get AO reduced toward zero, the
    // ramp tapers through the dark-to-mid transition (luma 0.1 -> 0.35), and
    // midtones-and-above (luma > 0.35) keep full AO - the prior 0.0 -> 0.5
    // taper half-darkened midtones, muddying the general environment. At
    // ShadowSpread = 0 the attenuation is 1.0 (bit-identical). Applied after
    // the Luminance Protection / Source Ambient Removal passes and before the
    // pinned raw-layer reconstruction.
    ao *= lerp(1.0, smoothstep(0.0, 0.35, lumaC), EFX_AO_ShadowSpread);
    // Intensity: fine-grained occlusion multiplier (composes with Strength).
    // At the default 1.0 this is bit-identical (no-op multiply). Applied after
    // the shaping passes so it scales the final occlusion magnitude.
    ao = saturate(ao * EFX_AO_Intensity);
    // The bypass path composites the untouched source by construction (a
    // zero payload multiplies nothing); the active path is src.rgb * (1 - ao)
    // as before.
    float4 raw = float4(src.rgb * (1.0 - ao), src.a);
    // Composite scoping (the suite-wide rule): the user's opacity applies
    // as-is - the raw layer already carries the effect's own fade - and the
    // presence factor scopes the composite REGION under the artistic blend
    // modes only, where a raw layer equal to the source (no contribution)
    // would otherwise be blended with itself (Add doubles the untouched
    // frame, Difference blacks it). Under Normal the raw layer IS the source
    // wherever nothing contributes, so no scoping is needed. The former form
    // folded the presence into the opacity under the override as well
    // (a squared presence whenever both overrides were on) and left the
    // artistic modes blending the source with itself outside the effect.
    // Composite scoping (the suite-wide rule, centralized in
    // EFX_CompositeScoping): the presence scopes the composite REGION under
    // the artistic blend modes only, the user's opacity applies as-is, and
    // the grain presence pre-scales the delta under Normal only. The grain
    // form is the suite's centralized rule: the former unconditional
    // aoPresence pre-scale composed with the region's artistic-mode
    // presence fold into a presence-squared grain at partial coverage.
    float aoPresence = saturate(ao * 4.0);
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
        if (EFX_AO_OverrideDD)
        {
            // Override Debanding & Dithering ON: the LOCAL systems are scoped to
            // the AO presence (strengths scaled by where the occlusion actively
            // contributes), so the local application lands exactly where the
            // effect is active.
            EFX_DebandDitherState effectiveDD = ddState;
            effectiveDD.debandStrength *= aoPresence;
            effectiveDD.ditherStrength *= aoPresence;
            finalColor = EFX_Kernel_DebandDither(finalColor, uv, pos.xy, effectiveDD, debugMode, 8);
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
    float4 EFX_FW7RT = EFX_Kernel_Texel(7);
    float4 EFX_FW8RT = EFX_Kernel_Texel(8);
    const EFX_RTGlobalState rtState = EFX_Kernel_RTState(EFX_AO_OverrideRT, EFX_FWActive, EFX_FW7RT, EFX_FW8RT, EFX_AO_RTRayLength, EFX_AO_RTCameraFOV, EFX_AO_RTTemporalJitter, EFX_AO_RTJitterPattern);
    const bool rtEnableResolved = rtState.enabled;
    const int debugMode = EFX_Kernel_Debug(EFX_AO_Debug, EFX_FWActive, (int)EFX_FW2.a);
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
    float storedPayload = (rtEnableResolved && EFX_AO_HistoryWeight > 0.0 && stored2.g > 0.0)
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

technique EchelonFX_AmbientOcclusion <
    enabled = false;
    ui_label = "EchelonFX | Ambient Occlusion";
    ui_tooltip =
        "********************************************************\n"
        "*                                                      *\n"
        "*            EchelonFX | Ambient Occlusion             *\n"
        "*                                                      *\n"
        "********************************************************\n"
        "\n"
        "Screen-space ambient occlusion with deterministic\n"
        "and opt-in ray-traced estimators behind shared\n"
        "geometric and response controls.\n"
        "\n"
        "Deterministic estimators:\n"
        "Compact SSAO: plain weighted depth-difference gather\n"
        "Horizon-Weighted SSAO: gather with the\n"
        "  strongest horizon-integration blend\n"
        "Multi-Radius SSAO: gather over two radial rings\n"
        "Depth-Bilateral AO: bilateral depth-edge weighting\n"
        "Short-Range Contact AO: tight near-field darkening\n"
        "Ground-Truth GTAO: dual-direction horizon arcs\n"
        "Thickness-Aware Bitmask GTAO: thin occluders\n"
        "  block only their own angular thickness\n"
        "Solid-Angle GTAO: integrates the subtended\n"
        "  horizon span; smoother, less contrasty\n"
        "Multi-Layer GTAO: two estimates at two radii\n"
        "  - broad ambient and tight contact layers\n"
        "HBAO+: horizon-based with viewing-angle bias\n"
        "  and multi-quad radial sampling\n"
        "Ray-traced estimators (opt-in):\n"
        "Stochastic Contact Rays: tight contact, linear stride\n"
        "Long-Range Visibility Rays: 2.5x reach,\n"
        "  quadratic stride - broad large-scale occlusion\n"
        "Temporal Contact Rays: stochastic rays\n"
        "  accumulated over frames via motion vectors\n"
        "Exponential-March Contact Rays: front-loaded\n"
        "  exponential stride for the near field\n"
        "Hi-Z Visibility Rays: single ray with min-depth\n"
        "  pyramid conservative leaps\n"
        "Hemisphere Multi-Bounce Rays: secondary ray at\n"
        "  each hit - combined multi-bounce visibility\n"
        "Temporal Hi-Z Visibility Rays: Hi-Z march\n"
        "  accumulated over frames via motion vectors\n"
        "\n"
        "Requires correctly selected game depth. The temporal\n"
        "variants need the Motion Vectors provider of\n"
        "'EchelonFX | Framework'.\n"
        "\n"
        "********************************************************\n"
        "";
    ui_category_order = "Ambient Occlusion\0Shadow Casting\0Ray Tracing\0Adaptive Sampling\0Blending\0Film Grain\0Depth Buffer\0Motion Vectors\0Debanding & Dithering\0Debug\0";
>
{
    pass AOHiZGenMip0   { VertexShader = PostProcessVS; PixelShader = EFX_AO_GenerateHiZMip0PS; RenderTarget0 = EchelonFX_HiZMip0; RenderTarget1 = EFX_AO_SmoothedNormals; }
    pass AOHiZReduceMip1 { VertexShader = PostProcessVS; PixelShader = EFX_AO_ReduceHiZMip1PS; RenderTarget = EchelonFX_HiZMip1; }
    pass AOHiZReduceMip2 { VertexShader = PostProcessVS; PixelShader = EFX_AO_ReduceHiZMip2PS; RenderTarget = EchelonFX_HiZMip2; }
    pass AOHiZReduceMip3 { VertexShader = PostProcessVS; PixelShader = EFX_AO_ReduceHiZMip3PS; RenderTarget = EchelonFX_HiZMip3; }
    pass AOHiZReduceMip4 { VertexShader = PostProcessVS; PixelShader = EFX_AO_ReduceHiZMip4PS; RenderTarget = EchelonFX_HiZMip4; }
    pass AOHiZReduceMip5 { VertexShader = PostProcessVS; PixelShader = EFX_AO_ReduceHiZMip5PS; RenderTarget = EchelonFX_HiZMip5; }
    pass AOEstimate { VertexShader = PostProcessVS; PixelShader = EFX_AO_EstimatePS; RenderTarget0 = EFX_AO_Temporal; RenderTarget1 = EchelonFX_BentNormals; }
    pass AOComposite { VertexShader = PostProcessVS; PixelShader = EFX_AO_CompositePS; }
    pass AOStoreHistory { VertexShader = PostProcessVS; PixelShader = EFX_AO_StorePS; RenderTarget = EchelonFX_AOHistory; }
}
