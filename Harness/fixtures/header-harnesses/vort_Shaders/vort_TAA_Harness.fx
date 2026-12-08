// ============================================================================
// Header-harness fixture: vort_Shaders / vort_TAA.fxh
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for the temporal anti-aliasing
// module header that no in-tree effect file includes. This is harness
// instrumentation, not a shipping shader; it never runs in a game and defines
// no user-facing UI.
//
// Environment: exactly what a real consumer provides. vort_TAA.fxh declares
// its own textures/samplers and complete pixel-shader entry points
// (TAA::PS_WriteMV, PS_Main, PS_WritePrevColor) plus the PASS_TAA pass-list
// macro. The includer has to
//   - define V_ENABLE_TAA 1 so vort_Motion_UI.fxh declares the UI_TAA_Jitter /
//     UI_TAA_Alpha / UI_TAA_Sharpen uniforms the entry points read, and
//   - pin the motion-vector settings to the documented defaults
//     (V_MV_MODE 1 = the header's own motion vectors, which provides the
//     MotVectTexVort sampler that TAA::SampleMotion reads through).
// ReShade.fxh is deliberately NOT included: the runtime injects the buffer
// macros as built-in preprocessor definitions, and vort_Defs.fxh provides its
// own global PostProcessVS identical to ReShade.fxh's -- including both makes
// every `VertexShader = PostProcessVS` pass state ambiguous (error X3067).
// The technique below wires the header's own PASS_TAA pass list exactly like a
// shipped consumer, so all three entry points (and everything they call:
// jitter generation, neighborhood variance, AABB clipping, bicubic history
// sampling, YCoCg conversions) are code-generated for every compile target.
// ============================================================================

#define V_ENABLE_TAA 1
#define V_MV_MODE 1
#define V_MV_USE_REST 0
#define V_MV_DEBUG 0

#include "vort_Shaders/Includes/vort_TAA.fxh"

technique __harness_vort_Shaders_TAA
{
        PASS_TAA
}
