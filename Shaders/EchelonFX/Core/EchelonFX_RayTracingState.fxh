/*=============================================================================

 _____     _          _             _______  __
| ____|___| |__   ___| | ___  _ __ |  ___\ \/ /
| _| / __| '_ \ / _ \ |/ _ \| '_ \| |_   \  /
| |__| (__| | | |  __/ | (_) | | | |  _|  /  \
|_____\___|_| |_|\___|_|\___|_| |_|_|   /_/_\

This file is open-source and provided to the community "as is" without any express or implied warranties. It may be used and copied freely and without restriction.

===============================================================================

EchelonFX | Ray Tracing State

The framework/local enable and parameter resolver for five RT consumers.
Framework control textures and general resolvers remain in Kernel.

============================================================================*/

#pragma once
#include "ReShade.fxh"

// Shared Ray Tracing global state. Every ray-tracing / ray-marching
// implementation resolves its effective RT enable and the shared RT parameters
// (Ray Length, Camera FOV, Temporal Jitter, Jitter Pattern, Ray Spread,
// Scatter, Dispersion) through this one call. The per-effect "Override Ray
// Tracing" toggle implicitly enables RT for that effect regardless of the
// framework's global toggle (the local "Enable Ray Tracing" toggle is retired
// - the override IS the enable). When the override is off, the framework's
// global toggle (texel 7.x) governs. The shared parameters are always
// inherited from the framework (texels 7-8) when it is running, falling back
// to the per-effect local RT parameter values otherwise.
// ---------------------------------------------------------------------------
struct EFX_RTGlobalState
{
    bool  enabled;        // resolved: overrideRT || (frameworkActive && globalRTEnable)
    float rayLength;      // shared ray march reach multiplier
    float cameraFov;      // shared camera vertical FOV (degrees, aspect-corrected)
    bool  temporalJitter; // shared stochastic decorrelation toggle
    int   jitterPattern;  // shared phase source (0 = IGN, 1 = Blue Noise)
};

// Local-RT-params overload: the per-effect "Override Ray Tracing" toggle
// (overrideRT) controls the parameter SOURCE, not just the enable. When
// overrideRT is true, the resolver returns the effect's own local RT
// parameter values (the EFX_<prefix>RT* uniforms the effect declares); when
// false, it returns the framework's shared texel 7-8 values. The enable
// verdict follows the same rule (overrideRT forces enable on; otherwise the
// framework's global RT toggle on texel 7.x governs). When the framework is
// inactive the local values apply directly with enable = overrideRT (so the
// effect's own Override Ray Tracing toggle is still honored in standalone
// operation).
EFX_RTGlobalState EFX_Kernel_RTState(
    bool overrideRT, bool frameworkActive, float4 texel7, float4 texel8,
    float localRayLength,
    float localCameraFov, bool localTemporalJitter, int localJitterPattern)
{
    EFX_RTGlobalState s;
    if (frameworkActive)
    {
        s.enabled = overrideRT || texel7.x > 0.5;
        if (overrideRT) {
            s.rayLength = localRayLength;
            s.cameraFov = localCameraFov;
            s.temporalJitter = localTemporalJitter;
            s.jitterPattern = localJitterPattern;
        } else {
            s.rayLength = texel7.y;
            s.cameraFov = texel7.z;
            s.temporalJitter = texel7.w > 0.5;
            s.jitterPattern = clamp((int)texel8.x, 0, 1);
        }
    }
    else
    {
        s.enabled = overrideRT;
        s.rayLength = localRayLength;
        s.cameraFov = localCameraFov;
        s.temporalJitter = localTemporalJitter;
        s.jitterPattern = clamp(localJitterPattern, 0, 1);
    }
    return s;
}
