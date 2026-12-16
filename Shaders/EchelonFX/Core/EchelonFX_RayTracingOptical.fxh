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

EchelonFX | Ray-Tracing Optical

Optional radial light-shaft occlusion gather used by Adaptive Lens. The
shared IGN and depth-shell predicate are imported from focused Noise and
Ray-Tracing Depth contracts.

===============================================================================*/



#pragma once
#include "EchelonFX_Common.fxh"
#include "EchelonFX_Noise.fxh"
#include "EchelonFX_RayTracingDepth.fxh"

// --- Radial light-shaft occlusion gather ---------------------------------------------
//
// The screen-space radial occlusion gather (the standard screen-space
// god-ray core the Tier 2/3 light-shaft work consumes): a screen-space march
// from the pixel toward a normalized screen-space light position,
// accumulating the depth-screened blocker evidence with a distance falloff
// (densityFalloff in exponential units - 0 gives uniform weight, larger
// values front-load the accumulation toward the receiver where parallax is
// least wrong). The radial form has no per-step ray depth (no view-space
// direction is involved), so blockers resolve through the shared depth-shell
// contract around the receiver's depth (EFX_RT_ShellBlocker) - the honest
// screen-space approximation, and the reason the foundation composes with
// the shell test instead of the view-space shadow march above. jitterPhase
// in [0,1) offsets the stride sampling (pass the wrapped frame phase for
// temporal jitter, 0 for the stable form); samples clamp to the frame so a
// light position outside the frame degrades to edge sampling instead of
// wrapping. Returns the weighted blocked fraction in [0,1].
// contract-required: Tier 1 pinned Core API - the Tier 2/3 light-shaft work
// consumes this; removal would silently break the planned opt-in wiring.
float EFX_RT_LightShaftOcclusion(float2 uv, float receiverDepth, float2 lightUV,
                                 int steps, float thickness, float densityFalloff,
                                 float jitterPhase)
{
    if (steps <= 0)
        return 0.0;
    float stepCount = (float)steps;
    float weightSum = 0.0;
    float blockedSum = 0.0;
    [loop] for (int i = 1; i <= steps; ++i)
    {
        float t = ((float)i - jitterPhase) / stepCount;
        t = min(max(t, 1.0 / stepCount), 1.0);
        float2 sampleUV = EFX_ClampUV(lerp(uv, lightUV, t));
        float sceneZ = EFX_SampleDepth(sampleUV);
        float blocker = EFX_RT_ShellBlocker(receiverDepth, sceneZ, thickness);
        float weight = exp2(-max(densityFalloff, 0.0) * t);
        weightSum += weight;
        blockedSum += weight * blocker;
    }
    return saturate(blockedSum / max(weightSum, EFX_EPSILON));
}
