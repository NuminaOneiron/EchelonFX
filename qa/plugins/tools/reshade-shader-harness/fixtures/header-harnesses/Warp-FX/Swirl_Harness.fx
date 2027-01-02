// ============================================================================
// Header-harness fixture: Warp-FX / Swirl.fxh
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for a library header that no
// in-tree effect file includes. This is harness instrumentation, not a
// shipping shader; it never runs in a game and defines no user-facing UI.
//
// Environment: Swirl.fxh includes the complete WarpFX.* infrastructure chain
// itself (WarpFX.Animate with the ANIMATE_NY variant, WarpFX.Depth,
// WarpFX.Positional, WarpFX.Radial, WarpFX.AspectRatio, WarpFX.Offsets,
// WarpFX.Transforms, WarpFX.BlendingModes -> root Blending.fxh); none of them
// include ReShade.fxh, so the consumer provides it first, plus a backbuffer
// texture (: COLOR) + sampler, exactly like the original upstream consumer
// (Radegast-FFXIV/Warp-FX Shaders/Swirl.fx). The wrapper pixel shader
// recreates that consumer's radial swirl math (inner_radius falloff, inverse
// mode, animated angle); every uniform the chain declares (inner_radius,
// angle, inverse, aspect_ratio, aspect_ratio_angle, x_coord, y_coord,
// use_mouse_point, mouse_coordinates, radius, tension, animate, anim_rate,
// anim_rate_multiplier, use_offset_coords, offset_x, offset_y, depth_bounds,
// min_depth, render_type, blending_amount) is referenced from generated code,
// together with swirlTransform() and ComHeaders::Blending::Blend().
//
// Deviations from the upstream consumer, for harness hygiene only: the pass
// uses PostProcessVS and repeated identical base samples are cached.
// ============================================================================

#include "ReShade.fxh"
#include "Warp-FX/Include/Swirl.fxh"

texture texColorBuffer : COLOR;

sampler samplerColor
{
    Texture = texColorBuffer;

    AddressU = MIRROR;
    AddressV = MIRROR;
    AddressW = MIRROR;
};

// Pixel Shader
float4 PS_Harness_Swirl(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
    float4 color;
    const float ar_raw = (float)BUFFER_HEIGHT / (float)BUFFER_WIDTH;
    const float depth = ReShade::GetLinearizedDepth(texcoord).r;
    float2 tc = texcoord;
    const float4 base = tex2D(samplerColor, texcoord);
    float ar = lerp(ar_raw, 1, aspect_ratio * 0.01);

    float2 center = float2(x_coord, y_coord);
    float2 offset_center = float2(offset_x, offset_y);
    float2 ar_angle_multiplier;
    sincos(radians(aspect_ratio_angle), ar_angle_multiplier.y, ar_angle_multiplier.x);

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

    // Distance to the current coordinate from the center of the swirl.
    const float dist = distance(center, tc);
    const float dist_radius = radius - dist;
    const float tension_radius = lerp(radius - dist, radius, tension);
    float percent;
    float theta;

    percent = max(dist_radius, 0) / tension_radius;
    if (inverse && dist < radius)
        percent = 1 - percent;

    if (dist_radius > radius - inner_radius)
        percent = 0;

    theta = percent * percent;

    if (!animate)
        theta *= radians(angle);
    else
        theta *= radians(angle * sin(anim_rate * 0.0005 * anim_rate_multiplier));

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
            color = percent ? warped : base;
        else
            color = warped;

        float blending_factor;

        if (render_type)
            blending_factor = lerp(0, dist_radius * tension_radius * 10, blending_amount);
        else
            blending_factor = blending_amount;

        if (percent)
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

technique __harness_WarpFX_Swirl
{
    pass
    {
        VertexShader = PostProcessVS;
        PixelShader = PS_Harness_Swirl;
    }
}
