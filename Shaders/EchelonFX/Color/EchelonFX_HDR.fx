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

EchelonFX | HDR

Adapts scene exposure and reconstructs highlight and shadow range with three
HDR processing methods.

===============================================================================*/


#include "../Core/EchelonFX_Kernel.fxh"
#include "../Core/EchelonFX_LinearHDR.fxh"
#include "../Core/EchelonFX_Compositing.fxh"
#include "../Core/EchelonFX_QualityScaling.fxh"
#include "../Core/EchelonFX_FilmGrain.fxh"

#include "../Core/EchelonFX_ExposureMetering.fxh"
#include "../Core/EchelonFX_Motion.fxh"

// Per-effect runtime source uniforms (the suite-wide frame-sources contract:
// each effect declares its own hidden source uniforms - ReShade merges nothing;
// bufready_depth is silently dropped on ReShade 5.0+, so EFX_HDR_DepthAvailable is
// only the 4.x framework-off fallback - the live depth-presence verdict comes
// from the framework control texture).
uniform float EFX_HDR_Timer < source = "timer"; hidden = true; >;
uniform float EFX_HDR_FrameTime < source = "frametime"; hidden = true; >;
uniform int   EFX_HDR_FrameCount < source = "framecount"; hidden = true; >;
uniform bool  EFX_HDR_DepthAvailable < source = "bufready_depth"; hidden = true; >;
uniform bool EFX_HDR_ResetExposure < source = "key"; keycode = 0x79; mode = "press"; hidden = true; >; // F10 reseeds adaptation history

// ---------------------------------------------------------------------------
// "HDR" group - the effect's primary group. Implementation first (Guided
// Range Recovery first), Quality second (with the trailing Global
// entry resolving through the shared framework quality level), then the
// unified HDR control contract in a logical order: the master pair
// (Strength + Intensity) first, then the reconstruction contract
// (Dynamic Range, Local Adaptation, Highlight Recovery, Shadow Recovery,
// Detail Preservation), then the Adaptive Normalization auxiliary
// (Midtone Correction, behind an inert radio section header) and finally
// the pre-conditioning pair (Defog + Fog Color, behind another inert
// radio section header). The radio headers are inert labels - they have
// no effect on the image and exist only to visually delimit the sections.
// ---------------------------------------------------------------------------
uniform int EFX_HDR_Implementation < ui_category = "HDR"; ui_label = "Implementation"; ui_type = "combo"; ui_items = "Guided Range Recovery\0Highlight Expansion\0Adaptive Normalization\0"; ui_tooltip = "******************************************************************************\n*                                                                            *\n*                              EchelonFX | HDR                               *\n*                                                                            *\n******************************************************************************\n\n* Description:                                                               *\n* Adapts scene exposure and reconstructs highlight and shadow range with     *\n* three HDR processing methods.                                              *\n\n* Implementations:                                                           *\n* 1. Guided Range Recovery: reconstructs dynamic range from an edge-aware    *\n* guided base/detail split with SRS-style highlight reflectance recovery     *\n* and…                                                                       *\n* 2. Highlight Expansion: inverse-tonemaps clipped highlights into real      *\n* headroom for a downstream tone operator to map back (pair it with the      *\n* 'EchelonFX |…                                                              *\n* 3. Adaptive Normalization: measures per-channel scene bounds over time and *\n* stretches the image toward the full display range with highlight/shadow    *\n* respect…                                                                   *\n\n* Usage:                                                                     *\n* Highlight Expansion inverse-tonemaps clipped highlights into real headroom *\n* for a downstream tone operator to map back (pair it with the 'EchelonFX |  *\n* Color Tone' effect's…                                                      *\n******************************************************************************";  ui_category_closed = 1;> = 0;
uniform int EFX_HDR_Quality < ui_category = "HDR"; ui_label = "Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip = "Sampling fidelity of the quality-scalable stages: the auto-exposure\nmetering grid (8/10/12/14 samples per side), the Guided Range Recovery\nring ladder (2/3/4/5 rings, 8 taps each, radius scale\n0.75x/1.0x/1.25x/1.5x, evaluated once per half-resolution texel), the\nHighlight Expansion local-peak protection ladder (0/4/8/12 taps) and\nthe Adaptive Normalization cell taps (1/4/9/16). Global follows the\nshared quality level of the 'EchelonFX | Framework' effect. Artistic\nsettings are never modified.";  ui_category_closed = 1;> = 1;
uniform float EFX_HDR_Strength < __UNIFORM_SLIDER_FLOAT1 ui_category = "HDR"; ui_label = "Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Master mix of the active HDR implementation's reconstructed result\nagainst the exposure-expanded input. 0 keeps the implementation stage\nneutral (the composite passes the exposure-expanded input through\nuntouched); 1 applies the full reconstruction."; > = 0.75;
uniform float EFX_HDR_Intensity < __UNIFORM_SLIDER_FLOAT1 ui_category = "HDR"; ui_label = "Intensity"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip = "Drive of the reconstruction itself: the guided log-detail gain (Guided\nRange Recovery), the expansion push above the neighborhood headroom\n(Highlight Expansion) and the measured-stretch correction mix\n(Adaptive Normalization)."; > = 1.0;
uniform float EFX_HDR_DynamicRange < __UNIFORM_SLIDER_FLOAT1 ui_category = "HDR"; ui_label = "Dynamic Range"; ui_min = 1.0; ui_max = 64.0; ui_step = 0.5; ui_tooltip = "Headroom multiplier of the reconstruction (a linear ratio: 8 = 8x\nluminance, about 3 stops of range): the ceiling of the guided ratio\nclamp and the highlight-expansion white, and the shadow-lift span of\nthe guided exposure fusion. A downstream tone operator (the Color Tone\neffect) maps the headroom back to the display range. Neutral for\nAdaptive Normalization's rendering (it measures its own scene bounds);\nit still scales the view-8 diagnostic normalization for every\nimplementation."; > = 8.0;
uniform float EFX_HDR_LocalAdaptation < __UNIFORM_SLIDER_FLOAT1 ui_category = "HDR"; ui_label = "Local Adaptation"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip = "Spatial scale of the local analysis: the guided base gather radius\n(Guided Range Recovery - the ring ladder runs at half resolution with\nthe exact physical extent, and the composite reconstructs the analysis\nbilinearly). 0 collapses the analysis onto the pixel itself (pure\nper-pixel processing). Neutral for Highlight Expansion and Adaptive\nNormalization (neither runs a spatial analysis)."; > = 1.0;
uniform int EFX_HDR_HighlightShadowHeader < ui_type = "radio"; ui_category = "HDR"; ui_label = " "; ui_text = "\nHDR : Highlight & Shadow Recovery"; ui_tooltip = "Section label, not a functional control. The settings below recover\nhighlight and shadow detail and set the shadow recovery ceiling."; > = 0;

uniform float EFX_HDR_HighlightRecovery < __UNIFORM_SLIDER_FLOAT1 ui_category = "HDR"; ui_label = "Highlight Recovery"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "How strongly near-white content is reconstructed: the SRS-style\nreflectance gain around the scene mean (Guided Range Recovery), how\nmuch of the expansion concentrates above the midtones (Highlight\nExpansion) and the white-respect mix (Adaptive Normalization)."; > = 0.75;
uniform float EFX_HDR_ShadowRecovery < __UNIFORM_SLIDER_FLOAT1 ui_category = "HDR"; ui_label = "Shadow Recovery"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "How strongly deep shadows are reconstructed: the shadow-weighted\nvirtual-exposure lift (Guided Range Recovery), the pre-expansion\nshadow lift (Highlight Expansion) and the black-point respect mix\n(Adaptive Normalization)."; > = 0.5;
uniform float EFX_HDR_ShadowCeiling < __UNIFORM_SLIDER_FLOAT1 ui_category = "HDR"; ui_label = "Shadow Recovery Ceiling"; ui_min = 0.10; ui_max = 0.60; ui_step = 0.01; ui_tooltip = "The luminance ceiling where Shadow Recovery stops lifting: every\nshadow-weighted mask (Guided Range Recovery's virtual-exposure lift,\nHighlight Expansion's pre-expansion lift and the implementation\ndiagnostic's low band) fades out above this luma. Lower values confine\nthe recovery to the deepest shadows (tighter, more photographic);\nhigher values extend it into the midtones (a flatter, milkier lift).\nThe default 0.30 lifts only the bottom 30 percent of the range.\nNeutral for Adaptive Normalization's black-point respect mix, which\nkeys on the measured black point instead."; > = 0.30;
uniform int EFX_HDR_DetailMidtoneHeader < ui_type = "radio"; ui_category = "HDR"; ui_label = " "; ui_text = "\nHDR : Detail & Midtone Refinement"; ui_tooltip = "Section label, not a functional control. The settings below preserve\nlocal detail and refine the midtone response."; > = 0;

uniform float EFX_HDR_DetailPreservation < __UNIFORM_SLIDER_FLOAT1 ui_category = "HDR"; ui_label = "Detail Preservation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Protection of existing detail against the reconstruction: the guided\nedge-awareness epsilon (Guided Range Recovery - higher values make the\nbase follow detail more and push it less), the local-peak cap\n(Highlight Expansion) and the measured-bounds softening (Adaptive\nNormalization)."; > = 0.5;

uniform float EFX_HDR_MidtoneCorrection < __UNIFORM_SLIDER_FLOAT1 ui_category = "HDR"; ui_label = "Midtone Correction"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Measured-midtone cast removal for Adaptive Normalization: the scene's\nmeasured midpoint (the average of the measured per-channel dark and\nlight bounds) often carries a color cast; this dial scales how\nstrongly that cast is subtracted from the stretched image, weighted by\nmidtone-ness (full effect at mid-gray, fading to nothing at the\nhighlights and shadows) with the removed bias's luma re-added so the\ncorrection de-tints without dimming. Measures the raw pre-exposure\nscene bounds, so it is independent of Detail Preservation and scales\nwith the exposure like every measured bound. 0 (the default) keeps the\nmeasured stretch untouched. Neutral for every other implementation."; > = 0.0;
uniform int EFX_HDR_DefogHeader < ui_type = "radio"; ui_category = "HDR"; ui_label = " "; ui_text = "\nHDR : Defog"; ui_tooltip = "Section label, not a functional control: the settings below are\npre-conditioning controls applied before the HDR reconstruction. This\nheader is inert and has no effect on the image."; > = 0;
uniform float EFX_HDR_Defog < __UNIFORM_SLIDER_FLOAT1 ui_category = "HDR"; ui_label = "Defog"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Fog/haze cast removal: subtracts the Fog Color below from the source\nbefore HDR processing, removing the color cast that foggy or hazy\nscenes impose on the whole frame. 0 (the default) keeps the source\nuntouched; 1 applies the full cast removal. Applies as a\npre-conditioning stage, so it only reaches the output while the\nexposure stage is enabled or Strength is above 0. The local\nneighborhood analyses (Guided Range Recovery's ring and Highlight\nExpansion's peak taps) measure the defogged domain to stay consistent\nwith the center; the exposure metering and the Adaptive Normalization\nbounds deliberately measure the raw scene (the photographic\nconvention: you expose for the scene, then condition it)."; > = 0.0;
uniform float3 EFX_HDR_FogColor < ui_type = "color"; ui_category = "HDR"; ui_label = "Fog Color"; ui_tooltip = "The fog/haze cast color to subtract (used by the Defog slider above).\nMatch this to the scene's dominant fog tint (commonly a warm gray for\natmospheric haze, or a cool blue for distance fog)."; > = float3(0.5, 0.5, 0.5);

// ---------------------------------------------------------------------------
// "Exposure" group - the shared exposure stage. Runs first in the processing
// order. "Use exposure" is the FIRST, primary setting of the group: unchecked
// (default) it circumvents the entire stage at zero cost - no manual stops,
// no auto-exposure contribution, no adaptation application - and the exposure
// statistics prepass early-outs (it carries its temporal state forward so the
// adaptation history stays alive for the switch). Checked, the stage is fully
// operational and the Adaptation speed pair below is the single
// temporal-adaptation control shared by auto exposure and Adaptive
// Normalization.
// ---------------------------------------------------------------------------
uniform bool EFX_HDR_UseExposure < ui_category = "Exposure"; ui_label = "Enable Exposure"; ui_tooltip = "Master switch of the whole Exposure stage. When unchecked (default),\nALL exposure calculations are circumvented wherever technically\nfeasible: no manual stops, no auto-exposure contribution, no\nadaptation math and the exposure-statistics prepass early-outs\n(carrying its temporal state forward, so enabling the stage later\nresumes from the last measured exposure instead of re-adapting from\nscratch).";  ui_category_closed = 1;> = false;

// control): the Adaptive Normalization history is a 1x1 texture, so every
// reprojected UV sampled the same texel and the toggle provably could not
// change the output - its own tooltip disclosed this. It also paid a motion
// fetch plus a re-sample per statistics pass while enabled. The histories

