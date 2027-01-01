# ReShade Integration CI

Continuous-integration glue for the ReShade shader test harness. Everything
here works from any directory — scripts resolve their own location.

## Files

| File | What it does |
|------|--------------|
| `scripts/setup.sh` | One-command environment setup (Linux/macOS): detects Bun or Node.js >= 22.6, builds the native ReShade FX compiler (`tools/native/reshade-fxc/build.sh`), runs `harness doctor` and `harness selftest`. `--skip-build` skips the C++ build when `tools/bin/reshade-fxc` already exists. |
| `scripts/setup.ps1` | Same for Windows (PowerShell 5.1+). Calls `tools/native/reshade-fxc/build.ps1`, which requires cl.exe (run from a Visual Studio Developer PowerShell). Uses `tools/harness/bin/harness.cmd`. |
| `ci/run-local.sh` | Local CI run (Linux/macOS): runs setup, then validates every group under `../../../Shaders` with `harness validate`, compares against `known-baseline.json`, prints a summary table. Flags: `--quick` (SweetFX, iMMERSE, qUINT only), `--skip-setup` (environment already prepared). Per-group logs go to `artifacts/ci/<group>.log`, summary to `artifacts/ci/summary.txt`. |
| `ci/run-local.ps1` | Windows equivalent (`-Quick`, `-SkipSetup`). |
| `scripts/audit-lighting-family.py`, `scripts/audit-cinematic-family.py`, `scripts/echelonfx_validate.py`, `scripts/echelonfx_resource_audit.py` | Python >= 3.10 standard-library source-contract audits for the Lighting and Cinematic families, EchelonFX source/catalog checks, LUT asset validation and declared-resource budgets. Both local CI runners execute both family-audit self-tests and full audits, validator self-tests and resource-budget checks at six resolutions from 640x480 through 7681x4321 before shader-group validation. |
| `scripts/audit-include-hygiene.ts`, `scripts/audit-shader-dead-functions.ts`, `scripts/audit-duplicate-code.ts` | Read-only TypeScript source-hygiene scans. Both local runners self-test these tools and run them against EchelonFX (`--group EchelonFX`) to report unused/duplicate includes, dead functions, duplicate logic/samplers and dead textures. Findings are candidate reports; nothing is deleted automatically. |
| `ci/known-baseline.json` | The recorded known-good set: `expectedPassingGroups` and `knownFailingGroups` (group -> reason). See policy below. |
| `ci/github-actions-shader-harness.yml` | GitHub Actions workflow (ubuntu-latest + windows-latest matrix). Not active until copied into place — see below. |

## Running local CI

Linux / macOS:

```bash
# full sweep (all groups; builds the native compiler on first run)
qa/integrations/reshade/scripts/setup.sh
qa/integrations/reshade/ci/run-local.sh

# fast check
qa/integrations/reshade/ci/run-local.sh --quick
```

Windows (from a VS Developer PowerShell for the native build):

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File qa\integrations\reshade\scripts\setup.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File qa\integrations\reshade\ci\run-local.ps1 -Quick
```

Exit codes: `0` = selftest passed and no regressions vs the baseline;
`1` = new failures / regressions / environment error; `2` = usage error.
The full local CI scripts additionally require Python >= 3.10 for EchelonFX manifest/source/resource checks. Both sweep launchers require Bun or Node.js >= 22.6 for the TypeScript tree and GPU gates; a missing runtime is a hard error, not a skipped validation set. The setup and sweep scripts also follow the harness exit-code convention
(`3` = environment missing, `4` = internal error) where applicable.

If `../../../Shaders` is absent (harness checked out alone), the CI run reduces to
the harness selftest, which already exercises the `MinimalValid` and
`BrokenKitchen` fixture groups end-to-end.

## Baseline comparison rules

- A group that fails and is **not** listed in `knownFailingGroups`
  → CI **fails** (regression).
- A group in `knownFailingGroups` that still fails → tolerated, reported as
  `FAIL (known: <reason>)`.
- A group in `knownFailingGroups` that now passes → informational note asking
  to update the baseline (not a failure).
- An `expectedPassingGroups` entry that disappears from the shader tree
  → CI **fails** (skipped in `--quick` mode).

## Baseline-update policy

Update `ci/known-baseline.json` **only** when:

1. a previously-failing group is fixed (move it from `knownFailingGroups` to
   `expectedPassingGroups`), or
2. a new group is added to the shader tree (add it to the appropriate list
   after verifying it locally with `ci/run-local.sh`), or
3. a group is removed/renamed (update both lists in the same change).

Do not loosen the baseline to make CI pass; a new failure means either a
shader regression or a harness/analyzer change, and should be investigated
first. The baseline file is the authority for expected-passing and known-failing groups; update it only after independently verifying an intentional source or baseline change.

## Enabling the GitHub Actions workflow

GitHub only reads workflows from `<repository-root>/.github/workflows/`, so
the file is kept here for review. To enable CI for the repository:

```bash
mkdir -p .github/workflows
cp qa/integrations/reshade/ci/github-actions-shader-harness.yml .github/workflows/shader-harness.yml
git add .github/workflows/shader-harness.yml
git commit -m "Enable shader-harness CI"
```

The workflow triggers on pushes/pull requests touching `qa/integrations/reshade/**`, `Shaders/**`
or `Textures/**`, and on manual dispatch (`workflow_dispatch`). Each matrix leg (ubuntu/windows):

1. checks out the **whole** repository (the harness validates `../../../Shaders`),
2. installs Bun (`oven-sh/setup-bun@v2`),
3. builds the native ReShade FX compiler (`build.sh` on ubuntu; on windows it
   loads the MSVC environment via `ilammy/msvc-dev-cmd@v1` then runs
   `build.ps1`),
4. runs `harness selftest` and `harness doctor`,
5. runs the full validation sweep (`ci/run-local.sh --skip-setup` /
   `ci/run-local.ps1 -SkipSetup`) with the same baseline rules as locally,
6. uploads `qa/integrations/reshade/reports/`, `qa/integrations/reshade/artifacts/logs/` and
   `qa/integrations/reshade/artifacts/ci/` as build artifacts when the job fails.

## Notes

- **Bun is recommended.** Node.js >= 22.6 is also supported. The launchers
  enable `--experimental-strip-types` on Node 22.6–22.17 and 23.0–23.5;
  stripping is enabled by default on Node 22.18+ and 23.6+. Suite/assertion
  totals are printed live by `harness selftest`.
- On Linux, DXBC/DXIL compile requests are validated through the HLSL backend
  (shim) — real DXBC/DXIL codegen needs Windows D3D APIs; `harness doctor`
  reports which backends are real vs shimmed on each platform.
