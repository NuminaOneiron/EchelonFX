/*===============================================================================

 _____     _          _             _______  __
| ____|___| |__   ___| | ___  _ __ |  ___\ \/ /
|  _| / __| '_ \ / _ \ |/ _ \| '_ \| |_   \  /
| |__| (__| | | |  __/ | (_) | | | |  _|  /  \
|_____\___|_| |_|\___|_|\___/|_| |_|_|   /_/\_\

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

EchelonFX | Detail Analysis

The shared tone gate and quality-scaled ring neighborhood used by Local
Contrast and Sharpening.

===============================================================================*/
#pragma once
#include "EchelonFX_Common.fxh"

// Shared highlight/shadow tone gate (the photo-editor BlendIf dark/light
// keying model): fades an effect's contribution out over a soft knee toward
// clipped highlights and crushed shadows. Both extremes disable their gate
// EXACTLY (highlightThreshold 1.0 lifts the highlight gate, shadowThreshold
// 0.0 lifts the shadow gate) instead of leaving a sub-quantization ramp that
// would suppress the effect at pure black - the exact-disable contract the
// Local Contrast effect relies on. The knee width is up to 0.2,
// clamped to the remaining bright/dark range so the smoothstep edges can
// never reverse or collide (degenerate thresholds are normalized the same
// way the shared depth band mask normalizes its bounds). Consumers bind
// their own threshold uniforms through this shared core (Local Contrast's
// threshold pair; Sharpening's opt-in pair, disabled by default).
float EFX_ToneGate(float luma, float highlightThreshold, float shadowThreshold)
{
    float hiGate = (highlightThreshold >= 1.0)
        ? 1.0
        : 1.0 - smoothstep(highlightThreshold, min(highlightThreshold + 0.2, 1.0), luma);
    float loGate = (shadowThreshold <= 0.0)
        ? 1.0
        : smoothstep(max(shadowThreshold - 0.2, 0.0), max(shadowThreshold, 0.001), luma);
    return min(hiGate, loGate);
}

