/*===============================================================================

 _____     _          _             _______  __
| ____|___| |__   ___| | ___  _ __ |  ___\ \/ /
|  _| / __| '_ \ / _ \| '_ \| |_   \  /
| |__| (__| | | |  __/ | (_) | | | | _|  /  \
|_____\___|_| |_|\___|_|___|_| |_|_|   /_/\_\\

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

EchelonFX | Diffusion

Creates film-style highlight diffusion from existing scene luminance, with an
optional independent halation stage.

===============================================================================*/


#include "../Core/EchelonFX_Kernel.fxh"
#include "../Core/EchelonFX_QualityScaling.fxh"
#include "../Core/EchelonFX_FilmGrain.fxh"
#include "../Core/EchelonFX_GatherKernels.fxh"


// Dedicated diffusion-source buffer: the stage's OWN bright pass (the stage
// is separated from the Bloom effect and consumes no bloom buffer).
texture EFX_Diffusion_SourceTex < pooled = true; > { Width = (BUFFER_WIDTH + 1) / 2; Height = (BUFFER_HEIGHT + 1) / 2; Format = RGBA16F; };
sampler EFX_Diffusion_SourceSampler { Texture = EFX_Diffusion_SourceTex; MinFilter = Linear; MagFilter = Linear; AddressU = Clamp; AddressV = Clamp; };

// Per-effect runtime source uniforms (the suite-wide frame-sources contract:
// each effect declares its own hidden source uniforms - ReShade merges nothing;
// bufready_depth is silently dropped on ReShade 5.0+, so EFX_Diffusion_DepthAvailable is
// only the 4.x framework-off fallback - the live depth-presence verdict comes
// from the framework control texture).
uniform float EFX_Diffusion_Timer < source = "timer"; hidden = true; >;
uniform int   EFX_Diffusion_FrameCount < source = "framecount"; hidden = true; >;
uniform bool  EFX_Diffusion_DepthAvailable < source = "bufready_depth"; hidden = true; >;
// ---------------------------------------------------------------------------
// "Diffusion" group - the effect's primary group. Implementation first,
// Quality second (with the trailing Global entry resolving through the
// shared framework quality level), then the unified diffusion control
// contract. Every dial below is consumed by every implementation so the
// four film-emulsion kernels share one tuning surface.
// ---------------------------------------------------------------------------
uniform int EFX_Diffusion_Implementation < ui_category = "Diffusion"; ui_label = "Implementation"; ui_type = "combo"; ui_items = "Pro-Mist / Soft FX\0Black Pro-Mist\0Vintage Film Halation\0Optical Printing Glow\0"; ui_tooltip = "******************************************************************************\n*                                                                            *\n*                           EchelonFX | Diffusion                            *\n*                                                                            *\n******************************************************************************\n\n* Description:                                                               *\n* Creates film-style highlight diffusion from existing scene luminance, with *\n* an optional independent halation stage.                                    *\n\n* Implementations:                                                           *\n* 1. Pro-Mist / Soft FX: : a bidirectional gather with a highlight-keyed     *\n* soft bloom - the scene's luminance mass is gathered wide and re-keyed      *\n* through the…                                                               *\n* 2. Black Pro-Mist: : gentle halation with controlled flare around          *\n* highlights while darker shadows are preserved - a contrast-reducing        *\n* photographic…                                                              *\n* 3. Vintage Film Halation: : the silver-halide emulsion's spectral          *\n* red-channel backscatter - bright highlights create a warm red glow that    *\n* spreads through…                                                           *\n* 4. Optical Printing Glow: : the analog optical printer's lens bloom - a    *\n* multi-stop soft glow that builds from repeated optical passes, creating a  *\n* creamy…                                                                    *\n******************************************************************************";  ui_category_closed = 1;> = 0;
uniform int EFX_Diffusion_Quality < ui_category = "Diffusion"; ui_label = "Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip = "Sampling fidelity of the gathers: the diffusion and halation gather\nrings (4/8/12/16 taps) grow with each tier, and the gather spacing\nscales 0.75x/1.0x/1.25x/1.5x with the same tiers (the shared radius\nscale). Global follows the shared quality level of the 'EchelonFX |\nFramework' effect. Artistic settings are never modified."; > = 1;
uniform float EFX_Diffusion_Strength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Diffusion"; ui_label = "Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Master mix of the whole effect: 0 leaves the image untouched, 1\napplies the full diffusion and halation contribution. The 0..1 range\nat a 0.05 step gives precise control over the master mix, useful for\ncounteracting Bloom over-brightening when layering with 'EchelonFX |\nBloom'."; > = 1.0;
uniform float EFX_Diffusion_Intensity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Diffusion"; ui_label = "Intensity"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "Gain of the combined diffusion and halation veil layer before the\nStrength mix. The 0..1 range matches the bounded screen composite: the\nveil lifts the scene by at most its own value scaled by (1 - base), so\neven the full 1.0 cannot clip or over-brighten."; > = 0.3;
uniform float EFX_Diffusion_Amount < __UNIFORM_SLIDER_FLOAT1 ui_category = "Diffusion"; ui_label = "Diffusion Amount"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.01; ui_tooltip = "Amount of the wide diffusion glow gathered from the stage's own\nscene-light source. 0 disables the wide gather entirely; the widened\n0..2 range at a fine 0.01 step gives precise control over the\nwide-layer weight against the decoupled halation sub-stage below\n(Enable Halation)."; > = 0.25;
uniform float EFX_Diffusion_Scale < __UNIFORM_SLIDER_FLOAT1 ui_category = "Diffusion"; ui_label = "Diffusion Scale"; ui_min = 1.0; ui_max = 8.0; ui_step = 0.25; ui_tooltip = "Position of the diffusion in the scale hierarchy, in multiples of the\nstage's own tight-scale spacing: 1 sits at the tight scale, 8 is an\nenormous soft wash. Independent of the Bloom Radius. Optical Printing\nGlow blends two gathers (one at Scale x 0.5 for the soft wash, one at\nthe full Scale for the tight core) so this dial drives both radii\ncoherently."; > = 3.0;

uniform float EFX_Diffusion_Radius < __UNIFORM_SLIDER_FLOAT1 ui_category = "Diffusion"; ui_label = "Diffusion Radius"; ui_min = 0.1; ui_max = 4.0; ui_step = 0.01; ui_tooltip = "Fine trim on the diffusion gather radius on top of the Diffusion\nscale. The widened 0.1..4 range at a fine 0.01 step gives precise\nradius control from very tight cores to very wide washes."; > = 1.0;

uniform int EFX_Diffusion_SourceHeader < ui_type = "radio"; ui_category = "Diffusion"; ui_label = " "; ui_text = "\nDiffusion : Source & Thresholding"; ui_tooltip = "Section label, not a functional control. The settings below select\nsource highlights and shadows that contribute to diffusion."; > = 0;

