// ============================================================================
// Header-harness fixture: ReShade_HDR_shaders / lilium__include/cas.fxh
// (+ cas_helpers.fxh transitively)
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for lilium's AMD FidelityFX
// CAS library headers, which no in-tree .fx effect includes (their consumers,
// e.g. lilium__cas_hdr.fx, live upstream only). This is harness
// instrumentation, not a shipping shader; it never runs in a game.
//
// Environment: exactly what the headers require themselves. cas.fxh includes
// cas_helpers.fxh, which includes include_main.fxh (lilium's own ReShade
// setup: back buffer sampler, colour space detection, math/CSP helpers), so
// the fixture only needs ReShade.fxh for the standard PostProcessVS pass
// vertex shader (the lilium chain never includes ReShade.fxh itself) plus the
// group-qualified cas.fxh include. The CAS uniforms (CAS_LUMINANCE_MODE,
// SHARPEN_AMOUNT) are declared by cas.fxh itself.
//
// The wrapper pixel shader mirrors the real upstream consumer
// (lilium__cas_hdr.fx): PSGetPixels() to fetch the 3x3 neighbourhood followed
// by CasSharpenOnly(). The cas_helpers.fxh conversion helpers are additionally
// called directly so they are code-generated (not merely parsed) on every
// compile target.
// ============================================================================

#include "ReShade.fxh"
#include "ReShade_HDR_shaders/lilium__include/cas.fxh"

float4 PS_Harness_Cas(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
        // Consumer path: fetch the 3x3 neighbourhood and sharpen it, exactly
        // like lilium__cas_hdr.fx does (Peak = -SHARPEN_AMOUNT).
        static const float Peak = -SHARPEN_AMOUNT;

        SPixelsToProcess ptp;

        PSGetPixels(int2(vpos.xy), ptp);

        float3 sharpened = CasSharpenOnly(ptp, Peak);

        // Direct exercise of the cas_helpers.fxh public helpers so they are
        // code-generated for every target (inside CasSharpenOnly the RGB-mode
        // branch only runs at runtime when CAS_LUMINANCE_MODE is false).
        float2 efhi = GetEfhiCoords(texcoord);

        float3 prepIn = RgbModePrepareForProcessing(ptp.e);
        float3 prepOut = RgbModePrepareForOutput(prepIn);
        float3 lumOut = LuminanceModePrepareForOutput(prepOut);

        SLumianceOfPixels lop;
        GetLuminance(ptp, lop);
        float lumSum = lop.aLum + lop.bLum + lop.cLum
                     + lop.dLum + lop.eLum + lop.fLum
                     + lop.gLum + lop.hLum + lop.iLum;

        // Fold everything into one deterministic output so every exercised
        // path contributes to the generated code.
        return float4(sharpened + lumOut * 0.001f + efhi.xyx * 0.001f,
                      0.f + lumSum * 0.0f);
}

technique __harness_ReShade_HDR_shaders_cas
{
        pass
        {
                VertexShader = PostProcessVS;
                PixelShader = PS_Harness_Cas;
        }
}
