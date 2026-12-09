/*=============================================================================

 _____     _          _             _______  __
| ____|___| |__   ___| | ___  _ __ |  ___\ \/ /
|  _| / __| '_ \ / _ \ |/ _ \| '_ \| |_   \  /
| |__| (__| | | |  __/ | (_) | | | |  _|  /  \
|_____\___|_| |_|\___|_|\___/|_| |_|_|   /_/\_\

This file is open-source and provided to the community "as is" without any express or implied warranties. It may be used and copied freely and without restriction.

===============================================================================

EchelonFX | Global Illumination

Screen-space global illumination: deterministic gather and opt-in
ray-traced indirect estimators share the gather controls and the
indirect-lighting stage. Includes albedo extraction, vegetation
protection, brightness protection and a light-source emitter gather.

=============================================================================*/


#include "../Core/EchelonFX_Kernel.fxh"
#include "../Core/EchelonFX_RayTracingState.fxh"
#include "../Core/EchelonFX_AdaptiveSampling.fxh"
#include "../Core/EchelonFX_Compositing.fxh"
#include "../Core/EchelonFX_FilmGrain.fxh"

#include "../Core/EchelonFX_RayTracing.fxh"
#include "../Core/EchelonFX_RayTracingGI.fxh"
#include "../Core/EchelonFX_RayTracingTemporal.fxh"

// ---------------------------------------------------------------------------
// Temporal accumulation storage (the "Temporal Diffuse Rays" implementation).
// EFX_SSGI_Temporal is the per-frame handoff between the estimate and
// composite passes (RGB = accumulated indirect radiance, A = resolved region
// factor); EFX_SSGI_History is the persistent previous-frame store (RGB =
// accumulated radiance, A = exact frame tag of the writing frame). Neither
// may be pooled: their contents are deliberately reused across passes and
// frames (the explicit pooled = false annotations pin that contract - the
// runtime default happens to match, but the lifetime requirement is a
// correctness one, not a hint). Both exist whenever the effect is installed;
// ReShade allocates effect textures per effect, so the two fullscreen RGBA16F
// targets are the cost of hosting a temporal implementation at all (the same
// class of cost the dedicated Temporal Stabilization effect documents).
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
// Scene mip pyramid (the depth-damped RT / uber-RT lineage): the shared
// EchelonFX_SceneMips texture declared once in EchelonFX_RayTracing.fxh -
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

// Global Illumination group. Always visible as the technique's primary group
// (: the settings are filed under the radio sub-category headers,
// the established preset-section convention - never standalone categories).
// Implementation and Quality keep their primary positions; the remaining
// settings are filed under the functional sub-category headers (Gather &
// Response, Depth & Edge Rejection, Scene Adaptation & Protection, Light-
// Source Emitter Gather), and the Indirect Lighting group follows directly
// Below as part of the same indirect pipeline.
// ===========================================================================

uniform int EFX_SSGI_Implementation < ui_category = "Global Illumination"; ui_label = "Implementation"; ui_type = "combo"; ui_items = "Fast Neighborhood\0Depth-Weighted Gather\0Diffuse Color Bleed\0Edge-Aware Clamped Gather\0Multi-Scale Edge-Aware Indirect\0Light-Source Emitter Gather\0"; ui_tooltip = "Gather variant: Fast Neighborhood samples the base ring with soft depth rejection; Depth-Weighted Gather adds an outer 1.75x ring and sharp depth rejection; Diffuse Color Bleed tints the gather with neighbor chroma through the Color bleed control; Edge-Aware Clamped Gather adds luminance-edge weighting and a built-in 1.25x-neighbor-luminance radiance clamp; Multi-Scale Edge-Aware Indirect gathers across three radial bands (0.75x / 1.65x / 2.5x of the radius); Light-Source Emitter Gather treats neighbors brighter than the Emitter Threshold as light sources radiating their absolute radiance across the disc (reads as light spilling from bright pixels, windows and emitters). Applies to the deterministic gather; enable Ray Tracing below for the stochastic estimators. Normalization, the adaptive policy and the composite are shared by every variant.";  ui_category_closed = 1;> = 1;

uniform int EFX_SSGI_Quality < ui_category = "Global Illumination"; ui_label = "Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip = "Gather taps before adaptive reduction: 4/6/8/12 at Performance through Ultra - one depth and one color fetch per tap, the color fetch skipped when the bilateral depth weight falls below the adaptive group's reject threshold. The radius keeps its artistic meaning at every level. The ray-traced estimator scales 1/2/4/8 rays and 8/12/16/24 steps on the same ladder, and Performance additionally front-loads its stride distribution toward the receiver. Global follows the shared quality level of the 'EchelonFX | Framework' effect."; > = 1;

uniform int EFX_SSGI_ResponseHeader < ui_type = "radio"; ui_category = "Global Illumination"; ui_label = " "; ui_text = "\nGlobal Illumination: Gather & Response"; ui_tooltip = "Section label, not a functional control: the settings below shape the illumination response - the composite blend strength (the master Strength with its full bypass at zero), the indirect radiance intensity, the gather reach (Radius) and the color saturation of the bounce. This header is inert and has no effect on the image."; > = 0;

uniform float EFX_SSGI_Strength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "Strength"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip = "Blend strength of the indirect lighting layer (the composite opacity multiplier). 0 renders the effect neutral in every blend mode: the estimator is bypassed and the composite reconstructs the source image untouched. Composes with the Blending group's Opacity (effective opacity = Opacity x Strength) and with Intensity (which scales the indirect radiance brightness). 1 = the default composite."; > = 1.0;

uniform float EFX_SSGI_Intensity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "Intensity"; ui_min = 0.0; ui_max = 3.0; ui_step = 0.05; ui_tooltip = "Multiplier on the accumulated indirect radiance added to the image. 0 renders the effect neutral in every blend mode: the estimator is bypassed, the stored payload is zero and the composite reconstructs the source image untouched (the effect-specific diagnostic view keeps the estimator for tuning). The extended 0-3 range allows a more pronounced indirect bounce for stylized or bright-lit scenes; the default 0.25 keeps the subtle GI."; > = 0.25;
uniform float EFX_SSGI_Radius < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "Gather Radius"; ui_min = 0.001; ui_max = 0.06; ui_step = 0.001; ui_tooltip = "Gather radius in normalized screen units, calibrated at depth 1 (the gather scales the footprint with the receiver's depth, so nearer receivers gather over a proportionally smaller screen span). The ray-traced estimator converts this footprint into a view-space ray reach at the receiver's depth, scaled by its Ray Length setting."; > = 0.02;

uniform float EFX_SSGI_ColorBleed < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "Color Bleed"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Saturation of the indirect light: 0 = achromatic (luma-only / gray GI), 1 = full neighbor color. Applied to every implementation (gather and ray-traced) as a true saturation blend, so the control produces a perceptible color-bleed response at every value. The default 0.35 gives a moderate color tint."; > = 0.35;

uniform int EFX_SSGI_RejectionHeader < ui_type = "radio"; ui_category = "Global Illumination"; ui_label = " "; ui_text = "\nGlobal Illumination: Depth & Edge Rejection"; ui_tooltip = "Section label, not a functional control: the settings below govern which gathered neighbors are accepted - the depth-rejection rate, the depth tolerance, the luminance-edge weighting and the per-sample contribution clamp. This header is inert and has no effect on the image."; > = 0;
uniform float EFX_SSGI_DepthFalloff < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "Depth Falloff"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip = "Relative depth-rejection rate around each implementation's tuned base (Fast Neighborhood, Diffuse Color Bleed and Light-Source Emitter Gather reject softly, the others sharply). The midpoint (0.5) is the default behavior; higher rejects neighbors across smaller depth differences for tighter contact lighting, lower admits deeper geometry into the gather. The extended 2.0 maximum reaches a very tight depth-edge rejection; the default 0.5 keeps the broader, softer bleeding that is this effect's distinct character. The ray-traced estimator validates hits geometrically through the march, so this control only affects the deterministic gather implementations (0-5)."; > = 0.5;

