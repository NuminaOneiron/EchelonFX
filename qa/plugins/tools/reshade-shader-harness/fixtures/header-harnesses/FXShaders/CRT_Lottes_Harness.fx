// ============================================================================
// Header-harness fixture: FXShaders / CRT_Lottes.fxh
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for Timothy Lottes' public
// domain CRT scalar (luluco250's ReShade-compatible copy), which no in-tree
// effect file includes. This is harness instrumentation, not a shipping
// shader; it never runs in a game and defines no user-facing UI.
//
// Environment: exactly what the header requires itself. The library is fully
// preprocessor-configured, so the includer must pin the GPU/HLSL portability
// layer and the feature switches (mask type, warp, tone/contrast/saturation
// processing) BEFORE including it, exactly like a real consumer. The filter
// entry point CrtsFilter() requires the consumer to set up the fetch hook
// "CrtsF3 CrtsFetch(CrtsF2 uv)" BEFORE the header is included (the header's
// function bodies call it and the FX compiler is single-pass), so this
// fixture declares a pooled low-resolution input texture + sampler and the
// fetch function first, following the documented usage notes in the header.
// ============================================================================

#define CRTS_GPU 1
#define CRTS_HLSL 1
#define CRTS_DEBUG 0
#define CRTS_2_TAP 0
#define CRTS_WARP 1
#define CRTS_MASK_GRILLE 1
#define CRTS_TONE 1
#define CRTS_CONTRAST 1
#define CRTS_SATURATION 1

#include "ReShade.fxh"

// Low-resolution input the filter is documented to expect ("Make sure input
// to this filter is already low-resolution").
texture __harness_CrtInputTex < pooled = true; >
{
	Width = BUFFER_WIDTH / 2;
	Height = BUFFER_HEIGHT / 2;
	Format = RGBA8;
};
sampler2D __harness_CrtInputSampler
{
	Texture = __harness_CrtInputTex;
	MagFilter = LINEAR;
	MinFilter = LINEAR;
	MipFilter = POINT;
};

// The fetch hook CrtsFilter() calls for every tap; must return linear color.
// (Plain float2/float3 spelling: the CrtsF2/CrtsF3 aliases are only defined
// by the header itself, which comes after this hook.)
float3 CrtsFetch(float2 uv)
{
	return tex2D(__harness_CrtInputSampler, uv).rgb;
}

#include "FXShaders/CRT_Lottes.fxh"

float4 PS_Harness_CRT_Lottes(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
	// Output geometry is the backbuffer; the virtual input is half that size.
	const float2 outputSize = float2(BUFFER_WIDTH, BUFFER_HEIGHT);
	const float2 inputSize = outputSize * 0.5;

	// Tonal control constants (GPU variant kept in the header for prototyping;
	// real ports compute these on the CPU and pass them in).
	CrtsF4 tone = CrtsTone(1.0, 0.0, 0.70, 0.50);

	// Phosphor mask lookup with the same dark exposure CrtsFilter() uses.
	CrtsF3 mask = CrtsMask(vpos.xy, 0.50);

	// Full 8-tap filter entry with light screen warp enabled.
	CrtsF3 filtered = CrtsFilter(
		vpos.xy,
		inputSize / outputSize,
		inputSize * 0.5,
		1.0 / inputSize,
		1.0 / outputSize,
		2.0 / outputSize,
		inputSize.y,
		float2(1.0 / 64.0, 1.0 / 64.0), // light warping
		0.70,                            // scanline thinness (recommended default)
		-2.5,                            // horizontal blur (default)
		0.50,                            // mask amount (recommended default)
		tone);

	// Fold both exercised paths into one deterministic output.
	return float4(saturate(filtered + mask * 0.125), 1.0);
}

technique __harness_FXShaders_CRT_Lottes
{
	pass
	{
		VertexShader = PostProcessVS;
		PixelShader = PS_Harness_CRT_Lottes;
	}
}
