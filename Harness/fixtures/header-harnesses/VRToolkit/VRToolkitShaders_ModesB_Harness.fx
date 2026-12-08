// ============================================================================
// Header-harness fixture: VRToolkit / VRToolkitShaders.fxh (mode set B)
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for the second main mode
// combination of the VR Toolkit shader set. Mode set A
// (VRToolkitShaders_Harness.fx) covers Filmic Anamorph Sharpen + LUT + FXAA
// + dither + center mask; this fixture covers the complementary main
// selection: AMD CAS sharpening (VRT_SHARPENING_MODE 2), contrast &
// saturation color correction (VRT_COLOR_CORRECTION_MODE 2), with dithering,
// antialiasing and the center mask left off. Together the two fixtures
// exercise every VRT_* mode selector's non-zero value at least once and its
// documented default otherwise, mirroring the two purpose-built harnesses
// previously used to verify this header.
//
// Environment: identical to mode set A (ReShade.fxh + ReShadeUI.fxh, the two
// backbuffer samplers declared before the include). The wrapper also calls
// the always-defined ApplySRGBCurve helper.
// ============================================================================

#include "ReShade.fxh"
#include "ReShadeUI.fxh"

texture __harnessScalableTex { Width = BUFFER_WIDTH; Height = BUFFER_HEIGHT; Format = RGBA8; };
sampler backBufferSampler { Texture = ReShade::BackBufferTex; };
sampler backBufferSamplerScalable { Texture = __harnessScalableTex; };

#define VRT_SHARPENING_MODE 2
#define VRT_COLOR_CORRECTION_MODE 2

#include "VRToolkit/VRToolkitShaders.fxh"

float4 PS_Harness_VRToolkit_B(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
        // CAS operates on the real backbuffer; contrast/saturation afterwards.
        float4 color = tex2D(backBufferSampler, texcoord);
        color.rgb = ApplySRGBCurve(color.rgb);
        color.rgb = CASPass(color, vpos, texcoord);
        color.rgb = ContrastColorPass(color, vpos, texcoord);
        return saturate(color);
}

technique __harness_VRToolkit_ShadersB
{
        pass
        {
                VertexShader = PostProcessVS;
                PixelShader = PS_Harness_VRToolkit_B;
        }
}
