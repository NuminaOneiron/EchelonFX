// ============================================================================
// Header-harness fixture: METEOR / MartysMods/mmx_sfc.fxh
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for the space-filling-curve
// library that no in-tree METEOR effect includes (the iMMERSE FILMGRAIN and
// LAUNCHPAD effects are its in-tree consumers). This is harness
// instrumentation, not a shipping shader; it never runs in a game and defines
// no user-facing UI.
//
// Environment: exactly what the header requires. mmx_sfc.fxh includes
// mmx_math.fxh (and through it mmx_global.fxh) itself; the consumer
// contributes nothing but the entry points. ReShade.fxh is deliberately NOT
// included (see mmx_bxdf_Harness.fx for the macro collision reason); the
// vertex shader comes from mmx_global.fxh. The wrapper pixel shader below
// calls every public curve mapping in both directions (Morton Z-order,
// Hilbert, H-curve) so the functions are code-generated for every compile
// target.
// ============================================================================

#include "METEOR/MartysMods/mmx_sfc.fxh"

float4 PS_Harness_mmx_sfc(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
    const uint i = uint(texcoord.x * 256.0) + uint(texcoord.y * 256.0) * 65536u;
    const uint N = 256u;

    // Morton Z-order, both directions (N supplied explicitly so the signature
    // matches the non-bitwise fallback as well).
    uint2 mxy = SFC::morton_i_to_xy(i, N);
    uint mi = SFC::morton_xy_to_i(mxy);

    // Hilbert curve.
    uint2 hxy = SFC::hilbert_i_to_xy(i, N);

    // H-curve, both directions.
    uint2 hcurve = SFC::h_curve_i_to_xy(i, N);
    uint hc = SFC::h_curve_xy_to_i(hcurve, N);

    // Fold into one deterministic output so every exercised path contributes
    // to the generated code.
    float2 acc = (mxy + hxy + hcurve) * (1.0 / 768.0);
    acc += float2(mi, hc) * exp2(-32.0);
    return float4(acc, 0.0, 1.0);
}

technique __harness_METEOR_mmx_sfc
{
    pass
    {
        VertexShader = FullscreenTriangleVS;
        PixelShader = PS_Harness_mmx_sfc;
    }
}
