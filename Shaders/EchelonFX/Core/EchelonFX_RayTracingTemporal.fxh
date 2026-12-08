#pragma once
// Focused temporal-history core. It owns validated motion-vector reprojection,
// temporal feedback controls, and the shared store-time neighborhood clamp.
// Ray-only consumers do not need to parse this module.

#include "EchelonFX_Common.fxh"
#include "EchelonFX_Motion.fxh"
#include "EchelonFX_RayTracingColor.fxh"

// Temporal-history parameters, validation, and store-clamp implementation.
// Ray-march, optical, and lighting-bus machinery remain in EchelonFX_RayTracing.fxh.

// Relative depth-rejection stiffness of the shared temporal history
// resample: a bilinear tap whose normalized linearized depth differs from
// the receiving surface by this relative amount carries half weight
// (exp2(-k * |dz / z|)). 24 keeps continuous surfaces at full weight while
// an occluder that moved across the reprojection (a much nearer tap) is
// suppressed hard enough that the weight-sum validity floor rejects the
// history.
static const float EFX_RT_TEMPORAL_DEPTH_REJECTION = 24.0;

// Bilinear weight-sum floor of the temporal history resample: below this
// total support the reprojection is treated as a disocclusion and the
// history is rejected outright (the current-frame estimate stands alone
// for that pixel this frame). The ray-traced diffuse-GI lineage uses the same
// class of gate.
static const float EFX_RT_TEMPORAL_MIN_SUPPORT = 0.05;

// Adaptive-feedback model of the temporal resolve (the variance-moments GI lineage):
// at maximum payload divergence the feedback falls to ADAPT_DROP of its
// ceiling. The modulation is lerp(ADAPT_DROP, 1, saturate(1 - divergence *
// ADAPT_GAIN * adaptGain)) where adaptGain is the caller's [0,1] control -
// at the shipped control maximum (1.0) the drop floor is reached at 0.5
// divergence and divergence 0.1 still keeps 96% of the ceiling.
static const float EFX_RT_TEMPORAL_ADAPT_DROP = 0.8;
static const float EFX_RT_TEMPORAL_ADAPT_GAIN = 2.0;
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

// Shared temporal history resolve (the "Temporal ..." ray-tracing
// implementations of the three Lighting effects).
// ---------------------------------------------------------------------------
//
// Depth-difference conventions across this header (each helper documents its
// own contract; this note maps them so callers never mix them up):
//  - the temporal history resample (below) rejects on RELATIVE depth
//    difference (|dz| / depth against EFX_RT_TEMPORAL_DEPTH_REJECTION) -
//    scale-invariant across the depth range;
//  - the spatial filters reject on ABSOLUTE normalized depth difference
//    (caller-supplied threshold against |dz|);
//  - the vegetation gate is depth-relative (threshold = depth x 0.02);
//  - the temporal resample's near-plane floors are absolute constants
//    (depthScale floors at 1.0e-3).

