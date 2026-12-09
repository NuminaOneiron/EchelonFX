/*=============================================================================

EchelonFX | Ray-Tracing Specular Occlusion

Bent-normal cone occlusion used by Reflections and Global Illumination.

=============================================================================*/

#pragma once
#include "EchelonFX_Common.fxh"

float EFX_RT_SpecularOcclusion(float3 viewDirection, float3 bentNormal, float roughness)
{
    float cosAv = saturate(dot(viewDirection, bentNormal));
    float sinAv = sqrt(max(1.0 - cosAv * cosAv, 0.0));
    float alpha = saturate(roughness * roughness);
    float coneCos = 1.0 - alpha;
    float tanThetaU = (coneCos > 1.0e-4)
        ? sqrt(max(1.0 - coneCos * coneCos, 0.0)) / coneCos
        : 1.0e4; // the fully rough lobe's cone tangent saturates the occlusion
    return saturate(cosAv / (cosAv + tanThetaU * sinAv + EFX_EPSILON));
}
