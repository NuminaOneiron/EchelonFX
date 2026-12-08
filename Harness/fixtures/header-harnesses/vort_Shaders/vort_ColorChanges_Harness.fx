// ============================================================================
// Header-harness fixture: vort_Shaders / vort_ColorChanges.fxh
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for the color-changes pipeline
// header that no in-tree effect file includes. This is harness instrumentation,
// not a shipping shader; it never runs in a game and defines no user-facing UI.
//
// Environment: exactly what a real consumer provides. vort_ColorChanges.fxh is
// the kitchen-sink module: it pulls in vort_Static_UI, vort_Depth, vort_Filters,
// vort_ColorTex, vort_HDRTex, vort_Tonemap, vort_OKColors and vort_BlueNoise
// itself, so the includer only has to
//   - enable the color features it wants (below: sharpen, color grading,
//     palette swap, LUT -- the values the header's own help guide documents),
//   - leave V_USE_ACES / V_ENABLE_BLOOM off: they only switch PS_Start/PS_End
//     between tonemap operators and have dedicated harness fixtures
//     (vort_ACES_Harness.fx, vort_Bloom_Harness.fx), and
//   - pin the motion-vector settings to the documented defaults.
// ReShade.fxh is deliberately NOT included: the runtime injects the buffer
// macros as built-in preprocessor definitions, and vort_Defs.fxh provides its
// own global PostProcessVS identical to ReShade.fxh's -- including both makes
// every `VertexShader = PostProcessVS` pass state ambiguous (error X3067).
// The LUT feature reads Textures/vort_Shaders/vort_MLUT.png through the
// header's own MLUTTex declaration. The technique below wires the header's
// PASS_START / PASS_END pass macros exactly like a shipped consumer, so the
// PS_Start and PS_End entry points (and every function they call: ApplyLUT,
// ApplyPalette, ApplySharpen, ApplyColorGrading, OKColors, BlueNoise dithering,
// tonemap pair, HDR range clamping) are code-generated for every target.
// ============================================================================

#define V_ENABLE_BLOOM 0
#define V_ENABLE_SHARPEN 1
#define V_ENABLE_COLOR_GRADING 1
#define V_ENABLE_PALETTE 1
#define V_ENABLE_LUT 1
#define V_USE_ACES 0

#define V_MV_MODE 1
#define V_MV_USE_REST 0
#define V_MV_DEBUG 0

#include "vort_Shaders/Includes/vort_ColorChanges.fxh"

technique __harness_vort_Shaders_ColorChanges
{
        PASS_START
        PASS_END
}