uniform bool EFX_HDR_UseAutoExposure < ui_category = "Exposure"; ui_label = "Enable Auto Exposure"; ui_tooltip = "Single control point for auto exposure (requires 'Enable Exposure'):\nwhen checked, the exposure-statistics/adaptation prepasses keep a\npersistent 1x1 history and the image uses the adapted scene exposure\non top of the manual Exposure (stops) offset. When unchecked the\nprepass state is simply carried forward."; > = false;
uniform float EFX_HDR_MeteringWeight < __UNIFORM_SLIDER_FLOAT1 ui_category = "Exposure"; ui_label = "Center-Weighted Metering"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Blends the regular full-frame metering grid toward a center-weighted\nphotographic meter: each grid tap is weighted by a radial falloff\nabout the Metering Center below (aspect-corrected, so the footprint\nstays circular on screen). 0 (the default) is the plain full-frame\nmean; 1 is the full center bias. Shapes every consumer of the metering\ngrid - the adapted exposure and the Guided Range Recovery scene mean -\nwith no extra pass."; > = 0.0;
uniform float2 EFX_HDR_MeteringCenter < __UNIFORM_SLIDER_FLOAT2 ui_category = "Exposure"; ui_label = "Metering Center"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip = "Focal point of the center-weighted metering falloff, in screen UV\n(0.5/0.5 = screen center). Only shapes the metering while\n'Center-Weighted Metering' is above 0."; > = float2(0.5, 0.5);
uniform float EFX_HDR_LowKeyBias < __UNIFORM_SLIDER_FLOAT1 ui_category = "Exposure"; ui_label = "Low-Key Bias"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Robust-statistics metering: downweights bright taps in the metering\ngrid so the auto-exposure adaptation is not fooled by bright outliers\n(sky, sun, headlights, bright lamp posts) that dominate the plain\nlog-mean and pull the adapted exposure too dark. Each tap is\nmultiplied by a Gaussian on its luminance (dark taps near luma 0 get\nfull weight, bright taps near luma 1 get a Gaussian-decayed weight);\nthe resulting 'low-key' mean approximates the scene's lower-percentile\nkey, the usual auto-exposure target for HDR scenes with bright skies.\n0 (the default) keeps the plain log-mean; 1 is the full low-key bias\n(bright outliers almost excluded). Shapes every consumer of the\nmetering grid - the adapted exposure and the Guided Range Recovery\nscene mean - with no extra pass."; > = 0.0;
uniform float EFX_HDR_SplitMetering < __UNIFORM_SLIDER_FLOAT1 ui_category = "Exposure"; ui_label = "Split Metering"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Split metering: the metering grid integrates the shadow and highlight\npercentile bands around the 18% middle-gray anchor separately - the\nshadow band (fades in below middle gray) protects the key from bright\noutliers exactly like the Low-Key Bias above but as an anchor-relative\nband, while the highlight band (rises above middle gray) keeps\nhighlight information in the key - and blends the scene key between\nthe plain log-mean and the two band keys. 0 (the default) keeps the\nplain log-mean; higher values blend the adapted exposure toward the\nbalanced split key. Shapes every consumer of the metering grid, like\nthe metering controls above, with no extra pass."; > = 0.0;
uniform float EFX_HDR_Exposure < __UNIFORM_SLIDER_FLOAT1 ui_category = "Exposure"; ui_label = "Exposure (Stops)"; ui_min = -4.0; ui_max = 4.0; ui_step = 0.1; ui_tooltip = "Manual exposure offset in stops, added on top of the auto-exposure\nresult when Enable Auto Exposure is checked and its state is fresh."; > = 0.0;
uniform float EFX_HDR_ExposureCompensation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Exposure"; ui_label = "Exposure Compensation"; ui_min = -2.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip = "Offset added to the adapted auto-exposure result before the\nMinimum/Maximum clamps (camera-style exposure compensation): the\nadaptation itself converges to the same aim regardless, and the offset\nshifts the applied result."; > = 0.0;
uniform float EFX_HDR_ExposureSpeedUp < __UNIFORM_SLIDER_FLOAT1 ui_category = "Exposure"; ui_label = "Adaptation Speed Up"; ui_min = 0.1; ui_max = 12.0; ui_step = 0.1; ui_tooltip = "Temporal adaptation rate when the measured scene grows brighter;\nshared by auto exposure and the Adaptive Normalization bounds. The\ndown speed below controls darkening separately. Acts as the\ncontraction-rate baseline for the Pupil-Response slider below (at\nPupil-Response > 0, the contraction rate lerps from this value toward\n10.0, the ~0.1s fast-bright pupil contraction); at Pupil-Response 0\nthis slider alone drives the bright-side rate."; > = 3.0;
uniform float EFX_HDR_ExposureSpeedDown < __UNIFORM_SLIDER_FLOAT1 ui_category = "Exposure"; ui_label = "Adaptation Speed Down"; ui_min = 0.1; ui_max = 12.0; ui_step = 0.1; ui_tooltip = "Temporal adaptation rate when the measured scene grows darker; usually\nset lower than the up speed to avoid pumping. Shared by auto exposure\nand Adaptive Normalization. Acts as the dilation-rate baseline for the\nPupil-Response slider below (at Pupil-Response > 0, the dilation rate\nlerps from this value toward 0.4, the ~2.5s slow-dark pupil dilation);\nat Pupil-Response 0 this slider alone drives the dark-side rate."; > = 1.5;
uniform bool EFX_HDR_FreezeAdaptation < ui_category = "Exposure"; ui_label = "Freeze Adaptation"; ui_tooltip = "Freezes the temporal adaptation of BOTH auto exposure and Adaptive\nNormalization at their current state while checked: the statistics\nkeep measuring, but the stored history holds its last adapted value\n(re-tagged, so the keep-alive state machine stays alive and unchecking\nresumes seamlessly). The F10 reset key still reseeds. Invaluable for\ntuning the clamps against a locked exposure and for repeatable\nscreenshots."; > = false;
uniform float EFX_HDR_PupilResponse < __UNIFORM_SLIDER_FLOAT1 ui_category = "Exposure"; ui_label = "Pupil Response"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Opt-in eye-adaptation model that replaces the symmetric Adaptation\nSpeed Up/Down exponential moving average with an asymmetric\nlogarithmic pupil-response curve, modeling real human-eye adaptation:\nthe pupil contracts quickly when bright light hits (fast bright-side\nadaptation, ~0.1s, contraction rate lerps from Adaptation Speed Up\ntoward 10.0) and dilates slowly when light decreases (slow dark-side\nadaptation, ~2.5s, dilation rate lerps from Adaptation Speed Down\ntoward 0.4). The auto-exposure adaptation pass picks the contraction\nrate when the measured scene grows brighter and the dilation rate when\nit grows darker, so the pupil-response curve preserves the\nfast-on-brighten / slow-on-darken asymmetry. 0 (the default) keeps the\nsymmetric exponential moving average driven directly by the two speed\nsliders; 1 is the full pupil-response curve. Only affects the\nauto-exposure adaptation; the Adaptive Normalization bounds and every\nother consumer of the speed pair keep using the slider values\ndirectly."; > = 0.0;
uniform float EFX_HDR_MinExposure < __UNIFORM_SLIDER_FLOAT1 ui_category = "Exposure"; ui_label = "Minimum Exposure"; ui_min = -4.0; ui_max = 0.0; ui_step = 0.1; ui_tooltip = "Lower clamp (stops) on the adapted exposure plus compensation;\nprotects against night scenes driving the image to black. Only active\nwith auto exposure."; > = -4.0;
uniform float EFX_HDR_MaxExposure < __UNIFORM_SLIDER_FLOAT1 ui_category = "Exposure"; ui_label = "Maximum Exposure"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.1; ui_tooltip = "Upper clamp (stops) on the adapted exposure plus compensation;\nprotects against dark scenes blowing the image out. Only active with\nauto exposure."; > = 4.0;

// ---------------------------------------------------------------------------
// Shared framework systems. Order: Blending -> Film Grain -> Depth Buffer ->
// Debanding & Dithering -> Debug. Each group resolves through the centralized
// EchelonFX kernel contract with its own Override toggle first; disabling an
// override inherits the framework globals, enabling it uses the local values
// (stored local values are never destroyed by switching). This effect carries
// NO Chromatic Aberration group: it is not a chromatic-aberration-capable
// effect.
// ---------------------------------------------------------------------------
uniform bool EFX_HDR_OverrideBlend < ui_category = "Blending"; ui_category_toggle = 1; ui_label = "Override Blending Mode"; ui_tooltip = "When enabled, uses its own Blend Mode and Opacity. Blending is\nimplicitly active for this effect regardless of the framework's\nBlending settings. The blend region is scoped to the HDR presence\nunder the artistic blend modes (the suite-wide composite rule), so the\nlocal blend only re-touches the parts of the frame where the\nreconstruction is actually contributing.";  ui_category_closed = 1;> = false;
uniform int EFX_HDR_Blend < ui_category = "Blending"; ui_label = "Blend Mode"; ui_type = "combo"; ui_items = "Normal\0Add\0Screen\0Multiply\0Overlay\0Soft Light\0Hard Light\0Difference\0Lighten\0Darken\0Color Dodge\0Color Burn\0Exclusion\0Hue\0Saturation\0Color\0Luminosity\0Linear Burn\0Linear Dodge\0Vivid Light\0Linear Light\0Pin Light\0Hard Mix\0"; ui_tooltip = "Composite method for the HDR-reconstructed result: Normal composites\nthe result through the effect's own regional composition; Add through\nDarken are the classic per-channel blends; Color Dodge through Hard\nMix extend the set with the Photoshop-style separable equations and\nthe W3C non-separable Hue/Saturation/Color/Luminosity modes."; > = 0;
uniform float EFX_HDR_Opacity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Blending"; ui_label = "Opacity"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Final mix between the game image and the processed result."; > = 1.0;
// Film Grain group (Override toggle first; the local grain rides this effect's
// own output inside its region while ON - the framework's global full-screen
// grain pass covers the frame while OFF).
uniform bool EFX_HDR_OverrideGrain < ui_category = "Film Grain"; ui_category_toggle = 1; ui_label = "Override Film Grain"; ui_tooltip = "When enabled, this effect applies its own film grain (the settings\nbelow) restricted to the areas or regions where this effect is active,\nlayered on top of the framework's global full-screen grain pass. When\ndisabled, no local grain is applied here and the frame inherits the\nframework's global Film Grain settings.";  ui_category_closed = 1;> = false;
uniform int EFX_HDR_Grain < ui_category = "Film Grain"; ui_label = "Implementation"; ui_type = "combo"; ui_items = "None\0Emulsion\0Digital Sensor\0Energy Conservative\0Rotated Perlin\0Gaussian Multiplicative\0Density Perlin\0Quantized Halide\0Simplex Gradient\0Correlated Grain\0"; ui_tooltip = "LOCAL grain synthesis method, only active when Override Film Grain is\nenabled - the same shared EFX_Grain_Apply family the framework's Film\nGrain Implementation routes to (Emulsion value-noise cells, Digital\nSensor gaussians, Energy Conservative white noise, Rotated Perlin\nfields, Gaussian Multiplicative gain, Density Perlin, Quantized\nHalide, Simplex Gradient)."; > = 0;
uniform float EFX_HDR_GrainAmount < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Film Grain Amount"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "LOCAL override of the framework's Film Grain Amount - only active when\nOverride Film Grain is enabled. Strength of the grain (0 bypasses\nbefore any noise evaluation)."; > = 0.0;
uniform float EFX_HDR_GrainSize < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Film Grain Size"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.05; ui_tooltip = "LOCAL override of the framework's Film Grain Size - only active when\nOverride Film Grain is enabled. Grain cell size in pixels."; > = 1.0;
uniform float EFX_HDR_GrainAnchor < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Anchor"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "LOCAL override of the framework's Grain Anchor - only active when\nOverride Film Grain is enabled. The luminance the grain response is\ncentered on."; > = 0.18;
uniform float EFX_HDR_GrainShadowReach < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Shadow Reach"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "LOCAL override of the framework's Grain Shadow Reach - only active\nwhen Override Film Grain is enabled. How far below the anchor the\ngrain response fades out."; > = 0.18;
uniform float EFX_HDR_GrainHighlightReach < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Highlight Reach"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip = "LOCAL override of the framework's Grain Highlight Reach - only active\nwhen Override Film Grain is enabled. How far above the anchor the\ngrain response fades out."; > = 0.5;
uniform float EFX_HDR_GrainDecorrelation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Color Decorrelation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "LOCAL override of the framework's Grain Color Decorrelation - only\nactive when Override Film Grain is enabled. Mix between monochrome\ngrain and independent per-channel dye-layer grain."; > = 0.0;

uniform bool EFX_HDR_OverrideDepth < ui_category = "Depth Buffer"; ui_category_toggle = 1; ui_label = "Override Depth Buffer"; ui_tooltip = "When enabled, uses its own Depth Buffer settings. Depth is implicitly\nactive for this effect regardless of the framework's Depth Detection\ntoggle.";  ui_category_closed = 1;> = false;
uniform int EFX_HDR_DepthLayer < ui_category = "Depth Buffer"; ui_label = "Depth Range"; ui_type = "combo"; ui_items = "Full Screen\0Foreground\0Midground\0Background\0Midground + Background\0Custom Range\0"; ui_tooltip = "Limits where the processed result contributes, in ReShade normalized\nlinearized depth. Because every stage here is a global color\ntransform, the mask controls only the final contribution. Full Screen\npreserves full-frame behavior at zero extra cost; Foreground,\nMidground and Background gate the effect to one depth third of the\nscene; Custom Range uses the two sliders below. The near and far\nlayers are the culling points; Culling softness widens them into a\nsmooth transition."; > = 0;
uniform float EFX_HDR_DepthNear < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Near Depth Layer"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip = "Near culling point for the Custom Range preset, in normalized\nlinearized depth (0 = near plane). Ignored by the other presets."; > = 0.0;
uniform float EFX_HDR_DepthFar < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Far Depth Layer"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip = "Far culling point for the Custom Range preset, in normalized\nlinearized depth (1 = far plane / sky). Ignored by the other presets."; > = 1.0;
uniform float EFX_HDR_DepthCull < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Culling Softness"; ui_min = 0.0; ui_max = 0.25; ui_step = 0.005; ui_tooltip = "Width of the smooth transition at both culling points. 0 produces a\nhard step; larger values feather the near/far boundaries so the gate\nnever shows as a visible edge."; > = 0.02;

