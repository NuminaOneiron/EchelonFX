/*=============================================================================

 _____     _          _             _______  __
| ____|___| |__   ___| | ___  _ __ |  ___\ \/ /
|  _| / __| '_ \ / _ \ |/ _ \| '_ \| |_   \  /
| |__| (__| | | |  __/ | (_) | | | |  _|  /  \
|_____\___|_| |_|\___|_|\___/|_| |_|_|   /_/\_\

This file is open-source and provided to the community "as is" without any express or implied warranties. It may be used and copied freely and without restriction.

===============================================================================

EchelonFX | Scene Color Core

Shared scene-chroma estimation, luminance-preserving color adaptation and preset resolution. Volumetric consumers import this module through EchelonFX_VolumetricCore.fxh; Adaptive Lens and Depth of Field import it directly to avoid parsing unrelated volumetric routines.

===============================================================================*/

#pragma once
#include "EchelonFX_Common.fxh"

#ifndef EFX_SCENE_COLOR_FXH_INCLUDED
#define EFX_SCENE_COLOR_FXH_INCLUDED

// Luminance-preserving chroma adaptation (the shared color-coupling law):
// progressively couples an effect's resolved color toward the scene's
// dominant light-source chromaticity while keeping the color's own
// luminance - the chroma counterpart of the shared scene-luminance
// adaptation (EFX_VCore_SceneLumaAdapt). Unlike the Chroma preset (which
// REPLACES the palette outright), adaptation is a continuous blend that
// works on top of ANY resolved palette (Natural, Warm, Custom...), so the
// effect keeps its tuned character while progressively inheriting the
// neighborhood light's hue: warm sources warm the tint, cool sources cool
// it, neutral light leaves it untouched.
// envChroma: the scene's dominant light chromaticity (the shared
//            EFX_VCore_DominantChroma estimate, luminance-normalized;
//            callers gate its 8-tap gather on adaptation > 0).
// strength:  the consumer's Color Adaptation control in [0,1] (0 = the
//            resolved color unchanged, bit-identical).
float3 EFX_VCore_ColorAdaptation(float3 color, float3 envChroma, float strength)
{
    const float st = saturate(strength);
    [flatten] if (st <= 0.0)
        return color;
    // The adapted chroma at the color's own luminance: the environment's
    // per-unit-luma chroma scaled to the source's luma, so the coupling
    // shifts hue without brightening or darkening the tint.
    const float srcLuma = max(EFX_Luma(color), 0.0);
    const float envLuma = max(EFX_Luma(max(envChroma, 0.0.xxx)), EFX_EPSILON);
    const float3 adapted = saturate(max(envChroma, 0.0.xxx) * (srcLuma * rcp(envLuma)));
    return lerp(color, adapted, st);
}

// --- The centralized Color Preset contract ------------------------------------
//
// Every EchelonFX color picker resolves through this suite-wide table. The
// original six IDs remain frozen so existing ReShade presets retain their
// exact meaning. Two new hybrid modes append at IDs 6 and 7. Adaptive Lens
// dirt pickers prepend their local Texture entry; local indices 1..8 map to
// these shared IDs 0..7.
//
//   Natural: the consumer's own tuned default palette.
//   Chroma:  the consumer's source chromaticity, normalized as hue/chroma.
//   Source:  the consumer-supplied source RGB, clamped non-negative.
//   Warm / Cold: the original shared golden-warm and cold-morning palettes.
//   Custom:  the picker's Color control.
//   Chromaticity Luma: source chromaticity at the selected Color control's luma.
//   Luminance Hue: selected Color control's hue/chroma at the source's luma.
//
// The hybrid modes use the existing Color control as their palette anchor.
// Existing Color Preset values 0..5 and every shipped default are unchanged.
#define EFX_PRESET_NATURAL            0
#define EFX_PRESET_CHROMA             1
#define EFX_PRESET_SOURCE             2
#define EFX_PRESET_WARM               3
#define EFX_PRESET_COLD               4
#define EFX_PRESET_CUSTOM             5
#define EFX_PRESET_CHROMATICITY_LUMA  6
#define EFX_PRESET_LUMINANCE_HUE      7

static const float3 EFX_PRESET_WARM_COLOR = float3(0.90, 0.75, 0.45);
static const float3 EFX_PRESET_COLD_COLOR = float3(0.55, 0.65, 0.80);

