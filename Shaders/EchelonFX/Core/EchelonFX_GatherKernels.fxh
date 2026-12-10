/*===============================================================================

 _____     _          _             _______  __
| ____|___| |__   ___| | ___  _ __ |  ___\ \/ /
|  _| / __| '_ \ / _ \ |/ _ \| '_ \| |_   \  /
| |__| (__| | | |  __/ | (_) | | | |  _|  /  \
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

EchelonFX | Gather Kernels

The shared tap weighting and multi-ring gather kernel used by Bloom,
Diffusion and Clarity.

===============================================================================*/
#pragma once
#include "EchelonFX_Common.fxh"

// ---------------------------------------------------------------------------
// Shared bright-pass curve + kernel tap machinery. Folded here from the
// former EchelonFX_BloomDiffusion.fx on the Bloom/Diffusion file split, fully
// parameterized so the bloom bright pass (EchelonFX_Bloom.fx) binds exactly
// one expansion + knee curve, and the bloom chain's taps share one
// edge-aware kernel (the diffusion gathers bind the kernel through their own
// wrappers; the diffusion SOURCE is the plain scene frame and no longer
// consumes the bright-pass curve). Effect-specific controls stay in
// the effect files (each binds its own uniform values through thin wrappers);
// only the mathematical core is shared.
// ---------------------------------------------------------------------------

// One weighted tap of any chain kernel: bell-agnostic base weight x firefly
// suppression (the firefly-averse 1/(1 + s x luma) form) x edge-aware rejection (color
// distance always; depth discontinuities while the caller's depth-edge
// handling is active). edgeProtection is the caller's own Edge Protection
// control value (each effect binds its own).
void EFX_KernelTap(sampler2D src, float2 uv, float2 offset, float baseWeight, float firefly,
                   float edgeProtection, bool depthEdge, float centerDepth, float3 centerColor,
                   inout float3 accum, inout float weightSum)
{
    float3 c = tex2Dlod(src, float4(EFX_ClampUV(uv + offset), 0.0, 0.0)).rgb;
    float w = baseWeight * rcp(1.0 + firefly * max(EFX_Luma(c), 0.0));
    float3 delta = c - centerColor;
    w *= rcp(1.0 + edgeProtection * 16.0 * dot(delta, delta));
    if (depthEdge)
    {
        float tapDepth = EFX_SampleDepth(uv + offset);
        // saturate(edgeProtection): the control's sliders are [0,1], but a
        // hand-edited preset above 1.0 drove the factor negative (an
        // edge-WEIGHTING inversion).
        w *= 1.0 - saturate(edgeProtection) * saturate(abs(tapDepth - centerDepth) * 12.0);
    }
    accum += c * w;
    weightSum += w;
}

// Multi-ring gather (the diffusion, halation and third-scale reconstruction
// kernel): 4 axial taps, then diagonal, wide-axial and wide-diagonal rings
// with the quality ladder. Falloff reshapes the ring weights (pow < 1
// fattens the tails, > 1 tightens the core). edgeProtection is the caller's
// own Edge Protection control value (each effect binds its own).
float3 EFX_RingGather(sampler2D src, float2 uv, float2 stepPx, int quality, float falloff,
                      float edgeProtection, bool depthEdge, float centerDepth, float3 centerColor)
{
    float3 accum = centerColor;
    float weightSum = 1.0;
    float w1 = pow(0.5, falloff);
    float w2 = pow(0.25, falloff);
    float w3 = pow(0.15, falloff);
    float2 s1 = stepPx;
    float2 s2 = stepPx * 2.0;
    float2 s3 = stepPx * 2.8;
    EFX_KernelTap(src, uv, float2( s1.x,  0.0), w1, 0.0, edgeProtection, depthEdge, centerDepth, centerColor, accum, weightSum);
    EFX_KernelTap(src, uv, float2(-s1.x,  0.0), w1, 0.0, edgeProtection, depthEdge, centerDepth, centerColor, accum, weightSum);
    EFX_KernelTap(src, uv, float2( 0.0,  s1.y), w1, 0.0, edgeProtection, depthEdge, centerDepth, centerColor, accum, weightSum);
    EFX_KernelTap(src, uv, float2( 0.0, -s1.y), w1, 0.0, edgeProtection, depthEdge, centerDepth, centerColor, accum, weightSum);
    if (quality >= 1)
    {
        EFX_KernelTap(src, uv, float2( s1.x,  s1.y), w1, 0.0, edgeProtection, depthEdge, centerDepth, centerColor, accum, weightSum);
        EFX_KernelTap(src, uv, float2(-s1.x,  s1.y), w1, 0.0, edgeProtection, depthEdge, centerDepth, centerColor, accum, weightSum);
        EFX_KernelTap(src, uv, float2( s1.x, -s1.y), w1, 0.0, edgeProtection, depthEdge, centerDepth, centerColor, accum, weightSum);
        EFX_KernelTap(src, uv, float2(-s1.x, -s1.y), w1, 0.0, edgeProtection, depthEdge, centerDepth, centerColor, accum, weightSum);
    }
    if (quality >= 2)
    {
        EFX_KernelTap(src, uv, float2( s2.x,  0.0), w2, 0.0, edgeProtection, depthEdge, centerDepth, centerColor, accum, weightSum);
        EFX_KernelTap(src, uv, float2(-s2.x,  0.0), w2, 0.0, edgeProtection, depthEdge, centerDepth, centerColor, accum, weightSum);
        EFX_KernelTap(src, uv, float2( 0.0,  s2.y), w2, 0.0, edgeProtection, depthEdge, centerDepth, centerColor, accum, weightSum);
        EFX_KernelTap(src, uv, float2( 0.0, -s2.y), w2, 0.0, edgeProtection, depthEdge, centerDepth, centerColor, accum, weightSum);
    }
    if (quality >= 3)
    {
        EFX_KernelTap(src, uv, float2( s3.x,  s3.y), w3, 0.0, edgeProtection, depthEdge, centerDepth, centerColor, accum, weightSum);
        EFX_KernelTap(src, uv, float2(-s3.x,  s3.y), w3, 0.0, edgeProtection, depthEdge, centerDepth, centerColor, accum, weightSum);
        EFX_KernelTap(src, uv, float2( s3.x, -s3.y), w3, 0.0, edgeProtection, depthEdge, centerDepth, centerColor, accum, weightSum);
        EFX_KernelTap(src, uv, float2(-s3.x, -s3.y), w3, 0.0, edgeProtection, depthEdge, centerDepth, centerColor, accum, weightSum);
    }
    return accum / max(weightSum, EFX_EPSILON);
}
