/*===============================================================================

EchelonFX | Unified Spatiotemporal Radiance Reservoir

Shared screen-space radiance reuse contract for compatible lighting effects.

The current implementation is a conservative radiance-estimate reservoir:
it aggregates the current estimator, depth-compatible neighboring estimates,
and validated motion-reprojected history. It is not a full path-level ReSTIR
implementation because ReShade effects do not expose renderer sampling PDFs,
a complete material buffer, or off-screen scene geometry.

===============================================================================*/

#pragma once
#include "ReShade.fxh"
#include "ReShadeUI.fxh"
#include "EchelonFX_Common.fxh"
#include "EchelonFX_Motion.fxh"

// ---------------------------------------------------------------------------
// Shared reservoir resources.
// Resolved is a full-resolution per-frame scratch target (pooled); RGB carries
// radiance and A carries effective sample mass. History stores the previous
// Resolved (RGBA16F, pooled): RGB = selected candidate X; A = represented
// sample mass M. Weights (R16F, pooled): accumulated candidate weight W.
// Persistent History (RGBA16F): RGB = selected candidate X; A = accumulated W.
// Persistent HistoryMeta (RGBA16F): X = receiver depth, Y = frame tag,
// Z = frame epoch, W = packed history-interface version + represented mass M.
// Each consumer owns its persistent history. The pooled Resolved and Weights
// scratch targets are shared because ReShade executes effect techniques serially.
// ---------------------------------------------------------------------------
// Shared current-contribution handoff. Each consumer writes this texture,
// resolves immediately, composites, and only then does the next effect run.
// Consumer histories remain isolated; only this per-frame scratch is shared.
texture2D EchelonFX_USRR_Current < pooled = true; >
{
    Width = BUFFER_WIDTH;
    Height = BUFFER_HEIGHT;
    Format = RGBA16F;
};
sampler2D EFX_USRR_CurrentPoint
{
    Texture = EchelonFX_USRR_Current;
    AddressU = CLAMP; AddressV = CLAMP;
    MagFilter = POINT; MinFilter = POINT;
};

// Shared octahedral receiver-normal scratch for surface-bound consumers that
// reconstruct normals during a prepass/estimate pass (currently GI and
// Virtual Lights). It is overwritten by each consumer before its resolve.
texture2D EchelonFX_USRR_NormalCurrent < pooled = true; >
{
    Width = BUFFER_WIDTH;
    Height = BUFFER_HEIGHT;
    Format = RG16F;
};
sampler2D EFX_USRR_NormalCurrentPoint
{
    Texture = EchelonFX_USRR_NormalCurrent;
    AddressU = CLAMP; AddressV = CLAMP;
    MagFilter = POINT; MinFilter = POINT;
};

texture2D EchelonFX_USRR_Resolved < pooled = true; >
{
    Width = BUFFER_WIDTH;
    Height = BUFFER_HEIGHT;
    Format = RGBA16F;
};
sampler2D EFX_USRR_ResolvedPoint
{
    Texture = EchelonFX_USRR_Resolved;
    AddressU = CLAMP; AddressV = CLAMP;
    MagFilter = POINT; MinFilter = POINT;
};

texture2D EchelonFX_USRR_Weights < pooled = true; >
{
    Width = BUFFER_WIDTH;
    Height = BUFFER_HEIGHT;
    Format = R16F;
};
sampler2D EFX_USRR_WeightsPoint
{
    Texture = EchelonFX_USRR_Weights;
    AddressU = CLAMP; AddressV = CLAMP;
    MagFilter = POINT; MinFilter = POINT;
};



texture2D EchelonFX_USRR_History < pooled = false; >
{
    Width = BUFFER_WIDTH;
    Height = BUFFER_HEIGHT;
    Format = RGBA16F;
};
sampler2D EFX_USRR_HistoryPoint
{
    Texture = EchelonFX_USRR_History;
    AddressU = CLAMP; AddressV = CLAMP;
    MagFilter = POINT; MinFilter = POINT;
};

texture2D EchelonFX_USRR_HistoryMeta < pooled = false; >
{
    Width = BUFFER_WIDTH;
    Height = BUFFER_HEIGHT;
    Format = RGBA16F;
};
sampler2D EFX_USRR_HistoryMetaPoint
{
    Texture = EchelonFX_USRR_HistoryMeta;
    AddressU = CLAMP; AddressV = CLAMP;
    MagFilter = POINT; MinFilter = POINT;
};

static const float EFX_USRR_MAX_RESERVOIR_MASS = 8.0;
// Increment when the history channel layout or interpretation changes.
static const float EFX_USRR_HISTORY_INTERFACE_VERSION = 2.0;

