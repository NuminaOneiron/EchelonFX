/*=============================================================================

 _____     _          _             _______  __
| ____|___| |__   ___| | ___  _ __ |  ___\ \/ /
|  _| / __| '_ \ / _ \ |/ _ \| '_ \| |_   \  /
| |__| (__| | | |  __/ | (_) | | | |  _|  /  \
|_____\___|_| |_|\___|_|\___/|_| |_|_|   /_/\_\

This file is open-source and provided to the community "as is" without any express or implied warranties. It may be used and copied freely and without restriction.

===============================================================================

EchelonFX | Common

Intentionally small, stateless helpers included by every EchelonFX effect:
scalar and vector utilities, luma and chroma conversions, the shared
depth-band mask, the masked composite stage and the shared blend-mode and
debug-view catalogs. ReShade FX exposes no general-purpose shader-side
dynamic GPU allocator, so every texture the suite declares is static and
its peak footprint is budgeted offline.

=============================================================================*/
#pragma once
#include "ReShade.fxh"
#include "ReShadeUI.fxh"
#include "EchelonFX_Platform.fxh"

// Per-effect runtime source uniforms and the Depth Buffer override block are
// declared literally in every effect file (the validator's source contract is
// textual, and the literal declarations double as living documentation of the
// per-effect contract at each declaration site). The former collapsing macros
// were retired once every consumer inlined them.

static const float EFX_EPSILON = 1.0e-5;

// BT.709 Rec.709/Rec.2020 luma weights - the display-referred luminance
// estimate every effect-side reading uses. Deliberately distinct from
// EFX_Blend_Lum below: the W3C Compositing and Blending specification defines
// its non-separable modes over ITU-R BT.601 weights (0.3/0.59/0.11), so the
// blending helper keeps its own coefficients instead of sharing this one -
// the two functions implement different specs, not the same one twice.
float EFX_Luma(float3 c)
{
    return dot(c, float3(0.2126, 0.7152, 0.0722));
}

// The EFX_EPSILON floor is calibrated for unit-scale color/weight inputs: on
// geometry vectors in the suite's normalized-depth scale (magnitudes can sit
// below 1e-6) the floor silently collapses the vector toward zero. Normal
// reconstruction from depth positions must normalize against its own length
// instead - see EFX_RT_NormalFromPositions (EchelonFX_RayTracing.fxh), which
// documents the exact regression this trap caused.
float3 EFX_SafeNormalize(float3 v)
{
    return v * rsqrt(max(dot(v, v), EFX_EPSILON));
}

// Clamp screen-space samples to texel centers. Neighbor kernels otherwise risk
// sampler-dependent edge behavior when UV offsets leave the render target.
float2 EFX_ClampUV(float2 uv)
{
    float2 halfTexel = ReShade::PixelSize * 0.5;
    return clamp(uv, halfTexel, 1.0 - halfTexel);
}

// Explicit LOD-0 color sampling. The back buffer is a single-mip COLOR plane,
// so derivative-based mip selection always resolves to level 0 and this is
// bit-identical to tex2D. The helper must stay free of implicit-derivative
// sampling: fxc (ReShade's runtime D3D compiler) rejects gradient instructions
// inside varying-iteration loops (X3570) and fails the whole effect with X3511
// when its unroller cannot prove termination, which happens for every adaptive
// step/sample count this framework uses. tex2Dlod keeps those loops dynamic.
// The same X3511 class constrains loop shape: ReShade lowers 'for' to 'while'
// and moves the increment into the loop body, so a 'continue' whose guard
// depends on runtime values reassigns the induction variable on a second path
// and fxc's unroller cannot prove termination. [unroll] loops therefore use
// positive if-guards ('if (i < count) { ... }') instead of dynamic continues;
// the source-contract validator enforces this rule suite-wide.
float4 EFX_SampleColor(float2 uv)
{
    return tex2Dlod(ReShade::BackBuffer, float4(EFX_ClampUV(uv), 0.0, 0.0));
}

// Use ReShade's documented depth linearization (including the user's configured
// reversed/upside-down/logarithmic depth options) through one clamped helper.
// The result is ReShade-normalized linearized depth in [0,1]: 0 = near plane,
// 1 = far plane, for normal and reversed game depth buffers alike.
float EFX_SampleDepth(float2 uv)
{
    return ReShade::GetLinearizedDepth(EFX_ClampUV(uv));
}

// ---------------------------------------------------------------------------
// Shared bright-pass curve + kernel tap machinery. Folded here from the
// former EchelonFX_BloomDiffusion.fx on the Bloom/Diffusion file split, fully
// parameterized so the bloom bright pass (EchelonFX_Bloom.fx) binds exactly
// one expansion + knee curve, and the bloom chain's taps share one
// edge-aware kernel (the diffusion gathers bind the kernel through their own
// wrappers; the diffusion SOURCE is the plain scene frame and no longer
// consumes the bright-pass curve). Effect-specific controls stay in
// the effect files (each binds its own uniform values through thin wrappers);
// only the mathematical core is shared.
// ---------------------------------------------------------------------------

// One weighted tap of any chain kernel: bell-agnostic base weight x firefly
// suppression (the firefly-averse 1/(1 + s x luma) form) x edge-aware rejection (color
// distance always; depth discontinuities while the caller's depth-edge
// handling is active). edgeProtection is the caller's own Edge Protection
// control value (each effect binds its own).
void EFX_KernelTap(sampler2D src, float2 uv, float2 offset, float baseWeight, float firefly,
                   float edgeProtection, bool depthEdge, float centerDepth, float3 centerColor,
                   inout float3 accum, inout float weightSum)
{
    float3 c = tex2Dlod(src, float4(EFX_ClampUV(uv + offset), 0.0, 0.0)).rgb;
    float w = baseWeight * rcp(1.0 + firefly * max(EFX_Luma(c), 0.0));
    float3 delta = c - centerColor;
    w *= rcp(1.0 + edgeProtection * 16.0 * dot(delta, delta));
    if (depthEdge)
    {
        float tapDepth = EFX_SampleDepth(uv + offset);
        // saturate(edgeProtection): the control's sliders are [0,1], but a
        // hand-edited preset above 1.0 drove the factor negative (an
        // edge-WEIGHTING inversion).
        w *= 1.0 - saturate(edgeProtection) * saturate(abs(tapDepth - centerDepth) * 12.0);
    }
    accum += c * w;
    weightSum += w;
}

// Multi-ring gather (the diffusion, halation and third-scale reconstruction
// kernel): 4 axial taps, then diagonal, wide-axial and wide-diagonal rings
// with the quality ladder. Falloff reshapes the ring weights (pow < 1
// fattens the tails, > 1 tightens the core). edgeProtection is the caller's
// own Edge Protection control value (each effect binds its own).
float3 EFX_RingGather(sampler2D src, float2 uv, float2 stepPx, int quality, float falloff,
                      float edgeProtection, bool depthEdge, float centerDepth, float3 centerColor)
{
    float3 accum = centerColor;
    float weightSum = 1.0;
    float w1 = pow(0.5, falloff);
    float w2 = pow(0.25, falloff);
    float w3 = pow(0.15, falloff);
    float2 s1 = stepPx;
    float2 s2 = stepPx * 2.0;
    float2 s3 = stepPx * 2.8;
    EFX_KernelTap(src, uv, float2( s1.x,  0.0), w1, 0.0, edgeProtection, depthEdge, centerDepth, centerColor, accum, weightSum);
    EFX_KernelTap(src, uv, float2(-s1.x,  0.0), w1, 0.0, edgeProtection, depthEdge, centerDepth, centerColor, accum, weightSum);
    EFX_KernelTap(src, uv, float2( 0.0,  s1.y), w1, 0.0, edgeProtection, depthEdge, centerDepth, centerColor, accum, weightSum);
    EFX_KernelTap(src, uv, float2( 0.0, -s1.y), w1, 0.0, edgeProtection, depthEdge, centerDepth, centerColor, accum, weightSum);
    if (quality >= 1)
    {
        EFX_KernelTap(src, uv, float2( s1.x,  s1.y), w1, 0.0, edgeProtection, depthEdge, centerDepth, centerColor, accum, weightSum);
        EFX_KernelTap(src, uv, float2(-s1.x,  s1.y), w1, 0.0, edgeProtection, depthEdge, centerDepth, centerColor, accum, weightSum);
        EFX_KernelTap(src, uv, float2( s1.x, -s1.y), w1, 0.0, edgeProtection, depthEdge, centerDepth, centerColor, accum, weightSum);
        EFX_KernelTap(src, uv, float2(-s1.x, -s1.y), w1, 0.0, edgeProtection, depthEdge, centerDepth, centerColor, accum, weightSum);
    }
    if (quality >= 2)
    {
        EFX_KernelTap(src, uv, float2( s2.x,  0.0), w2, 0.0, edgeProtection, depthEdge, centerDepth, centerColor, accum, weightSum);
        EFX_KernelTap(src, uv, float2(-s2.x,  0.0), w2, 0.0, edgeProtection, depthEdge, centerDepth, centerColor, accum, weightSum);
        EFX_KernelTap(src, uv, float2( 0.0,  s2.y), w2, 0.0, edgeProtection, depthEdge, centerDepth, centerColor, accum, weightSum);
        EFX_KernelTap(src, uv, float2( 0.0, -s2.y), w2, 0.0, edgeProtection, depthEdge, centerDepth, centerColor, accum, weightSum);
    }
    if (quality >= 3)
    {
        EFX_KernelTap(src, uv, float2( s3.x,  s3.y), w3, 0.0, edgeProtection, depthEdge, centerDepth, centerColor, accum, weightSum);
        EFX_KernelTap(src, uv, float2(-s3.x,  s3.y), w3, 0.0, edgeProtection, depthEdge, centerDepth, centerColor, accum, weightSum);
        EFX_KernelTap(src, uv, float2( s3.x, -s3.y), w3, 0.0, edgeProtection, depthEdge, centerDepth, centerColor, accum, weightSum);
        EFX_KernelTap(src, uv, float2(-s3.x, -s3.y), w3, 0.0, edgeProtection, depthEdge, centerDepth, centerColor, accum, weightSum);
    }
    return accum / max(weightSum, EFX_EPSILON);
}

// Shared bright-pass curve: inverse-Reinhard expansion into real highlight
// headroom (ceiling = the caller's expansion ceiling: the Bloom effect's
// Highlight Expansion Ceiling dial), then the Kino-style quadratic soft knee
// (knee width = knee x threshold). The threshold-free mapping (contribution 1
// while the threshold is 0) is owned here: it covers the documented Orton
// Glow convention bit-identically (at threshold 0 the shipped knee math
// evaluated to contribution 1 for every pixel with nonzero output). The
// highlight saturation and tint stay effect-local (each effect shapes its own
// highlight layer).
float3 EFX_BrightPass(float3 c, float threshold, float knee, float ceiling)
{
    float luma = EFX_Luma(c);
    float expand = (luma > 1.0e-4) ? min(luma / max(1.0 - min(luma, 0.995), 0.05), ceiling) / luma : 0.0;
    float3 expanded = c * expand;
    float contribution = 1.0;
    if (threshold > 0.0)
    {
        // Soft knee (quadratic below-threshold ramp over the knee width).
        // The knee width is capped at the threshold: a wider knee made the
        // quadratic non-zero at black (soft(0) = (kneeW - threshold)^2 /
        // (4 kneeW), e.g. a 0.037 bloom floor at threshold 0.3 / knee 2), a
        // hazy lift over every dark pixel. knee <= 1 is unchanged.
        float kneeW = clamp(threshold * knee, 1.0e-5, threshold);
        float br = max(expanded.r, max(expanded.g, expanded.b));
        float ramp = clamp(br - (threshold - kneeW), 0.0, kneeW * 2.0);
        float soft = 0.25 / kneeW * ramp * ramp;
        contribution = max(soft, br - threshold) / max(br, 1.0e-5);
    }
    return expanded * contribution;
}

// Shared highlight/shadow tone gate (the photo-editor BlendIf dark/light
// keying model): fades an effect's contribution out over a soft knee toward
// clipped highlights and crushed shadows. Both extremes disable their gate
// EXACTLY (highlightThreshold 1.0 lifts the highlight gate, shadowThreshold
// 0.0 lifts the shadow gate) instead of leaving a sub-quantization ramp that
// would suppress the effect at pure black - the exact-disable contract the
// Local Contrast effect regression-pins. The knee width is up to 0.2,
// clamped to the remaining bright/dark range so the smoothstep edges can
// never reverse or collide (degenerate thresholds are normalized the same
// way the shared depth band mask normalizes its bounds). Consumers bind
// their own threshold uniforms through this shared core (Local Contrast's
// pair Sharpening's opt-in one opt-in pair).
float EFX_ToneGate(float luma, float highlightThreshold, float shadowThreshold)
{
    float hiGate = (highlightThreshold >= 1.0)
        ? 1.0
        : 1.0 - smoothstep(highlightThreshold, min(highlightThreshold + 0.2, 1.0), luma);
    float loGate = (shadowThreshold <= 0.0)
        ? 1.0
        : smoothstep(max(shadowThreshold - 0.2, 0.0), max(shadowThreshold, 0.001), luma);
    return min(hiGate, loGate);
}

// ---------------------------------------------------------------------------
// Quality-scaled, Detail-biased ring analysis neighborhood shared by the
// detail effects (EchelonFX_LocalContrast.fx, EchelonFX_Sharpening.fx).
// Ring 1 axial taps are always fetched; the diagonal ring joins at Balanced
// (quality >= 1), a second dilated ring at Quality (>= 2) and a third at
// Ultra (>= 3). The Detail control shifts analysis weight between the
// tightest ring and the dilated rings; at Performance only the axial ring
// exists and the control is neutral. Sums accumulate ONLY the fetched taps so
// every quality level is correctly normalized. All fetched colors are
// returned so callers reuse them without re-sampling the same taps (the luma
// outputs are derived from them in-register). diagNE..diagSW are zero when
// the diagonal ring was skipped (quality 0); so are their diagLuma entries.
// In addition to the weight-mixed total `average`, the per-band means are
// returned so multi-band implementations can split frequencies without
// re-fetching: ring1Average is the normalized axial(+diagonal) mean and
// dilatedAverage the normalized ring-2/3 mean (equal to ring1Average below
// Quality, where no dilated ring exists).
// ---------------------------------------------------------------------------
void EFX_RingNeighborhood(float2 uv, float2 px, int quality, float detail,
                          out float3 average, out float3 axialSum,
                          out float4 axialLuma, out float4 diagLuma,
                          out float3 axialN, out float3 axialS, out float3 axialE, out float3 axialW,
                          out float3 diagNE, out float3 diagNW, out float3 diagSE, out float3 diagSW,
                          out float lumaMin, out float lumaMax,
                          out float3 ring1Average, out float3 dilatedAverage)
{
    // The Detail bias is saturated to the documented [0,1] slider domain so a
    // hand-edited out-of-range preset (ReShade clamps UI selections, not
    // preset files) can neither invert the dilated-ring weights to negative
    // values nor drive the diagonal weight to zero; every in-contract value
    // resolves identically.
    detail = saturate(detail);
    float wAxial = lerp(0.0625, 0.1875, detail);       // per axial tap
    float wDiag = (1.0 - 4.0 * wAxial) * 0.25;         // per diagonal tap
    float wRing2 = lerp(0.09, 0.0, detail);            // per second-ring tap
    float wRing3 = lerp(0.06, 0.0, detail);            // per third-ring tap

    axialN = EFX_SampleColor(uv + float2(0.0, -px.y)).rgb;
    axialS = EFX_SampleColor(uv + float2(0.0,  px.y)).rgb;
    axialE = EFX_SampleColor(uv + float2( px.x, 0.0)).rgb;
    axialW = EFX_SampleColor(uv + float2(-px.x, 0.0)).rgb;
    axialSum = axialN + axialS + axialE + axialW;
    axialLuma = float4(EFX_Luma(axialN), EFX_Luma(axialS), EFX_Luma(axialE), EFX_Luma(axialW));

    float3 sum = axialSum * wAxial;
    float weightSum = 4.0 * wAxial;
    float3 ring1Sum = axialSum * wAxial;   // per-band means (see header note)
    float ring1Weight = 4.0 * wAxial;
    lumaMin = min(min(axialLuma.x, axialLuma.y), min(axialLuma.z, axialLuma.w));
    lumaMax = max(max(axialLuma.x, axialLuma.y), max(axialLuma.z, axialLuma.w));
    diagLuma = 0.0.xxxx;
    diagNE = 0.0.xxx;
    diagNW = 0.0.xxx;
    diagSE = 0.0.xxx;
    diagSW = 0.0.xxx;

    if (quality != 0)
    {
        diagNE = EFX_SampleColor(uv + px * float2( 1, -1)).rgb;
        diagNW = EFX_SampleColor(uv + px * float2(-1, -1)).rgb;
        diagSE = EFX_SampleColor(uv + px * float2( 1,  1)).rgb;
        diagSW = EFX_SampleColor(uv + px * float2(-1,  1)).rgb;
        sum += (diagNE + diagNW + diagSE + diagSW) * wDiag;
        weightSum += 4.0 * wDiag;
        ring1Sum += (diagNE + diagNW + diagSE + diagSW) * wDiag;
        ring1Weight += 4.0 * wDiag;
        diagLuma = float4(EFX_Luma(diagNE), EFX_Luma(diagNW), EFX_Luma(diagSE), EFX_Luma(diagSW));
        lumaMin = min(lumaMin, min(min(diagLuma.x, diagLuma.y), min(diagLuma.z, diagLuma.w)));
        lumaMax = max(lumaMax, max(max(diagLuma.x, diagLuma.y), max(diagLuma.z, diagLuma.w)));
    }
    float3 dilatedSum = 0.0.xxx;
    float dilatedWeight = 0.0;
    // Zero-weight fetch skip: at Detail 1.0 both dilated weights are exactly
    // +0.0 (lerp endpoints subtract exactly in IEEE-754), so the fetched taps
    // contributed exactly zero to every accumulator and their fetch is dead.
    // The guards are uniform-coherent and bit-identical for every finite
    // back-buffer texel (in-contract Detail < 1.0 keeps both weights positive
    // and the rings always join).
    if (quality >= 2 && wRing2 > 0.0)
    {
        float3 r2 = EFX_SampleColor(uv + float2(0.0, -2.0 * px.y)).rgb
                  + EFX_SampleColor(uv + float2(0.0,  2.0 * px.y)).rgb
                  + EFX_SampleColor(uv + float2( 2.0 * px.x, 0.0)).rgb
                  + EFX_SampleColor(uv + float2(-2.0 * px.x, 0.0)).rgb
                  + EFX_SampleColor(uv + px * float2( 2, -2)).rgb
                  + EFX_SampleColor(uv + px * float2(-2, -2)).rgb
                  + EFX_SampleColor(uv + px * float2( 2,  2)).rgb
                  + EFX_SampleColor(uv + px * float2(-2,  2)).rgb;
        sum += r2 * wRing2;
        weightSum += 8.0 * wRing2;
        dilatedSum += r2 * wRing2;
        dilatedWeight += 8.0 * wRing2;
    }
    if (quality >= 3 && wRing3 > 0.0)
    {
        float3 r3 = EFX_SampleColor(uv + float2(0.0, -3.0 * px.y)).rgb
                  + EFX_SampleColor(uv + float2(0.0,  3.0 * px.y)).rgb
                  + EFX_SampleColor(uv + float2( 3.0 * px.x, 0.0)).rgb
                  + EFX_SampleColor(uv + float2(-3.0 * px.x, 0.0)).rgb
                  + EFX_SampleColor(uv + px * float2( 3, -3)).rgb
                  + EFX_SampleColor(uv + px * float2(-3, -3)).rgb
                  + EFX_SampleColor(uv + px * float2( 3,  3)).rgb
                  + EFX_SampleColor(uv + px * float2(-3,  3)).rgb;
        sum += r3 * wRing3;
        weightSum += 8.0 * wRing3;
        dilatedSum += r3 * wRing3;
        dilatedWeight += 8.0 * wRing3;
    }
    average = sum / max(weightSum, EFX_EPSILON);
    ring1Average = ring1Sum / max(ring1Weight, EFX_EPSILON);
    // Below Quality no dilated ring exists; report the ring-1 mean so callers
    // can treat the coarse band as empty (dilated == fine) without branching.
    dilatedAverage = (dilatedWeight > EFX_EPSILON) ? dilatedSum / dilatedWeight : ring1Average;
}