// Resolve a picker color from its selector and consumer-supplied values.
// customColor is the palette anchor; sourceColor is the consumer's source RGB;
// chromaColor is its local or dominant light-source chromaticity.
float3 EFX_ResolveColorPreset(int preset, float3 naturalColor, float3 customColor,
                              float3 sourceColor, float3 chromaColor)
{
    const float3 palette = saturate(customColor);
    const float3 source = max(sourceColor, 0.0.xxx);
    const float sourceLuma = max(EFX_Luma(source), 0.0);
    const float paletteLuma = max(EFX_Luma(palette), 0.0);
    float3 c = palette;

    if (preset == EFX_PRESET_NATURAL)
        c = saturate(naturalColor);
    else if (preset == EFX_PRESET_CHROMA)
        c = saturate(chromaColor);
    else if (preset == EFX_PRESET_SOURCE)
        c = source;
    else if (preset == EFX_PRESET_WARM)
        c = EFX_PRESET_WARM_COLOR;
    else if (preset == EFX_PRESET_COLD)
        c = EFX_PRESET_COLD_COLOR;
    else if (preset == EFX_PRESET_CHROMATICITY_LUMA)
    {
        // Preserve source chromaticity while setting the selected Color
        // control's luminance. Black source pixels have no defined hue.
        c = (sourceLuma > EFX_EPSILON)
          ? source * (paletteLuma / sourceLuma)
          : palette;
    }
    else if (preset == EFX_PRESET_LUMINANCE_HUE)
    {
        // Preserve source luminance while using the selected Color control's
        // hue/chroma. A black palette has no defined hue, so return neutral.
        c = (paletteLuma > EFX_EPSILON)
          ? palette * (sourceLuma / paletteLuma)
          : sourceLuma.xxx;
    }
    return c;
}

// The scene's dominant light-source chromaticity: a bounded, pixel-isotropic
// 8-tap ring around the pixel (the same fixed-direction ring the shared
// AmbientColor core uses, at a tighter radius) whose taps are weighted by
// their luminance above a mid-gray bias, so the brightest light sources in
// the neighborhood dominate the chromaticity while dim surfaces contribute
// (nearly) nothing. Each tap is normalized by its own luma (a neutral tap
// stays white), so the result is a luminance-preserving hue multiplier;
// falls back to the pixel's own chroma when the neighborhood carries no
// dominant light and to neutral white when the pixel itself is dark.
// Consumed by the Color Adaptation path only; the Chroma preset uses the
// local EFX_VCore_LocalChroma instead so a bright source cannot tint distant
// pixels. The 8 fetches run only while an adaptation control is above 0 (the
// uniform-coherent gate lives at the call sites).
float3 EFX_VCore_DominantChroma(float2 uv, float3 srcColor)
{
    const float2 radius = float2(0.12 / BUFFER_ASPECT_RATIO, 0.12);
    const float2 dir[8] = {
        float2(1.0, 0.0), float2(0.7071, 0.7071), float2(0.0, 1.0), float2(-0.7071, 0.7071),
        float2(-1.0, 0.0), float2(-0.7071, -0.7071), float2(0.0, -1.0), float2(0.7071, -0.7071)
    };
    float3 weightedSum = 0.0.xxx;
    float weightSum = 0.0;
    [unroll]
    for (int i = 0; i < 8; ++i)
    {
        const float3 tap = EFX_SampleColor(EFX_ClampUV(uv + dir[i] * radius)).rgb;
        const float luma = EFX_Luma(tap);
        const float weight = max(luma - 0.25, 0.0);
        weightedSum += tap * weight;
        weightSum += luma * weight;
    }
    if (weightSum > 1.0e-4)
        return weightedSum * rcp(weightSum);
    // No dominant light in the neighborhood: the pixel's own chroma, or the
    // neutral white when the pixel is dark too (the tint never goes black).
    const float srcSum = srcColor.r + srcColor.g + srcColor.b;
    return (srcSum > 1.0e-4) ? srcColor * rcp(srcSum) : 1.0.xxx;
}

// The pixel's own light-source chromaticity: the zero-radius counterpart of
// EFX_VCore_DominantChroma. Each channel is divided by the pixel's luma (the
// same per-tap normalization the ring applies), so a neutral pixel stays
// white and the tint neither brightens nor darkens it; a black pixel falls
// back to neutral white. No neighborhood fetch executes, so the preset
// cannot reproduce a bright source into distant fog, dust, light or bokeh
// pixels (the "ghost" the ring created). Consumed by the Chroma preset; the
// neighborhood estimate remains the Color Adaptation path.
float3 EFX_VCore_LocalChroma(float3 srcColor)
{
    const float3 c = max(srcColor, 0.0.xxx);
    const float luma = EFX_Luma(c);
    // A black pixel has no defined hue; neutral white keeps the tint from
    // multiplying the effect color to black in unlit regions.
    return (luma > 1.0e-4) ? saturate(c * rcp(luma)) : 1.0.xxx;
}

#endif // EFX_SCENE_COLOR_FXH_INCLUDED
