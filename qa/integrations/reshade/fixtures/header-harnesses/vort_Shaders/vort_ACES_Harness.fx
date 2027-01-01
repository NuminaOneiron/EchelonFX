// ============================================================================
// Header-harness fixture: vort_Shaders / vort_ACES.fxh
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for the ACES color-transform
// library header that no in-tree effect file includes. This is harness
// instrumentation, not a shipping shader; it never runs in a game and defines
// no user-facing UI.
//
// Environment: exactly what the header requires itself. vort_ACES.fxh is a
// pure-function library in namespace ACES; it only needs vort_Defs.fxh (pulled
// in by the header). The buffer macros (BUFFER_WIDTH, BUFFER_COLOR_SPACE, ...)
// are injected by the ReShade runtime itself as built-in preprocessor
// definitions -- the harness compiler does the same -- so a real vort_Shaders
// consumer does NOT include ReShade.fxh: vort_Defs.fxh defines its own global
// PostProcessVS with the identical signature to ReShade.fxh's, and including
// both makes every `VertexShader = PostProcessVS` pass state ambiguous
// (error X3067). No consumer-declared samplers, textures or uniforms are
// needed. The wrapper pixel shader below calls a representative
// cross-section of the public API (full RRT+ODT pair, fitted and Narkowicz
// approximations, ACEScg/ACEScc/ACEScct transfer conversions) so the functions
// are code-generated (not merely parsed) for every compile target.
// ============================================================================

#include "vort_Shaders/Includes/vort_ACES.fxh"

float4 PS_Harness_ACES(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
        // Representative scene-referred input.
        const float3 seed = float3(0.25, 0.5, 0.75);

        // Full RRT + ODT (sRGB D65) output transform pair.
        float3 display = ACES::ApplyACESFull(seed);
        float3 back = ACES::InverseACESFull(display);

        // Fitted (Stephen Hill) and Narkowicz approximations, both directions.
        float3 fitted = ACES::ApplyACESFitted(seed);
        float3 nark = ACES::ApplyACESNarkowicz(seed);
        float3 narkInv = ACES::InverseACESNarkowicz(nark);

        // ACEScg <-> BT.709 working-space conversions and luma.
        float3 ap1 = ACES::RGBToACEScg(seed);
        float3 rgb = ACES::ACEScgToRGB(ap1);
        float luma = ACES::ACESToLuma(ap1);

        // Log encodings: ACEScct and ACEScc round trips.
        float3 cct = ACES::ACEScgToACEScct(ap1);
        float3 cctBack = ACES::ACEScctToACEScg(cct);
        float3 cc = ACES::ACEScgToACEScc(ap1);
        float3 ccBack = ACES::ACESccToACEScg(cc);

        // Fold everything into one deterministic output so every exercised path
        // contributes to the generated code.
        float3 acc = (display + back + fitted + nark + narkInv + rgb + cctBack + ccBack)
                * (1.0 / 32.0);
        acc += (ap1 + cct + cc) * (1.0 / 96.0);
        return float4(acc + luma * 0.001, 1.0);
}

technique __harness_vort_Shaders_ACES
{
        pass
        {
                VertexShader = PostProcessVS;
                PixelShader = PS_Harness_ACES;
        }
}
