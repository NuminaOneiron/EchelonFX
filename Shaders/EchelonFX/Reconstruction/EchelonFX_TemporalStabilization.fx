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

EchelonFX | Temporal Stabilization

Stabilizes detail by reprojecting validated frame history, or generates motion
blur from the published motion field.

===============================================================================*/

#include "../Core/EchelonFX_Kernel.fxh"
#include "../Core/EchelonFX_DepthUsable.fxh"
#include "../Core/EchelonFX_Neighborhood.fxh"
#include "../Core/EchelonFX_Motion.fxh"
#include "../Core/EchelonFX_RayTracingTemporal.fxh"
// EchelonFX_RayTracingTemporal.fxh provides the shared validated-history
// resolver and store-time neighborhood clamp. This effect does not ray-march,
// generate stochastic rays, or consume the lighting bus.

// ReShade pools matching descriptors across effect files without tracking
// technique lifetimes. Keep histories and any scratch that can collide with a
// live cross-effect handoff unpooled, even when that scratch is frame-local.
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

// Its full-resolution RGBA16F descriptor matches the shared USRR_Current
// handoff, so pooling could overwrite cross-effect reservoir data if effects
// are reordered. Keep this frame-local intermediate in a distinct allocation.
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
uniform int EFX_TAA_OutputMode < ui_category = "Temporal Stabilization"; ui_label = "Output Mode"; ui_type = "combo"; ui_items = "Temporal Stabilization\0Motion Blur (Estimated Flow)\0Filtered Motion Blur\0"; ui_tooltip =
        "Reprojects validated frame history to stabilize detail, or\n"
        "applies motion blur from the published motion field.\n"
        "Temporal Stabilization requires current, valid motion data.\n"
        "The two blur modes use published motion without history.";  ui_category_closed = 1;> = 0;
uniform int EFX_TAA_Quality < ui_category = "Temporal Stabilization"; ui_label = "Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip =
        "History validation uses 5/9/13/17 neighborhood samples\n"
        "from Performance through Ultra. Motion Blur uses 2/3/4/6\n"
        "taps per side; Filtered Motion Blur uses 8/16/24/32 taps.\n"
        "Global follows Framework Quality."; > = 1;
uniform float EFX_TAA_MotionBlurStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Temporal Stabilization"; ui_label = "Motion Blur Strength"; ui_min = 0.0; ui_max = 2.0; ui_step = 0.05; ui_tooltip =
        "Smear length of the Motion Blur output modes as a fraction\n"
        "of the published motion vector (1.0 places the farthest\n"
        "tap of the plain mode at the full previous position;\n"
        "Filtered Motion Blur also scales it by Shutter Angle /\n"
        "360); higher values trail further, 0 disables the blur.\n"
        "Ignored in stabilization mode.\n"
        "Vectors below 0.03 raw confidence\n"
        "produce no blur."; > = 0.75;
uniform float EFX_TAA_FilteredShutterAngle < __UNIFORM_SLIDER_FLOAT1 ui_category = "Temporal Stabilization"; ui_label = "Filtered Shutter Angle"; ui_min = 0.0; ui_max = 360.0; ui_step = 1.0; ui_tooltip =
        "Camera shutter angle used only by Filtered Motion Blur.\n"
        "The exposure interval scales the motion displacement as\n"
        "angle/360 of the frame-to-frame vector; 180 degrees is a\n"
        "half-frame shutter and 360 degrees exposes through the\n"
        "full frame interval."; > = 180.0;
uniform float EFX_TAA_FilteredShutterAsymmetry < __UNIFORM_SLIDER_FLOAT1 ui_category = "Temporal Stabilization"; ui_label = "Shutter Opening Bias"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Asymmetry of Filtered Motion Blur sample weighting. 0\n"
        "weights the shutter-open side, 0.5 is symmetric, and 1\n"
        "weights the shutter-close side. It never changes the\n"
        "center sample."; > = 0.5;
uniform float EFX_TAA_FilteredJitter < __UNIFORM_SLIDER_FLOAT1 ui_category = "Temporal Stabilization"; ui_label = "Filtered Sample Jitter"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Randomizes sample placement for Filtered Motion Blur while\n"
        "keeping a bounded motion streak. 0 gives evenly spaced\n"
        "samples; 1 uses the strongest low-discrepancy offset."; > = 0.5;
uniform float EFX_TAA_FilteredVelocityClip < __UNIFORM_SLIDER_FLOAT1 ui_category = "Temporal Stabilization"; ui_label = "Velocity Clip"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Optional: clip the filtered blur vector to valid 3x3\n"
        "neighbor bounds. Normal output is scoped to the active\n"
        "Framework region; Raw Effect diagnostics stay full-screen.\n"
        "0 keeps the published vector; 1 applies the full clip.\n"
        "With no valid neighbors, the vector remains unchanged."; > = 0.0;
uniform int EFX_TAA_HistoryStabilizationHeader < ui_type = "radio"; ui_category = "Temporal Stabilization"; ui_label = " "; ui_text = "\nTemporal Stabilization : History Stabilization"; ui_tooltip =
        "Section label, not a functional control. The settings\n"
        "below tune the Temporal Stabilization mode's history\n"
        "validation and are ignored by the Motion Blur mode."; > = 0;
uniform bool EFX_TAA_UseDepth < ui_category = "Temporal Stabilization"; ui_label = "Enable Depth Rejection"; ui_tooltip =
        "Rejects history when current and reprojected depth differ,\n"
        "reducing ghosting at moving silhouettes. Requires usable\n"
        "game depth. Off skips depth samples in the history store\n"
        "and keeps only the epoch tag for freshness checks. The\n"
        "Framework Depth Range may still sample depth for region\n"
        "gating. Re-enabling it needs one usable-depth frame to\n"
        "re-prime the depth history.\n"
        "Filtered Motion Blur also uses it: per-tap\n"
        "depth agreement weights the blur samples."; > = true;
uniform float EFX_TAA_HistoryBlend < __UNIFORM_SLIDER_FLOAT1 ui_category = "Temporal Stabilization"; ui_label = "Base History Contribution"; ui_min = 0.0; ui_max = 0.95; ui_step = 0.01; ui_tooltip =
        "Base fraction of the output taken from reprojected history.\n"
        "Shimmer Reduction can raise it by up to 0.12 in calm\n"
        "neighborhoods; motion confidence and color/depth agreement\n"
        "reduce it per pixel. Higher values smooth more but can\n"
        "lengthen trails."; > = 0.82;
uniform bool EFX_TAA_FrameTimeNormalized < ui_category = "Temporal Stabilization"; ui_label = "Frame-Time Normalized Feedback"; ui_tooltip =
        "Reinterprets Base History Contribution as a per-frame\n"
        "quantity at a 16.7 ms reference, so the ghost/shimmer\n"
        "balance stays constant across frame rates (the same\n"
        "normalization the Reflections, GI, AO and reservoir\n"
        "temporal consumers use). Off (the default) keeps the raw\n"
        "slider value."; > = false;
uniform float EFX_TAA_FrameTimeMs < source = "frametime"; hidden = true; >;
uniform float EFX_TAA_ColorReject < __UNIFORM_SLIDER_FLOAT1 ui_category = "Temporal Stabilization"; ui_label = "Color Change Rejection"; ui_min = 0.5; ui_max = 16.0; ui_step = 0.5; ui_tooltip =
        "How strongly a color difference between the current pixel\n"
        "and its clamped history reduces history reuse. Higher\n"
        "values reject more (less ghosting, more noise and\n"
        "shimmer)."; > = 5.0;
