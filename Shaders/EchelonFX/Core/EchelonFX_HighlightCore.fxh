/*===============================================================================

 _____     _          _             _______  __
| ____|___| |__   ___| | ___  _ __ |  ___\ \/ /
|  _| / __| '_ \ / _ \ |/ _ \| '_ \| |_   \  /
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

EchelonFX | Highlight Core

Shared depth-edge sampling and highlight/shaft shaping consumed by Adaptive
Lens and Virtual Lights.

===============================================================================*/
#pragma once
#include "EchelonFX_Common.fxh"

// ---------------------------------------------------------------------------
// Shared Highlights core used by Adaptive Lens and the three Virtual Lights.
//
// Edge evidence is quality-scaled:
//   - Performance / Balanced: four axial linear-depth samples.
//   - Quality / Ultra: four axial plus four diagonal samples and a normalized
//     Scharr 3-10-3 gradient for improved diagonal-edge orientation.
// Virtual Lights may pool the common one-pixel evidence across its adaptive
// sampling estimator and lights configured with a zero-spread footprint.
//
// The edge result carries depth-gradient magnitude, near/far side voting,
// optional depth-reconstructed view normal, and independent secondary edge
// evidence. The shaping stage applies noise rejection, side selection,
// feathering, concentration, depth suppression, source luminance and optional
// light-facing response.
//
// Thickness dilation and Blur are separate contributions: Blur softens the
// base edge but cannot erase the dilated band. Optional sampling is gated by
// its corresponding control. Surface response is geometric only; without
// game-provided normal/material buffers, this core cannot infer roughness,
// albedo or true subsurface transport.
//// ADDITIVE-CA ANALOGY: just as Adaptive Lens' per-feature CA Visibility
// sliders ADD a feature-local chromatic delta on top of the centralized
// Chromatic Aberration implementation (never replacing it), these highlight
// helpers produce an ADDITIVE edge boost on top of the caller's resolved
// light field - the caller's own strength gates decide whether the boost
// exists at all, and the base field always passes through unchanged at the
// default 0 (the factor returns exactly 1.0).
// ---------------------------------------------------------------------------

// One edge observation: the depth-discontinuity magnitude together with the
// occlusion-side sign (+1: the pixel lies on the NEAR, occluder side of the
// silhouette - smaller linearized depth than its neighborhood; -1: the FAR,
// background side; 0: flat / undecided) and the far-ring probe magnitude
// (the Bloom lobe's evidence - 0 while the Bloom control is 0). The side
// sign feeds the shared BoostFactor's Occlusion side selection.
// Per-pixel edge evidence shared by both consumers. The normal is a
// perspective-correct approximation reconstructed from the same four axial
// depth taps; no material or normal texture is assumed.
struct EFX_Highlight_EdgeSample
{
    float magnitude;
    float occluderSide;
    float bloomMagnitude;
    float2 gradient;
    float3 viewNormal;
};

// Compact cache for the common base footprint. Virtual Lights builds it once
// per pixel and reuses it for every light with a zero-spread configuration.
struct EFX_Highlight_EdgeCache
{
    float4 axialDepths;
    float4 diagonalDepths;
    int quality;
};

float4 EFX_Highlight_LoadAxialDepths(float2 uv)
{
    const float2 px = ReShade::PixelSize;
    return float4(
        EFX_SampleDepth(uv - float2(px.x, 0.0)),
        EFX_SampleDepth(uv + float2(px.x, 0.0)),
        EFX_SampleDepth(uv - float2(0.0, px.y)),
        EFX_SampleDepth(uv + float2(0.0, px.y)));
}

float4 EFX_Highlight_LoadDiagonalDepths(float2 uv)
{
    const float2 px = ReShade::PixelSize;
    return float4(
        EFX_SampleDepth(uv + float2(-px.x, -px.y)),
        EFX_SampleDepth(uv + float2( px.x, -px.y)),
        EFX_SampleDepth(uv + float2(-px.x,  px.y)),
        EFX_SampleDepth(uv + float2( px.x,  px.y)));
}

