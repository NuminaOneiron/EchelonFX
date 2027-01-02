# GPU runtime execution — capability, contract, and cloud options

The harness has two Vulkan execution paths: deterministic Mesa lavapipe
(llvmpipe) software execution for Linux CI, and native Vulkan physical-device
execution on Windows when a supported driver and GPU are present. Both paths
use the same `vkexec` executor, SPIR-V reflection and pass-verdict machinery.
Neither path replaces full ReShade-in-game visual and frame-time captures.

## 1. Software GPU execution (vendored, deterministic, offline)

| Layer | Software | Status |
|---|---|---|
| Vulkan → CPU | **Mesa lavapipe** (`tools/bin/lavapipe/libvulkan_lvp.so`) | VENDORED — execution works in this sandbox today |
| Execution host | `tools/bin/vkexec` (source `tools/native/vkexec/`) | VENDORED binary; rebuild with `tools/native/vkexec/build.sh` |
| Driver | `scripts/runtime-gpu.ts --smoke` | reflection, planning, execution, verdicts |
| OpenGL → CPU | Mesa llvmpipe (`libgl1-mesa-dri`) | available for a future GLSL-backend host |
| D3D9/10/11 → CPU | Wine + WARP / DXVK → lavapipe | not needed (the SPIR-V path covers execution) |

## 2. Windows native Vulkan hardware execution

On Windows, `runtime-gpu.ts --gpu native` uses the system
`%SystemRoot%\\System32\\vulkan-1.dll` and installed Vulkan ICDs. It never
loads the Linux lavapipe `.so`. The native `vkexec.exe` is rebuilt from
`tools/native/vkexec/vkexec.c` with the Windows build script before the
EchelonFX hardware workflow uses it.

The executor enumerates `VkPhysicalDeviceProperties`. Vendor classification
uses the Vulkan PCI `vendorID` first (NVIDIA `0x10DE`, AMD `0x1002`,
Intel `0x8086`), with device-name matching as a legacy fallback. Selection
prefers a discrete NVIDIA/AMD adapter, then an eligible integrated adapter.
CPU Vulkan devices are excluded from the required-hardware path. The selected
device index is passed to every pass execution.

Run the Windows capability report from the repository root:

```powershell
bun qa/plugins/tools/reshade-shader-harness/scripts/gpu-doctor.ts --json
```

Run the full EchelonFX hardware technique chains:

```powershell
pwsh -File .\qa\plugins\tools\reshade-shader-harness\scripts\run-windows-gpu-validation.ps1
```

The script rebuilds and self-checks `vkexec.exe`, inventories Windows display
adapters through CIM for diagnostics, then treats Vulkan physical-device
enumeration as authoritative. If no NVIDIA/AMD Vulkan device is available it
reports **SKIP** by default; use `-RequireHardware` (or set
`EFX_REQUIRE_PHYSICAL_GPU=1`) when missing hardware must fail the run. A
display-controller entry alone is not proof of Vulkan execution capability.

The Windows runner first executes the full EchelonFX effect-group smoke
on the selected physical device, then runs AO, GI, Reflections, Volumetric Fog,
Volumetric Dust and Virtual Lights technique-chain checks. Reports record the
selected vendor, adapter and index alongside per-pass verdicts and available
Vulkan device timestamps. These checks validate supported passes and resource
transitions; they do not render a complete game frame or establish in-game
image quality.

### How execution works (round 9)

1. `runtime-gpu.ts` preprocesses each effect with the vendored compiler
   (`-P`), parses the resolved module (textures, samplers, uniforms,
   techniques/passes), compiles each used entry point to SPIR-V
   (`--spirv --vulkan-semantics -Zi`) and reflects descriptors/entry
   interfaces from `spirv-dis` (names survive via `-Zi`).