// Shared frame/epoch tagging for effects that keep persistent cross-frame state
// in float channels (Temporal Stabilization history, HDR auto-exposure history).
// Tags are 1..2047: nonzero integral values exactly representable in binary16, so
// a cleared/uninitialized all-zero texture always fails the validity check
// instead of reading as "current", and no tag ever loses precision. The epoch
// term disambiguates low-tag wraps so history left behind while an effect was
// disabled never appears current again.
// Unsigned divide/modulo: frame counts are non-negative by definition, so the
// results are bit-identical to the signed form on that domain, and fxc does not
// emit its signed-integer divide/modulo runtime diagnostic (X3556) for the
// unsigned form.
static const int EFX_FRAME_TAG_PERIOD = 2047;
int EFX_PreviousFrameIndex(int frameCount) { return max(frameCount - 1, 0); }
float EFX_FrameTag(int frameCount)
{
    return (float)((uint)frameCount % (uint)EFX_FRAME_TAG_PERIOD) + 1.0;
}
float EFX_FrameEpoch(int frameCount)
{
    return (float)(((uint)frameCount / (uint)EFX_FRAME_TAG_PERIOD) % (uint)EFX_FRAME_TAG_PERIOD) + 1.0;
}

// Artistic blend functions operate per channel. Mode 0 ("Normal") keeps each
// effect's own regional composition and is handled by the compositor, because
// some effects produce a complete modified image rather than a layer.
//
// Mode indices are a stored-preset contract: values 0-9 are frozen history and
// must never be renumbered; new modes append (10-22).
//  0 Normal (effect's own regional composition, see EFX_CompositeMasked)
//  1 Add                2 Screen              3 Multiply
//  4 Overlay            5 Soft Light          6 Hard Light
//  7 Difference         8 Lighten             9 Darken
// 10 Color Dodge       11 Color Burn         12 Exclusion
// 13 Hue               14 Saturation         15 Color
// 16 Luminosity        17 Linear Burn        18 Linear Dodge
// 19 Vivid Light       20 Linear Light       21 Pin Light
// 22 Hard Mix
//
// The separable modes (10-12, 17-22) follow the classic Photoshop equations
// with both operands saturated to [0,1], except Linear Dodge (18), which is
// deliberately unclamped like Add so additive stacks on extended-range
// intermediates keep their headroom. The four non-separable modes
// (13-16: Hue, Saturation, Color, Luminosity) follow the W3C Compositing and
// Blending Level 1 specification through the SetLum/SetSat helpers below.
float EFX_Blend_Lum(float3 c)
{
    return dot(c, float3(0.3, 0.59, 0.11));
}

float EFX_Blend_Sat(float3 c)
{
    return max(c.r, max(c.g, c.b)) - min(c.r, min(c.g, c.b));
}

// W3C ClipColor: shift luminance into gamut by scaling the chroma toward the
// violated boundary. The epsilon guards the degenerate achromatic case where
// the luminance equals the violated boundary and the chroma term vanishes.
float3 EFX_Blend_ClipColor(float3 c)
{
    float l = EFX_Blend_Lum(c);
    float n = min(c.r, min(c.g, c.b));
    float x = max(c.r, max(c.g, c.b));
    c = (n < 0.0) ? l + (c - l) * l / max(l - n, EFX_EPSILON) : c;
    c = (x > 1.0) ? l + (c - l) * (1.0 - l) / max(x - l, EFX_EPSILON) : c;
    return saturate(c);
}

float3 EFX_Blend_SetLum(float3 c, float l)
{
    return EFX_Blend_ClipColor(c + (l - EFX_Blend_Lum(c)));
}

// W3C SetSat: rescale the chroma so the saturated span equals s. Implemented
// without sorting networks: each channel is classified by exact comparison
// against the shared min/max (both are exact copies of a channel value, so the
// equality always holds for at least one channel). The degenerate achromatic
// case (span ~ 0) collapses every channel to 0, matching the specification.
// Equal mid/max or equal min/mid ties are numerically consistent because the
// mid formula converges to the same value at those ties.
float3 EFX_Blend_SetSat(float3 c, float s)
{
    float cmax = max(c.r, max(c.g, c.b));
    float cmin = min(c.r, min(c.g, c.b));
    float cmid = c.r + c.g + c.b - cmax - cmin;
    float span = cmax - cmin;
    float newMid = (cmid - cmin) * s / max(span, EFX_EPSILON);
    float newMax = (span > EFX_EPSILON) ? s : 0.0;
    return float3(
        (c.r == cmax) ? newMax : ((c.r == cmin) ? 0.0 : newMid),
        (c.g == cmax) ? newMax : ((c.g == cmin) ? 0.0 : newMid),
        (c.b == cmax) ? newMax : ((c.b == cmin) ? 0.0 : newMid));
}

// Per-channel Color Dodge: divide the base by the inverted blend. Black base
// stays black; a full-strength blend pins to white (Photoshop convention).
float EFX_Blend_ColorDodge1(float b, float s)
{
    return (b <= 0.0) ? 0.0 : ((s >= 1.0) ? 1.0 : saturate(b / (1.0 - s)));
}

// Per-channel Color Burn: invert of Color Dodge. White base stays white; a
// zero blend pins to black.
float EFX_Blend_ColorBurn1(float b, float s)
{
    return (b >= 1.0) ? 1.0 : ((s <= 0.0) ? 0.0 : (1.0 - saturate((1.0 - b) / s)));
}

// Per-channel Vivid Light: Color Burn below the midpoint, Color Dodge above.
// The W3C Compositing Level 1 spec and GIMP both use 2*(s - 0.5) = 2s - 1 as
// the Dodge argument for the s >= 0.5 branch; the prior 2*(1-s) form was the
// algebraic inverse (at s = 0.5 the code jumped to Dodge(b, 1.0) = white
// — a discontinuity, since the Burn branch at s = 0.5- gives b; at s = 1.0
// the code gave Dodge(b, 0.0) = b when it should give Dodge(b, 1.0) = 1.0).
// Pin Light in this same file already used the correct 2s - 1 form.
float EFX_Blend_VividLight1(float b, float s)
{
    return (s < 0.5) ? EFX_Blend_ColorBurn1(b, saturate(2.0 * s))
                     : EFX_Blend_ColorDodge1(b, saturate(2.0 * s - 1.0));
}

// Per-channel Pin Light: Darken below the midpoint, Lighten above.
float EFX_Blend_PinLight1(float b, float s)
{
    return (s < 0.5) ? min(b, saturate(2.0 * s)) : max(b, saturate(2.0 * s - 1.0));
}

// Per-channel Hard Mix: Vivid Light rounded to the nearest of black/white.
float EFX_Blend_HardMix1(float b, float s)
{
    return (EFX_Blend_VividLight1(b, s) >= 0.5) ? 1.0 : 0.0;
}

float3 EFX_Blend(float3 baseColor, float3 effectColor, int mode)
{
    if (mode == 1) return baseColor + effectColor; // Add
    if (mode == 2) return 1.0 - (1.0 - saturate(baseColor)) * (1.0 - saturate(effectColor)); // Screen
    if (mode == 3) return baseColor * effectColor; // Multiply
    if (mode == 4)
    {
        float3 b = saturate(baseColor);
        float3 e = saturate(effectColor);
        return lerp(2.0 * b * e, 1.0 - 2.0 * (1.0 - b) * (1.0 - e), step(0.5, b)); // Overlay
    }
    if (mode == 5)
    {
        float3 b = saturate(baseColor);
        float3 e = saturate(effectColor);
        float3 low = b - (1.0 - 2.0 * e) * b * (1.0 - b);
        float3 high = b + (2.0 * e - 1.0) * (sqrt(max(b, 0.0)) - b);
        return lerp(low, high, step(0.5, e)); // Soft Light approximation
    }
    if (mode == 6)
    {
        float3 b = saturate(baseColor);
        float3 e = saturate(effectColor);
        return lerp(2.0 * b * e, 1.0 - 2.0 * (1.0 - b) * (1.0 - e), step(0.5, e)); // Hard Light
    }
    if (mode == 7) return abs(baseColor - effectColor); // Difference
    if (mode == 8) return max(baseColor, effectColor); // Lighten
    if (mode == 9) return min(baseColor, effectColor); // Darken
    if (mode == 10)
    {
        float3 b = saturate(baseColor);
        float3 e = saturate(effectColor);
        return float3(EFX_Blend_ColorDodge1(b.r, e.r), EFX_Blend_ColorDodge1(b.g, e.g), EFX_Blend_ColorDodge1(b.b, e.b)); // Color Dodge
    }
    if (mode == 11)
    {
        float3 b = saturate(baseColor);
        float3 e = saturate(effectColor);
        return float3(EFX_Blend_ColorBurn1(b.r, e.r), EFX_Blend_ColorBurn1(b.g, e.g), EFX_Blend_ColorBurn1(b.b, e.b)); // Color Burn
    }
    if (mode == 12) return saturate(baseColor + effectColor - 2.0 * saturate(baseColor) * saturate(effectColor)); // Exclusion
    if (mode == 13)
    {
        float3 b = saturate(baseColor);
        float3 e = saturate(effectColor);
        return EFX_Blend_SetLum(EFX_Blend_SetSat(e, EFX_Blend_Sat(b)), EFX_Blend_Lum(b)); // Hue
    }
    if (mode == 14)
    {
        float3 b = saturate(baseColor);
        float3 e = saturate(effectColor);
        return EFX_Blend_SetLum(EFX_Blend_SetSat(b, EFX_Blend_Sat(e)), EFX_Blend_Lum(b)); // Saturation
    }
    if (mode == 15)
    {
        float3 b = saturate(baseColor);
        return EFX_Blend_SetLum(saturate(effectColor), EFX_Blend_Lum(b)); // Color
    }
    if (mode == 16)
    {
        float3 b = saturate(baseColor);
        return EFX_Blend_SetLum(b, EFX_Blend_Lum(saturate(effectColor))); // Luminosity
    }
    if (mode == 17) return saturate(saturate(baseColor) + saturate(effectColor) - 1.0); // Linear Burn (clamped to the [0,1] operand domain like its sibling Linear Light; the unclamped form could return negative and leak inverted signal through RGBA16F intermediates)
    if (mode == 18) return baseColor + effectColor; // Linear Dodge (numerically identical to Add; intentionally unclamped like Add so additive stacks on extended-range intermediates keep their headroom)
    if (mode == 19)
    {
        float3 b = saturate(baseColor);
        float3 e = saturate(effectColor);
        return float3(EFX_Blend_VividLight1(b.r, e.r), EFX_Blend_VividLight1(b.g, e.g), EFX_Blend_VividLight1(b.b, e.b)); // Vivid Light
    }
    if (mode == 20) return saturate(saturate(baseColor) + 2.0 * saturate(effectColor) - 1.0); // Linear Light
    if (mode == 21)
    {
        float3 b = saturate(baseColor);
        float3 e = saturate(effectColor);
        return float3(EFX_Blend_PinLight1(b.r, e.r), EFX_Blend_PinLight1(b.g, e.g), EFX_Blend_PinLight1(b.b, e.b)); // Pin Light
    }
    if (mode == 22)
    {
        float3 b = saturate(baseColor);
        float3 e = saturate(effectColor);
        return float3(EFX_Blend_HardMix1(b.r, e.r), EFX_Blend_HardMix1(b.g, e.g), EFX_Blend_HardMix1(b.b, e.b)); // Hard Mix
    }
    return effectColor; // 0: Normal - the effect's own regional composition (see EFX_CompositeMasked)
}

// Shared depth-range control contract (part of the per-effect "Depth Buffer" UI group).
// mode: 0 Full Screen (default; no depth fetch, gate folds out), 1 Foreground,
// 2 Midground, 3 Background, 4 Midground + Background, 5 Custom Range.
// Ranges are in ReShade normalized linearized depth (0 = near plane, 1 = far plane).
float2 EFX_DepthLayerRange(int mode, float customNear, float customFar)
{
    return (mode == 1) ? float2(0.0, 1.0 / 3.0)
         : (mode == 2) ? float2(1.0 / 3.0, 2.0 / 3.0)
         : (mode == 3) ? float2(2.0 / 3.0, 1.0)
         : (mode == 4) ? float2(1.0 / 3.0, 1.0)
         : (mode == 5) ? float2(min(customNear, customFar), max(customNear, customFar))
         : float2(0.0, 1.0);
}

// Corrected shared depth-band mask — the core of the Depth Range system.
// d is a ReShade-normalized linearized depth sample in [0,1] (0 = near plane,
// 1 = far plane; EFX_SampleDepth already absorbs reversed/upside-down/
// logarithmic input, so normal and reversed game depth buffers share the same
// convention). bandNear/bandFar may arrive in either order (the Custom Range
// sliders are free-form) and are normalized here. Correctness rules, each
// enforced by this shared implementation and pinned by the source-contract
// validator (helper signature + every call site; the boundary matrix below
// is additionally exercised by the harness sandbox execution suite):
//  - A band starting at the near plane (nearBound <= 0) skips the near ramp:
//    every valid sample is on its inner side, so the closest pixels are fully
//    selected (a symmetric smoothstep used to fade the near plane to 50%).
//  - A band ending at the far plane (farBound >= 1) likewise skips the far
//    ramp, so the sky stays fully inside the Background band.
//  - The transition width is clamped to half the band width so the two
//    smoothsteps can never overlap and the band interior always reaches
//    exactly 1.0 (wide Culling softness values used to attenuate the whole
//    band, e.g. a 0.25 softness kept the Foreground interior below 75%).
//  - A degenerate zero-width band selects nothing (mask 0) instead of the
//    0.25 plateau the overlapping smoothsteps used to produce.
//  - The 1.0e-4 transition floor keeps smoothstep away from the undefined
//    edge0 == edge1 case while staying the documented hard step at 0.
float EFX_DepthBandMask(float d, float bandNear, float bandFar, float transition)
{
    float nearBound = min(bandNear, bandFar);
    float farBound = max(bandNear, bandFar);
    float width = farBound - nearBound;
    if (width <= EFX_EPSILON) return 0.0;
    float t = min(max(transition, 1.0e-4), width * 0.5);
    float nearMask = (nearBound <= 0.0) ? 1.0 : smoothstep(nearBound - t, nearBound + t, d);
    float farMask = (farBound >= 1.0) ? 1.0 : 1.0 - smoothstep(farBound - t, farBound + t, d);
    return nearMask * farMask;
}

// Region factor in [0,1] selecting where the effect's depth range applies. The
// default Full Screen mode returns exactly 1.0 without touching the depth
// buffer, so depth-incapable configurations keep their original cost.
// Name-labeled presets use their third of the scene; Custom Range uses the
// (order-normalized) near/far sliders, all through the corrected band mask.
// NOTE: this is the standalone region-only helper for non-composite consumers
// that gate in-chain (inside a multi-pass chain rather than at the composite
// stage). It does NOT apply the depth-buffer baseline floor — callers that
// need the baseline should use EFX_Kernel_DepthGate / EFX_Kernel_DepthGateD
// (the composite-stage gates) instead. Part of the Core depth contract
// (contract-required: the shared depth-region gate the contract validator
// pins); current composite-stage consumers route through the kernel gates.
// contract-required: EchelonFX Core depth API (the source-contract validator
// pins the zero-cost Full Screen exit ahead of any depth sampling)
float EFX_DepthRegion(float2 uv, int mode, float customNear, float customFar, float cullWidth)
{
    if (mode <= 0) return 1.0;
    float2 range = EFX_DepthLayerRange(mode, customNear, customFar);
    return EFX_DepthBandMask(EFX_SampleDepth(uv), range.x, range.y, cullWidth);
}

// HDR color-space pipeline helpers: converts between the working display
// domain and linear-light for processing residuals in physically-correct
// linear space. On the sRGB/unknown back buffer (the common case) the
// gamma-2.2 round-trip applies. On the extended-range encodings the pair is
// the identity: scRGB carries scene-linear values that pow(2.2) would re-
// distort (pow(0.5, 2.2) = 0.217, not 0.5), and the HDR10 PQ/HLG encodings
// are absolute display-referred curves the pipeline consumes as-is. Both
// functions branch on the same compile-time EFX_BUFFER_IS_HDR fact, so the
// round-trip stays bit-self-consistent on every permutation and the
// linear-light consumers see undistorted values on HDR outputs. Opt-in (the
// caller gates on a slider; at 0 these are unused).
float3 EFX_ToLinearHDR(float3 c)
{
#if EFX_BUFFER_IS_HDR
    // scRGB is already linear; PQ/HLG are consumed in their native
    // display-referred encoding (a gamma re-application would distort).
    return c;
#else
    // sRGB to linear: the display-referred [0,1] gamma-encoded signal to
    // linear-light.
    return pow(max(c, 0.0), 2.2);
#endif
}
float3 EFX_FromLinearHDR(float3 c)
{
#if EFX_BUFFER_IS_HDR
    return c; // inverse of the identity above - the round-trip stays exact
#else
    // Linear to sRGB: the inverse gamma, for display output.
    return pow(max(c, 0.0), 1.0 / 2.2);
#endif
}

