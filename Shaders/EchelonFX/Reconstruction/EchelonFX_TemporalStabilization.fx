/*=============================================================================

 _____     _          _             _______  __
| ____|___| |__   ___| | ___  _ __ |  ___\ \/ /
|  _| / __| '_ \ / _ \ |/ _ \| '_ \| |_   \  /
| |__| (__| | | |  __/ | (_) | | | |  _|  /  \
|_____\___|_| |_|\___|_|\___/|_| |_|_|   /_/\_\

This file is open-source and provided to the community "as is" without any express or implied warranties. It may be used and copied freely and without restriction.

===============================================================================

EchelonFX | Temporal Stabilization

Temporal anti-aliasing and stabilization. Consumes the shared
motion-vector provider published by the Framework effect; applies history
weighting, color rejection and shimmer reduction through the canonical
motion contract. The estimated flow is a reprojection field, not engine
motion.

=============================================================================*/


#include "../Core/EchelonFX_Kernel.fxh"
#include "../Core/EchelonFX_Neighborhood.fxh"
#include "../Core/EchelonFX_Motion.fxh"
#define EFX_RT_NO_RAYDATA
#include "../Core/EchelonFX_RayTracing.fxh"
// EchelonFX_RayTracing.fxh provides EFX_RT_TemporalStoreClamp (the
// neighborhood clamp applied at STORE time to prevent same-depth ghosting:
// the standard TAA ghosting-prevention step). The header is included here
// for that one helper; this effect does not ray-march and consumes none of
// the other ray-tracing machinery.

// History resources must NOT be pooled: their contents are deliberately reused
// across frames. pooled=true is appropriate for scratch resources, not history.
texture2D EFX_TAA_HistoryColor < pooled = false; > { Width = BUFFER_WIDTH; Height = BUFFER_HEIGHT; Format = RGBA16F; };
sampler2D EFX_TAA_HistoryColorLinear
{
    Texture = EFX_TAA_HistoryColor;
    AddressU = CLAMP; AddressV = CLAMP;
    MagFilter = LINEAR; MinFilter = LINEAR;
};

texture2D EFX_TAA_HistoryDepth < pooled = false; > { Width = BUFFER_WIDTH; Height = BUFFER_HEIGHT; Format = RG16F; }; // R: linear depth, G: integer epoch tag
sampler2D EFX_TAA_HistoryDepthSampler
{
    Texture = EFX_TAA_HistoryDepth;
    AddressU = CLAMP; AddressV = CLAMP;
    MagFilter = POINT; MinFilter = POINT;
};

texture2D EFX_TAA_Resolved < pooled = false; >
{
    Width = BUFFER_WIDTH;
    Height = BUFFER_HEIGHT;
    Format = RGBA16F;
};
sampler2D EFX_TAA_ResolvedSampler
{
    Texture = EFX_TAA_Resolved;
    AddressU = CLAMP; AddressV = CLAMP;
    MagFilter = LINEAR; MinFilter = LINEAR;
};

