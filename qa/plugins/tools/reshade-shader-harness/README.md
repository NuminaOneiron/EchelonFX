# ReShade Shader Harness

A zero-npm-dependency TypeScript CLI for validating ReShade FX groups before promotion to repository-root `Shaders/` and `Textures/`. It uses the vendored ReShade FX compiler, a nine-target compile matrix, dependency and static checks, regression goldens, stress permutations and performance estimates. Visual comparison uses external captures; shader execution is a separate optional CPU-lavapipe path.

The workflow is review-first: `promote` creates a review package; production files change only with `promote <group> --apply`.

## Requirements

- Bun, or Node.js 22.6+ with type stripping (the launcher configures Node's flag).
- Python 3.10+ for EchelonFX validation/resource scripts.
- A C++20 compiler only when rebuilding the vendored ReShade FX compiler. Prebuilt platform binaries are included when available.

## Quick start

```sh
qa/plugins/tools/reshade-shader-harness/tools/harness/bin/harness doctor
qa/plugins/tools/reshade-shader-harness/tools/harness/bin/harness selftest
qa/plugins/tools/reshade-shader-harness/tools/harness/bin/harness list
qa/plugins/tools/reshade-shader-harness/tools/harness/bin/harness validate EchelonFX
```

If the compiler is absent, build it with `qa/plugins/tools/reshade-shader-harness/tools/native/reshade-fxc/build.sh` (Linux) or `build.ps1` (Windows, MSVC developer environment).

## Common workflow

```sh
harness prepare <group>       # isolated working copy
harness validate <group>      # compile, dependencies and static gates
harness test <group>           # validation plus regression/performance checks
harness stress <group>         # runtime-define and environment permutations
harness benchmark <group>      # static cost model and baseline comparison
harness report <group>         # regenerate latest report
harness promote <group>        # review package; add --apply to integrate
```

Edit only `sandbox/working/<run>/` between runs. Use `--run-id` to reuse a sandbox. `harness clean --obsolete` prunes retained transient state; `harness clean --all` clears reports and generated artifacts as well.

## EchelonFX checks

```sh
python3 qa/plugins/tools/reshade-shader-harness/scripts/audit-echelonfx-ui.py --self-test
python3 qa/plugins/tools/reshade-shader-harness/scripts/audit-echelonfx-ui.py --root .
python3 qa/plugins/tools/reshade-shader-harness/scripts/echelonfx_validate.py --self-test
python3 qa/plugins/tools/reshade-shader-harness/scripts/audit-lighting-family.py --self-test
python3 qa/plugins/tools/reshade-shader-harness/scripts/audit-lighting-family.py
python3 qa/plugins/tools/reshade-shader-harness/scripts/audit-cinematic-family.py --self-test
python3 qa/plugins/tools/reshade-shader-harness/scripts/audit-cinematic-family.py
python3 qa/plugins/tools/reshade-shader-harness/scripts/audit-color-family.py --self-test
python3 qa/plugins/tools/reshade-shader-harness/scripts/audit-color-family.py
python3 qa/plugins/tools/reshade-shader-harness/scripts/audit-detail-family.py --self-test
python3 qa/plugins/tools/reshade-shader-harness/scripts/audit-detail-family.py
python3 qa/plugins/tools/reshade-shader-harness/scripts/echelonfx_resource_audit.py --self-test
python3 qa/plugins/tools/reshade-shader-harness/scripts/echelonfx_resource_audit.py --width 1920 --height 1080 --check
harness validate EchelonFX
harness test EchelonFX
harness stress EchelonFX
harness benchmark EchelonFX
```

The Detail-family audit pins Local Contrast, Sharpening, Clarity and Relief implementation ordering/ID maps, Global quality resolution, shared ring/gather ladders, neutral-strength bypasses, pooled CLAHE statistics and opacity-aware local Grain/Debanding scope. The unified EchelonFX UI audit reads the 21-effect contract in `qa/plugins/tools/reshade-shader-harness/config/echelonfx-ui-contracts.json` and verifies the live uniform declarations against their published category order, subgroup order, selected primary-control order and selector metadata. It is the single layout snapshot; intentional UI changes must update the manifest and source together. It also enforces the Virtual Lights contract that Shaft Intensity is the only per-light shaft activation control. EchelonFX validation checks deeper source/catalog contracts, implementation behavior and declared texture budgets. The Lighting-family audit pins lighting pass graphs, Framework override scope, USRR control publication, per-consumer contribution/normal/history contracts and resource lifetimes. The Cinematic-family audit pins cinematic technique graphs, implementation quality tiers, regional override scope, Adaptive Lens early-outs, temporal reuse and resource lifetimes. The Color-family audit pins Color technique pass graphs, Implementation selector-to-ID mappings, the Performance-to-Ultra/Global quality selector, effect-active Debanding & Dithering scope and HDR transient-versus-history resource lifetimes. It complements rather than replaces compiler, permutation, resource, regression and repository-wide hygiene checks. The shell and PowerShell local CI runners execute the UI, family, source and resource audits automatically. Resource audits are static estimates, not VRAM profilers.

### USRR scope

Volumetric Fog and Volumetric Dust consume the shared USRR configuration and maintain separate persistent histories. Their integration is a conservative screen-space contribution-reservoir approximation, not path-level ReSTIR: ReShade does not expose the renderer's candidate PDFs, complete material/path state or off-screen scene geometry. The volumetric layers use depth-compatible neighboring contributions and motion-validated history. Reservoir eligibility requires the resolved Normal blend mode and local Film Grain/Debanding overrides to be off; otherwise the current composite remains the output and history is invalidated.

Depth of Field intentionally does not consume USRR. Its fixed, depth-aware circle-of-confusion and aperture gathers are deterministic image-space filters rather than sparse stochastic radiance estimates with motion-reprojected candidates. Adding reservoir histories would increase persistent memory and introduce temporal state without a defined sampling domain.

Adaptive Lens intentionally does not consume USRR. Its light-shaft path already has a dedicated motion-reprojected temporal resolve with depth-edge confidence, velocity attenuation and neighborhood clamping. The dirt, vignette and flare paths are deterministic image-space filters rather than under-sampled volumetric radiance estimators. Adding a second reservoir would duplicate temporal state and could introduce ghosting or spread lens artifacts across pixels without a well-defined new candidate-sampling domain.

## Backups

`harness backup` creates a compact versioned ZIP. The default retains production shaders/textures, ReShade integration source/config/docs/fixtures/tests/native rebuild sources, active goldens and performance baselines. It excludes sandbox runs, generated artifacts/reports, scratch files, build intermediates and optional GPU runtime binaries. Use `harness backup --with-gpu` to include lavapipe, vkexec, glslang and SPIR-V tools for offline execution/cross-validation. `promote --apply` creates a full backup with the compact default profile. External captures under `sandbox/input/` and `artifacts/captures/` are not included; retain them separately. See [VERSIONING-AND-BACKUPS.md](docs/VERSIONING-AND-BACKUPS.md).

## Compile-time profiling and ReShade logs

ReShade compiles effect passes on worker threads. A log line's "in N s"
value is the wall time for that effect's compile job, not a sequential
contribution to the whole startup. When compile intervals overlap,
per-effect durations must not be summed to estimate total startup time.
ReShade's 64-bit runtime currently starts up to `hardware_concurrency() - 1`
effect-load workers (see [the upstream worker setup](https://github.com/crosire/reshade/blob/main/source/runtime.cpp#L3435-L3449)). On the first supplied log, the reconstructed successful-job intervals overlap by as many as 15 effects. This concurrency can increase CPU and memory contention, stretching the wall time of large effects and raising out-of-memory risk.

For detailed Windows D3D11 timing, the harness supports per-entry-point
compiler profiles:

~~~powershell
$env:HARNESS_PROFILE_ENTRY_POINTS = "1"
pwsh -NoProfile -ExecutionPolicy Bypass -File qa/plugins/tools/reshade-shader-harness/ci/run-local.ps1 -SkipSetup
~~~

The Windows CI validation already enables this flag and uploads
qa/plugins/tools/reshade-shader-harness/artifacts/compiler-output/**/entry-point-profiles/*.json. Profiles
are restricted to EchelonFX's d3d11-sm50 target to avoid generating duplicate
reports for unrelated effects and backend permutations. Use the per-entry-point
timings with each effect's durationMs, peak RSS and Windows peak commit to
distinguish one expensive entry point from many moderately expensive passes
or memory contention. See [COMPILER-PROFILING.md](docs/COMPILER-PROFILING.md) for how ReShade's worker count affects the log durations and how to separate per-entrypoint shader cost from parallel-load contention.

For shader source, prefer [loop] for variable or sampling-heavy loops whose
body calls large texture-sampling helpers. Keep [unroll] for small ALU-only
loops where fixed expansion is useful and safe. FXC may also attempt to
unroll loops that have no explicit attribute; Microsoft's HLSL documentation
describes [loop] as generating runtime flow control and [fastopt] as a
compile-time-saving alternative with less aggressive optimization. EchelonFX
uses explicit [loop] on high-fanout sampling paths so this decision is
deterministic. See Microsoft's HLSL loop attributes:
https://learn.microsoft.com/en-us/windows/win32/direct3dhlsl/dx-graphics-hlsl-for

## Validation boundaries

Compile/static gates do not render. Visual regression requires externally captured base/candidate images; GPU execution is a separate CPU-lavapipe check, not a physical-GPU test. On non-Windows builds, DXBC/DXIL are HLSL-codegen shims, not D3D bytecode. Performance and resource values are estimates unless separately measured. See [LIMITATIONS.md](docs/LIMITATIONS.md) for the current limitations index and complete chronological log.

## Documentation

See [docs/README.md](docs/README.md) for the complete documentation index. The main references are:

| Document | Focus |
|---|---|
| [USAGE.md](docs/USAGE.md) | Commands, options and output |
| [ARCHITECTURE.md](docs/ARCHITECTURE.md) | Compiler, pipeline and analysis design |
| [QUALITY-GATES.md](docs/QUALITY-GATES.md) | Required and optional gates |
| [API-COMPATIBILITY.md](docs/API-COMPATIBILITY.md) | Targets and backend limits |
| [GPU-RUNTIME.md](docs/GPU-RUNTIME.md) | Optional CPU-lavapipe execution |
| [LIMITATIONS.md](docs/LIMITATIONS.md) | Current index and chronological log |
| [DECISIONS.md](docs/DECISIONS.md) | ADR-style accepted decisions and deferrals |
| [CONFIG.md](docs/CONFIG.md) | Configuration reference |
| [PROMOTION.md](docs/PROMOTION.md) | Review and apply workflow |
| [CI.md](docs/CI.md) | Local and hosted CI |
| [SELF-TESTS.md](docs/SELF-TESTS.md) | Test suites and fixtures |
| [VERSIONING-AND-BACKUPS.md](docs/VERSIONING-AND-BACKUPS.md) | Archive contents, profiles and recovery |
| [THIRD-PARTY.md](docs/THIRD-PARTY.md) | Vendored components and licenses |

 
## QA-harness integration and migration

This tree is the complete tracked ReShade validation integration, ported from
the former repository-level directory. The internal layout is
intentionally retained so native build scripts, the compiler CLI, fixtures,
regression goldens, resource baselines, GPU executor and audit scripts preserve
their relative contracts.

The integration root is `qa/plugins/tools/reshade-shader-harness/`; the shader and texture
trees remain repository-level siblings reached through
`../../../Shaders` and `../../../Textures` in the migrated configuration.
Generated reports, logs, artifacts and sandbox inputs remain inside this
integration tree and are ignored by Git. Repository CI invokes these tools
through migrated paths; runtime workflows must not reference the former
top-level directory.

Migration inventory:
- `ci/`, `scripts/`: local CI, platform launchers, source audits, resource
  checks, GPU-chain runner and report verification.
- `config/`: compiler targets, warning allowlists, quality/performance gates,
  stress cases, UI contracts and asset-processing manifests.
- `tools/harness/`: ReShade compiler orchestration, analysis, reporting,
  backup, sandbox, profiling, self-tests and CLI.
- `tools/native/`, `tools/bin/`: native compiler, catalog, texture-resizer
  and Vulkan executor source/build systems plus tracked platform assets.
- `fixtures/`, `tests/regression/goldens/`, `reports/baselines/`: header
  harnesses, synthetic shader/texture/image fixtures, structural regression
  goldens and performance/resource baselines.
- `docs/`: operational, architecture, compatibility, GPU-validation and
  asset-inventory documentation.

The former top-level directory has been removed after source/destination
parity verification. `migration-manifest.json` records the original source
commit/tree and all 318 source-to-destination blob IDs. The managed
`migration-manifest-integrity` suite checks destination file hashes, sizes,
path mapping, migration counts, and absence of the old directory.