// ---------------------------------------------------------------------------
// Candidate target and weighted reservoir selection.
// The target is a bounded luminance proxy. ReShade does not expose the source
// renderer's proposal PDFs or complete material/path state, so this is a
// reservoir over screen-space GI estimates, not unbiased path-level ReSTIR.
// ---------------------------------------------------------------------------
float EFX_USRR_Target(float3 radiance)
{
    const float luminance = dot(max(radiance, 0.0), float3(0.2126, 0.7152, 0.0722));
    return max(saturate(luminance), 1.0e-4);
}

// Deterministic per-pixel/per-frame random stream for weighted selection.
float EFX_USRR_RandomSeed(float2 uv, int frameCount)
{
    const float2 pixel = uv / ReShade::PixelSize;
    return frac(sin(dot(pixel, float2(12.9898, 78.233))
                    + float(frameCount) * 37.719) * 43758.5453);
}
float EFX_USRR_NextRandom(inout float state)
{
    state = frac(state * 1.61803398875 + 0.13787);
    return state;
}

// Weighted reservoir replacement. CandidateWeight contributes to W; candidate
// mass contributes to M. A candidate replaces the selection with probability
// candidateWeight / newWeightSum.
void EFX_USRR_Update(inout float3 selectedRadiance,
                    inout float weightSum,
                    inout float representedMass,
                    float3 candidateRadiance,
                    float candidateWeight,
                    float candidateMass,
                    float randomValue)
{
    if (candidateWeight <= 0.0 || candidateMass <= 0.0)
        return;

    const float newWeightSum = weightSum + candidateWeight;
    if (randomValue * newWeightSum < candidateWeight)
        selectedRadiance = candidateRadiance;

    weightSum = newWeightSum;
    representedMass += candidateMass;
}

// Relative linearized-depth compatibility with smooth falloff.
float EFX_USRR_DepthCompatibility(float receiverDepth, float candidateDepth, float relativeThreshold)
{
    if (candidateDepth >= 0.99999 || receiverDepth >= 0.99999)
        return 0.0;

    const float tolerance = max(relativeThreshold, 0.001) * max(receiverDepth, 0.05);
    const float delta = abs(candidateDepth - receiverDepth);
    if (delta >= tolerance)
        return 0.0;

    return 1.0 - smoothstep(tolerance * 0.5, tolerance, delta);
}

// Pack the history interface version and represented mass into HistoryMeta.w.
float EFX_USRR_EncodeHistoryMeta(float representedMass)
{
    return EFX_USRR_HISTORY_INTERFACE_VERSION * 16.0
         + clamp(representedMass, 0.0, EFX_USRR_MAX_RESERVOIR_MASS);
}
float EFX_USRR_HistoryMetaVersion(float packedValue)
{
    return floor(packedValue / 16.0);
}
float EFX_USRR_HistoryMetaMass(float packedValue)
{
    const float version = EFX_USRR_HistoryMetaVersion(packedValue);
    return clamp(packedValue - version * 16.0, 0.0, EFX_USRR_MAX_RESERVOIR_MASS);
}

