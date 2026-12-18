# EchelonFX FAST sampling assets

## Provenance and license

The two DDS files in this directory's parent texture folder are derived from the
**UniformCircle** sample sequence published by Electronic Arts in
[importance-sampled FAST noise](https://github.com/electronicarts/importance-sampled-FAST-noise),
pinned to source commit
[`1ed845ecaf0857ce26c296c11763f0a51994a91d`](https://github.com/electronicarts/importance-sampled-FAST-noise/tree/1ed845ecaf0857ce26c296c11763f0a51994a91d).

Source files:
`Demo/Gigi/Assets/NoiseTextures/UniformCircle/UniformCircle_0.png` through
`UniformCircle_31.png` (32 frames, each 128x128). The source README describes
the volume as a 128x128x32 sequence optimized for spatial blue-noise error and
temporal exponential-moving-average convergence.

The source data is distributed under the terms reproduced without modification
in [EA-FAST-LICENSE.txt](EA-FAST-LICENSE.txt). The source copyright and
redistribution conditions must be retained with this converted binary asset.

## Conversion

The 32 RGBA8 PNG slices were converted losslessly in the two sample channels:
- R and G are retained byte-for-byte as normalized 2D disk coordinates.
- B and A are omitted.
- The output format is DX10 DDS, `R8G8_UNORM`, 3D texture.
- `EFX_FAST_UniformCircle128x128x16_A.dds` contains source frames 0-15.
- `EFX_FAST_UniformCircle128x128x16_B.dds` contains source frames 16-31.
- Each volume is 128x128x16, with no mip chain.

The two-volume split is only a file/container detail. The shader addresses them as
one logical 128x128x32 sequence and uses point sampling at texel centers.

## Sampling contract

For a non-negative logical sample index (s):
- Slice: (z = s \bmod 32).
- Cycle: (c = \lfloor s/32 \rfloor).
- The cycle is mapped through the coprime affine permutation
  ((c \bmod 16384)\cdot 10127 + 435 \bmod 16384).
- The resulting 1D index is converted to a 128x128 Hilbert offset.
- The offset is added to the integer screen pixel and wrapped over 128x128.
- The selected slice is point-sampled at the texel center.

The sample coordinates are decoded from UNORM to ([-1,1]^2). For cosine
hemisphere estimators, a disk point ((x,y)) becomes
((x,y,\sqrt{1-x^2-y^2})) in the receiver tangent frame. This is the
standard cosine-weighted disk-to-hemisphere map; callers do not apply another
cosine factor.

## Consumers and deliberate limits

- Ambient Occlusion: primary and secondary cosine-hemisphere visibility rays.
- Global Illumination: diffuse cosine rays only. Glossy VNDF sampling is
  intentionally unchanged.
- Volumetric Fog: screen-space gather-ray anchor positions.
- Volumetric Dust: optional path-traced light-gather anchors only. The
  deterministic volume march and procedural mote field are unchanged.
- Depth of Field: circular samples in Polygonal Bokeh when Bokeh Shape is
  Circle. Non-circular aperture shapes retain the existing kernels because
  they require matching shape-specific FAST target distributions.

FAST sampling is opt-in and requires ReShade 5.9 or newer, which added 3D
textures and loading 3D DDS files. On older runtimes, the new resource and UI
controls are preprocessor-excluded and the original sampling path is retained.
