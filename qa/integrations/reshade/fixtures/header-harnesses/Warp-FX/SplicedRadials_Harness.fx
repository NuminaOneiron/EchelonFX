// ============================================================================
// Header-harness fixture: Warp-FX / SplicedRadials.fxh
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for a library header that no
// in-tree effect file includes. This is harness instrumentation, not a
// shipping shader; it never runs in a game and defines no user-facing UI.
//
// Environment: SplicedRadials.fxh includes Swirl.fxh, which pulls in the
// complete WarpFX.* infrastructure chain (WarpFX.Animate with the ANIMATE_NY
// variant, WarpFX.Depth, WarpFX.Positional, WarpFX.Radial, WarpFX.AspectRatio,
// WarpFX.Offsets, WarpFX.Transforms, WarpFX.BlendingModes -> root Blending.fxh)
// and adds the swirl parameters. The consumer provides ReShade.fxh, a
// backbuffer texture (: COLOR) + sampler, exactly like the original upstream
// consumer (Radegast-FFXIV/Warp-FX Shaders/SplicedRadials.fx). The wrapper
// pixel shader recreates that consumer's spliced-wedge swirl math; every
// uniform the chain declares (number_splices, inner_radius, angle, inverse,
// aspect_ratio, aspect_ratio_angle, x_coord, y_coord, use_mouse_point,
// mouse_coordinates, radius, tension, animate, anim_rate,
// anim_rate_multiplier, use_offset_coords, offset_x, offset_y, depth_bounds,
// min_depth, render_type, blending_amount) is referenced from generated code,
// together with swirlTransform() and ComHeaders::Blending::Blend().
//
// Deviations from the upstream consumer, for harness hygiene only: the pass
// uses PostProcessVS and repeated identical base samples are cached.
// ============================================================================

#include "ReShade.fxh"
#include "Warp-FX/Include/SplicedRadials.fxh"

texture texColorBuffer : COLOR;

sampler samplerColor
{
    Texture = texColorBuffer;

    AddressU = MIRROR;
    AddressV = MIRROR;
    AddressW = MIRROR;
};

// Pixel Shader
float4 PS_Harness_SplicedRadials(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
    float4 color;
    float2 tc = texcoord;

    const float4 base = tex2D(samplerColor, texcoord);
    const float ar_raw = 1.0 * (float)BUFFER_HEIGHT / (float)BUFFER_WIDTH;
    float ar = lerp(ar_raw, 1, aspect_ratio * 0.01);

    const float depth = ReShade::GetLinearizedDepth(texcoord).r;
    float2 center = float2(x_coord, y_coord);
    float2 offset_center = float2(offset_x, offset_y);

    if (use_mouse_point)
        center = float2(mouse_coordinates.x * BUFFER_RCP_WIDTH, mouse_coordinates.y * BUFFER_RCP_HEIGHT);

    if (aspect_ratio_angle)
    {
        center = mul(swirlTransform(radians(aspect_ratio_angle)), center);

        tc = mul(swirlTransform(radians(aspect_ratio_angle)), tc - center);
        tc += mul(swirlTransform(radians(aspect_ratio_angle)), center);
    }

    center.x /= ar;
    offset_center.x /= ar;

    tc.x /= ar;

    const float dist = distance(tc, center);
    const float dist_radius = radius - dist;
    const float tension_radius = lerp(radius - dist, radius, tension);
    const float tension_dist = lerp(dist_radius, tension_radius, tension);
    float percent;
    float theta;

    float splice_width = (tension_radius - inner_radius) / number_splices;
    splice_width = frac(splice_width);
    float cur_splice = max(dist_radius, 0) / splice_width;
    cur_splice = cur_splice - frac(cur_splice);
    float splice_angle = (angle / number_splices) * cur_splice;
    if (dist_radius > tension_radius - inner_radius)
        splice_angle = angle;
    theta = radians(splice_angle * (animate == 1 ? sin(anim_rate * 0.0005) : 1.0));

    tc = mul(swirlTransform(theta), tc - center);
    if (use_offset_coords)
        tc += offset_center;
    else
        tc += center;
    tc.x *= ar;

    if (aspect_ratio_angle)
    {
        center.x *= ar;
        center = mul(swirlTransform(radians(-aspect_ratio_angle)), center);

        tc = mul(swirlTransform(radians(-aspect_ratio_angle)), tc - center);
        tc += mul(swirlTransform(radians(-aspect_ratio_angle)), center);
    }

    const float out_depth = ReShade::GetLinearizedDepth(tc).r;
    const bool in_depth_bounds = out_depth >= depth_bounds.x && out_depth <= depth_bounds.y;

    if (in_depth_bounds)
    {
        const float4 warped = tex2D(samplerColor, tc);
        if (use_offset_coords)
            color = theta ? warped : base;
        else
            color = warped;

        if (dist <= radius)
            color.rgb = ComHeaders::Blending::Blend(render_type, base.rgb, color.rgb, blending_amount);
    }
    else
    {
        color = base;
    }

    if (depth < min_depth)
        color = base;

    return color;
}

technique __harness_WarpFX_SplicedRadials
{
    pass
    {
        VertexShader = PostProcessVS;
        PixelShader = PS_Harness_SplicedRadials;
    }
}
