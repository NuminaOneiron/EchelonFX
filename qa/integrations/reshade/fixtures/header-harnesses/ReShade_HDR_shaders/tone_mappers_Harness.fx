// ============================================================================
// Header-harness fixture: ReShade_HDR_shaders / lilium__include/tone_mappers.fxh
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for lilium's tone mapper
// library header, which no in-tree .fx effect includes (its consumer,
// lilium__tone_mapping.fx, lives upstream only). This is harness
// instrumentation, not a shipping shader; it never runs in a game.
//
// Environment: exactly what the real consumer provides:
//  - include_main.fxh first (tone_mappers.fxh expects the lilium colour space
//    helpers, macros and the back buffer sampler to already exist; it does not
//    include anything itself),
//  - SHOW_ADAPTIVE_MAX_NITS defined before the include (tone_mappers.fxh
//    compares it; upstream pins it to NO for the non-adaptive technique),
//  - the Ui::Tm uniforms the header reads (TargetLuminance,
//    StaticMode::InputLuminanceMax, Bt2390::{OldBlackPoint, NewBlackPoint,
//    KneeOffset}, ExpCompress::ShoulderStart),
//  - the same HDR guard as the consumer: the library is compiled-in only on
//    analysis-capable APIs with an scRGB/HDR10 (or manually overridden)
//    colour space; every other permutation gets the upstream ERROR_STUFF
//    fallback technique, exactly like lilium__tone_mapping.fx.
//
// The wrapper pixel shader fetches a pixel from the back buffer and runs the
// complete tone mapper set (BT.2390 EETF in all three processing modes,
// Exponential Compression in all three modes, BT.2446 Method A and its mod1
// variant) with parameters from the header's own GetTmoParams* helpers, so
// every public entry point is code-generated for each compile target. The
// scRGB/HDR10 permutations of the stress matrix exercise the real code paths.
// ============================================================================

#include "ReShade.fxh"
#include "ReShade_HDR_shaders/lilium__include/include_main.fxh"


#define SHOW_ADAPTIVE_MAX_NITS NO


#if (defined(IS_ANALYSIS_CAPABLE_API)    \
  && ((ACTUAL_COLOUR_SPACE == CSP_SCRGB  \
    || ACTUAL_COLOUR_SPACE == CSP_HDR10) \
   || defined(MANUAL_OVERRIDE_MODE_ENABLE_INTERNAL)))


#ifdef MANUAL_OVERRIDE_MODE_ENABLE_INTERNAL

  #if (ACTUAL_COLOUR_SPACE == CSP_SCRGB \
    || ACTUAL_COLOUR_SPACE == CSP_HDR10)
    #define HIDDEN_OPTION_HDR_CSP false
  #else
    #define HIDDEN_OPTION_HDR_CSP true
  #endif

#else

  #define HIDDEN_OPTION_HDR_CSP false

#endif


namespace Ui
{
  namespace Tm
  {
    namespace Global
    {
      uniform float TargetLuminance
      <
        ui_category = "global";
        ui_label    = "target luminance";
        ui_type     = "drag";
        ui_units    = " nits";
        ui_min      = 0.f;
        ui_max      = 10000.f;
        ui_step     = 5.f;
        hidden      = HIDDEN_OPTION_HDR_CSP;
      > = 600.f;
    }

    namespace StaticMode
    {
      uniform float InputLuminanceMax
      <
        ui_category = "static tone mapping";
        ui_label    = "maximum input luminance";
        ui_type     = "drag";
        ui_units    = " nits";
        ui_min      = 0.f;
        ui_max      = 10000.f;
        ui_step     = 5.f;
        hidden      = HIDDEN_OPTION_HDR_CSP;
      > = 10000.f;
    }

    namespace Bt2390
    {
      uniform float OldBlackPoint
      <
        ui_category = "BT.2390 EETF";
        ui_label    = "old black point";
        ui_type     = "slider";
        ui_units    = " nits";
        ui_min      = 0.f;
        ui_max      = 0.5f;
        ui_step     = 0.000001f;
        hidden      = HIDDEN_OPTION_HDR_CSP;
      > = 0.f;

