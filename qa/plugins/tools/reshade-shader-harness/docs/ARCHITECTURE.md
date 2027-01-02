# Harness Architecture

How the ReShade shader harness works: the two-layer toolchain, the pipeline stages, the analysis design philosophy, and the runtime-emulation encodings.

## Two-layer toolchain

```
┌────────────────────────────────────────────────────────────────────────────┐
│ TypeScript layer (tools/harness) — zero npm dependencies                   │
│ Bun or Node >= 22.6 (type stripping). Node built-ins only:                   │
│ fs, path, zlib, crypto, child_process, os.                                 │
│                                                                            │
│ cli → commands (pipeline) → sandbox / compile / analyze / diff / metrics   │
│        → gates → report → promote                                          │
└──────────────────────────────┬─────────────────────────────────────────────┘
                               │ spawns per compile
┌──────────────────────────────▼─────────────────────────────────────────────┐
│ Native layer (tools/native/reshade-fxc → tools/bin/reshade-fxc)            │
│ harness_fxc.cpp (extends upstream fxc.cpp) + vendored ReShade FX compiler  │
│ sources: crosire/reshade @ 7bf9de8 (BSD-3-Clause) + SPIRV-Headers subset   │
│                                                                            │
│ preprocessor → lexer → parser → symbol table → codegen                     │
│ (HLSL SM30-66 / GLSL OpenGL+Vulkan semantics / SPIR-V; DXBC/DXIL real on  │
│  Windows with d3dcompiler/DXC, shimmed to HLSL codegen elsewhere)          │
└────────────────────────────────────────────────────────────────────────────┘
```

### The native layer: vendored ReShade FX compiler