// Debanding & Dithering group (Override toggle first; inherits the framework globals while OFF).
uniform bool EFX_HDR_OverrideDD < ui_category = "Debanding & Dithering"; ui_category_toggle = 1; ui_label = "Override Debanding & Dithering"; ui_tooltip = "When enabled, uses its own Debanding & Dithering settings, restricted\nto the areas or regions where the effect is active (the processed\noutput is masked to the HDR contribution region, resolved from the\nreconstruction's difference from the source). DD is implicitly active\nfor this effect (the local modes apply even if the framework's modes\nare Off). When disabled, the global full-screen settings from\nEchelonFX_Framework.fx apply.";  ui_category_closed = 1;> = false;
uniform int EFX_HDR_DebandMode < ui_category = "Debanding & Dithering"; ui_label = "Debanding System"; ui_type = "combo"; ui_items = "Off\0Standard\0Advanced\0"; ui_tooltip = "Per-effect counterpart of the framework's 'Debanding system' selector,\napplied to this effect's composite output only while 'Override\nDebanding & Dithering' is enabled. Off costs nothing; Standard runs\none neighborhood pass at the resolved sampling quality; Advanced runs\ntwo passes, the second at a doubled radius, for wider banding steps.\nThe acceptance threshold is bit-depth aware, edges and detail above\nthe threshold are preserved, and the stage is skipped entirely while\nboth systems are Off."; > = 0;
uniform float EFX_HDR_DebandStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Debanding Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Per-effect counterpart of the framework's 'Debanding strength' slider:\nhow far threshold-accepted neighborhood evidence may pull this\neffect's output toward the local average. Applies only while 'Override\nDebanding & Dithering' is enabled."; > = 0.75;
uniform float EFX_HDR_DebandThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Banding Detection Threshold"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.05; ui_tooltip = "Per-effect counterpart of the framework's 'Banding detection\nthreshold' slider, in LSB units of the resolved output bit depth:\nsamples within this distance count as banding evidence, anything\nbeyond is preserved as detail. Applies only while 'Override Debanding\n& Dithering' is enabled."; > = 1.0;
uniform int EFX_HDR_DebandSampling < ui_category = "Debanding & Dithering"; ui_label = "Sampling Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip = "Per-effect counterpart of the framework's 'Sampling quality' selector:\nPerformance and Balanced sample 4 taps in one iteration, Quality and\nUltra run two iterations (8 taps) with Ultra fading acceptance\nsmoothly. Global follows the shared quality level of the 'EchelonFX |\nFramework' effect. Applies only while 'Override Debanding & Dithering'\nis enabled."; > = 4;
uniform int EFX_HDR_DitherMode < ui_category = "Debanding & Dithering"; ui_label = "Dithering System"; ui_type = "combo"; ui_items = "Off\0Ordered\0Blue Noise\0"; ui_tooltip = "Per-effect counterpart of the framework's 'Dithering system' selector,\napplied to this effect's composite output after debanding: Off,\nOrdered (deterministic 8x8 Bayer) or Blue Noise (the framework-shared\noriginal high-pass-ranked dither tile, point-sampled and tiled). Both\nare temporally stable and bounded to half an LSB of the resolved\noutput bit depth. Applies only while 'Override Debanding & Dithering'\nis enabled."; > = 0;
uniform float EFX_HDR_DitherStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Dithering Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Per-effect counterpart of the framework's 'Dithering strength' slider:\n1.0 is the classic full-scale dither (+/- 0.5 LSB of the resolved\noutput bit depth). Applies only while 'Override Debanding & Dithering'\nis enabled."; > = 1.0;
uniform int EFX_HDR_OutputBitDepth < ui_category = "Debanding & Dithering"; ui_label = "Output Bit Depth"; ui_type = "combo"; ui_items = "Auto\06-bit\08-bit\010-bit\016-bit\0"; ui_tooltip = "Per-effect counterpart of the framework's 'Output bit depth' selector:\nAuto resolves through ReShade's runtime color-space macros (reported\nback-buffer depth, 10 bits on the HDR10 encodings, half an FP16\nmantissa step on scRGB); the manual entries override the detection.\nApplies only while 'Override Debanding & Dithering' is enabled."; > = 0;

uniform int EFX_HDR_Debug < ui_category = "Debug"; ui_label = "Debug View"; ui_type = "combo"; ui_items = "Normal\0Split Screen A/B\0Raw Effect\0Absolute Difference\0Signed Contribution\0Depth Buffer\0Implementation Identifier\0Auto-Exposure State\0Exposure & HDR Reconstruction\0HDR Recovery & Push\0Banding Detection\0Debanding Contribution\0Dithering Signal\0"; ui_tooltip = "Diagnostic views; 0-5 are the shared EchelonFX debug views (Normal,\nSplit Screen A/B against the framework-captured pristine frame, Raw\nEffect, Absolute Difference, Signed Contribution and the Depth Buffer\nlayer view). 6 identifies the active implementation by a color bar at\nthe bottom of the screen (amber = Guided Range Recovery, green =\nHighlight Expansion, rose = Adaptive Normalization). 7 shows the\nauto-exposure adaptation state, 8 the exposure-expanded input against\nthe normalized reconstruction, 9 the recovery/push/shadow\nclassification of the reconstruction. The tone-mapping, color-grading,\ngamut, LUT and film-look diagnostics live in the dedicated 'EchelonFX\n| Color Tone' effect. Views 10-12 show the shared Debanding &\nDithering diagnostics: 10 Banding Detection, 11 Debanding Contribution\nand 12 Dithering Signal. Debug views never modify settings or the\nnon-debug rendering path.";  ui_category_closed = 1;> = 0;

// One-pixel exposure statistics/adaptation state. All three textures remain
// unpooled per the resource policy (ExposureStatsTex is per-frame scratch
// rewritten by the ExposureStatistics pass; ExposureAdaptedTex and
// ExposureHistoryTex persist across frames for the adaptation loop).
texture2D EFX_HDR_ExposureStatsTex { Width = 1; Height = 1; Format = RGBA16F; };
texture2D EFX_HDR_ExposureAdaptedTex { Width = 1; Height = 1; Format = RGBA16F; };
texture2D EFX_HDR_ExposureHistoryTex < pooled = false; > { Width = 1; Height = 1; Format = RGBA16F; };
sampler2D EFX_HDR_ExposureStatsSampler { Texture = EFX_HDR_ExposureStatsTex; AddressU = CLAMP; AddressV = CLAMP; MinFilter = POINT; MagFilter = POINT; };
sampler2D EFX_HDR_ExposureAdaptedSampler { Texture = EFX_HDR_ExposureAdaptedTex; AddressU = CLAMP; AddressV = CLAMP; MinFilter = POINT; MagFilter = POINT; };
sampler2D EFX_HDR_ExposureHistorySampler { Texture = EFX_HDR_ExposureHistoryTex; AddressU = CLAMP; AddressV = CLAMP; MinFilter = POINT; MagFilter = POINT; };

// Adaptive Normalization statistics. The two 32x32 grids are pooled scratch
// (rebuilt every frame); the four 1x1 adapted/history textures persist across
// frames and are therefore never pooled (same policy as the exposure trio).
texture2D EFX_HDR_NormMinTex < pooled = true; > { Width = 32; Height = 32; Format = RGBA16F; };
texture2D EFX_HDR_NormMaxTex < pooled = true; > { Width = 32; Height = 32; Format = RGBA16F; };
texture2D EFX_HDR_NormAdaptedMinTex { Width = 1; Height = 1; Format = RGBA16F; };
texture2D EFX_HDR_NormAdaptedMaxTex { Width = 1; Height = 1; Format = RGBA16F; };
texture2D EFX_HDR_NormHistoryMinTex < pooled = false; > { Width = 1; Height = 1; Format = RGBA16F; };
texture2D EFX_HDR_NormHistoryMaxTex < pooled = false; > { Width = 1; Height = 1; Format = RGBA16F; };
sampler2D EFX_HDR_NormMinSampler { Texture = EFX_HDR_NormMinTex; AddressU = CLAMP; AddressV = CLAMP; MinFilter = POINT; MagFilter = POINT; };
sampler2D EFX_HDR_NormMaxSampler { Texture = EFX_HDR_NormMaxTex; AddressU = CLAMP; AddressV = CLAMP; MinFilter = POINT; MagFilter = POINT; };
sampler2D EFX_HDR_NormAdaptedMinSampler { Texture = EFX_HDR_NormAdaptedMinTex; AddressU = CLAMP; AddressV = CLAMP; MinFilter = POINT; MagFilter = POINT; };
sampler2D EFX_HDR_NormAdaptedMaxSampler { Texture = EFX_HDR_NormAdaptedMaxTex; AddressU = CLAMP; AddressV = CLAMP; MinFilter = POINT; MagFilter = POINT; };
sampler2D EFX_HDR_NormHistoryMinSampler { Texture = EFX_HDR_NormHistoryMinTex; AddressU = CLAMP; AddressV = CLAMP; MinFilter = POINT; MagFilter = POINT; };
sampler2D EFX_HDR_NormHistoryMaxSampler { Texture = EFX_HDR_NormHistoryMaxTex; AddressU = CLAMP; AddressV = CLAMP; MinFilter = POINT; MagFilter = POINT; };

// Half-resolution guided analysis for implementation 0 (Guided Range
// Recovery). The quality-scaled ring ladder (2/3/4/5 rings, 8 taps each) runs
// once per HALF-resolution texel instead of once per composite pixel - at
// Ultra that is a 4x reduction of the gather's full-resolution-equivalent
// cost. R = G = B store the ring mean (the pre-exposure neighborhood average
// with the ladder's 1/(1+ring) weights - the guided consumer scales it into
// the exposure-expanded domain), A stores the ring spread luma that
// drives the edge-aware guided weight. Transient per-frame data, pooled; the
// pass early-outs to a neutral record while another implementation is
// selected, so no other configuration pays for it.
texture EFX_HDR_GuidedBase < pooled = true; > { Width = (BUFFER_WIDTH + 1) / 2; Height = (BUFFER_HEIGHT + 1) / 2; Format = RGBA16F; };
sampler2D EFX_HDR_GuidedBaseSampler { Texture = EFX_HDR_GuidedBase; AddressU = CLAMP; AddressV = CLAMP; MinFilter = LINEAR; MagFilter = LINEAR; };

// Frame/epoch tagging math is shared with the Temporal effect through
// EchelonFX_Common.fxh (EFX_FrameTag / EFX_FrameEpoch); these wrappers keep the
// call sites readable and preserve the effect-local naming.
float EFX_HDR_CurrentExposureTag() { return EFX_FrameTag(EFX_HDR_FrameCount); }
int EFX_HDR_PreviousExposureFrame() { return EFX_PreviousFrameIndex(EFX_HDR_FrameCount); }
float EFX_HDR_PreviousExposureTag() { return EFX_FrameTag(EFX_HDR_PreviousExposureFrame()); }
float EFX_HDR_CurrentExposureEpoch() { return EFX_FrameEpoch(EFX_HDR_FrameCount); }
float EFX_HDR_PreviousExposureEpoch() { return EFX_FrameEpoch(EFX_HDR_PreviousExposureFrame()); }

// Frame-rate-independent adaptation lerp shared by both temporal systems (the
// documented frame-rate-independent exponential interpolation model, re-derived).
float EFX_HDR_AdaptationBlend(float rate)
{
    float dt = clamp(EFX_HDR_FrameTime / 1000.0, 1.0 / 240.0, 0.1);
    return 1.0 - exp(-max(rate, 0.01) * dt);
}

// ---------------------------------------------------------------------------
// Guided-analysis prepass (implementation 0). Half-resolution ring ladder:
// each texel stores the unexposed neighborhood's weighted ring mean (rgb) and
// the ring spread luma (a) that drives the edge-aware guided weight in the

