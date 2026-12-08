# Continuous integration

The executable CI definitions are `ci/run-local.sh`, `ci/run-local.ps1` and
`ci/github-actions-shader-harness.yml`. The workflow YAML is stored in this
folder; copy it to the repository's `.github/workflows/` directory to enable
GitHub Actions.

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
   uniform defaults, technique graph, array bounds and backend cross-validation)
   plus capability-gated lavapipe smoke/fuzz checks. The UI-annotation audit is
   informational, not a gate.

`--quick` limits the shader sweep to SweetFX, iMMERSE and qUINT. It does not
run the full missing-expected-group comparison. `--skip-setup` requires an
already-built compiler. CI summaries and per-group logs are written under
`artifacts/ci/`.

## GitHub Actions

The provided workflow runs on Ubuntu and Windows, builds the native compiler
(using MSVC on Windows), runs `selftest` and `doctor`, then executes the
baseline-aware local runner. Failure reports and logs are uploaded as workflow
artifacts. Its path filters cover `Harness/**`, `Shaders/**` and `Textures/**`
so shader or asset changes trigger validation as well as harness changes.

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
