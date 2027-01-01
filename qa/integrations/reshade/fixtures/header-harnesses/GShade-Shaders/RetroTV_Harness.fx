// ============================================================================
// Header-harness fixture: GShade-Shaders / RetroTV.fxh
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for GShade's RetroTV module,
// an NTSC signal simulation chain (encode / decode / display per input mode)
// that ships as a header expecting the consumer to provide its render-target
// textures, mask textures and samplers and to wire the entry points into
// techniques (the effect file that did this lives outside this tree). This is
// harness instrumentation, not a shipping shader.
//
// Environment: exactly what the header requires itself. Its pixel shaders
// reference samplerTarget0, samplerTarget1, sampler_pixel_mask and
// sampler_tv_border, and the FX compiler is single-pass, so those textures
// and samplers must be declared BEFORE the header is included. The header
// itself contributes the uniforms, the RetroTV_VS vertex shader (which also
// produces the pix_no / mask_uv coordinates its pixel shaders consume) and
// the nine pixel shaders.
//
// Wiring: one technique per input mode, exactly like the original consumer —
// RF, Composite and S-Video run signal encode (to target1), decode (to
// target0), final compose (to target1) and the geometric TV curvature pass
// (to screen); VGA quantizes straight to target1 and then curves to screen.
// Every pass reads a texture it does not write in the same pass.
// ============================================================================

#include "ReShade.fxh"

// Intermediate render targets for the NTSC signal chain (RGBA16F keeps the
// encoded signal and decoded YIQ values out of the [0, 1] clamp).
texture2D target0 { Width = BUFFER_WIDTH; Height = BUFFER_HEIGHT; Format = RGBA16F; };
texture2D target1 { Width = BUFFER_WIDTH; Height = BUFFER_HEIGHT; Format = RGBA16F; };
sampler2D samplerTarget0 { Texture = target0; };
sampler2D samplerTarget1 { Texture = target1; };

// CRT look-up images shipped with the GShade package.
texture pixel_mask < source = "pixelmask_960x480.png"; > { Format = RGBA8; };
texture tv_border < source = "TV_Border.png"; > { Format = RGBA8; };
sampler2D sampler_pixel_mask { Texture = pixel_mask; };
sampler2D sampler_tv_border { Texture = tv_border; };

#include "GShade-Shaders/RetroTV.fxh"

technique __harness_GShade_RetroTV_RF
{
	pass
	{
		VertexShader = RetroTV_VS;
		PixelShader = RFEncodePS;
		RenderTarget = target1;
	}
	pass
	{
		VertexShader = RetroTV_VS;
		PixelShader = RFDecodePS;
		RenderTarget = target0;
	}
	pass
	{
		VertexShader = RetroTV_VS;
		PixelShader = CompositeFinalPS;
		RenderTarget = target1;
	}
	pass
	{
		VertexShader = PostProcessVS;
		PixelShader = TVCurvaturePS;
	}
}

technique __harness_GShade_RetroTV_Composite
{
	pass
	{
		VertexShader = RetroTV_VS;
		PixelShader = CompositeEncodePS;
		RenderTarget = target1;
	}
	pass
	{
		VertexShader = RetroTV_VS;
		PixelShader = CompositeDecodePS;
		RenderTarget = target0;
	}
	pass
	{
		VertexShader = RetroTV_VS;
		PixelShader = CompositeFinalPS;
		RenderTarget = target1;
	}
	pass
	{
		VertexShader = PostProcessVS;
		PixelShader = TVCurvaturePS;
	}
}

technique __harness_GShade_RetroTV_SVideo
{
	pass
	{
		VertexShader = RetroTV_VS;
		PixelShader = SVideoEncodePS;
		RenderTarget = target1;
	}
	pass
	{
		VertexShader = RetroTV_VS;
		PixelShader = SVideoDecodePS;
		RenderTarget = target0;
	}
	pass
	{
		VertexShader = RetroTV_VS;
		PixelShader = SVideoFinalPS;
		RenderTarget = target1;
	}
	pass
	{
		VertexShader = PostProcessVS;
		PixelShader = TVCurvaturePS;
	}
}

technique __harness_GShade_RetroTV_VGA
{
	pass
	{
		VertexShader = RetroTV_VS;
		PixelShader = VGAFinalPS;
		RenderTarget = target1;
	}
	pass
	{
		VertexShader = PostProcessVS;
		PixelShader = TVCurvaturePS;
	}
}