// half-resolution PixelSize is compensated by the halved multiplier), so the
// analysis window is identical at every tier - only its evaluation density
// changed. Neutral output while another implementation is selected.
// ---------------------------------------------------------------------------
float4 EFX_HDR_GuidedBasePixel(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    if (EFX_HDR_Implementation != 0) return float4(0.0, 0.0, 0.0, 0.0);
    // Texels 0-2 are fetched as the uniform framework triplet in every kernel
    // pass (this pass consumes texel 2's quality and debug mode).
    float4 EFX_FW0 = EFX_Kernel_Texel(0);
    float4 EFX_FW1 = EFX_Kernel_Texel(1);
    float4 EFX_FW2 = EFX_Kernel_Texel(2);
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_HDR_FrameCount);
    const int debugMode = EFX_Kernel_Debug(EFX_HDR_Debug, EFX_FWActive, (int)EFX_FW2.a);
    // Strength/debug gate hoisted above the LocalAdaptation shortcut: the
    // explicitly-bypassed configuration (Strength 0, no debug 8/9) must not
    // pay the full-resolution color fetch per half-res texel that the
    // shortcut performs. The composite (this buffer's only consumer, through
    // Guided Recovery) carries the mirrored Strength gate, so skipping here
    // is bit-identical; the EFX_HDR_GuidedBase texture is pooled scratch
    // (rebuilt every frame, no temporal state), so the next frame Strength
    // > 0 restores the ring ladder fresh. (Distinct from the Norm statistics
    // passes, which carry temporal state and intentionally keep running at
    // Strength=0 to keep the adaptation history fresh - the documented
    // keep-alive contract.) At Ultra quality this saves up to 40 redundant
    // color fetches per half-res pixel on the explicit-bypass configuration.
    if (saturate(EFX_HDR_Strength) <= 0.0 && debugMode != 8 && debugMode != 9)
        return float4(0.0, 0.0, 0.0, 0.0);
    // Defog-domain consistency: while the composite's pre-conditioning is
    // active (Defog > 0 with the exposure stage enabled or Strength above
    // 0), the ring taps measure the SAME defogged domain the center carries

    // neighborhood statistics. The subtraction is the composite's exact
    // display-domain form (x - Defog * FogColor; IEEE x - 0 = x keeps the
    // defog-off configuration bit-identical - no clamping is introduced).
    const float3 defogSub = ((EFX_HDR_Defog > 0.0) && (EFX_HDR_UseExposure || saturate(EFX_HDR_Strength) > 0.0))
        ? EFX_HDR_Defog * EFX_HDR_FogColor : 0.0.xxx;
    // At LocalAdaptation = 0, baseStep = 0, so all ring
    // taps sample the same UV (the center). 16-40 redundant fetches per
    // half-res pixel (2-5 rings x 8 taps depending on quality tier). Skip
    // the ring loop entirely — the mean is the center, the spread is 0
    // (the documented pure per-pixel behavior at LocalAdaptation = 0).
    if (EFX_HDR_LocalAdaptation <= 0.0)
    {
        // Linear-light domain (the shared EFX_ToLinearHDR conversion; the
        // composite adds this mean into the linear exposed signal).
        float3 c = max(EFX_ToLinearHDR(EFX_SampleColor(uv).rgb - defogSub), 0.0);
        return float4(c, 0.0);
    }
    const int quality = EFX_Kernel_Quality(EFX_HDR_Quality, EFX_FWActive, (int)EFX_FW2.z, EFX_KERNEL_QUALITY);
    float rings = 2.0 + (float)quality; // 2/3/4/5 rings, 8 taps each
    // Half-resolution texels span 2x2 source pixels; the halved multiplier
    // keeps every ring at the exact physical extent the composite gather used.
    float2 baseStep = ReShade::PixelSize * (2.0 * max(EFX_HDR_LocalAdaptation, 0.0) * EFX_QualityScale(quality));
    float3 sum = 0.0.xxx;
    float weightSum = 0.0;
    float3 ringMin = float3(3.4e38, 3.4e38, 3.4e38);
    float3 ringMax = float3(-3.4e38, -3.4e38, -3.4e38);
    [unroll]
    for (int r = 0; r < 5; ++r)
    {
        if ((float)r < rings)
        {
            float ring = (float)r + 1.0;
            float w = 1.0 / (1.0 + ring);
            float2 st = baseStep * ring;
            // 8 taps per ring: 4 axial + 4 diagonal. The guarded unroll keeps
            // every skipped tier provably terminating (fxc X3511 rule).
            // Linear-light taps (see the LocalAdaptation-0 note above): the
            // stored mean joins the composite's linear recombination, so the
            // ring gather must measure the same domain the composite feeds

            float3 t0 = max(EFX_ToLinearHDR(EFX_SampleColor(uv + float2( st.x,  0.0)).rgb - defogSub), 0.0);
            float3 t1 = max(EFX_ToLinearHDR(EFX_SampleColor(uv + float2(-st.x,  0.0)).rgb - defogSub), 0.0);
            float3 t2 = max(EFX_ToLinearHDR(EFX_SampleColor(uv + float2( 0.0,  st.y)).rgb - defogSub), 0.0);
            float3 t3 = max(EFX_ToLinearHDR(EFX_SampleColor(uv + float2( 0.0, -st.y)).rgb - defogSub), 0.0);
            float3 t4 = max(EFX_ToLinearHDR(EFX_SampleColor(uv + float2( st.x,  st.y)).rgb - defogSub), 0.0);
            float3 t5 = max(EFX_ToLinearHDR(EFX_SampleColor(uv + float2(-st.x,  st.y)).rgb - defogSub), 0.0);
            float3 t6 = max(EFX_ToLinearHDR(EFX_SampleColor(uv + float2( st.x, -st.y)).rgb - defogSub), 0.0);
            float3 t7 = max(EFX_ToLinearHDR(EFX_SampleColor(uv + float2(-st.x, -st.y)).rgb - defogSub), 0.0);
            sum += (t0 + t1 + t2 + t3 + t4 + t5 + t6 + t7) * w;
            weightSum += 8.0 * w;
            ringMin = min(ringMin, min(min(t0, t1), min(min(t2, t3), min(min(t4, t5), min(t6, t7)))));
            ringMax = max(ringMax, max(max(t0, t1), max(max(t2, t3), max(max(t4, t5), max(t6, t7)))));
        }
    }
    // LocalAdaptation 0 collapses every ring onto the pixel itself: the mean
    // degenerates to the unexposed center and the spread to exactly 0, so the
    // guided weight opens fully and the base follows the stored mean - the
    // documented pure per-pixel processing. (The ladder always evaluates at
    // least two rings, so the min/max bounds always hold real tap values.)
    float3 ringMean = sum / max(weightSum, EFX_EPSILON);
    float spread = EFX_Luma(ringMax - ringMin);
    return float4(max(ringMean, 0.0), spread);
}

// ---------------------------------------------------------------------------
// HDR implementation 0: Guided Range Recovery. Edge-aware guided base of the
// expanded signal via the half-resolution guided-analysis pass (ring mean +
// spread, bilinearly reconstructed), log base/detail split, SRS-style
// highlight reflectance gain against the scene mean, and a shadow-weighted
// virtual-exposure lift. Chroma ratio preserved; the ratio is clamped to the
// Dynamic range ceiling.
// SOTA: the entire reconstruction operates in linear-light (the composite
// converts the exposed signal to linear before invoking this function). The
// log2/exp2 math, the sqrt reflectance ratio and the smoothstep shadow mask
// are all physically correct in linear light (log of linear radiance, ratio
// of linear luminances); the shipped sRGB-domain form applied the same
// math to gamma-encoded values, which compressed the log detail's dynamic
// range (log2 of sRGB luma is not the same as log2 of linear luma - the
// gamma curve pre-compresses the log range) and shifted the SRS ratio's
// perceptual midpoint. The linear form resolves the full dynamic range the
// scene carries and places the SRS knee at the perceptually correct
// highlight ratio.
// ---------------------------------------------------------------------------
float3 EFX_HDR_GuidedRecovery(float3 x, float2 uv, int quality, float meanL, float exposure)
{
    float lumaC = max(EFX_Luma(x), 1.0e-5);
    // The GuidedBase pass ran the quality-scaled ring ladder at half
    // resolution: reconstruct the guided neighborhood mean by recombining the
    // stored ring mean with the exposed center through the same per-quality

    // tap, center weight 1). The ladder weight sum is pure ALU - the gather's
    // fetch cost is one bilinear tap at every tier. The stored ring mean is
    // PRE-exposure (the GuidedBase pass reads the raw frame); it scales by
    // the same exposure the center carries so both sides of the recombination

    // the guided anchor by the exposure stops).
    float4 analysis = tex2Dlod(EFX_HDR_GuidedBaseSampler, float4(EFX_ClampUV(uv), 0.0, 0.0));
    float rings = 2.0 + (float)quality; // 2/3/4/5 rings, 8 taps each
    float ringWeight = 0.0;
    [unroll]
    for (int r = 0; r < 5; ++r)
    {
        if ((float)r < rings) ringWeight += 8.0 / (1.0 + ((float)r + 1.0));
    }
    float3 meanC = (analysis.rgb * exposure * ringWeight + x) / max(ringWeight + 1.0, EFX_EPSILON);
    // Edge-aware guided weight from the stored ring spread (a = var/(var+eps)
    // model): flat regions trust the local mean, structured regions keep the
    // center.
    float spread = max(analysis.a, 0.0);
    // (lumaC is floored at 1.0e-5 above, so lumaC + 0.25 is always > 0.25 -

    float contrast = saturate(spread / (lumaC + 0.25));
    float eps = lerp(0.02, 2.0e-4, saturate(EFX_HDR_DetailPreservation));
    float guided = (contrast * contrast) / max(contrast * contrast + eps * 8.0, EFX_EPSILON);
    // 'anchorLuma' avoids the HLSL-reserved word 'base' (fxc rejects it as an
    // identifier even though ReShade's own parser accepts it).
    float anchorLuma = max(lerp(EFX_Luma(meanC), lumaC, guided), 1.0e-5);
    // Log base/detail split; SRS-style highlight reflectance gain against the
    // scene mean (measured by the shared exposure statistics, expanded domain).
    // SOTA: the SRS gain uses a smooth ACES-style compression to its ceiling
    // (4.0) instead of the shipped hard min(ratio, 4.0) clamp. The hard
    // clamp produced a visible discontinuity at ratio = 4 (highlights at
    // exactly 4x the scene mean snapped from a sqrt gain to the flat
    // ceiling); the smooth form `4 * ratio / (4 + ratio)` (Reinhard
    // asymptote to 4) transitions to the ceiling without a visible seam.
    // Bit-identical to the default form at ratio = 0 (srs = 0); the
    // smooth form is slightly lower than the linear sqrt in the knee region
    // (1 < ratio < 4), which is the SOTA compression characteristic.
    float logDetail = log2(lumaC + 1.0e-4) - log2(anchorLuma + 1.0e-4);
    float srsRatio = sqrt(lumaC / max(meanL, 1.0e-4));
    float srs = (4.0 * srsRatio) / max(4.0 + srsRatio, EFX_EPSILON);
    logDetail *= lerp(1.0, srs, saturate(EFX_HDR_HighlightRecovery));
    // Shadow-weighted virtual-exposure lift, spanned by the Dynamic range.
    float shadowMask = 1.0 - smoothstep(0.0, EFX_HDR_ShadowCeiling, anchorLuma);
    float liftStops = saturate(EFX_HDR_ShadowRecovery) * min(1.0 + 0.05 * EFX_HDR_DynamicRange, 4.0) * 0.5;
    // The Intensity drive is clamped below at 0 (negative values would push
    // the reconstruction backward) but deliberately left unclamped above 1 so
    // the documented 0..2 slider range is reachable.
    float detailGain = 1.0 + max(EFX_HDR_Intensity, 0.0) * 0.5;
    float newLuma = anchorLuma * exp2(shadowMask * liftStops) * exp2(logDetail * detailGain);
    float ratio = newLuma / max(lumaC, EFX_EPSILON);
    ratio = clamp(ratio, 1.0 / max(EFX_HDR_DynamicRange, 1.0), max(EFX_HDR_DynamicRange, 1.0));
    return x * ratio;
}

