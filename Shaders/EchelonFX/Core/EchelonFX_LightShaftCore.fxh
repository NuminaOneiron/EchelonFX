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

The consuming effect owns its source texture, source-light selection,
tracking targets, and visibility gate. It supplies the averaged scene samples
and the resolved source pivot to this shared math layer.

===============================================================================*/

#pragma once

#include "EchelonFX_Common.fxh"
#include "EchelonFX_HighlightCore.fxh"
#include "EchelonFX_RayTracingOptical.fxh"

// Effect-independent controls for resolving a screen-space light-shaft field.
// Populate these from the consuming effect's uniforms at the call site.
// A zero highlight strength or zero occlusion thickness disables the
// corresponding optional work without adding texture fetches.
struct EFX_LightShaft_Settings
{
    float curveStops;
    float nearDepthFloor;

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

// Frame-rate-aware pivot damping shared by effects with a persistent 1x1
// light-pivot history. The UV is damped; brightness remains the current
// frame's measured source confidence so a stale historical source cannot keep
// the shafts alive after its emitter disappears.
float4 EFX_LightShaft_SmoothPivot(float2 targetUV, float targetBrightness,
                                  float2 previousUV, float deltaTimeSeconds,
                                  float smoothingSeconds)
{
    const float response = saturate(deltaTimeSeconds / max(smoothingSeconds, 1.0e-5));
    const float2 resolvedUV = lerp(previousUV, targetUV, response);
    return float4(resolvedUV, targetBrightness, 1.0);
}

// Convert the zoom-blurred scene average into a contrast-shaped shaft field.
// The signed curve is expressed in stops, guaranteeing a positive pow
// exponent over the complete supported slider range.
float3 EFX_LightShaft_ShapeAverage(float3 averagedScene, float curveStops)
{
    return pow(abs(averagedScene), exp2(curveStops));
}

// Soft near-plane/UI rejection. A zero floor is an exact bypass, matching
// the historical no-floor path and avoiding a visible threshold contour.
float EFX_LightShaft_NearDepthGate(float pixelDepth, float nearDepthFloor)
{
    const float floorDepth = saturate(nearDepthFloor);
    if (floorDepth <= 0.0)
        return 1.0;
    return smoothstep(max(floorDepth - 0.02, 0.0),
                      min(floorDepth + 0.02, 1.0), pixelDepth);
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
float3 EFX_LightShaft_ResolveField(float2 uv, float pixelDepth, float2 lightUV,
                                   float3 averagedScene, float timeMs,
                                   EFX_LightShaft_Settings settings,
                                   bool allowRayTracing)
{
    float3 shaft = EFX_LightShaft_ShapeAverage(averagedScene, settings.curveStops);
    const float shaftDepthGate = EFX_LightShaft_NearDepthGate(
        pixelDepth, settings.nearDepthFloor);

    // Occluder-edge highlights reuse the same shared edge sampler and boost
    // law consumed by Virtual Lights. The depth floor gates only the edge
    // contribution, never the diffuse shaft field.
    if (settings.highlightStrength > 0.0)
    {
        const EFX_Highlight_EdgeSample edgeSample = EFX_Highlight_SampleEdge(
            uv, pixelDepth, settings.highlightSpread,
            settings.highlightThickness, settings.highlightBlur,
            settings.highlightBloom);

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

                shaft = pow(max(shaft, 0.0), contrastMod);
                shaft *= reachMod;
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
                settings.highlightThreshold);

            // Preserve diffuse rays at every depth; only the additional
            // around-occluder highlight energy is depth-floor suppressed.
            shaft *= 1.0 + (highlightBoost - 1.0) * shaftDepthGate;
        }
    }

    // Depth-shell visibility along the screen-space path to the light. The
    // consumer controls whether the Framework permits this gather and owns
    // the thickness/density policy; a zero thickness is a zero-fetch bypass.
    if (allowRayTracing && settings.occlusionThickness > 0.0)
    {
        const float jitter = EFX_RT_IGN(floor(uv / ReShade::PixelSize));
        const float blockedFraction = EFX_RT_LightShaftOcclusion(
            uv, pixelDepth, lightUV, 12,
            settings.occlusionThickness, settings.occlusionDensity, jitter);
        shaft *= 1.0 - blockedFraction;
    }

    return shaft;
}

// HDR-safe screen blend used by the legacy Adaptive Lens path. Below 1.0 it
// matches the conventional screen equation; above 1.0 it only adds within
// remaining display headroom, preserving the intensity of HDR flare cores.
float3 EFX_LightShaft_ScreenBlend(float3 sceneColor, float3 shaftRadiance,
                                  float shaftAmount)
{
    return sceneColor + shaftRadiance * shaftAmount * (1.0 - saturate(sceneColor));
}
