/*=============================================================================

 _____     _          _             _______  __
| ____|___| |__   ___| | ___  _ __ |  ___\ \/ /
|  _| / __| '_ \ / _ \ |/ _ \| '_ \| |_   \  /
| |__| (__| | | |  __/ | (_) | | | |  _|  /  \
|_____\___|_| |_|\___|_|\___/|_| |_|_|   /_/\_\

This file is open-source and provided to the community "as is" without any express or implied warranties. It may be used and copied freely and without restriction.

===============================================================================

EchelonFX | Volumetric Dust

Screen-space volumetric dust with two elements: the dust haze
(a fine clinging fog that gathers around bright areas) and the
dust motes (3D particles with lifecycle, wander and glint),
deployed individually or together in a single-pass composite
march with independent per-element transmittances. Depth-aware,
scene-luminance aware, animated by per-element wind, positioned
in View, World or Screen space (the shared Positioning Space
selection), and complemented by an opt-in screen-space
path-traced light layer.

=============================================================================*/


#include "../Core/EchelonFX_Kernel.fxh"
#include "../Core/EchelonFX_AdaptiveSampling.fxh"
#include "../Core/EchelonFX_FilmGrain.fxh"
#include "../Core/EchelonFX_VolumetricCore.fxh"
#include "../Core/EchelonFX_VolumetricDustCore.fxh"
#define EFX_RT_NO_RAYDATA
#include "../Core/EchelonFX_RayTracingVolumetric.fxh"

// ===========================================================================
// 1. Volumetric Dust (the primary group: the shared selectors and the
//    scene-aware responses both elements read)
// ===========================================================================
uniform int EFX_Dust_Implementation < ui_category = "Volumetric Dust"; ui_label = "Implementation"; ui_type = "combo"; ui_items = "Dust Haze\0Dust Motes\0Haze + Motes (Composite)\0"; ui_tooltip = "Which dust elements run. Dust Haze: the fine clinging haze alone (the light-shaft glow). Dust Motes: the 3D particle element alone (hash-cell motes with lifecycle, wander and glint). Haze + Motes (Composite): both elements in one shared single-pass march - the full composite. Each element's complete visual system lives in its own group below (Dust Haze / Dust Mote, each carrying its Spatial Response, Structure, Noise Field / Sprite & Lifecycle, Lighting, Color and Animation sections as radio header subgroups inside the group).";  ui_category_closed = 1;> = 0;

uniform int EFX_Dust_Quality < ui_category = "Volumetric Dust"; ui_label = "Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip = "March fidelity. The volume march runs 8/12/16/20 steps from Performance through Ultra (more steps sample the volume more finely along the ray at a proportionally higher cost). The Ray Tracing layer's ray/step budgets follow the same ladder (rays 2/2/3/4, steps 3/4/6/8). Global follows the shared quality level of the 'EchelonFX | Framework' effect."; > = 1;

uniform int EFX_Dust_PositionSpace < ui_category = "Volumetric Dust"; ui_label = "Positioning Space"; ui_type = "combo"; ui_items = "View Space (Camera-Relative)\0World Space (Motion-Anchored)\0Screen Space (Display-Fixed)\0"; ui_tooltip = "The coordinate space the dust's noise fields are positioned in. Both elements follow this selection; each element scales the World Space anchoring through its own Camera Movement Response (in the Dust Haze / Dust Mote groups).\nView Space (Camera-Relative): the default. The noise sample positions reconstruct through the aspect-corrected view frustum (the Camera Field of View) at each march step's depth, so the dust carries true depth parallax and translates with the camera.\nWorld Space (Motion-Anchored): each march step's sample position additionally compensates the camera motion published by the motion-vector provider (scaled by the element's Camera Movement Response), so the dust stays anchored to the world while the camera pans. Without a trusted motion vector the compensation drops to zero and the view-space behavior applies. Two stability refinements ride on top: a sub-pixel ease-in ramps the anchoring up over the first pixel of measured motion (smoothing the flicker of pixel-quantized motion vectors), and a far-field damping attenuates the depth-proportional compensation with depth (where estimation error would read as smear).\nScreen Space (Display-Fixed): the noise field's lateral axes reconstruct once at the march's reach instead of at each step's depth, so the pattern hangs on the display (no depth parallax along the ray, no camera reaction); the depth axis still carries the march for the volumetric fade, the atmospheric perspective and the mote sizing."; > = 0;

uniform float EFX_Dust_AtmosphericPerspective < __UNIFORM_SLIDER_FLOAT1 ui_category = "Volumetric Dust"; ui_label = "Atmospheric Perspective"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Per-step depth fade: near dust is denser, far dust is sparser (normalized against each element's march distance; motes also shrink with depth). 0 keeps the volume uniform with depth."; > = 0.4;

uniform float EFX_Dust_SceneLuminanceAdaptation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Volumetric Dust"; ui_label = "Scene Luminance Adaptation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "How strongly both elements adapt to the scene's tone-mapped brightness: dark scenes have less visible dust, bright scenes more (the dust quiets in the dark instead of glowing artificially). 0 disables the adaptation."; > = 0.65;

// ===========================================================================
// 2. Dust Haze (the haze element's own group: every section a radio header
//    subgroup inside the "Dust Haze" group - Spatial Response, Structure,
//    Noise Field, Lighting, Color, Animation, in that order)
// ===========================================================================
uniform int EFX_Dust_Haze_SpatialHeader < ui_type = "radio"; ui_category = "Dust Haze"; ui_label = " "; ui_text = "\nDust Haze: Spatial Response"; ui_tooltip = "Section label, not a functional control. The setting below shapes how strongly the haze follows the World Space (Motion-Anchored) positioning of the Positioning Space selector above.";  ui_category_closed = 1;> = 0;
uniform float EFX_Dust_Haze_CameraResponse < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Haze"; ui_label = "Camera Movement Response"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "How strongly the haze's noise field follows the World Space (Motion-Anchored) positioning of the Positioning Space selector. Only active while Positioning Space is World Space (Motion-Anchored). 1.0 (the default) applies the full camera-motion compensation, so the haze appears anchored to the world as the camera pans; 0 keeps the view-space behavior (the pattern slides with the camera); intermediate values compensate at a proportionally reduced rate, so the haze lags believably between the two. The shared positioning component's far-field damping and sub-pixel ease-in apply on top (the compensation attenuates gently with depth and ramps in over the first pixel of measured motion). In View Space and Screen Space this control has no effect."; > = 1.0;

uniform int EFX_Dust_Haze_StructureHeader < ui_type = "radio"; ui_category = "Dust Haze"; ui_label = " "; ui_text = "\nDust Haze: Structure"; ui_tooltip = "Section label, not a functional control. The settings below shape the haze body's strength and reach."; > = 0;
uniform float EFX_Dust_Haze_Strength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Haze"; ui_label = "Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "The haze element's master contribution gate. 0 bypasses the haze entirely (its march steps, density evaluations and transmittance are skipped); 1.0 is the full haze."; > = 0.65;
uniform float EFX_Dust_Haze_Density < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Haze"; ui_label = "Density"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip = "The haze's base volume density multiplier (its Beer-Lambert extinction and in-scattering scale with it). Adds to the Humidity floor of the Dust Haze: Color section; zero both to neutralize the haze."; > = 0.85;
uniform float EFX_Dust_Haze_MaxDistance < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Haze"; ui_label = "Max Distance"; ui_min = 1.0; ui_max = 128.0; ui_step = 1.0; ui_tooltip = "The haze march's maximum reach in view-space units: the march length is the scene depth x Max Distance, clamped to Max Distance. In the composite the larger of the two elements' distances sets the shared march length. Longer marches spread the same step count over more distance (coarser sampling per unit)."; > = 65.0;

uniform int EFX_Dust_Haze_NoiseHeader < ui_type = "radio"; ui_category = "Dust Haze"; ui_label = " "; ui_text = "\nDust Haze: Noise Field"; ui_tooltip = "Section label, not a functional control. The settings below shape the haze's noise field: its scale, its contrast shaping and its dark-scene floor."; > = 0;
uniform float EFX_Dust_Haze_NoiseScale < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Haze"; ui_label = "Noise Scale"; ui_min = 0.01; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Spatial frequency of the haze's 3D noise field: lower values produce broader, smoother haze banks; higher values chop the haze into fine patches."; > = 0.12;
uniform float EFX_Dust_Haze_NoiseStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Haze"; ui_label = "Noise Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Amplitude of the haze's noise modulation on its base density."; > = 0.75;
uniform float EFX_Dust_Haze_ClusterStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Haze"; ui_label = "Cluster Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "How strongly the upper band of the noise field (above 0.4) clusters into denser patches - the dusty clumps inside the general haze."; > = 0.28;
uniform float EFX_Dust_Haze_DarkFloor < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Haze"; ui_label = "Dark Floor"; ui_min = 0.0; ui_max = 0.5; ui_step = 0.01; ui_tooltip = "Minimum haze density so the haze never fully disappears in dark scenes (the floor the noise-modulated density is clamped to from below)."; > = 0.05;

// ===========================================================================
// 2a. Dust Haze: Lighting (the haze element's own response chain, a radio
//     header subgroup inside the "Dust Haze" group)
// ===========================================================================
uniform int EFX_Dust_Haze_LightingHeader < ui_type = "radio"; ui_category = "Dust Haze"; ui_label = " "; ui_text = "\nDust Haze: Lighting"; ui_tooltip = "Section label, not a functional control. The settings below are the haze element's lighting response: in-scattered radiance intensity, Beer-Lambert extinction, the scene-brightness gate and response, and the Henyey-Greenstein phase asymmetry."; > = 0;
uniform float EFX_Dust_Haze_Scattering < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Haze"; ui_label = "Scattering Intensity"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.01; ui_tooltip = "The haze's in-scattered radiance intensity: how brightly the haze glows from scattered scene light. Higher values produce a brighter, more luminous haze; 0 = the haze is dark (only extinction, no glow)."; > = 0.75;
uniform float EFX_Dust_Haze_Extinction < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Haze"; ui_label = "Extinction"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip = "The haze's Beer-Lambert extinction coefficient: how strongly the haze body darkens the scene behind it. The haze density multiplies this coefficient inside its own transmittance (the haze never dims the motes' radiance)."; > = 0.28;
uniform float EFX_Dust_Haze_BrightnessThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Haze"; ui_label = "Brightness Threshold"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip = "The scene luminance threshold that illuminates the haze: scene pixels brighter than this threshold light the haze up (the brightness gate that concentrates the haze around light shafts)."; > = 0.65;
uniform float EFX_Dust_Haze_LightResponse < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Haze"; ui_label = "Luminance Response"; ui_min = 0.0; ui_max = 3.0; ui_step = 0.01; ui_tooltip = "How strongly the haze responds to scene brightness. At 0 the haze is uniformly visible; at 1.0 the haze is significantly brighter near illuminated areas."; > = 1.2;
uniform float EFX_Dust_Haze_LightingContrast < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Haze"; ui_label = "Lighting Contrast"; ui_min = 0.25; ui_max = 2.0; ui_step = 0.05; ui_tooltip = "Shapes the contrast of the haze's scene-driven illumination after its Brightness Threshold gate. Below 1 flattens the response; above 1 makes bright regions contribute more strongly and dim regions less. Density and extinction are unaffected. 1.0 preserves the current lighting response."; > = 1.0;
uniform float EFX_Dust_Haze_Anisotropy < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Haze"; ui_label = "Anisotropy"; ui_min = -0.85; ui_max = 0.85; ui_step = 0.01; ui_tooltip = "The Henyey-Greenstein phase function asymmetry of the haze's light response. Positive values produce forward-scattering; negative values back-scattering; 0 = isotropic. The Ray Tracing layer's phase-shaped implementations fold the average of both elements' asymmetries into their phase response."; > = 0.0;