2. The uniform cbuffer is packed from parsed defaults, matched by
   `OpMemberName`, honoring the compiler's own member offsets, HLSL
   scalar-splat semantics, `true`/`false`, and constant-expression
   initializers (`float3(16/255.0f, ...)`).
3. Deterministic synthetic inputs: a fixed gradient backbuffer/depth source
   and zero-filled effect textures (matching `ClearRenderTargets` defaults).
4. `vkexec` renders/dispatches every pass of every technique on llvmpipe
   (320×180 execution resolution; effect textures at their declared sizes)
   and emits deterministic pixel statistics (min/max/mean per channel,
   NaN/Inf counts, FNV-1a hash, all-zero flag).

### Verdict vocabulary (never fabricated)

| Verdict | Meaning |
|---|---|
| `PASS` | executed; no NaN/Inf; output not all-zero |
| `FLAG_BLACK` | executed; every pixel zero (legitimate for clamping passes on synthetic input) |
| `FLAG_NAN` | executed; NaN/Inf present — subclassified: `[unchained-input NaN]` (upstream RTs are zero-filled in pass-independent execution, or a documented exception) vs a clean NaN (CI failure) |
| `EXEC_TIMEOUT` | pass budget exhausted (llvmpipe CPU cost at default uniform parameters, e.g. a Radius-40 deband) — not a failure |
| `DECLINE` | unsupported feature with reason (custom-vertex-input VS, exotic formats, macro-generated entry names, or unsupported compute MRT) |
| `EXEC_FAIL` | compile/device error — CI failure |
| `SKIP` | no execution host (capability-gated; exit 0) |

### Battle-tested defects fixed during round 9 (kept as regression fixtures)