// ---------------------------------------------------------------------------
// HDR implementation 1: Highlight Expansion. Inverse extended-Reinhard into
// real headroom with a quality-scaled local-peak detail cap and chroma ratio
// preserved. Pure expansion: a downstream tone operator (the dedicated
// 'EchelonFX | Color Tone' effect, ordered after this one) maps the result
// back for display (documented pairing; without one values clip).
// ---------------------------------------------------------------------------
float3 EFX_HDR_ExpandHighlights(float3 x, float2 uv, int quality, float exposure)
{
    float lumaC = max(EFX_Luma(x), 1.0e-5);
    // The peak taps measure the neighborhood in the SAME domain as the
    // center: the center luma is the LINEAR exposed signal (x), so the raw
    // back-buffer taps convert through the shared EFX_ToLinearHDR (identity

    // taps compared display-encoded luma against linear luma - the cap was
    // inflated ~2x at midtones on LDR buffers (encoded 0.5 ~ linear 0.21)
    // and ignored the exposure scale entirely.
    // The exposure factor arrives as a parameter (the composite's already-
    // resolved value - the identical chain: manual exposure + the fresh
    // adaptation's clamped compensated stops, then the shared
    // StopsToExposure solve), so the taps sit in exactly the center's
    // domain without re-fetching the 1x1 adaptation texel the composite
    // already read and re-resolving the clamp chain per pixel.
    // Defog-domain consistency: while the composite's pre-conditioning is
    // active (the same gate the Guided ring uses), the peak taps measure

    // peaks the defogged center no longer carried. IEEE x - 0 = x keeps the
    // defog-off configuration bit-identical.
    const float3 defogSub = ((EFX_HDR_Defog > 0.0) && (EFX_HDR_UseExposure || saturate(EFX_HDR_Strength) > 0.0))
        ? EFX_HDR_Defog * EFX_HDR_FogColor : 0.0.xxx;
#define EFX_HDR_PEAK_TAP(offset_) \
    max(peak, EFX_Luma(EFX_ToLinearHDR(EFX_SampleColor(uv + (offset_)).rgb - defogSub)) * exposure)
    float headroom = max(EFX_HDR_DynamicRange, 1.0);
    // Inverse extended-Reinhard: l -> l/(1-l) clamped to the headroom ceiling.
    float expanded = lumaC / max(1.0 - min(lumaC, 0.995), 1.0 / headroom);
    // Shadow pre-lift before the expansion.
    float shadowMask = 1.0 - smoothstep(0.0, EFX_HDR_ShadowCeiling, lumaC);
    expanded *= 1.0 + saturate(EFX_HDR_ShadowRecovery) * shadowMask * 0.5;
    // Local-peak detail cap (quality ladder: 0/4/8/12 taps). The expansion may
    // never push a pixel past what its neighborhood justifies.
    float peak = lumaC;
    if (quality >= 1)
    {
        float2 px = ReShade::PixelSize;
        peak = EFX_HDR_PEAK_TAP(float2(px.x, 0.0));
        peak = EFX_HDR_PEAK_TAP(float2(-px.x, 0.0));
        peak = EFX_HDR_PEAK_TAP(float2(0.0, px.y));
        peak = EFX_HDR_PEAK_TAP(float2(0.0, -px.y));
    }
    if (quality >= 2)
    {
        float2 px = ReShade::PixelSize;
        peak = EFX_HDR_PEAK_TAP(px);
        peak = EFX_HDR_PEAK_TAP(float2(-px.x, px.y));
        peak = EFX_HDR_PEAK_TAP(float2(px.x, -px.y));
        peak = EFX_HDR_PEAK_TAP(-px);
    }
    if (quality >= 3)
    {
        float2 px = ReShade::PixelSize * 2.0;
        peak = EFX_HDR_PEAK_TAP(float2(px.x, 0.0));
        peak = EFX_HDR_PEAK_TAP(float2(-px.x, 0.0));
        peak = EFX_HDR_PEAK_TAP(float2(0.0, px.y));
        peak = EFX_HDR_PEAK_TAP(float2(0.0, -px.y));
    }
#undef EFX_HDR_PEAK_TAP
    float f = expanded / lumaC;                  // >= 1: the expansion factor
    float cap = max(peak / lumaC, 1.0);          // neighborhood headroom
    // Highlight recovery concentrates the push above the midtones.
    float hiWeight = lerp(1.0, smoothstep(0.25, 0.75, lumaC), saturate(EFX_HDR_HighlightRecovery));
    f = 1.0 + (f - 1.0) * hiWeight * max(EFX_HDR_Intensity, 0.0);
    // The neighborhood-headroom promise ("expanded pixels never exceed their
    // neighborhood's own headroom") must hold after every shaping term: the

    // final factor back above the cap it had just been held to. With
    // Intensity <= 1 the rescale only shrinks f (hiWeight <= 1), so the cap
    // lands identically either way - bit-identical at the defaults and at
    // every Intensity <= 1; at Intensity > 1 the cap is now actually enforced.
    // SOTA: the hard min(f, cap) is replaced by a smooth Gaussian rolloff
    // above the cap. The hard clamp produced a visible discontinuity at
    // f = cap (highlights at exactly the neighborhood headroom snapped from
    // their expansion factor to the cap); the smooth form `f - overCap *
    // (1 - exp(-overCap/sigma))` transitions from the expansion factor to
    // the cap asymptotically (Gaussian decay of the overage), eliminating
    // the visible seam while still respecting the neighborhood-headroom
    // promise (f approaches cap from above, never exceeding it by more
    // than a soft-knee overage that decays exponentially). Below the cap
    // (overCap = 0) the form is bit-identical to f (the in-domain case).
    float overCap = max(f - cap, 0.0);
    float capSigma = max(cap * 0.25, 1.0e-3);
    float smoothCap = f - overCap * (1.0 - exp(-overCap / capSigma));
    f = lerp(f, min(f, smoothCap), saturate(EFX_HDR_DetailPreservation));
    return x * max(f, 1.0);
}

// ---------------------------------------------------------------------------
// HDR implementation 2: Adaptive Normalization. Global measured-bounds levels
// correction (concepts from the levels-correction lineage, re-derived). The
// statistics passes measure per-channel min/max; this apply step runs in the
// composite on the exposure-expanded signal (the measured bounds scale by
// the same exposure). Global by design: Local adaptation is neutral here
// (documented).
// ---------------------------------------------------------------------------
float3 EFX_HDR_AdaptiveNormalization(float3 x, float exposure)
{
    float4 nmin = tex2Dlod(EFX_HDR_NormAdaptedMinSampler, float4(0.5, 0.5, 0.0, 0.0));
    float4 nmax = tex2Dlod(EFX_HDR_NormAdaptedMaxSampler, float4(0.5, 0.5, 0.0, 0.0));
    // The adapted bounds are already clamped at the NormAdapt{Min,Max}PS stage
    // (current = clamp(current, 0, 1) for the min, clamp(current, 0, 64) for
    // the max), so the apply-step clamps below were redundant. The multiplication
    // by `exposure` (a positive scalar) preserves the [0, 1] / [0, 64] range.
    float3 mn = nmin.rgb * exposure; // stats measured pre-exposure, already [0,1]
    float3 mx = nmax.rgb * exposure; // already [0,64]
    // Detail preservation softens the measured bounds toward the identity.
    float soft = saturate(EFX_HDR_DetailPreservation) * 0.75;
    mn *= 1.0 - soft;
    mx = 1.0 + (mx - 1.0) * (1.0 - soft);
    float3 span = max(mx - mn, float3(0.05, 0.05, 0.05));
    float3 stretched = saturate((x - mn) / span);
    // Highlight ratio preservation (the levels-correction whitepoint-respect
    // lineage, re-derived): the input is divided by the average measured
    // maximum, preserving the ratio of each value to the scene's peak -
    // highlights above the measured max keep their relative headroom instead
    // of being clipped to the stretched ceiling. The blackpoint form below
    // lifts shadows by adding the measured minimum back. Both compose with
    // the stretched levels baseline.
    float mxAvg = max(dot(mx, float3(1.0, 1.0, 1.0) / 3.0), 1.0e-3);
    float mnAvg = saturate(dot(mn, float3(1.0, 1.0, 1.0) / 3.0));
    float3 corrected = lerp(stretched, x / mxAvg, saturate(EFX_HDR_HighlightRecovery));
    corrected = lerp(corrected, x * (1.0 - mnAvg) + mnAvg, saturate(EFX_HDR_ShadowRecovery) * 0.5);
    // Measured-midtone cast correction (the levels-correction lineage, re-derived;
    // the Midtone Correction dial): the scene's measured midpoint (the average of
    // the raw per-channel dark/light bounds) carries a color cast - subtract
    // it weighted by midtone-ness (1 at mid-gray, 0 at the extremes) with the
    // removed bias's luma re-added (respect luma), so the correction de-tints
    // without dimming. Measured from the RAW pre-exposure bounds (before the
    // Detail-preservation softening), scaled by the exposure like every
    // measured bound; 0 (the default) keeps the default form bit-identical.
    float midScale = saturate(EFX_HDR_MidtoneCorrection);
    if (midScale > 0.0)
    {
        float3 midC = (clamp(nmin.rgb, 0.0, 1.0) + clamp(nmax.rgb, 0.0, 64.0)) * 0.5 * exposure;
        float3 midBias = (midC - EFX_Luma(midC)) * midScale;
        float midtness = 1.0 - abs(2.0 * saturate(dot(corrected, float3(1.0, 1.0, 1.0) / 3.0)) - 1.0);
        corrected += (EFX_Luma(midBias) - midBias) * midtness;
    }
    return lerp(x, saturate(corrected), max(EFX_HDR_Intensity, 0.0));
}

// ---------------------------------------------------------------------------
// Exposure prepasses. The statistics grid is quality-scaled (8/10/12/14
// samples per side); the temporal adaptation and history store are unchanged
// in behavior and cost (one 8x8..14x14 and two 1x1 fragments per frame).
// ---------------------------------------------------------------------------
float4 EFX_HDR_ExposureStatistics(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    // Texels 0-2 are fetched as the uniform framework triplet in every kernel
    // pass (this pass consumes texel 2's quality only).
    float4 EFX_FW0 = EFX_Kernel_Texel(0);
    float4 EFX_FW1 = EFX_Kernel_Texel(1);
    float4 EFX_FW2 = EFX_Kernel_Texel(2);
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_HDR_FrameCount);
    const int quality = EFX_Kernel_Quality(EFX_HDR_Quality, EFX_FWActive, (int)EFX_FW2.z, EFX_KERNEL_QUALITY);
    const int debugMode = EFX_Kernel_Debug(EFX_HDR_Debug, EFX_FWActive, (int)EFX_FW2.a);
    // Metering bypass: the quality-scaled grid only runs while a consumer
    // exists (an active exposure stage with auto exposure on, the guided
    // scene mean of the reconstruction implementation - whose composite
    // consumer carries the Strength/debug-8/9 activity gate the GuidedBase
    // pass mirrors exactly, so the grid no longer runs for an inert guided
    // stage - or one of the exposure-dependent diagnostics). Highlight
    // Expansion (implementation 1) consumes no scene statistics, so it does
    // not require the grid. Otherwise the pass early-outs and
    // carries the adapted history forward: the 1x1 adaptation pair keeps
    // re-tagging that value, so the temporal state stays alive and fresh and
    // enabling the stage later resumes from the last measured exposure
    // instead of re-adapting from scratch.
    bool statsNeeded = (EFX_HDR_UseExposure && EFX_HDR_UseAutoExposure)
                       || (EFX_HDR_Implementation == 0 && (saturate(EFX_HDR_Strength) > 0.0 || debugMode == 8 || debugMode == 9))
                       || debugMode == 7 || debugMode == 8 || debugMode == 9;
    if (!statsNeeded)
        return tex2D(EFX_HDR_ExposureHistorySampler, float2(0.5, 0.5));
    // Metering grid: 8/10/12/14 samples per side for quality 0-3. The grid is
    // hard-bounded to the 16x16 loop structure below so a hand-edited
    // out-of-contract quality value (ReShade clamps UI selections, not preset
    // files) stays internally consistent - sample count and divisor always
    // agree - instead of under-scaling the mean and biasing auto exposure.
    const int grid = min(8 + 2 * max(quality, 0), 16);
    // Center-weighted metering (the focal-metering control lineage, re-derived): each tap is weighted by an aspect-corrected radial
    // falloff about the metering center, and the mean divides by the weight
    // sum. At metering weight 0 every tap weight resolves to exactly 1.0, so
    // the weighted mean is bit-identical to the default full-frame mean.
    // SOTA Low-Key Bias (the percentile-key lineage): additionally
    // downweights bright taps via a Gaussian on the luma, approximating the
    // scene's lower-percentile key (more robust to bright outliers like sky
    // and sun, which would otherwise dominate the plain log-mean and pull
    // the adapted exposure too dark). At Low-Key Bias 0 the luma weight is
    // 1.0 (bit-identical to the default plain log-mean).
    const float meterWeight = saturate(EFX_HDR_MeteringWeight);
    const float lowKeyBias = saturate(EFX_HDR_LowKeyBias);
    // Tier 2 split metering constants (the shared percentile-band core's
    // anchor and band reaches): the shadow band fades in below the 18%
    // middle-gray anchor across ~1 stop of luma (0.12), the highlight band
    // rises above the anchor through the upper midtones (0.32, ~1.9 stops).
    static const float EFX_HDR_SPLIT_ANCHOR = 0.18;
    static const float EFX_HDR_SPLIT_SHADOW_REACH = 0.12;
    static const float EFX_HDR_SPLIT_HIGHLIGHT_REACH = 0.32;
    const float splitWeight = saturate(EFX_HDR_SplitMetering);
    float shadowKeySum = 0.0;
    float shadowWeightSum = 0.0;
    float highlightKeySum = 0.0;
    float highlightWeightSum = 0.0;
    float logSum = 0.0;
    float weightSum = 0.0;
    [unroll]
    for (int y = 0; y < 16; ++y)
    {
        if (y < grid)
        {
            [unroll]
            for (int x = 0; x < 16; ++x)
            {
                if (x < grid)
                {
                    float2 sampleUV = (float2((float)x, (float)y) + 0.5) / float(grid);
                    // Linear-light metering (the shared EFX_ToLinearHDR
                    // conversion; identity on scRGB/HDR10 buffers): the key
                    // and the adapted geometric mean must live in the same
                    // domain the composite's linear-light comparisons consume.
                    float3 c = max(EFX_ToLinearHDR(EFX_SampleColor(sampleUV).rgb), 0.0);
                    float2 offset = sampleUV - clamp(EFX_HDR_MeteringCenter, 0.0, 1.0);
                    offset.x *= (float)BUFFER_WIDTH / (float)BUFFER_HEIGHT;
                    float tapWeight = lerp(1.0, exp(-3.0 * dot(offset, offset)), meterWeight);
                    // SOTA: Gaussian low-key weight on the luma (sigma 0.15
                    // so a luma-1 tap gets exp(-1/0.15) ~ 0.0013 weight -
                    // effectively excluded - at the full bias, halving at
                    // luma ~0.1: exp(-0.1/0.15) ~ 0.51).
                    float lumaTap = saturate(EFX_Luma(c));
                    tapWeight *= lerp(1.0, exp(-lumaTap / 0.15), lowKeyBias);
                    weightSum += tapWeight;
                    logSum += tapWeight * log2(max(EFX_Luma(c), 1.0e-4));
                    // Tier 2 wiring: the split-metering band accumulators
                    // (the shared EFX_Meter_HighlightBand / EFX_Meter_ShadowBand
                    // percentile bands and the EFX_Meter_LogKey log-key domain).
                    // Zero extra fetches (the tap color and luma are already in
                    // register); the accumulators are dead values at the default
                    // dial (bit-identical output) and the uniform-coherent gate
                    // keeps their arithmetic out of the disabled path.
                    if (splitWeight > 0.0)
                    {
                        float tapKey = EFX_Meter_LogKey(lumaTap);
                        float shadowTapW = tapWeight * EFX_Meter_ShadowBand(lumaTap, EFX_HDR_SPLIT_ANCHOR, EFX_HDR_SPLIT_SHADOW_REACH);
                        float highlightTapW = tapWeight * EFX_Meter_HighlightBand(lumaTap, EFX_HDR_SPLIT_ANCHOR, EFX_HDR_SPLIT_HIGHLIGHT_REACH);
                        shadowKeySum += shadowTapW * tapKey;
                        shadowWeightSum += shadowTapW;
                        highlightKeySum += highlightTapW * tapKey;
                        highlightWeightSum += highlightTapW;
                    }
                }
            }
        }
    }
    float meanLogLuma = logSum / max(weightSum, 1.0e-6);
    // Tier 2 wiring: the split-metering blend (opt-in). The two band-weighted
    // key means (the shadow percentile band and the highlight percentile band
    // around the 18% anchor) average into the split key; a band with no
    // accumulating weight (an all-bright or all-dark frame) is skipped so an
    // empty band cannot poison the blend. The split key converts back into
    // the plain log-mean's domain (+log2(0.18)) before the blend. 0 (the
    // default) is bit-identical.
    if (splitWeight > 0.0)
    {
        float splitKey = 0.0;
        float splitCount = 0.0;
        if (shadowWeightSum > 1.0e-4) { splitKey += shadowKeySum / shadowWeightSum; splitCount += 1.0; }
        if (highlightWeightSum > 1.0e-4) { splitKey += highlightKeySum / highlightWeightSum; splitCount += 1.0; }
        if (splitCount > 0.0)
            meanLogLuma = lerp(meanLogLuma, splitKey / splitCount + log2(0.18), splitWeight);
    }
    // Tier 2 wiring: the key-to-stops solve routes through the shared
    // EFX_Meter_KeyToStops core - sceneKey is the metered frame's key in the
    // shared EFX_Meter_LogKey domain (0 = the 18% anchor, +1 = one stop
    // brighter) and the anchor target key is 0, so the stops the adaptation
    // converges toward are exactly the shared solve's answer (bit-identical
    // to the shipped log2(0.18) - meanLogLuma form).
    float sceneKey = meanLogLuma - log2(0.18);
    float targetStops = clamp(EFX_Meter_KeyToStops(0.0, sceneKey), -4.0, 4.0);
    return float4(targetStops, exp2(meanLogLuma), 0.0, 1.0);
}

