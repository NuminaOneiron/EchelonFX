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
// frame's RGB reservoir estimate and A represented mass. HistoryMeta stores
// receiver depth, frame tag, frame epoch and the history interface version.
// Only History and HistoryMeta persist across frames and must never be pooled.
// ---------------------------------------------------------------------------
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
static const float EFX_USRR_HISTORY_INTERFACE_VERSION = 1.0;

// Relative linearized-depth compatibility. The near-depth floor prevents
// the tolerance from collapsing to zero at the camera plane. A smooth falloff
// rejects candidates near the threshold instead of creating a hard weight edge.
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

// Adds one compatible radiance estimate to the running weighted reservoir.
// The accumulator represents the weighted radiance mean; its scalar mass is
// bounded when stored so history cannot grow without limit from frame to frame.
void EFX_USRR_Accumulate(inout float3 radianceSum, inout float weightSum,
                         float3 candidateRadiance, float candidateWeight)
{
    if (candidateWeight <= 0.0)
        return;

    radianceSum += candidateRadiance * candidateWeight;
    weightSum += candidateWeight;
}

// Resolve the current estimator with:
//  1. its own current-frame radiance (unit weight),
//  2. a motion-reprojected prior reservoir after version/frame/epoch,
//     validity, confidence, bounds and receiver-depth validation,
//  3. up to four same-frame cardinal radiance candidates after depth/region
//     validation.
// This estimate-reuse form deliberately uses confidence/compatibility weights
// rather than pretending to have the proposal PDFs needed by path-level
// unbiased ReSTIR estimators. Invalid history always degrades to current data.
float4 EFX_USRR_Resolve(float4 current, float2 uv, int frameCount, float centerDepth,
                        float4 leftSample, float leftDepth,
                        float4 rightSample, float rightDepth,
                        float4 upSample, float upDepth,
                        float4 downSample, float downDepth,
                        float4 settings0, float4 settings1)
{
    if (current.a <= 0.0)
        return float4(current.rgb, 0.0);

    const float temporalReuse = saturate(settings0.y);
    const float spatialReuse = saturate(settings0.z);
    const float relativeDepthThreshold = max(settings1.x, 0.001);
    const float motionConfidenceThreshold = saturate(settings1.y);

    float3 radianceSum = current.rgb;
    float weightSum = 1.0;

    // Previous-frame reuse requires the Framework's provider to have published
    // valid vectors this frame. The motion contract guarantees current-to-
    // previous UV displacement and rejects stale provider metadata.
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

                if (abs(meta.w - EFX_USRR_HISTORY_INTERFACE_VERSION) < 0.05 && frameMatches)
                {
                    const float depthCompatibility = EFX_USRR_DepthCompatibility(
                        centerDepth, meta.x, relativeDepthThreshold);
                    if (depthCompatibility > 0.0)
                    {
                        const float4 previousReservoir = tex2Dlod(
                            EFX_USRR_HistoryPoint, float4(previousUV, 0.0, 0.0));
                        const float priorMass = min(
                            max(previousReservoir.a, 0.0),
                            EFX_USRR_MAX_RESERVOIR_MASS);
                        const float temporalWeight = priorMass * temporalReuse
                            * motionConfidence * depthCompatibility;
                        EFX_USRR_Accumulate(radianceSum, weightSum,
                                            previousReservoir.rgb, temporalWeight);
                    }
                }
            }
        }
    }

    // Spatial reuse receives the raw current-frame GI estimates. The alpha
    // channel of those inputs is the estimator's region factor, not reservoir
    // mass, so it is used only as an acceptance weight here.
    if (spatialReuse > 0.0)
    {
        const float leftWeight = spatialReuse * saturate(leftSample.a)
            * EFX_USRR_DepthCompatibility(centerDepth, leftDepth, relativeDepthThreshold);
        EFX_USRR_Accumulate(radianceSum, weightSum, leftSample.rgb, leftWeight);

        const float rightWeight = spatialReuse * saturate(rightSample.a)
            * EFX_USRR_DepthCompatibility(centerDepth, rightDepth, relativeDepthThreshold);
        EFX_USRR_Accumulate(radianceSum, weightSum, rightSample.rgb, rightWeight);

        const float upWeight = spatialReuse * saturate(upSample.a)
            * EFX_USRR_DepthCompatibility(centerDepth, upDepth, relativeDepthThreshold);
        EFX_USRR_Accumulate(radianceSum, weightSum, upSample.rgb, upWeight);

        const float downWeight = spatialReuse * saturate(downSample.a)
            * EFX_USRR_DepthCompatibility(centerDepth, downDepth, relativeDepthThreshold);
        EFX_USRR_Accumulate(radianceSum, weightSum, downSample.rgb, downWeight);
    }

    const float3 resolved = radianceSum / max(weightSum, 1.0e-5);
    return float4(resolved, min(weightSum, EFX_USRR_MAX_RESERVOIR_MASS));
}
