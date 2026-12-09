# Per-entry-point shader compiler profiling

The Harness can optionally record time at the individual shader-entry-point boundary instead of reporting only one aggregate duration for an effect file.

## Enable profiling

On Windows, run the normal Harness validation command with this environment variable set:

```powershell
$env:HARNESS_PROFILE_ENTRY_POINTS = "1"
bun tools/harness/bin/harness.ts validate EchelonFX --no-color
```

The standard Windows `shader-harness` CI job sets this variable for its validation sweep and uploads the resulting reports. Profiling is limited to EchelonFX's `d3d11-sm50` target so it does not produce reports for unrelated shader groups or every backend permutation.

Reports are written beneath:

```text
Harness/artifacts/compiler-output/<run-id>/entry-point-profiles/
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