uniform float EFX_Diffusion_Threshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Diffusion"; ui_label = "Diffusion Threshold"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.005; ui_tooltip = "Post-gather luminance shaping of the wide veil. Every implementation\nconsumes this dial: Pro-Mist / Soft FX and Black Pro-Mist key the\ngathered veil through a smooth window centered on this threshold (the\nhighlight-keyed soft bloom); Vintage Film Halation gates the spectral\nbackscatter through the same window; Optical Printing Glow shapes each\noptical-printer pass's luminance through it. The slider maps to the\nveil's gamma: values below ~0.33 lift the veil's mids (the soft\nphotographic wash), ~0.33 is the neutral point (gamma 1 - the veil\ntracks the scene's own luminance), and higher values gate the veil\ntoward the scene's luminance mass so only large bright areas produce a\ncinematic glare."; > = 0.30;
uniform float EFX_Diffusion_Knee < __UNIFORM_SLIDER_FLOAT1 ui_category = "Diffusion"; ui_label = "Diffusion Knee"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Softness of the post-gather bright-mass ramp. Consumed by the halation\nsub-stage (all implementations, when Enable Halation is on) and by\nevery implementation's highlight-keyed shaping (Pro-Mist / Soft FX and\nBlack Pro-Mist use it on the highlight-keyed bloom ramp; Vintage Film\nHalation uses it on the spectral backscatter ramp; Optical Printing\nGlow uses it on each optical pass's luminance shaping). 0 is the\nhardest ramp; 0.5 (the default) is the balanced film ramp; 1 ramps the\nveil in across the whole luminance range."; > = 0.5;
uniform float EFX_Diffusion_ShadowVeil < __UNIFORM_SLIDER_FLOAT1 ui_category = "Diffusion"; ui_label = "Shadow Veil"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Balance between the keyed highlight bloom and the shadow wash of every\nimplementation's keyed blend: the (1 - key) residual term returns part\nof the gathered veil's shadow detail alongside the highlight bloom\n(the Soft-FX contract - the shadow detail the wide gather lifted is\npreserved rather than discarded). 0.5 (the default) is the calibrated\nbalance; lower values tighten the effect onto the keyed highlights\n(deeper, more contrasty shadows); higher values lift more of the\ngathered veil into the shadows (a milkier, flatter wash). Consumed by\nall four implementations through the same keyed-blend form."; > = 0.5;


uniform int EFX_Diffusion_SpatialColorHeader < ui_type = "radio"; ui_category = "Diffusion"; ui_label = " "; ui_text = "\nDiffusion : Spatial & Color Refinement"; ui_tooltip = "Section label, not a functional control. The settings below shape\nspatial falloff, color response and edge preservation."; > = 0;

