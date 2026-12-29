/*===============================================================================

 _____     _          _             _______  __
| ____|___| |__   ___| | ___  _ __ |  ___\ \/ /
|  _| / __| '_ \ / _ \ |/ _ \| '_ \| |_   \  /
| |__| (__| | | |  __/ | (_) | | | |  _|  /  \
|_____\___|_| |_|\___/|_|\___/|_| |_|_|   /_/\_\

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

EchelonFX | Volumetric Core

Shared volumetric math, luminance and lighting primitives. Scene chroma,
luminance-preserving color adaptation and color-preset resolution live in
EchelonFX_SceneColor.fxh, which is included here for volumetric consumers.
Effect-specific dust, fog and surface-response implementations are isolated in
optional headers.

===============================================================================*/


#pragma once
#include "EchelonFX_Common.fxh"
#include "EchelonFX_SceneColor.fxh"

// Shared volumetric particle subsystems.
//
// These stateless helpers provide reusable depth, scene-lighting, luminance,
// and color calculations. Effects retain their own controls and tuning while
// common volumetric mathematics stays centralized. Dust-specific particle and wind code, Fog-specific
// extinction and layered ambient code, and the Virtual Lights surface-response
// helper are imported from their focused optional headers.
//
// The view-space contract (EFX_RT_TangentPair / EFX_RT_ViewPos /
// EFX_RT_ViewToUV) and the centralized Positioning Space subsystem built on
// it (the EFX_Spatial_ family: the three-space selector, the world-anchored
// motion compensation and the bounded anchor integration) live in
// EchelonFX_RayTracing.fxh; effect files include both headers and call
// EFX_RT_* / EFX_Spatial_* directly for view-space reconstruction and
// positioning.
//
// Production features:
//   - Noise / hashing   - shared 3D value noise; Dust owns FBM and domain warp.
//   - Luminance         - tone-mapped luma + scene-luminance adaptation.
//   - Lighting          - brightness gate, light response, HG phase.
//   - Depth             - shared depth-anchored phase.
//   - Color             - shared ambient ring, scattering tint and
//     atmospheric tint. Scene chroma, color adaptation and preset resolution
//     are single-sourced in EchelonFX_SceneColor.fxh.
//   - Optional modules  - Dust particle/wind/transmittance helpers, Fog's
//     closed-form extinction and layered ambient helpers, and Virtual Lights'
//     surface-response helper are compiled only by their consuming effects.
//   - World-space       - centralized Positioning Space subsystem (the
//     EFX_Spatial_ family in EchelonFX_RayTracingSpatial.fxh): three-space
//     selection, world-anchored motion compensation, frame-tag/epoch freshness,
//     sub-pixel ease-in, far-field damping and bounded anchor integration.
//
// Every helper follows the same fxc-safe policy the rest of the suite
// enforces: tex2Dlod-only fetches, [loop]-bounded variable counts, positive
// if-guards instead of dynamic continues, every division guarded with
// max(denominator, EFX_EPSILON).
// ===========================================================================

// Noise and ambient sampling live in EchelonFX_VolumetricNoiseColor.fxh.

// Hash31: 1D -> scalar hash in [0,1).


// ValueNoise3: trilinear-blended 3D value noise in [0,1).


// --- Luminance subsystem ------------------------------------------------------

// Tone-mapped luma from a raw linear-luma sample (Reinhard-style curve).
float EFX_VCore_ToneMappedLuma(float luma)
{
    return luma / (luma + 1.0);
}

// Scene luminance adaptation factor in [0, ~1.15].
// strength: the per-effect Scene Luminance Adaptation slider in [0,1].
float EFX_VCore_SceneLumaAdapt(float toneMappedLuma, float strength)
{
    return lerp(1.0, toneMappedLuma + 0.15, saturate(strength));
}

// --- Lighting subsystem -------------------------------------------------------

// BrightnessGate: scene pixels above the threshold illuminate the dust.
float EFX_VCore_BrightnessGate(float toneMappedLuma, float threshold)
{
    return smoothstep(threshold, threshold + 0.25, toneMappedLuma);
}

// Contrast-shape a normalized scene-light response around its midpoint.
// 1.0 is an exact no-op; values below 1 flatten the response, while values
// above 1 separate dim and bright regions more aggressively. This operates
// on the additional lighting response, never on the original scene color.
float EFX_VCore_ContrastResponse(float response, float contrast)
{
    const float c = clamp(contrast, 0.25, 2.0);
    float result = saturate((response - 0.5) * c + 0.5);
    if (c == 1.0)
        result = response;
    return result;
}

