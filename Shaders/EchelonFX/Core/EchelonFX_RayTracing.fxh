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

EchelonFX | Ray Tracing

The shared ray-tracing machinery of the Lighting effects: the stochastic
jitter source, cosine-hemisphere ray generation, view-space and
surface-normal reconstruction, the shared bounded screen-space ray marches
and the single temporal-validation chain every temporal ray-tracing
implementation consumes.

===============================================================================*/


/*
 *
 * This header consolidates the ray-tracing machinery shared by the Lighting
 * effects: stochastic jitter, view-space reconstruction and the shared
 * position-differential normal reconstruction remain in this base contract.
 * AO/GI-specific surface samplers, cosine-hemisphere estimators and bounded
 * view-space marching are isolated in EchelonFX_RayTracingEstimators.fxh.
 * Bus textures and bus readers are
 * isolated in their corresponding optional resource headers.
 *
 * Shared behavior:
 *  - The per-effect "Enable Ray Tracing" toggle and its "Implementation"
 *    combo live in each effect's own "Ray Tracing" settings group; this
 *    header carries the shared MATH and the documented per-effect mappings,
 *    not the UI instances, so every effect keeps its own preset values.
 *  - The Ray Length multiplier scales the effect's own reach control:
 *    Ambient Occlusion multiplies its view-relative occlusion-radius
 *    footprint, SSGI multiplies its Radius footprint.
 *    It never changes an artistic control's meaning.
 *  - The camera model is the uniformly scaled view-space replica described
 *    at EFX_RT_ViewPos: directions and relative distances are preserved
 *    without knowing the far plane. AO and SSGI host a Ray-Tracing "Camera Field
 *    Of View" because their deterministic paths never reconstruct view space.
 *  - The march is a [loop]-bounded traversal with tex2Dlod-only fetches
 *    (the shared no-implicit-derivative policy, see EFX_SampleColor), a
 *    stride-consistent hit band, a first-sample self-intersection guard,
 *    explicit far-plane/sky escapes and screen-border breaks. Hit
 *    refinement is an interval bisection on a validated front-to-behind
 *    crossing; the caller chooses the iteration count.
 *  - Stochastic rays average per-ray results; without accumulation the
 *    per-frame variance is the honest cost of the method. A non-Off Jitter Pattern
 *    (off by default) decorrelates the pattern frame-to-frame for temporal
 *    upscaling setups; the default keeps the pattern frame-stable so
 *    single-frame noise does not shimmer.
 *
 * Temporal accumulation (the per-effect temporal ray-tracing
 * implementations): each effect's Ray Tracing group contains temporal
 * variants that add a motion-vector-validated temporal resolve on top of a
 * base stochastic estimator - AmbientOcclusion: Temporal Contact Rays and
 * Temporal Hi-Z Visibility Rays; SSGI: Temporal Diffuse Rays and Glossy
 * VNDF Rays. The resolve consumes ONLY the shared
 * framework motion-vector provider through the canonical Core/
 * EchelonFX_Motion.fxh contract - no consumer re-estimates motion - and
 * EchelonFX_RayTracingTemporal.fxh implements the one shared validation chain
 * (publication freshness, vector validity, consumer confidence threshold,
 * half-texel border rejection, frame-tag history freshness and a
 * depth-rejected bilinear resample with a weight-sum validity floor), so
 * ghosting, invalid history reuse, invalid coordinates and temporal
 * feedback are prevented once for every consumer. Each effect owns its
 * payload semantics, its history textures and its History Weight control;
 * this header owns the shared math.
 *
 * Spatial denoising: temporal ray-tracing consumers use
 * EFX_RT_SpatialFilter for lightweight depth-aware filtering. The standalone
 * EchelonFX reconstruction denoisers provide heavier a-trous and separable
 * spatial filtering options.
 */

#pragma once
#include "ReShade.fxh"
// ReShadeUI.fxh is intentionally not included here: this header declares no
// UI-annotated uniforms and EchelonFX_Common.fxh already includes it.
#include "EchelonFX_Common.fxh"
#include "EchelonFX_RayTracingDepth.fxh"
#include "EchelonFX_Noise.fxh"
#include "EchelonFX_Motion.fxh"


