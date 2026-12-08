#pragma once
// Focused temporal-history core. It owns the shared store-time neighborhood
// clamp and its temporal-feedback distance constant. Keeping this module
// separate prevents history-only consumers from parsing the lighting ray,
// spatial-placement, stochastic-sampling, cross-effect bus, and volumetric code.

#include "EchelonFX_Common.fxh"
#include "EchelonFX_RayTracingColor.fxh"

// Temporal-history parameters and store-clamp implementation. Ray-march
// parameters remain in EchelonFX_RayTracing.fxh.
// Motion-distance decay of the temporal feedback (the uber-RT lineage):
// a reprojection whose fetch moves MOTION_PIXELS or more across the frame
// receives no history at all (the decay saturates there). 256 px is the
// shared decay distance; it suppresses only invalid or teleported vectors.
static const float EFX_RT_TEMPORAL_MOTION_PIXELS = 256.0;

// Padding of the same-depth ghost clamp: the history is confined to the
// payload neighborhood's [min, max] widened by this fraction of the range
// per side. 0.25 is the standard AABB-clip bias of the TAA lineage - wide
// enough to keep legitimate one-texel edge contrasts, tight enough that a
// stale same-depth payload cannot survive the clamp.
static const float EFX_RT_TEMPORAL_CLAMP_PAD = 0.25;

// Variance-moments AABB mode of the store clamp (the variance-moments GI lineage): the
// clamp box becomes the neighborhood mean plus or minus MOMENT_GAMMA times
// the neighborhood standard deviation, relaxed by MOMENT_RELAX times the
// mean per side. The relaxation is scale-free (a fraction of the mean, not
// an absolute epsilon), so a legitimately dark neighborhood never clamps
// its own signal to zero and an HDR radiance neighborhood is not squeezed
// by an absolute constant. 1.25 is the reference's own multiplier.
static const float EFX_RT_TEMPORAL_MOMENT_GAMMA = 1.25;
static const float EFX_RT_TEMPORAL_MOMENT_RELAX = 0.15;

// The 3x3 neighborhood offsets of the ghost clamp, as a constant table:
// indexing by the unrolled loop counter keeps the offsets compile-time
// without integer division/modulo on the index (the compiler's
// PORT-SM4-BITWISE portability rule rejects int div/mod on SM3 targets).
static const float2 EFX_RT_TEMPORAL_CLAMP_OFFSETS[9] = {
    float2(-1.0, -1.0), float2(0.0, -1.0), float2(1.0, -1.0),
    float2(-1.0,  0.0), float2(0.0,  0.0), float2(1.0,  0.0),
    float2(-1.0,  1.0), float2(0.0,  1.0), float2(1.0,  1.0)
};

