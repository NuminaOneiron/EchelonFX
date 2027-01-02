// ============================================================================
// Header-harness fixture: Anagrama / sampling.fxh
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for a library header that no
// in-tree effect file includes. This is harness instrumentation, not a
// shipping shader; it never runs in a game and defines no user-facing UI.
//
// Environment: the header needs only the ReShade.fxh buffer macros; the
// sampling functions take the sampler as a parameter, so the fixture provides
// a backbuffer-sized texture + sampler exactly like a real consumer would.
// ============================================================================

#include "ReShade.fxh"
#include "Anagrama/sampling.fxh"

texture __harnessTex < pooled = true; >
{
	Width = BUFFER_WIDTH;
	Height = BUFFER_HEIGHT;
	Format = RGBA8;
};
sampler2D __harnessSampler
{
	Texture = __harnessTex;
	MagFilter = LINEAR;
	MinFilter = LINEAR;
	MipFilter = POINT;
};

float4 PS_Harness_Sampling(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
	// Dual-resolution down/upsample chains at two levels with and without the
	// offset overload, plus the texel fetch helper.
	float3 d1 = Dual::downsample(__harnessSampler, texcoord, 1);
	float3 d2 = Dual::downsample(__harnessSampler, texcoord, 2, float2(1.0, 1.0));
	float3 u1 = Dual::upsample(__harnessSampler, texcoord, 1);
	float3 u2 = Dual::upsample(__harnessSampler, texcoord, 2, float2(1.0, 1.0));
	float4 f = fetch(__harnessSampler, float4(vpos.xy, 0.0, 0.0));

	return float4((d1 + d2 + u1 + u2) * 0.25, f.a);
}

technique __harness_Anagrama_sampling
{
	pass
	{
		VertexShader = PostProcessVS;
		PixelShader = PS_Harness_Sampling;
	}
}
