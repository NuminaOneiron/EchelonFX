/*=============================================================================

 _____     _          _             _______  __
| ____|___| |__   ___| | ___  _ __ |  ___\ \/ /
| _| / __| '_ \ / _ \ |/ _ \| '_ \| |_   \  /
| |__| (__| | | |  __/ | (_) | | | |  _|  /  \
|_____\___|_| |_|\___|_|\___|_| |_|_|   /_/_\

This file is open-source and provided to the community "as is" without any express or implied warranties. It may be used and copied freely and without restriction.

===============================================================================

EchelonFX | Adaptive Sampling State

Framework/local state resolution consumed only by Volumetric Dust and Fog.
The bounded sample-budget policy remains in EchelonFX_AdaptiveSampling.fxh.

============================================================================*/

#pragma once
#include "ReShade.fxh"

// Framework/local adaptive-sampling state. Only Fog and Dust consume this
// resolver; the other adaptive-sampling users need only the bounded policy.
struct EFX_AdaptiveSamplingState
{
    bool enabled;
    int policy;
    float targetFrameTimeMs;
    float minimumBudgetRatio;
    bool skipLowDepthWeightColor;
    float skipLowDepthWeightThreshold;
};

EFX_AdaptiveSamplingState EFX_Kernel_AdaptiveSamplingState(bool overrideAdaptive,
    int localPolicy, float localTargetFrameTimeMs, float localMinimumBudgetRatio,
    float localSkipLowDepthWeightThreshold, bool frameworkActive,
    float4 texel6, float4 texel9)
{
    EFX_AdaptiveSamplingState state;
    state.policy = overrideAdaptive
                 ? clamp(localPolicy, 0, 3)
                 : (frameworkActive && texel6.y > 0.5 ? clamp((int)texel6.z, 0, 3) : 0);
    state.enabled = state.policy != 0;
    state.targetFrameTimeMs = overrideAdaptive || !frameworkActive
                            ? max(localTargetFrameTimeMs, 1.0)
                            : max(texel6.w, 1.0);
    state.minimumBudgetRatio = overrideAdaptive || !frameworkActive
                             ? clamp(localMinimumBudgetRatio, 0.25, 1.0)
                             : clamp(texel9.y, 0.25, 1.0);
    state.skipLowDepthWeightThreshold = overrideAdaptive || !frameworkActive
                                      ? clamp(localSkipLowDepthWeightThreshold, 0.0, 0.25)
                                      : clamp(texel9.z, 0.0, 0.25);
    state.skipLowDepthWeightColor = state.skipLowDepthWeightThreshold > 0.0;
    return state;
}
