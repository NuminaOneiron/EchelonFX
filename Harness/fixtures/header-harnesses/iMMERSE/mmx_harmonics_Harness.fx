// ============================================================================
// Header-harness fixture: iMMERSE / MartysMods/mmx_harmonics.fxh
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for the spherical harmonics
// irradiance helpers that no in-tree effect includes. This is harness
// instrumentation, not a shipping shader; it never runs in a game and defines
// no user-facing UI.
//
// Environment: exactly what the header requires. mmx_harmonics.fxh includes
// mmx_math.fxh (and through it mmx_global.fxh) itself; the consumer
// contributes nothing but the entry points. ReShade.fxh is deliberately NOT
// included (it is incompatible with the mmx_global.fxh constants — see the
// METEOR mmx_bxdf_Harness fixture for details); the vertex shader comes from
// mmx_global.fxh. The wrapper pixel shader below evaluates the SH projection,
// the cosine convolution, both linear and hallucinated-zh3 irradiance
// evaluations (with default and explicit sharpness) so the functions are
// code-generated for every compile target.
// ============================================================================

#include "iMMERSE/MartysMods/mmx_harmonics.fxh"

float4 PS_Harness_mmx_harmonics(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
    const float3 v = normalize(float3(texcoord - 0.5, 0.75));

    // Projection of a direction into the SH basis.
    float4 sh = SphericalHarmonics::dir_to_sh(v);

    // Cosine convolution into an irradiance probe (default + explicit
    // sharpness).
    float4 probe  = SphericalHarmonics::dir_to_irradiance_probe(sh);
    float4 probe2 = SphericalHarmonics::dir_to_irradiance_probe(sh, 2.0);

    // Linear evaluation from three per-channel SH coefficients.
    float3 lin1 = SphericalHarmonics::linear_eval_irradiance(sh, sh.yzwx, sh * 0.5, v);
    float3 lin2 = SphericalHarmonics::linear_eval_irradiance(sh, sh.yzwx, sh * 0.5, v, 0.5);

    // ZH3 hallucination (adds a zonal harmonic estimate to the linear part).
    float3 hal1 = SphericalHarmonics::hallucinate_zh3_irradiance(sh, sh.yzwx, sh * 0.5, v);
    float3 hal2 = SphericalHarmonics::hallucinate_zh3_irradiance(sh, sh.yzwx, sh * 0.5, v, 2.0);

    // Fold into one deterministic output so every exercised path contributes
    // to the generated code.
    float3 acc = (lin1 + lin2 + hal1 + hal2) * 0.0625;
    acc += (probe + probe2).xyz * 0.03125;
    return float4(acc, 1.0);
}

technique __harness_iMMERSE_mmx_harmonics
{
    pass
    {
        VertexShader = FullscreenTriangleVS;
        PixelShader = PS_Harness_mmx_harmonics;
    }
}
