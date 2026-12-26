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

EchelonFX | Adaptive Sampling

Shared bounded sample-budget policy and framework/local adaptive-state
resolver. This header is imported by the six adaptive-sampling consumers.

===============================================================================*/
#pragma once
#include "ReShade.fxh"

 
// Framework-owned half-resolution importance field shared by every adaptive
// consumer, avoiding repeated per-effect scene classification.
texture2D EFX_PerceptualBudgetMap < pooled = false; >
{
    Width = (BUFFER_WIDTH + 1) / 2;
    Height = (BUFFER_HEIGHT + 1) / 2;
    // Use a widely supported render-target format for the Framework pass;
    // adaptive consumers read only R, so the remaining channels are unused.
    Format = RGBA16F;
};
sampler2D EFX_PerceptualBudgetMapSampler
{
    Texture = EFX_PerceptualBudgetMap;
    AddressU = CLAMP;
    AddressV = CLAMP;
    MagFilter = LINEAR;
    MinFilter = LINEAR;
};

// Explicit LOD avoids implicit-derivative requirements in divergent estimator paths.
float EFX_PerceptualBudgetSample(float2 uv)
{
    return saturate(tex2Dlod(EFX_PerceptualBudgetMapSampler,
        float4(saturate(uv), 0.0, 0.0)).r);
}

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
    // The fixed policy retains the exact requested budget without running the
    // adaptive complexity or frame-time calculations.
    int resolvedCount = requested;
    if (policy != 0)
    {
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

        resolvedCount = clamp((int)floor(count + 0.5), minimum, requested);
    }
    return resolvedCount;
}

// Bias the existing per-effect spatial-complexity signal with shared
// salience. The midpoint is neutral; calm regions can shed samples while salient
// structure retains or receives samples. Strength zero is an exact passthrough.
float EFX_PerceptualBudgetComplexity(float complexity, float salience, float strength)
{
    // Preserve the exact passthrough value at zero strength. Keeping one
    // return path also makes the initialized result explicit to FXC wrappers.
    float result = complexity;
    if (strength > 0.0)
    {
        const float offset = (saturate(salience) - 0.5) * 0.75 * saturate(strength);
        result = saturate(saturate(complexity) + offset);
    }
    return result;
}

// Framework/local adaptive-sampling state shared by all six consumers:
// Global Illumination, Ambient Occlusion, Reflections, Virtual Lights,
// Volumetric Fog and Volumetric Dust. The bounded policy helper above is
// used by their estimator paths to scale sample or march budgets.
struct EFX_AdaptiveSamplingState
{
    bool enabled;
    int policy;
    float targetFrameTimeMs;
    float minimumBudgetRatio;
    float perceptualBudgetStrength;
    bool skipLowDepthWeightColor;
    float skipLowDepthWeightThreshold;
};

EFX_AdaptiveSamplingState EFX_Kernel_AdaptiveSamplingState(bool overrideAdaptive,
    int localPolicy, float localTargetFrameTimeMs, float localMinimumBudgetRatio,
    float localSkipLowDepthWeightThreshold, bool frameworkActive,
    float4 texel6, float4 texel9, float4 texel15)
{
    EFX_AdaptiveSamplingState state;
    state.policy = overrideAdaptive
                 ? clamp(localPolicy, 0, 3)
                 : (frameworkActive && texel6.y > 0.5 ? clamp((int)texel6.z, 0, 3) : 0);
    state.enabled = state.policy != 0;
    // The feature is inherited only by spatial/hybrid policies. Local
    // overrides, Fixed Quality and Frame-Time Guard preserve legacy behavior.
    state.perceptualBudgetStrength =
        (!overrideAdaptive && frameworkActive
         && (state.policy == 1 || state.policy == 3))
        ? clamp(texel15.x, 0.0, 1.0) : 0.0;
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
