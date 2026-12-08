/*=============================================================================

 _____     _          _             _______  __
| ____|___| |__   ___| | ___  _ __ |  ___\ \/ /
|  _| / __| '_ \ / _ \ |/ _ \| '_ \| |_   \  /
| |__| (__| | | |  __/ | (_) | | | |  _|  /  \
|_____\___|_| |_|\___|_|\___/|_| |_|_|   /_/\_\

This file is open-source and provided to the community "as is" without any express or implied warranties. It may be used and copied freely and without restriction.

===============================================================================

EchelonFX | Ray Tracing

The shared ray-tracing machinery of the Lighting effects: the stochastic
jitter source, cosine-hemisphere ray generation, view-space and
surface-normal reconstruction, the shared bounded screen-space ray marches
and the single temporal-validation chain every temporal ray-tracing
implementation consumes.

=============================================================================*/
/*
 *
 * This header consolidates the ray-tracing machinery shared by the Lighting
 * effects - the stochastic jitter source, the cosine-hemisphere ray
 * generation, the view-space reconstruction and surface-normal
 * reconstruction, and the shared bounded screen-space ray marches. The AO
 * and GI ray-traced estimators re-use EFX_RT_MarchView (the same march core,
 * hit-band policy and escape rules, so "ray tracing" behaves identically
 * everywhere it is enabled); two documented exceptions keep their own
 * traversal: the Ambient Occlusion effect's Hi-Z estimators march their own
 * min-depth pyramid (the pyramid traversal IS the estimator), and the
 * Reflections effect ports each of its six implementations' reference march
 * verbatim (stride schedule, refinement and jitter are per-reference
 * contracts).
 *
 * Contract (enforced by the source-contract validator):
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
 *    per-frame variance is the honest cost of the method. Temporal Jitter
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
 * EFX_RT_TemporalHistory below implements the one shared validation chain
 * (publication freshness, vector validity, consumer confidence threshold,
 * half-texel border rejection, frame-tag history freshness and a
 * depth-rejected bilinear resample with a weight-sum validity floor), so
 * ghosting, invalid history reuse, invalid coordinates and temporal
 * feedback are prevented once for every consumer. Each effect owns its
 * payload semantics, its history textures and its History Weight control;
 * this header owns the shared math.
 *
 * Spatial denoise: the two roadmap helpers (EFX_RT_SpatialDenoise,
 * EFX_RT_ATrousFilter) were REMOVED after the full-suite audit confirmed zero
 * call sites across the suite - dead shared code the dead-export audit kept
 * flagging. The shipping temporal implementations now carry a lightweight
 * depth-aware spatial stage (EFX_RT_SpatialFilter, below) applied to the
 * temporally-resolved payload in the composite stage; for heavier a-trous or
 * separable spatial denoising, the standalone EchelonFX_AtrousDenoiser and
 * EchelonFX_SpatialDenoiser effects provide both filter forms as real,
 * dispatched implementations.
 */

#pragma once
#include "ReShade.fxh"
// ReShadeUI.fxh is intentionally not included here: this header declares no
// UI-annotated uniforms and EchelonFX_Common.fxh already includes it.
#include "EchelonFX_Common.fxh"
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

// Cross-effect ray-data bus resources. Effects that consume only the
// math helpers (the view-space reconstruction, the march cores, the
// spatial anchor family, the temporal clamp) define EFX_RT_NO_RAYDATA
// BEFORE including this header: the bus textures and samplers below are
// then not declared for that effect at all, so loading it into a preset
// without a bus participant (Ambient Occlusion, Global Illumination or
// Reflections) allocates no ray-data storage. The declarations inside the
// guard are identical for every effect that keeps them, so the ReShade
// runtime's same-name texture merge still shares one storage across the
// whole bus family.
#ifndef EFX_RT_NO_RAYDATA

// Hi-Z min-depth pyramid: six R16F levels at halving resolutions, each
// storing the minimum linearized depth over its 2^k block. Built by the
// Ambient Occlusion technique's six reduction passes (the separate-texture
// form follows the reference: ReShade's GenerateMipMaps uses box-average,
// not the min-reduction the conservative-leap traversal needs).
texture2D EchelonFX_HiZMip0 < pooled = false; > { Width = BUFFER_WIDTH;      Height = BUFFER_HEIGHT;      Format = R16F; };
texture2D EchelonFX_HiZMip1 < pooled = false; > { Width = BUFFER_WIDTH / 2;  Height = BUFFER_HEIGHT / 2;  Format = R16F; };
texture2D EchelonFX_HiZMip2 < pooled = false; > { Width = BUFFER_WIDTH / 4;  Height = BUFFER_HEIGHT / 4;  Format = R16F; };
texture2D EchelonFX_HiZMip3 < pooled = false; > { Width = BUFFER_WIDTH / 8;  Height = BUFFER_HEIGHT / 8;  Format = R16F; };
texture2D EchelonFX_HiZMip4 < pooled = false; > { Width = BUFFER_WIDTH / 16; Height = BUFFER_HEIGHT / 16; Format = R16F; };
texture2D EchelonFX_HiZMip5 < pooled = false; > { Width = BUFFER_WIDTH / 32; Height = BUFFER_HEIGHT / 32; Format = R16F; };
sampler2D EFX_RT_HiZMip0Point { Texture = EchelonFX_HiZMip0; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; };
sampler2D EFX_RT_HiZMip1Point { Texture = EchelonFX_HiZMip1; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; };
sampler2D EFX_RT_HiZMip2Point { Texture = EchelonFX_HiZMip2; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; };
sampler2D EFX_RT_HiZMip3Point { Texture = EchelonFX_HiZMip3; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; };
sampler2D EFX_RT_HiZMip4Point { Texture = EchelonFX_HiZMip4; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; };
sampler2D EFX_RT_HiZMip5Point { Texture = EchelonFX_HiZMip5; AddressU = CLAMP; AddressV = CLAMP; MagFilter = POINT; MinFilter = POINT; };

// Ambient Occlusion temporal history (RG16F: R = accumulated occlusion,
// G = exact frame tag of the writing frame). Shared so its frame tag can
// serve as the AO-technique-ran-this-frame freshness probe for the buses
// above; the occlusion payload itself stays private to the AO effect's
// temporal resolve.
texture2D EchelonFX_AOHistory < pooled = false; >
{
    Width = BUFFER_WIDTH;
    Height = BUFFER_HEIGHT;
    Format = RG16F; // R: accumulated occlusion, G: exact frame tag of the writing frame
};
sampler2D EFX_RT_AOHistoryPoint
{
    Texture = EchelonFX_AOHistory;
    AddressU = CLAMP; AddressV = CLAMP;
    MagFilter = POINT; MinFilter = POINT;
};

// Bent-normal bus (RG16F octahedral encoding; see EFX_RT_OctEncode below).
texture2D EchelonFX_BentNormals < pooled = false; >
{
    Width = BUFFER_WIDTH;
    Height = BUFFER_HEIGHT;
    Format = RG16F; // RG: octahedral-encoded least-occluded direction; (2,2) = no data this frame
};
sampler2D EFX_RT_BentNormalsPoint
{
    Texture = EchelonFX_BentNormals;
    AddressU = CLAMP; AddressV = CLAMP;
    MagFilter = POINT; MinFilter = POINT;
};

// Scene mip pyramid (half-res RGBA16F, six auto-generated levels). RGB =
// scene color at the writing point in the effect chain; A of mip 0 = the
// writing frame's tag (the auto-generation averages alpha into the coarser
// levels, which no consumer reads - freshness reads mip 0 explicitly).
texture2D EchelonFX_SceneMips < pooled = false; >
{
    Width = BUFFER_WIDTH / 2;
    Height = BUFFER_HEIGHT / 2;
    Format = RGBA16F;
    MipLevels = 6;
};
sampler2D EFX_RT_SceneMipsLinear
{
    Texture = EchelonFX_SceneMips;
    AddressU = CLAMP; AddressV = CLAMP;
    MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = LINEAR;
};
sampler2D EFX_RT_SceneMipsTagPoint
{
    Texture = EchelonFX_SceneMips;
    AddressU = CLAMP; AddressV = CLAMP;
    MagFilter = POINT; MinFilter = POINT;
};

// Reflection radiance history (RGBA16F: RGB = accumulated reflection
// radiance, A = exact frame tag of the writing frame). Shared so GI's
// cross-effect multi-bounce can read the temporally accumulated reflections
// at its hit pixels as additional bounce evidence.
texture2D EchelonFX_ReflectionHistory < pooled = false; >
{
    Width = BUFFER_WIDTH;
    Height = BUFFER_HEIGHT;
    Format = RGBA16F; // RGB: accumulated reflection radiance, A: exact frame tag of the writing frame
};
sampler2D EFX_RT_ReflectionHistoryPoint
{
    Texture = EchelonFX_ReflectionHistory;
    AddressU = CLAMP; AddressV = CLAMP;
    MagFilter = POINT; MinFilter = POINT;
};

#endif // EFX_RT_NO_RAYDATA

// Normalized linearized depth at or beyond this value is the far plane /
// sky: the march treats it as an explicit ray escape (a valid reflection
// source when the ray travels away from the camera), so mirror-like
// surfaces can reflect the visible sky while occlusion and indirect-light
// estimators treat the escape as an unoccluded miss.
static const float EFX_RT_SKY_Z = 0.999;

// ---------------------------------------------------------------------------
// Octahedral normal encoding (the bent-normal / hit-normal bus layout).
// A unit vector maps to [-1,1]^2 with the classic hemisphere fold; the
// decode inverts it. Two bytes-per-component RG16F keeps full-res bus
// textures at half the RGBA16F footprint, and the (2,2) corner sits outside
// the encode's [-1,1] range so it serves as the unambiguous no-data
// sentinel (no unit vector can produce it). All-float arithmetic, SM3-safe.
// ---------------------------------------------------------------------------
float2 EFX_RT_OctEncode(float3 n)
{
    // L1-length floor: a null input would divide by zero and poison the bus
    // texture with NaN. In-contract callers feed unit vectors (L1 >= 1), so
    // the floor never engages for them - a null vector encodes to (0,0),
    // which OctDecode maps to the +Z axis instead of a NaN.
    n /= max(abs(n.x) + abs(n.y) + abs(n.z), EFX_EPSILON);
    return (n.z < 0.0)
        ? float2((1.0 - abs(n.y)) * (n.x >= 0.0 ? 1.0 : -1.0),
                 (1.0 - abs(n.x)) * (n.y >= 0.0 ? 1.0 : -1.0))
        : n.xy;
}
float3 EFX_RT_OctDecode(float2 o)
{
    float3 n = float3(o, 1.0 - abs(o.x) - abs(o.y));
    if (n.z < 0.0)
        n.xy = float2((1.0 - abs(n.y)) * (n.x >= 0.0 ? 1.0 : -1.0),
                      (1.0 - abs(n.x)) * (n.y >= 0.0 ? 1.0 : -1.0));
    return EFX_SafeNormalize(n);
}

// ---------------------------------------------------------------------------
// Bus freshness probes. Each reads the writer's frame tag from a texel the
// writer updates every frame and compares it against the current frame's
// tag. Acceptance policy per writer (documented so the three probes can
// never drift apart silently):
//  - EFX_RT_AOBusFresh accepts both the positive tag and the poisoned
//    -(tag + 1) form - both prove the store pass ran THIS frame (poisoned
//    texels are the documented out-of-region/diagnostic marker, not
//    absence; the AO store pass writes the payload either way).
//  - EFX_RT_ReflectionBusFresh accepts the same two forms: the reflection
//    store likewise publishes a (possibly poisoned-tagged) payload every
//    frame it runs.
//  - EFX_RT_SceneMipsFresh accepts ONLY the positive tag: the GI scene
//    copy pass never poisons texels, so the negative form would accept a
//    scene pyramid that was not rebuilt this frame.
// Consumers call these before reading the bus payload; a stale bus
// degrades to the consumer's own local estimate. The probes, the bent-normal
// sample and the Hi-Z fetch below are BUS CONSUMERS, so they live inside the
// same EFX_RT_NO_RAYDATA guard as the resources they read: a math-only
// includer never calls them, and leaving them outside the guard would
// reference samplers it does not declare (undeclared identifiers).
// ---------------------------------------------------------------------------
#ifndef EFX_RT_NO_RAYDATA
bool EFX_RT_AOBusFresh(float frameCount)
{
    if (frameCount <= 0.0) return false;
    float tag = tex2Dlod(EFX_RT_AOHistoryPoint, float4(0.5, 0.5, 0.0, 0.0)).g;
    float expect = EFX_FrameTag((int)frameCount);
    return abs(tag - expect) < 0.25 || abs(tag + (expect + 1.0)) < 0.25;
}
bool EFX_RT_SceneMipsFresh(float frameCount)
{
    if (frameCount <= 0.0) return false;
    // Positive tag only (see the section comment above): the GI scene copy
    // never publishes the poisoned form, so accepting it here would validate
    // a pyramid left behind by an earlier frame.
    float tag = tex2Dlod(EFX_RT_SceneMipsTagPoint, float4(0.5, 0.5, 0.0, 0.0)).a;
    return abs(tag - EFX_FrameTag((int)frameCount)) < 0.25;
}
bool EFX_RT_ReflectionBusFresh(float frameCount)
{
    if (frameCount <= 0.0) return false;
    // Dual acceptance like EFX_RT_AOBusFresh: the reflection store pass
    // publishes its (payload-or-poisoned) texels every frame it runs, so
    // both tag forms prove the store ran THIS frame. The payload semantics
    // of a poisoned texel are the reader's contract (the GI cross-effect
    // bounce treats a poisoned payload as absent data).
    float tag = tex2Dlod(EFX_RT_ReflectionHistoryPoint, float4(0.5, 0.5, 0.0, 0.0)).a;
    float expect = EFX_FrameTag((int)frameCount);
    return abs(tag - expect) < 0.25 || abs(tag + (expect + 1.0)) < 0.25;
}

