/*===============================================================================

 _____     _          _             _______  __
| ____|___| |__   ___| | ___  _ __ |  ___\ \/ /
|  _| / __| '_ \ / _ \ |/ _ \| '_ \| |_   \  /
| |__| (__| | | |  __/ | (_) | | | | _|  /  \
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

EchelonFX | Ray-Tracing AO and GI Estimators

Optional view-space traversal, cosine sampling, bent-normal ranking, and
environment classification used by Ambient Occlusion and Global Illumination.

===============================================================================*/



#pragma once
#include "EchelonFX_FilmGrain.fxh"
#include "EchelonFX_RayTracing.fxh"

static const float EFX_RT_BN_PLASTIC = 0.7548776662; // the R2 plastic constant EFX_RT_SampleXi uses

struct EFX_RT_MarchResult
{
    bool   hit;          // a validated hit was recorded (band hit or refined crossing)
    bool   sky;          // the hit landed on the far plane / sky (explicit ray escape);
                       // when true, uv/t report the sky sample itself
    float2 uv;           // hit coordinates (undefined when hit is false)
    float  t;            // view-z fraction of the hit along the ray,
                         // (z_hit - origin.z) / (z_end - origin.z) in [0, 1] -
                         // the same parameterization every branch of the march
                         // reports.
};

float3 EFX_RT_CosineDirection(float2 xi, float3 normal, float3 tangent, float3 bitangent)
{
    float r = sqrt(saturate(xi.x));
    float phi = 6.28318530718 * xi.y;
    return normalize(normal + tangent * (r * cos(phi)) + bitangent * (r * sin(phi)));
}

void EFX_RT_BNRankOffset(float2 pixelPos, float framePhase, out float rank, out float offset)
{
    float2 tileUV = EFX_BlueNoiseTileUV(pixelPos);
    float2 shiftA = tileUV + (EFX_RT_GOLDEN_RATIO * framePhase) / 64.0;
    float2 shiftB = tileUV + (EFX_RT_BN_PLASTIC * framePhase) / 64.0;
    rank = tex2Dlod(EFX_BlueNoiseSampler, float4(frac(shiftA), 0.0, 0.0)).r;
    offset = tex2Dlod(EFX_BlueNoiseSampler, float4(frac(shiftB), 0.0, 0.0)).r;
}

float EFX_IndoorFactor(float centerDepth, float4 axisDepths)
{
    // Depth-magnitude classifier: indoor scenes have predominantly near depth
    // (red in the Depth Buffer view - foreground surfaces, walls, nearby
    // geometry); outdoor scenes have extended/far depth (green - distant
    // terrain, horizon, sky). The local average of the receiver + its 1px
    // cardinal neighbors estimates the local depth band. Near depth -> indoor
    // (high factor), far depth -> outdoor (low factor). This matches the Depth
    // Buffer view's near=red/far=green color coding directly, so the
    // Indoor/Outdoor debug view (green=indoor, blue=outdoor) aligns with what
    // the Depth Buffer view shows: a predominantly red screen classifies as
    // indoor, a predominantly green screen as outdoor.
    float avgLocal = (centerDepth + dot(axisDepths, float4(1.0, 1.0, 1.0, 1.0))) * 0.2;
    float depthIndoor = 1.0 - smoothstep(0.3, 0.7, avgLocal);
    // Sky suppression: a receiver flanked by sky is not enclosed, regardless
    // of the local average (a near receiver with a sky neighbor still has an
    // open direction). The soft band (0.85*SKY_Z -> SKY_Z) catches near-sky
    // background as partial sky.
    float4 skySoft = smoothstep(EFX_RT_SKY_Z * 0.85, EFX_RT_SKY_Z, axisDepths);
    float skyFraction = smoothstep(0.0, 0.5, dot(skySoft, float4(0.25, 0.25, 0.25, 0.25)));
    return saturate(depthIndoor * (1.0 - skyFraction));
}

