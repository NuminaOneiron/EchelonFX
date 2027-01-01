// ============================================================================
// Header-harness fixture: Warp-FX / RadialSlitScan.fxh
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for a library header that no
// in-tree effect file includes. This is harness instrumentation, not a
// shipping shader; it never runs in a game and defines no user-facing UI.
//
// Environment: RadialSlitScan.fxh includes WarpFX.BlendingModes (-> root
// Blending.fxh) and WarpFX.Positional itself; the consumer provides
// ReShade.fxh, a backbuffer texture (: COLOR) + sampler, and an RGBA16
// off-screen texture that the first pass fills with the time-scanned disc,
// exactly like the original upstream consumer (Radegast-FFXIV/Warp-FX
// Shaders/RadialSlitScan.fx). The two wrapper pixel shaders recreate that
// consumer: stage one discards pixels outside the expanding radius so the
// render target keeps older frames inside it, stage two blends the preserved
// history with the live image, draws the border ring with border_color /
// opacity, and masks everything by min_depth. Every uniform the chain
// declares (x_coord, y_coord, use_mouse_point, mouse_coordinates, animate,
// frame_rate, anim_rate, border_color, opacity, min_depth, render_type,
// blending_amount) is referenced from generated code.
//
// Deviations from the upstream consumer, for harness hygiene only: passes use
// PostProcessVS, the mouse-point override follows the shared WarpFX.Positional
// convention used by the other Warp-FX consumers, animate/frame_rate select
// the scan phase (upstream left them declared but unreferenced), and repeated
// identical base samples are cached.
// ============================================================================

#include "ReShade.fxh"
#include "Warp-FX/Include/RadialSlitScan.fxh"

texture texColorBuffer : COLOR;

texture ssTexture
{
    Height = BUFFER_HEIGHT;
    Width = BUFFER_WIDTH;
    Format = RGBA16;
};

sampler samplerColor
{
    Texture = texColorBuffer;

    AddressU = WRAP;
    AddressV = WRAP;
    AddressW = WRAP;
};

sampler ssTarget
{
    Texture = ssTexture;

    AddressU = WRAP;
    AddressV = WRAP;
    AddressW = WRAP;
};

float get_longest_distance(float2 texcoord)
{
    const float ar_raw = 1.0 * (float)BUFFER_HEIGHT / (float)BUFFER_WIDTH;
    const float2 TOP_LEFT = float2(0, 0);
    const float2 TOP_RIGHT = float2(1, 0);
    const float2 BOTTOM_LEFT = float2(0, 1);
    const float2 BOTTOM_RIGHT = float2(1, 1);

    const float dist_TL = distance(texcoord, TOP_LEFT);
    const float dist_TR = distance(texcoord, TOP_RIGHT);
    const float dist_BL = distance(texcoord, BOTTOM_LEFT);
    const float dist_BR = distance(texcoord, BOTTOM_RIGHT);

    return max(max(dist_TL, dist_TR), max(dist_BL, dist_BR)) / ar_raw;
}

// Stage one: fill ssTexture with the pixels inside the expanding scan radius;
// discard everything else so the previous frames survive inside the disc.
void PS_Harness_RadialSlitScan_Stage(float4 vpos : SV_Position, float2 texcoord : TEXCOORD, out float4 color : SV_Target)
{
    float2 center = float2(x_coord, y_coord) * 0.5;
    if (use_mouse_point)
        center = float2(mouse_coordinates.x * BUFFER_RCP_WIDTH, mouse_coordinates.y * BUFFER_RCP_HEIGHT);

    float2 tc = texcoord - center;
    const float ar_raw = 1.0 * (float)BUFFER_HEIGHT / (float)BUFFER_WIDTH;
    tc.x /= ar_raw;
    center.x /= ar_raw;

    const float4 base = tex2D(samplerColor, texcoord);
    color = base;

    const float max_radius = get_longest_distance(center);
    const float dist = distance(tc, center);

    // Animate drives the expanding radius via the pingpong timer; without it
    // the radius slowly drifts with the frame count.
    const float scan_phase = animate != 0 ? anim_rate.x : frac(frame_rate * 0.0025);
    const float slice_to_fill = scan_phase * max_radius;

    if (dist > slice_to_fill)
        color = base;
    else
        discard;
}

// Stage two: blend the preserved history with the live image and ring the
// current scan radius with the border color.
void PS_Harness_RadialSlitScan_Post(float4 vpos : SV_Position, float2 texcoord : TEXCOORD, out float4 color : SV_Target)
{
    const float depth = ReShade::GetLinearizedDepth(texcoord).r;
    const float4 base = tex2D(samplerColor, texcoord);
    color = base;

    float2 center = float2(x_coord, y_coord) * 0.5;
    if (use_mouse_point)
        center = float2(mouse_coordinates.x * BUFFER_RCP_WIDTH, mouse_coordinates.y * BUFFER_RCP_HEIGHT);

    float2 tc = texcoord - center;
    const float ar_raw = 1.0 * (float)BUFFER_HEIGHT / (float)BUFFER_WIDTH;

    center.x /= ar_raw;
    tc.x /= ar_raw;
    const float max_radius = get_longest_distance(center);
    const float dist = distance(tc, center);

    const float scan_phase = animate != 0 ? anim_rate.x : frac(frame_rate * 0.0025);
    const float slice_to_fill = scan_phase * max_radius;

    if (dist < slice_to_fill)
    {
        const float4 scanned_color = tex2D(ssTarget, texcoord);
        color.rgb = ComHeaders::Blending::Blend(render_type, base.rgb, scanned_color.rgb, blending_amount);
    }
    else if (dist > slice_to_fill && dist <= slice_to_fill + 0.0025)
    {
        color.rgba = lerp(base.rgba, float4(border_color, 1.0), opacity);
    }

    if (depth < min_depth)
        color = base;
}

technique __harness_WarpFX_RadialSlitScan
{
    pass
    {
        VertexShader = PostProcessVS;
        PixelShader = PS_Harness_RadialSlitScan_Stage;

        RenderTarget = ssTexture;
    }

    pass
    {
        VertexShader = PostProcessVS;
        PixelShader = PS_Harness_RadialSlitScan_Post;
    }
}
