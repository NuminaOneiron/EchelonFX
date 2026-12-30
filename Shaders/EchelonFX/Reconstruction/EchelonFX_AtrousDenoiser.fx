/*===============================================================================

 _____     _          _             _______  __
| ____|___| |__   ___| | ___  _ __ |  ___\ \/ /
|  _| / __| '_ \ / _ \ |/ _ \| '_ \| |_   \  /
| |__| (__| | | |  __/ | (_) | | | |  _|  /  \
|_____\___|_| |_|\___/|_|\___/|_| |_|_|   /_/\_\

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

EchelonFX | Multi-Pass Atrous Denoiser

Reduces image noise with a multi-pass à-trous filter and selectable dilation
schedules.

===============================================================================*/

#include "../Core/EchelonFX_Kernel.fxh"
#include "../Core/EchelonFX_DepthUsable.fxh"
#include "../Core/EchelonFX_Neighborhood.fxh"

texture2D EFX_ATR_Step1Tex < pooled = true; > { Width = (BUFFER_WIDTH + 1) / 2; Height = (BUFFER_HEIGHT + 1) / 2; Format = RGBA16F; };
texture2D EFX_ATR_Step2Tex < pooled = true; > { Width = (BUFFER_WIDTH + 1) / 2; Height = (BUFFER_HEIGHT + 1) / 2; Format = RGBA16F; };
sampler2D EFX_ATR_Step1Sampler { Texture = EFX_ATR_Step1Tex; AddressU = CLAMP; AddressV = CLAMP; MinFilter = LINEAR; MagFilter = LINEAR; };
sampler2D EFX_ATR_Step2Sampler { Texture = EFX_ATR_Step2Tex; AddressU = CLAMP; AddressV = CLAMP; MinFilter = LINEAR; MagFilter = LINEAR; };

uniform int EFX_ATR_Implementation < ui_category = "Multi-Pass Atrous"; ui_label = "Implementation"; ui_type = "combo"; ui_items = "Conservative 0.75/1.5/3\0Standard 1/2/4\0Wide 2/4/8\0"; ui_tooltip =
        "Dilation schedule: Conservative uses 0.75/1.5/3, Standard\n"
        "uses 1/2/4, and Wide uses 2/4/8. The final 4x iteration is\n"
        "optional; enable it with Final Iteration Strength below.";  ui_category_closed = 1;> = 1;

// Translate the ranked UI selection to the original dilation-schedule ID.
int EFX_ATR_ResolveImplementation()
{
    const int selected = EFX_ATR_Implementation;
    switch (selected)
    {
        case 0: return 1; // Conservative
        case 1: return 0; // Standard
        case 2: return 2; // Wide
        default: return selected;
    }
}
#define EFX_ATR_Implementation EFX_ATR_ResolveImplementation()

uniform int EFX_ATR_Quality < ui_category = "Multi-Pass Atrous"; ui_label = "Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip =
        "Per-pass kernel and blend scale: Performance and Balanced\n"
        "use the 3x3 B-spline kernel (8 taps) at a 0.75/0.85 blend,\n"
        "Quality the 5x5 binomial kernel (24 taps) at 0.92, Ultra\n"
        "the 7x7 binomial kernel (48 taps) at 1.0. Wider kernels\n"
        "suppress lower-frequency noise per iteration at a\n"
        "proportionally higher per-pass cost."; > = 1;
uniform bool EFX_ATR_UseDepth < ui_category = "Multi-Pass Atrous"; ui_label = "Enable Depth-Aware Weighting"; ui_tooltip =
        "When valid depth is available, reject neighbors across\n"
        "depth discontinuities through the plain depth-difference\n"
        "stop (one depth fetch per tap plus the center).\n"
        "Independent of Normal-Aware Weighting below, which keys on\n"
        "depth availability alone."; > = true;
uniform float EFX_ATR_Strength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Multi-Pass Atrous"; ui_label = "Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Overall blend from the source to the reconstructed result.\n"
        "0 preserves the input; Debug View 6 still computes its edge\n"
        "response analysis on demand. The per-iteration blend is\n"
        "controlled by Quality and the optional final refinement."; > = 0.65;
uniform float EFX_ATR_FinalIterationStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Multi-Pass Atrous"; ui_label = "Final Iteration Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Optional full-resolution à-trous refinement at 4x the base\n"
        "dilation. 0 disables its 8-48 neighbor taps and preserves\n"
        "the existing two-iteration output. Higher values blend\n"
        "more of the final edge-aware refinement; Ultra costs most."; > = 0.0;
uniform float EFX_ATR_ColorSigma < __UNIFORM_SLIDER_FLOAT1 ui_category = "Multi-Pass Atrous"; ui_label = "Color Edge Protection"; ui_min = 1.0; ui_max = 64.0; ui_step = 1.0; ui_tooltip =
        "Higher values reject color-dissimilar neighbors more\n"
        "strongly (50 percent weight at a luma difference of\n"
        "1/value)."; > = 24.0;