uniform float EFX_SSGI_DepthBias < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "Depth Bias"; ui_min = 0.0; ui_max = 0.03; ui_step = 0.001; ui_tooltip = "Depth tolerance subtracted from neighbor depth differences before the bilateral weight, in normalized linearized depth. Small values keep curved or rough surfaces from over-rejecting their own bleeding light; 0 keeps the exact comparison. Neutral for the ray-traced estimator: its hits are confirmed geometrically by the shared march's stride-consistent hit band, which takes over this role."; > = 0.0;

uniform float EFX_SSGI_EdgeProtection < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "Edge Protection"; ui_min = 0.0; ui_max = 6.0; ui_step = 0.05; ui_tooltip = "Strength of the luminance-edge weighting that separates the gather across brightness steps; higher keeps indirect light from crossing strong radiance edges. Applied to every implementation (the edge-aware variants at full strength, the others at half) except the Light-Source Emitter Gather, whose emitter taps deliberately carry no edge weighting (its Debug view's blue channel reads 0 there). 0 disables the weighting."; > = 2.5;

uniform float EFX_SSGI_ContributionLimit < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "Contribution Limit"; ui_min = 0.0; ui_max = 8.0; ui_step = 0.25; ui_tooltip = "Opt-in firefly clamp: bounds each accepted sample's indirect radiance to this multiple of its source luminance (the gather clamps against the neighbor's luminance, the ray-traced estimator against the hit pixel's, the Light-Source Emitter Gather against the emitter's). 0 disables the clamp; the edge-aware implementations additionally apply their built-in tighter 1.25x bound. Scope note: the SSIL sub-stage gathers absolute radiance and stays bounded by its own hit-luminance product rather than this clamp."; > = 0.0;

uniform int EFX_SSGI_AdaptationHeader < ui_type = "radio"; ui_category = "Global Illumination"; ui_label = " "; ui_text = "\nGlobal Illumination: Scene Adaptation & Protection"; ui_tooltip = "Section label, not a functional control: the settings below adapt the GI to the scene content - albedo-confidence modulation, vegetation protection, brightness protection, the pre-gather HDR lightmap conditioning and the brightness-adaptive sample budget. This header is inert and has no effect on the image."; > = 0;
uniform float EFX_SSGI_AlbedoExtraction < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "Albedo Extraction"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Albedo-modulated GI: estimates the surface albedo from a 5-tap cross-neighborhood moment statistic and modulates the GI contribution so it does not leak through edges or over-brighten textured surfaces (flat regions get full GI, textured/edge regions get reduced GI). 0 (the default) keeps the full GI everywhere; 1 applies the full albedo-confidence modulation."; > = 0.0;

uniform float EFX_SSGI_VegetationProtection < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "Vegetation Protection"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Depth-noise gate: detects foliage and alpha-tested surfaces (rapidly varying depth) and suppresses the GI there so it does not smear through leaves. Uses only the hardware ddx/ddy of the depth - no extra fetches. 0 (the default) keeps the full confidence on all surfaces; 1 applies the full vegetation suppression."; > = 0.0;

uniform float EFX_SSGI_BrightnessProtection < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "Brightness Protection"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Prevents the GI from brightening already-bright areas: lit surfaces with high luminance receive progressively less GI contribution, preventing over-brightening when the GI intensity is high. 0 (the default) applies the full GI to all surfaces; the gate ramps linearly from full GI at 50% luminance to full suppression at 100% (at the 1.0 maximum; lower values proportionally weaken the ramp)."; > = 0.0;

uniform float EFX_SSGI_HDRLightmap < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "HDR Lightmap"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Tonemap-inverse lightmap: recovers HDR-ish radiance from the display-encoded backbuffer before gathering, so bright sources contribute proportionally more to the GI (the inverse Reinhard lifts bright areas up to 10x at display white). 0 (the default) uses the raw backbuffer; 1 applies the full tonemap-inverse. Pair with Brightness Protection to control over-brightening."; > = 0.0;

uniform float EFX_SSGI_BrightnessAdaptive < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "Brightness Adaptive"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Brightness-adaptive sample count: darker receiver pixels get MORE gather samples (inverse-brightness scaling) because dark areas have the lowest signal-to-noise ratio and benefit most from extra taps; bright areas already carry strong signal and get fewer. 0 (the default) = fixed sample count; 1 = the full inverse-brightness scaling (dark pixels get the full budget, bright pixels get the minimum). Same total budget on average, better perceived noise distribution. No effect at the Performance tier (where the gather count is already at the 4-tap floor)."; > = 0.0;

// Light-Source Emitter Gather cluster (implementation-exclusive settings stay
// inside the primary group under an inert radio text header, the established
// preset-section convention - never a standalone category).
uniform int EFX_SSGI_EmitterHeader < ui_type = "radio"; ui_category = "Global Illumination"; ui_label = " "; ui_text = "\nGlobal Illumination: Light-Source Emitter Gather"; ui_tooltip = "Section label, not a functional control: the setting below applies to the Light-Source Emitter Gather implementation only. This header is inert and has no effect on the image."; > = 0;
uniform float EFX_SSGI_EmitterThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Global Illumination"; ui_label = "Emitter Threshold"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Minimum neighbor luminance for a sampled pixel to act as a light emitter in the Light-Source Emitter Gather: only neighbors brighter than this radiate indirect light onto the receiver. Lower values let dim surfaces bleed light (softer, washy); higher values restrict the gather to genuinely bright sources (crisper spill, quieter estimate). 0 turns every neighbor into an emitter. Neutral for every other implementation."; > = 0.3;

// Indirect Lighting group (the linear-trace SSIL lineage): a depth-aware
// color gather that estimates one-bounce indirect light from nearby surfaces.
// Positioned directly below the Global Illumination group the
// SSIL sub-stage is part of the same indirect pipeline and runs alongside the
// main SSGI implementation (requires the main SSGI stage to be active:
// Intensity > 0 or a GI diagnostic view). Off by default; when enabled the
// contribution is added to the indirect layer.
uniform bool EFX_SSGI_UseIndirectLighting < ui_category = "Indirect Lighting"; ui_label = "Enable Screen-Space Indirect Lighting"; ui_tooltip = "Toggle the screen-space indirect lighting sub-stage: a depth-aware color gather that estimates one-bounce indirect lighting from nearby surfaces. When enabled, the indirect lighting contribution is added to the indirect layer alongside the main SSGI implementation (requires the main SSGI Intensity above 0 or a GI diagnostic view to activate the stage). Off by default.";  ui_category_closed = 1;> = false;

uniform float EFX_SSGI_IndirectIntensity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Indirect Lighting"; ui_label = "Indirect Intensity"; ui_min = 0.0; ui_max = 5.0; ui_step = 0.05; ui_tooltip = "Strength of the indirect lighting contribution: how much of the gathered one-bounce indirect light is added to the image. 1.0 = the neutral intensity; values above 1.0 over-brighten the bounce; 0 = no indirect lighting."; > = 1.5;

uniform float EFX_SSGI_IndirectRadius < __UNIFORM_SLIDER_FLOAT1 ui_category = "Indirect Lighting"; ui_label = "Indirect Radius"; ui_min = 0.001; ui_max = 0.06; ui_step = 0.001; ui_tooltip = "Gather radius for the indirect lighting in normalized screen units: how far the indirect light gather reaches to collect bounced light from nearby surfaces."; > = 0.02;

uniform float EFX_SSGI_IndirectColorBleed < __UNIFORM_SLIDER_FLOAT1 ui_category = "Indirect Lighting"; ui_label = "Color Bleeding"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "How much neighboring surface color tints the bounced light: 0 = achromatic indirect lighting (white bounce); 1 = full color bleeding (the neighbor\'s hue carries through)."; > = 0.5;

uniform float EFX_SSGI_Spread < __UNIFORM_SLIDER_FLOAT1 ui_category = "Indirect Lighting"; ui_label = "Spread & Scattering"; ui_min = 0.0; ui_max = 1.5; ui_step = 0.05; ui_tooltip = "Pushes global illumination into dark regions so light penetrates shadows and unlit corners more effectively. The boost is dark-targeted (a smoothstep from 0.2 to 0.6) so it lifts genuinely dark areas most, tapers smoothly through mid-dark regions, and never touches midtones, highlights, light sources or already-lit surfaces (luma > 0.6). The 0.8 cap confines the headroom to dark pixels so the scene-wide average barely moves even at the extended 1.5 maximum. The boost also widens reach: the gather radius, the ray-traced estimator's stride footprint and the SSIL ray reach each scale by up to 1.75x at the maximum, so scattered light actually travels further, not only brighter. Composes with the Brightness Protection gate (the existing highlight suppressor) and the Indoor/Outdoor Adaptation (which curtails ray tracing in open areas where it artifacts). 0 disables the boost."; > = 0.0;

