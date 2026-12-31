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

EchelonFX | Spatial Denoiser

Reduces spatial noise with bilateral, à-trous-inspired, impulse-clamp, and
variance-guided filters.

===============================================================================*/

#include "../Core/EchelonFX_Kernel.fxh"
#include "../Core/EchelonFX_Neighborhood.fxh"

uniform int EFX_DN_Implementation < ui_category = "Spatial Denoising"; ui_label = "Implementation"; ui_type = "combo"; ui_items = "Cross-Bilateral 5-Tap\0Atrous-Inspired 9-Tap\0Impulse / Firefly Clamp\0Variance-Guided Adaptive Filter\0"; ui_tooltip =
        "Cross-Bilateral: compact color/depth-weighted cross.\n"
        "Atrous-Inspired: dilated edge-aware neighborhood.\n"
        "Impulse / Firefly: clamps isolated bright or dark outliers.\n"
        "Variance-Guided: adapts filtering to local variance and edges.";  ui_category_closed = 1;> = 0;
uniform int EFX_DN_Quality < ui_category = "Spatial Denoising"; ui_label = "Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip =
        "Filter footprint per tier: tap spacing 1.0/1.25/2.0/3.0\n"
        "pixels at Performance/Balanced/Quality/Ultra.\n"
        "Cross-Bilateral and Impulse remain 5-tap. Atrous-Inspired\n"
        "uses 9/9/13/17 taps; Variance-Guided uses 5/5/9/13 moment\n"
        "samples. Global follows Framework Quality."; > = 1;
uniform bool EFX_DN_UseDepth < ui_category = "Spatial Denoising"; ui_label = "Enable Depth-Aware Weighting"; ui_tooltip =
        "When valid depth is available, reduce filtering across\n"
        "depth discontinuities (bilateral edge stop for\n"
        "Cross-Bilateral and Atrous-Inspired, depth agreement for\n"
        "the Impulse Clamp). Variance-Guided derives its edge\n"
        "protection from color only and ignores this toggle.\n"
        "Disable for UI-only or noisy overlays."; > = true;
