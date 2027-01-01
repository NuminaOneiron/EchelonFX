// ============================================================================
// Header-harness fixture: ReShade_HDR_shaders / lilium__include/rcas.fxh
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for lilium's AMD FidelityFX
// RCAS (FSR) library header, which no in-tree .fx effect includes (its
// consumer, lilium__rcas_hdr.fx, lives upstream only). This is harness
// instrumentation, not a shipping shader; it never runs in a game.
//
// Environment: rcas.fxh is self-contained like the real consumer expects:
// it includes include_main.fxh itself (lilium's ReShade setup + colour space
// helpers + HDR10 LUT) and declares its own uniforms (RCAS_MODE,
// SHARPEN_AMOUNT, NOISE_REMOVAL_ENABLE). The fixture adds only ReShade.fxh
// for the standard PostProcessVS pass vertex shader.
//
// The wrapper pixel shader mirrors the real upstream consumer
// (lilium__rcas_hdr.fx): Sharpness = exp2(-(1 - SHARPEN_AMOUNT)) fed into
// RCas(), which fetches its 3x3 cross neighbourhood from the back buffer
// sampler and covers all four RCAS modes at runtime. The Get_Luma helper is
// additionally called directly so it is code-generated on every target.
// ============================================================================

#include "ReShade.fxh"
#include "ReShade_HDR_shaders/lilium__include/rcas.fxh"

float4 PS_Harness_RCas(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
        // Consumer path (lilium__rcas_hdr.fx): derive the RCAS sharpness from
        // the UI uniform exactly like the real shader does.
        static const float Sharpness = exp2(-(1.f - SHARPEN_AMOUNT));

        float3 pix = RCas(int2(vpos.xy), Sharpness);

        // Direct exercise of the luma helpers (RCas itself calls Get_Luminance
        // and Get_Luma_2x through runtime branches; Get_Luma is not on any
        // in-header call path, so call it here for genuine coverage).
        float b_luma, d_luma, e_luma, f_luma, h_luma;
        Get_Luma(pix, pix, pix, pix, pix,
                 b_luma, d_luma, e_luma, f_luma, h_luma);

        return float4(pix, (b_luma + d_luma + e_luma + f_luma + h_luma) * 0.0f);
}

technique __harness_ReShade_HDR_shaders_rcas
{
        pass
        {
                VertexShader = PostProcessVS;
                PixelShader = PS_Harness_RCas;
        }
}
