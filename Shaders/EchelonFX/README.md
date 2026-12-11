# EchelonFX

EchelonFX is a modular ReShade shader suite built around a shared framework effect and independently selectable effects.

## Loading order

Load `EchelonFX | Framework` first. It publishes shared quality, blending, depth, motion, grain, chromatic aberration, debanding, dithering, and debug state to other EchelonFX effects.

A typical pipeline is:

1. Framework
2. Reconstruction
3. Detail
4. Bloom or Diffusion
5. HDR
6. Color Tone
7. Lighting and cinematic effects as needed

Temporal Stabilization depends on usable motion data and should be evaluated after the rest of the pipeline.

## Effect categories

- `Core/`: shared framework and reusable kernel contracts
- `Reconstruction/`: spatial AA, spatial and atrous denoising, temporal stabilization
- `Detail/`: clarity, local contrast, relief, sharpening
- `Color/`: bloom, diffusion, HDR, color tone
- `Lighting/`: ambient occlusion, global illumination, reflections, virtual lights
- `Cinematic/`: Depth of Field, Adaptive Lens, Volumetric Fog and Volumetric Dust

## Shared settings

**Visible group order:** ReShade forms UI categories from uniform declaration order, so each category remains in one contiguous source block. The Framework's global systems follow this order (after Quality): Blending, Film Grain, Depth Buffer, Ray Tracing, Adaptive Sampling, Motion Vectors, Chromatic Aberration, and Debanding & Dithering; Debug remains last. Per-effect shared override groups retain their established effect order unless an effect-specific contract requires a different adjacency. Virtual Lights places its Motion Vectors group immediately after Adaptive Sampling, with Chromatic Aberration directly after Motion Vectors. The `ui_category_order` annotation mirrors each file's source order for EchelonFX tooling; it is not a runtime reordering mechanism.

Effect-specific groups appear first. Shared groups follow only when applicable. The shared groups have different execution roles:

- **Framework full-screen stages:** Chromatic Aberration, Film Grain, and Debanding & Dithering run as Framework-owned passes across the full back buffer. Their local Override controls enable additional effect-local settings; those local contributions are restricted to the effect's active region and do not shrink or replace the Framework pass.
- **Framework-wide provider:** Motion Vectors are estimated once from the pristine full-frame input and published through the shared motion interface. A consumer's local Override changes only the consumer-side acceptance controls it exposes; it does not create another motion-vector provider. Virtual Lights uses its local confidence override only to gate world-space anchor integration.
- **Camera Projection subgroups:** Virtual Lights, Volumetric Fog and Volumetric Dust place their projection controls in a `Virtual Lights : Camera Projection` radio subgroup immediately after Scene Luminance Adaptation; the subgroup stays inside each effect's primary category.
- **Shared effect policies:** Blending, Depth Buffer, Ray Tracing, and Adaptive Sampling are centrally resolved settings consumed by every effect that implements the corresponding functionality. They are not standalone post-processing passes: each requires that effect's own contribution to operate on. With the local Override disabled, every participating effect inherits the Framework values. With it enabled, only that effect uses its local values, and any local processing is restricted to that effect's active contribution region.
- Global quality selectors inherit the Framework quality tier.
- Strength 0 and implementation-neutral configurations bypass processing where the effect implements an exact neutral path.

## Shader include architecture

Every effect imports `EchelonFX_Kernel.fxh`, which owns the common math,
compositing, blending and shared-output contract by importing
`EchelonFX_Common.fxh`. Effects do not include Common separately.

Subset-specific implementation bodies are isolated in optional headers. The
effect sources import only the modules they consume:

- `EchelonFX_Upsampling.fxh`: Depth of Field
- `EchelonFX_FilmGrain.fxh`: Framework (the single global grain dispatcher)
- `EchelonFX_Neighborhood.fxh`: Atrous Denoiser, Spatial Denoiser and
  Temporal Stabilization
- `EchelonFX_ExposureMetering.fxh`: HDR
- `EchelonFX_VolumetricCore.fxh`: Adaptive Lens, Depth of Field, Volumetric
  Dust, Volumetric Fog and Virtual Lights
- `EchelonFX_ChromaticAberration.fxh`: Adaptive Lens, Depth of Field,
  Framework, Reflections and Virtual Lights
- `EchelonFX_HighlightCore.fxh`: Adaptive Lens and Virtual Lights
- `EchelonFX_GatherKernels.fxh`: Bloom, Diffusion and Clarity
- `EchelonFX_BrightPass.fxh`: Bloom
- `EchelonFX_DetailAnalysis.fxh`: Local Contrast and Sharpening

These files hold the existing implementations; they do not create alternate
copies. The split reduces the source parsed by effects that do not use these
algorithms while keeping each helper's name and behavior unchanged.

## Documentation

- `EFFECT_CATALOG.md`: complete effect and control reference
- `effect-catalog.json`: machine-readable effect and implementation catalog
- `resource-policy.json`: declared texture footprints and pooling estimates
- `Catalogs/`: generated selector headers
- `Tools/`: portable catalog and texture utilities

Do not edit generated files in `Catalogs/` manually. Run the EchelonFX catalog tool to regenerate selector headers and LUT/LensDirt assets.

## Validation

Run from the repository root:

```powershell
python .\Harness\scripts\echelonfx_validate.py R:\EchelonFX
python .\Harness\scripts\echelonfx_resource_audit.py --root R:\EchelonFX --width 1920 --height 1080 --check
.\Harness\tools\harness\bin\harness.cmd validate EchelonFX
.\Harness\tools\harness\bin\harness.cmd test EchelonFX
.\Harness\tools\harness\bin\harness.cmd stress EchelonFX
.\Harness\tools\harness\bin\harness.cmd benchmark EchelonFX
```

Static validation confirms source contracts and compilation. It does not replace representative visual captures or real-GPU timing measurements.