// Shared chromatic-aberration contract (part of the per-effect "Chromatic
// Aberration" UI group). mode: 0 None (default; zero additional cost),
// 1 RGB Shift (radial per-channel translate), 2 Radial Zoom (per-channel scale
// about the screen center), 3 Spectral Dispersion (7-wavelength prism-style
// dispersion with a Cauchy-equation wavelength-dependent offset and CIE-
// palette RGB weighting - the actual optical-prism behavior, vs. mode 4's
// stylized 8-tap hue fringe; self-contained, does not read the shared lens
// parameter, the modes 1-2 precedent), 4 Spectral Fringe (8-tap energy-
// normalized wavelength sweep along the radial direction), 5 Lens Profile
// (aspect-corrected radial displacement with radius^power falloff and the
// red/blue amplitudes hardcoded to 1.0/1.0 - the lens shape parameters are now
// fixed physical constants, no longer read from control texel 3).
// plainSource is the caller's already-fetched un-displaced back-buffer sample
// at uv (EFX_SampleColor(uv).rgb). The displaced-source modes keep their green
// tap at exactly uv, which is the same texel plainSource was fetched from, so
// the green channel reuses plainSource instead of re-fetching it (bit-identical
// output, one back-buffer fetch saved whenever the fringe is active).
// spread (default 1.0) multiplies the radial displacement in every mode -
// higher values widen the fringe area, lower values tighten it. Applies to
// every CA mode (RGB Shift, Radial Zoom, Spectral Fringe, Lens Profile,
// Spectral Dispersion).
// The `lens` and `scattering` parameters are retained in the signature for
// backward compatibility with existing callers but are DEPRECATED NO-OPS:
// the lens shape is now hardcoded (red=1.0, blue=1.0, power=1.0 + s*3.0) and
// the Gaussian scatter blur was removed (the displaced-source fetches now do
// a direct tex2Dlod back-buffer sample at the displaced UV). All sampling is
// tex2Dlod-based so the helper stays free of implicit derivatives and remains
// legal inside varying-iteration loops (see the EFX_SampleColor note above).
float3 EFX_CA_SourceEx(sampler2D sourceTex, float2 uv, int mode, float strength, float3 lens, float3 plainSource,
                       float spread = 1.0, float scattering = 0.0)
{
    float2 fromCenter = uv - 0.5;
    float s = saturate(strength);
    float sp = max(spread, 0.0);
    // None: bail before any mode branch so we skip the redundant 8-fetch
    // Spectral Fringe default path (mode 0 produces bit-identical output
    // to plainSource but wasted GPU cycles fetching displaced back-buffer
    // taps that all collapse back to uv at zero displacement).
    if (mode <= 0) return plainSource;
    if (mode == 1)
    {
        float2 d = fromCenter * s * 0.05 * sp;
        float3 c;
        c.r = tex2Dlod(sourceTex, float4(EFX_ClampUV(uv + d), 0.0, 0.0))[0];
        c.g = plainSource.g;
        c.b = tex2Dlod(sourceTex, float4(EFX_ClampUV(uv - d), 0.0, 0.0))[2];
        return c;
    }
    if (mode == 2)
    {
        float3 c;
        c.r = tex2Dlod(sourceTex, float4(EFX_ClampUV((fromCenter * (1.0 + s * 0.04 * sp)) + 0.5), 0.0, 0.0))[0];
        c.g = plainSource.g;
        c.b = tex2Dlod(sourceTex, float4(EFX_ClampUV((fromCenter * (1.0 - s * 0.04 * sp)) + 0.5), 0.0, 0.0))[2];
        return c;
    }
    if (mode == 5)
    {
        // Lens Profile: aspect-corrected radial displacement with a power-law
        // falloff and symmetric red/blue amplitudes hardcoded to 1.0 (classic
        // radial lens-distortion methodology). The raw UV offset spans BUFFER_WIDTH
        // pixels in x but only BUFFER_HEIGHT in y, so the offset is mapped into
        // isotropic pixel space first (x scaled by the aspect ratio) and the
        // displaced coordinates are mapped back, which keeps the fringe
        // circular on any display shape instead of stretching it wide. The
        // displacement grows as radius^power (the physical radial model; the
        // linear modes 1-2 displace proportionally), is calibrated to 4% of
        // the corner radius at full strength. The `lens` parameter (red
        // amplitude, blue amplitude, radial power) is now DEPRECATED: the
        // amplitudes are hardcoded to 1.0 (symmetric lens) and the radial
        // power is derived from strength as `1.0 + s * 3.0` so it spans 1.0
        // (proportional, at strength 0) to 4.0 (aggressive corner
        // concentration, at strength 1) - the former Lens Radial Power slider
        // is retired and the framework publishes a stub sentinel into control
        // texel 3 .z. `spread` multiplies the radial magnitude
        // (widening/tightening the fringe). The `scattering` parameter is
        // also a deprecated no-op (the displaced red/blue samples now do a
        // direct back-buffer fetch instead of a Gaussian scatter blur).
        float2 toPixels = float2((float)BUFFER_HEIGHT / (float)BUFFER_WIDTH, 1.0);
        float2 cc = fromCenter * toPixels;
        float r = length(cc);
        float2 dir = cc * rcp(max(r, EFX_EPSILON));
        float corner = 0.5 * sqrt(toPixels.x * toPixels.x + 1.0);
        float rN = saturate(r / max(corner, EFX_EPSILON)); // 0 at center .. 1 at the display corner
        // The radial power is merged into strength: at s=0 the displacement is
        // linear (power 1, the modes 1-2 form); at s=1 the displacement is
        // radius^4 (aggressive corner concentration). The 1.0 floor keeps
        // pow(rN, power) well-defined at the screen center (rN = 0).
        float power = 1.0 + s * 3.0;
        float mag = corner * 0.04 * s * pow(rN, power) * sp;
        float2 d = dir * mag / toPixels; // back to UV space
        float3 c;
        c.r = tex2Dlod(sourceTex, float4(EFX_ClampUV(uv + d * 1.0), 0.0, 0.0))[0];
        c.g = plainSource.g;
        c.b = tex2Dlod(sourceTex, float4(EFX_ClampUV(uv - d * 1.0), 0.0, 0.0))[2];
        return c;
    }
    if (mode == 3)
    {
        // Spectral Dispersion: a per-wavelength prism-style dispersion (the
        // actual optical-prism behavior, vs. mode 4's stylized 8-tap hue
        // fringe). Samples N=7 wavelengths across the visible spectrum
        // (~400-700nm); each is displaced along the radial direction by a
        // Cauchy-equation-like amount (n(lambda) - 1 proportional to
        // 1/lambda^2, so shorter wavelengths refract more - the physical
        // prism spread that puts violet on the outside of the fringe and red
        // on the inside) and weighted by a precomputed visible-spectrum
        // palette (the wavelength's color as the eye sees it). The
        // accumulated result is normalized per channel by each channel's
        // summed weight so a flat field reproduces itself exactly (energy-
        // neutral, the same contract as mode 4 - no warm/cool cast on
        // uniform regions). Self-contained: does not read the shared lens
        // parameter (the modes 1-2 precedent; the lens shape stays a
        // mode-5-only description). Calibrated to ~6% of the corner radius
        // at full strength (visual parity with mode 5's lens profile when
        // the styles are toggled). `spread` multiplies the base radial
        // magnitude. The multi-wavelength averaging is itself a diffusion
        // mechanism so the per-wavelength samples stay sharp to preserve
        // the spectral structure (no additional diffusion pass).
        static const int EFX_CA_SPECTRAL_N = 7;
        static const float3 EFX_CA_Spectrum[EFX_CA_SPECTRAL_N] = {
            float3(0.60, 0.00, 1.00),  // 400 nm violet
            float3(0.00, 0.10, 1.00),  // 450 nm blue
            float3(0.00, 0.65, 1.00),  // 500 nm cyan
            float3(0.00, 1.00, 0.20),  // 550 nm green
            float3(1.00, 1.00, 0.00),  // 600 nm yellow
            float3(1.00, 0.40, 0.00),  // 650 nm orange
            float3(1.00, 0.00, 0.00),  // 700 nm red
        };
        // Cauchy-equation dispersion coefficient per wavelength: n(lambda)-1
        // proportional to 1/lambda^2 (the Sellmeier/Cauchy first-order form).
        // The table carries the raw 1/lambda^2 shape (1.55/0.81 ~ (550/400)^2);
        // the absolute scale is absorbed by the 0.06 corner-radius calibration
        // below, so no entry is normalized to 1.0. Shorter
        // wavelengths (violet/blue) bend more, longer wavelengths (red) bend
        // less - the physical prism ordering.
        static const float EFX_CA_Cauchy[EFX_CA_SPECTRAL_N] = {
            1.55,  // 400 nm
            1.22,  // 450 nm
            0.99,  // 500 nm
            0.81,  // 550 nm
            0.68,  // 600 nm
            0.58,  // 650 nm
            0.51,  // 700 nm
        };
        float2 toPixels = float2((float)BUFFER_HEIGHT / (float)BUFFER_WIDTH, 1.0);
        float2 cc = fromCenter * toPixels;
        float r = length(cc);
        float2 dir = cc * rcp(max(r, EFX_EPSILON));
        float corner = 0.5 * sqrt(toPixels.x * toPixels.x + 1.0);
        float rN = saturate(r / max(corner, EFX_EPSILON));
        float baseMag = corner * 0.06 * s * rN * sp;
        float3 accum = 0.0;
        float3 weightSum = 0.0;
        [unroll] for (int i = 0; i < EFX_CA_SPECTRAL_N; ++i)
        {
            float2 sampleUV = EFX_ClampUV(uv + dir * (baseMag * EFX_CA_Cauchy[i]) / toPixels);
            float3 sampleRGB = tex2Dlod(sourceTex, float4(sampleUV, 0.0, 0.0)).rgb;
            accum += sampleRGB * EFX_CA_Spectrum[i];
            weightSum += EFX_CA_Spectrum[i];
        }
        return accum / max(weightSum, EFX_EPSILON.xxx);
    }
    // mode 4: Spectral Fringe. Fixed 8-tap sweep with hue weights; the result
    // is normalized per channel by each channel's summed weight, so a flat
    // field reproduces itself exactly (the former single-scalar mean of the
    // three channel sums left unequal per-channel totals - the tap grid
    // double-weights the red end of the sweep - and rendered every uniform
    // region with a (1.2, 0.9, 0.9) gain: a visible warm cast that contradicted
    // the energy-neutral contract). `spread` widens the sweep direction's
    // magnitude; the multi-wavelength averaging is itself a diffusion
    // mechanism so no additional diffusion pass is applied.
    float2 direction = fromCenter * (s * 0.06 * sp);
    float3 accum = 0.0;
    float3 weightSum = 0.0;
    [unroll] for (int i = 0; i < 8; ++i)
    {
        float t = (float)i / 7.0;
        float3 hue = saturate(abs(frac(t + float3(0.0, 2.0 / 3.0, 1.0 / 3.0)) * 6.0 - 3.0) - 1.0);
        float2 sampleUV = EFX_ClampUV(uv + direction * (t - 0.5));
        accum += tex2Dlod(sourceTex, float4(sampleUV, 0.0, 0.0)).rgb * hue;
        weightSum += hue;
    }
    return accum / max(weightSum, EFX_EPSILON.xxx);
}

// ---------------------------------------------------------------------------
// Shared Debanding & Dithering (framework group).
//
// Debanding reconstructs colors that output quantization destroyed: the
// deterministic-neighborhood filter follows the haasn deband methodology (MIT)
// — per-pixel rotated sampling at quarter-turn intervals, threshold-based
// flatness acceptance and averaging of accepted neighbors — reimplemented
// here with deterministic per-pixel hashing (no temporal randomness, so the
// filter cannot flicker) and a bit-depth-aware acceptance threshold. A
// proprietary bit-depth-aware single-sample deband concept was also reviewed
// for design reference only; no code was reused from it.
//
// Dithering adds a bounded, display-quantization-scaled perturbation AFTER
// debanding so residual quantization steps no longer form visible bands:
//   Ordered    - deterministic 8x8 Bayer matrix via the compact recursive
//                construction (textbook clustered-dot ordered dither; stable
//                spatial grid, no temporal component, no texture fetch).
//   Blue Noise - the framework-shared original high-pass-ranked dither tile
//                (Textures/EchelonFX/EFX_BlueNoise64.png, first produced for
//                the HDR & Film Color effect's output dither and promoted to
//                the framework-wide system), point-sampled and tiled, which
//                gives the perturbation a true blue-noise error spectrum.
//                Both patterns are deterministic per pixel with no temporal
//                term. A white-noise hash mode was evaluated and rejected:
//                its spectrum is strictly worse and a temporal term would
//                introduce the flicker this system must avoid; an Interleaved
//                Gradient Noise stand-in was also evaluated and superseded by
//                the in-project tile (no texture-free compromise is needed).
//
// Amplitudes are computed from the RESOLVED output bit depth (EFX_Dither_LSB),
// never from fixed offsets; Auto resolves through ReShade's documented
// BUFFER_COLOR_SPACE / BUFFER_COLOR_BIT_DEPTH runtime macros (with safe
// #ifndef fallbacks for hosts that predate them).
// ---------------------------------------------------------------------------

// Defensive defaults for hosts that predate the runtime macros. When ReShade
// (or the offline compiler) defines them, the #ifndef guards leave the real
// values untouched - identical to the pattern used across this repository.
#ifndef BUFFER_COLOR_SPACE
#define BUFFER_COLOR_SPACE 0
#endif
#ifndef BUFFER_COLOR_BIT_DEPTH
#define BUFFER_COLOR_BIT_DEPTH 8
#endif

// Resolved output bit depth. The "Output bit depth" combos are ReShade combo
// uniforms, so they carry the zero-based item index (1=6-bit .. 4=16-bit) and
// that index is mapped to the true depth here; literal 6/8/10/16 values
// (hand-edited presets following the stored value form) pass through
// unchanged, and 0 or any other value resolves as Auto. Auto follows the
// documented runtime macros: sRGB/unknown use the runtime-reported
// back-buffer bit depth, scRGB runs through an FP16 pipeline (half a mantissa
// step at reference white, ~2^-11 relative), and the HDR10 encodings quantize
// at 10 bits (R10G10B10A2). 11 is intentionally NOT a selectable manual value:
// it exists only to express the FP16 mantissa half-step for Auto.
int EFX_Dither_ResolvedBitDepth(int setting)
{
    if (setting == 1) return 6;  // combo index 1: 6-bit
    if (setting == 2) return 8;  // combo index 2: 8-bit
    if (setting == 3) return 10; // combo index 3: 10-bit
    if (setting == 4) return 16; // combo index 4: 16-bit
    if (setting == 6 || setting == 8 || setting == 10 || setting == 16)
        return setting;          // true depths accepted as-is (hand-edited presets)
#if BUFFER_COLOR_SPACE == EFX_CS_SCRGB
    return 11; // scRGB FP16
#elif BUFFER_COLOR_SPACE == EFX_CS_HDR10_PQ || BUFFER_COLOR_SPACE == EFX_CS_HLG
    return 10; // HDR10 PQ / HLG
#else
    // sRGB or unknown: runtime-reported bit depth. Clamp to a minimum of 6
    // so EFX_Dither_LSB's 1/(exp2(bits)-1) can never hit 1/0 if a host
    // mishap defines BUFFER_COLOR_BIT_DEPTH as 0 (the in-file fallback is
    // 8, but a host override could set 0). 6 is the lowest in-contract depth.
    return max((int)BUFFER_COLOR_BIT_DEPTH, 6);
#endif
}

// One least-significant-bit step at the given bit depth, in output-color
// units. 8 -> 1/255, 10 -> 1/1023, 11 -> 1/2047, 16 -> 1/65535.
float EFX_Dither_LSB(int resolvedBits)
{
    // Denominator floor: bits <= 0 would make exp2(bits)-1 <= 0 (an inf or
    // negative step). The resolver floors Auto at 6, but this helper is also
    // directly callable, so it stays finite on any input. Unchanged for every
    // in-contract depth (bits >= 1).
    return 1.0 / max(exp2((float)resolvedBits) - 1.0, 1.0);
}

// Deterministic 2D position hash (Dave Hoskins' hash12 without transactions
// on state: frac/dot only, SM3-safe). Used to decorrelate the debanding
// sampling direction between neighboring pixels WITHOUT a temporal term, so
// the sampling error averages out spatially exactly like a random pattern
// while the image stays rock-stable frame to frame.
float EFX_Deband_Hash12(float2 p)
{
    float3 p3 = frac(float3(p.x, p.y, p.x) * 0.1031);
    p3 += dot(p3, p3.yzx + 33.33);
    return frac((p3.x + p3.y) * p3.z);
}

// Validated sampling-profile table for the debanding neighborhood. The tier
// resolves through the framework quality mechanism (the "Sampling quality"
// selector, Global entry included). Every tier changes both the sampling
// footprint and the acceptance behavior:
//   Performance - 1 iteration, base radius 4 px, 4 taps, hard acceptance
//   Balanced    - 1 iteration, base radius 8 px, 4 taps, hard acceptance
//   Quality     - 2 iterations (radius, 2x radius = up to 12 px), 8 taps
//   Ultra       - 2 iterations (radius, 2x radius = up to 20 px), 8 taps and
//                 a soft acceptance knee so near-threshold samples fade out
//                 instead of dropping (no acceptance discontinuity)
// Maximum reach is monotonically increasing (4 < 8 < 12 < 20 px); tap count is
// bounded at 8 tex2Dlod fetches.
void EFX_Deband_TierParams(int tier, out float radiusPx, out int iterations, out bool softKnee)
{
    radiusPx = (tier == 0) ? 4.0 : ((tier == 1) ? 8.0 : ((tier == 2) ? 6.0 : 10.0));
    iterations = (tier >= 2) ? 2 : 1;
    softKnee = (tier >= 3);
}

// The single copy of the debanding neighborhood sampling/acceptance logic:
// the filter and the Banding Detection diagnostic both consume it, so the
// diagnostic can never drift from what the filter actually accepts. radiusScale
// multiplies the tier radius (1.0 = the tier's own geometry; Advanced's second
// pass passes 2.0 for its documented doubled radius; multiplication by 1.0 is
// exact, so 1.0 is bit-identical to the unscaled tier geometry). Returns the
// weighted neighbor sum, the summed acceptance weight and the tap total.
void EFX_Deband_NeighborhoodWeights(float3 center, float2 uv, float2 pixelPos, int tier,
                                    float radiusScale, float thresholdLSB, int resolvedBits,
                                    out float3 acceptedSum, out float acceptedWeight, out int totalTaps)
{
    float radiusPx;
    int iterations;
    bool softKnee;
    EFX_Deband_TierParams(tier, radiusPx, iterations, softKnee);
    float threshold = thresholdLSB * EFX_Dither_LSB(resolvedBits);
    float lumaCenter = EFX_Luma(center);

    // One deterministic direction per pixel; the four taps of an iteration
    // walk it at quarter-turn intervals (the haasn deband sampling topology),
    // each at its own hashed radius fraction so the annulus is covered
    // without clustering on the circle edge.
    float angle = EFX_Deband_Hash12(pixelPos + 17.17) * 6.2831853;
    acceptedSum = 0.0.xxx;
    acceptedWeight = 0.0;
    [unroll]
    for (int it = 0; it < 2; ++it)
    {
        if (it < iterations)
        {
            float radius = radiusPx * radiusScale * (1.0 + (float)it);
            [unroll]
            for (int q = 0; q < 4; ++q)
            {
                float jitter = 0.55 + 0.45 * EFX_Deband_Hash12(pixelPos + float2((float)(it * 4 + q) + 1.0, (float)(it * 4 + q) + 7.0));
                float tapAngle = angle + 1.5707963 * (float)q;
                float2 tapDir;
                sincos(tapAngle, tapDir.y, tapDir.x);
                float2 sampleUV = EFX_ClampUV(uv + tapDir * (radius * jitter * ReShade::PixelSize));
                float3 sampleColor = EFX_SampleColor(sampleUV).rgb;
                float3 diff = abs(sampleColor - center);
                float maxDiff = max(diff.r, max(diff.g, diff.b));
                float weight = (maxDiff <= threshold) ? 1.0 : 0.0;
                // The knee form degenerates (0/0 -> NaN on flat texels) when
                // the resolved threshold is 0 (ui_min of the Banding detection
                // threshold, reachable through the Banding Detection view with
                // Debanding off). The hard form above is the exact limit of
                // the knee as threshold -> 0+, so falling back to it there is
                // continuous with every threshold > 0 and bit-identical for
                // all of them.
                if (softKnee && threshold > 0.0)
                    weight = 1.0 - smoothstep(threshold * 0.75, threshold, maxDiff);
                // Luma-range guard: reject taps whose luminance deviation
                // exceeds twice the color threshold even when chroma matches,
                // so high-contrast structure can never leak into the average.
                weight *= (abs(EFX_Luma(sampleColor) - lumaCenter) <= threshold * 2.0) ? 1.0 : 0.0;
                acceptedSum += sampleColor * weight;
                acceptedWeight += weight;
            }
        }
    }
    totalTaps = iterations * 4;
}

// The shared debanding filter. center is the value to deband (the effect's
// composite output color), uv its screen position and pixelPos the integer
// pixel coordinates (SV_Position floor) that seed the deterministic sampling
// direction. thresholdLSB is the Banding detection threshold in LSB units of
// the resolved bit depth; strength scales how far accepted evidence may pull
// the center. Neighborhood samples come from the back buffer (the only
// cross-pixel reference available inside a single pass); samples beyond the
// threshold are rejected, so edges, texture and the effect's own contribution
// above the threshold are preserved rather than blurred. radiusScale multiplies
// the tier radius (see EFX_Deband_NeighborhoodWeights).
float3 EFX_Deband_Filter(float3 center, float2 uv, float2 pixelPos, int tier,
                         float radiusScale, float strength, float thresholdLSB, int resolvedBits)
{
    if (strength <= 0.0 || thresholdLSB <= 0.0) return center;
    float3 acceptedSum;
    float acceptedWeight;
    int totalTaps;
    EFX_Deband_NeighborhoodWeights(center, uv, pixelPos, tier, radiusScale, thresholdLSB, resolvedBits, acceptedSum, acceptedWeight, totalTaps);
    if (acceptedWeight <= 0.0) return center;
    float3 debanded = acceptedSum / acceptedWeight;
    return lerp(center, debanded, saturate(strength * acceptedWeight / (float)totalTaps));
}

// The mode-level application point for the shared debanding filter, consumed
// by the kernel's Debanding & Dithering stage (the single application point
// for every effect composite). Mode contract as documented by the framework
// and per-effect "Debanding system" controls: Off (mode <= 0) applies
// nothing; Standard (mode 1) runs the neighborhood once at the resolved
// sampling tier's own geometry; Advanced (mode 2) runs it twice, the second
// pass at a doubled radius, for wider banding steps - each pass keeps the
// same tier geometry, threshold and strength, so Advanced exactly doubles the
// taps of Standard at the same sampling quality. Standard is bit-identical
// to a single unscaled filter pass (radiusScale 1.0 is exact); Off returns
// the input unchanged (no filter pass at all).
float3 EFX_Deband_Apply(float3 color, float2 uv, float2 pixelPos, int mode,
                        int tier, float strength, float thresholdLSB, int resolvedBits)
{
    if (mode <= 0) return color;
    color = EFX_Deband_Filter(color, uv, pixelPos, tier, 1.0, strength, thresholdLSB, resolvedBits);
    if (mode >= 2)
        color = EFX_Deband_Filter(color, uv, pixelPos, tier, 2.0, strength, thresholdLSB, resolvedBits);
    return color;
}

// Framework-shared dither tile: the original high-pass-ranked blue-noise
// pattern first produced for the HDR & Film Color effect's output dither and
// promoted to the framework-wide Debanding & Dithering. Declared
// once here and merged by name across the group like the control textures;
// only the dither stage reads it (one point-sampled fetch per dithered pixel).
texture EFX_BlueNoiseTex < source = "EchelonFX/EFX_BlueNoise64.png"; > { Width = 64; Height = 64; Format = R8; };
sampler2D EFX_BlueNoiseSampler { Texture = EFX_BlueNoiseTex; AddressU = WRAP; AddressV = WRAP; MinFilter = POINT; MagFilter = POINT; };
uniform int EFX_Dither_FrameCount < source = "framecount"; hidden = true; >;

// The blue-noise tile's point-sampling coordinate - the one law for every
// blue-noise consumer: the pixel's integer position, centered at the half
// texel and mapped into the 64x64 tile (the WRAP address mode tiles it
// across the screen).
float2 EFX_BlueNoiseTileUV(float2 pixelPos)
{
    return (floor(pixelPos) + 0.5) / 64.0;
}

