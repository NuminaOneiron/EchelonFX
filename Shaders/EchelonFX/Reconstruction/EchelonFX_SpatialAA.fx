/*===============================================================================

 _____     _          _             _______  __
| ____|___| |__   ___| | ___  _ __ |  ___\ \/ /
|  _| / __| '_ \ / _ \ |/ _ \ | '_ \| |_   \  /
| |__| (__| | | |  __/ | (_) | | | |  _|  /  \
|_____\___|_| |_\___/|_|\___/|_| |_|_|   /_/\_\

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

Reduces spatial aliasing with single-pass edge detection and neighborhood
resolves.

===============================================================================*/

#include "../Core/EchelonFX_Kernel.fxh"
uniform int EFX_AA_Implementation < ui_category = "Spatial Anti-Aliasing"; ui_label = "Implementation"; ui_type = "combo"; ui_items = "Luma Edge AA\0Color Edge AA\0Soft Spatial AA\0Directional 8-Tap Resolve\0SMAA-Style Edge Detect\0"; ui_tooltip =
        "********************************************************\n"
        "*                                                      *\n"
        "*          EchelonFX | Spatial Anti-Aliasing           *\n"
        "*                                                      *\n"
        "********************************************************\n"
        "* Description:                                         *\n"
        "* Reduces spatial aliasing by detecting edges and      *\n"
        "* resolving them with neighboring pixels.              *\n"
        "*                                                      *\n"
        "* Implementations:                                     *\n"
        "* 1. Luma Edge AA: Detects edges from luminance        *\n"
        "*    differences.                                      *\n"
        "* 2. Color Edge AA: Detects edges from per-channel     *\n"
        "*    color differences.                                *\n"
        "* 3. Soft Spatial AA: Softens jagged edges with        *\n"
        "*    neighborhood averaging.                           *\n"
        "* 4. Directional 8-Tap Resolve: Uses directional edge  *\n"
        "*    analysis and an eight-tap resolve.                *\n"
        "* 5. SMAA-Style Edge Detect: Detects common edge       *\n"
        "*    patterns before spatial blending.                 *\n"
        "*                                                      *\n"
        "* Usage:                                               *\n"
        "* Uses spatial samples only; it does not require       *\n"
        "* temporal history or motion vectors.                  *\n"
        "*                                                      *\n"
        "********************************************************";  ui_category_closed = 1;> = 0;
uniform int EFX_AA_Quality < ui_category = "Spatial Anti-Aliasing"; ui_label = "Quality"; ui_type = "combo"; ui_items = "Performance\0Balanced\0Quality\0Ultra\0Global\0"; ui_tooltip =
        "Controls sampling quality for this effect. Higher tiers\n"
        "increase sample density or filter detail where supported,\n"
        "at higher GPU cost. Global follows Framework Quality."; > = 1;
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
uniform bool EFX_AA_DepthAware < ui_category = "Spatial Anti-Aliasing"; ui_label = "Depth-Aware Edge Gating"; ui_tooltip =
        "When valid depth is available, suppresses edge detection\n"
        "across depth discontinuities so foreground silhouettes do\n"
        "not smear into the background (5 depth fetches per\n"
        "edge-candidate pixel). Disable for UI or overlay-only\n"
        "frames where depth is unavailable or unrepresentative."; > = true;
