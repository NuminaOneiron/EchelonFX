/*=============================================================================

EchelonFX | Volumetric Core

Shared volumetric lighting, color adaptation, particle lifecycle and color-preset helpers.

These routines were moved intact from EchelonFX_Common.fxh so effects that do
not consume this subsystem do not preprocess its implementation.

=============================================================================*/
#pragma once
#include "EchelonFX_Common.fxh"

// Volumetric particle subsystems (folded here from the former standalone
// EchelonFX_VolumetricCore.fxh).
//
// These are the reusable view-space, world-space, scene lighting, luminance,
// depth, wind, Beer-Lambert and color primitives every volumetric-particle
// effect (Volumetric Dust today, any future volumetric-particle effect)
// consumes. They are intentionally stateless: every helper is a pure
// function of its inputs, so the effect files retain their UI uniforms and
// per-effect tuning while the mathematical core stays in one place.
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
//   - Noise / hashing   - 3D value noise, FBM, curl-style domain warp.
//   - Luminance         - tone-mapped luma + scene-luminance adaptation.
//   - Lighting          - brightness gate, light response, HG phase.
//   - Depth             - depth ratio, atmospheric fade, depth-anchored phase.
//   - Wind / motion     - depth-anchored wind + mote float motion.
//   - Beer-Lambert      - the closed-form extinction term, per-step
//     transmittance + midpoint rule.
//   - Color             - ambient ring + layered ambient estimate, the shared
//     scattering tint, color post-process, preset resolver.
//   - World-space       - superseded by the centralized Positioning Space
//     subsystem (the EFX_Spatial_ family in EchelonFX_RayTracing.fxh, built
//     on the view-space reconstruction contract in the same header): the
//     three-space selector, the world-anchored motion compensation (now with
//     the frame-tag/epoch freshness, the sub-pixel ease-in and the far-field
//     damping) and the bounded anchor integration live there.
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

