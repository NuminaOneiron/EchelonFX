// ============================================================================
// Header-harness fixture: Warp-FX / Wave.fxh
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for a library header that no
// in-tree effect file includes. This is harness instrumentation, not a
// shipping shader; it never runs in a game and defines no user-facing UI.
//
// Environment: Wave.fxh includes WarpFX.Animate (with the ANIMATE_APA combo
// variant: amplitude/phase/angle animation), WarpFX.Depth and
// WarpFX.BlendingModes (-> root Blending.fxh) itself; the consumer provides
// ReShade.fxh and a backbuffer texture (: COLOR) + sampler, exactly like the
// original upstream consumer (Radegast-FFXIV/Warp-FX Shaders/Wave.fx). The
// wrapper pixel shader recreates that consumer's rotated sinusoidal
// displacement (wave_type selects the X/X or X/Y coupling); every uniform the
// chain declares (wave_type, angle, period, amplitude, phase, animate,
// anim_rate, anim_rate_multiplier, depth_bounds, min_depth, render_type,
// blending_amount) is referenced from generated code, together with
// ComHeaders::Blending::Blend().
//
// Deviations from the upstream consumer, for harness hygiene and correctness
// only: the pass uses PostProcessVS, upstream's dead waveTarget texture is
// not reproduced, and the dead pre-blend of an uninitialized local color
// value (overwritten on every path before use) is dropped -- the final
// in-bounds branch performs the blend.
// ============================================================================

#include "ReShade.fxh"
#include "Warp-FX/Include/Wave.fxh"

texture texColorBuffer : COLOR;

sampler samplerColor
{
    Texture = texColorBuffer;

    AddressU = MIRROR;
    AddressV = MIRROR;
    AddressW = MIRROR;

    MagFilter = LINEAR;
    MinFilter = LINEAR;
    MipFilter = LINEAR;

    SRGBTexture = false;
};

// Pixel Shader
float4 PS_Harness_Wave(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
    const float ar = 1.0 * (float)BUFFER_HEIGHT / (float)BUFFER_WIDTH;
    const float2 center = float2(0.5 / ar, 0.5);
    const float depth = ReShade::GetLinearizedDepth(texcoord).r;
    float2 tc = texcoord;
    const float4 base = tex2D(samplerColor, texcoord);
    float4 color;

    tc.x /= ar;

    const float theta = radians(animate == 3 ? (anim_rate * 0.01 * anim_rate_multiplier % 360.0) : angle);
    float2 sc;
    float2 _sc;
    sincos(theta, sc.y, sc.x);
    sincos(-theta, _sc.y, _sc.x);

    tc = float2(dot(tc - center, float2(sc.x, -sc.y)), dot(tc - center, float2(sc.y, sc.x)));
    if (wave_type == 0)
    {
        switch (animate)
        {
            default:
                tc.x += amplitude * sin((tc.x * period * 10) + phase);
                break;
            case 1:
                tc.x += (sin(anim_rate * 0.001 * anim_rate_multiplier) * amplitude) * sin((tc.x * period * 10) + phase);
                break;
            case 2:
                tc.x += amplitude * sin((tc.x * period * 10) + (anim_rate * 0.001 * anim_rate_multiplier));
                break;
        }
    }
    else
    {
        switch (animate)
        {
            default:
                tc.x += amplitude * sin((tc.y * period * 10) + phase);
                break;
            case 1:
                tc.x += (sin(anim_rate * 0.001 * anim_rate_multiplier) * amplitude) * sin((tc.y * period * 10) + phase);
                break;
            case 2:
                tc.x += amplitude * sin((tc.y * period * 10) + (anim_rate * 0.001 * anim_rate_multiplier));
                break;
        }
    }
    tc = float2(dot(tc, float2(_sc.x, -_sc.y)), dot(tc, float2(_sc.y, _sc.x))) + center;

    tc.x *= ar;

    float blending_factor;
    if (render_type)
        blending_factor = lerp(0, abs(amplitude) * lerp(10, 1, abs(amplitude)), blending_amount);
    else
        blending_factor = blending_amount;

    const float out_depth = ReShade::GetLinearizedDepth(tc).r;
    const bool in_depth_bounds = out_depth >= depth_bounds.x && out_depth <= depth_bounds.y;

    if (in_depth_bounds)
    {
        color = tex2D(samplerColor, tc);
        color.rgb = ComHeaders::Blending::Blend(render_type, base.rgb, color.rgb, blending_factor);
    }
    else
    {
        color = base;
    }

    if (depth < min_depth)
        color = base;

    return color;
}

technique __harness_WarpFX_Wave
{
    pass
    {
        VertexShader = PostProcessVS;
        PixelShader = PS_Harness_Wave;
    }
}
