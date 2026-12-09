/*=============================================================================

EchelonFX | Volumetric Core

Shared volumetric math, luminance and lighting primitives. Scene chroma, luminance-preserving color adaptation and color-preset resolution live in EchelonFX_SceneColor.fxh, which is included here for volumetric consumers. Effect-specific dust, fog and surface-response implementations are isolated in optional headers.

These routines were moved intact from EchelonFX_Common.fxh so effects that do
not consume this subsystem do not preprocess its implementation.

=============================================================================*/
#pragma once
#include "EchelonFX_Common.fxh"
#include "EchelonFX_SceneColor.fxh"

// Volumetric particle subsystems (folded here from the former standalone
// EchelonFX_VolumetricCore.fxh).
//
// These are the reusable depth, scene-lighting, luminance and color
// primitives consumed by more than one effect. They are intentionally
// stateless: every helper is a pure function of its inputs, so effect files
// retain their UI uniforms and per-effect tuning while common mathematics
// stays in one place. Dust-specific particle and wind code, Fog-specific
// extinction and layered ambient code, and the Virtual Lights surface-response
// helper are imported from their focused optional headers.
//
// The view-space contract (EFX_RT_TangentPair / EFX_RT_ViewPos /
// EFX_RT_ViewToUV) and the centralized Positioning Space subsystem built on
// it (the EFX_Spatial_ family: the three-space selector, the world-anchored
// motion compensation and the bounded anchor integration) live in
// EchelonFX_RayTracing.fxh; effect files include both headers and call
// EFX_RT_* / EFX_Spatial_* directly for view-space reconstruction and
// positioning.
//
// Production features:
//   - Noise / hashing   - shared 3D value noise; Dust owns FBM and domain warp.
//   - Luminance         - tone-mapped luma + scene-luminance adaptation.
//   - Lighting          - brightness gate, light response, HG phase.
//   - Depth             - shared depth-anchored phase.
//   - Color             - shared ambient ring, scattering tint and
//     atmospheric tint. Scene chroma, color adaptation and preset resolution
//     are single-sourced in EchelonFX_SceneColor.fxh.
//   - Optional modules  - Dust particle/wind/transmittance helpers, Fog's
//     closed-form extinction and layered ambient helpers, and Virtual Lights'
//     surface-response helper are compiled only by their consuming effects.
//   - World-space       - centralized Positioning Space subsystem (the
//     EFX_Spatial_ family in EchelonFX_RayTracingSpatial.fxh): three-space
//     selection, world-anchored motion compensation, frame-tag/epoch freshness,
//     sub-pixel ease-in, far-field damping and bounded anchor integration.
//
// Every helper follows the same fxc-safe policy the rest of the suite
// enforces: tex2Dlod-only fetches, [loop]-bounded variable counts, positive
// if-guards instead of dynamic continues, every division guarded with
// max(denominator, EFX_EPSILON).
// ===========================================================================

// --- Noise / hashing subsystem ------------------------------------------------

// Hash31: 1D -> scalar hash in [0,1).
float EFX_VCore_Hash31(float n)
{
    return frac(sin(n) * 43758.5453);
}

// ValueNoise3: trilinear-blended 3D value noise in [0,1).
float EFX_VCore_ValueNoise3(float3 p)
{
    float3 i = floor(p);
    float3 f = frac(p);
    f = f * f * (3.0 - 2.0 * f);
    float n000 = EFX_VCore_Hash31(dot(i + float3(0,0,0), float3(1,57,113)));
    float n100 = EFX_VCore_Hash31(dot(i + float3(1,0,0), float3(1,57,113)));
    float n010 = EFX_VCore_Hash31(dot(i + float3(0,1,0), float3(1,57,113)));
    float n110 = EFX_VCore_Hash31(dot(i + float3(1,1,0), float3(1,57,113)));
    float n001 = EFX_VCore_Hash31(dot(i + float3(0,0,1), float3(1,57,113)));
    float n101 = EFX_VCore_Hash31(dot(i + float3(1,0,1), float3(1,57,113)));
    float n011 = EFX_VCore_Hash31(dot(i + float3(0,1,1), float3(1,57,113)));
    float n111 = EFX_VCore_Hash31(dot(i + float3(1,1,1), float3(1,57,113)));
    float nx00 = lerp(n000, n100, f.x);
    float nx10 = lerp(n010, n110, f.x);
    float nx01 = lerp(n001, n101, f.x);
    float nx11 = lerp(n011, n111, f.x);
    float nxy0 = lerp(nx00, nx10, f.y);
    float nxy1 = lerp(nx01, nx11, f.y);
    return lerp(nxy0, nxy1, f.z);
}

// --- Luminance subsystem ------------------------------------------------------

// Tone-mapped luma from a raw linear-luma sample (Reinhard-style curve).
float EFX_VCore_ToneMappedLuma(float luma)
{
    return luma / (luma + 1.0);
}

// Scene luminance adaptation factor in [0, ~1.15].
// strength: the per-effect Scene Luminance Adaptation slider in [0,1].
float EFX_VCore_SceneLumaAdapt(float toneMappedLuma, float strength)
{
    return lerp(1.0, toneMappedLuma + 0.15, saturate(strength));
}

// --- Lighting subsystem -------------------------------------------------------

// BrightnessGate: scene pixels above the threshold illuminate the dust.
float EFX_VCore_BrightnessGate(float toneMappedLuma, float threshold)
{
    return smoothstep(threshold, threshold + 0.25, toneMappedLuma);
}

