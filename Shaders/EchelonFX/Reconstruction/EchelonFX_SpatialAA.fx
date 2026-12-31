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

EchelonFX | Spatial Anti-Aliasing

Reduces jagged edges with luminance-, color-, directional-, and pattern-based
spatial resolve methods.

===============================================================================*/

#include "../Core/EchelonFX_Kernel.fxh"
uniform int EFX_AA_Implementation < ui_category = "Spatial Anti-Aliasing"; ui_label = "Implementation"; ui_type = "combo"; ui_items = "Luma Edge AA\0Color Edge AA\0Soft Spatial AA\0Directional 8-Tap Resolve\0SMAA-Style Edge Detect\0"; ui_tooltip =
        "Luma Edge: luminance-based detection. Color Edge: per-\n"
        "channel detection. Soft Spatial: center-weighted averaging.\n"
        "Directional 8-Tap: resolves across the dominant edge.\n"
        "SMAA-Style: subpixel offset and local pattern analysis.";  ui_category_closed = 1;> = 0;
uniform int EFX_AA_Quality < ui_category = "Spatial Anti-Aliasing"; ui_label = "Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip =
        "Luma/Color and Soft use 4/4/8/12 neighbor taps.\n"
        "Directional uses 4 taps in Performance and 8 from Balanced;\n"
        "higher tiers strengthen its diagonal blend. SMAA-Style adds\n"
        "0/2/4/8 pattern taps. Performance also damps the resolved\n"
        "blend to 0.65 for every implementation. Global follows\n"
        "Framework Quality."; > = 1;
uniform float EFX_AA_Threshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Spatial Anti-Aliasing"; ui_label = "Edge Threshold"; ui_min = 0.005; ui_max = 0.25; ui_step = 0.005; ui_tooltip =
        "Neighborhood luma (or per-channel) range above which\n"
        "pixels count as edges; lower values smooth more pixels,\n"
        "higher values limit the effect to strong edges."; > = 0.06;
uniform float EFX_AA_Strength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Spatial Anti-Aliasing"; ui_label = "Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Maximum blend toward the neighborhood average on detected\n"
        "edges, before the edge gate and quality damping. 0\n"
        "bypasses the effect with no neighbor sampling."; > = 0.6;
uniform float EFX_AA_EdgeResponseFloor < __UNIFORM_SLIDER_FLOAT1 ui_category = "Spatial Anti-Aliasing"; ui_label = "Edge Response Floor"; ui_min = 0.0; ui_max = 0.5; ui_step = 0.01; ui_tooltip =
        "The normalized edge-response dead zone: detected edges\n"
        "whose normalized response falls at or below this floor\n"
        "receive no anti-aliasing regardless of Strength, and the\n"
        "response ramps to full strength at edge 1.0. It is the\n"
        "second, normalized knee on top of the Threshold (which\n"
        "decides which luma ranges count as an edge at all)."; > = 0.35;
uniform float EFX_AA_SubpixelMix < __UNIFORM_SLIDER_FLOAT1 ui_category = "Spatial Anti-Aliasing"; ui_label = "Subpixel Accuracy"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "SMAA-Style Edge Detect only: strength of the subpixel edge\n"
        "response. Scales the subpixel offset blend, the 2nd-order\n"
        "pattern weights and the Ultra corner gather alike, so 0 is\n"
        "exactly neutral at every tier and 1 is the full response\n"
        "at maximum Strength. 0.5 is the default operating point.\n"
        "Other implementations ignore this control."; > = 0.5;
uniform bool EFX_AA_DiagonalRefinement < ui_category = "Spatial Anti-Aliasing"; ui_label = "Diagonal Refinement"; ui_tooltip =
        "Reconstructs near-diagonal staircase edges along their dominant\n"
        "diagonal (the FSR-EASU/SGSR lineage): when a diagonal gradient\n"
        "dominates both axial gradients, the resolve blends toward the\n"
        "diagonal pair that runs ALONG the edge instead of across it.\n"
        "Consumed by the Directional 8-Tap implementation at Balanced\n"
        "quality and above; the other implementations ignore it.\n"
        ""; > = false;
uniform bool EFX_AA_DepthAware < ui_category = "Spatial Anti-Aliasing"; ui_label = "Depth-Aware Edge Gating"; ui_tooltip =
        "When valid depth is available, suppresses edge detection\n"
        "across depth discontinuities so foreground silhouettes do\n"
        "not smear into the background (5 depth fetches per\n"
        "edge-candidate pixel). Disable for UI or overlay-only\n"
        "frames where depth is unavailable or unrepresentative.\n"
        "Off blends every pixel with its spatial neighbors."; > = true;
uniform bool EFX_AA_NeighborhoodClip < ui_category = "Spatial Anti-Aliasing"; ui_label = "Neighborhood Clip"; ui_tooltip =
        "Clamps the resolved average into the axial 4-tap\n"
        "neighborhood box before the mix, so edge-modulated\n"
        "weights cannot push the reconstruction past what the\n"
        "surrounding signal carries (the same guarantee the\n"
        "denoisers' moment clamp gives their resolves). Off (the\n"
        "default) keeps each resolve unclamped."; > = false;
