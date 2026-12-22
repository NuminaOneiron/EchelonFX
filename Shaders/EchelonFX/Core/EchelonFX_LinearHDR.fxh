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

// Transfer helpers for legacy working-domain paths. LDR back buffers use a
// gamma-2.2 approximation in both directions. HDR back buffers are preserved
// unchanged: this is linear-light for scRGB, but PQ (ST 2084) and HLG remain
// nonlinear, display-referred encodings. The identity branch is retained for
// compatibility; it does NOT linearize PQ/HLG. Physical HDR calculations on
// those encodings require the matching PQ EOTF or HLG OETF/OOTF and the
// Rec.2020 colorimetry. Both directions share the same compile-time branch
// so the legacy HDR pass-through remains an exact round trip.
float3 EFX_ToLinearHDR(float3 c)
{
#if EFX_BUFFER_IS_HDR
    // scRGB is linear. PQ/HLG remain encoded in this compatibility path;
    // they are not converted to linear light here.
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