// Per-effect runtime source uniforms (the suite-wide frame-sources contract:
// each effect declares its own hidden source uniforms - ReShade merges nothing;
// bufready_depth is silently dropped on ReShade 5.0+, so EFX_TAA_DepthAvailable is
// only the 4.x framework-off fallback - the live depth-presence verdict comes
// from the framework control texture).
uniform int   EFX_TAA_FrameCount < source = "framecount"; hidden = true; >;
uniform bool  EFX_TAA_DepthAvailable < source = "bufready_depth"; hidden = true; >;
uniform bool EFX_TAA_ResetHistory < source = "key"; keycode = 0x78; mode = "press"; hidden = true; >; // F9, one-frame history reset
uniform int EFX_TAA_OutputMode < ui_category = "Temporal Stabilization"; ui_label = "Output Mode"; ui_type = "combo"; ui_items = "Temporal Stabilization\0Motion Blur (Estimated Flow)\0Filtered Motion Blur\0"; ui_tooltip = "Temporal Stabilization reprojects and blends the previous frame's history for anti-aliasing and noise smoothing. Motion Blur (Estimated Flow) smears the current frame along the published motion vectors. Filtered Motion Blur adds shutter-angle scaling, velocity-neighbor clipping, depth clipping, jitter, and asymmetric sample weighting. All blur modes need the shared motion-vector provider enabled and ordered before this effect.";  ui_category_closed = 1;> = 0;
uniform int EFX_TAA_Quality < ui_category = "Temporal Stabilization"; ui_label = "Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip = "History-validation neighborhood of the resolve per tier: Performance 5 taps (axial cross), Balanced 9 (adds the diagonals), Quality 13 (adds the 2-pixel axial ring), Ultra 17 (adds the 2-pixel diagonal ring). Wider neighborhoods accept history in more motion contexts (less shimmer, fewer false rejections) at a proportional sample cost. Estimated-flow Motion Blur uses 2/3/4/6 taps per side. Filtered Motion Blur uses 8/16/24/32 jittered samples. Depth rejection runs at every tier. Global follows the shared quality level of 'EchelonFX | Framework'. Motion estimation quality itself is set in the framework's Motion Vectors group and is independent of this control."; > = 1;
uniform float EFX_TAA_MotionBlurStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Temporal Stabilization"; ui_label = "Motion Blur Strength"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip = "Smear length of the Motion Blur output modes as a fraction of the published motion vector (1.0 places the farthest tap at the full previous position); higher values trail further, 0 disables the blur. Ignored in stabilization mode."; > = 0.75;
uniform float EFX_TAA_FilteredShutterAngle < __UNIFORM_SLIDER_FLOAT1 ui_category = "Temporal Stabilization"; ui_label = "Filtered Shutter Angle"; ui_min = 0.0; ui_max = 360.0; ui_step = 1.0; ui_tooltip = "Camera shutter angle used only by Filtered Motion Blur. The exposure interval scales the motion displacement as angle/360 at the measured frame rate; 180 degrees is a half-frame shutter and 360 degrees exposes through the full frame interval."; > = 180.0;
uniform float EFX_TAA_FilteredShutterAsymmetry < __UNIFORM_SLIDER_FLOAT1 ui_category = "Temporal Stabilization"; ui_label = "Shutter Opening Bias"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Asymmetry of Filtered Motion Blur sample weighting. 0 weights the shutter-open side, 0.5 is symmetric, and 1 weights the shutter-close side. It never changes the center sample."; > = 0.5;
uniform float EFX_TAA_FilteredJitter < __UNIFORM_SLIDER_FLOAT1 ui_category = "Temporal Stabilization"; ui_label = "Filtered Sample Jitter"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Randomizes sample placement for Filtered Motion Blur while keeping a bounded motion streak. 0 gives evenly spaced samples; 1 uses the strongest low-discrepancy offset."; > = 0.5;
uniform float EFX_TAA_FilteredVelocityClip < __UNIFORM_SLIDER_FLOAT1 ui_category = "Temporal Stabilization"; ui_label = "Velocity Clip"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Limits the filtered blur vector toward its valid three-by-three motion-vector neighborhood. 0 keeps the published vector; 1 applies the strongest component-wise clip to reject incoherent background vectors across edges."; > = 0.75;
uniform int EFX_TAA_HistoryStabilizationHeader < ui_type = "radio"; ui_category = "Temporal Stabilization"; ui_label = " "; ui_text = "\nTemporal Stabilization: History Stabilization"; ui_tooltip = "Section label, not a functional control. The settings below tune the Temporal Stabilization mode's history validation and are ignored by the Motion Blur mode."; > = 0;
uniform bool EFX_TAA_UseDepth < ui_category = "Temporal Stabilization"; ui_label = "Enable Depth Rejection"; ui_tooltip = "Rejects history across depth discontinuities using the game depth buffer (relative depth change between the current pixel and its reprojected history), which reduces ghosting on moving silhouettes. Costs one depth fetch per pixel and the stored depth history. Disable when depth is unavailable or unrepresentative (UI or overlay frames)."; > = true;
uniform float EFX_TAA_HistoryBlend < __UNIFORM_SLIDER_FLOAT1 ui_category = "Temporal Stabilization"; ui_label = "History Contribution"; ui_min = 0.0; ui_max = 0.95; ui_step = 0.01; ui_tooltip = "Maximum fraction of the output taken from the reprojected history (default 0.82). Higher values smooth more temporal noise and aliasing but lengthen trails; motion confidence and color/depth agreement scale the actual weight per pixel. 0 removes the history blend only when Temporal Shimmer Reduction is also 0 (shimmer reduction can still add up to 0.12 history in calm regions)."; > = 0.82;
uniform float EFX_TAA_ColorReject < __UNIFORM_SLIDER_FLOAT1 ui_category = "Temporal Stabilization"; ui_label = "Color Change Rejection"; ui_min = 0.5; ui_max = 16.0; ui_step = 0.5; ui_tooltip = "How strongly a color difference between the current pixel and its clamped history reduces history reuse. Higher values reject more (less ghosting, more noise and shimmer)."; > = 5.0;
uniform float EFX_TAA_ShimmerReduction < __UNIFORM_SLIDER_FLOAT1 ui_category = "Temporal Stabilization"; ui_label = "Temporal Shimmer Reduction"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "In calm neighborhoods (small local color range) lifts the history weight toward History Contribution plus 0.12 to calm subpixel shimmer. 0 disables it. High values soften fine detail; requires valid published motion vectors and confidence."; > = 0.25;
uniform int EFX_TAA_HistoryWeighting < ui_category = "Temporal Stabilization"; ui_label = "History Weighting"; ui_type = "combo"; ui_items = "Uniform\0Inverse-Luminance\0"; ui_tooltip = "Uniform keeps the fixed history weight. Inverse-Luminance scales the final history weight by 1/(1+luma), so bright stale history cannot keep a bright trail alive while dark regions keep full stabilization. No extra texture fetches either way."; > = 0;
uniform float EFX_TAA_DepthReject < __UNIFORM_SLIDER_FLOAT1 ui_category = "Temporal Stabilization"; ui_label = "Depth Change Rejection"; ui_min = 0.0; ui_max = 16.0; ui_step = 0.5; ui_tooltip = "How strongly a relative depth change between the current pixel and its reprojected history reduces history reuse. Requires valid depth and Enable Depth Rejection. Higher values reject more."; > = 5.0;
uniform float EFX_TAA_VarianceClamp < __UNIFORM_SLIDER_FLOAT1 ui_category = "Temporal Stabilization"; ui_label = "Variance Clamp"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Resolve-time variance clamp: tightens the history clamp box to the 3x3 neighborhood's mean -/+ (gamma*sigma + 0.15*|mean|) per channel, so a single bright tap cannot widen the box and legitimize a ghost. The dial scales gamma as 1 + value. 0 disables it and keeps the plain neighborhood box. Adds 9 neighborhood fetches when active."; > = 0.0;
uniform float EFX_TAA_ClampPadding < __UNIFORM_SLIDER_FLOAT1 ui_category = "Temporal Stabilization"; ui_label = "History Clamp Padding"; ui_min = 0.0; ui_max = 0.1; ui_step = 0.005; ui_tooltip = "Resolve-time padding of the history clamp box: the 3x3 neighborhood min/max box widens by this amount per side before the history is clamped into it - the core ghost-versus-shimmer tradeoff of the resolve. 0 trusts the neighborhood box exactly (the fastest history rejection, but a noisy box can shimmer); wider values admit more history through partial-coverage frames (a calmer image at the cost of slower ghost rejection). 0.02 (the default) is the tuned operating point. Distinct from the store-time History Clamp mode's own 25-percent-of-range pad (that one shapes what enters the history; this one shapes what the resolve accepts from it)."; > = 0.02;
// Motion Vectors group (consumer-side temporal refinement controls). The
// group inherits the framework's published validity and publish-side
// confidence gate by default; the Override Motion Vectors toggle routes the
// consumer-side confidence threshold into the resolve's rejection chain. The
// Catmull-Rom History, Adaptive Feedback and History Clamp sliders are opt-in
// temporal quality controls (defaults reduce to the round-2 EMA form, the
// documented baseline; every nonzero value adds a real temporal refinement
// without changing the resolve/store pass structure).
uniform bool EFX_TAA_OverrideMotion < ui_category = "Motion Vectors"; ui_category_toggle = 1; ui_label = "Override Motion Vectors"; ui_tooltip = "When enabled, this effect applies its own Confidence Threshold to the published motion vectors instead of relying on the provider's publish-side acceptance gate. Disabled: the effect inherits the provider's gate so the whole EchelonFX suite stays tuned from the framework's Motion Vectors group. The other controls in this group are independent opt-ins and work regardless of this toggle.";  ui_category_closed = 1;> = false;
uniform float EFX_TAA_MotionConfidence < __UNIFORM_SLIDER_FLOAT1 ui_category = "Motion Vectors"; ui_label = "Confidence Threshold"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Rejects published motion vectors whose confidence is below this value; the pixel then outputs the current frame unchanged for that frame. 0 accepts every published vector, 1 requires near-exact matches. Active only while Override Motion Vectors is enabled."; > = 0.5;
uniform float EFX_TAA_CatmullStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Motion Vectors"; ui_label = "Catmull-Rom History"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Contrast restore on the reprojected history: a Catmull-Rom-style Laplacian sharpen of the bilinear history fetch that uses the 4 surrounding history texels and counteracts the blur that accumulates at high history weights. 0 disables it; nonzero values add 4 history fetches and may also sharpen history noise."; > = 0.0;
uniform float EFX_TAA_AdaptiveFeedback < __UNIFORM_SLIDER_FLOAT1 ui_category = "Motion Vectors"; ui_label = "Adaptive Feedback"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Drops the history weight toward 70 percent of its value in high-variance neighborhoods (luma variance of the 5-tap cross already sampled for the clamp), so changing scenes re-converge faster while flat regions keep full stabilization. 0 disables it. No extra texture fetches."; > = 0.0;
uniform int EFX_TAA_HistoryClamp < ui_category = "Motion Vectors"; ui_label = "History Clamp"; ui_type = "combo"; ui_items = "Padded Range\0Variance Moments\0YCoCg Variance\0"; ui_tooltip = "Neighborhood clamp applied when the resolved color is written into the history (the standard TAA ghosting guard, 9 fetches). Padded Range clamps to the [min, max] box widened by 25 percent of the range per side; Variance Moments clamps to mean -/+ (1.25*sigma + 0.15*|mean|), which a single outlier tap barely moves; YCoCg Variance computes that box in YCoCg so chroma clamps tightly while luma keeps its range (colored trails suppress harder). Active only in stabilization mode."; > = 0;
uniform bool EFX_TAA_AlignedClamp < ui_category = "Motion Vectors"; ui_label = "Motion-Aligned Clamp Box"; ui_tooltip = "Samples the resolve-time clamp neighborhood around the reprojected history position instead of the current pixel, so a moving surface's clamp box tracks its own history and ghost trails on subpixel and moderate motion shrink. On moving edges the box can read slightly softer because the neighborhood spans the motion path. Same 5-17 fetches as the normal box, relocated. Disabled keeps the current-pixel box."; > = false;
uniform float EFX_TAA_MotionDecay < __UNIFORM_SLIDER_FLOAT1 ui_category = "Motion Vectors"; ui_label = "Motion Decay"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Reduces the history weight in proportion to the apparent motion speed (pixels per frame; 256 pixels per frame removes the history entirely), so fast pans do not smear into trails while slow motion keeps the full history weight. 0 disables it."; > = 0.0;
uniform bool EFX_TAA_DisocclusionRescue < ui_category = "Motion Vectors"; ui_label = "Disocclusion Rescue"; ui_tooltip = "Pixels with an invalid published vector (typically just revealed as an occluder moves away) borrow the valid vector of the nearest-depth neighbor in their 3x3 neighborhood, so disocclusion edges keep their history instead of dropping to the current frame for a frame. Valid centers cost nothing; invalid centers cost 9 vector and up to 8 depth fetches while depth is usable (each neighbor's depth read sits behind its validity test - the center is invalid by definition and an invalid neighbor's depth read is skipped)."; > = false;
// Debanding & Dithering group (Override toggle first; inherits the framework globals while OFF).
uniform bool EFX_TAA_OverrideDD < ui_category = "Debanding & Dithering"; ui_category_toggle = 1; ui_label = "Override Debanding & Dithering"; ui_tooltip = "When enabled, this effect applies its own Debanding & Dithering settings below to its output, even when the framework's systems are Off. When disabled, the framework's full-screen Debanding & Dithering pass has already been applied to the whole frame, so nothing is re-applied here.";  ui_category_closed = 1;> = false;
uniform int EFX_TAA_DebandMode < ui_category = "Debanding & Dithering"; ui_label = "Debanding System"; ui_type = "combo"; ui_items = "Off\0Standard\0Advanced\0"; ui_tooltip = "Debanding applied to this effect's output: Off costs nothing; Standard runs one neighborhood pass at the resolved sampling quality; Advanced adds a second pass at doubled radius for wider banding steps. Applies only while 'Override Debanding & Dithering' is enabled."; > = 0;
uniform float EFX_TAA_DebandStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Debanding Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "How far neighborhood samples within the detection threshold pull this effect's output toward the local average (0 = no change, 1 = full pull). Applies only while 'Override Debanding & Dithering' is enabled."; > = 0.75;
uniform float EFX_TAA_DebandThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Banding Detection Threshold"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.05; ui_tooltip = "Maximum distance, in LSB units of the output bit depth, for a neighborhood sample to count as banding evidence; larger differences are preserved as detail. Applies only while 'Override Debanding & Dithering' is enabled."; > = 1.0;
uniform int EFX_TAA_DebandSampling < ui_category = "Debanding & Dithering"; ui_label = "Sampling Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip = "Tap count of the debanding neighborhood: Performance and Balanced sample 4 taps in one iteration, Quality and Ultra run two iterations (8 taps) with Ultra fading acceptance smoothly. Global follows the shared quality level of 'EchelonFX | Framework'. Applies only while 'Override Debanding & Dithering' is enabled."; > = 4;
uniform int EFX_TAA_DitherMode < ui_category = "Debanding & Dithering"; ui_label = "Dithering System"; ui_type = "combo"; ui_items = "Off\0Ordered\0Blue Noise\0"; ui_tooltip = "Dither added to this effect's output after debanding: Off, Ordered (deterministic 8x8 Bayer) or Blue Noise (high-pass-ranked blue-noise tile). Both are temporally stable and bounded to half an LSB of the output bit depth. Applies only while 'Override Debanding & Dithering' is enabled."; > = 0;
uniform float EFX_TAA_DitherStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Dithering Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip = "Dither amplitude: 1.0 is the full +/-0.5 LSB of the output bit depth. Applies only while 'Override Debanding & Dithering' is enabled."; > = 1.0;
uniform int EFX_TAA_OutputBitDepth < ui_category = "Debanding & Dithering"; ui_label = "Output Bit Depth"; ui_type = "combo"; ui_items = "Auto\06-bit\08-bit\010-bit\016-bit\0"; ui_tooltip = "Bit depth the debanding threshold and dither amplitude refer to: Auto uses the back-buffer depth (10 bits on HDR10 encodings, FP16 precision on scRGB); the manual entries override the detection. Applies only while 'Override Debanding & Dithering' is enabled."; > = 0;