uniform float EFX_Diffusion_Falloff < __UNIFORM_SLIDER_FLOAT1 ui_category = "Diffusion"; ui_label = "Diffusion Falloff"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.05; ui_tooltip = "Shape of the diffusion kernel falloff: values below 1 fatten the tails\ninto a long optical scatter (Pro-Mist and Optical Printing Glow lean\ninto this for the creamy long-tail look), values above 1 tighten the\nglow toward the center (Black Pro-Mist's tighter controlled flare)."; > = 1.0;
uniform float EFX_Diffusion_Desaturation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Diffusion"; ui_label = "Diffusion Desaturation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "How far the wide diffusion layer is pulled toward monochrome - the\nclassic photographic diffusion look keeps the wide glow colorless.\nPro-Mist / Soft FX and Optical Printing Glow apply the full\ndesaturation ramp; Black Pro-Mist desaturates the veil slightly more\naggressively (the contrast-reduction look is naturally soft and\nmonochrome-leaning); Vintage Film Halation is tinted (so this dial\nshapes the un-tinted residual, the warm backscatter dominates)."; > = 0.75;
uniform float EFX_Diffusion_EdgeProtection < __UNIFORM_SLIDER_FLOAT1 ui_category = "Diffusion"; ui_label = "Edge Protection"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Edge-aware tap rejection in the diffusion and halation gathers: taps\nare weighted down when their color differs from the center (the glow\nstops bleeding across bright/dark edges). Every implementation\nconsumes this dial through the shared EFX_RingGather helper."; > = 0.3;
uniform int EFX_Diffusion_HalationHeader < ui_type = "radio"; ui_category = "Diffusion"; ui_label = " "; ui_text = "\nDiffusion : Halation"; ui_tooltip = "Section label, not a functional control: the settings below control\nthe halation (the warm spectral backscatter of bright light through\nthe film/lens base), decoupled from the Diffusion implementation.\nHalation runs independently of the wide-glow gather and can be enabled\nwith any implementation. This header is inert and has no effect on the\nimage."; > = 0;
uniform bool EFX_Diffusion_UseHalation < ui_category = "Diffusion"; ui_label = "Enable Halation"; ui_tooltip = "Toggle the halation sub-stage independently of the Diffusion\nimplementation. When enabled, the warm spectral backscatter gather\nruns alongside the wide diffusion glow; when disabled, halation is\nskipped entirely (the Halation Strength, Radius and Spectral settings\nbelow have no effect; Halation Tint still colors the Vintage Film\nHalation implementation). Default off."; > = false;
uniform float EFX_Diffusion_HalationStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Diffusion"; ui_label = "Halation Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Amount of the film-halation glow: a threshold-independent, tinted\nlow-frequency scatter around bright areas (physically the red-channel\nscatter of film stock; the gather sources the same plain scene frame\nthe wide diffusion uses - 'threshold-independent' means no bright-pass\ngates what scatters, the luminance mass shaping is the Diffusion\nKnee's post-gather ramp below). Pair it with the Spectral Halation\ndial below for wavelength-scaled halo widths. Inert while 'Enable\nHalation' above is off; 0 disables it."; > = 0.0;
uniform float EFX_Diffusion_HalationRadius < __UNIFORM_SLIDER_FLOAT1 ui_category = "Diffusion"; ui_label = "Halation Radius"; ui_min = 0.25; ui_max = 3.0; ui_step = 0.05; ui_tooltip = "Radius of the halation gather in multiples of the diffusion stage's\nown tight-scale spacing (independent of the Bloom Radius). With the\nSpectral Halation dial above 0 this is the red channel's radius - the\ngreen and blue channels scatter tighter from there (see that dial)."; > = 1.0;
uniform float EFX_Diffusion_HalationSpectral < __UNIFORM_SLIDER_FLOAT1 ui_category = "Diffusion"; ui_label = "Spectral Halation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Wavelength-scaled scatter width of the halation (the film-stock\nphysics: longer wavelengths penetrate the emulsion base deeper and\nbackscatter wider, so the red halo is the widest and the blue the\ntightest - the flat single-radius gather is a simplification of that\nbehavior). 0 keeps the single-radius gather (one gather); higher\nvalues run three channel-separated gathers at wavelength-scaled radii\n(red 1.0x, green ~0.78x, blue ~0.6x the Halation Radius, interpolated\nby this dial), so the halo's width tracks its color the way film\nhalation does. Costs two extra gathers while above 0 and the halation\nis enabled; neutral for the wide diffusion layer."; > = 0.0;
uniform float3 EFX_Diffusion_HalationTint < ui_category = "Diffusion"; ui_label = "Halation Tint"; ui_type = "color"; ui_tooltip = "Color of the halation scatter. The warm red-orange default reproduces\nthe film-stock red-halation look; cool tints give a sci-fi bloom feel.\nAlso keys the Vintage Film Halation implementation, which keeps at\nleast the default warm magnitude in every channel."; > = float3(1.0, 0.55, 0.35);

// ---------------------------------------------------------------------------
// Shared framework systems. Order: Blending -> Film Grain -> Depth Buffer ->
// Debanding & Dithering -> Debug. Each group resolves through the
// centralized EchelonFX kernel contract with its own Override toggle
// first; disabling an override inherits the framework globals, enabling it
// uses the local values (stored local values are never destroyed by

// The framework's full-screen CA covers the whole backbuffer, so a
// per-effect fringe would double-apply; the composite's fringeDelta argument
// is always zero now.
// ---------------------------------------------------------------------------
uniform bool EFX_Diffusion_OverrideBlend < ui_category = "Blending"; ui_category_toggle = 1; ui_label = "Override Blending Mode"; ui_tooltip = "When enabled, uses its own Blend Mode and Opacity. Blending is\nimplicitly active for this effect regardless of the framework's\nBlending settings. The blend region is scoped to the diffusion\npresence under the artistic blend modes (the suite-wide composite\nrule), so the per-effect blend only re-touches the parts of the frame\nwhere diffusion is actually contributing.";  ui_category_closed = 1;> = false;
uniform int EFX_Diffusion_Blend < ui_category = "Blending"; ui_label = "Blend Mode"; ui_type = "combo"; ui_items = "Normal\0Add\0Screen\0Multiply\0Overlay\0Soft Light\0Hard Light\0Difference\0Lighten\0Darken\0Color Dodge\0Color Burn\0Exclusion\0Hue\0Saturation\0Color\0Luminosity\0Linear Burn\0Linear Dodge\0Vivid Light\0Linear Light\0Pin Light\0Hard Mix\0"; ui_tooltip = "Composite method for the diffusion layer (the combined diffusion and\nhalation contribution): Normal composites the layer through the\neffect's own regional composition; Add through Darken are the classic\nper-channel blends; Color Dodge through Hard Mix extend the set with\nthe Photoshop-style separable equations and the W3C non-separable\nHue/Saturation/Color/Luminosity modes."; > = 0;
uniform float EFX_Diffusion_Opacity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Blending"; ui_label = "Opacity"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Final mix between the game image and the composited diffusion result."; > = 1.0;

uniform bool EFX_Diffusion_OverrideGrain <
    ui_category = "Film Grain";
    ui_category_toggle = 1;
    ui_label = "Override Film Grain";
    ui_tooltip = "When enabled, this effect applies its own film grain (the settings\nbelow) restricted to the areas or regions where this effect is active,\nlayered on top of the framework's global full-screen grain pass. When\ndisabled, no local grain is applied here and the frame inherits the\nframework's global Film Grain settings.";
 ui_category_closed = 1;> = false;
uniform int EFX_Diffusion_Grain <
    ui_category = "Film Grain";
    ui_label = "Implementation";
    ui_type = "combo";
    ui_items = "None\0Emulsion\0Digital Sensor\0Energy Conservative\0Rotated Perlin\0Gaussian Multiplicative\0Density Perlin\0Quantized Halide\0Simplex Gradient\0Correlated Grain\0";
    ui_tooltip = "LOCAL grain synthesis method, only active when Override Film Grain is\nenabled - the same shared EFX_Grain_Apply family the framework's Film\nGrain Implementation routes to (Emulsion value-noise cells, Digital\nSensor gaussians, Energy Conservative white noise, Rotated Perlin\nfields, Gaussian Multiplicative gain, Density Perlin, Quantized\nHalide, Simplex Gradient).";
> = 0;
uniform float EFX_Diffusion_GrainAmount < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Film Grain Amount"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "LOCAL override of the framework's Film Grain Amount - only active when\nOverride Film Grain is enabled. Strength of the grain (0 bypasses\nbefore any noise evaluation)."; > = 0.0;
uniform float EFX_Diffusion_GrainSize < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Film Grain Size"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.05; ui_tooltip = "LOCAL override of the framework's Film Grain Size - only active when\nOverride Film Grain is enabled. Grain cell size in pixels."; > = 1.0;
uniform float EFX_Diffusion_GrainAnchor < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Anchor"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "LOCAL override of the framework's Grain Anchor - only active when\nOverride Film Grain is enabled. The luminance the grain response is\ncentered on."; > = 0.18;
uniform float EFX_Diffusion_GrainShadowReach < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Shadow Reach"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "LOCAL override of the framework's Grain Shadow Reach - only active\nwhen Override Film Grain is enabled. How far below the anchor the\ngrain response fades out."; > = 0.18;
uniform float EFX_Diffusion_GrainHighlightReach < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Highlight Reach"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "LOCAL override of the framework's Grain Highlight Reach - only active\nwhen Override Film Grain is enabled. How far above the anchor the\ngrain response fades out."; > = 0.5;
uniform float EFX_Diffusion_GrainDecorrelation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Color Decorrelation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "LOCAL override of the framework's Grain Color Decorrelation - only\nactive when Override Film Grain is enabled. Mix between monochrome\ngrain and independent per-channel dye-layer grain."; > = 0.0;


uniform bool  EFX_Diffusion_OverrideDepth < ui_category = "Depth Buffer"; ui_category_toggle = 1; ui_label = "Override Depth Buffer"; ui_tooltip = "When enabled, uses its own Depth Buffer settings, scoped by the effect\npresence factor. Depth is implicitly active for this effect. When\ndisabled, the global full-screen settings from EchelonFX_Framework.fx\napply.";  ui_category_closed = 1;> = false;
uniform int   EFX_Diffusion_DepthLayer < ui_category = "Depth Buffer"; ui_label = "Depth Range"; ui_type = "combo"; ui_items = "Full Screen\0Foreground\0Midground\0Background\0Midground + Background\0Custom Range\0"; ui_tooltip = "Limits where the effect renders, in ReShade normalized linearized\ndepth."; > = 0;
uniform float EFX_Diffusion_DepthNear < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Near Depth Layer"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip = "Near culling point for the Custom Range preset."; > = 0.0;
uniform float EFX_Diffusion_DepthFar < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Far Depth Layer"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip = "Far culling point for the Custom Range preset."; > = 1.0;
uniform float EFX_Diffusion_DepthCull < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Culling Softness"; ui_min = 0.0; ui_max = 0.25; ui_step = 0.005; ui_tooltip = "Width of the smooth transition at both culling points."; > = 0.02;
// ---------------------------------------------------------------------------
// Debanding & Dithering group - the per-effect counterpart of the
// framework globals, applied to this effect's composite output through the
// shared kernel stage (Override toggle first; inherits the framework globals
// while OFF; stored values survive switching in either direction). When the
// Override is ON, the processed output is blended only within the diffusion
// contribution region (diffusion presence multiplied by the selected depth gate).
// ---------------------------------------------------------------------------
uniform bool EFX_Diffusion_OverrideDD < ui_category = "Debanding & Dithering"; ui_category_toggle = 1; ui_label = "Override Debanding & Dithering"; ui_tooltip = "When enabled, uses its own Debanding & Dithering settings, restricted\nto the areas or regions where the effect is active the processed\noutput is masked to the diffusion-presence and depth contribution\nregion. DD is implicitly active for this effect (the local modes apply\neven if the framework's modes are Off). With the effect fully neutral\n(Strength and Intensity at 0) the effect's composite output is the\npass-through frame itself, so the local systems apply across it while\nthe override is enabled. When disabled, the global full-screen\nsettings from EchelonFX_Framework.fx apply.";  ui_category_closed = 1;> = false;
uniform int EFX_Diffusion_DebandMode < ui_category = "Debanding & Dithering"; ui_label = "Debanding System"; ui_type = "combo"; ui_items = "Off\0Standard\0Advanced\0"; ui_tooltip = "Per-effect counterpart of the framework's 'Debanding system' selector,\napplied to this effect's composite output only while 'Override\nDebanding & Dithering' is enabled. Off costs nothing; Standard runs\none neighborhood pass at the resolved sampling quality; Advanced runs\ntwo passes, the second at a doubled radius, for wider banding steps.\nThe acceptance threshold is bit-depth aware, edges and detail above\nthe threshold are preserved, and the stage is skipped entirely while\nboth systems are Off."; > = 0;
uniform float EFX_Diffusion_DebandStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Debanding Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Per-effect counterpart of the framework's 'Debanding strength' slider:\nhow far threshold-accepted neighborhood evidence may pull this\neffect's output toward the local average. Applies only while 'Override\nDebanding & Dithering' is enabled."; > = 0.75;
uniform float EFX_Diffusion_DebandThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Banding Detection Threshold"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.05; ui_tooltip = "Per-effect counterpart of the framework's 'Banding detection\nthreshold' slider, in LSB units of the resolved output bit depth:\nsamples within this distance count as banding evidence, anything\nbeyond is preserved as detail. Applies only while 'Override Debanding\n& Dithering' is enabled."; > = 1.0;
uniform int EFX_Diffusion_DebandSampling < ui_category = "Debanding & Dithering"; ui_label = "Sampling Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip = "Per-effect counterpart of the framework's 'Sampling quality' selector:\nPerformance and Balanced sample 4 taps in one iteration, Quality and\nUltra run two iterations (8 taps) with Ultra fading acceptance\nsmoothly. Global follows the shared quality level of the 'EchelonFX |\nFramework' effect. Applies only while 'Override Debanding & Dithering'\nis enabled."; > = 4;
uniform int EFX_Diffusion_DitherMode < ui_category = "Debanding & Dithering"; ui_label = "Dithering System"; ui_type = "combo"; ui_items = "Off\0Ordered\0Blue Noise\0"; ui_tooltip = "Per-effect counterpart of the framework's 'Dithering system' selector,\napplied to this effect's composite output after debanding: Off,\nOrdered (deterministic 8x8 Bayer) or Blue Noise (the framework-shared\noriginal high-pass-ranked dither tile, point-sampled and tiled). Both\nare temporally stable and bounded to half an LSB of the resolved\noutput bit depth. Applies only while 'Override Debanding & Dithering'\nis enabled."; > = 0;
uniform float EFX_Diffusion_DitherStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Dithering Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Per-effect counterpart of the framework's 'Dithering strength' slider:\n1.0 is the classic full-scale dither (+/- 0.5 LSB of the resolved\noutput bit depth). Applies only while 'Override Debanding & Dithering'\nis enabled."; > = 1.0;
uniform int EFX_Diffusion_OutputBitDepth < ui_category = "Debanding & Dithering"; ui_label = "Output Bit Depth"; ui_type = "combo"; ui_items = "Auto\06-bit\08-bit\010-bit\016-bit\0"; ui_tooltip = "Per-effect counterpart of the framework's 'Output bit depth' selector:\nAuto resolves through ReShade's runtime color-space macros (reported\nback-buffer depth, 10 bits on the HDR10 encodings, half an FP16\nmantissa step on scRGB); the manual entries override the detection.\nApplies only while 'Override Debanding & Dithering' is enabled."; > = 0;

uniform int EFX_Diffusion_Debug < ui_category = "Debug"; ui_label = "Debug View"; ui_type = "combo"; ui_items = "Normal\0Split Screen A/B\0Raw Effect\0Absolute Difference\0Signed Contribution\0Depth Buffer\0Diffusion Buffer\0Halation Contribution\0Implementation Identifier\0Banding Detection\0Debanding Contribution\0Dithering Signal\0"; ui_tooltip = "Diagnostic views; 0-5 are the shared EchelonFX debug views (Normal,\nSplit Screen A/B against the framework-captured pristine frame, Raw\nEffect, Absolute Difference, Signed Contribution and the Depth Buffer\nlayer view - views 3 and 4 fold in the blending and depth-range\ncontributions). 6 shows the raw diffusion gather (x4, before the\nAmount dial) and 7 the raw tinted halation gather (x4, before the\nStrength dial), so both gathers stay tunable at any dial setting. 8\nidentifies the active implementation by a color bar at the bottom of\nthe screen (Pro-Mist / Soft FX = pure white, Black Pro-Mist = warm\namber, Vintage Film Halation = warm red, Optical Printing Glow =\ncream). Views 9-11 show the shared Debanding & Dithering diagnostics:\n9 Banding Detection (green acceptance evidence of the debanding\nneighborhood over a dimmed image), 10 Debanding Contribution (signed\nprocessed-minus-composite x4) and 11 Dithering Signal (the bounded\ndither offset x8 at the resolved bit depth and strength). Debug views\nnever modify settings or the non-debug rendering path.";  ui_category_closed = 1;> = 0;

// ---------------------------------------------------------------------------
// Shared helpers. The gathers resolve through the folded Common-core
// tap/ring helpers bound to this effect's Edge Protection so the tiers can
// never drift apart from the Bloom effect's kernels.
// ---------------------------------------------------------------------------
// The stage's own base spacing: one tight-scale unit is the separable
// chain's base spacing at the neutral Radius 1, scaled by the quality ladder
// only - deliberately NOT tied to any Bloom-effect control.
float2 EFX_Diffusion_Spacing(float mul, int quality)
{
    return ReShade::PixelSize * (2.0 * EFX_QualityScale(quality) * mul);
}

// Multi-ring gather wrapper: the folded Common-core ring gather bound to
// this effect's Edge Protection. Falloff reshapes the ring weights
// (pow < 1 fattens the tails, > 1 tightens the core). The gathers never tap
// individually, so the effect routes exclusively through the ring helper
// (no per-tap depth rejection - the shared composite Depth Buffer group
// handles the regional gate).
float3 EFX_Diffusion_RingGather(sampler2D src, float2 uv, float2 stepPx, int quality, float falloff,
                                bool depthEdge, float centerDepth, float3 centerColor)
{
    return EFX_RingGather(src, uv, stepPx, quality, falloff, EFX_Diffusion_EdgeProtection,
                          depthEdge, centerDepth, centerColor);
}

// One framework depth-state resolution shared by every pass that needs it
// (the composite gate) - the shared resolver is called exactly once
// textually and the result fans out.
EFX_DepthState EFX_Diffusion_EffectDepthState(bool frameworkActive, float4 texel0, float4 texel1)
{
    return EFX_Kernel_DepthState(EFX_Diffusion_OverrideDepth, EFX_Diffusion_DepthLayer, EFX_Diffusion_DepthNear, EFX_Diffusion_DepthFar, EFX_Diffusion_DepthCull, EFX_Diffusion_DepthAvailable, frameworkActive, texel0, texel1);
}

// Master contribution gate shared by every pass: when the master Strength or
// Intensity slider zeroes the whole contribution, the passes short-circuit
// unless a buffer diagnostic view (6-8) is active.
bool EFX_Diffusion_MasterActive()
{
    return EFX_Diffusion_Strength > 0.0 && EFX_Diffusion_Intensity > 0.0;
}

// ---------------------------------------------------------------------------
// Highlight-keyed shaping window shared by every implementation. The
// Diffusion Threshold selects the luminance mass center, the Diffusion Knee
// widens the soft transition around it. The output is a per-pixel weight in
// [0,1] that gates how much of the gathered veil is treated as the
// highlight-keyed soft bloom. The threshold-free convention (threshold 0
// keys everything: every nonzero luma is a highlight) is preserved by the
// branch at threshold == 0 - identical to the shared EFX_BrightPass curve's
// documented behavior.
// ---------------------------------------------------------------------------
float EFX_Diffusion_HighlightKey(float luma)
{
    float t = max(EFX_Diffusion_Threshold, 0.0);
    if (t <= 0.0) return 1.0;
    float knee = max(EFX_Diffusion_Knee, 0.05);
    // The smoothstep window is centered on the threshold and widened by the
    // knee (the knee maps [0,1] to a half-window in luma space; the full
    // window is 2 * t * knee, clamped so it never inverts at extreme knees).
    float halfWindow = max(t * knee, 0.05);
    return smoothstep(t - halfWindow, t + halfWindow, luma);
}

// Post-gather gamma shaping shared by every implementation. The Diffusion
// Threshold slider maps to the veil's gamma - low values lift the veil's
// mids (the soft photographic wash), ~0.33 is the neutral point, and higher
// values gate the veil toward the scene's luminance mass.
float3 EFX_Diffusion_VeilGamma(float3 veil)
{
    float veilGamma = lerp(0.6, 3.0, saturate(EFX_Diffusion_Threshold / 2.0));
    return pow(saturate(veil), veilGamma);
}

// ---------------------------------------------------------------------------
// The diffusion source: the PLAIN scene frame (the diffusion reference
// lineage). The diffusion veil is gathered from the ENTIRE graded frame
// (no threshold, no expansion - a dark scene region contributes its own
// soft veil), luminance shaping happens AFTER the gather as a per-layer
// gamma (the Diffusion Threshold slider below), and the composite is a
// bounded screen blend, never an addition. With the plain source the wide
// gather is energy-preserving (a normalized average can only spread scene
// luminance, never amplify it).
// ---------------------------------------------------------------------------
float3 EFX_Diffusion_SourceTap(float3 c)
{

    // unconditionally, so the multiply was the identity - removed.)
    return max(c, 0.0);
}

// ---------------------------------------------------------------------------
// Pass 0: diffusion source. Writes the stage's OWN half-resolution
// scene-light buffer - the stage consumes no bloom buffer and no bloom
// highlight control, so it renders identically with every bloom
// implementation, including when Bloom is bypassed via Strength=0. Runs
// only while a consumer exists: the master contribution non-zero (with
// Strength or Intensity at zero the composite short-circuits and nothing
// reads the extracted source), with the buffer diagnostics 6-8 keeping the
// extraction computed so the stage can be tuned before enabling.
// ---------------------------------------------------------------------------
float4 EFX_Diffusion_SourcePS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    float4 EFX_FW0 = EFX_Kernel_Texel(0);
    float4 EFX_FW1 = EFX_Kernel_Texel(1);
    float4 EFX_FW2 = EFX_Kernel_Texel(2);
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_Diffusion_FrameCount);
    const int debugMode = EFX_Kernel_Debug(EFX_Diffusion_Debug, EFX_FWActive, (int)EFX_FW2.a);
    // Master-contribution gate (the same early-out the bloom kernel stages
    // carry): with the master Strength or Intensity at zero the composite
    // short-circuits to the pass-through state and no consumer exists for the
    // extracted source, so the extraction is skipped unless a buffer
    // diagnostic (6-8) keeps the stage computed for tuning.
    if (!EFX_Diffusion_MasterActive() && !(debugMode >= 6 && debugMode <= 8))
        return float4(0.0, 0.0, 0.0, 1.0);
    // The plain scene frame is the diffusion source, ungated (the shared
    // composite Depth Buffer group handles the regional gate).
    return float4(EFX_Diffusion_SourceTap(EFX_SampleColor(uv).rgb), 1.0);
}