// Compact recursive Bayer construction (the classic paniq closed form; the
// 2x2 seed matches the canonical [[0,2],[3,1]]/4 matrix and each level
// appends the next-order thresholds, so EFX_Dither_Bayer8 reproduces the
// standard 8x8 Bayer matrix on the k/64 lattice). No arrays, no dynamic
// indexing, SM3-safe. Deterministic per pixel; no temporal term.
float EFX_Dither_Bayer2(float2 a)
{
    a = floor(a);
    // Canonical 2x2 seed form. Precision contract: once y*y exceeds the
    // float32 mantissa (y >= ~3345, i.e. the bottom rows of 8K-class buffers)
    // the y*y*0.75 seed loses its fractional bits and frac() collapses to 0
    // on those rows, coarsening the 8x8 lattice there; the dither amplitude
    // stays a correct +/-0.5 LSB either way. Accepted canonical-form
    // behavior, not guarded.
    return frac(a.x * 0.5 + a.y * a.y * 0.75);
}

float EFX_Dither_Bayer8(float2 pixelPos)
{
    float2 a8 = floor(pixelPos);
    float2 a4 = 0.5 * a8;
    float2 a2 = 0.5 * a4;
    return (EFX_Dither_Bayer2(a2) * 0.25 + EFX_Dither_Bayer2(a4)) * 0.25 + EFX_Dither_Bayer2(a8);
}

// Interleaved Gradient Noise evaluated and superseded: the framework's Blue
// Noise mode samples the shared original tile instead (see the sampler above).

// Dither pattern for the selected mode (1 Ordered, 2 Blue Noise). The tile
// mode returns the full R8 range [0,1] (the decoded texel 255 reads exactly
// 1.0); the consumers' frac() forms are insensitive to that endpoint.
// Mode 0 (and any unknown mode below 1) resolves to the neutral 0.5 - a zero
// perturbation at the caller's (pattern - 0.5) form - so a raw mode-0 call is
// a harmless no-op instead of sampling the blue-noise tile (both current call
// sites already guard mode >= 1; this is the defensive default).
float EFX_Dither_Pattern(float2 pixelPos, int mode)
{
    if (mode < 1)
        return 0.5;
    // mode 2: point-sampled tile fetch at the pixel's integer position, tiled
    // by the sampler's WRAP address mode. tex2Dlod keeps the helper free of
    // implicit derivatives (fxc gradient policy, see EFX_SampleColor).
    float2 tileUV = EFX_BlueNoiseTileUV(pixelPos);
    if (mode == 1)
        return EFX_Dither_Bayer8(pixelPos);

    // Cranley-Patterson-style tile rotation: the 64x64 void-and-cluster rank
    // is translated by a bounded low-discrepancy phase each frame. This keeps
    // spatial blue-noise properties while decorrelating the same pixel's
    // threshold across consecutive frames.
    float2 shift = float2(frac(float(EFX_Dither_FrameCount) * 0.754877666),
                          frac(float(EFX_Dither_FrameCount) * 0.569840291)) * 64.0;
    float2 temporalUV = (frac((floor(pixelPos) + shift) / 64.0) + 0.5 / 64.0);
    return tex2Dlod(EFX_BlueNoiseSampler, float4(temporalUV, 0.0, 0.0)).r;
}

// Lens-fringe delta for the composite: zero (bit-identical output) when the CA
// selector is None or strength is zero, otherwise the displaced-source error
// signal that the composite adds inside the effect region. plainSource is the
// already-fetched un-displaced source sample, so the helper adds no extra tap
// beyond the CA sampling itself - the displaced-source modes reuse it for
// their center (green) channel instead of re-fetching the same texel.
// `spread` forwards to EFX_CA_Source (default 1.0 keeps the prior calibrated
// displacement for existing callers). The `lens` and `scattering` parameters
// are retained for backward compatibility but are DEPRECATED NO-OPS:
// EFX_CA_Source ignores them entirely (the lens shape is hardcoded and the
// scatter blur was removed).
// Back-buffer wrapper of the shared CA source: the canonical form every
// composite consumes (the displaced-source contract fetches the live back
// buffer). EFX_CA_SourceEx is the identical implementation parameterized on
// the source sampler, so a consumer can run the true per-mode math against
// its own buffer (the Adaptive Lens flare-sprite pass precedent) and every
// CA implementation stays visually distinct everywhere.
float3 EFX_CA_Source(float2 uv, int mode, float strength, float3 lens, float3 plainSource,
                     float spread = 1.0, float scattering = 0.0)
{
    return EFX_CA_SourceEx(ReShade::BackBuffer, uv, mode, strength, lens, plainSource, spread, scattering);
}

float3 EFX_CA_Fringe(float3 plainSource, float2 uv, int mode, float strength, float3 lens,
                     float spread = 1.0, float scattering = 0.0)
{
    if (mode <= 0 || strength <= 0.0) return float3(0.0, 0.0, 0.0);
    return EFX_CA_Source(uv, mode, strength, lens, plainSource, spread, scattering) - plainSource;
}

// ---------------------------------------------------------------------------
// Shared Shaft Highlight core (the EFX_Highlight_ family). Consolidated here
// from the two effects that owned identical copies of the same math:
//   - EchelonFX_AdaptiveLens.fx ("Shaft Highlights" in the Lens Flare group:
//     EFX_AL_ShaftClarity / Spread / Thickness / Scattering / Occlusion /
//     Gloss / Depth Bias / Depth Falloff)
//   - EchelonFX_VirtualLights.fx (the per-light "Highlights" controls in each
//     Virtual Light N: Lighting subgroup; formerly the global "Virtual Lights:
//     Shaft Highlights" section)
// Both effects previously ran a verbatim-identical pipeline: a 4-tap cross-
// Sobel on the linearized depth (the depth-discontinuity edge detection), a
// two-form occluder-edge shaping (hard saturate(edgeMag*20) ramp, or a
// smoothstep feather when the scattering slider is engaged), a 4x-maximum
// edge boost on the resolved light field, the depth bias/falloff suppression
// smoothstep that concentrates the boost near the camera, and the luminance
// weighting that rides the boost on the field's own light (with the 35% floor
// that keeps faint streaks alive). The implementations differed only in their
// caller-specific wrappers (AdaptiveLens' starburst response swing and its
// flare-only Shaft Near Depth Floor ghosting gate; VirtualLights' pooled
// edge fetch and its scene-luminescence response gate), which stay at the
// call sites - the shared functions below carry the math both effects must
// agree on.
//
// The refined core exposes the highlight's governing parameters as
// independent controls, so a single shared implementation spans the physical
// models the two consumers simulate:
//   - Spread:      the detection kernel radius (how far the cross-Sobel
//                  reaches around the pixel).
//   - Thickness:   the band dilation (a second, wider cross max'd into the
//                  magnitude, so the highlight band extends outward from the
//                  occluder silhouette without softening the detection - the
//                  sub-surface-scatter band width).
//   - Scattering:  the ramp feather (the smoothstep transition that softens
//                  the shaped edge into the surrounding field).
//   - Occlusion:   the side selection (+1: the highlight concentrates on the
//                  occluder's own rim - the sub-surface-scatter / rim-light
//                  read; -1: on the background side - the bounced-light /
//                  light-wrap read; 0.5 neutral: both sides, the default
//                  both-sides band).
//   - Gloss:       the energy concentration (a bounded exponent on the shaped
//                  edge: tight glossy specular beads at 1, the neutral
//                  linear concentration at 0.5, a broad diffuse bounce at 0).
//   - Bloom:       the secondary glow lobe (a far-ring depth probe shaped
//                  into a wide, soft, low-energy band AROUND the main
//                  highlight - the highlight's light bouncing off the
//                  surface and illuminating its surroundings).
//   - Blur:        the spatial softening (a diagonal ring averaged into the
//                  detection magnitude, so the highlight band widens and
//                  diffuses like light scattered through a frosted medium -
//                  the sub-surface diffusion read, independent of the ramp
//                  feather [Scattering] and the band width [Thickness]).
//
// DEPENDENCIES: the family is pure math over caller-supplied data plus the
// shared depth sampler (EFX_SampleDepth) and luma (EFX_Luma) above - no
// engine data, no auxiliary textures, SM3-safe arithmetic (no bitwise shifts,
// no derivatives, no pow with a potentially negative base), no loops.
//
// ADDITIVE-CA ANALOGY: just as Adaptive Lens' per-feature CA Visibility
// sliders ADD a feature-local chromatic delta on top of the centralized
// Chromatic Aberration implementation (never replacing it), these highlight
// helpers produce an ADDITIVE edge boost on top of the caller's resolved
// light field - the caller's own strength gates decide whether the boost
// exists at all, and the base field always passes through unchanged at the
// default 0 (the factor returns exactly 1.0).
// ---------------------------------------------------------------------------

// One edge observation: the depth-discontinuity magnitude together with the
// occlusion-side sign (+1: the pixel lies on the NEAR, occluder side of the
// silhouette - smaller linearized depth than its neighborhood; -1: the FAR,
// background side; 0: flat / undecided) and the far-ring probe magnitude
// (the Bloom lobe's evidence - 0 while the Bloom control is 0). The side
// sign feeds the shared BoostFactor's Occlusion side selection.
struct EFX_Highlight_EdgeSample
{
    float magnitude;      // the cross-Sobel depth-discontinuity magnitude
    float occluderSide;   // +1 occluder (near) side, -1 background (far) side, 0 flat
    float bloomMagnitude; // the far-ring probe magnitude (the Bloom lobe's evidence)
};

// The refined edge sampler: the 4-tap cross-Sobel on the linearized depth
// (the maximum depth delta to the 4 axial neighbors) at the Spread-scaled
// radius, plus the Thickness dilation and the occlusion-side sign.
//
// uv:           the pixel's UV (the kernel center).
// centerDepth:  the pixel's OWN linearized depth - callers that already hold
//               a hoisted depth fetch (Adaptive Lens' composite, Virtual
//               Lights' main pass) pass it in so the center tap is free.
// spread:       the caller's Spread control, saturate()d here: 0 keeps the
//               verbatim 1-pixel cross kernel, 1.0 triples the kernel radius
//               (the SSS-like outward bleed around the occluder silhouette).
//               Both consumers saturate the slider before use (Adaptive Lens'
//               slider spans 0-2 but saturates at 1; Virtual Lights' spans
//               0-1), so the shared form saturates too and the effective
//               kernel range is identical everywhere.
// thickness:    the caller's Thickness control, saturate()d here: 0 keeps
//               the verbatim single cross (bit-identical - the dilation
//               fetches never execute); 1.0 samples a second cross at up to
//               3x the base radius and max's it into the magnitude, so the
//               full-strength highlight band extends to the dilation radius
//               while the base cross keeps the crisp detection. The 4
//               dilation fetches are gated on thickness > 0 (uniform-
//               coherent), so the neutral setting costs nothing.
// blur:         the caller's Blur control (the spatial softening),
//               saturate()d here: 0 keeps the axial-max detection
//               (bit-identical - the diagonal fetches never execute); above
//               0 a diagonal ring at up to 3x the base radius is averaged
//               with the axial deltas (the 8-neighbor isotropic mean), so
//               the detection magnitude softens and widens - the highlight
//               band diffuses like light scattered through a frosted medium.
//               Independent of Scattering (the intensity-domain ramp
//               feather) and Thickness (the full-strength band dilation).
//               The 4 diagonal fetches are gated on blur > 0 (uniform-
//               coherent), so the neutral setting costs nothing. The blur
//               never touches the occlusion-side verdict (the side stays
//               derived from the base cross only).
// bloom:        the caller's Bloom control (the secondary glow lobe's
//               reach), saturate()d here: 0 keeps bloomMagnitude at exactly 0
//               (bit-identical - the far-ring fetches never execute); 1.0
//               probes a third cross at up to 5x the base radius and returns
//               its magnitude in bloomMagnitude for the shared BoostFactor's
//               Bloom lobe (the wide, soft glow AROUND the highlight band -
//               the highlight's bounced light illuminating the surface near
//               the silhouette). The probe is NOT folded into the main
//               magnitude, so the main band's detection stays crisp
//               regardless of the bloom reach.
EFX_Highlight_EdgeSample EFX_Highlight_SampleEdge(float2 uv, float centerDepth,
                                                  float spread, float thickness,
                                                  float blur = 0.0, float bloom = 0.0)
{
    EFX_Highlight_EdgeSample s;
    const float2 px = ReShade::PixelSize * (1.0 + saturate(spread) * 2.0);
    const float depthL = EFX_SampleDepth(uv - float2(px.x, 0.0));
    const float depthR = EFX_SampleDepth(uv + float2(px.x, 0.0));
    const float depthT = EFX_SampleDepth(uv - float2(0.0, px.y));
    const float depthB = EFX_SampleDepth(uv + float2(0.0, px.y));
    const float dAxL = abs(centerDepth - depthL);
    const float dAxR = abs(depthR - centerDepth);
    const float dAxT = abs(centerDepth - depthT);
    const float dAxB = abs(depthB - centerDepth);
    s.magnitude = max(max(dAxL, dAxR), max(dAxT, dAxB));
    // The occlusion-side verdict: the center's depth against the neighborhood
    // average (a small epsilon keeps flat interiors at exactly 0, where the
    // magnitude is 0 anyway). The sign is derived from the BASE cross only -
    // the dilation, blur and bloom rings below widen the band, they must not
    // smear the side.
    const float neighborAvg = (depthL + depthR + depthT + depthB) * 0.25;
    s.occluderSide = (neighborAvg > centerDepth + 1.0e-5) ? 1.0
                   : ((neighborAvg < centerDepth - 1.0e-5) ? -1.0 : 0.0);
    // The Thickness dilation: a second cross at the dilated radius, max'd
    // into the magnitude. A pixel within the dilation radius of a silhouette
    // still sees the depth discontinuity, so the shaped highlight band
    // extends outward by up to 3x while the base cross keeps the detection
    // sharp - the sub-surface-scatter band width, independent of the
    // detection reach (Spread) and the ramp feather (Scattering).
    if (thickness > 0.0)
    {
        const float2 px2 = px * (1.0 + saturate(thickness) * 2.0);
        const float dL2 = EFX_SampleDepth(uv - float2(px2.x, 0.0));
        const float dR2 = EFX_SampleDepth(uv + float2(px2.x, 0.0));
        const float dT2 = EFX_SampleDepth(uv - float2(0.0, px2.y));
        const float dB2 = EFX_SampleDepth(uv + float2(0.0, px2.y));
        s.magnitude = max(s.magnitude,
                          max(max(abs(centerDepth - dL2), abs(dR2 - centerDepth)),
                              max(abs(centerDepth - dT2), abs(dB2 - centerDepth))));
    }
    // The Blur softening: the diagonal ring at the widened radius averaged
    // with the axial deltas - the 8-neighbor isotropic mean of the edge
    // response. A straight silhouette keeps ~62% of its peak magnitude at
    // full blur while pixels farther from the edge start seeing it through
    // the diagonal probes, so the band reads as diffused rather than
    // dilated: the peak softens and the extent widens (a box blur of the
    // magnitude field). Applied AFTER the dilation so the blurred response
    // covers the full detection (base cross + thickness ring).
    if (blur > 0.0)
    {
        const float2 pxb = px * (1.0 + saturate(blur) * 2.0);
        const float dDL = EFX_SampleDepth(uv - pxb);
        const float dDR = EFX_SampleDepth(uv + pxb);
        const float dDT = EFX_SampleDepth(uv - float2(pxb.x, -pxb.y));
        const float dDB = EFX_SampleDepth(uv + float2(pxb.x, -pxb.y));
        const float diagSum = abs(centerDepth - dDL) + abs(dDR - centerDepth)
                            + abs(centerDepth - dDT) + abs(dDB - centerDepth);
        const float axialSum = dAxL + dAxR + dAxT + dAxB;
        s.magnitude = lerp(s.magnitude, (axialSum + diagSum) * 0.125, saturate(blur));
    }
    // The Bloom far-ring probe: a third cross at up to 5x the base radius,
    // reported SEPARATELY (never folded into the main magnitude). The Boost
    // Factor's Bloom lobe shapes this into the wide, soft, low-energy glow
    // around the highlight band - the bounced-light read (the highlight's
    // light illuminating the surface around the silhouette).
    s.bloomMagnitude = 0.0;
    if (bloom > 0.0)
    {
        const float2 px2 = px * (1.0 + saturate(bloom) * 4.0);
        const float dL2 = EFX_SampleDepth(uv - float2(px2.x, 0.0));
        const float dR2 = EFX_SampleDepth(uv + float2(px2.x, 0.0));
        const float dT2 = EFX_SampleDepth(uv - float2(0.0, px2.y));
        const float dB2 = EFX_SampleDepth(uv + float2(0.0, px2.y));
        s.bloomMagnitude = max(max(abs(centerDepth - dL2), abs(dR2 - centerDepth)),
                               max(abs(centerDepth - dT2), abs(dB2 - centerDepth)));
    }
    return s;
}

// The plain depth-discontinuity edge magnitude (the default form): the
// cross-Sobel max at the Spread-scaled radius with no dilation and no side
// sign. Kept as the thin wrapper the adaptive-sampling complexity evidence
// (Virtual Lights' march-budget policy) and other magnitude-only consumers
// use.
float EFX_Highlight_EdgeMagnitude(float2 uv, float centerDepth, float spread)
{
    return EFX_Highlight_SampleEdge(uv, centerDepth, spread, 0.0).magnitude;
}

