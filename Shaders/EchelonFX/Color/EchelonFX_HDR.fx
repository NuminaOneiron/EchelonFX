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

EchelonFX | HDR

Adapts exposure and reconstructs highlight and shadow detail with selectable
HDR methods.

===============================================================================*/

#include "../Core/EchelonFX_Kernel.fxh"
#include "../Core/EchelonFX_LinearHDR.fxh"
#include "../Core/EchelonFX_Compositing.fxh"
#include "../Core/EchelonFX_QualityScaling.fxh"
#include "../Core/EchelonFX_FilmGrain.fxh"

#include "../Core/EchelonFX_ExposureMetering.fxh"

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
// "HDR" group - the effect's primary group. Implementation first, ordered
// from lower-cost Highlight Expansion through Adaptive Normalization to
// Guided Range Recovery. Quality follows, with Global inheriting the
// shared Framework tier, then the unified HDR control contract and master pair
// (Strength + Intensity) first, then the reconstruction contract
// (Dynamic Range, Local Adaptation, Exact sRGB Transfer, Highlight Recovery, Shadow Recovery,
// Detail Preservation), then the Adaptive Normalization auxiliary
// (Midtone Correction, which has no radio header) and finally the
// pre-conditioning pair (Defog + Fog Color, behind a radio section header).
// The radio headers are inert labels - they have no effect on the image
// and exist only to visually delimit the sections.
// ---------------------------------------------------------------------------
uniform int EFX_HDR_Implementation < ui_category = "HDR"; ui_label = "Implementation"; ui_type = "combo"; ui_items = "Highlight Expansion\0Adaptive Normalization\0Guided Range Recovery\0"; ui_tooltip =
        "Selects the HDR reconstruction method:\n"
        "Highlight Expansion adds neighborhood-limited headroom.\n"
        "Adaptive Normalization remaps measured channel ranges.\n"
        "Guided Range Recovery uses edge-aware local guidance.\n"
        "Exposure and reconstruction Strength are independent.\n"
        "SDR uses gamma-2.2 unless Exact sRGB Transfer is enabled.\n"
        "scRGB remains linear; PQ/HLG stay encoded and are not\n"
        "converted to an absolute-nit working space in this path.";  ui_category_closed = 1;> = 2;

// Translate the ranked UI selection to the original shader implementation ID.
int EFX_HDR_Implementation_Stable()
{
    const int selected = EFX_HDR_Implementation;
    switch (selected)
    {
        case 0: return 1;
        case 1: return 2;
        case 2: return 0;
        default: return selected;
    }
}
#define EFX_HDR_Implementation EFX_HDR_Implementation_Stable()

uniform int EFX_HDR_Quality < ui_category = "HDR"; ui_label = "Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip =
        "Controls sampling quality for metering and reconstruction.\n"
        "Higher tiers use more grid samples, gather taps, and\n"
        "local-peak checks at higher GPU cost. Global follows\n"
        "Framework Quality.\n"
        "";  ui_category_closed = 1;> = 1;




uniform float EFX_HDR_Strength < __UNIFORM_SLIDER_FLOAT1 ui_category = "HDR"; ui_label = "Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Master mix of the active HDR implementation's\n"
        "reconstructed result against the exposure-expanded input.\n"
        "0 keeps the implementation stage neutral (the composite\n"
        "passes the exposure-expanded input through untouched); 1\n"
        "applies the full reconstruction.\n"
        ""; > = 0.75;
uniform float EFX_HDR_Intensity < __UNIFORM_SLIDER_FLOAT1 ui_category = "HDR"; ui_label = "Intensity"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip =
        "Drive of the reconstruction itself: the guided log-detail\n"
        "gain (Guided Range Recovery), the expansion push above the\n"
        "neighborhood headroom (Highlight Expansion) and the\n"
        "measured-stretch correction mix (Adaptive Normalization).\n"
        ""; > = 1.0;
uniform float EFX_HDR_DynamicRange < __UNIFORM_SLIDER_FLOAT1 ui_category = "HDR"; ui_label = "Dynamic Range"; ui_min = 1.0; ui_max = 64.0; ui_step = 0.5; ui_tooltip =
        "Headroom multiplier of the reconstruction (a linear ratio:\n"
        "8 = 8x luminance, about 3 stops of range): the ceiling of\n"
        "the guided ratio clamp and the highlight-expansion white,\n"
        "and the shadow-lift span of the guided exposure fusion. A\n"
        "downstream tone operator (the Color Tone effect) maps the\n"
        "headroom back to the display range.\n"
        ""; > = 8.0;
uniform float EFX_HDR_LocalAdaptation < __UNIFORM_SLIDER_FLOAT1 ui_category = "HDR"; ui_label = "Local Adaptation"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip =
        "Spatial scale of the local analysis: the guided base\n"
        "gather radius (Guided Range Recovery - the ring ladder\n"
        "runs at half resolution with the exact physical extent,\n"
        "and the composite reconstructs the analysis bilinearly)\n"
        "and the peak-tap spacing of Highlight Expansion's local\n"
        "headroom check. 0 collapses the analysis onto the pixel\n"
        "itself (pure per-pixel processing).\n"
        ""; > = 1.0;

uniform bool EFX_HDR_ExactSRGB < ui_category = "HDR"; ui_label = "Exact sRGB Transfer"; ui_tooltip =
        "Use piecewise sRGB for SDR metering and reconstruction. Off\n"
        "preserves the gamma-2.2 approximation. scRGB stays linear;\n"
        "PQ/HLG remain encoded and are not decoded by this option.\n"
        ""; > = false;

float3 EFX_HDR_ToLinearHDR(float3 c)
{
#if EFX_BUFFER_IS_HDR
    return EFX_ToLinearHDR(c);
#else
    return EFX_HDR_ExactSRGB ? EFX_ToLinearHDRExactSRGB(c) : EFX_ToLinearHDR(c);
#endif
}
float3 EFX_HDR_FromLinearHDR(float3 c)
{
#if EFX_BUFFER_IS_HDR
    return EFX_FromLinearHDR(c);
#else
    return EFX_HDR_ExactSRGB ? EFX_FromLinearHDRExactSRGB(c) : EFX_FromLinearHDR(c);
#endif
}

uniform int EFX_HDR_HighlightShadowHeader < ui_type = "radio"; ui_category = "HDR"; ui_label = " "; ui_text = "\nHDR : Highlight & Shadow Recovery"; ui_tooltip =
        "Section label, not a functional control. The settings\n"
        "below recover highlight and shadow detail and set the\n"
        "shadow recovery ceiling.\n"
        ""; > = 0;

uniform float EFX_HDR_HighlightRecovery < __UNIFORM_SLIDER_FLOAT1 ui_category = "HDR"; ui_label = "Highlight Recovery"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "How strongly near-white content is reconstructed: the\n"
        "SRS-style reflectance gain around the scene mean (Guided\n"
        "Range Recovery), how much of the expansion concentrates\n"
        "above the midtones (Highlight Expansion) and the\n"
        "white-respect mix (Adaptive Normalization).\n"
        ""; > = 0.75;
uniform float EFX_HDR_ShadowRecovery < __UNIFORM_SLIDER_FLOAT1 ui_category = "HDR"; ui_label = "Shadow Recovery"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "How strongly deep shadows are reconstructed: the\n"
        "shadow-weighted virtual-exposure lift (Guided Range\n"
        "Recovery), the pre-expansion shadow lift (Highlight\n"
        "Expansion) and the black-point respect mix (Adaptive\n"
        "Normalization).\n"
        ""; > = 0.5;
uniform float EFX_HDR_ShadowCeiling < __UNIFORM_SLIDER_FLOAT1 ui_category = "HDR"; ui_label = "Shadow Recovery Ceiling"; ui_min = 0.10; ui_max = 0.60; ui_step = 0.01; ui_tooltip =
        "The luminance ceiling where Shadow Recovery stops lifting:\n"
        "every shadow-weighted mask (Guided Range Recovery's\n"
        "virtual-exposure lift, Highlight Expansion's pre-expansion\n"
        "lift, Adaptive Normalization's black-point respect mix\n"
        "and the implementation diagnostic's low band) fades\n"
        "out above this luma.\n"
        ""; > = 0.30;
uniform int EFX_HDR_DetailMidtoneHeader < ui_type = "radio"; ui_category = "HDR"; ui_label = " "; ui_text = "\nHDR : Detail & Midtone Refinement"; ui_tooltip =
        "Section label, not a functional control. The settings\n"
        "below preserve local detail and refine the midtone\n"
        "response.\n"
        ""; > = 0;

uniform float EFX_HDR_DetailPreservation < __UNIFORM_SLIDER_FLOAT1 ui_category = "HDR"; ui_label = "Detail Preservation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Protection of existing detail against the reconstruction:\n"
        "the guided edge-awareness epsilon (Guided Range Recovery -\n"
        "higher values make the base follow detail more and push it\n"
        "less), the local-peak cap (Highlight Expansion) and the\n"
        "measured-bounds softening (Adaptive Normalization).\n"
        ""; > = 0.5;

uniform float EFX_HDR_MidtoneCorrection < __UNIFORM_SLIDER_FLOAT1 ui_category = "HDR"; ui_label = "Midtone Correction"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Controls how strongly the reconstruction removes the\n"
        "measured midtone color cast while preserving luminance.\n"
        "Adaptive Normalization always measures the cast; above 0,\n"
        "Guided Range Recovery and Highlight Expansion run the\n"
        "same measurement and cast removal.\n"
        ""; > = 0.0;
