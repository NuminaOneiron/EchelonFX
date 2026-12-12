/*===============================================================================

 _____     _          _             _______  __
| ____|___| |__   ___| | ___  _ __ |  ___\ \/ /
|  _| / __| '_ \ / _ \ |/ _ \ | '_ \| |_   \  /
| |__| (__| | | |  __/ | (_) | | | | _|  /  \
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

EchelonFX | Volumetric Fog Core

Fog-only closed-form Beer-Lambert extinction and layered ambient-light gather
helpers. These implementations are parsed only by Volumetric Fog.

===============================================================================*/



#pragma once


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