// The spatial bilateral filter: a lightweight 3x3 depth-aware smoothing pass
// applied to the temporally-resolved payload in the composite stage (after the
// temporal accumulation). Reduces per-pixel stochastic noise (the primary
// cause of RT jittering/flickering) without blurring across silhouette edges.
// The strength parameter controls the blend between the unfiltered and the
// filtered payload (0 = unfiltered, 1 = fully filtered). Applied in the
// composite pass rather than the estimate pass so the raw estimate stays
// available in-register for the temporal blend; the filtered payload is the
// visible output, while the history texture retains the unfiltered temporal
// result (the accumulation converges from the temporal validation chain, with
// the spatial filter as a visible-output smoothing pass).
float3 EFX_RT_SpatialFilter(float2 uv, float3 estimate, sampler2D estimatePoint, float centerDepth, float strength, float depthThreshold)
{
    if (strength <= 0.0)
        return estimate;
    float2 px = ReShade::PixelSize;
    float3 accum = estimate;
    float weightSum = 1.0;
    [unroll]
    for (int y = -1; y <= 1; ++y)
    {
        [unroll]
        for (int x = -1; x <= 1; ++x)
        {
            // Skip the center tap via a positive if-guard (not continue):
            // fxc's unroll-termination proof rejects [unroll] loops containing
            // break/continue with X3511 at runtime even though it compiles
            // offline; the if-guard is the documented-safe form.
            if (!(x == 0 && y == 0))
            {
                float2 sampleUV = EFX_ClampUV(uv + float2(x, y) * px);
                float sampleDepth = EFX_SampleDepth(sampleUV);
                float depthWeight = exp2(-abs(sampleDepth - centerDepth) / max(depthThreshold, 1e-4));
                float4 sampleTap = tex2Dlod(estimatePoint, float4(sampleUV, 0.0, 0.0));
                float3 sampleEst = sampleTap.rgb;
                // Coverage gate: the payload layouts store the resolved region
                // factor in alpha (a neighbor outside the depth range carries
                // rgb = 0 by contract), so the tap's alpha scales its weight -
                // a miss contributes nothing to either sum instead of averaging
                // its zero payload into the estimate at every depth-range
                // boundary (the exact failure the scalar form's green-slot gate
                // documents; the sole RGB-form consumer's payload alpha carries
                // the same region factor).
                float tapCoverage = saturate(sampleTap.a);
                float3 colorDelta = abs(sampleEst - estimate);
                float colorWeight = tapCoverage / (1.0 + max(max(colorDelta.x, colorDelta.y), colorDelta.z));
                accum += sampleEst * depthWeight * colorWeight;
                weightSum += depthWeight * colorWeight;
            }
        }
    }
    float3 filtered = accum / max(weightSum, EFX_EPSILON);
    return lerp(estimate, filtered, saturate(strength));
}

// Scalar counterpart of EFX_RT_SpatialFilter for the single-channel temporal
// payloads (the Ambient Occlusion occlusion field, whose RG16F handoff stores
// the resolved region factor in the green slot per the temporal contract).
// The RGB form's per-channel color-disagreement weight would read that region
// slot as payload data and damp every tap by a constant |region - occlusion|
// term, so this form compares the payload channel only - which is exactly the
// behavior the RGB form implements for a replicated scalar (its max-channel
// delta of (p, p, p) inputs is the scalar delta), i.e. the AO filter's
// pre-consolidation semantics. Same contract as the RGB form otherwise: the
// same 3x3 depth-rejected bilateral, 0 = unfiltered, 1 = fully filtered,
// strength <= 0 returns the estimate untouched.
float EFX_RT_SpatialFilterScalar(float2 uv, float estimate, sampler2D estimatePoint,
                                 float centerDepth, float strength, float depthThreshold)
{
    if (strength <= 0.0)
        return estimate;
    float2 px = ReShade::PixelSize;
    float accum = estimate;
    float weightSum = 1.0;
    [unroll]
    for (int y = -1; y <= 1; ++y)
    {
        [unroll]
        for (int x = -1; x <= 1; ++x)
        {
            // Skip the center tap via a positive if-guard (not continue):
            // fxc's unroll-termination proof rejects [unroll] loops containing
            // break/continue with X3511 at runtime even though it compiles
            // offline; the if-guard is the documented-safe form.
            if (!(x == 0 && y == 0))
            {
                float2 sampleUV = EFX_ClampUV(uv + float2(x, y) * px);
                float sampleDepth = EFX_SampleDepth(sampleUV);
                float depthWeight = exp2(-abs(sampleDepth - centerDepth) / max(depthThreshold, 1e-4));
                float4 sampleTex = tex2Dlod(estimatePoint, float4(sampleUV, 0.0, 0.0));
                float sampleEst = sampleTex.r;
                // Value-disagreement weight (the RGB form's color-disagreement
                // weight on a scalar payload): 1/(1 + |delta|) is SM3-safe and
                // gracefully reduces weight at large deltas without zeroing.
                float valueWeight = 1.0 / (1.0 + abs(sampleEst - estimate));
                // Region-slot gate: the handoff's green slot carries the resolved
                // region factor, so a neighbor outside the depth range stores a
                // zero payload by contract - without this gate its zero leaked
                // into the estimate at every depth-range boundary.
                valueWeight *= saturate(sampleTex.g);
                accum += sampleEst * depthWeight * valueWeight;
                weightSum += depthWeight * valueWeight;
            }
        }
    }
    float filtered = accum / max(weightSum, EFX_EPSILON);
    return lerp(estimate, filtered, saturate(strength));
}