// Combine the current GI estimate, a validated reprojected reservoir and up
// to four depth-compatible spatial estimates. Confidence scales W and M
// together. Temporal reuse employs the same luminance target, so the old
// selected candidate's target ratio cancels; no unavailable renderer proposal
// PDF is assumed.
//
// Output RGB = selected candidate X, A = represented sample mass M; out W = sum.
float4 EFX_USRR_Resolve(float4 current, float2 uv, int frameCount, float centerDepth,
                        float4 leftSample, float leftDepth,
                        float4 rightSample, float rightDepth,
                        float4 upSample, float upDepth,
                        float4 downSample, float downDepth,
                        float4 settings0, float4 settings1,
                        out float weightSum)
{
    weightSum = 0.0;
    if (current.a <= 0.0)
        return float4(current.rgb, 0.0);

    float representedMass = 0.0;
    float3 selectedRadiance = current.rgb;
    float randomState = EFX_USRR_RandomSeed(uv, frameCount);

    // The current GI estimate always seeds the reservoir.
    EFX_USRR_Update(selectedRadiance, weightSum, representedMass,
                    current.rgb, EFX_USRR_Target(current.rgb), 1.0, 0.0);

    const float temporalReuse = saturate(settings0.y);
    const float spatialReuse = saturate(settings0.z);
    const float relativeDepthThreshold = max(settings1.x, 0.001);
    const float motionConfidenceThreshold = saturate(settings1.y);

    // Temporal reuse requires a fresh shared motion publication, a valid and
    // confident vector, in-frame reprojection, matching frame/epoch/version,
    // and a depth-compatible receiver. History stores selected X and old W.
    if (temporalReuse > 0.0 && frameCount > 0 && EFX_Motion_Published(frameCount))
    {
        const float4 motion = EFX_Motion_Sample(uv);
        if (EFX_Motion_IsValid(motion))
        {
            const float motionConfidence = EFX_Motion_Confidence(motion);
            float2 previousUV;
            if (motionConfidence >= motionConfidenceThreshold
                && EFX_Motion_ReprojectionInFrame(uv, motion, previousUV))
            {
                const float4 meta = tex2Dlod(EFX_USRR_HistoryMetaPoint,
                                             float4(previousUV, 0.0, 0.0));
                const int previousFrame = EFX_PreviousFrameIndex(frameCount);
                const bool frameMatches =
                    abs(meta.y - EFX_FrameTag(previousFrame)) < 0.25
                    && abs(meta.z - EFX_FrameEpoch(previousFrame)) < 0.25;
                const float metaVersion = EFX_USRR_HistoryMetaVersion(meta.w);

                if (abs(metaVersion - EFX_USRR_HISTORY_INTERFACE_VERSION) < 0.05
                    && frameMatches)
                {
                    const float depthCompatibility = EFX_USRR_DepthCompatibility(
                        centerDepth, meta.x, relativeDepthThreshold);
                    if (depthCompatibility > 0.0)
                    {
                        const float4 previousReservoir = tex2Dlod(
                            EFX_USRR_HistoryPoint, float4(previousUV, 0.0, 0.0));
                        const float previousMass = EFX_USRR_HistoryMetaMass(meta.w);
                        const float reuseFactor = temporalReuse * motionConfidence
                                                * depthCompatibility;
                        const float temporalWeight = max(previousReservoir.a, 0.0)
                                                   * reuseFactor;
                        const float temporalMass = previousMass * reuseFactor;

                        EFX_USRR_Update(selectedRadiance, weightSum, representedMass,
                                        previousReservoir.rgb, temporalWeight,
                                        temporalMass, EFX_USRR_NextRandom(randomState));
                    }
                }
            }
        }
    }

    // Spatial inputs are raw current-frame GI estimates (one proposal each).
    // Their alpha channel is the GI region-validity factor.
    if (spatialReuse > 0.0)
    {
        const float leftMass = spatialReuse * saturate(leftSample.a)
            * EFX_USRR_DepthCompatibility(centerDepth, leftDepth, relativeDepthThreshold);
        EFX_USRR_Update(selectedRadiance, weightSum, representedMass,
                        leftSample.rgb, EFX_USRR_Target(leftSample.rgb) * leftMass,
                        leftMass, EFX_USRR_NextRandom(randomState));

        const float rightMass = spatialReuse * saturate(rightSample.a)
            * EFX_USRR_DepthCompatibility(centerDepth, rightDepth, relativeDepthThreshold);
        EFX_USRR_Update(selectedRadiance, weightSum, representedMass,
                        rightSample.rgb, EFX_USRR_Target(rightSample.rgb) * rightMass,
                        rightMass, EFX_USRR_NextRandom(randomState));

        const float upMass = spatialReuse * saturate(upSample.a)
            * EFX_USRR_DepthCompatibility(centerDepth, upDepth, relativeDepthThreshold);
        EFX_USRR_Update(selectedRadiance, weightSum, representedMass,
                        upSample.rgb, EFX_USRR_Target(upSample.rgb) * upMass,
                        upMass, EFX_USRR_NextRandom(randomState));

        const float downMass = spatialReuse * saturate(downSample.a)
            * EFX_USRR_DepthCompatibility(centerDepth, downDepth, relativeDepthThreshold);
        EFX_USRR_Update(selectedRadiance, weightSum, representedMass,
                        downSample.rgb, EFX_USRR_Target(downSample.rgb) * downMass,
                        downMass, EFX_USRR_NextRandom(randomState));
    }

    // Bound persistent state; scaling W and M together preserves the estimate.
    if (representedMass > EFX_USRR_MAX_RESERVOIR_MASS)
    {
        const float scale = EFX_USRR_MAX_RESERVOIR_MASS / representedMass;
        representedMass *= scale;
        weightSum *= scale;
    }

    return float4(selectedRadiance, representedMass);
}