uniform int EFX_TAA_Debug < ui_category = "Debug"; ui_label = "Debug View"; ui_type = "combo"; ui_items = "Normal\0Split Screen A/B\0Raw Effect\0Absolute Difference\0Signed Contribution\0Depth Buffer\0Published Motion Vectors\0Motion Confidence\0Motion Validity / Publication\0Reprojected History\0History Contribution\0History Rejection Reasons\0Banding Detection\0Debanding Contribution\0Dithering Signal\0"; ui_tooltip = "Diagnostic views. 0-5 shared: Normal, Split Screen A/B against the pristine frame, Raw Effect, Absolute Difference, Signed Contribution, Depth Buffer. 6-8 inspect the shared motion provider: 6 Published Motion Vectors (direction around neutral at a 16-pixel reference, confidence in blue), 7 Motion Confidence, 8 Motion Validity / Publication (green usable, magenta not published or untrusted). 9-11 temporal: 9 Reprojected History (dimmed when unavailable or unseeded), 10 History Contribution (final history weight), 11 History Rejection Reasons (green accepted, magenta no publication, red invalid vector, pink below the confidence threshold, blue off-screen reprojection, white stale or unseeded history - press F9 to reseed, orange rejected by color/depth agreement, gray bypassed or first frame). 12-14 Debanding & Dithering: Banding Detection, Debanding Contribution (x4), Dithering Signal (x8).";  ui_category_closed = 1;> = 0;

// Frame/epoch tagging math is shared with the HDR effect through
// EchelonFX_Common.fxh (EFX_FrameTag / EFX_FrameEpoch); these wrappers keep the
// call sites readable and preserve the effect-local naming.
float EFX_TAA_CurrentTag() { return EFX_FrameTag(EFX_TAA_FrameCount); }
int EFX_TAA_PreviousFrame() { return EFX_PreviousFrameIndex(EFX_TAA_FrameCount); }
float EFX_TAA_PreviousTag() { return EFX_FrameTag(EFX_TAA_PreviousFrame()); }
float EFX_TAA_CurrentEpochTag() { return EFX_FrameEpoch(EFX_TAA_FrameCount); }
float EFX_TAA_PreviousEpochTag() { return EFX_FrameEpoch(EFX_TAA_PreviousFrame()); }

// Final accumulated history weight of the current frame (stored in the
// Resolved texture's alpha by the resolve pass), shared by the temporal
// diagnostics so they can never drift from what the resolve actually applied.
float EFX_TAA_ResolvedWeight(float2 uv)
{
    return tex2D(EFX_TAA_ResolvedSampler, EFX_ClampUV(uv)).a;
}

// The private estimator was migrated to the Framework's shared Motion Vectors
// provider (Core/EchelonFX_Framework.fx + the canonical contract in
// Core/EchelonFX_Motion.fxh). This file consumes the published vectors only:
// the resolve pass reprojects history through EFX_Motion_PreviousUV and gates
// on EFX_Motion_IsValid / EFX_Motion_Published, so an unpublished, stale or
// untrusted publication takes the documented current-frame fallback instead
// of ever being interpreted as valid zero motion.

