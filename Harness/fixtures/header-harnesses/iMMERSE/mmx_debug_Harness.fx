// ============================================================================
// Header-harness fixture: iMMERSE / MartysMods/mmx_debug.fxh
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for the scientific colormap
// header that no in-tree effect includes. This is harness instrumentation,
// not a shipping shader; it never runs in a game and defines no user-facing
// UI.
//
// Environment: exactly what the header requires, which is nothing at all —
// mmx_debug.fxh is fully self-contained (no includes, no samplers, no
// overlay/font machinery; just the Debug namespace with three polynomial
// colormaps). ReShade.fxh is deliberately NOT included (it is not needed
// here, and it is incompatible with the mmx_global.fxh constants used by the
// other mmx headers — see the METEOR mmx_bxdf_Harness fixture for details),
// so the fixture provides its own fullscreen-triangle vertex shader. The
// wrapper pixel shader below evaluates all three colormaps (viridis, turbo,
// inferno) over the horizontal screen coordinate so the functions are
// code-generated for every compile target.
// ============================================================================

#include "iMMERSE/MartysMods/mmx_debug.fxh"

void HarnessVS(in uint id : SV_VertexID, out float4 vpos : SV_Position, out float2 texcoord : TEXCOORD)
{
    texcoord.x = (id == 2) ? 2.0 : 0.0;
    texcoord.y = (id == 1) ? 2.0 : 0.0;
    vpos = float4(texcoord * float2(2.0, -2.0) + float2(-1.0, 1.0), 0.0, 1.0);
}

float4 PS_Harness_mmx_debug(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
    // All three colormaps, each evaluated inside and outside [0, 1] so the
    // internal saturate() clamps are exercised as well.
    float t = texcoord.x * 1.25 - 0.125;
    float3 viridis = Debug::viridis(t);
    float3 turbo   = Debug::turbo(t);
    float3 inferno = Debug::inferno(t);

    return float4((viridis + turbo + inferno) * (1.0 / 3.0), 1.0);
}

technique __harness_iMMERSE_mmx_debug
{
    pass
    {
        VertexShader = HarnessVS;
        PixelShader = PS_Harness_mmx_debug;
    }
}
