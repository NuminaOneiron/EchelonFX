// ============================================================================
// Header-harness fixture: vort_Shaders / vort_Bloom.fxh
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for the Bloom module header
// that no in-tree effect file includes. This is harness instrumentation, not a
// shipping shader; it never runs in a game and defines no user-facing UI.
//
// Environment: exactly what a real consumer provides. vort_Bloom.fxh declares
// its own textures/samplers and complete pixel-shader entry points
// (Bloom::PS_Down0..8, PS_Up0..8, PS_Debug) plus the PASS_BLOOM pass-list
// macro; a consumer only has to enable the feature so vort_Static_UI.fxh
// declares the UI_Bloom_Intensity / UI_Bloom_Radius uniforms the upsample
// chain reads (V_ENABLE_BLOOM 1, the normal production setting; 9 would select
// the debug branch instead), pin the motion-vector defaults to the documented
// values, and skip ReShade.fxh entirely: the runtime injects the buffer macros
// as built-in preprocessor definitions, and vort_Defs.fxh provides its own
// global PostProcessVS whose signature is identical to ReShade.fxh's -- a
// consumer including both makes every `VertexShader = PostProcessVS` pass
// state ambiguous (error X3067), which is why no vort_Shaders consumer
// includes ReShade.fxh. The technique
// below wires the header's own PASS_BLOOM pass list exactly like the shipped
// consumer effect does, so every bloom entry point is code-generated for every
// compile target (all passes are plain pixel passes; no compute is involved).
// ============================================================================

#define V_ENABLE_BLOOM 1
#define V_MV_MODE 1
#define V_MV_USE_REST 0
#define V_MV_DEBUG 0

#include "vort_Shaders/Includes/vort_Bloom.fxh"

technique __harness_vort_Shaders_Bloom
{
        PASS_BLOOM
}
