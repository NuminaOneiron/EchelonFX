# Per-entry-point shader compiler profiling

The Harness can optionally record time at the individual shader-entry-point boundary instead of reporting only one aggregate duration for an effect file.

## ReShade effect-load concurrency

The upstream ReShade runtime currently loads effect files in parallel. Its 64-bit path
sets the worker count to
`min(effect_file_count, max(hardware_concurrency, 2) - 1)`; the 32-bit path
also applies a cap of four workers. See the upstream
[effect-loading worker setup](https://github.com/crosire/reshade/blob/main/source/runtime.cpp#L3435-L3449).

The pinned ReShade FX-to-HLSL emitter also matters: a source `[loop]` annotation
is emitted as `[fastopt]` for shader model 4.0 and newer, and as `[loop]` for
older shader models. The emitter is in
`qa/plugins/tools/reshade-shader-harness/tools/native/reshade-fxc/vendor/source/effect_codegen_hlsl.cpp`.
Microsoft documents that `[fastopt]` prevents unrolling and reduces compile
time at the cost of less aggressive optimization; it is therefore the intended
SM4+ compile-time guard for EchelonFX's sampling-heavy loops. See the
[HLSL loop-attribute reference](https://learn.microsoft.com/en-us/windows/win32/direct3dhlsl/dx-graphics-hlsl-for).

Avoid using D3DCompile's `/Od` / `D3DCOMPILE_SKIP_OPTIMIZATION` as a production
compile-time workaround. Microsoft documents it as a debugging option; it
skips optimization rather than reducing only pathological loop expansion.
Keep optimization enabled and control expansion at the loop source. See
[ D3DCOMPILE constants ](https://learn.microsoft.com/en-us/windows/win32/direct3dhlsl/d3dcompile-constants).

Consequently, a ReShade log's per-effect `in N s` duration is an overlapping
wall-time measurement, not a sequential slice of startup time. On a machine
with 16 logical processors and at least 16 effects to load, the current
64-bit policy can run 15 effect-load jobs concurrently. This raises CPU
contention and peak memory demand; the largest effects can become slower
while smaller effects are compiling beside them, and several large FXC jobs
can exhaust available commit even when each one succeeds alone.

When comparing logs, reconstruct each compile interval as
`[finish_timestamp - duration, finish_timestamp]` and inspect the peak
overlap. Do not sum per-effect durations to estimate total startup time.
For reproducible compiler-cost measurements, compare per-entry-point profiles
on the same machine and with a consistent worker load. To isolate intrinsic
shader cost, profile one expensive effect at a time; to investigate the
out-of-memory failures, compare a full parallel load against a deliberately
lower-concurrency ReShade runtime build. The worker policy belongs to ReShade,
not to EchelonFX shader source, so EchelonFX cannot cap it through an .fx
setting.


## Enable profiling

On Windows, run the normal Harness validation command with this environment variable set:

```powershell
$env:HARNESS_PROFILE_ENTRY_POINTS = "1"
bun tools/harness/bin/harness.ts validate EchelonFX --no-color
```

The standard Windows `shader-harness` CI job sets this variable for its validation sweep and uploads the resulting reports. Profiling is limited to EchelonFX's `d3d11-sm50` target so it does not produce reports for unrelated shader groups or every backend permutation.

Reports are written beneath:

```text
qa/plugins/tools/reshade-shader-harness/artifacts/compiler-output/<run-id>/entry-point-profiles/
```

Each effect report contains one record per compiled vertex, pixel, or compute entry point.

## Fields

| Field | Meaning |
|---|---|
| `assemblyWallMs` | Wall time for one backend entry-point assembly call, including HLSL emission and backend compilation |
| `d3dCompileMs` | Time spent inside the Windows `D3DCompile` call; this is the primary native DXBC compile measurement |
| `d3dDisassembleMs` | Time spent disassembling DXBC, only when assembly output was explicitly requested |
| `hlslBytes` | Generated HLSL size supplied to the DXBC compiler |
| `bytecodeBytes` | Generated DXBC size |
| `backendTimingAvailable` | True when the backend exposes the separate `D3DCompile` timing |

The portable Linux DXBC shim and non-DXBC backends do not expose the native `D3DCompile` timing. Their `assemblyWallMs` values measure their own entry-point assembly path and must not be compared with Windows DXBC compile timings.

## Interpretation

Compare reports from the same Windows runner class and compiler build. Rank entry points by `d3dCompileMs`, then compare HLSL size and bytecode size. This identifies whether the expensive work sits in one pixel shader or is spread across the effect.

This is a compiler diagnostic, not a GPU frame-time measurement or a guaranteed reproduction of every end-user ReShade runtime configuration. The Harness uses the same ReShade FX HLSL/DXBC generation path but supplies its own fixed runtime scenario. A matched real ReShade load log remains useful corroborating evidence.

The native compiler no longer calls `D3DDisassemble` during ordinary validation, since the validation path only needs the DXBC blob. Explicit `-Fc` output for a selected entry point still requests disassembly.