// Same-depth ghost clamp of the temporal store (the shared math of the
// per-effect StoreHistory passes): confines the payload entering the
// history into its own 3x3 neighborhood box. The depth-rejected history
// resample cannot see color changes, so a same-depth surface whose payload
// genuinely changed (a moved light, a reflection that turned from bright to
// dark) would otherwise keep reprojecting its stale payload for roughly
// 1/(1 - History Weight) frames - the classic same-depth ghost the
// neighborhood clamp is the standard cure for (the YCoCg AABB clip of the
// stochastic-SSR/GI TAA lineage). Clamping at STORE time is both the
// standard form (the accumulated result is confined to its current
// neighborhood before it becomes history) and the only legal one (the
// estimate pass renders into the payload texture, so it cannot sample it;
// the store pass reads the payload and writes the history).
//
// Three clamp modes share the same nine fetches (selected by the per-effect
// "History Clamp" control, default Padded Range):
//   - Padded Range (clampMode 0): the eight-NEIGHBOUR [min, max] box (the
//     center tap is excluded - the store passes read the payload from the
//     same texel the box samples, so a center-inclusive box contained the
//     payload and clamped nothing) widened by 25% of the range per side;
//   - Variance Moments (clampMode 1, the variance-moments GI lineage): the
//     mean -/+ gamma * sigma box, which a one-tap firefly can no longer
//     inflate by its full delta;
//   - YCoCg Variance (clampMode 2, the stochastic-SSR/GI TAA lineage): the
//     same moments box computed in YCoCg (the shared EFX_RT_RGBtoYCoCg
//     helpers), where luma and chroma separate - the chroma channels (where
//     color ghosts are most visible) clamp tightly while the luma channel
//     (where the payload signal lives) keeps its full statistical range, so
//     colored ghost trails suppress harder than the RGB box at the same
//     nine neighborhood fetches. Meaningful only for RGB payloads: the
//     Ambient Occlusion history is a scalar occlusion (YCoCg of a scalar
//     degenerates to the plain variance box, Co = Cg = 0), so that effect's
//     selector deliberately keeps the two-box contract and does not expose
//     the redundant third mode.
// Quality scales the clamp for free: a higher ray count tightens the
// payload neighborhood, so the clamp engages harder exactly where the
// estimate is already cleaner. Callers gate the call on their temporal
// implementation being active - non-temporal configurations store the
// default verbatim form (they never read the history back, so the clamp
// would be dead cost) - with one documented exception: effects whose
// history doubles as a cross-effect bus (the Reflection radiance history
// the GI multi-bounce reads) keep the clamp unconditional, because the bus
// payload is consumed by other effects regardless of the writer's own
// temporal configuration. All fetches are tex2Dlod-based (the shared
// no-implicit-derivative policy). For the AO layout the neighborhood's
// green channel carries the region factor - its range is irrelevant because
// the AO caller clamps the scalar occlusion through the .r component.
float3 EFX_RT_TemporalStoreClamp(float3 payload, float2 uv, sampler2D payloadPoint, int clampMode)
{
    float3 nmin = float3(1.0e9, 1.0e9, 1.0e9);
    float3 nmax = float3(-1.0e9, -1.0e9, -1.0e9);
    float3 moment1 = 0.0.xxx;
    float3 moment2 = 0.0.xxx;
    // The YCoCg moments ride the same nine fetches behind the uniform
    // clampMode branch: at the default modes the conversions never execute
    // (bit-identical to the default loop), and in mode 2 they add two
    // fused multiply-adds per tap - no extra samples.
    float3 yccMoment1 = 0.0.xxx;
    float3 yccMoment2 = 0.0.xxx;
    [unroll] for (int clampTap = 0; clampTap < 9; ++clampTap)
    {
        float3 payloadTap = tex2Dlod(payloadPoint, float4(EFX_ClampUV(uv + EFX_RT_TEMPORAL_CLAMP_OFFSETS[clampTap] * ReShade::PixelSize), 0.0, 0.0)).rgb;
        // Mode-gated accumulation: every mode consumes only its own
        // statistics (padded range needs the min/max box, the two moments
        // modes need their moments), so the uniform-coherent branch skips
        // the other mode's arithmetic per tap (bit-identical output in
        // every mode - the skipped accumulators were dead values there).
        if (clampMode <= 0)
        {
            // The padded-range box excludes the center tap (index 4): the
            // store passes read the payload from the SAME texel of the SAME
            // texture the box is sampled from, so a center-inclusive box
            // always contained the payload (nmin <= payload <= nmax) and the
            // clamp was a mathematical identity - the eight-neighbour box is
            // the actual neighborhood bound (the padding supplies the
            // tolerance). The two moments modes keep all nine taps.
            if (clampTap != 4)
            {
                nmin = min(nmin, payloadTap);
                nmax = max(nmax, payloadTap);
            }
        }
        else if (clampMode == 1)
        {
            // The variance moments ride the same nine fetches: two fused
            // multiply-adds per tap, no extra samples.
            moment1 += payloadTap;
            moment2 += payloadTap * payloadTap;
        }
        else
        {
            float3 yccTap = EFX_RT_RGBtoYCoCg(payloadTap);
            yccMoment1 += yccTap;
            yccMoment2 += yccTap * yccTap;
        }
    }
    if (clampMode >= 2)
    {
        // YCoCg variance mode (the stochastic-SSR/GI TAA lineage): the same
        // guarded moments box in YCoCg. The chroma channels carry almost no
        // neighborhood variance on a stable surface, so their gamma * sigma
        // box is far tighter than an RGB channel box would be - a stale
        // colored payload cannot survive it - while the luma channel keeps
        // the same statistical range the RGB box gave it (the luma signal
        // is where legitimate payload change lives, so over-clamping it
        // would soften real convergence). The payload converts, clamps and
        // converts back; the round trip is exact in float.
        float3 muY = yccMoment1 * (1.0 / 9.0);
        float3 sigmaY = sqrt(max(yccMoment2 * (1.0 / 9.0) - muY * muY, 0.0));
        float3 relaxY = EFX_RT_TEMPORAL_MOMENT_RELAX * abs(muY);
        float3 yccPayload = EFX_RT_RGBtoYCoCg(payload);
        yccPayload = clamp(yccPayload, muY - (EFX_RT_TEMPORAL_MOMENT_GAMMA * sigmaY + relaxY),
                                       muY + (EFX_RT_TEMPORAL_MOMENT_GAMMA * sigmaY + relaxY));
        return EFX_RT_YCoCgtoRGB(yccPayload);
    }
    float3 clampLo, clampHi;
    if (clampMode == 1)
    {
        // Variance-moments mode (the variance-moments GI lineage): the box becomes
        // mean -/+ gamma * sigma, relaxed by a scale-free fraction of the
        // mean. A one-tap firefly inflates the min/max box by its full
        // delta but moves the moments box only by delta/9 * gamma, so a
        // single hot estimate can no longer legitimize its own history
        // spike. sqrt of the clamped moment residual guards the
        // floating-point negative (the same guard the depth-damped RT lineage and the adaptive-thickness reference use).
        float3 mu = moment1 * (1.0 / 9.0);
        float3 sigma = sqrt(max(moment2 * (1.0 / 9.0) - mu * mu, 0.0));
        float3 relax = EFX_RT_TEMPORAL_MOMENT_RELAX * abs(mu);
        clampLo = mu - (EFX_RT_TEMPORAL_MOMENT_GAMMA * sigma + relax);
        clampHi = mu + (EFX_RT_TEMPORAL_MOMENT_GAMMA * sigma + relax);
    }
    else
    {
        // Padded-range mode (the default): the classic [min, max] box
        // widened by 25% of the range per side - the behavior every
        // baseline was recorded with.
        float3 clampPad = (nmax - nmin) * EFX_RT_TEMPORAL_CLAMP_PAD;
        clampLo = nmin - clampPad;
        clampHi = nmax + clampPad;
    }
    return clamp(payload, clampLo, clampHi);
}

// ===========================================================================
// Tier 1 cross-cutting foundations (shared ray/screen-space cores).
//
