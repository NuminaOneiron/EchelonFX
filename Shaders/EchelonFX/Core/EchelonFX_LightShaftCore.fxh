/*===============================================================================

 _____     _          _             _______  __
| ____|___| |__   ___| | ___  _ __ |  ___\ \/ /
|  _| / __| '_ \ / _ \ |/ _ \ | '_ \| |_   \  /
| |__| (__| | | |  __/ | (_) | | | |  _|  /  \
|_____\___|_| |_|\___/|_|\___/|_| |_|_|   /_/\_\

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

EchelonFX | Light Shaft Core

Reusable screen-space light-shaft tracking, zoom-blur shaping, depth-aware
occlusion, occluder-edge response and HDR-safe compositing.

The consuming effect owns its scene/depth sampling, emitter selection,
tracking resources and visibility gate. This header owns reusable source
weighting, tracking helpers, optical attenuation, path visibility, temporal
resolve and HDR composite math.

===============================================================================*/

#pragma once

#include "EchelonFX_Common.fxh"
#include "EchelonFX_SceneColor.fxh"
#include "EchelonFX_HighlightCore.fxh"
#include "EchelonFX_Noise.fxh"
#include "EchelonFX_Motion.fxh"
#include "EchelonFX_CameraProjection.fxh"

// Effect-independent controls for resolving a screen-space light-shaft field.
// Populate these from the consuming effect's uniforms at the call site.
// A zero highlight strength or zero occlusion thickness disables the
// corresponding optional work without adding texture fetches.
struct EFX_LightShaft_Settings
{
    float curveStops;
    float shaftNearDepthFloor;
    float highlightNearDepthFloor;
    int highlightQuality;
    float highlightPixelScale;
    float highlightDepthSensitivity;
    float highlightSurfaceResponse;

    float highlightStrength;
    float highlightResponse;
    float highlightSpread;
    float highlightScattering;
    float highlightThickness;
    float highlightBlur;
    float highlightBloom;
    float highlightDepthBias;
    float highlightDepthFalloff;
    float highlightOcclusion;
    float highlightGloss;
    float highlightThreshold;

    float occlusionThickness;
    float occlusionDensity;
    float occlusionBias;
    int occlusionSteps;
    float frameIndex;
    float3 tintColor;
    int tintMode; // -1 preserves the legacy raw-color tint path for non-UI consumers.
    float tintStrength;
    float anisotropy;
    float extinction;
    bool frameworkActive;
    float frameworkFov;
    int fovSource;
    float customFov;
    int fovAxis;
};

// Resolve the quality-tier sample count used by the tracking zoom blur.
// The counts retain the Adaptive Lens reference ladder and can be reused by
// any consumer that maps its quality selector to Performance..Ultra = 0..3.
int EFX_LightShaft_QualityTapCount(int qualityLadder)
{
    return (qualityLadder <= 0) ? 9
         : ((qualityLadder == 1) ? 13
         : ((qualityLadder == 2) ? 17 : 21));
}

// Convert the artist-facing Scale control into the per-tap inverse zoom.
// Dividing the reach by the active tap count keeps total ray length stable as
// quality changes; higher tiers add density rather than silently extending it.
float EFX_LightShaft_InverseZoomScale(float scale, int tapCount)
{
    const float activeTaps = max((float)tapCount, 1.0);
    const float zoomScale = 1.0 + (max(scale, 1.0) - 1.0) / activeTaps * 0.1;
    return rcp(zoomScale);
}

// Advance one sample toward the tracked light pivot. Sampling the current
// position first and then repeatedly applying this step reproduces the
// progressively contracting tracking blur without requiring a sampler
// parameter, so each effect remains free to choose its own scene source.
float2 EFX_LightShaft_ZoomStep(float2 sampleUV, float2 lightUV, float inverseScale)
{
    return lightUV + (sampleUV - lightUV) * inverseScale;
}

// Clamped screen-space ray sample between a source and receiver.
float2 EFX_LightShaft_RaySampleUV(float2 startUV, float2 endUV, float sampleT)
{
    return EFX_ClampUV(lerp(startUV, endUV, saturate(sampleT)));
}

