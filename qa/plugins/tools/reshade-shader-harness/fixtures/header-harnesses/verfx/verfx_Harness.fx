// ============================================================================
// Header-harness fixture: verfx / verfx.fxh
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for the verfx YIQ
// composite-video helper library (vertver's "faithful retro shaders"), which
// no in-tree effect includes. This is harness instrumentation, not a shipping
// shader; it never runs in a game.
//
// Environment: verfx.fxh is a pure-function library (RGB<->YIQ matrices, NTSC
// band-limit decay, the SM3-safe float-hash carrier and noise, and the three
// 32-tap FIR tables). The consumer provides the field/frame timing input:
// like a composite-video consumer, the fixture derives the field index from
// a timer uniform and calls the helpers with pixel coordinates, so every
// function and FIR table is code-generated for all compile targets.
// ============================================================================

#include "ReShade.fxh"
#include "verfx/verfx.fxh"

uniform float __harness_Timer < source = "timer"; >;

float4 PS_Harness_Verfx(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
        const float3 seed = float3(0.25, 0.5, 0.75);

        // Color-space conversion pair.
        float3 yiq = rgb_to_yiq(seed);
        float3 back = yiq_to_rgb(yiq);

        // NTSC band-limit decay for the Y/I/Q channels.
        float decayY = ntsc_fir_decay(NTSC_FREQ_Y);
        float decayI = ntsc_fir_decay(NTSC_FREQ_I);
        float decayQ = ntsc_fir_decay(NTSC_FREQ_Q);

        // Field-sequential carrier + noise driven by the timer input.
        float field = floor((__harness_Timer * 0.016) % 4.0);
        float2 carrier = ntsc_carrier(vpos.xy, field);
        float noise = ntsc_noise(vpos.xy, field);

        // FIR filter tables (accumulated so all 32 taps are live code).
        float fy = 0.0, fi = 0.0, fq = 0.0;
        for (int i = 0; i < 32; i++)
        {
                fy += fir_y[i];
                fi += fir_i[i];
                fq += fir_q[i];
        }

        return float4((back + yiq) * 0.5, 1.0) * 0.5
             + float4(decayY + fy * 0.1, decayI + fi * 0.1, decayQ + fq * 0.1, 1.0) * 0.25
             + float4(carrier * 0.25, noise * 0.25, 0.0) * 0.25;
}

technique __harness_verfx_verfx
{
        pass
        {
                VertexShader = PostProcessVS;
                PixelShader = PS_Harness_Verfx;
        }
}