- One 41-binding descriptor-set layout reused across all three sets is
  spec-legal but corrupts llvmpipe's heap during pipeline compilation —
  fixed with three separate per-set layouts (one resource type per set,
  mirroring the compiler's scheme).
- UNORM16 statistics decoded as float16 bit patterns fabricated NaN flags —
  fixed with a per-format component-kind decoder.
- Scalar-splat defaults (`float3 X = 1.0;`) zero-padded instead of repeated,
  and constant-expression defaults (`16/255.0f`) zero-filled — both corrupted
  cbuffers (cLipse NaN, ExtendedLevels 0/0) — fixed with splat semantics and
  per-element expression evaluation.
- Undefined attachment channels (partial `SV_Target` writes, e.g. a `float2`
  output into rgba32f) are NaN-filled by llvmpipe — stats now mask to
  shader-written channels (`--valid-comps`).

### Scope and limitations (honest)

- Isolated-pass execution remains the default. With `--chain`, each technique
  runs in pass order; every named graphics output is read back and re-uploaded
  as a sampled input for later passes in that same technique. Missing or
  unsupported inputs remain explicitly zero-filled/classified.
- Graphics MRT supports up to eight attachments (subject to physical-device
  limits), with matching dimensions and per-target formats. Output ordering
  follows `RenderTarget`, `RenderTarget1`, etc. Compute passes currently
  publish one storage-image output; compute MRT is not implemented.
- `--chain` is a host-mediated validation path, not a single GPU-resident
  frame: pass invocations are separate vkexec processes, and each link incurs
  readback/re-upload. Per-pass Vulkan timestamps exclude that transfer and
  process overhead. It is useful for exercising estimator and reconstruction
  branches, not as a full-frame performance result.
- The dedicated chain runner defaults to lavapipe with one measured sample for
  CI correctness. For local profiling on a Vulkan-capable machine, run
  `RGPU_CHAIN_GPU=native RGPU_CHAIN_WIDTH=1920 RGPU_CHAIN_HEIGHT=1080 RGPU_CHAIN_FRAMES=4 RGPU_CHAIN_REPEAT=12 bash ci/run-echelonfx-gpu-chains.sh`
  from the Harness directory. For broader selector coverage, add
  `RGPU_CHAIN_IMPLEMENTATION_SWEEP=1` to run every primary AO/GI/Reflections/Dust
  implementation at Ultra quality, and/or `RGPU_CHAIN_RAYTRACING_SWEEP=1`
  to run each local
  AO/GI/Dust ray-tracing implementation at Ultra quality. Those sweeps are
  opt-in because they execute many complete technique chains; use a physical
  GPU for the ray-traced matrix. Reports include per-pass device-timestamp median/P95/min/max values when
  supported and per-technique sums of pass medians for diagnostic ranking.
  These device timings exclude host process launch and transfer overhead; they
  are not full-frame timing measurements.
  Each JSON report records its exact uniform overrides, device, and resolution.
- Chain-mode reports expose `chainedInputs`, `missingChainedInputs`, and
  `producedTargets` per pass. These distinguish a real prior-pass binding
  from a zero-filled fallback; isolated-pass reports do not include these
  fields. The Linux CI gate uses the report verifier on the complete AO, GI,
  Reflections and Volumetric Dust techniques (14, 12, 16 and 6 declared passes respectively),
  with timestamp metadata requested but not required to be supported by the
  selected software Vulkan queue. It runs as its own Linux workflow step
  before the broader source-family gate, so chain reports are retained even
  when an unrelated family audit subsequently fails. Use
  `ci/run-echelonfx-gpu-chains.sh` to reproduce the same targeted gate locally
  with Bun, Python 3 and the software Vulkan runtime installed.
- Custom vertex-input vertex shaders and geometry/tessellation still decline.
  Sampled source-backed DX10 `R8G8_UNORM` 3D DDS textures are supported with
  depth-aware image creation, upload and `VK_IMAGE_VIEW_TYPE_3D` descriptors;
  the current loader validates the FAST asset subset (single array layer,
  one mip level or no mip chain). Other 3D formats/containers, 3D storage
  images, 3D render targets and macro-generated entry-point names still
  decline with explicit reasons.
- Execution resolution is 320×180; effect textures execute at declared
  sizes. `--dump` writes each requested output in raw format; external
  captures are still required for visual-diff and full-frame validation.

## 2. Round-9 results (full-tree smoke, this sandbox)

- 1,190 technique passes executed across 233 technique-bearing effects
  (43 groups; EchelonFX excluded per the standing mandate): 863 PASS,
  200 FLAG_BLACK, 5 FLAG_NAN (all classified unchained-input), 23
  EXEC_TIMEOUT, 99 DECLINE, **0 EXEC_FAIL / clean-NAN**.
- CI gate (`--smoke --ci`): one representative pass per group + the
  driver's self-test suite (≈56 assertions, see the command list below),
  ~30s total, wired into `ci/run-local.sh` step 7b.

## 3. Remote / REST GPU services (the "send shaders to a GPU API" question)

There is **no first-class public REST API from GPU vendors for "compile
this HLSL/GLSL on a real GPU and tell me what happened"**. The realistic
options:

1. **Browser-automation cloud APIs** (BrowserStack, Sauce Labs, LambdaTest):
   their REST APIs run a URL in a cloud browser; a page that compiles your
   shader via WebGL executes it on the cloud browser's GPU (hardware or
   SwiftShader). WebGL needs GLSL — ReShade's GLSL backend output fits
   directly; a small driver page turns REST calls into compile results.
2. **GPU cloud VMs with API access** (AWS/GCP/Azure Spot, Paperspace,
   Vast.ai, Lambda): rent a VM image with mesa-vulkan-drivers preinstalled,
   run the SAME host adapter + `runtime-gpu.ts` there behind a tiny HTTP
   endpoint (a 50-line bun server wrapping the CLI). This is the
   highest-fidelity option (real Vulkan on real or software drivers) and
   reuses everything in this harness unchanged.
3. **Shadertoy / GLSL Sandbox**: no official compile API; scraping them is
   against their terms — not recommended.