// ===========================================================================
// 2b. Dust Haze: Color (the haze element's own palette, a radio header
//     subgroup inside the "Dust Haze" group)
// ===========================================================================
uniform int EFX_Dust_Haze_ColorHeader < ui_type = "radio"; ui_category = "Dust Haze"; ui_label = " "; ui_text = "\nDust Haze: Color"; ui_tooltip = "Section label, not a functional control. The settings below are the haze element's palette and color post-processing: the preset resolver and the haze's own Color, the chroma shaping, the humidity floor, the visibility gain, the luminance-preserving scattering tint and the ambient environmental coloration."; > = 0;
uniform int EFX_Dust_Haze_ColorPreset < ui_category = "Dust Haze"; ui_label = "Color Preset"; ui_type = "combo"; ui_items = "Natural\0Chroma\0Source\0Warm\0Cold\0Custom\0"; ui_tooltip = "The haze's dust palette, resolved through the centralized EchelonFX preset table. Natural (the default) uses the haze's own tailored warm dust tone; Chroma couples the tint to the pixel's own light-source chromaticity (a local luminance-normalized estimate with no neighborhood fetch - unlike Source, which applies the pixel's raw color, Chroma normalizes it to a hue so no distant source can ghost into the dust); Source applies the pixel's source (scene) color, so the haze inherits the scene's own palette; Warm and Cold apply the shared suite-wide golden-warm and cold-morning palette; Custom uses the haze's Color below."; > = 0;
uniform float3 EFX_Dust_Haze_CustomColor < ui_category = "Dust Haze"; ui_label = "Color"; ui_type = "color"; ui_tooltip = "The haze's dust color (used when the Color Preset is Custom). The default matches the haze's Natural preset, so Custom starts exactly where Natural is."; > = float3(0.78, 0.72, 0.60);
uniform float EFX_Dust_Haze_ColorAdaptation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Haze"; ui_label = "Color Adaptation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "The haze's chroma adaptation: progressively couples the resolved haze color toward the scene's dominant light-source chromaticity (the shared 8-tap luminance-weighted ring estimate, fetched once per pixel for both elements), keeping the color's own luminance - warm scene light warms the dust, cool light cools it, neutral light leaves it untouched. Works on top of ANY Color Preset (unlike the Chroma preset, which replaces the palette outright, adaptation blends it continuously), so the element keeps its tuned character while inheriting the environment's hue. 0 (the default) keeps the resolved color unchanged (bit-identical - the shared estimate's 8 marginal fetches never execute); 1.0 fully adopts the dominant chroma."; > = 0.0;
uniform float EFX_Dust_Haze_Saturation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Haze"; ui_label = "Saturation"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip = "Chroma of the resolved haze color: 0 = the luma-only gray of the resolved palette, 1 = the palette as-is, above 1 = exaggerated chroma."; > = 0.85;
uniform float EFX_Dust_Haze_Humidity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Haze"; ui_label = "Humidity"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Adds a baseline density floor to the haze (a humid, heavy air read). The floor joins the haze's base Density before the march; zero both to neutralize the haze."; > = 0.18;
uniform float EFX_Dust_Haze_Visibility < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Haze"; ui_label = "Visibility"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.01; ui_tooltip = "Gain on the haze's in-scattered radiance, applied after the extinction: higher values make the haze glow brighter (a bright, dense-air read), lower values leave clear air with faint haze, 0 leaves only the extinction (dark haze)."; > = 1.0;
uniform float EFX_Dust_Haze_ColorScattering < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Haze"; ui_label = "Color Scattering"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Luminance-preserving scattering tint: drives the haze color's brightness with the local haze light (the pixel's own luminance) while keeping its chroma offsets - bright sources genuinely tint the haze around them."; > = 0.5;
uniform float EFX_Dust_Haze_AmbientColorResponse < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Haze"; ui_label = "Ambient Color Response"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Blends the haze color toward a bounded wide-radius ambient estimate of the environment (an 8-tap pixel-isotropic ring around the pixel): the haze inherits the environment's chroma and illumination. 0 keeps the pure palette."; > = 0.0;
uniform float EFX_Dust_Haze_AtmosphericTint < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Haze"; ui_label = "Atmospheric Tint"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "The haze's aerial-perspective COLOR drift: as depth grows, the haze color drifts toward the shared aerial palette (a cool, desaturated morning-haze tone), keeping its own luminance - the color response of aerial perspective, independent of the Atmospheric Perspective control (which shapes the per-step density and size fade, not the palette). The response builds from mid-depth toward the far plane through a smoothstep, so near dust keeps its palette and only the distant medium carries the atmospheric read. 0 (the default) keeps the resolved color unchanged (bit-identical); 1.0 is the full drift at the far plane."; > = 0.0;

// ===========================================================================
// 2c. Dust Haze: Animation (the haze element's own wind chain, a radio
//     header subgroup inside the "Dust Haze" group)
// ===========================================================================
uniform int EFX_Dust_Haze_AnimationHeader < ui_type = "radio"; ui_category = "Dust Haze"; ui_label = " "; ui_text = "\nDust Haze: Animation"; ui_tooltip = "Section label, not a functional control. The settings below are the haze element's atmospheric motion: the master switch, the Drift / Turbulence / Gusts behavior layers, the speed and strength of the advection and the two envelope amplitudes."; > = 0;
uniform bool EFX_Dust_Haze_WindEnable < ui_category = "Dust Haze"; ui_label = "Enable Dust Motion"; ui_tooltip = "Master switch of the haze's atmospheric motion: the wind advects the haze's noise field through the volume (temporal + scene-depth anchored, so the motion does not shift with the camera) and modulates its density."; > = true;
uniform int EFX_Dust_Haze_WindBehavior < ui_category = "Dust Haze"; ui_label = "Motion Behavior"; ui_type = "combo"; ui_items = "Drift\0Drift + Turbulence\0Drift + Gusts\0Drift + Turbulence + Gusts\0"; ui_tooltip = "The haze motion's behavior layers: Drift (the baseline temporal + depth-anchored advection), Turbulence (a domain warp of the motion field), Gusts (periodic density pulses)."; > = 0;
uniform float EFX_Dust_Haze_WindSpeed < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Haze"; ui_label = "Motion Speed"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip = "Rate of the haze's drift and of its turbulence/gust phases."; > = 0.3;
uniform float EFX_Dust_Haze_WindStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Haze"; ui_label = "Motion Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Amplitude of the haze's motion: the wind offset's reach and the density breathing the motion induces."; > = 0.5;
uniform float EFX_Dust_Haze_WindTurbulence < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Haze"; ui_label = "Turbulence"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Strength of the turbulence domain warp (behaviors 1 and 3 only)."; > = 0.35;
uniform float EFX_Dust_Haze_WindGusts < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Haze"; ui_label = "Gusts"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Strength of the periodic density pulses (behaviors 2 and 3 only)."; > = 0.3;

// ===========================================================================
// 3. Dust Mote (the mote element's own group: every section a radio header
//    subgroup inside the "Dust Mote" group - Spatial Response, Structure,
//    Sprite & Lifecycle, Lighting, Color, Animation, in that order)
// ===========================================================================
uniform int EFX_Dust_Mote_SpatialHeader < ui_type = "radio"; ui_category = "Dust Mote"; ui_label = " "; ui_text = "\nDust Mote: Spatial Response"; ui_tooltip = "Section label, not a functional control. The settings below shape the motes' spatial response (how strongly the element follows the World Space anchoring of the Positioning Space selector) and their free-space motion.";  ui_category_closed = 1;> = 0;
uniform float EFX_Dust_Mote_CameraResponse < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Camera Movement Response"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "How strongly the motes' cell field follows the World Space (Motion-Anchored) positioning of the Positioning Space selector. Only active while Positioning Space is World Space (Motion-Anchored). 1.0 (the default) applies the full camera-motion compensation, so the motes appear anchored to the world as the camera pans; 0 keeps the view-space behavior (the swarm slides with the camera); intermediate values compensate at a proportionally reduced rate, so the swarm lags believably between the two. The shared positioning component's far-field damping and sub-pixel ease-in apply on top (the compensation attenuates gently with depth and ramps in over the first pixel of measured motion). In View Space and Screen Space this control has no effect."; > = 1.0;
uniform float EFX_Dust_Mote_Wander < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "3D Wander"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Amplitude of the per-mote 3D wander: each mote drifts around its cell anchor in view space with a per-cell decorrelated phase (the lateral wander shifts the mote across its cell; the depth wander modulates its apparent size, reading as motes drifting toward and away from the camera). 0 pins every mote to its cell anchor."; > = 0.25;
uniform float EFX_Dust_Mote_WanderSpeed < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Wander Speed"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip = "Rate of the per-mote 3D wander phases."; > = 0.4;

uniform int EFX_Dust_Mote_StructureHeader < ui_type = "radio"; ui_category = "Dust Mote"; ui_label = " "; ui_text = "\nDust Mote: Structure"; ui_tooltip = "Section label, not a functional control. The settings below shape the mote particle body: its strength, count and per-mote silhouette."; > = 0;
uniform float EFX_Dust_Mote_Strength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "The mote element's master contribution gate. 0 bypasses the motes entirely (their march steps, density evaluations and transmittance are skipped); 1.0 is the full mote swarm."; > = 0.65;
uniform float EFX_Dust_Mote_Density < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Density"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip = "The motes' base volume density multiplier (their Beer-Lambert extinction and in-scattering scale with it). Adds to the Humidity floor of the Dust Mote: Color section; zero both to neutralize the motes."; > = 0.85;
uniform float EFX_Dust_Mote_MaxDistance < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Max Distance"; ui_min = 1.0; ui_max = 128.0; ui_step = 1.0; ui_tooltip = "The mote march's maximum reach in view-space units: the march length is the scene depth x Max Distance, clamped to Max Distance. In the composite the larger of the two elements' distances sets the shared march length. Longer marches spread the same step count over more distance (coarser sampling per unit)."; > = 65.0;
uniform float EFX_Dust_Mote_Size < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Size"; ui_min = 0.1; ui_max = 8.0; ui_step = 0.1; ui_tooltip = "The mote hash-cell size in view-space units: smaller cells pack more, smaller motes; larger cells produce fewer, larger particles. The per-step depth fade (atmospheric perspective) shrinks far motes on top of this."; > = 3.0;
uniform float EFX_Dust_Mote_NearSize < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Near Depth Size"; ui_min = 0.25; ui_max = 3.0; ui_step = 0.05; ui_tooltip = "The mote size multiplier at the march's near end (the closest sampled depth): the near/far pair fixes how strongly motes shrink with depth - the per-step depth fade interpolates from this value down to the Far Depth Size by the atmospheric perspective. 1.5 (the default) grows near motes to one and a half times their base Size (the closer-larger aerial read); 1.0 disables the near growth."; > = 1.5;
uniform float EFX_Dust_Mote_FarSize < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Far Depth Size"; ui_min = 0.25; ui_max = 3.0; ui_step = 0.05; ui_tooltip = "The mote size multiplier at the march's far end (the deepest sampled depth): the per-step depth fade interpolates from the Near Depth Size down to this value by the atmospheric perspective. 0.5 (the default) halves far motes (the atmospheric distance read); values equal to the Near Depth Size disable the depth shrink entirely; lower values shrink far motes more aggressively."; > = 0.5;
uniform float EFX_Dust_Mote_Threshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Threshold"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "The per-cell mote acceptance threshold: cells whose hash is at or above it spawn a mote. Lower values fill the volume with motes; higher values thin the swarm. The threshold is modulated at runtime by the scene brightness (brighter areas lower it: more motes in the light)."; > = 0.7;
uniform float EFX_Dust_Mote_RadiusMin < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Radius Min"; ui_min = 0.0; ui_max = 0.5; ui_step = 0.01; ui_tooltip = "The minimum per-mote radius (as a fraction of the cell): the base radius every mote's per-cell variation builds from."; > = 0.3;
uniform float EFX_Dust_Mote_RadiusVar < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Radius Variation"; ui_min = 0.0; ui_max = 0.5; ui_step = 0.01; ui_tooltip = "The per-mote radius variation range (added on top of the Radius Min through the per-cell hash): how much motes differ in size from their neighbors."; > = 0.2;

uniform int EFX_Dust_Mote_SpriteLifecycleHeader < ui_type = "radio"; ui_category = "Dust Mote"; ui_label = " "; ui_text = "\nDust Mote: Sprite & Lifecycle"; ui_tooltip = "Section label, not a functional control. The settings below cover the mote sprite rendering and the production lifecycle envelope."; > = 0;
uniform bool EFX_Dust_Mote_UseSpriteTexture < ui_category = "Dust Mote"; ui_label = "Use Sprite Texture"; ui_tooltip = "Renders each accepted mote through the shared 4x4 dust sprite sheet (soft irregular particle silhouettes) instead of the procedural radial falloff. Costs one texture fetch per accepted mote step."; > = false;
uniform bool EFX_Dust_Mote_LifecycleEnable < ui_category = "Dust Mote"; ui_label = "Enable Lifecycle"; ui_tooltip = "The production mote spawn/hold/fade envelope: each mote cell carries a deterministic spawn time derived from its hash, and the mote's age within its lifetime determines a fade-in / hold / fade-out. The lifecycle is decorrelated per cell so individual motes fade in and out independently (the 'random generation' behavior)."; > = true;
uniform float EFX_Dust_Mote_Lifetime < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Lifetime"; ui_min = 0.5; ui_max = 20.0; ui_step = 0.5; ui_tooltip = "The length of one mote lifecycle cycle in seconds (spawn, hold, fade, respawn)."; > = 5.0;
uniform float EFX_Dust_Mote_SpawnRate < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Spawn Rate"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "The lifecycle duty cycle: at 1.0 each mote is alive for its full lifetime; at 0.5 it is alive for half the lifetime then respawns after a gap; at 0 no mote ever spawns."; > = 0.7;
uniform float EFX_Dust_Mote_FadeDuration < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Fade Duration"; ui_min = 0.05; ui_max = 3.0; ui_step = 0.05; ui_tooltip = "The fade-in and fade-out duration inside each lifecycle cycle (the hold time is the remainder)."; > = 0.8;

