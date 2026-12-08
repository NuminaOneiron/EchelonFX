// ============================================================================
// Header-harness fixture: Pumbo / Color.fxh
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for the Pumbo color-transfer
// library (transfer functions, gamut matrices, tonemappers, Oklab), which no
// in-tree effect includes. This is harness instrumentation, not a shipping
// shader; it never runs in a game.
//
// Environment: Color.fxh is a pure-function library with no dependencies
// (several functions carry HLSL-style default arguments, supported by
// ReShade FX). The wrapper calls a representative cross-section of the
// public API — sRGB/PQ transfer pairs, BT.709<->BT.2020 matrices,
// ACES/Reinhard tonemap pairs and their inverses, the UE-style gamut
// expansion and Oklab hue restoration, the NaN cleanup helpers and the
// DICE-style luminance compression — so they are code-generated for every
// compile target.
//
// NOTE: the 1-argument rangeCompress(float) overload is unreachable — every
// parameter of the 3-argument rangeCompress(float, bool, float) has a
// default, so any single-argument call is ambiguous (X3067). The fixture
// calls the 3-argument form explicitly; this is reported as a header finding.
// ============================================================================

#include "ReShade.fxh"
#include "Pumbo/Color.fxh"

float4 PS_Harness_Pumbo_Color(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
        const float3 seed = float3(0.25, 0.5, 0.75);

        // Transfer functions.
        float3 lin = sRGB_to_linear(seed, false);
        float3 srgb = linear_to_sRGB(lin);
        float3 linMir = sRGB_to_linear_mirrored(seed);
        float3 srgbMir = linear_to_sRGB_mirrored(linMir);
        float3 gamma = gamma_to_linear_mirrored(seed, 2.2);
        float3 ungamma = linear_to_gamma_mirrored(gamma, 2.2);
        float3 pq = linear_to_PQ(lin);
        float3 unpq = PQ_to_linear(pq);

        // Gamut matrices.
        float3 bt2020 = BT709_to_BT2020(seed);
        float3 bt709 = BT2020_to_BT709(bt2020);

        // Tonemappers and inverses.
        float3 aces = ACES_Filmic(seed);
        float3 invAces = inv_ACES_Filmic(aces);
        float3 invReinhard = inv_tonemap_ReinhardPerComponent(aces, 2.0);
        float3 remapped = remapFromZero(seed, 0.5, 2.0, 4.0);

        // Gamut expansion + Oklab hue restoration.
        float3 expanded = expandGamut(lin, 1.0);
        float3 restored = RestoreHue(expanded, lin, 0.5);

        // Luminance / saturation / helpers.
        float lum = luminance(seed);
        float avg = average(seed);
        float m3 = max3(seed.r, seed.g, seed.b);
        float3 sat = saturation(seed, 1.5);
        float rc = rangeCompress(2.0, false, 0.0);
        float rcMax = rangeCompress(2.0, true, 4.0);
        float lumCompress = luminanceCompress(4.0, 1.0, 0.5, true, 8.0);
        float fixed1 = fixNAN(0.0);
        float3 fixed3 = fixNAN(seed);
        bool anyNaN = IsNAN(0.0);

        // Oklab / OkLCh round trips.
        float3 oklab = linear_srgb_to_oklab(lin);
        float3 oklabBack = oklab_to_linear_srgb(oklab);
        float3 oklch = oklab_to_oklch(oklab);
        float3 oklchDirect = linear_srgb_to_oklch(lin);
        float3 fromLch = oklch_to_linear_srgb(oklch);
        float3 oklabFromLch = oklch_to_oklab(oklch);

        float3 acc = (srgb + srgbMir + ungamma + unpq + bt709 + invAces + invReinhard
                      + remapped + expanded + restored + sat + oklabBack + fromLch) * (1.0 / 64.0);
        acc += float3(rc + rcMax + lumCompress + fixed1 + fixed3.r,
                      lum + avg + m3 + oklab.r + oklabFromLch.r + oklch.z + oklchDirect.z,
                      pq.x + fixed3.b) * (1.0 / 64.0);
        acc += anyNaN ? 0.0 : 0.0;
        return float4(acc, 1.0);
}

technique __harness_Pumbo_Color
{
        pass
        {
                VertexShader = PostProcessVS;
                PixelShader = PS_Harness_Pumbo_Color;
        }
}