float4 EFX_HDR_AdaptExposure(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    float4 stats = tex2Dlod(EFX_HDR_ExposureStatsSampler, float4(0.5, 0.5, 0.0, 0.0));
    float4 prev = tex2Dlod(EFX_HDR_ExposureHistorySampler, float4(0.5, 0.5, 0.0, 0.0));
    bool valid = EFX_HDR_FrameCount > 0 && !EFX_HDR_ResetExposure &&
                 abs(prev.a - EFX_HDR_PreviousExposureTag()) < 0.25 &&
                 abs(prev.b - EFX_HDR_PreviousExposureEpoch()) < 0.25;
    // Stats.r = targetStops = log2(0.18) - meanLogLuma
    // moves INVERSELY to scene brightness (brighter scene -> meanLogLuma up

    // SpeedDown when stats.r < prev.r (scene brightening) — the OPPOSITE of
    // the documented "SpeedUp when the scene grows brighter" (the Adaptation
    // Speed tooltip in the Exposure group) and the conventional
    // faster-on-brighten/slower-on-darken asymmetry. The NormAdapt path (the
    // EFX_HDR_NormAdapt* reduce passes) is correctly oriented (its `current`
    // moves WITH scene brightness). Swapped to match.
    // When PupilResponse > 0, the symmetric SpeedUp/SpeedDown
    // pair is replaced by an asymmetric logarithmic pupil-response curve —
    // the contraction rate (bright-side, ~0.1s real-eye pupil contraction)
    // lerps from ExposureSpeedUp toward 10.0, and the dilation rate (dark-side,
    // ~2.5s real-eye pupil dilation) lerps from ExposureSpeedDown toward 0.4.
    // stats.r < prev.r = scene brightening = contraction case (matches the
    // existing SpeedUp orientation); stats.r >= prev.r = scene darkening =
    // dilation case (matches the existing SpeedDown orientation). At
    // PupilResponse == 0 the contraction/dilation rates collapse to the raw
    // slider values, so the ternary below is bit-identical to the default
    // form (lerp(prev, stats, EFX_HDR_AdaptationBlend(standardRate))).
    float pupil = saturate(EFX_HDR_PupilResponse);
    // Base orientation SpeedUp when the scene brightens - stats.r =
    // targetStops moves inversely to brightness, so stats.r < prev.r IS the

    // produced the pumping the tooltip warns against.
    float rate = (stats.r < prev.r) ? EFX_HDR_ExposureSpeedUp : EFX_HDR_ExposureSpeedDown;
    // The contraction rate lerps from the bright-side
    // baseline toward 10.0 (~0.1s real-eye pupil contraction) and the dilation
    // rate from the dark-side baseline toward 0.4 (~2.5s pupil dilation). At
    // PupilResponse == 0 both lerps are identity, so the base ternary stands.
    rate = (stats.r < prev.r) ? lerp(rate, 10.0, pupil)
                              : lerp(rate, 0.4, pupil);
    // Freeze Adaptation: while checked (and the history is valid) the stored
    // state holds instead of converging toward the measured target - the
    // return still re-tags, so the keep-alive state machine stays alive and
    // unchecking resumes seamlessly. The invalid path (reset/first frame)
    // must still seed, so the freeze applies only to the valid branch.
    float adapted;
    if (!valid)
        adapted = stats.r;
    else if (EFX_HDR_FreezeAdaptation)
        adapted = prev.r;
    else
        adapted = lerp(prev.r, stats.r, EFX_HDR_AdaptationBlend(rate));
    return float4(adapted, stats.g, EFX_HDR_CurrentExposureEpoch(), EFX_HDR_CurrentExposureTag());
}

float4 EFX_HDR_StoreExposureHistory(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    return tex2Dlod(EFX_HDR_ExposureAdaptedSampler, float4(0.5, 0.5, 0.0, 0.0));
}

// ---------------------------------------------------------------------------
// Adaptive Normalization statistics: two 32x32 per-channel min/max passes
// (quality-scaled 1/2/3/4 taps per cell side = 1/4/9/16 taps per cell), then
// the temporal 1x1 adaptation pair and the history store pair. Both statistics
// passes early-out to the identity bounds while the implementation is
// inactive, so the adaptation state stays alive and sane for the switch.
// ---------------------------------------------------------------------------
float4 EFX_HDR_NormMinPS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    // Uniform framework triplet (this pass consumes texel 2's quality only).
    float4 EFX_FW0 = EFX_Kernel_Texel(0);
    float4 EFX_FW1 = EFX_Kernel_Texel(1);
    float4 EFX_FW2 = EFX_Kernel_Texel(2);
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_HDR_FrameCount);
    const int quality = EFX_Kernel_Quality(EFX_HDR_Quality, EFX_FWActive, (int)EFX_FW2.z, EFX_KERNEL_QUALITY);
    if (EFX_HDR_Implementation != 2) return float4(0.0, 0.0, 0.0, 1.0); // identity min
    // taps is hard-bounded below at 1 so hand-edited out-of-contract quality
    // values (e.g. a preset storing -1) keep a valid cell divisor and a
    // non-degenerate neighborhood, mirroring the metering-grid bound; every
    // in-contract value (0-3) resolves identically.
    const int taps = 1 + max(quality, 0);
    float2 cell = floor(uv * 32.0);
    float3 acc = float3(1000.0, 1000.0, 1000.0);
    [unroll]
    for (int ty = 0; ty < 4; ++ty)
    {
        if (ty < taps)
        {
            [unroll]
            for (int tx = 0; tx < 4; ++tx)
            {
                if (tx < taps)
                {
                    float2 cellUV = (cell + (float2((float)tx, (float)ty) + 0.5) / float(taps)) / 32.0;
                    // Linear-light domain (the shared EFX_ToLinearHDR
                    // contract): the Adaptive Normalization apply step
                    // stretches the LINEAR pre-exposure signal against these
                    // bounds (the composite routes it through
                    // EFX_ToLinearHDR), so the stats must measure the same
                    // domain - the metering grid and the GuidedBase taps

                    // shifted every non-endpoint bound (display 0.5 measured
                    // as 0.5 linear instead of 0.217) crushing mid-tones
                    // toward black on sRGB buffers. Identity on scRGB/HDR10
                    // (the pair is the identity there), so HDR10 measurements
                    // are unchanged.
                    acc = min(acc, max(EFX_ToLinearHDR(EFX_SampleColor(cellUV).rgb), 0.0));
                }
            }
        }
    }
    return float4(acc, 1.0);
}

float4 EFX_HDR_NormMaxPS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    // Uniform framework triplet (this pass consumes texel 2's quality only).
    float4 EFX_FW0 = EFX_Kernel_Texel(0);
    float4 EFX_FW1 = EFX_Kernel_Texel(1);
    float4 EFX_FW2 = EFX_Kernel_Texel(2);
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_HDR_FrameCount);
    const int quality = EFX_Kernel_Quality(EFX_HDR_Quality, EFX_FWActive, (int)EFX_FW2.z, EFX_KERNEL_QUALITY);
    if (EFX_HDR_Implementation != 2) return float4(1.0, 1.0, 1.0, 1.0); // identity max
    // Same lower bound as the min pass above (hand-edited quality guard).
    const int taps = 1 + max(quality, 0);
    float2 cell = floor(uv * 32.0);
    float3 acc = float3(0.0, 0.0, 0.0);
    [unroll]
    for (int ty = 0; ty < 4; ++ty)
    {
        if (ty < taps)
        {
            [unroll]
            for (int tx = 0; tx < 4; ++tx)
            {
                if (tx < taps)
                {
                    float2 cellUV = (cell + (float2((float)tx, (float)ty) + 0.5) / float(taps)) / 32.0;
                    // Linear-light domain (see the min pass above): the
                    // apply step's bounds are consumed against the linear
                    // pre-exposure signal, so the max statistics measure the
                    // same domain.
                    acc = max(acc, max(EFX_ToLinearHDR(EFX_SampleColor(cellUV).rgb), 0.0));
                }
            }
        }
    }
    return float4(acc, 1.0);
}

