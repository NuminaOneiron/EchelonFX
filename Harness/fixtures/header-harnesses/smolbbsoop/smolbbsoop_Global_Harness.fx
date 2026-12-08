// ============================================================================
// Header-harness fixture: smolbbsoop / smolbbsoop_Global.fxh (sRGB dispatch)
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for the smolbbsoop
// colour-space dispatch library, which no in-tree effect includes. This is
// harness instrumentation, not a shipping shader; it never runs in a game.
//
// Environment: smolbbsoop_Global.fxh derives _SOOP_COLOUR_SPACE from
// BUFFER_COLOR_SPACE unless the consumer pins it before the include (the
// header's #ifndef _SOOP_COLOUR_SPACE guard is the documented consumer
// override). Because the three dispatch branches expose DIFFERENT function
// sets (notably the scRGB branch names its encode function LinearToSRGB
// while the sRGB/HDR10 branches call theirs LinearTosRGB), no single wrapper
// can compile under every back-buffer colour space the stress matrix
// permutes. This fixture pins the sRGB space and calls its functions;
// sibling fixtures pin scRGB and HDR10.
// ============================================================================

#define _SOOP_COLOUR_SPACE SOOP_SRGB
#include "ReShade.fxh"
#include "smolbbsoop/smolbbsoop/smolbbsoop_Global.fxh"

float4 PS_Harness_Soop_SRGB(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
        const float3 seed = float3(0.25, 0.5, 0.75);
        float3 lin = sRGBToLinear(seed);
        float3 back = LinearTosRGB(lin);
        return float4(back, 1.0);
}

technique __harness_smolbbsoop_Global_srgb
{
        pass
        {
                VertexShader = PostProcessVS;
                PixelShader = PS_Harness_Soop_SRGB;
        }
}