uniform float EFX_ATR_DepthSigma < __UNIFORM_SLIDER_FLOAT1 ui_category = "Multi-Pass Atrous"; ui_label = "Depth Edge Protection"; ui_min = 1.0; ui_max = 128.0; ui_step = 1.0; ui_tooltip =
        "Higher values reject depth-dissimilar neighbors more\n"
        "strongly (50 percent weight at a RELATIVE depth difference\n"
        "of 1/value - |dz|/z against the pixel's own depth, the\n"
        "family convention; the adjacent Normal Edge Protection is\n"
        "the one that works in absolute normalized units). Requires\n"
        "Enable Depth-Aware Weighting."; > = 52.0;
uniform bool EFX_ATR_NormalAware < ui_category = "Multi-Pass Atrous"; ui_label = "Enable Normal-Aware Weighting"; ui_tooltip =
        "When usable depth is available, estimates surface tilt\n"
        "from the depth gradient and rejects neighbors that do not\n"
        "lie on that plane. Improves sloped-edge and silhouette\n"
        "preservation. Costs four additional gradient depth fetches\n"
        "per pass, plus per-tap depth fetches when the basic depth\n"
        "stop is off; independent of Enable Depth-Aware Weighting."; > = false;
uniform float EFX_ATR_NormalSigma < __UNIFORM_SLIDER_FLOAT1 ui_category = "Multi-Pass Atrous"; ui_label = "Normal Edge Protection"; ui_min = 0.0; ui_max = 32.0; ui_step = 0.5; ui_tooltip =
        "Higher values reject neighbors that deviate more from the\n"
        "center's plane (50 percent weight at a deviation of\n"
        "1/value in normalized depth). Active only while Enable\n"
        "Normal-Aware Weighting is on."; > = 8.0;
uniform bool EFX_ATR_VarianceGuided < ui_category = "Multi-Pass Atrous"; ui_label = "Enable Variance-Guided Filtering"; ui_tooltip =
        "Modulates the per-pass blend by the local luma variance of\n"
        "the kernel taps: low-variance regions get up to 15 percent\n"
        "stronger smoothing, high-variance regions up to 30 percent\n"
        "weaker to preserve detail. No extra texture fetches."; > = false;
uniform float EFX_ATR_MomentClamp < __UNIFORM_SLIDER_FLOAT1 ui_category = "Multi-Pass Atrous"; ui_label = "Moment Output Clamp"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Anti-overshoot guard: clamps the final filtered result\n"
        "into the source pixel's own 3x3 neighborhood [min, max]\n"
        "box, widened by 25 percent of the range per unit, so a\n"
        "wide-dilation iteration cannot ring past the signal its\n"
        "neighborhood carries. 0 disables it; active values add 9\n"
        "fetches. Skipped at Strength 0."; > = 0.0;
// Per-effect runtime source uniforms (the suite-wide frame-sources contract:
// each effect declares its own hidden source uniforms - ReShade merges nothing;
// bufready_depth is silently dropped on ReShade 5.0+, so EFX_ATR_DepthAvailable is
// only the 4.x framework-off fallback - the live depth-presence verdict comes
// from the framework control texture).
uniform int   EFX_ATR_FrameCount < source = "framecount"; hidden = true; >;
uniform bool  EFX_ATR_DepthAvailable < source = "bufready_depth"; hidden = true; >;
// Debanding & Dithering group (Override toggle first; inherits the framework globals while OFF).
uniform bool EFX_ATR_OverrideDD < ui_category = "Debanding & Dithering"; ui_category_toggle = 1; ui_label = "Override Debanding & Dithering"; ui_tooltip =
        "When enabled, local settings apply only within this\n"
        "effect's active Framework depth region. Otherwise, the\n"
        "full-screen Framework settings apply.";  ui_category_closed = 1;> = false;
uniform int EFX_ATR_DebandMode < ui_category = "Debanding & Dithering"; ui_label = "Debanding System"; ui_type = "combo"; ui_items = "Off\0Standard\0Advanced\0"; ui_tooltip =
        "Debanding applied to this effect's output: Off costs\n"
        "nothing; Standard runs one neighborhood pass at the\n"
        "resolved sampling quality; Advanced adds a second pass at\n"
        "doubled radius for wider banding steps. Applies only while\n"
        "'Override Debanding & Dithering' is enabled."; > = 0;
uniform float EFX_ATR_DebandStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Debanding Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "How far neighborhood samples within the detection\n"
        "threshold pull this effect's output toward the local\n"
        "average (0 = no change, 1 = full pull). Applies only while\n"
        "'Override Debanding & Dithering' is enabled."; > = 0.75;
uniform float EFX_ATR_DebandThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Banding Detection Threshold"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.05; ui_tooltip =
        "Maximum distance, in LSB units of the output bit depth,\n"
        "for a neighborhood sample to count as banding evidence;\n"
        "larger differences are preserved as detail. Applies only\n"
        "while 'Override Debanding & Dithering' is enabled."; > = 1.0;
uniform int EFX_ATR_DebandSampling < ui_category = "Debanding & Dithering"; ui_label = "Sampling Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip =
        "Tap count of the debanding neighborhood: Performance and\n"
        "Balanced sample 4 taps in one iteration, Quality and Ultra\n"
        "run two iterations (8 taps) with Ultra fading acceptance\n"
        "smoothly. Global follows the shared quality level of\n"
        "'EchelonFX | Framework'. Applies only while 'Override\n"
        "Debanding & Dithering' is enabled."; > = 4;
