// ============================================================================
// Header-harness fixture: potatoFX / Oklab.fxh (+ pUtils.fxh transitively)
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for a library header that no
// in-tree effect file includes. This is harness instrumentation, not a
// shipping shader; it never runs in a game and defines no user-facing UI.
//
// Environment: exactly what the header requires itself. Like every real
// potatoFX consumer, the includer must pin the minimum Oklab version it
// exercises via P_OKLAB_VERSION_REQUIRE before including the header (the
// header's own version guard otherwise aborts with an "Incompatible effects
// file" preprocessor error). pUtils.fxh is pulled in by Oklab.fxh itself.
// The wrapper pixel shader below calls a representative cross-section of the
// public API so the functions are code-generated (not merely parsed) for
// every compile target.
// ============================================================================

#define P_OKLAB_VERSION_REQUIRE 104
#include "ReShade.fxh"
#include "potatoFX/Oklab.fxh"

float4 PS_Harness_Oklab(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
        // Exercise transfer-function conversions on a representative input.
        const float3 seed = float3(0.25, 0.5, 0.75);
        float3 lin = Oklab::sRGB_to_Linear(seed);
        float3 back = Oklab::Linear_to_sRGB(lin);
        float3 pq = Oklab::Linear_to_PQ(lin);
        float3 hlg = Oklab::Linear_to_HLG(lin);
        float3 fast = Oklab::Fast_Linear_to_DisplayFormat(seed);
        float3 fastIn = Oklab::Fast_DisplayFormat_to_Linear(seed);

        // Exercise the color-space conversion chains in both directions.
        float3 xyz = Oklab::RGB_to_XYZ(seed);
        float3 xyzBack = Oklab::XYZ_to_RGB(xyz);
        float3 lab = Oklab::XYZ_to_Oklab(xyz);
        float3 labBack = Oklab::Oklab_to_XYZ(lab);
        float3 okDirect = Oklab::RGB_to_Oklab(seed);
        float3 okBack = Oklab::Oklab_to_RGB(okDirect);

        // Luminance / saturation helpers.
        float luma = Oklab::get_Luminance_RGB(seed);
        float chroma = Oklab::get_Oklab_Chromacity(seed);
        float3 saturated = Oklab::Saturate_RGB(seed);
        float3 lch = Oklab::Saturate_LCh(seed);

        // Tonemap pair + adapted luminance.
        float3 tm = Oklab::Tonemap(seed);
        float3 tmi = Oklab::TonemapInv(tm);
        float adapted = Oklab::get_Adapted_Luminance(luma, 4.0);
        float adaptedRgb = Oklab::get_Adapted_Luminance_RGB(seed, 4.0);

        // Automatic display-format conversions (compile-time
        // BUFFER_COLOR_SPACE dispatch) and the HDR scale helper overloads.
        float3 dispIn = Oklab::DisplayFormat_to_Linear(seed);
        float3 dispOut = Oklab::Linear_to_DisplayFormat(dispIn);
        float norm1 = Oklab::Normalize(luma);
        float3 norm3 = Oklab::Normalize(seed);

        // The published shortcut conversion chains (sRGB/RGB/DisplayFormat
        // <-> Oklab/LCh, in both precision variants).
        float3 s2o = Oklab::sRGB_to_Oklab(seed);
        float3 o2s = Oklab::Oklab_to_sRGB(s2o);
        float3 s2l = Oklab::sRGB_to_LCh(seed);
        float3 l2s = Oklab::LCh_to_sRGB(s2l);
        float3 r2l = Oklab::RGB_to_LCh(seed);
        float3 l2r = Oklab::LCh_to_RGB(r2l);
        float3 d2o = Oklab::DisplayFormat_to_Oklab(seed);
        float3 o2d = Oklab::Oklab_to_DisplayFormat(d2o);
        float3 d2l = Oklab::DisplayFormat_to_LCh(seed);
        float3 l2d = Oklab::LCh_to_DisplayFormat(d2l);
        float3 fd2o = Oklab::Fast_DisplayFormat_to_Oklab(seed);
        float3 fo2d = Oklab::Fast_Oklab_to_DisplayFormat(fd2o);
        float3 fd2l = Oklab::Fast_DisplayFormat_to_LCh(seed);
        float3 fl2d = Oklab::Fast_LCh_to_DisplayFormat(fd2l);

        // pUtils helpers (direct coverage; Oklab also uses them internally).
        float r = pUtils::cbrt(luma);
        float3 r3 = pUtils::cbrt(seed);
        float n = pUtils::wnoise(texcoord, float2(0.01, 0.01));
        float cl = pUtils::clerp(0.0, 1.0, 0.5);
        float cd = pUtils::cdistance(0.0, 1.0);

        // Fold everything into one deterministic output so every exercised path
        // contributes to the generated code.
        float3 acc = (back + pq + hlg + fast + fastIn + xyzBack + labBack + okBack
                + saturated + lch + tm + tmi + r3
                + dispOut + o2s + l2s + l2r + o2d + l2d + fo2d + fl2d) * (1.0 / 128.0);
        acc += float3(r, adapted + adaptedRgb + n + cl + cd + norm1, chroma) * (1.0 / 128.0);
        acc += (s2o + s2l + r2l + d2o + d2l + fd2o + fd2l + norm3) * (1.0 / 256.0);
        return float4(acc, 1.0);
}

technique __harness_potatoFX_Oklab
{
        pass
        {
                VertexShader = PostProcessVS;
                PixelShader = PS_Harness_Oklab;
        }
}