float EFX_EnvironmentOpenness(float2 uv, float centerDepth)
{
    // Screen-level depth probe: samples FIXED screen positions (not relative
    // to the receiver) so every pixel gets the same openness factor — the
    // scene-level classification the user observes in the Depth Buffer view.
    // A predominantly near screen (red) is indoor; a predominantly far screen
    // (green) is outdoor. Five widely-spaced taps (four corners at 10% inset
    // + the screen center) estimate the scene's depth distribution. The
    // receiver's own uv/centerDepth are retained in the signature for API
    // compatibility but the probe is screen-fixed (the classification is
    // scene-level, not per-pixel), matching the "predominantly red screen =
    // indoor, predominantly green screen = outdoor" depth-awareness the
    // Depth Buffer view exposes.
    float d0 = EFX_SampleDepth(float2(0.1, 0.1));
    float d1 = EFX_SampleDepth(float2(0.9, 0.1));
    float d2 = EFX_SampleDepth(float2(0.1, 0.9));
    float d3 = EFX_SampleDepth(float2(0.9, 0.9));
    float d4 = EFX_SampleDepth(float2(0.5, 0.5));
    float avgDepth = (d0 + d1 + d2 + d3 + d4) * 0.2;
    // Sky visibility: any sky in the probe = outdoor. step() avoids branching
    // (the suite-wide dynamic-branch policy).
    float skyCount = step(EFX_RT_SKY_Z, d0) + step(EFX_RT_SKY_Z, d1)
                   + step(EFX_RT_SKY_Z, d2) + step(EFX_RT_SKY_Z, d3)
                   + step(EFX_RT_SKY_Z, d4);
    float skyFraction = skyCount * 0.2;
    // Openness: high when the screen's average depth is far (outdoor) OR sky
    // is visible in the probe. The smoothstep (0.35 -> 0.75) maps the typical
    // indoor scene (avg < 0.35, predominantly near) to closed and the typical
    // outdoor scene (avg > 0.75, predominantly far) to open, with the
    // transition through the mixed mid-range.
    float depthOpenness = smoothstep(0.35, 0.75, avgDepth);
    return saturate(max(depthOpenness, skyFraction));
}

float3 EFX_RT_NormalFromPositions(float3 posC, float3 posL, float3 posR,
                                  float3 posU, float3 posD)
{
    float3 dx = posR - posC;
    float3 dxAlt = posC - posL;
    float3 dy = posU - posC;
    float3 dyAlt = posC - posD;
    dx = (abs(dx.z) <= abs(dxAlt.z)) ? dx : dxAlt;
    dy = (abs(dy.z) <= abs(dyAlt.z)) ? dy : dyAlt;
    // DO NOT use EFX_SafeNormalize on this cross product. Its EFX_EPSILON floor
    // (v * rsqrt(max(dot(v,v), 1e-6))) is calibrated for unit-scale vectors, but
    // every caller feeds positions in the NORMALIZED-depth view space (z is the
    // linearized depth, so x/y are depth-scaled to a fraction of a unit). The
    // cross product's squared length there is ~1e-22..1e-12, the floor is always
    // active, and the helper returned a null vector (|n| ~ 1e-6) instead of a unit
    // normal for the whole depth range - which silently degenerates every normal
    // term the AO and SSGI estimators derive from it. Normalize against the
    // vector's own length, exact-zero guard only (what HLSL normalize() does).
    float3 n = cross(dy, dx);
    float n2 = dot(n, n);
    return (n2 > 0.0) ? n * rsqrt(n2) : float3(0.0, 0.0, -1.0);
}

