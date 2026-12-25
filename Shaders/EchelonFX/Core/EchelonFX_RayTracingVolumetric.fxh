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

EchelonFX | Ray-Tracing Volumetric Extensions

Optional volumetric march, Henyey-Greenstein phase, path-tracing, and hybrid
estimators. Only Volumetric Dust and Volumetric Fog consume this module; the
base ray-tracing core deliberately excludes these routines so AO, GI,
Reflections, and Virtual Lights do not parse unused volumetric
implementations.

===============================================================================*/


#pragma once
#include "EchelonFX_RayTracing.fxh"
#include "EchelonFX_RayTracingSpatial.fxh"

// --- Screen-space path-traced volumetric light gather ---------------------------
//
// The PT-fog methodology (the reference premium-shaders screen-space path
// tracing: fast per-pixel rays that COLLECT the in-scattered scene light and
// ABSORB it through the volumetric body, with depth-buffer occlusion handling
// so light never bleeds through geometry). ONE shared march core serves both
// volumetric consumers - the Volumetric Fog and Volumetric Dust effects'
// Path-traced layers (: the screen-space path-tracing
// logic lives here as reusable components so the estimator, its stride
// schedules and its occlusion contract can never drift apart between the two
// consumers) - and is ADDITIVE by design: it computes the LIGHT layer while
// each consumer's own density model keeps owning the fog/dust body.
//
// EFX_RT_VolumetricMarchRay marches ONE jittered ray from the receiver toward
// a screen-space anchor (a point inside the consumer's gather radius that the
// caller distributes per ray). Each step:
//   - samples the scene depth + color at the ray position,
//   - occlusion-screens the step through the shared depth-shell blocker
//     (EFX_RT_ShellBlocker): geometry at the receiver's own depth shell
//     suppresses the step's contribution (the shell is the self-occlusion
//     guard; light from geometry NEARER than the receiver legitimately
//     illuminates the fog between it and the camera, so it passes - the same
//     depth-shell contract EFX_RT_LightShaftOcclusion marches under),
//   - integrates Beer-Lambert transmittance over the step's share of the
//     caller's optical depth (exp2 form, the shared EFX_Fog-style natural-to-
//     base-2 conversion is inlined: exp(-x) == exp2(-x * log2(e))),
//   - accumulates the in-scattered light weighted by the step's transmittance
//     and the caller's per-call scatter gate (the brightness/phase gate the
//     consumer resolves from its own lighting contract).
// The stride schedule uses the shared stride-mode taxonomy (the same
// three-mode selector EFX_RT_MarchView exposes; the quadratic direction is
// deliberately RECEIVER-front-loaded here - the reduced budgets concentrate
// where most of the optical depth lives - unlike MarchView's view-front
// quadratic): strideMode
// 0 linear (uniform strides), 1 quadratic, 2 exponential
// (EFX_RT_EXP_STRIDE_GROWTH growth - fine near-origin strides with long-range
// reach in the same bounded budget). jitterPhase in [0,1) offsets each step's
// sample position inside its own stride (pass EFX_RT_JitterEx(...) - the
// shared IGN / blue-noise + temporal golden-ratio source; frame-stable when
// Temporal Jitter is off).
// The unrolled bound is the shared maximum step count; the positive if-guard
// keeps the steps above the requested budget out of the accumulation (the
// suite's no-dynamic-continue unroll policy).
struct EFX_RT_VolumetricMarch
{
    float3 light;         // collected in-scattered scene light (RGB)
    float  transmittance; // remaining transmittance through the body in [0,1]
    float  occlusion;     // shell-blocked step fraction in [0,1]
};

#define EFX_RT_VOLUMETRIC_MAX_STEPS 8

// One raw stride weight of the shared march-schedule taxonomy (0 = uniform,
// 1 = quadratic - LARGEST stride first, 2 = exponential growth). Centralized
// so both volumetric march cores share the one law; the weights are
// normalized by the callers' accumulated sum.
float EFX_RT_VolumetricStrideWeight(int strideMode, int stepCount, int wj)
{
    return (strideMode == 2)
        ? pow(EFX_RT_EXP_STRIDE_GROWTH, (float)(wj - 1))
        : ((strideMode == 1)
            ? (float)((stepCount - wj + 1) * (stepCount - wj + 1))
            : 1.0);
}

