// ============================================================================
// Header-harness fixture: BX-Shade / ffxiv_common.fxh
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for the FFXIV depth/normal
// compatibility dispatcher, which no in-tree effect includes. This is harness
// instrumentation, not a shipping shader; it never runs in a game.
//
// Environment: ffxiv_common.fxh dispatches to ffxiv_common_dt.fxh (Dawntrail,
// reversed depth) or ffxiv_common_ew.fxh (Endwalker) based on
// RESHADE_DEPTH_INPUT_IS_REVERSED, exactly like a real FFXIV consumer. The
// harness stress matrix permutes that define, so this fixture deliberately
// restricts itself to the API surface present in BOTH dispatch branches
// (normals, depth linearization, position/UV reconstruction, camera helpers).
// Branch-specific functions are covered by the dedicated
// ffxiv_common_dt_Harness.fx / ffxiv_common_ew_Harness.fx fixtures that
// include those headers directly.
// ============================================================================

#include "ReShade.fxh"
#include "BX-Shade/ffxiv_common.fxh"

float4 PS_Harness_FFXIV_Common(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
        // API common to both the Dawntrail and Endwalker branches.
        float3 n = FFXIV::get_normal(texcoord);
        float linDepth = FFXIV::linearize_depth(0.5);
        float viewZ = FFXIV::depth_to_view_z(linDepth);
        float depthBack = FFXIV::view_z_to_depth(viewZ);
        float3 posUV = FFXIV::get_position_from_uv(texcoord, linDepth);
        float3 posWorld = FFXIV::get_position_from_world(posUV);
        float3 uvFromPos = FFXIV::get_uv_from_position(posWorld);
        float3 worldFromUV = FFXIV::get_world_position_from_uv(texcoord, linDepth);
        float3 uvFromWorld = FFXIV::get_uv_from_world_position(worldFromUV);
        float3 camP = FFXIV::camPos();
        float3 camD = FFXIV::camDir();

        return float4((n + posUV + posWorld + uvFromPos + worldFromUV + uvFromWorld + camP + camD) * 0.125
                      + (linDepth + viewZ + depthBack) * 0.125, 1.0);
}

technique __harness_BXShade_ffxiv_common
{
        pass
        {
                VertexShader = PostProcessVS;
                PixelShader = PS_Harness_FFXIV_Common;
        }
}