uniform float EFX_SSGI_IndoorOutdoor < __UNIFORM_SLIDER_FLOAT1 ui_category = "Indirect Lighting"; ui_label = "Indoor/Outdoor Adaptation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Depth-aware indoor/outdoor classifier: indoor scenes have predominantly near depth (foreground surfaces, nearby geometry) and outdoor scenes have extended/far depth (distant terrain, horizon, sky). The local depth magnitude (the receiver depth + 1px cardinal average, near -> indoor) combines with the screen-level depth distribution + sky visibility (five fixed screen taps, predominantly far screen or visible sky -> outdoor) to emphasize ray-traced GI and the SSIL sub-stage in enclosed spaces and restrict them in open areas where rays escape to sky and produce streak/band artifacts across vast depth ranges - ray tracing looks better in enclosed environments but artifacts in open areas, so the rtEmphasis factor curtails the RT payload (and the SSIL) toward zero outdoors while leaving the deterministic gather untouched (it is stable in open scenes). Also adapts the Depth Bias and Depth Falloff rejection: the falloff window widens indoors (x1.4 at the maximum) and tightens outdoors (x0.6), so enclosed spaces keep their bleed across larger depth steps while open scenes reject it harder; the Depth Bias gains extra outdoor rejection tolerance. 0 = the classifier is disabled; 0.5 = the moderate adaptation strength; 1.0 = maximum indoor emphasis / outdoor restriction."; > = 0.0;