// Per-effect runtime source uniforms (the suite-wide frame-sources contract:
// each effect declares its own hidden source uniforms - ReShade merges nothing;
// bufready_depth is silently dropped on ReShade 5.0+, so EFX_AA_DepthAvailable is
// only the 4.x framework-off fallback - the live depth-presence verdict comes
// from the framework control texture).
uniform int   EFX_AA_FrameCount < source = "framecount"; hidden = true; >;
uniform bool  EFX_AA_DepthAvailable < source = "bufready_depth"; hidden = true; >;
// Debanding & Dithering group (Override toggle first; inherits the framework globals while OFF).
uniform bool EFX_AA_OverrideDD < ui_category = "Debanding & Dithering"; ui_category_toggle = 1; ui_label = "Override Debanding & Dithering"; ui_tooltip =
        "When enabled, this effect uses its local debanding and\n"
        "dithering settings within its active region. Otherwise, it\n"
        "follows the Framework settings.";  ui_category_closed = 1;> = false;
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
    float dH = abs(lW - lE);
    float dV = abs(lN - lS);
    // The local range covers all FIVE cross taps (center + 4 neighbors): the

    // making vertical-edge detection respond stronger than horizontal-edge
    // detection at the same contrast (an axis-asymmetric gate).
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
    if (horizontal)
    {
        // Edge runs horizontally -> subpixel offset on the vertical axis.
        float nW = max(lC - lN, 0.0);
        float sW = max(lC - lS, 0.0);
        float wsum = nW + sW;
        if (wsum < EFX_EPSILON) return 0.0;
        return (sW - nW) / wsum;
    }
    else
    {
        // Edge runs vertically -> subpixel offset on the horizontal axis.
        float eW = max(lC - lE, 0.0);
        float wW = max(lC - lW, 0.0);
        float wsum = eW + wW;
        if (wsum < EFX_EPSILON) return 0.0;
        // Same sign convention as the horizontal branch above: positive
        // offset places the subpixel weight on perpPos (east here, south
        // there) - the neighbor the center is brighter than, i.e. across the

        // vertical edge's whole subpixel weight landed on the same-luma side
        // instead of across it (inert-to-counterproductive on vertical steps
        // while the horizontal branch worked).
        return (eW - wW) / wsum;
    }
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
    const int debugMode = EFX_Kernel_Debug(EFX_AA_Debug, EFX_FWActive, (int)EFX_FW2.a);
    // Debanding & Dithering resolution through the shared kernel contract
    // Pooled Debanding & Dithering control-texel fetches: texels 4/5 are
    // consumed only while Override DD is enabled or a shared DD diagnostic
    // view is selected, so their fetches fold into that condition
    // (bit-identical: the state the skipped fetches would resolve is never
    // consumed - the composite path applies no local DD while the override
    // is off).
    const bool ddNeeded = EFX_AA_OverrideDD || (debugMode >= 7 && debugMode <= 9);
    float4 EFX_FW4 = ddNeeded ? EFX_Kernel_Texel(4) : float4(0.0, 0.0, 0.0, 0.0);
    float4 EFX_FW5 = ddNeeded ? EFX_Kernel_Texel(5) : float4(0.0, 0.0, 0.0, 0.0);
    const EFX_DebandDitherState ddState = EFX_Kernel_DebandDitherState(EFX_AA_OverrideDD, EFX_AA_DebandMode, EFX_AA_DebandStrength, EFX_AA_DebandThreshold, EFX_AA_DebandSampling, EFX_AA_DitherMode, EFX_AA_DitherStrength, EFX_AA_OutputBitDepth, EFX_FWActive, EFX_FW4, EFX_FW5, (int)EFX_FW2.z);
    // Depth-aware edge gating: the SMAA-style and directional implementations
    // optionally consult the shared depth-presence verdict to suppress edge
    // detection across depth discontinuities. The depth-edge verdict shares
    // the framework depth-usable predicate (ReShade 5.0+ drops bufready_depth;
    // the unified EFX_Kernel_DepthUsable verdict is authoritative).
    const bool depthEdgeUsable = EFX_AA_DepthAware && depthState.usable;
    // Uniform-coherent Strength-0 fold (the Detail-family early-bypass
    // policy): with Strength 0 the mix is provably zero (edge * 0), so the
    // four neighbor color fetches fold out entirely — except under the
    // effect diagnostic view 6, whose edge readout is strength-independent
    // and stays live (the aaActive predicate carries the same
    // Strength-or-diagnostic shape the Detail effects document).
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
        // Measure per-channel neighborhood range only for Color Edge AA. The old
        // expression omitted west and east-blue, so some chromatic edges were missed.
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
    // The center depth: fetched once and shared between the depth-aware edge

    // same texel twice per pixel - once here, once inside
    // EFX_Kernel_DepthGate's uv form - on every gated configuration). The
    // pre-sampled EFX_Kernel_DepthGateD consumes this sample instead
    // (bit-identical: identical clamp and linearization).
    float regionDepth = 0.0;
    const bool gateNeedsDepth = depthState.usable && (depthState.baseline > 0.0 || depthState.layer > 0);
    // The five-tap depth-edge fetch runs only where the edge can survive the
    // composite gate: edgeGate = saturate((edge - 0.35) / 0.65) is exactly 0
    // for an edge at or below the Edge Response Floor whether or not the depth factor scales it
    // (a factor <= 1 can only lower it), so flat pixels (>80% of a typical
    // frame) skip the five depth reads with identical output. The edge
    // diagnostic view keeps the suppressed readout alive.
    if (depthEdgeUsable && aaActive && (edge > saturate(EFX_AA_EdgeResponseFloor) || debugMode == 6))
    {
        regionDepth = EFX_SampleDepth(uv);
        float dN = EFX_SampleDepth(uv + float2(0,-px.y));
        float dS = EFX_SampleDepth(uv + float2(0, px.y));
        float dE = EFX_SampleDepth(uv + float2( px.x,0));
        float dW = EFX_SampleDepth(uv + float2(-px.x,0));
        // Relative depth span: scale-invariant across the depth range, so the
        // same gate works at near and far depths. A span above the cull
        // tolerance (~2% of the local depth) marks a silhouette discontinuity.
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
    // mean is no longer computed as a dead value on the Soft/Directional/
    // SMAA paths (a uniform-coherent selector: exactly one arm runs).
    float3 average;
    if (EFX_AA_Implementation == 2)
    {
        // Soft Spatial AA: the center-weighted 6-term mean. The Quality
        // ladder mirrors the Luma/Color resolve above (Quality adds the four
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
        // Dominant-gradient orientation verdict (the SMAA 1x lineage's rule):
        // E-W luma variation dominant means the edge runs VERTICALLY (it
        // separates left from right); N-S variation dominant means the edge
        // runs HORIZONTALLY. The boolean carries the EDGE orientation (the
        // same semantics EFX_AA_SmaaSubpixelOffset's 'horizontal' parameter
        // documents), so a horizontal edge blends across N/S and a vertical
        // edge across E/W - the perpendicular of the edge, never along it.

        // "which gradient dominates" instead of "which way the edge runs" and
        // blended ALONG straight edges (near-identical neighbors on both
        // sides), leaving dominant-gradient edges effectively un-anti-aliased
        // - the inverted-axis defect; the tie now resolves to the vertical
        // verdict, matching the Directional implementation's tie behavior.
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
        float centerW = 1.0 - subpixelWeight * 0.5;
        float posW = max(0.0, subpixelOffset) * subpixelWeight;
        float negW = max(0.0, -subpixelOffset) * subpixelWeight;
        // Quality/Balanced+: 2nd-order perpendicular taps refine the pattern
        // discrimination. Quality adds the counter-axis 2nd-order pair (L/Z
        // pattern); Ultra additionally uses the 4 diagonal taps for corner
        // rounding (a single 4-tap gather, no extra cost over the existing
        // Directional implementation).
        // The 2nd-order searches ride the subpixelWeight gate: their entire
        // contribution is scaled by it, so at Subpixel Accuracy 0 (or a zero
        // edge weight) the four to eight search fetches fold out of the dead
        // path and Subpixel Accuracy 0 stays exactly neutral at every tier.
        if (aaActive && quality >= 1 && subpixelWeight > 0.0)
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
        if (aaActive && quality >= 2 && subpixelWeight > 0.0)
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
        // 2nd-order searches above apply).
        if (aaActive && quality >= 3 && subpixelWeight > 0.0)
        {
            float3 ne = EFX_SampleColor(uv + px * float2( 1.0, -1.0)).rgb;
            float3 nw = EFX_SampleColor(uv + px * float2(-1.0, -1.0)).rgb;
            float3 se = EFX_SampleColor(uv + px * float2( 1.0,  1.0)).rgb;
            float3 sw = EFX_SampleColor(uv + px * float2(-1.0,  1.0)).rgb;
            float3 diagonal = (ne + nw + se + sw) * 0.25;
            // The corner gather scales with subpixelWeight like every other
            // SMAA-Style contribution, so Subpixel Accuracy 0 is exactly

            // through the corner weight even with subpixel accuracy off -
            // the documented residual is eliminated, not documented).
            float cornerWeight = saturate(min(horizontalGradient, verticalGradient) / max(EFX_AA_Threshold, EFX_EPSILON)) * 0.25 * subpixelWeight;
            smaaSum += diagonal * cornerWeight;
            wsum += cornerWeight;
        }
        average = smaaSum / max(wsum, EFX_EPSILON);
        edge = smaaEdge;
    }
    else if (EFX_AA_Implementation == 0)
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
        // Out-of-contract selector guard (the Detail family's documented
        // policy): a hand-edited preset value outside the five-item combo
        // renders the untouched source instead of silently aliasing to the
        // Luma Edge resolve - never reachable through the ReShade UI
        // (ReShade clamps combo selections), so no in-contract preset is
        // affected.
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
    float3 rawRGB = lerp(src.rgb, average, mixAmount);
    float4 raw = float4(rawRGB,src.a);
    float region = EFX_Kernel_DepthGateD(regionDepth, depthState, 1.0);
    float4 finalColor = EFX_CompositeMasked(src, raw, blendMode, opacity, region, 0.0.xxx);
    // Shared Debanding & Dithering stage: the effect-specific diagnostic 6
    // bypasses it (its content never reaches the composite - EFX_DebugOutput
    // renders the diagnostic slot there), the documented exemption policy the
    // depth-of-field and bloom composites use.
    // Override Debanding & Dithering ON: the LOCAL systems apply across this
    // effect's entire output (the active region of a structural restoration
    // pass is the whole frame). Override OFF: the framework's own full-screen
    // DebandDither pass already applied the shared global systems across the
    // entire frame exactly once (before any EchelonFX effect runs), so
    // re-applying them here would deband and dither the frame a second time;
    // the composite passes through untouched and only the shared diagnostic
    // views remain available as on-demand previews.
    if (debugMode != 6)
        if (EFX_AA_OverrideDD || (debugMode >= 7 && debugMode <= 9))
            finalColor = EFX_Kernel_DebandDitherScoped(finalColor, uv, pos.xy, ddState, debugMode, 7, region);
    return EFX_DebugOutput(src, raw, finalColor, debugMode, edge.xxx, uv, EFX_FWActive,
                           depthState.layer, depthState.nearBound, depthState.farBound,
                           depthState.cull, depthState.usable);
}

