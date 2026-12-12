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

EchelonFX | Ray-Tracing GI

Global Illumination-only ray-tracing helpers: GGX visible-normal sampling,
local albedo confidence, derivative-based vegetation confidence, and
stratified blue-noise sample generation. These canonical routines are parsed
only by Global Illumination.

===============================================================================*/



#pragma once
#include "EchelonFX_RayTracing.fxh"

bool EFX_RT_ReflectionBusFresh(float frameCount)
{
    if (frameCount <= 0.0) return false;
    // Dual acceptance like EFX_RT_AOBusFresh: the reflection store pass
    // publishes its (payload-or-poisoned) texels every frame it runs, so
    // both tag forms prove the store ran THIS frame. The payload semantics
    // of a poisoned texel are the reader's contract (the GI cross-effect
    // bounce treats a poisoned payload as absent data).
    float tag = tex2Dlod(EFX_RT_ReflectionHistoryPoint, float4(0.5, 0.5, 0.0, 0.0)).a;
    float expect = EFX_FrameTag((int)frameCount);
    return abs(tag - expect) < 0.25 || abs(tag + (expect + 1.0)) < 0.25;
}


// GGX visible-normal (VNDF) microfacet sample - the simplified
// destination-domain construction of Heitz 2018 ("Sampling the GGX
// Distribution of Visible Normals"; the adaptive-thickness reference glossy lineage): the
// sampled half vector is guaranteed to lie on the visible hemisphere of
// the view direction, so a rough reflection lobe keeps its grazing-angle
// energy where a uniform cube jitter would wash it out. All float
// arithmetic (SM3-safe), built on the shared tangent frame; alpha is the
// GGX alpha (perceptual roughness squared). Returns the normalized
// microfacet normal in the same space as the inputs; callers reflect the
// view direction about it and keep their own camera-plane fallback.
float3 EFX_RT_VNDFNormal(float2 xi, float3 viewTowardCamera, float3 normal, float alpha)
{
    float3 tangent, bitangent;
    EFX_RT_TangentFrame(normal, tangent, bitangent);
    // The construction works in the normal-frame basis (geometric normal
    // = +z); express the view direction there.
    float3 v = float3(dot(viewTowardCamera, tangent),
                      dot(viewTowardCamera, bitangent),
                      dot(viewTowardCamera, normal));
    // Section 3.2: stretch the view into the hemi-ellipsoid configuration.
    float3 vh = normalize(float3(alpha * v.x, alpha * v.y, max(v.z, EFX_EPSILON)));
    // Section 4.1: orthonormal basis around the stretched view (the
    // arithmetic select keeps the degenerate straight-down-view case safe).
    float lensq = vh.x * vh.x + vh.y * vh.y;
    float3 t1 = (lensq > 0.0)
        ? float3(-vh.y, vh.x, 0.0) * rcp(max(sqrt(lensq), EFX_EPSILON))
        : float3(1.0, 0.0, 0.0);
    float3 t2 = cross(vh, t1);
    // Section 4.2: area-preserving disk parameterization with the
    // half-space correction (the exact 1/(1 + vh.z) form).
    float r = sqrt(saturate(xi.x));
    float phi = 6.28318530718 * xi.y;
    float t1c = r * cos(phi);
    float t2s = r * sin(phi);
    float s = 0.5 * (1.0 + vh.z);
    t2s = (1.0 - s) * sqrt(max(0.0, 1.0 - t1c * t1c)) + s * t2s;
    // Section 4.3: reproject onto the hemisphere.
    float3 nh = t1 * t1c + t2 * t2s
              + sqrt(max(0.0, 1.0 - t1c * t1c - t2s * t2s)) * vh;
    // Section 3.4: un-stretch to the ellipsoid configuration, then back to
    // world space through the same basis. The z floor uses EFX_EPSILON (not
    // 0.0): at grazing view angles with a near-zero alpha the stretched half
    // vector can land exactly in the tangent plane (nh.z == 0), and
    // normalize((alpha*nh.x, alpha*nh.y, 0)) is then undefined - the NaN
    // poisoned every downstream reflect() and silently killed the Glossy VNDF
    // lobe on grazing surfaces. EFX_EPSILON keeps the projection on the
    // visible hemisphere without changing the sampled direction at non-
    // degenerate inputs (the max(0, ...) sign-preservation is retained).
    float3 ne = normalize(float3(alpha * nh.x, alpha * nh.y, max(nh.z, EFX_EPSILON)));
    return normalize(tangent * ne.x + bitangent * ne.y + normal * ne.z);
}

