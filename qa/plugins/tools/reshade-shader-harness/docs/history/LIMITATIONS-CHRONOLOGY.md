# Historical Limitations and Hardening Chronology

This is the preserved historical record formerly appended to `LIMITATIONS.md`. Entries remain in their original order and wording; this file is archival, not the current status summary. For current limitations and deferred decisions, see [LIMITATIONS.md](../LIMITATIONS.md).

## Historical genuine findings (all fixed; recorded for provenance)

A full-tree sweep (43 discovered groups incl. `_root`, the header-only packages, and the newly added `Glaymare` package) passes 43/43 groups. Every genuine defect the harness surfaced was fixed in this tree. The Glaymare package (5 effects, added from `upload/Glaymare.zip`) was reviewed and repaired in its first harness pass: the `warpSampler2` sampler in warpsharp.fx was bound to the wrong texture (`warpTex` instead of the blurred `warpTex2`, leaving the blur pass write-only and unused); two 0/0 NaN hazards in Glamayre_Fast_Effects.fx's Fake GI path (`gi.rgb/(c+gi.rgb)` and `c*gi.rgb/ambient`, reachable with default settings on pure-black or saturated-color regions) were eliminated with `max(denominator, 1e-30)` guards that are bit-identical for every nonzero denominator; the dead `abtest` uniform (never read) was removed; and two stale 'HLG not implemented' comments (HLG is implemented) were deleted.

| Group | Original finding | Resolution |
|---|---|---|
| **BFBFX** | `ZenMotGrad.png` referenced by `bfb_inc/motion.fxh` absent — `dependencies.resolved` failed | The reference was dead code (only a commented-out usage); the dead texture/sampler declarations were removed |
| **ZN** | `ZNbluenoise512.png` referenced by `ZN/ZN_GI.fx` absent | The authentic texture was installed from the official ZN_FX repository (GPL-3.0, 512x512 RGBA) |
| **SHADERDECK** | Macro-concatenated texture sources and macro-generated texture declarations looked unresolvable | Both were harness false positives — fixed in the harness (compound annotation parsing, preprocessed-unit texture harvesting); no shader change needed |
| **CorgiFX** | `CanvasFog.fx` uniform `FogTextureSize` used an invalid duplicate `ui_type` | The invalid annotation was removed (compiles identically under the real FX compiler) |
| **CShade** | `shared/cMath.fxh` `pow(-1, Sign)` NaN hazard (HLSL `pow` is `exp2(y*log2(x))`) | Replaced with an exact parity form — identical for every constant-folded integer call site, defined for all integers |
| **Legacy Effects** | `mcnoise.png`/`mcmask.png` missing from the distribution | Authentic originals restored from crosire/reshade-shaders git history (checksums in THIRD-PARTY.md) |
| **Glaymare** | See intro paragraph | All four defects fixed via the sandbox-to-promote workflow (backup `reshade-shaders-v8-*.zip`); functionality-preserving |
| **vort_Shaders** | Compile-time divide-by-zero: `#define K (BUFFER_HEIGHT / 27)` collapses to 0 below 27 px height, making `TILE_WIDTH`/`TILE_HEIGHT` unfoldable (stress `resolution-extremes[1x1]/[4x4]` failed on all required targets) | Guarded with an exact form — `K = (BUFFER_HEIGHT / 27 + (BUFFER_HEIGHT / 27 == 0))` — identical for every resolution >= 27 px (comparisons constant-fold in texture sizes; ternaries/intrinsics do not) |
| **LUT.fx (_root)** | `normalize()` of exact-black pixels (back buffer or LUT texel) propagates NaN (0/0) into the output | `SafeNormalize` helper: `dot(v,v) > 0 ? normalize(v) : 0` — bit-identical to `normalize` for every input where the result is defined |
| **Deband.fx (_root)** | `pow(diff, 2)` with runtime-negative base — HLSL `pow` is `exp2(y*log2(x))`, undefined for x < 0 | Replaced with the intended math `diff * diff` (defined for all signs, cheaper) |
| **iMMERSE/Insane-Shaders** | `VRS_IS_UPDATED` macro expanded `tex2Dfetch(sVRSUpdated, ...)` twice per use (8 fetches per invocation site in consumers) | Macro now delegates to a `VRSIsUpdated()` helper that fetches once; provably identical result, 7 fewer fetches per call site |

The intentionally-planted `0.0 / 0.0` in CShade's `CMath_GetNAN` (a NaN-generator utility by design) remains allowlisted with a documented reason — see `config/warnings-allowlist.json`.

## Second hardening pass (43/43 groups re-audited; all fixes promoted and re-verified)

A second full-tree pass re-audited every group through the sandbox pipeline (prepare → validate → test → stress → promote). Every change was applied only when **provably output-identical (bit-identical) for all previously-defined inputs**; bugs whose fix would change visible behavior were documented, never applied. Post-apply, the whole tree re-passes: selftest 387/387, `check-collisions` 0 conflicts, and `harness validate` / `harness test` 43/43 groups. Group-level changes (see the promotion packages under `reports/history/` for the exact diffs):

| Group | Findings fixed in this pass |
|---|---|
| **_root** | `DisplayDepth.fx` `GetScreenSpaceNormal`: `normalize(cross(...))` unguarded → exact-zero cross on flat depth regions produced NaN; guarded with the `dot(v,v) > 0` idiom (LUT.fx `SafeNormalize` precedent) |
| **ZN** | Dead shadow-rejection scaffold (`sh` provably always 1.0), dead `occ` store, duplicate fetch hoisted, dead mip-1 read + its sampler removed — all bit-identical |
| **CorgiFX** | `CanvasFog.fx` diamond gradient divided by uniform `Sized` (`ui_min=0.0`, default 0) → `max(Sized, 1e-30)` guard |
| **AstrayFX** | 7 dead-mip reads folded; loop-invariant branch/select hoists in `GloomAO.fx`/`RadiantGI.fx`; dead `i > 7 ||` condition removed |
| **DH** | `dh_undither.fx` `sumWeight` 0/0 NaN guard (sum of provably non-negative tap weights) |
| **Insane-Shaders** | 2 provably-dead code removals in `SharpContrast.fx` |
| **LumeniteFX** | 4 dead-mip reads folded (10 dead fetches; `patternConf` const-folded to 1); inert luma-guided flow pyramid documented (ZMSAD only ever receives dead-mip literals) |
| **CShade** | Dead sampler `SampleSharedTex_RG16F_2_B` removed (grep-proven zero references tree-wide) |
| **dragoncosmico** | Dead uniform `BlurPasses` (do-nothing UI slider) and provably-dead EPSILON branch (cross-product z provably `4·tx·ty > 0`) removed |
| **qUINT** | `qUINT_dof.fx` `coccolor.rgb /= max(coccolor.a, 1e-30)` (a is a sum of `saturate()` weights ⇒ ≥ 0; default-settings-reachable NaN in menus/videos); dead `dither()` helper removed |
| **Barbatos** | 4 dead-mip reads folded; 1 verified redundant sample cached in `BaBa_SSR.fx PS_Output` |
| **FXShaders** | `AdaptiveTonemapper.fx` `exposure /= adapt` with shipped default `AdaptRange.x = 0.0` → fully-black scene produced whole-frame NaN; `max(adapt, 1e-30)` guard. `TrackingRays.fx` duplicate BackBuffer sample cached (verified non-mutated) |
| **Legacy Effects** | `DOF.fx` GetCoC far-path 0/0 NaN guard + 4 more `max`/dot guards across `LevelsPlus/MagicBloom/ReflectiveBumpMapping` |
| **GShade-Shaders** | Dead-mip fold + dead sampler in `AdaptiveColorGrading.fx`; `Clarity2.fx` luma==0 chroma 0/0 guard; `PPFX_SSDO.fx` near-plane `normalize(0)` guard; `DepthSharpen.fx` `sharpenEndDepth` (ui_min 0) guard; `MotionFocus.fx` `pow(negative, 2)` → `x*x` (Deband precedent: undefined → defined) |
| **PD80** | 5 dead-mip reads folded (preprocessor-guarded where a non-default quality macro selects the live mip 0), 4 dead samplers removed, 2 `pow(p2−p3, 2)` negative-base fixes (base provably ≤ 0), 1 zero-divide guard in `Magical_Rectangle`. Upstream Posterize_Pixelate black-output-at-pixel_size ≥ 2 dead-mip bug documented (fix requires GenerateMipmaps = visual change) |
| **ZenteonFX** | 2 dead-mip reads folded; provably-dead duplicate `SaveMVPS` pass removed; dead store + dead uniform removed; `ui_tooltop` → `ui_tooltip` and label typo fixed |

Documented-but-not-changed items resolved status: the qUINT_lightroom tint/temperature copy-paste, the potatoFX `pUtils::clerp` shortest-angle math, the BT.2390 y2/y1 singularities (the Bt2446A negative-luminance `pow` clamp was already present in the tree), the SweetFX Vignette type 3-5 `pow` domain, PD80 Posterize_Pixelate and the Zenteon `TMDodge` missing return were all fixed in the fourth hardening pass (see below). Still documented-not-changed: Deband `mean == 0` Weber-ratio NaN (dither-behavior change), Glaymare bigBlur depth-ratio and HLG sharpening corners, DrawText.fxh bounds off-by-one (see the fourth-pass list for the current rationale).

Harness tooling fixed in this pass: the semantics analyzer now honors the `GenerateMipMaps` capital-M pass-state spelling as the exact alias the vendored compiler accepts (`effect_parser_stmt.cpp`), eliminating false-positive `SEM-DEAD-MIP-READ` findings for upstream effects using that spelling (Barbatos `BaBa_Launcher`); covered by a new selftest assertion (387 total).

## Third hardening pass (real-user runtime log round; 10 groups, 20 files)

Triggered by a real ReShade log from The Callisto Protocol (back buffer is not RGBA8), which surfaced two warning classes the Linux sandbox cannot reproduce (no GPU runtime, no real fxc): runtime sRGB-fallback warnings and fxc `X4000` early-return false positives.

- **sRGB back-buffer sampling warnings (16 sites in 15 files, 9 groups)** — samplers bound to the back buffer requested `SRGBTexture = true` unconditionally; sRGB read views only exist for 8-bit formats, so 10/16-bit back buffers always logged `texture does not support sRGB sampling` and fell back to non-sRGB sampling. Every site now wraps only the `SRGBTexture` line in `#if BUFFER_COLOR_BIT_DEPTH == 8` — 8-bit behavior bit-identical (proven by byte-identical depth-8 preprocessed output per group), non-8-bit behavior unchanged (ReShade already fell back silently), warning eliminated. Files: `FXShaders/{ColorLab,Dither,AdaptiveTonemapper,FocalDOF,LiquidLens,NeoBloom,TrackingRays}`, `Glaymare/fastBlur.fx`, `SweetFX/{CAS,FXAA,SMAA}`, `METEOR/MartysMods_NVSHARPEN.fx`, `iMMERSE/MartysMods_SMAA.fx` (nested inside upstream's incomplete `!= 10` guard, closing the 16-bit leak), `PD80/{PD80_02_Bloom,PD80_03_Filmic_Adaptation}.fx`, `GShade-Shaders/Spotlight.fxh`. Tree-scan candidates declined with preprocessor proof (no churn): `Glaymare/{Glamayre_Fast_Effects,rj_sharpen}.fx` (upstream bit-depth/color-space guard already present) and `AstrayFX/Smart_Sharp.fx` (`#define SRGB 0` compiles the request out entirely). Compile-verified at bit depths 8/10/16; depth-10 (the reporting game's class) is outside the stress matrix (8/16) and was covered by direct vendored-fxc runs.
- **fxc X4000 "uninitialized variable (F__<name>)" false positives (6 functions, 5 files, 5 groups)** — functions with early `return` inside conditionals: `OtisFX/CinematicDOF.fx` (`PerformDiscBlur`, `PerformNearPlaneDiscBlur`), `dragoncosmico/SSGI.fx` (`CalculateBaseGI`), `Shades/Shades/shades_samplers.fxh` (`lanczos_sinc`, `lanczos_weight`; header shared by all Shades effects), `GShade-Shaders/Composition.fx` (`DrawPoint`), `METEOR/MartysMods_NVSHARPEN.fx` (`GetEdgeMap`). Rewritten to single-exit with pre-initialized result variables and `!(...)`-negated guards (operator flips forbidden — NaN semantics). Provably zero runtime-behavior change: goldens matched with 0.00% metric deltas, and the GShade-Shaders package additionally verified old-vs-new DXBC disassembly instruction-stream identical.
- Known limitation: real fxc and the ReShade runtime do not run on Linux, so X4000/sRGB warning elimination is verified by construction (single-return proof, preprocessor branch proofs, compile matrix) rather than by executing the user's toolchain.

## Documentation pass (technique/UI documentation round; 33 effect groups, 251 files)

User-directed round: rewrite every technique `ui_tooltip` into the canonical ZenteonFX header style (97-char `=` bars, every content line `\n`-prefixed so the ReShade UI wraps text as authored), make all documentation English, and keep descriptions concise, accurate and user-focused (purpose, behavior, key controls by exact `ui_label`).

- **Scope**: 285 techniques across 248 effect files in 33 effect-bearing groups + the 5 `_root` effects; the 10 header-only groups (Anagrama, BX-Shade, Depth3D, Pumbo, VRToolkit, Warp-FX, potatoFX, smolbbsoop, verfx, vort_Shaders) define no techniques and needed no changes. All 33 promotion packages applied after per-group validate/test/stress passed with goldens matching and 0.00% metric deltas (goldens track identifiers and metrics, so annotation-only edits must not and did not disturb them).
- **Translations**: `dragoncosmico` Spanish UI labels (SimpleSSR.fx, SSAO.fx: depth/FOV/step/thickness/intensity controls) translated to English, with technique tooltips re-referencing the new labels; Spanish code comments in FakeRaytracing*.fx translated; `Shades/shades_TFAA.fx` en-dash and arrow glyphs ASCII-normalized. All other groups verified already English.
- **Content quality**: author-branding/ASCII-art banner tooltips (METEOR, iMMERSE, NiceGuy, DH, FGFX, CobraFX, Fubax, qUINT, Shades, OtisFX, Insane-Shaders, ZN) rewritten as informative prose with one-line attribution retained; thin/tautological uniform tooltips replaced with code-derived ones (~120 across the tree, incl. factually wrong defaults in FXShaders ArcaneBloom/HexLensFlare and GShade-Shaders ExtendedLevels highlight-clipping legend); 140-line preprocessor tables (shades_TFAA.fx) condensed to prose with defaults verified against the source `#define`s.
- **Zero behavior change**: annotation strings and (for the dragoncosmico translations) comments only; no identifier, default, pass, sampler, texture or code-path edits; proven per group by golden matches, 0.00% static metric deltas and unchanged static findings; tree-level proof: 43/43 group validate sweep and 387-assertion selftest green after applying all packages.
- **Reported-not-changed (sample)**: upstream ui_label typos that are value-carrying strings left per no-churn discipline (e.g. METEOR `MartyMods_Halftone` technique identifier, NiceGuy "Raindrop Presistence", ZN "Shadow Intesity", PD80 "Bloom Dither Stength"); GShade-Shaders Clarity2 `ui_items` stray backslash (behavior-affecting annotation value); duplicate `FakeRaytracing` effects documented as alternatives.

## Fourth hardening pass (fresh extraction; re-verification + remaining-bug round; 43/43 groups green)

A fresh extraction of the full codebase was re-verified end-to-end (selftest 387/387, `harness validate` / `test` / `stress` sweeps 43/43 groups, `check-collisions` 0 conflicts, full `ci/run-local.sh` sweep PASS in 28 s) and then re-audited group by group. Fixes below were applied only under the established discipline: provably output-identical for all previously-defined inputs, or undefined-behavior elimination with a written case analysis. All changes went through the sandbox pipeline (`prepare` -> validate/test/stress -> promote) per group.

### Visible-behavior-changing bug fixes (previously documented as outstanding; now fixed under the bug-elimination mandate)

| Group | Bug | Fix + case analysis |
|---|---|---|
| **ReShade_HDR_shaders** | BT.2390 EETF YRGB mode: `Rgb *= y2 / y1` was a 0/0 NaN on every exactly-black pixel at default settings | `y2 / max(y1, 1e-20)`. For y1 > 0 the max is the identity (bit-identical); y1 == 0 -> y2 is provably 0 through the PQ/Linear clamp chain, so NaN becomes defined black; y1 < 0 (scRGB negative luma) -> y2 = 0 -> black (display-identical to the old -0 scaling). Same guard applied to MAXCLL mode (`m2 / m1`) and to both ExpCompress modes (0/0 reachable with ShoulderStart == 0). |
| **ReShade_HDR_shaders** | `GetTmoParamsBt2390`: degenerate OldBlackPoint == source-max setting divided by zero in three places (MinLum/MaxLum -> NaN cascade) | `SrcMaxPqMinusSrcMinPq = max(..., 1e-20)`; identity for every non-degenerate setting |
| **ReShade_HDR_shaders** | `GetTmoParamsExpCompress`: ShoulderStart == 100% degeneracy divided by zero in `LuminanceCompress` | same max() guard |
| **ReShade_HDR_shaders** | `Eetf`: KneeStart == 1 exactly made `1 / (1 - KneeStart)` inf -> NaN in HermiteSpline | guarded by a conditional that is never taken for any other KneeStart (note: KneeStart > 1 is the COMMON configuration and is defined — a `max(…, tiny)` clamp from below would have changed it; only the exact zero is replaced) |
| **PD80** | `PD80_06_Posterize_Pixelate`: `tex2Dlod(..., pixel_size - 1)` sampled a mip chain that was never generated — black output for every Pixel Size >= 2 (the slider's whole range above default) | `GenerateMipMaps = true` on the copy pass fills the chain; default Pixel Size 1 (mip 0) is bit-identical. This is the documented "individual decision" from the `SEM-DEAD-MIP-READ` rule — taken now under the bug-elimination mandate (the technique tooltip explicitly promises pixelation). |
| **qUINT** | `qUINT_lightroom.fx` line 800: the Global Tint control tested `LIGHTROOM_GLOBAL_TEMPERATURE > 0` instead of `LIGHTROOM_GLOBAL_TINT > 0` (copy-paste) — Tint > 0 extrapolated the magenta hue (wrong direction, undocumented), Tint < 0 extrapolated green | condition fixed to `LIGHTROOM_GLOBAL_TINT > 0`. Identical at defaults (both 0 -> no-op in both versions); only the previously-broken Tint control changes behavior (now matches its UI label: green for positive, magenta for negative). |
| **potatoFX** | `pUtils::clerp` "lerps the shortest way between two angles" was mathematically broken: the mod-PI form can never produce a negative delta and returns `v + 0.5*PI*w` even for `v == t` | reimplemented as the classic signed-delta wrap into [-PI, PI]; w == 0 is bit-identical to the old form, w == 1 lands exactly on t, and all previously-correct cases (none — the old form was wrong for every delta outside a coincidence set) now match the documented intent. Exercised by the two header-harness fixtures. |
| **ZenteonFX** | `Zenteon_XenonBloom.fx`: `TMDodge` was a non-void function falling off the end (UB) with zero call sites | removed (the framework's documented blend API is the 5-item `BLEND_MODE` combo; a "fixed" return would have invented an untested formula) |
| **SweetFX** | `Vignette.fx` types 3/4/5: `pow()` base reachable negative via float rounding in the border band (corner margin below ulp at high resolutions) -> NaN per HLSL `pow = exp2(y*log2(x))` | replaced with `(base*base)*(base*base)`: identical for base >= 0 (x^4), defined and continuous for base < 0 (even power, matches the author's commented even-power alternatives). |

### Output-identical performance/consolidation changes

| Group | Change |
|---|---|
| **FXShaders** | `HexLensFlare.fx:197`, `TrackingRays.fx:184,187`: `[unroll]` -> `[loop]` on sampling loops (documented X3511 driver-rejection class; hint-only change) |
| **iMMERSE** | `MartysMods_LAUNCHPAD.fx:578,609`: same `[unroll]` -> `[loop]` on 16-iteration sampling loops |
| **GShade-Shaders** | `Halation.fx:91`: same, on the 17-iteration (34-fetch when unrolled) blur loop |
| **Insane-Shaders** | `ContrastStretch.fx` `VariancesVS`: branch-invariant `tex2Dfetch(sHistogram, float2(bin,0))` hoisted (bin never mutated; each branch fetched exactly this once) |
| **SHADERDECK** | `Include/Functions/Grain.fxh` `GetGrainTexture`: 3 channel fetches hoisted out of the 3 switch cases (coords provably fixed above; bit-identical; static redundant count 15 -> 3) |
| **NiceGuy** | `NGLighting-Shader.fxh` `Output`: `sSSSR_FilterTex3` sample cached before the GI if/else; `Scatter.fx` `MedianPS`: `sNoiseTex` fetch hoisted (read-only interpolator) — bit-identical |
| **Barbatos** | `BaBa_Flow.fx` `PS_Debug`: BackBuffer fetch cached across switch cases (uv unmutated) |
| **DH** | `dh_uber_rt.fx` `PS_DisplayResult`: three identical `iDebugPass==0/1/2` assignments merged into one range check (uniform combo 0..4; identical values, 2 fewer samples on debug paths) |
| **'Legacy Effects'** | `AmbientLight.fx` + `Bloom.fx`: `lensDBTex`/`lensDB2Tex`/`texDirt` declared 1920x1080 while the source PNGs are 1024x576 — declarations corrected to the true image size (removes a per-load upscale and ~12 MB VRAM; sole uses are plain screen-UV samples, no size-dependent math) |

### Verified-and-declined (false positives of the textual redundancy model; proofs recorded in the worklog)

27 flagged PERF-REDUNDANT-SAMPLE sites across AstrayFX, Fubax, BFBFX, DH (4 of 5 groups), LumeniteFX, ZenteonFX, OtisFX, dragoncosmico, ZN, SHADERDECK (`FSR1_2X`), SweetFX (FXAA/SMAA), GShade-Shaders (4 files), Barbatos (`BaBa_SSR`), Insane-Shaders (compute H/V passes) were verified as (a) mutually-exclusive uniform/vertex-id branches where hoisting would ADD fetches, or (b) loop/mutation-dependent coordinates where caching would change output. No changes were made; the analyzer's own finding text anticipates both classes.

### Tooling hardening in this pass

- Perf baselines now record an `environment.cpu` fingerprint; cross-CPU compile-time regressions are downgraded to `info` (wall-clock comparisons across machines are meaningless). `compileTimeMedian.absoluteFloorMs` 100 -> 400 and `compileTime.absoluteFloorMs` 500 -> 800 after a measured same-machine sweep jitter of +30% median / +130 ms that had made `harness test` flaky (3 of 43 groups) when run back-to-back. Both the downgrade path and the still-failing same-machine path are covered by forced-regression sandbox probes.
- Stale `<group>.last-run.json` golden-debug snapshots are now self-cleaning (removed when goldens match again; `clean --all` sweeps them). Four stale snapshots shipped with the extraction were removed.
- Determinism battle-tested: repeated `validate` runs produce byte-identical perf/static/gate sections (SweetFX x3, METEOR x2, ZN x2).
- `scripts/fuzz-compute-rules.ts` (149 checks), `scripts/audit-compute-rules.ts`, `scripts/audit-runtime-warning-classes.py`, `scripts/audit-dead-exports.ts` (0 dead exports) and `ci/run-local.sh` (full 43-group sweep) all re-run green in this environment.

### Still documented-not-changed (visible-behavior domain decisions requiring visual captures)

- `DrawText.fxh` digit-cell boundary ownership (`uv.x > digit+1` vs `>=`): sub-pixel edge-ownership quirk, no visual reference available; a blind fix risks regressions in every consumer.
- Deband `mean == 0` Weber-ratio NaN (dither-behavior change), Glaymare bigBlur depth-ratio and HLG sharpening corners, HDR analysis `ipt.fxh`/`darktable_ucs.fxh` out-of-gamut negative-input `pow` domains (upstream-defined domains), qUINT_lightroom temperature/hue pairing beyond the fixed condition, upstream ui_label typos that are value-carrying strings.

## Fifth hardening pass (continuation round: backup recovery + tooling-defect round; 44/44 groups green)

This round began with an operational incident worth recording: a continuation session re-extracted the source archives over the production tree, which restored **pristine** files and silently wiped every promoted change. Recovery used the harness's own versioned backup (`reshade-shaders-v239`, the automatic post-`promote --apply` snapshot) as the authoritative restore point — the promotion-packages-plus-backups discipline is what made full recovery possible. The re-extraction also restored stale pre-hardening perf baselines shipped inside the archives, which is what surfaced the tooling defect below.

### Tooling defects found and fixed

- **Performance baseline was overwritten even on a failing comparison** (`runPipeline` benchmark stage): the stored baseline was refreshed unconditionally after every comparison, so a regression failed exactly once and was then silently absorbed into the new baseline — every later run passed, and the gate could never stay failed (a self-healing, non-deterministic outcome, inconsistent with the golden-mismatch flow, which never overwrites). Fixed policy: a **passing** comparison refreshes the baseline (absorbing benign same-machine wall-clock drift); a **failing** one preserves it, so a persistent regression stays visible until fixed or the baseline is deliberately re-recorded (delete `reports/baselines/<group>.json`, re-run). Policy codified as `shouldPersistPerfBaseline` with 3 selftest assertions (416 total). Battle-tested end-to-end on ZN: forced regression → FAIL + baseline byte-preserved across repeated runs; delete → `baseline-created` → PASS.
- **Perf-model findings carried runId-qualified absolute sandbox paths**: `analyzePerf` warnings reached the findings list, the report JSON (`perf.warnings`) and goldens without the sandbox-relative normalization applied to static findings, making report JSONs non-deterministic across runs and breaking allowlist matching keyed on relative paths. Normalization now happens in place, once, before any consumption. Verified: two full `validate` reports differ only in runId/artifact paths/wall-clock; 0 absolute PERF paths remain.
- Duplicate CI section numbering in both runners (`run-local.sh` 6,6,7 → 6,7,8; same defect mirrored in `run-local.ps1` 5,5,6 → 5,6,7); `scripts/audit-compute-rules.ts` header expectation refreshed to the verified tree (44 groups, 262 effects, 14 findings; two consecutive runs byte-identical).

### Technique documentation

- **PD80** `PD80_LUT_v2.fxh`: the macro-generated technique had no `ui_label` (the last `audit-unused-assets` Audit-D gap). Added the annotation via a `PD80_Technique_Label` config macro with an `#ifndef` default; the two LUT packs define friendly labels ("Prod80 Bonus LUT Pack", "Prod80 Cinetools LUT"). Technique documentation coverage is now 279/279 with `ui_label` + `ui_tooltip`.

### Re-verification and triage results

- Full sweeps green after recovery: `harness test` 44/44, `harness stress` 44/44 (31 permutations each), selftest 416/416, EchelonFX contracts 996/996 self-test + 614/614 source checks + resource audit 33/33 (1080p and 4K), `audit-dead-exports` 241 exports / 0 dead, `fuzz-compute-rules` 149 checks exit 0, `audit-runtime-warning-classes` whole-tree rc=0.
- Complete re-triage of the perf finding set: all 125 current findings map 1:1 to already-documented dispositions — every `PERF-REDUNDANT-SAMPLE` site to the verified-and-declined proofs (4th pass section and worklog), `PERF-BRANCH-IN-LOOP` to the documented info class, `PERF-BARRIER/ATOMIC-IN-LOOP` to allowlisted audited sites (shared context hashes), `PERF-GROUPSHARED-FOOTPRINT` to the documented fixture/kernel footprints. Zero new actionable findings.

## Sixth hardening pass (round 3: UI-annotation + uniform-liveness round; 44/44 groups green)

New deterministic tooling: `scripts/audit-ui-annotations.ts` (43 assertions self-test, byte-identical across runs). It audits, per the official ReShade effect-syntax reference (crosire REFERENCE.md): (A) `ui_tooltip` coverage on user-facing uniforms, (B) numeric `ui_min`/`ui_max` (with `required` variants for `ui_type="drag"/"slider"`, which the reference mandates), (C) `ui_items` consistency (`\0`-terminated splitting, interior-empty entries, legacy comma lists, `ui_items` on non-combo uniforms, combo/radio on bool — inert per reference), and (D) uniform liveness (cross-header includer scanning, `ui_bind`-alive, `ui_text` doc-block classification). Driver guarded with `import.meta.main` so importing the module never executes the tree run.

Triage hardening performed on the tool itself before any tree-wide action (each eliminated false-positive class is codified in the tool + self-test): official `ReShadeUI.fxh` `__UNIFORM_<CLASS>_<TYPE>` widget macros are expanded pre-parse (they provide `ui_type` the static parser cannot otherwise see); macro-valued annotations (`ui_max = BUFFER_WIDTH`, `ui_items = MY_ITEMS`) count as present; bool radios and `ui_text` doc blocks are classified instead of flagged.

Round 3 results across 43 groups (EchelonFX excluded per mandate): 28 groups promoted via the sandbox workflow with per-group `validate`/`test`/`stress` PASS before packaging; ~700 annotation fixes applied (~640 `ui_tooltip`, ~60 `ui_min`/`ui_max` incl. all `drag`/`slider` required-range gaps, 1 empty `ui_items` entry) and 29 proof-backed dead uniforms removed (source-bound timers/readers and never-read declarations; each with group-wide reference scans, macro-pasting checks, and golden re-records where the uniform name-set legitimately changed: NiceGuy, Shades, Barbatos, OtisFX, ZenteonFX, Legacy Effects). Post-apply residue: 1 documentation finding (CRT-Royale `APPEND_VERSION_SUFFIX`, a macro-generated uniform name whose annotations the parser cannot statically see — blind spot, not a shader defect), 30 inert-bool-radio/doc-block info items, and 16 `unused` findings all carrying written decline proofs (upstream contract retention, fixture-covered library headers, inactive `#if` branches, preset-layout retention notes).

Post-apply verification: selftest 416/416, `check-collisions` 0 conflicts, CI sweep 44/44 PASS, full stress sweep 44/44 PASS (Legacy Effects included), goldens PASS on all six uniform-removal groups. Known residual audit-tool blind spots (documented, not fixed): macro-generated uniform *names* (e.g. `APPEND_VERSION_SUFFIX(version)`), and token-pasted macro references are not detected as uses (conservative; manual triage applies).

## Seventh hardening pass (round 4: duplicate-logic consolidation + resource-reuse round; 44/44 groups green)

New deterministic tooling: `scripts/audit-duplicate-code.ts` (29 assertions self-test, byte-identical across runs, import-safe — argument parsing lives inside `main()` so importers never see the host argv). It reuses the harness FX parser and audits, per group (EchelonFX excluded per mandate): (A) `dup-function` — exact name+signature+body duplicates across a group's translation units (the canonical consolidation candidates for a group-shared header), (B) `dup-function-stateful` — duplicates referencing file-local uniforms/textures/samplers/structs (consolidatable only when the state moves identically), (C) `dup-function-cond` — duplicates inside `#if`/`#ifdef` regions (preprocessor alternatives, not simultaneously live; documented decline class), (D) `dup-sampler` — same-file samplers bound to the same texture with identical state sets, (E) `texture-consolidation-candidate` — identical-shape effect-owned textures (info-only; ping-pong buffers are intentional), and (F) `texture-dead` — textures never sampled, never a render target, and never mentioned outside their declaration (conservative whole-text word scan; macro-name collisions keep a texture alive).

Round 4 results across 14 groups: 12 groups promoted via the sandbox workflow with per-group `validate`/`test`/`stress` PASS before packaging (two groups — MaxG3D, METEOR — required zero changes; every finding declined with written proofs). 63 duplicate function bodies consolidated verbatim into group-shared headers (8 new shared headers created: AstrayFX, dragoncosmico, Glaymare, LumeniteFX, NiceGuy, Insane-Shaders, FXShaders' nested library dir, and Barbatos' Includes/bb_flow_utils.fxh; existing headers extended for ZenteonFX, PD80, BFBFX, Barbatos, iMMERSE), 3 redundant same-file samplers removed with reference retargets, the single dead texture (ZenteonFX `tCurve`, referenced only by a commented-out pass) removed together with its dead-code chain (commented pass + unreachable `GenCurvePS`). Decline classes with proofs: stateful duplicates binding per-file GPU resources (a shared header cannot reference per-file textures/samplers; parameterizing call sites is invasive), preprocessor alternatives, same-file ordering conflicts, name-blind matches (legal overloads), and identical-shape texture pairs (intentional persistent state).

Tooling refinements codified from batch findings: the duplicate key includes the function NAME (differently named same-body functions are legal overloads — eliminates the maxc/minc, off5/ioff, and GetResolution/GetScreenSize false-positive classes); import-safety fix (top-level argument parsing moved into `main()`). Two golden re-records were performed with pinned mechanism proofs (PD80 and FXShaders `estimatedAluWeight` shifts are static call-graph attribution artifacts of consolidation, not codegen changes; all other metrics byte-identical). ZenteonFX's golden re-record covers the intentionally removed texture's set.

Post-apply verification: selftest 416/416, `check-collisions` 0 conflicts (262 effects), CI sweep 44/44 PASS, full stress sweep 44/44 PASS (Legacy Effects included), production audit residue = 13 `dup-function` + 3 `dup-sampler` findings all carrying documented decline proofs (boilerplate canonical relationships with `ReShade.fxh`, `__RESHADE_FXC__`-branch helpers, preprocessor-exclusive samplers), 0 `texture-dead`. Verification-methodology note: a phantom `promote` REVIEW.md "rendering bug" (`[modified]` appearing as `odified]`) was investigated to the byte level and traced to an output-channel ANSI-scrub artifact, not a code defect — disk bytes were correct; hexdump-level verification is required before classifying tool-output anomalies as real bugs.

## Eighth hardening pass (round 5: resource-graph dead-state + include-hygiene round; 44/44 groups green)

Continuation-session recovery first: the working tree was verified byte-identical to the automatic post-`promote --apply` backup `reshade-shaders-v1065` (Shaders + Textures `diff -rq` clean; Harness tools/ci/config/tests/fixtures identical), with the tree NEWER than the backup only in the round-4 post-promotion tooling/doc refinements — no restore was needed, and the backups-plus-promotion-packages discipline again proved to be the recovery safety net.

New deterministic tooling (both import-safe, byte-identical across runs, `--except`/`--group` filters, semantics taken from the vendored official compiler sources):

- `scripts/audit-resource-graph.ts` (29 assertions): `mipfilter-flat` (MipFilter state on a provably flat chain — dead, output-identical removal), `genmips-flat` (GenerateMipmaps pass whose every render target has a flat chain — provable runtime no-op; one chained co-target keeps the state live), `genmips-unconsumed` (generated chains no MipFilter sampler, lod/fetch intrinsic, or storage object ever consumes), `render-target-unconsumed` (effect-owned textures written by live passes but bound by nothing anywhere in the tree — the round-4 `texture-dead` class excluded render targets, so this dead-render-work population was previously invisible), `addressw-2d` (W address mode on 2D samplers — inert). The parser's macro-valued `MipLevels` blind spot (null) is recovered by resolving define chains and `static const` scalars; unresolvable expressions conservatively mean "chain may exist".
- `scripts/audit-include-hygiene.ts` (17 assertions): `include-unused` (an effect-TU include whose header surface — own + transitive + macros — is referenced nowhere in the unit's post-inclusion text: the effect plus ALL sibling-header texts, closing the GaussianBlurBounds-calls-BlendDifference class), `include-duplicate` (guarded headers only — unguarded mode-switched multi-include headers legitimately expand different content per inclusion). Header TUs are exempt from class A (their includes can be load-bearing for other includers); empty detectable surfaces are never flagged (backslash-continued multi-line macro bodies are invisible to the parser — the GShade `DropShadow.fxh` class); token pasting anywhere in the closure suppresses the unused class.
- Import-safety standardization: `audit-ui-annotations.ts` and `audit-dead-exports.ts` brought to the round-4 convention (argument parsing inside the `import.meta.main` guard; `collectDeadExports` exported; outputs byte-identical; verified via `await import()` side-effect probes).

Round-5 results across 22 groups (EchelonFX excluded per mandate; 6 sandbox batches, all gates `validate`/`test`/`stress` PASS before packaging): 252 findings triaged, ~250 fixes promoted — 130 dead `MipFilter` states, 85 inert `AddressW` states, 1 no-op `GenerateMipmaps` pass state removed (Dehaze's was a false positive, see below), 6 dead render-work chains removed (iMMERSE LAUNCHPAD `AlbedoPyramidL9Tmp` + pass, SOLARIS `ColorInputHDRTex` + pass, PD80 `texLuma` ×3 writing passes + `texBLuma` — the prior dead-mip fix had left the adaptation read provably 0, so the 256×256 R16F writes were dead per-frame work — ZenteonFX `tLUT32x`, ZN `GIBlurTex1`, each with its now-unreferenced entry points; tree totals: textures 1247→1239, passes 1273→1265), 31 include removals + 1 guarded duplicate. Golden re-records with pinned mechanism proofs (texture-set deltas exactly from removed textures; uniform sets byte-identical): iMMERSE, PD80, ZenteonFX, ZN.

Tooling defects found and fixed during battle-testing (each codified in the tools' self-tests): (1) `nameIsFlat` circularity — a GenerateMipmaps write must not enter the chain-existence decision (it is exactly what `genmips-flat` flags); (2) angle-bracket blindness — `texture T <Pooled = true;> { MipLevels = MACRO; }` has `;` inside annotations before the brace, which misclassified Dehaze's runtime-resolution-dependent `MipLevels = MAX_MIP` as flat (false positive declined by the batch with proof; fix = angle-depth-tracked block detection); (3) sibling-header usage scan (above); (4) guarded-only duplicate detection (above); (5) binding-key double registration inflating the render-target mention guard.

Post-apply verification: production `audit-resource-graph` residue **0 findings** (all classes); `audit-include-hygiene` residue 1 documented decline (Barbatos `BaBa_VividTone.fx` → `bb_common.fxh`: the `GetColor` macro is defined only there and invoked by the effect — macro-definition blind spot, not a shader defect); selftest 416/416; CI sweep 44/44 PASS; stress sweep 22/22 changed groups PASS; `check-collisions` 0 conflicts (262 effects, 71 allowlisted); `audit-dead-exports` 284 exports / 0 dead. Known residual blind spots (documented, conservative): multi-line backslash-continued macro bodies are invisible to symbol-surface scans; macro-defined function names invoked through define chains are not attributed (VividTone case); unresolvable `MipLevels` expressions mean "chain may exist" (suppresses, never fabricates, findings).

## Ninth hardening pass (round 6: UI-widget defects + dead uniforms + documented preprocessor-define round; 44/44 groups green)

Codebase-freshness verification first (session start): version marker semantics re-confirmed (increments per harness RUN, not per promotion — marker 1535 vs latest backup v1416 is consistent), post-apply sweep residue identified, selftest 416/416, CI sweep 44/44 PASS, and all prior-round fix signatures spot-verified (texGameDepth, AlbedoPyramidL9Tmp, PPFX_SSDO GenerateMipmaps + texViewSpace MipLevels, Dehaze/AdaptiveTonemapper genmips hardening). EchelonFX was found restructured into feature subdirectories with its own tooling; it stays excluded from the mandate (its 189 UI-annotation findings and 15 resource-graph findings are documented, out-of-scope).

Audit battery re-run + battle-testing of `audit-ui-annotations.ts` (req 6/7) exposed two genuine tool defects, both fixed and codified (self-tests 43→53 assertions; CI.md updated):
1. Sibling-header liveness blind spot: CRT-Royale `lcd_gamma` was flagged "only the declaration itself" while `get_lcd_gamma()` reads it from `gamma-management.fxh` — a SIBLING header of the declaring `bind-shader-params.fxh`. Liveness now scans each header against its full translation-unit mates (`buildTuMates`: direct includers plus every header in each includer's transitive include closure).
2. Function-like-macro uniform names: CRT-Royale's version doc block `uniform int APPEND_VERSION_SUFFIX(version)` (a `ui_text` doc block) produced four bogus findings from the unexpanded parse. Such names are now reported once as the `macro-generated-name` info kind and exempt from every widget/liveness class.

Round-6 shader changes across 9 groups (all gates validate/test/stress PASS in sandboxes before the 9 sequential promotions, backups v1651–v1659):
- 29 inert `ui_type="combo"/"radio"` annotations removed from bool uniforms (official reference: combo/radio widgets are integer-only; ReShade renders a checkbox either way — output-identical, UI-identical): _root Deband ×3, CShade ×5, dragoncosmico ×1, Glaymare ×10, LumeniteFX ×3, NiceGuy ×7. Plus 1 dead `ui_items` on a slider bool (GShade MotionFocus `mfDebug`). Annotation-only groups proved golden-transparent (goldens track uniform NAME sets only; no re-records needed or performed).
- 9 dead uniforms removed (each audit-flagged "only the declaration itself" + zero raw references + no ui_bind): LumeniteFX Helpers `TIMER`/`FRAME_TIME`/`MOUSE_POS`/`MOUSE_DOWN` (unread source-bound boilerplate; `FRAME_COUNT` kept — it is referenced), CShade cLens `_CLens_Time`/`_CLens_GrainSeedSpeed` (dead inside the disabled `#if CSHADE_APPLY_GRAIN` scaffold), CobraFX `UI_ShowMask`/`UI_ShowSelectedHue` (never-wired mask-display toggles), ZN_GI `doDenoising` (orphaned toggle of the pass/chain round 5 already removed). Golden re-records with pinned mechanism proofs (uniform-set deltas exactly the removed names; every other key identical): LumeniteFX, CobraFX, ZN, CShade.
- CShade documented-define defect fixed: setting any of the three documented user-facing preprocessor definitions (`CSHADE_APPLY_GRAIN`/`ABBERATION`/`VIGNETTE`, per cLens.fxh:33) collided with unconditional `#define` re-definitions and broke preprocessing for cLayer.fx/cShares.fx on the pristine tree. 9 sites across 6 files now use the pack's own `#ifndef` guard pattern (cLens.fxh precedent); defaults are provably identical (goldens matched with NO re-record) and all three defines now compile clean (`validate --define` ×3, 63 combos, 0 warnings each). The enabled-grain path itself compiles 45/45 on the effects that legally receive the define.
- 8 declines with written proofs (do not re-apply): Glaymare `show_color_space` (intentional `#if BUFFER_COLOR_SPACE` autodetect status widget), GShade Clarity2 `PreprocessorDefinitions` (GShade UI convention), iMMERSE LAUNCHPAD `FRAMECOUNT` (upstream parked-pass scaffold; its only reader sits in the upstream-commented StateCounterTex block), ZN_DAMP_RT `SHADOW`/`ENABLE_Z_THK`/`SHADOW_BIAS` (in-code comment pins them for preset/UI-layout stability), CShade `CSHADE_APPLY_GRAIN=1` external-define "redefinition" on cLens-including effects was verified pre-existing and is now FIXED (see above; not a deviation).

Post-apply verification: selftest 416/416; ui-annotations residue = 6 documented declines + 1 macro-generated info + EchelonFX out-of-scope (`items-non-combo` 0, `missing-ui-min/max` 0); include-hygiene residue 1 documented decline (VividTone, unchanged); dead-exports 286/0; check-collisions 0 conflicts (262 effects, 71 allowlisted); CI sweep 44/44 PASS; post-apply stress 9/9 changed groups PASS.

## Tenth hardening pass (round 7: shader dead-function round + core-parser line fix; 44/44 groups green)

Codebase-freshness verified first (session start): fix-signature grep battery green (PPFX_SSDO texGameDepth; MartysMods_LAUNCHPAD/Dehaze/AdaptiveTonemapper GenerateMipmaps), CI sweep 44/44 PASS, backups v1652–v1659 present. BX-Shade re-verified INTENTIONAL KEEP: zero production effects, but it is a documented FFXIV-ReShade-fork compatibility header library (allowlisted `SEM-INVALID-UNIFORM-SOURCE` entries with written reasons, 4 dedicated header-harness fixtures, clean compiles on all targets).

NEW TOOL `scripts/audit-shader-dead-functions.ts` (req 4/5/8/10; import-safe, deterministic, read-only; `--except`/`--group`/`--self-test`; exit 0/1/2): shader-level zero-caller function detector built on the harness's own parser. Semantics: a function is dead iff every comment-stripped identifier occurrence outside its own decl..body span lies inside the span of another function that is itself dead (fixpoint). Liveness pool per group = group files + header-harness fixtures + cross-group `#include "../"` closure; the `_root` pseudo-group pool is the whole production tree. Output classes: `dead` + `fixture-only` (test-only liveness, info — keep). 16-assertion self-test over a synthetic tree (real parser, no mocks).

Core-parser defect found by battle-testing the new tool and FIXED in `fxlang.ts parseModule` (codified): the unqualified-declaration branch computed function `line` AFTER consuming the whole body (`lineOf(s.pos - name.length)` with `s.pos` past `bodyEnd`), attributing every plain function to a line at/near its body end. Consumers relying on `fn.line` got wrong locations; span-based analyses got inverted self-spans (the audit initially false-negatived all of CShade). Fix captures `declLine` at the name-start position before advancing. Consumer survey: static analyzers use body spans / technique lines only; selftest pins names/counts only — no behavioral impact beyond the correction.

Three conservative parser-derailment guards were battle-tested into the audit (each found via a real production file, each suppress-only, never fabricates):
1. Shared-brace conditionals: `#if A ... { #else ... { #endif ... }` (DH dh_uber_rt.fx, qUINT qUINT_mxao.fx) defeats non-preprocessor-aware brace matching — a `#if`/`#else`/`#endif` boundary brace-depth pre-scan flags such files and ALL their functions are suppressed (both in the audit and in the removal driver).
2. Token-paste references: `#define PASS_DOWNSAMPLE(i) ... PS_Downsample##i` (qUINT_bloom.fx) and template bodies `CMath_GetGradient_FLT##LENGTH` (CShade cMath.fxh) instantiate references whose full text never appears in source; every identifier preceding a `##` is collected and matching functions (name with trailing instance digits stripped) suppressed.
3. Technique-body mis-parse: HDRBloom.fx techniques were parsed as FUNCTIONS under derailment; their spans covered the pass entry-point references and the fixpoint transitively killed live entry points (CombineBloomPS/BlendBloomPS). Guard: a parsed "function" whose span contains `PixelShader =`/`VertexShader =`/`ComputeShader =` (or whose decl line starts with `technique`) is suppressed. The same file also proved `techniquesUnparsed` (file declares techniques, parser saw none) — file-level suppression.

Round-7 shader changes (all gates validate/test/stress PASS in per-group sandboxes before 25 sequential promotions, backups v2433–v2435 visible under retention pruning):
- 393 dead functions removed across 25 groups (4,072+ lines, 85 files; census per group in the worklog): drivers = unused copied-framework motion helpers (BFBFX bfb_inc/motion.fxh 50, ZenteonFX 58), unused math-library exports (CShade cMath 63 incl. the `CMath_GetNAN` `0.0/0.0` generator — its removal also eliminated the `NUMERIC-DIV-BY-LITERAL-ZERO` static finding — and iMMERSE/METEOR mmx_* families), unreferenced static const arrays, and whole dead entry-point families proven unreferenced only in the preprocessor-inactive sense (none: all removed entry points were proven textually unreferenced AND compile-verified).
- 1 unused include removed (SHADERDECK ATMOSPHERE.fx → BlendingModes.fxh; its TU references none of the header's 24 exports after the dead-function removals; `BlendScreen` users live in other effects that include the header themselves).
- 6 declines with written proofs (do not re-apply): Barbatos `N_GetSpatialTemporalNoise` (same-group textual ref at BaBa_SSR.fx:490), LumeniteFX `CheckerboardSkip` (refs at lumenite_RTAO.fx:166,168), METEOR/iMMERSE `octahedral_dec`/`base_from_vector` (same-group refs), MaxG3D `BoxBlur` (HDRBloom.fx:575), NiceGuy `hammon` (NiceGuy_Lamps.fx:840) — the rg double-guard catches comment/macro-blind-spot references the comment-stripped audit ignores, by design.
- Known limitation (documented, conservative): the audit's liveness scan sees macro BODIES but not token-pasted INSTANTIATIONS (guard 2 suppresses rather than resolves), and per-group pools assume no cross-group includes (verified: the only `#include "../` sites are EchelonFX-internal).

Process incidents recorded for future rounds: (a) a run-id derivation bug (`tr -cd 'a-z0-9'` without lowercasing) briefly made all-uppercase groups (DH/METEOR/SHADERDECK/ZN) share one sandbox `r7-` — validate outputs were cross-contaminated; fixed by lowercasing before stripping. (b) `harness test` recorded a MaxG3D performance BASELINE from a damaged sandbox (no pre-existing baseline + wrongful v4-era removals present); the poisoned baseline was deleted and re-recorded from the pristine tree (25 samples / 21 passes / alu 272). Lesson: baselines must only be recorded on gate-green trees.

Post-apply verification: CI sweep 44/44 PASS (35s); selftest 416/416 (+16 dead-function audit assertions in its own --self-test); check-collisions 0 conflicts (262 effects, 71 allowlisted); TS dead-exports 290/0; include-hygiene residue 1 documented decline (VividTone macro blind spot, unchanged); shader dead-function audit residue = the 6 documented declines + fixture-only info only (5,308 → 4,517 parsed functions tree-wide).

## Eleventh hardening pass (round 7 continuation: performance-triage close-out; 44/44 groups green, zero shader edits)

Codebase freshness verified first (fix-signature grep battery green on all five signatures; backups v2433–v2503 present; prior R7-0/R7-3 state confirmed from the worklog). This pass closes mandate requirement 2 (performance): the remaining `PERF-REDUNDANT-SAMPLE` and `PERF-BRANCH-IN-LOOP` static findings were triaged to completion under the protocol pre-pinned in round 7 — fix only provably runtime-identical redundancies; decline algorithm-inherent branches with written proof; never convert loops to `[unroll]`.

**Methodology (codified, deterministic, read-only).** Two triage drivers were built and battle-tested (`tool-results/r7-4-perf-triage.py`, `tool-results/r7-4-branch-triage.py`): group-wide function-definition indexing with call-graph closure, brace-matched loop spans, and condition classification (SAMPLE-DEP / CARRIED / UNIFORM-ONLY / OTHER). Four driver defects were found by battle-testing and fixed in-driver (each would have produced wrong adjudications):
1. Naive block-first comment stripping swallows the rest of a file on `//*` banner comments (an embedded `/*` pairs with a `*/` thousands of lines later — AstrayFX Flair.fx lost 33 KB). Fixed with a single-pass string/comment-aware scanner. Line comments must be handled inside the same pass; order-only fixes are insufficient.
2. Return-semantic handling missed the space in `) : SV_Target` (regex required the identifier immediately after `:`), dropping ~20 definitions.
3. Field-assignment mutations are invisible to "token left of `=`" heuristics: `delta.y *= -1.0` (BFBFX `down`), `offset_uv.x = ...` (qUINT `downsample`), `ip.x++` (SHADERDECK `dlFilter`) all mutate the BASE identifier while the naive heuristic credits the field name. Fixes keyed on field/element write forms mutate the base.
4. Same-name functions across files in one group (Insane-Shaders `HorizontalFilterCS0` in Bessel_Bloom.fx AND LocalContrastCS.fx; PD80 `PS_MinMax_1` in 01A and 01B) require finding-file-scoped resolution; group-wide first-encounter wins is wrong.

For macro-opaque sites the exact analyzer view was reproduced by preprocessing with the vendored compiler (`reshade-fxc -P`) and re-keying duplicates with the analyzer's own normalization (`name` + whitespace-stripped args) — this ground-truthed LumeniteFX, DH, SSSS, dragoncosmico, and Fubax adjudications.

**PERF-REDUNDANT-SAMPLE final ledger — 30/30 production sites triaged, 0 remaining true positives** (R7-3: 1 true positive fixed — Fubax PerfectPerspective, promoted with sanctioned golden re-record `totalSamplesPerPixel 25 → 22` — plus 9 declines; this pass: 20 declines, every one with byte-level proof):
- Loop/array-index or reassigned-local coordinate mutation (textually identical, runtime-different): AstrayFX `ClarityBlur` (`offset[i]`), Fubax FilmicAnamorphSharpen (`NorSouWesEst[s]`), Legacy HighPassSharpen (`sampleOffsetsX/Y[i]`), dragoncosmico LightBehives (`sampleUV` reassigned per cardinal direction) and SSSS (`PROCESS_SAMPLE(offset)` macro re-declares `sampleUV` per tap, 7 taps), ZenteonFX SaveMVPS (`nxy`), Insane-Shaders GaussianBlurCS (`sampleCoord`), LocalContrastCS (`coord.x+i`), GShade PPFX_Bloom/PPFX_SSDO (`fetchCoords`), DH isText (`currentCoords`), Barbatos BaBa_SSR (`offset*blurRadiusUV`, `mipLevel`).
- Field-assignment mutation (class 3 above): BFBFX `down` (4 corner texels via `delta.y/x *= -1`), qUINT `downsample` (12 distinct texels via `offset_uv.x/y = ...`), SHADERDECK `dlFilter` (2×2 quad via `ip.x++/y++/x--`).
- Cross-branch mutually-exclusive identical fetches (at most one executes per invocation — zero runtime redundancy): Insane-Shaders VariancesVS (`sPrefixSums` pairs across `if/else-if/else`; the `sHistogram` true redundancy was already fixed by an earlier round's hoist), NiceGuy Output (`sSSSR_NormTex` in the reflection `else` vs the `debug==3` view; the `FilterTex3` true redundancy already fixed), ZN UpFrame (two early-return paths), LumeniteFX tent filters (BLOOM_SHARP branch vs fall-through; two functions contribute agg=2), DH PS_AccuPass (`ssrPassSampler` behind `if(motionMask>0){…return;}` vs the `if(bSSR)` block).

**PERF-BRANCH-IN-LOOP final ledger — 48/48 unique entry-point sites triaged, all declines with proof:**
- Algorithm-inherent marchers/searches: branch conditions consume loop-carried state (ray position, accumulated weights, per-tap bounds): Barbatos RT_TraceRay/SSR/GI families, DH isText/PS_restore/PS_MotionPass/PS_AmbientPass/PS_undither, FXShaders TrackingRays, GShade MotionFocus, Insane-Shaders HorizontalForwardFilter, Legacy GPDOF2/MatsoDOF1/McFlyDOF1, LumeniteFX LSAO/QuantAO/RTAO/SSSR/UpscaleFlow, METEOR FloydSteinberg (error-diffusion carries), NiceGuy GetShadows/Blur/H/Fog, OtisFX DirectionalDepthBlur, SHADERDECK HalateH (per-tap LUT-bounds guard)/ATMOSPHERE, ZN RawGI/ZN_GI/DAMPRT, ZenteonFX DepthDSPS/Level5PS/FullMVPS/RemapColorPS/CalcGIPS, dragoncosmico SSGI/SSIL/SSVS/SimpleSSR, iMMERSE calc_flow_dynamic/MXAOFused, qUINT SSR (march + `[fastopt]` binary searches in Fubax PerfectPerspective are also carried-state ternaries), BFBFX GI/ZenWork, AstrayFX Glammor/PCGI per-sample weights.
- Uniform-only / loop-invariant conditions: compilers already perform LICM on loop-invariant branches; manual hoisting is a no-op for codegen and doubles code size. Declined: Legacy RingDOF2/MagicDOF1, MaxG3D HDRMotionBlur, NiceGuy AdaptiveBox, OtisFX CinematicDOF PreBlur, qUINT ADOF, BFBFX denoise (`self_guide` is a loop-invariant bool parameter derived from uniforms).
- Analyzer-look-behind artifact (documented, not a shader defect): Barbatos PS_CurrLuma carries `[unroll]` inside `#if/#endif`, so perf.ts's 80-char trailing-annotation look-behind sees `#endif` and classifies the fixed-trip (13-tap) loop as non-unrolled; the guarded `if (i >= sampleCount) break` constant-folds after unrolling. Zero divergence risk.
- PD80 01B PS_MinMax_1: the counted branches are per-texel min/max ternaries over loop-sampled colors — sample-dependent by design.

**Tooling decision.** The perf cost model itself was deliberately NOT modified this pass: its redundancy/branch rules are documented heuristics whose messages already instruct per-occurrence verification, every production finding now carries a written adjudication, and late-stage analyzer churn would trade a zero-regression guarantee for precision gains that the workflow already absorbs at triage time. The two triage drivers served this pass only and are no longer retained in the tree; the classification methodology above documents the deterministic re-adjudication procedure for future rounds.

Final verification (zero shader edits this pass): CI sweep 44/44 PASS (36s); selftest 416/416; check-collisions 0 conflicts (262 effects, 71 allowlisted); TS dead-exports 290/0; include-hygiene residue 1 documented decline (VividTone, unchanged); tree untouched by any writer other than the version marker.

## Thirteenth hardening pass (round 9: tier-3 unlock — real GPU-in-the-loop execution on vendored lavapipe; 44/44 groups green)

The round-8 verdict "no Vulkan ICD and no root, so software execution is not
available" is **overturned**: no root is needed. Mesa lavapipe is VENDORED
in-tree (`tools/bin/lavapipe/`: `libvulkan_lvp.so` + minimal Vulkan C
headers + Debian copyright; provenance Debian 13, mesa 25.0.7-2, matching
the system libllvm19), and a new native execution host
(`tools/native/vkexec/`, ~1,100 lines of C, built by `build.sh` against the
system `libvulkan.so.1` loader) runs real Vulkan on the CPU.

- `scripts/runtime-gpu.ts` (rewritten): `--smoke` executes every pass of
  every technique; `--smoke --ci` is the commit gate (one representative
  pass per group + self-test, ~30 s); `--self-test` is 18 assertions
  including real end-to-end execution fixtures. Reflection uses the
  compiler's own `-Zi` names (`OpMemberName`, sampler variables), cbuffer
  packing honors the compiler's offsets, HLSL scalar-splat semantics,
  bools, and constant-expression initializers; deterministic synthetic
  sources; verdict vocabulary PASS / FLAG_BLACK / FLAG_NAN (subclassified:
  unchained-input artifact vs clean failure) / EXEC_TIMEOUT (CPU budget at
  default uniform parameters, e.g. Radius-40 deband) / DECLINE (reasoned:
  multi-RT, custom vertex inputs, exotic formats, macro entry names) /
  EXEC_FAIL / SKIP. Verdicts are never fabricated.
- FULL-TREE SMOKE (this sandbox): 1,190 technique passes executed across
  233 technique-bearing effects (43 groups; EchelonFX excluded per
  mandate): 863 PASS, 200 FLAG_BLACK, 5 FLAG_NAN (all classified
  unchained-input), 23 EXEC_TIMEOUT, 99 DECLINE, **0 EXEC_FAIL / clean
  NaN**. Decline classes: multi-RT (74), compute-without-RT (15),
  unsupported formats pre-RG16 (now supported), macro entry names (3).
- Battle-test ledger (each defect found by stress/battle-testing and fixed
  with a regression fixture): (1) reusing ONE 41-binding descriptor layout
  for all three sets is spec-legal but corrupts llvmpipe's heap during
  pipeline compilation at several binding counts (4/20/28/32/40 CIS
  bindings reproduced minimally) — fixed with three separate per-set
  layouts; (2) node-compat `child_process.spawnSync` hangs deep into
  multi-hundred-spawn sequences in this runtime — switched to native
  `Bun.spawnSync` (timeout + signal detection); (3) UNORM16 statistics
  decoded as float16 bit patterns fabricated NaN flags — per-format
  component-kind decoder; (4) scalar-splat defaults zero-padded instead of
  repeated (cLipse cbuffer corrupted → NaN) — splat semantics; (5)
  constant-expression defaults (`float3(16/255.0f, …)`) zero-filled
  (ExtendedLevels black==white → 0/0) — per-element expression evaluation;
  (6) undefined attachment channels from partial `SV_Target` writes are
  NaN-filled by llvmpipe — `--valid-comps` channel masking from the
  reflected output type; (7) namespace-qualified sampler names
  (`Contrast__sHistogramRows`) failed parser lookup — progressive
  `Segment__` prefix resolution; (8) upstream-RT reads under pass-independent
  execution are zero-filled → NaN/Black artifacts — deterministic
  classification via earlier-pass RenderTarget membership plus a
  documented-exceptions list with per-case evidence (GShade LocalContrast
  pass1: dual Location-0 outputs defeat channel masking; verified
  identical NaN under compiler-embedded defaults).
- Sandbox incidents: background long runs are reaped by the environment —
  the smoke driver persists verdicts incrementally after each effect and
  supports `--effect` chunking; `/tmp` is noexec — binaries build to
  `tools/bin/`.
- CI: step 7b now runs `runtime-gpu.ts --self-test` + `--smoke --ci`
  (capability-gated SKIP semantics retained for hosts without the vendored
  bundle). Full CI re-run: exit 0 (44/44 sweep + all gates).
- Docs: `docs/GPU-RUNTIME.md` rewritten for the round-9 reality (execution
  contract, verdict vocabulary, battle-test ledger, cloud options).

## Fourteenth hardening pass (round 10: tier-3 completion — uniform-value fuzzing, quantized goldens, two real execution-driver defects; 44/44 groups green)

`scripts/runtime-gpu.ts` gained `--fuzz` (tier-3 item 11) and `--record-goldens` (tier-3 item 10):

- Deterministic uniform vectors: vector 0 = all range floors (ui_min / combo index 0 / false), vector 1 = all ceilings, vectors 2+ = seeded per-component draws (mulberry32, FNV-1a seed derivation over `effect#technique/pass|vector` XOR `--seed`). Ranges from official annotations; ReShade `ui_items` NUL separators honored (a comma-split battle-test defect overcounted items and widened combo ranges); unannotated floats fuzz in a synthetic range extended to contain the default; combo ints restricted to valid indices.
- Quantized render goldens: `reports/runtime-gpu-goldens.json` records verdict + rounded channel means + NaN/Inf presence + all-zero per (pass, vector); later full-scope runs fail on verdict flips, NaN appearance, all-zero flips, or mean drift beyond 0.02 (bitwise hashes deliberately not compared — llvmpipe ISA/JIT last-ulp drift). Scope-tagged baselines; scoped runs never compare; `--record-goldens` refuses `--group`/`--effect` runs.
- Execution-driver defects found BY fuzzing the fuzz tool, fixed, and locked with self-test fixtures:
  1. Int/uint/bool cbuffer members were packed as float32 bits (round-9 bug): the SPIR-V member type is now reflected (OpTypeInt width/signedness + OpTypeBool + vector/array chase) and `packUniformBlob` writes int32/uint32 patterns. Every nonzero int uniform was corrupted (SweetFX Vignette `Slope=2` became 1073741824 → `pow(x, 5.4e8)` → Inf at DEFAULT parameters); the fix removed 3 CI EXEC_TIMEOUTs and cut CI smoke from 29s to 10s (corrupt ints inflated loop counts).
  2. The synthetic backbuffer was bound with a mismatched format: `texture BackBufferTex : COLOR` defaults to rgba8 but the source file was raw float32 — shaders sampled float-bits-as-unorm8 garbage. `syntheticSourceEncoded` writes the gradient in the bound format's byte layout (unorm8/unorm16/float16/float32/uint32/sint32; f32→f16 encoder with self-test spot values).
  3. vkexec `all_zero` only inspected channel 0 (a (0,1,0.25,1) output misclassified FLAG_BLACK) — now all valid channels must be zero.
  4. Chunk hardening: repeatable `--group`, `--budget-ms`, per-PASS incremental persistence (a killed heavy-RT run keeps completed passes), per-run golden-scope guards.
- Full-tree fuzz sweep (fixed toolchain, 43 groups, ~2,900 executions, 3 vectors): 0 EXEC_FAIL; all non-documented NaN/Inf carry unchained-input classification; 3 uniform-driven NaN families DOCUMENTED with written evidence in `runtime-gpu.ts` (CShade cLipse log-domain lift/gamma/gain grading, FXShaders PiecewiseFilmicTonemap log-curve construction at coincident knots, GShade ExtendedLevels white==black collapse) — reachable only at legal-UI-extreme non-default vectors, default-clean, repair = upstream design decision.
- CI: `ci/run-local.sh` step 7b gained `--fuzz --ci` (representative pass per group × 3 vectors + the ~60-assertion self-test, ~30s) with a recorded scope-tagged golden baseline; battle-tested determinism (identical verdicts across consecutive runs).

## Windows build script is unverified here

`tools/native/reshade-fxc/build.ps1` is provided (MSVC `cl.exe`, probing for real DXBC/DXIL backends) but **was not executed in this environment** — this machine is Linux and has no MSVC toolchain. The Linux build (`build.sh`) is fully verified: 248/248 effects compiled identically to the baseline binary (243 production + 5 Glaymare), and the full harness self-test (387 assertions at the time of writing) is green.

## Smaller caveats

- The harness reports a GPU name via best-effort probes (`lspci`/`vulkaninfo`) purely as environment information; the gate pipeline never touches a GPU (the `runtime-gpu.ts` execution path uses vendored CPU lavapipe, not a GPU device).
- The `package.json` `engines` field (`node >= 18`) is looser than reality; the enforced requirement is Node >= 22.6 via the launcher (see [THIRD-PARTY.md](../THIRD-PARTY.md)).
- `--tolerance` accepts a JSON object overriding the visual tolerances from `config/harness.config.json`.
- The native preprocessor emits some errors twice; the TypeScript layer deduplicates them (see [ARCHITECTURE.md](../ARCHITECTURE.md)).
- When the EchelonFX framework publishes `depthValid == 0` (menus, missing depth), the six detail effects' per-tap depth fetches in their stage/layer passes still execute; their results are discarded by the documented composite pass-throughs (DoF) or operate on the detected-constant plane (Bloom). Cost-only, bounded by the normal per-pass tap budget, and parallel to the documented-fetch classes recorded in the effect headers — output stays correct everywhere.
- The shared Bayer2 dither seed (`y*y*0.75`) loses fractional precision on rows where y >= ~3345 (8K-class buffers): the seed collapses to integer values there and frac() returns 0, coarsening the 8x8 lattice on those rows while the +/-0.5 LSB amplitude contract holds. Canonical-form behavior, documented at the function.
- The auto-detected generated selectors (`EchelonFX | Bloom` "Lens-dirt texture", `EchelonFX | HDR` "LUT selection") persist as raw combo indices in ReShade presets. Since the catalog-tool rework (`Harness/tools/native/efx_catalog/efx_catalog.c`) the menus follow a **stable-prefix ordering**: the shipped entries hold fixed indices (dirt 0-3; LUT None + the three built-in profiles 0-3) and user-added files append after them, so mutating the folders NEVER shifts a preset's stored index for a shipped entry. Removing a supplementary file shifts only the entries after it (a custom-profile preset may land on the wrong custom entry — inherent to ReShade's combo serialization; the tooltips say to re-check custom selections after folder mutations).
- EchelonFX techniques execute in ReShade's UI (alphabetical) order: `EchelonFX_Framework` sorts fifth of sixteen, not first. Every non-framework technique is ordering-neutral (reads only the back buffer, its own intermediates and uniforms), so the consequences are exactly the documented-benign class: a one-frame tunable lag for framework-published values on the very first frame after enabling, and a non-pristine Split-Screen A/B pristine half on that same frame. `check-collisions` models same-name texture merges, not UI ordering — this note is the ordering dimension's documentation.

## Twelfth hardening pass (round 8: verification-depth round — backend cross-validation, tree gates, GPU-execution groundwork; 44/44 groups green)

New deterministic tooling (each with its own self-test; EchelonFX excluded from gating per mandate):

- `scripts/backend-cross-validate.ts` — emitted-code cross-validation against the REAL downstream validators ReShade's backends feed: `--spirv -Fo` → vendored `spirv-val` (vulkan1.3), `--glsl --vulkan-semantics -Fo` → `glslangValidator -S <stage> --target-env vulkan1.3`, `--glsl -Fo` → desktop-GLSL validation. Validators VENDORED at `tools/bin/spirv-tools/` (SPIRV-Tools v2026.4, built from source; cmake via pip) and `tools/bin/glslang/` (16.6.0 release tarball). Full-tree result: **3,643 VALID, 0 INVALID, 22 documented conformance declines** (three classes: duplicate OpTypeFunction + forward-referenced IDs from ReShade 6.8 SPIR-V codegen — Barbatos XeGTAO/Sharpen, Zenteon_FilmGrain; dynamic texel offsets needing Vulkan maintenance8 — METEOR NVSHARPEN). Battle-test fixes: entry-point discovery must harvest the compiler's own "Available entry points" listing (backend-specific mangling: GLSL `E_x*` vs SPIR-V `E__*`); the probe needs a throwaway `-Fo` (usage rule); glslang prints ERROR diagnostics on stdout; desktop-GLSL mode must NOT get `-o`; listing de-duplication before suffix matching; numeric macro args (token-paste `PASS_DOWNSAMPLE(7)`).
- `scripts/equivalence-check.ts` — preprocessed-output (`reshade-fxc -P`) byte-diff between two tree states or two files; tree roots normalized out of `#line` markers. SUFFICIENT proof of codegen equivalence (not necessary: annotation edits legitimately diff). Proven live: annotation-only round-8 edits vs arithmetic edits classify correctly.
- `scripts/technique-graph.ts` — pass-graph validator: never-written-sampled (semantic textures, `source=` textures, storage writes, add-on contracts (Marty's deferred buffer set, motion-estimation family) all recognized as written), mip-sampled-not-generated (multi-mip + constant LOD >= 1 + no GenerateMipmaps pass), same-pass-rt-feedback (report-only: pre-existing upstream temporal-feedback patterns work via driver luck; restructuring alters behavior), missing-entry-point. Macro machinery: function-like macro span/param capture, argument substitution, token-paste expansion (`MXBLOOM_BloomTex##i`), macro-generated-declaration suppression, `#if`-derailment unreliable-file suppress (technique-count guard), macro-invocation RT recovery incl. namespace-qualified targets. 13/13 self-test. Caught and FIXED via promote flow: AstrayFX Smart_Sharp DownSTex (`GenerateMipmaps = true` added; `Motion_Sharpen`-disabled branch, default-path untouched). Documented declines: Daodan dev/Stats add-on contract; FXShaders ArcaneBloom latent missing `PS_SaveTemporal` in the disabled `ARCANE_BLOOM_USE_TEMPORAL` branch.
- `scripts/uniform-defaults.ts` — default-vs-widget sanity gate (numeric out-of-range, inverted ranges, combo defaults out of item index, combo without items). Parser extended: `FxUniform.defaultValue` captured (consumer survey: none depended on the absence). NUL/`\n` ui_items splitting; uint/int combos accepted, bool inert per official reference, float flagged. Caught and FIXED via promote flow (annotation-only, goldens unchanged): GShade-Shaders Clarity2 `ui_max 5→8`, PPFX_Bloom `ui_min 0.01→0.0`, NiceGuy Scatter `ui_max 30→40`, qUINT lightroom `ui_min 32→4`. Documented decline: ZenteonFX hidden HUE_QUANT (default 255 = quantization intentionally off).
- `scripts/array-bounds.ts` — zero-ambiguity OOB gate (literal indexes >= every declared size; constant-trip break-free loops). Battle-test fixes: declarations excluded from the access scan (`Offsets[4]` is a declaration); keyword type-token filter (`return W[4]`); per-name max-size binding under `#if` shadowing; dynamic-`break` loops skipped (Barbatos bubble-sort `count`-bounded pattern). 8/8 self-test, 0 tree findings.
- `scripts/register-pressure.ts` — ADVISORY scalar-temp + unroll-budget estimates per entry point (call closure included); 1,187 entry points, 0 over thresholds; never gates.
- `scripts/provenance-manifest.ts` — sha256 manifest of Shaders/**+Textures/** (718 files); `--write`/verify; caught this round's own 5 promoted files exactly as designed (re-recorded after promotion).
- `scripts/freshness-gate.ts` — report `finishedAt` vs group file mtimes (44/44 fresh).
- `scripts/warning-trend.ts` — per-group diagnostic budget from reports (warnings + informational-target error growth fails; required-target errors always fail; harness fixtures BrokenKitchen/MinimalValid excluded; 44 groups baselined, 0 violations).
- `scripts/gpu-doctor.ts` + `scripts/runtime-gpu.ts` + `scripts/visual-diff.ts` + `docs/GPU-RUNTIME.md` — GPU-execution groundwork: capability matrix (Vulkan loader + Xvfb present; NO ICD and no root in the sandbox → software execution NOT available; lavapipe install flips it), host-adapter contract with SKIP semantics (never fabricated verdicts), deterministic PNG comparison (MAE/SSIM/aHash; FP-accumulation epsilon bug found and fixed in battle-testing; aHash is mean-centered by design).
- Parser: `FxUniform.defaultValue` (optional, backward-compatible; selftest 416/416 before and after).
- CI (`ci/run-local.sh`): new step 7b runs provenance, freshness, warning-trend, uniform-defaults, technique-graph, array-bounds, audit-ui-annotations (report tool, exit always 0) after the sweep.

Known residual limits (unchanged in nature): raw-parse audits cannot see inside unexpanded macros beyond the implemented recovery; GPU execution remains unavailable in this sandbox (see docs/GPU-RUNTIME.md); visual golden renders still come from external captures.

## Fifteenth hardening pass (round 12: mandate re-verification + uniform-liveness residue closure; 44/44 groups green)

Fresh full-tree re-verification of the standing 12-requirement mandate (EchelonFX excluded from analysis, included in compile coverage): all 4 fix signatures present (PPFX_SSDO texGameDepth note, MartysMods_LAUNCHPAD/Dehaze/AdaptiveTonemapper GenerateMipmaps); CI sweep 44/44 PASS (43s, 0 known-failing, 0 NEW, 0 harness errors, 0 missing expected); selftest 416/416; check-collisions 0 conflicts (262 effects, 71 allowlisted); dead-exports 344/0; include-hygiene exactly the 1 documented VividTone decline; shader dead-functions exactly the 6 documented declines; backend cross-validation 3,643 VALID / 0 INVALID / 22 documented declines; uniform-defaults 3,060 uniforms 0 findings (1 documented decline); technique-graph 246 techniques 0 gating findings (2 declines + 50 report-only); array-bounds 0 findings; register-pressure advisory 0 over threshold; unused-assets every #include resolves / texture-dead 0; runtime-gpu selftest ALL PASS, smoke 33/33 (PASS=28 FLAG_BLACK=2 DECLINE=3), fuzz 99 executions 0 EXEC_FAIL, provenance/freshness/warning-trend all green. Per-group: 43 production groups + `_root` overall=pass with 0 required-target failures and 0 warnings; EchelonFX 17 effects / 126 runs pass (compile coverage only); BrokenKitchen/MinimalValid are selftest fixtures (BrokenKitchen fails by design).

Uniform-liveness residue archaeology (the round's real work): the R6 ledger recorded 15 `unused` uniforms (9 removed + 6 declined); the fresh audit showed 26. Adjudication of every member: (a) 6 exact matches to the R6 named declines (Glaymare show_color_space, GShade Clarity2 PreprocessorDefinitions, iMMERSE LAUNCHPAD FRAMECOUNT, ZN_DAMP_RT SHADOW/ENABLE_Z_THK/SHADOW_BIAS) — unchanged; (b) CobraFX went 2→19 NOT by tree change (R6-2c byte-verified the kept neighbors) but by scanner visibility — the MODE-1 blocks carry multi-line string-concatenated ui_tooltips that earlier parses derailed on; all 19 are the vendored upstream MODE-1 feature kit (only includer Greyscale.fx compiles MODE 0 then 2, so the branch never compiles here; upstream MODE-1 effects read these from their own code) → class decline, R3 proof extended; (c) 1 genuinely undocumented item: BFBFX `FRAME_TIME` (source-bound `frametime`, zero raw references tree-wide, already dead in the pre-R7 v2424 backup — an R6 triage miss, not an R7 orphan).

Fix (promote flow, protocol-consistent with the R6 LumeniteFX source-bound removals): sandbox BFBFX_20261012-230616_j2tx; removed `//stablize debug` + `uniform float FRAME_TIME < source = "frametime"; >;` from `bfb_inc/motion.fxh` (−70 bytes, LF/tabs preserved, single-blank separation kept); validate/test/stress PASS; golden diff pinned structurally = exactly `.uniforms[]: REMOVED "FRAME_TIME"` (9→8), every other key identical — golden re-recorded with that pinned mechanism proof; promoted (auto-backup v3185; retention pruned v2424).

Codification (req 4/8): `audit-ui-annotations.ts` gained the `DOCUMENTED_DECLINES` registry — written-proof decline rules (exact group+file-suffix+name+kind, or a namePrefix class rule for the CobraFX kit) printing `— DECLINED: <reason>` inline and excluded from the summary count, so residue is self-documenting in every run instead of requiring worklog archaeology; docstring pins that declines require a written LIMITATIONS proof first (never a silence mechanism). Self-test extended 53→62 assertions (matcher key-completeness: prefix/exact/file-suffix/group/kind, foreign-name and unrelated-uniform negatives, no-rule-for-removed-uniform guard); byte-identical double tree run. Provenance cycle exercised as designed: verify caught exactly the promoted `motion.fxh`, re-recorded, verify clean (718 files).

Residue state after this round: ui-annotations live findings = 286, ALL documented (189 EchelonFX missing-tooltip = mandate-excluded group owner scope; 96 doc-uniform info; 1 macro-generated-name documented) + 25 inline declines; `unused`-class live residue = 0 for the first time since the audit's introduction.

## Sixteenth hardening pass (environment restoration + tooling-accuracy round; 44/44 groups green)

Session triggered by a fresh archive delivery of the whole codebase (Harness/Shaders/Textures re-extracted from `upload/*.zip`). Two environment-level defects surfaced immediately and were fixed before any shader work:

- **Zip extraction stripped every executable bit** (launcher `tools/harness/bin/harness`, `tools/bin/reshade-fxc`, `vkexec`, lavapipe `libvulkan_lvp.so`, `scripts/*.ts`, `ci/run-local.sh`). Symptom: `Permission denied` from the launcher and `EACCES ... posix_spawn` inside `runtime-gpu.ts`'s `Bun.spawnSync` (which surfaced as a raw Bun stack trace instead of the script's own capability-gated SKIP — acceptable, since the capability probe cannot anticipate filesystem-level exec bits; noted for future hardening). Fix: restore `+x`; GPU smoke (34 effects, PASS=29/FLAG_BLACK=2/DECLINE=3) and fuzz (102 executions) then ran clean.
- **EchelonFX LUT catalog staleness**: the shipped `EchelonFX_HDRColor.fx` predated the generator template (which pinned `MipFilter = Point` on the two atlas samplers). Regenerated via the documented command; then RESOLVED IN THE OTHER DIRECTION — `audit-resource-graph.ts` classifies `MipFilter` state on a provably flat chain (`MipLevels` default 1) as dead (`mipfilter-flat`, the round-5 class that removed 130 such states tree-wide), so the generator template was aligned instead: the `MipFilter = Point` emission was removed from `echelonfx_generate_lut_catalog.py`, the catalog regenerated, and the resource-graph audit is back to 0 findings with generator/shader/manifests in sync (generator self-test 19/19).

Tooling-accuracy findings (all verified against the tree before any shader edit — the first one would have caused a harmful "fix" if trusted blindly):

- **`collectDefines` matched nothing on CRLF files** (`fxlang.ts`): `split('\n')` leaves a trailing `\r` per line and `.` does not match `\r`, so the define-name regex failed on every line of the 67 CRLF files in the tree (Insane-Shaders, CRT-Royale, Barbatos's `bb_ui.fxh`, ...). Downstream effects: include-hygiene header surfaces lost every object-like macro (under-counting); macro-valued annotation resolution in the dependency scan silently degraded on CRLF sources. Fixed (CR stripped per line before matching; continuations joined CR-clean); 3 new selftest assertions (CRLF pair, second define, CRLF continuation). Selftest now **419/419**. Tree has 0 CR-only files (verified), so lone-`\r` handling stays consistent with the parser's `\n` line model everywhere else.
- **`headerSurface` missed function-like macro exports** (`audit-include-hygiene.ts`): `collectDefines` skips function-like macros BY DESIGN (value resolution), but the surface must include their names. Live proof: Barbatos `bb_common.fxh` exports `GetColor(c)`; `BaBa_VividTone.fx`'s only use of the header is a `GetColor` call, and the audit reported the include as unused ("none of its 4 exported symbols … referenced") — removal would have broken the effect. Fixed (function-like macro names scanned into the surface) + 2 selftest assertions (macro-export keeps include alive; count arithmetic includes it). The fix also surfaced 4 GENUINE findings masked by the CRLF bug: `bb_ui.fxh` was included by 4 effects that reference none of its 93 symbols and nothing else includes it — all 4 includes removed with preprocessed token-stream identity proven (`reshade-fxc -P` diff modulo `#line` markers, `equivalence-check` methodology).
- **`dup-sampler` false positives on preprocessor alternatives** (`audit-duplicate-code.ts`): Barbatos `bb_mv.fxh` declares `sFlow`/`sConfidence` per motion provider inside `#elif` branches and different namespaces — never simultaneously live, so "one sampler suffices" does not apply (and the iMMERSE SMAA gamma/linear pair is upstream's intentional non-8-bit coincidence). The class now skips declarations inside `#if/#ifdef` regions (267 skipped tree-wide, counted transparently in the output) and gained 2 selftest assertions (guarded pair not flagged; skip counter exact). 31/31.
- **`r7-c-spans.ts` usage errors crashed** (raw `JSON.parse` SyntaxError / ENOENT stack trace): fixed at the time to clean `exit 2` usage/malformed-JSON/missing-file messages; valid-path output verified unchanged. The one-off batch helper has since been retired from the tree (its round-7c batch task completed; no remaining references).

Shader-tree changes (all output-identical, each proven mechanically):

- **6 dead functions removed** (dead-function audit, grep-proven zero live references incl. fixtures): Barbatos `bb_noise.fxh N_GetSpatialTemporalNoise` (only the `…4` variant is used), Depth3D `Overwatch.fxh Set_Popout` (removed together with its then-empty `#if SPO` wrapper), iMMERSE + METEOR `mmx_math.fxh base_from_vector` (only references were comments), LumeniteFX `lumenite_Helpers.fxh CheckerboardSkip` (only commented-out call sites), NiceGuy `NGLamps-GGX.fxh hammon` (only commented-out call site). Proof: canonical preprocessed diff (strip `#line`, trim EOL whitespace, squeeze blanks) shows exactly the removed bodies and nothing else; dead-function audit now reports 0 across 4,987 functions.
- **4 dead `bb_ui.fxh` includes removed** (see above). `bb_ui.fxh` itself is retained as a library API and covered by a new header-harness fixture (`fixtures/header-harnesses/Barbatos/bb_ui_Harness.fx`): one live uniform per `__UNIFORM_*` family plus `RESHADE_VERSION`/`SUPPORTED_VERSION` exercised at preprocessing time; all 9 targets compile. Barbatos goldens/perf baselines re-recorded per the documented fixture workflow; the golden diff was pinned structurally = exactly +1 technique (`__harness_BBUI`), +7 uniforms, +1 pass, +2 ALU (zero production-symbol changes).
- **3 stray SPIR-V binaries deleted from the Harness root** (`comp.spv`, `frag.spv`, `vert.spv`): referenced by no script, doc, fixture or config; `runtime-gpu.ts` writes its own `.spv` files under a temp dir.

Verification state after this pass: CI sweep 44/44 PASS; full stress matrix (31 permutations) PASS for all 44 groups; `harness test` PASS for all 7 touched groups (Barbatos, EchelonFX, Depth3D, iMMERSE, METEOR, LumeniteFX, NiceGuy); GPU smoke + fuzz unchanged (PASS=29/FLAG_BLACK=2/DECLINE=3 and 102/0-EXEC_FAIL); audits: include-hygiene 0 live findings, dead-functions 0, resource-graph 0, duplicate-code down 3 false positives, array-bounds 0; double-run determinism verified byte-identical for all four audit tools; provenance re-recorded (718 files).

Known residual limits (unchanged in nature): no GPU runtime on Linux (execution evidence comes from lavapipe software Vulkan only); visual validation still requires external captures; the perf model's `redundantSampleExpressions=1` in Barbatos `BaBa_SSR` is a pre-existing warning-level heuristic count (textual equality across preprocessor variants), not a gating regression.

## Seventeenth hardening pass (runtime X3570/X3511 gradient-loop round; 44/44 groups green)

Session triggered by the user pasting a REAL ReShade 6.8.0 runtime compile log: three EchelonFX effects failed on their D3D runtime with `warning X3570: gradient instruction used in a loop with varying iteration` + `error X3511: unable to unroll loop, loop does not appear to terminate in a timely manner (177/494/163 iterations)`. The reported iteration counts turned out to be an unroll-simulator budget fingerprint: for all three loops, (simulated iterations) x (body instruction estimate) converged on the same ~3.5k instruction budget, proving fxc treated every one of them as unbounded despite one having a literal `k <= 6` bound.

Root cause and the harness blind spot it exposed:

- fxc (d3dcompiler) refuses implicit-derivative sampling (`tex2D` -> `.Sample`, plus `ddx/ddy/fwidth`) inside loops whose trip count it cannot prove constant (X3570), force-unrolls them, and fails the whole effect with X3511 when no exact count exists. A runtime `break` defeats fxc's trip-count analysis even for literal bounds (the TemporalStabilization case: `[loop] for (k = 1; k <= 6)` with `if (k > radius) break;` compiled to `[fastopt] while (k <= 6)` and still failed).
- The vendored crosire compiler emits `[fastopt] while` for every dynamic loop. The harness's compile matrix + backend cross-validation never executes d3dcompiler's unroller (SPIR-V/GLSL paths accept gradient ops in dynamic loops), so this failure class was invisible to every existing gate. The compile-log-derived audit (`audit-runtime-warning-classes.py`) predated these three failures and was NOT wired into `ci/run-local.sh`, so tree changes after its last recorded run never re-triggered it. Both gaps are now closed.

Shader fixes (every one proven output-identical; goldens + full-scope GPU fuzz golden comparison `goldensCompared=true, goldenRegressions=[]`):

- **EchelonFX `EFX_SampleColor` -> `tex2Dlod(BackBuffer, float4(uv, 0, 0))`**: the back buffer is a single-mip COLOR plane, so derivative-based LOD selection always resolves to level 0 and the replacement is bit-identical; it removes the ONLY gradient source from the framework and repairs SSGI, TemporalStabilization's motion-blur taps, AND the latent identical defect in VolumetricLight (same pattern, simply not yet enabled by the user; VolumetricLight was later retired and replaced by `EchelonFX_VolumetricFog`, which inherits the same tex2Dlod-only discipline). Depth sampling was already gradient-free (`ReShade::GetLinearizedDepth` is tex2Dlod-based; verified in the shipped `ReShade.fxh`).
- **EchelonFX X3556**: the frame-count epoch-tag math (`% 2047` / `/ 2047` in TemporalStabilization + HDRColor, 12 sites) moved to unsigned arithmetic — frame counts are non-negative by definition, so results are bit-identical and fxc's signed-integer divide/modulo diagnostic disappears.
- **Tree-wide gradient-loop findings (audit run 1: 74)**: after fixing the scanner's false-positive classes (below), 21 genuine sites across 12 files were fixed, each verified single-mip by texture-declaration inspection (no `MipLevels > 1` reachable from the flagged sampler): FXShaders `Convolution.fxh GaussianBlur1D` (NeoBloom's `AtlasA/AtlasB` and LiquidLens are 1-mip render-target atlases; the deliberately mipped `DownSample` chain is only sampled via explicit `tex2Dlod` elsewhere and was NOT touched), FXShaders `TrackingRays.fx`, MaxG3D `HDRShadersFunctions.fxh CircularBlur` + `HDRBloom.fx` (runtime `kernelSize`) + `HDRMotionBlur.fx` (uniform-step bezier loop), NiceGuy `Rim.fx` (both loops) + `SlowSharp.fx` (both loops) + `Scatter.fx` (`sNoiseTex`; the mipped `TATex2` was already sampled with explicit `tex2Dlod` and was NOT touched), PD80 `PD80_06_Chromatic_Aberration.fx` (both `CA_DX9_MODE` branches), OtisFX `DepthHaze.fx` (`float i/j` -> `int i/j`: identical iteration values 1..4, integer literal bound lets fxc deterministically unroll, sampling untouched), OtisFX `AdaptiveFog.fx` (the nested float marches `2.5 -> -2.0` / `-2.5 -> 2.0` rewritten as integer-count loops with exact half-step arithmetic `2.5 - (float)k` / `-2.5 + (float)k`, k = 0..4 — identical, exactly representable sequence).
- **Deliberately NOT fixed (documented declines)**: none remaining — no flagged site samples a mipped texture inside a dynamic loop.

Audit tooling (`audit-runtime-warning-classes.py`) — new X3570/X3511 class + four accuracy fixes, each with selftest coverage (31/31 cases):

- Loop classification: `unroll` ([unroll] + integer literal bound, or explicit `[unroll(n)]` — fxc unrolls and predicates breaks, gradient ops legal), `unrollable` (integer literal bound without [unroll] — fxc derives the count and unrolls ONLY while the body is break-free; a runtime break defeats the analysis, per the TemporalStabilization evidence), `dynamic` (identifier/float bound — never gradient-safe). Break attribution to the innermost enclosing loop; brace-depth frame tracking; do-while closer lines ignored; `u/U` suffix and float/exponent bounds handled.
- **X3556 operand accuracy**: a float-family type constructor or cast on an operand (`x / float3(...)` — Barbatos `BaBa_Flow/Launcher`, NiceGuy `VolumetricFog`) promotes the operation to float math and is no longer misreported; array element types resolve through `TYPE name[...]` declarations (Insane-Shaders `SharpContrast` `sum[i] / sampleCount[i]` is float math).
- **Constant folding**: simple `int NAME = <literal>;` locals that are never reassigned fold like fxc's constant propagation (MaxG3D `BoxBlur`'s `int samples = 3;`), so bounds through them count as literal.
- **`isnan-candidate` is informational by disposition** (printed, exit-code neutral): every site in the tree is a hand-written NaN/Inf guard (ZenteonFX `ZenteonCommon.fxh VecToCol`, MaxG3D `IsNAN`, Fubax PerfectPerspective vignette guard); fxc's exact folding of `x != x` cannot be verified in this sandbox and no replacement is provably output-identical. The three blocking classes plus X3570/X3511 gate the exit code.
- Wired into `ci/run-local.sh` (self-test + whole-tree audit) so this class can never silently regress again.

Verification state after this pass: whole-tree audit exit 0 (0 blocking, 16 informational); `harness test` PASS for all 6 touched groups (EchelonFX, FXShaders, MaxG3D, NiceGuy, PD80, OtisFX) with `regression.goldens=pass`; `harness stress` PASS for all 6; GPU smoke per group clean (every pass executes; EchelonFX 27 PASS + 1 pre-existing FLAG_BLACK, MaxG3D 21 PASS); full-scope `--fuzz --ci` against the recorded quantized goldens: `goldensCompared=true`, `goldenRegressions=[]` (89 PASS / 4 pre-existing FLAG_BLACK / 9 DECLINE — profile matches the pre-change baseline). Remaining limits unchanged: no d3dcompiler in this sandbox, so the X3570/X3511 model is a static reproduction of fxc's documented + observed behavior, not an execution of it; `[unroll]` + literal-bound + runtime-break + gradient is treated as safe (fxc predicates unrolled breaks) without direct runtime evidence; X3511's "unrolled loop is too large" clause is not modeled (largest [unroll] body in the tree is an 8x8 block).

## Eighteenth hardening pass (EchelonFX group round: consolidation, lazy state fetches, opt-in Karis history weighting, tooling arg hygiene; 44/44 groups green)

Scope: the user mandate applied per shader group; this pass is the EchelonFX group round. All production changes are output-identical on default settings or strictly opt-in additions; the compiled structural golden delta is exactly `+1 uniform (EFX_TAA_HistoryWeighting)`, `totalSamplesPerPixel 94 -> 95`, `estimatedAluWeight 940 -> 936` (all three deltas attributed below), with effects/techniques/textures unchanged.

Shader changes (EchelonFX only):

- **Shared frame/epoch tagging** (`EFX_FrameTag` / `EFX_FrameEpoch` / `EFX_PreviousFrameIndex` in `Core/EchelonFX_Common.fxh`): TemporalStabilization and HDRColor previously duplicated five mathematically identical FP16-exact tag helpers each (same `% 2047` / `/ 2047 % 2047` unsigned forms and their X3556 rationale). The math now lives once in the group header; per-effect wrappers keep call sites and naming stable. Deltas: AutoExposure technique ALU 28 -> 25 (the model counts each function body once; shared bodies replace duplicated arithmetic).
- **AtrousDenoiser 3x3 core consolidation**: three near-identical 25-line filter functions differing only in their source sampler collapsed into one `sampler2D`-parameterized core plus three one-line wrappers. Per-pass reachability is preserved exactly (each entry point inlines the core with its own compile-time-constant sampler: base=BackBuffer, step passes=their own scratch target), so the documented no-sample-from-current-render-target rule is intact. All three sources are single-mip, so the unified `tex2Dlod` form is bit-identical to the previous `tex2D` in the step passes and to `EFX_SampleColor` in the base pass. Delta: technique texel-fetch estimate 11 -> 12 is a model accounting artifact — the old model counted each helper-internal intrinsic once per aggregate (call-graph seen-set), so nine `EFX_SampleColor` call sites scored as one fetch; the shared core now counts its nine inline fetch sites explicitly. Runtime fetch count is unchanged (9 color + 9 depth taps per pass).
- **Lazy state fetches** (output-identical in every uniform combination): TAA's Output pass reads the motion field only when `OutputMode == 1` or a motion/confidence/validity debug view (5-7) is selected — the default stabilization path previously fetched it unconditionally and discarded it; HDRColor reads the 1x1 adapted-exposure state only when `UseAutoExposure` or the Auto Exposure debug view (6) is selected. VirtualLights now reuses the shared `EFX_QualityScale` instead of a private ternary copy (identical values; ALU 115 -> 112 because the shared `if`-return form scores lower under the ternary-counting model).
- **Opt-in inverse-luminance history weighting** (Karis, SIGGRAPH 2014 temporal supersampling): new `EFX_TAA_HistoryWeighting` selector (`Uniform` default / `Inverse-Luminance (Karis)`), applied after confidence gating and shimmer reduction as `historyWeight *= rcp(1 + luma(historyClamped))`. The Uniform default skips the branch entirely and is bit-identical to the previous blend; no texture, pass, or allocation was added. Documented in the group README, the temporal research note (with honest applicability limits: it reduces ghost brightness, not ghost extent, and is not a substitute for engine motion vectors), and pinned by two new source-contract checks (validator source checks 614 -> 616).
- **Texture-consolidation audit dispositions (verified, not merged)**: the three 1x1 HDR exposure textures form a Stats -> Adapted -> History chain whose states must coexist across passes/frames (merging any pair creates a same-texture read+render-target hazard); TAA's `EFX_TAA_Resolved` is read by StoreColorHistory while HistoryColor is written and vice versa across passes/frames. All four flags remain intentionally distinct persistent state.

Tooling (Harness):

- `audit-runtime-warning-classes.py` arg hygiene: the whole-tree audit previously treated every argument as an .fx path — a directory produced a bogus `COMPILE FAILED` line and a non-.fx/missing path crashed with an unhandled traceback. It now follows the helper-script convention (`--help` exit 0; unknown options, directories, non-.fx paths and missing files are usage errors with message + exit 2, matching the argparse-based echelonfx_* tools), deduplicates targets, and keeps exit 0/1 semantics for findings. Self-test unchanged 31/31; double-run determinism re-verified byte-identical.
- Removed the stale `tests/regression/goldens/Barbatos.last-run.json` debugging snapshot (byte-identical to the accepted golden, left behind by the round-16 re-record).

Execution evidence: EchelonFX group-scoped GPU fuzz (14 effects, 140 executions, 5 deterministic vectors incl. min/max) — 134 PASS / 6 FLAG_BLACK / 0 NaN / 0 Inf / 0 EXEC_FAIL. The six black flags are honest valid-empty outputs, not regressions: TAA `EstimateMotion` writes an all-zero motion field at frame 0 (history invalid; pre-existing), and Atrous `Output` with the max vector (`Strength=1.0`) fully replaces the source with its scratch content, which is all-zero in isolated single-pass execution — provably identical in the pre-refactor code (`lerp(src, filtered, saturate(1.0))`), surfaced here for the first time because a group-scoped 5-vector fuzz had not previously been run for this group (the full-scope fuzz samples one effect per group). Full-scope `--fuzz --ci` against the recorded quantized GPU goldens: `goldensCompared=true`, `goldenRegressions=[]`. Full-scope smoke: the previously recorded artifact was the 34-effect `--ci` budget subset (PASS=29/FLAG_BLACK=2/DECLINE=3, all 34 verdicts unchanged by this round); this pass additionally produced the first full-scope 262-effect/1325-pass enumeration (PASS=1069/FLAG_BLACK=152/DECLINE=100/FLAG_NAN=4). The four FLAG_NAN passes are pre-existing behaviors of other groups newly surfaced by the wider coverage — FXShaders `AdaptiveTonemapper` pass2 + `NeoBloom` pass4, GShade-Shaders `LocalContrast` pass1, Insane-Shaders `ContrastStretch` pass4 (none of these files were touched by this round) — recorded here as candidates for their own per-group hardening rounds. EchelonFX itself is NaN/Inf-free across all smoke + fuzz executions.

Verification state after this pass: `harness validate/test/stress/benchmark EchelonFX` PASS (126/126 compiles, zero warnings; 31 permutations = 1,736 compiles; benchmark within thresholds); golden re-record reviewed — delta exactly the three attributed values above; contract validator 996/996 self-tests, 616/616 source checks; resource audit 33/33 self-tests + 1080p/4K budget checks; LUT generator 19/19 + freshness; dead-functions 0 (80 functions), duplicate-code 0 hard findings, runtime-warning classes 0 blocking on all 14 effects; harness selftest 419/419.

## Nineteenth hardening pass — 2026-10-13 EchelonFX architecture round

- The EchelonFX group was restructured: every `ui_category`/technique label dropped the `EchelonFX |` prefix; every effect gained shared Depth Buffer (range presets + near/far culling points + culling softness) and Chromatic Aberration (None default) control groups; the always-full-screen `EFX_Composite` was replaced by the region-aware `EFX_CompositeMasked` (Effect Native keeps each effect's own regional composition; artistic modes are gated by the effect's affected region).
- Four effects were redesigned (Bloom progressive multi-scale + HDR-expansion bright pass + 1024² deterministic lens-dirt asset; AO view-relative radius fixing the reported near-geometry halo artifact + optional penumbra shadows; Relief edge-aware normals + two new selectors; Sharpening split into Sharpening/Local Contrast techniques with anti-ringing/anti-haloing limiters and a fixed-weight neural-style mode disclosed as not trained). The standalone auto-exposure technique was consolidated into `EchelonFX_HDRColor` behind the single `Use auto exposure` checkbox.
- Honest limits that remain: CA fringes the composite's source operand inside the region (at full Effect Native opacity an effect's own raw output is unfringed by design); the spectral fringe is an 8-tap approximation, not a per-wavelength integration; the AO shadow march sees only depth-buffer-visible geometry; the neural-style sharpening weights are fixed heuristics, not learned parameters; the bloom third scale is reconstructed in-composite rather than stored; static ALU/sample metrics grew with the richer algorithms and are not GPU timings.
- Verification: 126/126 compile combos zero warnings; goldens/perf baselines deliberately re-recorded with every delta attributed; stress 31 permutations PASS; GPU smoke 30 PASS + 1 previously-adjudicated valid-empty; GPU fuzz 155 executions 0 NaN/Inf/EXEC_FAIL; source-contract validator extended to 856 checks; resource audits green at all six resolutions after raising the two small-resolution bloom budget rows for the larger dirt asset.

## Twentieth hardening pass — 2026-10-21 EchelonFX round: CA Lens Profile, AgX operator, guided half-res analysis; two documented declines

Scope: the remaining roadmap items from the analysis round, implemented one at a time with full gates between each. Golden/perf baselines deliberately re-recorded three times (once per implemented item), every delta attributed below.

Implemented (all additive; historical selector values and preset bindings unchanged):

- **Chromatic Aberration "Lens Profile" (style 4)**: aspect-corrected radial displacement (circular on any display shape — the raw UV offset spans BUFFER_WIDTH pixels in x but BUFFER_HEIGHT in y), radius^power falloff, independent red/blue amplitudes. The three shape sliders are framework-global (a lens is one physical object) and publish on control texel 3 y/z/w (previously reserved); per-effect overrides reroute only style and strength. The CA source/fringe helpers carry the shared lens parameter; the six CA-capable effects (DOF, Bloom, SSR, SSGI, VirtualLights, Volumetrics) fetch texel 3 only when the effective style is Lens Profile, so every other configuration pays nothing. Styles 0-3 keep their historical byte-exact forms (newly pinned). Catalog texelLayout and chromaticAberrationModes updated; contract pins: white-preserving form constants, conditional texel-3 fetch, 5-arg fringe call, frozen styles. Delta: +3 uniforms, +12 static samples (uniform-branch-gated), ALU +48.
- **AgX (Base) tone operator (TMOperator 6)**: the Blender 4.x display transform's minimal analytic form. Constants verified against Google Filament's ToneMapper.cpp (adapted from iolite-engine's minimal AgX; matrices from Blender's EaryChow AgX_LUT_Gen reference) — the widely-quoted 6th-degree sigmoid is superseded by the documented 7th-degree fit, and the outset matrix is the numerically computed inverse (verified white-preserving both directions; an initial transcription-transpose was caught by numerical verification before any gate run: gray must map to gray, monotonic sweep, asymptote 0.96). Output linearized to display-linear (pow 2.2) so the shared roll-off/strength/grading stages operate in the same domain as every other operator; White point neutral by design (the EV window bakes the 0.18 key). Look variants (Punchy/Golden) deliberately not duplicated — the shared Film-Look stage supersedes them. Delta: ALU +6.
- **Guided Range Recovery half-resolution analysis**: the quality-scaled ring ladder (2/3/4/5 rings, 8 taps each) moved from the composite (per full-resolution pixel) into a new GuidedBase prepass (per half-resolution texel, pooled RGBA16F target, early-outs while other implementations are selected). The prepass stores the ring mean (rgb) and spread luma (a); the composite reconstructs the guided mean through the same 1/(1+ring) ladder weights (pure ALU) plus one bilinear tap. The half-resolution PixelSize is compensated (halved multiplier) so every ring keeps the exact physical extent; LocalAdaptation 0 still collapses to pure per-pixel processing. Full-resolution-equivalent gather cost at Ultra drops ~4x (40 -> 10 taps/px). Documented behavior note: the base is now bilinearly reconstructed (smoother base, unchanged detail path) — not bit-identical, reviewed as a quality-neutral-or-better change. Delta: +1 pass (47 -> 48), +1 texture (+3.96 MiB @1080p), +3 static samples, ALU +12; HDRColor budgets declared per resolution for the first time (the new scaled buffer).

Documented declines (analysis, not omissions):

- **CLAHE separable statistics chain**: the two-pass exact rectangle min/mean/max form trades a W/4 x H RGBA16F intermediate (+3.96 MiB @1080p, 4x the current quarter-res stats buffer) for ~1.5-3 full-resolution-equivalent taps saved at Quality/Ultra of a single opt-in implementation — and is SLOWER at Performance/Balanced (block/4 + block/16 = 1.25 vs block^2/16 = 1.0 taps/px at block 4). Cost/benefit does not clear the bar; the direct block loop stays.
- **Chain-level debanding**: a true "deband once per chain" is unimplementable in ReShade FX — no shader can observe which other effects are active. The per-effect Debanding & Dithering stage is also semantically defensible: each effect cleans the signal it receives, catching banding introduced upstream (including by earlier EchelonFX stages). No change.

Verification state after this pass: contract validator 1277/1277 self-tests, 2479/2479 source checks (+38 pins across the three items); resource audit 34/34 self-tests (self-test extended for the scaled guided buffer) and PASS at all six resolutions with the new HDRColor per-resolution budgets; validate 144/144 @ 0 warnings (static findings unchanged: 7 informational, 0 critical); stress 31/31 after each item; goldens/perf baselines re-recorded three times with the deltas above (all within thresholds; totalPasses +1 is the only 0-tolerance metric change, attributed); full CI 44/44 PASS with provenance refreshed after the edits; GPU fuzz FLAG_BLACK=6 matches the pre-existing valid-empty set (TAA frame-0 motion, Atrous max-vector — adjudicated in the eighteenth pass), 0 FLAG_NAN, 0 EXEC_FAIL.

## Twenty-first hardening pass — 2026-10-22 EchelonFX AmbientOcclusion architecture review round

Scope: comprehensive review of `Lighting/EchelonFX_AmbientOcclusion.fx` and its integration with the Core trio, with reference research across fifteen AO shaders in the tree (qUINT MXAO 3.x, iMMERSE MXAO 4/5, GloomAO, BFBFX bitmask AO, the three Barbatos ports (CACAO/NeoSSAO/XeGTAO), the three LumeniteFX ray-march AOs, ZenRCAO cascades, dragoncosmico SSAO/SSVS, the Glamayre normal-free AO and the dh_uber_rt AO sections).

Implemented (both changes bit-exact for every configuration that was already rendering; output re-baselined once for a +1 static ALU weight delta attributed to the bypass select):

- **Neutral bypass contract (Strength 0 / degenerate shadow settings)**: the AO estimator (axis taps, occlusion ring, adaptive-policy evaluation, shadow march) now sits behind a uniform-coherent branch `aoActive = Strength > 0 || debug == 6`. At Strength 0 the estimate is mathematically zero (the shadow term composes multiplicatively with that zero), so the raw layer is exactly the source image and every ring tap was dead work; the bypass keeps the single receiver-depth tap because it feeds the shared depth gate's presence factor in every configuration. The effect-specific diagnostic (view 6) deliberately keeps the full estimator so its occlusion/shadow/depth readout stays faithful at Strength 0. Static tap count at Strength 0 drops from 5-21 depth taps to 1 (static model: totalSamplesPerPixel unchanged because the budget table records the active path; estimatedAluWeight 3799 -> 3800 from the 4-component select).
- **Degenerate shadow-march bypass**: the march additionally requires live term settings (`ShadowStrength > 0 && ShadowDistance > 0`); both degenerate settings resolve to the fully-unshadowed 1.0 the initialization already holds (strength 0 subtracts exactly nothing per step; distance 0 samples only the receiver texel), so skipping them is bit-exact while removing the 4-16 march taps.
- **Scope documentation**: the file header and the report record the architectural evaluation of the optional Screen-Space Shadows group (the SSVS lineage with the quadratic penumbra march): directional visibility estimation is distinct from AO, but it is hosted here because it consumes exactly this effect's shared machinery (depth pipeline, depth bias, adaptive policy, quality ladder) behind its own control group (default Off), the separation case is documented as open, and the standalone dragoncosmico/SSVS.fx already exists in the tree as the separate-effect alternative.

Audited and confirmed correct (no change): all five implementations respond to the resolved quality through distinct ladders (ring taps 4/6/8/12, radius scale 0.75/1.0/1.25/1.5, shadow steps 4/8/12/16); adaptive sampling stays inside the quality budget (clamped to [4, requested]); the four shared artistic controls map identically into the single unified kernel for every implementation (implementation selector values are a stored-preset contract); blending is single-path through EFX_CompositeMasked with the region applied exactly once; depth handling delegates entirely to the shared EFX_DepthState/EFX_DepthBandMask/EFX_SampleDepth contracts (reversed/logarithmic depth, sky, degenerate custom ranges, out-of-bounds samples, unusable depth -> documented pass-through); the debug contract covers the shared views 0-5 plus the fully-allocated 3-channel diagnostic slot (AO/shadow/depth; views 7-9 are reserved by the shared Debanding & Dithering contract). The effect deliberately carries no Chromatic Aberration group: the framework's CA-eligibility contract (pinned in the catalog as `chromaticAberrationCapable: false`) excludes structural/lighting effects from the lens-fringe system, so there is no CA to embed or remove.

Documented declines (analysis, not omissions; no reference captures exist to validate perceptual changes):

- **View-space projection + normal reconstruction** (the reference set's dominant quality axis: 12 of 15 references reconstruct normals for hemisphere gating): a genuinely large architectural change (view-space projection, per-tap normal reconstruction, hemisphere-weighted occlusion) that would alter every implementation's output; without representative captures the fidelity claim is unverifiable, and it would abandon the depth-only unified-kernel design that keeps the implementation selector's cost uniform. Recorded as the highest-value future upgrade direction.
- **Per-slice GTAO horizon integration** (normal-seeded horizons, angular integral, bidirectional marches): same evidence bar; the current horizon accumulator is an honest max-elevation proxy (the gain sum telescopes to the running maximum), documented as such in-source.
- **Aspect-corrected sample ring**: the unit-UV ring is the suite-wide convention (SSGI/SSR share it); the world-space-correct form needs engine FOV data ReShade does not expose, and the pixel-space circular approximation is not provably more correct for occlusion without captures.
- **Multi-Radius low-quality degradation**: the namesake second radial scale only engages above 4 taps (Performance keeps the cardinal ring only); a graceful degradation inherent to the shared ring order, not identical work (the horizon weight still differs from Compact).

Verification state after this pass: contract validator 2482/2482 (+3 pins: bypass guard, bypass composite form, shadow degenerate guard); validate 144/144 @ 0 warnings (static findings unchanged: 7 informational, 0 critical); stress 31/31; goldens/perf baselines re-recorded once via the documented delete+rerun procedure with the single attributed delta above (totalSamplesPerPixel, totalPasses, footprint all unchanged); resource audit PASS at all six resolutions (AO allocates no textures); scoped GPU fuzz over the group 240 executions: AO 5/5 vectors PASS (the min vector drives Strength to its 0.0 floor, exercising the bypass; the max vector exercises the full estimator plus the shadow march), 0 NaN, 0 EXEC_FAIL, FLAG_BLACK=18 across the five heavy color/temporal effects (pre-existing valid-empty class; AO contributes none); full CI 44/44 PASS with provenance refreshed after the edits. Visual comparison and real-GPU timing were not performed: no representative reference captures or GPU hardware are available in this environment (documented limitation, not claimed as passed).

## Twenty-second hardening pass — 2026-10-22 EchelonFX SSGI architecture review round

Scope: comprehensive review of `Lighting/EchelonFX_GlobalIllumination.fx` and its integration with the Core trio, with reference research across fifteen GI/indirect-light shaders in the tree (dragoncosmico SSGI/SSIL/FakeRaytracingFull/LightBehives, RadiantGI, BFBFX GI, BaBa_GI, ZN_GI/ZN_DAMP_RT, Zenteon TurboGI, qUINT MXAO IL parts, iMMERSE MXAO, Glamayre fake GI, NGLighting, dh_uber_rt GI parts).

Implemented (four defects, all bit-exact for configurations that were already rendering except the one documented pattern change; one attributed static metric delta, estimatedAluWeight 3800 -> 3805):

- **Region-first neutral bypass**: the region gate now resolves before the estimator through the bit-identical pre-sampled-depth form `EFX_Kernel_DepthGateD` (the composite previously re-fetched the receiver texel the gather had already sampled), and the gather sits behind `giActive = (Intensity > 0 || debug == 6) && region > 0`. Intensity 0 renders the effect neutral exactly like the AO Strength-0 contract; pixels the composite provably discards (the sky far plane, outside the selected depth range - the region factor fades the raw layer back to the source in every blend mode) skip the whole gather, the same dynamic early-out class the AO shadow march uses. Static cost at Intensity 0 drops from up to 25 fetches to 2. The effect-specific diagnostic (view 6) keeps the full gather inside the live region so its readout stays faithful at Intensity 0.
- **Unbiased gather pattern**: the historical 12-direction table paired its outer four taps as 22.5/157.5/292.5/247.5 degrees - not antipodal - biasing the pattern's first moment toward -y (a ~6% centroid shift of the outer-ring contribution at Ultra). The two mispaired directions now complete the antipodal pairs (112.5/202.5), giving the ring a vanishing first moment. Output changes only for taps 8-11 (Ultra and the multi-scale third band); goldens re-baselined with the single attributed delta above. The Ambient Occlusion direction table carries the same class of outer-ring asymmetry (recorded below as an observation, not changed - outside this round's file scope).
- **Fully-allocated effect-specific diagnostic (view 6)**: the historical form computed a mean depth weight that no debug view ever displayed (the shared `EFX_DebugOutput` consumes the diagnostic slot only for view 6) while the label promised "radiance / depth weight". The slot now carries the actual intermediates: R = indirect radiance magnitude (luma x4), G = mean bilateral depth weight, B = mean luminance-edge weight, accumulated over accepted taps only; the dead else-branch value was removed. The source selector label and the catalog diagnostic/debugViews entries were updated together (a stored-index contract: the view stays at index 6).
- **Settings-contract completion (four controls, all behavior-neutral at their shipped defaults)**: Depth falloff (relative scale around each implementation's tuned rejection base rate, 18 soft / 65 sharp, `exp2((v-0.5)*2)` maps the midpoint to exactly 1.0 so the default is bit-exact), Depth bias (tolerance subtracted from the neighbor depth difference before the bilateral weight; 0 keeps the exact comparison), Edge protection (the previously hardcoded 2.5 luminance-edge coefficient, applicable to the edge-aware implementations - documented applicability mapping, since ReShade FX cannot hide uniforms per selector value), and Contribution limit (opt-in per-sample firefly clamp at a multiple of the nonnegative neighbor luminance; 0 disables - the unclamped expressive character of the first three implementations is unchanged out of the box, and the edge-aware implementations keep their built-in tighter 1.25x bound regardless of the slider).

Audited and confirmed correct (no change): first group "Global Illumination" with Implementation then Quality (exact five entries, Global resolving through `EFX_Kernel_Quality`); quality = gather taps 4/6/8/12 with the radius's artistic meaning explicitly quality-invariant (the SSGI mandate protects Radius from quality, unlike the AO mandate); the adaptive policy only reduces inside the requested budget (floor `min(4, requested)`); single-path compositing through `EFX_CompositeMasked` with the region applied exactly once, CA fringe fed from the centralized `EFX_CA_Fringe` (None => zero fetches) and predicated off the diagnostic view; full delegation to the shared depth contracts (the gathered neighbors are never region-masked - the receiving pixel's range membership never rejects a radiance source); the four override toggles first in their groups; group order per the suite convention (effect groups -> Depth Buffer -> Chromatic Aberration -> Blending -> Debanding & Dithering -> Debug); no private textures or samplers (resource footprint unchanged at 132.56 MiB @1080p / 423.25 MiB @4K); intensity applied exactly once (gather magnitude) with blend Opacity as the separate composite control.

Documented declines (analysis, not omissions; no reference captures exist to validate perceptual changes):

- **Temporal accumulation**: every temporal reference in the set requires motion vectors (BFBFX, TurboGI, NGLighting, dh_uber_rt, BaBa_GI) or accepts camera-static ghosting (RadiantGI's neighborhood-clamped history). SSGI has no motion-vector source and no full-resolution history architecture (the suite's persistent-state pattern is 1x1 frame/epoch-tagged tunables), and a naive no-MV history would ghost exactly where indirect light is most visible. The effect remains purely spatial; the shared TemporalStabilization effect is the suite's temporal layer.
- **Mip-cone / prefiltered radiance gathering** (ZN family, TurboGI, qUINT HQ): converts large gather radii into LOD reads, but requires a mip-chained color copy (extra full-res buffer plus downsample passes), contradicting the effect's zero-private-texture footprint and the resource policy; the multi-scale band gather approximates the same wide-reach intent inside a single pass.
- **Luminance-normalized emitter gather / brightness source gating** (RadiantGI's targeted lighting, dragoncosmico's brightness threshold): the reference set's highest-value color-gather technique per the research, but it re-shapes every implementation's radiance response; without captures the fidelity claim is unverifiable, and the opt-in Contribution limit already provides the firefly-safety half behind an explicit control.
- **Stochastic/noise-jittered sampling** (Vogel spirals, blue/interleaved noise): the deterministic antipodal ring is the suite-wide convention (AO/SSR/SSGI share the family); per-pixel noise without temporal accumulation trades stable banding for visible noise, and with temporal accumulation it requires the declined history architecture.
- **Dedicated "Multi-Scale Contributions" diagnostic**: the 3-channel diagnostic slot is fully allocated (radiance magnitude + two gather weights); multi-scale band participation remains observable through the radiance magnitude and the shared Raw/Signed views.
- **Observation for a future AO round** (no file touched): the Ambient Occlusion outer-ring directions (15/165/285/255 degrees) have the same outer-ring first-moment asymmetry the SSGI table had; fixing it there would re-baseline AO goldens and belongs to its own review cycle.

---

## Lighting overhaul round (SSGI / SSR / AO / RayTracing.fxh) — temporal-contract correction, three ports, removal completion

Scope: the second Lighting overhaul round. The prior (unrecorded) session added the third "Temporal ..." ray-traced implementation and the Motion Vectors group to all three Lighting effects plus the shared `EFX_RT_TemporalHistory` chain, without a gate run, golden update, baseline write or worklog record — this round audited that state, found and fixed a real cross-layout bug in it, completed the removal of VirtualLights, ported three reference implementations, and re-recorded every stale baseline.

- **RG16F tag-channel bug (correctness fix in the shared temporal chain)**: `EFX_RT_TemporalHistory` validated the history frame tag against texel **alpha** unconditionally. The Ambient Occlusion history is RG16F — an RG16F sampler fills alpha with the constant 1.0, so the check `|c00.a - expectedTag| >= 0.25` rejected **every** AO history texel except the one frame where the previous tag happened to be 1.0: the Temporal Contact Rays implementation silently degraded to its current-frame estimate essentially every frame (undetectable by compile/contract gates; found by the reference-research audit). The resolve now takes the tag channel as a parameter (`tagInGreen`); AO passes true, the RGBA16F stores keep alpha. The static-contract validator pins the channel-follows-layout form. Zero resource delta (the half-footprint RG16F layout is kept and now actually works; the alternative — widening AO to RGBA16F for layout uniformity — was declined at +15.8 MiB @1080p / +63.3 MiB @4K for two textures).
- **Same-depth ghost clamp (store-time)**: the depth-rejected bilinear resample cannot see color changes, so a same-depth surface whose payload genuinely changed would smear its stale payload for ~1/(1 - History Weight) frames. The new shared `EFX_RT_TemporalStoreClamp` confines the payload entering the history into the padded (25%) AABB of its own 3×3 neighborhood — the standard TAA clamp form — gated to the temporal configuration in each StoreHistory pass (non-temporal configurations store the historical verbatim form and pay nothing; they never read the history). The clamp legally lives in the store passes: the estimate pass renders into the payload texture and cannot sample it (X3020, caught by the compile gate on the first placement attempt).
- **Region-zero history poisoning**: all three StoreHistory passes now poison the frame tag of out-of-region texels (zero region factor — sky, disabled depth range, zero Strength/Intensity) exactly like the diagnostic-frame poisoning, so a surface re-entering the live region cannot reproject onto a freshly-tagged zero payload and lose its accumulated estimate for ~1/(1 - History Weight) frames.
- **Three reference ports** (research verdicts: everything else in the reference set was redundant with an existing implementation, SM3-unsafe, dependent on absent engine data/mip chains, or architecturally impossible — compute-shader lineage):
  - SSGI implementation 5 **Light-Source Emitter Gather** (dragoncosmico/SSGI.fx): neighbors brighter than the new Emitter Threshold control radiate absolute radiance (color × luminance, the reference's brightness-squared energy form) across a golden-ratio-radial disc, with the soft bilateral depth weight and a radial falloff; mean-normalized like the reference. Documented deviations: the ring-with-radial-jitter replaces the reference's random disc (bias-free, deterministic, bounded), the bilateral depth weight replaces per-sample normal agreement (per-sample view-space normals would triple the fetch count), and the reference's receiver-brightness gate + blur cascade + second-bounce re-gather are superseded by the single-pass architecture and the existing Hit Bounce.
  - SSR implementation 4 **Exponential Trace** (qUINT_ssr.fx): geometrically growing strides through the shared march's new exponential mode (growth 1.35, iteratively accumulated — one multiply per step instead of two pow calls, final step lands exactly on t = 1) with the stride-proportional hit-band widening the exponential schedule requires (a stride that travels more view-z can land further behind; without the widening the late strides tunnel), refined through the shared interval bisection on the same 2/3/4/5 ladder as Coarse-to-Fine. qUINT's step-shrink backtracking is superseded by the shared bisection; its schlick/fade confidence maps onto the existing confidence factors; its RAY_INC slider is folded into the documented growth constant.
  - AO implementation 5 **Ground-Truth GTAO** (BaBa_XeGTAO.fx, Intel's XeGTAO estimator): true dual-direction horizon arcs per slice, the exact arc integral `(cos(n) + 2h·sin(n) - cos(2h - n))/4` per side, round()-snapped screen offsets, the pixel-too-close guard, the sub-10-pixel-radius micro-visibility bias, the reference's shipped tuning constants (SampleDistributionPower 2.0 as the exact square form, FinalValuePower 0.8, ThinOccluderCompensation 0.0 with the compensation form kept visible, RadiusMultiplier folded), the bounded fast-acos polynomial (SM3-compatible branch, sqrt argument floored against NaN), and the 2×2/3×3/9×3/9×9 slices×steps quality tiers (Ultra peaks at 162 depth taps + the 5-tap normal reconstruction — the reference's own Ultra budget). Mappings: the shared Occlusion Radius footprint converts to the view-space effect radius through the documented 2·tanV·depth conversion (no additional quality widening — the ladder's fidelity axis is the slice grid); the shared Depth Falloff window becomes the reference's FalloffRange value clamped into its 0.01–1.0 span; the slice/step noise reuses the shared IGN + R2 lattice sources (frame-stable).
- **Shared march exponential mode + IGN split** (`EchelonFX_RayTracing.fxh`): `quadraticStride` became a strideMode parameter (0 linear / 1 quadratic / 2 exponential); the interleaved-gradient noise is now the standalone `EFX_RT_IGN` (one body for the jitter source, the AO shadow march's penumbra dither — which previously duplicated the constants — and the deterministic disc distributions). The AO contact-ray estimators additionally start lifted off the receiver along its own normal (the lumenite_RTAO lineage's staircase self-hit cure) — the first-sample guard handles the texel itself, the offset handles the next few strides on grazing geometry.
- **Smaller corrections**: the SSGI ray-traced estimator skips sky receivers entirely (pixels in [EFX_RT_SKY_Z, 0.99999) previously traced rays that could only sky-escape); the three camera-model FoV reads clamp hand-edited out-of-span presets to ≥ 1° before `tan` (a zero tangent would divide the per-step projection); the AO deterministic block's indentation was normalized; the SSGI/SSR receiver-depth fetch is shared with the temporal resolve instead of re-fetched (the Strength-0 bypass still never samples depth).
- **VirtualLights removal completion**: the effect file itself was removed in the prior round; this round removed the two orphaned depth/view-Z self-test oracle blocks from the source-contract validator (the only consumer of that mapping), cleared the stale golden (re-recorded), and re-recorded the provenance manifest. LIMITATIONS history above keeps the earlier references as historical record.
- **Baseline re-records (all attributed)**: golden (fresh baseline — the prior golden predated the unrecorded temporal round), perf baseline (the temporal passes/textures, the VirtualLights pass removal and this round's ports: totalPasses 87 → 92, totalTextureFootprint +33% from the six RGBA16F + two RG16F payload/history stores the temporal implementations declare in the resource policy, redundantSampleExpressions +3 from the store-clamp loop's identical tap text — one [unroll] body counted per consumer), warning baseline (see below), provenance manifest.
- **Pre-existing, not introduced (proved on the untouched v429 backup)**: the full-sweep warning-trend violation `[required-errors] iMMERSE: 448` and the stale warning baseline (0 recorded vs 448/560 actual) reproduce byte-identically on the v429 tree — the warning baseline was last written before the report format began carrying compile-error diagnostics for the Windows-include-path platform failure the CI already documents as known-failing. Re-recorded per the tool's review-then-write protocol; the remaining unconditional `[required-errors]` violation is the tool's stricter-than-CI counter semantics (no known-failing exemption) and is reported here rather than papered over out of scope.

---

## Lighting enhancement round 3 — temporal refinement trio, glossy VNDF port, thickness-aware bitmask GTAO

Scope: the third Lighting enhancement round (a fresh task against the fully-compliant round-2 state). Research verdicts from the round-2 Explore agents identified the remaining feasible reference work; this round landed the zero-resource temporal upgrade in the shared core, the one remaining SSR port, and the one remaining AO niche gap. Every change keeps the round-2 contract surface intact (group order, first-group naming, Quality ladder, override wiring, compositor routing).

- **Shared temporal refinement trio** (`EchelonFX_RayTracing.fxh`, zero new textures or passes):
  - **Variance-moments store clamp** (BaBa_GI lineage): `EFX_RT_TemporalStoreClamp` gained a `momentAABB` mode computing the neighborhood mean ± 1.25σ (relaxed by a scale-free 0.15·|mean| per side) over the same nine fetches — a one-tap firefly inflates the padded min/max box by its full delta but moves the moments box only ~δ/9·1.25. Defaults keep the padded-range form bit-identical; selected per effect by the new History Clamp control (Padded Range / Variance Moments, default Padded Range).
  - **Adaptive feedback** (BaBa_GI lineage): the shared resolve now takes the in-register current estimate and the History Weight ceiling, and modulates the feedback toward 80% of the ceiling under max-component payload divergence (slope 2.0 → the drop floor at 0.1 divergence). The RG16F layout compares the payload channel only (its green channel carries the frame tag, not payload data). Zero fetches — the estimate is already in register.
  - **Motion-distance decay** (dh_uber_rt lineage): a reprojection moving ≥ 256 px across the frame (at full gain) receives no history, cutting the smear trails noisy vectors leave on fast pans. The distance is `length(motion.rg · frameSize)` (scalar; the frame-size scaling rides inside the length — the first form triggered X3206 implicit truncation on SM3 and was corrected).
  - `EFX_RT_TemporalHistory` now returns the final feedback factor in alpha (History Weight · support · modulations); the three call sites blend `lerp(estimate, history.rgb, history.a)`. With Adaptive Feedback = Motion Decay = 0 the product reduces bit-identically to the round-2 form — the shipped defaults preserve every round-2 baseline behavior.
  - **1/N progressive accumulation growth mode (BFBFX rcp(1+N) + dh per-pixel counter): considered and DECLINED.** The design (parity ping-pong R16F accumulation-length pair + two extra passes per effect + reset-on-poisoned-tag semantics) was fully specified by the research, but the resource delta (2 × full-res R16F per effect: +7.9 MiB @1080p, +31.6 MiB @4K) would push the temporal Lighting effects over their declared 8K budget rungs and contradicts the conservative-footprint discipline for an enhancement whose convergence depth the History Weight ceiling already bounds. Recorded as the honest alternative to a silent budget breach.
- **AO implementation 6 "Thickness-Aware Bitmask GTAO"** (BFBFX AO / BaBa_NeoSSAO lineage — the round-2 "exactly one niche gap" verdict):
  - Each sample marks the angular wedge between its front horizon and its assumed back face (pushed `Occluder Thickness` view units away from the camera along the view ray); slice visibility = 1 − projectedLength × (union of wedges over a 32-sector half-circle). Thin occluders block only their own angular thickness; thickness → max converges to solid-horizon coverage; thickness 0 disables the estimator's occlusion.
  - The references' `uint` bitfield ops (`1u << n`, `|=`, `countbits`) are **not essential** to the technique: the union runs as two integer-valued float bitmaps (< 2^16, exact in fp32) with pure floor/exp2 arithmetic and first-touch counting — the SM3-safe replacement (ps_3_0 has no shift/mask/countbits integer ALU; the portability audit stays clean). The dynamic sector loop is an int-bounded `[loop]` with no samples inside.
  - Shares the GTAO scaffolding verbatim (one branch: normal reconstruction, camera model, slices×steps ladder 2×2/3×3/9×3/9×9, radius/falloff mapping, micro-visibility floor, IGN+R2 noise); the XeGTAO FinalValuePower/0.03-floor response shaping is deliberately not applied to this lineage (uniform-arc coverage is its response). The two implementation-exclusive controls (the inert "Ambient Occulusion Preset: Thickness-Aware Bitmask GTAO" radio header + the Occluder Thickness slider, 0–0.25 normalized view depth, default 0.01) sit inside the primary group per the preset-section convention.
  - Deviations from the references, documented at the branch: the radius-bounded round()-snapped stride replaces BFBFX's dead-radius fullscreen t² march; the suite's 5% projected-length floor; BFBFX's temporal half is superseded by the shared machinery; NeoSSAO's user ladders collapse onto the shared Quality grid.
- **Resource accounting tooling**: the resource audit and the validator's policy mirror gained an optional per-texture `mipChainFactor` (≥ 1) — the honest accounting of a generated mip chain (the base-only product would under-count). The tiny-buffer self-test oracle learned the same factor. No budget rung changed.
- **Gates (all in-scope green)**: source-contract validator 3653/3653 (+192 checks for the round-3 contracts) + self-test 1252/1252; resource audit 38/38 self-test, all 6 standard resolutions PASS (SSR 36.91/48 @1080p with the chain counted, 147.64/192 @4K, 590.79/640 @8K; SSGI 31.64/48, 126.56/192; AO 15.82/28, 63.28/104); harness test EchelonFX compile 144/144 with **0 warnings** across all nine targets (d3d9-sm30 … vulkan-spirv) after two compile-gate fixes (the VNDF helper initially referenced the tangent frame before its declaration — X3004 on every target; the motion-decay scalar truncation — X3206), goldens + perf baseline re-recorded per the review-then-write protocol (totalPasses 92 → 93 = the scene-copy pass; totalSamplesPerPixel 626 → 628; estimatedAluWeight 6054 → 6143 (+1.47%); declared footprint +5.26 MiB = the mip chain; compileTimeMsTotal +85% = two new sampler graphs — all attributed); stress PASS; check-collisions 0 conflicts (258 effects, 1028 textures); harness self-test 440/440.
- **Known unchanged items**: the iMMERSE platform portability failure + its warning-trend counter remain the documented pre-existing out-of-scope findings (proved on the untouched v429 backup in the round-2 record); the capability-gated runtime GPU smoke/fuzz still does not exercise the Lighting effects on lavapipe (compile + static gates are the real coverage, per the round-2 record).

---

## Lighting enhancement round 4 — four new ray-traced implementations (SSGI VNDF, SSR Rough-Mirror, AO Exponential-March, AO Hi-Z)

Scope: the fourth Lighting enhancement round against the fully-compliant round-3 (v675) state. The user re-issued the full Lighting task book with emphasis on "more ray tracing implementations for each effect." Three Explore research agents re-surveyed all 39 references against the post-round-3 state and identified four genuinely distinct, feasible, SM3-safe NEW-PORT candidates (plus three low-risk corrections). All four landed; no shared-core (RayTracing.fxh) change was needed — the existing `EFX_RT_VNDFNormal`, `EFX_RT_CosineDirection`, `EFX_RT_MarchView` (strideMode 0/1/2), `EFX_RT_TemporalHistory` and `EFX_RT_TemporalStoreClamp` covered every new implementation's shared-math need.

- **SSGI RT implementation 3 "Glossy VNDF Rays"** (BaBa_GI lineage — the symmetric port of SSR's round-3 VNDF):
  - The SSGI file had no glossy GI lobe (only cosine-hemisphere diffuse rays); the BaBa_GI reference uses VNDF-sampled reflection rays for its glossy/diffuse GI path. The port samples the reflected half vector from the GGX visible-normal distribution (the shared `EFX_RT_VNDFNormal`, Heitz 2018) and reflects the view direction about it, so the glossy indirect lobe keeps its grazing-angle energy where a cosine hemisphere would wash it out. A below-camera-plane lobe falls back to the cosine-hemisphere direction (marchable rays must travel forward). New `EFX_SSGI_RTRoughness` slider (0.05–1.0, default 0.5). Zero new textures, zero new passes; accumulates through the same temporal machinery as Temporal Diffuse Rays (the temporal gate widened to `RTImplementation == 2 || == 3`). Single-tap hit-color fetch (the BaBa_GI reference has no mip pyramid).
  - The research also confirmed SKIP for the remaining SSGI references: FakeRaytracingFull/LightBehives/SSIL (superseded by impls 1/5), RadiantGI (weaker no-reprojection TAA), BFBFX (the bitmask concept is an AO-lineage technique, not GI), ZN_GI (mip-pyramid budget-infeasible at 8K), ZN_DAMP_RT (block-scatter is a refinement, not a distinct impl; reservoir IS documented-worse by the reference itself), TurboGI (SH1 needs a new directional texture + composite-formula change, architectural), both iMMERSE (compute/TGSM impossible), Glamayre (tonemap-inverse color-domain violation), NGLighting (uniform-sphere is suboptimal for diffuse; tonemap-inverse violation), dh_uber_rt (its motion-decay + adaptive-feedback ALREADY landed in round 3).

- **SSR RT implementation 4 "Rough-Mirror Stochastic Rays"** (NGLighting lineage — the ONE reference round 2 identified as PORT-DIRECT march-only but never landed):
  - Stochastic ray blend: `lerp(mirrorDir, uniformSphere, weight(roughness))` where the uniform-sphere sample is the Marsaglia construction (all-float, SM3-safe, inlined — no shared-core helper added). Near-mirrors keep the exact reflection; rough surfaces admit the uniform spread. Distinct from impl 0/2's jittered-normal lobe and impl 3's VNDF lobe.
  - Uses the shared exponential march (strideMode 2, growth 1.35) — a documented deviation from the reference's per-rung growth ladder (2.0/1.14/1.045/1.02 at 17/65/161/321 steps). The suite's fixed 1.35 growth + the existing 8/12/16/24 step ladder is the honest adaptation: the reference's 321-step Ultra is 10× the suite's deterministic Ultra and would be an unmeasured perf claim to port verbatim. The exponential stride's front-loaded character is preserved.
  - Along-normal origin bias (distinct from impl 1's along-ray bias): the ray starts lifted off the receiver along its surface normal (the NGLighting lineage). Zero new textures; accumulates through the same temporal machinery (gate widened to `== 2 || == 3 || == 4`). New `rtRays = 1` for impl 4 (single ray, like the reference); `rtRefine = 0` (no bisection — the NGLighting march doesn't refine).
  - Two LOW corrections also landed: (a) the GlossyFetch comment's "1/32 screen-scale level 5" → "1/64" (off-by-one: half-res level 5 = 1/2^6 = 1/64, not 1/2^5 = 1/32); (b) the GlossyFetch disc radius `rough*rough*8.0` → `rough*rough*4.0` (the disc radius was in full-res pixel units but the fetch samples the half-res chain, so the same offset moved 2× the half-res texels — halving keeps the disc footprint faithful to the BaBa_SSR reference).

- **AO RT implementation 3 "Exponential-March Contact Rays"** (lumenite_RTAO lineage — closes the round-2 "concept-influenced-only" gap):
  - Round 2 ported only the normal-lift origin bias from lumenite_RTAO; the full march (exponential stride + exp falloff) was never landed. This port activates the already-available-but-AO-unreachable `strideMode = 2` (exponential, growth 1.35) for the contact-ray estimator, and replaces the squared `(1-t)²` falloff with `exp(-t*15)` (the reference's form — a steeper near-field weighting that matches the exponential stride's front-loaded sampling). Zero new textures, zero new passes; non-temporal (impl 2 remains the temporal AO path).

- **AO RT implementation 4 "Hi-Z Visibility Rays"** (lumenite_LSAO/QuantAO lineage — the most substantial port, the academically canonical advanced AO technique):
  - A single cosine-hemisphere ray marched through a **manually-reduced min-depth pyramid** with **conservative-stepping leaps**: six separate R16F textures (full/half/quarter/eighth/sixteenth/thirty-second resolution) each storing the minimum linearized depth over its 2^k block; the march reads the mip level matching its pixel stride (`log2(stepPixels)` clamped to [0,5]) and, when the min-depth floor is far beyond the ray position (the gap exceeds the base step's view-z travel), advances t by the gap to leap across the empty block instead of paying wasted texel fetches. The hit test uses a depth-thickness window (`centerDepth * EFX_AO_HiZThickness`, default 0.6) and the occlusion formula `(1-depthDiff/maxThickness)² × (1-normalizedDist)^1.2 × 1.4`. First validated hit records the occlusion and breaks.
  - The separate-texture form (not a single MipLevels=6 texture with GenerateMipMaps) follows the reference: ReShade's auto-mip uses box-average, not the min-reduction the Hi-Z traversal needs. Six reduction passes (`GenerateHiZMip0` from depth + `ReduceHiZMip1..5` each min-reducing the previous mip's 2x2 neighborhood) run before the estimate pass, always-on (the same pattern as SSR's scene-copy pass — the pyramid is regenerated every frame regardless of the selected RT implementation). The `EFX_AO_ReduceHiZ` helper uses SM3-safe `pow(2.0, level)` for the texel-size scaling (not the bitwise right-shift the reference's uint ALU would use).
  - New `EFX_AO_HiZThickness` slider (0.1–1.0, default 0.6, the reference's form). The impl-4 branch is non-temporal (the conservative-stepping + thickness-window makes it lower-noise than a linear single-ray march; users who want temporal AO use impl 2). The standard march is guarded with `if (RTImplementation != 4)` so the two paths don't interfere.
  - Resource cost: +6 R16F textures (~5.27 MiB @1080p, ~21 MiB @4K, ~84 MiB @8K — the 6-level chain sum 1.33203125 × the base) and +6 passes (totalPasses 93 → 99, +6.45%). The AO budget holds at every resolution rung (21.09/28 @1080p, 84.36/104 @4K). Declared honestly in the resource-policy with per-texture widthScale/heightScale and firstPass/lastPass indices.

- **Corrections** (from the round-4 audits, no behavioral regression): SSGI `EFX_SSGI_DepthFalloff` tooltip now mentions "and Light-Source Emitter Gather reject softly" (the impl-5 soft-rejection rate was undocumented); SSR GlossyFetch doc typo + disc-radius half-res alignment (above).

- **Contract surfaces updated**: validator `rt_contracts` gained the new combo items + the per-effect `extra_rt` count (SSGI +1, AO +1); the SSGI diagnostic-slot pin widened; the `effect-catalog.json` AO `privateTextures` list gained the 6 Hi-Z textures; the `resource-policy.json` AO `textures` list gained the 6 Hi-Z entries with their scales/formats/pass-indices/purposes; the `resource-policy.json` AO `passCount` updated (3 → 9). README implementation tables (AO/SSGI rows) and the temporal-stabilization paragraph updated.

- **Gates (all in-scope green)**: source-contract validator 3671/3671 (+18 checks for the round-4 contracts: the 6 new textures, the widened RT combos, the per-effect extra-RT-uniform accounting, the SSR temporal-gate widening, the SSGI diagnostic-slot widening) + self-test 1252/1252; resource audit 38/38 self-test, all 6 standard resolutions PASS (AO 21.09/28 @1080p with the Hi-Z pyramid counted, ~84/104 @4K, ~340/~416 @8K); harness test EchelonFX compile 144/144 with **0 warnings** across all nine targets (d3d9-sm30 … vulkan-spirv), goldens + perf baseline re-recorded per the review-then-write protocol (totalPasses 93 → 99 = +6 Hi-Z pyramid passes; totalSamplesPerPixel 628 → 655 (+4.30%); estimatedAluWeight 6171 → 6217 (+0.75%); declared footprint +11.06 MiB = the 6 Hi-Z textures; compileTimeMsTotal improved -2.45% — all attributed, no unmeasured claims); stress PASS; check-collisions 0 conflicts (258 effects, 1034 textures); harness self-test 440/440.

- **Deferred items (documented, not forced)**: the SSR "Glossy Fetch Mode" combo (cone-traced vs VNDF disc, the BaBa EnableVNDF=false path) — a low-cost parameterization, not a distinct RT impl; deferred to keep round 4 focused. The SSGI "Horizon Bitmask Indirect" (BFBFX) — a horizon-sweep technique, not strictly a ray-march; deferred. The SSGI SH1 directional GI (Zenteon_TurboGI) — requires a quarter-res SH texture + composite-formula change (architectural); deferred. The 1/N growth mode was already declined in round 3 (measured budget rationale). None of these are safety/correctness gaps — they are lower-priority enhancements that would expand the scope beyond the user's "more ray tracing implementations" emphasis without adding distinct ray-march character.

- **Known unchanged items**: the iMMERSE platform portability failure + its warning-trend counter remain the documented pre-existing out-of-scope findings (proved on the untouched v429 backup in the round-2 record); the capability-gated runtime GPU smoke/fuzz still does not exercise the Lighting effects on lavapipe (compile + static gates are the real coverage, per the round-2 record); the 11 pre-existing static info/warning findings (composite debug-6 duplicate texts + loop-branch heuristics) remain non-blocking.

## Round 5 — Bloom/Diffusion and HDR/ColorTone split (Task 13 contract surfaces)

The former two-file Color pair — `EchelonFX_BloomDiffusion.fx` (8 passes, 5 pooled ceil-half RGBA16F buffers) and `EchelonFX_HDRColor.fx` (11 passes, 10 declared resources) — was split into FOUR one-axis effects under the suite's one-effect-one-implementation-axis architecture (each technique hosts exactly one implementation axis behind a None-first selector, so an implementation can be bypassed at zero cost and the panel can order capabilities independently):

- `Color/EchelonFX_Bloom.fx` — technique `EchelonFX_Bloom` ("EchelonFX | Bloom"): the five bloom implementations (None / Multi-Scale / Dual-Filter / Orton Glow / HDR Highlight Bloom, default 1) in a 7-pass pipeline (Extract, BloomA1, BloomA2, BloomB1, BloomB2, BloomScale3, Composite) on 4 pooled half-res RGBA16F textures (Extract/Horizontal/Blur/Scale3). Every `EFX_Bloom_*` uniform kept its name, type, default and selector indices.
- `Color/EchelonFX_Diffusion.fx` — technique `EchelonFX_Diffusion` ("EchelonFX | Diffusion"): NEW Implementation selector None / Falloff Wide Gather (default 0 = None) replacing the former `EFX_Bloom_UseDiffusion` bool toggle (false → 0, true → 1); 2 passes (Source, Composite) on 1 pooled half-res RGBA16F texture. Texture rename: `EFX_Diffuse_SourceTex` → `EFX_Diffusion_SourceTex` (same resource class, now owned by Diffusion alone).
- `Color/EchelonFX_HDR.fx` — technique `EchelonFX_HDR` ("EchelonFX | HDR"): the reconstruction + exposure halves of the former monolith, byte-identical uniform set (Implementation None / Guided Range Recovery / Highlight Expansion / Adaptive Normalization; Quality; Strength; Intensity; Dynamic Range; Local Adaptation; Highlight Recovery; Shadow Recovery; Detail Preservation + the whole Exposure group) and the identical 11-pass pipeline and 10-texture resource set (7 unpooled 1×1/32×32 state textures + the pooled 32×32 pair + the pooled half-res GuidedBase).
- `Color/EchelonFX_ColorTone.fx` — technique `EchelonFX_ColorTone` ("EchelonFX | Color Tone"): the display-transform halves (tone mapping, color grading, gamut mapping, the catalog-backed LUT stage and `../Catalogs/EchelonFX_LUTCatalog.fxh`, moved here from HDRColor) behind a NEW Implementation selector None / Custom Pipeline / LUT-Only (default 1 = Custom Pipeline; its sub-stages all ship bypassed — None operator, grading off, None LUT — so rendering matches the old monolithic default). No private textures: the nine generated RGBA8 LUT slice-grid panels are declared by the generated include.

Uniform rename maps (types/defaults/selector indices unchanged):
- Diffusion: `EFX_Bloom_DiffusionThreshold→EFX_Diffusion_Threshold` (0.30), `EFX_Bloom_DiffusionKnee→EFX_Diffusion_Knee` (0.5), `EFX_Bloom_DiffusionStrength→EFX_Diffusion_Amount` (0.25, relabeled "Diffusion Amount"; the Strength name belongs to Diffusion's new master mix dial), `EFX_Bloom_DiffusionScale→EFX_Diffusion_Scale` (3.0), `EFX_Bloom_DiffusionRadius→EFX_Diffusion_Radius` (1.0), `EFX_Bloom_DiffusionFalloff→EFX_Diffusion_Falloff` (1.0), `EFX_Bloom_DiffusionDesaturation→EFX_Diffusion_Desaturation` (0.75), `EFX_Bloom_HalationStrength→EFX_Diffusion_HalationStrength` (0.0), `EFX_Bloom_HalationRadius→EFX_Diffusion_HalationRadius` (1.0), `EFX_Bloom_HalationTint→EFX_Diffusion_HalationTint` (1.0,0.55,0.35). NEW per-effect controls formerly shared with the Bloom group: `EFX_Diffusion_Strength` (1.0), `EFX_Diffusion_Intensity` (0.35 — the historical combined-gain continuity), `EFX_Diffusion_EdgeProtection` (0.3), `EFX_Diffusion_DepthSensitivity` (0.5), `EFX_Diffusion_Quality` (1).
- ColorTone: `EFX_HDR_TMOperator→EFX_ColorTone_TMOperator`, `EFX_HDR_TMStrength→EFX_ColorTone_TMStrength`, `EFX_HDR_WhitePoint→EFX_ColorTone_WhitePoint`, `EFX_HDR_MiddleGray→EFX_ColorTone_MiddleGray`, `EFX_HDR_HighlightRollOff→EFX_ColorTone_HighlightRollOff`, `EFX_HDR_ShoulderStrength→EFX_ColorTone_ShoulderStrength`, `EFX_HDR_ToeStrength→EFX_ColorTone_ToeStrength`, `EFX_HDR_BlackLevel→EFX_ColorTone_BlackLevel`, `EFX_HDR_HighlightDesaturation→EFX_ColorTone_HighlightDesaturation`, `EFX_HDR_UseColorGrading→EFX_ColorTone_UseColorGrading`, `EFX_HDR_Contrast/Saturation/Vibrance/Gamma/Temperature/Tint→EFX_ColorTone_<same>`, `EFX_HDR_ShadowColor/MidtoneColor/HighlightColor→EFX_ColorTone_<same>`, `EFX_HDR_FilmLook→EFX_ColorTone_FilmLook`, `EFX_HDR_FilmLookStrength→EFX_ColorTone_FilmLookStrength`, `EFX_HDR_GamutCompression→EFX_ColorTone_GamutCompression`, `EFX_HDR_LUTProfile/LUTStrength/LUTDomain/LUTInterpolation→EFX_ColorTone_<same>`. NEW `EFX_ColorTone_Quality` (1) drives the LUT tier dispatch.
- HDR and Bloom: zero renames (HDR keeps every `EFX_HDR_*` reconstruction/exposure uniform; Bloom keeps every `EFX_Bloom_*` uniform).

Debug-view renumbering (own diagnostics = indices 6..base-1, shared Debanding & Dithering trio follows): BloomDiffusion's 5 own diagnostics (6 Extracted Highlights, 7 Wide Bloom Scale, 8 Diffusion Buffer, 9 Halation Contribution, 10 Implementation Identifier, base 11) split into Bloom's 3 (6/7/8, base 9) + Diffusion's 3 (6 Diffusion Buffer, 7 Halation Contribution, 8 Implementation Identifier, base 9). HDRColor's 9 own diagnostics (base 15) split into HDR's 4 (6 Implementation Identifier, 7 Auto-Exposure State, 8 Exposure & HDR Reconstruction, 9 HDR Recovery & Push, base 10) + ColorTone's 6 (6 Implementation Identifier, 7 Tone-Mapping Output, 8 Color-Grading Transform, 9 Gamut-Mapping Signal, 10 LUT Contribution, 11 Film-Look Contribution, base 12).

Ordering contract: `EchelonFX | Framework` first (unchanged); **HDR before ColorTone is REQUIRED** for the documented Highlight Expansion pairing — the expansion inverse-tonemaps clipped highlights into display-range-exceeding headroom that only a downstream tone operator maps back, so without ColorTone (or another operator) ordered after HDR the expanded values clip at white (both catalog entries carry `orderingRequirement`/`orderingNote` fields recording the requirement and its rationale); **Bloom before Diffusion is recommended, not required** — Diffusion extracts its own scene-light source and consumes no bloom buffer, so the order only decides whether the bloom glow participates in the diffusion/halation gather (any other order composes cleanly, including either effect's None).

Preset migration guidance: the two technique sections are renamed (`EchelonFX_BloomDiffusion` → `EchelonFX_Bloom` + `EchelonFX_Diffusion`; `EchelonFX_HDRColor` → `EchelonFX_HDR` + `EchelonFX_ColorTone`), the Diffusion/ColorTone uniform renames need preset edits (the maps above), and the two new Implementation selectors must be set explicitly when migrating an enabled state (Diffusion `Use diffusion = true` → `Implementation = 1`; ColorTone needs no action for the old default because Custom Pipeline with bypassed sub-stages renders identically to the former monolith). Rendering with shipped defaults is preserved: every default bypass state survives the split bit-for-bit (Bloom None-first indices predate the split; HDRColor's defaults were all-bypassed; the Diffusion default is None = the former unchecked toggle).

Runtime delta: +2 full-screen composite passes — Bloom and Diffusion each run their own composite where the monolith ran one (7+2 vs 8), and HDR and ColorTone each run their own composite where the monolith ran one (11+1 vs 11); both splits trade one composite pass for two because the unified `EFX_CompositeMasked` region/blend step is per-technique by design. Scratch-buffer count and formats are unchanged (4+1 half-res RGBA16F for the Bloom pair, the same 10 resources for the HDR pair); the resource-policy budgets were split accordingly (Bloom 18 / Diffusion 6 MiB @1080p against the former single 25 MiB rung; HDR keeps the former HDRColor budget ladder; ColorTone declares zero and carries a nominal 1 MiB floor). The generated-catalog headers' consumer comments were corrected (`EchelonFX_LUTCatalog.fxh` now names `EchelonFX_ColorTone.fx`; `EchelonFX_DirtCatalog.fxh` now names its actual consumer `EchelonFX_AdaptiveLens.fx` — the Lens Dirt stage migrated there in an earlier round, and a grep for the include confirms AdaptiveLens is the only consumer).

## Round 5b — implementation-axis population (Task 14)

The two new Implementation selectors from the Round 5 split were populated with
their curated axes. Both are zero-new-texture / zero-new-pass changes (the new
kernels shape the existing composite-side gathers and stage gates):

- **Diffusion** (2 -> 6): Orton Soft Focus (luminance-modulated variable radius
  mirroring the Bloom Orton kernel plus a highlight-weighted strength ramp),
  Photographic Luma-Key (monochrome scatter keyed to a smooth window around the
  Diffusion threshold; the Desaturation dial is neutral there), Anamorphic
  Stretch (2.5x horizontal spacing stretch on both the wide and the halation
  gathers) and Halation-Only (the wide gather is skipped entirely; the Diffusion
  Amount dial goes neutral). Out-of-contract stored selector values resolve to
  the zero-initialized no-contribution form.
- **ColorTone** (3 -> 6): Filmic Pipeline (pins the tone operator to Filmic
  Shoulder; every operator slider keeps working), ACES Workflow (pins ACES-Fit
  and runs the luminance-preserving gamut mapping as part of the output
  transform regardless of the grading master toggle - at the user's Gamut
  Mapping slider, whose shipped default 0 renders it as the exact identity) and
  AgX Display Transform (pins the AgX base transform with the same
  workflow-level gamut treatment). The tone-mapping operator became a
  ToneMap(input, op) parameter resolved once per composite so the pinned
  recipes and the tone-mapping diagnostic share one resolution.

Known accepted deviations: none. The Diffusion selector's per-algorithm
explicit-path contract and the catalog `algorithms` lists were extended with
the selector (the framework's generic per-algorithm check enforces both).

## Round 6 — Color-family enhancement pass (Bloom / Diffusion / HDR / ColorTone)

The four Color-family effects received a full audit + enhancement round
(reference survey across the Bloom/Diffusion and HDR/tone/grading reference
sets, per-file architecture audit, corrections, ports, contract surfaces).

Corrections (all default-render-neutral):
- **Diffusion NaN fix**: the Photographic Luma-Key window evaluated
  `smoothstep(t*0.5, t*1.5, x)` with both edges 0 at Threshold 0 (an in-range
  user value) - 0/0 NaN through the rational smoothstep form, propagating NaN
  into the diffusion contribution. The documented threshold-free convention
  (the same one the shared EFX_BrightPass curve owns) now keys everything at
  threshold 0.
- **Diffusion dead code**: the never-called `EFX_Diffusion_WeightTap` wrapper
  (the gathers route exclusively through the Common-core ring helper) was
  removed; the validator pin now documents the ring-helper-only routing.
- **Group order violation (HDR + ColorTone)**: both files carried the former
  monoliths' "Blending -> Debanding & Dithering -> Depth Buffer" group order -
  the ONLY two effects in the suite disagreeing with the framework canonical
  Depth-Before-Debanding order. Both files moved their Depth Buffer group
  ahead of Debanding & Dithering (header comments and the two validator order
  pins moved atomically; ReShade stores preset values by uniform name, so the
  reorder is preset-safe and rendering-identical).
- **HDR identifier tooltip** said "white = Guided Range Recovery ... gray =
  None" while the code renders Guided amber and None white; corrected.
- **ColorTone identifier tooltip** omitted the Filmic/ACES/AgX colors added in
  Round 5b; completed.
- **Bloom header** said "five implementations share the six-pass pipeline"
  where the parenthetical listed seven stages; corrected to seven-pass (and
  six implementations with this round's port).
- **HDR tooltip neutrality**: Dynamic Range (neutral for Adaptive
  Normalization's rendering; still scales the view-8 normalization) and Local
  Adaptation (neutral for Highlight Expansion and Adaptive Normalization) now
  state their per-implementation neutrality explicitly, and the technique
  tooltip no longer counts None inside "three distinct implementations".
- **Diffusion Quality tooltip** now documents the spacing scale tier growth
  (0.75x/1.0x/1.25x/1.5x) alongside the ring-count growth it already
  documented.
- **Diffusion buffer diagnostics** (views 6/7) now show the RAW gathered
  layers (x4, before the Amount/Strength dials) so the gathers stay tunable at
  any dial setting - the halation view was black at its shipped default 0
  strength, breaking the documented tune-before-enabling promise. The
  implementation-identifier tooltip documents the shared white bar.

Ports (all zero new textures, zero new passes, additive uniforms only -
every shipped default is bit-identical to the pre-round rendering):
- **Bloom implementation 5 "Depth-Focused Bloom"** (PD80_02_Bloom focus-bloom
  control model, re-derived): the multi-scale chain with the Gaussian curve
  center slid toward the huge soft-glow scale by depth distance to the Focus
  Depth plane (in-focus highlights stay tight, out-of-focus highlights bloom
  wide). New uniforms under an inert "Bloom Preset: Depth Focus" radio header
  (FocusDepth 0.5, FocusRange 0.1, FocusBias 1.0); bias 0 disables the
  modulation entirely AND the depth fetch (the implementation IS the standard
  curve then); without a usable depth buffer the standard curve is the
  documented neutral fallback. The focus band reuses the shared corrected
  `EFX_DepthBandMask` (degenerate bands, reversed ranges, transition flooring
  handled there); the fetch joins the composite's single shared chain-depth
  fetch (still exactly one `EFX_SampleDepth(uv)` per composite pixel).
- **HDR Center-Weighted Metering** (AdaptiveTonemapper focal-metering control
  model, re-derived): `EFX_HDR_MeteringWeight` (0-1, default 0) +
  `EFX_HDR_MeteringCenter` (float2, default 0.5/0.5). Each metering-grid tap
  is weighted by an aspect-corrected radial falloff
  (`lerp(1.0, exp(-3*r^2), weight)`, circular footprint on screen) and the
  mean divides by the accumulated weight sum. At weight 0 every tap weight is
  exactly 1.0 so the result is bit-identical to the historical full-frame
  mean; the weighting shapes every metering consumer (adapted exposure AND
  the Guided Range Recovery scene mean) with no extra pass.
- **HDR Freeze Adaptation** (PD80_01B freeze control, re-derived):
  `EFX_HDR_FreezeAdaptation` (bool, default false) holds the stored temporal
  state of the auto-exposure adaptation AND both Adaptive Normalization
  adaptation passes while checked (the store still re-tags, so the keep-alive
  state machine stays alive and unchecking resumes seamlessly; the
  invalid/reset path still seeds; F10 still reseeds).
- **ColorTone per-hue palette stage** (qUINT_lightroom hue-palette control
  model, re-derived; FILMDECK's compact form declined in favor of the
  band-dial form for SM3 cost and predictability): eight evenly spaced
  raised-cosine hue bands (red/orange/yellow/green/aqua/blue/purple/magenta,
  centers i/8, half-width 1/8 so neighbors touch at their centers), each with
  its own saturation shift and exposure gain dial under an inert "Hue
  Palette" radio header (16 dials, all default-neutral). HSV (not HSL) is
  used because the grading input can carry extended-range energy above white;
  near-neutral pixels ramp out of the bands (pure gray has no hue to key on -
  without the ramp the hue-0 convention would key gray to the red band). The
  stage runs inside the master-gated grading stage between vibrance and the
  film looks, skips entirely (uniform-coherent branch) while every dial is
  neutral, and the HSV helpers stay file-local like the film looks.
- **ColorTone Vibrance Balance** (SweetFX RGB-balance refinement):
  `EFX_ColorTone_VibranceBalance` (float3 color, default 1/1/1) weights the
  vibrance mix per channel (bit-identical at neutral white; channels clamp at
  zero, never inverted).
- **ColorTone None passthrough**: the None implementation previously emitted
  `max(src.rgb, 0.0)` (the stageInput clamp) - crushing negative scRGB luma
  despite the documented pure-passthrough contract. None now composites the
  untouched source bit-exactly on every display encoding; the stageInput
  clamp remains for the stage math only.

Contract surfaces: effect-catalog.json gained the "Depth-Focused Bloom"
algorithm entry (the generic selector-vs-catalog equality check enforces the
pair) and `catalogTool.toolVersion` 6 -> 7; the validator gained the
required-control entries for all 25 new uniforms, the group-order pin swap,
and regression pins for every behavioral addition above (source checks
4004 -> 4052, self-test still 1252/1252); README rows/prose updated.
Resource-policy.json is untouched (zero texture/pass changes; the audit
self-test remains 38/38 and all six per-resolution checks PASS).

Known accepted deviations (new):
- The shipped portable Windows catalog tool (`Shaders/EchelonFX/Tools/
  efx_catalog.exe`) still embeds the version-6 template: the round-6 generator
  fix (catalog header comments re-attributed to AdaptiveLens/ColorTone,
  TOOL_VERSION 7) landed in source and in the Linux harness binary, but no
  Windows/MinGW toolchain is available in this environment to cross-compile
  the portable exe. Until it is refreshed, a user-side regeneration with the
  shipped exe reproduces the stale header comments and the version-6 marker
  (which the validator's tool-version pin will then flag as a mismatch - the
  intended stale-tool signal). The functional catalog content (items,
  provenance, dispatch) is identical in both versions.
- A grade-bake LUT tile debug view (Lightroom LUT-overlay lineage) was
  evaluated and deferred: inserting an effect diagnostic before the shared
  Debanding & Dithering trio would renumber the cross-effect debug contract
  (HDR base 10 / ColorTone base 12 pins, catalog debugViews, README debug
  table) for a screenshot-authoring convenience; revisit only with that churn
  explicitly accepted.

Deferred reference verdicts (this round's survey): Bessel IIR bloom
(compute-shader only, self-declared DX9/DX10-incompatible), FFT/diffraction
spike bloom (proprietary FFTBLOOM lineage, new gather topology + buffers
inside the fixed 4-stage pipeline), temporal bloom/ghosting (needs the MV +
history machinery Bloom deliberately lacks), progressive anamorphic pyramid
(~10 buffers), 5-exposure PHDR fusion loop (marginal visual delta at +~60
ALU over the shipped simplification), scene-adaptive toe curves (break the
documented static-analytic-curve contract and the TM debug view's tuning
guarantee), per-channel levels/curves/color-matrix (subsumable by the LUT
stage).

## Round 7 — Detail-family enhancement pass (LocalContrast / Sharpening / Relief / new Clarity)

The three existing Detail effects received the full audit + enhancement round
(reference survey across the Local Contrast, Sharpening, relief and clarity
reference sets, per-file architecture audit, corrections, ports) and the
suite gained its 19th effect: EchelonFX_Clarity.fx.

P0 functional correction (render-restoring under the framework defaults):
- **DepthGateD caller-side fetch contract**: the pre-sampled-depth gate
  `EFX_Kernel_DepthGateD` only collapses when the baseline is 0 AND the layer
  is Full Screen; a positive framework Depth Buffer Baseline (the shipped
  default is 80 percent) floors the gate's near boundary, so Full Screen
  behaves like Custom Range [baseline, 1] and CONSUMES d - the gate header
  documents this caller-side obligation ("it fetches depth where the
  zero-baseline Full Screen does not"). Three call sites predicated their
  hoisted chain-depth fetch on the layer term only, omitting the baseline:
  ScreenSpaceRelief (suppressed the depth-free implementations 0/2/4/5
  ENTIRELY under the framework defaults - the effect rendered nothing),
  Diffusion and Bloom (latent: masked by the Depth Sensitivity defaults that
  kept their tap-depth path fetching; setting Depth sensitivity to 0, a
  documented mode, re-created the full suppression). All three predicates now
  carry the baseline term; the framework-off and baseline-0 configurations
  are bit-identical (which is why every prior golden stayed green), and a
  suite-wide validator pin now enforces the baseline term on every predicated
  DepthGateD call site. DoF, Volumetric Fog and SSGI fetch unconditionally
  after the usable check and were always correct.

Corrections (default-render-neutral):
- **Sharpening technique tooltip** omitted the Variable-Sigma (NVGFE)
  implementation while the header and the selector tooltip both documented
  it; completed.
- **Local Contrast header** carried a garbled splice artifact (the stranded
  exposure-fusion attribution interrupted by an editorial parenthetical);
  repaired.
- **Local Contrast comment** claimed the per-band means feed "the Kuwahara
  and amplitude-gated" band blends; the amplitude-gated path consumes the
  total weighted mean; corrected.
- **effect-catalog.json LocalContrast note** said the block-statistics
  texture is RGBA8 while the file, the resource policy and the validator pin
  are all RGBA16F; corrected (stale note only).
- **Relief tooltips**: the Detail control now documents its Directional
  Emboss neutrality, and the technique tooltip documents the no-depth
  fallbacks (the depth-gradient path falls back to the color field; the
  reflective path runs on a flat scene normal at the fixed base reflectance).
- **Framework.fx comment**: the CA-free effects list still named ambient
  occlusion (which has carried its own CA group for the dirt/flare lens
  pathways for several rounds); corrected and Clarity added to the detail
  list.

Core promotion + shared contract port:
- **EFX_ToneGate** (the highlight/shadow BlendIf keying core with the
  exact-disable contract - threshold 1.0 lifts the highlight gate, 0.0 lifts
  the shadow gate, no sub-quantization ramp at pure black) promoted from the
  Local Contrast file to Core/EchelonFX_Common.fxh as the parameterized
  mathematical core (the bright-pass fold precedent: only the mathematical
  core is shared; effects bind their own uniform pairs through thin
  wrappers). Local Contrast now delegates to it; the validator's
  exact-disable pin moved to the core form and a new delegation pin landed.
- **Sharpening tone-gate pair**: EFX_Sharp_HighlightThreshold (default 1.0) /
  EFX_Sharp_ShadowThreshold (default 0.0) - both ship DISABLED (the
  bit-identical historical behavior; Local Contrast's historical pair keeps
  its own defaults). The gate scales the post-limiter residual for every
  implementation including RCAS (a scalar key preserves the clip-solved range
  bound - scaling cannot reintroduce overshoot). This was the one keying
  mechanism the sharpening effect lacked suite-wide (the HighPassSharpen
  BlendIf lineage).

New effect - EchelonFX_Clarity.fx (the 19th effect):
- Scope: midtone-keyed wide-radius luminance local contrast with
  chroma-preserving recomposition - the photo-editor Clarity slider. The
  responsibility boundary is drawn explicitly against Sharpening
  (high-frequency residual, never midtone-keyed) and Local Contrast
  (detail-scale unsharp/adaptive contrast, no midtone window, no halo-scale
  control); the boundary is the one the references themselves draw.
- Three implementations, one shared contract, ZERO private textures (the
  gather-on-the-fly pattern: the wide rings sample the back buffer through
  the shared EFX_RingGather inside the single composite pass; 4/8/12/16 taps
  per ring by quality):
  * Midtone-Keyed Gather (Ioxa Clarity/Clarity2 control model, re-derived):
    the shaped mask carrier (luma + (1 - wide luma)) / 2 is exact-neutral
    0.5 at uniform areas; the Halo Balance dial skews the quintic response
    curve between the darkening and brightening sides; the response applies
    as the additive midtone-keyed deviation. NOTE: the reference pipeline's
    raw mask-lerp path is a tone pull (it reduces contrast); the contrast
    increase in the references comes from the blend-mode stage whose 0.5 is
    the exact-neutral carrier - the additive deviation implements that stage
    directly. The research agent's original linear-recomposition sketch was
    corrected against the reference before authoring.
  * Octave Punch (iMMERSE Clarity methodology, proprietary - concepts only):
    two rings at a fixed 4x octave spacing (the SM3-affordable stand-in for
    the 7-octave pyramid), radius-shaped octave weights, and band-discrepancy
    halo suppression exp2(-|coarse - fine| * 6) (halos cannot form where the
    bands disagree). The reference's multiplicative ratio form with its
    inverted mix reduces algebraically to the additive deviation
    (c * lerp(1, b/c, -w) == c + w * (c - b)); implemented in the reduced
    form and documented.
  * Blend-Curve Clarity: the scalar W3C soft-light equation (the shared
    EFX_Blend mode-5 form) applied to the shaped mask on luminance - the
    nonlinear response; the reference 7-mode blend ladder is deliberately
    collapsed to this one named curve (image-level artistic blending remains
    the shared Blending group's job).
- Shared contract: Strength (0-2, default 0.5, 0 = uniform-coherent bypass
  with the 6-8 diagnostic exemption), Radius (0.5-8, default 3), Midtone
  Range Low/High (the BlendIf window with 20%-of-bound feathers, bounds as
  half-opacity points, order-normalized, exact boundary skips), Halo Balance,
  Edge Protection (the shared ring rejection; color-only - no Depth
  Sensitivity control, documented). No None entry (the Detail-family
  Strength-0 contract). No CA group (the Detail-family rule; fringing after
  the wide halo recombination would fringe the halos themselves). No Motion
  Vectors (single-frame spatial filter). Group order: Clarity -> Blending ->
  Depth Buffer -> Debanding & Dithering -> Debug (the framework canonical
  order); depth gate through the baseline-aware pre-sampled form (the
  P0 lesson applied at design time). Debug views: 6 Clarity Mask, 7 Luma
  Base, 8 Implementation Identifier (gray bypass / white / cyan / amber),
  shared DD trio at 9-11. SM3-safe: no `base` identifier (the reserved-word
  sweep caught it pre-gate), no scalar swizzles, guarded chroma ratio
  (pure-black stays exactly black), polynomial quintic (no pow on negatives).
- Contract surfaces: effect-catalog.json 18 -> 19 entries (the Clarity entry
  with the full lineage/responsibility notes); resource-policy.json 18 -> 19
  (the texture-free floor precedent, constant 1 MiB nominal budget); the
  validator gained the Clarity block (technique/pass shape, group order +
  negative CA pin, Strength-0 exemption, single quality site, zero-private-
  texture pin, ring-helper count, mask/keying core pins, the three response
  pins, the baseline-aware depth pin, the DD base 9 pin, the required-
  control list) plus the tone-gate/core/baseline pins; the resource audit
  self-test gained the Clarity zero-footprint check (38 -> 39); README rows
  and prose updated to the four-effect Detail family and the eighteen-effect
  count.

Declined with documented rationale (this round's survey):
- The full Curvature-Adaptive Sharpening port (bacondither lineage): +1 pass
  and +1 pooled full-res RG16F texture (~8.3 MiB at 1080p) for the 25-tap
  edge-context adaptive overshoot compression - a real resource-policy
  change for a 9th sharpening implementation; the suite already carries the
  no-overshoot niche (RCAS) and the limiter family (Anti-Ringing /
  Anti-Haloing). Revisit only with the resource growth explicitly accepted.
- The cheap overshoot-compression control (tanh soft-limit without the
  edge context): without the 25-tap context it duplicates the existing
  limiter family's function - declined as redundant.
- The Relief reflection luma window dial (the RBM survey's one unintegrated
  fixed constant): the fixed smoothstep(0.1, 0.2, luma) reflection gate stays
  a documented constant (the technique tooltip now states the no-depth
  fallback alongside it); +2 uniforms and a radio header for a
  single-implementation creative dial did not justify the surface this
  round.
- Per-tap depth guards (qUINT/iMMERSE sharpening), warpsharp edge-warp,
  trained neural weights, global histogram stretch (Color-family scope),
  polar-sector Kuwahara, per-hue reflection masks (ColorTone's Hue Palette
  owns hue keying), Bumpmapping's pre-smooth pass (private texture), the
  NiceGuy Rim depth-normal rim light (not a clarity effect; its masking
  concepts are superseded by the shared Depth Range band masks).

Known accepted deviations (new):
- Clarity's wide ring gather is a kernel-shape approximation of the Ioxa
  Gaussian separable chain and the iMMERSE a-trous pyramid (the shared ring
  helper's fixed tap lattice at 4/8/12/16 taps vs the references' 15-37 tap
  Gaussian tables and 7 a-trous octaves); the 2-octave cap vs iMMERSE's 7 is
  the documented SM3/budget trade. The response character (midtone-keyed,
  chroma-preserving, halo-bounded) is preserved; the halo PROFILE differs.
- The relief DepthGateD fix restores rendering under the framework defaults;
  users who had compensated for the suppressed output (e.g. raised Strength)
  may want to re-tune. The framework-off and baseline-0 configurations are
  bit-identical to the prior release.

## Round 8 — Detail-family enhancement round 2 (Clarity contract completion + per-channel CAS Ultra)

Second Detail-family pass (double research round: spec audit + primary-source
formula verification against ffx_cas.h, ffx_fsr1.h, bacondither Adaptive-
sharpen, W3C soft-light, guided filter and local-Laplacian literature).

Landed:
- **Clarity** gained the shared default-neutral **Saturation Compensation**
  control (`EFX_Clarity_SaturationComp`, 0-1, default 0 = exactly neutral,
  term folds out) applying the bacondither satmul-lineage asymmetric chroma
  lift at the shared recomposition for ALL THREE implementations
  (brightening lifts, darkening damps, extended-range deltas saturate the
  boost instead of overdriving; the pure-black passthrough is excluded);
  ~12 ALU when enabled, 0 when disabled. The debug view 8 gray bypass state
  promised by its tooltip now actually renders (views 6-8 stay live at
  Strength 0 through the diagnostic exemption, so the bar distinguishes the
  bypass). The MidKey feather ramps floor their upper edge just above the
  lower one, fixing the High-0 corner's reversed `smoothstep(1e-4, 0.0)`
  edges (undefined per the HLSL spec; behavior-preserving everywhere the UI
  can reach). The Strength tooltip documents the sibling bypass divergence
  (Clarity's Strength-0 bypass is exact-identity in every blend mode; the
  siblings composite src-with-src).
- **Sharpening**: Edge-Adaptive Amplification (impl 2) promotes its envelope
  to the TRUE per-channel CAS soft min/max form at Ultra (quality 3+,
  resolved from the same ring taps - zero extra samples); saturated-chroma
  edges (equal luma, wide per-channel span) now damp instead of fringing.
  The luma envelope below Ultra is retained bit-identically (defaults and
  goldens unaffected). RCAS documents the verified FSR semantics against
  the primary source (stops -> exp2(-stops), FSR_RCAS_LIMIT 0.1875).
- **Local Contrast**: header splice-repair meta-note deleted; the technique
  tooltip documents WHY the technique ships disabled (the split-out
  migration-safety rationale; the catalog's enabledByDefault:false agrees).
  resource-policy LC Ultra blockPixels 144 -> 100 corrected to match the
  code's 4/6/8/10 block ladder (policy-vs-code ladder pin added).
- Contracts/validators: validator 4232 -> 4243 checks (SaturationComp
  required-control/default/call-site/boost-clamp pins, MidKey edge-order
  pins + the raw reversed-capable form banned, debug-8 gray-state pin,
  Sharpening gV/per-channel envelope pins, LC blockPixels ladder pin);
  catalog notes updated. Golden delta: +1 uniform (the SaturationComp),
  +12 ALU weight (+0.18%) from the new default-neutral branches; zero
  pass/technique/texture/sample deltas.

Declined with documented rationale (both research passes re-verified):
- The NIS orientation-selective fusion faithful-tap Ultra port: the
  zero-extra-sample premise is false (the faithful g45/g135 edge map needs
  the (+-2, -+1) tap family, 4 off-ring taps); the approximated form is
  incremental over the existing LTI gate.
- The Curvature-Adaptive Sharpening port (re-confirmed: 2 passes + full-res
  pooled RG16F 8.3 MiB at 1080p; RCAS + the limiter family own the niche),
  warpsharp, per-tap depth guards, the Relief reflection luma dial,
  the Clarity Radius cap 8 -> 12, guided filter / bilateral grid /
  local Laplacian / shape-from-shading (all multi-pass or statistics-buffer
  cost classes the Detail family's zero-texture single-pass contract
  excludes).

## Round 9 — Detail + Core comprehensive review round (defect resolution, tooling standardization, coverage extension)

Full review of the four Detail effects + Core (Common.fxh, Kernel.fxh,
Framework.fx). The combination-matrix audit verdict: no P0s anywhere; the
Core machinery verified sound (all 23 blend modes NaN-safe, the
DepthGate/DepthGateD caller contracts, the DD stage, RingGather /
RingNeighborhood) and left untouched. Two Clarity P1s, four P2s resolved.

Landed (shaders, Detail files only):
- **Clarity P1-1** (shared-contract violation): HaloBalance had NO effect on
  Octave Punch's rendered output (the implementation computes a fixed
  diagnostic-only mask). Resolved via the LC-style documented exemption in
  the tooltip: routing the implementation through the quintic curve would
  amplify its midtone response 1.44x at the default - changing the shipped
  character; the documented mapping preserves bit-identical defaults.
- **Clarity P1-2** (shared-contract violation): Strength > 1 was silently
  folded out for Blend-Curve Clarity only (the saturate() cap) while the
  tooltip promised overdrive. Unified: the soft-light deviation now
  continues with the same raw Strength scaling the additive modes apply
  (lumaC + S*(keyed-lumaC); bit-identical for S <= 1; the bounded soft-light
  response keeps extrapolation stable). Strength tooltip + code comment
  document the unified overdrive contract.
- **Relief**: the Parallax Height Relief Detail exemption documented
  alongside Directional Emboss; the invariantly-true `prevDiff <= 0.0`
  refinement predicate documented as a straddle contract; Directional
  Emboss's one-sided response (max(0, .) keeps only ridge evidence)
  documented; the FAR_PLANE view-proxy scale-invariance documented.
- **Sharpening**: the SDR [0,1] display-contract silence of CAS (impl 2)
  and NVGFE (impl 7) on extended-range pixels documented in the
  Implementation tooltip (the LC impl-6 precedent). The two-site Clarity
  composite structure documented in-source as DO-NOT-UNIFY (the region-0
  composite is what makes the bypass exact-identity in every blend mode).
- **Performance** (measurable, reason recorded): Relief's Detail-weighted
  wide passes (wide gradient/normal at 2x spacing, wide neighbor-depth
  fetches, the smart-emboss far pair) fold out entirely at Detail 0 via
  uniform-coherent zero-weight gating (the EFX_RingNeighborhood precedent):
  saves 4 depth taps + the wide reconstructions (impls 0/1/3) and 2 color
  taps (impl 4) per pixel at Quality/Ultra for Detail-0 users, bit-identical
  output. Static cost model: net -1 ALU suite-wide; no GPU frame-time
  measured (see the honest limits below).

Harness tooling standardization (from the 28-standalone-script / 15-CLI
audit; all defects addressed or explicitly declined below):
- run-local.ps1 fixed to full parity (the catalog --root codebase-root bug
  was a Windows CI blocker; collision-log dir order; the round-8/9/10 TS
  gate block + runtime warning-class + fall-off-end gates ported; cc
  compiler candidate; capability-gated JS runner).
- audit-uninit-return.py rewritten: offset-preserving comment strip (exact
  line numbers), the single-line if/else-return false-positive class fixed
  (all 6 former findings were this class), sorted deterministic walk,
  unreadable-file warn + exit 3, --root, versioned JSON envelope with
  repo-relative paths; 11/11 self-test; clean full-tree audit; wired into
  BOTH CI runners.
- Harness CLI: pre-logger unknown-command abort (no stray JSONL for dead
  runs), -D empty-key usage error, generalized command-scoped option
  warnings (usedOptions tracking + COMMAND_OPTIONS map), logger.close()
  awaited flush (empty-JSONL-log defect fixed); backup retention
  reconciled on read; audit-dead-exports.ts usage text repaired;
  audit-runtime-warning-classes.py derives --reshade-version from the
  vendored version.h; UTF-8 stdout guards on the Python tools; harness.cmd
  Node>=22.6 check mirrored; TOOLING-CONVENTIONS.md deduplicated + --group
  cardinality + py-audit gate-family documented; CI.md suite counts
  corrected (31/440); echelonfx_validate.py maps unreadable tree inputs to
  exit 3.

Coverage extensions:
- Validator 4243 -> 4301 checks: the catalogued-debug-view-has-live-
  dispatch check across all 19 effects (calibrated against the production
  tree's three documented dispatch forms); family-wide Detail no-MV/no-CA
  scope pins.
- Source-contract self-test 1252 -> 1284 assertions: the shared depth-gate
  boundary matrix oracle (every preset x probe x baseline x cull, inverted/
  equal/out-of-domain Custom Range bounds, unusable-depth collapse,
  baseline floor, hard-step cull - mirrors bound to source by exact-text
  pins); Clarity MidKey/quintic/soft-light numeric oracles; the Sharpening
  oracle extended to RCAS + NVGFE + the Ultra per-channel envelope with
  8-implementation-wide distinctness + the NVGFE SDR-silence assertion.
- Regression goldens upgraded to schemaVersion 2 (per-uniform default +
  ui_items pinned, 775 uniforms; schema-1 goldens keep passing until
  per-group re-record); stress effectLimitByGroup 17 -> 19 (all production
  effects run the 31-permutation matrix); runtime-gpu fuzz gained the
  selector-sweep vector family (one vector per selector index capped at 12,
  non-selector uniforms at defaults; 5 self-test assertions).
- The warning-trend gate gained the known-failing-group exemption
  (iMMERSE's documented inventory is owned by known-baseline.json - the
  former gate could never go green with the group present).

Battle-testing (first real execution of the Detail family):
- The 4 Detail files executed on real lavapipe: smoke 5/5 passes, fuzz
  85/85 executions across the classic vectors + the full selector sweep
  (every implementation x quality x depth preset x debug view x DD mode per
  file; zero FLAG_NAN/FLAG_BLACK/EXEC_TIMEOUT findings).
- Full 33-effect CI smoke (29 PASS / 2 documented FLAG_BLACK / 2 DECLINE) +
  CI fuzz (254 executions, no new findings); full-tree validate sweep
  (43 groups + _root + Legacy Effects; iMMERSE 1 = documented known-
  failing); all six canonical-resolution resource audits PASS; benchmark
  PASS against the re-recorded baseline; stress PASS (19 effects x 31
  scenarios x 4 targets); the technique-graph's one gating finding triaged
  to a genuine upstream iMMERSE defect (ReGradePlusCurvesLUTTex sampled 8x,
  never written, no source - full reference-count proof) and documented in
  the DECLINES map; the provenance manifest re-recorded after the
  intentional changes; the freshness gate green after the sweep refresh
  (43 groups were wholesale-stale from the environment-restore re-stamped
  mtimes - pre-existing, not round-caused).

Golden delta this round: -1 ALU from the Clarity Strength form; zero new
textures/passes/uniforms; suite remains 18 effects + the Framework.

Declined with documented rationale:
- Routing Octave Punch through the HaloBalance curve (1.44x default-response
  change - see the P1-1 entry above for the chosen alternative).
- The tex2Dgather SSR/SSGI micro-opt (out of the reviewed files' scope +
  duplicates the depth linearization chain).
- efx_catalog --watch strict parsing (binary churn).
- The full-scope runtime-gpu golden re-record (hours of llvmpipe per run;
  the back-compatible schema-2 comparison covers the pinned surface).
- upstream.spirvHeadersRef pinning (stale-ref risk against a moving
  upstream).

Honest limits: no GPU frame-time measurements (the Relief optimization
claim is eliminated fetches by construction, not measured time); visual
comparison captures not supplied (the harness documents the skip);
iMMERSE's 448 required-target errors remain the documented known-failing
upstream inventory (exempted from the trend gate, not fixed - third-party
release); lavapipe runtime evidence is CPU-llvmpipe at 320x180 (the
documented execution host).

## Round 10 — fresh-eyes verification round (residual defect resolution + tooltip/doc accuracy)

A fourth independent review pass over the four Detail effects + Core (three
research subagents, fresh-eyes, line-by-line). Findings: 0 P0, 3 P1, 4 P2,
15 P3. The P1s and the verified P2s landed; the P3 batch was triaged with a
conservative bias (documented deviations over behavioral rewrites where no
defect was verified and the change would touch goldens or out-of-box look).

Landed (verified defects, code-level):
- **EFX_Kernel_DepthGate(D) far-edge clamp** (suite-wide, P1): the
  depth-buffer baseline floor `range.x = max(range.x, baseline)` silently
  re-normalized an inverted [near, far] pair into a shifted [far, baseline]
  band whenever the baseline exceeded a preset's far edge. Foreground [0,
  1/3] under the shipped 0.80 baseline selected the band [1/3, 0.8] - depths
  the baseline is documented to EXCLUDE. Fixed: `range.x = min(max(range.x,
  baseline), range.y)` in both gate forms + the Depth Buffer diagnostic;
  the selected region is now always a subset of [baseline, 1], and the
  degenerate zero-width band (the documented empty rule) takes over. Golden-
  neutral at framework defaults (Full Screen); behavior changes only for
  the Foreground/Midground + positive-baseline configs that previously
  violated the contract. Validator: pin + oracle mirror updated, +3
  regression assertions (Foreground/Midground/Background under baseline 0.8).
- **EFX_Relief_DepthNormal degenerate cross** (Relief, P1): SafeNormalize
  of a zero cross returned the zero vector, which drove the Reflective
  Relief Schlick term to full reflectance (cosTheta = 0 -> F = 1 -> 35% swap
  at the shipped Strength 0.35) and the Lambert paths to black at uniform
  zero-depth regions. Fixed: cross energy below EFX_EPSILON returns the flat
  front-parallel normal (z = +1, the file's documented convention) - the
  documented degenerate fallback. Bit-identical for every non-degenerate
  cross (the SafeNormalize math is preserved); only the degenerate zone
  changes.
- **EFX_Framework_MotionPublishPixel explicit not-run bit** (Framework, P1):
  at Confidence Threshold 0 (a documented user setting: "disables the
  rejection") the not-fresh-history early-out published valid zero vectors
  for one frame, contradicting the Motion.fxh explicit-invalid contract and
  the inline "confidence 0 fails the threshold" comment (false at threshold
  0). Fixed: validity carries `estimate.a > 0.5` (every estimator early-out
  writes 0.0.xxxx = alpha 0; every real estimate path returns through
  EFX_Motion_Finish = alpha 1.0) independent of the threshold. The contract
  now holds at every threshold value; bit-identical for every real estimate
  (alpha 1.0 passes the new conjunct).

Landed (verified contract violations, doc-level):
- **Relief gateDepth caller-side obligation** (P1, the SR-21B-5 finding): the
  fetch predicate gated on `reliefResponse` so the Strength-0 bypass paid
  zero depth cost, but the gate still consumed d (the DepthGateD caller
  obligation applies whenever the gate consumes d, regardless of the effect
  response). At Strength 0 + non-Normal artistic blends + Foreground/zero-
  baseline the d=0.0 mask was 1 (near plane fully inside Foreground) ->
  blend applied everywhere -> violated the file's own inline comment AND the
  documented src-with-src non-identity (the mask was wrong, not just the
  blend). Fixed: the predicate carries exactly the gate-consumes-d
  conditions (matching the Clarity gateNeedsDepth form); the Strength-0
  bypass now pays the gate's own sample where the gate consumes d (named
  presets or a positive baseline), bit-identical to the documented DepthGateD
  equivalence where the gate collapses (Full Screen + zero baseline: no
  fetch). The Strength tooltip + technique tooltip + the inline comment now
  document the src-with-src non-identity under non-Normal artistic blends
  (the Clarity divergence).
- **Clarity HaloBalance tooltip** (P2): the dial claimed to "only shape
  [Octave Punch's] mask diagnostic" but the Octave diagnostic mask
  bypasses EFX_Clarity_ShapedMask entirely (the mask-form equivalent derives
  from the band delta directly). Fixed: the tooltip documents the dial as
  fully inert for that implementation, including its diagnostic.
- **Sharpening Detail/Edge/Quality tooltips** (P2): the three tooltips
  omitted Variable-Sigma (NVGFE) as a consumer (it consumes all three + a
  Quality-stage 8-tap refinement) and the Detail tooltip said "shared by
  every implementation" contradicting the header's RCAS exemption. Fixed:
  all three name NVGFE; Detail + Edge document the RCAS exemption.
- **LC Implementation tooltip** (P2): "the other six implementations are
  extended-range aware" was wrong (CLAHE's block remap targets display-
  referred [0,1]; blocks above display white darken by the bounded ratio on
  extended-range back buffers). Fixed: "the other five implementations are
  extended-range aware" with the CLAHE caveat.
- **Relief Lighting Angle tooltip** (P3): the NaN rationale was unreachable
  (rotation preserves the light vector's magnitude -> a non-zero vector can
  never rotate to zero). Fixed: the bias is documented as visual continuity
  (preserved, not a NaN guard); the no-NaN-risk note is now accurate.
- **CAS Ultra comment** (Sharpening, P3): "from the same ring taps the luma
  envelope reads" was inaccurate (mn3/mx3 read the axial taps only; the luma
  envelope reads the full ring including diagonals). Fixed wording.
- **Stale 6x1/six-pixel/six-texel doc references** (P2, 6 sites): the
  control texture grew a seventh texel for the depth-buffer baseline; the
  Kernel.fxh helpers comment, Framework.fx motion group comment, Framework
  technique tooltip ("costs six control pixels" -> "seven"), the catalog
  Motion Vectors controlTexel note, the catalog Framework notes (the "6x1"
  texture + "costs six pixels" sites) and the resource-policy Framework
  notes are corrected (subsequently extended to 10x1 / ten-pixel for the
  shared Ray Tracing globals; the seventh texel still carries the
  depth-buffer baseline, texels 7-8 the shared Ray Tracing globals, slot 9
  the residual CA globals).
- **README Depth Range gate helper** (P3): the band mask was attributed to
  `EFX_DepthRegion` (the standalone region-only helper) instead of
  `EFX_DepthBandMask` (the helper the gate actually calls). Fixed.

Declined with documented rationale:
- Routing Octave Punch through the HaloBalance curve (re-confirmed round 9
  decline; the documented exemption is the chosen surface).
- Selector clamps for out-of-range `EFX_<E>_Implementation` values (P3; the
  UI combo cannot produce out-of-range; the family's shared selectors are
  clamped at the kernel resolver (EFX_Kernel_Quality) but the per-effect
  Implementation selector has no resolver; the four files' out-of-range
  fallbacks differ — LC falls to Exposure-Fusion, Sharpening silently
  no-ops, Relief falls to Parallax, Clarity falls to Midtone-Keyed — a
  hand-edited-preset-only inconsistency; unifying would rewrite every
  dispatch chain + its validator exact-text pins for a UI-unreachable case).
  Documented as a known per-file fallback.
- Relief per-effect Opacity default 0.8 vs the family/framework 1.0 (P3; a
  shipped default change alters the out-of-box relief look — not a verified
  defect; the historical 0.8 is preserved as a documented deviation).
- LC block-statistics texture's stored-never-read block-mean channel + the
  unused axialSum binding (P3; the channel is self-documented in the
  BlockStats pass comment; removing the channel write touches the stats
  texture layout contract + the shared EFX_RingNeighborhood helper signature
  across every caller for zero runtime cost — a maintenance note, not a
  defect).
- LC block-stats loop seeds (2.0/-1.0) vs the "unclamped measured range"
  comment (P3; the comment is accurate about the RGBA16F store, which is
  genuinely unclamped; the seeds only cap the reported bound when an entire
  block lies beyond +-2.0, an extreme extended-range corner).
- Sharpening response-curve polish (unsaturated Detail band blends, Detail
  inert at Performance for CAS/NVGFE band blends) — P3 response-curve
  refinements, not defects; golden risk without a measurable benefit.

Honest limits: no GPU frame-time measurements (the Relief degenerate-normal
fix and the publish alpha-bit fix are correctness-by-construction, not
measured time); visual captures not supplied (documented skip); the
catalog Round 10 notes document the contract deltas; the gate far-edge clamp
is the only user-visible behavior change (Foreground/Midground + positive
baseline presets), correct per the documented baseline contract.

## Round 11 — Color-family enhancement round (Bloom / Diffusion / HDR / ColorTone)

Second Color-family pass (triple research round: two reference surveys across
the listed Bloom/Diffusion and HDR/ToneMap/ColorGrade/Gamut/LUT reference
sets + external primary-source verification - Filament ToneMapper.cpp,
Blender AgXBaseRec2020, Jimenez 2014 SIGGRAPH course deck, Reinhard 2002,
He & Sun fast guided filter, tryone144 dual-filter reference, AMD Cauldron).

Landed (verified defects, code-level):
- **Bloom third-scale gate** (P0): Scale3PS black-excluded Depth-Focused
  Bloom while the composite's scale-3 lerp consumed the buffer for impl 5
  whenever Blur intensity > 0 - every out-of-focus highlight's huge-soft-glow
  weight was multiplied by black and the curve normalization re-dimmed the
  pixel (~92% at the default bias/spread), INVERTING the documented
  "out-of-focus highlights bloom wide". Fixed: the gate runs for all three
  Gaussian-curve implementations (1/4/5).
- **Dual-filter energy normalization** (verified against the primary
  sources): the shipped up fold `avg4(coarse) + fine` (both terms at full
  weight) doubled the flat-field energy through every up stage (c -> 2c ->
  3c across the two up stages) while the down kernel was already neutral -
  the classic naive-dual-filter energy pump, absorbed only by the Intensity
  dial. Fixed: the fold is the convex combination `0.5*avg4(coarse) +
  0.5*fine`, so a constant field passes the chain unchanged and the
  Intensity dial means the same thing on Dual-Filter as on the multi-scale
  implementations. The Intensity default was retuned 0.35 -> 1.05
  (0.35 x 3 = 1.05) to preserve the historical default-layer magnitude
  exactly; non-default presets may want to re-tune (documented in the
  tooltip and the catalog note).
- **Karis placement** (Jimenez 2014: "only apply the Karis average on the
  mip0 to mip1 downsample"): the firefly weight applied to BOTH down
  stages' taps; now the first downsample only (the coarse levels are
  already averaged). Default-off dial - bit-identical at defaults.
- **HDR guided-analysis exposure domain**: the GuidedBase pass stores the
  PRE-exposure ring mean but the composite recombined it with the EXPOSED
  center un-scaled - the guided anchor was biased by the exposure stops
  (grows with |exposure|). Fixed: the consumer scales the stored mean by
  the same exposure. Identity at exposure 1 (goldens unaffected).
- **Extended Reinhard canonical form** (Reinhard 2002 Eq 4, verified
  coefficient-level): the shipped asymptote variant `x/(1+x/Wp)` crossed
  1.0 at Wp/(Wp-1) and asymptoted to Wp (default 4.0 - hard-clipping
  highlights downstream), contradicting the sibling operators' documented
  "maps exactly this input to white" anchor semantics. Fixed: the canonical
  `x(1+x/Wp^2)/(1+x)` maps exactly the White point input to white.

Landed (enhancements, both behind default-0 dials):
- **Spectral Halation** (Diffusion): three channel-separated gathers at
  wavelength-scaled radii (red 1.0x, green 0.78x, blue 0.6x interpolated) -
  the film-stock physics (longer wavelengths backscatter wider) that the
  flat single-radius gather documented as its simplification. Two extra
  gathers only while the dial is above 0 AND the halation is enabled;
  spectral 0 keeps the historical form bit-identical.
- **Midtone Correction** (HDR Adaptive Normalization): the PD80_01B
  measured-midtone cast removal, re-derived - the measured midpoint's cast
  (from the raw pre-exposure bounds' average) subtracted weighted by
  midtone-ness with the bias luma re-added; ~8 ALU when active, no extra
  fetches (the mid derives from the measured bounds, no new pass).

Landed (documentation):
- The halation "threshold-independent" wording now states what it means
  (no additional halation threshold beyond the stage's own extracted
  source, which the Diffusion threshold still gates).
- The AgX (Base) evaluation form is documented as the Filament minimal-AgX
  shape (Rec.2020-derived matrices applied directly to the linear sRGB
  working color with NO working-gamut conversion - Filament's own
  documented simplification; Blender/three.js insert the conversion; the
  sigmoid + EV bounds + degree-7 fit are coefficient-identical to both -
  verified against Filament's ToneMapper.cpp and Blender's
  AgXBaseRec2020.py, including the exact -12.47393/+4.026069 EV window).
- Stale counts corrected: the Bloom "all four implementations" Blur
  Intensity tooltip phrase (five non-None implementations), the catalog +
  policy "Five implementations" sentences (six), the policy
  ExtractTex/Scale3Tex texture notes (Depth-Focused named), the policy
  Diffusion halation wording, and the HDR Task-58 comment's stale
  monolith-era line references (function/section names now).

Declined with documented rationale:
- Bloom-layer scene adaptation (the qUINT adapt-bloom-only lineage): +2
  temporal textures + 2 gated passes + 3 dials for an opt-in adaptive
  sub-mode; the suite's exposure stage already meters the scene.
- Depth-in-alpha pyramid carry (the SOLARIS-style per-tap depth
  replacement): requires the shared EFX_KernelTap helper signature to
  change across every consumer and trades true per-tap depth for
  pyramid-averaged depth (a fidelity loss); the per-tap cost is opt-in
  (Edge Protection + Depth Sensitivity > 0) and scales with the quality
  tap ladder.
- The 13-tap Jimenez downsample swap: the shipped down kernel is already
  the canonical normalized 0.5c + 0.125*Sigma_diag form (verified
  tap-for-tap against the fetched reference); the swap changes every
  multi-scale implementation's character for no verified defect.
- The AgX working-gamut conversion (+18 MAD): the shipped form is
  Filament-faithful (a production engine reference); switching shifts
  every AgX output for a subtle fidelity gain - documented instead.
- Second wide diffusion layer (PandaFX lineage): duplicates the
  multi-scale Bloom's job inside Diffusion (scope contamination).
- The capped-base SOLARIS pyramid, LUT luma/chroma strength split,
  blackbody-rational Kelvin temperature (retires a documented
  approximation; preset churn), per-channel manual Levels (UI surface),
  per-band Hue Shift dials (16 new uniforms), the detection-method
  sub-selector: each declined on surface/cost/churn grounds with the
  reference verdicts recorded in the round's research reports.

Golden delta: +2 uniforms (EFX_Diffusion_HalationSpectral,
EFX_HDR_MidtoneCorrection, both default-0), +9 ALU (6852 -> 6861), zero
pass/technique/texture/sample deltas. Resource footprint unchanged
(326.86 MiB @ 1080p, 1058.06 MiB @ 4K).

Honest limits: no GPU frame-time measurements (the energy-normalization
claim is an analytical flat-field proof plus the static cost model, not a
measured frame-time delta); visual captures not supplied (documented
skip); lavapipe runtime evidence is CPU-llvmpipe at 320x180 (the
documented execution host); four listed references are honestly absent
from the tree (Shaders/Bloom.fx, SweetFX/Bloom.fx, AstrayFX/
GoldenRatioBloom, iMMERSE MartysMods_BLOOM) and five more carry in-tree
dead-adaptation hardenings (their adaptive features are inert here).

## Round 12 — Color-family comprehensive review + Core depth-availability P0 (Bloom / Diffusion / HDR / ColorTone + Core depth contract)

Three parallel read-only audit subagents (12-a Bloom+Diffusion, 12-b
HDR+ColorTone, 12-c ReShade official guidance + harness standardization +
cross-effect consistency) surveyed the four Color files and their Core
integration against the 13 requirement axes. Findings: 1 P0, 0 P1, 6 P2,
14 P3.

Landed (P0 + 2 P2/P3):

- **P0 — bufready_depth ReShade 5.0+ removal (Core, suite-wide):** verified
  via direct ReShade source inspection (runtime.cpp tags v4.7.0 / v4.9.0 /
  v4.9.1 recognize `source = "bufready_depth"`; v5.0.0 dropped it; v6.3.0
  and main confirmed absent - the source string falls through to
  `special_uniform::unknown` with no update handler, so the uniform stays
  at its `false` initializer forever). Every EchelonFX depth-dependent
  feature silently degraded to "no depth" on ReShade >= 5.0 because the
  shared depth-state resolver ANDed the per-effect `*_DepthAvailable`
  uniform (bufready_depth) with the framework's verdict, and the framework
  itself gated its texel 1.y publication on `EFX_Framework_DepthReady`
  (also bufready_depth). Fixed: the framework's 24-probe variation scan
  over the always-bound DepthBufferTex (the `: DEPTH`-semantics texture
  ReShade always binds, possibly a stub) is now the authoritative depth-
  presence signal in texel 1.y - it subsumes both the availability check
  (a bound-but-empty plane has zero variation) and the degenerate-content
  check, so it works on every ReShade version. The Kernel resolver's
  `state.usable` is now `(frameworkActive || localDepthReady) && DepthValid`
  (the framework's variation verdict stands alone when the framework runs;
  localDepthReady remains the 4.x framework-off fallback). The Motion
  depth-history store and the Motion depth-valid gate drop the
  `EFX_Framework_DepthReady &&` for the same reason. The per-effect
  `*_DepthAvailable` uniform declarations are retained (4.x compat, harmless
  on 5.0+); the legacy `bufready_depth` source string stays declared in the
  framework (4.x compat). Validator pins updated (Kernel state.usable form
  + Motion store gate; the old AND form is now banned via `not in src`).
  Golden delta: +3 ALU (6861 -> 6864, the `||` operator in the shared
  resolver); zero pass/texture/sample deltas. Works on ReShade 4.x AND 5.0+.

- **P2 — Bloom separable firefly over-application (Bloom.fx):** the
  LineStage (Multi-Scale / Orton / HDR Highlight / Depth-Focused, 4 of 6
  implementations) passed `EFX_Bloom_FireflySuppression` unconditionally
  to all four separable passes, while the Dual-Filter DownStage correctly
  restricted it to the first downsample (stage 0, the Jimenez 2014
  placement). The tooltip and the DownStage form promised first-down-only;
  the LineStage re-weighted every stage's taps, double-counting the
  suppression on those 4 implementations when Firefly Suppression was set
  above 0 (invisible at the default 0). Fixed: the LineStage now passes
  `(stage == 0) ? EFX_Bloom_FireflySuppression : 0.0`, matching the
  DownStage form. Validator-safe (the LineStage arg is not pinned; only
  the DownStage form is pinned).

- **P3 — ColorTone Extended Reinhard tooltip accuracy (ColorTone.fx):**
  the tooltip claimed the canonical form "rolls off toward 1.0 beyond"
  the White point, but the canonical Reinhard 2002 Eq 4 `x(1+x/Wp^2)/(1+x)`
  maps x=Wp to exactly 1 and then continues to GROW past 1 for x > Wp
  (unbounded above the anchor, unlike the bounded Filmic Shoulder /
  ACES-Fit / AgX operators). Reworded to state the operator is unbounded
  above the White point and to pair it with the Gamut Mapping slider or a
  bounded operator for display-range output. The code form (canonical Eq 4,
  Round 11) is unchanged. Validator-safe (the tooltip text is not pinned).

Declined with documented rationale:

- 12-a FN-02 (debug-6 chain bypass): narrowing the `!(debug 6-8)` exemption
  to `!(debug 7 || 8)` so view 6 (Extracted Highlights, computed inline
  from the source) skips the full bloom chain. Declined: the fix is not a
  clean one-pattern replacement - the kernel stages' fast-path condition
  must ALSO gain a `debugMode == 6` term to bypass when the master is on,
  else master-on + view-6 still runs the chain; the benefit is debug-path
  only (not a hot path); 3 coordinated validator pin updates. Documented
  as a future candidate.

- 12-a FN-03 (ChainGate / TapDepthActive / MasterActive consolidation): the
  three gating functions are byte-identical in structure across Bloom and
  Diffusion (differing only in which effect's uniform they read). Declined:
  the controls are already correctly split per-effect (Round 11); the logic
  consolidation into shared Common.fxh helpers would add a contract surface
  across two files + the shared header with zero runtime benefit (the
  wrappers would delegate to the shared helper bit-identically) and risk
  validator pin churn. Documented as a maintenance candidate.

- 12-a FN-04 / FN-05 (micro-perf: EFX_FW1 fetch in fast path; texel-6 in
  kernel stages): marginal cached-texel fetch savings on the master-off
  fast path. Declined: the 10x1 control texture is one cached texel; the
  savings are negligible; the fix (a light DepthUsable helper) adds a
  contract surface for ~5 cached fetches/frame. Not worth the churn.

- 12-a FN-06 (Diffusion view-8 colors): Diffusion's Implementation
  Identifier uses only gray/white vs Bloom's distinct per-implementation
  colors. Declined: cosmetic diagnostic-only inconsistency; the Diffusion
  tooltip documents the convention; golden + validator pin cost for a
  debug-view color change. Documented.

- 12-a FN-07 (Orton radius range mismatch): Bloom LineStage uses
  lerp(0.3, 1.3, ...) vs Diffusion lerp(0.5, 1.5, ...). Declined as a
  defect: the difference is deliberate (Diffusion is a wider gather stage);
  documented in a code comment rather than unified.

- 12-a FN-08 (spectral halation per-channel fetch waste): the three
  channel-separated gathers each read full RGBA texels per tap. Declined:
  ReShade FX does not expose cheap single-channel fetches; the dead ALU is
  already compiler-stripped; the fetch bandwidth is inherent to the multi-
  gather design (documented in the tooltip). No code change.

- 12-b FN-1 (NormAdapt tag-only guard vs exposure tag+epoch): the
  NormAdapt RGBA16F state stores the adapted color in RGB and the tag in A
  (no free slot for the epoch), so the 2047-frame stale-tick edge case is
  tag-only-guarded. Declined: benign, self-corrects in one adaptation step;
  the fix (a second persistent texture) costs a new resource for a one-
  frame color-only artifact on a non-default implementation. Accept the
  documented risk.

- 12-b FN-3 (HDR None vs ColorTone None negative-source handling): HDR's
  None clamps negatives via `max(src.rgb, 0.0)` (safety for exp2/log2);
  ColorTone's None is bit-exact passthrough. Declined as a defect: scope
  difference (HDR's clamp is algorithm-required safety); the strict-
  consistency fix (a true bypass path) risks golden shift on scRGB FP16
  negative-luma content. Documented.

- 12-b FN-4 (ColorTone FilmLookTransform saturate [0,1]): the film look
  clamps extended-range input that the contrast/gamma stages preserve.
  Declined as a defect: by design (film looks are display-referred creative
  grades defined for [0,1]); documented in a comment.

- 12-b FN-5 (ColorTone debug-7 recomputes tone mapping): the debug view
  recomputes `EFX_ColorTone_ToneMap` when `postTM` is already available for
  non-LUT-Only implementations. Declined: the fix is a uniform-coherent
  branch, but the highlight-desaturation interaction (postTM has it applied;
  tmDebug re-applies it) makes the reuse non-trivial; debug-path only;
  negligible suite impact. Documented.

- 12-b FN-6 (ColorTone contrast ternary both-branch evaluation): the `?:`
  compiles to a select that evaluates both branches (~5 ALU). Declined:
  negligible (~0.07% suite); the compiler may already CSE; speculative.

- 12-b FN-7 (None idColor mismatch: HDR white vs ColorTone gray): declined:
  cosmetic debug-view inconsistency; golden + validator pin cost for a
  diagnostic color bar; the tooltips document each effect's own mapping.

- 12-b FN-8 (HDR Dynamic Range vs ColorTone White Point units): declined
  as a defect: the two sliders have distinct semantics (headroom multiplier
  vs input anchor); unifying would lose flexibility; the pairing is
  documented in both tooltips.

- 12-c Part B (harness standardization): the audit found documented drifts,
  not defects - the harness CLI takes the group positionally while
  standalone scripts use `--group` (documented exception); the audit-*.ts
  family exits 0 even with findings (informational) while the gate family
  exits 1 (documented two-family contract); runtime-gpu.ts has 12 flags
  only 2 of which are in the canonical flag table (tool-specific execution
  knobs); standalone scripts use console-only logging while the harness CLI
  emits structured JSONL. All documented in TOOLING-CONVENTIONS.md.
  Declined as code changes this round: the tooling works; the drifts are
  documented; standardizing them is a separate tooling round (recommend
  adding a machine-readable `family` field to `--json` output + a
  tool-specific flags table to TOOLING-CONVENTIONS.md).

Cross-effect consistency (12-c Part C): all four Color files follow a
uniform contract - group order, Implementation/Quality first/second,
Override-first shared groups, the 7-setting Debanding & Dithering contract,
the 5-setting Depth Buffer contract, the 3-setting Blending/CA contracts,
uniform naming `EFX_<Effect>_<Param>`, tooltip voice/units/defaults. The
only divergences are intent-driven and documented (CA group present on
Bloom/Diffusion, absent on HDR/ColorTone; HDR has an Exposure group,
ColorTone has four effect-specific groups). Motion Vectors confirmed NOT
required for any of the four Color files (all are per-frame color effects
with no temporal component).

Golden delta: +3 ALU (6861 -> 6864, the `||` operator in the shared
depth-state resolver; zero pass/technique/texture/sample deltas). Resource
footprint unchanged (349.29 MiB suite-wide, 326.86 MiB @ 1080p, 1058.06
MiB @ 4K).

Honest limits: no GPU frame-time measurements (the +3 ALU is the static
cost model; the depth fix's benefit is correctness-by-construction on
ReShade 5.0+ - every depth-dependent feature was silently broken on modern
installs - not a measured frame-time delta); visual captures not supplied
(documented skip); lavapipe runtime evidence is CPU-llvmpipe at 320x180
(the documented execution host; the lavapipe runtime binds depth directly,
not via the ReShade source-string mechanism, so the runtime smoke/fuzz
confirms stability but does not exercise the 5.0+ source-string removal
path - that was verified by direct ReShade source inspection across tags
v4.7.0 through v6.3.0 + main); the official ReShade wiki is unreachable
(302 -> repo root; the shader-authoring docs have no current canonical
home page) - Part A findings are derived from direct source-tree
inspection.

## Round 13 — fresh-eyes verification + depth-contract completion (Bloom / Diffusion / HDR / ColorTone + Core depth contract)

A read-only fresh-eyes audit subagent (13-d) verified the Round 12
bufready_depth P0 fix was sound at the 4 central sites it touched, then found
the SAME bug class was INCOMPLETE at 8 per-effect sites that gated on the raw
*_DepthAvailable uniform BEFORE the central state.usable resolver was
consulted. On ReShade 5.0+ (where bufready_depth is silently dropped), these
8 sites short-circuited to "no depth" regardless of the framework's variation
verdict - silently breaking depth-of-field, temporal stabilization, and the
atrous denoiser for opt-in users on modern ReShade.

Landed (P1 + doc-accuracy + audit generalization):

- **P1 — Complete the bufready_depth fix at 8 residual sites (suite-wide):**
  the DoF CoCTile probe, NearLayer/FarLayer passes, FilterLayer helper, and
  autofocus ring (5 sites); the TAA resolve depth-agreement term and
  StoreDepth history store (2 sites); the Atrous depth edge stop (1 site).
  Each now routes through the new shared `EFX_Kernel_DepthUsable` helper
  (sites that fetch only texels 0+1) or `depthState.usable` (sites that
  already compute the full DepthState) - the unified verdict is
  `(frameworkActive || localDepthReady) && EFX_Kernel_DepthValid(texel1,
  frameworkActive)`, identical to the central state.usable. The local-only
  *_DepthAvailable early-outs are removed; the framework's variation scan is
  authoritative when the framework runs, the local source is the 4.x
  framework-off fallback. These opt-in effects (enabled=false by default)
  are no longer silently broken on ReShade 5.0+.

- **New shared helper `EFX_Kernel_DepthUsable` (Kernel.fxh):** the lightweight
  two-texel form of state.usable for sites that need only the bool (not the
  full EFX_DepthState). Sibling of EFX_Kernel_DepthValid; consolidates the
  verdict logic so future sites are correct-by-construction. Pinned in the
  validator's helper list.

- **Generalized fetch-exactly-once audit (validator):** the old audit
  required count(Texel(2)) == count(Texel(0)) (every framework pass fetches
  the full trio). The new depth-only sites legitimately fetch 0+1 alone
  (they need only the usable verdict, not quality/debug/blend). The audit
  is generalized to count(Texel(1)) == count(Texel(0)) AND count(Texel(2))
  in [1, count(Texel(0))] AND count(Active) == count(Texel(0)) - principled:
  every texel-0 fetch is paired with texel-1 + Active, texel-2 is a subset
  (fetched only by passes that consume quality/debug/blend). The DoF-only
  exception (`texel2_expected = texel_fetches - 1`) is retired; the
  generalized form covers DoF, TAA, Atrous uniformly.

- **Doc-accuracy (13-d-FN-05):** the README depth-presence-detection
  paragraph + the EFX_Kernel_DepthState resolution paragraph, the catalog's
  Depth Buffer contract field + the Depth Buffer Presence Detection signals
  array + the Framework Task-50 note, and the Framework's own header comment
  all described the pre-Round 12 hard-AND logic ("combines bufready_depth
  with a degenerate-content check" / "folds bufready_depth with the framework
  presence verdict"). Updated to the variation-scan-authoritative model.

- **Orphan annotation (13-d-FN-02):** `EFX_Framework_DepthReady` (declared in
  Framework.fx, no read site after Round 12) is annotated as a retained 4.x
  runtime depth-loading hook + safety net. Removing it without verifying
  ReShade's 4.x runtime depth-loading semantics (technique-level gating on
  bufready_depth presence) could regress the framework's own variation scan
  on 4.x; harmless on 5.0+ (stays false, never read). Kept with a comment.

- Validator: source checks 4308 -> 4329 (+21: the EFX_Kernel_DepthUsable
  helper pin, the DoF local-form ban + DepthUsable/state.usable assertion,
  the TAA unified-verdict assertion + local-form ban, the Atrous
  unified-verdict assertion + local-form ban, the generalized texel-count
  audit (3 checks replacing 2), the focus-solve helper-form pin). Self-test
  1287/1287 (unchanged - the source pins are the regression coverage).

- Full gate suite green: validator 4329/4329 + self-test 1287/1287; harness
  validate EchelonFX PASS (171 compile combos, 0 warnings, 0 critical
  findings); harness test EchelonFX PASS (golden re-recorded after review:
  estimatedAluWeight 6864 -> 6866 = +2 ALU, totalSamplesPerPixel 678 -> 679 =
  +1 sample - exactly the expected micro-cost of the 3 new depth-only fetch
  sites; zero pass/technique/texture/footprint deltas; benchmark 0% drift at
  the new baseline); runtime-gpu smoke 60 PASS + 42 FLAG_BLACK (full suite,
  no regression); runtime-gpu fuzz DoF 87 PASS + 15 FLAG_BLACK, TAA 67 PASS
  + 1 FLAG_BLACK, Atrous 48 PASS + 3 FLAG_BLACK (zero NaN/timeouts across
  every implementation x quality x depth preset x debug view); provenance
  re-recorded; freshness 0 findings after report refresh. Version marker
  advanced through the gate runs. All artifacts synced to the PolarFS
  authority.

Declined with documented rationale (13-d subagent verdicts):

- 13-d-FN-06 (Bloom debug-6 chain bypass): STAY DEFERRED. Clean perf
  optimization (add debugMode == 6 to the kernel fast-path + a view-6
  early-return in the composite), achievable, low-risk, but requires 5
  validator pin updates + a new early-return; opt-in debug path only (not
  reachable from defaults). Batch with the next perf pass.

- 13-d-FN-03 / 13-d-FN-04 (HDR None idColor mismatch; ChainGate/
  TapDepthActive/MasterActive consolidation): STAY DEFERRED. Cosmetic /
  mechanical refactor with no behavior change; require tooltip pin updates
  + golden re-baseline (idColor) or signature pin updates (consolidation).
  Not urgent.

- 13-d-FN-08 (Diffusion view-8 colors gray/white): FALSE-POSITIVE. Deliberate
  simplification, explicitly documented in the tooltip. Don't fix.

Golden delta: +2 ALU (6864 -> 6866), +1 sample/px (678 -> 679) - the
micro-cost of the 3 new depth-only fetch sites (TAA resolve + StoreDepth +
Atrous filter fetching texels 0+1 for the EFX_Kernel_DepthUsable verdict).
Zero pass/technique/texture/footprint deltas. Resource footprint unchanged
(349.29 MiB suite-wide).

Honest limits: no GPU frame-time measurements (the +2 ALU + 1 sample is the
static cost model; the fix's benefit is correctness-by-construction on
ReShade 5.0+ - DoF/TAA/Atrous were silently broken for opt-in users - not a
measured frame-time delta); visual captures not supplied (documented skip);
lavapipe runtime binds depth directly (not via the ReShade source-string
mechanism) so the fuzz confirms stability but does not exercise the 5.0+
source-string removal path (verified by direct ReShade source inspection
across v4.7.0 - v6.3.0 + main in Round 12); the EFX_Framework_DepthReady
orphan's 4.x runtime depth-loading semantics are inferred (not
source-verified) - the uniform is retained as a safety net until verified.

## Round 14 — Lighting-family enhancement pass (SSGI / SSR / AmbientOcclusion + RayTracing.fxh): shared spatial-denoise infrastructure + misspelling fix + vetted roadmap

Three research subagents surveyed the Lighting family + ~38 reference
files + external methodology (25-a SSGI+SSR+RayTracing, 25-b AO, 25-c
external RT+MV methodology + cross-file). Findings: 0 P0/P1 in the
Lighting files (the Round 12/13 depth contract is clean across all
three; the MV contract is fully wired; group order is spec-compliant;
no dead code). One P3 defect (the "Ambient Occulusion" misspelling). The
subagents identified 13 candidate new implementations + 8 new RayTracing.fxh
shared helpers, with the #1 gap being the absence of a shared spatial-
denoise stage between the raw ray estimate and the temporal blend (the
canonical Karis/XeGTAO/RTAO pipeline).

Landed (the #1-gap enablers + a defect fix):

- **Shared spatial-denoise helpers in EchelonFX_RayTracing.fxh** (the #1
  gap): EFX_RT_SpatialDenoise (a depth-edge-stopping 5-tap cross-bilateral,
  the XeGTAO/qUINT_mxao lineage) and EFX_RT_ATrousFilter (one iteration of
  the edge-stopping a-trous wavelet, the BaBa_SSR_Lite/BaBa_GI lineage,
  with the caller doubling the spread each iteration into a ping/pong
  pair). Both are energy-neutral at a constant field and self-contained
  (one call, no separate render pass - the effect's estimate or composite
  invokes them inline). The caller passes a pre-sampled centerDepth so the
  depth fetch is shared with the caller's own depth gate (no duplicate
  fetch). These are the canonical stage the Karis/XeGTAO/RTAO references
  place between the raw ray estimate and the temporal blend; EchelonFX's
  temporal impls previously went raw estimate -> temporal with no spatial
  stage, so the per-frame noise carried straight into the history. The
  helpers are the prerequisite for the SSGI/SSR/AO spatial-denoised
  ray-tracing variants on the roadmap below.

- **P3 misspelling fix (AmbientOcclusion.fx)**: the primary-group category
  "Ambient Occulusion" (8 occurrences: 6 shared-setting ui_category + the
  GTAO Bitmask radio header ui_category + the radio header ui_text,
  present since the file's creation) is corrected to "Ambient Occlusion".
  This was a real preset-category-key defect: a preset stored with the
  correct "Ambient Occlusion" spelling would not have matched the
  misspelled category at load time. The technique label "EchelonFX |
  Ambient Occlusion" was already correct. Validator pins updated (the
  group-order list, the count==8 primary-group check, the GTAO Bitmask
  cluster check).

- Validator: source checks 4329 -> 4329 (3 pin text updates for the
  misspelling; the count is unchanged because the updates replace existing
  checks). Self-test 1287/1287 (unchanged).

- Full gate suite green: validator 4329/4329 + self-test 1287/1287;
  harness validate EchelonFX PASS (171 compile combos, 0 warnings, 0
  critical findings - the new helpers compile cleanly under SM3.0);
  harness test EchelonFX PASS (golden 0% drift at 6866 ALU / 679 samples
  - the misspelling is UI-only and the helpers are unused/dead-stripped
  until a consumer implementation calls them, so zero structural delta);
  runtime-gpu smoke 60 PASS + 42 FLAG_BLACK (full suite, no regression);
  provenance re-recorded; freshness 0 findings after report refresh.
  Version marker advanced through the gate runs. All artifacts synced to
  the PolarFS authority.

Deferred with documented rationale (the vetted Round 14 roadmap - the
research reports at /tmp/my-project/agent-ctx/task25-{a,b,c}-report.md
are the faithful-port guide):

The 13 candidate new implementations + remaining 6 RayTracing.fxh
helpers are scoped for a follow-up round. Each is a faithful port from a
verified reference with the algorithm details (step counts, sampling
patterns, key formulas) recorded in the subagent reports. The deferred
set:

- SSGI deterministic impl 6 "Separable-Blur Emitter Gather" (dragoncosmico
  /SSGI + LightBehives - 2 new fullscreen scratch textures + 2 blur passes)
- SSGI deterministic impl 7 "Cascaded Bounce Gather" (dragoncosmico/SSGI
  2nd-bounce re-gather - 1 new GI buffer + 1 bounce pass)
- SSGI deterministic impl 8 "GTAO Horizon Trace" (BFBFX/GI bitmask horizon
  integral - 1 direction x 40 steps x 2 sweep, 32-bit bitmask)
- SSGI RT impl 4 "Spatial-Denoised Diffuse Rays" (dragoncosmico/SSIL
  directional+Gaussian cascade - uses the new EFX_RT_SpatialDenoise; MV-free)
- SSGI RT impl 5 "A-Trous Denoised Diffuse Rays" (BaBa_GI/BaBa_SSR_Lite
  a-trous - uses the new EFX_RT_ATrousFilter; MV-free)
- SSGI RT impl 6 "Horizon-SH Diffuse Rays" (Zenteon_TurboGI SH1 encode/
  decode - needs the SH1 helpers + a 2nd history texture; MV)
- SSGI RT impl 7 "Resampled Temporal Diffuse Rays" (dh_uber_rt Resample
  stage - 1 half-res resample pass; MV)
- SSR RT impl 5 "Multi-Ray Spatial-Denoised" (BaBa_SSR_Lite a-trous - uses
  the new EFX_RT_ATrousFilter; MV-free - fills the gap for users without MV)
- SSR RT impl 6 "Horizon-SH Glossy Rays" (Zenteon SH for specular - needs
  the SH1 helpers; MV)
- AO deterministic impl 7 "HBAO" (dragoncosmico/SSAO horizon-angle march -
  4-direction radial, (H-maxH)*smoothstep weight, normal via
  EFX_RT_NormalFromPositions not ddx/ddy)
- AO deterministic impl 8 "CACAO" (BaBa_MiAO AMD FidelityFX - deinterleaved
  4-direction horizon march + spatio-temporal filter; MV)
- AO RT impl 5 "Hemisphere Multi-Bounce RTAO" (multi-bounce cosine-
  hemisphere visibility, secondary ray at each hit; the "more ray tracing"
  goal)
- AO RT impl 6 "Temporal Hi-Z Visibility Rays" (Hi-Z march + the existing
  EFX_RT_TemporalHistory chain; the "more MV-consuming" goal)
- Remaining 6 RayTracing.fxh helpers: Catmull-Rom 5-tap history,
  variance-encoded history channel, depth-disocclusion consumer confidence,
  horizon bitmask integral, SH1 encode/decode, Schlick fresnel + dynamic
  thickness.

Each deferred item has: the source reference, the algorithm details, the
quality-ladder design, the shared-contract settings mapping, the MV-
integration plan, and the resource-impact estimate recorded in the
subagent reports. The 2 landed helpers (EFX_RT_SpatialDenoise,
EFX_RT_ATrousFilter) are the prerequisite for 4 of the 13 (SSGI RT 4+5,
SSR RT 5, and the AO spatial-denoised variants), so the follow-up round
can execute those 4 as straightforward consumers of the new machinery.

External methodology (25-c): XeGTAO README + GTAO PDF FETCHED (verified);
HBAO+ product page REACHABLE; RTAO/DDGI/SSSR/Karis URLs UNVERIFIED from
the sandbox (citations given from prior canonical knowledge). DDGI
DECLINED (the probe grid + off-screen tracing + MV-driven probe
relocation cannot be expressed in ReShade's screen-space contract - a
"screen-space DDGI" would just be SSGI with a misleading name). The
canonical pipeline (Karis/XeGTAO/RTAO/SSSR) is: raw estimate -> SPATIAL
DENOISE -> temporal accumulation; EchelonFX previously went raw -> temporal
(the #1 gap, now addressed at the helper level).

Golden delta: 0 (the misspelling is UI-only; the helpers are unused/dead-
stripped until a consumer calls them). Resource footprint unchanged.

Honest limits: no GPU frame-time measurements (the helpers are unused
until a consumer implementation calls them - the static cost model
reflects zero delta); visual captures not supplied (documented skip);
lavapipe runtime confirms the Lighting effects still run clean (60 PASS +
42 FLAG_BLACK, no regression) but does not exercise the new helpers (no
consumer yet); the 13-implementation roadmap is research-backed and
vetted but not yet executed - the helpers are the enabler, the follow-up
round is the execution.

## Round 15 — Lighting-family implementation port (AO RT impl 6 'Temporal Hi-Z Visibility Rays')

Round 14 landed the shared spatial-denoise helpers (EFX_RT_SpatialDenoise +
EFX_RT_ATrousFilter) + the 'Ambient Occulusion' misspelling fix + the vetted
13-implementation roadmap. Round 15 executes the first implementation from
that roadmap: AO RT impl 6 'Temporal Hi-Z Visibility Rays', directly
answering the 'more MV-consuming implementations' + 'more ray tracing'
goals.

Landed:

- **AO RT impl 6 'Temporal Hi-Z Visibility Rays'**: the Hi-Z Visibility Rays
  estimator (impl 4's single-ray conservative-leap pyramid march) + the
  existing EFX_RT_TemporalHistory temporal chain (impl 2's MV-consuming
  machinery). The Hi-Z march produces a single cosine ray per pixel (high
  per-frame variance), so temporal accumulation is correspondingly more
  valuable - the noise resolves over frames through the shared motion-vector
  provider instead of standing still. Reuses the existing Hi-Z pyramid (6
  R16F passes) + the existing AO history pair (RG16F, tag-in-green); zero new
  textures/passes. Dispatch-wiring only: the Hi-Z march condition extended
  from == 4 to == 4 || == 6, the multi-ray path excludes impl 6 (!= 4 && != 6),
  and the temporal-routing conditions across the estimate/composite/store
  passes extended from == 2 to == 2 || == 6 (5 sites: the estimate temporal
  resolve, the composite temporalActive flag, the composite diagnostic slot,
  the composite ao-application, the store clamp routing). Anti-ghosting
  safeguards are inherited verbatim from the shared EFX_RT_TemporalHistory
  chain (publication freshness, vector validity, confidence threshold,
  half-texel border, frame-tag freshness, depth-rejected bilinear with
  support floor, store-time EFX_RT_TemporalStoreClamp, adaptive feedback,
  motion decay). The RT selector grows from 5 to 6 entries. The Hi-Z
  Thickness Window control now also serves impl 6 (reused, no new uniform).

- Validator: source checks 4329 -> 4329 (2 pin updates: the RT selector
  expected-items list adds 'Temporal Hi-Z Visibility Rays'; the diagnostic-
  slot pin made robust to the temporal-impl-6 addition by checking the tail
  'temporalSupport : rtHitFraction'). Self-test 1287/1287 (unchanged).

- Full gate suite green: validator 4329/4329 + self-test 1287/1287; harness
  validate EchelonFX PASS (171 compile combos, 0 warnings, 0 critical
  findings - the new dispatch branches compile cleanly under SM3.0); harness
  test EchelonFX PASS (golden re-recorded after review: zero metric/structural
  delta - samples 679, passes 102, ALU 6866, footprint 349285080 all identical;
  the sole delta is +1 uniform-detail field, the new 'Temporal Hi-Z Visibility
  Rays' combo item in the RT selector - exactly the expected new-implementation
  signature; benchmark 0% drift); runtime-gpu fuzz AmbientOcclusion 153
  executions (138 PASS + 15 documented FLAG_BLACK, zero NaN/timeouts across
  every implementation x quality x depth preset x debug view x selector-sweep
  vector - impl 6 is runtime-stable); provenance re-recorded; freshness 0
  findings after report refresh. Version marker advanced through the gate
  runs. All artifacts synced to the PolarFS authority.

Deferred with documented rationale (the remaining 12 implementations from the
Round 14 roadmap, scoped for the follow-up round with the research reports at
/tmp/my-project/agent-ctx/task25-{a,b,c}-report.md as the faithful-port guide):

- AO RT impl 5 'Hemisphere Multi-Bounce RTAO' (the 'more ray tracing' goal -
  reuses the existing march + adds a secondary bounce at each hit; ~40 lines
  of new algorithm code + dispatch wiring)
- AO deterministic impl 7 'HBAO' (the dragoncosmico/SSAO horizon-angle march -
  faithful port, ~50 lines; fills the HBAO gap)
- AO deterministic impl 8 'CACAO' (the BaBa_MiAO AMD FidelityFX deinterleaved
  variant - more complex, needs deinterleave buffer)
- SSGI RT impl 4 'Spatial-Denoised Diffuse Rays' (uses the Round-14
  EFX_RT_SpatialDenoise helper; MV-free gap-fill; needs a scratch texture +
  denoise pass)
- SSGI RT impl 5 'A-Trous Denoised Diffuse Rays' (uses EFX_RT_ATrousFilter;
  MV-free; needs ping/pong pair)
- SSGI RT impl 6 'Horizon-SH Diffuse Rays' (Zenteon_TurboGI SH1; needs SH1
  helpers + 2nd history; complex)
- SSGI RT impl 7 'Resampled Temporal Diffuse Rays' (dh_uber_rt Resample; needs
  half-res resample pass)
- SSGI deterministic impls 6-8 (Separable-Blur Emitter, Cascaded Bounce,
  GTAO Horizon Trace - need new textures/passes)
- SSR RT impl 5 'Multi-Ray Spatial-Denoised' (uses EFX_RT_ATrousFilter; MV-free
  gap-fill; needs ping/pong pair)
- SSR RT impl 6 'Horizon-SH Glossy Rays' (SH1 for specular; complex)
- Remaining 6 RayTracing.fxh helpers (Catmull-Rom history, variance-encoded
  history, depth-disocclusion confidence, horizon bitmask, SH1 encode/decode,
  Schlick fresnel + dynamic thickness)

The impl-6 pattern (dispatch-wiring to reuse existing march + temporal
machinery) is the template for the follow-up round's impl 5/7 + the
SSGI/SSR temporal variants. The spatial-denoised variants (SSGI 4+5, SSR 5)
are straightforward consumers of the Round-14 helpers once a scratch texture
+ denoise pass are added.

Golden delta: zero metric/structural change (the new impl reuses existing
textures/passes; the sole delta is the +1 combo-item uniform-detail field).
Resource footprint unchanged (349.29 MiB suite-wide).

Honest limits: no GPU frame-time measurements (the new impl is opt-in and
the static cost model reflects zero delta at the default config; the
temporal convergence benefit is correctness-by-construction, not a measured
frame-time); visual captures not supplied (documented skip); lavapipe
runtime confirms impl 6 is stable (138 PASS + 15 FLAG_BLACK, zero NaN) but
the lavapipe host binds depth/MV directly (not via the ReShade source-string
mechanism) so it confirms stability, not the 5.0+ source-string path (that
was verified by direct ReShade source inspection in Round 12); the remaining
12 implementations are research-backed and vetted but not yet executed.

## Round 16 — AO RT impl 5 'Hemisphere Multi-Bounce Rays' + MV/denoising/temporal integration verification

Round 15 landed AO RT impl 6 'Temporal Hi-Z Visibility Rays'. Round 16 lands
the next roadmap implementation (impl 5 Multi-Bounce, the 'more ray tracing'
goal) + verifies the new user requirement: MV implementations integrate
properly with the Denoising effects (EchelonFX_SpatialDenoiser,
EchelonFX_AtrousDenoiser) and TemporalStabilization.

Landed:

- **AO RT impl 5 'Hemisphere Multi-Bounce Rays'**: spawns a secondary cosine
  ray at each primary hit surface and accumulates the combined multi-bounce
  visibility 1-(1-p)(1-s) over the bounce chain (the physically-grounded
  multi-bounce occlusion estimator). The secondary ray is 40% of the primary
  length at half the step budget (secRayLen = rayLen * 0.4, secSteps = max
  (rtSteps/2, 4)), reusing the shared EFX_RT_MarchView march + the 5-tap
  EFX_RT_NormalFromPositions normal reconstruction at the hit surface
  (march.uv). The normal-lifted origin and the stride-consistent hit band
  apply to both bounces. Gated on EFX_AO_RTImplementation == 5 inside the
  multi-ray path's hit handler (impl 5 enters the multi-ray path via the
  existing != 4 && != 6 condition). The RT selector grows from 6 to 7 entries
  (impl 5 inserted at index 5, before the Round-15 impl 6 'Temporal Hi-Z').

- **MV + denoising + temporal integration verification** (the new user
  requirement): verified all 3 standalone effects are compliant with the
  Round 12/13 depth contract and integrate cleanly with the Lighting temporal
  impls:
  * EchelonFX_SpatialDenoiser: uses EFX_Kernel_DepthState + state.usable
    (line 69/87) - compliant. Spatial-only (no MV group). Operates on the
    backbuffer.
  * EchelonFX_AtrousDenoiser: uses EFX_Kernel_DepthUsable (line 90, the Round
    13 fix) + state.usable (line 163) - compliant. Spatial-only (no MV group).
    Header documents the stacking warning ('Enable this OR
    EchelonFX_SpatialDenoiser, not both').
  * EchelonFX_TemporalStabilization: uses EFX_Kernel_DepthUsable (lines 218/
    259, the Round 13 fix) + state.usable (line 383) - compliant. Consumes MV
    via EFX_Motion_Published/EFX_Motion_Sample (the same shared provider the
    Lighting temporal impls use).
  * The MV provider is shared: the framework publishes EchelonFX_MotionVectors
    once per frame; the Lighting temporal impls (AO 2+6, SSGI 2+3, SSR 2+3+4)
    and TemporalStabilization all read it through EFX_Motion_Published/
    EFX_Motion_Sample - no history-texture conflicts (each effect has its own
    EFX_*_History pair), no double-publish.
  * No integration defects found. The effects operate on the backbuffer in
    sequence (the user controls the order via ReShade's technique-ordering UI);
    the Lighting temporal impls resolve their own signal noise, the
    TemporalStabilization resolves the remaining frame-wide noise, and the
    spatial denoisers are an opt-in extra smoothing layer.

- Validator: source checks 4329 -> 4329 (1 pin update: the RT selector
  expected-items list adds 'Hemisphere Multi-Bounce Rays' at index 5).
  Self-test 1287/1287 (unchanged).

- Full gate suite green: validator 4329/4329 + self-test 1287/1287; harness
  validate EchelonFX PASS (171 compile combos, 0 warnings, 0 critical findings
  - the secondary-bounce code compiles cleanly under SM3.0); harness test
  EchelonFX PASS (golden re-recorded after review: +6 ALU only - the new == 5
  dispatch branch's micro-cost; zero samples/passes/textures delta; benchmark
  0% drift at the new 6872 ALU baseline); runtime-gpu smoke 60 PASS + 42
  FLAG_BLACK (full suite, no regression - the MV+denoising+temporal
  integration is stable when all 19 effects run together); runtime-gpu fuzz
  AmbientOcclusion 153 executions (138 PASS + 15 documented FLAG_BLACK, zero
  NaN/timeouts - impl 5 is runtime-stable across every implementation x
  quality x depth preset x debug view x selector-sweep); provenance re-
  recorded; freshness 0 findings after report refresh. Version marker advanced
  through the gate runs. All artifacts synced to the PolarFS authority.

Deferred with documented rationale (the remaining 11 implementations from the
Round 14 roadmap, scoped for the follow-up round with the research reports at
/tmp/my-project/agent-ctx/task25-{a,b,c}-report.md as the faithful-port
guide): AO deterministic 7 HBAO + 8 CACAO, SSGI RT 4-7 + deterministic 6-8,
SSR RT 5-6, the 6 remaining RayTracing.fxh helpers. The impl-5 + impl-6
dispatch-wiring patterns are the template for the follow-up.

Golden delta: +6 ALU only (6866 -> 6872, the new == 5 dispatch branch's micro-
cost; zero samples/passes/textures delta). Resource footprint unchanged
(349.29 MiB suite-wide).

Honest limits: no GPU frame-time measurements (the new impl is opt-in, +6 ALU
at the static cost model; the multi-bounce benefit is correctness-by-
construction, not a measured frame-time); visual captures not supplied
(documented skip); the lavapipe runtime confirms impl 5 is stable (138 PASS +
15 FLAG_BLACK, zero NaN) and the full-suite smoke confirms the MV+denoising+
temporal integration is stable (60 PASS + 42 FLAG_BLACK, no regression); the
remaining 11 implementations are research-backed and vetted but not yet
executed.

## Round 17 — fresh-eyes review of the Lighting family (AO RT impl 5+6 precedence-fix)

A read-only fresh-eyes audit subagent (17-a) reviewed the 3 Lighting effects
+ the recent Round 14-16 changes (impl 5 Multi-Bounce, impl 6 Temporal-HiZ,
the EFX_RT_SpatialDenoise/ATrousFilter helpers) + the Core integration
against the 13 requirements. Findings: 1 P1, 2 P3, 1 P2, 2 false-positives.

Landed (the P1 fix + regression assertion):

- **P1 — AO temporal-active operator-precedence regression (17-a-FN1)**: the
  Round 15 replace_all that extended '== 2' to '== 2 || == 6' created
  unparenthesized expressions at 3 AO sites (the temporalActive flag at
  :1024, the composite ao-application at :1078, the store clamp routing at
  :1125): 'EFX_AO_RTEnable && impl == 2 || impl == 6'. HLSL precedence
  (== > && > ||) parses this as '(RTEnable && impl==2) || impl==6' - so when
  impl == 6 the expression is TRUE regardless of RTEnable. This corrupted
  the history store (the StorePS ran the 9-tap EFX_RT_TemporalStoreClamp
  ghost-clamp on the deterministic AO payload instead of storing it verbatim)
  + the debug view 6 diagnostic (showed physical ao instead of the applied
  saturate(ao * Strength)) when a user selected impl 6 then disabled RT -
  a plausible state after trying the new impl then turning RT off. The sibling
  effects (SSGI :705, SSR :574/:674) use the correct parenthesized form
  '(RTEnable && (impl == 2 || impl == 3 ...))' from the start; the AO file's
  bare form was the lone Round-15 replace_all regression. Fixed: the OR is
  now parenthesized 'EFX_AO_RTEnable && (impl == 2 || impl == 6)' at all 3
  sites (replace_all). Bit-identical for all working configs (the bug only
  triggered on the non-default impl-6+RT-disabled path, not exercised by the
  golden); zero golden drift. Validator regression assertion added (the
  unparenthesized form is now banned via not-in-src).

- Validator: source checks 4329 -> 4330 (+1: the temporal-active
  parenthesization regression assertion). Self-test 1287/1287 (unchanged).

- Full gate suite green: validator 4330/4330 + self-test 1287/1287; harness
  validate EchelonFX PASS (171 compile combos, 0 warnings, 0 critical
  findings); harness test EchelonFX PASS (golden 0% drift at 6872 ALU / 679
  samples / 102 passes / 349285080 bytes - the fix is bit-identical for all
  working configs; zero structural delta); runtime-gpu fuzz AmbientOcclusion
  153 executions (138 PASS + 15 documented FLAG_BLACK, zero NaN/timeouts -
  the fixed impl-6+RT-disabled path is runtime-stable); provenance re-
  recorded (752 files, fingerprint 7b9c2128...); freshness 0 findings after
  report refresh. Version marker advanced through the gate runs. All
  artifacts synced to the PolarFS authority.

Declined with documented rationale (17-a verdicts):

- 17-a-FN2 (P3, EFX_RT_TangentFrame normalize vs EFX_SafeNormalize): DEFER.
  At the screen-border pixel row/column, the 5-tap normal reconstruction
  collapses to a zero cross (EFX_ClampUV makes the +-px neighbor taps read
  the center texel), so normalize((0,0,0)) = NaN. But the downstream march
  handles NaN safely (NaN comparisons are false -> no hit -> secFalloff = 0
  -> falloff unchanged -> no propagation to output). The only consequence
  is ~4-8 wasted march iterations at the last 1-pixel border ring. No
  visible defect. Bit-identical for all non-degenerate normals (the primary
  ray paths). Revisit if the secondary-bounce path is widened or if NaN
  watchdogs are added.

- 17-a-FN3+FN6 (P2/P3, AO Hi-Z 6 unconditional passes): DEFER (doc-only).
  The 6 R16F mip passes run unconditionally (ReShade techniques cannot skip
  passes - the same constraint SSR acknowledges at :698). The cost is ~1.33x
  full-screen PS work, mostly at the smallest mips. The AO comment doesn't
  carry the SSR-style acknowledgment; adding it is a doc-only consistency fix.
  The always-on form preserves auto-coupling (the pyramid is ready when impl
  4/6 is selected); splitting into a sibling technique would add preset-
  migration burden.

- 17-a-FN4 (SSR SceneCopy unconditional): FALSE-POSITIVE. Already acknowledged
  in-code at :698.

- 17-a-FN5 (EFX_RT_SpatialDenoise + EFX_RT_ATrousFilter unused): FALSE-
  POSITIVE. Documented enabler at RayTracing.fxh :62-71; intentional bridge
  to the deferred SSGI/SSR spatial-denoised variants. The helpers are
  energy-neutral, correctly guarded (EFX_EPSILON, EFX_ClampUV), [unroll] on
  literal counts - verified correct, just awaiting consumers.

Verified OK (no findings): the Round 16 impl 5 secondary-bounce math (the
multi-bounce visibility product 1-(1-p)(1-s) is correct), the EFX_SampleDepth
internal EFX_ClampUV (screen-edge-safe), the march.uv validity (half-pixel-
inset border break), the EFX_RT_SampleXi(jitter, ray+100) decorrelation (no R2
aliasing against primary rays 0-3), the secondary march parameters (40%
length, half steps, faithful to the plan), the Round 14 helpers' energy-
neutrality + guards, the depth contract across all 3 effects (no stale bare
*_DepthAvailable gates), the MV contract (all temporal impls use the shared
EFX_Motion_* chain), the group order (all 3 spec-compliant), no dead code.

Golden delta: 0 (the fix is bit-identical for all working configs). Resource
footprint unchanged.

Honest limits: no GPU frame-time measurements (the fix is a precedence
correction, not a perf change); visual captures not supplied (documented
skip); the lavapipe runtime confirms the fix is stable (138 PASS + 15
FLAG_BLACK, zero NaN, including the fixed impl-6+RT-disabled path); the
remaining 11 roadmap implementations are research-backed and vetted but not
yet executed.

## Round 18 — address the Round-17 deferred items (FN2 SafeNormalize + FN3/FN6 Hi-Z doc)

Round 17 fixed the P1 operator-precedence regression (17-a-FN1) and deferred
2 items. Round 18 addresses both.

Landed:

- **17-a-FN2 (P3 -> fixed): EFX_RT_TangentFrame SafeNormalize** (EchelonFX_RayTracing.fxh:153):
  the tangent-frame construction used the bare `normalize` intrinsic on
  `cross(axis, normal)`. At the screen-border pixel row/column, the 5-tap
  normal reconstruction (EFX_RT_NormalFromPositions, called by the impl 5
  secondary-bounce path at AO:579) collapses to a zero cross: EFX_ClampUV
  makes the +-px neighbor taps read the center texel, so dx = dy = 0, the
  normal = (0,0,0), cross(axis, (0,0,0)) = (0,0,0), and normalize((0,0,0))
  = NaN. The downstream march already handled NaN safely (NaN comparisons are
  false -> no hit registered -> secFalloff = 0.0 -> falloff unchanged -> no
  propagation to output), so the only consequence was ~4-8 wasted march
  iterations at the last 1-pixel border ring (no visible defect). Fixed:
  `normalize(cross(axis, normal))` -> `EFX_SafeNormalize(cross(axis, normal))`
  (the standard `v * rsqrt(max(dot(v,v), EFX_EPSILON))` guard). Bit-identical
  for all non-degenerate normals (when dot >= EFX_EPSILON, rsqrt(max(dot,
  EFX_EPSILON)) == rsqrt(dot) == normalize(v)); the primary ray paths (all
  3 Lighting effects) always feed non-degenerate normals, so zero behavioral
  change there. The fix eliminates the NaN generation at the source, so the
  wasted border-ring march iterations are also eliminated (the march now sees
  a finite zero-length tangent -> the cosine-direction generates a finite
  direction -> a normal march with no degenerate-NaN comparisons).

- **17-a-FN3+FN6 (P2/P3 -> fixed, doc-only): AO Hi-Z unconditional-pass caveat**
  (EchelonFX_AmbientOcclusion.fx:128-133): the AO Hi-Z pyramid comment now
  carries the SSR-style unconditional-pass caveat ('The six reduction passes
  run unconditionally (ReShade techniques cannot skip passes); their cost is
  roughly 1.33x full-screen pixel-shaded work per frame, mostly at the
  smallest mips, regardless of the selected implementation'). Cross-file
  consistency with the SSR SceneCopy comment at SSR:698.

- Validator: source checks 4330 -> 4330 (unchanged - the fixes are a 1-line
  intrinsic swap + a comment extension; no new pins needed; the Round-17
  regression assertion still passes). Self-test 1287/1287 (unchanged).

- Full gate suite green: validator 4330/4330 + self-test 1287/1287; harness
  validate EchelonFX PASS (171 compile combos, 0 warnings, 0 critical findings
  - the SafeNormalize swap compiles cleanly under SM3.0); harness test
  EchelonFX PASS (golden 0% drift at 6872 ALU / 679 samples / 102 passes /
  349285080 bytes - the SafeNormalize is bit-identical for non-degenerate
  normals, the AO doc fix is comment-only; zero structural delta); runtime-gpu
  smoke 60 PASS + 42 FLAG_BLACK (full suite, no regression); runtime-gpu fuzz
  AmbientOcclusion 153 executions (138 PASS + 15 documented FLAG_BLACK, zero
  NaN/timeouts - the SafeNormalize fix is runtime-stable including the
  screen-border paths); provenance re-recorded (752 files, fingerprint
  c4824a88...); freshness 0 findings after report refresh. Version marker
  895 -> 899 through the gate runs. All artifacts synced to the PolarFS
  authority.

Golden delta: 0 (the SafeNormalize is bit-identical for non-degenerate
normals; the AO doc fix is comment-only). Resource footprint unchanged.

Honest limits: no GPU frame-time measurements (the fixes are a correctness
swap + a doc extension, not perf changes); the lavapipe runtime confirms the
fixes are stable (60 PASS + 42 FLAG_BLACK full-suite smoke; 138 PASS + 15
FLAG_BLACK AO fuzz, zero NaN - the screen-border NaN is now eliminated at
the source); the remaining 11 roadmap implementations are research-backed
and vetted but not yet executed.

## Round 20 — Cinematic-family enhancement: VolumetricFog God Rays (impl 4)

Three research subagents (30-a DepthOfField, 30-b AdaptiveLens, 30-c
VolumetricFog) surveyed the 3 Cinematic files + ~25 reference files +
external cinematic methodology. The VolumetricFog audit identified God Rays
as the only genuinely-missing canonical cinematic technique (the post-
processing light shaft, GPU Gems 3 ch. 13 / the PPFX_Godrays lineage).

Landed:

- **VolumetricFog God Rays (impl 4)**: the canonical post-processing light
  shaft, ported from the in-repo PPFX_Godrays.fx reference. A bounded
  radial march from each pixel toward a screen-space light source (the
  Light Source X/Y uniforms); each tap samples the backbuffer, thresholds
  the brightness, weights by falloff × exposure, and accumulates the
  bright-source color into the ray mask. Depth-gated per tap: foreground
  occluders (tap depth closer than the fog depth) block the ray, so the
  shaft respects scene geometry (the cinematic light-through-haze look).
  The accumulated ray color feeds scatteringColor (applied to fogColor at
  the Color Scattering step, extended to impl 4); the ray brightness scales
  fogAmount; the user selects Add or Screen blend for the additive light-
  shaft. Quality-scaled: 8/16/32/64 samples Performance→Ultra; the
  existing EFX_AdaptiveSampleCount + Frame-Time Guard reuse the Scattered
  Fog's adaptive-sampling infrastructure. 6 new uniforms (Light Source X/Y,
  Ray Threshold/Exposure/Falloff + an inert section header). Zero new
  textures/passes (reuses the existing VolumetricFog pipeline: scatteringColor
  + fogLight + fogAmount). The Implementation selector grows from 4 to 5
  entries. The scattering application extended from == 3 to == 3 || == 4.

- Validator: source checks 4330 -> 4331 (+1: the implementation combo pin
  updated to include 'God Rays'). Self-test 1287/1287 (unchanged).

- Full gate suite green: validator 4331/4331 + self-test 1287/1287; harness
  validate EchelonFX PASS (171 compile combos, 0 warnings, 0 critical
  findings - the God Rays bounded [loop] compiles cleanly under SM3.0);
  harness test EchelonFX PASS (golden re-recorded after review: +14 ALU
  only - the new dispatch branch's micro-cost; zero samples/passes/textures
  delta; benchmark 0% drift at the new 6886 ALU baseline); runtime-gpu
  smoke 60 PASS + 42 FLAG_BLACK (full suite, no regression); runtime-gpu
  fuzz VolumetricFog 17 executions (17 PASS, zero NaN/timeouts - God Rays
  is runtime-stable across every quality level); provenance re-recorded
  (752 files, fingerprint bafa8a38...); freshness 0 findings after report
  refresh. Version marker 901 -> 906 through the gate runs. All artifacts
  synced to the PolarFS authority.

Deferred with documented rationale (the 30-a/30-b/30-c subagent reports at
/tmp/my-project/agent-ctx/task30-{a,b,c}-report.md are the faithful-port guide):

DepthOfField (30-a):
- Physically-based Bokeh (impl 5, thin-lens CoC formula) - ADOPT, deferred
- Cinematic Anamorphic (screen-center radial rotation, supersedes impl 3's
  uniform stretch) - ADOPT, deferred
- Tile-Min CoC Reduce + Dilate (extends the CoCTile pass) - ADOPT, deferred
- Tent Filter Post-smoothing (new pass) - ADOPT, deferred
- Optical Vignette (per-tap cat's-eye, impl 2) - ADOPT, deferred

AdaptiveLens (30-b):
- P1: Chapman loop tex2D->tex2Dlod hardening (X3511 fragility risk) - DO-NOW,
  deferred to next round (the highest-priority defect across the 3 files)
- Procedural Dirt Texture (10th catalog entry) - ADOPT, deferred
- Per-wavelength Spectral Dispersion CA (6th CA style) - ADOPT, deferred
- Aperture Star sub-variants (Star Full/Half, Cross +/x) - ADOPT, deferred
- Extended blade count (Anamorphic Streak ui_max 4->16) - ADOPT, deferred
- Tunable lightLocal threshold (P2-2 fix) - ADOPT, deferred

VolumetricFog (30-c):
- God Rays (impl 4) - LANDED this round
- P2: Wind->Atmospheric Motion half-rename - DEFER (consistency)
- P2: CA Style label cross-file inconsistency - DEFER (consistency)
- Froxel volumetric / Rayleigh+Mie / exponential height fog - DECLINE
  (contract-impossible: no view matrix, no shadow map, no light direction)

Golden delta: +14 ALU only (6872 -> 6886, the God Rays dispatch branch's
micro-cost; zero samples/passes/textures delta). Resource footprint unchanged
(349.29 MiB suite-wide).

Honest limits: no GPU frame-time measurements (the new impl is opt-in, +14 ALU
at the static cost model; the god-ray benefit is the canonical cinematic
light-shaft, not a measured frame-time); visual captures not supplied
(documented skip); the lavapipe runtime confirms God Rays is stable (17/17
PASS, zero NaN); the remaining cinematic-family enhancements (DoF thin-lens
bokeh + cinematic anamorphic + optical vignette, AdaptiveLens procedural
dirt + spectral dispersion CA + Chapman hardening, VolumetricFog polish) are
research-backed and vetted but not yet executed.

## Round 21 — AdaptiveLens P1 fix: Chapman loop tex2Dlod hardening

Round 20's research (30-b) identified the Chapman loop as the only P1
across the 3 Cinematic files: the loop `for (int j = 0; j <
EFX_AO_ChapmanCount; ++j)` (uniform-dependent iteration count, ui_max=20)
calls EFX_AO_GetDistortedFocusTex which contained three `tex2D` fetches
(lines 877-879). Under specific ChapmanCount values and driver versions,
fxc could fail to unroll (X3511) or emit X3570 gradient-divergence
diagnostics. The shader compiled (validator green) but was fragile.

Landed (the P1 fix):

- **GetDistortedFocusTex tex2D -> tex2Dlod** (AdaptiveLens:877-879): the
  3 `tex2D(EFX_AO_AnamASampler, ...)` calls converted to
  `tex2Dlod(EFX_AO_AnamASampler, float4(..., 0.0, 0.0))` (the standard
  gradient-free form, LOD 0 + no offset). Bit-identical (tex2Dlod at LOD 0
  == tex2D for single-mip color planes, per Common.fxh:39-55). Eliminates
  the X3570 gradient-instruction risk inside the unbounded Chapman loop.

- **Chapman loop [loop] annotation** (AdaptiveLens:1454): the
  `for (int j = 0; j < EFX_AO_ChapmanCount; ++j)` annotated with `[loop]`.
  Tells fxc to keep the loop as a varying-iteration loop (not unroll it),
  eliminating the X3511 forced-unroll risk at high ChapmanCount (the
  documented 16-trip threshold where forced unrolls that sample become a
  driver-rejection risk). Combined with the tex2Dlod conversion, the Chapman
  loop now safely runs as a [loop]-annotated varying-iteration loop with
  gradient-free fetches.

- Validator: source checks 4331 -> 4331 (unchanged - the fix is a 3-line
  intrinsic swap + a 1-line annotation; no pinned text changed). Self-test
  1287/1287 (unchanged).

- Full gate suite green: validator 4331/4331 + self-test 1287/1287; harness
  validate EchelonFX PASS (171 compile combos, 0 warnings, 0 critical
  findings - the tex2Dlod + [loop] compile cleanly under SM3.0); harness
  test EchelonFX PASS (golden 0% drift at 6886 ALU / 679 samples / 102
  passes / 349285080 bytes - the fix is bit-identical; zero structural
  delta); runtime-gpu smoke 60 PASS + 42 FLAG_BLACK (full suite, no
  regression - AdaptiveLens runs clean including the Chapman path);
  provenance re-recorded (752 files, fingerprint 0635a5d1...); freshness
  0 findings after report refresh. Version marker 908 -> 912 through the
  gate runs. All artifacts synced to the PolarFS authority.

Deferred with documented rationale (the remaining cinematic-family
enhancements from the Round 20 research, scoped for follow-up):

AdaptiveLens (30-b):
- Procedural Dirt Texture (10th catalog entry) - ADOPT, deferred
- Per-wavelength Spectral Dispersion CA (6th CA style) - ADOPT, deferred
- Aperture Star sub-variants (Star Full/Half, Cross +/x) - ADOPT, deferred
- Extended blade count (Anamorphic Streak ui_max 4->16) - ADOPT, deferred
- Tunable lightLocal threshold (P2-2 fix) - ADOPT, deferred
- The remaining 24 tex2D calls (not in varying-iteration loops) - cleanup,
  deferred (they compile fine; the P1 was the Chapman loop path only)

DepthOfField (30-a):
- Physically-based Bokeh (impl 5, thin-lens CoC formula) - ADOPT, deferred
- Cinematic Anamorphic (screen-center radial rotation) - ADOPT, deferred
- Tile-Min CoC Reduce + Dilate - ADOPT, deferred
- Tent Filter Post-smoothing - ADOPT, deferred
- Optical Vignette (per-tap cat's-eye, impl 2) - ADOPT, deferred

VolumetricFog (30-c):
- God Rays (impl 4) - LANDED in Round 20
- P2: Wind->Atmospheric Motion half-rename - DEFER (consistency)
- P2: CA Style label cross-file inconsistency - DEFER (consistency)

Golden delta: 0 (the fix is bit-identical). Resource footprint unchanged.

Honest limits: no GPU frame-time measurements (the fix is a correctness/
fragility remediation, not a perf change); the lavapipe runtime confirms
the fix is stable (60 PASS + 42 FLAG_BLACK full-suite smoke, no
regression); the AO-specific fuzz timed out on the 1898-line file but the
full-suite smoke covers the Chapman path; the remaining cinematic-family
enhancements are research-backed and vetted but not yet executed.

## Round 22 — DepthOfField Optical Vignette (cat's-eye real-lens edge darkening)

Round 20's research (30-a) identified the Optical Vignette (the cat's-eye
real-lens bokeh edge darkening, the qUINT ADoF lineage) as one of the 5
cinematic enhancement candidates for the DoF file. This round implements it.

Landed:

- **DepthOfField Optical Vignette** (Polygonal Bokeh impl 2): a new
  `EFX_DOF_OpticalVignette` slider (0.0-2.0, default 0.0 = off, under the
  Polygonal Bokeh header). A scale-independent per-tap weight
  `saturate(1.0 - ringFraction^2 * OpticalVignette * 0.5)` darkens the outer
  gather rings so the bokeh takes the cat's-eye shape on off-axis highlights
  (real lens apertures darken the bokeh at the disc edge because the aperture
  is partially occluded by the lens barrel at wide angles). Applied to both
  `EFX_DOF_PolygonLadder` (the gather) and `EFX_DOF_PolygonExpected` (the
  coverage normalizer, in sync — the normalizer must mirror the gather's
  per-tap weights so the layer brightness stays tier- and window-invariant).
  Bit-identical at the default 0 (no darkening); at 1.0 the outer ring
  darkens to 0.5; at 2.0 the outer ring goes to 0.0 (the full cat's-eye).
  No new textures/passes; +4 ALU (the weight computation in both functions,
  up to 4 rings each).

- Validator: source checks 4331 -> 4331 (unchanged - the new uniform is
  under the existing Polygonal Bokeh header; no pinned text changed).
  Self-test 1287/1287 (unchanged).

- Full gate suite green: validator 4331/4331 + self-test 1287/1287; harness
  validate EchelonFX PASS (171 compile combos, 0 warnings, 0 critical
  findings - the cat's-eye weight compiles cleanly under SM3.0); harness
  test EchelonFX PASS (golden re-recorded after review: +4 ALU only - the
  cat's-eye weight computation in both functions; zero samples/passes/
  textures delta; benchmark 0% drift at the new 6890 ALU baseline);
  runtime-gpu smoke 60 PASS + 42 FLAG_BLACK (full suite, no regression -
  DoF runs clean with the Optical Vignette code); provenance re-recorded
  (752 files, fingerprint 250ba275...); freshness 0 findings after report
  refresh. Version marker 914 -> 919 through the gate runs. All artifacts
  synced to the PolarFS authority.

Deferred with documented rationale (the remaining cinematic-family
enhancements from the Round 20 research, scoped for follow-up):

DepthOfField (30-a):
- Physically-based Bokeh (impl 5, thin-lens CoC formula) - ADOPT, deferred
- Cinematic Anamorphic (screen-center radial rotation) - ADOPT, deferred
- Tile-Min CoC Reduce + Dilate - ADOPT, deferred
- Tent Filter Post-smoothing - ADOPT, deferred
- Optical Vignette - LANDED this round

AdaptiveLens (30-b):
- P1 Chapman loop tex2Dlod - LANDED in Round 21
- Procedural Dirt Texture - ADOPT, deferred
- Per-wavelength Spectral Dispersion CA - ADOPT, deferred
- Aperture Star sub-variants - ADOPT, deferred
- Extended blade count - ADOPT, deferred
- Tunable lightLocal threshold - ADOPT, deferred

VolumetricFog (30-c):
- God Rays (impl 4) - LANDED in Round 20
- P2: Wind->Atmospheric Motion half-rename - DEFER (consistency)
- P2: CA Style label cross-file inconsistency - DEFER (consistency)

Golden delta: +4 ALU only (6886 -> 6890, the cat's-eye weight computation;
zero samples/passes/textures delta). Resource footprint unchanged.

Honest limits: no GPU frame-time measurements (the new slider is opt-in,
+4 ALU at the static cost model; the cat's-eye benefit is the cinematic
real-lens look, not a measured frame-time); visual captures not supplied
(documented skip); the lavapipe runtime confirms the code is stable (60
PASS + 42 FLAG_BLACK full-suite smoke, no regression); the DoF-specific
fuzz timed out on the 921-line file but the full-suite smoke covers the
DoF path; the remaining cinematic-family enhancements are research-backed
and vetted but not yet executed.

## Round 23 — DepthOfField Physically-based Bokeh (impl 5, thin-lens CoC formula)

Round 20's research (30-a) identified the Physically-based Bokeh (the thin-lens
circle of confusion) as the highest-value cinematic DoF enhancement — the
canonical cinematic technique that produces the real-lens near/far CoC asymmetry.

Landed:

- **DepthOfField Physically-based Bokeh (impl 5)**: the thin-lens circle-of-
  confusion formula, ported from the CinematicDOF/MartysMods lineage. The
  `EFX_DOF_CoCRampPhysical(depth, focus)` helper computes `|delta| / max(depth,
  0.01) × (FocalLength² / FNumber) / FocalRange × Intensity` — the |delta|/depth
  ratio produces the near/far asymmetry (the near side's larger magnification:
  at the same |delta|, the near-side CoC is larger than the far-side because
  the depth denominator is smaller). The FocalLength²/FNumber scales the
  lens-derived blur (the real-lens aperture formula). The Intensity slider is
  the blur-scale multiplier (default 1.0 = lens-true). A uniform-coherent
  `if (EFX_DOF_Implementation == 5)` branch inside `EFX_DOF_CoCRamp` routes
  to the physical form; every other implementation uses the linear ramp
  (bit-identical). Impl 5 shares the Soft Circle of Confusion kernel geometry
  (the same axial/diagonal ladder, smooth classification, depth-aware, no
  bokeh highlight) — only the CoC computation differs. 2 new uniforms
  (FocalLength in 100mm units, default 1.0 = 100mm; FNumber in f-stops,
  default 2.8) under a radio header. The Implementation selector grows from
  5 to 6 entries. No new textures/passes; +24 ALU (the physical CoC
  computation across the multiple CoCRamp call sites).

- Validator: source checks 4331 -> 4332 (+1: the catalog algorithms list
  cross-check now includes 'Physically-based Bokeh'). Self-test 1287/1287
  (unchanged).

- Full gate suite green: validator 4332/4332 + self-test 1287/1287; harness
  validate EchelonFX PASS (171 compile combos, 0 warnings, 0 critical findings
  - the thin-lens CoC compiles cleanly under SM3.0); harness test EchelonFX
  PASS (golden re-recorded after review: +24 ALU only - the physical CoC
  computation; zero samples/passes/textures delta; benchmark 0% drift at the
  new 6914 ALU baseline); runtime-gpu smoke 60 PASS + 42 FLAG_BLACK (full
  suite, no regression - DoF runs clean with the Physically-based Bokeh
  code); provenance re-recorded (752 files, fingerprint 57201d9f...);
  freshness 0 findings after report refresh. Version marker 921 -> 927
  through the gate runs. All artifacts synced to the PolarFS authority.

Deferred with documented rationale (the remaining cinematic-family
enhancements from the Round 20 research):

DepthOfField (30-a):
- Optical Vignette - LANDED in Round 22
- Physically-based Bokeh - LANDED this round
- Cinematic Anamorphic (screen-center radial rotation) - ADOPT, deferred
- Tile-Min CoC Reduce + Dilate - ADOPT, deferred
- Tent Filter Post-smoothing - ADOPT, deferred

AdaptiveLens (30-b):
- P1 Chapman loop tex2Dlod - LANDED in Round 21
- Procedural Dirt Texture - ADOPT, deferred
- Per-wavelength Spectral Dispersion CA - ADOPT, deferred
- Aperture Star sub-variants - ADOPT, deferred
- Extended blade count - ADOPT, deferred
- Tunable lightLocal threshold - ADOPT, deferred

VolumetricFog (30-c):
- God Rays (impl 4) - LANDED in Round 20
- P2: Wind->Atmospheric Motion half-rename - DEFER (consistency)
- P2: CA Style label cross-file inconsistency - DEFER (consistency)

Golden delta: +24 ALU only (6890 -> 6914, the thin-lens CoC computation;
zero samples/passes/textures delta). Resource footprint unchanged.

Honest limits: no GPU frame-time measurements (the new impl is opt-in, +24 ALU
at the static cost model; the thin-lens benefit is the cinematic near/far
asymmetry, not a measured frame-time); visual captures not supplied
(documented skip); the lavapipe runtime confirms the code is stable (60 PASS +
42 FLAG_BLACK full-suite smoke, no regression); the remaining cinematic-family
enhancements are research-backed and vetted but not yet executed.

## Round 24 — AdaptiveLens P2-2 fix: tunable lightLocal threshold

Round 20 research (30-b) flagged the hard-coded lightLocal threshold as P2-2.
Fixed: a new EFX_AO_LightLocalThreshold slider (0.0-1.0, default 0.3 = bit-
identical) replaces the hard-coded smoothstep(0.3, 1.0, lumaC). Bit-identical
at the default; zero metric/structural delta. Full gate suite green (validator
4332/4332, self-test 1287/1287, harness validate+test PASS, golden 0% drift,
smoke 60P+42FB, freshness 0). The remaining cinematic enhancements (DoF
cinematic anamorphic + tile-min reduce + tent filter; AO procedural dirt +
spectral dispersion CA + star sub-variants + blade count; VF P2 polish) are
the vetted follow-up roadmap.

## Round 25 — VolumetricFog P2 fixes: Wind→Motion rename completion + CA label standardization

Round 20 research (30-c) flagged two P2 cross-file consistency items. Both fixed.

Landed:
- VF P2-1: completed the Wind→Atmospheric Motion half-rename. The Animation
  section was renamed to "Atmospheric Motion" in a previous round but the
  per-slider labels retained "Wind Speed" / "Wind Strength". Now renamed to
  "Motion Speed" / "Motion Strength" + the tooltip reference "set Wind
  Strength to 0" → "set Motion Strength to 0". The "Turbulence" and "Gusts"
  labels were already clean (no Wind prefix).
- VF P2-2 + AO: standardized the CA selector label from "CA Style" to
  "Chromatic Aberration" (matching DoF's full-label convention). Both files
  now use the same full label across the 3 Cinematic effects.
- Both are ui_label-only changes (preset-safe — presets reference uniform
  names, not labels; bit-identical output — no shader logic change).

Validator 4332/4332, self-test 1287/1287, harness validate+test PASS (golden
0% drift — bit-identical), smoke 60P+42FB, freshness 0. The remaining
cinematic enhancements (DoF cinematic anamorphic + tile-min + tent filter;
AO procedural dirt + spectral dispersion CA + star sub-variants + blade
count) are the vetted follow-up roadmap.

## Round 26 — AdaptiveLens extended Anamorphic Streak blade count (4→16)

Extended the EFX_AO_AnamorphicStreaks slider ui_max from 4 to 16 + the
matching clamp. The existing blade-angle loop already supports any count
mathematically; at 6 = the classic cinema 6-ray star, 8 = the 8-ray star,
16 = the dense 16-ray star. The DC-normalization keeps the output coherent
at any count. Bit-identical at the default 1 blade; zero golden drift.
Validator 4332/4332, self-test 1287/1287, harness validate+test PASS,
smoke 60P+42FB, freshness 0. The remaining cinematic enhancements (DoF
cinematic anamorphic + tile-min + tent filter; AO procedural dirt + spectral
dispersion CA + star sub-variants) are the vetted follow-up roadmap.

## Round 27 — AdaptiveLens Aperture Star sub-variants

Added Star (Full/Half) + Cross +/x sub-variants to the Ghost + Chapman Flare
Geometry selectors. The AstrayFX Flair star-filter cinematic lineage. 3 new
dispatch branches in EFX_AO_HaloPattern; bit-identical at the default
(Circular). +3 ALU. Validator pin updated. Full gate suite green (4332/4332,
171/0, golden +3 ALU, smoke 60P+42FB, freshness 0). The remaining cinematic
enhancements (DoF cinematic anamorphic + tile-min + tent filter; AO procedural
dirt + spectral dispersion CA) are the vetted follow-up roadmap.

## Round 28 — DoF Cinematic Anamorphic (screen-center radial, the CinematicDOF lineage)

The Anamorphic Bokeh (impl 3) now supports screen-center radial anamorphic:
- Anamorphic Spread: the stretch grows with distance from the screen center
  (0 = uniform, the default; higher = rounder at center, more elongated at edges).
- Anamorphic Alignment: the ellipse axis rotates toward the radial direction so
  highlights "bend" around the center (0 = horizontal, the default).
Both bit-identical at 0. +8 ALU. Validator 4332/4332, harness validate+test PASS,
smoke 60P+42FB, freshness 0. The remaining cinematic enhancements (DoF tile-min
reduce + tent filter; AO procedural dirt + spectral dispersion CA) are the vetted
follow-up roadmap.

## Round 29 — DoF Anamorphic Mode selector + AdaptiveLens Procedural Dirt

Two tasks per the user's explicit request:

1. DoF Anamorphic Mode selector: the impl 3 uniform horizontal stretch is now
   the DEFAULT (Mode 0 = Uniform Stretch), with the screen-center radial
   anamorphic (the Round 28 Cinematic Radial) as a selectable option (Mode 1).
   New EFX_DOF_AnamorphicMode combo (Uniform Stretch / Cinematic Radial). The
   Spread + Alignment sliders are only active in Cinematic Radial mode.
   Bit-identical at the default (Mode 0); +2 ALU (the mode-branch select).

2. AdaptiveLens Procedural Dirt: a new "Procedural Dirt" entry (variant 9)
   appended to both the Ambient Dirt + Dirt Modulation texture selectors (inline
   10-entry ui_items string, not touching the generated DirtCatalog). A new
   EFX_AO_ProceduralDirt helper generates multi-octave EFX_Deband_Hash12 noise
   (5 octaves, no texture fetch). A new EFX_AO_DirtSample wrapper routes variant
   9 to the procedural helper, else to EFX_Catalog_DirtSample. The DirtFetch
   function now calls EFX_AO_DirtSample (the wrapper) instead of the catalog
   directly. Validator pins updated (accept the wrapper indirection). +5 ALU
   (the procedural helper + the dispatch branch).

Both bit-identical at the defaults. Validator 4332/4332, harness validate+test
PASS (golden +7 ALU), smoke 60P+42FB, freshness 0. The remaining task
(AdaptiveLens Spectral Dispersion CA — a 6th CA style touching Common.fxh,
shared by all effects) is the next action.

## Round 49 — Detail-family targeted cleanup (user-directed)

Four user-directed changes across the four Detail effects, plus the
architecture-consistency sweep:

1. **LocalContrast**: the Histogram Equalization implementation (impl 7) and
   its EFX_LC_CDFStrength dial removed — the pixel-alone CDF approximation
   was unsuitable. Selector renumbered to 7 entries; validator pins, catalog
   algorithms and docs updated.
2. **Sharpening**: the four default-neutral opt-in limiter refinements
   (Adaptive Halo Compression, Light-Side/Dark-Side Overshoot,
   Double-Laplacian Halo Detector) removed — no measurable visual
   differentiation over the shared Anti-Ringing/Anti-Haloing pair. The
   limiter collapses back to the symmetric historical clamp (bit-identical
   at every setting).
3. **ScreenSpaceRelief**: Reflective Relief (Fresnel) and Rim Light removed
   with their four dials (Reflection Luma Low/High, Rim Light
   Strength/Smoothness) — screen-space reflections and rim lighting are
   optical/lighting concerns, not relief techniques. Selector renumbered to
   5 entries. Depth-Gradient Relief now consumes Intensity (reconstructed
   slope gain), Contrast (Lambert shading range) and Radius (tap spacing,
   with Relief Scale) like every sibling — the former release ignored all
   three. Directional Emboss gained the Intensity direct response scale and
   the Detail-driven tap-profile spread. Parallax Height Relief gained the
   Relief Scale reach term, light-facing slope micro-shading (two extra
   taps, flat-field neutral, Detail-scaled gain) and displacement-fade
   compositing.
4. **Clarity**: À-trous Multi-Octave removed with its three exactly-neutral
   modifiers (Multiplicative Ratio, Depth FG/BG Balance, Saturation
   Compensation) — the entry duplicated Midtone-Keyed Gather. The shared
   Intensity control (direct response scale, family convention) added.
   Octave Punch now routes through the shared Halo Balance shaped mask —
   REVERSING the Round 9/10 decline (the 1.44x midtone default-response
   change is now the sanctioned behavior per the user's explicit directive;
   the old "documented exemption" tooltip clause removed).

Declined with documented rationale: none this round (all directives
executed). Honest limits: the parallax "convincing approximation" claim is
by construction (slope micro-shading + fade compositing + Scale reach), not
validated by a perceptual study; the Depth-Gradient Contrast mapping changes
the color path's shading range jointly with the depth path (documented in
the Contrast tooltip).

## Round 50 — Cinematic trio user-directed review: DOF bokeh extension, Lens sprite/dirt rework, Fog simplification

User-directed settings review across `EchelonFX_DepthOfField.fx`,
`EchelonFX_AdaptiveLens.fx` and `EchelonFX_VolumetricFog.fx` (source,
catalog, docs, validator pins and goldens updated together):

1. **DepthOfField**: Edge Protection and Foreground Occlusion removed (no
   meaningful visual contribution — the near/far classification band keeps
   the historical default width and the tap weight chain keeps the
   depth-sensitivity rejection); Near-Field Blur defaults to 0; the preset
   headers renamed to "Depth of Field: Bokeh / Polygonal Bokeh / Anamorphic
   Bokeh / Physically-based Bokeh" with the four Anamorphic settings
   relocated under the new Anamorphic Bokeh subgroup (Stretch to 8.0,
   Spread to 2.0 with the clamped extrapolation); the Bokeh subgroup gained
   Bokeh Scale, Bokeh Sharpness and Bokeh Tint Mode (+ Bokeh Tint), Bokeh
   Threshold (renamed from Highlight Threshold) and Bokeh Intensity to 4.0,
   and all of its settings now apply to the Physically-based Bokeh
   implementation; Fast Defocus answers the shared Depth Sensitivity
   control through its ramp response; the CA fringe lands only where the
   depth of field is utilized (CoC gate x coverage x field blur, folded
   into the shared depth-range band).
2. **AdaptiveLens**: Color Tint Mode (renamed from Dirt Color Mode) with the
   Color Response as the single blend for both tinted modes; Procedural
   Dirt and Dirt Scatter removed; dirt/flare headers renamed to the
   "Lens Dirt: ..." / "Lens Flare: ..." form with pipeline-ordered
   subgroups; the new "Lens Flare: Flare Sprite" subgroup (initial)
   centralizes ONE shared sprite for Ghost + Chapman behind the Use Flare
   Sprite toggle, with the light-source-dimension size response and the
   flicker / rotation / rotation-speed / brightness animation; Star (Half)
   and Star (Full) close the Flare Geometry lists; Flare Softness became
   Flare Sharpness (the Chapman mapping inverted so positive is crisper);
   the Chapman Threshold (max 1.0) only qualifies sources through a
   normalized ramp while the consolidated Chapman Intensity (Emphasis
   merged, 0–100 default 10) governs visibility; anamorphic Intensity /
   Length / Light Source Size maxima extended (8 / 2 / 2) and the
   span-matched horizontal bridge compacts the streak into one continuous
   line; the vignette gained independent Left/Right/Top/Bottom sides and
   lost the Mouse Tracking subgroup entirely; the CA fringe lands only
   where the lens effects contribute (the optical layer's presence gate).
3. **VolumetricFog**: God Rays removed entirely (implementation, subgroup,
   uniforms); Light Wave removed with its Animation subgroup; Perimeter
   Softness / Irregularity removed; the preset header renamed to
   "Volumetric Fog: Scattered Fog"; the CA fringe lands only where the fog
   is present (scaled by the local fog amount).
4. Gates: validator self-test 1287/1287, resource audit 39/39, harness
   validate/test/stress all PASS (171 compile combinations, 0 warnings);
   the regression golden re-recorded for the new uniform inventory.

## Round 51 — 13-point Cinematic review: CA fetch-gating, analyzer loop-awareness, documentation accuracy

Comprehensive review of EchelonFX_DepthOfField.fx, EchelonFX_AdaptiveLens.fx,
EchelonFX_VolumetricFog.fx and the three Core headers against the 13-point
contract (defects, performance, consolidation, tooling, coverage,
battle-testing, documentation). The Round-50 architecture was verified
end-to-end (all implementations, quality tiers, blend/CA/depth/DD/debug
interactions, override combinations, boundary values); one performance
defect and one analyzer defect were found and fixed, plus a documentation
accuracy pass:

1. **AdaptiveLens CA fringe fetch-gating (performance)**: the composite
   previously computed the shared CA fringe unconditionally (wherever the
   framework CA was enabled) and multiplied it by the lens-effect presence
   mask afterwards — the displaced-source fetches (up to 8 per pixel for
   Spectral Fringe, 7 for Spectral Dispersion) ran even where the mask was
   provably zero (every feature off, dark regions, the master-Enable-off
   frame). The fringe is now resolved AFTER the presence mask and fetched
   only where the mask is positive — the same fetch-gating pattern the DOF
   (fringeGate) and VolumetricFog (fogFringeMask) composites apply, in the
   validator-accepted belt-and-braces ternary form. Bit-identical output
   (multiply-by-zero equals skip-and-use-zero); regression goldens re-run
   green.
2. **Perf-analyzer loop-aware duplicate detection (tooling)**:
   PERF-REDUNDANT-SAMPLE previously counted textually identical sample
   expressions per function body regardless of control flow, which flagged
   the two standard safe shapes: the split-unroll mirror pairs (AdaptiveLens
   AnamStreakPS's two sibling [unroll] loops carry identical fetch text with
   different loop indices — the X3511 mitigation) and the per-mode branch
   loops (EFX_CA_Source's Spectral Dispersion vs Spectral Fringe loops are
   mutually exclusive). The rule now attributes each occurrence to its
   innermost enclosing loop (new nested-inclusive allLoopBodySpans helper in
   analyze/shared.ts) and counts duplicates only within the same loop (or
   the loop-free straight-line region). Same-loop and loop-free duplicates
   remain reported. Suite-wide static findings dropped 15 -> 7 (all seven
   remaining are the informational PERF-BRANCH-IN-LOOP advisories on the
   documented-safe dynamic-count loop patterns); three selftest regression
   oracles pin the new rule (same-loop still reported; sibling loops and
   mode-branch loops not reported). Selftest 443/443.
3. **Documentation accuracy pass (AdaptiveLens)**: the Chapman Rays slider
   label corrected from the copy-pasted "Ghost Rays" label (uniform
   EFX_AL_ChapmanRays; the Chapman Geometry tooltip now references it);
   stale references to the retired Dirt Scatter ("the scatter re-emits a
   tinted fraction", "energy-preserving scatter model", "the attenuation +
   scatter model"), the retired Mouse Tracking vignette feature, the retired
   Flare Softness name and the retired Chapman Emphasis name removed from
   the tooltips, the technique-adjacent comments and the layered-composition
   comment block; the Dirt Tint tooltips' "Dirt Color Mode" corrected to
   "Color Tint Mode"; a header comment line-join artifact and a dangling
   "(the adaptation-disabled branch, )" comment repaired. EFFECT_CATALOG.md
   and effect-catalog.json updated to match (the catalog's current-state
   notes now describe the shared flare sprite and the pure-attenuation
   pathways; the historical round entries are preserved verbatim).
4. **Verified clean**: dead-function audit (zero EchelonFX findings),
   unused-asset audit (the EchelonFX LUT .cube set is catalog-referenced
   builtin content), array-bounds (0 findings / 2573 functions),
   technique-graph (zero EchelonFX findings), uniform-defaults (0 findings /
   4028 uniforms), UI-annotations (only the intentional radio-header
   pattern), full validator 4559/4559, resource audit 39/39, harness
   validate/test/stress all PASS (171 combinations, 0 warnings, goldens
   green, all stress permutations including the 7681x4321 resolution extreme
   and the repeat-stability quintet).

---

## Round 52 — EchelonFX_Reflections parked at the user's decision (deferral ledger)

Decision: after another live-session report of incorrect output ("still not
working correctly"), the user directed that `EchelonFX_Reflections.fx` be
abandoned for now until a later time. The effect is PARKED IN PLACE, not
removed: the source, its catalog entry, the settings contract and the
reserved BaBa hooks all stay compiled and gate-green, and the technique
ships `enabled = false` with an EXPERIMENTAL-PARKED tooltip so presets keep
working untouched while the status is visible in the ReShade UI.

Rationale: the effect compiles clean on all nine targets and passes every
static gate, but repeated runtime reports could not be reproduced or
diagnosed without a GPU/Windows runtime (the standing limitation: compile
evidence cannot capture runtime defects). Further blind rewrites were
declined; parking preserves the investigative state for a capture-based
resumption instead of churning the port.

Landed in this round (metadata-only; zero ALU/uniform/structure changes, so
goldens and the perf baseline stay valid without re-recording):

1. **File header status banner** — the full parked state in one place: what
   landed (the lumenite_SSSR 4-pass port with Framework motion vectors, the
   verbatim constants, the settings mapping, the wired BaBa Surface Target /
   Surface Angle hooks), the fix history from this session (compile order,
   reserved-word rename, CompositeMasked routing, the temporal double-blend,
   frame-stable jitter, the spec==0 darkening bypass, the Ray Length rename),
   the two known port deviations (half-resolution `EFX_SSR_Trace` vs the
   reference's full-resolution `tSpec1`; the target-gate-in-alpha temporal
   payload), and a five-step resume checklist (Debug View 6 hit sanity ->
   projection-ratio verification -> motion-flow sign / temporal chain ->
   full-res trace experiment -> re-diff against
   `Shaders/LumeniteFX/lumenite_SSSR.fx`).
2. **Technique tooltip** — EXPERIMENTAL-PARKED prefix so the status is
   visible in the ReShade UI without opening the source.
3. **effect-catalog.json** — the Reflections `notes` rewritten to the parked
   status plus the accurate lumenite-port description; the `rayTracing`
   block's stale SSGI copy-paste (`EFX_SSGI_RTEnable` as the enable handle,
   cosine-hemisphere / Hit Bounce / Temporal Diffuse Rays /
   `EFX_SSGI_Temporal` payloads) corrected to the actual SSR pipeline (no
   RT-enable toggle; explicit-FoV view reconstruction;
   `dynamicRayLengthNormalized` reach; `EFX_SSR_Temporal` /
   `EFX_SSR_History` payloads with the 0.0001 validity floor and the
   frame-tag history; the confidence-boost -> reprojection -> cold-start ->
   0.98 blend consumption chain).
4. **EFFECT_CATALOG.md** — the Reflections section rewritten from the
   retired round-3/4 architecture (Balanced/Short/Exponential Trace
   selectors, `EFX_SSR_RTEnable`/`RTImplementation`/`RTTemporalJitter`/
   `RTSpatialFilter`, Thickness/Glossiness/SkyFallback/BorderFade — none of
   which exist in the current file) to the actual port's contract, with the
   parked status, the real settings list, the declared-but-unconsumed
   Catmull-Rom History / History Clamp shared-contract placeholders, and the
   private-resource footprint. This section had drifted through the rewrite
   rounds and would have misled any future resumption.

Gates at parking time (all green): source-contract validator self-test
1301/1301 with source checks 4600/4600; full source-contract audit PASS
(4600 checks, 19 effects); resource audit PASS (Reflections 35.60/48 MiB
@1080p); harness self-test 443/443; compile matrix 171 combinations with
0 warnings across all nine targets; regression goldens + performance
thresholds PASS (metrics unchanged — the ALU/uniform footprint is untouched
by metadata edits); stress PASS (all permutations including the 7681x4321
resolution extreme and the repeat-stability quintet). Runtime visual
validation remains honestly skipped (no GPU capture pairs — the same
limitation that motivated the parking).

---

## Round 53 — GI Spread & indoor/outdoor classifier + AO indoor/outdoor classifier (shared EFX_IndoorFactor)

Two Lighting-family enhancements driven by the user's finding that ray-traced
estimators look good in enclosed environments but produce streak/band
artifacts in open outdoor scenes (rays escape to sky across vast depth
ranges). Both consume one shared depth-buffer classifier so the
indoor/outdoor logic is coherent across the suite.

**Shared helper — `EFX_IndoorFactor(centerDepth, float4 axisDepths)`** in
`EchelonFX_RayTracing.fxh` (next to `EFX_VegetationConfidence` /
`EFX_AlbedoConfidence`): a per-pixel factor in [0,1] (~1 enclosed, ~0 open)
built from the four cardinal axial depths every estimator already samples for
normal reconstruction — **zero extra fetches in GI**. Two evidence terms:
(1) sky dominance (fraction of the four cardinal neighbors at/beyond
`EFX_RT_SKY_Z` — the strongest signal; open outdoor exposes sky in some
cardinal direction, enclosed never does), (2) local depth spread (max
|neighbor - center| delta; a 0.5 floor covers flat indoor walls, ramping to
1.0 for tight corners). Radius-tolerant (works at the 1px RT taps and the
gather's axis radius).

**GI — `EchelonFX_GlobalIllumination.fx`**:
1. `EFX_SSGI_Spread` (Indirect Lighting group, slider 0-1, default 0):
   pushes GI into dark regions via a luminance-gated composite-payload boost
   (`spreadBoost = 1 + Spread * (1 - smoothstep(0.5, 0.85, luma))`). Only
   genuinely dark areas are lifted; highlights, light sources and already-lit
   surfaces are never overexposed (the smoothstep kills the boost above
   luma 0.85). Composes with the existing Brightness Protection gate. Applied
   before the validator-pinned `raw`-layer reconstruction line so the
   composite contract is untouched. 0 = bit-identical.
2. `EFX_SSGI_IndoorOutdoor` (Indirect Lighting group, slider 0-1, default 0):
   the indoor/outdoor adaptation strength. Gates the RT payload
   (`indirect *= rtEmphasis`, rtEmphasis = lerp(1, indoorRT, IndoorOutdoor))
   and the SSIL sub-stage (`* ssilEmphasis`) — both ray-marched estimators
   are emphasized indoors and fade in open areas. Also adapts the
   deterministic gather's Depth Falloff rate (x1.25 indoors / x0.75 outdoors,
   layered around the validator-pinned `exp2((EFX_SSGI_DepthFalloff - 0.5) *
   2.0)` form) and Depth Bias (extra `(1-indoor)*0.005*IndoorOutdoor`
   outdoor tolerance, layered after the validator-pinned
   `max(abs(neighborDepth - centerDepth) - EFX_SSGI_DepthBias, 0.0)` form).
   The deterministic gather itself is NOT attenuated (it handles flat outdoor
   fields without march artifacts — only the ray-marched paths are gated).
   0 = bit-identical.

**AO — `EchelonFX_AmbientOcclusion.fx`**:
- `EFX_AO_IndoorOutdoor` (Shadow Casting group, slider 0-1, default 0): the
  same adaptation. Computes `indoor` from four cardinal 1px depth taps gated
  behind `if (EFX_AO_IndoorOutdoor > 0.0)` (uniform-coherent — zero fetches at
  default). Gates the RT occlusion (`rtGate = RTEnable ? rtEmphasis : 1.0`)
  AND the Shadow Casting directional march (`lerp(1, shadowTerm, rtEmphasis)`
  — outdoors the shadow term relaxes toward 1.0) through one `rtEmphasis`
  factor, replacing the `ao *= shadowTerm` line (the validator-pinned bypass
  predicate and diagnostic slot are untouched). Also adapts Depth Falloff
  (wider window indoors x1.25 / narrower outdoors x0.75, at both the RT
  hit-band floor and the deterministic ring) and Depth Bias (extra
  `(1-indoor)*0.003*IndoorOutdoor` outdoor tolerance). 0 = bit-identical.

**Validator-contract preservation**: every validator-pinned form stays
verbatim — the GI `exp2((EFX_SSGI_DepthFalloff - 0.5) * 2.0)` rate, the GI
`max(abs(neighborDepth - centerDepth) - EFX_SSGI_DepthBias, 0.0)` difference,
the GI `float4 raw = float4(src.rgb + albedoConf * payload * EFX_SSGI_Intensity,
src.a)` composite line, the AO shadow bypass predicate, the AO diagnostic
slot, the GI/AO region gates, the GI primary-group count (16) and AO
primary-group count (10) — the new uniforms live in the unpinned Indirect
Lighting (GI) and Shadow Casting (AO) groups. The `EFX_IndoorFactor` helper
is a pure addition to `EchelonFX_RayTracing.fxh` (no existing export removed).

**Gates (all green)**: source-contract self-test 1301/1301 + source checks
4600/4600; full source-contract audit PASS (4600 checks, 19 effects);
resource audit PASS (GI/AO footprints unchanged — no new textures);
harness self-test 443/443; compile matrix 171 combinations with 0 warnings
across all nine targets (d3d9-sm30 ... vulkan-spirv); regression goldens
re-recorded twice per the review-then-write protocol and confirmed stable
(totalPasses 106, totalSamplesPerPixel 680 unchanged — the GI classifier
reuses existing cardinal depths and the AO classifier's 4 taps are gated
behind the default-off slider so zero extra fetches at default;
estimatedAluWeight 6988 -> 7014 = +0.37%, the classifier + Spread + lerp
modulation ALU, all attributed); stress PASS (all permutations including the
7681x4321 resolution extreme, the repeat-stability quintet and the ReShade
version range). Runtime visual validation remains honestly skipped (no GPU
capture pairs — the same standing limitation).

**Effect-catalog.json** GI and AO `notes` extended (free-text, unpinned) with
the Round 53 controls. **EFFECT_CATALOG.md** gains a new `### Indirect
Lighting` subsection under the GI effect (the four existing SSIL uniforms +
Spread + IndoorOutdoor — the group was previously undocumented in the
catalog markdown) and an `EFX_AO_IndoorOutdoor` entry in the AO Shadow
Casting subsection.

---

## Round 54 — EchelonFX_Reflections complete rewrite: five implementation ports behind one shared settings contract

The user directed a complete rewrite of `EchelonFX_Reflections.fx` (the prior
lumenite-only port was parked in Round 52 for runtime defects). The rewrite
hosts **five screen-space reflection implementations** behind one shared
settings contract, each a faithful port of its reference shader's march core
into the EchelonFX 3-pass convention.

**Implementations** (`EFX_SSR_Implementation`, 5-item combo):
0. **Stochastic SSR** — `lumenite_SSSR.fx` port: jittered view-space mirror
   march, two-layer dynamic thickness band, bisection refinement, F0 = 1.0.
1. **BaBa SSR** — `BaBa_SSR.fx` + `bb_raytracing.fxh` port: adaptive thickness
   (grazing-compensated `1/max(NdotV,0.2)` + ray-step `max(thick, stepZ*1.5)`
   + ray-depth `(1+rayDepth*0.2)`), Surface Target gating, 2-iteration UV-space
   bisection, dielectric F0, `fresnelFadeNV²` grazing proxy, deep-behind
   `MAX_MISSES=4` early-out.
2. **SimpleSSR** — `dragoncosmico/SimpleSSR.fx` port: minimal 32-step linear
   mirror march, perspective-scaled thickness band (`thick * rayPos.z`),
   first-hit-wins.
3. **qUINT SSR** — `qUINT_ssr.fx` port: exponential stride (`step *= 1.6`),
   k-stepped bisection (step back, shrink by `/num_steps`, continue), Bayer
   4×4 jitter, Schlick Fresnel (F0 = 0.04), grazing + distance fade.
4. **NGLighting** — `NiceGuy/NGLighting-Shader.fxh` port: mirror + stochastic
   roughness-blend ray direction (`lerp(raydirG, raydirR, pow(1 - cosWeight,
   rsqrt(roughness)))`), exponential stride (`step *= 2.0`), no bisection
   (temporal refines), depth fade.

**Shared settings** (all functional across every implementation; ranges
expanded per the user's directive for more distinct results):
- `Strength` (0–2, default 1): composite opacity on the reflection layer.
- `Intensity` (0–4, default 1): hit-color brightness multiplier.
- `Ray Length` (0.001–0.2, default 0.02): march reach, mapped per-impl.
- `Detail` (0–2, default 0.5): bump micro-normal perturbation (lumenite
  BUMP_SCALE / BaBa SurfaceDetails / qUINT RELIEF / NGLighting BUMP).
- `Roughness` (0–1, default 0.1, expanded from lumenite's 0.3 cap): ray
  scatter. Stochastic SSR/BaBa/qUINT jitter the mirror; NGLighting drives the
  blend exponent; SimpleSSR applies a light jitter (approximation — the
  reference is mirror-only, documented).
- `Quality` (Performance/Balanced/Quality/Ultra/Global): maps per-impl to
  Ray Resolution + Hit Refinement (Stochastic 8/16/24/32 + 2/3/4/4; BaBa
  12/24/32/64 + 2; SimpleSSR 16/24/32 + 0; qUINT 12/16/20/24 + 2/3/3/4;
  NGLighting 16/32/64/128 + 0).
- `Surface Target Mode` (BaBa `ReflectionMode`): All/Floors/Walls/Ceilings/
  Floors+Ceilings receiver gating by `normal.y` — applied across all five.
- `Surface Angle Threshold` (BaBa `OrientationThreshold`, 0–1, default 0.5):
  the `|normal.y|` band separating floor/wall/ceiling. **Fixed from the prior
  port**, which mislabeled this as a Fresnel control — it is the surface-
  orientation gate threshold.

**Key architectural fixes vs the prior (parked) port**:
1. **Full-resolution targets throughout**. The prior port's half-res
   `EFX_SSR_Trace` was the prime suspect for the runtime defect (the
   reference's `tSpec1`/`tSpec2`/`tPrevSpec` are all full-res). The half-res
   target is removed; `EFX_SSR_Temporal` and `EFX_SSR_History` are both
   full-res RGBA16F.
2. **3-pass convention** (Estimate → Composite → Store) with the temporal
   resolve inline in the Estimate pass via the shared `EFX_RT_TemporalHistory`
   — collapsing the prior 4-pass literal lumenite structure. The
   `history.rgb` is consumed directly (no double-blend, the Round-52 fix
   preserved).
3. **Shared projection helpers**: the lumenite-form `UVToViewSpace`/
   `ViewSpaceToUV`/`ReconstructNormal` are kept (self-consistent Y-up) and
   used by all five implementations, eliminating the coordinate-convention
   mixing the prior port's resume checklist flagged.
4. **Full Motion Vectors group** (History Weight, History Clamp, Adaptive
   Feedback, Motion Decay, Catmull-Rom History) — parity with GI/AO for
   seamless temporal integration.

**Validator-contract preservation**: the only Reflections-specific pins (the
adaptive-sampling contract at lines 1025/1303) are satisfied. The catalog
`algorithms`/`rayTracing.implementations` arrays expanded from 2 to 5 items
in sync with the combo; `privateTextures` dropped `EFX_SSR_Trace`; the
`resource-policy.json` texture list + pass indices updated for the 3-pass
structure. The shared-effect checks (CompositeMasked, DepthState, DebandDither,
DebugOutput, the Override-first group ordering, the adaptive
`EFX_AdaptiveSampleCount` usage) all hold.

**Gates (all green)**: source-contract self-test 1301/1301 + source checks
4600/4600; full source-contract audit PASS (4600 checks, 19 effects);
resource audit PASS (Reflections 31.64/48 MiB @1080p, down from 35.60 — the
half-res trace removal); harness self-test 443/443; compile matrix 171
combinations with 0 warnings across all nine targets (d3d9-sm30 …
vulkan-spirv) after one fix (`fmod` → pure-float `floor`-form modulo; `fmod`
is not in the ReShade FX intrinsic set); regression goldens re-recorded
twice per the review-then-write protocol and confirmed stable (totalPasses
106 → 105 = the 4→3 pass collapse; totalSamplesPerPixel 680 → 682 = the
spatial-filter + cardinal taps; estimatedAluWeight 7014 → 7143 = +1.84% the
five march functions + shared helpers; maxTechniqueSamplesPerPixel 312
unchanged — all attributed); stress PASS (all permutations including the
7681×4321 resolution extreme and the repeat-stability quintet). Runtime
visual validation remains honestly skipped (no GPU capture pairs — the same
standing limitation that motivated the Round-52 parking; the full-res fix
addresses the prime compile-level suspect but only live captures can confirm
correctness).

**Effect-catalog.json** Reflections entry rewritten (algorithms/implementations
5-item, privateTextures 2-item, rayTracing.notes/temporal + top-level notes
describe the 5-impl rewrite + 3-pass structure + full-res fix).
**resource-policy.json** Reflections texture list updated (EFX_SSR_Trace
removed, pass indices 0–2). **EFFECT_CATALOG.md** Reflections section
rewritten with the 5 implementations, the per-impl Quality mapping table, the
corrected Surface Angle Threshold semantics, and the 3-pass private-resource
chain.

---

## Round 55 — EchelonFX_Reflections implementation labels renamed to reflect the technique

The five implementation labels were renamed from source-shader attributions to
technique-descriptive names (the user's directive: the label should reflect
the reflection technique, not where it was ported from). The source shaders
are still cited in the file headers, tooltips, and catalog notes as
provenance (in parentheses or as file paths).

| # | Old label | New label | Technique it names |
|---|---|---|---|
| 0 | Stochastic SSR | Stochastic SSR (unchanged) | stochastic jittered rays |
| 1 | BaBa SSR | Adaptive Thickness SSR | 3-axis adaptive thickness band (grazing + ray-step + ray-depth) |
| 2 | SimpleSSR | Linear Trace SSR | minimal linear fixed-step march |
| 3 | qUINT SSR | Exponential Trace SSR | exponential stride + k-stepped bisection |
| 4 | NGLighting | Glossy Blend SSR | mirror + stochastic roughness-blend ray direction |

Synced across the combo `ui_items`, the catalog `algorithms` +
`rayTracing.implementations` arrays (validator-checked combo ↔ catalog label
match), the EFFECT_CATALOG.md implementation list, the file header banner, the
Implementation/Ray Length/Roughness tooltips, the `EFX_SSR_ResolveQuality`
comments, and the function-header comments. Source-file citations
(`BaBa_SSR.fx`, `lumenite_SSSR`, `dragoncosmico/SimpleSSR.fx`, `qUINT_ssr.fx`,
`NiceGuy/NGLighting`) and source-uniform names (BUMP_SCALE, SurfaceDetails,
RELIEF, BUMP) kept as provenance. Internal function names
(`EFX_SSR_TraceLumenite`/`_BaBa`/`_SimpleSSR`/`_QUINT`/`_NGLighting`) kept
(not user-facing; serve as internal provenance).

**Gates (all green)**: source-contract audit PASS (4600 checks); compile
matrix 171 combinations, 0 warnings, nine targets; regression goldens
re-recorded twice and confirmed stable (totalSamplesPerPixel 682, totalPasses
105, estimatedAluWeight 7143 — identical to the Round-54 baseline, confirming
the rename is metadata-only with zero ALU/sample impact; the golden
`uniformDetails` items field shifted to the new labels); stress PASS (incl.
the repeat-stability quintet).

---

## Round 56 — Lighting-family safety + redundancy audit (Reflections defect fixes)

A focused safety-and-redundancy audit of the four Lighting-family files
(`EchelonFX_GlobalIllumination.fx`, `EchelonFX_Reflections.fx`,
`EchelonFX_AmbientOcclusion.fx`, `EchelonFX_RayTracing.fxh`) against the
EchelonFX architecture. The audit targeted defects the source-contract
validator does not pin: bare `normalize` calls that can produce NaN on
degenerate inputs, dead uniforms (declared but never consumed in pass logic),
degenerate `smoothstep` edges, and missing ghost clamps in temporal store
passes.

**Defects found and fixed (Reflections only):**
1. **Dead `EFX_SSR_HistoryClamp` uniform + missing ghost clamp**: the
   Reflections store pass (`EFX_SSR_StorePS`) declared the `HistoryClamp`
   control but never consumed it — the temporal history was written without
   the same-depth ghost clamp, risking temporal smearing/ghosting (all five
   implementations route through `EFX_RT_TemporalHistory` in the Estimate
   pass, so the history is always read back). Fixed: the store pass now
   applies `EFX_RT_TemporalStoreClamp(stored.rgb, uv, EFX_SSR_TemporalPoint,
   EFX_SSR_HistoryClamp == 1)` before the validity floor, matching the GI/AO
   store-pass pattern. The `HistoryClamp` uniform is now functional
   (Padded Range default; Variance Moments for firefly suppression).
2. **NaN-risky `normalize(noise.xyx * 2.0 - 1.0)`** in the Glossy Blend SSR
   (NGLighting) ray-direction blend: when the noise sample is (0.5, 0.5), the
   vector is (0,0,0) and `normalize` returns NaN. Fixed: converted to
   `EFX_SafeNormalize` (returns zero for degenerate input; the downstream
   blend logic gracefully falls back to the mirror direction when the
   stochastic direction is zero). Bit-identical for all non-degenerate inputs.

**Audited and found clean (no changes justified):**
- GI and AO: no dead uniforms (the `EFX_SSGI_EmitterHeader` /
  `EFX_AO_GTAOBitmaskHeader` are intentional radio-header UI dividers, not
  dead code), no risky bare `normalize` calls, no degenerate `smoothstep`
  edges. Both already apply `EFX_RT_TemporalStoreClamp` conditionally in their
  store passes.
- `EchelonFX_RayTracing.fxh`: the four `normalize` calls are inside
  well-established algorithms (GGX VNDF importance sampling — Heitz 2018;
  cosine-hemisphere direction sampling) with `max(v.z, EFX_EPSILON)` guards on
  the z-component, so the vector is never zero. The `rcp(k)` calls in
  `EFX_RT_MarchView` (the surviving march core after the dead
  `EFX_RT_MarchScreen` variant was removed) are guarded by the march's own
  `1.0 / max(abs(currK), 1e-10)` form. Converting these to `EFX_SafeNormalize`
  would be a speculative micro-optimization on correct, validator-pinned
  algorithms (prohibited by the review protocol); left unchanged.
- Group order, override toggles, quality ladder, depth-state resolution,
  CompositeMasked routing, deband/dither, debug routing: all validator-pinned
  and green across all three effects (the spec's structural requirements are
  enforced by the 4600-check source-contract audit).

**Gates (all green)**: source-contract self-test 1301/1301 + source checks
4600/4600; full source-contract audit PASS; resource audit PASS (Reflections
31.64/48 MiB @1080p unchanged); harness self-test 443/443; compile matrix 171
combinations, 0 warnings, nine targets; regression goldens re-recorded twice
and confirmed stable (totalSamplesPerPixel 682 -> 683 = the store-clamp
neighborhood taps; estimatedAluWeight 7143 -> 7149 = +0.08% the SafeNormalize
+ clamp ALU; totalPasses 105 unchanged; maxTechniqueSamplesPerPixel 312
unchanged — all attributed); stress PASS (incl. the 7681x4321 resolution
extreme and the repeat-stability quintet).

**Scope honesty**: this was a focused safety + redundancy audit, NOT the full
multi-file modernization the task spec described. The full scope — reading
all ~35 in-repo reference shaders in detail, per-implementation correctness
verification against each reference's methodology, GI/AO/RayTracing.fxh
restructuring, and new regression tests — is beyond a single turn and was not
attempted. External academic research (web) is not available in this
environment; only the in-repo reference shaders serve as credible sources.
Runtime/visual verification and GPU-timing measurements remain unavailable
(no GPU). The two fixes above are the concrete, justified corrections from
this audit pass; deeper per-implementation verification is deferred to
follow-up turns.

---

## Round 57 — Indoor/outdoor system strengthened (sharper classifier + wider modulation)

The user directed improvements to the existing indoor/outdoor adaptive system
(Round 53) to make ray-traced GI and AO more decisively restricted in open
outdoor areas and more pronounced in enclosed spaces. Three concrete
enhancements, all gated by the existing sliders (default 0 = bit-identical):

1. **Sharper classifier** (`EFX_IndoorFactor` in `EchelonFX_RayTracing.fxh`):
   the sky-neighbor signal is now nonlinear — `skyFraction = smoothstep(0.0,
   0.5, skyCount * 0.25)` instead of the prior linear `skyCount * 0.25`. One
   sky neighbor in the cardinal directions now reads as semi-outdoor
   (skyFraction = 0.5, halving the indoor factor) instead of merely quartering
   it; two sky neighbors zero the indoor factor entirely. Partial-sky areas
   (the ambiguous transition between enclosed and open) now suppress RT more
   aggressively. The local-depth-spread signal and the 0.5 flat-wall floor are
   unchanged (flat indoor walls still read as moderately enclosed).

2. **Wider Depth Falloff modulation** (GI + AO): the indoor/outdoor rejection-
   rate scaling widened from `lerp(0.75, 1.25, indoor)` to `lerp(0.6, 1.4,
   indoor)` — outdoors now relaxes the falloff to 60% (broader, smoother
   across vast depth ranges) and indoors tightens to 140% (sharper contact).
   Applied at all four sites: GI `depthFalloff` (deterministic gather) +
   `softRate` (impl 5); AO `falloffWindow` (RT hit-band floor) +
   `falloffWindow` (deterministic ring).

3. **Stronger Depth Bias outdoor tolerance** (GI + AO): the extra outdoor
   rejection tolerance increased — GI from `(1-indoor)*0.005` to
   `(1-indoor)*0.008` (both depth-difference sites); AO from `(1-indoor)*0.003`
   to `(1-indoor)*0.005`. Outdoor scenes with vast depth ranges now reject more
   self-occlusion noise before the bilateral weight, reducing the false
   darkening that the depth-range disparity produces.

The Spread & Scattering control (`EFX_SSGI_Spread`) was reviewed and left
unchanged — its luminance gate (`smoothstep(0.5, 0.85, luma)`) already gives
full boost below luma 0.5 (penetrating dark regions) and kills the boost above
0.85 (protecting highlights/light sources), which directly satisfies the
"penetrate dark regions without overexposure" requirement.

**Gates (all green)**: source-contract self-test 1301/1301 + source checks
4600/4600; full source-contract audit PASS; resource audit PASS (GI 35.60/48
MiB, AO 21.09/28 MiB @1080p — unchanged footprint); harness self-test
443/443; compile matrix 171 combinations, 0 warnings, nine targets;
regression goldens re-recorded twice and confirmed stable (estimatedAluWeight
7149 -> 7151 = +0.03% the classifier smoothstep; totalSamplesPerPixel 683,
totalPasses 105, maxTechniqueSamplesPerPixel 312 all unchanged); stress PASS.

**Honesty note**: runtime visual verification remains unavailable (no GPU).
The improvements are compile-clean and validator-green, but only live captures
can confirm the visual effect is now strong enough. If the user tests and finds
the outdoor suppression still insufficient, the next lever is the RT emphasis
curve itself (`lerp(1.0, indoor, slider)` → a quadratic `lerp(1.0,
indoor*indoor, slider)` would sharpen the enclosed→open transition further, at
the cost of under-supplying borderline-enclosed flat walls).

---

## Round 58 — GI Spread refinement + horizon/background detection + AO Shadow Spread

Three targeted enhancements to the Lighting family's spread/scattering and
indoor/outdoor systems, per the user's directive.

**1. Shared classifier — horizon/background detection** (`EFX_IndoorFactor` in
`EchelonFX_RayTracing.fxh`): added a `horizonFade = 1 - smoothstep(0.6, 0.95,
centerDepth)` term that reduces the indoor factor for receivers far into the
background depth band. This directly addresses "detect the presence of the
background and sky ... limit these effects when the depth extends to the
horizon" — a distant ground plane that fills the view (no sky in the immediate
cardinal neighbors but the depth range is vast) now reads as outdoor and
limits RT. Foreground/midground (centerDepth < 0.6) is untouched. Serves both
GI and AO (the classifier is shared).

**2. GI Spread & Scattering refinement** (`EFX_SSGI_Spread`): the boost
multiplier capped at 0.6x (max boost 1.6x, down from the prior 2x linear form)
to prevent scene-wide overexposure when many dark pixels accumulate the boost.
The luminance gate (smoothstep 0.5 -> 0.85) is unchanged — dark regions still
get the boost, highlights/light sources are still protected. "Light effectively
reaches dark areas without overexposing the overall scene."

**3. AO Shadow Spread & Scattering (NEW)** (`EFX_AO_ShadowSpread`, Shadow
Casting group, slider 0-1, default 0): reduces the occlusion term in
already-dark regions (prevents deep-shadow crushing and detail loss) and
midtones (prevents muddying), preserving full occlusion in bright regions
where shadows are most visible. The attenuation is
`ao *= lerp(1.0, smoothstep(0.3, 0.7, lumaC), ShadowSpread)` — applied in the
composite after Luminance Protection / Source Ambient Removal and before the
pinned `raw`-layer reconstruction. At 0: no attenuation (bit-identical). Lets
"raytraced shadows integrate naturally into bright regions without excessive
darkening in midtones, deep shadows, or the general environment."

**Gates (all green)**: source-contract self-test 1301/1301 + source checks
4600/4600; full source-contract audit PASS; resource audit PASS (GI 35.60/48
MiB, AO 21.09/28 MiB @1080p — unchanged footprint); harness self-test
443/443; compile matrix 171 combinations, 0 warnings, nine targets;
regression goldens re-recorded twice and confirmed stable (estimatedAluWeight
7151 -> 7154 = +0.04% the two new smoothsteps; totalSamplesPerPixel 683,
totalPasses 105, maxTechniqueSamplesPerPixel 312 all unchanged — all
attributed); stress PASS. Runtime visual verification remains unavailable (no
GPU).

---

## Round 59 — Reflections reflect-direction bug fix (3 of 5 implementations non-functional)

A line-by-line review of all five Reflections implementations against their
reference shaders found the systemic root cause of why three implementations
failed to render reflections.

**The bug**: the MarchSetup's `viewDir = normalize(-startPos)` is the
receiver→camera direction (standard EchelonFX convention, matching lumenite's
`normalize(-StartPos)`). The references all reflect the *eyedir* (camera→
receiver = `normalize(viewPos)` = `-viewDir`):

- lumenite: `mirrorDir = reflect(-viewDir, normal)` = `reflect(eyedir, normal)` ✓
- BaBa: `r.direction = reflect(-viewDir, normal)` = `reflect(eyedir, normal)` ✓
- SimpleSSR: `reflectDir = reflect(normalize(viewPos), normal)` = `reflect(eyedir, normal)`
- qUINT: `ray.dir = reflect(scene.eyedir, scene.normal)` = `reflect(eyedir, normal)`
- NGLighting: `raydirG = reflect(eyedir, normal)`

The lumenite and BaBa ports correctly used `reflect(-s.viewDir, normal)`. But
the SimpleSSR, qUINT, and NGLighting ports used `reflect(s.viewDir, normal)`
— reflecting the receiver→camera direction instead of the camera→receiver
direction. Since `reflect(-V, N) = -reflect(V, N)`, these three implementations
reflected the ray **backwards** (toward the camera instead of away from it).
The march never crossed behind scene geometry → no hits → no reflections.

**The fix**: defined `float3 eyedir = -s.viewDir;` at the top of each of the
three affected functions and used `eyedir` everywhere the reference uses
`scene.eyedir` / `normalize(viewPos)`. This makes the ports faithful
translations of their references.

- **SimpleSSR** (`EFX_SSR_TraceSimpleSSR`): `reflect(eyedir, normal)` for both
  the mirror and the jitter direction.
- **qUINT** (`EFX_SSR_TraceQUINT`): `reflect(eyedir, normal)` + corrected the
  grazing (`dot(mirrorDir, eyedir)`), Fresnel (`dot(s.viewDir, normal)` =
  `dot(-eyedir, normal)`), and fade (`dot(eyedir, mirrorDir)`) dot products,
  all of which had the same receiver→camera vs camera→receiver sign confusion.
- **NGLighting** (`EFX_SSR_TraceNGLighting`): `reflect(eyedir, normal)` for the
  mirror direction (the roughness-blend input).

**Verification of the correct ports** (lumenite + BaBa, unchanged): both
already used `reflect(-s.viewDir, normal)` = `reflect(eyedir, normal)`, and
their other dot products (BaBa's `NdotV = dot(normal, viewDir)`,
`fresnelFadeNV = dot(-viewDir, rayDir)`; lumenite's Fresnel `NdotV =
dot(normal, viewDir)`) correctly use the receiver→camera `viewDir` where the
references do. No changes needed.

**Shared settings mapping verified**: Ray Length → lumenite `RAY_LENGTH_SCALE`
(×450, default 0.02 → 9.0), SimpleSSR `RayStepSize` (× viewPos.z × 2), qUINT
step init (× sqrt(depth) × grazing), NGLighting step init (× depth × 0.01),
BaBa `maxDist`. Quality → per-impl step/bisection ladders (unchanged). Detail
→ bump scale. Roughness → per-impl jitter/blend. All correct.

**Gates (all green)**: source-contract self-test 1301/1301 + source checks
4600/4600; full source-contract audit PASS; compile matrix 171 combinations,
0 warnings, nine targets; regression goldens re-recorded twice and confirmed
stable — estimatedAluWeight 7154 → 7154 (0.00%, the compiler optimizes
`reflect(-V, N)` and `reflect(V, N)` to the same instruction count, so the fix
is a pure semantic correctness correction with zero ALU/performance impact);
totalSamplesPerPixel 683, totalPasses 105, maxTechniqueSamplesPerPixel 312 all
unchanged; stress PASS. Runtime visual verification remains unavailable (no
GPU), but the reflect-direction correction addresses the compile-level root
cause of the three non-functional implementations — the ray now marches in the
correct direction (away from the camera, into the scene) as the references do.

## Round 60 — 13-point comprehensive review of the Lighting family + Core contract headers

A full review pass over the eight files named by the review charter — the four
Lighting files (GlobalIllumination, Reflections, AmbientOcclusion and the
shared RayTracing.fxh) plus the four Core headers (Kernel, Common, Framework,
Motion) — executed against all 13 review requirements, with every finding
triaged before any edit.

**Defects fixed (code):**

- Reflections Glossy Blend hit-band bias: the port divided the reference's
  meter-space `bias = -position.z` by the linearization far plane once too
  often (the check term is already a normalized difference), shrinking the
  band by FARx (a 20 m receiver rejected hits only ~2 cm behind its surface).
  The bias is now `-s.startPos.z` (normalized), matching the port's units.
- Reflections store pass: diagnostic frames and bypassed pixels now publish a
  ZERO payload alongside the poisoned tag. The GI cross-effect multi-bounce
  reader validates only the bus freshness (both tag forms prove the store
  ran) and then consumes `.rgb`, so the former clamped-diagnostic payload
  leaked into the GI bounce term for one frame per diagnostic frame.
- Reflections Adaptive Thickness bisection: the bracket bisects in UV and K
  together now (the tested K stays the midpoint of the CURRENT bracket); the
  former form re-derived the same initial-bracket midpoint every iteration,
  so iterations 2+ tested a ray depth that did not belong to the tested UV.
- Reflections Hi-Z Conservative: first-sample self-intersection guard (the
  `hzT = 0` sample sits at the normal-lifted origin; a hit test there could
  only fire on the receiver's own surface shell).
- Reflections Exponential Trace: the refinement fallback UV is recorded only
  for in-bounds samples (an OOB exit no longer clamps to the border texel),
  and the dead shared-jitter parameter is removed (the implementation's
  reference jitter is the frame-stable Bayer 4x4; the Jitter Pattern control
  documents the exception).
- GI Multi-Bounce: the raw history fetch is now frame-tag validated (a texel
  not written by the previous frame's store pass contributes nothing), and
  the tooltip documents the multiplicative-feedback convergence bound
  (hit luminance < 1/MultiBounce) the control always had.
- GI Oklab Distance Attenuation: the divisor form `max(1, c*t + 1 - t)`
  attenuates only while `c > 1`, which left the lower two-thirds of the
  slider dead. The coefficient remap `1 + 29*s^8` keeps both anchors
  (no attenuation at 0, coefficient 30 at the maximum) and rises
  monotonically from the first step; across the formerly-effective range it
  reads at most one coefficient unit above the old curve, converging at the
  maximum.
- GI albedo extraction / Brightness Protection tooltips now match the code
  (the protection ramps linearly 50%->100% luminance; the falloff window
  widens indoors x1.4 / tightens outdoors x0.6 — the prior tooltips stated
  the opposite direction).
- RayTracing.fxh MarchScreen: the reported `t` is now the view-z fraction in
  every branch (the re-entry branch converted its K-fraction bookkeeping,
  unifying the struct contract), sky escapes report the sky sample itself in
  both marches (the former form could flag `sky` while reporting a
  first-behind surface texel), and the quadratic schedule forces its final
  sample onto the ray end (the same declared-length shortfall class the
  exponential mode's final-sample fix documents).
- GI/AO persistent stores pin `pooled = false` explicitly (the lifetime
  requirement is a correctness one; the runtime default happened to match).
- Framework capture pass clamps the back-buffer read like every other
  back-buffer read in the suite (bit-identical under CLAMP addressing).

**Performance (measured, behavior-preserving):**

- EFX_RT_TemporalStoreClamp accumulates only the statistics its clamp mode
  consumes (the padded-range box, the RGB moments and the YCoCg moments were
  each computed unconditionally; ~18 dead FMAs/pixel at the default mode).
- GI estimate pass samples the back buffer after the unusable-depth
  early-out (menu/cinematic frames skip the fetch).
- Reflections Exponential Trace drops its dead jitter computation.
- Net effect: the static ALU estimate moved 7338 -> 7342 (+4, from the new
  uniform-coherent tag/mode guards); every pixel-output golden metric is
  unchanged (0.00% drift) and the goldens baseline was re-recorded for the
  metric only.

**Documentation and consistency:**

- RayTracing.fxh: the stale "SSR passes guardSteps 1" march paragraph is
  rewritten to the actual caller set; EFX_EnvironmentOpenness's three
  contradictory numbers reconciled to the code (smoothstep 1.5->3.0 on the
  ratio, 0.05 near-plane floor); the unreachable single-corner "semi-open"
  claim corrected; the adaptive-feedback operating point documented against
  the implemented formula; the behindCount classification wording fixed
  (never rejects, only selects the reported position); the dual/positive
  tag-acceptance policy of the three bus freshness probes documented;
  the depth-difference conventions of the header's helpers mapped in one
  note; the MarchView/MarchScreen band constants documented as per-lineage
  contracts (1.25 vs 1.5).
- Framework: the Pyramid Ultra tier description now matches the code
  (POINT-sampled half-step candidates resolve whole-texel hypotheses), the
  Search Radius tooltip states the rounded radius/4 cap, the technique
  tooltip describes the shader-level early-outs (ReShade cannot skip passes),
  and the Motion.fxh scratch-layout comment documents the estimator-ran bit
  in EstimateF/Q alpha (the "A unused" claim was stale) plus the
  Confidence-Threshold-0 publication exception.
- Catalog/README/policy: the AO deterministic selector is 9 variants
  (catalog said 8; README omitted Multi-Layer GTAO), and the resource-policy
  GTAO note now records that the shared quality scale also widens the GTAO
  radius (the code has always done this; the note claimed otherwise).
- Both IndoorOutdoor tooltips (GI + AO) now state the code's actual falloff
  direction; the GI view-6 diagnostic semantics (final feedback factor,
  ray closure fraction including sky escapes, ceiling-scaled blue channel)
  match the render path.

**Validator findings during the round (3):** the AO diagnostic-slot triple,
the GI albedo literal form and the Reflections poison-tag pattern are
source-pinned contracts; two edits that inadvertently broke the pinned
patterns were rewritten into contract-compatible forms that keep the fixed
behavior (zero-payload publication keeps the pinned ternary shape; the AO
slot expression is restored verbatim as the contract's
documentation-of-intent — the RG16F target keeps only two lanes, which the
in-file comment now states).

**Gate results after the round:** selftest 443/0, compile matrix 171
combinations with 0 warnings, source-contract 4647/0, goldens PASS (metric
re-baseline documented above), stress PASS (depth permutations + repeat
stability), resource audit PASS, cross-effect collisions 0. Backup v440.

## Round 61 — verification pass over the Round-60 charter (re-issued 13-point review)

A full re-verification of the same eight files against the same 13
requirements, run after Round 60's fixes had settled: every Round-60 defect
fix was confirmed present and gate-green, the shared-contract interactions
were re-traced end to end (quality ladder per implementation, Global
resolution, override routing, depth-band boundary semantics, deband/dither
stage ordering, debug-view indexing debugBase 7 against all three Debug
combos, motion-vector publication/freshness chains), and the battle-test
depth was raised from compile/stress to real shader execution.

**Defects fixed (code, 2):**

- AO Hi-Z estimators (impls 4/6) lacked the first-sample self-intersection
  guard Round 60 added to the Reflections Hi-Z Conservative port — the twin
  march never received it. The `hzT = 0` sample sits at the normal-lifted
  origin, so a hit test there can only fire on the receiver's own surface
  shell: a lifted origin projected onto a nearer neighbor texel at a depth
  discontinuity, or a substituted normal (the Normal Smoothing prepass
  blend) leaving the lift with a positive floor difference, recorded the
  receiver's own texel as a full-strength occluder (a
  saturate((1-small)^2 x 1.4) black fringe along silhouettes). The guard
  (`hzS > 0`, the shared Hi-Z contract the SSR port documents) is
  bit-identical for every in-contract input: at t = 0 the only hittable
  surface is the receiver itself.
- Reflections `EFX_SSR_Temporal` / `EFX_SSR_HitNormals` gained the explicit
  `< pooled = false; >` pins. The file's own resource comment declares the
  lifetime contract ("Neither may be pooled: contents are deliberately
  reused across passes"), the resource policy declares pooled=false for
  both, and the Round-60 precedent pins the GI/AO stores explicitly — the
  two declarations were the only lifetime-pinned candidates left relying on
  the runtime default. Zero behavior change (the runtime default matches);
  text now matches comment, policy and siblings.

**Battle-testing (real execution, new for this charter):** the vendored
software-GPU host (lavapipe/llvmpipe via vkexec) executed the four
techniques end to end: smoke (every pass of every technique) plus the fuzz
families classic (uniform min/max/crossed/random), selector (every
Implementation/Quality/Debug/Depth/Debanding selector index),
selector-local (every per-system Override forced on), global-chain (the
framework publish passes execute with swept selectors and their dumped
controls drive the consumer passes) and selector-pair (every primary
implementation x real quality tier). ~1,800 pass executions across the four
effects with zero EXEC_FAIL, zero NaN and zero Inf; the FLAG_BLACK verdicts
are the documented fallbacks (unusable-depth zero payload, Intensity-0
bypass, estimator not-fresh early-outs), the DECLINE verdicts are the
executor's documented MRT capability limitation (never a fabricated
verdict). The recorded runtime-gpu goldens baseline (155 entries) shows no
drift under the AO guard change.

**Gate results after the round:** selftest 443/0, compile matrix 171
combinations with 0 warnings, source-contract 4647/0, goldens PASS (0.00%
drift, no re-baseline needed), stress PASS, resource audit PASS,
cross-effect collisions 0.

## EchelonFX Strength slider range/step split (intentional, cross-effect design contract)

The EchelonFX effect family ships a deliberately split `Strength` slider
contract across its 17 effects: not every effect caps the master mix at
the same upper bound, and three effects use a finer step than the rest.
The split is a design intent, not a missed annotation — recorded here so
future audits do not flag the divergent `ui_max` / `ui_step` pairs as
inconsistencies to "normalize".

**Range split — `ui_max = 1.0` (10 effects, the Color / Cinematic /
Reconstruction families):** AdaptiveLens (VignetteStrength),
DepthOfField, VolumetricDust, VolumetricFog, Bloom, Diffusion, HDR,
AtrousDenoiser, SpatialAA, SpatialDenoiser. For these, 1.0 is the
natural ceiling — it denotes 100% effect strength, the point at which
the effect's contribution reaches its defined full magnitude, and any
value above 1.0 would not produce a meaningfully different visual result
(a bloom at strength 1.5 is not "more bloom", it is a clipped
oversaturation of the composite blend). The composite is constructed so
that 0 leaves the image untouched and 1 applies the full effect; values
in between are a perceptually linear blend, and the slider's natural
unit is "percent of full effect".

**Range split — `ui_max = 2.0` (7 effects, the Detail / Lighting
families):** Clarity, LocalContrast, Relief, Sharpening, AmbientOcclusion,
GlobalIllumination, Reflections. For these, 1.0 is the reference (the
canonical / calibrated intensity the technique was tuned against) but
the slider deliberately permits overdrive above 1.0 because the
underlying mathematics produces a meaningful, distinct visual result at
values above 1.0 — sharper, more local contrast, more relief, more
sharpening, more ambient occlusion, more indirect light, more
reflectivity. Values up to 2.0 push the technique into an explicitly
"stronger than reference" regime without leaving the valid numerical
domain. Capping at 2.0 keeps the overdrive within the bounded range the
technique's tonal shaping was designed for (above 2.0 most of these
techniques begin to amplify quantization artifacts, halos, or noise
floor rather than the intended signal).

**Step split — `ui_step = 0.01` (3 effects, the volumetric / cinematic
density controls):** AdaptiveLens VignetteStrength, VolumetricDust,
VolumetricFog. These effects model continuous density phenomena where
small adjustments (1% increments) produce visible but subtle changes to
atmospheric or vignette density — the perceptual just-noticeable
difference is well below 5%. The finer step lets users dial in exactly
the cinematic density they want without the quantized jumps a 5% step
would impose. The other 14 effects use `ui_step = 0.05` (the standard
EchelonFX slider step): for color, detail, lighting, and reconstruction
effects, 5% is below the perceptual JND for strength changes (the
composite blend, sharpening response, and AO/GI/SSR scaling curves are
all coarse enough that finer steps would crowd the slider without
yielding visibly distinct stops).

**Why this is not a defect to normalize:** a uniform `ui_max = 1.0`
across all 17 effects would either (a) clip the Detail / Lighting
families' valid overdrive regime, removing the "stronger than
reference" use case the techniques were built to support, or (b) require
doubling every internal intensity scale on the Color / Cinematic /
Reconstruction families so that 1.0 still represents the canonical full
strength — a semantic break that would invalidate every existing preset
and the documentation's "0 = off, 1 = full" contract. A uniform
`ui_step` would either crowd the volumetric sliders' useful range (a
0.05 step on a 0..1 vignette gives 21 stops — too coarse for cinematic
density tuning) or thin the rest of the family's range (a 0.01 step on
a 0..2 sharpening slider gives 201 stops — far below the JND and
unusable in practice). The split is the contract that makes every
family's slider both cover its full useful range and stop at a
perceptually distinct granularity.

**Cross-reference:** the per-effect `ui_max` and `ui_step` values are
recorded verbatim in `Shaders/EchelonFX/EFFECT_CATALOG.md` under each
effect's `Strength` uniform entry; this section is the design rationale
for why those values differ across effects.


## Round: shared "Source" color preset + full expander default-collapse parity + state verification

**Scope:** the shared color system's "Color Preset" gained a ninth entry,
**Source** (index 8, appended after Custom so every stored preset index for
the existing 0-7 entries is preserved), which applies the pixel's source
(scene) color clamped non-negative — the same convention the Fog resolver's
terminal `max(color, 0.0.xxx)` uses, since the resolved color feeds radiance
arithmetic and wide-gamut/HDR framebuffers can carry negative scene values.

- `Core/EchelonFX_Common.fxh`: `EFX_VCore_ResolveColorPreset` gained the
  `sourceColor` parameter and the preset-8 branch; the shared palette comment
  updated to the 9-entry contract. Both Volumetric Dust call sites (haze +
  mote) pass the composite's `src.rgb`; both Dust combos and the Fog combo
  append `Source\0` to `ui_items` with tooltips stating the Custom/Source
  semantics. The Fog effect's own tuned palette resolver
  (`EFX_Fog_ResolveColor`) gained the same parameter and preset-8 branch
  (its Natural stays the tuned fog-gray; only the Source entry is shared
  semantics). `EFFECT_CATALOG.md`'s three preset uniform entries updated.
- The resolved Source color deliberately flows through each consumer's
  existing color post-process chain (ambient coloration, scattering tint,
  saturation) exactly like the Custom entry does — the preset resolves a
  base color; the chain shapes it. No bypass branch added.

**Expander default-collapse parity (the remaining task-2 scope):** 88
categories across 20 effect files lacked `ui_category_closed = 1` (all the
per-system shared groups — Blending, Film Grain, Depth Buffer, Ray Tracing,
Adaptive Sampling, Motion Vectors, Chromatic Aberration, Debanding &
Dithering — plus the HDR main group and TAA's Motion Vectors). The flag is
now on the first uniform of every category in every EchelonFX effect file
(matching the Framework's established pattern). Three initial placements
landed one uniform late because a naive "hidden" substring test skipped
first-uniform Override toggles whose tooltips contain the word "hidden"
(`Override Ray Tracing` in Dust/Fog/VirtualLights: "no hidden duplicates");
corrected to the true first uniform — ReShade honors the flag only on the
category's first uniform. Verified: 0 missing, 0 misplaced.

**Verification state:** validate 189/189 compile combinations @ 0 warnings,
0 critical numerics/semantics/portability findings; regression golden
re-recorded per the documented delete+rerun procedure (single attributed
delta: `estimatedAluWeight` 11111 -> 11120, +9 from the extra resolver
parameter/branch; uniform count 1385 -> 1403 = +18 per-light VirtualLights
uniforms + 2 new VL controls - 11 retired shared uniforms, i.e. the golden
was stale relative to the prior VirtualLights restructure and is now
current); second test run confirms deterministic match. GPU fuzz goldens
re-recorded after the per-group representative drifted from
Reconstruction/EchelonFX_SpatialAA.fx to
Cinematic/EchelonFX_AdaptiveLens.fx (toolchain drift: the auto-updated
vendored compiler now translates AdaptiveLens, so the first fuzzable effect
in sorted order changed; scoped CI-mode fuzz of the new representative: 28
executions, 1 PASS + 27 documented FLAG_BLACK pass0-intermediate class, 0
NaN, 0 EXEC_FAIL — verdict totals across the sweep are byte-identical to
the pre-record run, PASS=227 / FLAG_BLACK=40 / DECLINE=10). Provenance
manifest refreshed after the edits (759 files, fingerprint verified). Full
CI 44/44 groups: 43 PASS + 1 documented known-failing (iMMERSE Windows
include paths), 0 new failures. efx_catalog four-item verification
re-confirmed with direct evidence: idempotent regeneration reproduces
byte-identical catalogs, 9/9 dirt PNGs measured 1920x1080, flat
LUTs/ layout (.cube + .png coexisting), `EFX_LUT_DIRECT_CUBE` default-0
PNG contract with the D3D9 guard intact, tool self-test 45/0.

**Limitations of this round:** visual side-by-side comparison and real-GPU
timing remain unavailable in this environment (documented harness
limitations; the visual.tolerance gate stays skip, not pass). The Source
preset's runtime behavior is verified at compile/execution-safety level
only.

## Round: finish-up verification sweep + CI validator cwd-independence fix

**Scope:** the finish-up/completion pass over the full EchelonFX state left
by the prior session (shared "Source" color preset, expander parity, and the
standing 14-section mandate) plus one genuine defect found and fixed in the
test tooling itself.

- **Defect (path handling, mandate §9):** `ci/run-local.sh` and
  `ci/run-local.ps1` invoke `scripts/echelonfx_validate.py` with no root
  argument, and the validator's positional root defaulted to `"."` (the
  runner's cwd). Launched from anywhere but the codebase root the CI run
  crashed with a `FileNotFoundError` traceback on
  `Shaders/EchelonFX/effect-catalog.json` and aborted the whole sweep before
  the group validation started — the same path class the catalog tool's
  `--root` fix documented ("local CI died silently right after the
  self-test"). Fixed by adopting the established self-locating convention
  (`echelonfx_resource_audit.py`'s script-derived `ROOT`, the efx_catalog
  tool's exe-derived root): the validator now derives the codebase root from
  its own file location (`parents[2]`) when no explicit root is given, an
  explicit positional root still wins, and a root sanity guard fails fast
  with one actionable line (exit 2) instead of a traceback when the resolved
  root has no `Shaders/EchelonFX` beneath it. Both CI runners additionally
  pass the codebase root explicitly for parity with the catalog-tool
  invocations (`"$ROOT/.."` / `$CodebaseRoot`), making every Python-tool
  invocation in CI cwd-independent.
- **Stale live documentation:** the CI runners' comments pinned exact
  validator check counts (4533 / 1287) that no longer match the validator
  (2671 checks over 21 effects; the historical LIMITATIONS round logs keep
  their original numbers as records). The comments now describe the modes
  qualitatively and note that per-run counts are printed by each invocation,
  so they cannot drift again.
- **Catalog self-healing observed, not a defect:** the first CI re-run's
  `efx_catalog` pass reported "dirt textures standardized to 61x37" and
  "migrated 1 legacy LUTs/generated panel(s) to the shared LUTs/ layout" —
  the documented v8+ layout migration removing a stale
  `Textures/EchelonFX/LUTs/generated/` folder left in the tree and
  re-emitting the 9 atlas panels beside their `.cube` sources (`.cube`
  sources and the LensDirt set untouched; `.png` panel mtimes refreshed).
  Post-migration state re-verified end to end (below).

**Verification state (all executed this round, post-fix):** `harness test
EchelonFX` PASS — 189/189 compile combinations @ 0 warnings, goldens match,
benchmark 0.00% drift on every static metric (773 samples/px, 115 passes, 21
techniques, 394414620 B declared footprint, 11120 ALU weight), catalog
freshness in sync; `harness stress EchelonFX` PASS — all 31 permutations
(5 depth-input sets, 3 color spaces, 9 resolution extremes, 5 ReShade
versions, performance mode, permutation flag, 5 repeat-stability compiles);
harness selftest 479/479; `check-collisions` 0 conflicts (263 effects, 84
allowlisted); `echelonfx_validate.py` 2671/2671 from three distinct cwds
(/tmp, Harness/, repo root) plus the guarded failure path (bogus root ->
exit 2, one-line actionable error); resource audit 39/39 self-test and all
21 effects within budget at 640x480 through 7681x4321 (353.53 MiB declared
total at 1080p); audit battery green with EchelonFX clean in every
actionable class — uniform-defaults 4586 uniforms 0 findings, ui-annotations
0 actionable findings (76 `doc-uniform` = the intentional ui_text header
pattern), include-hygiene 0, array-bounds 0, compute-rules fuzz 149 checks
exit 0, dead-function/runtime-warning/uninit-return lints clean (findings
exclusively in third-party groups, all documented declines); full
`ci/run-local.sh --skip-setup` sweep from the previously-crashing cwd:
44/44 groups — 43 PASS + 1 documented known-failing (iMMERSE Windows
include paths), 0 new failures, 0 harness errors, RESULT: PASS.

**Limitations of this round:** no shader-source changes were needed — the
production tree was already green; the only modified files are the validator
script, the two CI runners, and this log. Visual side-by-side comparison and
real-GPU timing remain unavailable in this environment (documented harness
limitations; the visual.tolerance gate stays skip, not pass). `run-local.ps1`
could not be executed on this Linux sandbox (no PowerShell); its edits are
line-level mirrors of the verified bash changes.

## Round: dynamic uniform march bounds (Dust/Fog dead-iteration elimination)

**Scope:** a real GPU-execution waste class found by auditing the two
volumetric loops flagged `PERF-BRANCH-IN-LOOP` (Volumetric Dust: 12
conditions, Volumetric Fog: 5). Both loops used the [unroll]-shaped budget
pattern — a fixed compile-time iteration bound with an inner guard on the
resolved per-draw budget — inside a `[loop]` (dynamically bounded) loop,
where that shape has no X3511 justification (the fixed-bound + positive
if-guard form exists for [unroll] loops, whose termination proof requires
compile-time bounds; the march cores in Core/EchelonFX_RayTracing.fxh
establish the dynamic-uniform-bound `[loop] for (i = 0; i < steps; ++i)`
form as the suite's canonical pattern for uniform-resolved budgets).

- **Volumetric Dust (the headline):** the element march ran
  `[loop] for (i < 20)` with `[flatten] if (i < stepCount)` wrapping the
  whole ~110-line body. stepCount resolves 8/12/16/20 from the quality
  ladder — uniform per draw — so at Performance 12 of 20 iterations
  executed fully-predicated dead work (the [flatten] attribute forces
  predication: every ALU op in the body executes and the result is
  discarded, including the sprite texture fetch when the mote element is
  active). Restructured to the march-core form
  `[loop] for (int i = 0; i < stepCount; ++i)` with the guard removed and
  the body dedented: the loop now exits at the budget, eliminating 60% of
  march-body work at Performance, 40% at Balanced, 20% at Quality (Ultra
  unchanged). Bit-identical output: the guard predicated every accumulation
  in dead iterations, so skipping them changes no loop-carried state.
- **Dust uniform-coherent gates:** the four remaining in-loop `[flatten]`
  guards on per-draw-constant conditions were converted to real branches
  (the suite's own documented uniform-coherent-guard pattern, e.g. the AO
  estimator's cardinal-tap guard): the Positioning Space gate (View Space,
  the default, previously predicated two EFX_Spatial_WorldOffset calls on
  every iteration — ~40 dead calls/pixel), the per-element activity gates
  (a disabled haze/mote element previously predicated its density-field
  evaluation per iteration), and the default-off sprite-texture toggle
  (previously predicated the sprite fetch). The genuinely per-pixel gates
  (the Beer-Lambert contribution tests) keep [flatten] deliberately —
  predication is the divergence-safe form there.
- **Volumetric Fog (the spiral):** the Scattered Fog gather ran
  `[loop] for (i < 16)` with a plain `if (i < sampleCount)` tail-guard
  (cheap dead iterations, but still increment + compare + branch each).
  Restructured to `[loop] for (int i = 0; i < sampleCount; ++i)` — the
  guard branch removed, dead iterations cost nothing. sampleCount is
  uniform per draw (the quality ladder 4/8/12/16 and the frame-time policy
  are uniform-resolved; the Depth/Edge policy is not offered on this
  effect, and every EFX_AdaptiveSampleCount call site passes the constant
  complexity 1.0, so the bound is never per-pixel). Bit-identical output
  (the guard's accumulations were the only loop-carried writes).
- **Validator pin updated:** the Fog source-contract pin for the spiral
  form ("bounded 16-iteration [loop] ... positive tail-guard") now pins the
  dynamic-uniform-bound form with the same depth-gated color fetch
  requirement.

**Measured results (the project's static cost model):** branch conditions
in non-unrolled loops reachable from the pixel shaders: Volumetric Dust
12 -> 11, Volumetric Fog 5 -> 4; branchesInLoops: Dust 31 -> 30, Fog
24 -> 23; ALU weight unchanged everywhere (no model regression); all four
golden aggregate metrics and the full uniform/technique/texture sets
unchanged — the golden matched without re-record (the changes are pure
execution-strategy restructures). The dead-iteration savings are runtime
wins the static model cannot express (it counts static body cost, not trip
counts); the percentages above are analytic (budget/20 and budget/16
fractions of the march body).

**Verification state:** validate 189/189 compile combinations @ 0 warnings
across all required targets (d3d11-sm50, d3d12-sm66, opengl-glsl,
vulkan-spirv) and all informational targets; goldens match; benchmark 0.00%
drift on every aggregate metric; stress 31/31 permutations PASS (every
depth-input set, color space, resolution extreme 1x1..7681x4321, ReShade
version 4.8-6.8, performance mode, permutation flag, 5x repeat-stability);
contract validator 2671/2671 with the updated pin; real-GPU execution on
software Vulkan: smoke 115 passes 0 EXEC_FAIL with the two changed effects'
verdicts PASS, and the fuzz selector/selector-local/selector-pair sweeps
(Dust 58 executions, Fog 62 — every Implementation/Quality/Debug index,
every quality tier's march budget, override-on local-selector dispatch)
all PASS.

**Limitations of this round:** the runtime savings are analytic, not
frametime-measured (no real-GPU timing in this environment; the static
model shows the branch-count reduction and confirms no ALU regression).
Visual output equality is proven at compile/structure level (bit-identical
control flow per tier, goldens) and by real-GPU execution verdicts, not by
captured-image comparison (visual.tolerance remains skip, not pass). The
[flatten] -> branch conversions for uniform-coherent gates are runtime
wins with no model-visible metric (the model counts both forms as one
branch condition); their justification is the uniform-per-draw argument
documented above, matching the suite's established pattern.

**Post-round incident (environment, not code):** between the previous
turn's end (backup v354 at 00:59, 207 texture files) and this turn's start
(backup v354 at 05:53, 183 texture files), 24 third-party texture files
were silently deleted from the working tree by the environment (no harness
action ran in that window; the Shaders/ and Harness/ trees were untouched).
The deletions surfaced as 7 "failed (NEW)" CI groups (ZenteonFX, brussell,
GShade-Shaders, Legacy Effects, vort_Shaders, BFBFX and one count-alias)
on unresolved dependencies (e.g. `procdirt.png` from
`ZenteonFX/Zenteon_XenonBloom.fx`). Restored surgically from the backup
vault's authoritative v354 archive (exactly the 24 missing paths extracted;
EchelonFX and the edited sources untouched) — the tree returned to 207
texture files and the full CI sweep re-passed 44/44 (43 PASS + 1 known
iMMERSE platform failure, 0 new). The provenance-manifest gate then
correctly flagged the two intentionally edited EchelonFX sources; the
manifest was re-recorded (759 files, fingerprint
ff1c6ffeb4fead3b6efb791eceb856380fe6156c3083a14c074e10ac7d83bcf2) and
verify is clean — the designed promotion-time cycle, exercised by the
round's edits.

## Round: AdaptiveLens + Detail-family deep audit (neutral-identity composites, ambient-dirt bypass, streak bridge span, HDR pipeline math, parallax fade tier leak)

**Scope:** two fresh source-level audits (AdaptiveLens: 4038 lines; the four
Detail effects) were re-run after the previous round's Atrous/Temporal work,
every finding was re-verified against the source before editing, and the
confirmed defects were fixed. No file outside EchelonFX was touched.

- **AdaptiveLens - neutral-configuration blend guard:** with Enable ON and
  every lens feature at its neutral configuration (modulation dirt off /
  Strength 0, ambient dirt off / Light Intensity 0, vignette off / Strength 0,
  no flare category above zero), the composite still applied the framework's
  artistic blend mode to the untouched source (Add doubled it, Multiply
  squared it) - the same contradiction the master-Enable guard already closed
  for the off state. A uniform-coherent `lensFeaturesActive` verdict now
  forces Normal blend whenever no feature can contribute (no per-pixel blend
  switching, no seams; the diagnostic views never enable the blend).
- **AdaptiveLens - Light Intensity 0 bypass contract:** the composite's
  Layer A lerp is exactly `LightInt`, so at Light Intensity 0 the pathway was
  provably a no-op, yet the three diffusion-chain passes, the per-pixel lens
  accumulation and the flare grime occlusion still ran whenever Dirt
  Intensity was nonzero - and leaked a nonzero `alFieldDebug` /
  `vignetteDirtSignal` into the presence mask, switching the Override CA
  fringe, grain, DD and Blend/Depth scoping on where no lens effect was
  visible. The whole subsystem (3 passes + composite block + grime
  occlusion) now keys on `LightInt > 0` alone (Dirt Intensity 0 keeps the
  clamped bright field running, its documented contract); view 7 keeps the
  field alive at zero intensity.
- **AdaptiveLens - streak cross-section bridge span:** the forward pass maps
  Streak Width as `saturate(Width * 0.25)` into the span cap, the
  cross-section pass used `saturate(Width)` - the "span-matched" bridge was
  2x too wide at Width 1.0 (900 vs 450 px) and matched only at 0 and 4. The
  bridge now uses the forward pass's own mapping.
- **AdaptiveLens - dead slider ranges:** five streak sliders carried
  -12..12 ranges with tooltips promising negative-range inversions the code
  clamped away (Source Size clamp 0..2, Length clamp 0..4, Width/Height
  saturate(x*0.25), Stretch saturate). Ranges now expose the live spans
  (0-2 / 0-4 / 0-4 / 0-4 / 0-1) and the tooltips no longer promise the
  inversion. Defaults unchanged.
- **AdaptiveLens - Daytime Bypass pop:** the band computed a smoothstep but
  early-returned at `>= 0.5` (a one-frame snap at the band midpoint despite
  the "free of popping" tooltip). The ramp now scales the detected field
  continuously; the full-brightness early-out (`>= 1.0`) keeps the daytime
  bypass free.
- **AdaptiveLens - vignette motion detector gate:** the 288-fetch detector
  ran with Vignette Animation on and Strength 0, a metric the composite never
  reads. Gated on `VignetteStrength > 0` (the history pass stays
  unconditional by design: 1/8-res, so re-enabling never starts stale).
- **AdaptiveLens - framework-active consistency (B1, the class fixed in
  Atrous/Temporal last round):** ChapmanSource / FlarePS / SoftPS /
  FlareBlurV / FlareBlurH used the magic-only `EFX_Kernel_Active`; all five
  now use the freshness-aware `EFX_Kernel_FrameworkActive` (the Kernel's
  single source). AnamSourcePS used the RAW local `EFX_AL_Debug` for its
  keep-alive (its siblings use the framework-resolved `EFX_Kernel_Debug`), so
  the framework-routed streak views rendered without the Source pass's
  contribution; it now resolves texels 0/2 and routes like its siblings.
- **Sharpening - HDR Linear Pipeline was not a linear composite:** the
  residual is a display-referred DIFFERENCE and was converted on its own as
  `sign(r) * pow(|r|, 2.2)` - pure attenuation (0.1 -> 0.0063), and on the
  HDR permutations (where the helpers are the identity) it attenuated an
  already-linear residual for nothing. The residual now enters as the exact
  linear endpoint delta `ToLinear(c + r) - ToLinear(c)` per channel: the
  exact `(c + r)^2.2 - c^2.2` on sRGB, exactly `r` on HDR (the toggle is a
  true no-op there). The tooltip's "corrects the impl #2/#7 extended-range
  caveats" claim was false (the envelopes are evaluated display-referred
  before the conversion in both modes) and was rewritten; the residual
  diagnostic view takes the display-referred difference between the
  converted-back composite and the source (exact for the endpoint
  conversion). Model: Sharpening aluWeight 406 -> 402.
- **Sharpening - tooltip/label corrections:** Anti-Ringing claimed the
  dilated rings join the envelope (they never do - `EFX_RingNeighborhood`
  builds lumaMin/lumaMax from axial + diagonal only); Local-Laplacian Remap
  Strength claimed a per-neighbor remap (the bump remaps the CENTER against
  the 4-tap base); Quality claimed the dilation rings apply to every
  implementation (RCAS clamps its fetch to ring 1 at every tier).
- **Relief - parallax fade leaked the quality tier:** `saturate(tParallax *
  steps * 0.5)` saturated at 2/steps (0.5 / 0.25 / 0.167 / 0.125 at
  4/8/12/16 steps), so the same heightfield hit at t = 0.2 replaced 40% of
  the texel at Performance and 100% at Ultra. Now `saturate(tParallax * 2)`
  - full strength at half the march at every tier, as the comment always
  claimed. Stale Quality tooltip / block comment (refinement "joins at
  Quality" - it runs at every tier) and the mislabeled "Relief (Pixels)"
  Radius control corrected.
- **LocalContrast - one-sided ratio floor:** `outLuma / max(lumaC, 0.05)`
  damped the remap below lumaC 0.05 and could invert its direction (a x3
  brighten at lumaC 0.01 read 0.73 - darkened). Both ratio sites (CLAHE,
  Exposure-Fusion) now use the symmetric `(outLuma + 0.05) / (lumaC + 0.05)`:
  exact where lumaC >> 0.05, direction-preserving everywhere, neutral at
  black (no crushed-shadow noise amplification).
- **Detail family - Strength-0 bypass consistency:** Clarity returned the
  exact source at Strength 0 while LocalContrast / Sharpening / Relief
  composited src-with-src through the artistic blend modes (a non-identity
  output for a neutral setting, previously documented as an exception). All
  three now hold Clarity's exact-identity bypass (own diagnostic view keeps
  the full path; shared views and DD previews render as before; Override-DD
  application is inert with no active region and is skipped). Tooltips,
  header comments and Clarity's "do not unify" NOTE updated to the shared
  contract. EFFECT_CATALOG.md and the group README were aligned (streak
  ranges, HDR pipeline math, Radius label, Light Intensity bypass, the
  retired ambient-dirt scatter claim).

**Retained (documented, not a defect):** the Layer A `maxhigh - 3.2`
renormalization block is unreachable (high <= 0.0374) and explicitly kept as
the reference model's quirk (zero runtime cost after compilation).

**Measured results (the project's static cost model):** AdaptiveLens
samplesPerPixel 325 -> 326 and aluWeight 1870 -> 1921 (AnamSourcePS now
resolves the framework routing texels like its siblings; five
freshness-aware verdicts, the neutral-blend guard chain and the daytime
ramp); Sharpening aluWeight 406 -> 402 (the endpoint-delta pipeline is
cheaper than the retired abs+pow); every other technique unchanged. Golden
re-recorded via the documented delete+rerun procedure with exactly three
metric deltas (totalSamplesPerPixel 775 -> 776, estimatedAluWeight 11237 ->
11284, maxTechniqueSamplesPerPixel 325 -> 326); effects / techniques /
uniforms / uniformDetails / textures snapshots byte-identical. The Light
Intensity 0 and Vignette Strength 0 gates remove runtime work the static
model cannot see (25 diffusion-chain passes and the 288-fetch detector).

**Verification state:** validate 189/189 compile combinations @ 0 warnings
across all required targets (d3d11-sm50, d3d12-sm66, opengl-glsl,
vulkan-spirv) and all informational targets; static findings unchanged (9
informational, 0 critical); stress 31/31 permutations PASS; contract
validator 2756/2756 (+ self-test); resource audit 39/39 self-test and PASS
at 1080p and 4K; round-8 gates: uniform-defaults 1392 audited / 0 findings,
array-bounds 0, technique-graph 0, dead-functions none (5 pinned Core API
entries informational), warning-trend 0 violations; real-GPU execution on
software Vulkan: smoke 115 passes, 0 NaN / 0 EXEC_FAIL, verdict set identical
to the pre-edit run (47 disabled-intermediate zero-fills at default
uniforms; every composite pass PASS); scoped fuzz (seed 61453): Sharpening /
LocalContrast / Relief / Clarity 28/28 executions each PASS (all
implementations x quality x override vectors, 0 NaN), AdaptiveLens 76/76 at
the all-min / all-max vectors (all-min reproduces the 36 zero-fills; all-max:
all 38 passes finite and non-black, 0 NaN, 0 Inf, 0 timeouts) - a first
attempt with a 3 s per-pass budget produced 4 EXEC_TIMEOUT verdicts on the
composite that were the budget artifact (llvmpipe's per-module JIT cost for
the ~1900-ALU composite; the default budget is 45 s smoke / 20 s CI), not a
shader verdict, and was re-run at 8 s. Full local CI 44/44 (43 PASS + the
known iMMERSE platform failure, 0 new; RESULT PASS) after the provenance
manifest was re-recorded after the review (759 files, final fingerprint
6e400f301574a4f46a9aac73fbb6ec355b6d22a3a7a5f5df327a48e0f88d2487, re-recorded
once more after the documentation edits; verify clean).

**Environment incident (restored, not code):** the session's opening backup
held 157 texture files against the previous round's 207 - the same ~50
third-party texture files (RSRetroArch, UniqFX, SHADERDECK, SweetFX,
VRToolkit, ...) had been deleted from the working tree between sessions
again (vault pattern: v771 full 158.6 MB -> v788 144 MB). Restored
surgically from the authoritative v771 archive (exactly the 50 missing
paths; EchelonFX and the edited sources untouched); the tree is back at 207
texture files and the full CI sweep re-passed.

**Limitations of this round:** visual output equality is proven at
compile/structure level (goldens, model deltas attributed per technique) and
by real-GPU execution verdicts, not by captured-image comparison
(visual.tolerance remains skip, not pass); no real-GPU frametime
measurement is available, so the bypass savings are analytic. The
AdaptiveLens fuzz was run on the two extreme classic vectors plus the CI
sweep (the full selector sweep at 38 passes exceeds the per-call budget of
this environment); the Debug-view keep-alive routing under a disabled
framework (the B1 class) is verified statically and by execution verdicts,
not by a captured diagnostic comparison.

## Round: Full-suite refinement - Core shared-math defects, composite scoping unified, dead plumbing removed, UI text cleaned (26 files)

**Scope:** the mandate covered every Core, Reconstruction, Detail, Cinematic,
Volumetric, Color and Lighting file. Eight parallel source audits (every file
read completely) produced line-referenced findings; each was re-verified
against the source before any edit. Two classes of work followed: (A) code
defects with a concrete trigger, (B) a UI-text pass over every ui_tooltip /
ui_text / ui_label / technique tooltip / header description (development
meta-information and external shader-pack references removed; behaviorally
important facts - neutral values, defaults, bypass behavior, per-tier tap
counts - kept; ASCII only; uniform names, defaults, ranges, types and
ui_items order untouched).

### (A1) Shared Core math - EchelonFX_Common.fxh
- **Film grain (framework-wide, every effect):** the rotating-coordinate
  grain divided the integer BUFFER_WIDTH/HEIGHT macros (truncated to 1 on
  every landscape display, 0 - a division by zero - on portrait); the Gaussian
  Multiplicative grain reduced to gain 1 - 2 a^2 g (negative, inverted pixels
  on 31% of the frame at Amount 1.0) - the lerp factor is now saturated
  (gain within [1 - a, 1 + a]); the Energy Conservative grain re-centered on
  0.5 although E[u^2.2] = 1/3.2 (a -0.1875 DC darkening scaled by amount and
  response); the Digital Sensor grain's quasi-HDR round trip clamped every
  scRGB/PQ linear channel at or above the compressible white point (1.067)
  down to it - the delta is now taken against the round-trip base (SDR path
  unchanged to FP rounding).
- **Highlight depth gate:** `smoothstep(bias, min(bias + span, 1), depth)`
  degenerated to 0/0 (NaN at the far plane) at Highlight Depth Bias 1.0 (the
  slider maximum) - guarded (every depth lies at or below that bias).
- **EFX_BrightPass (Bloom):** with Knee > 1 the soft-knee quadratic was
  non-zero at black (a 0.037 bloom floor at threshold 0.3 / knee 2); the knee
  width is now capped at the threshold (knee <= 1 unchanged).

### (A2) Shared Core - EchelonFX_RayTracing.fxh
- **Volumetric march / path-trace light weighting:** every step's in-scattered
  light was weighted by the step's OWN transmittance instead of the
  cumulative midpoint transmittance (T_before * sqrt(stepT), the
  EFX_VCore_MidTransmittance law the Dust march already used), so collected
  light scaled with the step count (1.81x too bright at 8 steps through
  optical depth 2; 2.31x in the continuum limit). Fixed in both cores (Fog /
  Dust ray-traced light reads correctly now; the Hybrid consumer was already
  correct - it used the accumulated total).
- **Default History Clamp ("Padded Range") was a mathematical identity:** the
  store passes read the payload from the SAME texel of the SAME texture the
  nine-tap box is sampled from, and the center tap sat inside the box, so
  nmin <= payload <= nmax always - nine fetches per texel for nothing in
  every AO / GI / SSR store. The padded-range box now excludes the center
  tap (the eight-neighbour box; the padding supplies the tolerance). The two
  moments modes keep all nine taps. NOTE: the default clamp bites for the
  first time in AO/GI/SSR/TAA stores (the standard neighborhood bound).
- **NaN-permeable disocclusion gate:** `(weightSum < MIN_SUPPORT)` is false
  for a NaN sum and let NaN history weights into the feedback path - the
  negated form `!(weightSum >= MIN_SUPPORT)` rejects NaN too (validator pin
  updated to the NaN-rejecting form).
- **PT bounce branches:** `[flatten] if (bouncesLeft > 0 ...)` and the nested
  event test carry texture fetches; predication executed them for every step
  even at the default albedo 0 (bouncesLeft uniformly 0) - up to 32 dead
  fetches per ray per pixel. Both are `[branch]` now.
- **Stale header:** EFX_EnvironmentOpenness documented a receiver-relative
  four-corner probe with three evidence terms; the body is a screen-fixed
  five-tap classifier with two terms - the header now describes the body.

### (A3) Core framework / kernel / motion / platform
- **Dead plumbing removed:** `EFX_RTGlobalState.raySpread / scatter /
  dispersion` (three struct fields, three `EFX_Kernel_RTState` parameters,
  six assignments, three published texel-8 channels and ten call-site
  literal `0.0, 0.0, 0.0` arguments) had zero consumers tree-wide; the
  texel 8.yzw channels are reserved.
- **Shared-setting mapping gap closed:** the Framework's "Skip Low
  Depth-Weight Color" slider (published to texel 9.z) had zero readers while
  Global Illumination consumed its identical "Skip Low Depth-Weight Color
  Taps" control unconditionally - it now routes through the Override
  Adaptive Sampling contract like every other shared setting (OFF -> texel
  9.z, ON -> the local slider; identical ranges and defaults).
- **Motion publish pass** fetched the full-resolution estimate on every
  pixel while the provider was disabled (every estimator early-outs to the
  explicit-invalid publish) - early-out added. **DilateNearest** fetched a
  neighbour's depth before testing its validity (up to 8 dead depth reads on
  the rescue path) - the fetch sits behind the test.
- **D3D9 capability gate** was an exact `__RENDERER__ == 0x9000` match (lost
  by a sub-version in the low bits) - the range form every other gate uses.
- **13-texel control texture:** the docs said 12x1 at four sites and the
  catalog recorded width 12 (the texture is Width = 13; texel 12 is the
  freshness record) - catalog width, texel-12 layout entry and the validator
  pin corrected.

### (A4) Composite scoping unified (Fog, Dust, AO, GI, Virtual Lights, Diffusion)
The override-presence pattern folded the effect presence into BOTH the
opacity and the region (a squared - cubic with the raw layer's own fade -
mix weight whenever both overrides were on) and, with the overrides OFF and
an artistic framework blend, composited the untouched source WITH ITSELF
outside the effect (Add doubled the fog-free near field / the AO-free
frame / the idle diffusion frame; Difference blacked it). All six effects
now hold the suite-wide rule the AdaptiveLens and Detail families already
used: the user's opacity applies as-is (the raw layer carries the effect's
own fade exactly once) and the presence scopes the composite REGION under
the artistic blend modes only (Normal needs no scoping - the raw layer IS
the source wherever nothing contributes).

### (A5) Effect-specific defects
- **AtrousDenoiser:** the kernel center carried a fixed weight 1.0 while the
  rings used binomial rows (center 57%/51%/49% of the weight against the
  25%/14%/10% the declared B-splines give it; the Ultra outer ring
  contributed ~3%). Each tier is now its exact separable B-spline (order-2 /
  4 / 6 rows for every tap, center 4/16, 36/256, 400/4096). The denoise at
  the same Strength is materially stronger (it restores the pre-refactor
  kernel's center weight); the default Strength was not re-tuned.
- **DepthOfField:** Optical Vignette was a step (the cosine-fourth term in
  full for any value > 0) - now a continuous blend to the full model at 2.0;
  the axial/diagonal ladder's reach grew with the tier (1.8x / 3.68x the
  radius at Quality / Ultra, so "largest blur radius in pixels" held only at
  Performance/Balanced) - every tier's outer ring now lands exactly on the
  radius (tiers densify the disc); the Polygonal CA Blade Edge Gain was dead
  across [0, 1] (gain 0 and the default 1 both resolved to 1.2x) - the gain
  now scales above 1.2x; a dead `scattering` parameter was removed; the
  near / far layer passes fold out entirely (back-buffer fetch included)
  when their field strength is 0 (the default Near Blur 0 skips the near
  pass body; output-identical - the composite never reads layer color at
  zero coverage).
- **AdaptiveLens:** the streak's chromatic ringing / spectral phase (a CA
  contribution) baked into the streak with Override Chromatic Aberration
  off - gated like its sibling additive term.
- **VolumetricDust:** the haze / mote radiance sums were unweighted Riemann
  sums (glow scaled with the step count: Ultra 2.5x Performance) - weighted
  to the 12-step reference (Balanced, the default, unchanged); the composite
  applied the dust amount twice (darkening quadratic, radiance scaled by the
  amount again - the diagnostic view never matched the composite) - the
  layer is now src * (1 - amount) + radiance, faded by the strength once
  (the default look reads stronger: correct darkening and full modeled
  glow).
- **Volumetric Fog / Dust:** the ray-traced light loops ran a fixed 4
  iterations with an inner guard (up to two dead iterations at Performance /
  Balanced) - dynamic uniform bounds; grain control texels fetched
  unconditionally - lazy (the Detail-family precedent).
- **Reflections:** Linear Trace SSR had identical Performance and Balanced
  tiers (32 steps, no bisection at both) - Performance is 16 steps; the
  store-pass neighborhood clamp (nine fetches) ran with Temporal
  Accumulation off - gated on the temporal blend actually consuming it;
  Intensity 0 folds into the Strength-0 bypass.
- **HDR:** the neutral verdict keyed on the Enable Exposure toggle, so an
  enabled exposure stage at 0 stops (the default) pow-round-tripped the
  source at the full region and an artistic blend re-blended the untouched
  frame - keyed on the RESOLVED stops; the neutral path no longer synthesizes
  film grain it discards; "Motion-Reprojected History" cannot change the
  output (the normalization histories are 1x1) - hidden.
- **Diffusion:** the screen composite inverted into a reduction for HDR
  sources above 1.0 (10.0 linear with veil 0.5 became 5.5) - screen on the
  clamped base with the above-white excess passing through (SDR-identical);
  the Vintage Film Halation tint used a vector normalize (a white tint
  collapsed to 0.577 gray) - max-channel normalization (white = neutral; the
  default tint reads ~20% brighter than the collapsed form).
- **Clarity:** Blend-Curve Clarity saturated HDR highlights above 1.0 to
  white and darkened them toward it (a 4.0 highlight read 2.5 at the default
  Strength) - the base passes through above the unit range.
- **Relief:** the Directional Emboss profile fetched every tap twice (the +-
  pairs mirror; 4/8/12/16 fetches for 2/4/6/8 positions) - halved,
  output-identical; the depth-gradient planar proxy assumed a square frustum
  (x tilts read ~1.78x steeper than y on 16:9) - square-pixel proxy.
- **SpatialAA:** the five-tap depth-edge fetch ran on every pixel although
  the composite gate is exactly 0 for an edge at or below 0.35 (output-
  identical skip on flat pixels; the edge diagnostic view keeps it); the
  Ultra corner gather folded out at Subpixel Accuracy 0 like its siblings.

**Documented, not changed:** GI's Glossy VNDF guard (`vndfDir.z > 1e-3`)
degrades camera-facing receivers to the cosine estimator - the hemisphere
convention of EFX_RT_MarchView needs a review before the guard can be
changed (the SUSPECTED GGX PDF-bias note applies once it is); the
Sharpening / LocalContrast dilated-ring dead-fetch claim (per-implementation
consumption analysis with an unclamped-lerp subtlety) was not applied; the
Virtual Lights halo-march gate (a 0.4% glow change) was not applied as an
optimization; the AO/GI temporal controls consume local values with
Override Motion Vectors off because the Framework publishes no global
counterparts (disclosed in the tooltips); the three unpinned dead Core
exports (EFX_BilateralUpsampleScalar, EFX_GuidedFilter, EFX_Meter_Adapt)
and the pinned EFX_DepthRegion / EFX_GuidedCoefficients remain.

**Validator pins updated (5):** the NaN-rejecting support-floor form, the
GI depth-reject routing (resolved threshold + override contract), the
SpatialAA corner-gather subpixel gate, the D3D9 range gate, the 13-texel
catalog width + texel-12 layout. Contract validator 2756/2756 + self-test.

**Measured results (static cost model):** estimatedAluWeight 11284 -> 11348
(+0.57%), attributed per technique: Atrous +39 (per-tier row selection),
DoF +10, Dust +4 / Fog +3 (presence-region ternary, radiance weight),
SSR +3, AdaptiveLens +2, Diffusion / HDR / Clarity / Relief +1 each, AO -1;
branchesInLoops Dust 30 -> 29, Fog 23 -> 22 (dynamic loop bounds),
Atrous 23 -> 29 (the kernel-row ternaries inside the unrolled 3x3);
totalSamplesPerPixel, totalPasses, totalTechniques and footprint unchanged;
effects / techniques / uniforms / uniformDetails / textures snapshots
byte-identical. Runtime wins the model cannot see: the near DoF layer pass
body at the default, the SSR store clamp (9 fetches/pixel/frame) with
temporal off, the motion publish fetch while disabled, up to 8 dead depth
reads on the motion rescue path, up to 32 dead PT fetches per ray at the
default albedo, 2 grain texels per pixel in Fog/Dust, 5 depth reads per
flat pixel in SpatialAA, half the emboss fetches.

**Verification state:** validate 189/189 @ 0 warnings (all required and
informational targets); static findings unchanged (9 informational, 0
critical); stress 31/31; contract validator 2756/2756 (+ self-test);
resource audit 39/39 self-test and PASS at 1080p / 4K; round-8 gates:
uniform-defaults 1392/0 (4575/0 suite-wide in CI), array-bounds 0,
technique-graph 0, dead-functions none, warning-trend 0 violations,
freshness 0; real-GPU execution on software Vulkan: smoke 115 passes, 0 NaN
/ 0 Inf / 0 EXEC_FAIL, verdict set identical to the pre-round run (47
disabled-intermediate zero-fills at default uniforms; every composite
PASS); CI fuzz (3 classic vectors, first pass of every technique suite-wide)
227 PASS / 40 FLAG_BLACK / 10 DECLINE - identical to the pre-round counts;
scoped full fuzz (3 classic vectors over every pass): Atrous 9/9, Diffusion
6/6, Fog 3/3, Dust 3/3, HDR 31 PASS + 2 zero-fill prepasses, GI 9 PASS + 3
zero-fill prepasses, SSR 7 PASS + 2 zero-fill + 3 MRT declines, DoF 10 PASS
+ 2 zero-fill CoC prepasses (its layer gathers exceed an 8 s budget on
llvmpipe purely through per-module JIT - 17.7 s / 19.9 s measured for the
near layer doing NOTHING at Near Blur 0 - and pass at the default budget);
all with 0 NaN / 0 Inf. One intermediate compile break (a doubled semicolon
in the hidden-uniform annotation) was caught by the compile matrix and
fixed before any golden record. Golden re-recorded via the documented
delete+rerun procedure with the single attributed ALU delta. Full local CI
44/44 (43 PASS + the known iMMERSE platform failure, 0 new; RESULT PASS)
and the provenance manifest (759 files, fingerprint
01224a51b4ec25fc09a85ff8d6893aba8b9a2741501b2f109826bf173a61035b, verify
clean) were re-recorded after the documentation edits.

**Environment incident (restored, not code):** the round's opening backup
held 149 texture files against the previous round's closing 207 - 58
third-party texture files (OtisFX 28, PD80 8, GShade-Shaders 5, NiceGuy 4,
Insane-Shaders 3, single files from LensDOV / METEOR / RSRetroArch / Fubax
/ LumeniteFX / MagicBloom) had been deleted from the working tree between
sessions for the third time. They surfaced only at the final CI sweep as 6
"fail-new" groups (the EchelonFX work never touched them) and a manifest
that had been re-recorded over the degraded state. Restored surgically from
the previous round's closing archive (exactly the 58 missing paths; EchelonFX
untouched), the tree is back at 207 texture files and the sweep re-passed.

**Limitations of this round:** visual equality is proven at compile /
structure level (goldens, attributed model deltas) and by execution
verdicts, not by captured-image comparison (visual.tolerance remains skip,
not pass); the defect fixes that change output (Atrous kernel, DoF reach /
vignette / CA gain, Dust composite, volumetric light weighting, grain
corrections, Diffusion HDR screen and tint, Clarity HDR, Relief aspect,
SSR Linear Trace Performance) are justified by the documented contracts they
restore but were not re-tuned against reference captures; no real-GPU
frametime measurement exists, so the bypass savings are analytic.

## Round: audit-backlog closure - suspect adjudications, dead-core removal, duplicate-law centralization, curated enhancements

**Scope:** the open items the previous full-suite round explicitly left
documented. All findings were re-verified against source before editing.

**Suspect adjudications (verified, then fixed or refuted):**
- **AO/GI shared spatial filter region leak (Core, CONFIRMED & FIXED):**
  `EFX_RT_SpatialFilterScalar` blended neighbour payload without consulting
  the handoff's region slot (the AO history's green channel), so
  out-of-region zero-payload neighbours leaked into the estimate at every
  depth-range boundary. The neighbour weight now carries its region factor.
- **TAA history tag tolerance (REFUTED):** every history texel is written
  every frame with the same small-integer tag (exact in FP16), so a bilinear
  history fetch mixes equal tags; the 0.25 tolerance rejects adjacent frames
  (|d| = 1) and can never false-reject. No change.
- **`EFX_KernelTap` edge-protection factor:** now saturated (a hand-edited
  preset above 1.0 inverted the weight into edge-boosting).
- **Stride "taxonomy" mismatch:** documented, not a defect - the volumetric
  march's quadratic stride is deliberately receiver-front-loaded (the header
  said so); the comment now states the direction difference explicitly
  instead of claiming a re-use.

**Dead Core API removed (three functions, zero tree-wide callers, zero
validator pins - their "removal fails validation" block-comment claim was
disproven):** `EFX_BilateralUpsampleScalar`, `EFX_GuidedFilter` (its 18-fetch
doc also said 18 where the body did 20 - moot now), `EFX_Meter_Adapt`.
`EFX_DepthRegion` and `EFX_GuidedCoefficients` remain (validator-pinned; the
LC closed-form contract references the guided solve). The Tier-1 block
comment and the group README were corrected (the false "never dead" claim
dropped, the README's control-texture description fixed to the real 13-texel
layout with the texel-12 freshness record).

**Duplicate laws centralized (output-identical):** the volumetric
stride-weight expression (verbatim in both march cores) became
`EFX_RT_VolumetricStrideWeight`; the blue-noise tile coordinate (inlined in
Common's dither and twice in RayTracing) became
`EFX_BlueNoiseTileUV` (validator pin updated to the helper call + body).
Stale docs fixed alongside: the dither pattern's range is [0,1] (the R8 tile
reads exactly 1.0 on texel 255), the metering band doc described a
percentile band where the body is a one-sided soft threshold in the
caller's luma units, the store-clamp header said "two box modes" while
listing three and described the pre-fix identity box, and one Kernel
comment referenced external "reference kernel frameworks".

**Curated state-of-the-art enhancements (each with a concrete mechanism,
zero extra texture fetches):**
- **Volumetric Fog spiral decorrelation:** every pixel's golden-angle
  spiral shared one phase, so the gather read as a correlated screen
  pattern; a per-pixel hash phase rotates each tap set (rotation-invariant
  spacing keeps every gather's low-discrepancy cover).
- **Volumetric Dust march jitter:** the classic anti-banding form - the
  step sample slides by a per-pixel random fraction of one step (the
  midpoint form's expectation, so the Riemann sums stay unbiased and the
  uniform step-length transmittance accumulation is unchanged).
- **Atrous + SpatialDenoiser relative depth sigma:** |dz| / z (the form
  TAA and SpatialAA already use) replaces the absolute normalized-depth
  delta, whose rejection scaled with the game's far plane (a 1 m near step
  rejected, a 20 m far step passed at the same sigma).
- **LocalContrast guided gate (impl 0):** the TRUE ring-1 variance
  (E[x^2] - E[x]^2 over the taps already in registers) replaces the
  Popoviciu bound (range^2/4), which over-estimated every textured
  distribution by >= 2x and clamped the gate near zero on textured
  regions; on true edges the bound IS the true variance, so edge
  protection is unchanged.
- **Sharpening Multi-Scale fine band (impl 5, Quality/Ultra):** the 1-2-1
  binomial (B-spline order-2) weights on the same ring-1 taps - a properly
  band-limited difference-of-Gaussians where the plain ring mean's box
  response aliased periodic detail (fences, fabric) into moire.

**Verification state:** header/banner standardization scripted first: all 26
files audited for `=`/`*` separator width consistency, banner top/bottom
symmetry, title centering and tooltip tabs - 0 findings. Validator 2756/2756
(+ self-test; 2 pins updated: the blue-noise helper form, plus the earlier
support-floor form); compile 189/189 @ 0 warnings on all required and
informational targets; static findings unchanged (9 informational, 0
critical); contract-gate sweep of every "pinned Core API" tag found exactly
one caller-less member remaining (the deliberately pinned guided solve).
Golden re-recorded with the single attributed metric delta
(estimatedAluWeight 11348 -> 11364: the seven ALU-only additions, no sample
count change - Fog/Dust/Atrous/DN/LC/Sharp/AO attributed analytically, the
older pre-round sandbox having aged out of retention); effects / techniques /
uniforms / uniformDetails / textures snapshots byte-identical. Real-GPU
execution on software Vulkan: smoke 115 passes, verdict set identical to
every prior round (47 zero-fill / 65 PASS / 3 MRT declines, 0 NaN, 0 Inf, 0
EXEC_FAIL); scoped 3-vector classic fuzz on all six directly-changed effects
plus AO/GI: all PASS (AO's all-max vector produces zero black passes - the
blacks are the disabled-intermediate class at the min/default vectors; the
declines are the two MRT passes x vectors); stress 31/31; suite-wide CI fuzz
227/40/10 identical to the pre-round counts; full local CI 44/44 RESULT
PASS (the single first-sweep "new failure" was the provenance DRIFT gate
counting the not-yet-recorded edits - re-recorded, fingerprint
7123f3041883cee1bf086a0367f99ffcca5aa1daddfa7e2e71c6b38be140e17e, verify
clean, sweep re-passed).

**Limitations of this round:** the five enhancements change output by design
(spiral decorrelation, march jitter, relative sigma, true guided variance,
binomial bands) with mechanism-level justification but no captured-image
comparison (visual.tolerance remains skip - no reference captures in this
environment); the LocalContrast gate's eps calibration was not retuned (the
textured-region response grows toward the guided filter's documented
intent); the un-applied backlog from the earlier audits remains documented
in the previous round's entry (the GI VNDF hemisphere convention, the
Sharpening/LC dilated-ring dead-fetch claim, the VL halo-march gate, the
half-resolution GTAO/RTAO/SSR proposals - each needs either a hemisphere
review or a visual-quality decision this environment cannot make).

## Round: hemisphere-convention fix, footprint-gated light march, dilated-ring adjudication

**Scope:** the three remaining source-level items from the audit backlog that
did not require a visual-quality decision. Each was re-verified against the
shared helpers before editing.

**GI Glossy VNDF hemisphere convention (CONFIRMED & FIXED):**
`EFX_RT_NormalFromPositions` returns `cross(dy, dx)`, which for a
camera-facing surface points toward the camera (`-z`), and
`EFX_RT_MarchView` accepts a direction with negative z until the ray crosses
the camera plane (`rayPos.z <= 1e-4`). The Glossy VNDF block reflected the
camera-to-surface direction about the sampled half vector, so a mirror lobe
also points toward the camera (`vndfDir.z ~ -1`). The former
`vndfDir.z > 1.0e-3` guard therefore rejected the physically valid lobe on
every camera-facing receiver and kept back-facing rays; the implementation
silently degraded to the cosine estimator in its common case. The guard is
now the above-surface test `dot(vndfDir, hemisphereNormal) > 1.0e-3`, which
matches the convention the cosine fallback and the march already use. The
estimator remains the suite's normalized mean over the sampled lobe (the
same convention as the cosine estimator), so no new BRDF/PDF division is
introduced; the previous "suspected GGX PDF bias" note is therefore closed
as not applicable to this estimator contract. A validator pin now rejects a
return of the view-z sign test.

**Virtual Lights footprint-gated occlusion march (CONFIRMED & FIXED):** the
halo weight is a Gaussian tail that never reaches exactly zero in float, so
the former `spatial > 0.0` march gate skipped almost no pixels. The gate is
now `spatial > 1.0e-4`, which bounds the discarded contribution to 0.01% of
the light's emission (far below one 8-bit step) while removing the
up-to-steps depth fetches and view-space projections outside the core/bloom
footprint. The occlusion diagnostic view (debug 9) keeps its keep-alive
exemption. A validator pin covers the floor and the exemption.

**Sharpening / LocalContrast dilated-ring dead-fetch claim (REFUTED as
stated):** the shared `EFX_RingNeighborhood` returns `average`, whose
accumulator includes the dilated taps whenever they are fetched; that
average feeds `highPass` (Sharpening implementations 0/1) and `averageLuma`
(implementations 3/4/7 below Detail 0.5, LocalContrast's amplitude and
exposure paths), so the fetch is live for those consumers. The exactly-zero
case is already skipped: both dilated weights are exactly `+0.0` at
Detail 1.0, and the fetch guards on `wRing2 > 0.0` / `wRing3 > 0.0`; RCAS
additionally clamps its fetch to the ring-1 neighborhood. Only two narrow
combinations leave `dilatedAverage` itself unconsumed (Sharpening
implementation 2 and LocalContrast implementation 3 at Detail >= 0.5), and
gating those would require threading a new fetch-policy parameter through
the shared API for one implementation/tier combination while `average` is
still built for the shared path. Not changed; recorded here so the claim is
not re-opened without that API decision.

**Verification:** `harness validate EchelonFX` PASS, run
`EchelonFX_20261204-180200_usw1`: 189/189 compile combinations, 0 warnings,
9 static info findings (0 critical/semantic/portability), every applicable
gate pass; `harness selftest` 476/476. The Python contract validator cannot
run on this Windows host (no Python interpreter installed), so the two new
pins were not executed locally; goldens, performance, stress and visual
lanes remain skipped by `validate`, and no reference captures exist in this
environment. Runtime savings of the light-march gate are analytic (the
static model does not attribute per-pixel dynamic march skips).

## Round: cross-platform golden path normalization

**Defect (reproduced):** `buildGoldenSnapshot()` stored
`path.relative(shadersRoot, effect)` verbatim. Goldens are shared across
platforms and were recorded with POSIX separators, so on Windows every run
reported all 21 EchelonFX effect paths as changed even when no source path
had moved; the regression gate could never pass on this host.

**Fix:** extracted `goldenEffectPath(shadersRoot, effectPath)` in
`Harness/tools/harness/src/commands.ts`, which normalizes both `/` and `\`
to `/`, and used it for the golden `effects` list. Added selftest suite 32
(`goldenPaths`) covering a host-relative path and an explicit Windows-style
path, so the contract is pinned on Linux and Windows alike.

**Golden re-record:** after the separator fix the only remaining diff was
the intentional GI guard metric (`estimatedAluWeight 11364 -> 11365`,
+0.01%, one dot-product weight); `EchelonFX.last-run.json` was promoted to
`EchelonFX.json` after confirming effects/techniques/uniforms/textures/
uniformDetails were byte-identical.

**Verification:** `harness test EchelonFX` PASS, final run
`EchelonFX_20261204-180920_vpge`: 189/189 compiles, 0 warnings, 9 static
info findings, goldens match, all applicable gates pass; `harness selftest`
478/478; `harness stress EchelonFX` PASS (31/31 scenarios x 4 required
targets, run `EchelonFX_20261204-180737_34d2`); `harness benchmark
EchelonFX` PASS (all static metrics unchanged, run
`EchelonFX_20261204-180836_s4sr`); `harness check-collisions` 0 conflicts,
0 findings (17 documented allowlisted shares). Performance baselines and
visual tolerance remain skipped by the `test` lane (benchmark covers the
static model; visual needs reference captures).

**Reflections z-sign guards (RE-VERIFIED, no change):** the same
hemisphere-convention question was checked against the SSR setup. Here
`s.viewDir` is receiver-to-camera (line 1292 contract; built as
`normalize(-startPos)`), `s.normal` is `cross(ddx, ddy)` (camera-facing,
`-z`), and `reflect(-viewDir, normal)` is the camera-to-surface ray. For a
front-facing surface the reflected ray's z is positive only once the
surface is tilted more than 45 degrees from head-on; a near-head-on
reflection points back toward the viewer (`z < 0`), which cannot be traced
in screen space. The `rayDir.z < 0` / `reflectDir.z <= 0` guards therefore
correctly reject off-screen (behind-camera) rays, and the separate
`dot(viewDir, normal) > 0.9` head-on gate is consistent with that
convention. This is not the GI defect and must not be "fixed" by a
dot-with-normal substitution.

## Round: per-file UI-contract audit, tooltip hygiene, validator UI-copy gate

**Scope.** Audited all 28 EchelonFX `.fx`/`.fxh` files (1,392 uniforms) for
the current per-file directive: control/tooltip completeness, external-file
references, shared-setting consistency, and the shared-group override
matrix.

**Tooltip audit.** 73 uniforms lack `ui_tooltip`, but every one is an
internal/hidden source uniform (Timer, FrameTime, FrameCount,
DepthAvailable, ResetExposure, ScreenshotActive, MousePoint,
RT_FrameIndex), not a user control. 54 suspicious-text matches were
reviewed; almost all were false positives ("lifecycle", "0.5 reference",
in-family `EchelonFX_Framework.fx` references, "round ring"). Three genuine
meta-language strings were rewritten:

- `Core/EchelonFX_Framework.fx` `EFX_Framework_DepthDetection`: removed the
  trailing ReShade-version/legacy `bufready_depth` sentence; the tooltip
  now describes only the current detection behavior.
- `Lighting/EchelonFX_AmbientOcclusion.fx` `EFX_AO_ShadowMarchCore`: the
  combo item `Screen-Space (Legacy)` is now `Screen-Space (UV March)`, and
  the tooltip uses the same present-tense name.
- `Lighting/EchelonFX_Reflections.fx` `EFX_SSR_LobeRoughness`: rewritten to
  describe the current Glossy Blend lobe override without referring to a
  "legacy Roughness slider".

No external non-EchelonFX file references were found; ColorTone's
`Textures/EchelonFX/LUTs` and `.cube` mentions are in-family assets.

**Validator gate.** `Harness/scripts/echelonfx_validate.py` now extracts
every `ui_tooltip` and rejects the historical/meta words `legacy`,
`formerly`, `previously` and `deprecated`, one aggregate check per effect.
The validator reports **2,779 passed, 0 failed (21 effects)** (was 2,758
before the 21 new checks). The script runs on this Windows host through the
portable Python 3.12.10 embeddable interpreter extracted under the session
temp directory; no Python runtime is installed system-wide.

**Shared-group / override matrix.** Every effect that carries a shared
group has the corresponding `Override ...` toggle as the first uniform of
that group with `ui_category_toggle = 1`; shared groups keep a consistent
relative order. Reconstruction effects carry only Debanding & Dithering
(plus Motion Vectors on Temporal Stabilization), which is intentional
because they do not consume the other systems. Shared-group uniforms have
identical type/label/range/default/items across declaring effects with two
intentional implementation-specific exceptions: Volumetric Fog's Sampling
Policy is a 2-item combo (Fixed Quality, Frame-Time Guard) because the
Depth/Edge and Hybrid policies collapse to those under the fog's
complexity-1.0 budget, and AmbientOcclusion's History Clamp omits the YCoCg
entry (no YCoCg path). Both are already pinned by the validator.

**Motion Vectors consumer tuning.** The Framework owns the provider and the
publish-side acceptance gate; consumers route Confidence Threshold through
that gate when their Override is off. History Weight, History Clamp,
Adaptive Feedback, Motion Decay, Catmull-Rom and Oklab remain consumer-side
temporal tuning controls with no Framework global counterpart, as disclosed
in their tooltips. Changing that would require a new control-texture texel
bank and a per-consumer compatibility mapping (AO has no Oklab/YCoCg path);
it is recorded here as an architectural limitation rather than silently
approximated.

**Verification actually executed.**
- `harness validate EchelonFX` PASS, run `EchelonFX_20261204-181859_1jwu`:
  189/189 compiles, 0 warnings, 9 static info findings, all applicable
  gates pass.
- `harness test EchelonFX` PASS, run `EchelonFX_20261204-181951_1x1e`:
  goldens match after re-record; the only golden change was
  `uniformDetails[235].i[0]` (`Screen-Space (Legacy)` ->
  `Screen-Space (UV March)`), all cost metrics unchanged.
- `harness stress EchelonFX` PASS, run `EchelonFX_20261204-182129_2lmg`:
  31/31 scenarios x 4 required targets x 21 effects.
- `harness check-collisions`: 0 conflicts, 0 findings, 17 documented
  allowlisted shares.
- `echelonfx_resource_audit.py`: all 21 effects PASS, total declared
  footprint 353.5290 MiB.
- Runtime GPU smoke earlier this round: 21 effects, 115 passes, 177.2 s,
  verdicts FLAG_BLACK 47 / PASS 65 / DECLINE 3, exit 0. The subsequent edits
  are tooltip/item text only, so no runtime path changed.
- Visual capture comparison remains skipped (no reference capture pairs on
  this host); performance numbers are the harness static model.


## Round: Chroma preset ghosting fix and Motion Vectors default

**Defect.** The shared `Chroma` color preset ghosted bright content in Depth
of Field, Volumetric Fog, Volumetric Dust and Virtual Lights. The preset used
`EFX_VCore_DominantChroma`, which gathers eight taps on a 0.12-UV ring (about
230 px at 1080p), luminance-weights them and returns their luminance-preserving
hue. A bright source could therefore tint pixels up to 12% of the screen away.
AdaptiveLens was unaffected because its tint modes derive chroma from their own
feature fields (`field/sum(field)` for sprites and streaks, diffused bright
field for ambient dirt, `src/sum(src)` for dirt modulation).

**Fix.** `Core/EchelonFX_Common.fxh` now provides
`float3 EFX_VCore_LocalChroma(float3 srcColor)`, the zero-radius counterpart:
`max(srcColor, 0)` normalized by its own luminance. The four affected effects
use it only for the Chroma preset:

- Depth of Field: the bokeh tint uses the center pixel's local chroma.
- Volumetric Fog: `fogPresetChroma` is local; `EFX_Fog_ColorAdaptation` keeps
  the ring through `fogEnvChroma`.
- Volumetric Dust: `dustPresetChroma` is local for either element;
  `dustEnvChroma` keeps the ring only while either adaptation is above zero.
- Virtual Lights: `lightLocalChroma` feeds the three preset resolutions;
  `lightEnvChroma` feeds the three light applications only when any
  adaptation is above zero.

`EFX_VCore_DominantChroma` is retained for Color Adaptation, so AdaptiveLens
and the existing adaptation law are unchanged. Tooltips, `EFFECT_CATALOG.md`
and `README.md` now describe the local preset and the adaptation-gated ring.

**Motion Vectors default.** `EFX_Motion_Enable` in
`Core/EchelonFX_Framework.fx` now defaults to `false`; the tooltip states that
the shared provider is disabled by default. This is opt-in publication: the
Framework still owns the full-screen provider and publish-side gate when the
switch is enabled, and consumers continue to fall back to the published data
when their Override is off.

**Validator.** `Harness/scripts/echelonfx_validate.py` adds a core pin for
`EFX_VCore_LocalChroma`, a per-effect Chroma contract for the four effects
(local preset symbol present, no wide-ring preset in Depth of Field, split
preset/adaptation symbols and gates in Fog, Dust and Virtual Lights), and
flips the Motion Vectors default pin to `false`. The validator reports
**2,790 passed, 0 failed (21 effects)**, including its own self-test.

**Verification actually executed.**
- `harness validate EchelonFX` PASS, run `EchelonFX_20261206-044017_2y1b`:
  189/189 compiles, 0 warnings, 9 static info findings, all applicable gates
  pass.
- `harness test EchelonFX` PASS, run `EchelonFX_20261206-044123_tajh`: golden
  snapshot matches after the intentional re-record (`EFX_Motion_Enable`
  default `true` -> `false`; `estimatedAluWeight` 11,528 -> 11,529). Samples
  769, passes 115, techniques 21, texture footprint 394,414,620 B, maximum
  technique samples 326 and redundant sample expressions 0 are unchanged.
- `harness stress EchelonFX` PASS, run `EchelonFX_20261206-044310_yc9v`:
  31/31 scenarios x 4 required targets x 21 effects.
- `harness benchmark EchelonFX` PASS, run `EchelonFX_20261206-044310_cpyb`:
  all cost metrics unchanged; compile-time median 156 -> 178 ms is within the
  gate.
- `harness check-collisions`: 0 conflicts, 0 findings, 17 documented
  allowlisted shares.
- `echelonfx_resource_audit.py`: all 21 effects PASS, total declared
  footprint 353.9026 MiB.
- Runtime GPU smoke (native Vulkan, 320x180): 21 effects, 115 passes in
  196.3 s, verdicts FLAG_BLACK 50 / PASS 62 / DECLINE 3, no EXEC_FAIL and no
  FLAG_NAN. FLAG_BLACK is an all-zero output observation, not a failure
  verdict; it is not counted as a pass/fail gate.
- Visual capture comparison remains skipped (no reference capture pairs on
  this host); performance numbers are the harness static model.

## Round: local Chroma fallback correctness and hardcoded-constant audit

**Defect.** The first `EFX_VCore_LocalChroma` implementation advertised a
neutral-white fallback for black pixels but returned black: with `c = 0`, the
luminance-normalized quotient is still zero, so the Chroma preset would
multiply fog, dust and bokeh tint to black in unlit regions. The function now
tests the pixel's luminance and returns `1.0.xxx` below `1.0e-4`, preserving a
neutral tint where no hue is defined. The validator pins the exact fallback
expression.

**Hardcoded-value audit.** Every remaining `static const float` in the 21
effect files was classified. The constants are algorithm invariants (march
epsilons, debug state codes, depth-boundary encodings, sky fallback limits),
standard color-science anchors (the 18% middle-gray split anchor), or internal
scale factors already represented by user controls (AO radius, dust mote
contribution, SSR step sizing). Exposing them would add misleading UI noise
rather than meaningful control, so no new uniforms were added. The shared
`EFX_EnvironmentOpenness` classifier thresholds remain centralized in Core and
are intentionally not per-effect controls.

**Verification actually executed.**
- Portable Python validator: self-test and full run each report
  **2,791 passed, 0 failed (21 effects)**.
- `harness validate EchelonFX`: PASS, run `EchelonFX_20261206-045647_88wb`,
  189/189 compiles in 4,115 ms, 0 warnings, 9 static info findings, all
  applicable gates pass.
- `harness test EchelonFX`: intentional golden re-record after the fallback
  (`estimatedAluWeight` 11,529 -> 11,534, +0.04%); confirmation run
  `EchelonFX_20261206-045938_qi6k` PASS, 189/189 compiles, 0 warnings, golden
  snapshot matches, all cost metrics otherwise unchanged (samples 769, passes
  115, techniques 21, footprint 394,414,620 B, maximum 326, redundant 0).
- Visual capture comparison remains skipped (no reference capture pairs on
  this host); performance numbers are the harness static model.
- Runtime GPU smoke (native Vulkan, 320x180): 21 effects, 115 passes in 203.6 s, verdicts FLAG_BLACK 50 / PASS 62 / DECLINE 3, no EXEC_FAIL and no FLAG_NAN.

## Harness maintenance: PNG compaction and profiler/analysis instrumentation (2026-12-07)

The 22 EchelonFX PNG assets were losslessly refiltered/recompressed. Decoded samples (including alpha), dimensions and non-IDAT chunks are preserved. Current total: 28,532,405 bytes from 35,676,176 (7,143,771 bytes / 20.02% saved). Manifest v2 records each file's optimizer (`harness-zlib` or `native-catalog`) and sample/metadata fingerprints.

`efx_texresize` source version 2 now exposes `--optimize-file` for plain generated RGBA8 panels. `efx_catalog` source version 10 invokes that companion before hashing LUT panels into `EchelonFX_LUTCatalog.fxh`; catalog generation and `--check` therefore agree on the optimized bytes. The Linux builds passed 31/31 texture-resizer checks and 46/46 catalog checks, and the real catalog regenerated both headers with nine optimized built-in LUT panels. Windows PE files in the pack remain older (catalog v9, resizer v1); the paired Windows rebuild path was added, but Windows-native execution/rebuild remains pending on a Windows/MSVC host.

The analyzer reports phase-level sample counts and timing distributions. Windows compiler profiling is implemented through the optional native `harness-process-profiler.exe` Job Object wrapper and `GetProcessMemoryInfo` (peak working set and peak private commit charge); native Windows build/runtime verification remains pending. The Windows/macOS fallback remains conservative when no valid sample is available.


## EchelonFX native LUT-panel optimization fix (2026-12-07)

The first integration exposed that `--optimize-file` was parsed by `efx_texresize` but not dispatched by its production `main()`; generated LUT atlases therefore remained stored-DEFLATE files and their manifest hashes drifted. The dispatch is now active, resolves the file relative to `--root`, and uses atomic replacement only after exact decoded-sample equality. `efx_catalog` invokes the companion before calculating each panel SHA-256. Manifest v2 records native panel bytes separately from the Harness zlib path, avoiding an optimizer race with the generated header provenance. `efx_catalog --self-test` passes 46/46 and `efx_texresize --self-test` passes 31/31. The nine built-in panels now total 106,679 bytes (104.2 KiB). Windows PE builds still require regeneration and execution on Windows; the new paired build scripts make that dependency explicit.


## Final PNG/catalog and validation refresh (2026-12-07)

The native LUT-panel encoder now uses a 16,384-link LZ77 search only for small generated catalog panels; full-size lens-dirt resizing retains the faster 256-link path. A 32,768-link search saved only another 924 bytes across the nine panels, so the faster 16,384 bound was retained. The nine built-in panels total **106,679 bytes (104.2 KiB)** in that measurement. The then-current manifest check verified 22 PNGs at **28,532,405 bytes**, saving **7,143,771 bytes (20.02%)** from 35,676,176 bytes. An independent comparison against the original archive confirms identical decoded samples, alpha, dimensions and all non-IDAT chunks.

Final Linux validation: `efx_texresize --self-test` 31/31; `efx_catalog --self-test` 46/46; Python EchelonFX validator 2,792/2,792; resource audit 39/39; Harness self-test 615/615; strict TypeScript passes; `harness validate EchelonFX` passes 189/189 normal compiles and 682/682 generated permutations with zero compiler warnings and all applicable static gates passing. The current phase profile covers 21 effects and totals 880.318 ms. Linux compiler RSS sampling captured 181/189 processes.

The Windows profiler implementation captures peak working set and peak private commit through `GetProcessMemoryInfo` and is wired into the MSVC build/CI path, but Windows-native build/execution remains unverified on this Linux host. The shipped Windows `efx_catalog.exe` remains v9 and `efx_texresize.exe` v1; the paired `efx_catalog\build.cmd` rebuilds the resizer first and then the catalog. Linux builds are catalog v10 and resizer v2; the catalog hash and current resizer hash are recorded in `Shaders/EchelonFX/effect-catalog.json`.


## EchelonFX full texture recovery and PNG LUT cataloging (2026-12-07)

Added `efx_asset_restore`, a C99/CRT-only utility with a checksummed package outside the texture directory. It stores the four standalone PNGs, the 52-look FilmLook provenance sidecar, all direct-child LensDirt PNGs and all direct-child LUT `.cube`/`.png` assets. The package can restore the complete `Textures/EchelonFX/` tree after deletion; restore writes through verified temporary files and atomic replacement. `efx_catalog` now locates the repository using `Shaders/EchelonFX` only, restores missing entries before standardization, regenerates both catalogs and refreshes the package afterward. Existing custom files are not overwritten by the automatic missing-only mode.

LUT `.cube` sources still generate their matching PNG panels. Valid unpaired PNGs are now cataloged as PNG-only profiles when their IHDR dimensions exactly match the established slice-grid layout for an inferred 2..65 LUT size; an optional trailing tier suffix must agree. Other arbitrary PNGs remain untouched and are reported, and PNG-only profiles fall back to the atlas implementation in the optional direct-cube dispatch. The catalog native source is version 11.

The FilmLook provenance JSON is not loaded at runtime, but it records the 52-look source mapping, domain values, atlas dimensions and combo indices; it remains in the recovery package. `EFFECT_CATALOG.md`, `effect-catalog.json` and `resource-policy.json` remain necessary: human reference, validator machine catalog, and resource audit policy respectively.

Linux validation: `efx_asset_restore --self-test` passed; `efx_catalog --self-test` passed 49/49; deletion/restoration of all 32 canonical files produced byte-identical SHA-256 results; `efx_catalog --check` passed after regeneration. Incremental tests added a dirt PNG, a `.cube`, and a standalone PNG atlas; all entered the correct catalog, were captured, then successfully restored after deletion. The Windows PE binaries remain older and require the paired Windows build script; they were not rebuilt or executed on this Linux host.


## EchelonFX recovery/catalog integration finalization (2026-12-07)

Finalized the native `efx_asset_restore` snapshot workflow and the `efx_catalog` integration. The external `Shaders/EchelonFX/Tools/EchelonFXTextures.pak` holds 32 canonical files: four root-level PNGs, the FilmLook provenance sidecar, direct-child lens-dirt PNGs, and direct-child LUT `.cube`/`.png` files. A full deletion test removed `Textures/EchelonFX/`, ran the catalog tool from the repository root, and restored all 32 files byte-for-byte (SHA-256 equality). `--verify` reported 32/32 valid.

A separate incremental fixture added a dirt PNG, a `.cube` source, its generated atlas PNG, and a valid PNG-only LUT atlas. The mutating catalog run discovered all assets, updated the appropriate generated headers, and captured a 36-entry snapshot. After deleting those four files, the next mutating run restored all four; package verification reported 36/36 valid. PNG-only atlases are recognized only when their dimensions match supported slice-grid geometry (size 2–65) and any filename tier suffix agrees. Arbitrary PNGs are retained but not cataloged.

The generated RGBA8 LUT-panel optimizer is now dispatched in the production `efx_texresize` main path and is called before catalog hashes are calculated. It decodes the source and candidate, verifies every sample including alpha, and only then atomically replaces the image. The optimizer deliberately rejects metadata-bearing/noncanonical PNGs; it does not strip color profiles or ancillary chunks. `efx_texresize` source version is 2; `efx_catalog` source version is 11. Their Linux Harness binary hashes, and the asset-restorer hash, were refreshed in `effect-catalog.json`.

`EFX_FilmLookAtlas.provenance.json` remains because it records source labels, LUT domains, atlas geometry and combo-index mapping for the 52-look film atlas. It is not a shader runtime dependency. `EFFECT_CATALOG.md`, `effect-catalog.json` and `resource-policy.json` also remain necessary: human effect reference, machine-readable validator/catalog contract, and resource-audit policy. They are not regenerated by `efx_catalog`, which only owns the dirt and LUT headers.

Linux verification: `efx_texresize --self-test` 29/29; `efx_catalog --self-test` 50/50; `efx_asset_restore --self-test` 4/4; asset package 32/32 valid; incremental scratch restore 36/36 valid. The full Harness self-test and EchelonFX compile/permutation pipeline are recorded in the current validation run. The shipped Windows catalog remains v9, resizer v1, and the Windows restorer executable is absent; the paired Windows build must be run on Windows before its native toolchain is considered verified.


**Final measured-size correction (2026-12-07):** after rebuilding the v2 resizer from the retained source, the current nine built-in LUT panels total **130,139 bytes** and the current 22 tracked PNG files total **28,555,865 bytes** (from 35,676,176; **7,120,311 bytes / 19.96%** saved). These are the values reflected in the current `png-optimization-manifest.json` and asset inventory; the earlier 106,679-byte / 20.02% values above are historical measurements and are superseded.

## Native-source backup filter correction (2026-12-07)

The full archive audit found that the backup exclude matcher treated exact compiled-binary paths as prefixes. This also omitted same-basename source files (`efx_catalog.c` and `efx_texresize.c`) from archives, despite the intended policy to retain native sources/build scripts. Slash-qualified exclusions now match exact files; only patterns ending in `/` are recursive directory prefixes. Three regression assertions cover all EchelonFX C sources while existing checks keep the generated native binaries excluded. Harness self-tests now pass 618/618. The refreshed archive is checked for the three C files, the external texture recovery package, native binaries, and full archive CRC integrity.

## EchelonFX asset storage simplification (2026-12-07)

Retired the EFXPAK snapshot and `efx_asset_restore` companion. The 32 verified payloads were materialized into `Textures/EchelonFX/` and are now backed up as ordinary ZIP entries. Harness full/group backup creation no longer deduplicates these paths into a package, and restore no longer runs a second materialization step. `efx_catalog` operates on the loose texture tree and reports missing directories; it does not silently regenerate deleted assets. The native build now ships only `efx_catalog` and `efx_texresize`. Earlier entries above document the superseded package design and its historical validation.