EFX_RT_VolumetricMarch EFX_RT_VolumetricMarchRay(float2 uv, float receiverDepth,
                                                 float2 anchorUV, int steps,
                                                 int strideMode, float opticalDepth,
                                                 float jitterPhase, float thickness,
                                                 float3 scatterGate, float occludedStepExtinction)
{
    EFX_RT_VolumetricMarch m;
    m.light = 0.0.xxx;
    m.transmittance = 1.0;
    m.occlusion = 0.0;
    const float occludedExtinction = saturate(occludedStepExtinction);
    const int stepCount = min(max(steps, 1), EFX_RT_VOLUMETRIC_MAX_STEPS);
    const float stepCountF = (float)stepCount;
    // The stride weights (the shared schedule taxonomy). Pre-accumulated so
    // each step's Beer-Lambert share divides the ray's total optical depth
    // proportionally to its share of the marched distance and the schedule's
    // weights sum to exactly 1.0.
    float strideW[EFX_RT_VOLUMETRIC_MAX_STEPS];
    float strideSum = 0.0;
    [unroll]
    for (int wj = 1; wj <= EFX_RT_VOLUMETRIC_MAX_STEPS; ++wj)
    {
        float w = 0.0;
        if (wj <= stepCount)
        {
            w = EFX_RT_VolumetricStrideWeight(strideMode, stepCount, wj);
        }
        strideW[wj - 1] = w;
        strideSum += w;
    }
    float blockedSum = 0.0;
    float fPrev = 0.0;
    // Shader Model 3 cannot dynamically index local temporary arrays, so D3D9
    // retains its original constant-index, fully unrolled form. Shader Model 4+
    // supports indexable temporaries: use the resolved step budget as the loop
    // bound and keep the depth/color sampling body from expanding eight times.
#if __RENDERER__ == 0x9000
    [unroll]
    for (int j = 1; j <= EFX_RT_VOLUMETRIC_MAX_STEPS; ++j)
    {
        if (j <= stepCount)
#else
    [loop]
    for (int j = 1; j <= stepCount; ++j)
#endif
    {
            const float fNext = fPrev + strideW[j - 1] / max(strideSum, EFX_EPSILON);
            // The step's sample position inside its own stride: the midpoint
            // offset by the per-pixel jitter phase (clamped into the stride so
            // the march never double-samples a step's boundary).
            const float tm = min(max(lerp(fPrev, fNext, 0.5 + (jitterPhase - 0.5) * 0.9), fPrev), fNext);
            const float2 marchUV = EFX_ClampUV(lerp(uv, anchorUV, tm));
            const float sceneZ = EFX_SampleDepth(marchUV);
            const float blocker = EFX_RT_ShellBlocker(receiverDepth, sceneZ, thickness);
            if (blocker < 1.0)
            {
                const float3 sceneColor = EFX_SampleColor(marchUV).rgb;
                // The step's Beer-Lambert transmittance over its share of the
                // optical depth (exp(-x) == exp2(-x * log2(e)) inlined).
                const float stepT = exp2(-(opticalDepth * (fNext - fPrev)) * 1.442695);
                // Single-scatter integration: the step's in-scattered light is
                // weighted by the transmittance at the step MIDPOINT (the
                // cumulative T_before times sqrt(stepT) - the EFX_VCore
                // midpoint law), not by the step's own transmittance. The
                // so each sample includes attenuation accumulated before the step and
                // across half of the current step.
                const float Tmid = m.transmittance * sqrt(stepT);
                m.transmittance *= stepT;
                m.light += sceneColor * scatterGate * (1.0 - blocker) * Tmid * (fNext - fPrev);
            }
            else if (occludedExtinction > 0.0)
            {
                // Fully depth-blocked steps still absorb the medium when this
                // optional control is enabled; no blocked scene radiance is added.
                const float blockedTau = max(opticalDepth, 0.0)
                                       * (fNext - fPrev) * occludedExtinction;
                const float blockedStepT = exp2(-blockedTau * 1.442695);
                m.transmittance *= blockedStepT;
            }
            blockedSum += blocker;
            fPrev = fNext;
#if __RENDERER__ == 0x9000
        }
#endif
    }
    m.occlusion = saturate(blockedSum * rcp(stepCountF));
    return m;
}