// Per-effect runtime source uniforms (the suite-wide frame-sources contract:
// each effect declares its own hidden source uniforms - ReShade merges nothing;
// bufready_depth is silently dropped on ReShade 5.0+, so EFX_AA_DepthAvailable is
// only the 4.x framework-off fallback - the live depth-presence verdict comes
// from the framework control texture).
uniform int   EFX_AA_FrameCount < source = "framecount"; hidden = true; >;
uniform bool  EFX_AA_DepthAvailable < source = "bufready_depth"; hidden = true; >;
// Debanding & Dithering group (Override toggle first; inherits the framework globals while OFF).
uniform bool EFX_AA_OverrideDD < ui_category = "Debanding & Dithering"; ui_category_toggle = 1; ui_label = "Override Debanding & Dithering"; ui_tooltip =
        "When enabled, local settings apply only within this\n"
        "effect's active Framework depth region. Otherwise, the\n"
        "full-screen Framework settings apply.";  ui_category_closed = 1;> = false;
uniform int EFX_AA_DebandMode < ui_category = "Debanding & Dithering"; ui_label = "Debanding System"; ui_type = "combo"; ui_items = "Off\0Standard\0Advanced\0"; ui_tooltip =
        "Debanding applied to this effect's output: Off costs\n"
        "nothing; Standard runs one neighborhood pass at the\n"
        "resolved sampling quality; Advanced adds a second pass at\n"
        "doubled radius for wider banding steps. Applies only while\n"
        "'Override Debanding & Dithering' is enabled."; > = 0;
uniform float EFX_AA_DebandStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Debanding Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "How far neighborhood samples within the detection\n"
        "threshold pull this effect's output toward the local\n"
        "average (0 = no change, 1 = full pull). Applies only while\n"
        "'Override Debanding & Dithering' is enabled."; > = 0.75;
uniform float EFX_AA_DebandThreshold < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Banding Detection Threshold"; ui_min = 0.0; ui_max = 4.0; ui_step = 0.05; ui_tooltip =
        "Maximum distance, in LSB units of the output bit depth,\n"
        "for a neighborhood sample to count as banding evidence;\n"
        "larger differences are preserved as detail. Applies only\n"
        "while 'Override Debanding & Dithering' is enabled."; > = 1.0;
uniform int EFX_AA_DebandSampling < ui_category = "Debanding & Dithering"; ui_label = "Sampling Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip =
        "Tap count of the debanding neighborhood: Performance and\n"
        "Balanced sample 4 taps in one iteration, Quality and Ultra\n"
        "run two iterations (8 taps) with Ultra fading acceptance\n"
        "smoothly. Global follows the shared quality level of\n"
        "'EchelonFX | Framework'. Applies only while 'Override\n"
        "Debanding & Dithering' is enabled."; > = 4;
uniform int EFX_AA_DitherMode < ui_category = "Debanding & Dithering"; ui_label = "Dithering System"; ui_type = "combo"; ui_items = "Off\0Ordered\0Blue Noise\0"; ui_tooltip =
        "Dither added to this effect's output after debanding: Off,\n"
        "Ordered (deterministic 8x8 Bayer) or Blue Noise\n"
        "(high-pass-ranked blue-noise tile). Both are temporally\n"
        "stable and bounded to half an LSB of the output bit depth.\n"
        "Applies only while 'Override Debanding & Dithering' is\n"
        "enabled."; > = 0;
uniform float EFX_AA_DitherStrength < __UNIFORM_SLIDER_FLOAT1 ui_category = "Debanding & Dithering"; ui_label = "Dithering Strength"; ui_min = 0.0; ui_max = 1.0; ui_step = 0.05; ui_tooltip =
        "Dither amplitude: 1.0 is the full +/-0.5 LSB of the output\n"
        "bit depth. Applies only while 'Override Debanding &\n"
        "Dithering' is enabled."; > = 1.0;
uniform int EFX_AA_OutputBitDepth < ui_category = "Debanding & Dithering"; ui_label = "Output Bit Depth"; ui_type = "combo"; ui_items = "Auto\06-bit\08-bit\010-bit\016-bit\0"; ui_tooltip =
        "Bit depth the debanding threshold and dither amplitude\n"
        "refer to: Auto uses the back-buffer depth (10 bits on\n"
        "HDR10 encodings, FP16 precision on scRGB); the manual\n"
        "entries override the detection. Applies only while\n"
        "'Override Debanding & Dithering' is enabled."; > = 0;

