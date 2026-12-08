#pragma once
// Focused screen-space optical helpers used by Adaptive Lens and re-exported
// through the Ray Tracing umbrella for existing ray-tracing consumers.
// This module deliberately excludes view-space marches, stochastic
// ray-generation systems, lighting buses, temporal-history textures,
// and volumetric cores.

#include "EchelonFX_Common.fxh"

// Interleaved gradient noise (Jimenez 2014): a stable per-pixel value in
// [0, 1), with no temporal term. Every consumer that needs a frame-stable
// per-pixel hash (the temporal jitter below, the AO shadow march's penumbra
// dither, the deterministic disc distributions) shares this one body, so
// the constants exist exactly once.
float EFX_RT_IGN(float2 pixelPos)
{
    return frac(52.9829189 * frac(dot(pixelPos, float2(0.06711056, 0.00583715))));
}

// --- Depth-shell blocker contract ---------------------------------------------
//
// The shared blocker test of the two screen-space occlusion cores (the
// screen-space shadow march and the radial light-shaft gather). A blocker is
// geometry CLOSER to the camera than the tested depth (smaller
// ReShade-normalized linearized depth) that intrudes into the thickness
// shell in front of it; depth beyond the shell is background the tested ray
// span does not reach, not a blocker. Returns the penetration ratio in
// (0, 1]: 0 = no blocker, 1 = the blocker reaches the shell's inner boundary.
// The ratio is what the soft terms map into partial transmittance - shallow
// grazers occlude weakly, deep blockers saturate the step's occlusion.
// contract-required: Tier 1 pinned Core API - the Tier 2 shadowing effects
// consume this; removal would silently break the planned opt-in wiring.
float EFX_RT_ShellBlocker(float testedDepth, float sampledDepth, float thickness)
{
    float toward = testedDepth - sampledDepth;
    if (toward <= EFX_EPSILON || thickness <= EFX_EPSILON || toward >= thickness)
        return 0.0;
    return saturate(toward / max(thickness, EFX_EPSILON));
}

// --- Radial light-shaft occlusion gather ---------------------------------------------
//
// The screen-space radial occlusion gather (the standard screen-space
// god-ray core the Tier 2/3 light-shaft work consumes): a screen-space march
// from the pixel toward a normalized screen-space light position,
// accumulating the depth-screened blocker evidence with a distance falloff
// (densityFalloff in exponential units - 0 gives uniform weight, larger
// values front-load the accumulation toward the receiver where parallax is
// least wrong). The radial form has no per-step ray depth (no view-space
// direction is involved), so blockers resolve through the shared depth-shell
// contract around the receiver's depth (EFX_RT_ShellBlocker) - the honest
// screen-space approximation, and the reason the foundation composes with
// the shell test instead of the view-space shadow march above. jitterPhase
// in [0,1) offsets the stride sampling (pass the wrapped frame phase for
// temporal jitter, 0 for the stable form); samples clamp to the frame so a
// light position outside the frame degrades to edge sampling instead of
// wrapping. Returns the weighted blocked fraction in [0,1].
// contract-required: Tier 1 pinned Core API - the Tier 2/3 light-shaft work
// consumes this; removal would silently break the planned opt-in wiring.
float EFX_RT_LightShaftOcclusion(float2 uv, float receiverDepth, float2 lightUV,
                                 int steps, float thickness, float densityFalloff,
                                 float jitterPhase)
{
    if (steps <= 0)
        return 0.0;
    float stepCount = (float)steps;
    float weightSum = 0.0;
    float blockedSum = 0.0;
    [loop] for (int i = 1; i <= steps; ++i)
    {
        float t = ((float)i - jitterPhase) / stepCount;
        t = min(max(t, 1.0 / stepCount), 1.0);
        float2 sampleUV = EFX_ClampUV(lerp(uv, lightUV, t));
        float sceneZ = EFX_SampleDepth(sampleUV);
        float blocker = EFX_RT_ShellBlocker(receiverDepth, sceneZ, thickness);
        float weight = exp2(-max(densityFalloff, 0.0) * t);
        weightSum += weight;
        blockedSum += weight * blocker;
    }
    return saturate(blockedSum / max(weightSum, EFX_EPSILON));
}