// --- Henyey-Greenstein phase subsystem -----------------------------------------
//
// The volumetric phase-function family the volumetric path tracing and hybrid
// estimators below share (and that any future volumetric consumer reuses):
//   - EFX_RT_HGPhase evaluates the Henyey-Greenstein phase PDF value for a
//     cosine between two directions: the standard single-parameter form
//     P(cos) = (1 - g^2) / (4pi (1 + g^2 - 2g cos)^(3/2)). Positive asymmetry
//     concentrates the scattered energy forward (away from the incoming
//     direction), negative values back-scatter, 0 is the isotropic 1/4pi.
//   - EFX_RT_HGSampleDirection importance-samples a new propagation direction
//     from the HG phase around a propagation direction: the inverse-CDF form
//     of the HG cosine distribution (the standard cold-collision sampling;
//     g -> 0 degenerates to the uniform sphere through the cos = 1 - 2xi
//     fallback, so the estimator stays valid for every asymmetry in
//     [-0.95, 0.95]). The direction is built in the shared orthonormal tangent
//     frame around the propagation direction (EFX_RT_TangentFrame), so the
//     sampled direction stays in the same space as the input.
// Both are pure arithmetic (SM3-safe; no texture fetches, no branches beyond
// the isotropic fallback and the clamp).

float EFX_RT_HGPhase(float cosTheta, float asymmetry)
{
    const float g  = clamp(asymmetry, -0.95, 0.95);
    const float g2 = g * g;
    const float denom = max(1.0 + g2 - 2.0 * g * cosTheta, 1.0e-4);
    return (1.0 - g2) / (4.0 * 3.14159265 * denom * sqrt(denom));
}

float3 EFX_RT_HGSampleDirection(float2 xi, float3 propagateDir, float asymmetry)
{
    const float g = clamp(asymmetry, -0.95, 0.95);
    float cosTheta;
    [flatten] if (abs(g) < 1.0e-3)
    {
        cosTheta = 1.0 - 2.0 * xi.x; // the isotropic fallback (uniform sphere)
    }
    else
    {
        const float g2 = g * g;
        const float denom = max(1.0 - g + 2.0 * g * xi.x, 1.0e-6);
        // The inverse CDF of the HG cosine distribution.
        cosTheta = clamp((1.0 + g2 - (1.0 - g2) / denom) / (2.0 * g), -1.0, 1.0);
    }
    const float sinTheta = sqrt(max(1.0 - cosTheta * cosTheta, 0.0));
    const float phi = 6.2831853 * xi.y;
    float3 tangent, bitangent;
    EFX_RT_TangentFrame(propagateDir, tangent, bitangent);
    return normalize(cosTheta * propagateDir
                   + sinTheta * (cos(phi) * tangent + sin(phi) * bitangent));
}

// --- Volumetric path tracing estimator ------------------------------------------
//
// The genuine volumetric path-tracing family member of the shared march core
// (objective 9.1 / 10.1.3: a reusable implementor any volumetric consumer -
// the Volumetric Fog and Volumetric Dust effects' path-traced layers - can
// select in its Ray Tracing Implementation menu). Unlike the single-scatter
// screen-space march above (which only collects depth-screened scene light
// along ONE fixed direction), the path tracer adds a bounded multiple-
// scattering ladder: at each march step a probabilistic scattering event
// (Russian-roulette continuation driven by the caller's single-scattering
// albedo) spawns a SECONDARY direction sampled from the Henyey-Greenstein
// phase around the current propagation direction, traces a short secondary
// depth-screened segment in screen space, and folds the secondary segment's
// collected light back into the primary estimate. The secondary directions
// are IMPORTANCE-SAMPLED from the Henyey-Greenstein phase (the phase response
// enters THROUGH the sampled directions - no per-step phase multiplier), and
// the ladder is unbiased through the Russian-roulette compensation (each
// bounce's contribution is divided by its event probability). The estimator
// stays deterministic at the
// default albedo (0 = the plain single-scatter march, bit-identical to
// EFX_RT_VolumetricMarchRay's uniform-stride path) and bounded: at most
// EFX_RT_VOLUMETRIC_PT_MAX_BOUNCE secondary segments per ray, each with
// EFX_RT_VOLUMETRIC_PT_BOUNCE_STEPS depth-screened samples.
//
// The screen-space projection of the secondary direction: the sampled
// direction lives in the SAME pixel space (x right, y DOWN) as the primary
// ray, so its xy components project DIRECTLY onto plain pixel-space strides -
// the secondary segment walks the same y-down space as the primary ray with
// NO view-space projection through the tangent pair - and keeps the
// depth-shell occlusion contract (EFX_RT_ShellBlocker) - light never bleeds
// through geometry.
//
// struct EFX_RT_VolumetricPT
// {
//     float3 light;         // total in-scattered radiance incl. the scattering ladder
//     float  transmittance; // remaining transmittance through the body in [0,1]
//     float  occlusion;     // shell-blocked step fraction in [0,1]
// };
//
// receiverUV / receiverDepth: the receiver pixel and its linearized depth.
// anchorUV: the ray's screen-space anchor (the caller distributes per ray).
// steps: the primary march budget (clamped to the shared maximum).
// strideMode: the shared stride schedule (0 linear / 1 quadratic / 2 exponential).
// opticalDepth: the caller's total optical depth across the ray.
// jitterPhase: the per-pixel jitter phase (EFX_RT_JitterEx).
// thickness: the depth-shell thickness of the occlusion test.
// scatterGate: the caller's per-call brightness/phase gate.
// asymmetry: the Henyey-Greenstein asymmetry of the medium.
// albedo: the single-scattering albedo in [0,1] - the scattering-event
//   probability per step (0 disables the ladder entirely: the estimator
//   collapses to the plain march, the documented deterministic fallback).
// tanV / tanH: the caller's camera tangent pair - retained for call-site
//   compatibility only (the pixel-space ladder projects directly, the body
//   no longer consumes it).
#define EFX_RT_VOLUMETRIC_PT_MAX_BOUNCE    2
#define EFX_RT_VOLUMETRIC_PT_BOUNCE_STEPS  2