uniform bool EFX_SSGI_OverrideRT < ui_category = "Ray Tracing"; ui_category_toggle = 1; ui_label = "Override Ray Tracing"; ui_tooltip = "When enabled, this effect runs its own ray-traced GI implementation (selected below) regardless of the global Enable Ray Tracing toggle in 'EchelonFX | Framework'. The override IS the enable - there is no separate local Enable Ray Tracing toggle.\nDisabled by default: the effect follows the framework's global Enable Ray Tracing master switch. When both this override and the global toggle are off, the effect uses its SSGI deterministic gather (Fast Neighborhood through Light-Source Emitter Gather, selected by the Implementation control above) - the stable screen-space default.\nThe shared Ray Length, Camera Field of View, Temporal Jitter and Jitter Pattern are inherited from the framework's Ray Tracing group (no local duplicates).\nPreset-stored per-effect values are kept and reapply the moment this is enabled.";  ui_category_closed = 1;> = false;
uniform int EFX_SSGI_RTImplementation < ui_category = "Ray Tracing"; ui_label = "Implementation"; ui_type = "combo"; ui_items = "Diffuse Rays\0Diffuse Rays + Hit Bounce\0Temporal Diffuse Rays\0Glossy VNDF Rays\0"; ui_tooltip = "Diffuse Rays: each confirmed hit contributes the hit pixel's radiance with a distance falloff. Diffuse Rays + Hit Bounce additionally gathers a small 4-tap brightness-weighted absolute-radiance neighborhood around each hit and adds half of its mean as an approximate second transport bounce (bounded, quality-independent). Temporal Diffuse Rays runs the Diffuse Rays estimator and accumulates it over frames through the shared motion-vector provider of 'EchelonFX | Framework' (enable Motion Vectors there; the effect consumes the published vectors through the canonical contract and never re-estimates motion): the stochastic noise resolves over frames instead of standing still, at the cost of two fullscreen payload textures and a convergence lag on genuinely changing light. Glossy VNDF Rays samples the reflected half vector from the GGX visible-normal distribution (Heitz 2018, the shared VNDFNormal), so the glossy indirect lobe keeps its grazing-angle energy where a cosine hemisphere would wash it out; it accumulates through the same temporal machinery as Temporal Diffuse Rays, so enable Motion Vectors for it too.\nThe shared Ray Length, Camera Field of View, Temporal Jitter and Jitter Pattern (inherited from the framework's Ray Tracing group) apply to every implementation below."; > = 0;
uniform float EFX_SSGI_RTRayLength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "Ray Length"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.05; ui_tooltip = "Local override for the shared Ray Tracing ray march reach multiplier. Applies only while 'Override Ray Tracing' is enabled; otherwise the framework global from 'EchelonFX | Framework' is inherited."; > = 1.0;
// Ray Spread, Scatter and Dispersion removed (negligible impact,
// not consumed by the GI view-space march). Ray Length and Camera FOV retained.
// The one raySpread consumer that survived the removal - the SceneMips
// cone-tracing LOD - now sources its cone half-angle from the Glossy
// Roughness control below (the lobe's own physical cone width) instead of
// the retired framework Ray Spread channel.
uniform float EFX_SSGI_RTCameraFOV < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "Camera Field of View"; ui_min = 30.0; ui_max = 120.0; ui_step = 1.0; ui_tooltip = "Local override for the shared camera vertical FOV (degrees, aspect-corrected). Applies only while 'Override Ray Tracing' is enabled; otherwise the framework global is inherited."; > = 75.0;
uniform bool EFX_SSGI_RTTemporalJitter < ui_category = "Ray Tracing"; ui_label = "Temporal Jitter"; ui_tooltip = "Local override for the shared stochastic decorrelation toggle. Applies only while 'Override Ray Tracing' is enabled; otherwise the framework global is inherited."; > = false;
uniform int EFX_SSGI_RTJitterPattern < ui_category = "Ray Tracing"; ui_label = "Jitter Pattern"; ui_type = "combo"; ui_items = "Interleaved Gradient\0Blue Noise\0"; ui_tooltip = "Local override for the shared phase source (0 = IGN, 1 = Blue Noise). Applies only while 'Override Ray Tracing' is enabled; otherwise the framework global is inherited."; > = 0;
uniform int EFX_SSGI_RTAdvancedHeader < ui_type = "radio"; ui_category = "Ray Tracing"; ui_label = " "; ui_text = "\nRay Tracing: Advanced"; ui_tooltip = "Section label, not a functional control: the settings below are implementation-specific advanced parameters that apply only to selected ray-tracing implementations above. This header is inert and has no effect on the image."; > = 0;
uniform float EFX_SSGI_RTRoughness < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "Glossy Roughness"; ui_min = 0.05; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Perceptual roughness of the glossy indirect lobe the Glossy VNDF Rays implementation traces. 0.05 keeps a near-mirror glossy indirect (sharp, directional bounce); 1.0 spreads the lobe across the whole visible hemisphere (approaching the diffuse cosine estimator). The roughness also drives the SceneMips cone-tracing LOD of the hit gather (the cone half-angle follows the lobe width), so rougher lobes average wider prefiltered neighborhoods around each hit. Neutral for every other ray-tracing implementation."; > = 0.5;
uniform float EFX_SSGI_BentNormalGuidance < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "Bent Normal Guidance"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Recenters the diffuse hemisphere on the least-occluded direction (the shared Lighting-family bent-normal bus, published by the Ambient Occlusion effect's GTAO implementations): indirect light arrives from the directions that are actually open instead of the raw geometric hemisphere, so heavily-occluded receivers (corners, under overhangs) gather bounce light from their genuinely unoccluded wedge. Requires 'EchelonFX | Ambient Occlusion' enabled with a GTAO implementation (or its ray tracing) for real bent normals; a stale bus safely keeps the geometric hemisphere. The blend agreement-scales so the hemisphere never reorients below its own surface. 0 (the default) has no effect."; > = 0.0;
uniform float EFX_SSGI_SpecularOcclusion < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "Specular Occlusion"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Energy compensation for the Glossy VNDF Rays implementation (the shared SpecularOcclusion foundation, the Horvath bent-cone visibility model): the glossy indirect lobe is dimmed by the visibility fraction of its GGX cone against the shared bent-normal bus, so an occluded surface no longer gathers full-strength glossy bounce light from directions geometry blocks (the energy law is exact at the poles - a mirror lobe keeps full energy, a fully rough lobe occludes completely, and a bent normal folded below the view hemisphere clamps to zero). Requires the Ambient Occlusion effect publishing bent normals; a stale bus safely keeps the unoccluded term. 0 (the default) has no effect."; > = 0.0;
uniform bool EFX_SSGI_BNStratification < ui_category = "Ray Tracing"; ui_label = "Rank/Offset Stratification"; ui_tooltip = "Stochastic sampling upgrade for the ray-traced estimators (the shared blue-noise rank/offset sampler): each ray's 2D sample coordinate comes from the blue-noise rank/offset pair over the shared 64x64 high-pass-ranked dither tile - the rank rotates which stratum each sample lands in and the offset shifts the whole sequence per pixel - instead of the R2 lattice anchored at the shared jitter phase. Spatial neighbors decorrelate in both stratum order and phase while the sequence stays stratified for the temporal accumulation, so 1-4 ray kernels converge in fewer frames. The pair's golden-ratio/R2 frame-phase rotation follows the shared Temporal Jitter toggle (off = frame-stable). Disabled by default (the R2 lattice stays authoritative)."; > = false;
uniform float EFX_SSGI_CrossEffectBounce < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "Cross-Effect Bounce"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Extends Multi-Bounce with the temporally accumulated reflections at each hit pixel (the shared Lighting-family reflection-radiance bus, published by the Reflections effect's history): the multi-bounce brightening considers the hit pixel's total outgoing light - indirect plus reflected - so a bright mirror or wet surface feeding a GI ray contributes its reflections to the bounce too (physically the multi-bounce wants the total radiance at the hit, which includes its specular reflection). Requires the 'EchelonFX | Reflections' effect enabled (its history is the bus); a stale bus safely skips the extra term. 0 (the default) has no effect; the control composes with Multi-Bounce (which it extends) and only applies to the ray-traced estimators."; > = 0.0;
uniform float EFX_SSGI_RTSpatialFilter < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "Spatial Filter"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Strength of the depth-aware bilateral spatial filter applied to the temporally-resolved payload in the composite stage (after temporal accumulation). Reduces the per-pixel stochastic noise that causes jittering and flickering when ray tracing is enabled. 0 (the default) = no filtering (unfiltered payload); 1 = full smoothing. Preserves silhouette edges through the depth-based bilateral weight."; > = 0.0;
uniform float EFX_SSGI_OklabDistance < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "Oklab Distance Attenuation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Perceptual distance falloff: replaces the linear RGB distance falloff with an Oklab lightness-channel division that darkens distant hits in line with human brightness perception instead of linearly. 0 (the default) = linear RGB falloff; the perceptual coefficient rises monotonically across the whole slider from 1 (no attenuation) at 0 to 30 at the maximum, so every nonzero step applies a progressively steeper perceptual falloff that suppresses far-field color bleeding. Applies to the ray-traced estimator's hit radiance."; > = 0.0;

uniform float3 EFX_SSGI_SkyColor < ui_category = "Ray Tracing"; ui_label = "Sky Ambient Color"; ui_type = "color"; ui_tooltip = "Sky-ambient fill color for sky-escape rays: when a ray-traced GI ray escapes to the far plane (sky), it contributes this color as ambient fill scaled by the cosine falloff and march distance, so outdoor scenes receive sky light from upward-facing directions. Black (the default) produces zero contribution (sky escapes contribute nothing; this adds ambient fill from non-sun sky directions)."; > = float3(0.0, 0.0, 0.0);

uniform float EFX_SSGI_MultiBounce < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "Multi-Bounce"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip = "Multi-bounce indirect lighting via history feedback: the hit color is brightened by the GI already accumulated at the hit pixel in previous frames, so over multiple frames the GI converges toward true multi-bounce indirect lighting. 0 (the default) is single-bounce; higher values strengthen the feedback. The feedback is multiplicative, so it converges only while the hit luminance stays below 1/MultiBounce - keep the control at or below 1 for bright scenes (2 is the stylized maximum for dim interiors). History texels not written by the previous frame (technique off, first frame, diagnostic frames) contribute nothing. Requires ray tracing to be enabled."; > = 0.0;


uniform bool EFX_SSGI_OverrideAS < ui_category = "Adaptive Sampling"; ui_category_toggle = 1; ui_label = "Override Adaptive Sampling"; ui_tooltip = "When enabled, this effect uses its own Sampling Policy selection below instead of the global setting published by the 'EchelonFX | Framework' effect's Adaptive Sampling group.\nDisabled by default: the effect follows the framework's global Enable Adaptive Sampling master switch.\nPreset-stored per-effect values are kept and reapply the moment this is enabled.";  ui_category_closed = 1;> = false;
uniform int EFX_SSGI_SamplingPolicy < ui_category = "Adaptive Sampling"; ui_label = "Sampling Policy"; ui_type = "combo"; ui_items = "Fixed Quality\0Depth/Edge Adaptive\0Frame-Time Guard\0Hybrid Adaptive\0"; ui_tooltip = "Opt-in adaptive gather budget (deterministic gather and ray-traced estimator alike: the policy scales the gather taps and the estimator's step budget, while the ray count follows the Quality ladder). The first four depth samples are reused for complexity and weighting; frame time is not a GPU-only timer."; > = 0;
uniform float EFX_SSGI_TargetFrameTimeMs < __UNIFORM_SLIDER_FLOAT1 ui_category = "Adaptive Sampling"; ui_label = "Target Frame Time (Ms)"; ui_min = 8.0; ui_max = 50.0; ui_step = 0.5; ui_tooltip = "Frame budget (milliseconds) at which the frame-time guard starts reducing samples; requires a non-fixed sampling policy."; > = 16.7;
uniform float EFX_SSGI_MinimumBudgetRatio < __UNIFORM_SLIDER_FLOAT1 ui_category = "Adaptive Sampling"; ui_label = "Minimum Sample Budget Ratio"; ui_min = 0.25; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Lower bound on the gather budget under frame-time pressure, as a ratio of the requested count (clamped to 0.25-1.0)."; > = 0.5;
uniform float EFX_SSGI_DepthRejectThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Adaptive Sampling"; ui_label = "Skip Low Depth-Weight Color Taps"; ui_min = 0.0; ui_max = 0.25; ui_step = 0.01; ui_tooltip = "Skips the color lookup when the depth bilateral weight is negligible. Set to 0 to disable the early rejection. With Override Adaptive Sampling off the framework's global Skip Low Depth-Weight Color threshold applies; with it on this local slider applies."; > = 0.02;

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
uniform bool EFX_SSGI_OverrideBlend < ui_category = "Blending"; ui_category_toggle = 1; ui_label = "Override Blending Mode"; ui_tooltip = "When enabled, uses its own Blend Mode and Opacity. Blending is implicitly active for this effect regardless of the framework's Blending settings.";  ui_category_closed = 1;> = false;
uniform int EFX_SSGI_Blend < ui_category = "Blending"; ui_label = "Blend Mode"; ui_type = "combo"; ui_items = "Normal\0Add\0Screen\0Multiply\0Overlay\0Soft Light\0Hard Light\0Difference\0Lighten\0Darken\0Color Dodge\0Color Burn\0Exclusion\0Hue\0Saturation\0Color\0Luminosity\0Linear Burn\0Linear Dodge\0Vivid Light\0Linear Light\0Pin Light\0Hard Mix\0"; ui_tooltip = "Composite method for the indirect layer: Normal composites the layer through the effect's own regional composition; Add through Darken are the classic per-channel blends; Color Dodge through Hard Mix extend the set with the Photoshop-style separable equations and the W3C non-separable Hue/Saturation/Color/Luminosity modes."; > = 0;
uniform float EFX_SSGI_Opacity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Blending"; ui_label = "Opacity"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Final mix between the game image and the indirect-lit result."; > = 1.0;

// Film Grain group (Override toggle first; the local grain rides this effect's
// own output inside its region while ON - the framework's global full-screen
// grain pass covers the frame while OFF).
uniform bool EFX_SSGI_OverrideGrain < ui_category = "Film Grain"; ui_category_toggle = 1; ui_label = "Override Film Grain"; ui_tooltip = "When enabled, this effect applies its own film grain (the settings below) restricted to the areas or regions where this effect is active, layered on top of the framework's global full-screen grain pass. When disabled, no local grain is applied here and the frame inherits the framework's global Film Grain settings.";  ui_category_closed = 1;> = false;
uniform int EFX_SSGI_Grain < ui_category = "Film Grain"; ui_label = "Implementation"; ui_type = "combo"; ui_items = "None\0Emulsion\0Digital Sensor\0Energy Conservative\0Rotated Perlin\0Gaussian Multiplicative\0Density Perlin\0Quantized Halide\0Simplex Gradient\0Correlated Grain\0"; ui_tooltip = "LOCAL grain synthesis method, only active when Override Film Grain is enabled - the same grain family the framework's Film Grain Implementation routes to (Emulsion value-noise cells, Digital Sensor gaussians, Energy Conservative white noise, Rotated Perlin fields, Gaussian Multiplicative gain, Density Perlin, Quantized Halide, Simplex Gradient)."; > = 0;
uniform float EFX_SSGI_GrainAmount < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Film Grain Amount"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "LOCAL override of the framework's Film Grain Amount - only active when Override Film Grain is enabled. Strength of the grain (0 bypasses before any noise evaluation)."; > = 0.0;
uniform float EFX_SSGI_GrainSize < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Film Grain Size"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.05; ui_tooltip = "LOCAL override of the framework's Film Grain Size - only active when Override Film Grain is enabled. Grain cell size in pixels."; > = 1.0;
uniform float EFX_SSGI_GrainAnchor < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Anchor"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "LOCAL override of the framework's Grain Anchor - only active when Override Film Grain is enabled. The luminance the grain response is centered on."; > = 0.18;
uniform float EFX_SSGI_GrainShadowReach < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Shadow Reach"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "LOCAL override of the framework's Grain Shadow Reach - only active when Override Film Grain is enabled. How far below the anchor the grain response fades out."; > = 0.18;
uniform float EFX_SSGI_GrainHighlightReach < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Highlight Reach"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "LOCAL override of the framework's Grain Highlight Reach - only active when Override Film Grain is enabled. How far above the anchor the grain response fades out."; > = 0.5;
uniform float EFX_SSGI_GrainDecorrelation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Color Decorrelation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "LOCAL override of the framework's Grain Color Decorrelation - only active when Override Film Grain is enabled. Mix between monochrome grain and independent per-channel dye-layer grain."; > = 0.0;


// Depth Buffer group (Override toggle first; inherits the framework globals while OFF).
uniform bool  EFX_SSGI_OverrideDepth < ui_category = "Depth Buffer"; ui_category_toggle = 1; ui_label = "Override Depth Buffer"; ui_tooltip = "When enabled, uses its own Depth Buffer settings, scoped by the effect presence factor. Depth is implicitly active for this effect. When disabled, the global full-screen settings from the EchelonFX Framework effect apply.";  ui_category_closed = 1;> = false;
uniform int   EFX_SSGI_DepthLayer < ui_category = "Depth Buffer"; ui_label = "Depth Range"; ui_type = "combo"; ui_items = "Full Screen\0Foreground\0Midground\0Background\0Midground + Background\0Custom Range\0"; ui_tooltip = "Limits where the effect renders, in ReShade normalized linearized depth."; > = 0;
uniform float EFX_SSGI_DepthNear < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Near Depth Layer"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip = "Near culling point for the Custom Range preset."; > = 0.0;
uniform float EFX_SSGI_DepthFar < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Far Depth Layer"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip = "Far culling point for the Custom Range preset."; > = 1.0;
uniform float EFX_SSGI_DepthCull < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Culling Softness"; ui_min = 0.0; ui_max = 0.25; ui_step = 0.005; ui_tooltip = "Width of the smooth transition at both culling points."; > = 0.02;

// Motion Vectors group (consumer side of the shared framework provider; the
// temporal implementations (Temporal Diffuse Rays, Glossy VNDF Rays) consume
// the published vectors through
// the canonical EchelonFX_Motion.fxh contract - no local re-estimation, and
// no local override of the provider's Implementation or Quality).
uniform bool EFX_SSGI_OverrideMotion < ui_category = "Motion Vectors"; ui_category_toggle = 1; ui_label = "Override Motion Vectors"; ui_tooltip = "When enabled, this effect uses its own Motion Vectors settings (below) instead of the global settings published by the Framework. The override implicitly activates motion-vector consumption for this effect regardless of the global Enable Motion Vectors toggle - if the provider is not publishing (global toggle off), the effect falls back to its current-frame behavior without temporal reprojection.";  ui_category_closed = 1;> = false;
uniform float EFX_SSGI_MotionConfidence < __UNIFORM_SLIDER_FLOAT1 ui_category = "Motion Vectors"; ui_label = "Confidence Threshold"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Consumer-side acceptance threshold on the published vectors' confidence, applied while 'Override Motion Vectors' is enabled. Higher values reject uncertain reprojections harder - fewer ghosting artifacts at the cost of more pixels falling back to the current-frame estimate (which reads as more visible stochastic noise there)."; > = 0.5;
uniform float EFX_SSGI_HistoryWeight < __UNIFORM_SLIDER_FLOAT1 ui_category = "Motion Vectors"; ui_label = "History Weight"; ui_min = 0.0; ui_max = 0.95; ui_step = 0.05; ui_tooltip = "How much of the previous-frame estimate the temporal implementations (Temporal Diffuse Rays and Glossy VNDF Rays) carry forward (the exponential-moving-average history weight ceiling). Higher values resolve the stochastic noise faster and further but trail genuine lighting changes for roughly 1/(1 - weight) frames; 0 keeps only the current frame. Applies only to the temporal implementations - every other implementation is unaffected."; > = 0.85;
uniform int EFX_SSGI_HistoryClamp < ui_category = "Motion Vectors"; ui_label = "History Clamp"; ui_type = "combo"; ui_items = "Padded Range\0Variance Moments\0YCoCg Variance\0"; ui_tooltip = "Box shape of the store-time ghost clamp that confines the payload entering the history (the shared store clamp; the same nine neighborhood fetches in all modes). Padded Range (default) is the classic [min, max] box widened by 25% of its range per side. Variance Moments uses the neighborhood mean plus or minus 1.25 standard deviations, so a single hot estimate (a firefly) can no longer legitimize its own history spike; very high-contrast one-texel detail stores slightly dimmer in exchange. YCoCg Variance computes the same moments box in YCoCg: the chroma channels (where color ghosts are most visible) clamp tightly while the luma channel keeps its full statistical range, so colored ghost trails suppress harder than in RGB. Applies to the temporal implementations only."; > = 0;
uniform float EFX_SSGI_AdaptiveFeedback < __UNIFORM_SLIDER_FLOAT1 ui_category = "Motion Vectors"; ui_label = "Adaptive Feedback"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Divergence-driven reduction of the history blend: when the history diverges from the current-frame estimate, the feedback drops toward 80% of the History Weight, so genuinely changing indirect light re-converges faster without lowering the noise resolution of static areas. 0 keeps the fixed EMA (default); higher values tighten the divergence response. Applies to the temporal implementations only."; > = 0.0;
uniform float EFX_SSGI_MotionDecay < __UNIFORM_SLIDER_FLOAT1 ui_category = "Motion Vectors"; ui_label = "Motion Decay"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Motion-distance decay of the history blend: a reprojection that moves the history fetch far across the frame (256 px or more at full gain) receives no history at all, cutting the smear trails a noisy vector leaves on fast pans. 0 keeps the fixed EMA (default). Applies to the temporal implementations only."; > = 0.0;
uniform float EFX_SSGI_OklabTemporal < __UNIFORM_SLIDER_FLOAT1 ui_category = "Motion Vectors"; ui_label = "Oklab Temporal Blend"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Perceptual temporal blending: interpolates the current-frame GI estimate with the reprojected history in Oklab perceptual color space instead of linear RGB, eliminating the hue-popping artifact during temporal convergence. 0 (the default) keeps the linear lerp; 1 applies the full Oklab interpolation."; > = 0.0;
uniform float EFX_SSGI_CatmullRomHistory < __UNIFORM_SLIDER_FLOAT1 ui_category = "Motion Vectors"; ui_label = "Catmull-Rom History"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Sharpened history resample (Catmull-Rom, applied as a 0-extra-fetch Laplacian sharpen on the existing 4-tap bilinear resample): reduces the temporal blur cascade on high-feedback configurations. 0 (the default) keeps the bilinear resample; 1 applies the full sharpening."; > = 0.0;

// Debanding & Dithering group (Override toggle first; while OFF the framework's full-screen pass applies and the composite passes through untouched).
uniform bool EFX_SSGI_OverrideDD < ui_category = "Debanding & Dithering"; ui_category_toggle = 1; ui_label = "Override Debanding & Dithering"; ui_tooltip = "When enabled, uses its own Debanding & Dithering settings, restricted to the areas or regions where the global illumination is active (the local strengths are scaled by the GI presence factor). DD is implicitly active for this effect (the local modes apply even if the framework's modes are Off). When disabled, the global full-screen settings from the EchelonFX Framework effect apply.";  ui_category_closed = 1;> = false;
uniform int EFX_SSGI_DebandMode < ui_category = "Debanding & Dithering"; ui_label = "Debanding System"; ui_type = "combo"; ui_items = "Off\0Standard\0Advanced\0"; ui_tooltip = "Per-effect counterpart of the framework's 'Debanding system' selector, applied to this effect's composite output only while 'Override Debanding & Dithering' is enabled. Off costs nothing; Standard runs one neighborhood pass at the resolved sampling quality; Advanced runs two passes, the second at a doubled radius, for wider banding steps."; > = 0;
uniform float EFX_SSGI_DebandStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Debanding Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Per-effect counterpart of the framework's 'Debanding strength' slider: how far threshold-accepted neighborhood evidence may pull this effect's output toward the local average. Applies only while 'Override Debanding & Dithering' is enabled."; > = 0.75;
uniform float EFX_SSGI_DebandThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Banding Detection Threshold"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.05; ui_tooltip = "Per-effect counterpart of the framework's 'Banding detection threshold' slider, in LSB units of the resolved output bit depth: samples within this distance count as banding evidence, anything beyond is preserved as detail. Applies only while 'Override Debanding & Dithering' is enabled."; > = 1.0;
uniform int EFX_SSGI_DebandSampling < ui_category = "Debanding & Dithering"; ui_label = "Sampling Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip = "Per-effect counterpart of the framework's 'Sampling quality' selector: Performance and Balanced sample 4 taps in one iteration, Quality and Ultra run two iterations (8 taps) with Ultra fading acceptance smoothly. Global follows the shared quality level of the 'EchelonFX | Framework' effect. Applies only while 'Override Debanding & Dithering' is enabled."; > = 4;
uniform int EFX_SSGI_DitherMode < ui_category = "Debanding & Dithering"; ui_label = "Dithering System"; ui_type = "combo"; ui_items = "Off\0Ordered\0Blue Noise\0"; ui_tooltip = "Per-effect counterpart of the framework's 'Dithering system' selector, applied to this effect's composite output after debanding: Off, Ordered (deterministic 8x8 Bayer) or Blue Noise (the framework-shared high-pass-ranked dither tile, point-sampled and tiled). Both are temporally stable and bounded to half an LSB of the resolved output bit depth. Applies only while 'Override Debanding & Dithering' is enabled."; > = 0;
uniform float EFX_SSGI_DitherStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Dithering Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Per-effect counterpart of the framework's 'Dithering strength' slider: 1.0 is the classic full-scale dither (+/- 0.5 LSB of the resolved output bit depth). Applies only while 'Override Debanding & Dithering' is enabled."; > = 1.0;
uniform int EFX_SSGI_OutputBitDepth < ui_category = "Debanding & Dithering"; ui_label = "Output Bit Depth"; ui_type = "combo"; ui_items = "Auto\06-bit\08-bit\010-bit\016-bit\0"; ui_tooltip = "Per-effect counterpart of the framework's 'Output bit depth' selector: Auto resolves through ReShade's runtime macros (reported back-buffer depth, 10 bits on the HDR10 encodings, half an FP16 mantissa step on scRGB); the manual entries override the detection. Applies only while 'Override Debanding & Dithering' is enabled."; > = 0;


uniform int EFX_SSGI_Debug < ui_category = "Debug"; ui_label = "Debug View"; ui_type = "combo"; ui_items = "Normal\0Split Screen A/B\0Raw Effect\0Absolute Difference\0Signed Contribution\0Depth Buffer\0Indirect Radiance / Gather Weights\0Indoor/Outdoor Classifier\0Banding Detection\0Debanding Contribution\0Dithering Signal\0"; ui_tooltip = "Diagnostic views; 0-5 follow the shared EchelonFX debug contract (Normal, Split Screen A/B against the framework-captured pristine frame, Raw Effect, Absolute Difference, Signed Contribution and the Depth Buffer layer view). View 6 shows the active estimator's actual intermediates: red = indirect radiance magnitude (luma x4; with the temporal implementations this is the temporally accumulated radiance), green = the final feedback factor the temporal resolve applied under the temporal implementations (the History Weight ceiling scaled by the resample support and the enabled modulations), the ray closure fraction (surface hits plus sky escapes) under the non-temporal ray tracing, and the mean bilateral depth weight under the deterministic gather; blue = the History Weight ceiling scaled by the green support under the temporal implementations (the pre-modulation ceiling-scaled form), the mean normalized hit distance under the non-temporal ray tracing, and the mean luminance-edge weight under the deterministic gather (the Light-Source Emitter Gather excepted - its emitter taps carry no edge weighting, so its blue channel reads 0). It reads zero where no estimator runs (outside the live depth region). View 7 shows the indoor/outdoor classifier that drives the Indoor/Outdoor Adaptation (the shared indoor-factor + environment-openness probe): green = enclosed (indoor, ray tracing emphasized), blue = open (outdoor, ray tracing curtailed), over a dimmed source for scene context, so the indoor/outdoor transition is visible per-pixel as the scene changes. Renders the base classification even when Indoor/Outdoor Adaptation is 0 (the openness probe applies only while the adaptation is enabled, matching the estimate pass). Works whether or not the GI estimator is enabled - it needs only the depth buffer. Views 8-10 show the shared Debanding & Dithering diagnostics: 8 Banding Detection (green acceptance evidence of the debanding neighborhood over a dimmed image), 9 Debanding Contribution (signed processed-minus-composite x4) and 10 Dithering Signal (the bounded dither offset x8 at the resolved bit depth and strength).";  ui_category_closed = 1;> = 0;

// ---------------------------------------------------------------------------
// Oklab encode/decode for the Oklab Distance Attenuation control is delegated
// to the shared EFX_RT_RGBtoOKL / EFX_RT_OKLtoRGB helpers in
// EchelonFX_RayTracing.fxh (the same encode/decode EFX_OklabLerp uses for the
// temporal blend). SSGI consumes the lightness channel directly without going
// through the full lerp, so the encode/decode are exposed as standalone calls
// here. See EchelonFX_RayTracing.fxh for the implementation.
// ---------------------------------------------------------------------------

// ---------------------------------------------------------------------------
// Estimate pass: computes the current-frame indirect estimate (deterministic
// gather or ray-traced estimator, with the temporal resolve for the Temporal
// Diffuse Rays implementation) and stores the payload into EFX_SSGI_Temporal
// (RGB = indirect radiance, A = resolved region factor). The diagnostic view
// 6 hands its intermediates through the same payload slots, and the composite
// pass renders them directly.
// ---------------------------------------------------------------------------
float4 EFX_SSGI_EstimatePS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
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
    float4 EFX_FW7RT = EFX_Kernel_Texel(7);
    float4 EFX_FW8RT = EFX_Kernel_Texel(8);
    const EFX_RTGlobalState rtState = EFX_Kernel_RTState(EFX_SSGI_OverrideRT, EFX_FWActive, EFX_FW7RT, EFX_FW8RT, EFX_SSGI_RTRayLength, EFX_SSGI_RTCameraFOV, EFX_SSGI_RTTemporalJitter, EFX_SSGI_RTJitterPattern);
    const bool rtEnableResolved = rtState.enabled;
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
        return float4(0.0, 0.0, 0.0, 0.0);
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
        float4 src = EFX_SampleColor(uv);
        // ---------------------------------------------------------------
        // Shared estimator geometry (hoisted): the ray-traced branch, the
        // deterministic gather and the SSIL sub-stage all reconstruct the
        // same view-space setup from the same four 1px-neighborhood depth
        // taps, the same FoV tangent pair, the same normal reconstruction,
        // the same indoor/outdoor classifier and the same complexity probe.
        // The branches previously re-fetched this ring per stage (the SSIL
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
        EFX_RT_TangentPair(rtState.cameraFov, giTanV, giTanH);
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
        // historical 0.99999 gate keeps them live; their near-sky neighbors
        // pass the gather's bilateral test, so the ring reads mostly-sky
        // radiance there, and the temporal implementations resolve that
        // gather estimate non-temporally in this narrow band - the
        // documented convergence exception).
        //
        // Performance Opportunity: rendering the RTGI estimate at half-
        // resolution with depth-aware upsample would be ~4x faster at Ultra
        // (currently 192 march steps/pixel at full resolution: 8 rays x 24
        // steps on the Ultra tier, each step a depth fetch plus a hit color
        // fetch on validation). Half-res would quarter the pixel count while
        // the depth-aware upsample preserves the contact lighting.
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
            // SOTA ray/step ladder: power-of-2 ray counts (1/2/4/8) exploit
            // the R2 stratification of EFX_RT_SampleXi at dyadic sample counts
            // (the lattice's optimal stratification points), so each tier's
            // added rays halve the per-pixel variance instead of just adding
            // one more direction. Step counts 8/12/16/24 keep the front-load
            // near-origin density while extending the far reach at Ultra for
            // distant bounce events the former 16-step march could not reach.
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
            // rotation follows the shared Temporal Jitter toggle (off =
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
                    // former vndfDir.z test was inverted for this convention:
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
                    // SOTA cone-tracing LOD: the cone half-angle combines
                    // with the hit distance to select the mip LOD, so the
                    // gather averages the hit's neighborhood at the
                    // footprint the cone actually covers (the Crassin voxel
                    // cone-tracing lineage). The Glossy VNDF implementation
                    // derives its cone half-angle from its own perceptual
                    // roughness (the lobe's physical cone width - a
                    // near-mirror lobe at 0.05 keeps a tiny footprint, a
                    // fully rough lobe at 1.0 spans the prefiltered pyramid);
                    // this restores the cone term through a control the
                    // effect owns after the framework retired the global Ray
                    // Spread channel (the former rtState.raySpread source
                    // publishes a retired 0.0, which silently disabled the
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
                        // SOTA stability: the feedback is luminance-bounded so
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
                        // the former (1 + prevGI * MultiBounce) while prevLuma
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
                            // SOTA stability: the cross-effect bounce is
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
                            // the default configuration (the former comment
                            // claimed the SSR clamp as an unconditional
                            // precondition; it is a best-effort stabilizer,
                            // not a guarantee). It is
                            // bit-identical to the former form while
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
                        // while the coefficient exceeds 1 - the former raw
                        // pow(s, 8) * 30 curve stayed below 1 across the lower
                        // two-thirds of the slider (s <~ 0.65) and those steps
                        // did nothing. The remapped coefficient 1 + 29 * s^8
                        // keeps both anchors (no attenuation at 0 - the
                        // control stays off there - and the same coefficient
                        // 30 at the maximum) and rises monotonically from the
                        // first slider step; across the formerly-effective
                        // upper range it reads at most one coefficient unit
                        // (3% of the maximum) above the old curve, converging
                        // exactly at the maximum.
                        float oklCoeff = 1.0 + 29.0 * pow(EFX_SSGI_OklabDistance, 8.0);
                        float3 okl = EFX_RT_RGBtoOKL(hitColor);
                        okl.x /= max(1.0, oklCoeff * march.t + 1.0 - march.t);
                        radiance = EFX_RT_OKLtoRGB(okl);
                    }
                    else
                        radiance = hitColor * (1.0 - march.t);
                    // Color Bleed saturation control (matching the gather
                    // form, applied to the ray-traced hit radiance so the
                    // control is meaningful in RT mode too): 0 = achromatic
                    // (luma only), 1 = full hit color. The former chroma-boost
                    // form was too subtle (hitChroma ~1 for most colors, so
                    // the lerp barely changed anything) and the former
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
                // (bit-identical to the former sky-exclusion behavior).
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
            if (EFX_SSGI_RTImplementation == 2 || EFX_SSGI_RTImplementation == 3)
            {
                // Temporal Diffuse Rays and Glossy VNDF Rays: resolve the validated history
                // through the shared motion-vector contract and blend it
                // under the History Weight. A rejected or expired history
                // (no publication, invalid vector, failed confidence,
                // out-of-bounds reprojection, stale frame tag, disocclusion)
                // degrades to the current-frame estimate - the noise floor
                // of the base estimator, never a ghost. The helper returns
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
        // useColorBleed removed: Color Bleed is now a saturation control
        // (0=achromatic, 1=full color) applied to EVERY implementation, not a
        // chroma boost gated to the chromatic impls only (the former form was
        // too subtle - the chromaticRatio has magnitude ~1, so the lerp barely
        // changed anything - and it was 0 for the default impl, so Color Bleed
        // had no effect at all there).
        float edgeAware = (EFX_SSGI_Implementation == 3 || EFX_SSGI_Implementation == 4) ? 1.0 : 0.0;
        // Depth-proportional radius: scale the screen-space radius by 1/depth
        // so the view-space gather reach is consistent at all depths (matching
        // the AO approach and giving the deterministic gather the same
        // depth-aware reach the RT path achieves through its view-space ray
        // length). The 0.02 floor prevents division by zero on the near plane.
        // Spread geometry reach (the linear-trace BounceSpread lineage): scales
        // the deterministic gather's depth radius so higher Spread widens the
        // neighbor reach (1.5 full-scale -> 1.75x radius) without changing the
        // tap count or the Radius control's gather meaning. At Spread = 0 the
        // factor is 1.0 (bit-identical).
        float depthRadius = EFX_SSGI_Radius / max(centerDepth, 0.02) * (1.0 + EFX_SSGI_Spread * 0.5);
        // Implementation 2 (Diffuse Color Bleed) widens the gather radius
        // slightly for a broader color-bleed reach — its distinct character
        // now that Color Bleed is a universal saturation control (the former
        // useColorBleed gate was removed when Color Bleed became universal).
        if (EFX_SSGI_Implementation == 2) depthRadius *= 1.15;
        // View-space normal reconstruction and the hemisphere projection run
        // on the shared estimator geometry hoisted above (the
        // HBAO/GTAO/SSIL lineage): the receiver normal projects samples onto
        // the upper hemisphere, so samples above the surface contribute more
        // than grazing-angle samples. This closes the quality gap identified
        // by the reference lineage (per-sample normal agreement — the former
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
            //     hemisphere projection (giEmitterNDotD) replaces the former
            //     approximation by the bilateral depth weight;
            //   - the reference gates the RECEIVER by brightness and
            //     spreads the seeded buffer with two separable blur
            //     cascades; the single-pass architecture replaces both with
            //     the direct emitter gather plus the shared region/depth
            //     gating, and the reference's second-bounce re-gather is
            //     superseded by the ray-traced Hit Bounce.
            // The ring jitter reuses the shared interleaved gradient noise
            // (frame-stable - a fixed dither, no shimmer). The rejection rate
            // reuses the enclosing depthFalloff directly: at impl 5 the base
            // is the soft 18.0 (impl 5 is outside the sharp {1,3,4} set) and
            // the shared indoor modulation (the same lerp form the hoisted
            // classifier applies to every estimator) keeps the identity, so
            // the prior local softRate re-derivation was a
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
                if (depthWeight >= depthRejectResolved)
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
                    diagnosticWeightSum += depthWeight;
                    diagnosticTaps += 1;
                    }
                    // The emitter gate: only neighbors brighter than the
                    // threshold radiate. An arithmetic select keeps the loop
                    // branch-free per tap.
                    float emitterGate = (neighborLuma > EFX_SSGI_EmitterThreshold) ? 1.0 : 0.0;
                    // Radial falloff across the disc (the reference's
                    // 1 - smoothstep(0, radius, dist) form; edges 0 < 1 legal).
                    float radialFalloff = 1.0 - smoothstep(0.0, 1.0, radial);
                    float attenuation = depthWeight * radialFalloff * emitterGate * giEmitterNDotD;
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
            // light; 0 (the default) keeps the exact historical comparison.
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
            if (depthWeight >= depthRejectResolved)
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
                diagnosticWeightSum += depthWeight;
                diagnosticEdgeSum += lumaEdgeWeight;
                diagnosticTaps += 1;
                }
                float weight = depthWeight * giNDotD * giDistFalloff / (1.0 + (float)i * 0.08);
                weight *= lerp(1.0, lumaEdgeWeight, max(edgeAware, 0.5));
                // Gather absolute neighbor radiance (brightness-weighted, the
                // reference SSIL/SSGI lineage): allows color bleed between
                // equally-bright surfaces, unlike the former positive-difference
                // form which only gathered light from neighbors brighter than the
                // receiver (a white wall next to a red wall of the same brightness
                // got zero red bleed). The brightness weighting (neighbor x luma)
                // naturally limits dark-neighbor contributions.
                // Color Bleed: a proper saturation control (0 = achromatic / luma-
                // only, 1 = full neighbor color). The former chroma-boost form was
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
        // radial fidelity - the SOTA dense hemisphere at Ultra (16 rays x 20
        // steps = 320 march samples) reduces per-pixel variance ~4x vs the
        // prior 10x12 = 120 budget, and the dyadic intermediate tiers keep the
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
                // attenuation (the prior behavior).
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
    // Diagnostic handoff: the effect-specific view renders the estimator's
    // real intermediates through the payload slots (the composite pass
    // returns them directly); the region factor rides in alpha unchanged.
    float diagnosticTapsF = max((float)diagnosticTaps, 1.0);
    float3 payload = (debugMode == 6)
        ? (rtEnableResolved
            ? float3(saturate(EFX_Luma(indirect) * 4.0),
                     (EFX_SSGI_RTImplementation == 2 || EFX_SSGI_RTImplementation == 3) ? temporalSupport : rtHitFraction,
                     (EFX_SSGI_RTImplementation == 2 || EFX_SSGI_RTImplementation == 3) ? EFX_SSGI_HistoryWeight * temporalSupport : rtMeanHitT)
            : float3(saturate(EFX_Luma(indirect) * 4.0), diagnosticWeightSum / diagnosticTapsF, diagnosticEdgeSum / diagnosticTapsF))
        : indirect;
    return float4(payload, region);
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
    const EFX_RTGlobalState rtState = EFX_Kernel_RTState(EFX_SSGI_OverrideRT, EFX_FWActive, EFX_FW7RT, EFX_FW8RT, EFX_SSGI_RTRayLength, EFX_SSGI_RTCameraFOV, EFX_SSGI_RTTemporalJitter, EFX_SSGI_RTJitterPattern);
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
    // share one fetch expression (the former textual duplicate - same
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
        // default (0.5 x 0.02 = the former hardcoded 0.01), better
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
    // highlights or light sources (luma > 0.6) - the prior 0.3 -> 0.7 gate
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
    // under Normal only (the former unconditional pre-scale composed with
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
            // Override Debanding & Dithering ON: the LOCAL systems are scoped to
            // the GI presence (strengths scaled by where the illumination actively
            // contributes), so the local application lands exactly where the
            // effect is active.
            EFX_DebandDitherState effectiveDD = ddState;
            effectiveDD.debandStrength *= giPresence;
            effectiveDD.ditherStrength *= giPresence;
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
    float4 EFX_FW7RT = EFX_Kernel_Texel(7);
    float4 EFX_FW8RT = EFX_Kernel_Texel(8);
    const EFX_RTGlobalState rtState = EFX_Kernel_RTState(EFX_SSGI_OverrideRT, EFX_FWActive, EFX_FW7RT, EFX_FW8RT, EFX_SSGI_RTRayLength, EFX_SSGI_RTCameraFOV, EFX_SSGI_RTTemporalJitter, EFX_SSGI_RTJitterPattern);
    const bool rtEnableResolved = rtState.enabled;
    const int debugMode = EFX_Kernel_Debug(EFX_SSGI_Debug, EFX_FWActive, (int)EFX_FW2.a);
    float4 stored = tex2Dlod(EFX_SSGI_TemporalPoint, float4(EFX_ClampUV(uv), 0.0, 0.0));
    // Same-depth ghost clamp (the shared EFX_RT_TemporalStoreClamp): only
    // the temporal implementation reads the history back, so every other
    // configuration stores the default verbatim form and skips the clamp
    // neighborhood (uniform-coherent branch - no per-pixel divergence). The
    // clamp box shape follows the History Clamp control (Padded Range is the
    // validated default; Variance Moments is the variance-moments GI firefly cure).
    // Bypassed texels join the guard: out-of-region pixels (payload and
    // region factor both zero) and diagnostic frames have their tag poisoned
    // below and are never read back (the temporal resolve and the
    // multi-bounce reader both tag-check), so the nine-tap clamp is
    // unobservable there (the Reflections and AO stores guard the same way;
    // a zero History Weight additionally deadens the only blend consumer).
    float3 storedPayload = (rtEnableResolved && (EFX_SSGI_RTImplementation == 2 || EFX_SSGI_RTImplementation == 3)
                            && EFX_SSGI_HistoryWeight > 0.0 && stored.a > 0.0 && debugMode != 6)
        ? EFX_RT_TemporalStoreClamp(stored.rgb, uv, EFX_SSGI_TemporalPoint, EFX_SSGI_HistoryClamp)
        : stored.rgb;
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
        // Bounded inverse Reinhard: the former color / max(1.1 - color, 0.001)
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
        "\n"
        "Screen-space global illumination: deterministic gather\n"
        "and opt-in ray-traced indirect estimators share the\n"
        "gather controls and the indirect-lighting stage.\n"
        "\n"
        "Gather estimators:\n"
        "Fast Neighborhood: base ring with soft depth rejection\n"
        "Depth-Weighted Gather: outer 1.75x ring with\n"
        "  sharp depth rejection\n"
        "Diffuse Color Bleed: tints gather with neighbor chroma\n"
        "Edge-Aware Clamped Gather: edge weighting plus\n"
        "  a neighbor-luminance radiance clamp\n"
        "Multi-Scale Edge-Aware Indirect: three radial\n"
        "  bands (0.75x / 1.65x / 2.5x radius)\n"
        "Light-Source Emitter Gather: neighbors above\n"
        "  the emitter threshold radiate as lights\n"
        "Ray-traced estimators (opt-in):\n"
        "Diffuse Rays: hit radiance with distance falloff\n"
        "Diffuse Rays + Hit Bounce: second bounce from\n"
        "  a 4-tap mean around each hit\n"
        "Temporal Diffuse Rays: diffuse rays accumulated\n"
        "  over frames via motion vectors\n"
        "Glossy VNDF Rays: GGX visible-normal sampling\n"
        "  for grazing-angle lobe energy (temporal)\n"
        "\n"
        "Requires correctly selected game depth. The temporal\n"
        "estimators need the Motion Vectors provider of\n"
        "'EchelonFX | Framework'. Not full-scene global\n"
        "illumination.\n"
        "\n"
        "********************************************************\n"
        "";
    ui_category_order = "Global Illumination\0Indirect Lighting\0Ray Tracing\0Adaptive Sampling\0Blending\0Film Grain\0Depth Buffer\0Motion Vectors\0Debanding & Dithering\0Debug\0";
>
{
    pass SSGISceneCopy { VertexShader = PostProcessVS; PixelShader = EFX_SSGI_SceneCopyPS; RenderTarget = EchelonFX_SceneMips; GenerateMipMaps = true; }
    pass SSGIEstimate { VertexShader = PostProcessVS; PixelShader = EFX_SSGI_EstimatePS; RenderTarget = EFX_SSGI_Temporal; }
    pass SSGIComposite { VertexShader = PostProcessVS; PixelShader = EFX_SSGI_CompositePS; }
    pass SSGIStoreHistory { VertexShader = PostProcessVS; PixelShader = EFX_SSGI_StorePS; RenderTarget = EFX_SSGI_History; }
}
