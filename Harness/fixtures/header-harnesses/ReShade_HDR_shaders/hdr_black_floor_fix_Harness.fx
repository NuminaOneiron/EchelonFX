// ============================================================================
// Header-harness fixture: ReShade_HDR_shaders / lilium__include/hdr_black_floor_fix.fxh
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for lilium's HDR black floor
// fix library header, which no in-tree .fx effect includes (its consumer,
// lilium__hdr_black_floor_fix.fx, lives upstream only). This is harness
// instrumentation, not a shipping shader; it never runs in a game.
//
// Environment: the header is self-contained like a real consumer expects —
// it enables the Colour_Object machinery itself (#define ENABLE_COLOUR_OBJECT
// before including include_main.fxh) and declares its own
// Ui::HdrBlackFloorFix uniforms. Only its function bodies are guarded to
// analysis-capable APIs with an scRGB/HDR10 (or manually overridden) colour
// space, so the fixture applies exactly the consumer's guard around the
// wrapper: every other permutation gets the upstream ERROR_STUFF fallback
// technique, exactly like lilium__hdr_black_floor_fix.fx.
//
// The wrapper pixel shader mirrors the consumer's PS_HdrBlackFloorFix: it
// derives the black-floor parameters from the header's uniforms, wraps the
// fetched pixel in a CO::Colour_Object with the correct per-colour-space
// state, and runs Gamma22Emulation, GammaAdjustment, the combined variant and
// LowerBlackFloor (which covers all three lowering processing modes at
// runtime), plus BlackPointAdaption in both overloads. The scRGB/HDR10
// permutations of the stress matrix exercise the real code paths.
// ============================================================================

#include "ReShade.fxh"
#include "ReShade_HDR_shaders/lilium__include/hdr_black_floor_fix.fxh"


#if (defined(IS_ANALYSIS_CAPABLE_API)    \
  && ((ACTUAL_COLOUR_SPACE == CSP_SCRGB  \
    || ACTUAL_COLOUR_SPACE == CSP_HDR10) \
   || defined(MANUAL_OVERRIDE_MODE_ENABLE_INTERNAL)))


void Harness_GetParams
(
  out float OutRollOffStoppingPoint,
  out float OutOldBlackPoint,
  out float OutRollOffMinusOldBlackPoint,
  out float OutMinLum,
  out float OutG22EmuWhitePointNormalised,
  out float OutGAWhitePointNormalised
)
{
#if (ACTUAL_COLOUR_SPACE == CSP_SCRGB)
    OutG22EmuWhitePointNormalised = Ui::HdrBlackFloorFix::Gamma22Emu::G22EmuWhitePoint  / 80.f;
    OutGAWhitePointNormalised     = Ui::HdrBlackFloorFix::GammaAdjustment::GAWhitePoint / 80.f;
#elif (ACTUAL_COLOUR_SPACE == CSP_HDR10)
    OutG22EmuWhitePointNormalised = Ui::HdrBlackFloorFix::Gamma22Emu::G22EmuWhitePoint  / 10000.f;
    OutGAWhitePointNormalised     = Ui::HdrBlackFloorFix::GammaAdjustment::GAWhitePoint / 10000.f;
#else
    OutG22EmuWhitePointNormalised = 0.f;
    OutGAWhitePointNormalised     = 0.f;
#endif


  OutRollOffStoppingPoint = Ui::HdrBlackFloorFix::Lowering::RollOffStoppingPoint / 10000.f;
  OutOldBlackPoint        = Ui::HdrBlackFloorFix::Lowering::OldBlackPoint        / 10000.f;
  float newBlackPoint     = Ui::HdrBlackFloorFix::Lowering::NewBlackPoint        / 10000.f;

  BRANCH()
  if (Ui::HdrBlackFloorFix::Lowering::ProcessingMode != PRO_MODE_RGB)
  {
    OutRollOffStoppingPoint = Csp::Trc::Linear_To::PQ(OutRollOffStoppingPoint);

    OutOldBlackPoint = Csp::Trc::Linear_To::PQ(OutOldBlackPoint);

    newBlackPoint = sign(newBlackPoint)
                  * Csp::Trc::Linear_To::PQ(abs(newBlackPoint));
  }

  OutRollOffMinusOldBlackPoint = OutRollOffStoppingPoint
                               - OutOldBlackPoint;

  OutMinLum = (newBlackPoint - OutOldBlackPoint)
            / OutRollOffMinusOldBlackPoint;

  return;
}


