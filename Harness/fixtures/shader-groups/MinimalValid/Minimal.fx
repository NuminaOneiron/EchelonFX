/*
 * MinimalValid -- a deliberately small but complete, well-formed shader group
 * used by the harness self-tests. It exercises: uniforms with UI annotations,
 * a source-image texture, an include file, samplers, vertex+pixel entry
 * points, a two-pass technique with a render target, and correct depth-aware
 * code. It must pass every gate.
 */

#include "shared/Helper.fxh"

uniform float Intensity <
        ui_type = "slider";
        ui_min = 0.0;
        ui_max = 1.0;
        ui_step = 0.01;
> = 0.5;

uniform int Selection < ui_type = "combo"; ui_items = "A\0B\0C\0"; > = 1;

uniform float TimerValue < source = "timer"; >;

texture2D texLUT < source = "lut.png"; > { Format = RGBA8; };

texture2D texBuffer : COLOR;
texture2D texBufferHalf { Width = BUFFER_WIDTH / 2; Height = BUFFER_HEIGHT / 2; Format = RGBA16F; };

sampler2D samLUT { Texture = texLUT; };
sampler2D samBuffer { Texture = texBuffer; };

float4 Pass0(float4 vpos : SV_Position, float2 texcoord : TEXCOORD0) : SV_Target
{
        float4 base = tex2D(samBuffer, texcoord);

        // Safe division (guarded) and well-defined math only.
        float safe = saturate(1.0 / max(Intensity, 0.001));
        float4 lut = tex2D(samLUT, texcoord);

        float4 color = saturate(lerp(base, lut, safe * Intensity * 0.25));

        if (Selection == 2)
        {
                color.rgb = AdjustContrast(color.rgb, TimerValue);
        }

        return color;
}

float4 Pass1(float4 vpos : SV_Position, float2 texcoord : TEXCOORD0) : SV_Target
{
        // Deliberately sample the SAME expression twice: PERF-REDUNDANT-SAMPLE
        // is expected here (self-test asserts the rule fires on this file).
        float a = tex2D(samLUT, texcoord).r;
        float b = tex2D(samLUT, texcoord).g;
        return float4(a, b, ReShadeHelper(vpos.xy), 1.0);
}

technique MinimalValid
<
        ui_label = "Minimal Valid (Harness Fixture)";
>
{
        pass p0
        {
                VertexShader = PostProcessVS;
                PixelShader = Pass0;
                RenderTarget = texBufferHalf;
        }
        pass p1
        {
                VertexShader = PostProcessVS;
                PixelShader = Pass1;
        }
}