Recommendation: keep execution local (vendored lavapipe) for determinism;
use option 2 only if real-hardware coverage is required.

## 4. What exists in the tree today

- `tools/bin/lavapipe/` — vendored Mesa lavapipe ICD + Vulkan C headers +
  Debian copyright (provenance: Debian 13, mesa 25.0.7-2).
- `tools/native/vkexec/` — the C execution host + `build.sh` (gcc, vendored
  headers, system `libvulkan.so.1` loader).
- `scripts/runtime-gpu.ts` — driver: `--smoke [--ci] [--group NAME]...
  [--effect SUBSTR] [--json] [--timestamps] [--repeat N] [--chain]`,
  `--fuzz [--ci] [--seed N] [--fuzz-vectors N] [--record-goldens]`,
  `--budget-ms N`, `--gpu native|software`, `--self-test`.
- `scripts/gpu-doctor.ts` — capability matrix (loader, ICDs incl.
  `VK_DRIVER_FILES`/`VK_ICD_FILENAMES` and the vendored bundle, Xvfb,
  static validators).
- `scripts/visual-diff.ts` — deterministic capture comparison
  (MAE/SSIM/aHash) for future golden frames.
- `scripts/backend-cross-validate.ts` — SPIR-V/GLSL emitted-code validation
  via the vendored spirv-val + glslang (static, always available).

## 5. Per-pass Vulkan device timestamps

For pass-level device timing, use `--timestamps --repeat N` with the smoke
driver on a Vulkan queue that reports non-zero timestamp support:

```sh
bun scripts/runtime-gpu.ts --smoke --group EchelonFX \
  --effect EchelonFX_AmbientOcclusion.fx \
  --gpu native --timestamps --repeat 12 --frames 4 \
  --width 1920 --height 1080 --json
```

Before using the new `--timestamps` option, rebuild the native executor from
the Harness directory so the executable accepts the timestamp switch:

```sh
# Linux
bash tools/native/vkexec/build.sh

# Windows PowerShell (Visual Studio developer environment required)
powershell -NoProfile -ExecutionPolicy Bypass -File tools/native/vkexec/build.ps1
```

Each pass result keeps two timing sources distinct:

- `timingsMs` is host wall-clock time around each `vkexec` process. It
  includes process/device/pipeline setup, queue submission, readback and host
  overhead. It is **not** GPU execution time.
- `gpuTimingsMs` contains Vulkan device timestamp-query durations around the
  draw or dispatch commands, in milliseconds. It excludes shader compilation,
  Vulkan-device/pipeline creation and attachment readback. It is emitted only
  when the selected queue supports timestamps and the query results are valid.

The initial execution is a warm-up. Hardware Vulkan and explicit repeated runs
perform an additional warm-up; these executions are excluded from both timing
arrays. Each measured repeat launches a fresh `vkexec` process. In default mode the
pass uses isolated synthetic inputs. In `--chain` mode, pass output files
from the preceding pass are uploaded by the next process; the chain therefore
exercises actual named pass-to-pass resources but is not a single command
stream or a full ReShade frame. Device timestamps still measure the individual
draw/dispatch workload and exclude upload, readback, relaunch and pipeline
setup. When a compute pass is batched with `--frames N`, explicit compute-stage
memory barriers order writes between dispatches; the reported per-dispatch
average includes those required barriers.

A queue with `timestampValidBits == 0`, query-pool creation failure, or
unavailable query results is reported as `gpuTimingAvailable: false`; no
device duration is fabricated. Software Vulkan implementations may also
provide timestamp queries, but those values describe the software device
implementation and must not be compared directly with hardware-GPU timings.

Use `--chain` to include named upstream render-target dependencies:
```sh
bun scripts/runtime-gpu.ts --smoke --group EchelonFX \
  --effect EchelonFX_AmbientOcclusion.fx \
  --gpu native --chain --timestamps --repeat 12 --json
```