// ===========================================================================
// 3a. Dust Mote: Lighting (the mote element's own response chain plus the
//     mote-only sparkle controls, a radio header subgroup inside the
//     "Dust Mote" group)
// ===========================================================================
uniform int EFX_Dust_Mote_LightingHeader < ui_type = "radio"; ui_category = "Dust Mote"; ui_label = " "; ui_text = "\nDust Mote: Lighting"; ui_tooltip = "Section label, not a functional control. The settings below are the mote element's lighting response: in-scattered radiance intensity, Beer-Lambert extinction, the scene-brightness gate and response, the Henyey-Greenstein phase asymmetry and the mote-only glint pair and Light Emission."; > = 0;
uniform float EFX_Dust_Mote_Scattering < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Scattering Intensity"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.01; ui_tooltip = "The motes' in-scattered radiance intensity: how brightly the motes glow from scattered scene light. Higher values produce brighter particles; 0 = the motes are dark (only extinction, no glow)."; > = 0.75;
uniform float EFX_Dust_Mote_Extinction < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Extinction"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip = "The motes' Beer-Lambert extinction coefficient: how strongly the mote body darkens the scene behind it. The mote density multiplies this coefficient inside its own transmittance (the motes never dim the haze's radiance)."; > = 0.28;
uniform float EFX_Dust_Mote_BrightnessThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Brightness Threshold"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip = "The scene luminance threshold that illuminates the motes: scene pixels brighter than this threshold light the particles up (the brightness gate that concentrates motes around light shafts and lowers their acceptance threshold there)."; > = 0.65;
uniform float EFX_Dust_Mote_LightResponse < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Luminance Response"; ui_min = 0.0; ui_max = 3.0; ui_step = 0.01; ui_tooltip = "How strongly the motes respond to scene brightness. At 0 the motes are uniformly visible; at 1.0 the motes are significantly brighter near illuminated areas."; > = 1.2;
uniform float EFX_Dust_Mote_LightingContrast < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Lighting Contrast"; ui_min = 0.25; ui_max = 2.0; ui_step = 0.05; ui_tooltip = "Shapes the contrast of the motes' scene-driven illumination after their Brightness Threshold gate. Below 1 flattens the response; above 1 makes bright regions contribute more strongly and dim regions less. Mote density and extinction are unaffected. 1.0 preserves the current lighting response."; > = 1.0;
uniform float EFX_Dust_Mote_Anisotropy < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Anisotropy"; ui_min = -0.85; ui_max = 0.85; ui_step = 0.01; ui_tooltip = "The Henyey-Greenstein phase function asymmetry of the motes' light response. Positive values produce forward-scattering; negative values back-scattering; 0 = isotropic. The Ray Tracing layer's phase-shaped implementations fold the average of both elements' asymmetries into their phase response."; > = 0.0;
uniform float EFX_Dust_Mote_GlintThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Glint Threshold"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip = "The scene luminance above which a mote glints (sparkles)."; > = 0.8;
uniform float EFX_Dust_Mote_GlintStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Glint Strength"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.05; ui_tooltip = "How brightly glinting motes sparkle above their base radiance (the glint bloom real dust exhibits in direct light)."; > = 1.5;
uniform float EFX_Dust_Mote_LightEmission < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Light Emission"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.05; ui_tooltip = "Scales the mote element's radiance contribution independently of the shared scattering intensity (the motes carry their own emission control because they read as light-catching particles rather than a bulk medium)."; > = 1.0;

// ===========================================================================
// 3b. Dust Mote: Color (the mote element's own palette, a radio header
//     subgroup inside the "Dust Mote" group)
// ===========================================================================
uniform int EFX_Dust_Mote_ColorHeader < ui_type = "radio"; ui_category = "Dust Mote"; ui_label = " "; ui_text = "\nDust Mote: Color"; ui_tooltip = "Section label, not a functional control. The settings below are the mote element's palette and color post-processing: the preset resolver and the motes' own Color, the chroma shaping, the humidity floor, the visibility gain, the luminance-preserving scattering tint and the ambient environmental coloration."; > = 0;
uniform int EFX_Dust_Mote_ColorPreset < ui_category = "Dust Mote"; ui_label = "Color Preset"; ui_type = "combo"; ui_items = "Natural\0Chroma\0Source\0Warm\0Cold\0Custom\0"; ui_tooltip = "The motes' dust palette, resolved through the centralized EchelonFX preset table. Natural (the default) uses the motes' own tailored warm dust tone; Chroma couples the tint to the pixel's own light-source chromaticity (a local luminance-normalized estimate with no neighborhood fetch - unlike Source, which applies the pixel's raw color, Chroma normalizes it to a hue so no distant source can ghost into the dust); Source applies the pixel's source (scene) color, so the motes inherit the scene's own palette; Warm and Cold apply the shared suite-wide golden-warm and cold-morning palette; Custom uses the motes' Color below."; > = 0;
uniform float3 EFX_Dust_Mote_CustomColor < ui_category = "Dust Mote"; ui_label = "Color"; ui_type = "color"; ui_tooltip = "The motes' dust color (used when the Color Preset is Custom). The default matches the motes' Natural preset, so Custom starts exactly where Natural is."; > = float3(0.78, 0.72, 0.60);
uniform float EFX_Dust_Mote_ColorAdaptation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Color Adaptation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "The motes's chroma adaptation: progressively couples the resolved motes color toward the scene's dominant light-source chromaticity (the shared 8-tap luminance-weighted ring estimate, fetched once per pixel for both elements), keeping the color's own luminance - warm scene light warms the dust, cool light cools it, neutral light leaves it untouched. Works on top of ANY Color Preset (unlike the Chroma preset, which replaces the palette outright, adaptation blends it continuously), so the element keeps its tuned character while inheriting the environment's hue. 0 (the default) keeps the resolved color unchanged (bit-identical - the shared estimate's 8 marginal fetches never execute); 1.0 fully adopts the dominant chroma."; > = 0.0;
uniform float EFX_Dust_Mote_Saturation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Saturation"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip = "Chroma of the resolved mote color: 0 = the luma-only gray of the resolved palette, 1 = the palette as-is, above 1 = exaggerated chroma."; > = 0.85;
uniform float EFX_Dust_Mote_Humidity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Humidity"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Adds a baseline density floor to the motes (a humid, heavy air read). The floor joins the motes' base Density before the march; zero both to neutralize the motes."; > = 0.18;
uniform float EFX_Dust_Mote_Visibility < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Visibility"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.01; ui_tooltip = "Gain on the motes' in-scattered radiance, applied after the extinction: higher values make the particles glow brighter (a bright, dense-air read), lower values leave faint dust, 0 leaves only the extinction (dark motes)."; > = 1.0;
uniform float EFX_Dust_Mote_ColorScattering < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Color Scattering"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Luminance-preserving scattering tint: drives the mote color's brightness with the local mote light (the pixel's own luminance) while keeping its chroma offsets - bright sources genuinely tint the motes around them."; > = 0.5;
uniform float EFX_Dust_Mote_AmbientColorResponse < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Ambient Color Response"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Blends the mote color toward a bounded wide-radius ambient estimate of the environment (an 8-tap pixel-isotropic ring around the pixel): the motes inherit the environment's chroma and illumination. 0 keeps the pure palette."; > = 0.0;
uniform float EFX_Dust_Mote_AtmosphericTint < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Atmospheric Tint"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "The motes's aerial-perspective COLOR drift: as depth grows, the motes color drifts toward the shared aerial palette (a cool, desaturated morning-haze tone), keeping its own luminance - the color response of aerial perspective, independent of the Atmospheric Perspective control (which shapes the per-step density and size fade, not the palette). The response builds from mid-depth toward the far plane through a smoothstep, so near dust keeps its palette and only the distant medium carries the atmospheric read. 0 (the default) keeps the resolved color unchanged (bit-identical); 1.0 is the full drift at the far plane."; > = 0.0;

// ===========================================================================
// 3c. Dust Mote: Animation (the mote element's own wind chain plus the
//     mote-only floating drift - the dancing flake motion - a radio header
//     subgroup inside the "Dust Mote" group)
// ===========================================================================
uniform int EFX_Dust_Mote_AnimationHeader < ui_type = "radio"; ui_category = "Dust Mote"; ui_label = " "; ui_text = "\nDust Mote: Animation"; ui_tooltip = "Section label, not a functional control. The settings below are the mote element's atmospheric motion: the master switch, the Drift / Turbulence / Gusts behavior layers, the speed and strength of the advection, the two envelope amplitudes and the mote-only floating drift pair (the dancing flake motion)."; > = 0;
uniform bool EFX_Dust_Mote_WindEnable < ui_category = "Dust Mote"; ui_label = "Enable Dust Motion"; ui_tooltip = "Master switch of the motes' atmospheric motion: the wind advects the motes' cell field through the volume (temporal + scene-depth anchored, so the motion does not shift with the camera) and modulates their density."; > = true;
uniform int EFX_Dust_Mote_WindBehavior < ui_category = "Dust Mote"; ui_label = "Motion Behavior"; ui_type = "combo"; ui_items = "Drift\0Drift + Turbulence\0Drift + Gusts\0Drift + Turbulence + Gusts\0"; ui_tooltip = "The mote motion's behavior layers: Drift (the baseline temporal + depth-anchored advection), Turbulence (a domain warp of the motion field), Gusts (periodic density pulses)."; > = 0;
uniform float EFX_Dust_Mote_WindSpeed < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Motion Speed"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip = "Rate of the motes' drift and of their turbulence/gust phases."; > = 0.3;
uniform float EFX_Dust_Mote_WindStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Motion Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Amplitude of the motes' motion: the wind offset's reach and the density breathing the motion induces."; > = 0.5;
uniform float EFX_Dust_Mote_WindTurbulence < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Turbulence"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Strength of the turbulence domain warp (behaviors 1 and 3 only)."; > = 0.35;
uniform float EFX_Dust_Mote_WindGusts < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Gusts"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Strength of the periodic density pulses (behaviors 2 and 3 only)."; > = 0.3;
uniform float EFX_Dust_Mote_FloatSpeed < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Float Speed"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip = "Rate of the mote-only floating drift (the dancing flake motion on top of the shared wind)."; > = 0.4;
uniform float EFX_Dust_Mote_FloatStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Dust Mote"; ui_label = "Float Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Amplitude of the mote-only floating drift, advecting the motes' cell field through the volume. 0 leaves the motes on the wind alone."; > = 0.5;

