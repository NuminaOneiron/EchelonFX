// ============================================================================
// Header-harness fixture: ReShade_HDR_shaders / lilium__include/draw_text_fix.fxh
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for lilium's DrawText
// (kingeric1992, MIT) fix/mod header, which no in-tree .fx effect includes
// (its only consumer, upstream lilium__tone_mapping.fx, includes it behind
// the non-default SHOW_ADAPTIVE_MAX_NITS == YES preprocessor definition).
// This is harness instrumentation, not a shipping shader; it never runs in a
// game.
//
// Environment: the header is standalone — it only needs the compiler-provided
// buffer macros (BUFFER_WIDTH/BUFFER_HEIGHT) and declares its own font atlas
// texture + sampler (Textures/ReShade_HDR_shaders/lilium__font_atlas.png,
// 512x512, matching the declared size). The `#include "lilium__DrawText_fix.fxh"`
// inside the header sits in its commented-out sample-usage block, so no other
// file is needed. The fixture adds ReShade.fxh for the standard PostProcessVS
// pass vertex shader.
//
// The wrapper pixel shader follows the header's documented sample usage:
// DrawTextString (statement macro) on a string array, DrawTextShift for line
// offsets, and DrawTextDigit for numeric output, so every public entry point
// is code-generated for each compile target.
// ============================================================================

#include "ReShade.fxh"
#include "ReShade_HDR_shaders/lilium__include/draw_text_fix.fxh"

float4 PS_Harness_DrawTextFix(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
        // "Demo Text" in the header's string-array format (sample usage).
        int line0[9] = { __D, __e, __m, __o, __Space, __T, __e, __x, __t };

        float4 res = 0.f;

        DrawTextString(float2(100.f, 100.f), 32.f, 1.f, texcoord, line0, 9, res, 1.f);

        // Line shift helper followed by the digit renderer on the shifted
        // position (sample usage pattern).
        float2 shifted = DrawTextShift(float2(100.f, 134.f), int2(0, 1), 18.f, 1.f);

        DrawTextDigit(shifted, 18.f, 1.f, texcoord, 0, 42.f, res, 1.f);

        return res;
}

technique __harness_ReShade_HDR_shaders_draw_text_fix
{
        pass
        {
                VertexShader = PostProcessVS;
                PixelShader = PS_Harness_DrawTextFix;
        }
}
