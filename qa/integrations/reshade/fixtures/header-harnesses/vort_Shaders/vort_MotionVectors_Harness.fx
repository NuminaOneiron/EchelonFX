// ============================================================================
// Header-harness fixture: vort_Shaders / vort_MotionVectors.fxh
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for the per-pixel motion-vector
// estimation module header that no in-tree effect file includes. This is
// harness instrumentation, not a shipping shader; it never runs in a game and
// defines no user-facing UI.
//
// Environment: exactly what a real consumer provides. vort_MotionVectors.fxh
// declares its own feature/motion textures/samplers and complete pixel-shader
// entry points (MV::PS_WriteFeat, PS_DownFeat2..8, PS_CopyFeat1..8,
// PS_Motion1..9, PS_Filter0..8) plus the PASS_MV pass-list macro. The includer
// has to
//   - define V_MV_MODE 1: the help guide documents this as the recommended
//     "use my own motion vectors" mode, and PASS_MV's PS_Filter0 pass renders
//     into MotVectTexVort, which only exists in that mode, and
//   - pin V_MV_USE_REST 0 / V_MV_DEBUG 0 (documented defaults; the REST add-on
//     velocity path is a separate opt-in feature).
// ReShade.fxh is deliberately NOT included: the runtime injects the buffer
// macros as built-in preprocessor definitions, and vort_Defs.fxh provides its
// own global PostProcessVS identical to ReShade.fxh's -- including both makes
// every `VertexShader = PostProcessVS` pass state ambiguous (error X3067).
// The technique below wires the header's own PASS_MV pass list exactly like a
// shipped consumer, so the full estimation pyramid is code-generated for every
// compile target (all passes are plain pixel passes; no compute is involved).
// ============================================================================

#define V_MV_MODE 1
#define V_MV_USE_REST 0
#define V_MV_DEBUG 0
#define V_ENABLE_MOT_BLUR 0
#define V_ENABLE_TAA 0

#include "vort_Shaders/Includes/vort_MotionVectors.fxh"

technique __harness_vort_Shaders_MotionVectors
{
        PASS_MV
}