// The 1x1 reduce+adapt passes fold the 32x32 grid into the temporal state in
// one dynamic loop (tex2Dlod stays legal inside varying-iteration loops). The
// tag-only validity check carries a documented 1/2047 stale-tick risk if the
// effect was disabled for an exact tag period; the state self-corrects within
// one adaptation step and the exposure state keeps its full tag+epoch guard.
// Identity-bounds fast path: while implementation 2 is inactive the two
// statistics passes early-out to the CONSTANT identity bounds (min 0 / max
// 1), so folding all 1024 cells can only ever reproduce that constant. The
// fold is skipped in that state - zero texture samples instead of 2 x 1024
// per frame for output nothing consumes (the adapted bounds are read only by
// EFX_HDR_AdaptiveNormalization, which runs for implementation 2 alone). The
// adapted value then keeps its last measured bounds re-tagged through the
// disabled window, so re-enabling implementation 2 resumes adaptation from
// the last real measurement exactly like the exposure prepass's documented
// keep-alive behavior, instead of resuming from bounds that drifted toward
// the identity while the stage was off.
float4 EFX_HDR_NormAdaptMinPS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    // Motion-Reprojected History Opportunity: the AdaptNorm histories store
    // previous-frame values at the same UV (the 1x1 reduce at (0.5, 0.5)),
    // which smears on camera motion. Reprojecting through motion vectors
    // before storing would remove the visible lag smear during pans. The
    // history textures are 1x1 (the reduce folds the full 32x32 grid into
    // a single value), so a per-pixel reproject would require widening the
    // history to screen-resolution; the benefit is a stable AdaptNorm under
    // camera motion instead of a frame's-late converge.
    float4 prev = tex2Dlod(EFX_HDR_NormHistoryMinSampler, float4(0.5, 0.5, 0.0, 0.0));

    // its hidden toggle: the 1x1 history sampler returns the same texel at
    // every UV, so the reproject path could not change the output - it only
    // paid a motion fetch plus a re-sample per statistics pass. The
    // histories stay stored at the same UV, bit-identical.)
    bool valid = EFX_HDR_FrameCount > 0 && !EFX_HDR_ResetExposure &&
                 abs(prev.a - EFX_HDR_PreviousExposureTag()) < 0.25;
    float3 current;
    if (EFX_HDR_Implementation == 2)
    {
        current = float3(1000.0, 1000.0, 1000.0);
        [loop]
        for (int y = 0; y < 32; ++y)
        {
            [loop]
            for (int x = 0; x < 32; ++x)
            {
                float2 sampleUV = (float2((float)x, (float)y) + 0.5) / 32.0;
                current = min(current, tex2Dlod(EFX_HDR_NormMinSampler, float4(sampleUV, 0.0, 0.0)).rgb);
            }
        }
    }
    else if (valid)
    {
        // Documented keep-alive: while implementation 2 is inactive, the last
        // adapted bounds are held and re-tagged instead of drifting toward
        // the identity bounds the stats passes early-out to - re-enabling
        // implementation 2 resumes adaptation from the last real measurement,
        // exactly like the exposure prepass's keep-alive behavior.
        current = prev.rgb;
    }
    else
    {
        current = float3(0.0, 0.0, 0.0); // identity baseline (reset or first frame)
    }
    current = clamp(current, 0.0, 1.0);
    float rate = (dot(current, float3(1.0, 1.0, 1.0)) > dot(prev.rgb, float3(1.0, 1.0, 1.0)))
        ? EFX_HDR_ExposureSpeedUp : EFX_HDR_ExposureSpeedDown;
    // Freeze Adaptation: same contract as the exposure adaptation above -
    // hold the last adapted bounds while checked (re-tagged), seed when
    // invalid, converge otherwise.
    float3 adaptedC;
    if (!valid)
        adaptedC = current;
    else if (EFX_HDR_FreezeAdaptation)
        adaptedC = prev.rgb;
    else
        adaptedC = lerp(prev.rgb, current, EFX_HDR_AdaptationBlend(rate));
    return float4(adaptedC, EFX_HDR_CurrentExposureTag());
}

float4 EFX_HDR_NormAdaptMaxPS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    float4 prev = tex2Dlod(EFX_HDR_NormHistoryMaxSampler, float4(0.5, 0.5, 0.0, 0.0));

    // its hidden toggle - see the minimum pass above for the rationale.)
    bool valid = EFX_HDR_FrameCount > 0 && !EFX_HDR_ResetExposure &&
                 abs(prev.a - EFX_HDR_PreviousExposureTag()) < 0.25;
    float3 current;
    if (EFX_HDR_Implementation == 2)
    {
        current = float3(0.0, 0.0, 0.0);
        [loop]
        for (int y = 0; y < 32; ++y)
        {
            [loop]
            for (int x = 0; x < 32; ++x)
            {
                float2 sampleUV = (float2((float)x, (float)y) + 0.5) / 32.0;
                current = max(current, tex2Dlod(EFX_HDR_NormMaxSampler, float4(sampleUV, 0.0, 0.0)).rgb);
            }
        }
    }
    else if (valid)
    {
        // Documented keep-alive: see the minimum pass above - the last
        // adapted bounds are held and re-tagged while implementation 2 is
        // inactive instead of drifting toward the identity bounds.
        current = prev.rgb;
    }
    else
    {
        current = float3(1.0, 1.0, 1.0); // identity baseline (reset or first frame)
    }
    current = clamp(current, 0.0, 64.0);
    float rate = (dot(current, float3(1.0, 1.0, 1.0)) > dot(prev.rgb, float3(1.0, 1.0, 1.0)))
        ? EFX_HDR_ExposureSpeedUp : EFX_HDR_ExposureSpeedDown;
    // Freeze Adaptation: same contract as the exposure adaptation above.
    float3 adaptedC;
    if (!valid)
        adaptedC = current;
    else if (EFX_HDR_FreezeAdaptation)
        adaptedC = prev.rgb;
    else
        adaptedC = lerp(prev.rgb, current, EFX_HDR_AdaptationBlend(rate));
    return float4(adaptedC, EFX_HDR_CurrentExposureTag());
}

float4 EFX_HDR_NormStoreMinPS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    return tex2Dlod(EFX_HDR_NormAdaptedMinSampler, float4(0.5, 0.5, 0.0, 0.0));
}

float4 EFX_HDR_NormStoreMaxPS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    return tex2Dlod(EFX_HDR_NormAdaptedMaxSampler, float4(0.5, 0.5, 0.0, 0.0));
}

