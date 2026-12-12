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

EchelonFX | Film Grain

The shared film-grain synthesis family and its ten selectable implementation
paths.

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
                       float decorrelation, float timerSeconds)
{
    implementation = EFX_Grain_ResolveImplementation(implementation);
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
        return (pow(max(noise, 0.0), 2.2) - (1.0 / 3.2)) * (a * response);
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
        float levels = 1.0 + 0.5 * (1.0 + pow(max(1.0 - a, 0.0), 2.0) * 255.0);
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

// Local film-grain application for the per-effect Override Film Grain contract.
// Returns the grain delta to add to the effect's raw layer; exactly zero when
// the override is off (the framework's own full-screen FilmGrain pass already
// covers the frame - a second global application would double the grain), when
// an effect-specific diagnostic view (6 and above) is selected, or when the
// resolved
// implementation/amount is inert (EFX_Grain_Apply bypasses before any hash).
// The delta is scaled by the effect's presence factor so the local grain rides
// exactly the areas where the effect actively contributes.
float3 EFX_Kernel_FilmGrainDelta(bool overrideGrain, EFX_GrainState state, float2 pixelPos,
                                 float3 grainColor, float presence, float timerSeconds, int debugMode)
{
    // The presence guard is inside the shared helper (not just at consumer
    // call sites) so every consumer gets the lazy synthesis skip for free:
    // at presence <= 0 the return is provably exactly 0 (delta * saturate(0),
    // and every grain implementation is finite - the Box-Muller / quasi-HDR
    // helpers floor their denominators), so the hash/noise evaluation itself
    // is skipped instead of running and being multiplied by zero
    // (bit-identical output; the majority of most frames never pays it).
    if (!overrideGrain || debugMode >= 6 || presence <= 0.0)
        return 0.0.xxx;
    float3 delta = EFX_Grain_Apply(pixelPos, grainColor, state.implementation, state.amount, state.size,
                                   state.anchor, state.shadowReach, state.highlightReach,
                                   state.decorrelation, timerSeconds);
    return delta * saturate(presence);
}