uniform int EFX_ATR_DitherMode < ui_category = "Debanding & Dithering"; ui_label = "Dithering System"; ui_type = "combo"; ui_items = "Off\0Ordered\0Blue Noise\0"; ui_tooltip =
        "Dither added to this effect's output after debanding: Off,\n"
        "Ordered (deterministic 8x8 Bayer) or Blue Noise\n"
        "(high-pass-ranked blue-noise tile). Both are temporally\n"
        "stable and bounded to half an LSB of the output bit depth.\n"
        "Applies only while 'Override Debanding & Dithering' is\n"
        "enabled."; > = 0;
uniform float EFX_ATR_DitherStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Dithering Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Dither amplitude: 1.0 is the full +/-0.5 LSB of the output\n"
        "bit depth. Applies only while 'Override Debanding &\n"
        "Dithering' is enabled."; > = 1.0;
uniform int EFX_ATR_OutputBitDepth < ui_category = "Debanding & Dithering"; ui_label = "Output Bit Depth"; ui_type = "combo"; ui_items = "Auto\06-bit\08-bit\010-bit\016-bit\0"; ui_tooltip =
        "Bit depth the debanding threshold and dither amplitude\n"
        "refer to: Auto uses the back-buffer depth (10 bits on\n"
        "HDR10 encodings, FP16 precision on scRGB); the manual\n"
        "entries override the detection. Applies only while\n"
        "'Override Debanding & Dithering' is enabled."; > = 0;

uniform int EFX_ATR_Debug < ui_category = "Debug"; ui_label = "Debug View"; ui_type = "combo"; ui_items = "Normal\0Split Screen A/B\0Raw Effect\0Absolute Difference\0Signed Contribution\0Depth Buffer\0Final Weight / Edge Response\0Step 1\0Step 2\0Banding Detection\0Debanding Contribution\0Dithering Signal\0"; ui_tooltip =
        "Diagnostic views. 0-5 shared: Normal, Split Screen A/B\n"
        "against the pristine frame, Raw Effect, Absolute\n"
        "Difference, Signed Contribution, Depth Buffer. 6 Final\n"
        "Weight / Edge Response (1 minus 8x the largest tap luma\n"
        "difference). 7 Step 1 buffer, 8 Step 2 buffer\n"
        "(half-resolution).";  ui_category_closed = 1;> = 0;

float EFX_ATR_Weight(float centerLuma, float neighborLuma, float centerDepth, float neighborDepth, float kernelWeight, bool depthValid)
{
    // Rational bilateral weight on precomputed luminances; neither the
    // center nor neighbor luminance is recomputed inside the weight expression.
    float delta = abs(centerLuma - neighborLuma);
    float w = kernelWeight * rcp(1.0 + delta * EFX_ATR_ColorSigma);
    if (depthValid)
    {
        // Relative depth difference scales the edge stop with local geometry
        // instead of the scene's far-plane distance.
        w *= rcp(1.0 + abs(centerDepth - neighborDepth)
                    * rcp(max(centerDepth, EFX_EPSILON)) * EFX_ATR_DepthSigma);
    }
    return w;
}

// Plane-bilateral normal-aware edge-stop (the SVGF-style normal edge-stop,
// computed from the depth gradient): compares the neighbor's depth to the
// depth the center's tilt would predict at the neighbor's offset. A neighbor
// on the same planar surface agrees (weight ~1); a neighbor across a
// silhouette edge disagrees (weight ~0). The center depth gradient is
// computed from the four axial neighbor depths; the CALLER fetches that cross
// once per pass (see EFX_ATR_Filter) so this helper costs zero texture
// fetches regardless of tap count - zero extra fetches when NormalAware is
// off, four extra depth fetches per pass when on (the axial depth cross).
float EFX_ATR_NormalWeight(float centerDepth, float2 depthGrad,
                           float2 neighborOffset, float neighborDepth, bool depthUsable)
{
    float result = 1.0;
    if (depthUsable && EFX_ATR_NormalAware && EFX_ATR_NormalSigma > 0.0)
    {
        // Expected depth at the neighbor's offset if the surface were planar.
        const float expectedDepth = centerDepth + dot(depthGrad, neighborOffset);
        const float disagreement = abs(neighborDepth - expectedDepth);
        result = rcp(1.0 + disagreement * EFX_ATR_NormalSigma);
    }
    return result;
}

float EFX_ATR_BaseDilation() { return (EFX_ATR_Implementation == 1) ? 0.75 : ((EFX_ATR_Implementation == 2) ? 2.0 : 1.0); }

// Shared 3x3 a-trous filter core. The source sampler is a function parameter,
// so each pass still binds exactly one texture: every entry point inlines the
// core with its own compile-time-constant sampler (base=BackBuffer, step
// passes=their own scratch target), which preserves ReShade's
// no-sample-from-current-render-target rule without triplicating the loop.
// All three sources are single-mip, so tex2Dlod is bit-identical to tex2D and
// keeps the filter core free of implicit-derivative sampling (the Output
// pass's scratch-preview diagnostics legally use top-level tex2D, where the
// derivatives are uniform). Tail guards use
// positive if-guards rather than 'continue': fxc fails an [unroll] loop whose
// 'continue' path reassigns the induction variable (runtime X3511).
// The quality-tier scale of the filter's blend saturation (Performance 0.75,
// Balanced 0.85, Quality 0.92, Ultra 1.0), resolved from the concrete tier
// number the caller obtained through the shared EFX_Kernel_Quality mechanism.
float EFX_ATR_QualityScale(int quality)
{
    return (quality == 0) ? 0.75 : ((quality == 3) ? 1.0 : ((quality == 2) ? 0.92 : 0.85));
}

