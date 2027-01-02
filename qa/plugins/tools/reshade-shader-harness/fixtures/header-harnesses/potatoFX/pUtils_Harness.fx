// ============================================================================
// Header-harness fixture: potatoFX / pUtils.fxh (direct)
// ----------------------------------------------------------------------------
// Purpose: direct compile and static-analysis coverage for the potatoFX
// utility library. Oklab_Harness.fx already covers pUtils transitively (and
// calls part of its API); this fixture exercises it directly and completely:
// fastatan2, both cbrt overloads, clerp, cdistance and wnoise. This is
// harness instrumentation, not a shipping shader; it never runs in a game.
//
// Environment: exactly what the header requires. Like every potatoFX
// consumer (e.g. Oklab.fxh), the includer pins the minimum pUtils version it
// exercises via P_UTILS_VERSION_REQUIRE before including the header (the
// header's own version guard otherwise aborts with an "Outdated pUtils.fxh
// installation" preprocessor error), and provides ReShade.fxh for the
// BUFFER_ASPECT_RATIO constant the header derives.
// ============================================================================

#define P_UTILS_VERSION_REQUIRE 100
#include "ReShade.fxh"
#include "potatoFX/pUtils.fxh"

float4 PS_Harness_pUtils(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
        // Trigonometric helpers.
        float angle = pUtils::fastatan2(0.5, 0.25);
        float shortestLerp = pUtils::clerp(0.25, 2.75, 0.5);
        float shortestDist = pUtils::cdistance(0.25, 2.75);

        // Cube-root overloads (scalar + vector).
        float cbrt1 = pUtils::cbrt(0.125);
        float3 cbrt3 = pUtils::cbrt(float3(0.125, 0.216, 0.343));

        // Time-variant white noise (reads the header's FrameCount uniform).
        float noise = pUtils::wnoise(texcoord, float2(0.01, 0.01));

        return float4(angle + cbrt1 + cbrt3.r,
                      shortestLerp,
                      shortestDist + noise,
                      1.0);
}

technique __harness_potatoFX_pUtils
{
        pass
        {
                VertexShader = PostProcessVS;
                PixelShader = PS_Harness_pUtils;
        }
}