      uniform float NewBlackPoint
      <
        ui_category = "BT.2390 EETF";
        ui_label    = "new black point";
        ui_type     = "slider";
        ui_units    = " nits";
        ui_min      = -0.1f;
        ui_max      = 0.1f;
        ui_step     = 0.0001f;
        hidden      = HIDDEN_OPTION_HDR_CSP;
      > = 0.f;

      uniform float KneeOffset
      <
        ui_category = "BT.2390 EETF";
        ui_label    = "knee offset";
        ui_type     = "drag";
        ui_min      = 0.5f;
        ui_max      = 1.0f;
        ui_step     = 0.001f;
        hidden      = HIDDEN_OPTION_HDR_CSP;
      > = 0.5f;
    }

    namespace ExpCompress
    {
      uniform float ShoulderStart
      <
        ui_category = "Exponential Compression";
        ui_label    = "shoulder start";
        ui_type     = "drag";
        ui_units    = "%%";
        ui_min      = 10.f;
        ui_max      = 50.f;
        ui_step     = 0.1f;
        hidden      = HIDDEN_OPTION_HDR_CSP;
      > = 25.f;
    }
  }
}


#include "ReShade_HDR_shaders/lilium__include/tone_mappers.fxh"


void PS_Harness_ToneMappers
(
  in  float4 vpos     : SV_Position,
  in  float2 texcoord : TEXCOORD,
  out float4 Output   : SV_Target0
)
{
  float usedMaxNits;
  GetUsedMaxNits(usedMaxNits);

  float3 colour = tex2Dfetch(SamplerBackBuffer, int2(vpos.xy)).rgb;

  // BT.2390 EETF: parameters from the header's own helper, then all three
  // processing modes (YRGB, maxCLL, RGB).
  float srcMinPq;
  float srcMaxPq;
  float srcMaxPqMinusSrcMinPq;
  float minLum;
  float maxLum;
  float kneeStart;

  GetTmoParamsBt2390(usedMaxNits,
                     srcMinPq,
                     srcMaxPq,
                     srcMaxPqMinusSrcMinPq,
                     minLum,
                     maxLum,
                     kneeStart);

  float3 bt2390Yrgb   = colour;
  float3 bt2390MaxCll = colour;
  float3 bt2390Rgb    = colour;

  Tmos::Bt2390::Eetf(bt2390Yrgb,
                     BT2390_PRO_MODE_YRGB,
                     srcMinPq,
                     srcMaxPq,
                     srcMaxPqMinusSrcMinPq,
                     minLum,
                     maxLum,
                     kneeStart);

  Tmos::Bt2390::Eetf(bt2390MaxCll,
                     BT2390_PRO_MODE_MAXCLL,
                     srcMinPq,
                     srcMaxPq,
                     srcMaxPqMinusSrcMinPq,
                     minLum,
                     maxLum,
                     kneeStart);

  Tmos::Bt2390::Eetf(bt2390Rgb,
                     BT2390_PRO_MODE_RGB,
                     srcMinPq,
                     srcMaxPq,
                     srcMaxPqMinusSrcMinPq,
                     minLum,
                     maxLum,
                     kneeStart);

  // EETF building blocks directly (both scalar and vector overload).
  const float hermite = Tmos::Bt2390::HermiteSpline(0.5f,
                                                    kneeStart,
                                                    1.f - kneeStart,
                                                    1.f / (1.f - kneeStart),
                                                    kneeStart / (1.f - kneeStart),
                                                    maxLum);

  const float  e1F   = Tmos::Bt2390::EetfE1(0.5f, srcMaxPq, srcMinPq, srcMaxPqMinusSrcMinPq, false);
  const float3 e1F3  = Tmos::Bt2390::EetfE1(colour, srcMaxPq, srcMinPq, srcMaxPqMinusSrcMinPq, true);
  const float  e34F  = Tmos::Bt2390::EetfE3E4(0.5f, srcMaxPq, srcMinPq, srcMaxPqMinusSrcMinPq, minLum, false);
  const float3 e34F3 = Tmos::Bt2390::EetfE3E4(colour, srcMaxPq, srcMinPq, srcMaxPqMinusSrcMinPq, minLum, true);

  // Exponential Compression: parameters from the header's own helper, then
  // all three processing modes plus the raw helpers.
  float shoulderStartInPq;
  float targetLuminanceInPqMinusShoulderStartInPq;

  GetTmoParamsExpCompress(usedMaxNits,
                          shoulderStartInPq,
                          targetLuminanceInPqMinusShoulderStartInPq);

  float3 expCompressYrgb   = colour;
  float3 expCompressMaxCll = colour;
  float3 expCompressRgb    = colour;

  Tmos::ExpCompress::ToneMapper(expCompressYrgb,
                                EXP_COMPRESS_PRO_MODE_YRGB,
                                shoulderStartInPq,
                                targetLuminanceInPqMinusShoulderStartInPq);

  Tmos::ExpCompress::ToneMapper(expCompressMaxCll,
                                EXP_COMPRESS_PRO_MODE_MAXCLL,
                                shoulderStartInPq,
                                targetLuminanceInPqMinusShoulderStartInPq);

  Tmos::ExpCompress::ToneMapper(expCompressRgb,
                                EXP_COMPRESS_PRO_MODE_RGB,
                                shoulderStartInPq,
                                targetLuminanceInPqMinusShoulderStartInPq);

  const float expCompRaw  = Tmos::ExpCompress::ExponentialCompression(0.5f);
  const float lumCompRaw  = Tmos::ExpCompress::LuminanceCompress(0.5f,
                                                                 shoulderStartInPq,
                                                                 targetLuminanceInPqMinusShoulderStartInPq);

  // BT.2446 Method A: parameters from the header's own helper.
  float preAdjust;
  float postAdjust;
  float pSdr;
  float pSdrMinus1Inverse;
  float pHdrMinus1;
  float lnPHdrInverse;

  GetTmoParamsBt2446A(usedMaxNits,
                      preAdjust,
                      postAdjust,
                      pSdr,
                      pSdrMinus1Inverse,
                      pHdrMinus1,
                      lnPHdrInverse);

  float3 bt2446a = colour;

  Tmos::Bt2446A(bt2446a,
                preAdjust,
                postAdjust,
                pSdr,
                pSdrMinus1Inverse,
                pHdrMinus1,
                lnPHdrInverse);

  // BT.2446A mod1 (author's WIP variant; the sole upstream call site ignores
  // the returned float3 and takes the result via the inout parameter).
  float3 bt2446aMod1 = colour;

  Tmos::Bt2446A_MOD1(bt2446aMod1,
                     usedMaxNits,
                     Ui::Tm::Global::TargetLuminance,
                     0.f,
                     1.f,
                     10000.f,
                     100.f);

  // Fold every exercised path into one deterministic output.
  Output = float4((bt2390Yrgb
                 + bt2390MaxCll
                 + bt2390Rgb
                 + expCompressYrgb
                 + expCompressMaxCll
                 + expCompressRgb
                 + bt2446a) * (1.f / 128.f)
                + (e1F3 + e34F3 + bt2446aMod1) * (1.f / 512.f),
                  1.f
                + (hermite + e1F + e34F + expCompRaw + lumCompRaw) * 0.f);
}


technique __harness_ReShade_HDR_shaders_tone_mappers
<
  ui_label = "Lilium's tone mapping (harness)";
>
{
  pass
  {
    VertexShader = PostProcessVS;
    PixelShader = PS_Harness_ToneMappers;
  }
}


#else //(defined(IS_ANALYSIS_CAPABLE_API) && ((ACTUAL_COLOUR_SPACE == CSP_SCRGB || ACTUAL_COLOUR_SPACE == CSP_HDR10) || defined(MANUAL_OVERRIDE_MODE_ENABLE_INTERNAL)))

ERROR_STUFF

technique __harness_ReShade_HDR_shaders_tone_mappers
<
  ui_label = "Lilium's tone mapping (harness) (ERROR)";
>
VS_ERROR

#endif //(defined(IS_ANALYSIS_CAPABLE_API) && ((ACTUAL_COLOUR_SPACE == CSP_SCRGB || ACTUAL_COLOUR_SPACE == CSP_HDR10) || defined(MANUAL_OVERRIDE_MODE_ENABLE_INTERNAL)))
