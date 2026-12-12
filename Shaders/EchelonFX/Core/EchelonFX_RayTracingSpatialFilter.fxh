/*===============================================================================

 _____     _          _             _______  __
| ____|___| |__   ___| | ___  _ __ |  ___\ \/ /
|  _| / __| '_ \ / _ \ |/ _ \ | '_ \| |_   \  /
| |__| (__| | | |  __/ | (_) | | | |  _|  /  \
|_____\___|_| |_\___/|_|\___/|_| |_|_|   /_/\_\

MIT License

Copyright (c) 2026 Numina Oneiron

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.

===============================================================================

EchelonFX | Ray-Tracing RGB Spatial Filter

Depth-aware spatial filter for RGB radiance payloads. Used by Reflections and
Global Illumination.

===============================================================================*/



#pragma once
#include "EchelonFX_Common.fxh"

float3 EFX_RT_SpatialFilter(float2 uv, float3 estimate, sampler2D estimatePoint, float centerDepth, float strength, float depthThreshold)
{
    if (strength <= 0.0)
        return estimate;
    float2 px = ReShade::PixelSize;
    float3 accum = estimate;
    float weightSum = 1.0;
    [unroll]
    for (int y = -1; y <= 1; ++y)
    {
        [unroll]
        for (int x = -1; x <= 1; ++x)
        {
            // Skip the center tap via a positive if-guard (not continue):
            // fxc's unroll-termination proof rejects [unroll] loops containing
            // break/continue with X3511 at runtime even though it compiles
            // offline; the if-guard is the documented-safe form.
            if (!(x == 0 && y == 0))
            {
                float2 sampleUV = EFX_ClampUV(uv + float2(x, y) * px);
                float sampleDepth = EFX_SampleDepth(sampleUV);
                float depthWeight = exp2(-abs(sampleDepth - centerDepth) / max(depthThreshold, 1e-4));
                float4 sampleTap = tex2Dlod(estimatePoint, float4(sampleUV, 0.0, 0.0));
                float3 sampleEst = sampleTap.rgb;
                // Coverage gate: the payload layouts store the resolved region
                // factor in alpha (a neighbor outside the depth range carries
                // rgb = 0 by contract), so the tap's alpha scales its weight -
                // a miss contributes nothing to either sum instead of averaging
                // its zero payload into the estimate at every depth-range
                // boundary (the exact failure the scalar form's green-slot gate
                // documents; the sole RGB-form consumer's payload alpha carries
                // the same region factor).
                float tapCoverage = saturate(sampleTap.a);
                float3 colorDelta = abs(sampleEst - estimate);
                float colorWeight = tapCoverage / (1.0 + max(max(colorDelta.x, colorDelta.y), colorDelta.z));
                accum += sampleEst * depthWeight * colorWeight;
                weightSum += depthWeight * colorWeight;
            }
        }
    }
    float3 filtered = accum / max(weightSum, EFX_EPSILON);
    return lerp(estimate, filtered, saturate(strength));
}