// Frame-rate-aware pivot damping shared by effects with a persistent 1x1
// light-pivot history. The UV is damped; brightness remains the current
// frame's measured source confidence so a stale historical source cannot keep
// the shafts alive after its emitter disappears.
float4 EFX_LightShaft_SmoothPivot(
    float2 targetUV,
    float targetDepth,
    float targetConfidence,
    float4 previousPivot,
    float deltaTimeSeconds,
    float smoothingSeconds,
    bool historyContinuous)
{
    const float tau = max(smoothingSeconds, 1.0e-4);
    const float response = 1.0 - exp2(-1.44269504 * max(deltaTimeSeconds, 0.0) / tau);
    const float blend = historyContinuous ? saturate(response) : 1.0;
    return float4(
        lerp(previousPivot.xy, targetUV, blend),
        lerp(previousPivot.z, targetDepth, blend),
        saturate(targetConfidence));
}

// Convert the zoom-blurred scene average into a contrast-shaped shaft field.
// The signed curve is expressed in stops and stays finite across its
// complete supported range, including high-dynamic-range radiance.
float3 EFX_LightShaft_ShapeAverage(float3 averagedScene, float curveStops)
{
    const float3 radiance = max(averagedScene, 0.0);
    const float luminance = max(EFX_Luma(radiance), 1.0e-6);
    const float exponent = exp2(clamp(curveStops, -4.0, 4.0));
    // Bound the log-domain result so extreme HDR values cannot overflow.
    const float logLuminance = log2(luminance);
    const float shapedLogLuminance = clamp(logLuminance * exponent, -120.0, 120.0);
    const float gain = exp2(shapedLogLuminance - logLuminance);
    return radiance * gain;
}

float EFX_LightShaft_BrightSourceWeight(float sceneLuminance,
                                        float threshold,
                                        float softKnee)
{
    // Quadratic soft knee bridges [threshold-knee, threshold+knee] and
    // joins the hard excess continuously without an exposure-dependent step.
    const float luma = max(sceneLuminance, 0.0);
    const float knee = max(softKnee, 1.0e-4);
    const float excess = luma - max(threshold, 0.0);
    const float soft = clamp(excess + knee, 0.0, 2.0 * knee);
    const float softContribution = soft * soft / (4.0 * knee);
    const float contribution = max(excess, softContribution);
    return saturate(contribution / max(luma, 1.0e-4));
}

// Apply the bright-source mask to radiance before radial accumulation.
// The scalar mask preserves the emitter's original RGB chromaticity.
float3 EFX_LightShaft_ExtractBrightSource(float3 sceneColor,
                                          float threshold,
                                          float softKnee)
{
    const float3 radiance = max(sceneColor, 0.0);
    const float weight = EFX_LightShaft_BrightSourceWeight(
        EFX_Luma(radiance), threshold, softKnee);
    return radiance * weight;
}

float EFX_LightShaft_SourceAssociationWeight(float brightWeight,
                                             float flareSignal,
                                             float association)
{
    return brightWeight * lerp(1.0, saturate(flareSignal), saturate(association));
}

float EFX_LightShaft_TrackingPriorWeight(float2 candidateUV,
                                         float2 previousUV,
                                         float stability,
                                         float radiusPixels)
{
    const float2 deltaPixels = (candidateUV - previousUV)
                             * float2(BUFFER_WIDTH, BUFFER_HEIGHT);
    const float distancePixels = length(deltaPixels);
    const float prior = exp2(-distancePixels / max(radiusPixels, 1.0));
    return lerp(1.0, prior, saturate(stability));
}
int EFX_LightShaft_AdaptiveTapCount(int qualityTaps,
                                    float sourceConfidence,
                                    bool adaptive)
{
    int result = qualityTaps;
    if (adaptive && qualityTaps > 9)
        result = max(9, (int)round(lerp(9.0, (float)qualityTaps,
                                       saturate(sourceConfidence * 2.0))));
    return result;
}

int EFX_LightShaft_OcclusionTapCount(int qualityLadder)
{
    return (qualityLadder <= 0) ? 6
         : ((qualityLadder == 1) ? 10
         : ((qualityLadder == 2) ? 14 : 18));
}

