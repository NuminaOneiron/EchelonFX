// ============================================================================
// Header-harness fixture: GShade-Shaders / Censor.fxh
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for GShade's Censor module,
// which ships as a parameterized "summoning" macro instead of a complete
// effect (the effect file that invoked it lives outside this tree). This is
// harness instrumentation, not a shipping shader.
//
// Environment: exactly what the header requires itself. CENSOR_SUMMONING()
// generates the uniforms, the PS_Censor pixel shader and the technique from
// its macro parameters, so a real consumer's whole job is to include
// ReShade.fxh (for PostProcessVS / ReShade::BackBuffer /
// ReShade::GetLinearizedDepth and the buffer macros) and then invoke the
// macro once with concrete names. The technique name is passed through the
// CENSOR_NAME parameter, which lets this fixture keep the reserved
// __harness_ prefix.
// ============================================================================

#include "ReShade.fxh"
#include "GShade-Shaders/Censor.fxh"

CENSOR_SUMMONING(
	"Censor (harness)",
	Censor_Opacity,
	Censor_Depth,
	Censor_Cell_Size,
	Censor_Smoothness_Average,
	CENSOR_SCALE,
	Censor_ScaleX,
	Censor_ScaleY,
	Censor_PosX,
	Censor_PosY,
	Censor_SnapRotate,
	Censor_Rotate,
	Censor_InvertDepth,
	PS_Censor,
	__harness_GShade_Censor)