// Contrast-shape a normalized scene-light response around its midpoint.
// 1.0 is an exact no-op; values below 1 flatten the response, while values
// above 1 separate dim and bright regions more aggressively. This operates
// on the additional lighting response, never on the original scene color.
float EFX_VCore_ContrastResponse(float response, float contrast)
{
    const float c = clamp(contrast, 0.25, 2.0);
    if (c == 1.0) return response;
    return saturate((response - 0.5) * c + 0.5);
}

// Per-system light response factor. The optional contrast control shapes only
// the threshold gate; its default keeps every existing call bit-identical.
float EFX_VCore_LightResponse(float toneMappedLuma, float threshold, float response,
                              float contrast = 1.0)
{
    if (threshold <= 0.0 || response <= 0.0) return 1.0;
    float gate = EFX_VCore_BrightnessGate(toneMappedLuma, threshold);
    gate = EFX_VCore_ContrastResponse(gate, contrast);
    return 0.20 + gate * max(response, 0.0);
}

// Henyey-Greenstein phase function value (unbounded — the caller weights it).
float EFX_VCore_HGPhase(float cosTheta, float asymmetry)
{
    float a2 = asymmetry * asymmetry;
    float denom = 1.0 + a2 - 2.0 * asymmetry * cosTheta;
    return (1.0 - a2) / pow(max(denom, EFX_EPSILON), 1.5);
}

// HG-modulated light response: multiplies the response by the HG phase
// (scaled by 0.25 so the phase modulates rather than dominates).
float EFX_VCore_HGLightResponse(float luma, float response, float asymmetry)
{
    if (abs(asymmetry) <= 0.0) return response;
    float cosTheta = saturate(luma * 2.0 - 1.0);
    float hg = EFX_VCore_HGPhase(cosTheta, asymmetry);
    return response * lerp(1.0, hg * 0.25, saturate(abs(asymmetry)));
}

// --- Shared depth phase -------------------------------------------------------

// Depth-anchored phase for the wind/motion (depth * 5.0).
float EFX_VCore_DepthAnchoredPhase(float depth)
{
    return depth * 5.0;
}

// --- Color subsystem ----------------------------------------------------------

// 9-tap ring ambient estimate. Isotropic in pixels (the x radius is
// divided by the aspect ratio so every tap sits the same pixel distance
// from the pixel). radiusMul is the radius in multiples of the pixel size.
float3 EFX_VCore_AmbientColor(float2 uv, float3 srcColor, float radiusMul)
{
    float2 px = ReShade::PixelSize;
    float2 radius = float2(radiusMul * px.x, radiusMul * px.y);
    float3 sum = srcColor;
    float w = 1.0;
    [unroll] for (int i = 0; i < 8; i++)
    {
        float a = float(i) * 0.785398;
        float2 off = float2(cos(a), sin(a)) * radius;
        float3 s = EFX_SampleColor(EFX_ClampUV(uv + off)).rgb;
        sum += s;
        w += 1.0;
    }
    return sum * rcp(w);
}

// Luminance-preserving scattering tint (the canonical shared form; the
// Volumetric Dust color post-process chain and the Volumetric Fog color
// assembly both route through it). Drives the color's brightness with the
// local light scalar while keeping its chroma offsets: the color's per-
// channel deviations from its own average are preserved verbatim, so bright
// sources genuinely tint the medium around them without shifting its hue.
// light: the local light luminance the medium's brightness follows.
// response: the consumer's scattering-tint control in [0,1].
float3 EFX_VCore_ScatteringTint(float3 color, float light, float response)
{
    float avg = dot(color, 0.333);
    float3 tinted = saturate(color - avg.xxx + light.xxx);
    return lerp(color, tinted, saturate(response));
}

// Aerial-perspective color drift (the shared atmospheric color law): as the
// depth coordinate grows, the color drifts toward the shared aerial palette
// (a cool, desaturated morning-haze tone) - the COLOR response of aerial
// perspective, independent of any density/extinction shaping (the consumers'
// Atmospheric Perspective intensity controls). The response builds from the
// mid-depth (0.15) toward the far plane (1.0) through a smoothstep, so near
// fields keep their palette and only the distant medium carries the
// atmospheric read. Luma-preserving: the palette is applied at the color's
// own luminance, so the drift shifts hue and chroma without brightening.
// depth:    the law's depth coordinate (normalized linearized depth, or the
//           consumer's span-normalized coordinate - the law is agnostic).
// strength: the consumer's Atmospheric Tint control in [0,1] (0 = the
//           resolved color unchanged, bit-identical).
float3 EFX_VCore_AtmosphericTint(float3 color, float depth, float strength)
{
    const float st = saturate(strength);
    [flatten] if (st <= 0.0)
        return color;
    const float response = smoothstep(0.15, 1.0, saturate(depth)) * st;
    [flatten] if (response <= 0.0)
        return color;
    // The shared aerial palette at the color's own luminance (hue/chroma
    // coupling only - the drift never brightens the tint).
    const float3 aerial = float3(0.62, 0.70, 0.80);
    const float srcLuma = max(EFX_Luma(color), 0.0);
    const float aerialLuma = EFX_Luma(aerial);
    const float3 tinted = saturate(aerial * (srcLuma * rcp(max(aerialLuma, EFX_EPSILON))));
    return lerp(color, tinted, response);
}