uniform int EFX_HDR_DefogHeader < ui_type = "radio"; ui_category = "HDR"; ui_label = " "; ui_text = "\nHDR : Defog"; ui_tooltip =
        "Section label, not a functional control: the settings\n"
        "below are pre-conditioning controls applied before the HDR\n"
        "reconstruction. This header is inert and has no effect on\n"
        "the image.\n"
        ""; > = 0;
uniform float EFX_HDR_Defog < __UNIFORM_SLIDER_FLOAT1 ui_category = "HDR"; ui_label = "Defog"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "When Exposure or reconstruction is enabled, subtracts\n"
        "the selected Fog Color before HDR processing. The result\n"
        "follows this effect's blend, opacity and Depth Buffer\n"
        "region. 0 leaves the source unchanged; 1 applies the full\n"
        "selected cast removal.\n"
        ""; > = 0.0;
uniform float3 EFX_HDR_FogColor < ui_type = "color"; ui_category = "HDR"; ui_label = "Fog Color"; ui_tooltip =
        "The fog/haze cast color to subtract (used by the Defog\n"
        "slider above). Match this to the scene's dominant fog tint\n"
        "(commonly a warm gray for atmospheric haze, or a cool blue\n"
        "for distance fog).\n"
        ""; > = float3(0.5, 0.5, 0.5);

// ---------------------------------------------------------------------------
// "Exposure" group - the shared exposure stage. Runs first in the processing
// order. "Use exposure" is the FIRST, primary setting of the group: unchecked
// (default) it circumvents the manual/auto-exposure stage - no manual stops,
// no auto-exposure contribution, no adaptation application - and the exposure
// statistics prepass runs only for a consumer of its own (the Guided Range
// Recovery scene mean or an exposure diagnostic; it carries its temporal
// state forward so the adaptation history stays alive for the switch).
// Checked, the stage is fully
// operational and the Adaptation speed pair below is the single
// temporal-adaptation control shared by auto exposure and Adaptive
// Normalization.
// ---------------------------------------------------------------------------
uniform bool EFX_HDR_UseExposure < ui_category = "Exposure"; ui_label = "Enable Exposure"; ui_tooltip =
        "Enables the Exposure stage. When off, exposure\n"
        "calculations are bypassed and the last adapted state is\n"
        "preserved for re-enabling.\n"
        "";  ui_category_closed = 1;> = false;

uniform bool EFX_HDR_UseAutoExposure < ui_category = "Exposure"; ui_label = "Enable Auto Exposure"; ui_tooltip =
        "Auto exposure (requires Enable Exposure): when checked,\n"
        "the exposure statistics and adaptation prepasses keep a\n"
        "persistent 1x1 history and the image uses the adapted scene\n"
        "exposure on top of the manual Exposure (stops) offset. When\n"
        "unchecked the prepass state is carried forward.\n"
        ""; > = false;
uniform float EFX_HDR_MeteringWeight < __UNIFORM_SLIDER_FLOAT1 ui_category = "Exposure"; ui_label = "Center-Weighted Metering"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Blends the regular full-frame metering grid toward a\n"
        "center-weighted photographic meter: each grid tap is\n"
        "weighted by a radial falloff about the Metering Center\n"
        "below (aspect-corrected, so the footprint stays circular\n"
        "on screen). 0 (the default) is the plain full-frame mean;\n"
        "1 is the full center bias.\n"
        ""; > = 0.0;
uniform float2 EFX_HDR_MeteringCenter < __UNIFORM_SLIDER_FLOAT2 ui_category = "Exposure"; ui_label = "Metering Center"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip =
        "Focal point of the center-weighted metering falloff, in\n"
        "screen UV (0.5/0.5 = screen center). Only shapes the\n"
        "metering while 'Center-Weighted Metering' is above 0.\n"
        ""; > = float2(0.5, 0.5);
uniform float EFX_HDR_LowKeyBias < __UNIFORM_SLIDER_FLOAT1 ui_category = "Exposure"; ui_label = "Low-Key Bias"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Robust-statistics metering: downweights bright taps in the\n"
        "metering grid so the auto-exposure adaptation is not\n"
        "fooled by bright outliers (sky, sun, headlights, bright\n"
        "lamp posts) that dominate the plain log-mean and pull the\n"
        "adapted exposure too dark.\n"
        ""; > = 0.0;
uniform float EFX_HDR_SplitMetering < __UNIFORM_SLIDER_FLOAT1 ui_category = "Exposure"; ui_label = "Split Metering"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Blends shadow and highlight percentile measurements around\n"
        "middle gray into the exposure key. 0 uses log-mean\n"
        "metering; higher values give both tonal regions more\n"
        "influence.\n"
        ""; > = 0.0;
uniform float EFX_HDR_Exposure < __UNIFORM_SLIDER_FLOAT1 ui_category = "Exposure"; ui_label = "Exposure (Stops)"; ui_min = -4.0; ui_max = 4.0; ui_step = 0.1; ui_tooltip =
        "Manual exposure offset in stops, added on top of the\n"
        "auto-exposure result when Enable Auto Exposure is checked\n"
        "and its state is fresh.\n"
        ""; > = 0.0;
uniform float EFX_HDR_ExposureCompensation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Exposure"; ui_label = "Exposure Compensation"; ui_min = -2.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip =
        "Offset added to the adapted auto-exposure result before\n"
        "the Minimum/Maximum clamps (camera-style exposure\n"
        "compensation): the adaptation itself converges to the same\n"
        "aim regardless, and the offset shifts the applied result.\n"
        ""; > = 0.0;
uniform float EFX_HDR_ExposureSpeedUp < __UNIFORM_SLIDER_FLOAT1 ui_category = "Exposure"; ui_label = "Adaptation Speed Up"; ui_min = 0.1; ui_max = 12.0; ui_step = 0.1; ui_tooltip =
        "Temporal adaptation rate when the measured scene grows\n"
        "brighter; shared by auto exposure and the Adaptive\n"
        "Normalization bounds. The down speed below controls\n"
        "darkening separately.\n"
        ""; > = 3.0;
uniform float EFX_HDR_ExposureSpeedDown < __UNIFORM_SLIDER_FLOAT1 ui_category = "Exposure"; ui_label = "Adaptation Speed Down"; ui_min = 0.1; ui_max = 12.0; ui_step = 0.1; ui_tooltip =
        "Temporal adaptation rate when the measured scene grows\n"
        "darker; usually set lower than the up speed to avoid\n"
        "pumping. Shared by auto exposure and Adaptive\n"
        "Normalization.\n"
        ""; > = 1.5;
uniform bool EFX_HDR_FreezeAdaptation < ui_category = "Exposure"; ui_label = "Freeze Adaptation"; ui_tooltip =
        "Freezes the temporal adaptation of BOTH auto exposure and\n"
        "Adaptive Normalization at their current state while\n"
        "checked: the statistics keep measuring, but the stored\n"
        "history holds its last adapted value (re-tagged, so the\n"
        "keep-alive state machine stays alive and unchecking\n"
        "resumes seamlessly).\n"
        ""; > = false;
uniform float EFX_HDR_PupilResponse < __UNIFORM_SLIDER_FLOAT1 ui_category = "Exposure"; ui_label = "Pupil Response"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Replaces symmetric exposure adaptation with a faster\n"
        "response to bright scenes and a slower response to dark\n"
        "scenes.\n"
        ""; > = 0.0;
uniform float EFX_HDR_MinExposure < __UNIFORM_SLIDER_FLOAT1 ui_category = "Exposure"; ui_label = "Minimum Exposure"; ui_min = -4.0; ui_max = 0.0; ui_step = 0.1; ui_tooltip =
        "Lower clamp (stops) on the adapted exposure plus\n"
        "compensation; protects against night scenes driving the\n"
        "image to black. Only active with auto exposure.\n"
        ""; > = -4.0;
uniform float EFX_HDR_MaxExposure < __UNIFORM_SLIDER_FLOAT1 ui_category = "Exposure"; ui_label = "Maximum Exposure"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.1; ui_tooltip =
        "Upper clamp (stops) on the adapted exposure plus\n"
        "compensation; protects against dark scenes blowing the\n"
        "image out. Only active with auto exposure.\n"
        ""; > = 4.0;

// ---------------------------------------------------------------------------
// Shared framework systems. Order: Blending -> Film Grain -> Depth Buffer ->
// Debanding & Dithering -> Debug. Each group resolves through the centralized
// EchelonFX kernel contract with its own Override toggle first; disabling an
// override inherits the framework globals, enabling it uses the local values
// (stored local values are never destroyed by switching). This effect carries
// NO Chromatic Aberration group: it is not a chromatic-aberration-capable
// effect.
// ---------------------------------------------------------------------------
uniform bool EFX_HDR_OverrideBlend < ui_category = "Blending"; ui_category_toggle = 1; ui_label = "Override Blending Mode"; ui_tooltip =
        "When enabled, this effect uses its local Blend Mode and\n"
        "Opacity. Otherwise, it follows the Framework blending\n"
        "settings.\n"
        "";  ui_category_closed = 1;> = false;
uniform int EFX_HDR_Blend < ui_category = "Blending"; ui_label = "Blend Mode"; ui_type = "combo"; ui_items = "Normal\0Add\0Screen\0Multiply\0Overlay\0Soft Light\0Hard Light\0Difference\0Lighten\0Darken\0Color Dodge\0Color Burn\0Exclusion\0Hue\0Saturation\0Color\0Luminosity\0Linear Burn\0Linear Dodge\0Vivid Light\0Linear Light\0Pin Light\0Hard Mix\0"; ui_tooltip =
        "Selects how this effect is composited with the source\n"
        "image. Normal uses the standard effect composite; other\n"
        "modes apply the selected blend operation.\n"
        ""; > = 0;
uniform float EFX_HDR_Opacity < __UNIFORM_SLIDER_FLOAT1 ui_category = "Blending"; ui_label = "Opacity"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Final mix between the game image and the processed result.\n"
        ""; > = 1.0;