// Resolve framework quality, debug and depth state once per pass. The
// Output pass reuses this snapshot for its filter and final composite.
void EFX_ATR_ResolvePass(out float4 fw0, out float4 fw1, out float4 fw2,
                         out bool frameworkActive,
                         out int quality, out int debugMode, out bool depthValid,
                         out bool depthUsable, out float4 screenshotState)
{
    fw0 = EFX_Kernel_Texel(0);
    fw1 = EFX_Kernel_Texel(1);
    fw2 = EFX_Kernel_Texel(2);
    // Freshness-aware framework verdict (the canonical EFX_Kernel_FrameworkActive
    // form): the texel 0 magic alone persists after the framework is disabled
    // (the control texels keep their last written values), so the magic-only
    // form kept consuming the stale global quality/debug/depth-validity
    // routing after the framework technique was switched off. The freshness
    // record in texel 12 rejects that stale state on the next frame.
    frameworkActive = EFX_Kernel_FrameworkActive(fw0, EFX_ATR_FrameCount);
    quality = EFX_Kernel_Quality(EFX_ATR_Quality, frameworkActive, (int)fw2.z, EFX_KERNEL_QUALITY);
    debugMode = EFX_Kernel_Debug(EFX_ATR_Debug, frameworkActive, (int)fw2.a);
    // The shared screenshot guard (EFX_DebugOutput collapses views 2 and up to
    // Normal during a capture) also has to cover the step-preview returns, so
    // it is applied to debugMode here. The capture flag is returned to the
    // caller so the final debug compositor reuses it instead of re-fetching
    // the same texel.
    screenshotState = float4(1.0, 0.0, 0.5, 0.0);
    [branch] if (debugMode >= 2 && frameworkActive)
    {
        screenshotState = EFX_Kernel_Texel(9);
        if (screenshotState.w > 0.5)
            debugMode = 0;
    }
    // The basic relative-depth stop follows Enable Depth-Aware Weighting.
    // The plane-aware normal stop instead follows depth availability and can
    // operate independently when the basic stop is disabled.
    depthUsable = EFX_Kernel_DepthUsable(EFX_ATR_DepthAvailable, frameworkActive, fw1);
    depthValid = EFX_ATR_UseDepth && depthUsable;
}

// One neighbor tap of the a-trous filter: fetches the neighbor color (and its
// depth when the depth edge-stop is active), applies the bilateral
// color/depth weight chain and the plane-bilateral normal-aware stop, and
// accumulates the color, the weight, the edge response and the variance
// moments. Shared by the 3x3 base kernel and the Quality/Ultra outer rings
// below, so the weight chain has exactly one implementation.
void EFX_ATR_AccumTap(sampler2D source, float2 uv, float2 offset, float kernel, bool depthValid,
                      bool depthUsable, bool normalDepthActive, float lumaC, float centerDepth, float2 depthGrad,
                      inout float3 sum, inout float total, inout float edgeResponse,
                      inout float lumaDeltaSum, inout float lumaDeltaSecondMoment, inout int varianceTaps)
{
    float2 suv = EFX_ClampUV(uv + offset);
    float3 neighbor = tex2Dlod(source, float4(suv, 0.0, 0.0)).rgb;
    // Neighbor luminance, resolved once per tap and shared by the bilateral
    // weight, the edge response and the variance accumulator.
    float neighborLuma = EFX_Luma(neighbor);
    // Fetch neighbor depth only when the basic depth stop or the optional
    // plane-aware normal stop consumes it.
    float neighborDepth = 0.0;
    if (depthValid || normalDepthActive)
        neighborDepth = EFX_SampleDepth(suv);
    float w = EFX_ATR_Weight(lumaC, neighborLuma, centerDepth, neighborDepth, kernel, depthValid);
    // Plane-bilateral normal-aware edge-stop (opt-in): scales the weight by
    // the surface-tilt agreement. Zero extra fetches when NormalAware is off
    // (the helper returns 1.0); the center axial depth cross is fetched once
    // per pass by the caller (hoisted), not per neighbor tap. Keys on the raw
    // depth usability, not the plain stop's toggle.
    w *= EFX_ATR_NormalWeight(centerDepth, depthGrad, offset, neighborDepth, depthUsable);
    sum += neighbor * w; total += w;
    edgeResponse = max(edgeResponse, abs(lumaC - neighborLuma));
    if (EFX_ATR_VarianceGuided)
    {
        float lumaDelta = neighborLuma - lumaC;
        lumaDeltaSum += lumaDelta;
        lumaDeltaSecondMoment += lumaDelta * lumaDelta;
        varianceTaps++;
    }
}