// Albedo confidence (the albedo-modulated GI lineage): a
// 5-tap cross-neighborhood moment statistic that estimates how FLAT the local
// region is. Flat regions (low variance) read as high albedo confidence (the
// surface reflects most of the indirect light); textured/edge regions (high
// variance) read as low confidence (the surface is complex, the GI should not
// leak through edges or over-brighten the texture). Returns a scalar in
// [0,1]; 1 = flat (full GI), 0 = heavily textured (GI suppressed). The
// formula: albedo = 1 - sqrt(M1 - M0^2) / (M1 + M0 + 0.05) where M0 is the
// luma mean and M1 is the mean-of-squares over the 5-tap cross.
float EFX_AlbedoConfidence(float3 centerColor, float2 uv)
{
    float lumaC = EFX_Luma(centerColor);
    float2 px = ReShade::PixelSize;
    // Core helper (EFX_SampleColor applies the half-texel UV clamp internally —
    // bit-identical to the prior inline tex2Dlod + EFX_ClampUV form).
    float3 cL = EFX_SampleColor(uv - float2(px.x, 0.0)).rgb;
    float3 cR = EFX_SampleColor(uv + float2(px.x, 0.0)).rgb;
    float3 cU = EFX_SampleColor(uv - float2(0.0, px.y)).rgb;
    float3 cD = EFX_SampleColor(uv + float2(0.0, px.y)).rgb;
    float lL = EFX_Luma(cL), lR = EFX_Luma(cR), lU = EFX_Luma(cU), lD = EFX_Luma(cD);
    float M0 = (lumaC + lL + lR + lU + lD) * 0.2;
    float M1 = (lumaC * lumaC + lL * lL + lR * lR + lU * lU + lD * lD) * 0.2;
    float variance = max(M1 - M0 * M0, 0.0);
    return saturate(1.0 - sqrt(variance) / (M1 + M0 + 0.05));
}

// Vegetation confidence (the adaptive-thickness reference lineage): a depth-noise
// gate that detects foliage and alpha-tested surfaces (rapidly varying depth)
// and reduces the hit confidence there. Uses only the hardware ddx/ddy of the
// depth - no extra fetches, no engine vegetation mask. Returns 1 on solid
// surfaces (full confidence), 0 on heavy foliage (confidence suppressed).
// strength in [0,1] gates the suppression; 0 = no suppression (bit-identical).
// Call-site contract: the ddx/ddy derivatives require uniform control flow -
// call this from top-level shader code with a uniform-derived strength, never
// from inside a varying-iteration loop or after a varying early-out.
float EFX_VegetationConfidence(float depth, float strength)
{
    if (strength <= 0.0) return 1.0;
    float depthNoise = abs(ddx(depth)) + abs(ddy(depth));
    // The threshold scales with the receiver depth (far surfaces have larger
    // absolute depth gradients at the same geometric angle, so the gate is
    // depth-relative like the temporal depth rejection).
    float threshold = max(depth, 1.0e-3) * 0.02;
    return 1.0 - strength * smoothstep(threshold, threshold * 2.0, depthNoise);
}

// The stratified per-sample sequence the rank/offset pair parameterizes:
// sample sampleIndex of sampleCount draws frac(rank + offset + i/count) -
// each sample occupies one stratum of 1/count, the rank rotates the stratum
// assignment per pixel (blue-noise spatially), and the offset shifts the
// whole sequence per pixel, so spatial neighbors decorrelate in both stratum
// order and phase while the sequence stays stratified for temporal
// accumulation. sampleCount floors at 1 (a division guard, not a behavior
// branch).
// contract-required: Tier 1 pinned Core API - the Tier 2 stochastic effects
// consume this; removal would silently break the planned opt-in wiring.
float EFX_RT_BNSample(float rank, float offset, int sampleIndex, int sampleCount)
{
    float count = max((float)sampleCount, 1.0);
    return frac(rank + offset + (float)sampleIndex / count);
}