// The silhouette edge boost factor: shapes the edge magnitude into the
// occluder-edge mask, builds the 4x-maximum boost, applies the depth
// bias/falloff suppression, and returns the MULTIPLIER the caller applies to
// its resolved light field (1.0 = no boost - the verbatim pass-through, so a
// caller can multiply unconditionally).
//
// edgeMagnitude:  the shared cross-Sobel magnitude from
//                 EFX_Highlight_EdgeMagnitude (or a caller-pooled equivalent:
//                 the evidence source is the caller's choice, the shaping is
//                 shared).
// fieldLuma:      the caller's resolved light field's own luminance (EFX_Luma
//                 of the field the boost will multiply). The edge portion
//                 rides this luminance - weighted lerp(0.35, 1, luma x 4) -
//                 so the boost concentrates where the field actually carries
//                 light and never invents highlights over a dark base; the
//                 35% floor keeps faint streaks alive (both consumers'
//                 default form, verbatim).
// strength:       the caller's Highlights/Clarity control, saturate()d: 0
//                 returns exactly 1.0 (bit-identical no-boost); 1.0 boosts up
//                 to 4x at the strongest detected edges (1 + edge x 3).
// scattering:     the caller's Scattering control, saturate()d: 0 keeps the
//                 hard saturate(edgeMag x 20) ramp; above 0 the smoothstep
//                 feather (0.05 + scattering x 0.20 transition) softens the
//                 highlight into the surrounding field.
// depthBias:      the depth where the suppression begins (normalized
//                 linearized depth, saturate()d): the boost rides at full
//                 strength up to this depth.
// depthFalloff:   the span of the suppression measured from the bias (a
//                 smoothstep from bias to bias + falloff, floored at 0.01 so
//                 the smoothstep is never degenerate).
// pixelDepth:     the pixel's own linearized depth (the suppression's
//                 coordinate).
// responseGate:   the caller's resolved light-response gate in [0,1]. This is
//                 the SCENE-LUMINESCENCE LINKAGE: the highlight
//                 depends on the light that produces it, exactly like the
//                 Adaptive Lens highlights depend on the flare sprite (no
//                 sprite / no shaft intensity there means no highlights; a
//                 closed luminance gate here means no highlight edge-boost).
//                 Adaptive Lens passes 1.0 - its dependency is structural (the
//                 shaft helper early-returns before the sprite contributes
//                 nothing, so the boost never runs without its light).
//                 Virtual Lights passes each light's own resolved luminance
//                 response (the EFX_VCore_ BrightnessGate -> luminescence
//                 blend -> HG phase chain that also scales the light's
//                 contribution weight): when the scene-luminescence system
//                 reports the light contributes nothing, the edge-boost
//                 vanishes with it. 1.0 is the ungated default.
// boostModulation: optional caller-side modulation of the assembled boost
//                 (default 1.0 = none). Adaptive Lens feeds its Shaft
//                 Response's bounded starburst swing here so the around-
//                 occluder streaks breathe with the flare's animations; the
//                 factor below clamps the portion at 0 (the max(edge-1, 0)
//                 form), so a modulation below 1.0 reduces and never inverts
//                 the boost. Virtual Lights keeps the default.
// occluderSide:   the pixel's occlusion-side sign from
//                 EFX_Highlight_SampleEdge (+1 near/occluder side, -1 far/
//                 background side, 0 flat; default 0). Consumed by the
//                 occlusion side selection below.
// occlusion:      the caller's Occlusion control (default 0.5 = the neutral
//                 both-sides band, bit-identical to the default form).
//                 1.0 concentrates the highlight on the occluder's own rim
//                 (the sub-surface-scatter / rim-light read); 0.0 moves it
//                 to the background side of the silhouette (the bounced-
//                 light / light-wrap read); intermediate values blend
//                 continuously between the three regimes. The Bloom lobe
//                 below follows the same side selection, so the secondary
//                 glow lands coherently with the main band.
// gloss:          the caller's Gloss control (default 0.5 = the neutral
//                 linear energy concentration, bit-identical). 1.0 tightens
//                 the concentration with a bounded exponent of 4 (tight,
//                 glossy specular beads at the strongest edges); 0.0
//                 broadens it with an exponent of 0.25 (the wide, diffuse
//                 bounce wash).
// bloomMagnitude: the far-ring probe magnitude from
//                 EFX_Highlight_SampleEdge's bloom probe (default 0). Pure
//                 evidence - the shaping below is shared.
// bloom:          the caller's Bloom control (default 0 = no bloom lobe,
//                 bit-identical). Above 0 the far-ring evidence is shaped
//                 into a wide, soft secondary band (a smoothstep feather
//                 over a wide transition) added to the edge portion at half
//                 the main band's energy ceiling (up to +1.5x at strength 1
//                 versus the main band's +3x), gated by the same occlusion
//                 side selection, the same depth suppression, the same
//                 luminance weighting and the same response gate - the
//                 highlight's bounced light glowing around the main band
//                 without ever outshining it.
float EFX_Highlight_BoostFactor(float edgeMagnitude, float fieldLuma, float strength,
                                float scattering, float depthBias, float depthFalloff,
                                float pixelDepth, float responseGate,
                                float boostModulation = 1.0,
                                float occluderSide = 0.0, float occlusion = 0.5,
                                float gloss = 0.5,
                                float bloomMagnitude = 0.0, float bloom = 0.0)
{
    const float s = saturate(strength);
    const float bl = saturate(bloom);
    if (s <= 0.0 || (edgeMagnitude <= 0.0 && (bl <= 0.0 || bloomMagnitude <= 0.0)))
        return 1.0;
    // The occluder-edge shaping (the two default forms, verbatim).
    const float sc = saturate(scattering);
    float occluderEdge = (sc > 0.0)
        ? smoothstep(0.0, 0.05 + sc * 0.20, edgeMagnitude)
        : saturate(edgeMagnitude * 20.0);
    // The occlusion side selection: the near-side and far-side gates are
    // saturate(0.5 +/- 0.5 x side), and the control blends from the neutral
    // both-sides band (0.5, where both lerps carry a zero factor and the
    // gate is exactly 1 - bit-identical, no branch needed) toward either
    // gate across its half of the slider. At the poles exactly one side of
    // the silhouette keeps the highlight: the occluder's rim at 1.0 (the
    // sub-surface-scatter / rim-light model) or the background's wrap at
    // 0.0 (the bounced-light model). A flat verdict (side 0) halves the
    // shaped edge only while the control leaves its neutral midpoint - flat
    // pixels carry no magnitude, so the visible result is unchanged.
    const float occ = saturate(occlusion);
    const float nearGate = saturate(0.5 + 0.5 * occluderSide);
    const float farGate  = saturate(0.5 - 0.5 * occluderSide);
    float sideGate = lerp(1.0, nearGate, max(occ - 0.5, 0.0) * 2.0);
    sideGate = lerp(sideGate, farGate, max(0.5 - occ, 0.0) * 2.0);
    occluderEdge *= sideGate;
    // The gloss concentration: a bounded exponent on the shaped edge (0.25
    // at Gloss 0 through 4 at Gloss 1; exactly 1 at the 0.5 default, where
    // the pow is skipped entirely - bit-identical to the neutral linear
    // concentration). The base is clamped non-negative so the pow never
    // sees a negative base.
    const float glossExp = exp2(lerp(-2.0, 2.0, saturate(gloss)));
    if (glossExp != 1.0)
        occluderEdge = pow(max(occluderEdge, 0.0), glossExp);
    if (occluderEdge <= 0.0 && !(bl > 0.0 && bloomMagnitude > 0.0))
        return 1.0;
    // The edge boost on the resolved field: at strength 1 the boost
    // multiplies the field by up to 4x at the strongest edges, so the
    // around-object streaks dominate over the diffuse glow.
    float edgeBoost = 1.0 + s * occluderEdge * 3.0;
    // The depth bias/falloff pair: the suppression is a smoothstep from
    // (bias) to (bias + falloff) so the around-occluder streaks concentrate
    // near the camera (highlights ride at full strength up to the bias depth
    // and fade to zero across exactly the falloff span beyond it).
    const float bias = saturate(depthBias);
    const float span = max(depthFalloff, 0.01);
    // At bias 1.0 (the slider maximum) both edges would collapse to 1.0 -
    // the undefined smoothstep form (0/0 -> NaN at the far plane, e.g. the
    // sky). Every depth lies at or below that bias, so the gate is 0 there.
    const float depthGate = (bias >= 1.0) ? 0.0 : smoothstep(bias, min(bias + span, 1.0), pixelDepth);
    edgeBoost = lerp(edgeBoost, 1.0, depthGate);
    // The caller's optional modulation (Adaptive Lens' starburst swing).
    edgeBoost *= boostModulation;
    // The boost rides the field's own luminance presence (a 35% floor keeps
    // faint streaks alive) and the caller's resolved light-response gate
    // (the scene-luminescence linkage above). The max() keeps a modulation
    // that dips the boost below the 1.0 base from inverting the field.
    float edgePortion = max(edgeBoost - 1.0, 0.0);
    // The Bloom lobe (the secondary glow around the highlight band): the
    // far-ring evidence shaped into a wide, soft feather, landing on the
    // SAME occlusion side as the main band (the side selection above),
    // suppressed by the SAME depth gate, and riding the SAME modulation -
    // so the glow breathes with the main band instead of fighting it. The
    // energy ceiling is half the main band's (1.5 versus 3.0 at strength 1),
    // so the bounced-light glow surrounds the highlight without ever
    // outshining it. Skipped entirely at Bloom 0 (uniform-coherent - the
    // zero default adds no arithmetic).
    if (bl > 0.0 && bloomMagnitude > 0.0)
    {
        float bloomEdge = smoothstep(0.0, 0.02 + bl * 0.10, bloomMagnitude);
        bloomEdge *= sideGate;
        bloomEdge *= (1.0 - depthGate);
        edgePortion += s * bl * bloomEdge * 1.5 * max(boostModulation, 0.0);
    }
    edgePortion *= lerp(0.35, 1.0, saturate(fieldLuma * 4.0));
    edgePortion *= saturate(responseGate);
    return 1.0 + edgePortion;
}

// Suite-wide composite scoping: resolves the (opacity, region, grainPresence)
// trio every EchelonFX composite feeds to EFX_CompositeMasked / the shared
// film-grain delta from the effect's own presence factor. The rule, stated
// once here and applied identically everywhere:
//  - The user's blend opacity applies AS-IS. The raw layer already carries
//    the effect's own content fade, so folding the presence into the opacity
//    as well doubles it wherever the composite gates by the same presence
//    (the squared-presence defect) and re-touches pixels the content already
//    faded. DoF documents a deliberate exception (its opacity carries the
//    OverrideBlend presence scoping by design).
//  - The presence scopes the composite REGION under the artistic blend modes
//    only: with the stages idle the raw layer equals the source, which an
//    artistic mode would otherwise blend with itself (Add doubles the frame,
//    Difference blacks it). Under Normal the raw layer IS the source wherever
//    nothing contributes, so no scoping is needed.
//  - The grain presence pre-scales the grain delta under Normal only: the
//    region term already carries the presence under the artistic modes, so
//    pre-scaling the delta there as well would fade the grain quadratically
//    at partial coverage (the presence-squared grain defect).
// Consumers that gate additional local work on the grain path (the lazy
// synthesis skips) keep their own presence > 0 guards; passing 0 here makes
// both outputs provably neutral (region untouched under Normal, 0 region
// under artistic; a zero grain presence mutes the delta entirely).
void EFX_CompositeScoping(int blendMode, float opacity, float region, float presence,
                          out float outOpacity, out float outRegion, out float grainPresence)
{
    presence = saturate(presence);
    outOpacity = opacity;
    outRegion = (blendMode != 0) ? region * presence : region;
    grainPresence = (blendMode != 0) ? 1.0 : presence;
}

// Effect-aware compositor shared by every EchelonFX effect (replaces the former
// always-full-screen EFX_Composite).
//  - blendMode 0 ("Normal") composites the effect's own regional composition:
//    the raw layer is faded toward the untouched source by the shared region
//    factor. This is what implements the Depth Range gate for the default
//    blend mode — inside the region (region = 1) the output is exactly the
//    effect's layer, outside it the source passes through untouched.
//  - Artistic modes (1-9 and beyond) are gated by `region` so blending
//    activates ONLY where the effect renders: depth-specific effects pass
//    their affected region (depth validity * depth range * effect presence),
//    full-screen effects pass 1.0 so blending extends across the entire
//    display.
//  - fringeDelta is the shared chromatic-aberration signal from
//    EFX_CA_Fringe(); it is added inside the region only, for native and
//    artistic modes alike, and is exactly zero when CA is disabled.
float4 EFX_CompositeMasked(float4 sourceColor, float4 rawColor, int blendMode, float opacity,
                           float region, float3 fringeDelta)
{
    // Early bypass: zero opacity or an empty effect region produces the
    // untouched source. The region guard also avoids evaluating expensive
    // artistic blend modes for pixels that the compositor must discard.
    if (opacity <= 0.0 || region <= 0.0) return sourceColor;
    float r = saturate(region);
    float3 blended;
    if (blendMode == 0)
    {
        // "Normal" fades the raw layer by the region factor itself. The gate
        // is applied exactly once, here, for every blend mode: effects pass
        // their full raw layer plus the shared region factor (depth validity
        // x Depth Range x effect presence) and never pre-fade their output.
        blended = lerp(sourceColor.rgb, rawColor.rgb, r) + fringeDelta * r;
    }
    else
    {
        // Artistic modes activate ONLY inside the effect's affected region;
        // outside it the blend degrades to the unmodified input.
        blended = EFX_Blend(sourceColor.rgb, rawColor.rgb, blendMode);
        blended = lerp(sourceColor.rgb, blended, r);
        blended += fringeDelta * r;
    }
    return float4(lerp(sourceColor.rgb, blended, saturate(opacity)), sourceColor.a);
}

// The shared debug contract (EFX_DebugOutput) lives in EchelonFX_Kernel.fxh:
// it renders the framework-mediated split-screen and depth-buffer diagnostic
// views and therefore depends on the framework's shared capture texture.

// Shared adaptive-work policy used by depth-based effects. The policy uses
// ReShade's documented `frametime` source (milliseconds for the last completed
// frame), not a GPU-only timer. Frame-time adaptation is opt-in and intentionally
// bounded: the shader cannot identify whether CPU, GPU, synchronization, or an
// external limiter caused a slow frame.
float EFX_FrameTimePressure(float frameTimeMs, float targetFrameTimeMs)
{
    float targetMs = max(targetFrameTimeMs, 1.0);
    float safeFrameMs = clamp(frameTimeMs, 0.0, targetMs * 4.0);
    // Start reducing work at 90% of the frame budget and reach full pressure at
    // 135%; smoothstep avoids a hard one-frame threshold discontinuity.
    return smoothstep(targetMs * 0.90, targetMs * 1.35, safeFrameMs);
}

// policy: 0=fixed; 1=spatial/detail-adaptive; 2=frame-time guard; 3=hybrid.
// complexity is supplied from data already needed by the effect (e.g. local
// depth range), avoiding a second analysis pass or extra analysis texture.
int EFX_AdaptiveSampleCount(int requestedCount, int minimumCount, int policy,
                            float complexity, float frameTimeMs,
                            float targetFrameTimeMs, float minimumBudgetRatio)
{
    int requested = max(requestedCount, 1);
    int minimum = clamp(minimumCount, 1, requested);
    // Keep the default path cheap and behaviorally identical: the default fixed
    // policy exits before frame-time/complexity math is executed.
    if (policy == 0) return requested;
    float count = (float)requested;

    if (policy == 1 || policy == 3)
        count = lerp((float)minimum, (float)requested, saturate(complexity));

    if (policy == 2 || policy == 3)
    {
        float floorRatio = clamp(minimumBudgetRatio, 0.25, 1.0);
        float floorCount = max((float)minimum, count * floorRatio);
        float pressure = EFX_FrameTimePressure(frameTimeMs, targetFrameTimeMs);
        count = lerp(count, floorCount, pressure);
    }

    return clamp((int)floor(count + 0.5), minimum, requested);
}

float EFX_AxisDepthAt(float4 axisDepths, int index)
{
    // Explicit scalar selection is supported by legacy HLSL profiles too.
    return (index == 0) ? axisDepths.x
         : (index == 1) ? axisDepths.y
         : (index == 2) ? axisDepths.z
         : axisDepths.w;
}

float EFX_QualityScale(int quality)
{
    // Common scale for sample radii, not a resource allocation/resolution control.
    return (quality == 0) ? 0.75  // Performance
         : (quality == 2) ? 1.25  // Quality
         : (quality == 3) ? 1.50  // Ultra
         : 1.0;                   // Balanced
}

// ===========================================================================
// Tier 1 cross-cutting foundations (shared photometric and filtering cores).
//
// The Common-side members of the Tier 1 foundation set: the edge-aware
// joint-bilateral upsample, the film-grain synthesis core, the neighborhood
// moments + guided-filter core and the exposure-metering core. The
// ray/screen-space members (the screen-space shadow march, the blue-noise
// rank/offset decorrelation, the bent-normal specular occlusion and the
// radial light-shaft occlusion) live in EchelonFX_RayTracing.fxh; the
// motion-consumer extensions live in EchelonFX_Motion.fxh. Together they are
// the shared machinery the Tier 2 per-effect upgrades consume.
//
// Every function in this block with shader-side callers is load-bearing
// Core API; the remaining zero-caller members are pinned Core API by the
// source contract (EFX_DepthRegion, EFX_GuidedCoefficients). The three
// former unwired members (the scalar bilateral upsample, the single-call
// guided filter and the metering adaptation step) were removed by the
// dead-code audit after their "removal fails validation" claim was
// disproved - they carried no validator pins and no callers.
//
// All helpers follow the suite fxc-safety policy: tex2Dlod-only fetches,
// positive if-guards instead of dynamic continues, every division guarded
// with max(denominator, EFX_EPSILON) or an explicit floor, SM3-safe math
// throughout, and no new textures (every core consumes caller-supplied
// samples plus the helpers this header already declares).
// ===========================================================================

// --- Edge-aware joint-bilateral upsample core --------------------------------
//
// The half/quarter-res payload -> full-res lift shared by every effect that
// renders its estimate at reduced resolution (the tile-statistics and
// reduced-res lighting effects the Tier 2 work introduces). The joint
// bilateral form of the FidelityFX denoiser/SSSR lineage: the four coarse
// texels around the receiver carry bilinear footprint weights scaled by
// their depth agreement with the receiver's full-resolution depth, so a
// silhouette edge inherits the payload of the coarse texel whose depth
// actually matches the receiver instead of the geometric average (which
// would blur the payload across the edge). The depth-agreement weight law
// is the suite's scale-invariant relative form (the temporal history
// resample's convention): the weight falls to exp2(-1) when the depths
// differ by depthThreshold relative units, so one threshold meaning holds
// at every depth.

// The shared depth-agreement weight of one coarse texel against the
// receiving full-res depth. Exposed so the RGB and scalar cores (and any
// per-effect composite) share exactly one weight law.
// contract-required: Tier 1 pinned Core API - the Tier 2 reduced-resolution
// effects consume this; removal would silently break the planned opt-in wiring.
float EFX_Upsample_DepthWeight(float coarseDepth, float receiverDepth, float depthThreshold)
{
    float depthScale = max(receiverDepth, 1.0e-3);
    return exp2(-abs(coarseDepth - receiverDepth) / depthScale / max(depthThreshold, 1.0e-4));
}

// RGB form. coarsePoint is the point-sampled coarse payload;
// coarseTexel is one coarse texel's UV size (1/coarse resolution).
// A weight sum below the support floor means no coarse texel agrees with
// the receiver (a resolution-level disocclusion): the strongest tap wins
// instead of a normalized blend, so the payload stays sourced rather than
// averaged toward zero.
// contract-required: Tier 1 pinned Core API - the Tier 2 reduced-resolution
// effects consume this; removal would silently break the planned opt-in wiring.
float3 EFX_BilateralUpsample(float2 uv, float receiverDepth, sampler2D coarsePoint,
                             float2 coarseTexel, float depthThreshold)
{
    // Position inside the coarse texel grid, expressed on the half-texel
    // lattice so floor lands on the lower coarse texel index and frac holds
    // the bilinear footprint.
    float2 texelUV = uv / max(coarseTexel, EFX_EPSILON.xx) - 0.5;
    float2 lower = floor(texelUV);
    float2 fracPart = frac(texelUV);
    float2 center00 = (lower + 0.5) * coarseTexel;
    float2 uv00 = EFX_ClampUV(center00);
    float2 uv10 = EFX_ClampUV(center00 + float2(coarseTexel.x, 0.0));
    float2 uv01 = EFX_ClampUV(center00 + float2(0.0, coarseTexel.y));
    float2 uv11 = EFX_ClampUV(center00 + coarseTexel);
    float4 c00 = tex2Dlod(coarsePoint, float4(uv00, 0.0, 0.0));
    float4 c10 = tex2Dlod(coarsePoint, float4(uv10, 0.0, 0.0));
    float4 c01 = tex2Dlod(coarsePoint, float4(uv01, 0.0, 0.0));
    float4 c11 = tex2Dlod(coarsePoint, float4(uv11, 0.0, 0.0));
    float4 weights = float4((1.0 - fracPart.x) * (1.0 - fracPart.y),
                            fracPart.x * (1.0 - fracPart.y),
                            (1.0 - fracPart.x) * fracPart.y,
                            fracPart.x * fracPart.y)
        * float4(EFX_Upsample_DepthWeight(EFX_SampleDepth(uv00), receiverDepth, depthThreshold),
                 EFX_Upsample_DepthWeight(EFX_SampleDepth(uv10), receiverDepth, depthThreshold),
                 EFX_Upsample_DepthWeight(EFX_SampleDepth(uv01), receiverDepth, depthThreshold),
                 EFX_Upsample_DepthWeight(EFX_SampleDepth(uv11), receiverDepth, depthThreshold));
    float weightSum = dot(weights, 1.0);
    if (weightSum >= 1.0e-4)
        return (c00.rgb * weights.x + c10.rgb * weights.y
              + c01.rgb * weights.z + c11.rgb * weights.w) / weightSum;
    // Disocclusion fallback: the strongest tap wins (never a zero payload).
    // The >= chain is a deterministic argmax: ties resolve toward the
    // earlier tap, so the selection is order-stable across drivers.
    if (weights.y >= weights.x && weights.y >= weights.z && weights.y >= weights.w)
        return c10.rgb;
    if (weights.z >= weights.x && weights.z >= weights.y && weights.z >= weights.w)
        return c01.rgb;
    if (weights.w >= weights.x && weights.w >= weights.y && weights.w >= weights.z)
        return c11.rgb;
    return c00.rgb;
}


// --- Film-grain synthesis core -------------------------------------------------
//
// The film-grain primitives the Tier 2 look stages (the Color Tone film-look
// family, the Adaptive Lens emulsion responses) and the framework's global
// Film Grain group consume: a temporally stable value-noise grain cell (no
// frame-varying term - the same stability policy the Debanding & Dithering
// stage enforces), a luminance response shaped by the film emulsion's exposure
// model (grain strongest around the exposure's middle-gray anchor, fading into
// the clear negative's deep shadows and the dye-density-compressed highlights),
// per-channel decorrelation mixing, and the ported implementation family
// (Digital Sensor, Energy Conservative, Rotated Perlin, Gaussian Multiplicative,
// Density Perlin, Quantized Halide, Simplex Gradient) that the shared
// "Implementation" selector routes to. Every implementation consumes the same
// six shared controls (Amount, Size, Anchor, Shadow Reach, Highlight Reach,
// Color Decorrelation), so the emulsion response below is the universal
// luminance window and the lattice helpers are the universal size mechanism.

