// ============================================================================
// Header-harness fixture: vort_Shaders / vort_MotionBlur.fxh
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for the high-quality
// feature-aware motion blur module header that no in-tree effect file
// includes. This is harness instrumentation, not a shipping shader; it never
// runs in a game and defines no user-facing UI.
//
// Environment: exactly what a real consumer provides. vort_MotionBlur.fxh
// declares its own tile/motion/prev-frame textures, samplers, storage objects
// and complete shader entry points (MotBlur::PS_TileDownHor, PS_TileDownVert,
// PS_NeighbourMax, PS_Blur, PS_PrevFeat, PS_PrevMV, PS_Draw and the
// CS_NextMV<256,1> compute shader). The includer has to
//   - define V_ENABLE_MOT_BLUR 2 ("enable high quality Motion Blur" per the
//     help guide) so vort_Motion_UI.fxh declares the UI_MB_MaxSamples /
//     UI_MB_BlurMult uniforms the entry points read, and
//   - pin the motion-vector settings to the documented defaults
//     (V_MV_MODE 1 = the header's own motion vectors, which provides the
//     MotVectTexVort sampler that MotBlur::GetMotion reads through).
// ReShade.fxh is deliberately NOT included: the runtime injects the buffer
// macros as built-in preprocessor definitions, and vort_Defs.fxh provides its
// own global PostProcessVS identical to ReShade.fxh's -- including both makes
// every `VertexShader = PostProcessVS` pass state ambiguous (error X3067).
//
// The pass list below is the header's own PASS_MOT_BLUR macro written out
// explicitly, with one deliberate difference required by the harness's 9-target
// compile matrix: the CS_NextMV compute pass is guarded with the header's own
// CAN_COMPUTE macro (__RENDERER__ >= 0xB000, exactly the idiom vort_Defs.fxh
// provides and that USE_HQ_MB builds on). Unguarded, the compute pass cannot
// exist on the D3D9/D3D10 informational targets at all; guarded, every entry
// point of the header is code-generated on all compute-capable targets
// (D3D11/12, GL 4.6, Vulkan) while the pixel passes cover the rest.
// ============================================================================

#define V_ENABLE_MOT_BLUR 2
#define V_MV_MODE 1
#define V_MV_USE_REST 0
#define V_MV_DEBUG 0
#define V_MB_USE_MIN_FILTER 0

#include "vort_Shaders/Includes/vort_MotionBlur.fxh"

technique __harness_vort_Shaders_MotionBlur
{
        pass { VertexShader = PostProcessVS; PixelShader = MotBlur::PS_TileDownHor; RenderTarget = MotBlur::TileFstTex; }
        pass { VertexShader = PostProcessVS; PixelShader = MotBlur::PS_TileDownVert; RenderTarget = MotBlur::TileSndTex; }
        pass { VertexShader = PostProcessVS; PixelShader = MotBlur::PS_NeighbourMax; RenderTarget = MotBlur::NeighMaxTex; }
#if CAN_COMPUTE
        pass { ComputeShader = MotBlur::CS_NextMV<GS_X, GS_Y>; DispatchSizeX = CEIL_DIV(BUFFER_WIDTH, GS_X); DispatchSizeY = CEIL_DIV(BUFFER_HEIGHT, GS_Y); }
#endif
        pass { VertexShader = PostProcessVS; PixelShader = MotBlur::PS_Blur; RenderTarget = MotBlur::BlurTex; }
        pass { VertexShader = PostProcessVS; PixelShader = MotBlur::PS_PrevFeat; RenderTarget0 = MotBlur::PrevCTex; RenderTarget1 = MotBlur::PrevZTex; }
        pass { VertexShader = PostProcessVS; PixelShader = MotBlur::PS_PrevMV; RenderTarget0 = MotBlur::PrevMVTex; RenderTarget1 = MotBlur::PrevMaxTex; RenderTarget2 = MotBlur::NextMVTex; RenderTarget3 = MotBlur::NextMaxTex; }
        pass { VertexShader = PostProcessVS; PixelShader = MotBlur::PS_Draw; }
}
