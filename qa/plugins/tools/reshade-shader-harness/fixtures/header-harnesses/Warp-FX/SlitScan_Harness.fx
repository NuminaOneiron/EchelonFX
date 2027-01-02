// ============================================================================
// Header-harness fixture: Warp-FX / SlitScan.fxh
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for a library header that no
// in-tree effect file includes. This is harness instrumentation, not a
// shipping shader; it never runs in a game and defines no user-facing UI.
//
// Environment: SlitScan.fxh includes WarpFX.BlendingModes (-> root
// Blending.fxh) itself; the consumer provides ReShade.fxh, a backbuffer
// texture (: COLOR) + sampler, and an RGBA16 off-screen texture the first
// pass writes the scanned slice into, exactly like the original upstream
// consumer (Radegast-FFXIV/Warp-FX Shaders/SlitScan.fx). The two wrapper
// pixel shaders recreate that consumer: stage one samples the moving scan
// column/row (driven by x_col or the pingpong anim_rate.x, sped by scan_speed
// and frame_rate) and discards every texel outside it, stage two offsets the
// coordinates in the scan direction, masks with the step() ramp and blends
// through ComHeaders::Blending::Blend() under min_depth masking. Every
// uniform the chain declares (x_col, scan_speed, direction, animate,
// frame_rate, anim_rate, min_depth, render_type, blending_amount) is
// referenced from generated code.
//
// Deviations from the upstream consumer, for harness hygiene and correctness
// only: passes use PostProcessVS, the history texel is fetched with
// tex2Dfetch(samplerColor, int2(vpos.xy)) -- the upstream file passes the
// 0..1 texcoord to the fetch intrinsic, which reads texel (0,0)/(1,0)
// instead of the current pixel -- and repeated identical samples are cached.
// ============================================================================

#include "ReShade.fxh"
#include "Warp-FX/Include/SlitScan.fxh"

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
};

sampler ssTarget
{
    Texture = ssTexture;

    AddressU = WRAP;
    AddressV = WRAP;
    AddressW = WRAP;
};

float get_pix_w()
{
    float output = scan_speed * BUFFER_RCP_WIDTH;
    switch (direction)
    {
        case 0:
        case 1:
            output = scan_speed * BUFFER_RCP_WIDTH;
            break;
        case 2:
        case 3:
            output = scan_speed * BUFFER_RCP_HEIGHT;
            break;
    }
    return output;
}

// Stage one: write the currently scanned column/row into ssTexture; discard
// everything else so the previous frames survive.
void PS_Harness_SlitScan_Stage(float4 vpos : SV_Position, float2 texcoord : TEXCOORD, out float4 color : SV_Target)
{
    const float scan_col = animate ? anim_rate.x : x_col;

    float4 col_pixels = tex2D(samplerColor, texcoord);
    switch (direction)
    {
        case 0:
        case 1:
            col_pixels = tex2D(samplerColor, float2(scan_col, texcoord.y));
            break;
        case 2:
        case 3:
            col_pixels = tex2D(samplerColor, float2(texcoord.x, scan_col));
            break;
    }

    const float pix_w = get_pix_w();
    float slice_to_fill;
    switch (direction)
    {
        case 0:
        case 2:
            slice_to_fill = (frame_rate * pix_w) % 1;
            break;
        case 1:
        case 3:
            slice_to_fill = abs(1 - ((frame_rate * pix_w) % 1));
            break;
    }

    float4 col_to_write = tex2Dfetch(samplerColor, int2(vpos.xy));
    switch (direction)
    {
        case 0:
        case 1:
            if (texcoord.x >= slice_to_fill - pix_w && texcoord.x <= slice_to_fill + pix_w)
                col_to_write.rgba = col_pixels.rgba;
            else
                discard;
            break;
        case 2:
        case 3:
            if (texcoord.y >= slice_to_fill - pix_w && texcoord.y <= slice_to_fill + pix_w)
                col_to_write.rgba = col_pixels.rgba;
            else
                discard;
            break;
    }

    color = col_to_write;
}

// Stage two: shift the image in the scan direction and blend the stored
// history in through the step() mask.
void PS_Harness_SlitScan_Post(float4 vpos : SV_Position, float2 texcoord : TEXCOORD, out float4 color : SV_Target)
{
    const float depth = ReShade::GetLinearizedDepth(texcoord).r;
    float2 uv = texcoord;
    const float4 screen = tex2D(samplerColor, texcoord);
    const float pix_w = get_pix_w();

    const float scan_col = animate ? anim_rate.x : x_col;

    switch (direction)
    {
        case 0:
            uv.x += (frame_rate * pix_w) - scan_col % 1;
            break;
        case 1:
            uv.x -= (frame_rate * pix_w) - (1 - scan_col) % 1;
            break;
        case 2:
            uv.y += (frame_rate * pix_w) - scan_col % 1;
            break;
        case 3:
            uv.y -= (frame_rate * pix_w) - (1 - scan_col) % 1;
            break;
    }

    const float4 scanned = tex2D(ssTarget, uv);

    float4 mask;
    switch (direction)
    {
        case 0:
            mask = step(texcoord.x, scan_col);
            break;
        case 1:
            mask = step(scan_col, texcoord.x);
            break;
        case 2:
            mask = step(texcoord.y, scan_col);
            break;
        case 3:
            mask = step(scan_col, texcoord.y);
            break;
    }

    if (depth >= min_depth)
        color = lerp(
            screen,
            float4(ComHeaders::Blending::Blend(render_type, screen.rgb, scanned.rgb, blending_amount), 1.0),
            mask);
    else
        color = screen;
}

technique __harness_WarpFX_SlitScan
{
    pass
    {
        VertexShader = PostProcessVS;
        PixelShader = PS_Harness_SlitScan_Stage;

        RenderTarget = ssTexture;
    }

    pass
    {
        VertexShader = PostProcessVS;
        PixelShader = PS_Harness_SlitScan_Post;
    }
}
