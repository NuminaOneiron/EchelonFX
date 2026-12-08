# ReShade Shader Harness

A zero-npm-dependency TypeScript CLI for validating ReShade FX groups before promotion to `../Shaders` and `../Textures`. It uses the vendored ReShade FX compiler, a nine-target compile matrix, dependency and static checks, regression goldens, stress permutations and performance estimates. Visual comparison uses external captures; shader execution is a separate optional CPU-lavapipe path.

The workflow is review-first: `promote` creates a review package; production files change only with `promote <group> --apply`.

## Requirements

- Bun, or Node.js 22.6+ with type stripping (the launcher configures Node's flag).
- Python 3.10+ for EchelonFX validation/resource scripts.
- A C++20 compiler only when rebuilding the vendored ReShade FX compiler. Prebuilt platform binaries are included when available.

## Quick start

```sh
Harness/tools/harness/bin/harness doctor
Harness/tools/harness/bin/harness selftest
Harness/tools/harness/bin/harness list
Harness/tools/harness/bin/harness validate EchelonFX
```

If the compiler is absent, build it with `Harness/tools/native/reshade-fxc/build.sh` (Linux) or `build.ps1` (Windows, MSVC developer environment).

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
python3 Harness/scripts/echelonfx_validate.py --self-test
python3 Harness/scripts/echelonfx_resource_audit.py --self-test
python3 Harness/scripts/echelonfx_resource_audit.py --width 1920 --height 1080 --check
harness validate EchelonFX
harness test EchelonFX
harness stress EchelonFX
harness benchmark EchelonFX
```

EchelonFX validation checks source/UI contracts, catalog freshness and declared texture budgets. Its resource audit is a static estimate, not a VRAM profiler.

## Backups

`harness backup` creates a compact versioned ZIP. The default retains production shaders/textures, Harness source/config/docs/fixtures/tests/native rebuild sources, active goldens and performance baselines. It excludes sandbox runs, generated artifacts/reports, scratch files, build intermediates and optional GPU runtime binaries. Use `harness backup --with-gpu` to include lavapipe, vkexec, glslang and SPIR-V tools for offline execution/cross-validation. `promote --apply` creates a full backup with the compact default profile. External captures under `sandbox/input/` and `artifacts/captures/` are not included; retain them separately. See [VERSIONING-AND-BACKUPS.md](docs/VERSIONING-AND-BACKUPS.md).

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
