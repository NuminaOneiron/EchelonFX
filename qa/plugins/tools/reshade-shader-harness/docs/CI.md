# Continuous integration

The executable local CI definitions are `ci/run-local.sh` and
`ci/run-local.ps1`. The active GitHub Actions workflows live in the repository
root under `.github/workflows/`. The matching `ci/github-actions-shader-harness.yml`
file is kept as the reviewable Harness-side mirror of the standard workflow;
keep it synchronized with `.github/workflows/shader-harness.yml`.

## Requirements

- Bun, or Node.js >= 22.6. The harness launcher selects Node's
  `--experimental-strip-types` flag on Node 22.6–22.17 and 23.0–23.5; it is
  enabled by default on Node 22.18+ and 23.6+.
- A C++20 compiler to build `reshade-fxc` when the native binary is absent.
- Python >= 3.10 and a C compiler for the EchelonFX catalog/source/resource checks.
- The sibling `Shaders/` and `Textures/` trees for production validation.

## Local runners

Run from any directory; paths resolve relative to the script:

```sh
ci/run-local.sh [--quick] [--skip-setup]
```

```powershell
ci/run-local.ps1 [-Quick] [-SkipSetup]
```

Both runners:

1. Run setup unless skipped: runtime check, native compiler build, `doctor`
   and `selftest`.
2. Check the EchelonFX catalog and source contract; run resource-budget checks
   at six configured resolutions, plus runtime-warning and return-path audits.
3. Discover shader groups and validate each group against
   `ci/known-baseline.json`. New failures or missing expected-passing groups
   fail the sweep; known failures are reported, and a known failure that now
   passes prompts a baseline update.
4. Run deterministic tree gates (provenance, freshness, warning trend,
   uniform defaults, technique graph, array bounds and backend cross-validation),
   plus the include-hygiene, shader dead-function and duplicate-code audit
   self-tests. These audit tools remain informational when run against the tree;
   only their deterministic self-test failures block CI.
5. Run capability-gated lavapipe smoke/fuzz checks. The UI-annotation audit is
   informational, not a gate.

`--quick` limits the shader sweep to SweetFX, iMMERSE and qUINT. It does not
run the full missing-expected-group comparison. `--skip-setup` requires an
already-built compiler. CI summaries and per-group logs are written under
`artifacts/ci/`.

## GitHub Actions

### Standard cross-platform validation

`.github/workflows/shader-harness.yml` runs the baseline-aware validation
pipeline on pinned `ubuntu-24.04` and `windows-2025` runner labels. It builds
the native ReShade FX compiler and the EchelonFX catalog/texture-resizer
companion pair (using MSVC on Windows), stages the catalog tools beside the
legacy paths used by `run-local.ps1`, runs `selftest` and `doctor`, then
executes the full local validation sweep. Changes under
`qa/plugins/tools/reshade-shader-harness/**`, `Shaders/**`, `Textures/**` or `.github/workflows/**` trigger
the workflow on pushes and pull requests.

The core Actions use Node 24-compatible releases: `actions/checkout@v7`,
`actions/setup-python@v7`, and `actions/upload-artifact@v7`. The deep workflow
uses `actions/cache@v6` for the persistent baseline. Windows native build
scripts initialize MSVC directly through `tools/native/vs-env.ps1`, so CI does
not need a separate Visual Studio environment action.

The workflow uploads reports and diagnostics on **every** completed run, not
only failures. In particular, the JSON reports preserve each compiler
invocation's `durationMs`, target, effect, scenario, exit status and available
memory measurements. The artifact also includes Markdown reports, structured
logs and CI summaries. Standard artifacts are retained for 30 days.

### EchelonFX deep validation and timing

`.github/workflows/echelonfx-deep-validation.yml` runs daily at 03:17 UTC and
can also be started manually. It runs on `ubuntu-24.04` to keep the performance
baseline within one runner family. It builds the native ReShade FX compiler and EchelonFX catalog/resizer pair,
runs the Harness self-tests and environment diagnostics, then executes the following
commands serially with a fixed compile concurrency of two. Each command is
allowed to finish and write its report even when a prior command fails; a final
aggregate gate then marks the job failed if benchmark, regression or stress
failed. This preserves diagnostics for all three stages without weakening
the exit-code gate.

1. `harness benchmark EchelonFX` — static shader-cost analysis and actual
   compiler-process wall-time measurements.
2. `harness test EchelonFX` — validation plus regression-golden and
   performance-baseline checks.
3. `harness stress EchelonFX` — the full scenario matrix. The checked-in
   `effectLimitByGroup.EchelonFX` override is `22`, so all 22 effects are
   included rather than the default eight-effect cap.

The Linux setup builds the native ReShade FX compiler and the EchelonFX
catalog/resizer pair directly. It deliberately does not invoke the optional
`vkexec` native build: hosted CPU-only validation must not fail because an
optional Vulkan device self-check is unavailable. The separate capability-
gated lavapipe smoke/fuzz gate remains part of the standard local runner.

The EchelonFX performance baseline is restored and saved through a
branch-scoped GitHub Actions cache keyed to the pinned Ubuntu runner family.
A copy of the baseline and the run's JSON/Markdown reports, structured logs
and metrics is uploaded as a 30-day artifact. The first run without a cached
baseline establishes it; later runs compare against the prior baseline.
Review baseline changes rather than automatically committing them to the
source branch.

### Timing and GPU boundaries

The per-compile `durationMs` values are measured wall-clock durations of
compiler subprocesses. They are useful for tracking compiler workload changes,
but hosted-runner load and hardware image updates still introduce noise. Pinning
the OS image label, keeping concurrency fixed and retaining the complete
reports makes comparisons more controlled; it does not make a shared hosted
runner a hardware benchmark appliance.

The Harness `benchmark` command's shader-cost model is static analysis, not
measured GPU execution time. The optional lavapipe smoke/fuzz stage executes
through a software Vulkan implementation on the CPU. Real GPU frametime
validation still requires externally captured samples in
`sandbox/input/EchelonFX/frametime.csv` (at least 10 samples for ingestion and
60 samples for the configured regression decision), or a future capture
integration. No self-hosted GPU job is configured because the repository does
not yet contain an automated real-application capture path.

## Validation boundaries

The standard compile/static pipeline does not execute shaders on a GPU. GPU
smoke and uniform-fuzz checks run only when the optional software-GPU runtime
is available. Visual validation requires externally captured image pairs;
without them the visual gate is skipped, not passed. Windows may build real
DXBC/DXIL backends when the required DirectX libraries are available; other
builds report the HLSL shim honestly. See [LIMITATIONS.md](LIMITATIONS.md) and
[API-COMPATIBILITY.md](API-COMPATIBILITY.md).

## Tool details

The EchelonFX validators and standalone audit tools are described in
[TOOLING-CONVENTIONS.md](TOOLING-CONVENTIONS.md); their asset classifications
and accepted findings are recorded in [ASSET-INVENTORY.md](ASSET-INVENTORY.md).