struct EFX_RT_VolumetricPT
{
    float3 light;
    float  transmittance;
    float  occlusion;
};

// Note: the tanV / tanH tangent pair is retained for call-site compatibility
// only - the pixel-space scattering ladder projects directly in UV space, so
// the body no longer consumes it.
EFX_RT_VolumetricPT EFX_RT_VolumetricPathTraceRay(float2 receiverUV, float receiverDepth,
                                                  float2 anchorUV, int steps,
                                                  int strideMode, float opticalDepth,
                                                  float jitterPhase, float thickness,
                                                  float3 scatterGate, float asymmetry,
                                                  float albedo, float tanV, float tanH, float occludedStepExtinction)
{
    EFX_RT_VolumetricPT m;
    m.light = 0.0.xxx;
    m.transmittance = 1.0;
    m.occlusion = 0.0;
    const float occludedExtinction = saturate(occludedStepExtinction);
    // The scatter gate already carries the medium's radiance response; the
    // ladder is active only when the medium actually scatters (albedo > 0).
    const bool ladderActive = albedo > 1.0e-4 && opticalDepth > 0.0;
    const int stepCount = min(max(steps, 1), EFX_RT_VOLUMETRIC_MAX_STEPS);
    const float stepCountF = (float)stepCount;
    float strideW[EFX_RT_VOLUMETRIC_MAX_STEPS];
    float strideSum = 0.0;
    [unroll]
    for (int wj = 1; wj <= EFX_RT_VOLUMETRIC_MAX_STEPS; ++wj)
    {
        float w = 0.0;
        if (wj <= stepCount)
        {
            w = EFX_RT_VolumetricStrideWeight(strideMode, stepCount, wj);
        }
        strideW[wj - 1] = w;
        strideSum += w;
    }
    float blockedSum = 0.0;
    float fPrev = 0.0;
    // The scattering-ladder state: the current propagation direction lives in
    // PIXEL space (x right, y DOWN - the same convention as the UV offsets it
    // is built from, with a small fake z keeping the primary ray's screen-
    // space dominance), the number of events already consumed and the jitter
    // phase stream (each bounce decorrelates by the golden ratio so the
    // secondary samples never reuse the primary's sample positions).
    float3 propagateDir = normalize(float3((anchorUV.x - receiverUV.x) / max(ReShade::PixelSize.x, EFX_EPSILON),
                                           (anchorUV.y - receiverUV.y) / max(ReShade::PixelSize.y, EFX_EPSILON),
                                           0.05));
    int bouncesLeft = ladderActive ? EFX_RT_VOLUMETRIC_PT_MAX_BOUNCE : 0;
    float phaseStream = jitterPhase;
    // Shader Model 3 cannot dynamically index local temporary arrays, so D3D9
    // retains its original constant-index, fully unrolled form. Shader Model 4+
    // supports indexable temporaries: use the resolved step budget as the loop
    // bound and keep the depth/color sampling body from expanding eight times.
#if __RENDERER__ == 0x9000
    [unroll]
    for (int j = 1; j <= EFX_RT_VOLUMETRIC_MAX_STEPS; ++j)
    {
        if (j <= stepCount)
#else
    [loop]
    for (int j = 1; j <= stepCount; ++j)
#endif
    {
            const float fNext = fPrev + strideW[j - 1] / max(strideSum, EFX_EPSILON);
            const float tm = min(max(lerp(fPrev, fNext, 0.5 + (jitterPhase - 0.5) * 0.9), fPrev), fNext);
            const float2 marchUV = EFX_ClampUV(lerp(receiverUV, anchorUV, tm));
            const float sceneZ = EFX_SampleDepth(marchUV);
            const float blocker = EFX_RT_ShellBlocker(receiverDepth, sceneZ, thickness);
            if (blocker < 1.0)
            {
                const float3 sceneColor = EFX_SampleColor(marchUV).rgb;
                const float stepT = exp2(-(opticalDepth * (fNext - fPrev)) * 1.442695);
                // Midpoint transmittance (the single-scatter march core's law):
                // the primary collect is weighted by T_before * sqrt(stepT).
                const float Tmid = m.transmittance * sqrt(stepT);
                m.transmittance *= stepT;
                // The primary collect carries the plain march weighting (the
                // identical form the single-scatter march core uses): with the
                // secondary directions importance-sampled from the
                // Henyey-Greenstein phase, the phase response enters THROUGH
                // the sampled bounce directions - no per-step phase multiplier
                // is needed (a pixel-space dot product is not a physical
                // scattering angle; the sampled bounce directions carry the phase response.
                m.light += sceneColor * scatterGate * (1.0 - blocker) * Tmid * (fNext - fPrev);
                // The probabilistic scattering event (Russian roulette on the
                // single-scattering albedo scaled by the step's share of the
                // optical depth - dense steps scatter more): at most the
                // bounded bounce budget of secondary segments per ray. The
                // unbiased continuation divides the contribution by the event
                // probability, which keeps the secondary-scattering estimate unbiased.
                // [branch], not [flatten]: both nested bodies carry texture
                // fetches (the event's direction march); predication executed
                // them for every step even at the default albedo 0 (bouncesLeft
                // uniformly 0) - up to 32 dead fetches per ray per pixel.
                [branch] if (bouncesLeft > 0 && m.transmittance > 0.05)
                {
                    phaseStream += 0.6180339887;
                    const float2 xiEvent = EFX_RT_SampleXi(phaseStream * 91.7, j);
                    const float stepTau = opticalDepth * (fNext - fPrev) * saturate(albedo);
                    const float eventP = saturate(1.0 - exp2(-stepTau * 1.442695));
                    [branch] if (xiEvent.x < eventP)
                    {
                        // The direction sample runs on its own decorrelated
                        // stream, decorrelating the sampled direction from the event test.
                        phaseStream += 0.6180339887;
                        const float2 xiDir = EFX_RT_SampleXi(phaseStream * 57.31, j + 17);
                        const float3 bounceDir = EFX_RT_HGSampleDirection(xiDir, propagateDir, asymmetry);
                        // The secondary direction lives in the same pixel
                        // space (y down) as the primary propagation, so its xy
                        // components project DIRECTLY onto a screen-space step
                        // so the secondary segment follows the primary ray's screen-space axes.
                        const float2 bounceStepUV = bounceDir.xy * ReShade::PixelSize * 16.0;
                        const float bounceW = m.transmittance * saturate(albedo) / max(eventP, 1.0e-3)
                                            / (float)EFX_RT_VOLUMETRIC_PT_BOUNCE_STEPS;
                        float2 bounceUV = marchUV;
                        [unroll]
                        for (int b = 1; b <= EFX_RT_VOLUMETRIC_PT_BOUNCE_STEPS; ++b)
                        {
                            bounceUV = EFX_ClampUV(bounceUV + bounceStepUV);
                            const float bounceZ = EFX_SampleDepth(bounceUV);
                            const float bounceBlocker = EFX_RT_ShellBlocker(receiverDepth, bounceZ, thickness);
                            if (bounceBlocker < 1.0)
                            {
                                const float3 bounceColor = EFX_SampleColor(bounceUV).rgb;
                                m.light += bounceColor * scatterGate * (1.0 - bounceBlocker)
                                         * bounceW * (fNext - fPrev);
                            }
                        }
                        --bouncesLeft;
                        propagateDir = bounceDir;
                    }
                }
            }
            else if (occludedExtinction > 0.0)
            {
                // Preserve Beer-Lambert absorption across fully blocked
                // intervals so later secondary-scattering events see the
                // remaining medium transmittance, without adding blocked light.
                const float blockedTau = max(opticalDepth, 0.0)
                                       * (fNext - fPrev) * occludedExtinction;
                const float blockedStepT = exp2(-blockedTau * 1.442695);
                m.transmittance *= blockedStepT;
            }
            blockedSum += blocker;
            fPrev = fNext;
#if __RENDERER__ == 0x9000
        }
#endif
    }
    m.occlusion = saturate(blockedSum * rcp(stepCountF));
    return m;
}

