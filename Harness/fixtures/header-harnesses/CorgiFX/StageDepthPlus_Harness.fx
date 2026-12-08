// ============================================================================
// Header-harness fixture: CorgiFX / "StageDepthPlus with depth buffer
// modification" package (ReShade.fxh + StageDepthPlusMap.fxh)
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for CorgiFX's modified
// ReShade.fxh (a drop-in replacement that mixes a user-supplied depth-map
// image into the game depth buffer) and its StageDepthPlusMap.fxh helper
// (rotate + TextureCoordsModifier). The StageDepthPlus effect that consumes
// this package ships outside this tree, so this fixture provides the
// consumer side. This is harness instrumentation, not a shipping shader.
//
// Environment: exactly what the package requires itself. The modified
// ReShade.fxh IS the entry point: a consumer includes it instead of the
// stock header (it provides PostProcessVS, the ReShade namespace, the
// backbuffer/depth samplers and the overridden GetLinearizedDepth) and it
// includes StageDepthPlusMap.fxh itself — including that helper again would
// duplicate its functions, since it has no include guard. Enabling
// RESHADE_MIX_STAGE_DEPTH_PLUS_MAP (the package's documented preprocessor
// switch) pulls in the StageDepthmap.png / StageMask.png depth-map textures
// and the layer placement uniforms; both images ship in
// Textures/CorgiFX/ at 1920x1080, so STAGE_TEXTURE_WIDTH/HEIGHT are pinned
// to match and the declared texture sizes agree with the real files.
//
// The wrapper pixel shader calls the mixed-depth GetLinearizedDepth() (which
// exercises TextureCoordsModifier, rotate, both image samplers and the depth
// reconstruction math) and additionally calls the two StageDepthPlusMap
// helpers directly so they are code-generated on their own as well.
// ============================================================================

#define RESHADE_MIX_STAGE_DEPTH_PLUS_MAP 1
#define STAGE_TEXTURE_WIDTH 1920
#define STAGE_TEXTURE_HEIGHT 1080

#include "CorgiFX/StageDepthPlus with depth buffer modification/ReShade.fxh"

float4 PS_Harness_StageDepthPlus(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
        // The package's core API: linearized depth with the depth-map image mixed
        // in (uses RSLayer_Pos/Scale/Axis/FlipH/FlipV, RSStage_depth, RSUseMask,
        // the RSDepthMap/RSMask samplers and TextureCoordsModifier/rotate; the
        // mixed-mode declarations all live inside the ReShade namespace).
        float mixedDepth = ReShade::GetLinearizedDepth(texcoord);

        // The helpers from StageDepthPlusMap.fxh called directly: a rotated,
        // flipped and scaled layer coordinate lookup.
        float2 layerUV = ReShade::TextureCoordsModifier(
                texcoord, ReShade::RSLayer_Pos, ReShade::RSLayer_Scale, ReShade::RSAxis, ReShade::RSFlipH, ReShade::RSFlipV);
        float2 rotated = ReShade::rotate(texcoord, float2(0.5, 0.5), 0.25);

        // Depth-map image read through the same modified coordinates the mixed
        // path uses, so the image samplers are exercised visibly.
        float4 stageImage = tex2D(ReShade::RSDepthMap_sampler, layerUV);

        // Fold every exercised path into one deterministic output.
        return saturate(float4(stageImage.rgb * 0.5, mixedDepth * 0.5 + dot(rotated, 0.25)));
}

technique __harness_CorgiFX_StageDepthPlus
{
        pass
        {
                VertexShader = PostProcessVS;
                PixelShader = PS_Harness_StageDepthPlus;
        }
}
