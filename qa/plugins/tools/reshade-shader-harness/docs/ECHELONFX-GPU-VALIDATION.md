# EchelonFX real-device visual and frame-time validation

This protocol is for comparing a reviewed baseline build with a candidate build
on the same physical GPU. It complements the source, compile, stress and static
performance gates; it does not replace them.

## What the current harness can and cannot establish

- The normal compile, permutation and static-cost pipeline does not execute the
  complete effect stack on a GPU.
- Linux CI executes supported passes with Mesa lavapipe, a CPU software
  renderer. Windows can execute the same supported technique chains on an
  enumerated physical NVIDIA or AMD Vulkan device. The Windows runner rebuilds
  `vkexec.exe`, checks Vulkan vendor IDs, selects the device and records the
  adapter in its GPU report. If no supported physical device is available,
  default mode reports SKIP; strict mode fails.
- Technique-chain mode binds named prior-pass outputs but uses host
  readback/re-upload and a fresh executor process between passes. It validates
  pass execution and resource transitions, not a single GPU-resident frame.
  Device timestamps are per-pass diagnostics; they exclude process and
  readback/re-upload overhead and are not full ReShade frame-time benchmarks.
- Windows per-entry-point profiles measure HLSL/DXBC compiler work separately
  from native Vulkan pass execution. They are useful for shader-load
  regressions but are not GPU execution timings.
- Visual comparison and external frame-time ingestion require captures supplied
  from outside the harness. Without those inputs, the corresponding gates stay
  skipped; absence of captures is not evidence of visual equivalence.

## Windows hardware execution

Inspect display-adapter inventory and actual Vulkan devices:

```powershell
bun qa/plugins/tools/reshade-shader-harness/scripts/gpu-doctor.ts --json
```

Run the full EchelonFX effect-group smoke and six technique-chain checks on
NVIDIA/AMD hardware:

```powershell
pwsh -File .\qa\plugins\tools\reshade-shader-harness\scripts\run-windows-gpu-validation.ps1 -RequireHardware
```

Use strict mode on a developer workstation when physical-GPU validation is
required. On generic hosted Windows runners, leave strict mode off so absence
of a physical GPU is reported as SKIP rather than a false hardware pass or an
unrelated CI failure. The standard shader workflow runs the capability-gated
Windows path and uploads the discovery and chain reports.

## Test conditions to keep fixed

For every baseline/candidate pair, record and keep the same:

- GPU model, driver version, OS build, ReShade build and EchelonFX preset.
- Display/backbuffer dimensions, refresh rate, render scale and HDR/color-space
  mode.
- Scene, camera transform, depth availability, motion-vector source and all
  effect settings. Record the exact frame or simulation state used for each
  image pair.
- Capture tool and timing method, including whether VSync, frame caps, overlays
  and background capture are enabled.

Use the same hardware and driver for both builds. Close unrelated GPU workloads.
Warm up the scene and shader cache before measuring. Exclude loading, compilation
and menu interaction from frame-time samples. Capture multiple matched frames
for temporal effects; one still image cannot measure temporal shimmer,
ghosting or history instability.

A useful timing run is at least 1,000 measured frames after warm-up, repeated
five times for each build. Keep the raw per-frame values for every run; do not
compare only a rounded average. The harness records the mean and P99 after it
ingests a CSV after discarding 10 valid warm-up samples and retaining at least 60 measured samples.

## Visual capture inputs

Place externally captured images under:

`qa/plugins/tools/reshade-shader-harness/sandbox/input/EchelonFX/`

Auto-discovery pairs files sharing a stem:

```text
qa/plugins/tools/reshade-shader-harness/sandbox/input/EchelonFX/
  Scene01.base.png
  Scene01.candidate.png
  Scene01-frame0001.base.png
  Scene01-frame0001.candidate.png
  Scene01-frame0002.base.png
  Scene01-frame0002.candidate.png
```

PNG, BMP and TGA are supported. JPEG and DDS are not pixel-decoded by the
visual path. Use identical dimensions and matching scene/frame states. For
temporal effects, include multiple matched frames, not only a single still.

Alternatively, provide `pairs.json` in that directory:

```json
[
  { "base": "Scene01.base.png", "candidate": "Scene01.candidate.png" },
  {
    "base": "Scene01-frame0001.base.png",
    "candidate": "Scene01-frame0001.candidate.png",
    "colorSpace": "srgb"
  }
]
```

The harness compares supplied pairs in scene-linear light using the selected
color-space pipeline and thresholds in `qa/plugins/tools/reshade-shader-harness/config/harness.config.json`.
It records image metrics and writes heat-map difference images beneath
`qa/plugins/tools/reshade-shader-harness/artifacts/diffs/<runId>/`. Do not change tolerances just to make a
candidate pass; investigate the heat map and the affected effect before
considering a reviewed tolerance change.

## Pass profiling and technique resource chains with Vulkan timestamps

For supported passes, use the native Vulkan runtime's optional device timing
rather than interpreting the `timingsMs` process measurements as GPU time.
Rebuild `vkexec` first so the binary includes the timestamp-query support:

```sh
# Linux
bash tools/native/vkexec/build.sh

# Windows PowerShell (Visual Studio developer environment required)
powershell -NoProfile -ExecutionPolicy Bypass -File tools/native/vkexec/build.ps1
```

For example, from the Harness directory:

```sh
bun scripts/runtime-gpu.ts --smoke --group EchelonFX \
  --effect EchelonFX_AmbientOcclusion.fx \
  --gpu native --chain --timestamps --repeat 12 --frames 4 \
  --width 1920 --height 1080 --json
```