// Film Grain group (Override toggle first; the local grain rides this effect's
// own output inside its region while ON - the framework's global full-screen
// grain pass covers the frame while OFF).
uniform bool EFX_HDR_OverrideGrain < ui_category = "Film Grain"; ui_category_toggle = 1; ui_label = "Override Film Grain"; ui_tooltip =
        "When enabled, this effect uses its local Film Grain\n"
        "settings within its active region. Otherwise, it follows\n"
        "the Framework grain settings.\n"
        "";  ui_category_closed = 1;> = false;
uniform int EFX_HDR_Grain < ui_category = "Film Grain"; ui_label = "Implementation"; ui_type = "combo"; ui_items = "None\0Emulsion\0Energy Conservative\0Digital Sensor\0Gaussian Multiplicative\0Rotated Perlin\0Density Perlin\0Simplex Gradient\0Quantized Halide\0Correlated Grain\0"; ui_tooltip =
        "Selects the shared grain family. The order groups emulsion,\n"
        "energy-conservative and sensor-domain noise, structured\n"
        "gradient fields, then quantized and correlated variants.\n"
        "These are distinct noise models, not a quality scale.\n"
        ""; > = 0;
uniform float EFX_HDR_GrainAmount < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Film Grain Amount"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the framework's Film Grain Amount - only\n"
        "active when Override Film Grain is enabled. Strength of\n"
        "the grain (0 bypasses before any noise evaluation).\n"
        ""; > = 0.0;
uniform float EFX_HDR_GrainSize < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Film Grain Size"; ui_min = 0.25; ui_max = 4.0; ui_step = 0.05; ui_tooltip =
        "LOCAL override of the framework's Film Grain Size - only\n"
        "active when Override Film Grain is enabled. Grain cell\n"
        "size in pixels.\n"
        ""; > = 1.0;
uniform float EFX_HDR_GrainAnchor < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Anchor"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the framework's Grain Anchor - only\n"
        "active when Override Film Grain is enabled. The luminance\n"
        "the grain response is centered on.\n"
        ""; > = 0.18;
uniform float EFX_HDR_GrainShadowReach < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Shadow Reach"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the framework's Grain Shadow Reach -\n"
        "only active when Override Film Grain is enabled. How far\n"
        "below the anchor the grain response fades out.\n"
        ""; > = 0.18;
uniform float EFX_HDR_GrainHighlightReach < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Highlight Reach"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the framework's Grain Highlight Reach -\n"
        "only active when Override Film Grain is enabled. How far\n"
        "above the anchor the grain response fades out.\n"
        ""; > = 0.5;
uniform float EFX_HDR_GrainDecorrelation < __UNIFORM_SLIDER_FLOAT1 ui_category = "Film Grain"; ui_label = "Grain Color Decorrelation"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "LOCAL override of the framework's Grain Color\n"
        "Decorrelation - only active when Override Film Grain is\n"
        "enabled. Mix between monochrome grain and independent\n"
        "per-channel dye-layer grain.\n"
        ""; > = 0.0;

uniform float EFX_HDR_GrainAnimationSpeed < __UNIFORM_SLIDER_FLOAT1
    ui_category = "Film Grain"; ui_label = "Grain Animation Speed";
    ui_min = 0.0; ui_max = 4.0; ui_step = 0.01; ui_tooltip =
        "LOCAL override of the Framework Grain Animation Speed.\n"
        "0 freezes the selected pattern; 1 is nominal; higher values\n"
        "accelerate its flicker or shimmer. Used only while Override\n"
        "Film Grain is enabled.";
> = 1.0;

uniform bool EFX_HDR_OverrideDepth < ui_category = "Depth Buffer"; ui_category_toggle = 1; ui_label = "Override Depth Buffer"; ui_tooltip =
        "When enabled, this effect uses its local Depth Range\n"
        "settings. Otherwise, it follows the Framework depth\n"
        "settings.\n"
        "";  ui_category_closed = 1;> = false;
uniform int EFX_HDR_DepthLayer < ui_category = "Depth Buffer"; ui_label = "Depth Range"; ui_type = "combo"; ui_items = "Full Screen\0Foreground\0Midground\0Background\0Midground + Background\0Custom Range\0"; ui_tooltip =
        "Limits where the processed result contributes, in ReShade\n"
        "normalized linearized depth. Because every stage here is a\n"
        "global color transform, the mask controls only the final\n"
        "contribution.\n"
        ""; > = 0;
uniform float EFX_HDR_DepthNear < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Near Depth Layer"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip =
        "Near culling point for the Custom Range preset, in\n"
        "normalized linearized depth (0 = near plane). Ignored by\n"
        "the other presets.\n"
        ""; > = 0.0;
uniform float EFX_HDR_DepthFar < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Far Depth Layer"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.005; ui_tooltip =
        "Far culling point for the Custom Range preset, in\n"
        "normalized linearized depth (1 = far plane / sky). Ignored\n"
        "by the other presets.\n"
        ""; > = 1.0;
uniform float EFX_HDR_DepthCull < __UNIFORM_SLIDER_FLOAT1 ui_category = "Depth Buffer"; ui_label = "Culling Softness"; ui_min = 0.0; ui_max = 0.25; ui_step = 0.005; ui_tooltip =
        "Width of the smooth transition at both culling points. 0\n"
        "produces a hard step; larger values feather the near/far\n"
        "boundaries so the gate never shows as a visible edge.\n"
        ""; > = 0.02;

// Debanding & Dithering group (Override toggle first; inherits the framework globals while OFF).
uniform bool EFX_HDR_OverrideDD < ui_category = "Debanding & Dithering"; ui_category_toggle = 1; ui_label = "Override Debanding & Dithering"; ui_tooltip =
        "When enabled, this effect uses its local debanding and\n"
        "dithering settings within its active region. Otherwise, it\n"
        "follows the Framework settings.\n"
        "";  ui_category_closed = 1;> = false;
uniform int EFX_HDR_DebandMode < ui_category = "Debanding & Dithering"; ui_label = "Debanding System"; ui_type = "combo"; ui_items = "Off\0Standard\0Advanced\0"; ui_tooltip =
        "Per-effect counterpart of the framework's 'Debanding\n"
        "system' selector, applied to this effect's composite\n"
        "output only while 'Override Debanding & Dithering' is\n"
        "enabled. Off costs nothing; Standard runs one neighborhood\n"
        "pass at the resolved sampling quality; Advanced runs two\n"
        "passes, the second at a doubled radius, for wider banding\n"
        "steps.\n"
        ""; > = 0;
uniform float EFX_HDR_DebandStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Debanding Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Per-effect counterpart of the framework's 'Debanding\n"
        "strength' slider: how far threshold-accepted neighborhood\n"
        "evidence may pull this effect's output toward the local\n"
        "average. Applies only while 'Override Debanding &\n"
        "Dithering' is enabled.\n"
        ""; > = 0.75;
uniform float EFX_HDR_DebandThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Banding Detection Threshold"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.05; ui_tooltip =
        "Per-effect counterpart of the framework's 'Banding\n"
        "detection threshold' slider, in LSB units of the resolved\n"
        "output bit depth: samples within this distance count as\n"
        "banding evidence, anything beyond is preserved as detail.\n"
        "Applies only while 'Override Debanding & Dithering' is\n"
        "enabled.\n"
        ""; > = 1.0;
uniform int EFX_HDR_DebandSampling < ui_category = "Debanding & Dithering"; ui_label = "Sampling Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip =
        "Per-effect counterpart of the framework's 'Sampling\n"
        "quality' selector: Performance and Balanced sample 4 taps\n"
        "in one iteration, Quality and Ultra run two iterations (8\n"
        "taps) with Ultra fading acceptance smoothly. Global\n"
        "follows the shared quality level of the 'EchelonFX |\n"
        "Framework' effect. Applies only while 'Override Debanding\n"
        "& Dithering' is enabled.\n"
        ""; > = 4;
uniform int EFX_HDR_DitherMode < ui_category = "Debanding & Dithering"; ui_label = "Dithering System"; ui_type = "combo"; ui_items = "Off\0Ordered\0Blue Noise\0"; ui_tooltip =
        "Per-effect counterpart of the framework's 'Dithering\n"
        "system' selector, applied to this effect's composite\n"
        "output after debanding: Off, Ordered (deterministic 8x8\n"
        "Bayer) or Blue Noise (the framework-shared original\n"
        "high-pass-ranked dither tile, point-sampled and tiled).\n"
        ""; > = 0;
uniform float EFX_HDR_DitherStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Dithering Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Per-effect counterpart of the framework's 'Dithering\n"
        "strength' slider: 1.0 is the classic full-scale dither\n"
        "(+/- 0.5 LSB of the resolved output bit depth). Applies\n"
        "only while 'Override Debanding & Dithering' is enabled.\n"
        ""; > = 1.0;
uniform int EFX_HDR_OutputBitDepth < ui_category = "Debanding & Dithering"; ui_label = "Output Bit Depth"; ui_type = "combo"; ui_items = "Auto\06-bit\08-bit\010-bit\016-bit\0"; ui_tooltip =
        "Per-effect counterpart of the framework's 'Output bit\n"
        "depth' selector: Auto resolves through ReShade's runtime\n"
        "color-space macros (reported back-buffer depth, 10 bits on\n"
        "the HDR10 encodings, half an FP16 mantissa step on scRGB);\n"
        "the manual entries override the detection. Applies only\n"
        "while 'Override Debanding & Dithering' is enabled.\n"
        ""; > = 0;