`tools/native/reshade-fxc/vendor/` contains an **unmodified, pinned subset** of [crosire/reshade](https://github.com/crosire/reshade) at commit `7bf9de8b33bcc76c3177007e65d73c72dd0f34c0` (BSD-3-Clause, (C) 2014 Patrick Mours and contributors) — the lexer, preprocessor, parser, symbol table, expression AST, module IR and the HLSL/GLSL/SPIR-V code generators, plus the SPIRV-Headers files needed by the SPIR-V backend. This is the **same compiler ReShade itself uses**, so a compile pass/fail here is the authoritative semantic verdict. Vendoring (rather than cloning at build time) gives deterministic, network-free builds and a comparable result baseline over time. See `vendor/README.md` and [THIRD-PARTY.md](THIRD-PARTY.md).

`src/harness_fxc.cpp` extends the upstream `fxc.cpp` command line tool with:

1. **Faithful runtime-emulation defines**, mirroring what `source/runtime.cpp` in ReShade injects before every effect compile: `__RESHADE__`, `__RESHADE_PERMUTATION__`, `__RESHADE_PERFORMANCE_MODE__`, `__VENDOR__`, `__DEVICE__`, `__RENDERER__`, `__APPLICATION__`, `BUFFER_WIDTH`/`BUFFER_HEIGHT`/`BUFFER_RCP_WIDTH`/`BUFFER_RCP_HEIGHT` (and friends), `BUFFER_COLOR_SPACE`, `BUFFER_COLOR_FORMAT`, `BUFFER_COLOR_BIT_DEPTH`, plus compatibility macros. Every value is controllable via dedicated flags (`--renderer`, `--vendor`, `--device`, `--application`, `--color-space`, `--color-format`, `--color-bit-depth`, `--reshade-version`, `--performance-mode`, `--permutation`, `--width`, `--height`).
2. **`-D` behaves exactly like user preprocessor definitions in the real runtime**: applied after the built-ins, and *unable to override them* (macro definition is first-wins in the ReShade preprocessor). This is why scenario control uses dedicated flags rather than `-D __RENDERER__=...`.
3. **`--validate` mode**: assembles **all** entry points in the module without writing output files. This matters because the SPIR-V and DXBC backends assemble per entry point; `--validate` auto-assembles every technique pass entry (vertex/pixel/compute) so a full-module pass/fail is possible in one invocation. The harness uses `--validate` for every compile.
4. **Exit codes 0/1/2** (success / usage / compile error) and machine-parseable MSVC-style diagnostics (`file(line,col): error: message`) on stderr. Known quirk: the preprocessor emits some errors twice; the TypeScript layer deduplicates them.
5. **Non-fatal parser diagnostics are never dropped**: reshadefx records some pass-validation issues (X3020 feedback loops) and conversion warnings (X3206) as messages that do *not* fail `parser::parse()`. The real runtime still surfaces them under "Successfully compiled ... with warnings" and they change runtime behavior, so the wrapper prints them on every path and exits 2 whenever any recorded diagnostic is error-severity. (This single fix surfaced 4 X3020 feedback loops, 38 X3206 implicit truncations and 4 X5000 DX9 warnings that the compiler had been silently swallowing.)
6. **`--dump-textures <file>`**: emits one TSV line per parsed texture with the scope-mangled unique name (`V__NS__name`), semantic, parser-const-folded width/height/depth/levels, the texture-format enum, and the `pooled`/`source` annotations. Consumed by `harness check-collisions` for the codebase-wide merge simulation — the authoritative alternative to text-scanning declarations, which cannot resolve constant expressions and mis-mangles namespaces.

`src/shim_dxbc_dxil.cpp` provides the honest Linux fallback: DXBC/DXIL requests are validated through the real HLSL code generator (full FX-to-HLSL translation and semantic validation, no D3D bytecode). Each build records what was actually built in `reshadefx.build.json` (copied next to the binary as `tools/bin/reshade-fxc.build.json`), e.g. on this machine: `hlsl: real, glsl: real, spirv: real, dxbc: shim-hlsl, dxil: shim-hlsl`. `harness doctor` and every report surface these backend provenances.

### The TypeScript layer

`tools/harness/src/` is a single zero-dependency TypeScript codebase (Node built-ins only) runnable on Bun or Node >= 22.6 via type stripping:

| Module | Responsibility |
|---|---|
| `cli.ts` | Argument parsing, exit code contract, `--json`, usage |
| `commands.ts` | Pipeline orchestration for validate/test/stress/benchmark; list/doctor/clean/report/promote |
| `config.ts` | Loading and resolving all six config files |
| `sandbox.ts` | Group discovery, sandbox preparation/loading, search paths |
| `deps.ts` | Include-closure BFS with macro-include fixpoint; texture source resolution with macro expansion |
| `compile.ts` | Target x scenario matrix runner, argv construction, diagnostic parsing/dedup and best-effort Linux child peak-RSS measurement |
| `fxlang.ts` | Resilient FX structural scanner (textures/samplers/storage/uniforms/techniques/passes/functions/includes), comment stripping preserving line structure, `#line` mapper, macro `#define` table |
| `analyze/` | Numerics, portability, semantics, compute, performance and FXC-compatibility analysis. One filtered lexical/line index is shared across analyzers; function/loop rules query source ranges instead of rescanning slices. Allowlist matching is bucketed. `crossEffect.ts` models runtime texture-name merging for `check-collisions`. |
| `color.ts` | sRGB/scRGB/HLG transfer functions (BT.2100) |
| `image.ts` | PNG (all bit depths/color types, non-interlaced), BMP, TGA decode/encode; JPEG/DDS header probes; `node:zlib` only |
| `diff.ts` | Scene-linear image comparison, PSNR/maxDelta/percent-over-tolerance, heat-map artifacts |
| `metrics.ts` | Perf metric assembly, baseline comparison, frametime CSV ingest |
| `gates.ts` | The 14 quality gates (see [QUALITY-GATES.md](QUALITY-GATES.md)) |
| `report.ts` | JSON (schema v1) + Markdown reports, history pruning, latest copies |
| `promote.ts` | LCS unified diff (overlapping-context hunks merged), promotion package, git-backed apply |
| `version.ts` | The `version-N` run marker: bump/sync/replace semantics and the `CodebaseBehindError` freshness contract |
| `backup.ts` | Async versioned full/group backups, retention, restore and freshness guard |
| `zip-stream.ts` | Bounded-memory streaming ZIP/ZIP64 creation, disk-backed central directory, streamed restore and CRC/size verification |
| `resources.ts` | Cgroup-aware compile concurrency planning and machine-local peak-RSS history |
| `zip.ts` | Small in-memory ZIP helper retained for focused unit tests |
| `selftest.ts` | Harness self-test suites; live suite/assertion counts are maintained in [SELF-TESTS.md](SELF-TESTS.md) |
| `platform.ts` | Honest environment detection (runtime, CPU, best-effort GPU, fxc backends) |
| `log.ts` | Console + JSONL structured logging |

## Pipeline stages

A pipeline command (`validate`, `test`, `stress`, `benchmark`) runs these stages in order:

1. **Sandbox isolation** — `prepare`: the group and its full dependency closure (includes, textures, presets) are copied to `sandbox/working/<runId>/`; a manifest records effects/includes/textures/presets and any missing entries. All subsequent stages operate on the sandbox only; production files are never read for mutation.
2. **Compile matrix** — every effect file x every selected target (default: all 9) is compiled with `reshade-fxc --validate` under the default runtime scenario (from `config/harness.config.json` `runtimeDefaults`). Runs use memory-aware concurrency (current memory headroom plus historical compiler p90 RSS) capped by `--concurrency` (default 8), with per-compile timeouts (`--timeout`, default 120 s). Diagnostics are parsed, deduplicated, normalized to sandbox-relative paths, and raw compiler output for failing runs is archived under `artifacts/compiler-output/<runId>/`.
2b. **Generated compile permutations** (`validate`, `test`) — every `uniform int ..._Quality`, `..._Implementation` and `..._RTImplementation` combo item is compiled as an independent default. For EchelonFX, this is extended with a generated quality matrix: each effect is compiled with `EFX_KERNEL_QUALITY=0..3` and every `_Implementation` and `_RTImplementation` selector value independently, with other Implementation selectors at their shipped defaults and its local Quality selector set to `Global` where available. The same cases run on every selected EchelonFX target. Required targets gate by default; optional targets are reported and become gating under `--strict`. Other shader groups retain the first required target. Each case is a temporary same-directory source copy; it is removed after compilation. This is a static compile gate, not GPU execution or visual validation. Radio-header subcategories and menu labels are not affected.
3. **Preprocessed-unit static analysis** — each effect is preprocessed (`-P`) once under the same scenario; the preprocessed unit is analyzed by the numerics, portability, semantics and perf analyzers. A `#line` mapper translates every finding location back to the **original source file and line** (the preprocessor emits `#line` directives). Findings are deduplicated across units (shared headers produce identical findings per unit) and filtered through the warnings allowlist.
4. **Goldens** (`test` only) — a snapshot of the group's symbol structure (techniques, uniforms, textures, effect list) plus key perf metrics is compared with `tests/regression/goldens/<group>.json`. First run records the baseline (`baseline-created`); any later unexplained difference fails the gate.
5. **Stress** (`stress` only) — the compile matrix is re-run across all scenario permutations (default set: 31) restricted to required targets and (for large groups) the first eight effects unless overridden by `effectLimitByGroup`. Each permutation is a full compile pass; failures are reported per scenario.
6. **Benchmarks** (`test`, `benchmark`) — the static perf model produces per-technique and total metrics; metrics are compared against `reports/baselines/<group>.json` using `config/perf-thresholds.json` (only regressions fail; improvements always pass). A passing comparison refreshes the baseline; a failing one preserves it so the regression stays visible until fixed or the baseline is deliberately re-recorded. External frametimes are ingested from `sandbox/input/<group>/frametime.csv` when present.
7. **Visual regression** (`test`, `benchmark`) — capture pairs from `sandbox/input/<group>/` (auto-discovered `X.base.png`/`X.candidate.png` or `pairs.json`) are compared in scene-linear light per color space with configured tolerances; failing pairs produce heat-map diffs in `artifacts/diffs/<runId>/`. No pairs → stage skipped, gate honestly `skipped`.
8. **Gates** — the 14 quality gates (see [QUALITY-GATES.md](QUALITY-GATES.md)) are evaluated from all collected results. A gate never reports `pass` for coverage that does not exist.
9. **Reports** — a schema-versioned JSON report plus Markdown rendering is written to `reports/history/<runId>/` and copied (not symlinked, for Windows portability) to `reports/latest/<group>.{json,md}`. History is pruned to `historyKeepRuns` (default 30) newest runs. Reports embed environment info (including backend provenance), config snapshot, input file hashes (sha256), all results, artifacts and a limitations section.

## Static analysis design philosophy

The analyzers are deliberately conservative; the rule is **only provable findings**:

- **The compiler is the authority for semantics.** Anything the vendored ReShade FX compiler accepts or rejects is reported from the compile matrix, not re-implemented. (The render-target existence check, for example, was deliberately dropped from the semantics analyzer because the compiler already catches it authoritatively.)
- **Numerics rules fire only on literal domains**: a division by a *literal* zero, `log` of a *literal* non-positive, `pow` with a *literal* negative base, `normalize` of an all-literal-zero vector, float32 literal overflow, etc. Symbolic hazards (`1.0 / x` where `x` might be zero at runtime) cannot be proven statically and are not flagged — zero false positives by design, at the cost of missing latent runtime hazards.
- **Macro-aware analysis happens where it is safe.** Raw-file scanning is used only where macro expansion cannot change the verdict; anything that inspects annotations, formats, sources, UI types or pass states runs on the **preprocessed unit**, where macro-parameterized declarations (`Width = BUFFER_WIDTH / 2`, macro-expanded `ui_type`, `#include MACRO_NAME`, macro pass states like `PASS1(...)`/`WRAPMODE(...)`) are already concrete. Locations are mapped back to the original files via `#line`.
- **Portability rules explain, compiles decide.** The per-target compile results remain the authoritative compatibility signal; portability findings add actionable, target-tagged explanations for *why* a target fails or where behavior differs per API.
- **The structural scanner never throws.** `fxlang.ts` resynchronizes on unknown syntax so analysis of real-world shader packages (adjacent string concatenation, `#if` inside annotations, macro-generated declarations) does not break the pipeline.

### Rule families

| Family | Rules |
|---|---|
| Numerics (error unless noted) | `NUMERIC-DIV-BY-LITERAL-ZERO`, `NUMERIC-MOD-BY-LITERAL-ZERO`, `NUMERIC-LOG-NONPOSITIVE`, `NUMERIC-SQRT-NEGATIVE`, `NUMERIC-INVERSE-TRIG-DOMAIN`, `NUMERIC-POW-NEGATIVE-BASE`, `NUMERIC-NORMALIZE-ZERO-VECTOR`, `NUMERIC-RCP-ZERO`, `NUMERIC-EXP-OVERFLOW` (warning), `NUMERIC-EXP2-OVERFLOW` (warning), `NUMERIC-LITERAL-FLOAT32-OVERFLOW` (warning) |
| Portability | `PORT-SM4-GATHER`, `PORT-SM4-FETCH`, `PORT-SM4-BITWISE`, `PORT-COMPUTE-PASS`, `PORT-STORAGE-OBJECT`, `PORT-DISCARD-IN-COMPUTE`, `PORT-MSAA-REQUIRED`, `PORT-CS-STORAGE-WRITE` |
| Semantics | `SEM-MISSING-TEXTURE-SOURCE`, `SEM-TEXTURE-SIZE-MISMATCH`, `SEM-INVALID-TEXTURE-FORMAT`, `SEM-INVALID-TEXTURE-SIZE`, `SEM-SAMPLER-WITHOUT-TEXTURE`, `SEM-UNKNOWN-SAMPLER-STATE`, `SEM-INVALID-UNIFORM-SOURCE`, `SEM-INVALID-UI-TYPE`, `SEM-UI-MIN-MAX-INVERTED`, `SEM-UI-STEP-NONPOSITIVE`, `SEM-COMBO-WITHOUT-ITEMS`, `SEM-TECHNIQUE-WITHOUT-PASS`, `SEM-UNKNOWN-PASS-STATE`, `SEM-PASS-WITHOUT-ENTRY-POINT`, `SEM-UNUSED-STORAGE` |
| Perf (advisory) | `PERF-REDUNDANT-SAMPLE` (warning), `PERF-BRANCH-IN-LOOP` (info) |

## The 14 quality gates

Declared in `config/quality-gates.json`, evaluated by `gates.ts` (details in [QUALITY-GATES.md](QUALITY-GATES.md)):

| Gate | Required |
|---|---|
| `compile.requiredTargets` | yes |
| `compile.informationalTargets` | no |
| `compile.noNewWarnings` | yes |
| `permutation.selectors` | yes |
| `dependencies.resolved` | yes |
| `static.numerics` | yes |
| `static.portability` | yes |
| `static.semantics` | yes |
| `coverage.headers` | yes |
| `regression.goldens` | yes |
| `stress.scenarios` | yes |
| `performance.thresholds` | yes |
| `visual.tolerance` | no |
| `report.complete` | yes |

Gate statuses: `pass`, `fail`, `skipped` (with reason), `baseline-created`.

## Runtime-emulation encodings

### Renderer IDs (`__RENDERER__`)

From the crosire/reshade source (`device_api` values and the runtime's `get_renderer_id` encodings):

| API | Encoding | Examples |
|---|---|---|
| Direct3D 9 | `0x9000` | d3d9-sm30 |
| Direct3D 10 | `0xa000` | d3d10-sm40 |
| Direct3D 11 | `0xb000` (+ feature-level bump for SM4.1: `0xb100`) | d3d11-sm50, d3d11-sm41 |
| Direct3D 12 | `0xc000` | d3d12-sm60, d3d12-sm66 |
| OpenGL | `0x10000 \| (major << 12) \| (minor << 8)` | OpenGL 4.6 = `0x14600` |
| Vulkan | `0x20000 \| VK_API_VERSION` | Vulkan 1.3 = `0x20000 \| 0x403000` = `0x423000` |

### Color spaces (`BUFFER_COLOR_SPACE`)

| Value | Meaning |
|---|---|
| 0 | Unknown |
| 1 | sRGB (SDR, BT.709 primaries, sRGB transfer) |
| 2 | scRGB (linear, BT.709 primaries, extended range) |
| 3 | HDR10 (PQ, BT.2020 primaries) |
| 4 | HDR10 (HLG, BT.2020 primaries) |

Back-buffer format values (`BUFFER_COLOR_FORMAT`) follow `reshade_api_format.hpp`: `r32g32b32a32_float = 2` (harness default), `r16g16b16a16_float = 10` (scRGB/HDR10 scenarios), `r8g8b8a8_unorm = 28` (sRGB scenario), `b8g8r8a8_unorm = 87`. Bit depth (`BUFFER_COLOR_BIT_DEPTH`) is 8 for sRGB, 16 for scRGB/HDR10 scenarios. See [COLOR-PIPELINES.md](COLOR-PIPELINES.md).

## Report schema (JSON, version 2)

`reports/latest/<group>.json` (`ReportRun` in `types.ts`): `schemaVersion`, `runId`, `command`, `group`, `startedAt`/`finishedAt`, `environment` (OS, runtime, CPU, GPU-info, fxc version + backend provenance, honest notes), `configSnapshot`, `inputs` (path + sha256 per effect/include), `compile` (per-run records: target, effect, scenario, ok, exit code, duration, diagnostics, backend; plus required/informational target failures and warnings), `dependencies` (missing includes/textures, copied file count), `static` (findings with rule/severity/category/location/snippet/contextHash/allowlisted flag, allowlisted count), `perf` (per-technique and total metrics), `stress` (per-scenario results with failure lists), `visual` (or null), `gates` (14 results), `analysisProfile` (informational per-phase sample count, total, mean, median, p90 and max duration), `overall` (`pass`/`fail`/`baseline-created`), `limitations` (environment-specific), `artifacts` (log, compiler output, preprocessed directories).
