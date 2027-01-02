# ReShade Shader Harness CI

This directory contains local launchers and a workflow mirror for the
ReShade/EchelonFX validation tool plugins. The active GitHub Actions workflows
are stored at the repository root in `.github/workflows/`; the mirror here is
review-only and must remain byte-identical to
`.github/workflows/shader-harness.yml`.

## Local shader-group runners

Run from the repository root (or any working directory; each script resolves
its own location):

```bash
bash qa/plugins/tools/reshade-shader-harness/ci/run-local.sh
bash qa/plugins/tools/reshade-shader-harness/ci/run-local.sh --quick
bash qa/plugins/tools/reshade-shader-harness/ci/run-local.sh --skip-setup
```

```powershell
pwsh -NoProfile -ExecutionPolicy Bypass -File qa/plugins/tools/reshade-shader-harness/ci/run-local.ps1
pwsh -NoProfile -ExecutionPolicy Bypass -File qa/plugins/tools/reshade-shader-harness/ci/run-local.ps1 -Quick
pwsh -NoProfile -ExecutionPolicy Bypass -File qa/plugins/tools/reshade-shader-harness/ci/run-local.ps1 -SkipSetup
```

Requirements are Bun or Node.js 22.6+, a C++20-capable compiler for building
the native ReShade FX compiler when no usable binary is staged, and the
repository-level `Shaders/` tree. The Windows native compiler build uses the
repository's MSVC environment setup script.

The local runners:

1. Prepare the compiler, then run the harness `doctor` and `selftest`
   unless setup is skipped.
2. Discover shader groups and compile each group against the configured target
   matrix, comparing results with `ci/known-baseline.json`.
3. Run the cross-effect texture collision check.
4. Run deterministic tree checks for provenance, freshness, warning trends,
   uniform defaults, technique graphs, array bounds and backend cross-validation.
5. Self-test and report include-hygiene, dead-function and duplicate-code
   scans. These source scans are candidate reports, not automatic deletions.
6. Run the UI-annotation diagnostic and capability-gated software-Vulkan
   smoke, timestamp-query and uniform-fuzz checks.

`--quick` restricts shader-group compilation to SweetFX, iMMERSE and qUINT;
it is not a full-repository validation and does not enforce the complete
expected-group inventory. `--skip-setup` requires an already built compiler
and a working runtime.

Exit codes: `0` = pass, `1` = validation failure or environment error,
`2` = usage error. Full logs and summaries are written under this plugin's
`artifacts/ci/` directory.

**Scope boundary:** The local runners do not run the EchelonFX family/UI
contract validators, catalog/texture asset pipeline, declared-resource budget
sweep, compiler-warning class analysis or performance analysis. Those checks
are owned by their dedicated plugins under `qa/plugins/tools/`.

## Managed QA plugins

The ReShade integration is plugin-native:

| Tool plugin | Responsibility |
| --- | --- |
| `reshade-shader-harness` | Compiler, shader-group compile/validation engine and regression framework |
| `reshade-asset-pipeline` | Catalogs, textures, generated atlases and unused-asset checks |
| `reshade-source-audits` | EchelonFX source, UI, family and resource contracts |
| `reshade-compiler-analysis` | Compiler diagnostics, numerical/portability/resource and control-flow audits |
| `reshade-gpu-validation` | Capability-gated Vulkan execution and backend validation |
| `reshade-performance-analysis` | Shader cost, register pressure and warning/compile trends |
| `reshade-visual-regression` | Integrated EchelonFX compile, regression-golden and stress run |

The tool plugins are configured as disabled in the generic managed verify to
avoid running long compiler/GPU campaigns on every QA invocation. Dedicated
workflows invoke them explicitly. First-class test plugins under
`qa/plugins/tests/` cover tool layout, command-adapter and harness behavior,
plus EchelonFX source/UI/family/requirements/resource/presentation contracts.

## Active GitHub Actions workflows

- **`.github/workflows/shader-harness.yml`** — standard cross-platform
  validation on `ubuntu-24.04` and `windows-2025`. It builds/stages native
  compiler and catalog tools, then invokes the asset-pipeline,
  shader-harness, source-audits, compiler-analysis and GPU-validation plugins.
- **`.github/workflows/echelonfx-deep-validation.yml`** — scheduled and manual
  EchelonFX compile/regression/stress validation on `ubuntu-24.04`, followed
  by compiler, source and performance analysis. It restores/saves a
  runner-scoped performance baseline and uploads reports/artifacts.
- **`.github/workflows/qa.yml`** — the universal managed QA verify on Linux
  and Windows, including the ReShade layout/adapter/harness tests and the
  EchelonFX contract/family tests.

The workflow mirror
`github-actions-shader-harness.yml` is review-only. Do not copy it into
`.github/workflows/` to "enable" CI; the active workflow already exists there.
When changing the active standard workflow, update the mirror in the same
commit and verify that both files are byte-identical.
