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

EchelonFX | Film Grain

The shared film-grain synthesis family and its ten selectable implementation
paths, each with a distinct optional temporal flicker/shimmer signature.

===============================================================================*/
#pragma once
#include "EchelonFX_Common.fxh"
// EFX_GrainState is owned by Kernel; this optional module owns the synthesis wrapper.
#include "EchelonFX_Kernel.fxh"
#include "EchelonFX_LinearHDR.fxh"

// --- Film-grain synthesis core -------------------------------------------------
//
// The film-grain primitives the Tier 2 look stages (the Color Tone film-look
// family, the Adaptive Lens emulsion responses) and the framework's global
// Film Grain group consume: a configurable, implementation-specific temporal grain field and a luminance
// response shaped by the film emulsion's exposure
// model (grain strongest around the exposure's middle-gray anchor, fading into
// the clear negative's deep shadows and the dye-density-compressed highlights),
// per-channel decorrelation mixing, and the ported implementation family
// (Digital Sensor, Energy Conservative, Rotated Perlin, Gaussian Multiplicative,
// Density Perlin, Quantized Halide, Simplex Gradient) that the shared
// "Implementation" selector routes to. Every implementation consumes the same
// seven shared controls (Amount, Size, Anchor, Shadow Reach, Highlight Reach,
// Color Decorrelation and Grain Animation Speed), so the emulsion response is
// the universal luminance window and the lattice helpers are the size mechanism.

