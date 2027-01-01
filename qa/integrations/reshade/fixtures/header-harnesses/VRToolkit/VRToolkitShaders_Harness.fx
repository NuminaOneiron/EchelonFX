// ============================================================================
// Header-harness fixture: VRToolkit / VRToolkitShaders.fxh (mode set A)
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for the VR Toolkit shader
// set, which has no in-tree includer. This is harness instrumentation, not a
// shipping shader; it never runs in a game.
//
// Environment: exactly the environment the toolkit's own main effect
// provides:
//   * ReShade.fxh + ReShadeUI.fxh (the __UNIFORM_SLIDER_FLOAT1 /
//     __UNIFORM_INPUT_BOOL1 annotation macros the header uses),
//   * the backBufferSampler and backBufferSamplerScalable samplers declared
//     BEFORE the include (the header's functions reference them at parse
//     time; the "scalable" sampler is the toolkit's resolution-scaling
//     intermediate buffer),
//   * the VRT_* configuration selects mode set A: center mask ON, Filmic
//     Anamorph Sharpen (VRT_SHARPENING_MODE 1), LUT color correction
//     (VRT_COLOR_CORRECTION_MODE 1, using the header's default lut.png, the
//     toolkit's standard LUT at Textures/VRToolkit/lut.png), dithering ON and
//     FXAA ON (VRT_ANTIALIASING_MODE 1, which also pulls in FXAA.fxh).
// The toolkit's PS_* functions take the backbuffer color as a plain first
// parameter, so — exactly like the toolkit's documented consumers — the
// wrapper fetches the color and passes it in (they cannot be wired into a
// pass directly: their unsig'd color parameter fails entry-point semantic
// validation). The always-defined ApplySRGBCurve helpers are exercised too.
// Mode set B (CAS sharpening + contrast/saturation) lives in the sibling
// VRToolkitShaders_ModesB_Harness.fx fixture.
// ============================================================================

#include "ReShade.fxh"
#include "ReShadeUI.fxh"

texture __harnessScalableTex { Width = BUFFER_WIDTH; Height = BUFFER_HEIGHT; Format = RGBA8; };
sampler backBufferSampler { Texture = ReShade::BackBufferTex; };
sampler backBufferSamplerScalable { Texture = __harnessScalableTex; };

#define VRT_USE_CENTER_MASK 1
#define VRT_SHARPENING_MODE 1
#define VRT_COLOR_CORRECTION_MODE 1
#define VRT_DITHERING 1
#define VRT_ANTIALIASING_MODE 1

#include "VRToolkit/VRToolkitShaders.fxh"

float4 PS_Harness_VRToolkit_A(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
        // Toolkit pipeline order: fetch the scalable buffer, sharpen, color
        // correct (LUT), antialias (FXAA), dither, and mask to the headset's
        // circular visible area.
        float4 color = tex2D(backBufferSamplerScalable, texcoord);
        color.rgb = ApplySRGBCurve_Fast(color.rgb);
        color.rgb = FilmicAnamorphSharpenPS(color, vpos, texcoord);
        color.rgb = PS_LUT_Apply(color, vpos, texcoord);
        color = FXAAPixelShader(vpos, texcoord);
        color.rgb += ScreenSpaceDither(vpos.xy);
        color.rgb *= CircularMask(texcoord);
        return saturate(color);
}

technique __harness_VRToolkit_ShadersA
{
        pass
        {
                VertexShader = PostProcessVS;
                PixelShader = PS_Harness_VRToolkit_A;
        }
}
