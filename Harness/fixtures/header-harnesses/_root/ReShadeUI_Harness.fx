// ============================================================================
// Header-harness fixture: _root / ReShadeUI.fxh
// ----------------------------------------------------------------------------
// Purpose: exercise the current root-level ReShade UI compatibility macros.
// This is harness instrumentation, not a shipping shader.
// ============================================================================

#include "ReShade.fxh"
#include "ReShadeUI.fxh"

uniform float _harness_ReShadeUI_Slider
<
    __UNIFORM_SLIDER_FLOAT1
    ui_label = "ReShade UI compatibility";
    ui_min = 0.0;
    ui_max = 1.0;
> = 0.5;

float4 PS_Harness_ReShadeUI(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
    return float4(_harness_ReShadeUI_Slider, 0.5, 1.0 - _harness_ReShadeUI_Slider, 1.0);
}

technique __harness_root_ReShadeUI
{
    pass
    {
        VertexShader = PostProcessVS;
        PixelShader = PS_Harness_ReShadeUI;
    }
}
