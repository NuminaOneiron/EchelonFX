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

EchelonFX | Linear HDR Helpers

Transfer helpers for optional color-processing paths. HDR encoding detection
remains part of Common/Platform.

===============================================================================*/

#pragma once
#include "EchelonFX_Common.fxh"

// Exact sRGB transfer functions shared by perceptual grading and the optional
// SDR working-domain path. The branchless selects retain finite behavior for
// negative inputs by clamping before the nonlinear power operation.
float3 EFX_SRGBToLinear(float3 encoded)
{
    float3 c = max(encoded, 0.0);
    float3 linearLow = c / 12.92;
    float3 linearHigh = pow(max((c + 0.055) / 1.055, 0.0), 2.4);
    float3 highMask = sign(max(c - 0.04045, 0.0));
    return lerp(linearLow, linearHigh, highMask);
}
float3 EFX_LinearToSRGB(float3 linearRGB)
{
    float3 c = max(linearRGB, 0.0);
    float3 displayLow = 12.92 * c;
    float3 displayHigh = 1.055 * pow(c, 1.0 / 2.4) - 0.055;
    float3 highMask = sign(max(c - 0.0031308, 0.0));
    return lerp(displayLow, displayHigh, highMask);
}

// Existing working-domain conversion. Keep this pair unchanged for callers
// that rely on the suite-wide gamma-2.2 SDR approximation.
float3 EFX_ToLinearHDR(float3 c)
{
#if EFX_BUFFER_IS_HDR
    // scRGB is linear; PQ/HLG remain encoded in this compatibility path.
    return c;
#else
    return pow(max(c, 0.0), 2.2);
#endif
}
float3 EFX_FromLinearHDR(float3 c)
{
#if EFX_BUFFER_IS_HDR
    return c;
#else
    return pow(max(c, 0.0), 1.0 / 2.2);
#endif
}

// Opt-in callers may select the exact piecewise sRGB transfer on SDR. These
// functions preserve the existing HDR identity path; PQ/HLG still require
// their display EOTF/OOTF and Rec.2020 colorimetry for physical-light work.
float3 EFX_ToLinearHDRExactSRGB(float3 c)
{
#if EFX_BUFFER_IS_HDR
    return c;
#else
    return EFX_SRGBToLinear(c);
#endif
}
float3 EFX_FromLinearHDRExactSRGB(float3 c)
{
#if EFX_BUFFER_IS_HDR
    return c;
#else
    return EFX_LinearToSRGB(c);
#endif
}