Replace the effect substring with
`EchelonFX_GlobalIllumination.fx`, `EchelonFX_Reflections.fx` or
`EchelonFX_VolumetricDust.fx` to profile those effects. The targeted chain
runner covers all four effects and pins their pass counts at 14, 12, 16 and 6.
The active estimator passes are AO pass 8, GI pass 4, Reflections pass 8 and
Dust pass 2. The JSON report
contains per-pass `gpuTimingsMs` when timestamp queries are supported, plus
`gpuTimingAvailable`, `gpuTimestampValidBits` and
`gpuTimestampPeriodNs`. `timingsMs` is retained for compatibility and means
host wall-clock duration of each `vkexec` process, not GPU execution time.

The device query brackets the command-buffer draw/dispatch workload. It
excludes shader compilation, Vulkan device/pipeline creation, source uploads
and attachment readback. Repeats use fresh executor processes; warm-up runs
are not included in the timing arrays. `--frames N` repeats the same draw or
dispatch N times inside each executor invocation; the timestamp sample is
divided by N to estimate mean per-draw cost. `--repeat N` supplies independent
samples for median/P95 reporting. Rank passes only within the same GPU, driver,
resolution, frame-batch size and toolchain configuration. Timestamp support is
queue-family-specific; unsupported or unavailable queries are reported
explicitly, never replaced with host wall-clock time.

Graphics MRT outputs are captured in declared target order. In `--chain`
mode, the executor reads each attachment back to a raw file and the next pass
uploads that file as the corresponding sampled resource. This exercises the
real named pass dependencies for AO/GI/Reflections estimators and Dust
reconstruction. Use `--width` and `--height` to match the target backbuffer;
defaults remain 320x180 for quick smoke testing.
It is deliberately a correctness/profiling bridge rather than a GPU-resident
frame: every link crosses the host and launches another executor process.
Consequently `gpuTimingsMs` includes only the individual shader workload;
it excludes the upload/readback/relaunch overhead. The `timingsMs` process
measurement includes that host-side cost for that pass invocation, but not a
single consolidated chain cost.

The Linux CI gate additionally runs full technique-chain smoke tests for
Ambient Occlusion, Global Illumination, Reflections and Volumetric Dust. The
verifier checks that every declared pass executes, every sampled dependency
produced by an earlier pass is actually bound (rather than zero-filled), named
outputs are published for downstream use, and timestamp availability is
reported honestly. The current pass-graph counts are pinned at 14, 12, 16 and 6
respectively; a technique-topology change must update those expectations.

The report includes per-pass median/P95/min/max timestamp samples and
per-technique sums of pass medians. Those sums are diagnostic rankings only:
they are not complete frame times and omit host transfer, process launch,
other effects, presentation and synchronization outside the measured draw.
This remains diagnostic pass-level profiling, not an end-to-end game frame-time
result. Use physical-device paired scene captures and external whole-frame
`frametime.csv` measurements described below for visual and frame-time
acceptance.

For the four-effect hardware profiling sweep on Linux:

```sh
RGPU_CHAIN_GPU=native \
RGPU_CHAIN_WIDTH=1920 RGPU_CHAIN_HEIGHT=1080 \
RGPU_CHAIN_FRAMES=4 RGPU_CHAIN_REPEAT=12 \
bash ci/run-echelonfx-gpu-chains.sh
```

Increase dimensions to the target display size only when VRAM capacity allows.
Set `RGPU_CHAIN_IMPLEMENTATION_SWEEP=1` to profile all primary AO, GI,
Reflections and Dust implementations at Ultra quality; this longer diagnostic
sweep is intentionally excluded from default CI.

## External frame-time inputs

Place a per-frame CSV at:

```text
qa/plugins/tools/reshade-shader-harness/sandbox/input/EchelonFX/frametime.csv
```

Use one frame time in milliseconds per line. A header and comment lines are
ignored. For example:

```csv
frame_ms
16.82
16.75
16.91
```

The parser uses the first field, accepts values in [0.01, 10000) ms and requires
at least 10 valid warm-up samples followed by 60 measured samples. The first
10 valid samples are discarded; the measured-sample count, mean frame time,
P99 and mean-derived FPS are then reported. The mean drives the configured
regression gate; P99 is retained for diagnosis but does not independently
fail the gate. An undersized file is ignored with a warning. Preserve separate files for baseline and candidate runs
outside the harness input directory, then copy the selected run's CSV into the
input directory before each benchmark. Do not concatenate repeated runs into a
single timing set unless that aggregation is intentional and documented.

For an external timing comparison, the performance baseline and current run
must both contain the ingested external timing metric. The benchmark compares
the mean frame time against the configured external regression threshold.
Retain the raw CSVs and the capture-condition manifest alongside the report so
that the numbers can be reproduced.

## Recommended acceptance order

1. Run the source-contract, UI, dependency, resource, required compile,
   selector/quality permutation and stress checks.
2. Run Windows entry-point profiling to identify compile-time regressions.
3. Capture matched baseline/candidate images and run visual comparison.
4. Capture frame-time samples on the same physical GPU and run the static +
   external benchmark.
5. Review source and report diffs. Only then consider accepting a visual,
   performance or regression-golden baseline change.

A regression-golden snapshot tracks effect/technique/uniform/texture structure
and static cost metrics. It is not a render golden. A structural snapshot
refresh must be reviewed separately from visual capture acceptance, and must
not be used to waive an unrelated failing source-contract audit.
