/*
 * Helper include for the MinimalValid harness fixture.
 */

// Standard fullscreen-triangle vertex shader (the canonical ReShade idiom).
void PostProcessVS(uint id : SV_VertexID, out float4 position : SV_Position, out float2 texcoord : TEXCOORD0)
{
	texcoord.x = (id == 2) ? 2.0 : (id == 1) ? 1.0 : 0.0;
	texcoord.y = (id == 2) ? 2.0 : (id == 1) ? 0.0 : 1.0;
	position = float4(texcoord * float2(2.0, -2.0) + float2(-1.0, 1.0), 0.0, 1.0);
}

float3 AdjustContrast(float3 color, float contrast)
{
	return saturate(lerp(0.5, color, contrast));
}

float ReShadeHelper(float2 pixel)
{
	return pixel.x * BUFFER_RCP_WIDTH + pixel.y * BUFFER_RCP_HEIGHT;
}