// --- Hybrid screen-space + volumetric estimator ---------------------------------
//
// The hybrid family member of the shared march core (objective 9.1 / 10.1.3):
// it merges the screen-space depth-screened light collection (the march
// above) with an ANALYTIC volumetric integration of the medium's own
// single-scatter in-scatter along the primary view ray - the closed-form
// homogeneous-medium integral S = phase(cos_view) x sigma_s x (1 - T_total)
// x ambientGate, where cos_view is the angle between the view ray and the
// direction toward the ray's anchor (the dominant light direction the caller
// implies by placing the gather disk there) and ambientGate is the bounded
// scene-average the caller passes. The hybrid weight (in [0,1]) scales the
// analytic term on top of the pure screen-space estimate: 0 keeps the march
// result alone (bit-identical to the reference estimator at weight 0) and 1
// adds the full analytic contribution on top of the march result
// (lerp(light, light + analytic, w)) - so consumers tune how much of the glow
// comes from true screen-space evidence versus the
// stable analytic term. The analytic term needs NO extra fetches: it reuses
// the march's own transmittance/occlusion, so the hybrid costs one phase
// evaluation over the plain march.
//
// The struct matches EFX_RT_VolumetricMarch so consumers can share their
// downstream plumbing (light / transmittance / occlusion) across every
// implementation.

