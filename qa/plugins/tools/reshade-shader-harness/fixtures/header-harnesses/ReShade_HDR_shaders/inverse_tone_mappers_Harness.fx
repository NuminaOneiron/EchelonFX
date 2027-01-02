// ============================================================================
// Header-harness fixture: ReShade_HDR_shaders / lilium__include/inverse_tone_mappers.fxh
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for lilium's inverse tone
// mapper library header, which no in-tree .fx effect includes (its consumer,
// lilium__inverse_tone_mapping.fx, lives upstream only). This is harness
// instrumentation, not a shipping shader; it never runs in a game.
//
// Environment: the header is self-contained like a real consumer expects —
// it includes include_main.fxh itself (lilium's ReShade setup + colour space
// helpers) and defines only pure functions taking all parameters explicitly
// (no uniforms of its own). Like the upstream consumer, the fixture includes
// the header unconditionally (the header pulls in the lilium setup chain and
// guards only its own function bodies), then applies the same HDR guard
// around the wrapper: the library functions are only called on
// analysis-capable APIs with an scRGB/HDR10 (or manually overridden) colour
// space; every other permutation gets the upstream ERROR_STUFF fallback
// technique, exactly like lilium__inverse_tone_mapping.fx.
//
// The wrapper pixel shader runs the complete inverse tone mapper set with
// representative inputs (BT.2446 Method A in both processing modes, BT.2446
// Method C, Dice ICtCp including its LuminanceExpand core), so every public
// entry point is code-generated for each compile target. The scRGB/HDR10
// permutations of the stress matrix exercise the real code paths.
// ============================================================================

#include "ReShade.fxh"
#include "ReShade_HDR_shaders/lilium__include/inverse_tone_mappers.fxh"


#if (defined(IS_ANALYSIS_CAPABLE_API)    \
  && ((ACTUAL_COLOUR_SPACE == CSP_SCRGB  \
    || ACTUAL_COLOUR_SPACE == CSP_HDR10) \
   || defined(MANUAL_OVERRIDE_MODE_ENABLE_INTERNAL)))


void PS_Harness_InverseToneMappers
(
  in  float4 vpos     : SV_Position,
  in  float2 texcoord : TEXCOORD,
  out float4 Output   : SV_Target0
)
{
  // Representative SDR input in the current colour space, like the consumer
  // takes from the back buffer.
  float3 inputColour = tex2Dfetch(SamplerBackBuffer, int2(vpos.xy)).rgb;

  // BT.2446 Method A inverse in both processing modes. Parameter values
  // mirror the upstream consumer's defaults (LHdr 10000 nits, LSdr 100 nits,
  // input normalised against the SDR white of 100 nits).
  const float3 itA0 = Itmos::Bt2446A(inputColour,
                                     BT2446A_PRO_MODE_LUMINANCE,
                                     10000.f,
                                     100.f,
                                     80.f,
                                     0.f,
                                     0.f);

  const float3 itA1 = Itmos::Bt2446A(inputColour,
                                     BT2446A_PRO_MODE_YCBCR_LIKE,
                                     10000.f,
                                     100.f,
                                     80.f,
                                     0.f,
                                     0.f);

  // BT.2446 Method C inverse (SdrRelativeBrightness 1.0 = 203 nits SDR
  // reference white; Alpha 0 like the consumer's default).
  const float3 itC = Itmos::Bt2446C(inputColour,
                                    1.f,
                                    0.f);

  // Dice ICtCp inverse tone mapper plus its LuminanceExpand core.
  const float lumExpand = Itmos::Dice::LuminanceExpand(0.5f,
                                                       10000.f,
                                                       0.25f);

  const float3 dice = Itmos::Dice::InverseToneMapper(inputColour,
                                                     10000.f,
                                                     0.25f);

  // Fold every exercised path into one deterministic output.
  Output = float4((itA0 + itA1 + itC + dice) * (1.f / 32.f) + lumExpand * 0.001f, 1.f);
}


technique __harness_ReShade_HDR_shaders_inverse_tone_mappers
<
  ui_label = "Lilium's inverse tone mapping (harness)";
>
{
  pass
  {
    VertexShader = PostProcessVS;
    PixelShader = PS_Harness_InverseToneMappers;
  }
}


#else //(defined(IS_ANALYSIS_CAPABLE_API) && ((ACTUAL_COLOUR_SPACE == CSP_SCRGB || ACTUAL_COLOUR_SPACE == CSP_HDR10) || defined(MANUAL_OVERRIDE_MODE_ENABLE_INTERNAL)))

ERROR_STUFF

technique __harness_ReShade_HDR_shaders_inverse_tone_mappers
<
  ui_label = "Lilium's inverse tone mapping (harness) (ERROR)";
>
VS_ERROR

#endif //(defined(IS_ANALYSIS_CAPABLE_API) && ((ACTUAL_COLOUR_SPACE == CSP_SCRGB || ACTUAL_COLOUR_SPACE == CSP_HDR10) || defined(MANUAL_OVERRIDE_MODE_ENABLE_INTERNAL)))