uniform float EFX_TAA_ShimmerReduction < __UNIFORM_SLIDER_FLOAT1 ui_category = "Temporal Stabilization"; ui_label = "Temporal Shimmer Reduction"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "In calm neighborhoods (small local color range) lifts the\n"
        "history weight toward Base History Contribution plus 0.12 to\n"
        "calm subpixel shimmer. 0 disables it. High values soften\n"
        "fine detail; requires valid published motion vectors and\n"
        "confidence."; > = 0.25;
uniform int EFX_TAA_HistoryWeighting < ui_category = "Temporal Stabilization"; ui_label = "History Weighting"; ui_type = "combo"; ui_items = "Uniform\0Inverse-Luminance\0"; ui_tooltip =
        "Uniform keeps the fixed history weight. Inverse-Luminance\n"
        "scales the final history weight by 1/(1+luma), so bright\n"
        "stale history cannot keep a bright trail alive while dark\n"
        "regions keep full stabilization. No extra texture fetches\n"
        "either way."; > = 0;
uniform float EFX_TAA_DepthReject < __UNIFORM_SLIDER_FLOAT1 ui_category = "Temporal Stabilization"; ui_label = "Depth Change Rejection"; ui_min = 0.0; ui_max = 16.0; ui_step = 0.5; ui_tooltip =
        "How strongly a relative depth change between the current\n"
        "pixel and its reprojected history reduces history reuse.\n"
        "Requires valid depth and Enable Depth Rejection. Higher\n"
        "values reject more.\n"
        "Filtered Motion Blur reuses it at one-eighth\n"
        "strength as its per-tap depth edge stop."; > = 5.0;
uniform float EFX_TAA_VarianceClamp < __UNIFORM_SLIDER_FLOAT1 ui_category = "Temporal Stabilization"; ui_label = "Variance Clamp"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Resolve-time variance clamp: tightens the history clamp\n"
        "box to the 3x3 neighborhood's mean -/+ (gamma*sigma +\n"
        "0.15*|mean|) per channel, so a single bright tap cannot\n"
        "widen the box and legitimize a ghost. The dial scales\n"
        "gamma as 1 + value. 0 disables it and keeps the plain\n"
        "neighborhood box. Adds 9 neighborhood fetches when active."; > = 0.0;
uniform float EFX_TAA_ClampPadding < __UNIFORM_SLIDER_FLOAT1 ui_category = "Temporal Stabilization"; ui_label = "History Clamp Padding"; ui_min = 0.0; ui_max = 0.1; ui_step = 0.005; ui_tooltip =
        "Resolve-time padding of the history clamp box: the\n"
        "quality-tier neighborhood (5/9/13/17 taps) min/max box\n"
        "widens by this amount per side\n"
        "before the history is clamped into it - the core\n"
        "ghost-versus-shimmer tradeoff of the resolve."; > = 0.02;
uniform bool EFX_TAA_YCoCgResolveClamp < ui_category = "Temporal Stabilization"; ui_label = "YCoCg Resolve Clamp"; ui_tooltip =
        "Clamps the history's chroma (Co/Cg) tightly into the\n"
        "neighborhood's own chroma range while its luma keeps the\n"
        "padded clamp box, so colored ghosts (the ones an RGB box\n"
        "admits because each channel individually fits) are\n"
        "rejected as fast as gray ones. The resolve-time sibling\n"
        "of the Motion Vectors group's store-time History Clamp.\n"
        "Off (the default) keeps the plain RGB box clamp."; > = false;
// Motion Vectors group (consumer-side temporal refinement controls). The
// shared provider always owns publication and base validity. The optional
// confidence threshold adds consumer-side rejection to history and blur
// consumers inside the active Framework depth region; it cannot restore
// unpublished vectors. History Detail Recovery, Adaptive Feedback and
// History Clamp are opt-in
// temporal refinements. Their disabled defaults preserve the base resolve;
// enabled controls refine filtering without adding resolve/store passes.
uniform bool EFX_TAA_OverrideMotion < ui_category = "Motion Vectors"; ui_category_toggle = 1; ui_label = "Override Motion Confidence"; ui_tooltip =
        "Adds a local minimum-confidence gate to vectors used by\n"
        "history stabilization and motion blur, only inside this\n"
        "effect's active Framework depth region. Provider publication\n"
        "and validity gates always remain in force; unpublished\n"
        "vectors cannot be restored. Disabled: no extra threshold.";  ui_category_closed = 1;> = false;
uniform float EFX_TAA_MotionConfidence < __UNIFORM_SLIDER_FLOAT1 ui_category = "Motion Vectors"; ui_label = "Confidence Threshold"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Reject lower-confidence published vectors used by history\n"
        "stabilization and motion blur, only inside the active\n"
        "Framework depth region. 0 adds no extra rejection; 1\n"
        "requires near-exact matches. Provider validity still applies.\n"
        "Active only while Override Motion Confidence is enabled."; > = 0.5;
// Keep the historic uniform name for preset compatibility; this is a local
// detail-recovery control, not a Catmull-Rom interpolation filter.
uniform float EFX_TAA_CatmullStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Motion Vectors"; ui_label = "History Detail Recovery"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Adds a four-texel detail correction to bilinearly\n"
        "reprojected history by boosting the difference between\n"
        "the bilinear sample and the mean of its four enclosing\n"
        "texel centers. 0 preserves bilinear history and adds no\n"
        "fetches; higher values can restore detail but may amplify\n"
        "history noise or ringing."; > = 0.0;
uniform float EFX_TAA_AdaptiveFeedback < __UNIFORM_SLIDER_FLOAT1 ui_category = "Motion Vectors"; ui_label = "Adaptive Feedback"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Drops the history weight toward 70 percent of its value in\n"
        "high-variance neighborhoods (luma variance of the 5-tap\n"
        "cross already sampled for the clamp), so changing scenes\n"
        "re-converge faster while flat regions keep full\n"
        "stabilization. 0 disables it. No extra texture fetches."; > = 0.0;
uniform int EFX_TAA_HistoryClamp < ui_category = "Motion Vectors"; ui_label = "History Clamp"; ui_type = "combo"; ui_items = "Padded Range\0Variance Moments\0YCoCg Variance\0"; ui_tooltip =
        "Neighborhood clamp applied when the resolved color is\n"
        "written into the history (the standard TAA ghosting guard,\n"
        "9 fetches)."; > = 0;
uniform bool EFX_TAA_AlignedClamp < ui_category = "Motion Vectors"; ui_label = "Motion-Aligned Clamp Box"; ui_tooltip =
        "Samples the resolve-time clamp neighborhood around the\n"
        "reprojected history position instead of the current pixel,\n"
        "so a moving surface's clamp box tracks its own history and\n"
        "ghost trails on subpixel and moderate motion shrink. On\n"
        "moving edges the box can read slightly softer because the\n"
        "neighborhood spans the motion path."; > = false;
uniform float EFX_TAA_MotionDecay < __UNIFORM_SLIDER_FLOAT1 ui_category = "Motion Vectors"; ui_label = "Motion Decay"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Reduces the history weight in proportion to the apparent\n"
        "motion speed (pixels per frame; 256 pixels per frame\n"
        "removes the history entirely), so fast pans do not smear\n"
        "into trails while slow motion keeps the full history\n"
        "weight. 0 disables it."; > = 0.0;
uniform bool EFX_TAA_VelocityReject < ui_category = "Motion Vectors"; ui_label = "Velocity Rejection"; ui_tooltip =
        "Rejects history whose motion vector at the reprojected\n"
        "position disagrees with the current pixel's own vector\n"
        "(parallax-aware rejection): a fast-moving silhouette can\n"
        "pass the color and depth checks with a same-colored\n"
        "surface moving at a different speed, and this rejects\n"
        "exactly those ghosts. Needs valid published motion.\n"
        ""; > = false;
