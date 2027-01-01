// ============================================================================
// Header-harness fixture: smolbbsoop / smolbbsoop_Global.fxh (scRGB dispatch)
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for the scRGB branch of the
// smolbbsoop colour-space dispatch library. See smolbbsoop_Global_Harness.fx
// for the environment rationale: the consumer pins _SOOP_COLOUR_SPACE before
// including the header because the branches expose different function sets.
// This fixture pins scRGB and calls its Reinhard / LinearToSRGB /
// InvReinhard / sRGBToLinear set.
// ============================================================================

#define _SOOP_COLOUR_SPACE SOOP_SCRGB
#include "ReShade.fxh"
#include "smolbbsoop/smolbbsoop/smolbbsoop_Global.fxh"

float4 PS_Harness_Soop_SCRGB(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
        const float3 seed = float3(0.25, 0.5, 0.75);
        float3 reinhard = Reinhard(seed);
        float3 srgb = LinearToSRGB(reinhard);
        float3 inv = InvReinhard(srgb);
        float3 lin = sRGBToLinear(inv);
        return float4((reinhard + srgb + inv + lin) * 0.25, 1.0);
}

technique __harness_smolbbsoop_Global_scrgb
{
        pass
        {
                VertexShader = PostProcessVS;
                PixelShader = PS_Harness_Soop_SCRGB;
        }
}