// ---------------------------------------------------------------------------
// Composite. The documented processing order: exposure -> HDR
// implementation -> one shared blending pass -> the shared Debanding &
// Dithering stage -> the shared debug compositor. The downstream display
// transform (tone mapping, color grading, gamut mapping, LUTs) is the
// dedicated 'EchelonFX | Color Tone' effect - order it after this one. No
// stage runs twice; the depth gate applies to the final contribution only.
// ---------------------------------------------------------------------------
float4 EFX_HDR_Pixel(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    float4 src = EFX_SampleColor(uv);
    // Defog cast removal (the tonemap reference lineage): subtracts a
    // user-specified fog color from the source before HDR processing. 0 (the
    // default) is bit-identical (no subtraction). Gated on the exposure
    // stage being enabled or Strength above 0 - the pre-conditioning stage
    // reaches the output through the reconstruction alone, so a disabled
    // reconstruction must not defog the passthrough frame (the documented

    // the frame even at the neutral configuration). The Guided ring and the
    // Highlight Expansion peak taps gate their defog-aware taps on this
    // exact condition.
    if (EFX_HDR_Defog > 0.0 && (EFX_HDR_UseExposure || saturate(EFX_HDR_Strength) > 0.0))
        src.rgb = max(src.rgb - EFX_HDR_Defog * EFX_HDR_FogColor, 0.0);
    // EchelonFX framework control resolution: each per-system Override toggle
    // routes that system to this effect's own uniforms; otherwise the global
    // values published by the "EchelonFX | Framework" effect apply. When the
    // framework is not running, the shipped EchelonFX defaults keep
    // rendering identical.
    float4 EFX_FW0 = EFX_Kernel_Texel(0);
    float4 EFX_FW1 = EFX_Kernel_Texel(1);
    float4 EFX_FW2 = EFX_Kernel_Texel(2);
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_HDR_FrameCount);
    const EFX_DepthState depthState = EFX_Kernel_DepthState(EFX_HDR_OverrideDepth, EFX_HDR_DepthLayer, EFX_HDR_DepthNear, EFX_HDR_DepthFar, EFX_HDR_DepthCull, EFX_HDR_DepthAvailable, EFX_FWActive, EFX_FW0, EFX_FW1);
    const int blendMode = EFX_Kernel_PickI(EFX_HDR_OverrideBlend, EFX_HDR_Blend, EFX_FWActive, (int)EFX_FW2.x, EFX_KERNEL_BLEND_MODE);
    const float opacity = EFX_Kernel_PickF(EFX_HDR_OverrideBlend, EFX_HDR_Opacity, EFX_FWActive, EFX_FW2.y, EFX_KERNEL_OPACITY);
    const int quality = EFX_Kernel_Quality(EFX_HDR_Quality, EFX_FWActive, (int)EFX_FW2.z, EFX_KERNEL_QUALITY);
    int debugMode = EFX_Kernel_Debug(EFX_HDR_Debug, EFX_FWActive, (int)EFX_FW2.a);
    // Screenshot guard (the shared EFX_DebugOutput contract applied to this
    // effect's own early-return diagnostic paths): while ReShade captures a
    // screenshot, every diagnostic view (2 and above) collapses to Normal for
    // this frame, so no diagnostic can leak into a screenshot through the
    // effect-specific early returns or the shared DD previews. The fetch runs
    // only while a diagnostic view is selected (the composite path pays
    // nothing); with the framework inactive the guard is inert.
    if (debugMode >= 2 && EFX_FWActive && EFX_Kernel_Texel(9).w > 0.5)
        debugMode = 0;
    // Pooled control-texel fetches (the Bloom/Diffusion lazy pattern): the
    // DD pair folds into the Override-DD/diagnostic consumption condition and
    // the grain pair into the Override-Grain condition - the default
    // no-override frame skips all four control fetches (bit-identical: the
    // states the skipped fetches would resolve are never consumed).
    const bool ddNeeded = EFX_HDR_OverrideDD || (debugMode >= 10 && debugMode <= 12);
    const bool grainNeeded = EFX_HDR_OverrideGrain && debugMode < 6;
    float4 EFX_FW4 = ddNeeded ? EFX_Kernel_Texel(4) : float4(0.0, 0.0, 0.0, 0.0);
    float4 EFX_FW5 = ddNeeded ? EFX_Kernel_Texel(5) : float4(0.0, 0.0, 0.0, 0.0);
    const EFX_DebandDitherState ddState = EFX_Kernel_DebandDitherState(EFX_HDR_OverrideDD, EFX_HDR_DebandMode, EFX_HDR_DebandStrength, EFX_HDR_DebandThreshold, EFX_HDR_DebandSampling, EFX_HDR_DitherMode, EFX_HDR_DitherStrength, EFX_HDR_OutputBitDepth, EFX_FWActive, EFX_FW4, EFX_FW5, (int)EFX_FW2.z);
    float4 EFX_FW10 = grainNeeded ? EFX_Kernel_Texel(10) : float4(0.0, 0.0, 0.0, 0.0);
    float4 EFX_FW11 = grainNeeded ? EFX_Kernel_Texel(11) : float4(0.0, 0.0, 0.0, 0.0);
    const EFX_GrainState grainState = EFX_Kernel_GrainState(EFX_HDR_OverrideGrain, EFX_HDR_Grain, EFX_HDR_GrainAmount, EFX_HDR_GrainSize,
                                                            EFX_HDR_GrainAnchor, EFX_HDR_GrainShadowReach, EFX_HDR_GrainHighlightReach,
                                                            EFX_HDR_GrainDecorrelation, EFX_FWActive, EFX_FW10, EFX_FW11);

    // 1. Exposure stage. The adapted state feeds auto exposure, the guided
    //    scene mean and the auto-exposure debug view; skip the fetch when
    //    none of those can use it (identical output in every combination).
    //    The guided-scene-mean term carries the exact Strength/debug 8-9
    //    activity gate the statistics prepass's statsNeeded term uses (the
    //    mean is consumed only by EFX_HDR_GuidedRecovery, which the composite
    //    calls for Implementation 0 alone and only while the master Strength
    //    is live or the raw-reconstruction diagnostics run): an inert guided
    //    stage skips the fetch too, and meanL falls back to the 0.18 anchor
    //    exactly as it already does whenever the history is stale - the
    //    fetched value could never reach the output in that state.
    //    With 'Enable Exposure' unchecked the whole stage is bypassed: no manual
    //    stops, no auto contribution, no adaptation math - the signal passes
    //    through at unity exposure (the exp2 identity is exact).
    float4 adapted = float4(0.0, 0.0, 0.0, 0.0);
    bool adaptedFresh = false;
    bool needsAdapted = (EFX_HDR_UseExposure && EFX_HDR_UseAutoExposure)
                        || (EFX_HDR_Implementation == 0 && (saturate(EFX_HDR_Strength) > 0.0 || debugMode == 8 || debugMode == 9))
                        || debugMode == 7 || debugMode == 8 || debugMode == 9;
    if (needsAdapted)
    {
        adapted = tex2Dlod(EFX_HDR_ExposureAdaptedSampler, float4(0.5, 0.5, 0.0, 0.0));
        adaptedFresh = EFX_HDR_FrameCount > 0 &&
            abs(adapted.a - EFX_HDR_CurrentExposureTag()) < 0.25 &&
            abs(adapted.b - EFX_HDR_CurrentExposureEpoch()) < 0.25;
    }
    float exposureStops = 0.0;
    if (EFX_HDR_UseExposure)
    {
        exposureStops = EFX_HDR_Exposure;
        if (EFX_HDR_UseAutoExposure && adaptedFresh)
            exposureStops += clamp(adapted.r + EFX_HDR_ExposureCompensation, EFX_HDR_MinExposure, EFX_HDR_MaxExposure);
    }
    // Clamp the resolved stops before exp2: the UI bounds EFX_HDR_Exposure to
    // ±4 and the adaptation clamp to [MinExposure, MaxExposure], but a hand-
    // edited preset could store an absurd value that overflows exp2 to +Inf,
    // which then produces NaN downstream.
    // ±16 stops of headroom keeps every UI-reachable value bit-identical.
    exposureStops = clamp(exposureStops, -16.0, 16.0);
    // Tier 2 wiring: the linear exposure multiplier resolves through the
    // shared EFX_Meter_StopsToExposure solve (exposure = 2^stops) - the
    // identical form, one shared law for every metering consumer.
    float exposure = EFX_Meter_StopsToExposure(exposureStops);
    // SOTA: linear-light HDR processing (the EFX_ToLinearHDR/EFX_FromLinearHDR
    // contract). The HDR reconstruction math (log2/exp2 base/detail split, SRS
    // reflectance ratio, smoothstep shadow mask, Reinhard asymptote cap) is
    // physically correct in LINEAR light - log of linear radiance, ratio of

    // to gamma-encoded values, which pre-compressed the log detail's dynamic
    // range (log2 of sRGB luma is not the same as log2 of linear luma - the
    // gamma curve pre-compresses the log range) and shifted the SRS ratio's
    // perceptual midpoint. On scRGB / HDR10 back buffers the shared
    // EFX_ToLinearHDR pair is the identity (EFX_BUFFER_IS_HDR - no gamma is
    // applied to already-correct content), so the impl consumes the buffer's
    // native encoding undistorted. The sRGB back-buffer path (the LDR
    // contract) gets the proper
    // pow(2.2) round-trip so the HDR impl resolves the full dynamic range the
    // scene carries. The composite's blend with the original sRGB src closes
    // the round-trip (postImpl is converted back to the display domain before
    // the blend, so the blendMode operates in the source's encoding - the
    // documented EFX_CompositeMasked contract). The exposure stage stays
    // scalar (src * exposure is linear-invariant), so the exposure math is
    // correct in either domain.
    float3 srcLinear = EFX_ToLinearHDR(max(src.rgb, 0.0));
    float3 preExposure = (EFX_HDR_UseExposure) ? max(srcLinear * exposure, 0.0) : max(srcLinear, 0.0);
    float meanL = (adaptedFresh ? adapted.g : 0.18) * exposure; // scene mean, expanded domain

    // 2. HDR implementation stage (Strength is the master mix; Strength=0 bypasses).
    //    The raw reconstruction is captured in implOutput (separate from
    //    postImpl) so the implementation diagnostics (views 8 and 9) show
    //    the raw reconstruction regardless of Strength. The gate still forces
    //    the function to run for debug 8/9 at Strength = 0 so implOutput is
    //    populated. The reconstruction operates in LINEAR light (see the
    //    srcLinear note above); the composite converts postImpl back to the
    //    display domain before the blend.
    float3 implOutput = preExposure;
    float3 postImpl = preExposure;
    if (saturate(EFX_HDR_Strength) > 0.0 || debugMode == 8 || debugMode == 9)
    {
        if (EFX_HDR_Implementation == 0)
            implOutput = EFX_HDR_GuidedRecovery(preExposure, uv, quality, meanL, exposure);
        else if (EFX_HDR_Implementation == 1)
            implOutput = EFX_HDR_ExpandHighlights(preExposure, uv, quality, exposure);
        else if (EFX_HDR_Implementation == 2)
            implOutput = EFX_HDR_AdaptiveNormalization(preExposure, exposure);
        postImpl = lerp(preExposure, implOutput, saturate(EFX_HDR_Strength));
    }

    // 3. One shared blending pass over the result, then the shared
    //    Debanding & Dithering stage (debanding first, dithering last) and
    //    the shared debug compositor. The tone-mapping, color-grading,
    //    gamut-mapping and LUT stages are the dedicated 'EchelonFX | Color
    //    Tone' effect (order it after this one). The effect-specific
    //    diagnostics 6-9 bypass the shared stage (their content never
    //    reaches the composite; view 6 renders the diagnostic slot through
    //    the effect's own return) - the documented exemption policy. The
    //    shared diagnostic views 10-12 stay live.
    // SOTA: close the linear-light round-trip - convert postImpl back to the
    // display domain (sRGB gamma for LDR, identity for scRGB/HDR10) so the
    // composite's blendMode operates in the source's encoding. The src passed
    // to EFX_CompositeMasked is the original sRGB back-buffer sample
    // (untouched by the linear conversion above, which used a separate
    // srcLinear variable), so the blend is in the source's encoding for both
    // operands. The conversion is identity on scRGB/HDR10 back buffers.
    // Bit-exact neutral fast path: when no stage ran (exposure off, strength
    // 0, not an implementation diagnostic), the pow round-trip is dead work
    // and only approximately neutral - the composite takes the untouched

    // every pixel through pow(x,2.2)/pow(x,1/2.2) at the zero-strength
    // setting).
    float3 postImplDisplay;
    // The neutral verdict: no stage ran (exposure off, strength 0, not an
    // implementation diagnostic). The composite then routes region 0.0 (the
    // Bloom/Diffusion neutral contract form): with raw == src and a
    // non-Normal framework blend active, blending the frame with ITSELF is

    // handed the real region and resolved blend mode to the compositor and
    // re-blended the untouched frame.
    // The neutral verdict keys on the RESOLVED exposure (the stops after the
    // auto-exposure adaptation), not on the Enable Exposure toggle: an enabled
    // exposure stage at 0 stops (the default) was a pow round trip of the
    // source composited at the full region - an artistic framework blend then
    // re-blended the untouched frame with itself (Add doubled it). Defog is
    // not part of the verdict: it rewrites the sampled source itself, so a
    // defogged source still passes through exactly at region 0.
    const bool hdrNeutral = exposureStops == 0.0 && saturate(EFX_HDR_Strength) <= 0.0 && debugMode != 8 && debugMode != 9;
    if (hdrNeutral)
        postImplDisplay = src.rgb;
    else
        postImplDisplay = EFX_FromLinearHDR(postImpl);
    float4 raw = float4(postImplDisplay, src.a);
    float region = hdrNeutral ? 0.0 : EFX_Kernel_DepthGate(uv, depthState, 1.0);
    // Presence-scaling override pattern: when the Override settings are
    // enabled, their effects are restricted to the areas where the HDR
    // reconstruction is actually contributing (the HDR presence factor —
    // the luminance delta between the reconstructed output and the original
    // source, amplified so even subtle reconstruction changes register).
    // When the Override settings are disabled, the global full-screen
    // settings from EchelonFX_Framework.fx apply (the hdrPresence factor is
    // unused).
    float hdrPresence = saturate(EFX_Luma(abs(postImplDisplay - src.rgb)) * 4.0);
    // Composite scoping (the suite-wide rule, centralized in
    // EFX_CompositeScoping): the presence scopes the composite REGION under
    // the artistic blend modes only - with the reconstruction idle (Strength
    // 0, or the neutral implementation passthrough) the raw layer equals
    // the source, which an artistic mode would otherwise blend with itself
    // (Add doubles the untouched frame, Difference blacks it). The user's

    // opacity under Override Blending as well (the squared-presence defect)
    // and dimmed legitimately active reconstruction at partial coverage.
    float effectiveOpacity, effectiveRegion, grainPresence;
    EFX_CompositeScoping(blendMode, opacity, region, hdrPresence,
                         effectiveOpacity, effectiveRegion, grainPresence);
    // Grain presence: applied exactly once (the helper keys it on the blend
    // mode - under the artistic modes the composite's region term already
    // carries the presence, so the delta must not pre-scale by it again).
    // The neutral path composites at region 0 (the grain delta is discarded
    // there), so the synthesis is skipped entirely while neutral.
    float3 grainDelta = hdrNeutral ? 0.0.xxx : EFX_Kernel_FilmGrainDelta(EFX_HDR_OverrideGrain, grainState, pos.xy, raw.rgb, grainPresence, EFX_HDR_Timer * 0.001, debugMode);
    float4 finalColor = EFX_CompositeMasked(src, raw, blendMode, effectiveOpacity, effectiveRegion, grainDelta);
    if (debugMode < 6 || debugMode > 9)
    {
        if (EFX_HDR_OverrideDD)
        {
            // Override ON: process the composite at its resolved quality,
            // then blend only into the HDR contribution and selected depth region.
            finalColor = EFX_Kernel_DebandDitherScoped(
                finalColor, uv, pos.xy, ddState, debugMode, 10,
                saturate(region * hdrPresence));
        }
        else if (debugMode >= 10 && debugMode <= 12)
        {
            // Override OFF + shared DD diagnostic view: on-demand preview of the
            // framework's global systems (the global application itself lives in
            // the framework's full-screen DebandDither pass).
            finalColor = EFX_Kernel_DebandDither(finalColor, uv, pos.xy, ddState, debugMode, 10);
        }
        // Override OFF, normal output: inherits the framework's full-screen
        // debanding & dithering application (no per-effect re-application).
    }

    // Effect-specific diagnostics. View 6 (the implementation identifier)
    // travels through the shared debug compositor's diagnostic slot.
    if (debugMode == 7)
        return adaptedFresh ? float4(saturate(0.5 + adapted.r * 0.125), saturate(adapted.g * 2.0), 0.1, 1.0) : float4(1.0, 0.0, 1.0, 1.0);
    if (debugMode == 8)
    {
        float3 normalized = saturate(implOutput / max(EFX_HDR_DynamicRange, 1.0));
        return float4((uv.x < 0.5) ? saturate(preExposure) : normalized, 1.0);
    }
    if (debugMode == 9)
    {
        float lumaNow = EFX_Luma(preExposure);
        float hi = saturate((lumaNow - meanL * 2.0) / max(meanL * 2.0, 0.25));
        float lo = 1.0 - smoothstep(0.0, EFX_HDR_ShadowCeiling, lumaNow);
        float push = saturate(EFX_Luma(abs(implOutput - preExposure)) * 2.0);
        return float4(hi, push, lo, 1.0);
    }
    float3 idColor = (EFX_HDR_Implementation == 0) ? float3(1.0, 0.70, 0.30)
                   : (EFX_HDR_Implementation == 1) ? float3(0.40, 1.00, 0.50)
                   : (EFX_HDR_Implementation == 2) ? float3(1.00, 0.50, 0.85)
                   : float3(1.0, 1.0, 1.0);
    return EFX_DebugOutput(src, raw, finalColor, debugMode,
                           uv.y > 0.92 ? idColor : saturate(max(postImpl, 0.0) * 0.4), uv, EFX_FWActive,
                           depthState.layer, depthState.nearBound, depthState.farBound,
                           depthState.cull, depthState.usable);
}

technique EchelonFX_HDR <
    enabled = false;
    ui_label = "EchelonFX | HDR";
    ui_tooltip =
        "********************************************************\n"
        "*                                                      *\n"
        "*                   EchelonFX | HDR                    *\n"
        "*                                                      *\n"
        "********************************************************\n"
        "\n"
        "HDR display adaptation with three implementations\n"
        "behind one unified control contract.\n"
        "\n"
        "Guided Range Recovery: edge-aware base/detail split\n"
        "  with SRS highlight recovery and shadow lift\n"
        "Highlight Expansion: inverse-tonemap into headroom\n"
        "  for a downstream tone operator\n"
        "Adaptive Normalization: measured per-channel scene\n"
        "  bounds stretched to the full display range\n"
        "\n"
        "A shared Exposure stage provides manual stops\n"
        "and optional auto-exposure.\n"
        "The display transform lives in\n"
        "'EchelonFX | Color Tone'; order it after this effect.\n"
        "Switching implementations preserves every setting\n"
        "and all temporal state.\n"
        "\n"
        "********************************************************\n"
        "";
    ui_category_order = "HDR\0Exposure\0Blending\0Film Grain\0Depth Buffer\0Debanding & Dithering\0Debug\0";
>
{
    // Auto-exposure prepasses run at negligible fixed cost (one 8x8..14x14
    // grid, hard-bounded to 16x16, and two 1x1 fragments) and are consumed
    // only when Enable Auto Exposure (or the
    // guided scene mean, or their debug views) needs them. Keeping them inside
    // this technique makes that checkbox the single enabling control.
    pass ExposureStatistics { VertexShader = PostProcessVS; PixelShader = EFX_HDR_ExposureStatistics; RenderTarget = EFX_HDR_ExposureStatsTex; }
    pass AdaptExposure { VertexShader = PostProcessVS; PixelShader = EFX_HDR_AdaptExposure; RenderTarget = EFX_HDR_ExposureAdaptedTex; }
    pass StoreExposureHistory { VertexShader = PostProcessVS; PixelShader = EFX_HDR_StoreExposureHistory; RenderTarget = EFX_HDR_ExposureHistoryTex; }
    // Adaptive Normalization statistics: two 32x32 measurement passes, the
    // temporal 1x1 adaptation pair and the history store pair. Both statistics
    // passes early-out to the identity bounds while the implementation is
    // inactive (negligible fixed cost, state stays alive for the switch).
    pass NormMin { VertexShader = PostProcessVS; PixelShader = EFX_HDR_NormMinPS; RenderTarget = EFX_HDR_NormMinTex; }
    pass NormMax { VertexShader = PostProcessVS; PixelShader = EFX_HDR_NormMaxPS; RenderTarget = EFX_HDR_NormMaxTex; }
    pass NormAdaptMin { VertexShader = PostProcessVS; PixelShader = EFX_HDR_NormAdaptMinPS; RenderTarget = EFX_HDR_NormAdaptedMinTex; }
    pass NormAdaptMax { VertexShader = PostProcessVS; PixelShader = EFX_HDR_NormAdaptMaxPS; RenderTarget = EFX_HDR_NormAdaptedMaxTex; }
    pass NormStoreMin { VertexShader = PostProcessVS; PixelShader = EFX_HDR_NormStoreMinPS; RenderTarget = EFX_HDR_NormHistoryMinTex; }
    pass NormStoreMax { VertexShader = PostProcessVS; PixelShader = EFX_HDR_NormStoreMaxPS; RenderTarget = EFX_HDR_NormHistoryMaxTex; }
    pass GuidedBase { VertexShader = PostProcessVS; PixelShader = EFX_HDR_GuidedBasePixel; RenderTarget = EFX_HDR_GuidedBase; }
    pass Composite { VertexShader = PostProcessVS; PixelShader = EFX_HDR_Pixel; }
}