// ---------------------------------------------------------------------------
// Quality-scaled, Detail-biased ring analysis neighborhood shared by the
// detail effects (EchelonFX_LocalContrast.fx, EchelonFX_Sharpening.fx).
// Ring 1 axial taps are always fetched; the diagonal ring joins at Balanced
// (quality >= 1), a second dilated ring at Quality (>= 2) and a third at
// Ultra (>= 3). The Detail control shifts analysis weight between the
// tightest ring and the dilated rings; at Performance only the axial ring
// exists and the control is neutral. Sums accumulate ONLY the fetched taps so
// every quality level is correctly normalized. All fetched colors are
// returned so callers reuse them without re-sampling the same taps (the luma
// outputs are derived from them in-register). diagNE..diagSW are zero when
// the diagonal ring was skipped (quality 0); so are their diagLuma entries.
// In addition to the weight-mixed total `average`, the per-band means are
// returned so multi-band implementations can split frequencies without
// re-fetching: ring1Average is the normalized axial(+diagonal) mean and
// dilatedAverage the normalized ring-2/3 mean (equal to ring1Average below
// Quality, where no dilated ring exists).
// ---------------------------------------------------------------------------
void EFX_RingNeighborhood(float2 uv, float2 px, int quality, float detail,
                          out float3 average, out float3 axialSum,
                          out float4 axialLuma, out float4 diagLuma,
                          out float3 axialN, out float3 axialS, out float3 axialE, out float3 axialW,
                          out float3 diagNE, out float3 diagNW, out float3 diagSE, out float3 diagSW,
                          out float lumaMin, out float lumaMax,
                          out float3 ring1Average, out float3 dilatedAverage)
{
    // The Detail bias is saturated to the documented [0,1] slider domain so a
    // hand-edited out-of-range preset (ReShade clamps UI selections, not
    // preset files) can neither invert the dilated-ring weights to negative
    // values nor drive the diagonal weight to zero; every in-contract value
    // resolves identically.
    detail = saturate(detail);
    float wAxial = lerp(0.0625, 0.1875, detail);       // per axial tap
    float wDiag = (1.0 - 4.0 * wAxial) * 0.25;         // per diagonal tap
    float wRing2 = lerp(0.09, 0.0, detail);            // per second-ring tap
    float wRing3 = lerp(0.06, 0.0, detail);            // per third-ring tap

    axialN = EFX_SampleColor(uv + float2(0.0, -px.y)).rgb;
    axialS = EFX_SampleColor(uv + float2(0.0,  px.y)).rgb;
    axialE = EFX_SampleColor(uv + float2( px.x, 0.0)).rgb;
    axialW = EFX_SampleColor(uv + float2(-px.x, 0.0)).rgb;
    axialSum = axialN + axialS + axialE + axialW;
    axialLuma = float4(EFX_Luma(axialN), EFX_Luma(axialS), EFX_Luma(axialE), EFX_Luma(axialW));

    float3 sum = axialSum * wAxial;
    float weightSum = 4.0 * wAxial;
    float3 ring1Sum = axialSum * wAxial;   // per-band means (see header note)
    float ring1Weight = 4.0 * wAxial;
    lumaMin = min(min(axialLuma.x, axialLuma.y), min(axialLuma.z, axialLuma.w));
    lumaMax = max(max(axialLuma.x, axialLuma.y), max(axialLuma.z, axialLuma.w));
    diagLuma = 0.0.xxxx;
    diagNE = 0.0.xxx;
    diagNW = 0.0.xxx;
    diagSE = 0.0.xxx;
    diagSW = 0.0.xxx;

    if (quality != 0)
    {
        diagNE = EFX_SampleColor(uv + px * float2( 1, -1)).rgb;
        diagNW = EFX_SampleColor(uv + px * float2(-1, -1)).rgb;
        diagSE = EFX_SampleColor(uv + px * float2( 1,  1)).rgb;
        diagSW = EFX_SampleColor(uv + px * float2(-1,  1)).rgb;
        sum += (diagNE + diagNW + diagSE + diagSW) * wDiag;
        weightSum += 4.0 * wDiag;
        ring1Sum += (diagNE + diagNW + diagSE + diagSW) * wDiag;
        ring1Weight += 4.0 * wDiag;
        diagLuma = float4(EFX_Luma(diagNE), EFX_Luma(diagNW), EFX_Luma(diagSE), EFX_Luma(diagSW));
        lumaMin = min(lumaMin, min(min(diagLuma.x, diagLuma.y), min(diagLuma.z, diagLuma.w)));
        lumaMax = max(lumaMax, max(max(diagLuma.x, diagLuma.y), max(diagLuma.z, diagLuma.w)));
    }
    float3 dilatedSum = 0.0.xxx;
    float dilatedWeight = 0.0;
    // Zero-weight fetch skip: at Detail 1.0 both dilated weights are exactly
    // +0.0 (lerp endpoints subtract exactly in IEEE-754), so the fetched taps
    // contributed exactly zero to every accumulator and their fetch is dead.
    // The guards are uniform-coherent and bit-identical for every finite
    // back-buffer texel (in-contract Detail < 1.0 keeps both weights positive
    // and the rings always join).
    if (quality >= 2 && wRing2 > 0.0)
    {
        float3 r2 = EFX_SampleColor(uv + float2(0.0, -2.0 * px.y)).rgb
                  + EFX_SampleColor(uv + float2(0.0,  2.0 * px.y)).rgb
                  + EFX_SampleColor(uv + float2( 2.0 * px.x, 0.0)).rgb
                  + EFX_SampleColor(uv + float2(-2.0 * px.x, 0.0)).rgb
                  + EFX_SampleColor(uv + px * float2( 2, -2)).rgb
                  + EFX_SampleColor(uv + px * float2(-2, -2)).rgb
                  + EFX_SampleColor(uv + px * float2( 2,  2)).rgb
                  + EFX_SampleColor(uv + px * float2(-2,  2)).rgb;
        sum += r2 * wRing2;
        weightSum += 8.0 * wRing2;
        dilatedSum += r2 * wRing2;
        dilatedWeight += 8.0 * wRing2;
    }
    if (quality >= 3 && wRing3 > 0.0)
    {
        float3 r3 = EFX_SampleColor(uv + float2(0.0, -3.0 * px.y)).rgb
                  + EFX_SampleColor(uv + float2(0.0,  3.0 * px.y)).rgb
                  + EFX_SampleColor(uv + float2( 3.0 * px.x, 0.0)).rgb
                  + EFX_SampleColor(uv + float2(-3.0 * px.x, 0.0)).rgb
                  + EFX_SampleColor(uv + px * float2( 3, -3)).rgb
                  + EFX_SampleColor(uv + px * float2(-3, -3)).rgb
                  + EFX_SampleColor(uv + px * float2( 3,  3)).rgb
                  + EFX_SampleColor(uv + px * float2(-3,  3)).rgb;
        sum += r3 * wRing3;
        weightSum += 8.0 * wRing3;
        dilatedSum += r3 * wRing3;
        dilatedWeight += 8.0 * wRing3;
    }
    average = sum / max(weightSum, EFX_EPSILON);
    ring1Average = ring1Sum / max(ring1Weight, EFX_EPSILON);
    // Below Quality no dilated ring exists; report the ring-1 mean so callers
    // can treat the coarse band as empty (dilated == fine) without branching.
    dilatedAverage = (dilatedWeight > EFX_EPSILON) ? dilatedSum / dilatedWeight : ring1Average;
}
