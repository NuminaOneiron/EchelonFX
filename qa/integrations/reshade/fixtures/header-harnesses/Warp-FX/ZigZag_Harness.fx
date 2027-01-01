// ============================================================================
// Header-harness fixture: Warp-FX / ZigZag.fxh
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for a library header that no
// in-tree effect file includes. This is harness instrumentation, not a
// shipping shader; it never runs in a game and defines no user-facing UI.
//
// Environment: ZigZag.fxh includes the complete WarpFX.* infrastructure chain
// itself (WarpFX.Animate with the ANIMATE_AP variant: amplitude/phase
// animation, WarpFX.Depth, WarpFX.Positional, WarpFX.Radial,
// WarpFX.AspectRatio, WarpFX.Offsets, WarpFX.Transforms,
// WarpFX.BlendingModes -> root Blending.fxh); none of them include
// ReShade.fxh, so the consumer provides it first, plus a backbuffer texture
// (: COLOR) + sampler, exactly like the original upstream consumer
// (Radegast-FFXIV/Warp-FX Shaders/ZigZag.fx). The wrapper pixel shader
// recreates that consumer's radial zig-zag twist; every uniform the chain
// declares (angle, period, amplitude, phase, aspect_ratio,
// aspect_ratio_angle, x_coord, y_coord, use_mouse_point, mouse_coordinates,
// radius, tension, animate, anim_rate, anim_rate_multiplier,
// use_offset_coords, offset_x, offset_y, depth_bounds, min_depth,
// render_type, blending_amount) is referenced from generated code, together
// with swirlTransform() and ComHeaders::Blending::Blend().
//
// Deviations from the upstream consumer, for harness hygiene only: the pass
// uses PostProcessVS and repeated identical base samples are cached.
// ============================================================================

#include "ReShade.fxh"
#include "Warp-FX/Include/ZigZag.fxh"

texture texColorBuffer : COLOR;

sampler samplerColor
{
    Texture = texColorBuffer;

    AddressU = MIRROR;
    AddressV = MIRROR;
    AddressW = MIRROR;
};

// Pixel Shader
float4 PS_Harness_ZigZag(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
    float2 tc = texcoord;
    const float ar_raw = 1.0 * (float)BUFFER_HEIGHT / (float)BUFFER_WIDTH;
    const float depth = ReShade::GetLinearizedDepth(texcoord).r;
    float4 color;
    const float4 base = tex2D(samplerColor, texcoord);
    float ar = lerp(ar_raw, 1, aspect_ratio * 0.01);

    float2 center = float2(x_coord, y_coord);
    float2 offset_center = float2(offset_x, offset_y);

    if (use_mouse_point)
        center = float2(mouse_coordinates.x * BUFFER_RCP_WIDTH, mouse_coordinates.y * BUFFER_RCP_HEIGHT);

    center = mul(swirlTransform(radians(aspect_ratio_angle)), center);

    tc = mul(swirlTransform(radians(aspect_ratio_angle)), tc - center);
    tc += mul(swirlTransform(radians(aspect_ratio_angle)), center);

    center.x /= ar;
    offset_center.x /= ar;
    tc.x /= ar;

    const float dist = distance(tc, center);
    const float tension_radius = lerp(radius - dist, radius, tension);
    const float percent = max(radius - dist, 0) / tension_radius;
    const float percent_squared = percent * percent;
    const float theta = percent_squared * (animate == 1 ? amplitude * sin(anim_rate * 0.0005 * anim_rate_multiplier) : amplitude) * sin(percent_squared / period * radians(angle) + (phase + (animate == 2 ? 0.00075 * anim_rate * anim_rate_multiplier : 0)));

    tc = mul(swirlTransform(theta), tc - center);

    if (use_offset_coords)
        tc += offset_center;
    else
        tc += center;

    tc.x *= ar;
    center.x *= ar;

    center = mul(swirlTransform(radians(-aspect_ratio_angle)), center);

    tc = mul(swirlTransform(radians(-aspect_ratio_angle)), tc - center);
    tc += mul(swirlTransform(radians(-aspect_ratio_angle)), center);

    const float out_depth = ReShade::GetLinearizedDepth(tc).r;
    const bool in_depth_bounds = out_depth >= depth_bounds.x && out_depth <= depth_bounds.y;

    float blending_factor;
    if (render_type)
        blending_factor = lerp(0, percent_squared, blending_amount);
    else
        blending_factor = blending_amount;

    if (in_depth_bounds)
    {
        const float4 warped = tex2D(samplerColor, tc);

        if (use_offset_coords)
        {
            float2 offset_coords_adjust = float2(offset_x, offset_y);
            offset_coords_adjust.x *= ar;

            if (dist <= tension_radius)
            {
                color = warped;
                color.rgb = ComHeaders::Blending::Blend(render_type, base.rgb, color.rgb, blending_factor);
            }
            else
                color = base;
        }
        else
        {
            color = warped;
            color.rgb = ComHeaders::Blending::Blend(render_type, base.rgb, color.rgb, blending_factor);
        }
    }
    else
    {
        color = base;
    }

    if (depth < min_depth)
        color = base;

    return color;
}

technique __harness_WarpFX_ZigZag
{
    pass
    {
        VertexShader = PostProcessVS;
        PixelShader = PS_Harness_ZigZag;
    }
}