// ===========================================================================
// 4. Ray Tracing (the screen-space path-traced dust layer; the shared
//    system group, following the same structural layout the Ambient
//    Occlusion and Global Illumination effects use). The path-traced layer
//    is ADDITIVE: it computes the dust volume's in-scattered light with
//    screen-space path tracing (jittered depth-screened rays that collect
//    scene light and absorb it through the Beer-Lambert dust body) and
//    works in tandem with the mote and haze systems above - it never
//    replaces them. The estimator family lives in
//    Core/EchelonFX_RayTracing.fxh (one shared march core, the volumetric
//    path tracer and the hybrid merge serve the dust and the volumetric
//    fog's path-traced layers).
// ===========================================================================
uniform bool EFX_Dust_OverrideRT < ui_category = "Ray Tracing"; ui_category_toggle = 1; ui_label = "Override Ray Tracing"; ui_tooltip = "When enabled, this effect runs its screen-space path-traced dust layer (selected below) regardless of the global Enable Ray Tracing toggle in 'EchelonFX | Framework'. The override is the enable: there is no separate local Enable Ray Tracing toggle.\nDisabled by default: the layer runs when the framework's global Enable Ray Tracing master switch is on; with both off, the effect renders its haze and mote systems alone.\nWhile the override is off, Ray Length, Camera Field of View, Temporal Jitter and Jitter Pattern are inherited from the framework's Ray Tracing group. Preset-stored per-effect values reapply the moment this is enabled.";  ui_category_closed = 1;> = false;
uniform int EFX_Dust_RTImplementation < ui_category = "Ray Tracing"; ui_label = "Implementation"; ui_type = "combo"; ui_items = "Screen-Space Path March\0Exponential-Stride Path March\0Long-Range Scatter Rays\0Volumetric Path Tracing\0Hybrid Screen-Space + Volumetric\0"; ui_tooltip = "The path-tracing technique of the dust's path-traced light layer (additive to the haze and mote systems).\nScreen-Space Path March: each jittered ray marches uniform strides toward its anchor, integrating Beer-Lambert transmittance and collecting depth-screened in-scattered scene light.\nExponential-Stride Path March: exponentially growing strides front-load the near-origin steps where most of the dust's optical depth lives, extending the reach within the same bounded budget.\nLong-Range Scatter Rays: a 2.5x reach with a quadratic (receiver-front-loaded) stride distribution and a reduced ray count, for broad long-range light transport through the dust volume.\nVolumetric Path Tracing: a bounded multiple-scattering ladder on top of the primary march (Russian-roulette scattering events driven by Scattering Albedo, each sampling a Henyey-Greenstein secondary direction and tracing a short depth-screened segment), so light bounces through the dust body instead of traveling one straight direction.\nHybrid Screen-Space + Volumetric: merges the screen-space march with the closed-form analytic single-scatter integral along the view ray (phase-shaped by the elements' average Anisotropy, weighted by Hybrid Weight), so the stable analytic base fills the sparse-ray noise while the screen-space evidence keeps the depth-screened detail.\nThe shared Ray Length, Camera Field of View, Temporal Jitter and Jitter Pattern apply to every implementation; Volumetric Path Tracing consumes Scattering Albedo and Hybrid consumes Hybrid Weight (both under Advanced below)."; > = 0;
uniform float EFX_Dust_RTRayLength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "Ray Length"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.05; ui_tooltip = "Shared ray march reach multiplier of the path-traced dust layer. Scales the rays' optical-depth integration reach (how much dust volume each ray absorbs through) and, with the Long-Range Scatter Rays implementation, the screen-space gather reach on top of the Gather Radius. Applies to the layer while 'Override Ray Tracing' is enabled; otherwise the framework global from 'EchelonFX | Framework' is inherited."; > = 1.0;
uniform float EFX_Dust_RTCameraFOV < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "Camera Field of View"; ui_min = 30.0; ui_max = 120.0; ui_step = 1.0; ui_tooltip = "Shared approximate vertical field of view of the game camera (aspect-corrected), used by the whole effect's view-space reconstruction: the element march's noise sample positions and the path-traced layer's rays both reconstruct through this one resolved FOV. Match the game's FoV for correct perspective. Applies while 'Override Ray Tracing' is enabled; otherwise the framework global is inherited."; > = 75.0;
uniform bool EFX_Dust_RTTemporalJitter < ui_category = "Ray Tracing"; ui_label = "Temporal Jitter"; ui_tooltip = "Shared stochastic decorrelation toggle of the path-traced layer. Off (the default): the ray pattern is frame-stable (a fixed dither, no shimmer). On: the pattern decorrelates every frame with a golden-ratio phase so a temporal accumulator downstream averages out the noise. Recommended only with temporal accumulation active. Applies while 'Override Ray Tracing' is enabled; otherwise the framework global is inherited."; > = false;
uniform int EFX_Dust_RTJitterPattern < ui_category = "Ray Tracing"; ui_label = "Jitter Pattern"; ui_type = "combo"; ui_items = "Interleaved Gradient\0Blue Noise\0"; ui_tooltip = "Shared per-pixel phase source of the path-traced layer's ray jitter. Interleaved Gradient (the default): a procedural hash with zero texture fetches. Blue Noise: the phase comes from the shared blue-noise dither tile, concentrating the residual sampling error at high spatial frequencies, where temporal accumulation averages it out fastest. Applies while 'Override Ray Tracing' is enabled; otherwise the framework global is inherited."; > = 0;
uniform int EFX_Dust_RTAdvancedHeader < ui_type = "radio"; ui_category = "Ray Tracing"; ui_label = " "; ui_text = "\nRay Tracing: Advanced"; ui_tooltip = "Section label, not a functional control. The settings below are the advanced parameters of the path-traced dust layer: the march tuning (Gather Radius, March Step Length, Occlusion Shell Thickness) and the implementation-specific scattering parameters (Scattering Albedo for Volumetric Path Tracing, Hybrid Weight for Hybrid Screen-Space + Volumetric). The shared ray parameters (Ray Length, Camera Field of View, Temporal Jitter, Jitter Pattern) sit directly under the Implementation selector above."; > = 0;
uniform float EFX_Dust_RTGatherRadius < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "Gather Radius"; ui_min = 4.0; ui_max = 64.0; ui_step = 1.0; ui_tooltip = "Screen-space radius of the path rays' anchor disk around each pixel, in pixels: how far from the pixel the rays' collected scene light may originate. Larger radii collect light from farther scene regions into the dust volume at the same ray budget (sparser anchoring); smaller radii concentrate the collection locally (denser, tighter glow)."; > = 24.0;
uniform float EFX_Dust_RTStepLength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "March Step Length"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.05; ui_tooltip = "Scales each march step's share of the ray's optical depth (the Beer-Lambert integration granularity): higher values make each step absorb more of the dust body (coarser, faster-converging extinction), lower values integrate finer extinction steps. 1.0 is neutral."; > = 1.0;
uniform float EFX_Dust_RTOcclusionBias < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "Occlusion Shell Thickness"; ui_min = 0.0; ui_max = 0.1; ui_step = 0.002; ui_tooltip = "Depth-shell thickness of the path rays' occlusion test, in normalized linearized depth: how far geometry may sit in front of the receiver before the ray's steps treat it as blocking their in-scatter collection. Thin shells keep the receiver's own coplanar surface from self-shadowing its light collection; thicker shells suppress more near-field contribution. 0 collapses the shell to the epsilon floor (the hardest test)."; > = 0.02;
uniform float EFX_Dust_RTScatteringAlbedo < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "Scattering Albedo"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Single-scattering albedo of the Volumetric Path Tracing implementation: the per-step probability that a ray scatters (a Henyey-Greenstein secondary direction is sampled and a short depth-screened secondary segment traced) instead of passing straight through. 0 disables the scattering ladder (the estimator collapses to the plain screen-space march). Higher values scatter more light through the dust body (softer, more ambient glow that wraps around geometry); 1.0 maximizes the multiple-scattering ladder. Applies only while the Volumetric Path Tracing implementation is selected; other implementations are unaffected."; > = 0.5;
uniform float EFX_Dust_RTHybridWeight < __UNIFORM_SLIDER_FLOAT1 ui_category = "Ray Tracing"; ui_label = "Hybrid Weight"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Merge weight of the Hybrid Screen-Space + Volumetric implementation: how much of the layer's radiance comes from the analytic volumetric term versus the screen-space march evidence. 0 keeps the pure screen-space march (identical to Screen-Space Path March at the same budget); 1.0 adds the full analytic contribution on top (the closed-form single-scatter integral along the view ray, phase-shaped by the elements' average Anisotropy, evidence-dimmed by the march's own occlusion), the most stable, noise-free read at sparse ray budgets. The 0.5 default balances both terms. Applies only while the Hybrid Screen-Space + Volumetric implementation is selected; other implementations are unaffected."; > = 0.5;

// ===========================================================================
// 5. Adaptive Sampling (the shared system group; governs the path-traced
//     dust layer's ray/step budgets - the policy applies to the path-traced
//     implementation selected in the Ray Tracing group, and the mote and
//     haze systems keep their own quality-ladder budgets).
//     The Override toggle follows the shared GI/AO contract.
// ===========================================================================
uniform bool EFX_Dust_OverrideAS < ui_category = "Adaptive Sampling"; ui_category_toggle = 1; ui_label = "Override Adaptive Sampling"; ui_tooltip = "When enabled, this effect uses its own Sampling Policy selection below instead of the global setting published by the 'EchelonFX | Framework' effect's Adaptive Sampling group.\nDisabled by default: the effect follows the framework's global Enable Adaptive Sampling master switch (Fixed Quality while that switch is off).\nPreset-stored per-effect values are kept and reapply the moment this is enabled. The policy scales the Ray Tracing path-march budget (ray and step counts of every path-traced implementation, including those selected in the Ray Tracing Implementation menu); the haze and mote marches keep their quality-ladder step count.";  ui_category_closed = 1;> = false;
uniform int EFX_Dust_SamplingPolicy < ui_category = "Adaptive Sampling"; ui_label = "Sampling Policy"; ui_type = "combo"; ui_items = "Fixed Quality\0Depth/Edge Adaptive\0Frame-Time Guard\0Hybrid Adaptive\0"; ui_tooltip = "Local sample-budget policy for the Ray Tracing path-march while 'Override Adaptive Sampling' is enabled: Fixed Quality (the quality ladder only), Depth/Edge Adaptive (weights the budget by the local dust opacity: a denser medium earns more rays), Frame-Time Guard (ReShade's last-frame time scales the budget) or Hybrid Adaptive (combines both). With the override off, the framework's global policy applies."; > = 0;
uniform float EFX_Dust_TargetFrameTimeMs < __UNIFORM_SLIDER_FLOAT1 ui_category = "Adaptive Sampling"; ui_label = "Target Frame Time (Ms)"; ui_min = 8.0; ui_max = 50.0; ui_step = 0.5; ui_tooltip = "Frame budget (milliseconds) at which the frame-time guard starts reducing the Ray Tracing path-march budgets; requires a non-fixed sampling policy (through the override, or the framework's policy selecting this effect)."; > = 16.7;
uniform float EFX_Dust_MinimumBudgetRatio < __UNIFORM_SLIDER_FLOAT1 ui_category = "Adaptive Sampling"; ui_label = "Minimum Sample Budget Ratio"; ui_min = 0.25; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Lower bound on the Ray Tracing path-march sample budget under frame-time pressure, as a ratio of the requested count (clamped to 0.25-1.0)."; > = 0.5;

// 6. Blending (centralized EchelonFX blending + standardized local override)
//    Override presence-scaling: when Override Blending Mode is enabled, the
//    blend mode and opacity are restricted to the areas where volumetric
//    dust is active (the dust presence factor). When the Override setting is
//    disabled, the global full-screen settings from EchelonFX_Framework.fx
//    apply (the dust presence factor is unused).
// ===========================================================================
uniform bool  EFX_Dust_OverrideBlend < ui_category = "Blending"; ui_category_toggle = 1; ui_label = "Override Blending Mode"; ui_tooltip = "When enabled, this effect uses its own Blend Mode and Opacity below instead of the global settings published by the 'EchelonFX | Framework' effect. The local blend and opacity are restricted to the areas where the dust is active (the dust presence).\nDisabled by default: the effect follows the framework globals, so the whole EchelonFX suite is tuned from one control point.\nPreset-stored per-effect values are kept and reapply the moment this is enabled.";  ui_category_closed = 1;> = false;
uniform int   EFX_Dust_Blend         < ui_category = "Blending"; ui_label = "Blend Mode"; ui_type = "combo"; ui_items = "Normal\0Add\0Screen\0Multiply\0Overlay\0Soft Light\0Hard Light\0Difference\0Lighten\0Darken\0Color Dodge\0Color Burn\0Exclusion\0Hue\0Saturation\0Color\0Luminosity\0Linear Burn\0Linear Dodge\0Vivid Light\0Linear Light\0Pin Light\0Hard Mix\0"; ui_tooltip = "Composite method for the dust layer. Normal composites the dust through the effect's own regional composition; the other entries are the classic per-channel and Photoshop-style artistic blends (restricted to the areas where dust is active while 'Override Blending Mode' is enabled)."; > = 0;
uniform float EFX_Dust_Opacity       < __UNIFORM_SLIDER_FLOAT1 ui_category = "Blending"; ui_label = "Opacity"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Final mix between the game image and the composited dust result."; > = 1.0;

uniform bool EFX_Dust_OverrideGrain <
    ui_category = "Film Grain";
    ui_category_toggle = 1;
    ui_label = "Override Film Grain";
    ui_tooltip = "When enabled, this effect applies its own film grain (the settings below) restricted to the areas or regions where this effect is active, layered on top of the framework's global full-screen grain pass. When disabled, no local grain is applied here and the frame inherits the framework's global Film Grain settings.";
 ui_category_closed = 1;> = false;
uniform int EFX_Dust_Grain <
    ui_category = "Film Grain";
    ui_label = "Implementation";
    ui_type = "combo";
    ui_items = "None\0Emulsion\0Digital Sensor\0Energy Conservative\0Rotated Perlin\0Gaussian Multiplicative\0Density Perlin\0Quantized Halide\0Simplex Gradient\0Correlated Grain\0";
    ui_tooltip = "LOCAL grain synthesis method, only active when Override Film Grain is enabled - the same synthesis methods the framework's Film Grain Implementation offers (Emulsion value-noise cells, Digital Sensor gaussians, Energy Conservative white noise, Rotated Perlin fields, Gaussian Multiplicative gain, Density Perlin, Quantized Halide, Simplex Gradient).";
> = 0;
uniform float EFX_Dust_GrainAmount < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Film Grain Amount"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "LOCAL override of the framework's Film Grain Amount - only active when Override Film Grain is enabled. Strength of the grain (0 bypasses before any noise evaluation)."; > = 0.0;
uniform float EFX_Dust_GrainSize < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Film Grain Size"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.05; ui_tooltip = "LOCAL override of the framework's Film Grain Size - only active when Override Film Grain is enabled. Grain cell size in pixels."; > = 1.0;
uniform float EFX_Dust_GrainAnchor < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Anchor"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "LOCAL override of the framework's Grain Anchor - only active when Override Film Grain is enabled. The luminance the grain response is centered on."; > = 0.18;
uniform float EFX_Dust_GrainShadowReach < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Shadow Reach"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "LOCAL override of the framework's Grain Shadow Reach - only active when Override Film Grain is enabled. How far below the anchor the grain response fades out."; > = 0.18;
uniform float EFX_Dust_GrainHighlightReach < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Highlight Reach"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "LOCAL override of the framework's Grain Highlight Reach - only active when Override Film Grain is enabled. How far above the anchor the grain response fades out."; > = 0.5;
uniform float EFX_Dust_GrainDecorrelation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Color Decorrelation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "LOCAL override of the framework's Grain Color Decorrelation - only active when Override Film Grain is enabled. Mix between monochrome grain and independent per-channel dye-layer grain."; > = 0.0;