// ---------------------------------------------------------------------------
// Cross-effect ray-data buses (the shared Lighting infrastructure). Like the
// motion-vector publication in Core/EchelonFX_Motion.fxh, these textures are
// declared ONCE in this header (identical text in every includer, merged by
// name into one runtime texture by ReShade) with exactly ONE writer effect
// and any number of readers. Each bus carries its own freshness signal, and
// every consumer validates freshness before trusting the payload - a stale
// or absent writer degrades the consumer to its own local estimate (a safe
// degradation, never corruption; the same contract the motion-vector
// publication enforces).
//
//   EchelonFX_HiZMip0..5   writer: Ambient Occlusion (six reduction passes)
//                          readers: AO's own Hi-Z estimators only. The
//                          Reflections effect's "Hi-Z Conservative SSR"
//                          implementation is a direct-depth DDA that reads the
//                          depth buffer itself, not this pyramid (its
//                          selector name is the lineage name, not the
//                          mechanism).
//   EchelonFX_AOHistory    writer: Ambient Occlusion (store pass; every texel
//                          carries the writing frame's tag in green)
//                          readers: the freshness probe below - the tag
//                          proves the AO technique ran THIS frame, which
//                          transitively proves the Hi-Z pyramid and the bent
//                          normal bus were rebuilt this frame (both are
//                          written by earlier passes of the same technique).
//   EchelonFX_BentNormals  writer: Ambient Occlusion (estimate pass, MRT
//                          target 1). Octahedral-encoded least-occluded
//                          direction (RG16F). True bent normals under the
//                          arc-integral GTAO implementations, the geometric
//                          surface normal under AO ray tracing, the (2,2)
//                          no-data sentinel otherwise.
//   EchelonFX_SceneMips    writer: Global Illumination (scene copy pass;
//                          mip 0's alpha carries the writing frame's tag)
//                          readers: GI's own cone-tracing gather; Reflections'
//                          roughness cone tracing. Half-res RGBA16F with six
//                          auto-generated mip levels.
//   EchelonFX_ReflectionHistory
//                          writer: Reflections (store pass; alpha carries the
//                          writing frame's tag). The temporally accumulated
//                          reflection radiance - GI's cross-effect bounce
//                          reads it as additional multi-bounce evidence.
//
// The marches themselves are deliberately NOT shared: specular reflection
// rays and cosine-hemisphere diffuse rays are different ray sets, so sharing
// traversal results between them would be unsound. What is shared is the
// acceleration structure (the Hi-Z pyramid), the radiance evidence (the
// history buses) and the freshness machinery - the parts that are genuinely
// common. The 2047-frame tag-wrap edge (one stale frame when a writer is
// disabled for exactly a whole tag period) is the documented residual of the
// tag-only freshness form; the motion-vector contract carries an epoch term
// because its staleness artifact (ghosting) recurs every occurrence, while
// these buses degrade once in the misconfiguration edge and self-correct.
// ---------------------------------------------------------------------------


// Normalized linearized depth at or beyond this value is the far plane /
// sky: the march treats it as an explicit ray escape (a valid reflection
// source when the ray travels away from the camera), so mirror-like
// surfaces can reflect the visible sky while occlusion and indirect-light
// estimators treat the escape as an unoccluded miss.
static const float EFX_RT_SKY_Z = 0.999;

// Shared exponential stride growth used by AO/GI and the volumetric marcher.
static const float EFX_RT_EXP_STRIDE_GROWTH = 1.35;

// ---------------------------------------------------------------------------
static const float EFX_RT_GOLDEN_RATIO = 0.6180339887;

// Millisecond clock for the selected non-Off Jitter Pattern phase. Using
// elapsed time rather than framecount prevents the stochastic phase from
// advancing faster merely because VSync is disabled or the frame rate rises.
uniform float EFX_RT_Timer < source = "timer"; hidden = true; >;

// Return elapsed time in 60 Hz reference-frame units, wrapped to the requested
// period. All temporal noise dimensions share this clock so multi-dimensional
// rank/offset patterns stay phase-locked with the primary jitter sequence.
float EFX_RT_TemporalFramePhase(float period)
{
    const float elapsedReferenceFrames = EFX_RT_Timer * (1.0 / 16.6667);
    return elapsedReferenceFrames - period * floor(elapsedReferenceFrames / period);
}

