// ============================================================================
// Header-harness fixture: BX-Shade / ffxiv_common_ew.fxh (Endwalker)
// ----------------------------------------------------------------------------
// Purpose: direct compile and static-analysis coverage for the Endwalker
// branch of the FFXIV compatibility library. The dispatcher
// (ffxiv_common.fxh) includes this header only when
// RESHADE_DEPTH_INPUT_IS_REVERSED is zero, and the header expects the
// consumer to have included ReShade.fxh (the dispatcher does it). This is
// harness instrumentation, not a shipping shader; it never runs in a game.
//
// Environment: Endwalker-specific API — normal/normal-exclude-water with the
// magic decal-alpha comparisons, sky detection, z_far derivation, per-channel
// depth linearization, the Compat:: helpers and the inverse-view-projection
// overload of get_world_position_from_uv — plus the Endwalker matrix
// uniforms (filled by the FFXIV-game runtime).
// ============================================================================

#include "ReShade.fxh"
#include "BX-Shade/ffxiv_common_ew.fxh"

float4 PS_Harness_FFXIV_EW(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
        float3 n = FFXIV::get_normal(texcoord);
        float3 nNoWater = FFXIV::get_normal_exclude_water(texcoord);
        bool sky = FFXIV::isSky(texcoord);
        float zFar = FFXIV::z_far();
        float linDepth = FFXIV::linearize_depth(0.5);
        float4 linDepths = FFXIV::linearize_depths(float4(0.25, 0.5, 0.75, 1.0));
        float3 compatPos = FFXIV::Compat::get_position_from_uv(texcoord, linDepth);
        float2 compatUV = FFXIV::Compat::get_uv_from_position(compatPos);
        float3 worldFromUV = FFXIV::get_world_position_from_uv(texcoord, linDepth, FFXIV::matViewProjInv);

        return float4((n + nNoWater + compatPos + worldFromUV) * 0.25, 1.0)
             + float4(compatUV, zFar + linDepth + linDepths.x + linDepths.w, sky ? 1.0 : 0.0) * 0.25;
}

technique __harness_BXShade_ffxiv_common_ew
{
        pass
        {
                VertexShader = PostProcessVS;
                PixelShader = PS_Harness_FFXIV_EW;
        }
}
