# Harness optimization roadmap

This page records implemented optimizations and remaining work. Performance claims are limited to measured workloads; compiler and static-analysis results remain the correctness authority.

## Implemented

- **Shared lexical index:** each preprocessed unit is tokenized once for the call families used by numerics, portability, compute, semantics, performance and FXC-compatibility checks. The index owns line starts and supports source-range queries, so function/loop analyzers reuse token hits instead of rescanning slices. Query-specific nested-call behavior is preserved; unused call families are not retained.
- **Analyzer hot paths:** allowlist candidates are bucketed by group/rule; function and loop spans use sorted indexes; repeated loop-gradient scans and full-file `split()` allocations are removed; storage-use lookup uses `indexOf`.
- **Adaptive compiler concurrency:** the scheduler reads cgroup/host memory headroom and estimates worker memory from p90 historical peak RSS (192 MiB conservative floor before measurements). Linux samples `/proc` (the latest run captured 181/189 short-lived compiler processes); Windows uses the optional native `harness-process-profiler.exe`, which records the child process's OS high-water working set and peak private commit charge. The Windows helper is implemented and wired into the build/CI path, but a completed Windows-native run remains unverified here. Missing samples retain the conservative estimate. `--concurrency` is always a hard ceiling. Local measurements live in `reports/metrics/compiler-memory.json` and are excluded from backups.
- **Lazy selector permutations:** only small case descriptors are queued; rewritten shader source is generated inside each bounded worker and removed after compilation.
- **Streaming ZIP64 backups:** files are read in bounded chunks; CRC and DEFLATE run as streams; one entry is spooled at a time; central-directory records spill to disk; ZIP64 is emitted when required. Restore iterates metadata and streams each entry to a temporary file before CRC/size verification and rename.
- **Lossless archive-size selection:** non-precompressed entries are tried with DEFLATE level 9 and stored verbatim when compression does not save bytes. Common already-compressed formats bypass redundant work. PNGs and numeric `.cube` LUTs compare per-file compression strategies and retain the smallest stream.
- **Specialized PNG compaction:** shipped EchelonFX PNGs are refiltered/recompressed without changing decoded samples. The optimizer checks CRCs, re-inflates candidates and verifies sample/metadata hashes. During Harness-managed catalog repair it restores supported source color chunks after native resizing, optimizes the resulting 8-bit non-interlaced IDAT stream, refreshes tracked manifest entries and regenerates catalog provenance. Standalone native tools use their own adaptive encoder; unsupported PNG variants are left untouched.
- **Phase-level analysis profile:** reports record sample count, total, mean, median, p90 and max duration for preprocessing, lexical indexing, parsing and individual analyzer/report phases. A 22-effect EchelonFX benchmark on 2026-12-07 measured 880.318 ms across profiled phases (informational; no cross-host threshold is imposed). Timings do not affect deterministic goldens or quality gates.
- **Duplicate tool removal:** Windows catalog/texture-standardizer copies under `qa/plugins/tools/reshade-shader-harness/tools/bin/win32-x64` are excluded because the canonical binaries ship in `Shaders/EchelonFX/Tools`. Linux binaries remain when no matching Linux EchelonFX binary exists; native sources stay in Harness.
- **Backup hygiene:** compiler-memory telemetry, report history/latest, artifacts, sandbox runs, caches, temporary files, obsolete snapshots and native intermediates are excluded. Active goldens, baselines, fixtures, required textures and rebuild sources remain.

### Analyzer phase sample (2026-12-07)

The final `harness validate EchelonFX --quiet` run processed 21 effects, passed 189/189 normal compiles and 682/682 generated permutations, reported zero compiler warnings, and produced 21 samples for each per-effect phase. Total instrumented phase time was **880.318 ms**. The figures below are one-host diagnostics, not regression thresholds.

| Phase | Samples | Total (ms) | Median (ms) | p90 (ms) | Max (ms) |
|---|---:|---:|---:|---:|---:|
| `analyze-compute` | 21 | 2.595 | 0.097 | 0.128 | 0.668 |
| `analyze-fxc-compat` | 21 | 123.637 | 4.580 | 10.721 | 17.876 |
| `analyze-numerics` | 21 | 22.869 | 0.726 | 2.112 | 3.760 |
| `analyze-performance-model` | 21 | 40.196 | 1.471 | 2.163 | 11.207 |
| `analyze-portability` | 21 | 8.900 | 0.355 | 0.502 | 1.793 |
| `analyze-semantics` | 21 | 26.326 | 0.743 | 1.204 | 11.460 |
| `finding-allowlist` | 1 | 0.170 | 0.170 | 0.170 | 0.170 |
| `finding-deduplication` | 1 | 0.079 | 0.079 | 0.079 | 0.079 |
| `lexical-index` | 21 | 94.028 | 3.066 | 8.257 | 18.795 |
| `parse-file-model` | 21 | 185.243 | 7.092 | 12.783 | 21.198 |
| `parse-module` | 21 | 104.590 | 3.984 | 8.338 | 10.605 |
| `preprocess-effect` | 21 | 238.942 | 10.450 | 15.603 | 24.351 |
| `texture-footprint` | 1 | 32.741 | 32.741 | 32.741 | 32.741 |

Run report: `reports/latest/EchelonFX.json` (runtime reports are excluded from compact backups).
## Remaining opportunities

| Priority | Opportunity | Safe next step |
|---|---|---|
| P1 | Native Windows profiler execution | The Windows CI workflow now builds/self-tests the MSVC helper, then exercises it during the full compiler sweep. Confirm a completed Windows CI run records peak RSS/commit samples; hosts that prohibit nested Job Objects intentionally use the direct-launch fallback and may have missing samples. |
| P2 | macOS native memory profiling | Add a platform-specific peak-RSS provider; retain the conservative worker estimate until representative samples exist. |
| P2 | Phase benchmark baselines | Collect repeated, same-host analyzer profiles over representative shader groups; store median/p90 comparison data separately from correctness goldens and avoid gating on noisy cross-host timings. |
| P2 | Broader PNG corpus | Expand optimizer support only with dedicated tests for interlacing, low bit depths, 16-bit samples and APNG; unsupported variants must continue to be copied unchanged. |
| P3 | Alternative archival format | Benchmark solid Zstandard/tar or content-addressed storage separately. Do not replace interoperable ZIP backups without a migration and restore-compatibility plan. |

## Guardrails

- Preserve CLI behavior, exit codes, report schemas, diagnostics, findings and active regression goldens unless an intentional contract change is documented.
- Keep user-requested concurrency as a ceiling; never assume the host has all reported free RAM available.
- Verify every archive by listing, CRC/size checks and an external ZIP reader where available. Preserve source bytes and executable modes.
- Do not remove active goldens, performance baselines, required textures, compiler dependencies or native rebuild sources to chase a smaller archive.
- GPU execution, visual captures and measured runtime timings are separate evidence from static compilation.