// Map the shared wall-clock phase into the FAST UniformCircle sequence's
// 128x128x32 sample volume (524,288 entries). The sequence advances at the
// 60 Hz reference rate, not once per submitted frame, and wraps before float
// integer precision can be lost during long-running sessions.
float EFX_RT_FASTSampleIndex(float samplesPerFrame, float sampleOffset)
{
    const float samples = max(samplesPerFrame, 1.0);
    const float framePeriod = 524288.0 / samples;
    return EFX_RT_TemporalFramePhase(framePeriod) * samples + sampleOffset;
}

// ---------------------------------------------------------------------------
// Stochastic sample sources.
// ---------------------------------------------------------------------------

// The stochastic jitter source: the interleaved gradient noise above, with
// a non-Off Jitter Pattern decorrelating the phase through the golden-ratio
// increment (successive phase steps visit [0, 1) with maximal decorrelation).
// The phase advances at one step per 16.667 ms, not one step per submitted
// frame, so VSync and uncapped frame rates produce the same sequence per
// second. With Jitter Pattern Off the pattern is frame-stable - the noise is
// a fixed dither, not shimmer. The phase wraps at 256 through a
// floor-and-subtract form (ReShade FX has no fmod intrinsic). Pattern 1
// sources the per-pixel phase from
// the framework's shared blue-noise dither tile instead (the same 64x64
// high-pass-ranked tile the Debanding & Dithering system's Blue Noise mode
// point-samples): a blue-noise per-pixel phase concentrates the residual
// sampling error at high spatial frequencies, where the temporal accumulator
// averages it out fastest and the human visual system is least sensitive to
// it - so a 1-4 ray kernel converges in fewer frames than the IGN phase
// under temporal accumulation. One tile fetch per call (tex2Dlod, the shared
// no-implicit-derivative policy); the temporal golden-ratio phase applies
// identically on top of either non-Off base pattern.
float EFX_RT_JitterEx(float2 pixelPos, bool temporal, int pattern)
{
    float phaseBase = (pattern == 1)
        ? tex2Dlod(EFX_BlueNoiseSampler, float4(EFX_BlueNoiseTileUV(pixelPos), 0.0, 0.0)).r
        : EFX_RT_IGN(pixelPos);
    float result = phaseBase;
    if (temporal)
    {
        const float phase = EFX_RT_TemporalFramePhase(256.0);
        result = frac(phaseBase + EFX_RT_GOLDEN_RATIO * phase);
    }
    return result;
}

// Resolve the public lighting-family selector:
// 0 = Off (stable phase), 1 = Interleaved Gradient, 2 = Blue Noise.
// EFX_RT_JitterEx uses an internal phase source where 0 = IGN and 1 = Blue
// Noise. Off preserves the spatial base phase but suppresses temporal rotation.
float EFX_RT_JitterFromSelection(float2 pixelPos, bool temporalRequested, int selection)
{
    const int resolvedSelection = clamp(selection, 0, 2);
    const int phasePattern = (resolvedSelection == 2) ? 1 : 0;
    const bool useTemporalRotation = temporalRequested && (resolvedSelection > 0);
    return EFX_RT_JitterEx(pixelPos, useTemporalRotation, phasePattern);
}

// Per-ray 2D sample coordinate for ray rayIndex: a rank-1 (R2) lattice
// anchored at the per-pixel jitter phase. Consecutive rays decorrelate by
// the plastic-constant increments, so a 1-4 ray kernel stays stratified
// without a noise texture.
float2 EFX_RT_SampleXi(float seedPhase, int rayIndex)
{
    return frac(float2(seedPhase, frac(seedPhase * 1.6180339887))
              + (float)rayIndex * float2(0.7548776662, 0.5698402910));
}

// Stride growth of the exponential march mode (EFX_RT_MarchView strideMode
// 2): each stride is this factor longer than the previous one, so a fixed
// step budget concentrates its samples near the ray origin exactly like the
// exponential-march SSR lineage (the exponential-stride reference's RAY_INC, the glossy-blend reference's
// increment ladder). 1.35 keeps the first stride ~20x finer than a linear
// stride at a 16-step budget while still reaching the full length within
// the same step count; the stride-consistent hit band inside the march
// widens proportionally, so late (long) strides never tunnel.


