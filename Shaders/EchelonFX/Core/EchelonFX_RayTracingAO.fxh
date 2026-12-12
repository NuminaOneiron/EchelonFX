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

EchelonFX | Ray-Tracing AO

Ambient Occlusion-only ray-tracing helpers: the mip-selected Hi-Z pyramid
sampler and the short screen-space shadow march. These are imported only by
Ambient Occlusion, not the shared base header.

===============================================================================*/



#pragma once
#include "EchelonFX_RayTracing.fxh"

// Shared Hi-Z pyramid fetch: the mip-selected min-depth at uv. The ternary
// chain keeps the selection compile-time-shapeable without dynamic sampler
// indexing (SM3-safe); callers clamp the mip to [0, 5].
float EFX_RT_HiZSample(float2 uv, int mip)
{
    return (mip >= 5) ? tex2Dlod(EFX_RT_HiZMip5Point, float4(uv, 0.0, 0.0)).r
        : (mip >= 4) ? tex2Dlod(EFX_RT_HiZMip4Point, float4(uv, 0.0, 0.0)).r
        : (mip >= 3) ? tex2Dlod(EFX_RT_HiZMip3Point, float4(uv, 0.0, 0.0)).r
        : (mip >= 2) ? tex2Dlod(EFX_RT_HiZMip2Point, float4(uv, 0.0, 0.0)).r
        : (mip >= 1) ? tex2Dlod(EFX_RT_HiZMip1Point, float4(uv, 0.0, 0.0)).r
        : tex2Dlod(EFX_RT_HiZMip0Point, float4(uv, 0.0, 0.0)).r;
}

// --- Screen-space shadow march ---------------------------------------------------
//
// The shared short-ray shadow march (the SIGMA/RTGI screen-space-shadow
// lineage, written for this suite): the receiver marches toward the light in
// VIEW space through the header's shared reconstruction, so the per-step
// test compares the sampled scene depth against the ray's own depth at that
// step (the accurate form - a blocker is anything between the ray point and
// the camera) instead of a screen-space depth shell. Both resolved outputs
// ride one march:
//   - binaryOcclusion: the blocked-step fraction in [0,1] - the deterministic
//     hard-shadow term (jitterPhase 0 and penumbraSpan 1 give the stable
//     baseline; the blocked fraction over a jittered kernel smooths the
//     banding a single-threshold test would show);
//   - softTransmittance: the product of the per-step partial transmittance -
//     each blocked step multiplies the remaining light by (1 - penetration x
//     influence), where influence fades along the march by penumbraSpan (the
//     documented penumbra-widening form: blockers farther from the receiver
//     shade less, penumbraSpan 0 keeps full influence for the whole march,
//     penumbraSpan 1 fades influence linearly to the ray's end).
// lightDirection is a VIEW-space direction toward the light (the header's
// space: +x right, +y up, +z away from the camera); rayLength is in the same
// normalized-depth view-z units the other marches use; jitterPhase in [0,1)
// offsets the stride sampling (pass the wrapped EFX_RT_FrameIndex phase for
// temporal jitter, 0 for the stable form). The march exits the frame bounds
// with its accumulated evidence (out-of-bounds geometry is unknowable, so
// the accumulated transmittance stands - the same policy EFX_RT_MarchView
// applies to its bounds break).
// contract-required: Tier 1 pinned Core API - the Tier 2 shadowing effects
// consume this; removal would silently break the planned opt-in wiring.
void EFX_RT_ScreenShadowMarch(float2 uv, float receiverDepth, float3 lightDirection,
                              float rayLength, int steps, float thicknessZ,
                              float tanV, float tanH, float jitterPhase,
                              float penumbraSpan,
                              out float binaryOcclusion, out float softTransmittance)
{
    binaryOcclusion = 0.0;
    softTransmittance = 1.0;
    if (steps <= 0 || rayLength <= 0.0)
        return;
    float dirLen2 = dot(lightDirection, lightDirection);
    if (dirLen2 <= EFX_EPSILON)
        return;
    float3 direction = lightDirection * rsqrt(dirLen2);
    float3 origin = EFX_RT_ViewPos(uv, receiverDepth, tanV, tanH);
    float2 px = ReShade::PixelSize;
    float stepCount = max((float)steps, 1.0);
    int blockedCount = 0;
    [loop] for (int i = 1; i <= steps; ++i)
    {
        float t = ((float)i - jitterPhase) / stepCount;
        t = min(max(t, 1.0 / stepCount), 1.0);
        float3 rayPos = origin + direction * (rayLength * t);
        if (rayPos.z <= 1.0e-4)
            break; // the ray left the camera plane
        float2 marchUV = EFX_RT_ViewToUV(rayPos, tanV, tanH);
        if (marchUV.x <= px.x * 0.5 || marchUV.y <= px.y * 0.5 || marchUV.x >= 1.0 - px.x * 0.5 || marchUV.y >= 1.0 - px.y * 0.5)
            break; // out-of-frame: the accumulated evidence stands
        float sceneZ = EFX_SampleDepth(marchUV);
        float penetration = EFX_RT_ShellBlocker(rayPos.z, sceneZ, thicknessZ);
        if (penetration > 0.0)
        {
            blockedCount++;
            float influence = (penumbraSpan > 0.0)
                ? saturate(1.0 - t / max(penumbraSpan, EFX_EPSILON))
                : 1.0;
            softTransmittance *= 1.0 - saturate(penetration * influence);
        }
    }
    binaryOcclusion = (float)blockedCount / stepCount;
}
