// ============================================================================
// Header-harness fixture: Depth3D / AXAA.fxh
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for the FXAA3.11 + AXAA
// (Adaptive approXimate Anti-Aliasing, BlueSkyDefender port), which no
// in-tree effect includes. This is harness instrumentation, not a shipping
// shader; it never runs in a game.
//
// Environment: AXAA.fxh expects the includer to provide the ReShade.fxh
// buffer macros (it uses BUFFER_RCP_WIDTH/BUFFER_RCP_HEIGHT through its Pix
// macro) and to pass the sampler to blur. The fixture declares a
// backbuffer-sized texture + sampler (like any real consumer) and calls the
// public surface: AXAA() in both SDR and HDR modes, the Max3_AXAA luma
// helper, the LerpR HDR-safe channel blend, and the FxaaTexOff / FxaaTexGrad
// / FxaaTexLod fetch helpers, so all of them are code-generated for every
// compile target. (The header's own __RENDERER__/__RESHADE__ switches are
// exercised by the compile matrix and stress permutations.)
// ============================================================================

#include "ReShade.fxh"
#include "Depth3D/AXAA.fxh"

texture __harnessTex { Width = BUFFER_WIDTH; Height = BUFFER_HEIGHT; Format = RGBA8; };
sampler __harnessSampler { Texture = __harnessTex; };

float4 PS_Harness_AXAA(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
        // The port's entry point, in both documented HDR_Mode variants.
        float4 aaSDR = AXAA(__harnessSampler, texcoord, false);
        float4 aaHDR = AXAA(__harnessSampler, texcoord, true);

        // Public helpers of the port.
        float lumaMax = Max3_AXAA(aaSDR.rgb);
        float3 lerped = LerpR(aaSDR.rgb, aaHDR.rgb, 0.5);
        float4 offset = FxaaTexOff(__harnessSampler, texcoord, int2(1, 1));
        float4 grad = FxaaTexGrad(__harnessSampler, texcoord, Pix);
        float4 lod = FxaaTexLod(__harnessSampler, texcoord);

        return (aaSDR + aaHDR + lod) * 0.25
             + float4(lerped + (lumaMax + offset.r + grad.g) * 0.01, 1.0) * 0.25;
}

technique __harness_Depth3D_AXAA
{
        pass
        {
                VertexShader = PostProcessVS;
                PixelShader = PS_Harness_AXAA;
        }
}