// Separable binomial kernel rows (the discrete Gaussian approximations the
// a-trous kernel family is built from): the 3x3 base kernel is the order-2
// row [1,2,1] squared, Quality widens to the order-4 row [1,4,6,4,1] and
// Ultra to the order-6 row [1,6,15,20,15,6,1]. The helper takes the absolute
// axis offset.
float EFX_ATR_Binomial4(int axisOffset)
{
    return (axisOffset == 0) ? 6.0 : ((axisOffset == 1) ? 4.0 : 1.0);
}
float EFX_ATR_Binomial6(int axisOffset)
{
    return (axisOffset == 0) ? 20.0 : ((axisOffset == 1) ? 15.0 : ((axisOffset == 2) ? 6.0 : 1.0));
}

float4 EFX_ATR_Filter(sampler2D source, float2 uv, float dilation, int quality, bool depthValid,
                      bool depthUsable, float centerDepth, bool tapsNeeded, float blendWeight)
{
    float4 centerSample = tex2Dlod(source, float4(EFX_ClampUV(uv), 0.0, 0.0));
    float3 center = centerSample.rgb;
    // The shared core measures offsets in half-resolution texel units.
    // The full-resolution BackBuffer entry point supplies half the requested
    // dilation; both scratch-buffer entry points use the requested dilation.
    float2 delta = ReShade::PixelSize * (2.0 * dilation);
    // The center carries the kernel's own binomial center weight (the tier's
    // B-spline row squared at the zero axis: 4/16, 36/256, 400/4096). A fixed
    // 1.0 center kept 57% / 51% / 49% of the weight against the 25% / 14% /
    // 10% the declared kernels give it, so the Quality and Ultra outer rings
    // contributed only a few percent (nearly inert tiers).
    const float kernelCenter = (quality >= 3) ? (400.0 / 4096.0) : ((quality >= 2) ? (36.0 / 256.0) : (4.0 / 16.0));
    float3 sum = center * kernelCenter; float total = kernelCenter; float edgeResponse = 0.0;
    // Center luminance, resolved once and reused by the bilateral weight, the
    // edge response and the variance accumulator.
    const float lumaC = EFX_Luma(center);
    // Variance accumulators use center-relative luminance deltas for better
    // numerical stability; the same taps serve the bilateral weights.
    float lumaDeltaSum = 0.0;
    float lumaDeltaSecondMoment = 0.0;
    int varianceTaps = 1;
    // Plane-bilateral normal-aware edge-stop input, hoisted: the center's
    // axial depth cross is fetched ONCE per pass instead of inside every
    // neighbor tap. Bit-identical output: the same four clamped fetches and
    // the same gradient math, evaluated once. The hoist folds out with
    // tapsNeeded when the taps are folded, and with the normal-aware
    // predicate when the edge-stop is off.
    float2 atrDepthGrad = 0.0;
    const bool atrNormalAwareOn = depthUsable && EFX_ATR_NormalAware && EFX_ATR_NormalSigma > 0.0;
    if (tapsNeeded && atrNormalAwareOn)
    {
        float dE = EFX_SampleDepth(EFX_ClampUV(uv + float2(delta.x, 0.0)));
        float dW = EFX_SampleDepth(EFX_ClampUV(uv - float2(delta.x, 0.0)));
        float dS = EFX_SampleDepth(EFX_ClampUV(uv + float2(0.0, delta.y)));
        float dN = EFX_SampleDepth(EFX_ClampUV(uv - float2(0.0, delta.y)));
        // The per-UV-unit depth gradient: the axial cross spans 2*delta in
        // each axis, so the delta difference divides by that span.
        atrDepthGrad = float2(dE - dW, dS - dN) / max(float2(2.0 * delta.x, 2.0 * delta.y), float2(EFX_EPSILON, EFX_EPSILON));
    }
    // At zero strength the filter is an identity, so neighbor color/depth
    // fetches are skipped except when an edge-response diagnostic needs them.
    if (tapsNeeded)
    {
        // Base kernel: the order-2 binomial (B-spline) 3x3, 8 neighbor taps.
        [loop] for (int y = -1; y <= 1; ++y) {
            [loop] for (int x = -1; x <= 1; ++x) {
                if (x != 0 || y != 0) {
                    // The inner 3x3 carries the tier's own binomial row (order-2 / 4 / 6):
                    // one exact separable B-spline per tier, so the added outer
                    // rings extend the same kernel instead of mixing two orders.
                    float kernel = (quality >= 3) ? (EFX_ATR_Binomial6(abs(x)) * EFX_ATR_Binomial6(abs(y)) / 4096.0)
                                : (quality >= 2) ? (EFX_ATR_Binomial4(abs(x)) * EFX_ATR_Binomial4(abs(y)) / 256.0)
                                : (((x == 0) ? 2.0 : 1.0) * ((y == 0) ? 2.0 : 1.0) / 16.0);
                    EFX_ATR_AccumTap(source, uv, float2((float)x * delta.x, (float)y * delta.y), kernel, depthValid, depthUsable, atrNormalAwareOn,
                                     lumaC, centerDepth, atrDepthGrad,
                                     sum, total, edgeResponse, lumaDeltaSum, lumaDeltaSecondMoment, varianceTaps);
                }
            }
        }
        // Quality tier: the order-4 binomial 5x5 outer ring (Chebyshev
        // distance 2, 16 taps). The wider per-iteration support suppresses
        // lower-frequency noise that the 3x3 kernel needs more iterations to
        // reach, so the tier buys real fidelity, not just a stronger blend.
        if (quality >= 2)
        {
            [loop] for (int y = -2; y <= 2; ++y) {
                [loop] for (int x = -2; x <= 2; ++x) {
                    if (max(abs(x), abs(y)) == 2) {
                        // Quality uses the order-4 5x5 row; Ultra must retain
                        // its order-6 coefficients on this shared radius-2 ring.
                        float kernel = (quality >= 3)
                            ? (EFX_ATR_Binomial6(abs(x)) * EFX_ATR_Binomial6(abs(y)) / 4096.0)
                            : (EFX_ATR_Binomial4(abs(x)) * EFX_ATR_Binomial4(abs(y)) / 256.0);
                        EFX_ATR_AccumTap(source, uv, float2((float)x * delta.x, (float)y * delta.y), kernel, depthValid, depthUsable, atrNormalAwareOn,
                                         lumaC, centerDepth, atrDepthGrad,
                                         sum, total, edgeResponse, lumaDeltaSum, lumaDeltaSecondMoment, varianceTaps);
                    }
                }
            }
        }
        // Ultra tier: the order-6 binomial 7x7 outer ring (Chebyshev
        // distance 3, 24 taps) on top of the Quality ring - the widest
        // per-iteration support the effect offers.
        if (quality >= 3)
        {
            [loop] for (int y = -3; y <= 3; ++y) {
                [loop] for (int x = -3; x <= 3; ++x) {
                    if (max(abs(x), abs(y)) == 3) {
                        float kernel = EFX_ATR_Binomial6(abs(x)) * EFX_ATR_Binomial6(abs(y)) / 4096.0;
                        EFX_ATR_AccumTap(source, uv, float2((float)x * delta.x, (float)y * delta.y), kernel, depthValid, depthUsable, atrNormalAwareOn,
                                         lumaC, centerDepth, atrDepthGrad,
                                         sum, total, edgeResponse, lumaDeltaSum, lumaDeltaSecondMoment, varianceTaps);
                    }
                }
            }
        }
    }
    // Variance-guided strength modulation (the SVGF variance-guided filtering
    // approach, applied per-pass): smooth regions (low variance) receive up
    // to 15% stronger smoothing, edges (high variance) receive up to 30%
    // weaker smoothing to preserve detail. Zero extra fetches (the variance
    // is computed from the color samples already fetched for the bilateral
    // weights). The base filter is unchanged when VarianceGuided is off.

    // Saturating the adaptive blend keeps it within the source-to-filtered
    // interval, preventing extrapolation and residual-noise amplification.
    float effectiveBlend = blendWeight;
    if (EFX_ATR_VarianceGuided && tapsNeeded)
    {
        float invTaps = 1.0 / float(varianceTaps);
        float meanDelta = lumaDeltaSum * invTaps;
        float secondMomentDelta = lumaDeltaSecondMoment * invTaps;
        float variance = max(secondMomentDelta - meanDelta * meanDelta, 0.0);
        float varianceConfidence = saturate(variance * 100.0);
        effectiveBlend = saturate(blendWeight * lerp(1.15, 0.70, varianceConfidence));
    }
    float diagnosticWeight = tapsNeeded
        ? saturate(1.0 - edgeResponse * 8.0)
        : centerSample.a;
    return float4(lerp(center, sum / max(total, EFX_EPSILON), effectiveBlend), diagnosticWeight);
}

