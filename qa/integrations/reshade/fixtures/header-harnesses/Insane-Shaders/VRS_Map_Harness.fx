// ============================================================================
// Header-harness fixture: Insane-Shaders / VRS_Map.fxh
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for Lord of Lunacy's
// Variable Rate Shading map helper (a ReShade FX port of AMD FidelityFX
// Variable Shading), the consumer-side library of the VRS framework whose
// generator effect ships outside this tree. This is harness instrumentation,
// not a shipping shader.
//
// Environment: exactly what the header's own documented usage requires. The
// header is wrapped around a compatibility contract: the consumer copies the
// "Common Intercept Code" from the header's leading #if 0 documentation
// block, which defines __SUPPORTED_VRS_MAP_COMPATIBILITY__ before including
// the header (without it the version check marks the library incompatible
// and compiles nothing but a stub). The header then selects its real API on
// compute-capable renderers (D3D11/D3D12/GL 4.3+/Vulkan) and a
// reduced-signature stub branch otherwise (D3D9/D3D10); notably the stub
// branch has no five-argument DebugImage overload, so a consumer that wants
// to compile everywhere guards that call with the header's own _VRS_COMPUTE
// capability define, as done below. The real branch declares the VRS map and
// update-flag textures, their samplers, the framecount uniform and the
// shading-rate constants (VRS_RATE_*, VRS_MAKE_SHADING_RATE).
// ============================================================================

#define __SUPPORTED_VRS_MAP_COMPATIBILITY__ 11

#include "ReShade.fxh"
#include "Insane-Shaders/VRS_Map.fxh"

float4 PS_Harness_VRS_Map(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
	float3 image = tex2D(ReShade::BackBuffer, texcoord).rgb;

	// Shading-rate queries: the current overloads taking an explicit off-rate
	// (uniform-driven cutoff and fixed cutoff) ...
	uint rateOff = VRS_Map::ShadingRate(texcoord, true, VRS_RATE_2X2);
	uint rateCustom = VRS_Map::ShadingRate(texcoord, 0.1, true, VRS_RATE_1X1);

	// ... and the deprecated two/three-argument forms kept for older
	// consumers (present in both the real and the stub branch).
	uint rateLegacy = VRS_Map::ShadingRate(texcoord, true);
	uint rateLegacyCustom = VRS_Map::ShadingRate(texcoord, 0.1, true);

	// Debug view of the generated shading-rate map. The five-argument form
	// only exists on compute-capable renderers; the stub branch provides the
	// four-argument form, so branch on the header's capability define.
	float3 debugView;
#if _VRS_COMPUTE
	debugView = VRS_Map::DebugImage(image, texcoord, 0.1, VRS_RATE_1X1, true);
#else
	debugView = VRS_Map::DebugImage(image, texcoord, 0.1, true);
#endif

	// Fold every exercised path into one deterministic output; the rate
	// encodings (x << 2 | y) all stay well below 16.
	float rateSum = float(rateOff + rateCustom + rateLegacy + rateLegacyCustom) * (1.0 / 64.0);
	return float4(lerp(image, debugView, 0.5) + rateSum * 0.25, 1.0);
}

technique __harness_Insane_VRS_Map
{
	pass
	{
		VertexShader = PostProcessVS;
		PixelShader = PS_Harness_VRS_Map;
	}
}
