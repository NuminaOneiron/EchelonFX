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

EchelonFX | Unified Spatiotemporal Radiance Reservoir

Shared screen-space radiance reuse contract for compatible lighting effects.
The current implementation is a conservative radiance-estimate reservoir: it
aggregates the current estimator, depth-compatible neighboring estimates, and
validated motion-reprojected history. It is not a full path-level ReSTIR
implementation because ReShade effects do not expose renderer sampling PDFs,
a complete material buffer, or off-screen scene geometry.

===============================================================================*/

#pragma once
#include "ReShade.fxh"
#include "ReShadeUI.fxh"
#include "EchelonFX_Common.fxh"
#include "EchelonFX_Motion.fxh"

// Shared frame duration for frame-rate-independent temporal reservoir reuse.
uniform float EFX_USRR_FrameTimeMs < source = "frametime"; hidden = true; >;

// ---------------------------------------------------------------------------
// Shared reservoir resources.
// Shared full-resolution per-frame scratch targets (all pooled):
// Current (RGBA16F) carries the signed RGB contribution and a validity mask
// in A; NormalCurrent (RG16F) carries octahedral receiver normals for the
// Virtual Lights prepass; Resolved (RGBA16F) carries selected candidate X and
// represented sample mass M in A; Weights (R16F) carries candidate weight W.
// Persistent radiance, weight, receiver-depth and normal histories are
// effect-owned and use effect-prefixed resource names. The shared core declares
// only per-frame scratch surfaces; ReShade executes effect techniques serially,
// so each consumer resolves before the next technique overwrites them.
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

// Octahedral receiver-normal scratch for Virtual Lights' dedicated normal
// prepass. Other surface consumers publish their receiver normals through
// effect-local MRT textures; volumetric consumers do not validate normals.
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

// Deterministic spatial random stream for weighted selection. Keeping the
// seed fixed for a pixel prevents a static reservoir from selecting a
// different candidate every frame and appearing to flicker when VSync is off.
float EFX_USRR_RandomSeed(float2 uv)
{
    const float2 pixel = uv / ReShade::PixelSize;
    return frac(sin(dot(pixel, float2(12.9898, 78.233))) * 43758.5453);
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
    float compatibility = 0.0;
    if (!(candidateDepth >= 0.99999 || receiverDepth >= 0.99999))
    {
        const float tolerance = max(relativeThreshold, 0.001) * max(receiverDepth, 0.05);
        const float delta = abs(candidateDepth - receiverDepth);
        if (!(delta >= tolerance))
            compatibility = 1.0 - smoothstep(tolerance * 0.5, tolerance, delta);
    }
    return compatibility;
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
    float2 encoded = float2(2.0, 2.0);
    if (!(normalLengthSq < 1.0e-5))
    {
        normal *= rsqrt(normalLengthSq);
        normal /= max(abs(normal.x) + abs(normal.y) + abs(normal.z), 1.0e-5);
        encoded = normal.xy;
        if (normal.z < 0.0)
        {
            const float2 signs = float2(encoded.x >= 0.0 ? 1.0 : -1.0,
                                        encoded.y >= 0.0 ? 1.0 : -1.0);
            encoded = (1.0 - abs(encoded.yx)) * signs;
        }
    }
    return encoded;
}
float3 EFX_USRR_DecodeNormal(float2 encoded)
{
    float3 normal = 0.0.xxx;
    if (!any(abs(encoded) > 1.5))
    {
        normal = float3(encoded, 1.0 - abs(encoded.x) - abs(encoded.y));
        if (normal.z < 0.0)
        {
            const float2 signs = float2(normal.x >= 0.0 ? 1.0 : -1.0,
                                        normal.y >= 0.0 ? 1.0 : -1.0);
            normal.xy = (1.0 - abs(normal.yx)) * signs;
        }
        normal *= rsqrt(max(dot(normal, normal), 1.0e-5));
    }
    return normal;
}
float EFX_USRR_NormalCompatibility(float3 receiverNormal, float3 candidateNormal,
                                    bool useNormalValidation)
{
    float compatibility = 1.0;
    if (useNormalValidation)
    {
        const float receiverLength = dot(receiverNormal, receiverNormal);
        const float candidateLength = dot(candidateNormal, candidateNormal);
        compatibility = 0.0;
        if (receiverLength >= 1.0e-4 && candidateLength >= 1.0e-4)
        {
            const float alignment = saturate(dot(receiverNormal * rsqrt(receiverLength),
                                                 candidateNormal * rsqrt(candidateLength)));
            compatibility = smoothstep(EFX_USRR_NORMAL_DOT_MIN, EFX_USRR_NORMAL_DOT_FULL, alignment);
        }
    }
    return compatibility;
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
    float4 result = float4(current.rgb, 0.0);
    if (current.a > 0.0)
    {
    float representedMass = 0.0;
    float3 selectedRadiance = current.rgb;
    float randomState = EFX_USRR_RandomSeed(uv);
    const float currentTarget = signedContribution ? 1.0 : EFX_USRR_Target(current.rgb);

    EFX_USRR_Update(selectedRadiance, weightSum, representedMass,
                    current.rgb, currentTarget, 1.0, 0.0);

    // settings0.y is authored as a 60 Hz retention coefficient; normalize
    // it to the real duration of this frame before applying motion/depth gates.
    const float temporalReuse = EFX_TimeNormalizedHistoryWeight(
        settings0.y, EFX_USRR_FrameTimeMs);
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

    result = float4(selectedRadiance, representedMass);
    }
    return result;
}

float3 EFX_USRR_EstimateMode(float4 reservoir, float weightSum, bool signedContribution)
{
    if (signedContribution)
        return reservoir.rgb * (max(weightSum, 0.0) / max(reservoir.a, 1.0e-5));
    return EFX_USRR_Estimate(reservoir, weightSum);
}
