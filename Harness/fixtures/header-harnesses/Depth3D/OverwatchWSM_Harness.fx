// ============================================================================
// Header-harness fixture: Depth3D / Overwatch.fxh (Weapon Setting Mode 4)
// ----------------------------------------------------------------------------
// Purpose: additional compile coverage for a non-default weapon-profile
// branch of the Overwatch database. Overwatch.fxh selects its weapon table
// functions through the WSM macro; the header's own documentation invites
// consumers to override it ("Weapon Settings: Use #define WSM | 2 | 3 | 4 |
// 5 | 6, one is default"). With the harness runtime reporting application
// hash 0x0 no game profile defines WSM, so pinning WSM 4 before the include
// is a documented consumer selection that exercises the
// "#elif WSM == 4" Weapon_Profiles/DMA_Overwatch implementation, which the
// default fixture never code-generates. This is harness instrumentation, not
// a shipping shader; it never runs in a game.
// ============================================================================

#define WSM 4
#include "ReShade.fxh"
#include "Depth3D/Overwatch.fxh"

uniform int __harness_WeaponProfileWSM4 <
        ui_type = "combo";
        ui_label = "Weapon Profile (WSM 4)";
        ui_tooltip = "Weapon profile selection driving the Overwatch WSM 4 weapon tables.";
        ui_items = OW_WP;
        ui_min = 0; ui_max = 10;
> = 2;

float4 PS_Harness_Overwatch_WSM4(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
        float zpd = DA_X;
        float depthAdjust = DA_Y;
        float4 weapon = Weapon_Profiles(__harness_WeaponProfileWSM4,
                                        float4(zpd, depthAdjust, 0.0, 0.0));
        float dma = DMA_Overwatch(__harness_WeaponProfileWSM4, depthAdjust);
        return saturate(float4(weapon.x * 0.01 + zpd,
                               dma * 0.01 + depthAdjust * 0.01,
                               weapon.z * 0.01 + weapon.w,
                               1.0));
}

technique __harness_Depth3D_Overwatch_WSM4
{
        pass
        {
                VertexShader = PostProcessVS;
                PixelShader = PS_Harness_Overwatch_WSM4;
        }
}