uniform int EFX_HDR_Debug < ui_category = "Debug"; ui_label = "Debug View"; ui_type = "combo"; ui_items = "Normal\0Split Screen A/B\0Raw Effect\0Absolute Difference\0Signed Contribution\0Depth Buffer\0Implementation Identifier\0Auto-Exposure State\0Exposure & HDR Reconstruction\0HDR Recovery & Push\0Banding Detection\0Debanding Contribution\0Dithering Signal\0"; ui_tooltip =
        "Diagnostic views; 0-5 are the shared EchelonFX debug views\n"
        "(Normal, Split Screen A/B against the framework-captured\n"
        "pristine frame, Raw Effect, Absolute Difference, Signed\n"
        "Contribution and the Depth Buffer layer view).\n"
        "";  ui_category_closed = 1;> = 0;

// Per-frame one-pixel exposure scratch. Both targets are rewritten each frame;
// only ExposureHistoryTex retains the previous frame and remains unpooled.
texture2D EFX_HDR_ExposureStatsTex < pooled = true; > { Width = 1; Height = 1; Format = RGBA16F; };
texture2D EFX_HDR_ExposureAdaptedTex < pooled = true; > { Width = 1; Height = 1; Format = RGBA16F; };
texture2D EFX_HDR_ExposureHistoryTex < pooled = false; > { Width = 1; Height = 1; Format = RGBA16F; };
sampler2D EFX_HDR_ExposureStatsSampler { Texture = EFX_HDR_ExposureStatsTex; AddressU = CLAMP; AddressV = CLAMP; MinFilter = POINT; MagFilter = POINT; };
sampler2D EFX_HDR_ExposureAdaptedSampler { Texture = EFX_HDR_ExposureAdaptedTex; AddressU = CLAMP; AddressV = CLAMP; MinFilter = POINT; MagFilter = POINT; };
sampler2D EFX_HDR_ExposureHistorySampler { Texture = EFX_HDR_ExposureHistoryTex; AddressU = CLAMP; AddressV = CLAMP; MinFilter = POINT; MagFilter = POINT; };

// Adaptive Normalization grids and adapted outputs are frame-local scratch;
// only min/max history textures retain prior-frame state and remain unpooled.
texture2D EFX_HDR_NormMinTex < pooled = true; > { Width = 32; Height = 32; Format = RGBA16F; };
texture2D EFX_HDR_NormMaxTex < pooled = true; > { Width = 32; Height = 32; Format = RGBA16F; };
texture2D EFX_HDR_NormAdaptedMinTex < pooled = true; > { Width = 1; Height = 1; Format = RGBA16F; };
texture2D EFX_HDR_NormAdaptedMaxTex < pooled = true; > { Width = 1; Height = 1; Format = RGBA16F; };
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

// Shared pre-conditioning offset keeps statistics and reconstruction in
// the same source domain; a zero Defog value leaves the source unchanged.
// Midtone Correction owns the normalization bounds outside Adaptive
// Normalization: above 0 the Guided Range Recovery and Highlight Expansion
// outputs also consume the measured midtone cast, so the bounds passes run
// for them as well (identity bounds while the control is 0).
bool EFX_HDR_NormStatsNeeded()
{
    return EFX_HDR_Implementation == 2 || saturate(EFX_HDR_MidtoneCorrection) > 0.0;
}

