// ============================================================================
// Header-harness fixture: _root / Blending.fxh
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for the root-level Blending
// shared header, which no in-tree effect includes (Warp-FX's copy is reached
// only through the Warp-FX group, not from the shaders root). This is harness
// instrumentation, not a shipping shader; it never runs in a game.
//
// Environment: the header is self-contained (namespace ComHeaders::Blending).
// Like its documented consumers, the fixture generates the BLENDING_COMBO
// uniform via the header's own UI macro, and the wrapper pixel shader calls a
// representative subset of the blend modes directly (Darken, Multiply, Screen,
// Overlay, SoftLight, Difference, Divide, GrainExtract, Luminosity — covering
// the Darken/Lighten/Contrast/Cancelation/Component families) plus the
// int-dispatched Blend() output function, so the functions are code-generated
// for every compile target.
// ============================================================================

#include "ReShade.fxh"
#include "Blending.fxh"

BLENDING_COMBO(_harness_BlendMode, "Blending Mode", "Select the blending mode applied to the layer.", "Blending Options", false, 0, 0)

float4 PS_Harness_Blending(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
        const float3 a = float3(0.25, 0.5, 0.75);
        const float3 b = float3(0.75, 0.5, 0.25);

        // Direct blend-mode calls across the mode families.
        float3 acc = ComHeaders::Blending::Darken(a, b);
        acc += ComHeaders::Blending::Multiply(a, b);
        acc += ComHeaders::Blending::Screen(a, b);
        acc += ComHeaders::Blending::Overlay(a, b);
        acc += ComHeaders::Blending::SoftLight(a, b);
        acc += ComHeaders::Blending::Difference(a, b);
        acc += ComHeaders::Blending::Divide(a, b);
        acc += ComHeaders::Blending::GrainExtract(a, b);
        acc += ComHeaders::Blending::Luminosity(a, b);

        // Documented output function: dispatch by uniform-selected mode id.
        float3 dispatched = ComHeaders::Blending::Blend(_harness_BlendMode, a, b, 0.5);

        return float4((acc / 9.0 + dispatched) * 0.5, 1.0);
}

technique __harness_root_Blending
{
        pass
        {
                VertexShader = PostProcessVS;
                PixelShader = PS_Harness_Blending;
        }
}
