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

EchelonFX | Ray-Tracing Scalar Spatial Filter

Depth-aware spatial filter for single-channel occlusion payloads. Used by
Ambient Occlusion.

===============================================================================*/



#pragma once
#include "EchelonFX_Common.fxh"
float EFX_RT_SpatialFilterScalar(float2 uv, float estimate, sampler2D estimatePoint,
                                 float centerDepth, float strength, float depthThreshold)
{
    float result = estimate;
    if (!(strength <= 0.0))
    {
        const float2 px = ReShade::PixelSize;
        float accum = estimate;
        float weightSum = 1.0;
        [unroll]
        for (int y = -1; y <= 1; ++y)
        {
            [unroll]
            for (int x = -1; x <= 1; ++x)
            {
                // Positive center-tap guard preserves the safe fixed unroll shape.
                if (!(x == 0 && y == 0))
                {
                    const float2 sampleUV = EFX_ClampUV(uv + float2(x, y) * px);
                    const float sampleDepth = EFX_SampleDepth(sampleUV);
                    const float depthWeight = exp2(-abs(sampleDepth - centerDepth) / max(depthThreshold, 1e-4));
                    const float4 sampleTex = tex2Dlod(estimatePoint, float4(sampleUV, 0.0, 0.0));
                    const float sampleEst = sampleTex.r;
                    float valueWeight = 1.0 / (1.0 + abs(sampleEst - estimate));
                    valueWeight *= saturate(sampleTex.g);
                    accum += sampleEst * depthWeight * valueWeight;
                    weightSum += depthWeight * valueWeight;
                }
            }
        }
        const float filtered = accum / max(weightSum, EFX_EPSILON);
        result = lerp(estimate, filtered, saturate(strength));
    }
    return result;
}