float3 EFX_HDR_DefogOffset()
{
    const bool enabled = EFX_HDR_Defog > 0.0
        && (EFX_HDR_UseExposure || saturate(EFX_HDR_Strength) > 0.0);
    return enabled ? EFX_HDR_Defog * EFX_HDR_FogColor : 0.0.xxx;
}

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
// composite. The step multiplier is halved to compensate the half-resolution
// PixelSize, so the analysis window is identical at every tier - only its
// evaluation density changed. Neutral output while another implementation is
// selected.
// ---------------------------------------------------------------------------
float4 EFX_HDR_GuidedBasePixel(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    // [branch]: uniform implementation gate; the ring-analysis ladder below
    // stays skipped for the three implementations that never consume it
    // instead of being speculatively evaluated and discarded.
    [branch] if (EFX_HDR_Implementation != 0) return float4(0.0, 0.0, 0.0, 0.0);
    // This pass reads the framework activity (texel 0) and the quality /
    // debug slot (texel 2); the depth texel 1 has no consumer here.
    float4 EFX_FW0 = EFX_Kernel_Texel(0);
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
    // [branch]: uniform-coherent bypass; the attribute guarantees the ring
    // analysis below is skipped rather than speculatively evaluated.
    [branch] if (saturate(EFX_HDR_Strength) <= 0.0 && debugMode != 8 && debugMode != 9)
        return float4(0.0, 0.0, 0.0, 0.0);
    // Defog-domain consistency: while the composite's pre-conditioning is
    // active (Defog > 0 with the exposure stage enabled or Strength above
    // 0), the ring taps measure the SAME defogged domain the center carries
    // as neighborhood statistics. The subtraction is the composite's exact
    // display-domain form (x - Defog * FogColor; IEEE x - 0 = x keeps the
    // defog-off configuration bit-identical - no clamping is introduced).
    const float3 defogSub = EFX_HDR_DefogOffset();
    // At LocalAdaptation = 0, baseStep = 0, so all ring
    // taps sample the same UV (the center). 16-40 redundant fetches per
    // half-res pixel (2-5 rings x 8 taps depending on quality tier). Skip
    // the ring loop entirely — the mean is the center, the spread is 0
    // (the documented pure per-pixel behavior at LocalAdaptation = 0).
    // [branch]: the Local-Adaptation 0 fold - the ring loop (up to 40
    // fetches at Ultra) stays skipped instead of running and being
    // discarded.
    [branch] if (EFX_HDR_LocalAdaptation <= 0.0)
    {
        // Resolved working domain: gamma-2.2 approximation for LDR,
        // linear-light for scRGB, and encoded pass-through for PQ/HLG.
        // Keep this statistic in the same domain as the composite input.
        float3 c = max(EFX_HDR_ToLinearHDR(EFX_SampleColor(uv).rgb - defogSub), 0.0);
        return float4(c, 0.0);
    }
    const int quality = EFX_Kernel_Quality(EFX_HDR_Quality, EFX_FWActive, (int)EFX_FW2.z, EFX_KERNEL_QUALITY);
    const int ringCount = clamp(2 + quality, 2, 5); // 2/3/4/5 active rings, 8 taps each
    // Half-resolution texels span 2x2 source pixels; the halved multiplier
    // keeps every ring at the exact physical extent the composite gather used.
    float2 baseStep = ReShade::PixelSize * (2.0 * max(EFX_HDR_LocalAdaptation, 0.0) * EFX_QualityScale(quality));
    float3 sum = 0.0.xxx;
    float weightSum = 0.0;
    float3 ringMin = float3(3.4e38, 3.4e38, 3.4e38);
    float3 ringMax = float3(-3.4e38, -3.4e38, -3.4e38);
    [loop]
    for (int r = 0; r < ringCount; ++r)
    {
        float ring = (float)r + 1.0;
        float w = 1.0 / (1.0 + ring);
        float2 st = baseStep * ring;
        // 8 taps per active ring: 4 axial + 4 diagonal. The dynamic
        // quality-derived bound executes only selected rings without
        // expanding their texture-sampling bodies into repeated code.
        // Sample the same resolved working domain as the center and
        // composite. PQ/HLG remain encoded in this compatibility path.
        float3 t0 = max(EFX_HDR_ToLinearHDR(EFX_SampleColor(uv + float2( st.x,  0.0)).rgb - defogSub), 0.0);
        float3 t1 = max(EFX_HDR_ToLinearHDR(EFX_SampleColor(uv + float2(-st.x,  0.0)).rgb - defogSub), 0.0);
        float3 t2 = max(EFX_HDR_ToLinearHDR(EFX_SampleColor(uv + float2( 0.0,  st.y)).rgb - defogSub), 0.0);
        float3 t3 = max(EFX_HDR_ToLinearHDR(EFX_SampleColor(uv + float2( 0.0, -st.y)).rgb - defogSub), 0.0);
        float3 t4 = max(EFX_HDR_ToLinearHDR(EFX_SampleColor(uv + float2( st.x,  st.y)).rgb - defogSub), 0.0);
        float3 t5 = max(EFX_HDR_ToLinearHDR(EFX_SampleColor(uv + float2(-st.x,  st.y)).rgb - defogSub), 0.0);
        float3 t6 = max(EFX_HDR_ToLinearHDR(EFX_SampleColor(uv + float2( st.x, -st.y)).rgb - defogSub), 0.0);
        float3 t7 = max(EFX_HDR_ToLinearHDR(EFX_SampleColor(uv + float2(-st.x, -st.y)).rgb - defogSub), 0.0);
        sum += (t0 + t1 + t2 + t3 + t4 + t5 + t6 + t7) * w;
        weightSum += 8.0 * w;
        ringMin = min(ringMin, min(min(t0, t1), min(min(t2, t3), min(min(t4, t5), min(t6, t7)))));
        ringMax = max(ringMax, max(max(t0, t1), max(max(t2, t3), max(max(t4, t5), max(t6, t7)))));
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

// Shared Midtone Correction: removes the measured midtone color cast while
// preserving luminance. The adapted bounds (statistics measured pre-exposure)
// define the midtone color; the cast removal is weighted toward the midtones
// so the extremes keep their chroma. Adaptive Normalization always measures
// the cast; the other implementations join the measurement above 0.
float3 EFX_HDR_MidtoneCastRemoval(float3 corrected, float exposure)
{
    const float midScale = saturate(EFX_HDR_MidtoneCorrection);
    if (midScale <= 0.0)
        return corrected;
    const float4 midMin = tex2Dlod(EFX_HDR_NormAdaptedMinSampler, float4(0.5, 0.5, 0.0, 0.0));
    const float4 midMax = tex2Dlod(EFX_HDR_NormAdaptedMaxSampler, float4(0.5, 0.5, 0.0, 0.0));
    const float3 midC = (clamp(midMin.rgb, 0.0, 1.0) + clamp(midMax.rgb, 0.0, 64.0)) * 0.5 * exposure;
    const float3 midBias = (midC - EFX_Luma(midC)) * midScale;
    const float midtness = 1.0 - abs(2.0 * saturate(dot(corrected, float3(1.0, 1.0, 1.0) / 3.0)) - 1.0);
    return corrected + (EFX_Luma(midBias) - midBias) * midtness;
}

// ---------------------------------------------------------------------------
// HDR implementation 0: Guided Range Recovery. A half-resolution, edge-aware
// neighborhood mean guides a log-domain detail reconstruction. Scene-relative
// highlight gain and shadow recovery adjust luminance while preserving chroma.
// The working domain is linear for scRGB, approximately linearized for LDR,
// and still encoded for PQ/HLG in the current compatibility path.
// ---------------------------------------------------------------------------
float3 EFX_HDR_GuidedRecovery(float3 x, float2 uv, int quality, float meanL, float exposure)
{
    float lumaC = max(EFX_Luma(x), 1.0e-5);
    // Recombine the half-resolution pre-exposure ring mean with the current
    // full-resolution center. The same ring weights are used in GuidedBase;
    // applying exposure before recombination keeps both inputs in one domain.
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
    // The stored ring spread is measured before exposure, while x and
    // lumaC are already exposure-scaled. Scale both the spread and its
    // regularizing floor into the same domain so exposure changes cannot
    // alter the edge confidence for an otherwise identical neighborhood.
    float exposureFloor = 0.25 * exposure;
    float spread = max(analysis.a, 0.0) * exposure;
    float contrast = saturate(spread / max(lumaC + exposureFloor, EFX_EPSILON));
    float eps = lerp(0.02, 2.0e-4, saturate(EFX_HDR_DetailPreservation));
    float guided = (contrast * contrast) / max(contrast * contrast + eps * 8.0, EFX_EPSILON);
    // 'anchorLuma' avoids the HLSL-reserved word 'base' (fxc rejects it as an
    // identifier even though ReShade's own parser accepts it).
    float anchorLuma = max(lerp(EFX_Luma(meanC), lumaC, guided), 1.0e-5);
    // Log base/detail split; SRS-style highlight reflectance gain against the
    // scene mean (measured by the shared exposure statistics, expanded domain).
    // Compress the scene-relative highlight gain smoothly toward a ceiling
    // of four, avoiding a hard transition as the highlight ratio increases.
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
    // Midtone Correction: the measured midtone cast removal (opt-in; the
    // bounds passes run for this implementation while the control is above 0).
    return EFX_HDR_MidtoneCastRemoval(x * ratio, exposure);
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
    // Peak taps use the same working domain, exposure and defog adjustment
    // as the center. The composite passes its resolved exposure, so this
    // neighborhood check needs no repeated 1x1 adaptation lookup.
    const float3 defogSub = EFX_HDR_DefogOffset();
#define EFX_HDR_PEAK_TAP(offset_) \
    max(peak, EFX_Luma(EFX_HDR_ToLinearHDR(EFX_SampleColor(uv + (offset_)).rgb - defogSub)) * exposure)
    float headroom = max(EFX_HDR_DynamicRange, 1.0);
    // Inverse extended-Reinhard: l -> l/(1-l) clamped to the headroom ceiling.
    float expanded = lumaC / max(1.0 - min(lumaC, 0.995), 1.0 / headroom);
    // Shadow pre-lift before the expansion.
    float shadowMask = 1.0 - smoothstep(0.0, EFX_HDR_ShadowCeiling, lumaC);
    expanded *= 1.0 + saturate(EFX_HDR_ShadowRecovery) * shadowMask * 0.5;
    // Local-peak detail cap (quality ladder: 0/4/8/12 taps). The expansion may
    // never push a pixel past what its neighborhood justifies.
    float peak = lumaC;
    // Local Adaptation is the spatial scale of the local analysis on this
    // implementation as well: it scales the peak-tap spacing (1 = the
    // one-pixel ring, 0 = no neighbourhood, pure per-pixel).
    const float peakSpacing = max(EFX_HDR_LocalAdaptation, 0.0);
    if (quality >= 1 && peakSpacing > 0.0)
    {
        float2 px = ReShade::PixelSize * peakSpacing;
        peak = EFX_HDR_PEAK_TAP(float2(px.x, 0.0));
        peak = EFX_HDR_PEAK_TAP(float2(-px.x, 0.0));
        peak = EFX_HDR_PEAK_TAP(float2(0.0, px.y));
        peak = EFX_HDR_PEAK_TAP(float2(0.0, -px.y));
    }
    if (quality >= 2 && peakSpacing > 0.0)
    {
        float2 px = ReShade::PixelSize * peakSpacing;
        peak = EFX_HDR_PEAK_TAP(px);
        peak = EFX_HDR_PEAK_TAP(float2(-px.x, px.y));
        peak = EFX_HDR_PEAK_TAP(float2(px.x, -px.y));
        peak = EFX_HDR_PEAK_TAP(-px);
    }
    if (quality >= 3 && peakSpacing > 0.0)
    {
        float2 px = ReShade::PixelSize * 2.0 * peakSpacing;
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
    // Smooth the transition above neighborhood headroom. DetailPreservation
    // blends this soft cap against the unconstrained expansion factor.
    float overCap = max(f - cap, 0.0);
    float capSigma = max(cap * 0.25, 1.0e-3);
    float smoothCap = f - overCap * (1.0 - exp(-overCap / capSigma));
    f = lerp(f, min(f, smoothCap), saturate(EFX_HDR_DetailPreservation));
    // Midtone Correction: the measured midtone cast removal (opt-in; the
    // bounds passes run for this implementation while the control is above 0).
    return EFX_HDR_MidtoneCastRemoval(x * max(f, 1.0), exposure);
}

// ---------------------------------------------------------------------------
// HDR implementation 2: Adaptive Normalization. Global per-channel bounds
// are measured in the statistics passes, adapted over time, and applied to
// the exposure-expanded signal. Local adaptation is not used by this method.
// ---------------------------------------------------------------------------
float3 EFX_HDR_AdaptiveNormalization(float3 x, float exposure)
{
    float4 nmin = tex2Dlod(EFX_HDR_NormAdaptedMinSampler, float4(0.5, 0.5, 0.0, 0.0));
    float4 nmax = tex2Dlod(EFX_HDR_NormAdaptedMaxSampler, float4(0.5, 0.5, 0.0, 0.0));
    // The adaptation passes clamp the bounds before this stage. Exposure is
    // positive, so scaling preserves their valid ranges.
    float3 mn = nmin.rgb * exposure; // stats measured pre-exposure, already [0,1]
    float3 mx = nmax.rgb * exposure; // already [0,64]
    // Detail preservation softens the measured bounds toward the identity.
    float soft = saturate(EFX_HDR_DetailPreservation) * 0.75;
    mn *= 1.0 - soft;
    mx = 1.0 + (mx - 1.0) * (1.0 - soft);
    float3 span = max(mx - mn, float3(0.05, 0.05, 0.05));
    float3 stretched = saturate((x - mn) / span);
    // Preserve relative headroom above the measured maximum and restore the
    // measured black level after the normalized stretch.
    float mxAvg = max(dot(mx, float3(1.0, 1.0, 1.0) / 3.0), 1.0e-3);
    float mnAvg = saturate(dot(mn, float3(1.0, 1.0, 1.0) / 3.0));
    float3 corrected = lerp(stretched, x / mxAvg, saturate(EFX_HDR_HighlightRecovery));
    // Shadow Recovery Ceiling reaches this implementation too: the black-level
    // respect term is a shadow-weighted mask, so it fades out above the
    // ceiling exactly like the Guided and Highlight Expansion lifts.
    float adaptiveShadowMask = 1.0 - smoothstep(0.0, EFX_HDR_ShadowCeiling, EFX_Luma(x));
    corrected = lerp(corrected, x * (1.0 - mnAvg) + mnAvg, saturate(EFX_HDR_ShadowRecovery) * 0.5 * adaptiveShadowMask);
    corrected = EFX_HDR_MidtoneCastRemoval(corrected, exposure);
    // The mix weight is a blend, not a gain: above 1 the unclamped form
    // extrapolated past the correction and could invert the pixel.
    return lerp(x, saturate(corrected), saturate(EFX_HDR_Intensity));
}

// ---------------------------------------------------------------------------
// Exposure prepasses. The statistics grid is quality-scaled (8/10/12/14
// samples per side); the temporal adaptation and history store are unchanged
// in behavior and cost (one 8x8..14x14 and two 1x1 fragments per frame).
// ---------------------------------------------------------------------------
float4 EFX_HDR_ExposureStatistics(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    // This pass reads the framework activity (texel 0) and the quality /
    // debug slot (texel 2); the depth texel 1 has no consumer here.
    float4 EFX_FW0 = EFX_Kernel_Texel(0);
    float4 EFX_FW2 = EFX_Kernel_Texel(2);
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_HDR_FrameCount);
    const int quality = EFX_Kernel_Quality(EFX_HDR_Quality, EFX_FWActive, (int)EFX_FW2.z, EFX_KERNEL_QUALITY);
    const int debugMode = EFX_Kernel_Debug(EFX_HDR_Debug, EFX_FWActive, (int)EFX_FW2.a);
    // Metering runs only when a consumer is active: auto exposure, the
    // Guided Range Recovery scene mean when its strength/debug gate is open,
    // or an exposure-dependent diagnostic. Highlight Expansion does not
    // consume scene statistics. Otherwise, return the existing history value
    // while keeping its frame and epoch tags current, so exposure resumes
    // without discarding the adapted state.
    bool statsNeeded = (EFX_HDR_UseExposure && EFX_HDR_UseAutoExposure)
                       || (EFX_HDR_Implementation == 0 && (saturate(EFX_HDR_Strength) > 0.0 || debugMode == 8 || debugMode == 9))
                       || debugMode == 7 || debugMode == 8 || debugMode == 9;
    // [branch]: uniform-coherent gate; the metering grid below stays
    // skipped when no consumer needs fresh statistics.
    [branch] if (!statsNeeded)
        return tex2D(EFX_HDR_ExposureHistorySampler, float2(0.5, 0.5));
    // Metering grid: 8/10/12/14 samples per side for quality 0-3. The grid is
    // hard-bounded to the 16x16 loop structure below so a hand-edited
    // out-of-contract quality value (ReShade clamps UI selections, not preset
    // files) stays internally consistent - sample count and divisor always
    // agree - instead of under-scaling the mean and biasing auto exposure.
    const int grid = min(8 + 2 * max(quality, 0), 16);
    const float3 defogSub = EFX_HDR_DefogOffset();
    // Optional center weighting applies an aspect-corrected radial falloff.
    // Low-Key Bias adds a Gaussian luminance weight to reduce the influence
    // of bright outliers. Both controls are neutral at zero.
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
    [loop]
    for (int y = 0; y < grid; ++y)
    {
        [loop]
        for (int x = 0; x < grid; ++x)
        {
            float2 sampleUV = (float2((float)x, (float)y) + 0.5) / float(grid);
            // Meter the resolved, defogged working domain used by reconstruction:
            // gamma-2.2 approximation for LDR, linear scRGB, and native encoded
            // PQ/HLG. The shared offset keeps exposure statistics consistent.
            float3 c = max(EFX_HDR_ToLinearHDR(EFX_SampleColor(sampleUV).rgb - defogSub), 0.0);
            float2 offset = sampleUV - clamp(EFX_HDR_MeteringCenter, 0.0, 1.0);
            offset.x *= (float)BUFFER_WIDTH / (float)BUFFER_HEIGHT;
            float tapWeight = lerp(1.0, exp(-3.0 * dot(offset, offset)), meterWeight);
            // Gaussian low-key weighting suppresses bright outliers.
            float lumaTap = saturate(EFX_Luma(c));
            tapWeight *= lerp(1.0, exp(-lumaTap / 0.15), lowKeyBias);
            weightSum += tapWeight;
            logSum += tapWeight * log2(max(EFX_Luma(c), 1.0e-4));
            // Reuse the sampled color and luminance for the optional shadow/highlight
            // metering bands. The guarded accumulation adds no texture fetches.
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
    float meanLogLuma = logSum / max(weightSum, 1.0e-6);
    // Optional split metering averages the available shadow and highlight
    // band keys, converts the result back to the log-mean domain, and blends
    // it with the full-frame log mean. Empty bands are ignored.
    if (splitWeight > 0.0)
    {
        float splitKey = 0.0;
        float splitCount = 0.0;
        if (shadowWeightSum > 1.0e-4) { splitKey += shadowKeySum / shadowWeightSum; splitCount += 1.0; }
        if (highlightWeightSum > 1.0e-4) { splitKey += highlightKeySum / highlightWeightSum; splitCount += 1.0; }
        if (splitCount > 0.0)
            meanLogLuma = lerp(meanLogLuma, splitKey / splitCount + log2(0.18), splitWeight);
    }
    // Resolve the metered scene key through the shared stop-conversion helper.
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
    // stats.r is a target exposure in stops and moves inversely to scene
    // brightness. A lower target indicates a brighter scene and selects
    // the Exposure Speed Up response; PupilResponse adds asymmetric
    // contraction and dilation rates around the two response speeds.
    float pupil = saturate(EFX_HDR_PupilResponse);
    // Brighter scene: converge toward the faster Speed Up rate (up to 10 at
    // full pupil response); darker scene: toward the slower dilation rate.
    float rate = (stats.r < prev.r) ? lerp(EFX_HDR_ExposureSpeedUp, 10.0, pupil)
                                    : lerp(EFX_HDR_ExposureSpeedDown, 0.4, pupil);
    // Freeze holds valid history; reset and first-frame paths still seed.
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

// Direct3D 9 feature level 9_1 guarantees only one simultaneous render
// target. Keep the established single-target passes on that backend.
#if EFX_API_D3D9
// ---------------------------------------------------------------------------
// Adaptive Normalization statistics: separate single-target min/max grids,
// temporal adaptation passes and history stores for the D3D9 path.
// ---------------------------------------------------------------------------
float4 EFX_HDR_NormMinPS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    float4 EFX_FW0 = EFX_Kernel_Texel(0);
    float4 EFX_FW2 = EFX_Kernel_Texel(2);
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_HDR_FrameCount);
    const int quality = EFX_Kernel_Quality(EFX_HDR_Quality, EFX_FWActive, (int)EFX_FW2.z, EFX_KERNEL_QUALITY);
    // [branch]: uniform gate over the min/max scan loops.
    [branch] if (!EFX_HDR_NormStatsNeeded()) return float4(0.0, 0.0, 0.0, 1.0);
    const float3 defogSub = EFX_HDR_DefogOffset();
    const int taps = clamp(1 + max(quality, 0), 1, 4);
    const float2 cell = floor(uv * 32.0);
    float3 acc = float3(1000.0, 1000.0, 1000.0);
    [loop]
    for (int ty = 0; ty < taps; ++ty)
    {
        [loop]
        for (int tx = 0; tx < taps; ++tx)
        {
            const float2 cellUV =
                (cell + (float2((float)tx, (float)ty) + 0.5) / float(taps)) / 32.0;
            acc = min(acc, max(EFX_HDR_ToLinearHDR(EFX_SampleColor(cellUV).rgb - defogSub), 0.0));
        }
    }
    return float4(acc, 1.0);
}

float4 EFX_HDR_NormMaxPS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    float4 EFX_FW0 = EFX_Kernel_Texel(0);
    float4 EFX_FW2 = EFX_Kernel_Texel(2);
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_HDR_FrameCount);
    const int quality = EFX_Kernel_Quality(EFX_HDR_Quality, EFX_FWActive, (int)EFX_FW2.z, EFX_KERNEL_QUALITY);
    // [branch]: uniform gate over the min/max scan loops.
    [branch] if (!EFX_HDR_NormStatsNeeded()) return float4(1.0, 1.0, 1.0, 1.0);
    const float3 defogSub = EFX_HDR_DefogOffset();
    const int taps = clamp(1 + max(quality, 0), 1, 4);
    const float2 cell = floor(uv * 32.0);
    float3 acc = float3(0.0, 0.0, 0.0);
    [loop]
    for (int ty = 0; ty < taps; ++ty)
    {
        [loop]
        for (int tx = 0; tx < taps; ++tx)
        {
            const float2 cellUV =
                (cell + (float2((float)tx, (float)ty) + 0.5) / float(taps)) / 32.0;
            acc = max(acc, max(EFX_HDR_ToLinearHDR(EFX_SampleColor(cellUV).rgb - defogSub), 0.0));
        }
    }
    return float4(acc, 1.0);
}

float4 EFX_HDR_NormAdaptMinPS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    float4 prev = tex2Dlod(EFX_HDR_NormHistoryMinSampler, float4(0.5, 0.5, 0.0, 0.0));
    float4 prevEpoch = tex2Dlod(EFX_HDR_NormHistoryMaxSampler, float4(0.5, 0.5, 0.0, 0.0));
    const bool valid = EFX_HDR_FrameCount > 0 && !EFX_HDR_ResetExposure &&
        abs(prev.a - EFX_HDR_PreviousExposureTag()) < 0.25 &&
        abs(prevEpoch.a - EFX_HDR_PreviousExposureEpoch()) < 0.25;
    float3 current;
    if (EFX_HDR_NormStatsNeeded())
    {
        current = float3(1000.0, 1000.0, 1000.0);
        [loop]
        for (int y = 0; y < 32; ++y)
        {
            [loop]
            for (int x = 0; x < 32; ++x)
            {
                const float2 sampleUV = (float2((float)x, (float)y) + 0.5) / 32.0;
                current = min(current, tex2Dlod(EFX_HDR_NormMinSampler, float4(sampleUV, 0.0, 0.0)).rgb);
            }
        }
    }
    else if (valid)
        current = prev.rgb;
    else
        current = float3(0.0, 0.0, 0.0);
    current = clamp(current, 0.0, 1.0);
    const float rate =
        (dot(current, float3(1.0, 1.0, 1.0)) > dot(prev.rgb, float3(1.0, 1.0, 1.0)))
            ? EFX_HDR_ExposureSpeedUp : EFX_HDR_ExposureSpeedDown;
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
    float4 prevTag = tex2Dlod(EFX_HDR_NormHistoryMinSampler, float4(0.5, 0.5, 0.0, 0.0));
    const bool valid = EFX_HDR_FrameCount > 0 && !EFX_HDR_ResetExposure &&
        abs(prevTag.a - EFX_HDR_PreviousExposureTag()) < 0.25 &&
        abs(prev.a - EFX_HDR_PreviousExposureEpoch()) < 0.25;
    float3 current;
    if (EFX_HDR_NormStatsNeeded())
    {
        current = float3(0.0, 0.0, 0.0);
        [loop]
        for (int y = 0; y < 32; ++y)
        {
            [loop]
            for (int x = 0; x < 32; ++x)
            {
                const float2 sampleUV = (float2((float)x, (float)y) + 0.5) / 32.0;
                current = max(current, tex2Dlod(EFX_HDR_NormMaxSampler, float4(sampleUV, 0.0, 0.0)).rgb);
            }
        }
    }
    else if (valid)
        current = prev.rgb;
    else
        current = float3(1.0, 1.0, 1.0);
    current = clamp(current, 0.0, 64.0);
    const float rate =
        (dot(current, float3(1.0, 1.0, 1.0)) > dot(prev.rgb, float3(1.0, 1.0, 1.0)))
            ? EFX_HDR_ExposureSpeedUp : EFX_HDR_ExposureSpeedDown;
    float3 adaptedC;
    if (!valid)
        adaptedC = current;
    else if (EFX_HDR_FreezeAdaptation)
        adaptedC = prev.rgb;
    else
        adaptedC = lerp(prev.rgb, current, EFX_HDR_AdaptationBlend(rate));
    return float4(adaptedC, EFX_HDR_CurrentExposureEpoch());
}

