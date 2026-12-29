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

EchelonFX | Volumetric Dust Core

Dust-only noise, depth fade, wind, mote, Beer-Lambert step and color
post-process helpers. These implementations are parsed only by Volumetric
Dust.


Include this header after EchelonFX_VolumetricCore.fxh.

===============================================================================*/



#pragma once


// Hash33: 3D -> 3-vector hash in [0,1)^3 (Dave Hoskins' hash, SM3-safe).
float3 EFX_VCore_Hash33(float3 p)
{
    p = float3(
        dot(p, float3(127.1, 311.7, 74.7)),
        dot(p, float3(269.5, 183.3, 246.1)),
        dot(p, float3(113.5, 271.9, 124.6)));
    return frac(sin(p) * 43758.5453);
}


// FBM: 4-octave fractal brownian motion in [0, ~1).
float EFX_VCore_FBM(float3 p)
{
    float v = 0.0;
    float a = 0.5;
    [unroll] for (int i = 0; i < 4; i++)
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
#if __RENDERER__ == 0x9000
    [flatten]
#else
    // Wind enable/strength are uniforms; skip the procedural field when wind is inactive.
    [branch]
#endif
    if (windEnable && windStrength > 0.0)
    {
        const float motionStrength = saturate(windStrength);
        const float t = timeSeconds * (0.05 + windSpeed * 0.30);
        const float depthPhase = EFX_VCore_DepthAnchoredPhase(dustDepth);
        float2 windP = float2(depthPhase + t, t * 0.7);
#if __RENDERER__ == 0x9000
        [flatten]
#else
        // Wind behavior and turbulence are uniforms; skip domain warping when it is unused.
        [branch]
#endif
        if ((windBehavior == 1 || windBehavior == 3) && windTurbulence > 0.0)
        {
            float2 warp = EFX_VCore_DomainWarp(windP);
            windP += warp * (windTurbulence * 6.0);
        }
        const float motion = EFX_VCore_ValueNoise3(float3(windP, 0.0));
        float gustMod = 1.0;
#if __RENDERER__ == 0x9000
        [flatten]
#else
        // Wind behavior and gust strength are uniforms; skip gust modulation when it is unused.
        [branch]
#endif
        if ((windBehavior == 2 || windBehavior == 3) && windGusts > 0.0)
        {
            const float gustPhase = t * 3.14159 - depthPhase * 0.5;
            const float gust = 0.5 + 0.5 * sin(gustPhase);
            gustMod = lerp(1.0, 0.35 + 0.9 * gust, saturate(windGusts));
        }
        density *= lerp(1.0, 0.35 + 1.3 * motion, motionStrength) * gustMod;
        windOffset = float3(motion * motionStrength * 2.0, -motion * motionStrength, 0.0);
    }
}


// Mote floating motion (independent of wind — the dancing flake drift).
// Anchored to dustDepth * 5.0 so the float phase varies with depth.
void EFX_VCore_MoteFloatMotion(
    float dustDepth, float timeSeconds,
    float floatSpeed, float floatStrength,
    inout float3 windOffset)
{
#if __RENDERER__ == 0x9000
    [flatten]
#else
    // Float strength and speed are uniforms; skip the trigonometric drift when disabled.
    [branch]
#endif
    if (floatStrength > 0.0 && floatSpeed > 0.0)
    {
        float ft = timeSeconds * floatSpeed;
        float phase = EFX_VCore_DepthAnchoredPhase(dustDepth);
        windOffset.x += cos(ft * 0.5 + phase) * floatStrength * 0.15;
        windOffset.y += sin(ft * 0.3 + phase) * floatStrength * 0.15;
    }
}


// Step transmittance from a per-step sigmaT and step length.
float EFX_VCore_StepTransmittance(float sigmaT, float stepLen)
{
    return exp(-max(sigmaT, 0.0) * stepLen);
}


// Mid-step transmittance (the midpoint rule for in-scattering).
float EFX_VCore_MidTransmittance(float transmittance, float stepTransmittance)
{
    // Both inputs are accumulated products of nonnegative Beer-Lambert
    // exponentials. Preserve an exact zero after complete extinction; sqrt(0)
    // is defined and must not be replaced with a positive radiance floor.
    return sqrt(max(transmittance * stepTransmittance, 0.0));
}


