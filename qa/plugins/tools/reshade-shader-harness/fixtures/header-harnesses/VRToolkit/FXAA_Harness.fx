// ============================================================================
// Header-harness fixture: VRToolkit / FXAA.fxh (direct)
// ----------------------------------------------------------------------------
// Purpose: direct compile and static-analysis coverage for the toolkit's
// NVIDIA FXAA 3.11 port. VRToolkitShaders_Harness.fx already pulls the header
// in through VRToolkitShaders.fxh (VRT_ANTIALIASING_MODE 1); this fixture
// covers it directly with the documented FXAA integration environment from
// the header's own integration checklist: pick an API configuration
// (FXAA_PC 1 / FXAA_HLSL_3 1), a quality preset, FXAA_GREEN_AS_LUMA to
// avoid the RGBL alpha requirement, then call FxaaPixelShader from a wrapper
// pixel shader with a bilinear sampler. Console-only inputs are passed as
// zeros, exactly like the toolkit's own FXAAPixelShader wrapper.
// ============================================================================

#include "ReShade.fxh"

#define FXAA_PC 1
#define FXAA_HLSL_3 1
#define FXAA_QUALITY__PRESET 12
#define FXAA_GREEN_AS_LUMA 1

#include "VRToolkit/FXAA.fxh"

texture __harnessTex { Width = BUFFER_WIDTH; Height = BUFFER_HEIGHT; Format = RGBA8; };
sampler __harnessSampler { Texture = __harnessTex; MagFilter = LINEAR; MinFilter = LINEAR; MipFilter = POINT; };

float4 PS_Harness_VRToolkit_FXAA(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
        return FxaaPixelShader(
                texcoord,                  // pos
                0,                         // fxaaConsolePosPos (console only)
                __harnessSampler,          // tex
                __harnessSampler,          // fxaaConsole360TexExpBiasNegOne (360 only)
                __harnessSampler,          // fxaaConsole360TexExpBiasNegTwo (360 only)
                BUFFER_PIXEL_SIZE,         // fxaaQualityRcpFrame
                0,                         // fxaaConsoleRcpFrameOpt (console only)
                0,                         // fxaaConsoleRcpFrameOpt2 (console only)
                0,                         // fxaaConsole360RcpFrameOpt2 (360 only)
                0.75,                      // fxaaQualitySubpix
                0.166,                     // fxaaQualityEdgeThreshold
                0.0625,                    // fxaaQualityEdgeThresholdMin
                0,                         // fxaaConsoleEdgeSharpness (console only)
                0,                         // fxaaConsoleEdgeThreshold (console only)
                0,                         // fxaaConsoleEdgeThresholdMin (console only)
                0                          // fxaaConsole360ConstDir (360 only)
        );
}

technique __harness_VRToolkit_FXAA
{
        pass
        {
                VertexShader = PostProcessVS;
                PixelShader = PS_Harness_VRToolkit_FXAA;
        }
}