float4 EFX_ATR_FilterBase(float2 uv, float dilation, int quality, bool depthValid, bool depthUsable, float centerDepth, bool tapsNeeded, float blendWeight) { return EFX_ATR_Filter(ReShade::BackBuffer, uv, dilation, quality, depthValid, depthUsable, centerDepth, tapsNeeded, blendWeight); }
float4 EFX_ATR_FilterStep1(float2 uv, float dilation, int quality, bool depthValid, bool depthUsable, float centerDepth, bool tapsNeeded, float blendWeight) { return EFX_ATR_Filter(EFX_ATR_Step1Sampler, uv, dilation, quality, depthValid, depthUsable, centerDepth, tapsNeeded, blendWeight); }
float4 EFX_ATR_FilterStep2(float2 uv, float dilation, int quality, bool depthValid, bool depthUsable, float centerDepth, bool tapsNeeded, float blendWeight) { return EFX_ATR_Filter(EFX_ATR_Step2Sampler, uv, dilation, quality, depthValid, depthUsable, centerDepth, tapsNeeded, blendWeight); }

float4 EFX_ATR_Step1(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    float4 fw0, fw1, fw2;
    int q, dbg;
    bool active, dv, duv;
    float4 unusedScreenshotState;
    EFX_ATR_ResolvePass(fw0, fw1, fw2, active, q, dbg, dv, duv, unusedScreenshotState);
    // If-guarded center depth (the depth fetch folds out of the
    // depth-unusable path instead of always issuing and selecting).
    float centerDepth = 0.0;
    const bool tapsNeeded = EFX_ATR_Strength > 0.0 || dbg == 6;
    const bool normalDepthActive = duv && EFX_ATR_NormalAware && EFX_ATR_NormalSigma > 0.0;
    if (tapsNeeded && (dv || normalDepthActive)) centerDepth = EFX_SampleDepth(uv);

    // The edge-response diagnostic keeps its analysis taps live even when
    // Strength is zero; the normal image path remains an exact passthrough.
    return EFX_ATR_FilterBase(uv, EFX_ATR_BaseDilation() * 0.5, q, dv, duv, centerDepth,
                              tapsNeeded,
                              saturate(EFX_ATR_QualityScale(q)));
}
float4 EFX_ATR_Step2(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    float4 fw0, fw1, fw2;
    int q, dbg;
    bool active, dv, duv;
    float4 unusedScreenshotState;
    EFX_ATR_ResolvePass(fw0, fw1, fw2, active, q, dbg, dv, duv, unusedScreenshotState);
    // If-guarded center depth (see the Step1 pass).
    float centerDepth = 0.0;
    const bool tapsNeeded = EFX_ATR_Strength > 0.0 || dbg == 6;
    const bool normalDepthActive = duv && EFX_ATR_NormalAware && EFX_ATR_NormalSigma > 0.0;
    if (tapsNeeded && (dv || normalDepthActive)) centerDepth = EFX_SampleDepth(uv);
    return EFX_ATR_FilterStep1(uv, EFX_ATR_BaseDilation(), q, dv, duv, centerDepth,
                               tapsNeeded,
                               saturate(EFX_ATR_QualityScale(q)));
}

