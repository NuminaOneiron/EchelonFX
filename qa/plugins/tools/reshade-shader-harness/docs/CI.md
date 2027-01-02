# Continuous integration

The ReShade/EchelonFX validation is split between the local shader-group
runner, the managed QA plugins and three repository-level GitHub Actions
workflows. Active workflows live in `.github/workflows/`; the
`ci/github-actions-shader-harness.yml` copy is a review mirror of the
standard shader workflow, not an activation template.

## Requirements and local runners

The local runners are:

- `ci/run-local.sh` — Linux/macOS.
- `ci/run-local.ps1` — Windows.

Invoke them from the repository root:

```bash
bash qa/plugins/tools/reshade-shader-harness/ci/run-local.sh [--quick] [--skip-setup]
```

```powershell
pwsh -NoProfile -ExecutionPolicy Bypass -File qa/plugins/tools/reshade-shader-harness/ci/run-local.ps1 [-Quick] [-SkipSetup]
```

They require Bun or Node.js 22.6+, the repository's `Shaders/` tree and a
C++20-capable compiler when the native ReShade FX compiler must be rebuilt.
The Windows compiler build initializes MSVC through
`tools/native/vs-env.ps1`.

The local runner prepares the compiler and runs `doctor`/ `selftest`, then
performs the shader-group compile matrix and known-baseline comparison,
cross-effect texture-collision check, deterministic source-tree checks,
source-hygiene candidate scans and capability-gated lavapipe smoke/timestamp/
uniform-fuzz checks. The `--quick` option restricts shader-group compilation
to SweetFX, iMMERSE and qUINT; it does not enforce full expected-group
coverage. `--skip-setup` requires an existing working compiler.

The local runners deliberately do **not** own EchelonFX family/UI validators,
catalog and texture checks, six-resolution declared-resource budgets,
compiler-warning classification or performance analysis. Those are separate
managed tool plugins, which prevents duplicate implementations of the same
contracts.

## Managed plugin architecture

All ReShade-specific tools are first-class `kind: "tool"` plugins under
`qa/plugins/tools/`. ReShade and EchelonFX contracts/self-tests are
`kind: "test"` plugins under `qa/plugins/tests/`. The generic QA verify
discovers and sequences the tests. The specialized tool plugins are disabled
in the generic verify by default and run explicitly in their dedicated
workflows.

| Plugin | Responsibility |
| --- | --- |
| `reshade-asset-pipeline` | Catalog, texture, atlas and unused-asset validation |
| `reshade-shader-harness` | Compiler, shader-group discovery, compile matrix and regression infrastructure |
| `reshade-source-audits` | EchelonFX source, UI, family and declared-resource contracts |
| `reshade-compiler-analysis` | Compiler-warning, numerical, portability, resource-graph and control-flow analysis |
| `reshade-gpu-validation` | Capability-gated Vulkan execution and backend validation |
| `reshade-performance-analysis` | Shader-cost, register-pressure, compiler-time and warning-trend analysis |
| `reshade-visual-regression` | Integrated EchelonFX compile/regression/stress tests and captured-image comparison |

The standard and deep workflows invoke these tool plugins directly; the deep
workflow also runs the explicit `reshade-harness-selftest` test plugin. The
complete `kind: "test"` plugin population is exercised by the universal
`qa.yml` workflow.

## GitHub Actions

### Standard cross-platform validation

`.github/workflows/shader-harness.yml` runs on `ubuntu-24.04` and
`windows-2025`. It sets up Bun, Node.js and Python; builds the native FX
compiler; builds/stages the EchelonFX catalog and texture tools; then invokes
the asset-pipeline, shader-harness, source-audits, compiler-analysis and
GPU-validation tool plugins. The standard workflow triggers for changes under
`qa/plugins/tools/reshade-shader-harness/`, `Shaders/`, `Textures/` and
`.github/workflows/`, and supports manual dispatch.

The workflow uploads reports, logs, compiler profiles and diagnostics on
completed runs. Artifact retention is configured in the workflow file; check
that file for the current retention period rather than relying on a copied
number in documentation.

### EchelonFX deep validation

`.github/workflows/echelonfx-deep-validation.yml` runs on the
`ubuntu-24.04` runner when relevant EchelonFX/harness files change, on a
daily schedule and by manual dispatch. It builds
the native compiler and native EchelonFX tools, verifies textures/catalogs,
restores the runner-scoped performance baseline and runs the
`reshade-harness-selftest` test plugin.

The `reshade-visual-regression` tool plugin invokes the harness regression
command for the EchelonFX group with stress enabled and compile concurrency
limited to two. The workflow then runs the dedicated compiler-analysis,
source-audits and performance-analysis plugins. A final aggregate step gates
the workflow on the integrated compile/regression/stress result and successful
analysis stages. Baseline refresh is a separate guarded operation, not an
automatic consequence of a changed report.

The workflow stores a new baseline cache entry only after the aggregate gate
passes and uploads the JSON/Markdown reports, compiler timings, diagnostics
and baseline artifact.

### Universal managed QA

`.github/workflows/qa.yml` runs `node qa/bin/cli.js verify` on
`ubuntu-24.04` and `windows-2025`. This is the generic harness validation:
it runs enabled tool plugins and the discovered test plugins, including
ReShade plugin-layout and command-adapter tests, the harness self-test, and
EchelonFX source/UI/family/requirements/resource/presentation contract tests.
The specialized ReShade tools remain disabled in this managed pass and are
covered by the standard and deep workflows above.

## Windows physical-GPU validation

The Windows matrix builds the native Vulkan executor and runs the
`reshade-gpu-validation` tool plugin. That plugin records a device-discovery
report and, when an NVIDIA/AMD physical Vulkan device is enumerated, runs
the full EchelonFX effect-group smoke followed by six technique-chain checks
on that device. A Windows runner
without a usable vendor Vulkan device records a capability skip; local
hardware acceptance can require one with
`run-windows-gpu-validation.ps1 -RequireHardware`. The Linux matrix continues
to use lavapipe for deterministic software-Vulkan validation.

## Timing, GPU and visual-validation boundaries

Compile `durationMs` is wall-clock time for compiler subprocesses, not GPU
frametime. The static shader-cost model and register-pressure reports are
estimates. A hosted CI runner is not a stable hardware benchmark appliance.

The software Vulkan path uses Mesa lavapipe on the CPU. A passing lavapipe
check proves software-backend execution, not physical-GPU behavior. Captured
visual regression requires externally supplied base/candidate image pairs;
without those images, the visual-tolerance gate is skipped rather than passed.
Real-application frametime and physical-GPU profiling still require external
captures or a dedicated machine with a capture path.

On non-Windows builds, DXBC/DXIL requests may use the documented HLSL codegen
shim instead of producing D3D bytecode. Reports and `harness doctor` expose
the actual backend provenance. See [LIMITATIONS.md](LIMITATIONS.md) and
[API-COMPATIBILITY.md](API-COMPATIBILITY.md).
