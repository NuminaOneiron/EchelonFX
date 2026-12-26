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

EchelonFX | Common

Core helpers imported by every effect through EchelonFX_Kernel.fxh: scalar
and vector utilities, luma/chroma conversions, depth-band masking, effect
compositing, blend modes and shared output processing. The linear-HDR
conversion pair is isolated in EchelonFX_LinearHDR.fxh. Algorithms used by
only a subset of effects live in focused optional headers, so unrelated
effects do not preprocess their implementation bodies. ReShade FX exposes no
general-purpose shader-side dynamic GPU allocator, so every declared texture
is static and its peak footprint is budgeted offline.

===============================================================================*/
#pragma once
#include "ReShade.fxh"
#include "ReShadeUI.fxh"
#include "EchelonFX_Platform.fxh"

// Per-effect runtime source uniforms and the Depth Buffer override block are
// declared in each effect file. Keeping these declarations local makes each
// effect's source and depth inputs explicit at their declaration sites.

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
// positive if-guards ('if (i < count) { ... }') instead of dynamic continues,
// keeping the bounded iteration visible to the compiler.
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

// Convert a feedback coefficient authored for the 60 Hz reference interval
// into the equivalent coefficient for the just-completed frame duration.
// Exponential scaling preserves the same response over wall-clock time:
// w(dt) = w(16.667 ms) ^ (dt / 16.667 ms). A zero coefficient remains a
// bypass; one remains fully persistent. ReShade's frametime source is ms.
float EFX_TimeNormalizedHistoryWeight(float historyWeight, float frameTimeMs)
{
    const float weight = saturate(historyWeight);
    float result = weight;
    if (weight > 0.0 && weight < 1.0)
    {
        const float validFrameTimeMs = (frameTimeMs > 0.0)
            ? frameTimeMs : 16.6667;
        const float frameScale = clamp(validFrameTimeMs / 16.6667, 0.1, 16.0);
        result = pow(abs(weight), frameScale);
    }
    return result;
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
    float3 result = effectColor;
    if (mode == 1) result = baseColor + effectColor; // Add
    else if (mode == 2) result = 1.0 - (1.0 - saturate(baseColor)) * (1.0 - saturate(effectColor)); // Screen
    else if (mode == 3) result = baseColor * effectColor; // Multiply
    else if (mode == 4)
    {
        float3 b = saturate(baseColor);
        float3 e = saturate(effectColor);
        result = lerp(2.0 * b * e, 1.0 - 2.0 * (1.0 - b) * (1.0 - e), step(0.5, b)); // Overlay
    }
    else if (mode == 5)
    {
        float3 b = saturate(baseColor);
        float3 e = saturate(effectColor);
        float3 low = b - (1.0 - 2.0 * e) * b * (1.0 - b);
        float3 high = b + (2.0 * e - 1.0) * (sqrt(max(b, 0.0)) - b);
        result = lerp(low, high, step(0.5, e)); // Soft Light approximation
    }
    else if (mode == 6)
    {
        float3 b = saturate(baseColor);
        float3 e = saturate(effectColor);
        result = lerp(2.0 * b * e, 1.0 - 2.0 * (1.0 - b) * (1.0 - e), step(0.5, e)); // Hard Light
    }
    else if (mode == 7) result = abs(baseColor - effectColor); // Difference
    else if (mode == 8) result = max(baseColor, effectColor); // Lighten
    else if (mode == 9) result = min(baseColor, effectColor); // Darken
    else if (mode == 10)
    {
        float3 b = saturate(baseColor);
        float3 e = saturate(effectColor);
        result = float3(EFX_Blend_ColorDodge1(b.r, e.r), EFX_Blend_ColorDodge1(b.g, e.g), EFX_Blend_ColorDodge1(b.b, e.b)); // Color Dodge
    }
    else if (mode == 11)
    {
        float3 b = saturate(baseColor);
        float3 e = saturate(effectColor);
        result = float3(EFX_Blend_ColorBurn1(b.r, e.r), EFX_Blend_ColorBurn1(b.g, e.g), EFX_Blend_ColorBurn1(b.b, e.b)); // Color Burn
    }
    else if (mode == 12) result = saturate(baseColor + effectColor - 2.0 * saturate(baseColor) * saturate(effectColor)); // Exclusion
    else if (mode == 13)
    {
        float3 b = saturate(baseColor);
        float3 e = saturate(effectColor);
        result = EFX_Blend_SetLum(EFX_Blend_SetSat(e, EFX_Blend_Sat(b)), EFX_Blend_Lum(b)); // Hue
    }
    else if (mode == 14)
    {
        float3 b = saturate(baseColor);
        float3 e = saturate(effectColor);
        result = EFX_Blend_SetLum(EFX_Blend_SetSat(b, EFX_Blend_Sat(e)), EFX_Blend_Lum(b)); // Saturation
    }
    else if (mode == 15)
    {
        float3 b = saturate(baseColor);
        result = EFX_Blend_SetLum(saturate(effectColor), EFX_Blend_Lum(b)); // Color
    }
    else if (mode == 16)
    {
        float3 b = saturate(baseColor);
        result = EFX_Blend_SetLum(b, EFX_Blend_Lum(saturate(effectColor))); // Luminosity
    }
    else if (mode == 17) result = saturate(saturate(baseColor) + saturate(effectColor) - 1.0); // Linear Burn
    else if (mode == 18) result = baseColor + effectColor; // Linear Dodge
    else if (mode == 19)
    {
        float3 b = saturate(baseColor);
        float3 e = saturate(effectColor);
        result = float3(EFX_Blend_VividLight1(b.r, e.r), EFX_Blend_VividLight1(b.g, e.g), EFX_Blend_VividLight1(b.b, e.b)); // Vivid Light
    }
    else if (mode == 20) result = saturate(saturate(baseColor) + 2.0 * saturate(effectColor) - 1.0); // Linear Light
    else if (mode == 21)
    {
        float3 b = saturate(baseColor);
        float3 e = saturate(effectColor);
        result = float3(EFX_Blend_PinLight1(b.r, e.r), EFX_Blend_PinLight1(b.g, e.g), EFX_Blend_PinLight1(b.b, e.b)); // Pin Light
    }
    else if (mode == 22)
    {
        float3 b = saturate(baseColor);
        float3 e = saturate(effectColor);
        result = float3(EFX_Blend_HardMix1(b.r, e.r), EFX_Blend_HardMix1(b.g, e.g), EFX_Blend_HardMix1(b.b, e.b)); // Hard Mix
    }
    return result;
}

