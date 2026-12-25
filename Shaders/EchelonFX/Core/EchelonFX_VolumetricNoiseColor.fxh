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

EchelonFX | Volumetric Noise and Ambient Sampling

Hashing, value noise, and the 9-tap ambient scene estimate shared by
Volumetric Dust and Virtual Lights.


Include this header after EchelonFX_VolumetricCore.fxh.

===============================================================================*/



#pragma once
#include "EchelonFX_Common.fxh"

float EFX_VCore_Hash31(float n)
{
    return frac(sin(n) * 43758.5453);
}

// Component-wise form of the same scalar hash. Batching independent lattice
// corners lets FXC keep the hash inputs in vector registers, rather than
// issuing eight scalar sine/hash sequences in the calling value-noise kernel.
float4 EFX_VCore_Hash31x4(float4 n)
{
    return frac(sin(n) * 43758.5453);
}

float EFX_VCore_ValueNoise3(float3 p)
{
    float3 i = floor(p);
    float3 f = frac(p);
    f = f * f * (3.0 - 2.0 * f);

    // Every corner is the same integer lattice dot plus a fixed scalar
    // offset. Factor the shared dot once, then evaluate the eight exact same
    // scalar hash inputs as two independent component-wise float4 operations.
    const float latticeBase = dot(i, float3(1.0, 57.0, 113.0));
    const float4 n0 = EFX_VCore_Hash31x4(
        latticeBase + float4(0.0, 1.0, 57.0, 58.0));
    const float4 n1 = EFX_VCore_Hash31x4(
        latticeBase + float4(113.0, 114.0, 170.0, 171.0));

    const float nx00 = lerp(n0.x, n0.y, f.x);
    const float nx10 = lerp(n0.z, n0.w, f.x);
    const float nx01 = lerp(n1.x, n1.y, f.x);
    const float nx11 = lerp(n1.z, n1.w, f.x);
    const float nxy0 = lerp(nx00, nx10, f.y);
    const float nxy1 = lerp(nx01, nx11, f.y);
    return lerp(nxy0, nxy1, f.z);
}

float3 EFX_VCore_AmbientColor(float2 uv, float3 srcColor, float radiusMul)
{
    float2 px = ReShade::PixelSize;
    float2 radius = float2(radiusMul * px.x, radiusMul * px.y);
    float3 sum = srcColor;
    float w = 1.0;
    [unroll] for (int i = 0; i < 8; i++)
    {
        float a = float(i) * 0.785398;
        float2 off = float2(cos(a), sin(a)) * radius;
        float3 s = EFX_SampleColor(EFX_ClampUV(uv + off)).rgb;
        sum += s;
        w += 1.0;
    }
    return sum * rcp(w);
}
