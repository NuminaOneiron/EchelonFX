/*=============================================================================

 _____     _          _             _______  __
| ____|___| |__   ___| | ___  _ __ |  ___\ \/ /
|  _| / __| '_ \ / _ \ |/ _ \| '_ \| |_   \  /
| |__| (__| | | |  __/ | (_) | | | |  _|  /  \
|_____\___|_| |_|\___|_|\___/|_| |_|_|   /_/\_\

This file is open-source and provided to the community "as is" without any express or implied warranties. It may be used and copied freely and without restriction.

===============================================================================

EchelonFX | Noise Core

Shared interleaved-gradient noise for stochastic ray sampling, screen-space occlusion and optical effects. This header is math-only and has no texture or sampler dependencies.

===============================================================================*/

#pragma once
#ifndef EFX_NOISE_FXH_INCLUDED
#define EFX_NOISE_FXH_INCLUDED

// Interleaved gradient noise (Jimenez 2014): a stable per-pixel value in
// [0, 1), with no temporal term. Every consumer that needs a frame-stable
// per-pixel hash (the temporal jitter below, the AO shadow march's penumbra
// dither, the deterministic disc distributions) shares this one body, so
// the constants exist exactly once.
float EFX_RT_IGN(float2 pixelPos)
{
    return frac(52.9829189 * frac(dot(pixelPos, float2(0.06711056, 0.00583715))));
}

#endif // EFX_NOISE_FXH_INCLUDED
