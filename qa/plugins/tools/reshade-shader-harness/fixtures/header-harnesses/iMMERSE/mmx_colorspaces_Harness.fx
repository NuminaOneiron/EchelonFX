// ============================================================================
// Header-harness fixture: iMMERSE / MartysMods/mmx_colorspaces.fxh
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for the color space conversion
// library that no in-tree effect includes. This is harness instrumentation,
// not a shipping shader; it never runs in a game and defines no user-facing
// UI.
//
// Environment: exactly what the header requires, which is nothing at all —
// mmx_colorspaces.fxh is fully self-contained (no includes; only intrinsics
// and its own Colorspace namespace). ReShade.fxh is deliberately NOT included
// (it is not needed here, and it is incompatible with the mmx_global.fxh
// constants used by the other mmx headers — see the METEOR mmx_bxdf_Harness
// fixture for details), so the fixture provides its own fullscreen-triangle
// vertex shader, the same boilerplate every self-contained ReShade effect
// uses. The wrapper pixel shader below calls every public conversion in both
// directions so the functions are code-generated for every compile target.
// ============================================================================

#include "iMMERSE/MartysMods/mmx_colorspaces.fxh"

void HarnessVS(in uint id : SV_VertexID, out float4 vpos : SV_Position, out float2 texcoord : TEXCOORD)
{
    texcoord.x = (id == 2) ? 2.0 : 0.0;
    texcoord.y = (id == 1) ? 2.0 : 0.0;
    vpos = float4(texcoord * float2(2.0, -2.0) + float2(-1.0, 1.0), 0.0, 1.0);
}

float4 PS_Harness_mmx_colorspaces(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
    const float3 seed = float3(0.25, 0.5, 0.75);

    // Transfer function pair + luma.
    float3 lin  = Colorspace::srgb_to_linear(seed);
    float3 srgb = Colorspace::linear_to_srgb(lin);
    float luma  = Colorspace::get_srgb_luma(seed);

    // Hue-based models (HCV as the shared intermediate, HSL and HSV round
    // trips).
    float3 hcv = Colorspace::rgb_to_hcv(seed);
    float3 hsl = Colorspace::rgb_to_hsl(seed);
    float3 rgbFromHsl = Colorspace::hsl_to_rgb(hsl);
    float3 hsv = Colorspace::rgb_to_hsv(seed);
    float3 rgbFromHsv = Colorspace::hsv_to_rgb(hsv);

    // CIE XYZ and Lab, both directions.
    float3 xyz = Colorspace::rgb_to_xyz(seed);
    float3 rgbFromXyz = Colorspace::xyz_to_rgb(xyz);
    float3 lab = Colorspace::xyz_to_cielab(xyz);
    float3 xyz2 = Colorspace::cielab_to_xyz(lab);
    float3 labDirect = Colorspace::rgb_to_cielab(seed);
    float3 rgbFromLab = Colorspace::cielab_to_rgb(labDirect);

    // LMS (used for e.g. Daltonize-style transforms) and Oklab, both
    // directions.
    float3 lms = Colorspace::xyz_to_lms(xyz);
    float3 oklab = Colorspace::rgb_to_oklab(seed);
    float3 rgbFromOklab = Colorspace::oklab_to_rgb(oklab);

    // Fold into one deterministic output so every exercised path contributes
    // to the generated code.
    float3 acc = (srgb + rgbFromHsl + rgbFromHsv + rgbFromXyz + rgbFromLab + rgbFromOklab) * (1.0 / 96.0);
    acc += (hcv + hsl + hsv + xyz2 + lms + oklab) * (1.0 / 192.0);
    acc += float3(luma, 0.0, 0.0) * (1.0 / 96.0);
    return float4(acc, 1.0);
}

technique __harness_iMMERSE_mmx_colorspaces
{
    pass
    {
        VertexShader = HarnessVS;
        PixelShader = PS_Harness_mmx_colorspaces;
    }
}