uniform float EFX_TAA_VelocityRejectThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Motion Vectors"; ui_label = "Velocity Rejection Threshold"; ui_min = 0.25; ui_max = 8.0; ui_step = 0.25; ui_tooltip =
        "Motion-vector disagreement, in pixels per frame, at which\n"
        "the history is fully rejected. Below it the history weight\n"
        "fades proportionally. Only active while Velocity Rejection\n"
        "is enabled.\n"
        ""; > = 2.0;
uniform bool EFX_TAA_DisocclusionRescue < ui_category = "Motion Vectors"; ui_label = "Disocclusion Rescue"; ui_tooltip =
        "Pixels with an invalid published vector (typically just\n"
        "revealed as an occluder moves away) borrow the valid\n"
        "vector of the nearest-depth neighbor in their 3x3\n"
        "neighborhood, so disocclusion edges keep their history\n"
        "instead of dropping to the current frame for a frame.\n"
        "Needs usable depth."; > = false;
// Debanding & Dithering group (Override toggle first; inherits the framework globals while OFF).
uniform bool EFX_TAA_OverrideDD < ui_category = "Debanding & Dithering"; ui_category_toggle = 1; ui_label = "Override Debanding & Dithering"; ui_tooltip =
        "When enabled, local settings apply only within this\n"
        "effect's active Framework depth region. Otherwise, the\n"
        "full-screen Framework settings apply.";  ui_category_closed = 1;> = false;
uniform int EFX_TAA_DebandMode < ui_category = "Debanding & Dithering"; ui_label = "Debanding System"; ui_type = "combo"; ui_items = "Off\0Standard\0Advanced\0"; ui_tooltip =
        "Debanding applied to this effect's output: Off costs\n"
        "nothing; Standard runs one neighborhood pass at the\n"
        "resolved sampling quality; Advanced adds a second pass at\n"
        "doubled radius for wider banding steps. Applies only while\n"
        "'Override Debanding & Dithering' is enabled."; > = 0;
uniform float EFX_TAA_DebandStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Debanding Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "How far neighborhood samples within the detection\n"
        "threshold pull this effect's output toward the local\n"
        "average (0 = no change, 1 = full pull). Applies only while\n"
        "'Override Debanding & Dithering' is enabled."; > = 0.75;
uniform float EFX_TAA_DebandThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Banding Detection Threshold"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.05; ui_tooltip =
        "Maximum distance, in LSB units of the output bit depth,\n"
        "for a neighborhood sample to count as banding evidence;\n"
        "larger differences are preserved as detail. Applies only\n"
        "while 'Override Debanding & Dithering' is enabled."; > = 1.0;
uniform int EFX_TAA_DebandSampling < ui_category = "Debanding & Dithering"; ui_label = "Sampling Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip =
        "Tap count of the debanding neighborhood: Performance and\n"
        "Balanced sample 4 taps in one iteration, Quality and Ultra\n"
        "run two iterations (8 taps) with Ultra fading acceptance\n"
        "smoothly. Global follows the shared quality level of\n"
        "'EchelonFX | Framework'. Applies only while 'Override\n"
        "Debanding & Dithering' is enabled."; > = 4;
uniform int EFX_TAA_DitherMode < ui_category = "Debanding & Dithering"; ui_label = "Dithering System"; ui_type = "combo"; ui_items = "Off\0Ordered\0Blue Noise\0"; ui_tooltip =
        "Dither added to this effect's output after debanding: Off,\n"
        "Ordered (deterministic 8x8 Bayer) or Blue Noise\n"
        "(high-pass-ranked blue-noise tile). Both are temporally\n"
        "stable and bounded to half an LSB of the output bit depth.\n"
        "Applies only while 'Override Debanding & Dithering' is\n"
        "enabled."; > = 0;
uniform float EFX_TAA_DitherStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Dithering Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Dither amplitude: 1.0 is the full +/-0.5 LSB of the output\n"
        "bit depth. Applies only while 'Override Debanding &\n"
        "Dithering' is enabled."; > = 1.0;
uniform int EFX_TAA_OutputBitDepth < ui_category = "Debanding & Dithering"; ui_label = "Output Bit Depth"; ui_type = "combo"; ui_items = "Auto\06-bit\08-bit\010-bit\016-bit\0"; ui_tooltip =
        "Bit depth the debanding threshold and dither amplitude\n"
        "refer to: Auto uses the back-buffer depth (10 bits on\n"
        "HDR10 encodings, FP16 precision on scRGB); the manual\n"
        "entries override the detection. Applies only while\n"
        "'Override Debanding & Dithering' is enabled."; > = 0;