float4 EFX_TAA_Resolve(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    float4 src = EFX_SampleColor(uv);
    // Uniform-coherent bypass gates FIRST: the history reset, the motion-blur
    // output mode and the zero-feedback fold read only per-draw uniforms
    // (none consult the framework trio), so they return before the control
    // fetches and the bypassed frames skip the three texel loads entirely.
    // The Resolved texture's alpha channel carries the FINAL history weight of
    // this pixel (the History Contribution diagnostic reads it); the composite
    // ignores it and the color-history store overwrites it with the frame tag.
    if (EFX_TAA_ResetHistory)
        return float4(src.rgb, 0.0);
    // In motion-blur mode the published vectors still drive the blur, but
    // temporal accumulation is bypassed for output.
    if (EFX_TAA_OutputMode == 1 || EFX_TAA_OutputMode == 2)
        return float4(src.rgb, 0.0);

    // Uniform-coherent zero-feedback fold: with History Contribution 0 AND
    // Temporal Shimmer Reduction 0 the final history weight is provably 0
    // under every weighting policy - the ceiling enters the weight
    // multiplicatively and the shimmer-target term (the only expression that
    // can lift a zero ceiling) is gated by ShimmerReduction - so the resolve
    // output is exactly (src, 0), the same result any rejected pixel
    // produces. The motion sample, the rescue scan, the reprojection, the
    // history fetch, the freshness check and the 5-13 sample clamp
    // neighborhood all fold out; the store pass keeps its documented
    // alpha-gated clamp skip.
    if (EFX_TAA_HistoryBlend <= 0.0 && EFX_TAA_ShimmerReduction <= 0.0)
        return float4(src.rgb, 0.0);

    // Framework control resolution for this pass's own quality tier: the
    // history-clamp neighborhood is a QUALITY feature, so it must resolve
    // through the shared EFX_Kernel_Quality mechanism like every other
    // quality consumer - the prior raw EFX_TAA_Quality read put the Global
    // entry (4) above both thresholds unconditionally, silently pinning the
    // neighborhood to the Ultra form regardless of the framework's global
    // level (the Output pass resolved correctly, so the two passes
    // disagreed). The full uniform trio is fetched per the framework
    // contract; texel 1 routes the depth-agreement check below. The
    // framework-active verdict is the freshness-aware canonical form: the
    // texel 0 magic alone persists after the framework technique is disabled
    // (the control texels keep their last written values), so the magic-only
    // form kept this pass consuming the stale global quality routing while
    // the Output pass had already reverted to the local defaults - the same
    // two-pass disagreement the quality routing fix above closed.
    float4 EFX_FW0R = EFX_Kernel_Texel(0);
    float4 EFX_FW1R = EFX_Kernel_Texel(1); // depth-agreement routing (EFX_Kernel_DepthUsable below)
    float4 EFX_FW2R = EFX_Kernel_Texel(2);
    const bool EFX_FWActiveR = EFX_Kernel_FrameworkActive(EFX_FW0R, EFX_TAA_FrameCount);
    const int quality = EFX_Kernel_Quality(EFX_TAA_Quality, EFX_FWActiveR, (int)EFX_FW2R.z, EFX_KERNEL_QUALITY);

    // Shared provider consumption. The publication must be current-frame
    // (frame-tag check) and the vector explicitly valid; the provider's raw
    // confidence stays separate from this effect's own agreement gates below.
    // The consumer-side confidence threshold applies only while Override
    // Motion Vectors is enabled (-1 sentinel selects the contract default:
    // rely on the provider's publish-side gate, the documented round-2 form).
    if (!EFX_Motion_Published(EFX_TAA_FrameCount))
        return float4(src.rgb, 0.0);
    float4 motion = EFX_Motion_Sample(uv);
    // Tier 2 wiring: the shared nearest-depth dilation rescue (opt-in). An
    // invalid center vector is exactly the disocclusion case - the pixel was
    // just revealed - so the dilated occluder vector extends the history
    // across the edge instead of dropping the pixel to the current-frame
    // fallback for one frame. Valid centers pass through at zero extra
    // fetches; the rescue needs nearest-depth semantics, so it requires the
    // unified usable-depth verdict (the same one the depth-agreement gate
    // consumes). The dilated vector re-enters the normal validity/confidence
    // chain below, so a rescue that found no valid neighbor still falls back.
    if (EFX_TAA_DisocclusionRescue && !EFX_Motion_IsValid(motion)
        && EFX_Kernel_DepthUsable(EFX_TAA_DepthAvailable, EFX_FWActiveR, EFX_FW1R))
        motion = EFX_Motion_DilateNearest(uv, EFX_SampleDepth(uv));
    float confidenceThreshold = EFX_TAA_OverrideMotion ? EFX_TAA_MotionConfidence : -1.0;
    if (!EFX_Motion_IsValid(motion) || EFX_Motion_Confidence(motion) <= 0.0
        || (confidenceThreshold >= 0.0 && EFX_Motion_Confidence(motion) < confidenceThreshold))
        return float4(src.rgb, 0.0);

    // Tier 2 wiring: the frame-bounds-safe reprojection composition is the
    // shared EFX_Motion_ReprojectionInFrame core - the identical canonical
    // PreviousUV + half-texel-inset bounds law the whole temporal consumer
    // family applies, in place of the formerly hand-rolled equivalent. The
    // helper writes previousUV exactly when it returns true (out-of-bounds
    // coordinates are rejected, never wrapped), so the reject keeps the
    // historical current-frame fallback bit-identically.
    float2 previousUV;
    if (!EFX_Motion_ReprojectionInFrame(uv, motion, previousUV))
        return float4(src.rgb, 0.0);

    float4 previousHistory = tex2D(EFX_TAA_HistoryColorLinear, previousUV);
    // Full history freshness: while the technique runs, its store pass wrote
    // every history texel LAST frame, so a current history always carries the
    // previous frame's exact tag (1..2047, exactly representable) in the
    // color alpha and the previous frame's epoch tag in the depth history's
    // green channel. The tag term rejects the unseeded case (a freshly
    // allocated store reads exactly 0 - no valid tag is ever 0) and any
    // history left behind by a previous session; the epoch term closes the
    // tag's 2047-frame wrap, so a session disabled for exactly one tag
    // period cannot re-validate its stale history for a single frame. A
    // rejected history falls back to the current frame (weight 0).
    float2 previousDepthEpoch = tex2D(EFX_TAA_HistoryDepthSampler, previousUV).rg;
    if (abs(previousHistory.a - EFX_TAA_PreviousTag()) >= 0.25
        || abs(previousDepthEpoch.g - EFX_TAA_PreviousEpochTag()) >= 0.25)
        return float4(src.rgb, 0.0);
    // Catmull-Rom history resampling (the adaptive-thickness lineage's
    // Catmull-Rom history sampling, applied as a 0-extra-fetch Laplacian
    // sharpen on the existing bilinear fetch when CatmullStrength > 0):
    // fetches the 4 surrounding texels at the reprojected position and
    // sharpens the bilinear center toward the weighted center and away from
    // the unweighted corner average, reducing the temporal blur cascade on
    // high-feedback configurations. 0 (the default) is bit-identical to the
    // bilinear fetch above and adds zero extra texture fetches (the if-guard
    // folds the 4 corner fetches out of the dead Strength-0 path). The block
    // runs BELOW the freshness rejection (a bit-identical reorder): the
    // rejection discards previousHistory.rgb wholesale, so the 4 corner
    // fetches were dead work on every rejected pixel (first frame, F9
    // reseed, scene cuts, tag wrap) whenever CatmullStrength > 0.
    if (EFX_TAA_CatmullStrength > 0.0)
    {
        float2 frameSize = float2(BUFFER_WIDTH, BUFFER_HEIGHT);
        float2 texelUV = previousUV * frameSize - 0.5;
        float2 lowerTexel = (floor(texelUV) + 0.5) / frameSize;
        float2 texelStep = ReShade::PixelSize;
        float2 uv00 = EFX_ClampUV(lowerTexel);
        float2 uv10 = EFX_ClampUV(lowerTexel + float2(texelStep.x, 0.0));
        float2 uv01 = EFX_ClampUV(lowerTexel + float2(0.0, texelStep.y));
        float2 uv11 = EFX_ClampUV(lowerTexel + texelStep);
        float4 c00 = tex2Dlod(EFX_TAA_HistoryColorLinear, float4(uv00, 0.0, 0.0));
        float4 c10 = tex2Dlod(EFX_TAA_HistoryColorLinear, float4(uv10, 0.0, 0.0));
        float4 c01 = tex2Dlod(EFX_TAA_HistoryColorLinear, float4(uv01, 0.0, 0.0));
        float4 c11 = tex2Dlod(EFX_TAA_HistoryColorLinear, float4(uv11, 0.0, 0.0));
        float3 cornerAvg = (c00.rgb + c10.rgb + c01.rgb + c11.rgb) * 0.25;
        previousHistory.rgb = previousHistory.rgb + EFX_TAA_CatmullStrength * (previousHistory.rgb - cornerAvg);
    }
    // A small neighborhood clamp is the minimum guard against stale history.
    // Quality modes expand the validation neighborhood rather than allocate more
    // history textures. This is a clamping heuristic, not a variance-guided SVGF.
    // Motion-Aligned Clamp Box (opt-in): samples the neighborhood around the
    // REPROJECTED history position instead of the current pixel, so a moving
    // surface's clamp box tracks its own history (the standard TAA form that
    // suppresses ghost trails on subpixel motion). Disabled keeps the
    // historical current-pixel box bit-identical. The current pixel's own
    // color still seeds the box in both forms.
    float3 historyMin = src.rgb;
    float3 historyMax = src.rgb;
    float2 px = ReShade::PixelSize;
    const float2 clampCenter = EFX_TAA_AlignedClamp ? previousUV : uv;
    float3 n = EFX_SampleColor(clampCenter - float2(0.0, px.y)).rgb;
    float3 s = EFX_SampleColor(clampCenter + float2(0.0, px.y)).rgb;
    float3 e = EFX_SampleColor(clampCenter + float2(px.x, 0.0)).rgb;
    float3 w = EFX_SampleColor(clampCenter - float2(px.x, 0.0)).rgb;
    historyMin = min(historyMin, min(min(n, s), min(e, w)));
    historyMax = max(historyMax, max(max(n, s), max(e, w)));
    // Quality ladder: every tier widens the validation neighborhood by one
    // tap ring (5/9/13/17 taps for Performance/Balanced/Quality/Ultra), so
    // each tier buys a strictly better ghost/shimmer evidence set instead of
    // two tiers sharing one footprint. Wider rings accept the history in
    // more motion contexts (less shimmer); the narrow Performance box clamps
    // hardest (most conservative against ghosting) at the least cost.
    if (quality >= 1)
    {
        float3 ne = EFX_SampleColor(clampCenter + float2( px.x, -px.y)).rgb;
        float3 nw = EFX_SampleColor(clampCenter + float2(-px.x, -px.y)).rgb;
        float3 se = EFX_SampleColor(clampCenter + float2( px.x,  px.y)).rgb;
        float3 sw = EFX_SampleColor(clampCenter + float2(-px.x,  px.y)).rgb;
        historyMin = min(historyMin, min(min(ne, nw), min(se, sw)));
        historyMax = max(historyMax, max(max(ne, nw), max(se, sw)));
    }
    if (quality >= 2)
    {
        float2 px2 = px * 2.0;
        float3 n2 = EFX_SampleColor(clampCenter - float2(0.0, px2.y)).rgb;
        float3 s2 = EFX_SampleColor(clampCenter + float2(0.0, px2.y)).rgb;
        float3 e2 = EFX_SampleColor(clampCenter + float2(px2.x, 0.0)).rgb;
        float3 w2 = EFX_SampleColor(clampCenter - float2(px2.x, 0.0)).rgb;
        historyMin = min(historyMin, min(min(n2, s2), min(e2, w2)));
        historyMax = max(historyMax, max(max(n2, s2), max(e2, w2)));
    }
    if (quality >= 3)
    {
        float2 px2 = px * 2.0;
        float3 ne2 = EFX_SampleColor(clampCenter + float2( px2.x, -px2.y)).rgb;
        float3 nw2 = EFX_SampleColor(clampCenter + float2(-px2.x, -px2.y)).rgb;
        float3 se2 = EFX_SampleColor(clampCenter + float2( px2.x,  px2.y)).rgb;
        float3 sw2 = EFX_SampleColor(clampCenter + float2(-px2.x,  px2.y)).rgb;
        historyMin = min(historyMin, min(min(ne2, nw2), min(se2, sw2)));
        historyMax = max(historyMax, max(max(ne2, nw2), max(se2, sw2)));
    }
    // Tier 2 wiring: the resolve-time variance clamp (opt-in), sourced from
    // the shared EFX_NeighborhoodMoments core (the same guarded 3x3 moments
    // the denoiser family consumes) and the exact variance-moments box law
    // the store-time History Clamp's Variance Moments mode applies (mean -/+
    // gamma*sigma + relax*|mean|, the shared EFX_RT_TEMPORAL_MOMENT_GAMMA /
    // EFX_RT_TEMPORAL_MOMENT_RELAX constants; the dial scales the gamma so 0
    // is the untouched historical box). The intersection direction matters:
    // the moments box only ever TIGHTENS the quality-ladder box (never
    // widens it), so the clamp stays a conservative ghost cure at every dial.
    if (EFX_TAA_VarianceClamp > 0.0)
    {
        float3 momentsMean, momentsVar, momentsLo, momentsHi;
        // The moments come from the SAME center as the quality-ladder box:
        // with Motion-Aligned Clamp Box on, both statistics describe the
        // reprojected history's neighborhood. The former current-pixel form
        // intersected a history-aligned box with the background surface's
        // moments - tightening the box against the wrong surface's
        // statistics exactly on the moving edges the aligned box exists for.
        EFX_NeighborhoodMoments(ReShade::BackBuffer, clampCenter, momentsMean, momentsVar, momentsLo, momentsHi);
        float3 momentsSigma = sqrt(momentsVar);
        float3 gammaScale = 1.0.xxx + EFX_TAA_VarianceClamp;
        float3 momentsBoxLo = momentsMean - (EFX_RT_TEMPORAL_MOMENT_GAMMA * gammaScale * momentsSigma + EFX_RT_TEMPORAL_MOMENT_RELAX * abs(momentsMean));
        float3 momentsBoxHi = momentsMean + (EFX_RT_TEMPORAL_MOMENT_GAMMA * gammaScale * momentsSigma + EFX_RT_TEMPORAL_MOMENT_RELAX * abs(momentsMean));
        historyMin = max(historyMin, momentsBoxLo);
        historyMax = min(historyMax, momentsBoxHi);
    }
    // The padding widens the clamp box by the History Clamp Padding control
    // (the ghost-vs-shimmer tradeoff: 0 trusts the neighborhood box exactly -
    // fastest history rejection, but a noisy box shimmers; wider pads admit
    // more history through partial-coverage frames - calmer image, slower
    // ghost rejection).
    float3 historyClamped = clamp(previousHistory.rgb, historyMin - EFX_TAA_ClampPadding, historyMax + EFX_TAA_ClampPadding);

    float colorDelta = max(abs(src.r - historyClamped.r), max(abs(src.g - historyClamped.g), abs(src.b - historyClamped.b)));
    float colorAgreement = saturate(1.0 - colorDelta * EFX_TAA_ColorReject);
    float depthAgreement = 1.0;
    // Reuses the pass's own trio fetch (EFX_FW0R/EFX_FW1R above) - the former
    // form re-fetched texels 0 and 1 here under different local names.
    if (EFX_TAA_UseDepth && EFX_Kernel_DepthUsable(EFX_TAA_DepthAvailable, EFX_FWActiveR, EFX_FW1R))
    {
        float currentDepth = EFX_SampleDepth(uv);
        // The depth history fetch was hoisted into the freshness check above
        // (the epoch term needed its green channel); reuse the depth value.
        float previousDepth = previousDepthEpoch.r;
        float relativeDepthDelta = abs(currentDepth - previousDepth) / max(abs(currentDepth), 0.025);
        depthAgreement = saturate(1.0 - relativeDepthDelta * EFX_TAA_DepthReject);
    }

    float historyWeight = EFX_TAA_HistoryBlend * motion.b * colorAgreement * depthAgreement;
    // Stable-neighborhood weighting reduces subpixel shimmer without indiscriminately
    // blurring edges. It uses neighborhood range as a cheap stability proxy, not true
    // sample variance; color/depth rejection still gates the additional history weight.
    float3 localSpan = max(historyMax - historyMin, 0.0);
    float localVariation = max(localSpan.r, max(localSpan.g, localSpan.b));
    float calmRegion = saturate(1.0 - localVariation * 8.0);
    float shimmerGate = EFX_TAA_ShimmerReduction * calmRegion * colorAgreement * depthAgreement * motion.b;
    float shimmerTarget = min(0.95, EFX_TAA_HistoryBlend + 0.12);
    historyWeight = lerp(historyWeight, max(historyWeight, shimmerTarget), shimmerGate);
    // Variance-aware feedback modulation (opt-in, the round-3 temporal
    // refinement control): in high-variance regions (edges) the history
    // weight is dropped toward 70% of the ceiling so a genuinely changing
    // scene re-converges faster without giving up the noise resolution of
    // the ceiling. The variance is a zero-fetch signal (the neighborhood
    // is already in register for the history clamp above). 0 (default)
    // keeps the fixed round-2 EMA (bit-identical).
    if (EFX_TAA_AdaptiveFeedback > 0.0)
    {
        // Local first/second moments from the five axial luma taps already in
        // register (src + n/s/e/w fetched for the history clamp above): the
        // variance proxy is zero-fetch (no extra texture reads).
        float lC = EFX_Luma(src.rgb);
        float lN = EFX_Luma(n);
        float lS = EFX_Luma(s);
        float lE = EFX_Luma(e);
        float lW = EFX_Luma(w);
        float meanL = (lC + lN + lS + lE + lW) * 0.2;
        float secondMoment = (lC*lC + lN*lN + lS*lS + lE*lE + lW*lW) * 0.2;
        float variance = max(secondMoment - meanL * meanL, 0.0);
        float varianceConfidence = saturate(variance * 200.0);
        historyWeight *= lerp(1.0, 0.7, varianceConfidence * EFX_TAA_AdaptiveFeedback);
    }
    // Tier 2 wiring: the shared motion-distance decay (opt-in). Fast apparent
    // motion drops the history weight along the shared contract's law (the
    // velocity magnitude in pixels per frame from EFX_Motion_VelocityPixels,
    // normalized by the same EFX_RT_TEMPORAL_MOTION_PIXELS reference the
    // Lighting family's Motion Decay uses inside the shared resolve), so the
    // accumulation cannot trail a fast pan while slow motion keeps the full
    // ceiling. 0 (default) keeps the fixed round-2 EMA bit-identical.
    if (EFX_TAA_MotionDecay > 0.0)
        historyWeight *= 1.0 - saturate(EFX_Motion_VelocityPixels(motion) / EFX_RT_TEMPORAL_MOTION_PIXELS) * EFX_TAA_MotionDecay;
    // Inverse-luminance history weighting (opt-in, the
    // temporal-supersampling lineage). Applied last so it
    // modulates the final history contribution: a stale bright history pixel
    // cannot keep a bright trail alive through the neighborhood clamp. The
    // Uniform default skips this entirely and stays bit-identical.
    if (EFX_TAA_HistoryWeighting == 1)
        historyWeight *= rcp(1.0 + max(EFX_Luma(historyClamped), 0.0));
    float3 resolvedRGB = lerp(src.rgb, historyClamped, saturate(historyWeight));
    return float4(resolvedRGB, saturate(historyWeight));
}

