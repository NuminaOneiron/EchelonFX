/*=============================================================================

 _____     _          _             _______  __
| ____|___| |__   ___| | ___  _ __ |  ___\ \/ /
|  _| / __| '_ \ / _ \ |/ _ \| '_ \| |_   \  /
| |__| (__| | | |  __/| (_) | | | |  _|  /  \
|_____\___|_| |_|\___/|_|\___/|_| |_|_|   /_/\_\

This file is open-source and provided to the community "as is" without any express or implied warranties. It may be used and copied freely and without restriction.

===============================================================================

EchelonFX | Ray-Tracing Reflections

Reflections-only scene-mip freshness probe. The helper consumes the scene-mip tag resource and frame-tag contract from the base ray-tracing core.

===============================================================================*/

#pragma once
#include "EchelonFX_RayTracing.fxh"

#ifndef EFX_RAYTRACING_REFLECTIONS_FXH_INCLUDED
#define EFX_RAYTRACING_REFLECTIONS_FXH_INCLUDED

bool EFX_RT_SceneMipsFresh(float frameCount)
{
    if (frameCount <= 0.0) return false;
    // Positive tag only (see the section comment above): the GI scene copy
    // never publishes the poisoned form, so accepting it here would validate
    // a pyramid left behind by an earlier frame.
    float tag = tex2Dlod(EFX_RT_SceneMipsTagPoint, float4(0.5, 0.5, 0.0, 0.0)).a;
    return abs(tag - EFX_FrameTag((int)frameCount)) < 0.25;
}

#endif // EFX_RAYTRACING_REFLECTIONS_FXH_INCLUDED
