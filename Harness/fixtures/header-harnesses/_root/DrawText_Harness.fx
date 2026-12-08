// ============================================================================
// Header-harness fixture: _root / DrawText.fxh
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for the official ReShade
// font-drawing library (kingreic1992). No in-tree effect includes it. This is
// harness instrumentation, not a shipping shader; it never runs in a game.
//
// Environment: this in-tree revision of DrawText.fxh is the self-contained
// variant — it declares its own 14x7 word-grid font atlas texture (source
// "FontAtlas.png", the header's standard companion, present as
// Textures/FontAtlas.png) and the samplerText sampler itself, so the consumer
// only needs ReShade.fxh (for the BUFFER_* macros used inside the
// DrawText_String macro body and PostProcessVS). The wrapper below recreates
// the header's own documented usage: character arrays built from the __X
// indexing macros, DrawText_String for fixed strings, DrawText_Shift to move
// the cursor, and DrawText_Digit for numeric output.
// ============================================================================

#include "ReShade.fxh"
#include "DrawText.fxh"

float4 PS_Harness_DrawText(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
        float res = 0.0;

        // "Demo Text" — fixed string via the word-grid character macros.
        int line0[9] = { __D, __e, __m, __o, __Space, __T, __e, __x, __t };
        DrawText_String(float2(100.0, 100.0), 32, 1, texcoord, line0, 9, res);

        // Cursor shifting (line/column advance).
        float2 secondLine = DrawText_Shift(float2(100.0, 134.0), int2(0, 1), 18, 1);

        // Numeric output: "Size: 32."
        int line1[6] = { __S, __i, __z, __e, __Colon, __Space };
        DrawText_String(secondLine, 18, 1, texcoord, line1, 6, res);
        float2 digitPos = DrawText_Shift(secondLine, int2(8, 0), 18, 1);
        DrawText_Digit(digitPos, 18, 1, texcoord, 0, 32.0, res);

        return saturate(float4(res.xxx, 1.0));
}

technique __harness_root_DrawText
{
        pass
        {
                VertexShader = PostProcessVS;
                PixelShader = PS_Harness_DrawText;
        }
}
