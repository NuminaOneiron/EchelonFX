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

EchelonFX | Ray-Tracing AO Bus

Shared AO history and octahedral bent-normal resource contract. Imported by
AO, GI and Reflections.

===============================================================================*/



#pragma once
#include "EchelonFX_RayTracing.fxh"

// Ambient Occlusion temporal history (RG16F: R = accumulated occlusion,
// G = exact frame tag of the writing frame). Shared so its frame tag can
// serve as the AO-technique-ran-this-frame freshness probe for the buses
// above; the occlusion payload itself stays private to the AO effect's
// temporal resolve.
texture2D EchelonFX_AOHistory < pooled = false; >
{
    Width = BUFFER_WIDTH;
    Height = BUFFER_HEIGHT;
    Format = RG16F; // R: accumulated occlusion, G: exact frame tag of the writing frame
};
sampler2D EFX_RT_AOHistoryPoint
{
    Texture = EchelonFX_AOHistory;
    AddressU = CLAMP; AddressV = CLAMP;
    MagFilter = POINT; MinFilter = POINT;
};

// Bent-normal bus (RG16F octahedral encoding; see EFX_RT_OctEncode below).
texture2D EchelonFX_BentNormals < pooled = false; >
{
    Width = BUFFER_WIDTH;
    Height = BUFFER_HEIGHT;
    Format = RG16F; // RG: octahedral-encoded least-occluded direction; (2,2) = no data this frame
};
sampler2D EFX_RT_BentNormalsPoint
{
    Texture = EchelonFX_BentNormals;
    AddressU = CLAMP; AddressV = CLAMP;
    MagFilter = POINT; MinFilter = POINT;
};

float2 EFX_RT_OctEncode(float3 n)
{
    // L1-length floor: a null input would divide by zero and poison the bus
    // texture with NaN. In-contract callers feed unit vectors (L1 >= 1), so
    // the floor never engages for them - a null vector encodes to (0,0),
    // which OctDecode maps to the +Z axis instead of a NaN.
    n /= max(abs(n.x) + abs(n.y) + abs(n.z), EFX_EPSILON);
    return (n.z < 0.0)
        ? float2((1.0 - abs(n.y)) * (n.x >= 0.0 ? 1.0 : -1.0),
                 (1.0 - abs(n.x)) * (n.y >= 0.0 ? 1.0 : -1.0))
        : n.xy;
}

float3 EFX_RT_OctDecode(float2 o)
{
    float3 n = float3(o, 1.0 - abs(o.x) - abs(o.y));
    if (n.z < 0.0)
        n.xy = float2((1.0 - abs(n.y)) * (n.x >= 0.0 ? 1.0 : -1.0),
                      (1.0 - abs(n.x)) * (n.y >= 0.0 ? 1.0 : -1.0));
    return EFX_SafeNormalize(n);
}

// This is a technique-run marker for the bent-normal bus, not a validity
// test for the AO temporal payload. AOStoreHistory writes -(frameTag + 1)
// for zero-region or diagnostic pixels so those payloads cannot be reused
// temporally. Accept either signed encoding here: the AO pass still ran and
// wrote the separate bent-normal target. Consumers must validate that target's
// (2,2) no-data sentinel independently before using a per-pixel direction.
bool EFX_RT_AOBusFresh(float frameCount)
{
    bool fresh = false;
    if (!(frameCount <= 0.0))
    {
        float tag = tex2Dlod(EFX_RT_AOHistoryPoint, float4(0.5, 0.5, 0.0, 0.0)).g;
        float expect = EFX_FrameTag((int)frameCount);
        fresh = abs(tag - expect) < 0.25 || abs(tag + (expect + 1.0)) < 0.25;
    }
    return fresh;
}

float3 EFX_RT_BentNormalSample(float2 uv, out bool valid)
{
    float2 o = tex2Dlod(EFX_RT_BentNormalsPoint, float4(EFX_ClampUV(uv), 0.0, 0.0)).rg;
    valid = all(o > -1.5) && all(o < 1.5);
    return valid ? EFX_RT_OctDecode(o) : float3(0.0, 0.0, 1.0);
}
