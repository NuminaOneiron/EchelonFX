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

EchelonFX | Neighborhood

Neighborhood moments, history clamp bounds and guided-filter coefficient
helpers.

===============================================================================*/
#pragma once
#include "EchelonFX_Common.fxh"

// --- Neighborhood moments + guided-filter core ---------------------------------
//
// The shared statistics machinery: the 3x3 RGB moments (first/second moment
// with the extremes) the variance-moments history clamp and the denoiser
// family consume, and the guided-filter local linear model (the edge-aware
// ridge regression of the guided-image-filtering lineage) the Tier 2
// edge-preserving smoothing stages consume.

// First/second moments and extrema of a 3x3 RGB neighborhood. Fetch the
// center once, then accumulate the eight surrounding samples relative to it;
// this avoids HDR cancellation in E[x*x] - E[x]^2 without adding texture reads.
// Variance is the population central second moment over all nine samples;
// lo/hi are the neighborhood extrema used by the padded-range clamp.
// contract-required: Tier 1 pinned Core API - the Tier 2 denoiser and clamp
// stages consume this; removal would silently break the planned opt-in wiring.
void EFX_NeighborhoodMoments(sampler2D source, float2 uv,
                             out float3 mean, out float3 variance,
                             out float3 lo, out float3 hi)
{
    float2 px = ReShade::PixelSize;
    const float3 reference = tex2Dlod(source, float4(EFX_ClampUV(uv), 0.0, 0.0)).rgb;
    float3 deltaSum = 0.0.xxx;
    float3 deltaSquaredSum = 0.0.xxx;
    lo = reference;
    hi = reference;
    [loop]
    for (int y = -1; y <= 1; ++y)
    {
        [loop]
        for (int x = -1; x <= 1; ++x)
        {
            if (x != 0 || y != 0)
            {
                float2 sampleUV = EFX_ClampUV(uv + float2(x, y) * px);
                float3 sampleColor = tex2Dlod(source, float4(sampleUV, 0.0, 0.0)).rgb;
                float3 delta = sampleColor - reference;
                deltaSum += delta;
                deltaSquaredSum += delta * delta;
                lo = min(lo, sampleColor);
                hi = max(hi, sampleColor);
            }
        }
    }
    const float3 meanDelta = deltaSum * (1.0 / 9.0);
    mean = reference + meanDelta;
    variance = max(deltaSquaredSum * (1.0 / 9.0) - meanDelta * meanDelta, 0.0.xxx);
}

// The shared neighborhood-moments output clamp (the denoiser family's
// "Moment Output Clamp" Tier 2 guard, consolidated here so the single-pass
// SpatialDenoiser and the multi-pass AtrousDenoiser share one
// implementation): the value is clamped into the source's own pixel-spaced
// 3x3 box (the EFX_NeighborhoodMoments per-channel extremes, widened by the
// dial-scaled 25%-per-unit pad), so a filtered result cannot push a pixel
// past the signal its neighborhood actually carries. clampStrength 0 keeps
// the input untouched; callers gate the call on their own strength/neutral
// folds (the clamp reads nine backbuffer texels, so a disabled dial must
// never reach this helper).
float3 EFX_MomentClampBox(float2 uv, float3 value, float clampStrength)
{
    float3 momentsMean, momentsVar, momentsLo, momentsHi;
    EFX_NeighborhoodMoments(ReShade::BackBuffer, uv, momentsMean, momentsVar, momentsLo, momentsHi);
    float3 momentsRange = max(momentsHi - momentsLo, 0.0.xxx);
    float3 momentsPad = momentsRange * (clampStrength * 0.25);
    return clamp(value, momentsLo - momentsPad, momentsHi + momentsPad);
}

// The guided-filter local linear model's closed-form ridge-regression
// coefficients over one guidance/target channel pair: I ~ a * I_guide + b
// fitted by the guidance variance and the guidance/target covariance, with
// epsilon as the ridge floor (larger epsilon smooths harder, smaller
// preserves more target detail).
// contract-required: Tier 1 pinned Core API - the Tier 2 edge-preserving
// smoothing stages consume this; removal would silently break the planned
// opt-in wiring.
void EFX_GuidedCoefficients(float meanGuide, float meanTarget, float covarianceGT,
                            float varianceGuide, float epsilon, out float a, out float b)
{
    float denom = max(varianceGuide, 0.0) + max(epsilon, EFX_EPSILON);
    a = covarianceGT / denom;
    b = meanTarget - a * meanGuide;
}
