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

EchelonFX | Ray-Tracing Depth

Shared normalized-depth shell blocker predicate used by AO, volumetric ray
marching, Virtual Lights and optional optical light-shaft occlusion.

===============================================================================*/



#pragma once
#include "EchelonFX_Common.fxh"

#ifndef EFX_RAYTRACING_DEPTH_FXH_INCLUDED
#define EFX_RAYTRACING_DEPTH_FXH_INCLUDED

// --- Depth-shell blocker contract ---------------------------------------------
//
// The common depth-shell predicate used by the AO shadow march, volumetric
// ray marches and per-light occlusion. The optional radial light-shaft gather
// reuses the same test. A blocker is geometry CLOSER to the camera than the
// tested depth (smaller ReShade-normalized linearized depth) that intrudes
// into the thickness shell in front of it; depth beyond the shell is
// background the tested ray span does not reach, not a blocker. Returns the
// penetration ratio in (0, 1]: 0 = no blocker, 1 = the blocker reaches the
// shell's inner boundary. Shallow grazers occlude weakly; deep blockers
// saturate the step's occlusion.
float EFX_RT_ShellBlocker(float testedDepth, float sampledDepth, float thickness)
{
    const float toward = testedDepth - sampledDepth;
    float blocker = 0.0;
    if (!(toward <= EFX_EPSILON || thickness <= EFX_EPSILON || toward >= thickness))
        blocker = saturate(toward / max(thickness, EFX_EPSILON));
    return blocker;
}

#endif // EFX_RAYTRACING_DEPTH_FXH_INCLUDED
