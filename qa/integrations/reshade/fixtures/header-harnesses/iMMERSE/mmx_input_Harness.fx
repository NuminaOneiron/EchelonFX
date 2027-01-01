// ============================================================================
// Header-harness fixture: iMMERSE / MartysMods/mmx_input.fxh
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for the HDR signal input
// header that no in-tree effect includes. This is harness instrumentation,
// not a shipping shader; it never runs in a game and defines no user-facing
// UI.
//
// Environment: exactly what the header requires, which is nothing at all —
// mmx_input.fxh is fully self-contained (no includes; it only defines the
// BUFFER_COLOR_SPACE_* enum macros and the global-namespace PQ transfer
// functions, which rely solely on intrinsics and the runtime-injected
// BUFFER_* macros). ReShade.fxh is deliberately NOT included (it is not
// needed here, and it is incompatible with the mmx_global.fxh constants used
// by the other mmx headers — see the METEOR mmx_bxdf_Harness fixture for
// details), so the fixture provides its own fullscreen-triangle vertex
// shader. The wrapper pixel shader below round-trips the Perceptual
// Quantizer (ST 2084) in both directions and genuinely consumes the color
// space enum macros in a compile-time branch, mirroring how an HDR-input
// consumer selects the PQ path based on the back buffer color space.
// ============================================================================

#include "iMMERSE/MartysMods/mmx_input.fxh"

void HarnessVS(in uint id : SV_VertexID, out float4 vpos : SV_Position, out float2 texcoord : TEXCOORD)
{
    texcoord.x = (id == 2) ? 2.0 : 0.0;
    texcoord.y = (id == 1) ? 2.0 : 0.0;
    vpos = float4(texcoord * float2(2.0, -2.0) + float2(-1.0, 1.0), 0.0, 1.0);
}

float4 PS_Harness_mmx_input(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
    const float3 signal = float3(0.25, 0.5, 0.75);

    // PQ (ST 2084) round trip: non-linear signal -> linear light -> signal.
    float3 lin = pq_linearize(signal);
    float3 back = pq_delinearize(lin);

    // The color space enum macros are part of the public surface: use them to
    // select the HDR decode path exactly like a real consumer.
#if BUFFER_COLOR_SPACE == BUFFER_COLOR_SPACE_ST2084
    float3 hdrPath = pq_linearize(back * 0.5);
#else
    float3 hdrPath = back * 0.5;
#endif

    return float4((back + hdrPath) * 0.5, 1.0);
}

technique __harness_iMMERSE_mmx_input
{
    pass
    {
        VertexShader = HarnessVS;
        PixelShader = PS_Harness_mmx_input;
    }
}