// ===========================================================================
// 7. Depth Buffer (centralized EchelonFX depth system + local override)
//    Override presence-scaling: when Override Depth Buffer is enabled, the
//    depth range is restricted to the areas where volumetric dust is active
//    (the dust presence factor). When the Override setting is disabled, the
//    global full-screen settings from EchelonFX_Framework.fx apply.
// ===========================================================================
uniform bool  EFX_Dust_OverrideDepth  < ui_category = "Depth Buffer"; ui_category_toggle = 1; ui_label = "Override Depth Buffer"; ui_tooltip = "When enabled, this effect uses its own Depth Buffer settings below instead of the global settings published by the 'EchelonFX | Framework' effect. The local depth range is restricted to the areas where the dust is active (the dust presence).\nDisabled by default: the effect follows the framework globals, so the whole EchelonFX suite is tuned from one control point.\nPreset-stored per-effect values are kept and reapply the moment this is enabled.";  ui_category_closed = 1;> = false;
uniform int   EFX_Dust_DepthLayer     < ui_category = "Depth Buffer"; ui_label = "Depth Range"; ui_type = "combo"; ui_items = "Full Screen\0Foreground\0Midground\0Background\0Midground + Background\0Custom Range\0"; ui_tooltip = "Limits where the dust renders, in ReShade normalized linearized depth. Full Screen preserves full-frame behavior; the named presets gate the dust to one depth band of the scene; Custom Range uses the two sliders below."; > = 0;
uniform float EFX_Dust_DepthNear      < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Near Depth Layer"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip = "Near culling point for the Custom Range preset, in normalized linearized depth."; > = 0.0;
uniform float EFX_Dust_DepthFar       < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Far Depth Layer"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip = "Far culling point for the Custom Range preset, in normalized linearized depth."; > = 1.0;
uniform float EFX_Dust_DepthCull      < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Culling Softness"; ui_min = 0.0; ui_max = 0.25; ui_step = 0.005; ui_tooltip = "Width of the smooth transition at both culling points."; > = 0.02;

// ===========================================================================
// 8. Debanding & Dithering (centralized EchelonFX DD + local override)
//    Override presence-scaling: when Override Debanding & Dithering is
//    enabled, the debanding and dithering strengths are restricted to the
//    areas where volumetric dust is active (the dust presence factor). When
//    the Override setting is disabled, the global full-screen settings from
//    EchelonFX_Framework.fx apply.
// ===========================================================================
uniform bool  EFX_Dust_OverrideDD        < ui_category = "Debanding & Dithering"; ui_category_toggle = 1; ui_label = "Override Debanding & Dithering"; ui_tooltip = "When enabled, this effect applies its own Debanding & Dithering settings below to its composite output, restricted to the areas where the dust is active (the dust presence), instead of inheriting the global settings of the 'EchelonFX | Framework' effect.\nDisabled by default: the effect follows the framework globals, so the whole EchelonFX suite is tuned from one control point.\nPreset-stored per-effect values are kept and reapply the moment this is enabled.";  ui_category_closed = 1;> = false;
uniform int   EFX_Dust_DebandMode        < ui_category = "Debanding & Dithering"; ui_label = "Debanding System"; ui_type = "combo"; ui_items = "Off\0Standard\0Advanced\0"; ui_tooltip = "Per-effect counterpart of the framework's 'Debanding system' selector, applied to this effect's composite output only while 'Override Debanding & Dithering' is enabled. Off costs nothing; Standard runs one neighborhood pass at the resolved sampling quality; Advanced runs two passes, the second at a doubled radius."; > = 0;
uniform float EFX_Dust_DebandStrength    < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Debanding Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Per-effect counterpart of the framework's 'Debanding strength' slider. Applies only while 'Override Debanding & Dithering' is enabled."; > = 0.75;
uniform float EFX_Dust_DebandThreshold   < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Banding Detection Threshold"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.05; ui_tooltip = "Per-effect counterpart of the framework's 'Banding detection threshold' slider, in LSB units of the resolved output bit depth. Applies only while 'Override Debanding & Dithering' is enabled."; > = 1.0;
uniform int   EFX_Dust_DebandSampling    < ui_category = "Debanding & Dithering"; ui_label = "Sampling Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip = "Per-effect counterpart of the framework's 'Sampling quality' selector for the debanding neighborhood. Global follows the shared quality level of the 'EchelonFX | Framework' effect. Applies only while 'Override Debanding & Dithering' is enabled."; > = 4;
uniform int   EFX_Dust_DitherMode        < ui_category = "Debanding & Dithering"; ui_label = "Dithering System"; ui_type = "combo"; ui_items = "Off\0Ordered\0Blue Noise\0"; ui_tooltip = "Per-effect counterpart of the framework's 'Dithering system' selector, applied after debanding right before the quantizing output write. Applies only while 'Override Debanding & Dithering' is enabled."; > = 0;
uniform float EFX_Dust_DitherStrength    < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Dithering Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Per-effect counterpart of the framework's 'Dithering strength' slider: 1.0 is the classic full-scale dither (+/- 0.5 LSB of the resolved output bit depth). Applies only while 'Override Debanding & Dithering' is enabled."; > = 1.0;
uniform int   EFX_Dust_OutputBitDepth    < ui_category = "Debanding & Dithering"; ui_label = "Output Bit Depth"; ui_type = "combo"; ui_items = "Auto\06-bit\08-bit\010-bit\016-bit\0"; ui_tooltip = "Per-effect counterpart of the framework's 'Output bit depth' selector: Auto resolves through ReShade's runtime color-depth macros. Applies only while 'Override Debanding & Dithering' is enabled."; > = 0;

// ===========================================================================
// 9. Debug (centralized EchelonFX debug routing)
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
    ui_tooltip = "Diagnostic views. 0-5 are the shared debug views (Normal, Split Screen A/B against the framework-captured pristine frame, Raw Effect, Absolute Difference, Signed Contribution and the Depth Buffer layer view; views 3 and 4 fold in the blending, chromatic aberration and depth-range contributions). 6 shows the combined dust opacity (1 - hazeTransmittance * moteTransmittance, the dust amount mask). 7 shows the combined scattering radiance (the in-scattered radiance from both systems at full intensity). 8 shows the density field (the volumetric density noise sampled at the current cell, max of both systems). 9 shows the haze subsystem in isolation (its own opacity + radiance). 10 shows the mote subsystem in isolation (its own opacity + radiance). 11 shows the path-traced layer's in-scattered light (the collected radiance with its occlusion dimming; black while the layer is disabled). 12-14 are the Debanding & Dithering diagnostics. Debug views never modify settings or the non-debug rendering path.";
 ui_category_closed = 1;> = 0;

// ===========================================================================
// Hidden source uniforms
// ===========================================================================
// Per-effect runtime source uniforms (the suite-wide frame-sources contract:
// each effect declares its own hidden source uniforms - ReShade merges nothing;
// bufready_depth is silently dropped on ReShade 5.0+, so EFX_Dust_DepthAvailable is
// only the 4.x framework-off fallback - the live depth-presence verdict comes
// from the framework control texture).
uniform float EFX_Dust_Timer < source = "timer"; hidden = true; >;
uniform float EFX_Dust_FrameTime < source = "frametime"; hidden = true; >;
uniform int   EFX_Dust_FrameCount < source = "framecount"; hidden = true; >;
uniform bool  EFX_Dust_DepthAvailable < source = "bufready_depth"; hidden = true; >;
// ===========================================================================
// Dust mote sprite texture (the 4x4 sprite sheet for textured motes)
// ===========================================================================
texture EFX_Dust_MoteTex < source = "EchelonFX/EFX_DustMoteSet.png"; > { Width = 256; Height = 256; Format = RGBA8; };
sampler EFX_Dust_MoteSampler { Texture = EFX_Dust_MoteTex; MinFilter = Linear; MagFilter = Linear; AddressU = Clamp; AddressV = Clamp; };
// ===========================================================================
// Heritage constants (the retired over-engineering's shipped tuning values,
// folded so the streamlined control set keeps the tuned default look):
//   - MOTE_CONTRIBUTION_SCALE: the retired Mote Density Weight control's
//     shipped 0.5 operating point.
//   - GLINT_TINT / GLINT_TINT_AMOUNT: the retired glint Color Shift pair's
//     shipped warm-white tint at 0.3.
//   - MOTE_SHAPE_VARIATION: the retired Shape Variation control's shipped
//     0.2 per-mote width spread around the retired Width Ratio's shipped 1.0.
//   - MOTE_FIELD_ADVECTION_SCALE: the wind's advection of the mote cell
//     field (view-space units per unit of the resolved wind offset) - the
//     mote float and wind motion advects the particle field through this
//     gentle response.
// ===========================================================================
static const float  EFX_DUST_MOTE_CONTRIBUTION_SCALE   = 0.5;
static const float3 EFX_DUST_GLINT_TINT                = float3(1.0, 0.95, 0.85);
static const float  EFX_DUST_GLINT_TINT_AMOUNT         = 0.3;
static const float  EFX_DUST_MOTE_SHAPE_VARIATION      = 0.2;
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
//
// The density is bounded below by the Dark Floor so the haze never fully
// disappears in dark scenes. The former depth-driven blur pair (Blur
// Strength / Blur Depth Falloff) was retired with the overhaul: the
// atmospheric-perspective fade already carries the depth response, and the
// depth-blur's shipped 0.3/0.5 operating point softened the far field only
// marginally.
// ===========================================================================
float EFX_Dust_HazeDensity(float3 pos, float stepDepth, float marchDistance,
                           float brightGate, float lightResponse,
                           float sceneLumaAdapt, float atmosphericPerspective,
                           float3 windOffset,
                           out float densityDebug)
{
    float3 p = pos * EFX_Dust_Haze_NoiseScale + windOffset;
    float n = EFX_VCore_FBM(p);
    float cluster = smoothstep(0.4, 0.8, n) * EFX_Dust_Haze_ClusterStrength;
    float density = n * EFX_Dust_Haze_NoiseStrength + cluster;
    density *= 1.0 + brightGate * lightResponse;

    // Scene luminance adaptation: dark scenes have less visible haze.
    density *= sceneLumaAdapt;

    // Atmospheric perspective: per-step depth fade — near dust is denser,
    // far dust is sparser. The fade is normalized against the march distance.
    float depthFade = EFX_VCore_AtmosphericFade(stepDepth, marchDistance, atmosphericPerspective);
    density *= depthFade;

    // Dark floor: minimum contribution so the haze never fully disappears.
    density = max(density, EFX_Dust_Haze_DarkFloor);
    densityDebug = saturate(density);
    return max(density, 0.0);
}