float EFX_LightShaft_ExpectedPathDepth(float receiverDepth,
                                         float sourceDepth,
                                         float segmentT)
{
    return lerp(saturate(receiverDepth), saturate(sourceDepth), saturate(segmentT));
}
float EFX_LightShaft_HGPhaseRatio(float cosTheta, float anisotropy)
{
    const float g = clamp(anisotropy, -0.8, 0.8);
    float result = 1.0;
    if (!(abs(g) <= 1.0e-5))
    {
        const float g2 = g * g;
        const float denominator = max(
            1.0 + g2 - 2.0 * g * clamp(cosTheta, -1.0, 1.0), 1.0e-4);
        const float phase = (1.0 - g2) / pow(denominator, 1.5);
        const float referencePhase = (1.0 - g2) / pow(1.0 + g2, 1.5);
        result = clamp(phase / max(referencePhase, 1.0e-4), 0.25, 4.0);
    }
    return result;
}
float EFX_LightShaft_PathOcclusion(float2 uv,
                                   float receiverDepth,
                                   float2 lightUV,
                                   float sourceDepth,
                                   int steps,
                                   float thickness,
                                   float densityFalloff,
                                   float depthBias,
                                   float jitterPhase)
{
    float result = 0.0;
    if (!(steps <= 0 || thickness <= 0.0 || sourceDepth <= 0.0))
    {
        const float stepCount = (float)steps;
        float weightSum = 0.0;
        float blockedSum = 0.0;
        [loop]
        for (int i = 1; i <= steps; ++i)
        {
            float t = ((float)i - saturate(jitterPhase)) / stepCount;
            t = clamp(t, 1.0 / stepCount, 1.0);
            const float2 sampleUV = EFX_ClampUV(lerp(uv, lightUV, t));
            // This is a depth-aware screen-path estimate; it cannot recover
            // off-screen geometry or exact world-space visibility.
            const float expectedDepth = EFX_LightShaft_ExpectedPathDepth(
                receiverDepth, sourceDepth, t);
            // EFX_SampleDepth is normalized linear depth [0,1], not raw view Z.
            const float sampledDepth = EFX_SampleDepth(sampleUV);
            const float blockerDelta = expectedDepth - sampledDepth;
            const float blocker = smoothstep(
                max(depthBias, 0.0),
                max(depthBias, 0.0) + max(thickness, 1.0e-4),
                blockerDelta);
            const float weight = exp2(-max(densityFalloff, 0.0) * t);
            weightSum += weight;
            blockedSum += blocker * weight;
        }
        result = saturate(blockedSum / max(weightSum, EFX_EPSILON));
    }
    return result;
}

float EFX_LightShaft_TemporalEdgeConfidence(float centerDepth,
                                             float4 neighborDepths,
                                             float depthThreshold)
{
    const float edgeDelta = max(
        max(abs(centerDepth - neighborDepths.x),
            abs(centerDepth - neighborDepths.y)),
        max(abs(centerDepth - neighborDepths.z),
            abs(centerDepth - neighborDepths.w)));
    const float threshold = max(depthThreshold, 1.0e-4);
    return 1.0 - smoothstep(threshold * 0.5, threshold * 2.0, edgeDelta);
}
float4 EFX_LightShaft_TemporalResolve(float4 current,
                                      float4 history,
                                      float3 neighborhoodMin,
                                      float3 neighborhoodMax,
                                      float historyWeight,
                                      float depthThreshold,
                                      float motionConfidence)
{
    float4 result = current;
    if (!(abs(current.a - history.a) > max(depthThreshold, 1.0e-4)))
    {
        const float3 range = max(neighborhoodMax - neighborhoodMin, 0.0);
        const float3 expansion = max(range * 0.125, 0.001.xxx);
        const float3 boundedHistory = clamp(
            history.rgb, neighborhoodMin - expansion, neighborhoodMax + expansion);
        const float weight = saturate(historyWeight) * saturate(motionConfidence);
        result = float4(lerp(current.rgb, boundedHistory, weight), current.a);
    }
    return result;
}

// Soft near-plane/UI rejection. A zero floor is an exact bypass, matching
// the historical no-floor path and avoiding a visible threshold contour.
float EFX_LightShaft_NearDepthGate(float pixelDepth, float nearDepthFloor)
{
    const float floorDepth = saturate(nearDepthFloor);
    float result = 1.0;
    if (!(floorDepth <= 0.0))
        result = smoothstep(max(floorDepth - 0.02, 0.0),
                            min(floorDepth + 0.02, 1.0), pixelDepth);
    return result;
}