// Bent-normal bus fetch: returns the octahedral-decoded direction and
// whether the texel carries data this frame (the (2,2) sentinel means the
// writer ran but has no normal estimate for this configuration - the
// consumer keeps its own reconstructed normal there).
float3 EFX_RT_BentNormalSample(float2 uv, out bool valid)
{
    float2 o = tex2Dlod(EFX_RT_BentNormalsPoint, float4(EFX_ClampUV(uv), 0.0, 0.0)).rg;
    valid = all(o > -1.5) && all(o < 1.5);
    return valid ? EFX_RT_OctDecode(o) : float3(0.0, 0.0, 1.0);
}

// Shared Hi-Z pyramid fetch: the mip-selected min-depth at uv. The ternary
// chain keeps the selection compile-time-shapeable without dynamic sampler
// indexing (SM3-safe); callers clamp the mip to [0, 5].
float EFX_RT_HiZSample(float2 uv, int mip)
{
    return (mip >= 5) ? tex2Dlod(EFX_RT_HiZMip5Point, float4(uv, 0.0, 0.0)).r
        : (mip >= 4) ? tex2Dlod(EFX_RT_HiZMip4Point, float4(uv, 0.0, 0.0)).r
        : (mip >= 3) ? tex2Dlod(EFX_RT_HiZMip3Point, float4(uv, 0.0, 0.0)).r
        : (mip >= 2) ? tex2Dlod(EFX_RT_HiZMip2Point, float4(uv, 0.0, 0.0)).r
        : (mip >= 1) ? tex2Dlod(EFX_RT_HiZMip1Point, float4(uv, 0.0, 0.0)).r
        : tex2Dlod(EFX_RT_HiZMip0Point, float4(uv, 0.0, 0.0)).r;
}
#endif // EFX_RT_NO_RAYDATA

// YCoCg encode/decode (the stochastic-SSR/GI TAA lineage's clamp color
// space): the classic Y = R/4 + G/2 + B/4, Co = R/2 - B/2, Cg = -R/4 + G/2
// - B/4 round trip is exact in float, and the space separates luma from
// chroma so a variance box computed there clamps the chroma channels (where
// color ghosts live) tightly while keeping the luma channel (where the
// signal lives) loose - fewer colored ghosts than the same box in RGB at
// the same nine neighborhood fetches.
float3 EFX_RT_RGBtoYCoCg(float3 c)
{
    return float3(0.25 * c.r + 0.5 * c.g + 0.25 * c.b,
                  0.5 * c.r - 0.5 * c.b,
                  -0.25 * c.r + 0.5 * c.g - 0.25 * c.b);
}
float3 EFX_RT_YCoCgtoRGB(float3 ycocg)
{
    float t = ycocg.x - ycocg.z;
    return float3(t + ycocg.y, ycocg.x + ycocg.z, t - ycocg.y);
}

// Golden-ratio conjugate: the per-frame phase increment for Temporal
// Jitter, chosen because successive multiples of the golden ratio visit
// [0, 1) with maximal decorrelation (a plain additive hash would correlate
// neighboring frames).
static const float EFX_RT_GOLDEN_RATIO = 0.6180339887;

// Per-frame counter for the temporal jitter phase (documented ReShade
// framecount source). Declared once here so every consumer shares the same
// contract; the value is meaningless when Temporal Jitter is off.
uniform float EFX_RT_FrameIndex < source = "framecount"; hidden = true; >;

// ---------------------------------------------------------------------------
// Stochastic sample sources.
// ---------------------------------------------------------------------------

// Interleaved gradient noise (Jimenez 2014): a stable per-pixel value in
// [0, 1), with no temporal term. Every consumer that needs a frame-stable
// per-pixel hash (the temporal jitter below, the AO shadow march's penumbra
// dither, the deterministic disc distributions) shares this one body, so
// the constants exist exactly once.
float EFX_RT_IGN(float2 pixelPos)
{
    return frac(52.9829189 * frac(dot(pixelPos, float2(0.06711056, 0.00583715))));
}