The same mode can be used with
`EchelonFX_GlobalIllumination.fx` and
`EchelonFX_VolumetricDust.fx`. This is valuable for measuring each estimator
draw/dispatch with its actual pass inputs, but its per-pass GPU timestamps do
not include the readback/re-upload link cost and do not represent the full
ReShade frame. Use physical-device scene captures and external frame-time CSVs
for visual quality and end-to-end performance acceptance; see
`ECHELONFX-GPU-VALIDATION.md`.

## 6. Round 10: uniform-value fuzzing (tier-3 item 11) + quantized goldens (tier-3 item 10)

`--fuzz` re-executes passes with DETERMINISTIC uniform vectors instead of
parsed defaults, surfacing uniform-dependent failures that default-parameter
execution cannot see:

- Vector 0 = every uniform at its range floor (ui_min; combo ints at index 0;
  bools false), vector 1 = every ceiling (ui_max / last combo index / true),
  vector 2 = a crossed floor/ceiling alternation per uniform (deterministic,
  seed-independent; produces mixed-extremes configurations the first two
  vectors cannot - inverted slider pairs such as Custom Range near > far,
  and every override/selector group split across its extremes), vector 3 =
  seeded per-component draws inside each range, vector 4 = the selector-
  MIDDLE sweep (every combo at its middle valid index - middle
  implementations, Midground depth preset, middle blend modes and middle
  debug views - with all other uniforms at their floor; deterministic,
  seed-independent). Ranges come from
  the official annotations; unannotated floats fuzz inside a synthetic range
  extended to contain their default. ReShade `ui_items` NUL separators are
  honored (a comma-split battle-test defect overcounted items and widened
  combo ranges). Vectors 0-3 are a stable baseline: their overrides, seeds
  and golden keys must never change (quantized goldens are keyed per vector
  index); new modes append after vector 3.
- Seeds derive from FNV-1a over `effect#technique/pass|vector` XOR the base
  seed (`--seed`, default fixed) — every vector is reproducible.
- Verdict semantics match smoke; a NaN/Inf that appears ONLY under fuzzed
  uniforms is a real finding (no zero-filled inputs involved). CI fails on
  EXEC_FAIL, clean NaN, or golden drift.

### Vector-family coverage scope (honest)

What the families cover, dimension by dimension: the selector sweep executes
every Implementation / Quality / Depth Range / Debug / Debanding & Dithering
dispatch index at least once (a DIAGONAL sweep: one vector per index moves
every combo selector TOGETHER while the rest sit at their floor), the
selector-local variant repeats the sweep with every Override toggle forced ON,
the global-chain family binds the Framework's real published controls + motion
vectors into the consumers (global-resolved branches, the published-MV
temporal path and the usable-depth path), and the selector-pair family
executes one deterministic vector per (primary `EFX_<Effect>_Implementation`,
real quality tier) pair — the cross-selector configurations the diagonal
sweeps reach only by random-draw chance. The pair family derives its plan
purely from the module's declarations (family-stable golden keys; third-party
groups and single-implementation effects plan zero pair vectors), pairs each
implementation with the four REAL quality tiers (Performance/Balanced/
Quality/Ultra — Global resolves through the framework controls, a path the
global-chain family already executes), binds the hidden source annotations
healthy exactly like the global-chain consumer vectors (bufready_depth true
so the usable-depth path — and with it the actual trace dispatch — runs
instead of the documented missing-depth early-out; framecount 4 so a
frame-tagged history chain reads fresh), and sits at vector indices AFTER the
global-chain block. The crossed vector deterministically produces inverted
Custom Range pairs (near > far) and the ceiling vector produces the
equal-boundary zero-width band, so invalid-range handling executes
deterministically rather than by draw luck.