// Reconstruct the estimate from selected candidate X, total weight W and mass M.
float3 EFX_USRR_Estimate(float4 reservoir, float weightSum)
{
    const float normalization = max(
        reservoir.a * EFX_USRR_Target(reservoir.rgb), 1.0e-5);
    return reservoir.rgb * (max(weightSum, 0.0) / normalization);
}


// ---------------------------------------------------------------------------
// Shared normal validation and generic signed/unsigned contribution resolve.
// Surface-bound consumers supply receiver normals; volumetric consumers pass
// useNormalValidation=false and rely on depth compatibility. Each effect owns
// persistent history, while the pooled resolve targets are shared across
// serial ReShade techniques.
// ---------------------------------------------------------------------------
static const float EFX_USRR_NORMAL_DOT_MIN = 0.75;
static const float EFX_USRR_NORMAL_DOT_FULL = 0.95;

float2 EFX_USRR_EncodeNormal(float3 normal)
{
    const float normalLengthSq = dot(normal, normal);
    if (normalLengthSq < 1.0e-5)
        return float2(2.0, 2.0);
    normal *= rsqrt(normalLengthSq);
    normal /= max(abs(normal.x) + abs(normal.y) + abs(normal.z), 1.0e-5);
    float2 encoded = normal.xy;
    if (normal.z < 0.0)
    {
        const float2 signs = float2(encoded.x >= 0.0 ? 1.0 : -1.0,
                                    encoded.y >= 0.0 ? 1.0 : -1.0);
        encoded = (1.0 - abs(encoded.yx)) * signs;
    }
    return encoded;
}

float3 EFX_USRR_DecodeNormal(float2 encoded)
{
    if (any(abs(encoded) > 1.5))
        return 0.0.xxx;
    float3 normal = float3(encoded, 1.0 - abs(encoded.x) - abs(encoded.y));
    if (normal.z < 0.0)
    {
        const float2 signs = float2(normal.x >= 0.0 ? 1.0 : -1.0,
                                    normal.y >= 0.0 ? 1.0 : -1.0);
        normal.xy = (1.0 - abs(normal.yx)) * signs;
    }
    return normal * rsqrt(max(dot(normal, normal), 1.0e-5));
}

float EFX_USRR_NormalCompatibility(float3 receiverNormal, float3 candidateNormal,
                                    bool useNormalValidation)
{
    if (!useNormalValidation)
        return 1.0;
    const float receiverLength = dot(receiverNormal, receiverNormal);
    const float candidateLength = dot(candidateNormal, candidateNormal);
    if (receiverLength < 1.0e-4 || candidateLength < 1.0e-4)
        return 0.0;
    const float alignment = saturate(dot(receiverNormal * rsqrt(receiverLength),
                                         candidateNormal * rsqrt(candidateLength)));
    return smoothstep(EFX_USRR_NORMAL_DOT_MIN, EFX_USRR_NORMAL_DOT_FULL, alignment);
}

