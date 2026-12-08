// ============================================================================
// Header-harness fixture: Warp-FX / Drunk.fxh
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for a library header that no
// in-tree effect file includes. This is harness instrumentation, not a
// shipping shader; it never runs in a game and defines no user-facing UI.
//
// Environment: Drunk.fxh includes WarpFX.Depth, WarpFX.Transforms and
// WarpFX.BlendingModes itself and redefines fmod() as a macro (the header
// fixes the unparenthesized upstream definition); MAX_LINE / MAX_PTS and the
// anim_rate timer uniform also come from the header. The consumer provides
// ReShade.fxh (none of the chain includes it) plus a backbuffer texture and
// sampler, exactly like the original upstream consumer
// (Radegast-FFXIV/Warp-FX Shaders/Drunk.fx, a wave distortion by Michael
// Fabian Dirks, modified by Radegast Stravinsky). The wrapper recreates that
// consumer: a jitter table addressed through the header's fmod macro, the
// swirlTransform() rotation from WarpFX.Transforms, and depth masking with
// depth_bounds / min_depth, blended through ComHeaders::Blending::Blend().
// Every uniform the chain declares (p_drunk_strength, p_drunk_speed, angle,
// angle_speed, anim_rate, depth_bounds, min_depth, render_type,
// blending_amount) is referenced from generated code.
//
// Deviations from the upstream consumer, for harness hygiene only: the pass
// uses PostProcessVS, and repeated identical tex2D(samplerColor, texcoord)
// expressions reuse the cached base sample.
// ============================================================================

#include "ReShade.fxh"
#include "Warp-FX/Include/Drunk.fxh"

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

// Helper Functions
float random_time_at(uint i)
{
    const float x[] = { .2, .8, -.2, .452, -.2832, .8,
                    -.28, -1, -.42, -.89, .72, -.29,
                       .75, .25, .33, .67, .98, .01,
                   -.28, 0.8, -.32, -.189, .11, .84,
                   -.48, 0.1, -.2323, -.555, .421, .23,
                   -.28, 0.3, -1.3333, 1.333, 4, 1 };

    return x[i];
}

float2 mult_at(int x, int y)
{
    // Uses the header's parenthesized fmod() macro definition.
    float x2 = fmod(x, 2.);
    float y2 = fmod(y, 2.);

    float2 mult;
    mult.x = (x2 < 1.) ? -1. : 1.;
    mult.y = (y2 < 1.) ? -1. : 1.;

    return mult;
}

float2 index_UV(uint i, float2 tc)
{
    const uint x = i / 6;
    const uint y = i % 6;

    const float theta = radians(angle) * sin(anim_rate * 0.0005 * angle_speed);

    float2 off = float2(0, 0);
    float rta = random_time_at(i);

    if ((x >= 0) && (x < MAX_PTS) && (y >= 0) && (y < MAX_PTS))
        sincos(anim_rate / 1000.0 * p_drunk_speed.x + rta, off.y, off.x);

    off *= (p_drunk_strength / 100.0) * tc.xy * 0.5 * mult_at(x, y);
    off = mul(swirlTransform(theta), off);

    return float2((x + off.x) / MAX_LINE, (y + off.y) / MAX_LINE);
}

// Pixel Shader
float4 PS_Harness_Drunk(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
    const float4 base = tex2D(samplerColor, texcoord);
    const float depth = ReShade::GetLinearizedDepth(texcoord).r;
    float2 fade = frac(texcoord.xy * MAX_LINE);
    fade = (sin((fade - 0.5) * 3.14159265) + 1.0) * 0.5;

    int2 low = int2(floor(texcoord.xy * MAX_LINE));
    int2 hig = int2(ceil(texcoord.xy * MAX_LINE));

    low.x *= MAX_PTS + 1;
    hig.x *= MAX_PTS + 1;

    float2 uv_tl = index_UV(low.x + low.y, texcoord);
    float2 uv_tr = index_UV(hig.x + low.y, texcoord);
    float2 uv_bl = index_UV(low.x + hig.y, texcoord);
    float2 uv_br = index_UV(hig.x + hig.y, texcoord);

    float2 uv_t = lerp(uv_tl, uv_tr, fade.x);
    float2 uv_b = lerp(uv_bl, uv_br, fade.x);

    float2 uv = lerp(uv_t, uv_b, fade.y);

    float4 result = tex2D(samplerColor, uv);
    const float out_depth = ReShade::GetLinearizedDepth(uv).r;
    const bool in_depth_bounds = out_depth >= depth_bounds.x && out_depth <= depth_bounds.y;

    if (in_depth_bounds)
        result.rgb = ComHeaders::Blending::Blend(render_type, base.rgb, result.rgb, blending_amount);

    if (depth < min_depth)
        result = base;

    return result;
}

technique __harness_WarpFX_Drunk
{
    pass
    {
        VertexShader = PostProcessVS;
        PixelShader = PS_Harness_Drunk;
    }
}