uniform int EFX_TAA_Debug < ui_category = "Debug"; ui_label = "Debug View"; ui_type = "combo"; ui_items = "Normal\0Split Screen A/B\0Raw Effect\0Absolute Difference\0Signed Contribution\0Depth Buffer\0Published Motion Vectors\0Motion Confidence\0Motion Validity / Publication\0Reprojected History\0History Contribution\0History Rejection Reasons\0Banding Detection\0Debanding Contribution\0Dithering Signal\0"; ui_tooltip =
        "0-5: Normal, Split Screen A/B, Raw Effect, Absolute\n"
        "Difference, Signed Contribution, Depth Buffer.\n"
        "6-8: Published Motion Vectors, Motion Confidence, Motion\n"
        "Validity / Publication. 9-11: Reprojected History,\n"
        "History Contribution, History Rejection Reasons.\n"
        "12-14: Banding Detection, Debanding Contribution,\n"
        "Dithering Signal.";  ui_category_closed = 1;> = 0;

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
    // [branch]: uniform-coherent bypass; guarantees the resolve chain below
    // is skipped rather than speculatively evaluated and selected.
    [branch] if (EFX_TAA_ResetHistory)
        return float4(src.rgb, 0.0);
    // In motion-blur mode the published vectors still drive the blur, but
    // temporal accumulation is bypassed for output.
    // [branch]: same guarantee for the motion-blur output modes.
    [branch] if (EFX_TAA_OutputMode == 1 || EFX_TAA_OutputMode == 2)
        return float4(src.rgb, 0.0);

    // Uniform-coherent zero-feedback fold: with Base History Contribution 0 AND
    // Temporal Shimmer Reduction 0 the final history weight is provably 0
    // under every weighting policy - the ceiling enters the weight
    // multiplicatively and the shimmer-target term (the only expression that
    // can lift a zero ceiling) is gated by ShimmerReduction - so the resolve
    // output is exactly (src, 0), the same result any rejected pixel
    // produces. The motion sample, the rescue scan, the reprojection, the
    // history fetch, the freshness check and the 5-17 sample clamp
    // neighborhood all fold out; the store pass keeps its documented
    // alpha-gated clamp skip.
    // [branch]: the zero-feedback fold - the motion sample, rescue scan,
    // reprojection, history fetch and the 5-17-tap clamp neighborhood all
    // stay skipped instead of being speculatively evaluated.
    [branch] if (EFX_TAA_HistoryBlend <= 0.0 && EFX_TAA_ShimmerReduction <= 0.0)
        return float4(src.rgb, 0.0);

    // Framework control resolution for this pass's own quality tier: the
    // history-clamp neighborhood is a QUALITY feature, so it must resolve
    // through the shared EFX_Kernel_Quality mechanism like every other
    // quality-gated effect.
    // Resolve Global quality using the framework's current active state so
    // this pass matches the output pass. The full control trio also supplies
    // the depth-routing value consumed by the agreement test below.
    float4 EFX_FW0R = EFX_Kernel_Texel(0);
    float4 EFX_FW1R = EFX_Kernel_Texel(1); // depth-agreement routing (EFX_Kernel_DepthUsable below)
    float4 EFX_FW2R = EFX_Kernel_Texel(2);
    const bool EFX_FWActiveR = EFX_Kernel_FrameworkActive(EFX_FW0R, EFX_TAA_FrameCount);
    const int quality = EFX_Kernel_Quality(EFX_TAA_Quality, EFX_FWActiveR, (int)EFX_FW2R.z, EFX_KERNEL_QUALITY);

    // Provider publication and base validity are always required. A stricter
    // consumer confidence threshold is evaluated only after in-frame
    // reprojection, only inside the active Framework depth region, and only
    // when the toggle is enabled with a threshold greater than zero.
    if (!EFX_Motion_Published(EFX_TAA_FrameCount))
        return float4(src.rgb, 0.0);
    float4 motion = EFX_Motion_Sample(uv);
    const bool temporalDepthUsable = EFX_Kernel_DepthUsable(
        EFX_TAA_DepthAvailable, EFX_FWActiveR, EFX_FW1R);
    float currentDepth = 0.0;
    bool currentDepthFetched = false;

    // Optional disocclusion rescue: when the center vector is invalid,
    // select the nearest-depth valid neighbor vector. Reuse its center-depth
    // sample for later depth rejection when both consumers need it.
    if (EFX_TAA_DisocclusionRescue && !EFX_Motion_IsValid(motion) && temporalDepthUsable)
    {
        currentDepth = EFX_SampleDepth(uv);
        currentDepthFetched = true;
        motion = EFX_Motion_DilateNearest(uv, currentDepth);
    }
    if (!EFX_Motion_IsValid(motion) || EFX_Motion_Confidence(motion) <= 0.0)
        return float4(src.rgb, 0.0);

    // Use the shared reprojection helper so temporal consumers apply the
    // same half-texel frame bounds. Out-of-frame coordinates are rejected,
    // never wrapped.
    float2 previousUV;
    if (!EFX_Motion_ReprojectionInFrame(uv, motion, previousUV))
        return float4(src.rgb, 0.0);

    // The local confidence override follows the same Framework depth region
    // as the final composite. Outside that region, the shared provider's
    // global validity/confidence contract remains authoritative.
    bool overrideRegionActive = true;
    if (EFX_TAA_OverrideMotion && EFX_TAA_MotionConfidence > 0.0)
    {
        const EFX_DepthState overrideDepthState = EFX_Kernel_DepthState(
            false, 0, 0.0, 1.0, 0.02, EFX_TAA_DepthAvailable,
            EFX_FWActiveR, EFX_FW0R, EFX_FW1R);
        const bool overrideRegionNeedsDepth = overrideDepthState.usable
            && (overrideDepthState.layer > 0 || overrideDepthState.baseline > 0.0);
        if (overrideRegionNeedsDepth && !currentDepthFetched)
        {
            currentDepth = EFX_SampleDepth(uv);
            currentDepthFetched = true;
        }
        overrideRegionActive = EFX_Kernel_DepthGateD(
            currentDepth, overrideDepthState, 1.0) > 0.0;
    }
    const float confidenceThreshold = (EFX_TAA_OverrideMotion
        && EFX_TAA_MotionConfidence > 0.0 && overrideRegionActive)
        ? EFX_TAA_MotionConfidence : -1.0;
    if (confidenceThreshold >= 0.0 && EFX_Motion_Confidence(motion) < confidenceThreshold)
        return float4(src.rgb, 0.0);

    float4 previousHistory = tex2D(EFX_TAA_HistoryColorLinear, previousUV);
    // Full history freshness: while the technique runs, its store pass wrote
    // every history texel LAST frame, so a current history always carries the
    // previous frame's exact tag (1..2047, exactly representable) in the
    // color alpha and the previous frame's epoch tag in the depth history's
    // green channel. The tag term rejects the unseeded case (a freshly
    // allocated store reads exactly 0 - no valid tag is ever 0); the epoch
    // term rejects a stale tag's 2047-frame wrap, so an effect disabled for
    // a full tag period cannot re-validate its stale history for a single
    // frame. A rejected history falls back to the current frame (weight 0).
    float2 previousDepthEpoch = tex2D(EFX_TAA_HistoryDepthSampler, previousUV).rg;
    if (abs(previousHistory.a - EFX_TAA_PreviousTag()) >= 0.25
        || abs(previousDepthEpoch.g - EFX_TAA_PreviousEpochTag()) >= 0.25)
        return float4(src.rgb, 0.0);
    // Optional history detail recovery: compare the bilinear history sample
    // with the mean of its four enclosing texel centers, then add a scaled
    // high-pass detail term. Zero strength is exactly the original bilinear
    // history path and skips all four extra fetches. Keep this after the
    // history freshness test so rejected history never pays for those reads.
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
    // current-pixel box.
    // Keep the clamp seed aligned with the neighborhood location. A moving
    // surface must not inherit the current pixel's color when the clamp box
    // is deliberately centered at its reprojected history position.
    const float2 clampCenter = EFX_TAA_AlignedClamp ? previousUV : uv;
    float3 clampSeed = src.rgb;
    if (EFX_TAA_AlignedClamp)
        clampSeed = EFX_SampleColor(clampCenter).rgb;
    float3 historyMin = clampSeed;
    float3 historyMax = clampSeed;
    // YCoCg neighborhood box (opt-in, same taps as the RGB box): the resolve
    // clamp below uses its chroma range to reject colored ghosts. Only read
    // while YCoCg Resolve Clamp is enabled; the folds are uniform-gated.
    float3 yccMin = 0.0.xxx;
    float3 yccMax = 0.0.xxx;
    float2 px = ReShade::PixelSize;
    float3 n = EFX_SampleColor(clampCenter - float2(0.0, px.y)).rgb;
    float3 s = EFX_SampleColor(clampCenter + float2(0.0, px.y)).rgb;
    float3 e = EFX_SampleColor(clampCenter + float2(px.x, 0.0)).rgb;
    float3 w = EFX_SampleColor(clampCenter - float2(px.x, 0.0)).rgb;
    historyMin = min(historyMin, min(min(n, s), min(e, w)));
    historyMax = max(historyMax, max(max(n, s), max(e, w)));
    if (EFX_TAA_YCoCgResolveClamp)
    {
        yccMin = yccMax = EFX_RT_RGBtoYCoCg(clampSeed);
        float3 yccN = EFX_RT_RGBtoYCoCg(n);
        float3 yccS = EFX_RT_RGBtoYCoCg(s);
        float3 yccE = EFX_RT_RGBtoYCoCg(e);
        float3 yccW = EFX_RT_RGBtoYCoCg(w);
        yccMin = min(yccMin, min(min(yccN, yccS), min(yccE, yccW)));
        yccMax = max(yccMax, max(max(yccN, yccS), max(yccE, yccW)));
    }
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
        if (EFX_TAA_YCoCgResolveClamp)
        {
            float3 a = EFX_RT_RGBtoYCoCg(ne);
            float3 b = EFX_RT_RGBtoYCoCg(nw);
            float3 c = EFX_RT_RGBtoYCoCg(se);
            float3 d = EFX_RT_RGBtoYCoCg(sw);
            yccMin = min(yccMin, min(min(a, b), min(c, d)));
            yccMax = max(yccMax, max(max(a, b), max(c, d)));
        }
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
        if (EFX_TAA_YCoCgResolveClamp)
        {
            float3 a = EFX_RT_RGBtoYCoCg(n2);
            float3 b = EFX_RT_RGBtoYCoCg(s2);
            float3 c = EFX_RT_RGBtoYCoCg(e2);
            float3 d = EFX_RT_RGBtoYCoCg(w2);
            yccMin = min(yccMin, min(min(a, b), min(c, d)));
            yccMax = max(yccMax, max(max(a, b), max(c, d)));
        }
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
        if (EFX_TAA_YCoCgResolveClamp)
        {
            float3 a = EFX_RT_RGBtoYCoCg(ne2);
            float3 b = EFX_RT_RGBtoYCoCg(nw2);
            float3 c = EFX_RT_RGBtoYCoCg(se2);
            float3 d = EFX_RT_RGBtoYCoCg(sw2);
            yccMin = min(yccMin, min(min(a, b), min(c, d)));
            yccMax = max(yccMax, max(max(a, b), max(c, d)));
        }
    }
    // Optional variance clamp: intersect the quality-ladder bounds with a
    // 3x3 moments box (mean +/- gamma*sigma plus a relaxed mean term). A zero
    // setting leaves the existing neighborhood clamp unchanged; positive
    // values can only tighten the history interval.
    if (EFX_TAA_VarianceClamp > 0.0)
    {
        float3 momentsMean, momentsVar, momentsLo, momentsHi;
        // Use the same sample center as the quality-ladder bounds. When
        // motion alignment is enabled, both statistics then describe the
        // reprojected surface rather than mixing current and historical regions.
        EFX_NeighborhoodMoments(ReShade::BackBuffer, clampCenter, momentsMean, momentsVar, momentsLo, momentsHi);
        float3 momentsSigma = sqrt(momentsVar);
        float3 gammaScale = 1.0.xxx + EFX_TAA_VarianceClamp;
        float3 momentsBoxLo = momentsMean - (EFX_RT_TEMPORAL_MOMENT_GAMMA * gammaScale * momentsSigma + EFX_RT_TEMPORAL_MOMENT_RELAX * abs(momentsMean));
        float3 momentsBoxHi = momentsMean + (EFX_RT_TEMPORAL_MOMENT_GAMMA * gammaScale * momentsSigma + EFX_RT_TEMPORAL_MOMENT_RELAX * abs(momentsMean));
        // The intersection can be empty at sharp moving edges. Keep the original
        // ordered bounds for any channel whose two boxes do not overlap;
        // clamp() requires lower <= upper component-wise.
        float3 tightenedHistoryMin = max(historyMin, momentsBoxLo);
        float3 tightenedHistoryMax = min(historyMax, momentsBoxHi);
        float3 overlapMask = step(tightenedHistoryMin, tightenedHistoryMax);
        historyMin = lerp(historyMin, tightenedHistoryMin, overlapMask);
        historyMax = lerp(historyMax, tightenedHistoryMax, overlapMask);
    }
    // The padding widens the clamp box by the History Clamp Padding control
    // (the ghost-vs-shimmer tradeoff: 0 trusts the neighborhood box exactly -
    // fastest history rejection, but a noisy box shimmers; wider pads admit
    // more history through partial-coverage frames - calmer image, slower
    // ghost rejection).
    float3 historyClamped = clamp(previousHistory.rgb, historyMin - EFX_TAA_ClampPadding, historyMax + EFX_TAA_ClampPadding);
    // Opt-in chroma-tight clamp (bit-identical at the default false): luma
    // keeps the padded RGB-box result above; chroma is bounded by the
    // neighborhood's own YCoCg chroma range (no padding - colored ghosts
    // are the RGB box's blind spot, since each channel can individually fit
    // while the hue is wrong). The round trip is exact (integer transform).
    if (EFX_TAA_YCoCgResolveClamp)
    {
        float3 yccHistory = EFX_RT_RGBtoYCoCg(historyClamped);
        yccHistory.yz = clamp(yccHistory.yz, yccMin.yz, yccMax.yz);
        historyClamped = EFX_RT_YCoCgtoRGB(float3(yccHistory.x, yccHistory.yz));
    }

    float colorDelta = max(abs(src.r - historyClamped.r), max(abs(src.g - historyClamped.g), abs(src.b - historyClamped.b)));
    float colorAgreement = saturate(1.0 - colorDelta * EFX_TAA_ColorReject);
    float depthAgreement = 1.0;

    // Current depth is sampled only when the region gate, disocclusion
    // rescue or depth-based history rejection needs it. Reuse the same value
    // across those consumers when their predicates overlap.
    if (EFX_TAA_UseDepth && temporalDepthUsable)
    {
        if (!currentDepthFetched)
        {
            currentDepth = EFX_SampleDepth(uv);
            currentDepthFetched = true;
        }
        // The depth-history fetch was hoisted into the freshness check above
        // because its epoch tag is also required there.
        float previousDepth = previousDepthEpoch.r;
        float relativeDepthDelta = abs(currentDepth - previousDepth) / max(abs(currentDepth), 0.025);
        depthAgreement = saturate(1.0 - relativeDepthDelta * EFX_TAA_DepthReject);
    }

    // Opt-in frame-time normalization (the suite's shared temporal
    // contract): reinterprets the base contribution as a per-16.7ms-frame
    // quantity so the ghost/shimmer tradeoff (and the shimmer target derived
    // from the same base) does not drift with the frame rate.
    float baseHistoryBlend = EFX_TAA_HistoryBlend;
    [flatten] if (EFX_TAA_FrameTimeNormalized)
        baseHistoryBlend = EFX_TimeNormalizedHistoryWeight(EFX_TAA_HistoryBlend, EFX_TAA_FrameTimeMs);
    float historyWeight = baseHistoryBlend * motion.b * colorAgreement * depthAgreement;
    // Stable-neighborhood weighting reduces subpixel shimmer without indiscriminately
    // blurring edges. It uses neighborhood range as a cheap stability proxy, not true
    // sample variance; color/depth rejection still gates the additional history weight.
    float3 localSpan = max(historyMax - historyMin, 0.0);
    float localVariation = max(localSpan.r, max(localSpan.g, localSpan.b));
    float calmRegion = saturate(1.0 - localVariation * 8.0);
    float shimmerGate = EFX_TAA_ShimmerReduction * calmRegion * colorAgreement * depthAgreement * motion.b;
    float shimmerTarget = min(0.95, baseHistoryBlend + 0.12);
    historyWeight = lerp(historyWeight, max(historyWeight, shimmerTarget), shimmerGate);
    // Variance-aware feedback modulation: reduce history weight in
    // high-variance regions so changing edges converge faster. The variance
    // uses neighborhood samples already held for the history clamp, adding
    // arithmetic but no texture fetches. 0 leaves the base weighting intact.
    if (EFX_TAA_AdaptiveFeedback > 0.0)
    {
        // Local first/second moments from the five axial luma taps already in
        // register (the clamp's center + its four axial taps - clampSeed and
        // n/s/e/w fetched for the history clamp above): the variance proxy is
        // zero-fetch (no extra texture reads). Centering on clampSeed keeps the
        // moments spatial when the clamp box is motion-aligned (previousUV)
        // instead of mixing in the current-vs-history displacement.
        float lC = EFX_Luma(clampSeed);
        float lN = EFX_Luma(n);
        float lS = EFX_Luma(s);
        float lE = EFX_Luma(e);
        float lW = EFX_Luma(w);
        // Center the five-sample moments on the center luminance. This
        // avoids subtracting two large, nearly equal HDR quantities.
        float dN = lN - lC, dS = lS - lC, dE = lE - lC, dW = lW - lC;
        float meanDelta = (dN + dS + dE + dW) * 0.2;
        float secondMomentDelta = (dN*dN + dS*dS + dE*dE + dW*dW) * 0.2;
        float variance = max(secondMomentDelta - meanDelta * meanDelta, 0.0);
        float varianceConfidence = saturate(variance * 200.0);
        historyWeight *= lerp(1.0, 0.7, varianceConfidence * EFX_TAA_AdaptiveFeedback);
    }
    // Optional motion-distance decay reduces history retention as apparent
    // velocity rises, limiting trails during fast pans. A zero setting keeps
    // the base history weighting unchanged.
    if (EFX_TAA_MotionDecay > 0.0)
        historyWeight *= 1.0 - saturate(EFX_Motion_VelocityPixels(motion) / EFX_RT_TEMPORAL_MOTION_PIXELS) * EFX_TAA_MotionDecay;
    // Opt-in velocity-dilated history rejection (parallax-aware): the motion
    // field at the REPROJECTED position must agree with the current pixel's
    // own vector - a same-colored surface moving at a different speed is not
    // the same surface, and exactly those fast-silhouette ghosts slip past
    // the color/depth checks. One extra motion-field fetch, only while the
    // toggle is on and the history is otherwise accepted; an invalid vector
    // at the reprojected position leaves the weight untouched (the
    // disocclusion rescue and color/depth checks own that case).
    [branch] if (EFX_TAA_VelocityReject && historyWeight > 0.0)
    {
        float4 previousMotion = EFX_Motion_Sample(previousUV);
        if (EFX_Motion_IsValid(previousMotion))
        {
            float2 deltaPixels = (motion.rg - previousMotion.rg)
                               * float2(BUFFER_WIDTH, BUFFER_HEIGHT);
            historyWeight *= 1.0 - saturate(length(deltaPixels)
                                            / max(EFX_TAA_VelocityRejectThreshold, 0.25));
        }
    }
    // Inverse-luminance history weighting (opt-in, the
    // temporal-supersampling lineage). Applied last so it
    // modulates the final history contribution: a stale bright history pixel
    // cannot keep a bright trail alive through the neighborhood clamp. The
    // Uniform setting (0) skips this path and preserves the base weighting.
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
    // The depth channel is consumed only when depth rejection is enabled.
    // Keep Framework control reads and the depth sample behind that toggle.
    if (EFX_TAA_UseDepth)
    {
        float4 _sdFw0 = EFX_Kernel_Texel(0);
        // Freshness-aware Framework verdict: ignore stale depth routing after
        // the Framework technique stops publishing.
        bool _sdFwActive = EFX_Kernel_FrameworkActive(_sdFw0, EFX_TAA_FrameCount);
        float4 _sdFw1 = EFX_Kernel_Texel(1);
        if (EFX_Kernel_DepthUsable(EFX_TAA_DepthAvailable, _sdFwActive, _sdFw1))
            depth = EFX_SampleDepth(uv);
    }
    // The epoch tag is always published for freshness validation, even when
    // depth rejection is disabled and the depth channel remains zero.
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

