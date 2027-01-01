// ============================================================================
// Header-harness fixture: Barbatos / Includes/bb_ui.fxh
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for a library header that no
// in-tree effect file includes (the four former consumers used none of its
// macros; the includes were removed as provably dead in the R8 hardening
// round). This is harness instrumentation, not a shipping shader; it never
// runs in a game and defines no user-facing UI of its own.
//
// Environment: the header is pure preprocessor content — the function-like
// RESHADE_VERSION/SUPPORTED_VERSION helpers plus the __UNIFORM_* UI-annotation
// macro family. It expects __RESHADE__ (always defined by the runtime/compiler)
// and produces nothing on its own, so the fixture exercises it exactly the way
// a real consumer would: the macros expand INSIDE uniform annotations.
//
// Coverage model: every __UNIFORM_* family (INPUT, DRAG, SLIDER, COMBO, RADIO,
// COLOR, LIST) is expanded in a live annotation so the preprocessor output and
// the semantic analyzer see the expanded ui_type on every uniform; the two
// function-like helpers are exercised both inside SUPPORTED_VERSION branches
// (all three version arms across the stress version-range permutations) and
// directly in a preprocessing-time constant check.
// ============================================================================

#include "ReShade.fxh"
#include "Includes/bb_ui.fxh"

// The header's version helpers, evaluated at preprocessing time. Each arm of
// every #if SUPPORTED_VERSION chain in the header is compiled by at least one
// reshade-version-range stress permutation (40800/50000/60100/60500/60800).
#if !SUPPORTED_VERSION(3, 0, 0)
#error "bb_ui.fxh harness: ReShade 3.0+ required"
#endif
static const int __harnessReshadeVersionValue = RESHADE_VERSION(4, 3, 0); // 40300

// One live uniform per macro family (representative member of each), so the
// expanded annotations are semantically validated by the compiler. The macro
// bodies already end with ';' — none is added after the macro name.
uniform float __harnessInput < __UNIFORM_INPUT_FLOAT1 > = 0.0;
uniform float __harnessDrag   < __UNIFORM_DRAG_FLOAT1 > = 0.0;
uniform float __harnessSlider < __UNIFORM_SLIDER_FLOAT1 ui_min = 0.0; ui_max = 1.0; > = 0.0;
uniform int   __harnessCombo  < __UNIFORM_COMBO_INT1 ui_items = "A\0B\0"; > = 0;
uniform int   __harnessRadio  < __UNIFORM_RADIO_INT1 ui_items = "A\0B\0"; > = 0;
uniform float3 __harnessColor < __UNIFORM_COLOR_FLOAT3 > = float3(0.0, 0.0, 0.0);
uniform int   __harnessList   < __UNIFORM_LIST_INT1 ui_items = "A\0B\0"; > = 0;

float4 PS_Harness_BBUI(float4 vpos : SV_Position) : SV_Target
{
    // Reference every uniform so nothing is dead in the fixture itself.
    return float4(__harnessInput + __harnessDrag + __harnessSlider
                    + __harnessColor.r, (__harnessCombo + __harnessRadio) * 0.5,
                  __harnessList, __harnessReshadeVersionValue * 0.0);
}

technique __harness_BBUI
{
    pass
    {
        VertexShader = PostProcessVS;
        PixelShader = PS_Harness_BBUI;
    }
}
