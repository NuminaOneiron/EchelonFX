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

Opt-in display-domain to linear-light conversion for the measured color/lens
consumer subset. HDR encoding detection remains part of Common/Platform.

===============================================================================*/

#pragma once
#include "EchelonFX_Common.fxh"

// HDR color-space pipeline helpers: converts between the working display
// domain and linear-light for processing residuals in physically-correct
// linear space. On the sRGB/unknown back buffer (the common case) the
// gamma-2.2 round-trip applies. On the extended-range encodings the pair is
// the identity: scRGB carries scene-linear values that pow(2.2) would re-
// distort (pow(0.5, 2.2) = 0.217, not 0.5), and the HDR10 PQ/HLG encodings
// are absolute display-referred curves the pipeline consumes as-is. Both
// functions branch on the same compile-time EFX_BUFFER_IS_HDR fact, so the
// round-trip stays bit-self-consistent on every permutation and the
// linear-light consumers see undistorted values on HDR outputs. Opt-in (the
// caller gates on a slider; at 0 these are unused).
float3 EFX_ToLinearHDR(float3 c)
{
#if EFX_BUFFER_IS_HDR
    // scRGB is already linear; PQ/HLG are consumed in their native
    // display-referred encoding (a gamma re-application would distort).
    return c;
#else
    // sRGB to linear: the display-referred [0,1] gamma-encoded signal to
    // linear-light.
    return pow(max(c, 0.0), 2.2);
#endif
}
float3 EFX_FromLinearHDR(float3 c)
{
#if EFX_BUFFER_IS_HDR
    return c; // inverse of the identity above - the round-trip stays exact
#else
    // Linear to sRGB: the inverse gamma, for display output.
    return pow(max(c, 0.0), 1.0 / 2.2);
#endif
}