uniform float EFX_DN_Strength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Spatial Denoising"; ui_label = "Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Blend toward the filtered result (0 bypasses the effect\n"
        "with no neighbor sampling, 1 replaces the pixel).\n"
        "Variance-Guided scales it down by local variance and edge\n"
        "confidence."; > = 0.5;
uniform float EFX_DN_ColorSigma < __UNIFORM_SLIDER_FLOAT1 ui_category = "Spatial Denoising"; ui_label = "Color Edge Protection"; ui_min = 1.0; ui_max = 64.0; ui_step = 1.0; ui_tooltip =
        "Color edge stop of the bilateral implementations: higher\n"
        "values reject color-dissimilar neighbors more strongly.\n"
        "Impulse / Firefly Clamp reuses it as detection sensitivity\n"
        "(higher values clamp more impulses). Variance-Guided\n"
        "reuses it as the edge-magnitude scaler (higher values keep\n"
        "more of strongly edged pixels)."; > = 18.0;
uniform float EFX_DN_DepthSigma < __UNIFORM_SLIDER_FLOAT1 ui_category = "Spatial Denoising"; ui_label = "Depth Edge Protection"; ui_min = 1.0; ui_max = 128.0; ui_step = 1.0; ui_tooltip =
        "Sets the relative-depth scale for edge rejection:\n"
        "neighbors at a relative depth difference of 1/Depth Sigma\n"
        "receive 50% weight. Higher values tighten the edge stop;\n"
        "lower values admit more cross-edge smoothing. Requires\n"
        "Enable Depth-Aware Weighting and usable depth."; > = 48.0;
uniform float EFX_DN_DepthAgreementRobustness < __UNIFORM_SLIDER_FLOAT1 ui_category = "Spatial Denoising"; ui_label = "Robust Depth Agreement"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Optional guard for Impulse / Firefly Clamp. 0 preserves\n"
        "mean-neighbor depth agreement; 1 uses the maximum relative\n"
        "depth difference across the four axial neighbors, so\n"
        "opposing edges cannot cancel. Reuses sampled depths; no\n"
        "extra texture fetches. Requires depth-aware weighting."; > = 0.0;
uniform float EFX_DN_SpatialSigma < __UNIFORM_SLIDER_FLOAT1 ui_category = "Spatial Denoising"; ui_label = "Spatial Sigma"; ui_min = 0.0; ui_max = 8.0; ui_step = 0.25; ui_tooltip =
        "Spatial falloff of the bilateral kernel in texels: 0 uses\n"
        "fixed weights (1.0 axial, 0.5 diagonal, 0.5/0.35 on the\n"
        "second-order rings of Quality and Ultra; no\n"
        "exponential); nonzero switches to a Gaussian\n"
        "exp2(-(dx^2+dy^2)/(2*sigma^2)) for a smoother kernel at\n"
        "the cost of one exp2 per tap."; > = 0.0;
uniform float EFX_DN_MomentClamp < __UNIFORM_SLIDER_FLOAT1 ui_category = "Spatial Denoising"; ui_label = "Moment Output Clamp"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Anti-overshoot guard: clamps the denoised output into the\n"
        "source pixel's own 3x3 neighborhood [min, max] box,\n"
        "widened by 25 percent of the range per unit, so no\n"
        "implementation can push a pixel beyond the signal its\n"
        "neighborhood carries. 0 disables it; active values add 9\n"
        "fetches. Skipped at Strength 0."; > = 0.0;
// Per-effect runtime source uniforms (the suite-wide frame-sources contract:
// each effect declares its own hidden source uniforms - ReShade merges nothing;
// bufready_depth is silently dropped on ReShade 5.0+, so EFX_DN_DepthAvailable is
// only the 4.x framework-off fallback - the live depth-presence verdict comes
// from the framework control texture).
uniform int   EFX_DN_FrameCount < source = "framecount"; hidden = true; >;
uniform bool  EFX_DN_DepthAvailable < source = "bufready_depth"; hidden = true; >;
// Debanding & Dithering group (Override toggle first; inherits the framework globals while OFF).
uniform bool EFX_DN_OverrideDD < ui_category = "Debanding & Dithering"; ui_category_toggle = 1; ui_label = "Override Debanding & Dithering"; ui_tooltip =
        "When enabled, local settings apply only within this\n"
        "effect's active Framework depth region. Otherwise, the\n"
        "full-screen Framework settings apply.";  ui_category_closed = 1;> = false;
uniform int EFX_DN_DebandMode < ui_category = "Debanding & Dithering"; ui_label = "Debanding System"; ui_type = "combo"; ui_items = "Off\0Standard\0Advanced\0"; ui_tooltip =
        "Debanding applied to this effect's output: Off costs\n"
        "nothing; Standard runs one neighborhood pass at the\n"
        "resolved sampling quality; Advanced adds a second pass at\n"
        "doubled radius for wider banding steps. Applies only while\n"
        "'Override Debanding & Dithering' is enabled."; > = 0;
uniform float EFX_DN_DebandStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Debanding Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "How far neighborhood samples within the detection\n"
        "threshold pull this effect's output toward the local\n"
        "average (0 = no change, 1 = full pull). Applies only while\n"
        "'Override Debanding & Dithering' is enabled."; > = 0.75;
uniform float EFX_DN_DebandThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Banding Detection Threshold"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.05; ui_tooltip =
        "Maximum distance, in LSB units of the output bit depth,\n"
        "for a neighborhood sample to count as banding evidence;\n"
        "larger differences are preserved as detail. Applies only\n"
        "while 'Override Debanding & Dithering' is enabled."; > = 1.0;
uniform int EFX_DN_DebandSampling < ui_category = "Debanding & Dithering"; ui_label = "Sampling Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip =
        "Tap count of the debanding neighborhood: Performance and\n"
        "Balanced sample 4 taps in one iteration, Quality and Ultra\n"
        "run two iterations (8 taps) with Ultra fading acceptance\n"
        "smoothly. Global follows the shared quality level of\n"
        "'EchelonFX | Framework'. Applies only while 'Override\n"
        "Debanding & Dithering' is enabled."; > = 4;
uniform int EFX_DN_DitherMode < ui_category = "Debanding & Dithering"; ui_label = "Dithering System"; ui_type = "combo"; ui_items = "Off\0Ordered\0Blue Noise\0"; ui_tooltip =
        "Dither added to this effect's output after debanding: Off,\n"
        "Ordered (deterministic 8x8 Bayer) or Blue Noise\n"
        "(high-pass-ranked blue-noise tile). Both are temporally\n"
        "stable and bounded to half an LSB of the output bit depth.\n"
        "Applies only while 'Override Debanding & Dithering' is\n"
        "enabled."; > = 0;
uniform float EFX_DN_DitherStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Dithering Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Dither amplitude: 1.0 is the full +/-0.5 LSB of the output\n"
        "bit depth. Applies only while 'Override Debanding &\n"
        "Dithering' is enabled."; > = 1.0;
uniform int EFX_DN_OutputBitDepth < ui_category = "Debanding & Dithering"; ui_label = "Output Bit Depth"; ui_type = "combo"; ui_items = "Auto\06-bit\08-bit\010-bit\016-bit\0"; ui_tooltip =
        "Bit depth the debanding threshold and dither amplitude\n"
        "refer to: Auto uses the back-buffer depth (10 bits on\n"
        "HDR10 encodings, FP16 precision on scRGB); the manual\n"
        "entries override the detection. Applies only while\n"
        "'Override Debanding & Dithering' is enabled."; > = 0;

uniform int EFX_DN_Debug < ui_category = "Debug"; ui_label = "Debug View"; ui_type = "combo"; ui_items = "Normal\0Split Screen A/B\0Raw Effect\0Absolute Difference\0Signed Contribution\0Depth Buffer\0Edge / Residual Mask\0Banding Detection\0Debanding Contribution\0Dithering Signal\0"; ui_tooltip =
        "Diagnostic views. 0-5 shared: Normal, Split Screen A/B\n"
        "against the pristine frame, Raw Effect, Absolute\n"
        "Difference, Signed Contribution, Depth Buffer. 6 Edge /\n"
        "Residual Mask (edge magnitude, center-vs-neighbor luma\n"
        "difference and depth agreement in RGB).";  ui_category_closed = 1;> = 0;

float EFX_DN_Weight(float3 center, float centerLuma, float3 neighbor, float centerDepth, float neighborDepth, float spatialWeight, bool depthValid)
{
    // Rational bilateral weights avoid an exponential in the tap loop.
    // Center luminance is supplied by the caller and computed only once.
    float colorDelta = max(abs(centerLuma - EFX_Luma(neighbor)),
                           max(max(abs(center.r - neighbor.r), abs(center.g - neighbor.g)), abs(center.b - neighbor.b)) * 0.25);
    float weight = spatialWeight * rcp(1.0 + colorDelta * EFX_DN_ColorSigma);
    if (depthValid)
    {
        // Relative depth delta (|dz| / z - the family-wide edge-stop form;
        // see the a-trous member's comment): consistent rejection by local
        // geometry at every depth instead of far-plane-scaled absolute deltas.
        float depthDelta = abs(centerDepth - neighborDepth) * rcp(max(centerDepth, EFX_EPSILON));
        weight *= rcp(1.0 + depthDelta * EFX_DN_DepthSigma);
    }
    return weight;
}

// Optional Gaussian spatial weighting in texel units. A zero sigma keeps
// each implementation's existing legacy tap weights.
float EFX_DN_SpatialWeight(float dxTexels, float dyTexels, float legacyWeight)
{
    float result = legacyWeight;
    if (EFX_DN_SpatialSigma > 0.0)
    {
        const float sigma = max(EFX_DN_SpatialSigma, EFX_EPSILON);
        const float distSq = dxTexels * dxTexels + dyTexels * dyTexels;
        result = exp2(-distSq / (2.0 * sigma * sigma));
    }
    return result;
}

float4 EFX_DN_Pixel(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
{
    float4 src = EFX_SampleColor(uv);
    float2 px = ReShade::PixelSize;
    // EchelonFX framework control resolution: each per-system Override toggle
    // routes that system to this effect's own uniforms; otherwise the global
    // values published by the "EchelonFX | Framework" effect apply. When the
    // framework is not running, the shipped EchelonFX defaults keep
    // rendering identical.
    float4 EFX_FW0 = EFX_Kernel_Texel(0);
    float4 EFX_FW1 = EFX_Kernel_Texel(1);
    float4 EFX_FW2 = EFX_Kernel_Texel(2);
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_DN_FrameCount);
    // Centralized depth-range resolution through the shared kernel contract.
    // No user-facing Blending or Depth Buffer groups: the effect inherits the
    // framework's global Depth Range (Full Screen at the defaults, so the
    // reconstruction processes the entire frame at zero gate cost; a global
    // range or baseline restricts it like every other effect) and always
    // composites in Normal mode at full opacity (the structural
    // reconstruction-family exemption from the framework's Blending group).
    const EFX_DepthState depthState = EFX_Kernel_DepthState(false, 0, 0.0, 1.0, 0.02, EFX_DN_DepthAvailable, EFX_FWActive, EFX_FW0, EFX_FW1);
    const int blendMode = 0; // Normal
    const float opacity = 1.0;
    const int quality = EFX_Kernel_Quality(EFX_DN_Quality, EFX_FWActive, (int)EFX_FW2.z, EFX_KERNEL_QUALITY);
    int debugMode = EFX_Kernel_Debug(EFX_DN_Debug, EFX_FWActive, (int)EFX_FW2.a);
    // Screenshot guard (the shared EFX_DebugOutput contract applied to this
    // effect's own early-return diagnostic paths and the shared DD previews
    // below): while ReShade captures a screenshot, every diagnostic view (2
    // and above) collapses to Normal for this frame, so no diagnostic can
    // leak into a screenshot. The capture state is fetched once and handed
    // to the final debug compositor (the cached form skips the wrapper's
    // second fetch); with the framework inactive the guard is inert.
    float4 fw9 = float4(1.0, 0.0, 0.5, 0.0);
    [branch] if (debugMode >= 2 && EFX_FWActive)
    {
        fw9 = EFX_Kernel_Texel(9);
        if (fw9.w > 0.5)
            debugMode = 0;
    }
    // Debanding & Dithering resolution through the shared kernel contract
    // Pooled Debanding & Dithering control-texel fetches: texel 4 is
    // consumed while Override DD is enabled (its Global sampling entry
    // resolves through the framework tier in texel 4.w) or a shared DD
    // diagnostic view is selected. Texel 5 is consumed only by the
    // override-off preview (every texel-5 field routes to the local
    // controls under the override), so its fetch folds into that condition
    // (bit-identical: the state the skipped fetch would resolve is never
    // consumed).
    const bool ddNeeded = EFX_DN_OverrideDD || (debugMode >= 7 && debugMode <= 9);
    float4 EFX_FW4 = ddNeeded ? EFX_Kernel_Texel(4) : float4(0.0, 0.0, 0.0, 0.0);
    float4 EFX_FW5 = (ddNeeded && !EFX_DN_OverrideDD) ? EFX_Kernel_Texel(5) : float4(0.0, 0.0, 0.0, 0.0);
    const EFX_DebandDitherState ddState = EFX_Kernel_DebandDitherState(EFX_DN_OverrideDD, EFX_DN_DebandMode, EFX_DN_DebandStrength, EFX_DN_DebandThreshold, EFX_DN_DebandSampling, EFX_DN_DitherMode, EFX_DN_DitherStrength, EFX_DN_OutputBitDepth, EFX_FWActive, EFX_FW4, EFX_FW5, (int)EFX_FW2.z);
    float dilation = (quality == 0) ? 1.0 : ((quality == 1) ? 1.25 : ((quality == 2) ? 2.0 : 3.0));
    // A zero-strength resolve is the identity, so neighbor color/depth
    // fetches are skipped except when the strength-independent edge
    // diagnostic is selected.
    const bool dnActive = EFX_DN_Strength > 0.0 || debugMode == 6;
    float2 ox = float2(px.x * dilation, 0.0);
    float2 oy = float2(0.0, px.y * dilation);
    float3 n = 0.0.xxx, s = 0.0.xxx, e = 0.0.xxx, w = 0.0.xxx;

    float dc = 0.0, dn = 0.0, ds = 0.0, de = 0.0, dw = 0.0;
    bool depthValid = EFX_DN_UseDepth && depthState.usable;
    // Reuse the center depth for the bilateral edge stop and the composite
    // region gate. It is fetched only when at least one of those consumers
    // needs it.
    const bool gateNeedsDepth = depthState.usable && (depthState.layer > 0 || depthState.baseline > 0.0);
    // The center depth is consumed by the bilateral edge stop (impls 0/1),
    // the composite's region gate (a named range or a positive baseline) and
    // the view-6 diagnostic. The Variance-Guided filter (impl 3) derives its
    // edge protection entirely from the color moments and never reads it, so
    // under impl 3 outside the diagnostic the fetch folds out too.
    const bool centerDepthConsumed = gateNeedsDepth
        || (depthValid && (EFX_DN_Implementation != 3 || debugMode == 6));
    if (dnActive)
    {
        n = EFX_SampleColor(uv - oy).rgb;
        s = EFX_SampleColor(uv + oy).rgb;
        e = EFX_SampleColor(uv + ox).rgb;
        w = EFX_SampleColor(uv - ox).rgb;

        if (centerDepthConsumed)
        {
            dc = EFX_SampleDepth(uv);
            // The four neighbor depths feed the bilateral weights (impls 0/1)
            // and the impulse clamp's depth agreement (impl 2); the
            // Variance-Guided filter (impl 3) reads neither - its view-6
            // diagnostic does - so the fetches gate on the implementations
            // that consume them (four dead per-pixel fetches under impl 3).
            if (depthValid && (EFX_DN_Implementation != 3 || debugMode == 6))
            {
                dn = EFX_SampleDepth(uv - oy);
                ds = EFX_SampleDepth(uv + oy);
                de = EFX_SampleDepth(uv + ox);
                dw = EFX_SampleDepth(uv - ox);
            }
        }
    }

    else if (gateNeedsDepth)
    {
        // A restricted Framework depth range still needs its center sample
        // at zero strength because the composite region gate consumes it.
        dc = EFX_SampleDepth(uv);
    }

    float3 rawRGB = src.rgb;
    float3 diagnostic = 0.0.xxx;
    if (dnActive)
    {
    float lumaCenter = EFX_Luma(src.rgb);
    float lumaNeighbor = 0.0;
    float edgeMagnitude = 0.0;
    if (EFX_DN_Implementation == 3 || debugMode == 6)
        edgeMagnitude = max(max(abs(lumaCenter - EFX_Luma(n)), abs(lumaCenter - EFX_Luma(s))),
                            max(abs(lumaCenter - EFX_Luma(e)), abs(lumaCenter - EFX_Luma(w))));
    if (debugMode == 6)
        lumaNeighbor = (EFX_Luma(n) + EFX_Luma(s) + EFX_Luma(e) + EFX_Luma(w)) * 0.25;
    // Depth agreement: consumed by the impulse clamp (impl 2) and the view-6
    // diagnostic (where the neighbor fetches are live). Under the other
    // implementations the neighbor depths are zero-initialized (their
    // fetches fold out), so the computation is gated to keep the dead value
    // and its ALU out of the compiled path.
    float depthAgreement = 1.0;
    if (depthValid && (EFX_DN_Implementation == 2 || debugMode == 6))
    {
        const float neighborDepth = (dn + ds + de + dw) * 0.25;
        const float relativeDepthDelta = abs(dc - neighborDepth) / max(dc, EFX_EPSILON);
        depthAgreement = saturate(rcp(1.0 + relativeDepthDelta * EFX_DN_DepthSigma));
        // Optional worst-neighbor agreement prevents opposing depth
        // discontinuities from cancelling in the four-sample mean.
        if (EFX_DN_Implementation == 2 && EFX_DN_DepthAgreementRobustness > 0.0)
        {
            const float maxNeighborDepthDelta = max(
                max(abs(dc - dn), abs(dc - ds)),
                max(abs(dc - de), abs(dc - dw)));
            const float robustRelativeDepthDelta = maxNeighborDepthDelta / max(dc, EFX_EPSILON);
            const float robustAgreement = saturate(rcp(1.0 + robustRelativeDepthDelta * EFX_DN_DepthSigma));
            depthAgreement = lerp(depthAgreement, robustAgreement,
                                  saturate(EFX_DN_DepthAgreementRobustness));
        }
    }

    // [branch]: uniform implementation selector - exactly one arm's
    // gathers and response run (a flatten would evaluate every arm's
    // work and keep one result). The selector is draw-uniform, so the
    // branch never diverges.
    [branch] if (EFX_DN_Implementation == 3)
    {
        // Local first/second moments provide a variance proxy for post-process
        // noise (not path-sample variance). Flat regions receive stronger
        // suppression; high-contrast edges retain more of the center signal.
        // The variance is a zero-fetch signal (the neighborhood is already in
        // register for the impulse clamp above). Quality and Ultra widen the
        // moments' neighborhood with the diagonal taps (the same diagonal
        // samples the Atrous-Inspired implementation uses) for a more robust
        // variance estimate on diagonal noise patterns.
        float ln = EFX_Luma(n), ls = EFX_Luma(s), le = EFX_Luma(e), lw = EFX_Luma(w);
        // Accumulate moments around the center luminance to avoid the
        // cancellation in E[x*x] - E[x]^2 on high-dynamic-range pixels.
        float dN = ln - lumaCenter, dS = ls - lumaCenter;
        float dE = le - lumaCenter, dW = lw - lumaCenter;
        float meanDelta = (dN + dS + dE + dW) * 0.2;
        float secondMomentDelta = (dN*dN + dS*dS + dE*dE + dW*dW) * 0.2;
        if (quality >= 2)
        {
            // Quality+ widens the moments' neighborhood with the four
            // diagonal taps: a more robust variance estimate on diagonal
            // noise patterns. Ultra further widens with the 2nd-order axial
            // taps for a 13-tap moments neighborhood.
            float3 ne = EFX_SampleColor(uv + float2( px.x, -px.y) * dilation).rgb;
            float3 nw = EFX_SampleColor(uv + float2(-px.x, -px.y) * dilation).rgb;
            float3 se = EFX_SampleColor(uv + float2( px.x,  px.y) * dilation).rgb;
            float3 sw = EFX_SampleColor(uv + float2(-px.x,  px.y) * dilation).rgb;
            float lne = EFX_Luma(ne), lnw = EFX_Luma(nw), lse = EFX_Luma(se), lsw = EFX_Luma(sw);
            float dne = lne - lumaCenter, dnw = lnw - lumaCenter;
            float dse = lse - lumaCenter, dsw = lsw - lumaCenter;
            meanDelta = (meanDelta * 5.0 + dne + dnw + dse + dsw) * (1.0 / 9.0);
            secondMomentDelta = (secondMomentDelta * 5.0
                + dne*dne + dnw*dnw + dse*dse + dsw*dsw) * (1.0 / 9.0);
            if (quality >= 3)
            {
                float2 px2 = px * dilation * 2.0;
                float3 n2 = EFX_SampleColor(uv - float2(0.0, px2.y)).rgb;
                float3 s2 = EFX_SampleColor(uv + float2(0.0, px2.y)).rgb;
                float3 e2 = EFX_SampleColor(uv + float2(px2.x, 0.0)).rgb;
                float3 w2 = EFX_SampleColor(uv - float2(px2.x, 0.0)).rgb;
                float ln2 = EFX_Luma(n2), ls2 = EFX_Luma(s2), le2 = EFX_Luma(e2), lw2 = EFX_Luma(w2);
                float dn2 = ln2 - lumaCenter, ds2 = ls2 - lumaCenter;
                float de2 = le2 - lumaCenter, dw2 = lw2 - lumaCenter;
                meanDelta = (meanDelta * 9.0 + dn2 + ds2 + de2 + dw2) * (1.0 / 13.0);
                secondMomentDelta = (secondMomentDelta * 9.0
                    + dn2*dn2 + ds2*ds2 + de2*de2 + dw2*dw2) * (1.0 / 13.0);
            }
        }
        float variance = max(secondMomentDelta - meanDelta * meanDelta, 0.0);
        float varianceConfidence = saturate(variance * 120.0);
        float edgeConfidence = saturate(1.0 - edgeMagnitude * EFX_DN_ColorSigma * 0.025);
        float adaptiveStrength = EFX_DN_Strength * lerp(0.85, 0.35, varianceConfidence) * edgeConfidence;
        float3 neighborMean = (n + s + e + w) * 0.25;
        // A component-wise arithmetic mean is already inside the convex
        // hull of its four input samples; an additional extrema clamp is an
        // identity and would only add min/max ALU.
        rawRGB = lerp(src.rgb, neighborMean, adaptiveStrength * saturate(1.0 - edgeMagnitude * 3.0));
    }
    else if (EFX_DN_Implementation == 2)
    {
        // Outlier clamp: use the four axial neighbors as a robust local estimate,
        // then suppress isolated high-frequency impulses while preserving depth edges.
        float3 neighborMean = (n + s + e + w) * 0.25;
        float neighborLuma = EFX_Luma(neighborMean);
        float impulse = saturate((abs(lumaCenter - neighborLuma) - 0.01) * EFX_DN_ColorSigma);
        impulse *= depthAgreement;
        // The neighbor mean is bounded by the same four samples; no
        // second extrema clamp is needed before the impulse blend.
        rawRGB = lerp(src.rgb, neighborMean, impulse * EFX_DN_Strength);
    }
    else if (EFX_DN_Implementation >= 0 && EFX_DN_Implementation <= 1)
    {
        // Cross-Bilateral 5-Tap and Atrous-Inspired 9-Tap share the
        // bilateral weighting core.
        float3 sum = src.rgb;
        float weightSum = 1.0;
        float wN = EFX_DN_Weight(src.rgb, lumaCenter, n, dc, dn, EFX_DN_SpatialWeight(0.0, -dilation, 1.0), depthValid);
        float wS = EFX_DN_Weight(src.rgb, lumaCenter, s, dc, ds, EFX_DN_SpatialWeight(0.0, dilation, 1.0), depthValid);
        float wE = EFX_DN_Weight(src.rgb, lumaCenter, e, dc, de, EFX_DN_SpatialWeight(dilation, 0.0, 1.0), depthValid);
        float wW = EFX_DN_Weight(src.rgb, lumaCenter, w, dc, dw, EFX_DN_SpatialWeight(-dilation, 0.0, 1.0), depthValid);
        sum += n * wN + s * wS + e * wE + w * wW;
        weightSum += wN + wS + wE + wW;

        if (EFX_DN_Implementation == 1)
        {
            // A single sparse 3x3 wavelet-style spatial pass, not full SVGF:
            // this selector has no temporal accumulation or variance history.
            float3 ne = EFX_SampleColor(uv + float2( ox.x, -oy.y)).rgb;
            float3 nw = EFX_SampleColor(uv + float2(-ox.x, -oy.y)).rgb;
            float3 se = EFX_SampleColor(uv + float2( ox.x,  oy.y)).rgb;
            float3 sw = EFX_SampleColor(uv + float2(-ox.x,  oy.y)).rgb;
            float dne = 0.0, dnw = 0.0, dse = 0.0, dsw = 0.0;
            if (depthValid)
            {
                dne = EFX_SampleDepth(uv + float2( ox.x, -oy.y));
                dnw = EFX_SampleDepth(uv + float2(-ox.x, -oy.y));
                dse = EFX_SampleDepth(uv + float2( ox.x,  oy.y));
                dsw = EFX_SampleDepth(uv + float2(-ox.x,  oy.y));
            }
            float wNE = EFX_DN_Weight(src.rgb, lumaCenter, ne, dc, dne, EFX_DN_SpatialWeight( dilation, -dilation, 0.5), depthValid);
            float wNW = EFX_DN_Weight(src.rgb, lumaCenter, nw, dc, dnw, EFX_DN_SpatialWeight(-dilation, -dilation, 0.5), depthValid);
            float wSE = EFX_DN_Weight(src.rgb, lumaCenter, se, dc, dse, EFX_DN_SpatialWeight( dilation,  dilation, 0.5), depthValid);
            float wSW = EFX_DN_Weight(src.rgb, lumaCenter, sw, dc, dsw, EFX_DN_SpatialWeight(-dilation,  dilation, 0.5), depthValid);
            sum += ne * wNE + nw * wNW + se * wSE + sw * wSW;
            weightSum += wNE + wNW + wSE + wSW;
            // Quality and Ultra widen the kernel with 2nd-order axial taps
            // (at 2x dilation): the wider footprint smooths broader noise
            // patches without the extra cost of a second full iteration.
            // Ultra additionally adds 2nd-order diagonal taps (at 2x dilation
            // on both axes) for corner coverage. Both extensions share the
            // same edge-stop weights as the existing taps (no separate sigma).
            if (quality >= 2)
            {
                float2 ox2 = ox * 2.0;
                float2 oy2 = oy * 2.0;
                float3 n2 = EFX_SampleColor(uv - oy2).rgb;
                float3 s2 = EFX_SampleColor(uv + oy2).rgb;
                float3 e2 = EFX_SampleColor(uv + ox2).rgb;
                float3 w2 = EFX_SampleColor(uv - ox2).rgb;
                float dn2 = 0.0, ds2 = 0.0, de2 = 0.0, dw2 = 0.0;
                if (depthValid)
                {
                    dn2 = EFX_SampleDepth(uv - oy2);
                    ds2 = EFX_SampleDepth(uv + oy2);
                    de2 = EFX_SampleDepth(uv + ox2);
                    dw2 = EFX_SampleDepth(uv - ox2);
                }
                float wN2 = EFX_DN_Weight(src.rgb, lumaCenter, n2, dc, dn2, EFX_DN_SpatialWeight(0.0, 2.0 * dilation, 0.5), depthValid);
                float wS2 = EFX_DN_Weight(src.rgb, lumaCenter, s2, dc, ds2, EFX_DN_SpatialWeight(0.0, 2.0 * dilation, 0.5), depthValid);
                float wE2 = EFX_DN_Weight(src.rgb, lumaCenter, e2, dc, de2, EFX_DN_SpatialWeight(2.0 * dilation, 0.0, 0.5), depthValid);
                float wW2 = EFX_DN_Weight(src.rgb, lumaCenter, w2, dc, dw2, EFX_DN_SpatialWeight(2.0 * dilation, 0.0, 0.5), depthValid);
                sum += n2 * wN2 + s2 * wS2 + e2 * wE2 + w2 * wW2;
                weightSum += wN2 + wS2 + wE2 + wW2;
                if (quality >= 3)
                {
                    // Ultra adds diagonal taps at twice the base dilation.
                    // Their spatial weights use the same optional Gaussian sigma.
                    float3 ne2 = EFX_SampleColor(uv + float2( ox2.x, -oy2.y)).rgb;
                    float3 nw2 = EFX_SampleColor(uv + float2(-ox2.x, -oy2.y)).rgb;
                    float3 se2 = EFX_SampleColor(uv + float2( ox2.x,  oy2.y)).rgb;
                    float3 sw2 = EFX_SampleColor(uv + float2(-ox2.x,  oy2.y)).rgb;
                    float dne2 = 0.0, dnw2 = 0.0, dse2 = 0.0, dsw2 = 0.0;
                    if (depthValid)
                    {
                        dne2 = EFX_SampleDepth(uv + float2( ox2.x, -oy2.y));
                        dnw2 = EFX_SampleDepth(uv + float2(-ox2.x, -oy2.y));
                        dse2 = EFX_SampleDepth(uv + float2( ox2.x,  oy2.y));
                        dsw2 = EFX_SampleDepth(uv + float2(-ox2.x,  oy2.y));
                    }
                    float wNE2 = EFX_DN_Weight(src.rgb, lumaCenter, ne2, dc, dne2, EFX_DN_SpatialWeight( 2.0 * dilation, -2.0 * dilation, 0.35), depthValid);
                    float wNW2 = EFX_DN_Weight(src.rgb, lumaCenter, nw2, dc, dnw2, EFX_DN_SpatialWeight(-2.0 * dilation, -2.0 * dilation, 0.35), depthValid);
                    float wSE2 = EFX_DN_Weight(src.rgb, lumaCenter, se2, dc, dse2, EFX_DN_SpatialWeight( 2.0 * dilation,  2.0 * dilation, 0.35), depthValid);
                    float wSW2 = EFX_DN_Weight(src.rgb, lumaCenter, sw2, dc, dsw2, EFX_DN_SpatialWeight(-2.0 * dilation,  2.0 * dilation, 0.35), depthValid);
                    sum += ne2 * wNE2 + nw2 * wNW2 + se2 * wSE2 + sw2 * wSW2;
                    weightSum += wNE2 + wNW2 + wSE2 + wSW2;
                }
            }
        }
        float3 filtered = sum / max(weightSum, EFX_EPSILON);
        rawRGB = lerp(src.rgb, filtered, EFX_DN_Strength);
    }
    // Edge/depth diagnostic (view 6): computed inside the same dnActive gate
    // as the response and further gated on the view itself - view 6 is the
    // only consumer (the shared EFX_DebugOutput renders the diagnostic slot
    // at debug 6 alone), so the saturate folds out of every non-diagnostic
    // frame while the gated inputs above keep the view's readout
    // strength-independent.
    if (debugMode == 6)
        diagnostic = saturate(float3(edgeMagnitude * 8.0, abs(lumaCenter - lumaNeighbor) * 8.0, depthAgreement));
    }

    // Optional shared neighborhood-moments output clamp.
    // The response is clamped into the source's own pixel-spaced 3x3 box (the
    // shared EFX_MomentClampBox core, widened by the dial-scaled pad),
    // bounding every implementation's output against the signal the
    // neighborhood actually carries. Strength-gated so the documented
    // Strength-0 neutral fold stays exact.
    if (EFX_DN_MomentClamp > 0.0 && EFX_DN_Strength > 0.0)
        rawRGB = EFX_MomentClampBox(uv, rawRGB, EFX_DN_MomentClamp);

    float4 raw = float4(rawRGB, src.a);
    float region = EFX_Kernel_DepthGateD(dc, depthState, 1.0);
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
        if (EFX_DN_OverrideDD || (debugMode >= 7 && debugMode <= 9))
            finalColor = EFX_Kernel_DebandDitherScoped(finalColor, uv, pos.xy, ddState, debugMode, 7, region);
    // (The edge/depth diagnostic computes inside the same dnActive gate as
    // the response - view 6 is the only consumer and keeps the analysis
    // fetches alive through the predicate.)
    float3 diagnosticOut = (debugMode == 6) ? diagnostic : 0.0.xxx;
    return EFX_DebugOutputCached(src, raw, finalColor, debugMode, diagnosticOut, uv, EFX_FWActive,
                           depthState.layer, depthState.nearBound, depthState.farBound,
                           depthState.cull, depthState.usable, fw9);
}

technique EchelonFX_SpatialDenoiser <
    enabled = false;
    ui_label = "EchelonFX | Spatial Denoiser";
    ui_tooltip =
        "****************************************************************\n"
        "*                                                              *\n"
        "*                 EchelonFX | Spatial Denoiser                 *\n"
        "*                                                              *\n"
        "****************************************************************\n"
        "\n"
        "Description:\n"
        "Reduces image noise with spatial filters that balance\n"
        "smoothing against edge and detail preservation.\n"
        "\n"
        "Implementations:\n"
        "1. Cross-Bilateral 5-Tap: Filters a compact cross-shaped\n"
        "   neighborhood using color and depth weights.\n"
        "\n"
        "2. Atrous-Inspired 9-Tap: Applies a dilated, edge-aware\n"
        "   neighborhood filter.\n"
        "\n"
        "3. Impulse / Firefly Clamp: Limits isolated bright or dark\n"
        "   outliers.\n"
        "\n"
        "4. Variance-Guided Adaptive Filter: Adjusts filtering using\n"
        "   local variance and edge information.\n"
        "\n"
        "Usage:\n"
        "Depth-aware weighting is optional. Enable it only when the\n"
        "depth buffer is usable.\n"
        "\n"
        "****************************************************************";
    // Enforce the category display order so the primary group leads and the
    // spatial-only effect carries no Motion Vectors group (ReShade sorts
    // categories alphabetically by default; this annotation overrides that
    // order).
    ui_category_order = "Spatial Denoising\0Debanding & Dithering\0Debug\0";
>
{
    pass SpatialDenoiser { VertexShader = PostProcessVS; PixelShader = EFX_DN_Pixel; }
}
