// ============================================================================
// Header-harness fixture: Daodan / dev/Stats.fxh
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for Daodan's development
// statistics header, which declares shared analysis textures (a mip-mapped
// backbuffer copy plus 1x1 average color / luma / color-temperature
// targets) and the helpers that read them. The header expects a consumer to
// render the statistics into those textures and read them out; this fixture
// provides that consumer's read side. This is harness instrumentation, not a
// shipping shader.
//
// Environment: exactly what the header requires itself. Stats.fxh includes
// ReShade.fxh on its own, declares its namespace-scoped textures and
// samplers (buffer-sized with STATS_MIPLEVEL mips for the copy; 1x1 R16F /
// RGBA8 for the averages) and exposes four read functions. The wrapper pixel
// shader below calls all of them so they are code-generated for every
// compile target.
// ============================================================================

#include "ReShade.fxh"
#include "Daodan/dev/Stats.fxh"

float4 PS_Harness_Daodan_Stats(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
	// Backbuffer copy read at the current pixel (mip 0 of the shared copy).
	float3 original = Stats::OriginalBackBuffer(texcoord);

	// 1x1 analysis targets: average scene color, average luma and average
	// color temperature.
	float3 avgColor = Stats::AverageColor();
	float avgLuma = Stats::AverageLuma();
	float avgColorTemp = Stats::AverageColorTemp();

	// Fold all exercised reads into one deterministic output.
	return float4(
		original * 0.25 + avgColor * 0.25,
		saturate(avgLuma * 0.5 + avgColorTemp * 0.5));
}

technique __harness_Daodan_Stats
{
	pass
	{
		VertexShader = PostProcessVS;
		PixelShader = PS_Harness_Daodan_Stats;
	}
}
