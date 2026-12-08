// ============================================================================
// Header-harness fixture: BX-Shade / BX_Multilingual.fxh
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for the BX-Shade UI language
// switch macros, which no in-tree effect includes. This is harness
// instrumentation, not a shipping shader; it never runs in a game.
//
// Environment: the header only defines the LABEL/CATEGORY/TOOLTIP/ITEMS
// annotation macros (English / Simplified Chinese); consumers apply them
// inside uniform annotations. The fixture uses all four macros in uniform
// annotations — with LANGUAGE left at its default (LANG_en) — and reads the
// uniforms from a wrapper pixel shader so the generated declarations are
// validated on every compile target.
// ============================================================================

#include "ReShade.fxh"
#include "BX-Shade/BX_Multilingual.fxh"

uniform float __harness_Value <
    LABEL("Harness value", "简体中文数值") // English label / Simplified-Chinese alternate
    CATEGORY("Harness category", "简体中文分类")
    TOOLTIP("Harness tooltip.", "简体中文工具提示。")
    ui_type = "drag";
    ui_min = 0.0; ui_max = 1.0;
> = 0.5;

uniform int __harness_Mode <
    ITEMS("Off\0On\0", "关闭\0开启\0")
    LABEL("Mode", "模式")
    ui_type = "combo";
> = 0;

float4 PS_Harness_Multilingual(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
        float v = __harness_Value * texcoord.x;
        return float4(v, v * __harness_Mode, 1.0 - v, 1.0);
}

technique __harness_BXShade_Multilingual
{
        pass
        {
                VertexShader = PostProcessVS;
                PixelShader = PS_Harness_Multilingual;
        }
}
