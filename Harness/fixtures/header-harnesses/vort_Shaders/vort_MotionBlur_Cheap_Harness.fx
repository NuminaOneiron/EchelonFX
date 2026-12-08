// ============================================================================
// Header-harness fixture: vort_Shaders / vort_MotionBlur_Cheap.fxh
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for the high-performance
// feature-aware motion blur module header that no in-tree effect file
// includes. This is harness instrumentation, not a shipping shader; it never
// runs in a game and defines no user-facing UI.
//
// Environment: exactly what a real consumer provides. vort_MotionBlur_Cheap.fxh
// declares its own tile/info textures, samplers and complete pixel-shader entry
// points (MotBlur::PS_TileDownHor, PS_TileDownVert, PS_NeighbourMax, PS_Info,
// PS_BlurAndDraw) plus the PASS_MOT_BLUR pass-list macro. The includer has to
//   - define V_ENABLE_MOT_BLUR 1 ("enable high performance Motion Blur" per
//     the help guide -- this is the cheap variant's setting) so
//     vort_Motion_UI.fxh declares the UI_MB_MaxSamples / UI_MB_BlurMult
//     uniforms the entry points read, and
//   - pin the motion-vector settings to the documented defaults
//     (V_MV_MODE 1 = the header's own motion vectors, which provides the
//     MotVectTexVort sampler that MotBlur::GetMotion reads through).
// ReShade.fxh is deliberately NOT included: the runtime injects the buffer
// macros as built-in preprocessor definitions, and vort_Defs.fxh provides its
// own global PostProcessVS identical to ReShade.fxh's -- including both makes
// every `VertexShader = PostProcessVS` pass state ambiguous (error X3067).
// Unlike the high-quality variant this fixture enables the documented optional
// V_MB_USE_MIN_FILTER 1 depth prefilter ("enable if the background blur uses
// pixels from the character"), so PS_Info's min-filter loop is compiled here
// while the non-filtered CalcInfo path is exercised by the high-quality
// fixture; both documented configurations get real coverage. The technique
// below wires the header's own PASS_MOT_BLUR pass list exactly like a shipped
// consumer; the cheap variant is pure pixel passes (no compute), so it
// code-generates every entry point on all 9 targets.
// ============================================================================

#define V_ENABLE_MOT_BLUR 1
#define V_MV_MODE 1
#define V_MV_USE_REST 0
#define V_MV_DEBUG 0
#define V_MB_USE_MIN_FILTER 1

#include "vort_Shaders/Includes/vort_MotionBlur_Cheap.fxh"

technique __harness_vort_Shaders_MotionBlur_Cheap
{
        PASS_MOT_BLUR
}
