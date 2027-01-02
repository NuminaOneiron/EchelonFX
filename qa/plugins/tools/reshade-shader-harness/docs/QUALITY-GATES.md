# Quality Gates

The 14 quality gates declared in `config/quality-gates.json`, evaluated at the end of every pipeline run and enforced by `harness promote`. A gate's status is one of:

| Status | Meaning |
|---|---|
| `pass` | The check ran and passed |
| `fail` | The check ran (or should have run) and failed |
| `skipped` | The check could not run, with an honest reason (e.g. no golden baseline yet, no capture pairs). Skipped is never reported as passed |
| `baseline-created` | First-run case: nothing to compare against, so a baseline was recorded. The next run validates against it |

Promotion is deliberately conservative: **any gate with status `fail` blocks promotion — required or not —** unless `--force` is used (which records every failed gate verbatim as a waiver in the package manifest). A **skipped gate never blocks promotion by itself** — skipped represents honestly-unavailable coverage and is surfaced prominently in the report — and `required: true` gates must be `pass` (or `baseline-created`) for an unforced promotion. This matches the enforced logic in `tools/harness/src/promote.ts` and the command-level contract in docs/PROMOTION.md.

## The gates

### `compile.requiredTargets` (required)

**Checks:** every target marked `required: true` in `config/targets.json` (`d3d11-sm50`, `d3d12-sm66`, `opengl-glsl`, `vulkan-spirv`) compiles cleanly — zero errors — for **every** effect file in the group, under the default runtime scenario.

**Fails when:** any compile run on a required target reports an error (or a nonzero compiler exit). The detail lists the failed target names; per-effect diagnostics are in the report's compile section and archived compiler output.

### `compile.informationalTargets` (not required)

**Checks:** the informational targets (`d3d9-sm30`, `d3d10-sm40`, `d3d11-sm41`, `d3d12-sm60`, `vulkan-glsl`) compile. Failures are **reported but do not gate**: modern packages legitimately require SM4+/compute features that D3D9/D3D10 cannot provide.

**`--strict` escalation:** with `--strict`, informational-target failures are folded into this gate's failure set and the gate fails. Without `--strict`, the gate passes with a detail listing the non-gating failures.

### `compile.noNewWarnings` (required)

**Checks:** the compile matrix produced no compiler warnings beyond the documented allowlist. Allowlist entries match by rule id `COMPILE-WARNING:<code>` or `COMPILE-WARNING:*` (see [CONFIG.md](CONFIG.md)).

**Fails when:** any unallowlisted warning was emitted by any compile run.

For EchelonFX, the source validator also pins warning-prone shader contracts: catalog sampling helpers use initialized single-return results (FXC X4000), AO's variable sample-count divisions use positive denominators (FXC X4008), and the bitmask GTAO wedge keeps its fixed 32-sector unroll and active-range guard (FXC X3557). These source checks complement the compile gate; they do not replace a real FXC/ReShade compile.

### `permutation.selectors` (required)

**Checks:** every `uniform int ..._Quality` and `..._Implementation` combo item compiles when used as the selector default. For EchelonFX, the gate also compiles every effect at `EFX_KERNEL_QUALITY=0` (Performance), `1` (Balanced), `2` (Quality) and `3` (Ultra), crossed independently with every `_Implementation` and `_RTImplementation` selector value (other Implementation selectors retain their shipped defaults); the local `_Quality` selector is set to `Global` when that item exists so the compile-time fallback is exercised. The same generated cases run on every selected EchelonFX compiler target using temporary same-directory source copies, which are deleted after each compile. Required targets gate by default; optional targets are still compiled and reported, and are escalated by `--strict`. Other shader groups retain the first required target. The lane is compile-only and does not claim GPU execution or visual correctness.

**Fails when:** a combo has fewer than two items, duplicate labels, an out-of-range default, a malformed quality selector, or any generated selector/define combination fails to compile. Skipped only when the pipeline command does not run the lane.

The EchelonFX requirements audit also pins each compatibility adapter that translates a user-facing Implementation order to legacy shader IDs. This catches an index-to-algorithm mismatch that compile permutations cannot detect: every selector value may compile successfully while dispatching the wrong implementation.

### `dependencies.resolved` (required)