// Resolve a current estimate, an optional motion-reprojected reservoir and up
// to four depth/normal-compatible neighbors. Signed mode uses a unit target,
// preserving darkening as well as additive radiance. The previous reservoir's
// W is already target-weighted, so its target ratio cancels during reuse.
float4 EFX_USRR_ResolveCandidates(
    float4 current, float2 uv, int frameCount, float centerDepth, float3 centerNormal,
    float4 previousReservoir, float4 previousMeta, float3 previousNormal,
    float4 motion, bool motionPublished,
    float4 leftSample, float leftDepth, float3 leftNormal,
    float4 rightSample, float rightDepth, float3 rightNormal,
    float4 upSample, float upDepth, float3 upNormal,
    float4 downSample, float downDepth, float3 downNormal,
    float4 settings0, float4 settings1,
    bool useNormalValidation, bool signedContribution,
    out float weightSum)
{
    weightSum = 0.0;
    if (current.a <= 0.0)
        return float4(current.rgb, 0.0);

    float representedMass = 0.0;
    float3 selectedRadiance = current.rgb;
    float randomState = EFX_USRR_RandomSeed(uv, frameCount);
    const float currentTarget = signedContribution ? 1.0 : EFX_USRR_Target(current.rgb);

    EFX_USRR_Update(selectedRadiance, weightSum, representedMass,
                    current.rgb, currentTarget, 1.0, 0.0);

    const float temporalReuse = saturate(settings0.y);
    const float spatialReuse = saturate(settings0.z);
    const float relativeDepthThreshold = max(settings1.x, 0.001);
    const float motionConfidenceThreshold = saturate(settings1.y);

    if (temporalReuse > 0.0 && frameCount > 0 && motionPublished
        && EFX_Motion_IsValid(motion))
    {
        const float motionConfidence = EFX_Motion_Confidence(motion);
        float2 previousUV;
        if (motionConfidence >= motionConfidenceThreshold
            && EFX_Motion_ReprojectionInFrame(uv, motion, previousUV))
        {
            const int previousFrame = EFX_PreviousFrameIndex(frameCount);
            const bool frameMatches =
                abs(previousMeta.y - EFX_FrameTag(previousFrame)) < 0.25
                && abs(previousMeta.z - EFX_FrameEpoch(previousFrame)) < 0.25;
            const float metaVersion = EFX_USRR_HistoryMetaVersion(previousMeta.w);
            if (frameMatches
                && abs(metaVersion - EFX_USRR_HISTORY_INTERFACE_VERSION) < 0.05)
            {
                const float depthCompatibility = EFX_USRR_DepthCompatibility(
                    centerDepth, previousMeta.x, relativeDepthThreshold);
                const float normalCompatibility = EFX_USRR_NormalCompatibility(
                    centerNormal, previousNormal, useNormalValidation);
                const float reuseFactor = temporalReuse * motionConfidence
                                        * depthCompatibility * normalCompatibility;
                if (reuseFactor > 0.0 && previousReservoir.a > 0.0)
                {
                    const float previousMass = EFX_USRR_HistoryMetaMass(previousMeta.w);
                    const float temporalWeight = max(previousReservoir.a, 0.0) * reuseFactor;
                    const float temporalMass = previousMass * reuseFactor;
                    EFX_USRR_Update(selectedRadiance, weightSum, representedMass,
                                    previousReservoir.rgb, temporalWeight, temporalMass,
                                    EFX_USRR_NextRandom(randomState));
                }
            }
        }
    }

    if (spatialReuse > 0.0)
    {
        const float leftMass = spatialReuse * saturate(leftSample.a)
            * EFX_USRR_DepthCompatibility(centerDepth, leftDepth, relativeDepthThreshold)
            * EFX_USRR_NormalCompatibility(centerNormal, leftNormal, useNormalValidation);
        EFX_USRR_Update(selectedRadiance, weightSum, representedMass,
                        leftSample.rgb,
                        (signedContribution ? 1.0 : EFX_USRR_Target(leftSample.rgb)) * leftMass,
                        leftMass, EFX_USRR_NextRandom(randomState));

        const float rightMass = spatialReuse * saturate(rightSample.a)
            * EFX_USRR_DepthCompatibility(centerDepth, rightDepth, relativeDepthThreshold)
            * EFX_USRR_NormalCompatibility(centerNormal, rightNormal, useNormalValidation);
        EFX_USRR_Update(selectedRadiance, weightSum, representedMass,
                        rightSample.rgb,
                        (signedContribution ? 1.0 : EFX_USRR_Target(rightSample.rgb)) * rightMass,
                        rightMass, EFX_USRR_NextRandom(randomState));

        const float upMass = spatialReuse * saturate(upSample.a)
            * EFX_USRR_DepthCompatibility(centerDepth, upDepth, relativeDepthThreshold)
            * EFX_USRR_NormalCompatibility(centerNormal, upNormal, useNormalValidation);
        EFX_USRR_Update(selectedRadiance, weightSum, representedMass,
                        upSample.rgb,
                        (signedContribution ? 1.0 : EFX_USRR_Target(upSample.rgb)) * upMass,
                        upMass, EFX_USRR_NextRandom(randomState));

        const float downMass = spatialReuse * saturate(downSample.a)
            * EFX_USRR_DepthCompatibility(centerDepth, downDepth, relativeDepthThreshold)
            * EFX_USRR_NormalCompatibility(centerNormal, downNormal, useNormalValidation);
        EFX_USRR_Update(selectedRadiance, weightSum, representedMass,
                        downSample.rgb,
                        (signedContribution ? 1.0 : EFX_USRR_Target(downSample.rgb)) * downMass,
                        downMass, EFX_USRR_NextRandom(randomState));
    }

    if (representedMass > EFX_USRR_MAX_RESERVOIR_MASS)
    {
        const float scale = EFX_USRR_MAX_RESERVOIR_MASS / representedMass;
        representedMass *= scale;
        weightSum *= scale;
    }

    return float4(selectedRadiance, representedMass);
}

float3 EFX_USRR_EstimateMode(float4 reservoir, float weightSum, bool signedContribution)
{
    if (signedContribution)
        return reservoir.rgb * (max(weightSum, 0.0) / max(reservoir.a, 1.0e-5));
    return EFX_USRR_Estimate(reservoir, weightSum);
}
