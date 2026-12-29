/*===============================================================================

 _____     _          _             _______  __
| ____|___| |__   ___| | ___  _ __ |  ___\ \/ /
|  _| / __| '_ \ / _ \ |/ _ \| '_ \| |_   \  /
| |__| (__| | | |  __/ | (_) | | | |  _|  /  \
|_____\___|_| |_|\___/|_|\___/|_| |_|_|   /_/\_\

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

EchelonFX | FAST Spatiotemporal Sampling

Provides optional 3D UniformCircle FAST samples and frame-indexed accessors for
effects on supported ReShade runtimes, with existing fallback paths retained on
older versions.

===============================================================================*/

/*
 * FAST sample data and runtime compatibility:
 * This header consumes Electronic Arts' published UniformCircle FAST sequence
 * as a 3D 128x128x32 sample volume. The 32 frames are stored as two DX10 3D DDS
 * files because each source file is a 16-slice volume. The sample index is
 * extended through the full 128x128x32 period using EA's invertible 1D shuffle
 * and Hilbert mapping for cycle offsets.
 *
 * ReShade 5.9 introduced 3D texture/DDS support. Older runtimes do not compile
 * this resource or its consumers; each effect retains its pre-existing R2/
 * procedural fallback. FAST is opt-in in the consuming effect's UI.
 *
 * Source data: Electronic Arts, "Importance-Sampled Filter-Adapted
 * Spatio-Temporal Sampling With General Distributions" (2025), UniformCircle
 * sample sequence, 32 PNG frames at 128x128. Redistribution terms and source
 * provenance are included beside the converted textures.
 */
#pragma once

#if defined(__RESHADE__) && (__RESHADE__ >= 50900)
#define EFX_FAST_SAMPLING_AVAILABLE 1

texture3D EFX_FAST_UniformCircleA
<
    source = "EchelonFX/EFX_FAST_UniformCircle128x128x16_A.dds";
>
{
    Width = 128;
    Height = 128;
    Depth = 16;
    MipLevels = 1;
    Format = RG8;
};
sampler3D EFX_FAST_UniformCircleSamplerA
{
    Texture = EFX_FAST_UniformCircleA;
    AddressU = WRAP;
    AddressV = WRAP;
    AddressW = WRAP;
    MinFilter = POINT;
    MagFilter = POINT;
};

texture3D EFX_FAST_UniformCircleB
<
    source = "EchelonFX/EFX_FAST_UniformCircle128x128x16_B.dds";
>
{
    Width = 128;
    Height = 128;
    Depth = 16;
    MipLevels = 1;
    Format = RG8;
};
sampler3D EFX_FAST_UniformCircleSamplerB
{
    Texture = EFX_FAST_UniformCircleB;
    AddressU = WRAP;
    AddressV = WRAP;
    AddressW = WRAP;
    MinFilter = POINT;
    MagFilter = POINT;
};

// The cycle permutation is the EA sample-set extension:
//   cycle mod 16384 -> coprime permutation -> 2D Hilbert coordinate.
// Split arithmetic keeps intermediate products below 2^24, so float integer
// arithmetic remains exact and avoids SM4-only bit operations.
float2 EFX_FAST_UniformCircleSample(float2 pixelPosition, float sampleIndex)
{
    const float safeSampleIndex = max(floor(sampleIndex), 0.0);
    const float cycle = floor(safeSampleIndex / 32.0);
    const float slice = safeSampleIndex - cycle * 32.0;
    const float cycleInTile = cycle - floor(cycle / 16384.0) * 16384.0;

    const float high = floor(cycleInTile / 128.0);
    const float low = cycleInTile - high * 128.0;
    float shuffleIndex = low * 10127.0 + high * 1920.0 + 435.0;
    shuffleIndex -= floor(shuffleIndex / 16384.0) * 16384.0;

    float hx = 0.0;
    float hy = 0.0;
    [unroll]
    for (int layer = 1; layer < 128; layer *= 2)
    {
        const float layerF = (float)layer;
        const float indexX = floor(shuffleIndex * 0.5)
                           - 2.0 * floor(shuffleIndex * 0.25);
        const float lowBit = shuffleIndex
                           - 2.0 * floor(shuffleIndex * 0.5);
        const float indexY = abs(indexX - lowBit);

        // Hilbert rotate/flip step; index bits are expressed with exact
        // arithmetic rather than shifts/XOR to preserve shader portability.
        if (indexY < 0.5)
        {
            if (indexX > 0.5)
            {
                hx = layerF - hx - 1.0;
                hy = layerF - hy - 1.0;
            }
            const float temporary = hx;
            hx = hy;
            hy = temporary;
        }

        hx += layerF * indexX;
        hy += layerF * indexY;
        shuffleIndex = floor(shuffleIndex * 0.25);
    }

    const float2 basePixel = floor(pixelPosition) + float2(hx, hy);
    const float2 tilePixel = basePixel - floor(basePixel / 128.0) * 128.0;
    const float2 uv = (tilePixel + 0.5) / 128.0;

    float4 texel;
    if (slice < 16.0)
    {
        const float z = (slice + 0.5) / 16.0;
        texel = tex3Dlod(EFX_FAST_UniformCircleSamplerA, float4(uv, z, 0.0));
    }
    else
    {
        const float z = (slice - 15.5) / 16.0;
        texel = tex3Dlod(EFX_FAST_UniformCircleSamplerB, float4(uv, z, 0.0));
    }

    // RG8 quantization can place a few samples just outside the unit circle.
    // Project only those samples onto the rim before the cosine mapping.
    float2 disk = texel.rg * 2.0 - 1.0;
    const float radiusSquared = dot(disk, disk);
    disk *= min(1.0, rsqrt(max(radiusSquared, 1.0e-8)));
    return disk;
}

// A uniform unit-disk point maps directly to a cosine-weighted hemisphere:
// z = sqrt(1-r^2), yielding p(omega) = cos(theta)/pi. Callers must not apply
// an additional cosine factor; this direction is already cosine weighted.
float3 EFX_FAST_CosineDirection(float2 disk, float3 normal,
                                 float3 tangent, float3 bitangent)
{
    const float z = sqrt(saturate(1.0 - dot(disk, disk)));
    return normalize(tangent * disk.x + bitangent * disk.y + normal * z);
}

#else
#define EFX_FAST_SAMPLING_AVAILABLE 0
#endif