void PS_Harness_HdrBlackFloorFix
(
  in  float4 vpos     : SV_Position,
  in  float2 texcoord : TEXCOORD,
  out float4 Output   : SV_Target0
)
{
  float rollOffStoppingPoint;
  float oldBlackPoint;
  float rollOffMinusOldBlackPoint;
  float minLum;
  float g22EmuWhitePointNormalised;
  float gaWhitePointNormalised;

  Harness_GetParams(rollOffStoppingPoint,
                    oldBlackPoint,
                    rollOffMinusOldBlackPoint,
                    minLum,
                    g22EmuWhitePointNormalised,
                    gaWhitePointNormalised);

  const float4 inputColour = tex2Dfetch(SamplerBackBuffer, int2(vpos.xy));

  bool processingDone = false;

  CO::Colour_Object co;

  co.RGB = inputColour.rgb;

#if (ACTUAL_COLOUR_SPACE == CSP_SCRGB)

  co.trc  = CO_TRC_LINEAR_80;
  co.prim = CO_PRIM_BT709;

#elif (ACTUAL_COLOUR_SPACE == CSP_HDR10)

  co.trc          = CO_TRC_PQ;
  co.prim         = CO_PRIM_BT2020;
  co.is_untouched = true;

#else

  co.trc  = CO_TRC_LINEAR_NORMALISED;
  co.prim = CO_PRIM_BT709;

#endif

  // Consumer path: run all three fix stages on the wrapped pixel.
  Gamma22EmulationAndGammaAdjustment(co,
                                     g22EmuWhitePointNormalised,
                                     processingDone);

  Gamma22Emulation(co,
                   g22EmuWhitePointNormalised,
                   processingDone);

  GammaAdjustment(co,
                  gaWhitePointNormalised,
                  processingDone);

  LowerBlackFloor(co,
                  rollOffStoppingPoint,
                  oldBlackPoint,
                  rollOffMinusOldBlackPoint,
                  minLum,
                  processingDone);

  // BlackPointAdaption directly, in both the scalar and vector overload.
  const float bpaF = BlackPointAdaption(0.5f,
                                        oldBlackPoint,
                                        rollOffMinusOldBlackPoint,
                                        minLum);

  const float3 bpaF3 = BlackPointAdaption(co.RGB,
                                          oldBlackPoint,
                                          rollOffMinusOldBlackPoint,
                                          minLum);

  Output = float4(co.RGB + bpaF3 * 0.001f, inputColour.a + bpaF * 0.f);
}


technique __harness_ReShade_HDR_shaders_hdr_black_floor_fix
<
  ui_label = "Lilium's HDR black floor fix (harness)";
>
{
  pass
  {
    VertexShader = PostProcessVS;
    PixelShader = PS_Harness_HdrBlackFloorFix;
  }
}


#else //(defined(IS_ANALYSIS_CAPABLE_API) && ((ACTUAL_COLOUR_SPACE == CSP_SCRGB || ACTUAL_COLOUR_SPACE == CSP_HDR10) || defined(MANUAL_OVERRIDE_MODE_ENABLE_INTERNAL)))

ERROR_STUFF

technique __harness_ReShade_HDR_shaders_hdr_black_floor_fix
<
  ui_label = "Lilium's HDR black floor fix (harness) (ERROR)";
>
VS_ERROR

#endif //(defined(IS_ANALYSIS_CAPABLE_API) && ((ACTUAL_COLOUR_SPACE == CSP_SCRGB || ACTUAL_COLOUR_SPACE == CSP_HDR10) || defined(MANUAL_OVERRIDE_MODE_ENABLE_INTERNAL)))
