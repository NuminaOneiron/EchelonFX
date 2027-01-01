# EchelonFX

EchelonFX is a modular ReShade FX suite: one shared Framework effect and 21 independently selectable effects. Load **Framework first**; it supplies shared quality routing, blending, depth, motion and diagnostics.

## Effects

| Area | Effects |
|---|---|
| Core | `EchelonFX_Framework.fx` |
| Reconstruction | `SpatialAA`, `SpatialDenoiser`, `AtrousDenoiser`, `TemporalStabilization` |
| Detail | `Clarity`, `LocalContrast`, `Relief`, `Sharpening` |
| Color | `Bloom`, `Diffusion`, `HDR`, `ColorTone` |
| Lighting | `AmbientOcclusion`, `GlobalIllumination`, `Reflections`, `VirtualLights` |
| Cinematic | `AdaptiveLens`, `DepthOfField`, `VolumetricDust`, `VolumetricFog` |

All effect files are under their matching category directory. See [EFFECT_CATALOG.md](EFFECT_CATALOG.md) for techniques, selectors and UI controls.

## Operation

- Enable Framework before other EchelonFX techniques. Effects are independent; avoid stacking competing AA, AO, GI or sharpening methods without visual comparison.
- Local quality set to `Global` inherits the Framework tier. Compile-time `EFX_KERNEL_QUALITY` defines are tested separately from runtime selector values by the ReShade integration.
- Suggested order: Framework → spatial AA → AO/GI/reflections → denoising as needed → Bloom/Diffusion → HDR → Color Tone → detail effects. HDR must precede Color Tone. Temporal Stabilization depends on valid motion data; evaluate it after the rest of the pipeline.
- Depth- and motion-dependent effects require usable ReShade inputs. Check Framework diagnostics before tuning them.

## Resources

`resource-policy.json` describes declared texture dimensions, formats, lifetimes and pooling eligibility. It is a static estimate, not measured VRAM use or an allocation guarantee. AO, GI and SSR remain full-resolution under the current decisions; rationale is in [ReShade validation decisions](qa/integrations/reshade/docs/DECISIONS.md).

Runtime assets are in `Textures/EchelonFX/`: lens-dirt overlays, LUTs, noise, film-look and sprite textures. `LUTs/*.cube` are source LUTs; matching PNG slice panels are the default 8-bit atlas. The optional `EFX_LUT_DIRECT_CUBE` path reads cube data at float precision, requires ReShade 5.9+ and is unsupported on D3D9; it uses more texture memory.

## Generated catalogs and runtime assets

ReShade FX cannot enumerate files at runtime. `efx_catalog` regenerates both headers in `Catalogs/` from `Textures/EchelonFX/`; do not edit the generated headers manually.

- Every direct-child `LensDirt/*.png` is added to the Adaptive Lens selector. Mutating runs standardize dirt images to 1920×1080 first.
- Every direct-child `LUTs/*.cube` is parsed, added to the LUT selector and rendered as a matching `<stem>.png` slice-grid atlas.
- A PNG without a matching `.cube` is also cataloged when its dimensions match the supported slice-grid layout for a LUT size (2–65). A trailing `_<size>` suffix, when present, must match the inferred size. Other PNGs are retained and reported, not treated as LUTs.
- PNG-only profiles use the default 2D atlas path. The optional direct `.cube` path falls back to that atlas for those profiles.

`Textures/EchelonFX/` is the canonical runtime asset tree and is stored directly in every full backup and EchelonFX group backup. It contains the root textures and provenance sidecar, nine LensDirt PNGs, and nine LUT `.cube` sources with their nine generated PNG atlases. No secondary texture package is maintained. Manual ZIP extraction and `harness backup restore` therefore restore the same loose texture files.

A mutating `efx_catalog` run standardizes direct-child LensDirt PNGs through `efx_texresize`, regenerates the dirt and LUT selector headers, and generates or updates cube-derived LUT atlas panels. It expects `Textures/EchelonFX/LensDirt/` and `Textures/EchelonFX/LUTs/` to exist; if either is missing, restore the project from a backup rather than expecting the catalog tool to reconstruct assets. `--check` generates expected headers and cube panels in a scratch directory, verifies existing generated-panel hashes and does not modify the live asset tree.

## Validation

Run from the repository root:

```sh
python3 qa/integrations/reshade/scripts/audit-lighting-family.py --self-test
python3 qa/integrations/reshade/scripts/audit-lighting-family.py --root .
python3 qa/integrations/reshade/scripts/audit-cinematic-family.py --self-test
python3 qa/integrations/reshade/scripts/audit-cinematic-family.py --root .
python3 qa/integrations/reshade/scripts/echelonfx_validate.py --self-test
python3 qa/integrations/reshade/scripts/echelonfx_validate.py --root .
python3 qa/integrations/reshade/scripts/echelonfx_resource_audit.py --self-test
python3 qa/integrations/reshade/scripts/echelonfx_resource_audit.py --root . --width 1920 --height 1080 --check
qa/integrations/reshade/tools/harness/bin/harness validate EchelonFX
qa/integrations/reshade/tools/harness/bin/harness test EchelonFX
qa/integrations/reshade/tools/harness/bin/harness stress EchelonFX
qa/integrations/reshade/tools/harness/bin/harness benchmark EchelonFX
```

Static checks do not establish image quality or measured GPU cost. Visual regression needs external ReShade captures; runtime performance needs measurement on the target device. Resource estimates are not runtime VRAM measurements. The resource audit also covers 640×480 through 7681×4321 and 1×1/4×4 edge cases.

## Development rules

1. Register effects in `effect-catalog.json` (consumed by the EchelonFX validator) and `resource-policy.json` (consumed by the resource audit); document implementations, inputs and diagnostics in `EFFECT_CATALOG.md`. `efx_catalog` generates only the two `.fxh` selector headers; it does not generate or replace these three project documents.
2. Declare owned textures with format, dimensions, lifetime and pooling policy. Prefix shared resource names with `EFX_`.
3. Run catalog, resource and ReShade integration validation before promotion.
4. Verify provenance, licensing and attribution for third-party code.
5. ReShade lowers `for` loops to `while`; `continue` controlled by input inside `[unroll]` loops can fail downstream FXC (X3511). Use a positive guarded block; the source validator checks this rule.

## References

- [EFFECT_CATALOG.md](EFFECT_CATALOG.md) — complete technique and control reference.
- [effect-catalog.json](effect-catalog.json) — machine-readable effect/tool catalog.
- [resource-policy.json](resource-policy.json) — resource declarations and pooling policy.
- [ReShade validation decisions](qa/integrations/reshade/docs/DECISIONS.md) — accepted decisions and deferrals.