EFX_Highlight_EdgeCache EFX_Highlight_LoadEdgeCache(float2 uv, int quality)
{
    EFX_Highlight_EdgeCache cache;
    cache.quality = clamp(quality, 0, 3);
    cache.axialDepths = EFX_Highlight_LoadAxialDepths(uv);
    cache.diagonalDepths = 0.0.xxxx;
    if (cache.quality >= 2)
        cache.diagonalDepths = EFX_Highlight_LoadDiagonalDepths(uv);
    return cache;
}

float3 EFX_Highlight_ViewPosition(float2 uv, float depth, float tanV, float tanH)
{
    return float3((uv.x * 2.0 - 1.0) * tanH * depth,
                  (1.0 - uv.y * 2.0) * tanV * depth,
                  depth);
}

// Performance/Balanced use four axial depth taps. Quality/Ultra add four
// diagonal taps and the 3x3 Scharr 3-10-3 gradient. ReShade::PixelSize is
// full-resolution: Virtual Lights uses pixelScale 1; Adaptive Lens uses 2
// because its shaft field is resolved at half resolution.
EFX_Highlight_EdgeSample EFX_Highlight_SampleEdge(
    float2 uv, float centerDepth, float spread, float thickness,
    float blur = 0.0, float bloom = 0.0, int qualityLadder = 0,
    float surfaceResponse = 0.0, float tanV = 1.0, float tanH = 1.0,
    float pixelScale = 1.0,
    float4 cachedAxialDepths = 0.0.xxxx,
    float4 cachedDiagonalDepths = 0.0.xxxx,
    int cachedQuality = -1)
{
    EFX_Highlight_EdgeSample s;
    const float2 px = ReShade::PixelSize * max(pixelScale, 1.0)
                    * (1.0 + saturate(spread) * 2.0);

    float4 axial;
    const bool useAxialCache = cachedQuality >= 0 && saturate(spread) <= 0.0;
    if (useAxialCache)
        axial = cachedAxialDepths;
    else
        axial = float4(
            EFX_SampleDepth(uv - float2(px.x, 0.0)),
            EFX_SampleDepth(uv + float2(px.x, 0.0)),
            EFX_SampleDepth(uv - float2(0.0, px.y)),
            EFX_SampleDepth(uv + float2(0.0, px.y)));

    const float depthL = axial.x;
    const float depthR = axial.y;
    const float depthT = axial.z;
    const float depthB = axial.w;
    const float dAxL = abs(centerDepth - depthL);
    const float dAxR = abs(depthR - centerDepth);
    const float dAxT = abs(centerDepth - depthT);
    const float dAxB = abs(depthB - centerDepth);
    const float axialMagnitude = max(max(dAxL, dAxR), max(dAxT, dAxB));

    // Depth-relative voting prevents quantization noise from deciding the
    // silhouette side. A tie at corners remains explicitly ambiguous.
    const float sideEpsilon = max(1.0e-5, abs(centerDepth) * 0.001);
    float nearVotes = step(sideEpsilon, depthL - centerDepth)
                    + step(sideEpsilon, depthR - centerDepth)
                    + step(sideEpsilon, depthT - centerDepth)
                    + step(sideEpsilon, depthB - centerDepth);
    float farVotes = step(sideEpsilon, centerDepth - depthL)
                   + step(sideEpsilon, centerDepth - depthR)
                   + step(sideEpsilon, centerDepth - depthT)
                   + step(sideEpsilon, centerDepth - depthB);
    s.gradient = float2(depthR - depthL, depthB - depthT) * 0.5;
    float edgeMagnitude = axialMagnitude;

    if (qualityLadder >= 2)
    {
        float4 diagonal;
        if (useAxialCache && cachedQuality >= 2)
            diagonal = cachedDiagonalDepths;
        else
            diagonal = float4(
                EFX_SampleDepth(uv + float2(-px.x, -px.y)),
                EFX_SampleDepth(uv + float2( px.x, -px.y)),
                EFX_SampleDepth(uv + float2(-px.x,  px.y)),
                EFX_SampleDepth(uv + float2( px.x,  px.y)));

        const float depthTL = diagonal.x;
        const float depthTR = diagonal.y;
        const float depthBL = diagonal.z;
        const float depthBR = diagonal.w;
        s.gradient = float2(
            3.0 * (depthTR - depthTL)
          + 10.0 * (depthR - depthL)
          + 3.0 * (depthBR - depthBL),
            3.0 * (depthBL - depthTL)
          + 10.0 * (depthB - depthT)
          + 3.0 * (depthBR - depthTR)) * (1.0 / 32.0);
        edgeMagnitude = max(edgeMagnitude, length(s.gradient));

        nearVotes += step(sideEpsilon, depthTL - centerDepth)
                   + step(sideEpsilon, depthTR - centerDepth)
                   + step(sideEpsilon, depthBL - centerDepth)
                   + step(sideEpsilon, depthBR - centerDepth);
        farVotes += step(sideEpsilon, centerDepth - depthTL)
                  + step(sideEpsilon, centerDepth - depthTR)
                  + step(sideEpsilon, centerDepth - depthBL)
                  + step(sideEpsilon, centerDepth - depthBR);
    }

    const float voteDelta = nearVotes - farVotes;
    s.occluderSide = (voteDelta > 0.5) ? 1.0
                   : ((voteDelta < -0.5) ? -1.0 : 0.0);

    // Optional normal reconstruction reuses the four axial samples. The
    // smaller depth differential per axis avoids crossing sharp silhouettes.
    s.viewNormal = float3(0.0, 0.0, -1.0);
    if (surfaceResponse > 0.0)
    {
        const float3 positionC = EFX_Highlight_ViewPosition(uv, centerDepth, tanV, tanH);
        const float3 positionL = EFX_Highlight_ViewPosition(
            uv - float2(px.x, 0.0), depthL, tanV, tanH);
        const float3 positionR = EFX_Highlight_ViewPosition(
            uv + float2(px.x, 0.0), depthR, tanV, tanH);
        const float3 positionT = EFX_Highlight_ViewPosition(
            uv - float2(0.0, px.y), depthT, tanV, tanH);
        const float3 positionB = EFX_Highlight_ViewPosition(
            uv + float2(0.0, px.y), depthB, tanV, tanH);
        const float3 dx = (dAxR <= dAxL) ? positionR - positionC : positionC - positionL;
        const float3 dy = (dAxT <= dAxB) ? positionT - positionC : positionC - positionB;
        float3 normal = cross(dy, dx);
        const float normalLengthSquared = dot(normal, normal);
        const float3 viewDirection = -positionC
            * rsqrt(max(dot(positionC, positionC), 1.0e-20));
        normal = (normalLengthSquared > 1.0e-20)
            ? normal * rsqrt(normalLengthSquared) : viewDirection;
        s.viewNormal = (dot(normal, viewDirection) < 0.0) ? -normal : normal;
    }

    // Keep dilation as a separate contribution. Spatial softening affects
    // the base edge while retaining 65% of dilation at maximum Blur.
    const float baseMagnitude = edgeMagnitude;
    float dilationContribution = 0.0;
    if (thickness > 0.0)
    {
        const float2 pxDilation = px * (1.0 + saturate(thickness) * 2.0);
        const float dL2 = EFX_SampleDepth(uv - float2(pxDilation.x, 0.0));
        const float dR2 = EFX_SampleDepth(uv + float2(pxDilation.x, 0.0));
        const float dT2 = EFX_SampleDepth(uv - float2(0.0, pxDilation.y));
        const float dB2 = EFX_SampleDepth(uv + float2(0.0, pxDilation.y));
        const float dilatedMagnitude = max(
            baseMagnitude,
            max(max(abs(centerDepth - dL2), abs(dR2 - centerDepth)),
                max(abs(centerDepth - dT2), abs(dB2 - centerDepth))));
        dilationContribution = max(dilatedMagnitude - baseMagnitude, 0.0);
    }
    s.magnitude = baseMagnitude + dilationContribution;
    if (blur > 0.0)
    {
        const float2 pxBlur = px * (1.0 + saturate(blur) * 2.0);
        const float dDL = EFX_SampleDepth(uv + float2(-pxBlur.x, -pxBlur.y));
        const float dDR = EFX_SampleDepth(uv + float2( pxBlur.x, -pxBlur.y));
        const float dBL = EFX_SampleDepth(uv + float2(-pxBlur.x,  pxBlur.y));
        const float dBR = EFX_SampleDepth(uv + float2( pxBlur.x,  pxBlur.y));
        const float diagonalSum =
            abs(centerDepth - dDL) + abs(dDR - centerDepth)
          + abs(centerDepth - dBL) + abs(dBR - centerDepth);
        const float axialSum = dAxL + dAxR + dAxT + dAxB;
        const float blurredBase = (axialSum + diagonalSum) * 0.125;
        s.magnitude = lerp(baseMagnitude, blurredBase, saturate(blur))
                    + dilationContribution * (1.0 - 0.35 * saturate(blur));
    }

    // The secondary edge lobe is sampled independently from the primary band.
    s.bloomMagnitude = 0.0;
    if (bloom > 0.0)
    {
        const float bloomAmount = saturate(bloom);
        const float2 pxNear = px * (1.0 + 2.0 * bloomAmount);
        const float nearL = EFX_SampleDepth(uv - float2(pxNear.x, 0.0));
        const float nearR = EFX_SampleDepth(uv + float2(pxNear.x, 0.0));
        const float nearT = EFX_SampleDepth(uv - float2(0.0, pxNear.y));
        const float nearB = EFX_SampleDepth(uv + float2(0.0, pxNear.y));
        const float nearMagnitude = max(
            max(abs(centerDepth - nearL), abs(nearR - centerDepth)),
            max(abs(centerDepth - nearT), abs(nearB - centerDepth)));
        s.bloomMagnitude = nearMagnitude;
        if (bloomAmount > 0.5)
        {
            const float2 pxFar = px * (1.0 + 4.0 * bloomAmount);
            const float farL = EFX_SampleDepth(uv - float2(pxFar.x, 0.0));
            const float farR = EFX_SampleDepth(uv + float2(pxFar.x, 0.0));
            const float farT = EFX_SampleDepth(uv - float2(0.0, pxFar.y));
            const float farB = EFX_SampleDepth(uv + float2(0.0, pxFar.y));
            const float farMagnitude = max(
                max(abs(centerDepth - farL), abs(farR - centerDepth)),
                max(abs(centerDepth - farT), abs(farB - centerDepth)));
            s.bloomMagnitude = max(nearMagnitude, farMagnitude * 0.65);
        }
    }
    return s;
}