// Starburst response envelope shared by consumers that want the shaft edge
// treatment to breathe with a lens flare. The phase is spatially dithered so
// the response does not become a single synchronized screen-wide pulse.
float EFX_LightShaft_StarburstEnvelope(float2 uv, float timeMs)
{
    const float phaseJitter = (EFX_RT_IGN(floor(uv / ReShade::PixelSize)) - 0.5) * 0.6;
    const float pulse   = sin(timeMs * 0.0015 + phaseJitter * 0.35);
    const float flicker = sin(timeMs * 0.0120 + phaseJitter * 0.65);
    const float drift   = sin(timeMs * 0.0007 + phaseJitter * 0.20);
    return pulse * 0.4667 + flicker * 0.1333 + drift * 0.40;
}

// Resolve the shared shaft radiance after the consumer has accumulated its
// scene taps. This centralizes the quality-independent lighting model:
//   1. curve shaping of the tracked scene average;
//   2. optional depth-edge highlights around occluder silhouettes;
//   3. optional radial depth-shell visibility toward the tracked source.
//
// allowRayTracing is the consumer's resolved global/local RT policy. Keeping
// that policy outside the Core lets the same shader math be used by effects
// with different Framework override rules.
float3 EFX_LightShaft_ResolveField(
    float2 uv,
    float pixelDepth,
    float2 lightUV,
    float sourceDepth,
    float3 averagedScene,
    float timeMs,
    EFX_LightShaft_Settings settings,
    bool allowDepthMarch)
{
    float3 shaft = EFX_LightShaft_ShapeAverage(averagedScene, settings.curveStops);

    // Adaptive Lens resolves its public tint presets through the shared
    // Scene Color contract. Natural bypasses all tint math. Custom keeps the
    // pre-selector luminance-normalized multiplier so existing saved presets
    // with nonzero Shaft Tint Strength retain their prior appearance.
    const float tintStrength = saturate(settings.tintStrength);
    if (tintStrength > 0.0 && settings.tintMode != EFX_PRESET_NATURAL)
    {
        if (settings.tintMode < 0)
        {
            const float3 tint = max(settings.tintColor, 0.0);
            const float tintLuma = max(EFX_Luma(tint), 1.0e-4);
            shaft *= lerp(1.0.xxx, tint / tintLuma, tintStrength);
        }
        else
        {
            const int tintMode = min(max(settings.tintMode, EFX_PRESET_NATURAL), EFX_PRESET_CUSTOM);
            // Custom depends only on the existing tint picker; skip the
            // tracked-emitter lookup and chroma normalization for that mode.
            float3 sourceTint = 0.0.xxx;
            float3 sourceChroma = 1.0.xxx;
            if (tintMode != EFX_PRESET_CUSTOM)
            {
                sourceTint = max(EFX_SampleColor(lightUV).rgb, 0.0.xxx);
                sourceChroma = EFX_VCore_LocalChroma(sourceTint);
            }
            const float3 selectedTint = EFX_ResolveColorPreset(
                tintMode, shaft, settings.tintColor, sourceTint, sourceChroma);
            if (tintMode == EFX_PRESET_CUSTOM)
            {
                const float tintLuma = max(EFX_Luma(selectedTint), 1.0e-4);
                shaft *= lerp(1.0.xxx, selectedTint / tintLuma, tintStrength);
            }
            else
                shaft = lerp(shaft, max(selectedTint, 0.0.xxx), tintStrength);
        }
    }

    const float shaftDepthGate = EFX_LightShaft_NearDepthGate(
        pixelDepth, settings.shaftNearDepthFloor);
    const float highlightDepthGate = EFX_LightShaft_NearDepthGate(
        pixelDepth, settings.highlightNearDepthFloor);
    shaft *= shaftDepthGate;

    float tanV = 1.0;
    float tanH = 1.0;
    float3 receiverPosition = 0.0.xxx;
    float3 sourcePosition = 0.0.xxx;
    float3 directionToSource = float3(0.0, 0.0, -1.0);
    float pathLength = 0.0;
    float cosTheta = 1.0;
    if (abs(settings.anisotropy) > 1.0e-5
        || settings.extinction > 0.0
        || settings.highlightSurfaceResponse > 0.0)
    {
        EFX_CameraProjection_TangentPair(
            settings.frameworkActive, settings.frameworkFov,
            settings.fovSource, settings.customFov, settings.fovAxis,
            tanV, tanH);
        receiverPosition = float3(
            (uv.x * 2.0 - 1.0) * tanH * pixelDepth,
            (1.0 - uv.y * 2.0) * tanV * pixelDepth,
            pixelDepth);
        sourcePosition = float3(
            (lightUV.x * 2.0 - 1.0) * tanH * sourceDepth,
            (1.0 - lightUV.y * 2.0) * tanV * sourceDepth,
            sourceDepth);
        const float3 towardCamera = -receiverPosition
            * rsqrt(max(dot(receiverPosition, receiverPosition), 1.0e-12));
        const float3 lightToReceiver = receiverPosition - sourcePosition;
        const float lightToReceiverLengthSquared = dot(lightToReceiver, lightToReceiver);
        directionToSource = (lightToReceiverLengthSquared > 1.0e-12)
            ? -lightToReceiver * rsqrt(lightToReceiverLengthSquared)
            : float3(0.0, 0.0, -1.0);
        pathLength = sqrt(max(lightToReceiverLengthSquared, 0.0));
        cosTheta = dot(-directionToSource, towardCamera);
        if (abs(settings.anisotropy) > 1.0e-5)
            shaft *= EFX_LightShaft_HGPhaseRatio(cosTheta, settings.anisotropy);
        if (settings.extinction > 0.0)
            shaft *= exp2(-max(settings.extinction, 0.0)
                          * pathLength * 1.44269504);
    }

    if (settings.highlightStrength > 0.0 || settings.highlightBloom > 0.0)
    {
        const EFX_Highlight_EdgeSample edgeSample = EFX_Highlight_SampleEdge(
            uv, pixelDepth, settings.highlightSpread,
            settings.highlightThickness, settings.highlightBlur,
            settings.highlightBloom, settings.highlightQuality,
            settings.highlightSurfaceResponse, tanV, tanH,
            settings.highlightPixelScale);
        if (edgeSample.magnitude > 0.0 || edgeSample.bloomMagnitude > 0.0)
        {
            float boostModulation = 1.0;
            if (settings.highlightResponse > 0.0)
            {
                const float envelope = EFX_LightShaft_StarburstEnvelope(uv, timeMs);
                const float contrastMod = max(
                    0.25, 1.0 + settings.highlightResponse * 0.25 * envelope);
                const float reachMod = max(
                    0.25, 1.0 + settings.highlightResponse * 0.20 * envelope);
                shaft = EFX_LightShaft_ShapeAverage(shaft, log2(contrastMod)) * reachMod;
                boostModulation = max(
                    1.0 + settings.highlightResponse * 0.35 * envelope, 0.1);
            }
            const float highlightBoost = EFX_Highlight_BoostFactor(
                edgeSample.magnitude, EFX_Luma(shaft),
                settings.highlightStrength, settings.highlightScattering,
                settings.highlightDepthBias, settings.highlightDepthFalloff,
                pixelDepth, 1.0, boostModulation,
                edgeSample.occluderSide, settings.highlightOcclusion,
                settings.highlightGloss,
                edgeSample.bloomMagnitude, settings.highlightBloom,
                settings.highlightThreshold, settings.highlightDepthSensitivity,
                edgeSample.viewNormal, directionToSource,
                settings.highlightSurfaceResponse);
            shaft *= 1.0 + (highlightBoost - 1.0) * highlightDepthGate;
        }
    }

    if (allowDepthMarch && settings.occlusionThickness > 0.0)
    {
        const float2 pixelPosition = floor(uv / ReShade::PixelSize);
        // Golden-ratio phase rotation advances by a decorrelated fraction
        // every frame, rather than the extremely slow drift of a timer-based
        // phase. The 256-frame wrap keeps float precision bounded.
        const float framePhase = settings.frameIndex
            - 256.0 * floor(settings.frameIndex / 256.0);
        const float phase = frac(EFX_RT_IGN(pixelPosition)
            + framePhase * 0.6180339887);
        const float blockedFraction = EFX_LightShaft_PathOcclusion(
            uv, pixelDepth, lightUV, sourceDepth,
            settings.occlusionSteps, settings.occlusionThickness,
            settings.occlusionDensity, settings.occlusionBias, phase);
        shaft *= 1.0 - blockedFraction;
    }
    return max(shaft, 0.0);
}

// HDR-safe screen blend used by the legacy Adaptive Lens path. Below 1.0 it
// matches the conventional screen equation; above 1.0 it only adds within
// remaining display headroom, preserving the intensity of HDR flare cores.
float3 EFX_LightShaft_ScreenBlend(float3 sceneColor, float3 shaftRadiance,
                                  float shaftAmount)
{
    return sceneColor + shaftRadiance * shaftAmount * (1.0 - saturate(sceneColor));
}