float4 EFX_HDR_NormStoreMinPS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    return tex2Dlod(EFX_HDR_NormAdaptedMinSampler, float4(0.5, 0.5, 0.0, 0.0));
}

float4 EFX_HDR_NormStoreMaxPS(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    return tex2Dlod(EFX_HDR_NormAdaptedMaxSampler, float4(0.5, 0.5, 0.0, 0.0));
}
#else
// Adaptive Normalization uses paired MRT passes: each statistics sample
// updates both channel bounds, the 1x1 reducer adapts both histories, and one
// store pass writes both persistent records. This keeps the original bounds,
// frame tags and adaptation curves while avoiding duplicate source sampling
// and three extra full-screen draws.
void EFX_HDR_NormStatsPS(
    float4 pos : SV_Position,
    float2 uv : TEXCOORD,
    out float4 minOutput : SV_Target0,
    out float4 maxOutput : SV_Target1)
{
    // Identity bounds keep the inactive implementation deterministic (the
    // bounds run for Adaptive Normalization and for any implementation with
    // Midtone Correction above 0).
    minOutput = float4(0.0, 0.0, 0.0, 1.0);
    maxOutput = float4(1.0, 1.0, 1.0, 1.0);
    // [branch]: uniform gate over the statistics scan.
    [branch] if (!EFX_HDR_NormStatsNeeded())
        return;

    float4 EFX_FW0 = EFX_Kernel_Texel(0);
    float4 EFX_FW2 = EFX_Kernel_Texel(2);
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_HDR_FrameCount);
    const int quality = EFX_Kernel_Quality(EFX_HDR_Quality, EFX_FWActive, (int)EFX_FW2.z, EFX_KERNEL_QUALITY);

    // Bound hand-edited quality values to the supported 1..4 cell footprint.
    const float3 defogSub = EFX_HDR_DefogOffset();
    const int taps = clamp(1 + max(quality, 0), 1, 4);
    const float2 cell = floor(uv * 32.0);
    float3 minBounds = float3(1000.0, 1000.0, 1000.0);
    float3 maxBounds = float3(0.0, 0.0, 0.0);
    [loop]
    for (int ty = 0; ty < taps; ++ty)
    {
        [loop]
        for (int tx = 0; tx < taps; ++tx)
        {
            const float2 cellUV =
                (cell + (float2((float)tx, (float)ty) + 0.5) / float(taps)) / 32.0;
            // Measure the same defogged domain as reconstruction. PQ/HLG
            // remain encoded in the compatibility transfer helper.
            const float3 sampleValue =
                max(EFX_HDR_ToLinearHDR(EFX_SampleColor(cellUV).rgb - defogSub), 0.0);
            minBounds = min(minBounds, sampleValue);
            maxBounds = max(maxBounds, sampleValue);
        }
    }
    minOutput = float4(minBounds, 1.0);
    maxOutput = float4(maxBounds, 1.0);
}

