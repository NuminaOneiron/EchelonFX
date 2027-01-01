// ============================================================================
// Header-harness fixture: METEOR / MartysMods/mmx_qmc.fxh
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for the quasi-Monte-Carlo
// sequence library that no in-tree METEOR effect includes (the iMMERSE MXAO
// effect is its in-tree consumer). This is harness instrumentation, not a
// shipping shader; it never runs in a game and defines no user-facing UI.
//
// Environment: exactly what the header requires. mmx_qmc.fxh includes
// mmx_global.fxh itself; the consumer contributes nothing but the entry
// points. ReShade.fxh is deliberately NOT included (see mmx_bxdf_Harness.fx
// for the macro collision reason); the vertex shader comes from
// mmx_global.fxh. The wrapper pixel shader below calls a representative
// cross-section of the public API (Roberts R2 sequences, the Sobol machinery
// incl. Owen scrambling and the Laine-Karras hash, both optimization
// permutations, and the stratification helpers) so the functions are
// code-generated for every compile target.
// ============================================================================

#include "METEOR/MartysMods/mmx_qmc.fxh"

float4 PS_Harness_mmx_qmc(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
    const uint idx = uint(texcoord.x * 1024.0) + uint(texcoord.y * 1024.0) * 65536u;
    const uint kMagic = 0x9E3779B9u;

    // Generalized golden ratio sequences (improved v2, default + explicit
    // seed, all dimensionalities).
    float r1 = QMC::roberts1(idx);
    float r1s = QMC::roberts1(idx, 0.25);
    float2 r2 = QMC::roberts2(idx);
    float2 r2s = QMC::roberts2(idx, 0.25.xx);
    float3 r3 = QMC::roberts3(idx);
    float3 r3s = QMC::roberts3(idx, 0.25.xxx);

    // Sobol building blocks: vertical XOR, both reverse-variants of the
    // Laine-Karras permutation, the LK hash and Owen scrambling.
    uint pp = QMC::P(kMagic);
    uint j1 = QMC::JPJ(kMagic);
    uint j2 = QMC::JPJ(kMagic, 16);
    uint gg = QMC::G(kMagic, 16);
    uint mx = QMC::mmdX(kMagic, 16);
    uint my = QMC::mmdY(kMagic, 16);
    uint lk = QMC::lk_hash(kMagic, 42u);
    uint ow = QMC::owen_scramble(kMagic, 42u);

    // Both point-set optimization permutations (in-place).
    uint2 p2 = uint2(kMagic, kMagic * 3u);
    QMC::optimize_lstar(p2, 16);
    QMC::optimize_distance(p2, 16);

    // Sobol sampling: raw integer pair, plain, scrambled (default + explicit
    // seed) and shuffled-scrambled.
    uint2 sr = QMC::sobol_raw(idx);
    float2 so = QMC::sobol(idx);
    float2 sc = QMC::scrambled_sobol(idx);
    float2 sc2 = QMC::scrambled_sobol(idx, uint2(1337u, 7331u));
    float2 sh = QMC::shuffled_scrambled_sobol(idx, 42u);

    // Stratification helpers.
    float3 strat = QMC::get_stratificator(16);
    float2 ss = QMC::get_stratified_sample(float2(r1, r1s), strat, 3);

    // Fold into one deterministic output so every exercised path contributes
    // to the generated code.
    float4 acc = float4(r1 + r1s, 0.0, 0.0, 0.0);
    acc += float4(r2 + r2s + ss + so + sc + sc2 + sh, 0.0, 0.0) * 0.125;
    acc += float4(r3 + r3s, 0.0) * 0.0625;
    acc.w = float(pp ^ j1 ^ j2 ^ gg ^ mx ^ my ^ lk ^ ow ^ sr.x ^ sr.y ^ p2.x ^ p2.y) * exp2(-32.0);
    acc.xyz *= 0.125;
    return acc;
}

technique __harness_METEOR_mmx_qmc
{
    pass
    {
        VertexShader = FullscreenTriangleVS;
        PixelShader = PS_Harness_mmx_qmc;
    }
}
