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
    if (strength <= 0.0)
        return estimate;
    float2 px = ReShade::PixelSize;
    float accum = estimate;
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
                float4 sampleTex = tex2Dlod(estimatePoint, float4(sampleUV, 0.0, 0.0));
                float sampleEst = sampleTex.r;
                // Value-disagreement weight (the RGB form's color-disagreement
                // weight on a scalar payload): 1/(1 + |delta|) is SM3-safe and
                // gracefully reduces weight at large deltas without zeroing.
                float valueWeight = 1.0 / (1.0 + abs(sampleEst - estimate));
                // Region-slot gate: the handoff's green slot carries the resolved
                // region factor, so a neighbor outside the depth range stores a
                // zero payload by contract - without this gate its zero leaked
                // into the estimate at every depth-range boundary.
                valueWeight *= saturate(sampleTex.g);
                accum += sampleEst * depthWeight * valueWeight;
                weightSum += depthWeight * valueWeight;
            }
        }
    }
    float filtered = accum / max(weightSum, EFX_EPSILON);
    return lerp(estimate, filtered, saturate(strength));
}