// The 1x1 paired reduction folds both 32x32 bounds grids into temporal state.
// Minimum-history alpha stores the frame tag; maximum-history alpha stores
// the frame epoch. Both are checked before either history is reused.
// Inactive implementation 2 preserves the last valid measurement and re-tags
// it (keep-alive). Each grid cell is fetched once
// for min and once for max, in the same reduction loop.
void EFX_HDR_NormAdaptPS(
    float4 pos : SV_Position,
    float2 uv : TEXCOORD,
    out float4 minOutput : SV_Target0,
    out float4 maxOutput : SV_Target1)
{
    const float4 prevMin =
        tex2Dlod(EFX_HDR_NormHistoryMinSampler, float4(0.5, 0.5, 0.0, 0.0));
    const float4 prevMax =
        tex2Dlod(EFX_HDR_NormHistoryMaxSampler, float4(0.5, 0.5, 0.0, 0.0));
    const bool valid =
        EFX_HDR_FrameCount > 0 && !EFX_HDR_ResetExposure &&
        abs(prevMin.a - EFX_HDR_PreviousExposureTag()) < 0.25 &&
        abs(prevMax.a - EFX_HDR_PreviousExposureEpoch()) < 0.25;

    float3 currentMin;
    float3 currentMax;
    if (EFX_HDR_NormStatsNeeded())
    {
        currentMin = float3(1000.0, 1000.0, 1000.0);
        currentMax = float3(0.0, 0.0, 0.0);
        [loop]
        for (int y = 0; y < 32; ++y)
        {
            [loop]
            for (int x = 0; x < 32; ++x)
            {
                const float2 sampleUV = (float2((float)x, (float)y) + 0.5) / 32.0;
                const float3 minSample =
                    tex2Dlod(EFX_HDR_NormMinSampler, float4(sampleUV, 0.0, 0.0)).rgb;
                const float3 maxSample =
                    tex2Dlod(EFX_HDR_NormMaxSampler, float4(sampleUV, 0.0, 0.0)).rgb;
                currentMin = min(currentMin, minSample);
                currentMax = max(currentMax, maxSample);
            }
        }
    }
    else if (valid)
    {
        currentMin = prevMin.rgb;
        currentMax = prevMax.rgb;
    }
    else
    {
        currentMin = float3(0.0, 0.0, 0.0);
        currentMax = float3(1.0, 1.0, 1.0);
    }

    currentMin = clamp(currentMin, 0.0, 1.0);
    currentMax = clamp(currentMax, 0.0, 64.0);
    const float minRate =
        (dot(currentMin, float3(1.0, 1.0, 1.0)) > dot(prevMin.rgb, float3(1.0, 1.0, 1.0)))
            ? EFX_HDR_ExposureSpeedUp : EFX_HDR_ExposureSpeedDown;
    const float maxRate =
        (dot(currentMax, float3(1.0, 1.0, 1.0)) > dot(prevMax.rgb, float3(1.0, 1.0, 1.0)))
            ? EFX_HDR_ExposureSpeedUp : EFX_HDR_ExposureSpeedDown;

    float3 adaptedMin;
    float3 adaptedMax;
    if (!valid)
    {
        adaptedMin = currentMin;
        adaptedMax = currentMax;
    }
    else if (EFX_HDR_FreezeAdaptation)
    {
        adaptedMin = prevMin.rgb;
        adaptedMax = prevMax.rgb;
    }
    else
    {
        adaptedMin = lerp(prevMin.rgb, currentMin, EFX_HDR_AdaptationBlend(minRate));
        adaptedMax = lerp(prevMax.rgb, currentMax, EFX_HDR_AdaptationBlend(maxRate));
    }

    minOutput = float4(adaptedMin, EFX_HDR_CurrentExposureTag());
    maxOutput = float4(adaptedMax, EFX_HDR_CurrentExposureEpoch());
}

void EFX_HDR_NormStorePS(
    float4 pos : SV_Position,
    float2 uv : TEXCOORD,
    out float4 historyMin : SV_Target0,
    out float4 historyMax : SV_Target1)
{
    historyMin =
        tex2Dlod(EFX_HDR_NormAdaptedMinSampler, float4(0.5, 0.5, 0.0, 0.0));
    historyMax =
        tex2Dlod(EFX_HDR_NormAdaptedMaxSampler, float4(0.5, 0.5, 0.0, 0.0));
}