// Orthonormal tangent frame around a normalized view-space normal. The
// supporting axis is the world axis least aligned with the normal, so the
// cross product never degenerates (SM3-safe arithmetic select, no dynamic
// swizzle indexing).
void EFX_RT_TangentFrame(float3 normal, out float3 tangent, out float3 bitangent)
{
    float3 axis = (abs(normal.z) < 0.999) ? float3(0.0, 0.0, 1.0) : float3(1.0, 0.0, 0.0);
    tangent = EFX_SafeNormalize(cross(axis, normal));
    bitangent = cross(normal, tangent);
}


// Cosine-weighted hemisphere direction about a normalized normal: the
// standard normal-plus-disk-point construction. Cosine weighting means
// each ray directly estimates a cosine-weighted irradiance integral - no
// extra N dot L factor is applied by callers.


// ---------------------------------------------------------------------------
// View-space reconstruction (moved from the SSR effect when the ray core
// was consolidated). The linearized depth ReShade returns is view z divided
// by the far plane, so positions built as (NDC * tan(halfFoV) * z, z) form
// a uniformly scaled replica of true view space: every direction, ray and
// relative distance is preserved without knowing the far plane. The FoV
// control approximates the game's vertical FoV; the horizontal tangent is
// aspect-corrected so reflection and occlusion geometry stays circular on
// any display shape. All sampling stays tex2Dlod-based (the shared
// no-implicit-derivative policy, see EFX_SampleColor).
// ---------------------------------------------------------------------------

// +x right, +y up, +z away from the camera; y flips because uv.y grows downward.
float3 EFX_RT_ViewPos(float2 uv, float depth, float tanV, float tanH)
{
    return float3((uv.x * 2.0 - 1.0) * tanH * depth,
                  (1.0 - uv.y * 2.0) * tanV * depth,
                  depth);
}

// Inverse mapping (the per-step re-projection). Callers must guarantee
// pos.z > 0; the guard keeps a degenerate ray point from flipping the projection.
float2 EFX_RT_ViewToUV(float3 pos, float tanV, float tanH)
{
    float invZ = rcp(max(pos.z, EFX_EPSILON));
    return float2(0.5 + 0.5 * pos.x * invZ / tanH,
                  0.5 - 0.5 * pos.y * invZ / tanV);
}

// Perspective-correct approximate normal from view-space position
// differentials. Per axis the differential with the smaller view-z
// component wins, suppressing large deltas across depth silhouettes. The
// positions use normalized-depth view space, so the cross product can be
// many orders of magnitude smaller than a unit vector: normalize against
// its own length and use an exact-zero fallback rather than EFX_SafeNormalize.
// For a camera-facing surface the result points back toward the camera (-Z).
float3 EFX_RT_NormalFromPositions(float3 posC, float3 posL, float3 posR,
                                  float3 posU, float3 posD)
{
    float3 dx = posR - posC;
    float3 dxAlt = posC - posL;
    float3 dy = posU - posC;
    float3 dyAlt = posC - posD;
    dx = (abs(dx.z) <= abs(dxAlt.z)) ? dx : dxAlt;
    dy = (abs(dy.z) <= abs(dyAlt.z)) ? dy : dyAlt;

    // EFX_SafeNormalize has a unit-scale epsilon floor that would dominate
    // these tiny normalized-depth differentials. Preserve their direction
    // with exact-length normalization and a camera-facing degenerate fallback.
    float3 n = cross(dy, dx);
    float n2 = dot(n, n);
    return (n2 > 0.0) ? n * rsqrt(n2) : float3(0.0, 0.0, -1.0);
}


// Shared quality helpers for AO and GI.
// Each is self-contained (no engine data, no compute shaders) and documented
// with its reference lineage. Used by the SSGI/AO effects through opt-in
// sliders (default 0 = bit-identical) or as unconditional numerical guards.
// ---------------------------------------------------------------------------