EFX_RT_MarchResult EFX_RT_MarchView(float3 origin, float3 direction, float rayLength,
                                    int steps, float thicknessZ,
                                    float tanV, float tanH, int refineSteps,
                                    int strideMode, int guardSteps)
{
    EFX_RT_MarchResult result;
    result.hit = false;
    result.sky = false;
    result.uv = float2(0.5, 0.5);
    result.t = 0.0;
    float2 px = ReShade::PixelSize;
    float previousT = 0.0;
    float prevBehind = 0.0;
    // Behind-counter tracking (the uber-RT RT_HIT_BEHIND lineage):
    // counts consecutive steps the ray has been behind the surface.
    // When a band hit occurs after multiple behind-steps, the first
    // behind position (the actual surface crossing) is used instead
    // of the current position where the ray has tunneled further
    // behind thin geometry.
    int behindCount = 0;
    float firstBehindT = 0.0;
    float2 firstBehindUV = float2(0.5, 0.5);
    // Exponential schedule (strideMode 2): the growth factors are computed
    // iteratively (one multiply per step) instead of two pow calls per step;
    // the accumulated rounding over the bounded step count is negligible for
    // a stride distribution, and the final step still lands exactly on t = 1
    // because the divisor is the same accumulated product. Guarded behind
    // strideMode == 2 so the linear/quadratic strides (strideMode 0/1, the
    // common AO/GI case) skip the pow entirely — ~30 ALU/pixel saved per
    // 16-step march when the stride is not exponential.
    float growthSteps = 1.0;
    float growthI = 1.0;
    if (strideMode == 2)
    {
        growthSteps = pow(EFX_RT_EXP_STRIDE_GROWTH, (float)steps);
        growthI = EFX_RT_EXP_STRIDE_GROWTH;
    }
    [loop] for (int i = 1; i <= steps; ++i)
    {
        float t = (float)i / (float)steps;
        if (strideMode == 1)
            t *= t;
        else if (strideMode == 2)
            t = (growthI - 1.0) / max(growthSteps - 1.0, 1.0e-4);
        float3 rayPos = origin + direction * (rayLength * t);
        if (rayPos.z <= 1.0e-4) break; // the ray left the camera plane
        float2 marchUV = EFX_RT_ViewToUV(rayPos, tanV, tanH);
        if (marchUV.x <= px.x * 0.5 || marchUV.y <= px.y * 0.5 || marchUV.x >= 1.0 - px.x * 0.5 || marchUV.y >= 1.0 - px.y * 0.5) break;
        float sceneZ = EFX_SampleDepth(marchUV);
        float behindZ = rayPos.z - sceneZ;
        // Behind-counter: track consecutive behind-steps. The first
        // behind step records the surface crossing position.
        if (behindZ > 0.0)
        {
            if (behindCount == 0)
            {
                firstBehindT = t;
                firstBehindUV = marchUV;
            }
            behindCount++;
        }
        else
            behindCount = 0;
        // Stride-consistent, depth-adaptive hit band (the adaptive-thickness reference adaptive
        // thickness lineage): the band floors at the caller's thicknessZ and
        // widens with the local stride so a stride that travels more view-z
        // can never tunnel through its own crossing overshoot (a crossing
        // between two samples lands at most one stride behind the surface -
        // the band must cover that overshoot or the hit is missed entirely;
        // the exponential-stride reference's ACCEPT_RANGE x step and the stochastic reference's pos.z x 0.05 forms are
        // the same guarantee). The adaptive-thickness reference depth-adaptive factor (1 + rayDepth
        // x 0.2) additionally widens the band as the ray marches deeper,
        // matching the coarser depth precision of distant geometry. Applied
        // identically in every stride mode - the uniform and quadratic modes
        // need the stride floor exactly as much as the exponential mode
        // (the former mode-gated form left the default march's band flat
        // and tunnel-prone whenever the caller's threshold fell below the
        // per-step z travel).
        float localStride = rayLength * (t - previousT);
        // The x1.25 stride-widening factor is THIS march's lineage constant
        // (the uber-RT hit-band form, part of the reference contract, not a
        // shared tuning knob).
        float bandWidth = max(thicknessZ, abs(direction.z) * localStride * 1.25) * (1.0 + rayPos.z * 0.2);
        // Far plane / sky: an explicit ray escape. A sample at the far
        // plane is a valid source when the ray travels away from the
        // camera (the visible sky), regardless of the band test (the ray
        // never passes behind the far plane).
        bool skyHit = sceneZ >= EFX_RT_SKY_Z && direction.z > 0.0;
        // Geometric hit: the ray just crossed the surface and sits
        // slightly behind it, inside the stride-consistent band. The
        // first guardSteps samples are exempt (the caller's origin guard
        // covers them - see the contract comment above).
        bool bandHit = i > guardSteps && behindZ > 0.0 && behindZ < bandWidth;
        if (skyHit || bandHit)
        {
            if (bandHit && refineSteps > 0 && prevBehind <= 0.0)
            {
                // Refine the first coarse crossing interval rather than
                // merely widening thickness: [previousT, t] is a validated
                // crossing (in front -> slightly behind; the guardSteps
                // contract above guarantees previousT carries a real in-front
                // sample whenever refinement is enabled).
                float lowerT = previousT;
                float upperT = t;
                [loop] for (int refineIndex = 0; refineIndex < refineSteps; ++refineIndex)
                {
                    float midT = (lowerT + upperT) * 0.5;
                    float3 midPos = origin + direction * (rayLength * midT);
                    float midBehind = midPos.z - EFX_SampleDepth(EFX_RT_ViewToUV(midPos, tanV, tanH));
                    if (midBehind > 0.0)
                        upperT = midT;
                    else
                        lowerT = midT;
                }
                float3 refinedPos = origin + direction * (rayLength * upperT);
                result.uv = EFX_RT_ViewToUV(refinedPos, tanV, tanH);
                float refinedSceneZ = EFX_SampleDepth(result.uv);
                result.t = upperT;
                // The refined interval is a sub-stride slice of the coarse
                // crossing: the hit's acceptance was decided by the coarse
                // band, the refinement only sharpens the reported position
                // inside the already-accepted interval.
                result.sky = refinedSceneZ >= EFX_RT_SKY_Z;
            }
            else
            {
                // Sky escapes always report the sky sample itself (the
                // explicit ray escape is the hit); behind-hits (behindCount
                // > 1, the uber-RT RT_HIT_BEHIND lineage) report the first
                // behind position - the actual surface crossing - instead
                // of the current position where the ray has tunneled
                // further behind thin geometry. The behindCount
                // classification never rejects a contact; it only selects
                // which position the accepted contact reports.
                if (skyHit)
                {
                    result.t = t;
                    result.uv = marchUV;
                }
                else if (behindCount > 1)
                {
                    result.t = firstBehindT;
                    result.uv = firstBehindUV;
                }
                else
                {
                    result.t = t;
                    result.uv = marchUV;
                }
                result.sky = skyHit;
            }
            result.hit = true;
            break;
        }
        previousT = t;
        prevBehind = behindZ;
        if (strideMode == 2)
            growthI *= EFX_RT_EXP_STRIDE_GROWTH;
    }
    return result;
}
