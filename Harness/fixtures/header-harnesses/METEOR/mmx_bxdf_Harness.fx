// ============================================================================
// Header-harness fixture: METEOR / MartysMods/mmx_bxdf.fxh
// ----------------------------------------------------------------------------
// Purpose: compile and static-analysis coverage for the BXDF sampling / BRDF
// library that no in-tree METEOR effect includes (the iMMERSE FILMGRAIN
// effect is its only in-tree consumer). This is harness instrumentation, not
// a shipping shader; it never runs in a game and defines no user-facing UI.
//
// Environment: exactly what the header requires. mmx_bxdf.fxh includes
// mmx_global.fxh + mmx_math.fxh itself; the consumer contributes nothing but
// the entry points. ReShade.fxh is deliberately NOT included (like every
// real MartysMods consumer): its legacy compat macros BUFFER_PIXEL_SIZE /
// BUFFER_SCREEN_SIZE / BUFFER_ASPECT_RATIO collide with the equally named
// static constants in mmx_global.fxh and break its declarations. The vertex
// shader comes from mmx_global.fxh (FullscreenTriangleVS), the wrapper pixel
// shader below calls a representative cross-section of the public API so the
// functions are code-generated (not merely parsed) for every compile target.
// ============================================================================

#include "METEOR/MartysMods/mmx_bxdf.fxh"

float4 PS_Harness_mmx_bxdf(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target
{
    const float2 u2 = float2(0.25, 0.75);
    const float3 u3 = float3(0.25, 0.5, 0.75);
    const float3 n  = normalize(float3(0.2, -0.3, 0.9));
    const float3 wi = normalize(float3(0.3, 0.2, 0.9));

    // Direction sampling primitives.
    float2 disc = BXDF::sample_disc(u2);
    float3 sph  = BXDF::sample_sphere(u2);
    float3 cosR = BXDF::ray_cosine(u2, n);
    float3 uniR = BXDF::ray_uniform(u2, n);
    float2 gm2  = BXDF::boxmuller(u2);
    float3 gm3  = BXDF::boxmuller3D(u3);

    // Henyey-Greenstein phase function with default and explicit g.
    float3 hg   = BXDF::sample_phase_henyey_greenstein(u2);
    float3 hg2  = BXDF::sample_phase_henyey_greenstein(u2, 0.3);
    float cdf   = BXDF::henyey_greenstein_cdf(0.5);
    float cdf2  = BXDF::henyey_greenstein_cdf(0.5, 0.3);
    float icdf  = BXDF::henyey_greenstein_icdf(cdf);
    float icdf2 = BXDF::henyey_greenstein_icdf(cdf, 0.3);

    // Fresnel (Schlick).
    float fres = BXDF::fresnel_schlick(0.5, 0.04);

    // GGX: Smith masking terms and half-angle heuristic.
    float g1  = BXDF::GGX::smith_G1(0.7, 0.25);
    float g2  = BXDF::GGX::smith_G2_heightcorrelated(0.6, 0.8, 0.25);
    float g2o = BXDF::GGX::smith_G2_over_G1_heightcorrelated(0.25, 0.6, 0.8);
    float ha  = BXDF::GGX::spec_half_angle_from_alpha(0.25);

    // VNDF sampling: Dupuy et al., bounded variant, bounded isotropic variant
    // (both out-parameter overloads) and the matching PDF.
    float3 wm  = BXDF::GGX::sample_vndf(wi, 0.25.xx, u2, 1.0);
    float pr1; float3 wmB = BXDF::GGX::sample_vndf_bounded(wi, 0.25.xx, u2, 1.0, pr1);
    float pr2; float3 wmI = BXDF::GGX::sample_vndf_bounded_iso(wi, n, 0.25, u2, 1.0, pr2);
    float dterm = BXDF::GGX::ndf(0.5, 0.25);
    float pdf   = BXDF::GGX::pdf_vndf_bounded_iso(wi, wi, n, 0.25);
    float3 dom  = BXDF::GGX::dominant_direction(n, wi, 0.25);

    // Fold everything into one deterministic output so every exercised path
    // contributes to the generated code.
    float3 acc = (sph + cosR + uniR + gm3 + hg + hg2 + wm + wmB + wmI + dom) * (1.0 / 96.0);
    acc += float3(disc + gm2, 0.0) * (1.0 / 96.0);
    acc += float3(fres + g1 + g2 + g2o + ha + dterm + pdf + pr1 + pr2, cdf + cdf2 + icdf + icdf2, 0.0) * (1.0 / 96.0);
    return float4(acc, 1.0);
}

technique __harness_METEOR_mmx_bxdf
{
    pass
    {
        VertexShader = FullscreenTriangleVS;
        PixelShader = PS_Harness_mmx_bxdf;
    }
}
