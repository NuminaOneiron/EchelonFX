// ============================================================================
// Header-harness fixture: GShade-Shaders / Spotlight.fxh
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for GShade's Spotlight module
// (ninjafada & Marot Satil's depth-aware flashlight, based on luluco250's
// Flashlight), which ships as a parameterized "summoning" macro instead of a
// complete effect. This is harness instrumentation, not a shipping shader.
//
// Environment: exactly what the header requires itself. The header declares
// its own sColor sampler over ReShade::BackBufferTex at file scope, so the
// includer must include ReShade.fxh BEFORE the header. SPOTLIGHT_SUMMONING()
// then generates the uniforms, the Spotlight_PS pixel shader and the
// technique from its macro parameters; the technique name arrives through
// the Spotlight_Name parameter, which keeps the reserved __harness_ prefix.
// ============================================================================

#include "ReShade.fxh"
#include "GShade-Shaders/Spotlight.fxh"

SPOTLIGHT_SUMMONING(
	"Spotlight (harness)",
	Spotlight_Center_X,
	Spotlight_Center_Y,
	Spotlight_Brightness,
	Spotlight_Size,
	Spotlight_Color,
	Spotlight_InvertDepthCutoff,
	Spotlight_DepthCutoff,
	Spotlight_Distance,
	Spotlight_BlendFix,
	Spotlight_ToggleTexture,
	Spotlight_ToggleDepth,
	Spotlight_ToggleDepthCutoff,
	Spotlight_PS,
	__harness_GShade_Spotlight)