// Extended lighting-gate shaping shared by Virtual Lights, Volumetric Fog
// and both Volumetric Dust elements.
//
// curveMode: 0 = exact legacy linear gate, 1 = cubic smooth S-curve,
//            2 = rational S-curve.
// pivotOffset: moves the existing 0.5 contrast pivot; zero preserves it.
// shadowToe: lifts the lower half while preserving black and midpoint.
// highlightShoulder: compresses the upper half while preserving midpoint/white.
//
// Neutral UI values use the original function result exactly and return
// before executing any advanced curve mathematics.
float EFX_VCore_AdvancedContrastResponse(
    float response, float contrast, int curveMode,
    float pivotOffset, float shadowToe, float highlightShoulder)
{
    const float legacy = EFX_VCore_ContrastResponse(response, contrast);
    const float pivotDelta = clamp(pivotOffset, -0.25, 0.25);
    const float toe = saturate(shadowToe);
    const float shoulder = saturate(highlightShoulder);
    float result = legacy;

    if (!(curveMode == 0 && pivotDelta == 0.0 && toe == 0.0 && shoulder == 0.0))
    {
        const float pivot = clamp(0.5 + pivotDelta, 0.05, 0.95);
        float shaped = saturate((response - pivot) * clamp(contrast, 0.25, 2.0) + pivot);

        if (curveMode == 1)
            shaped = shaped * shaped * (3.0 - 2.0 * shaped);
        else if (curveMode == 2)
        {
            const float oneMinusResponse = 1.0 - shaped;
            const float numerator = shaped * shaped;
            shaped = numerator / max(
                numerator + oneMinusResponse * oneMinusResponse, EFX_EPSILON);
        }

        const float lower = min(shaped * 2.0, 1.0);
        const float liftedLower = 0.5 * (
            lower + 0.5 * toe * lower * (1.0 - lower));
        shaped = lerp(shaped, liftedLower,
            toe * (1.0 - step(0.5, shaped)));

        const float upper = max((shaped - 0.5) * 2.0, 0.0);
        const float compressedUpper = upper / max(
            1.0 + 2.0 * shoulder * upper * (1.0 - upper),
            EFX_EPSILON);
        const float shoulderResult = 0.5 + 0.5 * compressedUpper;
        shaped = lerp(shaped, shoulderResult,
            shoulder * step(0.5, shaped));
        result = saturate(shaped);
    }
    return result;
}

// Henyey-Greenstein phase function value (unbounded — the caller weights it).
float EFX_VCore_HGPhase(float cosTheta, float asymmetry)
{
    float a2 = asymmetry * asymmetry;
    float denom = 1.0 + a2 - 2.0 * asymmetry * cosTheta;
    return (1.0 - a2) / pow(abs(max(denom, EFX_EPSILON)), 1.5);
}

// HG-modulated light response: multiplies the response by the HG phase
// (scaled by 0.25 so the phase modulates rather than dominates).
float EFX_VCore_HGLightResponse(float luma, float response, float asymmetry)
{
    float result = response;
    if (!(abs(asymmetry) <= 0.0))
    {
        // Preserve the signed cosine domain so back-scattering remains
        // reachable for dim scene values.
        const float cosTheta = clamp(luma * 2.0 - 1.0, -1.0, 1.0);
        const float hg = EFX_VCore_HGPhase(cosTheta, asymmetry);
        // Bounded phase gain (the same bound the dust motes apply): the
        // luminance proxy carries no physical angle, so the lobe is kept
        // between a quarter and three times the response instead of the
        // unbounded forward-lobe peak.
        result = response * lerp(1.0, clamp(hg * 0.25, 0.25, 3.0), saturate(abs(asymmetry)));
    }
    return result;
}

// Depth-anchored phase and per-system light response live in EchelonFX_VolumetricDepthLight.fxh.


// --- Color subsystem ----------------------------------------------------------

// Luminance-driven scattering tint (the canonical shared form; Dust,
// Fog and Virtual Lights route through it). Translates every RGB channel so
// the unclamped Rec.709 luminance moves to the local light scalar while the
// source color's channel offsets about its luminance are retained. The final
// [0,1] clamp keeps the color bounded and can alter luminance near gamut edges.
// light: the local scene-light luminance that drives the tint's brightness.
// response: the consumer's scattering-tint blend in [0,1].
float3 EFX_VCore_ScatteringTint(float3 color, float light, float response)
{
    // Translate the source channels around their Rec.709 luminance so
    // the pre-clamp output luminance equals the local scene-light scalar.
    // The explicit clamp below bounds the color and may clip gamut extremes.
    const float luminance = EFX_Luma(color);
    const float3 tinted = saturate(color - luminance.xxx + light.xxx);
    return lerp(color, tinted, saturate(response));
}

// Aerial-perspective color drift (the shared atmospheric color law): as the
// depth coordinate grows, the color drifts toward the shared aerial palette
// (a cool, desaturated morning-haze tone) - the COLOR response of aerial
// perspective, independent of any density/extinction shaping (the consumers'
// Atmospheric Perspective intensity controls). The response builds from the
// mid-depth (0.15) toward the far plane (1.0) through a smoothstep, so near
// fields keep their palette and only the distant medium carries the
// atmospheric read. Luma-preserving: the palette is applied at the color's
// own luminance, so the drift shifts hue and chroma without brightening.
// depth:    the law's depth coordinate (normalized linearized depth, or the
//           consumer's span-normalized coordinate - the law is agnostic).
// strength: the consumer's Atmospheric Tint control in [0,1] (0 = the
//           resolved color unchanged, bit-identical).
float3 EFX_VCore_AtmosphericTint(float3 color, float depth, float strength)
{
    const float st = saturate(strength);
    [flatten] if (st <= 0.0)
        return color;
    const float response = smoothstep(0.15, 1.0, saturate(depth)) * st;
    [flatten] if (response <= 0.0)
        return color;
    // The shared aerial palette at the color's own luminance (hue/chroma
    // coupling only - the drift never brightens the tint).
    const float3 aerial = float3(0.62, 0.70, 0.80);
    const float srcLuma = max(EFX_Luma(color), 0.0);
    const float aerialLuma = EFX_Luma(aerial);
    const float3 tinted = saturate(aerial * (srcLuma * rcp(max(aerialLuma, EFX_EPSILON))));
    return lerp(color, tinted, response);
}