EFX_RT_VolumetricMarch EFX_RT_HybridVolumetricRay(float2 uv, float receiverDepth,
                                                  float2 anchorUV, int steps,
                                                  int strideMode, float opticalDepth,
                                                  float jitterPhase, float thickness,
                                                  float3 scatterGate, float asymmetry,
                                                  float3 ambientGate, float hybridWeight,
                                                  float tanV, float tanH, float occludedStepExtinction)
{
    // The screen-space half: the shared march (uniform-stride reference for
    // the hybrid - the analytic term already front-loads the near field, so
    // the march keeps the unbiased coverage).
    EFX_RT_VolumetricMarch march = EFX_RT_VolumetricMarchRay(uv, receiverDepth, anchorUV,
                                                             steps, strideMode, opticalDepth,
                                                             jitterPhase, thickness, scatterGate, occludedStepExtinction);
    // The analytic half: the closed-form single-scatter integral along the
    // view ray toward the anchor direction. The view-direction cosine folds
    // the HG phase of the medium into the collected radiance; the march's own
    // transmittance and occlusion keep the analytic term consistent with the
    // screen-space evidence (blocked rays dim the analytic term by the same
    // evidence the march collected).
    const float2 toAnchor = anchorUV - uv;
    const float2 anchorView = float2(toAnchor.x / max(ReShade::PixelSize.x, EFX_EPSILON) * tanH,
                                     -toAnchor.y / max(ReShade::PixelSize.y, EFX_EPSILON) * tanV);
    // The light propagates from the anchor toward the receiver and the view
    // direction looks back toward the camera (0,0,-1): the cosine between the
    // two is +z of the normalized anchor direction (1 / len) - forward
    // scattering when the anchor sits deep behind the receiver.
    const float invLen = rcp(max(length(float3(anchorView, 1.0)), EFX_EPSILON));
    const float cosView = invLen;
    const float phase = EFX_RT_HGPhase(cosView, asymmetry) * 4.0 * 3.14159265;
    const float occlusionKeep = 1.0 - march.occlusion * 0.5;
    const float3 analytic = ambientGate * scatterGate * phase
                          * (1.0 - march.transmittance) * occlusionKeep;
    march.light = lerp(march.light, march.light + analytic, saturate(hybridWeight));
    return march;
}