// ---------------------------------------------------------------------------
// Pass 1: composite. The wide diffusion gather (one of the four researched-style
// implementations below) plus the tinted halation gather (both computed
// inside the composite pass - no extra gather passes, no double
// processing), one shared blending pass, the shared depth gate (through
// its pre-sampled-depth form: the gate fetches depth once), the shared
// Debanding & Dithering stage and the shared debug compositor. No
// diffusion contribution is ever processed twice.
// ---------------------------------------------------------------------------
float4 EFX_Diffusion_CompositePS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    float4 src = EFX_SampleColor(uv);
    float4 EFX_FW0 = EFX_Kernel_Texel(0);
    float4 EFX_FW1 = EFX_Kernel_Texel(1);
    float4 EFX_FW2 = EFX_Kernel_Texel(2);
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_Diffusion_FrameCount);
    const EFX_DepthState depthState = EFX_Diffusion_EffectDepthState(EFX_FWActive, EFX_FW0, EFX_FW1);
    const int blendMode = EFX_Kernel_PickI(EFX_Diffusion_OverrideBlend, EFX_Diffusion_Blend, EFX_FWActive, (int)EFX_FW2.x, EFX_KERNEL_BLEND_MODE);
    const float opacity = EFX_Kernel_PickF(EFX_Diffusion_OverrideBlend, EFX_Diffusion_Opacity, EFX_FWActive, EFX_FW2.y, EFX_KERNEL_OPACITY);
    const int quality = EFX_Kernel_Quality(EFX_Diffusion_Quality, EFX_FWActive, (int)EFX_FW2.z, EFX_KERNEL_QUALITY);
    int debugMode = EFX_Kernel_Debug(EFX_Diffusion_Debug, EFX_FWActive, (int)EFX_FW2.a);
    // Screenshot guard (the shared EFX_DebugOutput contract applied to this
    // effect's own early-return diagnostic paths): while ReShade captures a
    // screenshot, every diagnostic view (2 and above) collapses to Normal for
    // this frame, so no diagnostic can leak into a screenshot through the
    // effect-specific early returns or the shared DD previews. The fetch runs
    // only while a diagnostic view is selected (the composite path pays
    // nothing); with the framework inactive the guard is inert.
    if (debugMode >= 2 && EFX_FWActive && EFX_Kernel_Texel(9).w > 0.5)
        debugMode = 0;
    // Pooled control-texel fetches: texels 4/5 (the global Debanding &
    // Dithering pair) and texels 10/11 (the global Film Grain pair) are
    // consumed only by their override paths - EFX_Kernel_FilmGrainDelta
    // returns exactly 0.0.xxx while Override Film Grain is off (or an
    // effect-specific diagnostic view is selected) and the DD stage only runs
    // while Override DD is enabled or a shared DD diagnostic view is selected
    // - so their fetches fold into those conditions (bit-identical: the
    // states the skipped fetches would have resolved are never consumed).
    const bool ddNeeded = EFX_Diffusion_OverrideDD || (debugMode >= 9 && debugMode <= 11);
    const bool grainNeeded = EFX_Diffusion_OverrideGrain && debugMode < 6;
    float4 EFX_FW4 = ddNeeded ? EFX_Kernel_Texel(4) : float4(0.0, 0.0, 0.0, 0.0);
    float4 EFX_FW5 = ddNeeded ? EFX_Kernel_Texel(5) : float4(0.0, 0.0, 0.0, 0.0);
    float4 EFX_FW10 = grainNeeded ? EFX_Kernel_Texel(10) : float4(0.0, 0.0, 0.0, 0.0);
    float4 EFX_FW11 = grainNeeded ? EFX_Kernel_Texel(11) : float4(0.0, 0.0, 0.0, 0.0);
    const EFX_GrainState grainState = EFX_Kernel_GrainState(EFX_Diffusion_OverrideGrain, EFX_Diffusion_Grain, EFX_Diffusion_GrainAmount, EFX_Diffusion_GrainSize,
                                                            EFX_Diffusion_GrainAnchor, EFX_Diffusion_GrainShadowReach, EFX_Diffusion_GrainHighlightReach,
                                                            EFX_Diffusion_GrainDecorrelation, EFX_FWActive, EFX_FW10, EFX_FW11);
    const EFX_DebandDitherState ddState = EFX_Kernel_DebandDitherState(EFX_Diffusion_OverrideDD, EFX_Diffusion_DebandMode, EFX_Diffusion_DebandStrength, EFX_Diffusion_DebandThreshold, EFX_Diffusion_DebandSampling, EFX_Diffusion_DitherMode, EFX_Diffusion_DitherStrength, EFX_Diffusion_OutputBitDepth, EFX_FWActive, EFX_FW4, EFX_FW5, (int)EFX_FW2.z);

    // Pass-through fast path: with the master Strength or Intensity at zero
    // the composite output is exactly the untouched source, so the buffer
    // fetches and the gathers are skipped. The buffer diagnostics 6-8 keep
    // their full computation; the shared debug views and the Debanding and
    // Dithering diagnostics stay available through the shared contract.
    // Early-Bypass: present — Strength=0 (or Intensity=0) skips the wide
    // gather, the halation gather, the chain depth fetch and the veil
    // composite math (bit-identical fast path to the source; debug 6-8 keep
    // their full computation through the exemption).
    if (!EFX_Diffusion_MasterActive() && !(debugMode >= 6 && debugMode <= 8))
    {
        float4 finalColor = EFX_CompositeMasked(src, src, blendMode, opacity, 0.0, 0.0.xxx);
        // Strength-0 bypass: with Override Debanding & Dithering enabled the
        // local systems apply across this effect's (pass-through) output; with
        // the override OFF the effect inherits the framework's full-screen
        // DebandDither pass - it has already covered the frame exactly once
        // before any EchelonFX effect runs, so the composite passes through
        // untouched here and only the shared diagnostic views 9-11 keep their
        // on-demand preview (the shared settings are never applied a second time).
        if (EFX_Diffusion_OverrideDD || (debugMode >= 9 && debugMode <= 11))
            finalColor = EFX_Kernel_DebandDitherScoped(finalColor, uv, pos.xy, ddState, debugMode, 9, 1.0);
        return EFX_DebugOutput(src, src, finalColor, debugMode, 0.0.xxx, uv, EFX_FWActive,
                               depthState.layer, depthState.nearBound, depthState.farBound,
                               depthState.cull, depthState.usable);
    }

    // The composite depth gate fetches depth once. No per-tap depth
    // rejection runs in the gathers (the shared composite Depth Buffer group
    // handles the regional gate), so the fetch collapses to the
    // gate-predicate-only form.
    // gateNeedsDepth carries the positive-baseline term: the pre-sampled-
    // depth gate floors its near boundary at the framework baseline, so
    // Full Screen consumes d whenever a baseline is published.
    const bool gateNeedsDepth = depthState.usable && (depthState.layer > 0 || depthState.baseline > 0.0);
    const float chainDepth = gateNeedsDepth ? EFX_SampleDepth(uv) : 0.0;

    float3 diffusion = 0.0.xxx;
    float3 halation = 0.0.xxx;
    float3 diffuseCenter = tex2Dlod(EFX_Diffusion_SourceSampler, float4(EFX_ClampUV(uv), 0.0, 0.0)).rgb;
    // Wide gather: every active implementation gathers through its own
    // shaping below, zero-cost-skipped while the Amount is zero
    // (bit-identically zero contribution) through the plain ring gather
    // (no per-tap depth rejection).
    if (EFX_Diffusion_Amount > 0.0 || debugMode == 6)
    {
        float2 spacing = EFX_Diffusion_Spacing(1.0, quality) * EFX_Diffusion_Scale * EFX_Diffusion_Radius;
        float3 gathered = 0.0.xxx;
        if (EFX_Diffusion_Implementation == 0)
        {
            // Pro-Mist / Soft FX (0): a bidirectional gather with a highlight-
            // keyed soft bloom. The wide gather is the bidirectional pass
            // (the Schneider Digicon / Tiffen Soft-FX family's soft halation
            // around highlights while maintaining shadow detail). The
            // highlight-keyed bloom ramp is the Diffusion Threshold/Knee
            // window: the gathered luminance mass is keyed through
            // EFX_Diffusion_HighlightKey, so highlights bloom while the
            // shadow detail the wide gather lifted is preserved by the
            // (1 - key) residual. The desaturation dial pulls the bloom
            // toward monochrome (the classic Soft-FX look). The falloff dial
            // reshapes the ring weights (< 1 fattens the long optical scatter
            // tails, > 1 tightens the core).
            float3 wide = EFX_Diffusion_RingGather(EFX_Diffusion_SourceSampler, uv, spacing, quality, EFX_Diffusion_Falloff, false, 0.0, diffuseCenter);
            float wideLuma = EFX_Luma(wide);
            float key = EFX_Diffusion_HighlightKey(wideLuma);
            // The bidirectional blend: the keyed bloom lifts the highlights,
            // the (1 - key) residual preserves the shadow detail the wide
            // gather lifted - the Soft-FX contract, balanced by Shadow Veil.
            float3 bloomPart = wide * key;
            float3 shadowPart = wide * (1.0 - key) * EFX_Diffusion_ShadowVeil;
            gathered = bloomPart + shadowPart;
            gathered = lerp(gathered, EFX_Luma(gathered).xxx, saturate(EFX_Diffusion_Desaturation));
            gathered = EFX_Diffusion_VeilGamma(gathered);
        }
        else if (EFX_Diffusion_Implementation == 1)
        {
            // Black Pro-Mist (1): gentle halation with controlled flare around
            // highlights while darker shadows are preserved. The Tiffen Black
            // Pro-Mist reduces contrast and creates a gentle halation with
            // controlled flare - the black dot pattern in the filter absorbs
            // some of the scatter so the shadows stay darker than the
            // standard Pro-Mist. The wide gather is the same bidirectional
            // pass, but the Black Pro-Mist shaping:
            //   - desaturates the veil slightly more aggressively (the
            //     contrast-reduction look is naturally soft and
            //     monochrome-leaning; the desaturation dial is boosted by
            //     1.25x, clamped, so the default 0.75 reads as ~0.94);
            //   - applies a gentle contrast reduction (the shadows are
            //     lifted toward a floor at the threshold/2 mark so the
            //     darkest parts of the veil do not deepen the scene's
            //     shadows);
            //   - uses a tighter falloff bias (> 1 tightens the core - the
            //     controlled flare is more concentrated than the Pro-Mist's
            //     long scatter; the falloff dial is biased by 1.2x).
            float2 bpmSpacing = spacing;
            float bpmFalloff = max(EFX_Diffusion_Falloff * 1.2, 0.25);
            float3 wide = EFX_Diffusion_RingGather(EFX_Diffusion_SourceSampler, uv, bpmSpacing, quality, bpmFalloff, false, 0.0, diffuseCenter);
            float wideLuma = EFX_Luma(wide);
            float key = EFX_Diffusion_HighlightKey(wideLuma);
            // The Black Pro-Mist contract: the bloom lifts the highlights,
            // the shadow detail is preserved AND the darkest parts of the
            // veil are floored at half the threshold (the black-dot
            // absorption) so the scene's shadows are never deepened.
            float shadowFloor = max(EFX_Diffusion_Threshold, 0.05) * 0.5;
            float3 bloomPart = wide * key;
            float3 shadowPart = max(wide, shadowFloor.xxx) * (1.0 - key) * EFX_Diffusion_ShadowVeil;
            gathered = bloomPart + shadowPart;
            float bpmDesat = saturate(EFX_Diffusion_Desaturation * 1.25);
            gathered = lerp(gathered, EFX_Luma(gathered).xxx, bpmDesat);
            gathered = EFX_Diffusion_VeilGamma(gathered);
        }
        else if (EFX_Diffusion_Implementation == 2)
        {
            // Vintage Film Halation (2): the silver-halide emulsion's spectral
            // red-channel backscatter. Bright highlights create a warm red
            // glow that spreads through the film base - the silver-halide
            // emulsion's spectral response: longer wavelengths penetrate the
            // emulsion base deeper and backscatter wider, so the red channel
            // dominates the veil. The wide gather is the bidirectional pass,
            // but the Vintage Film Halation shaping:
            //   - the gather is tinted warm red-orange (the film-stock red-
            //     halation heritage; the same warm tint the decoupled
            //     halation sub-stage uses below);
            //   - the spectral backscatter is keyed through the
            //     Diffusion Threshold/Knee window (the bright-mass ramp is
            //     the post-gather shaping pattern);
            //   - the desaturation dial shapes the un-tinted residual (the
            //     warm backscatter dominates, so the desaturation pulls the
            //     non-tinted part of the veil toward monochrome; the tinted
            //     backscatter keeps its color).
            // The HalationTint (the same dial the decoupled halation sub-
            // stage uses below) supplies the warm red-orange; if Enable
            // Halation is also on, the decoupled sub-stage adds the wider
            // spectral scatter on top. This implementation deliberately
            // floors the tint at the silver-halide warm response (each
            // channel keeps at least the default warm magnitude), so the
            // vintage character always dominates while brighter user tint
            // components still pass through; the decoupled halation
            // sub-stage honors the dial without the floor.
            float3 wide = EFX_Diffusion_RingGather(EFX_Diffusion_SourceSampler, uv, spacing, quality, EFX_Diffusion_Falloff, false, 0.0, diffuseCenter);
            float wideLuma = EFX_Luma(wide);
            float key = EFX_Diffusion_HighlightKey(wideLuma);
            // The warm red-orange tint: the silver-halide spectral response.
            // Max-channel normalization: the tint keeps its hue with its
            // brightest channel at 1.0 (white = the neutral untinted

            // length, so a white tint collapsed to a 0.577 gray (a 42%
            // dimmer backscatter for the "no tint" setting).
            float3 tint = max(EFX_Diffusion_HalationTint, float3(1.0, 0.55, 0.35));
            tint /= max(max(tint.r, tint.g), tint.b);
            float3 bloomPart = wide * key;
            // The tinted backscatter: the keyed bloom is tinted warm red-
            // orange (the spectral response dominates), the residual is the
            // un-tinted wide gather (the desaturation dial shapes this part).
            float3 tintedBackscatter = EFX_Luma(bloomPart).xxx * tint;
            float3 residual = bloomPart * (1.0 - saturate(EFX_Diffusion_Desaturation))
                            + EFX_Luma(bloomPart).xxx * saturate(EFX_Diffusion_Desaturation);
            gathered = tintedBackscatter + residual * (1.0 - key) * EFX_Diffusion_ShadowVeil + wide * (1.0 - key) * EFX_Diffusion_ShadowVeil;
            gathered = EFX_Diffusion_VeilGamma(gathered);
        }
        else if (EFX_Diffusion_Implementation == 3)
        {
            // Optical Printing Glow (3): the analog optical printer's lens
            // bloom - a multi-stop soft glow that builds from repeated
            // optical passes, creating a creamy diffusion without the harsh
            // digital look. Two gathers at different radii (one at Scale x
            // 0.5 for the soft wash, one at the full Scale for the tight
            // core) are blended through the Diffusion Threshold/Knee window:
            // the soft wash contributes the broad creamy glow, the tight
            // core contributes the concentrated bloom, and the
            // implementation blends them through the highlight key. The
            // falloff dial reshapes both ring weights; values < 1 fatten the
            // long optical scatter tails for the creamy optical-printer look.
            float2 softSpacing = spacing * 0.5;
            float2 coreSpacing = spacing;
            float3 softWash = EFX_Diffusion_RingGather(EFX_Diffusion_SourceSampler, uv, softSpacing, quality, EFX_Diffusion_Falloff, false, 0.0, diffuseCenter);
            float3 coreGlow = EFX_Diffusion_RingGather(EFX_Diffusion_SourceSampler, uv, coreSpacing, quality, EFX_Diffusion_Falloff, false, 0.0, diffuseCenter);
            float softLuma = EFX_Luma(softWash);
            float coreLuma = EFX_Luma(coreGlow);
            // Each optical pass is keyed through the highlight window: the
            // soft wash is the broad base, the core glow is the concentrated
            // highlight bloom (the repeated optical passes build the bloom
            // from the highlights outward).
            float softKey = EFX_Diffusion_HighlightKey(softLuma);
            float coreKey = EFX_Diffusion_HighlightKey(coreLuma);
            // The multi-stop blend: the soft wash contributes its keyed
            // bloom plus its residual (the creamy optical-printer base), the
            // core glow contributes its keyed bloom on top (the concentrated
            // highlight). The 0.6 / 0.4 split mirrors the optical-printer's
            // soft-wash-dominated look.
            float3 softPass = softWash * softKey + softWash * (1.0 - softKey) * 0.6;
            float3 corePass = coreGlow * coreKey * 0.4;
            gathered = softPass + corePass;
            gathered = lerp(gathered, EFX_Luma(gathered).xxx, saturate(EFX_Diffusion_Desaturation));
            gathered = EFX_Diffusion_VeilGamma(gathered);
        }
        diffusion = gathered;
    }
    // Halation: threshold-independent tinted scatter (fixed falloff 1.0,
    // the default form) - "threshold-independent" means the halation
    // applies no additional threshold of its own beyond the stage's own
    // extracted scene-light source (the Diffusion Knee below still shapes
    // what scatters through the post-gather ramp). The halation sub-stage
    // is gated by the decoupled 'Enable Halation' toggle (it runs alongside
    // any active implementation; Enable Halation off skips the gather
    // entirely). Spectral Halation above 0 runs three channel-separated
    // gathers at wavelength-scaled radii (longer wavelengths backscatter
    // wider in the film base) instead of the single flat-radius gather;
    // the tint still applies on top. The view-7 Halation Contribution
    // diagnostic exempts BOTH the Enable Halation toggle and the Strength
    // dial (the documented buffer-diagnostic policy: the gather stays
    // computed while the diagnostic is active so the stage can be tuned
    // before enabling it).
    if (debugMode == 7 || (EFX_Diffusion_UseHalation && EFX_Diffusion_HalationStrength > 0.0))
    {
        float2 halSpacing = EFX_Diffusion_Spacing(1.0, quality) * EFX_Diffusion_HalationRadius;
        float spectral = saturate(EFX_Diffusion_HalationSpectral);
        if (spectral > 0.0)
        {
            // Channel-separated wavelength scaling: red 1.0x (the dial's
            // own radius), green/blue tighter by the interpolated factors.
            float3 hal3;
            hal3.r = EFX_Diffusion_RingGather(EFX_Diffusion_SourceSampler, uv, halSpacing, quality, 1.0, false, 0.0, diffuseCenter).r;
            hal3.g = EFX_Diffusion_RingGather(EFX_Diffusion_SourceSampler, uv, halSpacing * lerp(1.0, 0.78, spectral), quality, 1.0, false, 0.0, diffuseCenter).g;
            hal3.b = EFX_Diffusion_RingGather(EFX_Diffusion_SourceSampler, uv, halSpacing * lerp(1.0, 0.6, spectral), quality, 1.0, false, 0.0, diffuseCenter).b;
            // Post-gather bright-mass ramp (the Diffusion Knee window):
            // the halation is a highlight backscatter phenomenon, so the
            // veil ramps in with the gathered luminance mass - shaped
            // AFTER the blur (the diffusion reference pattern), never by a pre-blur
            // bright-pass.
            hal3 *= smoothstep(0.0, max(EFX_Diffusion_Knee, 0.05), EFX_Luma(hal3));
            halation = hal3 * EFX_Diffusion_HalationTint;
        }
        else
        {
            // Flat single-radius halation gather through the plain ring
            // gather (the Edge Protection bilateral rejection in the shared
            // helper keeps the warm backscatter from bleeding across
            // bright/dark edges).
            float3 halRaw = EFX_Diffusion_RingGather(EFX_Diffusion_SourceSampler, uv, halSpacing, quality, 1.0, false, 0.0, diffuseCenter);
            halation = halRaw * smoothstep(0.0, max(EFX_Diffusion_Knee, 0.05), EFX_Luma(halRaw)) * EFX_Diffusion_HalationTint;
        }
    }
    float3 diffuseLayer = diffusion * EFX_Diffusion_Amount + halation * EFX_Diffusion_HalationStrength;
    float3 contribution = diffuseLayer * EFX_Diffusion_Intensity * EFX_Diffusion_Strength;
    // Bounded screen composite (the diffusion reference lineage): the veil lifts the
    // base by veil * (1 - base) - strongest on dark bases (the cinematic
    // veiled glare), asymptotically saturating on bright ones - so it
    // physically cannot produce the bright-halo-around-bright-object
    // signature that an additive composite would produce.
    //
    // Temporal Reprojection Opportunity: the 4-16-tap ring gather produces
    // noise at Quality/Ultra that debanding cannot fully hide. A temporal
    // reprojection of the diffusion veil (through the shared motion-vector
    // provider) would halve the per-frame tap count for the same quality.
    float3 veil = saturate(contribution);
    // Screen composite on the CLAMPED base (algebraically identical to
    // 1 - (1 - src)(1 - veil) for an SDR source): the veil lifts the [0,1]
    // part of the source by veil * (1 - base) while the above-white excess

    // form inverted into a REDUCTION for src > 1 (10.0 linear with veil 0.5
    // became 5.5 - the diffusion darkened the highlights it should veil).
    float4 raw = float4(src.rgb + veil * (1.0 - saturate(src.rgb)), src.a);

    // Depth/effect-aware composite: one shared blending pass over the whole
    // contribution and the shared depth gate on the already-sampled chain
    // depth. The per-effect Chromatic Aberration group was removed (the
    // framework's full-screen CA covers the whole backbuffer); the
    // fringeDelta argument is always zero.
    float region = EFX_Kernel_DepthGateD(chainDepth, depthState, 1.0);
    // Diffusion-presence scoping: when the per-effect Override toggles are ON,
    // the blending opacity, depth-gated region and deband/dither strengths are
    // scaled by where diffusion is actually contributing to the frame. This
    // keeps the per-effect override from re-blending, re-gating or re-dithering
    // the unblurred parts of the image - matching DoF/AdaptiveLens/Fog/Dust.
    float diffusionPresence = saturate(max(diffuseLayer.r, max(diffuseLayer.g, diffuseLayer.b)) * 4.0);
    // Composite scoping (the suite-wide rule): the user's opacity applies as-is
    // (the raw layer carries the veil's own fade), and the presence scopes the
    // composite REGION under the artistic blend modes only - with the stages
    // idle (Amount 0, halation off) the raw layer equals the source, which an
    // artistic mode would otherwise blend with itself (Add doubles the frame,
    // Difference blacks it); under Normal the raw layer IS the source wherever

    // opacity under the override as well (a squared presence) and left the
    // artistic modes blending the source with itself while idle.
    float effectiveOpacity = opacity;
    float effectiveRegion = (blendMode != 0) ? region * diffusionPresence : region;
    // Grain presence: applied exactly once, keyed on the SAME condition the
    // region term above uses. Under the artistic blend modes the region term
    // carries the effect presence and EFX_CompositeMasked scales the grain
    // delta by that region - pre-scaling the delta by the presence again
    // would fade the grain quadratically (presence squared) at partial
    // coverage. Under Normal the region carries no presence, so the delta
    // keeps its own presence scale (the grain rides exactly the areas where

    // gates on different conditions (region on blendMode, delta on
    // OverrideDepth), which produced presence-squared grain in artistic
    // modes without the depth override and unscoped grain in Normal mode
    // with it.
    const float grainPresence = (blendMode != 0) ? 1.0 : diffusionPresence;
    float3 grainDelta = EFX_Kernel_FilmGrainDelta(EFX_Diffusion_OverrideGrain, grainState, pos.xy, raw.rgb, grainPresence, EFX_Diffusion_Timer * 0.001, debugMode);
    float4 finalColor = EFX_CompositeMasked(src, raw, blendMode, effectiveOpacity, effectiveRegion, grainDelta);

    // Shared Debanding & Dithering stage: debanding first, dithering last,
    // applied to the composite output exactly once. The buffer diagnostics
    // 6-8 bypass it (their content never reaches the composite).
    if (debugMode < 6 || debugMode > 8)
    {
        if (EFX_Diffusion_OverrideDD)
        {

        // Local DD is blended only into the effect's active contribution
        // region. The scoped kernel returns the composite before sampler work
        // when the region is zero; the Framework route remains full-screen.
finalColor = EFX_Kernel_DebandDitherScoped(finalColor, uv, pos.xy, ddState, debugMode, 9, saturate(region * diffusionPresence));
        }
        else if (debugMode >= 9 && debugMode <= 11)
        {
            // Override OFF + shared DD diagnostic view: on-demand preview of the
            // framework's global systems (the global application itself lives in
            // the framework's full-screen DebandDither pass).
            finalColor = EFX_Kernel_DebandDither(finalColor, uv, pos.xy, ddState, debugMode, 9);
        }
        // Override OFF, normal output: inherits the framework's full-screen
        // debanding & dithering application (no per-effect re-application).
    }

    // Buffer diagnostics show the RAW gathered layers (x4, before the
    // Amount/Strength dials) so the gather itself stays tunable at any dial
    // setting - the dials are plain scalars on top of what these views show.
    if (debugMode == 6) return float4(saturate(diffusion * 4.0), 1.0);
    if (debugMode == 7) return float4(saturate(halation * 4.0), 1.0);
    if (debugMode == 8)
    {
        // Implementation identifier: a color bar at the bottom of the screen.
        // Pro-Mist / Soft FX = pure white, Black Pro-Mist = warm amber,
        // Vintage Film Halation = warm red, Optical Printing Glow = cream.
        float3 idColor = (EFX_Diffusion_Implementation == 0) ? float3(1.00, 1.00, 1.00)
                       : (EFX_Diffusion_Implementation == 1) ? float3(1.00, 0.70, 0.30)
                       : (EFX_Diffusion_Implementation == 2) ? float3(1.00, 0.40, 0.30)
                       : (EFX_Diffusion_Implementation == 3) ? float3(1.00, 0.92, 0.70)
                       : float3(0.55, 1.00, 0.75);
        return float4(uv.y > 0.92 ? idColor : saturate(diffusion * 0.4), 1.0);
    }
    return EFX_DebugOutput(src, raw, finalColor, debugMode, 0.0.xxx, uv, EFX_FWActive,
                           depthState.layer, depthState.nearBound, depthState.farBound,
                           depthState.cull, depthState.usable);
}