// The film emulsion's luminance response for one luma value: a smooth band
// around the anchor between the shadow fade-in and the highlight fade-out.
// Reach-0 exact disable (the EFX_ToneGate contract): reach 0 opens that side's
// gate EXACTLY ("0 keeps full grain to pure black / through pure white") -
// the colliding smoothstep edges would otherwise divide by zero in the HLSL
// lowering (grain vanishing below the anchor, NaN exactly at it).
// contract-required: Tier 1 pinned Core API - the Tier 2 look stages consume
// this; removal would silently break the planned opt-in wiring.
float EFX_Grain_Response(float luma, float anchor, float shadowReach, float highlightReach)
{
    float shadowGate = (shadowReach <= 0.0) ? 1.0 : smoothstep(anchor - shadowReach, anchor, luma);
    float highlightGate = (highlightReach <= 0.0) ? 1.0 : 1.0 - smoothstep(anchor, anchor + highlightReach, luma);
    return shadowGate * highlightGate;
}

// One grain-noise evaluation at a caller-chosen grain size: a bilinearly
// smoothed value-noise cell on the grain lattice (large grain sizes stay
// smooth-edged, no cell blocks), centered at zero (additive perturbation,
// no DC shift). cellShift decorrelates independent evaluations by moving
// the lattice origin - integer-valued shifts produce uncorrelated cells.
// contract-required: Tier 1 pinned Core API - the Tier 2 look stages consume
// this; removal would silently break the planned opt-in wiring.
float EFX_Grain_Cell(float2 pixelPos, float grainSize, float2 cellShift)
{
    float2 lattice = max(float2(grainSize, grainSize), float2(0.25, 0.25));
    float2 p = pixelPos / lattice + cellShift;
    float2 base = floor(p);
    float2 f = frac(p);
    float v00 = EFX_Deband_Hash12(base);
    float v10 = EFX_Deband_Hash12(base + float2(1.0, 0.0));
    float v01 = EFX_Deband_Hash12(base + float2(0.0, 1.0));
    float v11 = EFX_Deband_Hash12(base + float2(1.0, 1.0));
    // The smoothstep fade of the bilinear cell blend ('smooth' itself is an
    // HLSL interpolation-modifier keyword and cannot name a variable).
    float2 smoothW = f * f * (3.0 - 2.0 * f);
    float value = lerp(lerp(v00, v10, smoothW.x), lerp(v01, v11, smoothW.x), smoothW.y);
    return value - 0.5;
}

// The synthesis core: channel-decorrelated, size-scaled, luminance-shaped
// grain for one pixel. amount scales the final perturbation (0 = no
// signal); channelDecorrelation mixes between the monochrome (fully
// correlated, classic silver-halide) grain and independent per-channel
// cells (dye-layer grain). Cost note for Tier 2 wiring: the four-corner
// hash is evaluated four times (monochrome + three decorrelated channels),
// 16 hash evaluations per pixel - a per-effect amount gate (amount <= 0
// bypasses before any hash) keeps the cost off disabled configurations.
// contract-required: Tier 1 pinned Core API - the Tier 2 look stages consume
// this; removal would silently break the planned opt-in wiring.
float3 EFX_Grain_Synthesize(float2 pixelPos, float3 color, float amount, float grainSize,
                            float anchor, float shadowReach, float highlightReach,
                            float channelDecorrelation)
{
    float luma = EFX_Luma(color);
    float response = EFX_Grain_Response(luma, anchor, shadowReach, highlightReach) * amount;
    if (response <= 0.0)
        return 0.0.xxx;
    float decorrelation = saturate(channelDecorrelation);
    float mono = EFX_Grain_Cell(pixelPos, grainSize, float2(0.0, 0.0));
    float r = lerp(mono, EFX_Grain_Cell(pixelPos, grainSize, float2(13.0, 71.0)), decorrelation);
    float g = lerp(mono, EFX_Grain_Cell(pixelPos, grainSize, float2(103.0, 7.0)), decorrelation);
    float b = lerp(mono, EFX_Grain_Cell(pixelPos, grainSize, float2(29.0, 163.0)), decorrelation);
    return float3(r, g, b) * response;
}

// Box-Muller transform: two uniform draws in (0,1] to one gaussian pair
// (zero mean, unit variance). u.x is floored so log() never sees zero.
float2 EFX_Grain_Gaussian2(float2 u)
{
    u.x = max(u.x, 1.0e-6);
    float r = sqrt(-2.0 * log(u.x));
    float sinA, cosA;
    sincos(6.283185307 * u.y, sinA, cosA);
    return r * float2(cosA, sinA);
}

// Quasi-HDR wrap used by the Digital Sensor implementation: a Reinhard-style
// Reinhard-inverse compressible range around a fixed white point - noise is
// added in the compressed domain so highlights roll off instead of clipping.
static const float EFX_GRAIN_QUASI_WHITE = 15.0;
float3 EFX_Grain_ToQuasiHDR(float3 c)
{
    float w = 1.0 + 1.0 / (1.0e-6 + EFX_GRAIN_QUASI_WHITE);
    return c / max(w - c, 1.0e-5);
}
float3 EFX_Grain_FromQuasiHDR(float3 c)
{
    float w = 1.0 + 1.0 / (1.0e-6 + EFX_GRAIN_QUASI_WHITE);
    return w * c / max(1.0 + c, 1.0e-5);
}

// Pure-math 3D Perlin noise: gradient noise from the sin/fract hash
// family, no permutation texture. Range approximately [-0.9, 0.9], smooth
// C2 field. The three z layers act as independent fields for per-channel
// decorrelation.
float4 EFX_Grain_Rnm(float2 tc)
{
    float noise = sin(dot(tc, float2(12.9898, 78.233))) * 43758.5453;
    return float4(frac(noise) * 2.0 - 1.0,
                  frac(noise * 1.2154) * 2.0 - 1.0,
                  frac(noise * 1.3453) * 2.0 - 1.0,
                  frac(noise * 1.3647) * 2.0 - 1.0);
}
float EFX_Grain_Perlin3D(float3 p)
{
    const float permUnit = 1.0 / 256.0;
    const float permHalf = 0.5 / 256.0;
    float3 pi = permUnit * floor(p) + permHalf;
    float3 pf = frac(p);
    float perm00 = EFX_Grain_Rnm(pi.xy).a;
    float3 grad000 = EFX_Grain_Rnm(float2(perm00, pi.z)).rgb * 4.0 - 1.0;
    float3 grad100 = EFX_Grain_Rnm(float2(EFX_Grain_Rnm(pi.xy + float2(permUnit, 0.0)).a, pi.z)).rgb * 4.0 - 1.0;
    float3 grad010 = EFX_Grain_Rnm(float2(EFX_Grain_Rnm(pi.xy + float2(0.0, permUnit)).a, pi.z)).rgb * 4.0 - 1.0;
    float3 grad110 = EFX_Grain_Rnm(float2(EFX_Grain_Rnm(pi.xy + float2(permUnit, permUnit)).a, pi.z)).rgb * 4.0 - 1.0;
    float3 grad001 = EFX_Grain_Rnm(float2(perm00, pi.z + permUnit)).rgb * 4.0 - 1.0;
    float3 grad101 = EFX_Grain_Rnm(float2(EFX_Grain_Rnm(pi.xy + float2(permUnit, 0.0)).a, pi.z + permUnit)).rgb * 4.0 - 1.0;
    float3 grad011 = EFX_Grain_Rnm(float2(EFX_Grain_Rnm(pi.xy + float2(0.0, permUnit)).a, pi.z + permUnit)).rgb * 4.0 - 1.0;
    float3 grad111 = EFX_Grain_Rnm(float2(EFX_Grain_Rnm(pi.xy + float2(permUnit, permUnit)).a, pi.z + permUnit)).rgb * 4.0 - 1.0;
    float n000 = dot(grad000, pf - float3(0.0, 0.0, 0.0));
    float n100 = dot(grad100, pf - float3(1.0, 0.0, 0.0));
    float n010 = dot(grad010, pf - float3(0.0, 1.0, 0.0));
    float n110 = dot(grad110, pf - float3(1.0, 1.0, 0.0));
    float n001 = dot(grad001, pf - float3(0.0, 0.0, 1.0));
    float n101 = dot(grad101, pf - float3(1.0, 0.0, 1.0));
    float n011 = dot(grad011, pf - float3(0.0, 1.0, 1.0));
    float n111 = dot(grad111, pf - float3(1.0, 1.0, 1.0));
    float fadeX = pf.x * pf.x * pf.x * (pf.x * (pf.x * 6.0 - 15.0) + 10.0);
    float fadeY = pf.y * pf.y * pf.y * (pf.y * (pf.y * 6.0 - 15.0) + 10.0);
    float fadeZ = pf.z * pf.z * pf.z * (pf.z * (pf.z * 6.0 - 15.0) + 10.0);
    float4 nx = lerp(float4(n000, n100, n010, n110), float4(n001, n101, n011, n111), fadeZ);
    float2 nxy = lerp(nx.xy, nx.zw, fadeY);
    return lerp(nxy.x, nxy.y, fadeX);
}

// 2D simplex gradient noise, realized as a proper Gustavson-form simplex
// field: hashed per-corner gradients on the triangular lattice. Range
// approximately [-1, 1], zero mean.
float EFX_Grain_Simplex2(float2 p)
{
    const float F2 = 0.3660254037844386;  // (sqrt(3) - 1) / 2
    const float G2 = 0.21132486540518713; // (3 - sqrt(3)) / 6
    float s = (p.x + p.y) * F2;
    float2 i = floor(p + float2(s, s));
    float t = (i.x + i.y) * G2;
    float2 d0 = p - (i - float2(t, t));
    float2 corner1 = (d0.x > d0.y) ? float2(1.0, 0.0) : float2(0.0, 1.0);
    float2 d1 = d0 - corner1 + float2(G2, G2);
    float2 d2 = d0 - float2(1.0, 1.0) + float2(2.0 * G2, 2.0 * G2);
    float h0 = EFX_Deband_Hash12(i) * 6.283185307;
    float h1 = EFX_Deband_Hash12(i + corner1) * 6.283185307;
    float h2 = EFX_Deband_Hash12(i + float2(1.0, 1.0)) * 6.283185307;
    float t0 = max(0.5 - dot(d0, d0), 0.0);
    float t1 = max(0.5 - dot(d1, d1), 0.0);
    float t2 = max(0.5 - dot(d2, d2), 0.0);
    float n0 = t0 * t0;
    float n1 = t1 * t1;
    float n2 = t2 * t2;
    n0 = n0 * n0 * dot(d0, float2(cos(h0), sin(h0)));
    n1 = n1 * n1 * dot(d1, float2(cos(h1), sin(h1)));
    n2 = n2 * n2 * dot(d2, float2(cos(h2), sin(h2)));
    return 70.0 * (n0 + n1 + n2);
}

// Aspect-corrected rotating coordinate: the pixel-space lattice rotated by
// `angle` about the screen center, returned in pixel space so the caller's
// grain-size division stays uniform.
float2 EFX_Grain_CoordRot(float2 pixelPos, float angle)
{
    // Float aspect ratio: the macro pair are integer literals, so the
    // un-cast division truncated to 1 on every landscape display and to 0 on
    // portrait (a division by zero below).
    const float aspect = (float)BUFFER_WIDTH / (float)BUFFER_HEIGHT;
    float2 centered = (pixelPos / float2(BUFFER_WIDTH, BUFFER_HEIGHT) * 2.0 - 1.0)
                    * float2(aspect, 1.0);
    float sinA, cosA;
    sincos(angle, sinA, cosA);
    float2 rot = float2(centered.x * cosA - centered.y * sinA,
                        centered.y * cosA + centered.x * sinA);
    return (float2(rot.x / aspect, rot.y) * 0.5 + 0.5)
         * float2(BUFFER_WIDTH, BUFFER_HEIGHT);
}

// The unified grain dispatcher of the shared Film Grain group. Returns the
// grain DELTA for one pixel (add to the color); zero when the implementation
// is None or the amount is zero, so disabled configurations cost nothing.
// Every implementation consumes the same six shared controls:
//  - amount         : strength (magnitude / gain deviation / quantization coarseness per lineage)
//  - grainSize      : grain cell size in pixels (the lattice divisor)
//  - anchor/reaches : the emulsion luminance response window (EFX_Grain_Response)
//  - decorrelation  : monochrome silver-halide grain to independent per-channel dye layers
//  - timerSeconds   : temporal salt; the suite's stability policy keeps every
//                     field temporally stable except the Rotated Perlin drift
//                     (its slow continuous rotation is the lineage's signature).
float3 EFX_Grain_Apply(float2 pixelPos, float3 color, int implementation, float amount, float grainSize,
                       float anchor, float shadowReach, float highlightReach,
                       float decorrelation, float timerSeconds)
{
    if (implementation <= 0 || amount <= 0.0)
        return 0.0.xxx;
    float a = saturate(amount);
    float size = max(grainSize, 0.25);
    float decorr = saturate(decorrelation);
    float luma = EFX_Luma(color);
    float response = EFX_Grain_Response(luma, anchor, shadowReach, highlightReach);
    if (response <= 0.0)
        return 0.0.xxx;

    // 1. Emulsion: the pinned native core (temporally stable value-noise cells).
    if (implementation == 1)
        return EFX_Grain_Synthesize(pixelPos, color, a, size, anchor, shadowReach, highlightReach, decorr);

    if (implementation == 2)
    {
        // 2. Digital Sensor: Box-Muller gaussian sensor noise added inside
        //    the quasi-HDR round trip, in linear light.
        float2 cell = floor(pixelPos / size);
        float2 gaussMono = EFX_Grain_Gaussian2(float2(EFX_Deband_Hash12(cell), EFX_Deband_Hash12(cell + float2(19.0, 47.0))));
        float3 n = gaussMono.x.xxx;
        if (decorr > 0.0)
        {
            float nR = EFX_Grain_Gaussian2(float2(EFX_Deband_Hash12(cell + float2(13.0, 71.0)), EFX_Deband_Hash12(cell + float2(71.0, 13.0)))).x;
            float nG = EFX_Grain_Gaussian2(float2(EFX_Deband_Hash12(cell + float2(103.0, 7.0)), EFX_Deband_Hash12(cell + float2(7.0, 103.0)))).x;
            float nB = EFX_Grain_Gaussian2(float2(EFX_Deband_Hash12(cell + float2(29.0, 163.0)), EFX_Deband_Hash12(cell + float2(163.0, 29.0)))).x;
            n = lerp(n, float3(nR, nG, nB), decorr);
        }
        float3 linBase = EFX_ToLinearHDR(max(color, 0.0));
        float3 hdr = EFX_Grain_ToQuasiHDR(linBase);
        // The noise enters the compressed domain; the delta is taken against
        // the round-trip base so the SDR path is unchanged (the round trip is
        // the identity below the compressible white point) while an HDR
        // channel at or beyond that white point (scRGB/PQ linear values, where
        // the inverse saturates at the white point) passes through with the
        // noise instead of being clamped down to it.
        float3 linNoisy = linBase + (EFX_Grain_FromQuasiHDR(hdr + n * (a * a * 0.35)) - EFX_Grain_FromQuasiHDR(hdr));
        return EFX_FromLinearHDR(linNoisy) - color;
    }

    if (implementation == 3)
    {
        // 3. Energy Conservative: gamma-shaped white noise re-centered to
        //    zero mean - bright and dark excursions balance after the display
        //    transform, so the grain adds no net energy.
        float2 cell = floor(pixelPos / size);
        float3 noise = float3(EFX_Deband_Hash12(cell + float2(3.0, 17.0)),
                              EFX_Deband_Hash12(cell + float2(103.0, 7.0)),
                              EFX_Deband_Hash12(cell + float2(29.0, 163.0)));
        noise = lerp(noise.r.xxx, noise, decorr);
        // Zero mean: E[u^2.2] over u ~ U[0,1] is 1/3.2, so the re-centering
        // constant is 1/3.2 (the former 0.5 injected a -0.1875 DC darkening
        // scaled by amount and response).
        return (pow(noise, 2.2) - (1.0 / 3.2)) * (a * response);
    }

    if (implementation == 4)
    {
        // 4. Rotated Perlin: three independently rotated 3D Perlin fields
        //    (monochrome core + per-channel rotation offsets) with a slow
        //    continuous drift as the temporal signature.
        float3 rotOffset = float3(1.425, 3.892, 5.835);
        float angle = timerSeconds * 0.35;
        float nR = EFX_Grain_Perlin3D(float3(EFX_Grain_CoordRot(pixelPos, angle + rotOffset.x) / size, 0.0));
        float3 noise = nR.xxx;
        if (decorr > 0.0)
        {
            float nG = EFX_Grain_Perlin3D(float3(EFX_Grain_CoordRot(pixelPos, angle + rotOffset.y) / size, 1.0));
            float nB = EFX_Grain_Perlin3D(float3(EFX_Grain_CoordRot(pixelPos, angle + rotOffset.z) / size, 2.0));
            noise = float3(nR, lerp(nR, nG, decorr), lerp(nR, nB, decorr));
        }
        return noise * (a * 0.5 * response);
    }

    if (implementation == 5)
    {
        // 5. Gaussian Multiplicative: a Box-Muller gaussian gain around 1.0 -
        //    the grain modulates the local exposure instead of adding light.
        //    The distribution spread follows Amount, so the slider collapses
        //    smoothly back to no-op at zero.
        float2 cell = floor(pixelPos / size);
        float gaussMono = EFX_Grain_Gaussian2(float2(EFX_Deband_Hash12(cell), EFX_Deband_Hash12(cell + float2(53.0, 91.0)))).x;
        float3 g = gaussMono.xxx;
        if (decorr > 0.0)
        {
            float gR = EFX_Grain_Gaussian2(float2(EFX_Deband_Hash12(cell + float2(13.0, 71.0)), EFX_Deband_Hash12(cell + float2(71.0, 13.0)))).x;
            float gG = EFX_Grain_Gaussian2(float2(EFX_Deband_Hash12(cell + float2(103.0, 7.0)), EFX_Deband_Hash12(cell + float2(7.0, 103.0)))).x;
            float gB = EFX_Grain_Gaussian2(float2(EFX_Deband_Hash12(cell + float2(29.0, 163.0)), EFX_Deband_Hash12(cell + float2(163.0, 29.0)))).x;
            g = lerp(g, float3(gR, gG, gB), decorr);
        }
        // The lerp factor is saturated so the gain stays inside [1 - a, 1 + a]
        // (the former unclamped form reduced to gain = 1 - 2 a^2 g: negative -
        // inverted pixels - for 31% of the frame at Amount 1.0).
        float3 gain = lerp((1.0 + a).xxx, (1.0 - a).xxx, saturate(0.5 + g * a));
        return color * ((gain - 1.0) * response);
    }

    if (implementation == 6)
    {
        // 6. Density Perlin: z-layered smooth Perlin, mildly density-shaped
        //    toward sparse excursions, and the highlight negative-noise trick
        //    (positive grain clips away in near-white regions, so the
        //    surviving grain flips negative there).
        float2 pp = pixelPos / size;
        float3 noise = float3(EFX_Grain_Perlin3D(float3(pp, 1.0)),
                              EFX_Grain_Perlin3D(float3(pp, 2.0)),
                              EFX_Grain_Perlin3D(float3(pp, 3.0)));
        noise = lerp(noise.r.xxx, noise, decorr);
        noise = pow(abs(noise), 1.3) * sign(noise);
        float highlight = smoothstep(0.6, 1.0, luma);
        noise = lerp(noise, -abs(noise) * 0.5, highlight * 0.5);
        return noise * (a * 0.7 * response);
    }

    if (implementation == 7)
    {
        // 7. Quantized Halide: stochastic quantization - uniform noise
        //    injected immediately before the level floor, so the grain lives
        //    in the quantization error itself (organic sensor-cluster
        //    character; Amount drives the level count).
        float levels = 1.0 + 0.5 * (1.0 + pow(1.0 - a, 2.0) * 255.0);
        float2 cell = floor(pixelPos / max(size, 1.0));
        float nMono = EFX_Deband_Hash12(cell);
        float3 noise = float3(lerp(nMono, EFX_Deband_Hash12(cell + float2(13.0, 71.0)), decorr),
                              lerp(nMono, EFX_Deband_Hash12(cell + float2(103.0, 7.0)), decorr),
                              lerp(nMono, EFX_Deband_Hash12(cell + float2(29.0, 163.0)), decorr));
        float3 quantized = floor(EFX_ToLinearHDR(max(color, 0.0)) * levels + noise) / levels;
        float3 outColor = EFX_FromLinearHDR(max(quantized, 0.0));
        return (outColor - color) * response;
    }

    if (implementation == 9)
    {
        // 9. Correlated Grain: a normalized 3x3-style spatial mix with a
        // shared monochrome core and correlated RGB dye offsets. The channel
        // matrix is strongest at low decorrelation and converges toward the
        // independent dye channels as decorrelation approaches 1.
        float2 pp = pixelPos / size;
        float c = EFX_Grain_Cell(pixelPos, size, float2(0.0, 0.0));
        float n = EFX_Grain_Cell(pixelPos, size, float2(0.0, -1.0));
        float s = EFX_Grain_Cell(pixelPos, size, float2(0.0,  1.0));
        float e = EFX_Grain_Cell(pixelPos, size, float2( 1.0, 0.0));
        float w = EFX_Grain_Cell(pixelPos, size, float2(-1.0, 0.0));
        float spatial = (c * 4.0 + n + s + e + w) / 8.0;
        float rNoise = lerp(spatial, lerp(spatial, c + (e - w) * 0.35, decorr), decorr);
        float gNoise = lerp(spatial, lerp(spatial, c + (n - s) * 0.35, decorr), decorr);
        float bNoise = lerp(spatial, lerp(spatial, c + (n - e) * 0.35, decorr), decorr);
        return float3(rNoise, gNoise, bNoise) * (a * 0.65 * response);
    }

    // 8. Simplex Gradient: gradient-noise grain applied through the
    //    per-channel anti-clip guard min(color, 1-color) - the grain
    //    vanishes at pure black and pure white regardless of the window.
    float2 pp = pixelPos / size;
    float nMono = EFX_Grain_Simplex2(pp);
    float3 noise = float3(lerp(nMono, EFX_Grain_Simplex2(pp + float2(13.7, 71.3)), decorr),
                          lerp(nMono, EFX_Grain_Simplex2(pp + float2(103.1, 7.9)), decorr),
                          lerp(nMono, EFX_Grain_Simplex2(pp + float2(29.3, 163.7)), decorr));
    return noise * (min(saturate(color), 1.0 - saturate(color)) * (a * 4.0 * response));
}