#endif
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
    // Keep the sampled frame immutable for compositing and diagnostics.
    // Defog is a contribution of its own: later depth/blend/opacity and local
    // post-processing must scope it just like exposure and reconstruction.
    float4 src = EFX_SampleColor(uv);
    const float3 defogOffset = EFX_HDR_DefogOffset();
    const bool defogActive = dot(defogOffset, defogOffset) > 0.0;
    const float3 preconditionedSource = defogActive
        ? max(src.rgb - defogOffset, 0.0) : src.rgb;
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
    float4 fw9 = float4(1.0, 0.0, 0.5, 0.0);
    [branch] if (debugMode >= 2 && EFX_FWActive)
    {
        fw9 = EFX_Kernel_Texel(9);
        if (fw9.w > 0.5)
            debugMode = 0;
    }
    // DD texels 4/5 are fetched only when a local override or an on-demand
    // shared diagnostic consumes them. Local grain always uses this effect's
    // own controls when enabled; when disabled, Framework has already applied
    // its full-screen grain pass. No Framework grain texels are consumed here.
    // Framework texel 4 supplies the global Sampling tier only when the
    // local selector delegates to Global. Texel 5 is read only for the
    // override-off preview of the Framework's complete DD configuration.
    const bool ddFrameworkPreview = !EFX_HDR_OverrideDD
                                 && debugMode >= 10 && debugMode <= 12;
    const bool ddLocalGlobalSampling = EFX_HDR_OverrideDD
                                    && clamp(EFX_HDR_DebandSampling, 0, EFX_QUALITY_GLOBAL) == EFX_QUALITY_GLOBAL;
    float4 EFX_FW4 = (ddFrameworkPreview || ddLocalGlobalSampling)
        ? EFX_Kernel_Texel(4) : float4(0.0, 0.0, 0.0, 0.0);
    float4 EFX_FW5 = ddFrameworkPreview
        ? EFX_Kernel_Texel(5) : float4(0.0, 0.0, 0.0, 0.0);
    const EFX_DebandDitherState ddState = EFX_Kernel_DebandDitherState(EFX_HDR_OverrideDD, EFX_HDR_DebandMode, EFX_HDR_DebandStrength, EFX_HDR_DebandThreshold, EFX_HDR_DebandSampling, EFX_HDR_DitherMode, EFX_HDR_DitherStrength, EFX_HDR_OutputBitDepth, EFX_FWActive, EFX_FW4, EFX_FW5, (int)EFX_FW2.z);
    const EFX_GrainState grainState = EFX_Kernel_GrainState(EFX_HDR_OverrideGrain, EFX_HDR_Grain, EFX_HDR_GrainAmount, EFX_HDR_GrainSize,
                                                            EFX_HDR_GrainAnchor, EFX_HDR_GrainShadowReach, EFX_HDR_GrainHighlightReach,
                                                            EFX_HDR_GrainDecorrelation, EFX_HDR_GrainAnimationSpeed, EFX_FWActive, float4(0.0, 0.0, 0.0, 0.0), float4(0.0, 0.0, 0.0, 0.0));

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
    // Resolve stops through the shared exposure conversion so metering and
    // reconstruction use the same exposure scale.
    float exposure = EFX_Meter_StopsToExposure(exposureStops);
    // Convert the input to this effect's working domain before exposure and
    // reconstruction. The shared helper applies a gamma-2.2 approximation to
    // LDR input and preserves HDR buffers unchanged. That is linear-light for
    // scRGB, but PQ and HLG remain nonlinear display-referred encodings; the
    // log/detail reconstruction and luminance statistics are therefore not
    // physically linear on those formats. A format-aware PQ EOTF or HLG
    // OETF/OOTF (with display parameters and Rec.2020 colorimetry) is needed
    // for a physically linear HDR pipeline; this legacy path does not infer
    // those parameters.
    float3 srcWorking = EFX_HDR_ToLinearHDR(max(preconditionedSource, 0.0));
    float3 preExposure = (EFX_HDR_UseExposure) ? max(srcWorking * exposure, 0.0) : max(srcWorking, 0.0);
    float meanL = (adaptedFresh ? adapted.g : 0.18) * exposure; // scene mean, expanded domain

    // 2. HDR implementation stage (Strength is the master mix; Strength=0 bypasses).
    //    The raw reconstruction is captured in implOutput (separate from
    //    postImpl) so the implementation diagnostics (views 8 and 9) show
    //    the raw reconstruction regardless of Strength. The gate still forces
    //    the function to run for debug 8/9 at Strength = 0 so implOutput is
    //    populated. The reconstruction operates in the working domain
    //    described above; the composite converts postImpl back to the
    //    display domain before the blend.
    float3 implOutput = preExposure;
    float3 postImpl = preExposure;
    if (saturate(EFX_HDR_Strength) > 0.0 || debugMode == 8 || debugMode == 9)
    {
        // [branch]: uniform implementation selector - exactly one arm's
        // gathers and response run (a flatten would evaluate every arm's
        // work and keep one result). The selector is draw-uniform, so the
        // branch never diverges.
        [branch] if (EFX_HDR_Implementation == 0)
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
    // Return to the buffer's display domain after exposure/reconstruction.
    // When those stages are neutral, use the preconditioned input directly:
    // this keeps the zero-Defog path bit-exact and avoids an unnecessary
    // transfer-function round trip for Defog-only processing.
    const bool hdrProcessingNeutral = exposureStops == 0.0
        && saturate(EFX_HDR_Strength) <= 0.0
        && debugMode != 8 && debugMode != 9;
    const bool hdrNeutral = hdrProcessingNeutral && !defogActive;
    float3 postImplDisplay = hdrProcessingNeutral
        ? preconditionedSource : EFX_HDR_FromLinearHDR(postImpl);
    float4 raw = float4(postImplDisplay, src.a);
    float region = hdrNeutral ? 0.0 : EFX_Kernel_DepthGate(uv, depthState, 1.0);
    // Presence-scaling override pattern: when enabled, local systems are
    // restricted to pixels changed by exposure, Defog or reconstruction.
    // Comparing against the original sampled source includes pre-conditioning
    // in the contribution mask while leaving the global Framework route
    // full-screen when the local override is disabled. Presence follows the
    // luminance change from the original source, including Defog, so local
    // post-processing remains limited to pixels changed by this effect.
    // When an Override is disabled, its resolved settings come from the
    // Framework. The presence factor below still gates the effect contribution
    // for artistic blend modes, preventing idle pixels from blending with
    // themselves.
    float hdrPresence = saturate(EFX_Luma(abs(postImplDisplay - src.rgb)) * 4.0);
    // Composite scoping (the suite-wide rule, centralized in
    // EFX_CompositeScoping): presence scopes the composite REGION under
    // artistic blend modes only. When exposure, Defog and reconstruction are
    // all idle, the raw layer equals the source; an artistic mode would
    // otherwise blend the untouched frame with itself
    // (Add doubles the untouched frame, Difference blacks it). Keep user
    // opacity independent of presence: folding presence into opacity too
    // would square the mask and dim valid partial reconstruction.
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
        const bool ddPreview = (debugMode >= 10 && debugMode <= 12);
        const float ddScope = EFX_HDR_OverrideDD ? saturate(region * hdrPresence) : (ddPreview ? 1.0 : 0.0);
        finalColor = EFX_Kernel_DebandDitherScoped(finalColor, uv, pos.xy, ddState, debugMode, 10, ddScope);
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
    return EFX_DebugOutputCached(src, raw, finalColor, debugMode,
                                 uv.y > 0.92 ? idColor : saturate(max(postImpl, 0.0) * 0.4), uv, EFX_FWActive,
                                 depthState.layer, depthState.nearBound, depthState.farBound,
                                 depthState.cull, depthState.usable, fw9);
}

technique EchelonFX_HDR <
    enabled = false;
    ui_label = "EchelonFX | HDR";
    ui_tooltip =
        "****************************************************************\n"
        "*                                                              *\n"
        "*                       EchelonFX | HDR                        *\n"
        "*                                                              *\n"
        "****************************************************************\n"
        "\n"
        "Description:\n"
        "Adapts exposure and reconstructs highlight and shadow detail\n"
        "across the scene's luminance range.\n"
        "\n"
        "Implementations:\n"
        "1. Highlight Expansion: Adds neighborhood-limited headroom to\n"
        "   bright regions.\n"
        "\n"
        "2. Adaptive Normalization: Remaps measured channel ranges\n"
        "   using frame-local statistics and temporal adaptation.\n"
        "\n"
        "3. Guided Range Recovery: Uses edge-aware local guidance to\n"
        "   recover tonal range.\n"
        "\n"
        "Usage:\n"
        "Exposure and reconstruction Strength are independent. SDR uses\n"
        "gamma 2.2 unless Exact sRGB Transfer is enabled.\n"
        "\n"
        "****************************************************************";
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
#if EFX_API_D3D9
    // D3D9 level 9_1 guarantees one simultaneous render target.
    pass NormMin { VertexShader = PostProcessVS; PixelShader = EFX_HDR_NormMinPS; RenderTarget = EFX_HDR_NormMinTex; }
    pass NormMax { VertexShader = PostProcessVS; PixelShader = EFX_HDR_NormMaxPS; RenderTarget = EFX_HDR_NormMaxTex; }
    pass NormAdaptMin { VertexShader = PostProcessVS; PixelShader = EFX_HDR_NormAdaptMinPS; RenderTarget = EFX_HDR_NormAdaptedMinTex; }
    pass NormAdaptMax { VertexShader = PostProcessVS; PixelShader = EFX_HDR_NormAdaptMaxPS; RenderTarget = EFX_HDR_NormAdaptedMaxTex; }
    pass NormStoreMin { VertexShader = PostProcessVS; PixelShader = EFX_HDR_NormStoreMinPS; RenderTarget = EFX_HDR_NormHistoryMinTex; }
    pass NormStoreMax { VertexShader = PostProcessVS; PixelShader = EFX_HDR_NormStoreMaxPS; RenderTarget = EFX_HDR_NormHistoryMaxTex; }
#else
    // One source traversal, one paired temporal reduction and one paired store.
    pass NormStats
    {
        VertexShader = PostProcessVS;
        PixelShader = EFX_HDR_NormStatsPS;
        RenderTarget0 = EFX_HDR_NormMinTex;
        RenderTarget1 = EFX_HDR_NormMaxTex;
    }
    pass NormAdapt
    {
        VertexShader = PostProcessVS;
        PixelShader = EFX_HDR_NormAdaptPS;
        RenderTarget0 = EFX_HDR_NormAdaptedMinTex;
        RenderTarget1 = EFX_HDR_NormAdaptedMaxTex;
    }
    pass NormStore
    {
        VertexShader = PostProcessVS;
        PixelShader = EFX_HDR_NormStorePS;
        RenderTarget0 = EFX_HDR_NormHistoryMinTex;
        RenderTarget1 = EFX_HDR_NormHistoryMaxTex;
    }
#endif
    pass GuidedBase { VertexShader = PostProcessVS; PixelShader = EFX_HDR_GuidedBasePixel; RenderTarget = EFX_HDR_GuidedBase; }
    pass Composite { VertexShader = PostProcessVS; PixelShader = EFX_HDR_Pixel; }
}