technique EchelonFX_Diffusion <
    enabled = false;
    ui_label = "EchelonFX | Diffusion";
    ui_tooltip =
        "********************************************************\n"
        "*                                                      *\n"
        "*                EchelonFX | Diffusion                 *\n"
        "*                                                      *\n"
        "********************************************************\n"
        "\n"
        "Four film-emulsion / optical-printer diffusion models\n"
        "shape a bounded veil from the scene's own light.\n"
        "\n"
        "Pro-Mist / Soft FX: highlight-keyed soft diffusion veil\n"
        "Black Pro-Mist: gentle halation with controlled flare\n"
        "Vintage Film Halation: warm red spectral backscatter\n"
        "Optical Printing Glow: creamy multi-stop analog glow\n"
        "\n"
        "The halation sub-stage is decoupled (Enable Halation).\n"
        "The stage extracts its own scene-light source and\n"
        "consumes no bloom buffer.\n"
        "Order after 'EchelonFX | Bloom'.\n"
        "\n"
        "********************************************************\n"
        "";
    ui_category_order = "Diffusion\0Blending\0Film Grain\0Depth Buffer\0Debanding & Dithering\0Debug\0";
>
{
    pass Source { VertexShader = PostProcessVS; PixelShader = EFX_Diffusion_SourcePS; RenderTarget = EFX_Diffusion_SourceTex; }
    pass Composite { VertexShader = PostProcessVS; PixelShader = EFX_Diffusion_CompositePS; }
}
