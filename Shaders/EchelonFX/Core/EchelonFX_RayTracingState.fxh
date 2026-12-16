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

EchelonFX | Ray Tracing State

The framework/local enable and parameter resolver for five RT consumers.
Framework control textures and general resolvers remain in Kernel.

===============================================================================*/



#pragma once
#include "ReShade.fxh"

// Shared Ray Tracing global state. Every ray-tracing / ray-marching
// implementation resolves its effective RT enable and shared parameters
// (Ray Length, Camera FOV and Jitter Pattern with derived temporal enable)
// through this one call. Jitter Pattern is read from texel 8.x only; texel 8.y
// independently publishes Framework Resolution for opted-in effects. The
// per-effect "Override Ray Tracing" toggle implicitly enables RT for that
// effect regardless of the Framework master switch. When the override is off,
// the Framework's global RT toggle (texel 7.x) and parameters (texel 7 plus
// texel 8.x) apply; otherwise the effect's local RT parameters apply.
// ---------------------------------------------------------------------------
struct EFX_RTGlobalState
{
    bool  enabled;        // resolved: overrideRT || (frameworkActive && globalRTEnable)
    float rayLength;      // shared ray march reach multiplier
    float cameraFov;      // shared camera vertical FOV (degrees, aspect-corrected)
    bool  temporalJitter; // derived: selected Jitter Pattern is not Off
    int   jitterPattern;  // internal phase source: 0 = IGN, 1 = Blue Noise
};

// Local RT parameters are routed when Override Ray Tracing is enabled;
// otherwise active Framework values are inherited. The public Jitter Pattern
// enum is shared by both paths: 0 = Off (stable phase), 1 = Interleaved
// Gradient (IGN phase plus temporal rotation), 2 = Blue Noise (blue-noise
// phase plus temporal rotation). The selected pattern defines both the base
// noise source and its temporal phase behavior.
EFX_RTGlobalState EFX_Kernel_RTState(
    bool overrideRT, bool frameworkActive, float4 texel7, float4 texel8,
    float localRayLength, float localCameraFov, int localJitterSelection)
{
    EFX_RTGlobalState s;
    const int selectedLocal = clamp(localJitterSelection, 0, 2);
    const int selectedGlobal = clamp((int)texel8.x, 0, 2);
    const int selected = (frameworkActive && !overrideRT)
        ? selectedGlobal : selectedLocal;

    s.enabled = overrideRT || (frameworkActive && texel7.x > 0.5);
    s.rayLength = (frameworkActive && !overrideRT) ? texel7.y : localRayLength;
    s.cameraFov = (frameworkActive && !overrideRT) ? texel7.z : localCameraFov;
    s.temporalJitter = selected > 0;
    s.jitterPattern = (selected == 2) ? 1 : 0;
    return s;
}