float4 EFX_TAA_StoreColor(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    // The Resolved texture's alpha carries the final accumulated history
    // weight (the History Contribution diagnostic reads it). A zero alpha
    // means the resolve was bypassed this frame (ResetHistory / first frame /
    // motion-blur mode / no publication / untrusted vector / off-screen /
    // stale history); in that case the resolved color is exactly the current
    // source and the neighborhood clamp is dead cost (the neighborhood is the
    // source's own neighborhood), so the clamp is gated on alpha > 0.
    float4 resolvedSample = tex2D(EFX_TAA_ResolvedSampler, EFX_ClampUV(uv));
    float3 resolved = resolvedSample.rgb;
    if (EFX_TAA_OutputMode == 0 && resolvedSample.a > 0.0)
    {
        // Store-time neighborhood clamp (the same-depth ghost cure): confines
        // the payload entering the history into its own 3x3 neighborhood box
        // so a same-depth surface whose payload genuinely changed (a moved
        // light, a reflection that turned from bright to dark) cannot keep
        // reprojecting its stale payload for ~1/(1-HistoryWeight) frames. The
        // clamp mode is consumer-selectable through the Motion Vectors group;
        // the shared EFX_RT_TemporalStoreClamp helper owns the nine
        // neighborhood fetches and the three box modes (Padded Range, Variance
        // Moments, YCoCg Variance) at one site for the whole framework.
        resolved = EFX_RT_TemporalStoreClamp(resolved, uv, EFX_TAA_ResolvedSampler, EFX_TAA_HistoryClamp);
    }
    // Alpha is frame metadata; screen output keeps the original input alpha in the resolve texture.
    return float4(resolved, EFX_TAA_CurrentTag());
}

