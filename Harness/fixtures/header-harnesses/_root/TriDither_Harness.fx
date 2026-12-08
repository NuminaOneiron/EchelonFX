// ============================================================================
// Header-harness fixture: _root / TriDither.fxh
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for the triangular-PDF
// dithering helper (The Sandvich Maker / TreyM port), which no in-tree effect
// includes (the SHADERDECK group ships an independent copy). This is harness
// instrumentation, not a shipping shader; it never runs in a game.
//
// Environment: the header declares its own timer-driven uniform
// (DitherTimer < source = "timer" >) and its helper noise functions take the
// coordinate/time as parameters, so the consumer only needs ReShade.fxh for
// PostProcessVS and BUFFER_COLOR_BIT_DEPTH. The wrapper calls the documented
// entry point TriDither(color, uv, bits) for both a fixed 8-bit target depth
// and the runtime bit depth, plus the underlying rand21/rand11/permute
// helpers, so they are code-generated for every compile target.
// ============================================================================

#include "ReShade.fxh"
#include "TriDither.fxh"

float4 PS_Harness_TriDither(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
        const float3 seed = float3(0.25, 0.5, 0.75);

        // Documented usage: dither to a fixed bit depth and to the runtime
        // back buffer depth as the last operation before output.
        float3 dither8 = TriDither(seed, texcoord, 8);
        float3 ditherRuntime = TriDither(seed, texcoord, BUFFER_COLOR_BIT_DEPTH);

        // Underlying noise helpers.
        float r21 = rand21(texcoord);
        float r11 = rand11(r21);
        float perm = permute(r11 * 289.0);

        return float4(seed + (dither8 + ditherRuntime) * 0.5, 1.0) * 0.5
             + float4(r21, r11, perm, 1.0) * 0.25;
}

technique __harness_root_TriDither
{
        pass
        {
                VertexShader = PostProcessVS;
                PixelShader = PS_Harness_TriDither;
        }
}
