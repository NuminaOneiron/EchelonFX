// ============================================================================
// Header-harness fixture: Warp-FX / BulgePinch.fxh
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for a library header that no
// in-tree effect file includes (the package ships only headers; the consumer
// effect is missing). This is harness instrumentation, not a shipping shader;
// it never runs in a game and defines no user-facing UI.
//
// Environment: exactly what the header requires. BulgePinch.fxh pulls in the
// full WarpFX.* infrastructure chain itself (WarpFX.Animate with the
// ANIMATE_NY combo variant, WarpFX.Depth, WarpFX.Positional, WarpFX.Radial,
// WarpFX.AspectRatio, WarpFX.Offsets, WarpFX.Transforms and
// WarpFX.BlendingModes -> root Blending.fxh); none of them include
// ReShade.fxh, so the consumer provides it first, plus a backbuffer texture
// (: COLOR semantic) and sampler exactly like the original upstream consumer
// (Radegast-FFXIV/Warp-FX Shaders/BulgePinch.fx). The wrapper pixel shader
// recreates that consumer's bulge/pinch math, exercising every uniform the
// header chain declares (aspect_ratio, aspect_ratio_angle, x_coord, y_coord,
// use_mouse_point, mouse_coordinates, radius, tension, magnitude, animate,
// anim_rate, anim_rate_multiplier, use_offset_coords, offset_x, offset_y,
// depth_bounds, min_depth, render_type, blending_amount) plus the public
// functions swirlTransform() and ComHeaders::Blending::Blend(), so they are
// code-generated (not merely parsed) for every compile target.
//
// Deviations from the upstream consumer, for harness hygiene only: passes use
// the shared PostProcessVS instead of a duplicated vertex shader, the base
// texel is sampled once and cached, and technique UI annotations are dropped
// (fixtures have no UI).
// ============================================================================

#include "ReShade.fxh"
#include "Warp-FX/Include/BulgePinch.fxh"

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

float4 PS_Harness_BulgePinch(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
    float2 tc = texcoord;
    const float ar_raw = 1.0 * (float)BUFFER_HEIGHT / (float)BUFFER_WIDTH;
    float ar = lerp(ar_raw, 1, aspect_ratio * 0.01);

    float2 center = float2(x_coord, y_coord);
    float2 offset_center = float2(offset_x, offset_y);
    if (use_mouse_point)
        center = float2(mouse_coordinates.x * BUFFER_RCP_WIDTH, mouse_coordinates.y * BUFFER_RCP_HEIGHT);

    center = mul(swirlTransform(radians(aspect_ratio_angle)), center);

    tc = mul(swirlTransform(radians(aspect_ratio_angle)), tc - center);
    tc += mul(swirlTransform(radians(aspect_ratio_angle)), center);

    const float4 base = tex2D(samplerColor, texcoord);
    const float depth = ReShade::GetLinearizedDepth(texcoord).r;
    float4 color = base;

    center.x /= ar;
    offset_center.x /= ar;
    tc.x /= ar;

    float dist = distance(tc, center);

    const float anim_mag = (animate == 1 ? magnitude * sin(radians(anim_rate * 0.05 * anim_rate_multiplier)) : magnitude);
    const float tension_radius = lerp(dist, radius, tension);
    const float percent = dist / tension_radius;
    const float inv_percent = tension_radius / dist;

    if (anim_mag > 0)
        tc = (tc - center) * lerp(1.0, smoothstep(0.0, inv_percent, percent), anim_mag * 0.75);
    else
        tc = (tc - center) * lerp(1.0, pow(abs(percent), 1.0 + anim_mag * 0.75) * inv_percent, 1.0 - percent);

    if (use_offset_coords)
        tc += offset_center;
    else
        tc += center;
    tc.x *= ar;
    center.x *= ar;

    // Rotate the image back and apply the aspect ratio angle.
    center = mul(swirlTransform(radians(-aspect_ratio_angle)), center);

    tc = mul(swirlTransform(radians(-aspect_ratio_angle)), tc - center);
    tc += mul(swirlTransform(radians(-aspect_ratio_angle)), center);

    const float out_depth = ReShade::GetLinearizedDepth(tc).r;
    const bool in_depth_bounds = out_depth >= depth_bounds.x && out_depth <= depth_bounds.y;

    float blending_factor;
    if (render_type)
        blending_factor = lerp(0, 1 - percent, blending_amount);
    else
        blending_factor = blending_amount;

    if (tension_radius >= dist && in_depth_bounds)
    {
        const float4 warped = tex2D(samplerColor, tc);
        if (use_offset_coords)
            color = (dist <= tension_radius) ? warped : base;
        else
            color = warped;

        color.rgb = ComHeaders::Blending::Blend(render_type, base.rgb, color.rgb, blending_factor);
    }

    if (depth < min_depth)
        color = base;

    return color;
}

technique __harness_WarpFX_BulgePinch
{
    pass
    {
        VertexShader = PostProcessVS;
        PixelShader = PS_Harness_BulgePinch;
    }
}