float2 EFX_TAA_StoreDepth(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    float depth = 0.0;
    float4 _sdFw0 = EFX_Kernel_Texel(0);
    // Freshness-aware framework verdict (see the Resolve pass): the depth
    // history must revert to the local depth-availability default once the
    // framework technique stops publishing, not keep consuming the stale
    // texel-1 depth-validity routing.
    bool _sdFwActive = EFX_Kernel_FrameworkActive(_sdFw0, EFX_TAA_FrameCount);
    float4 _sdFw1 = EFX_Kernel_Texel(1);
    if (EFX_Kernel_DepthUsable(EFX_TAA_DepthAvailable, _sdFwActive, _sdFw1))
        depth = EFX_SampleDepth(uv);
    return float2(depth, EFX_TAA_CurrentEpochTag());
}

// The stored history-color texel at a reprojected position, shared by the
// Reprojected History (9) and History Rejection Reasons (11) diagnostic views
// so the identical sampler fetch exists exactly once in the source. Each
// caller performs its own boundary gate and freshness interpretation; the
// fetch itself executes only inside those diagnostic branches, so
// non-diagnostic frames never issue it.
float4 EFX_TAA_StoredHistoryTexel(float2 previousUV)
{
    return tex2D(EFX_TAA_HistoryColorLinear, previousUV);
}