// Validated temporal history fetch shared by every temporal implementation.
// The per-effect payload semantics differ (indirect radiance, occlusion,
// confidence-weighted reflection contrast), but the validation chain is
// identical and lives here exactly once:
//
//   1. the framework motion-vector publication must be current-frame
//      (the caller checks EFX_Motion_Published before calling - an expired
//      publication never reaches this helper, so no stale-vector frame can
//      reproject);
//   2. the published vector must carry the explicit validity flag, and -
//      when the effect's Override Motion Vectors toggle is on - meet the
//      consumer-side confidence threshold (a negative threshold means the
//      contract default: rely on the provider's publish-side gate);
//   3. the reprojection target must stay inside the half-texel-inset frame
//      (out-of-bounds coordinates are rejected, never wrapped);
//   4. the history texel must carry the previous frame's exact frame tag,
//      so history left behind by a disabled technique, a re-ordering or a
//      scene change that stopped the effect can never look fresh
//      (callers additionally poison the store during diagnostic frames);
//      the tag channel is part of the per-effect payload layout: RGBA16F
//      stores keep it in alpha, the Ambient Occlusion RG16F store keeps it
//      in green (an RG16F sampler fills alpha with 1, so a blind alpha
//      check would reject every texel - the tagInGreen parameter selects
//      the channel the layout actually carries);
//   5. the history is resampled with a depth-rejected bilinear filter:
//      each of the four surrounding texels is weighted by its depth
//      agreement with the receiving surface, so an occluder that moved
//      across the reprojection cannot pull its (no longer visible)
//      history along, and a failed weight-sum support floor rejects the
//      history as a disocclusion.
//   The SAME-DEPTH GHOST cure (step 6 of the original design) lives in the
//   per-effect STORE pass, not here: the depth-rejected resample above
//   cannot see color changes, so a same-depth surface whose payload
//   genuinely changed would otherwise smear its stale payload for roughly
//   1/(1 - History Weight) frames. The store clamps the payload into its
//   own neighborhood box (padded range, or variance moments) through
//   EFX_RT_TemporalStoreClamp below BEFORE it enters the history - the
//   standard TAA clamp form, and the only legal placement (the estimate
//   pass renders into the payload texture, so it cannot sample it; the
//   store pass reads the payload and writes the history, which is the
//   documented pass split).
//
// Returns float4(rgb = the validated history payload, a = the FINAL feedback
// factor in [0,1] - the caller's History Weight ceiling scaled by the
// resample support and, when enabled, the adaptive-feedback and
// motion-distance decay modulations below); callers blend with
// lerp(currentEstimate, history.rgb, history.a), so a rejected history
// degrades to the current-frame estimate. All fetches are tex2Dlod-based
// (the shared no-implicit-derivative policy).
float4 EFX_RT_TemporalHistory(float2 uv, float receiverDepth,
                              sampler2D historyPoint,
                              float4 motion, float frameCount,
                              float confidenceThreshold,
                              bool tagInGreen,
                              bool unitIntervalPayload,
                              float3 currentPayload,
                              float historyWeight,
                              float adaptGain,
                              float motionDecayGain,
                              float catmullStrength)
{
    float4 result = float4(0.0, 0.0, 0.0, 0.0);
    if (frameCount <= 0)
        return result;
    if (!EFX_Motion_IsValid(motion))
        return result;
    if (confidenceThreshold >= 0.0 && EFX_Motion_Confidence(motion) < confidenceThreshold)
        return result;
    float2 previousUV = EFX_Motion_PreviousUV(uv, motion);
    float2 halfTexel = ReShade::PixelSize * 0.5;
    if (previousUV.x < halfTexel.x || previousUV.y < halfTexel.y ||
        previousUV.x > 1.0 - halfTexel.x || previousUV.y > 1.0 - halfTexel.y)
        return result;
    // Depth-rejected bilinear resample around the reprojected location.
    // The four taps sit on exact texel centers, so the point fetches return
    // the texels themselves and the manual weights reproduce bilinear
    // filtering with per-tap rejection.
    float2 frameSize = float2(BUFFER_WIDTH, BUFFER_HEIGHT);
    float2 texelUV = previousUV * frameSize - 0.5;
    float2 lowerTexel = (floor(texelUV) + 0.5) / frameSize;
    float2 fracPart = frac(texelUV);
    float2 texelStep = ReShade::PixelSize;
    float2 uv00 = EFX_ClampUV(lowerTexel);
    float2 uv10 = EFX_ClampUV(lowerTexel + float2(texelStep.x, 0.0));
    float2 uv01 = EFX_ClampUV(lowerTexel + float2(0.0, texelStep.y));
    float2 uv11 = EFX_ClampUV(lowerTexel + texelStep);
    float4 c00 = tex2Dlod(historyPoint, float4(uv00, 0.0, 0.0));
    float4 c10 = tex2Dlod(historyPoint, float4(uv10, 0.0, 0.0));
    float4 c01 = tex2Dlod(historyPoint, float4(uv01, 0.0, 0.0));
    float4 c11 = tex2Dlod(historyPoint, float4(uv11, 0.0, 0.0));
    // History freshness: every texel of the store carries the frame tag of
    // the frame that wrote it, so one tap's tag validates the whole store.
    // RGBA16F layouts carry the tag in alpha; the RG16F AO layout carries it
    // in green (its alpha is the sampler's constant 1.0 fill).
    float expectedTag = EFX_FrameTag(EFX_PreviousFrameIndex((int)frameCount));
    if (abs((tagInGreen ? c00.g : c00.a) - expectedTag) >= 0.25)
        return result;
    // Per-tap depth agreement with the receiving surface (relative form, so
    // the rejection is scale-invariant across the depth range).
    float depthScale = max(receiverDepth, 1.0e-3);
    float4 tapDepths = float4(EFX_SampleDepth(uv00), EFX_SampleDepth(uv10),
                              EFX_SampleDepth(uv01), EFX_SampleDepth(uv11));
    float4 weights = float4((1.0 - fracPart.x) * (1.0 - fracPart.y),
                            fracPart.x * (1.0 - fracPart.y),
                            (1.0 - fracPart.x) * fracPart.y,
                            fracPart.x * fracPart.y)
        * exp2(-abs(tapDepths - receiverDepth) / depthScale * EFX_RT_TEMPORAL_DEPTH_REJECTION);
    float weightSum = dot(weights, 1.0);
    // Negated comparison: `(weightSum < min)` is false for a NaN sum and
    // would let NaN history weights flow into the feedback path; the
    // `!(x >= min)` form rejects NaN as well (SM3-safe, no intrinsic).
    if (!(weightSum >= EFX_RT_TEMPORAL_MIN_SUPPORT))
        return result;
    float3 history = (c00.rgb * weights.x + c10.rgb * weights.y
                    + c01.rgb * weights.z + c11.rgb * weights.w) / weightSum;
    // History data-valid flooring (the stochastic lineage):
    // guard against the degenerate zero-history case (numerical error, empty
    // store) so the caller's lerp never blends toward exactly zero. The
    // EFX_EPSILON floor is below any visible banding threshold and is a no-op
    // on any stable-history pixel (stable history is always >> EFX_EPSILON).
    // ONLY the unit-interval payload layout (ambient occlusion's [0,1]
    // occlusion) applies it: SSGI's extended-range radiance has legitimate
    // values above 1.0 that the floor would clamp away (bright indirect
    // bounce would flatten toward black history).
    if (unitIntervalPayload)
        history = max(history, EFX_EPSILON.xxx);
    // Catmull-Rom history sharpening (the adaptive-thickness lineages' Catmull-Rom history
    // sampling, applied as a 0-extra-fetch Laplacian sharpen on the existing
    // 4-tap bilinear resample): sharpens the reprojected history toward the
    // weighted center and away from the unweighted corner average, reducing
    // the temporal blur cascade on high-feedback configurations. The 4 corner
    // samples are already fetched and depth-rejected above, so this adds zero
    // extra texture fetches. 0 (the default) is bit-identical to bilinear.
    if (catmullStrength > 0.0)
    {
        float3 cornerAvg = (c00.rgb + c10.rgb + c01.rgb + c11.rgb) * 0.25;
        // The unit-interval layout keeps its saturate so the Laplacian
        // overshoot can never leave the [0,1] occlusion domain; the
        // radiance/contrast layouts keep their documented extended/signed
        // domains (their own documented clamps govern, not this stage).
        history = unitIntervalPayload
            ? saturate(history + catmullStrength * (history - cornerAvg))
            : history + catmullStrength * (history - cornerAvg);
    }
    // Feedback model: the caller's History Weight is the ceiling; every
    // modulation below only ever decreases the blend (never amplifies past
    // the user's ghosting bound):
    //   - the resample support (the depth-rejected weight sum) scales the
    //     ceiling exactly as the round-2 contract did;
    //   - adaptive feedback (the variance-moments GI lineage): the max-component
    //     divergence between the validated history and the in-register
    //     current-frame estimate drops the feedback toward 80% of the
    //     ceiling, so a genuinely changing payload re-converges faster
    //     without giving up the noise resolution of the ceiling. The
    //     divergence is a zero-fetch signal (the estimate is already in
    //     register); the scalar RG16F layout compares the payload channel
    //     only, because its green channel carries the frame tag rather
    //     than payload data;
    //   - motion-distance decay (the uber-RT lineage): a reprojection
    //     that moves the fetch far across the frame decays the feedback to
    //     zero, cutting the smear a noisy vector leaves on fast pans.
    // With adaptGain == 0 and motionDecayGain == 0 the product reduces to
    // the exact round-2 form HistoryWeight * saturate(weightSum) - the
    // shipped default is bit-identical to that baseline.
    float feedback = historyWeight * saturate(weightSum);
    if (adaptGain > 0.0)
    {
        float divergence = tagInGreen
            ? abs(history.r - currentPayload.r)
            : max(abs(history.r - currentPayload.r),
                  max(abs(history.g - currentPayload.g), abs(history.b - currentPayload.b)));
        feedback *= lerp(EFX_RT_TEMPORAL_ADAPT_DROP, 1.0,
                         saturate(1.0 - divergence * EFX_RT_TEMPORAL_ADAPT_GAIN * adaptGain));
    }
    if (motionDecayGain > 0.0)
    {
        // Reprojection distance in pixels: the canonical PreviousUV delta
        // convention (uv + motion.rg) scaled by the frame size. The scaling
        // rides INSIDE the length so the result stays a scalar (an implicit
        // vector truncation would feed the scalar feedback).
        float motionPixels = length(motion.rg * float2(BUFFER_WIDTH, BUFFER_HEIGHT));
        feedback *= 1.0 - saturate(motionPixels / EFX_RT_TEMPORAL_MOTION_PIXELS) * motionDecayGain;
    }
    return float4(history, saturate(feedback));
}