float4 EFX_ATR_Output(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    float4 src = EFX_SampleColor(uv);
    // Resolve framework quality, debug and depth controls once for this
    // pass and reuse the resulting values throughout the composite.
    float4 EFX_FW0, EFX_FW1, EFX_FW2;
    int resolvedQuality, debugMode;
    bool EFX_FWActive, fwDepthValid;
    bool fwDepthUsable;
    float4 atrScreenshotState;
    EFX_ATR_ResolvePass(EFX_FW0, EFX_FW1, EFX_FW2, EFX_FWActive, resolvedQuality, debugMode, fwDepthValid, fwDepthUsable, atrScreenshotState);
    // Step-buffer previews return before the composite's own framework
    // resolution: the depth-state resolver (with its internal baseline
    // texel fetch) and the Debanding & Dithering texel pair are dead under
    // views 7-8, so the two diagnostic passes skip them.
    if (debugMode == 7) return tex2D(EFX_ATR_Step1Sampler, EFX_ClampUV(uv));
    if (debugMode == 8) return tex2D(EFX_ATR_Step2Sampler, EFX_ClampUV(uv));
    // Centralized depth-range resolution through the shared kernel contract.
    // No user-facing Blending or Depth Buffer groups: the effect inherits the
    // framework's global Depth Range (Full Screen at the defaults, so the
    // reconstruction processes the entire frame at zero gate cost; a global
    // range or baseline restricts it like every other effect) and always
    // composites in Normal mode at full opacity (the structural
    // reconstruction-family exemption from the framework's Blending group).
    const EFX_DepthState depthState = EFX_Kernel_DepthState(false, 0, 0.0, 1.0, 0.02, EFX_ATR_DepthAvailable, EFX_FWActive, EFX_FW0, EFX_FW1);
    const int blendMode = 0; // Normal
    const float opacity = 1.0;
    // Debanding & Dithering resolution through the shared kernel contract
    // Pooled Debanding & Dithering control-texel fetches: texels 4/5 are
    // consumed only while Override DD is enabled or a shared DD diagnostic
    // view is selected, so their fetches fold into that condition
    // (bit-identical: the state the skipped fetches would resolve is never
    // consumed - the composite path applies no local DD while the override
    // is off).
    const bool ddNeeded = EFX_ATR_OverrideDD || (debugMode >= 9 && debugMode <= 11);
    float4 EFX_FW4 = ddNeeded ? EFX_Kernel_Texel(4) : float4(0.0, 0.0, 0.0, 0.0);
    float4 EFX_FW5 = ddNeeded ? EFX_Kernel_Texel(5) : float4(0.0, 0.0, 0.0, 0.0);
    const EFX_DebandDitherState ddState = EFX_Kernel_DebandDitherState(EFX_ATR_OverrideDD, EFX_ATR_DebandMode, EFX_ATR_DebandStrength, EFX_ATR_DebandThreshold, EFX_ATR_DebandSampling, EFX_ATR_DitherMode, EFX_ATR_DitherStrength, EFX_ATR_OutputBitDepth, EFX_FWActive, EFX_FW4, EFX_FW5, (int)EFX_FW2.z);
    // The final filter iteration and the region gate share one center-depth
    // sample. With the optional iteration disabled, only an active depth
    // range/baseline can request this fetch.
    const bool gateNeedsDepth = depthState.usable && (depthState.layer > 0 || depthState.baseline > 0.0);
    const bool finalIterationActive = EFX_ATR_FinalIterationStrength > 0.0
        && (EFX_ATR_Strength > 0.0 || debugMode == 6);
    const bool finalFilterNeedsDepth = fwDepthUsable
        && (EFX_ATR_UseDepth || (EFX_ATR_NormalAware && EFX_ATR_NormalSigma > 0.0));
    float preDepth = 0.0;
    if (gateNeedsDepth || (finalIterationActive && finalFilterNeedsDepth))
        preDepth = EFX_SampleDepth(uv);
    float4 filtered = EFX_ATR_FilterStep2(
        uv, EFX_ATR_BaseDilation() * 2.0, resolvedQuality,
        fwDepthValid, fwDepthUsable, preDepth,
        finalIterationActive,
        saturate(EFX_ATR_FinalIterationStrength * EFX_ATR_QualityScale(resolvedQuality)));
    // Optional shared neighborhood-moments output clamp.
    // The final filtered result is clamped into the source's own pixel-spaced
    // 3x3 box (the shared EFX_MomentClampBox core, widened by the dial-scaled
    // pad), bounding wide-dilation ringing against the signal the
    // neighborhood actually carries. Strength-gated so the documented
    // Strength-0 neutral fold stays exact.
    if (EFX_ATR_MomentClamp > 0.0 && EFX_ATR_Strength > 0.0)
        filtered.rgb = EFX_MomentClampBox(uv, filtered.rgb, EFX_ATR_MomentClamp);
    // The Output pass applies Strength once via the outer blend below (blending
    // the filtered result toward the original backbuffer). Step1/Step2 apply
    // only the Quality-scale blend weight because they write to scratch textures;
    // Strength remains exclusively in the Output pass. This prevents
    // quadratic Strength attenuation across the full pass chain.
    float4 raw = float4(lerp(src.rgb, filtered.rgb, saturate(EFX_ATR_Strength)), src.a);
    float region = EFX_Kernel_DepthGateD(preDepth, depthState, 1.0);
    float4 finalColor = EFX_CompositeMasked(src, raw, blendMode, opacity, region, 0.0.xxx);
    // Shared Debanding & Dithering stage: the effect-specific diagnostic 6
    // bypasses it (its content never reaches the composite - EFX_DebugOutput
    // renders the diagnostic slot there), the documented exemption policy the
    // depth-of-field and bloom composites use.
    // With the local override ON, the scoped helper applies only within this
    // effect's active Framework depth region. The default Full Screen range
    // covers the full frame. With override OFF, the Framework's final
    // full-screen DebandDither pass has already applied global settings once;
    // reapplying them here would double-process overlapping pixels and affect
    // pixels outside this effect's active region.
    // The normal composite passes through untouched; shared DD diagnostic
    // views remain available as on-demand previews.
    if (debugMode != 6)
        if (EFX_ATR_OverrideDD || (debugMode >= 9 && debugMode <= 11))
            finalColor = EFX_Kernel_DebandDitherScoped(finalColor, uv, pos.xy, ddState, debugMode, 9, region);
    return EFX_DebugOutputCached(src, raw, finalColor, debugMode, filtered.aaa, uv, EFX_FWActive,
                           depthState.layer, depthState.nearBound, depthState.farBound,
                               depthState.cull, depthState.usable, atrScreenshotState);
}