// ===========================================================================
// Element: Mote Density (particle size + particle count)
//
// The dust mote density at a view-space position. The mote is rendered as
// a smooth radial falloff (or the sprite texture when enabled) at a hash-
// based cell position. The density is gated by:
//   - the Mote Count response: the per-cell acceptance threshold is
//     modulated by the scene brightness (brighter scene areas get a lower
//     threshold -> more motes). The threshold is also gated by the scene
//     luminance adaptation.
//   - the Mote Size response: the per-mote size is modulated by the
//     atmospheric perspective (motes shrink with depth), the per-mote
//     cell hash (the heritage shape variation) and the scene brightness
//     (brighter scene areas get larger motes, simulating the glint bloom).
//   - the Mote Lifecycle (spawn/hold/fade envelope over the cell's
//     deterministic lifetime).
//   - the Mote 3D Wander (per-cell decorrelated drift around the anchor).
//
// The retired Width Ratio / Shape Variation controls' shipped operating
// point (1.0 with a +-0.1 spread) is folded into the heritage shape
// constant, so the per-mote silhouette variety is unchanged.
//
// Returns the mote density in [0,1] and the sprite texture UV (when the
// mote is accepted) through moteTexUV. The moteTexUV is zero when the
// mote is rejected.
// ===========================================================================
float EFX_Dust_MoteDensity(float3 pos, float moteSize,
                           float brightGate, float sceneLumaAdapt,
                           float timeSeconds,
                           out float2 moteTexUV,
                           out float moteDebug)
{
    moteTexUV = 0.0;
    moteDebug = 0.0;
    float3 p = pos;
    float3 cell = floor(p / moteSize);
    float3 localPos = frac(p / moteSize);
    float3 cellHash = EFX_VCore_Hash33(cell * 17.0);

    // Mote Count response: the per-cell acceptance threshold is modulated
    // by the scene brightness (brighter -> lower threshold -> more motes),
    // the scene luminance adaptation (dark scenes -> higher threshold ->
    // fewer motes) and the cell hash (per-cell randomness so the mote
    // distribution is organic, not a uniform grid).
    float effectiveThreshold = saturate(EFX_Dust_Mote_Threshold);
    effectiveThreshold = lerp(effectiveThreshold, effectiveThreshold * 0.5, brightGate);
    effectiveThreshold *= lerp(1.5, 0.5, saturate(sceneLumaAdapt));
    [flatten] if (cellHash.x < effectiveThreshold)
        return 0.0;

    // Mote Lifecycle: the production mote spawn/drift/fade technique. Each
    // mote cell carries a deterministic spawn time derived from its hash
    // (cellHash.z), and the mote's age within its lifetime determines a
    // fade-in / hold / fade-out envelope. The lifecycle is decorrelated per
    // cell so individual motes fade in and out independently.
    float lifecycleOpacity = 1.0;
    [flatten] if (EFX_Dust_Mote_LifecycleEnable)
    {
        lifecycleOpacity = EFX_VCore_MoteLifecycleOpacity(cellHash.z, timeSeconds,
                                                          EFX_Dust_Mote_Lifetime,
                                                          EFX_Dust_Mote_SpawnRate,
                                                          EFX_Dust_Mote_FadeDuration);
        [flatten] if (lifecycleOpacity <= 0.0)
            return 0.0;
    }

    // Mote 3D Wander: each mote drifts around its cell anchor in view space
    // with a per-cell decorrelated phase, so motes occupy real space instead
    // of sliding on the hash lattice. The lateral (x/y) wander shifts the
    // mote across its cell; the depth (z) wander modulates the mote's
    // apparent size, reading as motes drifting toward and away from the
    // camera. The cell assignment itself is untouched, so motes never pop
    // between cells.
    float3 moteCenter = cellHash;
    float wanderAmp = max(EFX_Dust_Mote_Wander, 0.0) * moteSize * 0.5;
    float wanderZ = 0.0;
    if (wanderAmp > 0.0)
    {
        const float wt = timeSeconds * max(EFX_Dust_Mote_WanderSpeed, 0.0);
        const float3 phase = cellHash * 6.2831853;
        float3 wander = wanderAmp * float3(
            sin(wt * 0.9 + phase.x) * cos(wt * 0.23 + phase.y),
            sin(wt * 0.7 + phase.y) * cos(wt * 0.31 + phase.z),
            sin(wt * 0.5 + phase.z) * cos(wt * 0.17 + phase.x));
        moteCenter += wander.xy / max(moteSize, EFX_EPSILON);
        wanderZ = wander.z;
    }
    float3 delta = localPos - moteCenter;
    // Shape: the heritage per-mote width spread (the retired Width Ratio /
    // Shape Variation pair's shipped 1.0 +-(0.2 * 0.5) operating point).
    float effectiveWidthRatio = 1.0 + (cellHash.x - 0.5) * EFX_DUST_MOTE_SHAPE_VARIATION;
    effectiveWidthRatio = max(effectiveWidthRatio, 0.001);
    float2 shapedDelta = float2(delta.x / effectiveWidthRatio, delta.y);
    float dist = length(shapedDelta);

    // Mote Size response: the per-mote radius is modulated by the per-cell
    // hash (random variation) and the scene brightness (brighter scene
    // areas get larger motes, simulating the glint bloom on illuminated
    // particles).
    float moteRadius = saturate(EFX_Dust_Mote_RadiusMin) + cellHash.y * saturate(EFX_Dust_Mote_RadiusVar);
    moteRadius *= lerp(1.0, 1.5, brightGate);
    // The wander's depth (z) component breathes the mote's apparent radius,
    // so the 3D wander reads as motes drifting toward and away from the
    // camera rather than pure lateral motion.
    moteRadius *= 1.0 + 0.35 * wanderZ / max(moteSize, EFX_EPSILON);

    [flatten] if (dist > moteRadius)
        return 0.0;
    float falloff = 1.0 - dist / max(moteRadius, EFX_EPSILON);
    float density = falloff * falloff;
    // Apply the lifecycle opacity to the mote density so the mote fades
    // in and out over its lifetime.
    density *= lifecycleOpacity;
    float spriteIndex = floor(cellHash.z * 16.0);
    float spriteRow = floor(spriteIndex * 0.25);
    float spriteCol = spriteIndex - spriteRow * 4.0;
    float2 localUV = (shapedDelta / max(moteRadius, EFX_EPSILON)) * 0.5 + 0.5;
    moteTexUV = (localUV / 4.0) + float2(spriteCol, spriteRow) / 4.0;
    moteDebug = saturate(density);
    return max(density, 0.0);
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
// ===========================================================================
float4 EFX_Dust_Pixel(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    float4 src = EFX_SampleColor(uv);

    float4 EFX_FW0 = EFX_Kernel_Texel(0);
    float4 EFX_FW1 = EFX_Kernel_Texel(1);
    float4 EFX_FW2 = EFX_Kernel_Texel(2);
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_Dust_FrameCount);

    const EFX_DepthState depthState = EFX_Kernel_DepthState(
        EFX_Dust_OverrideDepth, EFX_Dust_DepthLayer, EFX_Dust_DepthNear, EFX_Dust_DepthFar,
        EFX_Dust_DepthCull, EFX_Dust_DepthAvailable, EFX_FWActive, EFX_FW0, EFX_FW1);
    const int   blendMode = EFX_Kernel_PickI(EFX_Dust_OverrideBlend, EFX_Dust_Blend,   EFX_FWActive, (int)EFX_FW2.x, EFX_KERNEL_BLEND_MODE);
    const float opacity   = EFX_Kernel_PickF(EFX_Dust_OverrideBlend, EFX_Dust_Opacity, EFX_FWActive,      EFX_FW2.y, EFX_KERNEL_OPACITY);
    const int   quality   = EFX_Kernel_Quality(EFX_Dust_Quality, EFX_FWActive, (int)EFX_FW2.z, EFX_KERNEL_QUALITY);
    const int   debugMode = EFX_Kernel_Debug(EFX_Dust_Debug, EFX_FWActive, (int)EFX_FW2.a);

    float4 EFX_FW4 = EFX_Kernel_Texel(4);
    float4 EFX_FW5 = EFX_Kernel_Texel(5);
    // Lazy grain texels: provably dead in BOTH override states - with
    // Override Film Grain ON, EFX_Kernel_GrainState resolves every field
    // from the local sliders (EFX_Kernel_PickI/PickF with useLocal=true
    // never reads the texel arguments); with the override OFF,
    // EFX_Kernel_FilmGrainDelta returns the zero delta before reading the
    // state (and the state is this effect's only consumer of the texels), so
    // the fetched values never reach the output either way. Passing zeros
    // unconditionally is bit-identical - the former form here was inverted
    // against its own comment (it fetched while the override was ON, the one
    // state that provably never reads them, and skipped them while OFF).
    float4 EFX_FW10 = 0.0.xxxx;
    float4 EFX_FW11 = 0.0.xxxx;
    const EFX_GrainState grainState = EFX_Kernel_GrainState(EFX_Dust_OverrideGrain, EFX_Dust_Grain, EFX_Dust_GrainAmount, EFX_Dust_GrainSize,
                                                            EFX_Dust_GrainAnchor, EFX_Dust_GrainShadowReach, EFX_Dust_GrainHighlightReach,
                                                            EFX_Dust_GrainDecorrelation, EFX_FWActive, EFX_FW10, EFX_FW11);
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
    float4 EFX_FW7RT = EFX_Kernel_Texel(7);
    float4 EFX_FW8RT = EFX_Kernel_Texel(8);
    const EFX_RTGlobalState rtState = EFX_Kernel_RTState(EFX_Dust_OverrideRT, EFX_FWActive, EFX_FW7RT, EFX_FW8RT,
                                                         EFX_Dust_RTRayLength,
                                                         EFX_Dust_RTCameraFOV, EFX_Dust_RTTemporalJitter, EFX_Dust_RTJitterPattern);
    // Adaptive Sampling resolution (the shared override contract): texel
    // 6.y carries the framework's global Adaptive Sampling master switch,
    // texel 6.z the global policy. Without the local override a framework
    // switch that is off resolves the policy to Fixed Quality (0); with the
    // override the local combo index maps onto the shared policy codes.
    // The policy scales the Ray Tracing path-march budget.
    float4 EFX_FW6AS = EFX_Kernel_Texel(6);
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

    if (!depthState.usable)
    {
        // The dust effect-specific diagnostic views (6-11) bypass the
        // composite entirely and return their zero diagnostic signal
        // directly: the dust can't run without depth, so the Dust Opacity /
        // Scattering Radiance / Density Field / Haze Subsystem / Mote
        // Subsystem / Path-Traced Light diagnostics are the truthful zero
        // readout.
        if (debugMode >= 6 && debugMode <= 11)
            return float4(0.0.xxx, 1.0);
        return EFX_DebugOutput(src, src, src, debugMode, float3(1.0, 0.0, 1.0), uv, EFX_FWActive,
                               depthState.layer, depthState.nearBound, depthState.farBound,
                               depthState.cull, depthState.usable);
    }

    // -------------------------------------------------------------------------
    // Element deployment: the Implementation selector deploys the haze and
    // mote elements individually or together (the single-pass composite).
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

    const float hazeStrength = enableHaze ? saturate(EFX_Dust_Haze_Strength) : 0.0;
    const float moteStrength = enableMote ? saturate(EFX_Dust_Mote_Strength) : 0.0;

    // Per-element base densities with each system's own Humidity floor. The
    // floor is part of the element's density by contract (the Density tooltip
    // documents the combination): an element with Density 0 still carries its
    // Humidity floor, so zeroing Density alone does not bypass that element -
    // zero both Density and Humidity for the true neutral.
    float hazeDensity = max(EFX_Dust_Haze_Density + saturate(EFX_Dust_Haze_Humidity) * 0.10, 0.0);
    float moteDensity = max(EFX_Dust_Mote_Density + saturate(EFX_Dust_Mote_Humidity) * 0.10, 0.0);

    // Early-Bypass: when neither (haze strength > 0 AND haze density > 0)
    // nor (mote strength > 0 AND mote density > 0), the dust composite is
    // exactly the source. The branch skips the depth fetch, the motion-
    // vector sample, both wind evaluations, the entire march, the
    // per-element scattering sums and the composite-masked path's
    // presence/region rescaling (bit-identical fast path; debug 6-11 keep
    // their zero diagnostic signal).
    const bool anyActive = (hazeStrength > 0.0 && hazeDensity > 0.0) ||
                           (moteStrength > 0.0 && moteDensity > 0.0);
    if (!anyActive)
    {
        if (debugMode >= 6 && debugMode <= 11)
            return float4(0.0.xxx, 1.0);
        float4 finalOff = EFX_CompositeMasked(src, src, blendMode, opacity, 0.0, 0.0.xxx);
        // The override-OFF contract: the framework's own full-screen
        // DebandDither pass has already applied the shared global systems
        // across the entire frame exactly once (before any EchelonFX effect
        // runs), so this neutral path passes through untouched and only the
        // shared DD diagnostic previews remain.
        if (debugMode >= 12 && debugMode <= 14)
            finalOff = EFX_Kernel_DebandDither(finalOff, uv, pos.xy, ddState, debugMode, 12);
        return EFX_DebugOutput(src, src, finalOff, debugMode, 0.0.xxx, uv, EFX_FWActive,
                               depthState.layer, depthState.nearBound, depthState.farBound,
                               depthState.cull, depthState.usable);
    }

    const float dustDepth = EFX_SampleDepth(uv);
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
    const float hazeMaxDistance = (enableHaze && hazeStrength > 0.0) ? max(EFX_Dust_Haze_MaxDistance, 0.01) : 0.0;
    const float moteMaxDistance = (enableMote && moteStrength > 0.0) ? max(EFX_Dust_Mote_MaxDistance, 0.01) : 0.0;
    const float maxDistance = max(hazeMaxDistance, moteMaxDistance);
    const float marchDistance = min(saturate(dustDepth) * maxDistance, maxDistance);

    // Positioning Space resolution (the centralized EFX_Spatial_ contract,
    // Core/EchelonFX_RayTracing.fxh): one tangent pair for every consumer
    // (the element march's haze and mote sample positions AND the path-
    // traced layer's rays all reconstruct through the same aspect-corrected
    // pair). The Camera Field of View resolves through the shared Ray
    // Tracing contract (the Ray Tracing group's override while 'Override
    // Ray Tracing' is on, the framework global otherwise, the local RT FOV
    // default when the framework is inactive) - the former dedicated
    // element-march FOV control was superseded by this shared resolution
    // (one camera, one FOV per effect).
    float tanV, tanH;
    EFX_RT_TangentPair(rtState.cameraFov, tanV, tanH);
    const int positionSpace = (EFX_Dust_PositionSpace >= 0 && EFX_Dust_PositionSpace <= 2) ? EFX_Dust_PositionSpace : 0;

    const float timeSeconds = EFX_Dust_Timer * 0.001;
    const float atmosphericPerspective = saturate(EFX_Dust_AtmosphericPerspective);

    // World Space (Motion-Anchored) motion input: sample the framework's
    // published motion vector at this pixel ONLY while the centralized
    // Positioning Space selection is World Space - View Space (the default)
    // and Screen Space need no motion data, so their fetch is skipped
    // entirely (the old grounding sampled it in every mode). The trust
    // verdict composes the canonical motion contract's explicit validity
    // flag with the frame-tag/epoch publication freshness (the temporally
    // stable check: the frame tag alone re-matches every 2047 frames, the
    // epoch term invalidates a publication left behind when the provider
    // stopped). When either check fails, the compensation collapses to zero
    // (the safe degradation - pure view-space behavior, never corruption);
    // the per-element Camera Movement Response scaling rides inside
    // EFX_Spatial_WorldOffset below.
    float4 motionSample = 0.0;
    bool motionValid = false;
    float2 motionUV = 0.0;
    [flatten] if (positionSpace == 1)
    {
        motionSample = EFX_Motion_Sample(uv);
        motionValid = EFX_Motion_IsValid(motionSample)
                      && EFX_Motion_Published(EFX_Dust_FrameCount);
        motionUV = motionValid ? motionSample.rg : 0.0;
    }

    // Per-element depth-anchored wind evaluations (each system's own chain).
    // The wind phase is anchored to the scene depth so the motion does NOT
    // shift with the camera. The ComputeWind helper modulates the passed
    // density by its motion/gust factors; seeding it with the element's base
    // density exposes the multiplicative factor directly. An inactive
    // element skips its wind evaluation entirely (its density stays at the
    // base value the march never consumes).
    float3 hazeWindOffset = 0.0.xxx;
    float3 moteWindOffset = 0.0.xxx;
    [flatten] if (hazeStrength > 0.0 && hazeDensity > 0.0)
    {
        EFX_VCore_ComputeWind(EFX_Dust_Haze_WindEnable, EFX_Dust_Haze_WindBehavior,
                              EFX_Dust_Haze_WindSpeed, EFX_Dust_Haze_WindStrength,
                              EFX_Dust_Haze_WindTurbulence, EFX_Dust_Haze_WindGusts,
                              dustDepth, timeSeconds,
                              hazeDensity, hazeWindOffset);
    }
    [flatten] if (moteStrength > 0.0 && moteDensity > 0.0)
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
    const float3 dustPresetChroma = (EFX_Dust_Haze_ColorPreset == EFX_PRESET_CHROMA
                                  || EFX_Dust_Mote_ColorPreset == EFX_PRESET_CHROMA)
        ? EFX_VCore_LocalChroma(src.rgb) : 1.0.xxx;
    const float3 dustEnvChroma = (EFX_Dust_Haze_ColorAdaptation > 0.0
                               || EFX_Dust_Mote_ColorAdaptation > 0.0)
        ? EFX_VCore_DominantChroma(uv, src.rgb) : 1.0.xxx;
    float3 hazeColor = EFX_ResolveColorPreset(EFX_Dust_Haze_ColorPreset, float3(0.78, 0.72, 0.60),
                                              EFX_Dust_Haze_CustomColor, src.rgb, dustPresetChroma);
    EFX_VCore_ApplyColorPostProcess(hazeColor, uv, src.rgb, lumaC.xxx,
                                    EFX_Dust_Haze_Saturation,
                                    EFX_Dust_Haze_ColorScattering,
                                    EFX_Dust_Haze_AmbientColorResponse,
                                    EFX_Dust_Haze_ColorAdaptation, dustEnvChroma,
                                    EFX_Dust_Haze_AtmosphericTint, dustDepth);
    float3 moteColor = EFX_ResolveColorPreset(EFX_Dust_Mote_ColorPreset, float3(0.78, 0.72, 0.60),
                                              EFX_Dust_Mote_CustomColor, src.rgb, dustPresetChroma);
    EFX_VCore_ApplyColorPostProcess(moteColor, uv, src.rgb, lumaC.xxx,
                                    EFX_Dust_Mote_Saturation,
                                    EFX_Dust_Mote_ColorScattering,
                                    EFX_Dust_Mote_AmbientColorResponse,
                                    EFX_Dust_Mote_ColorAdaptation, dustEnvChroma,
                                    EFX_Dust_Mote_AtmosphericTint, dustDepth);

    // Per-element scattering/extinction coefficients and visibility
    // multipliers.
    const float hazeExtinctionCoef = max(EFX_Dust_Haze_Extinction, 0.0);
    const float hazeScatteringCoef = max(EFX_Dust_Haze_Scattering, 0.0);
    const float hazeVisibility     = max(EFX_Dust_Haze_Visibility, 0.0);
    const float moteExtinctionCoef = max(EFX_Dust_Mote_Extinction, 0.0);
    const float moteScatteringCoef = max(EFX_Dust_Mote_Scattering, 0.0);
    const float moteVisibility     = max(EFX_Dust_Mote_Visibility, 0.0);

    // Quality-scaled march step count.
    int requestedSteps = (quality == 0) ? 8 : (quality == 1 ? 12 : (quality == 2 ? 16 : 20));
    int stepCount = requestedSteps;

    // No temporal jitter (single-pass estimate + composite): the march samples
    // the midpoint of each stride, so no per-step jitter term exists (the
    // former dead `jitter * 0.7` vestige of a removed jitter path is gone).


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
    float hazeDensityDebug = 0.0;
    float moteDensityDebug = 0.0;

    // Per-element lighting gates (each system's own response chain routed
    // through the shared core lighting subsystem): the brightness gate
    // concentrates each element around bright scene areas, the light
    // response scales how strongly each element answers, and the HG phase
    // modulates the response (scaled by 0.25 so the phase modulates rather
    // than dominates). Evaluated only for the active elements.
    float hazeBrightGate = 0.0;
    float hazeLightResponseVal = 0.0;
    float moteBrightGate = 0.0;
    float moteLightResponseVal = 0.0;
    [flatten] if (hazeStrength > 0.0)
    {
        hazeBrightGate = EFX_VCore_ContrastResponse(EFX_VCore_BrightnessGate(toneMappedLuma, EFX_Dust_Haze_BrightnessThreshold), EFX_Dust_Haze_LightingContrast);
        hazeLightResponseVal = EFX_VCore_HGLightResponse(lumaC,
            EFX_VCore_LightResponse(toneMappedLuma, EFX_Dust_Haze_BrightnessThreshold, EFX_Dust_Haze_LightResponse, EFX_Dust_Haze_LightingContrast),
            EFX_Dust_Haze_Anisotropy);
    }
    [flatten] if (moteStrength > 0.0)
    {
        moteBrightGate = EFX_VCore_ContrastResponse(EFX_VCore_BrightnessGate(toneMappedLuma, EFX_Dust_Mote_BrightnessThreshold), EFX_Dust_Mote_LightingContrast);
        moteLightResponseVal = EFX_VCore_HGLightResponse(lumaC,
            EFX_VCore_LightResponse(toneMappedLuma, EFX_Dust_Mote_BrightnessThreshold, EFX_Dust_Mote_LightResponse, EFX_Dust_Mote_LightingContrast),
            EFX_Dust_Mote_Anisotropy);
    }

    // The mote wind's cell-field advection (the wind offset + the floating
    // drift advect the mote hash lattice through the heritage scale, so the
    // wind and float controls genuinely move the particles through space).
    const float3 moteAdvect = moteWindOffset * EFX_DUST_MOTE_FIELD_ADVECTION_SCALE;

    // Loop-invariant hoists (the Fog march's documented hoisting discipline):
    // the per-step length, the glint chain (a function of the pixel's own
    // luminance and uniforms only) and the mote emission floor are resolved
    // once before the march instead of on every accepted step.
    const float stepLen = marchDistance / float(stepCount);
    // The radiance sums are Riemann sums over the march: each step's
    // in-scattered light carries its step length. The former unweighted sum
    // scaled the haze and mote glow with the step count (Ultra's 20 steps read
    // 2.5x brighter than Performance's 8 for identical dust); the weight
    // normalizes to the 12-step reference so Balanced (the default) is
    // unchanged and every tier reads identically.
    const float radianceStepWeight = 12.0 / float(stepCount);
    const float moteGlint = smoothstep(EFX_Dust_Mote_GlintThreshold, EFX_Dust_Mote_GlintThreshold + 0.25, lumaC);
    const float glintBoost = 1.0 + moteGlint * EFX_Dust_Mote_GlintStrength;
    // The heritage glint tint (the retired Color Shift pair's
    // shipped warm-white operating point): glinting motes warm
    // toward the tint in proportion to the glint.
    const float3 moteGlintColor = lerp(1.0.xxx, EFX_DUST_GLINT_TINT, moteGlint * EFX_DUST_GLINT_TINT_AMOUNT);
    const float moteLightEmission = max(EFX_Dust_Mote_LightEmission, 0.0);

    // Per-pixel march jitter (the classic volumetric anti-banding form): the
    // step position slides by a per-pixel random fraction of one step, so the
    // regular sampling grid cannot print banding in smooth haze at the low
    // step counts. E[(i + U)] over U ~ [0,1) is (i + 0.5) - the midpoint the
    // unjittered form used - so the Riemann sums stay unbiased and the
    // transmittance accumulation is unchanged (the step LENGTH is uniform
    // regardless of where inside the step the sample sits).
    const float marchJitter = EFX_Deband_Hash12(floor(uv / ReShade::PixelSize));
    [loop] for (int i = 0; i < stepCount; ++i)
    {
        float stepT = ((float)i + marchJitter) / float(stepCount);
        float stepDepth = stepT * marchDistance;
        // Positioning Space (the centralized EFX_Spatial_ contract): the
        // per-element noise sample positions resolve through the shared
        // EFX_Spatial_MarchPosition component. The depth stays at
        // stepDepth for the depth-based fade in every space (the
        // positioning affects WHERE the noise field is sampled, not how
        // the depth-based responses read the ray).
        float3 hazeWorldOffset = 0.0.xxx;
        float3 moteWorldOffset = 0.0.xxx;
        // Uniform-coherent guard (the resolved Positioning Space is a
        // per-draw constant): a real branch skips the World Space
        // compensation pair entirely in View Space (the default) and
        // Screen Space instead of predicating the two
        // EFX_Spatial_WorldOffset calls on every iteration.
        if (positionSpace == 1)
        {
            // World Space (Motion-Anchored): compensate the noise sample
            // positions for camera motion so the dust pattern appears
            // world-anchored, each element scaled by its Camera Movement
            // Response (the centralized EFX_Spatial_WorldOffset carries
            // the sub-pixel ease-in and the far-field damping).
            hazeWorldOffset = EFX_Spatial_WorldOffset(motionUV, motionValid,
                                                      stepDepth, tanV, tanH,
                                                      EFX_Dust_Haze_CameraResponse);
            moteWorldOffset = EFX_Spatial_WorldOffset(motionUV, motionValid,
                                                      stepDepth, tanV, tanH,
                                                      EFX_Dust_Mote_CameraResponse);
        }
        float3 hazePos = EFX_Spatial_MarchPosition(positionSpace, uv, stepDepth,
                                                   marchDistance, hazeWorldOffset,
                                                   tanV, tanH);
        // Uniform-coherent dedup (the resolved Positioning Space is a
        // per-draw constant): the shared EFX_Spatial_MarchPosition reads its
        // worldOffset argument ONLY in World Space (space 1) - in View Space
        // (the default) and Screen Space both elements' offsets are provably
        // zero and both calls return the identical reconstruction, so the
        // mote position reuses the haze position there instead of repeating
        // the full view-space reconstruction per march step (8-20 steps per
        // pixel, every frame the effect is on; bit-identical everywhere).
        float3 motePos = (positionSpace == 1)
            ? EFX_Spatial_MarchPosition(positionSpace, uv, stepDepth,
                                        marchDistance, moteWorldOffset,
                                        tanV, tanH) + moteAdvect
            : hazePos + moteAdvect;

        float hazeD = 0.0;
        float moteD = 0.0;
        float2 moteTexUV = 0.0;
        float stepHazeDebug = 0.0;
        float stepMoteDebug = 0.0;

        // Uniform-coherent guard: the element strength/density pair is
        // resolved from per-draw uniforms, so a disabled haze element skips
        // its density-field evaluation instead of predicating it.
        if (hazeStrength > 0.0 && hazeDensity > 0.0)
        {
            hazeD = EFX_Dust_HazeDensity(hazePos, stepDepth, marchDistance,
                hazeBrightGate, hazeLightResponseVal, sceneLumaAdapt, atmosphericPerspective,
                hazeWindOffset,
                stepHazeDebug);
            hazeDensityDebug = max(hazeDensityDebug, stepHazeDebug);
        }

        // Uniform-coherent guard (the haze form above): a disabled mote
        // element skips its density-field evaluation entirely.
        if (moteStrength > 0.0 && moteDensity > 0.0)
        {
            // Mote size scales with depth — larger near, smaller far
            // (the Near/Far Depth Size pair above).
            float depthRatio = EFX_VCore_DepthRatio(stepDepth, marchDistance);
            float moteSizeFade = lerp(EFX_Dust_Mote_NearSize, EFX_Dust_Mote_FarSize, saturate(depthRatio * atmosphericPerspective));
            float effectiveMoteSize = max(EFX_Dust_Mote_Size, 0.1) * moteSizeFade;
            moteD = EFX_Dust_MoteDensity(motePos, effectiveMoteSize,
                moteBrightGate, sceneLumaAdapt,
                timeSeconds,
                moteTexUV, stepMoteDebug);
            // Scene luminance adaptation for motes.
            moteD *= sceneLumaAdapt;
            moteDensityDebug = max(moteDensityDebug, stepMoteDebug);
        }

        // Track the density field for the Debug view (the volumetric
        // density noise sampled at the current cell). The max-of-elements
        // form keeps the diagnostic non-zero whenever either element
        // contributes at this step.
        densityFieldDebug = max(densityFieldDebug, max(hazeD, moteD));

        // Per-element contributions (density * element density * element
        // strength; the mote element additionally carries the heritage
        // contribution scale of the retired Density Weight control).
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
            // The radiance accumulates the UNTINTED in-scatter response (the
            // medium's scattering coefficient and light response only). The
            // palette tint is applied exactly ONCE, at the composite
            // (hazeColor * hazeScatter below) - the former form multiplied
            // the palette into the accumulation AND the composite, squaring
            // it (0.78^2 = 0.61 on the shipped Natural preset: the glow read
            // ~39% darker and over-saturated than the modeled radiance), and
            // the Scattering Radiance debug view (7), documented to show the
            // combined radiance BEFORE tint, actually showed the pre-tinted
            // field. The same single-tint contract applies to the mote.
            hazeRadiance += hazeMidT * (hazeLightResponseVal * hazeScatteringCoef) * hazeContribution * radianceStepWeight;
            hazeTransmittance *= hazeStepT;
        }

        [flatten] if (moteContribution > 0.0)
        {
            // The glint chain (moteGlint/glintBoost/moteGlintColor) is hoisted
            // above the march (loop-invariant: it depends only on the pixel's
            // luminance and uniforms).
            float3 moteLightColor = moteGlintColor;
            // Uniform-coherent guard (the default-off toggle): the sprite
            // fetch is skipped entirely while the procedural radial falloff
            // is selected.
            if (EFX_Dust_Mote_UseSpriteTexture)
            {
                float4 moteTex = tex2Dlod(EFX_Dust_MoteSampler, float4(moteTexUV, 0.0, 0.0));
                moteLightColor *= moteTex.rgb;
            }
            // Mote light emission control (hoisted above the march).
            float moteSigma = moteContribution * moteExtinctionCoef;
            float moteStepT = EFX_VCore_StepTransmittance(moteSigma, stepLen);
            float moteMidT = EFX_VCore_MidTransmittance(moteTransmittance, moteStepT);
            // The mote's radiance accumulates the sprite/glint emission shape
            // WITHOUT the palette (the palette tint is applied exactly once
            // at the composite, moteColor * moteScatter - see the haze note
            // above; the former form carried moteColor through
            // moteGlintColor here AND multiplied moteColor again below,
            // squaring the palette). The glint tint now lerps from white (the
            // glint is a warm MODULATION on the mote's own palette, not a
            // second copy of it).
            moteRadiance += moteMidT * (moteLightColor * (moteLightResponseVal * moteScatteringCoef * glintBoost)) * moteContribution * moteLightEmission * radianceStepWeight;
            moteTransmittance *= moteStepT;
        }
    }

    // -------------------------------------------------------------------------
    // Ray Tracing layer: the screen-space path-traced dust light. ADDITIVE
    // to the haze and mote elements (the reference PT-fog methodology:
    // jittered depth-screened rays collect the in-scattered scene light and
    // absorb it through the Beer-Lambert dust body). The estimator family
    // lives in Core/EchelonFX_RayTracing.fxh; its ray/step budget scales
    // through the Adaptive Sampling group.
    // -------------------------------------------------------------------------
    // Combined dust amount (hoisted ahead of the Ray Tracing block: the PT
    // activity gate and the adaptive complexity probe below consume it - the
    // product of the two transmittances gives the screen-darkening factor
    // without one element occluding the other's in-scattered radiance, the
    // no-interference contract).
    const float dustAmount = saturate(1.0 - hazeTransmittance * moteTransmittance);

    float3 ptDustLight = 0.0.xxx;
    float ptDustOcclusion = 0.0;
    // Activity gate: the collected light joins the composite only through
    // saturate(dustAmount * 2.0), so at dustAmount 0 (both transmittances
    // survived at 1.0 - the empty-medium fast path) the rays were provably
    // discarded work. The gate folds the whole block out there (the debug
    // view's PT readout renders the same truthful zero the composite would).
    if (rtState.enabled && rtState.rayLength > 0.0 && dustAmount > 0.0)
    {
        // Ray/step budget (the quality ladder, scaled by the resolved adaptive
        // sampling policy): rays 2/2/3/4 and steps 3/4/6/8 from Performance
        // through Ultra - bounded fetch counts comparable to the fog's
        // path-traced layer (the same shared estimator family).
        const int requestedRaysPT = (quality <= 0) ? 2 : ((quality == 1) ? 2 : ((quality == 2) ? 3 : 4));
        const int requestedStepsPT = (quality <= 0) ? 3 : ((quality == 1) ? 4 : ((quality == 2) ? 6 : 8));
        // Real per-pixel complexity signal for the Depth/Edge Adaptive and
        // Hybrid Adaptive policies (the shared EFX_AdaptiveSampleCount
        // complexity argument): the pixel's resolved dust opacity - a denser
        // medium interacts with more light, so the path-march budget
        // concentrates where the volume is thick and thins in clear regions.
        // The former call sites passed a constant 1.0, which degenerated both
        // adaptive policies to bit-identical Fixed Quality (dead selections).
        // Resolved-policy gating (the GI estimator's pattern): at the fixed
        // policy the saturate arithmetic is skipped - the budget call
        // discards the result there anyway.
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
        // Unsigned halving: the ray budget is provably non-negative (the
        // adaptive-sampling floor is 1), so the uint form is bit-identical
        // while removing fxc's X3556 signed-integer divide diagnostic (the
        // same pattern as the shared epoch-tag math in
        // Core/EchelonFX_Common.fxh).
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
        // The RT phase-shaped implementations fold the average of the two
        // elements' anisotropies into their phase response (the shared layer
        // illuminates both systems).
        const float rtAnisotropy = 0.5 * (EFX_Dust_Haze_Anisotropy + EFX_Dust_Mote_Anisotropy);
        float3 lightSumPT = 0.0.xxx;
        float occlSumPT = 0.0;
        [loop]
        for (int rPT = 0; rPT < marchRays; ++rPT)
        {
            const float2 xiPT = EFX_RT_SampleXi(jitterPhase * 91.7, rPT);
            const float anchorAngle = xiPT.x * 6.2831853;
            const float anchorDist = sqrt(xiPT.y) * gatherRadiusPx;
            const float2 anchorUV = EFX_ClampUV(uv + float2(cos(anchorAngle) * pxPT.x, sin(anchorAngle) * pxPT.y) * anchorDist);
            // The estimator dispatch (the shared estimator family in
            // Core/EchelonFX_RayTracing.fxh): implementations 0-2 share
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
            if (EFX_Dust_RTImplementation == 3)
            {
                const EFX_RT_VolumetricPT marchPT = EFX_RT_VolumetricPathTraceRay(uv, dustDepth, anchorUV,
                                                                                  stepBudget, strideMode,
                                                                                  dustOpticalDepth, jitterPhase,
                                                                                  max(EFX_Dust_RTOcclusionBias, 1.0e-4),
                                                                                  1.0.xxx, rtAnisotropy,
                                                                                  saturate(EFX_Dust_RTScatteringAlbedo),
                                                                                  tanV, tanH);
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
                                                                                      tanV, tanH);
                lightSumPT += marchHybrid.light;
                occlSumPT += marchHybrid.occlusion;
            }
            else
            {
                const EFX_RT_VolumetricMarch marchPT0 = EFX_RT_VolumetricMarchRay(uv, dustDepth, anchorUV,
                                                                                  stepBudget, strideMode,
                                                                                  dustOpticalDepth, jitterPhase,
                                                                                  max(EFX_Dust_RTOcclusionBias, 1.0e-4),
                                                                                  1.0.xxx);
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

    // Per-element scattering contributions (radiance * visibility).
    const float3 hazeScatter = max(hazeRadiance * hazeVisibility, 0.0.xxx);
    const float3 moteScatter = max(moteRadiance * moteVisibility, 0.0.xxx);
    // Combined dust result: the haze and mote radiances are added
    // additively to the scene (each element's own palette tints its own
    // radiance; the elements stay distinct through their structure). The
    // path-traced layer's collected radiance joins the additive composition,
    // gated by the combined dust amount so the light glows only where the
    // dust volume actually exists (the same local-glow contract the
    // elements' own radiances follow).
    float3 dustResult = hazeColor * hazeScatter + moteColor * moteScatter
                      + ptDustLight * saturate(dustAmount * 2.0);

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
    if (debugMode >= 6 && debugMode <= 11)
        return float4(diagnostic, 1.0);

    // Effective strength — max of the two elements (preserves whichever is
    // active when only one is deployed).
    const float effectiveStrength = max(hazeStrength, moteStrength);
    // The raw dust layer: the scene darkened by the combined dust amount,
    // plus the additive haze + mote radiance. The effectiveStrength gates
    // the dust contribution so a low strength fades the dust toward the
    // source.
    // The dust layer is src * (1 - amount) + radiance (the amount already
    // weighs the radiance through the per-step density); the strength fades
    // the WHOLE layer toward the source once. The former `amount * strength`
    // lerp weight applied the amount a second time: darkening went quadratic
    // (a = 0.5, strength 1 -> 25% instead of 50%) and the glow was scaled by
    // the amount again (half the modeled radiance at a = 0.5), so the
    // diagnostic view 6 (the amount) never matched what the composite applied.
    float3 rawDust = lerp(src.rgb, dustResult + src.rgb * (1.0 - dustAmount), saturate(effectiveStrength));
    float4 raw = float4(rawDust, src.a);
    float region = EFX_Kernel_DepthGateD(dustDepth, depthState, 1.0);
    // Presence-scaling override pattern: when the Override settings are
    // enabled, their effects are restricted to the areas where volumetric
    // dust is active (the dust presence factor). When the Override settings
    // are disabled, the global full-screen settings from
    // EchelonFX_Framework.fx apply (the dustPresence factor is unused).
    float dustPresence = saturate(dustAmount * 4.0);
    // The user's opacity applies as-is: the raw layer already carries the
    // dust's own extinction fade exactly once, and folding the presence into
    // the opacity as well re-applied it (a cubic 16 a^3 mix weight below a
    // quarter dust whenever both overrides were on). The presence scopes the
    // composite REGION under the artistic blend modes only - a raw layer that
    // equals the source (no dust) would otherwise be blended with itself
    // (Add doubles the dust-free frame, Difference blacks it); under Normal
    // the raw layer IS the source wherever there is no dust, so no scoping is
    // needed. Depth-range gating keeps applying through the region in every mode.
    float effectiveOpacity = opacity;
    float effectiveRegion = (blendMode != 0) ? region * dustPresence : region;
    // Grain presence: applied exactly once (the Fog composite's form). Under
    // the artistic blend modes the region term already carries the dust
    // presence and EFX_CompositeMasked scales the grain delta by it, so the
    // delta must not pre-scale by the presence again (quadratic fade at
    // partial coverage); under Normal the region carries no presence and the
    // delta keeps its own scale.
    const float grainPresence = (blendMode != 0) ? 1.0 : dustPresence;
    float3 grainDelta = EFX_Kernel_FilmGrainDelta(EFX_Dust_OverrideGrain, grainState, pos.xy, raw.rgb, grainPresence, EFX_Dust_Timer * 0.001, debugMode);
    float4 finalColor = EFX_CompositeMasked(src, raw, blendMode, effectiveOpacity, effectiveRegion, grainDelta);
    // Shared Debanding & Dithering stage. When Override Debanding &
    // Dithering is enabled the stage is restricted to the areas or regions
    // where the volumetric dust is active; when disabled the framework's
    // global full-screen settings process this effect's output.
    if (EFX_Dust_OverrideDD)
    {
        // Override Debanding & Dithering ON: the local systems are restricted
        // to the areas or regions where the volumetric dust is active - the
        // strengths are pre-scaled by the dust presence so the kernel itself
        // is presence-shaped (the Fog and GI consumers' shared contract form;
        // the former output-lerp ran the dither at full amplitude and blended
        // it back down, which produces different LSB statistics at partial
        // presence than the strength-scaled form the suite standardizes on).
        EFX_DebandDitherState effectiveDD = ddState;
        effectiveDD.debandStrength *= dustPresence;
        effectiveDD.ditherStrength *= dustPresence;
        finalColor = EFX_Kernel_DebandDither(finalColor, uv, pos.xy, effectiveDD, debugMode, 12);
    }
    else if (debugMode >= 12 && debugMode <= 14)
    {
        // Override OFF + shared Debanding & Dithering diagnostic view: render
        // the on-demand preview of the resolved (global) systems. The global
        // application itself lives in the framework's full-screen DebandDither
        // pass, which covers the entire frame exactly once before any
        // EchelonFX effect runs - the composite passes through untouched here,
        // so the shared settings are never applied a second time.
        finalColor = EFX_Kernel_DebandDither(finalColor, uv, pos.xy, ddState, debugMode, 12);
    }
    // Override OFF, normal output: inherits the framework's full-screen
    // debanding & dithering application (no per-effect re-application).
    return EFX_DebugOutput(src, raw, finalColor, debugMode, 0.0.xxx, uv, EFX_FWActive,
                           depthState.layer, depthState.nearBound, depthState.farBound,
                           depthState.cull, depthState.usable);
}

// ===========================================================================
// Technique
// ===========================================================================
technique EchelonFX_VolumetricDust <
    enabled = false;
    ui_label = "EchelonFX | Volumetric Dust";
    ui_tooltip =
        "********************************************************\n"
        "*                                                      *\n"
        "*             EchelonFX | Volumetric Dust              *\n"
        "*                                                      *\n"
        "********************************************************\n"
        "\n"
        "Volumetric dust and airborne particles in\n"
        "3D view space, deployed per element or as\n"
        "one composite.\n"
        "\n"
        "Dust Haze: the fine clinging haze element alone\n"
        "Dust Motes: lifecycle-driven 3D particles alone\n"
        "Haze + Motes (Composite): both elements in one\n"
        "  shared single-pass march\n"
        "Ray Tracing (opt-in):\n"
        "Screen-Space Path March: uniform-stride ray march\n"
        "Exponential-Stride Path March: front-loaded\n"
        "  strides extend the reach\n"
        "Long-Range Scatter Rays: 2.5x reach, fewer rays\n"
        "Volumetric Path Tracing: multiple-scattering\n"
        "  ladder, light bounces in the dust\n"
        "Hybrid Screen-Space + Volumetric: the march\n"
        "  plus the analytic single-scatter integral\n"
        "\n"
        "Keep 'EchelonFX | Framework' first in the shader list.\n"
        "\n"
        "********************************************************\n"
        "";
    ui_category_order = "Volumetric Dust\0Dust Haze\0Dust Mote\0Ray Tracing\0Adaptive Sampling\0Blending\0Film Grain\0Depth Buffer\0Debanding & Dithering\0Debug\0";
>
{
    pass VolumetricDust { VertexShader = PostProcessVS; PixelShader = EFX_Dust_Pixel; }
}