// Shared depth-range resolver used by the Framework depth diagnostic.
// mode: 0 Full Screen, 1 Foreground, 2 Midground, 3 Background,
// 4 Midground + Background, 5 Custom Range.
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
// sliders are free-form) and are normalized here. The boundary rules below
// keep the selected interval consistent at the near and far planes:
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
    float mask = 0.0;
    if (!(width <= EFX_EPSILON))
    {
        float t = min(max(transition, 1.0e-4), width * 0.5);
        float nearMask = (nearBound <= 0.0) ? 1.0 : smoothstep(nearBound - t, nearBound + t, d);
        float farMask = (farBound >= 1.0) ? 1.0 : 1.0 - smoothstep(farBound - t, farBound + t, d);
        mask = nearMask * farMask;
    }
    return mask;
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
//   Blue Noise - a framework-shared, high-pass-ranked 64x64 tile
//                sampled with point filtering and repeated across the frame.
//                It is blue-noise-like, not a spectrally certified STBP set.
//                Both patterns are deterministic per pixel and have no
//                temporal component.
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
    int resolvedBits = 0;
    if (setting == 1) resolvedBits = 6;
    else if (setting == 2) resolvedBits = 8;
    else if (setting == 3) resolvedBits = 10;
    else if (setting == 4) resolvedBits = 16;
    else if (setting == 6 || setting == 8 || setting == 10 || setting == 16)
        resolvedBits = setting;
    else
    {
#if BUFFER_COLOR_SPACE == EFX_CS_SCRGB
        resolvedBits = 11; // scRGB FP16
#elif BUFFER_COLOR_SPACE == EFX_CS_HDR10_PQ || BUFFER_COLOR_SPACE == EFX_CS_HLG
        resolvedBits = 10; // HDR10 PQ / HLG
#else
        // Auto uses the runtime-reported back-buffer bit depth, with a safe
        // six-bit floor so EFX_Dither_LSB never receives a non-positive depth.
        resolvedBits = max((int)BUFFER_COLOR_BIT_DEPTH, 6);
#endif
    }
    return resolvedBits;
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
    [loop]
    for (int it = 0; it < 2; ++it)
    {
        if (it < iterations)
        {
            float radius = radiusPx * radiusScale * (1.0 + (float)it);
            [loop]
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
    float3 result = center;
    if (!(strength <= 0.0 || thresholdLSB <= 0.0))
    {
        float3 acceptedSum = 0.0.xxx;
        float acceptedWeight = 0.0;
        int totalTaps = 0;
        EFX_Deband_NeighborhoodWeights(center, uv, pixelPos, tier, radiusScale, thresholdLSB, resolvedBits, acceptedSum, acceptedWeight, totalTaps);
        if (acceptedWeight > 0.0)
        {
            float3 debanded = acceptedSum / acceptedWeight;
            result = lerp(center, debanded, saturate(strength * acceptedWeight / max((float)totalTaps, 1.0)));
        }
    }
    return result;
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
    if (mode > 0)
    {
        color = EFX_Deband_Filter(color, uv, pixelPos, tier, 1.0, strength, thresholdLSB, resolvedBits);
        if (mode >= 2)
            color = EFX_Deband_Filter(color, uv, pixelPos, tier, 2.0, strength, thresholdLSB, resolvedBits);
    }
    return color;
}

// Framework-shared dither tile: the original high-pass-ranked blue-noise
// pattern first produced for the HDR & Film Color effect's output dither and
// promoted to the framework-wide Debanding & Dithering. Declared
// once here and merged by name across the group like the control textures;
// only the dither stage reads it (one point-sampled fetch per dithered pixel).
texture EFX_BlueNoiseTex < source = "EchelonFX/EFX_BlueNoise64.png"; > { Width = 64; Height = 64; Format = R8; };
sampler2D EFX_BlueNoiseSampler { Texture = EFX_BlueNoiseTex; AddressU = WRAP; AddressV = WRAP; MinFilter = POINT; MagFilter = POINT; };
// Retained as a hidden shared host binding for uniform-layout compatibility;
// the spatial dither patterns deliberately do not consume the frame count.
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

// Dither pattern for the selected mode (1 Ordered, 2 Blue Noise). The tile
// mode returns the full R8 range [0,1] (the decoded texel 255 reads exactly
// 1.0); the consumers' frac() forms are insensitive to that endpoint.
// Mode 0 (and any unknown mode below 1) resolves to the neutral 0.5 - a zero
// perturbation at the caller's (pattern - 0.5) form - so a raw mode-0 call is
// a harmless no-op instead of sampling the blue-noise tile (both current call
// sites already guard mode >= 1; this is the defensive default).
float EFX_Dither_Pattern(float2 pixelPos, int mode)
{
    float pattern = 0.5;
    if (mode == 1)
        pattern = EFX_Dither_Bayer8(pixelPos);
    else if (mode >= 2)
    {
        float2 tileUV = EFX_BlueNoiseTileUV(pixelPos);
        pattern = tex2Dlod(EFX_BlueNoiseSampler, float4(tileUV, 0.0, 0.0)).r;
    }
    return pattern;
}



// Effect-aware compositor shared by every EchelonFX effect.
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
//    EFX_CA_Fringe(); it is multiplied by the resolved region for native and
//    artistic modes alike. In artistic modes that region may already contain
//    effect presence, so callers must not pre-multiply the delta by the same
//    presence a second time. The signal is exactly zero when CA is disabled.
float4 EFX_CompositeMasked(float4 sourceColor, float4 rawColor, int blendMode, float opacity,
                           float region, float3 fringeDelta)
{
    float4 result = sourceColor;
    if (!(opacity <= 0.0))
    {
        float r = saturate(region);
        if (!(r <= 0.0))
        {
            float3 blended = sourceColor.rgb;
            if (blendMode == 0)
            {
                blended = lerp(sourceColor.rgb, rawColor.rgb, r) + fringeDelta * r;
            }
            else
            {
                blended = EFX_Blend(sourceColor.rgb, rawColor.rgb, blendMode);
                blended = lerp(sourceColor.rgb, blended, r);
                blended += fringeDelta * r;
            }
            result = float4(lerp(sourceColor.rgb, blended, saturate(opacity)), sourceColor.a);
        }
    }
    return result;
}

// The shared debug contract (EFX_DebugOutput) lives in EchelonFX_Kernel.fxh:
// it renders the framework-mediated split-screen and depth-buffer diagnostic
// views and therefore depends on the framework's shared capture texture.

float EFX_AxisDepthAt(float4 axisDepths, int index)
{
    // Explicit scalar selection is supported by legacy HLSL profiles too.
    return (index == 0) ? axisDepths.x
         : (index == 1) ? axisDepths.y
         : (index == 2) ? axisDepths.z
         : axisDepths.w;
}

// ===========================================================================
// Tier 1 cross-cutting foundations (shared photometric and filtering cores).
//

// Optional algorithm modules are kept out of this always-included core.
// Effects import only the focused headers whose functions they consume:
// Upsampling, FilmGrain, Neighborhood, ExposureMetering, VolumetricCore,
// ChromaticAberration, HighlightCore, GatherKernels, BrightPass, DetailAnalysis
// and LinearHDR.
// Each implementation has one definition; these headers partition ownership,
// they do not fork or duplicate algorithms.
