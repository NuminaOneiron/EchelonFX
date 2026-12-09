/*=============================================================================

 _____     _          _             _______  __
| ____|___| |__   ___| | ___  _ __ |  ___\ \/ /
|  _| / __| '_ \ / _ \ |/ _ \| '_ \| |_   \  /
| |__| (__| | | |  __/ | (_) | | | |  _|  /  \
|_____\___|_| |_|\___|_|\___/|_| |_|_|   /_/\_\

This file is open-source and provided to the community "as is" without any express or implied warranties. It may be used and copied freely and without restriction.

===============================================================================

EchelonFX | Adaptive Lens

Cinematic lens stack built from existing scene light: adaptive
lens dirt, lens flare (sprites, ghosts, the Chapman chromatic
chain and anamorphic streaks) and lens vignette. Every feature
reuses scene light; nothing generates new light.

=============================================================================*/


#include "../Core/EchelonFX_Kernel.fxh"
#include "../Core/EchelonFX_Compositing.fxh"
#include "../Core/EchelonFX_FilmGrain.fxh"
#include "../Core/EchelonFX_ChromaticAberration.fxh"
#include "../Core/EchelonFX_HighlightCore.fxh"

#include "../Core/EchelonFX_VolumetricCore.fxh"
#include "../Core/EchelonFX_RayTracingOptical.fxh"
// EchelonFX_RayTracingOptical.fxh provides only the helpers consumed here:
// EFX_RT_LightShaftOcclusion plus its depth-shell test, and EFX_RT_IGN.
// The effect does not consume the view-space march, stochastic ray-generation
// system, cross-effect lighting buses, or temporal-history machinery.
#include "../Catalogs/EchelonFX_DirtCatalog.fxh"

// ---------------------------------------------------------------------------
// Private render targets
// ---------------------------------------------------------------------------
// ambient dirt diffusion chain: 1/16-resolution RGBA32F ping-pong pair
// (the alInTex/alOutTex declarations; ~0.12 MiB each).
texture EFX_AL_AlInTex  { Width = BUFFER_WIDTH / 16; Height = BUFFER_HEIGHT / 16; Format = RGBA32F; };
texture EFX_AL_AlOutTex { Width = BUFFER_WIDTH / 16; Height = BUFFER_HEIGHT / 16; Format = RGBA32F; };

// the flare chain: half-resolution RGBA16F textures (the flare buffer
// declarations; the additive flare accumulation needs the HDR headroom).
// FlareTex1 doubles as the anamorphic source-field target for the first
// passes of the streak chain (it is free until FlarePS writes the flare
// buffer); FlareTex2 is the shared Gaussian ping-pong.
texture EFX_AL_FlareTex1 { Width = BUFFER_WIDTH / 2; Height = BUFFER_HEIGHT / 2; Format = RGBA16F; };
texture EFX_AL_FlareTex2 { Width = BUFFER_WIDTH / 2; Height = BUFFER_HEIGHT / 2; Format = RGBA16F; };

// the anamorphic streak chain: the accumulation/finite pair (the streak
// pass accumulates the layer profiles into AnamTexA, the cross-section pass
// writes the final streak field into AnamTexB for FlarePS).
texture EFX_AL_AnamTexA { Width = BUFFER_WIDTH / 2; Height = BUFFER_HEIGHT / 2; Format = RGBA16F; };
texture EFX_AL_AnamTexB { Width = BUFFER_WIDTH / 2; Height = BUFFER_HEIGHT / 2; Format = RGBA16F; };

// The Flare Sprite subgroup's light-shaft pivot tracker (the tracking-reference
// methodology): a fixed 16x16 coarse luminance reduction (the CoarseTex), a
// 1x1 pivot (the brightest source UV + brightness, written by the Track pass)
// and a 1x1 history (the delay-smoothing previous-frame pivot). Faithful to
// the reference's coarse/pivot/history texture chain; the
// composite's EFX_AL_LightShafts reads the 1x1 pivot so the zoom-blur contracts
// toward the tracked source instead of the screen center.
texture EFX_AL_ShaftCoarseTex    { Width = 16; Height = 16; Format = RGBA16F; };
texture EFX_AL_ShaftPivotTex     { Width = 1;  Height = 1;  Format = RGBA16F; };
texture EFX_AL_ShaftPivotHistTex { Width = 1;  Height = 1;  Format = RGBA16F; };

// The adaptive sprite atlas: a screen-space photographic lens overlay
// pattern, instantiated PER FLARE CATEGORY through the shared
// EFX_AL_SpriteMask resolver. The 4x4 atlas carries sixteen 480x270 cells:
// each flare category owns a four-cell base collection plus a scenario
// extension (row 0 the Ghost collection + the extreme-brightness burst,
// row 1 the Chapman collection + the intense spectral halo, row 2 the
// Anamorphic Flares collection + the long thin streak), and cell 15 is the shared dim-light veil. Same
// 1920x1080 RGBA8 footprint as the retired 2x2 atlas. Sampled .rgb only.
texture EFX_AL_SpriteTex < source = "EchelonFX/EFX_LensSpriteSet.png"; > { Width = 1920; Height = 1080; Format = RGBA8; };

// The Lens Vignette: Animation subgroup's temporal motion detector. A 1/8-
// resolution RG16F history texture carries the previous-frame luma field
// (R channel) and the previous filtered motion response (G channel); a 1x1
// R16F metric texture carries the current frame's filtered motion response
// for the composite's vignette fetch. Faithful to the reference design: the
// history pass refreshes the packed history every frame so re-enabling the
// animation never compares against stale imagery.
texture EFX_AL_MotionPreviousTex { Width = BUFFER_WIDTH / 8; Height = BUFFER_HEIGHT / 8; Format = RG16F; };
texture EFX_AL_MotionMetricTex   { Width = 1; Height = 1; Format = R16F; };

sampler EFX_AL_AlInSampler   { Texture = EFX_AL_AlInTex; AddressU = Clamp; AddressV = Clamp; };
sampler EFX_AL_AlOutSampler  { Texture = EFX_AL_AlOutTex; AddressU = Clamp; AddressV = Clamp; };
sampler EFX_AL_Flare1Sampler { Texture = EFX_AL_FlareTex1; AddressU = Clamp; AddressV = Clamp; };
sampler EFX_AL_Flare2Sampler { Texture = EFX_AL_FlareTex2; AddressU = Clamp; AddressV = Clamp; };
sampler EFX_AL_AnamASampler  { Texture = EFX_AL_AnamTexA; AddressU = Clamp; AddressV = Clamp; };
sampler EFX_AL_AnamBSampler  { Texture = EFX_AL_AnamTexB; AddressU = Clamp; AddressV = Clamp; };
sampler EFX_AL_ShaftCoarseSampler    { Texture = EFX_AL_ShaftCoarseTex;    AddressU = Clamp; AddressV = Clamp; };
sampler EFX_AL_ShaftPivotSampler     { Texture = EFX_AL_ShaftPivotTex;     AddressU = Clamp; AddressV = Clamp; };
sampler EFX_AL_ShaftPivotHistSampler { Texture = EFX_AL_ShaftPivotHistTex; AddressU = Clamp; AddressV = Clamp; };
sampler EFX_AL_SpriteSampler { Texture = EFX_AL_SpriteTex; MinFilter = Linear; MagFilter = Linear; AddressU = Clamp; AddressV = Clamp; };
sampler EFX_AL_MotionPreviousSampler { Texture = EFX_AL_MotionPreviousTex; AddressU = Clamp; AddressV = Clamp; };
sampler EFX_AL_MotionMetricSampler   { Texture = EFX_AL_MotionMetricTex;   AddressU = Clamp; AddressV = Clamp; };

// The 1/16-res texel size constant: exactly one texel of the 1/16-res textures.
// The float-division y term (1/(H/16.0)) intentionally keeps the
// 0.75% texel-size mismatch on V (cosmetically irrelevant, part of the
// default behavior).
#define EFX_AL_AL_TEXEL float2(1.0 / (BUFFER_WIDTH / 16.0), 1.0 / (BUFFER_HEIGHT / 16.0))

// ---------------------------------------------------------------------------
// 1. Adaptive Lens (master enablement, quality)
// ---------------------------------------------------------------------------
uniform bool EFX_AL_Enable < ui_category = "Adaptive Lens"; ui_label = "Enable Adaptive Lens"; ui_tooltip = "Master switch. When off, every optical feature bypasses its sampling and the shared Chromatic Aberration stage with it (the composite returns exactly the source); the Debanding & Dithering stage still runs on that passthrough composite under its own Override toggle, so disable it through the framework when the frame must stay untouched. When on, each feature group below is gated by its own Enable toggle - features may be enabled in any combination for layered optical compositions.";  ui_category_closed = 1;> = false;

uniform int EFX_AL_Quality < ui_category = "Adaptive Lens"; ui_label = "Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip = "Computational fidelity of the optical sampling. The source-mask neighborhood average uses 1 tap at Performance, 5 at Balanced, 9 at Quality and 13 at Ultra. The light-tracking shaft's zoom-blur uses 9 / 13 / 17 / 21 taps (Performance / Balanced / Quality / Ultra) for a smoother ray composite. The ambient dirt diffusion chain, the anamorphic streak chain, the flare chain and the Chapman replica loop are not quality-scaled - their cost is fixed by their own structure. Quality scales cost and fidelity, never light intensity. Global follows the shared quality level of the 'EchelonFX | Framework' effect."; > = 1;
uniform float EFX_AL_DirtPresenceGain < __UNIFORM_SLIDER_FLOAT1 ui_category = "Adaptive Lens"; ui_label = "Dirt Presence Gain"; ui_min = 1.0; ui_max = 128.0; ui_step = 1.0; ui_tooltip = "Sensitivity of the lens presence mask to the dirt layers: the mask decides where the local Override systems (Chromatic Aberration fringe, film grain, Debanding & Dithering, the blend region) land around the lens dirt and how quickly they reach full strength at the grime's luminance. Higher values engage the local systems on fainter dirt (grain and fringe creep onto thin grime); lower values demand bright, dense dirt before anything engages. 27 (the default) is the tuned operating point. Neutral while every lens feature is off (the mask is zero regardless) and while all Override toggles are off (the framework's full-screen systems apply)."; > = 27.0;
uniform float EFX_AL_FlarePresenceGain < __UNIFORM_SLIDER_FLOAT1 ui_category = "Adaptive Lens"; ui_label = "Flare Presence Gain"; ui_min = 0.5; ui_max = 16.0; ui_step = 0.5; ui_tooltip = "Sensitivity of the lens presence mask to the flare sprite: the sprite's diffused luminance, amplified by this gain, decides where the local Override systems (Chromatic Aberration fringe, film grain, Debanding & Dithering, the blend region) land around the flare and how quickly they reach full strength. Higher values engage the local systems on dimmer sprites; lower values demand a bright core first. 4 (the default) is the tuned operating point. Neutral while every lens feature is off (the mask is zero regardless) and while all Override toggles are off (the framework's full-screen systems apply)."; > = 4.0;

// ---------------------------------------------------------------------------
// 2. Lens Dirt (the unified lens dirt framework instantiated PER PATHWAY:
//    the ambient dirt pathway and the dirt modulation pathway each carry
//    their own complete framework settings set — own texture, own
//    sharpness/softness, own flips, own color tint mode with its tint and
//    Color Response blend, own coverage — while relying on the same
//    underlying functional architecture: the shared EFX_AL_DirtFetch and
//    EFX_AL_DirtTinted; the former Procedural Dirt variant and Dirt
//    Scatter controls were removed — minimal visual contribution)
// ---------------------------------------------------------------------------
// --- Framework: the ambient dirt pathway (Layer A) ---
uniform int EFX_AL_DirtAmbientHeader < ui_type = "radio"; ui_category = "Lens Dirt"; ui_label = " "; ui_text = "\nLens Dirt: Ambient Dirt"; ui_tooltip = "Section label, not a functional control: the settings below are the ambient dirt pathway's own instance of the lens dirt settings (texture, sharpness, flips, coverage, color tint), configured independently from the dirt modulation pathway. This header is inert and has no effect on the image.";  ui_category_closed = 1;> = 0;

uniform bool EFX_AL_UseAmbientDirt < ui_category = "Lens Dirt"; ui_label = "Enable Ambient Dirt"; ui_tooltip = "Toggle the ambient dirt pathway: the quadratic bright-pass diffused by a 12-pass (H,V) 9-tap Gaussian at 1/16 resolution, the clamped mirrored light field, the center-weighted smart-weight gate (Dirt Lens Threshold / Dirt Lens Intensity, 0.85 ceiling), the four-step lens accumulation through this layer's dirt texture, and the Light Intensity screen blend with the low-luminance fallback. When on, the flares also interact with this layer's dirt texture (the grime absorbs flare light). When off, the whole chain, including its passes, writes zero. Works on existing scene light only."; > = false;

uniform int EFX_AL_AmbientDirtTexture < ui_category = "Lens Dirt"; ui_label = "Dirt Texture"; ui_type = "combo"; ui_items = EFX_CATALOG_DIRT_ITEMS; ui_tooltip = "The ambient layer's own dirt texture. The nine built-in entries hold fixed menu positions 0-8; PNGs added to Textures/EchelonFX/LensDirt are appended after them (run the efx_catalog tool after adding files, then reload effects). The texture masks the ambient pathway's lens accumulation and, with Dirt Texture Overlay enabled, is the overlay itself."; > = 0;

uniform float EFX_AL_AmbientDirtSharpness < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Dirt"; ui_label = "Dirt Texture Sharpness"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "The ambient layer's dirt texture sharpness. Positive values sharpen (an unsharp-mask residual against a 4-tap neighborhood - crisper grime edges); negative values soften (a blend toward the blurred neighborhood - hazier, gentler grime); 0 = the native texture. A bounded reweighting of the texture's own pattern - never adds light."; > = 0.0;

uniform bool EFX_AL_AmbientDirtInvertH < ui_category = "Lens Dirt"; ui_label = "Invert Dirt Horizontally"; ui_tooltip = "Mirrors the ambient layer's dirt texture horizontally (samples the pattern at 1 - u) before the pathway consumes it. Pure texture remapping - never adds light."; > = false;

uniform bool EFX_AL_AmbientDirtInvertV < ui_category = "Lens Dirt"; ui_label = "Invert Dirt Vertically"; ui_tooltip = "Mirrors the ambient layer's dirt texture vertically (samples the pattern at 1 - v) before the pathway consumes it. Pure texture remapping - never adds light."; > = false;

uniform float EFX_AL_AmbientDirtCoverage < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Dirt"; ui_label = "Coverage"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "The ambient layer's dirt coverage multiplier: scales the dirt texture's effective opacity before the pathway uses the pattern, and scales the flare interaction's grime occlusion. 0 = no coverage (the pattern vanishes); 1 = full coverage. A pure attenuation multiplier - never adds light."; > = 1.0;

uniform float EFX_AL_AmbientDirtGate < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Dirt"; ui_label = "Bright-Pass Gate"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Brightness threshold subtracted from the quadratic-saturation bright-pass inside the diffusion passes. Higher values suppress more of the diffused field (only the brightest sources pass); lower values let mid-tone scene light contribute. 0 = the whole frame is eligible; the diffusion still emphasizes bright sources through the quadratic saturation. A bounded read of existing scene luminance - it does not brighten anything."; > = 0.05;

uniform float EFX_AL_AmbientDirtLightInt < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Dirt"; ui_label = "Light Intensity"; ui_min = 0.0; ui_max = 20.0; ui_step = 0.05; ui_tooltip = "The Light Intensity (default 10.15): screen-blend factor between the frame and the dirt/bright-field composite. Values above 1 extrapolate past the screen blend - this is the magnitude chain (the clamped 0.037 carrier times this factor is what makes the artifacts visible), not a brightness slider. 0 = the pathway is bypassed."; > = 10.15;

uniform float EFX_AL_AmbientDirtLensThresh < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Dirt"; ui_label = "Dirt Lens Threshold"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.02; ui_tooltip = "The Dirt Lens Threshold: the smart-weight gate ceiling max(1.8 * this - (brightField * centerProximity)^4, 0). Governs WHERE the lens light field stays visible; pair with Dirt Lens Intensity for magnitude."; > = 0.5;

uniform float EFX_AL_AmbientDirtLensInt < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Dirt"; ui_label = "Dirt Lens Intensity"; ui_min = 0.0; ui_max = 10.0; ui_step = 0.1; ui_tooltip = "The Dirt Lens Intensity: the linear gain of the smart weight (default 2.0). The weight saturates at the 0.85 ceiling - beyond it, higher values change nothing."; > = 2.0;

uniform float EFX_AL_AmbientDirtOverlay < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Dirt"; ui_label = "Dirt Texture Overlay"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Blend strength of the dirt texture overlay against the bright-field-modulated path. 0 = the dirt pattern modulates the bright field itself (the texture shapes where the light catches grime); 1 = the raw texture multiplies the bright field (a visible texture overlay driven by the light). Intermediate values blend the two paths."; > = 0.5;

uniform float EFX_AL_AmbientDirtInt < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Dirt"; ui_label = "Dirt Intensity"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.05; ui_tooltip = "Intensity of the dirt-driven light field: the gain on the bright-field terms the pathway adds (the dirt-overlay blend and the light the dirt texture intercepts). 0 disables those accumulation terms (the pathway then runs the clamped bright field with the smart-weight lens accumulation only)."; > = 2.0;

uniform float EFX_AL_AmbientDirtColorResponse < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Dirt"; ui_label = "Color Response"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Blend of the ambient layer's selected tint into its dirt color. In Texture mode (the default), 0 keeps the dirt texture's own color and 1 applies a soft 50% luminance lift (texColor * 1.5) - a gentle brightening that keeps the dirt's natural hue and saturation; in Chroma mode, blends toward the light's dominant chromaticity (warm sources tint the dirt warm); in Source mode, blends toward the pixel's raw source color; in Natural / Warm / Cold / Custom mode, blends toward the selected palette color. The single blend control for every tint mode."; > = 0.5;

uniform int EFX_AL_AmbientDirtTintMode < ui_category = "Lens Dirt"; ui_label = "Color Tint Mode"; ui_type = "combo"; ui_items = "Texture\0Natural\0Chroma\0Source\0Warm\0Cold\0Custom\0"; ui_tooltip = "Source of the AMBIENT layer's dirt tint, resolved through the centralized EchelonFX preset table (with this pathway's own Texture option leading the list). Texture (the default) uses this layer's dirt texture's own RGB (the Color Response slider blends it toward a soft 50% luminance lift); Natural applies the warm lens-grime tone every dirt layer shares (the same value the Dirt Tint defaults to); Chroma couples the tint to the light's dominant chromaticity (the ambient pathway couples to the diffused bright field's chroma, through the Color Response blend - warm sources tint the dirt warm); Source multiplies the dirt by the pixel's raw source color, so the dirt inherits the scene's light level and hue; Warm and Cold apply the shared suite-wide golden-warm and cold-morning palette; Custom Tint uses the Dirt Tint color below. The Color Response slider is the blend control for ALL the tint modes: in Texture it blends between the raw texture color and the soft luminance lift; in the tinted modes it blends toward the selected tint (0 keeps the dirt texture's own color, 1 fully adopts the selected tint). The tint only reweights existing light's channels - it never adds light."; > = 0;

uniform float3 EFX_AL_AmbientDirtTint < ui_category = "Lens Dirt"; ui_label = "Dirt Tint"; ui_type = "color"; ui_tooltip = "The AMBIENT layer's custom dirt tint used when its Color Tint Mode is Custom (a warm lens-grime hue by default - the same value the layer's Natural preset carries, so Custom starts exactly where Natural is). Only reweights the existing light's per-channel intensity - it never adds light."; > = float3(0.82, 0.72, 0.58);

uniform float EFX_AL_AmbientDirtColorAdaptation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Dirt"; ui_label = "Color Adaptation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "The AMBIENT layer's chroma adaptation: progressively couples the resolved dirt tint toward the scene's dominant light-source chromaticity (a shared 8-tap luminance-weighted ring estimate), keeping the tint's own luminance - warm scene light warms the grime, cool light cools it, neutral light leaves it untouched. Works on top of ANY Color Tint Mode (unlike the Chroma mode, which replaces the tint outright, adaptation blends it continuously), so the layer keeps its tuned character while inheriting the environment's hue. 0 (the default) keeps the resolved tint unchanged; 1.0 fully adopts the dominant chroma. The estimate is fetched once per pixel and shared with the modulation layer's own Color Adaptation (both defaulting to 0, the ring's 8 marginal fetches never execute)."; > = 0.0;

// --- Framework: the dirt modulation pathway (Layer B) ---
uniform int EFX_AL_DirtModulationHeader < ui_type = "radio"; ui_category = "Lens Dirt"; ui_label = " "; ui_text = "\nLens Dirt: Dirt Modulation"; ui_tooltip = "Section label, not a functional control: the settings below are the dirt modulation pathway's own instance of the lens dirt settings (texture, sharpness, flips, coverage, color tint), configured independently from the ambient dirt pathway. This header is inert and has no effect on the image."; > = 0;

uniform bool EFX_AL_UseLensDirt < ui_category = "Lens Dirt"; ui_label = "Enable Dirt Modulation"; ui_tooltip = "Toggle the dirt modulation pathway: this layer's dirt texture coverage (its own texture, sharpness, inversion, color mode and coverage settings below) attenuates the frame where the source mask makes it visible, with the light-driven Dirt Texture Overlay painted back on top and tinted through this layer's own color settings. Lens dirt blocks existing light - it never generates new light or bloom. Layers with the ambient dirt pathway above for multi-layered dirt composition."; > = false;

uniform int EFX_AL_DirtTexture < ui_category = "Lens Dirt"; ui_label = "Dirt Texture"; ui_type = "combo"; ui_items = EFX_CATALOG_DIRT_ITEMS; ui_tooltip = "The modulation layer's own dirt texture. The nine built-in entries hold fixed menu positions 0-8; PNGs added to Textures/EchelonFX/LensDirt are appended after them (run the efx_catalog tool after adding files, then reload effects)."; > = 0;

uniform float EFX_AL_DirtSharpness < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Dirt"; ui_label = "Dirt Texture Sharpness"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "The modulation layer's dirt texture sharpness. Positive values sharpen (an unsharp-mask residual against a 4-tap neighborhood - crisper grime edges); negative values soften (a blend toward the blurred neighborhood - hazier, gentler grime); 0 = the native texture. A bounded reweighting of the texture's own pattern - never adds light."; > = 0.0;

uniform bool EFX_AL_DirtInvertH < ui_category = "Lens Dirt"; ui_label = "Invert Dirt Horizontally"; ui_tooltip = "Mirrors the modulation layer's dirt texture horizontally (samples the pattern at 1 - u) before the pathway consumes it. Pure texture remapping - never adds light."; > = false;

uniform bool EFX_AL_DirtInvertV < ui_category = "Lens Dirt"; ui_label = "Invert Dirt Vertically"; ui_tooltip = "Mirrors the modulation layer's dirt texture vertically (samples the pattern at 1 - v) before the pathway consumes it. Pure texture remapping - never adds light."; > = false;

uniform float EFX_AL_DirtCoverage < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Dirt"; ui_label = "Coverage"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "The modulation layer's dirt coverage multiplier: scales the dirt texture's effective opacity before the pathway uses the pattern. 0 = no coverage (the modulation pathway attenuates nothing); 1 = full coverage. A pure attenuation multiplier - never adds light."; > = 1.0;

uniform float EFX_AL_DirtThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Dirt"; ui_label = "Source Sensitivity"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.02; ui_tooltip = "Luminance threshold for the source mask that drives dirt visibility. Brighter scene regions make the dirt attenuation more visible; dark regions leave the frame untouched. 0 = the whole frame is eligible; higher = only bright regions show the dirt. A bounded read of existing scene luminance - it does not brighten anything."; > = 0.6;

uniform float EFX_AL_LightLocalThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Dirt"; ui_label = "Light Local Threshold"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Dirt Modulation only: the brightness threshold below which the light-driven Dirt Texture Overlay contributes nothing (only scene regions brighter than this get the dirt overlay). 0.3 (the default) is the balanced setting; lower values admit dimmer scene regions (more dirt overlay in low light); higher values tighten the overlay to the brightest regions only. Neutral for the ambient dirt pathway and every other effect."; > = 0.3;

uniform float EFX_AL_DirtStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Dirt"; ui_label = "Dirt Modulation Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "How strongly the dirt coverage attenuates the frame where the source mask makes it visible. 0 = no attenuation and no dirt-texture overlay (the coverage path is bypassed entirely, and because the overlay's magnitude follows this strength too, the overlay is silent as well); 1 = full coverage attenuation. The only light-adding term is the Dirt Texture Overlay above (it paints the dirt pattern back on top, scaled by this strength and the scene's light presence); the attenuation itself never adds light."; > = 0.8;

uniform float EFX_AL_DirtOverlay < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Dirt"; ui_label = "Dirt Texture Overlay"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "How visible the modulation layer's dirt TEXTURE is on top of the screen (the counterpart of the ambient pathway's Dirt Texture Overlay), LIGHT-DRIVEN: the overlay's strength scales with the scene's light presence (the same local-vs-screen-wide blend as the Atmospheric Response slider) so increased light levels enhance the dirt visibility, while the dirt is invisible in darkness (zero floor). 0 = the pure attenuation modulation; 1 = the full light-driven dirt overlay on top of the screen and on top of the ambient dirt layer. The overlay's magnitude follows Dirt Modulation Strength too (the two sliders multiply), so at 0 strength the overlay is silent. With Sensor-Dust Shadow Mode enabled, this slider instead blends toward the multiplicative shadow form (the dirt texture's luminance darkens the frame as an absorptive shadow rather than brightening it as an additive overlay)."; > = 0.5;

uniform float EFX_AL_DirtShadowMode < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Dirt"; ui_label = "Sensor-Dust Shadow Mode"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Continuous sensor-dust shadow control for the MODULATION layer's dirt pathway, from 0.0 (off - the default additive lens-dirt overlay) to 1.0 (on - the full absorptive sensor-dust shadow). Intermediate values (e.g. 0.5) mix both composite directions for a partial shadow response. At any value the Dirt Texture Overlay slider still gates the blend weight (0 = no effect, 1 = full density), Dirt Modulation Strength still scales the magnitude, and the light-driven Dirt Visible response still applies. The additive direction brightens the frame where the dirt is visible (lens grime that catches and re-emits light); the shadow direction instead darkens the frame multiplicatively - real sensor dust absorbs light and casts a shadow onto the sensor cover glass, with the dirt texture's luminance (its alpha-density proxy) driving the shadow density. The pathway's pre-existing attenuation term is unchanged, so partial values add a proportional multiplicative darkening on top of the additive overlay."; > = 0.0;

uniform float EFX_AL_DirtAmbient < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Dirt"; ui_label = "Atmospheric Response"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "How much the dirt responds to the WIDER light field (heavy atmosphere/fog) vs the per-pixel local light. The wide field is a bounded neighborhood average of the source mask (the 1/5/9/13-tap quality-scaled neighborhood described under Quality - not a full-screen average): higher values let bright surroundings make the dirt visible on dimmer pixels. At the Performance quality level the neighborhood average degrades to the per-pixel mask, for the attenuation drive and the dirt-texture overlay's light response alike. 0 = pure local response (clear air); 1 = the full neighborhood response (heavy atmosphere)."; > = 0.35;

uniform float EFX_AL_DirtColorResponse < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Dirt"; ui_label = "Color Response"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Blend of the modulation layer's selected tint into its dirt color. In Texture mode (the default), 0 keeps the dirt texture's own color and 1 applies a soft 50% luminance lift (texColor * 1.5) - a gentle brightening that keeps the dirt's natural hue and saturation; in Chroma mode, blends toward the light's dominant chromaticity (the pixel's own chroma); in Source mode, blends toward the pixel's raw source color; in Natural / Warm / Cold / Custom mode, blends toward the selected palette color. The single blend control for every tint mode."; > = 0.5;

uniform int EFX_AL_DirtTintMode < ui_category = "Lens Dirt"; ui_label = "Color Tint Mode"; ui_type = "combo"; ui_items = "Texture\0Natural\0Chroma\0Source\0Warm\0Cold\0Custom\0"; ui_tooltip = "Source of the MODULATION layer's dirt tint, resolved through the centralized EchelonFX preset table (with this pathway's own Texture option leading the list). Texture (the default) uses this layer's dirt texture's own RGB (the Color Response slider blends it toward a soft 50% luminance lift); Natural applies the warm lens-grime tone every dirt layer shares (the same value the Dirt Tint defaults to); Chroma couples the tint to the light's dominant chromaticity (the modulation pathway couples to the pixel's own chroma, through the Color Response blend); Source multiplies the dirt by the pixel's raw source color, so the dirt inherits the scene's light level and hue; Warm and Cold apply the shared suite-wide golden-warm and cold-morning palette; Custom Tint uses the Dirt Tint color below. The Color Response slider is the blend control for ALL the tint modes: in Texture it blends between the raw texture color and the soft luminance lift; in the tinted modes it blends toward the selected tint (0 keeps the dirt texture's own color, 1 fully adopts the selected tint). The tint only reweights existing light's channels - it never adds light."; > = 0;

uniform float3 EFX_AL_DirtTint < ui_category = "Lens Dirt"; ui_label = "Dirt Tint"; ui_type = "color"; ui_tooltip = "The MODULATION layer's custom dirt tint used when its Color Tint Mode is Custom (a warm lens-grime hue by default - the same value the layer's Natural preset carries, so Custom starts exactly where Natural is). Only reweights the existing light's per-channel intensity - it never adds light."; > = float3(0.82, 0.72, 0.58);

uniform float EFX_AL_DirtColorAdaptation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Dirt"; ui_label = "Color Adaptation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "The MODULATION layer's chroma adaptation: progressively couples the resolved dirt tint toward the scene's dominant light-source chromaticity (a shared 8-tap luminance-weighted ring estimate), keeping the tint's own luminance - warm scene light warms the grime, cool light cools it, neutral light leaves it untouched. Works on top of ANY Color Tint Mode (unlike the Chroma mode, which replaces the tint outright, adaptation blends it continuously), so the layer keeps its tuned character while inheriting the environment's hue. 0 (the default) keeps the resolved tint unchanged; 1.0 fully adopts the dominant chroma. The estimate is fetched once per pixel and shared with the ambient layer's own Color Adaptation (both defaulting to 0, the ring's 8 marginal fetches never execute)."; > = 0.0;

// ---------------------------------------------------------------------------
// 3. Lens Flare (the unified flare framework: the SHARED Flare Sprite
//    subgroup first, then the three independently toggleable categories)
// ---------------------------------------------------------------------------
// The THREE per-category Application Mode combos (Ghost /
// Chapman / Anamorphic) were REMOVED. All three categories now ALWAYS
// composite via the Environmental path (the former value 1): the per-feature
// CA Visibility displaced-source deltas (Sprite CA, Anamorphic CA, Vignette
// CA) run when their sliders are > 0, and the composite-tail CA fringe runs
// the LINEAR-HDR form unconditionally. The Plain (display-referred) form was
// retired. The actual mechanism governing whether flares appear on the
// screen or the environment is the 'Shaft Highlight' setting (the real
// environmental interaction mechanism: the around-occluder streaks) plus the
// lensPresenceMask scoping for the Override pathways.

// --- The shared flare sprite (Ghost Flares + Chapman Flare) ---
uniform int EFX_AL_FlareSpriteHeader < ui_type = "radio"; ui_category = "Lens Flare"; ui_label = " "; ui_text = "\nLens Flare: Flare Sprite"; ui_tooltip = "Section label, not a functional control: the settings below are the SHARED flare sprite system for the Ghost Flares and Chapman Flare categories - one sprite renders for whichever categories are active (never two different sprites at once). This header is inert and has no effect on the image.";  ui_category_closed = 1;> = 0;

uniform bool EFX_AL_UseFlareSprite < ui_category = "Lens Flare"; ui_label = "Enable Flare Sprite"; ui_tooltip = "Toggle the shared flare sprite system for the Ghost Flares and Chapman Flare categories: on (the default) the combined Ghost + Chapman field is multiplied by one shared adaptive sprite; off the flare fields pass unmasked. The Anamorphic Flares category keeps its own sprite collection independently of this toggle."; > = true;

uniform int EFX_AL_FlareGeometry < ui_category = "Lens Flare"; ui_label = "Star Geometry"; ui_type = "combo"; ui_items = "Circular\0Hexagonal\0Pentagonal\0Octagonal\0Rectangular\0Cross +\0Cross x\0Star (Half)\0Star (Full)\0"; ui_tooltip = "The shared aperture geometry of the flare sprite: an aperture-shape pattern that modulates the combined Ghost + Chapman flare field by the aperture angle seen from each pixel. One shared pattern renders for whichever categories are active (never two different sprites at once). Circular (the default) is the uniform 1.0 factor (no shape change); Hexagonal casts a 6-ray pattern, Pentagonal a 5-ray, Octagonal an 8-ray, Rectangular a 4-ray axis-aligned pattern, and the Star (Half) / Star (Full) entries honor the Star Rays slider below. Gated by Enable Flare Sprite (off = no geometry applied). Shapes the redistribution pattern only - never adds light."; > = 0;

uniform int EFX_AL_FlareRays < __UNIFORM_SLIDER_INT1 ui_category = "Lens Flare"; ui_label = "Star Rays"; ui_min = 4; ui_max = 12; ui_step = 2; ui_tooltip = "The shared ray count (4-12 in steps of 2) for the Star (Half) and Star (Full) geometries of the Star Geometry selector above (ignored by the fixed-ray geometries - Circular, Hexagonal, Pentagonal, Octagonal, Rectangular, Cross +, Cross x). Shapes the redistribution pattern only - never adds light."; > = 6;

uniform float EFX_AL_SpriteBrightness < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Flare"; ui_label = "Sprite Brightness"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip = "Brightness multiplier of the shared flare sprite: scales how much of the masked flare field passes through the sprite pattern. 1.0 = the neutral selection; 0 = the sprite suppresses the flare field entirely; 2 = double brightness."; > = 1.0;

uniform float EFX_AL_StarburstPulsation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Flare"; ui_label = "Starburst Pulsation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Amplitude of the starburst brightness pulsation: the slow breathing swell that modulates the sprite's overall intensity over time. 0 (the default) = no pulsation (the brightness is steady); 1.0 = the full +/-50%% swell. Increase for stronger breathing."; > = 0.0;

uniform float EFX_AL_StarburstFlickering < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Flare"; ui_label = "Starburst Flickering"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Amplitude of the starburst micro-flicker: the faster atmospheric-turbulence intensity wobble overlaid on the pulsation. 0 (the default) = no flickering; 1.0 = the full +/-10%% micro-flicker. Increase for stronger scintillation."; > = 0.0;

uniform float EFX_AL_StarburstRange < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Flare"; ui_label = "Starburst Range"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Amplitude of the starburst spatial motion: the radial position drift (hand-held camera shake), the zoom pulsation (the diffraction spikes breathe in length) and the ray-pattern contrast pulsation (the spikes scintillate in brightness as they breathe). 0 (the default) = no spatial motion; 1.0 = the full drift, zoom and contrast pulsation. Increase for stronger drift and breathing."; > = 0.0;
uniform float EFX_AL_StarburstRotation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Flare"; ui_label = "Starburst Rotation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Amplitude of the starburst rotation: a slow continuous rotation of the flare sprite's star pattern around the flare center (the diffraction asterism spins like a slowly rotating lens diaphragm). The Star Geometry ray pattern and the sprite texture cells rotate in lockstep - both consume the same animated angle - so the ray contrast pattern and the sprite's spikes never diverge. 0 (the default) disables the rotation; 1.0 = the full spin rate. Follows the same direct drive as the other starburst animations (Pulsation, Flickering, Range)."; > = 0.0;

uniform float EFX_AL_LightShaftIntensity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Flare"; ui_label = "Shaft Intensity"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip = "The shaft screen-blend strength between the scene image and the zoom-blur ray composite. 0 (the default) disables the shafts entirely (no shaft computation); 1.0 = the standard screen-blend strength; 2 = double strength. The blend runs in an HDR-safe headroom form: the rays add light bounded by each pixel's remaining brightness headroom, so the blinding flare core keeps its punch and can never fold into a dark spot. The rays are zoom-blurred copies of the SCENE pulled toward the tracked brightest source, so the shafts ADD light along the radial streak paths - they land ON THE SCENE OBJECTS in front of the light source, not on the flare field. The shafts are always gated by the flare sprite's visibility regardless of this setting: they appear only where the sprite is bright and vanish when it is invisible."; > = 0.0;

uniform float EFX_AL_LightShaftScale < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Flare"; ui_label = "Shaft Scale"; ui_min = 1.0; ui_max = 10.0; ui_step = 0.1; ui_tooltip = "The zoom-blur ray emphasis (the tracking Scale parameter): controls how far each ray tap reaches toward the TRACKED brightest source (the tracked pivot found by the 16x16 coarse reduction and the 1x1 delay-smoothed pivot tracker - not the screen center). 1 = minimal reach (short, subtle rays); 10 = maximum reach (long, prominent volumetric shafts). Higher values create more visible shafts by sampling further along the radial direction toward the light source."; > = 2.0;

uniform float EFX_AL_LightShaftCurve < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Flare"; ui_label = "Shaft Curve"; ui_min = -4.0; ui_max = 4.0; ui_step = 0.1; ui_tooltip = "The power curve applied to the ray brightness, in exponential (stop) form: the effective pow exponent is exp2(Curve), so 0 is the linear ray field, higher values darken the rays and increase contrast (sharper, more defined shafts) and negative values lift and soften them (brighter, more diffuse rays toward the tracked source). 1.0 (the default) = the balanced 2x-contrast setting; -4 = the softest extreme (1/16 exponent), +4 = the densest extreme (16 exponent)."; > = 1.0;

// Shaft Highlights (the uniform name EFX_AL_ShaftClarity is kept for preset
// compatibility; only the UI label and tooltip differ): creates HIGHLIGHTS on objects blocking the flare
// shafts (the streaks that wrap around an occluder's silhouette). The flare
// sprite sits at the lens plane (infinite depth); any scene object with
// finite depth occludes it, and the radial shaft from the tracked source
// PASSES AROUND the occluder's silhouette — the streak reads as a halo around
// the object. Shaft Highlights boosts the resolved shaft intensity at depth-
// discontinuity edges (occluder boundaries) so these around-the-object
// streaks dominate over the diffuse glow, creating visible highlights on the
// occluding objects' silhouettes. INDEPENDENT of Shaft Intensity (which
// scales the overall screen-blend strength — the two are orthogonal:
// Intensity controls how much shaft light reaches the screen; Highlights
// controls where, around occluders, that light concentrates). 0 (the
// default) = no edge boost (bit-identical, the shaft is the diffuse zoom-blur
// ray composite); 1.0 = the maximum edge boost (the around-object streaks
// dominate). Only impacts the shafts - the flare sprite and other categories
// are unaffected.
uniform float EFX_AL_ShaftClarity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Flare"; ui_label = "Shaft Highlights"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Creates HIGHLIGHTS on objects blocking the flare shafts (the streaks that wrap around an occluder's silhouette). The flare sprite sits at the lens plane; scene objects occlude it and the radial shaft passes AROUND the occluder's silhouette as a halo. Shaft Highlights boosts the resolved shaft intensity at depth-discontinuity edges (occluder boundaries) so these around-the-object streaks create visible highlights on the occluding objects. INDEPENDENT of Shaft Intensity (Intensity controls how much shaft light reaches the screen; Highlights controls where, around occluders, that light concentrates). 0 (the default) = no edge boost (the shaft is the diffuse zoom-blur ray composite); 1.0 = the maximum edge boost (the around-object streaks dominate). Only impacts the shafts - the flare sprite and other categories are unaffected. Same pipeline as the per-light Highlights controls of Virtual Lights."; > = 0.0;
uniform float EFX_AL_ShaftHighlightThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Flare"; ui_label = "Shaft Highlight Threshold"; ui_min = 0.0; ui_max = 0.95; ui_step = 0.01; ui_tooltip = "Minimum brightness of the resolved shaft field required for its around-occluder highlight boost. This qualification is independent of Shaft Highlights (the boost intensity) and Shaft Intensity (the base shaft visibility). 0 disables threshold qualification and preserves the existing result; higher values restrict the edge enhancement to brighter shaft contributions."; > = 0.0;

// Shaft Highlight Depth Bias: the depth where the highlight suppression
// BEGINS. Shaft highlights (the around-occluder streaks) ride at full strength
// on everything nearer than this depth and start fading beyond it - 0.0 (the
// default) fades from the camera plane outward, higher values let the
// highlights extend deeper into the scene before the fade starts (the
// around-occluder streaks are most visually effective close to the lens
// plane). Independent of the Shaft Near Depth Floor (the floor suppresses
// ghosting on sub-floor near content; the bias shapes where the
// around-occluder highlights fade once the floor is satisfied).
uniform float EFX_AL_ShaftHighlightDepthBias < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Flare"; ui_label = "Shaft Highlight Depth Bias"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "The depth where the shaft-highlight suppression begins (normalized linearized depth): highlights ride at full strength up to this depth and fade beyond it. 0.0 (the default) starts the fade from the camera plane; higher values extend the full-strength highlight band deeper into the scene before the fade begins. Same control as the per-light Highlight Depth Bias of Virtual Lights."; > = 0.0;

// Shaft Highlight Depth Falloff: the SPAN of the highlight fade, measured
// from the bias above. The suppression is a smoothstep from (bias) to
// (bias + falloff), so the highlights fade to zero over exactly this depth
// span - 1.0 (the default) completes the fade across the full normalized
// depth range starting at the bias; smaller values concentrate the fade into
// a tight band right after the bias (quick suppression, highlights tightly
// pinned near the camera); larger values stretch the fade so highlights
// survive deeper into the scene. Granular pair with the bias: the bias sets
// WHERE the fade starts, the falloff sets HOW LONG it takes.
uniform float EFX_AL_ShaftHighlightDepthFalloff < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Flare"; ui_label = "Shaft Highlight Depth Falloff"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip = "The span of the shaft-highlight fade, measured from the Depth Bias: the suppression is a smoothstep from (bias) to (bias + falloff), so the highlights fade to zero over exactly this depth span. 1.0 (the default) completes the fade across the full remaining depth range; smaller values concentrate the fade into a tight band right after the bias; larger values stretch the fade so highlights survive deeper. Same control as the per-light Highlight Depth Falloff of Virtual Lights."; > = 1.0;

// Shaft Highlight Spread extends the highlight radius around
// occluder boundaries (simulating sub-surface scattering — the light bleeds
// outward from the sharp occluder edge into a wider halo). At 0 (the
// default) the highlight is tight (the verbatim 1-pixel cross-Sobel edge);
// higher values widen the depth-edge detection kernel so the highlight
// extends farther around the occluder's silhouette. Independent of the
// highlight's magnitude (Shaft Highlights) and softness (Shaft Highlight
// Scattering).
uniform float EFX_AL_ShaftHighlightSpread < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Flare"; ui_label = "Shaft Highlight Spread"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip = "Extends the highlight radius around occluder boundaries (simulating sub-surface scattering: the light bleeds outward from the sharp occluder edge into a wider halo). At 0 (the default) the highlight is tight (a 1-pixel cross-Sobel edge); higher values widen the depth-edge detection kernel so the highlight extends farther around the occluder's silhouette. Only active when Shaft Highlights > 0. Independent of the highlight's magnitude (Shaft Highlights) and softness (Shaft Highlight Scattering). Same kernel law as the per-light Highlight Spread of Virtual Lights."; > = 0.0;

// Shaft Highlight Scattering softens the highlight edges
// (SSS-like diffusion) by widening the edge-detection transition. At 0 (the
// default) the highlight has a hard step (the verbatim saturate(edgeMag*20)
// form — bit-identical); higher values apply a smoothstep with a wider
// transition so the highlight feathers smoothly into the surrounding shaft.
// Only active when Shaft Highlights > 0.
uniform float EFX_AL_ShaftHighlightScattering < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Flare"; ui_label = "Shaft Highlight Scattering"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip = "Softens the highlight edges (SSS-like diffusion) by widening the edge-detection transition. At 0 (the default) the highlight has a hard step; higher values apply a smoothstep with a wider transition so the highlight feathers smoothly into the surrounding shaft. Only active when Shaft Highlights > 0. Same control as the per-light Highlight Scattering of Virtual Lights."; > = 0.0;
uniform float EFX_AL_ShaftHighlightThickness < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Flare"; ui_label = "Shaft Highlight Thickness"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Dilates the shaft-highlight band outward from the occluder's silhouette (the sub-surface-scatter band width): a second, wider depth-edge cross is max'd into the detection, so the full-strength highlight extends up to 3x farther around the occluder while the base cross keeps the crisp detection. Independent of Shaft Highlight Spread (the detection reach) and Shaft Highlight Scattering (the ramp feather). 0 (the default) keeps the exact default band (bit-identical - the dilation fetches never execute); 1.0 is the widest band. Only active when Shaft Highlights > 0. Same kernel law as the per-light Highlight Thickness of Virtual Lights."; > = 0.0;
uniform float EFX_AL_ShaftHighlightOcclusion < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Flare"; ui_label = "Shaft Highlight Occlusion"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Selects which side of the occluder's silhouette the shaft highlights land on (how the highlight interacts with the object's edge and the surrounding environment). 0.5 (the default) keeps the default both-sides band (bit-identical). 1.0 concentrates the highlight on the occluder's own rim - the sub-surface-scatter / rim-light read, the light wrapping onto the object itself. 0.0 moves it to the background side of the silhouette - the bounced-light / light-wrap read, the light collecting on the environment behind the occluder. Intermediate values blend continuously between the two models. Only active when Shaft Highlights > 0. Same control as the per-light Highlight Occlusion of Virtual Lights."; > = 0.5;
uniform float EFX_AL_ShaftHighlightGloss < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Flare"; ui_label = "Shaft Highlight Gloss"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "The energy concentration of the shaft highlights: 0.5 (the default) is the neutral linear concentration (bit-identical); 1.0 tightens the concentration into tight, glossy specular beads at the strongest depth edges (a bounded exponent of 4); 0.0 broadens it into a wide, diffuse bounce wash (an exponent of 0.25). Combine with Shaft Highlight Occlusion 1.0 for the glossy specular rim read, or Occlusion 0.0 with Gloss 0 for the broad bounced-light wash. Only active when Shaft Highlights > 0. Same control as the per-light Highlight Gloss of Virtual Lights."; > = 0.5;
uniform float EFX_AL_ShaftHighlightBloom < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Flare"; ui_label = "Shaft Highlight Bloom"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "The highlight's independent BLOOM lobe: a wide, soft secondary glow AROUND the main highlight band, simulating the highlight's light bouncing off the surface and illuminating its surroundings (bounced surface lighting / light wrap). A far-ring depth probe (up to 5x the detection radius) is shaped into a heavily feathered band at HALF the main band's energy ceiling, landing on the same silhouette side as the Occlusion selection and fading with the same Depth Bias / Depth Falloff suppression - so the glow surrounds the highlight without ever outshining it. 0 (the default) keeps no bloom lobe (bit-identical - the far-ring fetches never execute); 1.0 is the widest, brightest glow. Independent of Shaft Highlight Gloss (the main band's energy concentration) and Shaft Highlight Blur (the main band's spatial diffusion). Only active when Shaft Highlights > 0 - costs 4 extra depth fetches per pixel while engaged. Same kernel law as the per-light Highlight Bloom of Virtual Lights."; > = 0.0;
uniform float EFX_AL_ShaftHighlightBlur < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Flare"; ui_label = "Shaft Highlight Blur"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "The highlight band's independent spatial BLUR: a diagonal ring (up to 3x the detection radius) is averaged with the axial edge response (the 8-neighbor isotropic mean), so the band diffuses like light scattered through a frosted medium - the peak softens and the extent widens (the sub-surface diffusion read). Different from Shaft Highlight Scattering (the intensity-domain ramp feather) and Shaft Highlight Thickness (the full-strength band dilation): Blur softens the band's spatial PROFILE, Scattering softens its intensity transition, Thickness extends it at full strength. 0 (the default) keeps the crisp axial detection (bit-identical - the diagonal fetches never execute); 1.0 is the fullest diffusion. Only active when Shaft Highlights > 0 - costs 4 extra depth fetches per pixel while engaged. Same kernel law as the per-light Highlight Blur of Virtual Lights."; > = 0.0;
uniform float EFX_AL_ShaftOcclusionThickness < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Flare"; ui_label = "Shaft Occlusion Thickness"; ui_min = 0.0; ui_max = 0.25; ui_step = 0.001; ui_tooltip = "Occluder thickness of the Shaft Depth Occlusion gather, in normalized view depth (the same unit the GTAO Occluder Thickness control uses): how far in front of a blocker's visible depth the shared depth-shell contract still counts it. Thin occluders (fences, wires) need a thickness to shadow the shafts at all. The gather auto-activates whenever this thickness is greater than 0 (there is no separate toggle - 0 disables the gather entirely)."; > = 0.02;
uniform float EFX_AL_ShaftOcclusionDensity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Flare"; ui_label = "Shaft Occlusion Density"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip = "Distance falloff of the Shaft Depth Occlusion gather (exponential units): 0 weights every march step uniformly; larger values front-load the accumulation toward the receiver, where the screen-space radial approximation is least wrong (parallax grows toward the source). Active whenever Shaft Occlusion Thickness is greater than 0."; > = 0.5;

// Shaft Response: how strongly the OBJECT-BLOCKING light tracking rays
// (the around-occluder ghosting streaks the Shaft Highlights system boosts)
// react to movement and to the flare's starburst animations (Starburst
// Pulsation, Starburst Flickering, Starburst Range). At 0 (the default) the
// ghosting rays are fully static: the entire modulation block is skipped (a
// uniform-coherent early-out - the sin() phases, the per-pixel phase jitter
// and the curve/scale/boost modulations never run), so nothing reacts to
// camera or light movement, including the starburst animations. As the value
// rises the ghosting gains a believable reactive life: the streaks breathe in
// contrast and reach with the starburst envelope, gain a bounded edge-boost
// swing, and each pixel carries a small interleaved-gradient phase offset so
// neighboring streaks respond slightly out of phase (organic, film-like
// behavior instead of a uniform screen-wide breathing that reads as
// synthetic).
uniform float EFX_AL_ShaftResponse < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Flare"; ui_label = "Shaft Response"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "How strongly the OBJECT-BLOCKING light tracking rays (the around-occluder ghosting streaks) react to movement and to the flare's starburst animations. 0 (the default) = fully static ghosting rays: the entire modulation block is skipped (uniform-coherent early-out), no reaction to camera movement, light movement or the starburst animations. Higher values add a believable reactive response: the streaks breathe in contrast and reach with the starburst envelope, gain a bounded edge-boost swing, and a small per-pixel phase offset keeps neighboring streaks slightly out of phase (organic rather than uniformly synchronized)."; > = 0.0;

// Shaft Near Depth Floor: the depth cutoff for the GHOSTING TRACKING RAYS
// (the around-occluder edge streaks the Shaft Highlights system boosts - the
// ghosting effect generated by objects blocking the flare). Pixels shallower
// than this floor contribute NO ghosting: subtitles, game UI elements and
// near-plane overlays stop tracking the flare, which is this control's
// purpose. The gate EXCLUSIVELY affects the ghosting portion - the diffuse
// shaft rays and the flare sprite are unaffected (and so is the general
// sprite system). Independent of the effect-wide Depth Layer system and
// Override Depth Buffer: the gate samples depth directly through
// EFX_SampleDepth so it works whether or not Override Depth Buffer is
// enabled. 0.0 (the default) disables the gate entirely (bit-identical).
uniform float EFX_AL_ShaftNearDepthFloor < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Flare"; ui_label = "Shaft Near Depth Floor"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip = "The depth cutoff for the GHOSTING TRACKING RAYS ONLY (the around-occluder edge streaks generated by objects blocking the flare - NOT the shaft highlights, the diffuse rays or the flare sprite): pixels shallower than this normalized linearized depth contribute no ghosting, so subtitles, game UI elements and near-plane overlays stop tracking the flare. A fixed 0.02 softness feathers the boundary. 0.0 (the default) disables the gate."; > = 0.0;

uniform int EFX_AL_SpriteTintMode < ui_category = "Lens Flare"; ui_label = "Sprite Tint Mode"; ui_type = "combo"; ui_items = "Natural\0Chroma\0Source\0Warm\0Cold\0Custom\0"; ui_tooltip = "Color mode of the shared flare sprite, resolved through the centralized EchelonFX preset table. Natural applies the sprite's own tailored warm flare glow (the vintage single-coated lens color, the same value the Sprite Tint control defaults to); Chroma couples the tint to the flare-driving light's chromaticity (the combined Ghost + Chapman field's own chroma - the scene's dominant light source in the flare context); Source (the default) keeps the sprite texture's own color (each cell's own RGB); Warm and Cold apply the shared suite-wide golden-warm and cold-morning palette; Custom Tint uses the Sprite Tint color below. The tint reweights the sprite mask per-channel - it never adds light."; > = 2;

uniform float3 EFX_AL_SpriteTint < ui_category = "Lens Flare"; ui_label = "Sprite Tint"; ui_type = "color"; ui_tooltip = "The custom tint applied to the shared flare sprite while Sprite Tint Mode is Custom. Reweights the sprite mask per-channel intensity; never adds light on its own. The default matches the sprite's Natural preset (a warm flare orange), so Custom starts exactly where Natural is."; > = float3(1.0, 0.85, 0.6);

// Sprite CA Visibility: per-feature CA visibility for the FLARE SPRITE ONLY (NOT the
// light shafts). When 0 (the default), no displaced-source CA fetch runs for
// the flare sprite. When > 0, applies the centralized Chromatic Aberration
// group settings (the Implementation / CA Strength / CA Spread / lens shape
// selected in the Chromatic Aberration group) as an ADDITIVE CA delta on the
// flare sprite, scaled by this visibility slider and the local sprite
// presence (the sprite's luminance). The fringe lands only where the flare
// sprite actually contributes. The light shafts are DECOUPLED from this
// slider (the shafts have their own Shaft Intensity / Scale / Curve
// controls) so the sprite CA never bleeds into the shaft composite. Only
// active while Override Chromatic Aberration is enabled (the former Ghost /
// Chapman Application Mode selectors were removed - every category now
// composites via the environmental path unconditionally). The displaced
// samples come from the FLARE BUFFER (the sprite field), not the back
// buffer — the chromatic separation is baked into the sprite itself.
uniform float EFX_AL_SpriteCAVisibility < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Flare"; ui_label = "Sprite CA Visibility"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Per-feature chromatic-aberration visibility for the FLARE SPRITE ONLY (NOT the light shafts - decoupled from the shaft composite). When 0 (the default) no displaced-source CA fetch runs for the flare sprite. When > 0, applies the Chromatic Aberration group settings (Implementation / CA Strength / CA Spread / lens shape - the local Override Chromatic Aberration values or the framework-resolved ones) to the flare sprite as an ADDITIVE CA delta, scaled by this visibility and the local sprite presence (the sprite's luminance). The fringe lands only where the flare sprite actually contributes. The displaced samples come from the FLARE BUFFER (the sprite field), not the back buffer - the chromatic separation is baked into the sprite itself, so subtitle/UI text never carries the sprite pattern and receives no CA fringe from this pathway. Only active while Override Chromatic Aberration is enabled."; > = 0.0;

// The per-frame index. Historically this drove a golden-ratio phase increment
// that decorrelated the streak kernel's Halton-stratified sub-sample positions
// across consecutive frames (the SOTA temporal-decorrelation form for
// Stochastic diffraction kernels). removed that temporal phase from
// the streak kernel — the fixed sub-sample offsets (0.1 / 0.6 / 1.1) are now
// bit-stable across frames, eliminating the high-frequency flicker the
// per-frame phase advancement produced on stationary bright sources. The
// frame-count uniform is retained here and is now reintroduced for the
// optional Lens Vignette: Animation subgroup's first-frame guard — the
// motion-response pass uses it to skip the comparison against the previous
// frame's luma history on the very first frame after activation, so the
// motion metric starts from zero (no warm-up impulse). When the animation is
// disabled (the default), the uniform is unreferenced.
// Per-effect runtime source uniforms (the suite-wide frame-sources contract:
// each effect declares its own hidden source uniforms - ReShade merges nothing;
// bufready_depth is silently dropped on ReShade 5.0+, so EFX_AL_DepthAvailable is
// only the 4.x framework-off fallback - the live depth-presence verdict comes
// from the framework control texture).
uniform float EFX_AL_Timer < source = "timer"; hidden = true; >;
uniform float EFX_AL_FrameTime < source = "frametime"; hidden = true; >;
uniform int   EFX_AL_FrameCount < source = "framecount"; hidden = true; >;
uniform bool  EFX_AL_DepthAvailable < source = "bufready_depth"; hidden = true; >;
// --- Category: Ghost Flares (independently toggleable) ---
uniform int EFX_AL_FlareGhostHeader < ui_type = "radio"; ui_category = "Lens Flare"; ui_label = " "; ui_text = "\nLens Flare: Ghost Flares"; ui_tooltip = "Section label, not a functional control: the settings below configure the Ghost Flares category - the 19-ghost data-driven layout with power-law radial spacing, gradient-disc falloff and the subtractive threshold gate, plus this category's own Flare Sharpness (Star Geometry and Star Rays are shared through the Flare Sprite subgroup). This header is inert and has no effect on the image."; > = 0;

uniform bool EFX_AL_UseLensFlare < ui_category = "Lens Flare"; ui_label = "Enable Ghost Flare"; ui_tooltip = "Toggle the Ghost Flares category: the 19-ghost data-driven layout (threshold-gated displaced samples behind the power-law radial spacing and the gradient-disc falloff, with per-RGB chromatic weights), shaped by this category's own Flare Sharpness (Star Geometry and Star Rays are shared through the Flare Sprite subgroup), and multiplied by the SHARED flare sprite resolved from the combined Ghost + Chapman field. Fully independent of the Chapman Flare and Anamorphic Flares categories - enable any combination. Every ghost is a displaced sample of EXISTING frame content gated by the category's threshold."; > = false;

// The Ghost Application Mode was removed (the Plain/Environmental
// per-category combo). The category now ALWAYS composites via the
// Environmental path: the per-feature Sprite CA displaced-source delta runs
// when the slider is > 0 and the linear-HDR composite-tail CA fringe runs.
// The actual mechanism governing whether flares appear on the screen or the
// environment is the 'Shaft Highlight' setting (the real environmental
// interaction mechanism) plus the lensPresenceMask scoping.

uniform float EFX_AL_GhostSharpness < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Flare"; ui_label = "Flare Sharpness"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "The GHOST category's own Flare Sharpness: shapes the ghost layout's gradient-disc edge (positive = a tighter, crisper disc edge; negative = a more diffuse falloff; 0 = the linear falloff). A bounded redistribution of the flare field - never adds light."; > = 0.0;

uniform float EFX_AL_GhostIntensity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Flare"; ui_label = "Ghost Flare Intensity"; ui_min = 0.0; ui_max = 500.0; ui_step = 0.5; ui_tooltip = "Power of the ghost layout: the chain's final visibility gain, fully decoupled from the Ghost Flare Threshold (the threshold only qualifies which light sources cast ghosts through the normalized qualification ramp; this slider alone scales the ghosts' brightness, the same decoupling the Chapman Intensity and Streak Intensity use). The 0-500 range matches the Chapman and Streak intensity controls so all three flare categories can be boosted independently. 0 suppresses the whole category (the chain's fetches are skipped)."; > = 1.0;

uniform float EFX_AL_GhostThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Flare"; ui_label = "Ghost Flare Threshold"; ui_min = 0.6; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Minimum brightness an object must have to cast a ghost (the subtractive gate max(0, luminance - threshold) applied to every ghost sample). Higher = only the brightest highlights generate ghosts."; > = 0.8;

uniform float EFX_AL_GhostColorBoost < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Flare"; ui_label = "Ghost Flare Color Boost"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip = "Chroma lift for the ghost field: intensifies the ghosts' color separation without raising their overall brightness (the field's luminance is preserved; only the chroma spread around it grows). 0 keeps the ghost field untouched; higher values make the per-channel ghost palette progressively more prominent - useful when the sprite brightness sits low but the ghosts' color identity should still read clearly."; > = 0.0;

// --- Category: Chapman Flare (independently toggleable) ---
uniform int EFX_AL_FlareChapmanHeader < ui_type = "radio"; ui_category = "Lens Flare"; ui_label = " "; ui_text = "\nLens Flare: Chapman Flare"; ui_tooltip = "Section label, not a functional control: the settings below configure the Chapman Flare category - the extrapolating chromatic ghost chain with the halo ring and the per-channel dispersion, plus this category's own Flare Sharpness (Star Geometry and Star Rays are shared through the Flare Sprite subgroup), kept fully separate from the Ghost Flares category. This header is inert and has no effect on the image."; > = 0;

uniform bool EFX_AL_ChapmanEnable < ui_category = "Lens Flare"; ui_label = "Enable Chapman Flare"; ui_tooltip = "Toggle the Chapman Flare category: the Chapman-style chromatic ghost chain around bright sources (the extrapolating axial chain, the halo ring, the per-channel dispersion, the 1/count normalization) sampling the TWO-LEVEL DEFOCUSED pre-gated source field (Chapman Defocus: internal-reflection ghosts are defocused images of the source and the defocus grows with every successive reflection, so each ghost blends from the light field to the 3x-radius heavy field by its chain position - structured sources melt progressively into the soft chromatic blobs real lens ghost chains are made of), shaped by this category's own Flare Sharpness (Star Geometry and Star Rays are shared through the Flare Sprite subgroup), and multiplied by the SHARED flare sprite resolved from the combined Ghost + Chapman field. Fully independent of the Ghost Flares and Anamorphic Flares categories - its toggle gates the chain alone, so the categories can be layered in any combination."; > = false;

// The Chapman Application Mode was removed (the Plain/Environmental
// per-category combo). The category now ALWAYS composites via the
// Environmental path (see the Ghost Application Mode removal note above).

uniform float EFX_AL_ChapmanSharpness < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Flare"; ui_label = "Flare Sharpness"; ui_min = -1.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "The CHAPMAN category's own Flare Sharpness: scales the per-channel spectral spread of the whole chain (the ghost chain and the halo ring displace each channel by the Chapman Dispersion scaled by exp2 of the negated value). Positive = the channels converge (a tighter, crisper flare); negative = the channels disperse farther (a softer, more spectral flare); 0 = the nominal dispersion. A bounded redistribution - never adds light."; > = 0.0;

uniform float EFX_AL_ChapmanThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Flare"; ui_label = "Chapman Threshold"; ui_min = 0.7; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "The Chapman Threshold: the brightness QUALIFICATION for Chapman ghost generation - which light sources, based on brightness, may cast Chapman lenses. The gate is a normalized ramp (a pure-white source passes fully at every threshold position), so the threshold never dims the lenses themselves: their visibility is governed by the Chapman Intensity alone. 1.0 admits only pure-white sources."; > = 0.9;

uniform float EFX_AL_ChapmanIntensity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Flare"; ui_label = "Chapman Intensity"; ui_min = 0.0; ui_max = 500.0; ui_step = 0.5; ui_tooltip = "The chain's final visibility gain, fully decoupled from the Chapman Threshold (the threshold qualifies which light sources may cast Chapman ghosts; this slider alone scales how visible the Chapman lenses are). 0 suppresses the category entirely (its passes skip their work). Higher values give a more prominent, luminous Chapman flare."; > = 10.0;

uniform int EFX_AL_ChapmanCount < __UNIFORM_SLIDER_INT1 ui_category = "Lens Flare"; ui_label = "Chapman Count"; ui_min = 1; ui_max = 20; ui_step = 1; ui_tooltip = "Number of ghost replicas in the chain (1-20). The chain (halo included) is normalized by 1/count, so every ghost contributes an equal share."; > = 15;

uniform float EFX_AL_ChapmanDispersal < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Flare"; ui_label = "Chapman Dispersal"; ui_min = 0.25; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Distance between successive ghosts: each replica sits Dispersal * j of the way from the pixel toward the screen center, extrapolating past it for j * Dispersal > 1 (the mirrored-ghost chain)."; > = 0.25;

uniform float EFX_AL_ChapmanHaloSize < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Flare"; ui_label = "Chapman Halo Size"; ui_min = 0.2; ui_max = 0.8; ui_step = 0.05; ui_tooltip = "The Chapman Halo Size: displacement of the curved halo sample toward the screen center, chromatically weighted at 2.5x the ghost dispersion (the halo geometry, zero-vector guarded)."; > = 0.45;

uniform float EFX_AL_ChapmanDefocus < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Flare"; ui_label = "Chapman Defocus"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "The defocus of the Chapman chain's source field: internal-reflection ghosts are DEFOCUSED images of the light source and the defocus grows with every successive reflection (each lands farther from the sensor's focal plane), so the chain samples a two-level defocused pre-gated source field - a two-ring disc blur at this slider's radius (up to 36 px at 1080p) forms the light field and a 3x-radius heavy field finishes the melt; each ghost blends light to heavy by its chain position while the halo ring reads the heavy field alone. Standard point sources bead normally, while extended structure (a neon sign's letters) may show through the first ghost or two and then melts progressively into the soft chromatic blobs real lens ghost chains are made of. 0 = the sharp (no defocus) source; 1 = the strongest defocus."; > = 0.5;

uniform float3 EFX_AL_ChapmanDispersion < __UNIFORM_SLIDER_FLOAT3 ui_category = "Lens Flare"; ui_label = "Chapman Dispersion"; ui_min = -0.5; ui_max = 0.5; ui_tooltip = "Per-RGB displacement of each ghost's channel assembly - spectral fringing like real uncorrected lens elements. The halo ring uses the same values at 2.5x; both scale with the category's Flare Sharpness. Same three values = achromatic ghosts."; > = float3(0.0, 0.01, 0.02);

// --- Category: Anamorphic Flares (independently toggleable) ---
uniform int EFX_AL_FlareAnamorphicHeader < ui_type = "radio"; ui_category = "Lens Flare"; ui_label = " "; ui_text = "\nLens Flare: Anamorphic Flare"; ui_tooltip = "Section label, not a functional control: the settings below configure the Anamorphic Flares category - rebuilt on the Diffraction Spike foundation (the analytic sinc diffraction kernel of a rectangular/slit aperture, the soft-bounded sinc radial envelope, the chromatic ringing with per-channel spectral phase). This header is inert and has no effect on the image."; > = 0;

uniform bool EFX_AL_UseAnamorphic < ui_category = "Lens Flare"; ui_label = "Enable Anamorphic Flare"; ui_tooltip = "Toggle the Anamorphic Flares category: the authentic anamorphic lens flare - the characteristic horizontal luminous streak that emerges when intense light interacts with the cylindrical optical elements and coatings of an anamorphic lens. Rebuilt on the Diffraction Spike foundation: the Sobol-jitter-averaged sinc diffraction kernel, squared and per-channel DC-normalized over a twenty-pair bilateral tap grid (the kernel weights sum to the fixed internal-reflection gain; the doubled grid halves every tap gap so the streak reads as one continuous line), shaped by the soft-knee width, the soft-bounded sinc envelope, the chromatic ringing with per-channel spectral phase, the anamorphic axis stretch, the spike rotation and the blade count. No Star Geometry, no Star Rays - the streak cross-section is consolidated into Streak Sharpness. Fully independent of the Ghost Flare and Chapman Flares categories."; > = false;

// The Anamorphic Application Mode was removed (the
// Plain/Environmental per-category combo). The category now ALWAYS composites
// via the Environmental path: the Anamorphic CA Visibility streak-axis phase
// offset is baked into the streak deposits themselves (per-channel axis-
// direction phase offset in EFX_AL_AnamStreakPS, which also carries the
// Streak Ringing / Streak Spectral integration into Anamorphic CA
// Visibility), and the linear-HDR composite-tail CA fringe runs.

uniform float EFX_AL_AnamorphicSourceThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Flare"; ui_label = "Streak Threshold"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.02; ui_tooltip = "The bright-source gate: a hue-preserving per-channel excess gate (smoothstepped) so only bright light sources feed the streak and the streak color keeps the source's own hue. The gate carries a 0.85 effective floor with an adaptive ramp: at ANY slider position, scene content at or below 0.85 can never spawn streaks; the ramp width adapts to the remaining headroom so a pure-white source always saturates the gate exactly, and the slider's live range scales the cutoff from the 0.85 floor (permissive) up to only the purest white sources."; > = 0.6;

uniform float EFX_AL_AnamorphicSourceSize < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Flare"; ui_label = "Streak Source Size"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip = "Dimensions of the light sources that cast the streaks: a bounded 8-direction disc dilation of the threshold-gated source field, isotropic in pixels (0 = the pixel itself is the source; 1 = a ~20 px source across at 1080p; 2 = a ~40 px source for large, prominent light sources). Bigger sources produce a thicker, brighter streak core."; > = 0.3;

uniform float EFX_AL_AnamorphicIntensity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Flare"; ui_label = "Streak Intensity"; ui_min = 0.0; ui_max = 500.0; ui_step = 0.05; ui_tooltip = "The streak's visibility gain, fully decoupled from the Streak Threshold (the threshold qualifies which light sources may cast streaks; this slider alone scales how visible the streaks are - the same separation the Chapman Intensity has from the Chapman Threshold). 0 suppresses the category entirely (the streak field stays alive for the diagnostic views). The 0-500 range matches the Ghost Flare Intensity and Chapman Intensity controls so all three flare categories can be boosted independently."; > = 1.0;

uniform float EFX_AL_AnamorphicRatio < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Flare"; ui_label = "Streak Ratio"; ui_min = -12.0; ui_max = 12.0; ui_step = 0.02; ui_tooltip = "The streak compaction and stretch: positive stretches the streak along its axis (a longer, more elongated streak); negative COMPACTS the tap deposits along the streak so the individual flare shapes merge into one continuous line instead of a series of dashes. At 0 the shapes sit close with a slight gap; negative values bring them closer for continuity. Increasing the Streak Length (which spreads the tap deposits apart) can be compensated by lowering this value below -2 to keep the flare shapes closely grouped. 0 = the natural spacing (the default). Positive values up to 12 extend the stretch further for very elongated streaks."; > = 0.0;

uniform float EFX_AL_AnamorphicLength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Flare"; ui_label = "Streak Length"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.01; ui_tooltip = "The streak length (the soft-bounded sinc radial envelope scale, on an exp2 law exp2(10 - 10*Length)). 0 = the narrowest resolvable streak; 1 = the full 1/r falloff that extends the streak across the screen. Values beyond 1.0 extend the tap span's cap proportionally for a longer visible streak (up to a ~3900 px reach at 1080p at the 4.0 maximum) while the envelope flattens toward its widest falloff."; > = 1.0;

uniform float EFX_AL_AnamorphicWidth < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Flare"; ui_label = "Streak Width"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.01; ui_tooltip = "The streak width / soft-knee: a soft-knee on the sinc argument effective radius. 0 = the natural asymptotic radius (sharp, well-formed streak); higher values produce a blurrier, wider streak. The cross-section pass bridges consecutive tap deposits along the streak with a span-matched horizontal Gaussian so the flare shapes compact into one continuous streak. Values above 1.0 extend the tap span's cap for a longer, wider reach."; > = 0.0;

uniform float EFX_AL_AnamorphicHeight < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Flare"; ui_label = "Streak Height"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.01; ui_tooltip = "The vertical thickness of the anamorphic streak. 0 = the thinnest resolvable streak (a razor-thin line); higher values thicken the streak vertically, producing a broader, more visible bar. Scales the cross-section pass's vertical Gaussian radius directly. At the default 0 the streak is at its thinnest (the cross-section radius comes from Streak Stretch alone)."; > = 0.0;

uniform float EFX_AL_StreakNearDepthFloor < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Flare"; ui_label = "Streak Near Depth Floor"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip = "The ANAMORPHIC-ONLY near-depth floor: the normalized linearized depth (0 = near plane, 1 = far plane / sky) below which light sources are suppressed from casting anamorphic streaks. Independent of the effect-wide Depth Layer system and Override Depth Buffer - this gate samples depth directly, so the culling works whether or not Override Depth Buffer is enabled. Near lights and subtitle text (near-depth UI) never spawn streaks while the Ghost and Chapman flares are unaffected. 0 (the default) disables the gate entirely (no depth fetch); raise it to cull near sources (e.g. 0.3 suppresses everything in the nearest third of depth). A fixed 0.02 softness feathers the boundary so the gate never shows as a visible edge."; > = 0.0;

uniform float EFX_AL_AnamorphicSharpness < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Flare"; ui_label = "Streak Stretch"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Controls the horizontal stretching of individual bokeh shapes along the streak axis. Higher values stretch each bokeh deposit further horizontally until they blend together into a seamless, continuous streak; lower values keep the bokeh shapes more compact and distinct. Also governs the sinc-argument frequency (exp2(3.5 + 2*Stretch), ~11..45), matched to the forward pass's sampling grid (the forward pass samples the analytic kernel at twenty tap pairs with a 3-sub-sample Sobol jitter average, so the frequency maps to the grid). Higher = a tighter, harder streak core; lower = a softer, broader streak. Also governs the streak cross-section thickness on BOTH axes: the cross-section pass's vertical Gaussian and the wider horizontal continuity bridge both scale inversely with Stretch, so a sharp kernel yields a razor-thin core and a soft kernel a thicker, softer bar."; > = 0.75;

uniform int EFX_AL_AnamorphicStreaks < __UNIFORM_SLIDER_INT1 ui_category = "Lens Flare"; ui_label = "Streak Count"; ui_min = 1; ui_max = 16; ui_step = 1; ui_tooltip = "The number of diffraction blades. 1 = a single horizontal streak (the classic anamorphic look); each additional blade adds a distinct line at an evenly-spaced angle over the half circle (2 = a cross, 3+ = a star/cross pattern; 6 = the classic cinema 6-ray star, 8 = the 8-ray star, 16 = the dense 16-ray star; every blade is a full bilateral line, so N blades produce N distinct lines rather than N/2). The blade amplitudes are DC-normalized over the active set."; > = 1;

uniform float EFX_AL_AnamorphicRotation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Flare"; ui_label = "Streak Rotation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "The spike axis angle: rotates the streak direction (Rotation * TAU). 0 = horizontal (the classic anamorphic look); 0.25 = vertical; 0.5 = horizontal (opposite); 0.75 = vertical (opposite). The rotation spins the whole pattern, with the blade lines at even PI / blades steps over the half circle (every blade is a full bilateral line, so the half-circle spacing makes each count a distinct line set)."; > = 0.0;
uniform float EFX_AL_AnamorphicBlend < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Flare"; ui_label = "Streak Blend"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Blends the anamorphic streak's shapes together WITHOUT altering their positions: the tap deposits stay exactly where the forward diffraction convolution placed them; the cross-section pass's along-axis bridge widens with this slider so the space between the deposits fills smoothly and the individual shapes merge into one seamless, continuous streak. 0 (the default) keeps the standard bridging; 1.0 maximizes the blend for the classic unbroken anamorphic bar. The streak's vertical cross-section (its thickness) is untouched - the blend only fills along the streak's length - and the fixed kernel normalization keeps the streak's brightness constant while the shapes merge."; > = 0.0;

// Streak Ringing (EFX_AL_AnamorphicRinging) and Streak Spectral
// (EFX_AL_AnamorphicSpectral) were REMOVED. Their functionality is now
// integrated into the Anamorphic CA Visibility setting as part of the
// additive CA effects: the concentric intensity ringing frequency (the
// former Ringing) and the per-channel spectral phase offset (the former
// Spectral) are both driven by EFX_AL_AnamorphicCAVisibility inside
// EFX_AL_AnamStreakPS. The chromatic ringing component is the chromatic CA
// effect, and the spectral phase offset is the per-channel chromatic
// separation the CA visibility controls — the two are unified under the
// single Anamorphic CA Visibility slider.

uniform int EFX_AL_AnamorphicTintMode < ui_category = "Lens Flare"; ui_label = "Streak Tint Mode"; ui_type = "combo"; ui_items = "Natural\0Chroma\0Source\0Warm\0Cold\0Custom\0"; ui_tooltip = "Chroma of the streak (the color mode), resolved through the centralized EchelonFX preset table. Natural (the default) is the classic cool anamorphic blue (the multi-layer coating wavelength response); Chroma couples the tint to the streak's own gathered light chroma (the dominant light source driving the streak - unlike Source, which keeps the gated source's own hue, Chroma follows the dominant light's chromaticity); Source keeps the gated source's own hue (the hue-preserving gate output); Warm is the warm halide variant of vintage single-coated lenses (the shared suite-wide Warm palette); Cold the shared cold-morning palette; Custom Tint uses the Streak Tint color below. The tint only reweights the streak per-channel intensity - it never adds light."; > = 0;

uniform float3 EFX_AL_AnamorphicTint < ui_category = "Lens Flare"; ui_label = "Streak Tint"; ui_type = "color"; ui_tooltip = "The custom streak tint used when Streak Tint Mode is Custom (a saturated anamorphic blue by default). Reweights the streak per-channel intensity; never adds light on its own."; > = float3(0.137, 0.216, 1.0);

// Anamorphic CA Visibility: per-feature CA
// visibility for the anamorphic streak. When 0 (the default), no streak-axis
// CA runs for the anamorphic streak. When > 0, applies the centralized
// Chromatic Aberration group settings (the Implementation / CA Strength /
// CA Spread / lens shape — either the local Override Chromatic Aberration
// values or the framework-resolved values) to the anamorphic streak as an
// ADDITIVE CA enhancement baked into the streak deposits themselves (per-
// channel axis-direction phase offset along the streak axis), scaled by
// this visibility slider and the streak's local presence (the streak
// magnitude channel the streak pass publishes in the flare buffer's alpha).
// The former Streak Ringing (the concentric intensity modulation
// frequency) and Streak Spectral (the per-channel spectral phase offset)
// sliders are now BOTH driven by this single Anamorphic CA Visibility
// setting: the chromatic ringing frequency and the per-channel spectral
// phase shift are folded into the additive CA effects as the chromatic
// ringing component of the streak's CA. Only active when Override
// Chromatic Aberration is enabled.
uniform float EFX_AL_AnamorphicCAVisibility < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Flare"; ui_label = "Anamorphic CA Visibility"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Per-feature chromatic-aberration visibility for the anamorphic streak. When 0 (the default) no streak-axis CA runs for the streak. When > 0, applies the Chromatic Aberration group settings (Implementation / CA Strength / CA Spread / lens shape - the local Override Chromatic Aberration values or the framework-resolved ones) to the anamorphic streak as an ADDITIVE CA enhancement baked into the streak deposits (per-channel axis-direction phase offset along the streak axis), scaled by this visibility and the streak's local presence (the streak magnitude channel published in the flare buffer's alpha). It also drives the streak's chromatic ringing frequency and per-channel spectral phase offset as the chromatic ringing component of the streak's CA. The fringe lands only where the streak actually contributes. Only active while Override Chromatic Aberration is enabled."; > = 0.0;

uniform bool EFX_AL_AnamorphicDaytimeBypass < ui_category = "Lens Flare"; ui_label = "Daytime Bypass"; ui_tooltip = "When enabled, anamorphic flares are efficiently bypassed during bright daytime scenes. The system monitors overall screen brightness via a 5-point cross sampler and automatically disables flares when the scene is bright enough that they would be invisible. When the scene darkens (nighttime or dark interiors), flares resume rendering. A smooth transition band between the Daytime and Nighttime thresholds (a static brightness ramp, not a stateful hysteresis) keeps the switch free of popping at the transition."; > = false;
uniform float EFX_AL_AnamorphicDaytimeThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Flare"; ui_label = "Daytime Threshold"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "The average scene brightness above which anamorphic flares are bypassed (daytime detection). Scenes brighter than this threshold will not render anamorphic streaks. The band between this and the Nighttime Threshold is a static ramp (equal or inverted values are clamped into a finite, monotone ramp)."; > = 0.6;
uniform float EFX_AL_AnamorphicNighttimeThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Flare"; ui_label = "Nighttime Threshold"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "The average scene brightness below which anamorphic flares resume (nighttime detection). Forms a smooth transition band with the Daytime Threshold. Must be lower than the Daytime Threshold (equal or inverted values are clamped into a finite, monotone ramp)."; > = 0.4;

// ---------------------------------------------------------------------------
// 4. Lens Vignette (the adaptive optical vignette: the mechanical
//    lens-barrel and cosine-fourth sensor falloff models, the 0-based
//    independent per-side reach shaping, the Shape oval-to-rounded-
//    rectangle metric transition with Radius-governed corner curvature,
//    and the bidirectional adaptive response to the Lens Dirt and Lens
//    Flare effects; the ReGrade mechanical/cosine-fourth model lineage;
//    the former Mouse Tracking clear zone was removed with its subgroup)
// ---------------------------------------------------------------------------
uniform bool EFX_AL_UseVignette < ui_category = "Lens Vignette"; ui_label = "Enable Lens Vignette"; ui_tooltip = "Toggle the Lens Vignette: the optical edge falloff of a real camera lens, layered between the dirt pathways and the flare composite. Two physically distinct components (the Vignette Model selector): the MECHANICAL vignette (the lens barrel occludes off-axis scene light at wide angles - a linear transmission ramp that reaches full darkening at the Radius) and the SENSOR vignette (the cosine-fourth law: illumination on the sensor plane falls with the fourth power of the cosine of the incident angle - a smooth never-zero falloff). Combined multiplies both. The falloff is adaptive: it responds to the Lens Dirt and Lens Flare effects (the Adaptive Response sliders below), the flare composite lands ON TOP of the vignetted image (internal reflections are not subject to the scene-side mechanical occlusion, so streaks and ghosts punch through the darkened corners), and the four per-side sliders (a 0-based reach: 0 = no darkening from that edge, 1.0 = the neutral shared falloff, above 1.0 = the darkening extends further inward) shape each edge independently for asymmetric falloff, while the Shape slider transitions the vignette between the oval and a rounded-rectangle form whose corner curvature follows the Radius. When off, or the master Enable is off, or Strength is 0, the whole computation is bypassed (the vignette factor short-circuits to exactly 1 and nothing is fetched). Pure multiplicative attenuation of existing light - it never adds light.";  ui_category_closed = 1;> = false;

uniform int EFX_AL_VignetteModel < ui_category = "Lens Vignette"; ui_label = "Vignette Model"; ui_type = "combo"; ui_items = "Mechanical (Lens Barrel)\0Sensor (Cosine-Fourth)\0Combined\0"; ui_tooltip = "The optical model behind the falloff. Mechanical (Lens Barrel): the barrel's physical occlusion of off-axis rays - a linear transmission ramp, 1 inside the inner radius, reaching its floor at the Radius, transition width set by Softness. Sensor (Cosine-Fourth): the sensor-plane irradiance law - brightness falls as cos^4 of the incident angle, implemented as the smooth (1 + r^2)^-2 falloff that never reaches zero. Combined multiplies both (the physically complete lens). All three consume the same Radius/Softness/Shape controls and the same Strength master."; > = 2;

uniform float EFX_AL_VignetteStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Vignette"; ui_label = "Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Master vignette strength: how far the model's corner falloff is allowed to darken the frame. 0 disables the vignette entirely (the computation is bypassed); 1 applies the selected model's full falloff at the corners (at the default Radius the Combined model's raw corner value reaches full darkening - the mechanical term closes completely and the sensor term alone would read near 0.11 - a heavy cinematic vignette); intermediate values lerp the transmission. The Adaptive Response sliders below modulate the darkening further (dirt scatter and flare glare lift the falloff locally); they act on the darkening this slider permits."; > = 0.5;

uniform float EFX_AL_VignetteRadius < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Vignette"; ui_label = "Radius"; ui_min = 0.1; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "The vignette's reach. Oval form (Shape 0): the reach on the corner-normalized radial metric (the metric equals exactly 1.0 at the screen corners for every aspect ratio, so a circle in this metric is an ellipse touching all four edges) - Mechanical: the outer radius where the darkening completes (the ramp starts Softness earlier); Sensor: scales the cosine-fourth falloff (smaller radius = the falloff starts nearer the center); lower values pull the vignette inward from the corners. Rounded-rectangle form (Shape above 0): the clear rectangle's size AND its corner curvature - a smaller Radius is a smaller clear rectangle with sharper corners; toward 1.0 the clear area grows and the corners round progressively toward the oval appearance."; > = 0.7;

uniform float EFX_AL_VignetteSoftness < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Vignette"; ui_label = "Softness"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Width of the mechanical falloff transition as a fraction of the Radius: 0 is a hard edge exactly at the Radius (the transition width floor guards the division), 1 spreads the ramp across the whole reach from the screen center. The sensor (cosine-fourth) component is smooth by construction and reads this control only through the Combined model's mechanical term."; > = 0.6;

uniform float EFX_AL_VignetteShape < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Vignette"; ui_label = "Shape"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "The vignette's boundary form: transitions the falloff metric between the OVAL (0, the default - the aspect-corrected ellipse that touches all four edges evenly) and the ROUNDED RECTANGLE (1 - the clear area takes a rectangular form whose corner curvature is governed by the Radius and Corner Radius sliders). Intermediate values blend the two boundary forms. Asymmetric shaping is handled by the four per-side sliders below."; > = 0.0;

uniform float EFX_AL_VignetteCornerRadius < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Vignette"; ui_label = "Corner Radius"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "The corner curvature of the rounded-rectangle form (active when Shape is above 0): 0 = sharp box corners (a hard rectangular clear area with no rounding); 1 = fully rounded corners (the default, matching the Radius-driven curvature - the rectangle transitions toward the oval appearance). Intermediate values blend between the sharp box and the fully rounded rectangle, giving independent control over the corner tightness separate from the clear-area size. Ignored by the oval form (Shape 0)."; > = 1.0;

uniform float EFX_AL_VignetteSideLeft < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Vignette"; ui_label = "Left Side"; ui_min = 0.0; ui_max = 3.0; ui_step = 0.01; ui_tooltip = "The LEFT edge's own vignette reach on the shared 0-based scale: 0 = no darkening from the left edge at all (the vignette is invisible there); 1.0 = the neutral shared falloff (the default); values above 1.0 extend the darkening further inward from the left edge (a more visible vignette on that side). Composes with the other three sides into one continuous falloff - set all four to the same value for a synchronized reach on every side."; > = 1.0;

uniform float EFX_AL_VignetteSideRight < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Vignette"; ui_label = "Right Side"; ui_min = 0.0; ui_max = 3.0; ui_step = 0.01; ui_tooltip = "The RIGHT edge's own vignette reach on the shared 0-based scale: 0 = no darkening from the right edge at all (the vignette is invisible there); 1.0 = the neutral shared falloff (the default); values above 1.0 extend the darkening further inward from the right edge (a more visible vignette on that side). Composes with the other three sides into one continuous falloff - set all four to the same value for a synchronized reach on every side."; > = 1.0;

uniform float EFX_AL_VignetteSideTop < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Vignette"; ui_label = "Top Side"; ui_min = 0.0; ui_max = 3.0; ui_step = 0.01; ui_tooltip = "The TOP edge's own vignette reach on the shared 0-based scale: 0 = no darkening from the top edge at all (the vignette is invisible there); 1.0 = the neutral shared falloff (the default); values above 1.0 move the vignette further DOWNWARD from the top edge (a more visible vignette on that side). Composes with the other three sides into one continuous falloff - set all four to the same value for a synchronized reach on every side."; > = 1.0;

uniform float EFX_AL_VignetteSideBottom < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Vignette"; ui_label = "Bottom Side"; ui_min = 0.0; ui_max = 3.0; ui_step = 0.01; ui_tooltip = "The BOTTOM edge's own vignette reach on the shared 0-based scale: 0 = no darkening from the bottom edge at all (the vignette is invisible there); 1.0 = the neutral shared falloff (the default); values above 1.0 shift the vignette further UPWARD from the bottom edge (a more visible vignette on that side). Composes with the other three sides into one continuous falloff - set all four to the same value for a synchronized reach on every side."; > = 1.0;

uniform int EFX_AL_VignetteResponseHeader < ui_type = "radio"; ui_category = "Lens Vignette"; ui_label = " "; ui_text = "\nLens Vignette: Adaptive Response"; ui_tooltip = "Section label, not a functional control: the settings below couple the vignette to the other Lens features so the three effects interact with one another when each is activated. This header is inert and has no effect on the image."; > = 0;

uniform float EFX_AL_VignetteDirtResponse < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Vignette"; ui_label = "Lens Dirt Response"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "How much grime presence lifts the vignette locally (the Lens Vignette's response to the Lens Dirt effects; requires a dirt pathway to be enabled to have any effect): dirt on the lens scatters a fraction of the light the barrel occludes back toward the sensor, so where the fetched dirt patterns are heavy the mechanical darkening reads shallower (the scatter fills the shadow). At the same time the vignette multiplies the dirt-carrying image BEFORE the flare composite, so grime in the corners reads heavier inside the darkened rim - the interaction is bidirectional. 0 = the vignette ignores the dirt entirely."; > = 0.5;

uniform float EFX_AL_VignetteFlareResponse < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Vignette"; ui_label = "Lens Flare Response"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "How much flare brightness lifts the vignette locally (the Lens Vignette's response to the Lens Flare effects; requires a flare category to be enabled to have any effect): intense internal-reflection glare raises the whole exposure of the corner it floods, so the model's falloff reads shallower where the diffused flare field is bright. At the same time the flare composite lands ON TOP of the vignetted image (internal reflections are generated inside the barrel, past the mechanical occlusion of scene light), so streaks and ghosts punch through the darkened corners at full strength - the interaction is bidirectional. 0 = the vignette ignores the flare entirely."; > = 0.5;

uniform int EFX_AL_VignetteAnimHeader < ui_type = "radio"; ui_category = "Lens Vignette"; ui_label = " "; ui_text = "\nLens Vignette: Animation"; ui_tooltip = "Section label for the vignette animation controls. When enabled, a temporal low-resolution scene-motion detector adapts the vignette to movement. Stationary scenes retain the selected Radius and Softness; faster motion contracts the vignette radius and makes its falloff more defined."; > = 0;

uniform bool EFX_AL_UseVignetteAnimation < ui_category = "Lens Vignette"; ui_label = "Enable Lens Vignette Animation"; ui_tooltip = "When enabled, a temporal low-resolution scene-motion detector adapts the vignette to movement. Stationary scenes retain the selected Radius and Softness; faster motion contracts the vignette radius and makes its falloff more defined. Disabled by default: the vignette is a pure function of the sliders and the adaptive Dirt/Flare response."; > = false;

uniform float EFX_AL_VignetteAnimSpeed < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Vignette"; ui_label = "Motion Adaptation Speed"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip = "The temporal adaptation rate of the motion detector. Higher values react faster to scene motion; lower values produce a smoother, more delayed response. 0.5 is the balanced default."; > = 0.5;

uniform float EFX_AL_VignetteAnimShape < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Vignette"; ui_label = "Radius Response"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "How strongly scene motion contracts the vignette radius. 0 = no radius change (the radius stays at the slider value regardless of motion); 1.0 = maximum contraction (up to 30%% radius reduction at full motion)."; > = 0.5;

uniform float EFX_AL_VignetteAnimSoftness < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Vignette"; ui_label = "Softness Response"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "How strongly scene motion tightens the vignette falloff. 0 = no softness change; 1.0 = maximum tightening (up to 75%% softness reduction at full motion, producing a harder edge during fast motion)."; > = 0.5;

// Vignette CA Visibility (a STANDALONE setting in the
// Lens Vignette group, NOT in any Animation subgroup). The per-feature CA
// visibility for the lens vignette: when 0 (the default) no vignette CA runs;
// when > 0 the centralized CA group settings (Implementation / CA Strength /
// CA Spread) apply as an ADDITIVE CA enhancement baked into the vignette
// transmission factor itself (per-channel radial metrics — the chromatic
// separation is part of the vignette darkening, not a displaced-source
// back-buffer fetch, so subtitle/UI text never receives a vignette CA
// fringe), scaled by this visibility slider and the local vignette darkening
// (the (1 - transmission) signal the vignette produces). Only active when
// Enable Lens Vignette is on AND Override Chromatic Aberration is enabled —
// the toggle gate guarantees the fringe never runs for a disabled vignette,
// and the presence signal confines the fringe to the darkened region (the
// corners and edges the vignette actually attenuates).
uniform float EFX_AL_VignetteCAVisibility < __UNIFORM_SLIDER_FLOAT1 ui_category = "Lens Vignette"; ui_label = "Vignette CA Visibility"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Per-feature chromatic-aberration visibility for the lens vignette. When 0 (the default) no vignette CA runs. When > 0, applies the Chromatic Aberration group settings (Implementation / CA Strength / CA Spread / lens shape - the local Override Chromatic Aberration values or the framework-resolved ones) to the vignette-darkened region as an ADDITIVE CA enhancement baked into the vignette transmission factor itself (per-channel radial metrics, not a displaced-source back-buffer fetch, so subtitle/UI text never receives a vignette CA fringe), scaled by this visibility and the local vignette darkening (the (1 - transmission) signal the vignette produces). The fringe lands only where the vignette actually darkens the image. Only active when Enable Lens Vignette is on and Override Chromatic Aberration is enabled - the toggle gate suppresses the CA for a disabled vignette."; > = 0.0;

// ---------------------------------------------------------------------------
// 5. Blending (centralized EchelonFX blending + standardized local override)
// ---------------------------------------------------------------------------
uniform bool EFX_AL_OverrideBlend < ui_category = "Blending"; ui_category_toggle = 1; ui_label = "Override Blending Mode"; ui_tooltip = "When enabled, uses its own Blend Mode and Opacity, restricted to the areas or regions where the lens effects are active (the lens presence gates the blend exactly like the effect itself). Blending is implicitly active for this effect regardless of the framework's Blending settings.";  ui_category_closed = 1;> = false;
uniform int EFX_AL_Blend < ui_category = "Blending"; ui_label = "Blend Mode"; ui_type = "combo"; ui_items = "Normal\0Add\0Screen\0Multiply\0Overlay\0Soft Light\0Hard Light\0Difference\0Lighten\0Darken\0Color Dodge\0Color Burn\0Exclusion\0Hue\0Saturation\0Color\0Luminosity\0Linear Burn\0Linear Dodge\0Vivid Light\0Linear Light\0Pin Light\0Hard Mix\0"; ui_tooltip = "Composite method for the optical layer (the combined dirt, flare and streak contributions). Normal composites the layer through the effect's own regional composition; Add through Darken are the classic per-channel blends; Color Dodge through Hard Mix extend the set with the Photoshop-style separable equations and the W3C non-separable Hue/Saturation/Color/Luminosity modes. No blend mode generates additional luminous energy - the optical layer is a modulation/redistribution of existing signal."; > = 0;
uniform float EFX_AL_Opacity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Blending"; ui_label = "Opacity"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Final mix between the game image and the composited optical result."; > = 1.0;

// Film Grain group (Override toggle first; the local grain rides this effect's
// own output inside its region while ON - the framework's global full-screen
// grain pass covers the frame while OFF).
uniform bool EFX_AL_OverrideGrain < ui_category = "Film Grain"; ui_category_toggle = 1; ui_label = "Override Film Grain"; ui_tooltip = "When enabled, this effect applies its own film grain (the settings below) restricted to the areas or regions where the lens effects are active, layered on top of the framework's global full-screen grain pass. When disabled, no local grain is applied here and the frame inherits the framework's global Film Grain settings.";  ui_category_closed = 1;> = false;
uniform int EFX_AL_Grain < ui_category = "Film Grain"; ui_label = "Implementation"; ui_type = "combo"; ui_items = "None\0Emulsion\0Digital Sensor\0Energy Conservative\0Rotated Perlin\0Gaussian Multiplicative\0Density Perlin\0Quantized Halide\0Simplex Gradient\0Correlated Grain\0"; ui_tooltip = "LOCAL grain synthesis method, active only when Override Film Grain is enabled: Emulsion (value-noise cells), Digital Sensor (gaussians), Energy Conservative (white noise), Rotated Perlin fields, Gaussian Multiplicative gain, Density Perlin, Quantized Halide, Simplex Gradient. The same generators the framework's Film Grain Implementation routes to."; > = 0;
uniform float EFX_AL_GrainAmount < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Film Grain Amount"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "LOCAL override of the framework's Film Grain Amount - only active when Override Film Grain is enabled. Strength of the grain (0 bypasses before any noise evaluation)."; > = 0.0;
uniform float EFX_AL_GrainSize < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Film Grain Size"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.05; ui_tooltip = "LOCAL override of the framework's Film Grain Size - only active when Override Film Grain is enabled. Grain cell size in pixels."; > = 1.0;
uniform float EFX_AL_GrainAnchor < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Anchor"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "LOCAL override of the framework's Grain Anchor - only active when Override Film Grain is enabled. The luminance the grain response is centered on."; > = 0.18;
uniform float EFX_AL_GrainShadowReach < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Shadow Reach"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "LOCAL override of the framework's Grain Shadow Reach - only active when Override Film Grain is enabled. How far below the anchor the grain response fades out."; > = 0.18;
uniform float EFX_AL_GrainHighlightReach < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Highlight Reach"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "LOCAL override of the framework's Grain Highlight Reach - only active when Override Film Grain is enabled. How far above the anchor the grain response fades out."; > = 0.5;
uniform float EFX_AL_GrainDecorrelation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Color Decorrelation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "LOCAL override of the framework's Grain Color Decorrelation - only active when Override Film Grain is enabled. Mix between monochrome grain and independent per-channel dye-layer grain."; > = 0.0;

// ---------------------------------------------------------------------------
// 6. Depth Buffer (centralized; the optical features are depth-independent by default)
// ---------------------------------------------------------------------------
uniform bool EFX_AL_OverrideDepth < ui_category = "Depth Buffer"; ui_category_toggle = 1; ui_label = "Override Depth Buffer"; ui_tooltip = "When enabled, uses its own Depth Buffer settings, scoped by the lens presence factor. Depth is implicitly active for this effect regardless of the framework's Depth Detection toggle.";  ui_category_closed = 1;> = false;
uniform int EFX_AL_DepthLayer < ui_category = "Depth Buffer"; ui_label = "Depth Range"; ui_type = "combo"; ui_items = "Full Screen\0Foreground\0Midground\0Background\0Midground + Background\0Custom Range\0"; ui_tooltip = "Limits where the effect renders, in ReShade-normalized linearized depth. Full Screen (default) preserves full-frame behavior at zero extra cost (no depth fetch); the effect is depth-independent by default (every optical feature works without depth)."; > = 0;
uniform float EFX_AL_DepthNear < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Near Depth Layer"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip = "Near culling point for the Custom Range preset, in normalized linearized depth (0 = near plane). Ignored by the other presets."; > = 0.0;
uniform float EFX_AL_DepthFar < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Far Depth Layer"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip = "Far culling point for the Custom Range preset, in normalized linearized depth (1 = far plane / sky). Ignored by the other presets."; > = 1.0;
uniform float EFX_AL_DepthCull < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Culling Softness"; ui_min = 0.0; ui_max = 0.25; ui_step = 0.005; ui_tooltip = "Width of the smooth transition at both culling points. 0 produces a hard step; larger values feather the near/far boundaries so the gate never shows as a visible edge."; > = 0.02;

// ---------------------------------------------------------------------------
// 7. Chromatic Aberration (centralized EchelonFX CA + standardized local override)
// ---------------------------------------------------------------------------
uniform bool EFX_AL_OverrideCA < ui_category = "Chromatic Aberration"; ui_category_toggle = 1; ui_label = "Override Chromatic Aberration"; ui_tooltip = "When enabled, uses its own Chromatic Aberration settings, restricted to the areas or regions where the lens effects are active (the local fringe is gated by the lens presence; the framework's global full-screen CA pass covers the frame while OFF). CA is implicitly active for this effect (the local CA mode applies even if the framework's CA is None).";  ui_category_closed = 1;> = false;
uniform int EFX_AL_CA < ui_category = "Chromatic Aberration"; ui_label = "Implementation"; ui_type = "combo"; ui_items = "None\0RGB Shift\0Radial Zoom\0Spectral Dispersion\0Spectral Fringe\0Lens Profile\0"; ui_tooltip = "Centralized EchelonFX chromatic-aberration implementation style. None (default) bypasses all CA work (no displaced-source fetch); RGB Shift, Radial Zoom, Spectral Fringe and Lens Profile cover the standard fringe family, and Spectral Dispersion adds the per-wavelength prism model. Spectral Dispersion sweeps a 7-wavelength prism-style dispersion (Cauchy-equation wavelength-dependent offset, shorter wavelengths bend more; CIE-palette RGB weighting, DC-normalized so flat fields reproduce exactly). The fringe applies only where the lens effects actually contribute (the optical layer's presence gate in the composite)."; > = 0;
uniform float EFX_AL_CAStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Chromatic Aberration"; ui_label = "CA Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Centralized EchelonFX chromatic-aberration strength."; > = 0.1;

// Local CA Spread override. When Override Chromatic Aberration
// is enabled, this overrides the framework global on control texel 9 (the
// spread the Spectral Dispersion and Spectral Fringe CA modes consume). The
// framework's resolved value passes through unmodified when Override CA is
// off (the default behavior). The 1.0 spread default matches the
// framework's neutral pass-through so a fresh install with Override CA
// enabled is bit-identical to the framework-resolved value at neutral
// spread. The centralized caSpread drives every CA contribution (the
// per-feature additive enhancements and the linear-HDR composite-tail
// fringe).
uniform float EFX_AL_CASpread < __UNIFORM_SLIDER_FLOAT1 ui_category = "Chromatic Aberration"; ui_label = "CA Spread"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip = "LOCAL override of the framework's CA Spread - only active when Override Chromatic Aberration is enabled. The spread scales the radial displacement of EVERY chromatic-aberration mode (RGB Shift, Radial Zoom, Spectral Dispersion, Spectral Fringe and Lens Profile), not just the spectral pair. 1.0 = the neutral spread (the default); 0 collapses the channels into a single achromatic sample; 2 doubles the spread for a stronger prism effect. When Override CA is off, the framework-resolved spread applies unchanged."; > = 1.0;

// ---------------------------------------------------------------------------
// 8. Debanding & Dithering (centralized EchelonFX implementation + override)
// ---------------------------------------------------------------------------
uniform bool EFX_AL_OverrideDD < ui_category = "Debanding & Dithering"; ui_category_toggle = 1; ui_label = "Override Debanding & Dithering"; ui_tooltip = "When enabled, uses its own Debanding & Dithering settings, restricted to the areas or regions where the lens effects are active (outside the lens presence the stage passes through untouched). DD is implicitly active for this effect (the local modes apply even if the framework's modes are Off).";  ui_category_closed = 1;> = false;
uniform int EFX_AL_DebandMode < ui_category = "Debanding & Dithering"; ui_label = "Debanding System"; ui_type = "combo"; ui_items = "Off\0Standard\0Advanced\0"; ui_tooltip = "Per-effect counterpart of the framework's 'Debanding system' selector, applied to this effect's composite output only while 'Override Debanding & Dithering' is enabled. Off costs nothing; Standard runs one neighborhood pass at the resolved sampling quality; Advanced runs two passes, the second at a doubled radius, for wider banding steps."; > = 0;
uniform float EFX_AL_DebandStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Debanding Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Per-effect counterpart of the framework's 'Debanding strength' slider: how far threshold-accepted neighborhood evidence may pull this effect's output toward the local average. Applies only while 'Override Debanding & Dithering' is enabled."; > = 0.75;
uniform float EFX_AL_DebandThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Banding Detection Threshold"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.05; ui_tooltip = "Per-effect counterpart of the framework's 'Banding detection threshold' slider, in LSB units of the resolved output bit depth: samples within this distance count as banding evidence, anything beyond is preserved as detail. Applies only while 'Override Debanding & Dithering' is enabled."; > = 1.0;
uniform int EFX_AL_DebandSampling < ui_category = "Debanding & Dithering"; ui_label = "Sampling Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip = "Per-effect counterpart of the framework's 'Sampling quality' selector: Performance and Balanced sample 4 taps in one iteration, Quality and Ultra run two iterations (8 taps) with Ultra fading acceptance smoothly. Global follows the shared quality level of the 'EchelonFX | Framework' effect. Applies only while 'Override Debanding & Dithering' is enabled."; > = 4;
uniform int EFX_AL_DitherMode < ui_category = "Debanding & Dithering"; ui_label = "Dithering System"; ui_type = "combo"; ui_items = "Off\0Ordered\0Blue Noise\0"; ui_tooltip = "Per-effect counterpart of the framework's 'Dithering system' selector, applied to this effect's composite output after debanding: Off, Ordered (deterministic 8x8 Bayer) or Blue Noise (the framework-shared original high-pass-ranked dither tile, point-sampled and tiled). Both are temporally stable and bounded to half an LSB of the resolved output bit depth. Applies only while 'Override Debanding & Dithering' is enabled."; > = 0;
uniform float EFX_AL_DitherStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Dithering Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Per-effect counterpart of the framework's 'Dithering strength' slider: 1.0 is the classic full-scale dither (+/- 0.5 LSB of the resolved output bit depth). Applies only while 'Override Debanding & Dithering' is enabled."; > = 1.0;
uniform int EFX_AL_OutputBitDepth < ui_category = "Debanding & Dithering"; ui_label = "Output Bit Depth"; ui_type = "combo"; ui_items = "Auto\06-bit\08-bit\010-bit\016-bit\0"; ui_tooltip = "Per-effect counterpart of the framework's 'Output bit depth' selector: Auto resolves through ReShade's documented runtime macros (reported back-buffer depth, 10 bits on the HDR10 encodings, half an FP16 mantissa step on scRGB); the manual entries override the detection. Applies only while 'Override Debanding & Dithering' is enabled."; > = 0;

// ---------------------------------------------------------------------------
// 9. Debug (centralized EchelonFX debug routing)
// ---------------------------------------------------------------------------
uniform int EFX_AL_Debug < ui_category = "Debug"; ui_label = "Debug View"; ui_type = "combo"; ui_items = "Normal\0Split Screen A/B\0Raw Effect\0Absolute Difference\0Signed Contribution\0Depth Buffer\0Source Mask\0Ambient Dirt Field\0Lens Flare\0Anamorphic Streak\0Lens Vignette\0Banding Detection\0Debanding Contribution\0Dithering Signal\0"; ui_tooltip = "Diagnostic views; 0-5 follow the shared EchelonFX debug contract (Normal, Split Screen A/B against the framework-captured pristine frame, Raw Effect, Absolute Difference, Signed Contribution, Depth Buffer). View 6 shows the source mask (the modulation pathway's visibility driver). View 7 shows the ambient dirt diffusion field (brightness-normalized for display). View 8 shows the raw flare buffer (the sprite-masked ghost, Chapman and anamorphic contributions combined, amplified for visibility). View 9 shows the anamorphic streak field's magnitude channel (amplified for visibility). View 10 shows the vignette transmission factor (1 = fully clear, 0 = the model's full corner darkening, including the per-side shaping and the adaptive dirt/flare response; constant 1 while the vignette is inactive). Views 11-13 show the shared Debanding & Dithering diagnostics.";  ui_category_closed = 1;> = 0;

// ===========================================================================
// Shared helpers (the framework's functional architecture: ONE fetch and
// ONE color resolver, parameterized per layer)
// ===========================================================================
// The unified dirt fetch: the shared framework fetch consumed by EVERY dirt
// pathway (and by the flare interaction). The per-layer settings arrive as
// parameters, so the ambient pathway and the modulation pathway instantiate
// the SAME architecture with their own independently configured values.
// Applies the texture inversion, the sharpness/softness shaping and the
// coverage scaling. At the neutral settings (0 sharpness, no inversion,
// coverage 1) it reduces to the plain catalog sample. Pure texture
// reweighting — never adds light.
float3 EFX_AL_DirtFetch(float2 uv, int variant, float sharpness, bool invH, bool invV, float coverage)
{
    float2 duv = uv;
    duv.x = invH ? 1.0 - duv.x : duv.x;
    duv.y = invV ? 1.0 - duv.y : duv.y;
    float3 dirt = EFX_Catalog_DirtSample(duv, (uint)variant) * saturate(coverage);
    if (abs(sharpness) > 0.01)
    {
        float2 px = ReShade::PixelSize * 1.5;
        float3 blur = (EFX_Catalog_DirtSample(duv + float2( px.x,  px.y), (uint)variant)
                     + EFX_Catalog_DirtSample(duv + float2(-px.x,  px.y), (uint)variant)
                     + EFX_Catalog_DirtSample(duv + float2( px.x, -px.y), (uint)variant)
                     + EFX_Catalog_DirtSample(duv + float2(-px.x, -px.y), (uint)variant)) * 0.25 * saturate(coverage);
        dirt = (sharpness > 0.0)
            ? saturate(dirt + (dirt - blur) * sharpness)
            : lerp(dirt, blur, -sharpness);
    }
    return dirt;
}

// Buffer fetch with the CENTRALIZED per-mode CA applied directly
// to a feature buffer (the flare buffer). Delegates to the shared
// EFX_CA_SourceEx (the identical implementation the composite fringe and the
// framework's global CA pass run), so every CA implementation - RGB Shift,
// Radial Zoom, Spectral Dispersion, Spectral Fringe, Lens Profile - renders
// its own distinct result on the ghost/Chapman flare sprite exactly as it
// does on the back buffer (the former local offset approximation collapsed
// modes 2-4 into a single radial form, which broke the visual distinctness
// the shared contract requires). When CA is disabled, returns the plain
// sample (bit-identical). Governed by CA Strength.
float3 EFX_AL_BufferFetchCA(float2 uv, sampler2D s, int caMode, float caStrength, float caVisibility,
                            float3 caLens, float caSpread, float caScattering, float3 plainHeld)
{
    // The caller-held plain texel (the composite already fetched this exact
    // texture+sampler+coordinate into lensflareSample; when the flare chain
    // is inactive both are provably zero): one fetch instead of two on the
    // sprite-CA path, bit-identical in every reachable configuration. The
    // displaced-source modes reuse it for their center (green) channel
    // exactly like the back-buffer form does.
    const float3 plain = plainHeld;
    const float effStrength = saturate(caStrength) * saturate(caVisibility);
    if (caMode <= 0 || effStrength <= 0.0)
        return plain;
    return EFX_CA_SourceEx(s, uv, caMode, effStrength, caLens, plain, caSpread, caScattering);
}

// The shared Color Tint Mode resolver (the framework's color architecture),
// parameterized per layer: a pathway's texture color tinted through the
// centralized Custom Preset table (Core/EchelonFX_Common.fxh) with this
// pathway's own tint / response. The local combo lists the pathway-specific
// Texture option first (local index 0), so the six shared preset entries
// follow at local indices 1-6 (the resolver's 0-5).
// Texture (local mode 0) honors the Color Response slider too: 0 returns the
// dirt texture's own RGB untouched (the default behavior); 1 returns a
// gentle 1.5x luminance lift of the texture color (the chromaticity
// preserved, the brightness raised without normalizing the texture's own
// luminance range - the former luminance normalization amplified the chroma
// and produced exaggerated colors).
// Natural applies the warm lens-grime tone every dirt layer shares (the same
// value the Dirt Tint controls default to); Chroma and Source consume the
// caller's chroma/source colors (the ambient pathway couples Chroma to the
// diffused bright field's chroma, the modulation pathway to the pixel's own
// chroma - the original Scene Chroma behavior of each, preserved); Warm /
// Cold apply the shared suite-wide palette; Custom uses the pathway's tint.
// The response is the single blend control for every tint mode (0 = the
// dirt texture's own color, 1 = the fully tinted dirt).
float3 EFX_AL_DirtTinted(float3 texColor, float3 sourceColor, float3 chromaColor,
                         int colorMode, float3 tint, float response)
{
    const float r = saturate(response);
    if (colorMode == 0)
    {
        // Texture mode: Color Response blends between the raw texture
        // color (0) and a soft 50% luminance lift (1) — texColor * 1.5. The
        // previous behavior normalized the texture luminance to 1, which
        // amplified the chroma and produced exaggerated colors. The gentler
        // 1.5x lift keeps the dirt's natural look while giving the slider
        // a meaningful, predictable range. 0 = raw texture (bit-identical).
        return lerp(texColor, texColor * 1.5, r);
    }
    // The centralized preset resolver (local index - 1: the Texture option
    // occupies slot 0 of the dirt pickers' list).
    const float3 tintColor = EFX_ResolveColorPreset(colorMode - 1, float3(0.82, 0.72, 0.58),
                                                    tint, sourceColor, chromaColor);
    return lerp(texColor, texColor * tintColor, r);
}

// Quality-laddered source-mask resolution: the luminance threshold response
// averaged over a quality-scaled tap set. Performance keeps the single-tap
// form; the higher tiers average the same threshold over a wider
// neighborhood, so the mask edge follows the scene instead of shimmering on
// single bright texels. Pure reads of existing luminance.
float EFX_AL_SourceMaskLadder(float2 uv, float lumaC, int quality, out float centerMask)
{
    const float thr = EFX_AL_DirtThreshold;
    const float scale = rcp(max(1.0 - thr, EFX_EPSILON));
    float2 px = ReShade::PixelSize;
    // The per-pixel local mask (the center value before neighborhood
    // averaging). Exposed so the modulation layer's dirtDrive can lerp
    // between this local response (Atmospheric Response = 0) and the
    // wider neighborhood average returned below (Atmospheric Response = 1).
    // The prior neighborMaskSum out-param was unused after the AO-NEW-2
    // screenMask correction; this replaces it with the local signal the
    // dirtDrive lerp needs (AO-NEW-4).
    centerMask = saturate((lumaC - thr) * scale);
    float sum = centerMask;
    float count = 1.0;
    if (quality >= 1)
    {
        float n1 = saturate((EFX_Luma(EFX_SampleColor(uv + float2(px.x, 0.0)).rgb) - thr) * scale);
        float n2 = saturate((EFX_Luma(EFX_SampleColor(uv - float2(px.x, 0.0)).rgb) - thr) * scale);
        float n3 = saturate((EFX_Luma(EFX_SampleColor(uv + float2(0.0, px.y)).rgb) - thr) * scale);
        float n4 = saturate((EFX_Luma(EFX_SampleColor(uv - float2(0.0, px.y)).rgb) - thr) * scale);
        sum += n1 + n2 + n3 + n4;
        count = 5.0;
    }
    if (quality >= 2)
    {
        sum += saturate((EFX_Luma(EFX_SampleColor(uv + px).rgb) - thr) * scale);
        sum += saturate((EFX_Luma(EFX_SampleColor(uv + float2(px.x, -px.y)).rgb) - thr) * scale);
        sum += saturate((EFX_Luma(EFX_SampleColor(uv + float2(-px.x, px.y)).rgb) - thr) * scale);
        sum += saturate((EFX_Luma(EFX_SampleColor(uv - px).rgb) - thr) * scale);
        count = 9.0;
    }
    if (quality >= 3)
    {
        float2 px2 = px * 2.0;
        sum += saturate((EFX_Luma(EFX_SampleColor(uv + float2(px2.x, 0.0)).rgb) - thr) * scale);
        sum += saturate((EFX_Luma(EFX_SampleColor(uv - float2(px2.x, 0.0)).rgb) - thr) * scale);
        sum += saturate((EFX_Luma(EFX_SampleColor(uv + float2(0.0, px2.y)).rgb) - thr) * scale);
        sum += saturate((EFX_Luma(EFX_SampleColor(uv - float2(0.0, px2.y)).rgb) - thr) * scale);
        count = 13.0;
    }
    return sum / count;
}

// Aperture-shape pattern (closed-form per-pixel, no taps). Returns a value in
// [0,1] shaped by the geometry selector and the ray count - the shared
// underlying logic consumed by the Ghost and Chapman categories, whose sole
// call site evaluates ONE pattern at the pixel over their combined fields
// (the Anamorphic category has no Star Geometry - its cross-section comes
// from the Spread pass). The
// combo lists the two Star entries last. Circular (the default) returns 1.0
// - the exact verbatim behavior. Pure math - never adds light.
float EFX_AL_HaloPattern(float2 uv, int geometry, int rays, float rotation)
{
    if (geometry == 0) // Circular — uniform
        return 1.0;
    float2 d = uv - 0.5;
    float theta = atan2(d.y, d.x) + rotation;
    float pattern;
    if (geometry == 1)      // Hexagonal — 6 rays
        pattern = 0.5 + 0.5 * cos(6.0 * theta);
    else if (geometry == 2) // Pentagonal — 5 rays
        pattern = 0.5 + 0.5 * cos(5.0 * theta);
    else if (geometry == 3) // Octagonal — 8 rays
        pattern = 0.5 + 0.5 * cos(8.0 * theta);
    else if (geometry == 4) // Rectangular — 4 rays axis-aligned
        pattern = 0.5 + 0.5 * (cos(4.0 * theta) * 0.5 + abs(cos(2.0 * theta)) * 0.5);
    else if (geometry == 5) // Cross + — 4 rays at 0/90 degrees (fixed, ignores Rays)
        pattern = 0.5 + 0.5 * cos(4.0 * theta);
    else if (geometry == 6) // Cross x — 4 rays at 45/135 degrees (fixed, ignores Rays)
        pattern = 0.5 + 0.5 * cos(4.0 * (theta - 0.78539816));
    else if (geometry == 7) // Star (Half) — only the positive lobes (half the rays)
        pattern = max(0.0, cos((float)rays * theta));
    else                    // Star (Full) — the Rays slider (all rays visible)
        pattern = 0.5 + 0.5 * cos((float)rays * theta);
    return saturate(pattern);
}

// One 4x4 atlas cell fetch (cells 480x270). The half-texel inset keeps
// linear filtering from bleeding across the cell boundary. Sampled .rgb only.
float3 EFX_AL_SpriteCell(float2 uv, int cell)
{
    // Unsigned row/column math: the cell index is provably non-negative
    // (0-15 across the 4x4 atlas and its callers), so the uint form is
    // bit-identical while removing fxc's X3556 signed-integer
    // divide/modulus diagnostic (the same pattern as the shared epoch-tag
    // math in Core/EchelonFX_Common.fxh).
    const uint cellU = (uint)cell;
    float2 o = float2((cellU % 4u) * 0.25, (cellU / 4u) * 0.25);
    float2 inset = float2(0.5 / 480.0, 0.5 / 270.0);
    float2 f = inset + saturate(uv) * (0.25 - 2.0 * inset);
    return tex2D(EFX_AL_SpriteSampler, o + f).rgb;
}

// The per-category adaptive sprite mask — the framework's shared selection
// logic resolved on EACH flare category's OWN sprite collection: the four
// base cells at cellBase..cellBase+3 (the chroma pair by the category
// field's warmth, the veil/core pair by its brightness, mixed by the radial
// position), the category's scenario-extension cell at cellBase+12 (an
// extreme-brightness condition), and the shared dim-light veil (cell 15)
// anchoring faint fields to a neutral overlay. There is no toggle: the
// adaptation is inherent to the framework. Six cell taps per category.
float3 EFX_AL_SpriteMask(float2 uv, int cellBase, float3 field)
{
    float maxC = max(field.r, max(field.g, field.b));
    float3 fChroma = field * rcp(max(maxC, 1e-4));
    float warm = saturate((fChroma.r - fChroma.b) * 2.0 + 0.5);
    float bright = saturate(EFX_Luma(field) * 3.0);
    float2 sp = (uv - 0.5) * float2(BUFFER_ASPECT_RATIO, 1.0);
    float radial = saturate(length(sp) * 1.4142);
    // The dynamic zoom: the sprite pattern scales with the field's own
    // brightness (bright flares pull the sprite slightly tighter, faint
    // fields spread it) - the collection responds to the light it masks.
    const float zoom = lerp(1.18, 0.94, bright);
    const float2 zuv = (saturate(uv) - 0.5) / zoom + 0.5;
    float3 cellA = lerp(EFX_AL_SpriteCell(zuv, cellBase), EFX_AL_SpriteCell(zuv, cellBase + 1), warm);
    float3 cellB = lerp(EFX_AL_SpriteCell(zuv, cellBase + 2), EFX_AL_SpriteCell(zuv, cellBase + 3), bright);
    float3 baseBlend = lerp(cellA, cellB, saturate(bright * 0.7 + radial * 0.3));
    // The scenario-extension cells live in row 3 (cells 12-14, one per
    // category in row order), indexed from the cellBase ROW: the prior
    // cellBase+12 form walked off the 4x4 atlas for Chapman (cell 16) and
    // Anamorphic (cell 20), clamping into the veil cell so their scenario
    // extensions never engaged.
    float3 ext = EFX_AL_SpriteCell(zuv, 12 + (int)((uint)cellBase / 4u));
    float3 masked = lerp(baseBlend, ext, saturate((bright - 0.6) * 2.5));
    float3 veil = EFX_AL_SpriteCell(zuv, 15);
    return lerp(veil, masked, saturate(bright * 2.5));
}

// The SHARED flare-sprite resolver (the Lens Flare: Flare Sprite subgroup):
// the single sprite system for the Ghost Flares and Chapman Flare
// categories, resolved ONCE per pixel from their combined field - one
// shared sprite renders for whichever categories are active, never two
// different sprites at once. Shares the ghost collection's cells (row 0:
// the chroma pair, the veil/core pair, the extreme-brightness extension and
// the dim-light veil) through the same adaptive selection logic as the
// per-category resolver, extended with the Flare Sprite subgroup's controls:
// the light-source dimension response (the sprite grows with the source -
// the combined field magnitude is the source-size proxy), the granular
// starburst animation (each component driven directly by its own slider:
// Pulsation, Flickering, Range, Rotation - no centralized animation gate),
// and Light Shafts: the tracking-reference methodology - a 16x16 coarse luminance
// reduction finds the frame's brightest source (merge-tolerant, delay-smoothed
// over the 1x1 pivot history), then a quality-scaled zoom-blur of the BACK
// BUFFER (the SCENE itself, not the flare field; the reference's 13-tap
// count at Balanced, 9/17/21 at Performance/Quality/Ultra) contracts each
// pixel's samples toward that
// TRACKED pivot (not the screen center), pow'd by the Curve. The averaged,
// pow-darkened scene content forms the faded image-offset shaft - successive
// radial copies of the frame pulled toward the brightest source - which lands
// as light streaks ON THE SCENE OBJECTS in front of that source (the verbatim
// tracking visual: the bright source smeared outward along the radial
// direction falls on whatever sits between the viewer and the light).
// The Shaft Scale (the tracking Scale) controls how far each tap reaches toward
// the tracked source. The shafts are visible ONLY where the flare sprite is
// bright and vanish completely when the sprite is invisible (no flare source ->
// no shafts). The shafts are applied in the COMPOSITE (EFX_AL_Pixel) as the
// tracking screen blend in its HDR-safe headroom form
//   color += rays * Intensity * (1 - saturate(color))
// which is algebraically identical to the verbatim law
//   1 - (1-color)(1-rays*Intensity)  ==  color + rays*Intensity*(1-color)
// for every LDR pixel (color <= 1). The headroom form is required here because
// this composite blends AFTER the flare add and the flare buffer is HDR (the
// category intensities reach 200x), so the sprite core sits far above 1: the
// verbatim double-negation form folds exactly there ((1-color) and
// (1-rays*Intensity) both negative multiply to a positive, pulling the blinding
// core DOWN to 1.0 or below - a dark spot at the sprite's center), while the
// headroom form adds nothing above 1 (the core keeps its flare punch) and can
// never subtract light. Gated by the flare sprite's visibility (read from the
// diffused flare buffer): the rays ADD light to the scene along the radial
// streak paths, faithfully reproducing the tracking reference's behavior (NOT a
// multiplicative enhancement of the flare field - the streaks land on the
// scene, not the flare). The Shaft Near Depth Floor gates the
// shafts by the pixel's linearized depth (the caller-provided pixelDepth -
// the composite hoists one EFX_SampleDepth fetch shared between this helper
// and its region gate, independent of the effect-wide Depth Layer system and
// Override Depth Buffer)
// so subtitles, near-plane UI and other sub-floor content do not receive shaft
// light; 0 disables the gate (bit-identical). The Shaft Clarity rework
// enhances the DOMINANCE of light shafts that appear AROUND OBJECTS
// blocking the flare sprite (the streaks that wrap around an occluder's
// silhouette): boosts the resolved shaft intensity at depth-discontinuity
// edges (occluder boundaries) so the around-the-object streaks dominate over
// the diffuse glow, independent of Shaft Intensity. The Shaft Response (Task
// 2.5 rework) modulates that around-object boost by the starburst animation
// signals (Pulsation, Flickering, Range) so the around-object
// streaks synchronize with the flare's starburst; 0 keeps the boost steady
// (bit-identical to Shaft Clarity alone). All three are SHAFT-ONLY - the
// flare sprite, ghosts, Chapman flare and anamorphic streaks are unaffected.
// Consolidation: the Shaft Highlights edge pipeline (cross-Sobel
// depth-edge detection, occluder-edge shaping, boost, depth bias/falloff
// suppression, luminance weighting) is the shared EFX_Highlight_ core in
// Core/EchelonFX_Common.fxh - the identical implementation Virtual Lights'
// per-light Highlights consume; only the flare-specific wrappers (the
// starburst response swing, the Shaft Near Depth Floor ghosting gate and the
// structural sprite-visibility dependency) remain local to this effect.
float3 EFX_AL_LightShafts(float2 uv, float pixelDepth, float spriteVisibility, int qualityLadder)
{
    // Early bypass: no shafts when the sprite is invisible.
    if (spriteVisibility <= 0.0)
        return 0.0.xxx;
    // The tracked pivot: the frame's brightest source UV + its
    // brightness (written by the ShaftTrack pass into the 1x1 pivot texture).
    float4 pivotData = tex2D(EFX_AL_ShaftPivotSampler, float2(0.5, 0.5));
    float2 pivot = pivotData.xy;
    float sourceBright = pivotData.z;
    // No bright source (no flare) -> the sprite is invisible -> no shafts.
    if (sourceBright <= 0.0)
        return 0.0.xxx;

    // Shaft Near Depth Floor gate by the pixel's linearized depth
    // (the caller-provided pixelDepth - the composite's single hoisted
    // EFX_SampleDepth fetch, independent of Override Depth Buffer and the
    // effect-wide Depth Layer system - this gate works whether or not
    // Override Depth Buffer is enabled). 0.0 (the default) disables the gate
    // entirely (bit-identical: shafts appear everywhere, the current behavior).
    // A fixed 0.02 softness feathers the boundary so the gate never shows as a
    // visible edge. The depth sample is reused for the Shaft Highlights
    // (formerly Shaft Clarity) occluder-edge detection below when Shaft
    // Highlights > 0.
    // Verification: this gate EXCLUSIVELY affects the streaks
    // produced by Shaft Scale and Shaft Curve (the light tracking rays around
    // objects blocking the sprite). It does NOT affect the flare sprite
    // itself — the sprite is rendered in the flare chain (EFX_AL_FlarePS,
    // EFX_AL_FlareSpriteMask) which has no access to this gate. The depth
    // gate reads the caller-provided depth (pixelDepth) and only
    // multiplies the shaft return value (shaft *= shaftDepthGate at the
    // function tail), never the sprite. The early bypass at shaftDepthGate
    // <= 0 returns 0.0.xxx from THIS function only — the sprite sample in
    // the composite (lensflareSample) is computed independently and is
    // unaffected.
    const float shaftFloor = saturate(EFX_AL_ShaftNearDepthFloor);
    const float clarityAmt = saturate(EFX_AL_ShaftClarity);
    const float shaftResp = saturate(EFX_AL_ShaftResponse);
    // Shaft Highlight Spread / Scattering extend and soften the
    // around-occluder highlights. Both default to 0 (bit-identical to the
    // verbatim 1-pixel cross-Sobel edge with the hard saturate(edgeMag*20)
    // form). Only consulted inside the clarity block below.
    const float spreadAmt = saturate(EFX_AL_ShaftHighlightSpread);
    const float scatterAmt = saturate(EFX_AL_ShaftHighlightScattering);
    float depthCenter = pixelDepth;
    float shaftDepthGate = 1.0;
    if (shaftFloor > 0.0)
    {
        shaftDepthGate = smoothstep(max(shaftFloor - 0.02, 0.0),
                                    min(shaftFloor + 0.02, 1.0), depthCenter);
        // Early-return removed - the depth floor now only gates the
        // ghosting (edgeBoost), not the whole shaft. The diffuse rays continue.
    }

    float scale = max(EFX_AL_LightShaftScale, 1.0);
    // Shaft Curve in exponential (stop) form: the effective pow exponent is
    // exp2(Curve) (0 = linear, +1 doubles it, -1 halves it). The exponential
    // form is what makes the signed -4..4 range meaningful AND safe: a direct
    // negative exponent would explode pow() toward zero-valued taps, while
    // exp2 keeps the exponent strictly positive and the response monotonic
    // across the whole range (negative values lift and soften the rays,
    // positive values darken and add contrast).
    float curve = exp2(EFX_AL_LightShaftCurve);

    // The tracking zoom-blur methodology: each tap moves the UV toward the
    // TRACKED brightest source (the lens optical axis is the light itself, not
    // the screen center) by the invScale factor. The Scale parameter controls
    // how far each tap reaches - higher Scale = longer rays toward the source.
    // Per-tap scale follows the tracking formula:
    //   zoomScale = 1.0 + (Scale - 1.0) / Samples * 0.1
    // At Scale=1: no zoom (no rays). At Scale=10: farthest tap ~59% toward source.
    // Quality-scaled zoom-blur ladder: the tracking zoom-blur tap
    // count follows the effect's resolved quality tier (Performance 9,
    // Balanced 13 - the reference count, Quality 17, Ultra 21). Higher tiers
    // sample the zoom sequence more densely, smoothing the concentric banding
    // the coarse tap grid leaves on smooth scenes; Balanced and below keep the
    // reference count. The per-tap scale law below always divides by the
    // ACTIVE sample count, so each tap's reach toward the tracked source is
    // preserved across tiers and only the sampling density changes.
    const int shaftTaps = (qualityLadder <= 0) ? 9 : ((qualityLadder == 1) ? 13 : ((qualityLadder == 2) ? 17 : 21));
    float zoomScale = 1.0 + (scale - 1.0) / float(shaftTaps) * 0.1;
    float invScale = rcp(zoomScale);
    // Zoom blur (the tracking zoom-blur function): the initial tap is the
    // current pixel; subsequent taps move toward the tracked source. The
    // unrolled bound is the Ultra tap count; the positive if-guard keeps the
    // taps above the active tier's count out of the accumulation (the suite's
    // no-dynamic-continue unroll policy) - at Balanced this resolves to the
    // verbatim 13-tap form (bit-identical).
    float3 accum = EFX_SampleColor(uv).rgb;
    float2 sampleUV = uv;
    [unroll]
    for (int i = 1; i < 21; ++i)
    {
        if (i < shaftTaps)
        {
            sampleUV = pivot + (sampleUV - pivot) * invScale;
            accum += EFX_SampleColor(sampleUV).rgb;
        }
    }
    accum /= float(shaftTaps);
    // pow step (the tracking reference): shapes contrast - bright rays, dark gaps.
    // The pow(abs(accum), curve) reshapes the averaged scene color (curve is
    // the exp2-mapped exponent above) so only
    // bright content along the ray path (the light source smeared by the zoom
    // blur toward the tracked pivot) remains visible, creating the shaft.
    float3 shaft = pow(abs(accum), curve);

    // Shaft Highlights: creates
    // HIGHLIGHTS on objects blocking the flare shafts (the streaks that wrap
    // around an occluder's silhouette). The flare sprite sits at the lens
    // plane (infinite depth); scene objects with finite depth occlude it, and
    // the radial shaft from the tracked source passes AROUND the occluder's
    // silhouette - the streak reads as a halo around the object. Shaft
    // Highlights boosts the resolved shaft intensity at depth-discontinuity
    // edges (occluder boundaries) so these around-the-object streaks create
    // visible highlights on the occluding objects. INDEPENDENT of Shaft
    // Intensity (which scales the overall screen-blend strength). At
    // clarity 0 (the default) the boost is exactly 1 (bit-identical: the
    // shaft is the diffuse pow'd zoom-blur ray composite unchanged). At
    // clarity 1 the boost peaks at the strongest detected occluder edges.
    // Shaft Highlight Spread widens the depth-edge detection
    // kernel (extending the highlight radius around the occluder, SSS-like)
    // and Shaft Highlight Scattering softens the edge transition (feathering
    // the highlight into the surrounding shaft). Both default to 0
    // (bit-identical to the verbatim 1-pixel cross-Sobel edge with the hard
    // saturate(edgeMag*20) form).
    if (clarityAmt > 0.0)
    {
        // Consolidation: the depth-edge detection routes through the
        // SHARED EFX_Highlight_ core (Core/EchelonFX_Common.fxh) - the 4-tap
        // cross-Sobel on the linearized depth (plus the Thickness dilation
        // and the occlusion-side sign), the identical fetch pattern and
        // formula Virtual Lights' per-light Highlights consume. The center
        // depth is the caller-provided pixelDepth (the composite hoists one
        // shared EFX_SampleDepth fetch for the shaft helper and its region
        // gate), so no center fetch runs here - the four neighbor taps inside
        // the shared helper remain this block's only depth fetches.
        // Spread scales the depth-edge detection kernel radius so
        // the highlight extends farther around the occluder's silhouette
        // (sub-surface scattering-like outward bleed). At Spread 0 the kernel
        // is the verbatim 1-pixel cross (bit-identical); the shared helper
        // saturate()s the slider exactly like the former inline form (the
        // 0-2 slider range still saturates at 1, as before).
        // Thickness additionally samples a second, wider cross and max's it
        // into the magnitude (the SSS band dilation, gated on thickness > 0 -
        // zero fetches at the 0 default); the occluderSide sign carries the
        // silhouette side verdict into the shared Occlusion side selection.
        // Blur (the spatial diffusion) averages a diagonal ring into the
        // detection and Bloom probes a far ring for the secondary glow lobe -
        // both gated on their own controls (zero fetches at the 0 defaults);
        // the far-ring probe reports SEPARATELY (bloomMagnitude) so the main
        // band's detection stays crisp.
        const EFX_Highlight_EdgeSample edgeSample =
            EFX_Highlight_SampleEdge(uv, depthCenter, spreadAmt,
                                     saturate(EFX_AL_ShaftHighlightThickness),
                                     saturate(EFX_AL_ShaftHighlightBlur),
                                     saturate(EFX_AL_ShaftHighlightBloom));
        const float edgeMag = edgeSample.magnitude;
        // (edgeMag > 0 covers the main band exactly like the former
        // occluderEdge > 0 guard - both edge shapings are monotonic positive
        // maps of the magnitude; the bloomMagnitude term admits the pixels
        // where only the far ring sees the silhouette, which is exactly where
        // the Bloom lobe's glow must extend. At the default Bloom 0 the
        // bloomMagnitude is always 0, so the guard is unchanged.)
        if (edgeMag > 0.0 || edgeSample.bloomMagnitude > 0.0)
        {
            float boostMod = 1.0; // the response swing (1.0 = steady boost)
            // Shaft Response (): the OBJECT-BLOCKING light
            // shafts (the around-occluder streaks Shaft Highlights boosts)
            // are the ones that respond to the starburst animations
            // (Pulsation, Flickering, Range). The edge boost is
            // modulated by the starburst envelope so the around-object
            // streaks breathe, drift and shift color in step with the flare's
            // diffraction spikes. At 0 the modulation is exactly 1.0
            // (bit-identical to Shaft Highlights alone); at 1 the boost
            // swings +/- up to ~50%% with the starburst envelope.
            // The starburst envelope ALSO modulates the effective
            // Shaft Scale (reach) and Shaft Curve (contrast) AT the around-
            // object edges so the around-occluder streaks breathe in reach
            // and contrast in step with the flare's diffraction spikes, in
            // addition to the edge boost. The modulations are bounded so a
            // max-amplitude negative half of the envelope can never invert
            // the shaft (the pow base is clamped to >=0; the pow exponent is
            // clamped to >=0.25; the reach gain is clamped to >=0.25).
            if (shaftResp > 0.0)
            {
                // The starburst animation signals (mirroring EFX_AL_FlareSpriteMask's
                // temporal phases so the around-object shafts track the same
                // Waves the spikes do). The Starburst Chromatic
                // signal is gone (the setting was deleted); the envelope
                // is now Pulsation + Flickering + Range (the three remaining
                // starburst animation sliders). The amplitude weights are
                // renormalized so the envelope's full-scale swing is unchanged.
                // A small per-pixel phase offset (the shared frame-stable
                // interleaved-gradient hash) keeps neighboring streaks
                // slightly out of phase, so the response reads as an organic,
                // film-like shimmer instead of a uniform screen-wide breathing
                // synchronized to a single global phase (the believable-response
                // refinement - the temporal frequencies still mirror the flare
                // sprite's starburst waves exactly).
                const float phaseJitter = (EFX_RT_IGN(floor(uv / ReShade::PixelSize)) - 0.5) * 0.6;
                const float pulse   = sin(EFX_AL_Timer * 0.0015 + phaseJitter * 0.35); // Starburst Pulsation
                const float flicker = sin(EFX_AL_Timer * 0.012  + phaseJitter * 0.65); // Starburst Flickering
                const float drift   = sin(EFX_AL_Timer * 0.0007 + phaseJitter * 0.20); // Starburst Range
                const float starburstEnv = (pulse * 0.4667 + flicker * 0.1333
                                          + drift * 0.40);
                // Modulate the effective Curve (contrast) at the
                // around-object edge: pow(shaft, contrastMod) reshapes the
                // contrast in step with the starburst envelope. At
                // shaftResp=0, contrastMod=1.0 (pow(shaft, 1.0) = shaft,
                // bit-identical).
                const float contrastMod = max(0.25, 1.0 + shaftResp * 0.25 * starburstEnv);
                shaft = pow(max(shaft, 0.0), contrastMod);
                // Modulate the effective Scale (reach) at the
                // around-object edge: a bounded gain on the shaft so longer-
                // reach rays contribute more light at the edge in step with
                // the starburst envelope. At shaftResp=0, reachMod=1.0
                // (bit-identical).
                const float reachMod = max(0.25, 1.0 + shaftResp * 0.20 * starburstEnv);
                shaft *= reachMod;
                // The edge boost modulation (a bounded swing - reduced from
                // the former +/-50% to +/-35% so the response at 1.0 stays
                // Believable instead of strobing).: the swing rides
                // the shared boost factor's boostModulation parameter instead
                // of multiplying a local edgeBoost (the caller-side wrapper
                // the shared core documents).
                boostMod = max(1.0 + shaftResp * 0.35 * starburstEnv, 0.1);
            }
            // Consolidation: the silhouette edge boost routes through
            // the SHARED EFX_Highlight_ core - the occluder-edge shaping (the
            // Scattering feather vs. the verbatim saturate(edgeMag*20)
            // Ramp), the 4x-maximum boost, the depth bias/falloff
            // Suppression smoothstep and the luminance weighting (the
            // boost rides the shaft's own resolved luminance presence, 35%
            // floor, so the around-occluder enhancement concentrates where the
            // shaft actually carries light and never invents highlights over
            // the dark diffuse base) are the ONE shared implementation Virtual
            // Lights' per-light Highlights also consume. The caller-side
            // wrappers stay here: the Shaft Response starburst swing rides the
            // boostModulation parameter (the shaft's contrast/reach modulation
            // above is unaffected), and responseGate stays 1.0 - this effect's
            // highlight dependency on its light source is STRUCTURAL (the
            // shaft helper early-returns while the flare sprite is invisible,
            // so no sprite / no shaft intensity means no highlights - the
            // exact analogy Virtual Lights' scene-luminescence linkage
            // documents), so no additional gate is consumed here and the
            // resolved boost is bit-identical to the former ungated form.
            const float highlightBoost = EFX_Highlight_BoostFactor(
                edgeMag, EFX_Luma(shaft), clarityAmt, scatterAmt,
                saturate(EFX_AL_ShaftHighlightDepthBias),
                max(EFX_AL_ShaftHighlightDepthFalloff, 0.01),
                depthCenter, 1.0, boostMod,
                edgeSample.occluderSide, EFX_AL_ShaftHighlightOcclusion,
                EFX_AL_ShaftHighlightGloss,
                edgeSample.bloomMagnitude, saturate(EFX_AL_ShaftHighlightBloom),
                EFX_AL_ShaftHighlightThreshold);
            // The flare-specific Shaft Near Depth
            // Floor exclusively affects the GHOSTING (the edge-PORTION of the
            // boost above the base 1.0), NOT the diffuse shaft rays. The prior
            // form multiplied the entire boost (including the base 1.0) by the
            // gate, which gated the diffuse shaft everywhere - leaking into the
            // flare sprite brightness. The fix: the shared factor returns
            // 1.0 + edge_portion, and this wrapper scales ONLY that portion by
            // the floor gate before recombining. In non-edge areas (boost =
            // 1.0) the portion is 0, so the diffuse shaft is completely
            // unaffected - the flare sprite brightness does not change, and the
            // near-depth floor does not suppress diffuse rays. NOTE the gate
            // identity: the shaftDepthGate read here is the OUTER near-floor
            // gate (1.0 while Shaft Near Depth Floor is 0 - bit-identical to
            // the depth-uniform form); the bias/falloff suppression the former
            // inner const carried is consumed inside the shared factor.
            shaft *= 1.0 + (highlightBoost - 1.0) * shaftDepthGate;
        }
    }
    // (The Shaft Near Depth Floor moved to the edgeBoost above - it
    // exclusively affects the around-occluder ghosting, not the overall
    // shaft brightness or the diffuse rays. The flare sprite is unaffected.)
    // Tier 2 wiring: the shared radial light-shaft occlusion gather
    // (EFX_RT_LightShaftOcclusion over the EFX_RT_ShellBlocker depth-shell
    // contract). The resolved shaft dims by the depth-screened blocker
    // evidence along the radial path toward the tracked source: a receiver
    // standing behind an occluder relative to the light keeps its geometry
    // shadowed instead of receiving the full streak. The gather auto-activates
    // whenever Shaft Occlusion Thickness is greater than 0 (no separate
    // toggle; the thickness IS the enable - 0 keeps the default unoccluded
    // shafts bit-identical). The receiver depth is the caller-provided
    // pixelDepth (the same hoisted composite fetch the near-depth floor and
    // the Shaft Highlights gate read); the stride dither is the shared
    // frame-stable interleaved-gradient hash (this effect's stability policy).
    // Framework governance: the gather is a shared Ray Tracing contract core
    // (the 12-step depth march), so while the framework is active the global
    // full-screen 'Enable Ray Tracing' switch governs it (texel 7.x) - the
    // effect has no Override Ray Tracing group, so the global setting applies
    // exactly like every other shared system. Framework-off keeps the
    // historical thickness-gated behavior.
    if (EFX_AL_ShaftOcclusionThickness > 0.0)
    {
        // The master verdict (and its two control texels) sits INSIDE the
        // thickness gate: the fetches fold out of the unoccluded-shaft path.
        const bool rtMasterOn = !EFX_Kernel_FrameworkActive(EFX_Kernel_Texel(0), EFX_AL_FrameCount)
                                || EFX_Kernel_Texel(7).x > 0.5;
        if (rtMasterOn)
        {
        const float receiverDepth = pixelDepth;
        float blockedFraction = EFX_RT_LightShaftOcclusion(uv, receiverDepth, pivot, 12,
                                                           EFX_AL_ShaftOcclusionThickness,
                                                           EFX_AL_ShaftOcclusionDensity,
                                                           EFX_RT_IGN(floor(uv / ReShade::PixelSize)));
        shaft *= 1.0 - blockedFraction;
        }
    }
    return shaft;
}

// the flare sprite resolver with granular starburst animation.
float3 EFX_AL_FlareSpriteMask(float2 uv, float3 field)
{
    float maxC = max(field.r, max(field.g, field.b));
    float3 fChroma = field * rcp(max(maxC, 1e-4));
    // The warm/cool chroma blend (the static spectral shimmer basis for the
    // Sprite-cell lerp below). The Starburst Chromatic animation
    // setting is gone; the temporal chromatic breathing term that drove
    // this lerp via the slider is gone. The base warm blend (the per-pixel
    // fChroma.r - fChroma.b metric, saturated around 0.5) is retained so the
    // sprite's cell selection still varies with the field's chroma — only the
    // animated time-driven chromatic breathing was removed.
    float warm = saturate((fChroma.r - fChroma.b) * 2.0 + 0.5);
    float bright = saturate(EFX_Luma(field) * 3.0);
    float2 sp = (uv - 0.5) * float2(BUFFER_ASPECT_RATIO, 1.0);
    float radial = saturate(length(sp) * 1.4142);
    // The light-source dimension response: the sprite zoom scales with the
    // field's own magnitude (the source-size proxy).
    const float zoom = lerp(0.95, 1.2, bright);
    // Radial drift: a 2D positional wobble driven directly by the Starburst
    // Range slider (the hand-held camera shake). The amplitude doubled from
    // the prior 0.01 to 0.025 so the drift stays clearly visible across the
    // meaningful slider positions (the prior 0.01 was sub-pixel at most
    // slider positions; the default remains 0 = no drift).
    // The saturate(slider) * amplitude * sin(...) pattern naturally produces
    // a zero contribution when the slider is 0 — efficient bypass
    // (verified zero-cost).
    // Starburst Rotation a slow continuous rotation of the sprite
    // pattern around the flare center, driven directly by the Starburst
    // Rotation slider. 0 (the default) = angle exactly zero, so sin 0 / cos 1
    // collapses the transform to the identity (bit-identical). The FlarePS
    // halo-pattern gate consumes the SAME animated angle (its rotation
    // argument), so the Star Geometry ray contrast pattern and the sprite
    // texture cells rotate in lockstep and never diverge.
    const float sbAngle = EFX_AL_Timer * 0.00025 * saturate(EFX_AL_StarburstRotation);
    const float2 sbBase = uv - 0.5;
    float2 c = float2(sbBase.x * cos(sbAngle) - sbBase.y * sin(sbAngle),
                      sbBase.x * sin(sbAngle) + sbBase.y * cos(sbAngle))
             + float2(sin(EFX_AL_Timer * 0.0007), cos(EFX_AL_Timer * 0.0009)) * saturate(EFX_AL_StarburstRange) * 0.025;
    // Zoom pulsation: the sprite pattern breathes in scale, driven directly
    // by the Starburst Range slider (the diffraction spikes breathe in
    // length). The amplitude increased from 0.08 to 0.18 so the spike
    // breathing stays clearly visible across the meaningful slider positions
    // (the slider default remains 0 = static scale).
    const float zoomPulse = 1.0 + saturate(EFX_AL_StarburstRange) * 0.18 * sin(EFX_AL_Timer * 0.0011);
    // The sprite UV: the combined drift + zoom-pulse scale. The former
    // Starburst Length slider (a separate spike-arm length oscillation) was
    // removed — its effect overlapped with the Starburst Range zoom pulsation
    // (both animate the spike arms' radial reach using the same temporal
    // pulse), so the Range zoom pulsation alone carries the spike breathing.
    const float2 zuv = saturate(c / (zoom * zoomPulse) + 0.5);
    float3 cellA = lerp(EFX_AL_SpriteCell(zuv, 0), EFX_AL_SpriteCell(zuv, 1), warm);
    float3 cellB = lerp(EFX_AL_SpriteCell(zuv, 2), EFX_AL_SpriteCell(zuv, 3), bright);
    float3 baseBlend = lerp(cellA, cellB, saturate(bright * 0.7 + radial * 0.3));
    // The ghost collection's scenario extension (row 3, cell 12).
    float3 ext = EFX_AL_SpriteCell(zuv, 12);
    float3 masked = lerp(baseBlend, ext, saturate((bright - 0.6) * 2.5));
    float3 veil = EFX_AL_SpriteCell(zuv, 15);
    float3 sprite = lerp(veil, masked, saturate(bright * 2.5));
    // Brightness pulsation: multi-frequency temporal variation driven directly
    // by the Starburst Pulsation and Starburst Flickering sliders. 0 (the
    // default) = steady brightness (bit-identical); Pulsation reaches +/-50%%
    // and Flickering +/-10%% at full amplitude. The saturate(slider) *
    // amplitude * sin(...) pattern naturally produces a zero contribution when
    // either slider is 0 — the single sin() is the only op and is folded by
    // The *0; no early-out guard needed (verified zero-cost).
    const float breathe = 1.0 + saturate(EFX_AL_StarburstPulsation) * 0.5 * sin(EFX_AL_Timer * 0.0015) + saturate(EFX_AL_StarburstFlickering) * 0.1 * sin(EFX_AL_Timer * 0.012);
    // The Sprite Tint Mode, resolved through the centralized Custom Preset
    // table: Natural is the sprite's own tailored warm flare glow (the same
    // value the Sprite Tint control defaults to); Chroma couples the tint to
    // the flare-driving light's chromaticity (the combined Ghost + Chapman
    // field's own chroma - the scene's dominant light source in the flare
    // context, at zero extra fetch cost); Source keeps the sprite texture's
    // own color (the neutral 1.0 multiplier - the shipped Source Color
    // behavior); Warm / Cold apply the shared suite-wide palette; Custom
    // uses the Sprite Tint color. The tint reweights the sprite mask
    // per-channel - it never adds light.
    const float spriteFieldSum = field.r + field.g + field.b;
    const float3 spriteChroma = (spriteFieldSum > 1.0e-4) ? field * rcp(spriteFieldSum) : 1.0.xxx;
    const float3 spriteTint = EFX_ResolveColorPreset(EFX_AL_SpriteTintMode, float3(1.0, 0.85, 0.6),
                                                     EFX_AL_SpriteTint, 1.0.xxx, spriteChroma);
    return sprite * max(EFX_AL_SpriteBrightness, 0.0) * breathe * spriteTint;
}

// ===========================================================================
// the ambient dirt diffusion chain (implementation)
// ===========================================================================
// EFX_AL_AlDetectHigh: the quadratic bright-pass with the energy-redistributing
// color re-rotation (negative excess folded into the other channels,
// overshoot folded back; every channel clamped into [0,1]). Back buffer only.
void EFX_AL_AlDetectHigh(float4 vpos : SV_Position, float2 texcoord : TEXCOORD, out float4 x : SV_Target)
{
    // Mirror the composite's ambient-dirt gate: the composite only consumes
    // the diffusion output when intensity > 0 OR debug == 7. Without this
    // gate the 25-pass diffusion chain (this pass + 12 H + 12 V Gaussian
    // blurs at 1/16 res) runs its full work whenever Enable + UseAmbientDirt
    // are on, even when both intensities are 0 and no debug view reads the
    // output. The framework-texel reads are uniform (cheap) at this
    // resolution and far cheaper than the bright-pass detection body.
    // Texels 0 and 2 only (the Kernel's uniform-trio contract: kernel stages
    // that do not consume the depth-presence verdict never fetch texel 1).
    float4 EFX_FW0 = EFX_Kernel_Texel(0);
    float4 EFX_FW2 = EFX_Kernel_Texel(2);
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_AL_FrameCount);
    const int debugMode = EFX_Kernel_Debug(EFX_AL_Debug, EFX_FWActive, (int)EFX_FW2.a);
    // Light Intensity is the pathway's sole magnitude control (0 = the
    // composite is the identity, see the composite's Layer A block), so the
    // bypass verdict keys on it alone; Dirt Intensity 0 keeps the chain alive
    // (the clamped bright field still runs - its documented contract).
    if (!EFX_AL_Enable || !EFX_AL_UseAmbientDirt
        || (EFX_AL_AmbientDirtLightInt <= 0.0 && debugMode != 7))
    {
        x = 0;
        return;
    }
    x = EFX_SampleColor(texcoord);  // the shared clamped back-buffer read (the tex2D form, routed through the framework sampler)
    float maxChan = abs(max(x.r, max(x.g, x.b)));
    x = float4(x.rgb * (maxChan * maxChan), 1.0f);

    float baseGray = (x.r + x.g + x.b); baseGray /= 3;

    float nR = (x.r * 2) - baseGray;
    float nG = (x.g * 2) - baseGray;
    float nB = (x.b * 2) - baseGray;

    [flatten]
    if (nR < 0)
    {
        nG += nR / 2;
        nB += nR / 2;
        nR = 0;
    }
    [flatten]
    if (nG < 0)
    {
        nB += nG / 2;
        [flatten] if (nR > -nG / 2) nR += nG / 2; else nR = 0;
        nG = 0;
    }
    [flatten]
    if (nB < 0)
    {
        [flatten] if (nR > -nB / 2) nR += nB / 2; else nR = 0;
        [flatten] if (nG > -nB / 2) nG += nB / 2; else nG = 0;
        nB = 0;
    }

    [flatten]
    if (nR > 1)
    {
        nG += (nR - 1) / 2;
        nB += (nR - 1) / 2;
        nR = 1;
    }
    [flatten]
    if (nG > 1)
    {
        nB += (nG - 1) / 2;
        [flatten] if (nR + (nG - 1) < 1) nR += (nG - 1) / 2; else nR = 1;
        nG = 1;
    }
    [flatten]
    if (nB > 1)
    {
        [flatten] if (nR + (nB - 1) < 1) nR += (nB - 1) / 2; else nR = 1;
        [flatten] if (nG + (nB - 1) < 1) nG += (nB - 1) / 2; else nG = 1;
        nB = 1;
    }

    x.r = nR; x.g = nG; x.b = nB;
}

// EFX_AL_AlHGB: the horizontal diffusion pass (the 9-tap kernel; the
// per-pass center-threshold subtraction lives HERE in the default, not in
// the bright-pass; stepMult is the exact T=0 value 1.08 — the
// ping-pong timer shimmer is fixed to zero).
void EFX_AL_AlHGB(float4 vpos : SV_Position, float2 texcoord : TEXCOORD, out float4 hgb : SV_Target)
{
    // Same intensity + debug-7 gate as AlDetectHigh: when the output is
    // provably unused, the 9-tap Gaussian blur body is wasted work.
    // Texels 0 and 2 only (the Kernel's uniform-trio contract: kernel stages
    // that do not consume the depth-presence verdict never fetch texel 1).
    float4 EFX_FW0 = EFX_Kernel_Texel(0);
    float4 EFX_FW2 = EFX_Kernel_Texel(2);
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_AL_FrameCount);
    const int debugMode = EFX_Kernel_Debug(EFX_AL_Debug, EFX_FWActive, (int)EFX_FW2.a);
    if (!EFX_AL_Enable || !EFX_AL_UseAmbientDirt
        || (EFX_AL_AmbientDirtLightInt <= 0.0 && debugMode != 7))
    {
        hgb = 0;
        return;
    }
    const float sampleOffsets[5] = { 0.0, 2.4347826, 4.3478260, 6.2608695, 8.1739130 };
    const float sampleWeights[5] = { 0.16818994, 0.27276957, 0.111690125, 0.024067905, 0.0021112196 };

    hgb = tex2D(EFX_AL_AlInSampler, texcoord) * sampleWeights[0];
    hgb = float4(max(hgb.rgb - EFX_AL_AmbientDirtGate, 0.0), hgb.a);
    const float stepMult = 1.08;

    [flatten]
    if ((texcoord.x + sampleOffsets[1] * EFX_AL_AL_TEXEL.x) < 1.05)
        hgb += tex2D(EFX_AL_AlInSampler, texcoord + float2(sampleOffsets[1] * EFX_AL_AL_TEXEL.x, 0.0)) * sampleWeights[1] * stepMult;
    [flatten]
    if ((texcoord.x - sampleOffsets[1] * EFX_AL_AL_TEXEL.x) > -0.05)
        hgb += tex2D(EFX_AL_AlInSampler, texcoord - float2(sampleOffsets[1] * EFX_AL_AL_TEXEL.x, 0.0)) * sampleWeights[1] * stepMult;

    [flatten]
    if ((texcoord.x + sampleOffsets[2] * EFX_AL_AL_TEXEL.x) < 1.05)
        hgb += tex2D(EFX_AL_AlInSampler, texcoord + float2(sampleOffsets[2] * EFX_AL_AL_TEXEL.x, 0.0)) * sampleWeights[2] * stepMult;
    [flatten]
    if ((texcoord.x - sampleOffsets[2] * EFX_AL_AL_TEXEL.x) > -0.05)
        hgb += tex2D(EFX_AL_AlInSampler, texcoord - float2(sampleOffsets[2] * EFX_AL_AL_TEXEL.x, 0.0)) * sampleWeights[2] * stepMult;

    [flatten]
    if ((texcoord.x + sampleOffsets[3] * EFX_AL_AL_TEXEL.x) < 1.05)
        hgb += tex2D(EFX_AL_AlInSampler, texcoord + float2(sampleOffsets[3] * EFX_AL_AL_TEXEL.x, 0.0)) * sampleWeights[3] * stepMult;
    [flatten]
    if ((texcoord.x - sampleOffsets[3] * EFX_AL_AL_TEXEL.x) > -0.05)
        hgb += tex2D(EFX_AL_AlInSampler, texcoord - float2(sampleOffsets[3] * EFX_AL_AL_TEXEL.x, 0.0)) * sampleWeights[3] * stepMult;

    [flatten]
    if ((texcoord.x + sampleOffsets[4] * EFX_AL_AL_TEXEL.x) < 1.05)
        hgb += tex2D(EFX_AL_AlInSampler, texcoord + float2(sampleOffsets[4] * EFX_AL_AL_TEXEL.x, 0.0)) * sampleWeights[4] * stepMult;
    [flatten]
    if ((texcoord.x - sampleOffsets[4] * EFX_AL_AL_TEXEL.x) > -0.05)
        hgb += tex2D(EFX_AL_AlInSampler, texcoord - float2(sampleOffsets[4] * EFX_AL_AL_TEXEL.x, 0.0)) * sampleWeights[4] * stepMult;
}

// EFX_AL_AlVGB: the vertical diffusion pass (kernel, reads the H pass's
// output and writes back into the input texture — the ping-pong).
void EFX_AL_AlVGB(float4 vpos : SV_Position, float2 texcoord : TEXCOORD, out float4 vgb : SV_Target)
{
    // Same intensity + debug-7 gate as AlDetectHigh/AlHGB.
    // Texels 0 and 2 only (the Kernel's uniform-trio contract: kernel stages
    // that do not consume the depth-presence verdict never fetch texel 1).
    float4 EFX_FW0 = EFX_Kernel_Texel(0);
    float4 EFX_FW2 = EFX_Kernel_Texel(2);
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_AL_FrameCount);
    const int debugMode = EFX_Kernel_Debug(EFX_AL_Debug, EFX_FWActive, (int)EFX_FW2.a);
    if (!EFX_AL_Enable || !EFX_AL_UseAmbientDirt
        || (EFX_AL_AmbientDirtLightInt <= 0.0 && debugMode != 7))
    {
        vgb = 0;
        return;
    }
    const float sampleOffsets[5] = { 0.0, 2.4347826, 4.3478260, 6.2608695, 8.1739130 };
    const float sampleWeights[5] = { 0.16818994, 0.27276957, 0.111690125, 0.024067905, 0.0021112196 };

    vgb = tex2D(EFX_AL_AlOutSampler, texcoord) * sampleWeights[0];
    vgb = float4(max(vgb.rgb - EFX_AL_AmbientDirtGate, 0.0), vgb.a);
    const float stepMult = 1.08;

    [flatten]
    if ((texcoord.y + sampleOffsets[1] * EFX_AL_AL_TEXEL.y) < 1.05)
        vgb += tex2D(EFX_AL_AlOutSampler, texcoord + float2(0.0, sampleOffsets[1] * EFX_AL_AL_TEXEL.y)) * sampleWeights[1] * stepMult;
    [flatten]
    if ((texcoord.y - sampleOffsets[1] * EFX_AL_AL_TEXEL.y) > -0.05)
        vgb += tex2D(EFX_AL_AlOutSampler, texcoord - float2(0.0, sampleOffsets[1] * EFX_AL_AL_TEXEL.y)) * sampleWeights[1] * stepMult;

    [flatten]
    if ((texcoord.y + sampleOffsets[2] * EFX_AL_AL_TEXEL.y) < 1.05)
        vgb += tex2D(EFX_AL_AlOutSampler, texcoord + float2(0.0, sampleOffsets[2] * EFX_AL_AL_TEXEL.y)) * sampleWeights[2] * stepMult;
    [flatten]
    if ((texcoord.y - sampleOffsets[2] * EFX_AL_AL_TEXEL.y) > -0.05)
        vgb += tex2D(EFX_AL_AlOutSampler, texcoord - float2(0.0, sampleOffsets[2] * EFX_AL_AL_TEXEL.y)) * sampleWeights[2] * stepMult;

    [flatten]
    if ((texcoord.y + sampleOffsets[3] * EFX_AL_AL_TEXEL.y) < 1.05)
        vgb += tex2D(EFX_AL_AlOutSampler, texcoord + float2(0.0, sampleOffsets[3] * EFX_AL_AL_TEXEL.y)) * sampleWeights[3] * stepMult;
    [flatten]
    if ((texcoord.y - sampleOffsets[3] * EFX_AL_AL_TEXEL.y) > -0.05)
        vgb += tex2D(EFX_AL_AlOutSampler, texcoord - float2(0.0, sampleOffsets[3] * EFX_AL_AL_TEXEL.y)) * sampleWeights[3] * stepMult;

    [flatten]
    if ((texcoord.y + sampleOffsets[4] * EFX_AL_AL_TEXEL.y) < 1.05)
        vgb += tex2D(EFX_AL_AlOutSampler, texcoord + float2(0.0, sampleOffsets[4] * EFX_AL_AL_TEXEL.y)) * sampleWeights[4] * stepMult;
    [flatten]
    if ((texcoord.y - sampleOffsets[4] * EFX_AL_AL_TEXEL.y) > -0.05)
        vgb += tex2D(EFX_AL_AlOutSampler, texcoord - float2(0.0, sampleOffsets[4] * EFX_AL_AL_TEXEL.y)) * sampleWeights[4] * stepMult;
}

// ===========================================================================
// the flare chain (implementation)
// ===========================================================================
// GaussBlur22: the 21-tap separable Gaussian (weights normalized
// to ~1.0, sigma ~5 tap units); mult is in sampled-texture pixels. Used by
// both flare blur passes (at the verbatim mult 2 — the per-category
// softness lives inside each category's own shaping, not in the shared
// diffusion).
float4 EFX_AL_GaussBlur22(float2 coord, sampler tex, float mult, bool isBlurVert)
{
    float4 sum = 0;
    float2 axis = isBlurVert ? float2(0, 1) : float2(1, 0);

    const float weight[11] = {
        0.082607,
        0.080977,
        0.076276,
        0.069041,
        0.060049,
        0.050187,
        0.040306,
        0.031105,
        0.023066,
        0.016436,
        0.011254
    };

    [loop]
    for (int i = -10; i < 11; i++)
    {
        float currweight = weight[abs(i)];
        sum += tex2Dlod(tex, float4(coord.xy + axis.xy * (float)i * ReShade::PixelSize * mult, 0, 0)) * currweight;
    }

    return sum;
}

// GetDnB: the gated Chapman fetch — a threshold-detached normalized ramp
// (saturate((gray - threshold) / (1 - threshold)), one scalar per call; the
// chromatic character comes from the per-channel displacement in
// GetDistortedFocusTex).
float3 EFX_AL_GetDnB(float2 coords)
{
    // Threshold-detached gate: the Chapman Threshold only qualifies WHICH
    // light sources can cast Chapman ghosts (the normalized ramp reaches
    // 1.0 for a pure-white source at every threshold position; the 0.05
    // headroom floor keeps threshold 1.0 meaning 'only pure white'), while
    // the Chapman Intensity slider - applied at the chain's output in
    // FlarePS - alone governs the lenses' visibility. The former
    // (luminance - threshold) x Intensity gate made the intensity track the
    // threshold: raising the threshold dimmed the Chapman lenses themselves.
    float ramp = saturate((dot(EFX_SampleColor(coords).rgb, 0.333) - EFX_AL_ChapmanThreshold)
                          / max(1.0 - EFX_AL_ChapmanThreshold, 0.05));
    return ramp.xxx;
}

// GetDistortedFocusTex: the per-channel displaced fetch through the
// TWO-LEVEL defocused pre-gated Chapman source field (the ChapmanSource pass
// output below: the light field in RGB, the heavy defocus field in alpha).
// Channel c at sample_center + sample_vector * distortion.c - the same
// min-channel bounds-check quirk as the verbatim fetch - and each channel
// lerps its light-field value toward the heavy-field value by the melt
// factor. The melt is the chain's physical defocus progression: each
// successive internal reflection lands farther from the sensor's focal
// plane, so ghost j (j internal reflections) melts toward the heavy blob by
// j/count while the direct sample (j = 0) stays on the light field and the
// halo ring (the most-defocused element) reads the heavy field alone. This
// is what keeps structured sources physically correct: a neon sign's letters
// may show through the first ghost or two, then melt progressively into the
// soft chromatic blobs real lens ghost chains are made of, instead of
// refracting as a march of readable phantom copies.
float3 EFX_AL_GetDistortedFocusTex(float2 sample_center, float2 sample_vector, float3 distortion, float melt)
{
    float2 final_vector = sample_center + sample_vector * max(max(distortion.r, distortion.g), distortion.b);

    if (final_vector.x > 1.0 || final_vector.y > 1.0 || final_vector.x < -1.0 || final_vector.y < -1.0)
        return float3(0, 0, 0);
    else
    {
        // The red-channel fetch runs unconditionally (the same expression the
        // general path always performed) and the degenerate-coordinate
        // collapses (bit-identical) reuse it: (a) a zero sample vector (the
        // chain's first ghost, foffset = 0) lands all three channel fetches
        // on the identical coordinate; (b) an achromatic distortion (all
        // three channels equal - the documented "same three values =
        // achromatic ghosts" setting) does the same for every chain element.
        // In both cases sR/sG/sB read the identical texel, so the single
        // fetch supplies all three channels (the mutually exclusive branches
        // never duplicate a sampler expression - the suite's
        // redundant-sample policy).
        // Smooth defocus progression: the melt factor is eased
        // (smoothstep) so the light->heavy defocus transition between the
        // chain's successive ghosts glides instead of ramping linearly - the
        // first ghosts stay readable slightly longer and the melt into the
        // soft chromatic blobs lands more gradually. At melt 0 and 1 the eased
        // value is identical (0 -> 0, 1 -> 1), so the progression's endpoints
        // (the direct sample on the light field, the halo on the heavy field)
        // are unchanged.
        const float meltS = melt * melt * (3.0 - 2.0 * melt);
        float4 sR = tex2Dlod(EFX_AL_AnamASampler, float4(sample_center + sample_vector * distortion.r, 0.0, 0.0));
        const bool collapsed = all(sample_vector == 0.0)
                             || (distortion.r == distortion.g && distortion.g == distortion.b);
        if (collapsed)
        {
            return float3(lerp(sR.r, sR.a, meltS),
                          lerp(sR.g, sR.a, meltS),
                          lerp(sR.b, sR.a, meltS));
        }
        float4 sG = tex2Dlod(EFX_AL_AnamASampler, float4(sample_center + sample_vector * distortion.g, 0.0, 0.0));
        float4 sB = tex2Dlod(EFX_AL_AnamASampler, float4(sample_center + sample_vector * distortion.b, 0.0, 0.0));
        return float3(lerp(sR.r, sR.a, meltS),
                      lerp(sG.g, sG.a, meltS),
                      lerp(sB.b, sB.a, meltS));
    }
}

// ===========================================================================
// The FFT Diffraction Spike helpers (adapted from
// the FFT-diffraction-spike streak reference (the Diffraction Spike preset)).
// The analytic sinc (sin(v)/v) point-spread kernel: the diffraction pattern
// of a rectangular/slit aperture - the authentic anamorphic streak core that
// produces the horizontal luminous streak with the central lobe and the
// diminishing side lobes that taper at the edges. Evaluated inline in the
// forward pass (EFX_AL_AnamStreakPS) over the Sobol-jitter multiplier range,
// alongside the soft-bounded sinc radial envelope and the cone-overlap
// desaturation. Technique inspiration only - no bloom functionality ported.
// ===========================================================================

// The soft-bounded sinc radial envelope (the FFT diffraction-spike
// reference's upper_sinc). A soft-knee on the sinc argument so the streak's
// reach falloff is well-formed (the 1/r tail that extends the streak across
// the screen).
float EFX_AL_UpperSinc(float x)
{
    float softlim = x / pow(1.0 + pow(abs(x / 1.5707963), 4.0), 0.25);
    return abs(x) < 1e-5 ? 1.0 : sin(softlim) / x;
}

// The cone-overlap desaturation (the FFT diffraction-spike reference's cone_overlap).
// Simulates the physical chromatic overlap of the lens coatings (~1.4% lerp
// to gray - subtle but physically motivated).
float3 EFX_AL_ConeOverlap(float3 c)
{
    float k = 0.4 * 0.33;
    k *= k;
    return lerp(c, dot(c, 0.3333333), k * 0.8);
}

// ===========================================================================
// the anamorphic streak chain (the Chapman-methodology rebuild)
// ===========================================================================
// EFX_AL_AnSourceGate: the Chapman source gate — the hue-preserving per-
// channel excess above the Source Threshold, smoothstepped, scaling the
// ORIGINAL rgb (the streak keeps the source's own hue).
float3 EFX_AL_AnSourceGate(float2 coords)
{
    float3 c = EFX_SampleColor(coords).rgb;
    // The effective gate floor 0.85 + the adaptive ramp. The prior 0.25
    // floor still let ordinary mid-bright scene content (0.3-0.8) partially
    // pass, and the streak's DC-normalized row sum then amplified that
    // residue across the entire display at low slider positions (the user-
    // visible "threshold 0 floods the screen" regression). 0.85 restricts
    // the gate to genuinely intense sources at ANY slider position - ordinary
    // scene content at or below 0.85 can never spawn streaks - while the ramp
    // width adapts to the remaining headroom (3 x (1 - t), the maximum
    // per-channel excess sum of a pure-white pixel) so a pure-white source
    // always saturates the gate exactly and the slider stays meaningful all
    // the way up to the strictest only-pure-white setting.
    const float t = max(EFX_AL_AnamorphicSourceThreshold, 0.85);
    const float rampW = max(3.0 * (1.0 - t), 0.02);
    float3 bC = max(c - t.xxx, 0.0);
    float bright = dot(bC, 1.0);
    bright = smoothstep(0.0f, rampW, bright);
    return lerp(0.0, c, bright);
}

// AnamorphicSource: the Chapman source-detection pass — the threshold-gated,
// hue-preserving source field with the Light Source Size dilation (a bounded
// disc average that gives the streak core the source's apparent dimensions;
// the streak brightness scales with the source's apparent area). Writes the
// source field into the flare texture's first slot (free until FlarePS).
void EFX_AL_AnamSourcePS(float4 vpos : SV_Position, float2 texcoord : TEXCOORD, out float4 srcOut : SV_Target)
{
    srcOut = 0;
    // The sibling anamorphic-chain stages' framework-resolved diagnostic
    // routing: the keep-alive verdict follows the framework's global Debug
    // routing (EFX_Kernel_Debug) exactly like StreakPS / SoftPS / FlarePS.
    // The former raw-local form kept this pass zero-filled while the
    // framework-routed streak views (8/9) were alive, so the Source pass's
    // contribution to the routed view was empty. Texels 0 and 2 only (the
    // Kernel's uniform-trio contract: stages that do not consume the
    // depth-presence verdict never fetch texel 1; the streak near-depth floor
    // below samples depth directly, not through the control texel).
    const float4 EFX_FW0AnamSrc = EFX_Kernel_Texel(0);
    const float4 EFX_FW2AnamSrc = EFX_Kernel_Texel(2);
    const bool fwActiveAnamSrc = EFX_Kernel_FrameworkActive(EFX_FW0AnamSrc, EFX_AL_FrameCount);
    const int debugModeAnamSrc = EFX_Kernel_Debug(EFX_AL_Debug, fwActiveAnamSrc, (int)EFX_FW2AnamSrc.a);
    // The same intensity gate the sibling anamorphic-chain stages apply: the
    // source detection's target (FlareTex1) is consumed only by the streak
    // pass - which skips at zero intensity (and FlarePass0 overwrites the
    // target afterwards) - so its 14-tap detection ladder was provably dead
    // work at Streak Intensity 0. The diagnostic keep-alive semantics match
    // the siblings (the streak/soft passes zero-fill under the diagnostic).
    if (!EFX_AL_Enable || !EFX_AL_UseAnamorphic
        || (EFX_AL_AnamorphicIntensity <= 0.0 && debugModeAnamSrc != 8 && debugModeAnamSrc != 9))
        return;

    // Daytime bypass: sample a 5-point cross pattern to estimate average brightness.
    float daytimeAtten = 1.0;
    [flatten] if (EFX_AL_AnamorphicDaytimeBypass)
    {
        float2 screenCenter = float2(0.5, 0.5);
        float2 sampleOffsets[5] = {
            float2(0.0, 0.0), float2(0.25, 0.0), float2(-0.25, 0.0),
            float2(0.0, 0.25), float2(0.0, -0.25)
        };
        float avgLuma = 0.0;
        [unroll] for (int s = 0; s < 5; s++)
            avgLuma += EFX_Luma(EFX_SampleColor(screenCenter + sampleOffsets[s]).rgb);
        avgLuma *= 0.2;
        // Edge-order guard (the suite's degenerate-smoothstep policy): equal
        // or inverted threshold pairs are the undefined smoothstep form.
        // Sorting the edges keeps the ramp finite and monotone for every
        // preset (an inverted pair ramps in the same bypass-at-brightness
        // direction; a collapsed pair widens to the minimum span). Valid
        // night < day presets resolve bit-identically.
        const float bypassLo = min(EFX_AL_AnamorphicNighttimeThreshold, EFX_AL_AnamorphicDaytimeThreshold);
        const float bypassHi = max(max(EFX_AL_AnamorphicNighttimeThreshold, EFX_AL_AnamorphicDaytimeThreshold), bypassLo + 1.0e-4);
        float bypassFactor = smoothstep(bypassLo, bypassHi, avgLuma);
        // Full-brightness early-out (the ramp factor is exactly 0 above the
        // band, so the detected field is provably zero - the ladder is
        // skipped exactly like the shipped hard cut). Inside the band the
        // continuous factor scales the detected field: the documented
        // pop-free transition (the former `>= 0.5` cut snapped the streaks
        // off in a single frame at the band midpoint despite the tooltip's
        // "free of popping" promise).
        if (bypassFactor >= 1.0)
            return;
        daytimeAtten = 1.0 - bypassFactor;
    }

    float3 acc = EFX_AL_AnSourceGate(texcoord) * (2.0 * daytimeAtten);
    // Per-axis pixel radius (a disc isotropic in PIXELS): the prior scalar
    // (PixelSize.x only) applied the horizontal UV radius to the vertical
    // axis too, so at 16:9 the "disc" was a 10 x 5.6 px ellipse and the
    // documented "~20 px source at 1080p" held only horizontally.
    const float2 r = clamp(EFX_AL_AnamorphicSourceSize, 0.0, 2.0) * 10.0 * ReShade::PixelSize;
    // The bounded 8-direction disc (center-weighted 2:8), gated per tap so
    // the dilation spreads already-gated light (the source grows without
    // dragging in sub-threshold content).
    const float2 discDirs[8] = {
        float2( 1.000,  0.000), float2(-1.000,  0.000),
        float2( 0.000,  1.000), float2( 0.000, -1.000),
        float2( 0.707,  0.707), float2(-0.707,  0.707),
        float2( 0.707, -0.707), float2(-0.707, -0.707)
    };
    [unroll]
    for (int i = 0; i < 8; ++i)
        acc += (r.x > 0.0) ? EFX_AL_AnSourceGate(texcoord + discDirs[i] * r) : 0.0;
    // Zero-radius collapse: at Source Size <= 0 (the documented "the pixel
    // itself is the source" setting) the clamped radius is (0,0), so all
    // eight disc taps sample exactly texcoord - duplicates of the center tap
    // already in acc. The per-tap guard skips them (bit-identical there);
    // every positive radius is untouched.
    // Anamorphic-only near-depth floor (renamed EFX_AL_StreakNearDepthFloor;
    // ): suppresses sources nearer than the floor (near lights,
    // subtitle text) so they never spawn streaks, while the Ghost and Chapman
    // flares are unaffected. Decoupled from Override Depth Buffer and the
    // effect-wide Depth Layer system: this gate samples depth directly via
    // EFX_SampleDepth so the culling works whether or not Override Depth Buffer
    // is enabled (the prior EFX_Kernel_DepthState/EFX_Kernel_DepthGate form
    // inherited the OverrideDepth / framework resolution path, which silently
    // disabled the cull whenever Override was off and the framework was
    // inactive). 0.0 (the default) skips the depth fetch entirely
    // (bit-identical to the disabled-gate behavior). A fixed 0.02 softness
    // feathers the boundary so the gate never shows as a visible edge.
    if (EFX_AL_StreakNearDepthFloor > 0.0)
    {
        const float streakFloor = saturate(EFX_AL_StreakNearDepthFloor);
        const float depth = EFX_SampleDepth(texcoord);
        const float gate = smoothstep(max(streakFloor - 0.02, 0.0),
                                      min(streakFloor + 0.02, 1.0), depth);
        acc *= gate;
    }
    srcOut = float4(acc * 0.1, 1.0);
}

// AnamorphicStreak: the FFT diffraction-spike reference's forward convolution,
// rebuilt around the components that make the reference produce its streak:
// (1) the ANALYTIC sinc diffraction kernel, evaluated per tap and
// averaged over the reference's Sobol jitter range (3 sub-samples) so the
// kernel is the reference's smooth jitter-averaged point-spread profile;
// (2) the soft-knee t0 (Streak Width) and the soft-bounded sinc radial
// envelope (Streak Length) shaping the profile's reach; (3) the chromatic
// ringing with the per-channel spectral phase (the Streak
// Ringing + Streak Spectral sliders are now unified under the Anamorphic CA
// Visibility slider); (4) the reference's mask-square rectification (kernel^2);
// and (5) the PER-CHANNEL DC-NORMALIZATION over the tap grid (the kernel
// weights sum to the fixed internal-reflection gain) -
// the vital piece: the source field's brightness genuinely redistributes
// along the row, then the fixed internal-reflection gain lifts the
// normalized field to flare brightness (the flare chain composites at the
// verbatim 0.25 scale behind the sprite mask). Twenty quadratic-spaced
// bilateral tap pairs walk each blade direction (Rotation spins the
// pattern; Streak Count adds rotational duplicates at even TAU/blades
// steps, sharing the kernel); the anamorphic axis stretch (Ratio) scales
// the offsets. The doubled pair count (the former ten) halves every tap
// gap so the bright core of the streak reads as ONE CONTINUOUS LINE
// instead of disconnected circular elements (the user-visible beading:
// the visible kernel energy concentrates in the first taps, where ten
// pairs left up to 27 px holes between the bright core beads). No Flare
// Geometry, no Star Rays - the cross-section comes from the Spread pass
// below. The pre-gain magnitude rides the alpha channel for the
// Anamorphic Flares diagnostic view.
void EFX_AL_AnamStreakPS(float4 vpos : SV_Position, float2 texcoord : TEXCOORD, out float4 streakOut : SV_Target)
{
    streakOut = 0;

    // The diagnostic keep-alive: the streak field stays alive at zero
    // intensity while the flare/streak diagnostic views need it. The
    // framework uniform-trio contract (EchelonFX_Kernel.fxh) requires every
    // framework-consuming pass to fetch texels 0 and 1 exactly once; this
    // debug-routing-only pass consumes the Active sentinel (texel 0) and the
    // debug routing (texel 2) and carries the texel-1 fetch for the
    // uniform-trio pairing invariant.
    const float4 EFX_FW0Streak = EFX_Kernel_Texel(0);
    // Texel 1 pairs the uniform trio AND feeds the streak-axis CA resolution
    // below (the centralized caMode/caStrength global values live in its
    // .z/.w channels - the former "unused locally" note went stale when the
    // CA resolution moved into this pass).
    float4 EFX_FW1Streak = EFX_Kernel_Texel(1);
    float4 EFX_FW2Streak = EFX_Kernel_Texel(2);
    // Freshness-aware framework verdict: this pass resolves framework VALUES
    // (the centralized CA mode/strength/spread through the Pick helpers and
    // the texel-9 spread global), not just the debug routing - the magic-only
    // form stayed true after the framework technique was disabled (the control
    // texels persist), so the streak baked stale framework CA while the
    // composite had already reverted to its local/fallback CA.
    const bool fwActiveStreak = EFX_Kernel_FrameworkActive(EFX_FW0Streak, EFX_AL_FrameCount);
    const int debugModeStreak = EFX_Kernel_Debug(EFX_AL_Debug, fwActiveStreak, (int)EFX_FW2Streak.a);

    if (!EFX_AL_Enable || !EFX_AL_UseAnamorphic
        || (EFX_AL_AnamorphicIntensity <= 0.0 && debugModeStreak != 8 && debugModeStreak != 9))
        return;

    const int blades = clamp(EFX_AL_AnamorphicStreaks, 1, 16);
    const float rotation = saturate(EFX_AL_AnamorphicRotation);
    const float lengthParam = clamp(EFX_AL_AnamorphicLength, 0.0, 4.0);
    const float sharpness = saturate(EFX_AL_AnamorphicSharpness);
    const float widthParam = saturate(EFX_AL_AnamorphicWidth * 0.25);
    // SIGNED (the reference's own form): the saturate lives on the axis
    // product below, so negative values reach it - the entire negative range
    // of the slider was dead before (it saturated to 0 and rendered
    // bit-identically to Ratio 0 while the tooltip promised a vertical
    // stretch).
    const float ratio = EFX_AL_AnamorphicRatio;
    // Streak Ringing and Streak Spectral were removed; the
    // chromatic ringing frequency and the per-channel spectral phase offset
    // are now BOTH driven by EFX_AL_AnamorphicCAVisibility (the additive CA
    // visibility for the anamorphic streak). The former Streak Ringing drove
    // the concentric intensity modulation frequency (the chromatic ringing
    // component of the streak's CA); the former Streak Spectral drove the
    // per-channel phase offset (the chromatic separation itself). Both are
    // unified under the Anamorphic CA Visibility slider — at 0 (the default)
    // there is no chromatic ringing and no per-channel spectral offset
    // (bit-identical to the all-achromatic-streak path); at 1 the full
    // concentric ringing frequency (exp2(9) - 1 = 511) and the full per-
    // channel phase offset (green 1x, blue 2x, red 0x) apply.
    // The streak's chromatic ringing is a CA contribution: like the sibling
    // additive term below (anamCAVis) it applies only while Override
    // Chromatic Aberration is on - the former ungated form baked the spectral
    // phase into the streak with the override off, against the tooltip.
    const float spectralAmount = EFX_AL_OverrideCA ? saturate(EFX_AL_AnamorphicCAVisibility) : 0.0;
    const float ringing = spectralAmount; // the chromatic ringing component
    const float spectral = spectralAmount; // the per-channel phase offset

    // The sinc-argument frequency, GRID-MATCHED: the reference evaluates
    // the kernel analytically at every mask pixel (its 2000.0 constant); a
    // forward pass samples it at twenty tap pairs, so the frequency maps to
    // the grid (exp2(3.5 + 2*Sharpness), ~11..45) and the 3-sub-sample
    // jitter average reproduces the reference's 32-tap Sobol smoothing.
    const float kernelFreq = exp2(3.5 + 2.0 * sharpness);
    // The soft-knee (the reference t0: r / (1 + r / saturate(1 - pow(width, 0.05)*0.999))).
    const float softKnee = max(saturate(1.0 - pow(widthParam, 0.05) * 0.999), 1e-4);
    // The radial envelope scale (the reference upper_sinc arg), clamped so
    // the envelope stays resolvable on the tap grid at extreme settings.
    const float envScale = min(exp2(10.0 - 10.0 * lengthParam), 40.0);
    // The streak span (the tap reach in pixels): the tap offsets are the
    // squared fractions of this span, so the span sets BOTH the reach and
    // the tap density. With the twenty-pair grid the ten brightest core
    // taps sit within the first quarter of the span (gaps up to ~14.25 px at
    // the 300 px base cap), which the source-size dilation and the cross-
    // section pass bridge into one cohesive line; Streak Stretch extends the
    // cap (up to 900 px) for an extended visual length.
    // Length beyond 1.0 additionally extends the span cap (up to +1200 px at
    // the 2.0 maximum) so the visible streak keeps growing with the slider.
    // The Streak Spread slider (EFX_AL_AnamorphicSpread) was
    // retired; the tap deposits' horizontal span is the natural span at every
    // Length / Width combination (bit-identical to the slider's neutral 1.0).
    const float spanPx = min(24.0 * exp2(9.0 * lengthParam), 300.0 + 600.0 * widthParam + 1200.0 * max(lengthParam - 1.0, 0.0)) * ReShade::PixelSize.x;
    // The streak compaction and stretch (the reference Ratio, extended):
    // positive stretches the streak along its axis (a longer streak);
    // negative COMPACTS the tap deposits so the flare shapes merge into one
    // continuous line instead of a series of dashes. The vertical scale
    // stays at 1 (the cross-section pass governs thickness).
    const float stretch = saturate(ratio) * 2.0;
    const float compact = max(-ratio, 0.0) * 0.6;
    const float2 axisScale = float2((1.0 + stretch) / (1.0 + compact), 1.0);
    // The chromatic ringing frequency (the reference: exp2(Ringing*9) - 1).
    const float ringFreq = exp2(ringing * 9.0) - 1.0;

    // Anamorphic CA resolution (hoisted ABOVE the kernel-weight loop): the
    // chromatic RINGING component inside that loop must share the DISPLACEMENT
    // component's anamCAActive gate (one consistent gating rule for the whole
    // anamorphic CA pair - see the ring note at the weight loop), so the
    // resolution block moved up from its former post-loop position. No
    // dependency inversion: the block reads only the uniform trio and the
    // Visibility slider resolved at the pass head.
    // Anamorphic CA Visibility: bake the chromatic
    // separation INTO the streak deposits themselves (a per-channel axis-
    // direction phase offset along bdir, applied to the streak taps below).
    // This is an ADDITIVE CA enhancement on top of the centralized
    // Implementation / CA Strength / CA Spread settings (it does NOT replace
    // them). Baking the CA into the streak taps confines the chromatic
    // separation to the streak deposits themselves (no back-buffer fetch), so
    // subtitle/UI text never receives a streak CA fringe. When Anamorphic CA
    // Visibility is 0 (the default), no per-channel displacement runs
    // (bit-identical). The centralized caMode / caStrength / caSpread are
    // resolved through the standard EFX_Kernel_PickI/PickF pattern
    // (the per-feature Anamorphic CA Override subcategory is retired; the
    // Streak-axis CA uses the centralized CA values). The
    // Anamorphic Application Mode is removed; the streak-axis CA ALWAYS runs
    // when the Anamorphic CA Visibility slider is > 0 (the former Plain-mode
    // skip is gone, the category now always composites via the Environmental
    // path; the dead always-true anamCAEnv flag was removed with it).
    // Resolve the centralized CA values through the same trio pattern the
    // composite uses (so the streak pass and the composite agree on the
    // caMode/caStrength).
    const int anamCAMode = EFX_Kernel_PickI(EFX_AL_OverrideCA, EFX_AL_CA, fwActiveStreak, (int)EFX_FW1Streak.z, EFX_KERNEL_CA_MODE);
    const float anamCAStrength = EFX_Kernel_PickF(EFX_AL_OverrideCA, EFX_AL_CAStrength, fwActiveStreak, EFX_FW1Streak.w, EFX_KERNEL_CA_STRENGTH);
    // The Visibility slider gates whether the CA runs at all. The
    // Anamorphic Application Mode was removed (always Environmental), so the
    // slider value passes through directly (no Plain-mode force to 0). The
    // per-feature CA enhancement is an Override Chromatic Aberration feature
    // exactly like its siblings (the sprite CA, the vignette CA and the
    // composite tail all gate on the override): with the override OFF the
    // framework's full-screen CA covers the frame and the local streak-axis
    // enhancement must stay inert - the former ungated form baked the
    // framework-resolved CA into the streak buffer, double-fringing the
    // frame and contradicting the tooltip.
    const float anamCAVis = EFX_AL_OverrideCA ? saturate(EFX_AL_AnamorphicCAVisibility) : 0.0;
    // CA Spread: framework global on control texel 9, with the local CA
    // Spread slider overriding when Override CA is enabled (the centralized
    // value). The texel-9 fetch carries the mirrored OverrideCA gate:
    // EFX_FW9Anam.x is read only inside the !OverrideCA branch of
    // anamCASpread, so the override-on configuration never reads the texel
    // (bit-identical; one control fetch saved per half-res streak pixel).
    const float4 EFX_FW9Anam = (!EFX_AL_OverrideCA && anamCAMode > 0 && fwActiveStreak) ? EFX_Kernel_Texel(9) : float4(1.0, 0.0, 0.0, 0.0);
    const float anamCASpread = EFX_AL_OverrideCA ? max(EFX_AL_CASpread, 0.0) : EFX_FW9Anam.x;
    // The per-channel offset distance in UV units (along bdir). The
    // magnitude mirrors the centralized EFX_CA_Source mode constants (mode 1 uses 0.05,
    // mode 2/3/4 use 0.04, mode 5 uses the aspect-corrected corner form —
    // for the streak we approximate mode 5 with the same 0.04 scalar since
    // the streak axis is independent of the screen aspect; the corner-
    // normalized metric the composite uses does not apply here). The offset
    // is a CONSTANT UV offset (not scaled by the tap distance t) so the
    // chromatic separation is uniform along the streak (the streak core
    // reads the same chromatic separation at every tap).
    const float anamCAEff = saturate(anamCAStrength) * anamCAVis;
    const bool anamCAActive = (anamCAMode > 0 && anamCAEff > 0.0);
    float anamCAOffsetUV = 0.0;
    if (anamCAActive)
    {
        const float mag = (anamCAMode == 1) ? 0.05 : 0.04;
        anamCAOffsetUV = anamCAEff * mag * max(anamCASpread, 0.0);
    }
    // Displacement actually active: at CA Spread 0 (its minimum, the
    // documented "0 collapses the channels into a single achromatic sample")
    // the per-channel offset is (0,0) and the six-fetch displaced form
    // resolves the same two coordinates the plain two-fetch form reads -
    // the plain form is bit-identical there and saves four fetches per tap
    // pair (x20 pairs x blades).
    const bool anamCADisplaced = anamCAActive && anamCAOffsetUV > 0.0;

    // Per-tap kernel: the jitter-averaged sinc (sin(v)/v) - the
    // rectangular/slit-aperture diffraction profile that produces the
    // horizontal luminous streak with the central lobe and the diminishing
    // side lobes that taper at the edges (the classic anamorphic look; the
    // circular Bessel-J1 Airy disc was the prior kernel). Averaged over the
    // reference's Sobol multiplier range (3 sub-samples at 0.1 / 0.6 / 1.1),
    // through the soft-knee. Blade-independent (the profile shape is shared;
    // only the direction differs per blade).
    // Flicker fix: the prior stratified-Halton sub-sampling with a
    // per-frame golden-ratio temporal phase decorrelated successive frames'
    // sub-sample positions, but on a stationary bright source the frame-to-
    // frame kernel change was large enough to read as a vibrating streak (the
    // per-frame sub-sample motion produced a high-frequency flicker that the
    // temporal averaging could not remove because each frame's kernel was
    // already a different snapshot). The fix reverts to the OLD file's approach:
    // FIXED sub-sample offsets `0.1 + 0.5 * float(s)` (0.1 / 0.6 / 1.1 — the
    // verbatim Sobol multiplier range the FFT reference uses) and NO temporal
    // phase advancement. The fixed offsets are bit-stable across frames — the
    // kernel weights are deterministic, so a stationary source renders an
    // identical streak every frame and the flicker disappears. The Taylor-
    // series sinc stabilization (1 - v^2/6 + v^4/120 ... for |v| < 1e-3) is
    // RETAINED from the prior form because it removes a small frame-to-frame
    // ULP swing in the `sin(v)/(v+1e-7)` form near v = 0 (the 1e-7 epsilon is
    // below the fp16 precision floor) — a separate, smaller numerical
    // instability that contributes to the streak's sub-pixel shimmer at the
    // very bright core.
    float kAvg[20];
    [unroll]
    for (int k = 1; k <= 20; ++k)
    {
        const float t = (float(k) / 20.0) * (float(k) / 20.0);
        const float t0 = t / (1.0 + t / softKnee);
        float ksum = 0.0;
        [unroll]
        for (int s = 0; s < 3; ++s)
        {
            // FIXED sub-sample offset (the flicker fix): the verbatim
            // Sobol multiplier range 0.1 / 0.6 / 1.1 from the FFT diffraction-
            // spike reference, with NO temporal phase advancement. The fixed
            // offsets are bit-stable across frames so a stationary bright source
            // renders an identical streak every frame.
            const float jy = 0.1 + 0.5 * float(s);
            const float v = jy * kernelFreq * t0;
            // Numerically stable sinc (sin(v)/v): the Taylor series
            // 1 - v^2/6 + v^4/120 ... is used for |v| < 1e-3 (the prior
            // sin(v)/(v+1e-7) form was unstable near v = 0 in fp16 - the 1e-7
            // epsilon is below the fp16 precision floor and the division
            // could swing by ~1 ULP frame-to-frame, contributing to the
            // flicker). The Taylor form is bit-stable across frames at small v.
            const float av = abs(v);
            const float sincVal = (av < 1e-3)
                ? (1.0 - v * v * 0.1666667)
                : sin(v) / v;
            ksum += sincVal;
        }
        kAvg[k - 1] = ksum * 0.3333333;
    }

    // Per-channel weights: kernel x envelope x spectral ringing, squared
    // (the reference's mask *= mask rectification - the signed Airy
    // oscillation becomes the all-positive diffraction profile), then
    // DC-normalized over the tap grid (the weights sum to the gain) and lifted by the fixed
    // internal-reflection gain (6.5) that puts the streak core at source
    // brightness through the verbatim 0.25 flare composite. The chromatic
    // ringing component follows the SAME anamCAActive gate the DISPLACEMENT
    // component applies (the resolution block hoisted above the loop): the
    // whole anamorphic CA enhancement - displaced fetches and kernel ringing
    // alike - obeys the Anamorphic CA Visibility tooltip's documented rule
    // ("Only active when Override Chromatic Aberration is enabled", through
    // the resolved anamCAMode/anamCAEff pair the displacement gate already
    // uses). With the gate closed the ring term collapses to its neutral 1.0
    // per channel - exactly the weights the visibility-0 default produces
    // (ringFreq = 0 there, cos(0) = 1), so the collapsed form is bit-identical
    // to the shipped achromatic path.
    float3 w[20];
    float3 wSum = 0.0.xxx;
    [unroll]
    for (int i = 1; i <= 20; ++i)
    {
        const float t = (float(i) / 20.0) * (float(i) / 20.0);
        const float env = EFX_AL_UpperSinc(t * envScale);
        const float3 ring = anamCAActive
            ? (0.75 + 0.25 * cos(t * ringFreq
            * (1.0 + float3(0.0, spectral, 2.0 * spectral)) * 0.05))
            : 1.0.xxx;
        float3 kc = kAvg[i - 1] * env * ring;
        kc *= kc;
        w[i - 1] = max(kc, 0.0);
        wSum += w[i - 1];
    }
    const float3 wScale = 6.5.xxx * rcp(max(wSum, 1e-6.xxx));
    [unroll]
    for (int n = 0; n < 20; ++n)
        w[n] *= wScale;

    // The blade fetches: bilateral tap pairs along each blade direction.
    // Blades space over [0, PI), not [0, TAU): every blade is ALREADY a
    // bilateral (±tap) full line, so an antipodal blade (angle + PI) re-taps
    // exactly the same texel set with weights that sum to the same total -
    // the former TAU spacing made every even count waste half its blades
    // (2 rendered ONE line, 4 two, 8 four) and doubled each visible line's
    // energy against the odd counts. PI spacing makes N blades = N distinct
    // lines (2 is genuinely a cross, as the tooltip documents); blades = 1
    // is bit-identical (a single blade at the same angle).
    // The outer blade loop is [loop] (dynamic, uniform-bound) so the full
    // 1-16 blade range renders correctly; the inner sampling loops stay
    // [unroll] at 10 trips each (below the X3511 threshold for unrolled
    // texture-sampling loops). Every fetch inside the loop uses explicit
    // LOD-0 sampling (tex2Dlod): the flare chain's render targets are
    // single-mip resources, so the form is bit-identical to tex2D, and it
    // keeps implicit-derivative instructions out of the dynamic loop (the
    // documented X3570/X3511 runtime-compile failure class: fxc rejects
    // gradient ops inside [fastopt]-lowered loops whose trip count it cannot
    // Prove constant - the same cure the fixes applied to the
    // SSGI/SSR/TemporalStabilization marches). The if (b < blades) guard is
    // retained for structural continuity (always-true under the loop bound,
    // compiler-eliminated).
    float3 streak = 0.0.xxx;

    [loop]
    for (int b = 0; b < blades; ++b)
    {
        if (b < blades)
        {
            const float bladeAngle = (float(b) / float(blades)) * 3.14159265 + rotation * 6.2831853;
            const float2 bdir = float2(cos(bladeAngle), sin(bladeAngle));
            // The per-channel CA offset along the blade direction (constant
            // per-blade — the streak-axis CA is uniform along the streak).
            const float2 caOff = bdir * anamCAOffsetUV;
            // The pair fetches split into two unrolled ten-iteration halves:
            // the twenty-pair grid halves every tap gap (the continuity fix)
            // while each unrolled sampling loop stays below the 16-trip
            // threshold where forced unrolls that sample become an X3511
            // driver-rejection risk. The halves accumulate in the same
            // j = 1..20 order, so the output is bit-identical to the single
            // twenty-iteration form.
            [unroll]
            for (int j = 1; j <= 10; ++j)
            {
                const float t = (float(j) / 20.0) * (float(j) / 20.0);
                const float2 off = bdir * (t * spanPx) * axisScale;
                // Center-pair fetches hoisted ahead of the branch: the green
                // center in the displaced form and the rgb pair in the plain
                // form are textually AND runtime identical coordinates, so a
                // single fetch per coordinate serves both branches (the
                // former dual-branch form paid 12 fetches per displaced tap
                // pair where 10 suffice and relied on compiler CSE for the
                // duplicated centers).
                const float3 centerPlus = tex2Dlod(EFX_AL_Flare1Sampler, float4(texcoord + off, 0.0, 0.0)).rgb;
                const float3 centerMinus = tex2Dlod(EFX_AL_Flare1Sampler, float4(texcoord - off, 0.0, 0.0)).rgb;
                float3 pair;
                [flatten] if (anamCADisplaced)
                {
                    // Per-channel displaced fetch red shifts
                    // forward along bdir (+caOff), blue shifts backward
                    // (-caOff), green stays at the center. The offset is
                    // the same on both sides of the pair (the streak is
                    // bilateral, so both the +off and -off sides get the
                    // same per-channel displacement). 4 fetches per tap
                    // (the center pair is shared with the plain form).
                    pair.r = tex2Dlod(EFX_AL_Flare1Sampler, float4(texcoord + off + caOff, 0.0, 0.0)).r
                           + tex2Dlod(EFX_AL_Flare1Sampler, float4(texcoord - off + caOff, 0.0, 0.0)).r;
                    pair.g = centerPlus.g + centerMinus.g;
                    pair.b = tex2Dlod(EFX_AL_Flare1Sampler, float4(texcoord + off - caOff, 0.0, 0.0)).b
                           + tex2Dlod(EFX_AL_Flare1Sampler, float4(texcoord - off - caOff, 0.0, 0.0)).b;
                }
                else
                {
                    pair = centerPlus + centerMinus;
                }
                streak += pair * (w[j - 1] * (0.5 / float(blades)));
            }
            [unroll]
            for (int j2 = 0; j2 < 10; ++j2)
            {
                const int j = 11 + j2;
                const float t = (float(j) / 20.0) * (float(j) / 20.0);
                const float2 off = bdir * (t * spanPx) * axisScale;
                // Center-pair hoist (see the first half above).
                const float3 centerPlus = tex2Dlod(EFX_AL_Flare1Sampler, float4(texcoord + off, 0.0, 0.0)).rgb;
                const float3 centerMinus = tex2Dlod(EFX_AL_Flare1Sampler, float4(texcoord - off, 0.0, 0.0)).rgb;
                float3 pair;
                [flatten] if (anamCADisplaced)
                {
                    pair.r = tex2Dlod(EFX_AL_Flare1Sampler, float4(texcoord + off + caOff, 0.0, 0.0)).r
                           + tex2Dlod(EFX_AL_Flare1Sampler, float4(texcoord - off + caOff, 0.0, 0.0)).r;
                    pair.g = centerPlus.g + centerMinus.g;
                    pair.b = tex2Dlod(EFX_AL_Flare1Sampler, float4(texcoord + off - caOff, 0.0, 0.0)).b
                           + tex2Dlod(EFX_AL_Flare1Sampler, float4(texcoord - off - caOff, 0.0, 0.0)).b;
                }
                else
                {
                    pair = centerPlus + centerMinus;
                }
                streak += pair * (w[j - 1] * (0.5 / float(blades)));
            }
        }
    }

    // The cone-overlap desaturation (the reference's physical chromatic
    // overlap of the lens coatings).
    streak = EFX_AL_ConeOverlap(streak);

    // The tint modes (the color mode), resolved through the centralized
    // Custom Preset table: Natural is the classic cool anamorphic blue (the
    // multi-layer coating wavelength response - the exact color the mode has
    // always carried); Chroma couples the tint to the streak's own gathered
    // light chroma (the dominant light source driving the streak, at zero
    // extra fetch cost); Source keeps the gated source's own hue (the neutral
    // 1.0 multiplier - the samples already carry the hue, the shipped
    // Source Color behavior); Warm is the warm halide variant of vintage
    // single-coated lenses (the shared suite-wide Warm palette); Cold the
    // shared cold-morning palette; Custom uses the Streak Tint color below.
    const float streakSum = streak.r + streak.g + streak.b;
    const float3 streakChroma = (streakSum > 1.0e-4) ? streak * rcp(streakSum) : 1.0.xxx;
    const float3 tint = EFX_ResolveColorPreset(EFX_AL_AnamorphicTintMode, float3(0.55, 0.75, 1.0),
                                               EFX_AL_AnamorphicTint, 1.0.xxx, streakChroma);
    float3 colored = streak * tint;

    // rgb carries the gain; alpha carries the pre-gain magnitude so the
    // Anamorphic Flares diagnostic view stays live at zero intensity.
    streakOut = float4(colored * EFX_AL_AnamorphicIntensity, EFX_Luma(colored));
}

// AnamorphicSpread: the vertical + horizontal cross-section pass - a bounded
// 5-tap vertical Gaussian and a matching 5-tap horizontal Gaussian whose
// radii are governed by Streak Sharpness (the consolidated former Streak
// Spread: a sharp kernel yields a razor-thin core, a soft kernel a thicker,
// softer bar). The horizontal term is the streak's continuity bridge: the
// forward convolution samples the source field at discrete tap positions,
// so without an along-the-line smoothing the individual tap deposits read
// as disconnected circular elements - the horizontal Gaussian widens each
// deposit into an overlapping dash and the streak reads as one continuous
// line. Runs exactly when the streak pass runs (the same
// uniform-coherent gate, so the blurred field and the magnitude alpha it
// feeds FlarePS are always in phase); a skipped run zero-fills the target,
// which is bit-identical to blurring the zero field the skipped streak pass
// left behind.
void EFX_AL_AnamSoftPS(float4 vpos : SV_Position, float2 texcoord : TEXCOORD, out float4 softOut : SV_Target)
{
    softOut = 0;
    // The framework uniform-trio contract (EchelonFX_Kernel.fxh): texels 0
    // and 1 exactly once per framework-consuming pass. This debug-routing-
    // only pass consumes the Active sentinel (texel 0) and the debug routing
    // (texel 2) and carries the texel-1 fetch for the pairing invariant.
    const float4 EFX_FW0Soft = EFX_Kernel_Texel(0);
    float4 EFX_FW1Soft = EFX_Kernel_Texel(1); // the uniform-trio pairing invariant; unused locally
    float4 EFX_FW2Soft = EFX_Kernel_Texel(2);
    // Freshness-aware verdict: the Kernel's single source for the
    // framework-active state (the magic-only form persisted after the
    // framework technique was disabled).
    const bool fwActiveSoft = EFX_Kernel_FrameworkActive(EFX_FW0Soft, EFX_AL_FrameCount);
    const int debugModeSoft = EFX_Kernel_Debug(EFX_AL_Debug, fwActiveSoft, (int)EFX_FW2Soft.a);

    // The streak pass's own gate, mirrored: when the streak field is
    // provably zero (master off, category off, or zero intensity with no
    // streak diagnostic active) the normalized blur of zeros is zeros and
    // the 9 cross-section taps are skipped entirely (bit-identical output;
    // ChapmanSource re-fills AnamTexA afterwards either way).
    if (!EFX_AL_Enable || !EFX_AL_UseAnamorphic
        || (EFX_AL_AnamorphicIntensity <= 0.0 && debugModeSoft != 8 && debugModeSoft != 9))
        return;
    const float sharpnessS = saturate(EFX_AL_AnamorphicSharpness);
    const float heightParam = saturate(EFX_AL_AnamorphicHeight * 0.25);
    const float radius = (0.5 + 8.0 * (1.0 - sharpnessS) + heightParam * 32.0) * ReShade::PixelSize.y;
    // The horizontal continuity bridge, SPAN-MATCHED: the forward
    // convolution's consecutive tap deposits sit up to (2j+1)/400 of the
    // span apart (the quadratic tap distribution), so the bridge radius
    // floors at a span fraction that covers those gaps at every Sharpness
    // and Length - the deposits compact into one continuous streak instead
    // of a series of dashes. The Sharpness-keyed term keeps a sharp kernel a
    // razor-thin line vertically, still bridged horizontally along the
    // streak's length.
    const float lengthParamS = clamp(EFX_AL_AnamorphicLength, 0.0, 4.0);
    // The Streak Spread slider (EFX_AL_AnamorphicSpread) was
    // retired; the cross-section bridge tracks the natural span at every
    // Length / Width combination (bit-identical to the slider's neutral 1.0).
    // The Width term is the forward pass's own mapping (saturate(Width * 0.25),
    // StreakPS): the former saturate(Width) here made the bridge's span cap
    // 300 + 600 at Width 1.0 while the deposits it bridges spanned 300 + 150
    // - the bridge radius was 2x too wide (an over-blurred, dimmed streak)
    // and only matched the forward pass at Width 0 and 4.
    const float spanPxS = min(24.0 * exp2(9.0 * lengthParamS), 300.0 + 600.0 * saturate(EFX_AL_AnamorphicWidth * 0.25) + 1200.0 * max(lengthParamS - 1.0, 0.0));
    // Streak Blend: the along-axis bridge radius widens with the
    // Streak Blend slider (up to 4x at the maximum) so the forward pass's
    // discrete tap deposits merge into one seamless, continuous streak. The
    // deposits' POSITIONS never move - the widening only fills the space
    // between them (the deposit centers are exactly where the forward
    // convolution placed them); the vertical cross-section radius is
    // untouched, so the streak's thickness is unaffected, and the fixed
    // kernel normalization below keeps the streak's brightness constant while
    // the shapes merge. At the default 0 the reference bridging applies
    // unchanged (bit-identical).
    const float blendS = saturate(EFX_AL_AnamorphicBlend);
    const float radiusX = max((2.0 + 14.0 * (1.0 - sharpnessS)) * ReShade::PixelSize.x,
                              spanPxS * ReShade::PixelSize.x * (0.035 + 0.085 * (1.0 - sharpnessS)))
                        * (1.0 + blendS * 3.0);
    const float w1 = exp2(-0.5);
    const float w2 = exp2(-2.0);
    float4 sum = tex2D(EFX_AL_AnamASampler, texcoord);
    sum += (tex2D(EFX_AL_AnamASampler, texcoord + float2(0.0, radius))
          + tex2D(EFX_AL_AnamASampler, texcoord - float2(0.0, radius))) * w1;
    sum += (tex2D(EFX_AL_AnamASampler, texcoord + float2(0.0, 2.0 * radius))
          + tex2D(EFX_AL_AnamASampler, texcoord - float2(0.0, 2.0 * radius))) * w2;
    sum += (tex2D(EFX_AL_AnamASampler, texcoord + float2(radiusX, 0.0))
          + tex2D(EFX_AL_AnamASampler, texcoord - float2(radiusX, 0.0))) * w1;
    sum += (tex2D(EFX_AL_AnamASampler, texcoord + float2(2.0 * radiusX, 0.0))
          + tex2D(EFX_AL_AnamASampler, texcoord - float2(2.0 * radiusX, 0.0))) * w2;
    softOut = sum * rcp(1.0 + 4.0 * w1 + 4.0 * w2);
}

// ChapmanSource: the defocused Chapman source pass - the GetDnB gate law
// (max(0, gray - threshold) * intensity) evaluated into a TWO-LEVEL
// DEFOCUSED field: the light field (the two-ring 9-tap disc at the Chapman
// Defocus radius, published in RGB) and the heavy defocus field (a two-ring
// 17-tap disc at 3x that radius, published in alpha). Physical basis:
// internal-reflection ghosts are defocused images of the source AND the
// defocus grows along the chain - each successive reflection lands farther
// from the sensor's focal plane - so the chain's fetch lerps light->heavy by
// the ghost's chain position (see GetDistortedFocusTex). This is what keeps
// structured sources physically correct: point sources bead normally while
// extended structure (a neon sign's letters) melts progressively into the
// soft chromatic blobs real lens ghosts are made of, instead of refracting
// as a march of readable phantom copies. Writes into AnamTexA - free
// between the anamorphic cross-section pass and FlarePS. Disabled
// categories write zero (the runtime-if pattern).
void EFX_AL_ChapmanSourcePS(float4 vpos : SV_Position, float2 texcoord : TEXCOORD, out float4 srcOut : SV_Target)
{
    srcOut = 0;
    // The diagnostic routing (the flare-buffer view keeps the defocused
    // source field alive at zero intensity — the always-live diagnostic
    // policy; the FlarePS Chapman block mirrors this exemption so a
    // Chapman-only setup at Intensity 0 still renders into the view). The
    // framework uniform-trio contract (EchelonFX_Kernel.fxh): texels 0 and 1
    // exactly once per framework-consuming pass. Freshness-aware verdict (the
    // Kernel's single source for the framework-active state): the magic-only
    // form stayed true after the framework technique was disabled while its
    // control texels persisted, so this keep-alive routed to a stale global
    // Debug view that the composite (freshness-aware) had already dropped.
    const float4 EFX_FW0Chapman = EFX_Kernel_Texel(0);
    float4 EFX_FW1Chapman = EFX_Kernel_Texel(1); // the uniform-trio pairing invariant; unused locally
    float4 EFX_FW2Chapman = EFX_Kernel_Texel(2);
    const bool fwActiveChapman = EFX_Kernel_FrameworkActive(EFX_FW0Chapman, EFX_AL_FrameCount);
    const int debugModeChapman = EFX_Kernel_Debug(EFX_AL_Debug, fwActiveChapman, (int)EFX_FW2Chapman.a);
    // Zero-intensity early-out: a Chapman Intensity of 0 provably
    // suppresses the whole category (its own documented contract), so the
    // 25 full-res gate fetches of the defocus pass produce a field nothing
    // reads (the flare pass skips its Chapman block under the same
    // condition) - the zero fill matches the disabled-category pattern
    // bit-identically, except under the flare-buffer diagnostic keep-alive.
    if (!EFX_AL_Enable || !EFX_AL_ChapmanEnable
        || (EFX_AL_ChapmanIntensity <= 0.0 && debugModeChapman != 8))
        return;

    const float gated = EFX_AL_GetDnB(texcoord).r;
    // The defocus radii in full-resolution pixels (the pass renders at the
    // half-res target but samples the full-resolution back buffer), per-axis
    // so the discs stay isotropic in pixels at any aspect ratio. The light
    // multiplier (35) is tuned so extended source structure (neon-sign
    // letters, ~20-50 px tall at 1080p) softens at the default defocus 0.5
    // (radius ~18 px); the heavy field runs at 3x (55 px at default) where
    // the chain's far ghosts finish the melt into soft chromatic blobs.
    const float2 r = (1.0 + 35.0 * saturate(EFX_AL_ChapmanDefocus)) * ReShade::PixelSize;
    const float2 rH = 3.0 * r;
    const float2 d = r * 0.71;
    // --- The light field (the chain's near-source level) ---
    float accL = gated * 0.25;
    accL += (EFX_AL_GetDnB(texcoord + float2( r.x, 0.0)).r
          + EFX_AL_GetDnB(texcoord + float2(-r.x, 0.0)).r
          + EFX_AL_GetDnB(texcoord + float2(0.0,  r.y)).r
          + EFX_AL_GetDnB(texcoord + float2(0.0, -r.y)).r) * 0.125;
    accL += (EFX_AL_GetDnB(texcoord + float2( d.x,  d.y)).r
          + EFX_AL_GetDnB(texcoord + float2(-d.x,  d.y)).r
          + EFX_AL_GetDnB(texcoord + float2( d.x, -d.y)).r
          + EFX_AL_GetDnB(texcoord + float2(-d.x, -d.y)).r) * 0.0625;
    // --- The heavy field (the chain's far-ghost level): two isotropic rings
    //     at 0.5x and 1.0x the heavy radius, center shared with the light
    //     field; the inner ring keeps the light->heavy lerp spatially
    //     coherent and both rings keep the point-source blob smooth through
    //     the flare chain's 21-tap diffusion. Weights sum to 1.
    const float2 dH = rH * 0.71;
    float accH = gated * 0.2;
    accH += (EFX_AL_GetDnB(texcoord + float2( 0.5 * rH.x, 0.0)).r
          + EFX_AL_GetDnB(texcoord + float2(-0.5 * rH.x, 0.0)).r
          + EFX_AL_GetDnB(texcoord + float2(0.0,  0.5 * rH.y)).r
          + EFX_AL_GetDnB(texcoord + float2(0.0, -0.5 * rH.y)).r
          + EFX_AL_GetDnB(texcoord + float2( 0.5 * dH.x,  0.5 * dH.y)).r
          + EFX_AL_GetDnB(texcoord + float2(-0.5 * dH.x,  0.5 * dH.y)).r
          + EFX_AL_GetDnB(texcoord + float2( 0.5 * dH.x, -0.5 * dH.y)).r
          + EFX_AL_GetDnB(texcoord + float2(-0.5 * dH.x, -0.5 * dH.y)).r) * 0.0625;
    accH += (EFX_AL_GetDnB(texcoord + float2( rH.x, 0.0)).r
          + EFX_AL_GetDnB(texcoord + float2(-rH.x, 0.0)).r
          + EFX_AL_GetDnB(texcoord + float2(0.0,  rH.y)).r
          + EFX_AL_GetDnB(texcoord + float2(0.0, -rH.y)).r
          + EFX_AL_GetDnB(texcoord + float2( dH.x,  dH.y)).r
          + EFX_AL_GetDnB(texcoord + float2(-dH.x,  dH.y)).r
          + EFX_AL_GetDnB(texcoord + float2( dH.x, -dH.y)).r
          + EFX_AL_GetDnB(texcoord + float2(-dH.x, -dH.y)).r) * 0.0375;
    srcOut = float4(accL.xxx, accH);
}

// LensFlarePass0: the flare-field pass — the Ghost Flares and Chapman Flare
// categories accumulate into the combined field that ONE shared flare sprite
// (EFX_AL_FlareSpriteMask, the Flare Sprite subgroup) masks when Use Flare
// Sprite is on; the Anamorphic Flares category (read from its own chain)
// keeps its own adaptive sprite collection through EFX_AL_SpriteMask; and
// the ambient dirt interaction applies to the accumulated flare light.
// Disabled categories contribute nothing (the runtime-if pattern). The
// streak's pre-gain magnitude rides the buffer's alpha channel for the
// Anamorphic Flares diagnostic view (the composite consumes .rgb only).
void EFX_AL_FlarePS(float4 vpos : SV_Position, float2 texcoord : TEXCOORD, out float4 lens : SV_Target)
{
    lens = 0;
    // The combined Ghost + Chapman field: ONE shared flare sprite resolves
    // from this sum (the shared-sprite application below the category
    // blocks), so Ghost Flares and Chapman Flare never render two different
    // sprites at once - whichever categories are active share a single
    // sprite.
    float3 sharedFlareField = 0.0.xxx;

    // The effect's own diagnostic routing (the flare-buffer view keeps the
    // computation alive at zero strength — the always-live diagnostic policy).
    // The framework uniform-trio contract (EchelonFX_Kernel.fxh): texels 0
    // and 1 exactly once per framework-consuming pass. This debug-routing-
    // only pass consumes the Active sentinel (texel 0) and the debug routing
    // (texel 2) and carries the texel-1 fetch for the pairing invariant.
    // Freshness-aware verdict: the Kernel's single source for the
    // framework-active state (the magic-only form persisted after the
    // framework technique was disabled).
    const float4 EFX_FW0Flare = EFX_Kernel_Texel(0);
    float4 EFX_FW1Flare = EFX_Kernel_Texel(1); // the uniform-trio pairing invariant; unused locally
    float4 EFX_FW2Flare = EFX_Kernel_Texel(2);
    const bool fwActiveFlare = EFX_Kernel_FrameworkActive(EFX_FW0Flare, EFX_AL_FrameCount);
    const int debugModeFlare = EFX_Kernel_Debug(EFX_AL_Debug, fwActiveFlare, (int)EFX_FW2Flare.a);

    // --- The 19-ghost layout (the tables) --------------------
    if (EFX_AL_Enable && EFX_AL_UseLensFlare
        && (EFX_AL_GhostIntensity > 0.0 || debugModeFlare == 8))
    {
        const float3 lfoffset[19] = {
            float3(0.9, 0.01, 4),
            float3(0.7, 0.25, 25),
            float3(0.3, 0.25, 15),
            float3(1, 1.0, 5),
            float3(-0.15, 20, 1),
            float3(-0.3, 20, 1),
            float3(6, 6, 6),
            float3(7, 7, 7),
            float3(8, 8, 8),
            float3(9, 9, 9),
            float3(0.24, 1, 10),
            float3(0.32, 1, 10),
            float3(0.4, 1, 10),
            float3(0.5, -0.5, 2),
            float3(2, 2, -5),
            float3(-5, 0.2, 0.2),
            float3(20, 0.5, 0),
            float3(0.4, 1, 10),
            float3(0.00001, 10, 20)
        };
        const float3 lffactors[19] = {
            float3(1.5, 1.5, 0),
            float3(0, 1.5, 0),
            float3(0, 0, 1.5),
            float3(0.2, 0.25, 0),
            float3(0.15, 0, 0),
            float3(0, 0, 0.15),
            float3(1.4, 0, 0),
            float3(1, 1, 0),
            float3(0, 1, 0),
            float3(0, 0, 1.4),
            float3(1, 0.3, 0),
            float3(1, 1, 0),
            float3(0, 2, 4),
            float3(0.2, 0.1, 0),
            float3(0, 0, 1),
            float3(1, 1, 0),
            float3(1, 1, 0),
            float3(0, 0, 0.2),
            float3(0.012,0.313,0.588)
        };
        float2 lfcoord = 0;
        float3 lenstemp = 0;
        float2 distfact = texcoord.xy - 0.5;
        distfact.x *= BUFFER_ASPECT_RATIO;

        // Loop-invariant radial magnitude, hoisted out of the 19-ghost loop
        // and floored away from zero: the table carries a negative radial
        // exponent (entry 13), and at a pixel EXACTLY on the screen
        // center (length(distfact) == 0, e.g. odd-sized buffers)
        // pow(0, negative) = +inf and 0 x inf = NaN, which then smeared
        // through the sprite mask and the 21-tap blur as a NaN block. The
        // floor is a no-op for every other pixel (a half-texel is ~5e-4,
        // six orders of magnitude above 1e-7) and lands the center ghost at
        // the screen center with a finite weight instead.
        const float distLen2 = max(2.0 * length(distfact), 1.0e-7);

        // The GHOST category's Flare Sharpness shapes the gradient-disc
        // edge (the edge exponent; 0 = the verbatim linear falloff).
        const float ghostEdge = exp2(EFX_AL_GhostSharpness * 2.0);
        // The Ghost Flare Color Boost is hoisted ahead of the ghost
        // loop: besides the luminance-preserving chroma lift it already applied
        // to the combined field, it now also drives the per-ghost chroma
        // inheritance inside the loop (see the fetch below). At the default 0
        // the boost is inert everywhere (bit-identical).
        const float ghostBoost = max(EFX_AL_GhostColorBoost, 0.0);

        // Duplicate-table-entry dedup (bit-identical): entries 12 and 17 of
        // lfoffset are byte-identical triples, so both iterations compute the
        // identical lfcoord and the identical gated gray - one fetch feeds
        // both accumulations, and only the per-entry multipliers differ.
        float3 ghostDupSample = 0;
        for (int i = 0; i < 19; i++)
        {
            lfcoord.xy = lfoffset[i].x * distfact;
            lfcoord.xy *= pow(distLen2, lfoffset[i].y * 3.5);
            lfcoord.xy *= lfoffset[i].z;
            lfcoord.xy = 0.5 - lfcoord.xy;
            float2 tempfact = (lfcoord.xy - 0.5) * 2;
            float templensmult = clamp(1.0 - dot(tempfact, tempfact), 0, 1);
            templensmult = pow(templensmult, ghostEdge);
            float3 lenstemp1;
            if (i == 17)
                lenstemp1 = ghostDupSample; // == the entry-12 fetch (identical coordinate)
            else
            {
                // Per-ghost chroma inheritance: at the default Ghost
                // Flare Color Boost of 0 the ghosts read the verbatim monochrome
                // gray (bit-identical - the lffactors tints carry all the color);
                // when the boost is active the ghost sample blends its gray
                // toward the source's own chroma, so the per-ghost tint rides
                // the source's actual spectral content instead of a neutral
                // gray - the boost's "more prominent colors" contract now
                // carries the source's real colors through the whole chain
                // (same single fetch per ghost; no added sampling cost).
                float3 ghostSource = EFX_SampleColor(lfcoord.xy).rgb;
                lenstemp1 = lerp(dot(ghostSource, 0.333).xxx, ghostSource, ghostBoost * 0.6);
                if (i == 12) ghostDupSample = lenstemp1;
            }

            // Threshold/Intensity decoupling (the Chapman GetDnB
            // contract): the Ghost Threshold only qualifies WHICH light sources
            // cast ghosts - the normalized ramp reaches 1.0 for a pure-white
            // source at every threshold position (the 0.05 headroom floor keeps
            // threshold 1.0 meaning 'only pure white') - while the Ghost Flare
            // Intensity slider, applied at the field output below, alone governs
            // the ghosts' visibility. The former subtractive gate made the
            // intensity track the threshold: raising the threshold dimmed the
            // ghosts that passed it instead of only narrowing their source set.
            lenstemp1 = saturate((lenstemp1 - EFX_AL_GhostThreshold)
                                 / max(1.0 - EFX_AL_GhostThreshold, 0.05));
            lenstemp1 *= lffactors[i] * templensmult;

            lenstemp += lenstemp1;
        }

        float3 ghostField = lenstemp * EFX_AL_GhostIntensity;
        // Ghost Flare Color Boost: saturation-style chroma lift on
        // the ghost field. Colors intensify without increasing the overall
        // brightness (the field's luminance is preserved; only the chroma
        // spread around it grows). 0 keeps the field bit-identical.
        // The boost additionally drives the per-ghost chroma inheritance inside
        // the chain above (the ghosts inherit the source's own spectral content
        // proportionally to the boost), so the intensified chroma is the
        // source's real color rather than only the lffactors' fixed tints.
        if (ghostBoost > 0.0)
        {
            float ghostLuma = EFX_Luma(ghostField);
            ghostField = ghostLuma.xxx + (ghostField - ghostLuma.xxx) * (1.0 + ghostBoost);
        }
        // The GHOST category contributes to the SHARED flare-sprite field:
        // the sprite resolves once from the combined Ghost + Chapman field
        // (see the shared-sprite application below the category blocks).
        sharedFlareField += ghostField;
    }

    // --- The Chapman Flare category (fully independent) --------------
    // Zero-intensity skip: a Chapman Intensity of 0 provably suppresses the
    // whole category, so the chain's ~63 half-res fetches are skipped under
    // the same condition ChapmanSourcePS zero-fills its field (bit-identical
    // output, the documented suppression contract).
    if (EFX_AL_Enable && EFX_AL_ChapmanEnable
        && (EFX_AL_ChapmanIntensity > 0.0 || debugModeFlare == 8))
    {
        float2 sample_vector = (float2(0.5, 0.5) - texcoord.xy) * EFX_AL_ChapmanDispersal;
        // Guard against normalize() of a zero vector (the exact screen center)
        // to avoid NaN halo offsets — the guard.
        float2 halo_vector = (sample_vector.x == 0.0 && sample_vector.y == 0.0) ? float2(0.0, 0.0) : normalize(sample_vector) * EFX_AL_ChapmanHaloSize;

        // The CHAPMAN category's own Flare Sharpness scales the chain's
        // per-channel spectral spread (exp2 law, inverted from the retired
        // Flare Softness: positive = the channels converge for a tighter,
        // crisper flare; negative = disperse farther; 0 = the verbatim
        // dispersion).
        const float chapSoft = exp2(-EFX_AL_ChapmanSharpness);
        // The chain's defocus-progression guard (see GetDistortedFocusTex):
        // each successive internal reflection lands farther from the sensor's
        // focal plane, so ghost j melts toward the heavy defocus field by
        // j/count while the halo ring (the most-defocused element) reads the
        // heavy field alone.
        const float chapCount = max(float(EFX_AL_ChapmanCount), 1.0);
        // Loop-invariant: the chain's per-channel spectral spread is uniform
        // across every ghost - hoisted out of the loop (bit-identical value).
        const float3 chapDispersion = EFX_AL_ChapmanDispersion * chapSoft;

        float3 chaplens = EFX_AL_GetDistortedFocusTex(texcoord.xy + halo_vector, halo_vector, EFX_AL_ChapmanDispersion * 2.5f * chapSoft, 1.0).rgb;

        [loop]
        for (int j = 0; j < EFX_AL_ChapmanCount; ++j)
        {
            float2 foffset = sample_vector * float(j);
            // Progressive dispersion march: the per-ghost spectral
            // spread grows modestly along the chain (later internal reflections
            // disperse up to 1.5x the base dispersion) - the physically
            // motivated refinement that real multi-element ghost chains show:
            // the first reflections stay crisp while the far end of the chain
            // fans out spectrally. The chain's first ghost (j = 0) keeps the
            // verbatim base dispersion exactly; the halo ring above is
            // unaffected.
            const float3 ghostDispersion = chapDispersion * (1.0 + 0.5 * (float(j) / chapCount));
            chaplens += EFX_AL_GetDistortedFocusTex(texcoord.xy + foffset, foffset, ghostDispersion, float(j) / chapCount).rgb;
        }

        chaplens *= 1.0 / chapCount; // the count guard keeps a hand-edited 0 from dividing by zero
        // The Chapman Intensity: the chain's final visibility gain, fully
        // detached from the threshold (the threshold qualifies which light
        // sources may cast Chapman ghosts; this slider alone scales the
        // lenses' brightness - the former Chapman Emphasis multiplier is
        // consolidated here).
        chaplens *= EFX_AL_ChapmanIntensity;
        // The CHAPMAN category contributes to the SHARED flare-sprite field.
        sharedFlareField += chaplens;
    }

    // --- The SHARED flare sprite (the Lens Flare: Flare Sprite subgroup) --
    // One sprite system for the Ghost Flares and Chapman Flare categories:
    // the sprite resolves ONCE from the combined field, so only a single
    // shared sprite renders even with both categories active. Use Flare
    // Sprite (the subgroup's first control) disables the sprite entirely -
    // the fields pass unmasked. The sprite carries the light-source
    // dimension response (the combined field magnitude is the source-size
    // proxy: bigger, brighter sources raise more of the displaced-sample
    // chain above the categories' thresholds, so the sprite grows with the
    // light it masks), the shared aperture geometry (Star Geometry + Rays),
    // the granular starburst animation (Pulsation, Flickering, Range,
    // Rotation)
    // and the Sprite Brightness multiplier.
    if (sharedFlareField.r + sharedFlareField.g + sharedFlareField.b > 0.0)
    {
        if (EFX_AL_UseFlareSprite)
        {
            // The SHARED flare sprite: one aperture geometry (Star Geometry)
            // + one ray count (Rays) + the texture sprite, applied to the
            // combined Ghost + Chapman field so only a single sprite renders
            // even with both categories active. The granular starburst
            // animation (Pulsation, Flickering, Range, Rotation) drives
            // the temporal motion directly inside the sprite resolver.
            // Starburst Rotation: the halo ray pattern rotates with
            // the SAME animated angle the sprite resolver uses (see
            // EFX_AL_FlareSpriteMask), so the Star Geometry contrast pattern
            // and the sprite texture cells spin in lockstep. At the default 0
            // the angle is exactly zero (bit-identical to the static pattern).
            const float spriteAngle = EFX_AL_Timer * 0.00025 * saturate(EFX_AL_StarburstRotation);
            // Starburst ray contrast pulsation: the star ray peaks and troughs
            // breathe (the diffraction spikes scintillate like atmospheric
            // stellar scintillation) - distinct from the overall brightness
            // breathing, this modulates the ray PATTERN contrast itself so the
            // rays sharpen and soften over time. Driven directly by the
            // Starburst Range slider. At 0 the remap collapses to the
            // identity: 0.5 + (halo-0.5)*1.0 (bit-identical). The amplitude
            // doubled from the prior 0.25 to 0.50 so the spike scintillation
            // stays clearly visible across the meaningful slider positions
            // (the slider default remains 0 = no scintillation).
            float haloPattern = EFX_AL_HaloPattern(texcoord, EFX_AL_FlareGeometry, EFX_AL_FlareRays, spriteAngle);
            float starburstPulse = 1.0 + saturate(EFX_AL_StarburstRange) * 0.50 * sin(EFX_AL_Timer * 0.0013);
            sharedFlareField *= saturate(0.5 + (haloPattern - 0.5) * starburstPulse);
            sharedFlareField *= EFX_AL_FlareSpriteMask(texcoord, sharedFlareField);
            // Light Shafts (the tracking faded image-offset shaft) are NOT
            // applied here: they are a screen blend of zoom-blurred SCENE rays
            // onto the scene image, so they land ON THE SCENE OBJECTS in front
            // of the light source - not on the flare field. The shaft
            // computation runs in the composite (EFX_AL_Pixel) where the scene
            // image and the diffused flare buffer (the sprite-visibility gate)
            // are both available; see the shaft block below the flare additive.
        }
        lens.rgb += sharedFlareField;
    }

    // --- The Anamorphic Flares category (the FFT diffraction-spike
    //     reference, accumulated in its own chain above) ------
    if (EFX_AL_Enable && EFX_AL_UseAnamorphic
        && (EFX_AL_AnamorphicIntensity > 0.0 || debugModeFlare == 8 || debugModeFlare == 9))
    {
        float4 anamSample = tex2D(EFX_AL_AnamBSampler, texcoord);
        float3 anamField = anamSample.rgb;
        // The ANAMORPHIC category's own adaptive sprite collection (the
        // shared Flare Sprite subgroup governs Ghost + Chapman only; the
        // streak's sprite stays independent of its toggle).
        anamField *= EFX_AL_SpriteMask(texcoord, 8, anamField);
        lens.xyz += anamField;
        // The pre-gain magnitude channel for the Anamorphic Flares
        // diagnostic view (the composite consumes .rgb only; the alpha
        // rides the same blur).
        lens.a += anamSample.a;
    }

    // --- The ambient dirt interaction ------------------------------------
    // When the ambient dirt pathway is active, the flares interact
    // authentically with ITS designated lens dirt texture: the grime
    // pattern partially occludes the flare light (bright pattern = grime).
    // The re-emitted scatter fraction was removed with the Dirt Scatter
    // control; the interaction stays strictly absorptive, so it never
    // exceeds the incoming flare signal.
    // The grime occlusion rides the same Light Intensity verdict as the
    // Layer A composite (0 = the pathway is bypassed, so its grime cannot
    // occlude anything; the former toggle-only gate kept a 1-5-tap dirt fetch
    // per flare pixel alive at the bypassed intensity).
    if (EFX_AL_Enable && EFX_AL_UseAmbientDirt && EFX_AL_AmbientDirtLightInt > 0.0
        && (lens.r + lens.g + lens.b > 0.0))
    {
        // Grime occlusion: the ambient pathway's dirt pattern partially
        // blocks the flare light (bright pattern = grime). The former scatter
        // re-emission was removed with the Dirt Scatter control (minimal
        // visual contribution); the blocked light is simply absorbed.
        float3 grime = saturate(EFX_AL_DirtFetch(texcoord, EFX_AL_AmbientDirtTexture, EFX_AL_AmbientDirtSharpness,
                                                 EFX_AL_AmbientDirtInvertH, EFX_AL_AmbientDirtInvertV, EFX_AL_AmbientDirtCoverage));
        lens.rgb *= (1.0 - grime);
    }
}

// LensFlarePass1/2: the two-pass diffusion — vertical then
// horizontal, at the verbatim mult 2 (the per-category softness lives in
// each category's own shaping, not in the shared chain).
void EFX_AL_FlareBlurV(float4 vpos : SV_Position, float2 texcoord : TEXCOORD, out float4 lens : SV_Target)
{
    lens = 0;
    // The diagnostic routing (the flare-buffer view keeps the blur alive at
    // zero strength — the always-live diagnostic policy; without it a
    // Chapman-only setup at Intensity 0 would show an empty Lens Flare view
    // because the blurred buffer is what the view reads). The framework
    // uniform-trio contract (EchelonFX_Kernel.fxh): texels 0 and 1 exactly
    // once per framework-consuming pass; this debug-routing-only pass
    // consumes the Active sentinel (texel 0) and the debug routing (texel 2)
    // and carries the texel-1 fetch for the pairing invariant.
    const float4 EFX_FW0BlurV = EFX_Kernel_Texel(0);
    float4 EFX_FW1BlurV = EFX_Kernel_Texel(1); // the uniform-trio pairing invariant; unused locally
    float4 EFX_FW2BlurV = EFX_Kernel_Texel(2);
    // Freshness-aware verdict: the Kernel's single source for the
    // framework-active state (the magic-only form persisted after the
    // framework technique was disabled).
    const bool fwActiveBlurV = EFX_Kernel_FrameworkActive(EFX_FW0BlurV, EFX_AL_FrameCount);
    const int debugModeBlurV = EFX_Kernel_Debug(EFX_AL_Debug, fwActiveBlurV, (int)EFX_FW2BlurV.a);
    // Zero-ghost-field skip: when Lens Flare is enabled but Ghost Intensity is
    // 0 (and no Chapman/Anamorphic/debug consumes the blur buffer), the flare
    // field is provably zero, so the 21-tap Gaussian blur is pure waste.
    if (EFX_AL_UseLensFlare && EFX_AL_GhostIntensity <= 0.0
        && !(EFX_AL_ChapmanEnable && EFX_AL_ChapmanIntensity > 0.0)
        && !EFX_AL_UseAnamorphic
        && debugModeBlurV != 8 && debugModeBlurV != 9)
        return;
    // Uniform-coherent zero-field skip: when no flare category can
    // contribute (master off, or every category off/suppressed with no flare
    // diagnostic active), FlarePS wrote an all-zero buffer and the 21-tap
    // Gaussian of zeros is zeros - the pass zero-fills its target instead
    // (bit-identical output). The Chapman term keys on its Intensity
    // multiplier (0 suppresses the whole category, the documented contract,
    // matching the FlarePS and ChapmanSource gates) except under the
    // flare-buffer diagnostic keep-alive; the anamorphic term stays keyed on
    // its category toggle alone so its diagnostic magnitude alpha is never
    // lost.
    if (!EFX_AL_Enable
        || (!EFX_AL_UseLensFlare && !(EFX_AL_ChapmanEnable && EFX_AL_ChapmanIntensity > 0.0) && !EFX_AL_UseAnamorphic
            && debugModeBlurV != 8 && debugModeBlurV != 9))
        return;
    const float blurMult = 2.0;
    lens = EFX_AL_GaussBlur22(texcoord, EFX_AL_Flare1Sampler, blurMult, true);
}
void EFX_AL_FlareBlurH(float4 vpos : SV_Position, float2 texcoord : TEXCOORD, out float4 lens : SV_Target)
{
    lens = 0;
    // Zero-field skip (see FlareBlurV - the identical uniform-coherent gate,
    // including the flare/streak diagnostic keep-alive exemption and the
    // framework uniform-trio contract: texels 0 and 1 exactly once).
    const float4 EFX_FW0BlurH = EFX_Kernel_Texel(0);
    float4 EFX_FW1BlurH = EFX_Kernel_Texel(1); // the uniform-trio pairing invariant; unused locally
    float4 EFX_FW2BlurH = EFX_Kernel_Texel(2);
    // Freshness-aware verdict (see FlareBlurV).
    const bool fwActiveBlurH = EFX_Kernel_FrameworkActive(EFX_FW0BlurH, EFX_AL_FrameCount);
    const int debugModeBlurH = EFX_Kernel_Debug(EFX_AL_Debug, fwActiveBlurH, (int)EFX_FW2BlurH.a);
    // Zero-ghost-field skip: when Lens Flare is enabled but Ghost Intensity is
    // 0 (and no Chapman/Anamorphic/debug consumes the blur buffer), the flare
    // field is provably zero, so the 21-tap Gaussian blur is pure waste.
    if (EFX_AL_UseLensFlare && EFX_AL_GhostIntensity <= 0.0
        && !(EFX_AL_ChapmanEnable && EFX_AL_ChapmanIntensity > 0.0)
        && !EFX_AL_UseAnamorphic
        && debugModeBlurH != 8 && debugModeBlurH != 9)
        return;
    if (!EFX_AL_Enable
        || (!EFX_AL_UseLensFlare && !(EFX_AL_ChapmanEnable && EFX_AL_ChapmanIntensity > 0.0) && !EFX_AL_UseAnamorphic
            && debugModeBlurH != 8 && debugModeBlurH != 9))
        return;
    const float blurMult = 2.0;
    lens = EFX_AL_GaussBlur22(texcoord, EFX_AL_Flare2Sampler, blurMult, false);
}

// ---------------------------------------------------------------------------
// Lens Vignette: the adaptive optical transmission factor.
// ---------------------------------------------------------------------------
// Returns the per-pixel transmission of a real camera lens (1 = fully clear,
// toward 0 = the model's full corner darkening), composed of:
//   - the selected optical model on the corner-normalized radial metric
//     (the ReGrade form: the unscaled metric equals exactly 1.0 at the
//     screen corners for every aspect ratio, so a circle in the metric is an
//     ellipse touching all four edges):
//       * Mechanical (lens barrel): the linear transmission ramp - 1 inside
//         the inner radius, reaching its floor at Radius, transition width
//         Softness * Radius (the width floor guards the Softness-0 division);
//       * Sensor (cosine-fourth): the smooth (1 + r^2)^-2 irradiance law that
//         never reaches zero (cos^4 expressed through the tangent-half-angle
//         identity the ReGrade sensor component uses);
//     scaled by Strength through lerp(1, model, Strength);
//   - the INDEPENDENT per-side shaping: each of the four sides (left,
//     right, top, bottom) scales its own half-axis of the coordinates on
//     the shared 0-based reach scale - 0 collapses that axis's
//     contribution (the vignette is invisible from that edge), 1.0 is the
//     neutral shared falloff, above 1.0 extends the darkening further
//     inward from that edge - while the falloff stays one continuous
//     gradient with no seams (the coordinate is exactly 0 on its own axis
//     regardless of the scale, so the four sides compose seamlessly; the
//     former mouse-tracked clear zone was removed with its subgroup);
//   - the SHAPE form: the metric transitions from the oval (Shape 0, the
//     corner-normalized radial metric, bit-identical) to the rounded
//     rectangle (Shape 1) - the signed distance to a rounded rectangle
//     whose half-extents are the Radius-scaled frame edges and whose
//     corner radius grows with Radius (sharp rectangular corners at small
//     Radius, progressively rounder corners toward the oval at 1.0),
//     normalized onto the same corner scale so the mechanical/sensor
//     models key identically on either form;
//   - the adaptive response: the darkening (1 - transmission) is reduced
//     where the dirt pathways' grime is heavy (the Lens Dirt response - grime
//     scatters a fraction of the barrel-occluded light back toward the
//     sensor) and where the diffused flare field is bright (the Lens Flare
//     response - internal-reflection glare lifts the corner exposure).
// Pure multiplicative attenuation - never adds light. dirtPresence and
// flareLuma arrive pre-saturated (0 when the respective feature is off), so
// a disabled feature's response term is exactly neutral.
// The CA is BAKED INTO the vignette transmission factor itself:
// when caMode > 0 and the effective CA strength (caStrength * caVisibility) is
// > 0, three per-channel radial metrics are computed (rR = r + rShift, rG = r,
// rB = r - rShift) and three transmission factors (transmissionR, transmissionG,
// transmissionB) are returned as a float3. The per-channel radial shift
// magnitude derives from each CA mode's displacement form (mirrors
// the centralized EFX_CA_Source mode magnitudes, expressed as a radial-metric offset
// rather than a UV offset). The chromatic separation is part of the vignette
// darkening — it does NOT sample the back buffer at displaced UVs (so
// subtitle/UI text never receives a vignette CA fringe). When CA is inactive
// (mode 0, strength 0, or visibility 0), all three channels share the same
// radial metric and the return is float3(scalarTransmission.xxx) — bit-
// identical to the default behavior.
float3 EFX_AL_VignetteFactor(float2 uv, float dirtPresence, float flareLuma,
                             float motionAmount,
                             int caMode, float caStrength, float caVisibility, float caSpread)
{
    const float aspect = BUFFER_WIDTH * BUFFER_RCP_HEIGHT;
    // Metric construction: remap to [-1,1], apply the independent per-side
    // reach scaling, stretch x by the aspect ratio, then resolve the Shape
    // form. ReShade texcoords run from the top-left (uv.y = 0 is the TOP of
    // the screen), so ndc.y < 0 is the top half and ndc.y >= 0 the bottom
    // half: the Top Side shapes the top half-axis and moves the vignette
    // DOWNWARD from the top edge, the Bottom Side shapes the bottom
    // half-axis and shifts the vignette UPWARD from the bottom edge (the
    // prior mapping had the two reversed). Each side is on the shared
    // 0-based reach scale: 0 collapses that axis's coordinate contribution
    // (no darkening from that edge), 1.0 the neutral shared falloff, above
    // 1.0 the darkening extends further inward. The scaling is continuous
    // across the screen axes (the coordinate is exactly 0 on its own axis
    // regardless of the scale), so the four sides compose seamlessly.
    float2 ndc = uv * 2.0 - 1.0;
    const float sideX = (ndc.x >= 0.0) ? max(EFX_AL_VignetteSideRight, 0.0) : max(EFX_AL_VignetteSideLeft, 0.0);
    const float sideY = (ndc.y >= 0.0) ? max(EFX_AL_VignetteSideBottom, 0.0) : max(EFX_AL_VignetteSideTop, 0.0);
    ndc *= float2(sideX, sideY);
    ndc.x *= aspect;
    // The oval metric (Shape 0, the default): the corner-normalized radial
    // metric (the ReGrade form: exactly 1.0 at the screen corners for every
    // aspect ratio, so a circle in this metric is an ellipse touching all
    // four edges) - bit-identical to the default behavior.
    const float rOval = sqrt(dot(ndc, ndc) / (1.0 + aspect * aspect));
    // The Shape form: blend the oval metric toward the rounded-rectangle
    // metric - the signed distance to a rounded rectangle whose
    // half-extents are the Radius-scaled frame edges and whose corner
    // radius grows with Radius (sharp rectangular corners at small Radius,
    // rounder corners approaching the oval at 1.0), normalized onto the
    // same corner scale so the boundary sits at rRect = Radius: the
    // mechanical ramp completes exactly at the rectangle's edge and the
    // sensor law keys on the same reach for either form. Skipped entirely
    // at Shape 0 (the uniform-coherent branch - the pure oval path is
    // bit-identical and the SDF algebra never runs).
    // Originally retired the Vignette Animation subgroup (the
    // Shape/Softness oscillation, Animation Speed, Enable Lens Vignette
    // Animation) and the Motion Response (the motion-vector-driven
    // radius/softness tightening) so the vignette became a pure function of
    // the sliders + the adaptive Dirt/Flare response. The animation system
    // has now been re-integrated as an OPTIONAL enhancement: a temporal
    // low-resolution scene-motion detector (the Lens Vignette: Animation
    // subgroup above) contracts the radius and tightens the softness when
    // scene motion is detected, and restores the slider baseline when the
    // scene is still. When Enable Lens Vignette Animation is off (the
    // default), the function below reads the slider Radius/Softness directly
    // bit-identical to the static slider baseline.
    // Motion-driven radius/softness contraction (ported from the updated file).
    // When animation is enabled, scene motion contracts the radius and tightens
    // the softness; when disabled, the sliders are used directly (bit-identical).
    float vignetteRadius = saturate(EFX_AL_VignetteRadius);
    float vignetteSoftness = saturate(EFX_AL_VignetteSoftness);
    if (EFX_AL_UseVignetteAnimation)
    {
        const float motion = saturate(motionAmount);
        vignetteRadius = max(0.1, vignetteRadius - motion * 0.30 * saturate(EFX_AL_VignetteAnimShape));
        vignetteSoftness = saturate(vignetteSoftness * (1.0 - motion * 0.75 * saturate(EFX_AL_VignetteAnimSoftness)));
    }

    float r = rOval;
    const float rectBlend = saturate(EFX_AL_VignetteShape);
    if (rectBlend > 0.0)
    {
        const float2 halfExtent = vignetteRadius * float2(aspect, 1.0);
        const float cornerRadius = vignetteRadius * min(halfExtent.x, halfExtent.y) * saturate(EFX_AL_VignetteCornerRadius);
        const float2 q = abs(ndc) - halfExtent + cornerRadius;
        const float sdf = length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - cornerRadius;
        const float rRect = vignetteRadius + sdf / sqrt(1.0 + aspect * aspect);
        r = lerp(rOval, rRect, rectBlend);
    }
    // bake the CA into the vignette transmission. When
    // CA is active (caMode > 0 and the effective CA strength caStrength *
    // caVisibility > 0). The per-channel radial shift follows the SHAPE of
    // The selected centralized CA implementation (every
    // implementation stays visually distinct at the vignette too, not just at
    // the composite fringe): RGB Shift keeps the constant linear translation,
    // Radial Zoom scales its displacement with the radius (zero at the
    // center), Spectral Dispersion splits the channels asymmetrically (the
    // Cauchy ordering - blue farther than red), Spectral Fringe uses the
    // wider symmetric sweep, and Lens Profile concentrates the displacement
    // toward the corners with the power law. All magnitudes mirror the
    // centralized EFX_CA_Source mode constants and are scaled by the
    // centralized caSpread. The shift is expressed in the corner-normalized
    // radial metric (aspect-independent and resolution-independent); the
    // caSpread parameter scales the channel separation width (1.0 = the
    // neutral default; 0 collapses the channels; 2 doubles the spread).
    const float caEff = saturate(caStrength) * saturate(caVisibility);
    const bool caActive = (caMode > 0 && caEff > 0.0);
    float rShiftR = 0.0; // red-channel shift (outward = more darkening)
    float rShiftB = 0.0; // blue-channel shift (inward = less darkening)
    if (caActive)
    {
        const float sp = max(caSpread, 0.0);
        if (caMode == 1)
        {
            const float base = caEff * 0.05 * sp;
            rShiftR = base;
            rShiftB = base;
        }
        else if (caMode == 2)
        {
            const float base = caEff * 0.04 * sp * max(r, 0.0);
            rShiftR = base;
            rShiftB = base;
        }
        else if (caMode == 3)
        {
            const float base = caEff * 0.06 * sp * max(r, 0.0);
            rShiftR = base * 0.55;
            rShiftB = base * 0.95;
        }
        else if (caMode == 4)
        {
            const float base = caEff * 0.06 * sp;
            rShiftR = base;
            rShiftB = base;
        }
        else
        {
            const float power = 1.0 + caEff * 3.0;
            const float base = caEff * 0.04 * sp * pow(max(r, 0.0), power);
            rShiftR = base;
            rShiftB = base;
        }
    }
    float3 rChan = float3(r + rShiftR, r, r - rShiftB);
    // The optical model's raw transmission at full Strength, per-channel.
    float3 model = 1.0.xxx;
    if (EFX_AL_VignetteModel == 0 || EFX_AL_VignetteModel == 2)
    {
        // Mechanical (lens barrel): linear ramp from the inner radius
        // (Radius - Softness * Radius) to the outer Radius. The width floor
        // guards the Softness-0 division (a hard edge exactly at Radius).
        const float width = max(vignetteSoftness * vignetteRadius, 1.0e-4);
        model *= saturate((vignetteRadius - rChan) / width);
    }
    if (EFX_AL_VignetteModel == 1 || EFX_AL_VignetteModel == 2)
    {
        // Sensor (cosine-fourth): 1 / (1 + rf^2)^2 with rf = r / Radius
        // (the smaller the Radius, the nearer the falloff starts).
        const float3 rf = rChan / max(vignetteRadius, 1.0e-4);
        const float3 sensor = 1.0 + rf * rf;
        model *= rcp(sensor * sensor);
    }
    float3 transmission = lerp(1.0.xxx, model, saturate(EFX_AL_VignetteStrength));
    // The adaptive response: grime scatter and flare glare lift the
    // darkening locally (both response signals arrive pre-saturated and are
    // exactly 0 while the respective feature is off, so the terms are
    // exactly neutral there). dirtPresence and flareLuma are scalar (the
    // same for all three channels), so the response multipliers broadcast.
    const float3 darkening = (1.0 - transmission)
        * (1.0 - saturate(EFX_AL_VignetteDirtResponse) * dirtPresence)
        * (1.0 - saturate(EFX_AL_VignetteFlareResponse) * flareLuma);
    return saturate(1.0 - darkening);
}

// MotionFocus-inspired temporal detector. The 1x1 response pass compares
// the current frame against the packed previous-frame luma field at a 16x9
// grid of positions. The previous filtered response is stored in the G
// channel of the same 1/8-resolution RG16F history texture. A second pass
// refreshes that packed history after the response has been calculated.
void EFX_AL_MotionResponsePS(float4 vpos : SV_Position, float2 texcoord : TEXCOORD, out float responseOut : SV_Target)
{
    responseOut = 0.0;
    // Strength 0 bypasses the vignette composite entirely (the transmission
    // short-circuits to 1 and vignetteMotion is never read), so the 288-fetch
    // detector is dead work there - the Enable Lens Vignette tooltip's
    // "Strength is 0 ... nothing is fetched" promise now holds for this pass
    // too (the history pass below still refreshes unconditionally: 1/8-res,
    // so re-enabling the animation never starts from a stale response).
    if (!EFX_AL_Enable || !EFX_AL_UseVignette || !EFX_AL_UseVignetteAnimation
        || EFX_AL_VignetteStrength <= 0.0 || EFX_AL_FrameCount <= 1)
        return;

    float motionSum = 0.0;
    float motionPeak = 0.0;
    // [loop], not [unroll]: the 9x16 body carries two texture samples per
    // iteration (288 unrolled fetches) - exactly the X3511 "unable to unroll
    // loop / unrolled loop is too large" rejection class some D3D drivers
    // fail hard on. The bounds are compile-time constants, so [loop] keeps
    // identical results with loop-bookkeeping overhead only.
    [loop]
    for (int y = 0; y < 9; ++y)
    {
        [loop]
        for (int x = 0; x < 16; ++x)
        {
            const float2 sampleUV = float2((float(x) + 0.5) / 16.0, (float(y) + 0.5) / 9.0);
            const float currentLuma = EFX_Luma(EFX_SampleColor(sampleUV).rgb);
            // tex2Dlod keeps the fetch inside the dynamic loop (the suite's
            // no-implicit-derivative policy: tex2D's gradient instructions are
            // the X3570/X3511 runtime-rejection class inside varying-iteration
            // loops - this file's GaussBlur22 documents the same rule; the
            // former tex2D form relied on both loops here having constant
            // bounds, which is not the policy's shape guarantee). LOD 0 is
            // bit-identical: both textures are single-mip.
            const float previousLuma = tex2Dlod(EFX_AL_MotionPreviousSampler, float4(sampleUV, 0.0, 0.0)).r;
            const float delta = max(abs(currentLuma - previousLuma) - 0.008, 0.0);
            motionSum += delta;
            motionPeak = max(motionPeak, delta);
        }
    }
    const float rawMotion = saturate((motionSum * (1.0 / 144.0)) * 20.0 + motionPeak * 0.18);
    const float previousMotion = tex2D(EFX_AL_MotionPreviousSampler, float2(0.5, 0.5)).g;
    const float dt = clamp(EFX_AL_FrameTime * 0.001, 1.0 / 240.0, 0.1);
    const float adaptationRate = lerp(1.5, 18.0, saturate(EFX_AL_VignetteAnimSpeed * 0.5));
    float blend = 1.0 - exp(-adaptationRate * dt);
    // A slower release avoids a sudden return to a relaxed vignette between
    // adjacent animation frames; the rate slider controls both directions.
    if (rawMotion < previousMotion)
        blend *= 0.35;
    responseOut = lerp(previousMotion, rawMotion, saturate(blend));
}

void EFX_AL_MotionHistoryPS(float4 vpos : SV_Position, float2 texcoord : TEXCOORD, out float2 previousOut : SV_Target)
{
    previousOut = float2(EFX_Luma(EFX_SampleColor(texcoord).rgb),
                         tex2D(EFX_AL_MotionMetricSampler, float2(0.5, 0.5)).r);
}

// ===========================================================================
// Light-shaft pivot tracker (the tracking-reference methodology)
// ===========================================================================
// The Flare Sprite subgroup's Shaft Intensity/Scale/Curve drive a
// tracking-reference-methodology zoom-blur whose pivot is the frame's brightest
// source. A 16x16 coarse luminance reduction (CoarsePS) feeds a 1x1 pivot
// finder (TrackPS) that merges within-tolerance spots and delay-smooths the
// winner over the previous frame's pivot (SavePivotPS), faithfully mirroring
// the reference's coarse/pivot/history texture chain.

// Coarse pass: downsample the backbuffer luminance to the 16x16 reduction
// (the reference's coarse reduction pass). One sample per cell; the brightness comparison
// only needs the relative ordering, so the luminance suffices.
void EFX_AL_ShaftCoarsePS(float4 vpos : SV_Position, float2 texcoord : TEXCOORD, out float4 coarseOut : SV_Target)
{
    coarseOut = 0;
    // The tracker's pivot is consumed only by the composite's shaft branch
    // (gated on ghostChapmanActive there): in an anamorphic-only
    // configuration the full tracker chain (the 16x16 reduction, the 256-tap
    // scan and the history copy) ran every frame and the pivot was never
    // read. The gate mirrors the consumer exactly.
    if (!EFX_AL_Enable || !EFX_AL_UseFlareSprite || EFX_AL_LightShaftIntensity <= 0.0
        || !((EFX_AL_UseLensFlare && EFX_AL_GhostIntensity > 0.0)
             || (EFX_AL_ChapmanEnable && EFX_AL_ChapmanIntensity > 0.0)))
        return;
    float3 c = EFX_SampleColor(texcoord).rgb;
    coarseOut = float4(EFX_Luma(c), 0.0, 0.0, 1.0);
}

// Track pass: scan the 16x16 coarse reduction for the brightest texel with
// merge tolerance and delay smoothing (the reference's track pass). Writes
// (pivot.x, pivot.y, brightness, 1) to the 1x1 pivot texture.
void EFX_AL_ShaftTrackPS(float4 vpos : SV_Position, float2 texcoord : TEXCOORD, out float4 pivotOut : SV_Target)
{
    pivotOut = float4(0.5, 0.5, 0.0, 1.0);
    // Consumer-mirroring gate (see EFX_AL_ShaftCoarsePS): the pivot is read
    // only by the composite's ghost/Chapman shaft branch.
    if (!EFX_AL_Enable || !EFX_AL_UseFlareSprite || EFX_AL_LightShaftIntensity <= 0.0
        || !((EFX_AL_UseLensFlare && EFX_AL_GhostIntensity > 0.0)
             || (EFX_AL_ChapmanEnable && EFX_AL_ChapmanIntensity > 0.0)))
        return;
    float2 pivot = 0.5;
    float bright = 0.0;
    const float mergeTol = 0.1; // the reference merge-tolerance default
    [loop] // sampling loop: forced unroll risks driver X3511 (PORT-UNROLL-SAMPLE-LOOP)
    for (int x = 0; x < 16; ++x)
    {
        [loop] // sampling loop: forced unroll risks driver X3511 (PORT-UNROLL-SAMPLE-LOOP)
        for (int y = 0; y < 16; ++y)
        {
            // Probe at the coarse TEXEL CENTER (x + 0.5) / 16: the coarse
            // sampler filters LINEARLY, so a corner probe reads a 4-texel
            // bilinear blend of the smoothed field (the "brightest texel"
            // scan then tracks a softened peak up to half a coarse texel off
            // the true brightest cell). The center form reads exactly the
            // cell the scan means to evaluate, and the pivot it writes is the
            // cell's true light position.
            float2 pos = float2(x + 0.5, y + 0.5) / 16.0;
            // tex2Dlod, not tex2D: the pivot scan sits inside a nested dynamic
            // loop and the suite's no-implicit-derivative policy applies
            // regardless of the constant bounds (see the motion detector's
            // fetch note above). LOD 0 is bit-identical: the coarse field is
            // single-mip.
            float p = tex2Dlod(EFX_AL_ShaftCoarseSampler, float4(pos, 0.0, 0.0)).r;
            if (abs(p - bright) < mergeTol)
            {
                bright = (bright + p) * 0.5;
                pivot = (pivot + pos) * 0.5;
            }
            else if (p > bright)
            {
                pivot = pos;
                bright = p;
            }
        }
    }
    // Delay smoothing (the reference's delay smoothing, fixed 0.15s internal): stabilizes
    // the pivot against frame-to-frame brightest-pixel jitter.
    float dt = EFX_AL_FrameTime * 0.001;
    float4 last = tex2D(EFX_AL_ShaftPivotHistSampler, float2(0.5, 0.5));
    pivot = lerp(last.xy, pivot, saturate(dt / 0.15));
    pivotOut = float4(pivot, bright, 1.0);
}

// Save pass: copy the resolved pivot into the history texture for next frame's
// delay smoothing (the reference's pivot-save pass).
void EFX_AL_ShaftSavePivotPS(float4 vpos : SV_Position, float2 texcoord : TEXCOORD, out float4 saveOut : SV_Target)
{
    saveOut = tex2D(EFX_AL_ShaftPivotSampler, float2(0.5, 0.5));
}

// ===========================================================================
// Composite pixel shader
// ===========================================================================
float4 EFX_AL_Pixel(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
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
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_AL_FrameCount);
    int debugMode = EFX_Kernel_Debug(EFX_AL_Debug, EFX_FWActive, (int)EFX_FW2.a);
    // Screenshot guard (the shared EFX_DebugOutput contract applied to this
    // effect's own early-return diagnostic paths): while ReShade captures a
    // screenshot, every diagnostic view (2 and above) collapses to Normal for
    // this frame, so no diagnostic can leak into a screenshot through the
    // effect-specific early returns or the shared DD previews. The fetch runs
    // only while a diagnostic view is selected (the composite path pays
    // nothing); with the framework inactive the guard is inert. It sits before
    // the master-off passthrough so the collapsed Normal view takes the
    // (DD-routed) passthrough while a screenshot is captured.
    if (debugMode >= 2 && EFX_FWActive && EFX_Kernel_Texel(9).w > 0.5)
        debugMode = 0;
    // Pooled control-texel fetches + DD state, resolved BEFORE the master-off
    // passthrough below: that passthrough routes through the local Debanding
    // & Dithering stage while Override DD is enabled (the Enable tooltip's
    // contract), so the DD pair must be available there. The fetch folds into
    // its consumption condition (bit-identical: the states the skipped
    // fetches would have resolved are never consumed) - texels 4/5 are
    // fetched only while Override DD is enabled or a shared DD diagnostic
    // view is selected, so the disabled-effect no-override frame still skips
    // them; the resolver itself is pure uniform/texel ALU.
    const bool ddNeeded = EFX_AL_OverrideDD || (debugMode >= 11 && debugMode <= 13);
    float4 EFX_FW4 = ddNeeded ? EFX_Kernel_Texel(4) : float4(0.0, 0.0, 0.0, 0.0);
    float4 EFX_FW5 = ddNeeded ? EFX_Kernel_Texel(5) : float4(0.0, 0.0, 0.0, 0.0);
    const EFX_DebandDitherState ddState = EFX_Kernel_DebandDitherState(EFX_AL_OverrideDD, EFX_AL_DebandMode, EFX_AL_DebandStrength, EFX_AL_DebandThreshold, EFX_AL_DebandSampling, EFX_AL_DitherMode, EFX_AL_DitherStrength, EFX_AL_OutputBitDepth, EFX_FWActive, EFX_FW4, EFX_FW5, (int)EFX_FW2.z);
    // Master-Enable fast path: with the master Enable off every layer gate
    // below (dirt modulation, ambient dirt, vignette, flare chain, shafts,
    // sprite CA) is disabled, lensPresenceMask is provably 0 (all its source
    // signals are layer-gated), the blend is forced Normal and rawRGB stays
    // exactly src.rgb - so the full path's composite output is exactly src in
    // every override state (CompositeMasked lerps between two identical
    // colors; the DD stage lerps by lensPresence 0; the grain and fringe
    // deltas are presence-scaled zeros). Returning the passthrough directly
    // skips the remaining control-texel resolution (texels 3/6/9/10/11 and
    // the grain/CA resolvers) the disabled configuration never consumes; the
    // DD pair above resolves ahead of this point so the passthrough can honor
    // the Override DD routing below.
    // Master-off passthrough. With Override Debanding & Dithering enabled
    // the local systems apply across this effect's (pass-through) output
    // exactly as the Enable tooltip documents; with the override OFF the
    // framework's own full-screen DebandDither pass has already covered
    // the frame exactly once before any EchelonFX effect runs, so the
    // composite passes through untouched here.
    // Any diagnostic view (debugMode != 0, including the framework's global
    // routing) keeps the full path so every view - split screen, depth views,
    // the own diagnostics 6-10 and the DD previews 11-13 - renders exactly as
    // before (views 6-9 report zero fields, view 10 the neutral transmission
    // 1.0, exactly what the gated layer blocks leave them at).
    if (!EFX_AL_Enable && debugMode == 0)
    {
        float4 passthrough = src;
        if (EFX_AL_OverrideDD)
            passthrough = EFX_Kernel_DebandDither(passthrough, uv, pos.xy, ddState, debugMode, 11);
        return passthrough;
    }
    const EFX_DepthState depthState = EFX_Kernel_DepthState(EFX_AL_OverrideDepth, EFX_AL_DepthLayer, EFX_AL_DepthNear, EFX_AL_DepthFar, EFX_AL_DepthCull, EFX_AL_DepthAvailable, EFX_FWActive, EFX_FW0, EFX_FW1);
    const int blendMode = EFX_Kernel_PickI(EFX_AL_OverrideBlend, EFX_AL_Blend, EFX_FWActive, (int)EFX_FW2.x, EFX_KERNEL_BLEND_MODE);
    const float opacity = EFX_Kernel_PickF(EFX_AL_OverrideBlend, EFX_AL_Opacity, EFX_FWActive, EFX_FW2.y, EFX_KERNEL_OPACITY);
    const int quality = EFX_Kernel_Quality(EFX_AL_Quality, EFX_FWActive, (int)EFX_FW2.z, EFX_KERNEL_QUALITY);
    // Lazy grain texels: provably dead in BOTH override states - with
    // Override Film Grain ON, EFX_Kernel_GrainState resolves every field
    // from the local sliders (EFX_Kernel_PickI/PickF with useLocal=true
    // never reads the texel arguments); with the override OFF,
    // EFX_Kernel_FilmGrainDelta returns the zero delta before reading the
    // state (and the state is this effect's only consumer of the texels), so
    // the fetched values never reach the output either way. Passing zeros
    // unconditionally is bit-identical and saves two control-texture fetches
    // per pixel in the override-off (default) configuration - the former
    // conditional form still paid both fetches whenever the override was
    // off.
    float4 EFX_FW10 = 0.0.xxxx;
    float4 EFX_FW11 = 0.0.xxxx;
    const EFX_GrainState grainState = EFX_Kernel_GrainState(EFX_AL_OverrideGrain, EFX_AL_Grain, EFX_AL_GrainAmount, EFX_AL_GrainSize,
                                                            EFX_AL_GrainAnchor, EFX_AL_GrainShadowReach, EFX_AL_GrainHighlightReach,
                                                            EFX_AL_GrainDecorrelation, EFX_FWActive, EFX_FW10, EFX_FW11);

    // Chromatic Aberration resolution (the effect is CA-capable). None
    // bypasses the displaced-source fetch. The fringe itself is computed at
    // the composite tail, gated by the lens-effect presence mask (see the
    // lensPresenceMask block below): the displaced-source fetch (up to 8
    // samples) runs only where the optical layer actually contributes - the
    // same fetch-gating pattern the depth-of-field (fringeGate) and
    // volumetric-fog (fogFringeMask) composites apply. The effect-specific
    // own-diagnostic views (6-10) return before that point, so they never
    // pay the fetch; the shared views 0-5 and the Debanding & Dithering
    // diagnostics 11-13 still compute it.
    const int caMode = EFX_Kernel_PickI(EFX_AL_OverrideCA, EFX_AL_CA, EFX_FWActive, (int)EFX_FW1.z, EFX_KERNEL_CA_MODE);
    const float caStrength = EFX_Kernel_PickF(EFX_AL_OverrideCA, EFX_AL_CAStrength, EFX_FWActive, EFX_FW1.w, EFX_KERNEL_CA_STRENGTH);
    // The shared lens amplitudes: the `lens` parameter of the centralized
    // EFX_CA_Source family is a documented deprecated no-op (the amplitudes
    // are hardcoded to 1.0 and the framework publishes a stub sentinel into
    // texel 3.z that no consumer reads), so the former conditional texel-3
    // fetch resolved a value that cannot affect any configuration - the
    // constant sentinel is forwarded verbatim and the dead control fetch is
    // gone.
    const float3 caLens = EFX_KERNEL_CA_LENS;
    // CA Spread (framework global on control texel 9): per-effect overrides
    // reroute only the style and strength, so the spread always comes from
    // the framework when it is active. The fallback (1.0 spread) preserves
    // the shipped calibrated displacement when the framework is not
    // running.
    // Local CA Spread override: when Override CA is enabled,
    // the local EFX_AL_CASpread slider replaces the framework global (the
    // 1.0 default preserves the framework's neutral pass-through so a fresh
    // install is bit-identical to the resolved value at neutral spread).
    // When Override CA is off, the framework-resolved value applies
    // unchanged (the default behavior). The resolved caSpread is passed
    // to every EFX_CA_Fringe / EFX_CA_Source call below (the per-feature
    // CA blocks and the linear-HDR composite-tail fringe) and to the
    // per-feature additive CA enhancements (Sprite, Anamorphic, Vignette).
    // The texel-9 fetch carries the mirrored OverrideCA gate: EFX_FW9CA.x is
    // read only inside the !OverrideCA branch of caSpread below, so the
    // override-on configuration never reads the texel (bit-identical; one
    // control fetch saved per pixel while the local spread slider rules).
    const float4 EFX_FW9CA = (!EFX_AL_OverrideCA && caMode > 0 && EFX_FWActive) ? EFX_Kernel_Texel(9) : float4(1.0, 0.0, 0.0, 0.0);
    const float caSpread = EFX_AL_OverrideCA ? max(EFX_AL_CASpread, 0.0) : EFX_FW9CA.x;

    // Source mask: bounded read of existing scene luminance. Computed once;
    // consumed by the modulation dirt layer (Layer B) - both the source-mask
    // ladder below and the dirt overlay's lightLocal smoothstep live inside
    // the needsSourceMask gate, so the luma dot-product is deferred to the
    // same gate: a disabled dirt pathway pays neither the read nor the dot.
    // The Source-Mask diagnostic view (6) keeps the readout alive (the
    // always-live diagnostic policy).
    float lumaC = 0.0;
    float sourceMask = 0.0;
    float centerMask = 0.0;
    const bool needsSourceMask = EFX_AL_Enable
        && EFX_AL_UseLensDirt
        && (EFX_AL_DirtStrength > 0.0 || debugMode == 6);
    if (needsSourceMask)
    {
        lumaC = EFX_Luma(src.rgb);
        sourceMask = EFX_AL_SourceMaskLadder(uv, lumaC, quality, centerMask);
    }

    // =========================================================================
    // Optical layer. Layered composition order:
    //   1. Lens Dirt (dirt modulation pathway) : attenuates src.rgb and paints
    //      the light-driven Dirt Texture Overlay back on top
    //   2. Lens Dirt (ambient dirt pathway)    : the screen-blend composite
    //   3. Lens Vignette                       : the adaptive optical transmission
    //      (the model falloff on the dirt-carrying image, responsive to the
    //      dirt/grime presence and the flare field; the flare composite lands
    //      ON TOP - internal reflections are generated inside the barrel,
    //      past the scene-side mechanical occlusion)
    //   4. Lens Flare                          : the additive flare composite (the
    //      Ghost, Chapman and Anamorphic Flares categories all reach this point
    //      through the diffused flare buffer, each already multiplied by its own
    //      adaptive sprite collection and the ambient dirt interaction)
    // =========================================================================
    float3 rawRGB = src.rgb;
    // The vignette's dirt-presence signal: the grime coverage captured by the
    // dirt pathways below (0 while neither pathway runs, so the vignette's
    // Lens Dirt response is exactly neutral there).
    float vignetteDirtSignal = 0.0;

    // The dirt layers' shared chroma-adaptation estimate: the scene's
    // dominant light-source chromaticity (the shared EFX_VCore_DominantChroma
    // 8-tap luminance-weighted ring), fetched ONCE per pixel while EITHER
    // dirt layer's Color Adaptation is above 0 (uniform-coherent - both
    // layers' adaptations ride the same estimate) and skipped entirely
    // otherwise (the ring's 8 marginal fetches never execute at the default
    // 0 of both sliders). The estimate couples the resolved dirt tints
    // toward the neighborhood's dominant light hue - warm scene light warms
    // the grime, cool light cools it - on top of whatever Color Tint Mode
    // each layer selected.
    const bool anyDirtAdaptation = (EFX_AL_AmbientDirtColorAdaptation > 0.0)
                                || (EFX_AL_DirtColorAdaptation > 0.0);
    const float3 dirtAdaptChroma = anyDirtAdaptation
        ? EFX_VCore_DominantChroma(uv, src.rgb) : 1.0.xxx;

    // --- 1. Lens Dirt Layer B: the scene-adaptive modulation ----------------
    if (EFX_AL_Enable && EFX_AL_UseLensDirt
        && (EFX_AL_DirtStrength > 0.0 || debugMode == 6))
    {
        // sourceMask (returned by EFX_AL_SourceMaskLadder above) is already
        // the 5/9/13-tap neighborhood average at quality >= 1 (Performance
        // degrades to the per-pixel value at quality 0). The prior form
        // re-added the 4 axis neighbors via neighborMaskSum and divided by
        // 5, double-counting them: sourceMask already includes them once, so
        // the re-add gave (center + 6N)/25 instead of the correct 5-tap
        // average (5*center + 5*N)/25 - the 4 neighbors got 6x the center's
        // weight instead of equal 1x each, underweighting isolated bright
        // sources ~5x and overweighting dim pixels with bright neighbors.
        float screenMask = sourceMask;
        float srcSum = max(src.r + src.g + src.b, EFX_EPSILON);
        float3 chroma = float3(src.r, src.g, src.b) * rcp(srcSum);
        float amb = saturate(EFX_AL_DirtAmbient);
        // dirtDrive lerps between the per-pixel local mask (centerMask, the
        // Atmospheric Response = 0 "pure local response" pole) and the wider
        // neighborhood average (sourceMask, the = 1 "full neighborhood
        // response" pole). The prior form lerped sourceMask against
        // screenMask, which was a no-op after AO-NEW-2 set screenMask =
        // sourceMask; this restores the documented slider behavior using the
        // centerMask exposed above.
        float dirtDrive = lerp(centerMask, sourceMask, amb);
        // The dirt pathway CA contributions were removed (the
        // Ambient Dirt CA Visibility and Dirt Modulation CA Visibility
        // sliders retired). The dirt fetch is now the plain EFX_AL_DirtFetch
        // (no per-channel CA displacement on the dirt texture sampling). The
        // composite-tail linear-HDR CA fringe at the function tail still
        // applies the chromatic separation to the lens region as a whole,
        // gated by the lensPresenceMask.
        float3 dirtRGB = EFX_AL_DirtFetch(uv, EFX_AL_DirtTexture, EFX_AL_DirtSharpness,
                                          EFX_AL_DirtInvertH, EFX_AL_DirtInvertV, EFX_AL_DirtCoverage);
        float dirtCoverage = EFX_Luma(dirtRGB);
        // The MODULATION layer's own color tint mode / tint / response (the
        // shared resolver instantiated with this layer's values): the tint
        // shapes the visible Dirt Texture Overlay below - the attenuation
        // itself is pure luminance-driven blocking.
        float3 dirtTint = EFX_AL_DirtTinted(dirtRGB, src.rgb, chroma, EFX_AL_DirtTintMode,
                                            EFX_AL_DirtTint, EFX_AL_DirtColorResponse);
        // The modulation layer's chroma adaptation: couples the resolved
        // dirt tint toward the scene's dominant light chromaticity (the
        // shared estimate above), on top of any Color Tint Mode - the
        // luminance is preserved, so the coupling shifts hue only. Skipped
        // at the default 0 (bit-identical).
        dirtTint = EFX_VCore_ColorAdaptation(dirtTint, dirtAdaptChroma, EFX_AL_DirtColorAdaptation);
        // Coverage is applied at the shared fetch (EFX_AL_DirtFetch) for every
        // pathway, so the attenuation consumes the already-covered pattern
        // directly (the vestigial constant multiplier is gone).
        float dirtAttenuation = saturate(dirtCoverage * dirtDrive * EFX_AL_DirtStrength);
        // Capture the grime-presence signal for the Lens Vignette's adaptive
        // response (the pattern's coverage where the source mask makes it
        // visible - the same signal the attenuation consumes, before the
        // Strength scalar so the response tracks grime, not effect strength).
        vignetteDirtSignal = max(vignetteDirtSignal, saturate(dirtCoverage * dirtDrive));
        // Pure attenuation: the modulation layer's dirt blocks light (the
        // former energy-preserving scatter re-emission was removed with the
        // Dirt Scatter control - minimal visual contribution; the layer's
        // color settings shape the visible Dirt Texture Overlay below).
        rawRGB -= rawRGB * dirtAttenuation;
        // The visible dirt-texture overlay: paints the modulation layer's
        // own dirt pattern on top of the screen so the dirt texture is
        // plainly visible (analogous to the ambient pathway's highOrig *
        // dirt * AmbientDirtInt term). The attenuation alone is too subtle
        // to read as a dirt pattern across most of the
        // frame; this overlay blends in the dirt texture itself. At 0
        // (Dirt Texture Overlay) the pathway is the pure attenuation
        // modulation; at 1 the dirt texture is fully visible on top of the
        // screen and on top of the ambient dirt layer.
        // The light-driven dirt visibility: the overlay's strength scales
        // with the scene's light presence so increased light levels
        // correspondingly enhance the dirt visibility on top of the screen
        // (bright light reveals the grime; darkness dims it toward zero).
        // The response follows the same local-vs-screen-wide blend as the
        // modulation drive (the Atmospheric Response slider) on a smooth
        // luminance curve - not the hard source threshold - so the dirt
        // engages with light presence instead of acting as a static film.
        // The floor is 0 (invisible in darkness) so the adaptation is fully
        // pronounced: only bright light presence drives the dirt visibility.
        // The upper smoothstep edge is floored at 0.99: the slider's ui_max
        // is exactly 1.0, and smoothstep with edge0 == edge1 is the
        // degenerate undefined form the suite guards everywhere (the same
        // 1e-4 floor pattern as the shared depth band mask).
        float lightLocal = smoothstep(min(EFX_AL_LightLocalThreshold, 0.99), 1.0, lumaC);
        float lightScreen = saturate(screenMask * 4.0);
        float lightField = saturate(lerp(lightLocal, lightScreen, amb));
        float dirtVisible = saturate(lightField);
        float dirtOverlayAmt = saturate(EFX_AL_DirtOverlay);
        // AL-SHADOW /: Sensor-Dust Shadow Mode blends the overlay's
        // composite direction. The historical additive form brightens the
        // frame where the dirt is visible (rawRGB + dirtTint * strength *
        // dirtVisible * 1.75), modeling lens grime that catches and
        // re-emits light. The opt-in shadow form instead darkens the frame
        // (rawRGB * max(0.0, 1.0 - dirtCoverage * strength * dirtVisible *
        // 1.75)), modeling real sensor dust that absorbs light and casts a
        // shadow onto the sensor cover glass — dirtCoverage (the dirt
        // texture's luminance, the established alpha-density proxy) drives
        // the shadow density. dirtOverlayAmt still gates the blend weight
        // (0 = no shadow, 1 = full shadow density) so the slider behavior
        // is preserved; only the composite sign flips. At DirtShadowMode
        // == false (the default) the additive overlay runs unchanged —
        // bit-identical to the default form.
        // Sensor-Dust Shadow Mode is a continuous 0-1 blend instead of
        // a binary toggle - 0 keeps the default additive overlay (bit-identical
        // at the default), 1 is the full absorptive sensor-dust shadow, and
        // intermediate values mix both composite directions for a partial shadow
        // response. Each form keeps its own dirtOverlayAmt gating, so the Dirt
        // Texture Overlay weight behaves identically in both directions.
        float shadowFactor = max(0.0, 1.0 - dirtCoverage * EFX_AL_DirtStrength * dirtVisible * 1.75);
        float3 shadowForm = lerp(rawRGB, rawRGB * shadowFactor, dirtOverlayAmt);
        float3 additiveForm = lerp(rawRGB, rawRGB + dirtTint * EFX_AL_DirtStrength * dirtVisible * 1.75, dirtOverlayAmt);
        rawRGB = lerp(additiveForm, shadowForm, saturate(EFX_AL_DirtShadowMode));

        // The dirt pathway CA contributions were removed (the
        // Dirt Modulation CA Visibility slider retired). No per-channel CA
        // displacement is applied to the dirt texture sampling; the
        // composite-tail linear-HDR CA fringe at the function tail applies
        // the chromatic separation to the lens region as a whole, gated by
        // the lensPresenceMask.
    }

    // --- 2. Lens Dirt Layer A: the ambient dirt subsystem ----------------
    // The pathway's sole magnitude control is Light Intensity (the composite
    // below lerps alBase -> highSampleMix by exactly that value, so at 0 the
    // composite is provably the identity and Dirt Intensity alone contributes
    // nothing) - the Light Intensity tooltip's "0 = the pathway is bypassed"
    // contract gates the whole subsystem here AND the three diffusion-chain
    // passes on the same verdict. The former `|| DirtInt > 0` arm ran the
    // per-pixel lens accumulation (and the 25-pass chain) for a no-op and
    // leaked a nonzero alFieldDebug / vignetteDirtSignal into the presence
    // mask, which switched the Override CA fringe, grain, DD and Blend/Depth
    // scoping on where no lens effect was visible. Diagnostic view 7 keeps
    // the field alive at zero intensity (the always-live diagnostic policy).
    float3 alFieldDebug = 0.0.xxx;
    if (EFX_AL_Enable && EFX_AL_UseAmbientDirt
        && (EFX_AL_AmbientDirtLightInt > 0.0 || debugMode == 7))
    {
        float3 alBase = rawRGB;
        // The diffused bright-pass (the 12x (H,V) chain output), clamped to
        // the default ceilings: min(0.0325)*1.15 at the pixel itself,
        // min(0.03)*1.15 at the MIRRORED position (1 - uv — light entering
        // the lens from one side smears across the opposite side).
        float3 high = tex2D(EFX_AL_AlInSampler, uv).rgb;
        high = min(0.0325f, high) * 1.15f;
        float3 highOrig = high;
        float2 flipcoord = 1.0f - uv;
        float3 highFlipOrig = tex2D(EFX_AL_AlInSampler, flipcoord).rgb;
        highFlipOrig = min(0.03f, highFlipOrig) * 1.15f;
        float3 highFlip = highFlipOrig;
        float3 highLensSrc = high;
        alFieldDebug = high;

        // The dirt block (the dirt path; THIS layer's framework fetch
        // stands in for the dirt/overlay pair). The (unreachable)
        // 3.2 renormalization quirk is kept.
        // ONE shared fetch per pixel: the dirt block below and the lens
        // accumulation consume the IDENTICAL framework fetch (the same layer
        // settings), so the former second call was a redundant 1-5-tap
        // catalog re-read per full-resolution pixel (removed; bit-identical
        // output - the fetch is deterministic in its inputs).
        // The dirt pathway CA contributions were removed (the
        // Ambient Dirt CA Visibility slider retired). The plain EFX_AL_DirtFetch
        // is the dirt sample used downstream; no per-channel CA displacement
        // is applied to the dirt texture sampling. The composite-tail
        // linear-HDR CA fringe at the function tail applies the chromatic
        // separation to the lens region as a whole, gated by the
        // lensPresenceMask.
        float3 dirt = EFX_AL_DirtFetch(uv, EFX_AL_AmbientDirtTexture, EFX_AL_AmbientDirtSharpness,
                                       EFX_AL_AmbientDirtInvertH, EFX_AL_AmbientDirtInvertV, EFX_AL_AmbientDirtCoverage);
        // Capture the ambient grime-presence signal for the Lens Vignette's
        // adaptive response (the fetch already carries the layer's Coverage).
        vignetteDirtSignal = max(vignetteDirtSignal, saturate(EFX_Luma(dirt)));
        if (EFX_AL_AmbientDirtInt > 0.0)
        {
            float maxhigh = max(high.r, max(high.g, high.b));
            float threshDiff = maxhigh - 3.2f;

            [flatten]
            if (threshDiff > 0)
            {
                high.r = (high.r / maxhigh) * 3.2f;
                high.g = (high.g / maxhigh) * 3.2f;
                high.b = (high.b / maxhigh) * 3.2f;
            }

            // Continuous overlay blend: 0 = bright-field modulation, 1 = the
            // dirt texture overlay (the former scatter re-emission term was
            // removed with the Dirt Scatter control; the overlay path is the
            // layer's visible dirt contribution).
            float3 highDirt = lerp(highOrig * high * EFX_AL_AmbientDirtInt,
                                   highOrig * dirt * EFX_AL_AmbientDirtInt,
                                   saturate(EFX_AL_AmbientDirtOverlay));

            // The warm branch minus the warm-overlay texture (the catalog
            // model carries one): high += highDirt, then the colored-overlay
            // term contributes 0. The prior chroma-decompose locals
            // (highMix/red/green/blue) fed a now-removed warm/cold overlay
            // term and were never read after declaration; removed.
            highOrig = highOrig + highDirt;
            high = high + highDirt;

            highLensSrc = high * 85f * pow(1.25f - (abs(uv.x - 0.5f) + abs(uv.y - 0.5f)), 2);
        }

        // The smart-weight gate (the four lines; adapt
        // is fixed to 0 — the adaptation-disabled path).
        float origBright = max(highLensSrc.r, max(highLensSrc.g, highLensSrc.b));
        float maxOrig = max((1.8f * EFX_AL_AmbientDirtLensThresh) - pow(origBright * (0.5f - abs(uv.x - 0.5f)), 4), 0.0f);
        float smartWeight = maxOrig * max(abs(flipcoord.x - 0.5f), 0.3f * abs(flipcoord.y - 0.5f)) * (2.2 - 1.2 * (abs(flipcoord.x - 0.5f))) * EFX_AL_AmbientDirtLensInt;
        smartWeight = min(0.85f, max(0, smartWeight));

        // The four-step lens accumulation (the weights 0.7 / 1.15 /
        // 0.7 / (1.15/2 + 1/2); THIS layer's framework fetch supplies the
        // texture (with the layer's inversion, sharpness and coverage
        // applied); the layer's own Color Tint Mode tints it through the
        // bright field's own chroma; highFlip stays frozen, highFlipOrig
        // accumulates steps 2-4, and the final step's raw unmasked term is
        // kept).
        float alSum = highOrig.r + highOrig.g + highOrig.b;
        float3 alChroma = (alSum > 0.000001) ? highOrig * rcp(alSum) : 1.0.xxx;
        float3 lensTex = EFX_AL_DirtTinted(dirt, src.rgb, alChroma, EFX_AL_AmbientDirtTintMode,
                                           EFX_AL_AmbientDirtTint, EFX_AL_AmbientDirtColorResponse);
        // The ambient layer's chroma adaptation: the same shared coupling as
        // the modulation layer's (toward the scene's dominant light
        // chromaticity, luminance preserved), riding this layer's own slider.
        // Skipped at the default 0 (bit-identical).
        lensTex = EFX_VCore_ColorAdaptation(lensTex, dirtAdaptChroma, EFX_AL_AmbientDirtColorAdaptation);
        float3 highLens = highFlip * lensTex * 0.7f * smartWeight;
        high += highLens;

        highLens = highFlipOrig * lensTex * 1.15f * smartWeight;
        highFlipOrig += highLens;
        high += highLens;

        highLens = highFlipOrig * lensTex * 0.7f * smartWeight;
        highFlipOrig += highLens;
        high += highLens;

        highLens = highFlipOrig * lensTex * 1.15f * smartWeight / 2f + highFlipOrig * smartWeight / 2f;
        highFlipOrig += highLens;
        high += highLens;

        // The composite (the adaptation-disabled branch of the reference's
        // screen-blend law): a screen blend extrapolated by Light Intensity,
        // with the low-luminance fallback that pulls near-black pixels back
        // toward base. Alpha is excluded from the extrapolation (the default
        // carries it through float4; the layered composite keeps src.a).
        float3 highSampleMix = 1.0f - ((1.0f - alBase) * (1.0f - high * 1.0f));
        float3 baseSample = lerp(alBase, highSampleMix, max(0.0f, EFX_AL_AmbientDirtLightInt));
        float baseSampleMix = baseSample.r + baseSample.g + baseSample.b;
        rawRGB = baseSampleMix > 0.008 ? baseSample : lerp(alBase, highSampleMix, max(0.0f, EFX_AL_AmbientDirtLightInt * 0.85f) * baseSampleMix);

        // The dirt pathway CA contributions were removed (the
        // Ambient Dirt CA Visibility slider retired). No per-channel CA
        // displacement is applied to the dirt texture sampling; the
        // composite-tail linear-HDR CA fringe at the function tail applies
        // the chromatic separation to the lens region as a whole, gated by
        // the lensPresenceMask.
    }

    // --- 3. Lens Vignette + 4. Lens Flare: the adaptive optical composite ---
    // The flare buffer is sampled ONCE here (rgb for the additive composite,
    // alpha as the streak's diagnostic magnitude channel). The Lens Vignette
    // consumes the flare field's luminance for its adaptive response and
    // applies BEFORE the flare add: the mechanical occlusion happens at the
    // barrel, before the internal reflections the flare categories model, so
    // the flare composite lands ON TOP of the vignetted image and the streaks
    // and ghosts punch through the darkened corners (the flare itself stays
    // unvignetted by construction).
    float3 flareDebug = 0.0.xxx;
    float streakDebug = 0.0;
    const bool flareChainActive = EFX_AL_Enable
        && ((EFX_AL_UseLensFlare && EFX_AL_GhostIntensity > 0.0)
            || (EFX_AL_ChapmanEnable && EFX_AL_ChapmanIntensity > 0.0)
            || (EFX_AL_UseAnamorphic && EFX_AL_AnamorphicIntensity > 0.0)
            || debugMode == 8 || debugMode == 9);
    // The SHAFT system (Shaft Intensity/Scale/Curve and the
    // around-object tracking rays) is for the Ghost Flares and Chapman Flare
    // ONLY. The anamorphic flare has its own diffraction spike system
    // (EFX_AL_SpriteMask at cellBase 8 in FlarePS) and must NOT use the light
    // tracking rays. The ghostChapmanActive boolean excludes the anamorphic
    // toggle and the streak-only diagnostic view (debug 9) so the shaft
    // system stays dormant when only the anamorphic category is active (the
    // flare buffer's combined RGB would otherwise light up flareSpriteVis
    // from the anamorphic field alone, triggering the shaft composite on a
    // category the shafts were never meant to serve).
    // The flare-buffer diagnostic view (debug 8) does NOT keep the shaft
    // pipeline alive: view 8 renders the flare BUFFER (flareDebug) and the
    // shafts are composited onto the scene (rawRGB) - never written to the
    // flare buffer - so the shaft work (the zoom blur, the depth fetch and
    // the 12-step occlusion march) was provably discarded on that view.
    const bool ghostChapmanActive = EFX_AL_Enable
        && ((EFX_AL_UseLensFlare && EFX_AL_GhostIntensity > 0.0)
            || (EFX_AL_ChapmanEnable && EFX_AL_ChapmanIntensity > 0.0));
    float3 lensflareSample = 0.0.xxx;
    if (flareChainActive)
    {
        float4 flareSample4 = tex2D(EFX_AL_Flare1Sampler, uv);
        lensflareSample = flareSample4.rgb;
        flareDebug = lensflareSample;
        streakDebug = flareSample4.a; // the streak's magnitude channel (debug view 9)
    }

    // --- 3. Lens Vignette: the adaptive optical transmission ----------------
    // The transmission factor (the selected model on the corner-normalized
    // metric, the independent per-side shaping, and the adaptive dirt/flare
    // response) multiplies the dirt-carrying image: grime in the corners
    // reads heavier inside the darkened rim (vignette -> dirt), while the
    // grime presence and the flare glare locally lift the darkening
    // (dirt/flare -> vignette). Skipped entirely when the vignette is off
    // or its Strength is 0 (the factor short-circuits to exactly 1 - no
    // model math). flareLuma is pre-scaled 0.5: the flare
    // buffer is HDR (the category intensities reach 200x), so the raw
    // luminance saturates the response at a fraction of its range.
    float vignetteDebug = 1.0;
    if (EFX_AL_Enable && EFX_AL_UseVignette && EFX_AL_VignetteStrength > 0.0)
    {
        const float flareLuma = saturate(EFX_Luma(lensflareSample) * 0.5);
        // bake the Vignette CA into the transmission
        // factor itself. The Vignette CA Visibility slider (always from the
        // Lens Vignette group) gates whether the CA runs at all; it is set to
        // 0 when Override CA is off (the shipped gate: the Vignette CA only
        // runs when the centralized CA override is on). The centralized
        // caMode / caStrength / caSpread resolved above drive the per-channel
        // Radial shift (the per-feature Vignette CA Override
        // subcategory was retired; the vignette CA now uses the centralized
        // CA values). The enhancement is ADDITIVE on top of the centralized
        // Implementation / CA Strength / CA Spread settings (it does NOT
        // replace them); the visibility slider scales the per-channel radial
        // shift magnitude.
        const float vignetteCAVis = EFX_AL_OverrideCA ? saturate(EFX_AL_VignetteCAVisibility) : 0.0;
        // The VignetteFactor returns a per-channel transmission float3 (the CA
        // is baked into the radial metrics — red/blue channels get a small
        // radial offset, green stays put). When CA is inactive (mode 0,
        // strength 0, or visibility 0), all three channels share the same
        // scalar transmission (bit-identical to the default behavior).
        // The motion metric is fetched from the 1x1 motion-response target
        // (written by the VignetteMotionResponse pass earlier in the frame).
        // The fetch is only run when the optional animation subgroup is
        // enabled; otherwise vignetteMotion stays at 0 and the function uses
        // the slider Radius/Softness directly (bit-identical to the slider
        // baseline).
        float vignetteMotion = 0.0;
        if (EFX_AL_Enable && EFX_AL_UseVignette && EFX_AL_UseVignetteAnimation)
            vignetteMotion = tex2D(EFX_AL_MotionMetricSampler, float2(0.5, 0.5)).r;
        float3 vignetteTransmission = EFX_AL_VignetteFactor(uv, vignetteDirtSignal, flareLuma,
                                                             vignetteMotion,
                                                             caMode, caStrength, vignetteCAVis, caSpread);
        // The scalar average for the debug view 10 (the per-channel
        // transmission is shown directly in the debug view; the scalar
        // average feeds the lensPresenceMask below). EFX_Luma is the
        // luminance-weighted average (a more meaningful "how much the
        // vignette darkens" metric than the unweighted arithmetic mean).
        vignetteDebug = EFX_Luma(vignetteTransmission);
        rawRGB *= vignetteTransmission;
    }

    if (flareChainActive)
        rawRGB += 0.25 * lensflareSample;

    // --- Light Shafts: the tracking faded image-offset shaft -----------
    // The Flare Sprite subgroup's Shaft Intensity/Scale/Curve drive a
    // tracking-reference-methodology zoom-blur of the SCENE (the back buffer, not
    // the flare field) toward the tracked brightest source (the 16x16 coarse
    // reduction + the 1x1 delay-smoothed pivot), pow'd by the Curve. The
    // averaged, pow-darkened scene content is the faded image-offset shaft -
    // successive radial copies of the frame pulled toward the light - which
    // lands as light streaks ON THE SCENE OBJECTS in front of the source.
    // Applied as the tracking screen blend in its HDR-SAFE headroom form
    //   color += rays * Intensity * (1 - saturate(color))
    // which is algebraically identical to the verbatim law
    //   1 - (1-color)(1-rays*Intensity)  ==  color + rays*Intensity*(1-color)
    // for every LDR pixel (color <= 1). The headroom form is required here
    // because this composite blends AFTER the flare add and the flare buffer
    // is HDR (the category intensities reach 200x), so the sprite core sits
    // far above 1: the verbatim double-negation form folds exactly there
    // ((1-color) and (1-rays*Intensity) both negative multiply to a positive,
    // pulling the blinding core DOWN to 1.0 or below - a dark spot at the
    // sprite's center), while the headroom form adds nothing above 1 (the
    // core keeps its flare punch) and can never subtract light. The Shaft
    // Near Depth Floor, Shaft Highlights (Shaft Clarity), Shaft Highlight
    // Depth Bias / Falloff, the per-light highlight shaping
    // controls (Thickness / Occlusion / Gloss) and Shaft Response (Task
    // 3.4) shape the shaft composite inside EFX_AL_LightShafts (see that
    // function). Skipped entirely when the Flare Sprite is off,
    // Shaft Intensity is 0, or the flare chain is inactive (no sprite signal).
    // Gated on ghostChapmanActive (NOT flareChainActive) so the
    // shaft system stays dormant when only the Anamorphic Flares category is
    // active. The anamorphic flare has its own diffraction spike system and
    // Must NOT use the light tracking rays. The Sprite Brightness
    // coupling is RESTORED: the shafts' visibility is driven by the flare
    // sprite's own luminance (the diffused flare buffer's luminance, which
    // carries the Sprite Brightness multiplier), so the tracking rays ride
    // the sprite light the user actually sees. This is the more realistic
    // lens behavior - the shafts are the sprite's light smeared across the
    // scene - and it prevents the tracking rays from flickering when the
    // flare sprite is hidden (a hidden sprite gates the shafts to exactly
    // zero instead of letting the pivot's scene luminance keep them alive).
    float flareSpriteVis = 0.0; // exposed for the per-feature CA Visibility below
    float shaftAmount = 0.0;
    // Hoisted region depth: ONE EFX_SampleDepth fetch at the composite uv
    // shared by the light-shaft helper (its Near Depth Floor, Highlights and
    // occlusion gates - via the pixelDepth parameter) and the composite's
    // region gate at the tail (the pre-sampled EFX_Kernel_DepthGateD form,
    // bit-identical to the uv form it replaces - identical clamp and
    // linearization). Fetched lazily at the first consumer so the
    // disabled-effect and no-depth-gate configurations keep their zero-fetch
    // fast paths; the shaft helper used to re-fetch the same texel internally
    // (up to three fetches per shaft pixel when the floor, highlights and
    // occlusion gates were all live).
    float regionDepth = 0.0;
    bool regionDepthFetched = false;
    // The flare sprite's visibility: the diffused flare buffer's luminance
    // IS the sprite signal (the field was multiplied by the sprite mask in
    // FlarePS, then blurred). Where the sprite is invisible the field is
    // zero, so spriteVis is zero and the shafts do not appear.
    // Computed OUTSIDE the shaft gate: the per-feature Sprite CA Visibility
    // consumes this signal and its tooltip documents it DECOUPLED from the
    // shaft composite. The historical placement inside the shaft gate
    // silently zeroed the sprite CA whenever Shaft Intensity sat at its
    // default 0 (or only the Anamorphic category was active) - a dead
    // feature under exactly the configurations the Sprite CA tooltip
    // documents as live, without corrupting any pixel (the un-CA'd sprite
    // rendered instead). The shaft gate below consumes the same value.
    if (EFX_AL_Enable && EFX_AL_UseFlareSprite)
    {
        flareSpriteVis = saturate(EFX_Luma(lensflareSample) * EFX_AL_FlarePresenceGain);
    }
    if (EFX_AL_Enable && EFX_AL_UseFlareSprite && EFX_AL_LightShaftIntensity > 0.0
        && ghostChapmanActive)
    {
        // Sprite Brightness coupling restored: the sprite-coupled
        // flareSpriteVis (the diffused flare buffer's luminance, which carries
        // the Sprite Brightness multiplier from the shared sprite mask) gates
        // the whole shaft composite, exactly like the pre-decoupling form:
        // where the sprite is invisible the field is zero, the shafts vanish
        // completely (no flicker), and the shaft brightness tracks the sprite
        // light the user actually sees. The pivot texture's delay-smoothed
        // source luminance still drives the ray tracking inside
        // EFX_AL_LightShafts (the pivot UV and the source-brightness contrast
        // shaping), so the rays still CONTRACT toward the tracked brightest
        // source - only the visibility gate and the blend amount are
        // sprite-coupled again.
        if (flareSpriteVis > 0.0)
        {
            // First consumer of the hoisted region depth (see the declaration
            // above): fetch once here and hand it to the shaft helper through
            // its pixelDepth parameter.
            regionDepth = EFX_SampleDepth(uv);
            regionDepthFetched = true;
            float3 rays = EFX_AL_LightShafts(uv, regionDepth, flareSpriteVis, quality);
            shaftAmount = max(EFX_AL_LightShaftIntensity, 0.0) * flareSpriteVis;
            // The tracking screen blend, HDR-safe headroom form: the rays add
            // light to the scene along the radial streak paths toward the
            // tracked brightest source, bounded by each pixel's remaining
            // brightness headroom - exactly the verbatim law
            // 1 - (1-color)(1-rays*Intensity) for LDR pixels, and a pure
            // no-op above 1 (the HDR flare-lifted sprite core keeps its
            // blinding brightness instead of folding into a dark spot: the
            // raw double-negation form multiplied two negatives exactly there
            // and pulled the core DOWN below its surroundings).
            rawRGB += rays * shaftAmount * (1.0 - saturate(rawRGB));
        }
    }

    // Per-feature CA Visibility (Tasks 2.4, 2.5, 2.6, 2.7, 3.3, 3.4, 3.5): the
    // per-feature CA contributions are now tailored to each feature and
    // confined to where the feature actually contributes. All three per-
    // feature enhancements use the centralized Implementation / CA Strength /
    // CA Spread settings resolved above (the per-feature CA Override
    // Subcategory was retired in — each feature's CA Visibility
    // slider scales the additive enhancement on top of the centralized CA,
    // not a separate per-feature CA value set).
    // - Sprite CA Visibility (renamed from Flare CA
    //     Visibility): an ADDITIVE CA delta on the flare sprite (per-channel
    //     displaced flare buffer sampling via EFX_AL_BufferFetchCA — the
    //     displaced samples come from the FLARE BUFFER, NOT the back buffer;
    //     the chromatic separation is baked into the sprite itself). The
    //     shafts are DECOUPLED from this slider (the shafts have their own
    //     Shaft Intensity / Scale / Curve controls) so the sprite CA never
    //     bleeds into the shaft composite. The sprite presence is the diffused
    //     flare buffer's luminance (no longer the max of sprite + shaft).
    //     Gated on Ghost or Chapman Application Mode == Environmental (the
    //     sprite is shared between Ghost + Chapman), Use Flare Sprite, and
    //     Override CA. The delta is multiplied by lensPresenceMask as a
    // Defensive outer gate so the CA never bleeds outside the
    //     lens region.
    // - Anamorphic CA Visibility (): the chromatic
    //     separation is BAKED INTO the streak deposits themselves (a per-
    //     channel axis-direction phase offset along bdir, applied to the
    //     streak taps in EFX_AL_AnamStreakPS). The streak-axis CA is confined
    //     to the streak deposits (no back-buffer fetch), so subtitle/UI text
    //     never receives a streak CA fringe.
    // - Vignette CA Visibility (): the chromatic
    //     separation is BAKED INTO the vignette transmission factor itself
    //     (per-channel radial metrics in EFX_AL_VignetteFactor). The vignette
    //     CA is part of the vignette darkening (no back-buffer fetch), so
    //     subtitle/UI text never receives a vignette CA fringe.
    // The Dirt Modulation and Ambient Dirt per-layer CA contributions were
    // Removed in (the dirt pathway CA Visibility sliders retired);
    // the dirt fetches are now plain EFX_AL_DirtFetch calls and the
    // composite-tail linear-HDR CA fringe at the function tail applies the
    // chromatic separation to the lens region as a whole, gated by the
    // lensPresenceMask.
    // The lensPresenceMask is computed HERE (before the per-feature
    // CA block) so the Sprite CA delta can use it as a defensive outer gate.
    // The mask is the combined dirt + flare + vignette presence factor; all
    // signals are available at this point (alFieldDebug, vignetteDirtSignal,
    // lensflareSample, vignetteDebug are all set above).
    float lensPresenceMask = 0.0;
    lensPresenceMask = max(lensPresenceMask, saturate(EFX_Luma(alFieldDebug) * EFX_AL_DirtPresenceGain));
    lensPresenceMask = max(lensPresenceMask, vignetteDirtSignal);
    if (flareChainActive)
        lensPresenceMask = max(lensPresenceMask, saturate(EFX_Luma(lensflareSample) * 0.5));
    lensPresenceMask = max(lensPresenceMask, 1.0 - vignetteDebug);
    // Tailored additive CA enhancement for the flare sprite. The
    // Sprite CA Visibility slider controls an ADDITIVE CA delta on top of the
    // centralized Implementation / CA Strength / CA Spread settings (it does
    // NOT replace them). The enhancement uses the centralized caMode /
    // caStrength / caSpread resolved above and the EFX_AL_BufferFetchCA helper
    // on the flare buffer — the displaced samples come from the FLARE BUFFER
    // (the sprite field), not the back buffer, so the chromatic separation is
    // baked into the sprite itself. The delta (caDisplacedFlare -
    // lensflareSample) is added to rawRGB as an additive contribution. Gated
    // on (the former spriteCAEnv Application-Mode flag was removed as dead -
    // Removed the modes and left the constant pinned at true):
    //   - Use Flare Sprite (the toggle gate)
    //   - a Ghost or Chapman sprite actually contributes (ghostChapmanActive):
    //     the enhancement is a SPRITE feature - in an anamorphic-only
    //     configuration the flare buffer carries the streak, which already
    //     bakes its own streak-axis CA in the streak pass, so chromatically
    //     displacing the combined buffer here double-fringed the streak and
    //     fired where no flare sprite exists (the former block ran on the
    //     combined-buffer luminance alone). In mixed configurations the
    //     displaced fetch sees the combined field (the streak's share
    //     participates at the same centralized strength - the two enhance-
    //     ments displace coherently); the anamorphic-only double-CA is gone.
    //   - Override CA (the centralized CA override is on)
    //   - Sprite CA Visibility > 0 (bypassed when 0 — the default)
    //   - caMode != 0 (None bypasses) and caStrength > 0 (zero strength
    //     bypasses — gated by CA Strength)
    //   - lensPresenceMask > 0 (scoped by the lens presence)
    //   - Not in an own-diagnostic view (debug < 6 or debug > 10)
    // The delta is multiplied by lensPresenceMask as a defensive outer gate
    // So the CA never bleeds outside the lens region.
    if (EFX_AL_OverrideCA && EFX_AL_UseFlareSprite
        && ghostChapmanActive
        && EFX_AL_SpriteCAVisibility > 0.0
        && caMode != 0 && caStrength > 0.0
        && lensPresenceMask > 0.0
        && (debugMode < 6 || debugMode > 10))
    {
        // The sprite presence is the diffused flare buffer's luminance (the
        // sprite mask already gated the ghost/Chapman field; the streak share
        // of the combined buffer participates only in mixed configurations).
        // The shafts are DECOUPLED —
        // no longer max'd with the shaft amount — so the sprite CA never
        // bleeds into the shaft composite.
        float spritePresence = flareSpriteVis;
        float effSpriteCAStrength = caStrength * saturate(EFX_AL_SpriteCAVisibility) * spritePresence;
        if (effSpriteCAStrength > 0.0)
        {
            // Per-channel CA-displaced flare buffer fetch; the delta
            // (displaced - plain) is the additive chromatic separation on the
            // flare sprite. The helper internally clamps UVs and uses the
            // centralized displacement math - the delta is
            // multiplied by lensPresenceMask as a defensive outer gate so the
            // CA never bleeds outside the lens region (the flare buffer can
            // carry residual sprite signal in regions the lens effects do not
            // otherwise touch; the lensPresenceMask confines the CA to the
            // lens-active area).
            float3 caDisplacedFlare = EFX_AL_BufferFetchCA(uv, EFX_AL_Flare1Sampler,
                                                             caMode, effSpriteCAStrength, 1.0,
                                                             caLens, caSpread, 0.0,
                                                             lensflareSample);
            rawRGB += (caDisplacedFlare - lensflareSample) * lensPresenceMask;
        }
    }

    // Diagnostic routing: the own-diagnostic views 6-10 render their
    // respective signals; the shared views 0-5 and DD views 11-13 render the
    // composite through EFX_DebugOutput.
    float3 diagnostic = 0.0.xxx;
    if (debugMode == 6) diagnostic = sourceMask.xxx;
    else if (debugMode == 7) diagnostic = min(1.0, alFieldDebug * 27.0);        // the colored ambient dirt field, amplified for visibility
    else if (debugMode == 8) diagnostic = min(flareDebug * 4.0, 4.0);        // amplified for visibility
    else if (debugMode == 9) diagnostic = min(streakDebug * 4.0, 4.0).xxx;   // the streak magnitude channel, amplified
    else if (debugMode == 10) diagnostic = vignetteDebug.xxx;                // the vignette transmission factor (1 = clear)

    // The own-diagnostic views 6-10 bypass the composite + DD + EFX_DebugOutput
    // entirely and return their diagnostic signal directly.
    if (debugMode >= 6 && debugMode <= 10)
        return float4(diagnostic, 1.0);

    // The lens-effect presence gate: the shared CA fringe lands only where
    // the optical layer actually contributes - the ambient dirt field, the
    // dirt pathways' grime presence, the flare field's luminance or the
    // vignette darkening. Regions none of the active features touch (and
    // frames with every feature off, or the master Enable off: every field
    // below is then zero and the vignette factor 1) carry no chromatic
    // fringe; the signal scales with each feature's local contribution.
    // The fringe's displaced-source fetch is skipped entirely wherever the
    // gated value is provably zero - the same fetch-gating pattern the
    // depth-of-field (fringeGate) and volumetric-fog (fogFringeMask)
    // composites apply, here additionally gated on the depth region (the
    // compositor scales the fringe by the region factor, so a zero region
    // discards the fetch's result). The own-diagnostic views 6-10 have
    // already returned above, so the debug range in the gate is the
    // defensive belt-and-braces form the DOF composite uses. (With the
    // master Enable off the mask is provably 0 here, which keeps the
    // disabled-effect composite exactly the source - matching DOF
    // Strength=0, Bloom MasterActive=false and Fog Strength=0/Density=0,
    // all of which return a zero fringe in their master-disable bypass.)
    // The depth gate itself is skipped when the master Enable is off: the
    // composite then degrades to exactly the source (the blend is forced to
    // Normal and the fringe is provably zero), so the gate's depth fetch
    // would be dead work under a non-Full-Screen range or a positive
    // baseline.
    // The lensPresenceMask was MOVED UP to before the per-feature
    // Sprite CA block above so the Sprite CA delta can use it as a defensive
    // outer gate. The mask is the combined dirt + flare + vignette presence
    // factor; all signals are available at the per-feature CA point (above).
    float region = 1.0;
    if (EFX_AL_Enable)
    {
        // Pre-sampled-depth region gate (EFX_Kernel_DepthGateD): bit-identical
        // to the uv form it replaces - identical clamp/linearization through
        // EFX_SampleDepth, and the collapsed cases (depth unusable, Full
        // Screen with a zero baseline) ignore the depth exactly like the uv
        // form. The fetch is the hoisted region depth shared with the
        // light-shaft helper above; when the shafts never ran, fetch it here
        // on demand only when the gate actually samples (the same
        // positive-baseline/layer condition the uv form applies internally),
        // preserving the zero-fetch fast paths of the collapsed cases.
        if (!regionDepthFetched && depthState.usable
            && (depthState.layer > 0 || depthState.baseline > 0.0))
            regionDepth = EFX_SampleDepth(uv);
        region = EFX_Kernel_DepthGateD(regionDepth, depthState, 1.0);
    }
    // / verification: scope Override effects to
    // lens regions. When an Override toggle is ON, restrict the respective
    // contribution to where the lens effects (ambient dirt, dirt modulation,
    // flare, vignette) actually contribute, by multiplying by the
    // lensPresenceMask (the combined dirt + flare + vignette presence factor
    // computed above). The CA fringe is gated by lensPresenceMask in the
    // linear-HDR fringe block below (the existing unconditional
    // lensPresenceMask multiplier serves this for the CA contribution); the
    // Blend and Depth contributions are gated here through effectiveOpacity /
    // effectiveRegion, and the DD contribution is gated at the DD stage. When
    // an Override toggle is OFF, the framework's resolved value passes through
    // unmodified (the contribution applies across the full effect region —
    // The historical behavior). For CA specifically: with the
    // Framework now applying CA full-screen, when OverrideCA is
    // OFF this effect applies NO CA itself — the composite-tail CA fringe
    // gate (EFX_AL_OverrideCA) below skips the local displaced-source fetch
    // entirely, leaving the Framework's full-screen CA in place. When
    // OverrideCA is ON, this effect applies its local CA to the lens regions
    // only (gated by lensPresenceMask inside the fringe block).
    // Verified: all four Override toggles (Blend, Depth, CA, DD)
    // are scoped to the lensPresenceMask (the combined dirt + flare +
    // vignette presence factor). The flareChainActive gate on the flare
    // buffer's contribution to lensPresenceMask ensures the flare part of the
    // presence only registers when a flare category is actually active (the
    // anamorphic is part of the combined flare buffer, so its presence is
    // captured too). When all lens features are off, lensPresenceMask is 0
    // and every Override contribution degrades to exactly zero — bit-identical
    // to the source.
    float lensPresence = lensPresenceMask;
    // The composite's resolved blend mode: the artistic modes apply only
    // while the master switch is on and at least one lens feature is
    // actually contributing (an all-off or disabled configuration takes the
    // Normal path so the presence-scoped region below degrades to the plain
    // region - the same contradiction the Enable guard closes for the
    // master switch). Hoisted above the scoping block so the helper and the
    // composite below read one shared value.
    const bool lensFeaturesActive =
           (EFX_AL_UseLensDirt && EFX_AL_DirtStrength > 0.0)
        || (EFX_AL_UseAmbientDirt && EFX_AL_AmbientDirtLightInt > 0.0)
        || (EFX_AL_UseVignette && EFX_AL_VignetteStrength > 0.0)
        || (EFX_AL_UseLensFlare && EFX_AL_GhostIntensity > 0.0)
        || (EFX_AL_ChapmanEnable && EFX_AL_ChapmanIntensity > 0.0)
        || (EFX_AL_UseAnamorphic && EFX_AL_AnamorphicIntensity > 0.0);
    int activeBlend = (EFX_AL_Enable && lensFeaturesActive) ? blendMode : 0;
    // Composite scoping (the suite-wide rule, centralized in
    // EFX_CompositeScoping): the presence scopes the composite REGION under
    // the artistic blend modes only - with every lens feature off (or the
    // master toggle off) the raw layer equals the source, which an artistic
    // mode would otherwise blend with itself (Add doubles the untouched
    // frame, Difference blacks it). The user's opacity applies as-is: the
    // former form folded the presence into the opacity under Override
    // Blending as well (the squared-presence defect) and dimmed
    // legitimately active flare/dirt at partial coverage.
    float effectiveOpacity, effectiveRegion, grainPresence;
    EFX_CompositeScoping(activeBlend, opacity, region, lensPresence,
                         effectiveOpacity, effectiveRegion, grainPresence);
    // Composite-tail chromatic aberration fringe. The per-category
    // Application Mode selectors (Ghost / Chapman / Anamorphic) were REMOVED.
    // All three categories now ALWAYS composite via the Environmental path, so
    // the composite-tail fringe ALWAYS runs the LINEAR-HDR form (the former
    // Plain display-referred form was retired). The linear form computes the
    // fringe delta in LINEAR HDR space for physically-correct chromatic
    // separation that interacts with the HDR flare-lifted content. The
    // display-referred form compressed the chromatic separation in highlights
    // (the gamma encoding made the displaced-source delta smaller in bright
    // regions, where the CA is most visible). The linear form converts the
    // source to linear, computes the fringe delta in linear space, and the
    // composite adds the linear delta before the final display-referred output
    // (the composite output stays in display-referred space — the delta is
    // just computed in linear). Bit-identical at CA Strength 0 (the fringe is
    // zero regardless of the space). The lensPresenceMask scales the delta
    // exactly. The composite's EFX_CompositeMasked adds the fringe delta to
    // the raw layer in display-referred space.
    // When OverrideCA is OFF, this effect applies NO CA itself (the
    // Framework applies CA full-screen). When OverrideCA is ON, the
    // CA is applied to the lens regions only (gated by lensPresenceMask).
    float3 fringeDelta = 0.0.xxx;
    if (EFX_AL_OverrideCA //: only apply local CA when OverrideCA is ON
        && (debugMode < 6 || debugMode > 10) && lensPresenceMask > 0.0 && region > 0.0
        && caMode != 0 && caStrength > 0.0)
    {
        // Environmental (always true after ): compute the fringe delta
        // in linear HDR space for physically-correct chromatic separation that
        // interacts with the HDR flare-lifted content. Convert the plain source
        // to linear, compute the displaced source in linear (the
        // EFX_CA_Source helper samples the back buffer; we convert its
        // output to linear), and the delta is the linear-space
        // difference. The direct form (linearDelta * lensPresenceMask)
        // preserves the sign and produces a symmetric chromatic
        // separation; the scale 1.0 keeps the delta magnitude unchanged
        // from the linear-space computation.
        float3 plainLinear = EFX_ToLinearHDR(src.rgb);
        float3 displacedLinear = EFX_ToLinearHDR(EFX_CA_Source(uv, caMode, caStrength, caLens, src.rgb, caSpread, 0.0));
        float3 linearDelta = displacedLinear - plainLinear;
        fringeDelta = linearDelta * lensPresenceMask;
    }

    float4 raw = float4(rawRGB, src.a);
    // When the master Enable is off, the raw layer is the untouched source
    // (rawRGB = src.rgb) and artistic blend modes would amplify it (Add
    // doubles the source, Multiply squares it, etc.), contradicting the
    // documented "no residual contribution" contract of the Enable toggle.
    // Force Normal blend so the composite degrades to src (the fringe is
    // already provably zero through the presence gate above) so the composite
    // is exactly src when the effect is disabled.
    // Neutral-configuration guard (the Enable guard's sibling): with Enable
    // ON but every lens feature at its neutral configuration (modulation dirt
    // off / Strength 0, ambient dirt off / Light Intensity 0, vignette off /
    // Strength 0, and no flare category above zero intensity - the shafts and
    // the sprite CA ride the Ghost/Chapman intensities), rawRGB stays exactly
    // src.rgb and the presence-gated fringe / grain deltas are zero, so an
    // artistic framework blend (Add doubles, Multiply squares) would amplify
    // the untouched source - the same contradiction the Enable guard above
    // closes for the master switch. Uniform-coherent (no per-pixel blend
    // switching, no seams); the diagnostic views never enable the blend.
    // (lensFeaturesActive / activeBlend are computed with the composite
    // scoping block above.)
    // Local film grain (Override Film Grain contract): when the override is
    // ON, the shared EFX_Grain_Apply family rides the lens output scaled by
    // the lens presence factor, so the grain lands only where the lens
    // effects actively contribute; the region gate inside EFX_CompositeMasked
    // restricts it exactly like the CA fringe. When the override is OFF the
    // framework's global full-screen grain pass covers the frame and no local
    // grain applies. Presence-guarded lazy evaluation: at lensPresence <= 0
    // the helper's return is provably exactly 0 (delta * saturate(0), and
    // every grain implementation is finite - the Box-Muller / quasi-HDR
    // helpers floor their denominators), so the synthesis itself is skipped
    // on lens-free pixels instead of running and being multiplied by zero
    // (bit-identical output; the effect-disabled and quiet-lens
    // configurations never pay the hash/noise evaluation).
    // Grain presence: applied exactly once (the helper keys it on the blend
    // mode - under the artistic modes the composite's region term already
    // carries the presence, so the delta must not pre-scale by it again).
    float3 grainDelta = (EFX_AL_OverrideGrain && lensPresence > 0.0 && debugMode < 6)
        ? EFX_Kernel_FilmGrainDelta(EFX_AL_OverrideGrain, grainState, pos.xy, raw.rgb, grainPresence, EFX_AL_Timer * 0.001, debugMode)
        : 0.0.xxx;
    float4 finalColor = EFX_CompositeMasked(src, raw, activeBlend, effectiveOpacity, effectiveRegion, fringeDelta + grainDelta);
    // The Debanding & Dithering stage runs on the composite output unless an
    // own-diagnostic view (6-10) is active. The DD debug-base is 11.
    // When Override DD is on, restrict the DD contribution to where
    // the lens effects actually contribute, by lerping between the pre-DD
    // composite and the DD output by the lensPresence factor (0 = the DD is
    // fully suppressed outside the lens region; 1 = the full DD applies
    // inside it). When Override DD is off, the composite passes through
    // untouched: the framework's own full-screen DebandDither pass has
    // already applied the shared global systems across the entire frame
    // exactly once (before any EchelonFX effect runs), so re-applying them
    // here would deband and dither the frame a second time. The shared DD
    // diagnostic views (11-13) stay available in both override states as
    // on-demand previews of the resolved systems.
    if (debugMode < 6 || debugMode > 10)
    {
        if (EFX_AL_OverrideDD)
        {
            float4 ddOutput = EFX_Kernel_DebandDither(finalColor, uv, pos.xy, ddState, debugMode, 11);
            finalColor = lerp(finalColor, ddOutput, lensPresence);
        }
        else if (debugMode >= 11 && debugMode <= 13)
        {
            finalColor = EFX_Kernel_DebandDither(finalColor, uv, pos.xy, ddState, debugMode, 11);
        }
    }
    return EFX_DebugOutput(src, raw, finalColor, debugMode, diagnostic, uv, EFX_FWActive,
                           depthState.layer, depthState.nearBound, depthState.farBound,
                           depthState.cull, depthState.usable);
}

technique EchelonFX_AdaptiveLens <
    enabled = false;
    ui_label = "EchelonFX | Adaptive Lens";
    ui_tooltip =
        "********************************************************\n"
        "*                                                      *\n"
        "*              EchelonFX | Adaptive Lens               *\n"
        "*                                                      *\n"
        "********************************************************\n"
        "\n"
        "Scene-adaptive lens simulation built from\n"
        "the light already present in the frame.\n"
        "\n"
        "Ambient Dirt: diffused bright-pass grime accumulation\n"
        "Dirt Modulation: dirt coverage + light-driven overlay\n"
        "Flare Sprite: shared sprite mask, starburst, shafts\n"
        "Ghost Flare: 19-ghost chromatic reflection chain\n"
        "Chapman Flare: defocused chromatic ghost chain\n"
        "Anamorphic Flare: horizontal blue diffraction streak\n"
        "Lens Vignette: mechanical/sensor falloff, per-side shape\n"
        "\n"
        "Each category is gated by its own Enable toggle;\n"
        "the master Enable toggle gates the whole effect.\n"
        "\n"
        "********************************************************\n"
        "";
    ui_category_order = "Adaptive Lens\0Lens Dirt\0Lens Flare\0Lens Vignette\0Blending\0Film Grain\0Depth Buffer\0Chromatic Aberration\0Debanding & Dithering\0Debug\0";
>
{
    // The anamorphic streak chain (half resolution): the Chapman-methodology
    // source detection -> the multi-layer horizontal line spread -> the
    // vertical cross-section.
    pass AnamorphicSource   { VertexShader = PostProcessVS; PixelShader = EFX_AL_AnamSourcePS; RenderTarget = EFX_AL_FlareTex1; }
    pass AnamorphicStreak   { VertexShader = PostProcessVS; PixelShader = EFX_AL_AnamStreakPS; RenderTarget = EFX_AL_AnamTexA; }
    pass AnamorphicSoftness { VertexShader = PostProcessVS; PixelShader = EFX_AL_AnamSoftPS;   RenderTarget = EFX_AL_AnamTexB; }
    pass ChapmanSource      { VertexShader = PostProcessVS; PixelShader = EFX_AL_ChapmanSourcePS; RenderTarget = EFX_AL_AnamTexA; }

    // The ambient dirt diffusion chain (1/16 resolution — trivial cost).
    pass AmbientDirtBrightPass { VertexShader = PostProcessVS; PixelShader = EFX_AL_AlDetectHigh; RenderTarget = EFX_AL_AlInTex; }
    pass AmbientDirtH1  { VertexShader = PostProcessVS; PixelShader = EFX_AL_AlHGB; RenderTarget = EFX_AL_AlOutTex; }
    pass AmbientDirtV1  { VertexShader = PostProcessVS; PixelShader = EFX_AL_AlVGB; RenderTarget = EFX_AL_AlInTex; }
    pass AmbientDirtH2  { VertexShader = PostProcessVS; PixelShader = EFX_AL_AlHGB; RenderTarget = EFX_AL_AlOutTex; }
    pass AmbientDirtV2  { VertexShader = PostProcessVS; PixelShader = EFX_AL_AlVGB; RenderTarget = EFX_AL_AlInTex; }
    pass AmbientDirtH3  { VertexShader = PostProcessVS; PixelShader = EFX_AL_AlHGB; RenderTarget = EFX_AL_AlOutTex; }
    pass AmbientDirtV3  { VertexShader = PostProcessVS; PixelShader = EFX_AL_AlVGB; RenderTarget = EFX_AL_AlInTex; }
    pass AmbientDirtH4  { VertexShader = PostProcessVS; PixelShader = EFX_AL_AlHGB; RenderTarget = EFX_AL_AlOutTex; }
    pass AmbientDirtV4  { VertexShader = PostProcessVS; PixelShader = EFX_AL_AlVGB; RenderTarget = EFX_AL_AlInTex; }
    pass AmbientDirtH5  { VertexShader = PostProcessVS; PixelShader = EFX_AL_AlHGB; RenderTarget = EFX_AL_AlOutTex; }
    pass AmbientDirtV5  { VertexShader = PostProcessVS; PixelShader = EFX_AL_AlVGB; RenderTarget = EFX_AL_AlInTex; }
    pass AmbientDirtH6  { VertexShader = PostProcessVS; PixelShader = EFX_AL_AlHGB; RenderTarget = EFX_AL_AlOutTex; }
    pass AmbientDirtV6  { VertexShader = PostProcessVS; PixelShader = EFX_AL_AlVGB; RenderTarget = EFX_AL_AlInTex; }
    pass AmbientDirtH7  { VertexShader = PostProcessVS; PixelShader = EFX_AL_AlHGB; RenderTarget = EFX_AL_AlOutTex; }
    pass AmbientDirtV7  { VertexShader = PostProcessVS; PixelShader = EFX_AL_AlVGB; RenderTarget = EFX_AL_AlInTex; }
    pass AmbientDirtH8  { VertexShader = PostProcessVS; PixelShader = EFX_AL_AlHGB; RenderTarget = EFX_AL_AlOutTex; }
    pass AmbientDirtV8  { VertexShader = PostProcessVS; PixelShader = EFX_AL_AlVGB; RenderTarget = EFX_AL_AlInTex; }
    pass AmbientDirtH9  { VertexShader = PostProcessVS; PixelShader = EFX_AL_AlHGB; RenderTarget = EFX_AL_AlOutTex; }
    pass AmbientDirtV9  { VertexShader = PostProcessVS; PixelShader = EFX_AL_AlVGB; RenderTarget = EFX_AL_AlInTex; }
    pass AmbientDirtH10 { VertexShader = PostProcessVS; PixelShader = EFX_AL_AlHGB; RenderTarget = EFX_AL_AlOutTex; }
    pass AmbientDirtV10 { VertexShader = PostProcessVS; PixelShader = EFX_AL_AlVGB; RenderTarget = EFX_AL_AlInTex; }
    pass AmbientDirtH11 { VertexShader = PostProcessVS; PixelShader = EFX_AL_AlHGB; RenderTarget = EFX_AL_AlOutTex; }
    pass AmbientDirtV11 { VertexShader = PostProcessVS; PixelShader = EFX_AL_AlVGB; RenderTarget = EFX_AL_AlInTex; }
    pass AmbientDirtH12 { VertexShader = PostProcessVS; PixelShader = EFX_AL_AlHGB; RenderTarget = EFX_AL_AlOutTex; }
    pass AmbientDirtV12 { VertexShader = PostProcessVS; PixelShader = EFX_AL_AlVGB; RenderTarget = EFX_AL_AlInTex; }

    // The flare chain (half resolution).
    pass FlarePass0  { VertexShader = PostProcessVS; PixelShader = EFX_AL_FlarePS;    RenderTarget = EFX_AL_FlareTex1; }
    pass FlareBlurV  { VertexShader = PostProcessVS; PixelShader = EFX_AL_FlareBlurV; RenderTarget = EFX_AL_FlareTex2; }
    pass FlareBlurH  { VertexShader = PostProcessVS; PixelShader = EFX_AL_FlareBlurH; RenderTarget = EFX_AL_FlareTex1; }

    // The light-shaft pivot tracker (the tracking-reference methodology): the 16x16
    // coarse luminance reduction -> the 1x1 merge-tolerant delay-smoothed
    // pivot -> the history copy. The Flare Sprite subgroup's Shaft
    // Intensity/Scale/Curve consume the tracked pivot in the composite.
    pass ShaftCoarse     { VertexShader = PostProcessVS; PixelShader = EFX_AL_ShaftCoarsePS;    RenderTarget = EFX_AL_ShaftCoarseTex; }
    pass ShaftTrack      { VertexShader = PostProcessVS; PixelShader = EFX_AL_ShaftTrackPS;     RenderTarget = EFX_AL_ShaftPivotTex; }
    pass ShaftSavePivot  { VertexShader = PostProcessVS; PixelShader = EFX_AL_ShaftSavePivotPS; RenderTarget = EFX_AL_ShaftPivotHistTex; }

    // MotionFocus-inspired temporal luma detector for the adaptive vignette.
    // The history pass runs every frame (even when the animation is disabled)
    // so re-enabling motion response never compares against stale imagery.
    pass VignetteMotionResponse { VertexShader = PostProcessVS; PixelShader = EFX_AL_MotionResponsePS; RenderTarget = EFX_AL_MotionMetricTex; }
    pass VignetteMotionHistory  { VertexShader = PostProcessVS; PixelShader = EFX_AL_MotionHistoryPS;  RenderTarget = EFX_AL_MotionPreviousTex; }

    // The composite.
    pass AdaptiveLens { VertexShader = PostProcessVS; PixelShader = EFX_AL_Pixel; }
}
