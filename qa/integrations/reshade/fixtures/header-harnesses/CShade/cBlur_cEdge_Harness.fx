// ============================================================================
// Header-harness fixture: CShade / cBlur.fxh + CShade / shared/cEdge.fxh
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for the two CShade library
// headers that no in-tree effect includes: the top-level cBlur.fxh (the
// separable Gaussian blur consumer API, distinct from the covered
// shared/cBlur.fxh kernel library) and shared/cEdge.fxh (the edge-detector
// library: DDXY plus bilinear Sobel/Prewitt/Scharr kernels and the Frei-Chen
// detector). This is harness instrumentation, not a shipping shader.
//
// Environment: exactly what CShade's own effects provide. Both headers
// expect the consumer to have included the shared foundation first, exactly
// like cBloom.fx does: cBlur.fxh calls CShade_PadFloat2() and
// CMath_GetGaussian1D() (shared/cMath.fxh), CBlur_GetGaussianOffset()
// (shared/cBlur.fxh) and samples the CShade_SampleColorTex backbuffer
// sampler (shared/cShade.fxh, which also pulls in cMacros/cCamera/
// cComposite/cLens/cBlend); cEdge.fxh calls CShade_PadFloat2(). The feature
// switches (CSHADE_APPLY_*) are left at their documented defaults of 0, the
// same way a blur/edge-only consumer would.
//
// ReShade.fxh is included for PostProcessVS; the CShade chain does not
// include it itself (its effects use CShade_VS_Quad) and the two vertex
// shaders do not conflict.
// ============================================================================

#include "ReShade.fxh"
#include "CShade/shared/cShade.fxh"
#include "CShade/shared/cMath.fxh"
#include "CShade/shared/cBlur.fxh"
#include "CShade/cBlur.fxh"
#include "CShade/shared/cEdge.fxh"

float4 PS_Harness_CShade(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
	const float2 pixelSize = BUFFER_PIXEL_SIZE;

	// CShade/cBlur.fxh: separable Gaussian blur, both orientations, plus the
	// documented Sigma == 0 early-out that passes the texel through.
	float4 blurH = GetGaussianBlur(texcoord, 2.0, true);
	float4 blurV = GetGaussianBlur(texcoord, 2.0, false);
	float4 blurPassthrough = GetGaussianBlur(texcoord, 0.0, true);

	// shared/cEdge.fxh: derivative-based and bilinear-optimized kernels.
	CEdge_Filter ddxy = CEdge_GetDDXY(CShade_SampleColorTex, texcoord);
	CEdge_Filter sobel3 = CEdge_GetBilinearSobel3x3(CShade_SampleColorTex, texcoord, pixelSize);
	CEdge_Filter prewitt3 = CEdge_GetBilinearPrewitt3x3(CShade_SampleColorTex, texcoord, pixelSize);
	CEdge_Filter scharr3 = CEdge_GetBilinearScharr3x3(CShade_SampleColorTex, texcoord, pixelSize);
	CEdge_Filter sobel5 = CEdge_GetBilinearSobel5x5(CShade_SampleColorTex, texcoord, pixelSize);
	CEdge_Filter prewitt5 = CEdge_GetBilinearPrewitt5x5(CShade_SampleColorTex, texcoord, pixelSize);

	// Frei-Chen edge detector (3x3 mask set, projection onto the edge subspace).
	float4 freiChen = CEdge_GetFreiChen(CShade_SampleColorTex, texcoord, pixelSize);

	// Gradient magnitude helper over one exercised kernel pair.
	float3 magnitude = CEdge_GetMagnitudeRGB(sobel3.Gx.rgb, sobel3.Gy.rgb);

	// Fold every exercised path into one deterministic output.
	float4 acc = (blurH + blurV + blurPassthrough + freiChen) * 0.125;
	acc.rgb += (ddxy.Gx.rgb + ddxy.Gy.rgb + magnitude +
		sobel5.Gx.rgb + sobel5.Gy.rgb + prewitt3.Gx.rgb + prewitt3.Gy.rgb +
		scharr3.Gx.rgb + scharr3.Gy.rgb + prewitt5.Gx.rgb + prewitt5.Gy.rgb) * (1.0 / 96.0);
	return saturate(acc);
}

technique __harness_CShade_cBlur_cEdge
{
	pass
	{
		VertexShader = PostProcessVS;
		PixelShader = PS_Harness_CShade;
	}
}