// Indoor/outdoor depth classifier (the shared Lighting-family adaptation).
// Returns a per-pixel factor in [0,1]: ~1.0 for enclosed/indoor receivers,
// ~0.0 for open/outdoor receivers. Consumed by the GI and AO effects to
// emphasize ray-traced estimators indoors (where screen-space rays find
// nearby geometry) and restrict them outdoors (where rays escape to sky and
// produce streak/band artifacts across vast depth ranges).
//
// The signal is built from the four cardinal axial depths every estimator
// already samples for normal reconstruction (left/right/up/down) - ZERO extra
// fetches. Two complementary evidence terms:
//   1. Depth-magnitude classification: the local average of the receiver +
//      its four cardinal neighbors estimates the local depth band, mapped
//      through a fixed 0.3-0.7 smoothstep. Indoor scenes have predominantly
//      near depth (red in the Depth Buffer view - foreground surfaces,
//      walls, nearby geometry); outdoor scenes have extended/far depth
//      (green - distant terrain, horizon, sky). Near depth -> indoor (high
//      factor), far depth -> outdoor (low factor), matching the Depth Buffer
//      view's near=red/far=green color coding directly, so the
//      Indoor/Outdoor debug view (green=indoor, blue=outdoor) aligns with
//      what the Depth Buffer view shows: a predominantly red screen
//      classifies as indoor, a predominantly green screen as outdoor.
//   2. Soft sky fraction: each cardinal neighbor's approach to the far plane
//      (smoothstep 0.85*SKY_Z -> SKY_Z, pooled into the four-tap mean and
//      ramped over [0, 0.5]). The prior binary test only flagged exact
//      far-plane hits; the soft form catches near-sky background (a distant
//      hillside, a far wall) as partial sky, so a receiver flanked by
//      background reads as semi-outdoor even without an exact sky hit - a
//      near receiver with a sky neighbor still has an open direction,
//      regardless of the local average. The final factor is the
//      depth-magnitude classifier scaled by (1 - sky fraction).
//
// centerDepth: the receiver's linearized depth (< EFX_RT_SKY_Z; sky receivers
//   are already excluded by every consumer's geoPresence gate).
// axisDepths.xyzw = (left, right, up, down) neighbor linearized depths, in
//   whatever radius the caller already sampled (1px for the RT/SSIL normal
//   reconstruction taps, the gather's axis radius for the deterministic ring).
//   The classifier is radius-tolerant: the sky test is normalized and the
//   depth test averages whatever cardinal radius the caller sampled into the
//   same 0.3-0.7 band, so either radius produces a usable signal.
// ---------------------------------------------------------------------------


// ---------------------------------------------------------------------------
// Environment openness probe (the screen-level classifier of the shared
// Lighting-family adaptation). Complements EFX_IndoorFactor's per-pixel 1px
// cardinal ring with a scene-level verdict: five FIXED screen positions (the
// four corners at a 10% inset plus the screen center) sample the frame's
// depth distribution as a whole - a receiver in a doorway, a covered porch,
// or under a canopy reads as enclosed at 1px because all four cardinal
// neighbors are nearby geometry, but the screen-level probe sees the open
// sky/horizon filling the rest of the view. Returns [0,1]: ~1.0 for
// open/outdoor, ~0.0 for enclosed, identical for every pixel of the frame.
// Consumed as `indoor * (1 - openness)` so it only ever SUPPRESSES the
// enclosed judgment (never invents enclosure where the 1px ring read open).
//
// The five depths are NEW fetches (not reused from normal reconstruction,
// which samples at 1px), so callers gate the call behind the IndoorOutdoor
// uniform (uniform-coherent: zero extra fetches when the adaptation is
// disabled). The probe is depth-only: no color fetches, no engine sky mask -
// the same depth-buffer-only contract as EFX_IndoorFactor. The `uv` and
// `centerDepth` parameters are retained for call-site compatibility and are
// not consumed (the verdict is screen-fixed by design).
//
// Two evidence terms (max-of-evidence: either signal flags openness):
//   1. Sky fraction: probe depths at or beyond the sky threshold (the same
//      EFX_RT_SKY_Z band as EFX_IndoorFactor) count toward a per-fifth sky
//      fraction - any sky in the probe lifts the verdict toward open.
//   2. Depth openness: the probe's mean depth through a smoothstep (0.35 ->
//      0.75) - a predominantly near screen (indoor) maps to closed, a
//      predominantly far screen (outdoor) to open, with the mixed mid-range
//      in between.
// ---------------------------------------------------------------------------


// AO/GI ray-tracing estimators are defined in the opt-in
// EchelonFX_RayTracingEstimators.fxh module.