// --- Neighborhood moments + guided-filter core ---------------------------------
//
// The shared statistics machinery: the 3x3 RGB moments (first/second moment
// with the extremes) the variance-moments history clamp and the denoiser
// family consume, and the guided-filter local linear model (the edge-aware
// ridge regression of the guided-image-filtering lineage) the Tier 2
// edge-preserving smoothing stages consume.

// First/second moments and the extremes of the 3x3 neighborhood of an RGB
// payload in one pass (nine tex2Dlod fetches, positive if-guards instead of
// dynamic continues). variance is the unbiased-by-center second central
// moment (E[x^2] - mean^2, floored at zero per channel); lo/hi are the
// neighborhood extremes (the padded-range clamp's box bounds).
// contract-required: Tier 1 pinned Core API - the Tier 2 denoiser and clamp
// stages consume this; removal would silently break the planned opt-in wiring.
void EFX_NeighborhoodMoments(sampler2D source, float2 uv,
                             out float3 mean, out float3 variance,
                             out float3 lo, out float3 hi)
{
    float2 px = ReShade::PixelSize;
    float3 m1 = 0.0.xxx;
    float3 m2 = 0.0.xxx;
    lo = 1.0e9.xxx;
    hi = -1.0e9.xxx;
    [unroll]
    for (int y = -1; y <= 1; ++y)
    {
        [unroll]
        for (int x = -1; x <= 1; ++x)
        {
            float2 sampleUV = EFX_ClampUV(uv + float2(x, y) * px);
            float3 s = tex2Dlod(source, float4(sampleUV, 0.0, 0.0)).rgb;
            m1 += s;
            m2 += s * s;
            lo = min(lo, s);
            hi = max(hi, s);
        }
    }
    mean = m1 * (1.0 / 9.0);
    variance = max(m2 * (1.0 / 9.0) - mean * mean, 0.0.xxx);
}

// The shared neighborhood-moments output clamp (the denoiser family's
// "Moment Output Clamp" Tier 2 guard, consolidated here so the single-pass
// SpatialDenoiser and the multi-pass AtrousDenoiser share one
// implementation): the value is clamped into the source's own pixel-spaced
// 3x3 box (the EFX_NeighborhoodMoments per-channel extremes, widened by the
// dial-scaled 25%-per-unit pad), so a filtered result cannot push a pixel
// past the signal its neighborhood actually carries. clampStrength 0 keeps
// the input untouched; callers gate the call on their own strength/neutral
// folds (the clamp reads nine backbuffer texels, so a disabled dial must
// never reach this helper).
float3 EFX_MomentClampBox(float2 uv, float3 value, float clampStrength)
{
    float3 momentsMean, momentsVar, momentsLo, momentsHi;
    EFX_NeighborhoodMoments(ReShade::BackBuffer, uv, momentsMean, momentsVar, momentsLo, momentsHi);
    float3 momentsRange = max(momentsHi - momentsLo, 0.0.xxx);
    float3 momentsPad = momentsRange * (clampStrength * 0.25);
    return clamp(value, momentsLo - momentsPad, momentsHi + momentsPad);
}

// The guided-filter local linear model's closed-form ridge-regression
// coefficients over one guidance/target channel pair: I ~ a * I_guide + b
// fitted by the guidance variance and the guidance/target covariance, with
// epsilon as the ridge floor (larger epsilon smooths harder, smaller
// preserves more target detail).
// contract-required: Tier 1 pinned Core API - the Tier 2 edge-preserving
// smoothing stages consume this; removal would silently break the planned
// opt-in wiring.
void EFX_GuidedCoefficients(float meanGuide, float meanTarget, float covarianceGT,
                            float varianceGuide, float epsilon, out float a, out float b)
{
    float denom = max(varianceGuide, 0.0) + max(epsilon, EFX_EPSILON);
    a = covarianceGT / denom;
    b = meanTarget - a * meanGuide;
}


// --- Exposure metering core ------------------------------------------------------
//
// The photometric pieces every metering stage shares: the log-space scene
// key (the 18%-anchor space exposure adaptation integrates in), the
// asymmetric exponential adaptation (the eye-integration form - bright
// scenes adapt on the bright rate, dark scenes on the dark rate, so a cut
// neither blinds nor strobes), the key-to-stops and stops-to-exposure
// solves, and the highlight/shadow percentile band weights the split
// metering stages consume. Pure math on caller-collected luma statistics:
// the metering grid itself (its texture, resolution and sample ladder) is
// per-effect work, so no texture policy rides on this core.

// Perceptual (log2) scene key for one luma value, anchored at 18% middle
// gray (0 = the anchor; +1 = one stop brighter).
// contract-required: Tier 1 pinned Core API - the Tier 2 metering stages
// consume this; removal would silently break the planned opt-in wiring.
float EFX_Meter_LogKey(float luma)
{
    return log2(max(luma, EFX_EPSILON)) - log2(0.18);
}


// The key-to-stops and stops-to-exposure solves: how many stops the current
// key sits from the anchor target, and the linear exposure multiplier that
// moves it there (exposure = 2^stops).
// contract-required: Tier 1 pinned Core API - the Tier 2 metering stages
// consume this; removal would silently break the planned opt-in wiring.
float EFX_Meter_KeyToStops(float targetKey, float currentKey)
{
    return targetKey - currentKey;
}

// The linear exposure multiplier that moves the current key to the anchor
// target (exposure = 2^stops; the paired solve of EFX_Meter_KeyToStops).
// contract-required: Tier 1 pinned Core API - the Tier 2 metering stages
// consume this; removal would silently break the planned opt-in wiring.
float EFX_Meter_StopsToExposure(float stops)
{
    return exp2(stops);
}

// The split-metering band weights: smooth one-sided soft bands above
// (highlight) and below (shadow) an anchor. The ramp rises from the anchor
// to anchor + reach; everything beyond the reach carries full weight and
// everything on the anchor's other side carries none (a soft threshold, not
// a percentile band). The anchor and reach are in the caller's luma units -
// the HDR metering passes linear-luma constants.
// contract-required: Tier 1 pinned Core API - the Tier 2 metering stages
// consume this; removal would silently break the planned opt-in wiring.
float EFX_Meter_HighlightBand(float luma, float anchor, float reach)
{
    return smoothstep(anchor, anchor + max(reach, 0.0), luma);
}

// The shadow-side counterpart of the highlight band (samples below the
// anchor's shadow reach carry weight).
// contract-required: Tier 1 pinned Core API - the Tier 2 metering stages
// consume this; removal would silently break the planned opt-in wiring.
float EFX_Meter_ShadowBand(float luma, float anchor, float reach)
{
    return 1.0 - smoothstep(anchor - max(reach, 0.0), anchor, luma);
}

// ===========================================================================
// Volumetric particle subsystems (folded here from the former standalone
// EchelonFX_VolumetricCore.fxh).
//
// These are the reusable view-space, world-space, scene lighting, luminance,
// depth, wind, Beer-Lambert and color primitives every volumetric-particle
// effect (Volumetric Dust today, any future volumetric-particle effect)
// consumes. They are intentionally stateless: every helper is a pure
// function of its inputs, so the effect files retain their UI uniforms and
// per-effect tuning while the mathematical core stays in one place.
//
// The view-space contract (EFX_RT_TangentPair / EFX_RT_ViewPos /
// EFX_RT_ViewToUV) and the centralized Positioning Space subsystem built on
// it (the EFX_Spatial_ family: the three-space selector, the world-anchored
// motion compensation and the bounded anchor integration) live in
// EchelonFX_RayTracing.fxh; effect files include both headers and call
// EFX_RT_* / EFX_Spatial_* directly for view-space reconstruction and
// positioning.
//
// Production features:
//   - Noise / hashing   - 3D value noise, FBM, curl-style domain warp.
//   - Luminance         - tone-mapped luma + scene-luminance adaptation.
//   - Lighting          - brightness gate, light response, HG phase.
//   - Depth             - depth ratio, atmospheric fade, depth-anchored phase.
//   - Wind / motion     - depth-anchored wind + mote float motion.
//   - Beer-Lambert      - the closed-form extinction term, per-step
//     transmittance + midpoint rule.
//   - Color             - ambient ring + layered ambient estimate, the shared
//     scattering tint, color post-process, preset resolver.
//   - World-space       - superseded by the centralized Positioning Space
//     subsystem (the EFX_Spatial_ family in EchelonFX_RayTracing.fxh, built
//     on the view-space reconstruction contract in the same header): the
//     three-space selector, the world-anchored motion compensation (now with
//     the frame-tag/epoch freshness, the sub-pixel ease-in and the far-field
//     damping) and the bounded anchor integration live there.
//
// Every helper follows the same fxc-safe policy the rest of the suite
// enforces: tex2Dlod-only fetches, [loop]-bounded variable counts, positive
// if-guards instead of dynamic continues, every division guarded with
// max(denominator, EFX_EPSILON).
// ===========================================================================

// --- Noise / hashing subsystem ------------------------------------------------

// Hash31: 1D -> scalar hash in [0,1).
float EFX_VCore_Hash31(float n)
{
    return frac(sin(n) * 43758.5453);
}

// Hash33: 3D -> 3-vector hash in [0,1)^3 (Dave Hoskins' hash, SM3-safe).
float3 EFX_VCore_Hash33(float3 p)
{
    p = float3(
        dot(p, float3(127.1, 311.7, 74.7)),
        dot(p, float3(269.5, 183.3, 246.1)),
        dot(p, float3(113.5, 271.9, 124.6)));
    return frac(sin(p) * 43758.5453);
}

// ValueNoise3: trilinear-blended 3D value noise in [0,1).
float EFX_VCore_ValueNoise3(float3 p)
{
    float3 i = floor(p);
    float3 f = frac(p);
    f = f * f * (3.0 - 2.0 * f);
    float n000 = EFX_VCore_Hash31(dot(i + float3(0,0,0), float3(1,57,113)));
    float n100 = EFX_VCore_Hash31(dot(i + float3(1,0,0), float3(1,57,113)));
    float n010 = EFX_VCore_Hash31(dot(i + float3(0,1,0), float3(1,57,113)));
    float n110 = EFX_VCore_Hash31(dot(i + float3(1,1,0), float3(1,57,113)));
    float n001 = EFX_VCore_Hash31(dot(i + float3(0,0,1), float3(1,57,113)));
    float n101 = EFX_VCore_Hash31(dot(i + float3(1,0,1), float3(1,57,113)));
    float n011 = EFX_VCore_Hash31(dot(i + float3(0,1,1), float3(1,57,113)));
    float n111 = EFX_VCore_Hash31(dot(i + float3(1,1,1), float3(1,57,113)));
    float nx00 = lerp(n000, n100, f.x);
    float nx10 = lerp(n010, n110, f.x);
    float nx01 = lerp(n001, n101, f.x);
    float nx11 = lerp(n011, n111, f.x);
    float nxy0 = lerp(nx00, nx10, f.y);
    float nxy1 = lerp(nx01, nx11, f.y);
    return lerp(nxy0, nxy1, f.z);
}

// FBM: 4-octave fractal brownian motion in [0, ~1).
float EFX_VCore_FBM(float3 p)
{
    float v = 0.0;
    float a = 0.5;
    [loop] for (int i = 0; i < 4; i++)
    {
        v += a * EFX_VCore_ValueNoise3(p);
        p *= 2.0;
        a *= 0.5;
    }
    return v;
}

// Domain warp (curl-style): two decorrelated noise samples offset along
// a perpendicular axis produce a swirling vector field the wind and
// plume motion advects through. Returns the warp offset in [-0.5, 0.5]^2.
float2 EFX_VCore_DomainWarp(float2 p)
{
    return float2(
        EFX_VCore_ValueNoise3(float3(p * 0.53 + 4.7, 0.0)),
        EFX_VCore_ValueNoise3(float3(p * 0.53 + 9.3, 0.0))) - 0.5;
}

// --- Luminance subsystem ------------------------------------------------------

// Tone-mapped luma from a raw linear-luma sample (Reinhard-style curve).
float EFX_VCore_ToneMappedLuma(float luma)
{
    return luma / (luma + 1.0);
}

// Scene luminance adaptation factor in [0, ~1.15].
// strength: the per-effect Scene Luminance Adaptation slider in [0,1].
float EFX_VCore_SceneLumaAdapt(float toneMappedLuma, float strength)
{
    return lerp(1.0, toneMappedLuma + 0.15, saturate(strength));
}

// --- Lighting subsystem -------------------------------------------------------

// BrightnessGate: scene pixels above the threshold illuminate the dust.
float EFX_VCore_BrightnessGate(float toneMappedLuma, float threshold)
{
    return smoothstep(threshold, threshold + 0.25, toneMappedLuma);
}

// Per-system light response factor.
// Returns 1.0 (a neutral no-op) when both threshold and response are 0.
float EFX_VCore_LightResponse(float toneMappedLuma, float threshold, float response)
{
    if (threshold <= 0.0 || response <= 0.0) return 1.0;
    float gate = EFX_VCore_BrightnessGate(toneMappedLuma, threshold);
    return 0.20 + gate * max(response, 0.0);
}

// Henyey-Greenstein phase function value (unbounded — the caller weights it).
float EFX_VCore_HGPhase(float cosTheta, float asymmetry)
{
    float a2 = asymmetry * asymmetry;
    float denom = 1.0 + a2 - 2.0 * asymmetry * cosTheta;
    return (1.0 - a2) / pow(max(denom, EFX_EPSILON), 1.5);
}

// HG-modulated light response: multiplies the response by the HG phase
// (scaled by 0.25 so the phase modulates rather than dominates).
float EFX_VCore_HGLightResponse(float luma, float response, float asymmetry)
{
    if (abs(asymmetry) <= 0.0) return response;
    float cosTheta = saturate(luma * 2.0 - 1.0);
    float hg = EFX_VCore_HGPhase(cosTheta, asymmetry);
    return response * lerp(1.0, hg * 0.25, saturate(abs(asymmetry)));
}

// --- Depth subsystem ----------------------------------------------------------

// Normalized depth ratio in [0,1] (stepDepth / marchDistance).
float EFX_VCore_DepthRatio(float stepDepth, float marchDistance)
{
    return saturate(stepDepth / max(marchDistance, EFX_EPSILON));
}

// Atmospheric perspective fade in [0.3, 1.0] for the haze density.
// near dust is full density (1.0), far dust is 30% density.
float EFX_VCore_AtmosphericFade(float stepDepth, float marchDistance, float atmosphericPerspective)
{
    float ratio = EFX_VCore_DepthRatio(stepDepth, marchDistance);
    return lerp(1.0, 0.3, saturate(ratio * saturate(atmosphericPerspective)));
}

// Depth-anchored phase for the wind/motion (depth * 5.0).
float EFX_VCore_DepthAnchoredPhase(float depth)
{
    return depth * 5.0;
}

// --- Wind / motion subsystem --------------------------------------------------

// Per-system depth-anchored wind computation (drift + optional turbulence +
// gusts). The motion is anchored to the scene depth via depthPhase =
// dustDepth * 5.0 so the dust does NOT shift with the camera. The wind
// offset is added to the per-step view-space position so the noise field
// advects through the volume rather than the screen plane.
//
// Behavior layers (windBehavior):
//   0 Drift                      - temporal + depth-anchored advection
//   1 Drift + Turbulence         - domain-warps the motion field
//   2 Drift + Gusts              - periodic temporal density pulses
//   3 Drift + Turbulence + Gusts - both
void EFX_VCore_ComputeWind(
    bool windEnable, int windBehavior, float windSpeed, float windStrength,
    float windTurbulence, float windGusts,
    float dustDepth, float timeSeconds,
    inout float density, out float3 windOffset)
{
    windOffset = 0.0.xxx;
    [flatten] if (windEnable && windStrength > 0.0)
    {
        const float motionStrength = saturate(windStrength);
        const float t = timeSeconds * (0.05 + windSpeed * 0.30);
        const float depthPhase = EFX_VCore_DepthAnchoredPhase(dustDepth);
        float2 windP = float2(depthPhase + t, t * 0.7);
        [flatten] if ((windBehavior == 1 || windBehavior == 3) && windTurbulence > 0.0)
        {
            float2 warp = EFX_VCore_DomainWarp(windP);
            windP += warp * (windTurbulence * 6.0);
        }
        const float motion = EFX_VCore_ValueNoise3(float3(windP, 0.0));
        float gustMod = 1.0;
        [flatten] if ((windBehavior == 2 || windBehavior == 3) && windGusts > 0.0)
        {
            const float gustPhase = t * 3.14159 - depthPhase * 0.5;
            const float gust = 0.5 + 0.5 * sin(gustPhase);
            gustMod = lerp(1.0, 0.35 + 0.9 * gust, saturate(windGusts));
        }
        density *= lerp(1.0, 0.35 + 1.3 * motion, motionStrength) * gustMod;
        windOffset = float3(motion * motionStrength * 2.0, -motion * motionStrength, 0.0);
        // (The former animDebug/noiseDebug out-parameters had zero consumers
        // suite-wide - the dead stores and their saturate math are removed.)
    }
}

// Mote floating motion (independent of wind — the dancing flake drift).
// Anchored to dustDepth * 5.0 so the float phase varies with depth.
void EFX_VCore_MoteFloatMotion(
    float dustDepth, float timeSeconds,
    float floatSpeed, float floatStrength,
    inout float3 windOffset)
{
    [flatten] if (floatStrength > 0.0 && floatSpeed > 0.0)
    {
        float ft = timeSeconds * floatSpeed;
        float phase = EFX_VCore_DepthAnchoredPhase(dustDepth);
        windOffset.x += cos(ft * 0.5 + phase) * floatStrength * 0.15;
        windOffset.y += sin(ft * 0.3 + phase) * floatStrength * 0.15;
    }
}

// --- World-space grounding subsystem ------------------------------------------
//
// SUPERSEDED: the world-anchored camera-motion compensation moved into the
// centralized Positioning Space subsystem (the EFX_Spatial_ family in
// Core/EchelonFX_RayTracing.fxh, built directly on the view-space
// reconstruction contract that lives in the same header). The former
// EFX_VCore_WorldSpaceOffset - the plain motion-vector compensation the
// Volumetric Dust effect consumed - is retired: its canonical replacement is
// EFX_Spatial_WorldOffset, which carries the same view-space compensation
// contract plus the centralized positioning semantics (the three-space
// selector, the frame-tag/epoch publication freshness, the sub-pixel ease-in
// over pixel-quantized motion and the far-field parallax damping) and the
// bounded anchor-integration step for texture-integrated World Space
// anchors (EFX_Spatial_IntegrateAnchor, the Virtual Lights pattern). See
// the Positioning Space subsystem header in EchelonFX_RayTracing.fxh for the
// full contract (spaces, units, safe degradation, temporal stability).

// --- Beer-Lambert extinction subsystem ----------------------------------------