float4 EFX_TAA_Output(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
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
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_TAA_FrameCount);
    // Centralized depth-range resolution through the shared kernel contract.
    // No user-facing Blending or Depth Buffer groups: the effect inherits the
    // framework's global Depth Range (Full Screen at the defaults, so the
    // reconstruction processes the entire frame at zero gate cost; a global
    // range or baseline restricts it like every other effect) and always
    // composites in Normal mode at full opacity (the structural
    // reconstruction-family exemption from the framework's Blending group).
    const EFX_DepthState depthState = EFX_Kernel_DepthState(false, 0, 0.0, 1.0, 0.02, EFX_TAA_DepthAvailable, EFX_FWActive, EFX_FW0, EFX_FW1);
    const int blendMode = 0; // Normal
    const float opacity = 1.0;
    const int quality = EFX_Kernel_Quality(EFX_TAA_Quality, EFX_FWActive, (int)EFX_FW2.z, EFX_KERNEL_QUALITY);
    const int debugMode = EFX_Kernel_Debug(EFX_TAA_Debug, EFX_FWActive, (int)EFX_FW2.a);
    // Debanding & Dithering resolution through the shared kernel contract
    // Pooled Debanding & Dithering control-texel fetches: texels 4/5 are
    // consumed only while Override DD is enabled or a shared DD diagnostic
    // view is selected, so their fetches fold into that condition
    // (bit-identical: the state the skipped fetches would resolve is never
    // consumed - the composite path applies no local DD while the override
    // is off).
    const bool ddNeeded = EFX_TAA_OverrideDD || (debugMode >= 12 && debugMode <= 14);
    float4 EFX_FW4 = ddNeeded ? EFX_Kernel_Texel(4) : float4(0.0, 0.0, 0.0, 0.0);
    float4 EFX_FW5 = ddNeeded ? EFX_Kernel_Texel(5) : float4(0.0, 0.0, 0.0, 0.0);
    const EFX_DebandDitherState ddState = EFX_Kernel_DebandDitherState(EFX_TAA_OverrideDD, EFX_TAA_DebandMode, EFX_TAA_DebandStrength, EFX_TAA_DebandThreshold, EFX_TAA_DebandSampling, EFX_TAA_DitherMode, EFX_TAA_DitherStrength, EFX_TAA_OutputBitDepth, EFX_FWActive, EFX_FW4, EFX_FW5, (int)EFX_FW2.z);
    // Views 6-11 are the effect-specific returns below (the raw layer is
    // their passthrough base); the shared DD views 12-14 fall through to the
    // composite and analyze the EFFECT's output, so the fetch gate must keep
    // them on the resolved sampler exactly like the AA/DN/ATR siblings' DD
    // views do (the former < 6 form left them previewing the DD systems over
    // the pristine frame instead of the stabilized output).
    float4 raw = src;
    if (debugMode < 6 || debugMode >= 12)
        raw = tex2D(EFX_TAA_ResolvedSampler, EFX_ClampUV(uv));
    // The SHARED provider's publication is consumed only by the motion-blur
    // path (OutputMode 1) and the motion/reprojection debug views. In the
    // default stabilization output (Debug 0-5) the fetch would be dead work,
    // so it happens exactly when its value can affect the output. The
    // publication-status and validity gates come from the canonical contract,
    // never from raw channel values.
    // The publication fetch folds into the same consumer gate as the motion
    // sample: every consumer of motionPublished/motionUsable lives inside
    // this gate (the motion-blur path, the motion/reprojection debug views),
    // so the default stabilization output skips the meta-texture fetch too
    // (bit-identical - the flags are never read outside the gate; the same
    // fold policy the file applies to the FW4/FW5 pair above).
    bool motionPublished = false;
    float4 motion = float4(0.0, 0.0, 0.0, 0.0);
    if (EFX_TAA_OutputMode == 1 || EFX_TAA_OutputMode == 2 || (debugMode >= 6 && debugMode <= 9) || debugMode == 11)
    {
        motionPublished = EFX_Motion_Published(EFX_TAA_FrameCount);
        motion = EFX_Motion_Sample(uv);
    }
    bool motionUsable = motionPublished && EFX_Motion_IsValid(motion) && motion.b > 0.0;
    if (EFX_TAA_OutputMode == 1 && motionUsable && motion.b > 0.03 && EFX_TAA_MotionBlurStrength > 0.0)
    {
        int radius = (quality == 0) ? 2 : ((quality == 1) ? 3 : ((quality == 2) ? 4 : 6));
        float3 blurSum = src.rgb * 2.0;
        float blurWeight = 2.0;
        // The uniform-resolved tap count is the loop bound itself: [loop]
        // keeps it a real dynamic loop on every target, the per-iteration
        // tail-guard branch is gone, and the executed iterations (k = 1..
        // radius) are identical to the former break-guarded form.
        [loop] for (int k = 1; k <= radius; ++k)
        {
            float t = (float)k / (float)radius * EFX_TAA_MotionBlurStrength;
            float weight = 1.0 - (float)k / ((float)radius + 1.0);
            blurSum += EFX_SampleColor(uv + motion.rg * t).rgb * weight;
            blurSum += EFX_SampleColor(uv - motion.rg * t).rgb * weight;
            blurWeight += 2.0 * weight;
        }
        raw = float4(lerp(src.rgb, blurSum / max(blurWeight, EFX_EPSILON), motion.b), src.a);
    }
    else if (EFX_TAA_OutputMode == 2 && motionUsable && motion.b > 0.03 && EFX_TAA_MotionBlurStrength > 0.0)
    {
        int radius = (quality == 0) ? 8 : ((quality == 1) ? 16 : ((quality == 2) ? 24 : 32));
        float2 clippedMotion = motion.rg;
        if (EFX_TAA_FilteredVelocityClip > 0.0)
        {
            float4 mn = EFX_Motion_Sample(uv + float2(0.0, -ReShade::PixelSize.y));
            float4 ms = EFX_Motion_Sample(uv + float2(0.0,  ReShade::PixelSize.y));
            float4 me = EFX_Motion_Sample(uv + float2( ReShade::PixelSize.x, 0.0));
            float4 mw = EFX_Motion_Sample(uv + float2(-ReShade::PixelSize.x, 0.0));
            float2 minMotion = clippedMotion;
            float2 maxMotion = clippedMotion;
            if (EFX_Motion_IsValid(mn) && mn.b > 0.0) { minMotion = min(minMotion, mn.rg); maxMotion = max(maxMotion, mn.rg); }
            if (EFX_Motion_IsValid(ms) && ms.b > 0.0) { minMotion = min(minMotion, ms.rg); maxMotion = max(maxMotion, ms.rg); }
            if (EFX_Motion_IsValid(me) && me.b > 0.0) { minMotion = min(minMotion, me.rg); maxMotion = max(maxMotion, me.rg); }
            if (EFX_Motion_IsValid(mw) && mw.b > 0.0) { minMotion = min(minMotion, mw.rg); maxMotion = max(maxMotion, mw.rg); }
            float2 neighborhoodClipped = clamp(clippedMotion, minMotion, maxMotion);
            clippedMotion = lerp(clippedMotion, neighborhoodClipped, saturate(EFX_TAA_FilteredVelocityClip));
        }

        float3 blurSum = src.rgb;
        float blurWeight = 1.0;
        float centerDepth = EFX_TAA_UseDepth ? EFX_SampleDepth(uv) : 0.0;
        float framePhase = frac(float(EFX_TAA_FrameCount) * 0.754877666 + pos.x * 0.569840291 + pos.y * 0.754877666);
        for (int k = 1; k <= radius; ++k)
        {
            float normalized = (float(k) / float(radius + 1)) * 2.0 - 1.0;
            float r2 = frac(framePhase + float(k) * 0.618033988);
            float jitter = (r2 - 0.5) * EFX_TAA_FilteredJitter;
            float t = clamp(normalized + jitter, -1.0, 1.0);
            float2 sampleUV = uv + clippedMotion * t * EFX_TAA_MotionBlurStrength * (EFX_TAA_FilteredShutterAngle / 360.0);
            float3 sampleColor = EFX_SampleColor(sampleUV).rgb;
            float weight = 1.0 - (abs(t) * 0.25);
            weight *= 1.0 + (EFX_TAA_FilteredShutterAsymmetry - 0.5) * t * 0.35;
            if (EFX_TAA_UseDepth && depthState.usable)
            {
                float sampleDepth = EFX_SampleDepth(sampleUV);
                float relativeDelta = abs(centerDepth - sampleDepth) / max(abs(centerDepth), 0.025);
                weight *= 1.0 - saturate(relativeDelta * EFX_TAA_DepthReject / 8.0);
            }
            blurSum += sampleColor * max(weight, 0.05);
            blurWeight += max(weight, 0.05);
        }
        raw = float4(lerp(src.rgb, blurSum / max(blurWeight, EFX_EPSILON), motion.b), src.a);
    }
    float region = EFX_Kernel_DepthGate(uv, depthState, 1.0);
    float4 finalColor = EFX_CompositeMasked(src, raw, blendMode, opacity, region, 0.0.xxx);
    // Shared Debanding & Dithering stage: the effect-specific diagnostics 6-11
    // (motion trio + temporal trio) bypass it (their content never reaches the
    // composite - the effect's own diagnostic returns render them directly),
    // the documented exemption policy the depth-of-field and bloom composites
    // use. Views 12-14 stay the shared Debanding & Dithering diagnostics
    // (debug base 12 per the catalogued effect-specific diagnostic count).
    // Override Debanding & Dithering ON: the LOCAL systems apply across this
    // effect's entire output (the active region of a structural restoration
    // pass is the whole frame). Override OFF: the framework's own full-screen
    // DebandDither pass already applied the shared global systems across the
    // entire frame exactly once (before any EchelonFX effect runs), so
    // re-applying them here would deband and dither the frame a second time;
    // the composite passes through untouched and only the shared diagnostic
    // views remain available as on-demand previews.
    if (debugMode < 6 || debugMode > 11)
        if (EFX_TAA_OverrideDD || (debugMode >= 12 && debugMode <= 14))
            finalColor = EFX_Kernel_DebandDither(finalColor, uv, pos.xy, ddState, debugMode, 12);
    // Published-vector diagnostic: direction around neutral at a fixed
    // 16-pixel display reference (valid published vectors up to the
    // provider's Maximum accepted displacement saturate the view),
    // confidence in blue. Computed inside the view-6 branch: it is the only
    // consumer, so every non-diagnostic frame skips the two reference
    // divisions and saturates (the fetch of `motion` above stays gated on
    // the motion-consuming modes).
    if (debugMode == 6)
    {
        float3 motionDebug = float3(saturate(0.5 + motion.r / max(ReShade::PixelSize.x * 16.0, EFX_EPSILON) * 0.5),
                                    saturate(0.5 + motion.g / max(ReShade::PixelSize.y * 16.0, EFX_EPSILON) * 0.5),
                                    saturate(motion.b));
        return float4(motionDebug, 1.0);
    }
    if (debugMode == 7) return float4(saturate(motion.b).xxx, 1.0);
    if (debugMode == 8)
    {
        bool valid = motionUsable;
        return valid ? float4(0.0, 1.0, 0.0, 1.0) : float4(1.0, 0.0, 1.0, 1.0);
    }
    if (debugMode == 9)
    {
        // Reprojected History: the stored history color at the reprojected
        // position. The store pass (pass 2 of this technique) has already
        // run by the time this Output pass executes, so the history carries
        // THIS frame's tag - the freshness check compares against the current
        // tag to prove the store executed (an unseeded or stale store stays
        // dimmed). On a stable scene the stored texel at the reprojected
        // position is exactly the reprojected evidence the next frame's
        // resolve consumes.
        float4 dimmed = float4(src.rgb * 0.3, 1.0);
        if (EFX_TAA_ResetHistory || EFX_TAA_OutputMode == 1 || EFX_TAA_OutputMode == 2 || !motionUsable)
            return dimmed;
        float2 previousUV = EFX_Motion_PreviousUV(uv, motion);
        float2 halfTexel = ReShade::PixelSize * 0.5;
        if (previousUV.x < halfTexel.x || previousUV.y < halfTexel.y ||
            previousUV.x > 1.0 - halfTexel.x || previousUV.y > 1.0 - halfTexel.y)
            return dimmed;
        float4 stored = EFX_TAA_StoredHistoryTexel(previousUV);
        if (abs(stored.a - EFX_TAA_CurrentTag()) >= 0.25)
            return dimmed;
        return float4(stored.rgb, 1.0);
    }
    if (debugMode == 10)
    {
        // History Contribution: the final accumulated history weight stored in
        // the Resolved texture's alpha channel (stabilization mode only).
        float weight = (EFX_TAA_OutputMode == 0 && !EFX_TAA_ResetHistory)
            ? EFX_TAA_ResolvedWeight(uv) : 0.0;
        return float4(saturate(weight).xxx, 1.0);
    }
    if (debugMode == 11)
    {
        // History Rejection Reasons, mirroring the resolve pass' gate order:
        // gray accumulation bypassed (ResetHistory / first frame), magenta no
        // current-frame publication, red untrusted vector, pink rejected by
        // the consumer confidence threshold (Override Motion Vectors active),
        // blue off-screen reprojection, white unseeded/stale history (the
        // tag+epoch freshness rejection - press F9 to reseed), orange
        // rejected by color/depth agreement (weight<=0), green accepted.
        if (EFX_TAA_OutputMode == 1 || EFX_TAA_OutputMode == 2) return float4(0.5.xxx, 1.0);
        if (EFX_TAA_ResetHistory || EFX_TAA_FrameCount <= 0) return float4(0.5.xxx, 1.0);
        if (!motionPublished) return float4(1.0, 0.0, 1.0, 1.0);
        if (!EFX_Motion_IsValid(motion) || motion.b <= 0.0) return float4(1.0, 0.0, 0.0, 1.0);
        // Consumer-side confidence-threshold rejection (active only while
        // Override Motion Vectors is enabled): the vector is valid and
        // published, but its confidence sits below the local threshold, so
        // the resolve takes the current-frame fallback at this gate - a
        // distinct reason from the color/depth-agreement rejection below
        // (the prior form bucketed these pixels as orange, misreporting the
        // rejection cause).
        float confidenceThresholdDebug = EFX_TAA_OverrideMotion ? EFX_TAA_MotionConfidence : -1.0;
        if (confidenceThresholdDebug >= 0.0 && EFX_Motion_Confidence(motion) < confidenceThresholdDebug)
            return float4(1.0, 0.6, 0.8, 1.0);
        float2 previousUV = EFX_Motion_PreviousUV(uv, motion);
        float2 halfTexel = ReShade::PixelSize * 0.5;
        if (previousUV.x < halfTexel.x || previousUV.y < halfTexel.y ||
            previousUV.x > 1.0 - halfTexel.x || previousUV.y > 1.0 - halfTexel.y)
            return float4(0.2, 0.4, 1.0, 1.0);
        float4 storedHistory = EFX_TAA_StoredHistoryTexel(previousUV);
        float2 storedDepthEpoch = tex2D(EFX_TAA_HistoryDepthSampler, previousUV).rg;
        // The freshness comparison reads THIS frame's tags: the technique's
        // pass order is Resolve -> StoreColor -> StoreDepth -> Output, so by
        // the time Output runs the history texels already carry the current
        // frame's tag/epoch (the former PreviousTag/PreviousEpochTag forms
        // compared tag(N) against tag(N-1), a difference of exactly 1 - the
        // white stale bucket fired for every pixel that passed the earlier
        // gates and the orange/green buckets below were unreachable).
        if (abs(storedHistory.a - EFX_TAA_CurrentTag()) >= 0.25
            || abs(storedDepthEpoch.g - EFX_TAA_CurrentEpochTag()) >= 0.25)
            return float4(1.0, 1.0, 1.0, 1.0);
        float weight = EFX_TAA_ResolvedWeight(uv);
        if (weight <= 0.0) return float4(1.0, 0.5, 0.0, 1.0);
        return float4(0.0, 1.0, 0.0, 1.0);
    }
    return EFX_DebugOutput(src, raw, finalColor, debugMode, 0.0.xxx, uv, EFX_FWActive,
                           depthState.layer, depthState.nearBound, depthState.farBound,
                           depthState.cull, depthState.usable);
}