// The stochastic jitter source: the interleaved gradient noise above, with
// Temporal Jitter on decorrelating consecutive frames through the
// golden-ratio increment (successive multiples of the golden ratio visit
// [0, 1) with maximal decorrelation - a plain additive hash would correlate
// neighboring frames). With Temporal Jitter off the pattern is frame-stable
// - the noise is a fixed dither, not shimmer. The frame phase wraps at 256
// through a floor-and-subtract form (ReShade FX has no fmod intrinsic; with
// a power-of-two wrap the arithmetic stays exact for any frame count the
// float format can represent). pattern 1 sources the per-pixel phase from
// the framework's shared blue-noise dither tile instead (the same 64x64
// high-pass-ranked tile the Debanding & Dithering system's Blue Noise mode
// point-samples): a blue-noise per-pixel phase concentrates the residual
// sampling error at high spatial frequencies, where the temporal accumulator
// averages it out fastest and the human visual system is least sensitive to
// it - so a 1-4 ray kernel converges in fewer frames than the IGN phase
// under temporal accumulation. One tile fetch per call (tex2Dlod, the shared
// no-implicit-derivative policy); the temporal golden-ratio phase applies
// identically on top of either base pattern.
float EFX_RT_JitterEx(float2 pixelPos, bool temporal, int pattern)
{
    float phaseBase = (pattern == 1)
        ? tex2Dlod(EFX_BlueNoiseSampler, float4(EFX_BlueNoiseTileUV(pixelPos), 0.0, 0.0)).r
        : EFX_RT_IGN(pixelPos);
    if (!temporal) return phaseBase;
    float phase = EFX_RT_FrameIndex - 256.0 * floor(EFX_RT_FrameIndex / 256.0);
    return frac(phaseBase + EFX_RT_GOLDEN_RATIO * phase);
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
static const float EFX_RT_EXP_STRIDE_GROWTH = 1.35;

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

// GGX visible-normal (VNDF) microfacet sample - the simplified
// destination-domain construction of Heitz 2018 ("Sampling the GGX
// Distribution of Visible Normals"; the adaptive-thickness reference glossy lineage): the
// sampled half vector is guaranteed to lie on the visible hemisphere of
// the view direction, so a rough reflection lobe keeps its grazing-angle
// energy where a uniform cube jitter would wash it out. All float
// arithmetic (SM3-safe), built on the shared tangent frame; alpha is the
// GGX alpha (perceptual roughness squared). Returns the normalized
// microfacet normal in the same space as the inputs; callers reflect the
// view direction about it and keep their own camera-plane fallback.
float3 EFX_RT_VNDFNormal(float2 xi, float3 viewTowardCamera, float3 normal, float alpha)
{
    float3 tangent, bitangent;
    EFX_RT_TangentFrame(normal, tangent, bitangent);
    // The construction works in the normal-frame basis (geometric normal
    // = +z); express the view direction there.
    float3 v = float3(dot(viewTowardCamera, tangent),
                      dot(viewTowardCamera, bitangent),
                      dot(viewTowardCamera, normal));
    // Section 3.2: stretch the view into the hemi-ellipsoid configuration.
    float3 vh = normalize(float3(alpha * v.x, alpha * v.y, max(v.z, EFX_EPSILON)));
    // Section 4.1: orthonormal basis around the stretched view (the
    // arithmetic select keeps the degenerate straight-down-view case safe).
    float lensq = vh.x * vh.x + vh.y * vh.y;
    float3 t1 = (lensq > 0.0)
        ? float3(-vh.y, vh.x, 0.0) * rcp(max(sqrt(lensq), EFX_EPSILON))
        : float3(1.0, 0.0, 0.0);
    float3 t2 = cross(vh, t1);
    // Section 4.2: area-preserving disk parameterization with the
    // half-space correction (the exact 1/(1 + vh.z) form).
    float r = sqrt(saturate(xi.x));
    float phi = 6.28318530718 * xi.y;
    float t1c = r * cos(phi);
    float t2s = r * sin(phi);
    float s = 0.5 * (1.0 + vh.z);
    t2s = (1.0 - s) * sqrt(max(0.0, 1.0 - t1c * t1c)) + s * t2s;
    // Section 4.3: reproject onto the hemisphere.
    float3 nh = t1 * t1c + t2 * t2s
              + sqrt(max(0.0, 1.0 - t1c * t1c - t2s * t2s)) * vh;
    // Section 3.4: un-stretch to the ellipsoid configuration, then back to
    // world space through the same basis. The z floor uses EFX_EPSILON (not
    // 0.0): at grazing view angles with a near-zero alpha the stretched half
    // vector can land exactly in the tangent plane (nh.z == 0), and
    // normalize((alpha*nh.x, alpha*nh.y, 0)) is then undefined - the NaN
    // poisoned every downstream reflect() and silently killed the Glossy VNDF
    // lobe on grazing surfaces. EFX_EPSILON keeps the projection on the
    // visible hemisphere without changing the sampled direction at non-
    // degenerate inputs (the max(0, ...) sign-preservation is retained).
    float3 ne = normalize(float3(alpha * nh.x, alpha * nh.y, max(nh.z, EFX_EPSILON)));
    return normalize(tangent * ne.x + bitangent * ne.y + normal * ne.z);
}

// Cosine-weighted hemisphere direction about a normalized normal: the
// standard normal-plus-disk-point construction. Cosine weighting means
// each ray directly estimates a cosine-weighted irradiance integral - no
// extra N dot L factor is applied by callers.
float3 EFX_RT_CosineDirection(float2 xi, float3 normal, float3 tangent, float3 bitangent)
{
    float r = sqrt(saturate(xi.x));
    float phi = 6.28318530718 * xi.y;
    return normalize(normal + tangent * (r * cos(phi)) + bitangent * (r * sin(phi)));
}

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

// Shared aspect-correct tangent-pair helper (consolidates the inline
// tan(radians(max(fov,1))*0.5) * aspect pattern repeated across GI, AO, and
// Reflections). The 1.0 floor on fov prevents a hand-edited preset value from
// collapsing the tangent to zero (the projection divides by it). fovYDegrees
// is the vertical field of view in degrees; tanV is the vertical tangent,
// tanH the horizontal (aspect-corrected).
void EFX_RT_TangentPair(float fovYDegrees, out float tanV, out float tanH)
{
    tanV = tan(radians(max(fovYDegrees, 1.0)) * 0.5);
    tanH = tanV * ((float)BUFFER_WIDTH / (float)BUFFER_HEIGHT);
}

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
// component wins, which suppresses the huge deltas across depth
// silhouettes (the exponential-stride reference side-selection trick). For a camera-facing
// surface the cross product points back toward the camera (-z); callers
// that need the outward geometry hemisphere already hold this convention.
float3 EFX_RT_NormalFromPositions(float3 posC, float3 posL, float3 posR,
                                  float3 posU, float3 posD)
{
    float3 dx = posR - posC;
    float3 dxAlt = posC - posL;
    float3 dy = posU - posC;
    float3 dyAlt = posC - posD;
    dx = (abs(dx.z) <= abs(dxAlt.z)) ? dx : dxAlt;
    dy = (abs(dy.z) <= abs(dyAlt.z)) ? dy : dyAlt;
    // DO NOT use EFX_SafeNormalize on this cross product. Its EFX_EPSILON floor
    // (v * rsqrt(max(dot(v,v), 1e-6))) is calibrated for unit-scale vectors, but
    // every caller feeds positions in the NORMALIZED-depth view space (z is the
    // linearized depth, so x/y are depth-scaled to a fraction of a unit). The
    // cross product's squared length there is ~1e-22..1e-12, the floor is always
    // active, and the helper returned a null vector (|n| ~ 1e-6) instead of a unit
    // normal for the whole depth range - which silently degenerates every normal
    // term the AO and SSGI estimators derive from it. Normalize against the
    // vector's own length, exact-zero guard only (what HLSL normalize() does).
    float3 n = cross(dy, dx);
    float n2 = dot(n, n);
    return (n2 > 0.0) ? n * rsqrt(n2) : float3(0.0, 0.0, -1.0);
}

// ===========================================================================
// Positioning Space subsystem (the EFX_Spatial_ family).
//
// The centralized positioning contract shared by every effect that places a
// pattern or an anchor in the scene: one selection across the three spaces
// (View / World / Screen) whose semantics, units and safe degradations are
// defined HERE, so the effects can never drift apart. Virtual Lights selects
// the space per light anchor (its "Position Space" combos) and Volumetric
// Dust selects it for its whole noise field (its "Positioning Space" combo);
// both consume the components below. Built directly on the view-space
// reconstruction contract above (EFX_RT_TangentPair / EFX_RT_ViewPos /
// EFX_RT_ViewToUV) - the shared FOV aspect correction IS the positioning
// family's lateral mapping, so one Camera Field of View drives every
// consumer of every space.
//
// THE THREE SPACES (units and semantics, identical to the Virtual Lights
// "Position Space" tooltip contract):
//
//   0  View Space (Camera-Relative) - the default everywhere. X/Y are
//      NDC-like in the aspect-corrected view frustum (-1 = left/bottom,
//      +1 = right/top) and reconstruct to true view space through the FOV
//      tangent pair at the per-step depth; a volumetric field sampled in
//      view space carries true depth parallax and translates with the
//      camera.
//   1  World Space (Motion-Anchored) - view-space reconstruction PLUS the
//      camera-motion compensation below, so the pattern appears anchored to
//      the world instead of sliding with the camera. Two integration forms,
//      chosen by the consumer's nature:
//        - Continuous per-pixel fields (volumetric noise) integrate
//          INSTANTANEOUSLY through EFX_Spatial_WorldOffset: the published
//          motion vector already carries the full inter-frame camera
//          displacement, so per-pixel fields need no accumulator - a
//          temporal accumulator would double-compensate. No extra pass.
//        - Discrete persistent anchors (Virtual Lights' per-light screen
//          positions) integrate through a 3x1 ping-pong anchor texture with
//          EFX_Spatial_IntegrateAnchor (the bounded accumulator step): an
//          anchor must PERSIST across frames, so its offset accumulates in
//          state the effect owns (the Virtual Lights pattern).
//   2  Screen Space (Display-Fixed) - X/Y map directly onto the display
//      (X spans the full width, Y spans the full height TOP TO BOTTOM - the
//      +1 edge is the BOTTOM of the screen) and the pattern never reacts to
//      camera movement. For volumetric marches the lateral axes resolve at
//      a fixed depth (EFX_Spatial_MarchPosition uses the march reach) so
//      the field hangs on the display while the depth axis still carries
//      the volumetric dimension.
//
// SAFE DEGRADATION (never corruption): every motion-consuming component
// below gates on the caller's motionValid flag, and the caller composes that
// flag from the canonical motion contract (EchelonFX_Motion.fxh):
//   EFX_Motion_IsValid(sample)            - the explicit per-pixel validity
//                                           flag (A = 1.0 exactly = trusted)
//   && EFX_Motion_Published(frameCount)   - the frame-tag AND epoch-tag
//                                           freshness check (temporally
//                                           stable publication: the frame
//                                           tag alone re-matches every 2047
//                                           frames; the epoch term
//                                           invalidates a publication left
//                                           behind when the provider
//                                           stopped running).
// When either check fails, the compensation collapses to zero and the
// consumer falls back to pure View Space behavior.
//
// TEMPORAL STABILITY refinements baked into EFX_Spatial_WorldOffset (each
// documented at its constant below): the sub-pixel ease-in over pixel-
// quantized motion estimates, and the far-field parallax damping that
// attenuates the depth-proportional amplification where estimation error
// would read as smear.
//
// All arithmetic is SM3-safe (no bitwise shifts, no derivatives), tex2Dlod
// only where anything is fetched (nothing is - the family is pure math over
// caller-supplied data), and every space selector accepts out-of-range
// values by degrading to View Space (hand-edited presets never corrupt).
// ===========================================================================

// Far-field parallax damping of the world-anchored compensation, per unit
// of sample depth. The compensation magnitude is depth-proportional (the
// correct parallax for a world-anchored pattern), but the motion vector was
// measured at the receiver's surface, not at each march depth: at far depths
// the amplification magnifies the estimation error, where it reads as smear
// through the volume. The damping attenuates the far field gently toward
// the view-space behavior (at 0.02/unit: -2% at depth 1, -17% at 10, -39% at
// 32) while the near/mid field - where the dust's visible structure lives -
// keeps the full anchoring.
static const float EFX_SPATIAL_FAR_PARALLAX_DAMP = 0.02;

// Sub-pixel ease-in of the world-anchored compensation, in pixels of
// measured motion. Block-matching estimators quantify at pixel resolution:
// sub-pixel camera motion publishes 0-or-1-pixel steps that flicker across
// the frame, and the depth-proportional compensation amplifies that
// quantization flicker into visible pattern jitter. The smoothstep ramp
// eases the anchoring in over the first pixel of measured motion, turning
// the quantization flicker into a smooth glide (the same small-motion
// dead-zone discipline temporal accumulators apply to their history
// weights).
static const float EFX_SPATIAL_SUBPIXEL_RAMP_PX = 1.0;

// The world-anchored camera-motion compensation for continuous per-pixel
// fields (volumetric noise, EFX_Spatial_MarchPosition's World Space term).
//
// The published motion vector (EchelonFX_Motion.fxh) tells how much the
// camera moved in screen space at this pixel this frame; scaling by the
// tangent pair and the sample depth gives the view-space equivalent of that
// displacement, and the NEGATIVE sign counter-shifts the noise sample
// position so the pattern appears anchored to the world. The y sign flips
// because uv.y grows downward while view-space +y grows upward.
//
// motionUV:     the published current-to-previous UV displacement (0 when
//               untrusted).
// motionValid:  the composed trust verdict (see the subsystem header:
//               EFX_Motion_IsValid && EFX_Motion_Published(frameCount)).
// stepDepth:    the view-space depth of the sample position (the
//               compensation scales with it - the parallax of a world-fixed
//               point at that depth).
// tanV, tanH:   the shared FOV tangent pair (EFX_RT_TangentPair).
// response:     the consumer's Camera Movement Response control in [0,1]
//               (1 = full anchoring, 0 = pure view space; the per-element
//               or per-anchor scaling rides here, applied once).
float3 EFX_Spatial_WorldOffset(float2 motionUV, bool motionValid,
                               float stepDepth, float tanV, float tanH,
                               float response)
{
    [flatten] if (!motionValid || response <= 0.0)
        return 0.0.xxx;
    // Sub-pixel smooth anchoring: ease the compensation in over the first
    // pixel of measured motion (see EFX_SPATIAL_SUBPIXEL_RAMP_PX).
    const float motionPx = length(motionUV * float2(BUFFER_WIDTH, BUFFER_HEIGHT));
    const float ramp = smoothstep(0.0, EFX_SPATIAL_SUBPIXEL_RAMP_PX, motionPx);
    // Depth-weighted parallax attenuation: damp the depth-proportional
    // amplification in the far field (see EFX_SPATIAL_FAR_PARALLAX_DAMP).
    const float damp = rcp(1.0 + max(stepDepth, 0.0) * EFX_SPATIAL_FAR_PARALLAX_DAMP);
    const float g = saturate(response) * ramp * damp;
    float3 offset;
    offset.x = -motionUV.x * 2.0 * tanH * stepDepth * g;
    offset.y =  motionUV.y * 2.0 * tanV * stepDepth * g;
    offset.z = 0.0;
    return offset;
}

// The march-step sample position under the three positioning spaces (the
// per-step contract of volumetric marches; Virtual Lights' anchors use
// EFX_Spatial_ScreenAnchor below instead).
//
// space:        0 View (per-step view-space reconstruction), 1 World (the
//               reconstruction plus the caller's motion-compensation offset
//               from EFX_Spatial_WorldOffset), 2 Screen (display-fixed).
//               Any other value degrades to View Space (hand-edited presets
//               never corrupt).
// uv:           the pixel's UV (the reconstruction origin).
// stepDepth:    the march step's depth (drives the z axis in every space
//               and the lateral axes in View/World).
// marchDistance: the march's reach - the fixed lateral depth of the Screen
//               Space mapping (the field's lateral span matches the
//               View Space pattern at the march's end, but stays constant
//               along the ray: no depth parallax, no camera reaction).
// worldOffset:  the caller's resolved motion-compensation offset
//               (EFX_Spatial_WorldOffset); consumed in World Space only.
// tanV, tanH:   the shared FOV tangent pair.
float3 EFX_Spatial_MarchPosition(int space, float2 uv, float stepDepth,
                                 float marchDistance, float3 worldOffset,
                                 float tanV, float tanH)
{
    // Screen Space (Display-Fixed): the lateral axes reconstruct once at
    // the march reach instead of at each step's depth, so the noise field
    // hangs on the display; the depth axis still carries the march for the
    // volumetric fade, the atmospheric perspective and the mote sizing.
    [flatten] if (space == 2)
    {
        float3 fixedPos = EFX_RT_ViewPos(uv, marchDistance, tanV, tanH);
        fixedPos.z = stepDepth;
        return fixedPos;
    }
    // View Space and World Space share the per-step view-space
    // reconstruction; World Space adds the motion-compensation offset.
    float3 pos = EFX_RT_ViewPos(uv, stepDepth, tanV, tanH);
    [flatten] if (space == 1)
        pos += worldOffset;
    return pos;
}

// The screen-anchor mapping for DISCRETE positioners (Virtual Lights' per-
// light anchors): resolves a base position (NDC-like X/Y, Z the normalized
// depth plane) to its screen UV under the space selector. Screen Space maps
// X/Y directly onto the display (Y TOP TO BOTTOM, +1 = the BOTTOM edge);
// View/World Space reconstruct through the aspect-corrected view frustum at
// the position's own depth (the World Space anchor's motion-compensated
// offset rides as the caller's additive term, the accumulated
// EFX_Spatial_IntegrateAnchor state).
float2 EFX_Spatial_ScreenAnchor(int space, float3 pos, float tanV, float tanH)
{
    // Screen Space: X/Y map directly onto the display.
    [flatten] if (space == 2)
        return pos.xy * 0.5 + 0.5;
    // View/World Space: aspect-corrected view frustum reconstruction.
    const float lz = max(pos.z, 0.01);
    const float3 viewPos = float3(pos.x * tanH * lz, pos.y * tanV * lz, lz);
    return EFX_RT_ViewToUV(viewPos, tanV, tanH);
}

// The bounded accumulator step for texture-integrated World Space anchors
// (the Virtual Lights 3x1 ping-pong pattern): counter-shifts the accumulated
// anchor offset by the sampled motion vector, scaled by the anchor's Camera
// Movement Response, and clamps the accumulation so a pathological motion
// field can never run the anchor away (the safe degradation - a frozen or
// clamped anchor is never a corrupted one). While the vector is untrusted
// the accumulator holds (the anchor freezes instead of drifting); the
// response is applied once, at integration time, and the accumulated offset
// is consumed unscaled at render time (the Virtual Lights contract).
float2 EFX_Spatial_IntegrateAnchor(float2 accumulated, float2 motionUV,
                                   bool motionValid, float response)
{
    [flatten] if (motionValid)
    {
        accumulated -= motionUV * saturate(response);
        accumulated = clamp(accumulated, float2(-2.0, -2.0), float2(2.0, 2.0));
    }
    return accumulated;
}

// ---------------------------------------------------------------------------
// Round 33 shared quality helpers (the safe-high-impact research items).
// Each is self-contained (no engine data, no compute shaders) and documented
// with its reference lineage. Used by the SSGI/AO effects through opt-in
// sliders (default 0 = bit-identical) or as unconditional numerical guards.
// ---------------------------------------------------------------------------

// Albedo confidence (the albedo-modulated GI lineage): a
// 5-tap cross-neighborhood moment statistic that estimates how FLAT the local
// region is. Flat regions (low variance) read as high albedo confidence (the
// surface reflects most of the indirect light); textured/edge regions (high
// variance) read as low confidence (the surface is complex, the GI should not
// leak through edges or over-brighten the texture). Returns a scalar in
// [0,1]; 1 = flat (full GI), 0 = heavily textured (GI suppressed). The
// formula: albedo = 1 - sqrt(M1 - M0^2) / (M1 + M0 + 0.05) where M0 is the
// luma mean and M1 is the mean-of-squares over the 5-tap cross.
float EFX_AlbedoConfidence(float3 centerColor, float2 uv)
{
    float lumaC = EFX_Luma(centerColor);
    float2 px = ReShade::PixelSize;
    // Core helper (EFX_SampleColor applies the half-texel UV clamp internally —
    // bit-identical to the prior inline tex2Dlod + EFX_ClampUV form).
    float3 cL = EFX_SampleColor(uv - float2(px.x, 0.0)).rgb;
    float3 cR = EFX_SampleColor(uv + float2(px.x, 0.0)).rgb;
    float3 cU = EFX_SampleColor(uv - float2(0.0, px.y)).rgb;
    float3 cD = EFX_SampleColor(uv + float2(0.0, px.y)).rgb;
    float lL = EFX_Luma(cL), lR = EFX_Luma(cR), lU = EFX_Luma(cU), lD = EFX_Luma(cD);
    float M0 = (lumaC + lL + lR + lU + lD) * 0.2;
    float M1 = (lumaC * lumaC + lL * lL + lR * lR + lU * lU + lD * lD) * 0.2;
    float variance = max(M1 - M0 * M0, 0.0);
    return saturate(1.0 - sqrt(variance) / (M1 + M0 + 0.05));
}

// Oklab perceptual color space encode/decode (the uber-RT Oklab-blend lineage).
// Oklab is the perceptually uniform color space by Björn Ottosson, 2020.
// The encode converts sRGB to Oklab L/a/b via the closed-form LMS-pow-cube-root
// -> Oklab matrix; the decode inverts it (Oklab -> LMS-cube -> sRGB). Both are
// shared by EFX_OklabLerp (the temporal blend helper) and by SSGI's Oklab
// Distance Attenuation control (which divides the lightness channel by a
// distance-dependent factor without going through the full lerp). Negative
// LMS values are handled via sign()*pow(abs(), 1/3) so the cube root is
// well-defined for negative inputs (no NaN).
float3 EFX_RT_RGBtoOKL(float3 c)
{
    float3 lms = float3(
        0.4122214708 * c.r + 0.5363325364 * c.g + 0.0514459929 * c.b,
        0.2119034982 * c.r + 0.6806995451 * c.g + 0.1073969566 * c.b,
        0.0883024649 * c.r + 0.2817188746 * c.g + 0.6299787005 * c.b);
    float3 cube = float3(sign(lms.x) * pow(abs(lms.x), 0.3333333),
                         sign(lms.y) * pow(abs(lms.y), 0.3333333),
                         sign(lms.z) * pow(abs(lms.z), 0.3333333));
    return float3(
        0.2104542553 * cube.x + 0.7936177850 * cube.y - 0.0040720468 * cube.z,
        1.9779984951 * cube.x - 2.4285922050 * cube.y + 0.4505937099 * cube.z,
        0.0259040371 * cube.x + 0.7827717662 * cube.y - 0.8086757660 * cube.z);
}
float3 EFX_RT_OKLtoRGB(float3 lab)
{
    float3 cube = float3(
        lab.x + 0.3963377774 * lab.y + 0.2158037573 * lab.z,
        lab.x - 0.1055613458 * lab.y - 0.0638541728 * lab.z,
        lab.x - 0.0894841775 * lab.y - 1.2914855480 * lab.z);
    float3 lms = cube * cube * cube;
    return float3(
        4.0767416621 * lms.x - 3.3077115913 * lms.y + 0.2309699292 * lms.z,
        -1.2684380046 * lms.x + 2.6097574011 * lms.y - 0.3413193965 * lms.z,
        -0.0041960863 * lms.x - 0.7034186147 * lms.y + 1.7076147010 * lms.z);
}

// Oklab perceptual color interpolation (the uber-RT Oklab-blend lineage):
// converts both colors to Oklab (the perceptually uniform color space by
// Björn Ottosson, 2020), interpolates the L/a/b channels linearly, then
// converts back to RGB. In Oklab the midpoint of a red->green blend is a
// perceptually correct yellow - no muddy hue shift (the artifact linear RGB
// and YCoCg temporal blends produce during convergence). ~30 ALU per call.
// Delegates the encode/decode to the shared EFX_RT_RGBtoOKL/EFX_RT_OKLtoRGB
// helpers (also consumed by SSGI's Oklab Distance Attenuation).
float3 EFX_OklabLerp(float3 a, float3 b, float t)
{
    float3 lab_a = EFX_RT_RGBtoOKL(a);
    float3 lab_b = EFX_RT_RGBtoOKL(b);
    float3 lab = lerp(lab_a, lab_b, t);
    return EFX_RT_OKLtoRGB(lab);
}

// Vegetation confidence (the adaptive-thickness reference lineage): a depth-noise
// gate that detects foliage and alpha-tested surfaces (rapidly varying depth)
// and reduces the hit confidence there. Uses only the hardware ddx/ddy of the
// depth - no extra fetches, no engine vegetation mask. Returns 1 on solid
// surfaces (full confidence), 0 on heavy foliage (confidence suppressed).
// strength in [0,1] gates the suppression; 0 = no suppression (bit-identical).
// Call-site contract: the ddx/ddy derivatives require uniform control flow -
// call this from top-level shader code with a uniform-derived strength, never
// from inside a varying-iteration loop or after a varying early-out.
float EFX_VegetationConfidence(float depth, float strength)
{
    if (strength <= 0.0) return 1.0;
    float depthNoise = abs(ddx(depth)) + abs(ddy(depth));
    // The threshold scales with the receiver depth (far surfaces have larger
    // absolute depth gradients at the same geometric angle, so the gate is
    // depth-relative like the temporal depth rejection).
    float threshold = max(depth, 1.0e-3) * 0.02;
    return 1.0 - strength * smoothstep(threshold, threshold * 2.0, depthNoise);
}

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
float EFX_IndoorFactor(float centerDepth, float4 axisDepths)
{
    // Depth-magnitude classifier: indoor scenes have predominantly near depth
    // (red in the Depth Buffer view - foreground surfaces, walls, nearby
    // geometry); outdoor scenes have extended/far depth (green - distant
    // terrain, horizon, sky). The local average of the receiver + its 1px
    // cardinal neighbors estimates the local depth band. Near depth -> indoor
    // (high factor), far depth -> outdoor (low factor). This matches the Depth
    // Buffer view's near=red/far=green color coding directly, so the
    // Indoor/Outdoor debug view (green=indoor, blue=outdoor) aligns with what
    // the Depth Buffer view shows: a predominantly red screen classifies as
    // indoor, a predominantly green screen as outdoor.
    float avgLocal = (centerDepth + dot(axisDepths, float4(1.0, 1.0, 1.0, 1.0))) * 0.2;
    float depthIndoor = 1.0 - smoothstep(0.3, 0.7, avgLocal);
    // Sky suppression: a receiver flanked by sky is not enclosed, regardless
    // of the local average (a near receiver with a sky neighbor still has an
    // open direction). The soft band (0.85*SKY_Z -> SKY_Z) catches near-sky
    // background as partial sky.
    float4 skySoft = smoothstep(EFX_RT_SKY_Z * 0.85, EFX_RT_SKY_Z, axisDepths);
    float skyFraction = smoothstep(0.0, 0.5, dot(skySoft, float4(0.25, 0.25, 0.25, 0.25)));
    return saturate(depthIndoor * (1.0 - skyFraction));
}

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
float EFX_EnvironmentOpenness(float2 uv, float centerDepth)
{
    // Screen-level depth probe: samples FIXED screen positions (not relative
    // to the receiver) so every pixel gets the same openness factor — the
    // scene-level classification the user observes in the Depth Buffer view.
    // A predominantly near screen (red) is indoor; a predominantly far screen
    // (green) is outdoor. Five widely-spaced taps (four corners at 10% inset
    // + the screen center) estimate the scene's depth distribution. The
    // receiver's own uv/centerDepth are retained in the signature for API
    // compatibility but the probe is screen-fixed (the classification is
    // scene-level, not per-pixel), matching the "predominantly red screen =
    // indoor, predominantly green screen = outdoor" depth-awareness the
    // Depth Buffer view exposes.
    float d0 = EFX_SampleDepth(float2(0.1, 0.1));
    float d1 = EFX_SampleDepth(float2(0.9, 0.1));
    float d2 = EFX_SampleDepth(float2(0.1, 0.9));
    float d3 = EFX_SampleDepth(float2(0.9, 0.9));
    float d4 = EFX_SampleDepth(float2(0.5, 0.5));
    float avgDepth = (d0 + d1 + d2 + d3 + d4) * 0.2;
    // Sky visibility: any sky in the probe = outdoor. step() avoids branching
    // (the suite-wide dynamic-branch policy).
    float skyCount = step(EFX_RT_SKY_Z, d0) + step(EFX_RT_SKY_Z, d1)
                   + step(EFX_RT_SKY_Z, d2) + step(EFX_RT_SKY_Z, d3)
                   + step(EFX_RT_SKY_Z, d4);
    float skyFraction = skyCount * 0.2;
    // Openness: high when the screen's average depth is far (outdoor) OR sky
    // is visible in the probe. The smoothstep (0.35 -> 0.75) maps the typical
    // indoor scene (avg < 0.35, predominantly near) to closed and the typical
    // outdoor scene (avg > 0.75, predominantly far) to open, with the
    // transition through the mixed mid-range.
    float depthOpenness = smoothstep(0.35, 0.75, avgDepth);
    return saturate(max(depthOpenness, skyFraction));
}

// ---------------------------------------------------------------------------
// Shared bounded screen-space ray march.
// ---------------------------------------------------------------------------

// Relative depth-rejection stiffness of the shared temporal history
// resample: a bilinear tap whose normalized linearized depth differs from
// the receiving surface by this relative amount carries half weight
// (exp2(-k * |dz / z|)). 24 keeps continuous surfaces at full weight while
// an occluder that moved across the reprojection (a much nearer tap) is
// suppressed hard enough that the weight-sum validity floor rejects the
// history.
static const float EFX_RT_TEMPORAL_DEPTH_REJECTION = 24.0;

// Bilinear weight-sum floor of the temporal history resample: below this
// total support the reprojection is treated as a disocclusion and the
// history is rejected outright (the current-frame estimate stands alone
// for that pixel this frame). The ray-traced diffuse-GI lineage uses the same
// class of gate.
static const float EFX_RT_TEMPORAL_MIN_SUPPORT = 0.05;

// Padding of the same-depth ghost clamp: the history is confined to the
// payload neighborhood's [min, max] widened by this fraction of the range
// per side. 0.25 is the standard AABB-clip bias of the TAA lineage - wide
// enough to keep legitimate one-texel edge contrasts, tight enough that a
// stale same-depth payload cannot survive the clamp.
static const float EFX_RT_TEMPORAL_CLAMP_PAD = 0.25;

// Variance-moments AABB mode of the store clamp (the variance-moments GI lineage): the
// clamp box becomes the neighborhood mean plus or minus MOMENT_GAMMA times
// the neighborhood standard deviation, relaxed by MOMENT_RELAX times the
// mean per side. The relaxation is scale-free (a fraction of the mean, not
// an absolute epsilon), so a legitimately dark neighborhood never clamps
// its own signal to zero and an HDR radiance neighborhood is not squeezed
// by an absolute constant. 1.25 is the reference's own multiplier.
static const float EFX_RT_TEMPORAL_MOMENT_GAMMA = 1.25;
static const float EFX_RT_TEMPORAL_MOMENT_RELAX = 0.15;

// Adaptive-feedback model of the temporal resolve (the variance-moments GI lineage):
// at maximum payload divergence the feedback falls to ADAPT_DROP of its
// ceiling. The modulation is lerp(ADAPT_DROP, 1, saturate(1 - divergence *
// ADAPT_GAIN * adaptGain)) where adaptGain is the caller's [0,1] control -
// at the shipped control maximum (1.0) the drop floor is reached at 0.5
// divergence and divergence 0.1 still keeps 96% of the ceiling.
static const float EFX_RT_TEMPORAL_ADAPT_DROP = 0.8;
static const float EFX_RT_TEMPORAL_ADAPT_GAIN = 2.0;

// Motion-distance decay of the temporal feedback (the uber-RT lineage):
// a reprojection whose fetch moves MOTION_PIXELS or more across the frame
// receives no history at all (the decay saturates there). 256 px is the
// reference's own decay distance - well beyond any legitimated surface
// flow, so only broken or teleported vectors reach the floor.
static const float EFX_RT_TEMPORAL_MOTION_PIXELS = 256.0;

// The 3x3 neighborhood offsets of the ghost clamp, as a constant table:
// indexing by the unrolled loop counter keeps the offsets compile-time
// without integer division/modulo on the index (the compiler's
// PORT-SM4-BITWISE portability rule rejects int div/mod on SM3 targets).
static const float2 EFX_RT_TEMPORAL_CLAMP_OFFSETS[9] = {
    float2(-1.0, -1.0), float2(0.0, -1.0), float2(1.0, -1.0),
    float2(-1.0,  0.0), float2(0.0,  0.0), float2(1.0,  0.0),
    float2(-1.0,  1.0), float2(0.0,  1.0), float2(1.0,  1.0)
};

struct EFX_RT_MarchResult
{
    bool   hit;          // a validated hit was recorded (band hit or refined crossing)
    bool   sky;          // the hit landed on the far plane / sky (explicit ray escape);
                       // when true, uv/t report the sky sample itself
    float2 uv;           // hit coordinates (undefined when hit is false)
    float  t;            // view-z fraction of the hit along the ray,
                         // (z_hit - origin.z) / (z_end - origin.z) in [0, 1] -
                         // the same parameterization every branch of the march
                         // reports.
};

// The single traversal every Lighting ray-tracing implementation shares.
// The march advances t over [0, 1] under the strideMode schedule - 0 linear
// (uniform strides), 1 quadratic (front-loaded, reduced budgets concentrate
// where hits are most likely and most visible: near the ray origin),
// 2 exponential (stride EFX_RT_EXP_STRIDE_GROWTH growth per step, the
// exponential-march SSR lineage: fine near-origin strides with long-range
// reach in the same bounded budget) - re-projects the ray every step, and
// validates hits against the scene surface with a stride-consistent depth
// band:
//   - the first guardSteps samples are exempt from the band test: the ray
//     has not yet had a stride to leave its own surface, so band hits there
//     would be self-intersections. The reference shaders guard the origin
//     differently - the adaptive-thickness reference lifts the origin along the ray by a
//     depth-proportional bias and exempts nothing, the linear-trace reference advances a
//     full stride before the first sample - so callers pick their lineage:
//     every current caller (the AO ray estimators, the GI Diffuse/Glossy
//     ray estimators and the GI SSIL march) passes guardSteps = 1 on top of
//     its reference origin lift - an unguarded first sample band-hits the
//     receiver's own coplanar surface and the false crossing refinements
//     converge back onto the origin texel (the joined-self-reflection
//     smear). Callers that enable refinement must keep guardSteps >= 1:
//     with guardSteps = 0 the first band hit's [previousT, t] interval is
//     only ASSUMED to be a validated crossing (previousT starts at the
//     origin, whose behindZ is exactly 0), and the bisection would collapse
//     onto the origin texel. The Reflections effect ports each
//     implementation's reference march verbatim and does not route through
//     this core;
//   - in exponential mode the band widens with the local stride (the
//     caller's thicknessZ stays the floor): a stride that travels more
//     view-z can legitimately land further behind the surface, and without
//     the widening the late long strides would tunnel through thin
//     geometry exactly like the fixed-band linear march they replace;
//   - a sample at or beyond EFX_RT_SKY_Z while the ray travels away from
//     the camera is an explicit sky escape (callers decide whether that is
//     a valid source - reflections - or an unoccluded miss - AO and GI);
//   - the traversal breaks when the ray leaves the camera plane, exits the
//     half-pixel-inset screen bounds, or records a hit;
//   - when refineSteps > 0 and the crossing was front-to-behind, the
//     matched interval is bisected to a finer hit before returning
//     (positive loop bounds, no dynamic continues; the march stays
//     [loop]-attributed so fxc's unroller never has to prove termination
//     over the dynamic step count, see EFX_SampleColor).
// thicknessZ is the caller's hit-band floor; the stride-consistent lower
// bound is the caller's responsibility (each consumer documents its own
// stride math because it depends on the per-ray direction distribution).
// Callers deriving that floor from a LINEAR stride assumption should note
// that the quadratic/exponential schedules front-load their strides much
// finer than the floor near the origin: the band is floor-dominated there
// (wider than the crossing overshoot - conservative, never a miss) unless
// the caller lifts the origin along its surface normal like the AO
// estimators do.
EFX_RT_MarchResult EFX_RT_MarchView(float3 origin, float3 direction, float rayLength,
                                    int steps, float thicknessZ,
                                    float tanV, float tanH, int refineSteps,
                                    int strideMode, int guardSteps)
{
    EFX_RT_MarchResult result;
    result.hit = false;
    result.sky = false;
    result.uv = float2(0.5, 0.5);
    result.t = 0.0;
    float2 px = ReShade::PixelSize;
    float previousT = 0.0;
    float prevBehind = 0.0;
    // Behind-counter tracking (the uber-RT RT_HIT_BEHIND lineage):
    // counts consecutive steps the ray has been behind the surface.
    // When a band hit occurs after multiple behind-steps, the first
    // behind position (the actual surface crossing) is used instead
    // of the current position where the ray has tunneled further
    // behind thin geometry.
    int behindCount = 0;
    float firstBehindT = 0.0;
    float2 firstBehindUV = float2(0.5, 0.5);
    // Exponential schedule (strideMode 2): the growth factors are computed
    // iteratively (one multiply per step) instead of two pow calls per step;
    // the accumulated rounding over the bounded step count is negligible for
    // a stride distribution, and the final step still lands exactly on t = 1
    // because the divisor is the same accumulated product. Guarded behind
    // strideMode == 2 so the linear/quadratic strides (strideMode 0/1, the
    // common AO/GI case) skip the pow entirely — ~30 ALU/pixel saved per
    // 16-step march when the stride is not exponential.
    float growthSteps = 1.0;
    float growthI = 1.0;
    if (strideMode == 2)
    {
        growthSteps = pow(EFX_RT_EXP_STRIDE_GROWTH, (float)steps);
        growthI = EFX_RT_EXP_STRIDE_GROWTH;
    }
    [loop] for (int i = 1; i <= steps; ++i)
    {
        float t = (float)i / (float)steps;
        if (strideMode == 1)
            t *= t;
        else if (strideMode == 2)
            t = (growthI - 1.0) / max(growthSteps - 1.0, 1.0e-4);
        float3 rayPos = origin + direction * (rayLength * t);
        if (rayPos.z <= 1.0e-4) break; // the ray left the camera plane
        float2 marchUV = EFX_RT_ViewToUV(rayPos, tanV, tanH);
        if (marchUV.x <= px.x * 0.5 || marchUV.y <= px.y * 0.5 || marchUV.x >= 1.0 - px.x * 0.5 || marchUV.y >= 1.0 - px.y * 0.5) break;
        float sceneZ = EFX_SampleDepth(marchUV);
        float behindZ = rayPos.z - sceneZ;
        // Behind-counter: track consecutive behind-steps. The first
        // behind step records the surface crossing position.
        if (behindZ > 0.0)
        {
            if (behindCount == 0)
            {
                firstBehindT = t;
                firstBehindUV = marchUV;
            }
            behindCount++;
        }
        else
            behindCount = 0;
        // Stride-consistent, depth-adaptive hit band (the adaptive-thickness reference adaptive
        // thickness lineage): the band floors at the caller's thicknessZ and
        // widens with the local stride so a stride that travels more view-z
        // can never tunnel through its own crossing overshoot (a crossing
        // between two samples lands at most one stride behind the surface -
        // the band must cover that overshoot or the hit is missed entirely;
        // the exponential-stride reference's ACCEPT_RANGE x step and the stochastic reference's pos.z x 0.05 forms are
        // the same guarantee). The adaptive-thickness reference depth-adaptive factor (1 + rayDepth
        // x 0.2) additionally widens the band as the ray marches deeper,
        // matching the coarser depth precision of distant geometry. Applied
        // identically in every stride mode - the uniform and quadratic modes
        // need the stride floor exactly as much as the exponential mode
        // (the former mode-gated form left the default march's band flat
        // and tunnel-prone whenever the caller's threshold fell below the
        // per-step z travel).
        float localStride = rayLength * (t - previousT);
        // The x1.25 stride-widening factor is THIS march's lineage constant
        // (the uber-RT hit-band form, part of the reference contract, not a
        // shared tuning knob).
        float bandWidth = max(thicknessZ, abs(direction.z) * localStride * 1.25) * (1.0 + rayPos.z * 0.2);
        // Far plane / sky: an explicit ray escape. A sample at the far
        // plane is a valid source when the ray travels away from the
        // camera (the visible sky), regardless of the band test (the ray
        // never passes behind the far plane).
        bool skyHit = sceneZ >= EFX_RT_SKY_Z && direction.z > 0.0;
        // Geometric hit: the ray just crossed the surface and sits
        // slightly behind it, inside the stride-consistent band. The
        // first guardSteps samples are exempt (the caller's origin guard
        // covers them - see the contract comment above).
        bool bandHit = i > guardSteps && behindZ > 0.0 && behindZ < bandWidth;
        if (skyHit || bandHit)
        {
            if (bandHit && refineSteps > 0 && prevBehind <= 0.0)
            {
                // Refine the first coarse crossing interval rather than
                // merely widening thickness: [previousT, t] is a validated
                // crossing (in front -> slightly behind; the guardSteps
                // contract above guarantees previousT carries a real in-front
                // sample whenever refinement is enabled).
                float lowerT = previousT;
                float upperT = t;
                [loop] for (int refineIndex = 0; refineIndex < refineSteps; ++refineIndex)
                {
                    float midT = (lowerT + upperT) * 0.5;
                    float3 midPos = origin + direction * (rayLength * midT);
                    float midBehind = midPos.z - EFX_SampleDepth(EFX_RT_ViewToUV(midPos, tanV, tanH));
                    if (midBehind > 0.0)
                        upperT = midT;
                    else
                        lowerT = midT;
                }
                float3 refinedPos = origin + direction * (rayLength * upperT);
                result.uv = EFX_RT_ViewToUV(refinedPos, tanV, tanH);
                float refinedSceneZ = EFX_SampleDepth(result.uv);
                result.t = upperT;
                // The refined interval is a sub-stride slice of the coarse
                // crossing: the hit's acceptance was decided by the coarse
                // band, the refinement only sharpens the reported position
                // inside the already-accepted interval.
                result.sky = refinedSceneZ >= EFX_RT_SKY_Z;
            }
            else
            {
                // Sky escapes always report the sky sample itself (the
                // explicit ray escape is the hit); behind-hits (behindCount
                // > 1, the uber-RT RT_HIT_BEHIND lineage) report the first
                // behind position - the actual surface crossing - instead
                // of the current position where the ray has tunneled
                // further behind thin geometry. The behindCount
                // classification never rejects a contact; it only selects
                // which position the accepted contact reports.
                if (skyHit)
                {
                    result.t = t;
                    result.uv = marchUV;
                }
                else if (behindCount > 1)
                {
                    result.t = firstBehindT;
                    result.uv = firstBehindUV;
                }
                else
                {
                    result.t = t;
                    result.uv = marchUV;
                }
                result.sky = skyHit;
            }
            result.hit = true;
            break;
        }
        previousT = t;
        prevBehind = behindZ;
        if (strideMode == 2)
            growthI *= EFX_RT_EXP_STRIDE_GROWTH;
    }
    return result;
}


// ---------------------------------------------------------------------------
// Shared temporal history resolve (the "Temporal ..." ray-tracing
// implementations of the three Lighting effects).
// ---------------------------------------------------------------------------
//
// Depth-difference conventions across this header (each helper documents its
// own contract; this note maps them so callers never mix them up):
//  - the temporal history resample (below) rejects on RELATIVE depth
//    difference (|dz| / depth against EFX_RT_TEMPORAL_DEPTH_REJECTION) -
//    scale-invariant across the depth range;
//  - the spatial filters reject on ABSOLUTE normalized depth difference
//    (caller-supplied threshold against |dz|);
//  - the vegetation gate is depth-relative (threshold = depth x 0.02);
//  - the temporal resample's near-plane floors are absolute constants
//    (depthScale floors at 1.0e-3).

// The spatial bilateral filter: a lightweight 3x3 depth-aware smoothing pass
// applied to the temporally-resolved payload in the composite stage (after the
// temporal accumulation). Reduces per-pixel stochastic noise (the primary
// cause of RT jittering/flickering) without blurring across silhouette edges.
// The strength parameter controls the blend between the unfiltered and the
// filtered payload (0 = unfiltered, 1 = fully filtered). Applied in the
// composite pass rather than the estimate pass so the raw estimate stays
// available in-register for the temporal blend; the filtered payload is the
// visible output, while the history texture retains the unfiltered temporal
// result (the accumulation converges from the temporal validation chain, with
// the spatial filter as a visible-output smoothing pass).
float3 EFX_RT_SpatialFilter(float2 uv, float3 estimate, sampler2D estimatePoint, float centerDepth, float strength, float depthThreshold)
{
    if (strength <= 0.0)
        return estimate;
    float2 px = ReShade::PixelSize;
    float3 accum = estimate;
    float weightSum = 1.0;
    [unroll]
    for (int y = -1; y <= 1; ++y)
    {
        [unroll]
        for (int x = -1; x <= 1; ++x)
        {
            // Skip the center tap via a positive if-guard (not continue):
            // fxc's unroll-termination proof rejects [unroll] loops containing
            // break/continue with X3511 at runtime even though it compiles
            // offline; the if-guard is the documented-safe form.
            if (!(x == 0 && y == 0))
            {
                float2 sampleUV = EFX_ClampUV(uv + float2(x, y) * px);
                float sampleDepth = EFX_SampleDepth(sampleUV);
                float depthWeight = exp2(-abs(sampleDepth - centerDepth) / max(depthThreshold, 1e-4));
                float4 sampleTap = tex2Dlod(estimatePoint, float4(sampleUV, 0.0, 0.0));
                float3 sampleEst = sampleTap.rgb;
                // Coverage gate: the payload layouts store the resolved region
                // factor in alpha (a neighbor outside the depth range carries
                // rgb = 0 by contract), so the tap's alpha scales its weight -
                // a miss contributes nothing to either sum instead of averaging
                // its zero payload into the estimate at every depth-range
                // boundary (the exact failure the scalar form's green-slot gate
                // documents; the sole RGB-form consumer's payload alpha carries
                // the same region factor).
                float tapCoverage = saturate(sampleTap.a);
                float3 colorDelta = abs(sampleEst - estimate);
                float colorWeight = tapCoverage / (1.0 + max(max(colorDelta.x, colorDelta.y), colorDelta.z));
                accum += sampleEst * depthWeight * colorWeight;
                weightSum += depthWeight * colorWeight;
            }
        }
    }
    float3 filtered = accum / max(weightSum, EFX_EPSILON);
    return lerp(estimate, filtered, saturate(strength));
}

// Scalar counterpart of EFX_RT_SpatialFilter for the single-channel temporal
// payloads (the Ambient Occlusion occlusion field, whose RG16F handoff stores
// the resolved region factor in the green slot per the temporal contract).
// The RGB form's per-channel color-disagreement weight would read that region
// slot as payload data and damp every tap by a constant |region - occlusion|
// term, so this form compares the payload channel only - which is exactly the
// behavior the RGB form implements for a replicated scalar (its max-channel
// delta of (p, p, p) inputs is the scalar delta), i.e. the AO filter's
// pre-consolidation semantics. Same contract as the RGB form otherwise: the
// same 3x3 depth-rejected bilateral, 0 = unfiltered, 1 = fully filtered,
// strength <= 0 returns the estimate untouched.
float EFX_RT_SpatialFilterScalar(float2 uv, float estimate, sampler2D estimatePoint,
                                 float centerDepth, float strength, float depthThreshold)
{
    if (strength <= 0.0)
        return estimate;
    float2 px = ReShade::PixelSize;
    float accum = estimate;
    float weightSum = 1.0;
    [unroll]
    for (int y = -1; y <= 1; ++y)
    {
        [unroll]
        for (int x = -1; x <= 1; ++x)
        {
            // Skip the center tap via a positive if-guard (not continue):
            // fxc's unroll-termination proof rejects [unroll] loops containing
            // break/continue with X3511 at runtime even though it compiles
            // offline; the if-guard is the documented-safe form.
            if (!(x == 0 && y == 0))
            {
                float2 sampleUV = EFX_ClampUV(uv + float2(x, y) * px);
                float sampleDepth = EFX_SampleDepth(sampleUV);
                float depthWeight = exp2(-abs(sampleDepth - centerDepth) / max(depthThreshold, 1e-4));
                float4 sampleTex = tex2Dlod(estimatePoint, float4(sampleUV, 0.0, 0.0));
                float sampleEst = sampleTex.r;
                // Value-disagreement weight (the RGB form's color-disagreement
                // weight on a scalar payload): 1/(1 + |delta|) is SM3-safe and
                // gracefully reduces weight at large deltas without zeroing.
                float valueWeight = 1.0 / (1.0 + abs(sampleEst - estimate));
                // Region-slot gate: the handoff's green slot carries the resolved
                // region factor, so a neighbor outside the depth range stores a
                // zero payload by contract - without this gate its zero leaked
                // into the estimate at every depth-range boundary.
                valueWeight *= saturate(sampleTex.g);
                accum += sampleEst * depthWeight * valueWeight;
                weightSum += depthWeight * valueWeight;
            }
        }
    }
    float filtered = accum / max(weightSum, EFX_EPSILON);
    return lerp(estimate, filtered, saturate(strength));
}

// Validated temporal history fetch shared by every temporal implementation.
// The per-effect payload semantics differ (indirect radiance, occlusion,
// confidence-weighted reflection contrast), but the validation chain is
// identical and lives here exactly once:
//
//   1. the framework motion-vector publication must be current-frame
//      (the caller checks EFX_Motion_Published before calling - an expired
//      publication never reaches this helper, so no stale-vector frame can
//      reproject);
//   2. the published vector must carry the explicit validity flag, and -
//      when the effect's Override Motion Vectors toggle is on - meet the
//      consumer-side confidence threshold (a negative threshold means the
//      contract default: rely on the provider's publish-side gate);
//   3. the reprojection target must stay inside the half-texel-inset frame
//      (out-of-bounds coordinates are rejected, never wrapped);
//   4. the history texel must carry the previous frame's exact frame tag,
//      so history left behind by a disabled technique, a re-ordering or a
//      scene change that stopped the effect can never look fresh
//      (callers additionally poison the store during diagnostic frames);
//      the tag channel is part of the per-effect payload layout: RGBA16F
//      stores keep it in alpha, the Ambient Occlusion RG16F store keeps it
//      in green (an RG16F sampler fills alpha with 1, so a blind alpha
//      check would reject every texel - the tagInGreen parameter selects
//      the channel the layout actually carries);
//   5. the history is resampled with a depth-rejected bilinear filter:
//      each of the four surrounding texels is weighted by its depth
//      agreement with the receiving surface, so an occluder that moved
//      across the reprojection cannot pull its (no longer visible)
//      history along, and a failed weight-sum support floor rejects the
//      history as a disocclusion.
//   The SAME-DEPTH GHOST cure (step 6 of the original design) lives in the
//   per-effect STORE pass, not here: the depth-rejected resample above
//   cannot see color changes, so a same-depth surface whose payload
//   genuinely changed would otherwise smear its stale payload for roughly
//   1/(1 - History Weight) frames. The store clamps the payload into its
//   own neighborhood box (padded range, or variance moments) through
//   EFX_RT_TemporalStoreClamp below BEFORE it enters the history - the
//   standard TAA clamp form, and the only legal placement (the estimate
//   pass renders into the payload texture, so it cannot sample it; the
//   store pass reads the payload and writes the history, which is the
//   documented pass split).
//
// Returns float4(rgb = the validated history payload, a = the FINAL feedback
// factor in [0,1] - the caller's History Weight ceiling scaled by the
// resample support and, when enabled, the adaptive-feedback and
// motion-distance decay modulations below); callers blend with
// lerp(currentEstimate, history.rgb, history.a), so a rejected history
// degrades to the current-frame estimate. All fetches are tex2Dlod-based
// (the shared no-implicit-derivative policy).
float4 EFX_RT_TemporalHistory(float2 uv, float receiverDepth,
                              sampler2D historyPoint,
                              float4 motion, float frameCount,
                              float confidenceThreshold,
                              bool tagInGreen,
                              bool unitIntervalPayload,
                              float3 currentPayload,
                              float historyWeight,
                              float adaptGain,
                              float motionDecayGain,
                              float catmullStrength)
{
    float4 result = float4(0.0, 0.0, 0.0, 0.0);
    if (frameCount <= 0)
        return result;
    if (!EFX_Motion_IsValid(motion))
        return result;
    if (confidenceThreshold >= 0.0 && EFX_Motion_Confidence(motion) < confidenceThreshold)
        return result;
    float2 previousUV = EFX_Motion_PreviousUV(uv, motion);
    float2 halfTexel = ReShade::PixelSize * 0.5;
    if (previousUV.x < halfTexel.x || previousUV.y < halfTexel.y ||
        previousUV.x > 1.0 - halfTexel.x || previousUV.y > 1.0 - halfTexel.y)
        return result;
    // Depth-rejected bilinear resample around the reprojected location.
    // The four taps sit on exact texel centers, so the point fetches return
    // the texels themselves and the manual weights reproduce bilinear
    // filtering with per-tap rejection.
    float2 frameSize = float2(BUFFER_WIDTH, BUFFER_HEIGHT);
    float2 texelUV = previousUV * frameSize - 0.5;
    float2 lowerTexel = (floor(texelUV) + 0.5) / frameSize;
    float2 fracPart = frac(texelUV);
    float2 texelStep = ReShade::PixelSize;
    float2 uv00 = EFX_ClampUV(lowerTexel);
    float2 uv10 = EFX_ClampUV(lowerTexel + float2(texelStep.x, 0.0));
    float2 uv01 = EFX_ClampUV(lowerTexel + float2(0.0, texelStep.y));
    float2 uv11 = EFX_ClampUV(lowerTexel + texelStep);
    float4 c00 = tex2Dlod(historyPoint, float4(uv00, 0.0, 0.0));
    float4 c10 = tex2Dlod(historyPoint, float4(uv10, 0.0, 0.0));
    float4 c01 = tex2Dlod(historyPoint, float4(uv01, 0.0, 0.0));
    float4 c11 = tex2Dlod(historyPoint, float4(uv11, 0.0, 0.0));
    // History freshness: every texel of the store carries the frame tag of
    // the frame that wrote it, so one tap's tag validates the whole store.
    // RGBA16F layouts carry the tag in alpha; the RG16F AO layout carries it
    // in green (its alpha is the sampler's constant 1.0 fill).
    float expectedTag = EFX_FrameTag(EFX_PreviousFrameIndex((int)frameCount));
    if (abs((tagInGreen ? c00.g : c00.a) - expectedTag) >= 0.25)
        return result;
    // Per-tap depth agreement with the receiving surface (relative form, so
    // the rejection is scale-invariant across the depth range).
    float depthScale = max(receiverDepth, 1.0e-3);
    float4 tapDepths = float4(EFX_SampleDepth(uv00), EFX_SampleDepth(uv10),
                              EFX_SampleDepth(uv01), EFX_SampleDepth(uv11));
    float4 weights = float4((1.0 - fracPart.x) * (1.0 - fracPart.y),
                            fracPart.x * (1.0 - fracPart.y),
                            (1.0 - fracPart.x) * fracPart.y,
                            fracPart.x * fracPart.y)
        * exp2(-abs(tapDepths - receiverDepth) / depthScale * EFX_RT_TEMPORAL_DEPTH_REJECTION);
    float weightSum = dot(weights, 1.0);
    // Negated comparison: `(weightSum < min)` is false for a NaN sum and
    // would let NaN history weights flow into the feedback path; the
    // `!(x >= min)` form rejects NaN as well (SM3-safe, no intrinsic).
    if (!(weightSum >= EFX_RT_TEMPORAL_MIN_SUPPORT))
        return result;
    float3 history = (c00.rgb * weights.x + c10.rgb * weights.y
                    + c01.rgb * weights.z + c11.rgb * weights.w) / weightSum;
    // History data-valid flooring (the stochastic lineage):
    // guard against the degenerate zero-history case (numerical error, empty
    // store) so the caller's lerp never blends toward exactly zero. The
    // EFX_EPSILON floor is below any visible banding threshold and is a no-op
    // on any stable-history pixel (stable history is always >> EFX_EPSILON).
    // ONLY the unit-interval payload layout (ambient occlusion's [0,1]
    // occlusion) applies it: SSGI's extended-range radiance has legitimate
    // values above 1.0 that the floor would clamp away (bright indirect
    // bounce would flatten toward black history).
    if (unitIntervalPayload)
        history = max(history, EFX_EPSILON.xxx);
    // Catmull-Rom history sharpening (the adaptive-thickness lineages' Catmull-Rom history
    // sampling, applied as a 0-extra-fetch Laplacian sharpen on the existing
    // 4-tap bilinear resample): sharpens the reprojected history toward the
    // weighted center and away from the unweighted corner average, reducing
    // the temporal blur cascade on high-feedback configurations. The 4 corner
    // samples are already fetched and depth-rejected above, so this adds zero
    // extra texture fetches. 0 (the default) is bit-identical to bilinear.
    if (catmullStrength > 0.0)
    {
        float3 cornerAvg = (c00.rgb + c10.rgb + c01.rgb + c11.rgb) * 0.25;
        // The unit-interval layout keeps its saturate so the Laplacian
        // overshoot can never leave the [0,1] occlusion domain; the
        // radiance/contrast layouts keep their documented extended/signed
        // domains (their own documented clamps govern, not this stage).
        history = unitIntervalPayload
            ? saturate(history + catmullStrength * (history - cornerAvg))
            : history + catmullStrength * (history - cornerAvg);
    }
    // Feedback model: the caller's History Weight is the ceiling; every
    // modulation below only ever decreases the blend (never amplifies past
    // the user's ghosting bound):
    //   - the resample support (the depth-rejected weight sum) scales the
    //     ceiling exactly as the round-2 contract did;
    //   - adaptive feedback (the variance-moments GI lineage): the max-component
    //     divergence between the validated history and the in-register
    //     current-frame estimate drops the feedback toward 80% of the
    //     ceiling, so a genuinely changing payload re-converges faster
    //     without giving up the noise resolution of the ceiling. The
    //     divergence is a zero-fetch signal (the estimate is already in
    //     register); the scalar RG16F layout compares the payload channel
    //     only, because its green channel carries the frame tag rather
    //     than payload data;
    //   - motion-distance decay (the uber-RT lineage): a reprojection
    //     that moves the fetch far across the frame decays the feedback to
    //     zero, cutting the smear a noisy vector leaves on fast pans.
    // With adaptGain == 0 and motionDecayGain == 0 the product reduces to
    // the exact round-2 form HistoryWeight * saturate(weightSum) - the
    // shipped default is bit-identical to that baseline.
    float feedback = historyWeight * saturate(weightSum);
    if (adaptGain > 0.0)
    {
        float divergence = tagInGreen
            ? abs(history.r - currentPayload.r)
            : max(abs(history.r - currentPayload.r),
                  max(abs(history.g - currentPayload.g), abs(history.b - currentPayload.b)));
        feedback *= lerp(EFX_RT_TEMPORAL_ADAPT_DROP, 1.0,
                         saturate(1.0 - divergence * EFX_RT_TEMPORAL_ADAPT_GAIN * adaptGain));
    }
    if (motionDecayGain > 0.0)
    {
        // Reprojection distance in pixels: the canonical PreviousUV delta
        // convention (uv + motion.rg) scaled by the frame size. The scaling
        // rides INSIDE the length so the result stays a scalar (an implicit
        // vector truncation would feed the scalar feedback).
        float motionPixels = length(motion.rg * float2(BUFFER_WIDTH, BUFFER_HEIGHT));
        feedback *= 1.0 - saturate(motionPixels / EFX_RT_TEMPORAL_MOTION_PIXELS) * motionDecayGain;
    }
    return float4(history, saturate(feedback));
}

// Same-depth ghost clamp of the temporal store (the shared math of the
// per-effect StoreHistory passes): confines the payload entering the
// history into its own 3x3 neighborhood box. The depth-rejected history
// resample cannot see color changes, so a same-depth surface whose payload
// genuinely changed (a moved light, a reflection that turned from bright to
// dark) would otherwise keep reprojecting its stale payload for roughly
// 1/(1 - History Weight) frames - the classic same-depth ghost the
// neighborhood clamp is the standard cure for (the YCoCg AABB clip of the
// stochastic-SSR/GI TAA lineage). Clamping at STORE time is both the
// standard form (the accumulated result is confined to its current
// neighborhood before it becomes history) and the only legal one (the
// estimate pass renders into the payload texture, so it cannot sample it;
// the store pass reads the payload and writes the history).
//
// Three clamp modes share the same nine fetches (selected by the per-effect
// "History Clamp" control, default Padded Range):
//   - Padded Range (clampMode 0): the eight-NEIGHBOUR [min, max] box (the
//     center tap is excluded - the store passes read the payload from the
//     same texel the box samples, so a center-inclusive box contained the
//     payload and clamped nothing) widened by 25% of the range per side;
//   - Variance Moments (clampMode 1, the variance-moments GI lineage): the
//     mean -/+ gamma * sigma box, which a one-tap firefly can no longer
//     inflate by its full delta;
//   - YCoCg Variance (clampMode 2, the stochastic-SSR/GI TAA lineage): the
//     same moments box computed in YCoCg (the shared EFX_RT_RGBtoYCoCg
//     helpers), where luma and chroma separate - the chroma channels (where
//     color ghosts are most visible) clamp tightly while the luma channel
//     (where the payload signal lives) keeps its full statistical range, so
//     colored ghost trails suppress harder than the RGB box at the same
//     nine neighborhood fetches. Meaningful only for RGB payloads: the
//     Ambient Occlusion history is a scalar occlusion (YCoCg of a scalar
//     degenerates to the plain variance box, Co = Cg = 0), so that effect's
//     selector deliberately keeps the two-box contract and does not expose
//     the redundant third mode.
// Quality scales the clamp for free: a higher ray count tightens the
// payload neighborhood, so the clamp engages harder exactly where the
// estimate is already cleaner. Callers gate the call on their temporal
// implementation being active - non-temporal configurations store the
// default verbatim form (they never read the history back, so the clamp
// would be dead cost) - with one documented exception: effects whose
// history doubles as a cross-effect bus (the Reflection radiance history
// the GI multi-bounce reads) keep the clamp unconditional, because the bus
// payload is consumed by other effects regardless of the writer's own
// temporal configuration. All fetches are tex2Dlod-based (the shared
// no-implicit-derivative policy). For the AO layout the neighborhood's
// green channel carries the region factor - its range is irrelevant because
// the AO caller clamps the scalar occlusion through the .r component.
float3 EFX_RT_TemporalStoreClamp(float3 payload, float2 uv, sampler2D payloadPoint, int clampMode)
{
    float3 nmin = float3(1.0e9, 1.0e9, 1.0e9);
    float3 nmax = float3(-1.0e9, -1.0e9, -1.0e9);
    float3 moment1 = 0.0.xxx;
    float3 moment2 = 0.0.xxx;
    // The YCoCg moments ride the same nine fetches behind the uniform
    // clampMode branch: at the default modes the conversions never execute
    // (bit-identical to the default loop), and in mode 2 they add two
    // fused multiply-adds per tap - no extra samples.
    float3 yccMoment1 = 0.0.xxx;
    float3 yccMoment2 = 0.0.xxx;
    [unroll] for (int clampTap = 0; clampTap < 9; ++clampTap)
    {
        float3 payloadTap = tex2Dlod(payloadPoint, float4(EFX_ClampUV(uv + EFX_RT_TEMPORAL_CLAMP_OFFSETS[clampTap] * ReShade::PixelSize), 0.0, 0.0)).rgb;
        // Mode-gated accumulation: every mode consumes only its own
        // statistics (padded range needs the min/max box, the two moments
        // modes need their moments), so the uniform-coherent branch skips
        // the other mode's arithmetic per tap (bit-identical output in
        // every mode - the skipped accumulators were dead values there).
        if (clampMode <= 0)
        {
            // The padded-range box excludes the center tap (index 4): the
            // store passes read the payload from the SAME texel of the SAME
            // texture the box is sampled from, so a center-inclusive box
            // always contained the payload (nmin <= payload <= nmax) and the
            // clamp was a mathematical identity - the eight-neighbour box is
            // the actual neighborhood bound (the padding supplies the
            // tolerance). The two moments modes keep all nine taps.
            if (clampTap != 4)
            {
                nmin = min(nmin, payloadTap);
                nmax = max(nmax, payloadTap);
            }
        }
        else if (clampMode == 1)
        {
            // The variance moments ride the same nine fetches: two fused
            // multiply-adds per tap, no extra samples.
            moment1 += payloadTap;
            moment2 += payloadTap * payloadTap;
        }
        else
        {
            float3 yccTap = EFX_RT_RGBtoYCoCg(payloadTap);
            yccMoment1 += yccTap;
            yccMoment2 += yccTap * yccTap;
        }
    }
    if (clampMode >= 2)
    {
        // YCoCg variance mode (the stochastic-SSR/GI TAA lineage): the same
        // guarded moments box in YCoCg. The chroma channels carry almost no
        // neighborhood variance on a stable surface, so their gamma * sigma
        // box is far tighter than an RGB channel box would be - a stale
        // colored payload cannot survive it - while the luma channel keeps
        // the same statistical range the RGB box gave it (the luma signal
        // is where legitimate payload change lives, so over-clamping it
        // would soften real convergence). The payload converts, clamps and
        // converts back; the round trip is exact in float.
        float3 muY = yccMoment1 * (1.0 / 9.0);
        float3 sigmaY = sqrt(max(yccMoment2 * (1.0 / 9.0) - muY * muY, 0.0));
        float3 relaxY = EFX_RT_TEMPORAL_MOMENT_RELAX * abs(muY);
        float3 yccPayload = EFX_RT_RGBtoYCoCg(payload);
        yccPayload = clamp(yccPayload, muY - (EFX_RT_TEMPORAL_MOMENT_GAMMA * sigmaY + relaxY),
                                       muY + (EFX_RT_TEMPORAL_MOMENT_GAMMA * sigmaY + relaxY));
        return EFX_RT_YCoCgtoRGB(yccPayload);
    }
    float3 clampLo, clampHi;
    if (clampMode == 1)
    {
        // Variance-moments mode (the variance-moments GI lineage): the box becomes
        // mean -/+ gamma * sigma, relaxed by a scale-free fraction of the
        // mean. A one-tap firefly inflates the min/max box by its full
        // delta but moves the moments box only by delta/9 * gamma, so a
        // single hot estimate can no longer legitimize its own history
        // spike. sqrt of the clamped moment residual guards the
        // floating-point negative (the same guard the depth-damped RT lineage and the adaptive-thickness reference use).
        float3 mu = moment1 * (1.0 / 9.0);
        float3 sigma = sqrt(max(moment2 * (1.0 / 9.0) - mu * mu, 0.0));
        float3 relax = EFX_RT_TEMPORAL_MOMENT_RELAX * abs(mu);
        clampLo = mu - (EFX_RT_TEMPORAL_MOMENT_GAMMA * sigma + relax);
        clampHi = mu + (EFX_RT_TEMPORAL_MOMENT_GAMMA * sigma + relax);
    }
    else
    {
        // Padded-range mode (the default): the classic [min, max] box
        // widened by 25% of the range per side - the behavior every
        // baseline was recorded with.
        float3 clampPad = (nmax - nmin) * EFX_RT_TEMPORAL_CLAMP_PAD;
        clampLo = nmin - clampPad;
        clampHi = nmax + clampPad;
    }
    return clamp(payload, clampLo, clampHi);
}

// ===========================================================================
// Tier 1 cross-cutting foundations (shared ray/screen-space cores).
//
// The RayTracing-side members of the Tier 1 foundation set: the screen-space
// shadow march, the blue-noise rank/offset decorrelation, the bent-normal
// specular occlusion and the radial light-shaft occlusion. The Common-side
// members (the edge-aware upsample, the film-grain core, the neighborhood
// moments + guided filter and the exposure-metering core) live in
// EchelonFX_Common.fxh; the motion-consumer extensions live in
// EchelonFX_Motion.fxh. Together they are the shared machinery the Tier 2
// per-effect upgrades consume.
//
// contract-required: every function in this block is pinned Core API with
// zero shader-side callers at this tier - the Tier 2 per-effect work wires
// each core behind its own opt-in control (default = the shipped
// behavior), exactly as the Platform.fxh capability gates await their
// compute/storage consumers. The contract gate outranks dead-code pruning:
// a silent removal fails the source-contract validation instead of shipping.
//
// All helpers reuse the header's established conventions: the view-space
// reconstruction (EFX_RT_ViewPos / EFX_RT_ViewToUV / EFX_RT_TangentPair, the
// normalized-depth space whose z is the ReShade linearized depth), the
// EFX_SampleDepth linearized-depth fetch, tex2Dlod-only sampling, [loop]
// marches with positive guard forms, and divisions guarded with
// max(denominator, EFX_EPSILON).
// ===========================================================================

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

// --- Screen-space shadow march ---------------------------------------------------
//
// The shared short-ray shadow march (the SIGMA/RTGI screen-space-shadow
// lineage, written for this suite): the receiver marches toward the light in
// VIEW space through the header's shared reconstruction, so the per-step
// test compares the sampled scene depth against the ray's own depth at that
// step (the accurate form - a blocker is anything between the ray point and
// the camera) instead of a screen-space depth shell. Both resolved outputs
// ride one march:
//   - binaryOcclusion: the blocked-step fraction in [0,1] - the deterministic
//     hard-shadow term (jitterPhase 0 and penumbraSpan 1 give the stable
//     baseline; the blocked fraction over a jittered kernel smooths the
//     banding a single-threshold test would show);
//   - softTransmittance: the product of the per-step partial transmittance -
//     each blocked step multiplies the remaining light by (1 - penetration x
//     influence), where influence fades along the march by penumbraSpan (the
//     documented penumbra-widening form: blockers farther from the receiver
//     shade less, penumbraSpan 0 keeps full influence for the whole march,
//     penumbraSpan 1 fades influence linearly to the ray's end).
// lightDirection is a VIEW-space direction toward the light (the header's
// space: +x right, +y up, +z away from the camera); rayLength is in the same
// normalized-depth view-z units the other marches use; jitterPhase in [0,1)
// offsets the stride sampling (pass the wrapped EFX_RT_FrameIndex phase for
// temporal jitter, 0 for the stable form). The march exits the frame bounds
// with its accumulated evidence (out-of-bounds geometry is unknowable, so
// the accumulated transmittance stands - the same policy EFX_RT_MarchView
// applies to its bounds break).
// contract-required: Tier 1 pinned Core API - the Tier 2 shadowing effects
// consume this; removal would silently break the planned opt-in wiring.
void EFX_RT_ScreenShadowMarch(float2 uv, float receiverDepth, float3 lightDirection,
                              float rayLength, int steps, float thicknessZ,
                              float tanV, float tanH, float jitterPhase,
                              float penumbraSpan,
                              out float binaryOcclusion, out float softTransmittance)
{
    binaryOcclusion = 0.0;
    softTransmittance = 1.0;
    if (steps <= 0 || rayLength <= 0.0)
        return;
    float dirLen2 = dot(lightDirection, lightDirection);
    if (dirLen2 <= EFX_EPSILON)
        return;
    float3 direction = lightDirection * rsqrt(dirLen2);
    float3 origin = EFX_RT_ViewPos(uv, receiverDepth, tanV, tanH);
    float2 px = ReShade::PixelSize;
    float stepCount = (float)steps;
    int blockedCount = 0;
    [loop] for (int i = 1; i <= steps; ++i)
    {
        float t = ((float)i - jitterPhase) / stepCount;
        t = min(max(t, 1.0 / stepCount), 1.0);
        float3 rayPos = origin + direction * (rayLength * t);
        if (rayPos.z <= 1.0e-4)
            break; // the ray left the camera plane
        float2 marchUV = EFX_RT_ViewToUV(rayPos, tanV, tanH);
        if (marchUV.x <= px.x * 0.5 || marchUV.y <= px.y * 0.5 || marchUV.x >= 1.0 - px.x * 0.5 || marchUV.y >= 1.0 - px.y * 0.5)
            break; // out-of-frame: the accumulated evidence stands
        float sceneZ = EFX_SampleDepth(marchUV);
        float penetration = EFX_RT_ShellBlocker(rayPos.z, sceneZ, thicknessZ);
        if (penetration > 0.0)
        {
            blockedCount++;
            float influence = (penumbraSpan > 0.0)
                ? saturate(1.0 - t / max(penumbraSpan, EFX_EPSILON))
                : 1.0;
            softTransmittance *= 1.0 - saturate(penetration * influence);
        }
    }
    binaryOcclusion = (float)blockedCount / stepCount;
}

// --- Blue-noise rank/offset decorrelation ----------------------------------------
//
// The per-pixel rank/offset form of the Jimenez/Drobot next-generation
// post-processing lineage, sourced from the suite's own shared 64x64
// high-pass-ranked dither tile (the same tile the Temporal Jitter pattern 1
// and the Debanding & Dithering Blue Noise mode point-sample): two point
// fetches at spatially shifted tile positions give per-pixel rank + offset,
// and the frame phase rotates both shifts so the pair decorrelates over
// time as well. The shifts use the two equidistribution increments this
// header already documents (the golden-ratio conjugate and the R2 plastic
// constant), so no pixel family shares both values at once and no frame
// phase repeats within the wrap period.
// contract-required: Tier 1 pinned Core API - the Tier 2 stochastic effects
// consume this; removal would silently break the planned opt-in wiring.
static const float EFX_RT_BN_PLASTIC = 0.7548776662; // the R2 plastic constant EFX_RT_SampleXi uses

// The rank/offset pair fetch itself: two point fetches of the shared tile
// at the phase-rotated shifts (see the block above for the lineage and the
// shift law).
// contract-required: Tier 1 pinned Core API - the Tier 2 stochastic effects
// consume this; removal would silently break the planned opt-in wiring.
void EFX_RT_BNRankOffset(float2 pixelPos, float framePhase, out float rank, out float offset)
{
    float2 tileUV = EFX_BlueNoiseTileUV(pixelPos);
    float2 shiftA = tileUV + (EFX_RT_GOLDEN_RATIO * framePhase) / 64.0;
    float2 shiftB = tileUV + (EFX_RT_BN_PLASTIC * framePhase) / 64.0;
    rank = tex2Dlod(EFX_BlueNoiseSampler, float4(frac(shiftA), 0.0, 0.0)).r;
    offset = tex2Dlod(EFX_BlueNoiseSampler, float4(frac(shiftB), 0.0, 0.0)).r;
}

// The stratified per-sample sequence the rank/offset pair parameterizes:
// sample sampleIndex of sampleCount draws frac(rank + offset + i/count) -
// each sample occupies one stratum of 1/count, the rank rotates the stratum
// assignment per pixel (blue-noise spatially), and the offset shifts the
// whole sequence per pixel, so spatial neighbors decorrelate in both stratum
// order and phase while the sequence stays stratified for temporal
// accumulation. sampleCount floors at 1 (a division guard, not a behavior
// branch).
// contract-required: Tier 1 pinned Core API - the Tier 2 stochastic effects
// consume this; removal would silently break the planned opt-in wiring.
float EFX_RT_BNSample(float rank, float offset, int sampleIndex, int sampleCount)
{
    float count = max((float)sampleCount, 1.0);
    return frac(rank + offset + (float)sampleIndex / count);
}

// --- Bent-normal specular occlusion ------------------------------------------------
//
// The bent-cone specular occlusion form (the Horvath 2015 bent-normal
// visibility model): the bent normal defines a visibility cone whose half
// angle is fit to the GGX lobe's width (alpha = perceptual roughness
// squared, cos(theta_u) = 1 - alpha); the visible fraction of the lobe is
//
//     SO = cosAv / (cosAv + tan(theta_u) * sinAv)
//
// with cosAv the cosine between the view direction (toward the camera, the
// header's normal convention) and the bent normal. The energy law is exact
// at the poles: a mirror lobe (roughness 0, theta_u = 0) keeps full energy
// whatever the bent normal, a fully rough lobe (alpha = 1) occludes
// completely, and a bent normal pointing away from the view clamps to zero
// (the hemisphere fold). This is the occlusion term the Tier 2 energy-
// compensation work multiplies the Reflections composite and the GI's
// specular evidence with (the bent-normal bus EFX_RT_BentNormalSample
// supplies the bent normal).
// contract-required: Tier 1 pinned Core API - the Tier 2 energy-compensation
// stages consume this; removal would silently break the planned opt-in wiring.
float EFX_RT_SpecularOcclusion(float3 viewDirection, float3 bentNormal, float roughness)
{
    float cosAv = saturate(dot(viewDirection, bentNormal));
    float sinAv = sqrt(max(1.0 - cosAv * cosAv, 0.0));
    float alpha = saturate(roughness * roughness);
    float coneCos = 1.0 - alpha;
    float tanThetaU = (coneCos > 1.0e-4)
        ? sqrt(max(1.0 - coneCos * coneCos, 0.0)) / coneCos
        : 1.0e4; // the fully rough lobe's cone tangent saturates the occlusion
    return saturate(cosAv / (cosAv + tanThetaU * sinAv + EFX_EPSILON));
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
                                                 float3 scatterGate)
{
    EFX_RT_VolumetricMarch m;
    m.light = 0.0.xxx;
    m.transmittance = 1.0;
    m.occlusion = 0.0;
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
    [unroll]
    for (int j = 1; j <= EFX_RT_VOLUMETRIC_MAX_STEPS; ++j)
    {
        if (j <= stepCount)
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
                // former form never attenuated a step by the medium in front
                // of it, so the collected light scaled with the step count
                // (1.8x too bright at 8 steps through optical depth 2, 2.3x
                // in the continuum limit).
                const float Tmid = m.transmittance * sqrt(stepT);
                m.transmittance *= stepT;
                m.light += sceneColor * scatterGate * (1.0 - blocker) * Tmid * (fNext - fPrev);
            }
            blockedSum += blocker;
            fPrev = fNext;
        }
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
                                                  float albedo, float tanV, float tanH)
{
    EFX_RT_VolumetricPT m;
    m.light = 0.0.xxx;
    m.transmittance = 1.0;
    m.occlusion = 0.0;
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
    [unroll]
    for (int j = 1; j <= EFX_RT_VOLUMETRIC_MAX_STEPS; ++j)
    {
        if (j <= stepCount)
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
                // scattering angle, and the former saturate() form killed the
                // backscattering lobe entirely).
                m.light += sceneColor * scatterGate * (1.0 - blocker) * Tmid * (fNext - fPrev);
                // The probabilistic scattering event (Russian roulette on the
                // single-scattering albedo scaled by the step's share of the
                // optical depth - dense steps scatter more): at most the
                // bounded bounce budget of secondary segments per ray. The
                // unbiased continuation divides the contribution by the event
                // probability (the Russian-roulette compensation - the former
                // form counted the albedo twice, in the event probability AND
                // the weight, with no compensation, biasing the ladder low by
                // an albedo-squared factor).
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
                        // stream (the former form reused the event-test random
                        // for the HG cosine, correlating the sampled direction
                        // with the scatter range).
                        phaseStream += 0.6180339887;
                        const float2 xiDir = EFX_RT_SampleXi(phaseStream * 57.31, j + 17);
                        const float3 bounceDir = EFX_RT_HGSampleDirection(xiDir, propagateDir, asymmetry);
                        // The secondary direction lives in the same pixel
                        // space (y down) as the primary propagation, so its xy
                        // components project DIRECTLY onto a screen-space step
                        // (plain pixel strides - the former form applied the
                        // view-space y-flip and a tangent-pair scaling to a
                        // pixel-space direction, mirroring the secondary
                        // segment's vertical component against the primary
                        // ray).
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
            blockedSum += blocker;
            fPrev = fNext;
        }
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
                                                  float tanV, float tanH)
{
    // The screen-space half: the shared march (uniform-stride reference for
    // the hybrid - the analytic term already front-loads the near field, so
    // the march keeps the unbiased coverage).
    EFX_RT_VolumetricMarch march = EFX_RT_VolumetricMarchRay(uv, receiverDepth, anchorUV,
                                                             steps, strideMode, opticalDepth,
                                                             jitterPhase, thickness, scatterGate);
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