**Preset execution: vacuous by absence.** An earlier scope review flagged
"shipped presets are never executed" as a coverage gap; a full-tree audit
settled it: the project ships ZERO `.ini` preset files (none staged, none
shipped, no preset parser anywhere in the harness), so there are no preset
configurations to execute. "Expected preset behavior" therefore reduces to
default-configuration behavior, which IS covered: the defaults-shaped vector
executes every pass, the static goldens record every uniform's default, and
the source-contract validator checks each default against its annotated
range. If presets are ever shipped, the staged-`.ini` → uniform-vector family
(documented plan: one deterministic vector per preset, appended after the
selector-pair indices) is the designated extension point.

### Quantized render goldens (tier-3 item 10)

`--fuzz --record-goldens` writes `reports/runtime-gpu-goldens.json` with a
quantized record per (pass, vector): verdict, per-channel means rounded to
4 decimals, NaN/Inf presence, all-zero flag. Later full-scope runs compare
against it: verdict flips, NaN/Inf appearance, all-zero flips, and per-channel
mean drift beyond 0.02 are golden regressions. Goldens are scope-tagged
(`ci` vs `release`); a `--group`/`--effect` chunk run never compares and
`--record-goldens` refuses scoped runs (a partial baseline would clobber the
full one). Bitwise hashes are deliberately NOT compared (llvmpipe ISA/JIT
recompiles may perturb last-ulp results; the quantized invariants gate).

### Round-10 battle-test ledger (each defect found by fuzzing the fuzz tool, fixed, locked with self-test fixtures)

- **Int/uint/bool cbuffer members were packed as float32 bits** — the
  SPIR-V member type is now reflected (OpTypeInt width/signedness,
  OpTypeBool, vector/array chase) and `packUniformBlob` writes int32/uint32
  bit patterns. Impact: EVERY nonzero int uniform was corrupted since round
  9 (`Slope=2` reached shaders as 1073741824; SweetFX Vignette's
  `pow(distance, Slope * 0.5)` became pow(x, 5.4e8) → Inf at DEFAULTS, not
  just under fuzz). The fix also removed 3 EXEC_TIMEOUTs and turned CI-scope
  smoke from 29s to 10s (corrupt ints inflated loop counts).
- **The synthetic backbuffer was bound with a mismatched format** —
  `texture BackBufferTex : COLOR` defaults to rgba8, but the source file was
  written as raw float32 RGBA, so every sampled value was float-bits-as-
  unorm8 garbage. `syntheticSourceEncoded` now writes the gradient in the
  bound format's byte layout (unorm8/unorm16/float16/float32/uint32/sint32).
- vkexec `all_zero` only inspected channel 0 — a pass writing
  (0, 1, 0.25, 1) was misclassified FLAG_BLACK; now all valid channels must
  be zero.
- Chunked execution hardening: `--group` is now repeatable (it silently kept
  only the last value), `--budget-ms` bounds per-pass CPU cost for heavy
  sweeps, verdicts persist incrementally after EVERY pass (a killed run on a
  heavy RT effect keeps its completed passes), and goldens refuse scoped
  recording.

### Round-10 full-tree fuzz results (fixed toolchain, 43 groups, ~2,900 executions)

- 0 EXEC_FAIL tree-wide; every non-documented NaN/Inf carries its
  unchained-input classification; 3 uniform-driven NaN families adjudicated
  as DOCUMENTED (written evidence in `runtime-gpu.ts`): CShade cLipse
  color-grading log-domain math, FXShaders PiecewiseFilmicTonemap log-curve
  construction at coincident knots, GShade ExtendedLevels white==black
  collapse — all reachable only at non-default (legal-UI-extreme) parameter
  vectors, all default-clean, all requiring upstream design decisions to
  repair (documented declines, not gate failures).
- CI gate: `--fuzz --ci` (representative pass per group × 4 vectors:
  all-min, all-max, crossed, seeded random, ~40s)
  wired into `ci/run-local.sh` step 7b with a recorded scope-tagged golden
  baseline.