technique EchelonFX_TemporalStabilization <
    enabled = false;
    ui_label = "EchelonFX | Temporal Stabilization";
    ui_tooltip =
        "********************************************************\n"
        "*                                                      *\n"
        "*          EchelonFX | Temporal Stabilization          *\n"
        "*                                                      *\n"
        "********************************************************\n"
        "\n"
        "Opt-in temporal denoising and stabilization driven\n"
        "by the shared motion-vector provider of\n"
        "'EchelonFX | Framework'.\n"
        "\n"
        "Temporal Stabilization: history-validated resolve\n"
        "Motion Blur (Estimated Flow): flow-based blur output\n"
        "\n"
        "Enable Motion Vectors in 'EchelonFX | Framework' and\n"
        "keep the framework ordered first. Press F9 to reseed\n"
        "history after enabling or on scene cuts. Three\n"
        "full-resolution history allocations make this a\n"
        "memory-heavy optional effect. The estimated flow is\n"
        "the provider's reprojection field,\n"
        "not engine-provided motion.\n"
        "\n"
        "********************************************************\n"
        "";
    // Enforce the category display order so the primary group leads, the
    // consumer-side Motion Vectors group sits between the primary group and
    // the Debanding & Dithering group, and Debug stays last (ReShade sorts
    // categories alphabetically by default; this annotation overrides that
    // order so the consumer-side temporal refinement controls stay grouped
    // with the primary group's history-stabilization cluster).
    ui_category_order = "Temporal Stabilization\0Motion Vectors\0Debanding & Dithering\0Debug\0";
>
{
    pass ResolveTemporal
    {
        VertexShader = PostProcessVS;
        PixelShader = EFX_TAA_Resolve;
        RenderTarget = EFX_TAA_Resolved;
    }
    pass StoreColorHistory
    {
        VertexShader = PostProcessVS;
        PixelShader = EFX_TAA_StoreColor;
        RenderTarget = EFX_TAA_HistoryColor;
    }
    pass StoreDepthHistory
    {
        VertexShader = PostProcessVS;
        PixelShader = EFX_TAA_StoreDepth;
        RenderTarget = EFX_TAA_HistoryDepth;
    }
    pass Output
    {
        VertexShader = PostProcessVS;
        PixelShader = EFX_TAA_Output;
    }
}