technique EchelonFX_SpatialAA <
    enabled = false;
    ui_label = "EchelonFX | Spatial Anti-Aliasing";
    ui_tooltip =
        "********************************************************\n"
        "*                                                      *\n"
        "*          EchelonFX | Spatial Anti-Aliasing           *\n"
        "*                                                      *\n"
        "********************************************************\n"
        "* Description:                                         *\n"
        "* Reduces spatial aliasing by detecting edges and      *\n"
        "* resolving them with neighboring pixels.              *\n"
        "*                                                      *\n"
        "* Implementations:                                     *\n"
        "* 1. Luma Edge AA: Detects edges from luminance        *\n"
        "*    differences.                                      *\n"
        "* 2. Color Edge AA: Detects edges from per-channel     *\n"
        "*    color differences.                                *\n"
        "* 3. Soft Spatial AA: Softens jagged edges with        *\n"
        "*    neighborhood averaging.                           *\n"
        "* 4. Directional 8-Tap Resolve: Uses directional edge  *\n"
        "*    analysis and an eight-tap resolve.                *\n"
        "* 5. SMAA-Style Edge Detect: Detects common edge       *\n"
        "*    patterns before spatial blending.                 *\n"
        "*                                                      *\n"
        "* Usage:                                               *\n"
        "* Uses spatial samples only; it does not require       *\n"
        "* temporal history or motion vectors.                  *\n"
        "*                                                      *\n"
        "********************************************************";
    // Enforce the category display order so the primary group leads, the
    // Debanding & Dithering group sits before Debug, and the spatial-only
    // effect carries no Motion Vectors group (ReShade sorts categories
    // alphabetically by default; this annotation overrides that order).
    ui_category_order = "Spatial Anti-Aliasing\0Debanding & Dithering\0Debug\0";
>
{
    pass SpatialAA { VertexShader = PostProcessVS; PixelShader = EFX_AA_Pixel; }
}