uniform int EFX_AA_Debug < ui_category = "Debug"; ui_label = "Debug View"; ui_type = "combo"; ui_items = "Normal\0Split Screen A/B\0Raw Effect\0Absolute Difference\0Signed Contribution\0Depth Buffer\0Edge Mask\0Banding Detection\0Debanding Contribution\0Dithering Signal\0"; ui_tooltip =
        "Diagnostic views. 0-5 shared: Normal, Split Screen A/B\n"
        "against the pristine frame, Raw Effect, Absolute\n"
        "Difference, Signed Contribution, Depth Buffer. 6 Edge Mask\n"
        "(detected edge strength). 7-9 Debanding & Dithering:\n"
        "Banding Detection (green acceptance evidence over a dimmed\n"
        "image), Debanding Contribution (x4), Dithering Signal\n"
        "(x8).";  ui_category_closed = 1;> = 0;

// SMAA-Style Edge Detect helpers (single-pass SMAA 1x lineage).
// The cross-blend weights pattern needs only the existing 1st-order cross
// taps plus a few 2nd-order taps along the perpendicular axis; the helper
// is bit-identical to no-AA when Strength=0 (the aaActive predicate keeps
// every neighbor fetch out of the dead Strength-0 path) and is independent
// of the Effect Implementation selector (the SMAA path below routes through
// it only when EFX_AA_Implementation == 4).
//
// Local luma helpers reused by the SMAA path. Hoisted as static inline
// functions so the cross-blend pattern reads cleanly; fxc inlines these and
// the texture-fetch cost is unchanged from a hand-inlined read.
float EFX_AA_SmaaEdgeWeight(float lC, float lN, float lS, float lE, float lW,
                            float threshold)
{
    // Edge weight: the 1st-order luma cross weighted by the dominant-axis
    // difference, thresholded against the local range - the SMAA-1x edge-
    // detection gate. The classic SMAA derivation combines both axes
    // ((d.x + d.y) / max(threshold, luma_range)); this implementation takes
    // the stronger of the two axis differences (max(dH, dV)), which keeps
    // the perpendicular-blend response sharp on single-axis edges instead of
    // diluting it with the orthogonal pair's sum. The threshold gate matches
    // SMAA's edge-detection form.
    // Compare the center against both sides. Opposing-neighbor-only
    // differences miss isolated bright/dark pixels when the four neighbors
    // agree with one another.
    float dH = max(abs(lC - lW), abs(lC - lE));
    float dV = max(abs(lC - lN), abs(lC - lS));
    // Include the center in the local contrast range so the same threshold
    // rule is used for both edge orientations.
    float lumaRange = max(max(lC, max(max(lN, lS), max(lE, lW)))
                        - min(lC, min(min(lN, lS), min(lE, lW))), EFX_EPSILON);
    return saturate(max(dH, dV) / max(threshold, lumaRange));
}

// Subpixel edge offset along the dominant gradient direction: a contrast-
// weighted centroid of the perpendicular axis taps, scaled into [-1, +1] so
// it can drive a subpixel blend without leaving the source neighborhood.
// 0 means the edge sits on the center texel (no subpixel shift); +/-1 means
// the edge sits on a neighbor texel.
float EFX_AA_SmaaSubpixelOffset(float lC, float lN, float lS, float lE, float lW,
                                bool horizontal)
{
    float result = 0.0;
    if (horizontal)
    {
        // A horizontal edge distributes subpixel weight on the vertical axis.
        // Absolute contrast handles both bright-on-dark and dark-on-bright
        // transitions; the normalized difference selects the stronger side.
        const float nW = abs(lC - lN);
        const float sW = abs(lC - lS);
        const float wsum = nW + sW;
        if (!(wsum < EFX_EPSILON))
            result = (sW - nW) / wsum;
    }
    else
    {
        // A vertical edge distributes subpixel weight on the horizontal axis.
        const float eW = abs(lC - lE);
        const float wW = abs(lC - lW);
        const float wsum = eW + wW;
        if (!(wsum < EFX_EPSILON))
            result = (eW - wW) / wsum;
    }
    return result;
}

