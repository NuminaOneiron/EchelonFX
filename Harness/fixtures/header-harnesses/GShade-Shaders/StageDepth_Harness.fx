// ============================================================================
// Header-harness fixture: GShade-Shaders / StageDepth.fxh
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for GShade's StageDepth
// module (Marot Satil's depth-gated image layer), which ships as a
// parameterized "summoning" macro instead of a complete effect. This is
// harness instrumentation, not a shipping shader.
//
// Environment: exactly what the header requires itself. The macro body calls
// BLENDING_COMBO() and ComHeaders::Blending::Blend(), which live in the
// ComHeaders Blending.fxh at the shaders root, so a real consumer includes
// that first (this is also how GShade's own composition shaders consume the
// blending library). STAGEDEPTH_SUMMONING() takes the layer texture name,
// source file, declared size and format plus every uniform name, the pixel
// shader name and the technique name; the shipped LayerStage.png stage image
// (3840x2160) is used so the declared size matches the real file, and the
// technique name parameter keeps the reserved __harness_ prefix.
// ============================================================================

#include "ReShade.fxh"
#include "Blending.fxh"
#include "GShade-Shaders/StageDepth.fxh"

STAGEDEPTH_SUMMONING(
        __harness_StageDepthTex,
        "LayerStage.png",
        3840,
        2160,
        RGBA8,
        __harness_StageDepthSampler,
        StageDepth_Saturation,
        StageDepth_Brightness,
        StageDepth_BlendMode,
        "StageDepth (harness)",
        StageDepth_Opacity,
        StageDepth_Depth,
        STAGEDEPTH_SCALE,
        StageDepth_ScaleX,
        StageDepth_ScaleY,
        StageDepth_PosX,
        StageDepth_PosY,
        StageDepth_SnapRotate,
        StageDepth_Rotate,
        StageDepth_InvertDepth,
        PS_StageDepth,
        __harness_GShade_StageDepth)
