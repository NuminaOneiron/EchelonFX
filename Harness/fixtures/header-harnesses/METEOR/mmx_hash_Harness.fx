// ============================================================================
// Header-harness fixture: METEOR / MartysMods/mmx_hash.fxh
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for the integer hash / RNG
// library that no in-tree METEOR effect includes (the iMMERSE FILMGRAIN and
// LAUNCHPAD effects are its in-tree consumers). This is harness
// instrumentation, not a shipping shader; it never runs in a game and defines
// no user-facing UI.
//
// Environment: exactly what the header requires. mmx_hash.fxh includes
// mmx_math.fxh (and through it mmx_global.fxh) itself; the consumer
// contributes nothing but the entry points. ReShade.fxh is deliberately NOT
// included (see mmx_bxdf_Harness.fx for the macro collision reason); the
// vertex shader comes from mmx_global.fxh. The wrapper pixel shader below
// calls a representative cross-section of the public API (stateless hash,
// every uint-to-float packing helper, the stateful next*D generators and the
// combiner) so the functions are code-generated for every compile target.
// ============================================================================

#include "METEOR/MartysMods/mmx_hash.fxh"

float4 PS_Harness_mmx_hash(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
    // Stateless hash of a pixel-derived seed.
    const uint seed = uint(texcoord.x * 1024.0) + uint(texcoord.y * 1024.0) * 65536u;
    uint h = Hash::uhash(seed);

    // Every packing helper: full-width and split-bit variants.
    float f1 = Hash::uint_to_unorm(h);
    float2 f2 = Hash::uint_to_unorm2(h);
    float3 f3 = Hash::uint_to_unorm3(h);
    float4 f4 = Hash::uint_to_unorm4(h);
    float2 g2 = Hash::uint2_to_unorm2(uint2(h, h * 3u));
    float3 g3 = Hash::uint3_to_unorm3(uint3(h, h * 5u, h * 7u));
    float4 g4 = Hash::uint4_to_unorm4(uint4(h, h * 3u, h * 5u, h * 7u));

    // Stateful generators (advancing one RNG state, like FILMGRAIN does).
    uint rng = h;
    float n1 = Hash::next1D(rng);
    float2 n2 = Hash::next2D(rng);
    float3 n3 = Hash::next3D(rng);
    float4 n4 = Hash::next4D(rng);

    // State mixing helper.
    Hash::hash_combine(rng, asuint(texcoord.x));

    // Fold into one deterministic output so every exercised path contributes
    // to the generated code.
    float4 acc = float4(f1 + n1, 0.0, 0.0, 0.0);
    acc += float4(f2 + g2 + n2, 0.0, 0.0) * 0.25;
    acc += float4(f3 + g3 + n3, 0.0) * 0.125;
    acc += (f4 + g4 + n4) * 0.0625;
    acc.rgb *= float3(1.0, 1.0 / 64.0, 1.0 / 256.0);
    return float4(acc.rgb, 1.0);
}

technique __harness_METEOR_mmx_hash
{
    pass
    {
        VertexShader = FullscreenTriangleVS;
        PixelShader = PS_Harness_mmx_hash;
    }
}
