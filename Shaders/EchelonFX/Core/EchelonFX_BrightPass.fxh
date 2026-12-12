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

EchelonFX | Bright Pass

The shared highlight expansion and soft-knee bright-pass curve used by Bloom.

===============================================================================*/
#pragma once
#include "EchelonFX_Common.fxh"

// Shared bright-pass curve: inverse-Reinhard expansion into real highlight
// headroom (ceiling = the caller's expansion ceiling: the Bloom effect's
// Highlight Expansion Ceiling dial), then the Kino-style quadratic soft knee
// (knee width = knee x threshold). The threshold-free mapping (contribution 1
// while the threshold is 0) is owned here: it covers the documented Orton
// Glow convention bit-identically (at threshold 0 the shipped knee math
// evaluated to contribution 1 for every pixel with nonzero output). The
// highlight saturation and tint stay effect-local (each effect shapes its own
// highlight layer).
float3 EFX_BrightPass(float3 c, float threshold, float knee, float ceiling)
{
    float luma = EFX_Luma(c);
    float expand = (luma > 1.0e-4) ? min(luma / max(1.0 - min(luma, 0.995), 0.05), ceiling) / luma : 0.0;
    float3 expanded = c * expand;
    float contribution = 1.0;
    if (threshold > 0.0)
    {
        // Soft knee (quadratic below-threshold ramp over the knee width).
        // The knee width is capped at the threshold: a wider knee made the
        // quadratic non-zero at black (soft(0) = (kneeW - threshold)^2 /
        // (4 kneeW), e.g. a 0.037 bloom floor at threshold 0.3 / knee 2), a
        // hazy lift over every dark pixel. knee <= 1 is unchanged.
        float kneeW = clamp(threshold * knee, 1.0e-5, threshold);
        float br = max(expanded.r, max(expanded.g, expanded.b));
        float ramp = clamp(br - (threshold - kneeW), 0.0, kneeW * 2.0);
        float soft = 0.25 / kneeW * ramp * ramp;
        contribution = max(soft, br - threshold) / max(br, 1.0e-5);
    }
    return expanded * contribution;
}
