#pragma once
// Pure color-space transforms shared by the Ray Tracing history clamp.
// No textures, uniforms, resources, or ReShade runtime bindings are declared.

// YCoCg encode/decode (the stochastic-SSR/GI TAA lineage's clamp color
// space): the classic Y = R/4 + G/2 + B/4, Co = R/2 - B/2, Cg = -R/4 + G/2
// - B/4 round trip is exact in float, and the space separates luma from
// chroma so a variance box computed there clamps the chroma channels (where
// color ghosts live) tightly while keeping the luma channel (where the
// signal lives) loose - fewer colored ghosts than the same box in RGB at
// the same nine neighborhood fetches.
float3 EFX_RT_RGBtoYCoCg(float3 c)
{
    return float3(0.25 * c.r + 0.5 * c.g + 0.25 * c.b,
                  0.5 * c.r - 0.5 * c.b,
                  -0.25 * c.r + 0.5 * c.g - 0.25 * c.b);
}
float3 EFX_RT_YCoCgtoRGB(float3 ycocg)
{
    float t = ycocg.x - ycocg.z;
    return float3(t + ycocg.y, ycocg.x + ycocg.z, t - ycocg.y);
}