float4 EFX_AA_Pixel(float4 pos : SV_Position, float2 uv : TEXCOORD) : SV_Target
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
    const bool EFX_FWActive = EFX_Kernel_FrameworkActive(EFX_FW0, EFX_AA_FrameCount);
    // Centralized depth-range resolution through the shared kernel contract.
    // No user-facing Blending or Depth Buffer groups: the effect inherits the
    // framework's global Depth Range (Full Screen at the defaults, so the
    // reconstruction processes the entire frame at zero gate cost; a global
    // range or baseline restricts it like every other effect) and always
    // composites in Normal mode at full opacity (the structural
    // reconstruction-family exemption from the framework's Blending group).
    const EFX_DepthState depthState = EFX_Kernel_DepthState(false, 0, 0.0, 1.0, 0.02, EFX_AA_DepthAvailable, EFX_FWActive, EFX_FW0, EFX_FW1);
    const int blendMode = 0; // Normal
    const float opacity = 1.0;
    const int quality = EFX_Kernel_Quality(EFX_AA_Quality, EFX_FWActive, (int)EFX_FW2.z, EFX_KERNEL_QUALITY);
    int debugMode = EFX_Kernel_Debug(EFX_AA_Debug, EFX_FWActive, (int)EFX_FW2.a);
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
    const bool ddNeeded = EFX_AA_OverrideDD || (debugMode >= 7 && debugMode <= 9);
    float4 EFX_FW4 = ddNeeded ? EFX_Kernel_Texel(4) : float4(0.0, 0.0, 0.0, 0.0);
    float4 EFX_FW5 = (ddNeeded && !EFX_AA_OverrideDD) ? EFX_Kernel_Texel(5) : float4(0.0, 0.0, 0.0, 0.0);
    const EFX_DebandDitherState ddState = EFX_Kernel_DebandDitherState(EFX_AA_OverrideDD, EFX_AA_DebandMode, EFX_AA_DebandStrength, EFX_AA_DebandThreshold, EFX_AA_DebandSampling, EFX_AA_DitherMode, EFX_AA_DitherStrength, EFX_AA_OutputBitDepth, EFX_FWActive, EFX_FW4, EFX_FW5, (int)EFX_FW2.z);
    // Depth-aware edge gating: every implementation optionally consults the
    // shared depth-presence verdict to suppress edge
    // detection across depth discontinuities. The depth-edge verdict shares
    // the framework depth-usable predicate (ReShade 5.0+ drops bufready_depth;
    // the unified EFX_Kernel_DepthUsable verdict is authoritative).
    const bool depthEdgeUsable = EFX_AA_DepthAware && depthState.usable;
    // At zero Strength the resolve is an identity, so neighbor color and
    // depth work is skipped unless the edge diagnostic needs it.
    bool aaActive = EFX_AA_Strength > 0.0 || debugMode == 6;
    // The axial fetches sit behind an if-guard, not a select: a ternary form
    // lets the compiler issue the load and pick the result (both arms of a
    // ?: are evaluated), while the branch form lets the uniform-coherent
    // Strength-0 path skip the fetches outright - the same if-guard fold the
    // Spatial Denoiser's dnActive and the AO estimator's aoActive use for
    // their documented Strength-0 bypasses.
    float3 n = src.rgb, s = src.rgb, e = src.rgb, w = src.rgb;
    if (aaActive)
    {
        n = EFX_SampleColor(uv + float2(0,-px.y)).rgb;
        s = EFX_SampleColor(uv + float2(0, px.y)).rgb;
        e = EFX_SampleColor(uv + float2( px.x,0)).rgb;
        w = EFX_SampleColor(uv + float2(-px.x,0)).rgb;
    }
    float lC = EFX_Luma(src.rgb); float lN = EFX_Luma(n); float lS = EFX_Luma(s); float lE = EFX_Luma(e); float lW = EFX_Luma(w);
    // Include the center pixel and all four axial neighbors. Omitting the center
    // misses isolated high-contrast pixels when all surrounding samples match.
    float lumaMin = min(lC, min(min(lN, lS), min(lE, lW)));
    float lumaMax = max(lC, max(max(lN, lS), max(lE, lW)));
    float range = lumaMax - lumaMin;
    float edge = saturate(range / max(EFX_AA_Threshold, EFX_EPSILON));
    if (EFX_AA_Implementation == 1)
    {
        // Use the maximum RGB channel range across the center and axial
        // neighbors so chromatic edges with little luma contrast are detected.
        float3 colorLo = min(src.rgb, min(min(n, s), min(e, w)));
        float3 colorHi = max(src.rgb, max(max(n, s), max(e, w)));
        float colorRange = max(max(colorHi.r - colorLo.r, colorHi.g - colorLo.g), colorHi.b - colorLo.b);
        edge = saturate(colorRange / max(EFX_AA_Threshold, EFX_EPSILON));
    }
    // Optional depth-aware edge suppression: when the local depth span exceeds
    // the cull tolerance, the edge straddles a silhouette boundary and the
    // spatial resolve would smear across it. The verdict uses the SAME depth
    // gate predicate as the framework composite so depth-disabled scenes pay
    // no extra depth fetch. The fetch is gated by both depthEdgeUsable and
    // aaActive (the Strength-0 path skips it).
    float depthEdgeFactor = 1.0;
    // Reuse one center-depth sample for the edge test and the composite
    // region gate, avoiding a duplicate depth fetch.
    float regionDepth = 0.0;
    const bool gateNeedsDepth = depthState.usable && (depthState.baseline > 0.0 || depthState.layer > 0);
    // The five-tap depth-edge fetch runs only where the edge can survive the
    // composite gate: the edge gate is exactly 0 for an edge at or below the
    // Edge Response Floor whether or not the depth factor scales it (a
    // factor <= 1 can only lower it), so flat pixels skip the five depth
    // reads with identical output. The edge
    // diagnostic view keeps the suppressed readout alive.
    if (depthEdgeUsable && aaActive && (edge > saturate(EFX_AA_EdgeResponseFloor) || debugMode == 6))
    {
        regionDepth = EFX_SampleDepth(uv);
        float dN = EFX_SampleDepth(uv + float2(0,-px.y));
        float dS = EFX_SampleDepth(uv + float2(0, px.y));
        float dE = EFX_SampleDepth(uv + float2( px.x,0));
        float dW = EFX_SampleDepth(uv + float2(-px.x,0));
        // Normalize the largest center-to-neighbor delta by local depth,
        // floored at 0.025 to avoid unstable near-zero division. This is a
        // soft edge stop: the factor fades linearly to zero at a 50% relative
        // span rather than imposing a binary depth-cull threshold.
        float depthScale = max(regionDepth, 0.025);
        float maxDelta = max(max(abs(dN - regionDepth), abs(dS - regionDepth)),
                             max(abs(dE - regionDepth), abs(dW - regionDepth))) / depthScale;
        depthEdgeFactor = saturate(1.0 - maxDelta * 2.0);
        edge *= depthEdgeFactor;
    }
    else if (gateNeedsDepth)
    {
        // The depth-edge suppression is off but the composite's depth gate
        // still needs the pixel depth (a restricted range or a positive
        // baseline): fetch it exactly once for the DepthGateD form below.
        regionDepth = EFX_SampleDepth(uv);
    }
    // Per-implementation resolve target: the plain 4-neighbor mean is the
    // Luma/Color implementations' resolve (0/1, the trailing else below);
    // each specialized implementation assigns its own form, so the shared
    // mean is only computed on the paths that consume it (a uniform-coherent
    // selector: exactly one arm runs).
    float3 average;
    // [branch]: uniform implementation selector - exactly one arm's
    // gathers and response run (a flatten would evaluate every arm's
    // work and keep one result). The selector is draw-uniform, so the
    // branch never diverges.
    [branch] if (EFX_AA_Implementation == 2)
    {
        // Soft Spatial AA: the center-weighted 6-term mean. The Quality
        // ladder mirrors the Luma/Color resolve below (Quality adds the four
        // diagonals, Ultra the second-order axial ring), each behind the
        // aaActive fold gate.
        average = (src.rgb * 2.0 + n + s + e + w) / 6.0;
        if (aaActive && quality >= 2)
        {
            float3 ne = EFX_SampleColor(uv + px * float2( 1.0, -1.0)).rgb;
            float3 nw = EFX_SampleColor(uv + px * float2(-1.0, -1.0)).rgb;
            float3 se = EFX_SampleColor(uv + px * float2( 1.0,  1.0)).rgb;
            float3 sw = EFX_SampleColor(uv + px * float2(-1.0,  1.0)).rgb;
            average = (src.rgb * 2.0 + n + s + e + w + ne + nw + se + sw) / 10.0;
            if (quality >= 3)
            {
                float3 n2 = EFX_SampleColor(uv - float2(0.0, px.y * 2.0)).rgb;
                float3 s2 = EFX_SampleColor(uv + float2(0.0, px.y * 2.0)).rgb;
                float3 e2 = EFX_SampleColor(uv + float2(px.x * 2.0, 0.0)).rgb;
                float3 w2 = EFX_SampleColor(uv - float2(px.x * 2.0, 0.0)).rgb;
                average = (src.rgb * 2.0 + n + s + e + w + ne + nw + se + sw) / 12.0 + (n2 + s2 + e2 + w2) / 24.0;
            }
        }
    }
    else if (EFX_AA_Implementation == 3)
    {
        float horizontalGradient = abs(lE - lW);
        float verticalGradient = abs(lN - lS);
        float3 directional = (horizontalGradient >= verticalGradient) ? (e + w) * 0.5 : (n + s) * 0.5;
        average = directional;
        // Performance mode uses only the four axial samples. Balanced and above
        // add four diagonal samples to refine corner coverage. The fetches sit
        // behind the aaActive gate too: at Strength 0 the corner weight is
        // provably zero (edgeGate * 0), so the four diagonal fetches fold out
        // of the dead path with the axial four.
        if (aaActive && quality != 0)
        {
            float3 ne = EFX_SampleColor(uv + px * float2( 1.0, -1.0)).rgb;
            float3 nw = EFX_SampleColor(uv + px * float2(-1.0, -1.0)).rgb;
            float3 se = EFX_SampleColor(uv + px * float2( 1.0,  1.0)).rgb;
            float3 sw = EFX_SampleColor(uv + px * float2(-1.0,  1.0)).rgb;
            float3 diagonal = (ne + nw + se + sw) * 0.25;
            float cornerWeight = saturate(min(horizontalGradient, verticalGradient) / max(EFX_AA_Threshold, EFX_EPSILON));
            float qualityWeight = (quality == 1) ? 0.35 : ((quality == 2) ? 0.40 : 0.45);
            average = lerp(directional, diagonal, cornerWeight * qualityWeight);
            // Opt-in diagonal refinement (the FSR-EASU/SGSR lineage): when a
            // diagonal gradient dominates both axial gradients, the edge runs
            // near 45 degrees and the axial resolve reconstructs ACROSS the
            // contour; blend toward the diagonal pair that runs ALONG the
            // edge instead (the pair whose own luma difference is smallest -
            // the low-gradient diagonal is the edge direction).
            [branch] if (EFX_AA_DiagonalRefinement)
            {
                const float lNE = EFX_Luma(ne), lNW = EFX_Luma(nw);
                const float lSE = EFX_Luma(se), lSW = EFX_Luma(sw);
                const float diagNESW = abs(lNE - lSW);
                const float diagNWSE = abs(lNW - lSE);
                const float axialMax = max(horizontalGradient, verticalGradient);
                const float diagMax = max(diagNESW, diagNWSE);
                if (diagMax > axialMax && diagMax > EFX_EPSILON)
                {
                    // A large NE<->SW gradient means the edge runs NW-SE, so
                    // average the NW/SE pair (and symmetrically).
                    const float3 alongEdge = (diagNESW >= diagNWSE)
                        ? (nw + se) * 0.5 : (ne + sw) * 0.5;
                    const float diagDominance = diagMax / max(diagMax + axialMax, EFX_EPSILON);
                    average = lerp(average, alongEdge, diagDominance * 0.85);
                }
            }
        }
    }
    else if (EFX_AA_Implementation == 4)
    {
        // SMAA-Style Edge Detect (single-pass SMAA 1x lineage):
        //   1. cross-blend edge weight from the 1st-order luma cross (already
        //      in register: lC, lN, lS, lE, lW);
        //   2. dominant gradient direction verdict (horizontal vs vertical);
        //   3. 2nd-order taps along the perpendicular axis for U/L/Z pattern
        //      discrimination (Quality and Ultra widen the search);
        //   4. subpixel edge offset along the perpendicular axis (the
        //      contrast-weighted centroid) drives a 4-tap weighted blend
        //      across the perpendicular axis;
        //   5. corner rounding (Ultra only) using the existing 4 diagonal
        //      taps to soften pixel corners.
        // All taps are edge-aware (zero weight outside the edge mask), so the
        // resolve is bit-identical to no-AA on flat regions. The horizontal
        // verdict uses the 1st-order gradient sign; the perpendicular axis
        // gets the subpixel offset.
        float horizontalGradient = abs(lE - lW);
        float verticalGradient = abs(lN - lS);
        // E-W variation means a vertical edge; N-S variation means a
        // horizontal edge. Blend across the edge, not along it. Ties resolve
        // to the vertical-edge case, matching the Directional implementation.
        bool horizontal = (verticalGradient > horizontalGradient);
        float smaaEdge = EFX_AA_SmaaEdgeWeight(lC, lN, lS, lE, lW, EFX_AA_Threshold) * depthEdgeFactor;
        // Perpendicular axis taps for the subpixel blend: a horizontal edge
        // blends across N/S, a vertical edge blends across E/W.
        float3 perpPos, perpNeg;
        float perpPosL, perpNegL;
        if (horizontal)
        {
            perpPos = s; perpNeg = n; perpPosL = lS; perpNegL = lN;
        }
        else
        {
            perpPos = e; perpNeg = w; perpPosL = lE; perpNegL = lW;
        }
        // Subpixel edge offset: 0 (edge on center) to +/-1 (edge on a
        // perpendicular neighbor). The SMAA 1x lineage derives this from the
        // contrast-weighted centroid of the perpendicular axis.
        float subpixelOffset = EFX_AA_SmaaSubpixelOffset(lC, lN, lS, lE, lW, horizontal);
        float subpixelWeight = EFX_AA_SubpixelMix * saturate(smaaEdge);
        // 4-tap perpendicular blend: center weighted toward the subpixel-
        // offset position; the perpendicular neighbors receive the residual
        // weight scaled by edge strength.
        // Reserve half the subpixel response for the two edge sides. The
        // signed centroid redistributes that fixed side budget; a centered
        // edge therefore still receives a symmetric blend instead of a
        // zero-neighbor identity. The weights sum to one before pattern taps.
        float sideMix = subpixelWeight * 0.5;
        float posShare = saturate(0.5 * (subpixelOffset + 1.0));
        float negShare = 1.0 - posShare;
        float centerW = 1.0 - sideMix;
        float posW = sideMix * posShare;
        float negW = sideMix * negShare;
        // Quality/Balanced+: 2nd-order perpendicular taps refine the pattern
        // discrimination. Quality adds the counter-axis 2nd-order pair (L/Z
        // pattern); Ultra additionally uses the 4 diagonal taps for corner
        // rounding (a single 4-tap gather, no extra cost over the existing
        // Directional implementation).
        // The 2nd-order searches ride the subpixelWeight gate: their entire
        // contribution is scaled by it, so at Subpixel Accuracy 0 (or a zero
        // edge weight) the four to eight search fetches fold out of the dead
        // path and Subpixel Accuracy 0 stays exactly neutral at every tier.
        if (aaActive && quality >= 1 && subpixelWeight > 0.0
            && (smaaEdge > saturate(EFX_AA_EdgeResponseFloor) || debugMode == 6))
        {
            // 2nd-order taps along the dominant perpendicular axis: at +/-2
            // texels away, used for U-pattern detection (both 2nd-order taps
            // on the same side of the edge as the center confirm a U shape).
            float2 perpAxis = horizontal ? float2(0.0, px.y) : float2(px.x, 0.0);
            float3 sp = EFX_SampleColor(uv + perpAxis * 2.0).rgb;
            float3 sn = EFX_SampleColor(uv - perpAxis * 2.0).rgb;
            float spL = EFX_Luma(sp);
            float snL = EFX_Luma(sn);
            // Edge-continuation weight: a 2nd-order tap continues the edge
            // when its luma agrees with the center's perpendicular neighbor.
            float agreePos = 1.0 - saturate(abs(spL - perpPosL) / max(EFX_AA_Threshold, EFX_EPSILON));
            float agreeNeg = 1.0 - saturate(abs(snL - perpNegL) / max(EFX_AA_Threshold, EFX_EPSILON));
            posW += agreePos * subpixelWeight * 0.35;
            negW += agreeNeg * subpixelWeight * 0.35;
        }
        if (aaActive && quality >= 2 && subpixelWeight > 0.0
            && (smaaEdge > saturate(EFX_AA_EdgeResponseFloor) || debugMode == 6))
        {
            // Counter-axis 2nd-order taps: at +/-2 texels along the dominant
            // axis (E/W for a horizontal edge). These discriminate L/Z
            // patterns (an L pattern has a continuation on only one side; a Z
            // pattern has a continuation on both sides but offset).
            float2 domAxis = horizontal ? float2(px.x, 0.0) : float2(0.0, px.y);
            float3 domPos = EFX_SampleColor(uv + domAxis * 2.0).rgb;
            float3 domNeg = EFX_SampleColor(uv - domAxis * 2.0).rgb;
            float domPosL = EFX_Luma(domPos);
            float domNegL = EFX_Luma(domNeg);
            // Counter-axis continuation adjusts the perpendicular weights: an
            // L pattern biases the blend toward the side that continues, a Z
            // pattern balances both sides.
            float counterPos = saturate(1.0 - abs(domPosL - lC) / max(EFX_AA_Threshold, EFX_EPSILON));
            float counterNeg = saturate(1.0 - abs(domNegL - lC) / max(EFX_AA_Threshold, EFX_EPSILON));
            posW += counterPos * subpixelWeight * 0.20;
            negW += counterNeg * subpixelWeight * 0.20;
        }
        float3 smaaSum = src.rgb * centerW + perpPos * posW + perpNeg * negW;
        float wsum = centerW + posW + negW;
        // Ultra: corner rounding with a 4-tap diagonal gather (the same four
        // diagonal samples the Directional implementation uses, no extra cost
        // over that implementation). The diagonal gather is gated on edge
        // strength so flat regions stay untouched.
        // Subpixel Accuracy 0 scales the corner weight to exactly 0, so the
        // four diagonal fetches fold out there (the same gate the two
        // 2nd-order searches above apply). The Edge Response Floor term skips
        // the whole pattern ladder in the sub-floor band, where the resolve's
        // mix amount is provably zero (the diagnostic view keeps its fetches).
        if (aaActive && quality >= 3 && subpixelWeight > 0.0
            && (smaaEdge > saturate(EFX_AA_EdgeResponseFloor) || debugMode == 6))
        {
            float3 ne = EFX_SampleColor(uv + px * float2( 1.0, -1.0)).rgb;
            float3 nw = EFX_SampleColor(uv + px * float2(-1.0, -1.0)).rgb;
            float3 se = EFX_SampleColor(uv + px * float2( 1.0,  1.0)).rgb;
            float3 sw = EFX_SampleColor(uv + px * float2(-1.0,  1.0)).rgb;
            float3 diagonal = (ne + nw + se + sw) * 0.25;
            // Zero Subpixel Accuracy suppresses both the corner weight and
            // its four taps.
            float cornerWeight = saturate(min(horizontalGradient, verticalGradient) / max(EFX_AA_Threshold, EFX_EPSILON)) * 0.25 * subpixelWeight;
            smaaSum += diagonal * cornerWeight;
            wsum += cornerWeight;
        }
        average = smaaSum / max(wsum, EFX_EPSILON);
        edge = smaaEdge;
    }
    else if (EFX_AA_Implementation == 0 || EFX_AA_Implementation == 1)
    {
        // Luma/Color Edge AA resolve (the plain weighted spatial average).
        // Quality ladder: Balanced and Performance keep the shipped
        // 4-neighborhood resolve bit-identically; Quality widens it with the
        // four diagonal neighbors (the full 8-neighborhood mean, smoother
        // edge reconstruction on diagonal contours); Ultra adds a
        // second-order axial ring (the widest support, strongest staircase
        // suppression). The extra fetches sit behind the aaActive gate like
        // every other tier-conditional fetch, so the Strength-0 path stays
        // fetch-free at every tier.
        average = (n+s+e+w)*0.25;
        if (aaActive && quality >= 2)
        {
            float3 ne = EFX_SampleColor(uv + px * float2( 1.0, -1.0)).rgb;
            float3 nw = EFX_SampleColor(uv + px * float2(-1.0, -1.0)).rgb;
            float3 se = EFX_SampleColor(uv + px * float2( 1.0,  1.0)).rgb;
            float3 sw = EFX_SampleColor(uv + px * float2(-1.0,  1.0)).rgb;
            average = (n + s + e + w + ne + nw + se + sw) * 0.125;
            if (quality >= 3)
            {
                float3 n2 = EFX_SampleColor(uv - float2(0.0, px.y * 2.0)).rgb;
                float3 s2 = EFX_SampleColor(uv + float2(0.0, px.y * 2.0)).rgb;
                float3 e2 = EFX_SampleColor(uv + float2(px.x * 2.0, 0.0)).rgb;
                float3 w2 = EFX_SampleColor(uv - float2(px.x * 2.0, 0.0)).rgb;
                average = (n + s + e + w + ne + nw + se + sw) * 0.1 + (n2 + s2 + e2 + w2) * 0.05;
            }
        }
    }
    else
    {
        // Ignore hand-edited selector values outside the five valid
        // choices instead of silently aliasing them to another algorithm.
        average = src.rgb;
        edge = 0.0;
    }
    // The edge response floor (the normalized dead zone below which no AA
    // responds, independent of the Threshold's detection knee) is the Edge
    // Response Floor control; the ramp's denominator keeps the full-strength
    // point at edge 1.0 for every floor value.
    const float edgeFloor = saturate(EFX_AA_EdgeResponseFloor);
    float edgeGate = saturate((edge - edgeFloor) / max(1.0 - edgeFloor, 0.05));
    float mixAmount = edgeGate * EFX_AA_Strength * ((quality == 0) ? 0.65 : 1.0);
    // Opt-in resolve clamp (bit-identical at the default false): bounds the
    // implementation's average inside the axial 4-tap box before the mix.
    [flatten] if (EFX_AA_NeighborhoodClip)
        average = clamp(average, min(min(n, s), min(e, w)), max(max(n, s), max(e, w)));
    float3 rawRGB = lerp(src.rgb, average, mixAmount);
    float4 raw = float4(rawRGB,src.a);
    float region = EFX_Kernel_DepthGateD(regionDepth, depthState, 1.0);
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
        if (EFX_AA_OverrideDD || (debugMode >= 7 && debugMode <= 9))
            finalColor = EFX_Kernel_DebandDitherScoped(finalColor, uv, pos.xy, ddState, debugMode, 7, region);
    return EFX_DebugOutputCached(src, raw, finalColor, debugMode, edge.xxx, uv, EFX_FWActive,
                           depthState.layer, depthState.nearBound, depthState.farBound,
                           depthState.cull, depthState.usable, fw9);
}

