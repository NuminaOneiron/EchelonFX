// ============================================================================
// Header-harness fixture: METEOR / MartysMods/mmx_depth.fxh
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for the depth input handling
// header that no in-tree METEOR effect includes (the iMMERSE MXAO, SHARPEN,
// SMAA, LAUNCHPAD and SOLARIS effects are its in-tree consumers). This is
// harness instrumentation, not a shipping shader; it never runs in a game and
// defines no user-facing UI.
//
// Environment: exactly what the header requires. mmx_depth.fxh is
// self-contained (it does not even pull in mmx_global.fxh) and expects the
// consumer to declare the DepthInput sampler; it only #ifndef-guards the
// RESHADE_DEPTH_INPUT_* preprocessor settings, exactly like the real
// consumers, so stress depth-flag permutations flow through the guards.
// ReShade.fxh is deliberately NOT included (see mmx_bxdf_Harness.fx for the
// macro collision reason), so the fixture provides its own
// fullscreen-triangle vertex shader.
// ============================================================================

texture DepthInputTex : DEPTH;
sampler DepthInput { Texture = DepthInputTex; };

#include "METEOR/MartysMods/mmx_depth.fxh"

void HarnessVS(in uint id : SV_VertexID, out float4 vpos : SV_Position, out float2 texcoord : TEXCOORD)
{
    texcoord.x = (id == 2) ? 2.0 : 0.0;
    texcoord.y = (id == 1) ? 2.0 : 0.0;
    vpos = float4(texcoord * float2(2.0, -2.0) + float2(-1.0, 1.0), 0.0, 1.0);
}

float4 PS_Harness_mmx_depth(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
    // Raw and linearized depth fetches (the two real consumer entry points).
    float raw = Depth::get_depth(texcoord);
    float lin = Depth::get_linear_depth(texcoord);

    // UV correction for scaled/offset depth buffers.
    float2 corrected = Depth::correct_uv(texcoord);

    // All four linearize overloads (the macro-generated float/float2/float3/
    // float4 variants, including the stress-tested RESHADE_DEPTH_INPUT_* paths).
    float l1 = Depth::linearize(raw);
    float2 l2 = Depth::linearize(raw.xx);
    float3 l3 = Depth::linearize(raw.xxx);
    float4 l4 = Depth::linearize(raw.xxxx);

    // Fold into one deterministic output so every exercised path contributes
    // to the generated code.
    float2 acc = (corrected + l2) * 0.25;
    acc.x += (lin + l1) * 0.125;
    acc.y += (l3.x + l3.y + l3.z + l4.x + l4.y + l4.z + l4.w) * 0.0078125;
    return float4(acc, lin, 1.0);
}

technique __harness_METEOR_mmx_depth
{
    pass
    {
        VertexShader = HarnessVS;
        PixelShader = PS_Harness_mmx_depth;
    }
}
