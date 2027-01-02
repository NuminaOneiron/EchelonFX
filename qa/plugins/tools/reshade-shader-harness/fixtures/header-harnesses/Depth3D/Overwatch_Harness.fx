// ============================================================================
// Header-harness fixture: Depth3D / Overwatch.fxh
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for the SuperDepth3D
// "Overwatch" per-game preset database, which no Depth3D-group effect
// includes (the only in-tree consumer, AstrayFX/Temporal_AA.fx, belongs to
// another group). This is harness instrumentation, not a shipping shader; it
// never runs in a game.
//
// Environment: Overwatch.fxh selects its per-game tables from the runtime
// application hash (#define App __APPLICATION__); the harness runtime
// emulation reports hash 0x0, so the header resolves to its default
// (no-profile-matched) tables — exactly what Temporal_AA.fx sees on an
// unknown executable. Like that real consumer, the fixture includes the
// header and reads the resolved table entries (DA_X/DA_Y/DA_W/DB_X/DB_Z/
// DE_X/DE_W/DG_*/DF_*), drives the weapon-profile UI through the header's
// own OW_WP items macro, and calls the WSM-selected Weapon_Profiles /
// DMA_Overwatch table functions from a wrapper pixel shader.
// ============================================================================

#include "ReShade.fxh"
#include "Depth3D/Overwatch.fxh"

uniform int __harness_WeaponProfile <
        ui_type = "combo";
        ui_label = "Weapon Profile";
        ui_tooltip = "Weapon profile selection driving the Overwatch weapon tables.";
        ui_items = OW_WP;
        ui_min = 0; ui_max = 27;
> = 2;

float4 PS_Harness_Overwatch(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
        // Resolved preset table entries (default profile, application hash 0x0).
        float zpd = DA_X;              // ZPD
        float depthAdjust = DA_Y;      // Depth Adjust
        int linearization = DA_W;      // Depth Linearization
        int depthFlip = DB_X;          // Depth Flip
        float autoDepth = DB_Z;        // Auto Depth
        int boundaryType = DE_X;       // ZPD Boundary Type
        float weaponNearMax = DE_W;    // Weapon Near Depth Max
        int viewMode = D_ViewMode;     // View-mode fallback (no SuperDepth3D present)
        float balance = DF_Z;          // ZPD Balance
        float separation = DF_Y;       // Separation

        // Weapon Setting Mode 1 table functions (the default WSM selection).
        float4 weapon = Weapon_Profiles(__harness_WeaponProfile,
                                        float4(zpd, depthAdjust, autoDepth, weaponNearMax));
        float dma = DMA_Overwatch(__harness_WeaponProfile, depthAdjust);

        // Specialized-depth and weapon-boundary table entries.
        float4 specDepth = float4(DG_X, DG_Y, DG_W, DF_X.x) * 0.0;

        return saturate(float4(zpd + weapon.r * 0.01 + dma * 0.001 + balance * 0.1,
                               depthAdjust * 0.01 + weapon.g * 0.01 + separation,
                               autoDepth + weapon.b * 0.01 + viewMode * 0.1
                                   + boundaryType * 0.25 + linearization * 0.5 + depthFlip * 0.75,
                               1.0) + specDepth);
}

technique __harness_Depth3D_Overwatch
{
        pass
        {
                VertexShader = PostProcessVS;
                PixelShader = PS_Harness_Overwatch;
        }
}