**Checks:** inside the sandbox, every `#include` resolves to a file and every texture `source` annotation resolves to an image file (search paths mirror ReShade runtime semantics: the effect's own directory first, then recursive search paths; macro-expanded sources are resolved).

**Fails when:** any missing include or missing texture exists. The detail lists up to 10 unresolved items; the full list is in the report's dependencies section.

### `static.numerics` (required)

**Checks:** no **error-severity** numeric hazards beyond the allowlist. Rules: division/modulo by literal zero, `log`/`sqrt`/`asin`/`acos` domain violations on literals, `pow` with negative literal base, `normalize` of a literal zero vector, `rcp(0)`. (`NUMERIC-EXP-OVERFLOW`, `NUMERIC-EXP2-OVERFLOW` and `NUMERIC-LITERAL-FLOAT32-OVERFLOW` are warnings and do not fail this gate.)

**Fails when:** at least one non-allowlisted error-severity numerics finding exists. By design the rules only fire on provable literal-domain hazards, so a failure is always a genuine defect in the source (see the allowlist mechanism for intentional cases such as documented NaN generators).

### `static.portability` (required)

**Checks:** no portability violations (severity >= warning) that affect **required targets**. Findings carry a target list (e.g. `PORT-SM4-GATHER [affected targets: d3d9-sm30]`); only findings intersecting the required-target set count here. Informational findings (`PORT-MSAA-REQUIRED`, `PORT-STORAGE-OBJECT`, `PORT-CS-STORAGE-WRITE` at info severity) do not fail the gate.

**Fails when:** a warning/error portability finding affects a required target — for example `PORT-DISCARD-IN-COMPUTE` (all targets) or compute usage on a configuration where a required target lacks it. D3D9-only findings never fail this gate because `d3d9-sm30` is not required.

### `static.semantics` (required)

**Checks:** no semantic/structural defects on the preprocessed units: missing texture sources, invalid texture formats/sizes, 2D source-image size mismatches (informational: ReShade resizes the image to the declared dimensions at load, so a mismatch is a resize/stretch directive, not a defect), samplers without `Texture`, unknown sampler/pass states (vocabulary mirrors the vendored compiler exactly, including the `MinLOD`/`MaxMipLevel`, `MipLODBias`/`MipMapLodBias` and `SRGBTexture`/`SRGBReadEnable` alias pairs), invalid uniform `source` values, invalid `ui_type` values, inverted `ui_min`/`ui_max`, non-positive `ui_step`, combos without items, techniques without passes, passes without entry points, unused storage objects.

**Fails when:** at least one non-allowlisted error-severity semantics finding exists. Allowlisted findings are reported (marked `allowlisted`) but never fail gates — an allowlist entry is the documented, reviewed acceptance of a specific finding.

### Compute-pipeline advisory rules (informational)

`analyze/compute.ts` adds three deterministic, non-gating rules grounded in the
GPU performance research (`research/hlsl-gpu-performance-research.md`):

- `PERF-BARRIER-IN-LOOP` (warning) — group sync inside a loop reachable from a
  compute entry point (for/while/do-while bodies). Legal only when every loop
  trip count is group-uniform (barriers in diverging control flow are undefined
  per spec). All current sites are audited and allowlisted with reasons.
- `PERF-ATOMIC-IN-LOOP` (warning) — atomic RMW inside a loop; the research
  ladder (accumulate in registers → aggregate per group → single atomic)
  applies unless the algorithm needs per-iteration atomics. Audited sites are
  allowlisted.
- `PERF-GROUPSHARED-FOOTPRINT` (info) — groupshared byte total where types and
  dimensions are statically known; the 32 KiB D3D12 cap and the occupancy cost
  of LDS are the research context.

These rules never change gate outcomes; they surface compute-side GPU costs
that the static cost model cannot see.

### `coverage.headers` (required)

**Checks:** every header (`.fxh`/`.h`) under the group's own directory is reachable from the group's validated entry set — its production `.fx` effects plus the group's header-harness fixtures under `fixtures/header-harnesses/<Group>/` (see [HEADER-HARNESSES.md](HEADER-HARNESSES.md)). The `_root` pseudo-group owns only the headers directly in the shaders root. Documented exclusions for non-FX data files live in `config/harness.config.json` (`coverage.headerExclusions`).

**Fails when:** any header is unreachable, listing the uncovered paths — library headers without an in-tree consumer must have a harness fixture.

### `regression.goldens` (required)

**Checks:** the group's golden snapshot (effect file list; technique, uniform and texture name sets; key perf metrics) matches `tests/regression/goldens/<group>.json`.

**Semantics:** first run with no golden → `baseline-created` (recorded; re-run to validate against it). No golden and not a `test` command → `skipped` with the reason "No golden baseline present (run `harness test` to create one)". Any difference → `fail` with the specific diffs (e.g. `techniques changed: [...]`, `metric totalSamplesPerPixel: 21 -> 25`); the current snapshot is saved alongside for inspection (`<group>.last-run.json`). A stale snapshot is removed automatically when the goldens match again on a later `test` run, and `harness clean --all` clears all `*.last-run.json` snapshots (they are debugging artifacts, not goldens).

**Fails when:** any symbol or metric changed without a corresponding deliberate baseline update. This is what catches accidental technique/uniform/texture renames and silent pass-structure changes.

### `stress.scenarios` (required)

**Checks:** all stress scenarios in the selected set (default: all 7 scenario kinds, 31 permutations) pass on the required target set. **Honesty:** pipelines that do not run the stress stage (`validate`, `test`, `benchmark`) report this gate as `skipped`, never as passed. Workload cap: all effects for groups with <= 8 effect files, first 8 otherwise unless `effectLimitByGroup` overrides it. Permutations cover depth-input flags, sRGB/scRGB/HLG color spaces, resolution extremes (1x1 .. 7681x4321), ReShade versions 40800-60800, performance mode, permutation flag, and 5 repeat-compile stability runs.

**Expected version-guard skips:** an effect that failed a `reshade-version-range` permutation solely because of its own intentional minimum-ReShade-version `#error` guard (all errors are preprocessor `#error` diagnostics declaring a ReShade version requirement) while compiling cleanly at the default version is recorded as an **expected skip** in the scenario detail — a declared support floor behaving correctly, not a regression. Genuine compile errors at any version still fail the gate.

**Fails when:** any permutation produced a compile error. The detail lists the failing scenario names; the report lists the specific effect @ target @ scenario failures.

### `performance.thresholds` (required)

**Checks:** static performance metrics within the configured regression thresholds against the stored baseline (`reports/baselines/<group>.json`): `totalSamplesPerPixel` (+10% max), `totalPasses`/`totalTechniques` (0 absolute), `totalTextureFootprintBytes` (+10%), `estimatedAluWeight` (+15%), `redundantSampleExpressions` (0), plus total compile time (+50%). **Only regressions fail; improvements always pass** (recorded as `improved`).

**Semantics:** first run → `baseline-created`; no baseline and not benchmarking → `skipped` ("No performance baseline present"). A passing comparison refreshes the baseline (absorbing benign same-machine wall-clock drift); a failing comparison preserves it, so a persistent regression stays visible on every subsequent run until fixed or the baseline is deliberately re-recorded (delete `reports/baselines/<group>.json` and re-run). External frame-time data is optional. The benchmark discards the configured warm-up samples (default 10), requires the configured measured-sample minimum (default 60), then records mean/P99/FPS and the capture-policy identity. When baseline and current runs contain accepted means produced under the same policy version and identical sample settings, a regression above `externalTiming.framerateRegressionPercent` (default 5%) adds a failing comparison. Legacy or differently configured baselines are reported as non-comparable and are not used to fail the gate; the next accepted capture records a compatible baseline. P99 is retained for diagnostics but does not independently fail the gate. Missing or undersized captures do not produce an external-timing comparison.

### `visual.tolerance` (not required)

**Checks:** all supplied capture pairs compare within tolerance in scene-linear light for the selected color space (default tolerances from `config/harness.config.json`: pixel tolerance 0.004, max delta 0.02, PSNR floor 42 dB, percent-over-tolerance 0.1%).

**Semantics:** with no capture pairs in `sandbox/input/<group>/`, the gate is **`skipped`** — "No capture pairs supplied for this group (visual validation requires externally captured renders)". This is the honest behavior: absence of captures is not evidence of visual correctness. Because the gate is not required, a skip does not block promotion (the report and limitations section make the gap explicit).

**Fails when:** at least one pair exceeds tolerance (failing metrics and heat-map diff artifacts are produced). When configured, the clean-room perceptual-derivative mean/P99 metrics are evaluated alongside PSNR and linear-light delta metrics; they are not presented as an official FLIP implementation.

### `report.complete` (required)

**Checks:** a complete report — platform, tool versions and backend provenance, configuration snapshot, results, artifacts and a limitations section — was written for the run. In practice this only fails if report writing itself failed.

## `--strict` and `--force`

- **`--strict`** (pipeline commands) escalates informational-target failures for both the regular compile matrix (`compile.informationalTargets`) and generated EchelonFX selector/quality permutations (`permutation.selectors`). Unallowlisted warnings that would already fail `compile.noNewWarnings` remain failures. Use it when a group intends to support the full matrix.
- **`--force`** (promote only) allows building/applying a promotion package despite failed gates. Every failed gate is recorded verbatim as a **waiver** in the package `manifest.json` (`waiver: ["<gate>: <detail>", ...]`) and highlighted in `REVIEW.md`. Waivers are never silent.

## Promotion requirements

`harness promote` reads the latest report for the group and:

1. Refuses to promote (exit 1) if any gate has status `fail` and `--force` was not given — the error lists the failed gates.
2. With `--force`, records each failed gate as a waiver in the package.
3. Builds the review package (patch, manifest, REVIEW.md); `--apply` then applies the patch to the production tree after a `git apply --check` dry run, creating a `harness-backup/<timestamp>` branch first when in a git repository. See [PROMOTION.md](PROMOTION.md).