technique EchelonFX_SpatialAA <
    enabled = false;
    ui_label = "EchelonFX | Spatial Anti-Aliasing";
    ui_tooltip =
        "****************************************************************\n"
        "*                                                              *\n"
        "*              EchelonFX | Spatial Anti-Aliasing               *\n"
        "*                                                              *\n"
        "****************************************************************\n"
        "\n"
        "Description:\n"
        "Reduces spatial edge aliasing using selectable neighborhood\n"
        "detection and resolve methods.\n"
        "\n"
        "Implementations:\n"
        "1. Luma Edge AA: Detects edges from luminance differences.\n"
        "\n"
        "2. Color Edge AA: Detects edges independently in the color\n"
        "   channels.\n"
        "\n"
        "3. Soft Spatial AA: Applies center-weighted neighborhood\n"
        "   averaging.\n"
        "\n"
        "4. Directional 8-Tap Resolve: Blends samples across the\n"
        "   dominant edge direction.\n"
        "\n"
        "5. SMAA-Style Edge Detect: Uses subpixel offsets and local\n"
        "   pattern analysis.\n"
        "\n"
        "Usage:\n"
        "This is a spatial anti-aliasing pass; it does not require\n"
        "temporal history or motion vectors.\n"
        "\n"
        "****************************************************************";
    // Enforce the category display order so the primary group leads, the
    // Debanding & Dithering group sits before Debug, and the spatial-only
    // effect carries no Motion Vectors group (ReShade sorts categories
    // alphabetically by default; this annotation overrides that order).
    ui_category_order = "Spatial Anti-Aliasing\0Debanding & Dithering\0Debug\0";
>
{
    pass SpatialAA { VertexShader = PostProcessVS; PixelShader = EFX_AA_Pixel; }
}