float EFX_Highlight_EdgeMagnitude(
    float2 uv, float centerDepth, float spread,
    int qualityLadder = 0,
    float4 cachedAxialDepths = 0.0.xxxx,
    float4 cachedDiagonalDepths = 0.0.xxxx,
    int cachedQuality = -1)
{
    return EFX_Highlight_SampleEdge(
        uv, centerDepth, spread, 0.0, 0.0, 0.0, qualityLadder,
        0.0, 1.0, 1.0, 1.0,
        cachedAxialDepths, cachedDiagonalDepths, cachedQuality).magnitude;
}

// Convert shared edge evidence into a bounded multiplicative response.
// The primary edge band uses Highlights strength. The secondary edge glow
// has independent energy and can remain active when primary strength is zero.
// Both remain gated by the resolved light's source/luminance response.
float EFX_Highlight_BoostFactor(
    float edgeMagnitude, float fieldLuma, float strength,
    float scattering, float depthBias, float depthFalloff,
    float pixelDepth, float responseGate,
    float boostModulation = 1.0,
    float occluderSide = 0.0, float occlusion = 0.5,
    float gloss = 0.5, float bloomMagnitude = 0.0,
    float bloom = 0.0, float brightnessThreshold = 0.0,
    float depthSensitivity = 0.0,
    float3 surfaceNormal = float3(0.0, 0.0, -1.0),
    float3 lightDirection = float3(0.0, 0.0, -1.0),
    float surfaceResponse = 0.0)
{
    float result = 1.0;
    const float s = saturate(strength);
    const float bl = saturate(bloom);
    const float relativeNoiseFloor = max(abs(pixelDepth), 0.02)
                                   * (0.0025 * saturate(depthSensitivity));
    const float edgeSignal = max(edgeMagnitude - relativeNoiseFloor, 0.0);
    const float bloomSignal = max(bloomMagnitude - relativeNoiseFloor, 0.0);
    if (!((s <= 0.0 && bl <= 0.0)
        || (edgeSignal <= 0.0 && (bl <= 0.0 || bloomSignal <= 0.0))))
    {

    const float sc = saturate(scattering);
    float occluderEdge = (sc > 0.0)
        ? smoothstep(0.0, 0.05 + sc * 0.20, edgeSignal)
        : saturate(edgeSignal * 20.0);

    const float occ = saturate(occlusion);
    const float nearGate = saturate(0.5 + 0.5 * occluderSide);
    const float farGate  = saturate(0.5 - 0.5 * occluderSide);
    float sideGate = lerp(1.0, nearGate, max(occ - 0.5, 0.0) * 2.0);
    sideGate = lerp(sideGate, farGate, max(0.5 - occ, 0.0) * 2.0);
    occluderEdge *= sideGate;

    const float glossExponent = exp2(lerp(-2.0, 2.0, saturate(gloss)));
    if (glossExponent != 1.0)
        occluderEdge = pow(abs(max(occluderEdge, 0.0)), glossExponent);

    if (!(occluderEdge <= 0.0 && !(bl > 0.0 && bloomSignal > 0.0)))
    {

    const float bias = saturate(depthBias);
    const float span = max(depthFalloff, 0.01);
    const float depthGate = (bias >= 1.0)
        ? 0.0 : smoothstep(bias, min(bias + span, 1.0), pixelDepth);
    const float depthVisibility = 1.0 - depthGate;

    float edgeBoost = (s > 0.0) ? (1.0 + s * occluderEdge * 3.0) : 1.0;
    edgeBoost = lerp(edgeBoost, 1.0, depthGate);
    edgeBoost *= boostModulation;
    float edgePortion = max(edgeBoost - 1.0, 0.0);

    // Bloom has its own energy budget and remains available when primary
    // Highlights is zero. It shares side, depth, luminance and source gates.
    if (bl > 0.0 && bloomSignal > 0.0)
    {
        float bloomEdge = smoothstep(0.0, 0.02 + bl * 0.10, bloomSignal);
        bloomEdge *= sideGate * depthVisibility;
        edgePortion += bl * bloomEdge * 1.5 * max(boostModulation, 0.0);
    }

    // This is a geometric light-facing approximation, not material roughness
    // or a substitute for actual normal/roughness buffers.
    if (surfaceResponse > 0.0)
    {
        const float3 n = surfaceNormal
            * rsqrt(max(dot(surfaceNormal, surfaceNormal), 1.0e-20));
        const float3 l = lightDirection
            * rsqrt(max(dot(lightDirection, lightDirection), 1.0e-20));
        const float facing = saturate(dot(n, l));
        const float surfaceGate = smoothstep(0.05, 0.75, facing);
        edgePortion *= lerp(1.0, surfaceGate, saturate(surfaceResponse));
    }

    edgePortion *= lerp(0.35, 1.0, saturate(fieldLuma * 4.0));
    const float threshold = saturate(brightnessThreshold);
    if (threshold > 0.0)
        edgePortion *= smoothstep(threshold, 1.0, saturate(fieldLuma));
    edgePortion *= saturate(responseGate);
    result = 1.0 + edgePortion;
    }
    }
    return result;
}
