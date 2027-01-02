// ============================================================================
// Header-harness fixture: _root / Macros.fxh
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for the legacy SweetFX/TreyM
// UI helper macro header. It is QA-only: no EchelonFX effect includes it, so
// the header is stored beside this fixture rather than in the production
// Shaders tree. This fixture never runs in a game.
//
// Environment: Macros.fxh only defines preprocessor macros; the BUFFER_*
// macros used by the TEXTURE/TEXTURE_FULL macros come from ReShade.fxh, which
// must therefore be included first. The fixture exercises a representative
// cross-section of the macro families exactly as the header's usage guide
// documents them: BOOL, FLOAT2 (categorized slider), COMBO, COLOR and
// full-control FLOAT uniform generators, the TEXTURE_FULL + SAMPLER pair, and
// the TECHNIQUE/PASS technique generators (wired with the reserved
// __harness_ technique-name prefix). EFX_BlueNoise64.png is a shipped texture under the configured Textures root,
// used to give the TEXTURE_FULL macro a real, resolvable source.
// ============================================================================

#include "ReShade.fxh"
#include "ReShadeUI.fxh"
#include "Macros.fxh"

UI_BOOL(__harness_Toggle, "Toggle", "Harness boolean toggle.", true)
CAT_FLOAT2_S(__harness_Params, "Harness Category", "Parameters", "Harness categorized float2 slider.", 0.0, 1.0, 0.25, 0.75)
UI_COMBO(__harness_Choice, "Choice", "Harness combo.", 0, 2, 0, "Item 1\0Item 2\0Item 3\0")
CAT_COLOR(__harness_Tint, "Harness Category", "Tint", "Harness categorized color.", 0.5, 0.5, 0.5)
UI_FLOAT_FULL(__harness_Amount, "slider", "Amount", "Harness full-control float (ui_step).", 0.05, 0.0, 1.0, 0.5)
TEXTURE_FULL(__harness_Tex, "EchelonFX/EFX_BlueNoise64.png", 64, 64, RGBA8)
SAMPLER(__harness_Sampler, __harness_Tex)

float4 PS_Harness_Macros(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
        float2 p = __harness_Params;
        float4 t = tex2D(__harness_Sampler, texcoord);
        float3 c = __harness_Tint * t.rgb;
        c = lerp(c, c.bgr, __harness_Amount);
        if (__harness_Toggle)
                c *= p.x;
        c *= __harness_Choice * 0.5;
        return float4(saturate(c), 1.0);
}

TECHNIQUE(__harness_root_Macros, PASS(P0, PostProcessVS, PS_Harness_Macros))