technique EchelonFX_AtrousDenoiser <
    enabled = false;
    ui_label = "EchelonFX | Multi-Pass Atrous Denoiser";
    ui_tooltip =
        "****************************************************************\n"
        "*                                                              *\n"
        "*            EchelonFX | Multi-Pass Atrous Denoiser            *\n"
        "*                                                              *\n"
        "* Description:                                                 *\n"
        "*  Reduces spatial noise with a multi-pass atrous filter       *\n"
        "*  whose dilation schedule controls sample spacing between     *\n"
        "*  iterations.                                                 *\n"
        "*                                                              *\n"
        "* Implementations:                                             *\n"
        "*  1. Conservative 0.75/1.5/3: Uses the narrowest dilation     *\n"
        "*     schedule and smallest spatial footprint.                 *\n"
        "*                                                              *\n"
        "*  2. Standard 1/2/4: Uses the default spacing between filter  *\n"
        "*     passes.                                                  *\n"
        "*                                                              *\n"
        "*  3. Wide 2/4/8: Expands the filter footprint for broader     *\n"
        "*     spatial support.                                         *\n"
        "*                                                              *\n"
        "* Usage:                                                       *\n"
        "*  These choices change the dilation schedule, not the         *\n"
        "*  denoising algorithm. The final 4x iteration is optional     *\n"
        "*  and controlled by Final Iteration Strength.                 *\n"
        "****************************************************************\n";
    // Enforce the category display order so the primary group leads and the
    // spatial-only effect carries no Motion Vectors group (ReShade sorts
    // categories alphabetically by default; this annotation overrides that
    // order).
    ui_category_order = "Multi-Pass Atrous\0Debanding & Dithering\0Debug\0";
>
{
    pass AtrousStep1 { VertexShader = PostProcessVS; PixelShader = EFX_ATR_Step1; RenderTarget = EFX_ATR_Step1Tex; }
    pass AtrousStep2 { VertexShader = PostProcessVS; PixelShader = EFX_ATR_Step2; RenderTarget = EFX_ATR_Step2Tex; }
    pass AtrousStep4Composite { VertexShader = PostProcessVS; PixelShader = EFX_ATR_Output; }
}
