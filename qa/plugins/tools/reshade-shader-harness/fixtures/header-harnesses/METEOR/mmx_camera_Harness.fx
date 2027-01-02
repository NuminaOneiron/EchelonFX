// ============================================================================
// Header-harness fixture: METEOR / MartysMods/mmx_camera.fxh
//                   (+ MartysMods/mmx_depth.fxh transitively)
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for the camera/coordinate
// transform helpers that no in-tree METEOR effect includes (the iMMERSE MXAO,
// SMAA and LAUNCHPAD effects are its in-tree consumers). This is harness
// instrumentation, not a shipping shader; it never runs in a game and defines
// no user-facing UI.
//
// Environment: exactly what the header requires. mmx_camera.fxh includes
// mmx_global.fxh and mmx_depth.fxh itself, but mmx_depth expects the consumer
// to declare the DepthInput sampler first (exactly like MartysMods_MXAO.fx),
// so this fixture provides a DEPTH-sourced texture + sampler before the
// include. The z-texture overload of uv_to_proj additionally takes a linear-z
// sampler, so a small R16F texture is provided as well. ReShade.fxh is
// deliberately NOT included (see mmx_bxdf_Harness.fx for the macro collision
// reason). The FOV parameter keeps its default (_MARTYSMODS_GLOBAL_FOV = 60),
// like every current consumer.
// ============================================================================

texture DepthInputTex : DEPTH;
sampler DepthInput { Texture = DepthInputTex; };

texture2D __harnessLinearZ < pooled = true; > { Width = BUFFER_WIDTH; Height = BUFFER_HEIGHT; Format = R16F; };
sampler2D sHarnessLinearZ { Texture = __harnessLinearZ; };

#include "METEOR/MartysMods/mmx_camera.fxh"

float4 PS_Harness_mmx_camera(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
    // Depth <-> view-space z round trip (both directions).
    float z = Camera::depth_to_z(0.5);
    float d = Camera::z_to_depth(z);

    // Projection-space helpers (proj_to_uv + all three uv_to_proj overloads:
    // depth-buffer based, explicit z, and linear-z texture + mip).
    float2 uv  = Camera::proj_to_uv(float3(0.2, 0.3, 4.0));
    float3 p0  = Camera::uv_to_proj(texcoord);
    float3 p1  = Camera::uv_to_proj(texcoord, z);
    float3 p2  = Camera::uv_to_proj(texcoord, sHarnessLinearZ, 2);

    // Fold into one deterministic output so every exercised path contributes
    // to the generated code.
    float3 acc = (p0 + p1 + p2) * (1.0 / 12.0);
    acc.xy += uv * (1.0 / 12.0);
    acc.z += (z + d) * (1.0 / 24.0);
    return float4(acc, 1.0);
}

technique __harness_METEOR_mmx_camera
{
    pass
    {
        VertexShader = FullscreenTriangleVS;
        PixelShader = PS_Harness_mmx_camera;
    }
}