// Read the previous-frame depth/epoch payload through one shared sampling site.
// Reprojected History and History Rejection Reasons are mutually exclusive
// diagnostics, but keeping their identical fetch in one helper prevents drift.
float2 EFX_TAA_StoredHistoryDepthEpoch(float2 previousUV)
{
    return tex2D(EFX_TAA_HistoryDepthSampler, previousUV).rg;
}

// Add one valid motion vector to the component-wise neighborhood
// interval. The first valid sample seeds the interval; later samples widen it.
void EFX_TAA_AccumulateVelocityNeighbor(float4 sampleMotion,
                                        inout float2 minMotion,
                                        inout float2 maxMotion,
                                        inout bool hasValidNeighbor)
{
    // Ternary selection avoids a divergent per-neighbor branch and prevents
    // invalid vector components from entering the bounds.
    const bool valid = EFX_Motion_IsValid(sampleMotion) && sampleMotion.b > 0.0;
    minMotion = valid ? min(minMotion, sampleMotion.rg) : minMotion;
    maxMotion = valid ? max(maxMotion, sampleMotion.rg) : maxMotion;
    hasValidNeighbor = hasValidNeighbor || valid;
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
    int debugMode = EFX_Kernel_Debug(EFX_TAA_Debug, EFX_FWActive, (int)EFX_FW2.a);
    // The shared screenshot guard (EFX_DebugOutput collapses views 2 and up to
    // Normal during a capture) also has to cover this effect's own early-return
    // diagnostic views, so it is applied to debugMode here. The capture flag
    // is fetched once and handed to the final debug compositor, which would
    // otherwise re-fetch the same texel.
    float4 fw9 = float4(1.0, 0.0, 0.5, 0.0);
    [branch] if (debugMode >= 2 && EFX_FWActive)
    {
        fw9 = EFX_Kernel_Texel(9);
        if (fw9.w > 0.5)
            debugMode = 0;
    }
    // Debanding & Dithering resolution through the shared kernel contract
    // Pooled Debanding & Dithering control-texel fetches: texels 4/5 are
    // consumed only while Override DD is enabled or a shared DD diagnostic
    // view is selected, so their fetches fold into that condition
    // (bit-identical: the state the skipped fetches would resolve is never
    // consumed - the composite path applies no local DD while the override
    // is off).
    const bool ddNeeded = EFX_TAA_OverrideDD || (debugMode >= 12 && debugMode <= 14);
    float4 EFX_FW4 = ddNeeded ? EFX_Kernel_Texel(4) : float4(0.0, 0.0, 0.0, 0.0);
    // Texel 5 is consumed only by the override-off preview (every texel-5
    // field routes to the local controls under the override), so its fetch
    // folds into that condition.
    float4 EFX_FW5 = (ddNeeded && !EFX_TAA_OverrideDD) ? EFX_Kernel_Texel(5) : float4(0.0, 0.0, 0.0, 0.0);
    const EFX_DebandDitherState ddState = EFX_Kernel_DebandDitherState(EFX_TAA_OverrideDD, EFX_TAA_DebandMode, EFX_TAA_DebandStrength, EFX_TAA_DebandThreshold, EFX_TAA_DebandSampling, EFX_TAA_DitherMode, EFX_TAA_DitherStrength, EFX_TAA_OutputBitDepth, EFX_FWActive, EFX_FW4, EFX_FW5, (int)EFX_FW2.z);
    // Views 6-11 are the effect-specific returns below (the raw layer is
    // their passthrough base); the shared DD views 12-14 fall through to the
    // composite and analyze the EFFECT's output, so the fetch gate must keep
    // them on the resolved sampler exactly like the AA/DN/ATR siblings' DD
    // gates; a back-buffer raw layer would analyze the
    // pristine frame instead of the stabilized output).
    float4 raw = src;
    // In the motion-blur output modes the resolve pass stores the untouched
    // source (its own early return), so the Resolved fetch is provably the
    // source read back - skip it, except under the Raw Effect diagnostic,
    // whose alpha path reads the stored record exactly (bit-identical).
    if ((EFX_TAA_OutputMode == 0 || debugMode == 2) && (debugMode < 6 || debugMode >= 12))
        raw = tex2D(EFX_TAA_ResolvedSampler, EFX_ClampUV(uv));
    // The SHARED provider's publication is consumed only by the motion-blur
    // output modes (1 and 2) and the motion/reprojection debug views. In the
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
    const bool gateNeedsDepth = depthState.usable && (depthState.layer > 0 || depthState.baseline > 0.0);
    float regionDepth = 0.0;
    bool regionDepthFetched = false;
    if (gateNeedsDepth)
    {
        regionDepth = EFX_SampleDepth(uv);
        regionDepthFetched = true;
    }
    // The local confidence gate applies to every motion consumer, but only
    // inside the same resolved Framework region used by the final composite.
    // The provider's publication and base validity checks remain mandatory.
    const float region = EFX_Kernel_DepthGateD(regionDepth, depthState, 1.0);
    const bool overrideRegionActive = region > 0.0;
    // History diagnostics must replay the resolve's optional disocclusion
    // rescue. Reuse the region-gate depth when it was already sampled; only
    // fetch center depth here when rescue is the sole consumer.
    if (EFX_TAA_OutputMode == 0 && EFX_TAA_DisocclusionRescue
        && (debugMode == 9 || debugMode == 11) && motionPublished
        && !EFX_Motion_IsValid(motion) && depthState.usable)
    {
        if (!regionDepthFetched)
        {
            regionDepth = EFX_SampleDepth(uv);
            regionDepthFetched = true;
        }
        motion = EFX_Motion_DilateNearest(uv, regionDepth);
    }
    bool motionUsable = motionPublished && EFX_Motion_IsValid(motion) && motion.b > 0.0;
    if (EFX_TAA_OverrideMotion && EFX_TAA_MotionConfidence > 0.0
        && overrideRegionActive && motionUsable
        && EFX_Motion_Confidence(motion) < EFX_TAA_MotionConfidence)
        motionUsable = false;
    // The final composite discards pixels outside the Framework region.
    // Keep the raw-effect diagnostic full-screen, but skip the optional
    // filtered blur (including its velocity neighborhood) elsewhere.
    const bool filteredBlurActive = EFX_TAA_OutputMode == 2
        && (region > 0.0 || debugMode == 2)
        && motionUsable && motion.b > 0.03 && EFX_TAA_MotionBlurStrength > 0.0;
    if (filteredBlurActive && EFX_TAA_UseDepth && depthState.usable && !regionDepthFetched)
    {
        regionDepth = EFX_SampleDepth(uv);
        regionDepthFetched = true;
    }

    if (EFX_TAA_OutputMode == 1 && (region > 0.0 || debugMode == 2)
        && motionUsable && motion.b > 0.03 && EFX_TAA_MotionBlurStrength > 0.0)
    {
        int radius = (quality == 0) ? 2 : ((quality == 1) ? 3 : ((quality == 2) ? 4 : 6));
        float3 blurSum = src.rgb * 2.0;
        float blurWeight = 2.0;
        // The uniform-resolved tap count is the loop bound itself: [loop]
        // keeps it a real dynamic loop on every target, the per-iteration
        // tail-guard branch is gone, and the executed iterations (k = 1..
        // radius) both pay the fetch pair.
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
    else if (filteredBlurActive)
    {
        int radius = (quality == 0) ? 8 : ((quality == 1) ? 16 : ((quality == 2) ? 24 : 32));
        float2 clippedMotion = motion.rg;
        if (EFX_TAA_FilteredVelocityClip > 0.0)
        {
            // Exclude the center vector from its own clamp interval; otherwise
            // clamp(center, min, max) is an identity and cannot reject outliers.
            const float2 motionStep = ReShade::PixelSize;
            float2 minMotion = 1.0e20.xx;
            float2 maxMotion = -1.0e20.xx;
            bool hasValidNeighbor = false;

            // Sample the eight surrounding texels of the 3x3 motion field.
            EFX_TAA_AccumulateVelocityNeighbor(EFX_Motion_Sample(uv + float2(-motionStep.x, -motionStep.y)), minMotion, maxMotion, hasValidNeighbor);
            EFX_TAA_AccumulateVelocityNeighbor(EFX_Motion_Sample(uv + float2(0.0, -motionStep.y)), minMotion, maxMotion, hasValidNeighbor);
            EFX_TAA_AccumulateVelocityNeighbor(EFX_Motion_Sample(uv + float2(motionStep.x, -motionStep.y)), minMotion, maxMotion, hasValidNeighbor);
            EFX_TAA_AccumulateVelocityNeighbor(EFX_Motion_Sample(uv + float2(-motionStep.x, 0.0)), minMotion, maxMotion, hasValidNeighbor);
            EFX_TAA_AccumulateVelocityNeighbor(EFX_Motion_Sample(uv + float2(motionStep.x, 0.0)), minMotion, maxMotion, hasValidNeighbor);
            EFX_TAA_AccumulateVelocityNeighbor(EFX_Motion_Sample(uv + float2(-motionStep.x, motionStep.y)), minMotion, maxMotion, hasValidNeighbor);
            EFX_TAA_AccumulateVelocityNeighbor(EFX_Motion_Sample(uv + float2(0.0, motionStep.y)), minMotion, maxMotion, hasValidNeighbor);
            EFX_TAA_AccumulateVelocityNeighbor(EFX_Motion_Sample(uv + float2(motionStep.x, motionStep.y)), minMotion, maxMotion, hasValidNeighbor);

            // Collapse the interval to the center when no neighbor is
            // valid; the clamp then becomes an exact identity without a
            // per-pixel branch.
            const float2 minBound = hasValidNeighbor ? minMotion : motion.rg;
            const float2 maxBound = hasValidNeighbor ? maxMotion : motion.rg;
            const float2 neighborhoodClipped = clamp(motion.rg, minBound, maxBound);
            clippedMotion = lerp(motion.rg, neighborhoodClipped,
                                 saturate(EFX_TAA_FilteredVelocityClip));
        }

        float3 blurSum = src.rgb;
        float blurWeight = 1.0;
        // Reuse the center sample for the region gate and blur edge stop.
        float centerDepth = regionDepth;
        float framePhase = frac(float(EFX_TAA_FrameCount) * 0.754877666 + pos.x * 0.569840291 + pos.y * 0.754877666);
        // The resolved radius reaches 32 and each iteration samples scene
        // color (and optional depth); keep it rolled to prevent FXC from
        // expanding the full motion-blur sampling body into this entry point.
        [loop]
        for (int k = 1; k <= radius; ++k)
        {
            float normalized = (float(k) / float(radius + 1)) * 2.0 - 1.0;
            float r2 = frac(framePhase + float(k) * 0.618033988);
            float jitter = (r2 - 0.5) * EFX_TAA_FilteredJitter;
            float t = clamp(normalized + jitter, -1.0, 1.0);
            float2 sampleUV = uv + clippedMotion * t * EFX_TAA_MotionBlurStrength * (EFX_TAA_FilteredShutterAngle / 360.0);
            float3 sampleColor = EFX_SampleColor(sampleUV).rgb;
            float weight = 1.0 - (abs(t) * 0.25);
            // t > 0 samples toward the previous position, i.e. the shutter-open
            // (exposure-start) side, so a bias toward 0 raises those weights.
            weight *= 1.0 + (0.5 - EFX_TAA_FilteredShutterAsymmetry) * t * 0.35;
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
    float4 finalColor = EFX_CompositeMasked(src, raw, blendMode, opacity, region, 0.0.xxx);
    // Shared Debanding & Dithering stage: the effect-specific diagnostics 6-11
    // (motion trio + temporal trio) bypass it (their content never reaches the
    // composite - the effect's own diagnostic returns render them directly),
    // the documented exemption policy the depth-of-field and bloom composites
    // use. Views 12-14 stay the shared Debanding & Dithering diagnostics
    // (debug base 12 per the catalogued effect-specific diagnostic count).
    // With the local override ON, the scoped helper applies only within this
    // effect's active Framework depth region. The default Full Screen range
    // covers the full frame. With override OFF, the Framework's final
    // full-screen DebandDither pass has already applied global settings once;
    // reapplying them here would double-process overlapping pixels and affect
    // pixels outside this effect's active region.
    // The normal composite passes through untouched; shared DD diagnostic
    // views remain available as on-demand previews.
    if (debugMode < 6 || debugMode > 11)
        if (EFX_TAA_OverrideDD || (debugMode >= 12 && debugMode <= 14))
            finalColor = EFX_Kernel_DebandDitherScoped(finalColor, uv, pos.xy, ddState, debugMode, 12, region);
    // Published-vector diagnostic: direction around neutral at a fixed
    // 16-pixel display reference (valid published vectors up to the
    // provider's Maximum accepted displacement saturate the view),
    // confidence in blue. Computed inside the view-6 branch: it is the only
    // consumer, so every non-diagnostic frame skips the two reference
    // divisions and saturates (the fetch of `motion` above stays gated on
    // the motion-consuming modes).
    // [branch]: uniform diagnostic-view guards; the views' history and
    // resolved-texture fetches stay skipped on normal frames.
    [branch] if (debugMode == 6)
    {
        float3 motionDebug = float3(saturate(0.5 + motion.r / max(ReShade::PixelSize.x * 16.0, EFX_EPSILON) * 0.5),
                                    saturate(0.5 + motion.g / max(ReShade::PixelSize.y * 16.0, EFX_EPSILON) * 0.5),
                                    saturate(motion.b));
        return float4(motionDebug, 1.0);
    }
    [branch] if (debugMode == 7) return float4(saturate(motion.b).xxx, 1.0);
    [branch] if (debugMode == 8)
    {
        bool valid = motionUsable;
        return valid ? float4(0.0, 1.0, 0.0, 1.0) : float4(1.0, 0.0, 1.0, 1.0);
    }
    [branch] if (debugMode == 9)
    {
        // Reprojected History: Output runs after Resolve but before either
        // history store. This displays the previous-frame sample at the
        // reprojected location, before detail recovery, neighborhood clamping
        // and final history weighting; both frame and depth-epoch tags must
        // match the previous-frame values expected by Resolve.
        float4 dimmed = float4(src.rgb * 0.3, 1.0);
        if (EFX_TAA_ResetHistory || EFX_TAA_OutputMode == 1 || EFX_TAA_OutputMode == 2
            || (EFX_TAA_HistoryBlend <= 0.0 && EFX_TAA_ShimmerReduction <= 0.0)
            || !motionUsable)
            return dimmed;
        float2 previousUV;
        if (!EFX_Motion_ReprojectionInFrame(uv, motion, previousUV))
            return dimmed;
        float4 stored = EFX_TAA_StoredHistoryTexel(previousUV);
        if (abs(stored.a - EFX_TAA_PreviousTag()) >= 0.25)
            return dimmed;
        float2 storedDepthEpoch = EFX_TAA_StoredHistoryDepthEpoch(previousUV);
        if (abs(storedDepthEpoch.g - EFX_TAA_PreviousEpochTag()) >= 0.25)
            return dimmed;
        return float4(stored.rgb, 1.0);
    }
    [branch] if (debugMode == 10)
    {
        // History Contribution: the final accumulated history weight stored in
        // the Resolved texture's alpha channel (stabilization mode only).
        float weight = (EFX_TAA_OutputMode == 0 && !EFX_TAA_ResetHistory)
            ? EFX_TAA_ResolvedWeight(uv) : 0.0;
        return float4(saturate(weight).xxx, 1.0);
    }
    [branch] if (debugMode == 11)
    {
        // History Rejection Reasons, mirroring the resolve pass' gate order:
        // gray accumulation bypassed (ResetHistory / first frame / zero feedback), magenta no
        // current-frame publication, red untrusted vector, pink rejected by
        // the nonzero local confidence threshold inside the Framework region,
        // blue off-screen reprojection, white unseeded/stale history (the
        // tag+epoch freshness rejection - press F9 to reseed), orange
        // zero final history weight (for example color/depth rejection or
        // motion-distance decay), green accepted.
        if (EFX_TAA_OutputMode == 1 || EFX_TAA_OutputMode == 2) return float4(0.5.xxx, 1.0);
        if (EFX_TAA_ResetHistory || EFX_TAA_FrameCount <= 0
            || (EFX_TAA_HistoryBlend <= 0.0 && EFX_TAA_ShimmerReduction <= 0.0))
            return float4(0.5.xxx, 1.0);
        if (!motionPublished) return float4(1.0, 0.0, 1.0, 1.0);
        if (!EFX_Motion_IsValid(motion) || motion.b <= 0.0) return float4(1.0, 0.0, 0.0, 1.0);
        float2 previousUV;
        if (!EFX_Motion_ReprojectionInFrame(uv, motion, previousUV))
            return float4(0.2, 0.4, 1.0, 1.0);
        // The local confidence threshold follows the same gate order as the
        // resolve and is active only within the resolved Framework region.
        if (EFX_TAA_OverrideMotion && EFX_TAA_MotionConfidence > 0.0
            && overrideRegionActive
            && EFX_Motion_Confidence(motion) < EFX_TAA_MotionConfidence)
            return float4(1.0, 0.6, 0.8, 1.0);
        float4 storedHistory = EFX_TAA_StoredHistoryTexel(previousUV);
        float2 storedDepthEpoch = EFX_TAA_StoredHistoryDepthEpoch(previousUV);
        // Output runs before StoreColor and StoreDepth, so these are the
        // previous-frame tags that Resolve compared before accepting history.
        // This keeps the white stale/unseeded bucket aligned with the actual
        // temporal resolve rather than validating the just-written frame.
        if (abs(storedHistory.a - EFX_TAA_PreviousTag()) >= 0.25
            || abs(storedDepthEpoch.g - EFX_TAA_PreviousEpochTag()) >= 0.25)
            return float4(1.0, 1.0, 1.0, 1.0);
        float weight = EFX_TAA_ResolvedWeight(uv);
        if (weight <= 0.0) return float4(1.0, 0.5, 0.0, 1.0);
        return float4(0.0, 1.0, 0.0, 1.0);
    }
    return EFX_DebugOutputCached(src, raw, finalColor, debugMode, 0.0.xxx, uv, EFX_FWActive,
                           depthState.layer, depthState.nearBound, depthState.farBound,
                           depthState.cull, depthState.usable, fw9);
}

technique EchelonFX_TemporalStabilization <
    enabled = false;
    ui_label = "EchelonFX | Temporal Stabilization";
    ui_tooltip =
        "****************************************************************\n"
        "*                                                              *\n"
        "*              EchelonFX | Temporal Stabilization              *\n"
        "*                                                              *\n"
        "****************************************************************\n"
        "\n"
        "Description:\n"
        "Uses frame-to-frame motion data to stabilize image detail\n"
        "through history reuse or to generate motion blur.\n"
        "\n"
        "Implementations:\n"
        "1. Temporal Stabilization: Reprojects and validates\n"
        "   previous-frame color to reduce shimmer and temporal noise.\n"
        "\n"
        "2. Motion Blur (Estimated Flow): Samples along the published\n"
        "   motion field to create motion streaks.\n"
        "\n"
        "3. Filtered Motion Blur: Applies filtered motion sampling with\n"
        "   shutter and sample controls.\n"
        "\n"
        "Usage:\n"
        "Temporal Stabilization requires valid published motion data.\n"
        "The two blur modes use motion vectors without history\n"
        "reprojection; depth rejection is optional and requires usable\n"
        "game depth.\n"
        "\n"
        "****************************************************************";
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
    // Output must read the previous-frame history that Resolve just consumed.
    // Store passes run last to publish the current frame for the next resolve.
    pass Output
    {
        VertexShader = PostProcessVS;
        PixelShader = EFX_TAA_Output;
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
}
