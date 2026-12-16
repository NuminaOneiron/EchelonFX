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

EchelonFX | Upsampling

Depth-aware reconstruction helpers used by consumers that reconstruct
lower-resolution layers.

===============================================================================*/


#pragma once
#include "EchelonFX_Common.fxh"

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

// RGBA reconstruction for reduced-resolution estimators that carry both a
// signal and its active-region/confidence factor. The coarse guide stores the
// representative linear depth in R and the footprint's depth range in A.
// Depth-range attenuation reduces support from coarse cells that straddle
// silhouettes; a deterministic strongest-depth fallback handles disocclusion.
float4 EFX_BilateralUpsampleRGBA(float2 uv, float receiverDepth,
                                 sampler2D coarsePoint, sampler2D coarseGuidePoint,
                                 float2 coarseTexel, float depthThreshold)
{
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
    float4 g00 = tex2Dlod(coarseGuidePoint, float4(uv00, 0.0, 0.0));
    float4 g10 = tex2Dlod(coarseGuidePoint, float4(uv10, 0.0, 0.0));
    float4 g01 = tex2Dlod(coarseGuidePoint, float4(uv01, 0.0, 0.0));
    float4 g11 = tex2Dlod(coarseGuidePoint, float4(uv11, 0.0, 0.0));

    float4 weights = float4((1.0 - fracPart.x) * (1.0 - fracPart.y),
                            fracPart.x * (1.0 - fracPart.y),
                            (1.0 - fracPart.x) * fracPart.y,
                            fracPart.x * fracPart.y);
    float depthScale = max(receiverDepth, 0.05);
    float relativeThreshold = max(depthThreshold, 1.0e-4);
    weights *= float4(
        EFX_Upsample_DepthWeight(g00.r, receiverDepth, relativeThreshold),
        EFX_Upsample_DepthWeight(g10.r, receiverDepth, relativeThreshold),
        EFX_Upsample_DepthWeight(g01.r, receiverDepth, relativeThreshold),
        EFX_Upsample_DepthWeight(g11.r, receiverDepth, relativeThreshold));
    weights *= exp2(-float4(g00.a, g10.a, g01.a, g11.a)
                    / (depthScale * relativeThreshold));

    float weightSum = weights.x + weights.y + weights.z + weights.w;
    if (weightSum >= 1.0e-4)
        return (c00 * weights.x + c10 * weights.y
              + c01 * weights.z + c11 * weights.w) / weightSum;

    // Keep the fallback deterministic and choose the most depth-compatible
    // footprint rather than blending unrelated foreground/background payloads.
    if (weights.y >= weights.x && weights.y >= weights.z && weights.y >= weights.w)
        return c10;
    if (weights.z >= weights.x && weights.z >= weights.y && weights.z >= weights.w)
        return c01;
    if (weights.w >= weights.x && weights.w >= weights.y && weights.w >= weights.z)
        return c11;
    return c00;
}

