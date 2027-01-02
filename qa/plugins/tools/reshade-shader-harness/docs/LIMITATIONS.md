# Honest Limitations

The harness follows one principle: **never claim capabilities that are not implemented.** Every report carries a limitations section; every unavailable gate reports `skipped`, never `pass`. This page summarizes current boundaries and deferred decisions. The complete dated audit trail is preserved, in order, at [Historical chronology](history/LIMITATIONS-CHRONOLOGY.md).

## Current index

**Known harness limitations**
- The `validate`/`test` gate pipeline compiles and analyzes shaders but does not render. Visual regression needs externally captured base/candidate pairs; CPU lavapipe execution is a separate software-runtime check, not a physical-GPU test. See [GPU runtime](GPU-RUNTIME.md).
- DXBC/DXIL are HLSL-codegen shims on non-Windows builds; they do not produce D3D bytecode. See [API compatibility](API-COMPATIBILITY.md).
- Performance figures are static call-graph/resource estimates unless external frametime samples are supplied; they are not measured frame times.
- JPEG/DDS inputs are dimension-probed, not pixel-decoded. Interlaced PNG is unsupported.
- Stress coverage defaults to the first eight effects in groups larger than eight unless `effectLimitByGroup` overrides it.

**Deferred design decisions**
- [ADR-004: half-resolution AO](DECISIONS.md#adr-004--ambient-occlusion-remains-full-resolution) — GTAO bilateral-upsample proposal; full-resolution estimator retained pending captures and device timings.
- [ADR-005: half-resolution GI](DECISIONS.md#adr-005--global-illumination-remains-full-resolution) — RTGI downsample/upsample proposal; retain full resolution pending contact-lighting quality and resource-cost evidence.
- [ADR-006: half-resolution SSR](DECISIONS.md#adr-006--screen-space-reflections-remain-full-resolution) — trace downsample/upsample proposal; retain full-resolution temporal targets and validate edge/reprojection behavior before any change.
- [ADR-001: Local Chroma fallback](DECISIONS.md#adr-001--local-chroma-fallback-owns-the-neutral-black-pixel-case) — neutral-white fallback; Dominant Chroma remains reserved for Color Adaptation.
- [ADR-002: Framework Motion Vectors](DECISIONS.md#adr-002--framework-motion-vectors-are-opt-in) — provider disabled by default; consumers opt in.
- [ADR-003: generated compile permutations](DECISIONS.md#adr-003--compile-time-quality-is-tested-independently-from-runtime-combos) — four `EFX_KERNEL_QUALITY` defines crossed with every EchelonFX Implementation choice and the local `Global` selector path.

**Chronological log**
- [Round: local Chroma fallback correctness and hardcoded-constant audit](history/LIMITATIONS-CHRONOLOGY.md#round-local-chroma-fallback-correctness-and-hardcoded-constant-audit)
- [Round: Chroma preset ghosting fix and Motion Vectors default](history/LIMITATIONS-CHRONOLOGY.md#round-chroma-preset-ghosting-fix-and-motion-vectors-default)
- [Round: per-file UI-contract audit, tooltip hygiene, validator UI-copy gate](history/LIMITATIONS-CHRONOLOGY.md#round-per-file-ui-contract-audit-tooltip-hygiene-validator-ui-copy-gate)
- [Round: cross-platform golden path normalization](history/LIMITATIONS-CHRONOLOGY.md#round-cross-platform-golden-path-normalization)
- [Round: hemisphere-convention fix, footprint-gated light march, dilated-ring adjudication](history/LIMITATIONS-CHRONOLOGY.md#round-hemisphere-convention-fix-footprint-gated-light-march-dilated-ring-adjudication)
- [Round: audit-backlog closure](history/LIMITATIONS-CHRONOLOGY.md#round-audit-backlog-closure-suspect-adjudications-dead-core-removal-duplicate-law-centralization-curated-enhancements)
- The complete dated/numbered log is preserved without rewriting historical entries in [LIMITATIONS-CHRONOLOGY.md](history/LIMITATIONS-CHRONOLOGY.md).

---

## Gate pipeline runs without a GPU; shader execution is sandboxed CPU

ReShade runtimes are Windows-only (they hook the game's graphics API and upload compiled shaders to the GPU); this project was built and verified on Linux. The **gate pipeline** (compile matrix, dependency resolution, static analysis, goldens, stress permutations) never renders: it is compilation-level (the real vendored ReShade FX compiler: preprocessor, parser, codegen) plus static analysis on source/preprocessed text — no rendering, no swap chain, no runtime uniform values, no draw calls. Shader **execution** is covered separately by the vendored lavapipe Vulkan runtime (`scripts/runtime-gpu.ts`, rounds 9-10 below and [docs/GPU-RUNTIME.md](GPU-RUNTIME.md)): real SPIR-V execution on CPU, not a GPU device, and outside the gate pipeline unless invoked explicitly.

## Backend shims

**DXBC/DXIL are shimmed to HLSL codegen on non-Windows platforms.** A `--dxbc`/`--dxil` request is validated through the real HLSL code generator: full FX-to-HLSL translation and semantic validation, but no D3D bytecode. The actual capability of each build is recorded per-build in `tools/bin/reshade-fxc.build.json` (`dxbc: shim-hlsl`, `dxil: shim-hlsl` on Linux; `real` on Windows when d3dcompiler/DXC are found by `build.ps1`). Every report and `harness doctor` surface this. The current target matrix exercises HLSL/GLSL/SPIR-V codegen; DXBC/DXIL binary generation is available to the native tool when built on Windows.

## Visual regression requires external captures

The harness cannot render a scene with and without your change. Visual validation compares **externally captured** image pairs (e.g. ReShade screenshots taken with the base and candidate shader versions) placed in `sandbox/input/<group>/`. Without captures, the `visual.tolerance` gate is **skipped** — it is never reported as passed, and the report says so. A skipped gate is not evidence of visual correctness.

## Image format limits

- **JPEG/DDS: header/dimension probes only** — no pixel decode. Texture sources in these formats validate (existence, dimensions for the perf footprint) but their pixels are never read; convert visual captures to PNG or BMP.
- **Interlaced PNGs are rejected** by the decoder (non-interlaced only; bit depths 1/2/4/8/16, color types 0/2/3/4/6 are supported).
- Decoders: PNG, BMP (24/32 bpp uncompressed), TGA (types 2 and 10 RLE, 24/32 bpp).

## Static analysis proves literal-domain hazards only

The numerics rules fire on **provable literal-domain** violations (division by a literal zero, `log` of a literal non-positive, `pow` with a literal negative base, ...). **Symbolic divide-by-zero/NaN risks cannot be proven statically** and are not flagged — `1.0 / x` with runtime-dependent `x` is never reported. Zero false positives by design, at the cost of missing latent runtime hazards.

## Performance metrics are a heuristic cost model

`benchmark` uses a static per-technique call-graph model (samples and texel fetches per pixel, ALU weight, loop/unroll counts, MRT bindings, redundant sample expressions, texture footprint from real image headers) — not measured GPU time. **Compute-shader costs are reported per-thread and are not folded into per-pixel metrics.** Measured timing can be ingested from external frametime CSVs (`sandbox/input/<group>/frametime.csv`, >= 10 samples). When both the perf baseline and the current run carry ingested frametime means, a regression beyond `externalTiming.framerateRegressionPercent` (default 5%) fails the `performance.thresholds` gate. The compute-pipeline advisory rules (`PERF-*`, `analyze/compute.ts`) share these static-analysis limits: group-shared sizes are computed only for known element types and pure-literal product dimensions (min-precision types are sized at 32 bits per component — the pinned compiler has no 16-bit codegen; comma-separated declarators are not legal ReShade FX, so single-declarator scanning is complete); barrier uniformity is not statically decidable, hence advisory severity.

## Stress caps

Stress runs all effects for groups with **<= 8 effect files**; for larger groups the default is the **first 8** effects (sorted order) per permutation. `effectLimitByGroup` in `config/stress-scenarios.json` can raise or lower that cap for specific groups. The default set currently contains **31 permutations**. Large groups without an override therefore get partial stress coverage — reported per scenario in the report.

**Version-range permutations and declared minimums:** effects with an intentional minimum-ReShade-version `#error` guard (e.g. potatoFX requires 5.1+, the lilium HDR shaders require 6.5+) correctly refuse to compile under older `reshade-version-range` permutations. The stress stage classifies these deterministically as expected skips (all errors are preprocessor `#error` version declarations AND the effect compiles cleanly at the default version); they are recorded in the report, never silently passed. Preprocessor `#error`/`#warning` diagnostics are parsed and structured (previously they appeared as opaque failures).

## Chronological record

The historical findings and hardening log is preserved in its original order in [LIMITATIONS-CHRONOLOGY.md](history/LIMITATIONS-CHRONOLOGY.md). This file is the current operational summary; the chronology is an immutable audit record.
