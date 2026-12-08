/*=============================================================================

 _____     _          _             _______  __
| ____|___| |__   ___| | ___  _ __ |  ___\ \/ /
|  _| / __| '_ \ / _ \ |/ _ \| '_ \| |_   \  /
| |__| (__| | | |  __/ | (_) | | | |  _|  /  \
|_____\___|_| |_|\___|_|\___/|_| |_|_|   /_/\_\

This file is open-source and provided to the community "as is" without any express or implied warranties. It may be used and copied freely and without restriction.

===============================================================================

EchelonFX | Common

Core helpers imported by every effect through EchelonFX_Kernel.fxh:
scalar and vector utilities, luma/chroma conversions, depth-band masking,
effect compositing, blend modes and shared output processing. Algorithms
used by only a subset of effects live in focused optional headers, so
unrelated effects do not preprocess their implementation bodies. ReShade FX
exposes no general-purpose shader-side dynamic GPU allocator, so every
declared texture is static and its peak footprint is budgeted offline.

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
    // Early bypass: opacity 0 produces the untouched source regardless of the
    // blend mode or region (the lerp at the tail would discard the work anyway).
    if (opacity <= 0.0) return sourceColor;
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

// Optional algorithm modules are kept out of this always-included core.
// Effects import only the focused headers whose functions they consume:
// Upsampling, FilmGrain, Neighborhood, ExposureMetering and VolumetricCore.
// Each implementation has one definition; these headers partition ownership,
// they do not fork or duplicate algorithms.
