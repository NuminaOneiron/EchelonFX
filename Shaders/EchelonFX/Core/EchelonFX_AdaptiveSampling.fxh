/*=============================================================================

 _____     _          _             _______  __
| ____|___| |__   ___| | ___  _ __ |  ___\ \/ /
|  _| / __| '_ \ / _ \ |/ _ \| '_ \| |_   \  /
| |__| (__| | | |  __/ | (_) | | | |  _|  /  \
|_____\___|_| |_|\___|_|\___/|_| |_|_|   /_/\_\

This file is open-source and provided to the community "as is" without any express or implied warranties. It may be used and copied freely and without restriction.

===============================================================================

EchelonFX | Adaptive Sampling

Shared bounded sample-budget policy and frame-time response. These pure helpers are imported only by effects that expose adaptive sampling.

=============================================================================*/
#pragma once
#include "EchelonFX_Kernel.fxh"

// Shared adaptive-work policy used by depth-based effects. The policy uses
// ReShade's documented `frametime` source (milliseconds for the last completed
// frame), not a GPU-only timer. Frame-time adaptation is opt-in and intentionally
// bounded: the shader cannot identify whether CPU, GPU, synchronization, or an
// external limiter caused a slow frame.
float EFX_FrameTimePressure(float frameTimeMs, float targetFrameTimeMs)
{
    float targetMs = max(targetFrameTimeMs, 1.0);
    float safeFrameMs = clamp(frameTimeMs, 0.0, targetMs * 4.0);
    // Start reducing work at 90% of the frame budget and reach full pressure at
    // 135%; smoothstep avoids a hard one-frame threshold discontinuity.
    return smoothstep(targetMs * 0.90, targetMs * 1.35, safeFrameMs);
}

// policy: 0=fixed; 1=spatial/detail-adaptive; 2=frame-time guard; 3=hybrid.
// complexity is supplied from data already needed by the effect (e.g. local
// depth range), avoiding a second analysis pass or extra analysis texture.
int EFX_AdaptiveSampleCount(int requestedCount, int minimumCount, int policy,
                            float complexity, float frameTimeMs,
                            float targetFrameTimeMs, float minimumBudgetRatio)
{
    int requested = max(requestedCount, 1);
    int minimum = clamp(minimumCount, 1, requested);
    // Keep the default path cheap and behaviorally identical: the default fixed
    // policy exits before frame-time/complexity math is executed.
    if (policy == 0) return requested;
    float count = (float)requested;

    if (policy == 1 || policy == 3)
        count = lerp((float)minimum, (float)requested, saturate(complexity));

    if (policy == 2 || policy == 3)
    {
        float floorRatio = clamp(minimumBudgetRatio, 0.25, 1.0);
        float floorCount = max((float)minimum, count * floorRatio);
        float pressure = EFX_FrameTimePressure(frameTimeMs, targetFrameTimeMs);
        count = lerp(count, floorCount, pressure);
    }

    return clamp((int)floor(count + 0.5), minimum, requested);
}
