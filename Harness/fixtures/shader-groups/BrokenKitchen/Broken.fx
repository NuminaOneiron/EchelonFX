/*
 * BrokenKitchen -- a fixture with deliberately planted, documented defects.
 * Every planted defect is listed in manifest.json; the harness self-test
 * asserts that each expected rule fires and that the quality gates fail.
 * This group is SUPPOSED to be broken. Do not fix it.
 *
 * Broken.fx contains COMPILE-BREAKING defects (the file must fail to build):
 *   - missing #include                       -> compile error + missing dependency
 *   - unknown texture format                 -> compile error
 *   - sampler without Texture state          -> compile error (X3012)
 *   - unknown pass state                     -> compile error (X3004)
 *
 * Hazards.fx (same group) compiles cleanly but contains defects only the
 * harness static analysis can detect.
 */

#include "DoesNotExist.fxh"   // missing include

texture2D texBadFormat { Width = 16; Height = 16; Format = RGBA128; };  // invalid format

sampler2D samNoTexture;   // sampler without Texture state

texture2D texBack : COLOR;

float4 BrokenPS(float4 vpos : SV_Position, float2 texcoord : TEXCOORD0) : SV_Target
{
	return float4(1, 0, 0, 1);
}

void BrokenVS(uint id : SV_VertexID, out float4 position : SV_Position, out float2 texcoord : TEXCOORD0)
{
	texcoord.x = (id == 2) ? 2.0 : (id == 1) ? 1.0 : 0.0;
	texcoord.y = (id == 2) ? 2.0 : (id == 1) ? 0.0 : 1.0;
	position = float4(texcoord * float2(2.0, -2.0) + float2(-1.0, 1.0), 0.0, 1.0);
}

technique BrokenKitchen
{
	pass
	{
		VertexShader = BrokenVS;
		PixelShader = BrokenPS;
		BogusState = 1;   // unknown pass state
	}
}