// Closed-form extinction term of the exponential atmospheric models: the
// fog's Distance and Scattered density models (and any future exponential
// extinction consumer) share this one implementation. The identity
//   extinction 1 - 2^(-x * log2(e)) == 1 - e^(-x)
// holds because the 1.442695 factor inside exp2 is log2(e), so
// exp2(-x * 1.442695) == e^(-x) exactly; the base-2 form is the SM3-safe
// exponentiation path. The function returns the extinction (1 -
// transmittance), not the transmittance itself; the caller passes the plain
// density*span-position product and the function performs the natural-to-
// base-2 conversion internally (the call-site contract). The
// per-step Beer-Lambert transmittance family below (EFX_VCore_StepTransmittance)
// is the marched counterpart of the same extinction law.
float EFX_VCore_ExtinctionTerm(float x)
{
    return saturate(1.0 - exp2(-max(x, 0.0) * 1.442695));
}

// Step transmittance from a per-step sigmaT and step length.
float EFX_VCore_StepTransmittance(float sigmaT, float stepLen)
{
    return exp(-max(sigmaT, 0.0) * stepLen);
}

// Mid-step transmittance (the midpoint rule for in-scattering).
float EFX_VCore_MidTransmittance(float transmittance, float stepTransmittance)
{
    return sqrt(max(transmittance * stepTransmittance, EFX_EPSILON));
}

// Opacity from transmittance (1 - T), saturated to [0,1].
float EFX_VCore_OpacityFromTransmittance(float transmittance)
{
    return saturate(1.0 - transmittance);
}

// --- Color subsystem ----------------------------------------------------------

// 9-tap ring ambient estimate. Isotropic in pixels (the x radius is
// divided by the aspect ratio so every tap sits the same pixel distance
// from the pixel). radiusMul is the radius in multiples of the pixel size.
float3 EFX_VCore_AmbientColor(float2 uv, float3 srcColor, float radiusMul)
{
    float2 px = ReShade::PixelSize;
    float2 radius = float2(radiusMul * px.x, radiusMul * px.y);
    float3 sum = srcColor;
    float w = 1.0;
    [unroll] for (int i = 0; i < 8; i++)
    {
        float a = float(i) * 0.785398;
        float2 off = float2(cos(a), sin(a)) * radius;
        float3 s = EFX_SampleColor(EFX_ClampUV(uv + off)).rgb;
        sum += s;
        w += 1.0;
    }
    return sum * rcp(w);
}

// Layered ambient estimate — the coarse + fine two-ring form the Volumetric
// Fog effect's Ambient Color Response consumes (canonical implementation;
// the fog routes its gather through this component so the ambient family
// lives in one place). Two radii sample two scales of the environment: the
// coarse 8-tap ring supplies the wide illumination context, the fine 4-tap
// cross keeps nearby chroma detail, and the 0.3 mix weights the coarse read
// (the shipped form, bit-identical at every scale).
//
// Both rings are isotropic in pixels (each ring's x radius divides by the
// aspect ratio so every tap sits the same PIXEL distance from the pixel) and
// scale proportionally with radiusScale — the consumer's cross-pixel
// neighborhood scale (for the fog: the shared Fog Radius over its shipped
// 24.0 default, so the ring is unchanged at the default configuration).
// Direction sets are literal constants (not cos/sin loops) so every tap
// position is bit-stable across compilers.
// radiusScale: the consumer's radius multiplier (0..; 1.0 = the shipped
// default neighborhood).
float3 EFX_VCore_AmbientColorLayered(float2 uv, float3 srcColor, float radiusScale)
{
    // Isotropic in pixels: the rings' UV offsets divide the x radius by
    // the aspect ratio so every tap sits the same PIXEL distance from the
    // pixel (an aspect MULTIPLICATION on an offset would stretch the ring
    // into an aspect^2 ellipse whose E/W taps pin to the screen edges at
    // 16:9 - the inverse of the suite's isotropic-space convention, which
    // multiplies POSITIONS by the aspect).
    const float2 ambRadius = float2(0.3 * radiusScale / BUFFER_ASPECT_RATIO, 0.3 * radiusScale);
    const float2 ambDir[8] = {
        float2(1.0, 0.0), float2(0.7071, 0.7071), float2(0.0, 1.0), float2(-0.7071, 0.7071),
        float2(-1.0, 0.0), float2(-0.7071, -0.7071), float2(0.0, -1.0), float2(0.7071, -0.7071)
    };
    float3 envSum = srcColor;
    [unroll]
    for (int a = 0; a < 8; ++a)
        envSum += EFX_SampleColor(EFX_ClampUV(uv + ambDir[a] * ambRadius)).rgb;
    const float3 env = envSum * (1.0 / 9.0);
    // Multi-radius ambient: add a fine 4-tap cross ring at 0.1 radius
    float3 fineEnvSum = srcColor;
    float2 fineDir[4] = { float2(1,0), float2(-1,0), float2(0,1), float2(0,-1) };
    float2 fineRadius = float2(0.1 * radiusScale / BUFFER_ASPECT_RATIO, 0.1 * radiusScale);
    [unroll] for (int f = 0; f < 4; ++f)
        fineEnvSum += EFX_SampleColor(EFX_ClampUV(uv + fineDir[f] * fineRadius)).rgb;
    float3 fineEnv = fineEnvSum * (1.0 / 5.0);
    return lerp(env, fineEnv, 0.3);
}

// Luminance-preserving scattering tint (the canonical shared form; the
// Volumetric Dust color post-process chain and the Volumetric Fog color
// assembly both route through it). Drives the color's brightness with the
// local light scalar while keeping its chroma offsets: the color's per-
// channel deviations from its own average are preserved verbatim, so bright
// sources genuinely tint the medium around them without shifting its hue.
// light: the local light luminance the medium's brightness follows.
// response: the consumer's scattering-tint control in [0,1].
float3 EFX_VCore_ScatteringTint(float3 color, float light, float response)
{
    float avg = dot(color, 0.333);
    float3 tinted = saturate(color - avg.xxx + light.xxx);
    return lerp(color, tinted, saturate(response));
}

// Luminance-preserving chroma adaptation (the shared color-coupling law):
// progressively couples an effect's resolved color toward the scene's
// dominant light-source chromaticity while keeping the color's own
// luminance - the chroma counterpart of the shared scene-luminance
// adaptation (EFX_VCore_SceneLumaAdapt). Unlike the Chroma preset (which
// REPLACES the palette outright), adaptation is a continuous blend that
// works on top of ANY resolved palette (Natural, Warm, Custom...), so the
// effect keeps its tuned character while progressively inheriting the
// neighborhood light's hue: warm sources warm the tint, cool sources cool
// it, neutral light leaves it untouched.
// envChroma: the scene's dominant light chromaticity (the shared
//            EFX_VCore_DominantChroma estimate, luminance-normalized;
//            callers gate its 8-tap gather on adaptation > 0).
// strength:  the consumer's Color Adaptation control in [0,1] (0 = the
//            resolved color unchanged, bit-identical).
float3 EFX_VCore_ColorAdaptation(float3 color, float3 envChroma, float strength)
{
    const float st = saturate(strength);
    [flatten] if (st <= 0.0)
        return color;
    // The adapted chroma at the color's own luminance: the environment's
    // per-unit-luma chroma scaled to the source's luma, so the coupling
    // shifts hue without brightening or darkening the tint.
    const float srcLuma = max(EFX_Luma(color), 0.0);
    const float envLuma = max(EFX_Luma(max(envChroma, 0.0.xxx)), EFX_EPSILON);
    const float3 adapted = saturate(max(envChroma, 0.0.xxx) * (srcLuma * rcp(envLuma)));
    return lerp(color, adapted, st);
}

// Aerial-perspective color drift (the shared atmospheric color law): as the
// depth coordinate grows, the color drifts toward the shared aerial palette
// (a cool, desaturated morning-haze tone) - the COLOR response of aerial
// perspective, independent of any density/extinction shaping (the consumers'
// Atmospheric Perspective intensity controls). The response builds from the
// mid-depth (0.15) toward the far plane (1.0) through a smoothstep, so near
// fields keep their palette and only the distant medium carries the
// atmospheric read. Luma-preserving: the palette is applied at the color's
// own luminance, so the drift shifts hue and chroma without brightening.
// depth:    the law's depth coordinate (normalized linearized depth, or the
//           consumer's span-normalized coordinate - the law is agnostic).
// strength: the consumer's Atmospheric Tint control in [0,1] (0 = the
//           resolved color unchanged, bit-identical).
float3 EFX_VCore_AtmosphericTint(float3 color, float depth, float strength)
{
    const float st = saturate(strength);
    [flatten] if (st <= 0.0)
        return color;
    const float response = smoothstep(0.15, 1.0, saturate(depth)) * st;
    [flatten] if (response <= 0.0)
        return color;
    // The shared aerial palette at the color's own luminance (hue/chroma
    // coupling only - the drift never brightens the tint).
    const float3 aerial = float3(0.62, 0.70, 0.80);
    const float srcLuma = max(EFX_Luma(color), 0.0);
    const float aerialLuma = EFX_Luma(aerial);
    const float3 tinted = saturate(aerial * (srcLuma * rcp(max(aerialLuma, EFX_EPSILON))));
    return lerp(color, tinted, response);
}

// Apply the shared color post-process chain (invoked separately per element,
// e.g. the haze color and the mote color): the chroma adaptation, the
// ambient color response, the atmospheric tint, the luminance-preserving
// scattering tint and the saturation, in that order - the palette couples to
// the environment's dominant light first, the ambient estimate re-weights it
// with the wide environmental context, the aerial perspective drifts it with
// depth, and the light-driven tint and chroma shaping finish the chain.
// colorAdaptation:  the element's Color Adaptation control in [0,1] (0 = the
//                   palette unchanged; couples toward envChroma).
// envChroma:        the scene's dominant light chromaticity (the shared
//                   DominantChroma estimate; only consumed while
//                   colorAdaptation > 0 - callers gate its gather).
// atmosphericTint:  the element's Atmospheric Tint control in [0,1] (0 = no
//                   aerial drift).
// depth:            the atmospheric tint's depth coordinate.
void EFX_VCore_ApplyColorPostProcess(
    inout float3 dustColor, float2 uv, float3 srcColor, float3 dustLight,
    float saturation, float colorScattering, float ambientColorResponse,
    float colorAdaptation = 0.0, float3 envChroma = 1.0.xxx,
    float atmosphericTint = 0.0, float depth = 0.0)
{
    [flatten] if (colorAdaptation > 0.0)
    {
        dustColor = EFX_VCore_ColorAdaptation(dustColor, envChroma, colorAdaptation);
    }

    [flatten] if (ambientColorResponse > 0.0)
    {
        float3 ambient = EFX_VCore_AmbientColor(uv, srcColor, 3.0);
        dustColor = lerp(dustColor, ambient, saturate(ambientColorResponse));
    }

    [flatten] if (atmosphericTint > 0.0)
    {
        dustColor = EFX_VCore_AtmosphericTint(dustColor, depth, atmosphericTint);
    }

    [flatten] if (colorScattering > 0.0)
    {
        dustColor = EFX_VCore_ScatteringTint(dustColor, dustLight.x, colorScattering);
    }

    [flatten] if (abs(saturation - 1.0) > 1.0e-4)
    {
        float gray = EFX_Luma(dustColor);
        dustColor = lerp(gray.xxx, dustColor, max(saturation, 0.0));
    }
}

// Surface-tinted illumination (the shared light-surroundings interaction
// law): re-weights a light's emitted energy by the surface it lands on -
// the per-channel reflectance of the pixel's own scene color, normalized by
// its brightest channel. The modulation is the surface's REFLECTANCE
// SPECTRUM (not its absolute brightness - the additive composite already
// accounts for the surface's level): a red-lit wall keeps the red channel
// and absorbs the green/blue, a dark blue wall keeps the blue response, a
// white surface returns the emission unchanged. Energy-never-increasing:
// every factor lies in [0,1], so the modulated glow can only be re-weighted
// toward the surface's palette, never amplified. The default response 0
// returns the emission unchanged (bit-identical).
// emission:    the light's resolved emission (the field plus its in-scatter).
// sceneColor:  the pixel's own source (scene) color.
// response:    the light's Surface Response control in [0,1].
float3 EFX_VCore_SurfaceTint(float3 emission, float3 sceneColor, float response)
{
    const float st = saturate(response);
    [flatten] if (st <= 0.0)
        return emission;
    const float3 albedo = max(sceneColor, 0.0.xxx);
    const float peak = max(albedo.r, max(albedo.g, albedo.b));
    // A black surface carries no reflectance evidence: keep the emission
    // unchanged rather than nulling it (the additive composite still lifts
    // genuinely black pixels, so the light must not vanish there).
    [flatten] if (peak <= 1.0e-4)
        return emission;
    const float3 reflectance = albedo * rcp(peak);
    return lerp(emission, emission * reflectance, st);
}

// --- The centralized Custom Preset color contract ------------------------------
//
// Every EchelonFX color picker (the Volumetric Fog / Dust media palettes, the
// Virtual Lights per-light emission colors, the Depth of Field bokeh tint and
// the Adaptive Lens dirt / sprite / streak tints) resolves through ONE shared
// preset table. The option list is fixed suite-wide:
//
//   Natural, Chroma, Source, Warm, Cold, Custom
//
// The Adaptive Lens dirt pickers prepend their pathway-specific Texture
// option (their local combo index 0 is the Texture mode; the six shared
// entries follow, so those callers subtract 1 before resolving here).
//
//   Natural: the effect's own tailored default color - every color picker
//            carries its own tuned Natural (the fog, the dust and each
//            virtual light differ), and the picker's Color control defaults
//            to the same value so the Custom entry starts where Natural is.
//   Chroma:  the pixel's own light-source chromaticity (the caller's local
//            estimate - EFX_VCore_LocalChroma, or a feature-local
//            equivalent). Unlike Source, which applies the pixel's raw
//            color, Chroma normalizes that color to a luminance-preserving
//            hue, so it tints without a neighborhood fetch or a spatial
//            ghost.
//   Source:  the pixel's source (scene) color, clamped non-negative (the
//            resolved color feeds radiance arithmetic, so negative scene
//            values - possible in wide-gamut/HDR framebuffers - must not
//            leak through).
//   Warm / Cold: the shared suite-wide golden-warm and cold-morning palette.
//   Custom:  the picker's own Color control.
#define EFX_PRESET_NATURAL 0
#define EFX_PRESET_CHROMA  1
#define EFX_PRESET_SOURCE  2
#define EFX_PRESET_WARM    3
#define EFX_PRESET_COLD    4
#define EFX_PRESET_CUSTOM  5

static const float3 EFX_PRESET_WARM_COLOR = float3(0.90, 0.75, 0.45);
static const float3 EFX_PRESET_COLD_COLOR = float3(0.55, 0.65, 0.80);

// Resolve a picker color from its preset selector and the four
// caller-supplied colors (naturalColor: the picker's tailored Natural;
// customColor: the picker's Color control, saturated like every color-picker
// UI value; sourceColor: the pixel's source scene color; chromaColor: the
// scene's dominant light-source chromaticity).
float3 EFX_ResolveColorPreset(int preset, float3 naturalColor, float3 customColor,
                              float3 sourceColor, float3 chromaColor)
{
    float3 c = saturate(customColor);
    if (preset == EFX_PRESET_NATURAL)      c = saturate(naturalColor);
    else if (preset == EFX_PRESET_CHROMA)  c = saturate(chromaColor);
    else if (preset == EFX_PRESET_SOURCE)  c = max(sourceColor, 0.0.xxx);
    else if (preset == EFX_PRESET_WARM)    c = EFX_PRESET_WARM_COLOR;
    else if (preset == EFX_PRESET_COLD)    c = EFX_PRESET_COLD_COLOR;
    return c;
}

// The scene's dominant light-source chromaticity: a bounded, pixel-isotropic
// 8-tap ring around the pixel (the same fixed-direction ring the shared
// AmbientColor core uses, at a tighter radius) whose taps are weighted by
// their luminance above a mid-gray bias, so the brightest light sources in
// the neighborhood dominate the chromaticity while dim surfaces contribute
// (nearly) nothing. Each tap is normalized by its own luma (a neutral tap
// stays white), so the result is a luminance-preserving hue multiplier;
// falls back to the pixel's own chroma when the neighborhood carries no
// dominant light and to neutral white when the pixel itself is dark.
// Consumed by the Color Adaptation path only; the Chroma preset uses the
// local EFX_VCore_LocalChroma instead so a bright source cannot tint distant
// pixels. The 8 fetches run only while an adaptation control is above 0 (the
// uniform-coherent gate lives at the call sites).
float3 EFX_VCore_DominantChroma(float2 uv, float3 srcColor)
{
    const float2 radius = float2(0.12 / BUFFER_ASPECT_RATIO, 0.12);
    const float2 dir[8] = {
        float2(1.0, 0.0), float2(0.7071, 0.7071), float2(0.0, 1.0), float2(-0.7071, 0.7071),
        float2(-1.0, 0.0), float2(-0.7071, -0.7071), float2(0.0, -1.0), float2(0.7071, -0.7071)
    };
    float3 weightedSum = 0.0.xxx;
    float weightSum = 0.0;
    [unroll]
    for (int i = 0; i < 8; ++i)
    {
        const float3 tap = EFX_SampleColor(EFX_ClampUV(uv + dir[i] * radius)).rgb;
        const float luma = EFX_Luma(tap);
        const float weight = max(luma - 0.25, 0.0);
        weightedSum += tap * weight;
        weightSum += luma * weight;
    }
    if (weightSum > 1.0e-4)
        return weightedSum * rcp(weightSum);
    // No dominant light in the neighborhood: the pixel's own chroma, or the
    // neutral white when the pixel is dark too (the tint never goes black).
    const float srcSum = srcColor.r + srcColor.g + srcColor.b;
    return (srcSum > 1.0e-4) ? srcColor * rcp(srcSum) : 1.0.xxx;
}

// The pixel's own light-source chromaticity: the zero-radius counterpart of
// EFX_VCore_DominantChroma. Each channel is divided by the pixel's luma (the
// same per-tap normalization the ring applies), so a neutral pixel stays
// white and the tint neither brightens nor darkens it; a black pixel falls
// back to neutral white. No neighborhood fetch executes, so the preset
// cannot reproduce a bright source into distant fog, dust, light or bokeh
// pixels (the "ghost" the ring created). Consumed by the Chroma preset; the
// neighborhood estimate remains the Color Adaptation path.
float3 EFX_VCore_LocalChroma(float3 srcColor)
{
    const float3 c = max(srcColor, 0.0.xxx);
    const float luma = EFX_Luma(c);
    // A black pixel has no defined hue; neutral white keeps the tint from
    // multiplying the effect color to black in unlit regions.
    return (luma > 1.0e-4) ? saturate(c * rcp(luma)) : 1.0.xxx;
}

// --- Mote lifecycle subsystem -------------------------------------------------
//
// The production mote spawn/drift/fade technique: each mote cell carries a
// deterministic spawn time derived from its hash, and the mote's age within
// its lifetime determines a fade-in / hold / fade-out envelope. This makes
// the motes appear to randomly generate, drift across the screen, and fade
// out over several seconds — the standard "dust mote in a light beam"
// behavior.
//
// The lifecycle is gated by the cell hash so individual motes in the same
// cell spawn at different times (decorrelated lifecycles), and the age
// wraps modulo the lifetime so the lifecycle repeats indefinitely. The
// fade envelope is a smoothstep on both ends so the mote fades in over
// fadeDuration, holds at full opacity, then fades out over fadeDuration.
//
// Returns the lifecycle opacity multiplier in [0,1] (0 = mote not yet
// spawned or already faded out, 1 = mote at full opacity).
float EFX_VCore_MoteLifecycleOpacity(float cellHashSeed, float timeSeconds,
                                     float lifetime, float spawnRate,
                                     float fadeDuration)
{
    [flatten] if (lifetime <= 0.0)
        return 1.0;
    // Per-cell spawn offset: the cell hash determines when this mote's
    // lifecycle starts, decorrelated from neighboring cells so motes fade
    // in and out independently (the "random generation" behavior).
    float spawnOffset = cellHashSeed * lifetime;
    // The mote's age within its current lifecycle cycle.
    // ReShade FX has no fmod intrinsic; use the floor-and-subtract form.
    float safeLifetime = max(lifetime, EFX_EPSILON);
    float age = timeSeconds + spawnOffset - floor((timeSeconds + spawnOffset) / safeLifetime) * safeLifetime;
    // Spawn rate controls the duty cycle: at 1.0 the mote is alive for the
    // full lifetime; at 0.5 it is alive for half the lifetime then respawns
    // after a gap; at 0 it is always fading out. The alive window scales
    // linearly with spawnRate.
    float aliveWindow = lifetime * saturate(spawnRate);
    [flatten] if (age > aliveWindow)
        return 0.0;
    // Fade envelope: fade in over fadeDuration at the start, hold at full
    // opacity, fade out over fadeDuration at the end.
    float fade = max(fadeDuration, 0.01);
    float fadeIn = saturate(age / fade);
    float fadeOut = saturate((aliveWindow - age) / fade);
    return min(fadeIn, fadeOut);
}
