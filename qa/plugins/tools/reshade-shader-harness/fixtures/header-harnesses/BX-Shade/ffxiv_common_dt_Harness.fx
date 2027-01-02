// ============================================================================
// Header-harness fixture: BX-Shade / ffxiv_common_dt.fxh (Dawntrail)
// ----------------------------------------------------------------------------
// Purpose: direct compile and static-analysis coverage for the Dawntrail
// branch of the FFXIV compatibility library. The dispatcher
// (ffxiv_common.fxh) only pulls this header in when
// RESHADE_DEPTH_INPUT_IS_REVERSED is non-zero, so its Dawntrail-specific API
// is covered directly here. This is harness instrumentation, not a shipping
// shader; it never runs in a game.
//
// Environment: ffxiv_common_dt.fxh includes ReShade.fxh itself and declares
// its own NORMALS/DECALS/DECALS_WATER/MOTIONVECTORS/MATERIAL textures,
// typed samplers and matrix/camera uniforms (filled by the FFXIV-game
// runtime). The wrapper calls the Dawntrail-specific API: decal alpha, native
// motion vectors, material roughness, octahedron normal encode/decode and
// delinearization, plus shared position reconstruction. The dispatcher-based
// fixture (ffxiv_common_Harness.fx) only exercises the Dawntrail branch of the
// shared API under the reversed-depth stress permutations, so this fixture
// also calls the remaining Dawntrail-only surface directly — the
// depth/view-z round trip, the camera helpers (the matrix-derived camPos and
// the xzy-swizzled camDir) and the view-space position/UV reconstruction —
// guaranteeing codegen coverage of the whole Dawntrail API in the default
// compile matrix too.
// ============================================================================

#include "ReShade.fxh"
#include "BX-Shade/ffxiv_common_dt.fxh"

float4 PS_Harness_FFXIV_DT(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
        float3 n = FFXIV::get_normal(texcoord);
        float decalAlpha = FFXIV::get_decal_alpha(texcoord);
        float2 motion = FFXIV::get_motion(texcoord);
        float roughness = FFXIV::get_roughness(texcoord);
        float linDepth = FFXIV::linearize_depth(0.5);
        float delinDepth = FFXIV::delinearize_depth(linDepth);
        float2 oct = FFXIV::_encode(n);
        float3 decoded = FFXIV::_decode(oct);
        float3 posUV = FFXIV::get_position_from_uv(texcoord, linDepth);
        float3 worldFromUV = FFXIV::get_world_position_from_uv(texcoord, linDepth);

        // Dawntrail-only depth/view-z round trip and camera/position helpers.
        float viewZ = FFXIV::depth_to_view_z(linDepth);
        float depthBack = FFXIV::view_z_to_depth(viewZ);
        float3 camP = FFXIV::camPos();
        float3 camD = FFXIV::camDir();
        float3 posFromWorld = FFXIV::get_position_from_world(posUV);
        float3 uvFromPos = FFXIV::get_uv_from_position(posFromWorld);

        return float4(n * 0.25 + decoded * 0.25 + posUV * 0.25 + worldFromUV * 0.25, 1.0)
             + float4(decalAlpha + motion.x, motion.y, roughness + linDepth + delinDepth, oct.x + oct.y) * 0.125
             + float4(depthBack + camP.x * 0.01 + camD.x * 0.01,
                      posFromWorld.x * 0.1 + uvFromPos.x,
                      viewZ * 0.001 + posFromWorld.z * 0.1 + uvFromPos.z, 0.0) * 0.0625;
}

technique __harness_BXShade_ffxiv_common_dt
{
        pass
        {
                VertexShader = PostProcessVS;
                PixelShader = PS_Harness_FFXIV_DT;
        }
}