// Hash33: 3D -> 3-vector hash in [0,1)^3 (Dave Hoskins' hash, SM3-safe).
float3 EFX_VCore_Hash33(float3 p)
{
    p = float3(
        dot(p, float3(127.1, 311.7, 74.7)),
        dot(p, float3(269.5, 183.3, 246.1)),
        dot(p, float3(113.5, 271.9, 124.6)));
    return frac(sin(p) * 43758.5453);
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

// FBM: 4-octave fractal brownian motion in [0, ~1).
float EFX_VCore_FBM(float3 p)
{
    float v = 0.0;
    float a = 0.5;
    [loop] for (int i = 0; i < 4; i++)
    {
        v += a * EFX_VCore_ValueNoise3(p);
        p *= 2.0;
        a *= 0.5;
    }
    return v;
}

// Domain warp (curl-style): two decorrelated noise samples offset along
// a perpendicular axis produce a swirling vector field the wind and
// plume motion advects through. Returns the warp offset in [-0.5, 0.5]^2.
float2 EFX_VCore_DomainWarp(float2 p)
{
    return float2(
        EFX_VCore_ValueNoise3(float3(p * 0.53 + 4.7, 0.0)),
        EFX_VCore_ValueNoise3(float3(p * 0.53 + 9.3, 0.0))) - 0.5;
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

// Per-system light response factor.
// Returns 1.0 (a neutral no-op) when both threshold and response are 0.
float EFX_VCore_LightResponse(float toneMappedLuma, float threshold, float response)
{
    if (threshold <= 0.0 || response <= 0.0) return 1.0;
    float gate = EFX_VCore_BrightnessGate(toneMappedLuma, threshold);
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

// --- Depth subsystem ----------------------------------------------------------

// Normalized depth ratio in [0,1] (stepDepth / marchDistance).
float EFX_VCore_DepthRatio(float stepDepth, float marchDistance)
{
    return saturate(stepDepth / max(marchDistance, EFX_EPSILON));
}

// Atmospheric perspective fade in [0.3, 1.0] for the haze density.
// near dust is full density (1.0), far dust is 30% density.
float EFX_VCore_AtmosphericFade(float stepDepth, float marchDistance, float atmosphericPerspective)
{
    float ratio = EFX_VCore_DepthRatio(stepDepth, marchDistance);
    return lerp(1.0, 0.3, saturate(ratio * saturate(atmosphericPerspective)));
}

// Depth-anchored phase for the wind/motion (depth * 5.0).
float EFX_VCore_DepthAnchoredPhase(float depth)
{
    return depth * 5.0;
}

// --- Wind / motion subsystem --------------------------------------------------

// Per-system depth-anchored wind computation (drift + optional turbulence +
// gusts). The motion is anchored to the scene depth via depthPhase =
// dustDepth * 5.0 so the dust does NOT shift with the camera. The wind
// offset is added to the per-step view-space position so the noise field
// advects through the volume rather than the screen plane.
//
// Behavior layers (windBehavior):
//   0 Drift                      - temporal + depth-anchored advection
//   1 Drift + Turbulence         - domain-warps the motion field
//   2 Drift + Gusts              - periodic temporal density pulses
//   3 Drift + Turbulence + Gusts - both
void EFX_VCore_ComputeWind(
    bool windEnable, int windBehavior, float windSpeed, float windStrength,
    float windTurbulence, float windGusts,
    float dustDepth, float timeSeconds,
    inout float density, out float3 windOffset)
{
    windOffset = 0.0.xxx;
    [flatten] if (windEnable && windStrength > 0.0)
    {
        const float motionStrength = saturate(windStrength);
        const float t = timeSeconds * (0.05 + windSpeed * 0.30);
        const float depthPhase = EFX_VCore_DepthAnchoredPhase(dustDepth);
        float2 windP = float2(depthPhase + t, t * 0.7);
        [flatten] if ((windBehavior == 1 || windBehavior == 3) && windTurbulence > 0.0)
        {
            float2 warp = EFX_VCore_DomainWarp(windP);
            windP += warp * (windTurbulence * 6.0);
        }
        const float motion = EFX_VCore_ValueNoise3(float3(windP, 0.0));
        float gustMod = 1.0;
        [flatten] if ((windBehavior == 2 || windBehavior == 3) && windGusts > 0.0)
        {
            const float gustPhase = t * 3.14159 - depthPhase * 0.5;
            const float gust = 0.5 + 0.5 * sin(gustPhase);
            gustMod = lerp(1.0, 0.35 + 0.9 * gust, saturate(windGusts));
        }
        density *= lerp(1.0, 0.35 + 1.3 * motion, motionStrength) * gustMod;
        windOffset = float3(motion * motionStrength * 2.0, -motion * motionStrength, 0.0);
        // (The former animDebug/noiseDebug out-parameters had zero consumers
        // suite-wide - the dead stores and their saturate math are removed.)
    }
}

// Mote floating motion (independent of wind — the dancing flake drift).
// Anchored to dustDepth * 5.0 so the float phase varies with depth.
void EFX_VCore_MoteFloatMotion(
    float dustDepth, float timeSeconds,
    float floatSpeed, float floatStrength,
    inout float3 windOffset)
{
    [flatten] if (floatStrength > 0.0 && floatSpeed > 0.0)
    {
        float ft = timeSeconds * floatSpeed;
        float phase = EFX_VCore_DepthAnchoredPhase(dustDepth);
        windOffset.x += cos(ft * 0.5 + phase) * floatStrength * 0.15;
        windOffset.y += sin(ft * 0.3 + phase) * floatStrength * 0.15;
    }
}

// --- World-space grounding subsystem ------------------------------------------
//
// SUPERSEDED: the world-anchored camera-motion compensation moved into the
// centralized Positioning Space subsystem (the EFX_Spatial_ family in
// Core/EchelonFX_RayTracing.fxh, built directly on the view-space
// reconstruction contract that lives in the same header). The former
// EFX_VCore_WorldSpaceOffset - the plain motion-vector compensation the
// Volumetric Dust effect consumed - is retired: its canonical replacement is
// EFX_Spatial_WorldOffset, which carries the same view-space compensation
// contract plus the centralized positioning semantics (the three-space
// selector, the frame-tag/epoch publication freshness, the sub-pixel ease-in
// over pixel-quantized motion and the far-field parallax damping) and the
// bounded anchor-integration step for texture-integrated World Space
// anchors (EFX_Spatial_IntegrateAnchor, the Virtual Lights pattern). See
// the Positioning Space subsystem header in EchelonFX_RayTracing.fxh for the
// full contract (spaces, units, safe degradation, temporal stability).

// --- Beer-Lambert extinction subsystem ----------------------------------------

// Closed-form extinction term of the exponential atmospheric models: the
// fog's Distance and Scattered density models (and any future exponential
// extinction consumer) share this one implementation. The identity
//   extinction 1 - 2^(-x * log2(e)) == 1 - e^(-x)
// holds because the 1.442695 factor inside exp2 is log2(e), so
// exp2(-x * 1.442695) == e^(-x) exactly; the base-2 form is the SM3-safe
// exponentiation path. The function returns the extinction (1 -
// transmittance), not the transmittance itself; the caller passes the plain
// density*span-position product and the function performs the natural-to-
// base-2 conversion internally (the call-site contract). The
// per-step Beer-Lambert transmittance family below (EFX_VCore_StepTransmittance)
// is the marched counterpart of the same extinction law.
float EFX_VCore_ExtinctionTerm(float x)
{
    return saturate(1.0 - exp2(-max(x, 0.0) * 1.442695));
}

// Step transmittance from a per-step sigmaT and step length.
float EFX_VCore_StepTransmittance(float sigmaT, float stepLen)
{
    return exp(-max(sigmaT, 0.0) * stepLen);
}

// Mid-step transmittance (the midpoint rule for in-scattering).
float EFX_VCore_MidTransmittance(float transmittance, float stepTransmittance)
{
    return sqrt(max(transmittance * stepTransmittance, EFX_EPSILON));
}

// Opacity from transmittance (1 - T), saturated to [0,1].
float EFX_VCore_OpacityFromTransmittance(float transmittance)
{
    return saturate(1.0 - transmittance);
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

// Layered ambient estimate — the coarse + fine two-ring form the Volumetric
// Fog effect's Ambient Color Response consumes (canonical implementation;
// the fog routes its gather through this component so the ambient family
// lives in one place). Two radii sample two scales of the environment: the
// coarse 8-tap ring supplies the wide illumination context, the fine 4-tap
// cross keeps nearby chroma detail, and the 0.3 mix weights the coarse read
// (the shipped form, bit-identical at every scale).
//
// Both rings are isotropic in pixels (each ring's x radius divides by the
// aspect ratio so every tap sits the same PIXEL distance from the pixel) and
// scale proportionally with radiusScale — the consumer's cross-pixel
// neighborhood scale (for the fog: the shared Fog Radius over its shipped
// 24.0 default, so the ring is unchanged at the default configuration).
// Direction sets are literal constants (not cos/sin loops) so every tap
// position is bit-stable across compilers.
// radiusScale: the consumer's radius multiplier (0..; 1.0 = the shipped
// default neighborhood).
float3 EFX_VCore_AmbientColorLayered(float2 uv, float3 srcColor, float radiusScale)
{
    // Isotropic in pixels: the rings' UV offsets divide the x radius by
    // the aspect ratio so every tap sits the same PIXEL distance from the
    // pixel (an aspect MULTIPLICATION on an offset would stretch the ring
    // into an aspect^2 ellipse whose E/W taps pin to the screen edges at
    // 16:9 - the inverse of the suite's isotropic-space convention, which
    // multiplies POSITIONS by the aspect).
    const float2 ambRadius = float2(0.3 * radiusScale / BUFFER_ASPECT_RATIO, 0.3 * radiusScale);
    const float2 ambDir[8] = {
        float2(1.0, 0.0), float2(0.7071, 0.7071), float2(0.0, 1.0), float2(-0.7071, 0.7071),
        float2(-1.0, 0.0), float2(-0.7071, -0.7071), float2(0.0, -1.0), float2(0.7071, -0.7071)
    };
    float3 envSum = srcColor;
    [unroll]
    for (int a = 0; a < 8; ++a)
        envSum += EFX_SampleColor(EFX_ClampUV(uv + ambDir[a] * ambRadius)).rgb;
    const float3 env = envSum * (1.0 / 9.0);
    // Multi-radius ambient: add a fine 4-tap cross ring at 0.1 radius
    float3 fineEnvSum = srcColor;
    float2 fineDir[4] = { float2(1,0), float2(-1,0), float2(0,1), float2(0,-1) };
    float2 fineRadius = float2(0.1 * radiusScale / BUFFER_ASPECT_RATIO, 0.1 * radiusScale);
    [unroll] for (int f = 0; f < 4; ++f)
        fineEnvSum += EFX_SampleColor(EFX_ClampUV(uv + fineDir[f] * fineRadius)).rgb;
    float3 fineEnv = fineEnvSum * (1.0 / 5.0);
    return lerp(env, fineEnv, 0.3);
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

// Luminance-preserving chroma adaptation (the shared color-coupling law):
// progressively couples an effect's resolved color toward the scene's
// dominant light-source chromaticity while keeping the color's own
// luminance - the chroma counterpart of the shared scene-luminance
// adaptation (EFX_VCore_SceneLumaAdapt). Unlike the Chroma preset (which
// REPLACES the palette outright), adaptation is a continuous blend that
// works on top of ANY resolved palette (Natural, Warm, Custom...), so the
// effect keeps its tuned character while progressively inheriting the
// neighborhood light's hue: warm sources warm the tint, cool sources cool
// it, neutral light leaves it untouched.
// envChroma: the scene's dominant light chromaticity (the shared
//            EFX_VCore_DominantChroma estimate, luminance-normalized;
//            callers gate its 8-tap gather on adaptation > 0).
// strength:  the consumer's Color Adaptation control in [0,1] (0 = the
//            resolved color unchanged, bit-identical).
float3 EFX_VCore_ColorAdaptation(float3 color, float3 envChroma, float strength)
{
    const float st = saturate(strength);
    [flatten] if (st <= 0.0)
        return color;
    // The adapted chroma at the color's own luminance: the environment's
    // per-unit-luma chroma scaled to the source's luma, so the coupling
    // shifts hue without brightening or darkening the tint.
    const float srcLuma = max(EFX_Luma(color), 0.0);
    const float envLuma = max(EFX_Luma(max(envChroma, 0.0.xxx)), EFX_EPSILON);
    const float3 adapted = saturate(max(envChroma, 0.0.xxx) * (srcLuma * rcp(envLuma)));
    return lerp(color, adapted, st);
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

// Apply the shared color post-process chain (invoked separately per element,
// e.g. the haze color and the mote color): the chroma adaptation, the
// ambient color response, the atmospheric tint, the luminance-preserving
// scattering tint and the saturation, in that order - the palette couples to
// the environment's dominant light first, the ambient estimate re-weights it
// with the wide environmental context, the aerial perspective drifts it with
// depth, and the light-driven tint and chroma shaping finish the chain.
// colorAdaptation:  the element's Color Adaptation control in [0,1] (0 = the
//                   palette unchanged; couples toward envChroma).
// envChroma:        the scene's dominant light chromaticity (the shared
//                   DominantChroma estimate; only consumed while
//                   colorAdaptation > 0 - callers gate its gather).
// atmosphericTint:  the element's Atmospheric Tint control in [0,1] (0 = no
//                   aerial drift).
// depth:            the atmospheric tint's depth coordinate.
void EFX_VCore_ApplyColorPostProcess(
    inout float3 dustColor, float2 uv, float3 srcColor, float3 dustLight,
    float saturation, float colorScattering, float ambientColorResponse,
    float colorAdaptation = 0.0, float3 envChroma = 1.0.xxx,
    float atmosphericTint = 0.0, float depth = 0.0)
{
    [flatten] if (colorAdaptation > 0.0)
    {
        dustColor = EFX_VCore_ColorAdaptation(dustColor, envChroma, colorAdaptation);
    }

    [flatten] if (ambientColorResponse > 0.0)
    {
        float3 ambient = EFX_VCore_AmbientColor(uv, srcColor, 3.0);
        dustColor = lerp(dustColor, ambient, saturate(ambientColorResponse));
    }

    [flatten] if (atmosphericTint > 0.0)
    {
        dustColor = EFX_VCore_AtmosphericTint(dustColor, depth, atmosphericTint);
    }

    [flatten] if (colorScattering > 0.0)
    {
        dustColor = EFX_VCore_ScatteringTint(dustColor, dustLight.x, colorScattering);
    }

    [flatten] if (abs(saturation - 1.0) > 1.0e-4)
    {
        float gray = EFX_Luma(dustColor);
        dustColor = lerp(gray.xxx, dustColor, max(saturation, 0.0));
    }
}

// Surface-tinted illumination (the shared light-surroundings interaction
// law): re-weights a light's emitted energy by the surface it lands on -
// the per-channel reflectance of the pixel's own scene color, normalized by
// its brightest channel. The modulation is the surface's REFLECTANCE
// SPECTRUM (not its absolute brightness - the additive composite already
// accounts for the surface's level): a red-lit wall keeps the red channel
// and absorbs the green/blue, a dark blue wall keeps the blue response, a
// white surface returns the emission unchanged. Energy-never-increasing:
// every factor lies in [0,1], so the modulated glow can only be re-weighted
// toward the surface's palette, never amplified. The default response 0
// returns the emission unchanged (bit-identical).
// emission:    the light's resolved emission (the field plus its in-scatter).
// sceneColor:  the pixel's own source (scene) color.
// response:    the light's Surface Response control in [0,1].
float3 EFX_VCore_SurfaceTint(float3 emission, float3 sceneColor, float response)
{
    const float st = saturate(response);
    [flatten] if (st <= 0.0)
        return emission;
    const float3 albedo = max(sceneColor, 0.0.xxx);
    const float peak = max(albedo.r, max(albedo.g, albedo.b));
    // A black surface carries no reflectance evidence: keep the emission
    // unchanged rather than nulling it (the additive composite still lifts
    // genuinely black pixels, so the light must not vanish there).
    [flatten] if (peak <= 1.0e-4)
        return emission;
    const float3 reflectance = albedo * rcp(peak);
    return lerp(emission, emission * reflectance, st);
}

// --- The centralized Custom Preset color contract ------------------------------
//
// Every EchelonFX color picker (the Volumetric Fog / Dust media palettes, the
// Virtual Lights per-light emission colors, the Depth of Field bokeh tint and
// the Adaptive Lens dirt / sprite / streak tints) resolves through ONE shared
// preset table. The option list is fixed suite-wide:
//
//   Natural, Chroma, Source, Warm, Cold, Custom
//
// The Adaptive Lens dirt pickers prepend their pathway-specific Texture
// option (their local combo index 0 is the Texture mode; the six shared
// entries follow, so those callers subtract 1 before resolving here).
//
//   Natural: the effect's own tailored default color - every color picker
//            carries its own tuned Natural (the fog, the dust and each
//            virtual light differ), and the picker's Color control defaults
//            to the same value so the Custom entry starts where Natural is.
//   Chroma:  the pixel's own light-source chromaticity (the caller's local
//            estimate - EFX_VCore_LocalChroma, or a feature-local
//            equivalent). Unlike Source, which applies the pixel's raw
//            color, Chroma normalizes that color to a luminance-preserving
//            hue, so it tints without a neighborhood fetch or a spatial
//            ghost.
//   Source:  the pixel's source (scene) color, clamped non-negative (the
//            resolved color feeds radiance arithmetic, so negative scene
//            values - possible in wide-gamut/HDR framebuffers - must not
//            leak through).
//   Warm / Cold: the shared suite-wide golden-warm and cold-morning palette.
//   Custom:  the picker's own Color control.
#define EFX_PRESET_NATURAL 0
#define EFX_PRESET_CHROMA  1
#define EFX_PRESET_SOURCE  2
#define EFX_PRESET_WARM    3
#define EFX_PRESET_COLD    4
#define EFX_PRESET_CUSTOM  5

static const float3 EFX_PRESET_WARM_COLOR = float3(0.90, 0.75, 0.45);
static const float3 EFX_PRESET_COLD_COLOR = float3(0.55, 0.65, 0.80);

// Resolve a picker color from its preset selector and the four
// caller-supplied colors (naturalColor: the picker's tailored Natural;
// customColor: the picker's Color control, saturated like every color-picker
// UI value; sourceColor: the pixel's source scene color; chromaColor: the
// scene's dominant light-source chromaticity).
float3 EFX_ResolveColorPreset(int preset, float3 naturalColor, float3 customColor,
                              float3 sourceColor, float3 chromaColor)
{
    float3 c = saturate(customColor);
    if (preset == EFX_PRESET_NATURAL)      c = saturate(naturalColor);
    else if (preset == EFX_PRESET_CHROMA)  c = saturate(chromaColor);
    else if (preset == EFX_PRESET_SOURCE)  c = max(sourceColor, 0.0.xxx);
    else if (preset == EFX_PRESET_WARM)    c = EFX_PRESET_WARM_COLOR;
    else if (preset == EFX_PRESET_COLD)    c = EFX_PRESET_COLD_COLOR;
    return c;
}

// The scene's dominant light-source chromaticity: a bounded, pixel-isotropic
// 8-tap ring around the pixel (the same fixed-direction ring the shared
// AmbientColor core uses, at a tighter radius) whose taps are weighted by
// their luminance above a mid-gray bias, so the brightest light sources in
// the neighborhood dominate the chromaticity while dim surfaces contribute
// (nearly) nothing. Each tap is normalized by its own luma (a neutral tap
// stays white), so the result is a luminance-preserving hue multiplier;
// falls back to the pixel's own chroma when the neighborhood carries no
// dominant light and to neutral white when the pixel itself is dark.
// Consumed by the Color Adaptation path only; the Chroma preset uses the
// local EFX_VCore_LocalChroma instead so a bright source cannot tint distant
// pixels. The 8 fetches run only while an adaptation control is above 0 (the
// uniform-coherent gate lives at the call sites).
float3 EFX_VCore_DominantChroma(float2 uv, float3 srcColor)
{
    const float2 radius = float2(0.12 / BUFFER_ASPECT_RATIO, 0.12);
    const float2 dir[8] = {
        float2(1.0, 0.0), float2(0.7071, 0.7071), float2(0.0, 1.0), float2(-0.7071, 0.7071),
        float2(-1.0, 0.0), float2(-0.7071, -0.7071), float2(0.0, -1.0), float2(0.7071, -0.7071)
    };
    float3 weightedSum = 0.0.xxx;
    float weightSum = 0.0;
    [unroll]
    for (int i = 0; i < 8; ++i)
    {
        const float3 tap = EFX_SampleColor(EFX_ClampUV(uv + dir[i] * radius)).rgb;
        const float luma = EFX_Luma(tap);
        const float weight = max(luma - 0.25, 0.0);
        weightedSum += tap * weight;
        weightSum += luma * weight;
    }
    if (weightSum > 1.0e-4)
        return weightedSum * rcp(weightSum);
    // No dominant light in the neighborhood: the pixel's own chroma, or the
    // neutral white when the pixel is dark too (the tint never goes black).
    const float srcSum = srcColor.r + srcColor.g + srcColor.b;
    return (srcSum > 1.0e-4) ? srcColor * rcp(srcSum) : 1.0.xxx;
}

// The pixel's own light-source chromaticity: the zero-radius counterpart of
// EFX_VCore_DominantChroma. Each channel is divided by the pixel's luma (the
// same per-tap normalization the ring applies), so a neutral pixel stays
// white and the tint neither brightens nor darkens it; a black pixel falls
// back to neutral white. No neighborhood fetch executes, so the preset
// cannot reproduce a bright source into distant fog, dust, light or bokeh
// pixels (the "ghost" the ring created). Consumed by the Chroma preset; the
// neighborhood estimate remains the Color Adaptation path.
float3 EFX_VCore_LocalChroma(float3 srcColor)
{
    const float3 c = max(srcColor, 0.0.xxx);
    const float luma = EFX_Luma(c);
    // A black pixel has no defined hue; neutral white keeps the tint from
    // multiplying the effect color to black in unlit regions.
    return (luma > 1.0e-4) ? saturate(c * rcp(luma)) : 1.0.xxx;
}

// --- Mote lifecycle subsystem -------------------------------------------------
//
// The production mote spawn/drift/fade technique: each mote cell carries a
// deterministic spawn time derived from its hash, and the mote's age within
// its lifetime determines a fade-in / hold / fade-out envelope. This makes
// the motes appear to randomly generate, drift across the screen, and fade
// out over several seconds — the standard "dust mote in a light beam"
// behavior.
//
// The lifecycle is gated by the cell hash so individual motes in the same
// cell spawn at different times (decorrelated lifecycles), and the age
// wraps modulo the lifetime so the lifecycle repeats indefinitely. The
// fade envelope is a smoothstep on both ends so the mote fades in over
// fadeDuration, holds at full opacity, then fades out over fadeDuration.
//
// Returns the lifecycle opacity multiplier in [0,1] (0 = mote not yet
// spawned or already faded out, 1 = mote at full opacity).
float EFX_VCore_MoteLifecycleOpacity(float cellHashSeed, float timeSeconds,
                                     float lifetime, float spawnRate,
                                     float fadeDuration)
{
    [flatten] if (lifetime <= 0.0)
        return 1.0;
    // Per-cell spawn offset: the cell hash determines when this mote's
    // lifecycle starts, decorrelated from neighboring cells so motes fade
    // in and out independently (the "random generation" behavior).
    float spawnOffset = cellHashSeed * lifetime;
    // The mote's age within its current lifecycle cycle.
    // ReShade FX has no fmod intrinsic; use the floor-and-subtract form.
    float safeLifetime = max(lifetime, EFX_EPSILON);
    float age = timeSeconds + spawnOffset - floor((timeSeconds + spawnOffset) / safeLifetime) * safeLifetime;
    // Spawn rate controls the duty cycle: at 1.0 the mote is alive for the
    // full lifetime; at 0.5 it is alive for half the lifetime then respawns
    // after a gap; at 0 it is always fading out. The alive window scales
    // linearly with spawnRate.
    float aliveWindow = lifetime * saturate(spawnRate);
    [flatten] if (age > aliveWindow)
        return 0.0;
    // Fade envelope: fade in over fadeDuration at the start, hold at full
    // opacity, fade out over fadeDuration at the end.
    float fade = max(fadeDuration, 0.01);
    float fadeIn = saturate(age / fade);
    float fadeOut = saturate((aliveWindow - age) / fade);
    return min(fadeIn, fadeOut);
}
