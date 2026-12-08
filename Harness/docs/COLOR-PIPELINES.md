# Color Pipelines: sRGB, scRGB and HLG Coverage

How the harness handles the three back-buffer color pipelines ReShade shaders encounter in practice: **sRGB** (SDR), **scRGB** (linear, extended range) and **HDR10 with the Hybrid Log-Gamma (HLG) transfer**. Coverage exists in two places: compile-time scenario permutations (does the shader compile and specialize correctly per pipeline?) and the visual comparison engine (are captured renders compared in the correct linear-light space?). What is *not* covered — actual HDR pipeline rendering — is stated at the end.

## The three compile-time color space scenarios

`config/targets.json` defines three named scenarios; the stress scenario `color-space-permutations` re-runs the compile matrix under each. The triple is `(colorSpace, colorFormat, colorBitDepth)`, i.e. the values injected as `BUFFER_COLOR_SPACE`, `BUFFER_COLOR_FORMAT` and `BUFFER_COLOR_BIT_DEPTH`:

| Scenario | colorSpace | colorFormat | bitDepth | Meaning |
|---|---|---|---|---|
| `srgb` | 1 | 28 (`r8g8b8a8_unorm`) | 8 | sRGB (SDR, BT.709 primaries, sRGB transfer) |
| `scrgb` | 2 | 10 (`r16g16b16a16_float`) | 16 | scRGB (BT.709 primaries, linear transfer, extended range, FP16 encoding) |
| `hdr10-hlg` | 4 | 10 (`r16g16b16a16_float`) | 16 | Hybrid Log-Gamma (HDR, BT.2020 primaries, HLG transfer) |

The harness default scenario (`config/harness.config.json` `runtimeDefaults`) is `colorSpace=1`, `colorFormat=2` (`r32g32b32a32_float`), `colorBitDepth=8` at 800x600 — emulating a ReShade 6.5 runtime on D3D11 with an sRGB-class back buffer. Note that `BUFFER_COLOR_SPACE=3` (HDR10 PQ) exists in the runtime encoding but has no preset scenario; HLG is the representative HDR pipeline.

Because shaders branch on `BUFFER_COLOR_SPACE` (e.g. `#if BUFFER_COLOR_SPACE == 4` for HLG paths, scRGB linear handling, smolbbsoop-style color-space dispatch), compiling per scenario exercises every conditional color path in the effect code with the real preprocessor and compiler.

## Transfer function math (`tools/harness/src/color.ts`)

All functions follow the published standards; comparisons happen in **scene-linear light**.

### sRGB (IEC 61966-2-1)

```
srgbToLinear(v)   = v <= 0.04045  ?  v / 12.92  :  ((v + 0.055) / 1.055)^2.4
linearToSrgb(l)   = l <= 0.0031308 ?  l * 12.92  :  1.055 * l^(1/2.4) - 0.055
```

The knee thresholds correspond exactly (0.04045 / 12.92 = 0.0031308...), so the pair is continuous and a round trip is exact to double precision.

### HLG (ITU-R BT.2100)

Constants: `a = 0.17883277`, `b = 0.28466892` (= 1 - 4a), `c = 0.55991073` (= 0.5 - a*ln(4a)).

```
linearToHlg(E)    = E <= 1/12  ?  sqrt(3 * E)                     :  a * ln(12*E - b) + c
hlgToLinear(Rs)   = Rs <= 0.5  ?  Rs^2 / 3                        :  (exp((Rs - c)/a) + b) / 12
```

Negative inputs mirror (`f(-x) = -f(x)`), matching extended-range HLG handling, so out-of-range pixels compare sanely. The **system gamma of 1.2 at 1000 nits is intentionally not applied** — comparisons use scene-linear light, the same convention ReShade's HLG back-buffer handling uses when shaders convert to linear.

### scRGB (IEC 61966-2-2)

Identity-linear: `decodeToLinear(v, 'scrgb') = v`. scRGB shares sRGB/BT.709 primaries with a linear transfer and extended range (values outside [0,1] are legal; FP16 encoding). No decode step is needed or applied.

## Visual comparison in scene-linear light

`diff.ts` decodes both images (PNG/BMP/TGA, RGBA normalized to [0,1]), converts every channel to scene-linear light using the selected pipeline's transfer function (`--color-space srgb|scrgb|hlg`, default from config), and computes:

- **maxDelta** — maximum per-channel linear-light difference
- **meanAbsDelta** — mean absolute linear-light difference
- **PSNR** (dB) on linear-light values
- **percentOverTolerance** — fraction of channels exceeding the per-pixel tolerance

Tolerances (default, from `config/harness.config.json`): pixel tolerance 0.004, max-delta tolerance 0.02, PSNR floor 42 dB, percent-over-tolerance limit 0.1%. Failing comparisons write a heat-map diff image to `artifacts/diffs/<runId>/`.

Comparing in linear light matters: a 25/255 code-value perturbation in sRGB expands nonlinearly once decoded, and the same code difference means physically different light deltas in sRGB vs HLG pipelines. The diff engine is deterministic per pipeline — the self-test asserts a perturbed pair fails in all three pipelines.

## Self-test anchors

The `color` self-test suite pins the math to published values (see [SELF-TESTS.md](SELF-TESTS.md)):

- `srgbToLinear(0.5) = 0.21404114` (published sRGB value, tolerance 1e-7)
- sRGB knee anchor: `srgbToLinear(0.04045) = 0.04045 / 12.92`
- HLG knee anchors: `linearToHlg(1/12) = 0.5` and `hlgToLinear(0.5) = 1/12`
- **BT.2100 published table anchor: HLG OETF(0.5) = 0.87163027** (tolerance 1e-4)
- Round trips: `linearToSrgb(srgbToLinear(v)) == v` and `hlgToLinear(linearToHlg(v)) == v` for v in [0,1] at 0.05 steps (tolerance 1e-9)
- Negative mirroring: `hlgToLinear(-0.25) == -hlgToLinear(0.25)`

## What is honestly NOT covered

- **No actual HDR pipeline rendering.** The harness executes no shaders on any GPU; there is no swap chain, no HDR10 metadata, no display mapping. Shader-side color behavior is validated at the **compile and static level across color-space permutations only** (does each `BUFFER_COLOR_SPACE` conditional path preprocess, parse and codegen cleanly — plus the static numerics/portability/semantics rules).
- Visual color correctness depends entirely on **externally captured** base/candidate renders; without captures the visual dimension is skipped, never assumed passed.
- `BUFFER_COLOR_SPACE=3` (HDR10 PQ) has no preset scenario and no PQ transfer function in `color.ts`; PQ-branching shader code is exercised only insofar as the HLG/scRGB/sRGB permutations reach it (they do not).
- The HLG system gamma (1.2 at 1000 nits) is intentionally not applied; comparisons use scene-linear light only.