// Opacity from transmittance (1 - T), saturated to [0,1].
float EFX_VCore_OpacityFromTransmittance(float transmittance)
{
    return saturate(1.0 - transmittance);
}


// Apply the shared color post-process chain independently to haze and motes.
// Ambient response modulates the resolved element palette using one cached
// environment estimate. The ordered stages are chroma adaptation, ambient
// modulation, atmospheric tint, scattering tint and saturation.
// colorAdaptation: the element's Color Adaptation control in [0,1].
// envChroma: the shared dominant-light chromaticity estimate.
// ambientChroma: cached ambient RGB normalized by Rec.709 luminance.
// ambientLuma: cached ambient estimate's Rec.709 luminance.
// atmosphericTint: the element's Atmospheric Tint control in [0,1].
// depth: the atmospheric tint's depth coordinate.

void EFX_VCore_ApplyColorPostProcess(
    inout float3 dustColor, float3 dustLight,
    float3 ambientChroma, float ambientLuma,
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
        // Keep the resolved element palette while re-weighting it by the
        // cached environment chroma and luminance. The caller shares one
        // estimate between Haze and Motes, so no extra neighborhood reads run.
        const float3 ambientField = saturate(
            dustColor * ambientChroma * saturate(0.5 + ambientLuma));
        dustColor = lerp(dustColor, ambientField, saturate(ambientColorResponse));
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

    // Stagger the cycle phase per cell so adjacent particles do not fade in
    // lockstep. The age wraps into a deterministic cycle without fmod.
    const float safeLifetime = max(lifetime, EFX_EPSILON);
    const float spawnOffset = saturate(cellHashSeed) * safeLifetime;
    const float phaseTime = timeSeconds + spawnOffset;
    const float age = phaseTime
        - floor(phaseTime / safeLifetime) * safeLifetime;

    // A zero duty cycle is a true off state. Each transition is clamped to
    // half the live interval so short live windows can still reach full opacity.
    const float aliveWindow = safeLifetime * saturate(spawnRate);
    [flatten] if (aliveWindow <= EFX_EPSILON || age >= aliveWindow)
        return 0.0;

    const float fade = min(max(fadeDuration, 0.01), aliveWindow * 0.5);
    const float fadeIn = smoothstep(0.0, fade, age);
    const float fadeOut = smoothstep(0.0, fade, aliveWindow - age);
    return min(fadeIn, fadeOut);
}

// Companion to the lifecycle opacity: the SAME wrapped age (identical spawn
// offset, alive window and phase contract) mapped to a per-mote size
// multiplier. sizeOverLife is the amplitude in [-1,1]: 0 (the default)
// returns exactly 1.0 (constant size, bit-identical); positive values grow
// the mote from (1 - k) at spawn to (1 + k) at despawn, negative values
// shrink instead. Motes outside their alive window return 1.0 - the
// opacity gate alone decides visibility, so the size factor never
// resurrects a faded mote, and the wrap-time size jump lands where the
// fade envelope is exactly zero.
float EFX_VCore_MoteLifecycleSizeFactor(float cellHashSeed, float timeSeconds,
                                        float lifetime, float spawnRate,
                                        float sizeOverLife)
{
    [flatten] if (sizeOverLife == 0.0 || lifetime <= 0.0)
        return 1.0;

    const float safeLifetime = max(lifetime, EFX_EPSILON);
    const float spawnOffset = saturate(cellHashSeed) * safeLifetime;
    const float phaseTime = timeSeconds + spawnOffset;
    const float age = phaseTime
        - floor(phaseTime / safeLifetime) * safeLifetime;

    const float aliveWindow = safeLifetime * saturate(spawnRate);
    if (aliveWindow <= EFX_EPSILON || age >= aliveWindow)
        return 1.0;

    // Normalized progress across the alive window (the fade envelope's
    // domain): 0 at spawn, 1 at despawn.
    const float progress = saturate(age / max(aliveWindow, EFX_EPSILON));
    const float k = clamp(sizeOverLife, -1.0, 1.0);
    return lerp(1.0 - k, 1.0 + k, progress);
}