// The film emulsion's luminance response for one luma value: a smooth band
// around the anchor between the shadow fade-in and the highlight fade-out.
// Reach-0 exact disable (the EFX_ToneGate contract): reach 0 opens that side's
// gate EXACTLY ("0 keeps full grain to pure black / through pure white") -
// the colliding smoothstep edges would otherwise divide by zero in the HLSL
// lowering (grain vanishing below the anchor, NaN exactly at it).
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
// cells (dye-layer grain). The decorrelated path evaluates four corner
// hashes for the monochrome signal and up to twelve for channel variation.
// The response guard below skips those hashes when the grain contribution is
// inactive, keeping the disabled path free of synthesis work.
float3 EFX_Grain_Synthesize(float2 pixelPos, float3 color, float amount, float grainSize,
                            float anchor, float shadowReach, float highlightReach,
                            float channelDecorrelation, float animationPhase)
{
    float luma = EFX_Luma(color);
    float response = EFX_Grain_Response(luma, anchor, shadowReach, highlightReach) * amount;
    float3 result = 0.0.xxx;
    if (!(response <= 0.0))
    {
        float decorrelation = saturate(channelDecorrelation);
        // Emulsion: slow sub-cell lattice drift, so grain glides rather than
        // replacing its stochastic structure in hard frame-to-frame steps.
        const float2 drift = float2(animationPhase * 0.16,
                                    sin(animationPhase * 0.47) * 0.12);
        float mono = EFX_Grain_Cell(pixelPos, grainSize, drift);
        float r = lerp(mono, EFX_Grain_Cell(pixelPos, grainSize, float2(13.0, 71.0) + drift), decorrelation);
        float g = lerp(mono, EFX_Grain_Cell(pixelPos, grainSize, float2(103.0, 7.0) + drift * 1.13), decorrelation);
        float b = lerp(mono, EFX_Grain_Cell(pixelPos, grainSize, float2(29.0, 163.0) + drift * 0.87), decorrelation);
        result = float3(r, g, b) * response;
    }
    return result;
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

// Smoothly interpolated hash fields used by the softer grain families.
// Adjacent exposure fields cross-fade with a cubic curve; phase zero returns
// the static origin exactly and a zero speed therefore freezes every pattern.
float EFX_Grain_AnimatedHash(float2 cell, float phase, float2 salt)
{
    const float frame = floor(max(phase, 0.0));
    const float blend = frac(max(phase, 0.0));
    const float seedA = frac(frame * 0.6180339887) * 256.0;
    const float seedB = frac((frame + 1.0) * 0.6180339887) * 256.0;
    const float hashA = EFX_Deband_Hash12(cell + salt + float2(seedA, seedA * 0.754877666));
    const float hashB = EFX_Deband_Hash12(cell + salt + float2(seedB, seedB * 0.754877666));
    const float smoothBlend = blend * blend * (3.0 - 2.0 * blend);
    return lerp(hashA, hashB, smoothBlend);
}

// Discrete frame seed for sensor/halide implementations with exposure flicker.
// Energy Conservative performs gamma shaping on each exposure before
// interpolation. Each endpoint therefore has the original zero-mean response,
// and their blend remains zero-mean at every animation phase.
float EFX_Grain_AnimatedEnergy(float2 cell, float phase, float2 salt)
{
    const float frame = floor(max(phase, 0.0));
    const float blend = frac(max(phase, 0.0));
    const float seedA = frac(frame * 0.6180339887) * 256.0;
    const float hashA = EFX_Deband_Hash12(
        cell + salt + float2(seedA, seedA * 0.754877666));
    const float valueA = pow(abs(max(hashA, 0.0)), 2.2) - (1.0 / 3.2);
    float result = valueA;
    if (!(phase <= 0.0))
    {
        const float seedB = frac((frame + 1.0) * 0.6180339887) * 256.0;
        const float hashB = EFX_Deband_Hash12(
            cell + salt + float2(seedB, seedB * 0.754877666));
        const float valueB = pow(abs(max(hashB, 0.0)), 2.2) - (1.0 / 3.2);
        const float smoothBlend = blend * blend * (3.0 - 2.0 * blend);
        result = lerp(valueA, valueB, smoothBlend);
    }
    return result;
}

float EFX_Grain_FrameSeed(float phase)
{
    return frac(floor(max(phase, 0.0)) * 0.6180339887) * 256.0;
}
float EFX_Grain_FrameHash(float2 cell, float frameSeed, float2 salt)
{
    return EFX_Deband_Hash12(cell + salt + float2(frameSeed, frameSeed * 0.754877666));
}
float EFX_Grain_FrameGaussian(float2 cell, float frameSeed, float2 salt)
{
    const float u0 = EFX_Grain_FrameHash(cell, frameSeed, salt + float2(17.0, 29.0));
    const float u1 = EFX_Grain_FrameHash(cell, frameSeed, salt + float2(53.0, 91.0));
    return EFX_Grain_Gaussian2(float2(u0, u1)).x;
}
float EFX_Grain_AnimatedGaussian(float2 cell, float phase, float2 salt)
{
    const float u0 = EFX_Grain_AnimatedHash(cell, phase, salt + float2(17.0, 29.0));
    const float u1 = EFX_Grain_AnimatedHash(cell, phase, salt + float2(53.0, 91.0));
    return EFX_Grain_Gaussian2(float2(u0, u1)).x;
}

// The unified grain dispatcher of the shared Film Grain group. Returns the
// grain DELTA for one pixel (add to the color); zero when the implementation
// is None or the amount is zero, so disabled configurations cost nothing.
// Every implementation consumes the same shared synthesis and response controls:
//  - amount         : strength (magnitude / gain deviation / quantization coarseness per lineage)
//  - grainSize      : grain cell size in pixels (the lattice divisor)
//  - anchor/reaches : the emulsion luminance response window (EFX_Grain_Response)
//  - decorrelation  : monochrome silver-halide grain to independent per-channel dye layers
//  - timerSeconds   : frame timer in seconds, multiplied by animationSpeed.
//  - animationSpeed : 0 freezes every pattern; larger values advance each
//                     implementation's characteristic temporal field faster.
// Map the ranked UI order to the original grain synthesis IDs. The selector
// presents related noise families together; the synthesis dispatcher retains
// its established IDs so every grain technique remains unchanged.
int EFX_Grain_ResolveImplementation(int selected)
{
    switch (selected)
    {
        case 0: return 0; // None
        case 1: return 1; // Emulsion
        case 2: return 3; // Energy Conservative
        case 3: return 2; // Digital Sensor
        case 4: return 5; // Gaussian Multiplicative
        case 5: return 4; // Rotated Perlin
        case 6: return 6; // Density Perlin
        case 7: return 8; // Simplex Gradient
        case 8: return 7; // Quantized Halide
        case 9: return 9; // Correlated Grain
        default: return selected;
    }
}

float3 EFX_Grain_Apply(float2 pixelPos, float3 color, int implementation, float amount, float grainSize,
                       float anchor, float shadowReach, float highlightReach,
                       float decorrelation, float timerSeconds, float animationSpeed)
{
    implementation = EFX_Grain_ResolveImplementation(implementation);
    float3 result = 0.0.xxx;
    // [branch]: the resolved implementation and amount are draw-uniform, so
    // the None implementation or a zero amount skips the whole synthesis
    // instead of being speculatively evaluated and discarded.
    [branch] if (!(implementation <= 0 || amount <= 0.0))
    {
        const float a = saturate(amount);
        const float size = max(grainSize, 0.25);
        const float decorr = saturate(decorrelation);
        const float luma = EFX_Luma(color);
        const float response = EFX_Grain_Response(luma, anchor, shadowReach, highlightReach);
        if (response > 0.0)
        {

    // Zero speed collapses every temporal coordinate to its static origin; the
    // fixed patterns therefore remain deterministic between frames.
    const float animationPhase = (animationSpeed > 0.0)
        ? max(timerSeconds, 0.0) * clamp(animationSpeed, 0.0, 4.0) : 0.0;
    const float exposurePhase = animationPhase * 24.0;

    // 1. Emulsion: continuously gliding sub-cell silver-halide structure.
    // [branch]: uniform implementation selector - exactly one of the ten
    // models runs (a flatten would synthesize every model and keep one).
    [branch] if (implementation == 1)
    {
        result = EFX_Grain_Synthesize(pixelPos, color, a, size, anchor,
            shadowReach, highlightReach, decorr, animationPhase);
    }

    else if (implementation == 2)
    {
        // 2. Digital Sensor: discrete per-exposure Gaussian sensor flicker.
        const float2 cell = floor(pixelPos / size);
        float3 n;
        if (animationSpeed > 0.0)
        {
            // Animated mode: a new Gaussian sensor exposure is sampled at the
            // configured rate, with independent salts for the three dye layers.
            const float frameSeed = EFX_Grain_FrameSeed(exposurePhase);
            const float gaussMono = EFX_Grain_FrameGaussian(cell, frameSeed, float2(0.0, 0.0));
            n = gaussMono.xxx;
            if (decorr > 0.0)
            {
                const float nR = EFX_Grain_FrameGaussian(cell, frameSeed, float2(13.0, 71.0));
                const float nG = EFX_Grain_FrameGaussian(cell, frameSeed, float2(103.0, 7.0));
                const float nB = EFX_Grain_FrameGaussian(cell, frameSeed, float2(29.0, 163.0));
                n = lerp(n, float3(nR, nG, nB), decorr);
            }
        }
        else
        {
            // Static mode preserves the original, deterministic sensor field.
            const float2 gaussMono = EFX_Grain_Gaussian2(float2(
                EFX_Deband_Hash12(cell),
                EFX_Deband_Hash12(cell + float2(19.0, 47.0))));
            n = gaussMono.x.xxx;
            if (decorr > 0.0)
            {
                const float nR = EFX_Grain_Gaussian2(float2(
                    EFX_Deband_Hash12(cell + float2(13.0, 71.0)),
                    EFX_Deband_Hash12(cell + float2(71.0, 13.0)))).x;
                const float nG = EFX_Grain_Gaussian2(float2(
                    EFX_Deband_Hash12(cell + float2(103.0, 7.0)),
                    EFX_Deband_Hash12(cell + float2(7.0, 103.0)))).x;
                const float nB = EFX_Grain_Gaussian2(float2(
                    EFX_Deband_Hash12(cell + float2(29.0, 163.0)),
                    EFX_Deband_Hash12(cell + float2(163.0, 29.0)))).x;
                n = lerp(n, float3(nR, nG, nB), decorr);
            }
        }
        const float3 linBase = EFX_ToLinearHDR(max(color, 0.0));
        const float3 hdr = EFX_Grain_ToQuasiHDR(linBase);
        const float3 linNoisy = linBase
            + (EFX_Grain_FromQuasiHDR(hdr + n * (a * a * 0.35))
             - EFX_Grain_FromQuasiHDR(hdr));
        result = EFX_FromLinearHDR(linNoisy) - color;
    }

    else if (implementation == 3)
    {
        // 3. Energy Conservative: smoothly cross-faded exposure noise; the
        // gamma shaping is re-centered at 1/3.2 to preserve zero mean.
        const float2 cell = floor(pixelPos / size);
        const float phase = animationPhase * 12.0;
        float3 noise = float3(
            EFX_Grain_AnimatedEnergy(cell, phase, float2(3.0, 17.0)),
            EFX_Grain_AnimatedEnergy(cell, phase, float2(103.0, 7.0)),
            EFX_Grain_AnimatedEnergy(cell, phase, float2(29.0, 163.0)));
        noise = lerp(noise.r.xxx, noise, decorr);
        result = noise * (a * response);
    }

    else if (implementation == 4)
    {
        // 4. Rotated Perlin: continuous angular drift at the historic
        // 0.35-radian/second rate, scaled by Grain Animation Speed.
        const float3 rotOffset = float3(1.425, 3.892, 5.835);
        const float angle = animationPhase * 0.35;
        const float nR = EFX_Grain_Perlin3D(
            float3(EFX_Grain_CoordRot(pixelPos, angle + rotOffset.x) / size, 0.0));
        float3 noise = nR.xxx;
        if (decorr > 0.0)
        {
            const float nG = EFX_Grain_Perlin3D(
                float3(EFX_Grain_CoordRot(pixelPos, angle + rotOffset.y) / size, 1.0));
            const float nB = EFX_Grain_Perlin3D(
                float3(EFX_Grain_CoordRot(pixelPos, angle + rotOffset.z) / size, 2.0));
            noise = float3(nR, lerp(nR, nG, decorr), lerp(nR, nB, decorr));
        }
        result = noise * (a * 0.5 * response);
    }

    else if (implementation == 5)
    {
        // 5. Gaussian Multiplicative: smoothly evolving exposure-gain noise.
        const float2 cell = floor(pixelPos / size);
        float3 g;
        if (animationSpeed > 0.0)
        {
            // Animated mode: smoothly cross-fade independent exposure fields.
            const float phase = animationPhase * 9.0;
            const float gaussMono = EFX_Grain_AnimatedGaussian(cell, phase, float2(0.0, 0.0));
            g = gaussMono.xxx;
            if (decorr > 0.0)
            {
                const float gR = EFX_Grain_AnimatedGaussian(cell, phase, float2(13.0, 71.0));
                const float gG = EFX_Grain_AnimatedGaussian(cell, phase, float2(103.0, 7.0));
                const float gB = EFX_Grain_AnimatedGaussian(cell, phase, float2(29.0, 163.0));
                g = lerp(g, float3(gR, gG, gB), decorr);
            }
        }
        else
        {
            // Static mode preserves the original deterministic Gaussian gain.
            const float gaussMono = EFX_Grain_Gaussian2(float2(
                EFX_Deband_Hash12(cell),
                EFX_Deband_Hash12(cell + float2(53.0, 91.0)))).x;
            g = gaussMono.xxx;
            if (decorr > 0.0)
            {
                const float gR = EFX_Grain_Gaussian2(float2(
                    EFX_Deband_Hash12(cell + float2(13.0, 71.0)),
                    EFX_Deband_Hash12(cell + float2(71.0, 13.0)))).x;
                const float gG = EFX_Grain_Gaussian2(float2(
                    EFX_Deband_Hash12(cell + float2(103.0, 7.0)),
                    EFX_Deband_Hash12(cell + float2(7.0, 103.0)))).x;
                const float gB = EFX_Grain_Gaussian2(float2(
                    EFX_Deband_Hash12(cell + float2(29.0, 163.0)),
                    EFX_Deband_Hash12(cell + float2(163.0, 29.0)))).x;
                g = lerp(g, float3(gR, gG, gB), decorr);
            }
        }
        const float3 gain = lerp((1.0 + a).xxx, (1.0 - a).xxx,
                                 saturate(0.5 + g * a));
        result = color * ((gain - 1.0) * response);
    }

    else if (implementation == 6)
    {
        // 6. Density Perlin: the z coordinate advances continuously through
        // the smooth 3D field; highlight inversion remains unchanged.
        const float2 pp = pixelPos / size;
        const float zPhase = animationPhase * 0.31;
        float3 noise = float3(
            EFX_Grain_Perlin3D(float3(pp, 1.0 + zPhase)),
            EFX_Grain_Perlin3D(float3(pp, 2.0 + zPhase)),
            EFX_Grain_Perlin3D(float3(pp, 3.0 + zPhase)));
        noise = lerp(noise.r.xxx, noise, decorr);
        noise = pow(abs(noise), 1.3) * sign(noise);
        const float highlight = smoothstep(0.6, 1.0, luma);
        noise = lerp(noise, -abs(noise) * 0.5, highlight * 0.5);
        result = noise * (a * 0.7 * response);
    }

    else if (implementation == 7)
    {
        // 7. Quantized Halide: per-exposure frame seeds animate stochastic
        // quantization without changing the level count or the mean target.
        // levelFade = max(1 - amount, 0) is non-negative; its square is an
        // explicit product so no backend lowers it through log2/exp2.
        const float levelFade = max(1.0 - a, 0.0);
        const float levels = 1.0 + 0.5 * (1.0 + levelFade * levelFade * 255.0);
        const float2 cell = floor(pixelPos / max(size, 1.0));
        const float frameSeed = EFX_Grain_FrameSeed(exposurePhase);
        const float nMono = EFX_Grain_FrameHash(cell, frameSeed, float2(0.0, 0.0));
        const float3 noise = float3(
            lerp(nMono, EFX_Grain_FrameHash(cell, frameSeed, float2(13.0, 71.0)), decorr),
            lerp(nMono, EFX_Grain_FrameHash(cell, frameSeed, float2(103.0, 7.0)), decorr),
            lerp(nMono, EFX_Grain_FrameHash(cell, frameSeed, float2(29.0, 163.0)), decorr));
        const float3 quantized = floor(EFX_ToLinearHDR(max(color, 0.0)) * levels + noise) / levels;
        const float3 outColor = EFX_FromLinearHDR(max(quantized, 0.0));
        result = (outColor - color) * response;
    }

    else if (implementation == 9)
    {
        // 9. Correlated Grain: a five-tap neighborhood retains its spatial
        // correlation while a smooth 2D lattice drift creates a slow shimmer.
        const float2 drift = float2(animationPhase * 0.13,
                                    sin(animationPhase * 0.41) * 0.10);
        const float c = EFX_Grain_Cell(pixelPos, size, drift);
        const float n = EFX_Grain_Cell(pixelPos, size, float2(0.0, -1.0) + drift);
        const float s = EFX_Grain_Cell(pixelPos, size, float2(0.0,  1.0) + drift);
        const float e = EFX_Grain_Cell(pixelPos, size, float2( 1.0, 0.0) + drift);
        const float w = EFX_Grain_Cell(pixelPos, size, float2(-1.0, 0.0) + drift);
        const float spatial = (c * 4.0 + n + s + e + w) / 8.0;
        const float rNoise = lerp(spatial, lerp(spatial, c + (e - w) * 0.35, decorr), decorr);
        const float gNoise = lerp(spatial, lerp(spatial, c + (n - s) * 0.35, decorr), decorr);
        const float bNoise = lerp(spatial, lerp(spatial, c + (n - e) * 0.35, decorr), decorr);
        result = float3(rNoise, gNoise, bNoise) * (a * 0.65 * response);
    }

    else if (implementation == 8)
    {
    // 8. Simplex Gradient: a slow curled domain flow animates the triangular
    // gradient field while preserving the original anti-clip behavior.
    const float2 basePosition = pixelPos / size;
    const float flowPhase = animationPhase * 0.43;
    const float2 drift = float2(
        sin(flowPhase * 0.71) * 0.18 + animationPhase * 0.035,
        (1.0 - cos(flowPhase * 0.53)) * 0.18 + animationPhase * 0.025);
    const float2 pp = basePosition + drift;
    const float nMono = EFX_Grain_Simplex2(pp);
    const float3 noise = float3(
        lerp(nMono, EFX_Grain_Simplex2(pp + float2(13.7, 71.3)), decorr),
        lerp(nMono, EFX_Grain_Simplex2(pp + float2(103.1, 7.9)), decorr),
        lerp(nMono, EFX_Grain_Simplex2(pp + float2(29.3, 163.7)), decorr));
    result = noise * (min(saturate(color), 1.0 - saturate(color)) * (a * 4.0 * response));
    }
        }
    }
    return result;
}

// Local film-grain application for the per-effect Override Film Grain contract.
// Returns the grain delta for the effect's raw layer. It is zero when the
// override is off (the Framework already applies grain full-screen), an
// effect-specific diagnostic view is selected, or the resolved implementation
// or amount is inactive. EFX_Grain_Apply bypasses inactive synthesis.
// The delta is scaled by the effect's presence factor so the local grain rides
// exactly the areas where the effect actively contributes.
float3 EFX_Kernel_FilmGrainDelta(bool overrideGrain, EFX_GrainState state, float2 pixelPos,
                                 float3 grainColor, float presence, float timerSeconds, int debugMode)
{
    float3 delta = 0.0.xxx;
    // The uniform gate ([branch]): Override Film Grain off - the default on
    // every effect - and the shared diagnostic views skip the entire grain
    // synthesis dispatch (all ten models inline at this call site; a flatten
    // would evaluate them and keep the zero). The per-pixel presence check
    // stays inside as the contribution-region gate - it is divergent, so it
    // keeps the predicated form (and the complement form preserves the
    // original rejection predicate: NaN <= 0 is false, so a NaN presence
    // remains active exactly as before).
    [branch] if (overrideGrain && debugMode < 6)
    {
        if (!(presence <= 0.0))
        {
            delta = EFX_Grain_Apply(pixelPos, grainColor, state.implementation, state.amount, state.size,
                                    state.anchor, state.shadowReach, state.highlightReach,
                                    state.decorrelation, timerSeconds, state.animationSpeed);
            delta *= saturate(presence);
        }
    }
    return delta;
}

